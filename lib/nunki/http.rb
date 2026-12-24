# frozen_string_literal: true

require "net/http"
require "time"
require "timeout"
require "uri"

module Nunki
  module HTTP
    Result = Value.define(:status, :headers, :body, :events)

    class Client
      DEFAULT_MAX_REQUEST_BYTES = 1_048_576
      DEFAULT_MAX_RESPONSE_BYTES = 8_388_608
      RETRY_STATUSES = [429, *(500..599)].freeze
      # A server asking for a longer pause gets no retry; the caller sees the error at once.
      MAX_RETRY_AFTER = 60
      private_constant :MAX_RETRY_AFTER

      attr_reader :endpoint

      def initialize(endpoint:, headers: {}, open_timeout: 10, read_timeout: 60, retries: 2,
        retry_base: 0.25, max_request_bytes: DEFAULT_MAX_REQUEST_BYTES,
        max_response_bytes: DEFAULT_MAX_RESPONSE_BYTES)
        @endpoint = parse_endpoint(endpoint)
        @headers = validate_headers(headers)
        @open_timeout = positive_number(open_timeout, "open_timeout")
        @read_timeout = positive_number(read_timeout, "read_timeout")
        @retries = Protocol.uint(retries, "retries")
        @retry_base = nonnegative_number(retry_base, "retry_base")
        @max_request_bytes = Protocol.uint(max_request_bytes, "max_request_bytes", positive: true)
        @max_response_bytes = Protocol.uint(max_response_bytes, "max_response_bytes", positive: true)
        @state_lock = Mutex.new
        @state_changed = ConditionVariable.new
        @cancel_epoch = 0
        @active = []
      end

      # timeout bounds the whole exchange, retries included; read_timeout only bounds each read.
      def post_json(payload, headers: {}, timeout: nil, &event_handler)
        body = JSON.generate(Protocol.json(payload, max_string: @max_request_bytes))
        raise ProtocolError, "request exceeds #{@max_request_bytes} bytes" if body.bytesize > @max_request_bytes

        request(Net::HTTP::Post, body, headers, timeout, &event_handler)
      end

      def delete(headers: {}) = request(Net::HTTP::Delete, nil, headers)

      def cancel
        connections = @state_lock.synchronize do
          @cancel_epoch += 1
          @state_changed.broadcast
          @active.dup
        end
        connections.each do |http|
          http.finish if http.active?
        rescue IOError, SystemCallError
          nil
        end
        nil
      end

      private

      def request(request_class, body, headers, timeout = nil)
        deadline = monotonic + positive_number(timeout, "timeout") if timeout
        epoch = @state_lock.synchronize { @cancel_epoch }
        attempts = 0
        loop do
          response = perform(request_class, body, validate_headers(headers), epoch, deadline) do |event, response_headers|
            yield event, response_headers if block_given?
          end
          if RETRY_STATUSES.include?(response.status) && attempts < @retries
            requested = retry_after(response) || 0
            delay = [@retry_base * (2**attempts), requested].max
            if requested <= MAX_RETRY_AFTER && (deadline.nil? || delay < deadline - monotonic)
              attempts += 1
              wait_retry(delay, epoch)
              next
            end
          end

          raise_http_error(response) unless (200..299).cover?(response.status)
          return response
        end
      rescue ::Timeout::Error => error
        raise Cancelled, "request cancelled" if cancelled?(epoch)
        raise Timeout, error.message
      rescue IOError, SocketError, SystemCallError, OpenSSL::SSL::SSLError, Zlib::Error,
        Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError => error
        raise Cancelled, "request cancelled" if cancelled?(epoch)
        raise Error, error.message
      end

      def perform(request_class, body, extra_headers, epoch, deadline)
        raise Cancelled, "request cancelled" if cancelled?(epoch)
        remaining = deadline ? deadline - monotonic : Float::INFINITY
        raise Timeout, "request timed out" unless remaining.positive?

        http = Net::HTTP.new(@endpoint.hostname, @endpoint.port)
        http.use_ssl = @endpoint.scheme == "https"
        http.open_timeout = [@open_timeout, remaining].min
        http.read_timeout = [@read_timeout, remaining].min
        @state_lock.synchronize do
          raise Cancelled, "request cancelled" unless @cancel_epoch == epoch
          @active << http
        end

        request = request_class.new(request_target)
        @headers.merge(extra_headers).each { |key, value| request[key] = value }
        if body
          request["Content-Type"] ||= "application/json"
          request.body = body
        end

        result = nil
        http.start do
          raise Cancelled, "request cancelled" if cancelled?(epoch)
          http.request(request) do |response|
            result = read_response(response, epoch, deadline) do |event, response_headers|
              yield event, response_headers if block_given?
            end
          end
        end
        result
      ensure
        @state_lock.synchronize { @active.delete(http) } if http
      end

      def read_response(response, epoch, deadline)
        headers = response.each_header.to_h.freeze
        success = response.is_a?(Net::HTTPSuccess)
        parser = SSE::Parser.new(max_event_bytes: @max_response_bytes) if success && sse?(headers)
        bytes = 0
        body = +""
        events = []

        response.read_body do |chunk|
          raise Cancelled, "request cancelled" if cancelled?(epoch)
          raise Timeout, "request timed out" if deadline && monotonic > deadline
          bytes += chunk.bytesize
          raise ProtocolError, "response exceeds #{@max_response_bytes} bytes" if bytes > @max_response_bytes
          if parser
            parser.feed(chunk).each do |event|
              events << event
              yield event, headers if block_given?
            end
          else
            body << chunk
          end
        end
        parser&.finish&.each do |event|
          events << event
          yield event, headers if block_given?
        end
        body = body.force_encoding(Encoding::UTF_8).freeze
        Result.new(status: response.code.to_i, headers: headers, body: body, events: events.freeze)
      end

      def raise_http_error(result)
        raise RateLimited.new(result.body, retry_after: retry_after(result)) if result.status == 429
        raise HTTPError.new(result.status, result.body)
      end

      def retry_after(result)
        value = result.headers["retry-after"]
        return unless value

        seconds = Float(value, exception: false) || Time.httpdate(value) - Time.now
        [seconds, 0.0].max if seconds.finite?
      rescue ArgumentError
        nil
      end

      def wait_retry(seconds, epoch)
        @state_lock.synchronize do
          @state_changed.wait(@state_lock, seconds) if @cancel_epoch == epoch && !seconds.zero?
          raise Cancelled, "request cancelled" unless @cancel_epoch == epoch
        end
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def cancelled?(epoch) = @state_lock.synchronize { @cancel_epoch != epoch }

      def sse?(headers)
        headers.fetch("content-type", "").downcase.start_with?("text/event-stream")
      end

      def request_target
        path = @endpoint.path.empty? ? "/" : @endpoint.path
        @endpoint.query ? "#{path}?#{@endpoint.query}" : path
      end

      def parse_endpoint(endpoint)
        uri = URI.parse(Protocol.string(endpoint, "endpoint", empty: false, max: 4096))
        valid = %w[http https].include?(uri.scheme) && uri.host && !uri.userinfo && !uri.fragment
        raise ProtocolError, "endpoint must be an HTTP(S) URL without credentials or fragment" unless valid
        uri
      rescue URI::InvalidURIError => error
        raise ProtocolError, "invalid endpoint: #{error.message}"
      end

      def validate_headers(headers)
        raise ProtocolError, "headers must be an object" unless headers.is_a?(Hash)
        headers.to_h do |key, value|
          key = Protocol.string(key.to_s, "header name", empty: false, max: 256)
          value = Protocol.string(value, "header value", max: 8192)
          raise ProtocolError, "headers must not contain newlines" if key.match?(/[\r\n]/) || value.match?(/[\r\n]/)
          [key, value]
        end.freeze
      end

      def positive_number(value, name)
        raise ProtocolError, "#{name} must be positive" unless value.is_a?(Numeric) && value.positive?
        value
      end

      def nonnegative_number(value, name)
        raise ProtocolError, "#{name} must not be negative" unless value.is_a?(Numeric) && value >= 0
        value
      end
    end
  end
end

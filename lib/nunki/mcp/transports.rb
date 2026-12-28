# frozen_string_literal: true

require "open3"
require "timeout"

module Nunki
  module MCP
    module Transports
      class Stdio
        MAX_MESSAGE_BYTES = 4_194_304
        DEFAULT_WRITE_TIMEOUT = 30
        private_constant :DEFAULT_WRITE_TIMEOUT

        def initialize(command:, env: {})
          @command = validate_command(command)
          @env = validate_env(env)
          @request_lock = Mutex.new
          @write_lock = Mutex.new
          @buffer = "".b
          @write_timeout = DEFAULT_WRITE_TIMEOUT
          @closed = false
        end

        def protocol_version=(_version); end

        def request(message, timeout:)
          @request_lock.synchronize do
            ensure_open
            @write_timeout = timeout
            deadline = monotonic + timeout
            write(message)
            loop do
              response = read_message(deadline)
              # Each side numbers its own requests, so a server request may reuse our id.
              if response["method"]
                reply_to_server(response) if response.key?("id")
              elsif response["id"] == message["id"]
                return response
              end
            end
          end
        end

        def notify(message)
          ensure_open
          write(message)
          nil
        end

        def close
          return if @closed
          @closed = true
          begin
            @stdin&.close unless @stdin&.closed?
          rescue SystemCallError
            nil # The server exited with input still unsent, and its process must be collected all the same.
          end
          stop_process
          [@stdout, @stderr].compact.each { |io| io.close unless io.closed? }
          @stderr_thread&.join(0.2)
          nil
        end

        private

        def ensure_open
          raise Error, "MCP transport is closed" if @closed
          return if @waiter

          # Ruby hands a single string to a shell, but not a pair of the path and the name.
          @stdin, @stdout, @stderr, @waiter = Open3.popen3(@env, [@command.first, @command.first], *@command.drop(1))
          @stdin.binmode
          @stdout.binmode
          @stderr_thread = Thread.new do
            loop { break unless @stderr.read(16_384) }
          rescue IOError
            nil
          end
        rescue SystemCallError => error
          raise Error, "failed to start MCP server: #{error.message}"
        end

        def write(message)
          source = JSON.generate(Protocol.json(message))
          raise ProtocolError, "MCP message exceeds #{MAX_MESSAGE_BYTES} bytes" if source.bytesize > MAX_MESSAGE_BYTES
          @write_lock.synchronize do
            ::Timeout.timeout(@write_timeout) do
              @stdin.write(source, "\n")
              @stdin.flush
            end
          end
        rescue ::Timeout::Error
          # Part of the message may be in the pipe, so no other message can follow it.
          close
          raise Timeout, "MCP server stopped reading its input"
        rescue IOError, SystemCallError => error
          raise Error, "failed to write to MCP server: #{error.message}"
        end

        def read_message(deadline)
          loop do
            if (newline = @buffer.index("\n"))
              source = @buffer.slice!(0, newline + 1).delete_suffix("\n").delete_suffix("\r")
              source.force_encoding(Encoding::UTF_8)
              next if source.empty?
              return Protocol.object(Protocol.parse(source, "MCP message"), "MCP message")
            end
            wait = deadline - monotonic
            raise Timeout, "MCP request timed out" unless wait.positive? && IO.select([@stdout], nil, nil, wait)
            chunk = @stdout.read_nonblock(16_384, exception: false)
            raise Error, "MCP server closed its output" if chunk.nil?
            next if chunk == :wait_readable
            @buffer << chunk
            raise ProtocolError, "MCP message exceeds #{MAX_MESSAGE_BYTES} bytes" if @buffer.bytesize > MAX_MESSAGE_BYTES
          end
        end

        def reply_to_server(message)
          result = message["method"] == "ping" ? {} : nil
          reply = {"jsonrpc" => "2.0", "id" => message["id"]}
          if result
            reply["result"] = result
          else
            reply["error"] = {"code" => -32_601, "message" => "Method not found"}
          end
          write(reply)
        end

        def stop_process
          return unless @waiter
          return if @waiter.join(0.5)
          ["TERM", "KILL"].each do |signal|
            begin
              signal_process(signal, @waiter.pid)
            rescue Errno::EINVAL
              next
            end
            return if @waiter.join(0.5)
          end
        rescue Errno::ESRCH, Errno::ECHILD
          nil
        end

        def signal_process(signal, pid) = Process.kill(signal, pid)

        def validate_command(command)
          raise ProtocolError, "command must be a non-empty array" unless command.is_a?(Array) && command.any?
          command.map { |part| Protocol.string(part, "command argument", empty: false, max: 32_768) }.freeze
        end

        def validate_env(env)
          raise ProtocolError, "env must be an object" unless env.is_a?(Hash)
          env.to_h do |key, value|
            [Protocol.string(key, "environment name", empty: false, max: 1024),
              Protocol.string(value, "environment value", max: 32_768)]
          end.freeze
        end

        def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      class HTTP
        def initialize(url:, headers: {}, **options)
          @client = Nunki::HTTP::Client.new(endpoint: url, headers: headers, **options)
          @session_id = nil
          @protocol_version = nil
          @parameter_paths = {}
        end

        def protocol_version=(version)
          @protocol_version = version
        end

        def request(message, timeout:)
          response = @client.post_json(message, headers: request_headers(message), timeout: timeout) do |event, response_headers|
            remember_session(response_headers)
            # A server may keep the stream open after its response.
            matched = receive(parse_message(event.data), message["id"])
            return remember_tools(message, matched) if matched
          end
          remember_session(response.headers)
          matched = receive(parse_message(response.body), message["id"]) ||
            raise(ProtocolError, "MCP HTTP response did not contain the request id")
          remember_tools(message, matched)
        rescue HTTPError => error
          reply = stateless? && error_reply(error.body)
          return reply.merge("id" => message["id"]) if reply
          raise unless error.status == 404 && @session_id
          @session_id = @protocol_version = nil
          raise SessionExpired.new(error.status, error.body)
        end

        def notify(message)
          # Without a session, closing the connection cancels a request.
          @client.post_json(message, headers: request_headers) unless stateless?
          nil
        end

        def close
          begin
            @client.delete(headers: request_headers) if @session_id
          rescue HTTPError => error
            raise unless [404, 405].include?(error.status)
          ensure
            @client.cancel
          end
          nil
        end

        private

        def stateless? = @protocol_version == STATELESS_VERSION

        def request_headers(message = nil)
          headers = {"Accept" => "application/json, text/event-stream"}
          headers["MCP-Session-Id"] = @session_id if @session_id
          headers["MCP-Protocol-Version"] = @protocol_version if @protocol_version
          stateless? && message ? headers.merge(routing_headers(message)) : headers
        end

        def routing_headers(message)
          headers = {"Mcp-Method" => message["method"]}
          name, uri, arguments = message["params"].values_at(:name, :uri, :arguments)
          headers["Mcp-Name"] = ParameterHeaders.encode(name || uri) if name || uri
          return headers unless message["method"] == "tools/call"

          headers.merge(ParameterHeaders.headers(@parameter_paths.fetch(name, {}), arguments))
        end

        def remember_session(headers)
          @session_id ||= headers["mcp-session-id"] unless stateless?
        end

        # Learns which arguments become headers, and leaves out tools with invalid rules.
        def remember_tools(request, response)
          tools = response.dig("result", "tools") if stateless? && request["method"] == "tools/list" && response["result"].is_a?(Hash)
          return response unless tools.is_a?(Array)

          known = tools.select { |tool| tool.is_a?(Hash) && tool["inputSchema"].is_a?(Hash) }
            .to_h { |tool| [tool["name"], ParameterHeaders.paths(tool["inputSchema"])] }
          # A listing without a cursor starts over.
          @parameter_paths = (request["params"].key?(:cursor) ? @parameter_paths : {}).merge(known.compact)
          valid = tools.reject { |tool| tool.is_a?(Hash) && known.key?(tool["name"]) && known[tool["name"]].nil? }
          response.merge("result" => response["result"].merge("tools" => valid))
        end

        # Servers without sessions explain a refused request with a JSON-RPC error in the body.
        def error_reply(body)
          message = parse_message(body.to_s)
          message if message && message["jsonrpc"] == "2.0" && message["error"]
        rescue ProtocolError
          nil
        end

        def parse_message(source)
          return nil if source.empty?
          Protocol.object(Protocol.parse(source, "MCP HTTP response"), "MCP HTTP response")
        end

        def receive(message, request_id)
          return unless message
          raise ProtocolError, "invalid JSON-RPC version" unless message["jsonrpc"] == "2.0"
          return message if !message.key?("method") && message["id"] == request_id
          reply_to_server(message) if message["method"] && message.key?("id")
          nil
        end

        def reply_to_server(message)
          result = message["method"] == "ping" ? {} : nil
          reply = {"jsonrpc" => "2.0", "id" => message["id"]}
          if result
            reply["result"] = result
          else
            reply["error"] = {"code" => -32_601, "message" => "Method not found"}
          end
          @client.post_json(reply, headers: request_headers)
        end
      end
    end
  end
end

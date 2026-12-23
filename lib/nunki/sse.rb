# frozen_string_literal: true

module Nunki
  module SSE
    Event = Value.define(:event, :data, :id, :retry)

    class Parser
      DEFAULT_MAX_EVENT_BYTES = 1_048_576
      LINE_BREAK = /\r\n?|\n/n
      BYTE_ORDER_MARK = "\uFEFF".b.freeze
      private_constant :LINE_BREAK, :BYTE_ORDER_MARK

      def initialize(max_event_bytes: DEFAULT_MAX_EVENT_BYTES)
        @max_event_bytes = Protocol.uint(max_event_bytes, "max_event_bytes", positive: true)
        @buffer = "".b
        @started = false
        @after_cr = false
        reset_event
      end

      def feed(chunk)
        raise ProtocolError, "SSE chunk must be a string" unless chunk.is_a?(String)
        return [] if chunk.empty?

        # Chunks end at arbitrary bytes, inside a character or between CR and LF.
        chunk = chunk.b
        chunk = chunk.delete_prefix("\n") if @after_cr
        @after_cr = chunk.end_with?("\r")
        @buffer << chunk
        events = []
        if chunk.match?(LINE_BREAK)
          *lines, @buffer = @buffer.split(LINE_BREAK, -1)
          lines.each { |line| consume(line, events) }
        end
        raise ProtocolError, "SSE event exceeds #{@max_event_bytes} bytes" if event_bytes > @max_event_bytes
        events
      end

      def finish
        events = []
        consume(@buffer, events) unless @buffer.empty?
        dispatch(events) if @seen
        @buffer = "".b
        events
      end

      private

      def consume(line, events)
        line = line.delete_prefix(BYTE_ORDER_MARK) unless @started
        @started = true
        if line.empty?
          dispatch(events)
          return
        end
        return if line.start_with?(":")

        field, value = line.split(":", 2)
        value = value&.delete_prefix(" ") || ""
        @seen = true
        case field
        when "event" then @event = utf8(value)
        when "data" then @data << value
        when "id" then @id = utf8(value) unless value.include?("\0")
        when "retry" then @retry = Integer(value, exception: false) if value.match?(/\A\d+\z/)
        end
      end

      def dispatch(events)
        return reset_event unless @seen

        events << Event.new(event: @event, data: utf8(@data.join("\n")), id: @id, retry: @retry)
        reset_event
      end

      def reset_event
        @event = nil
        @data = []
        @id = nil
        @retry = nil
        @seen = false
      end

      def utf8(value) = value.dup.force_encoding(Encoding::UTF_8)

      def event_bytes = @buffer.bytesize + @data.sum(&:bytesize)
    end
  end
end

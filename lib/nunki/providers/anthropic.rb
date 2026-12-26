# frozen_string_literal: true

module Nunki
  module Providers
    class Anthropic < Provider
      def self.headers(api_key)
        api_key ? {"x-api-key" => Protocol.string(api_key, "api_key", empty: false, max: 8192)} : {}
      end

      def initialize(client:, model:, api_version: "2023-06-01", **options)
        super(client: client, model: model, **options)
        @api_version = Protocol.string(api_version, "api_version", empty: false, max: 64)
      end

      private

      def perform_complete(prepared, parameters)
        messages, tools, system, max_tokens = prepared
        payload = {model: @model, messages: encode_messages(messages), max_tokens: max_tokens, stream: true}
        payload[:system] = system if system
        payload[:tools] = tools.map { |tool| encode_tool(tool) } unless tools.empty?
        payload = apply_parameters(payload, parameters)
        state = {blocks: [], active: {}, usage: {}, message: {}, finish: nil, done: false}

        result = @client.post_json(payload, headers: {
          "Accept" => "text/event-stream, application/json",
          "anthropic-version" => @api_version
        }) do |event|
          next if event.data.empty?
          consume_stream(parse_event(event), state) { |part| yield part if block_given? }
        end
        return consume_response(result.body, messages) { |part| yield part if block_given? } unless result.body.empty?
        raise Error, "stream ended before the response was complete" unless state[:done] || state[:finish]

        parts = decode_parts(state[:blocks], state[:finish])
        parts.each { |part| yield part if part.type == :tool_use } if block_given?
        response(parts, decode_usage(state[:usage], messages, parts), state[:finish], details(state[:message], state[:usage]))
      end

      def consume_stream(message, state)
        case message["type"]
        when "message_start"
          state[:message] = Protocol.object(message["message"], "message")
          merge_usage(state, state[:message])
        when "content_block_start"
          start_block(message, state) { |part| yield part }
        when "content_block_delta"
          consume_delta(message, state) { |part| yield part }
        when "content_block_stop"
          block = state[:active].delete(Protocol.uint(message["index"], "content index"))
          state[:blocks] << block if block
        when "message_delta"
          delta = Protocol.object(message["delta"], "message delta")
          state[:finish] = Protocol.string(delta["stop_reason"], "stop reason") if delta["stop_reason"]
          state[:message] = state[:message].merge(delta.compact)
          merge_usage(state, message)
        when "message_stop"
          state[:done] = true
        when "error"
          error = Protocol.object(message["error"], "error")
          raise Error, Protocol.string(error["message"], "error message")
        end
      end

      # Counts are cumulative, and later events may leave some out.
      def merge_usage(state, message)
        state[:usage] = state[:usage].merge(Protocol.object(message["usage"] || {}, "usage").compact)
      end

      # The API counts cached input apart from input_tokens.
      def decode_usage(usage, messages, parts)
        fresh, read, written, output = %w[input_tokens cache_read_input_tokens cache_creation_input_tokens output_tokens]
          .map { |name| Protocol.uint(usage[name] || 0, name.tr("_", " ")) }
        input = fresh + read + written
        Usage.new(
          input_tokens: input.zero? ? Nunki.estimate_tokens(messages) : input,
          output_tokens: output.zero? ? Nunki.estimate_tokens(parts) : output,
          cache_read_tokens: read, cache_write_tokens: written
        )
      end

      # Collects each block as the API would send it without a stream.
      def start_block(message, state)
        index = Protocol.uint(message["index"], "content index")
        block = Protocol.object(message["content_block"], "content block")
        {"text" => %w[text], "thinking" => %w[thinking signature]}.fetch(block["type"], []).each do |name|
          block = block.merge(name => Protocol.string(block[name] || "", name).dup)
        end
        state[:active][index] = block
        yield text_part(block["text"].dup) if block["type"] == "text" && !block["text"].empty?
      end

      def consume_delta(message, state)
        index = Protocol.uint(message["index"], "content index")
        block = state[:active][index]
        return unless block
        delta = Protocol.object(message["delta"], "content delta")
        case delta["type"]
        when "text_delta"
          return unless block["type"] == "text"
          text = Protocol.string(delta["text"], "text delta")
          block["text"] << text
          yield text_part(text)
        when "thinking_delta"
          return unless block["type"] == "thinking"
          text = Protocol.string(delta["thinking"], "thinking delta")
          block["thinking"] << text
          yield thinking_part(text) unless text.empty?
        when "signature_delta"
          block["signature"] << Protocol.string(delta["signature"], "signature delta") if block["type"] == "thinking"
        when "input_json_delta"
          # A symbol, so that it is no field of the block.
          (block[:json] ||= +"") << Protocol.string(delta["partial_json"], "tool input delta")
        when "citations_delta"
          block["citations"] = [*block["citations"], delta["citation"]]
        else
          state[:active][index] = block.merge(delta.reject { |name, _| name == "type" })
        end
      end

      def consume_response(body, messages)
        value = Protocol.object(Protocol.parse(body), "response")
        parts = decode_parts(Protocol.collection(value["content"], "content"), value["stop_reason"])
        usage = Protocol.object(value["usage"] || {}, "usage")
        if block_given?
          parts.each { |part| yield part if %i[text tool_use].include?(part.type) || (part.type == :thinking && !part.text.empty?) }
        end
        response(parts, decode_usage(usage, messages, parts), value["stop_reason"], details(value, usage))
      end

      def details(message, usage)
        message.reject { |name, value| value.nil? || %w[type role content stop_reason].include?(name) }.merge("usage" => usage)
      end

      def decode_parts(blocks, finish)
        blocks = blocks.map { |block| Protocol.object(block, "content part") }
        blocks = without_open_requests(blocks) unless [nil, "tool_use", "pause_turn"].include?(finish)
        blocks.filter_map { |block| decode_part(block) }
      end

      # A response that stopped for another reason, such as max_tokens, may end inside a tool request, and nothing
      # will answer a request to a tool that the provider runs.
      def without_open_requests(blocks)
        answered = blocks.filter_map { |block| block["tool_use_id"] }
        blocks.reject { |block| block["type"].to_s.end_with?("tool_use") && !answered.include?(block["id"]) }
      end

      def decode_part(value)
        json = value[:json]
        value = value.reject { |name, _| name == :json }
        value = value.merge("input" => Protocol.parse(json, "tool input")) if json && !json.empty?
        case value["type"]
        when "text"
          text = Protocol.string(value["text"], "text")
          text_part(text).with(extra: extra(value, "text")) unless text.empty?
        when "thinking"
          thinking_part(Protocol.string(value["thinking"], "thinking"), Protocol.string(value["signature"], "signature"))
        when "redacted_thinking"
          thinking_part(nil, Protocol.string(value["data"], "redacted thinking")).with(type: :redacted_thinking)
        when "tool_use"
          tool_part(value["name"], value["input"], value["id"]).with(extra: extra(value, "id", "name", "input"))
        else
          Protocol.string(value["type"], "content part type", empty: false)
          Part.new(type: :provider, text: nil, tool_name: nil, tool_input: nil, tool_use_id: nil, extra: value.freeze)
        end
      end

      def extra(value, *known)
        value.reject { |name, item| item.nil? || name == "type" || known.include?(name) }.freeze
      end

      # The API has no tool role and wants the results of parallel calls in one user message.
      def encode_messages(messages)
        messages.slice_when { |a, b| a.role.to_s != "tool" || b.role.to_s != "tool" }.map do |group|
          role = group.first.role.to_s
          {role: role == "tool" ? "user" : role, content: group.flat_map(&:content).filter_map { |part| encode_part(part) }}
        end
      end

      def encode_part(part)
        # Thinking without a signature came from another provider.
        return if part.type.to_s == "thinking" && part.signature.nil?
        block = case part.type.to_s.to_sym
        when :provider then {}
        when :text then {type: "text", text: part.text}
        when :thinking then {type: "thinking", thinking: part.text, signature: part.signature}
        when :redacted_thinking then {type: "redacted_thinking", data: part.signature}
        when :tool_use then {type: "tool_use", id: part.tool_use_id, name: part.tool_name, input: part.tool_input}
        when :tool_result
          {type: "tool_result", tool_use_id: part.tool_use_id, content: part.text}.merge(part.error ? {is_error: true} : {})
        when :image then {type: "image", source: {type: "base64", media_type: part.media_type, data: part.text}}
        else raise ProtocolError, "unsupported part type: #{part.type}"
        end
        block.merge(part.extra.reject { |name, _| name == "extra_content" })
      end

      def encode_tool(tool)
        tool.options.transform_keys(&:to_sym)
          .merge({name: tool.name, description: tool.description, input_schema: tool.input_schema}.compact)
      end
    end
  end
end

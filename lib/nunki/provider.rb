# frozen_string_literal: true

module Nunki
  class Provider
    HTTP_OPTIONS = %i[headers open_timeout read_timeout retries retry_base max_request_bytes max_response_bytes].freeze
    RESERVED_PARAMETERS = %w[model messages system tools stream].freeze
    private_constant :RESERVED_PARAMETERS

    def self.build(kind, endpoint:, api_key: nil, model:, **options)
      kind = kind.to_s.tr("-", "_").to_sym
      provider = case kind
      when :openai, :openai_compatible, :local then Providers::OpenAI
      when :anthropic then Providers::Anthropic
      else raise ProtocolError, "unknown provider kind: #{kind}"
      end

      http_options = options.select { |key, _| HTTP_OPTIONS.include?(key) }
      provider_options = options.reject { |key, _| HTTP_OPTIONS.include?(key) }
      headers = http_options.delete(:headers) || {}
      client = HTTP::Client.new(endpoint: endpoint, headers: headers.merge(provider.headers(api_key)), **http_options)
      provider.new(client: client, model: model, **provider_options)
    end

    def initialize(client:, model:, dispatch: ->(&block) { block.call }, context_limit: nil)
      @client = client
      @model = Protocol.string(model, "model", empty: false, max: 256)
      raise ProtocolError, "dispatch must respond to call" unless dispatch.respond_to?(:call)
      @dispatch = dispatch
      @context_limit = context_limit && Protocol.uint(context_limit, "context_limit", positive: true)
      @call_lock = Mutex.new
    end

    def complete(messages, tools: [], system: nil, max_tokens: 1024, parameters: {}, &stream)
      @dispatch.call do
        raise Error, "a completion is already in progress" unless @call_lock.try_lock
        begin
          perform_complete(prepare(messages, tools, system, max_tokens), validate_parameters(parameters), &stream)
        ensure
          @call_lock.unlock
        end
      end
    end

    def cancel = @client.cancel

    private

    def prepare(messages, tools, system, max_tokens)
      Context.validate_messages(Protocol.collection(messages, "messages"))
      tools = validate_tools(Protocol.collection(tools, "tools"))
      system = Protocol.string(system, "system") if system
      max_tokens = Protocol.uint(max_tokens, "max_tokens", positive: true)
      if @context_limit
        raise ProtocolError, "context_limit must exceed max_tokens" unless @context_limit > max_tokens
        messages = Context.truncate(messages, max_tokens: @context_limit - max_tokens)
      end
      [messages, tools, system, max_tokens]
    end

    def validate_parameters(parameters)
      parameters = Protocol.object(parameters, "parameters").to_h { |key, value| [key.to_s, value] }
      reserved = parameters.keys & RESERVED_PARAMETERS
      raise ProtocolError, "parameters must not set #{reserved.join(", ")}" unless reserved.empty?
      parameters
    end

    # A nil parameter removes the field the adapter would have sent.
    def apply_parameters(payload, parameters)
      payload.transform_keys(&:to_s).merge(parameters).compact
    end

    def validate_tools(tools)
      tools.each do |tool|
        raise ProtocolError, "tool must be a Nunki::Tool" unless tool.is_a?(Tool)
        Protocol.string(tool.name, "tool name", empty: false, max: 256)
        options = Protocol.json(Protocol.object(tool.options, "tool options"))
        # The provider knows the description and schema of a tool with a type of its own.
        typed = options.key?(:type) || options.key?("type")
        Protocol.string(tool.description, "tool description", max: 16_384) unless typed && tool.description.nil?
        Protocol.json(Protocol.object(tool.input_schema, "tool input schema")) unless typed && tool.input_schema.nil?
      end
      tools
    end

    def parse_event(event)
      Protocol.object(Protocol.parse(event.data, "SSE data"), "SSE data")
    end

    def response(parts, usage, finish_reason, details = {})
      Response.new(
        message: Message.new(role: :assistant, content: parts.freeze),
        usage: usage,
        finish_reason: finish_reason,
        details: details.freeze
      )
    end

    def text_part(text)
      Part.new(type: :text, text: text, tool_name: nil, tool_input: nil, tool_use_id: nil)
    end

    def thinking_part(text, signature = nil)
      Part.new(type: :thinking, text: text, tool_name: nil, tool_input: nil, tool_use_id: nil, signature: signature)
    end

    def tool_part(name, input, id)
      name = Protocol.string(name, "tool name", empty: false, max: 256)
      id = Protocol.string(id, "tool id", empty: false, max: 1024)
      input = Protocol.object(input, "tool input")
      Part.new(type: :tool_use, text: nil, tool_name: name, tool_input: input, tool_use_id: id)
    end
  end

  module Providers; end
end

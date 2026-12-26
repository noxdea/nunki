# frozen_string_literal: true

module Nunki
  module Context
    IMAGE_TYPES = {
      "image/png" => /\A\x89PNG\r\n\x1a\n/n, "image/jpeg" => /\A\xff\xd8\xff/n,
      "image/gif" => /\AGIF8[79]a/n, "image/webp" => /\ARIFF.{4}WEBP/mn
    }.freeze
    # ponytail: about one megapixel for each image; read its size if budgets need to be closer.
    IMAGE_TOKENS = 1_600
    private_constant :IMAGE_TOKENS

    module_function

    def image(bytes)
      raise ProtocolError, "image must be a string of bytes" unless bytes.is_a?(String)
      media_type, = IMAGE_TYPES.find { |_type, signature| signature.match?(bytes.b) }
      raise ProtocolError, "image must be PNG, JPEG, GIF, or WebP" unless media_type
      Part.new(type: :image, text: [bytes].pack("m0"), tool_name: nil, tool_input: nil, tool_use_id: nil, media_type: media_type)
    end

    def estimate_tokens(value)
      case value
      when Message
        estimate_string(value.role.to_s) + estimate_tokens(value.content)
      when Part
        return IMAGE_TOKENS if value.type.to_s == "image"
        return estimate_string(JSON.generate(value.extra)) if value.type.to_s == "provider"
        estimate_string([value.type, value.text, value.tool_name, value.tool_input, value.tool_use_id, value.signature].compact.join)
      when Array
        value.sum { |item| estimate_tokens(item) }
      else
        estimate_string(value.to_s)
      end
    end

    def truncate(messages, max_tokens:)
      Protocol.uint(max_tokens, "max_tokens", positive: true)
      messages = Protocol.collection(messages, "messages")
      validate_messages(messages)

      sizes = messages.map { |message| estimate_tokens(message) }
      total = sizes.sum
      first = 0
      while first < messages.length - 1 && (total > max_tokens || (first.positive? && orphan_result?(messages[first])))
        total -= sizes[first]
        first += 1
      end
      raise ProtocolError, "latest message exceeds token budget" if total > max_tokens

      first.zero? ? messages.dup.freeze : without_thinking(messages.drop(first)).freeze
    end

    # A signed thinking block is only valid after the messages that led to it, and providers reject the request otherwise.
    def without_thinking(messages)
      messages.filter_map do |message|
        content = message.content.reject { |part| part.signature && %w[thinking redacted_thinking].include?(part.type.to_s) }
        next message if content.length == message.content.length
        message.with(content: content.freeze) unless content.empty?
      end
    end

    # Providers reject a tool result whose tool request was dropped before it.
    def orphan_result?(message)
      own = message.content.filter_map { |part| part.extra["id"] }
      message.content.any? do |part|
        part.type.to_s == "tool_result" || (part.extra["tool_use_id"] && !own.include?(part.extra["tool_use_id"]))
      end
    end

    def validate_messages(messages)
      messages.each do |message|
        raise ProtocolError, "message must be a Nunki::Message" unless message.is_a?(Message)
        role = Protocol.string(message.role.to_s, "message role", empty: false, max: 32)
        raise ProtocolError, "unsupported message role: #{role}" unless %w[system user assistant tool].include?(role)
        Protocol.collection(message.content, "message content").each do |part|
          raise ProtocolError, "message content must contain Nunki::Part values" unless part.is_a?(Part)
          validate_part(part)
        end
      end
    end

    def validate_part(part)
      Protocol.json(Protocol.object(part.extra, "extra fields"))
      case part.type.to_s.to_sym
      when :text
        Protocol.string(part.text, "text part")
      when :thinking
        Protocol.string(part.text, "thinking part")
        Protocol.string(part.signature, "thinking signature") if part.signature
      when :redacted_thinking
        Protocol.string(part.signature, "redacted thinking")
      when :tool_use
        Protocol.string(part.tool_name, "tool name", empty: false, max: 256)
        Protocol.string(part.tool_use_id, "tool use id", empty: false, max: 1024)
        Protocol.json(Protocol.object(part.tool_input, "tool input"))
      when :tool_result
        Protocol.string(part.tool_use_id, "tool use id", empty: false, max: 1024)
        Protocol.string(part.text, "tool result")
      when :image
        raise ProtocolError, "unsupported image type: #{part.media_type}" unless IMAGE_TYPES.key?(part.media_type)
        Protocol.string(part.text, "image", empty: false, max: nil)
      when :provider
        Protocol.string(part.extra["type"], "provider part type", empty: false)
      else
        raise ProtocolError, "unsupported part type: #{part.type}"
      end
    end

    def estimate_string(text) = [(text.bytesize + 3) / 4, 1].max
  end

  def self.image(bytes) = Context.image(bytes)
  def self.estimate_tokens(value) = Context.estimate_tokens(value)
  def self.truncate(messages, max_tokens:) = Context.truncate(messages, max_tokens: max_tokens)
end

# frozen_string_literal: true

require_relative "nunki/version"

module Nunki
  class Error < StandardError; end
  class ProtocolError < Error; end
  class Timeout < Error; end
  class Cancelled < Error; end

  class HTTPError < Error
    attr_reader :status, :body

    def initialize(status, body = nil)
      @status = status
      @body = body
      super(["HTTP request failed with status #{status}", reason].compact.join(": "))
    end

    private

    # The text in the shapes that providers use: {"error": {"message": ""}}, {"error": ""}, or {"message": ""}.
    def reason
      value = JSON.parse(@body.to_s)
      value = value.first if value.is_a?(Array)
      value = value["error"] || value if value.is_a?(Hash)
      value = value["message"] if value.is_a?(Hash)
      value.scrub[0, 500] if value.is_a?(String) && !value.empty?
    rescue JSON::ParserError, EncodingError
      nil
    end
  end

  class RateLimited < HTTPError
    attr_reader :retry_after

    def initialize(body = nil, retry_after: nil)
      @retry_after = retry_after
      super(429, body)
    end
  end

  module Value
    module_function

    # Members named in defaults follow the others, and callers may leave them out.
    def define(*members, **defaults)
      if defined?(Data) && Data.respond_to?(:define)
        return Data.define(*members, *defaults.keys) do
          define_method(:initialize) { |**keywords| super(**defaults, **keywords) } unless defaults.empty?
        end
      end

      Struct.new(*members, *defaults.keys) do
        self.members.each { |member| undef_method("#{member}=") }

        define_method(:initialize) do |*values, **keywords|
          if keywords.empty?
            values += defaults.values.last([self.class.members.length - values.length, 0].max)
            raise ArgumentError, "wrong number of arguments" unless values.length == self.class.members.length
            super(*values)
          else
            keywords = defaults.merge(keywords)
            raise ArgumentError, "cannot mix positional and keyword arguments" unless values.empty?

            missing = self.class.members - keywords.keys
            unknown = keywords.keys - self.class.members
            raise ArgumentError, "missing keyword: #{missing.first.inspect}" unless missing.empty?
            raise ArgumentError, "unknown keyword: #{unknown.first.inspect}" unless unknown.empty?

            super(*self.class.members.map { |member| keywords.fetch(member) })
          end
          freeze
        end

        define_method(:with) do |**changes|
          return self if changes.empty?
          unknown = changes.keys - self.class.members
          raise ArgumentError, "unknown keyword: #{unknown.first.inspect}" unless unknown.empty?
          self.class.new(**to_h.merge(changes))
        end
      end
    end
  end

  Message = Value.define(:role, :content)
  Part = Value.define(:type, :text, :tool_name, :tool_input, :tool_use_id, signature: nil, error: false, media_type: nil, extra: {}.freeze)
  Tool = Value.define(:name, :description, :input_schema, options: {}.freeze)
  Usage = Value.define(:input_tokens, :output_tokens, cache_read_tokens: 0, cache_write_tokens: 0)
  Response = Value.define(:message, :usage, :finish_reason, details: {}.freeze)
  private_constant :Value
end

require_relative "nunki/protocol"
require_relative "nunki/context"
require_relative "nunki/sse"
require_relative "nunki/http"
require_relative "nunki/provider"
require_relative "nunki/providers/open_ai"
require_relative "nunki/providers/anthropic"
require_relative "nunki/mcp"

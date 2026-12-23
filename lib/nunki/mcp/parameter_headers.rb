# frozen_string_literal: true

module Nunki
  module MCP
    # MCP 2026-07-28 over HTTP repeats some request fields as headers, including the tool
    # arguments whose schema carries x-mcp-header.
    module ParameterHeaders
      ANNOTATION = "x-mcp-header"
      TOKEN = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
      TYPES = %w[string integer boolean].freeze
      PLAIN = /\A[\x21-\x7E](?:[\x20-\x7E\t]*[\x21-\x7E])?\z/
      ENCODED = /\A=\?base64\?.*\?=\z/m

      module_function

      # Returns the argument path for each header name, or nil when the schema breaks the
      # rules for annotations. Clients must not offer such a tool.
      def paths(schema)
        found = reachable(schema, [])
        names = found.map(&:first)
        return unless found.length == count(schema) && found.all? { |name, type, _| name.is_a?(String) && TOKEN.match?(name) && TYPES.include?(type) }
        return unless names.uniq(&:downcase).length == names.length

        found.to_h { |name, _, path| [name, path] }
      end

      def headers(paths, arguments)
        paths.each_with_object({}) do |(name, path), result|
          value = path.reduce(arguments) { |object, key| object.is_a?(Hash) ? object.fetch(key) { object[key.to_sym] } : nil }
          result["Mcp-Param-#{name}"] = encode(value) if [String, Integer, TrueClass, FalseClass].any? { |type| type === value }
        end
      end

      def encode(value)
        text = value.to_s.encode(Encoding::UTF_8)
        text.match?(PLAIN) && !text.match?(ENCODED) ? text : "=?base64?#{[text].pack("m0")}?="
      end

      def reachable(schema, path)
        properties = schema["properties"]
        return [] unless properties.is_a?(Hash)

        properties.flat_map do |key, property|
          next [] unless property.is_a?(Hash)
          own = property.key?(ANNOTATION) ? [[property[ANNOTATION], property["type"], path + [key]]] : []
          own + reachable(property, path + [key])
        end
      end

      # Counts annotations anywhere, to find those that no chain of properties reaches.
      def count(node, names: false)
        case node
        when Array then node.sum { |item| count(item) }
        when Hash
          own = !names && node.key?(ANNOTATION) ? 1 : 0
          own + node.sum { |key, value| count(value, names: !names && key == "properties") }
        else 0
        end
      end
    end
  end
end

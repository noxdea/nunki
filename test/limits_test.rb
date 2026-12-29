# frozen_string_literal: true

require "test_helper"

# What the gem refuses before it sends anything, and what it still accepts.
class LimitsTest < Minitest::Test
  # Takes the place of the HTTP client, and answers every request with the same body.
  class Recorder
    attr_reader :payloads, :headers

    def initialize(body)
      @body = body
      @payloads = []
      @headers = []
    end

    def post_json(payload, headers:)
      @payloads << payload
      @headers << headers
      Nunki::HTTP::Result.new(status: 200, headers: {}, body: @body, events: [])
    end
  end

  # Takes the place of an MCP server whose lists have no items.
  class Transport
    attr_writer :protocol_version

    def request(message, timeout:)
      result = message["method"] == "initialize" ? {"protocolVersion" => "2025-11-25", "capabilities" => {}} : {"content" => [], "contents" => [], "messages" => []}
      {"jsonrpc" => "2.0", "id" => message["id"], "result" => result}
    end

    def notify(_message) = nil
    def close = nil
  end

  def test_names_and_other_strings_have_a_length
    mcp = Nunki::MCP::Client.new(Transport.new, timeout: 1, dispatch: ->(&work) { work.call })
    mcp.start
    client = ->(**options) { Nunki::HTTP::Client.new(endpoint: "http://127.0.0.1:1", **options) }
    stdio = ->(**options) { Nunki::MCP::Transports::Stdio.new(command: ["server"], **options) }
    use = part(:tool_use, tool_name: "run", tool_use_id: "1", tool_input: {})
    result = part(:tool_result, text: "ok", tool_use_id: "1")

    {
      ["model", 256] => ->(value) { complete(model: value) },
      ["tool name", 256] => ->(value) { complete(tools: [tool.with(name: value)]) },
      ["requested tool", 256] => ->(value) { complete([assistant(use.with(tool_name: value))]) },
      ["tool use id", 1024] => ->(value) { complete([assistant(use.with(tool_use_id: value))]) },
      ["tool result id", 1024] => ->(value) { complete([message(:tool, result.with(tool_use_id: value))]) },
      ["provider part type", 1024] => ->(value) { complete([assistant(part(:provider, extra: {"type" => value}))]) },
      ["image", 1024] => ->(value) { complete([message(:user, part(:image, text: value, media_type: "image/png"))]) },
      ["returned tool name", 256] => ->(value) { complete(body: openai_call(name: value)) },
      ["returned tool id", 1024] => ->(value) { complete(body: openai_call(id: value)) },
      ["returned block name", 256] => ->(value) { complete(kind: :anthropic, body: anthropic_call(name: value)) },
      ["returned block id", 1024] => ->(value) { complete(kind: :anthropic, body: anthropic_call(id: value)) },
      ["returned block type", 1024] => ->(value) { complete(kind: :anthropic, body: JSON.generate(content: [{type: value}])) },
      ["OpenAI key", 8192] => ->(value) { Nunki::Providers::OpenAI.headers(value) },
      ["Anthropic key", 8192] => ->(value) { Nunki::Providers::Anthropic.headers(value) },
      ["Anthropic version", 64] => ->(value) { Nunki::Providers::Anthropic.new(client: nil, model: "m", api_version: value) },
      ["endpoint", 4096] => ->(value) { Nunki::HTTP::Client.new(endpoint: value.empty? ? value : "http://h/".ljust(value.length, "p")) },
      ["header name", 256] => ->(value) { client.call(headers: {value => "x"}) },
      ["MCP tool", 256] => ->(value) { mcp.call_tool(value, {}) },
      ["MCP resource", 4096] => ->(value) { mcp.read_resource(value) },
      ["MCP prompt", 256] => ->(value) { mcp.get_prompt(value) },
      ["command", 32_768] => ->(value) { Nunki::MCP::Transports::Stdio.new(command: ["server", value]) },
      ["environment name", 1024] => ->(value) { stdio.call(env: {value => "x"}) }
    }.each do |(name, limit), use_value|
      use_value.call("a" * limit)
      assert_raises(Nunki::ProtocolError, "empty #{name}") { use_value.call("") }
      # Images, and the types of blocks, only share the limit of every string.
      next if limit == 1024 && name.match?(/type|image/)
      assert_raises(Nunki::ProtocolError, "long #{name}") { use_value.call("a" * (limit + 1)) }
    end

    {
      ["header value", 8192] => ->(value) { client.call(headers: {"x" => value}) },
      ["environment value", 32_768] => ->(value) { stdio.call(env: {"x" => value}) },
      ["tool description", 16_384] => ->(value) { complete(tools: [tool.with(description: value)]) }
    }.each do |(name, limit), use_value|
      ["", "a" * limit].each { |value| use_value.call(value) }
      ["a" * (limit + 1), nil, 1].each { |value| assert_raises(Nunki::ProtocolError, name) { use_value.call(value) } }
    end
  end

  def test_values_of_another_type_are_refused
    ok = nunki_message(:user, "hi")
    http = ->(**options) { Nunki::HTTP::Client.new(endpoint: "http://127.0.0.1:1", **options) }
    mcp = ->(**options) { Nunki::MCP::Client.new(Transport.new, **{timeout: 1, dispatch: ->(&work) { work.call }}.merge(options)) }
    started = mcp.call
    started.start

    {
      "messages" => -> { complete(ok) }, "a message" => -> { complete(["hi"]) }, "a role" => -> { complete([ok.with(role: :robot)]) },
      "content" => -> { complete([ok.with(content: "hi")]) }, "a part" => -> { complete([ok.with(content: ["hi"])]) },
      "a part type" => -> { complete([message(:user, part(:video))]) }, "text" => -> { complete([nunki_message(:user, nil)]) },
      "text encoding" => -> { complete([nunki_message(:user, "\xFF")]) }, "thinking" => -> { complete([assistant(part(:thinking, signature: "s"))]) },
      "extra fields" => -> { complete([ok.with(content: [text("hi").with(extra: [])])]) },
      "an extra value" => -> { complete([ok.with(content: [text("hi").with(extra: {"a" => Object.new})])]) },
      "an image type" => -> { complete([message(:user, part(:image, text: "x", media_type: "image/bmp"))]) },
      "image bytes" => -> { Nunki.image(nil) },
      "text beside a tool result" => -> { complete([message(:tool, text("hi"), part(:tool_result, text: "ok", tool_use_id: "1"))]) },
      "a tool" => -> { complete(tools: [{name: "a"}]) }, "a missing description" => -> { complete(tools: [tool.with(description: nil)]) },
      "a typed tool's description" => -> { complete(tools: [tool.with(description: 1, options: {type: "x"})]) },
      "a model" => -> { complete(model: nil) }, "a system prompt" => -> { complete(system: :brief) },
      "max_tokens" => -> { complete(max_tokens: 0) }, "a string of tokens" => -> { complete(max_tokens: "9") },
      "messages to truncate" => -> { Nunki.truncate("hi", max_tokens: 9) }, "a string of tokens to keep" => -> { Nunki.truncate([ok], max_tokens: "9") },
      "context_limit" => -> { complete(context_limit: 0) }, "dispatch" => -> { complete(dispatch: nil) },
      "headers" => -> { http.call(headers: [["a", "b"]]) }, "a line break in a header name" => -> { http.call(headers: {"a\nb" => "c"}) },
      "a line break in a header" => -> { http.call(headers: {"a" => "b\r\nc: d"}) },
      "retries" => -> { http.call(retries: -1) }, "a fraction of retries" => -> { http.call(retries: 1.5) },
      "retry_base" => -> { http.call(retry_base: -1) }, "a string of seconds" => -> { http.call(retry_base: "1") },
      "read_timeout" => -> { http.call(read_timeout: 0) }, "a missing read_timeout" => -> { http.call(read_timeout: nil) },
      "max_request_bytes" => -> { http.call(max_request_bytes: 0) }, "max_response_bytes" => -> { http.call(max_response_bytes: 0) },
      "max_event_bytes" => -> { Nunki::SSE::Parser.new(max_event_bytes: 0) }, "an SSE chunk" => -> { Nunki::SSE::Parser.new.feed(nil) },
      "an MCP timeout" => -> { mcp.call(timeout: 0) }, "a string as MCP timeout" => -> { mcp.call(timeout: "1") },
      "an MCP dispatch" => -> { mcp.call(dispatch: nil) }, "an MCP option" => -> { Nunki::MCP::Client.stdio(command: ["a"], cwd: "/") },
      "MCP tool arguments" => -> { started.call_tool("a", []) }, "MCP prompt arguments" => -> { started.get_prompt("a", []) },
      "a command" => -> { Nunki::MCP::Transports::Stdio.new(command: "ruby") }, "an empty command" => -> { Nunki::MCP::Transports::Stdio.new(command: []) },
      "an environment" => -> { Nunki::MCP::Transports::Stdio.new(command: ["a"], env: []) }
    }.each { |name, work| assert_raises(Nunki::ProtocolError, name, &work) }

    http.call(retry_base: 0, retries: 0)
    complete(max_tokens: 1)
    complete(tools: [tool.with(description: nil, input_schema: nil, options: {"type" => "x"})])
  end

  def test_responses_of_another_shape_are_refused
    call = {id: "1", function: {name: "a", arguments: "{}"}}
    {
      openai: [{choices: [1]}, {choices: [{message: {tool_calls: [1]}}]}, {choices: [{message: {tool_calls: [call.merge(id: "")]}}]},
        {choices: [{message: {tool_calls: [call.merge(function: {name: "", arguments: "{}"})]}}]},
        {choices: [{message: {tool_calls: [call.merge(function: {name: "a", arguments: "[]"})]}}]}, {choices: [{message: {content: "a"}}], usage: [1]}],
      anthropic: [{content: [1]}, {content: [{}]}, {content: [{type: "tool_use", id: "1", name: "a", input: []}]}, {content: "a"}]
    }.each do |kind, bodies|
      bodies.each { |body| assert_raises(Nunki::ProtocolError, body.inspect) { complete(kind: kind, body: JSON.generate(body)) } }
    end
  end

  def test_nested_values_have_a_depth_and_a_size
    array = ->(depth) { depth.times.reduce(1) { |value, _| [value] } }
    hash = ->(depth) { depth.times.reduce(1) { |value, _| {"a" => value} } }
    schema = ->(value) { complete(tools: [tool.with(input_schema: {"a" => value})]) }

    [array, hash].each do |nested|
      schema.call(nested.call(31))
      assert_raises(Nunki::ProtocolError) { schema.call(nested.call(32)) }
    end
    [Array.new(10_000, 1), Array.new(10_000) { |index| [index.to_s, 1] }.to_h].each { |value| schema.call(value) }
    [Array.new(10_001, 1), Array.new(10_001) { |index| [index.to_s, 1] }.to_h, {1 => 2}, Float::NAN, Object.new].each do |value|
      assert_raises(Nunki::ProtocolError) { schema.call(value) }
    end
  end

  private

  def complete(messages = [nunki_message(:user, "hi")], kind: :openai, model: "m", dispatch: ->(&work) { work.call }, context_limit: nil, body: nil, **options)
    provider = {openai: Nunki::Providers::OpenAI, anthropic: Nunki::Providers::Anthropic}.fetch(kind)
    client = Recorder.new(body || JSON.generate(choices: [{message: {content: "ok"}}]))
    provider.new(client: client, model: model, dispatch: dispatch, context_limit: context_limit).complete(messages, **options)
  end

  def openai_call(id: "1", name: "a")
    JSON.generate(choices: [{message: {tool_calls: [{id: id, function: {name: name, arguments: "{}"}}]}}])
  end

  def anthropic_call(id: "1", name: "a") = JSON.generate(content: [{type: "tool_use", id: id, name: name, input: {}}])
  def tool = Nunki::Tool.new(name: "a", description: "b", input_schema: {})
  def message(role, *parts) = Nunki::Message.new(role: role, content: parts)
  def assistant(*parts) = message(:assistant, *parts)
  def part(type, **fields) = Nunki::Part.new(**{type: type, text: nil, tool_name: nil, tool_input: nil, tool_use_id: nil}.merge(fields))
end

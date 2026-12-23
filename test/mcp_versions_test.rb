# frozen_string_literal: true

require "test_helper"
require "rbconfig"

class MCPVersionsTest < Minitest::Test
  STATELESS = "2026-07-28"
  META = "io.modelcontextprotocol/"
  SCHEMA = {type: "object", properties: {
    region: {type: "string", "x-mcp-header": "Region"},
    options: {type: "object", properties: {limit: {type: "integer", "x-mcp-header": "Limit"}, dry: {type: "boolean", "x-mcp-header": "Dry"}}}
  }}.freeze

  # Implements the checks that MCP 2026-07-28 requires from an HTTP server.
  def stateless_server(tools: [{name: "sql", inputSchema: SCHEMA}], supported: [STATELESS], results: {})
    handler = lambda do |request|
      message = JSON.parse(request[:body])
      error = ->(code, text, data = nil) { ["400 Bad Request", {"Content-Type" => "application/json"}, JSON.generate({jsonrpc: "2.0", id: message["id"], error: {code: code, message: text, data: data}})] }
      meta = message.dig("params", "_meta") || {}
      headers = request[:headers]
      next error.(-32_022, "Unsupported protocol version", {supported: supported}) unless supported.include?(headers["mcp-protocol-version"])
      next error.(-32_602, "Missing metadata") unless meta["#{META}clientCapabilities"]
      expected = {"mcp-protocol-version" => meta["#{META}protocolVersion"], "mcp-method" => message["method"]}
      name = message["params"].values_at("name", "uri").compact.first
      expected["mcp-name"] = name if name
      if message["method"] == "tools/call"
        arguments = message["params"]["arguments"]
        expected.update("mcp-param-region" => arguments["region"], "mcp-param-limit" => arguments.dig("options", "limit")&.to_s,
          "mcp-param-dry" => arguments.dig("options", "dry")&.to_s)
      end
      decoded = expected.keys.to_h { |key| [key, headers[key]&.sub(/\A=\?base64\?(.*)\?=\z/m) { Regexp.last_match(1).unpack1("m0").force_encoding("UTF-8") }] }
      next error.(-32_020, "Header mismatch: #{decoded} is not #{expected}") unless decoded == expected

      result = {resultType: "complete"}.merge(results.fetch(message["method"]) do
        case message["method"]
        when "server/discover" then {supportedVersions: supported, capabilities: {tools: {}, resources: {}}, _meta: {"#{META}serverInfo": {name: "modern", version: "1"}}}
        when "tools/list" then {tools: tools}
        when "tools/call" then {content: [{type: "text", text: "ok"}]}
        when "resources/read" then {contents: [{uri: name, text: "body"}]}
        end
      end)
      body = {jsonrpc: "2.0", id: message["id"], result: result}
      message["method"] == "tools/call" ? ["200 OK", {"Content-Type" => "text/event-stream", "Mcp-Session-Id" => "ignored"}, sse(body)] : ["200 OK", {"Content-Type" => "application/json"}, JSON.generate(body)]
    end
    with_server(handler) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      yield client, server
    ensure
      client&.close
    end
  end

  def test_http_client_talks_to_a_server_without_sessions
    stateless_server do |client, server|
      started = client.start
      assert_equal [STATELESS, "modern"], [started["protocolVersion"], started.dig("serverInfo", "name")]
      assert_equal [STATELESS, "modern"], [client.protocol_version, client.server_info["name"]]
      assert_equal ["sql"], client.tools.map { |tool| tool["name"] }
      [{"region" => "東京", "options" => {"limit" => 3, "dry" => false}}, {region: " x "}, {"region" => nil}, {}].each do |arguments|
        assert_equal "ok", client.call_tool("sql", arguments).dig("content", 0, "text")
      end
      assert_equal "body", client.read_resource("file:///メモ").dig("contents", 0, "text")
      client.close

      methods = Array.new(server.requests.size) { server.requests.pop }.map { |request| JSON.parse(request[:body])["method"] }
      assert_equal %w[initialize server/discover tools/list], methods.first(3)
      refute_includes methods, "notifications/initialized"
    end
  end

  def test_http_client_lists_the_tools_when_headers_do_not_match
    stateless_server do |client, server|
      client.start
      assert_equal "ok", client.call_tool("sql", {"region" => "eu"}).dig("content", 0, "text")
      assert_equal 5, server.requests.size
    end
  end

  def test_http_client_leaves_out_tools_with_invalid_header_rules
    invalid = [
      {a: {type: "number", "x-mcp-header": "A"}}, {a: {type: "string", "x-mcp-header": "A b"}}, {a: {type: "string", "x-mcp-header": 1}},
      {a: {type: "string", "x-mcp-header": "A"}, b: {type: "string", "x-mcp-header": "a"}},
      {a: {type: "array", items: {type: "string", "x-mcp-header": "A"}}}
    ].map { |properties| {type: "object", properties: properties} }
    named = {type: "object", properties: {"x-mcp-header": {type: "string"}}}
    tools = [*invalid, SCHEMA, named].each_with_index.map { |schema, index| {name: "tool#{index}", inputSchema: schema} }

    stateless_server(tools: tools) do |client, _|
      client.start
      assert_equal %w[tool5 tool6], client.tools.map { |tool| tool["name"] }
    end
  end

  def test_header_values_follow_the_examples_of_the_specification
    {"us-west1" => "us-west1", "Hello, 世界" => "=?base64?SGVsbG8sIOS4lueVjA==?=", " padded " => "=?base64?IHBhZGRlZCA=?=",
     "line1\nline2" => "=?base64?bGluZTEKbGluZTI=?=", "=?base64?literal?=" => "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=", true => "true", -7 => "-7"}.each do |value, header|
      assert_equal header, Nunki::MCP::ParameterHeaders.encode(value)
    end
  end

  def test_unknown_versions_and_result_types_are_errors
    stateless_server(supported: ["2030-01-01"]) do |client, _|
      assert_equal(-32_022, assert_raises(Nunki::MCP::RemoteError) { client.start }.code)
    end
    stateless_server(results: {"tools/call" => {resultType: "input_required", inputRequests: {}}}) do |client, _|
      client.start
      client.tools
      assert_includes assert_raises(Nunki::ProtocolError) { client.call_tool("sql", {}) }.message, "input_required"
    end
  end

  def test_an_error_that_is_not_about_the_version_is_reported_as_it_was
    with_server(->(_) { ["401 Unauthorized", {}, ""] }) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      assert_equal 401, assert_raises(Nunki::HTTPError) { client.start }.status
      assert_equal 1, server.requests.size
    end
    with_server(->(request) { [request[:body].include?("discover") ? "404 Not Found" : "400 Bad Request", {}, "no"] }) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      assert_equal 400, assert_raises(Nunki::HTTPError) { client.start }.status
    end
  end

  def test_stdio_client_uses_the_version_that_the_server_speaks
    ["2024-11-05", "2025-06-18", "2025-11-25", STATELESS].each do |version|
      client = stdio_client(version)
      client.start
      assert_equal [version, "fake"], [client.protocol_version, client.server_info["name"]]
      assert_equal %w[echo echo2], client.tools.map { |tool| tool["name"] }
      assert_equal "hi", client.call_tool("echo", {"text" => "hi"}).dig("content", 0, "text")
    ensure
      client&.close
    end
    client = stdio_client("1999-01-01")
    assert_raises(Nunki::ProtocolError) { client.start }
  end

  private

  def stdio_client(version)
    Nunki::MCP::Client.stdio(command: [RbConfig.ruby, File.expand_path("support/fake_mcp_server.rb", __dir__)],
      env: {"NUNKI_FAKE_VERSION" => version}, timeout: 5)
  end
end

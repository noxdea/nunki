# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "tempfile"
require "tmpdir"

class MCPTest < Minitest::Test
  class FailingInitializeTransport
    attr_reader :closed, :requests

    def initialize
      @closed = false
      @requests = 0
    end

    def request(_message, timeout:)
      raise "missing timeout" unless timeout.positive?
      @requests += 1
      {
        "jsonrpc" => "2.0", "id" => 1,
        "result" => {
          "protocolVersion" => Nunki::MCP::PROTOCOL_VERSION,
          "capabilities" => {}, "serverInfo" => {"name" => "fake", "version" => "1"}
        }
      }
    end

    def protocol_version=(_version); end
    def notify(_message) = raise(Nunki::Error, "notification failed")
    def close = @closed = true
  end

  def teardown
    @scripts&.each { |script| File.unlink(script.path) }
  end

  def test_stdio_tools_resources_and_prompts
    command = [RbConfig.ruby, File.expand_path("support/fake_mcp_server.rb", __dir__)]
    client = Nunki::MCP::Client.stdio(command: command, timeout: 2)

    initialized = client.start
    assert_equal "fake", initialized.dig("serverInfo", "name")
    assert_equal %w[echo echo2], client.tools.map { |tool| tool["name"] }
    assert_equal "hello", client.call_tool("echo", {"text" => "hello"}).dig("content", 0, "text")
    assert_equal "memory://readme", client.resources.first["uri"]
    assert_equal "hello", client.read_resource("memory://readme").dig("contents", 0, "text")
    assert_equal "review", client.prompts.first["name"]
    assert_equal "review it", client.get_prompt("review").dig("messages", 0, "content", "text")
  ensure
    client&.close
  end

  def test_streamable_http_tools_resources_and_prompts
    seen = Queue.new
    handler = lambda do |request|
      message = request[:body].empty? ? {} : JSON.parse(request[:body])
      seen << request
      return ["204 No Content", {}, ""] if request[:method] == "DELETE"
      return ["202 Accepted", {}, ""] unless message["id"]
      return ["202 Accepted", {}, ""] unless message["method"]

      result = mcp_result(message)
      headers = {"Content-Type" => "application/json"}
      headers["MCP-Session-Id"] = "session-1" if message["method"] == "initialize"
      response = {jsonrpc: "2.0", id: message["id"], result: result}
      if message["method"] == "tools/list"
        ping = {jsonrpc: "2.0", id: "server-ping", method: "ping"}
        ["200 OK", {"Content-Type" => "text/event-stream"}, sse(ping, response)]
      else
        ["200 OK", headers, JSON.generate(response)]
      end
    end

    with_server(handler) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2, retries: 0)
      client.start
      assert_equal "echo", client.tools.first["name"]
      assert_equal "ok", client.call_tool("echo", {}).dig("content", 0, "text")
      assert_equal "memory://readme", client.resources.first["uri"]
      assert_equal "resource", client.read_resource("memory://readme").dig("contents", 0, "text")
      assert_equal "review", client.prompts.first["name"]
      assert_equal "prompt", client.get_prompt("review").dig("messages", 0, "content", "text")
      client.close

      requests = []
      requests << seen.pop until seen.empty?
      initialized = requests.find { |request| JSON.parse(request[:body]).fetch("method", nil) == "notifications/initialized" }
      assert_equal "session-1", initialized[:headers]["mcp-session-id"]
      assert_equal Nunki::MCP::PROTOCOL_VERSION, initialized[:headers]["mcp-protocol-version"]
      pong = requests.map { |request| request[:body].empty? ? {} : JSON.parse(request[:body]) }.find { |message| message["id"] == "server-ping" }
      assert_equal({"jsonrpc" => "2.0", "id" => "server-ping", "result" => {}}, pong)
      assert requests.none? { |request| request[:headers].key?("mcp-method") }
      assert requests.any? { |request| request[:method] == "DELETE" }
    ensure
      client&.close
    end
  end

  def test_rejects_operation_before_start
    command = [RbConfig.ruby, File.expand_path("support/fake_mcp_server.rb", __dir__)]
    client = Nunki::MCP::Client.stdio(command: command)

    assert_raises(Nunki::Error) { client.tools }
  ensure
    client&.close
  end

  def test_failed_initialization_closes_transport
    transport = FailingInitializeTransport.new
    client = Nunki::MCP::Client.new(transport, timeout: 1, dispatch: ->(&work) { work.call })

    assert_raises(Nunki::Error) { client.start }
    assert transport.closed
    assert_empty client.server_info
    assert_raises(Nunki::Error) { client.start }
    assert_equal 1, transport.requests
  end

  def test_stdio_request_timeout_and_cleanup
    command = [RbConfig.ruby, File.expand_path("support/fake_mcp_server.rb", __dir__)]
    client = Nunki::MCP::Client.stdio(command: command, env: {"NUNKI_FAKE_DELAY" => "5"}, timeout: 2)
    client.start

    assert_raises(Nunki::Timeout) { client.tools }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    client.close
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5
  ensure
    client&.close
  end

  def test_stdio_command_without_arguments_is_no_shell_command
    transport = Nunki::MCP::Transports::Stdio.new(command: ["#{RbConfig.ruby} -v"])
    error = assert_raises(Nunki::Error) { transport.notify("jsonrpc" => "2.0", "method" => "ping") }
    assert_match(/failed to start/, error.message)
  ensure
    transport&.close
  end

  def test_stdio_cleanup_falls_back_when_term_is_unsupported
    transport = Nunki::MCP::Transports::Stdio.new(command: [RbConfig.ruby, "-e", "exit"])
    waiter = Object.new
    joins = 0
    waiter.define_singleton_method(:pid) { 12_345 }
    waiter.define_singleton_method(:join) { |_timeout| joins += 1; joins >= 2 }
    transport.instance_variable_set(:@waiter, waiter)
    signals = []
    transport.define_singleton_method(:signal_process) do |signal, pid|
      signals << [signal, pid]
      raise Errno::EINVAL if signal == "TERM"
    end

    transport.send(:stop_process)

    assert_equal [["TERM", 12_345], ["KILL", 12_345]], signals
    assert_equal 2, joins
  end

  def test_stdio_reads_non_ascii_and_answers_requests_that_reuse_an_id
    client = scripted_client(<<~'RUBY')
      id = JSON.parse($stdin.gets)["id"]
      puts JSON.generate(jsonrpc: "2.0", id: id, method: "ping")
      pong = JSON.parse($stdin.gets)
      reply(id, {content: [{type: "text", text: "日本語 #{pong["result"]}"}]})
      $stdin.gets
    RUBY
    client.start
    assert_equal "日本語 {}", client.call_tool("echo", {}).dig("content", 0, "text")
  ensure
    client&.close
  end

  def test_stdio_reports_a_server_that_exited
    client = scripted_client("exit")
    client.start
    sleep 0.3
    assert_raises(Nunki::Error) { client.call_tool("echo", {}) }
  ensure
    client&.close
  end

  def test_stdio_timeout_covers_a_server_that_stops_reading
    skip "interrupting a blocked pipe write is unverified on Windows" if Gem.win_platform?
    client = scripted_client("sleep 8")
    client.start
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Nunki::Timeout) { client.call_tool("echo", {"text" => "x" * 900_000}) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 6
    assert_equal "MCP transport is closed", assert_raises(Nunki::Error) { client.call_tool("echo", {}) }.message
  ensure
    client&.close
  end

  def test_stdio_separates_messages_that_arrive_together
    client = scripted_client(<<~'RUBY')
      id = JSON.parse($stdin.gets)["id"]
      messages = [{method: "notifications/message"}, {id: "s", method: "sampling/createMessage"}, {id: id, result: {content: []}}]
      $stdout.write("\n", messages.map { |message| JSON.generate(jsonrpc: "2.0", **message) }.join("\n\n"), "\n")
      refusal = JSON.parse($stdin.gets)
      reply(JSON.parse($stdin.gets)["id"], {content: [refusal]})
      $stdin.gets
    RUBY
    client.start
    assert_empty client.call_tool("echo", {})["content"]
    refusal = client.call_tool("echo", {})["content"].first
    assert_equal ["s", -32_601], [refusal["id"], refusal.dig("error", "code")]
  ensure
    client&.close
  end

  def test_stdio_reports_a_server_that_exits_instead_of_answering
    client = scripted_client("$stdin.gets")
    client.start
    assert_equal "MCP server closed its output", assert_raises(Nunki::Error) { client.call_tool("echo", {}) }.message
  ensure
    client&.close
  end

  def test_stdio_reads_everything_that_the_server_logs
    client = scripted_client(<<~'RUBY')
      id = JSON.parse($stdin.gets)["id"]
      $stderr.write("log" * 100_000)
      reply(id, {content: []})
      $stdin.gets
    RUBY
    client.start
    assert_empty client.call_tool("echo", {})["content"]
  ensure
    client&.close
  end

  def test_stdio_close_lets_the_server_finish_and_ends_one_that_does_not
    Dir.mktmpdir do |directory|
      path = File.join(directory, "ended")
      client = scripted_client("$stdin.read\nFile.write(#{path.dump}, 'yes')")
      client.start
      client.close
      assert_path_exists path
    end

    client = scripted_client("reply(JSON.parse($stdin.gets)['id'], {content: [], pid: Process.pid})\nloop { sleep 1 }")
    client.start
    pid = client.call_tool("echo", {})["pid"]
    client.close
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  end

  def test_stdio_does_not_start_a_server_after_close
    transport = Nunki::MCP::Transports::Stdio.new(command: [RbConfig.ruby, "-e", "sleep"])
    transport.close
    assert_equal "MCP transport is closed", assert_raises(Nunki::Error) { transport.notify("jsonrpc" => "2.0") }.message
  end

  def test_stdio_messages_have_a_size
    transport = Nunki::MCP::Transports::Stdio.new(command: [RbConfig.ruby, "-e", "$stdin.read"])
    limit = Nunki::MCP::Transports::Stdio::MAX_MESSAGE_BYTES
    parts = Array.new(4, "a" * 1_000_000)
    message = ->(extra) { [*parts, "a" * (limit - JSON.generate([*parts, ""]).bytesize + extra)] }
    assert_nil transport.notify(message.call(0))
    assert_raises(Nunki::ProtocolError) { transport.notify(message.call(1)) }
  ensure
    transport&.close
  end

  def test_http_returns_a_response_while_the_stream_stays_open
    handler = http_handler do |message|
      body = lambda do |socket|
        socket.write(sse(jsonrpc: "2.0", id: message["id"], result: mcp_result(message)))
        sleep 3
      end
      ["200 OK", {"Content-Type" => "text/event-stream"}, body]
    end
    with_server(handler) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      client.start
      assert_equal "ok", client.call_tool("echo", {}).dig("content", 0, "text")
    end
  end

  def test_http_starts_a_new_session_when_the_old_one_expired
    sessions = 0
    expired = true
    handler = http_handler(session: -> { "session-#{sessions += 1}" }) do |message|
      if expired
        expired = false
        next ["404 Not Found", {}, "expired"]
      end
      ["200 OK", {"Content-Type" => "application/json"},
        JSON.generate(jsonrpc: "2.0", id: message["id"], result: mcp_result(message))]
    end
    with_server(handler) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      client.start
      assert_equal "ok", client.call_tool("echo", {}).dig("content", 0, "text")
      assert_equal 2, sessions

      requests = Array.new(server.requests.size) { server.requests.pop }
      assert_equal [nil, "session-1", "session-1", nil, "session-2", "session-2"],
        requests.map { |request| request[:headers]["mcp-session-id"] }
    end
  end

  def test_http_close_accepts_a_session_the_server_already_ended
    handler = http_handler(session: -> { "session-1" })
    with_server(handler) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      client.start
      assert_nil client.close
    end
  end

  def test_http_skips_what_is_not_the_response
    others = [{jsonrpc: "2.0", method: "notifications/message"}, {jsonrpc: "2.0", id: 99, result: {}}, {jsonrpc: "2.0", id: "s", method: "sampling/createMessage"}]
    handler = http_handler { |message| ["200 OK", {"Content-Type" => "text/event-stream"}, sse("", *others, jsonrpc: "2.0", id: message["id"], result: mcp_result(message))] }
    with_server(handler) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      client.start
      assert_equal "ok", client.call_tool("echo", {}).dig("content", 0, "text")

      sent = Array.new(server.requests.size) { JSON.parse(server.requests.pop[:body]) }
      assert_equal ["initialize", "notifications/initialized", "tools/call", nil], sent.map { |message| message["method"] }
      assert_equal ["s", -32_601], [sent.last["id"], sent.last.dig("error", "code")]
    end
  end

  def test_http_keeps_a_session_that_a_stream_opened
    handler = lambda do |request|
      message = JSON.parse(request[:body])
      next ["202 Accepted", {}, ""] unless message["id"]
      ["200 OK", {"Content-Type" => "text/event-stream", "MCP-Session-Id" => "session-1"}, sse(jsonrpc: "2.0", id: message["id"], result: mcp_result(message))]
    end
    with_server(handler) do |server|
      Nunki::MCP::Client.http(url: server.url, timeout: 2).start
      assert_equal [nil, "session-1"], Array.new(2) { server.requests.pop[:headers]["mcp-session-id"] }
    end
  end

  def test_http_only_repeats_a_request_after_its_session_expired
    {["500 Error", "session-1", {}] => 1, ["404 Not Found", nil, {}] => 1, ["500 Error", nil, {retries: 1, retry_base: 0}] => 2}.each do |(status, session, options), calls|
      handler = http_handler(session: session && -> { session }) { |_message| [status, {}, "no"] }
      with_server(handler) do |server|
        client = Nunki::MCP::Client.http(url: server.url, timeout: 2, **options)
        client.start
        error = assert_raises(Nunki::HTTPError) { client.call_tool("echo", {}) }
        assert_equal [Nunki::HTTPError, status.to_i], [error.class, error.status]
        assert_equal 2 + calls, server.requests.size
      end
    end
  end

  def test_http_close_reports_a_session_that_the_server_did_not_end
    {"405 Method Not Allowed" => nil, "500 Error" => 500}.each do |status, reported|
      handler = http_handler(session: -> { "session-1" })
      with_server(->(request) { request[:method] == "DELETE" ? [status, {}, ""] : handler.call(request) }) do |server|
        client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
        client.start
        reported ? assert_equal(reported, assert_raises(Nunki::HTTPError) { client.close }.status) : assert_nil(client.close)
      end
    end
  end

  def test_http_timeout_covers_requests_and_notifications
    release = Queue.new
    [true, false].each do |requests|
      handler = lambda do |request|
        message = JSON.parse(request[:body])
        release.pop if message.key?("id") == requests
        ["200 OK", {}, JSON.generate(jsonrpc: "2.0", id: message["id"], result: mcp_result(message))]
      end
      with_server(handler) do |server|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_raises(Nunki::Timeout) { Nunki::MCP::Client.http(url: server.url, timeout: 0.3).start }
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
      ensure
        release << true
      end
    end
  end

  def test_http_keeps_tools_whose_header_rules_only_later_versions_check
    tool = {name: "a", inputSchema: {type: "object", properties: {a: {type: "number", "x-mcp-header": "A"}}}}
    handler = http_handler { |message| ["200 OK", {}, JSON.generate(jsonrpc: "2.0", id: message["id"], result: {tools: [tool]})] }
    with_server(handler) do |server|
      client = Nunki::MCP::Client.http(url: server.url, timeout: 2)
      client.start
      assert_equal ["a"], client.tools.map { |value| value["name"] }
    end
  end

  private

  def scripted_client(body)
    script = <<~RUBY + body
      require "json"
      $stdout.sync = true
      $stdout.set_encoding("UTF-8")
      def reply(id, value) = puts(JSON.generate(jsonrpc: "2.0", id: id, result: value))
      reply(JSON.parse($stdin.gets)["id"], {protocolVersion: "2025-11-25", capabilities: {tools: {}}, serverInfo: {name: "scripted"}})
      $stdin.gets
    RUBY
    file = Tempfile.create(["mcp_server", ".rb"])
    file.write(script)
    file.close
    (@scripts ||= []) << file
    Nunki::MCP::Client.stdio(command: [RbConfig.ruby, file.path], timeout: 2)
  end

  # Answers initialize and notifications, 404 for DELETE, and leaves other requests to the block.
  def http_handler(session: nil)
    lambda do |request|
      next ["404 Not Found", {}, ""] if request[:method] == "DELETE"

      message = JSON.parse(request[:body])
      next ["202 Accepted", {}, ""] unless message["id"]
      next yield(message) unless message["method"] == "initialize"

      headers = {"Content-Type" => "application/json"}
      headers["MCP-Session-Id"] = session.call if session
      ["200 OK", headers, JSON.generate(jsonrpc: "2.0", id: message["id"], result: mcp_result(message))]
    end
  end

  def mcp_result(message)
    case message["method"]
    when "initialize"
      {protocolVersion: Nunki::MCP::PROTOCOL_VERSION, capabilities: {tools: {}, resources: {}, prompts: {}}, serverInfo: {name: "fake", version: "1"}}
    when "tools/list" then {tools: [{name: "echo", inputSchema: {type: "object"}}]}
    when "tools/call" then {content: [{type: "text", text: "ok"}]}
    when "resources/list" then {resources: [{uri: "memory://readme", name: "README"}]}
    when "resources/read" then {contents: [{uri: "memory://readme", text: "resource"}]}
    when "prompts/list" then {prompts: [{name: "review"}]}
    when "prompts/get" then {messages: [{role: "user", content: {type: "text", text: "prompt"}}]}
    else {}
    end
  end
end

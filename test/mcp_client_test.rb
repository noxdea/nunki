# frozen_string_literal: true

require "test_helper"

# How the client treats what a server answers, whatever carries the messages.
class MCPClientTest < Minitest::Test
  CAPABILITIES = {"tools" => {}, "resources" => {}, "prompts" => {}}.freeze

  # Answers initialize itself, and takes the reply to any other request from the block: a result, or a change to the whole response.
  class Transport
    attr_reader :requests, :notifications, :closed
    attr_writer :protocol_version

    def initialize(&answer)
      @answer = answer
      @requests = []
      @notifications = []
      @closed = 0
    end

    def request(message, timeout:)
      @requests << message
      response = {"jsonrpc" => "2.0", "id" => message["id"]}
      answer = @answer&.call(message)
      return response.merge(answer) if answer&.key?("jsonrpc") || answer&.key?("id") || answer&.key?("error")
      answer ||= {"protocolVersion" => "2025-11-25", "capabilities" => CAPABILITIES} if message["method"] == "initialize"
      response.merge("result" => answer)
    end

    def notify(message) = @notifications << message
    def close = @closed += 1
  end

  def test_each_step_runs_in_the_dispatch_and_closing_happens_once
    dispatched = 0
    transport = Transport.new { |message| {"tools" => []} if message["method"] == "tools/list" }
    client = Nunki::MCP::Client.new(transport, timeout: 1, dispatch: ->(&work) { (dispatched += 1) && work.call })
    assert_equal [{}, {}], [client.capabilities, client.server_info]

    client.start
    assert_empty client.tools
    2.times { client.close }
    assert_equal 4, dispatched
    assert_equal 1, transport.closed
    assert_match(/not started/, assert_raises(Nunki::Error) { client.tools }.message)
    assert_equal %w[initialize tools/list], transport.requests.map { |message| message["method"] }
    assert_equal 2, transport.requests.map { |message| message["id"] }.uniq.length
    assert_equal [{"jsonrpc" => "2.0", "method" => "notifications/initialized"}], transport.notifications
  end

  def test_a_client_closed_while_it_starts_does_not_start
    client = nil
    transport = Transport.new { |_message| client.close && nil }
    client = connect(transport)
    assert_match(/closed during/, assert_raises(Nunki::Error) { client.start }.message)
    assert_equal [{}, {}], [client.capabilities, client.server_info]
    assert_raises(Nunki::Error) { client.tools }
  end

  def test_a_timeout_cancels_the_request_except_for_initialize
    transport = Transport.new { |message| raise Nunki::Timeout, "late" if message["method"] == "tools/list" }
    client = started(transport)
    assert_raises(Nunki::Timeout) { client.tools }
    assert_equal({"jsonrpc" => "2.0", "method" => "notifications/cancelled", "params" => {requestId: transport.requests.last["id"], reason: "request timed out"}},
      transport.notifications.last)

    transport = Transport.new { |_message| raise Nunki::Timeout, "late" }
    assert_raises(Nunki::Timeout) { connect(transport).start }
    assert_empty transport.notifications
  end

  def test_responses_that_break_the_protocol_are_refused
    [{"jsonrpc" => "1.0", "result" => {"content" => []}}, {"id" => 99, "result" => {"content" => []}}, {"content" => {}}, {},
      {"error" => "no"}, {"error" => 1}, {"error" => {"code" => "1", "message" => "no"}}, {"error" => {"code" => 1, "message" => ""}}, {"error" => {"code" => 1}}].each do |answer|
      client = started(Transport.new { |message| answer if message["method"] == "tools/call" })
      assert_raises(Nunki::ProtocolError, answer.inspect) { client.call_tool("a", {}) }
    end
  end

  def test_errors_of_the_server_keep_their_code_and_data
    transport = Transport.new { |message| {"error" => {"code" => -32_602, "message" => "no", "data" => {"a" => [1]}}} if message["method"] == "tools/call" }
    client = started(transport)
    error = assert_raises(Nunki::MCP::RemoteError) { client.call_tool("a", {}) }

    assert_equal [-32_602, "no", {"a" => [1]}], [error.code, error.message, error.data]
    assert_equal %w[initialize tools/call], transport.requests.map { |message| message["method"] }
  end

  def test_results_are_frozen
    client = started(Transport.new { |message| {"tools" => [{"name" => "a", "inputSchema" => {"required" => ["b"]}}]} if message["method"] == "tools/list" })
    assert_predicate client.tools.first.dig("inputSchema", "required", 0), :frozen?
    assert_predicate client.capabilities["tools"], :frozen?
  end

  def test_lists_what_the_server_advertises_in_pages
    client = started(Transport.new { |message| {"protocolVersion" => "2025-11-25", "capabilities" => {}} if message["method"] == "initialize" })
    %i[tools resources prompts].each { |name| assert_match(/advertise/, assert_raises(Nunki::ProtocolError) { client.public_send(name) }.message) }

    [100, 101].each do |pages|
      client = started(list { |cursor| {"tools" => [tool("t#{cursor}")], "nextCursor" => (cursor + 1 < pages ? (cursor + 1).to_s : nil)} })
      if pages == 100
        assert_equal Array.new(100) { |index| "t#{index}" }, client.tools.map { |value| value["name"] }
      else
        assert_raises(Nunki::ProtocolError) { client.tools }
      end
    end
  end

  def test_lists_have_a_size
    sizes = ->(*lengths) { started(list { |cursor| {"tools" => Array.new(lengths[cursor], tool("a")), "nextCursor" => lengths[cursor + 1] && (cursor + 1).to_s} }) }
    assert_equal 10_000, sizes.call(5_000, 5_000).tools.length
    assert_raises(Nunki::ProtocolError) { sizes.call(5_000, 5_001).tools }

    cursor = ->(value) { started(Transport.new { |message| {"tools" => [], "nextCursor" => (value unless message["params"].key?(:cursor))} if message["method"] == "tools/list" }) }
    assert_empty cursor.call("1" * 4096).tools
    ["", "1" * 4097, 1].each { |value| assert_raises(Nunki::ProtocolError) { cursor.call(value).tools } }
  end

  def test_refuses_descriptors_without_a_name_or_schema
    tools = ->(value) { started(Transport.new { |message| {"tools" => [value]} if message["method"] == "tools/list" }).tools }
    assert_equal 4096, tools.call(tool("a" * 4096)).first["name"].length
    [1, {"name" => "a"}, {"name" => "a", "inputSchema" => []}, tool(""), tool("a" * 4097), tool(nil)].each do |value|
      assert_raises(Nunki::ProtocolError) { tools.call(value) }
    end
  end

  private

  def connect(transport) = Nunki::MCP::Client.new(transport, timeout: 1, dispatch: ->(&work) { work.call })
  def started(transport) = connect(transport).tap(&:start)
  def tool(name) = {"name" => name, "inputSchema" => {}}
  def list = Transport.new { |message| yield message["params"].fetch(:cursor, 0).to_i if message["method"] == "tools/list" }
end

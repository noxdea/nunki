# frozen_string_literal: true

require "test_helper"

class HTTPTest < Minitest::Test
  def test_retries_server_errors
    attempts = 0
    handler = lambda do |_request|
      attempts += 1
      attempts < 3 ? ["500 Error", {}, "retry"] : ["200 OK", {"Content-Type" => "application/json"}, '{"ok":true}']
    end
    with_server(handler) do |server|
      delays = []
      client = Nunki::HTTP::Client.new(endpoint: server.url, retries: 2)
      client.define_singleton_method(:wait_retry) { |seconds, _epoch| delays << seconds }
      result = client.post_json({test: true})

      assert_equal 3, attempts
      assert_equal [0.25, 0.5], delays
      assert_equal '{"ok":true}', result.body
    end
  end

  def test_reports_rate_limit_after_retries
    with_server(->(_) { ["429 Too Many Requests", {"Retry-After" => "2"}, "slow down"] }) do |server|
      error = assert_raises(Nunki::RateLimited) do
        Nunki::HTTP::Client.new(endpoint: server.url, retries: 0).post_json({})
      end

      assert_equal 2.0, error.retry_after
      assert_equal 1, server.requests.size
    end
  end

  def test_cancel_interrupts_backoff
    with_server(->(_) { ["500 Error", {}, "retry"] }) do |server|
      client = Nunki::HTTP::Client.new(endpoint: server.url, retries: 3, retry_base: 10)
      waiting = Queue.new
      client.define_singleton_method(:wait_retry) { |*arguments| (waiting << true) && super(*arguments) }
      result = Queue.new
      thread = Thread.new do
        client.post_json({})
      rescue => error
        result << error
      end
      waiting.pop
      sleep 0.1
      client.cancel

      assert thread.join(1), "cancel did not interrupt retry wait"
      assert_instance_of Nunki::Cancelled, result.pop
    end
  end

  def test_rejects_unsafe_endpoints_and_oversized_input
    assert_raises(Nunki::ProtocolError) { Nunki::HTTP::Client.new(endpoint: "file:///tmp/socket") }
    assert_raises(Nunki::ProtocolError) { Nunki::HTTP::Client.new(endpoint: "http://127.0.0.1:1", max_request_bytes: 16).post_json({value: "large"}) }

    with_server(->(_) { ["200 OK", {}, "large"] }) do |server|
      bounded = Nunki::HTTP::Client.new(endpoint: server.url, max_response_bytes: 4)
      assert_raises(Nunki::ProtocolError) { bounded.post_json({}) }
      exact = Nunki::HTTP::Client.new(endpoint: server.url, max_request_bytes: 17, max_response_bytes: 5)
      assert_equal "large", exact.post_json({value: "large"}).body
    end
  end

  def test_waits_as_long_as_the_server_asks_within_a_bound
    [["7", [7.0]], ["60", [60.0]], ["0", [0.25]], ["3600", []], [(Time.now + 30).httpdate, [30]]].each do |value, expected|
      attempts = 0
      handler = lambda do |_request|
        attempts += 1
        attempts == 1 ? ["429 Too Many Requests", {"Retry-After" => value}, "slow"] : ["200 OK", {}, "ok"]
      end
      with_server(handler) do |server|
        delays = []
        client = Nunki::HTTP::Client.new(endpoint: server.url, retries: 1)
        client.define_singleton_method(:wait_retry) { |seconds, _epoch| delays << seconds }
        if expected.empty?
          assert_equal 3600.0, assert_raises(Nunki::RateLimited) { client.post_json({}) }.retry_after
        else
          assert_equal "ok", client.post_json({}).body
        end
        assert_equal expected.length, delays.length
        expected.zip(delays) { |wanted, actual| assert_in_delta wanted, actual, 5 }
      end
    end
  end

  def test_timeout_bounds_a_response_that_keeps_arriving
    body = lambda do |socket|
      100.times do
        socket.write(": keepalive\n\n")
        sleep 0.05
      end
    end
    with_server(->(_) { ["200 OK", {"Content-Type" => "text/event-stream"}, body] }) do |server|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(Nunki::Timeout) { Nunki::HTTP::Client.new(endpoint: server.url).post_json({}, timeout: 0.3) }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
    end
  end

  def test_error_messages_contain_the_explanation_of_the_provider
    {'{"type":"error","error":{"type":"x","message":"no model"}}' => ": no model", '[{"error":{"message":"no key"}}]' => ": no key",
     '{"error":"not found"}' => ": not found", '{"message":"bad"}' => ": bad", "<html>" => "", "" => "", "[]" => ""}.each do |body, reason|
      assert_equal "HTTP request failed with status 400#{reason}", Nunki::HTTPError.new(400, body).message
      assert_equal "HTTP request failed with status 429#{reason}", Nunki::RateLimited.new(body).message
    end
    assert_equal "HTTP request failed with status 500", Nunki::HTTPError.new(500).message
    assert_equal "HTTP request failed with status 500: #{"a" * 500}", Nunki::HTTPError.new(500, JSON.generate(message: "a" * 501)).message
  end

  def test_keeps_the_body_of_an_error_sent_as_an_event_stream
    with_server(->(_) { ["400 Bad Request", {"Content-Type" => "text/event-stream"}, "data: 理由\n\n"] }) do |server|
      error = assert_raises(Nunki::HTTPError) { Nunki::HTTP::Client.new(endpoint: server.url).post_json({}) }
      assert_equal "data: 理由\n\n", error.body
    end
  end

  def test_wraps_malformed_http
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      nil until socket.gets == "\r\n"
      socket.read(2)
      socket.write("garbage\r\n\r\n")
      socket.close
    end
    client = Nunki::HTTP::Client.new(endpoint: "http://127.0.0.1:#{server.addr[1]}/")
    assert_raises(Nunki::Error) { client.post_json({}) }
  ensure
    thread&.join(1)
    server&.close
  end

  def test_connects_to_an_ipv6_literal
    server = begin
      TCPServer.new("::1", 0)
    rescue SystemCallError, SocketError
      skip "IPv6 loopback is unavailable"
    end
    thread = Thread.new do
      socket = server.accept
      nil until socket.gets == "\r\n"
      socket.read(2)
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      socket.close
    end
    assert_equal "ok", Nunki::HTTP::Client.new(endpoint: "http://[::1]:#{server.addr[1]}/").post_json({}).body
  ensure
    thread&.kill
    server&.close
  end

  def test_waits_before_a_retry_unless_that_takes_too_long
    attempts = 0
    handler = lambda do |_request|
      attempts += 1
      attempts.odd? ? ["429 Too Many Requests", {"Retry-After" => attempts == 1 ? "0.3" : "20"}, "slow"] : ["200 OK", {}, "ok"]
    end
    with_server(handler) do |server|
      client = Nunki::HTTP::Client.new(endpoint: server.url, retries: 1, retry_base: 0)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal "ok", client.post_json({}, timeout: 10).body
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.3
      assert_raises(Nunki::RateLimited) { client.post_json({}, timeout: 10) }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    end
  end

  def test_a_server_that_sends_nothing_is_left_after_the_timeout
    [[{}, {timeout: 0.2}], [{read_timeout: 0.2}, {}]].each do |options, request|
      with_silent_server do |server|
        client = Nunki::HTTP::Client.new(endpoint: server.url, retries: 0, **options)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_raises(Nunki::Timeout) { client.post_json({}, **request) }
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
      end
    end
  end

  def test_cancel_interrupts_a_server_that_sends_nothing
    with_silent_server do |server|
      client = Nunki::HTTP::Client.new(endpoint: server.url, retries: 0)
      thread = Thread.new do
        client.post_json({})
      rescue Nunki::Error => error
        error
      end
      server.requests.pop
      client.cancel
      assert thread.join(2), "cancel did not interrupt a silent response"
      assert_instance_of Nunki::Cancelled, thread.value
    end
  end

  def test_status_decides_between_a_result_and_an_error
    ["200 OK", "299 Fine"].each do |status|
      with_server(->(_) { [status, {}, "body"] }) do |server|
        assert_equal [status.to_i, "body"], Nunki::HTTP::Client.new(endpoint: server.url).delete.to_h.values_at(:status, :body)
      end
    end
    with_server(->(_) { ["300 Multiple Choices", {}, "body"] }) do |server|
      assert_equal 300, assert_raises(Nunki::HTTPError) { Nunki::HTTP::Client.new(endpoint: server.url).post_json({}) }.status
    end
  end

  def test_requests_name_their_path_query_and_type
    with_server(->(_) { ["200 OK", {}, ""] }) do |server|
      base = server.url.delete_suffix("/api")
      {base => "/", "#{base}/a" => "/a", "#{base}?b=1" => "/?b=1", "#{base}/a?b=1" => "/a?b=1"}.each do |endpoint, path|
        Nunki::HTTP::Client.new(endpoint: endpoint).post_json({})
        request = server.requests.pop
        assert_equal [path, "application/json"], [request[:path], request[:headers]["content-type"]]
      end
      Nunki::HTTP::Client.new(endpoint: base).post_json({}, headers: {"Content-Type" => "application/x+json"})
      assert_equal "application/x+json", server.requests.pop[:headers]["content-type"]
    end
  end

  def test_returns_and_yields_the_events_of_a_stream
    with_server(->(_) { ["200 OK", {"Content-Type" => "text/event-stream"}, "data: one\n\ndata: two"] }) do |server|
      client = Nunki::HTTP::Client.new(endpoint: server.url)
      yielded = []
      result = client.post_json({}) { |event, _headers| yielded << event.data }

      assert_equal [%w[one two], %w[one two], ""], [yielded, result.events.map(&:data), result.body]
      assert_equal %w[one two], client.post_json({}).events.map(&:data)
    end
  end

  def test_https_does_not_fall_back_to_plain_http
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      socket.close
    end
    assert_raises(Nunki::Error) { Nunki::HTTP::Client.new(endpoint: "https://127.0.0.1:#{server.addr[1]}/").post_json({}) }
  ensure
    thread&.join(1)
    server&.close
  end
  private

  def with_silent_server
    release = Queue.new
    with_server(->(_) { release.pop && ["200 OK", {}, ""] }) do |server|
      yield server
    ensure
      release << true
    end
  end
end

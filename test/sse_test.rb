# frozen_string_literal: true

require "test_helper"

class SSETest < Minitest::Test
  def test_parses_split_multiline_events
    parser = Nunki::SSE::Parser.new

    assert_empty parser.feed("event: message\r\ndata: one")
    event = parser.feed("\ndata: two\r\nid: 7\r\nretry: 25\r\n\r\n").fetch(0)

    assert_equal "message", event.event
    assert_equal "one\ntwo", event.data
    assert_equal "7", event.id
    assert_equal 25, event.retry
  end

  def test_limits_event_size
    parser = Nunki::SSE::Parser.new(max_event_bytes: 4)

    assert_raises(Nunki::ProtocolError) { parser.feed("data: too large") }
  end

  def test_split_points_and_line_endings_do_not_change_events
    source = "\uFEFFevent: 日\r\ndata: こんにちは🙂\r\n\r\ndata: a\rdata: b\r\r: ping\ndata: c\n\n"
    expected = [["日", "こんにちは🙂"], [nil, "a\nb"], [nil, "c"]]

    [[source], source.b.each_char.to_a, source.b.scan(/.{1,7}/mn)].each do |chunks|
      parser = Nunki::SSE::Parser.new
      events = chunks.flat_map { |chunk| parser.feed(chunk) } + parser.finish
      assert_equal expected, events.map { |event| [event.event, event.data] }
      assert(events.all? { |event| event.data.encoding == Encoding::UTF_8 })
    end
  end
end

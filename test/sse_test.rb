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
    assert_empty Nunki::SSE::Parser.new(max_event_bytes: 4).feed("data")
    parser = Nunki::SSE::Parser.new(max_event_bytes: 15)
    parser.feed("data: 123456\ndata: 789")
    assert_raises(Nunki::ProtocolError) { parser.feed("0") }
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

  def test_keeps_fields_within_their_event
    parser = Nunki::SSE::Parser.new
    events = parser.feed("event: a\nid: 1\nretry: 2\ndata: x\n\ndata: y\n\n")

    assert_equal [["a", "x", "1", 2], [nil, "y", nil, nil]], events.map(&:to_h).map { |event| event.values_at(:event, :data, :id, :retry) }
    assert_empty parser.feed(": ping\n\n\n")
    assert_equal ["a"], parser.feed("data: a\n\uFEFFdata: b\n\n").map(&:data)
  end

  def test_an_empty_chunk_does_not_split_a_line_ending
    parser = Nunki::SSE::Parser.new
    assert_equal ["a\nb"], ["data: a\r", "", "\ndata: b\n\n"].flat_map { |chunk| parser.feed(chunk) }.map(&:data)
  end

  def test_finish_returns_the_event_that_no_blank_line_ended
    ["data: a", "data: a\n"].each do |source|
      parser = Nunki::SSE::Parser.new
      assert_empty parser.feed(source)
      assert_equal ["a"], parser.finish.map(&:data)
      assert_empty parser.finish
      assert_equal ["b"], parser.feed("data: b\n\n").map(&:data)
    end
    assert_empty Nunki::SSE::Parser.new.finish
  end
end

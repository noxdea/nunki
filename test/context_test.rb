# frozen_string_literal: true

require "test_helper"

class ContextTest < Minitest::Test
  def test_estimates_and_truncates_oldest_messages
    messages = [nunki_message(:user, "a" * 20), nunki_message(:assistant, "b" * 20), nunki_message(:user, "latest")]

    assert_operator Nunki.estimate_tokens(messages), :>, 10
    assert_equal [messages.last], Nunki.truncate(messages, max_tokens: 4)
  end

  def test_rejects_an_invalid_part
    invalid = Nunki::Part.new(type: :tool_use, text: nil, tool_name: "run", tool_input: [], tool_use_id: "1")

    assert_raises(Nunki::ProtocolError) do
      Nunki.truncate([Nunki::Message.new(role: :assistant, content: [invalid])], max_tokens: 20)
    end
  end

  def test_value_construction_is_consistent_on_supported_rubies
    assert_raises(ArgumentError) { Nunki::Part.new(type: :text, text: "missing fields") }
    assert_raises(ArgumentError) { text("ok").with(unknown: true) }
  end

  def test_truncation_does_not_leave_a_result_without_its_request
    call = Nunki::Part.new(type: :tool_use, text: nil, tool_name: "run", tool_input: {"a" => "b" * 200}, tool_use_id: "1")
    result = Nunki::Part.new(type: :tool_result, text: "ok", tool_name: nil, tool_input: nil, tool_use_id: "1")
    messages = [
      nunki_message(:user, "go"),
      Nunki::Message.new(role: :assistant, content: [call]),
      Nunki::Message.new(role: :tool, content: [result]),
      nunki_message(:user, "latest")
    ]

    assert_equal [messages.last], Nunki.truncate(messages, max_tokens: 20)
    assert_equal messages, Nunki.truncate(messages, max_tokens: 200)
  end

  def test_truncation_does_not_leave_a_provider_result_without_its_request
    block = ->(extra) { text(nil).with(type: :provider, extra: extra) }
    call = block.call({"type" => "server_tool_use", "id" => "s", "input" => {"q" => "b" * 200}})
    result = block.call({"type" => "web_search_tool_result", "tool_use_id" => "s", "content" => []})
    assistant = ->(*parts) { Nunki::Message.new(role: :assistant, content: parts) }
    latest = nunki_message(:user, "latest")

    assert_equal [latest], Nunki.truncate([assistant.call(call), assistant.call(result), latest], max_tokens: 50)
    paired = [assistant.call(call, result), latest]
    assert_equal paired, Nunki.truncate([nunki_message(:user, "a" * 400), *paired], max_tokens: 150)
  end

  # The signature covers the messages before the block, so it is invalid once they are gone.
  def test_truncation_removes_thinking_that_followed_dropped_messages
    thinking = text("").with(type: :thinking, signature: "s")
    messages = [
      nunki_message(:user, "a" * 400),
      Nunki::Message.new(role: :assistant, content: [thinking, text("answer")]),
      Nunki::Message.new(role: :assistant, content: [thinking.with(type: :redacted_thinking)]),
      nunki_message(:user, "latest")
    ]

    assert_equal messages, Nunki.truncate(messages, max_tokens: 1_000)
    assert_equal [nunki_message(:assistant, "answer"), messages.last], Nunki.truncate(messages, max_tokens: 30)
    unsigned = [messages[0], nunki_message(:assistant, "why").with(content: [thinking.with(signature: nil)]), messages.last]
    assert_equal unsigned.drop(1), Nunki.truncate(unsigned, max_tokens: 30)
  end
end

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
end

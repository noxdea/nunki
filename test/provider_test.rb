# frozen_string_literal: true

require "test_helper"

class ProviderTest < Minitest::Test
  def test_openai_streams_text_and_returns_tool_calls
    chunks = [
      {choices: [{delta: {content: "hello "}}]},
      {choices: [{delta: {content: "world", tool_calls: [{index: 0, id: "call-1", function: {name: "wea", arguments: '{"city"'}}]}}]},
      {choices: [{delta: {tool_calls: [{index: 0, function: {name: "ther", arguments: ':"Tokyo"}'}}]}, finish_reason: "tool_calls"}]},
      {choices: [], usage: {prompt_tokens: 12, completion_tokens: 5}},
      "[DONE]"
    ]
    handler = lambda do |_request|
      ["200 OK", {"Content-Type" => "text/event-stream"}, sse(*chunks)]
    end

    with_server(handler) do |server|
      provider = Nunki::Provider.build(:openai, endpoint: server.url, api_key: "secret", model: "model")
      streamed = []
      response = provider.complete([nunki_message(:user, "weather")], tools: [weather_tool]) { |part| streamed << part }
      request = server.requests.pop

      assert_equal "Bearer secret", request[:headers]["authorization"]
      assert_equal ["hello ", "world"], streamed.select { |part| part.type == :text }.map(&:text)
      assert_equal "hello world", response.message.content[0].text
      assert_equal "weather", response.message.content[1].tool_name
      assert_equal({"city" => "Tokyo"}, response.message.content[1].tool_input)
      assert_equal [12, 5], [response.usage.input_tokens, response.usage.output_tokens]

      tool_result = Nunki::Part.new(type: :tool_result, text: "sunny", tool_name: nil,
        tool_input: nil, tool_use_id: "call-1")
      provider.complete([
        nunki_message(:user, "weather"),
        response.message,
        Nunki::Message.new(role: :tool, content: [tool_result])
      ])
      follow_up = JSON.parse(server.requests.pop[:body])
      assert_equal "call-1", follow_up.dig("messages", 2, "tool_call_id")
      assert_equal "sunny", follow_up.dig("messages", 2, "content")
    end
  end

  def test_local_openai_compatible_endpoint_does_not_add_credentials
    body = JSON.generate(choices: [{message: {content: "ok"}, finish_reason: "stop"}])
    with_server(->(_) { ["200 OK", {"Content-Type" => "application/json"}, body] }) do |server|
      provider = Nunki::Provider.build(:local, endpoint: server.url, model: "local")
      response = provider.complete([nunki_message(:user, "hello")])
      request = server.requests.pop

      refute request[:headers].key?("authorization")
      assert_equal "ok", response.message.content.first.text
    end
  end

  def test_anthropic_streams_text_and_tool_input
    chunks = [
      {type: "message_start", message: {usage: {input_tokens: 8}}},
      {type: "content_block_start", index: 0, content_block: {type: "text", text: ""}},
      {type: "content_block_delta", index: 0, delta: {type: "text_delta", text: "hello"}},
      {type: "content_block_stop", index: 0},
      {type: "content_block_start", index: 1, content_block: {type: "tool_use", id: "tool-1", name: "weather", input: {}}},
      {type: "content_block_delta", index: 1, delta: {type: "input_json_delta", partial_json: '{"city":"Paris"}'}},
      {type: "content_block_stop", index: 1},
      {type: "message_delta", delta: {stop_reason: "tool_use"}, usage: {output_tokens: 4}},
      {type: "message_stop"}
    ]
    with_server(->(_) { ["200 OK", {"Content-Type" => "text/event-stream"}, sse(*chunks)] }) do |server|
      provider = Nunki::Provider.build(:anthropic, endpoint: server.url, api_key: "secret", model: "model")
      response = provider.complete([nunki_message(:user, "weather")], tools: [weather_tool])
      request = server.requests.pop

      assert_equal "secret", request[:headers]["x-api-key"]
      assert_equal "2023-06-01", request[:headers]["anthropic-version"]
      assert_equal "hello", response.message.content[0].text
      assert_equal({"city" => "Paris"}, response.message.content[1].tool_input)
      assert_equal [8, 4], [response.usage.input_tokens, response.usage.output_tokens]
    end
  end

  def test_validates_context_budget_and_unknown_provider
    assert_raises(Nunki::ProtocolError) do
      Nunki::Provider.build(:unknown, endpoint: "https://example.test", model: "model")
    end

    provider = Nunki::Provider.build(:local, endpoint: "https://example.test", model: "model", context_limit: 10)
    assert_match(/exceed max_tokens/, assert_raises(Nunki::ProtocolError) { provider.complete([nunki_message(:user, "hello")], max_tokens: 10) }.message)
  end

  def test_context_limit_drops_old_messages
    latest = nunki_message(:user, "hi")
    complete_with(sse("[DONE]"), messages: [nunki_message(:user, "a" * 400), latest], context_limit: 60, max_tokens: 50) do |_, request|
      assert_equal ["hi"], request["messages"].map { |message| message["content"] }
    end
  end

  def test_requests_ask_for_a_stream_and_carry_the_system_prompt
    {"openai-compatible" => sse("[DONE]"), openai: sse("", "[DONE]"), anthropic: sse("", type: "message_stop")}.each do |kind, body|
      complete_with(body, kind: kind, system: "Be brief") do |_, request|
        assert_equal [true, "model"], request.values_at("stream", "model")
        texts = request["messages"].map { |message| message["content"] }
        assert_equal ["Be brief", "hi"], kind == :anthropic ? [request["system"], texts[0][0]["text"]] : texts
      end
      complete_with(body, kind: kind) { |_, request| assert_equal [false, 1], [request.key?("system"), request["messages"].length] }
    end
  end

  def test_cancel_interrupts_an_active_stream
    started = Queue.new
    body = lambda do |socket|
      socket.write(sse(choices: [{delta: {content: "first"}}]))
      started << true
      100.times do
        sleep 0.02
        socket.write(": keepalive\n\n")
      end
    end
    handler = ->(_) { ["200 OK", {"Content-Type" => "text/event-stream"}, body] }

    with_server(handler) do |server|
      provider = Nunki::Provider.build(:local, endpoint: server.url, model: "model")
      result = Queue.new
      thread = Thread.new do
        provider.complete([nunki_message(:user, "hello")])
      rescue => error
        result << error
      end
      started.pop
      provider.cancel

      assert thread.join(1), "cancel did not interrupt active response"
      assert_instance_of Nunki::Cancelled, result.pop
    end
  end

  def test_streams_non_ascii_text
    openai = sse({choices: [{delta: {content: "こんにちは🙂"}, finish_reason: "stop"}]}, "[DONE]")
    anthropic = sse(
      {type: "message_start", message: {usage: {input_tokens: 1}}},
      {type: "content_block_start", index: 0, content_block: {type: "text", text: ""}},
      {type: "content_block_delta", index: 0, delta: {type: "text_delta", text: "こんにちは🙂"}},
      {type: "content_block_stop", index: 0}, {type: "message_stop"}
    )
    {openai: openai, anthropic: anthropic}.each do |kind, body|
      complete_with(body, kind: kind) { |response, _| assert_equal "こんにちは🙂", response.message.content[0].text }
    end
  end

  def test_rejects_a_stream_that_ends_early
    openai = sse(choices: [{delta: {tool_calls: [{index: 0, id: "1", function: {name: "rm", arguments: "{}"}}]}}])
    anthropic = sse(
      {type: "message_start", message: {usage: {input_tokens: 1}}},
      {type: "content_block_start", index: 0, content_block: {type: "text", text: "half"}}
    )
    {openai: openai, anthropic: anthropic}.each do |kind, body|
      assert_raises(Nunki::Error) { complete_with(body, kind: kind) }
    end
  end

  def test_openai_reports_stream_errors
    error = assert_raises(Nunki::Error) { complete_with(sse({error: {message: "overloaded"}}, "[DONE]")) }
    assert_equal "overloaded", error.message
    error = assert_raises(Nunki::Error) { complete_with(sse(type: "error", error: {type: "overloaded_error", message: "busy"}), kind: :anthropic) }
    assert_equal "busy", error.message
  end

  def test_openai_asks_for_usage_and_accepts_empty_tool_arguments
    body = sse({choices: [{delta: {tool_calls: [{index: 0, id: "1", function: {name: "now", arguments: ""}}]},
                           finish_reason: "tool_calls"}]})
    complete_with(body) do |response, request|
      assert_equal({}, response.message.content[0].tool_input)
      assert_equal({"include_usage" => true}, request["stream_options"])
    end
  end

  def test_anthropic_uses_cumulative_usage
    body = sse(
      {type: "message_start", message: {usage: {input_tokens: 10, output_tokens: 1}}},
      {type: "message_delta", delta: {stop_reason: "end_turn"}, usage: {input_tokens: 25, output_tokens: 7}},
      {type: "message_stop"}
    )
    complete_with(body, kind: :anthropic) do |response, _|
      assert_equal [25, 7], [response.usage.input_tokens, response.usage.output_tokens]
    end
  end

  def test_anthropic_adds_only_the_deltas_that_fit_their_block
    body = sse(
      {type: "content_block_start", index: 0, content_block: {type: "text", text: "a"}},
      {type: "content_block_delta", index: 0, delta: {type: "text_delta", text: "b"}},
      {type: "content_block_delta", index: 9, delta: {type: "text_delta", text: "lost"}},
      {type: "content_block_start", index: 1, content_block: {type: "compaction", content: "c"}},
      {type: "content_block_delta", index: 1, delta: {type: "text_delta", text: "lost"}},
      {type: "content_block_stop", index: 0}, {type: "content_block_stop", index: 1}, {type: "message_stop"}
    )
    seen = []
    complete_with(body, kind: :anthropic, stream: ->(part) { seen << part.text }) do |response, _|
      assert_equal ["ab", nil], response.message.content.map(&:text)
      assert_equal [{}, {"type" => "compaction", "content" => "c"}], response.message.content.map(&:extra)
    end
    assert_equal %w[a b], seen
  end

  def test_events_of_another_shape_are_refused
    calls = ->(*values) { {choices: [{delta: {tool_calls: values}}]} }
    start = ->(block) { {type: "content_block_start", index: 0, content_block: block} }
    {
      openai: [{choices: [1]}, calls.call(1), calls.call({id: "1"}), calls.call({index: "0"}), calls.call({index: -1})],
      anthropic: [start.call(1), start.call({type: "text", text: 1}), start.call({type: "thinking", signature: 1}), {type: "content_block_start", content_block: {type: "text"}}]
    }.each do |kind, events|
      events.each { |event| assert_raises(Nunki::ProtocolError, event.inspect) { complete_with(sse(event), kind: kind) } }
    end

    deltas = {thinking_delta: {thinking: "a"}, signature_delta: {signature: "s"}}
    body = sse(start.call({type: "thinking"}), *deltas.map { |type, fields| {type: "content_block_delta", index: 0, delta: {type: type, **fields}} },
      {type: "content_block_stop", index: 0}, {type: "message_stop"})
    complete_with(body, kind: :anthropic) { |response, _| assert_equal [["a", "s"]], response.message.content.map { |part| [part.text, part.signature] } }
  end

  def test_anthropic_thinking_returns_with_the_tool_result
    blocks = [
      {"type" => "thinking", "thinking" => "Look it up.", "signature" => "sig=="},
      {"type" => "redacted_thinking", "data" => "opaque"},
      {"type" => "tool_use", "id" => "1", "name" => "weather", "input" => {"city" => "Paris"}}
    ]
    streamed = sse(
      {type: "message_start", message: {usage: {input_tokens: 1}}},
      {type: "content_block_start", index: 0, content_block: {type: "thinking", thinking: "", signature: ""}},
      {type: "content_block_delta", index: 0, delta: {type: "thinking_delta", thinking: ""}},
      {type: "content_block_delta", index: 0, delta: {type: "thinking_delta", thinking: "Look "}},
      {type: "content_block_delta", index: 0, delta: {type: "thinking_delta", thinking: "it up."}},
      {type: "content_block_delta", index: 0, delta: {type: "signature_delta", signature: "sig=="}},
      {type: "content_block_stop", index: 0},
      {type: "content_block_start", index: 1, content_block: {type: "redacted_thinking", data: "opaque"}},
      {type: "content_block_delta", index: 1, delta: {type: "thinking_delta", thinking: "", estimated_tokens: 50}},
      {type: "content_block_stop", index: 1},
      {type: "content_block_start", index: 2, content_block: {type: "tool_use", id: "1", name: "weather", input: {}}},
      {type: "content_block_delta", index: 2, delta: {type: "input_json_delta", partial_json: '{"city":"Paris"}'}},
      {type: "content_block_stop", index: 2},
      {type: "message_delta", delta: {stop_reason: "tool_use"}}, {type: "message_stop"}
    )
    {streamed => "text/event-stream", JSON.generate(content: blocks, stop_reason: "tool_use") => "application/json"}.each do |body, type|
      seen = []
      message = nil
      complete_with(body, kind: :anthropic, type: type, stream: ->(part) { seen << part }) { |response, _| message = response.message }
      assert_equal "Look it up.", seen.select { |part| part.type == :thinking }.map(&:text).join
      assert_equal %i[thinking tool_use], seen.map(&:type).uniq

      complete_with(sse(type: "message_stop"), kind: :anthropic, messages: [message]) do |_, request|
        assert_equal blocks, request["messages"][0]["content"]
      end
      complete_with(sse("[DONE]"), messages: [message]) do |_, request|
        assert_nil request["messages"][0]["content"]
        assert_equal "weather", request["messages"][0]["tool_calls"][0]["function"]["name"]
      end
    end
  end

  def test_yields_parts_of_a_response_that_was_not_streamed
    bodies = {
      openai: {choices: [{message: {content: "ok"}, finish_reason: "stop"}]},
      anthropic: {content: [{type: "thinking", thinking: "", signature: "s"}, {type: "server_tool_use"}, {type: "text", text: "ok"}], stop_reason: "end_turn"}
    }
    bodies.each do |kind, body|
      streamed = []
      complete_with(JSON.generate(body), kind: kind, type: "application/json", stream: ->(part) { streamed << part.text }) do |response, _|
        assert_equal ["ok"], response.message.content.select { |part| part.type == :text }.map(&:text)
        assert_equal({openai: "stop", anthropic: "end_turn"}[kind], response.finish_reason)
      end
      assert_equal ["ok"], streamed
    end
  end

  def test_one_history_with_parallel_tool_results_works_with_both_providers
    result = ->(id) { Nunki::Part.new(type: :tool_result, text: "r#{id}", tool_name: nil, tool_input: nil, tool_use_id: id) }
    separate = %w[1 2].map { |id| Nunki::Message.new(role: :tool, content: [result.call(id)]) }
    together = [Nunki::Message.new(role: :tool, content: %w[1 2].map(&result))]

    [separate, together].each do |history|
      complete_with(sse("[DONE]"), messages: history) do |_, request|
        assert_equal [%w[tool 1], %w[tool 2]], request["messages"].map { |m| m.values_at("role", "tool_call_id") }
      end
      complete_with(sse(type: "message_stop"), kind: :anthropic, messages: history) do |_, request|
        assert_equal ["user"], request["messages"].map { |m| m["role"] }
        assert_equal %w[1 2], request["messages"][0]["content"].map { |part| part["tool_use_id"] }
      end
    end
  end

  def test_parameters_extend_and_replace_request_fields
    parameters = {temperature: 0.2, "max_tokens" => nil, max_completion_tokens: 50}
    complete_with(sse("[DONE]"), parameters: parameters) do |_, request|
      assert_equal [0.2, 50], request.values_at("temperature", "max_completion_tokens")
      refute request.key?("max_tokens")
    end
    complete_with(sse(type: "message_stop"), kind: :anthropic, parameters: {tool_choice: {type: "none"}}) do |_, request|
      assert_equal({"type" => "none"}, request["tool_choice"])
    end
    %i[model messages system tools stream].each do |name|
      assert_raises(Nunki::ProtocolError) { complete_with(sse("[DONE]"), parameters: {name => nil}) }
    end
  end

  def test_a_tool_request_cut_short_is_left_out
    cut = '{"city":"Par'
    whole = '{"city":"Par"}'
    [cut, whole].each do |json|
      anthropic = ->(reason) { sse(
        {type: "content_block_start", index: 0, content_block: {type: "text", text: "hm"}}, {type: "content_block_stop", index: 0},
        {type: "content_block_start", index: 1, content_block: {type: "tool_use", id: "1", name: "weather", input: {}}},
        {type: "content_block_delta", index: 1, delta: {type: "input_json_delta", partial_json: json}}, {type: "content_block_stop", index: 1},
        {type: "message_delta", delta: {stop_reason: reason}}, {type: "message_stop"}
      ) }
      openai = ->(reason) { sse({choices: [{delta: {content: "hm", tool_calls: [{index: 0, id: "1", function: {name: "weather", arguments: json}}]}, finish_reason: reason}]}, "[DONE]") }
      {anthropic: [anthropic, "max_tokens"], openai: [openai, "length"]}.each do |kind, (body, reason)|
        seen = []
        complete_with(body.call(reason), kind: kind, stream: ->(part) { seen << part.type }) do |response, _|
          assert_equal [reason, %i[text]], [response.finish_reason, response.message.content.map(&:type)]
        end
        assert_equal %i[text], seen
      end
    end
    tool = {id: "1", function: {name: "weather", arguments: cut}}
    complete_with(JSON.generate(choices: [{message: {content: "hm", tool_calls: [tool]}, finish_reason: "length"}]), type: "application/json") do |response, _|
      assert_equal %i[text], response.message.content.map(&:type)
    end
    complete_with(JSON.generate(content: [{type: "tool_use", id: "1", name: "weather", input: {}}], stop_reason: "max_tokens"), kind: :anthropic, type: "application/json") do |response, _|
      assert_empty response.message.content
    end
  end

  SEARCH = [
    {"type" => "compaction", "content" => "So far"},
    {"type" => "server_tool_use", "id" => "s1", "name" => "web_search", "input" => {"query" => "ruby"}},
    {"type" => "web_search_tool_result", "tool_use_id" => "s1", "content" => [{"type" => "web_search_result", "encrypted_content" => "x=="}]},
    {"type" => "text", "text" => "Ruby 4", "citations" => [{"encrypted_index" => "1"}, {"encrypted_index" => "2"}]},
    {"type" => "tool_use", "id" => "1", "name" => "weather", "input" => {"city" => "Paris"}, "caller" => {"type" => "direct"}},
    {"type" => "server_tool_use", "id" => "s2", "name" => "web_search", "input" => {}}
  ].freeze

  def test_anthropic_blocks_of_other_types_return_unchanged
    start = ->(index, block) { {type: "content_block_start", index: index, content_block: block} }
    delta = ->(index, type, fields) { {type: "content_block_delta", index: index, delta: {type: type, **fields}} }
    streamed = ->(reason) { sse(
      {type: "message_start", message: {id: "m", content: [], stop_reason: nil, usage: {input_tokens: 1}}},
      start.(0, {type: "compaction", content: nil}), delta.(0, "compaction_delta", content: "So far"),
      start.(1, SEARCH[1].merge("input" => {})), delta.(1, "input_json_delta", partial_json: '{"query":'),
      delta.(1, "input_json_delta", partial_json: '"ruby"}'),
      start.(2, SEARCH[2]),
      start.(3, {type: "text", text: "", citations: nil}), delta.(3, "text_delta", text: "Ruby 4"),
      *SEARCH[3]["citations"].map { |citation| delta.(3, "citations_delta", citation: citation) },
      start.(4, SEARCH[4].merge("input" => {})), delta.(4, "input_json_delta", partial_json: '{"city":"Paris"}'),
      start.(5, SEARCH[5]), delta.(5, "input_json_delta", partial_json: reason == "max_tokens" ? '{"qu' : ""),
      *6.times.map { |index| {type: "content_block_stop", index: index} },
      {type: "message_delta", delta: {stop_reason: reason, container: {id: "c"}}, usage: {output_tokens: 2}}, {type: "message_stop"}
    ) }
    plain = ->(reason) { JSON.generate(type: "message", id: "m", content: SEARCH, stop_reason: reason, container: {id: "c"}, usage: {input_tokens: 1, output_tokens: 2}) }

    {streamed => "text/event-stream", plain => "application/json"}.each do |body, type|
      {"tool_use" => SEARCH, "max_tokens" => SEARCH[0..3]}.each do |reason, blocks|
        seen = []
        message = nil
        complete_with(body.call(reason), kind: :anthropic, type: type, stream: ->(part) { seen << part.type }) do |response, _|
          message = response.message
          assert_equal({"id" => "m", "container" => {"id" => "c"}, "usage" => {"input_tokens" => 1, "output_tokens" => 2}}, response.details)
        end
        assert_equal reason == "tool_use" ? %i[text tool_use] : %i[text], seen
        complete_with(sse(type: "message_stop"), kind: :anthropic, messages: [message]) do |_, request|
          assert_equal blocks, request["messages"][0]["content"]
        end
        complete_with(sse("[DONE]"), messages: [message]) { |_, request| assert_equal "Ruby 4", request["messages"][0]["content"] }
      end
    end
  end

  def test_reasoning_of_openai_compatible_servers_returns_with_the_tool_result
    signature = {"google" => {"thought_signature" => "s=="}}
    call = {"id" => "1", "type" => "function", "function" => {"name" => "weather", "arguments" => '{"city":"Paris"}'}, "extra_content" => signature}
    {%w[reasoning_content] => "reasoning_content", %w[reasoning] => "reasoning", %w[reasoning reasoning_content] => "reasoning_content"}.each do |names, sent|
      chunk = ->(text) { {choices: [{delta: names.to_h { |name| [name, text] }.merge(content: nil)}]} }
      streamed = sse(chunk.call("Look "), chunk.call("it up."), chunk.call(nil),
        {choices: [{delta: {tool_calls: [call.merge(index: 0)]}, finish_reason: "tool_calls"}]}, "[DONE]")
      plain = JSON.generate(choices: [{message: names.to_h { |name| [name, "Look it up."] }.merge(content: nil, tool_calls: [call]), finish_reason: "tool_calls"}])
      {streamed => "text/event-stream", plain => "application/json"}.each do |body, type|
        seen = []
        message = nil
        complete_with(body, type: type, stream: ->(part) { seen << part }) { |response, _| message = response.message }
        assert_equal "Look it up.", seen.select { |part| part.type == :thinking }.map(&:text).join
        assert_equal %i[thinking tool_use], message.content.map(&:type)

        complete_with(sse("[DONE]"), messages: [message]) do |_, request|
          assert_equal({"role" => "assistant", "content" => nil, sent => "Look it up.", "tool_calls" => [call]}, request["messages"][0])
        end
        complete_with(sse(type: "message_stop"), kind: :anthropic, messages: [message]) do |_, request|
          assert_equal [{"type" => "tool_use", "id" => "1", "name" => "weather", "input" => {"city" => "Paris"}}], request["messages"][0]["content"]
        end
      end
    end
  end

  def test_tool_options
    strict = weather_tool.with(options: {"strict" => true})
    search = Nunki::Tool.new(name: "web_search", description: nil, input_schema: nil, options: {type: "web_search_20260318", max_uses: 5})
    complete_with(sse(type: "message_stop"), kind: :anthropic, tools: [strict, search]) do |_, request|
      assert_equal [true, "weather"], request["tools"][0].values_at("strict", "name")
      assert_equal({"type" => "web_search_20260318", "max_uses" => 5, "name" => "web_search"}, request["tools"][1])
    end
    complete_with(sse("[DONE]"), tools: [strict]) { |_, request| assert_equal true, request["tools"][0]["function"]["strict"] }
    assert_raises(Nunki::ProtocolError) { complete_with(sse("[DONE]"), tools: [strict.with(input_schema: nil)]) }
  end

  def test_usage_includes_cached_input
    start = {type: "message_start", message: {usage: {input_tokens: 3, cache_read_input_tokens: 100, cache_creation_input_tokens: 20, output_tokens: 1}}}
    finish = {type: "message_delta", delta: {stop_reason: "end_turn"}, usage: {output_tokens: 7, cache_read_input_tokens: nil}}
    complete_with(sse(start, finish), kind: :anthropic) do |response, _|
      assert_equal Nunki::Usage.new(input_tokens: 123, output_tokens: 7, cache_read_tokens: 100, cache_write_tokens: 20), response.usage
    end
    usage = {prompt_tokens: 123, completion_tokens: 7, prompt_tokens_details: {cached_tokens: 100}}
    complete_with(sse({choices: [], usage: usage}, "[DONE]")) do |response, _|
      assert_equal Nunki::Usage.new(input_tokens: 123, output_tokens: 7, cache_read_tokens: 100), response.usage
    end
    plain = JSON.generate(choices: [{message: {content: "ok"}}], usage: {prompt_tokens: 5, completion_tokens: 2})
    complete_with(plain, type: "application/json") do |response, _|
      assert_equal [Nunki::Usage.new(input_tokens: 5, output_tokens: 2), nil], [response.usage, response.finish_reason]
    end
  end

  def test_sends_images_and_tool_errors
    bytes = "\x89PNG\r\n\x1a\n".b + "\x00\xff".b * 700_000
    image = Nunki.image(bytes)
    question = Nunki::Message.new(role: :user, content: [image, *nunki_message(:user, "what?").content])
    failed = Nunki::Part.new(type: :tool_result, text: "no such file", tool_name: nil, tool_input: nil, tool_use_id: "1", error: true)
    history = [question, Nunki::Message.new(role: :tool, content: [failed])]

    complete_with(sse(type: "message_stop"), kind: :anthropic, messages: history, max_request_bytes: 4_000_000) do |_, request|
      picture, text = request["messages"][0]["content"]
      assert_equal bytes, picture["source"]["data"].unpack1("m0")
      assert_equal ["image", "base64", "image/png", "what?"], [picture["type"], *picture["source"].values_at("type", "media_type"), text["text"]]
      assert_equal true, request["messages"][1]["content"][0]["is_error"]
    end
    complete_with(sse("[DONE]"), messages: history, max_request_bytes: 4_000_000) do |_, request|
      picture, text = request["messages"][0]["content"]
      assert picture["image_url"]["url"].start_with?("data:image/png;base64,iVBOR")
      assert_equal({"type" => "text", "text" => "what?"}, text)
      assert_equal "no such file", request["messages"][1]["content"]
    end
    assert_operator Nunki.estimate_tokens(image), :<, 5_000
    assert_raises(Nunki::ProtocolError) { Nunki.image("<svg/>") }
  end

  private

  def complete_with(body, kind: :openai, type: "text/event-stream", messages: [nunki_message(:user, "hi")], stream: nil, max_request_bytes: 1_048_576, context_limit: nil, **options)
    with_server(->(_) { ["200 OK", {"Content-Type" => type}, body] }) do |server|
      provider = Nunki::Provider.build(kind, endpoint: server.url, model: "model", max_request_bytes: max_request_bytes, context_limit: context_limit)
      response = provider.complete(messages, **options, &stream)
      yield response, JSON.parse(server.requests.pop[:body]) if block_given?
    end
  end

  def weather_tool
    Nunki::Tool.new(
      name: "weather",
      description: "Get weather",
      input_schema: {"type" => "object", "properties" => {"city" => {"type" => "string"}}}
    )
  end
end

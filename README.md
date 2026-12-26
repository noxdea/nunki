<h1 align="center">Nunki</h1>

<p align="center">
  <strong>Provider-neutral LLM streaming and MCP clients for Ruby</strong>
</p>

<p align="center">
  <a href="https://rubygems.org/gems/nunki"><img src="https://img.shields.io/gem/v/nunki.svg?colorB=319e8c" alt="Gem Version"></a>
  <a href="https://rubygems.org/gems/nunki"><img src="https://img.shields.io/gem/dt/nunki.svg" alt="Downloads"></a>
  <img src="https://img.shields.io/badge/ruby-%3E%3D%203.1-ruby.svg" alt="Ruby Version">
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License"></a>
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#llm-providers">LLM Providers</a> ·
  <a href="#mcp">MCP</a> ·
  <a href="#limits-and-security">Security</a>
</p>

---

Nunki is a pure Ruby, provider-neutral client for streaming LLM APIs and the
Model Context Protocol (MCP). It supplies protocol and transport behavior while
leaving prompts, UI, context selection, and edits to the host application.

## Features

- Streaming OpenAI-compatible and Anthropic provider clients
- Structured tool calls, usage data, cancellation, and bounded retries
- MCP clients for 2026-07-28 and earlier versions over stdio and Streamable HTTP
- Tools, resources, prompts, pagination, and request timeouts
- Provider-neutral messages plus token estimation and context truncation
- Explicit endpoints, limits, and credential handling

## Installation

```bash
bundle add nunki
```

Nunki supports Ruby 3.1 and later.

## Quick Start

The endpoint is always explicit. Pass the full completion/messages URL supplied
by your service configuration.

```ruby
require "nunki"

provider = Nunki::Provider.build(
  :openai,
  endpoint: ENV.fetch("LLM_ENDPOINT"),
  api_key: ENV.fetch("LLM_API_KEY"),
  model: "configured-model"
)

text = Nunki::Part.new(
  type: :text, text: "Explain this method",
  tool_name: nil, tool_input: nil, tool_use_id: nil
)
message = Nunki::Message.new(role: :user, content: [text])

response = provider.complete([message]) do |part|
  print part.text if part.type == :text
end
```

## LLM Providers

Supported kinds are `:openai`, `:openai_compatible`, `:local`, and
`:anthropic`. The OpenAI-compatible local kind does not add an authorization
header unless an API key is supplied. A completion returns `Nunki::Response`;
tool requests appear as `:tool_use` parts containing `tool_name`, `tool_input`,
and `tool_use_id`. Send results back as `:tool_result` parts in a `:tool`
message; parallel results may share one message or use one each.

Anthropic models that think return `:thinking` parts, and sometimes
`:redacted_thinking` parts, ahead of the text and tool requests. Append
`response.message` to the history unchanged, and Nunki sends their `signature`
back, so the model keeps its reasoning while you return tool results. The block
receives thinking text as `:thinking` parts too, so check `part.type` before you
print. OpenAI-compatible servers that return reasoning, such as DeepSeek or vLLM, work
the same way. Each kind of provider ignores the thinking of the other.

A signature is only valid after the messages, system prompt, and tools that led to
it. Add to a conversation with thinking, and do not edit it. Set `error: true` on a
`:tool_result` part when the tool failed.

`Nunki.image(bytes)` returns a part with a PNG, JPEG, GIF, or WebP image for a
`:user` message. Raise `max_request_bytes`, 1 MiB by default, for large images:

```ruby
question = text.with(text: "What is wrong in this screenshot?")
image = Nunki.image(File.binread("screenshot.png"))
message = Nunki::Message.new(role: :user, content: [image, question])
```

`options:` adds fields to a tool definition. `strict: true` makes the provider hold
the input to the schema:

```ruby
Nunki::Tool.new(
  name: "weather", description: "Get weather", options: {strict: true},
  input_schema: {
    type: "object", properties: {city: {type: "string"}},
    required: ["city"], additionalProperties: false
  }
)
```

Tools that Anthropic runs or defines have a `type` and need no description or schema:

```ruby
search = Nunki::Tool.new(
  name: "web_search", description: nil, input_schema: nil,
  options: {type: "web_search_20260318", max_uses: 5}
)
```

The searches, their results, and other blocks that Nunki does not read appear in
`response.message` as `:provider` parts, with the block in `part.extra`. On other
parts `extra` holds the remaining fields, for example the `citations` of a text.
The stream block does not receive `:provider` parts. When the finish reason is
`pause_turn`, append the message and ask again with the same tools, and with the
container if there is one:

```ruby
5.times do
  break unless response.finish_reason == "pause_turn"
  messages += [response.message]
  container = response.details.dig("container", "id") || container
  response = provider.complete(messages, tools: [search], parameters: {container: container})
end
```

`response.details` holds the other fields of an Anthropic response, for example
`stop_details` after a refusal.

`response.finish_reason` holds the provider's reason. When a response stops early,
for example at `max_tokens`, its tool requests may be incomplete and are left out.
`response.usage` counts all input in `input_tokens`, and the cached part of it in
`cache_read_tokens` and `cache_write_tokens`.

`parameters:` adds provider-specific request fields, or replaces those Nunki
sends. `nil` removes a field, for example for models that need
`max_completion_tokens`:

```ruby
provider.complete(messages, max_tokens: 4096, parameters: {
  temperature: 0.2, max_tokens: nil, max_completion_tokens: 4096
})
```

For Anthropic models, the same option turns on prompt caching and sets how much the
model thinks. Thinking counts towards `max_tokens`, so leave room for it:

```ruby
provider.complete(messages, max_tokens: 16_000, parameters: {
  cache_control: {type: "ephemeral"},
  thinking: {type: "adaptive", display: "summarized"},
  output_config: {effort: "high"}
})
```

OpenAI-compatible requests ask for usage with `stream_options`. Pass
`parameters: {stream_options: nil}` for a server that rejects that field; usage
is then estimated. `model`, `messages`, `system`, `tools`, and `stream` cannot
be set this way.

A stream that ends before the provider finished raises `Nunki::Error`, so a
partial tool request is never returned as complete.

`provider.cancel` interrupts streaming or a retry wait. HTTP 429 and 5xx
responses are retried with exponential backoff, or after the server's
`Retry-After` when that is longer. A `Retry-After` above 60 seconds is not
waited for: the error is raised at once, and `RateLimited#retry_after` holds the
value. `dispatch:` may move blocking work onto an application-owned worker:

```ruby
provider = Nunki::Provider.build(
  :local,
  endpoint: settings.fetch("endpoint"),
  model: settings.fetch("model"),
  dispatch: ->(&work) { Thread.new(&work) }
)
```

`Nunki.estimate_tokens(value)` provides a byte-based estimate.
`Nunki.truncate(messages, max_tokens:)` drops the oldest messages while always
retaining the newest one, or raises if that message alone exceeds the budget.
Tool results left without the message that requested them are dropped as well, and
so is thinking that followed a dropped message.

## MCP

Nunki implements MCP over newline-delimited stdio and Streamable HTTP. Both
transports support tools, resources, prompts, pagination, request timeouts, and
protocol errors. `start` finds the version that the server speaks, and
`client.protocol_version` returns it: 2025-11-25, 2025-06-18, 2025-03-26, or
2024-11-05 with a session, or 2026-07-28 without one.

```ruby
client = Nunki::MCP::Client.stdio(command: ["my-mcp-server"])
# Or: Nunki::MCP::Client.http(url: settings.fetch("mcp_url"), headers: {...})

client.start
client.tools
client.call_tool("lookup", {"query" => "Ruby"})
client.resources
client.read_resource("file:///project/README.md")
client.prompts
client.get_prompt("review", {"language" => "ruby"})
client.close
```

`close` closes a stdio server's input, waits briefly, then uses TERM and KILL if
needed. HTTP sessions are ended with DELETE when the server issued a session ID.
When a server ends the session first, the client initializes a new one and
repeats the request once.

`timeout:` bounds each request from the first byte written to the complete
response. A stdio server that stops reading its input for that long is
terminated, because part of a message may already be in the pipe.

With 2026-07-28 over HTTP, tool arguments that the server marks with
`x-mcp-header` are also sent as HTTP headers, where proxies can read them.
`tools` leaves out tools whose marks break the rules of the specification. A
result that asks for user input raises `Nunki::ProtocolError`.

## Limits and security

Default limits are 1 MiB per HTTP request, 8 MiB per HTTP response/SSE event,
and 4 MiB per stdio MCP message. Provider HTTP defaults are a 10-second connect
timeout and 60-second read timeout; MCP requests default to 30 seconds. All are
configurable at construction.

Nunki deliberately accepts local and remote HTTP(S) endpoints because every
endpoint is configuration-derived. This means an untrusted endpoint setting is
an SSRF capability: hosts must validate it against their own trust policy.
Nunki has no default endpoints and never persists credentials; supplied keys
exist only in the client instance and request headers.

Nunki does not choose prompts or context, render UI, save credentials, execute
tool requests without a caller decision, or apply model-produced diffs.

## Development

```bash
bundle install
bundle exec rake test
bundle exec rbs -I sig validate
BUDGET=1 bundle exec rake bench
gem build --strict nunki.gemspec
```

## Contributing

Bug reports and pull requests are welcome at https://github.com/noxdea/nunki.

## License

The gem is available under the [MIT License](LICENSE.txt).

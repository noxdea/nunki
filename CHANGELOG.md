# Changelog

## Unreleased

- Start an MCP server whose command has no arguments without a shell. A path with a space failed, and shell syntax ran

## 0.1.2 - 2026-12-28

- Drop thinking when a history is truncated. Current Anthropic models answer 400 to thinking whose earlier messages
  are gone, so every request failed once a conversation passed `context_limit`
- Leave out tool requests of a response that stopped early, for example at `max_tokens`. They were returned as
  complete, or raised `ProtocolError` and lost the text
- Count cached input in `Usage#input_tokens` for Anthropic, and add `Usage#cache_read_tokens` and `#cache_write_tokens`
- Add `Nunki.image` and `:image` parts, and `Part#error` for failed tools
- Keep the Anthropic blocks that Nunki does not read, such as web searches with their results, compaction summaries,
  and citations, and send them back unchanged. They were dropped, so the next request lost the search or was rejected
- Return the reasoning of OpenAI-compatible servers (`reasoning_content` or `reasoning`) as `:thinking` parts and send it
  back, with the `extra_content` of tool requests. DeepSeek and Gemini answer 400 to a tool result without them
- Put the provider's explanation in the message of `HTTPError`
- Add `Tool#options` for fields such as `strict`, and for tools that Anthropic runs or defines
- Add `Response#details` with the other fields of an Anthropic response, such as `container` and `stop_details`

## 0.1.1 - 2026-12-24

- Read SSE streams split inside a multibyte character, and accept CR line endings and a byte order mark
- Wait for `Retry-After` before retrying, and fail at once when it asks for more than 60 seconds
- Add `timeout:` to `HTTP::Client#post_json` to bound a whole exchange
- Connect to IPv6 literals, raise `Nunki::Error` for TLS and malformed HTTP failures, and keep the body of event stream errors
- Truncate long histories in linear time without leaving a tool result whose request was dropped
- Raise when a completion stream ends early or carries an OpenAI-style error, instead of returning a partial response
- Request token usage from OpenAI-compatible streams and read cumulative Anthropic usage
- Accept one history with parallel tool results for both providers
- Accept OpenAI tool calls without arguments, skip unsupported blocks in Anthropic JSON responses, and yield the parts of responses that were not streamed
- Return Anthropic thinking as `:thinking` and `:redacted_thinking` parts with a `signature`, and send it back with
  tool results. Thinking blocks were dropped, so a model lost its reasoning after each tool call
- Add `parameters:` to `Provider#complete` for provider-specific request fields
- Connect to MCP servers that speak 2026-07-28, which has no sessions, and to servers that answer with 2025-06-18,
  2025-03-26, or 2024-11-05. `Client#protocol_version` returns the version in use
- Start a new MCP session and repeat the request once when the server ended the old one
- Read non-ASCII MCP messages over stdio, and answer server requests that reuse a client request id
- Return an MCP HTTP response without waiting for its stream to close
- Apply MCP timeouts to whole HTTP requests and to stdio writes, and raise `Nunki::Error` when a server closes its input
- Accept 404 when closing an MCP session

## 0.1.0 - 2026-09-16

- Initial release

# Changelog

## Unreleased

- Read SSE streams split inside a multibyte character, and accept CR line endings and a byte order mark
- Wait for `Retry-After` before retrying, and fail at once when it asks for more than 60 seconds
- Add `timeout:` to `HTTP::Client#post_json` to bound a whole exchange
- Connect to IPv6 literals, raise `Nunki::Error` for TLS and malformed HTTP failures, and keep the body of event stream errors
- Truncate long histories in linear time without leaving a tool result whose request was dropped
- Raise when a completion stream ends early or carries an OpenAI-style error, instead of returning a partial response
- Request token usage from OpenAI-compatible streams and read cumulative Anthropic usage
- Accept one history with parallel tool results for both providers
- Accept OpenAI tool calls without arguments, skip unsupported blocks in Anthropic JSON responses, and yield the parts of responses that were not streamed
- Add `parameters:` to `Provider#complete` for provider-specific request fields

## 0.1.0 - 2026-09-16

- Initial release

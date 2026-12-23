# Changelog

## Unreleased

- Read SSE streams split inside a multibyte character, and accept CR line endings and a byte order mark
- Wait for `Retry-After` before retrying, and fail at once when it asks for more than 60 seconds
- Add `timeout:` to `HTTP::Client#post_json` to bound a whole exchange
- Connect to IPv6 literals, raise `Nunki::Error` for TLS and malformed HTTP failures, and keep the body of event stream errors
- Truncate long histories in linear time without leaving a tool result whose request was dropped

## 0.1.0 - 2026-09-16

- Initial release

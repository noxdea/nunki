# ADR 003: Speak stateless and session MCP versions

- Status: Accepted
- Date: 2026-12-24

## Context

MCP 2026-07-28 removes `initialize` and sessions. A server that supports only
that version refuses the client of ADR 002. That client also refused servers
that answered `initialize` with a version older than 2025-11-25.

## Decision

Keep the transports of ADR 002 and support both kinds of server. Send
`initialize` first and accept 2025-11-25, 2025-06-18, 2025-03-26, and
2024-11-05 in the answer. If the server refuses, send `server/discover` and use
2026-07-28.

The specification recommends `server/discover` first. Nunki reverses the order
because a session server may ignore an early request, which would delay each
start until a timeout, and because servers that work today see no change.

## Consequences

A server that supports both kinds gets a session. `Client#protocol_version`
names the version in use. Over HTTP, stateless requests repeat the method, the
name, and the annotated tool arguments as headers, and tools with invalid
annotations are left out. `input_required` results raise `ProtocolError`,
because elicitation and sampling remain outside the scope.

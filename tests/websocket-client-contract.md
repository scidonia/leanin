# WebSocket client contract

The public executable is `wsClient`; the pure codec has its own executable, `wsCheck`. Both run against a local
Python fixture. No external network is involved.

## WS1 — handshake and frame vectors

**Actor:** `wsCheck`.

**When:** it runs the RFC 3174 SHA-1 vector, the RFC 4648 base64 vector, the RFC 6455 accept example, a server
text frame, a partial frame, a masked server frame, a client-masked frame, the response-head terminator, and a
valid upgrade response.

**Then:** every check prints `ok` and the executable exits 0. The accept check binds the nonce to the exact
expected accept value, not merely to a present header.

## WS2 — upgrade, masked send, fragmented receive

**Actor:** `wsClient`.

**When:** it connects to a local WebSocket fixture, sends the text `hello`, and receives a message split into a
text frame and a continuation frame, then closes.

**Then:** it prints exactly

```
wsClient|text=hello
```

and exits 0. The fixture validates the client's `Sec-WebSocket-Key`, returns the matching accept value, and
unmasks the client frame before deciding what to send back, so the assertion covers both directions.

## WS3 — a bad accept value is refused

**Actor:** `wsClient`.

**When:** the fixture returns a 101 response whose `Sec-WebSocket-Accept` is not the value derived from the
client's nonce.

**Then:** `wsClient` exits nonzero and prints `wsClient|error=`, and the fixture observes the connection close.
The handshake failure is the scenario's own assertion, not a missing executable or fixture.

## Limits

The fixtures run on Linux loopback. They exercise one frame split and one control path; they do not establish
behavior under all TCP segmentation, a proxy, TLS, extensions, or a real network.

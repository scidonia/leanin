# WebSocket client contract

The public executable is `wsClient`; the pure codec has its own executable, `wsCheck`. The client is generic over
`LeanIn.Net.Transport`. The TCP transport instance drives the live `ws://` scenarios; the verified TLS stream is
not present yet, so the `wss://` scenarios are reported **prerequisite-blocked** by the shell fixture and are not
run. The frame, message, upgrade and close logic is also driven over the scripted byte transport in
`LeanIn/Test/WebSocketScripted.lean`, which implements the four `Transport` operations in process: it answers the
upgrade from the client's nonce, delivers scripted server frames, records the client's masked frames, and reaches
no socket, clock or other external system.

## WS1 — handshake and frame vectors

**Actor:** `wsCheck`.

**Boundary:** the public `wsCheck` executable's stdout and exit status.

**When:** it runs the RFC 3174 SHA-1 vector, the RFC 4648 base64 vector, the RFC 6455 accept example, a server
text frame, a partial frame, a masked server frame, a client-masked frame at the 7-bit, 16-bit and 64-bit length
encodings, the announced lengths of a short, 16-bit and 64-bit frame header, the response-head terminator, and a
valid upgrade response.

**Then:** every check prints `ok`, the executable exits 0, and the runner names all sixteen checks, requires
exactly sixteen output lines, and rejects any line that is not `wsCheck|<name>|ok`. The 16-bit and 64-bit checks
bind the mask bit on the length byte and the mask bytes' position, not only the payload length. The accept check binds the
nonce to the exact expected accept value, not merely to a present header.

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

## W1 — plaintext binary echo preserves the payload exactly

**Actor:** `wsClient` over `ws://`.

**Boundary:** `WebSocket.connectOver` with a TCP transport and connection.

**Given:** a local WebSocket fixture that unmasks the client's binary frame, checks its payload is exactly the
262 bytes `00 01 … ff` followed by `leanin`, and echoes that payload as one binary message.

**When:** the client sends that binary message and reads the echo.

**Then:** the executable compares the received array with the array it sent, prints exactly

```
wsClient|binary=exact
```

and exits 0. A truncation, a chunk boundary, or a one-byte slip on either side prints a mismatch with both hex
payloads instead. The 262-byte payload also puts the client's frame in the 16-bit length encoding, whose mask bit
the pure check binds.

**Why:** a binary payload is the transport's byte stream, and a client that alters its framing or its bytes
cannot carry a protocol over it.

## W2 — TLS binary echo through `wss`

**Actor:** `wsClient` over `wss://`.

**Boundary:** `WebSocket.connectOver` with the TLS stream's transport and stream.

**Given:** the generated CA and listener certificate of `tests/tls-client-contract.*`.

**When:** the client completes the upgrade over the verified stream, sends one binary message, and reads its
echo.

**Then:** the echo is byte-for-byte, and no TLS code is reached from the WebSocket layer.

**Prerequisite:** blocked on N4's `Tls.Stream`.

**Why:** `wss://` must be the same upgrade and message layer over a verified stream, not a second implementation.

## W3 — fragmentation reassembles, and an announced length past the bound is refused

**Actor:** `wsClient scripted fragment`, `wsClient scripted limit` and `wsClient scripted control-limit`, at the
public `wsClient` executable.

**Boundary:** `WebSocket.connectOver` and `WebSocket.recv` over the scripted byte transport.

**Given:** the fragment run scripts two binary frames, `frag` with `FIN` clear and `ment` with `FIN` set, after a
101 response carrying the accept derived from the client's own nonce. The limit run scripts one binary frame whose
header announces 100 bytes and delivers only the first ten, while the client's bound is 64. The control run
scripts one ping frame whose header announces 200 bytes and delivers only five, under the default bound.

**When:** each run reads one message.

**Then:** the fragment run prints exactly

```
wsClient|binary=667261676d656e74
wsClient|sentClose=1000:
wsClient|closed=true
```

and exits 0, so the message is `fragment` and no frame boundary or fragment length reached the caller. The limit
run prints exactly

```
wsClient|closed=true
wsClient|error=messageLimit:64
```

and exits nonzero. The remaining 90 payload bytes are never delivered by the double, so the refusal is the
announced length's, not a completed frame's, and the client did not wait for or buffer them. The control run
prints exactly

```
wsClient|closed=true
wsClient|error=protocol:a control frame announces more than 125 bytes
```

and exits nonzero. The ping's 195 missing payload bytes are never delivered, so the 125-byte control-frame limit
is enforced from the header rather than after the payload is buffered.

**Why:** a fragmented message is one message to the caller, and a peer that announces an oversized data or control
frame must not make the client grow a buffer to hold it.

## W4 — close is bounded, and the peer's answering close is observed

**Actor:** `wsClient scripted close-ack`, `close-silent`, `bad-close-code`, `close-write-fails` and
`close-read-fails`.

**Boundary:** `WebSocket.close` over the scripted byte transport.

**Given:** the ack and silent runs script a 101 upgrade and no server data frames. The ack double answers a client
close frame with a server close carrying the same payload. The silent double does not answer, and a `recv?` given
a deadline reports `.error .deadline`, which is what a silent peer produces at the close wait's bound. The code
run asks to close with 1005, a code reserved for local use that must never appear on the wire. The write-failure
double fails every write after the upgrade request, so the close frame's write fails. The read-failure double
fails every `recv?` after the upgrade request and never answers a close, so the close wait's read fails.

**When:** the first two runs send close code 1000 with reason `bye`; the code run sends close code 1005; the
failure runs send close code 1000 with reason `bye` over a transport that fails the operation in question.

**Then:** the ack run prints exactly

```
wsClient|close=peerClosed
wsClient|sentClose=1000:bye
wsClient|closed=true
```

and exits 0. The silent run prints exactly

```
wsClient|close=bounded
wsClient|sentClose=1000:bye
wsClient|closed=true
```

and exits 0. `sentClose` is decoded from the close frame the double parsed out of the client's masked write, so it
binds the payload the client actually sent rather than a value the executable reports about itself. The code run
prints exactly

```
wsClient|closed=false
wsClient|error=protocol:close code 1005 is not a wire code
```

and exits nonzero. `closed=false` is the double's record that nothing was written or released: the refusal comes
before the close frame, so a caller that passes a bad code can still close with a valid one. The write-failure run
prints exactly

```
wsClient|closed=true
wsClient|error=transport.io:scripted write failure
```

and the read-failure run prints exactly

```
wsClient|sentClose=1000:bye
wsClient|closed=true
wsClient|error=transport.io:scripted read failure
```

and both exit nonzero. `closed=true` is the double's record that the connection was released before the failure
was reported, so a close-frame write the transport refused and a close wait whose read the transport failed are
loud failures rather than a plausible `bounded`; only a deadline, an ordinary end of stream and a closed transport
report `.bounded`. A failure of the release itself takes precedence over the write or wait failure, as with a
finalizer.

**Limits:** the double decides the deadline outcome, so this establishes that the close path requests a deadline,
releases the transport without it, and does not hang on silence. It does not establish a wall-clock bound against
a real peer; that half runs with the `ws://` and `wss://` carriers. `Transport.sendAll` carries no deadline, so a
carrier that parks a write is not bounded by this layer's close wait either.

**Why:** a caller must be able to release a connection whose peer never answers, and see the peer's close when it
does.

## W5 — a stop during a parked read loses no bytes

**Actor:** `wsClient` over `ws://`.

**Boundary:** `WebSocket.recv?` with a caller stop, over a TCP transport.

**Given:** a local fixture that sends one message, then waits for the client's marker before sending a second.

**When:** the client reads the first message, parks a read with a stop that fires while no bytes are pending, and
then reads the second message.

**Then:** the executable prints exactly

```
wsClient|first=one
wsClient|busy=busy
wsClient|stop=stopped
wsClient|next=two
```

and exits 0. `first=one` is the affirmative control that the fixture and the read path carry bytes at all. The
parked read's stop fires while nothing is pending, `busy=busy` shows a second concurrent read was refused, the
stopped read reports the stop, and `next=two` is the message the fixture sends only after receiving the `go`
marker that follows the stop. The fixture records the marker as a text frame and the second message as the exact
bytes `two`.

**Why:** a caller's stop must cancel its wait, not the socket read or the bytes already taken.

## W6 — text, binary and control frames are not reinterpreted

**Actor:** `wsClient scripted text-binary`.

**Boundary:** `WebSocket.recv` and `WebSocket.sendBinary` over the scripted byte transport.

**Given:** the double scripts, in order, a text frame `text-ok`, a binary frame with the same bytes, a binary
frame with the bytes `ff 00 fe` (not valid UTF-8), a ping with payload `p`, and a pong with payload `q`.

**When:** the client reads the five events and then sends a close.

**Then:** it prints exactly

```
wsClient|text=text-ok
wsClient|binary=746578742d6f6b
wsClient|binary=ff00fe
wsClient|ping=p
wsClient|pong=q
wsClient|close=peerClosed
wsClient|sentClose=1000:
wsClient|pongSent=p
wsClient|closed=true
```

and exits 0. The binary frames carry their bytes and are not decoded as text; the text frame is not delivered as
binary; the ping is surfaced and answered, which `pongSent=p` binds to the pong frame the double parsed out of
the client's masked write; the peer's pong is surfaced as a pong.

**Why:** the frame kind is the peer's statement about its payload, and a client that reinterprets one kind as the
other hides a protocol mismatch instead of reporting it.

## W7 — a bad upgrade is refused as a typed protocol failure

**Actor:** `wsClient scripted upgrade-status`, `upgrade-no-accept`, `upgrade-head-too-large`,
`upgrade-head-invalid`, `bad-target`, `bad-target-control`, `bad-target-syntax`, `bad-authority`, `bad-authority-literal`,
`bad-authority-ipv4-position`, `bad-authority-octet`, `authority-ipv6` and `authority-ipv4-mapped`.

**Boundary:** `WebSocket.connectOver`.

**Given:** the status double answers the request with HTTP 200 and no upgrade; the accept double answers 101 with
`Upgrade`/`Connection` but no `Sec-WebSocket-Accept`; the large-head double answers with 70000 bytes and no
head terminator; the invalid-head double answers with a 101 head containing the byte `ff`; the target run asks for
`nopath` before any transport read; the control-target run asks for a target containing a NUL byte; the
syntax-target run asks for `/a|b`; the authority run asks for the authority `host:abc`, whose port is not numeric;
the literal run asks for the bracketed literal `[deadbeef]`, which is not an IPv6 address; the position run asks
for `[192.0.2.1::]`, whose dotted quad is not the literal's final component; the octet run asks for
`[::ffff:192.168.001.1]`, whose fourth octet has a leading zero; the valid-literal runs ask for `[::1]` and
`[::ffff:192.0.2.1]` and a scripted binary message.

**When:** each run attempts the upgrade.

**Then:** the eleven refusal runs print, respectively,

```
wsClient|closed=true
wsClient|error=protocol:the websocket upgrade returned HTTP 200
```

```
wsClient|closed=true
wsClient|error=protocol:the response has no Sec-WebSocket-Accept
```

```
wsClient|closed=true
wsClient|error=protocol:the upgrade head is too large
```

```
wsClient|closed=true
wsClient|error=protocol:the upgrade head is not valid UTF-8
```

```
wsClient|closed=true
wsClient|error=protocol:the websocket target must be an origin-form path
```

```
wsClient|closed=true
wsClient|error=protocol:the websocket target contains a control or non-ASCII character
```

```
wsClient|closed=true
wsClient|error=protocol:the websocket target is not a valid origin-form request target
```

```
wsClient|closed=true
wsClient|error=protocol:the websocket authority is not a valid host authority
```

```
wsClient|closed=true
wsClient|error=protocol:the websocket authority is not a valid host authority
```

```
wsClient|closed=true
wsClient|error=protocol:the websocket authority is not a valid host authority
```

```
wsClient|closed=true
wsClient|error=protocol:the websocket authority is not a valid host authority
```

and each exits nonzero. The affirmative-control runs with `[::1]` and `[::ffff:192.0.2.1]` print exactly

```
wsClient|binary=6f6b
wsClient|sentClose=1000:
wsClient|closed=true
```

and exit 0, so the same authority validator that refuses `[deadbeef]`, `[192.0.2.1::]` and
`[::ffff:192.168.001.1]` accepts structurally valid IPv6 literals, compressed and IPv4-mapped, in the same
scenario. `closed=true` is the double's record that the failed upgrade released the transport it
was handed; it is not a line the client prints about itself.

**Why:** an upgrade the peer refuses, a response head that never ends or cannot be decoded, and a request line
that carries bytes the peer cannot parse must each be a failure at the operation that attempted it,
distinguishable from a transport failure and from a successful upgrade.

## W8 — a `wss://` failure keeps the TLS layer's typed error

**Actor:** `wsClient` over `wss://`.

**Boundary:** the consumer's `wss` start path, as the oracle's `WSS4` states.

**Given:** an untrusted certificate authority, a certificate that does not name the host, a stalled TLS handshake,
and a stream cut without `close_notify`.

**When:** the client starts over the verified stream.

**Then:** each failure is reported as the TLS layer's own constructor — a chain refusal, a name refusal, a
handshake timeout, and an I/O truncation — and never as a WebSocket protocol failure.

**Prerequisite:** blocked on N4's `Tls.Stream`, whose `Tls.Error` this scenario classifies on.

**Why:** a caller must be able to tell a refused certificate from a failed upgrade.

## Limits

The scripted double stands in for the byte transport at this layer's boundary. It establishes the upgrade's
validation, frame decoding, fragmentation, the message bound, control-frame handling and the close path. It
reaches no socket, so it does not establish anything about a real carrier's reads or writes, TCP segmentation, or
a live network, and its deadline is a scripted `.error .deadline` rather than a clock reading. WS2, WS3, W1 and W5
run on Linux loopback against local Python fixtures through the TCP transport instance; they observe the public
executable's stdout and exit status and no libuv internals. W2 and W8 remain prerequisite-blocked on the verified
TLS stream (N4) and are not observed by this fixture.

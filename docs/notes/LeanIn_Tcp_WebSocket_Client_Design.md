# LeanIn TCP and WebSocket clients

**Historical design record.** This document describes the TCP and WebSocket client work as it was designed and implemented in an earlier revision. The WebSocket module, its `wsClient`/`wsCheck` executables, and its client contract tests were removed, not ported; `sc-http-lean` independently provides its own WebSocket layer, while LeanIn provides the TCP client only. The design and status text below is kept as history.

**Status** — Revised implementation proposal for `scidonia/leanin`. The declarations below sketch interfaces. Repository names and the description of the existing bridge come from the supplied design and should be checked against the target revision before editing.

## 1. Scope and module boundaries

Build an outbound IPv4 TCP client on LeanIn's existing executor, socket shim and I/O event queue. Build the RFC 6455 WebSocket client on top of that TCP client. A program that imports TCP should acquire neither WebSocket code nor any HTTP code, nor the stock reactor.

| Module                              | Responsibility                                                                                        |
| ----------------------------------- | ----------------------------------------------------------------------------------------------------- |
| `c/netuv.c` and `LeanIn.Runtime.Io` | Submit connects on the existing loop, correlate completions, own native resources and dispatch events |
| `LeanIn.Net.Tcp`                    | Expose socket lifecycle, ordered writes, reads and scoped cleanup through `Task.EAsync`               |
| `LeanIn.Net.WebSocket.Handshake`    | Construct the upgrade request and incrementally validate the response head                            |
| `LeanIn.Net.WebSocket.Frame`        | Encode and decode frames with explicit direction and size limits                                      |
| `LeanIn.Net.WebSocket`              | Own the upgraded TCP connection, assemble messages and drive control frames and close                 |
| `LeanIn.Net`                        | Optional umbrella import for client applications                                                      |

The original design identified `Runtime.Net.connect` as a compatibility bridge to `Std.Async`; that bridge has been removed. Current callers use `LeanIn.Net.Tcp`, which depends directly on `Runtime.Io` and LeanIn's task primitives. The H1 parser the design checked against was the HTTP server's request parser, and both went with the HTTP layer in 0.11.0. Check the transitive imports of both public client modules for `Std.Async`, the stock reactor, `LeanIn.Async` and any HTTP module.

The first release accepts a caller-resolved IPv4 socket address. The WebSocket authority may still be a hostname, including a non-default port. TLS, DNS lookup, IPv6 transport, server upgrades, extensions, subprotocol negotiation, automatic reconnect and pooling are outside this release. The client did not change the HTTP server, which was then still in the tree, and does not introduce a second reactor.

## 2. Native connect and socket identity

**Allocate the connection identity before submitting the connect.** Use an opaque, runtime-local `ConnId` for the whole lifetime of the socket. One implementation is a monotonically allocated 64-bit ID with a table mapping live IDs to native slots. Reserve exhaustion as an explicit error so an old ID can never become valid again. If the existing shim requires slot-indexed lookup, a slot plus a checked generation gives the same contract. Every outbound command and queued event that can outlive a slot carries the full identity, including reads, writes and close acknowledgements.

The proposed command boundary is `submitConnect(id, ipv4HostOrder, portHostOrder)`. Its immediate return reports whether the command entered the queue. The caller already knows `id`. Convert the address and port once at the C boundary. Diagnostic statuses retain their signed libuv value.

1. Under the I/O table's synchronization, allocate the ID, register its waiter and install cancellation and deadline handling. Publish the connect command only after registration. Order submission and cancellation for the same ID so cancellation during setup either prevents publication or enqueues a close after the connect command.
1. The loop owner allocates the native slot, initializes the TCP handle and starts `uv_tcp_connect`. No libuv handle is manipulated from the task thread. Native callbacks enqueue events and never invoke Lean directly.
1. For an accepted command the shim publishes one `ConnectResult(id, status)`. Slot exhaustion, initialization failure and a synchronous error from `uv_tcp_connect` take the same result path. A synchronous libuv submission error has no future connect callback. If the command queue itself refuses publication, Lean completes the waiter locally and removes the registration.
1. The dispatcher arbitrates success, failure, timeout and abort under the table lock. The first transition out of pending owns the user outcome. On success, ownership passes to the returned client as part of delivery. If the task is abandoned before delivery, cleanup owns the socket. A late success after timeout or abort can only trigger or join cleanup. Wake continuations after releasing the lock.
1. Close is idempotent per ID. Reserve a control path for cancellation, close and terminal events so a full data queue cannot strand a waiter or a slot. Keep native request storage and buffers alive through their callbacks. Recycle an initialized handle's slot only after the close callback and all references to that slot have drained. An initialization failure releases only resources actually acquired. Queued events carrying an old ID cannot affect a new occupant.

| Race or failure                                    | Observable outcome                   | Resource owner                                            |
| -------------------------------------------------- | ------------------------------------ | --------------------------------------------------------- |
| Two connects complete in reverse order             | Each waiter receives its own result  | Each successful recipient owns its connection             |
| Timeout wins before success is delivered           | Caller receives timeout once         | Runtime closes any initialized handle                     |
| Native setup fails before a callback is registered | Caller receives the setup error once | Shim releases or closes according to initialization state |
| Close overlaps an outstanding read or write        | Every blocked caller wakes once      | Shim retains buffers through native completion            |
| Old timer or event arrives after slot reuse        | New client retains its state         | Dispatcher discards the obsolete event by ID              |

[libuv TCP API](https://docs.libuv.org/en/stable/tcp.html) · [Error handling](https://docs.libuv.org/en/stable/errors.html) · [Handle lifetime](https://docs.libuv.org/en/stable/handle.html)

## 3. TCP API and concurrency

Proposed signatures inside `LeanIn.Net.Tcp`. The client constructor is private. Copies refer to one synchronized lifecycle record.

```lean
abbrev Async (α : Type) := Task.EAsync IO.Error α
abbrev Duration := Std.Time.Millisecond.Offset

connect    (hooks : Runtime.Hooks) (addr : Std.Net.SocketAddress)
           (timeout : Duration := 10000) : Async Client
recv       (c : Client) (maxBytes : UInt64 := 65536)
           (idleTimeout : Option Duration := none) : Async (Option ByteArray)
send       (c : Client) (bytes : ByteArray) : Async Unit
sendAll    (c : Client) (chunks : Array ByteArray) : Async Unit
shutdown   (c : Client) : Async Unit
close      (c : Client) : Async Unit
withClient (hooks : Runtime.Hooks) (addr : Std.Net.SocketAddress)
           (body : Client → Async α) (timeout : Duration := 10000) : Async α
```

- **Reads.** Allow one pending receive per connection. A concurrent receive returns a busy error. A successful read yields one to `maxBytes` bytes, retaining any surplus. Reject a zero maximum. Deliver buffered bytes before orderly EOF, then return `none` on subsequent reads. Transport failure wakes the reader with its error. An idle timeout withdraws only that waiter. Under the same lock, arriving bytes either reach the winning reader or remain available for the next read.
- **Writes.** Admit one writer at a time and apply backpressure before copying data into the shim. Successful completion means the corresponding native write completed. `sendAll` retains writer ownership across its chunks. Failure or cancellation after submission can leave a prefix on the wire. Close the connection in that case and report the failure. Never replay a partially submitted send.
- **Half-close.** Order `shutdown` after admitted writes, reject new writes once shutdown is requested, and keep the read side available. Repeated shutdown joins its existing outcome.
- **Full close.** Mark the shared record closing before releasing the lock. Wake blocked operations and complete `close` once native release is acknowledged. Concurrent close callers join that outcome. Further I/O returns a closed error.
- **Scope.** `withClient` installs cleanup as part of acquisition and runs it on return, error and abort. Preserve the original proposal's finalizer policy: if close fails, report the close failure and retain the body failure as diagnostic context where supported. Timer and abort paths use the same lifecycle transitions as ordinary calls.

## 4. WebSocket upgrade

The public constructor takes `hooks`, a resolved address, an HTTP authority, an origin-form request target and options. It opens and privately owns the TCP connection from acquisition through teardown. This removes the raw TCP alias that could otherwise consume handshake bytes or interleave writes after the upgrade. A caller needing raw frames can use TCP and the pure codec directly.

1. Validate the authority and request target before opening TCP. Use a validated HTTP authority and origin-form target (path and optional query, with `/` for an empty path). Reject invalid syntax, whitespace, control characters and fragments.
1. Obtain a fresh 16-byte nonce from the OS random source. Pass it into the pure request builder. Send an HTTP/1.1 GET with `Host`, `Upgrade: websocket`, `Connection: Upgrade`, `Sec-WebSocket-Version: 13` and the base64-encoded nonce as `Sec-WebSocket-Key`. Terminate header lines and the blank line with CRLF.
1. Incrementally parse a bounded response head. Require HTTP/1.1 status 101, the websocket upgrade token and the Upgrade connection token. Match header names and protocol tokens case-insensitively. Require exactly one accept field and compare its trimmed value byte-for-byte to base64(SHA-1(ASCII key text concatenated with the RFC GUID)). Reject an unsolicited extension or subprotocol.
1. Count only bytes through the terminating blank line against the header limit. Feed every subsequent byte, including any complete first frame from the same TCP read, directly into the frame decoder. A single absolute handshake deadline covers sending the request and receiving the head. A slow trickle cannot reset it.
1. Any handshake, randomness or transport failure closes the owned TCP connection. Expose the cause to the caller. Pure SHA-1 and base64 encoding are sufficient here. Include the RFC 6455 accept example and SHA-1/base64 vectors as executable tests.

[RFC 6455 §4.1](https://www.rfc-editor.org/rfc/rfc6455#section-4.1) · [SHA-1 vectors](https://www.rfc-editor.org/rfc/rfc3174) · [Base64 vectors](https://www.rfc-editor.org/rfc/rfc4648#section-10)

## 5. Frames and messages

Use separate pure operations for encoding client frames and decoding server frames. A client encoder takes a four-byte mask key as a fixed-width value. The effectful writer obtains a fresh unpredictable key for every frame, including pong and close. A server-frame decoder rejects masked input. Model wire direction explicitly in a reference decoder used for round-trip proofs.

The incremental decoder returns one of three results: more bytes needed with a continuation state, one frame with an unconsumed suffix, or a typed protocol error. Maintain offsets or chunk slices across reads to avoid repeatedly copying a growing prefix. Retain only bounded state. Decode the header and validate the declared length before allocating its payload.

| Layer         | Acceptance rule                                                                                                                                                                                |
| ------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Frame header  | Known opcode, zero RSV bits, correct masking direction, shortest length encoding, clear high bit in a 64-bit length                                                                            |
| Control frame | FIN set and at most 125 payload bytes. Control frames may occur between data fragments                                                                                                         |
| Fragmentation | A text or binary frame starts a message. Only continuation frames can extend it. FIN completes it                                                                                              |
| Size          | Enforce the per-frame cap and the remaining message budget before retaining a data payload. Accumulate lengths with checked arithmetic                                                         |
| Text          | Validate UTF-8 across the entire message. A multibyte scalar may cross a frame or TCP boundary                                                                                                 |
| Close payload | Accept empty payload or a valid wire code followed by valid UTF-8. Reject a one-byte payload. Apply direction-specific code rules and exclude local reporting codes such as 1006 from the wire |

Proposed defaults are 16 KiB and 64 fields for the upgrade head, 8 MiB each for a frame and an assembled message, and 10 seconds each for connect and upgrade. Make these configurable. Bound TCP read chunks independently. Empty continuation frames must have constant retained overhead so a byte cap also bounds assembly memory. Release fragment storage after delivery or failure.

[RFC 6455 §§5–8](https://www.rfc-editor.org/rfc/rfc6455#section-5) · [Registered close codes](https://www.iana.org/assignments/websocket/websocket.xhtml#close-code-number)

## 6. WebSocket API and close semantics

Proposed signatures inside `LeanIn.Net.WebSocket`, using the same async and duration aliases as TCP.

```lean
inductive Message where
  | text   (value : String)
  | binary (value : ByteArray)
  | ping   (value : ByteArray)
  | pong   (value : ByteArray)
  | close  (code : Option UInt16) (reason : String)

connect    (hooks : Runtime.Hooks) (addr : Std.Net.SocketAddress)
           (authority target : String) (opts : Options := {}) : Async Client
sendText   (c : Client) (value : String) : Async Unit
sendBinary (c : Client) (value : ByteArray) : Async Unit
recv       (c : Client) : Async (Option Message)
close      (c : Client) (code : Option UInt16 := some 1000)
           (reason : String := "") : Async Unit
```

Use one read owner and one serialized frame writer. For this release, reads are demand-driven: `recv` processes incoming controls, and local `close` drives the closing handshake even when no application reader is active. Applications requiring prompt idle ping responses must keep a receive pending. A second application reader gets a busy error. A ping received before peer close triggers a pong with the identical payload before the ping is delivered. Optional idle timeout defaults to disabled. Retain decoder and fragmentation state across idle timeouts.

Serialize the closing transition with frame admission. A data write already admitted may finish before the close frame. Once closing begins, reject further application writes. A single shared close operation coordinates the active reader and writer. If `recv` already owns the transport read, it forwards the peer-close event to the shared operation. Otherwise the closer acquires read ownership and drives it. Reader timeout or withdrawal transfers ownership without losing buffered bytes.

| Event                                | Action and public result                                                                                                                                                                                      |
| ------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Peer sends a valid close             | Save its code and reason, send one close reply if needed, flush it, then release TCP. Deliver `Message.close` once through `recv`, including when the close driver read it. Subsequent receives return `none` |
| Application calls `close`            | Validate the outbound payload before changing state (a reason requires a code, at most 123 UTF-8 bytes). Send one close frame and await the peer's close. Concurrent callers join the same cleanup            |
| Close deadline expires               | Abort TCP, release resources and report a close-timeout error. A proposed five-second absolute deadline covers writer admission, flush and peer response                                                      |
| TCP EOF or reset before a peer close | Report abnormal closure to the reader and any pending closer. Never encode the local indication as a close frame                                                                                              |
| Protocol, text or size failure       | Stop accepting application data. When feasible, send one appropriate close (1002, 1007 or 1009) under the close deadline, then release TCP and report the original error                                      |

## 7. Proof obligations and release evidence

| Claim                                             | Evidence required                                                                                                                                                                                |
| ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| TCP segmentation preserves results                | Pure chunking-invariance theorem for handshake and frame decoding, including partial headers, exact consumption and untouched suffixes                                                           |
| Codec agrees with the wire format                 | Direction-matched round trip for valid bounded frames, masking involution, minimal length encoding and rejection at configured boundaries                                                        |
| Message and close transitions preserve invariants | Induction on the pure transition function: legal continuation sequence, bounded retained payload, at most one emitted close and no admitted data after closing                                   |
| Deadline and completion have one winner           | Model the pending-connect transitions and prove at most one delivery per ID. Exercise abandoned-success and stale-event cleanup in the real dispatcher                                           |
| Native lifetime matches the model                 | Fault-injected submission and initialization failures, callback reordering, forced slot reuse and cancellation tests with live-slot, waiter and outstanding-request counts returning to baseline |
| Client interoperates                              | Loopback tests against an independent WebSocket server, plus a scripted peer for exact chunk boundaries and error paths                                                                          |

Vector tests check representative inputs. The pure proofs cover the modeled transitions. Native buffer ownership, event delivery, OS randomness and the correspondence between the shim and the model require separate implementation evidence. Eventual cleanup assumes the loop keeps running and drains submitted work.

## 8. Implementation order and acceptance

1. **Connect and release.** Implement the identity, registration, command admission, terminal events and close acknowledgement together. Force two connects to complete out of order, cancel one, reuse its slot and deliver its old event. Pass when the surviving client still exchanges data and resource counters return to baseline.
1. **TCP client.** Exercise loopback echo, refusal, EOF, half-close followed by a reply, large writes, concurrent operations and scope abort. Check transitive import isolation. Drive timeout races with an injected clock or controlled event sequence. Give live loopback tests an outer watchdog.
1. **Pure protocol.** Land request construction, response parsing, frame codec and message state with vectors and proofs. Test every split point of representative messages, the handshake followed immediately by a frame, fragmented UTF-8 with an intervening ping, and length transitions at 125/126 and 65535/65536.
1. **WebSocket integration.** Exercise text, binary, control traffic, simultaneous close, truncated streams, slow upgrades, aggregate message limits and a silent peer during close. Verify each terminal path releases the owned TCP connection. Run independent-server tests locally without an external network dependency.

The first implementation milestone is complete when cancellation of one connect remains isolated under forced slot reuse. That gives the TCP and WebSocket layers a concrete lifetime contract to build on.

## Implementation status

Implemented in this revision:

- `c/netuv.c` `np_uv_connect` with a generation-bearing public id, `EV_CONNECT`/`EV_CONNECT_FAIL`, loop-thread slot allocation, a connect deadline, and failure cleanup.
- Every data event names the public id `(generation << 12) | slot`, and `Runtime.Io` matches parked operations on that id. A queued event from a previous occupant cannot resolve a new occupant of the same slot.
- `Runtime.Io.connect` with a connect token independent of the eventual slot, a timeout, and client-only loop bootstrap.
- `LeanIn.Net.Tcp`: native connect, one-reader/serialized-writer admission, `send`, `sendAll`, `shutdown`, idempotent `close` that awaits the native close acknowledgement, receive deadline, and `withClient`.
- `LeanIn.Net.WebSocket` (former module, removed and not ported): SHA-1/base64, RFC 6455 handshake validation, a masked client encoder, an unmasked server decoder, fragmentation assembly, control events, and close handling.
- `tcpClient` executable and `tests/tcp-client-contract.*`; `wsClient`, `wsCheck`, and `tests/websocket-client-contract.*` were removed with the WebSocket module, not ported.

Deliberate non-goals of this client design, not claimed as implemented: TLS/`wss`, DNS resolution, IPv6, WebSocket extensions and subprotocol negotiation, reconnect/pooling, and a WebSocket server. A future change that advertises one of those needs its own contract and evidence.

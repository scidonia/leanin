# LeanIn requirements: a NATS client transport backend

Status: requirements document for the NATS client's transport backend. LeanIn supplies the TCP and verified TLS layers; `sc-http-lean` supplies the WebSocket layer for `ws://` and `wss://`. Consumer: `scidonia/nats-lean`, Lean 4.35.0. This is not an implementation plan; it states the observable capabilities and contracts the consumer needs from both layers.

## 1. Purpose and boundary

The NATS Lean client has four carriers:

- `nats://` — plain TCP
- `tls://` — NATS protocol over direct TLS (the server sends plaintext `INFO` before the TLS handshake)
- `ws://` — RFC 6455 WebSocket
- `wss://` — WebSocket over verified TLS

The client's protocol/session model is pure Lean and runtime-independent. The carriers currently live on `Std.Async` (plus `leanws` for WebSocket). The goal is a backend for the same carriers, without a second copy of the NATS protocol and without running `Std.Async` inside a carrier: LeanIn supplies the TCP and verified TLS layers, and `sc-http-lean` supplies the WebSocket layer for `ws://` and `wss://`.

LeanIn is a distinct runtime with its own libuv loop, `Task.Async`/`Task.EAsync`, scheduler, `select`, `Clock`, `Mutex`, `Channel`, TCP client, and verified TLS client; its `Tcp.connectAddr`/`connectHost` provide A/AAAA resolution and total-deadline handling (`TC4`, `TC5`), and G2 is met. The WebSocket layer for `ws://` and `wss://` is not part of LeanIn: `sc-http-lean` supplies it; the consumer obligations in §3.4 remain requirements on that external layer, and the W scenarios in §8 are the NATS client's own acceptance outside LeanIn.

`Std.Async` compatibility is **not** a requirement. A production path must not call `Async.block`, a `Std.Async` promise, or the stock socket reactor from a LeanIn carrier. The consumer will write a LeanIn transport adapter once the primitives below exist.

## 2. Capability summary

| Capability                                                                 | Required |
| -------------------------------------------------------------------------- | -------- |
| TCP over IPv4                                                              | yes      |
| TCP over IPv6                                                              | yes      |
| Hostname resolution (A/AAAA) with connect deadline                         | yes      |
| One-reader/one-writer byte transport, cancelable and lossless under select | yes      |
| Close/shutdown that wakes parked operations within a bound                 | yes      |
| Typed connect, deadline, close and I/O errors                              | yes      |
| Verified TLS client over an **already connected** TCP stream               | yes      |
| Verified TLS client with a convenience connect                             | yes      |
| System trust store, `SSL_CERT_FILE`/`SSL_CERT_DIR`, optional CA file       | yes      |
| Hostname and IP-address verification; no verification bypass               | yes      |
| TLS handshake deadline, close_notify and truncation detection              | yes      |
| WebSocket over TCP and over TLS                                            | yes      |
| Binary/text messages, control frames, fragmentation, bounded close         | yes      |
| Closeable channel with queued-value drain                                  | yes      |
| Spawn/join/cancel for a long-lived reader loop                             | yes      |
| Race/select that can cancel a losing I/O operation                         | yes      |
| Timeout via LeanIn's clock                                                 | yes      |
| Service-runtime support: spawn handler tasks and wait for accepted work    | yes      |

The consumer's `ws://` and `wss://` carriers still need a WebSocket client over TCP and over verified TLS. `sc-http-lean` supplies that layer, while the W scenarios in §8 are the NATS client's own acceptance of the composed carriers, not a LeanIn capability.

## 3. Required public surface

The names below are guidance, not a fixed API. The properties are the requirement; an implementation may choose equivalent names if it documents them and satisfies the consumer call patterns in §4.

### 3.1 A byte transport abstraction

Provide one abstraction usable by both TCP and TLS, and by a WebSocket client:

```lean
class Transport (α : Type) where
  recv      : α → UInt64 → Task.EAsync IO.Error (Option ByteArray)
  sendAll   : α → Array ByteArray → Task.EAsync IO.Error Unit
  close     : α → Task.EAsync IO.Error Unit
```

The abstraction must also support the read-side race in §3.2. A typeclass that only exposes blocking `recv` is not sufficient unless the socket read itself can be canceled or made selectable without byte loss.

### 3.2 TCP

`LeanIn.Net.Tcp.Client` must support:

- connect to `Std.Net.SocketAddress` for both IPv4 and IPv6;
- connect by `host : String` and `port : UInt16`, resolving A/AAAA records;
- a connect deadline and a typed deadline/refused/DNS error;
- one admitted reader and one admitted writer (a second concurrent operation is a typed busy error, not a race);
- `recv`, `send`, `sendAll`, `shutdown`, `close`, all returning LeanIn `Task.EAsync`/`Task.Async`;
- receive deadlines;
- close idempotent, and close resolving every parked read/write/connect with a typed terminal result;
- a read that loses a race to a stop signal or timer leaves no bytes consumed and no unobservable parked read: the next read must see the bytes, or the operation must be canceled before it consumes.

A selector-like operation is required for the consumer's read loop:

```
read? transport (stop : Task (Async Unit)) (deadline : Clock) :
  Async (Option ByteArray)   -- or an equivalent race type
```

The exact shape may differ, but the semantics are fixed: when stop or the deadline wins, the losing socket read is canceled or its bytes are preserved; closing the transport makes the read resolve; no worker thread blocks.

### 3.3 TLS

Provide a verified TLS client with two entry points:

- `connect host port config` — TCP connect plus TLS handshake;
- `start tcp host config` — TLS handshake over an already connected `Tcp.Client`.

`start` is mandatory. NATS direct TLS is not TLS-first: the server sends a plaintext `INFO` line, the client then upgrades the same TCP connection, and only then sends `CONNECT`. The TLS layer must therefore accept a socket that has already carried plaintext bytes, without reconnecting and without losing the already-read bytes.

The TLS stream must implement the byte transport abstraction, with:

- TLS 1.2 or later;
- peer certificate required and verified;
- system roots by default, plus `SSL_CERT_FILE` and `SSL_CERT_DIR`, plus an optional caller-supplied PEM CA file;
- if system roots cannot be loaded, a readable CA file may be the sole anchor; with neither, fail;
- hostname verification with SNI when the configured name is a hostname, and certificate IP-address matching when it is an IP literal;
- **no** flag, environment variable or config field that disables verification;
- a handshake deadline;
- a clean EOF only for the peer's `close_notify`; a transport cut without one is a TLS I/O error (truncated), not an orderly close;
- `sendAll` preserving record order; one writer;
- `close` producing and sending `close_notify` and closing the TCP stream;
- no OpenSSL callback into Lean and no blocking worker thread for the handshake or application records.

A memory-BIO design is acceptable and preferred: the socket stays LeanIn's libuv socket; OpenSSL sees only memory buffers; `SSL_read`/`SSL_write` are non-blocking; ciphertext is pumped by a LeanIn task and ordered under a write lock. A different verified TLS implementation is acceptable if it satisfies the same properties.

Typed TLS errors are required for at least:

- resolution/connect failure;
- certificate-chain refusal;
- hostname/IP mismatch;
- handshake deadline;
- TLS stream I/O / truncation;
- closed.

The error text must retain the check that refused the peer; callers classify on the constructor, not on parsing prose.

### 3.4 WebSocket

The WebSocket client must be generic over the byte transport, or offer constructors over TCP and over a TLS stream:

- `ws://` — WebSocket over TCP;
- `wss://` — WebSocket over verified TLS.

It must support:

- RFC 6455 upgrade with authority/target validation;
- binary and text messages; binary payloads must reach the caller byte-for-byte;
- text must not be silently reinterpreted as binary or vice versa;
- ping/pong handling;
- fragmented messages, with a message-size bound;
- a close frame, a bounded close wait, and peer-close observation;
- one reader and one writer; concurrent second reads are typed errors;
- the same cancelable/lossless read race as §3.2;
- no TLS code inside the WebSocket layer; `wss` is the TLS stream plus the same WebSocket implementation.

The WebSocket layer is supplied by `sc-http-lean`; these requirements are the consumer's obligations on that external layer, not a LeanIn module. The W scenarios in §8 are the NATS client's acceptance for `ws://` and `wss://`, owned and run outside LeanIn.

### 3.5 Runtime primitives needed by the NATS client shell

The NATS client shell needs:

1. **Spawn/join/cancel** for a long-lived reader task, with cancellation that reaches a parked socket read.
1. **A lossless select/race** over socket read, a stop signal, and a clock deadline. LeanIn's current `Task.select` explicitly does not cancel its losers; a variant that can cancel the losing socket read, or a read operation with an explicit cancel token, is required.
1. **A closeable channel** with these semantics:
   - multiple senders, one receiver (or documented equivalent);
   - queued values remain readable after close;
   - a receiver drains queued values and then observes the close;
   - close is idempotent;
   - no sender blocks forever on a closed channel.
1. **A timeout primitive** integrated with LeanIn's `Clock`/wheel, usable without blocking a carrier.
1. **Service support**: spawn handler tasks, count outstanding work, and wait for all accepted handlers and their publish attempts to finish. A `WaitGroup`/`Condvar` equivalent, or a semaphore/channel composition with the above properties, is sufficient.

The consumer's service runtime currently uses `Std.Mutex`, `Std.CloseableChannel`, `Std.Condvar`, `IO.asTask`, and `IO.Promise`. It can be ported to LeanIn primitives; LeanIn is not required to reproduce the `Std` types. It is required to provide equivalent non-blocking semantics.

## 4. Consumer call patterns

### 4.1 Direct TLS

```text
tcp  ← Tcp.connect(host, port)
info ← read plaintext INFO from tcp          -- greeting arrives before TLS
tls  ← Tls.start(tcp, host, {caFile})
-- from here all NATS bytes go through tls
send CONNECT over tls
reader := spawn loop:
  data ← read? tls (stop) (idle deadline)
  feed data to the pure session
```

The TLS layer must permit the plaintext read before `start` and must not require that the first bytes on the socket be a TLS ClientHello.

### 4.2 WebSocket over TLS

For `wss://` the consumer needs two separately supplied layers composed in order: a verified TLS stream over TCP, then a WebSocket upgrade for the requested authority and target through the external WebSocket layer. The composition must carry exactly one verified TLS layer beneath the WebSocket upgrade; no second TLS layer is required. Binary messages cross the composed carrier byte-for-byte, and close waits a bounded time. This document names no LeanIn WebSocket entry point and prescribes no invocation route for the external layer.

### 4.3 Lifecycle

The reader loop races socket input against stop and deadlines. Closing the client must:

- stop accepting commands;
- cancel/wake the reader;
- complete within a documented bound;
- not leave a parked native read, a second reader, or a live TLS/WS session behind.

## 5. Error and cancellation rules

- No operation may block a LeanIn carrier thread.
- A second concurrent read or write is a typed error, not undefined behavior.
- A read that loses a race must either be canceled before consuming bytes or preserve the bytes for the next read. Silent loss is a defect.
- Close is idempotent; a second close is a no-op or a typed already-closed result, not a hang.
- A peer close, a TLS truncation, a deadline and a caller stop are distinct outcomes.
- Errors are typed by cause; prose is diagnostic and must not be the only way to distinguish a refused certificate from a timeout.
- No catch-and-default. A failure must surface at the operation that caused it.

## 6. Non-goals

Not required for the NATS client backend:

- Unix-domain sockets;
- MQTT, leafnode, gateways, or HTTP;
- reconnect, subscription replay, or connection pooling inside LeanIn;
- client certificates / mTLS;
- WebSocket extensions, compression, or subprotocol negotiation;
- HTTP/2, HTTP/3, QUIC, proxies, or TLS termination;
- browser integration;
- changing existing LeanIn server/HTTP behavior or its proofs.

These may be separate features; they are not acceptance criteria for this work.

## 7. Build and dependency requirements

- Keep the library default build free of native runtime dependencies where possible, following LeanIn's existing pattern: the library builds from Lean; executables link `libuv` and, for TLS, OpenSSL.
- A TLS C bridge may be added under `c/`; it must not call back into Lean and must not own the socket. It receives and returns buffers; LeanIn owns the libuv socket and the pump task.
- Add OpenSSL headers and `-lssl -lcrypto` to the executable link arguments and to the dev shell / flake check. Do not add OpenSSL to the pure library's default build unless the API requires it.
- IPv6 and DNS changes to `c/netuv.c`/`LeanIn.Runtime.Io` must preserve the existing IPv4 path and its controls.
- Pin the Lean toolchain at 4.35.0; do not raise the package's requirement for a TLS dependency.

## 8. Acceptance scenarios

Follow LeanIn's existing scenario rule: a named actor, an external boundary and an observable outcome; a public executable; no live clock (use `HarnessClock`/scripted deadlines); local loopback fixtures only; an absence assertion has an affirmative control with the same detector in the same run.

Minimum scenarios:

### TCP

- **T1** IPv4 echo: connect to a local IPv4 echo fixture, send three buffers, receive exactly the concatenation in order.
- **T2** IPv6 echo: the same over `::1`.
- **T3** hostname resolution: connect to a local fixture through `localhost`, using both A and AAAA results.
- **T4** deadline/refusal: a refused connect and a connect deadline are typed errors within their bounds.
- **T5** cancel/read race: a parked read is canceled by stop; it consumes no bytes; the next read receives the bytes sent after the cancel. A second concurrent read is a typed busy error.
- **T6** close wakes: close while a read and a write are parked completes the operations within a bound and leaves no native work.

### TLS

- **S1** verified connection to a local TLS fixture with a generated CA and `IP:127.0.0.1` SAN.
- **S2** wrong CA: typed chain refusal; no application byte sent.
- **S3** trusted chain, wrong hostname/IP: typed name refusal.
- **S4** stalled handshake: typed deadline within the configured bound.
- **S5** abrupt TCP cut after handshake: typed TLS I/O/truncation, not clean EOF.
- **S6** clean `close_notify`: clean EOF.
- **S7** upgrade after plaintext: read a plaintext line, start TLS on the same connected stream, then exchange protected bytes successfully.
- **S8** ordered writes and one-writer admission under concurrent send attempts.

### WebSocket

These scenarios are the NATS client's own acceptance for `ws://` and `wss://`, owned and run outside LeanIn; they exercise the WebSocket layer the client composes, not a LeanIn executable.

- **W1** plaintext binary echo; exact bytes.
- **W2** TLS binary echo through `wss`; exact bytes.
- **W3** fragmented message reassembly and a max-message refusal.
- **W4** close with a bounded wait; peer close observed; no hang.
- **W5** stop during a parked WebSocket read; no byte loss and no lingering reader.
- **W6** text versus binary distinction preserved.
- **W7** bad accept / bad upgrade refusals are typed.
- **W8** typed TLS errors through `wss`: chain and name refusal, plus timeout, surface as the TLS layer's typed errors.

### Runtime/service

- **R1** closeable channel drains queued values before reporting closed; multiple senders do not block after close.
- **R2** a spawned reader task is canceled at a parked read; the cancel returns within a bound.
- **R3** service outstanding-work wait: accepted handler tasks and their publish attempts finish before drain returns; a held handler keeps drain pending.

### Downstream integration

The final integration test lives in `scidonia/nats-lean`, not LeanIn: its `nats://`, `tls://`, `ws://`, and `wss://` contract suites must run against the assembled backend — LeanIn's TCP and verified TLS layers with the WebSocket layer supplied by `sc-http-lean` — including chain/name refusal, timeout, tail handling, subscription, request/reply, drain/close, and passive TLS termination. The `ws://` and `wss://` suites exercise the external layer; the LeanIn acceptance above is necessary but not sufficient for that integration.

## 9. Deliverables

- Public modules and docs for the new TCP/TLS capabilities in LeanIn, and public modules, docs, and a runnable `ws`/`wss` example for the WebSocket layer in `sc-http-lean`.
- Contract tests under `tests/` with adjacent shell fixtures for the TCP/TLS capabilities, following `tests/tcp-client-contract.md`; W1–W8 are the NATS client's acceptance for `ws://` and `wss://`, owned and run outside LeanIn.
- Documentation of trust behavior, cancellation, close semantics, and the explicit non-goals.
- No change to existing server/HTTP behavior, proofs, or tests except where a shared primitive is genuinely extended.

## 10. Open implementation choices

These are for the implementing agent to decide and document:

- typeclass versus record for the byte transport;
- whether the external WebSocket client is generic over transport or has TCP/TLS constructors;
- DNS strategy (`uv_getaddrinfo` on the loop or blocking-pool `getaddrinfo`);
- exact cancellation primitive for a losing read;
- closeable-channel shape;
- TLS implementation (OpenSSL memory BIO is the recommended path);
- whether TLS lives in `LeanIn.Net.Tls` or a lower-level transport package.

The required behavior is not open: TLS verification, IPv4/IPv6, DNS, lossless cancelable reads, bounded close, WebSocket over TLS, and the closeable channel/reader lifecycle above.

## 11. Future: authoring NATS handlers as LeanIn state machines

This is not acceptance criteria for the transport backend, but the transport API must not preclude it.

The eventual goal is for a NATS service handler to be written with LeanIn's compiled `async` state-machine surface, not only as a blocking `IO` function. That requires more than the four carriers:

1. **A public handler-authoring surface.** An external package (the NATS service package) must be able to define result-bearing `async def` handlers, receive the generated `run` machine and spawn handle, and document their state layout and failure behavior.
1. **Awaitable NATS operations.** A handler should be able to await publish, request/reply, flush and similar client operations without blocking a carrier. LeanIn's current `async` effect set is closed; either the effect classifier gains a public extension point, or it must accept awaiting a `Task.EAsync`/NATS machine. An `async def` wrapper that itself blocks on `IO` is not sufficient.
1. **A runtime-aware service shell.** The NATS service runtime currently uses `Std.CloseableChannel`, `Std.Condvar`, `IO.asTask` and `IO.Promise`. On LeanIn it should spawn one handler machine per accepted request, preserve the contract's accepted-payload proof, observe completion, support cancellation, and make drain wait for accepted handlers and their response publications.
1. **IO-handler compatibility.** Existing `IO` service handlers must continue to work; a handler API needs either two constructors (IO and LeanIn machine) or a bridge with explicit semantics.
1. **Handler acceptance scenarios.** A LeanIn handler can await a timer and return its answer; a canceled handler is retired within a bound; drain waits for an accepted handler and its response; a handler can await a NATS request/reply; a failing handler reports on the fault channel without stranding its pending entry.

Until these exist, the LeanIn client can offer `Task.EAsync` operations beside the `IO` API, but a handler author cannot yet compose them in an `async def` without an effect extension.

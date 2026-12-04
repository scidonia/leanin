# Transport semantics: trust, cancellation, close

This page states what the four NATS carriers — `nats://`, `tls://`, `ws://`, and `wss://` — rely on once they are
composed from LeanIn's TCP client, verified TLS stream, and generic WebSocket client. It covers trust, the
cancelable read, close, and the entry point of each carrier, then the non-goals and the limits of the evidence.
The workplan and its decisions are in [`docs/nats-transport-plan.md`](nats-transport-plan.md); the consumer-side
requirements are in [`docs/nats-client-transport-requirements.md`](nats-client-transport-requirements.md).

The evidence is manual, loopback-only, and public-boundary: the fixtures drive public executables
(`tcpClient`, `tcpClaim`, `tlsClient`, `wsClient`, `wsCheck`, `controls`) and local Python peers, and assert on
their stdout, exit status, and the fixture's record of what crossed the socket. None of it reaches a non-loopback
address, and none of it proves OpenSSL or libuv internals; the pinned `sc-tls-lean` session is trusted native
code.

## Trust

**The contracted anchors.** The shared `sc-tls-lean` session's loader accepts the caller's PEM file
(`Tls.Config.caFile`), `SSL_CERT_FILE`, and `SSL_CERT_DIR`, together with the TLS 1.2 minimum. A generated CA
verifies a connection through `caFile` (S1, S2's control, S3's control), through `SSL_CERT_FILE` (S11), and
through a rehashed `SSL_CERT_DIR` (S12); a peer that offers only TLS 1.1 is refused while a TLS 1.2 control
succeeds (S10). The loader also loads OpenSSL's default verify paths, with the two environment variables acting
as OpenSSL's overrides and `caFile` added to the same store; the comparison between the variable-named anchors and
the ambient store is what S11's and S12's refusal controls observe. The loader's fallback when the default paths
cannot be loaded — a readable `caFile` as sole anchor, and failure without one — is the implementation's branch,
and no scenario stages that failure; the scenarios establish `caFile` as an anchor (S1–S3).

**Verification has no off switch.** `Tls.Config` carries only `caFile`; there is no flag, environment variable,
or config field that disables verification. An untrusted chain is a typed `Tls.Error.connect` naming the chain
failure and no application byte is written (S2; the same refusal through `wss` in W8), and a trusted chain that
does not name the requested identity is a typed name refusal (S3; through `wss` in W8). A stalled handshake is a
typed `Tls.Error.timeout` inside its bound (S4), and the TLS 1.1 refusal is a typed `connect` naming the protocol
alert (S10).

**The identity is the caller's.** `Tls.start tcp host config` verifies `host`: an IP literal is matched as an
address, and a host name is matched as a host name and also sent as SNI. The fixture records an empty SNI for the
literal `127.0.0.1` and `localhost` for the name, on two connections whose bytes both cross (S1); naming
`127.0.0.2` against the same certificate is an IP-address mismatch (S3, W8).

**What is not contracted.** The compiled default store — the OpenSSL build's `OPENSSLDIR` file and directory,
`$OPENSSLDIR/cert.pem` and `$OPENSSLDIR/certs` — is implemented by the same loader but is explicitly
**uncontracted**: exercising it needs a certificate installed in the host's store, which no offline fixture can
stage reproducibly, so no scenario claims coverage of it. The `wss://` scenarios pass a generated `caFile` and
never rely on the compiled default store (W2, W8). The trusted-base split is the same as for TLS itself: the scenarios observe the stream's
reported routing and outcomes, not OpenSSL's internal verification.

## Cancellation and the read shape

The byte transport's cancelable read is `Transport.recv?`:

```lean
recv? : Hooks → Clock → α → Task.Task Unit → Option Millisecond.Offset →
        Task.EAsync Error (Option (Option ByteArray))
```

Its result keeps the outcomes distinct: outer `none` is the caller's stop, `some none` is end of stream, and
`some (some bytes)` is data; an expired deadline is `.error .deadline`, a closed carrier `.error .closed`, and a
second concurrent read `.busy`. The shape is the decision recorded in
[`docs/nats-transport-plan.md`](nats-transport-plan.md) §6.1: the carrier's reader owns the parked socket read and
publishes its result, and a caller's stop or deadline cancels only the non-consuming readiness wait — never the
reader and never a dequeue.

The observable consequence is that a cancelled read consumes nothing. A parked TCP read that loses to its stop
leaves the later bytes to the next read while a second concurrent read is refused (TC7); a stall sweep that fires
while a read is parked leaves the payload's remainder readable by the next read (T7); a parked WebSocket read
stopped while nothing is pending still receives the message the peer sends after the stop (W5). At the slot
itself, a consumer's stop returns without a clock advance and without taking the bytes, a deadline consumes
nothing, and the reader remains alive until its publication is refused by close (R2). An ordinary receive deadline
is the typed deadline path (TC3), the scripted WebSocket close wait requests a deadline and releases rather than
parking on silence (W4), and close wakes a parked read and a parked write (TC8).

**The additive sized read.** `Transport.recvSized?` is an optional capability:

```lean
recvSized? : Option (Hooks → Clock → α → UInt64 →
             Task.Task Unit → Option Millisecond.Offset →
             Task.EAsync Error (Option (Option ByteArray))) := none
```

`none` is a carrier that cannot honor an explicit size; a caller that supplies `WebSocket` `readSize` to such a
transport is refused with a typed `.io` naming the unsupported capability rather than silently reading unsized.
`WebSocket.connectOver` takes `readSize : Option UInt64 := none` after its `maxMessage` bound, and the client it
returns keeps it: `none` leaves each underlying transport read at the carrier's own size, while `some n` bounds
every handshake and frame chunk through the sized capability. The message layer still assembles and returns
complete messages, so this option caps internal chunks and never truncates a message.
`LeanIn.Net.normalizeReadSize` maps zero and values above 65,536 to the native cap and keeps smaller values. TCP
and TLS provide the capability: a returned chunk is bounded by the normalized size, and plaintext the caller did
not receive stays buffered for the next read, including when a larger read was already completed. `controls
--transport-read-size` seeds that case with an in-flight 65,536-byte read, stops the seed, then reads five bytes
at size two as 2+2+1 exactly once; the zero and above-cap rounds return the same five bytes whole.

**The direct-cancellation limit.** Explicit `Task.cancel` of an outer `EAsync` task still has no
cancellation-to-settlement observer and no atomic ownership transfer, so releasing a read admission after the
carrier settles on cancellation remains prerequisite-blocked. This page does not promise a post-cancel cleanup
callback, waits for a cancelled task to finish its carrier read, or a detached consuming read; `recv?`'s stop and
deadline remain the supported cancellation path, and no model of the trace substitutes for source behavior.

For TLS, the pump is that reader: it owns the socket read and publishes decrypted plaintext into one `ReadSlot`,
so a caller's stop or deadline races only the slot's readiness wait. No scenario stops a live TLS read; the
socket-level stop evidence is TC7 and W5, and the slot's own stop, deadline, and reader ownership are asserted
directly in R2.

## Close

**TCP.** `Tcp.close` is idempotent and bounded. Three closes started before any can finish share one attempt and
all report success, with the later calls recording that they joined it (TC8, `joined=2`); a parked read and a
parked write both complete after the close, and the client waits for the shim's native close acknowledgement
(TC8). A refused native close still aborts a still-parked read's registration, joins the reader, and returns the
failure, with a second close reporting the failure rather than success (TC8, `close-failure`). After the claim
handoff, `close` remains available and idempotent while socket operations are refused (C1d, C1e).

**TLS.** A clean end of stream exists only for the peer's `close_notify`: the clean-close fixture's second read is
`none` and the fixture records `notify=sent` (S6), while a socket that stops without one reads as a typed
`Net.Error.io` naming the truncated stream, and a further read repeats that error instead of parking (S5). The
stream's `close` produces and sends the `close_notify` and then closes the TCP client; the scenarios observe the
peer's `close_notify` as a clean end (S6), its absence as truncation (S5), and a repeated close's success
(`close2=ok` in S1–S3 and S11–S12), while the client's own alert write has no scenario (see the alert-write
limit). A concurrent pair of TLS closes has no independently staged scenario either; the join is the
implementation's lock and recorded terminal state, not a fixture observation.

**WebSocket.** `WebSocket.close` sends a wire-valid close frame and waits for the peer's answering close within a
bound: an answering peer reports `peerClosed` (W4, close-ack), and a silent peer reports `bounded` without
hanging (W4, close-silent). A close-frame write the transport refuses, a close wait whose read fails, and a close
code that may not appear on the wire are loud failures, not a plausible `bounded` (W4); the transport is still
released on those paths. The close payload the peer parses binds what the client actually sent (W4).

A ping is answered by one retained pong write. The payload and writer handle stay with the client, the writer
publishes its result into a one-result readiness slot, and a read's stop or deadline races a waiter on that slot
rather than the writer, so the send completes or fails on its own. A losing read leaves the lease suspended with
its admission still held; exactly one later `recv?` claims it and waits for that same send before reading another
frame, then reports the ping it consumed. Repeated canceled waits are retired by the slot's bounded sweep, and a
failed pong write is surfaced and leaves the client terminal. Because the suspended lease keeps the active-reader
bit set, unchanged `close` takes its existing active-reader branch: it marks the client closed, releases the
transport, and reports `bounded` without writing a competing close frame. `controls --websocket-pong-stop`
observes the stop and deadline cases, the exclusive resume, the bounded readiness count, the failed-write terminal
state, and that close path.

**Channel and runtime.** Closing the closeable channel drains queued values before the next receive reports
closed; parked senders are refused rather than stranded; a send after close enqueues nothing; and a second close
leaves the channel closed rather than reopening it (R1). Closing the carrier retires a parked reader at its next
publication, and a consumer's stop or deadline consumes nothing (R2). Outstanding accepted handlers and their
publish attempts are counted and waited for, and a failing handler is still counted out (R3).

**The alert-write bound is untested.** The TLS close's `close_notify` write is bounded at 1000 ms as a defensive
teardown step. A roughly 30-byte record parks only when the socket's send buffer is full to within its size at the
moment of the close, which a public caller cannot stage deterministically; the test that would exercise it is a
controlled write injected at the stream's alert path, which needs an interface change and is deliberately absent.
The accepted limit in [`tests/tls-client-contract.md`](../tests/tls-client-contract.md) stands: the close's
quiescence path is what the scenarios can exercise, not the alert write.

## Carrier entry points

| carrier | entry points | evidence |
|---|---|---|
| `nats://` | `Tcp.connect` (untyped `IO.Error` channel), or `Tcp.connectAddr`/`Tcp.connectHost` (typed), then `Tcp.transport` | TC1–TC8; C1a–C1e |
| `tls://` | `Tcp.connectAddr`/`connectHost`, `Tls.readPreface` for the plaintext greeting, `Tls.start tcp host config`, `Tls.Stream.transport`, `Tls.close` | S1–S12; S7, S8; C1 |
| `ws://` | `Tcp.connectAddr`, then `WebSocket.connectOver Tcp.transport hooks clock tcp authority target` (with `readSize`) | WS2, W1, W4, W5, W7 |
| `wss://` | `Tcp.connectAddr`, `Tls.start`, then `WebSocket.connectOver` with `Tls.Stream.transport` over the stream (with `readSize`) | W2, W8; WS3 |

**TCP.** `Tcp.connect` opens the same client on the untyped `IO.Error` channel; `Tcp.connectAddr` and
`Tcp.connectHost` are the typed forms the carriers use. `Tcp.connectAddr` takes a `Std.Net.SocketAddress` in
either family and `Tcp.connectHost` resolves A and
AAAA records under one total deadline. A refused connect is the typed `.connect` and an expired budget the
typed `.deadline` (TC2, TC6); the same public taxonomy's `.dns` and `.io` name resolution and local socket or
loop failures, and no scenario stages a DNS refusal. The
IPv6 path is not silently mapped to IPv4 (TC4), and the hostname path succeeds through an A-only listener and
through an AAAA-only listener in turn (TC5). One reader and one writer are admitted; a second concurrent read is
`.busy` (TC7), and the exclusive `Tcp.claim` is refused while a read, write, or earlier claim is active and after
close or shutdown (C1a–C1d), while a claimed client refuses further socket work and stays closeable (C1e).

**Direct TLS.** NATS direct TLS is not TLS-first: the caller connects TCP, reads the plaintext `INFO` line with
`Tls.readPreface`, and then calls `Tls.start` on the same client. The TLS-first convenience `connect host port
config` from requirements §3.3 is not implemented. Both consumer carriers connect TCP themselves and call
`Tls.start` — NATS direct TLS because the greeting precedes the handshake, and `wss` because it upgrades an
already connected socket — so the TCP step is the caller's. Every TLS scenario connects with `Tcp.connect` before
`Tls.start` (S1–S12). The preface bytes are compared byte-for-byte through hex, the upgrade establishes on the
same socket, and the listener receives the `CONNECT` line only after
the handshake (S7). A plaintext suffix after the greeting is refused before any TLS byte is produced (S9).
`Tls.start` takes the client through `Tcp.claim`, which refuses an active read, an active write, or an earlier
claim with `.busy` (C1a–C1c) before any TLS byte is written; the TLS scenarios start from an idle client
(S1–S12). A failed establishment reports the typed refusal and closes the TCP
client without leaving a session behind; the scenarios observe the refusal and the absence of application bytes
(S2, S3), not the socket's teardown. One writer reaches the peer in order; a second concurrent `sendAll` is
`.busy` (S8). The WebSocket
layer contains no TLS code: `wss` is the same upgrade and message layer over `Tls.Stream.transport` (W2).

**WebSocket.** `WebSocket.connectOver` validates the authority and origin-form target before it writes, validates
the 101 response's `Sec-WebSocket-Accept` against the client's nonce, and releases the transport on a failed
upgrade (WS2, WS3, W7). Binary payloads reach the caller byte for byte and text is not reinterpreted as binary
(W1, W6); fragmented messages assemble and an announced length past the bound is refused from the header (W3);
pings are surfaced and answered (W6); close is bounded and the peer's close is observed (W4); a stop during a
parked read preserves the later bytes (W5). Over `wss`, a refused chain, a name mismatch, and a handshake deadline
keep the TLS layer's own constructor at establishment, while a cut without `close_notify` reaches the caller
through the generic channel as a typed I/O truncation (W8). The pure codec vectors are WS1.

**Runnable examples.** [`examples/ws-echo/`](../examples/ws-echo/README.md) builds one client that echoes a
262-byte binary message over `ws://` and over `wss://` using a CA generated by
[`tests/tls-fixture.sh`](../tests/tls-fixture.sh). Its peer checks the same payload the client compares, so both
sides' records bind the exchange. The exact commands are in that directory's README; the peers bind loopback only.

## Platform support

**Windows is unavailable.** LeanIn's socket path is built and supported on Linux only for now. The flake
exposes exactly two systems, `x86_64-linux` and `aarch64-linux`, and no Windows system; the CI jobs in
[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) run on `ubuntu-latest`. Nothing selects a Windows build
or a Windows accept mode.

**The shim is POSIX C.** [`lakefile.lean`](../lakefile.lean) compiles [`c/netuv.c`](../c/netuv.c) into the
`netuv` `extern_lib`, and that file includes `<netinet/in.h>`, `<arpa/inet.h>`, `<sys/socket.h>`, and
`<unistd.h>`, reads its monotonic clock with `clock_gettime(CLOCK_MONOTONIC)`, writes its opt-in counters with
`dprintf`, and closes descriptors with `close`. There is no Windows branch in it and no portability layer
supplying those calls on Windows.

**libuv's IOCP backend is not LeanIn support.** The comment at the top of `c/netuv.c` names libuv's epoll,
kqueue, and IOCP backends when it explains why that shim exists instead of the raw epoll one. IOCP names a libuv
backend, not a LeanIn one: no path in this package is built or tested against it, so libuv supporting Windows
does not make LeanIn support Windows.

**The accept-group handoff is non-Windows.** A listener group has two routes. Independent `SO_REUSEPORT`
listeners are one per loop; the fallback acceptor is a single loop that owns the bound socket and queues each
accepted socket's duplicated descriptor to a target loop round-robin, where `uv_tcp_open` adopts it. The second
route exists because libuv documents platforms whose `SO_REUSEPORT` does not load-balance TCP connections, but it
is a load-balancing route, not a Windows compatibility mode. It is non-Windows because it hands over a POSIX
descriptor through `dup` and `uv_tcp_open`; it is not a Windows fallback and does not make a Windows build work.
On the current host, `nix develop -c bash tests/per-loop-listener-contract.sh PL2` is the control for that
handoff; it says nothing about Windows.

**The follow-up is [`scidonia/leanin#60`](https://github.com/scidonia/leanin/issues/60).** There is no Windows
selector in the flake and no Windows fallback in the shim.

## Non-goals

Requirements §6 is unchanged, and none of these are acceptance criteria for the carriers: Unix-domain sockets;
MQTT, leafnode, gateways, or HTTP; reconnect, subscription replay, or connection pooling inside LeanIn; client
certificates or mTLS; WebSocket extensions, compression, or subprotocol negotiation; HTTP/2, HTTP/3, QUIC,
proxies, or TLS termination; browser integration; and any change to existing LeanIn server/HTTP behavior or its
proofs. The examples and the contracts stay within loopback TCP/TLS/WebSocket.

## Evidence and limits

The carrier contracts are manual and run on Linux loopback from the dev shell:

```sh
nix develop -c lake build tcpClient wsClient wsCheck tlsClient tcpClaim controls
nix develop -c lake exe controls --transport-read-size
nix develop -c lake exe controls --websocket-pong-stop
nix develop -c bash tests/tls-client-contract.sh --read-size
nix develop -c bash tests/websocket-client-contract.sh WS2 W2 W1 W3 W4 W5 W6
nix develop -c bash tests/transport-acceptance.sh
```

`tests/transport-acceptance.sh` builds those executables, then runs the existing fixtures with every carrier
scenario: TCP `TC1`–`TC8`, claim `C1a`–`C1e`, TLS `S1`–`S12`, WebSocket `WS1`–`WS3` and `W1`–`W8`, and runtime
`R1`–`R3`. It prints one line per group and distinguishes a setup error (exit 2) from a scenario's own failed
assertion (exit 1); it stays manual because the fixtures bind loopback sockets and the `wss` paths need the dev
shell's `openssl` and `python3`. CI builds the socket executables but does not run these fixtures. `T7` lives in
[`tests/read-deadline-contract.md`](../tests/read-deadline-contract.md) and runs separately as
`nix develop -c bash tests/read-deadline-contract.sh T7`; it drives the runtime's read registration under a
scripted sweep rather than through a carrier.

What the evidence does establish is the public executables' routing of identity, deadlines, cancellation, close,
and peer bytes. What it does not establish: OpenSSL internals, libuv internals, or the kernel's socket buffers;
behavior under a real network partition or an OS-level connect timeout; a live-clock race for the sweep order
(T7 scripts the order instead); a wall-clock WebSocket close bound on the scripted close paths (W4's deadline is
scripted, while the live `ws://` and `wss://` carriers do run); a concurrent pair of TLS closes; the TLS alert
write; or the compiled default trust store. The trusted base and the uncontracted default store are recorded in
[`tests/tls-client-contract.md`](../tests/tls-client-contract.md) and
[`tests/websocket-client-contract.md`](../tests/websocket-client-contract.md), and the corresponding limit is
restated where the code lives (`LeanIn/Net/Tls.lean`).

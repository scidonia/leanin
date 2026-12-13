# Transport semantics: cancellation and close

This page states what LeanIn's transport layer — the TCP client and the owner-pinned client — provides to a consumer that composes the `nats://` NATS carrier from it. TLS and certificate policy belong to downstream protocol packages: LeanIn provides no TLS stream, TLS client, or `tls://` carrier, and this page describes no LeanIn TLS route. The NATS client's `ws://` and `wss://` carriers still need a WebSocket layer, but that layer is not part of LeanIn; it lives in `sc-http-lean`. The page covers the cancelable read, close, and the entry point of each carrier, then the non-goals and the limits of the evidence. The workplan and its decisions are in [`docs/nats-transport-plan.md`](nats-transport-plan.md); the consumer-side requirements are in [`docs/nats-client-transport-requirements.md`](nats-client-transport-requirements.md).

The carrier evidence is loopback-only and public-boundary: the fixtures drive public executables (`tcpClient`, `tcpClaim`, `controls`) and local Python peers, and assert on their stdout, exit status, and the fixture's record of what crossed the socket. The TCP and claim groups run manually from the dev shell; the standalone subset runs in CI through the runner's `STANDALONE` selector. None of it reaches a non-loopback address, and none of it proves libuv internals.

## Cancellation and the read shape

The byte transport's cancelable read is `Transport.recv?`:

```lean
recv? : Hooks → Clock → α → Task.Task Unit → Option Millisecond.Offset →
        Task.EAsync Error (Option (Option ByteArray))
```

Its result keeps the outcomes distinct: outer `none` is the caller's stop, `some none` is end of stream, and `some (some bytes)` is data; an expired deadline is `.error .deadline`, a closed carrier `.error .closed`, and a second concurrent read `.busy`. The shape is the decision recorded in [`docs/nats-transport-plan.md`](nats-transport-plan.md) §6.1: the carrier's reader owns the parked socket read and publishes its result, and a caller's stop or deadline cancels only the non-consuming readiness wait — never the reader and never a dequeue.

The observable consequence is that a cancelled read consumes nothing. A parked TCP read that loses to its stop leaves the later bytes to the next read while a second concurrent read is refused (TC7); a stall sweep that fires while a read is parked leaves the payload's remainder readable by the next read (T7). At the slot itself, a consumer's stop returns without a clock advance and without taking the bytes, a deadline consumes nothing, and the reader remains alive until its publication is refused by close (R2). An ordinary receive deadline is the typed deadline path (TC3), and close wakes a parked read and a parked write (TC8).

**The owner-pinned client keeps a completed read across a lost wait.** `Tcp.PinnedClient.connect` opens the handle, and `Tcp.PinnedClient.transport` is the dictionary over it: its `recv?` starts one native read as its own computation and publishes the completed outcome into a one-slot buffer, then races only that slot's non-consuming readiness wait. A stop or an expired deadline ends only the wait, and the read's outcome — whenever it completes — stays buffered for the next `recv?` (PC6s, PC6d) only if the slot stays open until that publication: a close that arrives first refuses the publication, and the next receive then reports `.closed` (PC7). A second concurrent read is `.busy` (PC4D). The native read is not handed the caller's stop or deadline, so neither settles it; the scenarios observe the retained payload rather than which OS read delivered it, so native-read continuity is source evidence, and [`tests/pinned-client-contract.md`](../tests/pinned-client-contract.md) carries them.

**The additive sized read.** `Transport.recvSized?` is an optional capability:

```lean
recvSized? : Option (Hooks → Clock → α → UInt64 →
             Task.Task Unit → Option Millisecond.Offset →
             Task.EAsync Error (Option (Option ByteArray))) := none
```

`none` is a carrier that cannot honor an explicit size; the capability is the caller's signal that a sized read is available. `LeanIn.Net.normalizeReadSize` maps zero and values above 65,536 to the native cap and keeps smaller values. TCP provides the capability: a returned chunk is bounded by the normalized size, and plaintext the caller did not receive stays buffered for the next read, including when a larger read was already completed. `controls --transport-read-size` seeds that case with an in-flight 65,536-byte read, stops the seed, then reads five bytes at size two as 2+2+1 exactly once; the zero and above-cap rounds return the same five bytes whole.

**The direct-cancellation limit.** Explicit `Task.cancel` of an outer `EAsync` task still has no cancellation-to-settlement observer and no atomic ownership transfer, so releasing a read admission after the carrier settles on cancellation remains prerequisite-blocked. This page does not promise a post-cancel cleanup callback, waits for a cancelled task to finish its carrier read, or a detached consuming read; `recv?`'s stop and deadline remain the supported cancellation path, and no model of the trace substitutes for source behavior.

## Close

**TCP.** `Tcp.close` is idempotent and bounded. Three closes started before any can finish share one attempt and all report success, with the later calls recording that they joined it (TC8, `joined=2`); a parked read and a parked write both complete after the close, and the client waits for the shim's native close acknowledgement (TC8). A refused native close still aborts a still-parked read's registration, joins the reader, and returns the failure, with a second close reporting the failure rather than success (TC8, `close-failure`). After the claim handoff, `close` remains available and idempotent while socket operations are refused (C1d, C1e).

**Channel and runtime.** Closing the closeable channel drains queued values before the next receive reports closed; parked senders are refused rather than stranded; a send after close enqueues nothing; and a second close leaves the channel closed rather than reopening it (R1). Closing the carrier retires a parked reader at its next publication, and a consumer's stop or deadline consumes nothing (R2). Outstanding accepted handlers and their publish attempts are counted and waited for, and a failing handler is still counted out (R3).

## Carrier entry points

| carrier             | entry points                                                                                                                                                                                     | evidence         |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------- |
| `nats://`           | `Tcp.connect` (untyped `IO.Error` channel), or `Tcp.connectAddr`/`Tcp.connectHost` (typed), then `Tcp.transport`                                                                                 | TC1–TC8; C1a–C1e |
| owner-pinned client | `Tcp.PinnedClient.connect`, then `Tcp.PinnedClient.transport`                                                                                                                                    | PC1–PC7          |
| connected stream    | `Tcp.connectedStream` over a `Tcp.Client` (`ε = IO.Error`), or `Tcp.PinnedClient.connectedStream` over the owner-pinned handle (`ε = LeanIn.Net.Error`), each a `LeanIn.Net.ConnectedStream ε α` | CS4; CS5         |

**The owner-pinned client is additive.** `Tcp.PinnedClient.connect` takes the same `Std.Net.SocketAddress` as `Tcp.connectAddr` and opens a handle pinned to the carrier step that calls it; `Tcp.PinnedClient.transport` is the `Transport` dictionary over it, and the handle's operations are owner-only — a foreign step, the same worker index of another executor, and an unbound step are refused as `.io` before any socket work (PC3R–PC3U, [`tests/pinned-client-contract.md`](../tests/pinned-client-contract.md)). No existing entry changes: `Tcp.connect`, `Tcp.connectAddr`, `Tcp.connectHost` and `Tcp.transport` keep their signatures. TLS is not built into `PinnedClient`; a downstream TLS layer composes over the `Transport` dictionary the handle returns, with certificate policy its own. A shared handle and per-write cancellation are not part of this surface.

**The connected-stream interface is additive.** `LeanIn.Net.ConnectedStream ε α` is a record over the carrier handle `α` whose `read`, `write`, `flush` and `close` each report on that carrier's own error type `ε`: `read` returns at most the requested number of bytes or `none` at end of stream, `write` reports how many bytes the carrier accepted, `flush` pushes whatever output the carrier holds, and `close` reports a refusal rather than hiding it. `Tcp.connectedStream` is the `IO.Error` instance over a `Tcp.Client`, and `Tcp.PinnedClient.connectedStream` is the `LeanIn.Net.Error` instance over the owner-pinned handle under the same owner-only rule (CS4, CS5, [`tests/stream-contract.md`](../tests/stream-contract.md)). Both native instances flush as a no-op because a connected TCP handle buffers no writes, and `write` sends the whole buffer and reports its full length because a native write either accepts all of it or fails. The `Transport` dictionaries are unchanged — `Tcp.transport` and `Tcp.PinnedClient.transport` keep their signatures and semantics — so one handle can be driven through either interface.

**TCP.** `Tcp.connect` opens the same client on the untyped `IO.Error` channel; `Tcp.connectAddr` and `Tcp.connectHost` are the typed forms the carriers use. `Tcp.connectAddr` takes a `Std.Net.SocketAddress` in either family and `Tcp.connectHost` resolves A and AAAA records under one total deadline. A refused connect is the typed `.connect` and an expired budget the typed `.deadline` (TC2, TC6); the same public taxonomy's `.dns` and `.io` name resolution and local socket or loop failures, and no scenario stages a DNS refusal. The IPv6 path is not silently mapped to IPv4 (TC4), and the hostname path succeeds through an A-only listener and through an AAAA-only listener in turn (TC5). One reader and one writer are admitted; a second concurrent read is `.busy` (TC7), and the exclusive `Tcp.claim` is refused while a read, write, or earlier claim is active and after close or shutdown (C1a–C1d), while a claimed client refuses further socket work and stays closeable (C1e).

**The clock seam is additive, and the live clock is still the default.** The connect entries have `*WithClock` variants — `Tcp.connectWithClock`, `Tcp.connectAddrWithClock`, `Tcp.connectHostWithClock`, `Tcp.connectHostRootWithClock` — that take the caller's `Runtime.Clock` for the runtime-managed deadlines on their route: a host connect's total budget and stagger timers, and the returned client's stored clock that `recv`'s idle deadline is measured on; the native per-attempt connect timer behind `Runtime.Io.connect` stays outside the seam and keeps its own timer. The serve-accept loops have `Runtime.serveUntilStoppedWithClock` and `Runtime.serveUntilStoppedWithDeadlineWithClock`, which take the caller's clock for the poll interval and, in the deadline variant, the grace timer. The live-clock entries are unchanged: `Tcp.connect`, `Tcp.connectAddr`, `Tcp.connectHost`, `Tcp.connectHostRoot`, `Runtime.serveUntilStopped` and `Runtime.serveUntilStoppedWithDeadline` keep their signatures and build `Clock.live hooks` themselves, and no `WithClock` path selects a live clock (CS1, [`tests/clock-seam-contract.md`](../tests/clock-seam-contract.md), run `nix develop -c bash tests/clock-seam-contract.sh CS1`).

## Platform support

**Windows is unavailable.** LeanIn's socket path is built and supported on Linux only for now. The flake exposes exactly two systems, `x86_64-linux` and `aarch64-linux`, and no Windows system; the CI jobs in [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) run on `ubuntu-latest`. Nothing selects a Windows build or a Windows accept mode.

**The shim is POSIX C.** [`lakefile.lean`](../lakefile.lean) compiles [`c/netuv.c`](../c/netuv.c) into the `netuv` `extern_lib`, and that file includes `<netinet/in.h>`, `<arpa/inet.h>`, `<sys/socket.h>`, and `<unistd.h>`, reads its monotonic clock with `clock_gettime(CLOCK_MONOTONIC)`, writes its opt-in counters with `dprintf`, and closes descriptors with `close`. There is no Windows branch in it and no portability layer supplying those calls on Windows.

**libuv's IOCP backend is not LeanIn support.** The comment at the top of `c/netuv.c` names libuv's epoll, kqueue, and IOCP backends when it explains why that shim exists instead of the raw epoll one. IOCP names a libuv backend, not a LeanIn one: no path in this package is built or tested against it, so libuv supporting Windows does not make LeanIn support Windows.

**The accept-group handoff is non-Windows.** A listener group has two routes. Independent `SO_REUSEPORT` listeners are one per loop; the fallback acceptor is a single loop that owns the bound socket and queues each accepted socket's duplicated descriptor to a target loop round-robin, where `uv_tcp_open` adopts it. The second route exists because libuv documents platforms whose `SO_REUSEPORT` does not load-balance TCP connections, but it is a load-balancing route, not a Windows compatibility mode. It is non-Windows because it hands over a POSIX descriptor through `dup` and `uv_tcp_open`; it is not a Windows fallback and does not make a Windows build work. On the current host, `nix develop -c bash tests/per-loop-listener-contract.sh PL2` is the control for that handoff; it says nothing about Windows.

**The follow-up is [`scidonia/leanin#60`](https://github.com/scidonia/leanin/issues/60).** There is no Windows selector in the flake and no Windows fallback in the shim.

## Non-goals

Requirements §6 is unchanged, and none of these are acceptance criteria for LeanIn's carriers: Unix-domain sockets; MQTT, leafnode, gateways, or HTTP; reconnect, subscription replay, or connection pooling inside LeanIn; HTTP/2, HTTP/3, QUIC, or proxies; browser integration; and any change to existing LeanIn serving behavior or its proofs. The contracts stay within loopback TCP.

## Evidence and limits

The TCP and claim carrier contracts are manual and run on Linux loopback from the dev shell; the runnable standalone subset is CI-gated through the `STANDALONE` selector. The manual aggregate:

```sh
nix develop -c lake build tcpClient tcpClaim controls
nix develop -c lake exe controls --transport-read-size
nix develop -c bash tests/transport-acceptance.sh
```

`tests/transport-acceptance.sh` with no argument builds those executables, then runs the manual groups it owns: TCP `TC1`–`TC8`, claim `C1a`–`C1e`, and runtime `R1`–`R3`. It prints one line per group and distinguishes a setup error (exit 2) from a scenario's own failed assertion (exit 1). That no-argument aggregate stays manual because its TCP and claim groups are the socket-backed client fixtures `.github/workflows/ci.yml` keeps by hand. CI runs the `STANDALONE` selector instead, `nix develop -c bash tests/transport-acceptance.sh STANDALONE`, which drives the standalone runtime contracts enumerated in [`tests/transport-acceptance.md`](../tests/transport-acceptance.md) without the TCP and claim groups. The selector reports `PC1`, `RV2`–`RV4`, `PA1` and `PA10` as excluded. `PC1` is excluded because its own `Then` fails under the owner-loop rule. `RV2`–`RV4` are blocked by missing seams rather than a stale signature: raw `Runtime.Io.recvRaw` completion, a timeout/registration barrier after submission, and a registration context (issue #110). `PA1` targets an unavailable `Runtime.Scope.toImpl`, and `PA10`'s generated caller does not compile against the current API. `RV1`, `RV5` and `RV6` compile against the current pinned surface and run. `tests/transport-acceptance.md` records the mismatch for each. `T7` lives in [`tests/read-deadline-contract.md`](../tests/read-deadline-contract.md) and runs separately as `nix develop -c bash tests/read-deadline-contract.sh T7`; it drives the runtime's read registration under a scripted sweep rather than through a carrier.

The connected-stream scenarios are likewise separate from this aggregate: `tests/stream-contract.sh` drives `CS1`–`CS5`, with `CS1`–`CS3` against a deterministic in-process fake and `CS4` (the TCP adapter) and `CS5` (the pinned-client adapter) against temporary loopback peers. The aggregate runner above neither builds nor runs them; [`tests/stream-contract.md`](../tests/stream-contract.md) records each scenario.

What the evidence does establish is the public executables' routing of identity, deadlines, cancellation, close, and peer bytes. What it does not establish: libuv internals, or the kernel's socket buffers; behavior under a real network partition or an OS-level connect timeout; or a live-clock race for the sweep order (T7 scripts the order instead).

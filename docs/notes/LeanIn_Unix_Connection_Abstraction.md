# Unix-domain connection abstraction for HTTP client carriers

## Status and scope

This is a design decision record for the connection abstraction downstream HTTP client
carriers use over filesystem-path Unix-domain sockets in LeanIn `v0.36.0`
(`02b5feb520ee03e2a33eef7cb38591c84be6e70a`). It answers the client-abstraction question in
`scidonia/leanin` issue #338 A3.

The note changes no runtime API, public signature, type, or source in LeanIn. It records which
abstraction the downstream carrier `TransportLeanin.Unix` in `scidonia/sc-http-lean` (issue #264)
builds on, compares the two options issue #338 A3 names, states what future changes owe to
existing behavior contracts, and names the owners of the follow-up work. Nothing here describes a
new LeanIn runtime route as implemented.

## Context and constraints

`LeanIn.Net.Unix.connectPinned` already returns the established pinned connection handle rather
than a Unix-specific client. Its signature is:

```lean
Unix.connectPinned (e : Runtime.Executor cap) (path : ByteArray) (timeoutMs : UInt32 := 10000) :
    Task.EAsync Runtime.Io.ConnectFailure Runtime.PinnedConn
```

(`LeanIn/Net/Unix.lean:132`). The module documentation at `LeanIn/Net/Unix.lean:120-134` records
that the path is validated before submission by `Runtime.connectPipePinned` (empty path, NUL byte,
more than 107 bytes; `LeanIn/Runtime/Net.lean:6107`), that a thread owning no carrier loop is
refused rather than falling back to the default context, that the connection is born pinned on
the calling thread's carrier, that its delivery route is published before the call returns, and
that owner-lane operations are refused off the owning lane.

`Runtime.PinnedConn` supplies the owner-gated operations the byte carrier needs directly:
`send` (`LeanIn/Runtime/Net.lean:4062`), `sendAll` (`:4085`), `shutdown` (`:4113`), `close`
(`:4125`), and the `PinnedStream PinnedConn` dictionary at `:4139`. For receive it supplies the
plain `recv?` (`:2426`) and the per-call-controlled `recvWith?` (`:2992`) and `recvWithPinned`
(`:3035`) with `PinnedRecvControls` (`:2150`, defaults `size := 65536`, `deadline := none`,
`stop := none`).

`Runtime.PinnedConn` has none of the higher-level pieces `LeanIn.Net.Tcp.PinnedClient` adds:
the owner-pinned one-slot cancelable read, the `Tcp.Transport` dictionary, `connectedStream`, or
the HTTP client session and stream-handle exchange. Meanwhile `packages/transport-leanin` in
`scidonia/sc-http-lean` currently exposes an HTTP/1.1 carrier only over `Tcp.PinnedClient`
(issue #264). Its shared byte seam is the `TransportLeanin.Exchange.Transport` record:

- `recv : Controls → Runtime.Clock → Option Offset → EA (Except LeanIn.Net.Error (Option (Option ByteArray)))`,
- `send : ByteArray → EA Unit`,
- `close : Unit → EA Unit`.

Issue #264 asks for a two-layer `TransportLeanin.Unix` over `Runtime.PinnedConn` obtained from
`Unix.connectPinned`: a byte carrier layer building that shared `Exchange.Transport` record, and a
`sessionTransport` layer exporting `send` and `sendBounded?` in the first slice, reusing the
existing exchange engine rather than defining a new `Http.Session.Transport`. The first slice has
no `openStream?`/`openStreamPolicy?`/`sendSource?`, no pooling, and no `Client`/`Standalone`
facades, and it carries a pinned `FixedAuthority` whose URL and `Host` checks run before connect
and before any write.

Two constraints shape the decision:

- Filesystem-path Unix sockets are Linux-target-only in this repository; checks use a temporary
  socket path inside a temporary directory, and no abstract-namespace name or Windows named-pipe
  meaning is promised (`LeanIn/Net/Unix.lean:24-43`).
- Issue #338 A3 forbids a near-duplicate `Unix.PinnedClient` clone of the TCP-specific client.

## Option comparison

Issue #338 A3 names two options and excludes a third.

### Option (a): `transport-leanin` abstracts a minimal connection capability over `Runtime.PinnedConn`

Under this option the downstream Unix carrier builds its `Exchange.Transport` record directly over
the `Runtime.PinnedConn` returned by `Unix.connectPinned`. Its send side maps
`Runtime.PinnedConn.sendAll`, its close side maps `Runtime.PinnedConn.close` (with `shutdown` and
`Runtime.PinnedStream` available where a half-close or stream shape is needed), and its receive
side maps `Runtime.PinnedConn.recvWith?`/`recvWithPinned` with `PinnedRecvControls` for size,
per-call deadline, and caller stop.

The receive outcomes are documented at `LeanIn/Runtime/Net.lean:2957-2962` and `:2999-3015`:

| Outcome | Meaning |
| --- | --- |
| `.ok (some (some bytes))` | data, including a short read; one read per call, no hidden retry or accumulation |
| `.ok (some none)` | clean end of stream |
| `.ok none` | per-call deadline or stall expiry |
| `.error .cancelled` | ready or fired caller stop arm; also the calling step's `ctx.cancel` for `recvWithPinned` |
| `.error .closed` | connection-owner close when it wins the close registration |
| `.error (.io ...)` | raw read or loop failure, or absent/foreign owner-lane refusal before any socket submission |

The two controlled receives differ in one documented detail: `recvWith?` does not observe the
calling operation's `ctx.cancel` token, while `recvWithPinned` does (`LeanIn/Runtime/Net.lean:2981-2982`,
`:3003-3004`). Both document the same cancellation limit: withdrawing the Lean read registration
makes completion inert and retires any timer or stall slot, but a native libuv read already
accepted by a loop cannot be recalled, and a later native completion is consumed into a discarded
outcome. This is not a lossless-cancelable receive (`:2987-2989`, `:3028-3031`). In particular, a
stop or deadline that wins in `recvWith?`/`recvWithPinned` retains no slot outcome for the next
call, and the note must not promise the `Tcp.PinnedClient.recv?` retention guarantee.

Existing LeanIn contract evidence also records a limit on the `.error .closed` row:
`tests/local-propagation-contract.md:539-546` (LP17) states that `PinnedConn.recvWithPinned` has
no publicly reachable `.error .closed` outcome through the tested route, because route-taking
operations refuse after executor stop and explicit `PinnedConn.close` does not fire owner close
slots. The outcome remains documented source behavior, but a downstream contract must not assert
it as a publicly drivable scenario without first establishing a reachable public route.

The downstream seam receives this encoding as follows. In `sc-http-lean`'s
`TransportLeanin/Exchange.lean` (issue #264), `tcpTransport` builds the `Exchange.Transport`
record from `PinnedClient.recv?`, `PinnedClient.sendAll`, and `PinnedClient.close`, and
`readTransportBound` maps the transport's `Some (Some bytes)`, `Some none`, outer `none`, and
`.error .deadline` results to data, end of stream, stop, deadline, and receive failure. A Unix
adapter built on `Runtime.PinnedConn.recvWith?` must map that encoding carefully: `.ok none` is
deadline or stall expiry (not caller stop), `.error .cancelled` is caller stop or cancellation,
`.ok (some none)` is clean end of stream, and `.error (.io ...)` is failure or owner refusal. It
cannot reuse the TCP slot-retention semantics because `Runtime.PinnedConn` offers no slot.

### Option (b): factor a generic `PinnedClient` core out of `Tcp.PinnedClient`

`Tcp.PinnedClient` is an owner-only opaque token over one ticketed connection
(`LeanIn/Net/Tcp.lean:2541-2554`, `:2926`). Its private representation (`:2882`) holds the
connection, the owner-stop route capability captured by the connect, a `Std.Mutex State`, a
one-slot `PinnedSlot`, and a suffix buffer. Its header documentation records a locked duplex
lifecycle: one read and one write may be active together, a second operation in an occupied
direction is `.busy`, one close is elected through open, closing, and terminal, and a released
handle refuses new operations as `.closed`.

Its selectable `recv?` (`LeanIn/Net/Tcp.lean:3415-3419`) returns outer `none` on the caller stop
and `.error .deadline` on an expired deadline, and neither consumes the one-slot outcome, so bytes
produced after a lost wait stay buffered for the next receive. Its `transport` dictionary (`:3805`)
advertises `recv?` and `recvSized?`; `connectedStream` (`:3880`) adds `recv?`, `recvUntil?`, and
`finish?`; and it carries `ClientSession`/`StreamHandle` exchange handles (`:3967`, `:3992`,
`openSession` at `:4409`, `openStream` at `:4008`). Those mechanisms are TCP-specific in their
surface and their retention contract.

Option (b) would extract a generic core and rebuild `Tcp.PinnedClient` and a `Unix.PinnedClient`
as thin constructors over it. That changes the layout and lifecycle risk surface of an already
public, contract-pinned TCP handle, and it would move HTTP-carrier policy such as read bounds and
fixed-authority checks toward LeanIn. No current LeanIn consumer requires Unix session or stream
handles, and the one concrete downstream consumer (`sc-http-lean` #264) needs only a byte carrier
over `Runtime.PinnedConn`.

### Rejected: a near-duplicate `Unix.PinnedClient` clone

Cloning `Tcp.PinnedClient` into a parallel `Unix.PinnedClient` is rejected explicitly, as issue
#338 A3 states ("No near-duplicate `Unix.PinnedClient` clone of the TCP-specific client"). It
would duplicate the owner-lane lifecycle, close election, one-slot receive buffer,
`recv?`/`recvUntil?`/`connectedStream` surface, session/stream handles, and the associated
TCP-specific contract checks for no downstream requirement, while creating two receive-retention
semantics that would diverge over time.

### Outcome and retention difference

| Aspect | `Tcp.PinnedClient.recv?` (`LeanIn/Net/Tcp.lean:3415-3419`) | `Runtime.PinnedConn.recvWith?` / `recvWithPinned` (`LeanIn/Runtime/Net.lean:2992`, `:3035`) |
| --- | --- | --- |
| Caller stop | outer `none` | `.error .cancelled` |
| Deadline expiry | `.error .deadline` | `.ok none` |
| Clean end of stream | `some none` | `.ok (some none)` |
| Data | `some (some bytes)` | `.ok (some (some bytes))`; one read per call, short read possible |
| Retention across a lost wait | one-slot outcome stays for the next receive | no slot; a late native completion is discarded, not retained |
| Owner close | `.error .closed` for a closed handle | `.error .closed` documented, but not publicly drivable via the tested route (LP17) |
| Cancellation token | caller stop arm and deadline | `recvWith?` observes the stop arm; `recvWithPinned` also observes `ctx.cancel` |

## Decision

Choose issue #338 A3 option (a): **`transport-leanin` abstracts a minimal connection capability
over `Runtime.PinnedConn`**. The downstream Unix carrier builds its byte-carrier
`TransportLeanin.Exchange.Transport` record directly over the `Runtime.PinnedConn` returned by
`Unix.connectPinned`, mapping `sendAll` for writes, `recvWith?`/`recvWithPinned` with
`PinnedRecvControls` for cancelable bounded reads, `close` (and `shutdown` where a write half-close
is needed) for release, and `Runtime.PinnedStream PinnedConn` only if a connected-stream shape is
required by a later slice. The adapter maps `Runtime.PinnedConn`'s outcome encoding into the
`Exchange.Transport` shape as described above and promises no slot retention or lossless
cancellation.

No LeanIn runtime change is part of this decision. LeanIn's `Runtime.PinnedConn`, `LeanIn.Net.Unix`,
and `LeanIn.Net.Tcp.PinnedClient` remain as they are. Option (b) is deferred, not rejected in
principle: reopen it only if a later LeanIn consumer needs more than the byte seam, for example a
Unix `connectedStream` with `recvUntil?`/`finish`, a LeanIn `Transport` dictionary, or HTTP client
`ClientSession`/`StreamHandle` exchange. If reopened, existing `Tcp.PinnedClient` contract checks
must be preserved unchanged.

## Behavior-contract obligations

Existing `Tcp.PinnedClient` contract checks are preserved unchanged, pinning TCP's owner-lane
lifecycle and slot-retention contract. The TCP client contract files and scenarios are:

- `tests/pinned-client-contract.md`: PC1, PC2, PC3R, PC3S, PC3A, PC3C, PC3X, PC3U, PC4D, PC4W,
  PC4C, PC4L, PC5, PC6s, PC6d, PC7.
- `tests/pinned-client-fastpath-contract.md`: PFP1, PFP2, PFP3, PFP4, PFP5.
- `tests/connected-stream-finish-contract.md`: CF5, CF6, CF7, CF12 (among CF1–CF13).
- `tests/pinned-client-streaming-contract.md`: PCS1–PCS8.
- `tests/parked-lane-contract.md`: PK4 (among PK1–PK4).

The Unix listener and connector checks remain unchanged as well: `tests/uds-listener-contract.md`
UDS1–UDS8, UA1–UA3, UA2b, UB1–UB3. Existing pinned Unix route evidence remains in place:
`tests/uds-pinned-contract.md` UP1–UP6 pins `Unix.connectPinned` owner-lane behavior, off-lane
refusals, and the twin reader over the `Runtime.PinnedConn` record.

In addition, a Unix connect/recv/send/close behavior contract over a temporary socket path is
required when a change exercises this abstraction. It is Linux-only, drives an owner-lane
temporary socket path, and covers:

- connect through `Unix.connectPinned` and a successful owner-lane exchange;
- normal receive data, short-read framing per call, and clean end of stream;
- `send`/`sendAll` writes and their owner-lane refusals;
- `close`, including behavior after close;
- the documented `recvWith?`/`recvWithPinned` outcome mapping: `.ok (some (some bytes))` data,
  `.ok (some none)` EOF, `.ok none` deadline or stall expiry, `.error .cancelled` stop (and
  `ctx.cancel` for `recvWithPinned`), `.error (.io ...)` failure or refusal, and the non-retention
  limit that a stop or deadline losing wait retains no slot outcome. It must not assert the
  `.error .closed` outcome as publicly drivable via the tested route until such a route exists.

The downstream `TransportLeanin.Unix` carrier adds its own Linux-only checks over a temporary
socket path in `sc-http-lean`'s existing contract idiom (issue #264): fixed-length and chunked
request/response, fixed-authority `Host`/origin handling before connect and write, same-authority
redirect follow versus cross-authority refusal, retry and credential-stripping behavior preserved
from the TCP carrier, owner-lane connect, connection close/cancellation, and bounded cleanup.

This note itself adds no LeanIn contract, scenario, or test file. The contract obligations above
belong to the changes that implement the Unix carrier or any later LeanIn connection change.

## Downstream owners and follow-ups

- **`scidonia/sc-http-lean` issue #264 — `TransportLeanin.Unix`.** Owns the byte carrier over
  `Runtime.PinnedConn` from `Unix.connectPinned`, the pinned `FixedAuthority`, the
  `sessionTransport` entry with `send` and `sendBounded?` in the first slice, and Linux-only
  temporary-socket-path checks. The first slice excludes `openStream?`, `openStreamPolicy?`,
  `sendSource?`, pooling, and `Client`/`Standalone` facades.
- **`scidonia/leanin` issue #338 A2 — listener-generic long-lived pinned serve route.** Owns the
  shared accept-loop shape over `unix.Listener` that the downstream `http-server-leanin` Unix
  server entry consumes, so a Unix server does not write a second accept loop. The route itself
  is a separate design and implementation change with its own contracts.
- **Reopen condition for option (b).** If a later LeanIn consumer needs more than the byte seam
  (a Unix `connectedStream` with `recvUntil?`/`finish`, a LeanIn `Transport` dictionary, or
  `ClientSession`/`StreamHandle` exchange), reopen the generic `PinnedClient` core factorization.
  Reopening must preserve every existing `Tcp.PinnedClient` contract check above unchanged and
  add the Unix connect/recv/send/close contract described in the previous section.

## Scope limits

- No `openStream`/pooling/`Client`/`Standalone` facades in the first carrier slice; the initial
  downstream surface is the byte carrier and `sessionTransport` with `send` and `sendBounded?`.
- No runtime API, type, signature, or source change in LeanIn is made or promised by this note.
- The note advertises no new LeanIn runtime route as implemented; the Unix client abstraction is
  the existing `Runtime.PinnedConn` from `Unix.connectPinned`.
- No slot-retention guarantee, no lossless-cancelable receive, and no promise of a publicly
  drivable `.error .closed` outcome on the `Runtime.PinnedConn` controlled receive are made.
- Any future carrier or LeanIn change must keep existing `Tcp.PinnedClient` contract checks
  unchanged and add the Unix connect/recv/send/close contract over a temporary socket path.

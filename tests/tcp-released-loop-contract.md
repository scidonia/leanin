# Released carrier loop — typed write, read and close

A typed TCP client records the carrier loop its connection was established on, and its operations submit there.
A `Runtime.withCarrierLoop` loop has the lifetime of its continuation: when the continuation returns, the loop is
released and a connection established inside it outlives its owner. An operation on such a client, or on a
`Runtime.Conn` claimed from it, then has no live loop to submit on. The typed carrier reports that state on its
caller's `LeanIn.Net.Error` channel as `.closed`, while the raw runtime operation keeps the refusal it has always
reported.

The checks below drive the public runtime and TCP APIs from a standalone LeanIn application and read the results
of that application's own public calls. Nothing below asserts a loop-registry entry, a client field, a transport
structure, or an elapsed time.

```sh
nix develop -c bash tests/tcp-released-loop-contract.sh C2
nix develop -c bash tests/tcp-released-loop-contract.sh C3
```

`tests/tcp-released-loop-contract.sh` builds `tcpClient` for its native link response, compiles
`tests/tcp-released-loop-contract.lean` to C, links it against that response with the executable entry point
removed, starts local loopback peers, and runs the caller. The peers, generated C, link response and executable
live in the fixture's temporary directory and are removed on exit. `lake env lean --run` cannot resolve the
socket shim's native entry points, which is why the caller is compiled and linked. No external network, service,
model or live clock is reached, and no check asserts an elapsed time; the bounds below only bound an invocation
or a setup wait.

A failure before the scenario's own assertion — the library, caller or link did not build, a peer did not report
its port, the reset barrier did not complete, the record is absent, repeated or malformed, or a control field or
the raw-outcome detector's own controls do not hold — is a setup error with exit 2. A scenario's own assertion
that does not hold exits 1. A bound expiry is a setup failure, never a result.

## C2 — a live loop reports the socket write failure, a released loop reports the closed cause

**Actor.** A standalone LeanIn application caller using the public runtime and TCP surface:
`Runtime.withCarrierLoop` and `Runtime.runOn` for the loop's lifetime, `Tcp.connectAddr`, `Tcp.claim`,
`Tcp.transport.sendAll`, `Tcp.transport.recv`, and `Runtime.Io.sendAll` on the `Runtime.Conn` that `Tcp.claim`
returned.

**Boundary.** One invocation of `nix develop -c bash tests/tcp-released-loop-contract.sh C2`, which runs the
caller against one resetting peer and one holding peer, and reads the one `C2|` record it printed. The caller
enters through `Runtime.withCarrierLoop`/`Runtime.runOn` and never inspects a loop registry, a client field or a
transport structure.

**Given.** Two local loopback peers. The holding peer accepts one connection and keeps it open and silent. The
reset peer accepts one connection and waits for application data. The fixture starts both and waits for their
port reports.

**When.** The caller connects a first typed client to the reset peer and a second typed client to the holding
peer inside one owning `Runtime.withCarrierLoop` loop, and claims the second through public `Tcp.claim` into a
`Runtime.Conn`. It sends a small trigger on the first client through public typed `Tcp.transport.sendAll`. The
reset peer waits for that application data, sets `SO_LINGER(0)`, closes, and writes a done marker only after
`close()` returns. The fixture waits for the marker and only then forwards `go` to the caller on standard input.
Having read that barrier, the caller submits a 16 MiB public typed `Tcp.transport.sendAll` on the first client
while its owning loop is still live, then lets the loop's continuation return. From a fresh runtime action it
calls public typed `Tcp.transport.sendAll` and then public typed `Tcp.transport.recv` on the same first client,
and public `Runtime.Io.sendAll` with a nonempty chunk on the claimed `Runtime.Conn`.

**Then.** The caller emits one `C2|` record with the fields `liveWrite`, `liveDetail`, `releasedWrite`,
`releasedRead`, `rawKind`, `rawMessage` and `rawIo`, in that order, each taken from the operation it names. The
fixture rejects a missing, repeated, empty, extra or reordered field, binds each value to its own field, and
requires:

- `liveWrite=io` and a `liveDetail` beginning `a socket write failed`: the typed write on the still-live-loop
  socket reports the carrier's socket-write failure, not the release refusal.
- `releasedRead=closed`: the typed read on the first client, whose owning loop was released, reports the closed
  cause.
- `rawKind=userError`, `rawMessage=Io: the libuv loop has been stopped` and `rawIo=accept`: `Runtime.Io.sendAll`
  on the claimed `Runtime.Conn`, called without a refusal override, keeps its prior `IO.Error` constructor and
  its exact prior message. The standalone caller computes `rawIo` from that same captured raw outcome by
  requiring exactly the `userError` constructor and the full text; the fixture compares the constructor word and
  the full text for equality — not a prefix, substring or absence check — and requires the emitted verdict to
  agree with the fixture's own detector on the same result.
- The fixture's raw-outcome detector is itself controlled in the same invocation: it accepts the exact pair it is
  built from and rejects near misses (another constructor with the same text, another loop identity, a suffix, a
  truncation, a case change, and a success outcome). A detector control that does not hold is a setup error, not
  the assertion.
- `releasedWrite=closed`: the typed write on the same first client, whose owning loop was released, reports the
  closed cause. This is the assertion whose failure is this scenario's result.

**Why.** The peer's wait for application data and its marker written only after the abortive close returns are
the explicit barrier: the fixture forwards `go` only after the reset was issued, so the 16 MiB write is
submitted on a live loop against a socket the peer has already reset. That separates a real carrier socket-write
failure from the release refusal. After the loop is released, the same handle and the claimed runtime connection
are the two callers that must be distinguished: the typed carrier reports a handle whose loop is gone as closed,
while the raw runtime caller keeps the refusal it has always reported. Reading `.closed` from the released write,
rather than accepting any failure, tells a later reader that the typed carrier was scoped to its own route
instead of re-classifying every carrier failure.

## C3 — a racing close on a released loop reports each caller's own contract

**Actor.** A standalone LeanIn application caller using the public runtime and TCP surface:
`Runtime.withCarrierLoop` and `Runtime.runOn` to connect the clients inside one owning loop, `Tcp.connectAddr`
for the connections, ordinary `Tcp.close`, and typed `Tcp.transport.close`.

**Boundary.** One independent invocation of `nix develop -c bash tests/tcp-released-loop-contract.sh C3`, which
runs the caller against one holding peer that accepts two connections and reads the one `C3|` record it printed.

**Given.** One local loopback holding peer, started by the fixture: it accepts two unclaimed clients on the
same owner loop and keeps both open and silent. Neither client is read from or written to, and no outside
network, live clock, sleep or elapsed-time assertion is reached.

**When.** The caller connects two typed clients to the holding peer inside one `Runtime.withCarrierLoop` loop,
using `Runtime.runOn`. The loop is released when that continuation returns. The caller then reuses the same
one-carrier executor `e` for one trial on each fresh client. In one post-release `Runtime.run e` action per
trial, it enqueues only the intended follower with `Runtime.spawn e Runtime.Priority.normal`, then invokes the
intended leader's close directly in that action without spawning it.

- Trial 1, on the first client: typed follower, ordinary `Tcp.close` direct leader.
- Trial 2, on the second client: ordinary follower, typed `Tcp.transport.close` direct leader.

The direct close claims leadership inline, signals the client's existing reader, and then parks awaiting a
reader that never performs a read; the queued follower runs before its shared-inject wake and joins the attempt
the direct call leads.

**Then.** The caller emits one `C3|` record with the fields `ordinaryConnect`, `ordinaryLeaderKind`,
`ordinaryLeaderMessage`, `typedFollower`, `ordinaryFirstJoins`, `ordinaryFirstAttempts`, `typedConnect`,
`typedLeader`, `ordinaryFollowerKind`, `ordinaryFollowerMessage`, `typedFirstJoins` and `typedFirstAttempts`, in
that order, each bound to the public call result it names. The fixture rejects a missing, repeated, empty, extra
or reordered field and binds each value to its own field. It treats as same-run controls:

- `ordinaryConnect=ok` and `typedConnect=ok`: each client came from the public connect inside its owning loop.
- `ordinaryLeaderKind=userError` and
  `ordinaryLeaderMessage=Io: the libuv loop has been stopped`: the ordinary close invoked directly on the
  released-loop client reports the legacy constructor and its exact text, as it always has.
- `ordinaryFollowerKind=userError` and
  `ordinaryFollowerMessage=Io: the libuv loop has been stopped`: the ordinary follower in the typed-first trial
  reports the same legacy constructor and exact text. On the base tree this is a compatibility observation; it
  does not exercise the leader-shaped refusal a typed follower can inherit, and it is not evidence about that
  intermediate bug.
- `ordinaryFirstJoins=1`, `ordinaryFirstAttempts=1`, `typedFirstJoins=1` and `typedFirstAttempts=1`: each
  client's one direct leader and one queued follower share exactly one close attempt, and the follower joined
  it. A control or join count that does not hold is a setup failure, not the scenario's assertion.

The assertion is the fixed-side pair `typedLeader=closed` and `typedFollower=closed`: the typed close invoked
directly on the released-loop client reports the closed cause, and the typed follower in the ordinary-first
trial, which inherits an attempt led by the ordinary close, must also report the closed cause rather than
`.io` carrying the ordinary close's legacy refusal. Either field failing is this scenario's result. On the
exact base tree both typed outcomes are expected to be red, as `typedLeader=io` and `typedFollower=io`, while
the ordinary outcomes, connects and join counts above are expected to hold there.

**Why.** Both trials drive the same close path from opposite sides. The direct close leads because it runs
inline in the `Runtime.run e` action while the follower is only enqueued there; the parked leader then lets the
locally queued follower run before the reader's shared-inject wake, so the follower joins the leader's attempt
instead of starting its own. A close attempt on a client whose owning loop was released records the runtime's
canonical loop-gone refusal, and each caller maps that outcome to its own contract: an ordinary close reports
the legacy `stoppedLoopError` text, while a typed close reports `.closed`. The ordinary-first typed follower is
the case that separates the two. An attempt that records the ordinary leader's caller-specific refusal instead
of the canonical one cannot be recognised as loop-gone by the typed follower, which then reports `.io`; mapping
the canonical outcome per caller keeps that follower consistent with the typed leader and with the typed write
and read on the same kind of handle.

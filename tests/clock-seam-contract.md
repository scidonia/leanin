# Clock seam — behaviour check

The public client-connect and serve-accept entries accept one caller-supplied `Runtime.Clock`, and the
runtime-managed deadlines those entries arm follow it: a host connect's total budget, the returned client's
stored clock for a receive's idle deadline on each of the public client-connect routes (the typed address
entry, the untyped entry, and the direct-root host entry), an accept loop's poll interval in both the deadline
and the no-deadline entries, and the deadline variant's grace timer. The production entries keep `Clock.live`. A
caller holding a `Runtime.HarnessClock` on its own carrier loop can therefore decide when those deadlines expire
by advancing the harness, and the public harness arm on that same loop still succeeds afterwards because no live
timer was left on the wheel.

The check drives the public runtime and transport APIs from a standalone LeanIn application and reads the record
that application printed. Nothing below asserts an internal call, a timer queue, or an elapsed duration.

```sh
nix develop -c bash tests/clock-seam-contract.sh CS1
```

The fixture is `tests/clock-seam-contract.sh`; it embeds the caller as a temporary Lean source, compiles it with
`lake env lean --stdin -c`, links it with the `tcpClient` link response (the executable's root object removed)
and the socket shim, and runs it. The compiled caller is the actor, and the invocation is the boundary. Building
is setup, not an observation.

A failure before CS1's own clause records — the library or caller did not build, the caller did not run, the
watchdog expired, or a detector control does not hold — is a setup error with exit 2. A clause relation that
does not hold is CS1's own `Then`: the caller still runs all six deterministic clauses and the live control,
prints each clause's record, then prints one `CS1fail|clause=<name>|…` record per failing relation and exits 1.
Before the fixture reports those records it checks that every observation is present exactly once and
well-formed, using the same shape checks as a passing run; a missing, repeated or malformed observation is a
setup error with exit 2, never a red. A `timeout` expiry is never a red.

The caller runs seven clauses in one invocation, on the same carrier loop and the same fresh `HarnessClock`
created at its start, except the live control, which is the production route:

1. deterministic serve-accept with the grace deadline;
2. deterministic host connect, including the post-connect harness arm;
3. the no-deadline accept loop's poll;
4. the typed-address returned client's stored-clock receive deadline;
5. the untyped returned client's stored-clock receive deadline;
6. the direct-root returned client's stored-clock receive deadline;
7. the same-run live-clock control.

The caller prints each clause's record when that clause's run returns, collects the failing relations, runs the
live control in the same invocation, and only then reports the failures. A deterministic mismatch or an escaped
exception from one clause therefore does not hide the later clauses from the record.

## CS1 — one supplied clock drives connect and serve-accept, and the live default still works

**Actor.** A standalone LeanIn application caller, compiled from the fixture's embedded source and invoked as
`nix develop -c bash tests/clock-seam-contract.sh CS1`.

**Boundary.** One process invocation through the public entries
`Runtime.serveUntilStoppedWithDeadlineWithClock`, `LeanIn.Net.Tcp.connectHostWithClock`,
`Runtime.serveUntilStoppedWithClock`, `LeanIn.Net.Tcp.connectAddrWithClock`,
`LeanIn.Net.Tcp.connectWithClock`, `LeanIn.Net.Tcp.connectHostRootWithClock`, `LeanIn.Net.Tcp.recv`,
`Runtime.serveUntilStopped`, and `LeanIn.Net.Tcp.connectHost`; the public root-task entry
`LeanIn.Task.Async.spawnRoot` and its public result handoff; public loopback `Listener` operations;
`Runtime.HarnessClock`'s `clock`, `advance`, `pending` and `now`; and `Sched.Executor.stop`. The caller uses no
private helper and reads no timer queue or executor queue.

**Given.** A fresh single-worker `Sched.Executor`, an empty `Runtime.Hooks`, a fresh `Runtime.HarnessClock`, and
one `Runtime.withCarrierLoop` loop that lives across all six deterministic clauses. A loopback `Listener` is
bound on that loop, and one stock `Std.Async.TCP` client connection is established to it before serving starts,
so the connection is already queued in the listener's backlog when the accept loop first polls. A carrier loop
owns one listening handle, so the listener bound here is the one clauses three to six reuse; each of them starts
from an empty accept table, so its recorded instants come from its own act. The deterministic driver is the
caller's own carrier loop: each clause's idle step advances the harness only through deadlines that clause
armed, drives the loop so a fired deadline reaches the executor, and returns without advancing when the clause
has produced work or cannot progress. No second thread advances the harness.

**When.** In order, on that one loop and clock:

1. The caller serves the listener with `Runtime.serveUntilStoppedWithDeadlineWithClock` on the harness clock with
   a 10 ms poll interval and a 20 ms grace. The fixture body records its start instant from `HarnessClock.now`,
   arms a 600 s harness sleep, and parks; it does not stop the executor. The driver, on the empty round after
   that step, issues the public `Sched.Executor.stop` — the step has already recorded the start and armed the
   sleep, so the stop is ordered after both observations — then advances the poll that lets the loop observe the
   stop and arm its grace deadline, then advances to that grace. The grace cancels the parked body.
2. The caller runs `LeanIn.Net.Tcp.connectHostWithClock` on that same loop and harness clock with a 30 ms total
   budget and a custom `Resolver` whose `resolve` marks that it started and then returns a computation that
   never completes. The driver advances the harness by the budget, so the host budget expires during resolution.
   The caller then arms and retires `HarnessClock.clock` on the same loop and records whether the arm returned.
3. The caller serves the same listener with `Runtime.serveUntilStoppedWithClock` on the harness clock with a
   10 ms poll interval. The first attempt finds an empty listener and arms its poll sleep on that clock; only
   after that sleep is armed does the driver make a stock `Std.Async.TCP` connection and pump the loop so the
   accept lands. The body records its start from `HarnessClock.now` and completes. The driver advances one poll
   interval, which is the attempt that accepts, then issues the public stop and advances the next poll, so the
   loop drains the completed body and returns.
4. The caller reads the returned client's stored clock: it connects to the same listener with
   `LeanIn.Net.Tcp.connectAddrWithClock` on the harness clock and calls the non-cancelable
   `LeanIn.Net.Tcp.recv c 65536 (some 10 ms)` while the peer sends nothing. The harness instant immediately
   before that call and the supplied idle give the due; the driver advances to that due, and the client is
   closed after the read returns.
5. The caller does the same for the untyped route: it connects to the same listener with
   `LeanIn.Net.Tcp.connectWithClock` on the harness clock and calls the non-cancelable
   `LeanIn.Net.Tcp.recv c 65536 (some 10 ms)` while the peer sends nothing. The harness instant recorded
   immediately before that call and the supplied idle give the due; the driver advances to that due, and the
   client is closed after the read returns.
6. The caller enters the direct-root route: it passes `LeanIn.Net.Tcp.connectHostRootWithClock` to the public
   `LeanIn.Task.Async.spawnRoot` with a local `Resolver` whose `resolve` returns the address of the listener
   bound at the top of the loop, and captures the successful root result's client in the public result handoff
   (a promise gate resolved once the client is stored) before awaiting the root handle. With no peer data it
   calls that client's non-cancelable `LeanIn.Net.Tcp.recv c 65536 (some 10 ms)`; the harness instant recorded
   immediately before that call and the supplied idle give the due, the driver advances to that due, and the
   client is closed after the read returns.
7. Outside that loop, the caller binds a fresh loopback `Listener`, serves it with the production
   `Runtime.serveUntilStopped`, connects with the production `LeanIn.Net.Tcp.connectHost` (no clock argument),
   sends `ping`, reads the handler's `pong`, and calls the public `Sched.Executor.stop` on that server.

No scenario action or assertion reads `IO.monoNanosNow` or any elapsed duration.

**Then.** The caller's records are parsed by name, and each relation is asserted on its own fields:

- `CS1serve`: `bodyStarted=yes`, `afterSleep=no` (the body's post-sleep continuation never ran),
  `serveReturned=yes`, `graceDueNs = bodyStartInstantNs + pollIntervalNs + graceNs`, and
  `serveReturnInstantNs = graceDueNs`. The grace due is the instant the accept loop arms when it next observes
  the stop: the body starts at the poll instant that accepted the connection, the loop arms its next poll at
  that instant plus one interval, and the grace at that poll instant plus the grace.
- `CS1connect`: `resolverStarted=yes`, `connectOutcome=deadline`, `connectBudgetNs=30000000`,
  `connectDueNs = connectBaseNs + connectBudgetNs`, `connectInstantNs = connectDueNs`, and
  `armAfterCall=ok`. The connect base is the harness instant at which the total budget was armed; the host
  budget's own deadline must be the one the harness reached, and the recorder's typed outcome must be
  `.deadline` rather than a live-timer effect. The public arm after the connect proves the loop's wheel is
  still free for the harness route.
- `CS1serveNoDeadline`: `serveNoDeadlineReturned=yes`, `noDeadlineBodyStarted=yes`,
  `noDeadlinePollNs > 0`, and `noDeadlineBodyStartInstantNs = serveNoDeadlineBeginNs + noDeadlinePollNs`. The
  begin is the harness instant at which the no-deadline loop started, and its first attempt found no
  connection, so the body that accepted the driver's connection must start exactly one poll interval later on
  the supplied clock.
- `CS1clientRecv`: `clientRecvOutcome=deadline`, `clientRecvIdleNs > 0`,
  `clientRecvDueNs = clientRecvBaseNs + clientRecvIdleNs`, and
  `clientRecvInstantNs = clientRecvDueNs`. The base is the harness instant recorded immediately before the
  read, and the deadline is the `IO.Error` the receive reports when its idle deadline expires. The relation
  binds the typed-address returned client's stored clock: a client constructed with a live clock cannot put
  this deadline on the harness-driven loop and cannot report it at the harness instant.
- `CS1clientRecvUntyped`: `clientRecvUntypedOutcome=deadline`, `clientRecvUntypedIdleNs > 0`,
  `clientRecvUntypedDueNs = clientRecvUntypedBaseNs + clientRecvUntypedIdleNs`, and
  `clientRecvUntypedInstantNs = clientRecvUntypedDueNs`. The base is the harness instant recorded immediately
  before the read. The relation binds the untyped returned client's stored clock on the `IO.Error` channel: a
  `connectWithClock` result that dropped the supplied clock leaves this deadline on wall time and cannot report
  it at the harness instant.
- `CS1rootClientRecv`: `rootOutcome=ok`, `rootRecvOutcome=deadline`, `rootRecvIdleNs > 0`,
  `rootRecvDueNs = rootRecvBaseNs + rootRecvIdleNs`, and `rootRecvInstantNs = rootRecvDueNs`. The root
  outcome is the direct root's own result, delivered through the public result handoff; the base is the
  harness instant recorded immediately before the read on the client that handoff stored. The relation binds
  the direct-root returned client's stored clock, so a `connectHostRootWithClock` that dropped the supplied
  clock leaves this deadline on wall time, and a root that did not hand its client over cannot produce the
  relation at all.
- `CS1live`: `liveExchange=ok` and `liveServed=1` — the production default route resolves, connects, exchanges
  one request and one reply, and the server returns after the stop.

An instant a clause could not observe — because its clause's precondition was absent, such as a body that never
started — is recorded as `none`, and the relation that needs the number then does not hold. The shape checks the
fixture runs before reporting a failure accept that `none` spelling but reject a missing, repeated, reordered,
empty or out-of-domain field.

The fixture's detectors are exercised in the same invocation. For each record the fixture accepts a synthetic
well-formed instance and rejects near misses that keep the tokens but break a named relation: a body that
started but slept through the grace, a serve loop that did not return, a grace due that is not start plus
interval plus grace, a serve return instant that is off by one nanosecond, a connect outcome other than
`deadline`, a connect instant off the budget, a refused harness arm, a resolver that never started, a failed
live exchange, a live server that served zero connections, a typed, untyped or direct-root receive that reported
data, a plain error or a connect failure, one of those receives' due off its own base plus its own idle, a zero
idle, an unobserved base, a one-nanosecond offset, a direct-root result that was not a success, an out-of-domain
root outcome, a no-deadline loop that did not return, a body that started off the poll interval, an unobserved
body start, a missing, repeated, reordered or empty field, and a non-numeric instant. The shape checks have
their own controls: they accept the record shape with absent instants and reject that shape with a missing,
reordered, empty or out-of-domain field. A detector control that does not hold is a fixture defect, not this
`Then`.

**Why.** A live-clock host deadline sleeps on wall time, so a harness advance cannot reach it and the recorded
harness instant stays behind the budget. A live-clock accept loop polls on wall time, so a harness-driven poll
or grace never governs its accept or its return. A client whose stored clock is the live one — whichever of the
typed address, untyped, or direct-root connect produced it — leaves its receive's idle deadline on wall time, so
the harness instant recorded before the read never equals the due, and a loop a harness clock has armed refuses
the live arm outright. The six deterministic clauses therefore fail against an implementation whose
clock-taking entries drop the supplied clock, while the same-run live control shows the production default
still exchanges. The carrier loop and the `HarnessClock` are what make the observations deterministic: one
thread advances the deadlines its clause armed, the driver's stop precedes the next poll, and the grace is the
last instant the driver advances to, so the return instant is exactly the harness grace due rather than a
wall-clock relation. The watchdog only bounds a wait that never returns; it establishes no timing.

The harness itself is the runtime's; the two resolvers are the only fakes. The budget clause's resolver records
its own start and never resolves, so the host budget is the only completion source; the direct-root clause's
resolver returns the already-bound loopback listener address, so that root's success is local and needs no
lookup. All sockets are in-process loopback connections; no
scenario reaches an external network service, a language model, or the live clock inside a deterministic
assertion.

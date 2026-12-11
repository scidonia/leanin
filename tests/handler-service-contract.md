# Handler service contract

The public executable is `handlerService`, built from `LeanIn/Exe/HandlerService.lean`. It drives the service
shell — `LeanIn.Async.Service`, over `LeanIn.Task.Sync.Channel` and `WaitGroup` — with local fixtures only: a
`HarnessClock` (no live clock), scripted `Task.Task` handles resolved by the driver, and no network. Each
scenario builds its own executor, clock and service, so no scenario depends on another's state.

Command: `nix develop -c lake build handlerService`, then
`nix develop -c bash tests/handler-service-contract.sh HS1` (also `HS2`–`HS7`, or no argument for all).
The fixture runs the executable under a 30 s watchdog; a hang is reported as a failed bound, not waited out.
A bounded wait in a scenario is a round count of harness-clock zero-delay yields (64 turns), never a wall-clock
reading.

## HS1 — a handler awaits a timer, returns its answer, and the service publishes it

**Actor.** The `handlerService` executable's driver, having accepted one request into a service whose handler is
a compiled `async def` machine.

**Boundary.** `nix develop -c bash tests/handler-service-contract.sh HS1`, asserting on the one `HS1|` record.

**Given.** A service of dispatch capacity 4, a handler that sleeps 5 on the harness clock and returns
`payload ++ "!"`, and a publication that records its result.

**When.** The driver accepts `req`, then drains the service.

**Then.** `published = [req!]` (the handler's answer, not the request); `at = 5000000` (the handler's timer was the
only clock advance and the answer came after it); `outstanding = 0` (handler and publication both settled);
`faults = 0`.

**Why.** A handler's timer is a suspension on the runtime's clock, and its answer reaches publication through
the shell's completion path rather than an `IO` block.

## HS2 — a held handler keeps drain pending, and the publication is counted too

**Actor.** The same driver, with a handler parked on a scripted handle and a publication parked on a second
scripted handle.

**Boundary.** `... HS2`, asserting on the one `HS2|` record.

**Given.** A handler that awaits `gate` and returns `payload ++ "!"`; a publication that records
`publishStarted`, awaits `pubGate`, then records its result; a drain computation spawned before either gate is
resolved.

**When.** After one harness turn the driver observes the entry outstanding and the drain unresolved, opens
`gate`, observes the publication started and the drain still unresolved, opens `pubGate`, then waits for the
drain.

**Then.** `pendingHeld = 1` and `drainEarly = false` (the handler is held and drain has not returned);
`publishStarted = true` and `pendingPublishing = 1` (the handler finished, and its publication is the remaining
outstanding unit); `drainWhilePublishing = false` (drain still has not returned); `drained = true` and
`published = [hold!]` (opening the publication gate lets both complete); `outstanding = 0`; `faults = 0`.
`drainWhilePublishing = false` has its affirmative control in `drained = true`: the same handle detector sees
the drain complete after the gate opens.

**Why.** Drain must wait for accepted handlers **and** their response publications. A shell that done-counted at
handler completion would return while the answer was still unpublished, which this scenario would show as
`drainWhilePublishing = true`.

## HS3 — a cancelled handler is retired, settled, and publishes nothing

**Actor.** The same driver, with two services sharing one publication log: one request is cancelled, and a
non-cancelled control request releases on its stop handle.

**Boundary.** `... HS3`, asserting on the one `HS3|` record.

**Given.** A handler that awaits its entry's stop handle and returns `payload ++ "!"`; a wrapper that resolves a
per-arm terminal handle on either completion channel; the cancelled arm's entry, and a second service's entry
that is released without being cancelled.

**When.** The driver accepts `cancel`, lets one harness turn pass, calls `Entry.cancel`, waits for the handler's
terminal within 64 turns, and drains. It then accepts `control`, resolves the control entry's stop handle without
cancelling, waits for its terminal, and drains.

**Then.** `canceled = true` (the entry was in the running phase); `retired = true` (the handler reached a
terminal within the bound); `publishedCanceled = []` (a cancelled entry publishes nothing); `pendingCanceled = 0`
(its unit is settled, so drain does not wait for it); `retiredControl = true` and
`publishedControl = [control!]` (the same handler and the same publication detector do publish when the entry is
not cancelled — the affirmative control for the absence); `pendingControl = 0`; `at = 0` (no clock advance: the
cancellation path has no timer); `faults = 0` (a cancellation is not a fault).

**Why.** Cancellation must retire the accepted work within a bound and must not strand its outstanding count;
it must also not fabricate fault reports or late answers.

## HS4 — a handler awaits a request/reply operation and uses the response

**Actor.** The same driver, with a handler that awaits a request/reply-shaped handle carried in the accepted
request.

**Boundary.** `... HS4`, asserting on the one `HS4|` record.

**Given.** An accepted request `{payload = "req-", reply = h}`; a handler that awaits `h` through
`LeanIn.Async.awaitOp` and returns `payload ++ answer`.

**When.** The driver accepts the request, lets one harness turn pass, resolves `h` with `pong`, and drains.

**Then.** `published = [req-pong]` (the handler used the response it awaited after the accept); `outstanding = 0`;
`faults = 0`.

**Why.** The consumer's client operations are pending computations, not blockers; a handler must await one
across a suspension and use its result.

## HS5 — a failing handler reports on the fault channel and publishes nothing

**Actor.** The same driver, with one service whose handler fails for the payload `fail` and succeeds for `ok`.

**Boundary.** `... HS5`, asserting on the one `HS5|` record.

**Given.** A handler that throws `IO.userError` for `fail` and returns `payload ++ "!"` otherwise; a fault
channel that records the fault's constructor.

**When.** The driver accepts `fail` and then `ok`, and drains.

**Then.** `published = [ok!]` (the succeeding request published; the failing one produced no answer);
`faults = [handler]` (the failure arrived on the fault channel, classified as a handler failure); `outstanding =
0` (the failing entry was settled, so drain returned).

**Why.** A failing handler must not strand its pending entry, and its failure must be distinguishable from a
publication failure. `published = [ok!]` is the affirmative control for the absent failing answer: the same log
detector records a value when one is published.

## HS6 — the `IO` bridge handler publishes through the same path

**Actor.** The same driver, with a handler built by `Service.Handler.io`.

**Boundary.** `... HS6`, asserting on the one `HS6|` record.

**Given.** An `IO` handler returning `payload ++ "!"`.

**When.** The driver accepts `io` and drains.

**Then.** `published = [io!]`; `faults = 0`; `outstanding = 0`.

**Why.** Existing `IO` handlers keep a supported constructor. Its semantics are stated in
`LeanIn/Async/Service.lean`: the action runs synchronously on whichever carrier
fires the entry's first step. The dispatcher initially queues it in its local
LIFO slot; when that slot's LIFO allowance expires, the executor flushes it to
the shared inject, where another carrier may take it. A later spawn may instead
displace it into the ring for a thief to steal. It blocks whichever carrier
takes it; if that is the dispatcher, admission waits for it to return.
Cancellation does not interrupt the action; a successful `Entry.cancel` settles
the unit immediately, so drain may return while it continues. The compiled server's
own scenario (`SC27`) runs the raw `defuncEcho async` witness in `tests/executor-contract.md`; this
scenario checks the bridge, not a server protocol.

## HS7 — a full dispatch queue is a typed refusal and its unit is rolled back

**Actor.** The same driver, with a service of dispatch capacity 2 and an immediate `IO` handler.

**Boundary.** `... HS7`, asserting on the one `HS7|` record.

**Given.** The service, its publication log, and three requests `a`, `b`, `c`.

**When.** The driver issues all three accepts in one step, before the dispatcher has had a turn.

**Then.** `accepted = 2`, `full = 1` (the third handoff is refused with `full`, distinctly from `closed`);
`pendingBefore = 2` (the refused unit was rolled back, so only the two handed-off requests are outstanding);
`published = 2` with `hasA = true`, `hasB = true`, `hasC = false` (the refused request produced no handler and no
answer); `outstanding = 0`; `faults = 0`.

**Why.** Capacity is the caller's backpressure. A refusal must be visible and must not leave a counted request
that no handler will ever run.

## Limits

- The handler and publication are the shell's own fixtures; no socket and no NATS client is involved. The
  request/reply operation is a scripted handle, not a transport round trip.
- The carry of the accepted payload is checked by the published value (`req-pong`, `hold!`). The proof itself
  is a compile-time property: `LeanIn/Test/ServiceNarrowing.lean` holds the affirmative projections and the
  refused constructions of `Accepted` and `Entry` with `#check_failure`, and `lake build handlerService` builds
  it, so a constructor that became public fails the build.
- Bounds are scheduling-round counts and harness instants, not latency measurements. HS7 observes the full
  refusal by issuing the accepts in one step, so it does not depend on dispatcher scheduling.
- Cancellation is cooperative for the handler: the shell settles the entry and resolves the stop handle; a
  handler that never awaits or polls its stop handle keeps running uncounted, as the module documents.

# The public parked-lane attach contract

`LeanIn.Runtime.ParkedLane` is a long-lived parked-lane attach primitive. Its owner creates a bounded per-lane
mailbox home with `Home.new`, attaches a supplied step to the calling runtime lane with `attach`, and the loop
parks on the home across many wake cycles: each offered item runs the step on the captured owner lane, its
result returns through that item's `Ticket.await`, and the loop re-arms on the same lane. The lane exits with a
typed `Exit` — `.done value`, `.closed`, `.cancelled reason` or `.failed cause` — observed by `Lane.awaitExit`.
`Home.tryOffer` refuses without parking with `.full` or `.closed`; `Home.offer` parks while the home is full and
returns `.offered ticket` or `.closed`; `Home.close` stops acceptance and drains accepted items to `.closed`;
`Home.cancel reason` refuses admission, resolves the stop handle passed to the step, settles unprocessed tickets
as a typed `userError` carrying the supplied reason, and exits `.cancelled reason`. Every accepted item has one
first-wins completion path whose settled value is stable across repeated awaits.

This page pins two public-boundary scenarios over the `controls --parked-lane <scenario>` record mode: PK1 —
repeated park, execute, return, re-arm and typed exit on one lane — and PK3 — close drain, cancellation typed
exit, and exactly-once ticket settlement.

## Interface boundary

Every scenario drives the public `LeanIn.Runtime.ParkedLane` surface through the public `controls` executable's
`--parked-lane <scenario>` mode: `Home.new`, `Home.offer`, `Home.tryOffer`, `Home.close`, `Home.cancel`,
`Ticket.await`, `attach`, `Lane.awaitExit`, the stop handle (`Task.Task Unit`) passed to the attached step, and
the public `Exit`/`Step`/`OfferResult` constructors. No scenario reads queue state, route internals, a waiter
list, the stop registration table, or any private field; the control adds no test-only seam. The step and the
off-lane offerer/canceller actors record their own thread ids and per-item inputs and outputs, and the shell
asserts those raw operands against the owner thread id and the input→output rule.

## Running

From the repository root, through the pinned dev shell, after building the `controls` executable once:

```bash
nix develop -c lake build controls
nix develop -c bash tests/parked-lane-contract.sh PK1
nix develop -c bash tests/parked-lane-contract.sh PK3
```

The selector names the scenario; no argument or an unknown selector is a setup error. The driver runs
`lake exe controls --parked-lane <scenario>` and reads its single `record:parkedlane|case=<scenario>|` record
from stdout. The control reports observations: once it has produced its scenario record it exits successfully,
and every claim about those observations is asserted here, at its own named assertion. An outcome that does not
hold therefore fails the selected scenario's `Then` (exit `1`); only a missing or malformed record, a
non-running executable, a failed build or run, or a watchdog expiry is a setup condition (exit `2`).

## Output grammar

The control writes three kinds of line, and only the first is a record:

- **Record.** Exactly `record:parkedlane|case=<scenario>|<key>=<value>|...`: one line, fields joined by `|`
  with no trailing `|`, each value free of `|` and of a newline (the control replaces `|` and newline in
  diagnostic text), and each `<key>` present exactly once. It is printed last, after every observation it names
  has been taken, and it is the only line the driver selects: `grep "^record:parkedlane|case=<scenario>|"`,
  then the defensive `|stage=` and `|setupError=` filters. Zero records, or more than one, is a setup condition
  (`2`), never a `Then` that failed or held.
- **Stage marker.** Exactly `parkedlane|case=<scenario>|stage=<name>`, with `<name>` matching
  `[A-Za-z][A-Za-z0-9-]*`, flushed when the control reaches the named stage. It is progress, not an assertion,
  and it is never selected as a record. PK1 flushes `start`, `attach`, `offer1`, `parked-offer`, `fence`,
  `await` and `record`. PK3 flushes `phase1-start`, `phase1-offer`, `phase1-close`, `phase2-start`,
  `phase2-offer`, `phase2-cancel` and `record`.
- **Setup failure marker.** Exactly `parkedlane|case=<scenario>|setupError=<text>` when the control could not
  complete the scenario. It is not a record — no `Then` was observed — so the driver reports setup (`2`) and
  prints the marker, never a red or a pass.

Every invocation also prints the baseline header `controls for the bridge axioms`; a run that omits it did not
reach the control mode and is a setup error. A marker line that ever carried the record prefix is still
rejected: the marker fields are filtered from the selected lines as defence in depth.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields: a raw operand did not bind to its owner thread id, input→output rule, ticket value, typed error, exit text or count, or one of the named fields did not equal its expected value |
| 2 | a setup condition before the assertion: the target did not build or run, the baseline header or record is missing, repeated or malformed, a field is absent or repeated, the selector is unknown, or the external watchdog expired |

Exit `2` is never a check result: the run did not reach the assertion.

## Shared base observation (Reachability: new surface, PK1 and PK3)

The base revision is `335275db0d2047f8f732cf7fc52d538a5bfe8083`. The intended external boundary —
`LeanIn.Runtime.ParkedLane` (`Home`, `Ticket`, `Lane`, `Home.new`, `Home.offer`, `Home.tryOffer`,
`Home.close`, `Home.cancel`, `Ticket.await`, `attach`, `Lane.awaitExit`) — is genuinely absent at that base
under any name. The base observation was taken from an isolated checkout extracted with
`git archive 335275db0d2047f8f732cf7fc52d538a5bfe8083 | tar -x -C <fresh temporary directory outside the repository>`,
with the base's own `LeanIn.Runtime.Net`, `LeanIn.Net.Tcp`, `LeanIn.Runtime.AtomicUInt64:c.o.export` and `netuv`
built in that copy and its interpreter loader linked for the `#check` probe. It carries two separately named
roles on the same detector:

- **Absence evidence (compile probe).** The same environment/`#check` probe
  (`nix develop -c lake env lean --load-dynlib=<base loader> --stdin`) on the isolated base copy, importing
  `LeanIn.Runtime.Net` and checking `LeanIn.Runtime.ParkedLane.Home`, `LeanIn.Runtime.ParkedLane.Ticket`,
  `LeanIn.Runtime.ParkedLane.Lane`, `LeanIn.Runtime.ParkedLane.attach`,
  `LeanIn.Runtime.ParkedLane.Home.new` and `LeanIn.Runtime.ParkedLane.Lane.awaitExit`, exits `1` and reports
  `error(lean.unknownIdentifier): Unknown identifier` for all six names. No `ParkedLane` declaration resolves
  in the base environment.
- **Absence evidence (declaration search).** Over the base `LeanIn/` tree, literal searches for
  `LeanIn.Runtime.ParkedLane`, `ParkedLane`, `namespace ParkedLane`, `ParkedLane.Home`, `ParkedLane.Ticket`,
  `ParkedLane.Lane`, `ParkedLane.attach` and `Lane.awaitExit` each return `0` hits. The base
  `LeanIn/Test/Control.lean` likewise carries `0` occurrences of `parked-lane` or `parkedLane`.
- **Detector-validity control (same compile probe, separately named).** The same probe and same import path on
  the same base run resolve existing public operations: `#check LeanIn.Runtime.Pinned.placeOn` prints
  `{α : Type} (worker : Nat) (policy : LeanIn.Runtime.Pinned.PlacementPolicy := ...) (body : LeanIn.Task.EAsync IO.Error α) : LeanIn.Runtime.Pinned (Except IO.Error α)`
  and `#check LeanIn.Net.Tcp.PinnedClient` prints `LeanIn.Net.Tcp.PinnedClient : Type`, with exit status `0`.
  The detector therefore reads a present base declaration as present and the absent `ParkedLane` names as
  unknown; this control is not evidence for the absence role.
- **Detector-validity control (same declaration search, separately named).** The same literal declaration
  search over the base `LeanIn/` tree finds `def placeOn` (1 hit at `LeanIn/Runtime/Net.lean:1005`) and
  `LeanIn.Net.Tcp.PinnedClient` / `def PinnedClient` (respectively 55 and 2 hits, with the public definition at
  `LeanIn/Net/Tcp.lean:2543`). This control is not evidence for the absence role.
- **Equivalent-exposure check.** The base's public surface offers no equivalent boundary under another name:
  `LeanIn.Runtime.Pinned.placeOn` at `LeanIn/Runtime/Net.lean:1005` places one computation once inside a
  `Pinned` body and has no persistent re-arm, single-attach or typed lane-exit story; `LeanIn.Task.Sync.Channel`
  at `LeanIn/Task/Sync.lean:320` is a bounded mailbox with `new` (line 502), `send` (702), `trySend` (712),
  `recv` (841), `drain` (862), `tryRecv` (871) and `close` (898), but it has no owner-lane route capture, no
  attached loop, no typed lane exit and no per-item ticket completion; `LeanIn.Net.Tcp.PinnedClient` at
  `LeanIn/Net/Tcp.lean:2543` provides the captured-route owner check (`requireOwner`, line 2586) and one-read
  admission (`admit`, line 2599; `withDirection`, line 2617) over a connection, and no parked-lane home, attach
  loop or ticket settlement. No public verb at the base combines a bounded per-lane home, a captured-lane
  attach loop, per-item completion and a typed exit. No reconstructed cut is used.

## Shared mock shape

No external system is reached: no network service, socket, language model, live clock or filesystem outside the
control's own in-process state. Each scenario runs on one fresh two-worker metered executor
(`Runtime.Executor.newMetered 256 2`) with a worker-1 carrier started by `Runtime.startCarriersFrom e 1 1`, and
the owner program runs through `Runtime.runFresh` on worker 0's lane. The off-lane offer and canceller actors
are placed on worker 1's pinned lane by the public `Sched.Executor.tryPushPinnedRaw` root-item helper used by
the control. Synchronization is one-shot `IO.Promise` gates awaited through `Runtime.Leaf.awaitPromiseE` and
mutex-protected cells; no assertion depends on elapsed time. The stop handle's observation is a real flag set by
a spawned waiter when `Task.Async.await stop` completes and read at a deterministic owner-lane ordering point;
an unresolved stop records `no` and fails the scenario's `Then` as exit `1` rather than causing a hang or
watchdog.

## PK1 — repeated park, execute, return, re-arm and typed exit on one lane

**Actor.** The owner of a capacity-2 per-lane mailbox home running on worker 0's lane through
`Runtime.runFresh` on a fresh two-worker metered executor with carriers started from worker 1; an off-lane offer
actor running on worker 1's pinned lane; and the off-lane test controller driving gates.

**Boundary.** Public `LeanIn.Runtime.ParkedLane`: `Home.new`, `Home.offer`, `Home.tryOffer`, `Ticket.await`,
`attach`, `Lane.awaitExit`, and the public `Exit`/`Step`/`OfferResult` constructors, observed through
`controls --parked-lane PK1`. It is hostable from a Task/IO owner loop on the owner lane without a `Pinned` body.

**Given.** A home created with capacity 2 (`Home.new 2`); a zero-capacity `Home.new 0` control probe; a step
function that records its own thread id and `(input, output)` per invocation with `output = input * 10 + 1`,
blocks item 1 at a controller gate until released, returns `Step.continue output` for inputs 1–3 and
`Step.exit output 900` for input 4; the owner attaches on worker 0's lane and records `ownerTid`; a second
`attach` of the same home is attempted; offers 1–3 are made and `tryOffer 4` is attempted while the queue is
full; an off-lane actor calls `Home.offer 4`, which parks until room appears.

**When.** The owner attaches, attempts the second attach, offers 1–3, observes `tryOffer 4 = .full`, starts the
off-lane `Home.offer 4` actor (signalling before the offer), waits for a carrier to park, marks the parked offer
released, releases item 1, waits for the parked offer to return, awaits tickets 1–4, awaits ticket 2 again, and
awaits `Lane.awaitExit` twice.

**Then.** Exactly one `record:parkedlane|case=PK1|...` record exists, and its named fields and raw operands hold:

- `capacity=2`, `cycles=4`; the zero-capacity refusal is visible and typed:
  `zeroCapacityRefused=yes`, `zeroCapacityNamesCapacity=yes`.
- Single-attach refusal is typed and names the verb: `doubleAttachRefused=yes`,
  `doubleAttachKind=userError`, `doubleAttachNamesAttach=yes`.
- Backpressure and parking: `tryFull=full`; `parkedOffer=offered`; `parkedOfferResumedAfterRoom=yes`; the
  parsed `offerTid` is distinct from `ownerTid` (raw `offerTid != ownerTid`, with `offerOffLane=yes`) so the
  parked offer ran on the off-lane actor.
- Four serialized cycles on the owner lane: parsed `stepInputs`, `stepValues` and `stepTids` each have length
  4; the parsed `stepInputs` set is exactly `{1,2,3,4}` with no duplicate; for every position `i`,
  `stepValues[i] = stepInputs[i] * 10 + 1`; every parsed `stepTids[i]` equals `ownerTid`; and
  `maxConcurrentSteps=1` (a step-entry/completion active counter never exceeds one, so an implementation that
  re-enters the step while item 1 is parked fails).
- Per-item completion path: parsed `ticketValues` has four fields in offer order 1–4; for each input
  `a ∈ {1,2,3,4}`, the ticket field for offer `a` equals the `stepValues` field recorded for that same input
  `a` (bound through the input→output map, not by token presence); `ticketsMatch=yes`; `ticketRepeat` equals
  the ticket value for offer 2 and `ticketRepeatSame=yes` (a settled ticket returns the same value on repeat
  await).
- Typed exit: `exit=done:900` (the `Exit.done` variant carrying the step's exit value 900); `exitAgain=done:900`;
  `exitSame=yes` (both observers see the same exit).

**Why.** A persistent computation needs one bounded home, repeated park/execute/return/re-arm cycles on one
captured lane, backpressure without silent drops, per-item completion values bound to their items, and a typed
exit observable once.

**Base observation.** New surface at base `335275d`; see the shared base observation.

## PK3 — close drain, cancellation typed exit, and exactly-once ticket settlement

**Actor.** The owner of a capacity-2 per-lane mailbox home on worker 0's lane running through `Runtime.runFresh`
on a fresh two-worker metered executor with a worker-1 carrier; an off-lane offer actor on worker 1's pinned
lane; an off-lane canceller actor on worker 1's pinned lane; and the off-lane test controller driving gates.

**Boundary.** Public `LeanIn.Runtime.ParkedLane`: `Home.new`, `Home.offer`, `Home.tryOffer`, `Home.close`,
`Home.cancel`, `Ticket.await`, `attach`, `Lane.awaitExit`, the stop handle (`Task.Task Unit`) passed to the
attached step, and the public `Exit`/`Step`/`OfferResult` constructors, observed through
`controls --parked-lane PK3`. Phase 1 and phase 2 use fresh homes and lanes so neither depends on the other's
state.

**Given.** Phase 1: a fresh capacity-2 home and attached step recording `(input, output, tid)` with
`output = input * 100 + 1` and blocking item 1 on a gate; offers 1–3 and `tryOffer 4` while full; an off-lane
`Home.offer 4` actor parks. Phase 2: a fresh capacity-2 home and attached step wrapped with a counted finalizer
(`cleanups`); item 10 starts, blocks on a release gate, spawns a waiter on the supplied lane stop handle that
records the stop observation, and bounds the in-flight step; offers 10–12 and a full `tryOffer 13`; an off-lane
`Home.offer 13` actor parks; a canceller actor calls `Home.cancel h (IO.Error.userError "pk3-cancel-reason")`.
The reason text supplied by the canceller is the unique value `pk3-cancel-reason`.

**When.** Phase 1: the controller closes the home after the parked offer is staged, waits for the parked offer
and new offer outcomes, releases item 1, awaits tickets 1–3, awaits ticket 2 again, and awaits `Lane.awaitExit`
twice. Phase 2: the controller releases the canceller to call `Home.cancel`, observes the new offer refusal,
releases the step's gate, performs the deterministic stop observation, awaits the parked offerer's outcome,
awaits tickets 10–12 (and 10/11 again), awaits `Lane.awaitExit` twice, and reads the cleanup count after the
exit resolves.

**Then.** Exactly one `record:parkedlane|case=PK3|...` record exists, and its named fields and raw operands hold:

Phase 1 (close drain):

- `closeCapacity=2`; `closeTryFull=full`; `closeParkedOffer=closed`;
  `closeParkedResumedAfterClose=yes`; raw `closeOfferTid != ownerTid`; `closeNewOffer=closed` (new offers are
  refused after close).
- Accepted items drain in the attached loop: parsed `closeStepInputs`, `closeStepValues` and `closeStepTids`
  each have length 3; the parsed input set is exactly `{1,2,3}` with no duplicate; for every position `i`,
  `closeStepValues[i] = closeStepInputs[i] * 100 + 1`; every parsed `closeStepTids[i]` equals `ownerTid` (the
  attach owner lane).
- Tickets: parsed `closeTicketValues` has three fields in offer order 1–3; for each input `a ∈ {1,2,3}`, the
  close ticket field for offer `a` equals the `closeStepValues` field recorded for that same input `a`;
  `closeTicketsMatch=yes`; `closeTicketRepeat` equals the ticket value for offer 2 and
  `closeTicketRepeatSame=yes` (no duplicate or lost accepted item).
- Exit: `closeExit=closed`; `closeExitAgain=closed`; `closeExitSame=yes`.

Phase 2 (cancellation):

- `cancelCapacity=2`; `cancelTryFull=full`; `cancelParkedOffer=closed`;
  `cancelParkedResumedAfterCancel=yes`; raw `cancelOfferTid != ownerTid`; `cancelNewOffer=closed` (cancellation
  closes admission; parked and new offers are refused).
- Only the in-flight item ran: parsed `cancelStepInputs` has length 1 and equals `10`; parsed
  `cancelStepValues` has length 1 and equals `10 * 100 + 1`; parsed `cancelStepTids` has length 1 and its tid
  equals `ownerTid`; queued items 11 and 12 did not execute on the lane.
- Stop handle observed: `cancelStopObserved=yes` from a real observed flag, not a constant; absence records
  `no` so the scenario fails at its own `Then` (exit `1`), not at a watchdog.
- In-flight ticket: `cancelInFlightTicket` is an error text starting `error:` with
  `cancelInFlightTicketKind=userError` and containing the supplied reason `pk3-cancel-reason`;
  `cancelInFlightTicketAgain` equals it; `cancelInFlightTicketSame=yes` (exactly-once, stable repeat
  settlement).
- Pending tickets: `cancelPendingTicket` (item 11) and `cancelSecondPendingTicket` (item 12) each start
  `error:`, have `cancelPendingTicketKind=userError` / `cancelSecondPendingTicketKind=userError`, and contain
  `pk3-cancel-reason`; `cancelPendingTicketAgain` equals `cancelPendingTicket`; `cancelPendingTicketSame=yes`
  (settled once, no duplicate or lost ticket).
- Counted cleanup: `cancelCleanupCount=1` (the in-flight step's `finally` ran exactly once; read after the lane
  exit resolves so the observation is ordered after the task cancellation protocol's cleanup terminal).
- Typed exit: `cancelExit=cancelled:<text containing pk3-cancel-reason>` (the `Exit.cancelled` variant carrying
  the canceller's supplied reason, bound to the exact reason value the scenario supplied); `cancelExitAgain`
  equals `cancelExit`; `cancelExitSame=yes`.

**Why.** Close must stop acceptance, drain accepted items to `.closed`, and settle every accepted ticket;
cancellation must carry its reason in `.cancelled`, resolve the stop handle, cancel the in-flight step's counted
cleanup once, and settle every ticket exactly once with no lost accepted item.

**Base observation.** New surface at base `335275d`; see the shared base observation.

## Limits

- **The record is the carrier; the shell owns every assertion.** The control prints the raw observations and
  exits `0` once its record is produced. A missing, repeated or malformed record or field is exit `2` (setup),
  never a `Then`; a wrong operand or field value is exit `1` (the scenario's own `Then`).
- **The watchdog bounds a hang only.** Every invocation runs under an external `timeout`; expiry is reported as
  `setup timeout, last stage: <name>` using the last stage marker the control flushed, and exits `2`. A process
  stopped mid-await cannot print a partial final record, so the bound is never counted as a `Then` that failed
  or held.
- **Stop observation is deterministic.** PK3's `cancelStopObserved` comes from a flag set by a waiter spawned
  on the supplied stop handle and read after the lane-exit ordering point; it does not depend on awaiting the
  stop handle unconditionally, so an unresolved handle still produces a record with `no` and fails at the
  scenario's own `Then`.
- **Cleanup ordering is fixed after exit.** PK3 reads `cancelCleanupCount` after `Lane.awaitExit` resolves, so
  the in-flight step's `finally` cleanup terminal is ordered before the count is read.
- **No external system or live clock.** The executor is a fresh in-process metered executor, gates are one-shot
  `IO.Promise` events, actors run on the public pinned-lane helper, and thread identities are compared by raw
  equality against the recorded owner thread id rather than by worker index or elapsed time.
- **Base absence.** `LeanIn.Runtime.ParkedLane` does not exist at base `335275d` under any name; the base
  observation above records the compile-probe absence evidence, the separately named detector-validity
  controls on the same detectors, and the equivalent-exposure check.

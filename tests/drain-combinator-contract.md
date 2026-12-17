# Drain combinator contract

`LeanIn.Runtime.Drain` is a public episode-drain combinator over opaque `Drain` and `Drain.Ticket` values.
`Drain.new` starts an open episode; `Drain.admit d onCancel` atomically either accepts an item, returning
`Admission.accepted ticket`, increments the accepted count and registers the ticket's one cancel action, or
refuses with `Admission.refused` when admission is stopped or closed, counting nothing and registering no
cancel action. `Drain.stopAccepting d` is idempotent, refuses later admissions, and leaves accepted items
alone. `Drain.Ticket.settle t` is first-wins under the episode lock: the first call claims settlement, counts
one settled ticket and returns `true`; every later call returns `false` and changes nothing. `Drain.close d
policy` is the single terminal operation and is first-wins and idempotent: the first call claims the policy,
stops admission and runs the close; every later call awaits and returns the same `Drain.Report`.

The policies are `Policy.settle` (wait until every accepted ticket settles; report `.closed`),
`Policy.cancelAfter clock after` (wait for settlement up to the supplied clock's deadline; completion before
the deadline retires the timer and reports `.closed`, a winning deadline requests cancellation of each
still-unsettled ticket once and reports `.timedOut`) and `Policy.abort` (request cancellation of each
still-unsettled ticket once and report `.aborted`). Cancel requests are claimed under the episode lock but
the registered cancel actions run outside the lock, so an action may settle its own ticket without deadlock.
`cancelRequested` counts tickets for which the policy requested cancellation while unsettled, once each;
`cancelFailures` counts cancel actions that threw, without aborting the close or settling the ticket. Close
waits until every accepted ticket has settled; every returned report satisfies `settled == accepted`, and
its fields bind the episode's admitted, settled, cancel-requested and cancel-failed counts.

This page pins eight public-boundary scenarios over the `controls --drain-combinator <scenario>` record mode:
DR1 — stop-accept, refusal, duplicate settlement, close wait and idempotent close; DR2 — timeout policy
completion branch and timer retirement; DR3 — timeout policy cancellation branch with the cancel action
settling outside the lock; DR4 — abort path, refusal and cancel-failure accounting; DR5 — ParkedLane
close-drain composition on a captured lane; DR6 — ParkedLane timeout composition with `Home.cancel` as the
registered cancel action; DR7 — Service timeout drain cancelling a stop-aware running handler beside a
completed request; and DR8 — Service timeout drain waiting for an uncancellable publication.

## Interface boundary

Every scenario drives only public operations through the public `controls` executable's
`--drain-combinator <scenario>` mode: `LeanIn.Runtime.Drain` (`new`, `admit`, `stopAccepting`, `close`,
`Ticket.settle`, `Admission`, `Policy`, `CloseKind`, `Report`), `LeanIn.Runtime.ParkedLane` (`Home.new`,
`Home.tryOffer`, `Home.close`, `Home.cancel`, `Ticket.await`, `attach`, `Lane.awaitExit`, `Step`),
`LeanIn.Async.Service` (`Service.new`, `Service.accept`, `Service.drainWith`, `Service.Entry.cancel`,
`Service.outstanding`, `Handler.machine`, `Fault`), the `Task`/`Task.Sync` primitives, `Runtime.HarnessClock`,
and `Runtime`/`Sched` execution entry points. No scenario reads a private field, a lock or a queue internally,
and the control adds no test-only seam. In DR5 and DR6 the attached step records its own thread id, input and
output, and the shell asserts those operands against the captured owner lane and the input-to-output rule. In
DR7 and DR8 the mutex logs, promise gates and channel-marker fences bind the handler, publication and close
ordering; the shell asserts the recorded counts, flags and published values.

## Running

From the repository root, through the pinned dev shell, after building the `controls` executable once:

```bash
nix develop -c lake build controls
nix develop -c bash tests/drain-combinator-contract.sh DR1
nix develop -c bash tests/drain-combinator-contract.sh DR2
nix develop -c bash tests/drain-combinator-contract.sh DR3
nix develop -c bash tests/drain-combinator-contract.sh DR4
nix develop -c bash tests/drain-combinator-contract.sh DR5
nix develop -c bash tests/drain-combinator-contract.sh DR6
nix develop -c bash tests/drain-combinator-contract.sh DR7
nix develop -c bash tests/drain-combinator-contract.sh DR8
```

The selector names the scenario; a missing or unknown selector is a setup error. The fixture runs
`lake exe controls --drain-combinator <scenario>` and reads its single
`record:draincombinator|case=<scenario>|` record from stdout. The control reports observations: once it has
produced its scenario record it exits successfully, and every claim about those observations is asserted
here, at its own named assertion. An outcome that does not hold fails the selected scenario's `Then` (exit
`1`); only a missing or malformed record or field, a non-running executable, a failed build or run, a
`setupError` marker, or a watchdog expiry is a setup condition (exit `2`).

## Output grammar

Every invocation prints the baseline header `controls for the bridge axioms` before the mode runs; a run that
omits it did not reach the control mode and is a setup error.

- **Record.** Exactly `record:draincombinator|case=<scenario>|<key>=<value>|...`: one line, fields joined by
  `|` with no trailing `|`, each value free of `|` and of a newline (the control replaces `|` and newline in
  diagnostic text), and each `<key>` present exactly once in the fixed order given below for that scenario.
  No stage markers are printed in this mode. Zero records, more than one record, or a missing, repeated,
  extra, reordered or malformed field is a setup condition (`2`), never a `Then` result.
- **Setup failure marker.** Exactly `draincombinator|case=<scenario>|setupError=<text>` when the control
  could not complete the scenario. It is not a record — no `Then` was observed — so the fixture reports setup
  (`2`) and prints the marker, never a red or a pass.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields: a raw operand did not bind to its input/output rule, owner thread id, ticket value, exit text or count, or a named field did not equal its expected value |
| 2 | a setup condition before the assertion: the target did not build or run, the baseline header or record is missing, repeated or malformed, a field is absent, repeated, extra or malformed, a `setupError` marker appeared, the selector is unknown, or the external watchdog expired |

Exit `2` is never a check result: the run did not reach the assertion.

## Shared base observation (Reachability: new surface, DR1–DR6)

The base revision is `b5d23e7d5781085198bfaa452b1230e7310e7d54`. The intended external boundary —
`LeanIn.Runtime.Drain` (`Drain`, `Drain.Ticket`, `Admission`, `Policy`, `CloseKind`, `Report`, `Drain.new`,
`Drain.admit`, `Drain.stopAccepting`, `Drain.close`, `Drain.Ticket.settle`) and the
`controls --drain-combinator` mode — is genuinely absent at that base under any name. The base observation
was taken from an isolated copy extracted with
`git archive b5d23e7d5781085198bfaa452b1230e7310e7d54 | tar -x -C <fresh temporary directory outside the repository>`
(exit `0`). The base observation was taken from the isolated archive of the base revision, not the working tree.

In that isolated base copy, `nix develop -c lake build LeanIn.Runtime.Scope` exited `0` (25 jobs), and
`nix develop -c lake build LeanIn.Runtime.AtomicUInt64 netuv 'LeanIn.Runtime.AtomicUInt64:o.export'` exited
`0` (5 jobs). A base interpreter loader was linked with
`cc -shared -fPIC -o <base loader> .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv`
(exit `0`). A direct `lake env lean` probe without the loader failed with
`Could not find native implementation of external declaration 'LeanIn.Runtime.AtomicUInt64.new'`, so the
compile probes below load the base loader, as existing compile probes do. The observation carries two
separately named roles on the same detectors:

### Absence evidence (compile probe)

Probe file in the isolated base copy:

```lean
import LeanIn.Runtime.Scope

#check LeanIn.Runtime.Drain
#check LeanIn.Runtime.Drain.new
#check LeanIn.Runtime.Drain.admit
#check LeanIn.Runtime.Drain.stopAccepting
#check LeanIn.Runtime.Drain.close
#check LeanIn.Runtime.Drain.Ticket.settle
```

Command:

```bash
nix develop -c lake env lean --load-dynlib=<base loader> <absence probe.lean>
```

Exit status `1`; relevant output:

```text
<absence probe.lean>:3:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.Drain`
<absence probe.lean>:4:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.Drain.new`
<absence probe.lean>:5:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.Drain.admit`
<absence probe.lean>:6:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.Drain.stopAccepting`
<absence probe.lean>:7:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.Drain.close`
<absence probe.lean>:8:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.Drain.Ticket.settle`
```

No `Drain` name resolves from the base `LeanIn.Runtime.Scope` import. This is absence evidence, not a
detector-validity control.

### Absence evidence (declaration search)

Literal searches over the isolated base `LeanIn/` tree:

```bash
for pat in 'namespace Drain' 'LeanIn.Runtime.Drain' 'Drain.admit' \
  'Drain.stopAccepting' 'Drain.close' 'Drain.Ticket.settle'; do
  printf '%s %s\n' "$pat" "$(grep -rnF -- "$pat" LeanIn/ | wc -l)"
done
```

Output:

```text
namespace Drain 0
LeanIn.Runtime.Drain 0
Drain.admit 0
Drain.stopAccepting 0
Drain.close 0
Drain.Ticket.settle 0
```

And over base `LeanIn/Test/Control.lean`:

```bash
grep -nF -- '--drain-combinator' LeanIn/Test/Control.lean | wc -l   # 0
grep -nF -- 'draincombinator' LeanIn/Test/Control.lean | wc -l       # 0
```

The base `Scope.lean` contains only `Scope` and its operations; the base `Control.lean` contains no drain
combinator selector or record name.

### Detector-validity control (same compile probe, separately named)

The same compile probe and same `LeanIn.Runtime.Scope` import on the same isolated base run, checking
existing public declarations, exits `0`:

```lean
import LeanIn.Runtime.Scope

#check LeanIn.Runtime.Scope.new
#check LeanIn.Runtime.Scope.addWait
```

Command:

```bash
nix develop -c lake env lean --load-dynlib=<base loader> <control probe.lean>
```

Exit status `0`; relevant output:

```text
LeanIn.Runtime.Scope.new : IO LeanIn.Runtime.Scope
LeanIn.Runtime.Scope.addWait (s : LeanIn.Runtime.Scope) (retire : IO Unit) : IO (IO Unit)
```

The detector therefore reads present base declarations as present and the absent `Drain` names as unknown.
This control is not evidence for the absence role.

### Detector-validity control (same declaration search, separately named)

The same literal declaration search over the isolated base tree finds present declarations with nonzero hits:

```text
grep -rnF -- 'namespace Scope' LeanIn/Runtime/Scope.lean   -> 1 hit, line 77
grep -rnF -- 'def new' LeanIn/Runtime/Scope.lean           -> 1 hit, line 80
grep -rnF -- 'def addWait' LeanIn/Runtime/Scope.lean       -> 1 hit, line 92
grep -nF -- '--parked-lane' LeanIn/Test/Control.lean       -> 5 hits
grep -nF -- 'parkedlane' LeanIn/Test/Control.lean           -> 13 hits
```

This control is not evidence for the absence role; it shows the same literal search detector reports
present declarations and selector names as nonzero while the `Drain` names remain `0`.

### Equivalent-exposure check

No base public verb combines admission closing, accepted-item counting, an explicit timeout/cancel policy,
first-wins counted settlement and a counted close report:

- `LeanIn.Runtime.Scope` has no `drain`, `admit`, `stopAccepting`, `close`, `settle`, `Report`, `Policy` or
  `Admission` declaration: the literal search for those declaration names returns no match (grep exit `1`).
  Its existing operations are `new`, `addWait`, `onExit`, `cancelNow`, `cancelled?`, `scheduleCancel`,
  `child`, `claimCancel` and `exit` at `LeanIn/Runtime/Scope.lean:80–190`, with no admission gate or report.
- `LeanIn.Task.Sync.Channel.drain` at `LeanIn/Task/Sync.lean:1033` drains one channel's queue into a list;
  it has no admission gate, per-item ticket settlement, timeout policy or close report.
- `LeanIn.Task.Registry.drain` at `LeanIn/Task/Registry.lean:129` takes the registered handles and awaits
  them with `Async.await`, returning `Unit`; it has no admission closing, timeout/cancel policy or counted
  report.
- `LeanIn.Runtime.Time.withTimeout` at `LeanIn/Runtime/Time.lean:103` and `withDeadline` at
  `LeanIn/Runtime/Time.lean:159` race one computation with a clock and return `Option`; neither has an
  admission gate, accepted-item counting or counted settlement report.
- `LeanIn.Async.Service.drain` at `LeanIn/Async/Service.lean:1015` (and `LocalService.drain` at line 1087)
  closes the accepted channel and waits the `WaitGroup`, returning `Unit`; it has no timeout/cancel policy
  or report.
- `LeanIn.Runtime.ParkedLane.Home.close` at `LeanIn/Runtime/Net.lean:4068` and `Home.cancel` at line 4076
  stop or cancel a home and settle its tickets/lane exit; they have no combinator admission gate or counted
  report.

No reconstructed cut is used.

## Mock shape common to DR1–DR6

No network service, socket, live clock, language model or external filesystem is reached. Each invocation
uses a fresh executor and public operations only:

- DR1 and DR4 use a fresh single-carrier executor `Sched.Executor.new LeanIn.Task.Item 256 1` and
  `Runtime.run` with no clock.
- DR2 and DR3 use a fresh `Runtime.HarnessClock`, a fresh single-carrier executor, and
  `Runtime.runVirtual hc e program`.
- DR5 and DR6 use a fresh metered two-worker executor `Runtime.Executor.newMetered 256 2` with worker-1
  carrier `Runtime.startCarriersFrom e 1 1`, root program `Runtime.runFresh e program` on worker 0, a fresh
  capacity-2 `ParkedLane.Home Nat Nat` attached to the root lane, `IO.Promise` gates
  (`parkedLaneNewGate`/`parkedLaneResolve`/`Runtime.Leaf.awaitPromiseE`), mutex counters/logs and
  channel-marker fences for deterministic ordering. DR6 also uses a fresh `Runtime.HarnessClock`.
- Determinism is by channel markers, promise gates and compiled turn ordering; no elapsed-time assertion is
  made. Each scenario prints one exact record; a setup failure prints a `setupError` marker and exits `2`.

## DR1 — stop-accept, refusal, duplicate settlement, close wait, idempotent close

**Actor.** Public caller driving `LeanIn.Runtime.Drain` on one fresh single-carrier executor.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR1` → `lake exe controls
--drain-combinator DR1`.

**Given.** A fresh Drain; a mutex `cancelCalls`; three `Drain.admit d onCancel` tickets; `Drain.stopAccepting
d`; then one further `Drain.admit d onCancel`; ticket 1 settled twice; a fresh capacity-1
`Task.Sync.Channel Nat` gate; a marker spawn followed by a spawned `Drain.close d .settle` child; gate
awaited; the close handle cell read as pending; tickets 2 and 3 settled; close awaited; `Drain.close d .settle`
called again; ticket 3 settled again.

**When.** One invocation of the mode reads the single exact record `record:draincombinator|case=DR1|` with
fields in order: `stopped`, `refused`, `acceptedAfterRefusal`, `settle1First`, `settle1Again`,
`closeBeforeLastSettle`, `settle2First`, `settle3First`, `closeAgainSame`, `lateSettle`, `cancelCalls`,
`kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`.

**Then.** `stopped=yes`, `refused=yes`, `acceptedAfterRefusal=3`, `settle1First=yes`, `settle1Again=no`,
`closeBeforeLastSettle=yes`, `settle2First=yes`, `settle3First=yes`, `closeAgainSame=yes`, `lateSettle=no`,
`cancelCalls=0`, `kind=closed`, `accepted=3`, `settled=3`, `cancelRequested=0`, `cancelFailures=0`.
`acceptedAfterRefusal` and the report's `accepted` both bind to the report's accepted count; refusal is bound
to `.refused`, and `cancelCalls=0` shows no cancel action ran.

**Why.** Stopping admission must refuse new work without counting it, settlement must be exactly once, and
close must wait for every accepted ticket while remaining idempotent.

**Reachability / Base observation.** `new surface` at `b5d23e7`; shared absence evidence,
detector-validity controls and equivalent-exposure check above. No red to reconstruct.

## DR2 — timeout policy completion branch

**Actor.** Public caller driving `Drain.close (.cancelAfter clock 10)` on a fresh single-carrier executor with
a fresh `HarnessClock`.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR2` → `lake exe controls
--drain-combinator DR2`.

**Given.** A fresh `HarnessClock` and executor; a fresh Drain; two admitted tickets; a fresh gate; a marker
followed by a spawned close child with `Policy.cancelAfter clock (10 ms)`; gate awaited;
`HarnessClock.pending` read; both tickets settled; close awaited; pending read again; `HarnessClock.advance`
called; `HarnessClock.now` read.

**When.** Single record `record:draincombinator|case=DR2|` with fields in order: `timerArmed`,
`timerPendingBefore`, `timerPendingAfter`, `advanced`, `clockNow`, `settle1`, `settle2`, `cancelCalls`,
`kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`.

**Then.** `timerArmed=yes`, `timerPendingBefore=1`, `timerPendingAfter=0`, `advanced=no`, `clockNow=0`,
`settle1=yes`, `settle2=yes`, `cancelCalls=0`, `kind=closed`, `accepted=2`, `settled=2`,
`cancelRequested=0`, `cancelFailures=0`. `timerArmed`/`timerPendingBefore` are the affirmative control that a
real harness timer was armed; `timerPendingAfter=0` and `advanced=no` bind completion-won timer retirement,
not an unarmed timer.

**Why.** Completion before the deadline must retire the timer and close cleanly with no cancellation.

**Reachability / Base observation.** `new surface` at `b5d23e7`; shared base observation above. No red.

## DR3 — timeout policy cancellation branch

**Actor.** Public caller driving `Drain.close (.cancelAfter clock 10)` on a fresh single-carrier executor with
a fresh `HarnessClock`.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR3` → `lake exe controls
--drain-combinator DR3`.

**Given.** A fresh `HarnessClock`/executor; a fresh Drain; a `cancelCalls` mutex; a slot holding ticket 2's
`Drain.Ticket`; a `cancelSettle` mutex; `onCancel2` increments calls, settles ticket 2 via
`Drain.Ticket.settle` and records the result; both tickets admitted; ticket 1 settled; a marker followed by a
spawned close child with `Policy.cancelAfter clock (10 ms)`; gate awaited; pending read; `advance` called;
close awaited; pending after and now read; ticket 2 settled again; cancels and settle result read.

**When.** Single record `record:draincombinator|case=DR3|` with fields in order: `timerArmed`,
`settle1Before`, `advanced`, `clockNow`, `timerPendingAfter`, `cancelCalls`, `cancelSettle`, `settleRepeat`,
`kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`.

**Then.** `timerArmed=yes`, `settle1Before=yes`, `advanced=yes`, `clockNow=10000000` (10 ms in harness
nanoseconds), `timerPendingAfter=0`, `cancelCalls=1`, `cancelSettle=yes` (the cancel action's
`Ticket.settle` returned `true`, showing it ran outside the episode lock), `settleRepeat=no`,
`kind=timedOut`, `accepted=2`, `settled=2`, `cancelRequested=1`, `cancelFailures=0`.

**Why.** A winning deadline must request cancellation of each unsettled ticket once, run the action outside
the lock so it can settle, and wait for the counted settlement before reporting.

**Reachability / Base observation.** `new surface` at `b5d23e7`; shared base observation above. No red.

## DR4 — abort path, refusal, cancel-failure accounting

**Actor.** Public caller driving `Drain.close .abort` on a fresh single-carrier executor.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR4` → `lake exe controls
--drain-combinator DR4`.

**Given.** A fresh Drain; call/settle counters and ticket slots; `onCancel1` increments calls and settles
ticket 1; `onCancel2` increments calls, settles ticket 2, records `true`, then throws
`IO.userError "dr4-cancel-failure"`; both tickets admitted and slots stored; `stopAccepting`; one refused
admit; `close d .abort`; a repeated `close d .settle`; both tickets settled again; counters read.

**When.** Single record `record:draincombinator|case=DR4|` with fields in order: `stopped`, `refused`,
`acceptedAfterRefusal`, `cancelCalls`, `cancelSettle1`, `cancelSettle2`, `settleAgain1`, `settleAgain2`,
`closeAgainSame`, `kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`.

**Then.** `stopped=yes`, `refused=yes`, `acceptedAfterRefusal=2`, `cancelCalls=2`, `cancelSettle1=yes`,
`cancelSettle2=yes`, `settleAgain1=no`, `settleAgain2=no`, `closeAgainSame=yes`, `kind=aborted`,
`accepted=2`, `settled=2`, `cancelRequested=2`, `cancelFailures=1`. The cancel action's throw is bound to
`cancelFailures=1` while `cancelSettle2=yes` and `settled=2` bind that its own settlement was still counted
once.

**Why.** Abort must request both cancellations once, count a throwing cancel action without aborting close or
losing settlement, and return the same report on repeated close.

**Reachability / Base observation.** `new surface` at `b5d23e7`; shared base observation above. No red.

## DR5 — ParkedLane close-drain composition on a captured lane

**Actor.** Public caller on worker 0's lane (`Runtime.runFresh`) of a fresh two-worker metered executor with a
worker-1 carrier; a capacity-2 `ParkedLane.Home Nat Nat` attached to that owner lane; item waiters spawned for
each parked ticket; the Drain gate around offers.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR5` → `lake exe controls
--drain-combinator DR5`. Public APIs only: `Drain.new`/`admit`/`stopAccepting`/`close`/`Ticket.settle`,
`ParkedLane.Home.new`/`tryOffer`/`close`/`attach`, `ParkedLane.Ticket.await`,
`ParkedLane.Lane.awaitExit`, `Runtime.runFresh`, `Executor.newMetered`, `Runtime.startCarriersFrom`,
mutex counters/logs. No `Net.lean` edit.

**Given.** A fresh executor and carriers; a mutex `stepLog` of `(input, output, tid)` with output
`input * 10 + 1`; `cancelCalls`; `onCancel` increments calls and calls `ParkedLane.Home.cancel h reason`; a
step records tid/input/output and returns `Step.continue output`; attach; admitted/offered items 10 and 20
with spawned waiters that await each parked ticket, settle its Drain ticket (recording first and repeat
results) and return the ticket outcome; `Drain.stopAccepting`; a refused admit; `Home.close`; `Drain.close
.settle`; `Lane.awaitExit` awaited twice; both waiters awaited; logs and owner tid read.

**When.** Single record `record:draincombinator|case=DR5|` with fields in order: `stopped`, `refused`,
`acceptedAfterRefusal`, `itemInputs`, `itemValues`, `ticketValues`, `valuesMatchInputs`, `drainSettleFirst`,
`drainSettleAgain`, `ownerTid`, `stepTids`, `allStepTidsOwner`, `cancelCalls`, `exit`, `exitAgain`,
`exitSame`, `kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`.

**Then.** `stopped=yes`, `refused=yes`, `acceptedAfterRefusal=2`; parsed `itemInputs` is exactly `{10,20}`
with length 2 and no duplicate; for each recorded entry `itemValues[i] = itemInputs[i] * 10 + 1`;
`ticketValues` binds to the offered items as `ok:101,ok:201` (the ticket for input 10 equals `10 * 10 + 1`,
for input 20 equals `20 * 10 + 1`, and each equals the step output recorded for that input);
`valuesMatchInputs=yes`; `drainSettleFirst=yes,yes`; `drainSettleAgain=no,no`; `ownerTid` and parsed
`stepTids` have length 2, every step tid equals `ownerTid`, and `allStepTidsOwner=yes`; `cancelCalls=0`;
`exit=closed`, `exitAgain=closed`, `exitSame=yes`; `kind=closed`, `accepted=2`, `settled=2`,
`cancelRequested=0`, `cancelFailures=0`. The owner-lane and input/output-to-ticket relations are asserted
from parsed operands, not token presence.

**Why.** A public ParkedLane composition must gate offers through Drain admission, close the home, let every
accepted item run on the captured lane and settle its Drain ticket exactly once, and report counted
settlement with no Net.lean change.

**Reachability / Base observation.** `new surface` at `b5d23e7` (the Drain API and `--drain-combinator` mode
are absent; ParkedLane is the existing composition boundary); shared base observation above. No red.

## DR6 — ParkedLane timeout composition with `Home.cancel` as registered cancel action

**Actor.** Public caller on worker 0's lane of a fresh two-worker metered executor with a worker-1 carrier; a
fresh capacity-2 `ParkedLane.Home Nat Nat`; an attached step that parks item 10 on a gate after starting; a
fresh `HarnessClock`.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR6` → `lake exe controls
--drain-combinator DR6`. Public APIs only: `Drain` API, `ParkedLane.Home.new`/`tryOffer`/`cancel`/`attach`,
`Ticket.await`, `Lane.awaitExit`, `HarnessClock`, `IO.Promise` gates, `Runtime.runFresh`/`startCarriersFrom`/
`newMetered`. No `Net.lean` edit.

**Given.** A fresh executor/carriers/hooks/`HarnessClock`; `stepLog`, `cancelCalls`;
`step10Started`/`step10Release` promise gates; the step records tid/input/output, signals `step10Started` on
input 10, awaits `step10Release` via `Leaf.awaitPromiseE` and returns `.continue output`; `onCancel`
increments calls and calls `Home.cancel h (.userError "dr6-cancel-reason")`; attach; admitted/offered item 10
with a waiter; `step10Started` awaited; admitted/offered item 20 with a waiter; a marker followed by a spawned
close child with `cancelAfter clock 10`; gate awaited; pending read; `advance` called; close awaited; lane
exit awaited twice; `step10Release` resolved; waiters awaited; logs and cancels read.

**When.** Single record `record:draincombinator|case=DR6|` with fields in order: `timerArmed`, `advanced`,
`inFlightTicket`, `queuedTicket`, `ticketsHaveReason`, `drainSettleFirst`, `drainSettleAgain`, `stepInputs`,
`stepValues`, `cancelCalls`, `exit`, `exitAgain`, `exitSame`, `reasonPresent`, `kind`, `accepted`,
`settled`, `cancelRequested`, `cancelFailures`.

**Then.** `timerArmed=yes`, `advanced=yes`; `inFlightTicket` and `queuedTicket` both begin `error:` and carry
`dr6-cancel-reason`; `ticketsHaveReason=yes`; `drainSettleFirst=yes,yes`; `drainSettleAgain=no,no`; parsed
`stepInputs` has length 1 and equals `10`, parsed `stepValues` has length 1 and equals `101` (the queued item
20 did not execute); `cancelCalls=2`; `exit` starts `cancelled:` and carries `dr6-cancel-reason`, `exitAgain`
equals `exit`, `exitSame=yes`, `reasonPresent=yes`; `kind=timedOut`, `accepted=2`, `settled=2`,
`cancelRequested=2`, `cancelFailures=0`.

**Why.** On timeout the registered `Home.cancel` action must cancel the lane with the named reason, settle
queued and in-flight parked tickets once, let each waiter settle its Drain ticket once, and count both
accepted items and both cancel requests without losing an accepted item.

**Reachability / Base observation.** `new surface` at `b5d23e7`; shared base observation above. No red.

## Shared base observation (Reachability: new surface, DR7–DR8)

The base revision is `31ad2b35d015efce1324ae0ff4563c716b381783`. The intended external boundary —
`LeanIn.Async.Service.drainWith`, `LeanIn.Async.Service.LocalService.drainWith`, and a drain-gated Service
lifecycle returning a counted `Drain.Report` — is genuinely absent at that base under any name. The base
observation was taken from an isolated copy extracted with
`git archive 31ad2b35d015efce1324ae0ff4563c716b381783 | tar -x -C <fresh temporary directory outside the repository>`
(exit `0`). The base observation was taken from the isolated archive of the base revision, not the working
tree.

In that isolated base copy, `nix develop -c lake build LeanIn.Async.Service` exited `0` (34 jobs), and
`nix develop -c lake build LeanIn.Runtime.AtomicUInt64 netuv 'LeanIn.Runtime.AtomicUInt64:o.export'` exited
`0` (5 jobs). A base interpreter loader was linked with
`cc -shared -fPIC -o <base loader> .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv`
(exit `0`). The compile probes below load the base loader, as existing compile probes do. The observation
carries two separately named roles on the same detectors:

### Absence evidence (compile probe)

Probe file in the isolated base copy:

```lean
import LeanIn.Async.Service

#check LeanIn.Async.Service.drainWith
#check LeanIn.Async.Service.LocalService.drainWith
```

Command:

```bash
nix develop -c lake env lean --load-dynlib=<base loader> <absence probe.lean>
```

Exit status `1`; relevant output:

```text
<absence probe.lean>:3:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Async.Service.drainWith`
<absence probe.lean>:4:7: error(lean.unknownIdentifier): Unknown constant `LeanIn.Async.Service.LocalService.drainWith`
```

Neither Service drain entry point resolves from the base `LeanIn.Async.Service` import. This is absence
evidence, not a detector-validity control.

### Absence evidence (declaration search)

Literal searches over the isolated base tree:

```bash
for pat in 'drainWith' 'Drain.Policy' 'Drain.Report' 'LeanIn.Runtime.Drain' 'gate :'; do
  printf 'Service.lean %s %s\n' "$pat" "$(grep -cF -- "$pat" LeanIn/Async/Service.lean)"
done
for pat in 'DR7' 'DR8' 'drainDR7' 'drainDR8'; do
  printf 'Control.lean %s %s\n' "$pat" "$(grep -cF -- "$pat" LeanIn/Test/Control.lean)"
done
```

Output:

```text
Service.lean drainWith 0
Service.lean Drain.Policy 0
Service.lean Drain.Report 0
Service.lean LeanIn.Runtime.Drain 0
Service.lean gate : 0
Control.lean DR7 0
Control.lean DR8 0
Control.lean drainDR7 0
Control.lean drainDR8 0
```

The base `Service.lean` has only `drain` (closes the accepted channel and waits the `WaitGroup`, returning
`Unit`) and `Entry.cancel`; the base `Control.lean` contains no DR7/DR8 selector or observation driver.

### Detector-validity control (same compile probe, separately named)

The same compile probe and same `LeanIn.Async.Service` import on the same isolated base run, checking
existing public declarations, exits `0`:

```lean
import LeanIn.Async.Service

#check LeanIn.Async.Service.drain
#check LeanIn.Async.Service.Entry.cancel
#check LeanIn.Async.Service.accept
#check LeanIn.Async.Service.LocalService.drain
#check LeanIn.Runtime.Drain.close
```

Command:

```bash
nix develop -c lake env lean --load-dynlib=<base loader> <control probe.lean>
```

Exit status `0`; relevant output:

```text
LeanIn.Async.Service.drain {Req Res ε : Type} (s : LeanIn.Async.Service.Service Req Res ε) : LeanIn.Task.Async Unit
LeanIn.Async.Service.Entry.cancel {Req Res ε : Type} (s : LeanIn.Async.Service.Service Req Res ε)
  (e : LeanIn.Async.Service.Entry) : IO Bool
LeanIn.Async.Service.accept {Req Res ε : Type} (s : LeanIn.Async.Service.Service Req Res ε) (req : Req) :
  LeanIn.Task.Async LeanIn.Async.Service.AcceptResult
LeanIn.Async.Service.LocalService.drain {Req Res ε : Type} (s : LeanIn.Async.Service.LocalService Req Res ε) :
  LeanIn.Task.Async Unit
LeanIn.Runtime.Drain.close (d : LeanIn.Runtime.Drain) (policy : LeanIn.Runtime.Drain.Policy) :
  LeanIn.Task.Async LeanIn.Runtime.Drain.Report
```

The detector therefore reads present base declarations as present and the absent `drainWith` names as
unknown, and `LeanIn.Runtime.Drain` resolves at this revision while the Service integration does not. This
control is not evidence for the absence role.

### Detector-validity control (same declaration search, separately named)

The same literal declaration search over the isolated base tree finds present declarations with nonzero hits:

```text
grep -nF -- 'def drain' LeanIn/Async/Service.lean          -> 2 hits, lines 1015 and 1087
grep -nF -- 'def Entry.cancel' LeanIn/Async/Service.lean   -> 1 hit, line 672
grep -nF -- 'def accept' LeanIn/Async/Service.lean         -> 2 hits, lines 992 and 1075
grep -cF -- '--parked-lane' LeanIn/Test/Control.lean       -> 5 hits
grep -cF -- '--drain-combinator' LeanIn/Test/Control.lean  -> 3 hits
grep -cF -- 'DR1' LeanIn/Test/Control.lean                 -> 11 hits
grep -cF -- 'DR6' LeanIn/Test/Control.lean                 -> 13 hits
```

This control is not evidence for the absence role; it shows the same literal search detector reports present
declarations and selector names as nonzero while `drainWith`, `Drain.Policy`, `Drain.Report`,
`LeanIn.Runtime.Drain`, `gate :`, `DR7`, `DR8`, `drainDR7` and `drainDR8` remain `0`.

### Equivalent-exposure check

No base public Service verb combines a Drain admission gate, accepted-item counting, an explicit timeout/cancel
policy, and a counted close report:

- `LeanIn.Async.Service.drain` at `LeanIn/Async/Service.lean:1015` closes the accepted channel and waits the
  `WaitGroup`, returns `Task.Async Unit`, takes no `Drain.Policy` and returns no `Drain.Report`.
- `Service.accept` at `LeanIn/Async/Service.lean:992` delegates to `acceptWith`, which has no `Drain` admission
  gate; the base `Service` has no drain gate field.
- `Entry.cancel` at `LeanIn/Async/Service.lean:672` is a per-entry cancellation call returning `IO Bool`; it
  has no admission/timeout drain policy or counted report.
- `LocalService.drain` at `LeanIn/Async/Service.lean:1087` only delegates to `Service.drain`.
- `LeanIn.Runtime.Drain` exists at this revision (the control probe resolves `LeanIn.Runtime.Drain.close`) as
  the generic combinator, but no Service path uses it: `drainWith`, `Drain.Policy`, `Drain.Report`,
  `LeanIn.Runtime.Drain` and `gate :` all return `0` hits in base `LeanIn/Async/Service.lean`.

No reconstructed cut is used.

## Mock shape common to DR7–DR8

No network service, socket, live clock, language model or external filesystem is reached. Each invocation
runs on a fresh single-carrier executor `Sched.Executor.new LeanIn.Task.Item 256 1` with a fresh
`Runtime.HarnessClock` and `Runtime.runVirtual hc e program`; DR7's handler is a compiled `async def` wrapped
by `Handler.machine`, DR8's handler completes immediately and its publication parks on a scripted task gate.
Determinism is by `IO.Promise` gates, channel-marker fences and mutex logs, not elapsed time. Each scenario
prints one exact record; a setup failure prints a `setupError` marker and exits `2`.

## DR7 — Service timeout drain cancels a stop-aware running handler beside a completed request

**Actor.** Public caller driving `LeanIn.Runtime.Drain` through `LeanIn.Async.Service.Service.drainWith` on a
fresh single-carrier executor and fresh `HarnessClock`.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR7` → `lake exe controls
--drain-combinator DR7`. Public operations only: `Service.new`, `Service.accept`, `Service.drainWith`,
`Service.Entry.cancel` (via the service's Drain cancel action), `Service.outstanding`, `Handler.machine`,
`HarnessClock`/`runVirtual`, `Runtime.Leaf.awaitPromiseE`, `IO.Promise` gates.

**Given.** Fresh executor/clock; mutex `published` (`List Nat`), `faults` (`List String`), `heldPostSteps`,
`heldRetired`; `IO.Promise` gates `fastPublished`, `heldStarted`, `heldRetiredPromise`; `publish` appends
result and resolves `fastPublished` for 101; handler completion wrapper calls `shellDone.done v` then for
payload 2 sets `heldRetired=true` and resolves `heldRetiredPromise`; compiled handler body for payload 1
returns 101, for payload 2 resolves `heldStarted`, awaits `stop` via `awaitOp`, increments `heldPostSteps`,
returns 202; service capacity 4; program accepts 1 and 2, awaits `fastPublished` and `heldStarted`, spawns
marker then `drainWith svc (.cancelAfter clock 10)` child, waits gate, reads `HarnessClock.pending`, advances
clock, reads `HarnessClock.now`, awaits close report, awaits `heldRetiredPromise`, reads
post-steps/retired/published/faults/outstanding.

**When.** Single record `record:draincombinator|case=DR7|` with fields in order: `timerArmed`, `advanced`,
`clockNow`, `heldPostSteps`, `heldRetired`, `published`, `outstanding`, `faults`, `kind`, `accepted`,
`settled`, `cancelRequested`, `cancelFailures`.

**Then.** `timerArmed=yes`, `advanced=yes`, `clockNow=10000000` (10 ms harness nanoseconds), `heldPostSteps=1`
(the stopped handler resumed and ran its post-await step, proving the stop handle resolved and the handler
actually retired), `heldRetired=yes`, `published=[101]` (only the completed request published; the cancelled
entry's later 202 was dropped), `outstanding=0`, `faults=0`, `kind=timedOut`, `accepted=2`, `settled=2`,
`cancelRequested=1`, `cancelFailures=0`. The `published=[101]` absence of 202 is controlled by the completed
request's own `101` in the same log and by `heldRetired=yes`/`heldPostSteps=1`.

**Why.** A timeout drain must cancel a running stop-aware handler once, let its stop handle resolve and the
handler retire, wait for counted settlement, drop its late result without publication, and leave the already
completed request published exactly once with no faults or outstanding units.

**Reachability / Base observation.** `new surface` at `31ad2b35`; shared absence evidence,
detector-validity controls and equivalent-exposure check above. No red to reconstruct.

## DR8 — Service timeout drain waits for an uncancellable publication

**Actor.** Public caller driving `Service.drainWith` on a fresh single-carrier executor and fresh
`HarnessClock` with a handler that completes and a publication held at a scripted gate.

**Boundary.** `nix develop -c bash tests/drain-combinator-contract.sh DR8` → `lake exe controls
--drain-combinator DR8`. Public operations only: `Service.new`, `Service.accept`, `Service.drainWith`,
`Service.Entry.cancel`, `Service.outstanding`, `Handler.machine`, `HarnessClock`/`runVirtual`,
`Runtime.Leaf.awaitPromiseE`, task/`IO.Promise` gates.

**Given.** Fresh executor/clock; mutex `published` (`List Nat`), `faults` (`List String`), `handlerCompleted`,
`pubStartedRef`; promise gate `pubStarted`; task gate `pubGate`; handler sets `handlerCompleted=true` and calls
`shellDone.done 808`; publication sets `pubStartedRef=true`, resolves `pubStarted`, awaits `pubGate`, then
appends result; service capacity 4; program accepts 8, awaits `pubStarted`, reads handlerCompleted/pubStartedRef,
spawns marker then `drainWith svc (.cancelAfter clock 10)` child, waits gate, reads `HarnessClock.pending`,
advances clock, reads `HarnessClock.now`, reads close handle cell pending, calls `Service.Entry.cancel svc entry`
(records bool), reads `published`, resolves `pubGate` through shared push, awaits close report, reads
published/outstanding/faults.

**When.** Single record `record:draincombinator|case=DR8|` with fields in order: `timerArmed`, `advanced`,
`clockNow`, `handlerCompleted`, `pubStarted`, `closeBeforeRelease`, `entryCancelResult`,
`publishedBeforeRelease`, `published`, `outstanding`, `faults`, `kind`, `accepted`, `settled`,
`cancelRequested`, `cancelFailures`.

**Then.** `timerArmed=yes`, `advanced=yes`, `clockNow=10000000`; `handlerCompleted=yes`, `pubStarted=yes` (the
publication really started and was the uncancellable phase); `closeBeforeRelease=yes` (drain did not return
while the publication was held); `entryCancelResult=no` (a direct `Entry.cancel` refused in `.publishing`,
matching the timeout's failed cancellation); `publishedBeforeRelease=[]` (the affirmative control is
`published=[808]` after release); after release `published=[808]`, `outstanding=0`, `faults=0`,
`kind=timedOut`, `accepted=1`, `settled=1`, `cancelRequested=1`, `cancelFailures=0`. The single cancel
request and `closeBeforeRelease=yes` bind that the timeout requested cancellation without withdrawing or
losing the accepted entry, and the report returns only after its real settlement.

**Why.** A timeout drain must request cancellation once of a running or publishing entry, keep waiting for an
already-publishing answer it cannot withdraw, publish that answer exactly once after release, count the entry's
settlement, and return the `.timedOut` report with no faults or outstanding units.

**Reachability / Base observation.** `new surface` at `31ad2b35`; shared base observation above. No red to
reconstruct.

## Limits

- No scenario uses a live clock, real sleep, wall-clock assertion, network service, socket, language model or
  external filesystem. Timed scenarios use only the supplied `HarnessClock`; bounds are scheduling-round
  markers and promise/channel fences, not latency measurements.
- Cancellation is cooperative and first-wins: a registered cancel action may settle its ticket outside the
  lock; a throwing action is counted in `cancelFailures` without settling the ticket or aborting close, and
  close keeps waiting until every accepted ticket settles. `Drain` does not own `ParkedLane` state; the
  composition callers own the waiter that maps each parked ticket outcome to one Drain ticket settlement.
- `Drain.close` is first-wins and idempotent across policies; repeated calls await and return the same
  report. The timeout path arms and retires a timer through the supplied clock; DR2's affirmative timer fields
  distinguish retirement from an unarmed timer.
- The fixture runs under an external watchdog (`DRAIN_COMBINATOR_WATCHDOG`, default 1800 s) that only bounds
  a hang and turns it into a setup failure; it is not a check result.
- The shell fixture carries none of the census marker patterns and is measured under DC1 with the rest of
  `tests/*.sh`.
- DR7 and DR8 use only public `Service` operations and the supplied `HarnessClock`; handler cancellation is
  cooperative through the entry stop handle, and a publication already in progress is uncancellable:
  `Entry.cancel` returns `false` while `.publishing`, so `cancelRequested` counts the timeout's request while
  `closeBeforeRelease=yes` and `published=[808]` bind that the accepted entry remains counted, awaited and
  published once after release.

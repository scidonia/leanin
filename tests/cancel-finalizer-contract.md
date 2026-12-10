# Cancellation-finalizer contract

Cancelling a task stops its body's steps and runs the task's registered finalizers exactly once as cleanup
work on the owner's route under a token of its own. The cancelled handle settles only after every counted
cleanup slot is accounted, and it settles with the caller's typed cancellation error. A finalizer's own
failure is reported on the separate cleanup-result channel and never replaces that cancellation error. A
cancellation that loses to a completion changes nothing: the completed value stays, and a later cancellation
opens no cleanup batch.

The task handle's original cell and the cleanup-result channel are separate observations. The original cell
carries the task's own outcome; the cleanup channel carries only the terminal published result of the
cancellation's counted cleanup batch. That channel's off-owner route is `Task.awaitCleanup`, with the
forwarding `PinnedTask.awaitCleanup`; both are public operations on the fixed tree
(`LeanIn/Task/Basic.lean:1174`, `LeanIn/Runtime/Net.lean:413`). Exact revision 43b (`43b1698`) does not yet
declare either, so a run at that revision that requires either accessor is prerequisite-blocked at setup
(exit `2`), not a behavior red. Scenarios whose remaining prerequisite is a cleanup-batch or control-path
capability the supported surface does not yet provide report a prerequisite (exit `2`) rather than passing
or failing. Neither accessor changes `Pinned.cancel`'s return type, and no caller/resumed-worker equality is
promised: delivery is cooperative and exactly once, with the waiter's cancellation token and route-table
context preserved.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/cancel-finalizer-contract.sh CF1
nix develop -c bash tests/cancel-finalizer-contract.sh CF2
nix develop -c bash tests/cancel-finalizer-contract.sh CF3
nix develop -c bash tests/cancel-finalizer-contract.sh CF4
nix develop -c bash tests/cancel-finalizer-contract.sh CF5
nix develop -c bash tests/cancel-finalizer-contract.sh CF6a
nix develop -c bash tests/cancel-finalizer-contract.sh CF6b
nix develop -c bash tests/cancel-finalizer-contract.sh CF6c
nix develop -c bash tests/cancel-finalizer-contract.sh CF7a
nix develop -c bash tests/cancel-finalizer-contract.sh CF7b
nix develop -c bash tests/cancel-finalizer-contract.sh CF8
nix develop -c bash tests/cancel-finalizer-contract.sh CF9a
nix develop -c bash tests/cancel-finalizer-contract.sh CF9b
nix develop -c bash tests/cancel-finalizer-contract.sh CF9c
nix develop -c bash tests/cancel-finalizer-contract.sh CF9d
nix develop -c bash tests/cancel-finalizer-contract.sh CF9e
nix develop -c bash tests/cancel-finalizer-contract.sh CF9f
nix develop -c bash tests/cancel-finalizer-contract.sh CF9g
nix develop -c bash tests/cancel-finalizer-contract.sh CF10
nix develop -c bash tests/cancel-finalizer-contract.sh CF-drain
```

The sole selector argument names the scenario; no argument selects `CF1`. The shell drives the public
`controls` executable in its `--cancel-finalizer` record mode, reads one structured `cf|` record, and asserts
from its named fields. No scenario reaches a network service, a language model or a live clock: the pinned
route is a local loopback connection, the child's clock never fires, and the finalizer gate is a mutex and
condition variable released by a dedicated thread.

Exit status: `0` the selected scenario and its own controls hold; `1` the selected scenario's own `Then` does
not hold; `2` a setup condition before the assertion — a missing public operation, a control that did not
run, an invocation that exceeded its watchdog, or a prerequisite the scenario needs but the current public
surface does not provide. A record whose field list is not the one the scenario names fails its own `Then`.

Error-valued fields (`outcomeError`, `afterCancelError`) encode the full constructor tag and payload only for
the named `.userError` values as `userError:<message>`. The marker `-` means no named payload is represented
(including `.ok ()` and any other error constructor); the category fields (`outcome`, `afterCancel`) retain
the result category. `IO.Error` has no `Eq` instance, so these fields are compared by rendered text; this is
lossless for the fixed `.userError` values this contract supplies. Category and exact-payload assertions are
separate.

### Supported selectors at this base

Exactly five selectors run a behavioral case at this base: `CF1`, `CF2`, `CF3`, `CF9a` and `CF9f`. Every
other defined selector (`CF4`, `CF5`, `CF6a`-`CF6c`, `CF7a`, `CF7b`, `CF8`, `CF9b`-`CF9e`, `CF9g`, `CF10`,
`CF-drain`) reports the prerequisite it cannot satisfy and exits `2` before any assertion; an undefined
selector name is a setup error. `CF4`, `CF6a`-`CF6c`, `CF9b`-`CF9e` and `CF9g` need a receipt/batch or
cleanup-error control mode the supported surface does not provide, and `CF7a` needs a registration/take path
whose post-take registration is absent. A prerequisite exit is setup evidence, never behavioral evidence: the
blocked selector neither passes nor fails the case it names, and no blocked case is counted as covered.
`CF5`, `CF8` and `CF-drain` remain blocked before their public routes are complete (#86, #88, #87), and
`CF10` before a public pre-enqueue refusal trigger exists. `CF7b` is not supported yet: its adapted
public-observable case arrives with the F1 finalizer surface, and the unregister-ID criterion recorded below
is not the case that will be pinned.

### Exact-error check mode

`CF_ERROR_MODE` selects how the exact `outcomeError` field is checked. `full` is the default and the only
mode for fixed/WIP runs: the record carries the tagged field and the shell asserts its exact value. `base` is
only for the exact `43b1698` observation, whose record predates the field: the expected field list omits
`outcomeError` and the shell skips only that field's exact-value `Then`. Every count, category, ordering and
owner-route assertion is shared by both modes, so the pre-fix own-`Then` red is reached either way. The mode
changes CF1 and CF2 only; CF9f's `outcomeError` and `afterCancelError` are always required, because CF9f is
bound only to the WIP-with-accessor and fixed runs. An unknown mode value is a setup error (exit `2`).

```bash
CF_ERROR_MODE=full nix develop -c bash tests/cancel-finalizer-contract.sh CF1
CF_ERROR_MODE=base nix develop -c bash tests/cancel-finalizer-contract.sh CF1
CF_ERROR_MODE=full nix develop -c bash tests/cancel-finalizer-contract.sh CF2
CF_ERROR_MODE=base nix develop -c bash tests/cancel-finalizer-contract.sh CF2
```

## CF1 — a cancelled pinned body runs its finalizer once on the owner route

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF1`, which invokes
`lake exe controls --cancel-finalizer CF1`. The handler is admitted by `Runtime.serveGroupCarriers`, and the
child is started, cancelled and awaited through the public `Pinned.spawn`, `Pinned.finally`, `Pinned.cancel`
and `Pinned.await` operations.

**Given.** One pinned connection on a one-carrier executor; a child spawned on the connection's owner; its
body announces that it has started, increments `bodySteps`, parks on a clock whose timers never fire, and
would increment `bodySteps` again after the park; `Pinned.finally` holds the caller's finalizer, which records
its own thread and increments `finalizerCount`.

**When.** After the child announces its start, the handler calls `Pinned.cancel` with a fixed
`IO.Error.userError` and then awaits the child.

**Then.** In `full` mode there is exactly one `cf|case=CF1|` record, with exactly the fields `case`,
`finalizerCount`, `bodySteps`, `outcome`, `outcomeError`, `bodyTid`, `finalizerTid` and `sameThread`, in that
order and nonempty; in `base` mode the same record omits only `outcomeError`. `finalizerCount = 1`: the one
registered finalizer ran exactly once. `bodySteps = 1`: the body ran its first step and no later step ran
after the cancellation. `outcome = userError`: the handle settled with the caller's typed cancellation
error. `outcomeError = userError:cf: CF1 child cancelled` (required in `full` mode): the settled error's
constructor tag and complete payload, the exact caller-supplied message, asserted separately from the
category. `sameThread = yes` with `bodyTid = finalizerTid` and a nonzero `bodyTid`: the finalizer ran on the
connection owner's thread, the same thread the body step ran on. A finalizer that completes after the child's
body token was set is the public record that it did not run under the cancelled body's token; the fresh
token's identity is an implementation anchor, not a public field, and the record does not claim to read it.

**Expected own-Then failure.** Against the unfixed route the cancelled body's inline `Pinned.finally` is
abandoned: the record reports `finalizerCount=0`, `finalizerTid=0`, `sameThread=no`, with `bodySteps=1` and
`outcome=userError` unchanged. The own assertion on `finalizerCount` fails; `sameThread` would fail too, but
the count assertion is reached first. The setup and the cancellation path were reached, so the failure is not
a missing symbol or a malformed record. In `full` mode `outcomeError` carries the exact supplied payload; in
`base` mode the field is absent and its exact check is skipped, leaving the count red above unchanged. Its
fidelity is not itself red evidence.

**Why.** A cancelled computation's cleanup is externally visible work. If cancellation drops it, the
application's close/flush/unlock action never runs, and if it runs after the handle is already gone it races
the consumer that believes the resource is released.

## CF2 — a cancelled handle settles only after its gated finalizer finishes

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF2`, which invokes
`lake exe controls --cancel-finalizer CF2` and the same public pinned operations as CF1. The separate
CF-drain scenario covers public `Registry.drain` waiting through a cancelled handle's cell; it is
prerequisite-blocked at base and is not replaced by this scenario.

**Given.** The CF1 arrangement, with the registered finalizer gated: it parks through
`PinnedConn.awaitLeaf` and records its resume callback; a dedicated thread releases that callback once the
finalizer has entered, or returns without releasing it if the child settled first.

**When.** The handler cancels the started child and awaits the child's handle; the gate thread observes
either the finalizer entering or the child settling, and releases an entered finalizer exactly once.

**Then.** In `full` mode there is exactly one `cf|case=CF2|` record with exactly `case`, `finalizerCount`,
`cleanupBeforeSettle`, `outcome` and `outcomeError`; in `base` mode the same record omits only
`outcomeError`. `cleanupBeforeSettle = yes`: the finalizer had run to completion before the handler's await
returned. `finalizerCount = 1`. `outcome = userError`: the settled value is the caller's typed cancellation
error, not the cleanup result. `outcomeError` is `userError:cf: CF2 child cancelled` (required in `full`
mode), the exact supplied payload, asserted separately from the category. A child that settled with no
finalizer entry does not satisfy the ordering assertion.

**Expected own-Then failure.** Against the unfixed route the finalizer never enters and the child's cell is
resolved immediately by the cancellation: the record reports `cleanupBeforeSettle=no` and
`finalizerCount=0`, while `outcome=userError`. The ordering assertion fails at its own `Then`, after the
public cancellation path ran. In `full` mode `outcomeError` carries the exact supplied payload; in `base`
mode the field is absent and its exact check is skipped, leaving the ordering red above unchanged. Its
fidelity is not itself red evidence.

**Why.** Settlement is the consumer's signal that the resource is released. Resolving the cell before counted
cleanup runs makes a drain, a race winner's return, or an ordinary await report a release that has not
happened.

## CF3 — late cancellation after completion preserves the value

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF3`, which invokes
`lake exe controls --cancel-finalizer CF3`.

**Given.** A child spawned on the connection owner that returns the fixed value `7` and completes normally.

**When.** The handler awaits the child, calls `Pinned.cancel` with a fixed `IO.Error.userError`, yields one
owner-lane round so the queued cancellation runs, and awaits the child again.

**Then.** There is exactly one `cf|case=CF3|` record with exactly `case`, `before` and `afterCancel`.
`before = 7` and `afterCancel = value:7`: the already-completed value is unchanged, and the cancellation wrote
no cell value. A missing record, a second record, or a `userError` after the cancellation fails.

**Expected own-Then failure.** None on the unfixed behavior: the existing first-wins reservation and
`Join.resolveFirst?` already keep the completed value, so this scenario is base-compatible and its passage is
not red evidence. It remains a required coverage target; a qualifying deterministic cut that reaches this
public action, changes no other contract's outcome and makes this scenario's own value assertion fail is
needed before it can serve as a red.

**Why.** A completed task's value is the consumer's result; a later cancel must be a no-op rather than a
second writer of the cell.

## CF4 — cleanup failure is separate from the typed cancellation error

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF4`, which invokes
`lake exe controls --cancel-finalizer CF4` and observes the child's task outcome and only the
`PinnedTask.awaitCleanup` result from a non-owner caller.

**Given.** A started child with one registered finalizer that raises a fixed `IO.Error.userError` and
increments its count.

**When.** The handler cancels the child and awaits its handle; a separate caller awaits
`PinnedTask.awaitCleanup` on the same child.

**Then.** There is exactly one `cf|case=CF4|` record with `finalizerCount`, `cellOutcome`, `cleanupOutcome`
and `deliveries`. `finalizerCount = 1`; `cellOutcome = userError` with the caller's cancellation text;
`cleanupOutcome = userError` with the finalizer's own text, distinct from the cancellation text;
`deliveries = 1`. The cell is not replaced by the cleanup failure and the cleanup report is not lost.

**Prerequisite.** The cleanup-result accessors `Task.awaitCleanup` and forwarding
`PinnedTask.awaitCleanup` are public. The non-owner cleanup-error control mode this scenario drives is not
yet reachable through the supported control surface (tracked in #89), so the shell reports a setup error
(exit `2`); this is a prerequisite, not an assertion red.

**Why.** A failing close or flush is a diagnostic the caller must be able to obtain, but it must not become
the task's result: the task was cancelled with the caller's typed error, and keeping the two channels
distinct is what makes both true.

## CF5 — `Runtime.race` returns its winner without waiting for loser cleanup

**Actor.** A caller of the public `Runtime.race` operation.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF5`, which invokes
`lake exe controls --cancel-finalizer CF5`.

**Given.** A race between one already-ready task and one losing task whose body is parked and whose
registered finalizer is gated.

**When.** The caller invokes `Runtime.race`, observes the winner's returned value, then releases the losing
finalizer's gate and observes the loser's handle.

**Then.** There is exactly one record with `winner`, `winnerReturned`, `loserBeforeGate`, `loserAfterGate`,
`loserFinalizerCount` and `raceCleanupReported`. `winnerReturned = yes` before the gate release;
`loserBeforeGate = pending`; `loserAfterGate = cancelled` with the race value after the finalizer ran once;
`loserFinalizerCount = 1`; `raceCleanupReported = no`. The race neither waits for nor observes the loser's
cleanup outcome.

**Prerequisite.** A caller-facing finalizer registration on a plain raced `Task` handle remains absent
(tracked in #86); the only registration operation is pinned, and a `PinnedTask` exposes no `Task` handle to
race. The published cleanup channel is observable through the public cleanup accessors. The shell therefore
reports a setup error naming the absent operation rather than an assertion red.

**Why.** A race must return a ready value promptly; delaying the winner behind a loser's cleanup would turn a
selection into a wait. The loser's own consumer still learns when its cleanup finished.

## CF6a — the empty cancellation batch parks before its result exists

**Actor.** A non-owner caller awaiting `Task.awaitCleanup`.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF6a`, which invokes
`lake exe controls --cancel-finalizer CF6a`.

**Given.** A task whose cancellation claim has been won and whose cleanup batch has not yet been taken; no
finalizer is registered. A caller on another carrier has invoked `Task.awaitCleanup`.

**When.** The accessor is polled after the claim and before the batch take, and again after the batch take
and terminal publication.

**Then.** One record with `preTake`, `postTake`, `deliveries` and `sentinel`. `preTake = pending` with no
provisional `ok ()`; `postTake = ok`; `deliveries = 1`; `sentinel = after`. The accessor parks cooperatively,
and the sentinel queued behind it observes the published result only after the accessor resumed. An empty
batch has no immediate-latency guarantee: its settlement still travels the shared route.

**Prerequisite.** `Task.awaitCleanup` is public. The terminal cleanup publication this scenario observes is
not yet exposed by the supported control surface (tracked in #89); the shell reports a setup error (exit
`2`).

**Why.** `ok ()` means the cancellation's cleanup is finished. Returning it before the batch is taken, or
while an empty batch is still un-published, tells a caller that cleanup is done when the protocol has not yet
decided that.

## CF6b — a nonempty cancellation batch parks before its result exists

**Actor.** A non-owner caller awaiting `Task.awaitCleanup`.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF6b`, which invokes
`lake exe controls --cancel-finalizer CF6b`.

**Given.** A cancellation whose batch contains one registered finalizer parked at a deterministic gate, and
an off-owner accessor caller.

**When.** The accessor is polled after the cancellation claim and before the batch take, while the finalizer
is running, and after the gate is released and the batch is terminally published.

**Then.** One record with `preTake`, `running`, `terminal`, `deliveries`, `callerWorker` and `resumedWorker`.
`preTake = pending` and `running = pending` with no provisional result; `terminal` carries the batch's exact
first-failure/all-`ok` aggregate; `deliveries = 1`. `callerWorker` and `resumedWorker` are recorded
separately and are not asserted equal.

**Prerequisite.** The cleanup-result accessor is public. The published batch and the control path this
scenario drives are not yet exposed by the supported control surface (tracked in #89); the shell reports a
setup error (exit `2`).

**Why.** A recorded but unowned or running cleanup has no terminal result yet; publishing `ok ()` or a
provisional value there would let a consumer act on cleanup that can still fail.

## CF6c — no cancellation claim reports `ok ()` separately from the task outcome

**Actor.** A non-owner caller awaiting `Task.awaitCleanup`.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF6c`, which invokes
`lake exe controls --cancel-finalizer CF6c`.

**Given.** A live task with an ordinary finalizer parked at a deterministic gate, and no cancellation claim.

**When.** The accessor is awaited while the ordinary finalizer is parked, then the gate is released and the
task's own handle is awaited.

**Then.** One record with `liveCleanup`, `finalizerCount`, `taskOutcome` and `deliveries`.
`liveCleanup = ok`: the cleanup channel says `ok ()` because no cancellation cleanup has been published, and
that is not a cancellation result. `finalizerCount = 1`. `taskOutcome` is the ordinary finalizer's own
success or failure, not the cleanup channel's value. `deliveries = 1`.

**Prerequisite.** `Task.awaitCleanup` is public. The no-cancellation control path this scenario drives is
not yet exposed by the supported control surface (tracked in #89); the shell reports a setup error (exit
`2`).

**Why.** The cleanup channel belongs to cancellation. Returning its value as the ordinary task outcome, or
turning an ordinary finalizer's parked state into a cancellation report, conflates two lifetimes.

## CF7a — registration loss keeps a parked continuation counted

**Actor.** A caller forcing a cancellation-take against a registration that loses the take.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF7a`, which invokes
`lake exe controls --cancel-finalizer CF7a`.

**Given.** A cancellation batch already taken; a finalizer registration racing that take so it loses, with
its continuation parked at a deterministic gate.

**When.** The loser's parked continuation is released, and the cancelled handle and its cleanup accessor are
observed.

**Then.** One record with `accepted`, `finalizerCount`, `ownerRoute`, `freshTokenEffect`, `cellSettled` and
`cleanupSettled`. `accepted = yes`: the registration that lost the take is still counted.
`finalizerCount = 1`: its parked continuation completed exactly once. `ownerRoute = yes`: it ran on the
recorded owner route. `freshTokenEffect = yes`: it completed after the original body token was set, so it was
not dropped by that token. `cellSettled` and `cleanupSettled` are observed after the continuation completed.
A registration after settlement is refused and opens no slot.

**Prerequisite.** The cleanup accessor is public. The public registration/take surface and the control path
this scenario drives remain absent (tracked in #89); the current `Pinned.finally` registers inline with its
body rather than racing a take. The shell reports a setup error (exit `2`).

**Why.** A registration that loses ownership must still be cleaned up. Dropping it because the original
context token is set leaks the resource; running it under the original token is worse, because the token is
already cancelled.

## CF7b — an ordinary unregister that parks keeps its counted slot

**Actor.** A caller racing ordinary finalizer unregistration against cancellation.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF7b`, which invokes
`lake exe controls --cancel-finalizer CF7b`.

**Given.** An ordinary finalizer removed from the registry and started on the ordinary path, parked at a
deterministic gate; a cancellation arrives while it is parked.

**When.** The gate is released and the task handle and cleanup channel are observed.

**Then.** One record with `winner`, `finalizerCount`, `pendingAtCancel`, `cellOutcome` and
`cleanupOutcome`. `winner = ordinary`: exactly one path won ownership of the slot. `finalizerCount = 1`: the
parked finalizer completed once. `pendingAtCancel = 1`: its slot was counted when the cancellation arrived.
`cellOutcome = userError` with the cancellation text; `cleanupOutcome` carries the ordinary finalizer's own
outcome when cancellation adopted an unowned receipt, and is `ok` when the ordinary path retained it. It is
never a second copy of the cell result.

**Prerequisite.** The cleanup accessor is public. The registration/unregistration surface and the control
path this scenario drives remain absent (tracked in #89); the shell reports a setup error (exit `2`).

**Why.** An ordinary finalizer that is already running is work in flight. A cancellation that ignores its
counted slot settles too early; one that runs the same finalizer again duplicates an external side effect.

## CF8 — foreign cancellation preserves the pinned owner route

**Actor.** A caller cancelling a pinned child from a distinct timer/foreign route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF8`, which invokes
`lake exe controls --cancel-finalizer CF8`.

**Given.** A pinned connection owned by one worker; a child whose body and finalizer are registered on that
owner; a deterministic harness-clock timer or a distinct foreign worker that requests the cancellation.

**When.** The foreign route requests cancellation; the child's finalizer is gated, released, and the child's
handle and a shared-route cleanup waiter are observed.

**Then.** One record with `cancellerWorker`, `ownerWorker`, `initialItemWorker`, `continuationWorker`,
`finalizerCount`, `cellOutcome` and `waiterDelivered`. `cancellerWorker != ownerWorker`.
`initialItemWorker = ownerWorker` and `continuationWorker = ownerWorker`: the initial cleanup item and the
parked finalizer's continuation both ran on the captured owner route, not on the canceller's route.
`finalizerCount = 1`. `cellOutcome = userError`. `waiterDelivered = 1` through the shared/inject route, and
no caller-worker equality is asserted. The record does not infer the route from token equality or worker
coincidence.

**Prerequisite.** The cleanup accessor is public. A public foreign cancellation route for a pinned child
remains absent (tracked in #88); `Pinned.cancel` refuses a foreign step by design. The shell reports a setup
error (exit `2`).

**Why.** Cleanup touches owner-local state (sockets, close callbacks, connection delivery). Running it on the
thread that happened to request the cancellation breaks owner affinity for every later operation.

## CF9a — an ordinary completion reservation wins over a later cancellation

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9a`, which invokes
`lake exe controls --cancel-finalizer CF9a`.

**Given.** A child spawned on the owner that returns the fixed value `5`; a successful finalizer registered
through `Pinned.finally`.

**When.** The handler awaits the child, requests cancellation, yields one owner-lane round, and awaits the
child again.

**Then.** One record with `case`, `before`, `afterCancel` and `finalizerCount`. `before = 5`,
`afterCancel = value:5`, `finalizerCount = 1`. The completion claimed the cell before the cancellation, and
the cancellation is a no-op that opens no batch and clears nothing.

**Expected own-Then failure.** None on the unfixed behavior: ordinary completion already settles the token
before a later cancellation's reservation, so the value is preserved and the finalizer already runs once.
The scenario is base-compatible; its passage is not red evidence, and it remains required until a qualifying
deterministic cut reaches this public action, leaves the other contracts' outcomes unchanged, and fails this
scenario's own assertion.

**Why.** The first writer decision is the task's result lifetime. A cancellation that cannot claim must not
touch the value or the ordinary finalizer's outcome.

## CF9b — a cancellation claims before any receipt, and a later counted failure is reported

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9b`, which invokes
`lake exe controls --cancel-finalizer CF9b`.

**Given.** A cancellation claim that observes no recorded receipt, followed by a counted ordinary finalizer
that fails after the claim and before the batch take.

**When.** The finalizer's failure is recorded, the batch is taken, cleanup reaches terminal, and the cell and
cleanup channel are observed.

**Then.** One record with `claimReceipt`, `batchCaptured`, `cellOutcome`, `cleanupOutcome` and
`finalizerCount`. `claimReceipt = absent`; `batchCaptured = yes`: the later record is captured into the
batch's contribution ledger without retroactive adoption or consumption; `finalizerCount = 1`.
`cellOutcome = userError` with the cancellation text; `cleanupOutcome = userError` with the finalizer's own
text, included exactly once in the published aggregate. The task cell is not replaced.

**Prerequisite.** The cleanup accessor is public. The receipt/batch surface and the control path this
scenario drives remain absent (tracked in #89); the shell reports a setup error (exit `2`).

**Why.** A receipt that arrives after the claim is cleanup work, not a new task result. Capturing it in the
batch is what lets the cleanup channel report it without letting it overwrite the cancellation.

## CF9c — a cancellation claims before any receipt, and a later counted success is reported

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9c`, which invokes
`lake exe controls --cancel-finalizer CF9c`.

**Given.** The CF9b arrangement, with the later counted ordinary finalizer succeeding instead of failing.

**When.** The success is recorded, the batch is taken, cleanup reaches terminal, and the cell and cleanup
channel are observed.

**Then.** One record with `claimReceipt`, `batchCaptured`, `cellOutcome`, `cleanupOutcome` and
`finalizerCount`. `claimReceipt = absent`; `batchCaptured = yes`; `finalizerCount = 1`;
`cellOutcome = userError`; `cleanupOutcome = ok`. The success is a contribution to the terminal `ok`
aggregate and does not replace the cancellation cell.

**Prerequisite.** The cleanup accessor is public. The receipt/batch surface and the control path this
scenario drives remain absent (tracked in #89); the shell reports a setup error (exit `2`).

**Why.** The cleanup aggregate is the first failure or all-`ok` of the owner's contributions; a success after
the claim is included without becoming the task's result.

## CF9d — cancellation adopts an unowned failure

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9d`, which invokes
`lake exe controls --cancel-finalizer CF9d`.

**Given.** An ordinary finalizer that recorded an unowned failure before the cancellation claim, with the
outer root completion gated so the ordinary path cannot consume it first.

**When.** The cancellation claims and adopts the unowned receipt.

**Then.** One record with `receiptBefore`, `receiptAfter`, `cellOutcome`, `cleanupOutcome` and
`finalizerCount`. `receiptBefore = unowned`; `receiptAfter = ownedCancellation`; `finalizerCount = 1`;
`cellOutcome = userError` with the cancellation text; `cleanupOutcome = userError` with the recorded
failure, reported exactly once. An already-owned receipt is not adopted.

**Prerequisite.** The cleanup accessor is public. The receipt/adoption surface and the control path this
scenario drives remain absent (tracked in #89); the shell reports a setup error (exit `2`).

**Why.** Adoption at claim is what transfers responsibility for an already-recorded outcome without letting
the ordinary path also claim it and publish twice.

## CF9e — cancellation adopts an unowned success

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9e`, which invokes
`lake exe controls --cancel-finalizer CF9e`.

**Given.** The CF9d arrangement with an unowned success recorded before the claim.

**When.** The cancellation claims and adopts the unowned receipt.

**Then.** One record with `receiptBefore`, `receiptAfter`, `cellOutcome`, `cleanupOutcome` and
`finalizerCount`. `receiptBefore = unowned`; `receiptAfter = ownedCancellation`; `finalizerCount = 1`;
`cellOutcome = userError`; `cleanupOutcome = ok`. The adopted success does not replace the cancellation.

**Prerequisite.** The cleanup accessor is public. The receipt/adoption surface and the control path this
scenario drives remain absent (tracked in #89); the shell reports a setup error (exit `2`).

**Why.** Ownership is the same for a success and a failure receipt; the cell result is decided by the claim,
not by the adopted cleanup outcome.

## CF9f — ordinary completion owns a failing finalizer and a late cancel changes nothing

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9f`, which invokes
`lake exe controls --cancel-finalizer CF9f`.

**Given.** A child whose body succeeds, whose `Pinned.finally` finalizer increments its own count and raises
a fixed `IO.Error.userError`.

**When.** The handler awaits the child (observing the finalizer's failure), requests a late cancellation,
yields one owner-lane round, awaits the child again, and reads the caller's public
`PinnedTask.awaitCleanup` result.

**Then.** One record with `case`, `finalizerCount`, `outcome`, `outcomeError`, `afterCancel`,
`afterCancelError` and `cleanupOutcome`. `finalizerCount = 1`: the failing finalizer ran once, not twice.
`outcome = userError` with the finalizer's failure: the ordinary completion claimed the cell, and the failure
is the task result. `outcomeError = userError:cf: CF9f finalizer failed`: the exact payload of that failure.
`afterCancel = userError`: the late cancellation is a no-op and preserves that result. `afterCancelError =
userError:cf: CF9f finalizer failed`: the exact payload of the preserved result, asserted separately from
`outcomeError` even though both name the same finalizer failure. `cleanupOutcome = ok`, derived by matching
the actual return of the caller's public `PinnedTask.awaitCleanup` — `.ok ()` to `ok`, an error constructor
to its own kind — and asserted separately from the cell's `outcome` and `afterCancel`: the ordinary
completion claimed the task, so no cancellation cleanup batch was published and the cleanup channel holds no
report of the finalizer's failure.

**Expected own-Then failure.** Against the unfixed success path, `Pinned.finally` runs the finalizer, and when
the finalizer raises it catches the failure and runs the same finalizer again: the record reports
`finalizerCount=2` with `outcome=userError` and `afterCancel=userError`. The own count assertion fails at
`finalizerCount=2`; the late-cancellation observation is unchanged and is not the red. The two error fields
carry the exact supplied payload on both revisions; their fidelity is not itself red evidence. This case
requires the public `PinnedTask.awaitCleanup` accessor.

**Why.** A finalizer that fails is still one execution. Re-running it on the way out repeats an external
side effect (a second close, a second unlock), which is exactly the defect the exact-once contract forbids.

## CF9g — a nested unowned adoption publishes no duplicate

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9g`, which invokes
`lake exe controls --cancel-finalizer CF9g`.

**Given.** A cancellation adopts an inner finalizer's unowned outcome while an outer finalizer is still
running and owns a later contribution.

**When.** The outer finalizer completes and the batch is terminally published.

**Then.** One record with `receiptStates`, `publications`, `cleanupOutcome` and `finalizerCount`.
`receiptStates` shows the inner receipt `ownedCancellation` and the outer contribution unowned-then-included;
`publications = 1`: the batch has one owner and one publication. `cleanupOutcome` is the exact first-failure
or all-`ok` aggregate of both contributions; `finalizerCount = 2`. No continuation or callback is itself a
publication.

**Prerequisite.** The cleanup accessor is public. The receipt/continuation surface and the control path this
scenario drives remain absent (tracked in #89); the shell reports a setup error (exit `2`).

**Why.** Nested callbacks can record outcomes after the claim. The batch owner is the only publisher, and
including a late contribution must not create a second publication or retroactively consume a receipt.

## CF10 — a synchronous dispatch refusal accounts one slot, not a hook start

**Conditional.** This scenario is required only if a real public operation exposes a synchronous
pre-enqueue refusal or throw after a cleanup slot is counted. The current public surface does not, so the
selector reports a setup error and the implementation evidence is the source review of the one shared
accounted-dispatch helper and both of its call sites (`runCleanupBatch` and ordinary
`unregisterCleanup = some complete`). No test-only seam is added.

If a public trigger is later supplied, the record must show: the refusal becomes the cleanup failure outcome;
the slot is accounted or released exactly once; accessors wake; a successfully delivered hook started at most
once; and a callback that runs and whose dispatch then throws is counted once.

## CF-drain — `Registry.drain` waits through the cancelled handle's cell

**Actor.** A caller of the public `Registry.drain` operation.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF-drain`, which invokes
`lake exe controls --cancel-finalizer CF-drain`.

**Given.** A handler handle added to a `Task.Registry`, whose computation carries one registered finalizer
parked at a deterministic gate, and a cancellation of that handle.

**When.** `Registry.drain` is invoked while the finalizer is parked; the gate is released; drain returns.

**Then.** One record with `drainReturned`, `finalizerCount`, `cellSettled` and `carrierBlocked`.
`drainReturned = after`: drain returns only after the finalizer completed and the handle's cell settled with
the typed cancellation error. `finalizerCount = 1`. `cellSettled = yes`. `carrierBlocked = no`: the owner
route made progress while drain awaited the cell; drain awaited outside the registry lock and did not block
the carrier.

**Prerequisite.** The cleanup accessor is public. A public finalizer registration on a handle that can be
added to a `Task.Registry` remains absent (tracked in #87), and the `CF-drain` Control dispatch/mode this
scenario drives is unsupported (tracked in #89); a pinned child's handle is private and a plain task has no
caller-facing registration. The shell reports a setup error
(exit `2`). The scope-teardown `tests/drain-deadline.sh` and `SC15`'s no-finalizer case are not substitutes.

**Why.** Drain is the server's shutdown barrier. If it returns before a cancelled handler's cleanup completes,
the loop closes resources the cleanup is still using; if it blocks the carrier waiting, the cleanup that must
run on that carrier can never progress.

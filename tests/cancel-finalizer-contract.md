# Cancellation-finalizer contract

Cancelling a task stops its body's steps and runs the task's registered finalizers exactly once as cleanup work on the owner's route under a token of its own. The cancelled handle settles only after every counted cleanup slot is accounted, and it settles with the caller's typed cancellation error. A finalizer's own failure is reported on the separate cleanup-result channel and never replaces that cancellation error. A cancellation that loses to a completion changes nothing: the completed value stays, and a later cancellation opens no cleanup batch.

The task handle's original cell and the cleanup-result channel are separate observations. The original cell carries the task's own outcome; the cleanup channel carries only the terminal published result of the cancellation's counted cleanup batch. That channel's off-owner route is `Task.awaitCleanup`, with the forwarding `PinnedTask.awaitCleanup`; both are public operations on the fixed tree (`LeanIn/Task/Basic.lean:1174`, `LeanIn/Runtime/Net.lean:413`). Exact revision 43b (`43b1698`) does not yet declare either, so a run at that revision that requires either accessor is prerequisite-blocked at setup (exit `2`), not a behavior red. Scenarios whose named observation is narrowed because the supported surface provides no public operation or suspension seam for it report a setup exit (`2`) rather than passing or failing. Neither accessor changes `Pinned.cancel`'s return type, and no caller/resumed-worker equality is promised: delivery is cooperative and exactly once, with the waiter's cancellation token and route-table context preserved.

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
nix develop -c bash tests/cancel-finalizer-contract.sh CF11
nix develop -c bash tests/cancel-finalizer-contract.sh CF12
```

The sole selector argument names the scenario; no argument selects `CF1`. The shell drives the public `controls` executable in its `--cancel-finalizer` record mode, reads one structured `cf|` record, and asserts from its named fields. No scenario reaches a network service, a language model or a live clock. The original pinned-route cases use a local loopback connection and a child clock that never fires, and their finalizer gate is a mutex and condition variable released by a dedicated thread. The newer `Task.Async` cases — `CF5`, `CF-drain`, `CF7b`, `CF11` and `CF12` — use no pinned route: their readiness and finalizer gates are `Task.Sync.Channel` signals and ordinary `Task.Async.await` delivery, none of them waits on a live clock, and none reaches a network service.

Exit status: `0` the selected scenario and its own controls hold; `1` the selected scenario's own `Then` does not hold; `2` a setup condition before the assertion — a missing public operation, a control that did not run, an invocation that exceeded its watchdog, or a prerequisite the scenario needs but the current public surface does not provide. A record whose field list is not the one the scenario names fails its own `Then`.

Error-valued fields (`outcomeError`, `afterCancelError`) encode the full constructor tag and payload only for the named `.userError` values as `userError:<message>`. The marker `-` means no named payload is represented (including `.ok ()` and any other error constructor); the category fields (`outcome`, `afterCancel`) retain the result category. `IO.Error` has no `Eq` instance, so these fields are compared by rendered text; this is lossless for the fixed `.userError` values this contract supplies. Category and exact-payload assertions are separate.

### Supported selectors at this base

Exactly sixteen selectors run a behavioral case at this base: `CF1`, `CF2`, `CF3`, `CF4`, `CF5`, `CF6b`, `CF6c`, `CF7a`, `CF7b`, `CF9a`, `CF9b`, `CF9c`, `CF9f`, `CF-drain`, `CF11` and `CF12`. Every other defined selector exits `2` before any assertion on this base, and an undefined selector name is a setup error. On the finalizer-inert cut, `CF5`, `CF-drain`, `CF7b` and `CF11` exercise their finalizer-inert cut expectation, and `CF12` is fixed-tree only with no pre-fix assertion red.

The remaining blocked selectors are the four narrowed ids — `CF6a`, `CF9d`, `CF9e` and `CF9g` — whose named observations need a public suspension or registration seam the supported surface does not provide; `CF8`, whose control mode and foreign-route witness remain unsupported (#89) even though the same-executor non-owner `cancelShared` exists; and `CF10`, which lacks a public pre-enqueue refusal trigger. A blocked selector exits `2` before any assertion and is setup evidence, never behavioral evidence: it neither passes nor fails the case it names, and no blocked case is counted as covered.

### Exact-error check mode

`CF_ERROR_MODE` selects how the exact `outcomeError` field is checked. `full` is the default and the only mode for fixed/WIP runs: the record carries the tagged field and the shell asserts its exact value. `base` is only for the exact `43b1698` observation, whose record predates the field: the expected field list omits `outcomeError` and the shell skips only that field's exact-value `Then`. Every count, category, ordering and owner-route assertion is shared by both modes, so the pre-fix own-`Then` red is reached either way. The mode changes CF1 and CF2 only; CF9f's `outcomeError` and `afterCancelError` are always required, because CF9f is bound only to the WIP-with-accessor and fixed runs. An unknown mode value is a setup error (exit `2`).

```bash
CF_ERROR_MODE=full nix develop -c bash tests/cancel-finalizer-contract.sh CF1
CF_ERROR_MODE=base nix develop -c bash tests/cancel-finalizer-contract.sh CF1
CF_ERROR_MODE=full nix develop -c bash tests/cancel-finalizer-contract.sh CF2
CF_ERROR_MODE=base nix develop -c bash tests/cancel-finalizer-contract.sh CF2
```

## CF1 — a cancelled pinned body runs its finalizer once on the owner route

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF1`, which invokes `lake exe controls --cancel-finalizer CF1`. The handler is admitted by `Runtime.serveGroupCarriers`, and the child is started, cancelled and awaited through the public `Pinned.spawn`, `Pinned.finally`, `Pinned.cancel` and `Pinned.await` operations.

**Given.** One pinned connection on a one-carrier executor; a child spawned on the connection's owner; its body increments `bodySteps`, announces that it has started, parks on a clock whose timers never fire, and would increment `bodySteps` again after the park; `Pinned.finally` holds the caller's finalizer, which records its own thread and increments `finalizerCount`.

**When.** After the child announces its start, the handler calls `Pinned.cancel` with a fixed `IO.Error.userError` and then awaits the child.

**Then.** In `full` mode there is exactly one `cf|case=CF1|` record, with exactly the fields `case`, `finalizerCount`, `bodySteps`, `outcome`, `outcomeError`, `bodyTid`, `finalizerTid` and `sameThread`, in that order and nonempty; in `base` mode the same record omits only `outcomeError`. `finalizerCount = 1`: the one registered finalizer ran exactly once. `bodySteps = 1`: the body ran its first step before the start announcement that gates the parent's cancellation, so the cancellation cannot precede it, and no later step ran after the cancellation. `outcome = userError`: the handle settled with the caller's typed cancellation error. `outcomeError = userError:cf: CF1 child cancelled` (required in `full` mode): the settled error's constructor tag and complete payload, the exact caller-supplied message, asserted separately from the category. `sameThread = yes` with `bodyTid = finalizerTid` and a nonzero `bodyTid`: the finalizer ran on the connection owner's thread, the same thread the body step ran on. A finalizer that completes after the child's body token was set is the public record that it did not run under the cancelled body's token; the fresh token's identity is an implementation anchor, not a public field, and the record does not claim to read it.

**Expected own-Then failure.** Against the unfixed route the cancelled body's inline `Pinned.finally` is abandoned: the record reports `finalizerCount=0`, `finalizerTid=0`, `sameThread=no`, with `bodySteps=1` and `outcome=userError` unchanged. The own assertion on `finalizerCount` fails; `sameThread` would fail too, but the count assertion is reached first. The setup and the cancellation path were reached, so the failure is not a missing symbol or a malformed record. In `full` mode `outcomeError` carries the exact supplied payload; in `base` mode the field is absent and its exact check is skipped, leaving the count red above unchanged. Its fidelity is not itself red evidence.

**Why.** A cancelled computation's cleanup is externally visible work. If cancellation drops it, the application's close/flush/unlock action never runs, and if it runs after the handle is already gone it races the consumer that believes the resource is released.

**Disposition (#164).** The 0-step record that motivated #164 was a sequencing artifact of this scenario, not a runtime defect. The body announced its start before its first counted step: `cfSignalStart` resumes the parent's parked `PinnedConn.awaitLeaf` from inside the child's own leaf action, before the child publishes its next step item, so the parent's `Pinned.cancel` was enqueued ahead of the counted step and the cancellation stopped a step that had not yet run. In that record `bodySteps=0`, `bodyTid=0` and `sameThread=no` are one observation, not three: the counted step and the thread annotation live in the same leaf, and `sameThread` reads `no` whenever the annotation is still 0. The record was deterministic at both the `v0.14.0` base (`ee5be57`) and the current line, and the scenario's shape is unchanged across its history, so no commit fixed a behavior change; `finalizerCount=1` and the typed `userError` settlement held in every record observed at those revisions. The scenario now counts its first step before announcing its start, which makes `bodySteps=1`, a nonzero `bodyTid` and `sameThread=yes` reachable deterministically. The pre-fix detector fired on the 0-step record at both revisions (exit 1, `the child body ran 0 step(s)`), which is the assertion's affirmative evidence.

## CF2 — a cancelled handle settles only after its gated finalizer finishes

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF2`, which invokes `lake exe controls --cancel-finalizer CF2` and the same public pinned operations as CF1. The separate CF-drain scenario covers public `Registry.drain` waiting through a cancelled handle's settlement; it is not replaced by this scenario.

**Given.** The CF1 arrangement, with the registered finalizer gated: it parks through `PinnedConn.awaitLeaf` and records its resume callback; a dedicated thread releases that callback once the finalizer has entered, or returns without releasing it if the child settled first.

**When.** The handler cancels the started child and awaits the child's handle; the gate thread observes either the finalizer entering or the child settling, and releases an entered finalizer exactly once.

**Then.** In `full` mode there is exactly one `cf|case=CF2|` record with exactly `case`, `finalizerCount`, `cleanupBeforeSettle`, `outcome` and `outcomeError`; in `base` mode the same record omits only `outcomeError`. `cleanupBeforeSettle = yes`: the finalizer had run to completion before the handler's await returned. `finalizerCount = 1`. `outcome = userError`: the settled value is the caller's typed cancellation error, not the cleanup result. `outcomeError` is `userError:cf: CF2 child cancelled` (required in `full` mode), the exact supplied payload, asserted separately from the category. A child that settled with no finalizer entry does not satisfy the ordering assertion.

**Expected own-Then failure.** Against the unfixed route the finalizer never enters and the child's cell is resolved immediately by the cancellation: the record reports `cleanupBeforeSettle=no` and `finalizerCount=0`, while `outcome=userError`. The ordering assertion fails at its own `Then`, after the public cancellation path ran. In `full` mode `outcomeError` carries the exact supplied payload; in `base` mode the field is absent and its exact check is skipped, leaving the ordering red above unchanged. Its fidelity is not itself red evidence.

**Why.** Settlement is the consumer's signal that the resource is released. Resolving the cell before counted cleanup runs makes a drain, a race winner's return, or an ordinary await report a release that has not happened.

## CF3 — late cancellation after completion preserves the value

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF3`, which invokes `lake exe controls --cancel-finalizer CF3`.

**Given.** A child spawned on the connection owner that returns the fixed value `7` and completes normally.

**When.** The handler awaits the child, calls `Pinned.cancel` with a fixed `IO.Error.userError`, yields one owner-lane round so the queued cancellation runs, and awaits the child again.

**Then.** There is exactly one `cf|case=CF3|` record with exactly `case`, `before` and `afterCancel`. `before = 7` and `afterCancel = value:7`: the already-completed value is unchanged, and the cancellation wrote no cell value. A missing record, a second record, or a `userError` after the cancellation fails.

**Expected own-Then failure.** None on the unfixed behavior: the existing first-wins reservation and `Join.resolveFirst?` already keep the completed value, so this scenario is base-compatible and its passage is not red evidence. It remains a required coverage target; a qualifying deterministic cut that reaches this public action, changes no other contract's outcome and makes this scenario's own value assertion fail is needed before it can serve as a red.

**Why.** A completed task's value is the consumer's result; a later cancel must be a no-op rather than a second writer of the cell.

## CF4 — cleanup failure is separate from the typed cancellation error

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF4`, which invokes `lake exe controls --cancel-finalizer CF4` and observes the child's task outcome and only the `PinnedTask.awaitCleanup` result from a non-owner caller.

**Given.** A started child with one registered finalizer that raises the fixed `IO.Error.userError "cf: CF4 finalizer failed"` and increments its count.

**When.** The handler cancels the child with the fixed `IO.Error.userError "cf: CF4 child cancelled"` and awaits its handle; after the handle settles, a separate shared-route caller awaits `PinnedTask.awaitCleanup` on the same child.

**Then.** There is exactly one `cf|case=CF4|` record with exactly the fields `case`, `finalizerCount`, `cellOutcome`, `cellError`, `cleanupOutcome`, `cleanupError` and `deliveries`, in that order and nonempty. `finalizerCount = 1`. `cellOutcome = userError` with `cellError = userError:cf: CF4 child cancelled`: the cell carries the caller's typed cancellation error. `cleanupOutcome = userError` with `cleanupError = userError:cf: CF4 finalizer failed`: the cleanup channel carries the finalizer's own error, distinct from the cancellation text, asserted separately from the category. `deliveries = 1`. The cell is not replaced by the cleanup failure and the cleanup report is not lost.

**Why.** A failing close or flush is a diagnostic the caller must be able to obtain, but it must not become the task's result: the task was cancelled with the caller's typed error, and keeping the two channels distinct is what makes both true.

## CF5 — `Runtime.Leaf.race` returns its winner without waiting for loser cleanup

**Actor.** A caller of the public `Runtime.Leaf.race` operation.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF5`, which invokes `lake exe controls --cancel-finalizer CF5`.

**Given.** Two same-typed `Nat` tasks under `Runtime.Leaf.race`: the first is already ready and yields the fixed value `17`; the second is produced by `Async.spawn (Async.finally body gatedFin)`, whose body signals a deterministic start channel and then parks, and whose finalizer `gatedFin` parks at a deterministic gate when it runs. On the fixed path the wrapper's first-step finalizer registration precedes the body, so the start signal also establishes that registration; on the finalizer-inert cut the wrapper's registration branch and fin start/enqueue are removed, so the finalizer never runs while the body still signals. `Runtime.Leaf.race` is invoked with the explicit typed cancellation argument `v = 29`.

**When.** The caller awaits the body's start signal, then invokes `Runtime.Leaf.race` with `v = 29` over the two `Nat` tasks and records the returned index and value. After the race has returned and cancelled the loser, the caller probes the losing handle with the public same-typed `Task.select loser enteredH`, where `enteredH` is a same-typed `Task Nat` resolved by the finalizer's entry signal with a fixed sentinel value. On the fixed path the entry observer wins because `gatedFin` has entered and parked while the loser is still unsettled; on the cut no entry occurs and the settled loser wins the select first. The probe waits for no event the cut cannot produce: on the fixed path the select resolves at finalizer entry, and the caller then releases the gate and awaits the loser.

**Then.** There is exactly one `cf|case=CF5|` record with exactly the fields `case`, `winnerIndex`, `winnerValue`, `raceValue`, `selectIndex`, `finEntry`, `loserValueAfterGate` and `loserFinalizerCount`, in that order and nonempty. `Runtime.Leaf.race`'s public result is the typed pair `(index, value)` only; the record adds no cleanup-result field and synthesises none. `selectIndex = 1` and `finEntry = yes` are the case's own ordering/entry `Then` and are asserted first: the fin-entry observer won while the losing handle was still unsettled under its gated finalizer, so the race had not forced the loser to settle before the finalizer was entered. `winnerIndex = 0` and `winnerValue = 17`: the race returned the ready first task — index `0` with its own value — before the gate release. `raceValue = 29`: the record carries the cancellation argument the scenario passed, so the loser's value is bound to it rather than to a retyped constant. After the release, the loser's await returns the scalar `loserValueAfterGate = 29`, exactly equal to `raceValue`. The parked loser body and `Runtime.Leaf.race`'s own cancellation are why that value is the cancellation's: `Runtime.Leaf.race` (`LeanIn/Runtime/Leaf.lean:397-407`) selects the winner, calls `cancel hooks t push v` for every other task, and returns only the `(index, value)` pair. `loserFinalizerCount = 1`: the loser's registered finalizer ran exactly once.

**Expected own-Then failure.** On the finalizer-inert cut the wrapper removes its registration branch and the fin start/enqueue, so the finalizer never runs and nothing holds the losing handle's settlement: the race cancels the loser with the race argument, and the settled loser wins the select first. The record reports `selectIndex = 0`, `finEntry = no` and `loserFinalizerCount = 0`, with `loserValueAfterGate = -` because the cut never awaits the loser; the winner-side fields (`winnerIndex = 0`, `winnerValue = 17`, `raceValue = 29`) hold on both trees, so they do not distinguish the cut. The contract's `selectIndex = 1` assertion is asserted first and fails immediately, before the gate is released and before the count is asserted. The cut must not await a fin entry that never occurs; a hang, a missing record, a setup error or a broken control is never this red.

**Why.** A race must return a ready value promptly; delaying the winner behind a loser's cleanup would turn a selection into a wait. The race's public result carries only `(index, value)` and no cleanup outcome; the loser's own handle reports its own result to its consumer.

## CF6a — the empty cancellation batch parks before its result exists

**Actor.** A non-owner caller awaiting `Task.awaitCleanup`.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF6a`, which invokes `lake exe controls --cancel-finalizer CF6a`.

**Given.** A task whose cancellation claim has been won and whose cleanup batch has not yet been taken; no finalizer is registered. A caller on another carrier has invoked `Task.awaitCleanup`.

**When.** The accessor is polled after the claim and before the batch take, and again after the batch take and terminal publication.

**Then.** One record with `preTake`, `postTake`, `deliveries` and `sentinel`. `preTake = pending` with no provisional `ok ()`; `postTake = ok`; `deliveries = 1`; `sentinel = after`. The accessor parks cooperatively, and the sentinel queued behind it observes the published result only after the accessor resumed. An empty batch has no immediate-latency guarantee: its settlement still travels the shared route.

**Narrowed.** The `preTake = pending` observation is not reachable through public operations: `Task.cancelCore` runs claim, pre-settlement, `markPhaseDone` and `takeCleanups` synchronously in one call (`LeanIn/Task/Basic.lean:1592-1603`), the pinned pre-settlement phase never parks (`LeanIn/Runtime/Leaf.lean:377-390` — observer drain and loop withdrawal only), and `takeCleanups` publishes an empty batch in the same chain (`LeanIn/Task/Basic.lean:927-940` → `publishIfTerminal` `LeanIn/Task/Basic.lean:914-925`). No public suspension point exists between claim and publication, so an off-owner poll in that window is a race rather than a deterministic observation; the parked-batch observation is covered by CF6b instead, and this selector remains a setup exit (`2`).

**Why.** `ok ()` means the cancellation's cleanup is finished. Returning it before the batch is taken, or while an empty batch is still un-published, tells a caller that cleanup is done when the protocol has not yet decided that.

## CF6b — a nonempty cancellation batch parks before its result exists

**Actor.** A non-owner caller awaiting `Task.awaitCleanup`.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF6b`, which invokes `lake exe controls --cancel-finalizer CF6b`.

**Given.** A started child with one registered finalizer that parks at a deterministic mutex/condvar gate when the cancellation batch dispatches it; on release it increments its count and raises the fixed `IO.Error.userError "cf: CF6b finalizer failed"`. A shared-route accessor caller awaits `PinnedTask.awaitCleanup` on the same child.

**When.** The handler cancels the child, waits for the finalizer to enter the gate, and invokes the cleanup accessor while the finalizer still holds its counted slot; the accessor parks until the gate is released once and the terminal batch aggregate is published.

**Then.** Exactly one `cf|case=CF6b|` record with exactly the fields `case`, `finEntered`, `cleanupOutcome`, `cleanupError`, `deliveries`, `callerWorker` and `resumedWorker`, in that order and nonempty. `finEntered = yes`: the finalizer entered its gate before the accessor was polled. `cleanupOutcome = userError` with `cleanupError = userError:cf: CF6b finalizer failed`, the batch's exact terminal aggregate. `deliveries = 1`: the parked accessor received the terminal result once. `callerWorker` and `resumedWorker` are the worker indices `Executor.metrics` reports at the accessor's call and delivery, recorded separately and not asserted equal.

**Why.** A recorded but unowned or running cleanup has no terminal result yet; publishing `ok ()` or a provisional value there would let a consumer act on cleanup that can still fail.

## CF6c — no cancellation claim reports `ok ()` separately from the task outcome

**Actor.** A non-owner caller awaiting `Task.awaitCleanup`.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF6c`, which invokes `lake exe controls --cancel-finalizer CF6c`.

**Given.** A live child whose body completes and whose one ordinary finalizer parks at a deterministic mutex/condvar gate and, on release, increments its count and succeeds. No cancellation claim exists.

**When.** The handler waits for the ordinary finalizer to enter the gate, awaits `PinnedTask.awaitCleanup` through the shared route while the finalizer is parked, then the gate is released once and the handler awaits the child's own handle.

**Then.** Exactly one `cf|case=CF6c|` record with exactly the fields `case`, `liveCleanup`, `finalizerCount`, `taskOutcome` and `deliveries`, in that order and nonempty. `liveCleanup = ok`: the cleanup channel says `ok ()` because no cancellation cleanup has been published, and that is not a cancellation result. `finalizerCount = 1`. `taskOutcome = ok`: the child settles with the ordinary finalizer's own success, not the cleanup channel's value. `deliveries = 1`.

**Why.** The cleanup channel belongs to cancellation. Returning its value as the ordinary task outcome, or turning an ordinary finalizer's parked state into a cancellation report, conflates two lifetimes.

## CF7a — a cleanup registration losing the cancellation batch take stays counted, parked, and routed

**Actor.** A caller of the public task cancellation API on an already-running task: a task handler runs on a fresh one-carrier metered executor; a dedicated non-carrier thread performs `Task.Task.cancel`; the registering handler step calls public `Task.Task.onCancel`; a separate spawned observation task awaits `Task.Task.awaitCleanup`.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF7a`, which invokes `lake exe controls --cancel-finalizer CF7a`. Public operations: `Task.Async.spawn`, `Task.Async.finally`, `Task.Task.cancel`, `Task.Task.onCancel`, `Task.Task.awaitCleanup`, `Task.Cancel.isSet`, `Task.Join.new`/`value?`/`resolveFirst?`, `Task.Async.await`, `Task.Async.resumeShared`, `Task.Sync.Channel` gates, and `Runtime.Time.never`; no `Cancel.registerCleanup`, no internal token state, no OwnerStop/Executor internals.

**Mock/fake shape.** Fresh one-carrier executor through `Runtime.run` (`cfRunTaskScript`), deterministic one-slot `Task.Sync.Channel` gates (`bodyStarted`, `baseEntered`, `baseGate`, `cleanupEntered`, `cleanupGate`, `cleanupDone`, `probeStarted`), one dedicated `IO.asTask` canceller thread, `Runtime.Time.never` as the handler body suspension, no live clock, no socket/network, no model.

**Given.** Handler `h` is `Async.spawn (Async.finally body baseFin)` where `body` signals `bodyStarted` then parks on `Runtime.Time.never`, and the pre-body `finally` finalizer signals `baseEntered`, waits on `baseGate`, then increments `baseFinals`. After `h` has started, the dedicated canceller thread records its tid and calls `Task.Task.cancel h sharedPush (.error (IO.userError "cf: CF7a child cancelled"))`; it then resolves `cancelDoneCell` so the driver waits for the cancellation call to return. Because the pre-body finalizer is parked at `baseGate`, the cancellation has claimed the token and taken its cleanup batch (its one counted slot is outstanding), so the handle remains unsettled.

**When.** On the driver's carrier step (recording `regTid`), the caller invokes `Task.Task.onCancel h cleanup`, where `cleanup` signals `cleanupEntered`, waits at `cleanupGate`, records its own tid, reads `Task.Cancel.isSet h.token` (the original body token), increments `onCancelFinals`, and signals `cleanupDone`. The driver waits for `cleanupEntered` to establish that the new cleanup's continuation is parked, spawns a probe task that signals `probeStarted` and awaits `Task.Task.awaitCleanup h`, and waits for `probeStarted`; it reads `Join.value? h.cell` (`cellBeforeRelease`) and `Join.value? probe.cell` (`cleanupBeforeRelease`). It then releases `cleanupGate`, waits for `cleanupDone`, releases `baseGate`, awaits the probe task, reads the probe outcome, reads `h.cell` again, attempts a second `Task.Task.onCancel h (...)` after settlement and reads `onCancelFinals` before/after to count its effect, and reads `baseFinals`. No separate cut or control phase is staged: `cleanupOutcome=ok` and `baseFinalizerCount=1` come from the same fixed-path run.

**Then.** Exactly one `cf|case=CF7a|` record with exactly these fields in order and nonempty: `case`, `accepted`, `finalizerCount`, `ownerRoute`, `freshTokenEffect`, `cellBeforeRelease`, `cleanupBeforeRelease`, `cellSettled`, `cleanupSettled`, `cellOutcome`, `cleanupOutcome`, `postSettlementAccepted`, `secondCleanupCount` and `baseFinalizerCount`. Any missing, repeated, extra or malformed record or field is a setup error (exit `2`), never an assertion result. Assertions:

- `accepted = yes`: the registration made after the cancellation batch was taken is accepted and remains counted (it loses the snapshot batch but is cancellation-owned and dispatched immediately).
- `finalizerCount = 1`: the cleanup registered through `Task.onCancel` completes exactly once (its parked continuation runs once; no second completion).
- `baseFinalizerCount = 1`: the pre-body `Async.finally` finalizer also runs once, proving the batch was already taken and held by a parked slot while the new registration arrived.
- `ownerRoute = yes`: the cleanup continuation's tid equals the registering step's `regTid` and differs from the dedicated canceller thread's tid (the cleanup ran on the registering step's recorded owner route, not on the cancelling thread).
- `freshTokenEffect = yes`: the original body token `h.token` was already set when the cleanup body ran (`Cancel.isSet h.token = true`), yet the cleanup's own steps executed (`finalizerCount = 1`), so it ran under a fresh cleanup token, not the cancelled body token.
- `cellBeforeRelease = pending` and `cleanupBeforeRelease = pending`: while the cleanup's continuation is parked, the cancelled handle's cell and the cleanup accessor's probe are both still unsettled (the counted slot holds settlement; the cleanup channel does not publish early).
- `cellSettled = yes` and `cleanupSettled = yes`: after releasing the cleanup gate and the base finalizer gate, the cell settles and the cleanup channel publishes.
- `cellOutcome = userError` and `cleanupOutcome = ok`: the handle keeps the caller's typed cancellation error; the cleanup channel carries the successful batch aggregate and never replaces the cancellation result.
- `postSettlementAccepted = no` and `secondCleanupCount = 0`: a `Task.onCancel` registration attempted after settlement is refused and opens no slot / runs no second cleanup.

**Reachability / Base observation — `new surface`.** At the pre-slice revision `93842f38edf1c2c6e8eb16341ee243bf9ac43600`, the intended external boundary — a public operation registering cleanup on an already-running task at a caller-chosen moment — is genuinely absent under any name; no assertion red exists and no cut or waiver is staged. The base observation records two separately named roles on the same detector:

- **Absence evidence (role 1).** The compile/`#check`/search detector refuses `LeanIn.Task.Task.onCancel` as an unknown identifier/name absent from `LeanIn/Task/Basic.lean` and every `Task`/`Pinned` public surface. The equivalent-exposure check over `Task`/`Pinned` public APIs finds no operation accepting an already-running task and a cleanup: only the pre-body wrappers `Async.finally`/`Pinned.finally` register in the wrapper's first step before the body, and `Cancel.registerCleanup` is raw-token plumbing taking a `start` closure with no fresh-token minting or captured route, not an equivalent public operation. The unmodified base shell `nix develop -c bash tests/cancel-finalizer-contract.sh CF7a` exits `2` through its `blocked CF7a` branch naming the missing public operation.
- **Detector-validity control (role 2).** On the same compile/`#check`/search detector, existing public `LeanIn.Task.Task.cancel`, `LeanIn.Task.Task.awaitCleanup` and `LeanIn.Task.Async.finally` resolve at base; on the same shell record/parser detector, existing supported selectors `CF4`, `CF9b`, `CF9c`, `CF9f` and `CF7b` run behavioral and green at base. One control is not used for both roles; the equivalent-exposure check is part of role 1.

**Expected failure at base.** None as a pre-fix assertion red by design (`new surface`): the boundary does not exist at base. A setup failure or blocked selector is not counted as a behavioral pass or red.

**Why.** A cleanup registration that arrives after the cancellation batch take must not fall into the gap between the closed gate and final publication: dropping it leaks the resource, running it under the cancelled body token skips its steps, running it on the cancelling thread breaks owner affinity, and publishing the cleanup result or handle before it completes misreports release. The scenario pins the counted late registration, fresh-token and route properties, and refusal after settlement at the public boundary.

## CF7b — a gated finalizer is entered while the wrapped handle is unsettled

**Actor.** A caller of public `Task.select` over a wrapped handle and a fin-entry observer.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF7b`, which invokes `lake exe controls --cancel-finalizer CF7b`.

**Given.** `h` is `Async.spawn (Async.finally body gatedFin)` over `Except IO.Error Nat`: the body announces its start and completes with `.ok 7`; `fin` signals `entered` and parks at a deterministic gate. `entered` is a same-typed `Task (Except IO.Error Nat)` resolved by that signal with the fixed sentinel `.ok 9`. On the fixed path the wrapper's first-step registration precedes the body, so the start announcement also establishes that registration; on the finalizer-inert cut the wrapper's registration branch and fin start/enqueue are removed, so the finalizer never runs while the body still announces its start. On the fixed path the wrapper awaits the gated finalizer before settling `h`; on the cut `h` settles un-gated with `.ok 7` and `entered` never resolves.

**When.** The caller evaluates `Task.select h entered` over the `Task (Except IO.Error Nat)` handles. On the fixed path the select resolves when `fin` enters; the caller then cancels `h` with `Except.error (IO.userError "cf: CF7b child cancelled")`, releases the finalizer gate, and awaits `h`.

**Then.** One record with `case`, `selectIndex`, `finEntry`, `handleBeforeRelease`, `finalizerCount`, `outcome` and `outcomeError`. Fixed path: `selectIndex = 1` and `finEntry = yes`: the select returned the fin-entry observer while `h` was not ready; `handleBeforeRelease = pending`; `finalizerCount = 1`; `outcome = userError` and `outcomeError = userError:cf: CF7b child cancelled`. The handle settles only after the counted cleanup completed. `selectIndex = 1` and `finEntry = yes` are the ordering/entry `Then`; the cancellation, once-only and settlement fields are asserted only after them.

**Expected own-Then failure.** On the finalizer-inert cut `fin` is never started, entered or enqueued, so the finalizer never runs, `entered` never resolves and the settled `h` wins the same select: the record reports `selectIndex = 0` and `finEntry = no`, and the contract's `selectIndex = 1` assertion fails immediately without awaiting an entry that cannot come. The cut does not cancel `h` and records `-` for the cancellation and cleanup fields it did not observe; it is not evidence for in-flight cancellation, once-only cleanup or delayed settlement, and those assertions belong only to the fixed path. A hang, in particular any wait for fin entry, a missing record, a setup error or a broken control is never this red.

**Why.** On the fixed path the wrapper enqueues its first-step registration before the user body runs, so once the body has announced its start a cancellation there can no longer miss a registered finalizer. On the finalizer-inert cut the body still announces its start but the wrapper removes its registration branch and fin start/enqueue, and the `h`-first select records the missing finalizer rather than a settlement held for cleanup. A select that returns the handle before the finalizer has even been entered shows that settlement was not held for cleanup; a select that returns the entry signal while the handle is unsettled is the public shape of that ordering.

## CF8 — foreign cancellation preserves the pinned owner route

**Actor.** A caller cancelling a pinned child from a distinct timer/foreign route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF8`, which invokes `lake exe controls --cancel-finalizer CF8`.

**Given.** A pinned connection owned by one worker; a child whose body and finalizer are registered on that owner; a deterministic harness-clock timer or a distinct foreign worker that requests the cancellation.

**When.** The foreign route requests cancellation; the child's finalizer is gated, released, and the child's handle and a shared-route cleanup waiter are observed.

**Then.** One record with `cancellerWorker`, `ownerWorker`, `initialItemWorker`, `continuationWorker`, `finalizerCount`, `cellOutcome` and `waiterDelivered`. `cancellerWorker != ownerWorker`. `initialItemWorker = ownerWorker` and `continuationWorker = ownerWorker`: the initial cleanup item and the parked finalizer's continuation both ran on the captured owner route, not on the canceller's route. `finalizerCount = 1`. `cellOutcome = userError`. `waiterDelivered = 1` through the shared/inject route, and no caller-worker equality is asserted. The record does not infer the route from token equality or worker coincidence.

**Prerequisite.** The cleanup accessor is public. The same-executor non-owner `Pinned.cancelShared` now exists, but the CF8 control mode and its foreign-route witness remain unsupported (tracked in #89), so the scenario cannot be driven through the supported control surface. The shell reports a setup error (exit `2`).

**Why.** Cleanup touches owner-local state (sockets, close callbacks, connection delivery). Running it on the thread that happened to request the cancellation breaks owner affinity for every later operation.

## CF9a — an ordinary completion reservation wins over a later cancellation

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9a`, which invokes `lake exe controls --cancel-finalizer CF9a`.

**Given.** A child spawned on the owner that returns the fixed value `5`; a successful finalizer registered through `Pinned.finally`.

**When.** The handler awaits the child, requests cancellation, yields one owner-lane round, and awaits the child again.

**Then.** One record with `case`, `before`, `afterCancel` and `finalizerCount`. `before = 5`, `afterCancel = value:5`, `finalizerCount = 1`. The completion claimed the cell before the cancellation, and the cancellation is a no-op that opens no batch and clears nothing.

**Expected own-Then failure.** None on the unfixed behavior: ordinary completion already settles the token before a later cancellation's reservation, so the value is preserved and the finalizer already runs once. The scenario is base-compatible; its passage is not red evidence, and it remains required until a qualifying deterministic cut reaches this public action, leaves the other contracts' outcomes unchanged, and fails this scenario's own assertion.

**Why.** The first writer decision is the task's result lifetime. A cancellation that cannot claim must not touch the value or the ordinary finalizer's outcome.

## CF9b — a cancellation claims before any receipt, and a later counted failure is reported

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9b`, which invokes `lake exe controls --cancel-finalizer CF9b`.

**Given.** A started child with one registered finalizer that the cancellation batch takes while its receipt is absent, parking at a deterministic mutex/condvar gate; on release it increments its count and raises the fixed `IO.Error.userError "cf: CF9b finalizer failed"`.

**When.** The handler cancels the child with the fixed `IO.Error.userError "cf: CF9b child cancelled"`, waits for the gated finalizer to enter, polls the shared-route cleanup accessor until it parks, releases the gate once, then awaits the child's cell and observes the cleanup channel after terminal publication.

**Then.** Exactly one `cf|case=CF9b|` record with exactly the fields `case`, `finalizerCount`, `cellOutcome`, `cellError`, `cleanupOutcome` and `cleanupError`, in that order and nonempty. `finalizerCount = 1`: the counted finalizer ran exactly once. `cellOutcome = userError` with `cellError = userError:cf: CF9b child cancelled`: the task cell keeps the cancellation payload and is not replaced. `cleanupOutcome = userError` with `cleanupError = userError:cf: CF9b finalizer failed`: the released failure is carried by the published aggregate exactly once.

**Why.** A receipt that arrives after the claim is cleanup work, not a new task result. Capturing it in the batch is what lets the cleanup channel report it without letting it overwrite the cancellation.

## CF9c — a cancellation claims before any receipt, and a later counted success is reported

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9c`, which invokes `lake exe controls --cancel-finalizer CF9c`.

**Given.** The CF9b arrangement, with the gated counted finalizer incrementing its count and succeeding after the gate is released.

**When.** The handler cancels the child with the fixed `IO.Error.userError "cf: CF9c child cancelled"`, waits for the gated finalizer to enter, polls the shared-route cleanup accessor until it parks, releases the gate once, then awaits the child's cell and observes the cleanup channel after terminal publication.

**Then.** Exactly one `cf|case=CF9c|` record with exactly the fields `case`, `finalizerCount`, `cellOutcome`, `cellError`, `cleanupOutcome` and `cleanupError`, in that order and nonempty. `finalizerCount = 1`. `cellOutcome = userError` with `cellError = userError:cf: CF9c child cancelled`: the cell keeps the cancellation payload. `cleanupOutcome = ok` and `cleanupError = -`: the succeeding contribution produces the terminal `ok` aggregate and does not replace the cancellation cell.

**Why.** The cleanup aggregate is the first failure or all-`ok` of the owner's contributions; a success after the claim is included without becoming the task's result.

## CF9d — cancellation adopts an unowned failure

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9d`, which invokes `lake exe controls --cancel-finalizer CF9d`.

**Given.** An ordinary finalizer that recorded an unowned failure before the cancellation claim, with the outer root completion gated so the ordinary path cannot consume it first.

**When.** The cancellation claims and adopts the unowned receipt.

**Then.** One record with `receiptBefore`, `receiptAfter`, `cellOutcome`, `cleanupOutcome` and `finalizerCount`. `receiptBefore = unowned`; `receiptAfter = ownedCancellation`; `finalizerCount = 1`; `cellOutcome = userError` with the cancellation text; `cleanupOutcome = userError` with the recorded failure, reported exactly once. An already-owned receipt is not adopted.

**Narrowed.** Adoption needs an unowned receipt recorded before the claim with the ordinary consumption gated. Receipts are recorded at an ordinary slot's completion (`LeanIn/Task/Basic.lean:628-633`) and consumed by the wrapper continuation's await/rethrow (`LeanIn/Task/Basic.lean:1834-1840`); `cancelCore` adopts synchronously at claim (`LeanIn/Task/Basic.lean:741-745`), and no public operation gates that window, so any cross-task staging is a race. The selector remains a setup exit (`2`).

**Why.** Adoption at claim is what transfers responsibility for an already-recorded outcome without letting the ordinary path also claim it and publish twice.

## CF9e — cancellation adopts an unowned success

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9e`, which invokes `lake exe controls --cancel-finalizer CF9e`.

**Given.** The CF9d arrangement with an unowned success recorded before the claim.

**When.** The cancellation claims and adopts the unowned receipt.

**Then.** One record with `receiptBefore`, `receiptAfter`, `cellOutcome`, `cleanupOutcome` and `finalizerCount`. `receiptBefore = unowned`; `receiptAfter = ownedCancellation`; `finalizerCount = 1`; `cellOutcome = userError`; `cleanupOutcome = ok`. The adopted success does not replace the cancellation.

**Narrowed.** The unowned success receipt is recorded and consumed in the same adoption window as CF9d (`LeanIn/Task/Basic.lean:628-633`, `LeanIn/Task/Basic.lean:1834-1840`, `LeanIn/Task/Basic.lean:741-745`). No public operation gates the ordinary consumption between recording the receipt before the claim and the synchronous adoption at claim, so any cross-task staging is a race. The selector remains a setup exit (`2`).

**Why.** Ownership is the same for a success and a failure receipt; the cell result is decided by the claim, not by the adopted cleanup outcome.

## CF9f — ordinary completion owns a failing finalizer and a late cancel changes nothing

**Actor.** A caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9f`, which invokes `lake exe controls --cancel-finalizer CF9f`.

**Given.** A child whose body succeeds, whose `Pinned.finally` finalizer increments its own count and raises a fixed `IO.Error.userError`.

**When.** The handler awaits the child (observing the finalizer's failure), requests a late cancellation, yields one owner-lane round, awaits the child again, and reads the caller's public `PinnedTask.awaitCleanup` result.

**Then.** One record with `case`, `finalizerCount`, `outcome`, `outcomeError`, `afterCancel`, `afterCancelError` and `cleanupOutcome`. `finalizerCount = 1`: the failing finalizer ran once, not twice. `outcome = userError` with the finalizer's failure: the ordinary completion claimed the cell, and the failure is the task result. `outcomeError = userError:cf: CF9f finalizer failed`: the exact payload of that failure. `afterCancel = userError`: the late cancellation is a no-op and preserves that result. `afterCancelError = userError:cf: CF9f finalizer failed`: the exact payload of the preserved result, asserted separately from `outcomeError` even though both name the same finalizer failure. `cleanupOutcome = ok`, derived by matching the actual return of the caller's public `PinnedTask.awaitCleanup` — `.ok ()` to `ok`, an error constructor to its own kind — and asserted separately from the cell's `outcome` and `afterCancel`: the ordinary completion claimed the task, so no cancellation cleanup batch was published and the cleanup channel holds no report of the finalizer's failure.

**Expected own-Then failure.** Against the unfixed success path, `Pinned.finally` runs the finalizer, and when the finalizer raises it catches the failure and runs the same finalizer again: the record reports `finalizerCount=2` with `outcome=userError` and `afterCancel=userError`. The own count assertion fails at `finalizerCount=2`; the late-cancellation observation is unchanged and is not the red. The two error fields carry the exact supplied payload on both revisions; their fidelity is not itself red evidence. This case requires the public `PinnedTask.awaitCleanup` accessor.

**Why.** A finalizer that fails is still one execution. Re-running it on the way out repeats an external side effect (a second close, a second unlock), which is exactly the defect the exact-once contract forbids.

## CF9g — a nested unowned adoption publishes no duplicate

**Actor.** A caller of the public pinned route and the cleanup accessor.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF9g`, which invokes `lake exe controls --cancel-finalizer CF9g`.

**Given.** A cancellation adopts an inner finalizer's unowned outcome while an outer finalizer is still running and owns a later contribution.

**When.** The outer finalizer completes and the batch is terminally published.

**Then.** One record with `receiptStates`, `publications`, `cleanupOutcome` and `finalizerCount`. `receiptStates` shows the inner receipt `ownedCancellation` and the outer contribution unowned-then-included; `publications = 1`: the batch has one owner and one publication. `cleanupOutcome` is the exact first-failure or all-`ok` aggregate of both contributions; `finalizerCount = 2`. No continuation or callback is itself a publication.

**Narrowed.** Nested adoption with one publication needs the same CF9d/CF9e adoption window — receipt recorded before the claim (`LeanIn/Task/Basic.lean:628-633`), ordinary consumption by the wrapper continuation (`LeanIn/Task/Basic.lean:1834-1840`), synchronous adoption at claim (`LeanIn/Task/Basic.lean:741-745`) — plus an outer finalizer concurrently owning a later contribution. No public operation gates that window, so any cross-task staging is a race. The selector remains a setup exit (`2`).

**Why.** Nested callbacks can record outcomes after the claim. The batch owner is the only publisher, and including a late contribution must not create a second publication or retroactively consume a receipt.

## CF10 — a synchronous dispatch refusal accounts one slot, not a hook start

**Conditional.** This scenario is required only if a real public operation exposes a synchronous pre-enqueue refusal or throw after a cleanup slot is counted. The current public surface does not, so the selector reports a setup error and the implementation evidence is the source review of the one shared accounted-dispatch helper and both of its call sites (`runCleanupBatch` and ordinary `unregisterCleanup = some complete`). No test-only seam is added.

If a public trigger is later supplied, the record must show: the refusal becomes the cleanup failure outcome; the slot is accounted or released exactly once; accessors wake; a successfully delivered hook started at most once; and a callback that runs and whose dispatch then throws is counted once.

## CF-drain — `Registry.drain` waits through the cancelled handle's settlement

**Actor.** A caller of the public `Registry.drain` operation.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF-drain`, which invokes `lake exe controls --cancel-finalizer CF-drain`.

**Given.** `h : Task (Except IO.Error Unit)` is `Async.spawn (Async.finally body gatedFin)`, whose body signals a deterministic start channel and then parks; `fin` signals `entered` through a sync channel and parks at a deterministic gate. `enteredH` is a same-typed `Task Unit` resolved by that signal. The drain computation is `do signal drainStarted; Registry.drain reg`, so its signal travels before `Registry.drain` runs and the root resumes only after the drain has begun. A same-executor heartbeat task signals its own channel from its own step. On the fixed path the wrapper's first-step finalizer registration precedes the body, so the start signal also establishes that registration; on the finalizer-inert cut the wrapper's registration branch and fin start/enqueue are removed, so the finalizer never runs; the cancellation settles the parked body's handle un-gated, and `enteredH` never resolves.

**When.** After the body's start signal the caller adds `h` through the public `Registry.add`, cancels it with `Except.error (IO.userError "cf: CF-drain child cancelled")`, spawns the drain computation as `drainH`, and awaits `drainStarted`, so the drain has begun before the probe. Before the select, on both trees, the caller runs the heartbeat on the same executor and awaits its signal; its arrival records `carrierBlocked = no`, a setup event rather than an echo. The caller then evaluates the public same-typed `Task.select drainH enteredH`. On the fixed path the entry observer wins while `drainH` is still unsettled because the gated finalizer holds the handle's settlement; the caller then releases the gate, observes `h` once through the public `Async.await h`, and awaits `drainH` separately. On the cut the settled `drainH` wins the select and nothing further is awaited, released or observed.

**Then.** One record with `case`, `selectIndex`, `finEntry`, `finalizerCount`, `carrierBlocked`, `outcome` and `outcomeError`. Fixed path: `selectIndex = 1` and `finEntry = yes`: the fin-entry observer won after the drain had started and while `drainH` was still unsettled, so `Registry.drain` was executing and had not returned before the finalizer was entered; its return is bounded by the handle's settlement, not by the entry. The control emits its record only after the public `Async.await drainH` returns, which happens after the gate release, the finalizer's completion and the handle's settlement; no field records that ordering. `finalizerCount = 1`: the registered finalizer ran exactly once. `carrierBlocked = no`: the same-executor heartbeat's own step signalled its channel before the select, on both trees. It is a setup control that can hold on both trees; it is not evidence that the cut exercised carrier progress or any drain or finalizer outcome. `outcome = userError` with `outcomeError = userError:cf: CF-drain child cancelled`: the handle settled with the caller's typed cancellation. `selectIndex = 1` is the ordering `Then`; `finEntry`, `finalizerCount` and the settled outcome follow it, and a `carrierBlocked` value other than `no` is a control failure (exit `2`).

**Expected own-Then failure.** On the finalizer-inert cut `fin` is never started or entered, `enteredH` never resolves, and the cancellation settles the handle so `Registry.drain` returns: after the `drainStarted` and heartbeat signals the same select returns `drainH` (`selectIndex = 0`, `finEntry = no`), and the contract's `selectIndex = 1` assertion fails first and immediately, without awaiting fin entry, without releasing the gate and without awaiting either handle. The cut records `-` for the fields it did not observe and is not evidence for handle settlement, the finalizer count, carrier progress or the settled outcome; those assertions belong only to the fixed path. `carrierBlocked` is a setup control that can hold on both trees; its value does not make the cut evidence for carrier progress or for any drain or finalizer outcome. A hang, in particular any wait for fin entry, a missing record, a setup error or a broken control is never this red.

**Why.** Drain is the server's shutdown barrier. If it returns before a cancelled handler's cleanup completes, the loop closes resources the cleanup is still using; if it blocks the carrier waiting, the cleanup that must run on that carrier can never progress. The scope-teardown `tests/drain-deadline.sh` and `SC15`'s no-finalizer case are not substitutes.

## CF11 — a gated finalizer is observed before the handle settles

**Actor.** A public caller of `Task.select` over a wrapped handle and a channel-waiting observer.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF11`, which invokes `lake exe controls --cancel-finalizer CF11`.

**Given.** `h` is `Async.spawn (Async.finally body gatedFin)` over `Nat`: the body announces its start and completes with the fixed value `7`; `fin` signals an entry channel and parks at a deterministic gate. `entered` is a same-typed `Task Nat` that awaits that channel and returns the fixed sentinel `9`. On the fixed path the wrapper awaits the gated finalizer before settling `h`; on the finalizer-inert cut the wrapper's registration branch and fin start/enqueue are removed, so the finalizer never runs, `h` settles un-gated with `7` and the entry channel is never signalled.

**When.** The caller evaluates `Task.select h entered`; on the fixed path the entry observer resolves only after `fin` has entered and parked, and the caller then releases the gate and awaits `h`.

**Then.** One record with `case`, `selectIndex`, `selectedValue`, `finalizerCount` and `handleValue`. Fixed path: `selectIndex = 1` and `selectedValue = 9`: the entry observer won while `h` was not ready; `finalizerCount = 1`; `handleValue = 7`: after the release `h` returns the body value. The caller uses only public `Task.select`, public await operations and a sync channel; it inspects no task `cell`, installs no internal registration hook and uses no clock. `selectIndex = 1` is the ordering `Then`; the value and count assertions follow it.

**Expected own-Then failure.** On the finalizer-inert cut `fin` is never started or enqueued, never signals the entry channel, and `h` settles un-gated with `7`, so the same select returns `h`: the record reports `selectIndex = 0`, and the contract's `selectIndex = 1` assertion fails without waiting for fin entry. The cut is not evidence for the count or handle-value claims, which belong to the fixed path. A hang, a missing record, a setup error or a broken control is never this red.

**Why.** Selection between a handle and its cleanup signal must reflect which one is actually ready. A handle that wins before its finalizer has been entered is a handle whose settlement was not held for cleanup, and the caller would act on a release that has not happened.

## CF12 — a finalizer resumed through ordinary async delivery reports its failure

**Actor.** A public caller of `Async.await`, `Registry.drain` and `Task.awaitCleanup` around a cancelled wrapped handle.

**Boundary.** `nix develop -c bash tests/cancel-finalizer-contract.sh CF12`, which invokes `lake exe controls --cancel-finalizer CF12`.

**Given.** `h : Task (Except IO.Error Unit)` is `Async.spawn (Async.finally body fin)`: the body announces its start and then parks, so it never returns; `fin` signals entry on the single-reader sync channel `enteredC`, parks through ordinary sync-channel/`Task.Async.await` delivery — which preserves the waiter's token — and throws the fixed `IO.Error.userError "cf: CF12 finalizer failed"` when the gate is released. `enteredH` is a same-typed `Task Unit` that waits on `enteredC`. The drain computation is `do signal drainStarted; Registry.drain`. `fin` neither calls nor is resumed through `Task.awaitCleanup`; a finalizer resumed through that primitive is outside this contract.

**When.** After the body's start signal, the caller adds `h` through the public `Registry.add` and spawns `enteredH` waiting on the single-reader entry channel `enteredC` — the root never reads `enteredC` itself — then cancels `h` with `Except.error (IO.userError "cf: CF12 child cancelled")`, so the caller's cancellation value is the handle's result. The caller then spawns `drainH` from the drain computation (`signal drainStarted; Registry.drain`), awaits `drainStarted`, and evaluates the public same-typed `Task.select drainH enteredH` while the gate is closed. Index 1 at that select means the entry signal arrived and the drain remains pending. The caller then starts the separate observer task that runs exactly one public `Async.await h`, releases the finalizer gate so the resumed `fin` throws and its `.error` is captured, collects the observer's result, reads the caller-side `Task.awaitCleanup h` result only after cleanup completes, and awaits `drainH` separately; the drain's own internal await of `h` is the second handle observation, not a second explicit await.

**Then.** One record with `case`, `drainSelectIndex`, `awaitOutcome`, `awaitError`, `cleanupOutcome` and `cleanupError`. `drainSelectIndex = 1` is the ordering `Then` and is asserted first: the fin-entry observer won while the drain was still unsettled and `fin` was gated, so the drain had not completed before the finalizer's cleanup. `awaitOutcome = userError` with `awaitError = userError:cf: CF12 child cancelled`: the one explicit public `Async.await h` observes the handle settle with the caller's cancellation value, not the finalizer's failure. `cleanupOutcome = userError` with `cleanupError = userError:cf: CF12 finalizer failed`: the separate caller-side `Task.awaitCleanup h` returns the finalizer's own failure, not the cancellation. No field records a count, and the record makes no once-only cell or publication claim. The caller-side `Task.awaitCleanup` only observes the completed cleanup result; it does not cover, and is not a substitute for, a finalizer resumed through that primitive.

**Why.** A finalizer resumed through ordinary delivery must not lose its failure: the caller-side accessor is the public channel that reports it, while the handle's own result keeps the cancellation value. The ordinary sync-channel/`Task.Async.await` delivery preserves the waiter's token, so the resumed finalizer's throw is captured and reported; on the pre-fix tree that uncaptured throw cannot reach an assertion. A finalizer resumed through `Task.awaitCleanup` is a different resume path and is out of scope. A failure that propagates nowhere hangs the drain that is waiting for cleanup, and a failure that replaces the cancellation result would misreport the cancellation.

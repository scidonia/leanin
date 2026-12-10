# Cancellation-model differential contract

Each selected case runs one deterministic script of public runtime actions and records what the runtime
observes, step by step. A pure Lean oracle reads those rows and independently projects the same steps from
the actions and identities they carry. The shell pairs the two sets of rows by case and step and compares
only the case's differential keys — the one, two or five listed under Comparison projections — and never a
carried field whose runtime value merely echoes its input. The model is the reference; the runtime is the
subject.

This is a differential contract, not a unit test of the model. A case fails at its own field assertion when
a runtime row and its model projection disagree on one of those keys at a step whose event carries it. Every
runtime field is a measured observation: a row that carries `unavailable` is setup, not an observation
limit. `-` means the field does not apply to that step.

Runtime rows are event-scoped: each row carries the trace metadata and only the measured values its event
produces. Model-only state — the state the oracle reads off the pure model — stays on the model rows and is
never compared merely because it is printed there. A field that is not a measured runtime observation is
not in the runtime schema, a copied control value is never model evidence, and a field the runtime merely
echoes from its input is not a differential key.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/cancel-model-contract.sh CM1
nix develop -c bash tests/cancel-model-contract.sh CM2
nix develop -c bash tests/cancel-model-contract.sh CM3
nix develop -c bash tests/cancel-model-contract.sh CM4
```

The sole selector argument names the case; no argument selects `CM1`.

Each selector runs the case's runtime record mode:

```bash
lake exe controls --cancel-model CM1
```

and pipes exactly the `cm|` rows it printed to the pure oracle:

```bash
lake env lean --run LeanIn/Test/CancelModel.lean -- CM1
```

A `--cancel-model` mode may reuse the existing `--cancel-finalizer` trace for the precisely listed
sub-observations — CM1's `finalizerCount,bodySteps,outcome,bodyTid,finalizerTid,sameThread` only for an
identical trace, and CM2's `finalizerCount,outcome,afterCancel` from CF9f — without changing CF behavior or
output; the record still carries the case's full event schema.

CM4 has one record path: the fixed CM4 record mode, supplied by a test-harness-only overlay on the
unchanged pre-fix sources. Exact revision `43b1698` predates that mode and the CM4 accessor contract, so it
is not runnable for CM4, and no overlay reconstructs the mode there. The shell accepts only the narrowed
event schema: a row carrying the earlier full-record key set, or any other superset or subset, is setup
(exit `2`), never an ignored column. The overlay adds
counters, route wrappers and the sentinel and changes no production behavior. It drives only the public
`Task.cancel` and forwarding `PinnedTask.awaitCleanup` boundary. The target accessor runs from a real
pinned cleanup context — the caller's own `Pinned.finally` body — with only its `cancel` token replaced by
the already-cancelled child token; its captured `resume`, `routeAt` and `resumeShared` are that genuine
context's routes. The harness wraps the captured `ctx.resume` and `ctx.resumeShared` callbacks only to
count and delegate; it never calls `Item.ofDeferred`, `Item.fireWith` or a route callback itself. After the
caller awaits the child cell, it enqueues an unrelated public `Runtime.spawnShared` sentinel. Publication
settles the cell through the shared inject before it iterates the cleanup waiters, so the cell continuation
is queued first, the target waiter behind it, and the sentinel behind the waiter when the cell continuation
resumes. The one-worker executor processes that shared FIFO in order, so the sentinel observes the target
item's delivery or skip without waiting on the target continuation, and reads the cleanup result the target
step stored there. The sentinel's own delivery is not counted and is not emitted as an extra model row. The
harness never awaits the caller's parked finalizer body. The no-claim accessor, the measured route counters
and the ordinary cancelled-step control run in the same invocation. A missing or malformed field set, and a
model or harness build failure, is a setup error; a compile or schema failure is never the case's evidence.
Every CM4 runtime field is a measured observation and is never `unavailable`; a runtime row that carries
`unavailable` is setup (exit `2`), not a comparison, a red or a prerequisite.

The oracle imports no `LeanIn.Runtime`, network or FFI code: it computes from the action and identity inputs
the rows carry. The shell adds no harness, driver or scratch program of its own. No scenario reaches a
network service, a language model or a live clock: the pinned route is a local loopback connection, the
child's clock never fires, and the gates are in-memory mutexes and condition variables, except the CM2
direct-root gate, which is an in-memory `Task.Join` gate.

Exit status:

- `0` every differential key agrees on every step whose event carries it, every runtime field is a measured
  observation, and the case's affirmative and direct runtime controls hold;
- `1` the case's own behavioral `Then` — a differential key disagrees with its model projection, a CM1
  `cancel-await`/`observe` `awaitResult` or a CM3 `observe` `awaitResult` is not `userError`, an `awaitError`
  is not the exact supplied `userError:<message>`, a CM2 re-read does not preserve the first result kind, a
  CM2 direct-root observation's early or late settlement/value pair is not the completion-before-cell-write
  relation, a CM4 `noCancelAwaitCleanup` result on the `no-claim-return` row
  is present and not `.ok ()` or its `waiterDeliveries` is not `0`, a CM4 target delivery count is nonzero
  before the take or not exactly one after the sentinel drain, the delivery does not carry the token the
  caller claimed under or the context it parked under, the `take/publish` measured `cleanup` result is not
  `ok`, a CM4 model claim/park/publish binding is wrong, or a CM4 claim-row `token` or waiter-park
  `routeTableContext` is `-` rather than an observed operand;
- `2` setup or infrastructure — the record mode or oracle could not run, the rows are malformed, missing,
  duplicated or not their event's exact schema, the case's event script did not hold, a runtime row that
  carries `unavailable`, a differential-key mutation control or the CM4 model-only `cleanupPoll` control
  failed, a CM2 direct-root registration did not return a root observer id, a CM4 measured route counter or
  ordinary-step/cancelled-step control failed, the CM4 `no-claim-return < claim < waiter-park <
  take/publish` barrier did not hold, or a CM1/CM2 affirmative control did not hold before the case
  assertion.

A failed CM1/CM2 affirmative control is exit `2`, never the case's own red: the assertion is reached only
after the control that shows the observation is causal has passed. The CM4 no-claim return, its zero
delivery count, the target delivery count, the delivery's token and context operands, the measured cleanup
result and the model state bindings are the case's own `Then` (exit `1`); a row's absence, duplication or
order, an event set that is not the case's script, a field set that is not the event's exact schema, and a
runtime row that carries `unavailable` are setup (exit `2`).

## Record schema

Every runtime row is one line:

```text
cm|case=CMn|token=…|step=…|event=…|finalizer=…|«event additions»
```

`case` selects the scenario and must equal the selector; it is selector metadata, not one of the row's
fields. `token`, `step`, `event` and `finalizer` are the trace metadata every row carries, in that order.
`step` and `finalizer` are numbers, the `finalizer` constant within a trace. CM1–CM3 record the case's
`token` input as a carried trace identity; CM4's `claim` row carries the observed cancellation-token
identity and every other CM4 row carries `-` there.

The runtime schema is event-scoped: the exact key set is the trace metadata plus the additions of that
case's event, in the order given. A key the event does not measure is absent, not `-`. Every present field is
nonempty. `-` is the explicit no-value marker: it denotes non-applicability for ordinary optional fields and
the absence of a named exact payload in `awaitError`. `awaitError` records the complete tagged value only for
the named `.userError` cases as `userError:<message>`; `-` means no named payload is represented (including
`.ok ()` and any other `IO.Error` constructor). The separate category field (`awaitResult` or `cause`)
retains the result category. `IO.Error` has no `Eq` instance, so the field is compared by rendered text; the
rendering is lossless for the fixed `.userError` values this contract supplies. `awaitError` is runtime-only
and is never a differential key.

Case additions by event:

| Case | Event | Additions |
| --- | --- | --- |
| CM1 | `ordinary-spawn`, `ordinary-await`, `cancel-spawn`, `start`, `cancel` | `settlements,normalSettlements` |
| | `cancel-await` | `settlements,normalSettlements,awaitResult,awaitError` |
| | `observe` | `settlements,normalSettlements,awaitResult` |
| CM2 | `spawn` | `failedFinalizerCount` |
| | `await-error` | `failedFinalizerCount,cleanup,cause,awaitError,ordinaryCell` |
| | `late-cancel` | `failedFinalizerCount,cleanup` |
| | `sentinel-spawn`, `sentinel-await` | `failedFinalizerCount,cleanup,sentinelProgress` |
| | `re-read` | `failedFinalizerCount,cleanup,cause,awaitError,ordinaryCell,lateCancelNoOp,sentinelProgress` |
| CM3 | `spawn`, `start`, `cancel` | `cleanupCount` |
| | `observe` | `cleanupCount,awaitResult,awaitError` |
| CM4 | `no-claim-return` | `noCancelAwaitCleanup,waiterDeliveries` |
| | `claim` | `waiterDeliveries` |
| | `waiter-park` | `routeTableContext,waiterDeliveries` |
| | `take/publish` | `waiterDeliveries,waiterToken,routeTableContext,cleanup` |

The case's event script, in step order, is `ordinary-spawn ordinary-await cancel-spawn start cancel
cancel-await observe` for CM1, `spawn await-error late-cancel sentinel-spawn sentinel-await re-read` for
CM2, `spawn start cancel observe` for CM3, and `no-claim-return claim waiter-park take/publish` for CM4.
The shell requires exactly those events, once each, in that order, on both sides; anything else is setup.

The model schema is the event's runtime schema plus the case's model-only keys, appended in the order
below. A model row carries its runtime keys and never a different set:

| Case | Model-only fields |
| --- | --- |
| CM1 | `dispatch,cleanup,cause,pending,milestone,cell,startCount,accountCount` |
| CM2 | `dispatch,pending,milestone,cell,ownership,accessor` |
| CM3 | `dispatch,cleanup,cause,pending,milestone,cell,preSettlement,observerMilestone` |
| CM4 | `dispatch,cause,pending,milestone,cell,cleanupPoll` |

No CM1, CM2 or CM3 runtime field is an observation limit: their runtime schemas contain only values the
base records, and CM4's accessor fields are measured on its one record path. A runtime row that carries
`unavailable` is setup (exit `2`). `unavailable` is not a model value: the model projects a value or `-`,
and the shell rejects a model row that reports `unavailable` as malformed.

The runtime and model schemas for CM4 are distinct. The runtime row carries only the event's additions
above; the model row carries the same additions followed by all of the case's model-only fields, appended on
every row in table order: `dispatch,cause,pending,milestone,cell,cleanupPoll`. `cleanupPoll` is never a runtime
schema field and never a differential key, and the comparator neither compares nor mutates it: the shell
validates it on oracle rows and asserts it is `none` at the `.adoptAtClaim` claim row and on the pre-take
`waiter-park` row.

The shell pairs rows by case and step, validates a runtime row against its event's runtime schema and a
model row against its event's model schema, and rejects a missing row, a duplicate step, a step set that
differs between the sides, or a row whose key set is not its event's exact schema as exit `2`. Comparison
then covers only the case's differential keys, on the steps whose event carries them.

### Runtime measurements

- **CM1.** `settlements` is the cancelled finalizer's recorded counter and `normalSettlements` the
  ordinary-control counter, both read at the row. `awaitResult` is emitted only at `cancel-await` and
  `observe`, from the real `cfKind` value of the `Except IO.Error Unit` the cancelled handle's await
  returned. `awaitError` records that await's exact payload as `userError:cm: CM1 child cancelled` on the
  `cancel-await` row only. Each is a direct runtime observation, never a model `cell` or `cause`.
- **CM2.** `failedFinalizerCount` is the throwing hook's start counter and is the only addition on `spawn`.
  `cleanup` is the `hookKind` the fixture derives by matching its own `hookError` (a fixed
  `IO.Error.userError`), not a retyped literal; it first appears on `await-error` and every later row
  carries it. The result kinds appear only where the post-cancellation result is read: on `await-error`,
  `cause` is the actual first result kind and `ordinaryCell` the original first kind. `late-cancel`
  records the refused action and no post-cancel result, so it carries neither kind; the sentinel rows
  carry `sentinelProgress` in place of the result kinds, and `lateCancelNoOp` is emitted only at
  `re-read`, from the actual post-cancel `secondKind` — the result the refused late cancellation left in
  place. At `re-read`, `cause` is that same `secondKind` and `ordinaryCell` the original `firstKind`.
  `sentinelProgress` is `before` on `sentinel-spawn` and `after` on `sentinel-await` and `re-read`. The
  oracle carries `sentinelProgress` and projects the outcome kinds it needs independently. `awaitError`
  appears only where a result is actually read: on `await-error` it records the first result's exact payload,
  and on `re-read` the post-cancel second result's, both `userError:cm: CM2 finalizer failed`. It is a
  runtime observation and not a differential key. The separate `cm-control|case=CM2|…` row is not a `cm|`
  event row and not part of this schema: it records the independent direct-root completion observation
  described under Affirmative and comparator controls.
- **CM3.** `cleanupCount` is the cancellation callback's counter, read at the row. `awaitResult` is emitted
  only at `observe`, from the real `cfKind` value of the terminal await; neither `cell` nor the
  cancellation input's `cause` is used as a runtime echo. `awaitError` on that row records the same await's
  exact payload as `userError:cm: CM3 child cancelled`, a runtime observation and not a differential key.
- **CM4.** `noCancelAwaitCleanup` is the real accessor's return on the no-claim task. `waiterDeliveries` is
  the target waiter's delivery counter. `token` on the `claim` row is the child's actual cancellation-token
  identity, and `waiterToken` on `take/publish` is the token the delivered continuation was resumed under.
  `routeTableContext` is the `Ctx.rebind`-preserved `known/request/deadline` projection: taken from the
  captured target context at park on the `waiter-park` row and re-read from the delivered continuation
  context on `take/publish`, where the two must agree. That equality asserts preservation of the context
  projection alone; it is not equality or identity of a route function, a route table or a route
  selection. The accessor waiter's route selection is established by the measured counter values
  `sharedResumeCalls = 1` and `ownerResumeCalls = 0`, not by context equality.
  `cleanup` on `take/publish` is the actual `PinnedTask.awaitCleanup`
  result: the target step callback matches the result it received (`.ok ()` → `ok`,
  `.error (.userError _)` → `userError`, any other error → `otherError`) and stores it where the public
  `Runtime.spawnShared` sentinel reads it after delivery. It is never a literal and never inferred from the
  model. When the pre-fix path skips the target, no result is stored and the sentinel records `-`.

## Comparison projections

`diff_keys` is fixed per case and contains only fields the runtime measures and the model computes
independently:

| Case | Differential keys |
| --- | --- |
| CM1 | `settlements` |
| CM2 | `failedFinalizerCount,cleanup,cause,ordinaryCell,lateCancelNoOp` |
| CM3 | `cleanupCount` |
| CM4 | `waiterDeliveries,cleanup` |

That is nine distinct differential keys: 1 + 5 + 1 + 2. No key common to every case is compared; the
trace metadata (`token,step,event,finalizer`) and the case controls are carried, never differential. On
CM4, `cleanup` is compared only on `take/publish`, the one event whose runtime schema carries it.

`cause` is a differential key only where the runtime observes an actual result kind. For CM2 it is the
per-case projection of the ordinary terminal error kind `userError`, computed by the oracle from the
ordinary outcome the model has reached: step 2 records `.error 17`, accepts ordinary completion
(`claim = .completed`, receipt `.ownedOrdinary (.error 17)`), and settles `cell = OrdinaryResult`
(`userError`). The projection is `-` before that ordinary outcome is reached, the `spawn` row does not
carry the key at all, and only `await-error` and `re-read` carry `cause` and `ordinaryCell`. It is derived
from the model's `OrdinaryResult` / `cell`, never by echoing the runtime row's value. CM2's `ordinaryCell`
remains the original `firstKind` on every row that carries it, and its
`lateCancelNoOp` is projected by the model as its unchanged first result; the step-6 comparison of that
unchanged kind against the runtime's post-cancel `secondKind` proves the refused late cancellation changed
nothing, while the direct equality on that row binds `ordinaryCell = lateCancelNoOp` (`firstKind` =
`secondKind`). The model's global cancellation-claim `causeKind` remains
cancellation-claim-only and is neither widened nor reused for CM2; CM4's model-only `cause = userError` on
its claimed rows is that cancellation-claim kind and is unchanged.

A runtime schema field outside `diff_keys` is excluded for one of two reasons: it is carried trace or
identity metadata (`token,step,event,finalizer`) or a runtime observation the oracle echoes (CM1
`normalSettlements,awaitResult,awaitError`, CM2 `sentinelProgress,awaitError`, CM3
`awaitResult,awaitError`, CM4 `noCancelAwaitCleanup,waiterToken,routeTableContext`), or it is model-only.
Neither kind is compared. The model-only fields are listed per case above; the shell asserts the CM4
model claim/park/publish bindings and the `cleanupPoll` value directly, and claims no other model-only field
as evidence.

The behavior-bearing observations have their own direct checks, separately from the schema and carried
fields. CM1's `normalSettlements` and CM2's `sentinelProgress` are affirmative controls (exit `2` when they
fail). CM1's `cancel-await` `awaitResult` and `awaitError` and its `observe` `awaitResult`, CM3's `observe`
`awaitResult` and `awaitError`, CM2's `awaitError` rows, re-read equality and direct-root completion
observation, and CM4's `noCancelAwaitCleanup`, `waiterDeliveries`, `waiterToken`, `routeTableContext` and
measured `cleanup` are the case's direct runtime `Then`s (exit `1` when they fail).

## Affirmative and comparator controls

- **CM1 normal completion.** The same runtime invocation also runs an ordinary-completion child. The final
  row's `normalSettlements` must be `1`; otherwise the invocation did not exercise the finalizer path and
  the cancelled-child comparison is not reached (exit `2`). Only after this control passes do the direct
  `awaitResult`/`awaitError` `Then`s and the `settlements` comparison decide the case.
- **CM2 sentinel.** The caller parks a sentinel on the owner lane after issuing the late cancellation; the
  final row's `sentinelProgress` must be `after`, so the post-cancellation observation is causal rather than
  a read that could have completed in-step. Without it the late-cancellation observation is vacuous
  (exit `2`).
- **CM2 direct-root completion observation.** The same invocation runs a separate public
  `Async.spawnRoot` whose `resultReady` is gated on an in-memory `Task.Join` gate. `Cancel.onSettled` is
  registered on the root token while the gate is held and again after the handle settles. Its one
  `cm-control|case=CM2|rootRegistered=…|earlySettlement=…|earlyValue=…|lateRegistered=…|lateSettlement=…|lateValue=…`
  line is not a model row and is not part of the differential schema. Both registrations must return `some`
  (a non-root token registers no observer, so the observation would be vacuous; exit `2`). The early
  observer must record `completed` and `none`: the completion is recorded before the cell is written. The
  late observer must record `completed` and `some`: it runs immediately with the recorded outcome, after
  the cell write. Those four values are the case's own direct runtime `Then` (exit `1`). The observation is
  independent of CM2's pinned child, which is not a root and registers no settlement observer, and it is not
  credited to CF9f: CF9f reads the task cell's preserved result and the finalizer count and observes no
  settlement callback.
- **CM2 re-read equality.** On the `re-read` row, `ordinaryCell` carries the original `firstKind` and
  `lateCancelNoOp` the post-cancel `secondKind`; the shell requires them equal and both observed values
  rather than `-`, so the refused late cancellation preserved the first result kind. A `-` on either
  operand, or a changed kind, is the case's own `Then` (exit `1`). This is a direct parsed equality; it is
  not the `lateCancelNoOp` comparison, which pairs the runtime's post-cancel kind with the model's
  independently projected unchanged kind.
- **CM4 measured route counters and cancelled-step control.** The record mode emits exactly one
  `cm-control|case=CM4|sharedResumeCalls=…|ownerResumeCalls=…|ownerBodyResumeCalls=…|ordinaryStepControl=…|cancelledStep=…`
  line. `sharedResumeCalls` must be exactly `1` — the target accessor waiter's publication push used the
  captured real `resumeShared`; `ownerResumeCalls` must be exactly `0` — the captured real `resume` was not
  called for that waiter; together those two measured values establish the accessor waiter's route
  selection. `ownerBodyResumeCalls` must be exactly `1` — a separate parked finalizer-body continuation,
  not the accessor waiter, resumed through its own captured public `resume` in the same run, so the
  owner-route counter is live without counting the accessor waiter;
  `ordinaryStepControl` must be `ran` — the uncancelled same-kind control ran first against the same step
  callback and counter; and `cancelledStep` must be `skipped` — that same detector saw the cancelled
  child's ordinary non-waiter continuation not run. `ordinaryStepControl` is asserted before
  `cancelledStep`, so the skip is claimed only after its positive control passed. A missing or duplicated
  line, a field set other than the exact five keys after `case` in that order, or any other value is exit
  `2`. These are preservation controls; the case's own red is the target delivery count.
- **Projection mutation controls.** Before comparing a case, the shell runs exactly one same-run control
  for every key in that case's differential set: CM1 one, CM2 five, CM3 one, CM4 two, nine in total. For
  each key it takes the first model row whose event carries a genuine value, copies the row with exactly
  that field changed, and requires the comparator to report exactly that key and nothing else. A carried,
  model-only or absent key is never mutated because it is not in the set, and a key absent from every row
  is setup rather than a silent pass. A control that misses the mutation, reports another key, or reports
  more than one is exit `2`, not a case verdict. For CM2 the `cause` control is explicit about the value it
  starts from: the first model row carrying `cause` — even when its value is `-` — must carry `userError`, the
  per-case ordinary terminal error kind, and the control mutates exactly that value and requires the comparator
  to report exactly `cause`. A `-` there is setup, not a skipped candidate, and any other kind is exit `2` —
  the projection is not the per-case ordinary terminal kind — never a case verdict.
- **CM4 model-only poll control.** Separately from the comparator, the shell copies an expected-`none`
  claim row with `cleanupPoll` changed and requires the direct `cleanupPoll = none` assertion to reject it.
  The comparator must report no disagreement for that same copy, because `cleanupPoll` is not a
  differential key; a comparator reaction means the model-only field leaked into comparison and is exit
  `2`. This control is never exercised through runtime comparison.

## CM4 case observations

The no-claim return, the claimed-route action order, the target waiter's delivery facts, the measured
cleanup result, and the requirement that the claim-row `token` and waiter-park `routeTableContext` are
observed values rather than `-` are the case's own `Then` (exit `1`). The measured route counters, the
owner-body control and the ordinary cancelled-step control are separate preservation controls (exit `2`),
as is the barrier's event set. A runtime row that carries `unavailable` is setup, never a prerequisite or a
case verdict.

- **No-claim return.** The control side of the invocation is a live task with an ordinary finalizer parked
  at a deterministic gate and no cancellation claim, exactly as CF6c observes it. The real accessor returns
  `.ok ()`, and the runtime records it on the `no-claim-return` row with `waiterDeliveries = 0`, before the
  gate is released and before the `claim` event. The immediate result is not counted in `waiterDeliveries`,
  and the later ordinary-finalizer count and task outcome are separate observations. A present result other
  than `.ok ()`, or a nonzero `waiterDeliveries` on that row, is the case's own `Then` (exit `1`).
- **Sentinel drain.** The claimed case's target waiter is registered first from a real pinned cleanup
  context with only its `cancel` token replaced by the child's already-cancelled token; its captured
  `resume`, `routeAt` and `resumeShared` are that genuine context's routes. The caller then awaits the
  child cell. Publication settles the cell through the shared inject before it iterates the cleanup
  waiters, so the cell continuation is queued first, the target waiter behind it, and the unrelated public
  `Runtime.spawnShared` sentinel behind the waiter when the cell continuation resumes. The one-worker
  executor processes that shared FIFO in order, so the sentinel resumes after the target item has been
  fired or skipped; it is not `Pinned.spawn`, and not a second accessor, which would see the published
  result in-step and queue no item. The sentinel observes the target delivery count and reads the cleanup
  result the target step stored, writes the `take/publish` row, and its own delivery is neither counted nor
  emitted as an extra row. A nonzero count before the take or a count other than exactly one after the
  sentinel drain is the case's own `Then` (exit `1`), checked before the cleanup result so a skipped target
  reports its own count rather than a missing stored result.
- **Measured cleanup result.** The `take/publish` `cleanup` value is the actual `PinnedTask.awaitCleanup`
  result the target continuation received, matched to `ok`, `userError` or `otherError` and stored for the
  sentinel to read after delivery; it is never a literal or a value inferred from the model. The shell
  requires it to be `ok` as the case's own `Then` (exit `1`), after the delivery count has already been
  checked: a skipped target stores no result and records `-`, which the count `Then` reaches first.
- **Measured route counters and cancelled-step control.** The harness wraps the target accessor's captured
  `ctx.resume` and `ctx.resumeShared` closures only to count and delegate. The separate control record
  requires `sharedResumeCalls = 1` (the target waiter's publication push used the shared route),
  `ownerResumeCalls = 0` (the owner route was not called for that waiter; those two values establish that
  waiter's route selection), `ownerBodyResumeCalls = 1` (a control child's `Pinned.finally` finalizer parks
  on a public `Task.Join`, and a public `Join.resolveFirst` step pushes through a wrapper over that
  finalizer's actual captured `resume`, delegating to the genuine owner route, before the claim; exactly
  one resumption of that separate parked finalizer-body continuation is counted, which proves the
  owner-route counter is live and does not count the accessor waiter), `ordinaryStepControl = ran` (the
  uncancelled same-kind control ran first against the same detector) and `cancelledStep = skipped` (the
  same detector saw the cancelled child's ordinary continuation not run). The positive control is
  required before the skip is claimed. A missing, duplicated or malformed control record, or any other
  value, is exit `2`; these controls neither substitute for nor pre-empt the delivery `Then`.
- **Barrier order.** Exactly one runtime row carries each of the events `no-claim-return`, `claim`,
  `waiter-park` and `take/publish`, and their steps strictly increase in that order. A missing, duplicated
  or out-of-order event means the deterministic barrier did not produce the required observations, so the
  run is exit `2`, not the case's own red.
- **Empty-delivery facts.** `waiterDeliveries` is `0` on every runtime row before the `take/publish` row's
  take — the `no-claim-return`, `claim` and `waiter-park` rows sit in that pre-take state — and exactly `1`
  on the `take/publish` row. A nonzero pre-take count or a post-drain count other than one is the delivery
  `Then`.
- **Claimed-state binding.** The model rows are bound to their states, not merely to the events they carry.
  The claimed case's fixed model action order is `.adoptAtClaim < .phaseDone < .takeCleanups <
  .accountOutcome (pending = 0) < .releaseObservers < .publish`; the `claim` step executes `.adoptAtClaim`
  and the `take/publish` step executes the remaining five in that order, after the pre-take `waiter-park`
  row. The `claim` row is the state after `.adoptAtClaim`: `claim = .cancelled _`, `cause = userError`,
  `milestone = claimed`, `cell = none`, `waiterDeliveries = 0`, and model-only `cleanupPoll = none`. The
  `waiter-park` row is the pre-take state: `milestone = claimed`, `cell = none`, `pending = 0`,
  `waiterDeliveries = 0`, and `cleanupPoll = none`. `.phaseDone` completes pre-settlement external-work
  withdrawal and is not cleanup completion; `.accountOutcome` records cleanup completion and takes
  `pending` to zero, `.releaseObservers` delivers to the parked waiter, and `.publish` records the
  cancellation result. The `take/publish` row reaches `milestone = settled`, `cleanup = ok`,
  `cell = userError`, `pending = 0`, and `waiterDeliveries = 1`, the target waiter's count with the
  sentinel's own delivery excluded. A model row that reports a taken batch, cleanup completion,
  publication or a delivery before its transition fails the case at that step. Delivery is evidence only
  from the runtime's `waiterDeliveries` and `cleanup` on the `take/publish` row, never from the model's
  `register` step alone.

## CM1 — a cancelled pinned child is counted and settles once

**Actor.** A task-handle caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-model-contract.sh CM1`, which invokes
`lake exe controls --cancel-model CM1` and then the pure oracle. The handler is admitted by
`Runtime.serveGroupCarriers`; the child is started, cancelled and awaited through the public `Pinned.spawn`,
`Pinned.finally`, `Pinned.cancel` and `Pinned.await` operations. The same invocation also runs an
ordinary-completion child whose finalizer completes normally.

**Given.** One pinned connection on a one-carrier executor; a child spawned on the connection's owner whose
body announces its start and parks on a clock whose timers never fire; `Pinned.finally` holds the caller's
finalizer, which is accounted and starts once on the registered owner route.

**When.** After the child announces its start, the caller cancels it with a fixed `IO.Error.userError` and
awaits the handle; the ordinary control child completes normally in the same run.

**Then.** `settlements = 1`: the cancelled child produces one cancellation settlement on its registered
owner route, compared against the model's batch publication count. `normalSettlements = 1` from the
same-run ordinary control is the affirmative control, carried by the oracle and never compared.
`awaitResult = userError` on the `cancel-await` and `observe` rows, from the real `cfKind` value of the
terminal await. `awaitError = userError:cm: CM1 child cancelled` on the `cancel-await` row: the exact payload
of that await, asserted separately from its category and never used as a differential key. The model projects
`startCount = 1` and `accountCount = 1` — the cancelled finalizer's
starts and accounting — and `dispatch`, `cleanup`, `cause`, `pending`, `milestone` and `cell` as model-only
state; none of them is a differential key.

**Expected own-Then failure.** Against the unfixed route, the cancelled body's inline `Pinned.finally` is
abandoned: the observable `settlements` counter stays `0` while the model projects `1`, after
`normalSettlements = 1` has passed in the same invocation and after the `awaitResult` `Then`s hold.
`startCount` and `accountCount` are model-only projections, so the missing accounted cleanup slot is stated
in the model row and never read as a runtime red.

**Why.** A cancelled computation's cleanup is externally visible work. If the cancellation neither starts nor
accounts it, the application's close/flush/unlock action never runs, and the cancelled handle settles as if
it had.

## CM2 — a throwing ordinary finalizer runs once and a late cancel changes nothing

**Actor.** A task-handle caller of the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-model-contract.sh CM2`, which invokes
`lake exe controls --cancel-model CM2` and then the pure oracle, on the same public pinned operations as CM1.

**Given.** A successful child whose `Pinned.finally` hook increments a counter and throws a fixed
`IO.Error.userError`; an owner-lane sentinel queued after the late cancellation.

**When.** The caller awaits the child's error, issues a late cancellation, awaits the sentinel, and re-reads
the child.

**Then.** `failedFinalizerCount = 0` on `spawn` (`.register`) and `1` from `await-error` onward
(`.beginOrdinary`), because the ordinary finalizer starts at `await-error`. `cleanup = userError` from
`await-error` onward: the
`hookKind` derived by matching the fixture's own `hookError`. `cause = userError` on `await-error`: the
actual first result kind; `ordinaryCell = userError` on that row: the original first result kind.
`awaitError = userError:cm: CM2 finalizer failed` on both `await-error` and `re-read`: the exact payload of
the first and the read-back result respectively, a runtime-only observation and not a differential key. The
`late-cancel` row records the refused action and no post-cancel result, so it carries neither result kind;
the sentinel rows carry `sentinelProgress` in place of the result kinds; `sentinelProgress = after` on the
final row is the affirmative control, carried by the oracle and never compared. At `re-read`,
`ordinaryCell` remains the original `firstKind`, `cause` is the actual post-cancel `secondKind`, and
`lateCancelNoOp` is that same `secondKind`; the direct `Then` requires `ordinaryCell = lateCancelNoOp`, and
the model's `lateCancelNoOp` is its unchanged first result, so the step proves the refused late
cancellation changed nothing. `cause` agrees with the model's independent per-case projection of the
ordinary terminal error kind from the reached `.ownedOrdinary (.error 17)` / `OrdinaryResult` / `cell`
state. `ownership` and `accessor` are model-only projections of the base's receipt and accessor state, not
runtime fields.

**Direct-root completion observation.** The same invocation runs an independent public
`Async.spawnRoot` with its `resultReady` gated on an in-memory `Task.Join` gate. An observer registered on the
root token before the gate is released records `completed` with `Join.value? = none`, and an observer
registered after the handle settles records `completed` with `Join.value? = some`. Both registrations return a
root observer id, the early reading is taken from inside the settlement callback before the cell write, and
the late reading is taken from the immediate callback a post-settlement registration runs. The observation is
separate from the CM2 pinned child (which is not a root and registers no observer) and from CF9f's result-only
reading.

**Expected own-Then failure.** Against the unfixed success path, `Pinned.finally` runs the finalizer, catches
its failure and runs the same finalizer again: the record reports `failedFinalizerCount = 2` while the model
projects `1`. `cleanup`, `ordinaryCell`, `cause` and `lateCancelNoOp` remain `userError` and are not the red,
the re-read equality holds, and the `sentinelProgress` control passes before the comparison. The
finalizer-count comparison is the only expected own-assertion failure.

**Why.** A finalizer that fails is still one execution. Re-running it on the way out repeats an external side
effect — a second close, a second unlock — which is exactly what the exact-once contract forbids.

## CM3 — cancellation cleanup runs once, before the terminal cell

**Actor.** A pinned parent calling the public pinned route.

**Boundary.** `nix develop -c bash tests/cancel-model-contract.sh CM3`, which invokes
`lake exe controls --cancel-model CM3` and then the pure oracle.

**Given.** A child that publishes a start signal and parks on the fake clock; the parent waits for that
signal, cancels through `Pinned.cancel`, then observes the child result.

**When.** The parent cancels the started child and observes its handle.

**Then.** `cleanupCount = 1`: cancellation cleanup runs once, compared against the model's cancelled-hook
start count. `awaitResult = userError` on the `observe` row, from the real `cfKind` value of the terminal
await, is the direct runtime `Then`; `awaitError = userError:cm: CM3 child cancelled` records that same
await's exact payload, asserted separately and never compared. `preSettlement`, `observerMilestone`,
`dispatch`, `cleanup`, `cause`, `pending`, `milestone` and `cell` are model-only projections; a final
cell/count snapshot cannot distinguish a cell write from a waiter resume, so they are never runtime fields
and never compared.

**Expected own-Then failure.** Against the unfixed route there is no cancellation cleanup dispatch: the
model projects `cleanupCount = 1` and the base hook count is `0`, with the cancelled cell present. The own
assertion is the cleanup-count comparison; the `observe` `awaitResult` remains `userError` and is not the
red.

**Why.** Settlement is the consumer's signal that the resource is released. Resolving the cell before counted
cleanup runs makes a drain, a race winner's return, or an ordinary await report a release that has not
happened.

## CM4 — a cleanup waiter is delivered exactly once after counted cleanup

**Actor.** A pinned-task caller that first uses the real accessor route on a live task with no cancellation
claim, then cancels a child through the public pinned route and calls `PinnedTask.awaitCleanup` on that
child's adopted claim before its cleanup batch is taken. The target waiter is registered from a real pinned
cleanup context with only its registration `cancel` token replaced by the already-cancelled child token;
after the caller awaits the child cell it enqueues an unrelated public `Runtime.spawnShared` sentinel on the
same shared inject FIFO, and the same run keeps an ordinary cancelled-step control.

**Boundary.** `nix develop -c bash tests/cancel-model-contract.sh CM4`, which invokes
`lake exe controls --cancel-model CM4` and then the pure oracle. The caller acts only through public
`Task.cancel` and `PinnedTask.awaitCleanup` on the pinned task route, with an in-memory cleanup gate. The
target context is the genuine cleanup context of the caller's own public `Pinned.finally` body. That context
is captured through the public `Runtime.Pinned.awaitShared` / `Runtime.Shared.ofEAsync` pattern, not a
private route symbol or a production hook. The harness replaces only the registration's `cancel` token with
the child token and keeps the genuine logical token and route-table context in the continuation. The
harness wraps the real `Task.Ctx.resume` and `resumeShared` callbacks only to count and delegate; it never
calls `Item.ofDeferred`, `Item.fireWith` or a route callback itself. The waiter parks on the real
`Task.awaitCleanup` / forwarding `PinnedTask.awaitCleanup` route; the existing public `Task.await` is not a
substitute for that route. After the target parks, the caller awaits the child cell and enqueues the public
`Runtime.spawnShared` sentinel that writes the `take/publish` row.

**Given.** One invocation. The no-claim control is a live task with an ordinary finalizer parked at a
deterministic gate and no cancellation claim, exactly as CF6c observes it. The claimed case runs on a
one-worker executor: a pinned connection owned by a fixed worker, a child whose cancellation claim is
adopted, and the target accessor waiter registered from a real pinned cleanup context and parked in the
window after `.adoptAtClaim` and before `.takeCleanups`. After the child cell is awaited, the caller
enqueues the unrelated public `Runtime.spawnShared` sentinel on the same shared inject FIFO; an ordinary
cancelled-step control runs in the same invocation, after an uncancelled same-kind control has run against
the same step callback and counter. The owner-body liveness control is a control child's `Pinned.finally`
finalizer parked on a public `Task.Join`; before the claim, a public `Join.resolveFirst` step pushes through
a wrapper over that finalizer's actual captured `resume`, delegating to the genuine owner route, so exactly
one owner-body resumption is counted and the target waiter's zero owner-resume count is live. A
deterministic barrier replaces any sleep or race.

**When.** The caller invokes the real `awaitCleanup` on the live task and records `.ok ()` before releasing
the gate. On the claimed path the caller cancels the child through the public route; the target waiter parks
after the claim is adopted and before `.takeCleanups`. The caller releases the cleanup gate and awaits the
child cell; publication settles the cell through the shared inject, then queues the target waiter behind
that cell continuation. When the cell continuation resumes it enqueues the `Runtime.spawnShared` sentinel
behind the target waiter; it does not await the parked finalizer body, whose pre-fix continuation is the
skipped target. `.takeCleanups` takes and counts the batch; cleanup completes before publication; the
one-worker FIFO runs the target item and then the sentinel, which reads the stored target result and
records the target delivery.

**Then.** `noCancelAwaitCleanup = .ok ()` is recorded on the `no-claim-return` row with
`waiterDeliveries = 0`, before the gate is released and before the `claim` event; the immediate result is
not counted in `waiterDeliveries`, and the later ordinary-finalizer count and task outcome stay separate.
In the claimed case the target waiter parks after the claim and before the take; the `claim` row's `token`
and the `waiter-park` row's `routeTableContext` are observed values, not `-`, and the `take/publish` row's
`waiterToken` equals the `claim` row's `token` and its `routeTableContext` equals the parked one. The
model's `.adoptAtClaim` reaches `claim = .cancelled _` with model-only `cleanupPoll = none`, and the
`waiter-park` row records the pre-take state with `cleanupPoll = none` and runtime `waiterDeliveries = 0`.
The model action order is
`.adoptAtClaim < .phaseDone < .takeCleanups < .accountOutcome (pending = 0) < .releaseObservers < .publish`:
the `claim` step executes `.adoptAtClaim`, and the `take/publish` row runs `.phaseDone` (pre-settlement
withdrawal complete), `.takeCleanups`, `.accountOutcome` with `pending = 0`, `.releaseObservers` and
`.publish` in that order. After the target item is fired or skipped, the `spawnShared` sentinel resumes,
observes exactly one target-waiter delivery and reads the `cleanup` result the target step stored from its
actual `PinnedTask.awaitCleanup` result, with the matching route-table context, and writes the
`take/publish` row reaching `waiterDeliveries = 1`, `cleanup = ok`, `cell = userError` and `pending = 0`;
the sentinel's own delivery is neither counted nor emitted as an extra model row. `waiterToken` carries
the token the caller claimed under and `routeTableContext` the `Ctx.rebind`-preserved
`known/request/deadline` projection of the context it parked under; both are observed operands, never `-`.
The context equality asserts preservation of that projection alone, not equality or identity of a route
function, a route table or a route selection; the accessor waiter's route selection is established by the
measured `sharedResumeCalls = 1` and `ownerResumeCalls = 0`. The separate control record must report
`sharedResumeCalls = 1`,
`ownerResumeCalls = 0`, `ownerBodyResumeCalls = 1`, `ordinaryStepControl = ran` and
`cancelledStep = skipped`; its failure is exit `2`, not the delivery `Then`.

**Expected own-Then failure.** With the CM4 test-harness overlay on the unchanged pre-fix sources, the
cancelled-token target waiter is registered first. The caller awaits the child cell; publication settles
the cell through the shared inject, queues the target waiter behind that cell continuation, and when the
cell continuation resumes it enqueues the `Runtime.spawnShared` sentinel behind the target waiter. The
one-worker FIFO fires the target item before the sentinel resumes. The unfixed `Item.ofDeferred` /
`Item.fireWith` path stamps the target with the already-cancelled caller token and skips it, so the
sentinel's resumed continuation records `waiterDeliveries = 0` and `cleanup = -` on the `take/publish` row
after the deterministic drain. The contract's own `Then` requiring exactly `1` then fails, before the
cleanup result is required; that is the required pre-fix red. A hang, timeout, missing row, setup error,
measured-route-counter or ordinary-step/cancelled-step control failure, or an internal `Item` call is never
the red, and the controls never substitute for the delivery count.

**Why.** Cleanup completion reaches a waiter through a cooperative delivery, not by blocking its carrier.
The delivery carries the caller's token and route-table context so resumed code runs with the identity it
parked under, while the firing worker may differ. The delivery must be cancellation-exempt for the
cleanup-result waiter only: ordinary cancelled task steps stay skipped, so the fix cannot turn cancellation
into a general bypass. The shared-FIFO sentinel makes that delivery observable without waiting on a waiter
the unfixed code skips, and the separate measured route counters keep the accessor on the shared settle
route while the owner route remains the parked finalizer body's. Pre-settlement withdrawal completing is not
cleanup completion: the batch is taken and counted only after withdrawal, and the waiter is released only
after every counted outcome is accounted and the result is published. The no-claim route keeps the accessor
honest for a live task: without a cancellation claim `awaitCleanup` returns `.ok ()` at once instead of
parking an observation that a later claim would have to resolve.

## Refinement leaps: the model's boundary

`LeanIn/Model/Cancel.lean` proves properties of the abstract cancellation protocol. It does not prove the
Lean runtime, the libuv shim or the C memory model. The table below records, for each of the model's 15
`Action` constructors, the implementation code the transition stands for, the primitive semantics that
mapping assumes, the observation or source review that currently supports the leap, and what a mechanical
refinement proof would still have to establish. This is a documentation and completeness record: it is not a
model proof of the runtime or the FFI, it is not a BDD scenario or a red, and no row is a kernel-checked
statement.

Three phase boundaries are distinct and must not be conflated. `Task.Cancel.preSettlement` (external-work
withdrawal, install `LeanIn/Task/Basic.lean:287`, run `:291`; runtime phase `LeanIn/Runtime/Leaf.lean:377`,
installed at `:388`) runs after the token is set and the cancellation claim won, and before counted cleanup.
Terminal `Cancel.onSettled` observers (`LeanIn/Task/Basic.lean:300`) and the task-cell settlement run after
every accepted slot is accounted and before the cell is written. The outer `Runtime.cancel` `hooks.retire`
(`LeanIn/Runtime/Leaf.lean:390`, `:104`) runs after the cell. The model's `phaseDone`, `releaseObservers`, `publish` and `settleOrdinary`
actions are the abstract counterparts of those boundaries, not one action each. Nested-callback receipt
ownership (a callback recording an outcome while another finalizer runs) is modelled only inside that
abstract ledger. Dispatch accounting is modelled separately from hook execution: the model counts an accepted
slot and records its outcome, while the runtime may enqueue, deliver and account the hook on different
carrier turns. Shared-injection restoration of the caller worker is explicitly unproved and unpromised.

| Transition | Implementation anchor | Assumed primitive semantics | Current support | Missing refinement proof |
| --- | --- | --- | --- | --- |
| `.register id` — append an unclaimed entry; refuse after settlement; after a closed batch but before settlement admit it cancellation-owned | `LeanIn/Task/Basic.lean:593` (`Cancel.registerCleanup`); `LeanIn/Runtime/Net.lean:420` (`Pinned.finally`) | One mutex-protected decision: settled means `none`; claimed-and-closed means a counted cancellation-owned slot dispatched immediately; otherwise unclaimed. Ids are monotone `Nat`s | CF1, CF2 and CF9f observe finalizer counts; CM1 and CM2 record their `register` step; source review of the refusal and immediate-dispatch branches | No refinement relation: show each `registerCleanup` outcome refines `.register`, including fresh-id allocation, the closed-batch admission and the post-settlement refusal, and that the runtime lists correspond to the model's `entries` and `registeredIds` |
| `.beginOrdinary id` — accept a registered unclaimed entry to a counted ordinary slot, mark it started, `pending+1`; refuse once claimed or already started/accounted | `LeanIn/Task/Basic.lean:1124` (`Cancel.beginOrdinaryCleanup`); call site `LeanIn/Runtime/Net.lean:463` | Mutex-protected check-and-set; on success the caller awaits the returned completion handle on the captured owner route; `none` runs the body with no counted cleanup | CF1, CF2 and CF9f and CM1's ordinary-completion control exercise the success path; source review of the refusal path | Map `some`/`none` to model acceptance; relate the `started` and `slots` appends to the model's lists; keep dispatch accounting separate from hook execution |
| `.acceptSlot id` — admit an eligible entry to a counted slot exactly once; refuse a slot, started or already-accounted id | Admission sites: `LeanIn/Task/Basic.lean:593` (cancellation-owned registration), `:1124` (ordinary), `:492` (`takeLocked`) | Every admission is a mutex-protected membership test followed by `slots := slots ++ [id]`; `slots` and `accounted` make admission idempotent | No runtime record names `acceptSlot` alone; CF1, CF2, CM1 and CM3 counts and CM4's barrier exercise the admission paths indirectly; source review | `acceptSlot` has no one-to-one runtime call. A refinement mapping must show each admission site refines `.acceptSlot` or is composed into `beginOrdinary`, `register` or `takeCleanups`, and that no id enters `slots` twice |
| `.startSlot id` — deliver a cancellation batch hook for an accepted slot | Dispatch and deferred enqueue only: `LeanIn/Task/Basic.lean:468-486` (`dispatchSlot` invokes `entry.start complete`), from `:636` (`takeCleanups`) and `:593` (immediate cancellation-owned registration); `LeanIn/Runtime/Net.lean:436-449` (`Pinned.finally` builds the deferred cleanup item and enqueues it through `env.cleanupPush item` at `:449`) | The hook is enqueued through the captured owner `cleanupPush`; delivery is asynchronous on the carrier; a synchronous throw before delivery becomes the slot's outcome; a guard makes accounting once | CF1, CF2, CM1 and CM3 finalizer counts and CM2's hook count observe the delivered hook; source review of the enqueue and guard | The model treats the start as one atomic append while the runtime separates enqueue, delivery and execution. A proof must relate that asynchronous delivery and guarded completion to the model's single `startSlot` step |
| `.accountOutcome id outcome` — account an accepted slot once with its terminal outcome; record a batch contribution when the cancellation owns it | `LeanIn/Task/Basic.lean:425` (`completeLocked`), `:454` (`completeSlot`), reached from `:468` (`dispatchSlot`) | One token-mutex critical section erases the slot, appends `accounted`, decrements `pending`, records receipt or batch state, then runs any terminal publication outside the lock; a callback that throws before delivery accounts an error once | CM1, CM2 and CM3 compare start and accounting counts and cleanup kinds; CF9f checks the failing-finalizer count; the fixed-CM4 record checks the measured `cleanup` | No theorem relates the runtime's `Except IO.Error Unit` payload and `pending` arithmetic to the model's `Outcome` and slot lists; the outside-lock publication split is unproved |
| `.takeCleanups` — snapshot eligible open entries, count and close the batch, and capture unowned receipts recorded since the claim, atomically | `LeanIn/Task/Basic.lean:492` (`takeLocked`), `:636` (`takeCleanups`), call at `:1030` | Eligibility is an unclaimed entry neither started nor accounted; snapshot and close are one critical section; captures were unowned at the take and not already in `batchReceipt`; taken items are dispatched after the lock | The fixed-CM4 record's `claim < waiter-park < take/publish` barrier exercises the take; CF9b and CF9c probe the late-receipt boundary but are prerequisite-blocked; source review | Prove the eligibility filter and capture predicate equivalent to `EligibleAtTake` and the model's take rule, including that a late ordinary outcome is captured but not retroactively adopted |
| `.recordOutcome id outcome` — record a finalizer's outcome as unowned before completion or claim ownership | `LeanIn/Task/Basic.lean:425` (ordinary branch of `completeLocked`), `preTakeRecorded` assignment `:437` | A receipt is written only when absent; under a cancellation claim before the take, an outcome for an id observed absent is also stored in `preTakeRecorded`; all under the token mutex | CF9b and CF9c (blocked on the receipt/batch control path) describe the boundary; CM2's throwing hook and re-read exercise an ordinary receipt; source review of nested-callback ordering | Nested-callback receipt ownership is unproved: the model allows a `recordOutcome` history the runtime reaches only through limited call sites. Show those sites, the absent-receipt guard and the pre-take capture are the only entries |
| `.acceptAtCompletion` — claim `.completed` and take unowned receipts into ordinary ownership; only while unclaimed and `pending = 0` | `LeanIn/Task/Basic.lean:568` (`Cancel.settle`), `:1079` (`Task.settleCompleted`), cell write `:946` (`Join.resolveFirst?`) | One mutex-protected claim; a reservation or a pending slot makes the completion lose; a winner maps unowned receipts to `ownedOrdinary` and writes the cell first-wins through `Join.resolveFirst?` | CF3, CF9a and CF9f observe the preserved result (CF9f is result-only: the task cell's preserved failure and the finalizer count, not a settlement observer); CM2's ordinary completion and re-read compare the projected result kind; CM2's direct-root `cm-control` observation reads completion settlement `.completed` from inside an observer registered before the cell write and the written value from a late observer; source review of the internal order: `.completed` is reserved in `Cancel.settle` (`LeanIn/Task/Basic.lean:568`) before `Task.settleCompleted` writes the cell (`:1079`), an order the CM2 direct-root `cm-control` observation exercises at the public `Async.spawnRoot` boundary (the model still does not relate the observer callback to its cell state) | Show the token's `settled`/`claim` decision and the cell's first-wins write refine the model's completion rule, and that no observer or pushed cell write interleaves to create a second writer |
| `.adoptAtClaim cause` — claim `.cancelled`, open the batch, adopt receipts already unowned at the claim, and remember entries observed absent | `LeanIn/Task/Basic.lean:519` (`claimCancellation`) | One mutex-protected claim; loses when already settled or claimed; adopts only unowned receipts; records `adoptObservedAbsent` for later capture; stores the cell-settlement thunk for the publication | CF1, CF2 and CF9f and CM1 and CM3 run the public cancellation; CM4's `claim` row and CM1 and CM3 model rows bind the claimed state; source review | Relate the adoption set and absent-observation set to the model's `receipts` and `adoptObservedAbsent`; prove atomic exclusion of a concurrent completion in the runtime, beyond a single-threaded trace |
| `.phaseDone` — complete the pre-settlement external-work withdrawal phase | `LeanIn/Task/Basic.lean:287` (install) and `:291` (`preSettlement`), `:616` (`markPhaseDone`); runtime phase `LeanIn/Runtime/Leaf.lean:377`, installed at `:388` | The installed phase runs after the token is set and the claim won, before settlement; it drains the runtime's observers and work and retires loop entries; it returns the first IO failure; with no installed phase the task layer performs no runtime work | Source review only; no scenario measures the phase directly. CF and CM record the subsequent cleanup counts and settlement | The model has a boolean and the runtime an arbitrary callback. State which runtime effects the phase may have, prove none accounts a counted slot or publishes, and prove publication waits for the phase |
| `.releaseObservers` — release the terminal settlement observers once, after the phase and with `pending = 0` | `LeanIn/Task/Basic.lean:386` (`publishLocked` gate) and `:405` (`runPublication`); registration `:316` (`Cancel.onSettled`) | Publication is removed under the token mutex; observer callbacks run outside it; each registered observer runs once with the recorded outcome; a failing observer neither undoes publication nor skips the rest | The fixed-CM4 record's sentinel and cleanup waiter observe one delivery; CM2's direct-root `cm-control` observation reads the one completion settlement callback before the cell write and the immediate post-settlement callback afterwards; CF6a and CF6b (blocked) describe the observer and caller boundary; source review of the outside-lock callback loop | The model's observer set is a list and the runtime's is a callback list plus parked cleanup waiters. Prove one callback per registration, the order observers then cell then waiters, and failure isolation |
| `.publish batch owner` — compute and publish the batch aggregate; requires a closed batch, phase done, `pending = 0`, observers released, matching batch and owner, and no prior publication | `LeanIn/Task/Basic.lean:370` (`publishLocked`) and `:389` (`runPublication`), `:623` (`publishIfTerminal`), aggregate `:341` (`contributions`) and `:351` (`firstFailure`) | The result is the first failure in registration order, else `.ok ()`; publication writes the cleanup channel and then the cell; a write failure does not undo publication; one publication per batch | The fixed-CM4 record requires the measured `cleanup = ok`; CM1 and CM3 project the model-only cleanup kind; CF4, CF9b-CF9e and CF9g (blocked) state the aggregate and exactly-once boundary; source review | Prove the aggregate's registration order and first-failure rule refine `ExpectedBatchResult`, and that the outside-lock publication cannot interleave with a second take or a completion |
| `.settleOrdinary` — settle a completed task's cell with its ordinary result, first-wins | `LeanIn/Task/Basic.lean:568` (`Cancel.settle`), `:1079` (`Task.settleCompleted`), `:946` (cell) | A winning completion stores `settled`; the cell is written first-wins; the ordinary result is the first owned-ordinary failure or `.ok ()`; observers run after | CF3, CF9a and CF9f observe the preserved result (CF9f result-only: the cell's preserved failure, not a settlement observer); CM2 compares the projected ordinary kind on `await-error` and `re-read`, and its direct-root `cm-control` observation reads `.completed` before the cell write and the written value afterwards; source review | The model writes `cell` at the abstract step while the runtime writes a `Task.Join` cell and may resume observers later. Relate the two and prove no second writer after the first settlement |
| `.routeCaller who` — record the route that initiated a cancellation; the label only | `LeanIn/Runtime/Net.lean:542` (`Pinned.cancel`), `:564` (`Pinned.cancelShared`), `LeanIn/Runtime/Leaf.lean:390` (`Runtime.cancel`), route definitions `LeanIn/Task/Basic.lean:804` (`Ctx.worker?`), `:837` (`Ctx.rebind`), `:851` (`Item.ofDeferred`) | The canceller's route is the caller's `Ctx` or push; cleanup uses the entry's captured owner route, not the canceller's; the model records only a label and makes no caller/resumed-worker equality promise | The fixed-CM4 record measures `sharedResumeCalls = 1`, `ownerResumeCalls = 0`, `ownerBodyResumeCalls = 1`; the public foreign cancellation routes are `Pinned.cancelShared` (same-executor, non-owner; CS1) and the cross-executor PCX pair (`tests/pinned-cross-executor-cancel-contract.*`, PCX1-PCX3) and CF8 remains blocked by its unsupported control mode (#89); source review of route capture | Map the cancellation-time route to `canceller`, prove cleanup and resumption use captured owner routes, and state that shared-injection restoration is not promised |
| `.invokeDetachedFinalizer id` — invoke a fresh finalizer detached from the counted batch after settlement | `LeanIn/Runtime/Net.lean:457-460` (`Pinned.finally`'s registration-refused branch runs `start` with a no-op completion); retirement `LeanIn/Runtime/Leaf.lean:104` (`Hooks.retire`) | A finalizer registered after settlement runs through `start` on the caller's captured cleanup route with no counted slot and no publication; the model records only that it was invoked | Source review only; no current record observes a detached invocation | The runtime invocation is not instrumented, so `detachedInvoked` has no measured counterpart. Show the refusal branch creates no slot or publication and record the invocation without adding a production seam |

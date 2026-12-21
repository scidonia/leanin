# 16 — Machine-entry and native-driver spike (#188)

## 1. Status, pins, method, limits

**Status.** This is a time-boxed, scratch-only research report for issue #188. It evaluates
two directions for the compiled-machine executor: (a) re-expressing the executor's Lean-side
substrate as machine entries, with `EAsync`/`Task` demoted to reference semantics; and (b) a
native machine-entry/driver protocol boundary below the Lean object/lock/scheduler layer. It
records the current-path fit map, the GC/ownership/continuation/ABI constraints, the
owner-lane/stop/exit contracts, the expected cost movement anchored in the C275 64-connection
attribution, one bounded executable model, risks, and a go/no-go recommendation. It is
**docs-only**: no production Lean, C, runtime, compiler, API, test, benchmark or toolchain
change is made, no public awaitability row or refusal vocabulary changes, and **no supported
route, contract or proof obligation commitment** follows. All prototype and model artifacts
live in an external scratch directory outside the repository and are not committed. This
report is a research record, not a runnable setup recipe; its command transcriptions are
historical observations.

**Package note (2026-12-20).** The `c/sync_core.c` studied below now lives at `leanin-core/c/sync_core.c`; the runtime seam and abstract contract are in `leanin-core/`, the concrete models and C trace harnesses are in `leanin-core-proofs/`, and the #263/#278 formal route targets `leanin-core-proofs`. The historical observations and pins below are unchanged.

**Pins.**

- LeanIn worktree base: `eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea` (`wi/h188`).
- C275 measurement base: commit `3bd69674583395742d9953d97a94a9b7fa814949` (`3bd6967`),
  recorded in [`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20,
  [`bench/results/campaign-c275-3bd6967.md`](../../bench/results/campaign-c275-3bd6967.md)
  and [`bench/results/callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt).
- Lean toolchain: `lean-toolchain` is `leanprover/lean4:v4.35.0`; the recorded Lean version
  report is `Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit
  eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)`.
- Scratch artifacts: `MachineEntryModel.lean`, `model-run.log` and `model-run.exit` in an
  external uncommitted scratch directory outside the repository.

**Method and evidence classes.** Claims below are shaped by four evidence classes:

- **observed committed record** — C275's committed PERFORMANCE section, campaign sidecar and
  callgrind record on `3bd6967`, or issue #188's recorded comments (including the earlier
  scratch feasibility pass and the downstream H2 observation);
- **source anchor** — a `path:line` or `path:line-line` reading of the pinned tree;
- **scratch-model result** — output of the bounded external `MachineEntryModel.lean` under the
  recorded command; its Ir/rps movements are explicit model projections, not measurements;
- **reasoned judgement** — an architectural inference marked as such, with its assumptions.

**Limits.** The model is a single-threaded deterministic arithmetic model over embedded C275
numbers. It does not execute production macro emission, Lean scheduler code, carrier parking,
native I/O, concurrency, concurrent interleavings or any proof; it does not measure wall time
or throughput. Its projected ranges depend on deliberately stated per-bucket assumptions and
are not C275 measurements or performance thresholds. C275 itself was measured on a shared
host (`guanyin`), loopback, without CPU pinning, with callgrind over 2048 requests per label
and a few-percent nondeterminism in multi-worker repeats; no cross-run speedup or threshold is
claimed ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):5017-5037). The earlier issue #188
feasibility pass (`2af4234`) compiled extracted `Async.Op`/`Async.Machine` and ran a
hand-written single-thread ready-queue probe; it did not exercise production emission, carrier
parking, native I/O or cancellation cleanup, and is cited as prior evidence, not re-claimed as
new ([issue #188](https://github.com/scidonia/leanin/issues/188) comment, 2026-12-15).

## 2. Observed evidence and bounded model

### 2.1 Scratch executable model

The external scratch model `MachineEntryModel.lean` embeds the C275 w1/w8 totals, bucket self
Ir, named symbol Ir/call counts and paired rps medians for commit `3bd6967` with source
comments, reproduces the bucket shares and per-request Ir as an internal baseline control,
prints structured `H188MODEL|` rows for counts, mappings, retained bucket bounds and projected
movement, and rejects a deliberately wrong option-B assumption that removes the entire
loop/libuv/FFI bucket. Its internal controls exit nonzero on failure.

Historical command observation (scratch inputs uncommitted; not a runnable setup recipe):

```bash
cd /home/maren/.omp/wt/dag-0.27-5e824a3-run/worktrees/H188
systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0 -- \
  nix develop -c lake env lean --run \
  /home/maren/.omp/wt/dag-0.27-5e824a3-run/spikes/h188/MachineEntryModel.lean
```

Recorded exits and output summary:

- Two initial invocations exited 1 on the model's own controls while its integer rounding was
  corrected: `H188MODEL|check|baseline_consistency=failed` (bucket-share sum tolerance) and
  then `H188MODEL|check|options_valid=false|wrong_option_rejected=true` (rounded bound
  comparison). No repository file was involved.
- The final invocation exited 0 on Lean 4.35.0 and printed the following rows (output retained
  in the external scratch `model-run.log`; the full row set is reproduced in section 12):

```text
H188MODEL|control|baseline_consistency=ok|sum_w1=21910508|sum_w8=69350330|shares=ok|ir_per_req=ok|context_symbols=ok|counts=ok|mutant_full_loop_removal=rejected
H188MODEL|baseline|shape=w1|commit=3bd6967|workers=1|totalIr=21910508|irPerReqX10=106985|heap_bp=3143|locks_bp=888|sched_bp=141|loop_bp=4135|other_bp=1692|context_handoff_bp=0|rpsX10=1224197
H188MODEL|baseline|shape=w8|commit=3bd6967|workers=8|totalIr=69350330|irPerReqX10=338625|heap_bp=3424|locks_bp=1523|sched_bp=926|loop_bp=3099|other_bp=1029|context_handoff_bp=1488|rpsX10=503153
H188MODEL|counts|name=current|shape=w8|basis=callgrind_calls_2048req_scaled_x100|routeCells=209|items=203|contexts=2410|callbacks=212|ownerChecks=1595|queueHops=420|wakeHops=1887|marks=493|decrefs=12996
H188MODEL|option|name=A|shape=w1|removed_bp=49-113|retained_bp=9887-9951|rps_proj_x10=1230225-1238189|basis=model_projection_not_measurement
H188MODEL|option|name=A|shape=w8|removed_bp=364-881|retained_bp=9119-9636|rps_proj_x10=522160-551763|basis=model_projection_not_measurement
H188MODEL|option|name=B|shape=w1|removed_bp=71-113|retained_bp=9887-9929|rps_proj_x10=1232951-1238189|basis=model_projection_not_measurement
H188MODEL|option|name=B|shape=w8|removed_bp=979-2048|retained_bp=7952-9021|rps_proj_x10=557757-632738|basis=model_projection_not_measurement
H188MODEL|status|ok
```

Model counts are C275 call counts per 2048 requests scaled by 100 (for example
`np_route_cell_acquire` 4,288 calls → 209 per request-hundredths; `Task.Item.ofAction` 4,160 →
203; `ctx_acquire` 49,358 → 2,410; `Task.Item.fireWith` 4,351 → 212; `ctx_owner_check` 32,658
→ 1,595; `Deque.push`+`Deque.pop` 8,601 → 420; `np_uv_ctx_wheel_wake` 38,646 → 1,887;
`lean_mark_mt` 10,100 → 493; `lean_dec_ref_cold` 266,150 → 12,996). Option A leaves these
measured run counts unchanged and changes the payload cost per item; option B models 30–65%
of the native context/owner/wake handoffs moving out of Lean, leaving item, callback,
route-cell, mark and decrement counts unchanged in the model. All projected movement ranges
are **model projections**, not observations of an implementation.

### 2.2 Current C275 evidence (observed committed record)

Measured on `3bd6967`:

- 64-connection async echo median throughput is 122.4k rps at 1 carrier and 50.3k rps at 8
  carriers; same-cycle ceiling control is 0.89–1.41M rps, and ceiling/LeanIn rises from
  9.60–10.36 at w1 to 22.84–26.62 at w8 ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4721-4729;
  [`campaign-c275-3bd6967.md`](../../bench/results/campaign-c275-3bd6967.md):333-340).
- Server CPU per request grows 5.31 → 44.30 µs/request while client CPU stays flat at
  0.830–0.864 s ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4734-4751;
  [`campaign-c275-3bd6967.md`](../../bench/results/campaign-c275-3bd6967.md):341-365).
- Callgrind total Ir/request grows 10,698.5 → 33,862.5 (repeat 10,688.3 → 33,795.6). Bucket
  shares at w1 → w8: heap/refcount/GC 31.43% → 34.24% (6,887,421 → 23,745,678 self Ir),
  locks/syscalls 8.88% → 15.23% (1,945,170 → 10,558,744), scheduler/executor 1.41% → 9.26%
  (309,712 → 6,420,167), loop/libuv/FFI 41.35% → 30.99% (9,060,069 → 21,489,725), other
  16.92% → 10.29% (3,708,136 → 7,136,016)
  ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4791-4826;
  [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):79-87,1181-1189).
- At w8 the four named context-handoff symbols total 10,320,557 self Ir, about 14.9% of
  69,350,330: `ctx_acquire.part.0.constprop.0` 4,615,433 / 49,358 calls, `ctx_owner_check`
  2,377,320 / 32,658, `np_uv_ctx_wheel_wake` 2,486,457 / 38,646, `ctx_release.part.0`
  841,347 / 49,491 ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4854-4857;
  [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1193-1212).
- Other w8 named costs: `lean_dec_ref_cold` 5,569,432 / 266,150 calls, `lean_mark_mt`
  5,409,975 / 10,100, `mi_free` 4,032,668 / 201,930, `lean_alloc_small_object_core` 2,489,824
  / 145,900, `lean::lean_del_core_other(...)` 1,853,923 / 31,585, `pthread_mutex_lock`
  3,678,358 / 105,086, `uv_mutex_lock`/`uv_mutex_unlock` 606,186 each / 86,598; scheduler
  `popInject` lambda 891,291 / 4,313, `tryPushInjectRaw` lambda 788,992 / 4,288, `stealInto`
  282,480 / 4,708, `carrierShift` repeat loop 884,839
  ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4843-4864;
  [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1191-1236).
- Caller arcs at w8 include `lean_dec_ref_cold` from `popInject` lambda 17,202,
  `tryPushInjectRaw` boxed 17,152 and lambda 12,864, `stealInto` 9,416; allocation arcs from
  `recvRawTicket` 14,784, `freshTicket` 12,672, `Deque.pop` 12,569, `Deque.push` 8,576,
  `np_route_cell_acquire` 8,448, `Task.Item_ofAction` 4,160, `popInject` 4,313,
  `tryPushInjectRaw` 4,288; and `lean_mark_mt` from `lean_st_ref_swap` 9,520 calls
  ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4877-4916). `np_ctx_raw_register_t` and
  `np_ctx_raw_take_t` stay constant at 4,160 calls each from w1 through w8
  ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4902,4907). Async stop/cancel symbols are each
  below 0.1% of total self Ir, combined 0.13–0.32%; cps-w1 main stop/cancel symbols total
  about 6.6% (`removeStopHook` alone 3.90%) ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4917-4921).

**C275 decision and prerequisites (observed committed record).** C275 chose another bounded
optimization of the multi-carrier shared-executor dispatch/wake path before #261 slice B or
#188, targeting `popInject`/`tryPushInjectRaw`/`stealInto` per-item ST-ref/mark_mt and
allocation/Deque churn plus cross-carrier context handoff, and left #188 to be revisited if
that bounded change leaves a material multi-worker penalty or when trusted-base alignment
becomes the priority; prerequisites #185/#186 stand
([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4983-5014;
[`campaign-c275-3bd6967.md`](../../bench/results/campaign-c275-3bd6967.md):435-470).

**Downstream context recorded on issue #188 (not a LeanIn measurement).** A downstream
H2 observation recorded in an issue #188 comment (2026-12-19) reports an inline H2 server
profile of about 658k Ir/req versus h1-shared 57k, with H2 core+route only about 4.7% and
runtime/stop-item/IO.Ref/allocation plus response delivery (86–87% of the route span:
blocking-pool `openReader` and per-piece awaited writes) dominating before a separate
`#261A` optimization; multi-carrier `h2-shared-n` declined from 7.82k at n=1 to 4.62k at n=8
with about 1.8 server cores busy. Those figures are downstream observations recorded on
[issue #188](https://github.com/scidonia/leanin/issues/188), not C275 measurements or LeanIn
thresholds or claims, and they do not substitute for C275's attribution in this report.

## 3. Substrate-free seam: current fit map

**Evidence class: source anchors; the absence of a dependency cycle in a standalone probe is
prior issue #188 evidence (2026-12-15).**

The neutral machine representation already exists and names no LeanIn scheduler or task type:

- `CompletionOf ε α` has exactly `done : α → IO Unit` and `fail : ε → IO Unit`;
  `AbortDestination := IO.Error → IO Unit` is separate and `unscoped` rethrows the reason
  ([`LeanIn/Async/Machine.lean`](../../LeanIn/Async/Machine.lean):49-66).
- `MachineEntryOf ε α := Op.Interface → CompletionOf ε α → IO Unit` and `MachineEntry`
  specialize the `IO.Error` form ([`LeanIn/Async/Machine.lean`](../../LeanIn/Async/Machine.lean):68-74).
- `Op.Interface` is four callback operations `readFn`, `sendFn`, `sendAllFn` and `closeFn`
  ([`LeanIn/Async/Op.lean`](../../LeanIn/Async/Op.lean):12-16).
- `Machine.Awaitable ρ op α` and `Machine.awaitOp` are the backend-neutral awaiting seam
  ([`LeanIn/Async/Machine.lean`](../../LeanIn/Async/Machine.lean):78-114).
- `Std.Async.StdAsync` is the working second backend: it imports only `Std.Time`,
  `Std.Async.Basic` and `LeanIn.Async.Machine`, drives a `MachineEntry`, and its `Awaitable`
  instance uses route `Unit` with `Std.Async.Async` operations
  ([`LeanIn/Async/StdAsync.lean`](../../LeanIn/Async/StdAsync.lean):3-5,89-127).

The CPS leak is narrow and located in the production LeanIn adapter, not in the neutral
representation:

- Direct `LeanIn.Async.awaitOp` mints a `Task.Cancel` and calls `op.step` with `Ctx.unbound`
  and the caller's push ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):299-302).
- The compiled non-pinned `Awaitable` instance allocates an atomic delivery word and
  `Cancel.freshCleanup`, wraps every pushed `Task.Item`, builds an ownerless `Task.Ctx`, calls
  `op.step`, and arbitrates result/failure/throw once
  ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):331-377).
- `LeanIn.Async.Op.leanIn` builds the `Op.Interface` over a `Runtime.Conn` and clock
  ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):3902-3910).
- Generated entries emit `name.St`, `name.step`, `name.run`, `runWithAbort`,
  `spawnWithAbort` and `spawnAwaitWithAbort`; the spawn runners allocate a
  `RawCell (Except ε R)` and push `Task.Item.ofAction`, or push the direct completion with no
  cell ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):3724-3846). Await lowering emits
  `Machine.awaitOp` for non-pinned machines and `(PinnedConn.route c).awaitOp` for pinned
  bodies ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):2465-2472,2550-2566), with the
  channel/sync/select ready-attempt fallback helper at `2324-2332`.
- `RawCell` is a `Std.Mutex`-guarded result/waiter list; `selectRaw` adds a mutex-guarded
  winner boolean; `timerRaw` resolves through `Task.Item.ofAction` on the executor push
  ([`LeanIn/Runtime/VM.lean`](../../LeanIn/Runtime/VM.lean):74-146,148-165,166-188).
- `Join` is a Lean waiter list plus a native external one-shot value cell; `Join.deliver`
  enqueues the waiter continuation as an item with context rebound at the firing index, and
  `Join.onReady` runs inline when the value is already published
  ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1491-1534,1537-1574,1604-1611,1665-1694,1714-1745).
- `Task` is a `Join` cell plus a `Cancel` token; `Async.spawn` allocates both and pushes an
  `Item.ofIndexed` through the parent route; `Async.await` is `Join.onReady`
  ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1832-1836,1910-1916,1973).
- `Ctx` carries the cancel token, local/shared routes, optional owner-stop capability, opaque
  owner state, executor token, worker metadata and ambient local
  ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1232-1299); `Item` is a token plus
  an action indexed by firing worker, and `Item.fireWith` is the single cancellation check
  before a step ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1075-1113,1133-1153).

What must remain below a machine-entry seam, because the current machine entry does not supply
it and no state machine can supply it for itself:

- **Runnable-work ownership and admission:** the executor owns per-worker pools, the shared
  inject list/deque, per-worker pinned lanes and the owner-poll sink; admission closes under
  `stopping` in `tryPushInjectRaw`, `popInject` pops with a mirror fast check, and pinned
  admission is guarded by `PinnedCell` under its submission mutex
  ([`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):881-936,1459-1486,1619-1690;
  [`c/pinned_cell.c`](../../c/pinned_cell.c):1-38).
- **Atomic completion registration and right-carrier wake:** `Join.onReady`/`deliver` and the
  native value cell publish first-wins with release/acquire and hand a waiter item to the
  resolver's or recorded owner's route; `signalLocalReady`, `commitStopItemCore` and
  `PinnedCell` publish readiness and wake the parked owner
  ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1527-1535,1604-1611,1703-1745;
  [`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):842-864,1330-1412;
  [`c/netuv.c`](../../c/netuv.c):636-727).
- **Carrier park and loop wake:** a carrier parks on the executor condition variable in
  `Executor.park` or drives/polls its native loop and parks in `Driver.carrierShift`; a
  cross-thread wake reaches a loop parked in libuv through `np_uv_ctx_wheel_wake` and the
  installed carrier wake ([`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):1658-1690;
  [`LeanIn/Runtime/Driver.lean`](../../LeanIn/Runtime/Driver.lean):63-88;
  [`c/netuv.c`](../../c/netuv.c):6158-6174).
- **libuv/native I/O, raw registry and ticketed submissions:** the shim records libuv events
  and never runs Lean continuations from libuv callbacks; Lean drains events through
  `dispatch` and raw completions are stored/taken by ticket
  ([`c/netuv.c`](../../c/netuv.c):1-38,1629-1693,1820-1860;
  [`LeanIn/Runtime/Io.lean`](../../LeanIn/Runtime/Io.lean):3818-3835,5122-5163,8803-8834,9386-9411).
  Note precisely: the `c/netuv.c` header says the file never calls `lean_apply_*`
  ([`c/netuv.c`](../../c/netuv.c):1-14), but external-class `foreach` callbacks do call
  `lean_apply_1` at [`c/netuv.c`](../../c/netuv.c):588,681,793,799; the accurate statement is
  that libuv callbacks only record events and do not invoke Lean continuations, while GC
  traversal callbacks call `lean_apply_1`.
- **Stock `Task`/`Promise` carrier launch and blocking pool:** carriers launch through
  `IO.asTask ... Task.Priority.dedicated` ([`LeanIn/Runtime/Basic.lean`](../../LeanIn/Runtime/Basic.lean):498-518),
  and the blocking pool reaches stock `Task`/`Promise` directly as recorded in
  [`docs/proof-strategy.md`](../proof-strategy.md):65. A machine-entry executor still needs
  a carrier launch mechanism and a blocking-pool seam; these are trusted TCB entries unless
  separately replaced.

The earlier issue #188 feasibility comment reports that the neutral representation compiled
standalone, `RawCell`/`selectRaw` extracted unchanged, and a hand-written `.State`/`.step`
probe over a single-thread ready queue ran spawn/resume, error delivery and first-ready select
in both orders, and it records the seam verdict: a runnable machine state plus a delivery
route, with the scheduler generic over the runnable payload; `Join`'s implementation type
need not survive, its synchronization contract must; carrier park is a different operation
from machine suspension; and below the kernel libuv submission/poll, ticket ownership, native
marking and stock `Task`/`Promise` remain ([issue #188](https://github.com/scidonia/leanin/issues/188)
comment, 2026-12-15; prior scratch evidence, not re-claimed here).

**Fit-map consequence (reasoned judgement).** Option (a) is structurally feasible as a Lean
kernel: machine entries and a generic runnable payload can replace `Task.Async`/`Ctx`/`Item`
wrappers at the scheduling boundary while `EAsync`/`Task` remains reference semantics,
controls harness and current executor substrate (the workplan records that role in
[`docs/async-workplan.md`](../async-workplan.md):9-17,79-82). The bootstrap is not a cycle in
the state machine but in ownership: one must keep or rewrite runnable-work ownership, atomic
completion registration, right-carrier wake, carrier park, libuv/native I/O and stock
`Task`/`Promise` launch/blocking pool below the new kernel.

## 4. Options (a) and (b): boundary, ownership, and what stays where

### 4.1 Option (a) — Lean-side substrate re-expressed as machine entries

**Shape (reasoned judgement over source anchors).** A compiled machine entry is the runnable
payload: the executor queue holds a machine entry record (state value plus done/fail/abort
destinations plus delivery route) rather than a `Task.Item` carrying a `Task.Async` closure
and `Cancel` token. A delivery route carries the target carrier/owner lane and admission
rules. `EAsync`/`Task` stays as reference semantics, the controls' harness and the CPS
baseline; a statically typed `StdAsync`-like backend can still drive a `MachineEntry`
([`LeanIn/Async/StdAsync.lean`](../../LeanIn/Async/StdAsync.lean):109-127). The seam does not
need a new public awaitability or classifier form if the generated machine entry is the
existing `MachineEntryOf`/`runWithAbort` shape; generated `spawn`/`spawnAwait` and await
lowering would need a new internal runner side by side with the existing `RawCell`/`Task.Item`
path during migration ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):3824-3846,2324-2332,2465-2472,2550-2566).

**What stays in Lean under option (a).** Scheduler policy (queue order, steal choice, LIFO
allowance, park timing), cancellation claims and cleanup choreography, typed outcomes,
route/owner-lane selection and lifecycle, finalizer precedence, compiler emission and the
public surface remain in Lean, consistent with D38 §1 and §10
([`docs/design/13-runtime-contract.md`](13-runtime-contract.md):49-85,1924-1949). The C shim,
libuv, native sink/semaphore/lane-handoff/PinnedCell storage and the stock `Task` launch/blocking
pool remain below unchanged.

**What remains below the machine layer.** The kernel needs: runnable-work ownership and
admission (executor inject, per-worker lanes, pinned lane); atomic completion registration and
first-wins publication (`Join` value cell / `RawCell` / `Ticketed` raw registry); right-carrier
wake and carrier park (`Executor.park`, `PinnedCell`, `np_uv_ctx_wheel_wake`); and native I/O
plus ticket ownership (`c/netuv.c`, `Runtime.Io`). `Join`'s implementation type can disappear
while its synchronization contract is restated per completion shape (ready-inline vs parked
rebind, spawn join vs spawn-await); the earlier issue #188 comment records that contract
requirement ([issue #188](https://github.com/scidonia/leanin/issues/188) comment, 2026-12-15).

**Critical constraints for option (a).**

- **GC/ownership:** every machine entry published to a queue or route becomes reachable from
  another thread and must be marked `lean_mark_mt` before its release publication, with an
  owned reference transferred exactly once and a refused handoff returned/dropped once;
  external shells obey the D38 §2/§3 rules
  ([`docs/design/13-runtime-contract.md`](13-runtime-contract.md):87-256,258-316). Replacing
  `Task.Item` with a machine entry does not make its state, captures, byte arrays or
  continuation closures non-Lean objects; GC and refcounting still traverse them.
- **Continuation capture/rebinding:** a resumed continuation must carry its cancellation
  token and rebind route/owner identity at the firing worker index (`Item.ofDeferred`/
  `Ctx.rebind`; [`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1078-1086,1232-1299,1377-1415,1491-1507,1604-1611).
  Dropping `Ctx` cannot drop the token, owner identity, stop capability or route rebinding
  contract.
- **Owner-lane/stop:** the pinned owner-lane commit and stop-registration protocol is not
  represented by the bare `MachineEntryOf` signature; a machine entry delivered to a pinned
  owner must go through `PinnedConnRoute`'s registration/commit/refusal discipline or an
  equivalent capability (§6).
- **No allocation/drop/callback under native locks:** the existing native cores and D38 §7
  forbid Lean allocation, finalizing drops, `lean_apply_*` and wake resolution under native
  locks ([`docs/design/13-runtime-contract.md`](13-runtime-contract.md):811-879). Moving queue
  entries to native storage that stores machine entries inherits this rule.

### 4.2 Option (b) — native machine-entry/driver protocol boundary

**Smallest plausible boundary (reasoned judgement over source anchors).** Keep Lean state-step
execution, typed outcomes, cancellation/finalizer policy and owner-lane policy in Lean; give
the native layer a narrow driver protocol over an opaque runnable-entry handle/record with:

- an owned/borrowed Lean payload reference (the machine state plus its done/fail/abort
  continuations or a reference to a delivery descriptor) with the D38 ownership rules;
- native owner-local queue and foreign push operations with admission and an owner/route tag;
- a native completion-registration/one-shot-claim primitive that preserves the stop-vs-complete
  arbitration and can return a refused commit without running caller code;
- a native loop/context handle and wake primitive, with all Lean callbacks (machine step,
  completion, continuation) invoked only by a Lean carrier step after a native lock is
  released, never from a libuv callback or under a native lock.

That boundary can move queue storage, locks, refcount/mark bookkeeping, readiness/wake
publication and cross-carrier context handoff below Lean, but it must expose the same
owner-lane, stop/close, refusal, late-completion, exactly-once settlement and drain semantics
that Lean currently states. Passing an arbitrary `IO Unit` callback or Lean closure into a
libuv callback or calling it under a native lock would be a boundary change, not an
optimization, and is excluded by D38 §7.

**What stays in Lean under option (b).** State transitions themselves: every machine step is a
Lean function over the Lean state and connection/interface, so Lean state-step execution and
its type/effect semantics remain. Typed outcomes, abort destination, cancellation/cleanup
choreography, owner-lane identity and route selection, finalizer precedence, public API and
`StdAsync` reference driver remain Lean ([`LeanIn/Async/Machine.lean`](../../LeanIn/Async/Machine.lean):43-114;
[`docs/design/13-runtime-contract.md`](13-runtime-contract.md):49-85). Moving scheduler,
cancellation or route policy into native code is a non-goal of D38
([`docs/design/13-runtime-contract.md`](13-runtime-contract.md):1924-1949) and would be a
separate contract decision, not part of this boundary.

**What neither option removes.** Lean state-step execution; libuv's loop and syscalls; OS
scheduling and thread parking; Lean GC/refcount/marking for live machine states, payloads and
byte arrays; the connection/socket state and data copying; and the C11/Lean-runtime/ABI
assumptions. Option (b) adds native protocol/queue/waiter/route state to the trusted base and
therefore increases, not decreases, the handwritten native surface that must be modelled and
tested, even though it may remove Lean wrappers and let some loop-context handoff stay native.

## 5. GC, ownership, continuation, ABI and TCB constraints

**Evidence class: source anchors and D38/TCB records; obligations and assumptions are not
discharged by this report.**

### 5.1 Publication, ownership and external shells

The D38 contract states the required rules for any published machine entry or runnable record
([`docs/design/13-runtime-contract.md`](13-runtime-contract.md):87-256,258-316):

- **Borrowed vs owned references:** borrowed references last only for the synchronous call
  and may not be stored or consumed; owned references transfer one counted reference and are
  retained/stored/dropped exactly once on every return path; a refused borrowed publication
  neither retains nor drops it, and a refused owned handoff returns the same reference
  without dropping it (`13-runtime-contract.md`:87-121). A pre-mark on refusal may leave the
  MT bit set only on a live object per the per-argument ledger (`:128-149`, pre-mark on
  refusal `:134-137`).
- **Mark before publication:** a non-scalar Lean payload reachable from another thread must
  be marked `lean_mark_mt` before the store that publishes it; marking is not ownership and
  the receiver must not rely on marking after publication (`:105-108`). A runnable record whose
  step/continuations are captured in a Lean callback closure must be marked and owned before
  being placed on a cross-thread route.
- **External shells, classes, foreach, finalizer and quiescence:** a native shell exposed as a
  Lean external object registers its class once (thread-safe/idempotent) with a non-null
  `foreach`; a shell whose class does not reach Lean children through `foreach` uses the
  **empty foreach** and payloads behind the shell are marked/retained only by the explicit
  publication protocol (`:109-114`). `destroy` is idempotent and tombstoning; finalizer runs
  the same residual release path at GC quiescence, exactly once; an explicit destroy followed
  by a finalizer releases residual payloads once, not twice (`:115-120`). Publication/marking
  after destroy is refused (`:121-123`).
- **Native precedent and the raw-registry caveat:** `c/sync_core.c` registers non-null empty
  `foreach`, marks shells at creation, marks/retains borrowed payloads only on enqueue and
  returns detached waiter lists for Lean to resolve outside the core lock
  ([`c/sync_core.c`](../../c/sync_core.c):14-34,136-159); `c/pinned_cell.c` explains why every
  queued payload is marked before C takes it and stores/releases outside its lock
  ([`c/pinned_cell.c`](../../c/pinned_cell.c):1-38). The native external route/value cells in
  `c/netuv.c` mark published descriptors before release CAS and report children in `foreach`
  ([`c/netuv.c`](../../c/netuv.c):542-630,636-727,729-837). The raw registration paths mark
  explicitly: an accepted non-scalar callback stored in a ticketed primary or overflow slot
  (`np_ctx_raw_register_t`) or in the legacy key-only table (`np_ctx_raw_register`) is
  marked with `lean_mark_mt` under `raw_lock` before publication, while scalar and
  refused/discarded callbacks are not marked, and the direct slot path also marks
  (`direct_insert_checked_locked`). At the pinned research tree,
  `np_ctx_raw_register_t` stored an owned closure under `raw_lock` without a visible
  `lean_mark_mt` call ([`c/netuv.c`](../../c/netuv.c):1629-1693) and the raw-registry note
  described stored continuations as single-threaded/exclusive
  ([`docs/notes/LeanIn_RawRegistry_Theory.md`](../notes/LeanIn_RawRegistry_Theory.md):43-47);
  the registry remains an ownership/refcount boundary rather than a Lean reference, and its
  ownership invariants are unchanged. A native machine-entry/waiter boundary must settle
  explicitly whether its stored continuations are single-threaded/exclusive or marked
  shared; it must not assume one path covers the other.

### 5.2 Continuation capture, rebinding, stack/rooting and callback reentrancy

- **Continuation capture:** a compiled machine carries `__asyncDone : CompletionOf ε R` and
  `__asyncAbort : AbortDestination` in every state; the step takes the current state and
  invokes callbacks ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):3313-3334,3724-3758).
  A suspended continuation is a Lean closure/object (for example `Task.Item.act`, a
  `RawCell` waiter or `Join.Waiters` entry) and cannot be treated as a bare C function
  pointer; when moved across carriers it must keep its Lean object ownership.
- **Rebinding:** a continuation delivered by another worker is re-bound at the firing index;
  the route comes from the firing worker and the token from the waiter
  ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1604-1611,1377-1415). The owner
  identity is an opaque executor token plus normalized worker index and a runtime lane
  registration, not an OS thread id or writable `worker` field
  ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1225-1299,1417-1471;
  [`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean):1788-1797).
- **Stack/rooting across C calls:** Lean values held by native code across a C call must be
  rooted by owned references and marked before another thread can observe them; the C shim
  passes owned/borrowed `lean_object*` references under the Lean FFI convention (for example
  `np_ctx_raw_register_t` receives an owned closure and either stores or `lean_dec`s it,
  [`c/netuv.c`](../../c/netuv.c):1629-1693). No Lean stack frame can be relied on while the
  value is parked in native storage.
- **Callback reentrancy:** current libuv callbacks only record events and Lean drains them;
  no Lean allocation, `lean_apply_*`, finalizing drop, cell resolution or wake routing occurs
  under a native lock ([`c/netuv.c`](../../c/netuv.c):9-14;
  [`docs/design/13-runtime-contract.md`](13-runtime-contract.md):811-879). Any native driver
  that calls machine steps must invoke them on a Lean carrier after releasing native locks
  and on a permitted boundary, not as a reentrant callback from libuv or inside a native
  mutex.

### 5.3 Thread identity, ABI/FFI layout and TCB growth

- **Thread identity:** owner-lane checks compare the opaque firing identity and the runtime's
  registered lane; `Ctx.matchesCurrentOwnerStop` requires the recorded identity, executor
  token, capability and thread lane to agree ([`LeanIn/Task/Basic.lean`](../../LeanIn/Task/Basic.lean):1417-1455).
  Capability is separate from scheduling metadata (`:1246-1265,1289-1297`). A native driver
  must carry and re-derive the same identity, not a bare worker number.
- **ABI/FFI layout:** Lean object representation, scalar boxing, owned extern argument
  convention, external-class registration and finalizer quiescence are trusted platform/ABI
  assumptions in D38 (`c11AtomicOrdering`, `c11AtomicLifetime`, `leanRuntimeAbi`,
  `leanRuntimeGc`, `compilerFfiLayout`; [`docs/design/13-runtime-contract.md`](13-runtime-contract.md):1241-1245).
  No compiler/FFI or source-semantics argument is supplied by the model (`:1245`).
- **D38 obligations and TCB:** all eight refinement obligations remain open and undischarged
  (`objectOwnership`, `atomicPublication`, `waiterProtocol`, `boundedPrimitives`,
  `closeDrainVocabulary`, `callbackBoundary`, `ioCapabilitySeam`, `leanPolicyBoundary`;
  [`docs/design/13-runtime-contract.md`](13-runtime-contract.md):1828-1861;
  [`docs/proof-strategy.md`](../proof-strategy.md):95-155,184,201). Option (a) keeps the
  existing native seam and adds Lean-side representation changes; if machine entries carry
  new ownership/publication rules, the existing obligations need new model/controls rather
  than discharge. Option (b) would add a native driver/queue/waiter/route state machine to
  the trusted C surface; its atomic publication, lock scope, ownership handoff, external
  class/foreach/finalizer, callback boundary and I/O context handoff would become new
  obligations and a new/broader TCB row. Leaving policy in Lean preserves `leanPolicyBoundary`;
  moving cancellation, route or typed-outcome policy native would violate the D38 §10 non-goal
  and require a separate decision (`13-runtime-contract.md`:1924-1949). No obligation, TCB
  row or P8/D30 status changes in this report.

## 6. Owner-lane, stop and exit semantics per completion shape

**Evidence class: source anchors and MA contract records.** The pinned-body entry-point
boundary table is in [`docs/design/12-machine-spec.md`](12-machine-spec.md):154-166, with the
documentation property "awaiting is pinned; sub-completions of awaited machine forms may land
off-lane" at `:144`; MA1–MA11 pin the public behavior in
[`tests/machine-await-contract.md`](../../tests/machine-await-contract.md).

### 6.1 Completion shapes and synchronization contracts

| Shape | Synchronization contract | Carrier park vs machine suspension |
| --- | --- | --- |
| **Direct machine call** (`callee.run ...`) | Callee's `runWithAbort` runs inline on the same worker with caller's completion and inherited `__asyncAbort`; no cell; typed failure stays in `fail`, transport abort invokes inherited destination directly ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):2589-2598; machine spec `12-machine-spec.md`:157). | Caller step stays on the worker; no carrier park. |
| **Spawn join** (`spawn` + `RawCell.await`, or immediate single-use collapse) | `spawnWithAbort` allocates a `RawCell (Except ε R)` and pushes `Item.ofAction`; `RawCell.await` runs inline if already resolved or parks its waiter closure; a parked join resumes as an item pushed by the resolving thread, and in a pinned body the join lowers through `commitStart`/`commitStart2`/owner-stop registration ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):3824-3838; [`LeanIn/Runtime/VM.lean`](../../LeanIn/Runtime/VM.lean):74-146; [`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean):3005-3053). Child transport abort leaves the cell unresolved. | Parked join is a machine suspension: caller step returns and a continuation waits; carrier park is separate (`Executor.park` / loop poll). |
| **Spawn-await** | Child's terminal step calls caller's continuation inline on the completing thread with no cell; pinned body lowers through `commitStart2` so done and fail commit to the owner lane, and a refused commit runs no caller code ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):3839-3846; [`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean):2897-2957,3038-3053). | Caller residue is a completion continuation; the completing carrier runs inline when non-pinned, owner-committed when pinned. |
| **Op-route await** (`Machine.awaitOp`/`(PinnedConn.route c).awaitOp`) | Non-pinned compiled instance guards a `Task.Async` with an atomic first-wins delivery word and wrapped pushed items under an ownerless context; pinned body registers `closedStopItem abort` before starting and commits the continuation through the stop registration ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):331-377; [`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean):3005-3021). Ready channel/mutex/semaphore/select paths continue in-step without registration; fallback keeps the wrapper (`docs/design/14-direct-machine-fast-path.md`:28-29,48-50,121-122, D39 status/deferral at `:1-20,473-484`). | Wait state parks on a task/cell; `Executor.park` records the carrier on the executor condvar and loop wake is native (`Executor.lean`:1549-1580; `c/netuv.c`:6158-6174). |
| **Finalizer entry** | Body/finalizer protocol uses `finallyDirect` for machine calls/direct entries and counted cleanup `finallyEntry`/`finallyEntryPinned` for shared/pinned entries; first body terminal starts the finalizer once; finalizer typed failure beats body value/typed failure; finalizer abort beats body outcome; cancellation before registration runs no finalizer, after registration runs counted cleanup once ([`LeanIn/Async.lean`](../../LeanIn/Async.lean):400-566; binding requirements at machine spec `12-machine-spec.md`:182-198). | Finalizer may suspend/yield as its own machine; counted cleanup belongs to the token/scope, not the carrier. |
| **Select / Native sync waiters** | `Runtime.select` first-ready cell/timer arms — extended with retained submitted-operation (`SelectArm.submitted` over opaque `Submitted`) and absolute clock deadline (`SelectArm.deadline`) arms and the owner-lane `selectOwner` entry with preflight validation, typed `OwnerArmRefusal` refusals, atomic shared submitted claim/claim-before-pendingWin and competing-consumer outcomes (one consumer receives a retained value, a second gets `none` or refuses), loser withdrawal without per-command cancellation and no lossless-cancelable receive promise — plus `Task.Join` cells; `Task.Sync` channels/semaphores hold native waiter nodes and Lean routing/stop-commit; no new compiler form, classifier name or `Awaitable` instance and no C-source or weak-memory claim is added ([`LeanIn/Runtime/VM.lean`](../../LeanIn/Runtime/VM.lean):238,367,402,409,460-464,482,771-775,810-822; [`c/sync_core.c`](../../c/sync_core.c):1-34; [`LeanIn/Task/Sync.lean`](../../LeanIn/Task/Sync.lean):367-404). | Waiters are parked on native primitives/cells; carriers may park on executor/loop until a completion item is routed. |

### 6.2 Pinned owner-lane, stop/close/cancel and exactly-once settlement

- **Owner identity and admission:** `PinnedEnv` stores the owner worker, executor token and
  owner/foreign/admission pushes ([`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean):418-463);
  `PinnedConn.requireOwner` refuses an absent or foreign firing-lane identity before socket
  work (`:1788-1797`). `PinnedConn.route.run` checks owner, binds the fired owner-lane
  context into the handed `PinnedConn`, and places the body through `Pinned.placeOn
  env.owner .strict` (`:3060-3072`); `placeOn` installs one first-wins atomic settlement
  shared by close, body outcome and strict refusal, registering a closed item before starting
  the body ([`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean):1669-1723).
- **Pinned await/commit:** `pinnedAwaitOp`, `pinnedCommitStart` and `pinnedCommitStart2`
  register `closedStopItem abort` before starting. A refused registration invokes `abort
  closedError` inline once; a live registration commits the continuation as an item on the
  owner lane through the stop registration; a refused commit means the stop section already
  owns settlement, so no caller code runs on the completing carrier
  ([`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean):2993-3053). MA1–MA2 pin the
  owner-lane route and foreign-step refusal; MA3–MA7 pin ready-inline vs parked rebind and
  owner-lane restoration for op await, spawn join, spawn-await and typed failure
  ([`tests/machine-await-contract.md`](../../tests/machine-await-contract.md):38-232).
- **Stop publication and registration:** `Executor.stop` first closes admission on every
  `PinnedCell` under its submission mutex, then in one shared-cell section pushes every
  `stopHooks` settlement onto its owner's pinned lane via `PinnedCell.pushAfterClose`, sets
  `stopping` and clears the hook list, publishes the mirror and notifies all parked carriers;
  outside that section it runs the installed carrier wake ([`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):1459-1486).
  `onStopItem` registers while not stopping, or from an admitted lane after close; other
  callers get `none` and settle inline ([`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):1258-1294).
  `commitStopItemCore` retires the registration and appends the item in one transition; a
  pre-close registration already taken by stop is gone, so the late commit is refused and
  exactly one settlement reaches the owner; owner-origin commit uses the lock-free private
  append and no wake, foreign-origin uses the submission mutex, readiness publication,
  broadcast and installed carrier wake ([`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):1330-1412).
- **Close/stop/cancel after claim and late completion:** a typed/abort claim is first-wins;
  after a stop claims settlement, a late completion commit is refused and invokes no caller
  code; MA8/MA10/MA11 pin stop while parked on op-route await, spawn join and spawn-await with
  abort once, cleanup once before settlement, no late caller action and no repeated
  settlement/cleanup ([`tests/machine-await-contract.md`](../../tests/machine-await-contract.md):269-420).
  MA9 pins scope cancellation delivering a typed outcome whose handler entry, cleanup
  registration and cleanup execution run on the owner lane with cleanup before settlement.
  `Runtime.Io.stop` preflights the pinned-group order (executor stop then Io stop), aborts
  carrier loops rather than stopping their contexts so cleanup can still submit, and drains
  raw/timer/parked work ([`LeanIn/Runtime/Io.lean`](../../LeanIn/Runtime/Io.lean):6464-6542).
- **Drain/exit:** `Executor.drainAfterStop` drains through `takeFor`/`fireMetered` until
  empty, then destroys the worker's `PinnedCell` at owner exit; the shell finalizer is the
  fallback at quiescence ([`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):1941-1963;
  [`c/pinned_cell.c`](../../c/pinned_cell.c):35-38). A caller-driven loop that does not reach
  owner exit is reclaimed by the finalizer (`Executor.lean`:1937-1940).
- **Carrier park is a different operation from machine suspension.** `Executor.park` records
  the parked thread on the executor condition variable after checking pool, pinned-ready and
  local-ready words, shared list and stopping under that cell; `Driver.carrierShift` calls
  `takeFor`/`fireMetered`, drives the loop once, then parks ([`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean):1658-1690;
  [`LeanIn/Runtime/Driver.lean`](../../LeanIn/Runtime/Driver.lean):63-88). A carrier parked in
  its native loop poll is woken by `np_uv_ctx_wheel_wake`, which shares the loop lifecycle
  lock and sends `uv_async_send` only when live ([`c/netuv.c`](../../c/netuv.c):6158-6174).
  **No machine instruction may be required on the carrier being woken:** a parked carrier is
  not executing a step, so the wake itself must be issued by the producer, executor
  condition variable, native queue or loop wake path, not by scheduling a machine step on that
  carrier. The same applies to a parked machine waiter: its continuation is delivered by the
  completing producer on a permitted boundary, not executed by the sleeping carrier.

## 7. Expected cost movement anchored in C275

**Evidence class: C275 observed record for baselines; scratch-model result for projections;
reasoned judgement for removed/shifted/retained classification. No new measurement or
threshold is claimed.**

### 7.1 C275 baseline (commit `3bd6967`)

At 64 connections, async falls from 122.4k rps (w1) to 50.3k rps (w8), server CPU/request
grows 5.31 → 44.30 µs with flat client CPU, callgrind Ir/request grows 10,698.5 → 33,862.5,
and the executor/context attribution at w8 is the named symbol set in §2.2:
scheduler/executor 9.26% (6,420,167 self Ir), locks/syscalls 15.23% (10,558,744),
heap/refcount/GC 34.24% (23,745,678), loop/libuv/FFI 30.99% (21,489,725, of which the four
named context-handoff symbols are 10,320,557 = 14.88% of total), other 10.29% (7,136,016)
([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4721-4729,4791-4826,4843-4916). Limits: shared
host, loopback, no pinning, callgrind instruction counts not wall time, nondeterministic
multi-worker repeats, 2048 requests per label, client unprofiled, no cross-run speedup or
threshold claim (`docs/PERFORMANCE.md`:5017-5055).

### 7.2 Removed, shifted and retained costs per option

**Table construction and sources.** Unless a row says otherwise, **Current w8 share** is the self Ir of the
named C275 bucket or symbol set divided by the async-w8 total self Ir 69,350,330 (the same denominator as
the C275 bucket-share table), from [`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20.5 and
[`bench/results/callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1181-1236.
The loop remainder 16.11% is 30.99% minus the four named context symbols' 14.88%. Option A and Option B
percentage/basis-point ranges are the scratch model's stated projection assumptions over those C275 shares,
not measurements; one basis point ("bp") is 0.01% of the same async-w8 total self Ir. The stop/cancel row is
not a w8-only share and states its own w1–w8 scope.

| Cost area (C275 bucket/symbols) | Current w8 share | Option A (Lean machine-entry kernel) | Option B (native driver boundary) |
| --- | ---: | --- | --- |
| Scheduler/executor (`popInject`/`tryPushInjectRaw`/`stealInto`, `Task.Item`, `Task.Ctx`/`Cancel` wrappers, Deque churn) | 9.26% = 6,420,167 / 69,350,330 async-w8 total self Ir ([`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20.5; [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1181-1189) | **Partially removed/shifted**: per-item Lean wrapper, closure, token, cell and queue allocation/mark/dec cost can fall; executor queue/take/steal/park policy stays Lean. Model assumes 35–80% of bucket moves (35–80% is a projection assumption, not measurement). | **Mostly removed/shifted**: per-item queue/lock/dispatch machinery moves below Lean; model assumes 50–80% of bucket, bounded by retained Lean stepping and driver integration. |
| Heap/refcount/GC (`lean_dec_ref_cold`, `lean_mark_mt`, `mi_free`, `lean_alloc_small_object_core`, `Deque`/`Task` caller arcs) | 34.24% = 23,745,678 / 69,350,330 async-w8 total self Ir ([`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20.5; [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1181-1189) | **Small partial reduction only**: named Task/Deque caller arcs are a minority of `lean_dec_ref_cold`/allocation calls; machine states, payloads and byte arrays still need marking/refcounting. Model assumes 30–100 bp of total at w8. | **Small partial reduction**: native queue/record storage may remove Lean item wrappers, but Lean states/payloads/continuations still marked/refcounted. Model assumes 50–180 bp of total at w8. |
| Locks/syscalls (`pthread_mutex_lock`, `uv_mutex_lock`, `std::mutex`, `lean_io_basemutex`) | 15.23% = 10,558,744 / 69,350,330 async-w8 total self Ir ([`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20.5; [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1181-1189) | **Retained**: Lean executor/waiter locks and C shim locks remain; model retains 100% of bucket. | **Largely retained**: C shim/uv and libuv locks remain; moving Lean queue locks native may remove only a small part. Model assumes 0–60 bp of total at w8. |
| Loop/libuv/FFI: context handoff (`ctx_acquire`, `ctx_owner_check`, `np_uv_ctx_wheel_wake`, `ctx_release`) | 14.88% of async-w8 total self Ir (10,320,557 / 69,350,330; [`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20.5; [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1193-1212) | **Retained**: the C loop context and per-FFI context admission/owner check/wheel wake stay; every cross-carrier FFI call still acquires/checks/releases a context. Model retains 100%. | **Partially removed/shifted**: a native driver that owns dispatch/context handoff can keep the context native across more of the path; model assumes 30–65% of these named symbols moves, with a 35% retained floor. |
| Loop/libuv/FFI remainder (libuv loop, syscalls, socket/IO, `Runtime_Io`/`Net`, event drain) | 16.11% of async-w8 total self Ir (30.99% bucket minus 14.88% context symbols; denominator 69,350,330; [`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20.5; [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1181-1236) | **Retained**: libuv loop, syscalls, socket I/O, event dispatch and ticket registration remain. | **Retained**: libuv loop, syscalls, socket I/O and event dispatch remain; only context admission/wake share could move. |
| Other (`lean_apply*`, `fix_args`, memory intrinsics) | 10.29% = 7,136,016 / 69,350,330 async-w8 total self Ir ([`docs/PERFORMANCE.md`](../PERFORMANCE.md) §20.5; [`callgrind-c275-3bd6967.txt`](../../bench/results/callgrind-c275-3bd6967.txt):1181-1189) | **Small shift**: wrapper/apply overhead can fall where machine steps are direct; model 10–40 bp of total at w8. | **Small shift**: model 20–100 bp of total at w8. |
| Stop/cancel/exit (async stop/cancel symbols) | **Not a w8-only share:** combined async stop/cancel shared-symbol self Ir divided by total self Ir for each worker count across w1–w8 gives 0.13–0.32% ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4917-4921) | **Untouched in baseline**; must be preserved, not squeezed. | **Untouched in baseline**; must be preserved. |
| Raw registration/ticket chain (`np_ctx_raw_register_t`/`take_t`, 4,160 calls each, constant w1–w8) | part of loop bucket | **Retained**; call count constant across worker counts, so not the multi-worker growth driver. | **Retained unless the native driver subsumes the raw registry**; that is a larger boundary change with new ownership rules. |

**Model projection (scratch, single-threaded, not a measurement).** Under the stated model
assumptions, option A removes 364–881 bp of w8 total Ir (3.64–8.81%) and 49–113 bp of w1
(0.49–1.13%), projecting w8 rps 52.2k–55.2k and w1 123.0k–123.8k; option B removes 979–2048 bp
of w8 (9.79–20.48%) and 71–113 bp of w1 (0.71–1.13%), projecting w8 rps 55.8k–63.3k and w1
123.3k–123.8k. The model's rps projection assumes server CPU/request scales proportionally
with Ir/request at the same worker/concurrency shape; it is a stated model assumption, not a
C275 measurement, wall-time prediction or threshold. Even the high end of option B leaves
roughly 80% of w8 Ir and the gap to w1 (122.4k) far from closed; neither option addresses
C275's largest retained bucket (heap/refcount/GC at 34.24%) or the intrinsic libuv/syscall
and OS scheduling work. Both options are visible mainly as w8-shared-executor/context-handoff
reductions; w1 shows almost no movement because its scheduler/executor share is only 1.41%
and context handoff is absent at the default-context w1 shape (model w1 context_handoff_bp=0).

**Cross-reference to the C275 decision.** C275 chose a bounded optimization of the
shared-executor dispatch/wake path (`popInject`/`tryPushInjectRaw`/`stealInto` and context
handoff) next, before #261 slice B or #188, because those named costs directly dominate the
measured multi-worker delta ([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4983-5014). This
report's cost movement is consistent with that choice: option (a) does not touch context
handoff or the C loop, and option (b) touches it only by adding a new native driver boundary
with new trusted-base/verification work. The downstream H2 observation recorded on issue #188
(§2.2) adds that on a different downstream workload, H2 core+route was about 4.7% while
runtime/stop-item/IO.Ref/allocation and response delivery dominated; that is not a LeanIn
measurement or a claim about C275's echo workload.

## 8. Risks

- **Architectural / scope:** the bootstrap tower is real — a machine-entry executor still
  needs runnable-work ownership, atomic completion registration, right-carrier wake, carrier
  park, libuv/native I/O and stock `Task`/`Promise` launch/blocking pool below it. Demoting CPS
  to reference semantics risks two diverging implementations (Lean kernel and reference CPS)
  with no refinement proof (D30/P8 remain assumption/open; [`docs/proof-strategy.md`](../proof-strategy.md):184,201).
  Moving scheduler/cancellation/route policy native contradicts the D38 non-goal
  ([`docs/design/13-runtime-contract.md`](13-runtime-contract.md):1924-1949) and would need a
  separate design decision. Option (b) also changes the character of the seam from "values in
  native storage resolved by Lean" to "native driver decides/queues/calls", requiring explicit
  boundary rules.
- **Correctness / GC / ABI:** any new published machine entry or waiter record must obey
  borrowed/owned handoff, `lean_mark_mt` before cross-thread release, external class/foreach/
  finalizer/quiescence, idempotent destroy, no Lean allocation/drop/apply under native locks,
  and C11 release/acquire ordering; the raw-registry closure marking difference
  (`c/netuv.c`:1629-1693 vs `:2030-2040`; `LeanIn_RawRegistry_Theory.md`:43-47) shows a real
  ownership-boundary trap. Continuation rebinding, owner identity (token + worker + runtime
  lane), late completion, refused delivery, exactly-once settlement/cleanup, cancellation and
  finalizer failure precedence are easy to break in a new delivery path; MA8–MA11 and MB/MC/NA
  contracts are the existing pins.
- **Performance:** moving work to C is not automatically faster; new native locks/atomics,
  extra copying or indirection, and preserving C loop context admission/owner checks could
  consume much of the projected gain. C275 model ranges are wide and assumptions-dependent;
  no paired implementation measurement exists. Context handoff may be intrinsic cross-carrier
  cost rather than removable by moving dispatch below Lean; heap/refcount/GC remains the
  largest bucket and is not removed by either option. The host is shared and multi-worker
  callgrind nondeterministic; no timing threshold is justified.
- **Verification / trust boundary:** all eight D38 obligations and P8/D30 remain open; no
  native refinement, Lean/native ABI mapping, compiler/FFI correspondence, weak-memory proof or
  linearizability proof exists. Option (b) adds native protocol/state to the trusted base and
  would require new models, trace/differential controls, mutation/control coverage and
  formal-impact dispositions; option (a) changes Lean-side representation and must preserve
  the CPS reference checks and controls. The bounded scratch model proves nothing about an
  implementation.
- **Migration / ecosystem:** generated declarations, `run`/`step`/`spawnWithAbort`/
  `spawnAwaitWithAbort`, `MachineEntryOf`/`Awaitable`, `StdAsync`, direct `awaitOp`, pinned
  routes, `Task.Sync`, `Task.Registry`, VM and controls harness are all consumers;
  compatibility and awaitability/public surfaces must stay stable during any migration. The
  earlier issue #188 status comment records residual CPS classes (N-PIN, N-CTX/N-CANCEL,
  N-HET, N-API/harness), `Process.reap` still a CPS `Async`, open socket ownership as machine
  effects and planned bracket/finalizer integration; prerequisites #185/#186 stand. A
  substrate change would also touch compiler emission and tests, which this spike does not.

## 9. Recommendation and smallest next slice

**Decision rule (stated before conclusion).** Proceed from design study to a production
substrate cutover only if all of the following hold: (1) the C275 revisit condition is met —
the bounded shared-executor/dispatch-wake/owner-affinity optimization leaves a material
multi-worker penalty, or trusted-base alignment becomes the priority; (2) the #185/#186
prerequisites and the remaining CPS classes are sufficiently closed for the target slice;
(3) a bounded, non-production paired prototype plus trace/ownership controls shows a feasible
seam that preserves owner-lane, stop/close/abort, GC/ownership/continuation/ABI rules and
public contracts; and (4) a separate decision explicitly accepts any new TCB row, assumption,
obligation, toolchain change or route commitment.

**Recommendation: NO-GO now for a production machine-entry executor or native driver
cutover.** The evidence supports neither immediate implementation: C275 explicitly chose a
bounded dispatch/wake/owner-affinity optimization before #188 and set the revisit condition
([`docs/PERFORMANCE.md`](../PERFORMANCE.md):4983-5014); the C275-dominant costs include heap/
refcount/GC 34.24%, loop/libuv/FFI 30.99% (context handoff 14.88% is only a part) and
locks/syscalls 15.23%, which neither Lean-side demotion nor a native driver removes; the model
projects only small w1 movement and 3.6–8.8% (A) or 9.8–20.5% (B) w8 Ir movement under explicit
assumptions, far from closing the w8/w1 gap; option (b) grows the trusted native surface and
all eight D38 obligations plus P8/D30 remain open; and issue #188 records unfinished
prerequisites/residual CPS classes. The earlier feasibility comment's verdict is consistent:
feasible for a standalone machine kernel, but a production cutover needs something below it
for runnable-work ownership, atomic completion registration and right-carrier wake, and M4
(#185/#186) is not sufficient.

**No smallest production slice follows from this no-go.** If the revisit condition later
fires, the smallest discriminating first slice is a bounded, non-production paired experiment
(scratch outside the repository) that replaces only one per-completion delivery path — a
parked op-route await continuation on one connection path — with a machine-entry runnable
record plus a delivery route whose queue/registration/wake contract is implemented on one
existing native storage family (such as `PinnedCell`/native sync waiter node), while
cancellation, typed outcomes, owner-lane stop arbitration, finalizer precedence and policy
stay in Lean; it must be paired against the current async echo path on the same host with
trace-pairing and the MA8–MA11 / GC-ownership controls and record all limits. It is a
discriminating experiment for the seam and contracts, not a production route or a performance
commitment. Prerequisites #185/#186 and the C275 decision remain unchanged.

## 10. Trust boundary

The trust boundary is unchanged and remains at least the TCB rows in
[`docs/proof-strategy.md`](../proof-strategy.md):46-155 — the Lean kernel and permitted axioms,
the deque/queue atomics, OS threads/parking syscalls, stock `Task`/`Promise` substrate and
blocking pool, libuv loop/DNS/descriptor/process/socket seams, native lane-handoff/sync/pinned
cores and their `lean_mark_mt`/external-class/finalizer rules, the refined-model-to-running-
Lean bridge (P8/D30 open), plus the D38 trusted-base assumptions and eight undischarged
obligations in [`docs/design/13-runtime-contract.md`](13-runtime-contract.md):1222-1861. This
report changes none of the 12 trusted-base assumptions, 8 obligations, TCB rows, P8/D30 status
or discharge status; it adds no assumption, obligation, discharge, runtime/API route, authored
syntax, compiler form, awaitability row, refusal vocabulary, toolchain commitment or
supported route. Any future machine-entry/native-driver route would have to state its own
ownership, atomicity, continuation, owner-lane/stop/exit, ABI and TCB disposition before
implementation (`domains` in D38 §9-§10).

## 11. Open questions

1. Which completion shapes should a first machine-entry kernel cover — direct call,
   spawn-join, spawn-await, op-route await, finalizer entry — and which synchronization
   contract replaces `Join` per shape (ready-inline vs parked rebind, owner-lane commit,
   refused delivery, late completion)?
2. Should the kernel keep the existing Lean executor queue/park/steal policy and replace only
   the runnable payload/wrappers (option a), or does option (b) require a new native queue/
   waiter/context protocol and a new TCB row; where is the smallest interface that does not
   put Lean callbacks under native locks or move policy out of Lean?
3. How should a native machine-entry/waiter store handle Lean closure ownership and
   `lean_mark_mt`: follow the marked shared external-cell precedent or the raw registry's
   exclusive single-threaded contract? What contract would prove/quarantine either choice?
4. What is the exact compatibility boundary for `EAsync`/`Task` as reference semantics and
   controls harness, `StdAsync`/`MachineEntryOf`/`Awaitable`, generated `run`/`step`/`spawn`/
   `spawnAwait` declarations, direct `awaitOp` raw-throw limits, and pinned `PinnedConnRoute`
   paths?
5. Which bounded paired experiment (if the C275 revisit condition fires) discriminates option
   (a) from option (b) with trace/ownership controls and without advertising a route or
   changing a contract?
6. How do the C275 bounded dispatch/wake/owner-affinity optimization and the downstream H2
   observations change the revisit trigger, and what evidence would justify trusted-base
   alignment as the priority?

## 12. Evidence log

**Revision and toolchain provenance.** LeanIn worktree base
`eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea` (`wi/h188`); C275 measured commit
`3bd69674583395742d9953d97a94a9b7fa814949` (`3bd6967`); `lean-toolchain`
`leanprover/lean4:v4.35.0`; recorded Lean version
`Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)`.

**Historical model command and observed results.**

| Historical observation | Result |
| --- | --- |
| `MachineEntryModel.lean` initial invocation (systemd-run wrapped `nix develop -c lake env lean --run`) | exit 1; `uncaught exception: H188MODEL\|check\|baseline_consistency=failed` (model control rounding defect) |
| `MachineEntryModel.lean` second invocation (same wrapper) | exit 1; `uncaught exception: H188MODEL\|check\|options_valid=false\|wrong_option_rejected=true` (model guard rounding defect) |
| `MachineEntryModel.lean` final invocation (same wrapper) | exit 0; printed `H188MODEL\|control\|baseline_consistency=ok\|...\|mutant_full_loop_removal=rejected`, w1/w8 baseline rows, counts, mappings, four option/retained rows for A/B at w1/w8, limits and `H188MODEL\|status\|ok` (full row set summarized in §2.1; log retained in external scratch) |

Final model rows beyond §2.1 excerpts (all are `basis=model_projection_not_measurement` or
mapping/limits rows):

```text
H188MODEL|counts|name=A|shape=w8|routeCells=209-209|items=203-203|contexts=2410-2410|callbacks=212-212|ownerChecks=1595-1595|queueHops=420-420|wakeHops=1887-1887|marks=493-493|decrefs=12996-12996|note=run_counts_unchanged_wrapper_payload_replaced
H188MODEL|counts|name=B|shape=w8|routeCells=209-209|items=203-203|contexts=843-1687|callbacks=212-212|ownerChecks=558-1116|queueHops=420-420|wakeHops=660-1320|marks=493-493|decrefs=12996-12996|note=context_owner_wake_hops_partially_native_retained_items_callbacks_marks_decrefs
H188MODEL|map|category=lean_scheduler_substrate|bucket=scheduler/executor|optionA=35-80pct_bucket|optionB=50-80pct_bucket|anchors=C275_table_20.5d_popInject_tryPushInjectRaw_stealInto_Task_Item_fireWith
H188MODEL|map|category=lean_task_heap_arcs|bucket=heap/refcount/GC|optionA=30-100bp_total_at_w8|optionB=50-180bp_total_at_w8|anchors=C275_caller_arcs_lean_dec_ref_cold_popInject_tryPushInjectRaw_stealInto_Deque
H188MODEL|map|category=context_handoff|bucket=loop/libuv/FFI|optionA=retained_100pct|optionB=30-65pct_of_named_context_symbols|anchors=C275_ctx_acquire_ctx_owner_check_np_uv_ctx_wheel_wake_ctx_release
H188MODEL|map|category=lean_locks|bucket=locks/syscalls|optionA=retained_100pct|optionB=0-60bp_total_at_w8|anchors=C275_pthread_mutex_lock_uv_mutex_lock_std_mutex_atomically
H188MODEL|map|category=wrapper_apply_other|bucket=other|optionA=10-40bp_total_at_w8|optionB=20-100bp_total_at_w8|anchors=C275_lean_apply_1_2_3_fix_args
H188MODEL|map|category=retained_floors|anchors=lean_state_step_execution_lean_gc_live_objects_libuv_loop_syscalls_os_scheduling
H188MODEL|retained|name=A|shape=w1|heap_bp=3143-3143|locks_bp=888-888|sched_bp=28-92|loop_bp=4135-4135|other_bp=1692-1692
H188MODEL|retained|name=A|shape=w8|heap_bp=3324-3394|locks_bp=1523-1523|sched_bp=185-602|loop_bp=3099-3099|other_bp=989-1019
H188MODEL|retained|name=B|shape=w1|heap_bp=3143-3143|locks_bp=888-888|sched_bp=28-70|loop_bp=4135-4135|other_bp=1692-1692
H188MODEL|retained|name=B|shape=w8|heap_bp=3244-3374|locks_bp=1463-1523|sched_bp=185-463|loop_bp=2132-2653|other_bp=929-1009
H188MODEL|limits|single_thread=yes|production_macro_emission=no|carrier_parking=no|native_io=no|concurrency=no|proof=no|projection_not_measurement=yes
```

**Focused documentation checks (historical observations).** Run serially through
`systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0 -- nix develop -c bash ...`
on the pinned base with the documentation pointers applied; each exited 0 and retained its
own output line (`machine-await-contract|MA17|ok=1`, DM6's `dm6|...` checks including
`decisions|d39=present|last-entry=D39` and `design12|...`, and LL1/LL3's
`lower-layer-contract: LL1/LL3 assertions hold`):

| Command | Result |
| --- | --- |
| `tests/machine-await-contract.sh MA17` | exit 0; prints the MA17 ok record |
| `tests/direct-machine-fast-path-contract.sh DM2` | exit 0 |
| `tests/direct-machine-fast-path-contract.sh DM6` | exit 0; D39, design12, decisions and process-free controls ok |
| `tests/lower-layer-contract.sh LL1` | exit 0; LL1 assertions hold |
| `tests/lower-layer-contract.sh LL3` | exit 0; LL3 assertions hold |

**Scratch-only provenance.** `MachineEntryModel.lean`, `model-run.log` and `model-run.exit`
were created only in the external scratch directory outside the repository and were not
committed or copied into the repository; no production Lean, C, runtime, compiler, API, test,
benchmark or toolchain file was changed. The repository changes for this report are this
chapter and the minimal status/link pointers in
[`docs/design/13-runtime-contract.md`](13-runtime-contract.md),
[`docs/design/12-machine-spec.md`](12-machine-spec.md),
[`docs/decisions.md`](../decisions.md) and
[`docs/proof-strategy.md`](../proof-strategy.md). No commit, push, merge or PR is made by this
research record.

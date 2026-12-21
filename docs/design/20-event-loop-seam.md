# 20 — Event-loop capability seam: mechanized assumptions and conformance

This chapter pairs the concrete event-loop capability-seam model in
[`LeanIn/Model/EventLoopSeam.lean`](../../LeanIn/Model/EventLoopSeam.lean) (`LeanIn.Model.EventLoopSeam`)
with its named assumption register, its capability mapping and projection into
[`leanin-core/LeanInCore/Model/RuntimeContract.lean`](../../leanin-core/LeanInCore/Model/RuntimeContract.lean), and its focused
conformance fixture in [`tests/event-loop-seam-contract.md`](../../tests/event-loop-seam-contract.md).
It builds on the backend-neutral seam of [chapter 13](13-runtime-contract.md) and is anchored to the
current adapter facts in [`c/netuv.c`](../../c/netuv.c) and
[`LeanIn/Runtime/Io.lean`](../../LeanIn/Runtime/Io.lean).

## Scope and boundary

The module is a pure Lean concrete state/transition model over loop state plus a twelve-entry
named assumption register, a capability mapping into the shared `RuntimeContract.CapabilityKind`
register, and a projection into the shared `RuntimeContract.IoSeamState`. It is **not** a proof of
libuv, the OS, `c/netuv.c`, the Lean wrappers, a native ABI, a compiler/FFI correspondence, a
refinement relation, weak memory, progress or timing. The module is a new public Lean model
surface under the existing `LeanIn.Model` library glob, and no runtime behavior, public runtime API
route, build target, lakefile rule, adapter implementation or shared contract file changes here.

Every declaration in [`leanin-core/LeanInCore/Model/RuntimeContract.lean`](../../leanin-core/LeanInCore/Model/RuntimeContract.lean)
and [chapter 13](13-runtime-contract.md) is reused as-is: the shared assumption register, the eight
refinement obligations and the capability seam law are untouched. The model states its own
assumptions explicitly and marks every one of them unverified. Under the package split (D40), `LeanIn.Model.EventLoopSeam` stays in the `LeanIn` package and imports the abstract contract `LeanInCore.Model.RuntimeContract` from `«leanin-core»`; the concrete `sync_core` model and C trace drivers live in `«leanin-core-proofs»`, which ordinary LeanIn builds do not resolve or build. The boundary does not isolate Lean ABI/GC/refcount/mark-MT.

## Concrete loop, iteration and callback model

`LoopState` records the explicit `clock`, `iteration`, `phase`, backend-lock state, callback
execution count under the lock, wake accounting (`wakePending`, `wakeNotifications`,
`wakeCoalesced`, `wakeDrains`), handle entries with generation and lifecycle phase, request entries
with canonical key/kind/bound/status, readiness interests and observation count, timers, callback
records, terminal event history and settlement count. `loopInitial` is the explicit empty idle
state.

`LoopPhase` moves through `.idle → .applying → .polling → .draining → .idle`:

- `beginIteration` requires idle with the lock released, advances the iteration, takes the backend
  lock and enters `.applying`.
- `beginPoll` requires `.applying` with the lock held and enters `.polling`.
- `releaseBackendLock` requires `.polling` with the lock held and enters `.draining` with the lock
  released.
- `endIteration` requires `.draining` with the lock released and an empty callback queue, and returns
  to `.idle`.
- `wakeDrain` is admitted only in `.applying` with a pending wake bit, clears the bit and increments
  the drain count.

Backend callbacks only enqueue a `CallbackRecord` under the lock while `.polling`:
`recordCallback` leaves the lock held, leaves `requests` untouched, appends exactly one record with
the current iteration and keeps `callbackExecutionsInLock = 0`. Settlement happens only in the drain
phase: `drainCallback` requires `.draining` with the lock released, consumes the queue head in FIFO
order, requires a live pending request and a current non-closed handle generation, marks the request
terminal exactly once, appends one terminal event and increments the settlement count. Stale,
missing, duplicate-terminal or wrong-phase drains have no transition. `projectLoopState` translates
clock, wake accounting, handles, requests, readiness and its observation count, timers and terminal
events into `RuntimeContract.IoSeamState`; `projectLoopState_fields`,
`projectLoopState_handles_agree`,
`projectLoopState_requests_agree`, `projectLoopState_readiness_agree` and
`projectLoopState_timers_agree` state the field agreement.

## Timers, readiness, wake and handle lifecycle

- **Timers.** `timerArm` requires a generation strictly greater than every same-id entry, replaces the
  old same-id entry, and records `due = clock + duration`, `armedAt = clock` and status `.armed`.
  `timerCancel` requires the exact current armed generation and token. `timerFire` requires the
  exact current armed generation and `due ≤ clock`. Stale-generation, stale-token, duplicate and
  early fires or cancels have no transition.
- **Readiness.** `readinessRegister` requires an open handle at the exact generation and a fresh
  token key. `readinessObserve` requires an active interest and an open handle and only increments
  `readinessObservations`; the interest stays active and unchanged. `readinessCancel` withdraws the
  exact active interest. Observation consumes no data.
- **Wake.** `wakeCrossThread` increments notifications and coalesces into one pending bit: if a bit
  is already pending it stays set and increments `wakeCoalesced`, otherwise it sets the bit with no
  coalesce increment. `wakeDrain` clears the bit only in `.applying` and increments `wakeDrains`.
  Accounting is `wakeNotifications = wakeCoalesced + wakeDrains + pending-bit`.
- **Handle lifecycle.** `handleRegister` requires a fresh handle identity and appends an open
  generation. `closeHandle` refuses while any active readiness exists for the handle; an open handle
  with pending requests moves to `.closing`; an open or closing handle with no pending request and no
  undrained callback for it moves to `.closed`; a closed handle has no transition.
  `close_handle_closed_refused` states that a state whose target-id handles are all `.closed` has no
  `closeHandle` transition, and `close_handle_active_readiness_refused` states the active-readiness
  refusal. `handleReuse` requires a closed handle and a strictly greater new generation, reopens it
  and invalidates all readiness for that handle; `handle_reuse_invalidates_readiness` states that
  every readiness entry for the reused handle is inactive after the transition. A closed handle
  never has a pending request or an undrained callback.

## Capability seam mapping and projection

`LoopOp.capabilityKind?` (with `opCapability?` as the theorem-facing name) maps the modeled
readiness register/cancel, cancel, close, timer arm/cancel, clock read and cross-thread wake
operations to the matching shared `CapabilityKind` constructors; `mapped_capability_member` proves
every mapped kind belongs to `RuntimeContract.capabilityRegister`. Iteration phases, top-of-iteration
wake drains, explicit clock advance, handle registration/reuse, callback record/drain, timer firing,
readiness observation and request submission map to no shared capability kind because they are
lifecycle, clock-advance or backend events rather than shared seam capabilities.

Listener and stream capabilities (`listenerBind`, `listenerAccept`, `streamConnect`, `streamRead`,
`streamWrite`, `streamClose`) remain in the shared `RuntimeContract` capability seam and are not
re-modeled in this module. Projection leaves the shared child reservation and claim lists empty;
they are not part of this concrete model. `projectLoopStateNearMiss` flips the projected wake-pending
bit and `projectLoopStateNearMiss_rejected` shows the near-miss fails the wake-field agreement.

## Named platform assumption register

The register is both the Lean data `SeamAssumptionClass`, `EventLoopAssumptionId`,
`SeamAssumptionEntry`, `seamAssumptionRegister`, `seamAssumptionClass` and `seamAssumptionVerified`
in `LeanIn/Model/EventLoopSeam.lean` and the table below. Class counts are **2 platform guarantees /
7 implementation duties / 2 adapter assumptions / 1 empirical adaptation cue** (2/7/2/1, twelve
entries). Every entry has `verified := false`, every status is `unverified`, and
`no_seam_assumption_discharged` proves `seamAssumptionVerified a = false` for every id; no assumption
is discharged. `seamAssumptionRegister_nodup`, `seamAssumptionRegister_complete` and
`seamAssumptionClass_counts` are kernel-checked; `seamAssumptionPremises_subset` cross-references the
existing scheduler premises A6/A7 where applicable.

| Id | Class | Statement | Status |
| --- | --- | --- | --- |
| `loopOwnerSerialization` | `implementationDuty` | Each loop belongs to one owner thread and performs one iteration at a time. | `unverified` |
| `callbackRecordOnlyNoLeanUnderLock` | `implementationDuty` | Backend callbacks only enqueue records under the backend lock and never enter Lean or settle requests there. | `unverified` |
| `completionIterationOrdering` | `implementationDuty` | Completion settlement happens only in the drain phase after the lock is released, in FIFO iteration order. | `unverified` |
| `timerDueAndGeneration` | `implementationDuty` | Due time is explicit clock plus duration, re-arm generations strictly advance, and stale, duplicate or early fires are refused. | `unverified` |
| `readinessNonConsuming` | `implementationDuty` | Readiness observation leaves the interest active and consumes no data. | `unverified` |
| `wakeCoalescing` | `implementationDuty` | Cross-thread wake calls coalesce into one pending bit with exact notification, coalesce and drain accounting. | `unverified` |
| `closeSettlementNoSilentDrop` | `implementationDuty` | Close is refused with active readiness, reaches closed only with no pending request or undrained callback, and cannot silently drop a completion. | `unverified` |
| `monotoneClockA7` | `platformGuarantee` | Platform guarantee A7: the explicit clock is non-decreasing and advances only by stated clock-advance events; no resolution or wall-clock guarantee is supplied. | `unverified` |
| `carrierThreadA6` | `platformGuarantee` | Platform guarantee A6: a dedicated task creates an OS thread and creation precedes its first instruction; each carrier thread owns its loop. | `unverified` |
| `crossThreadWakeTransport` | `adapterAssumption` | The selected backend provides a cross-thread wake transport matched by loop progress; conditional on the backend choice, with no liveness bound and no libuv or OS proof supplied. | `unverified` |
| `eventLoopTransportProfile` | `adapterAssumption` | The selected backend supplies its clock, wake, cancellation and buffer-retirement profile; conditional on the backend choice, with no libuv or OS proof supplied. | `unverified` |
| `libuvAdapterObservedBehavior` | `empiricalAdaptationCue` | Observed libuv adapter callbacks, close ordering and timer behavior are compared against the named duties; this is an adaptation cue, not a libuv or OS proof. | `unverified` |

## Kernel-checked invariants, witnesses and mutation controls

All statements below are model facts about the concrete transition system under the named
assumptions, checked by the Lean kernel using only `propext`, `Classical.choice` and `Quot.sound`.
They are not semantic evidence for the native layer.

- **Invariant and reachability.** `LoopInv` states lock/phase consistency, no Lean callback under the
  lock (`callbackExecutionsInLock = 0`), exact wake accounting, active readiness implies an open
  handle at the same generation, unique handle ids, unique canonical request keys, unique timer ids,
  `due = armedAt + duration`, unique terminal event keys, closed handles with no pending request or
  undrained callback, empty callbacks when idle and callback iterations not in the future. `loopInvB`
  is the decidable Boolean check with `loopInvB_sound`; `loop_initial_inv`, `loop_step_inv` and
  `loop_reachable_inv` form the kernel-checked closure and reachability proof.
- **Iteration and callback.** `callback_record_only_under_lock` and
  `callback_drain_requires_released_lock` state the record-only and drain-lock contracts.
  `iteration_callback_reachable_witness` and `callback_settlement_reachable_witness` are reachable
  traces through `LoopStep`/`LoopReachable` showing the record-only state and single settlement.
- **Timers, readiness, wake and close.** `timer_arm_due_equation` and
  `timer_fire_requires_armed_due_generation`; `readiness_observe_non_consuming`;
  `wake_cross_thread_coalesces`; `close_handle_no_pending_when_closed`;
  `handle_reuse_invalidates_readiness` states that every readiness entry for the reused handle is
  inactive after a `handleReuse` transition. Reachable traces are
  `timer_arm_fire_cancel_rearm_reachable_witness`,
  `readiness_observe_withdraw_reachable_witness`, `wake_coalesce_drain_reachable_witness` and
  `close_settlement_reuse_reachable_witness`, each through real `LoopStep` transitions rather than a
  hand-filled unreachable state. The close/reuse witness traces handle registration, readiness
  registration, readiness cancellation, request submission, close to `.closing`, iteration and
  callback settlement, close to `.closed`, and reuse at the newer generation, and its conclusion
  binds the withdrawn readiness entry still present with `active = false` alongside the reopened
  handle; no closed handle with active readiness is claimed reachable. `clock_advance_monotone` and
  `clock_now_state_unchanged` cover the explicit clock read and advance.
- **Refusals.** `timer_fire_stale_generation_refused`, `timer_cancel_stale_refused`,
  `timer_fire_before_due_refused`, `close_handle_active_readiness_refused`,
  `close_handle_closed_refused`, `drain_callback_stale_generation_refused` and
  `drain_callback_duplicate_settlement_refused` show the named stale, early, duplicate or blocked
  attempts have no transition.
- **Mutation controls.** `leanCallbackUnderLockMutant_breaks`, `doubleSettlementMutant_breaks`,
  `silentDropCloseMutant_breaks` and `uncoalescedWakeMutant_breaks` show the corresponding concrete
  mutant states violate `LoopInv`; `consumingReadinessMutant_breaks` shows a consuming readiness
  observation changes the readiness list relative to `consumingReadinessBefore`, violating the
  non-consuming property. The mutant states are concrete model-local controls, never states claimed
  reachable.
- **Mapping, projection and register.** `mapped_capability_member`, `projectLoopState_fields`,
  the projection agreement theorems, `projection_reachable_witness` and
  `projectLoopStateNearMiss_rejected`; `seamAssumptionRegister_nodup`,
  `seamAssumptionRegister_complete`, `seamAssumptionClass_counts`,
  `no_seam_assumption_discharged`, `seamAssumptionRegister_all_unverified` and
  `seamAssumptionPremises_subset`.

## Focused conformance controls

The companion contract page and fixture
[`tests/event-loop-seam-contract.md`](../../tests/event-loop-seam-contract.md) define scenarios
EL1–EL8 and the base observation. From the repository root, through the pinned development shell:

```bash
nix develop -c lake build LeanIn.Model.EventLoopSeam
nix develop -c bash tests/event-loop-seam-contract.sh EL1
nix develop -c bash tests/event-loop-seam-contract.sh EL2
nix develop -c bash tests/event-loop-seam-contract.sh EL3
nix develop -c bash tests/event-loop-seam-contract.sh EL4
nix develop -c bash tests/event-loop-seam-contract.sh EL5
nix develop -c bash tests/event-loop-seam-contract.sh EL6
nix develop -c bash tests/event-loop-seam-contract.sh EL7
nix develop -c bash tests/event-loop-seam-contract.sh EL8
base_dir=$(mktemp -d)
git archive 56fa1406853bf388fa41d2b491af3c15d4578075 | tar -x -C "$base_dir"
nix develop -c bash tests/event-loop-seam-contract.sh base --base-root "$base_dir"
```

Heavy build and Lean-check scenarios execute serially under the repository's 16G memory bound and
without swap. The scenarios cover: EL1 module build, required declarations and forbidden-token source
audit with same-invocation controls; EL2
assumption register completeness, counts and unverified status; EL3 evaluated reachable witnesses,
refusals and mutation controls; EL4 iteration/callback record and settlement, capability mapping and
projection; EL5 kernel axiom dependency report restricted to `propext`, `Classical.choice` and
`Quot.sound` with no `sorryAx`; EL6 design-page sections, assumption-table cross-binding, links and
limit detectors; EL7 decision-note recommendation, anchors, triggers and limit detectors; EL8 whole
package and baseline preservation. EL6 and EL7 are pure text checks; all scenarios keep scratch files
under `mktemp -d` outside the repository, write no tracked file, and reach no network service, language
model or live clock. Watchdogs bound hangs only.

The base observation at revision `56fa1406853bf388fa41d2b491af3c15d4578075` is classified as
`new surface`: the concrete model, design page, contract page and fixture are absent under any name,
the same detectors resolve base files and base source identifiers as a validity control, and the
shared abstract capability seam and libuv-backed loop are not the concrete transition model,
register, page or fixture. Base mode prints the separately named `role=absence-evidence`,
`role=detector-validity-control` and `role=equivalent-exposure` records and exits `3` without staging
a cut. Exit statuses are: `0` every relation holds; `1` the selected scenario's own assertion failed;
`2` a setup, build, compile, watchdog or same-invocation detector-control failure; `3` base absence
observation, neither a red nor a setup failure.

## Bounded own-backend/replace decision note

**Recommendation: retain libuv as one adapter behind the backend-neutral capability seam; no
own-backend replacement is required now.** This is a bounded decision based on current repository
facts, not a claim that libuv or the shim is proved correct.

Anchored facts:

- `c/netuv.c:1-10` — libuv is the portable I/O path: epoll on Linux, kqueue on BSDs and macOS and
  IOCP on Windows, while this shim is POSIX C and builds only the Linux systems the flake names;
  Windows is unsupported rather than a second backend.
- `c/netuv.c:9-14` records the loop shape: each loop belongs to a Lean thread and executes one
  iteration at a time, libuv callbacks only record events, and the file never calls `lean_apply_*` or
  runs Lean code from a thread Lean did not create.
- `c/netuv.c:92-94` — submissions append a record to the owning context's queue under `ctx->sub_lock`
  and wake the loop with `uv_async_send`; the loop thread applies the queue at the top of
  `np_uv_run_once`, before `uv_run`. The header comment at those lines predates the current
  parked-only wake handshake; the current behavior is in `sub_wake_locked` and described in
  [06 — I/O and timers](06-io-and-timers.md).
- `c/netuv.c:108-112` — a connection slot is marked free only in `on_close` after its handle is
  closed; libuv delivers a pending read callback (`UV_ECANCELED`) before the close callback of the
  same handle in one loop iteration, so every event naming a slot is drained by Lean before that
  slot can be handed out again.
- `LeanIn/Runtime/Io.lean:27-34` — C never enters Lean: the loop thread drains the event queue with
  `npUvEvents` and `npUvTake`; no libuv callback calls into Lean and no Lean code executes on a thread
  Lean did not create. A loop per carrier (`CarrierLoop`) pairs the shim context with the Lean state
  its events need and records the owning carrier thread; carrier startup creates one, the carrier
  drives it on its idle step, and it is freed. The default singleton context remains for callers
  outside a carrier loop.
- [Chapter 13](13-runtime-contract.md) §8 and §10 — libuv is one adapter, not the contract: no
  adapter type appears in the seam, an `epoll`, `io_uring` or `kqueue` backend remains a future
  option, there is no libuv replacement and no libuv type in the backend seam, and no runtime,
  assumption or obligation is discharged.

Revisit triggers:

1. Conformance or runtime evidence finds a relied-on behavior outside the twelve named assumptions
   or the adapter transport profile.
2. A platform, dependency or latency requirement cannot be met by libuv's forced adapter within the
   shim's duties.
3. A capability-seam feature is required that libuv cannot express.
4. The shim has an unfixable lifetime or security defect.
5. A required backend outside the current supported scope (for example Windows) becomes a goal.

A different backend would still owe the same twelve named assumptions and the same conformance
surface; no replacement is implemented or scheduled here. This bounded decision makes no libuv/OS proof claim and no own-backend replacement now.

## What is not claimed

- **No libuv/OS proof claim.** There is no libuv/OS proof claim and no libuv, OS, backend,
  `c/netuv.c` or `LeanIn/Runtime/Io.lean` proof, no C-source proof, no Lean/native ABI mapping, no
  compiler/FFI correspondence and no native refinement.
- **No concurrency-semantics claim.** No weak-memory, linearizability, progress, liveness, fairness
  or timing proof is claimed; the explicit clock is a clock, not a scheduler; watchdogs bound hangs
  only.
- **No discharge or semantic evidence from enumeration.** No seam assumption and no shared
  `RuntimeContract` obligation is marked discharged; enumeration and the pure model are not native
  refinement. Kernel-checked statements are model facts under the named assumptions only; the model
  uses only `propext`, `Classical.choice` and `Quot.sound`, with no extra logical declarations.
- **No runtime, serving-API or performance change.** No scheduler, cancellation, route or lifecycle
  policy moves; no public runtime API route, runtime behavior, executable, build target, lakefile
  rule or benchmark claim is added or changed; the module adds public Lean model declarations
  (`LeanIn.Model.EventLoopSeam`) under the existing library glob, not a runtime API route. The
  own-backend recommendation is bounded to the revisit triggers above and implements no replacement.
- **No full execution claim from text or preflight checks.** Focused conformance controls check
  source, compilation, evaluated model properties and axiom dependencies; they do not replace native
  tests, weak-memory analysis, whole-FFI boundary proofs or an OS/libuv proof.

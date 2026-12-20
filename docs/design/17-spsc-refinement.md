# 17 — Lane-handoff SPSC concrete model and C trace conformance

## 1. Status, scope, pins and what is claimed

This page documents the concrete pure-Lean state and transition model of the lane-handoff
single-producer/single-consumer arm/doorbell ring in
[`c/lane_handoff_spsc.c`](../../c/lane_handoff_spsc.c), the kernel-checked model obligations
and breaking mutation controls, and the bounded test-only C trace conformance over the real
`np_spsc_*` exports. The model module is
[`LeanIn/Model/LaneHandoffSpsc.lean`](../../LeanIn/Model/LaneHandoffSpsc.lean)
(`LeanIn.Model.LaneHandoffSpsc`).

**Status and evidence class.** This page records a concrete pure-Lean state model with
kernel-checked invariants, reachable witnesses and mutation controls, plus
**empirical C-to-concrete-model** trace conformance on bounded scripted and deterministic
generated schedules. The trace conformance evidence is empirical C-to-concrete-model trace
conformance only. It is **not a C-source proof** — there is **no C-source proof** of
`c/lane_handoff_spsc.c` — **not a refinement** from C semantics, Lean ABI, compiler or FFI
correspondence — **not a weak-memory proof** and there is **no weak-memory proof** — and
**not a linearizability, progress or fairness proof**. It is not a concurrent or
interleaved-schedule proof, and it discharges none of the eight runtime-contract obligations:
**all eight obligations remain undischarged**. A mismatch falsifies conformance on that trace
word only; success on the bounded traces does not establish universal conformance. No
production runtime behavior changes.

**Pins.**

- Base revision for the absence check below:
  `56fa1406853bf388fa41d2b491af3c15d4578075`.
- Lean toolchain: `lean-toolchain` v4.35.0, pinned by the repository flake.
- Platform: Linux x86_64. No other platform or ABI compatibility is claimed.
- Source and evidence paths: [`LeanIn/Model/LaneHandoffSpsc.lean`](../../LeanIn/Model/LaneHandoffSpsc.lean),
  [`c/lane_handoff_spsc.c`](../../c/lane_handoff_spsc.c),
  [`tests/spsc-core-refinement-contract.md`](../../tests/spsc-core-refinement-contract.md),
  [`tests/spsc-core-refinement-contract.sh`](../../tests/spsc-core-refinement-contract.sh),
  and [`tests/spsc-core-refinement-driver.c`](../../tests/spsc-core-refinement-driver.c).

**Related pages.**

- [`tests/spsc-handoff-contract.md`](../../tests/spsc-handoff-contract.md) — public SPSC
  endpoint, capacity, ownership, wake, close/cancel and no-lock object promises (H1–H11).
- [`tests/sync-core-channel-trace-contract.md`](../../tests/sync-core-channel-trace-contract.md)
  — the separate `leanin-core/c/sync_core.c` channel C trace conformance contract and its precedent.
- [`docs/design/13-runtime-contract.md`](13-runtime-contract.md) — lower-layer runtime
  contract, trusted-base assumptions and the eight refinement obligations; the concrete SPSC
  module has no import edge to `LeanInCore.Model.RuntimeContract` and claims no projection or
  refinement relation to the abstract `SpscArmState`/`RingState` models there.
- [`tests/formal-impact-contract.md`](../../tests/formal-impact-contract.md) — production
  primitive registry and coverage map; the guarded `NATIVE_SYNC_TEST` probes are not
  production primitives and the model module has no `@[extern]`.

## 2. Assumptions

The model and the C trace driver hold the following explicit assumptions.

- **Single-threaded serialized driver and script order.** Each script operation completes
  before the next; there are no concurrent calls, racing arm/offer/take/cut operations,
  asynchronous wakes or interleaved schedules. The scripted operation order is the sole
  transition order of the model's sequential operation functions.
- **Ordered atomic operations as written.** The C11 `_Atomic` loads, stores, exchanges and
  compare-exchanges use the memory orders written in `c/lane_handoff_spsc.c`: the
  release/acquire exchange of the packed `tail_armed` publication, acquire loads of
  `tail_armed`, the seq_cst phase compare-exchange, the release `head` store and the
  release/acquire flags. These ordered operations are modeled as ordered sequential
  transitions between endpoints. No weak-memory, compiler-reordering or hardware
  out-of-order semantics is modeled, and no litmus or reordering theorem is proved.
- **Coalesced eventfd doorbell.** The eventfd doorbell is modeled as one pending boolean.
  Kicks coalesce, and `EAGAIN` is success/coalesced. The fixed at-most-three doorbell attempt
  bound (`SPSC_DOORBELL_ATTEMPTS`) is collapsed into one read/kick outcome input; a persistent
  failure is the explicit `.failed` input rather than a counted retry trace. The C trace
  driver does not inject I/O faults.
- **Pinned Lean C ABI and scalar Lean Nat payload ids.** The C trace driver passes scalar
  Lean Nat payload ids bounded by `LEAN_MAX_SMALL_NAT`; construction and decoding follow the
  pinned Lean C ABI. Non-scalar payload marking, reference-count and finalizer effects are
  modeled in the ownership obligations, but the scalar C trace driver does not observe
  `lean_mark_mt`, `lean_inc` or `lean_dec`; existing H1–H3 probe-payload controls cover those
  effects.
- **Linux x86_64 and pinned toolchain.** Tested platform is Linux x86_64 with the repository's
  pinned Lean toolchain v4.35.0; no other platform, compiler or ABI compatibility is claimed.
- **Allocation and capacity.** Valid capacity is `0 < cap < 2^62` and a power of two. Native
  allocation failures (`aligned_alloc`, slot `calloc`, eventfd creation, shell allocation) are
  outside the model and are assumed to succeed for valid capacity, matching the scalar trace
  scripts' valid capacities.
- **Quiescence release.** The native ring has no public destroy export; the pure model includes
  `spscReleaseShell` for shell reference release and last-shell residual drop at quiescence. C
  trace conformance covers live-shell operations and tests model-level release obligations;
  GC/finalizer scheduling and non-scalar drop observation are not claimed by the scalar trace
  driver, and existing H3 covers probe-payload finalization.

## 3. Concrete model and mapping

`LeanIn.Model.LaneHandoffSpsc` imports only `Std` and is a standalone concrete model of the
`c/lane_handoff_spsc.c` ring fields and the 13 exported operations. Its state is the pure
structure `SpscState`:

| `SpscState` field | Native ring or shell field | Meaning in the model |
| --- | --- | --- |
| `capacity` | `spsc_ring_t.capacity` / `mask` | Slots are indexed by `(head + i) % capacity`; power-of-two capacity and mask are fixed at creation. |
| `slots` | `spsc_ring_t.slots` (`lean_object **`) | Fixed-length slot array; each entry is `none` or an owned payload id in the model. |
| `head` | `_Atomic head` (63-bit masked) | Consumer read counter; advances by one modulo `2^63` per take. |
| `tail`, `armed` | packed `_Atomic tail_armed` (tail bits 0..62, arm bit 63) | Producer write counter and consumer arm bit share one 64-bit word; publication clears the arm bit and a close/cancel claim preserves the tail. |
| `phase` | `_Atomic phase` (`open`, `closing`, `closed`) | Admission phase; attach and offer require `open`, close/cancel release-transition to `closing`, consumer settles to `closed`. |
| `cancelled` | `_Atomic cancelled` | Sticky cancel flag set by a first cancel cut. |
| `wakeFailed` | `_Atomic wake_failed` | Sticky fault set by a failed kick or doorbell read/drain; the publishing or draining call reports `wakeFailed`; `closing` preserves accepted items for drain. |
| `producerOwner`, `consumerOwner` | producer/consumer endpoint shell `owner` ids (and attached flags) | Each endpoint checks its own stored owner before touching slots, counters, phase, flags or doorbell. |
| `doorbellPending` | coalesced eventfd kick state | One pending kick; a successful kick installs it, a woke drain consumes it, and `EAGAIN`/coalescing leaves it pending. |
| `marked` | model list of marked/retained payloads | `pid` enters the marked list on publication when not already present; models mark-and-retain ownership. |
| `dropped` | model list of residual drops | Residual queued payloads are appended at last-shell release; models exactly-once quiescent drop. |
| `shellCount` | `spsc_ring_t.refs` | Initial ring shell is one; each successful endpoint attach adds one; the last shell release drops residual queued payloads. |

`spscInitial` is the capacity-1 empty open ring with one shell reference.
`spscValidCapacity cap` requires `0 < cap ∧ cap < spscMaxCapacity` (`spscMaxCapacity = 2^62`)
and a power of two checked over `List.range 62`. `spscOcc head tail` is
`(tail + 2^63 - head) % 2^63`, and `spscWrap` wraps a counter modulo `2^63`.

The operation mapping is:

- `spscNew` ↔ `np_spsc_new` (`0 < cap < 2^62` and power of two; refusal returns `none` / a
  typed user error).
- `spscAttachProducer`, `spscAttachConsumer` ↔ `np_spsc_attach_producer`,
  `np_spsc_attach_consumer` (closed refusal, one-attach refusal, owner stored and shell count
  incremented).
- `spscOffer` ↔ `np_spsc_try_offer` (owner guard, sticky fault, closed, full, publication of
  the slot, wrapped tail, arm clear, mark/retain, armed-doorbell wake or post-publication
  fault).
- `spscCut`, with `spscClose` / `spscCancel` ↔ `np_spsc_close`, `np_spsc_cancel` and the
  internal cut transition (owner guard, sticky fault, already-cut, closing transition,
  cancellation flag, armed claim and kick).
- `spscTake` ↔ `np_spsc_try_take` (owner guard, FIFO item move with ownership transfer and
  slot clear, open empty, closing-to-closed settlement).
- `spscArm` ↔ `np_spsc_arm` (owner guard, sticky fault, visible-work drain, closing-to-closed
  empty settlement, repeat arm, empty arm setting the arm bit).
- `spscDrainWake` ↔ `np_spsc_try_drain_wake` (owner guard, woke consuming pending, empty
  no-wake, failed sticky fault preserving the arm bit and non-open phase).
- `np_spsc_phase`, `np_spsc_queued`, `np_spsc_cancelled` and `np_spsc_wake_failed` correspond
  to the state `phase` field, `spscQueued` (logical head-to-tail payload list), and the
  cancelled and wake-failed state fields.
- `spscReleaseShell` ↔ last-shell quiescent release/finalizer path (reference decrement, or
  quiescent slot clear, counter reset, doorbell clear, closed phase and residual drop).

The invariant `SpscInv` records capacity validity, head and tail bounds, occupied bound,
slot-array length and canonical slot population, the revised non-open arm condition
`nonopen_unarmed_unless_faulted` (a non-open ring is unarmed unless faulted), cancelled and
wake-failed phase consequences, distinct marked entries, and dead-shell quiescence.
`SpscReach` is the reachability relation generated by the real transitions `new`,
`attachProducer`, `attachConsumer`, `offer`, `cut`, `take`, `arm`, `drainWake` and
`releaseShell`. `spsc_reachable_inv` shows every reachable state satisfies `SpscInv`.

The concrete module is intentionally standalone: it has no import edge to
`LeanInCore.Model.RuntimeContract` or any runtime module, and it makes **no refinement**
claim about the abstract `SpscArmState`/`RingState` models in `RuntimeContract.lean`.

## 4. Obligations and mutation controls

All theorem signatures are declared in `LeanIn/Model/LaneHandoffSpsc.lean`. The kernel-checked
groups are:

- **Invariant and creation.** `spsc_initial_inv`, `spsc_new_some_iff`, `spsc_new_inv`,
  `spsc_reachable_inv`, `spsc_offer_inv`, `spsc_cut_inv`, `spsc_take_inv`, `spsc_arm_inv`,
  `spsc_drainWake_inv`, `spsc_attachProducer_inv`, `spsc_attachConsumer_inv` and
  `spsc_releaseShell_inv`.
- **Ownership precedence and untouched refusals.** `spsc_offer_wrong_owner_precedes_fault`,
  `spsc_cut_wrong_owner_precedes_fault`, `spsc_take_wrong_owner_precedes_closed`,
  `spsc_arm_wrong_owner_precedes_fault`, `spsc_drainWake_wrong_owner_precedes_fault`,
  `spsc_offer_prepublication_refusal_untouched`, `spsc_offer_faulted_refusal_untouched` and
  `spsc_offer_full_refusal_untouched`.
- **Arm, publication and doorbell no-lost-wake.** `spsc_offer_unarmed_publishes`,
  `spsc_offer_armed_delivered_wakes`, `spsc_offer_armed_failed_faults`,
  `spsc_arm_empty_sets_armed`, `spsc_arm_visible_work_drains`, `spsc_arm_closing_empty_closes`,
  `spsc_arm_faulted_fails` and `spsc_arm_armed_offer_wakes`.
- **Take, close, cancel, drain and phase settlement.** `spsc_take_item_moves_one`,
  `spsc_take_empty_or_closed_untouched`, `spsc_cut_armed_delivered_kicks`,
  `spsc_cut_armed_failed_faults`, `spsc_cut_unarmed_no_kick`, `spsc_cut_second_already`,
  `spsc_drain_wake_woke_consumes`, `spsc_drain_wake_empty_no_wake`,
  `spsc_drain_wake_failed_faults` and `spsc_drain_wake_faulted_empty_fails`. The drain-wake
  failed transition preserves `armed` unchanged, matching `spsc_fail_wake` never clearing the
  arm bit.
- **Attach and quiescent residual release.** `spsc_attach_producer_once`,
  `spsc_attach_consumer_once`, `spsc_attach_closed_when_cut`,
  `spsc_release_not_last_keeps_queued` and `spsc_release_last_drops_residual_once`.
- **Reachable witnesses.** `spsc_reachable_armed_witness`,
  `spsc_reachable_full_refusal_witness`, `spsc_reachable_armed_offer_wake_witness`,
  `spsc_reachable_armed_offer_fault_witness`, `spsc_reachable_close_drain_witness`,
  `spsc_reachable_capacity_one_reuse_witness`, `spsc_reachable_release_residual_witness` and
  `spsc_reachable_wrong_owner_witness`. Every witness state is constructed through real
  `SpscReach` transitions, not a hand-filled state.
- **Breaking mutation controls.** `spscOfferNoWakeMutant` with
  `SpscOfferArmedWakeOk` and `bad_offer_no_wake_mutant_rejected` (an accepted armed offer that
  fails to set the pending doorbell is rejected); `spscTakeNoClearMutant` and
  `bad_take_no_clear_mutant_breaks_inv` (a take that does not clear the slot breaks
  `SpscInv`); `spscArmClosedMutant` and `bad_arm_closed_arms_mutant_breaks_inv` (an arm on a
  closed empty ring that sets the arm bit violates `nonopen_unarmed_unless_faulted`);
  `spscReleasePartialMutant` and `bad_release_partial_mutant_breaks_inv` (a last release that
  does not clear residual slots breaks `SpscInv`); and
  `spscOfferOwnerOrderMutant` with `bad_offer_owner_order_mutant_rejected` (a wrong-owner
  offer with a sticky fault must report `wrongOwner`, untouched, rather than `wakeFailed`).
  Each mutation witness is anchored to a reachable state and fails a named obligation or
  invariant.

The module is kernel-checked with allowed axioms only
(`{propext, Classical.choice, Quot.sound}`), no `sorryAx`, no custom `axiom`, no `@[extern]`,
no FFI/IO/libuv references and no `uv_` identifiers. The source-level audit strips comments
and rejects `sorry`, `axiom `, `@[extern`, `FFI`, `IO`, `libuv` and `uv_` tokens; the same
auditor and detector are exercised with affirmative and negative controls in the same invocation.

## 5. C trace conformance evidence

The test-only conformance surface is defined by
[`tests/spsc-core-refinement-contract.md`](../../tests/spsc-core-refinement-contract.md) and
the adjacent shell fixture [`tests/spsc-core-refinement-contract.sh`](../../tests/spsc-core-refinement-contract.sh)
with driver [`tests/spsc-core-refinement-driver.c`](../../tests/spsc-core-refinement-driver.c).
The fixture compiles a temporary `-DNATIVE_SYNC_TEST` object of `c/lane_handoff_spsc.c`, the
test-only driver, and a temporary Lean differential harness importing
`LeanIn.Model.LaneHandoffSpsc` in a `mktemp -d` directory outside tracked files. The driver
executes the real `np_spsc_*` exports in-process and reads ring state only through public
exports and read-only test probes; the harness executes the concrete model in-process. No
assertion reads a private Lean field, a private C structure, a network service, a language
model, a live clock or system entropy.

The scenario set is:

- **SPR1 — scripted differential trace conformance.** Scripted schedules cover capacity refusal
  `0`, non-power-of-two `3`, `2^62` and `2^62 + 5`; capacities `1`, `2`, `4` and `8`;
  attach, duplicate attach, and attach after close/cancel; wrong-owner refusal on every
  endpoint operation; fill/full refusal with the borrowed slot and queue untouched; FIFO take
  and capacity-1 reuse/wrap; arm on empty, repeated arm, armed offer with pending doorbell,
  `drainWake` woke then no-wake, arm with visible work as drain, unarmed offer with no
  pending doorbell; close/cancel on an armed empty ring and drain settlement; cancel flag set
  only on a first cancel cut; second cut as `alreadyCut`; offer after cut as `closed`; and
  wrong-owner precedence. Each case compares C and model traces with `mismatches=0` and its
  exact step count pinned in the contract page (at most 512 steps).
- **SPR2 — bounded deterministic exhaustive and seeded schedules.** Fixed batches with no
  clock or entropy: exhaustive short sequences over `{offer, take, arm, drainWake, close,
  cancel}` for capacities `1` and `2` and lengths 1 through 3, and a fixed 64-bit wrapping LCG
  over fixed seeds (`1`, `268`, `4242`) for capacities `1`, `2` and `4` and lengths 1 through
  12. The exact schedule and step counts are recorded in the contract page; every schedule's
  C and model traces match with `mismatches=0` in one harness process.
- **SPR3 — comparator mutation, trace-parser and script-parser negative controls.** On one
  valid trace base the same comparator accepts the unmodified C/model pair and rejects each
  single-field mutation with a named `step=<n> field=<f>` diagnostic: outcome, value,
  capacity/head/tail/armed, phase, cancelled, wakeFailed, queued order, queued count,
  producer/consumer owner, swapped traces, truncated step lists, truncated lines and
  malformed lines. The script parser rejects unknown op, duplicate `new`, first op not
  `new`, operation after failed `new`, malformed or overflowing capacity, payload or owner
  overflow, missing attach handle, wrong argument count, step overflow, NUL byte, and token
  or line overflow with exit `2` and a named diagnostic; a valid script exits `0` with
  `accepted=1`.
- **SPR4 — documentation, assumptions and limits detector.** A structural text detector
  accepts this page and the adjacent contract page when the required assumptions, model and
  empirical-conformance statements and limits are present, and rejects isolated-copy
  near-miss mutations claiming a C-source proof, a weak-memory proof, discharged obligations
  or removed limits; a stale-claim insertion control requires the exact named diagnostic for
  a retired claim and the real pages do not contain it.
- **SPR5 — test-only probe and production-archive boundary.** A production compile of
  `c/lane_handoff_spsc.c` without `NATIVE_SYNC_TEST` and the production
  `liblane_handoff_spsc.a` expose all 13 production symbols as defined text and zero
  `np_spsc_test_*` symbols; the `-DNATIVE_SYNC_TEST` object exposes the six probes plus all
  13 production symbols. Preprocessor output has zero probe occurrences in production and at
  least one in the test build while the production control `np_spsc_new` appears in both.
  `c/lane_handoff_common.c` remains unchanged, and the probes contain no lock symbols or
  calls.
- **SPR6 — model source, theorem-type, witness and axiom audit.** A temporary Lean checker
  importing `LeanIn.Model.LaneHandoffSpsc` confirms every approved statement exists with its
  approved type, audits every theorem's axioms through `Lean.collectAxioms` accepting only
  `{propext, Classical.choice, Quot.sound}` and rejecting `sorryAx` and unknown or duplicate
  names, and checks the reachable witness and mutation declarations. A source detector after
  comment stripping rejects the forbidden tokens above. Controls in the same invocation
  compile an allowed synthetic theorem, resolve `@[extern` in `LeanIn/Task/Sync.lean` and
  `sorry` in a synthetic file, and reject a synthetic custom `axiom` and synthetic `sorry`
  file with named diagnostics.

### Test-only probes

Six read-only probes are compiled only under `#ifdef NATIVE_SYNC_TEST` at the end of
`c/lane_handoff_spsc.c`, outside production behavior and the production archive:

- `np_spsc_test_capacity(ring)` returns `ring->capacity`.
- `np_spsc_test_head(ring)` returns `head & SPSC_TAIL_MASK`.
- `np_spsc_test_tail(ring)` returns `(tail_armed & SPSC_TAIL_MASK)`.
- `np_spsc_test_armed(ring)` returns the arm bit as `0`/`1`.
- `np_spsc_test_slot_at(ring, logical_index)` returns the borrowed slot pointer at the
  logical head-to-tail index, or `NULL` when the ring is null, empty or out of range.
- `np_spsc_test_ep_owner(endpoint)` returns the endpoint shell's stored owner id.

They allocate nothing, mutate nothing and take no lock (single-threaded test use). `NATIVE_SYNC_TEST`
is an existing recognized test/benchmark guard, so the probes are absent from a production
compile and the production archive.

### Script grammar and canonical trace

A script has one operation per non-empty line; blank lines and lines whose first
non-whitespace character is `#` are ignored; ASCII space, tab or carriage return is
whitespace. One ring exists per script; the first operation must be `new`, and a failed `new`
may be the only operation. The grammar is:

```text
new <capacity:u64>
attachProducer <owner>
attachConsumer <owner>
offer <payloadId> <owner>
take <owner>
arm <owner>
drainWake <owner>
close <owner>
cancel <owner>
```

Payload ids are scalar Lean Nat values of at most 19 decimal digits bounded by
`LEAN_MAX_SMALL_NAT`; capacities and owners are `u64` decimals of at most 20 digits. Limits:
at most 512 steps, at most 8 tokens per line, and tokens at most 63 bytes. Validation failures
(unknown op, wrong argument count, malformed/overflowing decimal, payload or owner overflow,
missing attach handle, duplicate `new`, first op not `new`, operation after failed `new`, step
overflow, NUL byte, token or line overflow) are setup failures (exit `2`), never a trace step
and never a pass.

The canonical trace has one line per script step, 1-based:

```text
trace|step=<n>|op=<name>|outcome=<canonical>|value=<pid|->|spsc=<capacity>:<head>:<tail>:<armed>:<phase>:<cancelled>:<wakeFailed>:<queued ids>|owners=<producerOwner|none>:<consumerOwner|none>|done=1
```

- Outcomes: `new=ok|err`; `attachProducer`/`attachConsumer=attached|alreadyAttached|closed`;
  `offer=accepted|full|closed|wrongOwner|wakeFailed`;
  `close`/`cancel=cut|alreadyCut|wrongOwner|wakeFailed`;
  `take=item|empty|closed|wrongOwner`; `arm=armed|drain|closed|wrongOwner|wakeFailed`;
  `drainWake=noWake|woke|wrongOwner|wakeFailed`.
- `value` is the payload id for a `take` item, otherwise `-`.
- `spsc` fields come from the probes and public queries: capacity, masked head, masked tail,
  armed `0|1`, phase `open|closing|closed`, cancelled `0|1`, wakeFailed `0|1`, and queued
  payload ids in logical head-to-tail order (`-` if empty), bounded by capacity (script trace
  capacities are at most 256; larger capacities appear only in `new` refusal cases).
- `owners` comes from `np_spsc_test_ep_owner` (`none` when unattached).
- Excluded ghost fields: model `doorbellPending`, `marked`, `dropped` and `shellCount` are not
  trace fields; the doorbell is observed through `drainWake` outcomes. Trace bounds: one
  record is at most 8192 bytes and the whole trace at most `512 × 8192 = 4,194,304` bytes
  (4 MiB); truncation or overflow is a setup failure (exit `2`), never a pass.

### Operation-to-model normalization

- `offer`, `close` and `cancel` call the model with `kick = .delivered`: the real eventfd
  nonblocking write/coalesced `EAGAIN` succeeds in the single-threaded driver, and persistent
  write failures are not injected.
- `drainWake` calls the model with `read = .woke` when the model's `doorbellPending` is true
  and `.empty` otherwise: the real eventfd read returns one coalesced kick or `EAGAIN`, and
  the model's `.failed` read outcome is not injected.
- Owner-mismatch precedence, full/closed refusal, attach state, phase transitions, slot order
  and the armed bit are compared exactly. Model `.failed` kick/read fault transitions are
  proved by the model obligations and mutation controls, not exercised by the C driver; this is
  an explicit limit.

### Base-revision absence check

At revision `56fa1406853bf388fa41d2b491af3c15d4578075`, the concrete model module
`LeanIn/Model/LaneHandoffSpsc.lean`, the trace contract and driver files, and the design page
were absent, `c/lane_handoff_spsc.c` had zero `NATIVE_SYNC_TEST` occurrences and zero
`np_spsc_test_*` probes, and no C-vs-model SPSC trace driver or equivalent appeared under
another name: `LeanIn/Runtime/LaneHandoff/Spsc.lean` held only opaque `@[extern "np_spsc_*"]`
declarations and runtime types; `LeanIn/Model/RuntimeContract.lean` held abstract
`SpscArmState`/`RingState` protocol models without the concrete slots, head/tail,
`tail_armed` or capacity mapping; `tests/spsc-handoff-contract.*` pinned public behavior with
probe payloads but had no C trace driver or model differential harness;
`tests/sync-core-channel-trace-contract.*` targeted `c/sync_core.c` channels, not SPSC; and
`tests/formal-impact-contract.*` was a coverage map and primitive registry. No equivalent
exposure existed under another name.

## 6. Limits and non-goals

- **Bounded traces are not a universal proof.** A mismatch falsifies conformance on that
  trace word; success on the bounded scripted and deterministic generated schedules does not
  establish universal conformance, and no test-suite sample is a universal compliance
  guarantee.
- **No proof from C semantics or ABI.** There is no C-source proof; this is not a refinement
  from C semantics, Lean ABI, compiler or FFI correspondence. The model does not prove that
  the compiled C code or Lean wrappers implement the transitions.
- **No weak-memory or ordering proof.** There is no weak-memory proof, no compiler-reordering
  or hardware-out-of-order model, and no atomic-ordering litmus or release/acquire
  compilation theorem. The ordered-atomic operations are modeled as ordered sequential
  transitions under the single-threaded serialization premise.
- **No concurrency, linearizability, progress or fairness claim.** There is no concurrent or
  interleaved-schedule proof, no linearizability proof, no progress or fairness theorem, no
  dual-mode executor integration and no wait-free or bounded-step lifecycle claim beyond the
  stated serialized transition semantics.
- **Scalar payload observation only.** The scalar Lean `Nat` trace driver observes queue,
  slot ownership, arm, doorbell, phase and owner behavior; it does not observe non-scalar
  `lean_mark_mt`, `lean_inc`, `lean_dec`, reference-count or finalizer effects. Existing
  H1–H3 probe-payload controls cover non-scalar marking, reference ownership and
  finalization; the model restrictions cover marking, retention, moved-out ownership and
  residual drops abstractly.
- **No eventfd fault injection in C.** The C trace driver does not inject eventfd write or
  read faults. Model `.failed` kick/read fault transitions and the `wakeFailed` sticky fault
  are proved by the model obligations and mutation controls only, not exercised through the
  real eventfd path.
- **No GC or lifetime timing claim.** GC scheduling, finalizer timing, and non-scalar
  finalizer observation are outside the scalar trace conformance evidence. The native ring has
  no public destroy export; `spscReleaseShell` models quiescent release and last-shell
  residual drop at the model level.
- **No abstract-model relation.** The concrete module has no import edge to
  `LeanInCore.Model.RuntimeContract` and claims no projection or refinement theorem to its
  abstract `SpscArmState`/`RingState` models.
- **Platform and capacity limits.** Results are stated for Linux x86_64 with the pinned Lean
  toolchain; capacities are bounded to trace width in scripted traces (at most 256 for trace
  fields; larger values only in `new` refusal cases), and trace bounds are fixed as stated
  above. Invalid capacity, allocation failure and error-message text are outside the model's
  value comparison.
- **Obligations remain open.** All eight runtime-contract refinement obligations remain
  undischarged; this module, its obligations and its bounded trace conformance evidence do not
  discharge any of them.

# Lane-handoff SPSC concrete model C trace conformance contract

`c/lane_handoff_spsc.c` implements the bounded single-producer/single-consumer arm/doorbell ring
and its 13 exported `np_spsc_*` operations. The pure-Lean concrete state and transition model in
`LeanIn/Model/LaneHandoffSpsc.lean` (`LeanIn.Model.LaneHandoffSpsc`) models the same ring fields
(`capacity`, `slots`, `head`, packed `tail`/`armed`, `phase`, `cancelled`, `wake_failed`, endpoint
owners, coalesced doorbell state, marked payloads, dropped residuals and shell references) and
operation family under a single-threaded, serialized operation-order premise.

This page fixes the empirical conformance boundary between those two implementations: a test-only
C trace driver over the real exported `np_spsc_*` operations and read-only `np_spsc_test_*` probes,
and a temporary Lean differential harness that executes the concrete model on the same script and
compares canonical observable trace fields.

**This is empirical C-to-concrete-model trace conformance evidence only under the stated
assumptions.** It is not a C-source proof; there is no C-source proof of `c/lane_handoff_spsc.c`.
It is not a refinement from C semantics, Lean ABI, compiler or FFI correspondence — not a
refinement — and it is not a weak-memory proof; there is no weak-memory proof of the ordered-atomic
memory orders as written in `c/lane_handoff_spsc.c`. It is not a linearizability, progress or
fairness proof, not a concurrent or interleaved-schedule proof, and it discharges none of the eight
obligations: all eight obligations remain undischarged. A mismatch falsifies conformance on that
trace word; success on bounded traces does not establish universal conformance. No production
runtime behavior changes.

## Actor and boundary

**Actor.** A maintainer or developer invokes `tests/spsc-core-refinement-contract.sh <scenario>`
from the repository root through the pinned development shell.

**External boundary.** The shell fixture invocation, its exit status and its `|`-separated
`key=value` records. The fixture compiles a temporary `-DNATIVE_SYNC_TEST` object of
`c/lane_handoff_spsc.c`, the test-only `tests/spsc-core-refinement-driver.c` and a temporary Lean
differential harness importing `LeanIn.Model.LaneHandoffSpsc` into a `mktemp -d` directory, links
them with the pinned Lean toolchain and runs the harness. The driver executes the real exported C
operations in-process and observes ring state through public queries and the six read-only test
probes; the harness executes the concrete model in-process from the built module. Assertions read
no private Lean field, no private C structure, no network service, no language model, no live clock
or system entropy.

**Mock shape.** None beyond the deterministic scalar driver and pure-model harness: scalar Lean
`Nat` payload ids bounded by `LEAN_MAX_SMALL_NAT`, ordered scripted operations, fixed-seed
deterministic schedules, and a real nonblocking eventfd doorbell with no I/O fault injection.

**Commands.**

```sh
nix develop -c bash tests/spsc-core-refinement-contract.sh SPR1
nix develop -c bash tests/spsc-core-refinement-contract.sh SPR2
nix develop -c bash tests/spsc-core-refinement-contract.sh SPR3
nix develop -c bash tests/spsc-core-refinement-contract.sh SPR4
nix develop -c bash tests/spsc-core-refinement-contract.sh SPR5
nix develop -c bash tests/spsc-core-refinement-contract.sh SPR6
```

**Exit status.** `0` means every relation of the selected scenario holds. `1` means a scenario
assertion or comparator mismatch failed, including a rejected mutation whose diagnostic did not
name the expected step and field. `2` is a setup, build, compile, link, parser, watchdog,
precondition or script-parser failure and is never a scenario pass.

## Scenarios

- **SPR1 — scripted differential trace conformance.** Thirteen scripted schedules cover capacity
  refusal `0`, non-power-of-two `3`, `2^62` and `2^62 + 5` (`new=err`); capacities `1`, `2`, `4`
  and `8`; attach, duplicate attach and attach after close/cancel; owner mismatches on every
  endpoint operation; fill/full refusal with slots and queue unchanged; FIFO take and capacity-1
  reuse/wrap; arm on empty, repeat arm, armed offer with pending doorbell, `drainWake` woke then
  no-wake, arm with visible work as drain, unarmed offer with no pending doorbell; close and cancel
  on an armed empty ring with a pending kick; close/cancel FIFO drain and closing-to-closed on
  empty; the cancel flag set only on a first cancel cut; second cut `alreadyCut`; offer after cut
  `closed`; and wrong-owner precedence over closed state (faulted-state precedence is model-proven,
  not exercised by this fault-free driver). The case names and step
  counts are `new-zero=1`, `new-nonpow2=1`, `new-at-max=1`, `new-over-max=1`, `cap1-fifo-arm=17`,
  `cap2-wrap-full=19`, `cap4-close-drain=18`, `cap8-arm-drain=12`, `cap8-cancel-armed=14`,
  `close-armed-empty=10`, `cancel-drain-fifo=11`, `owner-mismatches-duplicate=22` and
  `attach-after-cut=7`: 13 scripts, 134 steps. Every schedule emits one
  `trace|role=differential|case=<name>|steps=<n>|mismatches=0|done=1` record and the batch summary
  `batch|role=differential|scripts=13|steps=134|mismatches=0|done=1`.
- **SPR2 — bounded deterministic exhaustive and seeded schedules.** The same differential oracle
  runs two fixed batches with no clock or entropy dependence. `exhaustive-spsc` runs capacities `1`
  and `2`, all sequences of length 1 through 3 over `{offer, take, arm, drainWake, close, cancel}`
  with fixed producer owner `7`, consumer owner `9` and fresh payload ids per step, after the
  three-step `new`, `attachProducer 7`, `attachConsumer 9` prelude — 516 schedules, 3000 steps.
  `generated-seeded` runs fixed seeds `1`, `268` and `4242`, 32 schedules per seed, lengths 1
  through 12 and capacities drawn from `{1, 2, 4}` using the fixed 64-bit wrapping LCG
  (`state * 6364136223846793005 + 1442695040888963407`) whose initial state is
  `seed * 6364136223846793005 + UInt64.ofNat (idx + 1)` — 96 schedules, 892 steps (seed step sums
  316, 292 and 284). Total: 612 schedules, 3892 steps in one harness process. Every schedule's C
  and model traces must match (`mismatches=0`).
- **SPR3 — comparator mutation, trace-parser and script-parser negative controls.** On one valid
  15-step trace base, the same comparator accepts the unmodified C/model pair
  (`ctl|role=positive-control|case=valid-pair|accepted=1|steps=15|done=1`) and rejects each
  single-field mutation with a named `step=<n> field=<f>` diagnostic: `outcome`, `value`,
  `spsc.capacity`, `spsc.head`, `spsc.tail`, `spsc.armed`, `spsc.phase`, `spsc.cancelled`,
  `spsc.wakeFailed`, `spsc.queued` (order), `spsc.queuedCount` (count), `owners.producer`,
  `owners.consumer`, and swapped traces (`step=1 field=spsc.capacity`). Truncated step lists report
  `step=15 field=steps`; truncated and malformed trace lines are rejected by the same parser with
  the named diagnostics `expected 7 fields after trace` and `malformed decimal 'x'`. Separately the
  script parser rejects unknown op, duplicate `new`, first op not `new`, operation after failed
  `new`, malformed or overflowing capacity, payload or owner overflow, missing producer or consumer
  attach handle, wrong argument count, step overflow, NUL byte, token overflow and too many tokens
  with exit `2` and a named diagnostic; a valid 15-step script through the same parser exits `0`
  with `accepted=1`.
- **SPR4 — documentation, assumptions and limits detector with near-miss controls.** A structural
  text detector over `docs/design/17-spsc-refinement.md` and this page accepts them when the
  required assumptions, model and empirical-conformance statements and limits are present, and
  rejects isolated-copy near-miss mutations by the same detector in one invocation: a copy claiming
  a C-source proof, a copy claiming a weak-memory proof, a copy claiming discharged obligations
  (removing `all eight obligations remain undischarged`), and a copy removing the explicit
  empirical/trace limit `empirical C-to-concrete-model`. A stale-claim insertion control appends
  the retired absence claim for this module — the fixture holds its exact `stale-term` literal,
  which is absent from both pages — into an isolated copy of `docs/design/17-spsc-refinement.md`
  and requires the exact log line `stale-term: docs/design/17-spsc-refinement.md: <term>`. Each
  rejection checks the exact relation line, not merely a nonzero exit.
- **SPR5 — test-only probe and production-archive boundary.** A production compile of
  `c/lane_handoff_spsc.c` without `NATIVE_SYNC_TEST` and the built production
  `.lake/build/lib/liblane_handoff_spsc.a` expose all 13 production symbols as defined text (`T`)
  and zero `np_spsc_test_` symbols; the test-native object (`-DNATIVE_SYNC_TEST`) exposes the six
  probes plus all 13 production symbols. Preprocessor output has zero probe occurrences in
  production and at least one in the test build for each probe, while the production control
  `np_spsc_new` appears in both. The same symbol detector resolves the affirmative controls
  `np_spsc_new` and `np_spsc_try_offer` in the production archive. Probe functions contain no lock
  symbols or lock calls. The `c/lane_handoff_common.c` production archive symbol set is
  unchanged (`12` `np_lane_slot_*` exports, zero `np_spsc_test_` symbols) and its source contains
  zero `NATIVE_SYNC_TEST` or `np_spsc_test_` occurrences.
- **SPR6 — model source, theorem-type, witness and axiom audit with negative controls.** A temporary
  Lean checker importing `LeanIn.Model.LaneHandoffSpsc` confirms every approved definition and
  theorem signature exists with its approved type (including all invariant, ownership, arm/doorbell,
  cut, drain, attach, release, reachable witness and mutation-control declarations). Every theorem
  in the 56-theorem manifest is audited through `Lean.collectAxioms`, accepting only
  `{propext, Classical.choice, Quot.sound}` and rejecting `sorryAx`, unknown names, duplicate names
  and non-theorem names with a named diagnostic. A source detector after comment stripping rejects
  `sorry`, `axiom `, `@[extern`, `FFI`, `IO`, `libuv` and `uv_` tokens in
  `LeanIn/Model/LaneHandoffSpsc.lean`. Same-run controls compile and accept a synthetic allowed
  theorem, resolve `@[extern]` in `LeanIn/Task/Sync.lean` and `sorry` in a synthetic file, and
  reject a synthetic custom `axiom` theorem and a synthetic `sorry` theorem through the same
  auditor, naming `customBadAxiom` and `sorryAx`. Unknown and duplicate manifest names are also
  rejected by the same record auditor. The fixture also records its local `PATH` probe observation:
  when `command -v omp-proof` resolves, it reports `tool=present`; when it is absent it reports
  `tool=absent|limit=omp-proof-unavailable` and claims no proof receipt. The canonical whole-module
  receipt is `<evidence-dir>/proof-receipt.json`, produced by
  `omp-proof receipt LeanIn/Model/LaneHandoffSpsc.lean <evidence-dir>` with the built Lake artifacts,
  followed by `omp-proof axioms <evidence-dir>`.

## Script grammar

One operation per non-empty line; blank lines and lines whose first non-whitespace character is `#`
are ignored. Whitespace is ASCII space, tab or carriage return. One ring exists per script; the
first operation must be `new`, and a failed `new` may be the only operation.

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

`owner` is a u64 script-level identity (not a Lean payload) of at most 20 decimal digits.
`capacity` is a u64 decimal of at most 20 digits; a valid capacity is `0 < cap < 2^62` and a power
of two, and an invalid capacity is a failed `new`. `payloadId` is a scalar Lean `Nat` value of at
most 19 decimal digits bounded by `LEAN_MAX_SMALL_NAT`. Endpoint operations require the
corresponding endpoint to have been attached (grammar error exit `2` otherwise); duplicate attach
is allowed as a trace operation (`alreadyAttached`/`closed` with no endpoint replacement). Script
limits: at most 512 steps, 8 tokens per line and 63-byte tokens.

Script validation failures are setup failures (exit `2`), never a trace step and never a pass:
unknown op, wrong argument count, malformed or overflowing decimal, payload or owner id overflow,
missing attach handle, duplicate `new`, first op not `new`, operation after failed `new`, step
overflow, NUL byte, token overflow and too many tokens.

## Canonical trace grammar

One line per executed script step, 1-based:

```text
trace|step=<n>|op=<name>|outcome=<canonical>|value=<pid|->|spsc=<capacity>:<head>:<tail>:<armed>:<phase>:<cancelled>:<wakeFailed>:<queued ids>|owners=<producerOwner|none>:<consumerOwner|none>|done=1
```

- `outcome` canonical values: `new=ok|err`;
  `attachProducer`/`attachConsumer=attached|alreadyAttached|closed`;
  `offer=accepted|full|closed|wrongOwner|wakeFailed`;
  `close`/`cancel=cut|alreadyCut|wrongOwner|wakeFailed`;
  `take=item|empty|closed|wrongOwner`; `arm=armed|drain|closed|wrongOwner|wakeFailed`;
  `drainWake=noWake|woke|wrongOwner|wakeFailed`.
- `value` is the payload id for a `take` item outcome and `-` otherwise.
- `spsc` is `-` when `new` failed and the ring was never created; otherwise its fields come from
  the probes and public queries: capacity, masked head, masked tail, armed `0|1`, phase
  `open|closing|closed`, cancelled `0|1`, wakeFailed `0|1`, and queued payload ids in logical
  head-to-tail order (`-` if empty), bounded by capacity. Script trace capacities are at most 256;
  larger capacities appear only in `new` refusal cases.
- `owners` comes from `np_spsc_test_ep_owner` (`none` when that endpoint is unattached); on a
  failed `new` both are `none`.
- Excluded model ghost fields: `doorbellPending`, `marked`, `dropped` and `shellCount` are not
  trace fields; the doorbell is observed through `drainWake` outcomes. Trace bounds: one record is
  at most 8192 bytes and the whole trace at most `512 × 8192 = 4,194,304` bytes (4 MiB);
  per-record or total truncation/overflow is a setup failure (exit `2`), never a pass.

## Operation-to-model normalization

| C operation / probe | Concrete model | Normalization and comparison |
| --- | --- | --- |
| `np_spsc_new(cap)` | `spscNew cap` | valid capacity `0 < cap < 2^62` and power of two; invalid capacity model `none` vs C typed `IO.Error.userError` (`new=err`); probes compare capacity, head, tail, armed, phase, cancelled, wakeFailed and queued order |
| `np_spsc_attach_producer` / `np_spsc_attach_consumer` | `spscAttachProducer` / `spscAttachConsumer` | `attached|alreadyAttached|closed`; stored owner compared through `np_spsc_test_ep_owner`; duplicate attach keeps the existing endpoint handle |
| `np_spsc_try_offer` | `spscOffer ... .delivered` | `accepted|full|closed|wrongOwner|wakeFailed`; pre-publication refusal leaves slots/tail/queue unchanged; armed delivered offer sets pending doorbell; scalar payload id is decoded from the returned value |
| `np_spsc_close` / `np_spsc_cancel` | `spscClose` / `spscCancel ... .delivered` | `cut|alreadyCut|wrongOwner|wakeFailed`; first cut transitions to closing, claims armed and kicks when armed; cancel sets sticky cancelled flag; second cut is `alreadyCut` |
| `np_spsc_try_take` | `spscTake` | `item pid|empty|closed|wrongOwner`; item moves one payload out, clears its slot and advances head; empty closing settles to closed |
| `np_spsc_arm` | `spscArm` | `armed|drain|closed|wrongOwner|wakeFailed`; visible work drains, closing empty settles to closed, empty open sets armed bit, repeat arm reports armed, arm issues no doorbell write |
| `np_spsc_try_drain_wake` | `spscDrainWake` | model read input is `.woke` when `doorbellPending` is true and `.empty` otherwise; `woke` consumes pending, empty no-fault reports `noWake` |
| `np_spsc_phase` / `np_spsc_queued` / `np_spsc_cancelled` / `np_spsc_wake_failed` | state phase, `spscQueued`, cancelled, wakeFailed | observed through public queries and compared exactly |
| `np_spsc_test_capacity` / `np_spsc_test_head` / `np_spsc_test_tail` / `np_spsc_test_armed` / `np_spsc_test_slot_at` / `np_spsc_test_ep_owner` | observable projection of `SpscState` and endpoint owners | read-only probes; slot order read through the borrowed `np_spsc_test_slot_at` pointer; model ghost fields excluded |

The model `.failed` kick and doorbell-read fault transitions and the sticky `wakeFailed` state are
proven by the model obligations and mutation controls, not exercised through the real eventfd path
by this driver; this is an explicit limit.

### Test-only probes

Six read-only probes are compiled only under `#ifdef NATIVE_SYNC_TEST` at the end of
`c/lane_handoff_spsc.c`:

- `np_spsc_test_capacity(ring)` returns `ring->capacity`.
- `np_spsc_test_head(ring)` returns `head & SPSC_TAIL_MASK`.
- `np_spsc_test_tail(ring)` returns `(tail_armed & SPSC_TAIL_MASK)`.
- `np_spsc_test_armed(ring)` returns the arm bit as `0`/`1`.
- `np_spsc_test_slot_at(ring, logical_index)` returns the borrowed slot pointer at the logical
  head-to-tail index, or `NULL` when null, empty or out of range.
- `np_spsc_test_ep_owner(endpoint)` returns the endpoint shell's stored owner id.

They allocate nothing, mutate nothing and take no lock (single-threaded test use). They are absent
from a production compile and the production archive.

## Platform, threading, ABI and build assumptions

- **Single-threaded serialized driver and script order.** Each script operation completes before
  the next; there are no concurrent calls, racing arm/offer/take/cut operations, asynchronous
  wakes, or interleaved schedules. The scripted operation order is the sole transition order.
- **Ordered atomic operations as written.** The C11 `_Atomic` loads, stores, exchanges and
  compare-exchanges use the memory orders written in `c/lane_handoff_spsc.c`: the release/acquire
  exchange of the packed `tail_armed` publication, acquire loads of `tail_armed`, the seq_cst phase
  compare-exchange, the release `head` store and the release/acquire flags. These ordered-atomic
  operations are modeled as ordered sequential transitions between endpoints; no weak-memory,
  compiler-reordering or hardware-out-of-order semantics are modeled.
- **Coalesced eventfd doorbell.** The eventfd doorbell is modeled as one pending boolean; kicks
  coalesce and `EAGAIN` is success/coalesced. The fixed at-most-three doorbell attempt bound
  (`SPSC_DOORBELL_ATTEMPTS`) is collapsed into one read/kick outcome input; persistent failures are
  the explicit `.failed` input rather than a counted retry trace.
- **Pinned Lean C ABI and scalar Lean Nat payload ids.** Payloads are scalar Lean `Nat` values
  bounded by `LEAN_MAX_SMALL_NAT`, constructed and decoded through the pinned Lean C API.
  Non-scalar marking, reference-count and finalizer effects are outside this scalar driver; existing
  H1–H3 probe-payload controls cover them.
- **Linux x86_64 and pinned toolchain.** Tested platform is Linux x86_64 with the repository's
  pinned Lean toolchain v4.35.0; no other platform, compiler or ABI compatibility is claimed.
- **Allocation and capacity.** Valid capacity is `0 < cap < 2^62` and a power of two; native
  allocation failures are outside the model and assumed to succeed for valid capacity.
- **No Lake target and no tracked writes.** The fixture compiles into a `mktemp -d` directory and
  removes it on exit; the production archives are inspected read-only.

## Negative and mutation controls

- **Comparator affirmative control:** the same comparator accepts an unmodified valid C/model pair
  in the same invocation as the mutations.
- **Single-field mutations:** outcome, value, capacity/head/tail/armed, phase, cancelled,
  wakeFailed, queued order, queued count, producer/consumer owner, swapped traces, truncated step
  list, truncated line and malformed line are each rejected with a named diagnostic. A control that
  is accepted or reports an unexpected diagnostic fails the scenario.
- **Driver/parser negative controls:** unknown op, duplicate `new`, first op not `new`, operation
  after failed `new`, malformed or overflowing capacity, payload overflow, owner overflow, missing
  producer/consumer attach handle, wrong argument count, step overflow, NUL byte, token overflow
  and too many tokens each exit `2` through the same parser; a valid script through that parser
  exits `0` with `accepted=1`.
- **Documentation detector:** both owning pages are accepted and five isolated-copy negative
  controls are rejected by the same detector in the same invocation: four near-miss copies claiming
  a C-source proof, a weak-memory proof, discharged obligations or removed empirical limits, plus
  `stale-claim-present`, which inserts the retired absence claim into `docs/design/17-spsc-refinement.md`
  and requires the exact `stale-term: docs/design/17-spsc-refinement.md: ...` log line.
- **Probe/archive detector:** the test-native object exposes all six probes while the production
  object/archive exposes the production symbols and zero test probe symbols; the same detector
  resolves the production affirmative controls; probe functions contain no lock symbols or calls.
- **Model source and axiom audit:** every approved declaration type-checks, every manifest theorem
  uses allowed axioms only, and the same source detector and axiom auditor reject synthetic
  `sorry`/`axiom`/unknown/duplicate controls in the same invocation.

## Limits

This contract records **empirical C-to-concrete-model** trace conformance on the listed bounded
scripted and deterministic generated schedules under the single-threaded, serialized operation
order and pinned Lean C ABI assumptions. It is not a C-source proof, not a refinement from C
semantics, Lean wrappers or compiler/FFI correspondence, not a weak-memory proof, not an
atomic-ordering proof, not a linearizability, progress or fairness proof, not a concurrent or
interleaved-schedule proof. The scalar Lean `Nat` driver does not observe non-scalar marking,
`lean_mark_mt`, `lean_inc`, `lean_dec`, reference-count or finalizer effects (existing H1–H3
controls cover probe payloads); the driver does not inject eventfd faults (`wakeFailed` transitions
are model-only); GC scheduling and finalizer timing are not claimed; the native ring has no public
destroy export and model-level shell release is tested in the model obligations; the concrete
module has no import edge to `LeanInCore.Model.RuntimeContract` and claims no relation to its abstract
`SpscArmState`/`RingState` models. All eight runtime-contract obligations remain undischarged. A
mismatch falsifies conformance on that trace word only; success on these bounded traces does not
establish universal conformance.

## Base-revision absence check at `56fa1406853bf388fa41d2b491af3c15d4578075`

Observed read-only against the clean revision using `git ls-tree`, `git grep` and `git show`; no
working-tree file was modified and no reconstructed cut or watchdog timeout was used.

- **Absence evidence (`role=absence-evidence`).** At revision
  `56fa1406853bf388fa41d2b491af3c15d4578075`, these paths are absent (zero entries from
  `git ls-tree -r --name-only <rev> -- <path>`): `LeanIn/Model/LaneHandoffSpsc.lean`,
  `tests/spsc-core-refinement-contract.md`, `tests/spsc-core-refinement-contract.sh`,
  `tests/spsc-core-refinement-driver.c`, `docs/design/17-spsc-refinement.md`, and the
  `tests/spsc-core-refinement/` directory; the glob `spsc.*refinement|refinement.*spsc` has zero
  path matches. Whole-tree fixed-string matching-line counts under
  `git grep -n -F -- <token> <rev> -- . | wc -l` are `0` for `SpscCoreState`, `SpscCoreOp`,
  `SpscCoreInv`, `SpscCoreOffer`, `SpscCoreTake`, `SpscCoreArm`, `np_spsc_test_`,
  `np_spsc_test_capacity`, `np_spsc_test_head`, `np_spsc_test_tail`, `np_spsc_test_armed`,
  `np_spsc_test_slot_at`, `np_spsc_test_ep_owner`, `spsc-core-trace`, `spsc-c-refinement|`,
  `spscRefinementTrace`, `spsc_core_refinement`, `SPR1`–`SPR6`, and `SpscCore`; the regular
  expression `SPR[0-9]` has zero matching lines. The planned path fragment `LaneHandoffSpsc`
  appears only at `ROADMAP.md:61`, and `spsc-core-refinement` appears only at `ROADMAP.md:64-66`
  (`tests/spsc-core-refinement-contract.md`, `tests/spsc-core-refinement-contract.sh` and
  `tests/spsc-core-refinement-driver.c`); line 67 is `docs/design/17-spsc-refinement.md`
  (containing `spsc-refinement`, not either quoted fragment). All appear only as planned paths,
  never in an implemented file or contract. At that revision `c/lane_handoff_spsc.c` has `0`
  occurrences of `NATIVE_SYNC_TEST` and `0` occurrences of `np_spsc_test_`, and carries its 13
  production `LEAN_EXPORT` declarations; no C trace driver for `np_spsc_*` exists under any name
  in `tests/`.
- **Detector-validity control (`role=detector-validity-control`).** The same search detector
  resolves existing items at that revision: `np_spsc_try_offer` at
  `c/lane_handoff_spsc.c:378` and `np_spsc_arm` at `c/lane_handoff_spsc.c:462`; `SpscArmState` at
  `LeanIn/Model/RuntimeContract.lean:6904`, `RingState` at `LeanIn/Model/RuntimeContract.lean:8957`
  and `RingStep` at `LeanIn/Model/RuntimeContract.lean:9008`; existing files
  `tests/spsc-handoff-contract.md`, `tests/sync-core-channel-trace-contract.md` and
  `tests/formal-impact-contract.md` are present. Counting matching lines with
  `git grep -n -F -- <token> <rev> -- . | wc -l`, `CCT1` has 20 matching lines, `H1` has 666
  matching lines (665 text lines plus one binary summary line; the summed `git grep -c` count is
  676 because it counts 11 binary chunks in `docs/assets/LeanIn.png`), and `SPSC` has 284 matching
  lines; `CCT1` and `SPSC` report 20 and 284 under both line-oriented and summed instruments.
  The planned paths resolve in `ROADMAP.md`. The zero matching-line counts above are absence, not
  a dead detector.
- **Equivalent exposure under another name (`role=equivalent-exposure`).** At that revision
  `LeanIn/Runtime/LaneHandoff/Spsc.lean` declares only opaque `SpscRing`, `SpscProducer` and
  `SpscConsumer` and `@[extern "np_spsc_*"]` FFI operations with runtime result types, with no
  concrete Lean state fields or transition model. `LeanIn/Model/RuntimeContract.lean` holds only
  the abstract `SpscArmState` and `RingState` protocol models (phase, subscription/owner, armed,
  fault, queues, retained/drain lists) without the concrete `slots`, `head`, `tail`, `tail_armed`
  or capacity mapping of the real C ring. `tests/spsc-handoff-contract.md` and `.sh` contain zero
  matches for `trace|step=`, `spsc-c-refinement`, `LaneHandoffSpsc` and `np_spsc_test_`; they pin
  public behavior with probe payloads and have no C trace driver or model differential harness.
  `tests/sync-core-channel-trace-contract.sh` targets `c/sync_core.c` (`np_sync_chan_*`) and
  `c/sync_core.c` channels, not the SPSC ring; `tests/formal-impact-contract.*` is a coverage map
  and primitive registry. No concrete SPSC model, `np_spsc_test_*` probe, C trace driver or
  differential harness for this ring exists under another name at the base revision.

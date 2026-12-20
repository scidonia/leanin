# 18 — Pinned-cell owner/foreign queue: concrete model and trace conformance (#270)

The pinned lane keeps a worker's deliveries in a native cell: an owner-only FIFO, a foreign inbound FIFO under
a submission mutex, an owner-only foreign backlog and a readiness word ([04 — Pinning](04-pinning.md),
[`c/pinned_cell.c`](../../c/pinned_cell.c)). This page records the concrete sequential model of those queues in
[`LeanIn/Model/PinnedCellCore.lean`](../../LeanIn/Model/PinnedCellCore.lean) and the empirical
C-to-concrete-model trace conformance harness in
[`tests/pinned-cell-core-refinement-contract.md`](../../tests/pinned-cell-core-refinement-contract.md).

The model is a pure-Lean record of the cell's **sequential operation semantics** under a single-threaded,
serialized execution assumption. The harness compares canonical traces of the shipped C exports against the
model's executable transition function. That comparison is empirical C-to-concrete-model evidence only: it is
not a C-source proof, not a weak-memory proof, not a refinement, and it establishes neither linearizability
nor progress; all eight obligations remain undischarged.

## Model scope

[`LeanIn/Model/PinnedCellCore.lean`](../../LeanIn/Model/PinnedCellCore.lean) imports only `Std`. It defines:

- `ItemId` as `Nat`, and `State` with the native cell state — `owner`, `foreign`, `backlog`, `ready`, `depth`,
  `taken`, `prefer`, `closed`, `destroyed` — plus the ghost ledgers `seen`, `marked`, `held` and `released`.
- `View`, the observable projection that drops the ghost ledgers.
- `PushOutcome` (`.accepted`, `.refused`), `TakeOutcome` (`.none`, `.some item`) and `Outcome` (`.push`,
  `.take`, `.unit`).
- `Op`: `pushOwner item`, `tryPushForeign item`, `pushAfterClose item`, `take`, `dropHeld item`,
  `closeAdmission`, `setPrefer value`, `destroy` and `finalize`. `Op.pushItem?` names the pushed item.
- `init`, the empty cell with all flags clear and counters zero.
- `project`, `spec`, `Step`, `apply`, `Trace` and `Inv`.

The ghost ledgers are outside the native cell's storage and record ownership facts that the cell's observable
state does not expose:

| Ledger | Meaning |
| --- | --- |
| `seen` | Every item id a push has named. Pushes assume a fresh id not already in `seen`. |
| `marked` | Items known to have been marked before publication (accepted pushes and held items). |
| `held` | Items transferred to the caller by a successful take and not yet dropped. |
| `released` | Items released by a refused push, a `dropHeld` of a held item, or teardown of queued items. |

`Step` is the inductive relation between `Op`, a pre-state, an `Outcome` and a post-state. `apply` is the
executable transition function that agrees with `Step` (`step_apply`). `spec` is an independent specification
over `View`; `Step` refines it (`step_refines_spec`). `Trace` is the finite sequence of `Step` transitions
starting from a state, with its operation and outcome lists. `Inv` is the state invariant: seen ids are
distinct; the queue, held and released segments partition `seen` as a duplicate-free union; `depth` equals the
total queued length; `ready` matches a non-empty foreign inbound queue; the tombstone shape empties every
queue and clears readiness and depth; and queued and held items are marked, marked items are seen, and
`marked` has no duplicates.

## Operation mapping

| Operation | Native C entry or event (`c/pinned_cell.c`) | Model `Op` and observable outcome |
| --- | --- | --- |
| Create | `np_pinned_cell_new` | Starting state `init`; allocation failure is a harness setup condition, not a transition. |
| Owner push | `np_pinned_cell_push_owner` | `.pushOwner item`; `.push .accepted` appends to `owner` and increments `depth`, or `.push .refused` on a tombstone consumes the item unmarked. |
| Foreign push | `np_pinned_cell_try_push_foreign` | `.tryPushForeign item`; accepted only while admission is open and the cell is live, appending to `foreign`, setting `ready` and incrementing `depth`; otherwise refused and released unmarked. |
| Close-path push | `np_pinned_cell_push_after_close` | `.pushAfterClose item`; ignores `closed` but refuses on a tombstone, otherwise appends to `foreign`, sets `ready` and increments `depth`. |
| Take | `np_pinned_cell_take` | `.take`; `.take (.some item)` pops owner FIFO, then backlog, then detaches and pops foreign inbound; increments `taken`, decrements `depth`, clears `prefer`, and puts the item in the caller's `held` ledger. Empty or tombstone returns `.take .none`. |
| Read counters | `np_pinned_cell_depth`, `_taken`, `_ready`, `_prefer` | Read the matching `State` projections; they are observations, not transitions. |
| Set preference | `np_pinned_cell_set_prefer` | `.setPrefer value`; sets `prefer` and returns `.unit`. |
| Close admission | `np_pinned_cell_close` | `.closeAdmission`; sets `closed` and returns `.unit`. |
| Destroy | `np_pinned_cell_destroy` | `.destroy`; idempotently sets the tombstone, clears the queues, readiness and depth, and moves queued ids to `released` exactly once. |
| Drop held item | No cell export; caller releases a returned item | `.dropHeld item`; valid only for a currently held id, erases it from `held` and appends it to `released`. |
| Finalizer | The external shell finalizer | `.finalize`; uses the same queued release path as `destroy`, then frees the shell. |

## Kernel-checked theorems, witnesses and mutation controls

`LeanIn.Model.PinnedCellCore` declares forty theorems, all checked by the Lean kernel with no `sorry`, no
custom `axiom`, no `@[extern]`, no FFI, no `IO` and no libuv reference. The permitted axioms are the standard
`propext`, `Classical.choice` and `Quot.sound`.

- **Executable agreement and invariant.** `step_apply` relates `Step` to `apply`; `init_inv` establishes
  `Inv init`; `step_preserves_inv`, `teardown_state_inv`, `trace_invariant` and `trace_preserves_inv` preserve
  the invariant across one step and across finite traces.
- **View specification.** `step_refines_spec` shows every concrete step's outcome and projected post-state
  equal `spec` on the projected pre-state.
- **List and queue lemmas.** `perm_cons_append`, `perm_erase_cons`, `not_mem_of_nodup_append_cons`,
  `mem_queues_iff`, `mem_queues_owner`, `mem_queues_foreign`, `mem_queues_backlog`, `queues_owner_append`,
  `queues_foreign_append`, `queues_take_owner`, `queues_take_backlog`, `queues_take_inbound`,
  `isEmpty_append_singleton` and `mem_append_of_mem_left` support membership and ordering reasoning.
- **Ownership and lifecycle.** `refused_push_releases_item_unmarked` states a refused push leaves the item
  seen, released, unmarked and every queue and counter unchanged. `accepted_push_marks_and_queues` states an
  accepted push marks the item and routes it to `owner` or `foreign` while preserving readiness for an owner
  push. `take_transfers_owned_ref` states a successful take moves the item out of every queue into `held`,
  decrements depth, increments taken, clears `prefer` and leaves admission and the tombstone unchanged.
  `take_none_is_stutter` states a take returning none does not alter the state; `stale_ready_unreachable`
  excludes a set readiness word with an empty foreign queue under `Inv`. `destroy_releases_queues_once` and
  `finalize_releases_queues_once` state teardown of a live cell releases the queued lists once while leaving
  held items and preference untouched; `destroy_finalize_idempotent` and `finalize_destroy_idempotent` state
  the two teardown orders leave the post-teardown state unchanged on a second teardown.
- **Reachable witnesses.** `reachable_take_order_witness` exhibits a reachable trace where owner FIFO items
  are taken before foreign inbound and backlog items and `take` returns none at empty with depth zero.
  `reachable_close_destroy_witness` exhibits admission closure refusing a later foreign push unmarked while
  an owner push and close-path push remain accepted, held items surviving destroy, and repeated destroy and
  finalize acting idempotently. `reachable_prefer_witness` exhibits preference preserved across a failed
  take, cleared by a successful take, and preserved across destroy.
- **Mutation controls.** Seven theorem witnesses isolate what each invariant or specification clause excludes:
  `mutant_unmarked_foreign_push_breaks_inv` (a queued item absent from `marked`),
  `mutant_foreign_push_missing_ready_breaks_inv` (a non-empty `foreign` with `ready` false),
  `mutant_foreign_push_ignoring_close_breaks_spec` (accepting a foreign push after `closeAdmission`),
  `mutant_take_skipping_backlog_breaks_order` (taking foreign inbound before backlog),
  `mutant_failed_take_clearing_prefer_breaks_spec` (clearing `prefer` on a failed take),
  `mutant_destroy_leaving_queues_breaks_inv` (setting the tombstone without clearing queues), and
  `mutant_destroy_releasing_held_breaks_inv` (releasing a held item into `released` while leaving it in
  `held`, breaking the duplicate-free partition).

The contract page records the full forty-name theorem manifest, the axiom and `sorry` audit, and the
forbidden-axiom control.

## Empirical harness scope

[`tests/pinned-cell-core-refinement-contract.sh`](../../tests/pinned-cell-core-refinement-contract.sh) drives
one scenario per invocation through the pinned development shell. It compiles a temporary
`-DPINNED_CELL_TEST` object of [`c/pinned_cell.c`](../../c/pinned_cell.c), compiles
[`tests/pinned-cell-core-refinement-driver.c`](../../tests/pinned-cell-core-refinement-driver.c), builds a
temporary Lean harness importing `LeanIn.Model.PinnedCellCore`, compiles the model's generated C, and links
one temporary executable. The driver uses the real exported `np_pinned_cell_*` operations, the read-only test
probes, and a driver-owned counted external payload class whose finalizer increments an atomic count. Each
scripted operation produces one canonical `trace|...` record with the step, operation, outcome, value, the
nine cell fields, sorted held and marked payload tags, and the cumulative finalized count. The comparator
checks each field in order and reports the first mismatching step and field.

The harness includes scripted traces (PCC1), ownership and lifecycle controls including retained-alias refusal
and exactly-once release (PCC2), bounded deterministic exhaustive and seeded schedules (PCC3), comparator
mutations plus trace-parser and driver-parser negative controls (PCC4), a documentation and assumptions
detector (PCC5), a production/test/bench archive boundary check (PCC6), and the model source, theorem
manifest and axiom audit with a forbidden-axiom control (PCC7). The exhaustive schedules cover a seven-operation
alphabet through length three; the seeded schedules use a fixed 64-bit wrapping linear congruential generator
with no clock, entropy or subprocess fan-out. Bounds are 256 steps per script, 8 tokens per line, 63-byte
tokens, 256-byte lines, 20-digit unsigned 64-bit ids and preference values, at most 256 live items, a
16,384-byte canonical record and a 4 MiB total trace. Overflow or truncation is a setup failure, never a
partial record or a pass.

The comparator excludes pointer addresses, error text, mutex acquisition counts, shell-finalizer counts, GC
timing, thread identity and ghost ledger order beyond the held/marked/finalized projections. A mismatch
falsifies that trace word only; bounded green traces do not establish universal conformance.

## Probe, production and bench boundary

The default production build exports the twelve `np_pinned_cell_*` operations and reads: `new`,
`push_owner`, `try_push_foreign`, `push_after_close`, `take`, `depth`, `taken`, `ready`, `prefer`,
`set_prefer`, `close` and `destroy`. It defines no test probe, no benchmark probe and no bench-cell symbol.

`c/pinned_cell.c` ends with an append-only `#ifdef PINNED_CELL_TEST` block holding exactly eight read-only
probes: `np_pinned_test_closed`, `np_pinned_test_destroyed`, `np_pinned_test_owner_len`,
`np_pinned_test_foreign_len`, `np_pinned_test_backlog_len`, `np_pinned_test_owner_at`,
`np_pinned_test_foreign_at` and `np_pinned_test_backlog_at`. Each takes a borrowed cell, allocates nothing,
mutates nothing, takes no submission lock and executes on the single-threaded test driver's thread. The
`_at` probes return a borrowed payload pointer at a logical head-to-tail index or `NULL` when out of range;
the caller must not retain, mark or release it. None of these symbols exists in the production archive or the
bench build.

The benchmark build (`-DPINNED_CELL_BENCH_ONLY`) compiles a separate copy of the cell under
`np_pinned_bench_cell_*`, adds thirteen bench-cell entries including `is_destroyed`, and defines the
eighteen `np_pinned_probe_*` benchmark helpers. It defines no `np_pinned_test_*` symbol. Production and
bench semantics are unchanged by the test-only block.

## Assumptions and premises

- **Platform and ABI.** The empirical comparison is made on `Linux x86_64` under the pinned `Lean C ABI`,
  with the pinned Lean toolchain and libuv. No other platform, compiler or ABI is claimed.
- **Single-threaded serialized driver.** One script order is the sole transition order. There are no
  concurrent operations, interleavings, races or concurrent schedules. The `uv_mutex_t` submission mutex of
  the native cell supplies the mutual-exclusion premise that matches the model's atomic sequential
  transition; no ordering claim beyond serial execution is made.
- **Payload and ownership premises.** Trace scripts use fresh unique unsigned 64-bit tags and no retained
  aliases. Payloads are driver-owned counted external objects with a non-null empty `foreach`, so marking
  does not walk queued payloads. `dropHeld` is the caller's release of a payload returned by `take`.
  `finalize` is the driver's `lean_dec` of the last cell reference, invoking the synchronous shell finalizer
  under the pinned toolchain. Production has no shell-finalizer counter. The explicit `lean_inc` aliases in
  PCC2 are ownership controls outside the differential trace oracle.
- **Fresh push ids.** The model's accepted and refused push transitions assume an item id not already in
  `seen`; the harness script parser rejects duplicate pushed ids and `dropHeld` of an unheld id as setup
  failures.

## Limits and non-claims

- The harness is an empirical C-to-concrete-model trace comparison, **not a C-source proof**, **not a
  weak-memory proof** and **not a refinement** of `c/pinned_cell.c`. The model does not claim that
  `c/pinned_cell.c` implements its transitions; nothing here proves a correspondence between the C source and
  the Lean model beyond observed trace agreement on the bounded scripts.
- No claim is made about `linearizability`, `progress`, fairness, concurrent safety, mutex memory ordering,
  atomic visibility or weak-memory reorderings.
- The model does not cover allocation failure, counter wrap, pointer identity, GC timing, finalizer ordering
  outside the synchronous shell finalizer premise, or external wakeup/admission arbitration outside the
  modeled operations.
- A green scripted, exhaustive-bounded or seeded trace set is evidence about those trace words only. A
  mismatch identifies a discrepancy on that trace and does not by itself characterize the production defect.
- The documentation detector checks the presence of required claims and the absence of a withdrawn claim on
  the contract and design pages and on isolated near-miss copies; it does not prove prose accuracy.
- None of the eight obligations is discharged by this model or harness:
  all eight obligations remain undischarged, and P8 remains open in [proof-strategy](../proof-strategy.md).

## Shared index updates not made

This page and the pinned-cell test contract are standalone. The shared index and related pages —
`README.md`, `AGENTS.md`, `ROADMAP.md`, `docs/design/13-runtime-contract.md`, `docs/proof-strategy.md`,
`docs/decisions.md`, `docs/interface.md` and `docs/design/04-pinning.md` — are not edited here; the links
from those pages to this design page and to the test contract remain to be added separately.

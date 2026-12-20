# 19 — The Lean runtime ABI, GC/refcount, mark-MT and external-class boundary

This chapter is the standalone design page for the bounded concrete/contract model of the Lean
runtime ABI boundary. It is paired with the pure Lean model in
[`LeanIn/Model/RuntimeBoundary.lean`](../../LeanIn/Model/RuntimeBoundary.lean)
(`LeanIn.Model.RuntimeBoundary`) and with the focused contract in
[`tests/runtime-boundary-contract.md`](../../tests/runtime-boundary-contract.md) and its executable
fixture [`tests/runtime-boundary-contract.sh`](../../tests/runtime-boundary-contract.sh).

The model is a bounded model of concrete states and guarded transitions, with kernel-checked
invariants, reachable positive witnesses, refusal/negative theorems and breaking mutant states. It
is **not** a proof of any C source file, a native implementation, the Lean runtime implementation
or ABI, compiler lowering, or external-call/FFI semantics, and it is **not** a weak-memory,
linearizability, progress/fairness or concurrent-interleaving proof. It discharges no refinement
obligation. The adjacent lower-layer contract is
[`docs/design/13-runtime-contract.md`](13-runtime-contract.md); the trusted-base audit is
[`docs/design/09-proofs.md`](09-proofs.md), the proof strategy is
[`docs/proof-strategy.md`](../proof-strategy.md), and decision history is in
[`docs/decisions.md`](../decisions.md).

## 1. Scope and boundary

The model covers the seams at the Lean runtime ABI boundary:

- borrowed/owned reference handoff and reference counting on a shell;
- multi-threaded marking before publication, initialization and publication prerequisites;
- destroy and finalizer quiescence, exactly-once residual release and tombstoning;
- external-class registration as an atomic once-registering transition, idempotent same-kind
  registration and refusal of conflicting registration;
- `foreach` child-root reporting, distinguishing the empty traversal from explicit child roots
  and refusing duplicate explicit roots;
- GC root discipline for payload publication, release, destroy-time draining and credit
  conservation;
- a closed named assumption register with explicit missing-dependency limits, and a closed limit
  register of five unverified limits.

This page adds no public API route, executable, Lake target, CLI mode, service, network behavior
or performance claim. The module imports only `Std` and does not import or modify the shared model
[`leanin-core/LeanInCore/Model/RuntimeContract.lean`](../../leanin-core/LeanInCore/Model/RuntimeContract.lean). Its model states are
abstract Lean data; they are not wire formats or runtime structs. Under the package split (D40), the native seam and abstract contract live in `«leanin-core»`, the concrete models and C trace harnesses live in `«leanin-core-proofs»`, and an ordinary LeanIn build does not resolve or build the proof package or Sealean; the boundary does not isolate Lean ABI, GC, reference counting or `lean_mark_mt`.

## 2. Model states, transitions and table mapping

The module uses `module`, `public import Std`, `public section` and the namespace
`LeanIn.Model.RuntimeBoundary`.

### Shell: borrowed/owned handoff, refcount, mark-MT and destroy

`ShellState` records owned references (`refs`), the multi-threaded mark (`marked`), payload
initialization (`initialized`), publication (`published`), the destroy tombstone (`destroyed`), the
finalizer marker (`finalized`), residual payload presence (`residual`) and residual releases
(`drops`). `shellInitial` starts with one owned reference, unmarked, uninitialized, unpublished,
live, with one residual payload and zero drops.

`ShellStep` is an inductive family over `ShellOp` (`mark`, `initPayload`, `publish`,
`borrowedAccept`, `borrowedRefuse`, `ownedAccept`, `ownedRefuse`, `retain`, `release`, `destroy`,
`finalize`):

| Operation | Guard | Effect |
| --- | --- | --- |
| `mark` | live shell, `0 < refs` | set `marked := true` |
| `initPayload` | live shell, `0 < refs` | set `initialized := true` |
| `publish` | live, unpublished, marked, initialized, `0 < refs` | set `published := true` |
| `borrowedAccept` | live, unpublished, marked, initialized, `0 < refs` | retain once (`refs + 1`), set `published := true` |
| `ownedAccept` | live, unpublished, marked, initialized, `0 < refs` | move the existing reference (`refs` unchanged), set `published := true` |
| `borrowedRefuse preMark` | `preMark = true → live` | keep `refs`, `drops` and `published`; set `marked := marked || preMark` |
| `ownedRefuse preMark` | `preMark = true → live` | keep `refs`, `drops` and `published`; set `marked := marked || preMark` |
| `retain` | live, not finalized, `0 < refs` | `refs + 1` |
| `release` | `0 < refs`, not finalized | `refs - 1` |
| `destroy` | always | `ShellState.destroy` (idempotent tombstone and residual drop) |
| `finalize` | `refs = 0` | `ShellState.finalize` (idempotent finalizer and residual drop) |

`ShellInv` states published-implies-marked-and-initialized, at most one drop, destroyed-implies-one
drop and no residual, live-implies-residual-and-zero-drops, and finalized-implies-zero-references
and destroyed. `ShellReachable` is reachability from `shellInitial` through `ShellStep`.

The breaking-control states are `shellMutUnmarkedPublish` (published without the mark),
`shellMutDoubleDrop` (two drops), and `shellMutEarlyFinalize` (finalized with a live reference).
The kernel rejects each as a `ShellInv` state.

### External class: once/thread-safe registration

`ClassState` records `registered`, `registrations` and `foreachKind`. `classInitial` is
unregistered with zero registrations and an empty traversal kind. `ClassStep` over `ClassOp`
(`register kind`, `traverse`) has three transitions:

| Operation | Guard | Effect |
| --- | --- | --- |
| `registerFirst kind` | unregistered, zero registrations | `registered := true`, `registrations := 1`, `foreachKind := kind` |
| `registerSame kind` | registered, same `foreachKind` | stutter (`s → s`) |
| `traverseRegistered` | registered | stutter (`s → s`) |

There is no transition for a conflicting registration kind. `ClassInv` states
`registered = true ↔ registrations = 1`, and `ClassReachable` is reachability from
`classInitial`. The breaking controls are `classMutDoubleRegister` and
`classMutUnregisteredCount`.

### `foreach`: empty versus explicit child-root reporting

`ForeachState` records the traversal kind, payloads stored behind the shell and the reported
child roots. `foreachInitial` has an empty kind and no stored payloads or reported roots. The
`ForeachKind.reportedRoots` function reports `[]` for `.empty` and the declared list for
`.explicitRoots roots`. `ForeachStep` over `ForeachOp` (`setKind kind`, `storePayload id`,
`traverse`) has:

| Operation | Guard | Effect |
| --- | --- | --- |
| `setKind kind` | `kind.reportedRoots.Nodup` | install `kind` and report `kind.reportedRoots` |
| `storePayload id` | `id ∉ storedPayloads` | append `id` to `storedPayloads` |
| `traverse` | always | report `kind.reportedRoots` |

`ForeachInv` states `reported = kind.reportedRoots` and `kind.reportedRoots.Nodup`.
`ForeachReachable` is reachability from `foreachInitial`. The breaking controls are
`foreachMutEmptyReportsPayload` (empty traversal reports a stored payload) and
`foreachMutDroppedExplicitRoot` (an explicit root is dropped).

### GC root discipline: publication, release, drain and conservation

`RootState` wraps a `ShellState` with `payloadCredits`, `payloadDrops` and `publishedTotal`.
`rootInitial` wraps `shellInitial` with zero counts. `RootStep` over `RootOp` (`shell op`,
`publishPayload`, `releasePayload`) has:

| Operation | Guard / effect |
| --- | --- |
| `shell op` | apply `ShellStep op` to the shell; if the resulting shell is destroyed, set `payloadCredits := 0` and add the old credits to `payloadDrops` |
| `publishPayload` | requires a live, marked, initialized shell with `0 < refs`; increments `payloadCredits` and `publishedTotal` |
| `releasePayload` | requires `0 < payloadCredits`; decrements `payloadCredits` and increments `payloadDrops` |

`RootInv` states the shell invariant, `shell.destroyed = true → payloadCredits = 0`, and
`payloadCredits + payloadDrops = publishedTotal`. `RootReachable` is reachability from
`rootInitial`. The breaking controls are `rootMutDoubleRelease` and
`rootMutCreditAfterDestroy`.

## 3. Named assumption register

The register is closed by the inductive type `BoundaryAssumptionId`, classified by
`BoundaryAssumptionClass` (`platformGuarantee` and `implementationDuty`) through
`boundaryAssumptionClass`, and listed in manifest order by `boundaryAssumptionRegister` (ten
entries: five platform guarantees and five implementation duties). The kernel checks
`boundaryAssumptionRegister_nodup`, `boundaryAssumptionRegister_complete` and
`boundaryAssumptionRegister_class_counts`. Each assumption's missing-dependency limits are given by
`boundaryAssumptionMissingDependencies`; `boundaryMissingDependencies_subset` proves every mapped
limit is in `boundaryLimitRegister`.

| Assumption id | Class | Missing-dependency limit ids |
| --- | --- | --- |
| `leanRuntimeObjectAbi` | `platformGuarantee` | `noNativeRuntimeProof` |
| `leanRuntimeGcQuiescence` | `platformGuarantee` | `noNativeRuntimeProof` |
| `leanRuntimeMarkMtApi` | `platformGuarantee` | `noNativeRuntimeProof` |
| `leanRuntimeExternalClassApi` | `platformGuarantee` | `noNativeRuntimeProof` |
| `compilerBoundaryLayout` | `platformGuarantee` | `noCompilerBoundaryProof` |
| `markBeforePublishDuty` | `implementationDuty` | `noWeakMemoryProof` |
| `externalClassRegistrationOnceDuty` | `implementationDuty` | none (`[]`) |
| `foreachExplicitRootsDuty` | `implementationDuty` | none (`[]`) |
| `destroyFinalizerResidualDuty` | `implementationDuty` | `noNativeRuntimeProof` |
| `gcRootDisciplineDuty` | `implementationDuty` | none (`[]`) |

The register records assumptions; it is enumeration of the closed model vocabulary and is not
semantic evidence that a native or Lean runtime implementation satisfies any entry. In particular,
once-registration is an atomic-step model under `leanRuntimeExternalClassApi` and
`externalClassRegistrationOnceDuty`, not a proof of a concurrent first-use race refutation.

## 4. Explicit unverified limits

The closed limit type `BoundaryLimitId` and manifest `boundaryLimitRegister` list five limits, with
completeness and uniqueness checked by `boundaryLimitRegister_nodup` and
`boundaryLimitRegister_complete`:

| Limit id | Explicit unverified limit |
| --- | --- |
| `noCSourceProof` | No C-source proof: the model does not prove `leanin-core/c/sync_core.c`, `c/lane_handoff_*.c`, `c/pinned_cell.c`, `c/netuv.c`, or any other C implementation. |
| `noNativeRuntimeProof` | No native implementation proof: the model does not prove a native runtime, shell, external-class, reference-count, GC or finalizer implementation. |
| `noCompilerBoundaryProof` | No Lean runtime/ABI/compiler/FFI semantics proof: the model does not prove Lean runtime ABI mapping, compiler lowering, wrapper refinement, or FFI semantics. |
| `noWeakMemoryProof` | No weak-memory, linearizability, progress/fairness or concurrent-interleaving proof; atomic once-registration and mark-before-publication are model transitions under named assumptions. |
| `noObligationDischarge` | No obligation discharge: no refinement or verification obligation is discharged by this model or its controls. |

The explicit unverified-limit statements of this page and the model are:

- no C-source proof;
- no native implementation proof;
- no Lean runtime/compiler/FFI semantics proof (the Lean runtime implementation, ABI mapping,
  compiler lowering and wrapper refinement are unproved);
- no weak-memory proof (no weak-memory, linearizability, progress/fairness or
  concurrent-interleaving proof);
- no obligation discharge.

The model explicitly does not claim a C-source proof, a native implementation proof, a Lean
runtime/ABI/compiler/FFI semantics proof, a weak-memory proof, or any obligation discharge. Its
reachability and root-discipline facts are invariants over explicit model credits and transitions;
they do not prove allocator/GC implementation, finalizer execution timing or a numerical
correspondence with native reference counts.

## 5. Declaration map

The public surface of `LeanIn/Model/RuntimeBoundary.lean` is:

- **Types and data:** `ChildRoot`, `RefKind`, `ForeachKind`, `ForeachKind.reportedRoots`,
  `ShellState`, `shellInitial`, `ShellState.destroy`, `ShellState.finalize`, `ShellOp`,
  `ShellStep`, `ShellInv`, `ShellReachable`, `ClassState`, `classInitial`, `ClassOp`,
  `ClassStep`, `ClassInv`, `ClassReachable`, `ForeachState`, `foreachInitial`, `ForeachOp`,
  `ForeachStep`, `ForeachInv`, `ForeachReachable`, `RootState`, `rootInitial`, `RootOp`,
  `RootStep`, `RootInv`, `RootReachable`, `BoundaryAssumptionId`, `BoundaryAssumptionClass`,
  `boundaryAssumptionClass`, `boundaryAssumptionRegister`, `BoundaryLimitId`,
  `boundaryLimitRegister`, `boundaryAssumptionMissingDependencies`.
- **Breaking-control states:** `shellMutUnmarkedPublish`, `shellMutDoubleDrop`,
  `shellMutEarlyFinalize`, `classMutDoubleRegister`, `classMutUnregisteredCount`,
  `foreachMutEmptyReportsPayload`, `foreachMutDroppedExplicitRoot`, `rootMutDoubleRelease`,
  `rootMutCreditAfterDestroy`.

### Shell contracts

`shell_initial_inv`, `shell_step_inv`, `shell_reachable_inv`,
`borrowed_accept_retains_once`, `owned_accept_moves_reference`,
`borrowed_refusal_keeps_reference`, `owned_refusal_returns_reference`,
`publish_requires_marked_and_initialized`, `unmarked_publish_refused`,
`publish_after_destroy_refused`, `mark_after_destroy_refused`, `retain_at_zero_refs_refused`,
`owned_accept_zero_refs_refused`, `finalize_requires_quiescence`, `destroy_idempotent`,
`finalize_idempotent`, `destroy_then_finalize_releases_once_witness`,
`finalize_only_releases_once_witness`, `shell_publication_witness`,
`shell_mutant_unmarked_publish_breaks`, `shell_mutant_double_drop_breaks`,
`shell_mutant_early_finalize_breaks`.

### External-class contracts

`class_initial_inv`, `class_step_inv`, `class_reachable_inv`, `class_register_once`,
`class_register_idempotent`, `class_conflicting_registration_refused`, `class_register_witness`,
`class_mutant_double_register_breaks`, `class_mutant_unregistered_count_breaks`.

### `foreach` contracts

`foreach_initial_inv`, `foreach_step_inv`, `foreach_reachable_inv`,
`foreach_empty_reports_none`, `foreach_empty_hides_stored_payload_witness`,
`foreach_explicit_root_witness`, `foreach_duplicate_root_refused`,
`foreach_mutant_empty_reports_payload_breaks`, `foreach_mutant_dropped_root_breaks`.

### GC root-discipline contracts

`root_initial_inv`, `root_step_inv`, `root_reachable_inv`,
`root_publish_requires_mark_and_authority`, `root_destroy_drains_residual_credits`,
`root_double_release_refused`, `root_publish_after_destroy_refused`,
`root_publish_then_destroy_witness`, `root_mutant_double_release_breaks`,
`root_mutant_credit_after_destroy_breaks`.

### Assumption/limit register contracts

`boundaryAssumptionRegister_nodup`, `boundaryAssumptionRegister_complete`,
`boundaryAssumptionRegister_class_counts`, `boundaryLimitRegister_nodup`,
`boundaryLimitRegister_complete`, `boundaryMissingDependencies_subset`.

The proof helper lemmas in the module are `shell_destroy_destroyed`,
`shell_step_destroy_eq`, `shell_destroy_inv` and `shell_finalize_inv`; they are private proof
strategy helpers, not part of the public statements. The module contains no unfinished proof
placeholder, no added logical postulate, no external-function attribute and no effectful code;
permitted classical principles are the only non-constructive dependence of the kernel-checked
statements, and the focused contract audits the transitive footprint of every theorem and helper.

## 6. Verification pointers and shared updates

Focused verification is the bounded serial build of `LeanIn.Model.RuntimeBoundary` under the pinned
toolchain, plus the focused contract scenarios in
[`tests/runtime-boundary-contract.md`](../../tests/runtime-boundary-contract.md) (build and
compiled checker, refusal and mutation controls, transitive axiom-dependence and source-restriction
scan, assumption/limit register and documentation-consistency detector, and the base-absence
observation). The shared design index, `README.md`, `AGENTS.md`, lower-layer contract pages,
proof-strategy and decisions registers, shared axiom-audit files and pinned hashes are owned outside
this page; any updates they need are reported and are not edited here.

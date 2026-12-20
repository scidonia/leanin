module

public import Std


public section
/-!
# The runtime boundary: bounded model, assumptions, and limits

A bounded concrete/contract model of the runtime boundary used by LeanIn's Lean shells and
external classes. The model covers:

- borrowed and owned reference handoff, reference counting, mark-before-publish, and destroy and
  finalizer quiescence with exactly-once residual release;
- external-class registration as an atomic once-registering transition, with idempotent same-kind
  registration and refusal of conflicting registration;
- `foreach` child-root reporting, distinguishing the empty traversal from explicit child roots
  and refusing duplicate roots;
- GC root discipline for payload publication, release and destroy-time draining, with credit
  conservation;
- a closed named assumption manifest (ten entries: five platform guarantees and five
  implementation duties) with explicit missing-dependency limits, and a closed limit manifest of
  five unverified limits.

## What is not claimed

This is a bounded pure model. It is not a proof of any C source file or native implementation,
nor a refinement claim for Lean wrappers or the Lean runtime. It does not prove the Lean runtime
ABI, compiler lowering, or any external-call semantics; it is not a weak-memory, linearizability,
fairness or progress proof, and once-registration is an atomic-step model under a named
assumption. It discharges no refinement obligation; the limit manifest records that explicitly.
The `foreach` and reachability facts are model invariants over explicit credits and transitions,
not an allocator, finalizer-timing or concrete counter proof.

The model explicitly does not claim a C-source proof, a native implementation proof, a Lean
runtime, ABI, compiler or external-call semantics proof, a weak-memory or concurrency proof, or
any obligation discharge. It contains no unfinished proof placeholder, no added logical postulate,
no external-function attribute and no effectful code; every theorem depends only on the
permitted classical principles.
-/

namespace LeanIn.Model.RuntimeBoundary

/-- Identity of one child root reported by a traversal. -/
structure ChildRoot where
  id : Nat
deriving DecidableEq, Repr

/-- Whether a reference handoff is borrowed or transfers one owned reference. -/
inductive RefKind where
  /-- A borrowed reference: the caller keeps its own reference across the call. -/
  | borrowed
  /-- An owned reference: the callee moves or consumes exactly one counted reference. -/
  | owned
deriving DecidableEq, Repr

/-- The child-root reporting shape of an external class traversal. -/
inductive ForeachKind where
  /-- Empty traversal: no child roots are reported. -/
  | empty
  /-- Explicit child roots reported in order. -/
  | explicitRoots (roots : List ChildRoot)
deriving DecidableEq, Repr

/-- The roots a traversal kind reports. -/
def ForeachKind.reportedRoots : ForeachKind → List ChildRoot
  | .empty => []
  | .explicitRoots roots => roots

/-- Abstract state of a shell across the runtime boundary: owned references, multi-threaded
mark, payload initialization, publication, destroy tombstone, finalizer marker, residual payload
and residual-drop count. -/
structure ShellState where
  /-- Owned references to the shell. -/
  refs : Nat := 1
  /-- Whether the shell has been marked multi-threaded. -/
  marked : Bool := false
  /-- Whether the payload has been initialized. -/
  initialized : Bool := false
  /-- Whether the shell has been published to another thread. -/
  published : Bool := false
  /-- Whether the destroy tombstone is set. -/
  destroyed : Bool := false
  /-- Whether the finalizer has run. -/
  finalized : Bool := false
  /-- Whether a residual payload remains to be released. -/
  residual : Bool := true
  /-- Residual payloads released so far. -/
  drops : Nat := 0
deriving DecidableEq, Repr

/-- The initial shell: one owned reference, unmarked, uninitialized, unpublished, live, with one
residual payload and no drops. -/
def shellInitial : ShellState := {}

/-- Idempotent destroy: the first call sets the tombstone and releases the residual payload once;
later calls change nothing. -/
def ShellState.destroy (s : ShellState) : ShellState :=
  if s.destroyed = true then s
  else
    { s with destroyed := true
             residual := false
             drops := s.drops + (if s.residual = true then 1 else 0) }

/-- Shell finalizer: at quiescence it sets the finalizer marker, sets the destroy tombstone and
releases a residual payload once if destroy did not already do so; repeated finalization changes
nothing. -/
def ShellState.finalize (s : ShellState) : ShellState :=
  if s.finalized = true then s
  else
    { s with finalized := true
             destroyed := true
             residual := false
             drops := s.drops + (if s.residual = true then 1 else 0) }

/-- Operations on a shell across the runtime boundary. -/
inductive ShellOp where
  | mark
  | initPayload
  | publish
  | borrowedAccept
  | borrowedRefuse (preMark : Bool)
  | ownedAccept
  | ownedRefuse (preMark : Bool)
  | retain
  | release
  | destroy
  | finalize
deriving DecidableEq, Repr

/-- Guarded shell transitions. Mark, initialization and publication require a live shell with
positive reference authority; publication additionally requires the multi-threaded mark and
initialization; borrowed acceptance retains once while owned acceptance moves the existing
reference; refusals keep the caller's reference and may record a pre-mark; retain requires a live
non-finalized shell with positive authority; release requires a positive count; destroy is
idempotent; finalize requires quiescence. -/
inductive ShellStep : ShellOp → ShellState → ShellState → Prop where
  | mark {s : ShellState} (live : s.destroyed = false) (authority : 0 < s.refs) :
      ShellStep .mark s { s with marked := true }
  | initPayload {s : ShellState} (live : s.destroyed = false) (authority : 0 < s.refs) :
      ShellStep .initPayload s { s with initialized := true }
  | publish {s : ShellState} (live : s.destroyed = false) (fresh : s.published = false)
      (marked : s.marked = true) (initialized : s.initialized = true)
      (authority : 0 < s.refs) :
      ShellStep .publish s { s with published := true }
  | borrowedAccept {s : ShellState} (live : s.destroyed = false)
      (fresh : s.published = false) (marked : s.marked = true)
      (initialized : s.initialized = true) (authority : 0 < s.refs) :
      ShellStep .borrowedAccept s { s with refs := s.refs + 1, published := true }
  | ownedAccept {s : ShellState} (live : s.destroyed = false)
      (fresh : s.published = false) (marked : s.marked = true)
      (initialized : s.initialized = true) (authority : 0 < s.refs) :
      ShellStep .ownedAccept s { s with published := true }
  | borrowedRefuse {s : ShellState} {preMark : Bool}
      (preLive : preMark = true → s.destroyed = false) :
      ShellStep (.borrowedRefuse preMark) s { s with marked := s.marked || preMark }
  | ownedRefuse {s : ShellState} {preMark : Bool}
      (preLive : preMark = true → s.destroyed = false) :
      ShellStep (.ownedRefuse preMark) s { s with marked := s.marked || preMark }
  | retain {s : ShellState} (live : s.destroyed = false)
      (notFinal : s.finalized = false) (authority : 0 < s.refs) :
      ShellStep .retain s { s with refs := s.refs + 1 }
  | release {s : ShellState} (positive : 0 < s.refs) (notFinal : s.finalized = false) :
      ShellStep .release s { s with refs := s.refs - 1 }
  | destroy (s : ShellState) : ShellStep .destroy s s.destroy
  | finalize {s : ShellState} (quiescent : s.refs = 0) :
      ShellStep .finalize s s.finalize

/-- The shell ownership, mark/publication, quiescence and residual-release invariant. -/
structure ShellInv (s : ShellState) : Prop where
  published_marked : s.published = true → s.marked = true ∧ s.initialized = true
  drops_le_one : s.drops ≤ 1
  destroyed_drops_one : s.destroyed = true → s.drops = 1
  destroyed_no_residual : s.destroyed = true → s.residual = false
  live_has_residual : s.destroyed = false → s.residual = true
  live_drops_zero : s.destroyed = false → s.drops = 0
  finalized_refs_zero : s.finalized = true → s.refs = 0
  finalized_destroyed : s.finalized = true → s.destroyed = true

/-- Reachability from the initial shell through guarded shell transitions. -/
inductive ShellReachable : ShellState → Prop where
  | initial : ShellReachable shellInitial
  | step {op : ShellOp} {s t : ShellState} :
      ShellReachable s → ShellStep op s t → ShellReachable t

private theorem shell_destroy_destroyed (s : ShellState) : s.destroy.destroyed = true := by
  unfold ShellState.destroy
  by_cases h : s.destroyed = true
  · simp [h]
  · simp [h]

private theorem shell_step_destroy_eq {a b : ShellState} (h : ShellStep .destroy a b) :
    b = a.destroy := by
  cases h with
  | destroy s => rfl

private theorem shell_destroy_inv {s : ShellState} (hinv : ShellInv s) : ShellInv s.destroy := by
  unfold ShellState.destroy
  by_cases hd : s.destroyed = true
  · rw [ite_eq_left hd]
    exact hinv
  · rw [ite_eq_right hd]
    have hd' : s.destroyed = false := by
      cases h : s.destroyed <;> simp_all
    have hres : s.residual = true := hinv.live_has_residual hd'
    have hzero : s.drops = 0 := hinv.live_drops_zero hd'
    have hfin : s.finalized = false := by
      cases hf : s.finalized with
      | false => rfl
      | true =>
          have hdt := hinv.finalized_destroyed hf
          rw [hd'] at hdt
          cases hdt
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro hp; exact hinv.published_marked hp
    · simp [hres, hzero]
    · intro _; simp [hres, hzero]
    · intro _; rfl
    · intro h; simp at h
    · intro h; simp at h
    · intro hf; simp [hfin] at hf
    · intro hf; simp [hfin] at hf

private theorem shell_finalize_inv {s : ShellState} (hinv : ShellInv s) (quiescent : s.refs = 0) :
    ShellInv s.finalize := by
  unfold ShellState.finalize
  by_cases hf : s.finalized = true
  · rw [ite_eq_left hf]
    exact hinv
  · rw [ite_eq_right hf]
    have hf' : s.finalized = false := by
      cases h : s.finalized <;> simp_all
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro hp; exact hinv.published_marked hp
    · by_cases hd : s.destroyed = true
      · have hdrop := hinv.destroyed_drops_one hd
        have hres := hinv.destroyed_no_residual hd
        simp [hdrop, hres]
      · have hd' : s.destroyed = false := by
          cases h : s.destroyed <;> simp_all
        have hdrop := hinv.live_drops_zero hd'
        have hres := hinv.live_has_residual hd'
        simp [hdrop, hres]
    · intro _
      by_cases hd : s.destroyed = true
      · have hdrop := hinv.destroyed_drops_one hd
        have hres := hinv.destroyed_no_residual hd
        simp [hdrop, hres]
      · have hd' : s.destroyed = false := by
          cases h : s.destroyed <;> simp_all
        have hdrop := hinv.live_drops_zero hd'
        have hres := hinv.live_has_residual hd'
        simp [hdrop, hres]
    · intro _; rfl
    · intro h; simp at h
    · intro h; simp at h
    · intro _; exact quiescent
    · intro _; rfl

/-- External-class registration state: whether it is registered, the registration count and the
registered traversal kind. -/
structure ClassState where
  registered : Bool := false
  registrations : Nat := 0
  foreachKind : ForeachKind := .empty
deriving DecidableEq, Repr

/-- The initial external-class state: unregistered, zero registrations, empty traversal. -/
def classInitial : ClassState := {}

/-- Operations on an external class. -/
inductive ClassOp where
  | register (kind : ForeachKind)
  | traverse
deriving DecidableEq, Repr

/-- Guarded external-class transitions: first registration records the traversal kind once,
same-kind re-registration and registered traversal are stutters, and no conflicting
registration transition exists. -/
inductive ClassStep : ClassOp → ClassState → ClassState → Prop where
  | registerFirst {s : ClassState} {kind : ForeachKind}
      (fresh : s.registered = false) (zero : s.registrations = 0) :
      ClassStep (.register kind) s
        { registered := true, registrations := 1, foreachKind := kind }
  | registerSame {s : ClassState} {kind : ForeachKind}
      (done : s.registered = true) (same : s.foreachKind = kind) :
      ClassStep (.register kind) s s
  | traverseRegistered {s : ClassState} (done : s.registered = true) :
      ClassStep .traverse s s

/-- The once-registration invariant. -/
structure ClassInv (s : ClassState) : Prop where
  registered_iff : s.registered = true ↔ s.registrations = 1

/-- Reachability from the initial external-class state. -/
inductive ClassReachable : ClassState → Prop where
  | initial : ClassReachable classInitial
  | step {op : ClassOp} {s t : ClassState} :
      ClassReachable s → ClassStep op s t → ClassReachable t

/-- `foreach` reporting state: the traversal kind, payloads stored behind the shell and the
reported child roots. -/
structure ForeachState where
  kind : ForeachKind := .empty
  storedPayloads : List ChildRoot := []
  reported : List ChildRoot := []
deriving DecidableEq, Repr

/-- The initial `foreach` state. -/
def foreachInitial : ForeachState := {}

/-- Operations on a `foreach` traversal. -/
inductive ForeachOp where
  | setKind (kind : ForeachKind)
  | storePayload (id : ChildRoot)
  | traverse
deriving DecidableEq, Repr

/-- Guarded `foreach` transitions: a traversal kind is installed only with unique reported
roots; payload storage requires a fresh identity; traversal reports exactly its kind's roots. -/
inductive ForeachStep : ForeachOp → ForeachState → ForeachState → Prop where
  | setKind {s : ForeachState} {kind : ForeachKind}
      (rootsUnique : kind.reportedRoots.Nodup) :
      ForeachStep (.setKind kind) s { s with kind := kind, reported := kind.reportedRoots }
  | storePayload {s : ForeachState} {id : ChildRoot}
      (fresh : id ∉ s.storedPayloads) :
      ForeachStep (.storePayload id) s
        { s with storedPayloads := s.storedPayloads ++ [id] }
  | traverse {s : ForeachState} :
      ForeachStep .traverse s { s with reported := s.kind.reportedRoots }

/-- The `foreach` invariant: reported roots equal the traversal kind's roots and are unique. -/
structure ForeachInv (s : ForeachState) : Prop where
  reported_eq : s.reported = s.kind.reportedRoots
  roots_nodup : s.kind.reportedRoots.Nodup

/-- Reachability from the initial `foreach` state. -/
inductive ForeachReachable : ForeachState → Prop where
  | initial : ForeachReachable foreachInitial
  | step {op : ForeachOp} {s t : ForeachState} :
      ForeachReachable s → ForeachStep op s t → ForeachReachable t

/-- Root-discipline state: a shell, live payload credits, released payload drops and total
published payloads. -/
structure RootState where
  shell : ShellState := shellInitial
  payloadCredits : Nat := 0
  payloadDrops : Nat := 0
  publishedTotal : Nat := 0
deriving DecidableEq, Repr

/-- The initial root state. -/
def rootInitial : RootState := {}

/-- Operations on the GC root-discipline state. -/
inductive RootOp where
  | shell (op : ShellOp)
  | publishPayload
  | releasePayload
deriving DecidableEq, Repr

/-- Guarded root-discipline transitions. A shell step updates the shell and, when the shell
becomes destroyed, drains all residual payload credits into drops; payload publication requires a
live marked initialized shell with positive authority and adds one credit and one total; release
requires a positive credit and moves it to drops. -/
inductive RootStep : RootOp → RootState → RootState → Prop where
  | shellStep {s t : RootState} {op : ShellOp}
      (h : ShellStep op s.shell t.shell) :
      RootStep (.shell op) s
        { s with shell := t.shell,
                 payloadCredits := if t.shell.destroyed = true then 0 else s.payloadCredits,
                 payloadDrops :=
                   if t.shell.destroyed = true then
                     s.payloadDrops + s.payloadCredits
                   else s.payloadDrops }
  | publishPayload {s : RootState}
      (live : s.shell.destroyed = false) (marked : s.shell.marked = true)
      (initialized : s.shell.initialized = true) (authority : 0 < s.shell.refs) :
      RootStep .publishPayload s
        { s with payloadCredits := s.payloadCredits + 1,
                 publishedTotal := s.publishedTotal + 1 }
  | releasePayload {s : RootState} (positive : 0 < s.payloadCredits) :
      RootStep .releasePayload s
        { s with payloadCredits := s.payloadCredits - 1,
                 payloadDrops := s.payloadDrops + 1 }

/-- The root-discipline invariant: shell invariant, credits only on a live shell, and credit
conservation. -/
structure RootInv (s : RootState) : Prop where
  shell_inv : ShellInv s.shell
  credits_live_only : s.shell.destroyed = true → s.payloadCredits = 0
  credit_conservation : s.payloadCredits + s.payloadDrops = s.publishedTotal

/-- Reachability from the initial root state. -/
inductive RootReachable : RootState → Prop where
  | initial : RootReachable rootInitial
  | step {op : RootOp} {s t : RootState} :
      RootReachable s → RootStep op s t → RootReachable t

/-- Named assumptions of the bounded runtime-boundary model. -/
inductive BoundaryAssumptionId where
  | leanRuntimeObjectAbi
  | leanRuntimeGcQuiescence
  | leanRuntimeMarkMtApi
  | leanRuntimeExternalClassApi
  | compilerBoundaryLayout
  | markBeforePublishDuty
  | externalClassRegistrationOnceDuty
  | foreachExplicitRootsDuty
  | destroyFinalizerResidualDuty
  | gcRootDisciplineDuty
deriving DecidableEq, Repr

/-- The class of a named assumption: a platform guarantee or an implementation duty. -/
inductive BoundaryAssumptionClass where
  | platformGuarantee
  | implementationDuty
deriving DecidableEq, Repr

/-- The class of each named assumption. -/
def boundaryAssumptionClass : BoundaryAssumptionId → BoundaryAssumptionClass
  | .leanRuntimeObjectAbi => .platformGuarantee
  | .leanRuntimeGcQuiescence => .platformGuarantee
  | .leanRuntimeMarkMtApi => .platformGuarantee
  | .leanRuntimeExternalClassApi => .platformGuarantee
  | .compilerBoundaryLayout => .platformGuarantee
  | .markBeforePublishDuty => .implementationDuty
  | .externalClassRegistrationOnceDuty => .implementationDuty
  | .foreachExplicitRootsDuty => .implementationDuty
  | .destroyFinalizerResidualDuty => .implementationDuty
  | .gcRootDisciplineDuty => .implementationDuty

/-- The complete closed manifest of named assumptions. -/
def boundaryAssumptionRegister : List BoundaryAssumptionId :=
  [.leanRuntimeObjectAbi, .leanRuntimeGcQuiescence, .leanRuntimeMarkMtApi,
   .leanRuntimeExternalClassApi, .compilerBoundaryLayout,
   .markBeforePublishDuty, .externalClassRegistrationOnceDuty,
   .foreachExplicitRootsDuty, .destroyFinalizerResidualDuty,
   .gcRootDisciplineDuty]

/-- The explicit unverified limits of the model. -/
inductive BoundaryLimitId where
  | noCSourceProof
  | noNativeRuntimeProof
  | noCompilerBoundaryProof
  | noWeakMemoryProof
  | noObligationDischarge
deriving DecidableEq, Repr

/-- The complete closed manifest of explicit unverified limits. -/
def boundaryLimitRegister : List BoundaryLimitId :=
  [.noCSourceProof, .noNativeRuntimeProof, .noCompilerBoundaryProof,
   .noWeakMemoryProof, .noObligationDischarge]

/-- For each named assumption, the explicit limits recording what remains unverified. -/
def boundaryAssumptionMissingDependencies :
    BoundaryAssumptionId → List BoundaryLimitId
  | .leanRuntimeObjectAbi => [.noNativeRuntimeProof]
  | .leanRuntimeGcQuiescence => [.noNativeRuntimeProof]
  | .leanRuntimeMarkMtApi => [.noNativeRuntimeProof]
  | .leanRuntimeExternalClassApi => [.noNativeRuntimeProof]
  | .compilerBoundaryLayout => [.noCompilerBoundaryProof]
  | .markBeforePublishDuty => [.noWeakMemoryProof]
  | .externalClassRegistrationOnceDuty => []
  | .foreachExplicitRootsDuty => []
  | .destroyFinalizerResidualDuty => [.noNativeRuntimeProof]
  | .gcRootDisciplineDuty => []

/-- Concrete state breaking the published-implies-marked/initialized invariant. -/
def shellMutUnmarkedPublish : ShellState :=
  { shellInitial with published := true, initialized := true, marked := false }

/-- Concrete state breaking the at-most-one residual drop invariant. -/
def shellMutDoubleDrop : ShellState :=
  { shellInitial with destroyed := true, residual := false, drops := 2 }

/-- Concrete state breaking the finalized-requires-quiescence invariant. -/
def shellMutEarlyFinalize : ShellState :=
  { shellInitial with finalized := true, destroyed := true, residual := false, drops := 1, refs := 1 }

/-- Concrete state breaking the once-registration invariant with two registrations. -/
def classMutDoubleRegister : ClassState :=
  { registered := true, registrations := 2, foreachKind := .empty }

/-- Concrete state breaking the once-registration invariant with a count while unregistered. -/
def classMutUnregisteredCount : ClassState :=
  { registered := false, registrations := 1, foreachKind := .empty }

/-- Concrete state breaking the empty-`foreach` reporting invariant. -/
def foreachMutEmptyReportsPayload : ForeachState :=
  { kind := .empty, storedPayloads := [ChildRoot.mk 7], reported := [ChildRoot.mk 7] }

/-- Concrete state breaking the explicit-root reporting invariant. -/
def foreachMutDroppedExplicitRoot : ForeachState :=
  { kind := .explicitRoots [ChildRoot.mk 3, ChildRoot.mk 4], reported := [ChildRoot.mk 3] }

/-- Concrete state breaking payload credit conservation. -/
def rootMutDoubleRelease : RootState :=
  { rootInitial with payloadCredits := 2, payloadDrops := 0, publishedTotal := 1 }

/-- Concrete state breaking live-only payload credits. -/
def rootMutCreditAfterDestroy : RootState :=
  { rootInitial with shell := shellInitial.destroy, payloadCredits := 1, payloadDrops := 0, publishedTotal := 1 }

/-! ## Shell ABI, reference counting, mark-MT and destroy contracts -/

theorem shell_initial_inv : ShellInv shellInitial := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem shell_step_inv {op : ShellOp} {s t : ShellState}
    (hinv : ShellInv s) (h : ShellStep op s t) : ShellInv t := by
  cases h with
  | mark live authority =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro hp; exact ⟨rfl, (hinv.published_marked hp).2⟩
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; exact hinv.finalized_refs_zero hf
      · intro hf; exact hinv.finalized_destroyed hf
  | initPayload live authority =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro hp; exact ⟨(hinv.published_marked hp).1, rfl⟩
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; exact hinv.finalized_refs_zero hf
      · intro hf; exact hinv.finalized_destroyed hf
  | publish live fresh marked initialized authority =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro _; exact ⟨marked, initialized⟩
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; exact hinv.finalized_refs_zero hf
      · intro hf; exact hinv.finalized_destroyed hf
  | borrowedAccept live fresh marked initialized authority =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro _; exact ⟨marked, initialized⟩
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf
        have hzero := hinv.finalized_refs_zero hf
        omega
      · intro hf
        have hdest := hinv.finalized_destroyed hf
        rw [live] at hdest
        cases hdest
  | ownedAccept live fresh marked initialized authority =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro _; exact ⟨marked, initialized⟩
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; exact hinv.finalized_refs_zero hf
      · intro hf; exact hinv.finalized_destroyed hf
  | borrowedRefuse preLive =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro hp
        have hpub := hinv.published_marked hp
        exact ⟨by simp [hpub.1], hpub.2⟩
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; exact hinv.finalized_refs_zero hf
      · intro hf; exact hinv.finalized_destroyed hf
  | ownedRefuse preLive =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro hp
        have hpub := hinv.published_marked hp
        exact ⟨by simp [hpub.1], hpub.2⟩
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; exact hinv.finalized_refs_zero hf
      · intro hf; exact hinv.finalized_destroyed hf
  | retain live notFinal authority =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro hp; exact hinv.published_marked hp
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; simp [notFinal] at hf
      · intro hf; simp [notFinal] at hf
  | release positive notFinal =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · intro hp; exact hinv.published_marked hp
      · exact hinv.drops_le_one
      · intro hd; exact hinv.destroyed_drops_one hd
      · intro hd; exact hinv.destroyed_no_residual hd
      · intro hd; exact hinv.live_has_residual hd
      · intro hd; exact hinv.live_drops_zero hd
      · intro hf; simp [notFinal] at hf
      · intro hf; simp [notFinal] at hf
  | destroy =>
      exact shell_destroy_inv hinv
  | finalize quiescent =>
      exact shell_finalize_inv hinv quiescent

theorem shell_reachable_inv {s : ShellState} (h : ShellReachable s) : ShellInv s := by
  induction h with
  | initial => exact shell_initial_inv
  | step hreach hstep ih => exact shell_step_inv ih hstep

theorem borrowed_accept_retains_once {s t : ShellState}
    (h : ShellStep .borrowedAccept s t) :
    t.refs = s.refs + 1 ∧ t.marked = true ∧ t.initialized = true ∧
      t.published = true ∧ t.drops = s.drops := by
  cases h with
  | borrowedAccept live fresh marked initialized authority =>
      exact ⟨rfl, marked, initialized, rfl, rfl⟩

theorem owned_accept_moves_reference {s t : ShellState}
    (h : ShellStep .ownedAccept s t) :
    0 < s.refs ∧ t.refs = s.refs ∧ t.marked = true ∧ t.initialized = true ∧
      t.published = true ∧ t.drops = s.drops := by
  cases h with
  | ownedAccept live fresh marked initialized authority =>
      exact ⟨authority, rfl, marked, initialized, rfl, rfl⟩

theorem borrowed_refusal_keeps_reference {s t : ShellState} {preMark : Bool}
    (h : ShellStep (.borrowedRefuse preMark) s t) :
    t.refs = s.refs ∧ t.drops = s.drops ∧ t.published = s.published ∧
      t.marked = (s.marked || preMark) := by
  cases h
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem owned_refusal_returns_reference {s t : ShellState} {preMark : Bool}
    (h : ShellStep (.ownedRefuse preMark) s t) :
    t.refs = s.refs ∧ t.drops = s.drops ∧ t.published = s.published ∧
      t.marked = (s.marked || preMark) := by
  cases h
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem publish_requires_marked_and_initialized {s t : ShellState}
    (h : ShellStep .publish s t) : s.marked = true ∧ s.initialized = true := by
  cases h with
  | publish live fresh marked initialized authority => exact ⟨marked, initialized⟩

theorem unmarked_publish_refused {s t : ShellState} (unmarked : s.marked = false) :
    ¬ ShellStep .publish s t := by
  intro h
  cases h with
  | publish live fresh marked initialized authority =>
      rw [unmarked] at marked
      cases marked

theorem publish_after_destroy_refused {s t : ShellState} (destroyed : s.destroyed = true) :
    ¬ ShellStep .publish s t := by
  intro h
  cases h with
  | publish live fresh marked initialized authority =>
      rw [destroyed] at live
      cases live

theorem mark_after_destroy_refused {s t : ShellState} (destroyed : s.destroyed = true) :
    ¬ ShellStep .mark s t := by
  intro h
  cases h with
  | mark live authority =>
      rw [destroyed] at live
      cases live

theorem retain_at_zero_refs_refused {s t : ShellState} (zero : s.refs = 0) :
    ¬ ShellStep .retain s t := by
  intro h
  cases h with
  | retain live notFinal authority =>
      rw [zero] at authority
      omega

theorem owned_accept_zero_refs_refused {s t : ShellState} (zero : s.refs = 0) :
    ¬ ShellStep .ownedAccept s t := by
  intro h
  cases h with
  | ownedAccept live fresh marked initialized authority =>
      rw [zero] at authority
      omega

theorem finalize_requires_quiescence {s t : ShellState} (h : ShellStep .finalize s t) :
    s.refs = 0 := by
  cases h with
  | finalize quiescent => exact quiescent

theorem destroy_idempotent (s : ShellState) : (s.destroy).destroy = s.destroy := by
  by_cases h : s.destroyed = true
  · have hdestroy : s.destroy = s := by
      rw [ShellState.destroy, ite_eq_left h]
    rw [hdestroy, ShellState.destroy, ite_eq_left h]
  · have hdestroy : s.destroy =
        { s with destroyed := true
                 residual := false
                 drops := s.drops + (if s.residual = true then 1 else 0) } := by
      rw [ShellState.destroy, ite_eq_right h]
    rw [hdestroy, ShellState.destroy]
    simp

theorem finalize_idempotent (s : ShellState) : (s.finalize).finalize = s.finalize := by
  by_cases h : s.finalized = true
  · have hfinalize : s.finalize = s := by
      rw [ShellState.finalize, ite_eq_left h]
    rw [hfinalize, ShellState.finalize, ite_eq_left h]
  · have hfinalize : s.finalize =
        { s with finalized := true
                 destroyed := true
                 residual := false
                 drops := s.drops + (if s.residual = true then 1 else 0) } := by
      rw [ShellState.finalize, ite_eq_right h]
    rw [hfinalize, ShellState.finalize]
    simp

theorem destroy_then_finalize_releases_once_witness :
    ∃ s : ShellState, ShellReachable s ∧ s.destroyed = true ∧ s.finalized = true ∧
      s.residual = false ∧ s.drops = 1 ∧ (s.finalize).drops = 1 := by
  let s0 : ShellState := shellInitial
  let s1 : ShellState := { s0 with refs := s0.refs - 1 }
  let s2 : ShellState := s1.destroy
  let s3 : ShellState := s2.finalize
  have h1 : ShellReachable s1 :=
    ShellReachable.step (op := .release) (s := s0) (t := s1) ShellReachable.initial
      (ShellStep.release (s := s0) (by decide) (by decide))
  have h2 : ShellReachable s2 :=
    ShellReachable.step (op := .destroy) (s := s1) (t := s2) h1
      (ShellStep.destroy s1)
  have h3 : ShellReachable s3 :=
    ShellReachable.step (op := .finalize) (s := s2) (t := s3) h2
      (ShellStep.finalize (s := s2) (by decide))
  refine ⟨s3, h3, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem finalize_only_releases_once_witness :
    ∃ s : ShellState, ShellReachable s ∧ s.finalized = true ∧ s.destroyed = true ∧
      s.residual = false ∧ s.drops = 1 := by
  let s0 : ShellState := shellInitial
  let s1 : ShellState := { s0 with refs := s0.refs - 1 }
  let s2 : ShellState := s1.finalize
  have h1 : ShellReachable s1 :=
    ShellReachable.step (op := .release) (s := s0) (t := s1) ShellReachable.initial
      (ShellStep.release (s := s0) (by decide) (by decide))
  have h2 : ShellReachable s2 :=
    ShellReachable.step (op := .finalize) (s := s1) (t := s2) h1
      (ShellStep.finalize (s := s1) (by decide))
  refine ⟨s2, h2, ?_, ?_, ?_, ?_⟩ <;> decide

theorem shell_publication_witness :
    ∃ s : ShellState, ShellReachable s ∧ s.published = true ∧ s.marked = true ∧
      s.initialized = true ∧ s.refs = 1 ∧ s.destroyed = false := by
  let s0 : ShellState := shellInitial
  let s1 : ShellState := { s0 with marked := true }
  let s2 : ShellState := { s1 with initialized := true }
  let s3 : ShellState := { s2 with published := true }
  have h1 : ShellReachable s1 :=
    ShellReachable.step (op := .mark) (s := s0) (t := s1) ShellReachable.initial
      (ShellStep.mark (s := s0) (by decide) (by decide))
  have h2 : ShellReachable s2 :=
    ShellReachable.step (op := .initPayload) (s := s1) (t := s2) h1
      (ShellStep.initPayload (s := s1) (by decide) (by decide))
  have h3 : ShellReachable s3 :=
    ShellReachable.step (op := .publish) (s := s2) (t := s3) h2
      (ShellStep.publish (s := s2) (by decide) (by decide) (by decide) (by decide) (by decide))
  refine ⟨s3, h3, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem shell_mutant_unmarked_publish_breaks : ¬ ShellInv shellMutUnmarkedPublish := by
  intro h
  have hpub := h.published_marked rfl
  have hmark : shellMutUnmarkedPublish.marked = false := rfl
  rw [hmark] at hpub
  cases hpub.1

theorem shell_mutant_double_drop_breaks : ¬ ShellInv shellMutDoubleDrop := by
  intro h
  have hle := h.drops_le_one
  simp [shellMutDoubleDrop] at hle

theorem shell_mutant_early_finalize_breaks : ¬ ShellInv shellMutEarlyFinalize := by
  intro h
  have hzero := h.finalized_refs_zero rfl
  simp [shellMutEarlyFinalize, shellInitial] at hzero

/-! ## External-class registration contracts -/

theorem class_initial_inv : ClassInv classInitial := ⟨by decide⟩

theorem class_step_inv {op : ClassOp} {s t : ClassState}
    (hinv : ClassInv s) (h : ClassStep op s t) : ClassInv t := by
  cases h with
  | registerFirst fresh zero => refine ⟨?_⟩; simp
  | registerSame done same => exact hinv
  | traverseRegistered done => exact hinv

theorem class_reachable_inv {s : ClassState} (h : ClassReachable s) : ClassInv s := by
  induction h with
  | initial => exact class_initial_inv
  | step hreach hstep ih => exact class_step_inv ih hstep

theorem class_register_once {kind : ForeachKind} {s : ClassState}
    (h : ClassStep (.register kind) classInitial s) :
    s.registered = true ∧ s.registrations = 1 := by
  cases h with
  | registerFirst fresh zero => exact ⟨rfl, rfl⟩
  | registerSame done same =>
      simp [classInitial] at done

theorem class_register_idempotent {s t : ClassState} {kind : ForeachKind}
    (h : ClassStep (.register kind) s t) (done : s.registered = true) : t = s := by
  cases h with
  | registerFirst fresh zero =>
      rw [done] at fresh
      cases fresh
  | registerSame done' same => rfl

theorem class_conflicting_registration_refused {s t : ClassState} {kind : ForeachKind}
    (done : s.registered = true) (differs : s.foreachKind ≠ kind) :
    ¬ ClassStep (.register kind) s t := by
  intro h
  cases h with
  | registerFirst fresh zero =>
      rw [done] at fresh
      cases fresh
  | registerSame done' same => exact differs same

theorem class_register_witness :
    ∃ s : ClassState, ClassReachable s ∧ s.registered = true ∧
      s.registrations = 1 ∧ s.foreachKind = .empty := by
  let s : ClassState := { registered := true, registrations := 1, foreachKind := .empty }
  have hstep : ClassStep (.register .empty) classInitial s :=
    ClassStep.registerFirst (s := classInitial) (kind := .empty) (by decide) (by decide)
  have hreach : ClassReachable s :=
    ClassReachable.step (op := .register .empty) (s := classInitial) (t := s)
      ClassReachable.initial hstep
  refine ⟨s, hreach, ?_, ?_, ?_⟩ <;> decide

theorem class_mutant_double_register_breaks : ¬ ClassInv classMutDoubleRegister := by
  intro h
  have hreg := h.registered_iff.mp rfl
  simp [classMutDoubleRegister] at hreg

theorem class_mutant_unregistered_count_breaks : ¬ ClassInv classMutUnregisteredCount := by
  intro h
  have hreg := h.registered_iff.mpr rfl
  simp [classMutUnregisteredCount] at hreg

/-! ## `foreach` root reporting contracts -/

theorem foreach_initial_inv : ForeachInv foreachInitial := by
  refine ⟨rfl, List.nodup_nil⟩

theorem foreach_step_inv {op : ForeachOp} {s t : ForeachState}
    (hinv : ForeachInv s) (h : ForeachStep op s t) : ForeachInv t := by
  cases h with
  | setKind rootsUnique => exact ⟨rfl, rootsUnique⟩
  | storePayload fresh => exact ⟨hinv.reported_eq, hinv.roots_nodup⟩
  | traverse => exact ⟨rfl, hinv.roots_nodup⟩

theorem foreach_reachable_inv {s : ForeachState} (h : ForeachReachable s) : ForeachInv s := by
  induction h with
  | initial => exact foreach_initial_inv
  | step hreach hstep ih => exact foreach_step_inv ih hstep

theorem foreach_empty_reports_none {s : ForeachState} (hinv : ForeachInv s)
    (empty : s.kind = .empty) : s.reported = [] := by
  rw [hinv.reported_eq, empty]
  rfl

theorem foreach_empty_hides_stored_payload_witness :
    ∃ s : ForeachState, ForeachReachable s ∧ s.kind = .empty ∧
      s.storedPayloads = [ChildRoot.mk 7] ∧ s.reported = [] := by
  let s0 : ForeachState := foreachInitial
  let s1 : ForeachState := { s0 with storedPayloads := s0.storedPayloads ++ [ChildRoot.mk 7] }
  let s2 : ForeachState := { s1 with reported := s1.kind.reportedRoots }
  have h1 : ForeachReachable s1 :=
    ForeachReachable.step (op := .storePayload (ChildRoot.mk 7)) (s := s0) (t := s1)
      ForeachReachable.initial
      (ForeachStep.storePayload (s := s0) (id := ChildRoot.mk 7) (by decide))
  have h2 : ForeachReachable s2 :=
    ForeachReachable.step (op := .traverse) (s := s1) (t := s2) h1
      (ForeachStep.traverse (s := s1))
  refine ⟨s2, h2, ?_, ?_, ?_⟩ <;> decide

theorem foreach_explicit_root_witness :
    ∃ s : ForeachState, ForeachReachable s ∧
      s.kind = .explicitRoots [ChildRoot.mk 3, ChildRoot.mk 4] ∧
      s.reported = [ChildRoot.mk 3, ChildRoot.mk 4] ∧ s.storedPayloads = [] := by
  let roots : List ChildRoot := [ChildRoot.mk 3, ChildRoot.mk 4]
  let s0 : ForeachState := foreachInitial
  let s1 : ForeachState :=
    { s0 with kind := ForeachKind.explicitRoots roots,
              reported := (ForeachKind.explicitRoots roots).reportedRoots }
  have h1 : ForeachReachable s1 :=
    ForeachReachable.step (op := .setKind (ForeachKind.explicitRoots roots)) (s := s0) (t := s1)
      ForeachReachable.initial
      (ForeachStep.setKind (s := s0) (kind := ForeachKind.explicitRoots roots) (by decide))
  refine ⟨s1, h1, ?_, ?_, ?_⟩ <;> decide

theorem foreach_duplicate_root_refused {s t : ForeachState} {roots : List ChildRoot}
    (dup : ¬ roots.Nodup) :
    ¬ ForeachStep (.setKind (.explicitRoots roots)) s t := by
  intro h
  cases h with
  | setKind rootsUnique => exact dup rootsUnique

theorem foreach_mutant_empty_reports_payload_breaks :
    ¬ ForeachInv foreachMutEmptyReportsPayload := by
  intro h
  simpa [foreachMutEmptyReportsPayload, ForeachKind.reportedRoots] using h.reported_eq

theorem foreach_mutant_dropped_root_breaks :
    ¬ ForeachInv foreachMutDroppedExplicitRoot := by
  intro h
  simpa [foreachMutDroppedExplicitRoot, ForeachKind.reportedRoots] using h.reported_eq

/-! ## GC root-discipline contracts -/

theorem root_initial_inv : RootInv rootInitial := by
  refine ⟨shell_initial_inv, ?_, ?_⟩
  · intro h
    simp [rootInitial, shellInitial] at h
  · decide

theorem root_step_inv {op : RootOp} {s t : RootState}
    (hinv : RootInv s) (h : RootStep op s t) : RootInv t := by
  cases h with
  | @shellStep sr tr op hstep =>
      refine ⟨shell_step_inv hinv.shell_inv hstep, ?_, ?_⟩
      · intro hd
        have hd' : tr.shell.destroyed = true := by simpa using hd
        simp [hd']
      · have hcons := hinv.credit_conservation
        by_cases ht : tr.shell.destroyed = true
        · simp [ht]
          omega
        · simp [ht]
          omega
  | @publishPayload sr live marked initialized authority =>
      refine ⟨hinv.shell_inv, ?_, ?_⟩
      · intro hd
        rw [live] at hd
        cases hd
      · have hcons := hinv.credit_conservation
        simp
        omega
  | @releasePayload sr positive =>
      refine ⟨hinv.shell_inv, ?_, ?_⟩
      · intro hd
        have hz := hinv.credits_live_only hd
        omega
      · have hcons := hinv.credit_conservation
        simp
        omega

theorem root_reachable_inv {s : RootState} (h : RootReachable s) : RootInv s := by
  induction h with
  | initial => exact root_initial_inv
  | step hreach hstep ih => exact root_step_inv ih hstep

theorem root_publish_requires_mark_and_authority {s t : RootState}
    (h : RootStep .publishPayload s t) :
    s.shell.destroyed = false ∧ s.shell.marked = true ∧
      s.shell.initialized = true ∧ 0 < s.shell.refs ∧
      t.payloadCredits = s.payloadCredits + 1 ∧
      t.publishedTotal = s.publishedTotal + 1 := by
  cases h with
  | publishPayload live marked initialized authority =>
      exact ⟨live, marked, initialized, authority, rfl, rfl⟩

theorem root_destroy_drains_residual_credits {s t : RootState}
    (h : RootStep (.shell .destroy) s t) :
    t.payloadCredits = 0 ∧
      t.payloadDrops = s.payloadDrops + s.payloadCredits ∧
      t.publishedTotal = s.publishedTotal := by
  cases h with
  | @shellStep _ tr op hstep =>
      have heq : tr.shell = ShellState.destroy s.shell := shell_step_destroy_eq hstep
      have hd : (ShellState.destroy s.shell).destroyed = true := shell_destroy_destroyed s.shell
      refine ⟨?_, ?_, rfl⟩
      · rw [heq]
        simp [hd]
      · rw [heq]
        simp [hd]

theorem root_double_release_refused {s t : RootState} (zero : s.payloadCredits = 0) :
    ¬ RootStep .releasePayload s t := by
  intro h
  cases h with
  | releasePayload positive => omega

theorem root_publish_after_destroy_refused {s t : RootState}
    (destroyed : s.shell.destroyed = true) : ¬ RootStep .publishPayload s t := by
  intro h
  cases h with
  | publishPayload live marked initialized authority =>
      rw [destroyed] at live
      cases live

theorem root_publish_then_destroy_witness :
    ∃ s : RootState, RootReachable s ∧ s.publishedTotal = 1 ∧
      s.payloadCredits = 0 ∧ s.payloadDrops = 1 ∧ s.shell.destroyed = true := by
  let s0 : RootState := rootInitial
  let s1 : RootState := { s0 with shell := { s0.shell with marked := true } }
  let s2 : RootState := { s1 with shell := { s1.shell with initialized := true } }
  let s3 : RootState :=
    { s2 with payloadCredits := s2.payloadCredits + 1,
              publishedTotal := s2.publishedTotal + 1 }
  let s4 : RootState :=
    { s3 with shell := s3.shell.destroy,
              payloadCredits := 0,
              payloadDrops := s3.payloadDrops + s3.payloadCredits }
  have step1 : RootStep (.shell .mark) s0 s1 := by
    have hlive : s0.shell.destroyed = false := by decide
    have base := RootStep.shellStep (s := s0) (t := { s0 with shell := { s0.shell with marked := true } })
      (op := .mark) (ShellStep.mark (s := s0.shell) (by decide) (by decide))
    simpa [s1, hlive] using base
  have step2 : RootStep (.shell .initPayload) s1 s2 := by
    have hlive : s1.shell.destroyed = false := by decide
    have base := RootStep.shellStep (s := s1)
      (t := { s1 with shell := { s1.shell with initialized := true } })
      (op := .initPayload) (ShellStep.initPayload (s := s1.shell) (by decide) (by decide))
    simpa [s2, hlive] using base
  have step3 : RootStep .publishPayload s2 s3 := by
    have base := RootStep.publishPayload (s := s2) (live := by decide) (marked := by decide)
      (initialized := by decide) (authority := by decide)
    simpa [s3] using base
  have step4 : RootStep (.shell .destroy) s3 s4 := by
    have hd : (s3.shell.destroy).destroyed = true := shell_destroy_destroyed s3.shell
    have base := RootStep.shellStep (s := s3)
      (t := { s3 with shell := s3.shell.destroy }) (op := .destroy)
      (ShellStep.destroy s3.shell)
    simpa [s4, hd] using base
  have h1 : RootReachable s1 := RootReachable.step (s := s0) (t := s1) RootReachable.initial step1
  have h2 : RootReachable s2 := RootReachable.step (s := s1) (t := s2) h1 step2
  have h3 : RootReachable s3 := RootReachable.step (s := s2) (t := s3) h2 step3
  have h4 : RootReachable s4 := RootReachable.step (s := s3) (t := s4) h3 step4
  refine ⟨s4, h4, ?_, ?_, ?_, ?_⟩ <;> decide

theorem root_mutant_double_release_breaks : ¬ RootInv rootMutDoubleRelease := by
  intro h
  have hcons := h.credit_conservation
  simp [rootMutDoubleRelease, rootInitial] at hcons

theorem root_mutant_credit_after_destroy_breaks : ¬ RootInv rootMutCreditAfterDestroy := by
  intro h
  have hd : rootMutCreditAfterDestroy.shell.destroyed = true := by
    simp [rootMutCreditAfterDestroy, shellInitial, ShellState.destroy]
  have hz := h.credits_live_only hd
  simp [rootMutCreditAfterDestroy] at hz

/-! ## Assumption and limit register contracts -/

theorem boundaryAssumptionRegister_nodup : boundaryAssumptionRegister.Nodup := by
  decide

theorem boundaryAssumptionRegister_complete (a : BoundaryAssumptionId) :
    a ∈ boundaryAssumptionRegister := by
  cases a <;> decide

theorem boundaryAssumptionRegister_class_counts :
    (boundaryAssumptionRegister.filter
        (fun a => boundaryAssumptionClass a = .platformGuarantee)).length = 5 ∧
      (boundaryAssumptionRegister.filter
        (fun a => boundaryAssumptionClass a = .implementationDuty)).length = 5 := by
  decide

theorem boundaryLimitRegister_nodup : boundaryLimitRegister.Nodup := by
  decide

theorem boundaryLimitRegister_complete (l : BoundaryLimitId) :
    l ∈ boundaryLimitRegister := by
  cases l <;> decide

theorem boundaryMissingDependencies_subset (a : BoundaryAssumptionId) (l : BoundaryLimitId)
    (h : l ∈ boundaryAssumptionMissingDependencies a) :
    l ∈ boundaryLimitRegister := by
  cases a <;> cases l <;>
    simp [boundaryAssumptionMissingDependencies, boundaryLimitRegister] at h ⊢

end LeanIn.Model.RuntimeBoundary

end

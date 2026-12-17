module

public import Std


public section
/-!
# The lower-layer runtime contract: abstract protocol model and assumption register

The pure model of the backend-neutral lower-layer runtime contract written in
[`docs/design/13-runtime-contract.md`](../../docs/design/13-runtime-contract.md). It covers the
primitive layer LeanIn depends on and the cleanroom native layer must satisfy: Lean object
ownership and reference counting, atomic publication and slot reuse, waiter registration, park,
unpark and targeted wake, bounded queue/lock/channel/mutex/semaphore accounting, the
close/drain/backpressure/refusal/result vocabulary, callback/threading boundaries and fast-path
expectations, the abstract event-loop/I/O capability seam, and the explicit trusted-base
assumption and refinement-obligation register.

## What is and is not claimed

This is an **abstract protocol model**. It models the protocol shapes as pure Lean data and proves
checkable invariants and reachability facts about those shapes, with positive witnesses and
breaking controls. It is **not** a proof of the existing C implementation (`c/sync_core.c`,
`c/lane_handoff_common.c`, `c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`, `c/pinned_cell.c`),
not a refinement claim for the Lean runtime or the native shim, and not a weak-memory proof. The
concrete substrate statements are the assumption register at the bottom of this file; the
refinement obligations are recorded there as obligations and are all marked undischarged.

The capability seam below is abstract: it names operations over abstract `Loop`, `Handle`,
`Token`, `Listener`, `Stream` and `Bytes` type parameters and contains no backend library type or
identifier. A later cleanroom native layer may refine these capabilities; this model does not
choose an adapter.

The file contains no unfinished proof placeholder, no new logical postulates, no
external-function attribute, no FFI and no effectful policy code. The model adds no scheduler,
cancellation, route-selection or lifecycle policy: those stay in Lean and are outside this
lower-layer contract.
-/

namespace LeanIn.Model.RuntimeContract

/-! ## Lean object ownership, marking, reference counting and destroy -/

/-- Whether a reference handoff is borrowed or owns a counted reference. -/
inductive RefKind where
  /-- A borrowed reference: the caller keeps its own reference across the call. -/
  | borrowed
  /-- An owned reference: the callee consumes or transfers exactly one reference. -/
  | owned
deriving DecidableEq, Repr

/-- Abstract state of a Lean object reachable across a native seam: its owned reference count,
multi-threaded mark, initialization, publication, residual payload, destroy tombstone, finalizer
state and residual-drop count. -/
structure ObjState where
  /-- Owned references to the object. -/
  refs : Nat := 1
  /-- Whether the non-scalar payload has been marked multi-threaded. -/
  marked : Bool := false
  /-- Whether the payload has been initialized. -/
  initialized : Bool := false
  /-- Whether the payload has been published to another thread. -/
  published : Bool := false
  /-- Whether a residual payload remains to be dropped. -/
  residual : Bool := true
  /-- Whether the destroy tombstone has been set. -/
  destroyed : Bool := false
  /-- Whether the shell finalizer has run. -/
  finalized : Bool := false
  /-- Residual payloads dropped so far. -/
  drops : Nat := 0
deriving DecidableEq, Repr

/-- The initial object: one owned reference, unmarked, uninitialized, unpublished, with one
residual payload. -/
def objInitial : ObjState := {}

/-- Idempotent destroy: the first call sets the tombstone and drops the residual payload once;
every later call changes nothing. -/
def ObjState.destroy (s : ObjState) : ObjState :=
  if s.destroyed = true then s
  else
    { s with destroyed := true
             residual := false
             drops := s.drops + (if s.residual = true then 1 else 0) }

/-- Shell finalizer: at quiescence (`refs = 0`) it sets the finalizer marker and drops a residual
payload once if destroy did not already do so. Repeated finalization changes nothing. -/
def ObjState.finalize (s : ObjState) : ObjState :=
  if s.finalized = true then s
  else
    { s with finalized := true
             destroyed := true
             residual := false
             drops := s.drops + (if s.residual = true then 1 else 0) }

/-- Operations on a Lean object across the seam. -/
inductive ObjOp where
  | mark
  | initPayload
  | publish
  | retain
  | release
  | destroy
  | finalize
deriving DecidableEq, Repr

/-- Guarded object transitions. Mark, payload initialization and publish are refused after
destroy; publish requires both the mark and initialization to have happened first; retain and
release require a live object with an owned reference; destroy and finalize are idempotent
tombstones. -/
inductive ObjStep : ObjOp → ObjState → ObjState → Prop where
  | mark {s : ObjState} (live : s.destroyed = false) :
      ObjStep .mark s { s with marked := true }
  | initPayload {s : ObjState} (live : s.destroyed = false) :
      ObjStep .initPayload s { s with initialized := true }
  | publish {s : ObjState} (live : s.destroyed = false) (fresh : s.published = false)
      (marked : s.marked = true) (initialized : s.initialized = true) :
      ObjStep .publish s { s with published := true }
  | retain {s : ObjState} (live : s.destroyed = false) (notFinal : s.finalized = false) :
      ObjStep .retain s { s with refs := s.refs + 1 }
  | release {s : ObjState} (positive : 0 < s.refs) (notFinal : s.finalized = false) :
      ObjStep .release s { s with refs := s.refs - 1 }
  | destroy (s : ObjState) :
      ObjStep .destroy s s.destroy
  | finalize {s : ObjState} (quiescent : s.refs = 0) :
      ObjStep .finalize s s.finalize

/-- The ownership and residual-release invariant. -/
structure ObjInv (s : ObjState) : Prop where
  published_marked : s.published = true → s.marked = true ∧ s.initialized = true
  drops_le_one : s.drops ≤ 1
  destroyed_no_residual : s.destroyed = true → s.residual = false
  undestroyed_drops_zero : s.destroyed = false → s.drops = 0
  finalized_refs_zero : s.finalized = true → s.refs = 0
  finalized_destroyed : s.finalized = true → s.destroyed = true

theorem objInitial_inv : ObjInv objInitial := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

private theorem obj_destroy_inv {s : ObjState} (h : ObjInv s) : ObjInv s.destroy := by
  unfold ObjState.destroy
  by_cases hd : s.destroyed = true
  · rw [ite_eq_left hd]; exact h
  · rw [ite_eq_right hd]
    have hd' : s.destroyed = false := by
      cases hx : s.destroyed <;> simp_all
    have hzero : s.drops = 0 := h.undestroyed_drops_zero hd'
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro hp; exact h.published_marked hp
    · simp only
      split <;> simp [hzero]
    · intro _; rfl
    · intro h'; cases h'
    · intro hf; exact h.finalized_refs_zero hf
    · intro _; rfl

private theorem obj_finalize_inv {s : ObjState} (h : ObjInv s) (quiescent : s.refs = 0) :
    ObjInv s.finalize := by
  unfold ObjState.finalize
  by_cases hf : s.finalized = true
  · rw [ite_eq_left hf]; exact h
  · rw [ite_eq_right hf]
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro hp; exact h.published_marked hp
    · by_cases hd : s.destroyed = true
      · have hres : s.residual = false := h.destroyed_no_residual hd
        simp only [hres, Bool.false_eq_true, ite_false, Nat.add_zero]
        exact h.drops_le_one
      · have hzero : s.drops = 0 := h.undestroyed_drops_zero (by
          cases hx : s.destroyed <;> simp_all)
        simp only [hzero]
        split <;> simp
    · intro _; rfl
    · intro h'; cases h'
    · intro _; exact quiescent
    · intro _; rfl

theorem obj_step_inv {op : ObjOp} {s t : ObjState} (st : ObjStep op s t)
    (h : ObjInv s) : ObjInv t := by
  cases st with
  | mark live =>
      refine ⟨?_, h.drops_le_one, h.destroyed_no_residual, h.undestroyed_drops_zero,
        h.finalized_refs_zero, h.finalized_destroyed⟩
      intro hp
      exact ⟨rfl, (h.published_marked hp).2⟩
  | initPayload live =>
      refine ⟨?_, h.drops_le_one, h.destroyed_no_residual, h.undestroyed_drops_zero,
        h.finalized_refs_zero, h.finalized_destroyed⟩
      intro hp
      exact ⟨(h.published_marked hp).1, rfl⟩
  | publish live fresh marked initialized =>
      refine ⟨?_, h.drops_le_one, h.destroyed_no_residual, h.undestroyed_drops_zero,
        h.finalized_refs_zero, h.finalized_destroyed⟩
      intro hp
      exact ⟨marked, initialized⟩
  | retain live notFinal =>
      refine ⟨h.published_marked, h.drops_le_one, h.destroyed_no_residual,
        h.undestroyed_drops_zero, ?_, ?_⟩
      · intro hf; rw [notFinal] at hf; cases hf
      · intro hf; rw [notFinal] at hf; cases hf
  | release positive notFinal =>
      refine ⟨h.published_marked, h.drops_le_one, h.destroyed_no_residual,
        h.undestroyed_drops_zero, ?_, ?_⟩
      · intro hf; rw [notFinal] at hf; cases hf
      · intro hf; rw [notFinal] at hf; cases hf
  | destroy s => exact obj_destroy_inv h
  | finalize quiescent => exact obj_finalize_inv h quiescent

/-- Reachable object states. -/
inductive ObjReachable : ObjState → Prop where
  | init : ObjReachable objInitial
  | step {op : ObjOp} {s t : ObjState} :
      ObjReachable s → ObjStep op s t → ObjReachable t

theorem obj_reachable_inv {s : ObjState} (h : ObjReachable s) : ObjInv s := by
  induction h with
  | init => exact objInitial_inv
  | step _ st ih => exact obj_step_inv st ih

/-! ## Borrowed and owned publication handoff accounting -/

/-- Outcome of a reference-kind-aware publication handoff. -/
inductive HandoffOutcome where
  /-- The handoff was accepted and the reference stored for publication. -/
  | accepted
  /-- The handoff was refused and the caller's reference is returned unchanged. -/
  | refused
deriving DecidableEq, Repr

/-- Handoff result: the resulting object state, outcome, reference/drop/store accounting and
whether a reference was returned to the caller. -/
structure HandoffResult where
  /-- The resulting object state. -/
  state : ObjState
  /-- Whether the handoff was accepted or refused. -/
  outcome : HandoffOutcome
  /-- References retained beyond the caller's own reference. -/
  retained : Nat
  /-- References dropped by the handoff. -/
  dropped : Nat
  /-- References stored for publication. -/
  stored : Nat
  /-- Whether a reference is returned to the caller. -/
  returned : Bool
deriving DecidableEq, Repr

/-- Reference-kind-aware publication handoff. `admit = true` is a publication attempt: borrowed
and owned acceptance require a live, unpublished, marked and initialized object; borrowed
acceptance retains and stores once while owned acceptance stores once without retaining.
`admit = false` is a refusal: both kinds return the reference unchanged, retain, drop and store
nothing, and may leave a pre-mark only on a live object. -/
inductive HandoffStep : RefKind → Bool → ObjState → HandoffResult → Prop where
  | borrowedAccepted {s : ObjState}
      (live : s.destroyed = false) (fresh : s.published = false)
      (marked : s.marked = true) (initialized : s.initialized = true) :
      HandoffStep .borrowed true s
        { state := { s with published := true, refs := s.refs + 1 }
          outcome := .accepted
          retained := 1
          dropped := 0
          stored := 1
          returned := false }
  | ownedAccepted {s : ObjState}
      (live : s.destroyed = false) (fresh : s.published = false)
      (marked : s.marked = true) (initialized : s.initialized = true) :
      HandoffStep .owned true s
        { state := { s with published := true }
          outcome := .accepted
          retained := 0
          dropped := 0
          stored := 1
          returned := false }
  | borrowedRefused {s : ObjState} {preMark : Bool}
      (preLive : preMark = true → s.destroyed = false) :
      HandoffStep .borrowed false s
        { state := { s with marked := s.marked || preMark }
          outcome := .refused
          retained := 0
          dropped := 0
          stored := 0
          returned := true }
  | ownedRefused {s : ObjState} {preMark : Bool}
      (preLive : preMark = true → s.destroyed = false) :
      HandoffStep .owned false s
        { state := { s with marked := s.marked || preMark }
          outcome := .refused
          retained := 0
          dropped := 0
          stored := 0
          returned := true }

/-- The borrowed/owned handoff accounting invariant: acceptance relates mark-before-publish and
exactly-one storage/retention; refusal keeps the caller reference unchanged and drops nothing. -/
structure HandoffInv (kind : RefKind) (s : ObjState) (r : HandoffResult) : Prop where
  accepted_marked_stored : r.outcome = .accepted →
    r.stored = 1 ∧
      r.retained = (match kind with | .borrowed => 1 | .owned => 0) ∧
      r.returned = false ∧
      r.state.published = true ∧ r.state.marked = true ∧ r.state.initialized = true ∧
      s.marked = true ∧ s.initialized = true ∧
      r.state.refs = s.refs + (match kind with | .borrowed => 1 | .owned => 0) ∧
      r.state.drops = s.drops
  refused_keeps_reference : r.outcome = .refused →
    r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧ r.returned = true ∧
      r.state.refs = s.refs ∧ r.state.drops = s.drops ∧
      r.state.published = s.published ∧ r.state.initialized = s.initialized ∧
      (s.marked = true → r.state.marked = true)
  drops_zero : r.dropped = 0

theorem handoff_step_inv {kind : RefKind} {admit : Bool} {s : ObjState} {r : HandoffResult}
    (h : HandoffStep kind admit s r) : HandoffInv kind s r := by
  cases h with
  | borrowedAccepted live fresh marked initialized =>
      refine ⟨?_, ?_, ?_⟩
      · intro _
        exact ⟨rfl, rfl, rfl, rfl, marked, initialized, marked, initialized, rfl, rfl⟩
      · intro h; cases h
      · rfl
  | ownedAccepted live fresh marked initialized =>
      refine ⟨?_, ?_, ?_⟩
      · intro _
        exact ⟨rfl, by simp, rfl, rfl, marked, initialized, marked, initialized, by simp, rfl⟩
      · intro h; cases h
      · rfl
  | borrowedRefused preLive =>
      refine ⟨?_, ?_, ?_⟩
      · intro h; cases h
      · intro _
        refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, ?_⟩
        intro hm; simp [hm]
      · rfl
  | ownedRefused preLive =>
      refine ⟨?_, ?_, ?_⟩
      · intro h; cases h
      · intro _
        refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, ?_⟩
        intro hm; simp [hm]
      · rfl

/-- Positive witness: an accepted borrowed publication retains and stores exactly once and marks
and publishes the object. -/
theorem borrowed_publish_retains_once_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .borrowed true s r ∧ r.outcome = .accepted ∧
        r.state.refs = s.refs + 1 ∧ r.retained = 1 ∧ r.stored = 1 ∧
        r.dropped = 0 ∧ r.returned = false ∧
        r.state.published = true ∧ r.state.marked = true := by
  let s : ObjState := { objInitial with marked := true, initialized := true }
  let r : HandoffResult :=
    { state := { s with published := true, refs := s.refs + 1 }
      outcome := .accepted
      retained := 1
      dropped := 0
      stored := 1
      returned := false }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.borrowedAccepted (by decide) (by decide) (by decide) (by decide)
  all_goals decide

/-- Positive witness: a refused borrowed handoff with a pre-mark keeps the caller reference count
unchanged and leaves the object marked. -/
theorem borrowed_refusal_keeps_reference_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .borrowed false s r ∧ r.outcome = .refused ∧
        r.state.refs = s.refs ∧ r.retained = 0 ∧ r.stored = 0 ∧
        r.dropped = 0 ∧ r.returned = true ∧
        s.marked = false ∧ r.state.marked = true := by
  let s : ObjState := objInitial
  let r : HandoffResult :=
    { state := { s with marked := s.marked || true }
      outcome := .refused
      retained := 0
      dropped := 0
      stored := 0
      returned := true }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.borrowedRefused (preMark := true) (by decide)
  all_goals decide

/-- Positive witness: an accepted owned publication stores the reference once without an extra
retain. -/
theorem owned_publish_stores_once_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .owned true s r ∧ r.outcome = .accepted ∧
        r.state.refs = s.refs ∧ r.retained = 0 ∧ r.stored = 1 ∧
        r.dropped = 0 ∧ r.returned = false ∧
        r.state.published = true ∧ r.state.marked = true := by
  let s : ObjState := { objInitial with marked := true, initialized := true }
  let r : HandoffResult :=
    { state := { s with published := true }
      outcome := .accepted
      retained := 0
      dropped := 0
      stored := 1
      returned := false }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.ownedAccepted (by decide) (by decide) (by decide) (by decide)
  all_goals decide

/-- Positive witness: a refused owned handoff returns the same reference unchanged and drops
nothing. -/
theorem owned_refusal_returns_reference_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .owned false s r ∧ r.outcome = .refused ∧
        r.state.refs = s.refs ∧ r.retained = 0 ∧ r.stored = 0 ∧
        r.dropped = 0 ∧ r.returned = true ∧ r.state = s := by
  let s : ObjState := objInitial
  let r : HandoffResult :=
    { state := { s with marked := s.marked || false }
      outcome := .refused
      retained := 0
      dropped := 0
      stored := 0
      returned := true }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.ownedRefused (preMark := false) (by decide)
  all_goals decide

/-- An unmarked publication attempt is refused for both reference kinds. -/
theorem handoff_unmarked_publish_refused {kind : RefKind} {s : ObjState} {r : HandoffResult}
    (unmarked : s.marked = false) : ¬ HandoffStep kind true s r := by
  intro h
  cases h with
  | borrowedAccepted _ _ marked _ => rw [unmarked] at marked; cases marked
  | ownedAccepted _ _ marked _ => rw [unmarked] at marked; cases marked

/-- Breaking control: a borrowed refusal reporting that it dropped the caller's reference. -/
def badBorrowedRefusalDrop : HandoffResult :=
  { state := objInitial
    outcome := .refused
    retained := 0
    dropped := 1
    stored := 0
    returned := true }

theorem borrowed_refusal_drop_breaks_invariant :
    ¬ HandoffInv .borrowed objInitial badBorrowedRefusalDrop := by
  intro h
  have hd := h.drops_zero
  simp [badBorrowedRefusalDrop] at hd

/-- Breaking control: an owned acceptance reporting an extra retain and a double store. -/
def badOwnedAcceptDoubleStore : HandoffResult :=
  { state := { objInitial with marked := true, initialized := true, published := true }
    outcome := .accepted
    retained := 1
    dropped := 0
    stored := 2
    returned := false }

theorem owned_accept_double_store_breaks_invariant :
    ¬ HandoffInv .owned { objInitial with marked := true, initialized := true }
      badOwnedAcceptDoubleStore := by
  intro h
  have hstored : badOwnedAcceptDoubleStore.stored = 1 :=
    (h.accepted_marked_stored rfl).1
  simp [badOwnedAcceptDoubleStore] at hstored

theorem destroy_idempotent (s : ObjState) :
    (s.destroy).destroy = s.destroy := by
  unfold ObjState.destroy
  by_cases hd : s.destroyed = true
  · simp [hd]
  · simp [hd]

theorem finalize_idempotent (s : ObjState) :
    (s.finalize).finalize = s.finalize := by
  unfold ObjState.finalize
  by_cases hf : s.finalized = true
  · simp [hf]
  · simp [hf]

/-- A publish without marking is refused in every state. -/
theorem publish_unmarked_refused (s t : ObjState)
    (unmarked : s.marked = false) : ¬ ObjStep .publish s t := by
  intro h
  cases h with
  | publish _ _ marked _ => rw [unmarked] at marked; cases marked

/-- Positive witness: mark, initialize, publish, release to quiescence, destroy and finalize
reach a state whose residual payload is released exactly once. -/
theorem obj_residual_release_once_witness :
    ∃ s : ObjState,
      ObjReachable s ∧ s.destroyed = true ∧ s.finalized = true ∧
        s.drops = 1 ∧ s.refs = 0 ∧
        (s.destroy).drops = 1 ∧ (s.finalize).drops = 1 := by
  let s0 := objInitial
  let s1 : ObjState := { s0 with marked := true }
  let s2 : ObjState := { s1 with initialized := true }
  let s3 : ObjState := { s2 with published := true }
  let s4 : ObjState := { s3 with refs := s3.refs - 1 }
  let s5 := s4.destroy
  let s6 := s5.finalize
  have h4 : s4.refs = 0 := by decide
  refine ⟨s6, ?_, by decide, by decide, by decide, by decide, by decide, by decide⟩
  exact ObjReachable.step (ObjReachable.step (ObjReachable.step (ObjReachable.step
    (ObjReachable.step (ObjReachable.step ObjReachable.init
      (ObjStep.mark (by decide)))
      (ObjStep.initPayload (by decide)))
      (ObjStep.publish (by decide) (by decide) (by decide) (by decide)))
      (ObjStep.release (by decide) (by decide)))
      (ObjStep.destroy _))
      (ObjStep.finalize h4)

/-! ## Atomic publication and slot reuse -/

/-- The lifecycle states of one table slot. -/
inductive SlotState where
  /-- No payload; available for a claim. -/
  | empty
  /-- Claimed exclusively; a payload is being initialized. -/
  | claimed
  /-- Ready and published; takeable once. -/
  | ready
  /-- Closed or tombstoned; not claimable. -/
  | closed
deriving DecidableEq, Repr

/-- Abstract single-slot publication protocol. A fixed-capacity table is a collection of independent
instances of this slot state machine under one admission phase. -/
structure SlotTable where
  state : SlotState := .empty
  /-- Whether the payload was marked before publication. -/
  marked : Bool := false
  /-- Whether the payload was initialized before publication. -/
  initialized : Bool := false
  /-- Admission is closed; ready slots remain takeable. -/
  closed : Bool := false
  /-- The destroy tombstone has been set. -/
  destroyed : Bool := false
  /-- Total publications that reached ready. -/
  published : Nat := 0
  /-- Total takes that moved an owned reference out. -/
  taken : Nat := 0
  /-- Total residual ready payloads dropped by destroy. -/
  dropped : Nat := 0
deriving DecidableEq, Repr

def slotInitial : SlotTable := {}

/-- Close admission. Close is idempotent: ready slots remain takeable until taken or destroyed. -/
def SlotTable.close (t : SlotTable) : SlotTable :=
  if t.closed = true then t else { t with closed := true }

/-- Idempotent tombstone: close admission, drain every ready payload exactly once, and leave the
slot closed. A second destroy drops nothing. -/
def SlotTable.destroy (t : SlotTable) : SlotTable :=
  if t.destroyed = true then t
  else
    let drop := if t.state = .ready then 1 else 0
    { t with state := .closed
             closed := true
             destroyed := true
             dropped := t.dropped + drop }

inductive SlotOp where
  /-- Acquire-claim an empty open slot. -/
  | claim
  /-- Initialize the claimed payload. -/
  | initPayload
  /-- Mark the claimed payload multi-threaded. -/
  | mark
  /-- Release-publish the claimed, initialized and marked payload. -/
  | publish
  /-- Abort a claim without publishing. -/
  | abortClaim
  /-- Acquire-ready and move the owned reference out. -/
  | take
  /-- Close admission. -/
  | close
  /-- Tombstone and drain ready slots. -/
  | destroy
deriving DecidableEq, Repr

/-- Guarded slot transitions. -/
inductive SlotStep : SlotOp → SlotTable → SlotTable → Prop where
  | claim {t : SlotTable} (live : t.destroyed = false) (admit : t.closed = false)
      (empty : t.state = .empty) :
      SlotStep .claim t { t with state := .claimed, marked := false, initialized := false }
  | initPayload {t : SlotTable} (live : t.destroyed = false) (claimed : t.state = .claimed) :
      SlotStep .initPayload t { t with initialized := true }
  | mark {t : SlotTable} (live : t.destroyed = false) (claimed : t.state = .claimed) :
      SlotStep .mark t { t with marked := true }
  | publish {t : SlotTable} (live : t.destroyed = false) (admit : t.closed = false)
      (claimed : t.state = .claimed) (marked : t.marked = true)
      (initialized : t.initialized = true) :
      SlotStep .publish t
        { t with state := .ready, published := t.published + 1 }
  | abortClaim {t : SlotTable} (live : t.destroyed = false) (claimed : t.state = .claimed) :
      SlotStep .abortClaim t
        { t with state := (if t.closed = true then .closed else .empty) }
  | take {t : SlotTable} (live : t.destroyed = false) (ready : t.state = .ready) :
      SlotStep .take t
        { t with state := (if t.closed = true then .closed else .empty), taken := t.taken + 1 }
  | close (t : SlotTable) : SlotStep .close t t.close
  | destroy (t : SlotTable) : SlotStep .destroy t t.destroy

def SlotTable.readyCount (t : SlotTable) : Nat :=
  if t.state = .ready then 1 else 0

structure SlotInv (t : SlotTable) : Prop where
  accounting : t.published = t.taken + t.dropped + (if t.state = .ready then 1 else 0)
  ready_marked_initialized :
    t.state = .ready → t.marked = true ∧ t.initialized = true
  destroyed_no_ready : t.destroyed = true → t.state ≠ .ready
  destroyed_closed : t.destroyed = true → t.closed = true

theorem slotInitial_inv : SlotInv slotInitial := by
  refine ⟨?_, ?_, ?_, ?_⟩ <;> decide

private theorem slot_close_inv {t : SlotTable} (h : SlotInv t) : SlotInv t.close := by
  unfold SlotTable.close
  by_cases hc : t.closed = true
  · rw [ite_eq_left hc]; exact h
  · rw [ite_eq_right hc]
    refine ⟨h.accounting, h.ready_marked_initialized, h.destroyed_no_ready, ?_⟩
    intro _; rfl

private theorem slot_destroy_inv {t : SlotTable} (h : SlotInv t) : SlotInv t.destroy := by
  unfold SlotTable.destroy
  by_cases hd : t.destroyed = true
  · rw [ite_eq_left hd]; exact h
  · rw [ite_eq_right hd]
    have hacc := h.accounting
    refine ⟨?_, ?_, ?_, ?_⟩
    · by_cases hr : t.state = .ready
      · simp [hr] at hacc ⊢
        omega
      · simp [hr] at hacc ⊢
        omega
    · intro hr; simp at hr
    · intro _ hstate; simp at hstate
    · intro _; rfl

theorem slot_step_inv {op : SlotOp} {t u : SlotTable} (st : SlotStep op t u)
    (h : SlotInv t) : SlotInv u := by
  cases st with
  | claim live admit empty =>
      have hacc := h.accounting
      simp [empty] at hacc
      refine ⟨?_, ?_, ?_, ?_⟩
      · simp [hacc]
      · intro hr; cases hr
      · intro hd; rw [live] at hd; cases hd
      · intro hd; rw [live] at hd; cases hd
  | initPayload live claimed =>
      refine ⟨h.accounting, ?_, h.destroyed_no_ready, h.destroyed_closed⟩
      intro hr
      exact ⟨(h.ready_marked_initialized hr).1, rfl⟩
  | mark live claimed =>
      refine ⟨h.accounting, ?_, h.destroyed_no_ready, h.destroyed_closed⟩
      intro hr
      exact ⟨rfl, (h.ready_marked_initialized hr).2⟩
  | publish live admit claimed marked initialized =>
      have hacc := h.accounting
      simp [claimed] at hacc
      refine ⟨?_, ?_, ?_, ?_⟩
      · simp [hacc]
      · intro _; exact ⟨marked, initialized⟩
      · intro hd; rw [live] at hd; cases hd
      · intro hd; rw [live] at hd; cases hd
  | abortClaim live claimed =>
      have hacc := h.accounting
      simp [claimed] at hacc
      refine ⟨?_, ?_, ?_, h.destroyed_closed⟩
      · by_cases hc : t.closed = true <;> simp [hc, hacc]
      · intro hr
        by_cases hc : t.closed = true <;> simp [hc] at hr
      · intro _
        by_cases hc : t.closed = true <;> simp [hc]
  | take live ready =>
      have hacc := h.accounting
      simp [ready] at hacc
      refine ⟨?_, ?_, ?_, h.destroyed_closed⟩
      · by_cases hc : t.closed = true <;> simp [hc] at hacc ⊢ <;> omega
      · intro hr
        by_cases hc : t.closed = true <;> simp [hc] at hr
      · intro _
        by_cases hc : t.closed = true <;> simp [hc]
  | close t => exact slot_close_inv h
  | destroy t => exact slot_destroy_inv h

inductive SlotReachable : SlotTable → Prop where
  | init : SlotReachable slotInitial
  | step {op : SlotOp} {t u : SlotTable} :
      SlotReachable t → SlotStep op t u → SlotReachable u

theorem slot_reachable_inv {t : SlotTable} (h : SlotReachable t) : SlotInv t := by
  induction h with
  | init => exact slotInitial_inv
  | step _ st ih => exact slot_step_inv st ih

theorem slot_destroy_idempotent (t : SlotTable) :
    (t.destroy).destroy = t.destroy := by
  unfold SlotTable.destroy
  by_cases hd : t.destroyed <;> simp [hd]

/-- A claim over a ready slot is refused: a slot must be taken (released to empty/closed) before
it can be reused. -/
theorem slot_claim_ready_refused (t u : SlotTable)
    (ready : t.state = .ready) : ¬ SlotStep .claim t u := by
  intro h
  cases h with
  | claim _ _ empty => rw [ready] at empty; cases empty

/-- Publishing unmarked payloads is refused. -/
theorem slot_publish_unmarked_refused (t u : SlotTable)
    (marked : t.marked = false) : ¬ SlotStep .publish t u := by
  intro h
  cases h with
  | publish _ _ _ m _ => rw [marked] at m; cases m

/-- Positive witness: publish and take a slot, then claim the same slot again (reuse). -/
theorem slot_reuse_witness :
    ∃ t : SlotTable,
      SlotReachable t ∧ t.state = .claimed ∧ t.taken = 2 ∧ t.published = 2 := by
  let t0 := slotInitial
  let t1 : SlotTable :=
    { t0 with state := .claimed, marked := false, initialized := false }
  let t2 : SlotTable := { t1 with initialized := true }
  let t3 : SlotTable := { t2 with marked := true }
  let t4 : SlotTable := { t3 with state := .ready, published := 1 }
  let t5 : SlotTable := { t4 with state := .empty, taken := 1 }
  let t6 : SlotTable :=
    { t5 with state := .claimed, marked := false, initialized := false }
  let t7 : SlotTable := { t6 with initialized := true }
  let t8 : SlotTable := { t7 with marked := true }
  let t9 : SlotTable := { t8 with state := .ready, published := 2 }
  let t10 : SlotTable := { t9 with state := .empty, taken := 2 }
  let t11 : SlotTable :=
    { t10 with state := .claimed, marked := false, initialized := false }
  refine ⟨t11, ?_, by decide, by decide, by decide⟩
  exact SlotReachable.step (SlotReachable.step (SlotReachable.step
    (SlotReachable.step (SlotReachable.step (SlotReachable.step
      (SlotReachable.step (SlotReachable.step (SlotReachable.step
        (SlotReachable.step (SlotReachable.step SlotReachable.init
          (SlotStep.claim (by decide) (by decide) (by decide)))
          (SlotStep.initPayload (by decide) (by decide)))
          (SlotStep.mark (by decide) (by decide)))
          (SlotStep.publish (by decide) (by decide) (by decide) (by decide) (by decide)))
          (SlotStep.take (by decide) (by decide)))
          (SlotStep.claim (by decide) (by decide) (by decide)))
          (SlotStep.initPayload (by decide) (by decide)))
          (SlotStep.mark (by decide) (by decide)))
          (SlotStep.publish (by decide) (by decide) (by decide) (by decide) (by decide)))
          (SlotStep.take (by decide) (by decide)))
          (SlotStep.claim (by decide) (by decide) (by decide))

/-! ## Waiters, park/unpark, targeted wake and no-lost-wake -/

/-- Waiter phases used by the state-and-lock protocol. -/
inductive WaiterPhase where
  /-- Registered but not yet parked. -/
  | preparing
  /-- Parked and waiting for a state change. -/
  | parked
  /-- Detached and woken; the state has not yet been rechecked. -/
  | taken
  /-- Cancelled before or while parked. -/
  | cancelled
  /-- Finished after consuming the condition. -/
  | done
deriving DecidableEq, Repr

/-- One registered waiter: its phase and its optional recorded owner. -/
structure Waiter where
  phase : WaiterPhase := .preparing
  /-- The recorded owner for a targeted wake; `none` means the shared fallback. -/
  owner : Option Nat := none
deriving DecidableEq, Repr

/-- Wake route policy: a generic route may fall back to the shared route on a refused owner
push; a strict owner route records the refusal and never invokes a shared fallback. -/
inductive RoutePolicy where
  /-- An owner refusal falls back once to the shared route. -/
  | fallback
  /-- An owner refusal is recorded and no shared fallback is invoked. -/
  | strict
deriving DecidableEq, Repr

/-- Abstract wake protocol state. `ready` is the committed condition; the wake is only a hint and
never changes it and never transfers an item (an item is consumed only by `take`). -/
structure WakeState where
  /-- The route policy: generic fallback-enabled or strict owner route. -/
  policy : RoutePolicy := .fallback
  /-- The condition has been committed true. -/
  ready : Bool := false
  /-- Coalesced arm bit recording that a wake is pending when no waiter was parked. -/
  armed : Bool := false
  /-- The currently registered waiter, if any. -/
  waiter : Option Waiter := none
  /-- Items consumed after a recheck. -/
  taken : Nat := 0
  /-- Wakes delivered through a matching owner route. -/
  targetedWakes : Nat := 0
  /-- Wakes delivered through the shared fallback. -/
  fallbackWakes : Nat := 0
  /-- Owner-targeted wake refusals recorded (fallback route refuses into shared fallback; strict
  route records the refusal without shared fallback). -/
  refusedOwnerWakes : Nat := 0
deriving DecidableEq, Repr

def wakeInitial : WakeState := {}

inductive WakeOp where
  | configure (policy : RoutePolicy)
  | register (owner : Option Nat)
  | park
  | cancel
  | releaseWaiter
  | commitReady
  | wakeOwner (accepted : Bool)
  | wakeShared
  | repark
  | take
  | arm
  | clearArm
deriving DecidableEq, Repr

/-- Guarded wake transitions. `park` requires the committed condition false — the check-and-park
under one lock is encoded as a guard. `commitReady` commits the condition and detaches a parked
waiter in the same step (or sets the arm bit), which is the load-bearing no-lost-wake rule.
`wakeOwner`/`wakeShared` are hints: they detach a parked waiter and transfer nothing. On a
fallback route a refused owner push falls back to the shared route; on a strict route it records
only the refusal and never touches the shared fallback. -/
inductive WakeStep : WakeOp → WakeState → WakeState → Prop where
  | configure {s : WakeState} {p : RoutePolicy}
      (noneWaiter : s.waiter = none)
      (clean : p = .strict → s.fallbackWakes = 0) :
      WakeStep (.configure p) s { s with policy := p }
  | register {s : WakeState} {owner : Option Nat} (noneWaiter : s.waiter = none) :
      WakeStep (.register owner) s
        { s with waiter := some { phase := .preparing, owner := owner } }
  | park {s : WakeState} {owner : Option Nat}
      (preparing : s.waiter = some { phase := .preparing, owner := owner })
      (notReady : s.ready = false) :
      WakeStep .park s
        { s with waiter := some { phase := .parked, owner := owner } }
  | cancelPreparing {s : WakeState} {owner : Option Nat}
      (preparing : s.waiter = some { phase := .preparing, owner := owner }) :
      WakeStep .cancel s
        { s with waiter := some { phase := .cancelled, owner := owner } }
  | cancelParked {s : WakeState} {owner : Option Nat}
      (parked : s.waiter = some { phase := .parked, owner := owner }) :
      WakeStep .cancel s
        { s with waiter := some { phase := .cancelled, owner := owner } }
  | releaseCancelled {s : WakeState} {owner : Option Nat}
      (cancelled : s.waiter = some { phase := .cancelled, owner := owner }) :
      WakeStep .releaseWaiter s { s with waiter := none }
  | releaseDone {s : WakeState} {owner : Option Nat}
      (done : s.waiter = some { phase := .done, owner := owner }) :
      WakeStep .releaseWaiter s { s with waiter := none }
  | commitReadyNoWaiter {s : WakeState} (noneWaiter : s.waiter = none)
      (notReady : s.ready = false) :
      WakeStep .commitReady s { s with ready := true, armed := true }
  | commitReadyOther {s : WakeState} {w : Waiter} (someWaiter : s.waiter = some w)
      (notParked : w.phase ≠ .parked) (notReady : s.ready = false) :
      WakeStep .commitReady s { s with ready := true, armed := true }
  | commitReadyParkedOwner {s : WakeState} {owner : Nat}
      (parked : s.waiter = some { phase := .parked, owner := some owner })
      (notReady : s.ready = false) :
      WakeStep .commitReady s
        { s with ready := true
                 waiter := some { phase := .taken, owner := some owner }
                 targetedWakes := s.targetedWakes + 1 }
  | commitReadyParkedOwnerless {s : WakeState}
      (parked : s.waiter = some { phase := .parked, owner := none })
      (notReady : s.ready = false)
      (policy : s.policy = .fallback) :
      WakeStep .commitReady s
        { s with ready := true
                 waiter := some { phase := .taken, owner := none }
                 fallbackWakes := s.fallbackWakes + 1 }
  | wakeOwnerAccepted {s : WakeState} {owner : Nat}
      (parked : s.waiter = some { phase := .parked, owner := some owner }) :
      WakeStep (.wakeOwner true) s
        { s with waiter := some { phase := .taken, owner := some owner }
                 targetedWakes := s.targetedWakes + 1 }
  | wakeOwnerRefused {s : WakeState} {owner : Nat}
      (parked : s.waiter = some { phase := .parked, owner := some owner })
      (policy : s.policy = .fallback) :
      WakeStep (.wakeOwner false) s
        { s with waiter := some { phase := .taken, owner := some owner }
                 fallbackWakes := s.fallbackWakes + 1
                 refusedOwnerWakes := s.refusedOwnerWakes + 1 }
  | wakeOwnerRefusedStrict {s : WakeState} {owner : Nat}
      (parked : s.waiter = some { phase := .parked, owner := some owner })
      (policy : s.policy = .strict) :
      WakeStep (.wakeOwner false) s
        { s with waiter := some { phase := .taken, owner := some owner }
                 refusedOwnerWakes := s.refusedOwnerWakes + 1 }
  | wakeOwnerOwnerless {s : WakeState} {accepted : Bool}
      (parked : s.waiter = some { phase := .parked, owner := none })
      (policy : s.policy = .fallback) :
      WakeStep (.wakeOwner accepted) s
        { s with waiter := some { phase := .taken, owner := none }
                 fallbackWakes := s.fallbackWakes + 1 }
  | wakeShared {s : WakeState} {owner : Option Nat}
      (parked : s.waiter = some { phase := .parked, owner := owner })
      (policy : s.policy = .fallback) :
      WakeStep .wakeShared s
        { s with waiter := some { phase := .taken, owner := owner }
                 fallbackWakes := s.fallbackWakes + 1 }
  | repark {s : WakeState} {owner : Option Nat}
      (taken : s.waiter = some { phase := .taken, owner := owner })
      (notReady : s.ready = false) :
      WakeStep .repark s
        { s with waiter := some { phase := .parked, owner := owner } }
  | takeTaken {s : WakeState} {owner : Option Nat}
      (taken : s.waiter = some { phase := .taken, owner := owner })
      (ready : s.ready = true) :
      WakeStep .take s
        { s with ready := false
                 waiter := some { phase := .done, owner := owner }
                 taken := s.taken + 1 }
  | takePreparing {s : WakeState} {owner : Option Nat}
      (preparing : s.waiter = some { phase := .preparing, owner := owner })
      (ready : s.ready = true) :
      WakeStep .take s
        { s with ready := false
                 waiter := some { phase := .done, owner := owner }
                 taken := s.taken + 1 }
  | arm {s : WakeState} : WakeStep .arm s { s with armed := true }
  | clearArm {s : WakeState} (notReady : s.ready = false) :
      WakeStep .clearArm s { s with armed := false }

/-- The phase of the registered waiter, if one exists. -/
def WakeState.waiterPhase (s : WakeState) : Option WaiterPhase :=
  s.waiter.map fun w => w.phase

/-- **No lost wake**: no parked waiter exists while the committed condition is true. Every
completion path either commits the condition with an inline wake (or arm bit) or the waiter's
park guard refuses to park while the condition is true. -/
def WakeState.NoLostWake (s : WakeState) : Prop :=
  s.waiterPhase = some .parked → s.ready = false

/-- On a strict route, no shared fallback wake is ever counted. -/
def WakeState.StrictNoFallback (s : WakeState) : Prop :=
  s.policy = .strict → s.fallbackWakes = 0

/-- The stronger reachability invariant: a committed condition is either armed or has detached a
waiter to `taken`, and a strict route counts no shared fallback. -/
structure WakeInv (s : WakeState) : Prop where
  noLostWake : s.NoLostWake
  ready_recorded : s.ready = true →
    s.armed = true ∨ s.waiterPhase = some .taken
  strictNoFallback : s.StrictNoFallback

theorem wakeInitial_inv : WakeInv wakeInitial := by
  refine ⟨?_, ?_, ?_⟩
  · intro hp; simp [WakeState.waiterPhase, wakeInitial] at hp
  · intro hr; simp [wakeInitial] at hr
  · intro _; simp [wakeInitial]

private theorem wake_step_noLostWake {op : WakeOp} {s t : WakeState}
    (st : WakeStep op s t) (h : s.NoLostWake) : t.NoLostWake := by
  cases st <;> simp_all [WakeState.NoLostWake, WakeState.waiterPhase]

private theorem wake_step_ready_recorded {op : WakeOp} {s t : WakeState}
    (st : WakeStep op s t)
    (h : s.ready = true → s.armed = true ∨ s.waiterPhase = some .taken)
    : t.ready = true → t.armed = true ∨ t.waiterPhase = some .taken := by
  cases st <;> simp_all [WakeState.waiterPhase]

private theorem wake_step_strictNoFallback {op : WakeOp} {s t : WakeState}
    (st : WakeStep op s t) (h : s.StrictNoFallback) : t.StrictNoFallback := by
  cases st <;> simp_all [WakeState.StrictNoFallback]

theorem wake_step_inv {op : WakeOp} {s t : WakeState} (st : WakeStep op s t)
    (h : WakeInv s) : WakeInv t := by
  refine ⟨wake_step_noLostWake st h.noLostWake, ?_, ?_⟩
  · exact wake_step_ready_recorded st h.ready_recorded
  · exact wake_step_strictNoFallback st h.strictNoFallback

inductive WakeReachable : WakeState → Prop where
  | init : WakeReachable wakeInitial
  | step {op : WakeOp} {s t : WakeState} :
      WakeReachable s → WakeStep op s t → WakeReachable t

theorem wake_reachable_inv {s : WakeState} (h : WakeReachable s) : WakeInv s := by
  induction h with
  | init => exact wakeInitial_inv
  | step _ st ih => exact wake_step_inv st ih

/-- **No lost wake** for every reachable state. -/
theorem wake_no_lost_wake {s : WakeState} (h : WakeReachable s) : s.NoLostWake :=
  (wake_reachable_inv h).noLostWake

/-- A wake hint never commits or clears the condition. -/
theorem wake_hint_preserves_ready {s t : WakeState} {accepted : Bool}
    (h : WakeStep (.wakeOwner accepted) s t) : t.ready = s.ready := by
  cases h <;> rfl

theorem wake_shared_preserves_ready {s t : WakeState}
    (h : WakeStep .wakeShared s t) : t.ready = s.ready := by
  cases h <;> rfl

/-- Positive witness: an owner-targeted waiter registers, parks, is woken by the commit, and
consumes the committed item; the wake is targeted. -/
theorem wake_targeted_witness :
    ∃ s : WakeState,
      WakeReachable s ∧ s.ready = false ∧ s.taken = 1 ∧ s.targetedWakes = 1 ∧
        s.fallbackWakes = 0 := by
  let s0 := wakeInitial
  let s1 : WakeState :=
    { s0 with waiter := some { phase := .preparing, owner := some 7 } }
  let s2 : WakeState :=
    { s1 with waiter := some { phase := .parked, owner := some 7 } }
  let s3 : WakeState :=
    { s2 with ready := true
              waiter := some { phase := .taken, owner := some 7 }
              targetedWakes := 1 }
  let s4 : WakeState :=
    { s3 with ready := false
              waiter := some { phase := .done, owner := some 7 }
              taken := 1 }
  let s5 : WakeState := { s4 with waiter := none }
  refine ⟨s5, ?_, by decide, by decide, by decide, by decide⟩
  exact WakeReachable.step (WakeReachable.step (WakeReachable.step
    (WakeReachable.step (WakeReachable.step WakeReachable.init
      (WakeStep.register (by decide)))
      (WakeStep.park (by decide) (by decide)))
      (WakeStep.commitReadyParkedOwner (by decide) (by decide)))
      (WakeStep.takeTaken (by decide) (by decide)))
      (WakeStep.releaseDone (owner := some 7) (by decide))

/-- Positive witness: an owner-targeted wake refusal falls back to the shared route, increments
the refusal counter, and leaves the condition unchanged (a hint transfers nothing). -/
theorem wake_refusal_fallback_witness :
    ∃ s : WakeState,
      WakeReachable s ∧ s.ready = false ∧ s.targetedWakes = 0 ∧
        s.fallbackWakes = 1 ∧ s.refusedOwnerWakes = 1 ∧ s.taken = 0 := by
  let s0 := wakeInitial
  let s1 : WakeState :=
    { s0 with waiter := some { phase := .preparing, owner := some 7 } }
  let s2 : WakeState :=
    { s1 with waiter := some { phase := .parked, owner := some 7 } }
  let s3 : WakeState :=
    { s2 with waiter := some { phase := .taken, owner := some 7 }
              fallbackWakes := 1
              refusedOwnerWakes := 1 }
  refine ⟨s3, ?_, by decide, by decide, by decide, by decide, by decide⟩
  exact WakeReachable.step (WakeReachable.step (WakeReachable.step WakeReachable.init
    (WakeStep.register (by decide)))
    (WakeStep.park (by decide) (by decide)))
    (WakeStep.wakeOwnerRefused (by decide) (by decide))

/-- Positive witness: on a strict owner route, a refused owner push records a refusal, leaves
`fallbackWakes` unchanged and invokes no shared fallback. -/
theorem wake_strict_refusal_witness :
    ∃ s : WakeState,
      WakeReachable s ∧ s.policy = .strict ∧ s.ready = false ∧
        s.targetedWakes = 0 ∧ s.fallbackWakes = 0 ∧
        s.refusedOwnerWakes = 1 ∧ s.taken = 0 := by
  let s0 := wakeInitial
  let s1 : WakeState := { s0 with policy := .strict }
  let s2 : WakeState :=
    { s1 with waiter := some { phase := .preparing, owner := some 7 } }
  let s3 : WakeState :=
    { s2 with waiter := some { phase := .parked, owner := some 7 } }
  let s4 : WakeState :=
    { s3 with waiter := some { phase := .taken, owner := some 7 }
              refusedOwnerWakes := 1 }
  refine ⟨s4, ?_, by decide, by decide, by decide, by decide, by decide, by decide⟩
  have hclean : RoutePolicy.strict = RoutePolicy.strict → s0.fallbackWakes = 0 := by
    intro _; decide
  exact WakeReachable.step (WakeReachable.step (WakeReachable.step (WakeReachable.step
    WakeReachable.init
    (WakeStep.configure (p := .strict) (by decide) hclean))
    (WakeStep.register (by decide)))
    (WakeStep.park (by decide) (by decide)))
    (WakeStep.wakeOwnerRefusedStrict (by decide) (by decide))

/-- A wrong strict-route refusal that also counts a shared fallback. -/
def WakeState.refuseOwnerWithFallback (s : WakeState) : WakeState :=
  match s.waiter with
  | some { phase := .parked, owner := some owner } =>
      { s with waiter := some { phase := .taken, owner := some owner }
               fallbackWakes := s.fallbackWakes + 1
               refusedOwnerWakes := s.refusedOwnerWakes + 1 }
  | _ => s

/-- The strict-no-fallback breaking control: counting a shared fallback on a strict route refusal
violates the strict invariant. -/
theorem strict_refusal_fallback_breaks_strict_inv :
    ∃ s : WakeState,
      WakeInv s ∧ s.policy = .strict ∧
        ¬ (s.refuseOwnerWithFallback).StrictNoFallback := by
  let s : WakeState :=
    { wakeInitial with policy := .strict, waiter := some { phase := .parked, owner := some 7 } }
  refine ⟨s, ?_, by decide, ?_⟩
  · refine ⟨?_, ?_, ?_⟩
    · intro _; simp [s, wakeInitial]
    · intro hr; simp [s, wakeInitial] at hr
    · intro _; simp [s, wakeInitial]
  · intro h
    have hp : (s.refuseOwnerWithFallback).policy = .strict := rfl
    have hz : (s.refuseOwnerWithFallback).fallbackWakes = 0 := h hp
    have hf : (s.refuseOwnerWithFallback).fallbackWakes = 1 := by
      simp [s, wakeInitial, WakeState.refuseOwnerWithFallback]
    rw [hf] at hz
    cases hz

/-- Positive witness: an ownerless waiter wakes through the shared fallback. -/
theorem wake_ownerless_fallback_witness :
    ∃ s : WakeState,
      WakeReachable s ∧ s.fallbackWakes = 1 ∧ s.targetedWakes = 0 := by
  let s0 := wakeInitial
  let s1 : WakeState :=
    { s0 with waiter := some { phase := .preparing, owner := none } }
  let s2 : WakeState :=
    { s1 with waiter := some { phase := .parked, owner := none } }
  let s3 : WakeState :=
    { s2 with waiter := some { phase := .taken, owner := none }
              fallbackWakes := 1 }
  refine ⟨s3, ?_, by decide, by decide⟩
  exact WakeReachable.step (WakeReachable.step (WakeReachable.step WakeReachable.init
    (WakeStep.register (by decide)))
    (WakeStep.park (by decide) (by decide)))
    (WakeStep.wakeShared (by decide) (by decide))

/-- A plausible park that ignores the committed condition destroys the no-lost-wake invariant. -/
def WakeState.parkIgnoringReady (s : WakeState) : WakeState :=
  match s.waiter with
  | some w => { s with waiter := some { w with phase := .parked } }
  | none => { s with waiter := some { phase := .parked, owner := none } }

theorem park_ignoring_ready_breaks_no_lost_wake :
    ∃ s : WakeState, WakeInv s ∧ ¬ (s.parkIgnoringReady).NoLostWake := by
  let s : WakeState := { wakeInitial with ready := true, armed := true }
  refine ⟨s, ?_, ?_⟩
  · refine ⟨?_, ?_, ?_⟩
    · intro hp; simp [s, wakeInitial, WakeState.waiterPhase] at hp
    · intro _; exact Or.inl rfl
    · intro _; simp [s, wakeInitial]
  · intro h
    have hparked : (s.parkIgnoringReady).waiterPhase = some .parked := by
      simp [s, wakeInitial, WakeState.parkIgnoringReady, WakeState.waiterPhase]
    have hready : (s.parkIgnoringReady).ready = true := rfl
    have hne := h hparked
    simp [hready] at hne

/-- The park transition really refuses while the condition is committed. -/
theorem park_requires_not_ready {s t : WakeState} (h : WakeStep .park s t) :
    s.ready = false := by
  cases h with
  | park _ notReady => exact notReady

/-! ## Bounded primitives: queue/channel, semaphore, mutex -/

/-- Uniform offer outcome vocabulary. -/
inductive OfferOutcome where
  /-- The item entered the queue or mailbox. -/
  | accepted
  /-- Bounded capacity refused the offer (backpressure). -/
  | full
  /-- The primitive is closed and refuses new offers. -/
  | closed
deriving DecidableEq, Repr

/-- Uniform take outcome vocabulary. -/
inductive TakeOutcome where
  /-- One item was returned. -/
  | item
  /-- The open primitive is empty and the caller may park. -/
  | empty
  /-- The primitive is closed and drained. -/
  | closed
deriving DecidableEq, Repr

/-- Bounded queue/channel accounting. -/
structure QueueState where
  capacity : Nat := 4
  length : Nat := 0
  closed : Bool := false
  accepted : Nat := 0
  fullRefusals : Nat := 0
  closedRefusals : Nat := 0
  drained : Nat := 0
deriving DecidableEq, Repr

def queueInitial : QueueState := {}

/-- Non-blocking offer: accepted while open and below capacity, `.full` backpressure at capacity,
`.closed` after close. -/
def QueueState.offer (q : QueueState) : QueueState × OfferOutcome :=
  if q.closed then
    ({ q with closedRefusals := q.closedRefusals + 1 }, .closed)
  else if q.capacity ≤ q.length then
    ({ q with fullRefusals := q.fullRefusals + 1 }, .full)
  else
    ({ q with length := q.length + 1, accepted := q.accepted + 1 }, .accepted)

/-- Non-blocking take: buffered items drain even after close; `.closed` only once closed and
drained; `.empty` while open and empty. -/
def QueueState.take (q : QueueState) : QueueState × TakeOutcome :=
  if 0 < q.length then
    ({ q with length := q.length - 1, drained := q.drained + 1 }, .item)
  else if q.closed then (q, .closed)
  else (q, .empty)

/-- Close is idempotent and preserves buffered items for draining. -/
def QueueState.close (q : QueueState) : QueueState :=
  { q with closed := true }

structure QueueInv (q : QueueState) : Prop where
  capacity_pos : 0 < q.capacity
  bounded : q.length ≤ q.capacity
  conservation : q.length + q.drained = q.accepted

theorem queueInitial_inv : QueueInv queueInitial := by
  refine ⟨?_, ?_, ?_⟩ <;> decide

private theorem queue_offer_inv (q : QueueState) (h : QueueInv q) :
    QueueInv (q.offer).1 := by
  have hcap := h.capacity_pos
  have hb := h.bounded
  have hcons := h.conservation
  unfold QueueState.offer
  by_cases hc : q.closed
  · simp only [hc, ite_true]
    exact ⟨hcap, hb, hcons⟩
  · simp only [hc, ite_false, Bool.false_eq_true]
    by_cases hfull : q.capacity ≤ q.length
    · simp only [hfull, ite_true]
      exact ⟨hcap, hb, hcons⟩
    · simp only [hfull, ite_false]
      refine ⟨hcap, ?_, ?_⟩
      · dsimp only; omega
      · dsimp only; omega

private theorem queue_take_inv (q : QueueState) (h : QueueInv q) :
    QueueInv (q.take).1 := by
  have hcap := h.capacity_pos
  have hb := h.bounded
  have hcons := h.conservation
  unfold QueueState.take
  by_cases hpos : 0 < q.length
  · simp only [hpos, ite_true]
    refine ⟨hcap, ?_, ?_⟩
    · dsimp only; omega
    · dsimp only; omega
  · simp only [hpos, ite_false]
    by_cases hc : q.closed
    · simp only [hc, ite_true]
      exact ⟨hcap, hb, hcons⟩
    · simp only [hc]
      exact ⟨hcap, hb, hcons⟩

private theorem queue_close_inv (q : QueueState) (h : QueueInv q) :
    QueueInv q.close := by
  refine ⟨h.capacity_pos, h.bounded, h.conservation⟩

inductive QueueReachable : QueueState → Prop where
  | init : QueueReachable queueInitial
  | offer {q : QueueState} : QueueReachable q → QueueReachable (q.offer).1
  | take {q : QueueState} : QueueReachable q → QueueReachable (q.take).1
  | close {q : QueueState} : QueueReachable q → QueueReachable q.close

theorem queue_reachable_inv {q : QueueState} (h : QueueReachable q) : QueueInv q := by
  induction h with
  | init => exact queueInitial_inv
  | offer _ ih => exact queue_offer_inv _ ih
  | take _ ih => exact queue_take_inv _ ih
  | close _ ih => exact queue_close_inv _ ih

/-- A closed queue refuses new offers and keeps buffered items drainable. -/
theorem queue_closed_refuses_offer (q : QueueState) (closed : q.closed = true) :
    (q.offer).2 = .closed ∧ (q.offer).1.length = q.length := by
  unfold QueueState.offer
  simp [closed]

theorem queue_buffered_values_drain_after_close (q : QueueState)
    (buffered : 0 < q.length) :
    (q.close.take).2 = .item ∧ (q.close.take).1.length = q.length - 1 := by
  unfold QueueState.close QueueState.take
  simp [buffered]

theorem queue_full_refuses (q : QueueState) (closed : q.closed = false)
    (full : q.capacity ≤ q.length) :
    (q.offer).2 = .full ∧ (q.offer).1.length = q.length := by
  unfold QueueState.offer
  simp [closed, full]

/-- Positive witness: fill a queue to capacity, refuse the overflow, drain it, and close it. -/
theorem queue_witness :
    ∃ q : QueueState,
      QueueReachable q ∧ q.length = 0 ∧ q.closed = true ∧ q.accepted = 4 ∧
        q.drained = 4 ∧ q.fullRefusals = 1 := by
  let q0 := queueInitial
  let q1 := (q0.offer).1
  let q2 := (q1.offer).1
  let q3 := (q2.offer).1
  let q4 := (q3.offer).1
  let q5 := (q4.offer).1
  let q6 := (q5.take).1
  let q7 := (q6.take).1
  let q8 := (q7.take).1
  let q9 := (q8.take).1
  let q10 := q9.close
  refine ⟨q10, ?_, by decide, by decide, by decide, by decide, by decide⟩
  exact QueueReachable.close (QueueReachable.take (QueueReachable.take
    (QueueReachable.take (QueueReachable.take (QueueReachable.offer
    (QueueReachable.offer (QueueReachable.offer (QueueReachable.offer
    (QueueReachable.offer QueueReachable.init)))))))))

/-- Semaphore/mutex available-permit accounting. A mutex is the special case with one initial
permit. Only the available permit count is stored (plus counters): there is no held count and no
owner check, and release increments the available permit count unconditionally. -/
structure SemState where
  /-- Initial permit count. -/
  initialPermits : Nat
  /-- Currently available permits. -/
  permits : Nat := 0
  /-- Total acquisitions. -/
  acquired : Nat := 0
  /-- Total release calls. -/
  released : Nat := 0
  /-- Acquisitions refused because no permit was available. -/
  blocked : Nat := 0
deriving DecidableEq, Repr

def SemState.initial (n : Nat) : SemState := { initialPermits := n, permits := n }

/-- Non-blocking acquire: succeeds while an available permit is positive, otherwise reports
`false` and records the block without changing `permits`. -/
def SemState.acquire (s : SemState) : SemState × Bool :=
  if 0 < s.permits then
    ({ s with permits := s.permits - 1, acquired := s.acquired + 1 }, true)
  else
    ({ s with blocked := s.blocked + 1 }, false)

/-- Release: increments the available permit count unconditionally while the primitive is live.
An unmatched release is undetected and is not refused; no held count or owner check exists. -/
def SemState.release (s : SemState) : SemState :=
  { s with permits := s.permits + 1, released := s.released + 1 }

structure SemInv (s : SemState) : Prop where
  conservation : s.permits + s.acquired = s.initialPermits + s.released

theorem semInitial_inv (n : Nat) : SemInv (SemState.initial n) := by
  refine ⟨?_⟩
  simp [SemState.initial]

private theorem sem_acquire_inv (s : SemState) (h : SemInv s) :
    SemInv (s.acquire).1 := by
  have hcons := h.conservation
  unfold SemState.acquire
  by_cases hpos : 0 < s.permits
  · simp only [hpos, ite_true]
    refine ⟨?_⟩
    dsimp only
    omega
  · simp only [hpos, ite_false]
    exact ⟨hcons⟩

private theorem sem_release_inv (s : SemState) (h : SemInv s) :
    SemInv s.release := by
  have hcons := h.conservation
  unfold SemState.release
  refine ⟨?_⟩
  dsimp only
  omega

inductive SemReachable : SemState → Prop where
  | init (n : Nat) : SemReachable (SemState.initial n)
  | acquire {s : SemState} : SemReachable s → SemReachable (s.acquire).1
  | release {s : SemState} : SemReachable s → SemReachable s.release

theorem sem_reachable_inv {s : SemState} (h : SemReachable s) : SemInv s := by
  induction h with
  | init n => exact semInitial_inv n
  | acquire _ ih => exact sem_acquire_inv _ ih
  | release _ ih => exact sem_release_inv _ ih

/-- Outstanding acquisitions claimed by the caller under matched acquire/release discipline:
`acquired - released`. -/
def SemState.outstanding (s : SemState) : Nat := s.acquired - s.released

/-- Under matched caller acquire/release discipline (`released ≤ acquired`, a documented caller
obligation rather than a primitive check), a one-permit mutex holds at most one outstanding
acquisition and at most one available permit; an unmatched release is undetected and can exceed
the initial permit count. -/
theorem mutex_at_most_one_holder {s : SemState}
    (h : SemReachable s) (one : s.initialPermits = 1)
    (matched : s.released ≤ s.acquired) :
    s.outstanding ≤ 1 ∧ s.permits ≤ 1 := by
  have hcons := (sem_reachable_inv h).conservation
  unfold SemState.outstanding
  omega

/-- Positive witness: acquire and release one permit of a one-permit mutex. -/
theorem sem_mutex_witness :
    ∃ s : SemState,
      SemReachable s ∧ s.permits = 1 ∧ s.acquired = 1 ∧ s.released = 1 ∧
        s.blocked = 0 := by
  let s0 : SemState := SemState.initial 1
  let s1 : SemState := { s0 with permits := 0, acquired := 1 }
  let s2 : SemState := { s1 with permits := 1, released := 1 }
  refine ⟨s2, ?_, by decide, by decide, by decide, by decide⟩
  exact SemReachable.release (SemReachable.acquire (SemReachable.init 1))

/-- Positive witness: an unmatched release on a fresh one-permit mutex is not refused; it
increments the available permit count from 1 to 2. -/
theorem sem_unmatched_release_witness :
    ∃ s : SemState,
      SemReachable s ∧ s.permits = 2 ∧ s.acquired = 0 ∧ s.released = 1 ∧
        s.blocked = 0 := by
  let s0 : SemState := SemState.initial 1
  let s1 : SemState := s0.release
  refine ⟨s1, ?_, by decide, by decide, by decide, by decide⟩
  exact SemReachable.release (SemReachable.init 1)

/-! ## Close, drain, backpressure, refusal and result vocabulary -/

/-- Uniform close/drain phase: `open` admits, `closing` refuses new offers while accepted items
drain, and `closed` is terminal after settlement. -/
inductive ClosePhase where
  | open
  | closing
  | closed
deriving DecidableEq, Repr

def ClosePhase.rank : ClosePhase → Nat
  | .open => 0
  | .closing => 1
  | .closed => 2

def ClosePhase.le (a b : ClosePhase) : Prop := a.rank ≤ b.rank

/-- Uniform refusal class. Sticky refusals stay refused on retry; recoverable refusals permit a
later retry of the same operation once state changes. -/
inductive RefusalClass where
  /-- Bounded capacity is currently full: recoverable after a take. -/
  | backpressure
  /-- The primitive is closed: sticky for new offers. -/
  | closed
  /-- A non-blocking operation would wait: recoverable. -/
  | wouldBlock
  /-- A transient busy state: recoverable. -/
  | busy
  /-- A refused request shape: recoverable with a corrected request. -/
  | invalid
  /-- An unrecoverable resource or allocation failure: sticky. -/
  | unrecoverable
deriving DecidableEq, Repr

@[expose] def RefusalClass.isSticky : RefusalClass → Bool
  | .backpressure => false
  | .closed => true
  | .wouldBlock => false
  | .busy => false
  | .invalid => false
  | .unrecoverable => true

@[expose] def RefusalClass.isRecoverable (r : RefusalClass) : Bool := !r.isSticky

/-- Uniform operation outcome. -/
inductive Outcome (α : Type) where
  | ok (value : α)
  | refused (reason : RefusalClass)
deriving DecidableEq, Repr

/-- Drain/settlement result vocabulary shared by close-capable primitives. Accepted work still
pending under `closing` maps to `blocked`, not to a separate public pending result. -/
inductive DrainResult where
  /-- All accepted work has drained and the primitive is closed. -/
  | settled
  /-- The primitive is open and was never closed. -/
  | notSealed
  /-- A participant or dependency blocks settlement, including accepted work still pending under
  `closing`. -/
  | blocked
deriving DecidableEq, Repr

/-- A close-capable mailbox lifecycle: close refuses new offers, accepted items drain while
closing, and settlement moves to the terminal closed phase only when the buffer is empty. -/
structure MailboxState where
  phase : ClosePhase := .open
  buffered : Nat := 0
  accepted : Nat := 0
  delivered : Nat := 0
  closedRefusals : Nat := 0
  settled : Nat := 0
deriving DecidableEq, Repr

def mailboxInitial : MailboxState := {}

/-- Offer: only accepted while open; closing and closed both refuse with `.closed`. -/
def MailboxState.offer (m : MailboxState) : MailboxState × OfferOutcome :=
  if m.phase = .open then
    ({ m with buffered := m.buffered + 1, accepted := m.accepted + 1 }, .accepted)
  else
    ({ m with closedRefusals := m.closedRefusals + 1 }, .closed)

/-- Take: accepted items drain while closing, and `.closed` is reported only after the buffer is
empty in the closing/closed phase. -/
def MailboxState.take (m : MailboxState) : MailboxState × TakeOutcome :=
  if 0 < m.buffered then
    ({ m with buffered := m.buffered - 1, delivered := m.delivered + 1 }, .item)
  else if m.phase = .closed then (m, .closed)
  else (m, .empty)

/-- Close: open -> closing, idempotent from closing or closed. -/
def MailboxState.close (m : MailboxState) : MailboxState :=
  if m.phase = .open then { m with phase := .closing } else m

/-- Settle: `closing` with an empty buffer becomes terminal `closed`; another close is required
only in the lingering `closing` state. Open is `notSealed`; closing with accepted items still
pending maps to `blocked`, keeping the primitive in `closing`. -/
def MailboxState.settle (m : MailboxState) : MailboxState × DrainResult :=
  if m.phase = .open then (m, .notSealed)
  else if m.phase = .closing then
    if m.buffered = 0 then
      ({ m with phase := .closed, settled := m.settled + 1 }, .settled)
    else (m, .blocked)
  else (m, .settled)

structure MailboxInv (m : MailboxState) : Prop where
  conservation : m.buffered + m.delivered = m.accepted
  closed_empty : m.phase = .closed → m.buffered = 0
  never_reopens : m.phase ≠ .open ∨ m.settled = 0

theorem mailboxInitial_inv : MailboxInv mailboxInitial := by
  refine ⟨?_, ?_, ?_⟩ <;> decide

private theorem mailbox_offer_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv (m.offer).1 := by
  have hcons := h.conservation
  have hcl := h.closed_empty
  have hnev := h.never_reopens
  unfold MailboxState.offer
  by_cases ho : m.phase = .open
  · simp only [ho, ite_true]
    refine ⟨?_, ?_, ?_⟩
    · dsimp only; omega
    · intro hc; simp at hc
    · have hs := hnev
      simp [ho] at hs
      exact Or.inr hs
  · simp only [ho, ite_false]
    exact ⟨hcons, hcl, hnev⟩

private theorem mailbox_take_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv (m.take).1 := by
  have hcons := h.conservation
  have hcl := h.closed_empty
  have hnev := h.never_reopens
  unfold MailboxState.take
  by_cases hpos : 0 < m.buffered
  · simp only [hpos, ite_true]
    refine ⟨?_, ?_, ?_⟩
    · dsimp only; omega
    · intro hc
      have hphase : m.phase = .closed := by simpa using hc
      have hzero := hcl hphase
      omega
    · exact hnev
  · simp only [hpos, ite_false]
    by_cases hphase : m.phase = .closed
    · simp only [hphase, ite_true]
      exact ⟨hcons, hcl, hnev⟩
    · simp only [hphase, ite_false]
      exact ⟨hcons, hcl, hnev⟩

private theorem mailbox_close_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv m.close := by
  unfold MailboxState.close
  by_cases ho : m.phase = .open
  · simp only [ho, ite_true]
    refine ⟨h.conservation, ?_, ?_⟩
    · intro hc; simp at hc
    · exact Or.inl (by simp)
  · simp only [ho, ite_false]
    exact h

private theorem mailbox_settle_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv (m.settle).1 := by
  unfold MailboxState.settle
  by_cases ho : m.phase = .open
  · rw [ite_eq_left ho]; exact h
  · rw [ite_eq_right ho]
    by_cases hcl : m.phase = .closing
    · rw [ite_eq_left hcl]
      by_cases hz : m.buffered = 0
      · rw [ite_eq_left hz]
        refine ⟨?_, ?_, ?_⟩
        · dsimp only; exact h.conservation
        · intro _; dsimp only; exact hz
        · dsimp only; exact Or.inl (by decide)
      · rw [ite_eq_right hz]
        exact h
    · rw [ite_eq_right hcl]
      exact h

inductive MailboxReachable : MailboxState → Prop where
  | init : MailboxReachable mailboxInitial
  | offer {m : MailboxState} : MailboxReachable m → MailboxReachable (m.offer).1
  | take {m : MailboxState} : MailboxReachable m → MailboxReachable (m.take).1
  | close {m : MailboxState} : MailboxReachable m → MailboxReachable m.close
  | settle {m : MailboxState} : MailboxReachable m → MailboxReachable (m.settle).1

theorem mailbox_reachable_inv {m : MailboxState} (h : MailboxReachable m) : MailboxInv m := by
  induction h with
  | init => exact mailboxInitial_inv
  | offer _ ih => exact mailbox_offer_inv _ ih
  | take _ ih => exact mailbox_take_inv _ ih
  | close _ ih => exact mailbox_close_inv _ ih
  | settle _ ih => exact mailbox_settle_inv _ ih

theorem close_phase_monotone {a b : ClosePhase} (step : a.rank ≤ b.rank) :
    a.le b := step

/-- A closing or closed mailbox refuses offers; close preserves buffered items. -/
theorem mailbox_close_refuses_offer (m : MailboxState) (closing : m.phase ≠ .open) :
    (m.offer).2 = .closed := by
  unfold MailboxState.offer
  simp [closing]

theorem mailbox_close_idempotent (m : MailboxState) :
    m.close.close = m.close := by
  unfold MailboxState.close
  by_cases ho : m.phase = .open
  · simp [ho]
  · simp [ho]

/-- Positive witness: settling a closing mailbox with a buffered item reports `blocked` and keeps
the primitive closing, not a separate pending result. -/
theorem mailbox_closing_blocked_witness :
    ∃ m : MailboxState,
      MailboxReachable m ∧ m.phase = .closing ∧ m.buffered = 1 ∧
        m.settle.2 = .blocked ∧ m.settle.1.phase = .closing := by
  let m0 := mailboxInitial
  let m1 := m0.offer.1
  let m2 := m1.close
  refine ⟨m2, ?_, by decide, by decide, by decide, by decide⟩
  exact MailboxReachable.close (MailboxReachable.offer MailboxReachable.init)

/-- Positive witness: close while an item is buffered keeps it pending and takeable; after the
item drains, settle reports `settled` and the phase is terminal `closed`. -/
theorem mailbox_drain_witness :
    ∃ m : MailboxState,
      MailboxReachable m ∧ m.phase = .closed ∧ m.buffered = 0 ∧
        m.accepted = 1 ∧ m.delivered = 1 ∧ m.settled = 1 := by
  let m0 := mailboxInitial
  let m1 : MailboxState := { m0 with buffered := 1, accepted := 1 }
  let m2 : MailboxState := m1.close
  let m3 : MailboxState := { m2 with buffered := 0, delivered := 1 }
  let m4 : MailboxState := { m3 with phase := .closed, settled := 1 }
  refine ⟨m4, ?_, by decide, by decide, by decide, by decide, by decide⟩
  exact MailboxReachable.settle (MailboxReachable.take (MailboxReachable.close
    (MailboxReachable.offer MailboxReachable.init)))

/-- Refusal classification facts: `closed` and `unrecoverable` are sticky; backpressure is
recoverable. -/
theorem closed_sticky : RefusalClass.closed.isSticky = true := rfl
theorem unrecoverable_sticky : RefusalClass.unrecoverable.isSticky = true := rfl
theorem backpressure_recoverable : RefusalClass.backpressure.isRecoverable = true := rfl

/-- Joint outcome classification: a full offer is recoverable backpressure and a closed offer is
sticky closed. -/
def OfferOutcome.refusal? : OfferOutcome → Option RefusalClass
  | .accepted => none
  | .full => some .backpressure
  | .closed => some .closed

theorem offer_refusal_classification :
    OfferOutcome.full.refusal? = some .backpressure ∧
      OfferOutcome.closed.refusal? = some .closed ∧
      OfferOutcome.accepted.refusal? = none := by
  decide

/-! ## Callback/threading boundaries and no-allocation fast paths -/

/-- Where Lean code may run relative to native locks and threads. -/
inductive Boundary where
  /-- A carrier step on its owner thread. -/
  | carrierStep
  /-- The owner lane. -/
  | ownerLane
  /-- A foreign or external thread. -/
  | foreignThread
  /-- The shared fallback route. -/
  | sharedRoute
  /-- A shell finalizer at quiescence. -/
  | finalizer
  /-- A short native lock section. -/
  | nativeLockSection
deriving DecidableEq, Repr

/-- Operational expectations of one operation at the callback/threading boundary. `ownershipWork`
records the allowed one-time `lean_mark_mt`/`lean_inc` ownership work on an accepted borrowed
payload, which is not an allocation; the fast path forbids a mutex, Lean allocation, control
cells, drop and Lean-level invocation. -/
structure OperationSpec where
  boundary : Boundary := .carrierStep
  takesNativeLock : Bool := false
  allocates : Bool := false
  dropsReference : Bool := false
  createsControlCell : Bool := false
  invokesLean : Bool := false
  runsWhileNativeLockHeld : Bool := false
  ownershipWork : Bool := false
deriving DecidableEq, Repr

def OperationSpec.NativeLockSafe (s : OperationSpec) : Prop :=
  s.runsWhileNativeLockHeld = true →
    s.invokesLean = false ∧ s.allocates = false ∧ s.dropsReference = false

def OperationSpec.FastPath (s : OperationSpec) : Prop :=
  s.takesNativeLock = false ∧ s.allocates = false ∧
    s.dropsReference = false ∧ s.createsControlCell = false

/-- The SPSC fast-path offer: no mutex, no allocation, no drop, no control cell, no Lean
invocation; the accepted borrowed payload's one-time mark/inc is ownership work, not allocation. -/
def spscOfferFast : OperationSpec :=
  { boundary := .ownerLane, takesNativeLock := false, allocates := false,
    dropsReference := false, createsControlCell := false, invokesLean := false,
    runsWhileNativeLockHeld := false, ownershipWork := true }

/-- The SPSC fast-path take: no mutex, no allocation, no drop, no control cell, no Lean
invocation. -/
def spscTakeFast : OperationSpec :=
  { boundary := .ownerLane, takesNativeLock := false, allocates := false,
    dropsReference := false, createsControlCell := false, invokesLean := false,
    runsWhileNativeLockHeld := false, ownershipWork := true }

/-- The MPSC coordinator's short native lock section: takes the coordinator lock and may call
native slot helpers, but performs no allocation, no reference drop and no Lean work while
holding it. -/
def mpscCoordinatorLocked : OperationSpec :=
  { boundary := .nativeLockSection, takesNativeLock := true, allocates := false,
    dropsReference := false, createsControlCell := false, invokesLean := false,
    runsWhileNativeLockHeld := true, ownershipWork := false }

/-- A plausible but wrong operation that invokes Lean (for example drops a reference or allocates)
while holding a native lock. -/
def badLockedLean : OperationSpec :=
  { boundary := .nativeLockSection, takesNativeLock := true, allocates := true,
    dropsReference := true, createsControlCell := true, invokesLean := true,
    runsWhileNativeLockHeld := true, ownershipWork := false }

theorem fast_paths_take_no_lock_no_alloc :
    spscOfferFast.FastPath ∧ spscTakeFast.FastPath := by
  constructor <;> exact ⟨rfl, rfl, rfl, rfl⟩

/-- The SPSC fast path's allowed ownership work is not an allocation. -/
theorem spsc_fast_path_ownership_work_not_allocation :
    spscOfferFast.FastPath ∧ spscOfferFast.ownershipWork = true ∧
      spscOfferFast.allocates = false := by
  exact ⟨⟨rfl, rfl, rfl, rfl⟩, rfl, rfl⟩

theorem mpsc_coordinator_safe : mpscCoordinatorLocked.NativeLockSafe := by
  intro _; exact ⟨rfl, rfl, rfl⟩

theorem bad_locked_lean_violates : ¬ badLockedLean.NativeLockSafe := by
  intro h
  have hinv : badLockedLean.invokesLean = false := (h rfl).1
  simp [badLockedLean] at hinv

/-- A small threading protocol model: a thread holding the native lock must not invoke Lean. -/
structure ThreadingState where
  holdingNativeLock : Bool := false
  leanCalls : Nat := 0
  underLockLeanCalls : Nat := 0
  allocations : Nat := 0
deriving DecidableEq, Repr

def threadingInitial : ThreadingState := {}

inductive ThreadOp where
  | enterLock
  | exitLock
  | invokeLean
  | allocate
deriving DecidableEq, Repr

inductive ThreadStep : ThreadOp → ThreadingState → ThreadingState → Prop where
  | enterLock {s : ThreadingState} (free : s.holdingNativeLock = false) :
      ThreadStep .enterLock s { s with holdingNativeLock := true }
  | exitLock {s : ThreadingState} (held : s.holdingNativeLock = true) :
      ThreadStep .exitLock s { s with holdingNativeLock := false }
  | invokeLean {s : ThreadingState} (free : s.holdingNativeLock = false) :
      ThreadStep .invokeLean s { s with leanCalls := s.leanCalls + 1 }
  | allocate {s : ThreadingState} :
      ThreadStep .allocate s { s with allocations := s.allocations + 1 }

structure ThreadingInv (s : ThreadingState) : Prop where
  noLeanUnderLock : s.underLockLeanCalls = 0

theorem threadingInitial_inv : ThreadingInv threadingInitial := by
  exact ⟨rfl⟩

theorem thread_step_inv {op : ThreadOp} {s t : ThreadingState}
    (st : ThreadStep op s t) (h : ThreadingInv s) : ThreadingInv t := by
  cases st with
  | enterLock _ => exact ⟨h.noLeanUnderLock⟩
  | exitLock _ => exact ⟨h.noLeanUnderLock⟩
  | invokeLean _ => exact ⟨h.noLeanUnderLock⟩
  | allocate => exact ⟨h.noLeanUnderLock⟩

inductive ThreadReachable : ThreadingState → Prop where
  | init : ThreadReachable threadingInitial
  | step {op : ThreadOp} {s t : ThreadingState} :
      ThreadReachable s → ThreadStep op s t → ThreadReachable t

theorem thread_reachable_inv {s : ThreadingState}
    (h : ThreadReachable s) : ThreadingInv s := by
  induction h with
  | init => exact threadingInitial_inv
  | step _ st ih => exact thread_step_inv st ih

theorem no_lean_under_native_lock {s : ThreadingState}
    (h : ThreadReachable s) : s.underLockLeanCalls = 0 :=
  (thread_reachable_inv h).noLeanUnderLock

/-- Invoking Lean while the native lock is held has no transition. -/
theorem invoke_lean_under_lock_refused (s t : ThreadingState)
    (held : s.holdingNativeLock = true) : ¬ ThreadStep .invokeLean s t := by
  intro h
  cases h with
  | invokeLean free => rw [held] at free; cases free

/-- A hypothetical call that invokes Lean under the held lock breaks the threading invariant. -/
def ThreadingState.invokeUnderLock (s : ThreadingState) : ThreadingState :=
  { s with underLockLeanCalls := s.underLockLeanCalls + 1 }

theorem invokeUnderLock_breaks_invariant :
    ∃ s : ThreadingState, ThreadingInv s ∧ ¬ ThreadingInv s.invokeUnderLock := by
  refine ⟨threadingInitial, threadingInitial_inv, ?_⟩
  intro h
  have hzero : (threadingInitial.invokeUnderLock).underLockLeanCalls = 0 := h.noLeanUnderLock
  simp [threadingInitial, ThreadingState.invokeUnderLock] at hzero

/-! ## Backend-neutral event-loop and I/O capability seam -/

/-- Abstract capability operations of the event-loop/I/O seam. The seam is backend-neutral: it
names only capabilities and the abstract carrier types below, with no adapter type. -/
structure CapabilitySeam
    (Loop Handle Token Listener Stream Bytes : Type) where
  /-- Register readiness interest for a handle; the completion carries the token. -/
  readinessRegister : Loop → Handle → Token → Outcome Unit
  /-- Withdraw a readiness registration before close; a refusal is reported. -/
  readinessCancel : Loop → Handle → Token → Outcome Unit
  /-- Cancel one submitted request by token. -/
  cancel : Loop → Token → Outcome Unit
  /-- Close a handle: refuses new submissions and settles or refuses pending work. -/
  closeHandle : Loop → Handle → Outcome Unit
  /-- Arm a timer for a token; a duration is in abstract clock units. -/
  timerArm : Loop → Nat → Token → Outcome Unit
  /-- Cancel an armed timer. -/
  timerCancel : Loop → Token → Outcome Unit
  /-- Read the backend clock; it is monotone but not a scheduler. -/
  clockNow : Loop → Nat
  /-- Wake the loop from another thread. -/
  wakeCrossThread : Loop → Token → Outcome Unit
  /-- Bind a listener to an abstract address. -/
  listenerBind : Loop → Listener → Outcome Unit
  /-- Submit an accept for a listener. -/
  listenerAccept : Loop → Listener → Token → Outcome Stream
  /-- Begin a stream connect. -/
  streamConnect : Loop → Stream → Token → Outcome Unit
  /-- Submit a bounded read into at most `n` bytes. -/
  streamRead : Loop → Stream → Nat → Token → Outcome Bytes
  /-- Submit a write of a byte slice; the result is the accepted prefix length. -/
  streamWrite : Loop → Stream → Bytes → Token → Outcome Nat
  /-- Close a stream; subsequent stream operations are refused. -/
  streamClose : Loop → Stream → Outcome Unit

/-- The closed list of capability operations the seam exposes. -/
inductive CapabilityKind where
  | readinessRegister
  | readinessCancel
  | cancel
  | closeHandle
  | timerArm
  | timerCancel
  | clockNow
  | wakeCrossThread
  | listenerBind
  | listenerAccept
  | streamConnect
  | streamRead
  | streamWrite
  | streamClose
deriving DecidableEq, Repr

def capabilityRegister : List CapabilityKind :=
  [.readinessRegister, .readinessCancel, .cancel, .closeHandle, .timerArm, .timerCancel,
   .clockNow, .wakeCrossThread, .listenerBind, .listenerAccept, .streamConnect,
   .streamRead, .streamWrite, .streamClose]

theorem capabilityRegister_nodup : capabilityRegister.Nodup := by decide

theorem capabilityRegister_complete (c : CapabilityKind) : c ∈ capabilityRegister := by
  cases c <;> decide

/-- Cancellation/close ordering for one submitted handle: close refuses new submissions, pending
requests may be cancelled or completed, and the handle is terminal closed only with no pending
work. -/
inductive IoPhase where
  | open
  | closing
  | closed
deriving DecidableEq, Repr

structure IoHandleState where
  phase : IoPhase := .open
  pending : Nat := 0
  submitted : Nat := 0
  cancelled : Nat := 0
  completed : Nat := 0
  closeCalls : Nat := 0
deriving DecidableEq, Repr

def ioInitial : IoHandleState := {}

/-- Close: if pending work remains the handle becomes `closing`, otherwise `closed`; a second
close while `closing` with pending work or after `closed` is idempotent. -/
def IoHandleState.close (s : IoHandleState) : IoHandleState :=
  if s.phase = .closed then s
  else if s.pending = 0 then
    { s with phase := .closed, closeCalls := s.closeCalls + 1 }
  else if s.phase = .closing then s
  else
    { s with phase := .closing, closeCalls := s.closeCalls + 1 }

inductive IoOp where
  | submit
  | cancel
  | complete
  | close
  | settle
deriving DecidableEq, Repr

inductive IoStep : IoOp → IoHandleState → IoHandleState → Prop where
  | submit {s : IoHandleState} (admit : s.phase = .open) :
      IoStep .submit s
        { s with pending := s.pending + 1, submitted := s.submitted + 1 }
  | cancel {s : IoHandleState} (pending : 0 < s.pending) :
      IoStep .cancel s
        { s with pending := s.pending - 1, cancelled := s.cancelled + 1 }
  | complete {s : IoHandleState} (pending : 0 < s.pending) :
      IoStep .complete s
        { s with pending := s.pending - 1, completed := s.completed + 1 }
  | close (s : IoHandleState) : IoStep .close s s.close
  | settle {s : IoHandleState} (closing : s.phase = .closing) (empty : s.pending = 0) :
      IoStep .settle s { s with phase := .closed }

structure IoInv (s : IoHandleState) : Prop where
  conservation : s.submitted = s.pending + s.cancelled + s.completed
  closed_pending_zero : s.phase = .closed → s.pending = 0

theorem ioInitial_inv : IoInv ioInitial := by
  refine ⟨?_, ?_⟩ <;> decide

theorem io_step_inv {op : IoOp} {s t : IoHandleState} (st : IoStep op s t)
    (h : IoInv s) : IoInv t := by
  have hcons := h.conservation
  have hclosed := h.closed_pending_zero
  cases st with
  | submit admit =>
      refine ⟨?_, ?_⟩
      · dsimp only; omega
      · intro hc; simp [admit] at hc
  | cancel pending =>
      refine ⟨?_, ?_⟩
      · dsimp only; omega
      · intro hc
        have hp := hclosed hc
        omega
  | complete pending =>
      refine ⟨?_, ?_⟩
      · dsimp only; omega
      · intro hc
        have hp := hclosed hc
        omega
  | close s =>
      unfold IoHandleState.close
      by_cases hc : s.phase = .closed
      · rw [ite_eq_left hc]; exact h
      · rw [ite_eq_right hc]
        by_cases hz : s.pending = 0
        · rw [ite_eq_left hz]
          refine ⟨hcons, ?_⟩
          intro _; exact hz
        · rw [ite_eq_right hz]
          by_cases hcl : s.phase = .closing
          · rw [ite_eq_left hcl]; exact h
          · rw [ite_eq_right hcl]
            refine ⟨hcons, ?_⟩
            intro hp
            simp at hp
  | settle closing empty =>
      refine ⟨hcons, ?_⟩
      intro _; exact empty

inductive IoReachable : IoHandleState → Prop where
  | init : IoReachable ioInitial
  | step {op : IoOp} {s t : IoHandleState} :
      IoReachable s → IoStep op s t → IoReachable t

theorem io_reachable_inv {s : IoHandleState} (h : IoReachable s) : IoInv s := by
  induction h with
  | init => exact ioInitial_inv
  | step _ st ih => exact io_step_inv st ih

theorem io_close_idempotent (s : IoHandleState) :
    s.close.close = s.close := by
  unfold IoHandleState.close
  by_cases hc : s.phase = .closed
  · simp [hc]
  · by_cases hz : s.pending = 0
    · simp [hc, hz]
    · by_cases hcl : s.phase = .closing
      · simp [hz, hcl]
      · simp [hc, hz, hcl]

/-- A closed handle refuses new submissions. -/
theorem io_close_refuses_submit (s t : IoHandleState)
    (closed : s.phase = .closed) : ¬ IoStep .submit s t := by
  intro h
  cases h with
  | submit admit => rw [closed] at admit; cases admit

/-- Positive witness: submit, cancel, then close reaches terminal `closed`. -/
theorem io_cancel_close_witness :
    ∃ s : IoHandleState,
      IoReachable s ∧ s.phase = .closed ∧ s.pending = 0 ∧
        s.submitted = 1 ∧ s.cancelled = 1 ∧ s.completed = 0 := by
  let s0 := ioInitial
  let s1 : IoHandleState := { s0 with pending := 1, submitted := 1 }
  let s2 : IoHandleState := { s1 with pending := 0, cancelled := 1 }
  let s3 : IoHandleState := s2.close
  refine ⟨s3, ?_, by decide, by decide, by decide, by decide, by decide⟩
  exact IoReachable.step (IoReachable.step (IoReachable.step
    IoReachable.init
    (IoStep.submit (by decide)))
    (IoStep.cancel (by decide)))
    (IoStep.close s2)

/-- Positive witness: a handle closed while work is pending stays `closing`, refuses a new
submission, and settles to `closed` only after the pending work completes. -/
theorem io_closing_refuses_and_settles_witness :
    ∃ s : IoHandleState,
      IoReachable s ∧ s.phase = .closing ∧ s.pending = 1 ∧
        ¬ (∃ t, IoStep .submit s t) ∧ s.close.phase = .closing := by
  let s0 := ioInitial
  let s1 : IoHandleState := { s0 with pending := 1, submitted := 1 }
  let s2 : IoHandleState := s1.close
  refine ⟨s2, ?_, by decide, by decide, ?_, by decide⟩
  · exact IoReachable.step (IoReachable.step IoReachable.init
      (IoStep.submit (by decide))) (IoStep.close s1)
  · intro h
    rcases h with ⟨t, ht⟩
    cases ht with
    | submit admit => simp [s2, s1, s0, ioInitial, IoHandleState.close] at admit

/-! ## Trusted-base assumptions and refinement obligations -/

/-- The closed register of trusted substrate assumptions. Each constructor names one statement the
lower layer trusts rather than proves: C11 atomics and ordering, pthread mutex/condvar/threads,
Lean runtime reference counting, GC/finalizer quiescence, external classes and the allocator. -/
inductive AssumptionId where
  /-- C11 `_Atomic` load/store ordering: release publication and acquire observation. -/
  | c11AtomicOrdering
  /-- C11 atomic object lifetime: no release/acquire racing destruction of the word itself. -/
  | c11AtomicLifetime
  /-- pthread mutex mutual exclusion and release/acquire handoff. -/
  | pthreadMutex
  /-- pthread condition variables: no memory; wait/notify with state under the mutex. -/
  | pthreadCondvar
  /-- pthread thread creation, join and happens-before at first instruction. -/
  | pthreadThreads
  /-- Lean runtime reference counting atomicity and `lean_inc`/`lean_dec` ownership. -/
  | leanRuntimeRefcount
  /-- Lean `lean_mark_mt`: a non-scalar object is marked before another thread may reach it. -/
  | leanMarkMt
  /-- Lean external-class registration and the empty `foreach` for shell classes. -/
  | leanExternalClass
  /-- Lean runtime allocator failure behavior and GC progress limits. -/
  | leanRuntimeAllocatorGc
  /-- Lean runtime finalizer quiescence: a shell finalizer runs when the last Lean reference is
  gone, at quiescence of the native structures it owns. -/
  | leanRuntimeFinalizer
deriving DecidableEq, Repr

def assumptionRegister : List AssumptionId :=
  [.c11AtomicOrdering, .c11AtomicLifetime, .pthreadMutex, .pthreadCondvar,
   .pthreadThreads, .leanRuntimeRefcount, .leanMarkMt, .leanExternalClass,
   .leanRuntimeAllocatorGc, .leanRuntimeFinalizer]

theorem assumptionRegister_nodup : assumptionRegister.Nodup := by decide

theorem assumptionRegister_complete (a : AssumptionId) : a ∈ assumptionRegister := by
  cases a <;> decide

/-- The closed register of refinement obligations a later cleanroom native layer must discharge.
They are obligations, not claims discharged by this model. -/
inductive ObligationId where
  /-- Refine Lean object ownership, marking, reference counting and destroy/finalizer release. -/
  | objectOwnership
  /-- Refine the atomic publication/ordering and slot-reuse protocol. -/
  | atomicPublication
  /-- Refine waiter phase, park/unpark, targeted wake and no-lost-wake invariants. -/
  | waiterProtocol
  /-- Refine bounded queue/semaphore/mutex accounting and outcomes. -/
  | boundedPrimitives
  /-- Refine the close/drain/backpressure/refusal/result vocabulary. -/
  | closeDrainVocabulary
  /-- Refine callback/threading boundaries and no-allocation fast paths. -/
  | callbackBoundary
  /-- Refine the backend-neutral event-loop/I/O capability seam. -/
  | ioCapabilitySeam
  /-- Keep scheduler policy, cancellation claims, typed outcomes, route selection and lifecycle
  in Lean; the native layer does not take them over. -/
  | leanPolicyBoundary
deriving DecidableEq, Repr

def obligationRegister : List ObligationId :=
  [.objectOwnership, .atomicPublication, .waiterProtocol, .boundedPrimitives,
   .closeDrainVocabulary, .callbackBoundary, .ioCapabilitySeam, .leanPolicyBoundary]

theorem obligationRegister_nodup : obligationRegister.Nodup := by decide

theorem obligationRegister_complete (o : ObligationId) : o ∈ obligationRegister := by
  cases o <;> decide

/-- No refinement obligation is discharged by this abstract protocol model. -/
@[expose] def obligationDischarged : ObligationId → Bool := fun _ => false

theorem no_obligation_discharged (o : ObligationId) :
    obligationDischarged o = false := rfl

/-- The registers are nonempty and carry the required trusted-base and obligation coverage. -/
theorem register_sizes :
    assumptionRegister.length = 10 ∧ obligationRegister.length = 8 := by
  decide

end LeanIn.Model.RuntimeContract

end

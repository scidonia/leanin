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
concrete substrate statements are the categorized assumption register at the bottom of this file
(5 platform guarantees, 4 implementation duties, 3 optional adapter choices); the refinement
obligations are recorded there with specification records (proposition, assumptions, observable
events, responsible layer and the shared trace-refinement criterion) as obligations and are all
marked undischarged.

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

/-- Identity of a payload committed to a ring or stored in a slot. -/
structure PayloadId where
  val : Nat
deriving DecidableEq, Repr

/-- Identity of an owner route on which a waiter is parked or a notice is resolved. -/
structure OwnerId where
  val : Nat
deriving DecidableEq, Repr

/-- Identity of a named external pin authority. -/
structure PinId where
  val : Nat
deriving DecidableEq, Repr

/-- One active named pin authority: acquisition requires a live strong reference, it keeps the
object reachable at zero shell references while active, and it is returned by `unpin` before the
shell can finalize. -/
structure PinAuthority where
  id : PinId
  owner : OwnerId
deriving DecidableEq, Repr

/-- Identity of a registered waiter attempt. -/
structure WaiterId where
  val : Nat
deriving DecidableEq, Repr

/-- Identity of a detached wake notice or batch. -/
structure NoticeId where
  val : Nat
deriving DecidableEq, Repr

/-- A registration/reuse generation. A fresh registration or claim increments it; stale
claimants and stale notices carry an older value and cannot touch the later generation. -/
structure Generation where
  val : Nat
deriving DecidableEq, Repr

/-- Identity of an accepted I/O request. -/
structure RequestId where
  val : Nat
deriving DecidableEq, Repr

/-- Completion token bound to one accepted I/O request. -/
structure TokenId where
  val : Nat
deriving DecidableEq, Repr

/-- Identity of one ownership credit carried by an argument or stored in a ledger. -/
structure CreditId where
  val : Nat
deriving DecidableEq, Repr

/-- Explicit per-argument credit disposition. -/
inductive CreditAction where
  /-- No credit action (not applicable). -/
  | none
  /-- A borrowed acceptance creates one stored credit. -/
  | createStored
  /-- An owned acceptance moves the caller's existing credit to stored publication. -/
  | moveStored
  /-- A refusal returns the credit unchanged to the caller. -/
  | returnToCaller
  /-- A refused owned payload is returned for slot publication. -/
  | returnForSlotPublication
  /-- A payload is stored under one publication credit. -/
  | storeForPublication
  /-- A take moves the stored credit to the caller. -/
  | moveToCaller
  /-- A discard consumes the credit. -/
  | consumeCredit
  /-- A refused owned waiter descriptor is consumed/dropped after unlock. -/
  | dropAfterUnlock
deriving DecidableEq, Repr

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
  /-- Explicit external pins: named authority that keeps a live object reachable at zero shell
  references. Zero references and zero pins is not resurrectable. -/
  pins : Nat := 0
  /-- Active named pin authorities; acquisition is from a live strong reference and return is
  `unpin`, so authority cannot appear at zero references without a strong lifetime. -/
  pinAuthorities : List PinAuthority := []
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
  /-- Acquire a named pin authority from a live strong reference. -/
  | pin (id : PinId) (owner : OwnerId)
  /-- Return a named pin authority along its return path. -/
  | unpin (id : PinId)
  | retain
  | release
  | destroy
  | finalize
deriving DecidableEq, Repr

/-- Remove the first active pin authority carrying `id`, preserving the rest. -/
def removePinAuthority : List PinAuthority → PinId → List PinAuthority
  | [], _ => []
  | a :: as, id => if a.id = id then as else a :: removePinAuthority as id

private theorem removePinAuthority_length_eq {l : List PinAuthority} {id : PinId}
    (found : ∃ a ∈ l, a.id = id) :
    (removePinAuthority l id).length + 1 = l.length := by
  induction l with
  | nil => rcases found with ⟨a, ha, _⟩; cases ha
  | cons x xs ih =>
      by_cases hx : x.id = id
      · simp [removePinAuthority, hx]
      · simp only [List.mem_cons] at found
        rcases found with ⟨a, ha | ha, hid⟩
        · exact absurd (ha ▸ hid) hx
        · simp [removePinAuthority, hx, ih ⟨a, ha, hid⟩]

/-- Guarded object transitions. Mark, payload initialization and publish are refused after
destroy; publish requires both the mark and initialization to have happened first; retain requires
a live object with an owned reference or an active named pin authority (a zero-reference object
cannot be resurrected without authority); pin acquisition requires a live strong reference and a
fresh authority identity; unpin returns the named authority; release requires an owned reference;
destroy is idempotent and finalize requires shell-reference and pin-authority quiescence. -/
inductive ObjStep : ObjOp → ObjState → ObjState → Prop where
  | mark {s : ObjState} (live : s.destroyed = false)
      (authority : 0 < s.refs ∨ 0 < s.pins) :
      ObjStep .mark s { s with marked := true }
  | initPayload {s : ObjState} (live : s.destroyed = false)
      (authority : 0 < s.refs ∨ 0 < s.pins) :
      ObjStep .initPayload s { s with initialized := true }
  | publish {s : ObjState} (live : s.destroyed = false) (fresh : s.published = false)
      (marked : s.marked = true) (initialized : s.initialized = true)
      (authority : 0 < s.refs ∨ 0 < s.pins) :
      ObjStep .publish s { s with published := true }
  | pin {s : ObjState} {id : PinId} {owner : OwnerId}
      (live : s.destroyed = false) (notFinal : s.finalized = false)
      (strong : 0 < s.refs)
      (fresh : ∀ a ∈ s.pinAuthorities, a.id ≠ id) :
      ObjStep (.pin id owner) s
        { s with pins := s.pins + 1
                 pinAuthorities := s.pinAuthorities ++ [{ id := id, owner := owner }] }
  | unpin {s : ObjState} {id : PinId}
      (notFinal : s.finalized = false)
      (found : ∃ a ∈ s.pinAuthorities, a.id = id) :
      ObjStep (.unpin id) s
        { s with pins := s.pins - 1
                 pinAuthorities := removePinAuthority s.pinAuthorities id }
  | retain {s : ObjState} (live : s.destroyed = false) (notFinal : s.finalized = false)
      (authority : 0 < s.refs ∨ 0 < s.pins) :
      ObjStep .retain s { s with refs := s.refs + 1 }
  | release {s : ObjState} (positive : 0 < s.refs) (notFinal : s.finalized = false) :
      ObjStep .release s { s with refs := s.refs - 1 }
  | destroy (s : ObjState) :
      ObjStep .destroy s s.destroy
  | finalize {s : ObjState} (quiescent : s.refs = 0) (quiescentPins : s.pins = 0) :
      ObjStep .finalize s s.finalize

/-- The ownership and residual-release invariant. `destroyed_drops_one` and `live_has_residual`
make the residual-drop accounting exact: a destroyed object has released its residual payload
exactly once, and a live object still holds it with zero drops. -/
structure ObjInv (s : ObjState) : Prop where
  published_marked : s.published = true → s.marked = true ∧ s.initialized = true
  drops_le_one : s.drops ≤ 1
  destroyed_drops_one : s.destroyed = true → s.drops = 1
  destroyed_no_residual : s.destroyed = true → s.residual = false
  live_has_residual : s.destroyed = false → s.residual = true
  undestroyed_drops_zero : s.destroyed = false → s.drops = 0
  finalized_refs_zero : s.finalized = true → s.refs = 0
  finalized_destroyed : s.finalized = true → s.destroyed = true
  pins_count : s.pins = s.pinAuthorities.length
  finalized_pins_zero : s.finalized = true → s.pins = 0

theorem objInitial_inv : ObjInv objInitial := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

private theorem obj_destroy_inv {s : ObjState} (h : ObjInv s) : ObjInv s.destroy := by
  unfold ObjState.destroy
  by_cases hd : s.destroyed = true
  · rw [ite_eq_left hd]; exact h
  · rw [ite_eq_right hd]
    have hd' : s.destroyed = false := by
      cases hx : s.destroyed <;> simp_all
    have hzero : s.drops = 0 := h.undestroyed_drops_zero hd'
    have hres : s.residual = true := h.live_has_residual hd'
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro hp; exact h.published_marked hp
    · simp [hres, hzero]
    · intro _; simp [hres, hzero]
    · intro _; rfl
    · intro h'; cases h'
    · intro h'; cases h'
    · intro hf; exact h.finalized_refs_zero hf
    · intro _; rfl
    · exact h.pins_count
    · intro hf; exact h.finalized_pins_zero hf

private theorem obj_finalize_inv {s : ObjState} (h : ObjInv s) (quiescent : s.refs = 0)
    (quiescentPins : s.pins = 0) : ObjInv s.finalize := by
  unfold ObjState.finalize
  by_cases hf : s.finalized = true
  · rw [ite_eq_left hf]; exact h
  · rw [ite_eq_right hf]
    have hdrop : s.drops + (if s.residual = true then 1 else 0) = 1 := by
      by_cases hd : s.destroyed = true
      · have hres : s.residual = false := h.destroyed_no_residual hd
        have hdrops : s.drops = 1 := h.destroyed_drops_one hd
        simp [hres, hdrops]
      · have hd' : s.destroyed = false := by
          cases hx : s.destroyed <;> simp_all
        have hres : s.residual = true := h.live_has_residual hd'
        have hzero : s.drops = 0 := h.undestroyed_drops_zero hd'
        simp [hres, hzero]
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro hp; exact h.published_marked hp
    · simp [hdrop]
    · intro _; exact hdrop
    · intro _; rfl
    · intro h'; cases h'
    · intro h'; cases h'
    · intro _; exact quiescent
    · intro _; rfl
    · exact h.pins_count
    · intro _; exact quiescentPins

theorem obj_step_inv {op : ObjOp} {s t : ObjState} (st : ObjStep op s t)
    (h : ObjInv s) : ObjInv t := by
  cases st with
  | mark live _ =>
      refine ⟨?_, h.drops_le_one, h.destroyed_drops_one, h.destroyed_no_residual,
        h.live_has_residual, h.undestroyed_drops_zero, h.finalized_refs_zero,
        h.finalized_destroyed, h.pins_count, ?_⟩
      · intro hp
        exact ⟨rfl, (h.published_marked hp).2⟩
      · intro hf; exact h.finalized_pins_zero hf
  | initPayload live _ =>
      refine ⟨?_, h.drops_le_one, h.destroyed_drops_one, h.destroyed_no_residual,
        h.live_has_residual, h.undestroyed_drops_zero, h.finalized_refs_zero,
        h.finalized_destroyed, h.pins_count, ?_⟩
      · intro hp
        exact ⟨(h.published_marked hp).1, rfl⟩
      · intro hf; exact h.finalized_pins_zero hf
  | publish live fresh marked initialized _ =>
      refine ⟨?_, h.drops_le_one, h.destroyed_drops_one, h.destroyed_no_residual,
        h.live_has_residual, h.undestroyed_drops_zero, h.finalized_refs_zero,
        h.finalized_destroyed, h.pins_count, ?_⟩
      · intro hp
        exact ⟨marked, initialized⟩
      · intro hf; exact h.finalized_pins_zero hf
  | @pin s id owner live notFinal strong fresh =>
      refine ⟨h.published_marked, h.drops_le_one, h.destroyed_drops_one,
        h.destroyed_no_residual, h.live_has_residual, h.undestroyed_drops_zero,
        h.finalized_refs_zero, h.finalized_destroyed, ?_, ?_⟩
      · simp [h.pins_count]
      · intro hf; rw [notFinal] at hf; cases hf
  | @unpin s id notFinal found =>
      have hrem := removePinAuthority_length_eq found
      refine ⟨h.published_marked, h.drops_le_one, h.destroyed_drops_one,
        h.destroyed_no_residual, h.live_has_residual, h.undestroyed_drops_zero,
        h.finalized_refs_zero, h.finalized_destroyed, ?_, ?_⟩
      · simp only [h.pins_count, hrem]; omega
      · intro hf; rw [notFinal] at hf; cases hf
  | retain live notFinal authority =>
      refine ⟨h.published_marked, h.drops_le_one, h.destroyed_drops_one,
        h.destroyed_no_residual, h.live_has_residual, h.undestroyed_drops_zero, ?_, ?_,
        h.pins_count, ?_⟩
      · intro hf; rw [notFinal] at hf; cases hf
      · intro hf; rw [notFinal] at hf; cases hf
      · intro hf; rw [notFinal] at hf; cases hf
  | release positive notFinal =>
      refine ⟨h.published_marked, h.drops_le_one, h.destroyed_drops_one,
        h.destroyed_no_residual, h.live_has_residual, h.undestroyed_drops_zero, ?_, ?_,
        h.pins_count, ?_⟩
      · intro hf; rw [notFinal] at hf; cases hf
      · intro hf; rw [notFinal] at hf; cases hf
      · intro hf; rw [notFinal] at hf; cases hf
  | destroy s => exact obj_destroy_inv h
  | @finalize s quiescent quiescentPins =>
      exact obj_finalize_inv h quiescent quiescentPins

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

/-- Handoff result: the resulting object state, outcome, reference/drop/store accounting,
whether a reference was returned to the caller, the credit identity carried by the handoff,
its explicit disposition and the recorded owner of that credit. -/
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
  /-- Identity of the credit this handoff carries. -/
  credit : CreditId := CreditId.mk 0
  /-- Explicit disposition of that credit. -/
  creditAction : CreditAction := .none
  /-- Who owns that credit after the handoff. -/
  creditOwner : Option OwnerId := none
deriving DecidableEq, Repr

/-- Reference-kind-aware publication handoff carrying an explicit credit identity and owner.
`admit = true` is a publication attempt: borrowed and owned acceptance require a live,
unpublished, marked and initialized object; borrowed acceptance may rely on a strong reference or
an active named pin authority, while owned acceptance moves the caller's existing counted credit
and therefore requires a strong reference (`refs > 0`) — a pin guarantees access but is not a
counted credit to move. Borrowed acceptance retains and creates one stored credit; owned
acceptance stores once without retaining. `admit = false` is a refusal: both kinds return the
reference unchanged, retain, drop and store nothing, and may leave a pre-mark only on a live
object; an owned refusal returns the credit for slot publication. -/
inductive HandoffStep :
    RefKind → Bool → CreditId → OwnerId → ObjState → HandoffResult → Prop where
  | borrowedAccepted {s : ObjState}
      (live : s.destroyed = false) (fresh : s.published = false)
      (marked : s.marked = true) (initialized : s.initialized = true)
      (authority : 0 < s.refs ∨ 0 < s.pins) :
      HandoffStep .borrowed true credit owner s
        { state := { s with published := true, refs := s.refs + 1 }
          outcome := .accepted
          retained := 1
          dropped := 0
          stored := 1
          returned := false
          credit := credit
          creditAction := .createStored
          creditOwner := some owner }
  | ownedAccepted {s : ObjState}
      (live : s.destroyed = false) (fresh : s.published = false)
      (marked : s.marked = true) (initialized : s.initialized = true)
      (authority : 0 < s.refs) :
      HandoffStep .owned true credit owner s
        { state := { s with published := true }
          outcome := .accepted
          retained := 0
          dropped := 0
          stored := 1
          returned := false
          credit := credit
          creditAction := .moveStored
          creditOwner := some owner }
  | borrowedRefused {s : ObjState} {preMark : Bool}
      (preLive : preMark = true → s.destroyed = false) :
      HandoffStep .borrowed false credit owner s
        { state := { s with marked := s.marked || preMark }
          outcome := .refused
          retained := 0
          dropped := 0
          stored := 0
          returned := true
          credit := credit
          creditAction := .returnToCaller
          creditOwner := none }
  | ownedRefused {s : ObjState} {preMark : Bool}
      (preLive : preMark = true → s.destroyed = false) :
      HandoffStep .owned false credit owner s
        { state := { s with marked := s.marked || preMark }
          outcome := .refused
          retained := 0
          dropped := 0
          stored := 0
          returned := true
          credit := credit
          creditAction := .returnForSlotPublication
          creditOwner := none }

/-- The borrowed/owned handoff accounting invariant: acceptance relates mark-before-publish,
exactly-one storage/retention, explicit credit disposition and ownership; refusal keeps the
caller reference unchanged, returns the credit and drops nothing; no handoff leaks a residual
drop. -/
structure HandoffInv (kind : RefKind) (s : ObjState) (r : HandoffResult) : Prop where
  accepted_marked_stored : r.outcome = .accepted →
    r.stored = 1 ∧
      r.retained = (match kind with | .borrowed => 1 | .owned => 0) ∧
      r.returned = false ∧
      r.creditAction = (match kind with | .borrowed => .createStored | .owned => .moveStored) ∧
      r.creditOwner.isSome = true ∧
      r.state.published = true ∧ r.state.marked = true ∧ r.state.initialized = true ∧
      s.marked = true ∧ s.initialized = true ∧
      r.state.refs = s.refs + (match kind with | .borrowed => 1 | .owned => 0) ∧
      r.state.drops = s.drops
  refused_keeps_reference : r.outcome = .refused →
    r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧ r.returned = true ∧
      r.creditAction = (match kind with | .borrowed => .returnToCaller | .owned => .returnForSlotPublication) ∧
      r.creditOwner = none ∧
      r.state.refs = s.refs ∧ r.state.drops = s.drops ∧
      r.state.published = s.published ∧ r.state.initialized = s.initialized ∧
      (s.marked = true → r.state.marked = true)
  drops_zero : r.dropped = 0
  no_residual_leak : r.state.drops = s.drops

theorem handoff_step_inv {kind : RefKind} {admit : Bool} {credit : CreditId}
    {owner : OwnerId} {s : ObjState} {r : HandoffResult}
    (h : HandoffStep kind admit credit owner s r) : HandoffInv kind s r := by
  cases h with
  | borrowedAccepted live fresh marked initialized authority =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro _
        exact ⟨rfl, rfl, rfl, rfl, by simp, rfl, marked, initialized, marked, initialized,
          rfl, rfl⟩
      · intro h; cases h
      · rfl
      · rfl
  | ownedAccepted live fresh marked initialized authority =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro _
        exact ⟨rfl, by simp, rfl, rfl, by simp, rfl, marked, initialized, marked, initialized,
          by simp, rfl⟩
      · intro h; cases h
      · rfl
      · rfl
  | borrowedRefused preLive =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro h; cases h
      · intro _
        refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, ?_⟩
        intro hm; simp [hm]
      · rfl
      · rfl
  | ownedRefused preLive =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro h; cases h
      · intro _
        refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, ?_⟩
        intro hm; simp [hm]
      · rfl
      · rfl

/-- Identity-bearing handoff fact: the result carries the handoff's credit identity, the owner
when accepted, and no owner when refused. -/
theorem handoff_credit_identity {kind : RefKind} {admit : Bool} {credit : CreditId}
    {owner : OwnerId} {s : ObjState} {r : HandoffResult}
    (h : HandoffStep kind admit credit owner s r) :
    r.credit = credit ∧
      (r.outcome = .accepted → r.creditOwner = some owner) ∧
      (r.outcome = .refused → r.creditOwner = none) := by
  cases h <;> simp

/-- Positive witness: an accepted borrowed publication retains and stores exactly once and marks
and publishes the object. -/
theorem borrowed_publish_retains_once_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .borrowed true (CreditId.mk 1) (OwnerId.mk 1) s r ∧
        r.outcome = .accepted ∧
        r.state.refs = s.refs + 1 ∧ r.retained = 1 ∧ r.stored = 1 ∧
        r.dropped = 0 ∧ r.returned = false ∧
        r.state.published = true ∧ r.state.marked = true ∧
        r.credit = CreditId.mk 1 ∧ r.creditAction = .createStored := by
  let credit : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let s : ObjState := { objInitial with marked := true, initialized := true }
  let r : HandoffResult :=
    { state := { s with published := true, refs := s.refs + 1 }
      outcome := .accepted
      retained := 1
      dropped := 0
      stored := 1
      returned := false
      credit := credit
      creditAction := .createStored
      creditOwner := some owner }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.borrowedAccepted (credit := credit) (owner := owner)
      (by decide) (by decide) (by decide) (by decide) (by decide)
  all_goals decide

/-- Positive witness: a refused borrowed handoff with a pre-mark keeps the caller reference count
unchanged, leaves the object marked and returns the credit to the caller. -/
theorem borrowed_refusal_keeps_reference_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .borrowed false (CreditId.mk 2) (OwnerId.mk 2) s r ∧
        r.outcome = .refused ∧
        r.state.refs = s.refs ∧ r.retained = 0 ∧ r.stored = 0 ∧
        r.dropped = 0 ∧ r.returned = true ∧
        s.marked = false ∧ r.state.marked = true ∧
        r.creditAction = .returnToCaller ∧ r.creditOwner = none := by
  let credit : CreditId := CreditId.mk 2
  let owner : OwnerId := OwnerId.mk 2
  let s : ObjState := objInitial
  let r : HandoffResult :=
    { state := { s with marked := s.marked || true }
      outcome := .refused
      retained := 0
      dropped := 0
      stored := 0
      returned := true
      credit := credit
      creditAction := .returnToCaller
      creditOwner := none }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.borrowedRefused (credit := credit) (owner := owner) (preMark := true)
      (by decide)
  all_goals decide

/-- Positive witness: an accepted owned publication moves the caller's credit and stores the
reference once without an extra retain. -/
theorem owned_publish_stores_once_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .owned true (CreditId.mk 3) (OwnerId.mk 3) s r ∧
        r.outcome = .accepted ∧
        r.state.refs = s.refs ∧ r.retained = 0 ∧ r.stored = 1 ∧
        r.dropped = 0 ∧ r.returned = false ∧
        r.state.published = true ∧ r.state.marked = true ∧
        r.creditAction = .moveStored ∧ r.creditOwner = some (OwnerId.mk 3) := by
  let credit : CreditId := CreditId.mk 3
  let owner : OwnerId := OwnerId.mk 3
  let s : ObjState := { objInitial with marked := true, initialized := true }
  let r : HandoffResult :=
    { state := { s with published := true }
      outcome := .accepted
      retained := 0
      dropped := 0
      stored := 1
      returned := false
      credit := credit
      creditAction := .moveStored
      creditOwner := some owner }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.ownedAccepted (credit := credit) (owner := owner)
      (by decide) (by decide) (by decide) (by decide) (by decide)
  all_goals decide

/-- Positive witness: a refused owned handoff returns the same reference unchanged, drops
nothing and returns the credit for slot publication. -/
theorem owned_refusal_returns_reference_witness :
    ∃ (s : ObjState) (r : HandoffResult),
      HandoffStep .owned false (CreditId.mk 4) (OwnerId.mk 4) s r ∧
        r.outcome = .refused ∧
        r.state.refs = s.refs ∧ r.retained = 0 ∧ r.stored = 0 ∧
        r.dropped = 0 ∧ r.returned = true ∧ r.state = s ∧
        r.creditAction = .returnForSlotPublication ∧ r.creditOwner = none := by
  let credit : CreditId := CreditId.mk 4
  let owner : OwnerId := OwnerId.mk 4
  let s : ObjState := objInitial
  let r : HandoffResult :=
    { state := { s with marked := s.marked || false }
      outcome := .refused
      retained := 0
      dropped := 0
      stored := 0
      returned := true
      credit := credit
      creditAction := .returnForSlotPublication
      creditOwner := none }
  refine ⟨s, r, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact HandoffStep.ownedRefused (credit := credit) (owner := owner) (preMark := false)
      (by decide)
  all_goals decide

/-- An unmarked publication attempt is refused for both reference kinds. -/
theorem handoff_unmarked_publish_refused {kind : RefKind} {credit : CreditId}
    {owner : OwnerId} {s : ObjState} {r : HandoffResult}
    (unmarked : s.marked = false) : ¬ HandoffStep kind true credit owner s r := by
  intro h
  cases h with
  | borrowedAccepted _ _ marked _ _ => rw [unmarked] at marked; cases marked
  | ownedAccepted _ _ marked _ _ => rw [unmarked] at marked; cases marked

/-- A zero-reference object cannot accept an owned publication even with an active pin: a pin
guarantees access but is not a counted credit to move on owned acceptance. -/
theorem handoff_owned_accept_requires_authority {credit : CreditId} {owner : OwnerId}
    {s : ObjState} {r : HandoffResult} (zeroRefs : s.refs = 0) (zeroPins : s.pins = 0) :
    ¬ HandoffStep .owned true credit owner s r := by
  intro h
  cases h with
  | ownedAccepted _ _ _ _ authority => omega

theorem handoff_owned_accept_pin_not_credit {credit : CreditId} {owner : OwnerId}
    {s : ObjState} {r : HandoffResult} (zeroRefs : s.refs = 0) :
    ¬ HandoffStep .owned true credit owner s r := by
  intro h
  cases h with
  | ownedAccepted _ _ _ _ authority => omega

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

/-! ## Credit ledger, per-argument disposition and teardown -/

/-- Where a stored credit currently points. -/
inductive CreditTarget where
  | storedForPublication
  | slotPublication
  | publishedPayload
  | readerExtraction
  | detachedBatch
  | callerOwned
  | consumed
deriving DecidableEq, Repr

/-- Targets still owned inside the component domain; a caller-owned or consumed credit is not a
residual disposed by component teardown. -/
@[expose] def CreditTarget.isResidual : CreditTarget → Bool
  | .storedForPublication => true
  | .slotPublication => true
  | .publishedPayload => true
  | .readerExtraction => true
  | .detachedBatch => true
  | .callerOwned => false
  | .consumed => false

/-- One ownership credit: a unique id, the object it keeps alive, its target, its single owner
and whether it has been disposed. -/
structure Credit where
  id : CreditId
  objectId : PayloadId
  target : CreditTarget := .storedForPublication
  owner : Option OwnerId := none
  consumed : Bool := false
deriving DecidableEq, Repr

/-- A ledger of credits for one ownership domain. -/
structure CreditLedger where
  credits : List Credit := []
deriving DecidableEq, Repr

def creditLedgerInitial : CreditLedger := {}

def CreditLedger.liveCredits (l : CreditLedger) : List Credit :=
  l.credits.filter (fun c => !c.consumed)

def CreditLedger.residualLiveCount (l : CreditLedger) : Nat :=
  l.liveCredits.length

def CreditLedger.ownerOf (l : CreditLedger) (id : CreditId) : Option OwnerId :=
  match l.credits.find? (fun c => c.id = id) with
  | some c => c.owner
  | none => none

def transferCredit (c : Credit) (id : CreditId) (newOwner : OwnerId) : Credit :=
  if c.id = id ∧ c.consumed = false then { c with owner := some newOwner } else c

def consumeCredit (c : Credit) (id : CreditId) : Credit :=
  if c.id = id ∧ c.consumed = false then
    { c with owner := none, consumed := true, target := .consumed }
  else c

/-- Ledger invariant: credit ids are unique, so a credit has at most one entry/owner, and a
consumed credit carries no owner. -/
structure CreditLedgerInv (l : CreditLedger) : Prop where
  ids_unique : (l.credits.map Credit.id).Nodup
  consumed_no_owner : ∀ c ∈ l.credits, c.consumed = true → c.owner = none
  consumed_target : ∀ c ∈ l.credits, c.consumed = true → c.target = .consumed

theorem creditLedgerInitial_inv : CreditLedgerInv creditLedgerInitial := by
  refine ⟨by decide, by decide, by decide⟩

inductive CreditOp where
  | create (id : CreditId) (objectId : PayloadId) (target : CreditTarget) (owner : OwnerId)
  | transfer (id : CreditId) (newOwner : OwnerId)
  | consume (id : CreditId)
deriving DecidableEq, Repr

inductive CreditStep : CreditOp → CreditLedger → CreditLedger → Prop where
  | create {l : CreditLedger} {id : CreditId} {obj : PayloadId} {target : CreditTarget}
      {owner : OwnerId} (fresh : id ∉ l.credits.map Credit.id)
      (notConsumed : target ≠ .consumed) :
      CreditStep (.create id obj target owner) l
        { l with credits := l.credits ++
            [{ id := id, objectId := obj, target := target, owner := some owner,
               consumed := false }] }
  | transfer {l : CreditLedger} {id : CreditId} {newOwner : OwnerId}
      (live : ∃ c ∈ l.credits, c.id = id ∧ c.consumed = false) :
      CreditStep (.transfer id newOwner) l
        { l with credits := l.credits.map (fun c => transferCredit c id newOwner) }
  | consume {l : CreditLedger} {id : CreditId}
      (live : ∃ c ∈ l.credits, c.id = id ∧ c.consumed = false) :
      CreditStep (.consume id) l
        { l with credits := l.credits.map (fun c => consumeCredit c id) }

private theorem nodup_append_single {α : Type} [DecidableEq α] {l : List α} {x : α}
    (h : l.Nodup) (fresh : x ∉ l) : (l ++ [x]).Nodup := by
  rw [List.nodup_append]
  refine ⟨h, by simp, ?_⟩
  intro a ha b hb
  simp at hb
  subst hb
  intro heq
  exact fresh (heq ▸ ha)

private theorem transferCredit_id (c : Credit) (id : CreditId) (owner : OwnerId) :
    (transferCredit c id owner).id = c.id := by
  unfold transferCredit
  by_cases h : c.id = id ∧ c.consumed = false
  · simp [h]
  · simp [h]

private theorem consumeCredit_id (c : Credit) (id : CreditId) :
    (consumeCredit c id).id = c.id := by
  unfold consumeCredit
  by_cases h : c.id = id ∧ c.consumed = false
  · simp [h]
  · simp [h]

private theorem map_transferCredit_ids (l : List Credit) (id : CreditId) (owner : OwnerId) :
    ((l.map (fun c => transferCredit c id owner)).map Credit.id) = l.map Credit.id := by
  induction l with
  | nil => rfl
  | cons c cs ih =>
      simp [transferCredit_id, ih]

private theorem map_consumeCredit_ids (l : List Credit) (id : CreditId) :
    ((l.map (fun c => consumeCredit c id)).map Credit.id) = l.map Credit.id := by
  induction l with
  | nil => rfl
  | cons c cs ih =>
      simp [consumeCredit_id, ih]

private theorem transferCredit_consumed_no_owner {c : Credit} {id : CreditId}
    {newOwner : OwnerId} (h : c.consumed = true → c.owner = none) :
    (transferCredit c id newOwner).consumed = true → (transferCredit c id newOwner).owner = none := by
  unfold transferCredit
  by_cases hcond : c.id = id ∧ c.consumed = false
  · simp only [hcond, ite_true, Credit]
    intro hc
    simp at hc
  · simp only [hcond, ite_false]
    exact h

private theorem transferCredit_consumed_target {c : Credit} {id : CreditId}
    {newOwner : OwnerId} (h : c.consumed = true → c.target = .consumed) :
    (transferCredit c id newOwner).consumed = true →
      (transferCredit c id newOwner).target = .consumed := by
  unfold transferCredit
  by_cases hcond : c.id = id ∧ c.consumed = false
  · simp only [hcond, ite_true, Credit]
    intro hc; simp at hc
  · simp only [hcond, ite_false]
    exact h

private theorem consumeCredit_consumed_target {c : Credit} {id : CreditId}
    (h : c.consumed = true → c.target = .consumed) :
    (consumeCredit c id).consumed = true → (consumeCredit c id).target = .consumed := by
  unfold consumeCredit
  by_cases hcond : c.id = id ∧ c.consumed = false
  · simp only [hcond, ite_true, Credit]
    intro _; rfl
  · simp only [hcond, ite_false]
    exact h

private theorem consumeCredit_consumed_no_owner {c : Credit} {id : CreditId}
    (h : c.consumed = true → c.owner = none) :
    (consumeCredit c id).consumed = true → (consumeCredit c id).owner = none := by
  unfold consumeCredit
  by_cases hcond : c.id = id ∧ c.consumed = false
  · simp only [hcond, ite_true, Credit]
    intro _; rfl
  · simp only [hcond, ite_false]
    exact h

theorem credit_step_inv {op : CreditOp} {l m : CreditLedger} (st : CreditStep op l m)
    (h : CreditLedgerInv l) : CreditLedgerInv m := by
  cases st with
  | create fresh _ =>
      refine ⟨?_, ?_, ?_⟩
      · simp only [List.map_append, List.map_cons, List.map_nil]
        exact nodup_append_single h.ids_unique (by simpa using fresh)
      · intro c hc hcons
        simp [List.mem_append] at hc
        rcases hc with hc | rfl
        · exact h.consumed_no_owner c hc hcons
        · cases hcons
      · intro c hc hcons
        simp [List.mem_append] at hc
        rcases hc with hc | rfl
        · exact h.consumed_target c hc hcons
        · cases hcons
  | transfer live =>
      refine ⟨?_, ?_, ?_⟩
      · rw [map_transferCredit_ids]; exact h.ids_unique
      · intro c hc hcons
        simp [List.mem_map] at hc
        rcases hc with ⟨c0, hc0, rfl⟩
        exact transferCredit_consumed_no_owner (h.consumed_no_owner c0 hc0) hcons
      · intro c hc hcons
        simp [List.mem_map] at hc
        rcases hc with ⟨c0, hc0, rfl⟩
        exact transferCredit_consumed_target (h.consumed_target c0 hc0) hcons
  | consume live =>
      refine ⟨?_, ?_, ?_⟩
      · rw [map_consumeCredit_ids]; exact h.ids_unique
      · intro c hc hcons
        simp [List.mem_map] at hc
        rcases hc with ⟨c0, hc0, rfl⟩
        exact consumeCredit_consumed_no_owner (h.consumed_no_owner c0 hc0) hcons
      · intro c hc hcons
        simp [List.mem_map] at hc
        rcases hc with ⟨c0, hc0, rfl⟩
        exact consumeCredit_consumed_target (h.consumed_target c0 hc0) hcons

inductive CreditLedgerReachable : CreditLedger → Prop where
  | init : CreditLedgerReachable creditLedgerInitial
  | step {op : CreditOp} {l m : CreditLedger} :
      CreditLedgerReachable l → CreditStep op l m → CreditLedgerReachable m

theorem creditLedger_reachable_inv {l : CreditLedger} (h : CreditLedgerReachable l) :
    CreditLedgerInv l := by
  induction h with
  | init => exact creditLedgerInitial_inv
  | step _ st ih => exact credit_step_inv st ih

/-- A credit id names at most one credit entry: no two ledger entries share an id and therefore
no credit can carry duplicate owners. -/
theorem credit_no_duplicate_owner {l : CreditLedger} (h : CreditLedgerReachable l)
    {c1 c2 : Credit} (h1 : c1 ∈ l.credits) (h2 : c2 ∈ l.credits) (hid : c1.id = c2.id) :
    c1 = c2 := by
  have hinv := creditLedger_reachable_inv h
  have hnodup := hinv.ids_unique
  have hmem1 : c1.id ∈ l.credits.map Credit.id := List.mem_map.mpr ⟨c1, h1, rfl⟩
  have hmem2 : c2.id ∈ l.credits.map Credit.id := List.mem_map.mpr ⟨c2, h2, rfl⟩
  rw [hid] at hmem1
  -- A Nodup list contains equal id values once; equal positions therefore identify the entries.
  have hpos : ∀ (l : List Credit), (l.map Credit.id).Nodup →
      ∀ (a b : Credit), a ∈ l → b ∈ l → a.id = b.id → a = b := by
    intro l'
    induction l' with
    | nil => intro _ a b ha; simp at ha
    | cons x xs ih =>
        intro hnd a b ha hb hidab
        simp only [List.map_cons, List.nodup_cons] at hnd
        rcases hnd with ⟨hnot, hsnd⟩
        simp only [List.mem_cons] at ha hb
        rcases ha with rfl | ha
        · rcases hb with rfl | hb
          · rfl
          · have hmem : b.id ∈ xs.map Credit.id := List.mem_map.mpr ⟨b, hb, rfl⟩
            exact absurd (hidab.symm ▸ hmem) hnot
        · rcases hb with rfl | hb
          · have hmem : a.id ∈ xs.map Credit.id := List.mem_map.mpr ⟨a, ha, rfl⟩
            exact absurd (hidab ▸ hmem) hnot
          · exact ih hsnd a b ha hb hidab
  exact hpos l.credits hnodup c1 c2 h1 h2 hid

/-- Teardown consumes every live credit once and clears its owner; live residual count becomes
zero and the ids are preserved for disposition accounting. -/
def CreditLedger.teardown (l : CreditLedger) : CreditLedger :=
  { l with credits := l.credits.map (fun c =>
      { c with owner := none, consumed := true, target := .consumed }) }

/-- Residual-only teardown of one credit: consume it when it is still owned inside the component
domain, but preserve a credit already moved to a caller. -/
def teardownResidualCredit (c : Credit) : Credit :=
  if c.consumed = false ∧ c.target.isResidual = true then
    { c with owner := none, consumed := true, target := .consumed }
  else c

/-- Residual-only teardown: consume credits still owned inside the component domain, but preserve a
credit already moved to a caller. -/
def CreditLedger.teardownResidual (l : CreditLedger) : CreditLedger :=
  { l with credits := l.credits.map teardownResidualCredit }

theorem credit_teardown_idempotent (l : CreditLedger) :
    l.teardown.teardown = l.teardown := by
  simp [CreditLedger.teardown]

theorem credit_teardown_disposes_all (l : CreditLedger) :
    l.teardown.residualLiveCount = 0 ∧
      l.teardown.credits.map Credit.id = l.credits.map Credit.id ∧
      (∀ c ∈ l.teardown.credits, c.consumed = true ∧ c.owner = none ∧
        c.target = .consumed) := by
  refine ⟨?_, ?_, ?_⟩
  · simp [CreditLedger.residualLiveCount, CreditLedger.liveCredits, CreditLedger.teardown]
  · simp [CreditLedger.teardown]
  · intro c hc
    simp [CreditLedger.teardown] at hc
    rcases hc with ⟨c0, hc0, rfl⟩
    exact ⟨rfl, rfl, rfl⟩

/-- Residual teardown preserves credit identities and leaves caller-owned credits unchanged. -/
theorem credit_teardownResidual_ids (l : CreditLedger) :
    l.teardownResidual.credits.length = l.credits.length ∧
      l.teardownResidual.credits.map Credit.id = l.credits.map Credit.id := by
  unfold CreditLedger.teardownResidual
  constructor
  · simp [List.length_map]
  · rw [List.map_map]
    congr 1
    funext c
    by_cases h : c.consumed = false ∧ c.target.isResidual = true
    · simp [teardownResidualCredit, h]
    · simp [teardownResidualCredit, h]

theorem credit_teardownResidual_caller_preserved (l : CreditLedger) :
    ∀ c ∈ l.credits, c.target = .callerOwned →
      ∃ c' ∈ l.teardownResidual.credits, c' = c := by
  intro c hc hcaller
  refine ⟨c, ?_, rfl⟩
  unfold CreditLedger.teardownResidual
  simp only [List.mem_map]
  refine ⟨c, hc, ?_⟩
  have hres : c.target.isResidual = false := by simp [hcaller, CreditTarget.isResidual]
  have hcond : ¬ (c.consumed = false ∧ c.target.isResidual = true) := by
    intro h; rw [hres] at h; cases h.2
  simp [teardownResidualCredit, hcond]

theorem credit_teardownResidual_residual_consumed (l : CreditLedger) :
    ∀ c ∈ l.credits, c.consumed = false ∧ c.target.isResidual = true →
      ∃ c' ∈ l.teardownResidual.credits, c'.id = c.id ∧ c'.consumed = true ∧
        c'.owner = none ∧ c'.target = .consumed := by
  intro c hc hres
  refine ⟨{ c with owner := none, consumed := true, target := .consumed }, ?_, rfl, rfl, rfl, rfl⟩
  unfold CreditLedger.teardownResidual
  simp only [List.mem_map]
  refine ⟨c, hc, ?_⟩
  simp [teardownResidualCredit, hres.1, hres.2]

theorem credit_teardownResidual_consumed_clean {l : CreditLedger} (hinv : CreditLedgerInv l) :
    ∀ c ∈ l.teardownResidual.credits, c.consumed = true → c.owner = none ∧ c.target = .consumed := by
  intro c hc hcons
  unfold CreditLedger.teardownResidual at hc
  simp only [List.mem_map] at hc
  rcases hc with ⟨c0, hc0, rfl⟩
  by_cases h : c0.consumed = false ∧ c0.target.isResidual = true
  · simp [teardownResidualCredit, h]
  · simp [teardownResidualCredit, h] at hcons ⊢
    exact ⟨hinv.consumed_no_owner c0 hc0 hcons, hinv.consumed_target c0 hc0 hcons⟩

/-- A consumed credit cannot be transferred, consumed again or re-created: the ledger keeps its
id and the live guard fails, so a credit cannot be duplicated or resurrected without a fresh
identity and authority. -/
private theorem consumeCredit_consumed_of_id (c : Credit) (id : CreditId)
    (hid : c.id = id) : (consumeCredit c id).consumed = true := by
  unfold consumeCredit
  by_cases hcond : c.id = id ∧ c.consumed = false
  · simp [hcond]
  · have hcons : c.consumed = true := by
      cases hc : c.consumed with
      | false => exact absurd ⟨hid, hc⟩ hcond
      | true => rfl
    simp [hcond, hcons]

theorem credit_consumed_no_reuse {l m : CreditLedger} {id : CreditId}
    (st : CreditStep (.consume id) l m) :
    (∀ c ∈ m.credits, c.id = id → c.consumed = true) ∧
      (¬ ∃ m', CreditStep (.transfer id (OwnerId.mk 0)) m m') ∧
      (¬ ∃ m', CreditStep (.consume id) m m') := by
  cases st with
  | consume live =>
      have hall : ∀ c ∈ (l.credits.map (fun c => consumeCredit c id)),
          c.id = id → c.consumed = true := by
        intro c hc hid
        simp [List.mem_map] at hc
        rcases hc with ⟨c0, hc0, rfl⟩
        have hid0 : c0.id = id := by
          rw [← hid, consumeCredit_id]
        exact consumeCredit_consumed_of_id c0 id hid0
      refine ⟨hall, ?_, ?_⟩
      · intro h
        rcases h with ⟨m', step'⟩
        cases step' with
        | transfer live' =>
            rcases live' with ⟨c, hc, hidc, hlive⟩
            have hcons := hall c hc hidc
            rw [hcons] at hlive
            cases hlive
      · intro h
        rcases h with ⟨m', step'⟩
        cases step' with
        | consume live' =>
            rcases live' with ⟨c, hc, hidc, hlive⟩
            have hcons := hall c hc hidc
            rw [hcons] at hlive
            cases hlive

/-- Positive witness: the same object is offered twice through two distinct credits; completed
teardown disposes both credits exactly once and preserves both identities. -/
theorem credit_duplicate_object_teardown_witness :
    ∃ (c1 c2 : CreditId) (obj : PayloadId) (l : CreditLedger),
      c1 ≠ c2 ∧ CreditLedgerReachable l ∧ l.credits.length = 2 ∧
        (∀ c ∈ l.credits, c.objectId = obj) ∧
        l.credits.map Credit.id = [c1, c2] ∧
        l.teardown.credits.length = 2 ∧
        l.teardown.credits.map Credit.id = [c1, c2] ∧
        l.teardown.residualLiveCount = 0 ∧
        (∀ c ∈ l.teardown.credits, c.consumed = true ∧ c.owner = none) ∧
        l.teardown.teardown = l.teardown := by
  let c1 : CreditId := CreditId.mk 1
  let c2 : CreditId := CreditId.mk 2
  let obj : PayloadId := PayloadId.mk 7
  let o1 : OwnerId := OwnerId.mk 1
  let o2 : OwnerId := OwnerId.mk 2
  let l0 := creditLedgerInitial
  let l1 : CreditLedger :=
    { l0 with credits := l0.credits ++
        [{ id := c1, objectId := obj, target := .storedForPublication, owner := some o1,
           consumed := false }] }
  let l2 : CreditLedger :=
    { l1 with credits := l1.credits ++
        [{ id := c2, objectId := obj, target := .slotPublication, owner := some o2,
           consumed := false }] }
  have h1 : CreditStep (.create c1 obj .storedForPublication o1) l0 l1 :=
    CreditStep.create (by decide) (by decide)
  have h2 : CreditStep (.create c2 obj .slotPublication o2) l1 l2 :=
    CreditStep.create (by decide) (by decide)
  have hr : CreditLedgerReachable l2 :=
    CreditLedgerReachable.step (CreditLedgerReachable.step CreditLedgerReachable.init h1) h2
  have hdisp := credit_teardown_disposes_all l2
  refine ⟨c1, c2, obj, l2, by decide, hr, by decide, ?_, by decide, by decide, by decide, ?_, ?_,
    credit_teardown_idempotent l2⟩
  · intro c hc
    simp [l2, l1, l0, creditLedgerInitial] at hc
    rcases hc with hc | hc <;> simp_all
  · exact hdisp.1
  · intro c hc
    have h := hdisp.2.2 c hc
    exact ⟨h.1, h.2.1⟩

/-- Per-argument roles for the ownership credit ledger. -/
inductive ArgumentRole where
  | borrowedPublication
  | ownedPayloadPublication
  | takePayload
  | discardPayload
  | refusedOwnedPayload
  | refusedOwnedWaiterDescriptor
deriving DecidableEq, Repr

/-- Whether an argument was accepted or refused. -/
inductive AdmissionResult where
  | accepted
  | refused
deriving DecidableEq, Repr

/-- When a pre-mark may remain after a refusal. -/
inductive PreMarkPolicy where
  | requiredBeforePublication
  | allowedOnLiveObject
  | forbidden
  | notApplicable
deriving DecidableEq, Repr

/-- The per-argument credit disposition: borrowed acceptance creates one stored credit; owned
acceptance moves one credit; take moves it to the caller; discard consumes it; a refused owned
payload returns it for slot publication; a refused owned waiter descriptor drops after unlock. -/
@[expose] def argumentCreditAction : ArgumentRole → AdmissionResult → CreditAction
  | .borrowedPublication, .accepted => .createStored
  | .borrowedPublication, .refused => .returnToCaller
  | .ownedPayloadPublication, .accepted => .moveStored
  | .ownedPayloadPublication, .refused => .returnForSlotPublication
  | .takePayload, _ => .moveToCaller
  | .discardPayload, _ => .consumeCredit
  | .refusedOwnedPayload, _ => .returnForSlotPublication
  | .refusedOwnedWaiterDescriptor, _ => .dropAfterUnlock

/-- Pre-mark classification per operation and admission result. A refused owned waiter descriptor
forbids a pre-mark on the refusal path; publication acceptance requires marking before publication;
a refusal may leave a pre-mark only on a live object. -/
@[expose] def preMarkPolicy : ArgumentRole → AdmissionResult → PreMarkPolicy
  | .borrowedPublication, .accepted => .requiredBeforePublication
  | .ownedPayloadPublication, .accepted => .requiredBeforePublication
  | .borrowedPublication, .refused => .allowedOnLiveObject
  | .ownedPayloadPublication, .refused => .allowedOnLiveObject
  | .refusedOwnedPayload, .refused => .allowedOnLiveObject
  | .refusedOwnedWaiterDescriptor, .refused => .forbidden
  | _, _ => .notApplicable

theorem borrowed_accept_creates_one_stored_credit :
    argumentCreditAction .borrowedPublication .accepted = .createStored := rfl

theorem owned_accept_moves_one_credit :
    argumentCreditAction .ownedPayloadPublication .accepted = .moveStored := rfl

theorem take_moves_credit_to_caller :
    argumentCreditAction .takePayload .accepted = .moveToCaller := rfl

theorem discard_consumes_credit :
    argumentCreditAction .discardPayload .accepted = .consumeCredit := rfl

theorem refused_owned_payload_returned_for_slot_publication :
    argumentCreditAction .refusedOwnedPayload .refused = .returnForSlotPublication ∧
      argumentCreditAction .ownedPayloadPublication .refused = .returnForSlotPublication := by
  decide

theorem refused_owned_waiter_descriptor_consumed_after_unlock :
    argumentCreditAction .refusedOwnedWaiterDescriptor .refused = .dropAfterUnlock := rfl

theorem pre_mark_refusal_classified :
    preMarkPolicy .borrowedPublication .refused = .allowedOnLiveObject ∧
      preMarkPolicy .ownedPayloadPublication .refused = .allowedOnLiveObject ∧
      preMarkPolicy .refusedOwnedPayload .refused = .allowedOnLiveObject ∧
      preMarkPolicy .refusedOwnedWaiterDescriptor .refused = .forbidden ∧
      preMarkPolicy .borrowedPublication .accepted = .requiredBeforePublication := by
  decide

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

/-- A zero-reference, unpinned object cannot be retained back into existence: retain requires an
owned reference or an explicit external pin. -/
theorem zero_ref_retain_refused (s t : ObjState)
    (zero : s.refs = 0) (noPin : s.pins = 0) : ¬ ObjStep .retain s t := by
  intro h
  cases h with
  | retain _ _ authority => omega

/-- Positive witness: an explicit pin authorizes retaining from zero references; the object is
reachable through real pin, release and retain transitions. -/
theorem zero_ref_retain_with_pin_witness :
    ∃ s t : ObjState,
      ObjReachable s ∧ s.refs = 0 ∧ s.pins = 1 ∧
        ObjStep .retain s t ∧ t.refs = 1 ∧ t.pins = 1 := by
  let s0 := objInitial
  let s1 : ObjState :=
    { s0 with pins := s0.pins + 1
              pinAuthorities := s0.pinAuthorities ++
                [{ id := PinId.mk 1, owner := OwnerId.mk 1 }] }
  let s2 : ObjState := { s1 with refs := s1.refs - 1 }
  let s3 : ObjState := { s2 with refs := s2.refs + 1 }
  have h0 : ObjReachable s1 :=
    ObjReachable.step ObjReachable.init
      (ObjStep.pin (id := PinId.mk 1) (owner := OwnerId.mk 1) (by decide) (by decide)
        (by decide) (by decide))
  have h1 : ObjReachable s2 :=
    ObjReachable.step h0 (ObjStep.release (by decide) (by decide))
  have h2 : ObjStep .retain s2 s3 :=
    ObjStep.retain (by decide) (by decide) (by decide)
  exact ⟨s2, s3, h1, by decide, by decide, h2, by decide, by decide⟩

/-- Regression witness: releasing to zero and then retaining is refused unless an explicit pin
exists. -/
theorem zero_ref_retain_regression_witness :
    ∃ s : ObjState,
      ObjReachable s ∧ s.refs = 0 ∧ s.pins = 0 ∧
        ¬ (∃ t, ObjStep .retain s t) := by
  let s0 := objInitial
  let s1 : ObjState := { s0 with refs := s0.refs - 1 }
  have h1 : ObjReachable s1 :=
    ObjReachable.step ObjReachable.init (ObjStep.release (by decide) (by decide))
  refine ⟨s1, h1, by decide, by decide, ?_⟩
  intro h
  rcases h with ⟨t, ht⟩
  exact zero_ref_retain_refused s1 t (by decide) (by decide) ht

/-- Positive witness: destroy while the shell is live, then release the last reference and run
the finalizer. The residual payload is released exactly once. -/
theorem obj_residual_release_once_witness :
    ∃ s : ObjState,
      ObjReachable s ∧ s.destroyed = true ∧ s.finalized = true ∧
        s.drops = 1 ∧ s.refs = 0 ∧
        (s.destroy).drops = 1 ∧ (s.finalize).drops = 1 := by
  let s0 := objInitial
  let s1 : ObjState := { s0 with marked := true }
  let s2 : ObjState := { s1 with initialized := true }
  let s3 : ObjState := { s2 with published := true }
  let s4 := s3.destroy
  let s5 : ObjState := { s4 with refs := s4.refs - 1 }
  let s6 := s5.finalize
  have h5 : s5.refs = 0 := by decide
  refine ⟨s6, ?_, by decide, by decide, by decide, by decide, by decide, by decide⟩
  exact ObjReachable.step (ObjReachable.step (ObjReachable.step (ObjReachable.step
    (ObjReachable.step (ObjReachable.step ObjReachable.init
      (ObjStep.mark (by decide) (by decide)))
      (ObjStep.initPayload (by decide) (by decide)))
      (ObjStep.publish (by decide) (by decide) (by decide) (by decide) (by decide)))
      (ObjStep.destroy _))
      (ObjStep.release (by decide) (by decide)))
      (ObjStep.finalize h5 (by decide))

/-- Positive witness: release the last reference first and let finalization alone release the
residual payload exactly once (no prior destroy call). -/
theorem obj_finalize_only_release_once_witness :
    ∃ s : ObjState,
      ObjReachable s ∧ s.destroyed = true ∧ s.finalized = true ∧
        s.drops = 1 ∧ s.refs = 0 ∧ s.residual = false ∧
        (s.destroy).drops = 1 ∧ (s.finalize).drops = 1 := by
  let s0 := objInitial
  let s1 : ObjState := { s0 with marked := true }
  let s2 : ObjState := { s1 with initialized := true }
  let s3 : ObjState := { s2 with published := true }
  let s4 : ObjState := { s3 with refs := s3.refs - 1 }
  let s5 := s4.finalize
  have h4 : s4.refs = 0 := by decide
  refine ⟨s5, ?_, by decide, by decide, by decide, by decide, by decide, by decide, by decide⟩
  exact ObjReachable.step (ObjReachable.step (ObjReachable.step (ObjReachable.step
    (ObjReachable.step ObjReachable.init
      (ObjStep.mark (by decide) (by decide)))
      (ObjStep.initPayload (by decide) (by decide)))
      (ObjStep.publish (by decide) (by decide) (by decide) (by decide) (by decide)))
      (ObjStep.release (by decide) (by decide)))
      (ObjStep.finalize h4 (by decide))

/-- Regression witness: pin acquisition requires a live strong reference, so the
`release → pin → retain` resurrection path has no transition at zero references. -/
theorem zero_ref_pin_loophole_refused :
    ∃ s : ObjState,
      ObjReachable s ∧ s.refs = 0 ∧ s.pins = 0 ∧
        ¬ (∃ t, ObjStep (.pin (PinId.mk 1) (OwnerId.mk 1)) s t) := by
  let s0 := objInitial
  let s1 : ObjState := { s0 with refs := s0.refs - 1 }
  have h1 : ObjReachable s1 :=
    ObjReachable.step ObjReachable.init (ObjStep.release (by decide) (by decide))
  refine ⟨s1, h1, by decide, by decide, ?_⟩
  intro h
  rcases h with ⟨t, step⟩
  cases step with
  | pin _ _ strong _ => simp [s1, s0, objInitial] at strong

/-- Regression witness: a live named pin blocks shell finalization until it is returned. -/
theorem live_pin_blocks_finalize :
    ∃ s : ObjState,
      ObjReachable s ∧ s.refs = 0 ∧ s.pins = 1 ∧ s.finalized = false ∧
        ¬ (∃ t, ObjStep .finalize s t) := by
  let s0 := objInitial
  let s1 : ObjState :=
    { s0 with pins := s0.pins + 1
              pinAuthorities := s0.pinAuthorities ++
                [{ id := PinId.mk 1, owner := OwnerId.mk 1 }] }
  let s2 : ObjState := { s1 with refs := s1.refs - 1 }
  have h1 : ObjReachable s1 :=
    ObjReachable.step ObjReachable.init
      (ObjStep.pin (id := PinId.mk 1) (owner := OwnerId.mk 1) (by decide) (by decide)
        (by decide) (by decide))
  have h2 : ObjReachable s2 :=
    ObjReachable.step h1 (ObjStep.release (by decide) (by decide))
  refine ⟨s2, h2, by decide, by decide, by decide, ?_⟩
  intro h
  rcases h with ⟨t, step⟩
  cases step with
  | finalize _ quiescentPins => simp [s2, s1, s0, objInitial] at quiescentPins

/-- Positive witness: the named pin authority has a complete lifetime — acquired from a strong
reference, keeps a zero-reference object retainable, returned by `unpin`, after which the shell
finalizes and releases its residual payload once. -/
theorem pin_authority_return_path_witness :
    ∃ s : ObjState,
      ObjReachable s ∧ s.refs = 0 ∧ s.pins = 0 ∧ s.finalized = true ∧ s.drops = 1 ∧
        s.pinAuthorities = [] := by
  let pid : PinId := PinId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let s0 := objInitial
  let s1 : ObjState :=
    { s0 with pins := s0.pins + 1
              pinAuthorities := s0.pinAuthorities ++ [{ id := pid, owner := owner }] }
  let s2 : ObjState := { s1 with refs := s1.refs - 1 }
  let s3 : ObjState := { s2 with refs := s2.refs + 1 }
  let s4 : ObjState := { s3 with refs := s3.refs - 1 }
  let s5 : ObjState :=
    { s4 with pins := s4.pins - 1,
              pinAuthorities := removePinAuthority s4.pinAuthorities pid }
  let s6 := s5.finalize
  have h1 : ObjStep (.pin pid owner) s0 s1 :=
    ObjStep.pin (id := pid) (owner := owner) (by decide) (by decide) (by decide) (by decide)
  have h2 : ObjStep .release s1 s2 := ObjStep.release (by decide) (by decide)
  have h3 : ObjStep .retain s2 s3 := ObjStep.retain (by decide) (by decide) (by decide)
  have h4 : ObjStep .release s3 s4 := ObjStep.release (by decide) (by decide)
  have h5 : ObjStep (.unpin pid) s4 s5 :=
    ObjStep.unpin (id := pid) (by decide) (by decide)
  have h6 : ObjStep .finalize s5 s6 := ObjStep.finalize (by decide) (by decide)
  have hr : ObjReachable s6 :=
    ObjReachable.step (ObjReachable.step (ObjReachable.step (ObjReachable.step
      (ObjReachable.step (ObjReachable.step ObjReachable.init h1) h2) h3) h4) h5) h6
  exact ⟨s6, hr, by decide, by decide, by decide, by decide, by decide⟩

/-! ## Atomic publication and slot reuse -/

/-- The lifecycle states of one table slot. `extracting` is exclusive extraction after `take`
and before `releaseStorage`: the payload is owned by the reader and the storage is not reusable
until the last access completes. -/
inductive SlotState where
  /-- No payload; available for a claim when the table is open and the storage is safe-free. -/
  | empty
  /-- Claimed exclusively; a payload is being initialized. -/
  | claimed
  /-- Ready and published; takeable once. -/
  | ready
  /-- Exclusively extracted by a reader; storage still in use until release. -/
  | extracting
  /-- Closed or tombstoned; not claimable (a closed table is terminal). -/
  | closed
deriving DecidableEq, Repr

/-- Abstract single-slot publication protocol. A fixed-capacity table is a collection of
independent instances of this slot state machine under one admission phase. The slot tracks its
payload identity, claimant and claim generation, one-discharge-per-claim history, the aborted
payload owner and distinct tombstone/drain-complete/safe-free status. -/
structure SlotTable where
  state : SlotState := .empty
  marked : Bool := false
  initialized : Bool := false
  closed : Bool := false
  destroyed : Bool := false
  published : Nat := 0
  taken : Nat := 0
  dropped : Nat := 0
  /-- Unpublished claimed payloads dropped by destroy (never counted as published). -/
  unpublishedDrops : Nat := 0
  /-- Identity of the current slot payload, if any. -/
  payloadId : Option PayloadId := none
  /-- Current exclusive owner of the claim or extraction. -/
  claimant : Option WaiterId := none
  /-- Claim generation, advanced on every fresh claim. -/
  generation : Generation := Generation.mk 0
  /-- Generations discharged once (abort, take/destroy) for one-discharge-per-claim checks. -/
  discharged : List Generation := []
  /-- Last aborted payload and the named owner that received it. -/
  abortedPayload : Option (PayloadId × OwnerId) := none
  /-- Logical tombstone: admission closed and destruction recorded. -/
  tombstoned : Bool := false
  /-- Destroy of a claimed slot is pending writer relinquishment/revocation; storage is not
  safe-free and the private payload is not dropped until the named writer hands it off. -/
  destroyPending : Bool := false
  /-- Named owner that received a relinquished claimed payload during destroy handoff. -/
  relinquishOwner : Option OwnerId := none
  /-- All owned payloads have been discharged (drain-complete). -/
  drainComplete : Bool := false
  /-- Storage has no reader/writer access and is safe to reuse or free. -/
  safeFree : Bool := true
  /-- Identity-bearing publication/take/drop histories. -/
  publishedPayloads : List PayloadId := []
  takenPayloads : List PayloadId := []
  droppedPayloads : List PayloadId := []
deriving DecidableEq, Repr

def slotInitial : SlotTable := {}

/-- Close admission. Close is idempotent: ready slots remain takeable until taken or destroyed;
an extracting reader still releases storage into the terminal closed state. -/
def SlotTable.close (t : SlotTable) : SlotTable :=
  if t.closed = true then t else { t with closed := true }

/-- Idempotent tombstone: close admission, drain a ready payload exactly once, preserve an
in-progress exclusive extraction until its reader releases storage, and leave a claimed slot for
the writer's named relinquishment/revocation handoff: destroy on `claimed` marks the tombstone and
waits, keeping `safeFree = false`, the payload and the claimant, and drops nothing until
`relinquishClaim` acknowledges the writer. A second destroy changes nothing. -/
def SlotTable.destroy (t : SlotTable) : SlotTable :=
  if t.destroyed = true then t
  else
    match t.state with
    | .empty | .closed =>
        { t with
          state := .closed
          closed := true
          destroyed := true
          tombstoned := true
          destroyPending := false
          drainComplete := true
          safeFree := true }
    | .claimed =>
        { t with
          closed := true
          destroyed := true
          tombstoned := true
          destroyPending := true
          drainComplete := false
          safeFree := false }
    | .ready =>
        { t with
          state := .closed
          marked := false
          initialized := false
          closed := true
          destroyed := true
          tombstoned := true
          destroyPending := false
          drainComplete := true
          safeFree := true
          payloadId := none
          claimant := none
          dropped := t.dropped + 1
          discharged := t.discharged ++ [t.generation]
          droppedPayloads :=
            match t.payloadId with
            | some pid => t.droppedPayloads ++ [pid]
            | none => t.droppedPayloads }
    | .extracting =>
        { t with
          closed := true
          destroyed := true
          tombstoned := true
          destroyPending := false
          drainComplete := true
          safeFree := false }

inductive SlotOp where
  /-- Fresh claim of an open, safe-free empty slot for payload `pid`. -/
  | claim (claimant : WaiterId) (pid : PayloadId)
  /-- Initialize the claimed payload under the same claimant and generation. -/
  | initPayload (claimant : WaiterId) (gen : Generation)
  /-- Mark the claimed payload multi-threaded under the same claimant and generation. -/
  | mark (claimant : WaiterId) (gen : Generation)
  /-- Release-publish the claimed, initialized and marked payload; admission is irrevocable. -/
  | publish (claimant : WaiterId) (gen : Generation)
  /-- Abort a claim without publishing; the payload goes to the named owner and the claim is
  discharged once. -/
  | abortClaim (claimant : WaiterId) (gen : Generation) (owner : OwnerId)
  /-- Writer relinquishment/revocation handoff for a claimed slot destroyed while private: the
  matching claimant and generation hand the payload to the named owner, dropping it once and
  making storage safe-free. -/
  | relinquishClaim (claimant : WaiterId) (gen : Generation) (owner : OwnerId)
  /-- Exclusively extract a ready payload into the reader's ownership. -/
  | take (reader : WaiterId)
  /-- Release storage after the last access; reusable only when the table is still open. -/
  | releaseStorage (reader : WaiterId) (gen : Generation)
  /-- Close admission. -/
  | close
  /-- Tombstone and drain owned payloads. -/
  | destroy
deriving DecidableEq, Repr

/-- Guarded slot transitions. Claim requires an open, empty and safe-free slot and advances the
generation. Claim-scoped operations require the matching claimant and generation, so a stale
claimant cannot touch a later generation. Publication makes admission irrevocable. Take moves to
exclusive extraction; release returns reusable storage only to the open empty state (a closed
table stays terminal). -/
inductive SlotStep : SlotOp → SlotTable → SlotTable → Prop where
  | claim {t : SlotTable} {claimant : WaiterId} {pid : PayloadId}
      (live : t.destroyed = false) (admit : t.closed = false)
      (empty : t.state = .empty) (free : t.safeFree = true) :
      SlotStep (.claim claimant pid) t
        { t with
          state := .claimed
          marked := false
          initialized := false
          payloadId := some pid
          claimant := some claimant
          generation := Generation.mk (t.generation.val + 1)
          destroyPending := false
          drainComplete := false
          safeFree := false
          tombstoned := false }
  | initPayload {t : SlotTable} {claimant : WaiterId} {gen : Generation}
      (live : t.destroyed = false) (claimed : t.state = .claimed)
      (sameClaimant : t.claimant = some claimant) (sameGen : t.generation = gen) :
      SlotStep (.initPayload claimant gen) t { t with initialized := true }
  | mark {t : SlotTable} {claimant : WaiterId} {gen : Generation}
      (live : t.destroyed = false) (claimed : t.state = .claimed)
      (sameClaimant : t.claimant = some claimant) (sameGen : t.generation = gen) :
      SlotStep (.mark claimant gen) t { t with marked := true }
  | publish {t : SlotTable} {claimant : WaiterId} {gen : Generation} {pid : PayloadId}
      (live : t.destroyed = false) (admit : t.closed = false)
      (claimed : t.state = .claimed) (sameClaimant : t.claimant = some claimant)
      (sameGen : t.generation = gen) (marked : t.marked = true)
      (initialized : t.initialized = true) (payload : t.payloadId = some pid) :
      SlotStep (.publish claimant gen) t
        { t with
          state := .ready
          claimant := none
          published := t.published + 1
          publishedPayloads := t.publishedPayloads ++ [pid] }
  | abortClaim {t : SlotTable} {claimant : WaiterId} {gen : Generation} {owner : OwnerId}
      {pid : PayloadId}
      (live : t.destroyed = false) (claimed : t.state = .claimed)
      (sameClaimant : t.claimant = some claimant) (sameGen : t.generation = gen)
      (payload : t.payloadId = some pid) :
      SlotStep (.abortClaim claimant gen owner) t
        { t with
          state := (if t.closed = true then .closed else .empty)
          marked := false
          initialized := false
          payloadId := none
          claimant := none
          abortedPayload := some (pid, owner)
          discharged := t.discharged ++ [t.generation]
          drainComplete := true
          safeFree := true }
  | take {t : SlotTable} {reader : WaiterId} {pid : PayloadId}
      (live : t.destroyed = false) (ready : t.state = .ready)
      (payload : t.payloadId = some pid) :
      SlotStep (.take reader) t
        { t with
          state := .extracting
          claimant := some reader
          taken := t.taken + 1
          takenPayloads := t.takenPayloads ++ [pid]
          discharged := t.discharged ++ [t.generation]
          drainComplete := true
          safeFree := false }
  | relinquishClaim {t : SlotTable} {claimant : WaiterId} {gen : Generation} {owner : OwnerId}
      {pid : PayloadId}
      (pending : t.destroyPending = true) (claimed : t.state = .claimed)
      (sameClaimant : t.claimant = some claimant) (sameGen : t.generation = gen)
      (payload : t.payloadId = some pid) :
      SlotStep (.relinquishClaim claimant gen owner) t
        { t with
          state := .closed
          marked := false
          initialized := false
          closed := true
          payloadId := none
          claimant := none
          abortedPayload := some (pid, owner)
          relinquishOwner := some owner
          destroyPending := false
          discharged := t.discharged ++ [t.generation]
          drainComplete := true
          safeFree := true
          unpublishedDrops := t.unpublishedDrops + 1
          droppedPayloads := t.droppedPayloads ++ [pid] }
  | releaseStorage {t : SlotTable} {reader : WaiterId} {gen : Generation}
      (extracting : t.state = .extracting) (sameReader : t.claimant = some reader)
      (sameGen : t.generation = gen) :
      SlotStep (.releaseStorage reader gen) t
        { t with
          state := (if t.closed = true ∨ t.destroyed = true then .closed else .empty)
          marked := false
          initialized := false
          closed := (t.closed || t.destroyed)
          payloadId := none
          claimant := none
          drainComplete := true
          safeFree := true }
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
  destroy_pending_claim : t.destroyPending = true →
    t.state = .claimed ∧ t.safeFree = false ∧ t.destroyed = true
  claimed_not_safe_free : t.state = .claimed → t.safeFree = false

private theorem destroyPending_false_of_not_destroyed {t : SlotTable} (h : SlotInv t)
    (nd : t.destroyed = false) : t.destroyPending = false := by
  by_cases hdp : t.destroyPending = true
  · have hc := h.destroy_pending_claim hdp
    rw [nd] at hc
    exact absurd hc.2.2 (by decide)
  · cases hb : t.destroyPending <;> simp_all

theorem slotInitial_inv : SlotInv slotInitial := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

private theorem slot_close_inv {t : SlotTable} (h : SlotInv t) : SlotInv t.close := by
  unfold SlotTable.close
  by_cases hc : t.closed = true
  · rw [ite_eq_left hc]; exact h
  · rw [ite_eq_right hc]
    refine ⟨h.accounting, h.ready_marked_initialized, h.destroyed_no_ready, ?_,
      h.destroy_pending_claim, h.claimed_not_safe_free⟩
    intro _; rfl

private theorem slot_destroy_inv {t : SlotTable} (h : SlotInv t) : SlotInv t.destroy := by
  unfold SlotTable.destroy
  by_cases hd : t.destroyed = true
  · rw [ite_eq_left hd]; exact h
  · rw [ite_eq_right hd]
    have hd' : t.destroyed = false := by cases hx : t.destroyed <;> simp_all
    have hdpF := destroyPending_false_of_not_destroyed h hd'
    cases hs : t.state with
    | empty =>
        have hacc : t.published = t.taken + t.dropped := by
          simpa [hs] using h.accounting
        refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
        · simp [SlotTable.destroy, hd, hs, hacc]
        · intro hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _ hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _; rfl
        · intro hdp; simp [SlotTable.destroy, hd, hs] at hdp
        · intro hcl; simp [SlotTable.destroy, hd, hs] at hcl
    | claimed =>
        have hacc : t.published = t.taken + t.dropped := by
          simpa [hs] using h.accounting
        refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
        · simp [SlotTable.destroy, hd, hs, hacc]
        · intro hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _ hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _; rfl
        · intro _; exact ⟨rfl, rfl, rfl⟩
        · intro _; rfl
    | ready =>
        have hacc : t.published = t.taken + t.dropped + 1 := by
          simpa [hs] using h.accounting
        refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
        · simp [SlotTable.destroy, hd, hs]; omega
        · intro hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _ hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _; rfl
        · intro hdp; simp [SlotTable.destroy, hd, hs] at hdp
        · intro hcl; simp [SlotTable.destroy, hd, hs] at hcl
    | extracting =>
        have hacc : t.published = t.taken + t.dropped := by
          simpa [hs] using h.accounting
        refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
        · simp [SlotTable.destroy, hd, hs, hacc]
        · intro hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _ hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _; rfl
        · intro hdp; simp [SlotTable.destroy, hd, hs] at hdp
        · intro hcl; simp [SlotTable.destroy, hd, hs] at hcl
    | closed =>
        have hacc : t.published = t.taken + t.dropped := by
          simpa [hs] using h.accounting
        refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
        · simp [SlotTable.destroy, hd, hs, hacc]
        · intro hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _ hr; simp [SlotTable.destroy, hd, hs] at hr
        · intro _; rfl
        · intro hdp; simp [SlotTable.destroy, hd, hs] at hdp
        · intro hcl; simp [SlotTable.destroy, hd, hs] at hcl

theorem slot_step_inv {op : SlotOp} {t u : SlotTable} (st : SlotStep op t u)
    (h : SlotInv t) : SlotInv u := by
  cases st with
  | claim live admit empty free =>
      have hacc := h.accounting
      simp [empty] at hacc
      have hdpF := destroyPending_false_of_not_destroyed h live
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
      · simp [hacc]
      · intro hr; cases hr
      · intro hd; rw [live] at hd; cases hd
      · intro hd; rw [live] at hd; cases hd
      · intro hdp; simp [hdpF] at hdp
      · intro _; rfl
  | initPayload live claimed sameClaimant sameGen =>
      refine ⟨h.accounting, ?_, h.destroyed_no_ready, h.destroyed_closed,
        h.destroy_pending_claim, h.claimed_not_safe_free⟩
      intro hr; rw [claimed] at hr; cases hr
  | mark live claimed sameClaimant sameGen =>
      refine ⟨h.accounting, ?_, h.destroyed_no_ready, h.destroyed_closed,
        h.destroy_pending_claim, h.claimed_not_safe_free⟩
      intro hr; rw [claimed] at hr; cases hr
  | publish live admit claimed sameClaimant sameGen marked initialized payload =>
      have hacc := h.accounting
      rw [claimed] at hacc
      have hdpF := destroyPending_false_of_not_destroyed h live
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
      · simp [hacc]
      · intro _; exact ⟨marked, initialized⟩
      · intro hd; rw [live] at hd; cases hd
      · intro hd; rw [live] at hd; cases hd
      · intro hdp; simp [hdpF] at hdp
      · intro hcl; cases hcl
  | abortClaim live claimed sameClaimant sameGen payload =>
      have hacc := h.accounting
      simp [claimed] at hacc
      have hacc0 : t.published = t.taken + t.dropped := by simpa [claimed] using hacc
      have hdpF := destroyPending_false_of_not_destroyed h live
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
      · by_cases hc : t.closed = true <;> simp [hc, hacc0]
      · intro hr
        by_cases hc : t.closed = true <;> simp [hc] at hr
      · intro _
        by_cases hc : t.closed = true <;> simp [hc]
      · intro hd
        exact h.destroyed_closed hd
      · intro hdp; simp [hdpF] at hdp
      · intro hcl
        by_cases hc : t.closed = true <;> simp [hc] at hcl
  | relinquishClaim pending claimed sameClaimant sameGen payload =>
      have hacc := h.accounting
      have hacc0 : t.published = t.taken + t.dropped := by
        simpa [claimed] using hacc
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
      · simp [hacc0]
      · intro hr; cases hr
      · intro _ hr; cases hr
      · intro _; rfl
      · intro hdp; simp at hdp
      · intro hcl; cases hcl
  | take live ready payload =>
      have hacc := h.accounting
      simp [ready] at hacc
      have hdpF := destroyPending_false_of_not_destroyed h live
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
      · have hne : SlotState.extracting ≠ SlotState.ready := by decide
        simp [hne]
        omega
      · intro hr; cases hr
      · intro hd; rw [live] at hd; cases hd
      · intro hd; rw [live] at hd; cases hd
      · intro hdp; simp [hdpF] at hdp
      · intro hcl; cases hcl
  | releaseStorage extracting sameReader sameGen =>
      have hacc := h.accounting
      rw [extracting] at hacc
      have hacc0 : t.published = t.taken + t.dropped := by simpa [extracting] using hacc
      have hdpF : t.destroyPending = false := by
        by_cases hdp : t.destroyPending = true
        · have hc := h.destroy_pending_claim hdp
          rw [extracting] at hc
          cases hc.1
        · cases hb : t.destroyPending <;> simp_all
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
      · by_cases hcond : t.closed = true ∨ t.destroyed = true <;> simp [hcond, hacc0]
      · intro hr
        by_cases hcond : t.closed = true ∨ t.destroyed = true <;> simp [hcond] at hr
      · intro _ hr
        by_cases hcond : t.closed = true ∨ t.destroyed = true <;> simp [hcond] at hr
      · intro hd
        have hd' : t.destroyed = true := by simpa using hd
        simp [hd']
      · intro hdp; simp [hdpF] at hdp
      · intro hcl
        by_cases hcond : t.closed = true ∨ t.destroyed = true <;> simp [hcond] at hcl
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
  by_cases hd : t.destroyed = true
  · simp [hd]
  · simp [hd]
    cases t.state <;> simp [SlotTable.destroy, hd]

/-- A claim over a ready slot is refused: a slot must be taken (released to empty/closed) before
it can be reused. -/
theorem slot_claim_ready_refused (t u : SlotTable) {claimant : WaiterId} {pid : PayloadId}
    (ready : t.state = .ready) : ¬ SlotStep (.claim claimant pid) t u := by
  intro h
  cases h with
  | claim _ _ empty _ => rw [ready] at empty; cases empty

/-- A closed table is terminal: a closed slot cannot be claimed or reused. -/
theorem slot_closed_claim_refused (t u : SlotTable) {claimant : WaiterId} {pid : PayloadId}
    (closed : t.closed = true) : ¬ SlotStep (.claim claimant pid) t u := by
  intro h
  cases h with
  | claim _ admit _ _ => rw [closed] at admit; cases admit

/-- Publishing unmarked payloads is refused. -/
theorem slot_publish_unmarked_refused (t u : SlotTable) {claimant : WaiterId} {gen : Generation}
    (marked : t.marked = false) : ¬ SlotStep (.publish claimant gen) t u := by
  intro h
  cases h with
  | publish _ _ _ _ _ markedOk _ _ => rw [marked] at markedOk; cases markedOk

/-- Claim advances the slot generation so old claimant generations are stale. -/
theorem slot_claim_generation_fresh {t u : SlotTable} {claimant : WaiterId} {pid : PayloadId}
    (h : SlotStep (.claim claimant pid) t u) :
    u.generation.val = t.generation.val + 1 ∧ t.generation.val < u.generation.val := by
  cases h with
  | claim _ _ _ _ => exact ⟨rfl, by simp⟩

/-- Stale claimant generation cannot touch the later claim: every claim-scoped operation requires
the current generation. -/
theorem slot_stale_claimant_refused {t : SlotTable} {claimant : WaiterId}
    {gen : Generation} {owner : OwnerId} (stale : gen ≠ t.generation) :
    (¬ ∃ u, SlotStep (.initPayload claimant gen) t u) ∧
      (¬ ∃ u, SlotStep (.mark claimant gen) t u) ∧
      (¬ ∃ u, SlotStep (.publish claimant gen) t u) ∧
      (¬ ∃ u, SlotStep (.abortClaim claimant gen owner) t u) ∧
      (¬ ∃ u, SlotStep (.releaseStorage claimant gen) t u) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩ <;> (intro h; rcases h with ⟨u, step⟩; cases step <;> simp_all [stale])

/-- Close is idempotent and linearizes admission at the first close: a repeated or overlapping
close leaves the same closed state and never reopens the table. -/
theorem slot_close_idempotent (t : SlotTable) : t.close.close = t.close := by
  unfold SlotTable.close
  by_cases hc : t.closed = true
  · simp [hc]
  · simp [hc]

/-- Publication makes admission irrevocable: a published ready slot cannot be aborted. -/
theorem slot_abort_after_publish_refused (t u : SlotTable) {claimant : WaiterId}
    {gen : Generation} {owner : OwnerId} (ready : t.state = .ready) :
    ¬ SlotStep (.abortClaim claimant gen owner) t u := by
  intro h
  cases h with
  | abortClaim _ claimed _ _ _ => rw [ready] at claimed; cases claimed

/-- Aborting a claimed payload discharges the claim once and leaves the slot in a state from which
the same abort cannot fire again. -/
theorem slot_abort_discharges_once {t u : SlotTable} {claimant : WaiterId}
    {gen : Generation} {owner : OwnerId} (h : SlotStep (.abortClaim claimant gen owner) t u) :
    t.generation ∈ u.discharged ∧ u.payloadId = none ∧
      ¬ (∃ u', SlotStep (.abortClaim claimant gen owner) u u') := by
  cases h with
  | abortClaim live claimed sameClaimant sameGen payload =>
      refine ⟨by simp, rfl, ?_⟩
      intro h2
      rcases h2 with ⟨u', step'⟩
      cases step' with
      | abortClaim _ claimed' _ _ _ =>
          by_cases hc : t.closed = true <;> simp [hc] at claimed'

/-- Take moves a ready slot into exclusive extraction and discharges the claim once; a second
take of the same slot has no transition until release. -/
theorem slot_take_once_exclusive {t u : SlotTable} {reader : WaiterId}
    (h : SlotStep (.take reader) t u) :
    u.state = .extracting ∧ u.safeFree = false ∧ t.generation ∈ u.discharged ∧
      ¬ (∃ u', SlotStep (.take reader) u u') := by
  cases h with
  | take _ _ _ =>
      refine ⟨rfl, rfl, by simp, ?_⟩
      intro h2
      rcases h2 with ⟨u', step'⟩
      cases step' with
      | take _ ready' _ => cases ready'

/-- Positive witness: two identity-bearing reuse cycles A then B, each claim generated and
discharged once, ending empty and safe-free with the identity history [A, B]. -/
theorem slot_reuse_witness :
    ∃ (a b : PayloadId) (s : SlotTable),
      a ≠ b ∧ SlotReachable s ∧ s.state = .empty ∧ s.published = 2 ∧ s.taken = 2 ∧
        s.publishedPayloads = [a, b] ∧ s.takenPayloads = [a, b] ∧
        s.discharged = [Generation.mk 1, Generation.mk 2] ∧ s.safeFree = true := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let writer : WaiterId := WaiterId.mk 0
  let reader : WaiterId := WaiterId.mk 1
  let s0 := slotInitial
  let s1 : SlotTable :=
    { s0 with
      state := .claimed
      marked := false
      initialized := false
      payloadId := some a
      claimant := some writer
      generation := Generation.mk 1
      drainComplete := false
      safeFree := false }
  let s2 : SlotTable := { s1 with initialized := true }
  let s3 : SlotTable := { s2 with marked := true }
  let s4 : SlotTable :=
    { s3 with
      state := .ready
      claimant := none
      published := 1
      publishedPayloads := [a] }
  let s5 : SlotTable :=
    { s4 with
      state := .extracting
      claimant := some reader
      taken := 1
      takenPayloads := [a]
      discharged := [Generation.mk 1]
      drainComplete := true
      safeFree := false }
  let s6 : SlotTable :=
    { s5 with
      state := .empty
      marked := false
      initialized := false
      payloadId := none
      claimant := none
      drainComplete := true
      safeFree := true }
  let s7 : SlotTable :=
    { s6 with
      state := .claimed
      marked := false
      initialized := false
      payloadId := some b
      claimant := some writer
      generation := Generation.mk 2
      drainComplete := false
      safeFree := false }
  let s8 : SlotTable := { s7 with initialized := true }
  let s9 : SlotTable := { s8 with marked := true }
  let s10 : SlotTable :=
    { s9 with
      state := .ready
      claimant := none
      published := 2
      publishedPayloads := [a, b] }
  let s11 : SlotTable :=
    { s10 with
      state := .extracting
      claimant := some reader
      taken := 2
      takenPayloads := [a, b]
      discharged := [Generation.mk 1, Generation.mk 2]
      drainComplete := true
      safeFree := false }
  let s12 : SlotTable :=
    { s11 with
      state := .empty
      marked := false
      initialized := false
      payloadId := none
      claimant := none
      drainComplete := true
      safeFree := true }
  have h1 : SlotStep (.claim writer a) s0 s1 :=
    SlotStep.claim (by decide) (by decide) (by decide) (by decide)
  have h2 : SlotStep (.initPayload writer (Generation.mk 1)) s1 s2 :=
    SlotStep.initPayload (by decide) (by decide) (by decide) (by decide)
  have h3 : SlotStep (.mark writer (Generation.mk 1)) s2 s3 :=
    SlotStep.mark (by decide) (by decide) (by decide) (by decide)
  have h4 : SlotStep (.publish writer (Generation.mk 1)) s3 s4 :=
    SlotStep.publish (by decide) (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide)
  have h5 : SlotStep (.take reader) s4 s5 :=
    SlotStep.take (by decide) (by decide) (by decide)
  have h6 : SlotStep (.releaseStorage reader (Generation.mk 1)) s5 s6 :=
    SlotStep.releaseStorage (by decide) (by decide) (by decide)
  have h7 : SlotStep (.claim writer b) s6 s7 :=
    SlotStep.claim (by decide) (by decide) (by decide) (by decide)
  have h8 : SlotStep (.initPayload writer (Generation.mk 2)) s7 s8 :=
    SlotStep.initPayload (by decide) (by decide) (by decide) (by decide)
  have h9 : SlotStep (.mark writer (Generation.mk 2)) s8 s9 :=
    SlotStep.mark (by decide) (by decide) (by decide) (by decide)
  have h10 : SlotStep (.publish writer (Generation.mk 2)) s9 s10 :=
    SlotStep.publish (by decide) (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide)
  have h11 : SlotStep (.take reader) s10 s11 :=
    SlotStep.take (by decide) (by decide) (by decide)
  have h12 : SlotStep (.releaseStorage reader (Generation.mk 2)) s11 s12 :=
    SlotStep.releaseStorage (by decide) (by decide) (by decide)
  have hr : SlotReachable s12 :=
    SlotReachable.step (SlotReachable.step (SlotReachable.step (SlotReachable.step
      (SlotReachable.step (SlotReachable.step (SlotReachable.step (SlotReachable.step
        (SlotReachable.step (SlotReachable.step (SlotReachable.step
          (SlotReachable.step SlotReachable.init h1) h2) h3) h4) h5) h6) h7) h8)
      h9) h10) h11) h12
  exact ⟨a, b, s12, by decide, hr, by decide, by decide, by decide, by decide, by decide,
    by decide, by decide⟩

/-- Positive witness: claimed payload abort names the owner that receives the aborted payload and
discharges the claim once. -/
theorem slot_aborted_payload_owner_witness :
    ∃ s : SlotTable,
      SlotReachable s ∧ s.state = .empty ∧ s.abortedPayload =
        some (PayloadId.mk 1, OwnerId.mk 7) ∧ s.discharged = [Generation.mk 1] ∧
        s.safeFree = true := by
  let a : PayloadId := PayloadId.mk 1
  let writer : WaiterId := WaiterId.mk 0
  let owner : OwnerId := OwnerId.mk 7
  let s0 := slotInitial
  let s1 : SlotTable :=
    { s0 with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := Generation.mk 1
      drainComplete := false
      safeFree := false }
  let s2 : SlotTable := { s1 with initialized := true }
  let s3 : SlotTable :=
    { s2 with
      state := .empty
      marked := false
      initialized := false
      payloadId := none
      claimant := none
      abortedPayload := some (a, owner)
      discharged := [Generation.mk 1]
      drainComplete := true
      safeFree := true }
  have h1 : SlotStep (.claim writer a) s0 s1 :=
    SlotStep.claim (by decide) (by decide) (by decide) (by decide)
  have h2 : SlotStep (.initPayload writer (Generation.mk 1)) s1 s2 :=
    SlotStep.initPayload (by decide) (by decide) (by decide) (by decide)
  have h3 : SlotStep (.abortClaim writer (Generation.mk 1) owner) s2 s3 :=
    SlotStep.abortClaim (by decide) (by decide) (by decide) (by decide) (by decide)
  have hr : SlotReachable s3 :=
    SlotReachable.step (SlotReachable.step (SlotReachable.step SlotReachable.init h1) h2) h3
  exact ⟨s3, hr, by decide, by decide, by decide, by decide⟩

/-- Regression witness: destroying a claimed slot does not drop the private value or mark
storage safe-free; the matching writer relinquishment names the receiving owner, drops the
payload once and reaches terminal closed/safe-free, while wrong-gen or premature handoff is
refused. -/
theorem slot_destroy_claimed_handoff_witness :
    ∃ (a : PayloadId) (writer : WaiterId) (owner : OwnerId)
      (sClaimed sDestroyed sRelinquished : SlotTable),
      SlotReachable sClaimed ∧ sClaimed.state = .claimed ∧
        SlotStep .destroy sClaimed sDestroyed ∧
        sDestroyed.state = .claimed ∧ sDestroyed.safeFree = false ∧
        sDestroyed.destroyPending = true ∧ sDestroyed.destroyed = true ∧
        sDestroyed.payloadId = some a ∧ sDestroyed.claimant = some writer ∧
        sDestroyed.unpublishedDrops = 0 ∧ sDestroyed.droppedPayloads = [] ∧
        sDestroyed.dropped = 0 ∧ sDestroyed.drainComplete = false ∧
        (¬ (∃ u, SlotStep (.take (WaiterId.mk 9)) sDestroyed u)) ∧
        (¬ (∃ u, SlotStep (.relinquishClaim writer (Generation.mk 0) owner) sDestroyed u)) ∧
        SlotStep (.relinquishClaim writer (Generation.mk 1) owner) sDestroyed sRelinquished ∧
        sRelinquished.state = .closed ∧ sRelinquished.safeFree = true ∧
        sRelinquished.destroyPending = false ∧ sRelinquished.relinquishOwner = some owner ∧
        sRelinquished.abortedPayload = some (a, owner) ∧
        sRelinquished.unpublishedDrops = 1 ∧ sRelinquished.droppedPayloads = [a] ∧
        sRelinquished.dropped = 0 ∧
        (¬ (∃ u, SlotStep (.relinquishClaim writer (Generation.mk 1) owner)
          sRelinquished u)) := by
  let a : PayloadId := PayloadId.mk 1
  let writer : WaiterId := WaiterId.mk 0
  let owner : OwnerId := OwnerId.mk 7
  let s0 := slotInitial
  let s1 : SlotTable :=
    { s0 with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := Generation.mk 1
      destroyPending := false
      drainComplete := false
      safeFree := false }
  let s2 : SlotTable := s1.destroy
  let s3 : SlotTable :=
    { s2 with
      state := .closed
      marked := false
      initialized := false
      closed := true
      payloadId := none
      claimant := none
      abortedPayload := some (a, owner)
      relinquishOwner := some owner
      destroyPending := false
      discharged := s2.discharged ++ [s2.generation]
      drainComplete := true
      safeFree := true
      unpublishedDrops := s2.unpublishedDrops + 1
      droppedPayloads := s2.droppedPayloads ++ [a] }
  have h1 : SlotStep (.claim writer a) s0 s1 :=
    SlotStep.claim (by decide) (by decide) (by decide) (by decide)
  have h2 : SlotStep .destroy s1 s2 := SlotStep.destroy s1
  have h3 : SlotStep (.relinquishClaim writer (Generation.mk 1) owner) s2 s3 :=
    SlotStep.relinquishClaim (by decide) (by decide) (by decide) (by decide) (by decide)
  have hr : SlotReachable s1 :=
    SlotReachable.step SlotReachable.init h1
  have hTake : ¬ (∃ u, SlotStep (.take (WaiterId.mk 9)) s2 u) := by
    intro h
    rcases h with ⟨u, step⟩
    cases step with
    | take _ ready _ => simp [s2, s1, s0, slotInitial, SlotTable.destroy] at ready
  have hWrongGen : ¬ (∃ u, SlotStep (.relinquishClaim writer (Generation.mk 0) owner) s2 u) := by
    intro h
    rcases h with ⟨u, step⟩
    cases step with
    | relinquishClaim _ _ _ sameGen _ => simp [s2, s1, s0, slotInitial, SlotTable.destroy] at sameGen
  have hRepeat : ¬ (∃ u, SlotStep (.relinquishClaim writer (Generation.mk 1) owner) s3 u) := by
    intro h
    rcases h with ⟨u, step⟩
    cases step with
    | relinquishClaim pending _ _ _ _ => simp [s3] at pending
  exact ⟨a, writer, owner, s1, s2, s3, hr, by decide, h2, by decide, by decide,
    by decide, by decide, by decide, by decide, by decide, by decide, by decide, by decide,
    hTake, hWrongGen, h3, by decide, by decide, by decide, by decide, by decide, by decide,
    by decide, by decide, hRepeat⟩

/-- Positive witness: tombstone, drain-complete and safe-free are distinct statuses under
destroy-during-extraction: after take, destroy sets tombstoned and drain-complete but leaves the
storage unsafe until the reader releases it; release then reaches terminal closed/safe-free. -/
theorem slot_tombstone_drain_safe_free_witness :
    ∃ sTaken sDestroyed sReleased : SlotTable,
      SlotReachable sTaken ∧ sTaken.state = .extracting ∧ sTaken.safeFree = false ∧
        SlotStep .destroy sTaken sDestroyed ∧
        sDestroyed.tombstoned = true ∧ sDestroyed.drainComplete = true ∧
        sDestroyed.safeFree = false ∧ sDestroyed.state = .extracting ∧
        SlotStep (.releaseStorage (WaiterId.mk 1) (Generation.mk 1)) sDestroyed sReleased ∧
        sReleased.state = .closed ∧ sReleased.closed = true ∧ sReleased.safeFree = true ∧
        (sDestroyed.destroy = sDestroyed) := by
  let a : PayloadId := PayloadId.mk 1
  let writer : WaiterId := WaiterId.mk 0
  let reader : WaiterId := WaiterId.mk 1
  let s0 := slotInitial
  let s1 : SlotTable :=
    { s0 with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := Generation.mk 1
      drainComplete := false
      safeFree := false }
  let s2 : SlotTable := { s1 with initialized := true }
  let s3 : SlotTable := { s2 with marked := true }
  let s4 : SlotTable :=
    { s3 with
      state := .ready
      claimant := none
      published := 1
      publishedPayloads := [a] }
  let s5 : SlotTable :=
    { s4 with
      state := .extracting
      claimant := some reader
      taken := 1
      takenPayloads := [a]
      discharged := [Generation.mk 1]
      drainComplete := true
      safeFree := false }
  let s6 : SlotTable :=
    { s5 with
      closed := true
      destroyed := true
      tombstoned := true
      drainComplete := true
      safeFree := false }
  let s7 : SlotTable :=
    { s6 with
      state := .closed
      marked := false
      initialized := false
      closed := true
      payloadId := none
      claimant := none
      safeFree := true }
  have h1 : SlotStep (.claim writer a) s0 s1 :=
    SlotStep.claim (by decide) (by decide) (by decide) (by decide)
  have h2 : SlotStep (.initPayload writer (Generation.mk 1)) s1 s2 :=
    SlotStep.initPayload (by decide) (by decide) (by decide) (by decide)
  have h3 : SlotStep (.mark writer (Generation.mk 1)) s2 s3 :=
    SlotStep.mark (by decide) (by decide) (by decide) (by decide)
  have h4 : SlotStep (.publish writer (Generation.mk 1)) s3 s4 :=
    SlotStep.publish (by decide) (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide)
  have h5 : SlotStep (.take reader) s4 s5 :=
    SlotStep.take (by decide) (by decide) (by decide)
  have h6 : SlotStep .destroy s5 s6 := SlotStep.destroy s5
  have h7 : SlotStep (.releaseStorage reader (Generation.mk 1)) s6 s7 :=
    SlotStep.releaseStorage (by decide) (by decide) (by decide)
  have hr : SlotReachable s5 :=
    SlotReachable.step (SlotReachable.step (SlotReachable.step (SlotReachable.step
      (SlotReachable.step SlotReachable.init h1) h2) h3) h4) h5
  exact ⟨s5, s6, s7, hr, by decide, by decide, h6, by decide, by decide, by decide,
    by decide, h7, by decide, by decide, by decide, by decide⟩

/-! ## Composed ownership: shell lifetime, payload credits, slot and detached batches -/

/-- One detached wake batch carrying an optional payload identity and its retirement status. -/
structure DetachedBatch where
  noticeId : NoticeId
  payload : Option PayloadId := none
  retired : Bool := false
deriving DecidableEq, Repr

/-- Composed ownership state: shell and payload object lifetimes, the credit ledger, one slot and
detached notice batches. -/
structure ComposedOwnership where
  shell : ObjState := objInitial
  payloadObj : ObjState := objInitial
  ledger : CreditLedger := {}
  slot : SlotTable := slotInitial
  batches : List DetachedBatch := []
deriving DecidableEq, Repr

def composedInitial : ComposedOwnership := {}

/-- A live credit exists for a payload identity. -/
@[expose] def liveCreditFor (l : CreditLedger) (p : PayloadId) : Bool :=
  l.credits.any (fun x => decide (x.objectId = p ∧ x.consumed = false))

/-- A live credit for a payload exists that has not been moved to a caller. -/
def BackingCredit (l : CreditLedger) (p : PayloadId) : Prop :=
  ∃ c ∈ l.credits, c.objectId = p ∧ c.consumed = false ∧ c.target ≠ .callerOwned

/-- Boolean form of `BackingCredit` used by executable guards. -/
@[expose] def liveBackingCreditFor (l : CreditLedger) (p : PayloadId) : Bool :=
  l.credits.any (fun x => decide
    (x.objectId = p ∧ x.consumed = false ∧ x.target ≠ .callerOwned))

private theorem liveBackingCreditFor_eq_true_iff (l : CreditLedger) (p : PayloadId) :
    liveBackingCreditFor l p = true ↔ BackingCredit l p := by
  unfold liveBackingCreditFor BackingCredit
  rw [List.any_eq_true]
  constructor
  · rintro ⟨x, hx, hd⟩
    rcases of_decide_eq_true hd with ⟨ho, hc, ht⟩
    exact ⟨x, hx, ho, hc, ht⟩
  · rintro ⟨x, hx, ho, hc, ht⟩
    exact ⟨x, hx, by simp [ho, hc, ht]⟩

private theorem backingCredit_create {l l' : CreditLedger} {id : CreditId}
    {obj : PayloadId} {target : CreditTarget} {owner : OwnerId} {p : PayloadId}
    (h : BackingCredit l p)
    (step : CreditStep (.create id obj target owner) l l') :
    BackingCredit l' p := by
  rcases h with ⟨c, hc, ho, hcons, hne⟩
  cases step with
  | create fresh notConsumed =>
      refine ⟨c, ?_, ho, hcons, hne⟩
      simp only [List.mem_append, List.mem_singleton]
      exact Or.inl hc

private theorem backingCredit_of_consume {l l' : CreditLedger} {cid : CreditId}
    {p : PayloadId} (step : CreditStep (.consume cid) l l')
    (h : BackingCredit l' p) :
    ∃ x ∈ l.credits, x.objectId = p ∧ x.consumed = false ∧
      x.target ≠ .callerOwned ∧ x.id ≠ cid := by
  rcases h with ⟨c', hc'mem, ho, hcons, hne⟩
  cases step with
  | consume live =>
      simp only [List.mem_map] at hc'mem
      rcases hc'mem with ⟨c0, hc0, rfl⟩
      unfold consumeCredit at ho hcons hne
      by_cases hcond : c0.id = cid ∧ c0.consumed = false
      · exfalso
        simp [hcond] at hcons
      · simp only [hcond, ite_false] at ho hcons hne
        refine ⟨c0, hc0, ho, hcons, hne, ?_⟩
        intro hid
        exact hcond ⟨hid, hcons⟩

/-- A slot is backed only by a live non-caller-owned credit for the same payload. -/
def SlotCreditBound (l : CreditLedger) (t : SlotTable) : Prop :=
  ∃ cid, ∃ c ∈ l.credits, c.id = cid ∧ c.consumed = false ∧
    (c.target = .slotPublication ∨ c.target = .publishedPayload ∨
      c.target = .readerExtraction) ∧
    (t.payloadId = none ∨ t.payloadId = some c.objectId)

private theorem slot_credit_bound_of_mem {l : CreditLedger} {t : SlotTable} {c : Credit}
    (hmem : c ∈ l.credits) (hcons : c.consumed = false)
    (htarget : c.target = .slotPublication ∨ c.target = .publishedPayload ∨
      c.target = .readerExtraction)
    (hmatch : t.payloadId = none ∨ t.payloadId = some c.objectId) :
    SlotCreditBound l t :=
  ⟨c.id, c, hmem, rfl, hcons, htarget, hmatch⟩

private theorem slot_credit_bound_backing {l : CreditLedger} {t : SlotTable}
    {p : PayloadId} (h : SlotCreditBound l t) (hp : t.payloadId = some p) :
    BackingCredit l p := by
  rcases h with ⟨cid, c, hmem, hid, hcons, htarget, hmatch⟩
  refine ⟨c, hmem, ?_, hcons, ?_⟩
  · rcases hmatch with hn | hs
    · rw [hp] at hn; cases hn
    · rw [hp] at hs
      injection hs with hpeq
      exact hpeq.symm
  · rcases htarget with ht | ht | ht <;> rw [ht] <;> decide

theorem slot_credit_bound_live {l : CreditLedger} {t : SlotTable}
    (h : SlotCreditBound l t) :
    ∃ cid, ∃ c ∈ l.credits, c.id = cid ∧ c.consumed = false ∧ c.target ≠ .callerOwned := by
  rcases h with ⟨cid, c, hmem, hid, hcons, htarget, _⟩
  refine ⟨cid, c, hmem, hid, hcons, ?_⟩
  rcases htarget with ht | ht | ht <;> rw [ht] <;> decide

private theorem slot_credit_bound_payload_eq {l : CreditLedger} {t t' : SlotTable}
    (h : SlotCreditBound l t) (hp : t'.payloadId = t.payloadId) :
    SlotCreditBound l t' := by
  rcases h with ⟨cid, c, hmem, hid, hcons, htarget, hmatch⟩
  refine ⟨cid, c, hmem, hid, hcons, htarget, ?_⟩
  rcases hmatch with hn | hs
  · exact Or.inl (by rw [hp, hn])
  · exact Or.inr (by rw [hp, hs])

private theorem slot_payload_state_after_step {op : SlotOp} {t t' : SlotTable}
    (st : SlotStep op t t')
    (hstate : t.payloadId.isSome = true →
      t.state = .claimed ∨ t.state = .ready ∨ t.state = .extracting) :
    t'.payloadId.isSome = true →
      t'.state = .claimed ∨ t'.state = .ready ∨ t'.state = .extracting := by
  cases st with
  | claim live admit empty free => intro _; exact Or.inl rfl
  | initPayload live claimed sameClaimant sameGen => intro hl; exact hstate hl
  | mark live claimed sameClaimant sameGen => intro hl; exact hstate hl
  | publish live admit claimed sameClaimant sameGen marked initialized payload =>
      intro _; exact Or.inr (Or.inl rfl)
  | abortClaim live claimed sameClaimant sameGen payload =>
      intro hl
      dsimp only at hl
      simp at hl
  | take live ready payload => intro _; exact Or.inr (Or.inr rfl)
  | relinquishClaim pending claimed sameClaimant sameGen payload =>
      intro hl
      dsimp only at hl
      simp at hl
  | releaseStorage extracting sameReader sameGen =>
      intro hl
      dsimp only at hl
      simp at hl
  | close _ =>
      intro hl
      unfold SlotTable.close at hl ⊢
      by_cases hc : t.closed = true
      · rw [ite_eq_left hc] at hl ⊢
        exact hstate hl
      · rw [ite_eq_right hc] at hl ⊢
        exact hstate hl
  | destroy _ =>
      intro hl
      unfold SlotTable.destroy at hl ⊢
      by_cases hd : t.destroyed = true
      · rw [ite_eq_left hd] at hl ⊢
        exact hstate hl
      · rw [ite_eq_right hd] at hl ⊢
        cases hst : t.state with
        | empty =>
            have hpid : t.payloadId = none := by
              cases hp : t.payloadId with
              | none => rfl
              | some p =>
                  exfalso
                  have hsp := hstate (by simp [hp])
                  rw [hst] at hsp
                  rcases hsp with h | h | h <;> cases h
            rw [hpid] at hl
            simp [SlotTable.destroy, hd, hst] at hl
        | closed =>
            have hpid : t.payloadId = none := by
              cases hp : t.payloadId with
              | none => rfl
              | some p =>
                  exfalso
                  have hsp := hstate (by simp [hp])
                  rw [hst] at hsp
                  rcases hsp with h | h | h <;> cases h
            rw [hpid] at hl
            simp [SlotTable.destroy, hd, hst] at hl
        | claimed => exact Or.inl rfl
        | ready => simp [SlotTable.destroy, hd, hst] at hl
        | extracting => exact Or.inr (Or.inr rfl)

/-- Move a live credit to a named caller, preserving its identity and every other credit. -/
def giveCreditToCaller (l : CreditLedger) (id : CreditId) (owner : OwnerId) : CreditLedger :=
  { l with credits := l.credits.map (fun c =>
      if c.id = id ∧ c.consumed = false then
        { c with target := .callerOwned, owner := some owner }
      else c) }

private theorem giveCreditToCaller_ids (l : CreditLedger) (id : CreditId) (owner : OwnerId) :
    (giveCreditToCaller l id owner).credits.map Credit.id = l.credits.map Credit.id := by
  unfold giveCreditToCaller
  rw [List.map_map]
  congr 1
  funext c
  by_cases h : c.id = id ∧ c.consumed = false <;> simp [h]

private theorem giveCreditToCaller_inv {l : CreditLedger} (h : CreditLedgerInv l)
    (id : CreditId) (owner : OwnerId) :
    CreditLedgerInv (giveCreditToCaller l id owner) := by
  refine ⟨?_, ?_, ?_⟩
  · rw [giveCreditToCaller_ids]; exact h.ids_unique
  · intro c hc hcons
    unfold giveCreditToCaller at hc
    simp only [List.mem_map] at hc
    rcases hc with ⟨c0, hc0, rfl⟩
    by_cases hcond : c0.id = id ∧ c0.consumed = false
    · simp only [hcond, ite_true, Credit] at hcons
      cases hcons
    · simp only [hcond, ite_false] at hcons ⊢
      exact h.consumed_no_owner c0 hc0 hcons
  · intro c hc hcons
    unfold giveCreditToCaller at hc
    simp only [List.mem_map] at hc
    rcases hc with ⟨c0, hc0, rfl⟩
    by_cases hcond : c0.id = id ∧ c0.consumed = false
    · simp only [hcond, ite_true, Credit] at hcons
      cases hcons
    · simp only [hcond, ite_false] at hcons ⊢
      exact h.consumed_target c0 hc0 hcons

/-- Composed ownership invariant: each component invariant, unique batch notices, a live
non-caller-owned credit backing any slot payload or unretired detached batch payload, the slot
payload only in a live slot state, and a live shell while the slot holds a payload. -/
structure ComposedInv (c : ComposedOwnership) : Prop where
  shell_inv : ObjInv c.shell
  payload_inv : ObjInv c.payloadObj
  ledger_inv : CreditLedgerInv c.ledger
  slot_inv : SlotInv c.slot
  batches_unique : (c.batches.map (fun b => b.noticeId)).Nodup
  slot_payload_live_credit : ∀ p, c.slot.payloadId = some p →
    SlotCreditBound c.ledger c.slot
  batch_payload_live_credit : ∀ b ∈ c.batches, b.retired = false → ∀ p,
    b.payload = some p → BackingCredit c.ledger p
  slot_payload_state : c.slot.payloadId.isSome = true →
    c.slot.state = .claimed ∨ c.slot.state = .ready ∨
      c.slot.state = .extracting
  slot_live_shell : c.slot.payloadId.isSome = true → c.shell.destroyed = false
  claimed_live_shell : c.slot.state = .claimed → c.shell.destroyed = false

/-- Explicit quiescence condition for completing composed teardown: no claimed or extracting
writer/reader remains in the slot. -/
def TeardownQuiescent (c : ComposedOwnership) : Prop :=
  c.slot.state ≠ .claimed ∧ c.slot.state ≠ .extracting ∧ c.slot.claimant = none

inductive ComposedOp where
  | shell (op : ObjOp)
  | payload (op : ObjOp)
  | credit (op : CreditOp)
  | slot (op : SlotOp)
  | giveToCaller (creditId : CreditId) (owner : OwnerId)
  | detach (noticeId : NoticeId) (payload : Option PayloadId)
  | retire (noticeId : NoticeId)
deriving DecidableEq, Repr

def retireBatch (b : DetachedBatch) (nid : NoticeId) : DetachedBatch :=
  if b.noticeId = nid ∧ b.retired = false then { b with retired := true } else b

private theorem retireBatch_id (b : DetachedBatch) (nid : NoticeId) :
    (retireBatch b nid).noticeId = b.noticeId := by
  unfold retireBatch
  by_cases h : b.noticeId = nid ∧ b.retired = false
  · simp [h]
  · simp [h]

private theorem map_retireBatch_ids (bs : List DetachedBatch) (nid : NoticeId) :
    ((bs.map (fun b => retireBatch b nid)).map (fun b => b.noticeId)) =
      bs.map (fun b => b.noticeId) := by
  induction bs with
  | nil => rfl
  | cons b bs ih => simp [retireBatch_id, ih]

private theorem retireBatch_payload (b : DetachedBatch) (nid : NoticeId) :
    (retireBatch b nid).payload = b.payload := by
  unfold retireBatch
  by_cases h : b.noticeId = nid ∧ b.retired = false <;> simp [h]

private theorem retireBatch_retired_false {b : DetachedBatch} {nid : NoticeId}
    (h : (retireBatch b nid).retired = false) : b.retired = false := by
  unfold retireBatch at h
  by_cases hc : b.noticeId = nid ∧ b.retired = false
  · simp [hc] at h
  · simp only [hc, ite_false] at h
    exact h

inductive ComposedStep : ComposedOp → ComposedOwnership → ComposedOwnership → Prop where
  | shell {c : ComposedOwnership} {op : ObjOp} {s' : ObjState}
      (h : ObjStep op c.shell s')
      (slotLiveOk : c.slot.payloadId.isSome = true ∨ c.slot.state = .claimed →
        s'.destroyed = false) :
      ComposedStep (.shell op) c { c with shell := s' }
  | payload {c : ComposedOwnership} {op : ObjOp} {s' : ObjState}
      (h : ObjStep op c.payloadObj s') :
      ComposedStep (.payload op) c { c with payloadObj := s' }
  | credit {c : ComposedOwnership} {op : CreditOp} {l' : CreditLedger}
      (h : CreditStep op c.ledger l')
      (slotCreditOk : ∀ p, c.slot.payloadId = some p → SlotCreditBound l' c.slot)
      (batchCreditOk : ∀ b ∈ c.batches, b.retired = false → ∀ p,
        b.payload = some p → BackingCredit l' p) :
      ComposedStep (.credit op) c { c with ledger := l' }
  | slot {c : ComposedOwnership} {op : SlotOp} {t' : SlotTable}
      (h : SlotStep op c.slot t')
      (payloadCreditOk : ∀ p, t'.payloadId = some p → SlotCreditBound c.ledger t')
      (shellLiveOk : t'.payloadId.isSome = true ∨ t'.state = .claimed →
        c.shell.destroyed = false) :
      ComposedStep (.slot op) c { c with slot := t' }
  | giveToCaller {c : ComposedOwnership} {creditId : CreditId} {owner : OwnerId}
      (live : ∃ x ∈ c.ledger.credits, x.id = creditId ∧ x.consumed = false)
      (slotStateOk : c.slot.state = .empty ∨ c.slot.state = .closed ∨
        c.slot.state = .extracting)
      (slotCreditOk : ∀ p, c.slot.payloadId = some p →
        SlotCreditBound (giveCreditToCaller c.ledger creditId owner) c.slot)
      (batchCreditOk : ∀ b ∈ c.batches, b.retired = false → ∀ p,
        b.payload = some p → BackingCredit (giveCreditToCaller c.ledger creditId owner) p) :
      ComposedStep (.giveToCaller creditId owner) c
        { c with ledger := giveCreditToCaller c.ledger creditId owner }
  | detach {c : ComposedOwnership} {nid : NoticeId} {payload : Option PayloadId}
      (fresh : nid ∉ c.batches.map (fun b => b.noticeId))
      (creditOk : ∀ p, payload = some p → BackingCredit c.ledger p) :
      ComposedStep (.detach nid payload) c
        { c with batches := c.batches ++
            [{ noticeId := nid, payload := payload, retired := false }] }
  | retire {c : ComposedOwnership} {nid : NoticeId}
      (live : ∃ b ∈ c.batches, b.noticeId = nid ∧ b.retired = false) :
      ComposedStep (.retire nid) c
        { c with batches := c.batches.map (fun b => retireBatch b nid) }

private theorem nodup_append_single_notice {l : List NoticeId} {x : NoticeId}
    (h : l.Nodup) (fresh : x ∉ l) : (l ++ [x]).Nodup := by
  rw [List.nodup_append]
  refine ⟨h, by simp, ?_⟩
  intro a ha b hb
  simp at hb
  subst hb
  intro heq
  exact fresh (heq ▸ ha)

theorem composedInitial_inv : ComposedInv composedInitial := by
  refine ⟨objInitial_inv, objInitial_inv, creditLedgerInitial_inv, slotInitial_inv, by decide,
    ?_, ?_, ?_, ?_, ?_⟩
  · intro p hp; cases hp
  · intro b hb; cases hb
  · intro h; cases h
  · intro h; cases h
  · intro h; cases h

theorem composed_step_inv {op : ComposedOp} {c d : ComposedOwnership}
    (st : ComposedStep op c d) (h : ComposedInv c) : ComposedInv d := by
  cases st with
  | shell hs slotLiveOk =>
      refine ⟨obj_step_inv hs h.shell_inv, h.payload_inv, h.ledger_inv, h.slot_inv,
        h.batches_unique, h.slot_payload_live_credit, h.batch_payload_live_credit,
        h.slot_payload_state, ?_, ?_⟩
      · intro hl; exact slotLiveOk (Or.inl hl)
      · intro hc; exact slotLiveOk (Or.inr hc)
  | payload hs =>
      exact ⟨h.shell_inv, obj_step_inv hs h.payload_inv, h.ledger_inv, h.slot_inv,
        h.batches_unique, h.slot_payload_live_credit, h.batch_payload_live_credit,
        h.slot_payload_state, h.slot_live_shell, h.claimed_live_shell⟩
  | credit hc slotCreditOk batchCreditOk =>
      exact ⟨h.shell_inv, h.payload_inv, credit_step_inv hc h.ledger_inv, h.slot_inv,
        h.batches_unique, slotCreditOk, batchCreditOk, h.slot_payload_state,
        h.slot_live_shell, h.claimed_live_shell⟩
  | slot hs payloadCreditOk shellLiveOk =>
      exact ⟨h.shell_inv, h.payload_inv, h.ledger_inv, slot_step_inv hs h.slot_inv,
        h.batches_unique, payloadCreditOk, h.batch_payload_live_credit,
        slot_payload_state_after_step hs h.slot_payload_state,
        fun hl => shellLiveOk (Or.inl hl), fun hc => shellLiveOk (Or.inr hc)⟩
  | @giveToCaller c creditId owner live slotStateOk slotCreditOk batchCreditOk =>
      exact ⟨h.shell_inv, h.payload_inv, giveCreditToCaller_inv h.ledger_inv creditId owner,
        h.slot_inv, h.batches_unique, slotCreditOk, batchCreditOk, h.slot_payload_state,
        h.slot_live_shell, h.claimed_live_shell⟩
  | detach fresh creditOk =>
      refine ⟨h.shell_inv, h.payload_inv, h.ledger_inv, h.slot_inv, ?_,
        h.slot_payload_live_credit, ?_, h.slot_payload_state, h.slot_live_shell,
        h.claimed_live_shell⟩
      · simp only [List.map_append, List.map_cons, List.map_nil]
        exact nodup_append_single_notice h.batches_unique (by simpa using fresh)
      · intro b hb hret p hp
        simp only [List.mem_append, List.mem_singleton] at hb
        rcases hb with hbold | rfl
        · exact h.batch_payload_live_credit b hbold hret p hp
        · simpa using creditOk p hp
  | retire live =>
      refine ⟨h.shell_inv, h.payload_inv, h.ledger_inv, h.slot_inv, ?_,
        h.slot_payload_live_credit, ?_, h.slot_payload_state, h.slot_live_shell,
        h.claimed_live_shell⟩
      · rw [map_retireBatch_ids]; exact h.batches_unique
      · intro b hb hret p hp
        simp only [List.mem_map] at hb
        rcases hb with ⟨b0, hb0, rfl⟩
        have hb0ret : b0.retired = false := retireBatch_retired_false hret
        have hp0 : b0.payload = some p := by
          rw [← retireBatch_payload b0 _]
          exact hp
        exact h.batch_payload_live_credit b0 hb0 hb0ret p hp0

inductive ComposedReachable : ComposedOwnership → Prop where
  | init : ComposedReachable composedInitial
  | step {op : ComposedOp} {c d : ComposedOwnership} :
      ComposedReachable c → ComposedStep op c d → ComposedReachable d

theorem composed_reachable_inv {c : ComposedOwnership} (h : ComposedReachable c) :
    ComposedInv c := by
  induction h with
  | init => exact composedInitial_inv
  | step _ st ih => exact composed_step_inv st ih

/-- Completed teardown: destroy the shell and payload objects (finalizing each only when shell
references and named pin authorities are both quiescent), consume every residual credit once,
destruct the slot once and retire every detached batch once. -/
def ComposedOwnership.teardown (c : ComposedOwnership) : ComposedOwnership :=
  { shell := if c.shell.refs = 0 ∧ c.shell.pins = 0 then c.shell.destroy.finalize
      else c.shell.destroy
    payloadObj := if c.payloadObj.refs = 0 ∧ c.payloadObj.pins = 0 then
        c.payloadObj.destroy.finalize
      else c.payloadObj.destroy
    ledger := c.ledger.teardownResidual
    slot := c.slot.destroy
    batches := c.batches.map (fun b => { b with retired := true }) }

/-- First teardown phase: tombstone the slot while leaving shell, payload object, credit ledger and
detached batches untouched. A claimed slot becomes destroy-pending with storage not safe-free and
the payload still private; an extracting slot remains extracting until the reader releases it. -/
def teardownBegin (c : ComposedOwnership) : ComposedOwnership :=
  { c with slot := c.slot.destroy }

/-- Guarded teardown phase: the residual-consuming body of `ComposedOwnership.teardown`, used
only after `TeardownQuiescent` has been established. -/
def teardownFinish (c : ComposedOwnership) : ComposedOwnership :=
  c.teardown

private theorem obj_destroy_refs (s : ObjState) : s.destroy.refs = s.refs := by
  unfold ObjState.destroy
  by_cases hd : s.destroyed = true <;> simp [hd]

private theorem obj_destroy_pins (s : ObjState) : s.destroy.pins = s.pins := by
  unfold ObjState.destroy
  by_cases hd : s.destroyed = true <;> simp [hd]

private theorem obj_destroy_destroyed (s : ObjState) : s.destroy.destroyed = true := by
  unfold ObjState.destroy
  by_cases hd : s.destroyed = true <;> simp [hd]

private theorem obj_destroy_finalize_drops_one {s : ObjState} (h : ObjInv s) :
    (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy).destroyed = true ∧
      (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy).drops = 1 ∧
      ((if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy).finalized = true ↔
        s.refs = 0 ∧ s.pins = 0) := by
  have hd : ObjInv s.destroy := obj_step_inv (ObjStep.destroy (s := s)) h
  have hdrops : s.destroy.drops = 1 := hd.destroyed_drops_one (obj_destroy_destroyed s)
  have hres : s.destroy.residual = false := hd.destroyed_no_residual (obj_destroy_destroyed s)
  have hrefs : s.destroy.refs = s.refs := obj_destroy_refs s
  have hpins : s.destroy.pins = s.pins := obj_destroy_pins s
  have hfinDestroyed : s.destroy.finalize.destroyed = true := by
    unfold ObjState.finalize
    by_cases hff : s.destroy.finalized = true <;> simp [hff, obj_destroy_destroyed]
  have hfinFinalized : s.destroy.finalize.finalized = true := by
    unfold ObjState.finalize
    by_cases hff : s.destroy.finalized = true <;> simp [hff]
  by_cases hz : s.refs = 0 ∧ s.pins = 0
  · have hz' : s.destroy.refs = 0 := by rw [hrefs]; exact hz.1
    have hpz' : s.destroy.pins = 0 := by rw [hpins]; exact hz.2
    have hf : ObjInv s.destroy.finalize :=
      obj_step_inv (ObjStep.finalize (s := s.destroy) hz' hpz') hd
    have hfdrops : s.destroy.finalize.drops = 1 :=
      hf.destroyed_drops_one hfinDestroyed
    refine ⟨by simp [hz, hfinDestroyed], by simp [hz, hfdrops],
      by simp [hz, hfinFinalized]⟩
  · have hfin : s.destroy.finalized ≠ true := by
      intro hf
      have hr := hd.finalized_refs_zero hf
      have hp := hd.finalized_pins_zero hf
      rw [hrefs] at hr
      rw [hpins] at hp
      exact hz ⟨hr, hp⟩
    refine ⟨by simp [hz, obj_destroy_destroyed s], by simp [hz, hdrops], ?_⟩
    simp [hz, hfin]

private theorem destroy_eq_self_of_destroyed {s : ObjState} (h : s.destroyed = true) :
    s.destroy = s := by
  unfold ObjState.destroy
  exact if_pos h

private theorem finalize_eq_self_of_finalized {s : ObjState} (h : s.finalized = true) :
    s.finalize = s := by
  unfold ObjState.finalize
  exact if_pos h

private theorem teardown_obj_idem (s : ObjState) :
    (if (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy).refs = 0 ∧
        (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy).pins = 0
      then (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy).destroy.finalize
      else (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy).destroy)
      = (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy) := by
  by_cases hq : s.refs = 0 ∧ s.pins = 0
  · have hrefs : s.destroy.finalize.refs = s.refs := by
      unfold ObjState.finalize
      by_cases hf : s.destroy.finalized = true <;>
        simp [hf, obj_destroy_refs s]
    have hpins : s.destroy.finalize.pins = s.pins := by
      unfold ObjState.finalize
      by_cases hf : s.destroy.finalized = true <;>
        simp [hf, obj_destroy_pins s]
    have hq' : s.destroy.finalize.refs = 0 ∧ s.destroy.finalize.pins = 0 :=
      ⟨by rw [hrefs]; exact hq.1, by rw [hpins]; exact hq.2⟩
    have hfinD : s.destroy.finalize.destroyed = true := by
      unfold ObjState.finalize
      by_cases hff : s.destroy.finalized = true <;> simp [hff, obj_destroy_destroyed]
    have hfinF : s.destroy.finalize.finalized = true := by
      unfold ObjState.finalize
      by_cases hff : s.destroy.finalized = true <;> simp [hff]
    rw [if_pos hq]
    rw [if_pos hq']
    change (s.destroy.finalize).destroy.finalize = s.destroy.finalize
    rw [destroy_eq_self_of_destroyed hfinD, finalize_eq_self_of_finalized hfinF]
  · have hrefs : s.destroy.refs = s.refs := obj_destroy_refs s
    have hpins : s.destroy.pins = s.pins := obj_destroy_pins s
    have hq' : ¬ (s.destroy.refs = 0 ∧ s.destroy.pins = 0) := by
      intro h; exact hq ⟨hrefs ▸ h.1, hpins ▸ h.2⟩
    rw [if_neg hq]
    rw [if_neg hq']
    exact destroy_idempotent s

private theorem teardown_batches_idem (bs : List DetachedBatch) :
    (bs.map (fun b => { b with retired := true })).map (fun b => { b with retired := true }) =
      bs.map (fun b => { b with retired := true }) := by
  induction bs with
  | nil => rfl
  | cons b bs ih => simp [ih]

private theorem teardownResidualCredit_idem (c : Credit) :
    teardownResidualCredit (teardownResidualCredit c) = teardownResidualCredit c := by
  unfold teardownResidualCredit
  by_cases h : c.consumed = false ∧ c.target.isResidual = true
  · have h' : ¬ (({ c with owner := none, consumed := true, target := .consumed } : Credit).consumed = false ∧
        ({ c with owner := none, consumed := true, target := .consumed } : Credit).target.isResidual = true) := by
      simp [CreditTarget.isResidual]
    simp [h, h']
  · simp [h]

private theorem teardownResidual_map_idem (cs : List Credit) :
    (cs.map teardownResidualCredit).map teardownResidualCredit =
      cs.map teardownResidualCredit := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
      simp only [List.map_cons, List.cons.injEq]
      refine ⟨teardownResidualCredit_idem c, ih⟩

private theorem credit_teardownResidual_idempotent (l : CreditLedger) :
    l.teardownResidual.teardownResidual = l.teardownResidual := by
  unfold CreditLedger.teardownResidual
  congr 1
  exact teardownResidual_map_idem l.credits

private theorem credit_teardownResidual_id (c : Credit) :
    (teardownResidualCredit c).id = c.id := by
  unfold teardownResidualCredit
  by_cases h : c.consumed = false ∧ c.target.isResidual = true <;> simp [h]

private theorem creditLedgerInv_teardownResidual {l : CreditLedger}
    (h : CreditLedgerInv l) : CreditLedgerInv l.teardownResidual := by
  refine ⟨?_, ?_, ?_⟩
  · unfold CreditLedger.teardownResidual
    have hid : (l.credits.map teardownResidualCredit).map Credit.id =
        l.credits.map Credit.id := by
      rw [List.map_map]
      congr 1
      funext c
      exact credit_teardownResidual_id c
    rw [hid]
    exact h.ids_unique
  · intro x hx hcons
    unfold CreditLedger.teardownResidual at hx
    simp only [List.mem_map] at hx
    rcases hx with ⟨c0, hc0, rfl⟩
    unfold teardownResidualCredit at hcons ⊢
    by_cases hcond : c0.consumed = false ∧ c0.target.isResidual = true
    · simp [hcond]
    · simp only [hcond, ite_false] at hcons ⊢
      exact h.consumed_no_owner c0 hc0 hcons
  · intro x hx hcons
    unfold CreditLedger.teardownResidual at hx
    simp only [List.mem_map] at hx
    rcases hx with ⟨c0, hc0, rfl⟩
    unfold teardownResidualCredit at hcons ⊢
    by_cases hcond : c0.consumed = false ∧ c0.target.isResidual = true
    · simp [hcond]
    · simp only [hcond, ite_false] at hcons ⊢
      exact h.consumed_target c0 hc0 hcons

private theorem teardown_obj_inv {s : ObjState} (h : ObjInv s) :
    ObjInv (if s.refs = 0 ∧ s.pins = 0 then s.destroy.finalize else s.destroy) := by
  by_cases hq : s.refs = 0 ∧ s.pins = 0
  · rw [ite_eq_left hq]
    exact obj_finalize_inv (obj_destroy_inv h) (obj_destroy_refs s ▸ hq.1)
      (obj_destroy_pins s ▸ hq.2)
  · rw [ite_eq_right hq]
    exact obj_destroy_inv h

private theorem teardown_batches_notice_ids (bs : List DetachedBatch) :
    ((bs.map (fun b => { b with retired := true })).map (fun b => b.noticeId)) =
      bs.map (fun b => b.noticeId) := by
  induction bs with
  | nil => rfl
  | cons b bs ih => simp [ih]

private theorem teardown_payload_none_of_quiescent {c : ComposedOwnership}
    (hinv : ComposedInv c) (q : TeardownQuiescent c) :
    c.slot.payloadId = none ∨ c.slot.state = .ready := by
  cases hp : c.slot.payloadId with
  | none => exact Or.inl rfl
  | some p =>
      have hsome : c.slot.payloadId.isSome = true := by simp [hp]
      rcases hinv.slot_payload_state hsome with hs | hs | hs
      · exact absurd hs q.1
      · exact Or.inr hs
      · exact absurd hs q.2.1

private theorem slot_destroy_payload_none_of_quiescent {c : ComposedOwnership}
    (hinv : ComposedInv c) (q : TeardownQuiescent c) :
    (c.slot.destroy).payloadId = none := by
  have hp := teardown_payload_none_of_quiescent hinv q
  unfold SlotTable.destroy
  by_cases hd : c.slot.destroyed = true
  · rw [ite_eq_left hd]
    rcases hp with hnone | hready
    · exact hnone
    · exact absurd hready (hinv.slot_inv.destroyed_no_ready hd)
  · rw [ite_eq_right hd]
    cases hst : c.slot.state with
    | empty =>
        rcases hp with hnone | hready
        · exact hnone
        · rw [hst] at hready; cases hready
    | closed =>
        rcases hp with hnone | hready
        · exact hnone
        · rw [hst] at hready; cases hready
    | claimed => exact absurd hst q.1
    | ready => rfl
    | extracting => exact absurd hst q.2.1

private theorem slot_destroy_state_not_claimed_of_quiescent {c : ComposedOwnership}
    (q : TeardownQuiescent c) : (c.slot.destroy).state ≠ .claimed := by
  unfold SlotTable.destroy
  by_cases hd : c.slot.destroyed = true
  · rw [ite_eq_left hd]; exact fun h => q.1 h
  · rw [ite_eq_right hd]
    cases hst : c.slot.state with
    | empty => simp
    | closed => simp
    | claimed => exact absurd hst q.1
    | ready => simp
    | extracting => simp

/-- Guarded teardown preserves the full composed ownership invariant once the slot is quiescent
(claimed writers have relinquished and extracting readers have released storage). -/
theorem composed_teardown_finish_inv {c : ComposedOwnership}
    (h : ComposedReachable c) (q : TeardownQuiescent c) :
    ComposedInv (teardownFinish c) := by
  have hinv := composed_reachable_inv h
  have hledger := creditLedgerInv_teardownResidual hinv.ledger_inv
  have hshell := teardown_obj_inv hinv.shell_inv
  have hpayload := teardown_obj_inv hinv.payload_inv
  have hslot := slot_step_inv (SlotStep.destroy (t := c.slot)) hinv.slot_inv
  have hpayloadNone := slot_destroy_payload_none_of_quiescent hinv q
  have hslotNotClaimed := slot_destroy_state_not_claimed_of_quiescent q
  refine ⟨hshell, hpayload, hledger, hslot, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp only [teardownFinish, ComposedOwnership.teardown]
    rw [teardown_batches_notice_ids c.batches]
    exact hinv.batches_unique
  · intro p hp
    simp [teardownFinish, ComposedOwnership.teardown, hpayloadNone] at hp
  · intro b hb hret p hp
    simp [teardownFinish, ComposedOwnership.teardown] at hb
    rcases hb with ⟨b0, _, rfl⟩
    simp at hret
  · intro hl
    simp [teardownFinish, ComposedOwnership.teardown, hpayloadNone] at hl
  · intro hl
    simp [teardownFinish, ComposedOwnership.teardown, hpayloadNone] at hl
  · intro hc
    exact absurd hc (by simpa [teardownFinish, ComposedOwnership.teardown] using hslotNotClaimed)

/-- Theorem: completed teardown disposes every live residual credit exactly once (id-preserving),
leaves caller-owned credits untouched, destroys/finalizes each shell/payload object with one
residual drop, destroys the slot and retires every detached batch; teardown is idempotent. -/
theorem composed_teardown_disposes_credits_once {c : ComposedOwnership}
    (h : ComposedReachable c) :
    c.teardown.ledger.credits.map Credit.id = c.ledger.credits.map Credit.id ∧
      (∀ x ∈ c.teardown.ledger.credits, x.consumed = true → x.owner = none ∧
        x.target = .consumed) ∧
      (∀ x ∈ c.ledger.credits, x.target = .callerOwned →
        ∃ x' ∈ c.teardown.ledger.credits, x' = x) ∧
      (∀ x ∈ c.ledger.credits, x.consumed = false ∧ x.target.isResidual = true →
        ∃ x' ∈ c.teardown.ledger.credits, x'.id = x.id ∧ x'.consumed = true ∧
          x'.owner = none ∧ x'.target = .consumed) ∧
      c.teardown.shell.destroyed = true ∧
      c.teardown.shell.drops = 1 ∧
      c.teardown.payloadObj.destroyed = true ∧
      c.teardown.payloadObj.drops = 1 ∧
      c.teardown.slot.destroyed = true ∧
      (∀ b ∈ c.teardown.batches, b.retired = true) ∧
      c.teardown.teardown = c.teardown := by
  have hinv := composed_reachable_inv h
  have hid := credit_teardownResidual_ids c.ledger
  have hclean := credit_teardownResidual_consumed_clean hinv.ledger_inv
  have hcaller := credit_teardownResidual_caller_preserved c.ledger
  have hresid := credit_teardownResidual_residual_consumed c.ledger
  have hshell := obj_destroy_finalize_drops_one hinv.shell_inv
  have hpayload := obj_destroy_finalize_drops_one hinv.payload_inv
  have hslotDestroyed : c.slot.destroy.destroyed = true := by
    unfold SlotTable.destroy
    by_cases hd : c.slot.destroyed = true
    · rw [ite_eq_left hd]; exact hd
    · rw [ite_eq_right hd]
      cases c.slot.state <;> simp [SlotTable.destroy, hd]
  refine ⟨hid.2, hclean, hcaller, hresid, hshell.1, hshell.2.1, hpayload.1,
    hpayload.2.1, hslotDestroyed, ?_, ?_⟩
  · intro b hb
    simp [ComposedOwnership.teardown] at hb
    rcases hb with ⟨b0, hb0, rfl⟩
    rfl
  · rcases c with ⟨sh, po, led, sl, bs⟩
    dsimp only [ComposedOwnership.teardown]
    rw [teardown_obj_idem sh, teardown_obj_idem po, credit_teardownResidual_idempotent led,
      slot_destroy_idempotent sl, teardown_batches_idem bs]

/-- Positive witness: two distinct credits on the same payload object, a detached batch and a
published/taken slot are reached by real transitions; completed teardown disposes both credits
exactly once and retires the batch without resurrecting the object. -/
theorem composed_duplicate_object_teardown_witness :
    ∃ (c : ComposedOwnership) (a : PayloadId) (c1 c2 : CreditId) (nid : NoticeId),
      c1 ≠ c2 ∧ ComposedReachable c ∧
        c.ledger.credits.length = 2 ∧
        c.ledger.credits.map Credit.id = [c1, c2] ∧
        (∀ x ∈ c.ledger.credits, x.objectId = a) ∧
        c.batches.length = 1 ∧
        c.batches.map (fun b => b.noticeId) = [nid] ∧
        c.slot.taken = 1 ∧ c.slot.state = .extracting ∧
        c.teardown.ledger.residualLiveCount = 0 ∧
        c.teardown.ledger.credits.map Credit.id = [c1, c2] ∧
        (∀ x ∈ c.teardown.ledger.credits, x.consumed = true ∧ x.owner = none) ∧
        (∀ b ∈ c.teardown.batches, b.retired = true) ∧
        c.teardown.shell.destroyed = true ∧ c.teardown.shell.drops = 1 := by
  let a : PayloadId := PayloadId.mk 1
  let c1 : CreditId := CreditId.mk 11
  let c2 : CreditId := CreditId.mk 22
  let o1 : OwnerId := OwnerId.mk 1
  let o2 : OwnerId := OwnerId.mk 2
  let nid : NoticeId := NoticeId.mk 3
  let writer : WaiterId := WaiterId.mk 0
  let reader : WaiterId := WaiterId.mk 1
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [{ id := c1, objectId := a, target := .storedForPublication, owner := some o1,
           consumed := false }] } }
  let c2s : ComposedOwnership :=
    { c1s with ledger := { c1s.ledger with credits := c1s.ledger.credits ++
        [{ id := c2, objectId := a, target := .slotPublication, owner := some o2,
           consumed := false }] } }
  let c3s : ComposedOwnership :=
    { c2s with batches := c2s.batches ++
        [{ noticeId := nid, payload := some a, retired := false }] }
  let s1 : SlotTable :=
    { slotInitial with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := Generation.mk 1
      drainComplete := false
      safeFree := false }
  let s2 : SlotTable := { s1 with initialized := true }
  let s3 : SlotTable := { s2 with marked := true }
  let s4 : SlotTable :=
    { s3 with
      state := .ready
      claimant := none
      published := 1
      publishedPayloads := [a] }
  let s5 : SlotTable :=
    { s4 with
      state := .extracting
      claimant := some reader
      taken := 1
      takenPayloads := [a]
      discharged := [Generation.mk 1]
      drainComplete := true
      safeFree := false }
  let c4s : ComposedOwnership := { c3s with slot := s1 }
  let c5s : ComposedOwnership := { c4s with slot := s2 }
  let c6s : ComposedOwnership := { c5s with slot := s3 }
  let c7s : ComposedOwnership := { c6s with slot := s4 }
  let c8s : ComposedOwnership := { c7s with slot := s5 }
  have hmem_c2 : Credit.mk c2 a .slotPublication (some o2) false ∈ c3s.ledger.credits := by
    simp [c3s, c2s, c1s, c0, composedInitial, c1, c2, a]
  have hbound_s1 : SlotCreditBound c3s.ledger s1 :=
    slot_credit_bound_of_mem hmem_c2 rfl (Or.inl rfl) (Or.inr rfl)
  have hbound_s2 : SlotCreditBound c4s.ledger s2 :=
    slot_credit_bound_payload_eq (l := c3s.ledger) hbound_s1 rfl
  have hbound_s3 : SlotCreditBound c5s.ledger s3 :=
    slot_credit_bound_payload_eq (l := c4s.ledger) hbound_s2 rfl
  have hbound_s4 : SlotCreditBound c6s.ledger s4 :=
    slot_credit_bound_payload_eq (l := c5s.ledger) hbound_s3 rfl
  have hbound_s5 : SlotCreditBound c7s.ledger s5 :=
    slot_credit_bound_payload_eq (l := c6s.ledger) hbound_s4 rfl
  have hshell_live : (c3s.shell.destroyed = false) := rfl
  have h1 : ComposedStep (.credit (.create c1 a .storedForPublication o1)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.credit (.create c2 a .slotPublication o2)) c1s c2s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h3 : ComposedStep (.detach nid (some a)) c2s c3s :=
    ComposedStep.detach (by decide) (by
      intro p hp
      injection hp with hp'
      subst hp'
      exact ⟨Credit.mk c2 a .slotPublication (some o2) false,
        by simp [c2s, c1s, c0, composedInitial, c1, c2, a], rfl, rfl, by decide⟩)
  have h4 : ComposedStep (.slot (.claim writer a)) c3s c4s :=
    ComposedStep.slot (SlotStep.claim (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound_s1)
      (by intro _; exact hshell_live)
  have h5 : ComposedStep (.slot (.initPayload writer (Generation.mk 1))) c4s c5s :=
    ComposedStep.slot (SlotStep.initPayload (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound_s2)
      (by intro _; exact hshell_live)
  have h6 : ComposedStep (.slot (.mark writer (Generation.mk 1))) c5s c6s :=
    ComposedStep.slot (SlotStep.mark (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound_s3)
      (by intro _; exact hshell_live)
  have h7 : ComposedStep (.slot (.publish writer (Generation.mk 1))) c6s c7s :=
    ComposedStep.slot (SlotStep.publish (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound_s4)
      (by intro _; exact hshell_live)
  have h8 : ComposedStep (.slot (.take reader)) c7s c8s :=
    ComposedStep.slot (SlotStep.take (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound_s5)
      (by intro _; exact hshell_live)
  have hr : ComposedReachable c8s :=
    ComposedReachable.step (ComposedReachable.step (ComposedReachable.step
      (ComposedReachable.step (ComposedReachable.step (ComposedReachable.step
        (ComposedReachable.step (ComposedReachable.step ComposedReachable.init h1) h2) h3)
        h4) h5) h6) h7) h8
  have hteardown := composed_teardown_disposes_credits_once hr
  refine ⟨c8s, a, c1, c2, nid, by decide, hr, by decide, by decide, ?_, by decide, by decide,
    by decide, by decide, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro x hx
    simp [c8s, c7s, c6s, c5s, c4s, c3s, c2s, c1s, c0, composedInitial] at hx
    rcases hx with hx | hx <;> simp_all
  · decide
  · decide
  · decide
  · decide
  · exact hteardown.2.2.2.2.1
  · exact hteardown.2.2.2.2.2.1

/-- Positive witness: a credit already moved to a caller survives component teardown unchanged
while a residual credit on the same object is consumed once. -/
theorem composed_caller_credit_survives_teardown :
    ∃ (c : ComposedOwnership) (obj : PayloadId) (residual caller : CreditId)
      (owner : OwnerId),
      residual ≠ caller ∧ ComposedReachable c ∧
        c.ledger.credits.length = 2 ∧
        (∃ x ∈ c.ledger.credits, x.id = caller ∧ x.target = .callerOwned ∧
          x.owner = some owner ∧ x.consumed = false) ∧
        (∃ y ∈ c.teardown.ledger.credits, y.id = caller ∧ y.target = .callerOwned ∧
          y.owner = some owner ∧ y.consumed = false) ∧
        (∃ z ∈ c.teardown.ledger.credits, z.id = residual ∧ z.consumed = true ∧
          z.owner = none ∧ z.target = .consumed) := by
  let obj : PayloadId := PayloadId.mk 1
  let residual : CreditId := CreditId.mk 1
  let caller : CreditId := CreditId.mk 2
  let owner : OwnerId := OwnerId.mk 7
  let owner2 : OwnerId := OwnerId.mk 8
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [{ id := residual, objectId := obj, target := .storedForPublication,
           owner := some owner2, consumed := false }] } }
  let c2s : ComposedOwnership :=
    { c1s with ledger := { c1s.ledger with credits := c1s.ledger.credits ++
        [{ id := caller, objectId := obj, target := .slotPublication,
           owner := some owner2, consumed := false }] } }
  let c3s : ComposedOwnership :=
    { c2s with ledger := giveCreditToCaller c2s.ledger caller owner }
  have h1 : ComposedStep (.credit (.create residual obj .storedForPublication owner2)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.credit (.create caller obj .slotPublication owner2)) c1s c2s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h3 : ComposedStep (.giveToCaller caller owner) c2s c3s :=
    ComposedStep.giveToCaller (by decide) (by decide)
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have hr : ComposedReachable c3s :=
    ComposedReachable.step (ComposedReachable.step (ComposedReachable.step
      ComposedReachable.init h1) h2) h3
  have hteardown := composed_teardown_disposes_credits_once hr
  have hcallerEntry : ∃ x ∈ c3s.ledger.credits, x.id = caller ∧ x.target = .callerOwned ∧
      x.owner = some owner ∧ x.consumed = false := by
    refine ⟨{ id := caller, objectId := obj, target := .callerOwned, owner := some owner,
               consumed := false }, ?_, rfl, rfl, rfl, rfl⟩
    simp [c3s, c2s, c1s, c0, composedInitial, giveCreditToCaller, caller, owner2]
  rcases hcallerEntry with ⟨x, hxmem, hxid, hxtarget, hxowner, hxcons⟩
  rcases hteardown.2.2.1 x hxmem hxtarget with ⟨y, hymem, hyeq⟩
  have hyid : y.id = caller := by rw [hyeq]; exact hxid
  have hytarget : y.target = .callerOwned := by rw [hyeq]; exact hxtarget
  have hyowner : y.owner = some owner := by rw [hyeq]; exact hxowner
  have hycons : y.consumed = false := by rw [hyeq]; exact hxcons
  refine ⟨c3s, obj, residual, caller, owner, by decide, hr, by decide, ?_, ?_, ?_⟩
  · exact ⟨x, hxmem, hxid, hxtarget, hxowner, hxcons⟩
  · exact ⟨y, hymem, hyid, hytarget, hyowner, hycons⟩
  · have hresid : ∃ x ∈ c3s.ledger.credits, x.id = residual ∧ x.consumed = false ∧
        x.target.isResidual = true := by
      refine ⟨{ id := residual, objectId := obj, target := .storedForPublication,
                owner := some owner2, consumed := false }, ?_, rfl, rfl, rfl⟩
      simp [c3s, c2s, c1s, c0, composedInitial, giveCreditToCaller, residual, caller]
    rcases hresid with ⟨r, hrmem, hrid, hrcons, hrtarget⟩
    rcases hteardown.2.2.2.1 r hrmem ⟨hrcons, hrtarget⟩ with
      ⟨z, hzmem, hzid, hzcons, hzowner, hztarget⟩
    exact ⟨z, hzmem, by rw [hzid, hrid], hzcons, hzowner, hztarget⟩

/-- Regression witness: after the shell is destroyed, a slot claim has no composed transition: a
claim requires a live shell through `claimedShellOk` and shell destroy is restricted to non-claimed
slot states. -/
theorem composed_shell_destroy_then_claim_refused :
    ∃ (s : ComposedOwnership) (writer : WaiterId) (a : PayloadId) (cid : CreditId),
      ComposedReachable s ∧ s.shell.destroyed = true ∧ s.slot.state = .empty ∧
        (∃ x ∈ s.ledger.credits, x.id = cid ∧ x.objectId = a ∧ x.consumed = false) ∧
        ¬ (∃ t, ComposedStep (.slot (.claim writer a)) s t) := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let writer : WaiterId := WaiterId.mk 0
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [{ id := cid, objectId := a, target := .slotPublication, owner := some owner,
           consumed := false }] } }
  let c2s : ComposedOwnership :=
    { c1s with shell := c1s.shell.destroy }
  have h1 : ComposedStep (.credit (.create cid a .slotPublication owner)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.shell .destroy) c1s c2s :=
    ComposedStep.shell (ObjStep.destroy c1s.shell)
      (by intro h; cases h with | inl hl => cases hl | inr hc => cases hc)
  have hr : ComposedReachable c2s :=
    ComposedReachable.step (ComposedReachable.step ComposedReachable.init h1) h2
  refine ⟨c2s, writer, a, cid, hr, rfl, rfl, ?_, ?_⟩
  · refine ⟨{ id := cid, objectId := a, target := .slotPublication, owner := some owner,
               consumed := false }, ?_, rfl, rfl, rfl⟩
    simp [c2s, c1s, c0, composedInitial]
  · intro h
    rcases h with ⟨t, step⟩
    cases step with
    | slot hs payloadCreditOk shellLiveOk =>
        cases hs with
        | claim live admit empty free =>
            have hok : c2s.shell.destroyed = false := shellLiveOk (Or.inl rfl)
            have htrue : c2s.shell.destroyed = true := by
              simp [c2s, c1s, c0, composedInitial, objInitial, ObjState.destroy]
            rw [htrue] at hok
            cases hok

/-- A caller-owned credit for a payload cannot satisfy a slot claim or publication guard. -/
theorem caller_credit_cannot_back_slot :
    ∃ (c : ComposedOwnership) (a : PayloadId) (writer : WaiterId),
      ComposedReachable c ∧
        (∀ x ∈ c.ledger.credits, x.objectId = a ∧ x.target = .callerOwned ∧
          x.consumed = false) ∧
        ¬ (∃ t, ComposedStep (.slot (.claim writer a)) c t) ∧
        ¬ (∃ t, ComposedStep (.slot (.publish writer (Generation.mk 1))) c t) := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let owner2 : OwnerId := OwnerId.mk 2
  let writer : WaiterId := WaiterId.mk 0
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk cid a .slotPublication (some owner2) false] } }
  let c2s : ComposedOwnership :=
    { c1s with ledger := giveCreditToCaller c1s.ledger cid owner }
  have h1 : ComposedStep (.credit (.create cid a .slotPublication owner2)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.giveToCaller cid owner) c1s c2s :=
    ComposedStep.giveToCaller (by decide) (by decide)
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have hr : ComposedReachable c2s :=
    ComposedReachable.step (ComposedReachable.step ComposedReachable.init h1) h2
  have hcaller : ∀ x ∈ c2s.ledger.credits, x.objectId = a ∧
      x.target = .callerOwned ∧ x.consumed = false := by
    intro x hx
    simp [c2s, c1s, c0, composedInitial, giveCreditToCaller, cid, owner2, owner, a] at hx
    rcases hx with rfl
    exact ⟨rfl, rfl, rfl⟩
  refine ⟨c2s, a, writer, hr, hcaller, ?_, ?_⟩
  · intro h
    rcases h with ⟨t, step⟩
    cases step with
    | slot hs payloadCreditOk shellLiveOk =>
        cases hs with
        | claim live admit empty free =>
            have hbound := payloadCreditOk a rfl
            rcases slot_credit_bound_live hbound with
              ⟨_, c', hmem, _, _, hne⟩
            exact hne (hcaller c' hmem).2.1
  · intro h
    rcases h with ⟨t, step⟩
    cases step with
    | slot hs payloadCreditOk shellLiveOk =>
        cases hs with
        | publish live admit claimed sameClaimant sameGen marked initialized payload =>
            have hempty : c2s.slot.state = .empty := rfl
            rw [hempty] at claimed
            cases claimed

/-- Any slot-claim composed step carries a bound live non-caller-owned credit for the claimed
payload in the resulting slot. -/
theorem slot_claim_requires_bound_credit
    {c d : ComposedOwnership} {writer : WaiterId} {a : PayloadId}
    (h : ComposedStep (.slot (.claim writer a)) c d) :
    SlotCreditBound c.ledger d.slot ∧ d.slot.payloadId = some a := by
  cases h with
  | slot hs payloadCreditOk shellLiveOk =>
      cases hs with
      | claim live admit empty free =>
          exact ⟨payloadCreditOk a rfl, rfl⟩

/-- Positive witness: a live `.slotPublication` credit backs claim, initialization, marking and
publication through composed slot steps, reaching a ready slot with a bound credit. -/
theorem slot_claim_with_backing_credit_witness :
    ∃ (cInitial cClaimed cPublished : ComposedOwnership) (a : PayloadId)
      (cid : CreditId) (writer : WaiterId) (gen : Generation),
      ComposedReachable cInitial ∧ ComposedReachable cPublished ∧
        ComposedStep (.slot (.claim writer a)) cInitial cClaimed ∧
        (∃ cMarked, ComposedReachable cMarked ∧
          ComposedStep (.slot (.publish writer gen)) cMarked cPublished) ∧
        cPublished.slot.state = .ready ∧ cPublished.slot.payloadId = some a ∧
        (∃ cred ∈ cInitial.ledger.credits, cred.id = cid ∧ cred.objectId = a ∧
          cred.target = .slotPublication ∧ cred.consumed = false) ∧
        SlotCreditBound cPublished.ledger cPublished.slot := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let writer : WaiterId := WaiterId.mk 0
  let gen : Generation := Generation.mk 1
  let c0 := composedInitial
  let cInitial : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk cid a .slotPublication (some owner) false] } }
  let s1 : SlotTable :=
    { slotInitial with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := gen
      safeFree := false }
  let s2 : SlotTable := { s1 with initialized := true }
  let s3 : SlotTable := { s2 with marked := true }
  let s4 : SlotTable :=
    { s3 with state := .ready, claimant := none, published := 1, publishedPayloads := [a] }
  let cClaimed : ComposedOwnership := { cInitial with slot := s1 }
  let cInit : ComposedOwnership := { cClaimed with slot := s2 }
  let cMarked : ComposedOwnership := { cInit with slot := s3 }
  let cPublished : ComposedOwnership := { cMarked with slot := s4 }
  have hmem : Credit.mk cid a .slotPublication (some owner) false ∈
      cInitial.ledger.credits := by
    simp [cInitial, c0, composedInitial, cid, a]
  have hbound1 : SlotCreditBound cInitial.ledger s1 :=
    slot_credit_bound_of_mem hmem rfl (Or.inl rfl) (Or.inr rfl)
  have hbound2 : SlotCreditBound cClaimed.ledger s2 :=
    slot_credit_bound_payload_eq (l := cInitial.ledger) hbound1 rfl
  have hbound3 : SlotCreditBound cInit.ledger s3 :=
    slot_credit_bound_payload_eq (l := cClaimed.ledger) hbound2 rfl
  have hbound4 : SlotCreditBound cMarked.ledger s4 :=
    slot_credit_bound_payload_eq (l := cInit.ledger) hbound3 rfl
  have hshell : cInitial.shell.destroyed = false := rfl
  have h1 : ComposedStep (.credit (.create cid a .slotPublication owner)) c0 cInitial :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.slot (.claim writer a)) cInitial cClaimed :=
    ComposedStep.slot (SlotStep.claim (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound1) (by intro _; exact hshell)
  have h3 : ComposedStep (.slot (.initPayload writer gen)) cClaimed cInit :=
    ComposedStep.slot (SlotStep.initPayload (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound2) (by intro _; exact hshell)
  have h4 : ComposedStep (.slot (.mark writer gen)) cInit cMarked :=
    ComposedStep.slot (SlotStep.mark (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound3) (by intro _; exact hshell)
  have h5 : ComposedStep (.slot (.publish writer gen)) cMarked cPublished :=
    ComposedStep.slot (SlotStep.publish (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound4) (by intro _; exact hshell)
  have hrInit : ComposedReachable cInitial :=
    ComposedReachable.step ComposedReachable.init h1
  have hrClaimed : ComposedReachable cClaimed :=
    ComposedReachable.step hrInit h2
  have hrInitS : ComposedReachable cInit := ComposedReachable.step hrClaimed h3
  have hrMarked : ComposedReachable cMarked := ComposedReachable.step hrInitS h4
  have hrPublished : ComposedReachable cPublished := ComposedReachable.step hrMarked h5
  refine ⟨cInitial, cClaimed, cPublished, a, cid, writer, gen, hrInit, hrPublished,
    h2, ⟨cMarked, hrMarked, h5⟩, rfl, rfl, ?_, ?_⟩
  · exact ⟨Credit.mk cid a .slotPublication (some owner) false, hmem, rfl, rfl, rfl, rfl⟩
  · exact slot_credit_bound_payload_eq (l := cMarked.ledger) hbound4 rfl

/-- Consuming the only backing credit of an unretired detached batch is refused; retiring the
batch releases the obligation and the consume transition is admitted. -/
theorem credit_cannot_be_consumed_while_batch_outstanding :
    ∃ (c cRet : ComposedOwnership) (cid : CreditId) (a : PayloadId) (nid : NoticeId),
      ComposedReachable c ∧ ComposedReachable cRet ∧
        c.batches.length = 1 ∧ c.batches.map (fun b => b.noticeId) = [nid] ∧
        (∀ b ∈ c.batches, b.payload = some a) ∧
        (∀ x ∈ c.ledger.credits, x.id = cid ∧ x.objectId = a ∧ x.consumed = false) ∧
        ¬ (∃ t, ComposedStep (.credit (.consume cid)) c t) ∧
        (∀ b ∈ cRet.batches, b.retired = true) ∧
        (∃ t, ComposedStep (.credit (.consume cid)) cRet t) := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let nid : NoticeId := NoticeId.mk 2
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk cid a .detachedBatch (some owner) false] } }
  let c2s : ComposedOwnership :=
    { c1s with batches := c1s.batches ++
        [{ noticeId := nid, payload := some a, retired := false }] }
  let cRet : ComposedOwnership :=
    { c2s with batches := c2s.batches.map (fun b => retireBatch b nid) }
  have h1 : ComposedStep (.credit (.create cid a .detachedBatch owner)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.detach nid (some a)) c1s c2s :=
    ComposedStep.detach (by decide) (by
      intro p hp
      injection hp with hp'
      subst hp'
      exact ⟨Credit.mk cid a .detachedBatch (some owner) false,
        by simp [c1s, c0, composedInitial, cid, a], rfl, rfl, by decide⟩)
  have h3 : ComposedStep (.retire nid) c2s cRet :=
    ComposedStep.retire (by
      refine ⟨{ noticeId := nid, payload := some a, retired := false }, ?_, rfl, rfl⟩
      simp [c2s, c1s, c0, composedInitial, nid, a])
  have hr : ComposedReachable c2s :=
    ComposedReachable.step (ComposedReachable.step ComposedReachable.init h1) h2
  have hrRet : ComposedReachable cRet := ComposedReachable.step hr h3
  have hcred : ∀ x ∈ c2s.ledger.credits, x.id = cid ∧ x.objectId = a ∧
      x.consumed = false := by
    intro x hx
    simp [c2s, c1s, c0, composedInitial, cid, a] at hx
    rcases hx with rfl
    exact ⟨rfl, rfl, rfl⟩
  have hno : ¬ (∃ t, ComposedStep (.credit (.consume cid)) c2s t) := by
    rintro ⟨t, step⟩
    cases step with
    | credit hc slotOk batchOk =>
        have hb : BackingCredit _ a :=
          batchOk { noticeId := nid, payload := some a, retired := false }
            (by simp [c2s, c1s, c0, composedInitial, nid, a]) rfl a rfl
        rcases backingCredit_of_consume hc hb with ⟨x, hxmem, _, _, _, hne⟩
        exact hne (hcred x hxmem).1
  have hconsume : ∃ t, ComposedStep (.credit (.consume cid)) cRet t := by
    let lFinal : CreditLedger :=
      { cRet.ledger with credits := cRet.ledger.credits.map (fun c => consumeCredit c cid) }
    let d : ComposedOwnership := { cRet with ledger := lFinal }
    refine ⟨d, ComposedStep.credit ?_ ?_ ?_⟩
    · exact CreditStep.consume (by
        refine ⟨Credit.mk cid a .detachedBatch (some owner) false, ?_, rfl, rfl⟩
        simp [cRet, c2s, c1s, c0, composedInitial, cid, nid, a])
    · intro p hp
      have hp' : (none : Option PayloadId) = some p := hp
      cases hp'
    · intro b hb hret p hp
      simp [cRet, c2s, c1s, c0, composedInitial, retireBatch, nid, a] at hb
      rcases hb with rfl
      simp at hret
  refine ⟨c2s, cRet, cid, a, nid, hr, hrRet, by decide, by decide, ?_, hcred, hno, ?_, hconsume⟩
  · intro b hb; simp [c2s, c1s, c0, composedInitial] at hb; rcases hb with rfl; rfl
  · intro b hb
    simp [cRet, c2s, c1s, c0, composedInitial, retireBatch, nid] at hb ⊢
    rcases hb with rfl
    rfl

/-- Two detached notices sharing one payload and one backing credit still refuse consumption while
any notice remains unretired; retiring both allows the consume. -/
theorem batch_shared_credit_consumption_refused :
    ∃ (cBoth cOneRetired cBothRetired : ComposedOwnership) (cid : CreditId)
      (a : PayloadId) (n1 n2 : NoticeId),
      ComposedReachable cBoth ∧ ComposedReachable cOneRetired ∧
        ComposedReachable cBothRetired ∧
        cBoth.batches.length = 2 ∧ cBoth.ledger.credits.length = 1 ∧
        (∀ b ∈ cBoth.batches, b.payload = some a ∧ b.retired = false) ∧
        ¬ (∃ t, ComposedStep (.credit (.consume cid)) cBoth t) ∧
        (∃ b ∈ cOneRetired.batches, b.retired = false ∧ b.payload = some a) ∧
        ¬ (∃ t, ComposedStep (.credit (.consume cid)) cOneRetired t) ∧
        (∀ b ∈ cBothRetired.batches, b.retired = true) ∧
        (∃ t, ComposedStep (.credit (.consume cid)) cBothRetired t) := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let n1 : NoticeId := NoticeId.mk 2
  let n2 : NoticeId := NoticeId.mk 3
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk cid a .detachedBatch (some owner) false] } }
  let c2s : ComposedOwnership :=
    { c1s with batches := c1s.batches ++
        [{ noticeId := n1, payload := some a, retired := false }] }
  let c3s : ComposedOwnership :=
    { c2s with batches := c2s.batches ++
        [{ noticeId := n2, payload := some a, retired := false }] }
  let cOne : ComposedOwnership :=
    { c3s with batches := c3s.batches.map (fun b => retireBatch b n1) }
  let cBothR : ComposedOwnership :=
    { cOne with batches := cOne.batches.map (fun b => retireBatch b n2) }
  have h1 : ComposedStep (.credit (.create cid a .detachedBatch owner)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.detach n1 (some a)) c1s c2s :=
    ComposedStep.detach (by decide) (by
      intro p hp
      injection hp with hp'
      subst hp'
      exact ⟨Credit.mk cid a .detachedBatch (some owner) false,
        by simp [c1s, c0, composedInitial, cid, a], rfl, rfl, by decide⟩)
  have h3 : ComposedStep (.detach n2 (some a)) c2s c3s :=
    ComposedStep.detach (by decide) (by
      intro p hp
      injection hp with hp'
      subst hp'
      exact ⟨Credit.mk cid a .detachedBatch (some owner) false,
        by simp [c2s, c1s, c0, composedInitial, cid, a], rfl, rfl, by decide⟩)
  have hret1 : ComposedStep (.retire n1) c3s cOne :=
    ComposedStep.retire (by
      refine ⟨{ noticeId := n1, payload := some a, retired := false }, ?_, rfl, rfl⟩
      simp [c3s, c2s, c1s, c0, composedInitial, n1, a])
  have hret2 : ComposedStep (.retire n2) cOne cBothR :=
    ComposedStep.retire (by
      refine ⟨{ noticeId := n2, payload := some a, retired := false }, ?_, rfl, rfl⟩
      simp [cOne, c3s, c2s, c1s, c0, composedInitial, retireBatch, n1, n2, a])
  have hr2 : ComposedReachable c2s :=
    ComposedReachable.step (ComposedReachable.step ComposedReachable.init h1) h2
  have hr3 : ComposedReachable c3s := ComposedReachable.step hr2 h3
  have hrOne : ComposedReachable cOne := ComposedReachable.step hr3 hret1
  have hrBothR : ComposedReachable cBothR := ComposedReachable.step hrOne hret2
  have hnoConsume : ∀ (s : ComposedOwnership),
      (∃ b ∈ s.batches, b.retired = false ∧ b.payload = some a) →
      (∀ x ∈ s.ledger.credits, x.id = cid ∧ x.objectId = a ∧ x.consumed = false) →
      ¬ (∃ t, ComposedStep (.credit (.consume cid)) s t) := by
    intro s hbatch hcred hstep
    rcases hstep with ⟨t, step⟩
    cases step with
    | credit hc slotOk batchOk =>
        rcases hbatch with ⟨b, hbmem, hbret, hbpay⟩
        have hb : BackingCredit _ a := batchOk b hbmem hbret a hbpay
        rcases backingCredit_of_consume hc hb with ⟨x, hxmem, _, _, _, hne⟩
        exact hne (hcred x hxmem).1
  have hcred3 : ∀ x ∈ c3s.ledger.credits, x.id = cid ∧ x.objectId = a ∧
      x.consumed = false := by
    intro x hx
    simp [c3s, c2s, c1s, c0, composedInitial, cid, a] at hx
    rcases hx with rfl
    exact ⟨rfl, rfl, rfl⟩
  have hcredOne : ∀ x ∈ cOne.ledger.credits, x.id = cid ∧ x.objectId = a ∧
      x.consumed = false := by
    intro x hx
    simp [cOne, c3s, c2s, c1s, c0, composedInitial, cid, a] at hx
    rcases hx with rfl
    exact ⟨rfl, rfl, rfl⟩
  have hno3 : ¬ (∃ t, ComposedStep (.credit (.consume cid)) c3s t) :=
    hnoConsume c3s
      ⟨{ noticeId := n1, payload := some a, retired := false },
        by simp [c3s, c2s, c1s, c0, composedInitial, n1, a], rfl, rfl⟩
      hcred3
  have hnoOne : ¬ (∃ t, ComposedStep (.credit (.consume cid)) cOne t) :=
    hnoConsume cOne
      ⟨{ noticeId := n2, payload := some a, retired := false }, by
        simp [cOne, c3s, c2s, c1s, c0, composedInitial, retireBatch, n1, n2, a], rfl, rfl⟩
      hcredOne
  have hconsume : ∃ t, ComposedStep (.credit (.consume cid)) cBothR t := by
    let lFinal : CreditLedger :=
      { cBothR.ledger with credits := cBothR.ledger.credits.map (fun c => consumeCredit c cid) }
    let d : ComposedOwnership := { cBothR with ledger := lFinal }
    refine ⟨d, ComposedStep.credit ?_ ?_ ?_⟩
    · exact CreditStep.consume (by
        refine ⟨Credit.mk cid a .detachedBatch (some owner) false, ?_, rfl, rfl⟩
        simp [cBothR, cOne, c3s, c2s, c1s, c0, composedInitial, cid, n1, n2, a])
    · intro p hp
      have hp' : (none : Option PayloadId) = some p := hp
      cases hp'
    · intro b hb hret p hp
      simp [cBothR, cOne, c3s, c2s, c1s, c0, composedInitial, retireBatch, n1, n2, a] at hb
      rcases hb with hb | hb <;> rw [hb] at hret <;> simp at hret
  refine ⟨c3s, cOne, cBothR, cid, a, n1, n2, hr3, hrOne, hrBothR, by decide, by decide,
    ?_, hno3, ?_, hnoOne, ?_, hconsume⟩
  · intro b hb
    simp [c3s, c2s, c1s, c0, composedInitial, n1, n2, a] at hb
    rcases hb with rfl | rfl <;> exact ⟨rfl, rfl⟩
  · refine ⟨{ noticeId := n2, payload := some a, retired := false }, ?_, rfl, rfl⟩
    simp [cOne, c3s, c2s, c1s, c0, composedInitial, retireBatch, n1, n2, a]
  · intro b hb
    simp [cBothR, cOne, c3s, c2s, c1s, c0, composedInitial, retireBatch, n1, n2] at hb ⊢
    rcases hb with hb | hb <;> rw [hb] <;> rfl

/-- Alias emphasizing that a credit shared by outstanding batches cannot be consumed. -/
theorem batch_shared_credit_refused :
    ∃ (c : ComposedOwnership) (cid : CreditId) (a : PayloadId),
      ComposedReachable c ∧ c.batches.length = 2 ∧ c.ledger.credits.length = 1 ∧
        ¬ (∃ t, ComposedStep (.credit (.consume cid)) c t) := by
  rcases batch_shared_credit_consumption_refused with
    ⟨cBoth, _, _, cid, a, _, _, hreach, _, _, hlen, hcredLen, _, hno, _⟩
  exact ⟨cBoth, cid, a, hreach, hlen, hcredLen, hno⟩

/-- Positive witness: two detachments with distinct payloads are backed by distinct live credits. -/
theorem two_batches_distinct_credits_witness :
    ∃ (c : ComposedOwnership) (a1 a2 : PayloadId) (c1 c2 : CreditId) (n1 n2 : NoticeId),
      c1 ≠ c2 ∧ a1 ≠ a2 ∧ n1 ≠ n2 ∧ ComposedReachable c ∧
        c.ledger.credits.map Credit.id = [c1, c2] ∧
        c.batches.map (fun b => b.noticeId) = [n1, n2] ∧
        (∃ x ∈ c.ledger.credits, x.id = c1 ∧ x.objectId = a1 ∧ x.consumed = false) ∧
        (∃ y ∈ c.ledger.credits, y.id = c2 ∧ y.objectId = a2 ∧ y.consumed = false) := by
  let a1 : PayloadId := PayloadId.mk 1
  let a2 : PayloadId := PayloadId.mk 2
  let c1 : CreditId := CreditId.mk 11
  let c2 : CreditId := CreditId.mk 22
  let n1 : NoticeId := NoticeId.mk 3
  let n2 : NoticeId := NoticeId.mk 4
  let owner : OwnerId := OwnerId.mk 1
  let c0 := composedInitial
  let s1 : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk c1 a1 .detachedBatch (some owner) false] } }
  let s2 : ComposedOwnership :=
    { s1 with batches := s1.batches ++
        [{ noticeId := n1, payload := some a1, retired := false }] }
  let s3 : ComposedOwnership :=
    { s2 with ledger := { s2.ledger with credits := s2.ledger.credits ++
        [Credit.mk c2 a2 .detachedBatch (some owner) false] } }
  let s4 : ComposedOwnership :=
    { s3 with batches := s3.batches ++
        [{ noticeId := n2, payload := some a2, retired := false }] }
  have h1 : ComposedStep (.credit (.create c1 a1 .detachedBatch owner)) c0 s1 :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.detach n1 (some a1)) s1 s2 :=
    ComposedStep.detach (by decide) (by
      intro p hp
      injection hp with hp'
      subst hp'
      exact ⟨Credit.mk c1 a1 .detachedBatch (some owner) false,
        by simp [s1, c0, composedInitial, c1, a1], rfl, rfl, by decide⟩)
  have h3 : ComposedStep (.credit (.create c2 a2 .detachedBatch owner)) s2 s3 :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp)
      (by
        intro b hb hret p hp
        simp [s2, s1, c0, composedInitial, n1, a1] at hb
        rcases hb with rfl
        injection hp with hp'
        subst hp'
        exact ⟨Credit.mk c1 a1 .detachedBatch (some owner) false,
          by simp [s2, s1, c0, composedInitial, c1, a1], rfl, rfl, by decide⟩)
  have h4 : ComposedStep (.detach n2 (some a2)) s3 s4 :=
    ComposedStep.detach (by decide) (by
      intro p hp
      injection hp with hp'
      subst hp'
      exact ⟨Credit.mk c2 a2 .detachedBatch (some owner) false,
        by simp [s3, s2, s1, c0, composedInitial, c1, c2, a1, a2], rfl, rfl, by decide⟩)
  have hr : ComposedReachable s4 :=
    ComposedReachable.step (ComposedReachable.step (ComposedReachable.step
      (ComposedReachable.step ComposedReachable.init h1) h2) h3) h4
  refine ⟨s4, a1, a2, c1, c2, n1, n2, by decide, by decide, by decide, hr, by decide,
    by decide, ?_, ?_⟩
  · refine ⟨Credit.mk c1 a1 .detachedBatch (some owner) false, ?_, rfl, rfl, rfl⟩
    simp [s4, s3, s2, s1, c0, composedInitial, c1, c2, a1, a2]
  · refine ⟨Credit.mk c2 a2 .detachedBatch (some owner) false, ?_, rfl, rfl, rfl⟩
    simp [s4, s3, s2, s1, c0, composedInitial, c1, c2, a1, a2]

/-- A shell destroy composed step is blocked while the slot holds a payload. -/
theorem shell_destroy_blocked_while_slot_holds_payload
    {c : ComposedOwnership} (hpayload : c.slot.payloadId.isSome = true) :
    ¬ (∃ d : ComposedOwnership, ComposedStep (.shell .destroy) c d) := by
  rintro ⟨d, step⟩
  cases step with
  | shell hs slotLiveOk =>
      have hlive := slotLiveOk (Or.inl hpayload)
      cases hs with
      | destroy s =>
          have htrue : (ObjState.destroy c.shell).destroyed = true := obj_destroy_destroyed c.shell
          rw [htrue] at hlive
          cases hlive

private theorem destroy_finalize_destroyed (s : ObjState) :
    (s.destroy.finalize).destroyed = true := by
  by_cases hf : s.destroy.finalized = true <;>
    simp [ObjState.finalize, hf, obj_destroy_destroyed]

/-- Positive witness: a claimed slot first runs `teardownBegin`, which keeps the payload,
destroy-pending status and unsafe storage while leaving the shell live; writer relinquishment then
reaches `TeardownQuiescent`, and `teardownFinish` preserves `ComposedInv` and safe-free storage. -/
theorem composed_teardown_writer_handoff_witness :
    ∃ (c cB cQ : ComposedOwnership) (a : PayloadId) (cid : CreditId)
      (writer : WaiterId) (gen : Generation) (owner : OwnerId),
      ComposedReachable c ∧ c.slot.state = .claimed ∧ c.slot.payloadId = some a ∧
        (teardownBegin c).slot.destroyPending = true ∧
        (teardownBegin c).slot.payloadId = some a ∧
        (teardownBegin c).slot.safeFree = false ∧
        (teardownBegin c).slot.state = .claimed ∧
        (teardownBegin c).shell.destroyed = false ∧
        (teardownBegin c).ledger = c.ledger ∧
        (teardownBegin c).shell = c.shell ∧
        (teardownBegin c).batches = c.batches ∧
        ComposedReachable cB ∧ cB = teardownBegin c ∧
        ComposedReachable cQ ∧ TeardownQuiescent cQ ∧
        ComposedInv (teardownFinish cQ) ∧
        (teardownFinish cQ).slot.safeFree = true := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 10
  let writer : WaiterId := WaiterId.mk 0
  let gen : Generation := Generation.mk 1
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk cid a .slotPublication (some owner) false] } }
  let s1 : SlotTable :=
    { slotInitial with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := gen
      drainComplete := false
      safeFree := false }
  let c : ComposedOwnership := { c1s with slot := s1 }
  let cB := teardownBegin c
  let sQ : SlotTable :=
    { cB.slot with
      state := .closed
      marked := false
      initialized := false
      closed := true
      payloadId := none
      claimant := none
      abortedPayload := some (a, owner)
      relinquishOwner := some owner
      destroyPending := false
      discharged := cB.slot.discharged ++ [cB.slot.generation]
      drainComplete := true
      safeFree := true
      unpublishedDrops := cB.slot.unpublishedDrops + 1
      droppedPayloads := cB.slot.droppedPayloads ++ [a] }
  let cQ : ComposedOwnership := { cB with slot := sQ }
  have hmem : Credit.mk cid a .slotPublication (some owner) false ∈
      c.ledger.credits := by
    simp [c, c1s, c0, composedInitial, cid, a]
  have hbound : SlotCreditBound c.ledger s1 :=
    slot_credit_bound_of_mem hmem rfl (Or.inl rfl) (Or.inr rfl)
  have hshell : c.shell.destroyed = false := rfl
  have h1 : ComposedStep (.credit (.create cid a .slotPublication owner)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.slot (.claim writer a)) c1s c :=
    ComposedStep.slot (SlotStep.claim (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound) (by intro _; exact hshell)
  have hr : ComposedReachable c :=
    ComposedReachable.step (ComposedReachable.step ComposedReachable.init h1) h2
  have hboundB : SlotCreditBound c.ledger cB.slot := by
    exact slot_credit_bound_payload_eq (l := c.ledger) hbound (by rfl)
  have hDestroy : SlotStep .destroy c.slot cB.slot := SlotStep.destroy c.slot
  have h3 : ComposedStep (.slot .destroy) c cB :=
    ComposedStep.slot hDestroy
      (by intro p hp; exact slot_credit_bound_payload_eq (l := c.ledger) hbound (by
        cases hp; rfl))
      (by intro _; exact hshell)
  have hrB : ComposedReachable cB := ComposedReachable.step hr h3
  have hRel : SlotStep (.relinquishClaim writer gen owner) cB.slot sQ := by
    refine SlotStep.relinquishClaim (by decide) (by decide) (by decide) (by decide) (by decide)
  have h4 : ComposedStep (.slot (.relinquishClaim writer gen owner)) cB cQ :=
    ComposedStep.slot hRel
      (by intro p hp; cases hp)
      (by intro h; rcases h with h | h <;> cases h)
  have hrQ : ComposedReachable cQ := ComposedReachable.step hrB h4
  have hQ : TeardownQuiescent cQ := by
    refine ⟨?_, ?_, rfl⟩
    · intro h; cases h
    · intro h; cases h
  have hFin := composed_teardown_finish_inv hrQ hQ
  have hSafe : (teardownFinish cQ).slot.safeFree = true := by
    simp [teardownFinish, ComposedOwnership.teardown, cQ, sQ, cB, teardownBegin, c, c1s,
      c0, composedInitial, s1, slotInitial, SlotTable.destroy]
  refine ⟨c, cB, cQ, a, cid, writer, gen, owner, hr, rfl, rfl, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrB, rfl, hrQ, hQ, hFin, hSafe⟩
  · simp [teardownBegin, cB, c, c1s, c0, composedInitial, s1, slotInitial, SlotTable.destroy]
  · simp [teardownBegin, cB, c, c1s, c0, composedInitial, s1, slotInitial, SlotTable.destroy]
  · simp [teardownBegin, cB, c, c1s, c0, composedInitial, s1, slotInitial, SlotTable.destroy]
  · simp [teardownBegin, cB, c, c1s, c0, composedInitial, s1, slotInitial, SlotTable.destroy]
  · rfl
  · rfl
  · rfl
  · rfl

/-- Positive witness: an extracting slot first runs `teardownBegin`, which leaves it extracting
with unsafe storage; the reader's `releaseStorage` reaches quiescence, after which
`teardownFinish` preserves `ComposedInv`. -/
theorem composed_teardown_extraction_finish_witness :
    ∃ (c cB cQ : ComposedOwnership) (a : PayloadId) (cid : CreditId)
      (writer reader : WaiterId) (gen : Generation) (owner : OwnerId),
      ComposedReachable c ∧ c.slot.state = .extracting ∧ c.slot.payloadId = some a ∧
        (teardownBegin c).slot.state = .extracting ∧
        (teardownBegin c).slot.payloadId = some a ∧
        (teardownBegin c).slot.safeFree = false ∧
        (teardownBegin c).shell.destroyed = false ∧
        (teardownBegin c).ledger = c.ledger ∧
        ComposedReachable cB ∧ cB = teardownBegin c ∧
        ComposedReachable cQ ∧ TeardownQuiescent cQ ∧
        ComposedInv (teardownFinish cQ) ∧
        (teardownFinish cQ).slot.safeFree = true := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 10
  let writer : WaiterId := WaiterId.mk 0
  let reader : WaiterId := WaiterId.mk 1
  let gen : Generation := Generation.mk 1
  let c0 := composedInitial
  let cInitial : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk cid a .slotPublication (some owner) false] } }
  let s1 : SlotTable :=
    { slotInitial with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := gen
      drainComplete := false
      safeFree := false }
  let s2 : SlotTable := { s1 with initialized := true }
  let s3 : SlotTable := { s2 with marked := true }
  let s4 : SlotTable :=
    { s3 with
      state := .ready
      claimant := none
      published := 1
      publishedPayloads := [a] }
  let s5 : SlotTable :=
    { s4 with
      state := .extracting
      claimant := some reader
      taken := 1
      takenPayloads := [a]
      discharged := [gen]
      drainComplete := true
      safeFree := false }
  let cClaimed : ComposedOwnership := { cInitial with slot := s1 }
  let cInit : ComposedOwnership := { cClaimed with slot := s2 }
  let cMarked : ComposedOwnership := { cInit with slot := s3 }
  let cReady : ComposedOwnership := { cMarked with slot := s4 }
  let c : ComposedOwnership := { cReady with slot := s5 }
  let cB := teardownBegin c
  let sQ : SlotTable :=
    { cB.slot with
      state := .closed
      marked := false
      initialized := false
      closed := true
      payloadId := none
      claimant := none
      drainComplete := true
      safeFree := true }
  let cQ : ComposedOwnership := { cB with slot := sQ }
  have hmem : Credit.mk cid a .slotPublication (some owner) false ∈
      cInitial.ledger.credits := by
    simp [cInitial, c0, composedInitial, cid, a]
  have hbound1 : SlotCreditBound cInitial.ledger s1 :=
    slot_credit_bound_of_mem hmem rfl (Or.inl rfl) (Or.inr rfl)
  have hbound2 : SlotCreditBound cClaimed.ledger s2 :=
    slot_credit_bound_payload_eq (l := cInitial.ledger) hbound1 rfl
  have hbound3 : SlotCreditBound cInit.ledger s3 :=
    slot_credit_bound_payload_eq (l := cClaimed.ledger) hbound2 rfl
  have hbound4 : SlotCreditBound cMarked.ledger s4 :=
    slot_credit_bound_payload_eq (l := cInit.ledger) hbound3 rfl
  have hbound5 : SlotCreditBound cReady.ledger s5 :=
    slot_credit_bound_payload_eq (l := cMarked.ledger) hbound4 rfl
  have hshell : cInitial.shell.destroyed = false := rfl
  have h1 : ComposedStep (.credit (.create cid a .slotPublication owner)) c0 cInitial :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.slot (.claim writer a)) cInitial cClaimed :=
    ComposedStep.slot (SlotStep.claim (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound1) (by intro _; exact hshell)
  have h3 : ComposedStep (.slot (.initPayload writer gen)) cClaimed cInit :=
    ComposedStep.slot (SlotStep.initPayload (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound2) (by intro _; exact hshell)
  have h4 : ComposedStep (.slot (.mark writer gen)) cInit cMarked :=
    ComposedStep.slot (SlotStep.mark (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound3) (by intro _; exact hshell)
  have h5 : ComposedStep (.slot (.publish writer gen)) cMarked cReady :=
    ComposedStep.slot (SlotStep.publish (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound4) (by intro _; exact hshell)
  have h6 : ComposedStep (.slot (.take reader)) cReady c :=
    ComposedStep.slot (SlotStep.take (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound5) (by intro _; exact hshell)
  have hr : ComposedReachable c :=
    ComposedReachable.step (ComposedReachable.step (ComposedReachable.step
      (ComposedReachable.step (ComposedReachable.step
        (ComposedReachable.step ComposedReachable.init h1) h2) h3) h4) h5) h6
  have hDestroy : SlotStep .destroy c.slot cB.slot := SlotStep.destroy c.slot
  have h7 : ComposedStep (.slot .destroy) c cB :=
    ComposedStep.slot hDestroy
      (by intro p hp; exact slot_credit_bound_payload_eq (l := c.ledger) hbound5 (by
        cases hp; rfl))
      (by intro _; exact hshell)
  have hrB : ComposedReachable cB := ComposedReachable.step hr h7
  have hRel : SlotStep (.releaseStorage reader gen) cB.slot sQ := by
    refine SlotStep.releaseStorage (by decide) (by decide) (by decide)
  have h8 : ComposedStep (.slot (.releaseStorage reader gen)) cB cQ :=
    ComposedStep.slot hRel
      (by intro p hp; cases hp)
      (by intro h; rcases h with h | h <;> cases h)
  have hrQ : ComposedReachable cQ := ComposedReachable.step hrB h8
  have hQ : TeardownQuiescent cQ := by
    refine ⟨?_, ?_, rfl⟩
    · intro h; cases h
    · intro h; cases h
  have hFin := composed_teardown_finish_inv hrQ hQ
  have hSafe : (teardownFinish cQ).slot.safeFree = true := by
    simp [teardownFinish, ComposedOwnership.teardown, cQ, sQ, cB, teardownBegin, c,
      cReady, cMarked, cInit, cClaimed, cInitial, c0, composedInitial, s1, s2, s3, s4,
      s5, slotInitial, SlotTable.destroy]
  refine ⟨c, cB, cQ, a, cid, writer, reader, gen, owner, hr, rfl, rfl,
    ?_, ?_, ?_, ?_, ?_, hrB, rfl, hrQ, hQ, hFin, hSafe⟩
  · simp [teardownBegin, cB, c, cReady, cMarked, cInit, cClaimed, cInitial, c0,
      composedInitial, s1, s2, s3, s4, s5, slotInitial, SlotTable.destroy]
  · simp [teardownBegin, cB, c, cReady, cMarked, cInit, cClaimed, cInitial, c0,
      composedInitial, s1, s2, s3, s4, s5, slotInitial, SlotTable.destroy]
  · simp [teardownBegin, cB, c, cReady, cMarked, cInit, cClaimed, cInitial, c0,
      composedInitial, s1, s2, s3, s4, s5, slotInitial, SlotTable.destroy]
  · rfl
  · rfl

/-- Direct raw teardown of a reachable claimed slot fails both quiescence and the composed
invariant: writer relinquishment first is required. -/
theorem composed_raw_teardown_claimed_breaks_inv :
    ∃ (c : ComposedOwnership) (a : PayloadId) (cid : CreditId) (writer : WaiterId),
      ComposedReachable c ∧ c.slot.state = .claimed ∧ c.slot.payloadId = some a ∧
        ¬ TeardownQuiescent c ∧ ¬ ComposedInv c.teardown := by
  let a : PayloadId := PayloadId.mk 1
  let cid : CreditId := CreditId.mk 1
  let owner : OwnerId := OwnerId.mk 10
  let writer : WaiterId := WaiterId.mk 0
  let gen : Generation := Generation.mk 1
  let c0 := composedInitial
  let c1s : ComposedOwnership :=
    { c0 with ledger := { c0.ledger with credits := c0.ledger.credits ++
        [Credit.mk cid a .slotPublication (some owner) false] } }
  let s1 : SlotTable :=
    { slotInitial with
      state := .claimed
      payloadId := some a
      claimant := some writer
      generation := gen
      drainComplete := false
      safeFree := false }
  let c : ComposedOwnership := { c1s with slot := s1 }
  have hmem : Credit.mk cid a .slotPublication (some owner) false ∈
      c.ledger.credits := by
    simp [c, c1s, c0, composedInitial, cid, a]
  have hbound : SlotCreditBound c.ledger s1 :=
    slot_credit_bound_of_mem hmem rfl (Or.inl rfl) (Or.inr rfl)
  have hshell : c.shell.destroyed = false := rfl
  have h1 : ComposedStep (.credit (.create cid a .slotPublication owner)) c0 c1s :=
    ComposedStep.credit (CreditStep.create (by decide) (by decide))
      (by intro p hp; cases hp) (by intro b hb; cases hb)
  have h2 : ComposedStep (.slot (.claim writer a)) c1s c :=
    ComposedStep.slot (SlotStep.claim (by decide) (by decide) (by decide) (by decide))
      (by intro _ _; exact hbound) (by intro _; exact hshell)
  have hr : ComposedReachable c :=
    ComposedReachable.step (ComposedReachable.step ComposedReachable.init h1) h2
  have hnotQ : ¬ TeardownQuiescent c := by
    intro q
    exact q.1 rfl
  have hnotInv : ¬ ComposedInv c.teardown := by
    intro hinv
    have hstate : c.teardown.slot.state = .claimed := by
      simp [ComposedOwnership.teardown, c, c1s, c0, composedInitial, s1, slotInitial,
        SlotTable.destroy]
    have hslive := hinv.claimed_live_shell hstate
    have hdead : c.teardown.shell.destroyed = true := by
      unfold ComposedOwnership.teardown
      by_cases hq : c.shell.refs = 0 ∧ c.shell.pins = 0
      · simp [hq, destroy_finalize_destroyed]
      · simp [hq, obj_destroy_destroyed]
    rw [hdead] at hslive
    cases hslive
  exact ⟨c, a, cid, writer, hr, rfl, rfl, hnotQ, hnotInv⟩

theorem unpin_allowed_after_destroy {s : ObjState} {id : PinId}
    (notFinal : s.finalized = false)
    (found : ∃ a ∈ s.pinAuthorities, a.id = id) :
    ∃ t, ObjStep (.unpin id) s t :=
  ⟨_, ObjStep.unpin notFinal found⟩

/-- A named pin authority acquired before destroy remains returnable by `unpin` after the
destroy tombstone is set, as long as the shell is not finalized. -/
theorem pin_return_after_destroy_witness :
    ∃ (d s : ObjState) (id : PinId) (owner : OwnerId),
      ObjReachable d ∧ ObjInv d ∧ d.destroyed = true ∧ d.finalized = false ∧ d.pins = 1 ∧
        ObjStep (.unpin id) d s ∧ s.pins = 0 ∧ s.pinAuthorities = [] ∧
        s.destroyed = true ∧ s.finalized = false := by
  let id : PinId := PinId.mk 1
  let owner : OwnerId := OwnerId.mk 1
  let s0 := objInitial
  let s1 : ObjState :=
    { s0 with pins := s0.pins + 1
              pinAuthorities := s0.pinAuthorities ++ [{ id := id, owner := owner }] }
  let d : ObjState := s1.destroy
  let s : ObjState :=
    { d with pins := d.pins - 1
             pinAuthorities := removePinAuthority d.pinAuthorities id }
  have h1 : ObjReachable s1 :=
    ObjReachable.step ObjReachable.init
      (ObjStep.pin (id := id) (owner := owner) (by decide) (by decide) (by decide) (by decide))
  have h2 : ObjReachable d := ObjReachable.step h1 (ObjStep.destroy s1)
  have hstep : ObjStep (.unpin id) d s := ObjStep.unpin (id := id) (by decide) (by decide)
  refine ⟨d, s, id, owner, h2, obj_reachable_inv h2, by decide, by decide, by decide,
    hstep, by decide, by decide, by decide, by decide⟩

theorem zero_ref_access_refused {s : ObjState} {op : ObjOp}
    (zero : s.refs = 0) (noPin : s.pins = 0)
    (access : op = .mark ∨ op = .initPayload ∨ op = .publish) :
    ∀ t, ¬ ObjStep op s t := by
  intro t h
  cases h with
  | mark _ auth =>
      rcases access with ha | ha | ha <;> cases ha <;>
        (rcases auth with hr | hp <;> omega)
  | initPayload _ auth =>
      rcases access with ha | ha | ha <;> cases ha <;>
        (rcases auth with hr | hp <;> omega)
  | publish _ _ _ _ auth =>
      rcases access with ha | ha | ha <;> cases ha <;>
        (rcases auth with hr | hp <;> omega)
  | pin _ _ _ _ =>
      rcases access with ha | ha | ha <;> cases ha
  | unpin _ _ =>
      rcases access with ha | ha | ha <;> cases ha
  | retain _ _ _ =>
      rcases access with ha | ha | ha <;> cases ha
  | release _ _ =>
      rcases access with ha | ha | ha <;> cases ha
  | destroy _ =>
      rcases access with ha | ha | ha <;> cases ha
  | finalize _ _ =>
      rcases access with ha | ha | ha <;> cases ha

/-- Regression witness: a reachable zero-reference, unpinned object refuses mark, payload
initialization and publication; the object cannot be resurrected without authority. -/
theorem zero_ref_unpinned_access_refused :
    ∃ s : ObjState,
      ObjReachable s ∧ s.refs = 0 ∧ s.pins = 0 ∧
        ¬ (∃ t, ObjStep .mark s t) ∧
        ¬ (∃ t, ObjStep .initPayload s t) ∧
        ¬ (∃ t, ObjStep .publish s t) := by
  let s0 := objInitial
  let s1 : ObjState := { s0 with refs := s0.refs - 1 }
  have h1 : ObjReachable s1 :=
    ObjReachable.step ObjReachable.init (ObjStep.release (by decide) (by decide))
  refine ⟨s1, h1, by decide, by decide, ?_, ?_, ?_⟩
  · rintro ⟨t, h⟩
    exact zero_ref_access_refused (s := s1) (op := .mark)
      (by decide) (by decide) (Or.inl rfl) t h
  · rintro ⟨t, h⟩
    exact zero_ref_access_refused (s := s1) (op := .initPayload)
      (by decide) (by decide) (Or.inr (Or.inl rfl)) t h
  · rintro ⟨t, h⟩
    exact zero_ref_access_refused (s := s1) (op := .publish)
      (by decide) (by decide) (Or.inr (Or.inr rfl)) t h

theorem consumed_target_creation_refused
    (l : CreditLedger) (id : CreditId) (p : PayloadId) (o : OwnerId) :
    ∀ l', ¬ CreditStep (.create id p .consumed o) l l' := by
  intro l' h
  cases h with
  | create _ notConsumed => exact notConsumed rfl

theorem nonconsumed_target_creation_witness :
    ∃ l l' : CreditLedger, CreditLedgerReachable l ∧
      CreditStep (.create (CreditId.mk 1) (PayloadId.mk 1) .storedForPublication
        (OwnerId.mk 1)) l l' ∧
      (∃ c ∈ l'.credits, c.id = CreditId.mk 1 ∧ c.consumed = false) := by
  let l : CreditLedger := creditLedgerInitial
  let l' : CreditLedger := { l with credits := l.credits ++
    [{ id := CreditId.mk 1, objectId := PayloadId.mk 1,
       target := .storedForPublication, owner := some (OwnerId.mk 1), consumed := false }] }
  have h : CreditStep (.create (CreditId.mk 1) (PayloadId.mk 1) .storedForPublication
      (OwnerId.mk 1)) l l' :=
    CreditStep.create (by decide) (by decide)
  refine ⟨l, l', CreditLedgerReachable.init, h, ?_⟩
  refine ⟨{ id := CreditId.mk 1, objectId := PayloadId.mk 1,
            target := .storedForPublication, owner := some (OwnerId.mk 1), consumed := false }, ?_, rfl, rfl⟩
  simp [l', l, creditLedgerInitial]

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
  /-- Closed by a close batch without taking or cancelling. -/
  | closed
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
  | commitReadyParkedOwnerlessStrict {s : WakeState}
      (parked : s.waiter = some { phase := .parked, owner := none })
      (notReady : s.ready = false)
      (policy : s.policy = .strict) :
      WakeStep .commitReady s
        { s with ready := true
                 waiter := some { phase := .taken, owner := none } }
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
  | wakeSharedOwnerless {s : WakeState}
      (parked : s.waiter = some { phase := .parked, owner := none })
      (policy : s.policy = .fallback) :
      WakeStep .wakeShared s
        { s with waiter := some { phase := .taken, owner := none }
                 fallbackWakes := s.fallbackWakes + 1 }
  | wakeSharedOwnerRouteRefused {s : WakeState} {owner : Nat}
      (parked : s.waiter = some { phase := .parked, owner := some owner }) :
      WakeStep .wakeShared s
        { s with waiter := some { phase := .taken, owner := some owner }
                 refusedOwnerWakes := s.refusedOwnerWakes + 1 }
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
    (WakeStep.wakeSharedOwnerless (by decide) (by decide))

/-- Positive witness: a strict ownerless parked waiter has a legal commit, detaching to taken
without counting a shared fallback wake. -/
theorem wake_strict_ownerless_commit_witness :
    ∃ s : WakeState,
      WakeReachable s ∧ s.policy = .strict ∧ s.ready = true ∧
        s.waiterPhase = some .taken ∧ s.fallbackWakes = 0 := by
  let s0 := wakeInitial
  let s1 : WakeState := { s0 with policy := .strict }
  let s2 : WakeState :=
    { s1 with waiter := some { phase := .preparing, owner := none } }
  let s3 : WakeState :=
    { s2 with waiter := some { phase := .parked, owner := none } }
  let s4 : WakeState :=
    { s3 with ready := true
              waiter := some { phase := .taken, owner := none } }
  have hclean : RoutePolicy.strict = RoutePolicy.strict → s0.fallbackWakes = 0 := by
    intro _; decide
  have h : WakeReachable s4 :=
    WakeReachable.step (WakeReachable.step (WakeReachable.step (WakeReachable.step
      WakeReachable.init
      (WakeStep.configure (p := .strict) (by decide) hclean))
      (WakeStep.register (owner := none) (by decide)))
      (WakeStep.park (by decide) (by decide)))
      (WakeStep.commitReadyParkedOwnerlessStrict (by decide) (by decide) (by decide))
  refine ⟨s4, h, by decide, by decide, by decide, by decide⟩

/-- A shared wake does not silently bypass an existing owner route: it records a refusal and
never counts a shared fallback wake. -/
theorem wake_shared_refuses_owner_route {s t : WakeState} {owner : Nat}
    (parked : s.waiter = some { phase := .parked, owner := some owner })
    (h : WakeStep .wakeShared s t) :
    t.waiterPhase = some .taken ∧
      t.refusedOwnerWakes = s.refusedOwnerWakes + 1 ∧
      t.fallbackWakes = s.fallbackWakes := by
  cases h with
  | wakeSharedOwnerless parkedNone _ => simp [parked] at parkedNone
  | wakeSharedOwnerRouteRefused _ => exact ⟨rfl, rfl, rfl⟩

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

/-! ## Multi-waiter wake protocol: detached notices, generations and owner admission -/

/-- The Lean resolution outcome for a detached notice after the native lock is released. -/
inductive ResolutionOutcome where
  /-- The recorded owner route accepted the notification. -/
  | accepted
  /-- The generic fallback route delivered the notification. -/
  | fallback
  /-- A strict owner route refused the notification; nothing was rolled back. -/
  | strictRefused
deriving DecidableEq, Repr

/-- One registered waiter attempt with its identity, route owner, policy and fresh generation. -/
structure WakeProtoWaiter where
  id : WaiterId
  phase : WaiterPhase := .preparing
  owner : Option OwnerId := none
  policy : RoutePolicy := .fallback
  generation : Generation := Generation.mk 0
deriving DecidableEq, Repr

/-- A waiter entry captured in a detached notice batch, with its own disposition and its named
cleanup owner on strict refusal. Each captured attempt carries its own responsibility; a batch is
not collapsed to one status. -/
inductive RetireCause where
  | closed
  | cancelled
  | superseded
deriving DecidableEq, Repr

structure DetachedWaiter where
  waiterId : WaiterId
  owner : Option OwnerId
  policy : RoutePolicy
  generation : Generation
  resolution : Option ResolutionOutcome := none
  retired : Bool := false
  cleanupOwner : Option OwnerId := none
  retireCause : Option RetireCause := none
deriving DecidableEq, Repr

@[expose] def DetachedWaiter.isOutstanding (dw : DetachedWaiter) : Bool :=
  dw.resolution.isNone && !dw.retired

@[expose] def DetachedWaiter.isDelivered (dw : DetachedWaiter) : Bool :=
  dw.resolution.isSome

@[expose] def DetachedWaiter.isRetired (dw : DetachedWaiter) : Bool :=
  dw.resolution.isNone && dw.retired

/-- Notice status: still detached awaiting resolution, delivered with one resolution outcome, or
explicitly retired (cancellation/cleanup/close). A notice leaves `detached` at most once. -/
inductive NoticeStatus where
  | detached
  | delivered (outcome : ResolutionOutcome)
  | retired
deriving DecidableEq, Repr

/-- A uniquely identified detached notice/batch. `waiters` records the waiter identities and
generations captured at commit or close time. -/
structure WakeNotice where
  noticeId : NoticeId
  payload : Option PayloadId := none
  waiters : List DetachedWaiter := []
  status : NoticeStatus := .detached
deriving DecidableEq, Repr

/-- Multi-waiter wake protocol state. The single-waiter `WakeState` above is a local-safety
projection retaining at most one waiter; this state generalizes to multiple waiters, detached
notices, generations and owner admission/stop cleanup ownership. -/
structure WakeProtoState where
  committed : Bool := false
  ready : Bool := false
  committedPayload : Option PayloadId := none
  taken : List (WaiterId × PayloadId) := []
  waiters : List WakeProtoWaiter := []
  notices : List WakeNotice := []
  nextNoticeId : Nat := 0
  generationCounter : Nat := 0
  admittedOwners : List OwnerId := []
  stoppedOwners : List (OwnerId × OwnerId) := []
  sharedWakeWakes : Nat := 0
  sharedWakeRefusals : Nat := 0
  closePhase : ClosePhase := .open
deriving DecidableEq, Repr

def wakeProtoInitial : WakeProtoState := {}

def WakeProtoState.waiterIds (s : WakeProtoState) : List WaiterId :=
  s.waiters.map WakeProtoWaiter.id

def WakeProtoState.allNoticeIds (s : WakeProtoState) : List NoticeId :=
  s.notices.map WakeNotice.noticeId

def WakeProtoState.detachedIds (s : WakeProtoState) : List NoticeId :=
  (s.notices.filter (fun n => n.status = .detached)).map WakeNotice.noticeId

def WakeProtoState.deliveredIds (s : WakeProtoState) : List NoticeId :=
  (s.notices.filter (fun n => match n.status with | .delivered _ => true | _ => false)).map
    WakeNotice.noticeId

def WakeProtoState.retiredIds (s : WakeProtoState) : List NoticeId :=
  (s.notices.filter (fun n => n.status = .retired)).map WakeNotice.noticeId

/-- A detached waiter projection of a parked waiter. -/
def WakeProtoWaiter.detached? (w : WakeProtoWaiter) : Option DetachedWaiter :=
  if w.phase = .parked then
    some { waiterId := w.id, owner := w.owner, policy := w.policy, generation := w.generation }
  else none

/-- All currently parked waiters captured into a notice batch. -/
def detachedParked (ws : List WakeProtoWaiter) : List DetachedWaiter :=
  ws.filterMap WakeProtoWaiter.detached?

/-- Mark every parked waiter taken in one atomic commit/close step. -/
def markParkedTaken (ws : List WakeProtoWaiter) : List WakeProtoWaiter :=
  ws.map fun w => if w.phase = .parked then { w with phase := .taken } else w

def updateWaiterPhase (ws : List WakeProtoWaiter) (wid : WaiterId) (phase : WaiterPhase) :
    List WakeProtoWaiter :=
  ws.map fun w => if w.id = wid then { w with phase := phase } else w

def updateWaiterRepark (ws : List WakeProtoWaiter) (wid : WaiterId) (gen : Generation) :
    List WakeProtoWaiter :=
  ws.map fun w => if w.id = wid then { w with phase := .parked, generation := gen } else w

private theorem mem_updateWaiterPhase_eq {ws : List WakeProtoWaiter} {wid : WaiterId}
    {phase : WaiterPhase} {w : WakeProtoWaiter} (hmem : w ∈ ws) (hid : w.id = wid) :
    ({ w with phase := phase } : WakeProtoWaiter) ∈ updateWaiterPhase ws wid phase := by
  unfold updateWaiterPhase
  exact List.mem_map.mpr ⟨w, hmem, by simp [hid]⟩

private theorem mem_updateWaiterPhase_ne {ws : List WakeProtoWaiter} {wid : WaiterId}
    {phase : WaiterPhase} {w : WakeProtoWaiter} (hmem : w ∈ ws) (hne : w.id ≠ wid) :
    w ∈ updateWaiterPhase ws wid phase := by
  unfold updateWaiterPhase
  exact List.mem_map.mpr ⟨w, hmem, by simp [hne]⟩

private theorem mem_markParkedTaken {ws : List WakeProtoWaiter} {w : WakeProtoWaiter}
    (hmem : w ∈ ws) (hpark : w.phase = .parked) :
    ({ w with phase := .taken } : WakeProtoWaiter) ∈ markParkedTaken ws := by
  unfold markParkedTaken
  exact List.mem_map.mpr ⟨w, hmem, by simp [hpark]⟩

private theorem mem_updateWaiterRepark_eq {ws : List WakeProtoWaiter} {wid : WaiterId}
    {gen : Generation} {w : WakeProtoWaiter} (hmem : w ∈ ws) (hid : w.id = wid) :
    ({ w with phase := .parked, generation := gen } : WakeProtoWaiter) ∈
      updateWaiterRepark ws wid gen := by
  unfold updateWaiterRepark
  exact List.mem_map.mpr ⟨w, hmem, by simp [hid]⟩

private theorem mem_updateWaiterRepark_ne {ws : List WakeProtoWaiter} {wid : WaiterId}
    {gen : Generation} {w : WakeProtoWaiter} (hmem : w ∈ ws) (hne : w.id ≠ wid) :
    w ∈ updateWaiterRepark ws wid gen := by
  unfold updateWaiterRepark
  exact List.mem_map.mpr ⟨w, hmem, by simp [hne]⟩

/-- Apply a whole-notice outcome to every captured entry, preserving any already resolved entry. -/
def resolveDetachedEntries (dws : List DetachedWaiter) (outcome : ResolutionOutcome) :
    List DetachedWaiter :=
  dws.map fun dw =>
    if dw.resolution.isNone ∧ dw.retired = false then { dw with resolution := some outcome } else dw

/-- Retire every still-outstanding captured entry; delivered entries keep their disposition. -/
def retireDetachedEntries (dws : List DetachedWaiter) (cause : RetireCause := .closed) :
    List DetachedWaiter :=
  dws.map fun dw =>
    if dw.resolution.isNone then { dw with retired := true, retireCause := some cause } else dw

/-- Resolve one captured entry by exact `(waiterId, generation)` pair and record its named cleanup
owner on strict refusal. -/
def resolveDetachedEntry (dws : List DetachedWaiter) (wid : WaiterId) (gen : Generation)
    (outcome : ResolutionOutcome) (cleanup : Option OwnerId) : List DetachedWaiter :=
  dws.map fun dw =>
    if dw.waiterId = wid ∧ dw.generation = gen ∧ dw.resolution.isNone ∧ dw.retired = false then
      { dw with resolution := some outcome, cleanupOwner := cleanup }
    else dw

def WakeProtoState.resolveNotice (s : WakeProtoState) (nid : NoticeId)
    (outcome : ResolutionOutcome) : List WakeNotice :=
  s.notices.map fun n =>
    if n.noticeId = nid then
      { n with status := .delivered outcome
               waiters := resolveDetachedEntries n.waiters outcome }
    else n

def WakeProtoState.resolveNoticeEntry (s : WakeProtoState) (nid : NoticeId) (wid : WaiterId)
    (gen : Generation) (outcome : ResolutionOutcome) (cleanup : Option OwnerId) :
    List WakeNotice :=
  s.notices.map fun n =>
    if n.noticeId = nid then
      { n with waiters := resolveDetachedEntry n.waiters wid gen outcome cleanup }
    else n

def WakeProtoState.retireNotice (s : WakeProtoState) (nid : NoticeId)
    (cause : RetireCause := .closed) : List WakeNotice :=
  s.notices.map fun n =>
    if n.noticeId = nid then
      { n with status := .retired, waiters := retireDetachedEntries n.waiters cause }
    else n

private theorem resolveNotice_noticeIds (s : WakeProtoState) (nid : NoticeId)
    (outcome : ResolutionOutcome) :
    (s.resolveNotice nid outcome).map WakeNotice.noticeId = s.notices.map WakeNotice.noticeId := by
  unfold WakeProtoState.resolveNotice
  rw [List.map_map]
  congr 1
  funext n
  by_cases h : n.noticeId = nid <;> simp [h]

private theorem retireNotice_noticeIds (s : WakeProtoState) (nid : NoticeId)
    (cause : RetireCause := .closed) :
    (s.retireNotice nid cause).map WakeNotice.noticeId = s.notices.map WakeNotice.noticeId := by
  unfold WakeProtoState.retireNotice
  rw [List.map_map]
  congr 1
  funext n
  by_cases h : n.noticeId = nid <;> simp [h]

private theorem resolveNoticeEntry_noticeIds (s : WakeProtoState) (nid : NoticeId) (wid : WaiterId)
    (gen : Generation) (outcome : ResolutionOutcome) (cleanup : Option OwnerId) :
    (s.resolveNoticeEntry nid wid gen outcome cleanup).map WakeNotice.noticeId =
      s.notices.map WakeNotice.noticeId := by
  unfold WakeProtoState.resolveNoticeEntry
  rw [List.map_map]
  congr 1
  funext n
  by_cases h : n.noticeId = nid <;> simp [h]

private theorem mem_detachedIds_iff {s : WakeProtoState} {nid : NoticeId} :
    nid ∈ s.detachedIds ↔ ∃ n ∈ s.notices, n.noticeId = nid ∧ n.status = .detached := by
  unfold WakeProtoState.detachedIds
  constructor
  · intro h
    simp only [List.mem_map] at h
    rcases h with ⟨n, hn, rfl⟩
    simp only [List.mem_filter] at hn
    exact ⟨n, hn.1, rfl, by simpa using hn.2⟩
  · intro h
    rcases h with ⟨n, hn, hid, hst⟩
    simp only [List.mem_map]
    refine ⟨n, ?_, hid⟩
    simp [hn, hst]

private theorem mem_deliveredIds_iff {s : WakeProtoState} {nid : NoticeId} :
    nid ∈ s.deliveredIds ↔
      ∃ n ∈ s.notices, n.noticeId = nid ∧ ∃ o, n.status = .delivered o := by
  unfold WakeProtoState.deliveredIds
  constructor
  · intro h
    simp only [List.mem_map] at h
    rcases h with ⟨n, hn, rfl⟩
    simp only [List.mem_filter] at hn
    cases hs : n.status with
    | detached => simp [hs] at hn
    | delivered o => exact ⟨n, hn.1, rfl, o, hs⟩
    | retired => simp [hs] at hn
  · intro h
    rcases h with ⟨n, hn, hid, o, hst⟩
    simp only [List.mem_map]
    refine ⟨n, ?_, hid⟩
    simp [hn, hst]

private theorem detach_after_resolve_not_mem (s : WakeProtoState) (nid : NoticeId)
    (outcome : ResolutionOutcome) :
    nid ∉ ({ s with notices := s.resolveNotice nid outcome } : WakeProtoState).detachedIds := by
  intro hmem
  rw [mem_detachedIds_iff] at hmem
  rcases hmem with ⟨m, hm, hmid, hstat⟩
  unfold WakeProtoState.resolveNotice at hm
  simp only [List.mem_map] at hm
  rcases hm with ⟨m0, hm0, rfl⟩
  by_cases hh : m0.noticeId = nid
  · simp [hh] at hstat
  · simp [hh] at hmid

private theorem delivered_mem_after_resolve (s : WakeProtoState) (nid : NoticeId)
    (outcome : ResolutionOutcome)
    (found : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.status = .detached) :
    nid ∈ ({ s with notices := s.resolveNotice nid outcome } : WakeProtoState).deliveredIds := by
  rw [mem_deliveredIds_iff]
  rcases found with ⟨n, hn, hid, hstatus⟩
  let resolved : WakeNotice :=
    { n with status := .delivered outcome, waiters := resolveDetachedEntries n.waiters outcome }
  refine ⟨resolved, ?_, hid, outcome, rfl⟩
  unfold WakeProtoState.resolveNotice
  simp only [List.mem_map]
  refine ⟨n, hn, ?_⟩
  simp [hid, resolved]

/-- Owner admission predicate: an admitted owner that has not been stopped. -/
abbrev WakeProtoState.ownerAllowed (s : WakeProtoState) (owner : OwnerId) : Prop :=
  owner ∈ s.admittedOwners ∧ owner ∉ s.stoppedOwners.map Prod.fst

/-- Owner-route admission predicate for an optional owner: an ownerless route is always allowed;
an owner route requires an admitted, not stopped owner. -/
abbrev WakeProtoState.ownerAllowedOpt (s : WakeProtoState) (owner : Option OwnerId) : Prop :=
  match owner with
  | none => True
  | some o => s.ownerAllowed o

instance decidableOwnerAllowed (s : WakeProtoState) (o : OwnerId) :
    Decidable (s.ownerAllowed o) :=
  inferInstanceAs (Decidable (o ∈ s.admittedOwners ∧ o ∉ s.stoppedOwners.map Prod.fst))

instance decidableOwnerAllowedOpt (s : WakeProtoState) (o : Option OwnerId) :
    Decidable (s.ownerAllowedOpt o) := by
  cases o with
  | none => unfold WakeProtoState.ownerAllowedOpt; infer_instance
  | some x => unfold WakeProtoState.ownerAllowedOpt; infer_instance

/-- Decidable test for whether a captured entry may receive an outcome under its route policy and
recorded stop/cleanup ownership. -/
@[expose] def WakeProtoState.entryAllowsBool (s : WakeProtoState) (dw : DetachedWaiter)
    (outcome : ResolutionOutcome) : Bool :=
  match outcome with
  | .accepted => decide (s.ownerAllowedOpt dw.owner)
  | .fallback => decide (dw.policy = .fallback)
  | .strictRefused =>
      decide (dw.policy = .strict) &&
        s.stoppedOwners.any (fun pair => decide (dw.owner = some pair.1))

/-- Whether a captured entry may receive a resolution outcome under its route policy and the
recorded stop/cleanup ownership. A strict route never falls back to shared, a fallback outcome
requires the fallback policy, and a strict refusal requires the captured owner to be stopped. -/
@[expose] def WakeProtoState.entryAllows (s : WakeProtoState) (dw : DetachedWaiter)
    (outcome : ResolutionOutcome) : Prop :=
  s.entryAllowsBool dw outcome = true

/-- Whole-notice resolution is legal only when every captured entry allows the outcome. -/
@[expose] def WakeProtoState.noticeAllows (s : WakeProtoState) (n : WakeNotice)
    (outcome : ResolutionOutcome) : Prop :=
  n.waiters.all (fun dw => s.entryAllowsBool dw outcome) = true

instance decidableEntryAllows (s : WakeProtoState) (dw : DetachedWaiter)
    (outcome : ResolutionOutcome) : Decidable (s.entryAllows dw outcome) :=
  inferInstanceAs (Decidable (s.entryAllowsBool dw outcome = true))

instance decidableNoticeAllows (s : WakeProtoState) (n : WakeNotice)
    (outcome : ResolutionOutcome) : Decidable (s.noticeAllows n outcome) :=
  inferInstanceAs (Decidable (n.waiters.all (fun dw => s.entryAllowsBool dw outcome) = true))

def WakeProtoState.ownerAllowedBool (s : WakeProtoState) (owner : OwnerId) : Bool :=
  decide (s.ownerAllowed owner)

def WakeProtoState.ownerAllowedOptBool (s : WakeProtoState) : Option OwnerId → Bool
  | none => true
  | some o => s.ownerAllowedBool o

/-- A legal parked route: a parked waiter whose recorded owner (if any) is admitted and not
stopped. Both fallback and strict policies, and ownerless routes, are legal parked routes. -/
def WakeProtoState.LegalParked (s : WakeProtoState) (w : WakeProtoWaiter) : Prop :=
  w ∈ s.waiters ∧ w.phase = .parked ∧ s.ownerAllowedOpt w.owner ∧
    (w.policy = .fallback ∨ w.policy = .strict)

inductive WakeProtoOp where
  | admitOwner (owner : OwnerId)
  | stopOwner (owner : OwnerId) (cleanup : OwnerId)
  | register (wid : WaiterId) (owner : Option OwnerId) (policy : RoutePolicy)
  | park (wid : WaiterId)
  | cancel (wid : WaiterId)
  | repark (wid : WaiterId)
  | commit (pid : PayloadId)
  | resolve (nid : NoticeId) (outcome : ResolutionOutcome)
  | resolveEntry (nid : NoticeId) (wid : WaiterId) (gen : Generation)
      (outcome : ResolutionOutcome) (cleanup : Option OwnerId)
  | retire (nid : NoticeId) (cause : RetireCause)
  | settleWaiter (nid : NoticeId) (wid : WaiterId) (gen : Generation)
  | take (wid : WaiterId) (pid : PayloadId)
  | close
  | settleClose
  | wakeShared (wid : WaiterId)
deriving DecidableEq, Repr

/-- Multi-waiter wake transitions. A native commit under the lock detaches a uniquely identified
notice/batch for every parked waiter and performs no Lean resolution; `resolve`/`retire` are the
after-unlock Lean steps. Re-parking allocates a fresh generation. -/
inductive WakeProtoStep : WakeProtoOp → WakeProtoState → WakeProtoState → Prop where
  | admitOwner {s : WakeProtoState} {owner : OwnerId} (fresh : owner ∉ s.admittedOwners) :
      WakeProtoStep (.admitOwner owner) s
        { s with admittedOwners := s.admittedOwners ++ [owner] }
  | stopOwner {s : WakeProtoState} {owner cleanup : OwnerId}
      (admitted : owner ∈ s.admittedOwners) (cleanupAdmitted : cleanup ∈ s.admittedOwners)
      (notStopped : owner ∉ s.stoppedOwners.map Prod.fst) :
      WakeProtoStep (.stopOwner owner cleanup) s
        { s with stoppedOwners := s.stoppedOwners ++ [(owner, cleanup)] }
  | register {s : WakeProtoState} {wid : WaiterId} {owner : Option OwnerId}
      {policy : RoutePolicy}
      (openPhase : s.closePhase = .open)
      (fresh : wid ∉ s.waiterIds)
      (ownerOk : s.ownerAllowedOptBool owner = true) :
      WakeProtoStep (.register wid owner policy) s
        { s with waiters := s.waiters ++
            [{ id := wid, phase := .preparing, owner := owner, policy := policy,
               generation := Generation.mk s.generationCounter }]
                 generationCounter := s.generationCounter + 1 }
  | park {s : WakeProtoState} {wid : WaiterId}
      (openPhase : s.closePhase = .open)
      (found : ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .preparing ∧
        s.ownerAllowedOptBool w.owner = true)
      (notReady : s.ready = false) :
      WakeProtoStep (.park wid) s
        { s with waiters := updateWaiterPhase s.waiters wid .parked }
  | cancel {s : WakeProtoState} {wid : WaiterId}
      (found : ∃ w ∈ s.waiters, w.id = wid ∧
        (w.phase = .preparing ∨ w.phase = .parked ∨ w.phase = .taken)) :
      WakeProtoStep (.cancel wid) s
        { s with waiters := updateWaiterPhase s.waiters wid .cancelled }
  | repark {s : WakeProtoState} {wid : WaiterId}
      (openPhase : s.closePhase = .open)
      (found : ∃ w ∈ s.waiters, w.id = wid ∧ (w.phase = .taken ∨ w.phase = .done) ∧
        s.ownerAllowedOptBool w.owner = true)
      (notReady : s.ready = false) :
      WakeProtoStep (.repark wid) s
        { s with waiters := updateWaiterRepark s.waiters wid (Generation.mk s.generationCounter)
                 generationCounter := s.generationCounter + 1 }
  | commitNoParked {s : WakeProtoState} {pid : PayloadId}
      (notReady : s.ready = false) (openPhase : s.closePhase = .open)
      (noneParked : ∀ w ∈ s.waiters, w.phase ≠ .parked) :
      WakeProtoStep (.commit pid) s
        { s with committed := true, ready := true, committedPayload := some pid }
  | commitDetach {s : WakeProtoState} {pid : PayloadId}
      (notReady : s.ready = false) (openPhase : s.closePhase = .open)
      (hasParked : ∃ w ∈ s.waiters, w.phase = .parked) :
      WakeProtoStep (.commit pid) s
        { s with committed := true
                 ready := true
                 committedPayload := some pid
                 waiters := markParkedTaken s.waiters
                 notices :=
                   { noticeId := NoticeId.mk s.nextNoticeId
                     payload := some pid
                     waiters := detachedParked s.waiters
                     status := .detached } :: s.notices
                 nextNoticeId := s.nextNoticeId + 1 }
  | resolve {s : WakeProtoState} {nid : NoticeId} {outcome : ResolutionOutcome}
      (found : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.status = .detached)
      (allowed : ∃ n ∈ s.notices, n.noticeId = nid ∧ s.noticeAllows n outcome) :
      WakeProtoStep (.resolve nid outcome) s
        { s with notices := s.resolveNotice nid outcome }
  | resolveEntry {s : WakeProtoState} {nid : NoticeId} {wid : WaiterId}
      {gen : Generation} {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
      (found : ∃ n ∈ s.notices, ∃ dw ∈ n.waiters, n.noticeId = nid ∧
        dw.waiterId = wid ∧ dw.generation = gen ∧ dw.resolution.isNone ∧ dw.retired = false)
      (allowed : ∃ n ∈ s.notices, n.noticeId = nid ∧
        ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = gen ∧
          s.entryAllows dw outcome ∧
          (outcome = .strictRefused → ∃ c, cleanup = some c ∧ dw.cleanupOwner = none))
      (cleanupOk : match outcome, cleanup with
        | .strictRefused, some c =>
            ∃ n ∈ s.notices, n.noticeId = nid ∧
              ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = gen ∧
                ∃ owner, dw.owner = some owner ∧ (owner, c) ∈ s.stoppedOwners
        | .strictRefused, none => False
        | _, some _ => False
        | _, none => True) :
      WakeProtoStep (.resolveEntry nid wid gen outcome cleanup) s
        { s with notices := s.resolveNoticeEntry nid wid gen outcome cleanup }
  | retire {s : WakeProtoState} {nid : NoticeId} {cause : RetireCause}
      (found : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.status = .detached) :
      WakeProtoStep (.retire nid cause) s
        { s with notices := s.retireNotice nid cause }
  | settleWaiter {s : WakeProtoState} {nid : NoticeId} {wid : WaiterId}
      {gen : Generation}
      (captured : ∃ n ∈ s.notices, n.noticeId = nid ∧
        ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = gen ∧
          dw.resolution.isSome = true)
      (current : ∃ w ∈ s.waiters, w.id = wid ∧ w.generation = gen ∧ w.phase = .taken) :
      WakeProtoStep (.settleWaiter nid wid gen) s
        { s with waiters := updateWaiterPhase s.waiters wid .done }
  | take {s : WakeProtoState} {wid : WaiterId} {pid : PayloadId}
      (ready : s.ready = true) (payload : s.committedPayload = some pid)
      (waiterOk : ∃ w ∈ s.waiters, w.id = wid ∧
        (w.phase = .taken ∨ w.phase = .preparing))
      (fresh : (wid, pid) ∉ s.taken) :
      WakeProtoStep (.take wid pid) s
        { s with ready := false
                 waiters := updateWaiterPhase s.waiters wid .done
                 taken := s.taken ++ [(wid, pid)] }
  | closeWithParked {s : WakeProtoState}
      (openPhase : s.closePhase = .open)
      (hasParked : ∃ w ∈ s.waiters, w.phase = .parked) :
      WakeProtoStep .close s
        { s with closePhase := .closing
                 waiters := markParkedTaken s.waiters
                 notices :=
                   { noticeId := NoticeId.mk s.nextNoticeId
                     payload := none
                     waiters := detachedParked s.waiters
                     status := .detached } :: s.notices
                 nextNoticeId := s.nextNoticeId + 1 }
  | closeNoParked {s : WakeProtoState}
      (openPhase : s.closePhase = .open)
      (noneParked : ∀ w ∈ s.waiters, w.phase ≠ .parked) :
      WakeProtoStep .close s { s with closePhase := .closing }
  | settleClose {s : WakeProtoState}
      (closing : s.closePhase = .closing)
      (notReady : s.ready = false)
      (noDetached : ∀ n ∈ s.notices, n.status ≠ .detached) :
      WakeProtoStep .settleClose s { s with closePhase := .closed }
  | wakeSharedOwnerless {s : WakeProtoState} {wid : WaiterId}
      (found : ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .parked ∧ w.owner = none)
      (allOwnerless : ∀ w ∈ s.waiters, w.id = wid → w.owner = none) :
      WakeProtoStep (.wakeShared wid) s
        { s with waiters := updateWaiterPhase s.waiters wid .taken
                 sharedWakeWakes := s.sharedWakeWakes + 1 }
  | wakeSharedOwnerRefused {s : WakeProtoState} {wid : WaiterId} {owner : OwnerId}
      (found : ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .parked ∧ w.owner = some owner)
      (notReady : s.ready = false) :
      WakeProtoStep (.wakeShared wid) s
        { s with sharedWakeRefusals := s.sharedWakeRefusals + 1 }

inductive WakeProtoReachable : WakeProtoState → Prop where
  | init : WakeProtoReachable wakeProtoInitial
  | step {op : WakeProtoOp} {s t : WakeProtoState} :
      WakeProtoReachable s → WakeProtoStep op s t → WakeProtoReachable t

private theorem resolveDetachedEntries_entry_inv (dws : List DetachedWaiter)
    (outcome : ResolutionOutcome)
    (hinv : ∀ dw ∈ dws, dw.resolution.isSome = true → dw.retired = false) :
    ∀ dw ∈ resolveDetachedEntries dws outcome,
      dw.resolution.isSome = true → dw.retired = false := by
  intro dw hdw hres
  unfold resolveDetachedEntries at hdw
  simp only [List.mem_map] at hdw
  rcases hdw with ⟨dw0, hdw0, heq⟩
  rw [← heq] at hres ⊢
  by_cases h : dw0.resolution.isNone ∧ dw0.retired = false
  · simp [h]
  · simp only [h, ite_false] at hres ⊢
    exact hinv dw0 hdw0 hres

private theorem retireDetachedEntries_entry_inv (dws : List DetachedWaiter)
    (cause : RetireCause := .closed)
    (hinv : ∀ dw ∈ dws, dw.resolution.isSome = true → dw.retired = false) :
    ∀ dw ∈ retireDetachedEntries dws cause,
      dw.resolution.isSome = true → dw.retired = false := by
  intro dw hdw hres
  unfold retireDetachedEntries at hdw
  simp only [List.mem_map] at hdw
  rcases hdw with ⟨dw0, hdw0, heq⟩
  rw [← heq] at hres ⊢
  by_cases h : dw0.resolution.isNone
  · exfalso
    have hr : (if dw0.resolution.isNone then
        ({ dw0 with retired := true, retireCause := some cause } : DetachedWaiter)
        else dw0).resolution.isSome = false := by
      simp [h]
    rw [hr] at hres
    cases hres
  · simp only [h, ite_false] at hres ⊢
    exact hinv dw0 hdw0 hres

private theorem resolveDetachedEntry_entry_inv (dws : List DetachedWaiter) (wid : WaiterId)
    (gen : Generation) (outcome : ResolutionOutcome) (cleanup : Option OwnerId)
    (hinv : ∀ dw ∈ dws, dw.resolution.isSome = true → dw.retired = false) :
    ∀ dw ∈ resolveDetachedEntry dws wid gen outcome cleanup,
      dw.resolution.isSome = true → dw.retired = false := by
  intro dw hdw hres
  unfold resolveDetachedEntry at hdw
  simp only [List.mem_map] at hdw
  rcases hdw with ⟨dw0, hdw0, heq⟩
  rw [← heq] at hres ⊢
  by_cases h : dw0.waiterId = wid ∧ dw0.generation = gen ∧
      dw0.resolution.isNone ∧ dw0.retired = false
  · simp [h]
  · simp only [h, ite_false] at hres ⊢
    exact hinv dw0 hdw0 hres

/-- Reachability invariant for detached notices: notice identities are unique, every issued
identity is strictly below the next allocator, and a delivered captured entry is never also
retired (each captured attempt has one disposition). -/
structure WakeProtoInv (s : WakeProtoState) : Prop where
  notices_nodup : (s.notices.map WakeNotice.noticeId).Nodup
  next_notice_fresh : ∀ n ∈ s.notices, n.noticeId.val < s.nextNoticeId
  entry_resolution_not_retired : ∀ n ∈ s.notices, ∀ dw ∈ n.waiters,
    dw.resolution.isSome = true → dw.retired = false

theorem wakeProtoInitial_inv : WakeProtoInv wakeProtoInitial := by
  refine ⟨by decide, by decide, ?_⟩
  intro n hn; cases hn

private theorem wakeProto_step_inv {op : WakeProtoOp} {s t : WakeProtoState}
    (st : WakeProtoStep op s t) (h : WakeProtoInv s) : WakeProtoInv t := by
  have keep : ∀ (t : WakeProtoState), t.notices = s.notices →
      t.nextNoticeId = s.nextNoticeId → WakeProtoInv t := by
    intro t htn htnid
    refine ⟨?_, ?_, ?_⟩
    · rw [htn]; exact h.notices_nodup
    · intro n hn
      rw [htn] at hn
      rw [htnid]
      exact h.next_notice_fresh n hn
    · intro n hn dw hdw hres
      rw [htn] at hn
      exact h.entry_resolution_not_retired n hn dw hdw hres
  cases st with
  | admitOwner _ => exact keep _ rfl rfl
  | stopOwner _ _ _ => exact keep _ rfl rfl
  | register _ _ _ => exact keep _ rfl rfl
  | park _ _ _ => exact keep _ rfl rfl
  | cancel _ => exact keep _ rfl rfl
  | repark _ _ _ => exact keep _ rfl rfl
  | commitNoParked _ _ _ => exact keep _ rfl rfl
  | commitDetach _ _ _ =>
      refine ⟨?_, ?_, ?_⟩
      · simp only [List.map_cons, List.nodup_cons]
        refine ⟨?_, h.notices_nodup⟩
        intro hmem
        simp only [List.mem_map] at hmem
        rcases hmem with ⟨n, hn, hneq⟩
        have hlt := h.next_notice_fresh n hn
        have hval : n.noticeId.val = s.nextNoticeId := congrArg (fun x : NoticeId => x.val) hneq
        omega
      · intro n hn
        simp only [List.mem_cons] at hn
        cases hn with
        | inl heq =>
            cases heq
            simp
        | inr hmem =>
            have hlt := h.next_notice_fresh n hmem
            simpa using Nat.lt_succ_of_lt hlt
      · intro n hn dw hdw hres
        simp only [List.mem_cons] at hn
        cases hn with
        | inl heq =>
            cases heq
            simp [detachedParked, WakeProtoWaiter.detached?] at hdw
            rcases hdw with ⟨w, hw, hphase, hdw_eq⟩
            rw [← hdw_eq] at hres
            simp at hres
        | inr hmem =>
            exact h.entry_resolution_not_retired n hmem dw hdw hres
  | @resolve s nid outcome found allowed =>
      refine ⟨?_, ?_, ?_⟩
      · rw [resolveNotice_noticeIds]; exact h.notices_nodup
      · intro n hn
        unfold WakeProtoState.resolveNotice at hn
        simp only [List.mem_map] at hn
        rcases hn with ⟨m, hm, rfl⟩
        have hlt := h.next_notice_fresh m hm
        by_cases hid : m.noticeId = nid
        · simpa [hid] using hlt
        · simpa [hid] using hlt
      · intro n hn dw hdw hres
        unfold WakeProtoState.resolveNotice at hn
        simp only [List.mem_map] at hn
        rcases hn with ⟨m, hm, rfl⟩
        by_cases hid : m.noticeId = nid
        · simp only [hid, ite_true] at hdw
          exact resolveDetachedEntries_entry_inv m.waiters outcome
            (h.entry_resolution_not_retired m hm) dw hdw hres
        · simp only [hid, ite_false] at hdw
          exact h.entry_resolution_not_retired m hm dw hdw hres
  | @resolveEntry s nid wid gen outcome cleanup found allowed cleanupOk =>
      refine ⟨?_, ?_, ?_⟩
      · rw [resolveNoticeEntry_noticeIds]; exact h.notices_nodup
      · intro n hn
        unfold WakeProtoState.resolveNoticeEntry at hn
        simp only [List.mem_map] at hn
        rcases hn with ⟨m, hm, rfl⟩
        have hlt := h.next_notice_fresh m hm
        by_cases hid : m.noticeId = nid
        · simpa [hid] using hlt
        · simpa [hid] using hlt
      · intro n hn dw hdw hres
        unfold WakeProtoState.resolveNoticeEntry at hn
        simp only [List.mem_map] at hn
        rcases hn with ⟨m, hm, rfl⟩
        by_cases hid : m.noticeId = nid
        · simp only [hid, ite_true] at hdw
          exact resolveDetachedEntry_entry_inv m.waiters wid gen outcome cleanup
            (h.entry_resolution_not_retired m hm) dw hdw hres
        · simp only [hid, ite_false] at hdw
          exact h.entry_resolution_not_retired m hm dw hdw hres
  | @retire s nid cause found =>
      refine ⟨?_, ?_, ?_⟩
      · rw [retireNotice_noticeIds s nid cause]; exact h.notices_nodup
      · intro n hn
        unfold WakeProtoState.retireNotice at hn
        simp only [List.mem_map] at hn
        rcases hn with ⟨m, hm, rfl⟩
        have hlt := h.next_notice_fresh m hm
        by_cases hid : m.noticeId = nid
        · simpa [hid] using hlt
        · simpa [hid] using hlt
      · intro n hn dw hdw hres
        unfold WakeProtoState.retireNotice at hn
        simp only [List.mem_map] at hn
        rcases hn with ⟨m, hm, rfl⟩
        by_cases hid : m.noticeId = nid
        · simp only [hid, ite_true] at hdw
          exact retireDetachedEntries_entry_inv m.waiters cause
            (h.entry_resolution_not_retired m hm) dw hdw hres
        · simp only [hid, ite_false] at hdw
          exact h.entry_resolution_not_retired m hm dw hdw hres
  | settleWaiter _ _ => exact keep _ rfl rfl
  | take _ _ _ _ => exact keep _ rfl rfl
  | closeWithParked _ _ =>
      refine ⟨?_, ?_, ?_⟩
      · simp only [List.map_cons, List.nodup_cons]
        refine ⟨?_, h.notices_nodup⟩
        intro hmem
        simp only [List.mem_map] at hmem
        rcases hmem with ⟨n, hn, hneq⟩
        have hlt := h.next_notice_fresh n hn
        have hval : n.noticeId.val = s.nextNoticeId := congrArg (fun x : NoticeId => x.val) hneq
        omega
      · intro n hn
        simp only [List.mem_cons] at hn
        cases hn with
        | inl heq =>
            cases heq
            simp
        | inr hmem =>
            have hlt := h.next_notice_fresh n hmem
            simpa using Nat.lt_succ_of_lt hlt
      · intro n hn dw hdw hres
        simp only [List.mem_cons] at hn
        cases hn with
        | inl heq =>
            cases heq
            simp [detachedParked, WakeProtoWaiter.detached?] at hdw
            rcases hdw with ⟨w, hw, hphase, hdw_eq⟩
            rw [← hdw_eq] at hres
            simp at hres
        | inr hmem =>
            exact h.entry_resolution_not_retired n hmem dw hdw hres
  | closeNoParked _ _ => exact keep _ rfl rfl
  | settleClose _ _ _ => exact keep _ rfl rfl
  | wakeSharedOwnerless _ => exact keep _ rfl rfl
  | wakeSharedOwnerRefused _ _ => exact keep _ rfl rfl

theorem wakeProto_reachable_inv {s : WakeProtoState} (h : WakeProtoReachable s) :
    WakeProtoInv s := by
  induction h with
  | init => exact wakeProtoInitial_inv
  | step _ st ih => exact wakeProto_step_inv st ih

/-- Detached-notice conservation with identity: for every reachable state, notice identities are
unique across the notice list and each notice is exactly one of detached, delivered (with one
outcome), or retired; delivery never duplicates an identity. -/
theorem wake_detached_notice_conservation {s : WakeProtoState}
    (h : WakeProtoReachable s) :
    (s.notices.map WakeNotice.noticeId).Nodup ∧
      (∀ n ∈ s.notices,
        n.status = .detached ∨ (∃ o, n.status = .delivered o) ∨ n.status = .retired) := by
  refine ⟨(wakeProto_reachable_inv h).notices_nodup, ?_⟩
  intro n hn
  cases n.status with
  | detached => exact Or.inl rfl
  | delivered o => exact Or.inr (Or.inl ⟨o, rfl⟩)
  | retired => exact Or.inr (Or.inr rfl)

/-- A resolved notice leaves the detached set and records its outcome once; a second resolve of
the same notice identity has no legal transition (no duplicate delivery). -/
theorem wake_notice_resolve_once {s t : WakeProtoState} {nid : NoticeId}
    {outcome : ResolutionOutcome} (h : WakeProtoStep (.resolve nid outcome) s t) :
    nid ∈ s.detachedIds ∧ nid ∉ t.detachedIds ∧ nid ∈ t.deliveredIds ∧
      ¬ (∃ t', WakeProtoStep (.resolve nid outcome) t t') := by
  cases h with
  | @resolve s nid outcome found allowed =>
      refine ⟨mem_detachedIds_iff.mpr found, ?_, ?_, ?_⟩
      · exact detach_after_resolve_not_mem s nid outcome
      · exact delivered_mem_after_resolve s nid outcome found
      · intro h2
        rcases h2 with ⟨t', step'⟩
        cases step' with
        | @resolve _ _ _ found' _ =>
            exact detach_after_resolve_not_mem s nid outcome (mem_detachedIds_iff.mpr found')

/-- A resolution step after commit leaves the committed payload, readiness and commit history
intact: a refused owner wake never rolls back the committed send. -/
theorem wake_resolve_preserves_commit {s t : WakeProtoState} {nid : NoticeId}
    {outcome : ResolutionOutcome} (h : WakeProtoStep (.resolve nid outcome) s t) :
    t.committed = s.committed ∧ t.ready = s.ready ∧
      t.committedPayload = s.committedPayload := by
  cases h with
  | resolve _ _ => exact ⟨rfl, rfl, rfl⟩

/-- Commit is enabled for every legal parked route when the condition can change, detaching a
notice batch that contains that waiter's identity and generation. -/
private theorem detachedParked_mem {ws : List WakeProtoWaiter} {w : WakeProtoWaiter}
    (hmem : w ∈ ws) (hpark : w.phase = .parked) :
    ({ waiterId := w.id, owner := w.owner, policy := w.policy,
       generation := w.generation } : DetachedWaiter) ∈ detachedParked ws := by
  unfold detachedParked
  exact List.mem_filterMap.mpr ⟨w, hmem, by simp [WakeProtoWaiter.detached?, hpark]⟩

theorem wake_commit_enabled_for_legal_parked_route {s : WakeProtoState} {w : WakeProtoWaiter}
    {pid : PayloadId} (legal : s.LegalParked w) (notReady : s.ready = false)
    (openPhase : s.closePhase = .open) :
    ∃ t : WakeProtoState,
      WakeProtoStep (.commit pid) s t ∧ t.committed = true ∧ t.ready = true ∧
        t.committedPayload = some pid ∧
        ∃ n ∈ t.notices, n.status = .detached ∧ n.payload = some pid ∧
          ∃ dw ∈ n.waiters, dw.waiterId = w.id ∧ dw.generation = w.generation := by
  have hasParked : ∃ w' ∈ s.waiters, w'.phase = .parked := ⟨w, legal.1, legal.2.1⟩
  let t : WakeProtoState :=
    { s with committed := true
             ready := true
             committedPayload := some pid
             waiters := markParkedTaken s.waiters
             notices :=
               { noticeId := NoticeId.mk s.nextNoticeId
                 payload := some pid
                 waiters := detachedParked s.waiters
                 status := .detached } :: s.notices
             nextNoticeId := s.nextNoticeId + 1 }
  have step : WakeProtoStep (.commit pid) s t :=
    WakeProtoStep.commitDetach notReady openPhase hasParked
  have dwmem : ({ waiterId := w.id, owner := w.owner, policy := w.policy, generation := w.generation } : DetachedWaiter) ∈ detachedParked s.waiters :=
    detachedParked_mem legal.1 legal.2.1
  refine ⟨t, step, rfl, rfl, rfl, ?_⟩
  refine ⟨{ noticeId := NoticeId.mk s.nextNoticeId, payload := some pid,
            waiters := detachedParked s.waiters, status := .detached },
    by simp [t], rfl, rfl, ?_⟩
  exact ⟨{ waiterId := w.id, owner := w.owner, policy := w.policy,
           generation := w.generation }, dwmem, rfl, rfl⟩

/-- A stopped owner cannot park: owner admission/stop cleanup ownership records the cleanup owner
and refuses further parking on the stopped route. -/
theorem wake_stopped_owner_park_refused {s : WakeProtoState} {wid : WaiterId}
    {owner cleanup : OwnerId} {w : WakeProtoWaiter}
    (stopped : (owner, cleanup) ∈ s.stoppedOwners)
    (found : w ∈ s.waiters ∧ w.id = wid ∧ w.phase = .preparing ∧ w.owner = some owner)
    (unique : ∀ w' ∈ s.waiters, w'.id = wid → w' = w) :
    ¬ ∃ t, WakeProtoStep (.park wid) s t := by
  intro h
  rcases h with ⟨t, step⟩
  cases step with
  | park _ found' notReady =>
      rcases found' with ⟨w', hw'mem, hwid', hprep', hallowed⟩
      have hweq : w' = w := unique w' hw'mem hwid'
      have howner : w.owner = some owner := found.2.2.2
      have howner' : w'.owner = some owner := by rw [hweq]; exact howner
      rw [howner'] at hallowed
      simp only [WakeProtoState.ownerAllowedOptBool, WakeProtoState.ownerAllowedBool,
        WakeProtoState.ownerAllowed] at hallowed
      have hallowedProp : s.ownerAllowed owner := of_decide_eq_true hallowed
      have hmemMap : owner ∈ s.stoppedOwners.map Prod.fst :=
        List.mem_map.mpr ⟨(owner, cleanup), stopped, rfl⟩
      exact hallowedProp.2 hmemMap

/-- Shared fallback wake cannot silently bypass an existing owner route: on an owner-route waiter
it records a refusal, leaves the waiter parked, and counts no shared wake. -/
theorem wake_shared_owner_route_no_silent_bypass {s t : WakeProtoState} {wid : WaiterId}
    {owner : OwnerId} (found : ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .parked ∧
      w.owner = some owner) (h : WakeProtoStep (.wakeShared wid) s t) :
    t.sharedWakeRefusals = s.sharedWakeRefusals + 1 ∧
      t.sharedWakeWakes = s.sharedWakeWakes ∧ t.waiters = s.waiters := by
  cases h with
  | wakeSharedOwnerless foundNone allOwnerless =>
      rcases found with ⟨w, hw, hwid, hphase, howner⟩
      have hnone := allOwnerless w hw hwid
      rw [howner] at hnone
      cases hnone
  | wakeSharedOwnerRefused _ _ => exact ⟨rfl, rfl, rfl⟩

/-- Positive witness: owner admission and stop cleanup ownership assigns a named cleanup owner
and records the stopped route. -/
theorem wake_owner_stop_cleanup_witness :
    ∃ s : WakeProtoState,
      WakeProtoReachable s ∧ s.stoppedOwners = [(OwnerId.mk 7, OwnerId.mk 9)] ∧
        OwnerId.mk 7 ∈ s.admittedOwners ∧ OwnerId.mk 9 ∈ s.admittedOwners := by
  let o7 : OwnerId := OwnerId.mk 7
  let o9 : OwnerId := OwnerId.mk 9
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState := { s0 with admittedOwners := s0.admittedOwners ++ [o7] }
  let s2 : WakeProtoState := { s1 with admittedOwners := s1.admittedOwners ++ [o9] }
  let s3 : WakeProtoState := { s2 with stoppedOwners := s2.stoppedOwners ++ [(o7, o9)] }
  have h1 : WakeProtoStep (.admitOwner o7) s0 s1 :=
    WakeProtoStep.admitOwner (by decide)
  have h2 : WakeProtoStep (.admitOwner o9) s1 s2 :=
    WakeProtoStep.admitOwner (by decide)
  have h3 : WakeProtoStep (.stopOwner o7 o9) s2 s3 :=
    WakeProtoStep.stopOwner (by decide) (by decide) (by decide)
  have hr : WakeProtoReachable s3 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      WakeProtoReachable.init h1) h2) h3
  exact ⟨s3, hr, by decide, by decide, by decide⟩

/-- Positive witness: strict ownerless park commits legally. -/
theorem wake_proto_strict_ownerless_commit_witness :
    ∃ s : WakeProtoState,
      WakeProtoReachable s ∧ s.ready = true ∧ s.committed = true ∧
        s.committedPayload = some (PayloadId.mk 1) ∧
        ∃ n ∈ s.notices, n.status = .detached ∧ n.payload = some (PayloadId.mk 1) ∧
          ∃ dw ∈ n.waiters, dw.waiterId = WaiterId.mk 0 ∧
            dw.generation = Generation.mk 0 ∧ dw.policy = .strict := by
  let pid : PayloadId := PayloadId.mk 1
  let wid : WaiterId := WaiterId.mk 0
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState :=
    { s0 with
      waiters := s0.waiters ++
        [{ id := wid, phase := .preparing, owner := none, policy := .strict,
           generation := Generation.mk s0.generationCounter }]
      generationCounter := s0.generationCounter + 1 }
  let s2 : WakeProtoState := { s1 with waiters := updateWaiterPhase s1.waiters wid .parked }
  let s3 : WakeProtoState :=
    { s2 with committed := true, ready := true, committedPayload := some pid,
              waiters := markParkedTaken s2.waiters,
              notices := [{ noticeId := NoticeId.mk s2.nextNoticeId, payload := some pid,
                            waiters := detachedParked s2.waiters, status := .detached }],
              nextNoticeId := s2.nextNoticeId + 1 }
  have h1 : WakeProtoStep (.register wid none .strict) s0 s1 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h2 : WakeProtoStep (.park wid) s1 s2 :=
    WakeProtoStep.park (by decide) (by decide) (by decide)
  have h3 : WakeProtoStep (.commit pid) s2 s3 :=
    WakeProtoStep.commitDetach (by decide) (by decide) (by decide)
  have hr : WakeProtoReachable s3 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      WakeProtoReachable.init h1) h2) h3
  have hwmem2 : ({ id := wid, phase := .parked, owner := none, policy := .strict, generation := Generation.mk 0 } : WakeProtoWaiter) ∈ s2.waiters := by
    simp [s2, s1, s0, wakeProtoInitial, updateWaiterPhase]
  have hdwmem : ({ waiterId := wid, owner := none, policy := .strict, generation := Generation.mk 0 } : DetachedWaiter) ∈ detachedParked s2.waiters := by
    apply detachedParked_mem (w := { id := wid, phase := .parked, owner := none, policy := .strict, generation := Generation.mk 0 })
    · exact hwmem2
    · rfl
  refine ⟨s3, hr, by decide, by decide, by decide, ?_⟩
  refine ⟨{ noticeId := NoticeId.mk s2.nextNoticeId, payload := some pid,
            waiters := detachedParked s2.waiters, status := .detached },
    by simp [s3], rfl, rfl, ?_⟩
  exact ⟨{ waiterId := wid, owner := none, policy := .strict,
           generation := Generation.mk 0 }, hdwmem, rfl, rfl, rfl⟩

/-- Positive witness: commit detaches a notice, then a strict owner refusal resolves after unlock
with `strictRefused`, leaving the committed send intact (no rollback). -/
theorem wake_commit_then_strict_refusal_witness :
    ∃ sBefore sAfter : WakeProtoState,
      WakeProtoReachable sBefore ∧
        WakeProtoStep (.resolve (NoticeId.mk 0) .strictRefused) sBefore sAfter ∧
        sAfter.committed = true ∧ sAfter.ready = true ∧
        sAfter.committedPayload = some (PayloadId.mk 1) ∧
        (∃ n ∈ sAfter.notices, n.noticeId = NoticeId.mk 0 ∧
          n.status = .delivered .strictRefused ∧ n.payload = some (PayloadId.mk 1)) ∧
        sAfter.ready = sBefore.ready ∧ sAfter.committedPayload = sBefore.committedPayload := by
  let o7 : OwnerId := OwnerId.mk 7
  let pid : PayloadId := PayloadId.mk 1
  let wid : WaiterId := WaiterId.mk 0
  let o9 : OwnerId := OwnerId.mk 9
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState := { s0 with admittedOwners := s0.admittedOwners ++ [o7] }
  let s2 : WakeProtoState := { s1 with admittedOwners := s1.admittedOwners ++ [o9] }
  let s3 : WakeProtoState :=
    { s2 with
      waiters := s2.waiters ++
        [{ id := wid, phase := .preparing, owner := some o7, policy := .strict,
           generation := Generation.mk s2.generationCounter }]
      generationCounter := s2.generationCounter + 1 }
  let s4 : WakeProtoState := { s3 with waiters := updateWaiterPhase s3.waiters wid .parked }
  let s5 : WakeProtoState := { s4 with stoppedOwners := s4.stoppedOwners ++ [(o7, o9)] }
  let s6 : WakeProtoState :=
    { s5 with committed := true, ready := true, committedPayload := some pid,
              waiters := markParkedTaken s5.waiters,
              notices := [{ noticeId := NoticeId.mk s5.nextNoticeId, payload := some pid,
                            waiters := detachedParked s5.waiters, status := .detached }],
              nextNoticeId := s5.nextNoticeId + 1 }
  let s7 : WakeProtoState :=
    { s6 with notices := s6.resolveNotice (NoticeId.mk 0) .strictRefused }
  have h1 : WakeProtoStep (.admitOwner o7) s0 s1 :=
    WakeProtoStep.admitOwner (by decide)
  have h2 : WakeProtoStep (.admitOwner o9) s1 s2 :=
    WakeProtoStep.admitOwner (by decide)
  have h3 : WakeProtoStep (.register wid (some o7) .strict) s2 s3 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h4 : WakeProtoStep (.park wid) s3 s4 :=
    WakeProtoStep.park (by decide) (by decide) (by decide)
  have h5 : WakeProtoStep (.stopOwner o7 o9) s4 s5 :=
    WakeProtoStep.stopOwner (by decide) (by decide) (by decide)
  have h6 : WakeProtoStep (.commit pid) s5 s6 :=
    WakeProtoStep.commitDetach (by decide) (by decide) (by decide)
  have hFound : ∃ n ∈ s6.notices, n.noticeId = NoticeId.mk 0 ∧ n.status = .detached := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := some pid,
              waiters := detachedParked s4.waiters, status := .detached }, ?_, rfl, rfl⟩
    simp [s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
      markParkedTaken]
  have hAllowed : ∃ n ∈ s6.notices, n.noticeId = NoticeId.mk 0 ∧
      s6.noticeAllows n .strictRefused := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := some pid,
              waiters := detachedParked s4.waiters, status := .detached }, ?_, rfl, ?_⟩
    · simp [s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
        markParkedTaken]
    · decide
  have h7 : WakeProtoStep (.resolve (NoticeId.mk 0) .strictRefused) s6 s7 :=
    WakeProtoStep.resolve hFound hAllowed
  have hr : WakeProtoReachable s6 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      (WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
        WakeProtoReachable.init h1) h2) h3) h4) h5) h6
  refine ⟨s6, s7, hr, h7, by decide, by decide, by decide, ?_,
    (wake_resolve_preserves_commit h7).2.1, (wake_resolve_preserves_commit h7).2.2⟩
  refine ⟨{ noticeId := NoticeId.mk 0, payload := some pid,
            waiters := resolveDetachedEntries (detachedParked s4.waiters) .strictRefused,
            status := .delivered .strictRefused },
    ?_, rfl, rfl, rfl⟩
  simp [s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, WakeProtoState.resolveNotice]

/-- Positive witness: two waiters, commit detaches both in one notice batch, the competing first
take wins the payload exactly once and the second take has no legal transition. -/
theorem wake_two_waiters_competing_take_witness :
    ∃ sCommitted sTaken : WakeProtoState,
      WakeProtoReachable sCommitted ∧
        WakeProtoStep (.take (WaiterId.mk 0) (PayloadId.mk 1)) sCommitted sTaken ∧
        sTaken.ready = false ∧ sTaken.taken = [(WaiterId.mk 0, PayloadId.mk 1)] ∧
        ¬ (∃ t, WakeProtoStep (.take (WaiterId.mk 1) (PayloadId.mk 1)) sTaken t) ∧
        (∃ n ∈ sCommitted.notices, n.status = .detached ∧
          ∃ dw1 ∈ n.waiters, dw1.waiterId = WaiterId.mk 0 ∧
          ∃ dw2 ∈ n.waiters, dw2.waiterId = WaiterId.mk 1) := by
  let pid : PayloadId := PayloadId.mk 1
  let w0 : WaiterId := WaiterId.mk 0
  let w1 : WaiterId := WaiterId.mk 1
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState :=
    { s0 with
      waiters := s0.waiters ++
        [{ id := w0, phase := .preparing, owner := none, policy := .fallback,
           generation := Generation.mk s0.generationCounter }]
      generationCounter := s0.generationCounter + 1 }
  let s2 : WakeProtoState :=
    { s1 with
      waiters := s1.waiters ++
        [{ id := w1, phase := .preparing, owner := none, policy := .fallback,
           generation := Generation.mk s1.generationCounter }]
      generationCounter := s1.generationCounter + 1 }
  let s3 : WakeProtoState := { s2 with waiters := updateWaiterPhase s2.waiters w0 .parked }
  let s4 : WakeProtoState := { s3 with waiters := updateWaiterPhase s3.waiters w1 .parked }
  let s5 : WakeProtoState :=
    { s4 with committed := true, ready := true, committedPayload := some pid,
              waiters := markParkedTaken s4.waiters,
              notices := [{ noticeId := NoticeId.mk s4.nextNoticeId, payload := some pid,
                            waiters := detachedParked s4.waiters, status := .detached }],
              nextNoticeId := s4.nextNoticeId + 1 }
  let s6 : WakeProtoState :=
    { s5 with ready := false, waiters := updateWaiterPhase s5.waiters w0 .done,
              taken := s5.taken ++ [(w0, pid)] }
  have h1 : WakeProtoStep (.register w0 none .fallback) s0 s1 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h2 : WakeProtoStep (.register w1 none .fallback) s1 s2 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h3 : WakeProtoStep (.park w0) s2 s3 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h4 : WakeProtoStep (.park w1) s3 s4 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h5 : WakeProtoStep (.commit pid) s4 s5 :=
    WakeProtoStep.commitDetach (by decide) (by decide) (by decide)
  have h6 : WakeProtoStep (.take w0 pid) s5 s6 :=
    WakeProtoStep.take (by decide) (by decide) (by decide) (by decide)
  have hr : WakeProtoReachable s5 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      (WakeProtoReachable.step (WakeProtoReachable.step WakeProtoReachable.init h1) h2)
      h3) h4) h5
  refine ⟨s5, s6, hr, h6, by decide, by decide, ?_, ?_⟩
  · intro h
    rcases h with ⟨t, step⟩
    cases step with
    | take ready _ _ _ => simp [s6] at ready
  · refine ⟨{ noticeId := NoticeId.mk s4.nextNoticeId, payload := some pid,
              waiters := detachedParked s4.waiters, status := .detached },
      by simp [s5], rfl, ?_⟩
    let w0prep : WakeProtoWaiter := { id := w0, phase := .preparing, owner := none, policy := .fallback, generation := Generation.mk 0 }
    let w1prep : WakeProtoWaiter := { id := w1, phase := .preparing, owner := none, policy := .fallback, generation := Generation.mk 1 }
    let w0park : WakeProtoWaiter := { id := w0, phase := .parked, owner := none, policy := .fallback, generation := Generation.mk 0 }
    let w1park : WakeProtoWaiter := { id := w1, phase := .parked, owner := none, policy := .fallback, generation := Generation.mk 1 }
    have hw0s1 : w0prep ∈ s1.waiters := by simp [s1, s0, wakeProtoInitial, w0prep]
    have hw1s2 : w1prep ∈ s2.waiters := by simp [s2, s1, s0, wakeProtoInitial, w1prep]
    have hw0s2 : w0prep ∈ s2.waiters := List.mem_append_left _ hw0s1
    have hw0s3 : w0park ∈ s3.waiters := mem_updateWaiterPhase_eq (w := w0prep) hw0s2 rfl
    have hw1s3 : w1prep ∈ s3.waiters := mem_updateWaiterPhase_ne (w := w1prep) hw1s2 (by decide)
    have hw0s4 : w0park ∈ s4.waiters := mem_updateWaiterPhase_ne (w := w0park) hw0s3 (by decide)
    have hw1s4 : w1park ∈ s4.waiters := mem_updateWaiterPhase_eq (w := w1prep) hw1s3 rfl
    refine ⟨{ waiterId := w0, owner := none, policy := .fallback,
              generation := Generation.mk 0 }, ?_, rfl, ?_⟩
    · exact detachedParked_mem (w := w0park) hw0s4 rfl
    · refine ⟨{ waiterId := w1, owner := none, policy := .fallback,
                generation := Generation.mk 1 }, ?_, rfl⟩
      exact detachedParked_mem (w := w1park) hw1s4 rfl

/-- Positive witness: cancellation after detach is legal while the notice remains pending; the
notice can then be explicitly retired and close settles. -/
theorem wake_cancel_after_detach_witness :
    ∃ sCommitted sCancelled sRetired : WakeProtoState,
      WakeProtoReachable sCommitted ∧
        WakeProtoStep (.cancel (WaiterId.mk 0)) sCommitted sCancelled ∧
        WakeProtoStep (.retire (NoticeId.mk 0) .closed) sCancelled sRetired ∧
        sCommitted.committed = true ∧ sRetired.committed = true ∧
        sRetired.committedPayload = some (PayloadId.mk 1) ∧
        (∃ n ∈ sRetired.notices, n.noticeId = NoticeId.mk 0 ∧ n.status = .retired) := by
  let pid : PayloadId := PayloadId.mk 1
  let wid : WaiterId := WaiterId.mk 0
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState :=
    { s0 with
      waiters := s0.waiters ++
        [{ id := wid, phase := .preparing, owner := none, policy := .fallback,
           generation := Generation.mk s0.generationCounter }]
      generationCounter := s0.generationCounter + 1 }
  let s2 : WakeProtoState := { s1 with waiters := updateWaiterPhase s1.waiters wid .parked }
  let s3 : WakeProtoState :=
    { s2 with committed := true, ready := true, committedPayload := some pid,
              waiters := markParkedTaken s2.waiters,
              notices := [{ noticeId := NoticeId.mk s2.nextNoticeId, payload := some pid,
                            waiters := detachedParked s2.waiters, status := .detached }],
              nextNoticeId := s2.nextNoticeId + 1 }
  let s4 : WakeProtoState := { s3 with waiters := updateWaiterPhase s3.waiters wid .cancelled }
  let s5 : WakeProtoState := { s4 with notices := s4.retireNotice (NoticeId.mk 0) }
  have h1 : WakeProtoStep (.register wid none .fallback) s0 s1 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h2 : WakeProtoStep (.park wid) s1 s2 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h3 : WakeProtoStep (.commit pid) s2 s3 :=
    WakeProtoStep.commitDetach (by decide) (by decide) (by decide)
  have h4 : WakeProtoStep (.cancel wid) s3 s4 :=
    WakeProtoStep.cancel (by decide)
  have h5 : WakeProtoStep (.retire (NoticeId.mk 0) .closed) s4 s5 :=
    WakeProtoStep.retire (by decide)
  have hr : WakeProtoReachable s3 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      WakeProtoReachable.init h1) h2) h3
  refine ⟨s3, s4, s5, hr, h4, h5, by decide, by decide, by decide, ?_⟩
  refine ⟨{ noticeId := NoticeId.mk 0, payload := some pid,
            waiters := retireDetachedEntries (detachedParked s2.waiters),
            status := .retired },
    by simp [s5, s4, s3, s2, s1, s0, wakeProtoInitial, WakeProtoState.retireNotice], rfl, rfl⟩

/-- Positive witness: close wakes all parked waiters in one detached batch, all become taken, and
after retirement close settles to terminal `closed`. -/
theorem wake_close_wakes_all_witness :
    ∃ sClosedPayload sClosing sSettled : WakeProtoState,
      WakeProtoReachable sClosedPayload ∧
        WakeProtoStep .close sClosedPayload sClosing ∧
        (∃ n ∈ sClosing.notices, n.status = .detached ∧
          ∃ dw0 ∈ n.waiters, dw0.waiterId = WaiterId.mk 0 ∧
          ∃ dw1 ∈ n.waiters, dw1.waiterId = WaiterId.mk 1) ∧
        (∀ w ∈ sClosing.waiters, w.phase = .taken) ∧
        WakeProtoStep (.retire (NoticeId.mk 0) .closed) sClosing
          { sClosing with notices := sClosing.retireNotice (NoticeId.mk 0) } ∧
        WakeProtoStep .settleClose
          { sClosing with notices := sClosing.retireNotice (NoticeId.mk 0) }
          sSettled ∧
        sSettled.closePhase = .closed := by
  let w0 : WaiterId := WaiterId.mk 0
  let w1 : WaiterId := WaiterId.mk 1
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState := { s0 with waiters := s0.waiters ++
    [{ id := w0, phase := .preparing, owner := none, policy := .fallback,
       generation := Generation.mk 0 }], generationCounter := 1 }
  let s2 : WakeProtoState := { s1 with waiters := s1.waiters ++
    [{ id := w1, phase := .preparing, owner := none, policy := .fallback,
       generation := Generation.mk 1 }], generationCounter := 2 }
  let s3 : WakeProtoState := { s2 with waiters := updateWaiterPhase s2.waiters w0 .parked }
  let s4 : WakeProtoState := { s3 with waiters := updateWaiterPhase s3.waiters w1 .parked }
  let s5 : WakeProtoState :=
    { s4 with closePhase := .closing,
              waiters := markParkedTaken s4.waiters,
              notices := [{ noticeId := NoticeId.mk 0, payload := none,
                            waiters := detachedParked s4.waiters, status := .detached }],
              nextNoticeId := 1 }
  let s6 : WakeProtoState := { s5 with notices := s5.retireNotice (NoticeId.mk 0) }
  let s7 : WakeProtoState := { s6 with closePhase := .closed }
  have h1 : WakeProtoStep (.register w0 none .fallback) s0 s1 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h2 : WakeProtoStep (.register w1 none .fallback) s1 s2 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h3 : WakeProtoStep (.park w0) s2 s3 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h4 : WakeProtoStep (.park w1) s3 s4 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h5 : WakeProtoStep .close s4 s5 :=
    WakeProtoStep.closeWithParked (by decide) (by decide)
  have h6 : WakeProtoStep (.retire (NoticeId.mk 0) .closed) s5 s6 :=
    WakeProtoStep.retire (by decide)
  have h7 : WakeProtoStep .settleClose s6 s7 :=
    WakeProtoStep.settleClose (by decide) (by decide) (by decide)
  have hr : WakeProtoReachable s4 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      (WakeProtoReachable.step WakeProtoReachable.init h1) h2) h3) h4
  let w0prep : WakeProtoWaiter := { id := w0, phase := .preparing, owner := none, policy := .fallback, generation := Generation.mk 0 }
  let w1prep : WakeProtoWaiter := { id := w1, phase := .preparing, owner := none, policy := .fallback, generation := Generation.mk 1 }
  let w0park : WakeProtoWaiter := { id := w0, phase := .parked, owner := none, policy := .fallback, generation := Generation.mk 0 }
  let w1park : WakeProtoWaiter := { id := w1, phase := .parked, owner := none, policy := .fallback, generation := Generation.mk 1 }
  have hw0s1 : w0prep ∈ s1.waiters := by simp [s1, s0, wakeProtoInitial, w0prep]
  have hw1s2 : w1prep ∈ s2.waiters := by simp [s2, s1, s0, wakeProtoInitial, w1prep]
  have hw0s2 : w0prep ∈ s2.waiters := List.mem_append_left _ hw0s1
  have hw0s3 : w0park ∈ s3.waiters := mem_updateWaiterPhase_eq (w := w0prep) hw0s2 rfl
  have hw1s3 : w1prep ∈ s3.waiters := mem_updateWaiterPhase_ne (w := w1prep) hw1s2 (by decide)
  have hw0s4 : w0park ∈ s3.waiters := hw0s3
  have hw0s4' : w0park ∈ s4.waiters := mem_updateWaiterPhase_ne (w := w0park) hw0s3 (by decide)
  have hw1s4 : w1park ∈ s4.waiters := mem_updateWaiterPhase_eq (w := w1prep) hw1s3 rfl
  refine ⟨s4, s5, s7, hr, h5, ?_, ?_, ?_, ?_, by decide⟩
  · refine ⟨{ noticeId := NoticeId.mk 0, payload := none,
              waiters := detachedParked s4.waiters, status := .detached },
      by simp [s5], rfl, ?_⟩
    refine ⟨{ waiterId := w0, owner := none, policy := .fallback,
              generation := Generation.mk 0 }, ?_, rfl, ?_⟩
    · exact detachedParked_mem (w := w0park) hw0s4' rfl
    · refine ⟨{ waiterId := w1, owner := none, policy := .fallback,
                generation := Generation.mk 1 }, ?_, rfl⟩
      exact detachedParked_mem (w := w1park) hw1s4 rfl
  · intro w hw
    have hwaiters4 : s4.waiters = [w0park, w1park] := by
      simp [s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase, w0prep, w1prep, w0park, w1park, w0, w1]
    have hwaiters5 : s5.waiters =
        [({ w0park with phase := .taken } : WakeProtoWaiter),
         ({ w1park with phase := .taken } : WakeProtoWaiter)] := by
      simp [s5, hwaiters4, markParkedTaken, w0park, w1park]
    rw [hwaiters5] at hw
    simp at hw
    rcases hw with rfl | rfl <;> rfl
  · simpa [s6] using h6
  · simpa [s6, s7] using h7

/-- Positive witness: re-parking allocates a fresh generation and a stale notice carrying the old
generation cannot settle the new attempt. -/
theorem wake_repark_stale_notice_refused_witness :
    ∃ sReparked : WakeProtoState,
      WakeProtoReachable sReparked ∧
        ∃ w ∈ sReparked.waiters, w.id = WaiterId.mk 0 ∧
          w.generation = Generation.mk 1 ∧ w.generation ≠ Generation.mk 0 ∧
          ¬ (∃ t, WakeProtoStep (.settleWaiter (NoticeId.mk 0) (WaiterId.mk 0)
            (Generation.mk 0)) sReparked t) := by
  let pid : PayloadId := PayloadId.mk 1
  let wid : WaiterId := WaiterId.mk 0
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState := { s0 with waiters := s0.waiters ++
    [{ id := wid, phase := .preparing, owner := none, policy := .fallback,
       generation := Generation.mk 0 }], generationCounter := 1 }
  let s2 : WakeProtoState := { s1 with waiters := updateWaiterPhase s1.waiters wid .parked }
  let s3 : WakeProtoState :=
    { s2 with committed := true, ready := true, committedPayload := some pid,
              waiters := markParkedTaken s2.waiters,
              notices := [{ noticeId := NoticeId.mk 0, payload := some pid,
                            waiters := detachedParked s2.waiters, status := .detached }],
              nextNoticeId := 1 }
  let s4 : WakeProtoState :=
    { s3 with notices := s3.resolveNotice (NoticeId.mk 0) .accepted }
  let s5 : WakeProtoState :=
    { s4 with ready := false, waiters := updateWaiterPhase s4.waiters wid .done,
              taken := s4.taken ++ [(wid, pid)] }
  let s6 : WakeProtoState :=
    { s5 with waiters := updateWaiterRepark s5.waiters wid (Generation.mk s5.generationCounter),
              generationCounter := s5.generationCounter + 1 }
  have h1 : WakeProtoStep (.register wid none .fallback) s0 s1 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h2 : WakeProtoStep (.park wid) s1 s2 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h3 : WakeProtoStep (.commit pid) s2 s3 :=
    WakeProtoStep.commitDetach (by decide) (by decide) (by decide)
  have hFound4 : ∃ n ∈ s3.notices, n.noticeId = NoticeId.mk 0 ∧ n.status = .detached := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := some pid,
              waiters := detachedParked s2.waiters, status := .detached }, ?_, rfl, rfl⟩
    simp [s3]
  have hAllowed4 : ∃ n ∈ s3.notices, n.noticeId = NoticeId.mk 0 ∧
      s3.noticeAllows n .accepted := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := some pid,
              waiters := detachedParked s2.waiters, status := .detached }, ?_, rfl, ?_⟩
    · simp [s3]
    · decide
  have h4 : WakeProtoStep (.resolve (NoticeId.mk 0) .accepted) s3 s4 :=
    WakeProtoStep.resolve hFound4 hAllowed4
  have h5 : WakeProtoStep (.take wid pid) s4 s5 :=
    WakeProtoStep.take (by decide) (by decide) (by decide) (by decide)
  have h6 : WakeProtoStep (.repark wid) s5 s6 :=
    WakeProtoStep.repark (by decide) (by decide) (by decide)
  have hr : WakeProtoReachable s6 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      (WakeProtoReachable.step (WakeProtoReachable.step
        (WakeProtoReachable.step WakeProtoReachable.init h1) h2) h3) h4) h5) h6
  have hwprep : ({ id := wid, phase := .preparing, owner := none, policy := .fallback, generation := Generation.mk 0 } : WakeProtoWaiter) ∈ s1.waiters := by
    simp [s1, s0, wakeProtoInitial]
  have hwpark : ({ id := wid, phase := .parked, owner := none, policy := .fallback, generation := Generation.mk 0 } : WakeProtoWaiter) ∈ s2.waiters :=
    mem_updateWaiterPhase_eq (w := { id := wid, phase := .preparing, owner := none, policy := .fallback, generation := Generation.mk 0 }) hwprep rfl
  have hwtaken : ({ id := wid, phase := .taken, owner := none, policy := .fallback, generation := Generation.mk 0 } : WakeProtoWaiter) ∈ s3.waiters :=
    mem_markParkedTaken (w := { id := wid, phase := .parked, owner := none, policy := .fallback, generation := Generation.mk 0 }) hwpark rfl
  have hwtaken4 : ({ id := wid, phase := .taken, owner := none, policy := .fallback, generation := Generation.mk 0 } : WakeProtoWaiter) ∈ s4.waiters := by
    simpa [s4] using hwtaken
  have hwdone : ({ id := wid, phase := .done, owner := none, policy := .fallback, generation := Generation.mk 0 } : WakeProtoWaiter) ∈ s5.waiters :=
    mem_updateWaiterPhase_eq (w := { id := wid, phase := .taken, owner := none, policy := .fallback, generation := Generation.mk 0 }) hwtaken4 rfl
  have hwp1 : ({ id := wid, phase := .parked, owner := none, policy := .fallback, generation := Generation.mk 1 } : WakeProtoWaiter) ∈ s6.waiters :=
    mem_updateWaiterRepark_eq (w := { id := wid, phase := .done, owner := none, policy := .fallback, generation := Generation.mk 0 }) hwdone rfl
  refine ⟨s6, hr, ?_⟩
  refine ⟨{ id := wid, phase := .parked, owner := none, policy := .fallback,
            generation := Generation.mk 1 }, hwp1, rfl, by decide, by decide, ?_⟩
  · intro h
    rcases h with ⟨t, step⟩
    cases step with
    | settleWaiter delivered current =>
        rcases current with ⟨w, hwmem, hwid, hgen, hphase⟩
        have hwaiters6 : s6.waiters =
            [{ id := wid, phase := .parked, owner := none, policy := .fallback,
               generation := Generation.mk 1 }] := by
          simp [s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
            updateWaiterRepark, markParkedTaken, wid]
        rw [hwaiters6] at hwmem
        simp at hwmem
        rw [hwmem] at hgen
        simp at hgen

/-- Regression witness for stale notice generation substitution: notice 0 was delivered for
generation 0, the waiter took A and re-parked at generation 1, commit B detaches notice 1 for
generation 1. Settling notice 0 with the substituted current generation 1 is refused by the
captured-pair join, while the legitimate notice 1 settles generation 1. -/
theorem wake_stale_notice_generation_substitution_refused :
    ∃ (a b : PayloadId) (wid : WaiterId) (sStale sResolved sDone : WakeProtoState),
      a ≠ b ∧ WakeProtoReachable sStale ∧
        (∃ w ∈ sStale.waiters, w.id = wid ∧ w.generation = Generation.mk 1 ∧
          w.phase = .taken) ∧
        (∃ n ∈ sStale.notices, n.noticeId = NoticeId.mk 0 ∧
          n.status = .delivered .accepted ∧
          ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = Generation.mk 0) ∧
        (∃ n ∈ sStale.notices, n.noticeId = NoticeId.mk 1 ∧ n.status = .detached ∧
          ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = Generation.mk 1) ∧
        ¬ (∃ t, WakeProtoStep (.settleWaiter (NoticeId.mk 0) wid (Generation.mk 1))
          sStale t) ∧
        WakeProtoStep (.resolve (NoticeId.mk 1) .accepted) sStale sResolved ∧
        WakeProtoStep (.settleWaiter (NoticeId.mk 1) wid (Generation.mk 1)) sResolved sDone ∧
        (∃ w ∈ sDone.waiters, w.id = wid ∧ w.phase = .done) := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let wid : WaiterId := WaiterId.mk 0
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState :=
    { s0 with waiters := s0.waiters ++
        [{ id := wid, phase := .preparing, owner := none, policy := .fallback,
           generation := Generation.mk 0 }], generationCounter := 1 }
  let s2 : WakeProtoState := { s1 with waiters := updateWaiterPhase s1.waiters wid .parked }
  let s3 : WakeProtoState :=
    { s2 with committed := true, ready := true, committedPayload := some a,
              waiters := markParkedTaken s2.waiters,
              notices := [{ noticeId := NoticeId.mk 0, payload := some a,
                            waiters := detachedParked s2.waiters, status := .detached }],
              nextNoticeId := 1 }
  let s4 : WakeProtoState :=
    { s3 with notices := s3.resolveNotice (NoticeId.mk 0) .accepted }
  let s5 : WakeProtoState :=
    { s4 with ready := false, waiters := updateWaiterPhase s4.waiters wid .done,
              taken := s4.taken ++ [(wid, a)] }
  let s6 : WakeProtoState :=
    { s5 with waiters := updateWaiterRepark s5.waiters wid (Generation.mk s5.generationCounter),
              generationCounter := s5.generationCounter + 1 }
  let s7 : WakeProtoState :=
    { s6 with committed := true, ready := true, committedPayload := some b,
              waiters := markParkedTaken s6.waiters,
              notices :=
                { noticeId := NoticeId.mk s6.nextNoticeId, payload := some b,
                  waiters := detachedParked s6.waiters, status := .detached } :: s6.notices,
              nextNoticeId := s6.nextNoticeId + 1 }
  let s8 : WakeProtoState := { s7 with waiters := updateWaiterPhase s7.waiters wid .done }
  have h1 : WakeProtoStep (.register wid none .fallback) s0 s1 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h2 : WakeProtoStep (.park wid) s1 s2 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h3 : WakeProtoStep (.commit a) s2 s3 :=
    WakeProtoStep.commitDetach (by decide) (by decide) (by decide)
  have hFound4 : ∃ n ∈ s3.notices, n.noticeId = NoticeId.mk 0 ∧ n.status = .detached := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := some a,
              waiters := detachedParked s2.waiters, status := .detached }, ?_, rfl, rfl⟩
    simp [s3]
  have hAllowed4 : ∃ n ∈ s3.notices, n.noticeId = NoticeId.mk 0 ∧
      s3.noticeAllows n .accepted := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := some a,
              waiters := detachedParked s2.waiters, status := .detached }, ?_, rfl, ?_⟩
    · simp [s3]
    · decide
  have h4 : WakeProtoStep (.resolve (NoticeId.mk 0) .accepted) s3 s4 :=
    WakeProtoStep.resolve hFound4 hAllowed4
  have h5 : WakeProtoStep (.take wid a) s4 s5 :=
    WakeProtoStep.take (by decide) (by decide) (by decide) (by decide)
  have h6 : WakeProtoStep (.repark wid) s5 s6 :=
    WakeProtoStep.repark (by decide) (by decide) (by decide)
  have h7 : WakeProtoStep (.commit b) s6 s7 :=
    WakeProtoStep.commitDetach (by decide) (by decide) (by decide)
  have hr : WakeProtoReachable s7 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      (WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
        (WakeProtoReachable.step WakeProtoReachable.init h1) h2) h3) h4) h5) h6) h7
  have hTaken : ∃ w ∈ s7.waiters, w.id = wid ∧ w.generation = Generation.mk 1 ∧
      w.phase = .taken := by
    refine ⟨{ id := wid, phase := .taken, owner := none, policy := .fallback,
              generation := Generation.mk 1 }, ?_, rfl, rfl, rfl⟩
    simp [s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
      updateWaiterRepark, markParkedTaken, wid]
  have hNotice0 : ∃ n ∈ s7.notices, n.noticeId = NoticeId.mk 0 ∧
      n.status = .delivered .accepted ∧
      ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = Generation.mk 0 := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := some a,
              waiters := resolveDetachedEntries (detachedParked s2.waiters) .accepted,
              status := .delivered .accepted }, ?_, rfl, rfl, ?_⟩
    · simp [s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial,
        WakeProtoState.resolveNotice]
    · refine ⟨{ waiterId := wid, owner := none, policy := .fallback,
                generation := Generation.mk 0, resolution := some .accepted }, ?_, rfl, rfl⟩
      simp [resolveDetachedEntries, detachedParked, WakeProtoWaiter.detached?, s2, s1, s0,
        wakeProtoInitial, updateWaiterPhase, wid]
  have hNotice1 : ∃ n ∈ s7.notices, n.noticeId = NoticeId.mk 1 ∧ n.status = .detached ∧
      ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = Generation.mk 1 := by
    refine ⟨{ noticeId := NoticeId.mk 1, payload := some b,
              waiters := detachedParked s6.waiters, status := .detached }, ?_, rfl, rfl, ?_⟩
    · simp [s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
        updateWaiterRepark, markParkedTaken, wid]
    · refine ⟨{ waiterId := wid, owner := none, policy := .fallback,
                generation := Generation.mk 1 }, ?_, rfl, rfl⟩
      simp [detachedParked, WakeProtoWaiter.detached?, s6, s5, s4, s3, s2, s1, s0,
        wakeProtoInitial, updateWaiterPhase, updateWaiterRepark, markParkedTaken, wid]
  let s8 : WakeProtoState :=
    { s7 with notices := s7.resolveNotice (NoticeId.mk 1) .accepted }
  let s9 : WakeProtoState := { s8 with waiters := updateWaiterPhase s8.waiters wid .done }
  have hStale : ¬ (∃ t, WakeProtoStep (.settleWaiter (NoticeId.mk 0) wid
      (Generation.mk 1)) s7 t) := by
    intro h
    rcases h with ⟨t, step⟩
    cases step with
    | settleWaiter captured current =>
        have hNo : ¬ (∃ n ∈ s7.notices, n.noticeId = NoticeId.mk 0 ∧
          ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = Generation.mk 1 ∧
            dw.resolution.isSome = true) := by decide
        exact hNo captured
  have hFoundR : ∃ n ∈ s7.notices, n.noticeId = NoticeId.mk 1 ∧ n.status = .detached := by
    refine ⟨{ noticeId := NoticeId.mk 1, payload := some b,
              waiters := detachedParked s6.waiters, status := .detached }, ?_, rfl, rfl⟩
    simp [s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial]
  have hAllowedR : ∃ n ∈ s7.notices, n.noticeId = NoticeId.mk 1 ∧
      s7.noticeAllows n .accepted := by
    refine ⟨{ noticeId := NoticeId.mk 1, payload := some b,
              waiters := detachedParked s6.waiters, status := .detached }, ?_, rfl, ?_⟩
    · simp [s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial]
    · decide
  have hResolve : WakeProtoStep (.resolve (NoticeId.mk 1) .accepted) s7 s8 :=
    WakeProtoStep.resolve hFoundR hAllowedR
  have hCap : ∃ n ∈ s8.notices, n.noticeId = NoticeId.mk 1 ∧
      ∃ dw ∈ n.waiters, dw.waiterId = wid ∧ dw.generation = Generation.mk 1 ∧
        dw.resolution.isSome = true := by
    refine ⟨{ noticeId := NoticeId.mk 1, payload := some b,
              waiters := resolveDetachedEntries (detachedParked s6.waiters) .accepted,
              status := .delivered .accepted }, ?_, rfl, ?_⟩
    · simp [s8, s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
        updateWaiterRepark, markParkedTaken, WakeProtoState.resolveNotice, wid]
    · refine ⟨{ waiterId := wid, owner := none, policy := .fallback,
                generation := Generation.mk 1, resolution := some .accepted }, ?_, rfl, rfl, rfl⟩
      simp [resolveDetachedEntries, detachedParked, WakeProtoWaiter.detached?, s6, s5, s4, s3,
        s2, s1, s0, wakeProtoInitial, updateWaiterPhase, updateWaiterRepark, markParkedTaken, wid]
  have hCur : ∃ w ∈ s8.waiters, w.id = wid ∧ w.generation = Generation.mk 1 ∧
      w.phase = .taken := by
    refine ⟨{ id := wid, phase := .taken, owner := none, policy := .fallback,
              generation := Generation.mk 1 }, ?_, rfl, rfl, rfl⟩
    simp [s8, s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
      updateWaiterRepark, markParkedTaken, wid, WakeProtoState.resolveNotice]
  have hSettle : WakeProtoStep (.settleWaiter (NoticeId.mk 1) wid (Generation.mk 1))
      s8 s9 :=
    WakeProtoStep.settleWaiter hCap hCur
  have hDone : ∃ w ∈ s9.waiters, w.id = wid ∧ w.phase = .done := by
    refine ⟨{ id := wid, phase := .done, owner := none, policy := .fallback,
              generation := Generation.mk 1 }, ?_, rfl, rfl⟩
    simp [s9, s8, s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase,
      updateWaiterRepark, markParkedTaken, wid]
  refine ⟨a, b, wid, s7, s8, s9, by decide, hr, hTaken, hNotice0, hNotice1, hStale,
    hResolve, hSettle, hDone⟩

/-- Positive witness: one detached batch with a stopped strict owner and a live owner resolves
per entry — strict refusal records a named cleanup owner, while the live owner accepts; the whole
notice cannot be collapsed to one outcome because whole-notice strict refusal is refused. -/
theorem wake_mixed_notice_per_entry_resolution_witness :
    ∃ (o7 o8 o9 : OwnerId) (w0 w1 : WaiterId) (sBatch sResolved : WakeProtoState),
      o7 ≠ o8 ∧ WakeProtoReachable sBatch ∧
        (∃ n ∈ sBatch.notices, n.noticeId = NoticeId.mk 0 ∧
          ∃ dw0 ∈ n.waiters, dw0.waiterId = w0 ∧ dw0.generation = Generation.mk 0 ∧
            dw0.owner = some o7 ∧ dw0.policy = .strict ∧
          ∃ dw1 ∈ n.waiters, dw1.waiterId = w1 ∧ dw1.generation = Generation.mk 1 ∧
            dw1.owner = some o8 ∧ dw1.policy = .strict) ∧
        ¬ (∃ t, WakeProtoStep (.resolve (NoticeId.mk 0) .strictRefused) sBatch t) ∧
        WakeProtoStep (.resolveEntry (NoticeId.mk 0) w0 (Generation.mk 0) .strictRefused
          (some o9)) sBatch sResolved ∧
        (∃ n ∈ sResolved.notices, n.noticeId = NoticeId.mk 0 ∧
          n.status = .detached ∧
          ∃ dw0 ∈ n.waiters, dw0.waiterId = w0 ∧ dw0.generation = Generation.mk 0 ∧
            dw0.resolution = some .strictRefused ∧ dw0.cleanupOwner = some o9 ∧
          ∃ dw1 ∈ n.waiters, dw1.waiterId = w1 ∧ dw1.generation = Generation.mk 1 ∧
            dw1.owner = some o8 ∧ dw1.resolution = none ∧ dw1.retired = false ∧
            sResolved.entryAllows dw1 .accepted) := by
  let o7 : OwnerId := OwnerId.mk 7
  let o8 : OwnerId := OwnerId.mk 8
  let o9 : OwnerId := OwnerId.mk 9
  let w0 : WaiterId := WaiterId.mk 0
  let w1 : WaiterId := WaiterId.mk 1
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState := { s0 with admittedOwners := s0.admittedOwners ++ [o7] }
  let s2 : WakeProtoState := { s1 with admittedOwners := s1.admittedOwners ++ [o8] }
  let s3 : WakeProtoState := { s2 with admittedOwners := s2.admittedOwners ++ [o9] }
  let s4 : WakeProtoState :=
    { s3 with
      waiters := s3.waiters ++
        [{ id := w0, phase := .preparing, owner := some o7, policy := .strict,
           generation := Generation.mk s3.generationCounter }]
      generationCounter := s3.generationCounter + 1 }
  let s5 : WakeProtoState :=
    { s4 with
      waiters := s4.waiters ++
        [{ id := w1, phase := .preparing, owner := some o8, policy := .strict,
           generation := Generation.mk s4.generationCounter }]
      generationCounter := s4.generationCounter + 1 }
  let s6 : WakeProtoState := { s5 with waiters := updateWaiterPhase s5.waiters w0 .parked }
  let s7 : WakeProtoState := { s6 with waiters := updateWaiterPhase s6.waiters w1 .parked }
  let s8 : WakeProtoState := { s7 with stoppedOwners := s7.stoppedOwners ++ [(o7, o9)] }
  let s9 : WakeProtoState :=
    { s8 with closePhase := .closing,
              waiters := markParkedTaken s8.waiters,
              notices := [{ noticeId := NoticeId.mk 0, payload := none,
                            waiters := detachedParked s8.waiters, status := .detached }],
              nextNoticeId := 1 }
  let s10Notices : List WakeNotice :=
    s9.resolveNoticeEntry (NoticeId.mk 0) w0 (Generation.mk 0)
      ResolutionOutcome.strictRefused (some o9)
  let s10 : WakeProtoState := { s9 with notices := s10Notices }
  have h1 : WakeProtoStep (.admitOwner o7) s0 s1 := WakeProtoStep.admitOwner (by decide)
  have h2 : WakeProtoStep (.admitOwner o8) s1 s2 := WakeProtoStep.admitOwner (by decide)
  have h3 : WakeProtoStep (.admitOwner o9) s2 s3 := WakeProtoStep.admitOwner (by decide)
  have h4 : WakeProtoStep (.register w0 (some o7) .strict) s3 s4 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h5 : WakeProtoStep (.register w1 (some o8) .strict) s4 s5 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h6 : WakeProtoStep (.park w0) s5 s6 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h7 : WakeProtoStep (.park w1) s6 s7 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h8 : WakeProtoStep (.stopOwner o7 o9) s7 s8 :=
    WakeProtoStep.stopOwner (by decide) (by decide) (by decide)
  have h9 : WakeProtoStep .close s8 s9 :=
    WakeProtoStep.closeWithParked (by decide) (by decide)
  let w0d : DetachedWaiter :=
    { waiterId := w0, owner := some o7, policy := .strict, generation := Generation.mk 0 }
  let w1d : DetachedWaiter :=
    { waiterId := w1, owner := some o8, policy := .strict, generation := Generation.mk 1 }
  have hw0mem : w0d ∈ detachedParked s8.waiters := by
    apply detachedParked_mem (w := { id := w0, phase := .parked, owner := some o7, policy := .strict, generation := Generation.mk 0 })
    · simp [s8, s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase, w0, w1]
    · rfl
  have hw1mem : w1d ∈ detachedParked s8.waiters := by
    apply detachedParked_mem (w := { id := w1, phase := .parked, owner := some o8, policy := .strict, generation := Generation.mk 1 })
    · simp [s8, s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase, w0, w1]
    · rfl
  let notice9 : WakeNotice := { noticeId := NoticeId.mk 0, payload := none, waiters := detachedParked s8.waiters, status := .detached }
  have hNotice9mem : notice9 ∈ s9.notices := by simp [s9, notice9]
  have hFound10 : ∃ n ∈ s9.notices, ∃ dw ∈ n.waiters, n.noticeId = NoticeId.mk 0 ∧
      dw.waiterId = w0 ∧ dw.generation = Generation.mk 0 ∧
      dw.resolution.isNone ∧ dw.retired = false := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := none,
              waiters := detachedParked s8.waiters, status := .detached },
      hNotice9mem, w0d, ?_, rfl, rfl, rfl, rfl, rfl⟩
    change w0d ∈ detachedParked s8.waiters
    exact hw0mem
  have hAllowed10 : ∃ n ∈ s9.notices, n.noticeId = NoticeId.mk 0 ∧
      ∃ dw ∈ n.waiters, dw.waiterId = w0 ∧ dw.generation = Generation.mk 0 ∧
        s9.entryAllows dw .strictRefused ∧
        (.strictRefused = ResolutionOutcome.strictRefused →
          ∃ c, some o9 = some c ∧ dw.cleanupOwner = none) := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := none,
              waiters := detachedParked s8.waiters, status := .detached },
      hNotice9mem, rfl, w0d, ?_, rfl, rfl, ?_, ?_⟩
    · change w0d ∈ detachedParked s8.waiters
      exact hw0mem
    · decide
    · intro _; exact ⟨o9, rfl, rfl⟩
  have hCleanup10 : match ResolutionOutcome.strictRefused, some o9 with
      | .strictRefused, some c =>
          ∃ n ∈ s9.notices, n.noticeId = NoticeId.mk 0 ∧
            ∃ dw ∈ n.waiters, dw.waiterId = w0 ∧ dw.generation = Generation.mk 0 ∧
              ∃ owner, dw.owner = some owner ∧ (owner, c) ∈ s9.stoppedOwners
      | .strictRefused, none => False
      | _, some _ => False
      | _, none => True := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := none,
              waiters := detachedParked s8.waiters, status := .detached },
      hNotice9mem, rfl, w0d, ?_, rfl, rfl, o7, rfl, ?_⟩
    · change w0d ∈ detachedParked s8.waiters
      exact hw0mem
    · simp [s9, s8, s7, s6, s5, s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase]
  have h10 : WakeProtoStep (.resolveEntry (NoticeId.mk 0) w0 (Generation.mk 0)
      .strictRefused (some o9)) s9 s10 :=
    WakeProtoStep.resolveEntry hFound10 hAllowed10 hCleanup10
  have hr : WakeProtoReachable s9 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      (WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
        (WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
          WakeProtoReachable.init h1) h2) h3) h4) h5) h6) h7) h8) h9
  have hBatchEntry : ∃ n ∈ s9.notices, n.noticeId = NoticeId.mk 0 ∧
      ∃ dw0 ∈ n.waiters, dw0.waiterId = w0 ∧ dw0.generation = Generation.mk 0 ∧
        dw0.owner = some o7 ∧ dw0.policy = .strict ∧
      ∃ dw1 ∈ n.waiters, dw1.waiterId = w1 ∧ dw1.generation = Generation.mk 1 ∧
        dw1.owner = some o8 ∧ dw1.policy = .strict := by
    refine ⟨{ noticeId := NoticeId.mk 0, payload := none,
              waiters := detachedParked s8.waiters, status := .detached }, ?_, rfl, ?_⟩
    · simp [s9]
    · refine ⟨w0d, ?_, rfl, rfl, rfl, rfl, ?_⟩
      · change w0d ∈ detachedParked s8.waiters
        exact hw0mem
      · refine ⟨w1d, ?_, rfl, rfl, rfl, rfl⟩
        change w1d ∈ detachedParked s8.waiters
        exact hw1mem
  have hWholeRefused : ¬ (∃ t, WakeProtoStep (.resolve (NoticeId.mk 0) .strictRefused)
      s9 t) := by
    intro h
    rcases h with ⟨t, step⟩
    cases step with
    | @resolve s nid outcome found allowed =>
        rcases allowed with ⟨n, hn, hnid, hallows⟩
        have hmem : n ∈ s9.notices := hn
        simp [s9] at hmem
        rcases hmem with rfl
        have hno : ¬ s9.noticeAllows
            { noticeId := NoticeId.mk 0, payload := none,
              waiters := detachedParked s8.waiters, status := .detached }
            .strictRefused := by decide
        exact hno hallows
  have hResolvedEntry : ∃ n ∈ s10.notices, n.noticeId = NoticeId.mk 0 ∧
      n.status = .detached ∧
      ∃ dw0 ∈ n.waiters, dw0.waiterId = w0 ∧ dw0.generation = Generation.mk 0 ∧
        dw0.resolution = some .strictRefused ∧ dw0.cleanupOwner = some o9 ∧
      ∃ dw1 ∈ n.waiters, dw1.waiterId = w1 ∧ dw1.generation = Generation.mk 1 ∧
        dw1.owner = some o8 ∧ dw1.resolution = none ∧ dw1.retired = false ∧
        s10.entryAllows dw1 .accepted := by
    let rw0 : List DetachedWaiter :=
      resolveDetachedEntry (detachedParked s8.waiters) w0 (Generation.mk 0)
        ResolutionOutcome.strictRefused (some o9)
    let n10 : WakeNotice := { notice9 with waiters := rw0 }
    let dw0r : DetachedWaiter :=
      { waiterId := w0, owner := some o7, policy := .strict, generation := Generation.mk 0, resolution := some .strictRefused, retired := false, cleanupOwner := some o9 }
    let dw1r : DetachedWaiter :=
      { waiterId := w1, owner := some o8, policy := .strict, generation := Generation.mk 1 }
    have hMem : n10 ∈ s10.notices := by
      simp [n10, s10, s10Notices, s9, WakeProtoState.resolveNoticeEntry, notice9, rw0, hNotice9mem]
    have hw0res : dw0r ∈ rw0 := by
      unfold rw0 resolveDetachedEntry
      refine List.mem_map.mpr ⟨w0d, hw0mem, ?_⟩
      simp [dw0r, w0d, w0]
    have hw1res : dw1r ∈ rw0 := by
      unfold rw0 resolveDetachedEntry
      refine List.mem_map.mpr ⟨w1d, hw1mem, ?_⟩
      simp [dw1r, w1d, w1, w0]
    refine ⟨n10, hMem, rfl, rfl, dw0r, hw0res, rfl, rfl, rfl, rfl, ?_⟩
    refine ⟨dw1r, hw1res, rfl, rfl, rfl, rfl, rfl, ?_⟩
    decide
  refine ⟨o7, o8, o9, w0, w1, s9, s10, by decide, hr, hBatchEntry, hWholeRefused, h10,
    hResolvedEntry⟩

/-- Positive witness: `wakeShared` on an owner-route waiter records a refusal and never counts a
shared delivery. -/
theorem wake_shared_owner_route_refused_witness :
    ∃ sRefused : WakeProtoState,
      WakeProtoReachable sRefused ∧ sRefused.sharedWakeRefusals = 1 ∧
        sRefused.sharedWakeWakes = 0 ∧ sRefused.ready = false ∧
        ∃ w ∈ sRefused.waiters, w.id = WaiterId.mk 0 ∧ w.phase = .parked ∧
          w.owner = some (OwnerId.mk 7) := by
  let o7 : OwnerId := OwnerId.mk 7
  let wid : WaiterId := WaiterId.mk 0
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState := { s0 with admittedOwners := [o7] }
  let s2 : WakeProtoState := { s1 with waiters := s1.waiters ++
    [{ id := wid, phase := .preparing, owner := some o7, policy := .fallback,
       generation := Generation.mk 0 }], generationCounter := 1 }
  let s3 : WakeProtoState := { s2 with waiters := updateWaiterPhase s2.waiters wid .parked }
  let s4 : WakeProtoState := { s3 with sharedWakeRefusals := s3.sharedWakeRefusals + 1 }
  have h1 : WakeProtoStep (.admitOwner o7) s0 s1 := WakeProtoStep.admitOwner (by decide)
  have h2 : WakeProtoStep (.register wid (some o7) .fallback) s1 s2 :=
    WakeProtoStep.register (by decide) (by decide) (by decide)
  have h3 : WakeProtoStep (.park wid) s2 s3 := WakeProtoStep.park (by decide) (by decide) (by decide)
  have h4 : WakeProtoStep (.wakeShared wid) s3 s4 :=
    WakeProtoStep.wakeSharedOwnerRefused (owner := o7) (by decide) (by decide)
  have hr : WakeProtoReachable s4 :=
    WakeProtoReachable.step (WakeProtoReachable.step (WakeProtoReachable.step
      (WakeProtoReachable.step WakeProtoReachable.init h1) h2) h3) h4
  refine ⟨s4, hr, by decide, by decide, by decide, ?_⟩
  refine ⟨{ id := wid, phase := .parked, owner := some o7, policy := .fallback,
            generation := Generation.mk 0 }, ?_, rfl, rfl, rfl⟩
  simp [s4, s3, s2, s1, s0, wakeProtoInitial, updateWaiterPhase]

/-- Regression witness: a strict ownerless parked state has a legal commit (unlike the old
`WakeStep` where `commitReadyParkedOwnerless` required the fallback policy). -/
theorem wake_strict_ownerless_commit_regression_witness :
    ∃ s : WakeProtoState,
      s.waiters = [{ id := WaiterId.mk 0, phase := .parked, owner := none,
                     policy := .strict, generation := Generation.mk 0 }] ∧
        s.ready = false ∧ ∃ t, WakeProtoStep (.commit (PayloadId.mk 1)) s t := by
  let wid : WaiterId := WaiterId.mk 0
  let s : WakeProtoState :=
    { wakeProtoInitial with waiters :=
        [{ id := wid, phase := .parked, owner := none, policy := .strict,
           generation := Generation.mk 0 }] }
  have hasParked : ∃ w ∈ s.waiters, w.phase = .parked :=
    ⟨{ id := wid, phase := .parked, owner := none, policy := .strict,
       generation := Generation.mk 0 }, by simp [s], rfl⟩
  have step : WakeProtoStep (.commit (PayloadId.mk 1)) s
      { s with committed := true, ready := true, committedPayload := some (PayloadId.mk 1),
               waiters := markParkedTaken s.waiters,
               notices := [{ noticeId := NoticeId.mk s.nextNoticeId,
                             payload := some (PayloadId.mk 1),
                             waiters := detachedParked s.waiters, status := .detached }],
               nextNoticeId := s.nextNoticeId + 1 } :=
    WakeProtoStep.commitDetach (by decide) (by decide) hasParked
  exact ⟨s, by decide, by decide, _, step⟩

/-! ## SPSC arm/subscription protocol, separate from the wake model -/

/-- The SPSC arm/subscription protocol state, separate from the wake model's `armed` bit. The
consumer arms its subscription while the ring is empty; the producer clears the subscription on
publication; a queued item with no subscriber and no kick is normal; a publication that clears a
subscription leaves a named notification obligation for that claimant (or an explicit fault). -/
structure SpscArmState where
  phase : ClosePhase := .open
  subscription : Bool := false
  subscriber : Option WaiterId := none
  queued : List PayloadId := []
  ready : Bool := false
  parkedWaiter : Option WaiterId := none
  /-- Runnable rechecks: waiters that were notified, faulted or closed and can execute a recheck
  even after the subscription bit is cleared. -/
  recheckQueue : List WaiterId := []
  obligation : Option (WaiterId × PayloadId) := none
  explicitFault : Bool := false
  observed : List PayloadId := []
  wakeWakes : Nat := 0
  closeCount : Nat := 0
deriving DecidableEq, Repr

def addRecheck (l : List WaiterId) (w : WaiterId) : List WaiterId :=
  if w ∈ l then l else w :: l

/-- Notification responsibility invariant: every parked waiter has a live matching subscription,
a named notification obligation, a runnable recheck, or a non-open phase; an obligation cannot be
silently dropped into an open state without a runnable recheck; a fault closes admission. -/
structure ArmInv (s : SpscArmState) : Prop where
  parked_has_path : ∀ w, s.parkedWaiter = some w →
    (s.subscription = true ∧ s.subscriber = some w) ∨
      (∃ p, s.obligation = some (w, p)) ∨ w ∈ s.recheckQueue ∨ s.phase ≠ .open
  subscription_matches_parked : ∀ w, s.parkedWaiter = some w → s.subscription = true →
    s.subscriber = some w
  queued_ready : s.queued ≠ [] → s.ready = true
  fault_closed : s.explicitFault = true → s.phase ≠ .open

def spscArmInitial : SpscArmState := {}

/-- Explicit abstraction map to the wake model: only an armed consumer waiting on an empty ring
projects to a wake-arm bit. The wake model is not forced to equate its bit with the physical
subscription after a publication clears it. -/
def SpscArmState.projectedWakeArmed (s : SpscArmState) : Bool :=
  s.subscription && s.queued.isEmpty

def SpscArmState.WakeProjection (s : SpscArmState) (w : WakeState) : Prop :=
  w.armed = s.projectedWakeArmed ∧ (s.queued ≠ [] → w.armed = false)

inductive ArmOp where
  | arm (waiter : WaiterId)
  | clearSubscription
  | publish (pid : PayloadId)
  | kickSuccess
  | kickFailure
  | park (waiter : WaiterId)
  | recheck
  | close
deriving DecidableEq, Repr

inductive ArmStep : ArmOp → SpscArmState → SpscArmState → Prop where
  | armWhileEmpty {s : SpscArmState} {w : WaiterId}
      (openPhase : s.phase = .open) (empty : s.queued = [])
      (unsubscribed : s.subscription = false) (noneParked : s.parkedWaiter = none) :
      ArmStep (.arm w) s
        { s with subscription := true, subscriber := some w, ready := false }
  | clearSubscription {s : SpscArmState} (armed : s.subscription = true)
      (noneParked : s.parkedWaiter = none) :
      ArmStep .clearSubscription s
        { s with subscription := false, subscriber := none }
  | publishNoSubscriber {s : SpscArmState} {pid : PayloadId}
      (openPhase : s.phase = .open) (unsubscribed : s.subscription = false)
      (empty : s.queued = []) :
      ArmStep (.publish pid) s
        { s with queued := s.queued ++ [pid], ready := true }
  | publishWithSubscriber {s : SpscArmState} {pid : PayloadId} {w : WaiterId}
      (openPhase : s.phase = .open) (subscribed : s.subscription = true)
      (subscriberEq : s.subscriber = some w) (empty : s.queued = []) :
      ArmStep (.publish pid) s
        { s with subscription := false
                 subscriber := none
                 queued := s.queued ++ [pid]
                 ready := true
                 obligation := some (w, pid) }
  | kickSuccess {s : SpscArmState} {w : WaiterId} {pid : PayloadId}
      (owed : s.obligation = some (w, pid)) :
      ArmStep .kickSuccess s
        { s with obligation := none
                 wakeWakes := s.wakeWakes + 1
                 recheckQueue := addRecheck s.recheckQueue w }
  | kickFailure {s : SpscArmState} {w : WaiterId} {pid : PayloadId}
      (owed : s.obligation = some (w, pid)) :
      ArmStep .kickFailure s
        { s with explicitFault := true
                 obligation := none
                 phase := (if s.queued = [] then .closed else .closing)
                 recheckQueue := addRecheck s.recheckQueue w }
  | park {s : SpscArmState} {w : WaiterId}
      (openPhase : s.phase = .open) (notReady : s.ready = false)
      (noneParked : s.parkedWaiter = none)
      (path : (s.subscription = true ∧ s.subscriber = some w) ∨ w ∈ s.recheckQueue)
      (subMatch : s.subscription = true → s.subscriber = some w) :
      ArmStep (.park w) s { s with parkedWaiter := some w }
  | recheckObservesWork {s : SpscArmState}
      (nonempty : ∃ pid ∈ s.queued, True) :
      ArmStep .recheck s
        { s with queued := []
                 ready := false
                 obligation := none
                 parkedWaiter := none
                 recheckQueue := []
                 observed := s.observed ++ s.queued }
  | recheckEmpty {s : SpscArmState} (empty : s.queued = []) :
      ArmStep .recheck s
        { s with ready := false, parkedWaiter := none, recheckQueue := [] }
  | closeEmpty {s : SpscArmState} {w : WaiterId}
      (openPhase : s.phase = .open) (empty : s.queued = [])
      (parked : s.parkedWaiter = some w) :
      ArmStep .close s
        { s with phase := .closed
                 subscription := false
                 subscriber := none
                 parkedWaiter := none
                 recheckQueue := addRecheck s.recheckQueue w
                 closeCount := s.closeCount + 1 }
  | closeEmptyUnparked {s : SpscArmState}
      (openPhase : s.phase = .open) (empty : s.queued = [])
      (noneParked : s.parkedWaiter = none) :
      ArmStep .close s
        { s with phase := .closed
                 subscription := false
                 subscriber := none
                 closeCount := s.closeCount + 1 }
  | closeWithQueued {s : SpscArmState}
      (openPhase : s.phase = .open) (nonempty : ∃ pid ∈ s.queued, True) :
      ArmStep .close s
        { s with phase := .closing
                 subscription := false
                 subscriber := none
                 parkedWaiter := none
                 recheckQueue :=
                   match s.parkedWaiter with
                   | some w => addRecheck s.recheckQueue w
                   | none => s.recheckQueue
                 closeCount := s.closeCount + 1 }

inductive ArmReachable : SpscArmState → Prop where
  | init : ArmReachable spscArmInitial
  | step {op : ArmOp} {s t : SpscArmState} :
      ArmReachable s → ArmStep op s t → ArmReachable t

private theorem mem_addRecheck_of_mem {l : List WaiterId} {w x : WaiterId}
    (hx : x ∈ l) : x ∈ addRecheck l w := by
  unfold addRecheck
  by_cases h : w ∈ l
  · simp [h]; exact hx
  · simp [h]; exact Or.inr hx

private theorem mem_addRecheck_self (l : List WaiterId) (w : WaiterId) :
    w ∈ addRecheck l w := by
  unfold addRecheck
  by_cases h : w ∈ l <;> simp [h]

theorem armInitial_inv : ArmInv spscArmInitial := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · intro w hw; simp [spscArmInitial] at hw
  · intro w hw; simp [spscArmInitial] at hw
  · intro hq; simp [spscArmInitial] at hq
  · intro hf; simp [spscArmInitial] at hf

private theorem arm_step_inv {op : ArmOp} {s t : SpscArmState}
    (st : ArmStep op s t) (h : ArmInv s) : ArmInv t := by
  have neq_open_of_closed : ClosePhase.closed ≠ .open := by decide
  have neq_open_of_closing : ClosePhase.closing ≠ .open := by decide
  cases st with
  | @armWhileEmpty s w openPhase empty unsubscribed noneParked =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro x hx
        have hx' : s.parkedWaiter = some x := by simpa using hx
        rw [noneParked] at hx'; cases hx'
      · intro x hx
        have hx' : s.parkedWaiter = some x := by simpa using hx
        rw [noneParked] at hx'; cases hx'
      · intro hq
        have : s.queued = [] := empty
        rw [this] at hq
        exact absurd rfl hq
      · intro hf
        have hc := h.fault_closed hf
        rw [openPhase] at hc
        exact absurd rfl hc
  | @clearSubscription s armed noneParked =>
      refine ⟨?_, ?_, h.queued_ready, h.fault_closed⟩
      · intro x hx
        have hx' : s.parkedWaiter = some x := hx
        rw [noneParked] at hx'; cases hx'
      · intro x hx
        have hx' : s.parkedWaiter = some x := hx
        rw [noneParked] at hx'; cases hx'
  | @publishNoSubscriber s pid openPhase unsubscribed empty =>
      refine ⟨?_, ?_, ?_, h.fault_closed⟩
      · intro x hx
        rcases h.parked_has_path x hx with hpath | hpath | hpath | hpath
        · exact absurd hpath.1 (by rw [unsubscribed]; decide)
        · exact Or.inr (Or.inl hpath)
        · exact Or.inr (Or.inr (Or.inl hpath))
        · exact Or.inr (Or.inr (Or.inr hpath))
      · intro x hx hsub
        rw [unsubscribed] at hsub
        cases hsub
      · intro hq; rfl
  | @publishWithSubscriber s pid w openPhase subscribed subscriberEq empty =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro x hx
        rcases h.parked_has_path x hx with hpath | hpath | hpath | hpath
        · have hxw : x = w := by
            have hs := h.subscription_matches_parked x hx hpath.1
            exact Option.some.inj (hs.symm.trans subscriberEq)
          subst x
          exact Or.inr (Or.inl ⟨pid, rfl⟩)
        · rcases hpath with ⟨p, hp⟩
          have hxw : x = w := by
            have hs := h.subscription_matches_parked x hx subscribed
            exact Option.some.inj (hs.symm.trans subscriberEq)
          subst x
          exact Or.inr (Or.inl ⟨pid, rfl⟩)
        · exact Or.inr (Or.inr (Or.inl hpath))
        · exact Or.inr (Or.inr (Or.inr hpath))
      · intro x hx hsub
        simp at hsub
      · intro hq; rfl
      · intro hf
        exact h.fault_closed hf
  | @kickSuccess s w pid owed =>
      refine ⟨?_, h.subscription_matches_parked, h.queued_ready, h.fault_closed⟩
      · intro x hx
        rcases h.parked_has_path x hx with hpath | hpath | hpath | hpath
        · exact Or.inl hpath
        · rcases hpath with ⟨p, hp⟩
          have hpair : (x, p) = (w, pid) := Option.some.inj (hp.symm.trans owed)
          have hxw : x = w := congrArg Prod.fst hpair
          subst x
          exact Or.inr (Or.inr (Or.inl (mem_addRecheck_self s.recheckQueue w)))
        · exact Or.inr (Or.inr (Or.inl (mem_addRecheck_of_mem hpath)))
        · exact Or.inr (Or.inr (Or.inr hpath))
  | @kickFailure s w pid owed =>
      refine ⟨?_, h.subscription_matches_parked, h.queued_ready, ?_⟩
      · intro x hx
        refine Or.inr (Or.inr (Or.inr ?_))
        by_cases hq : s.queued = []
        · simp [hq]
        · simp [hq]
      · intro hf
        by_cases hq : s.queued = []
        · simp [hq]
        · simp [hq]
  | @park s w openPhase notReady noneParked path subMatch =>
      refine ⟨?_, ?_, h.queued_ready, h.fault_closed⟩
      · intro x hx
        have hxw : x = w := by simpa using hx.symm
        subst x
        rcases path with hpath | hpath
        · exact Or.inl hpath
        · exact Or.inr (Or.inr (Or.inl hpath))
      · intro x hx hsub
        have hxw : x = w := by simpa using hx.symm
        subst x
        exact subMatch hsub
  | @recheckObservesWork s nonempty =>
      refine ⟨?_, ?_, ?_, h.fault_closed⟩
      · intro x hx; simp at hx
      · intro x hx; simp at hx
      · intro hq; simp at hq
  | @recheckEmpty s empty =>
      refine ⟨?_, ?_, ?_, h.fault_closed⟩
      · intro x hx; simp at hx
      · intro x hx; simp at hx
      · intro hq
        exact absurd empty hq
  | @closeEmpty s w openPhase empty parked =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro x hx; simp at hx
      · intro x hx; simp at hx
      · intro hq
        have : s.queued = [] := empty
        rw [this] at hq; exact absurd rfl hq
      · intro hf
        have hc := h.fault_closed hf
        rw [openPhase] at hc
        exact absurd rfl hc
  | @closeEmptyUnparked s openPhase empty noneParked =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro x hx; simp [noneParked] at hx
      · intro x hx; simp [noneParked] at hx
      · intro hq
        have : s.queued = [] := empty
        rw [this] at hq; exact absurd rfl hq
      · intro hf
        have hc := h.fault_closed hf
        rw [openPhase] at hc
        exact absurd rfl hc
  | @closeWithQueued s openPhase nonempty =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · intro x hx; simp at hx
      · intro x hx; simp at hx
      · intro hq
        exact h.queued_ready hq
      · intro hf
        have hc := h.fault_closed hf
        rw [openPhase] at hc
        exact absurd rfl hc

theorem arm_reachable_inv {s : SpscArmState} (h : ArmReachable s) : ArmInv s := by
  induction h with
  | init => exact armInitial_inv
  | step _ st ih => exact arm_step_inv st ih

/-- Every reachable parked consumer has a live matching subscription, a named notification
obligation, a runnable recheck or a non-open phase; park without a notification path is refused. -/
theorem arm_parked_has_notification_path {s : SpscArmState} (h : ArmReachable s)
    {w : WaiterId} (parked : s.parkedWaiter = some w) :
    (s.subscription = true ∧ s.subscriber = some w) ∨
      (∃ p, s.obligation = some (w, p)) ∨ w ∈ s.recheckQueue ∨ s.phase ≠ .open :=
  (arm_reachable_inv h).parked_has_path w parked

theorem arm_park_without_notification_path_refused :
    ∃ s : SpscArmState, ArmReachable s ∧ s.parkedWaiter = none ∧
      s.subscription = false ∧ s.recheckQueue = [] ∧
      ¬ (∃ t, ArmStep (.park (WaiterId.mk 0)) s t) := by
  refine ⟨spscArmInitial, ArmReachable.init, rfl, rfl, rfl, ?_⟩
  intro h
  rcases h with ⟨t, step⟩
  cases step with
  | park _ _ _ path _ =>
      rcases path with hp | hp
      · simp [spscArmInitial] at hp
      · simp [spscArmInitial] at hp

/-- A kick failure records an explicit fault and closes admission; no further publication or
open-phase operation is admitted, and the notified waiter becomes runnable. -/
theorem arm_kick_failure_closes_admission {s t : SpscArmState}
    (h : ArmStep .kickFailure s t) :
    t.explicitFault = true ∧ t.phase ≠ .open ∧ t.obligation = none ∧
      ∃ w, w ∈ t.recheckQueue := by
  cases h with
  | @kickFailure s w pid owed =>
      refine ⟨rfl, ?_, rfl, w, mem_addRecheck_self s.recheckQueue w⟩
      by_cases hq : s.queued = []
      · simp [hq]
      · simp [hq]

/-- The explicit abstraction-map precondition: the wake-arm projection agrees with the physical
subscription only while the consumer is armed on an empty ring. -/
theorem arm_projection_requires_empty {s : SpscArmState} (armed : s.projectedWakeArmed = true) :
    s.subscription = true ∧ s.queued = [] := by
  unfold SpscArmState.projectedWakeArmed at armed
  cases hs : s.subscription with
  | false => simp [hs] at armed
  | true =>
      simp only [hs, Bool.true_and] at armed
      refine ⟨rfl, ?_⟩
      cases hq : s.queued with
      | nil => rfl
      | cons pid rest => simp [hq] at armed

/-- Positive witness: consumer arms while empty, then parks with the subscription bit still true
and readiness false; park never consults the subscription bit. -/
theorem arm_then_park_legal_witness :
    ∃ sArmed sParked : SpscArmState,
      ArmReachable sArmed ∧ ArmStep (.park (WaiterId.mk 0)) sArmed sParked ∧
        sArmed.subscription = true ∧ sArmed.ready = false ∧
        sParked.subscription = true ∧ sParked.parkedWaiter = some (WaiterId.mk 0) ∧
        sParked.projectedWakeArmed = true := by
  let w0 : WaiterId := WaiterId.mk 0
  let s0 := spscArmInitial
  let s1 : SpscArmState := { s0 with subscription := true, subscriber := some w0, ready := false }
  let s2 : SpscArmState := { s1 with parkedWaiter := some w0 }
  have h1 : ArmStep (.arm w0) s0 s1 :=
    ArmStep.armWhileEmpty (by decide) (by decide) (by decide) (by decide)
  have h2 : ArmStep (.park w0) s1 s2 :=
    ArmStep.park (by decide) (by decide) (by decide) (by decide) (by decide)
  have hr : ArmReachable s1 := ArmReachable.step ArmReachable.init h1
  exact ⟨s1, s2, hr, h2, by decide, by decide, by decide, by decide, by decide⟩

/-- Positive witness: publication before arming is a normal queued item with no subscriber and no
kick; arming after publication is refused, and recheck observes the work. -/
theorem publish_before_arm_recheck_witness :
    ∃ sPublished sObserved : SpscArmState,
      ArmReachable sPublished ∧
        sPublished.queued = [PayloadId.mk 1] ∧ sPublished.subscription = false ∧
        sPublished.obligation = none ∧ sPublished.explicitFault = false ∧
        ¬ (∃ t, ArmStep (.arm (WaiterId.mk 0)) sPublished t) ∧
        ArmStep .recheck sPublished sObserved ∧
        sObserved.observed = [PayloadId.mk 1] ∧ sObserved.queued = [] := by
  let w0 : WaiterId := WaiterId.mk 0
  let pid : PayloadId := PayloadId.mk 1
  let s0 := spscArmInitial
  let s1 : SpscArmState := { s0 with queued := s0.queued ++ [pid], ready := true }
  let s2 : SpscArmState :=
    { s1 with queued := [], ready := false, obligation := none,
              observed := s1.observed ++ s1.queued }
  have h1 : ArmStep (.publish pid) s0 s1 :=
    ArmStep.publishNoSubscriber (by decide) (by decide) (by decide)
  have hnonempty : ∃ p ∈ s1.queued, True := ⟨pid, by simp [s1], trivial⟩
  have h2 : ArmStep .recheck s1 s2 :=
    ArmStep.recheckObservesWork hnonempty
  have hr : ArmReachable s1 := ArmReachable.step ArmReachable.init h1
  refine ⟨s1, s2, hr, by decide, by decide, by decide, by decide, ?_, h2, ?_, by decide⟩
  · intro h
    rcases h with ⟨t, step⟩
    cases step with
    | armWhileEmpty _ empty _ => simp [s1] at empty
  · simp [s2, s1, s0, spscArmInitial, pid]

/-- Positive witness: consumer arms before publication; producer clears the subscription on
publication and leaves a named obligation for that claimant; a first kick failure leaves an
explicit fault; a successful kick clears the obligation and counts one wake. -/
theorem arm_then_publish_race_witness :
    ∃ sArmed sPublished sKicked sFailed : SpscArmState,
      ArmReachable sArmed ∧
        ArmStep (.publish (PayloadId.mk 1)) sArmed sPublished ∧
        sPublished.subscription = false ∧
        sPublished.queued = [PayloadId.mk 1] ∧
        sPublished.obligation = some (WaiterId.mk 0, PayloadId.mk 1) ∧
        ArmStep .kickSuccess sPublished sKicked ∧
        sKicked.obligation = none ∧ sKicked.wakeWakes = 1 ∧
        ArmStep .kickFailure sPublished sFailed ∧
        sFailed.explicitFault = true ∧ sFailed.obligation = none := by
  let w0 : WaiterId := WaiterId.mk 0
  let pid : PayloadId := PayloadId.mk 1
  let s0 := spscArmInitial
  let s1 : SpscArmState := { s0 with subscription := true, subscriber := some w0, ready := false }
  let s2 : SpscArmState :=
    { s1 with subscription := false, subscriber := none, queued := [pid],
              ready := true, obligation := some (w0, pid) }
  let s3 : SpscArmState :=
    { s2 with obligation := none, wakeWakes := 1, recheckQueue := [w0] }
  let s4 : SpscArmState :=
    { s2 with explicitFault := true, obligation := none, phase := .closing,
              recheckQueue := [w0] }
  have h1 : ArmStep (.arm w0) s0 s1 :=
    ArmStep.armWhileEmpty (by decide) (by decide) (by decide) (by decide)
  have h2 : ArmStep (.publish pid) s1 s2 :=
    ArmStep.publishWithSubscriber (by decide) (by decide) (by decide) (by decide)
  have h3 : ArmStep .kickSuccess s2 s3 :=
    ArmStep.kickSuccess (w := w0) (pid := pid) (by decide)
  have h4 : ArmStep .kickFailure s2 s4 :=
    ArmStep.kickFailure (w := w0) (pid := pid) (by decide)
  have hr : ArmReachable s1 := ArmReachable.step ArmReachable.init h1
  exact ⟨s1, s2, s3, s4, hr, h2, by decide, by decide, by decide, h3, by decide, by decide,
    h4, by decide, by decide⟩

/-- A closed arm state refuses publication: no producer can publish after close. -/
theorem arm_publish_after_close_refused {s t : SpscArmState} {pid : PayloadId}
    (closed : s.phase ≠ .open) : ¬ ArmStep (.publish pid) s t := by
  intro h
  cases h with
  | publishNoSubscriber openPhase _ _ => exact closed openPhase
  | publishWithSubscriber openPhase _ _ _ => exact closed openPhase

/-- Positive witness: close while armed and empty is legal and clears the subscription into terminal
closed. -/
theorem close_while_armed_empty_witness :
    ∃ sArmed sClosed : SpscArmState,
      ArmReachable sArmed ∧ sArmed.subscription = true ∧ sArmed.queued = [] ∧
        ArmStep .close sArmed sClosed ∧ sClosed.phase = .closed ∧
        sClosed.subscription = false ∧ sClosed.projectedWakeArmed = false := by
  let w0 : WaiterId := WaiterId.mk 0
  let s0 := spscArmInitial
  let s1 : SpscArmState := { s0 with subscription := true, subscriber := some w0, ready := false }
  let s2 : SpscArmState :=
    { s1 with phase := .closed, subscription := false, subscriber := none, closeCount := 1 }
  have h1 : ArmStep (.arm w0) s0 s1 :=
    ArmStep.armWhileEmpty (by decide) (by decide) (by decide) (by decide)
  have h2 : ArmStep .close s1 s2 :=
    ArmStep.closeEmptyUnparked (by decide) (by decide) (by decide)
  have hr : ArmReachable s1 := ArmReachable.step ArmReachable.init h1
  exact ⟨s1, s2, hr, by decide, by decide, h2, by decide, by decide, by decide⟩

/-- Race obligation law: the consumer racing a publication either observes work on recheck or the
post-publication state carries a named notification obligation for its claimant, or an explicit
fault was recorded. -/
theorem arm_race_obligation_or_observation {s t : SpscArmState}
    (h : ArmStep (.publish (PayloadId.mk 1)) s t) :
    t.obligation.isSome ∨ t.explicitFault = true ∨
      (∀ t', ArmStep .recheck t t' → t'.observed ≠ [] ∧ t'.queued = []) := by
  cases h with
  | publishNoSubscriber _ _ _ =>
      refine Or.inr (Or.inr ?_)
      intro t' ht'
      cases ht' with
      | recheckObservesWork nonempty =>
          rcases nonempty with ⟨pid, hpid, _⟩
          simp only [List.mem_singleton] at hpid
          exact ⟨by simp [hpid], rfl⟩
      | recheckEmpty empty =>
          simp [empty] at *
  | publishWithSubscriber _ _ _ _ =>
      exact Or.inl rfl

/-! ## Bounded primitives: queue/channel, semaphore, mutex -/

/-- Uniform refusal class. Sticky refusals stay refused on retry of the same resource generation;
recoverable refusals permit a later retry or a corrected request. -/
inductive RefusalClass where
  /-- Bounded capacity is currently full: recoverable after a take. -/
  | backpressure
  /-- The primitive is closed: sticky for the same resource generation. -/
  | closed
  /-- A non-blocking operation would wait: recoverable. -/
  | wouldBlock
  /-- A transient busy state: recoverable. -/
  | busy
  /-- A refused request shape: recoverable with a corrected request. -/
  | invalid
  /-- A terminal failure of one attempt: recoverable by a new attempt. -/
  | attemptFailed
  /-- An unrecoverable resource or allocation failure: sticky for that resource generation. -/
  | unrecoverable
deriving DecidableEq, Repr

@[expose] def RefusalClass.isSticky : RefusalClass → Bool
  | .backpressure => false
  | .closed => true
  | .wouldBlock => false
  | .busy => false
  | .invalid => false
  | .attemptFailed => false
  | .unrecoverable => true

@[expose] def RefusalClass.isRecoverable (r : RefusalClass) : Bool := !r.isSticky

/-- How a refused operation recovers: corrected request input, state change, a new attempt, or
only a new resource generation because closure/unrecoverable failure sticks to the old one. -/
inductive RefusalDisposition where
  /-- Correct the request input and retry. -/
  | correctedRequest
  /-- Change the resource state (for example drain pressure) and retry. -/
  | stateChange
  /-- Start a fresh attempt (a new attempt identity) and retry. -/
  | newAttempt
  /-- Sticky for the same resource generation; only a new generation can succeed. -/
  | sameGenerationSticky
deriving DecidableEq, Repr

@[expose] def RefusalClass.disposition : RefusalClass → RefusalDisposition
  | .invalid => .correctedRequest
  | .backpressure => .stateChange
  | .wouldBlock => .stateChange
  | .busy => .stateChange
  | .attemptFailed => .newAttempt
  | .closed => .sameGenerationSticky
  | .unrecoverable => .sameGenerationSticky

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

/-- Identity-bearing bounded queue. `items` is the FIFO buffer, `drainedItems` records the
payloads already drained in return order, and `offeredItems` records accepted offers in
sequential-offer order. Sequential offers append to the tail and takes return the head; concurrent
producer arrival order is explicitly unspecified. -/
structure QueueState where
  capacity : Nat := 4
  items : List PayloadId := []
  drainedItems : List PayloadId := []
  offeredItems : List PayloadId := []
  closed : Bool := false
  accepted : Nat := 0
  fullRefusals : Nat := 0
  closedRefusals : Nat := 0
  drained : Nat := 0
deriving DecidableEq, Repr

def QueueState.length (q : QueueState) : Nat := q.items.length

def queueOfCapacity (n : Nat) : QueueState := { capacity := n }

def queueInitial : QueueState := queueOfCapacity 4

/-- Queue creation: a positive capacity creates the queue; zero capacity is refused loudly with
typed `invalid` and yields no queue. -/
def queueCreate (n : Nat) : Outcome QueueState :=
  if 0 < n then .ok (queueOfCapacity n) else .refused .invalid

/-- Non-blocking offer: accepted while open and below capacity, `.full` backpressure at capacity,
`.closed` after close. Accepted offers append their payload identity to the tail. -/
def QueueState.offer (q : QueueState) (pid : PayloadId) : QueueState × OfferOutcome :=
  if q.closed then
    ({ q with closedRefusals := q.closedRefusals + 1 }, .closed)
  else if q.capacity ≤ q.items.length then
    ({ q with fullRefusals := q.fullRefusals + 1 }, .full)
  else
    ({ q with
        items := q.items ++ [pid]
        offeredItems := q.offeredItems ++ [pid]
        accepted := q.accepted + 1 }, .accepted)

/-- Identity-bearing queue take result. -/
structure QueueTakeResult where
  state : QueueState
  item : Option PayloadId
  outcome : TakeOutcome
deriving DecidableEq, Repr

/-- Identity-bearing take: returns the head payload identity, appends it to the drained history in
FIFO order, drains buffered items after close, reports `.empty` while open and empty, and reports
`.closed` only once closed and drained. -/
def QueueState.takeItem (q : QueueState) : QueueTakeResult :=
  match q.items with
  | pid :: rest =>
      { state :=
          { q with
              items := rest
              drainedItems := q.drainedItems ++ [pid]
              drained := q.drained + 1 }
        item := some pid
        outcome := .item }
  | [] =>
      if q.closed then { state := q, item := none, outcome := .closed }
      else { state := q, item := none, outcome := .empty }

/-- Count-visible take projection of the identity-bearing take. -/
def QueueState.take (q : QueueState) : QueueState × TakeOutcome :=
  let r := q.takeItem
  (r.state, r.outcome)

/-- Close is idempotent and preserves buffered items for draining. -/
def QueueState.close (q : QueueState) : QueueState :=
  { q with closed := true }

structure QueueInv (q : QueueState) : Prop where
  capacity_pos : 0 < q.capacity
  bounded : q.items.length ≤ q.capacity
  conservation : q.items.length + q.drained = q.accepted
  drained_len : q.drainedItems.length = q.drained
  accepted_len : q.accepted = q.offeredItems.length
  history_order : q.drainedItems ++ q.items = q.offeredItems

theorem queueOfCapacity_inv (n : Nat) (pos : 0 < n) : QueueInv (queueOfCapacity n) := by
  refine ⟨pos, ?_, ?_, ?_, ?_, ?_⟩ <;> simp [queueOfCapacity]

theorem queueInitial_inv : QueueInv queueInitial :=
  queueOfCapacity_inv 4 (by decide)

private theorem queue_offer_inv (q : QueueState) (pid : PayloadId) (h : QueueInv q) :
    QueueInv (q.offer pid).1 := by
  have hcap := h.capacity_pos
  have hb := h.bounded
  have hcons := h.conservation
  have hdl := h.drained_len
  have hal := h.accepted_len
  have hhist := h.history_order
  unfold QueueState.offer
  by_cases hc : q.closed
  · simp only [hc, ite_true]
    exact ⟨hcap, hb, hcons, hdl, hal, hhist⟩
  · simp only [hc, ite_false, Bool.false_eq_true]
    by_cases hfull : q.capacity ≤ q.items.length
    · simp only [hfull, ite_true]
      exact ⟨hcap, hb, hcons, hdl, hal, hhist⟩
    · simp only [hfull, ite_false]
      have hlt : q.items.length < q.capacity := Nat.lt_of_not_ge hfull
      refine ⟨hcap, ?_, ?_, hdl, ?_, ?_⟩
      · simp only [List.length_append, List.length_singleton]
        omega
      · simp only [List.length_append, List.length_singleton]
        omega
      · simp only [List.length_append, List.length_singleton]
        omega
      · simp only [List.append_assoc]
        rw [← List.append_assoc, hhist]

private theorem queue_take_inv (q : QueueState) (h : QueueInv q) :
    QueueInv (q.take).1 := by
  have hcap := h.capacity_pos
  have hb := h.bounded
  have hcons := h.conservation
  have hdl := h.drained_len
  have hal := h.accepted_len
  have hhist := h.history_order
  unfold QueueState.take QueueState.takeItem
  cases hitems : q.items with
  | nil =>
      by_cases hc : q.closed <;> simp [hitems, hc] <;> exact h
  | cons pid rest =>
      simp only [hitems]
      refine ⟨hcap, ?_, ?_, ?_, hal, ?_⟩
      · dsimp only
        rw [hitems] at hb
        simp only [List.length_cons] at hb ⊢
        omega
      · dsimp only
        rw [hitems] at hcons
        simp only [List.length_cons] at hcons
        omega
      · dsimp only
        simp [List.length_append, hdl]
      · dsimp only
        have hh : q.drainedItems ++ (pid :: rest) = q.offeredItems := by
          rw [← hitems]; exact hhist
        simpa [List.append_assoc] using hh

private theorem queue_close_inv (q : QueueState) (h : QueueInv q) :
    QueueInv q.close := by
  refine ⟨h.capacity_pos, h.bounded, h.conservation, h.drained_len, h.accepted_len,
    h.history_order⟩

/-- Reachability over all positive capacities: `init n` creates a queue of positive capacity `n`. -/
inductive QueueReachable : QueueState → Prop where
  | init (n : Nat) (pos : 0 < n) : QueueReachable (queueOfCapacity n)
  | offer {q : QueueState} (pid : PayloadId) :
      QueueReachable q → QueueReachable (q.offer pid).1
  | take {q : QueueState} : QueueReachable q → QueueReachable (q.take).1
  | close {q : QueueState} : QueueReachable q → QueueReachable q.close

theorem queue_reachable_inv {q : QueueState} (h : QueueReachable q) : QueueInv q := by
  induction h with
  | init n pos => exact queueOfCapacity_inv n pos
  | offer pid _ ih => exact queue_offer_inv _ pid ih
  | take _ ih => exact queue_take_inv _ ih
  | close _ ih => exact queue_close_inv _ ih

/-- Zero-capacity queue creation is refused loudly with typed `invalid` and produces no queue. -/
theorem queue_create_zero_refused :
    queueCreate 0 = .refused .invalid ∧ ¬ ∃ q : QueueState, queueCreate 0 = .ok q := by
  constructor
  · simp [queueCreate]
  · rintro ⟨q, hq⟩
    simp [queueCreate] at hq

/-- Every positive capacity is creatable and satisfies the queue invariant. -/
theorem queue_any_positive_capacity_witness (n : Nat) (pos : 0 < n) :
    ∃ q : QueueState, queueCreate n = .ok q ∧ QueueReachable q ∧
      q.capacity = n ∧ QueueInv q := by
  refine ⟨queueOfCapacity n, ?_, QueueReachable.init n pos, rfl, queueOfCapacity_inv n pos⟩
  simp [queueCreate, pos]

/-- Reachable queues always have positive capacity; a zero-capacity queue is impossible. -/
theorem queue_reachable_capacity_pos {q : QueueState} (h : QueueReachable q) :
    0 < q.capacity := (queue_reachable_inv h).capacity_pos

/-- A closed queue refuses new offers and keeps buffered items drainable. -/
theorem queue_closed_refuses_offer (q : QueueState) (pid : PayloadId)
    (closed : q.closed = true) :
    (q.offer pid).2 = .closed ∧ (q.offer pid).1.length = q.length := by
  unfold QueueState.offer QueueState.length
  simp [closed]

theorem queue_buffered_values_drain_after_close (q : QueueState)
    (buffered : 0 < q.length) :
    (q.close.take).2 = .item ∧ (q.close.take).1.length = q.length - 1 := by
  have hbuf : 0 < q.items.length := buffered
  unfold QueueState.close QueueState.take QueueState.takeItem QueueState.length
  cases hitems : q.items with
  | nil => simp [hitems] at hbuf
  | cons pid rest =>
      simp [hitems]

theorem queue_full_refuses (q : QueueState) (pid : PayloadId)
    (closed : q.closed = false) (full : q.capacity ≤ q.length) :
    (q.offer pid).2 = .full ∧ (q.offer pid).1.length = q.length := by
  have hfull : q.capacity ≤ q.items.length := full
  unfold QueueState.offer QueueState.length
  simp [closed, hfull]

/-- Taking from a queue returns the head identity in FIFO order and records it as drained. -/
theorem queue_take_returns_head {q : QueueState} {pid : PayloadId} {rest : List PayloadId}
    (items : q.items = pid :: rest) :
    (q.takeItem).item = some pid ∧ (q.takeItem).outcome = .item ∧
      (q.takeItem).state.items = rest ∧
      (q.takeItem).state.drainedItems = q.drainedItems ++ [pid] := by
  unfold QueueState.takeItem
  simp [items]

/-- Sequential-offer FIFO witness: offering A then B and draining returns A then B. -/
theorem queue_sequential_fifo_witness :
    ∃ (a b : PayloadId) (qAB qA qEmpty : QueueState),
      a ≠ b ∧ QueueReachable qAB ∧ qAB.offeredItems = [a, b] ∧
      QueueReachable qA ∧ qA = (qAB.takeItem).state ∧
      (qAB.takeItem).item = some a ∧ qA.items = [b] ∧
      qA.drainedItems = [a] ∧
      QueueReachable qEmpty ∧ qEmpty = (qA.takeItem).state ∧
      (qA.takeItem).item = some b ∧ qEmpty.items = [] ∧
      qEmpty.drainedItems = [a, b] := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let q0 := queueOfCapacity 4
  let q1 := (q0.offer a).1
  let q2 := (q1.offer b).1
  let q3 := (q2.takeItem).state
  let q4 := (q3.takeItem).state
  have hr2 : QueueReachable q2 :=
    QueueReachable.offer b (QueueReachable.offer a (QueueReachable.init 4 (by decide)))
  have hr3 : QueueReachable q3 := QueueReachable.take hr2
  have hr4 : QueueReachable q4 := QueueReachable.take hr3
  refine ⟨a, b, q2, q3, q4, by decide, hr2, by decide, hr3, rfl, by decide, by decide,
    by decide, hr4, rfl, by decide, by decide, by decide⟩

/-- Concurrent producer arrival order is explicitly unspecified: interleaving two producers'
offers may produce either sequential order, and no total order between concurrent producers is
claimed. Sequential offers still append to the tail and takes remain FIFO. -/
theorem queue_concurrent_order_unspecified_witness :
    ∃ (a b : PayloadId) (qAB qBA : QueueState),
      a ≠ b ∧ QueueReachable qAB ∧ QueueReachable qBA ∧
      qAB.offeredItems = [a, b] ∧ qBA.offeredItems = [b, a] ∧
      qAB.items = [a, b] ∧ qBA.items = [b, a] ∧
      qAB.accepted = 2 ∧ qBA.accepted = 2 := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let q0 := queueOfCapacity 4
  let qAB := ((q0.offer a).1.offer b).1
  let qBA := ((q0.offer b).1.offer a).1
  refine ⟨a, b, qAB, qBA, by decide, ?_, ?_, by decide, by decide, by decide, by decide,
    by decide, by decide⟩
  · exact QueueReachable.offer b (QueueReachable.offer a (QueueReachable.init 4 (by decide)))
  · exact QueueReachable.offer a (QueueReachable.offer b (QueueReachable.init 4 (by decide)))

/-- Capacity-one witness: fill one slot with A, refuse B as backpressure, drain A, then observe
open empty. -/
theorem queue_capacity_one_witness :
    ∃ (a b : PayloadId) (qFull qDrained : QueueState),
      a ≠ b ∧
      QueueReachable qFull ∧ qFull.capacity = 1 ∧ qFull.items = [a] ∧
      (qFull.offer b).2 = .full ∧ (qFull.offer b).1.items = [a] ∧
      QueueReachable qDrained ∧ qDrained = (qFull.takeItem).state ∧
      (qFull.takeItem).item = some a ∧ (qFull.takeItem).outcome = .item ∧
      qDrained.items = [] ∧ qDrained.drainedItems = [a] ∧
      qDrained.closed = false ∧ (qDrained.takeItem).outcome = .empty := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let q0 := queueOfCapacity 1
  let qFull := (q0.offer a).1
  let qDrained := (qFull.takeItem).state
  have hrFull : QueueReachable qFull :=
    QueueReachable.offer a (QueueReachable.init 1 (by decide))
  have hrDrained : QueueReachable qDrained := QueueReachable.take hrFull
  refine ⟨a, b, qFull, qDrained, by decide, hrFull, by decide, by decide, by decide,
    by decide, hrDrained, rfl, by decide, by decide, by decide, by decide, by decide,
    by decide⟩

/-- Positive witness: fill a queue to capacity, refuse the overflow, drain it, and close it. -/
theorem queue_witness :
    ∃ q : QueueState,
      QueueReachable q ∧ q.length = 0 ∧ q.closed = true ∧ q.accepted = 4 ∧
        q.drained = 4 ∧ q.fullRefusals = 1 := by
  let p1 : PayloadId := PayloadId.mk 1
  let p2 : PayloadId := PayloadId.mk 2
  let p3 : PayloadId := PayloadId.mk 3
  let p4 : PayloadId := PayloadId.mk 4
  let p5 : PayloadId := PayloadId.mk 5
  let q0 := queueOfCapacity 4
  let q1 := (q0.offer p1).1
  let q2 := (q1.offer p2).1
  let q3 := (q2.offer p3).1
  let q4 := (q3.offer p4).1
  let q5 := (q4.offer p5).1
  let q6 := (q5.takeItem).state
  let q7 := (q6.takeItem).state
  let q8 := (q7.takeItem).state
  let q9 := (q8.takeItem).state
  let q10 := q9.close
  have h0 : QueueReachable q0 := QueueReachable.init 4 (by decide)
  have h1 : QueueReachable q1 := QueueReachable.offer p1 h0
  have h2 : QueueReachable q2 := QueueReachable.offer p2 h1
  have h3 : QueueReachable q3 := QueueReachable.offer p3 h2
  have h4 : QueueReachable q4 := QueueReachable.offer p4 h3
  have h5 : QueueReachable q5 := QueueReachable.offer p5 h4
  have h6 : QueueReachable q6 := QueueReachable.take h5
  have h7 : QueueReachable q7 := QueueReachable.take h6
  have h8 : QueueReachable q8 := QueueReachable.take h7
  have h9 : QueueReachable q9 := QueueReachable.take h8
  have h10 : QueueReachable q10 := QueueReachable.close h9
  refine ⟨q10, h10, by decide, by decide, by decide, by decide, by decide⟩

/-- Mutation swapping the order of two drained payloads: total lengths and counts are unchanged,
but FIFO history order is violated. -/
def QueueState.mutateDrainOrder (q : QueueState) : QueueState :=
  match q.drainedItems with
  | a :: b :: rest => { q with drainedItems := b :: a :: rest }
  | _ => q

/-- Mutation replacing the second drained payload with a duplicate of the first: total lengths
and counts are unchanged, but drained identity order is violated. -/
def QueueState.mutateDrainIdentity (q : QueueState) : QueueState :=
  match q.drainedItems with
  | a :: _ :: rest => { q with drainedItems := a :: a :: rest }
  | _ => q

private def queueDrainedAB : QueueState :=
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let q0 := queueOfCapacity 4
  let q1 := (q0.offer a).1
  let q2 := (q1.offer b).1
  let q3 := (q2.takeItem).state
  (q3.takeItem).state

private theorem queueDrainedAB_reachable : QueueReachable queueDrainedAB := by
  exact QueueReachable.take (QueueReachable.take (QueueReachable.offer (PayloadId.mk 2)
    (QueueReachable.offer (PayloadId.mk 1) (QueueReachable.init 4 (by decide)))))

private theorem queueDrainedAB_fields :
    queueDrainedAB.items = [] ∧
      queueDrainedAB.drainedItems = [PayloadId.mk 1, PayloadId.mk 2] ∧
      queueDrainedAB.offeredItems = [PayloadId.mk 1, PayloadId.mk 2] ∧
      queueDrainedAB.drained = 2 ∧ queueDrainedAB.accepted = 2 := by
  decide

/-- Order mutation preserving lengths and counts but violating FIFO identity history is rejected. -/
theorem queue_order_mutation_rejected_preserving_totals :
    ∃ q : QueueState,
      QueueReachable q ∧
      q.mutateDrainOrder.length = q.length ∧
      q.mutateDrainOrder.drained = q.drained ∧
      q.mutateDrainOrder.accepted = q.accepted ∧
      q.mutateDrainOrder.length + q.mutateDrainOrder.drained =
        q.mutateDrainOrder.accepted ∧
      ¬ QueueInv q.mutateDrainOrder := by
  refine ⟨queueDrainedAB, queueDrainedAB_reachable, by decide, by decide, by decide,
    by decide, ?_⟩
  intro h
  have hh := h.history_order
  have hf := queueDrainedAB_fields
  simp [QueueState.mutateDrainOrder, hf.1, hf.2.1, hf.2.2.1] at hh

/-- Identity mutation replacing drained B by a duplicate A preserves lengths and counts but is
rejected by the history-order detector. -/
theorem queue_identity_mutation_rejected_preserving_totals :
    ∃ q : QueueState,
      QueueReachable q ∧
      q.mutateDrainIdentity.length = q.length ∧
      q.mutateDrainIdentity.drained = q.drained ∧
      q.mutateDrainIdentity.accepted = q.accepted ∧
      q.mutateDrainIdentity.length + q.mutateDrainIdentity.drained =
        q.mutateDrainIdentity.accepted ∧
      ¬ QueueInv q.mutateDrainIdentity := by
  refine ⟨queueDrainedAB, queueDrainedAB_reachable, by decide, by decide, by decide,
    by decide, ?_⟩
  intro h
  have hh := h.history_order
  have hf := queueDrainedAB_fields
  simp [QueueState.mutateDrainIdentity, hf.1, hf.2.1, hf.2.2.1] at hh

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

/-- Net-count bound only: under the arithmetic hypothesis `released ≤ acquired`, a one-permit
semaphore's ledger bounds `outstanding` and available `permits`. This is not a mutual-exclusion
theorem: an unmatched release followed by two accepted acquires still leaves `outstanding = 1`
while two callers may both believe they hold the mutex. -/
theorem sem_net_count_bound {s : SemState}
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

/-- The old counterexample: an unmatched release then two successful acquires leaves
`outstanding = 1` and both callers believing they hold the mutex. -/
theorem sem_unmatched_release_two_acquires_witness :
    ∃ s : SemState,
      SemReachable s ∧ s.permits = 0 ∧ s.acquired = 2 ∧ s.released = 1 ∧
        s.outstanding = 1 ∧ s.blocked = 0 := by
  let s0 : SemState := SemState.initial 1
  let s1 : SemState := s0.release
  let s2 : SemState := (s1.acquire).1
  let s3 : SemState := (s2.acquire).1
  refine ⟨s3, ?_, by decide, by decide, by decide, by decide, by decide⟩
  exact SemReachable.acquire (SemReachable.acquire (SemReachable.release (SemReachable.init 1)))

/-- Identity of one acquisition right over a mutex. -/
structure AcquisitionId where
  val : Nat
deriving DecidableEq, Repr

/-- A held acquisition right: its identity and the actor that acquired it. -/
structure MutexRight where
  id : AcquisitionId
  actor : OwnerId
deriving DecidableEq, Repr

/-- Matched-acquisition / linear release-right mutex history. Acquiring issues a fresh right only
when no right is held; releasing requires the matching held right identity and actor, and an
unmatched release is refused rather than incrementing an available count. -/
structure MutexState where
  held : List MutexRight := []
  issued : List AcquisitionId := []
  released : List AcquisitionId := []
  blocked : Nat := 0
deriving DecidableEq, Repr

def mutexInitial : MutexState := {}

def MutexState.acquireRight (m : MutexState) (id : AcquisitionId) (actor : OwnerId) :
    MutexState × Bool :=
  if id ∈ m.issued then
    ({ m with blocked := m.blocked + 1 }, false)
  else if m.held.isEmpty then
    ({ m with held := [{ id := id, actor := actor }], issued := m.issued ++ [id] }, true)
  else
    ({ m with blocked := m.blocked + 1 }, false)

def MutexState.releaseRight (m : MutexState) (id : AcquisitionId) (actor : OwnerId) :
    MutexState × Bool :=
  match m.held with
  | [r] =>
      if r.id = id ∧ r.actor = actor then
        ({ m with held := [], released := m.released ++ [id] }, true)
      else (m, false)
  | _ => (m, false)

/-- Matched-history invariant: at most one held right, every held right was issued and not
released, and every released right was issued before release. -/
structure MutexInv (m : MutexState) : Prop where
  held_le_one : m.held.length ≤ 1
  held_issued : ∀ r ∈ m.held, r.id ∈ m.issued
  held_not_released : ∀ r ∈ m.held, r.id ∉ m.released
  released_issued : ∀ id ∈ m.released, id ∈ m.issued

theorem mutexInitial_inv : MutexInv mutexInitial := by
  refine ⟨by decide, ?_, ?_, ?_⟩
  · intro r hr; simp [mutexInitial] at hr
  · intro r hr; simp [mutexInitial] at hr
  · intro id hid; simp [mutexInitial] at hid

private theorem MutexInv.congr {m n : MutexState} (h : MutexInv m)
    (hh : n.held = m.held) (hi : n.issued = m.issued)
    (hr : n.released = m.released) : MutexInv n := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · rw [hh]; exact h.held_le_one
  · intro r hr'; rw [hh] at hr'; rw [hi]; exact h.held_issued r hr'
  · intro r hr' hnot; rw [hh] at hr'; rw [hr] at hnot
    exact h.held_not_released r hr' hnot
  · intro id hid'; rw [hr] at hid'; rw [hi]; exact h.released_issued id hid'

private theorem mutex_acquire_inv {m : MutexState} (h : MutexInv m)
    (id : AcquisitionId) (actor : OwnerId) :
    MutexInv (m.acquireRight id actor).1 := by
  unfold MutexState.acquireRight
  by_cases hused : id ∈ m.issued
  · simp only [hused, ite_true]
    exact MutexInv.congr h rfl rfl rfl
  · simp only [hused, ite_false]
    by_cases hempty : m.held.isEmpty = true
    · simp only [hempty, ite_true]
      refine ⟨?_, ?_, ?_, ?_⟩
      · simp
      · intro r hr
        simp only [List.mem_singleton] at hr
        rw [hr]
        simp
      · intro r hr hrel
        simp only [List.mem_singleton] at hr
        rw [hr] at hrel
        exact hused (h.released_issued id hrel)
      · intro id' hid'
        exact List.mem_append.mpr (Or.inl (h.released_issued id' hid'))
    · simp only [hempty, ite_false, Bool.false_eq_true]
      exact MutexInv.congr h rfl rfl rfl

private theorem mutex_release_inv {m : MutexState} (h : MutexInv m)
    (id : AcquisitionId) (actor : OwnerId) :
    MutexInv (m.releaseRight id actor).1 := by
  unfold MutexState.releaseRight
  cases hh : m.held with
  | nil =>
      simp [hh]
      exact MutexInv.congr h rfl rfl rfl
  | cons r rest =>
      cases rest with
      | cons r2 rest2 =>
          simp [hh]
          exact MutexInv.congr h rfl rfl rfl
      | nil =>
          simp only [hh]
          by_cases hmatch : r.id = id ∧ r.actor = actor
          · simp only [hmatch, and_self, ite_true]
            refine ⟨by simp, ?_, ?_, ?_⟩
            · intro r' hr'; simp at hr'
            · intro r' hr'; simp at hr'
            · intro id' hid'
              have hmem : id' ∈ m.released ∨ id' ∈ [id] := List.mem_append.mp hid'
              rcases hmem with hmem | hmem
              · exact h.released_issued id' hmem
              · have heq : id' = id := by simpa using hmem
                subst id'
                have hr : r ∈ m.held := by simp [hh]
                have hidIssued := h.held_issued r hr
                have hidEq : r.id = id := hmatch.1
                simpa [hidEq] using hidIssued
          · simp only [hmatch, ite_false]
            exact MutexInv.congr h rfl rfl rfl

inductive MutexReachable : MutexState → Prop where
  | init : MutexReachable mutexInitial
  | acquire {m : MutexState} (id : AcquisitionId) (actor : OwnerId) :
      MutexReachable m → MutexReachable (m.acquireRight id actor).1
  | release {m : MutexState} (id : AcquisitionId) (actor : OwnerId) :
      MutexReachable m → MutexReachable (m.releaseRight id actor).1

theorem mutex_reachable_inv {m : MutexState} (h : MutexReachable m) : MutexInv m := by
  induction h with
  | init => exact mutexInitial_inv
  | acquire id actor _ ih => exact mutex_acquire_inv ih id actor
  | release id actor _ ih => exact mutex_release_inv ih id actor

/-- Real mutual exclusion under matched acquisition rights and linear release rights: a reachable
matched-history state has at most one held acquisition right. -/
theorem mutex_at_most_one_holder {m : MutexState} (h : MutexReachable m) :
    m.held.length ≤ 1 := (mutex_reachable_inv h).held_le_one

/-- Stronger exclusion form: any two held rights in a reachable matched state are the same
acquired right. -/
theorem mutex_exclusion {m : MutexState} (h : MutexReachable m) {r1 r2 : MutexRight}
    (h1 : r1 ∈ m.held) (h2 : r2 ∈ m.held) : r1 = r2 := by
  have hlen := mutex_at_most_one_holder h
  cases hh : m.held with
  | nil => simp [hh] at h1
  | cons x xs =>
      cases xs with
      | nil =>
          simp [hh] at h1 h2
          simp [h1, h2]
      | cons y ys =>
          rw [hh] at hlen
          simp at hlen

/-- Release requires a matching held acquisition right with the same identity and actor. -/
theorem mutex_release_requires_matching_right {m m' : MutexState} {id : AcquisitionId}
    {actor : OwnerId} {ok : Bool}
    (hstep : m.releaseRight id actor = (m', ok)) (okTrue : ok = true) :
    ∃ r ∈ m.held, r.id = id ∧ r.actor = actor := by
  cases hh : m.held with
  | nil =>
      unfold MutexState.releaseRight at hstep
      have hok : ok = false := by
        have hsnd := congrArg Prod.snd hstep
        simp [hh] at hsnd
        exact hsnd
      rw [okTrue] at hok
      cases hok
  | cons r rest =>
      cases rest with
      | cons r2 rest2 =>
          unfold MutexState.releaseRight at hstep
          have hok : ok = false := by
            have hsnd := congrArg Prod.snd hstep
            simp [hh] at hsnd
            exact hsnd
          rw [okTrue] at hok
          cases hok
      | nil =>
          unfold MutexState.releaseRight at hstep
          by_cases hmatch : r.id = id ∧ r.actor = actor
          · refine ⟨r, by simp [hh], hmatch⟩
          · have hok : ok = false := by
              have hsnd := congrArg Prod.snd hstep
              simp [hh, hmatch] at hsnd
              exact hsnd
            rw [okTrue] at hok
            cases hok

/-- Positive matched witness: acquire one right, hold it uniquely, then release the same right. -/
theorem mutex_matched_witness :
    ∃ (r : MutexRight) (m1 m2 : MutexState),
      MutexReachable m1 ∧ MutexReachable m2 ∧
      mutexInitial.acquireRight r.id r.actor = (m1, true) ∧
      m1.held = [r] ∧ m1.held.length = 1 ∧
      m1.releaseRight r.id r.actor = (m2, true) ∧
      m2.held = [] ∧ m2.released = [r.id] := by
  let r : MutexRight := { id := AcquisitionId.mk 1, actor := OwnerId.mk 7 }
  let m1 := (mutexInitial.acquireRight r.id r.actor).1
  let m2 := (m1.releaseRight r.id r.actor).1
  have hr1 : MutexReachable m1 := MutexReachable.acquire r.id r.actor MutexReachable.init
  have hr2 : MutexReachable m2 := MutexReachable.release r.id r.actor hr1
  refine ⟨r, m1, m2, hr1, hr2, ?_, ?_, ?_, ?_, ?_, ?_⟩
  all_goals decide

/-- Unmatched release is refused under matched rights and leaves the state unchanged. -/
theorem mutex_unmatched_release_refused_witness :
    ∃ (r : MutexRight) (m' : MutexState),
      MutexReachable mutexInitial ∧
      mutexInitial.releaseRight r.id r.actor = (m', false) ∧ m' = mutexInitial := by
  refine ⟨{ id := AcquisitionId.mk 1, actor := OwnerId.mk 7 }, mutexInitial,
    MutexReachable.init, ?_, rfl⟩
  decide

/-- A second acquire while a right is held is refused and keeps the held right. -/
theorem mutex_second_acquire_refused_witness :
    ∃ (r1 r2 : MutexRight) (m1 m2 : MutexState),
      r1 ≠ r2 ∧
      MutexReachable m1 ∧
      m1 = (mutexInitial.acquireRight r1.id r1.actor).1 ∧
      m1.held = [r1] ∧
      m1.acquireRight r2.id r2.actor = (m2, false) ∧
      m2.held = [r1] ∧ m2.blocked = 1 := by
  let r1 : MutexRight := { id := AcquisitionId.mk 1, actor := OwnerId.mk 7 }
  let r2 : MutexRight := { id := AcquisitionId.mk 2, actor := OwnerId.mk 9 }
  let m1 := (mutexInitial.acquireRight r1.id r1.actor).1
  let m2 := (m1.acquireRight r2.id r2.actor).1
  have hr1 : MutexReachable m1 := MutexReachable.acquire r1.id r1.actor MutexReachable.init
  refine ⟨r1, r2, m1, m2, by decide, hr1, rfl, by decide, by decide, by decide, by decide⟩

/-- Breaking control state: two held rights violate the matched-history invariant. -/
def badMutexTwoHeld : MutexState :=
  { held :=
      [{ id := AcquisitionId.mk 1, actor := OwnerId.mk 7 },
       { id := AcquisitionId.mk 2, actor := OwnerId.mk 9 }] }

theorem badMutexTwoHeld_breaks_invariant : ¬ MutexInv badMutexTwoHeld := by
  intro h
  have hlen := h.held_le_one
  simp [badMutexTwoHeld] at hlen

/-- The old unmatched-release-then-two-acquires history has two accepted acquisitions while the
matched-history model has no state with two held rights, refuses an unmatched release, and rejects
the two-held state by its invariant. -/
theorem mutex_old_counterexample_not_matched_holding :
    (∃ s : SemState, SemReachable s ∧ s.permits = 0 ∧ s.acquired = 2 ∧
        s.released = 1 ∧ s.outstanding = 1 ∧ s.blocked = 0) ∧
      (¬ ∃ m : MutexState, MutexReachable m ∧ m.held.length = 2) ∧
      (∃ m : MutexState, MutexReachable m ∧
        ∃ r : MutexRight, m.releaseRight r.id r.actor = (m, false)) ∧
      ¬ MutexInv badMutexTwoHeld := by
  refine ⟨sem_unmatched_release_two_acquires_witness, ?_, ?_, badMutexTwoHeld_breaks_invariant⟩
  · rintro ⟨m, hm, hlen⟩
    have := mutex_at_most_one_holder hm
    omega
  · refine ⟨mutexInitial, MutexReachable.init,
      { id := AcquisitionId.mk 1, actor := OwnerId.mk 7 }, ?_⟩
    decide

/-! ## Close, drain, backpressure, refusal and result vocabulary -/

/-- A close-capable mailbox lifecycle: close refuses new offers, accepted items drain while
closing, and settlement moves to the terminal closed phase only when the buffer is empty. -/
structure MailboxState where
  phase : ClosePhase := .open
  buffered : Nat := 0
  accepted : Nat := 0
  delivered : Nat := 0
  closedRefusals : Nat := 0
  settled : Nat := 0
  /-- Once close has been entered, the mailbox can never return to `open`. -/
  closedOnce : Bool := false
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

/-- Internal take classification of a closing mailbox: `mailboxInitial.close.take` and a take
after draining the last buffered item before explicit settlement observe `.empty`; this is an
intentional internal pending-settlement observation. The public mapping below reports `.closed`
for an empty take on a non-open primitive, matching the public closed-admission vocabulary. -/
def MailboxState.publicTakeOutcome (m : MailboxState) (o : TakeOutcome) : TakeOutcome :=
  match o with
  | .item => .item
  | .empty => if m.phase = .open then .empty else .closed
  | .closed => .closed

def MailboxState.takePublic (m : MailboxState) : MailboxState × TakeOutcome :=
  let r := m.take
  (r.1, m.publicTakeOutcome r.2)

/-- Close: open -> closing, setting the no-reopen marker; idempotent from closing or closed and
preserves buffered items. Repeated close does nothing. -/
def MailboxState.close (m : MailboxState) : MailboxState :=
  if m.phase = .open then { m with phase := .closing, closedOnce := true } else m

/-- Settle: open is `notSealed`; closing with an empty buffer becomes terminal `closed` and
increments `settled`; closing with buffered items maps to `blocked` and stays `closing`; closed is
already settled. Settlement, not another close, moves closing to closed; repeated close does
nothing. -/
def MailboxState.settle (m : MailboxState) : MailboxState × DrainResult :=
  if m.phase = .open then (m, .notSealed)
  else if m.phase = .closing then
    if m.buffered = 0 then
      ({ m with phase := .closed, settled := m.settled + 1, closedOnce := true }, .settled)
    else (m, .blocked)
  else (m, .settled)

/-- The mailbox transition edges: every offer, take, close and settle operation is one edge. -/
inductive MailboxOp where
  | offer
  | take
  | close
  | settle
deriving DecidableEq, Repr

inductive MailboxStep : MailboxOp → MailboxState → MailboxState → Prop where
  | offer (m : MailboxState) : MailboxStep .offer m (m.offer).1
  | take (m : MailboxState) : MailboxStep .take m (m.take).1
  | close (m : MailboxState) : MailboxStep .close m m.close
  | settle (m : MailboxState) : MailboxStep .settle m (m.settle).1

/-- Traces of mailbox edges, appending one edge at a time. -/
inductive MailboxTrace : MailboxState → List MailboxOp → MailboxState → Prop where
  | nil (m : MailboxState) : MailboxTrace m [] m
  | step {m m' m'' : MailboxState} {op : MailboxOp} {ops : List MailboxOp} :
      MailboxTrace m ops m' → MailboxStep op m' m'' → MailboxTrace m (ops ++ [op]) m''

/-- The close-phase rank is nondecreasing on every offer/take/close/settle edge. -/
theorem close_phase_monotone {op : MailboxOp} {m m' : MailboxState}
    (step : MailboxStep op m m') :
    ClosePhase.rank m.phase ≤ ClosePhase.rank m'.phase := by
  cases step with
  | offer m =>
      unfold MailboxState.offer
      by_cases ho : m.phase = .open <;> simp [ho]
  | take m =>
      unfold MailboxState.take
      by_cases hb : 0 < m.buffered
      · simp [hb]
      · by_cases hc : m.phase = .closed <;> simp [hb, hc]
  | close m =>
      cases hp : m.phase <;> simp [MailboxState.close, hp, ClosePhase.rank]
  | settle m =>
      cases hp : m.phase <;>
        by_cases hz : m.buffered = 0 <;>
          simp [MailboxState.settle, hp, hz, ClosePhase.rank]

/-- Close-phase rank is nondecreasing along every mailbox trace. -/
theorem mailbox_trace_phase_monotone {m m' : MailboxState} {ops : List MailboxOp}
    (tr : MailboxTrace m ops m') :
    ClosePhase.rank m.phase ≤ ClosePhase.rank m'.phase := by
  induction tr with
  | nil => exact Nat.le_refl _
  | step tr' step ih => exact Nat.le_trans ih (close_phase_monotone step)

/-- A closed mailbox never reopens on any mailbox edge. -/
theorem mailbox_never_reopens_closed_step {op : MailboxOp} {m m' : MailboxState}
    (step : MailboxStep op m m') (closed : m.phase = .closed) :
    m'.phase = .closed := by
  have h := close_phase_monotone step
  rw [closed, ClosePhase.rank] at h
  cases hp : m'.phase <;> simp [hp, ClosePhase.rank] at h ⊢

/-- A closed mailbox never reopens along any trace. -/
theorem mailbox_never_reopens_closed_trace {m m' : MailboxState} {ops : List MailboxOp}
    (tr : MailboxTrace m ops m') (closed : m.phase = .closed) :
    m'.phase = .closed := by
  induction tr with
  | nil => exact closed
  | step tr' step ih => exact mailbox_never_reopens_closed_step step ih

/-- Strong mailbox invariant: settlement semantics (`closed` iff settled once), no buffer in
`closed`, and the no-reopen marker forbids returning to `open` after close or settlement. -/
structure MailboxInv (m : MailboxState) : Prop where
  conservation : m.buffered + m.delivered = m.accepted
  closed_empty : m.phase = .closed → m.buffered = 0
  settled_le_one : m.settled ≤ 1
  closed_iff_settled : m.phase = .closed ↔ m.settled = 1
  never_reopens : m.closedOnce = true ↔ m.phase ≠ .open

theorem mailboxInitial_inv : MailboxInv mailboxInitial := by
  refine ⟨by decide, ?_, by decide, by decide, by decide⟩
  intro h; simp [mailboxInitial] at h

private theorem mailbox_offer_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv (m.offer).1 := by
  unfold MailboxState.offer
  by_cases ho : m.phase = .open
  · simp only [ho, ite_true]
    have hcons := h.conservation
    refine ⟨?_, ?_, h.settled_le_one, ?_, ?_⟩
    · dsimp only; omega
    · intro hc
      exact absurd (show m.phase = .closed by simpa using hc) (by simp [ho])
    · have hcis := h.closed_iff_settled
      simpa [ho] using hcis
    · have hnr := h.never_reopens
      rw [ho] at hnr
      simpa [ho] using hnr
  · simp only [ho, ite_false]
    refine ⟨h.conservation, h.closed_empty, h.settled_le_one, h.closed_iff_settled,
      h.never_reopens⟩

private theorem mailbox_take_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv (m.take).1 := by
  unfold MailboxState.take
  by_cases hpos : 0 < m.buffered
  · simp only [hpos, ite_true]
    have hcons := h.conservation
    refine ⟨?_, ?_, h.settled_le_one, h.closed_iff_settled, h.never_reopens⟩
    · dsimp only; omega
    · intro hc
      have hcOld : m.phase = .closed := by simpa using hc
      have hzero := h.closed_empty hcOld
      have : m.buffered - 1 = 0 := by omega
      simpa using this
  · simp only [hpos, ite_false]
    by_cases hc : m.phase = .closed
    · simp only [hc, ite_true]
      refine ⟨h.conservation, h.closed_empty, h.settled_le_one, h.closed_iff_settled,
        h.never_reopens⟩
    · simp only [hc, ite_false]
      refine ⟨h.conservation, h.closed_empty, h.settled_le_one, h.closed_iff_settled,
        h.never_reopens⟩

private theorem mailbox_close_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv m.close := by
  unfold MailboxState.close
  by_cases ho : m.phase = .open
  · simp only [ho, ite_true]
    have hsettled : m.settled = 0 := by
      by_cases hz : m.settled = 0
      · exact hz
      · exfalso
        have hle := h.settled_le_one
        have hpos : 0 < m.settled := Nat.pos_of_ne_zero hz
        have hone : m.settled = 1 := by omega
        have hc := h.closed_iff_settled.mpr hone
        rw [ho] at hc
        cases hc
    refine ⟨h.conservation, ?_, ?_, ?_, ?_⟩
    · intro hc; exact absurd hc (by simp [ho])
    · simp [hsettled]
    · simp [ho, hsettled]
    · simp [ho]
  · simp only [ho, ite_false]
    refine ⟨h.conservation, h.closed_empty, h.settled_le_one, h.closed_iff_settled,
      h.never_reopens⟩

private theorem mailbox_settle_inv (m : MailboxState) (h : MailboxInv m) :
    MailboxInv (m.settle).1 := by
  unfold MailboxState.settle
  by_cases ho : m.phase = .open
  · simp only [ho, ite_true]
    refine ⟨h.conservation, h.closed_empty, h.settled_le_one, h.closed_iff_settled,
      h.never_reopens⟩
  · simp only [ho, ite_false]
    by_cases hcl : m.phase = .closing
    · simp only [hcl, ite_true]
      by_cases hz : m.buffered = 0
      · simp only [hz, ite_true]
        have hsettled : m.settled = 0 := by
          by_cases hz0 : m.settled = 0
          · exact hz0
          · exfalso
            have hle := h.settled_le_one
            have hpos : 0 < m.settled := Nat.pos_of_ne_zero hz0
            have hone : m.settled = 1 := by omega
            have hc := h.closed_iff_settled.mpr hone
            rw [hcl] at hc
            cases hc
        refine ⟨?_, ?_, ?_, ?_, ?_⟩
        · have hcons := h.conservation
          dsimp only
          omega
        · intro _; simp [hz]
        · simp [hsettled]
        · simp [hsettled]
        · simp [hcl]
      · simp only [hz, ite_false]
        refine ⟨h.conservation, h.closed_empty, h.settled_le_one, h.closed_iff_settled,
          h.never_reopens⟩
    · simp only [hcl, ite_false]
      refine ⟨h.conservation, h.closed_empty, h.settled_le_one, h.closed_iff_settled,
        h.never_reopens⟩

/-- Public take mapping: `.item` and `.closed` are unchanged; an internal `.empty` take maps to
`.closed` unless the mailbox is open. -/
theorem mailbox_public_take_mapping (m : MailboxState) :
    m.publicTakeOutcome .item = .item ∧
      m.publicTakeOutcome .closed = .closed ∧
      (m.phase = .open → m.publicTakeOutcome .empty = .empty) ∧
      (m.phase ≠ .open → m.publicTakeOutcome .empty = .closed) := by
  refine ⟨rfl, rfl, ?_, ?_⟩
  · intro ho; simp [MailboxState.publicTakeOutcome, ho]
  · intro hne; simp [MailboxState.publicTakeOutcome, hne]

/-- Pinned observation: close on an empty mailbox then take observes internal `.empty` while the
public mapping reports `.closed`. -/
theorem mailbox_close_empty_take_observation :
    mailboxInitial.close.phase = .closing ∧
      (mailboxInitial.close.take).2 = .empty ∧
      (mailboxInitial.close.takePublic).2 = .closed := by
  decide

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

/-- Pinned observation: taking the last buffered item under `closing` then taking again before
explicit settlement observes internal `.empty` and maps publicly to `.closed`. -/
theorem mailbox_drain_before_settle_observation :
    ∃ m : MailboxState,
      MailboxReachable m ∧ m.phase = .closing ∧ m.buffered = 0 ∧
        m.settled = 0 ∧ (m.take).2 = .empty ∧ (m.takePublic).2 = .closed := by
  let m0 := mailboxInitial
  let m1 := m0.offer.1
  let m2 := m1.close
  let m3 := (m2.take).1
  have hr : MailboxReachable m3 :=
    MailboxReachable.take (MailboxReachable.close (MailboxReachable.offer MailboxReachable.init))
  refine ⟨m3, hr, by decide, by decide, by decide, by decide, by decide⟩

/-- Every reachable mailbox arises from a mailbox trace. -/
theorem mailbox_reachable_trace {m : MailboxState} (h : MailboxReachable m) :
    ∃ ops : List MailboxOp, MailboxTrace mailboxInitial ops m := by
  induction h with
  | init => exact ⟨[], MailboxTrace.nil _⟩
  | offer _ ih =>
      rcases ih with ⟨ops, tr⟩
      exact ⟨ops ++ [MailboxOp.offer], MailboxTrace.step tr (MailboxStep.offer _)⟩
  | take _ ih =>
      rcases ih with ⟨ops, tr⟩
      exact ⟨ops ++ [MailboxOp.take], MailboxTrace.step tr (MailboxStep.take _)⟩
  | close _ ih =>
      rcases ih with ⟨ops, tr⟩
      exact ⟨ops ++ [MailboxOp.close], MailboxTrace.step tr (MailboxStep.close _)⟩
  | settle _ ih =>
      rcases ih with ⟨ops, tr⟩
      exact ⟨ops ++ [MailboxOp.settle], MailboxTrace.step tr (MailboxStep.settle _)⟩

/-- Lift of monotonicity to reachable histories: the rank from the initial mailbox never
decreases. -/
theorem mailbox_reachable_phase_monotone {m : MailboxState} (h : MailboxReachable m) :
    ClosePhase.rank mailboxInitial.phase ≤ ClosePhase.rank m.phase := by
  rcases mailbox_reachable_trace h with ⟨ops, tr⟩
  exact mailbox_trace_phase_monotone tr

/-- A reopen mutant returning a closing pre-settlement mailbox to `open`. -/
def MailboxState.reopenMutant (m : MailboxState) : MailboxState :=
  if m.phase = .closing ∧ m.settled = 0 then { m with phase := .open } else m

/-- The reopen mutant breaks monotonicity on a reachable closing mailbox before first settlement. -/
theorem mailbox_reopen_mutant_breaks_monotonicity :
    ∃ m : MailboxState,
      MailboxReachable m ∧ m.phase = .closing ∧ m.settled = 0 ∧
        ¬ ClosePhase.rank m.phase ≤ ClosePhase.rank m.reopenMutant.phase := by
  let m2 := (mailboxInitial.offer.1).close
  have hr : MailboxReachable m2 :=
    MailboxReachable.close (MailboxReachable.offer MailboxReachable.init)
  refine ⟨m2, hr, by decide, by decide, by decide⟩

/-- The reopen mutant also violates the no-reopen invariant. -/
theorem mailbox_reopen_mutant_breaks_invariant :
    ∃ m : MailboxState, MailboxReachable m ∧ ¬ MailboxInv m.reopenMutant := by
  let m2 := (mailboxInitial.offer.1).close
  have hr : MailboxReachable m2 :=
    MailboxReachable.close (MailboxReachable.offer MailboxReachable.init)
  refine ⟨m2, hr, ?_⟩
  intro hinv
  have hnr := hinv.never_reopens
  have hco : m2.reopenMutant.closedOnce = true := by decide
  have hph : m2.reopenMutant.phase = .open := by decide
  rw [hco, hph] at hnr
  simp at hnr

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
  let m1 := (mailboxInitial.offer).1
  let m2 := m1.close
  let m3 := (m2.take).1
  let m4 := (m3.settle).1
  have hr : MailboxReachable m4 :=
    MailboxReachable.settle (MailboxReachable.take (MailboxReachable.close
      (MailboxReachable.offer MailboxReachable.init)))
  refine ⟨m4, hr, by decide, by decide, by decide, by decide, by decide⟩

/-- Refusal classification facts: `closed` and `unrecoverable` are sticky; backpressure,
would-block, busy, invalid and per-attempt terminal failure are recoverable. -/
theorem closed_sticky : RefusalClass.closed.isSticky = true := rfl
theorem unrecoverable_sticky : RefusalClass.unrecoverable.isSticky = true := rfl
theorem backpressure_recoverable : RefusalClass.backpressure.isRecoverable = true := rfl
theorem wouldBlock_recoverable : RefusalClass.wouldBlock.isRecoverable = true := rfl
theorem busy_recoverable : RefusalClass.busy.isRecoverable = true := rfl
theorem invalid_recoverable : RefusalClass.invalid.isRecoverable = true := rfl
theorem attemptFailed_recoverable : RefusalClass.attemptFailed.isRecoverable = true := rfl

/-- Refusal taxonomy: invalid needs corrected input, pressure needs a state change, a terminal
attempt failure needs a new attempt, and closed/unrecoverable stick to the same generation. -/
theorem refusal_disposition_taxonomy :
    RefusalClass.invalid.disposition = .correctedRequest ∧
      RefusalClass.backpressure.disposition = .stateChange ∧
      RefusalClass.wouldBlock.disposition = .stateChange ∧
      RefusalClass.busy.disposition = .stateChange ∧
      RefusalClass.attemptFailed.disposition = .newAttempt ∧
      RefusalClass.closed.disposition = .sameGenerationSticky ∧
      RefusalClass.unrecoverable.disposition = .sameGenerationSticky := by
  decide

/-- Joint offer outcome classification: a full offer is recoverable backpressure and a closed
offer is sticky closed. -/
def OfferOutcome.refusal? : OfferOutcome → Option RefusalClass
  | .accepted => none
  | .full => some .backpressure
  | .closed => some .closed

theorem offer_refusal_classification :
    OfferOutcome.full.refusal? = some .backpressure ∧
      OfferOutcome.closed.refusal? = some .closed ∧
      OfferOutcome.accepted.refusal? = none := by
  decide

/-- Joint take outcome classification: an item is success, an empty open take is would-block and
a closed drained take is sticky closed. -/
def TakeOutcome.refusal? : TakeOutcome → Option RefusalClass
  | .item => none
  | .empty => some .wouldBlock
  | .closed => some .closed

theorem take_refusal_classification :
    TakeOutcome.item.refusal? = none ∧
      TakeOutcome.empty.refusal? = some .wouldBlock ∧
      TakeOutcome.closed.refusal? = some .closed := by
  decide

/-- Abstract resource-generation state for sticky refusal behavior. -/
structure ResourceState where
  generation : Generation := Generation.mk 0
  closed : Bool := false
  failed : Bool := false
  pressure : Bool := false
  attemptFailed : Bool := false
deriving DecidableEq, Repr

def resourceInitial : ResourceState := {}

/-- Offer over a resource generation: closure and permanent failure stick for that generation,
invalid input is recoverable with corrected input, pressure recovers after a state change, and a
terminal attempt failure recovers with a new attempt. -/
def ResourceState.offer (s : ResourceState) (validInput : Bool) : ResourceState × Outcome Unit :=
  if s.closed then (s, .refused .closed)
  else if s.failed then (s, .refused .unrecoverable)
  else if !validInput then (s, .refused .invalid)
  else if s.pressure then (s, .refused .backpressure)
  else if s.attemptFailed then (s, .refused .attemptFailed)
  else (s, .ok ())

/-- Take over a resource generation with the same sticky closure and recovery taxonomy. -/
def ResourceState.take (s : ResourceState) : ResourceState × Outcome Unit :=
  if s.closed then (s, .refused .closed)
  else if s.failed then (s, .refused .unrecoverable)
  else if s.pressure then (s, .refused .wouldBlock)
  else if s.attemptFailed then (s, .refused .attemptFailed)
  else (s, .ok ())

def ResourceState.withPressure (s : ResourceState) : ResourceState :=
  { s with pressure := true }

def ResourceState.relievePressure (s : ResourceState) : ResourceState :=
  { s with pressure := false }

def ResourceState.withAttemptFailed (s : ResourceState) : ResourceState :=
  { s with attemptFailed := true }

def ResourceState.newAttempt (s : ResourceState) : ResourceState :=
  { s with attemptFailed := false }

def ResourceState.closeResource (s : ResourceState) : ResourceState :=
  { s with closed := true }

def ResourceState.permanentFail (s : ResourceState) : ResourceState :=
  { s with failed := true }

def ResourceState.newGeneration (s : ResourceState) : ResourceState :=
  { s with
      generation := Generation.mk (s.generation.val + 1)
      closed := false
      failed := false
      pressure := false
      attemptFailed := false }

inductive ResourceReachable : ResourceState → Prop where
  | init : ResourceReachable resourceInitial
  | offer {s : ResourceState} (validInput : Bool) :
      ResourceReachable s → ResourceReachable (s.offer validInput).1
  | take {s : ResourceState} : ResourceReachable s → ResourceReachable s.take.1
  | pressure {s : ResourceState} : ResourceReachable s → ResourceReachable s.withPressure
  | relievePressure {s : ResourceState} : ResourceReachable s → ResourceReachable s.relievePressure
  | failAttempt {s : ResourceState} : ResourceReachable s → ResourceReachable s.withAttemptFailed
  | newAttempt {s : ResourceState} : ResourceReachable s → ResourceReachable s.newAttempt
  | closeResource {s : ResourceState} : ResourceReachable s → ResourceReachable s.closeResource
  | permanentFail {s : ResourceState} : ResourceReachable s → ResourceReachable s.permanentFail
  | newGeneration {s : ResourceState} : ResourceReachable s → ResourceReachable s.newGeneration

/-- Closed refusal stays refused with `.closed` for offers and takes, and leaves the resource
generation unchanged. -/
theorem resource_closed_offer_take_sticky (s : ResourceState) (hclosed : s.closed = true)
    (validInput : Bool) :
    (s.offer validInput).1 = s ∧ (s.offer validInput).2 = .refused .closed ∧
      s.take.1 = s ∧ s.take.2 = .refused .closed := by
  unfold ResourceState.offer ResourceState.take
  simp [hclosed]

private theorem resource_offer_closed_unchanged {s : ResourceState} (hclosed : s.closed = true)
    (validInput : Bool) : (s.offer validInput).1 = s := by
  unfold ResourceState.offer
  simp [hclosed]

private theorem resource_take_closed_unchanged {s : ResourceState} (hclosed : s.closed = true) :
    s.take.1 = s := by
  unfold ResourceState.take
  simp [hclosed]

def ResourceState.repeatOffers (s : ResourceState) (validInput : Bool) : Nat → ResourceState
  | 0 => s
  | n + 1 => ((ResourceState.repeatOffers s validInput n).offer validInput).1

def ResourceState.repeatTakes (s : ResourceState) : Nat → ResourceState
  | 0 => s
  | n + 1 => (ResourceState.repeatTakes s n).take.1

/-- Closure sticks for the same resource generation across repeated offer and take retries. -/
theorem resource_closed_sticky_across_retries (s : ResourceState) (hclosed : s.closed = true)
    (validInput : Bool) (n : Nat) :
    (s.repeatOffers validInput n).closed = true ∧
      (s.repeatOffers validInput n).generation = s.generation ∧
      (s.repeatTakes n).closed = true ∧
      (s.repeatTakes n).generation = s.generation ∧
      ((s.repeatOffers validInput n).offer validInput).2 = .refused .closed ∧
      (s.repeatOffers validInput n).take.2 = .refused .closed ∧
      (s.repeatTakes n).take.2 = .refused .closed := by
  induction n with
  | zero =>
      refine ⟨hclosed, rfl, hclosed, rfl, ?_, ?_, ?_⟩
      · exact (resource_closed_offer_take_sticky s hclosed validInput).2.1
      · exact (resource_closed_offer_take_sticky s hclosed validInput).2.2.2
      · exact (resource_closed_offer_take_sticky s hclosed validInput).2.2.2
  | succ n ih =>
      have ho : ResourceState.repeatOffers s validInput (n + 1) =
          ResourceState.repeatOffers s validInput n := by
        simp [ResourceState.repeatOffers, resource_offer_closed_unchanged ih.1 validInput]
      have ht : ResourceState.repeatTakes s (n + 1) = ResourceState.repeatTakes s n := by
        simp [ResourceState.repeatTakes, resource_take_closed_unchanged ih.2.2.1]
      rw [ho, ht]
      exact ⟨ih.1, ih.2.1, ih.2.2.1, ih.2.2.2.1, ih.2.2.2.2.1, ih.2.2.2.2.2.1,
        ih.2.2.2.2.2.2⟩

/-- Corrected invalid input recovers on the same generation. -/
theorem resource_invalid_corrected_request_witness :
    ∃ s : ResourceState,
      ResourceReachable s ∧
        (s.offer false).2 = .refused .invalid ∧
        (s.offer true).2 = .ok () ∧
        (s.offer true).1.generation = s.generation := by
  refine ⟨resourceInitial, ResourceReachable.init, by decide, by decide, by decide⟩

/-- Retryable pressure recovers after a state change (relieving pressure) on the same generation. -/
theorem resource_pressure_state_change_witness :
    ∃ s : ResourceState,
      ResourceReachable s ∧ s.pressure = true ∧
        (s.offer true).2 = .refused .backpressure ∧
        s.take.2 = .refused .wouldBlock ∧
        (s.relievePressure.take).2 = .ok () ∧
        s.relievePressure.generation = s.generation := by
  let sp := resourceInitial.withPressure
  have hr : ResourceReachable sp := ResourceReachable.pressure ResourceReachable.init
  refine ⟨sp, hr, by decide, by decide, by decide, by decide, by decide⟩

/-- A terminal failure of one attempt recovers by starting a new attempt on the same generation. -/
theorem resource_attempt_failure_new_attempt_witness :
    ∃ s : ResourceState,
      ResourceReachable s ∧ s.attemptFailed = true ∧
        (s.offer true).2 = .refused .attemptFailed ∧
        (s.newAttempt.offer true).2 = .ok () ∧
        s.newAttempt.generation = s.generation := by
  let sf := resourceInitial.withAttemptFailed
  have hr : ResourceReachable sf := ResourceReachable.failAttempt ResourceReachable.init
  refine ⟨sf, hr, by decide, by decide, by decide, by decide⟩

/-- Permanent resource failure sticks for that generation on offers and takes; a fresh generation
is open and can succeed. -/
theorem resource_permanent_failure_sticky_same_generation :
    ∃ s : ResourceState,
      ResourceReachable s ∧ s.failed = true ∧ s.closed = false ∧
        (s.offer true).2 = .refused .unrecoverable ∧
        s.take.2 = .refused .unrecoverable ∧
        (s.newGeneration.offer true).2 = .ok () ∧
        s.newGeneration.generation = Generation.mk (s.generation.val + 1) := by
  let sf := resourceInitial.permanentFail
  have hr : ResourceReachable sf := ResourceReachable.permanentFail ResourceReachable.init
  refine ⟨sf, hr, by decide, by decide, by decide, by decide, by decide, by decide⟩

/-- Closure sticks for offers and takes, while a fresh resource generation is open and can
succeed. -/
theorem resource_closed_sticky_with_new_generation_witness :
    ∃ s : ResourceState,
      ResourceReachable s ∧ s.closed = true ∧
        (s.offer true).2 = .refused .closed ∧
        s.take.2 = .refused .closed ∧
        (s.newGeneration.offer true).2 = .ok () ∧
        s.newGeneration.closed = false ∧
        s.newGeneration.generation = Generation.mk (s.generation.val + 1) := by
  let sc := resourceInitial.closeResource
  have hr : ResourceReachable sc := ResourceReachable.closeResource ResourceReachable.init
  refine ⟨sc, hr, by decide, by decide, by decide, by decide, by decide, by decide⟩

/-! ## Commitment vs notification, payload identity and the SPSC ring offer model -/

/-- Why a ring offer was refused before publication. None of these reasons retains or publishes a
payload. -/
inductive CommitRefusal where
  /-- Bounded capacity is already occupied. -/
  | full
  /-- The ring/table admission is closing or closed. -/
  | closed
  /-- A prior post-commit notification failure faulted the ring. -/
  | faulted
  /-- The recorded owner route does not match the offer. -/
  | wrongOwner
deriving DecidableEq, Repr

/-- Commitment outcome, separated from notification outcome. A refusal here means the payload
never entered the ring and nothing was retained or published. -/
inductive CommitOutcome where
  | committed (payload : PayloadId)
  | refusedBeforeCommit (reason : CommitRefusal)
deriving DecidableEq, Repr

/-- Notification outcome for a commit or close/wake batch. A notification failure is reported
after commitment; it never rolls back or drops the committed payload. -/
inductive NotifyOutcome where
  | delivered
  | armed
  | refusedOwner (owner : OwnerId)
  | refusalRecorded
  | noWaiter
  | kickFailed
  | batchFailed
  | closeBatchFailed
deriving DecidableEq, Repr

/-- Transport/batch notification failures that leave a committed payload retained and fault the
ring. Owner-route refusal is a recorded route outcome, not a transport fault. -/
def NotifyOutcome.isFailure : NotifyOutcome → Bool
  | .kickFailed => true
  | .batchFailed => true
  | .closeBatchFailed => true
  | _ => false

/-- Legacy ABI observation tag. A single `wakeFailed` tag collapses the two distinct histories;
callers may only take the conservative inference below. -/
inductive LegacyOfferTag where
  | accepted
  | full
  | closed
  | wakeFailed
deriving DecidableEq, Repr

/-- Conservative caller inference for a legacy observation tag. `wakeFailed` may mean the enqueue
already committed and the payload may be retained; it never licenses rollback or assuming that
nothing was retained. -/
structure LegacyInference where
  commitMayHaveOccurred : Bool
  payloadMayBeRetained : Bool
  rollbackAllowed : Bool
deriving DecidableEq, Repr

def LegacyOfferTag.inference : LegacyOfferTag → LegacyInference
  | .accepted =>
      { commitMayHaveOccurred := true, payloadMayBeRetained := true, rollbackAllowed := false }
  | .full =>
      { commitMayHaveOccurred := false, payloadMayBeRetained := false, rollbackAllowed := false }
  | .closed =>
      { commitMayHaveOccurred := false, payloadMayBeRetained := false, rollbackAllowed := false }
  | .wakeFailed =>
      { commitMayHaveOccurred := true, payloadMayBeRetained := true, rollbackAllowed := false }

/-- A ring observation separates commitment, notification, retained/drainable sets and fault/phase
state. The retained/drainable fields are the post-step state. -/
structure RingObservation where
  commit : Option CommitOutcome := none
  notify : Option NotifyOutcome := none
  retained : List PayloadId := []
  drainable : List PayloadId := []
  drained : List PayloadId := []
  phase : ClosePhase := .open
  faulted : Bool := false
deriving DecidableEq, Repr

/-- SPSC ring state with payload identity, retained/drainable tracking, close phase, armed
subscription bit and fault state. `faulted` captures a post-commit notification failure: the
committed payload remains retained and drainable once, while later offers are refused before
publication. -/
structure RingState where
  capacity : Nat := 1
  phase : ClosePhase := .open
  owner : Option OwnerId := none
  armed : Bool := false
  faulted : Bool := false
  /-- One identified kick debt owed for the retained payload of an armed notification failure. -/
  kickDebt : Option PayloadId := none
  faultedPayload : Option PayloadId := none
  retained : List PayloadId := []
  drainable : List PayloadId := []
  drained : List PayloadId := []
  accepted : List PayloadId := []
  refusedPayloads : List PayloadId := []
  faultedCommits : List PayloadId := []
  notificationFailures : List (PayloadId × NotifyOutcome) := []
  wakeBatchFailures : List NotifyOutcome := []
  closeWakeFailures : List NotifyOutcome := []
  closeCount : Nat := 0
deriving DecidableEq, Repr

def ringInitial : RingState := {}

def RingState.observe (s : RingState) (commit : Option CommitOutcome)
    (notify : Option NotifyOutcome) : RingObservation :=
  { commit := commit, notify := notify, retained := s.retained, drainable := s.drainable,
    drained := s.drained, phase := s.phase, faulted := s.faulted }

inductive RingOp where
  /-- Consumer arms its subscription while the ring is empty. -/
  | arm
  /-- Install the recorded owner route on a fresh open empty ring. -/
  | setOwner (owner : OwnerId)
  /-- Clear an armed subscription. -/
  | clearArm
  /-- Offer payload `pid` (optionally for a recorded owner) with the notify result that follows a
  successful publication. -/
  | offer (pid : PayloadId) (owner : Option OwnerId) (notify : NotifyOutcome)
  /-- Drain the head payload from the ring. -/
  | drain (pid : PayloadId)
  /-- Close admission while attempting the close wake batch. -/
  | close (notify : NotifyOutcome)
  /-- Attempt a wake batch for retained work after a commit. -/
  | wakeBatch (notify : NotifyOutcome)
  /-- Settle a closing ring after its retained work drained. -/
  | settle
deriving DecidableEq, Repr

/-- Ring transitions. A pre-publication refusal retains and publishes nothing; a committed offer
appends the payload once to the retained/drainable sets, and a post-commit notification failure
sets `closing` and the fault state without removing that payload. -/
inductive RingStep : RingOp → RingState → RingState → RingObservation → Prop where
  | arm {s : RingState}
      (openPhase : s.phase = .open) (empty : s.retained = []) (drainableEmpty : s.drainable = []) :
      RingStep .arm s { s with armed := true }
        (RingState.observe { s with armed := true } none none)
  | clearArm {s : RingState} (armed : s.armed = true) :
      RingStep .clearArm s { s with armed := false }
        (RingState.observe { s with armed := false } none none)
  | offerFaulted {s : RingState} {pid : PayloadId} {owner : Option OwnerId}
      {notify : NotifyOutcome} (faulted : s.faulted = true)
      (ownerOk : s.owner = none ∨ s.owner = owner) :
      RingStep (.offer pid owner notify) s
        { s with refusedPayloads := s.refusedPayloads ++ [pid] }
        (RingState.observe { s with refusedPayloads := s.refusedPayloads ++ [pid] }
          (some (.refusedBeforeCommit .faulted)) none)
  | offerClosed {s : RingState} {pid : PayloadId} {owner : Option OwnerId}
      {notify : NotifyOutcome} (notFaulted : s.faulted = false) (notOpen : s.phase ≠ .open)
      (ownerOk : s.owner = none ∨ s.owner = owner) :
      RingStep (.offer pid owner notify) s
        { s with refusedPayloads := s.refusedPayloads ++ [pid] }
        (RingState.observe { s with refusedPayloads := s.refusedPayloads ++ [pid] }
          (some (.refusedBeforeCommit .closed)) none)
  | offerFull {s : RingState} {pid : PayloadId} {owner : Option OwnerId}
      {notify : NotifyOutcome} (openPhase : s.phase = .open) (notFaulted : s.faulted = false)
      (ownerOk : s.owner = none ∨ s.owner = owner)
      (full : s.capacity ≤ s.retained.length) :
      RingStep (.offer pid owner notify) s
        { s with refusedPayloads := s.refusedPayloads ++ [pid] }
        (RingState.observe { s with refusedPayloads := s.refusedPayloads ++ [pid] }
          (some (.refusedBeforeCommit .full)) none)
  | offerWrongOwner {s : RingState} {pid : PayloadId} {owner : Option OwnerId}
      {notify : NotifyOutcome} {expected : OwnerId}
      (recorded : s.owner = some expected) (mismatch : owner ≠ some expected) :
      RingStep (.offer pid owner notify) s
        { s with refusedPayloads := s.refusedPayloads ++ [pid] }
        (RingState.observe { s with refusedPayloads := s.refusedPayloads ++ [pid] }
          (some (.refusedBeforeCommit .wrongOwner)) none)
  | offerCommitted {s : RingState} {pid : PayloadId} {owner : Option OwnerId}
      {notify : NotifyOutcome}
      (openPhase : s.phase = .open) (notFaulted : s.faulted = false)
      (space : s.retained.length < s.capacity)
      (ownerOk : s.owner = none ∨ s.owner = owner)
      (fresh : pid ∉ s.accepted ∧ pid ∉ s.retained ∧ pid ∉ s.drained)
      (kickOk : notify.isFailure = false) :
      RingStep (.offer pid owner notify) s
        { s with retained := s.retained ++ [pid]
                 drainable := s.drainable ++ [pid]
                 accepted := s.accepted ++ [pid]
                 armed := false }
        (RingState.observe
          { s with retained := s.retained ++ [pid]
                   drainable := s.drainable ++ [pid]
                   accepted := s.accepted ++ [pid]
                   armed := false } (some (.committed pid)) (some notify))
  | offerCommittedNotifyFailed {s : RingState} {pid : PayloadId} {owner : Option OwnerId}
      {notify : NotifyOutcome}
      (openPhase : s.phase = .open) (notFaulted : s.faulted = false)
      (space : s.retained.length < s.capacity)
      (ownerOk : s.owner = none ∨ s.owner = owner)
      (fresh : pid ∉ s.accepted ∧ pid ∉ s.retained ∧ pid ∉ s.drained)
      (armed : s.armed = true)
      (kickFail : notify.isFailure = true) :
      RingStep (.offer pid owner notify) s
        { s with retained := s.retained ++ [pid]
                 drainable := s.drainable ++ [pid]
                 accepted := s.accepted ++ [pid]
                 armed := false
                 kickDebt := some pid
                 phase := .closing
                 faulted := true
                 faultedPayload := some pid
                 faultedCommits := s.faultedCommits ++ [pid]
                 notificationFailures := s.notificationFailures ++ [(pid, notify)] }
        (RingState.observe
          { s with retained := s.retained ++ [pid]
                   drainable := s.drainable ++ [pid]
                   accepted := s.accepted ++ [pid]
                   armed := false
                   phase := .closing
                   faulted := true
                   faultedPayload := some pid
                   faultedCommits := s.faultedCommits ++ [pid]
                   notificationFailures := s.notificationFailures ++ [(pid, notify)] }
          (some (.committed pid)) (some notify))
  | drain {s : RingState} {pid : PayloadId} {rest : List PayloadId}
      (head : s.drainable = pid :: rest) (unique : pid ∉ rest) (freshDrained : pid ∉ s.drained) :
      RingStep (.drain pid) s
        { s with retained := rest
                 drainable := rest
                 drained := s.drained ++ [pid] }
        (RingState.observe
          { s with retained := rest
                   drainable := rest
                   drained := s.drained ++ [pid] } none none)
  | closeClean {s : RingState} {notify : NotifyOutcome}
      (openPhase : s.phase = .open) (notFaulted : s.faulted = false)
      (kickOk : notify.isFailure = false) :
      RingStep (.close notify) s
        { s with phase := .closing
                 armed := false
                 closeCount := s.closeCount + 1 }
        (RingState.observe
          { s with phase := .closing
                   armed := false
                   closeCount := s.closeCount + 1 } none (some notify))
  | closeNotifyFailed {s : RingState} {notify : NotifyOutcome}
      (openPhase : s.phase = .open) (notFaulted : s.faulted = false)
      (armed : s.armed = true) (kickFail : notify.isFailure = true) :
      RingStep (.close notify) s
        { s with phase := .closing
                 faulted := true
                 armed := false
                 closeCount := s.closeCount + 1
                 closeWakeFailures := s.closeWakeFailures ++ [notify] }
        (RingState.observe
          { s with phase := .closing
                   faulted := true
                   armed := false
                   closeCount := s.closeCount + 1
                   closeWakeFailures := s.closeWakeFailures ++ [notify] } none (some notify))
  | closeRepeat {s : RingState} {notify : NotifyOutcome} (notOpen : s.phase ≠ .open)
      (noFail : notify.isFailure = false) :
      RingStep (.close notify) s s
        (RingState.observe s none none)
  | wakeBatchOk {s : RingState} {notify : NotifyOutcome}
      (debt : ∃ pid, s.kickDebt = some pid ∧ pid ∈ s.retained)
      (kickOk : notify.isFailure = false) :
      RingStep (.wakeBatch notify) s
        { s with kickDebt := none }
        (RingState.observe { s with kickDebt := none } none (some notify))
  | wakeBatchFailed {s : RingState} {notify : NotifyOutcome}
      (debt : ∃ pid, s.kickDebt = some pid ∧ pid ∈ s.retained)
      (kickFail : notify.isFailure = true) :
      RingStep (.wakeBatch notify) s
        { s with kickDebt := none
                 phase := .closing
                 faulted := true
                 wakeBatchFailures := s.wakeBatchFailures ++ [notify] }
        (RingState.observe
          { s with kickDebt := none
                   phase := .closing
                   faulted := true
                   wakeBatchFailures := s.wakeBatchFailures ++ [notify] }
          none (some notify))
  | setOwner {s : RingState} {owner : OwnerId}
      (ownerNone : s.owner = none) (openPhase : s.phase = .open)
      (empty : s.retained = []) (unarmed : s.armed = false) :
      RingStep (.setOwner owner) s { s with owner := some owner }
        (RingState.observe { s with owner := some owner } none none)
  | settle {s : RingState} (closing : s.phase = .closing)
      (empty : s.retained = []) (drainableEmpty : s.drainable = []) :
      RingStep .settle s { s with phase := .closed }
        (RingState.observe { s with phase := .closed } none none)

/-- Legacy tag projection of a ring observation: both a committed offer whose notification failed
and a pre-publication offer refused while faulted collapse to `wakeFailed`. -/
def RingObservation.legacyTag : RingObservation → LegacyOfferTag
  | obs =>
      match obs.commit, obs.notify with
      | some (.committed _), some notify =>
          if notify.isFailure then .wakeFailed else .accepted
      | some (.committed _), none => .accepted
      | some (.refusedBeforeCommit .full), _ => .full
      | some (.refusedBeforeCommit .closed), _ => .closed
      | some (.refusedBeforeCommit .faulted), _ => .wakeFailed
      | some (.refusedBeforeCommit .wrongOwner), _ => .wakeFailed
      | none, _ => .accepted

inductive RingReachable : RingState → Prop where
  | init : RingReachable ringInitial
  | step {op : RingOp} {s t : RingState} {obs : RingObservation} :
      RingReachable s → RingStep op s t obs → RingReachable t

/-- Quantified pre-publication law: any refusal before commitment retains nothing and leaves the
retained, drainable and accepted sets unchanged. -/
theorem ring_precommit_refusal_retains_nothing {op : RingOp} {s t : RingState}
    {obs : RingObservation} (h : RingStep op s t obs) {reason : CommitRefusal}
    (refused : obs.commit = some (.refusedBeforeCommit reason)) :
    t.retained = s.retained ∧ t.drainable = s.drainable ∧ t.accepted = s.accepted := by
  cases h with
  | offerFaulted _ _ => simp_all [RingState.observe]
  | offerClosed _ _ _ => simp_all [RingState.observe]
  | offerFull _ _ _ _ => simp_all [RingState.observe]
  | offerWrongOwner _ _ => simp_all [RingState.observe]
  | offerCommitted _ _ _ _ _ _ => simp_all [RingState.observe]
  | offerCommittedNotifyFailed _ _ _ _ _ _ _ => simp_all [RingState.observe]
  | arm _ _ _ => simp_all [RingState.observe]
  | setOwner _ _ _ _ => simp_all [RingState.observe]
  | clearArm _ => simp_all [RingState.observe]
  | drain _ _ _ => simp_all [RingState.observe]
  | closeClean _ _ _ => simp_all [RingState.observe]
  | closeNotifyFailed _ _ _ _ => simp_all [RingState.observe]
  | closeRepeat _ _ => simp_all [RingState.observe]
  | wakeBatchOk _ _ => simp_all [RingState.observe]
  | wakeBatchFailed _ _ => simp_all [RingState.observe]
  | settle _ _ _ => simp_all [RingState.observe]

/-- Quantified post-commit notification-failure law: the payload is retained once, in both the
retained and drainable sets, and the ring enters closing/faulted with that payload identified. -/
theorem ring_commit_notify_failure_retains_once {s t : RingState} {pid : PayloadId}
    {owner : Option OwnerId} {notify : NotifyOutcome} {obs : RingObservation}
    (h : RingStep (.offer pid owner notify) s t obs)
    (committed : obs.commit = some (.committed pid))
    (failed : notify.isFailure = true) :
    t.phase = .closing ∧ t.faulted = true ∧ t.faultedPayload = some pid ∧
      t.retained = s.retained ++ [pid] ∧ t.drainable = s.drainable ++ [pid] ∧
      t.accepted = s.accepted ++ [pid] ∧ pid ∉ s.accepted ∧ pid ∉ s.retained ∧
      t.notificationFailures = s.notificationFailures ++ [(pid, notify)] := by
  cases h with
  | offerFaulted _ _ => simp_all [RingState.observe]
  | offerClosed _ _ _ => simp_all [RingState.observe]
  | offerFull _ _ _ _ => simp_all [RingState.observe]
  | offerWrongOwner _ _ => simp_all [RingState.observe]
  | offerCommitted _ _ _ _ fresh kickOk =>
      rw [failed] at kickOk
      cases kickOk
  | offerCommittedNotifyFailed _ _ _ _ fresh armed kickFail => simp_all [RingState.observe]

/-- On a faulted ring no offer commits; every offer is refused before publication and changes
neither retained nor drainable state. -/
theorem ring_offer_on_faulted_refused {s t : RingState} {pid : PayloadId}
    {owner : Option OwnerId} {notify : NotifyOutcome} {obs : RingObservation}
    (faulted : s.faulted = true)
    (ownerOk : s.owner = none ∨ s.owner = owner)
    (h : RingStep (.offer pid owner notify) s t obs) :
    obs.commit = some (.refusedBeforeCommit .faulted) ∧
      t.retained = s.retained ∧ t.drainable = s.drainable ∧ t.accepted = s.accepted := by
  cases h with
  | offerFaulted faulted ownerOk => simp_all [RingState.observe]
  | offerClosed notFaulted notOpen ownerOk => simp_all [RingState.observe]
  | offerFull openPhase notFaulted ownerOk full => simp_all [RingState.observe]
  | offerWrongOwner recorded mismatch =>
      rcases ownerOk with hnone | hsome
      · rw [hnone] at recorded; cases recorded
      · rw [hsome] at recorded; exact absurd recorded mismatch
  | offerCommitted _ notFaulted _ _ _ _ => simp_all [RingState.observe]
  | offerCommittedNotifyFailed _ notFaulted _ _ _ _ _ => simp_all [RingState.observe]

/-- Quantified drain law: draining a payload removes it from the drainable set, records it once in
the drained list and refuses a stale duplicate drain because the head no longer matches. -/
theorem ring_drain_exactly_once {s t : RingState} {pid : PayloadId} {obs : RingObservation}
    (h : RingStep (.drain pid) s t obs) :
    pid ∉ t.drainable ∧ pid ∉ t.retained ∧ pid ∈ t.drained ∧
      t.retained = t.drainable ∧
      ¬ (∃ t' obs', RingStep (.drain pid) t t' obs') := by
  cases h with
  | @drain s pid rest head unique fresh =>
      refine ⟨by simpa [head] using unique, by simpa [head] using unique, by simp, rfl, ?_⟩
      intro h2
      rcases h2 with ⟨t', obs', step'⟩
      cases step' with
      | @drain t pid' rest' head' _ _ =>
          have hrest : rest = pid :: rest' := by simpa using head'
          have hmem : pid ∈ rest := by rw [hrest]; simp
          exact unique hmem

/-- Quantified close failure law: a close wake-batch failure retains the committed payload
unchanged while marking the ring closing/faulted. -/
theorem ring_close_notify_failure_preserves_commit {s t : RingState} {notify : NotifyOutcome}
    {obs : RingObservation} (openPhase : s.phase = .open) (notFaulted : s.faulted = false)
    (fail : notify.isFailure = true) (h : RingStep (.close notify) s t obs) :
    t.phase = .closing ∧ t.faulted = true ∧ t.retained = s.retained ∧
      t.drainable = s.drainable ∧ t.accepted = s.accepted := by
  cases h with
  | closeClean _ _ kickOk => rw [fail] at kickOk; cases kickOk
  | closeNotifyFailed _ _ _ _ => simp_all [RingState.observe]
  | closeRepeat notOpen noFail =>
      rw [fail] at noFail
      cases noFail

/-- Quantified wake-batch failure law: a wake-batch failure after a commit retains the committed
payload unchanged while marking the ring closing/faulted. -/
theorem ring_wake_batch_failure_preserves_commit {s t : RingState} {notify : NotifyOutcome}
    {obs : RingObservation} (retained : ∃ pid ∈ s.retained, True)
    (fail : notify.isFailure = true) (h : RingStep (.wakeBatch notify) s t obs) :
    t.phase = .closing ∧ t.faulted = true ∧ t.retained = s.retained ∧
      t.drainable = s.drainable ∧ t.accepted = s.accepted := by
  cases h with
  | wakeBatchOk _ kickOk =>
      rw [fail] at kickOk; cases kickOk
  | wakeBatchFailed debt _ => simp_all [RingState.observe]

/-- Acceptance witness by payload identity: an armed consumer, offer A commits and its first kick
fails, offer B on the faulted ring is refused pre-publication; A is retained and drainable once,
B is neither retained nor drainable, and A drains exactly once into terminal closure. -/
theorem ring_ab_acceptance_witness :
    ∃ (a b : PayloadId) (sA sB sDrained sClosed : RingState)
      (obsA obsB obsDrain obsSettle : RingObservation),
      a ≠ b ∧
      obsA.commit = some (.committed a) ∧ obsA.notify = some .kickFailed ∧
      sA.phase = .closing ∧ sA.faulted = true ∧
      sA.retained = [a] ∧ sA.drainable = [a] ∧ sA.accepted = [a] ∧
      obsB.commit = some (.refusedBeforeCommit .faulted) ∧
      sB.retained = [a] ∧ sB.drainable = [a] ∧ sB.accepted = [a] ∧
      b ∉ sB.retained ∧ b ∉ sB.drainable ∧
      sDrained.retained = [] ∧ sDrained.drainable = [] ∧ sDrained.drained = [a] ∧
      sClosed.phase = .closed ∧ sClosed.retained = [] ∧
      RingReachable sA ∧ RingStep (.offer b none .delivered) sA sB obsB ∧
      RingStep (.drain a) sB sDrained obsDrain ∧
      RingStep .settle sDrained sClosed obsSettle := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let s0 := ringInitial
  let s1 : RingState := { s0 with armed := true }
  let s2 : RingState :=
    { s1 with retained := s1.retained ++ [a]
              drainable := s1.drainable ++ [a]
              accepted := s1.accepted ++ [a]
              armed := false
              kickDebt := some a
              phase := .closing
              faulted := true
              faultedPayload := some a
              faultedCommits := s1.faultedCommits ++ [a]
              notificationFailures := s1.notificationFailures ++ [(a, .kickFailed)] }
  let s3 : RingState := { s2 with refusedPayloads := s2.refusedPayloads ++ [b] }
  let s4 : RingState := { s3 with retained := [], drainable := [], drained := s3.drained ++ [a] }
  let s5 : RingState := { s4 with phase := .closed }
  let obsA : RingObservation :=
    RingState.observe s2 (some (.committed a)) (some .kickFailed)
  let obsB : RingObservation :=
    RingState.observe s3 (some (.refusedBeforeCommit .faulted)) none
  let obsDrain : RingObservation := RingState.observe s4 none none
  let obsSettle : RingObservation := RingState.observe s5 none none
  have stepArm : RingStep .arm s0 s1 (RingState.observe s1 none none) :=
    RingStep.arm (by decide) (by decide) (by decide)
  have stepOfferA : RingStep (.offer a none .kickFailed) s1 s2 obsA :=
    RingStep.offerCommittedNotifyFailed (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide)
  have reachableA : RingReachable s2 :=
    RingReachable.step (RingReachable.step RingReachable.init stepArm) stepOfferA
  have stepOfferB : RingStep (.offer b none .delivered) s2 s3 obsB :=
    RingStep.offerFaulted (by decide) (by decide)
  have stepDrain : RingStep (.drain a) s3 s4 obsDrain :=
    RingStep.drain (by decide) (by decide) (by decide)
  have stepSettle : RingStep .settle s4 s5 obsSettle :=
    RingStep.settle (by decide) (by decide) (by decide)
  refine ⟨a, b, s2, s3, s4, s5, obsA, obsB, obsDrain, obsSettle, by decide, rfl, rfl,
    by decide, by decide, by decide, by decide, by decide, rfl, by decide, by decide, by decide,
    by decide, by decide, by decide, by decide, by decide, by decide, by decide, reachableA,
    stepOfferB, stepDrain, stepSettle⟩

/-- Identity/ordering mutation control: the committed offer retains the offered identity `b`, not
a swapped identity `a`, so an A/B identity check distinguishes the two payloads. -/
theorem ring_ab_swap_rejected :
    ∃ (a b : PayloadId) (s : RingState) (obs : RingObservation),
      a ≠ b ∧ RingStep (.offer b none .delivered) ringInitial s obs ∧
        obs.commit = some (.committed b) ∧ s.retained = [b] ∧ s.retained ≠ [a] ∧
        b ∈ s.drainable := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let s0 := ringInitial
  let s1 : RingState :=
    { s0 with retained := s0.retained ++ [b]
              drainable := s0.drainable ++ [b]
              accepted := s0.accepted ++ [b]
              armed := false }
  let obs : RingObservation :=
    RingState.observe s1 (some (.committed b)) (some .delivered)
  have step : RingStep (.offer b none .delivered) s0 s1 obs :=
    RingStep.offerCommitted (by decide) (by decide) (by decide) (by decide) (by decide)
      (by decide)
  refine ⟨a, b, s1, obs, by decide, step, rfl, by decide, by decide, by decide⟩

/-- Legacy `wakeFailed` conservative inference and its non-rollback guarantee. -/
theorem legacy_wake_failed_conservative_inference :
    LegacyOfferTag.wakeFailed.inference =
      { commitMayHaveOccurred := true, payloadMayBeRetained := true,
        rollbackAllowed := false } ∧
      (∀ obs : RingObservation, obs.legacyTag = .wakeFailed →
        obs.legacyTag.inference.commitMayHaveOccurred = true ∧
        obs.legacyTag.inference.payloadMayBeRetained = true ∧
        obs.legacyTag.inference.rollbackAllowed = false) := by
  refine ⟨rfl, ?_⟩
  intro obs h
  cases obs with
  | mk commit notify retained drainable drained phase faulted =>
      cases commit with
      | none => simp [RingObservation.legacyTag] at h
      | some c =>
          cases c with
          | refusedBeforeCommit r =>
              cases r <;> simp [RingObservation.legacyTag, LegacyOfferTag.inference] at h ⊢
          | committed pid =>
              cases notify with
              | none => simp [RingObservation.legacyTag] at h
              | some n =>
                  by_cases hf : n.isFailure = true
                  · simp [RingObservation.legacyTag, hf, LegacyOfferTag.inference] at h ⊢
                  · have hf' : n.isFailure = false := by
                      cases hb : n.isFailure <;> simp_all
                    simp [RingObservation.legacyTag, hf', LegacyOfferTag.inference] at h

/-- Two distinct `wakeFailed` histories by identity: one committed payload A retained once (kick
failure) and one pre-commit faulted refusal of B; same legacy tag, different committed state. -/
theorem two_wake_failed_histories_distinct :
    ∃ (a b : PayloadId) (sArmed sCommitted sRefused : RingState)
      (obsArmed obsCommitted obsRefused : RingObservation),
      a ≠ b ∧
      RingStep .arm ringInitial sArmed obsArmed ∧
      RingStep (.offer a none .kickFailed) sArmed sCommitted obsCommitted ∧
      RingStep (.offer b none .delivered)
        { sCommitted with phase := .closing, faulted := true, faultedPayload := some a }
        sRefused obsRefused ∧
      obsCommitted.legacyTag = .wakeFailed ∧ obsRefused.legacyTag = .wakeFailed ∧
      obsCommitted.commit = some (.committed a) ∧
      obsRefused.commit = some (.refusedBeforeCommit .faulted) ∧
      sCommitted.retained = [a] ∧ b ∉ sCommitted.retained ∧
      sRefused.retained = [a] ∧ b ∉ sRefused.retained := by
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let s0 := ringInitial
  let sArmed : RingState := { s0 with armed := true }
  let sA : RingState :=
    { sArmed with
      retained := [a]
      drainable := [a]
      accepted := [a]
      armed := false
      kickDebt := some a
      phase := .closing
      faulted := true
      faultedPayload := some a
      faultedCommits := [a]
      notificationFailures := [(a, .kickFailed)] }
  let sB : RingState := { sA with refusedPayloads := [b] }
  let obsArmed : RingObservation := RingState.observe sArmed none none
  let obsA : RingObservation :=
    RingState.observe sA (some (.committed a)) (some .kickFailed)
  let obsB : RingObservation :=
    RingState.observe sB (some (.refusedBeforeCommit .faulted)) none
  have stepArm : RingStep .arm s0 sArmed obsArmed :=
    RingStep.arm (by decide) (by decide) (by decide)
  have stepA : RingStep (.offer a none .kickFailed) sArmed sA obsA :=
    RingStep.offerCommittedNotifyFailed (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide)
  have stepB : RingStep (.offer b none .delivered)
      { sA with phase := .closing, faulted := true, faultedPayload := some a } sB obsB :=
    RingStep.offerFaulted (by decide) (by decide)
  refine ⟨a, b, sArmed, sA, sB, obsArmed, obsA, obsB, by decide, stepArm, stepA, ?_,
    ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simpa [sA] using stepB
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide

/-- A kick failure cannot arise without a claimed arm: from the unarmed initial ring no
post-commit notification-failure offer is admitted. -/
theorem ring_unarmed_kick_failure_refused :
    ¬ (∃ s obs, RingStep (.offer (PayloadId.mk 1) none .kickFailed) ringInitial s obs) := by
  intro h
  rcases h with ⟨s, obs, step⟩
  cases step with
  | offerFaulted faulted ownerOk =>
      have hf : ringInitial.faulted = false := rfl
      rw [hf] at faulted
      cases faulted
  | offerClosed _ notOpen ownerOk => exact notOpen rfl
  | offerFull _ _ ownerOk full =>
      have hc : ringInitial.capacity = 1 := rfl
      have hr : ringInitial.retained = [] := rfl
      rw [hc, hr] at full
      simp at full
  | offerWrongOwner recorded _ =>
      have ho : ringInitial.owner = none := rfl
      rw [ho] at recorded
      cases recorded
  | offerCommitted _ _ _ _ _ kickOk =>
      have hf : NotifyOutcome.kickFailed.isFailure = true := rfl
      rw [hf] at kickOk
      cases kickOk
  | offerCommittedNotifyFailed _ _ _ _ _ armed _ =>
      have ha : ringInitial.armed = false := rfl
      rw [ha] at armed
      cases armed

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

/-- Actual effects an operation can perform. Lean invocation, Lean allocation, a potentially
finalizing Lean drop and wake resolution are forbidden while a short native lock is held; native
allocation and non-reentrant ownership work are not Lean effects. -/
inductive Effect where
  | leanInvoke
  | leanAllocate
  | leanFinalizingDrop
  | wakeResolve
  | nativeAllocate
  | nativeOwnership
  | nativeLock
deriving DecidableEq, Repr

@[expose] def Effect.forbiddenUnderLock : Effect → Bool
  | .leanInvoke => true
  | .leanAllocate => true
  | .leanFinalizingDrop => true
  | .wakeResolve => true
  | .nativeAllocate => false
  | .nativeOwnership => false
  | .nativeLock => false

@[expose] def Effect.forbiddenOnFastPath : Effect → Bool
  | .leanInvoke => true
  | .leanAllocate => true
  | .leanFinalizingDrop => true
  | .wakeResolve => true
  | .nativeAllocate => true
  | .nativeOwnership => false
  | .nativeLock => true

/-- Operational expectations of one operation at the callback/threading boundary. `ownershipWork`
records the allowed one-time `lean_mark_mt`/`lean_inc` ownership work on an accepted borrowed
payload, which is not an allocation; the fast path forbids a mutex, Lean allocation, control
cells, drop, Lean-level invocation and any forbidden effect in its actual effect trace. -/
structure OperationSpec where
  boundary : Boundary := .carrierStep
  takesNativeLock : Bool := false
  allocates : Bool := false
  dropsReference : Bool := false
  createsControlCell : Bool := false
  invokesLean : Bool := false
  runsWhileNativeLockHeld : Bool := false
  ownershipWork : Bool := false
  effects : List Effect := []
  callbackBoundary : Option Boundary := none
deriving DecidableEq, Repr

def OperationSpec.effectsAllowedWhileLocked (s : OperationSpec) : Prop :=
  ∀ e ∈ s.effects, e.forbiddenUnderLock = false

def OperationSpec.effectsAllowedOnFastPath (s : OperationSpec) : Prop :=
  ∀ e ∈ s.effects, e.forbiddenOnFastPath = false

/-- Callback execution context: a callback may not execute on an arbitrary foreign thread or while
a short native lock is held, regardless of the declared operation boundary. -/
def OperationSpec.callbackContextSafe (s : OperationSpec) : Prop :=
  match s.callbackBoundary with
  | none => True
  | some .nativeLockSection => False
  | some .foreignThread => False
  | some _ => True

def OperationSpec.NativeLockSafe (s : OperationSpec) : Prop :=
  (s.runsWhileNativeLockHeld = true →
    s.invokesLean = false ∧ s.allocates = false ∧ s.dropsReference = false ∧
      s.effectsAllowedWhileLocked) ∧
    s.callbackContextSafe

def OperationSpec.FastPath (s : OperationSpec) : Prop :=
  s.takesNativeLock = false ∧ s.allocates = false ∧
    s.dropsReference = false ∧ s.createsControlCell = false ∧
    s.invokesLean = false ∧ s.runsWhileNativeLockHeld = false ∧
    s.effectsAllowedOnFastPath ∧ s.callbackContextSafe

/-- The SPSC fast-path offer: no mutex, no allocation, no drop, no control cell, no Lean
invocation; the accepted borrowed payload's one-time mark/inc is ownership work, not allocation. -/
def spscOfferFast : OperationSpec :=
  { boundary := .ownerLane, takesNativeLock := false, allocates := false,
    dropsReference := false, createsControlCell := false, invokesLean := false,
    runsWhileNativeLockHeld := false, ownershipWork := true,
    effects := [.nativeOwnership], callbackBoundary := none }

/-- The SPSC fast-path take: no mutex, no allocation, no drop, no control cell, no Lean
invocation. -/
def spscTakeFast : OperationSpec :=
  { boundary := .ownerLane, takesNativeLock := false, allocates := false,
    dropsReference := false, createsControlCell := false, invokesLean := false,
    runsWhileNativeLockHeld := false, ownershipWork := true,
    effects := [.nativeOwnership], callbackBoundary := none }

/-- The MPSC coordinator's short native lock section: takes the coordinator lock and may call
native slot helpers and non-reentrant ownership operations, but performs no Lean allocation,
potentially finalizing drop, wake resolution or Lean invocation while holding it. -/
def mpscCoordinatorLocked : OperationSpec :=
  { boundary := .nativeLockSection, takesNativeLock := true, allocates := false,
    dropsReference := false, createsControlCell := false, invokesLean := false,
    runsWhileNativeLockHeld := true, ownershipWork := true,
    effects := [.nativeLock, .nativeOwnership], callbackBoundary := none }

/-- A plausible but wrong operation that invokes Lean (for example drops a reference or allocates)
while holding a native lock, with a forbidden Lean effect in its trace and a callback on the lock
section. -/
def badLockedLean : OperationSpec :=
  { boundary := .nativeLockSection, takesNativeLock := true, allocates := true,
    dropsReference := true, createsControlCell := true, invokesLean := true,
    runsWhileNativeLockHeld := true, ownershipWork := false,
    effects := [.nativeLock, .leanAllocate, .wakeResolve],
    callbackBoundary := some .nativeLockSection }

/-- Single-field fast-path negative controls: each differs from `spscOfferFast` in exactly one
forbidden field or effect. -/
def badFastInvokesLean : OperationSpec := { spscOfferFast with invokesLean := true }
def badFastHeldLock : OperationSpec := { spscOfferFast with runsWhileNativeLockHeld := true }
def badFastDrops : OperationSpec := { spscOfferFast with dropsReference := true }
def badFastTakesLock : OperationSpec := { spscOfferFast with takesNativeLock := true }
def badFastAllocates : OperationSpec := { spscOfferFast with allocates := true }
def badFastControlCell : OperationSpec := { spscOfferFast with createsControlCell := true }
def badFastForeignCallback : OperationSpec :=
  { spscOfferFast with callbackBoundary := some .foreignThread }
def badFastDropEffect : OperationSpec :=
  { spscOfferFast with effects := [.leanFinalizingDrop] }

private theorem spscOfferFast_fast : spscOfferFast.FastPath := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, ?_, trivial⟩
  intro e he
  simp only [spscOfferFast, List.mem_singleton] at he
  subst he
  rfl

private theorem spscTakeFast_fast : spscTakeFast.FastPath := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, ?_, trivial⟩
  intro e he
  simp only [spscTakeFast, List.mem_singleton] at he
  subst he
  rfl

theorem fast_paths_take_no_lock_no_alloc :
    spscOfferFast.FastPath ∧ spscTakeFast.FastPath :=
  ⟨spscOfferFast_fast, spscTakeFast_fast⟩

/-- The SPSC fast path's allowed ownership work is not an allocation. -/
theorem spsc_fast_path_ownership_work_not_allocation :
    spscOfferFast.FastPath ∧ spscOfferFast.ownershipWork = true ∧
      spscOfferFast.allocates = false := by
  exact ⟨spscOfferFast_fast, rfl, rfl⟩

theorem mpsc_coordinator_safe : mpscCoordinatorLocked.NativeLockSafe := by
  refine ⟨?_, trivial⟩
  intro _
  refine ⟨rfl, rfl, rfl, ?_⟩
  intro e he
  simp only [mpscCoordinatorLocked, List.mem_cons, List.not_mem_nil, or_false] at he
  rcases he with rfl | rfl <;> rfl

theorem bad_locked_lean_violates : ¬ badLockedLean.NativeLockSafe := by
  intro h
  have h1 := h.1 rfl
  simp [badLockedLean] at h1

theorem fast_path_invokes_lean_rejected : ¬ badFastInvokesLean.FastPath := by
  intro h
  have h1 := h.2.2.2.2.1
  simp [badFastInvokesLean, spscOfferFast] at h1

theorem fast_path_held_lock_rejected : ¬ badFastHeldLock.FastPath := by
  intro h
  have h1 := h.2.2.2.2.2.1
  simp [badFastHeldLock, spscOfferFast] at h1

theorem fast_path_drops_rejected : ¬ badFastDrops.FastPath := by
  intro h
  have h1 := h.2.2.1
  simp [badFastDrops, spscOfferFast] at h1

theorem fast_path_takes_lock_rejected : ¬ badFastTakesLock.FastPath := by
  intro h
  have h1 := h.1
  simp [badFastTakesLock, spscOfferFast] at h1

theorem fast_path_allocates_rejected : ¬ badFastAllocates.FastPath := by
  intro h
  have h1 := h.2.1
  simp [badFastAllocates, spscOfferFast] at h1

theorem fast_path_control_cell_rejected : ¬ badFastControlCell.FastPath := by
  intro h
  have h1 := h.2.2.2.1
  simp [badFastControlCell, spscOfferFast] at h1

theorem fast_path_foreign_callback_rejected : ¬ badFastForeignCallback.FastPath := by
  intro h
  have h1 := h.2.2.2.2.2.2.2
  simp [badFastForeignCallback, spscOfferFast, OperationSpec.callbackContextSafe] at h1

theorem fast_path_drop_effect_rejected : ¬ badFastDropEffect.FastPath := by
  intro h
  have hall := h.2.2.2.2.2.2.1
  have he : Effect.leanFinalizingDrop ∈ badFastDropEffect.effects := by
    simp [badFastDropEffect, spscOfferFast]
  have hbad := hall Effect.leanFinalizingDrop he
  simp [Effect.forbiddenOnFastPath] at hbad

theorem callback_context_checked :
    ¬ badFastForeignCallback.callbackContextSafe ∧
      ¬ badLockedLean.callbackContextSafe ∧
      spscOfferFast.callbackContextSafe := by
  refine ⟨?_, ?_, trivial⟩
  · simp [badFastForeignCallback, spscOfferFast, OperationSpec.callbackContextSafe]
  · simp [badLockedLean, OperationSpec.callbackContextSafe]

/-- A small threading protocol model with an explicit effect trace: a thread holding the native
lock must not invoke Lean, allocate a Lean object, perform a potentially finalizing Lean drop or
resolve a wake notice; native allocation and non-reentrant ownership work remain legal under the
lock and every legal transition appends its effect to the trace. -/
structure ThreadingState where
  holdingNativeLock : Bool := false
  leanCalls : Nat := 0
  underLockLeanCalls : Nat := 0
  forbiddenUnderLock : Nat := 0
  allocations : Nat := 0
  nativeAllocations : Nat := 0
  drops : Nat := 0
  ownershipOps : Nat := 0
  wakeResolutions : Nat := 0
  effectTrace : List Effect := []
deriving DecidableEq, Repr

def threadingInitial : ThreadingState := {}

inductive ThreadOp where
  | enterLock
  | exitLock
  | invokeLean
  | allocate
  | finalizingDrop
  | resolveWake
  | nativeAllocate
  | ownershipOp
deriving DecidableEq, Repr

@[expose] def ThreadOp.effect : ThreadOp → Effect
  | .enterLock => .nativeLock
  | .exitLock => .nativeLock
  | .invokeLean => .leanInvoke
  | .allocate => .leanAllocate
  | .finalizingDrop => .leanFinalizingDrop
  | .resolveWake => .wakeResolve
  | .nativeAllocate => .nativeAllocate
  | .ownershipOp => .nativeOwnership

inductive ThreadStep : ThreadOp → ThreadingState → ThreadingState → Prop where
  | enterLock {s : ThreadingState} (free : s.holdingNativeLock = false) :
      ThreadStep .enterLock s
        { s with holdingNativeLock := true, effectTrace := s.effectTrace ++ [.nativeLock] }
  | exitLock {s : ThreadingState} (held : s.holdingNativeLock = true) :
      ThreadStep .exitLock s
        { s with holdingNativeLock := false, effectTrace := s.effectTrace ++ [.nativeLock] }
  | invokeLean {s : ThreadingState} (free : s.holdingNativeLock = false) :
      ThreadStep .invokeLean s
        { s with leanCalls := s.leanCalls + 1,
                 effectTrace := s.effectTrace ++ [.leanInvoke] }
  | allocate {s : ThreadingState} (free : s.holdingNativeLock = false) :
      ThreadStep .allocate s
        { s with allocations := s.allocations + 1,
                 effectTrace := s.effectTrace ++ [.leanAllocate] }
  | finalizingDrop {s : ThreadingState} (free : s.holdingNativeLock = false) :
      ThreadStep .finalizingDrop s
        { s with drops := s.drops + 1,
                 effectTrace := s.effectTrace ++ [.leanFinalizingDrop] }
  | resolveWake {s : ThreadingState} (free : s.holdingNativeLock = false) :
      ThreadStep .resolveWake s
        { s with leanCalls := s.leanCalls + 1,
                 wakeResolutions := s.wakeResolutions + 1,
                 effectTrace := s.effectTrace ++ [.wakeResolve] }
  | nativeAllocate (s : ThreadingState) :
      ThreadStep .nativeAllocate s
        { s with nativeAllocations := s.nativeAllocations + 1,
                 effectTrace := s.effectTrace ++ [.nativeAllocate] }
  | ownershipOp (s : ThreadingState) :
      ThreadStep .ownershipOp s
        { s with ownershipOps := s.ownershipOps + 1,
                 effectTrace := s.effectTrace ++ [.nativeOwnership] }

structure ThreadingInv (s : ThreadingState) : Prop where
  noLeanUnderLock : s.underLockLeanCalls = 0
  noForbiddenUnderLock : s.forbiddenUnderLock = 0

theorem threadingInitial_inv : ThreadingInv threadingInitial := by
  exact ⟨rfl, rfl⟩

theorem thread_step_inv {op : ThreadOp} {s t : ThreadingState}
    (st : ThreadStep op s t) (h : ThreadingInv s) : ThreadingInv t := by
  cases st with
  | enterLock _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩
  | exitLock _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩
  | invokeLean _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩
  | allocate _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩
  | finalizingDrop _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩
  | resolveWake _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩
  | nativeAllocate _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩
  | ownershipOp _ => exact ⟨h.noLeanUnderLock, h.noForbiddenUnderLock⟩

/-- Every legal threading transition records its effect in the state's effect trace. -/
theorem thread_step_records_effect {op : ThreadOp} {s t : ThreadingState}
    (h : ThreadStep op s t) : t.effectTrace = s.effectTrace ++ [op.effect] := by
  cases h <;> rfl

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
  { s with underLockLeanCalls := s.underLockLeanCalls + 1,
           forbiddenUnderLock := s.forbiddenUnderLock + 1,
           effectTrace := s.effectTrace ++ [.leanInvoke] }

theorem invokeUnderLock_breaks_invariant :
    ∃ s : ThreadingState, ThreadingInv s ∧ ¬ ThreadingInv s.invokeUnderLock := by
  refine ⟨threadingInitial, threadingInitial_inv, ?_⟩
  intro h
  have hzero : (threadingInitial.invokeUnderLock).forbiddenUnderLock = 0 :=
    h.noForbiddenUnderLock
  simp [threadingInitial, ThreadingState.invokeUnderLock] at hzero

/-- Lean allocation while holding the native lock has no legal transition. -/
theorem allocate_under_lock_refused (s t : ThreadingState)
    (held : s.holdingNativeLock = true) : ¬ ThreadStep .allocate s t := by
  intro h
  cases h with
  | allocate free => rw [held] at free; cases free

/-- A potentially finalizing Lean drop while holding the native lock has no legal transition. -/
theorem finalizing_drop_under_lock_refused (s t : ThreadingState)
    (held : s.holdingNativeLock = true) : ¬ ThreadStep .finalizingDrop s t := by
  intro h
  cases h with
  | finalizingDrop free => rw [held] at free; cases free

/-- Wake resolution (Lean work after a native commit) has no legal transition under the lock. -/
theorem resolve_wake_under_lock_refused (s t : ThreadingState)
    (held : s.holdingNativeLock = true) : ¬ ThreadStep .resolveWake s t := by
  intro h
  cases h with
  | resolveWake free => rw [held] at free; cases free

/-- Recording a forbidden effect while the lock is held is an explicit invariant violation. -/
def ThreadingState.applyForbiddenEffect (s : ThreadingState) (e : Effect) : ThreadingState :=
  { s with effectTrace := s.effectTrace ++ [e],
           forbiddenUnderLock :=
             s.forbiddenUnderLock + (if e.forbiddenUnderLock = true then 1 else 0),
           underLockLeanCalls :=
             s.underLockLeanCalls + (if e.forbiddenUnderLock = true then 1 else 0) }

theorem forbidden_effect_under_lock_breaks_invariant :
    ∃ s : ThreadingState,
      ThreadReachable s ∧ s.holdingNativeLock = true ∧
        ¬ ThreadingInv (s.applyForbiddenEffect .leanAllocate) := by
  let s0 := threadingInitial
  let s1 : ThreadingState :=
    { s0 with holdingNativeLock := true, effectTrace := [.nativeLock] }
  have h1 : ThreadReachable s1 :=
    ThreadReachable.step ThreadReachable.init (ThreadStep.enterLock (by decide))
  refine ⟨s1, h1, by decide, ?_⟩
  intro h
  have hzero : (s1.applyForbiddenEffect .leanAllocate).forbiddenUnderLock = 0 :=
    h.noForbiddenUnderLock
  have hf : Effect.leanAllocate.forbiddenUnderLock = true := rfl
  simp only [ThreadingState.applyForbiddenEffect, hf, ite_true, s1, s0, threadingInitial,
    Nat.zero_add] at hzero
  cases hzero

/-- Regression witness: a reachable locked state cannot allocate; only the unlocked state can. -/
theorem locked_allocation_regression_witness :
    ∃ s : ThreadingState,
      ThreadReachable s ∧ s.holdingNativeLock = true ∧
        ¬ (∃ t, ThreadStep .allocate s t) := by
  let s0 := threadingInitial
  let s1 : ThreadingState :=
    { s0 with holdingNativeLock := true, effectTrace := [.nativeLock] }
  have h1 : ThreadReachable s1 :=
    ThreadReachable.step ThreadReachable.init (ThreadStep.enterLock (by decide))
  refine ⟨s1, h1, by decide, ?_⟩
  intro h
  rcases h with ⟨t, ht⟩
  exact allocate_under_lock_refused s1 t (by decide) ht

/-- Positive witness: unlocked allocation and unlocked wake resolution are legal and recorded. -/
theorem unlocked_allocation_and_resolution_witness :
    ∃ s : ThreadingState,
      ThreadReachable s ∧ s.holdingNativeLock = false ∧
        s.allocations = 1 ∧ s.wakeResolutions = 1 ∧
        s.effectTrace = [.leanAllocate, .wakeResolve] := by
  let s0 := threadingInitial
  let s1 : ThreadingState :=
    { s0 with allocations := s0.allocations + 1,
              effectTrace := s0.effectTrace ++ [.leanAllocate] }
  let s2 : ThreadingState :=
    { s1 with leanCalls := s1.leanCalls + 1,
              wakeResolutions := s1.wakeResolutions + 1,
              effectTrace := s1.effectTrace ++ [.wakeResolve] }
  have h : ThreadReachable s2 :=
    ThreadReachable.step (ThreadReachable.step ThreadReachable.init
      (ThreadStep.allocate (by decide))) (ThreadStep.resolveWake (by decide))
  exact ⟨s2, h, by decide, by decide, by decide, by decide⟩

/-- Positive witness: native allocation and non-reentrant ownership work are legal while the short
native lock is held, with a recorded effect trace and no Lean allocation. -/
theorem native_allocation_under_lock_witness :
    ∃ s : ThreadingState,
      ThreadReachable s ∧ s.holdingNativeLock = true ∧
        s.nativeAllocations = 1 ∧ s.allocations = 0 ∧ s.underLockLeanCalls = 0 ∧
        s.effectTrace = [.nativeLock, .nativeAllocate, .nativeOwnership] := by
  let s0 := threadingInitial
  let s1 : ThreadingState :=
    { s0 with holdingNativeLock := true,
              effectTrace := s0.effectTrace ++ [.nativeLock] }
  let s2 : ThreadingState :=
    { s1 with nativeAllocations := s1.nativeAllocations + 1,
              effectTrace := s1.effectTrace ++ [.nativeAllocate] }
  let s3 : ThreadingState :=
    { s2 with ownershipOps := s2.ownershipOps + 1,
              effectTrace := s2.effectTrace ++ [.nativeOwnership] }
  have h : ThreadReachable s3 :=
    ThreadReachable.step (ThreadReachable.step (ThreadReachable.step ThreadReachable.init
      (ThreadStep.enterLock (by decide)))
      (ThreadStep.nativeAllocate s1)) (ThreadStep.ownershipOp s2)
  exact ⟨s3, h, by decide, by decide, by decide, by decide, by decide⟩

theorem effect_policy_classification :
    Effect.leanInvoke.forbiddenUnderLock = true ∧
      Effect.leanAllocate.forbiddenUnderLock = true ∧
      Effect.leanFinalizingDrop.forbiddenUnderLock = true ∧
      Effect.wakeResolve.forbiddenUnderLock = true ∧
      Effect.nativeAllocate.forbiddenUnderLock = false ∧
      Effect.nativeOwnership.forbiddenUnderLock = false ∧
      Effect.nativeOwnership.forbiddenOnFastPath = false ∧
      Effect.leanFinalizingDrop.forbiddenOnFastPath = true := by
  decide

/-! ## End-to-end capacity-one channel slice: two receivers, owner stop, commit, take and close -/

/-- One registered channel receiver with owner route, generation and phase. -/
structure ChannelWaiter where
  id : WaiterId
  owner : Option OwnerId := none
  generation : Generation := Generation.mk 0
  phase : WaiterPhase := .parked
  policy : RoutePolicy := .strict
deriving DecidableEq, Repr

/-- Whether a detached channel notice is a wake or a close batch. -/
inductive ChannelNoticeKind where
  | wake
  | close
deriving DecidableEq, Repr

/-- A detached channel notice keyed by notice identity with its captured attempts and status. -/
structure ChannelNotice where
  noticeId : NoticeId
  kind : ChannelNoticeKind := .wake
  payload : Option PayloadId := none
  waiterIds : List WaiterId := []
  /-- Captured attempts at detach time: identity, owner route, policy and generation, each with
  its own disposition and cleanup owner. -/
  captured : List DetachedWaiter := []
  status : NoticeStatus := .detached
deriving DecidableEq, Repr

/-- Capacity-one channel state with buffer, committed/delivered identity history, pending and
consumed credits, multiple receivers, detached notices, owner-stop records, resolution route log
and the integrated threading/effect state. -/
structure ChannelState where
  capacity : Nat := 1
  phase : ClosePhase := .open
  closed : Bool := false
  buffer : List PayloadId := []
  committedPayloads : List PayloadId := []
  deliveredPayloads : List (PayloadId × WaiterId) := []
  retainedCount : Nat := 0
  pendingCredits : List CreditId := []
  consumedCredits : List CreditId := []
  generationCounter : Nat := 0
  waiters : List ChannelWaiter := []
  notices : List ChannelNotice := []
  stoppedOwners : List (OwnerId × OwnerId) := []
  refusedOwnerWakes : Nat := 0
  /-- After-unlock resolution attributions: captured route owner and outcome. -/
  resolutionRoute : List (Option OwnerId × ResolutionOutcome) := []
  thread : ThreadingState := threadingInitial
deriving DecidableEq, Repr

def channelInitial : ChannelState := {}

/-- Boolean form of whether a captured accepted attempt authorizes a live-owner take: the
waiter is still in the taken state and a notice holds an accepted captured entry for that exact
generation whose owner has not been stopped. -/
@[expose] def ChannelState.runnableAttemptBool (s : ChannelState) (wid : WaiterId) : Bool :=
  s.waiters.any fun w =>
    decide (w.id = wid) && decide (w.phase = .taken) &&
    s.notices.any fun n =>
      n.captured.any fun dw =>
        decide (dw.waiterId = wid) && decide (dw.generation = w.generation) &&
        decide (dw.resolution = some .accepted) &&
        (match dw.owner with
         | none => true
         | some o => !(s.stoppedOwners.map Prod.fst).contains o)

/-- Single authority predicate for a retry/take: a detached entry alone, a strict refusal and a
stopped cleanup attempt are not authority to run. -/
def ChannelState.RunnableAttempt (s : ChannelState) (wid : WaiterId) : Prop :=
  s.runnableAttemptBool wid = true

/-- Owner-route liveness for registration: the optional owner has not been stopped. -/
@[expose] def ChannelState.ownerLiveBool (s : ChannelState) (owner : Option OwnerId) : Bool :=
  match owner with
  | none => true
  | some o => !(s.stoppedOwners.map Prod.fst).contains o

/-- Whether every captured entry of a notice is resolved or retired. A notice that leaves
`detached` must have every captured attempt discharged individually. -/
@[expose, reducible] def ChannelState.noticeEntriesDisposed (s : ChannelState) : Prop :=
  ∀ n ∈ s.notices, n.status ≠ .detached →
    ∀ dw ∈ n.captured, dw.resolution.isSome = true ∨ dw.retired = true

/-- A live preparing receiver on a non-stopped owner route: freshness authority to receive a
buffered payload that was published without a parked wait target. -/
@[expose] def ChannelState.freshAccessBool (s : ChannelState) (wid : WaiterId) : Bool :=
  s.waiters.any fun w =>
    decide (w.id = wid ∧ w.phase = .preparing ∧ s.ownerLiveBool w.owner = true)

/-- Single authority predicate for a fresh live receive. -/
def ChannelState.FreshAccess (s : ChannelState) (wid : WaiterId) : Prop :=
  s.freshAccessBool wid = true

/-- Captured entries of all currently parked channel receivers. -/
def capturedOfParkedChannel (ws : List ChannelWaiter) : List DetachedWaiter :=
  ws.filterMap fun w =>
    if w.phase = .parked then
      some { waiterId := w.id, owner := w.owner, policy := w.policy,
             generation := w.generation }
    else none

/-- Whether a captured channel entry may receive an outcome under its route policy and the
channel's stopped-owner/cleanup records. -/
@[expose] def ChannelState.entryAllowsBool (s : ChannelState) (dw : DetachedWaiter)
    (outcome : ResolutionOutcome) : Bool :=
  match outcome with
  | .accepted =>
      match dw.owner with
      | none => true
      | some o => decide (o ∉ s.stoppedOwners.map Prod.fst)
  | .fallback => decide (dw.policy = .fallback)
  | .strictRefused =>
      decide (dw.policy = .strict) &&
        s.stoppedOwners.any (fun pair => decide (dw.owner = some pair.1))


/-- Whether a captured entry is still outstanding and eligible for a whole-notice outcome. -/
@[expose] def ChannelState.entryOutstandingAllows (s : ChannelState) (dw : DetachedWaiter)
    (outcome : ResolutionOutcome) : Bool :=
  (dw.resolution.isNone && !dw.retired) && s.entryAllowsBool dw outcome

/-- Boolean form: every captured entry in the batch is resolved or retired. -/
def ChannelState.noticeAllDisposed (dws : List DetachedWaiter) : Bool :=
  dws.all (fun dw => dw.resolution.isSome || dw.retired)

/-- Apply a whole-notice outcome to each still-outstanding captured entry that allows it,
recording the named cleanup owner; already disposed or disallowed entries stay unchanged. -/
def ChannelState.resolveNoticeEntries (s : ChannelState) (dws : List DetachedWaiter)
    (outcome : ResolutionOutcome) (cleanup : Option OwnerId) : List DetachedWaiter :=
  dws.map fun dw =>
    if s.entryOutstandingAllows dw outcome then
      { dw with resolution := some outcome, cleanupOwner := cleanup }
    else dw

/-- Cleanup precondition for a whole-notice resolution: a strict refusal names the stopped
owner/cleanup pair for every captured entry the refusal applies to; no other outcome takes a
cleanup owner. -/
def ChannelState.resolveNoticeCleanupOk (s : ChannelState) (nid : NoticeId)
    (outcome : ResolutionOutcome) (cleanup : Option OwnerId) : Prop :=
  match outcome, cleanup with
  | .strictRefused, some c =>
      ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached ∧
        ∀ dw ∈ n.captured,
          s.entryOutstandingAllows dw .strictRefused = true →
            ∃ owner, dw.owner = some owner ∧ (owner, c) ∈ s.stoppedOwners
  | .strictRefused, none => False
  | _, some _ => False
  | _, none => True

/-- Decidable mirror of `resolveNoticeCleanupOk` used by the computable transition. -/
@[expose] def ChannelState.resolveNoticeCleanupBool (s : ChannelState) (nid : NoticeId)
    (outcome : ResolutionOutcome) (cleanup : Option OwnerId) : Bool :=
  match outcome, cleanup with
  | .strictRefused, some c =>
      s.notices.any fun n =>
        decide (n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached) &&
        n.captured.all fun dw =>
          (!s.entryOutstandingAllows dw .strictRefused ||
            (match dw.owner with
             | none => false
             | some owner => decide ((owner, c) ∈ s.stoppedOwners)))
  | .strictRefused, none => false
  | _, some _ => false
  | _, none => true

@[expose] def ChannelState.resolveEntryFoundBool (s : ChannelState) (nid : NoticeId)
    (wid : WaiterId) (gen : Generation) : Bool :=
  s.notices.any fun n =>
    decide (n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached) &&
    n.captured.any fun dw =>
      decide (dw.waiterId = wid ∧ dw.generation = gen ∧
        dw.resolution.isNone ∧ dw.retired = false)

@[expose] def ChannelState.resolveEntryAllowedBool (s : ChannelState) (nid : NoticeId)
    (wid : WaiterId) (gen : Generation) (outcome : ResolutionOutcome) : Bool :=
  s.notices.any fun n =>
    decide (n.noticeId = nid ∧ n.kind = .wake) &&
    n.captured.any fun dw =>
      decide (dw.waiterId = wid ∧ dw.generation = gen) &&
      s.entryAllowsBool dw outcome

@[expose] def ChannelState.resolveEntryCleanupBool (s : ChannelState) (nid : NoticeId)
    (wid : WaiterId) (gen : Generation) (outcome : ResolutionOutcome)
    (cleanup : Option OwnerId) : Bool :=
  match outcome, cleanup with
  | .strictRefused, some c =>
      s.notices.any fun n =>
        decide (n.noticeId = nid ∧ n.kind = .wake) &&
        n.captured.any fun dw =>
          decide (dw.waiterId = wid ∧ dw.generation = gen) &&
          (match dw.owner with
           | none => false
           | some owner => decide ((owner, c) ∈ s.stoppedOwners))
  | .strictRefused, none => false
  | _, some _ => false
  | _, none => true

@[expose] def ChannelState.wakeParkedBool (s : ChannelState) (wid : WaiterId) : Bool :=
  s.waiters.any fun w => decide (w.id = wid ∧ (w.phase = .parked ∨ w.phase = .taken))

@[expose] def ChannelState.wakeOwnerAllowedBool (s : ChannelState) (wid : WaiterId) : Bool :=
  s.waiters.any fun w =>
    decide (w.id = wid) &&
    (match w.owner with
     | none => true
     | some o => decide (o ∉ s.stoppedOwners.map Prod.fst))

@[expose] def ChannelState.recheckFoundBool (s : ChannelState) (wid : WaiterId)
    (gen : Generation) : Bool :=
  s.waiters.any fun w =>
    decide (w.id = wid ∧ (w.phase = .taken ∨ w.phase = .done) ∧
      w.generation.val < gen.val ∧ gen.val = s.generationCounter + 1) &&
    (match w.owner with
     | none => true
     | some o => decide (o ∉ s.stoppedOwners.map Prod.fst))

@[expose] def ChannelState.retireReadyBool (s : ChannelState) (nid : NoticeId) : Bool :=
  s.notices.all fun n =>
    if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached then
      n.captured.all fun dw => decide (dw.resolution.isSome) || dw.retired
    else true

private theorem capturedOfParkedChannel_mem {ws : List ChannelWaiter} {w : ChannelWaiter}
    (hmem : w ∈ ws) (hpark : w.phase = .parked) :
    ({ waiterId := w.id, owner := w.owner, policy := w.policy,
       generation := w.generation } : DetachedWaiter) ∈ capturedOfParkedChannel ws := by
  unfold capturedOfParkedChannel
  exact List.mem_filterMap.mpr ⟨w, hmem, by simp [hpark]⟩

private theorem capturedOfParkedChannel_waiterIds_aux (ws : List ChannelWaiter) :
    (capturedOfParkedChannel ws).map DetachedWaiter.waiterId =
      (ws.filter (fun w => decide (w.phase = .parked))).map (fun w => w.id) := by
  induction ws with
  | nil => rfl
  | cons w ws ih =>
      unfold capturedOfParkedChannel at *
      by_cases h : w.phase = .parked <;> simp [h, ih]

def ChannelState.phaseOf (s : ChannelState) (wid : WaiterId) : Option WaiterPhase :=
  match s.waiters.find? (fun w => decide (w.id = wid)) with
  | some w => some w.phase
  | none => none

def ChannelState.setWaiterPhase (s : ChannelState) (wid : WaiterId) (phase : WaiterPhase) :
    ChannelState :=
  { s with waiters :=
      s.waiters.map (fun w => if w.id = wid then { w with phase := phase } else w) }

def ChannelState.parkedWaiterIds (s : ChannelState) : List WaiterId :=
  (s.waiters.filter (fun w => decide (w.phase = .parked))).map (fun w => w.id)

def ChannelState.closeParkedWaiters (s : ChannelState) : ChannelState :=
  { s with waiters :=
      s.waiters.map (fun w => if w.phase = .parked then { w with phase := .closed } else w) }

def ChannelState.markWaiterTaken (s : ChannelState) (wid : WaiterId) : ChannelState :=
  s.setWaiterPhase wid .taken

def ChannelState.markWaiterDone (s : ChannelState) (wid : WaiterId) : ChannelState :=
  s.setWaiterPhase wid .done

def ChannelState.markWaiterCancelled (s : ChannelState) (wid : WaiterId) : ChannelState :=
  s.setWaiterPhase wid .cancelled

inductive ChannelOp where
  | registerReceiver (wid : WaiterId) (owner : Option OwnerId) (gen : Generation)
  | stopOwner (owner : OwnerId) (cleanup : OwnerId)
  | enterLock
  | exitLock
  /-- Commit under the lock with at least one parked receiver: detach all parked receivers in
  one notice and deliver to the target hint. -/
  | commitSend (producer : WaiterId) (pid : PayloadId) (credit : CreditId)
      (noticeId : NoticeId) (target : WaiterId)
  /-- Commit under the lock with no parked receiver: publish the buffered payload without
  detaching a wake notice. -/
  | commitSendNoParked (producer : WaiterId) (pid : PayloadId) (credit : CreditId)
  | resolveNotice (noticeId : NoticeId) (outcome : ResolutionOutcome)
      (cleanup : Option OwnerId)
  | resolveEntry (noticeId : NoticeId) (wid : WaiterId) (gen : Generation)
      (outcome : ResolutionOutcome) (cleanup : Option OwnerId)
  | retireNotice (noticeId : NoticeId)
  | wakeWaiter (wid : WaiterId)
  | cancelWaiter (wid : WaiterId)
  | cancelRetireEntry (noticeId : NoticeId) (wid : WaiterId) (gen : Generation)
  | recheckAndRepark (wid : WaiterId) (gen : Generation)
  | settleWaiter (noticeId : NoticeId) (wid : WaiterId) (gen : Generation)
  | closeChannel (noticeId : NoticeId)
  | deliverCloseNotice (noticeId : NoticeId)
  | registerFreshConsumer (wid : WaiterId) (owner : Option OwnerId) (gen : Generation)
  | takePayload (pid : PayloadId) (wid : WaiterId)
  | takeFreshPayload (pid : PayloadId) (wid : WaiterId)
  | settleClose
deriving DecidableEq, Repr

/-- Guarded channel transitions. Native commit runs while the native lock is held and only
detaches a notice; notice resolution and waiter wake/take/close run outside the lock. A strict
refused owner wake leaves the committed buffer and payload history untouched. Close moves to
`closing` while buffered items remain drainable, then settles only with an empty buffer and no
detached notices. -/
inductive ChannelStep : ChannelOp → ChannelState → ChannelState → Prop where
  | registerReceiver {s : ChannelState} {wid : WaiterId} {owner : Option OwnerId}
      {gen : Generation}
      (openPhase : s.phase = .open)
      (bufferEmpty : s.buffer = [])
      (ownerLive : s.ownerLiveBool owner = true)
      (fresh : ∀ w ∈ s.waiters, w.id ≠ wid) :
      ChannelStep (.registerReceiver wid owner gen) s
        { s with waiters := s.waiters ++
            [{ id := wid, owner := owner, generation := gen, phase := .parked,
               policy := .strict }] }
  | stopOwner {s : ChannelState} {owner cleanup : OwnerId}
      (fresh : (owner, cleanup) ∉ s.stoppedOwners) :
      ChannelStep (.stopOwner owner cleanup) s
        { s with stoppedOwners := s.stoppedOwners ++ [(owner, cleanup)] }
  | enterLock {s : ChannelState} (free : s.thread.holdingNativeLock = false) :
      ChannelStep .enterLock s
        { s with thread :=
            { s.thread with holdingNativeLock := true,
                            effectTrace := s.thread.effectTrace ++ [.nativeLock] } }
  | exitLock {s : ChannelState} (held : s.thread.holdingNativeLock = true) :
      ChannelStep .exitLock s
        { s with thread :=
            { s.thread with holdingNativeLock := false,
                            effectTrace := s.thread.effectTrace ++ [.nativeLock] } }
  | commitSend {s : ChannelState} {producer : WaiterId} {pid : PayloadId}
      {credit : CreditId} {noticeId : NoticeId} {target : WaiterId}
      (openPhase : s.phase = .open) (capacityOne : s.capacity = 1)
      (space : s.buffer.length < s.capacity)
      (locked : s.thread.holdingNativeLock = true)
      (freshNotice : ∀ n ∈ s.notices, n.noticeId ≠ noticeId)
      (freshPayload : pid ∉ s.committedPayloads)
      (freshCredit : credit ∉ s.pendingCredits ∧ credit ∉ s.consumedCredits)
      (hasParked : ∃ w ∈ s.waiters, w.phase = .parked)
      (targetParked : ∃ w ∈ s.waiters, w.id = target ∧ w.phase = .parked) :
      ChannelStep (.commitSend producer pid credit noticeId target) s
        { s with
          buffer := s.buffer ++ [pid]
          committedPayloads := s.committedPayloads ++ [pid]
          retainedCount := s.retainedCount + 1
          pendingCredits := s.pendingCredits ++ [credit]
          waiters := s.waiters.map
            (fun w => if w.phase = .parked then { w with phase := .taken } else w)
          notices := s.notices ++
            [{ noticeId := noticeId, kind := .wake, payload := some pid,
               waiterIds := s.parkedWaiterIds,
               captured := capturedOfParkedChannel s.waiters,
               status := .detached }] }
  | commitSendNoParked {s : ChannelState} {producer : WaiterId} {pid : PayloadId}
      {credit : CreditId}
      (openPhase : s.phase = .open) (capacityOne : s.capacity = 1)
      (space : s.buffer.length < s.capacity)
      (locked : s.thread.holdingNativeLock = true)
      (freshPayload : pid ∉ s.committedPayloads)
      (freshCredit : credit ∉ s.pendingCredits ∧ credit ∉ s.consumedCredits)
      (noneParked : ∀ w ∈ s.waiters, w.phase ≠ .parked) :
      ChannelStep (.commitSendNoParked producer pid credit) s
        { s with
          buffer := s.buffer ++ [pid]
          committedPayloads := s.committedPayloads ++ [pid]
          retainedCount := s.retainedCount + 1
          pendingCredits := s.pendingCredits ++ [credit] }
  | resolveNotice {s : ChannelState} {nid : NoticeId} {outcome : ResolutionOutcome}
      {cleanup : Option OwnerId}
      (free : s.thread.holdingNativeLock = false)
      (present : ∃ n ∈ s.notices,
        n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached)
      (allowed : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
        n.status = .detached ∧
        ∃ dw ∈ n.captured, s.entryOutstandingAllows dw outcome = true)
      (cleanupOk : s.resolveNoticeCleanupOk nid outcome cleanup) :
      ChannelStep (.resolveNotice nid outcome cleanup) s
        { s with
          notices := s.notices.map fun n =>
            if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached then
              let captured' := s.resolveNoticeEntries n.captured outcome cleanup
              { n with captured := captured',
                       status := if ChannelState.noticeAllDisposed captured'
                         then .delivered outcome else .detached }
            else n
          refusedOwnerWakes :=
            s.refusedOwnerWakes + (match outcome with | .strictRefused => 1 | _ => 0)
          resolutionRoute := s.resolutionRoute ++
            s.notices.flatMap (fun n =>
              if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached then
                n.captured.filterMap (fun dw =>
                  if s.entryOutstandingAllows dw outcome then
                    some (dw.owner, outcome) else none)
              else [])
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
  | resolveEntry {s : ChannelState} {nid : NoticeId} {wid : WaiterId}
      {gen : Generation} {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
      (free : s.thread.holdingNativeLock = false)
      (found : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached ∧
        ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
          dw.resolution.isNone ∧ dw.retired = false)
      (allowed : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
        ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
          s.entryAllowsBool dw outcome = true)
      (cleanupOk : match outcome, cleanup with
        | .strictRefused, some c =>
            ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
              ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
                ∃ owner, dw.owner = some owner ∧ (owner, c) ∈ s.stoppedOwners
        | .strictRefused, none => False
        | _, some _ => False
        | _, none => True) :
      ChannelStep (.resolveEntry nid wid gen outcome cleanup) s
        { s with
          notices := s.notices.map
            (fun n => if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached
              then { n with captured := resolveDetachedEntry n.captured wid gen outcome cleanup }
              else n)
          refusedOwnerWakes :=
            s.refusedOwnerWakes + (match outcome with | .strictRefused => 1 | _ => 0)
          resolutionRoute := s.resolutionRoute ++
            (match s.notices.find? (fun n => n.noticeId = nid) with
             | some n => (n.captured.filterMap fun dw =>
                 if dw.waiterId = wid ∧ dw.generation = gen then
                   some (dw.owner, outcome) else none)
             | none => [])
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
  | retireNotice {s : ChannelState} {nid : NoticeId}
      (free : s.thread.holdingNativeLock = false)
      (present : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
        n.status = .detached)
      (resolved : s.retireReadyBool nid = true) :
      ChannelStep (.retireNotice nid) s
        { s with
          notices := s.notices.map
            (fun n => if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached
              then { n with status := .retired } else n) }
  | wakeWaiter {s : ChannelState} {wid : WaiterId}
      (free : s.thread.holdingNativeLock = false)
      (parked : ∃ w ∈ s.waiters, w.id = wid ∧ (w.phase = .parked ∨ w.phase = .taken))
      (ownerAllowed : ∃ w ∈ s.waiters, w.id = wid ∧
        (match w.owner with
         | none => True
         | some o => o ∉ s.stoppedOwners.map Prod.fst)) :
      ChannelStep (.wakeWaiter wid) s
        { (s.setWaiterPhase wid .taken) with
          resolutionRoute := s.resolutionRoute ++
            (match s.waiters.find? (fun w => w.id = wid) with
             | some w => [(w.owner, .accepted)]
             | none => []),
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
  | cancelWaiter {s : ChannelState} {wid : WaiterId}
      (free : s.thread.holdingNativeLock = false)
      (active : ∃ w ∈ s.waiters,
        w.id = wid ∧ (w.phase = .parked ∨ w.phase = .preparing ∨ w.phase = .taken)) :
      ChannelStep (.cancelWaiter wid) s (s.setWaiterPhase wid .cancelled)
  | cancelRetireEntry {s : ChannelState} {nid : NoticeId} {wid : WaiterId} {gen : Generation}
      (free : s.thread.holdingNativeLock = false)
      (found : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached ∧
        ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
          dw.resolution.isNone ∧ dw.retired = false)
      (cancelled : ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .cancelled)
      (uniqueCapture : ∀ n ∈ s.notices, ∀ dw ∈ n.captured,
        dw.waiterId = wid → dw.generation = gen → dw.resolution.isNone → dw.retired = false →
          n.noticeId = nid) :
      ChannelStep (.cancelRetireEntry nid wid gen) s
        { s with notices := s.notices.map fun n =>
            if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached then
              { n with captured := n.captured.map fun dw =>
                  if dw.waiterId = wid ∧ dw.generation = gen ∧
                      dw.resolution.isNone ∧ dw.retired = false
                  then { dw with retired := true, retireCause := some .cancelled }
                  else dw }
            else n }
  | recheckAndRepark {s : ChannelState} {wid : WaiterId} {gen : Generation}
      (free : s.thread.holdingNativeLock = false)
      (openPhase : s.phase = .open) (emptyBuffer : s.buffer = [])
      (found : ∃ w ∈ s.waiters, w.id = wid ∧ (w.phase = .taken ∨ w.phase = .done) ∧
        w.generation.val < gen.val ∧ gen.val = s.generationCounter + 1 ∧
        (match w.owner with
         | none => True
         | some o => o ∉ s.stoppedOwners.map Prod.fst)) :
      ChannelStep (.recheckAndRepark wid gen) s
        { s with
          waiters := s.waiters.map (fun w =>
            if w.id = wid then { w with phase := .parked, generation := gen } else w)
          generationCounter := gen.val }
  | settleWaiter {s : ChannelState} {nid : NoticeId} {wid : WaiterId} {gen : Generation}
      (free : s.thread.holdingNativeLock = false)
      (captured : ∃ n ∈ s.notices, n.noticeId = nid ∧
        ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
          dw.resolution.isSome = true)
      (current : ∃ w ∈ s.waiters, w.id = wid ∧ w.generation = gen ∧ w.phase = .taken) :
      ChannelStep (.settleWaiter nid wid gen) s (s.setWaiterPhase wid .done)
  | closeChannel {s : ChannelState} {nid : NoticeId}
      (openPhase : s.phase = .open)
      (free : s.thread.holdingNativeLock = false)
      (freshNotice : ∀ n ∈ s.notices, n.noticeId ≠ nid) :
      ChannelStep (.closeChannel nid) s
        { s with
          phase := .closing
          waiters := s.waiters.map
            (fun w => if w.phase = .parked then { w with phase := .taken } else w)
          notices := s.notices ++
            [{ noticeId := nid, kind := .close, payload := none,
               waiterIds := s.parkedWaiterIds,
               captured := capturedOfParkedChannel s.waiters,
               status := .detached }] }
  | registerFreshConsumer {s : ChannelState} {wid : WaiterId} {owner : Option OwnerId}
      {gen : Generation}
      (free : s.thread.holdingNativeLock = false) (openPhase : s.phase = .open)
      (fresh : ∀ w ∈ s.waiters, w.id ≠ wid)
      (ownerLive : s.ownerLiveBool owner = true) :
      ChannelStep (.registerFreshConsumer wid owner gen) s
        { s with waiters := s.waiters ++
            [{ id := wid, owner := owner, generation := gen, phase := .preparing,
               policy := .strict }] }
  | deliverCloseNotice {s : ChannelState} {nid : NoticeId}
      (free : s.thread.holdingNativeLock = false)
      (present : ∃ n ∈ s.notices,
        n.noticeId = nid ∧ n.kind = .close ∧ n.status = .detached) :
      ChannelStep (.deliverCloseNotice nid) s
        { s with
          waiters := s.waiters.map (fun w =>
            match s.notices.find? (fun n => n.noticeId = nid) with
            | some n =>
                if w.id ∈ n.captured.map DetachedWaiter.waiterId then
                  if w.phase = .taken ∨ w.phase = .parked then
                    { w with phase := .closed }
                  else w
                else w
            | none => w)
          notices := s.notices.map
            (fun n => if n.noticeId = nid ∧ n.kind = .close ∧ n.status = .detached
              then { n with status := .retired, captured := retireDetachedEntries n.captured }
              else n)
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
  | takePayload {s : ChannelState} {pid : PayloadId} {wid : WaiterId}
      (free : s.thread.holdingNativeLock = false)
      (openOrClosing : s.phase = .open ∨ s.phase = .closing)
      (inBuffer : pid ∈ s.buffer)
      (bufferSingleton : s.buffer.length = 1)
      (takenWaiter : ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .taken)
      (creditPending : s.pendingCredits ≠ [])
      (creditSingleton : s.pendingCredits.length = 1)
      (authority : s.RunnableAttempt wid) :
      ChannelStep (.takePayload pid wid) s
        { s with
          buffer := s.buffer.filter (fun p => decide (p ≠ pid))
          deliveredPayloads := s.deliveredPayloads ++ [(pid, wid)]
          pendingCredits := []
          consumedCredits := s.consumedCredits ++ s.pendingCredits
          waiters := s.waiters.map
            (fun w => if w.id = wid then { w with phase := .done } else w) }
  | takeFreshPayload {s : ChannelState} {pid : PayloadId} {wid : WaiterId}
      (free : s.thread.holdingNativeLock = false)
      (openOrClosing : s.phase = .open ∨ s.phase = .closing)
      (inBuffer : pid ∈ s.buffer) (bufferSingleton : s.buffer.length = 1)
      (creditPending : s.pendingCredits ≠ []) (creditSingleton : s.pendingCredits.length = 1)
      (freshAuth : s.FreshAccess wid) :
      ChannelStep (.takeFreshPayload pid wid) s
        { s with
          buffer := s.buffer.filter (fun p => decide (p ≠ pid))
          deliveredPayloads := s.deliveredPayloads ++ [(pid, wid)]
          pendingCredits := []
          consumedCredits := s.consumedCredits ++ s.pendingCredits
          waiters := s.waiters.map fun w =>
            if w.id = wid then { w with phase := .done } else w }
  | settleClose {s : ChannelState}
      (closing : s.phase = .closing) (empty : s.buffer = [])
      (noPendingCredits : s.pendingCredits = [])
      (noDetached : ∀ n ∈ s.notices, n.status ≠ .detached)
      (entriesDisposed : s.noticeEntriesDisposed)
      (noPendingWaiter : ∀ w ∈ s.waiters,
        w.phase ≠ .parked ∧ w.phase ≠ .preparing ∧ w.phase ≠ .taken) :
      ChannelStep .settleClose s { s with phase := .closed, closed := true }

/-- Computable guarded channel transition used for concrete traces and fixtures. Each branch
mirrors the corresponding `ChannelStep` constructor. -/
def channelApply? (op : ChannelOp) (s : ChannelState) : Option ChannelState :=
  match op with
  | .registerReceiver wid owner gen =>
      if _ : s.phase = .open ∧ s.buffer = [] ∧ s.ownerLiveBool owner = true ∧
          (∀ w ∈ s.waiters, w.id ≠ wid) then
        some { s with waiters := s.waiters ++
          [{ id := wid, owner := owner, generation := gen, phase := .parked,
             policy := .strict }] }
      else none
  | .stopOwner owner cleanup =>
      if _ : (owner, cleanup) ∉ s.stoppedOwners then
        some { s with stoppedOwners := s.stoppedOwners ++ [(owner, cleanup)] }
      else none
  | .enterLock =>
      if _ : s.thread.holdingNativeLock = false then
        some { s with thread :=
          { s.thread with holdingNativeLock := true,
                          effectTrace := s.thread.effectTrace ++ [.nativeLock] } }
      else none
  | .exitLock =>
      if _ : s.thread.holdingNativeLock = true then
        some { s with thread :=
          { s.thread with holdingNativeLock := false,
                          effectTrace := s.thread.effectTrace ++ [.nativeLock] } }
      else none
  | .commitSend producer pid credit noticeId target =>
      if _ : s.phase = .open ∧ s.capacity = 1 ∧ s.buffer.length < s.capacity ∧
          s.thread.holdingNativeLock = true ∧
          (∀ n ∈ s.notices, n.noticeId ≠ noticeId) ∧
          pid ∉ s.committedPayloads ∧
          (credit ∉ s.pendingCredits ∧ credit ∉ s.consumedCredits) ∧
          (∃ w ∈ s.waiters, w.phase = .parked) ∧
          (∃ w ∈ s.waiters, w.id = target ∧ w.phase = .parked) then
        some { s with
          buffer := s.buffer ++ [pid]
          committedPayloads := s.committedPayloads ++ [pid]
          retainedCount := s.retainedCount + 1
          pendingCredits := s.pendingCredits ++ [credit]
          waiters := s.waiters.map
            (fun w => if w.phase = .parked then { w with phase := .taken } else w)
          notices := s.notices ++
            [{ noticeId := noticeId, kind := .wake, payload := some pid,
               waiterIds := s.parkedWaiterIds,
               captured := capturedOfParkedChannel s.waiters,
               status := .detached }] }
      else none
  | .commitSendNoParked producer pid credit =>
      if _ : s.phase = .open ∧ s.capacity = 1 ∧ s.buffer.length < s.capacity ∧
          s.thread.holdingNativeLock = true ∧
          pid ∉ s.committedPayloads ∧
          (credit ∉ s.pendingCredits ∧ credit ∉ s.consumedCredits) ∧
          (∀ w ∈ s.waiters, w.phase ≠ .parked) then
        some { s with
          buffer := s.buffer ++ [pid]
          committedPayloads := s.committedPayloads ++ [pid]
          retainedCount := s.retainedCount + 1
          pendingCredits := s.pendingCredits ++ [credit] }
      else none
  | .resolveNotice nid outcome cleanup =>
      if _ : s.thread.holdingNativeLock = false ∧
          (∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached) ∧
          (∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached ∧
            ∃ dw ∈ n.captured, s.entryOutstandingAllows dw outcome = true) ∧
          s.resolveNoticeCleanupBool nid outcome cleanup = true then
        some { s with
          notices := s.notices.map fun n =>
            if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached then
              let captured' := s.resolveNoticeEntries n.captured outcome cleanup
              { n with captured := captured',
                       status := if ChannelState.noticeAllDisposed captured'
                         then .delivered outcome else .detached }
            else n
          refusedOwnerWakes :=
            s.refusedOwnerWakes + (match outcome with | .strictRefused => 1 | _ => 0)
          resolutionRoute := s.resolutionRoute ++
            s.notices.flatMap (fun n =>
              if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached then
                n.captured.filterMap (fun dw =>
                  if s.entryOutstandingAllows dw outcome then
                    some (dw.owner, outcome) else none)
              else [])
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
      else none
  | .resolveEntry nid wid gen outcome cleanup =>
      if _ : s.thread.holdingNativeLock = false ∧
          s.resolveEntryFoundBool nid wid gen = true ∧
          s.resolveEntryAllowedBool nid wid gen outcome = true ∧
          s.resolveEntryCleanupBool nid wid gen outcome cleanup = true then
        some { s with
          notices := s.notices.map
            (fun n => if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached
              then { n with captured := resolveDetachedEntry n.captured wid gen outcome cleanup }
              else n)
          refusedOwnerWakes :=
            s.refusedOwnerWakes + (match outcome with | .strictRefused => 1 | _ => 0)
          resolutionRoute := s.resolutionRoute ++
            (match s.notices.find? (fun n => n.noticeId = nid) with
             | some n => (n.captured.filterMap fun dw =>
                 if dw.waiterId = wid ∧ dw.generation = gen then
                   some (dw.owner, outcome) else none)
             | none => [])
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
      else none
  | .retireNotice nid =>
      if _ : s.thread.holdingNativeLock = false ∧
          (∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached) ∧
          s.retireReadyBool nid = true then
        some { s with
          notices := s.notices.map
            (fun n => if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached
              then { n with status := .retired } else n) }
      else none
  | .wakeWaiter wid =>
      if _ : s.thread.holdingNativeLock = false ∧
          s.wakeParkedBool wid = true ∧ s.wakeOwnerAllowedBool wid = true then
        some { (s.setWaiterPhase wid .taken) with
          resolutionRoute := s.resolutionRoute ++
            (match s.waiters.find? (fun w => w.id = wid) with
             | some w => [(w.owner, .accepted)]
             | none => []),
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
      else none
  | .cancelWaiter wid =>
      if _ : s.thread.holdingNativeLock = false ∧
          (∃ w ∈ s.waiters,
            w.id = wid ∧ (w.phase = .parked ∨ w.phase = .preparing ∨ w.phase = .taken)) then
        some (s.setWaiterPhase wid .cancelled)
      else none
  | .cancelRetireEntry nid wid gen =>
      if _ : s.thread.holdingNativeLock = false ∧
          (∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached ∧
            ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
              dw.resolution.isNone ∧ dw.retired = false) ∧
          (∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .cancelled) ∧
          (∀ n ∈ s.notices, ∀ dw ∈ n.captured,
            dw.waiterId = wid → dw.generation = gen → dw.resolution.isNone →
              dw.retired = false → n.noticeId = nid) then
        some { s with notices := s.notices.map fun n =>
            if n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached then
              { n with captured := n.captured.map fun dw =>
                  if dw.waiterId = wid ∧ dw.generation = gen ∧
                      dw.resolution.isNone ∧ dw.retired = false
                  then { dw with retired := true, retireCause := some .cancelled }
                  else dw }
            else n }
      else none
  | .recheckAndRepark wid gen =>
      if _ : s.thread.holdingNativeLock = false ∧ s.phase = .open ∧ s.buffer = [] ∧
          s.recheckFoundBool wid gen = true then
        some { s with
          waiters := s.waiters.map (fun w =>
            if w.id = wid then { w with phase := .parked, generation := gen } else w)
          generationCounter := gen.val }
      else none
  | .settleWaiter nid wid gen =>
      if _ : s.thread.holdingNativeLock = false ∧
          (∃ n ∈ s.notices, n.noticeId = nid ∧
            ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
              dw.resolution.isSome = true) ∧
          (∃ w ∈ s.waiters, w.id = wid ∧ w.generation = gen ∧ w.phase = .taken) then
        some (s.setWaiterPhase wid .done)
      else none
  | .closeChannel nid =>
      if _ : s.phase = .open ∧ s.thread.holdingNativeLock = false ∧
          (∀ n ∈ s.notices, n.noticeId ≠ nid) then
        some { s with
          phase := .closing
          waiters := s.waiters.map
            (fun w => if w.phase = .parked then { w with phase := .taken } else w)
          notices := s.notices ++
            [{ noticeId := nid, kind := .close, payload := none,
               waiterIds := s.parkedWaiterIds,
               captured := capturedOfParkedChannel s.waiters,
               status := .detached }] }
      else none
  | .registerFreshConsumer wid owner gen =>
      if _ : s.thread.holdingNativeLock = false ∧ s.phase = .open ∧
          (∀ w ∈ s.waiters, w.id ≠ wid) ∧ s.ownerLiveBool owner = true then
        some { s with waiters := s.waiters ++
            [{ id := wid, owner := owner, generation := gen, phase := .preparing,
               policy := .strict }] }
      else none
  | .deliverCloseNotice nid =>
      if _ : s.thread.holdingNativeLock = false ∧
          (∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .close ∧ n.status = .detached) then
        some { s with
          waiters := s.waiters.map (fun w =>
            match s.notices.find? (fun n => n.noticeId = nid) with
            | some n =>
                if w.id ∈ n.captured.map DetachedWaiter.waiterId then
                  if w.phase = .taken ∨ w.phase = .parked then
                    { w with phase := .closed }
                  else w
                else w
            | none => w)
          notices := s.notices.map
            (fun n => if n.noticeId = nid ∧ n.kind = .close ∧ n.status = .detached
              then { n with status := .retired, captured := retireDetachedEntries n.captured }
              else n)
          thread :=
            { s.thread with leanCalls := s.thread.leanCalls + 1,
                            wakeResolutions := s.thread.wakeResolutions + 1,
                            effectTrace := s.thread.effectTrace ++ [.wakeResolve] } }
      else none
  | .takePayload pid wid =>
      if _ : s.thread.holdingNativeLock = false ∧
          (s.phase = .open ∨ s.phase = .closing) ∧
          pid ∈ s.buffer ∧ s.buffer.length = 1 ∧
          (∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .taken) ∧
          s.pendingCredits ≠ [] ∧ s.pendingCredits.length = 1 ∧
          s.runnableAttemptBool wid = true then
        some { s with
          buffer := s.buffer.filter (fun p => decide (p ≠ pid))
          deliveredPayloads := s.deliveredPayloads ++ [(pid, wid)]
          pendingCredits := []
          consumedCredits := s.consumedCredits ++ s.pendingCredits
          waiters := s.waiters.map
            (fun w => if w.id = wid then { w with phase := .done } else w) }
      else none
  | .takeFreshPayload pid wid =>
      if _ : s.thread.holdingNativeLock = false ∧
          (s.phase = .open ∨ s.phase = .closing) ∧
          pid ∈ s.buffer ∧ s.buffer.length = 1 ∧
          s.pendingCredits ≠ [] ∧ s.pendingCredits.length = 1 ∧
          s.freshAccessBool wid = true then
        some { s with
          buffer := s.buffer.filter (fun p => decide (p ≠ pid))
          deliveredPayloads := s.deliveredPayloads ++ [(pid, wid)]
          pendingCredits := []
          consumedCredits := s.consumedCredits ++ s.pendingCredits
          waiters := s.waiters.map fun w =>
            if w.id = wid then { w with phase := .done } else w }
      else none
  | .settleClose =>
      if _ : s.phase = .closing ∧ s.buffer = [] ∧ s.pendingCredits = [] ∧
          (∀ n ∈ s.notices, n.status ≠ .detached) ∧ s.noticeEntriesDisposed ∧
          (∀ w ∈ s.waiters,
            w.phase ≠ .parked ∧ w.phase ≠ .preparing ∧ w.phase ≠ .taken) then
        some { s with phase := .closed, closed := true }
      else none

private theorem strictCleanupEntry_iff (allows : Bool) (o : Option OwnerId)
    (c : OwnerId) (stopped : List (OwnerId × OwnerId)) :
    (!allows || (match o with
                 | none => false
                 | some owner => decide ((owner, c) ∈ stopped))) = true ↔
      (allows = true → ∃ owner, o = some owner ∧ (owner, c) ∈ stopped) := by
  cases allows with
  | false => simp
  | true =>
      cases o with
      | none => simp
      | some owner => simp [decide_eq_true_eq]

private theorem resolveNoticeCleanupBool_iff {s : ChannelState} {nid : NoticeId}
    {outcome : ResolutionOutcome} {cleanup : Option OwnerId} :
    s.resolveNoticeCleanupBool nid outcome cleanup = true ↔
      s.resolveNoticeCleanupOk nid outcome cleanup := by
  cases outcome with
  | accepted =>
      cases cleanup with
      | none => simp [ChannelState.resolveNoticeCleanupBool, ChannelState.resolveNoticeCleanupOk]
      | some c => simp [ChannelState.resolveNoticeCleanupBool, ChannelState.resolveNoticeCleanupOk]
  | fallback =>
      cases cleanup with
      | none => simp [ChannelState.resolveNoticeCleanupBool, ChannelState.resolveNoticeCleanupOk]
      | some c => simp [ChannelState.resolveNoticeCleanupBool, ChannelState.resolveNoticeCleanupOk]
  | strictRefused =>
      cases cleanup with
      | none => simp [ChannelState.resolveNoticeCleanupBool, ChannelState.resolveNoticeCleanupOk]
      | some c =>
          unfold ChannelState.resolveNoticeCleanupBool ChannelState.resolveNoticeCleanupOk
          rw [List.any_eq_true]
          constructor
          · rintro ⟨n, hn, hb⟩
            rw [Bool.and_eq_true] at hb
            rcases hb with ⟨hdec, hall⟩
            have hP : n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached := by
              simpa using hdec
            refine ⟨n, hn, hP.1, hP.2.1, hP.2.2, ?_⟩
            intro dw hdw
            have hb2 := List.all_eq_true.mp hall dw hdw
            exact (strictCleanupEntry_iff (s.entryOutstandingAllows dw .strictRefused)
              dw.owner c s.stoppedOwners).mp hb2
          · rintro ⟨n, hn, hnt, hnk, hns, hall⟩
            refine ⟨n, hn, ?_⟩
            rw [Bool.and_eq_true]
            refine ⟨?_, ?_⟩
            · simp [hnt, hnk, hns]
            · exact List.all_eq_true.mpr (fun dw hdw =>
                (strictCleanupEntry_iff (s.entryOutstandingAllows dw .strictRefused)
                  dw.owner c s.stoppedOwners).mpr (hall dw hdw))

private theorem captured_all_disposed_iff {dws : List DetachedWaiter} :
    dws.all (fun dw => dw.resolution.isSome || dw.retired) = true ↔
      ∀ dw ∈ dws, dw.resolution.isSome = true ∨ dw.retired = true := by
  rw [List.all_eq_true]
  constructor
  · intro h dw hdw
    simpa [Bool.or_eq_true] using h dw hdw
  · intro h dw hdw
    simpa [Bool.or_eq_true] using h dw hdw

private theorem retireDetachedEntries_disposed {dws : List DetachedWaiter}
    {cause : RetireCause} :
    ∀ dw ∈ retireDetachedEntries dws cause,
      dw.resolution.isSome = true ∨ dw.retired = true := by
  intro dw hdw
  unfold retireDetachedEntries at hdw
  rw [List.mem_map] at hdw
  rcases hdw with ⟨dw0, hdw0, rfl⟩
  by_cases h : dw0.resolution.isNone
  · simp [h]
  · have hsome : dw0.resolution.isSome = true := by
      cases hres : dw0.resolution with
      | none => exact absurd (by rw [hres]; rfl) h
      | some _ => simp
    simp [h, hsome]

private theorem noticeEntriesDisposed_append {l : List ChannelNotice} {n : ChannelNotice}
    (h : ∀ m ∈ l, m.status ≠ .detached →
      ∀ dw ∈ m.captured, dw.resolution.isSome = true ∨ dw.retired = true)
    (hnd : n.status = .detached) :
    ∀ m ∈ l ++ [n], m.status ≠ .detached →
      ∀ dw ∈ m.captured, dw.resolution.isSome = true ∨ dw.retired = true := by
  intro m hm hmn dw hdw
  rcases List.mem_append.mp hm with hml | hmn'
  · exact h m hml hmn dw hdw
  · simp at hmn'
    subst hmn'
    exact absurd hnd hmn

private theorem noticeEntriesDisposed_of_notices_eq {s t : ChannelState}
    (h : s.noticeEntriesDisposed) (hn : t.notices = s.notices) :
    t.noticeEntriesDisposed := by
  intro n hm hnd
  rw [hn] at hm
  exact h n hm hnd

private theorem find?_map_of_nodup_ids (f : ChannelNotice → ChannelNotice)
    (hf : ∀ n, (f n).noticeId = n.noticeId)
    {l : List ChannelNotice} (hnd : (l.map ChannelNotice.noticeId).Nodup)
    {n : ChannelNotice} (hn : n ∈ l) :
    (l.map f).find? (fun m => m.noticeId = n.noticeId) = some (f n) := by
  induction l with
  | nil => cases hn
  | cons x xs ih =>
      rw [List.map_cons, List.nodup_cons] at hnd
      rcases hnd with ⟨hnot, hrest⟩
      rw [List.mem_cons] at hn
      simp only [List.map_cons]
      rw [List.find?_cons]
      rcases hn with rfl | hx
      · have hdec : decide ((f n).noticeId = n.noticeId) = true := by
          rw [hf n]
          simp
        rw [hdec]
      · have hxne : (f x).noticeId ≠ n.noticeId := by
          intro heq
          rw [hf x] at heq
          apply hnot
          exact List.mem_map.mpr ⟨n, hx, heq.symm⟩
        have hdec : decide ((f x).noticeId = n.noticeId) = false := by
          simp [hxne]
        rw [hdec]
        exact ih hrest hx

theorem channelApply?_sound {op : ChannelOp} {s t : ChannelState}
    (h : channelApply? op s = some t) : ChannelStep op s t := by
  cases op with
  | registerReceiver wid owner gen =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.registerReceiver hg.1 hg.2.1 hg.2.2.1 hg.2.2.2
      · cases h
  | stopOwner owner cleanup =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.stopOwner hg
      · cases h
  | enterLock =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.enterLock hg
      · cases h
  | exitLock =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.exitLock hg
      · cases h
  | commitSend producer pid credit noticeId target =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.commitSend hg.1 hg.2.1 hg.2.2.1 hg.2.2.2.1 hg.2.2.2.2.1
          hg.2.2.2.2.2.1 hg.2.2.2.2.2.2.1 hg.2.2.2.2.2.2.2.1 hg.2.2.2.2.2.2.2.2
      · cases h
  | commitSendNoParked producer pid credit =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.commitSendNoParked hg.1 hg.2.1 hg.2.2.1 hg.2.2.2.1
          hg.2.2.2.2.1 hg.2.2.2.2.2.1 hg.2.2.2.2.2.2
      · cases h
  | resolveNotice nid outcome cleanup =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        have hcleanup : s.resolveNoticeCleanupOk nid outcome cleanup :=
          resolveNoticeCleanupBool_iff.mp hg.2.2.2
        cases outcome with
        | strictRefused =>
            exact ChannelStep.resolveNotice hg.1 hg.2.1 hg.2.2.1 hcleanup
        | accepted =>
            exact ChannelStep.resolveNotice hg.1 hg.2.1 hg.2.2.1 hcleanup
        | fallback =>
            exact ChannelStep.resolveNotice hg.1 hg.2.1 hg.2.2.1 hcleanup
      · cases h
  | resolveEntry nid wid gen outcome cleanup =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        have hfound := hg.2.1
        have hallowed := hg.2.2.1
        have hcleanup := hg.2.2.2
        simp only [ChannelState.resolveEntryFoundBool, List.any_eq_true, Bool.and_eq_true,
          decide_eq_true_eq] at hfound
        simp only [ChannelState.resolveEntryAllowedBool, List.any_eq_true, Bool.and_eq_true,
          decide_eq_true_eq] at hallowed
        have hfound' : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
            n.status = .detached ∧ ∃ dw ∈ n.captured, dw.waiterId = wid ∧
              dw.generation = gen ∧ dw.resolution.isNone ∧ dw.retired = false := by
          rcases hfound with ⟨n, hn, hnc, dw, hdw, hd⟩
          exact ⟨n, hn, hnc.1, hnc.2.1, hnc.2.2, dw, hdw, hd.1, hd.2.1,
            hd.2.2.1, hd.2.2.2⟩
        have hallowed' : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
            ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
              s.entryAllowsBool dw outcome = true := by
          rcases hallowed with ⟨n, hn, hnc, dw, hdw, hd⟩
          exact ⟨n, hn, hnc.1, hnc.2, dw, hdw, hd.1.1, hd.1.2, hd.2⟩
        cases outcome with
        | strictRefused =>
            cases cleanup with
            | none => simp [ChannelState.resolveEntryCleanupBool] at hcleanup
            | some c =>
                simp only [ChannelState.resolveEntryCleanupBool, List.any_eq_true,
                  Bool.and_eq_true, decide_eq_true_eq] at hcleanup
                rcases hcleanup with ⟨n, hn, hnc, dw, hdw, hd⟩
                have hclean : ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
                    ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
                      ∃ owner, dw.owner = some owner ∧ (owner, c) ∈ s.stoppedOwners := by
                  refine ⟨n, hn, hnc.1, hnc.2, dw, hdw, hd.1.1, hd.1.2, ?_⟩
                  have hd2 := hd.2
                  cases how : dw.owner with
                  | none => simp [how] at hd2
                  | some owner =>
                      refine ⟨owner, rfl, ?_⟩
                      simp [how, decide_eq_true_eq] at hd2
                      exact hd2
                exact ChannelStep.resolveEntry hg.1 hfound' hallowed' hclean
        | accepted =>
            cases cleanup with
            | none => exact ChannelStep.resolveEntry hg.1 hfound' hallowed' trivial
            | some c => simp [ChannelState.resolveEntryCleanupBool] at hcleanup
        | fallback =>
            cases cleanup with
            | none => exact ChannelStep.resolveEntry hg.1 hfound' hallowed' trivial
            | some c => simp [ChannelState.resolveEntryCleanupBool] at hcleanup
      · cases h
  | retireNotice nid =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.retireNotice hg.1 hg.2.1 hg.2.2
      · cases h
  | wakeWaiter wid =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        have hp := hg.2.1
        have ho := hg.2.2
        simp only [ChannelState.wakeParkedBool, List.any_eq_true, decide_eq_true_eq] at hp
        simp only [ChannelState.wakeOwnerAllowedBool, List.any_eq_true, Bool.and_eq_true,
          decide_eq_true_eq] at ho
        apply ChannelStep.wakeWaiter hg.1
        · exact hp
        · rcases ho with ⟨w, hw, hwidt, hown⟩
          refine ⟨w, hw, hwidt, ?_⟩
          cases hwo : w.owner with
          | none => simp
          | some o =>
              simp [hwo] at hown ⊢
              exact hown
      · cases h
  | cancelWaiter wid =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.cancelWaiter hg.1 hg.2
      · cases h
  | cancelRetireEntry nid wid gen =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.cancelRetireEntry hg.1 hg.2.1 hg.2.2.1 hg.2.2.2
      · cases h
  | recheckAndRepark wid gen =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        have hf := hg.2.2.2
        simp only [ChannelState.recheckFoundBool, List.any_eq_true, Bool.and_eq_true,
          decide_eq_true_eq] at hf
        rcases hf with ⟨w, hw, hwc, hown⟩
        apply ChannelStep.recheckAndRepark hg.1 hg.2.1 hg.2.2.1
        refine ⟨w, hw, hwc.1, hwc.2.1, hwc.2.2.1, hwc.2.2.2, ?_⟩
        cases hwo : w.owner with
        | none => simp
        | some o =>
            simp [hwo] at hown ⊢
            exact hown
      · cases h
  | settleWaiter nid wid gen =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.settleWaiter hg.1 hg.2.1 hg.2.2
      · cases h
  | closeChannel nid =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.closeChannel hg.1 hg.2.1 hg.2.2
      · cases h
  | deliverCloseNotice nid =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.deliverCloseNotice hg.1 hg.2
      · cases h
  | registerFreshConsumer wid owner gen =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.registerFreshConsumer hg.1 hg.2.1 hg.2.2.1 hg.2.2.2
      · cases h
  | takePayload pid wid =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.takePayload hg.1 hg.2.1 hg.2.2.1 hg.2.2.2.1
          hg.2.2.2.2.1 hg.2.2.2.2.2.1 hg.2.2.2.2.2.2.1 hg.2.2.2.2.2.2.2
      · cases h
  | takeFreshPayload pid wid =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.takeFreshPayload hg.1 hg.2.1 hg.2.2.1 hg.2.2.2.1
          hg.2.2.2.2.1 hg.2.2.2.2.2.1 hg.2.2.2.2.2.2
      · cases h
  | settleClose =>
      simp only [channelApply?] at h
      split at h
      · rename_i hg
        injection h with ht
        subst ht
        exact ChannelStep.settleClose hg.1 hg.2.1 hg.2.2.1 hg.2.2.2.1
          hg.2.2.2.2.1 hg.2.2.2.2.2
      · cases h

theorem channelApply?_complete {op : ChannelOp} {s t : ChannelState}
    (h : ChannelStep op s t) : channelApply? op s = some t := by
  cases h with
  | @registerReceiver s wid owner gen openPhase bufferEmpty ownerLive fresh =>
      simp only [channelApply?]
      rw [dif_pos ⟨openPhase, bufferEmpty, ownerLive, fresh⟩] <;> rfl
  | @stopOwner s owner cleanup fresh =>
      simp only [channelApply?]
      rw [dif_pos fresh] <;> rfl
  | @enterLock s free =>
      simp only [channelApply?]
      rw [dif_pos free] <;> rfl
  | @exitLock s held =>
      simp only [channelApply?]
      rw [dif_pos held] <;> rfl
  | @commitSend s producer pid credit noticeId target openPhase capacityOne space locked
      freshNotice freshPayload freshCredit hasParked targetParked =>
      simp only [channelApply?]
      rw [dif_pos ⟨openPhase, capacityOne, space, locked, freshNotice, freshPayload,
        freshCredit, hasParked, targetParked⟩] <;> rfl <;> rfl
  | @commitSendNoParked s producer pid credit openPhase capacityOne space locked freshPayload
      freshCredit noneParked =>
      simp only [channelApply?]
      rw [dif_pos ⟨openPhase, capacityOne, space, locked, freshPayload, freshCredit,
        noneParked⟩] <;> rfl <;> rfl
  | @resolveNotice s nid outcome cleanup free present allowed cleanupOk =>
      simp only [channelApply?]
      have hcb : s.resolveNoticeCleanupBool nid outcome cleanup = true :=
        resolveNoticeCleanupBool_iff.mpr cleanupOk
      rw [dif_pos ⟨free, present, allowed, hcb⟩]
      cases outcome <;> rfl
  | @resolveEntry s nid wid gen outcome cleanup free found allowed cleanupOk =>
      simp only [channelApply?]
      have hf : s.resolveEntryFoundBool nid wid gen = true := by
        unfold ChannelState.resolveEntryFoundBool
        simp only [List.any_eq_true, Bool.and_eq_true, decide_eq_true_eq]
        rcases found with ⟨n, hn, hnt, hnk, hns, dw, hdw, hwid, hgen, hnone, hret⟩
        exact ⟨n, hn, ⟨⟨hnt, hnk, hns⟩, ⟨dw, hdw,
          by simp [hwid, hgen, hnone, hret]⟩⟩⟩
      have ha : s.resolveEntryAllowedBool nid wid gen outcome = true := by
        unfold ChannelState.resolveEntryAllowedBool
        simp only [List.any_eq_true, Bool.and_eq_true, decide_eq_true_eq]
        rcases allowed with ⟨n, hn, hnt, hnk, dw, hdw, hwid, hgen, hall⟩
        exact ⟨n, hn, ⟨⟨hnt, hnk⟩, ⟨dw, hdw,
          by simp [hwid, hgen, hall]⟩⟩⟩
      have hc : s.resolveEntryCleanupBool nid wid gen outcome cleanup = true := by
        cases outcome with
        | strictRefused =>
            cases cleanup with
            | none => exact absurd cleanupOk (by simp)
            | some c =>
                unfold ChannelState.resolveEntryCleanupBool
                simp only [List.any_eq_true, Bool.and_eq_true, decide_eq_true_eq]
                rcases cleanupOk with ⟨n, hn, hnt, hnk, dw, hdw, hwid, hgen, owner, hown, hstop⟩
                refine ⟨n, hn, ⟨⟨hnt, hnk⟩, ⟨dw, hdw, ?_⟩⟩⟩
                have hown' : dw.owner = some owner := hown
                simp [hwid, hgen, hown', hstop]
        | accepted =>
            cases cleanup with
            | none => rfl
            | some c => exact False.elim cleanupOk
        | fallback =>
            cases cleanup with
            | none => rfl
            | some c => exact False.elim cleanupOk
      rw [dif_pos ⟨free, hf, ha, hc⟩]
      cases outcome <;> rfl
  | @retireNotice s nid free present resolved =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, present, resolved⟩] <;> rfl
  | @wakeWaiter s wid free parked ownerAllowed =>
      simp only [channelApply?]
      have hp : s.wakeParkedBool wid = true := by
        unfold ChannelState.wakeParkedBool
        rw [List.any_eq_true]
        rcases parked with ⟨w, hw, hid, hph⟩
        exact ⟨w, hw, by simp [hid, hph]⟩
      have ho : s.wakeOwnerAllowedBool wid = true := by
        unfold ChannelState.wakeOwnerAllowedBool
        simp only [List.any_eq_true, Bool.and_eq_true, decide_eq_true_eq]
        rcases ownerAllowed with ⟨w, hw, hid, hall⟩
        refine ⟨w, hw, ⟨hid, ?_⟩⟩
        cases hwown : w.owner with
        | none => simp
        | some o =>
            simp [hwown] at hall ⊢
            exact hall
      rw [dif_pos ⟨free, hp, ho⟩] <;> rfl
  | @cancelWaiter s wid free active =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, active⟩] <;> rfl
  | @cancelRetireEntry s nid wid gen free found cancelled uniqueCapture =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, found, cancelled, uniqueCapture⟩] <;> rfl
  | @recheckAndRepark s wid gen free openPhase emptyBuffer found =>
      simp only [channelApply?]
      have hf : s.recheckFoundBool wid gen = true := by
        unfold ChannelState.recheckFoundBool
        simp only [List.any_eq_true, Bool.and_eq_true, decide_eq_true_eq]
        rcases found with ⟨w, hw, hid, hph, hgen, hnext, hown⟩
        refine ⟨w, hw, ⟨⟨hid, hph, hgen, hnext⟩, ?_⟩⟩
        cases hwown : w.owner with
        | none => simp
        | some o =>
            simp [hwown] at hown ⊢
            exact hown
      rw [dif_pos ⟨free, openPhase, emptyBuffer, hf⟩] <;> rfl
  | @settleWaiter s nid wid gen free captured current =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, captured, current⟩] <;> rfl
  | @closeChannel s nid openPhase free freshNotice =>
      simp only [channelApply?]
      rw [dif_pos ⟨openPhase, free, freshNotice⟩] <;> rfl
  | @registerFreshConsumer s wid owner gen free openPhase fresh ownerLive =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, openPhase, fresh, ownerLive⟩] <;> rfl
  | @deliverCloseNotice s nid free present =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, present⟩] <;> rfl
  | @takePayload s pid wid free openOrClosing inBuffer bufferSingleton takenWaiter
      creditPending creditSingleton authority =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, openOrClosing, inBuffer, bufferSingleton, takenWaiter,
        creditPending, creditSingleton, authority⟩] <;> rfl <;> rfl
  | @takeFreshPayload s pid wid free openOrClosing inBuffer bufferSingleton creditPending
      creditSingleton freshAuth =>
      simp only [channelApply?]
      rw [dif_pos ⟨free, openOrClosing, inBuffer, bufferSingleton, creditPending,
        creditSingleton, freshAuth⟩] <;> rfl
  | @settleClose s closing empty noPendingCredits noDetached entriesDisposed noPendingWaiter =>
      simp only [channelApply?]
      rw [dif_pos ⟨closing, empty, noPendingCredits, noDetached, entriesDisposed,
        noPendingWaiter⟩] <;> rfl

inductive ChannelReachable : ChannelState → Prop where
  | init : ChannelReachable channelInitial
  | step {op : ChannelOp} {s t : ChannelState} :
      ChannelReachable s → ChannelStep op s t → ChannelReachable t

/-- Channel conservation: committed payload identity is unique, pending and consumed credits
partition committed payloads one-for-one, and the buffer/delivery split accounts for every
committed payload and retained count. -/
structure ChannelInv (s : ChannelState) : Prop where
  committed_nodup : s.committedPayloads.Nodup
  pending_nodup : s.pendingCredits.Nodup
  consumed_nodup : s.consumedCredits.Nodup
  pending_consumed_disjoint : ∀ c ∈ s.pendingCredits, c ∉ s.consumedCredits
  buffer_delivered_partition :
    s.committedPayloads.Perm (s.buffer ++ s.deliveredPayloads.map Prod.fst)
  retained_count_eq : s.retainedCount = s.committedPayloads.length
  credit_conservation :
    s.pendingCredits.length + s.consumedCredits.length = s.committedPayloads.length
  notice_entries_disposed : s.noticeEntriesDisposed

theorem channelInitial_inv : ChannelInv channelInitial := by
  refine ⟨by decide, by decide, by decide, by decide, by decide, by decide, by decide, ?_⟩
  intro n hn
  simp [channelInitial] at hn

private theorem channel_lists_inv_of_notice {s t : ChannelState} (h : ChannelInv s)
    (hc : t.committedPayloads = s.committedPayloads)
    (hp : t.pendingCredits = s.pendingCredits)
    (hu : t.consumedCredits = s.consumedCredits)
    (hb : t.buffer = s.buffer)
    (hd : t.deliveredPayloads = s.deliveredPayloads)
    (hr : t.retainedCount = s.retainedCount)
    (hnotice : t.noticeEntriesDisposed) : ChannelInv t := by
  have hc' : t.committedPayloads.Nodup := hc ▸ h.committed_nodup
  have hp' : t.pendingCredits.Nodup := hp ▸ h.pending_nodup
  have hu' : t.consumedCredits.Nodup := hu ▸ h.consumed_nodup
  refine ⟨hc', hp', hu', ?_, ?_, ?_, ?_, hnotice⟩
  · intro c hcm
    rw [hp] at hcm
    rw [hu]
    exact h.pending_consumed_disjoint c hcm
  · rw [hc, hb, hd]
    exact h.buffer_delivered_partition
  · rw [hr, hc]
    exact h.retained_count_eq
  · rw [hp, hu, hc]
    exact h.credit_conservation

private theorem channel_unchanged_lists_inv {s t : ChannelState} (h : ChannelInv s)
    (hc : t.committedPayloads = s.committedPayloads)
    (hp : t.pendingCredits = s.pendingCredits)
    (hu : t.consumedCredits = s.consumedCredits)
    (hb : t.buffer = s.buffer)
    (hd : t.deliveredPayloads = s.deliveredPayloads)
    (hr : t.retainedCount = s.retainedCount)
    (hn : t.notices = s.notices) : ChannelInv t :=
  channel_lists_inv_of_notice h hc hp hu hb hd hr
    (noticeEntriesDisposed_of_notices_eq h.notice_entries_disposed hn)

theorem channel_step_inv {op : ChannelOp} {s t : ChannelState}
    (st : ChannelStep op s t) (hinv : ChannelInv s) : ChannelInv t := by
  cases st with
  | registerReceiver _ _ _ _ => exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | stopOwner _ => exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | enterLock _ => exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | exitLock _ => exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | @commitSend _ _ pid credit _ _ _ _ _ _ _ freshPayload freshCredit _ _ =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · have hnd : (s.committedPayloads ++ [pid]).Nodup := by
          rw [List.nodup_append]
          refine ⟨hinv.committed_nodup, by simp, ?_⟩
          intro x hx y hy
          simp at hy
          subst hy
          exact fun hxy => freshPayload (hxy ▸ hx)
        simpa using hnd
      · have hnd : (s.pendingCredits ++ [credit]).Nodup := by
          rw [List.nodup_append]
          refine ⟨hinv.pending_nodup, by simp, ?_⟩
          intro x hx y hy
          simp at hy
          subst hy
          exact fun hxy => freshCredit.1 (hxy ▸ hx)
        simpa using hnd
      · simpa using hinv.consumed_nodup
      · intro c hc
        simp only [List.mem_append, List.mem_singleton] at hc
        rcases hc with hc | rfl
        · exact hinv.pending_consumed_disjoint c hc
        · exact freshCredit.2
      · have hperm : (s.committedPayloads ++ [pid]).Perm
            ((s.buffer ++ [pid]) ++ s.deliveredPayloads.map Prod.fst) := by
          have h0 := hinv.buffer_delivered_partition
          have hswap := List.perm_append_comm (l₁ := s.deliveredPayloads.map Prod.fst)
            (l₂ := [pid])
          refine List.Perm.trans (h0.append_right [pid]) ?_
          simpa [List.append_assoc] using
            List.Perm.append_left s.buffer (by simpa using hswap)
        simpa [List.append_assoc] using hperm
      · simpa [List.length_append, hinv.retained_count_eq]
      · have hc := hinv.credit_conservation
        simp only [List.length_append, List.length_singleton]
        omega
      · unfold ChannelState.noticeEntriesDisposed
        intro m hm hmn dw hdw
        rcases List.mem_append.mp hm with hml | hmn'
        · exact hinv.notice_entries_disposed m hml hmn dw hdw
        · simp at hmn'
          subst hmn'
          exact absurd rfl hmn
  | @commitSendNoParked _ _ pid credit _ _ _ _ freshPayload freshCredit _ =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · have hnd : (s.committedPayloads ++ [pid]).Nodup := by
          rw [List.nodup_append]
          refine ⟨hinv.committed_nodup, by simp, ?_⟩
          intro x hx y hy
          simp at hy
          subst hy
          exact fun hxy => freshPayload (hxy ▸ hx)
        simpa using hnd
      · have hnd : (s.pendingCredits ++ [credit]).Nodup := by
          rw [List.nodup_append]
          refine ⟨hinv.pending_nodup, by simp, ?_⟩
          intro x hx y hy
          simp at hy
          subst hy
          exact fun hxy => freshCredit.1 (hxy ▸ hx)
        simpa using hnd
      · simpa using hinv.consumed_nodup
      · intro c hc
        simp only [List.mem_append, List.mem_singleton] at hc
        rcases hc with hc | rfl
        · exact hinv.pending_consumed_disjoint c hc
        · exact freshCredit.2
      · have hperm : (s.committedPayloads ++ [pid]).Perm
            ((s.buffer ++ [pid]) ++ s.deliveredPayloads.map Prod.fst) := by
          have h0 := hinv.buffer_delivered_partition
          have hswap := List.perm_append_comm (l₁ := s.deliveredPayloads.map Prod.fst)
            (l₂ := [pid])
          refine List.Perm.trans (h0.append_right [pid]) ?_
          simpa [List.append_assoc] using
            List.Perm.append_left s.buffer (by simpa using hswap)
        simpa [List.append_assoc] using hperm
      · simpa [List.length_append, hinv.retained_count_eq]
      · have hc := hinv.credit_conservation
        simp only [List.length_append, List.length_singleton]
        omega
      · unfold ChannelState.noticeEntriesDisposed
        intro m hm hmn dw hdw
        exact hinv.notice_entries_disposed m hm hmn dw hdw
  | @resolveNotice s nid outcome cleanup free present allowed cleanupOk =>
      refine channel_lists_inv_of_notice hinv rfl rfl rfl rfl rfl rfl ?_
      unfold ChannelState.noticeEntriesDisposed
      intro n' hn' hnd
      rw [List.mem_map] at hn'
      rcases hn' with ⟨n0, hn0, rfl⟩
      by_cases hcond : n0.noticeId = nid ∧ n0.kind = .wake ∧ n0.status = .detached
      · rcases hcond with ⟨hnt, hnk, hns⟩
        rw [if_pos ⟨hnt, hnk, hns⟩] at hnd ⊢
        intro dw hdw
        have hdisp : ChannelState.noticeAllDisposed
              (s.resolveNoticeEntries n0.captured outcome cleanup) = true := by
          by_cases hb : ChannelState.noticeAllDisposed
              (s.resolveNoticeEntries n0.captured outcome cleanup) = true
          · exact hb
          · exfalso
            apply hnd
            simp [hb]
        exact captured_all_disposed_iff.mp hdisp dw hdw
      · rw [if_neg hcond] at hnd ⊢
        exact hinv.notice_entries_disposed n0 hn0 hnd
  | @resolveEntry s nid wid gen outcome cleanup free found allowed cleanupOk =>
      refine channel_lists_inv_of_notice hinv rfl rfl rfl rfl rfl rfl ?_
      unfold ChannelState.noticeEntriesDisposed
      intro n' hn' hnd
      rw [List.mem_map] at hn'
      rcases hn' with ⟨n0, hn0, rfl⟩
      by_cases hcond : n0.noticeId = nid ∧ n0.kind = .wake ∧ n0.status = .detached
      · rcases hcond with ⟨hnt, hnk, hns⟩
        rw [if_pos ⟨hnt, hnk, hns⟩] at hnd ⊢
        exact absurd hns (by simpa using hnd)
      · rw [if_neg hcond] at hnd ⊢
        exact hinv.notice_entries_disposed n0 hn0 hnd
  | @retireNotice s nid free present resolved =>
      refine channel_lists_inv_of_notice hinv rfl rfl rfl rfl rfl rfl ?_
      unfold ChannelState.noticeEntriesDisposed
      intro n' hn' hnd
      rw [List.mem_map] at hn'
      rcases hn' with ⟨n0, hn0, rfl⟩
      by_cases hcond : n0.noticeId = nid ∧ n0.kind = .wake ∧ n0.status = .detached
      · rcases hcond with ⟨hnt, hnk, hns⟩
        rw [if_pos ⟨hnt, hnk, hns⟩] at hnd ⊢
        intro dw hdw
        have hall := List.all_eq_true.mp resolved n0 hn0
        simp [hnt, hnk, hns] at hall
        exact hall dw hdw
      · rw [if_neg hcond] at hnd ⊢
        exact hinv.notice_entries_disposed n0 hn0 hnd
  | wakeWaiter _ _ _ =>
      exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | cancelWaiter _ _ =>
      exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | @cancelRetireEntry s nid wid gen free found cancelled uniqueCapture =>
      refine channel_lists_inv_of_notice hinv rfl rfl rfl rfl rfl rfl ?_
      unfold ChannelState.noticeEntriesDisposed
      intro n' hn' hnd
      rw [List.mem_map] at hn'
      rcases hn' with ⟨n0, hn0, rfl⟩
      by_cases hcond : n0.noticeId = nid ∧ n0.kind = .wake ∧ n0.status = .detached
      · rcases hcond with ⟨hnt, hnk, hns⟩
        rw [if_pos ⟨hnt, hnk, hns⟩] at hnd ⊢
        exact absurd hns (by simpa using hnd)
      · rw [if_neg hcond] at hnd ⊢
        exact hinv.notice_entries_disposed n0 hn0 hnd
  | recheckAndRepark _ _ _ _ =>
      exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | settleWaiter _ _ _ =>
      exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | closeChannel _ _ _ =>
      refine channel_lists_inv_of_notice hinv rfl rfl rfl rfl rfl rfl ?_
      unfold ChannelState.noticeEntriesDisposed
      intro m hm hmn dw hdw
      rcases List.mem_append.mp hm with hml | hmn'
      · exact hinv.notice_entries_disposed m hml hmn dw hdw
      · simp at hmn'
        subst hmn'
        exact absurd rfl hmn
  | @registerFreshConsumer s wid owner gen free openPhase fresh ownerLive =>
      exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl
  | @deliverCloseNotice s nid free present =>
      refine channel_lists_inv_of_notice hinv rfl rfl rfl rfl rfl rfl ?_
      unfold ChannelState.noticeEntriesDisposed
      intro n' hn' hnd
      rw [List.mem_map] at hn'
      rcases hn' with ⟨n0, hn0, rfl⟩
      by_cases hcond : n0.noticeId = nid ∧ n0.kind = .close ∧ n0.status = .detached
      · rcases hcond with ⟨hnt, hnk, hns⟩
        rw [if_pos ⟨hnt, hnk, hns⟩] at hnd ⊢
        intro dw hdw
        exact retireDetachedEntries_disposed dw hdw
      · rw [if_neg hcond] at hnd ⊢
        exact hinv.notice_entries_disposed n0 hn0 hnd
  | @takePayload _ pid wid _ _ inBuffer bufferSingleton _ _ creditSingleton _ =>
      have hbuf : s.buffer = [pid] := by
        cases hb : s.buffer with
        | nil => simp [hb] at inBuffer
        | cons x rest =>
            cases rest with
            | nil =>
                simp [hb] at inBuffer
                have hx : x = pid := inBuffer.symm
                simp [hb, hx]
            | cons y ys => simp [hb] at bufferSingleton
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · simpa using hinv.committed_nodup
      · simp
      · have hnd : (s.consumedCredits ++ s.pendingCredits).Nodup := by
          rw [List.nodup_append]
          refine ⟨hinv.consumed_nodup, hinv.pending_nodup, ?_⟩
          intro x hx y hy
          intro hxy
          subst hxy
          exact hinv.pending_consumed_disjoint x hy hx
        simpa using hnd
      · simp
      · have hperm := hinv.buffer_delivered_partition
        rw [hbuf] at hperm
        have hstep : s.committedPayloads.Perm
            (s.deliveredPayloads.map Prod.fst ++ [pid]) := by
          refine List.Perm.trans hperm ?_
          exact List.perm_append_comm (l₁ := [pid])
            (l₂ := s.deliveredPayloads.map Prod.fst)
        simpa [hbuf] using hstep
      · simpa using hinv.retained_count_eq
      · have hlen := hinv.credit_conservation
        have hp1 : s.pendingCredits.length = 1 := creditSingleton
        simp only [List.length_append, List.length_nil, hp1]
        omega
      · unfold ChannelState.noticeEntriesDisposed
        intro m hm hmn dw hdw
        exact hinv.notice_entries_disposed m hm hmn dw hdw
  | @takeFreshPayload _ pid wid _ _ inBuffer bufferSingleton _ creditSingleton _ =>
      have hbuf : s.buffer = [pid] := by
        cases hb : s.buffer with
        | nil => simp [hb] at inBuffer
        | cons x rest =>
            cases rest with
            | nil =>
                simp [hb] at inBuffer
                have hx : x = pid := inBuffer.symm
                simp [hb, hx]
            | cons y ys => simp [hb] at bufferSingleton
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · simpa using hinv.committed_nodup
      · simp
      · have hnd : (s.consumedCredits ++ s.pendingCredits).Nodup := by
          rw [List.nodup_append]
          refine ⟨hinv.consumed_nodup, hinv.pending_nodup, ?_⟩
          intro x hx y hy
          intro hxy
          subst hxy
          exact hinv.pending_consumed_disjoint x hy hx
        simpa using hnd
      · simp
      · have hperm := hinv.buffer_delivered_partition
        rw [hbuf] at hperm
        have hstep : s.committedPayloads.Perm
            (s.deliveredPayloads.map Prod.fst ++ [pid]) := by
          refine List.Perm.trans hperm ?_
          exact List.perm_append_comm (l₁ := [pid])
            (l₂ := s.deliveredPayloads.map Prod.fst)
        simpa [hbuf] using hstep
      · simpa using hinv.retained_count_eq
      · have hlen := hinv.credit_conservation
        have hp1 : s.pendingCredits.length = 1 := creditSingleton
        simp only [List.length_append, List.length_nil, hp1]
        omega
      · unfold ChannelState.noticeEntriesDisposed
        intro m hm hmn dw hdw
        exact hinv.notice_entries_disposed m hm hmn dw hdw
  | settleClose _ _ _ _ _ _ =>
      exact channel_unchanged_lists_inv hinv rfl rfl rfl rfl rfl rfl rfl

theorem channel_reachable_inv {s : ChannelState} (h : ChannelReachable s) : ChannelInv s := by
  induction h with
  | init => exact channelInitial_inv
  | step _ st ih => exact channel_step_inv st ih

theorem channel_generation_settles_once {s t : ChannelState} {nid : NoticeId}
    {wid : WaiterId} {gen : Generation}
    (h : ChannelStep (.settleWaiter nid wid gen) s t) :
    ¬ (∃ u, ChannelStep (.settleWaiter nid wid gen) t u) := by
  intro hu
  rcases hu with ⟨u, hnext⟩
  cases h with
  | settleWaiter _ _ current =>
      rcases current with ⟨w, hwm, hwid, hwgen, hwphase⟩
      cases hnext with
      | settleWaiter _ _ current' =>
          rcases current' with ⟨w', hw'm, hw'id, hw'gen, hw'phase'⟩
          simp only [ChannelState.setWaiterPhase] at hw'm
          rw [List.mem_map] at hw'm
          rcases hw'm with ⟨w0, hw0m, rfl⟩
          by_cases h0 : w0.id = wid
          · simp [h0] at hw'phase'
          · simp [h0] at hw'id

theorem channel_close_does_not_discard_pending {s t : ChannelState} {nid : NoticeId}
    (h : ChannelStep (.closeChannel nid) s t) :
    t.buffer = s.buffer ∧ t.committedPayloads = s.committedPayloads ∧
      t.deliveredPayloads = s.deliveredPayloads ∧ t.pendingCredits = s.pendingCredits ∧
      (s.pendingCredits ≠ [] → t.pendingCredits ≠ []) := by
  cases h with
  | closeChannel _ _ _ => exact ⟨rfl, rfl, rfl, rfl, fun h => h⟩

theorem channel_close_notice_preserves_cancelled {s t : ChannelState} {nid : NoticeId}
    {wid : WaiterId}
    (h : ChannelStep (.deliverCloseNotice nid) s t)
    (cancelled : ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .cancelled) :
    ∃ w ∈ t.waiters, w.id = wid ∧ w.phase = .cancelled := by
  rcases cancelled with ⟨w, hwm, hwid, hwphase⟩
  cases h with
  | deliverCloseNotice _ _ =>
      refine ⟨w, ?_, hwid, hwphase⟩
      rw [List.mem_map]
      refine ⟨w, hwm, ?_⟩
      simp only [hwphase]
      split
      · rename_i n hn
        split
        · simp
        · simp
      · simp

theorem channel_register_requires_empty_and_live {s t : ChannelState} {wid : WaiterId}
    {owner : Option OwnerId} {gen : Generation}
    (h : ChannelStep (.registerReceiver wid owner gen) s t) :
    s.phase = .open ∧ s.buffer = [] ∧ s.ownerLiveBool owner = true := by
  cases h with
  | registerReceiver openPhase bufferEmpty ownerLive _ =>
      exact ⟨openPhase, bufferEmpty, ownerLive⟩

theorem channel_commit_then_register_refused {s t : ChannelState} {producer : WaiterId}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId} {target : WaiterId}
    (h : ChannelStep (.commitSendNoParked producer pid credit) s t) :
    ∀ (wid : WaiterId) (owner : Option OwnerId) (gen : Generation) u,
      ¬ ChannelStep (.registerReceiver wid owner gen) t u := by
  intro wid owner gen u hreg
  cases h with
  | commitSendNoParked _ _ _ _ _ _ _ =>
      cases hreg with
      | registerReceiver _ bufferEmpty _ _ =>
          simp at bufferEmpty

theorem channel_resolve_notice_records_newly_resolved_once {s t : ChannelState}
    {nid : NoticeId} {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
    (h : ChannelStep (.resolveNotice nid outcome cleanup) s t) :
    ∀ n ∈ s.notices, n.noticeId = nid → n.kind = .wake → n.status = .detached →
      ∀ dw ∈ n.captured,
        s.entryOutstandingAllows dw outcome = true →
          ∃ suffix : List (Option OwnerId × ResolutionOutcome),
            t.resolutionRoute = s.resolutionRoute ++ suffix ∧
              (dw.owner, outcome) ∈ suffix := by
  intro n hn hnt hkind hstat dw hdw hallow
  cases h with
  | resolveNotice _ present allowed _ =>
      refine ⟨s.notices.flatMap (fun m =>
        if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
          m.captured.filterMap (fun d =>
            if s.entryOutstandingAllows d outcome then some (d.owner, outcome) else none)
        else []), rfl, ?_⟩
      simp only [List.mem_flatMap, List.mem_filterMap]
      refine ⟨n, hn, ?_⟩
      simp only [hnt, hkind, hstat, true_and, and_true, if_true]
      rw [List.mem_filterMap]
      exact ⟨dw, hdw, by simp [hallow]⟩

theorem channel_retire_requires_disposition {s t : ChannelState} {nid : NoticeId}
    (h : ChannelStep (.retireNotice nid) s t) :
    ∀ n ∈ s.notices, n.noticeId = nid → n.kind = .wake → n.status = .detached →
      ∀ dw ∈ n.captured, dw.resolution.isSome = true ∨ dw.retired = true := by
  intro n hn hnt hkind hstat dw hdw
  cases h with
  | retireNotice _ present resolved =>
      have hall := List.all_eq_true.mp resolved n hn
      simp [hnt, hkind, hstat] at hall
      exact hall dw hdw


theorem channel_take_requires_runnable_attempt {s t : ChannelState} {pid : PayloadId}
    {wid : WaiterId} (h : ChannelStep (.takePayload pid wid) s t) :
    s.RunnableAttempt wid := by
  cases h with
  | takePayload _ _ _ _ _ _ _ authority => exact authority

/-- A waiter with no captured accepted entry in any notice has no take authority: every
captured entry for `wid` is resolved to something other than `.accepted`, so
`RunnableAttempt wid` is false. -/
theorem channel_refused_entry_not_runnable_attempt {s : ChannelState} {wid : WaiterId}
    (href : ∀ n ∈ s.notices, ∀ dw ∈ n.captured, dw.waiterId = wid →
      dw.resolution ≠ some .accepted) :
    ¬ s.RunnableAttempt wid := by
  intro hauth
  unfold ChannelState.RunnableAttempt ChannelState.runnableAttemptBool at hauth
  rw [List.any_eq_true] at hauth
  obtain ⟨w, _, hw⟩ := hauth
  rw [Bool.and_eq_true] at hw
  obtain ⟨_, hw⟩ := hw
  rw [List.any_eq_true] at hw
  obtain ⟨n, hn, nAny⟩ := hw
  rw [List.any_eq_true] at nAny
  obtain ⟨dw, hdw, dwCond⟩ := nAny
  have hdwid : dw.waiterId = wid := by
    simp only [Bool.and_eq_true, decide_eq_true_eq] at dwCond
    simp_all
  have hdwres : dw.resolution = some .accepted := by
    simp only [Bool.and_eq_true, decide_eq_true_eq] at dwCond
    simp_all
  exact href n hn dw hdw hdwid hdwres

theorem channel_take_requires_open_or_closing {s t : ChannelState} {pid : PayloadId}
    {wid : WaiterId} (h : ChannelStep (.takePayload pid wid) s t) :
    s.phase = .open ∨ s.phase = .closing := by
  cases h with
  | takePayload _ openOrClosing _ _ _ _ _ => exact openOrClosing

theorem channel_take_requires_buffer_and_credit {s t : ChannelState} {pid : PayloadId}
    {wid : WaiterId} (h : ChannelStep (.takePayload pid wid) s t) :
    pid ∈ s.buffer ∧ s.pendingCredits ≠ [] ∧
      t.pendingCredits = [] ∧ t.consumedCredits = s.consumedCredits ++ s.pendingCredits := by
  cases h with
  | takePayload _ _ inBuffer _ _ creditPending _ =>
      exact ⟨inBuffer, creditPending, rfl, rfl⟩

/-- A native commit under the held lock detaches its notice without resolving Lean: the wake
resolution counter and Lean call counter are unchanged on the commit edge, and all parked
receivers are detached into the notice with a pending credit and buffered payload. -/
theorem channel_commit_under_lock_no_resolution {s t : ChannelState} {producer : WaiterId}
    {pid : PayloadId} {credit : CreditId} {nid : NoticeId} {target : WaiterId}
    (h : ChannelStep (.commitSend producer pid credit nid target) s t) :
    t.thread.holdingNativeLock = true ∧
      t.thread.wakeResolutions = s.thread.wakeResolutions ∧
      t.thread.leanCalls = s.thread.leanCalls ∧
      t.buffer = s.buffer ++ [pid] ∧
      t.pendingCredits = s.pendingCredits ++ [credit] ∧
      t.notices.length = s.notices.length + 1 := by
  cases h with
  | commitSend _ _ _ locked _ _ _ _ _ =>
      refine ⟨locked, rfl, rfl, rfl, rfl, ?_⟩
      simp

/-- Resolving a detached notice requires the native lock to be released. -/
theorem channel_resolve_requires_unlock {s t : ChannelState} {nid : NoticeId}
    {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
    (held : s.thread.holdingNativeLock = true) :
    ¬ ChannelStep (.resolveNotice nid outcome cleanup) s t := by
  intro h
  cases h with
  | resolveNotice free _ _ _ => rw [held] at free; cases free

/-- Waiter wake, entry resolution, notice retirement, close delivery and settle also require
the native lock released. -/
theorem channel_resolutions_require_unlock {s : ChannelState}
    (held : s.thread.holdingNativeLock = true) :
    (∀ t wid, ¬ ChannelStep (.wakeWaiter wid) s t) ∧
    (∀ t nid wid gen outcome cleanup, ¬ ChannelStep (.resolveEntry nid wid gen outcome cleanup) s t) ∧
    (∀ t nid, ¬ ChannelStep (.retireNotice nid) s t) ∧
    (∀ t nid, ¬ ChannelStep (.deliverCloseNotice nid) s t) ∧
    (∀ t nid wid gen, ¬ ChannelStep (.settleWaiter nid wid gen) s t) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · intro t wid h; cases h with | wakeWaiter free _ _ => rw [held] at free; cases free
  · intro t nid wid gen outcome cleanup h
    cases h with | resolveEntry free _ _ _ => rw [held] at free; cases free
  · intro t nid h; cases h with | retireNotice free _ _ => rw [held] at free; cases free
  · intro t nid h; cases h with | deliverCloseNotice free _ => rw [held] at free; cases free
  · intro t nid wid gen h; cases h with | settleWaiter free _ _ => rw [held] at free; cases free

/-- A strict-refused owner notice resolution never rolls back the committed send: buffer,
committed payloads and delivered payloads are unchanged, while the refusal is recorded once. -/
theorem channel_refusal_preserves_commit {s t : ChannelState} {nid : NoticeId}
    {cleanup : Option OwnerId}
    (h : ChannelStep (.resolveNotice nid .strictRefused cleanup) s t) :
    t.buffer = s.buffer ∧ t.committedPayloads = s.committedPayloads ∧
      t.deliveredPayloads = s.deliveredPayloads ∧
      t.refusedOwnerWakes = s.refusedOwnerWakes + 1 := by
  cases h with
  | resolveNotice _ _ _ _ => exact ⟨rfl, rfl, rfl, rfl⟩

/-- Close preserves committed, delivered and pending-credit state; it only closes admission,
detaches parked receivers in a close notice and marks the phase closing. -/
theorem channel_close_preserves_committed {s t : ChannelState} {nid : NoticeId}
    (h : ChannelStep (.closeChannel nid) s t) :
    t.buffer = s.buffer ∧ t.committedPayloads = s.committedPayloads ∧
      t.deliveredPayloads = s.deliveredPayloads ∧ t.pendingCredits = s.pendingCredits ∧
      t.phase = .closing ∧
      ∃ n ∈ t.notices, n.noticeId = nid ∧ n.kind = .close ∧ n.status = .detached ∧
        n.captured.map DetachedWaiter.waiterId = s.parkedWaiterIds := by
  cases h with
  | closeChannel openPhase free freshNotice =>
      refine ⟨rfl, rfl, rfl, rfl, rfl, ?_⟩
      refine ⟨{ noticeId := nid, kind := .close, payload := none,
                waiterIds := s.parkedWaiterIds,
                captured := capturedOfParkedChannel s.waiters, status := .detached },
              ?_, rfl, rfl, rfl, ?_⟩
      · simp
      · simpa [ChannelState.parkedWaiterIds] using capturedOfParkedChannel_waiterIds_aux s.waiters

/-- Registering a receiver after close is refused: registration requires the open phase. -/
theorem channel_register_after_close_refused {s t : ChannelState} {wid : WaiterId}
    {owner : Option OwnerId} {gen : Generation}
    (notOpen : s.phase ≠ .open) :
    ¬ ChannelStep (.registerReceiver wid owner gen) s t := by
  intro h
  cases h with
  | registerReceiver openPhase _ => exact notOpen openPhase

/-- Resolving an entry under a strict refusal names the stopped owner/cleanup pair; no fallback
shared route is invoked. -/
theorem channel_resolve_entry_strict_refusal_cleanup {s t : ChannelState}
    {nid : NoticeId} {wid : WaiterId} {gen : Generation} {cleanup : OwnerId}
    (h : ChannelStep (.resolveEntry nid wid gen .strictRefused (some cleanup)) s t) :
    ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧
      ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
        ∃ owner, dw.owner = some owner ∧ (owner, cleanup) ∈ s.stoppedOwners := by
  cases h with
  | resolveEntry _ _ _ cleanupOk => simpa using cleanupOk

/-- Settlement joins the notice to the exact captured attempt pair (waiter id and generation),
not merely the current waiter generation. -/
theorem channel_settle_waiter_requires_captured_pair {s t : ChannelState} {nid : NoticeId}
    {wid : WaiterId} {gen : Generation}
    (h : ChannelStep (.settleWaiter nid wid gen) s t) :
    ∃ n ∈ s.notices, n.noticeId = nid ∧
      ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
        dw.resolution.isSome = true := by
  cases h with
  | settleWaiter _ captured _ => exact captured

/-- A stale notice cannot settle a re-parked generation: if no captured attempt for that notice
and waiter has the requested generation, no settle transition exists. -/
theorem channel_stale_notice_generation_substitution_refused {s : ChannelState}
    {nid : NoticeId} {wid : WaiterId} {gen : Generation}
    (noCapture : ∀ n ∈ s.notices, n.noticeId = nid →
      ∀ dw ∈ n.captured, dw.waiterId = wid → dw.generation ≠ gen) :
    ¬ (∃ t, ChannelStep (.settleWaiter nid wid gen) s t) := by
  intro h
  rcases h with ⟨t, step⟩
  cases step with
  | settleWaiter _ captured _ =>
      rcases captured with ⟨n, hnmem, hdn, dw, hdwm, hdwid, hdwgen, _⟩
      exact noCapture n hnmem hdn dw hdwm hdwid hdwgen

/-- A stopped owner route cannot be woken; the waiter stays for strict refusal/cleanup. -/
theorem channel_stopped_owner_wake_refused {s : ChannelState} {wid : WaiterId}
    {w : ChannelWaiter} {owner : OwnerId}
    (unique : ∀ w' ∈ s.waiters, w'.id = wid → w' = w)
    (hmem : w ∈ s.waiters) (hid : w.id = wid) (hown : w.owner = some owner)
    (stopped : owner ∈ s.stoppedOwners.map Prod.fst) :
    ¬ (∃ t, ChannelStep (.wakeWaiter wid) s t) := by
  intro h
  rcases h with ⟨t, step⟩
  cases step with
  | wakeWaiter _ _ ownerAllowed =>
      rcases ownerAllowed with ⟨w', hw'mem, hw'id, hw'own⟩
      have heq : w' = w := unique w' hw'mem hw'id
      subst heq
      rw [hown] at hw'own
      have hnot : owner ∉ s.stoppedOwners.map Prod.fst := by
        simpa using hw'own
      exact hnot stopped

/-- A re-park transition requires a guarded recheck of an empty buffer and a fresh generation. -/
theorem channel_repark_requires_empty_recheck {s t : ChannelState} {wid : WaiterId}
    {gen : Generation} (h : ChannelStep (.recheckAndRepark wid gen) s t) :
    s.buffer = [] ∧ s.phase = .open ∧ t.generationCounter = gen.val := by
  cases h with
  | recheckAndRepark _ openPhase emptyBuffer _ => exact ⟨emptyBuffer, openPhase, rfl⟩

/-- A notice resolves its captured entries individually, so a batch with a stopped strict owner
and a live owner can record distinct outcomes; the whole-notice single outcome is refused. -/
theorem channel_notice_requires_outstanding_allowed {s t : ChannelState} {nid : NoticeId}
    {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
    (h : ChannelStep (.resolveNotice nid outcome cleanup) s t) :
    ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached ∧
      ∃ dw ∈ n.captured, s.entryOutstandingAllows dw outcome = true := by
  cases h with
  | resolveNotice _ _ allowed _ => exact allowed

/-- Terminal settlement requires no buffered payload or pending credit, no unresolved notice and
no pending waiter. -/
theorem channel_settle_close_clean {s t : ChannelState} (h : ChannelStep .settleClose s t) :
    s.buffer = [] ∧ s.pendingCredits = [] ∧ s.noticeEntriesDisposed ∧
      (∀ n ∈ s.notices, n.status ≠ .detached) ∧
      (∀ w ∈ s.waiters, w.phase = .done ∨ w.phase = .cancelled ∨ w.phase = .closed) ∧
      t.phase = .closed ∧ t.closed = true := by
  cases h with
  | settleClose closing empty noCredits noDetached entriesDisposed noPendingWaiter =>
      refine ⟨empty, noCredits, entriesDisposed, ?_, ?_, rfl, rfl⟩
      · intro n hn hdet
        have := noDetached n hn
        exact this hdet
      · intro w hw
        have h := noPendingWaiter w hw
        cases hp : w.phase with
        | preparing => exact absurd hp h.2.1
        | parked => exact absurd hp h.1
        | taken => exact absurd hp h.2.2
        | cancelled => exact Or.inr (Or.inl rfl)
        | closed => exact Or.inr (Or.inr rfl)
        | done => exact Or.inl rfl

/-- Any notice that is no longer detached has every captured attempt resolved or retired. -/
theorem channel_notice_non_detached_disposition {s : ChannelState}
    (h : ChannelInv s) {n : ChannelNotice} (hn : n ∈ s.notices)
    (hnd : n.status ≠ .detached) :
    ∀ dw ∈ n.captured, dw.resolution.isSome = true ∨ dw.retired = true :=
  h.notice_entries_disposed n hn hnd

/-- Resolving a detached notice applies the outcome to every outstanding captured entry and
only leaves `detached` when every captured entry is resolved or retired; a partially resolved
notice stays detached. -/
theorem channel_resolve_notice_partial_stays_detached {s t : ChannelState}
    {nid : NoticeId} {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
    (h : ChannelStep (.resolveNotice nid outcome cleanup) s t)
    (huniq : (s.notices.map ChannelNotice.noticeId).Nodup) :
    ∀ n ∈ s.notices, n.noticeId = nid → n.kind = .wake → n.status = .detached →
      let n' := (t.notices.find? (fun m => m.noticeId = nid)).getD n
      (n'.captured.all (fun dw => dw.resolution.isSome || dw.retired) = false →
        n'.status = .detached) ∧
      (n'.captured.all (fun dw => dw.resolution.isSome || dw.retired) = true →
        n'.status = .delivered outcome) := by
  cases h with
  | @resolveNotice s nid outcome cleanup free present allowed cleanupOk =>
      intro n hn hnt hkind hstat
      let f : ChannelNotice → ChannelNotice := fun m =>
        if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
          let captured' := s.resolveNoticeEntries m.captured outcome cleanup
          { m with captured := captured',
                   status := if ChannelState.noticeAllDisposed captured'
                     then .delivered outcome else .detached }
        else m
      have hf : ∀ m, (f m).noticeId = m.noticeId := by
        intro m
        unfold f
        by_cases hm : m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached
        · rw [if_pos hm]
        · rw [if_neg hm]
      have hfind2 : (s.notices.map fun m =>
            if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
              let captured' := s.resolveNoticeEntries m.captured outcome cleanup
              { m with captured := captured',
                       status := if ChannelState.noticeAllDisposed captured'
                         then .delivered outcome else .detached }
            else m).find? (fun m => m.noticeId = nid) = some (f n) := by
        have hmap : (fun m : ChannelNotice =>
            if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
              let captured' := s.resolveNoticeEntries m.captured outcome cleanup
              { m with captured := captured',
                       status := if ChannelState.noticeAllDisposed captured'
                         then .delivered outcome else .detached }
            else m) = f := rfl
        rw [hmap]
        simpa [hnt] using find?_map_of_nodup_ids f hf huniq hn
      have hprop : ((f n).captured.all (fun dw => dw.resolution.isSome || dw.retired) = false →
          (f n).status = .detached) ∧
          ((f n).captured.all (fun dw => dw.resolution.isSome || dw.retired) = true →
          (f n).status = .delivered outcome) := by
        unfold f
        rw [if_pos ⟨hnt, hkind, hstat⟩]
        dsimp only
        by_cases hb : (s.resolveNoticeEntries n.captured outcome cleanup).all
            (fun dw => dw.resolution.isSome || dw.retired) = true
        · simp [ChannelState.noticeAllDisposed, hb]
        · have hbf : (s.resolveNoticeEntries n.captured outcome cleanup).all
              (fun dw => dw.resolution.isSome || dw.retired) = false := by
            cases hv : (s.resolveNoticeEntries n.captured outcome cleanup).all
                (fun dw => dw.resolution.isSome || dw.retired) <;> simp_all
          simp [ChannelState.noticeAllDisposed, hbf]
      dsimp only
      rw [hfind2]
      exact hprop

/-- A whole-notice resolution carries its cleanup precondition. -/
theorem channel_resolve_notice_requires_cleanup {s t : ChannelState}
    {nid : NoticeId} {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
    (h : ChannelStep (.resolveNotice nid outcome cleanup) s t) :
    s.resolveNoticeCleanupOk nid outcome cleanup := by
  cases h with
  | resolveNotice _ _ _ cleanupOk => exact cleanupOk

/-- Explicit cancellation retirement retires the exact captured entry, recording the
cancelled cause and keeping its resolution absent. -/
theorem channel_cancel_retire_exact_entry {s t : ChannelState}
    {nid : NoticeId} {wid : WaiterId} {gen : Generation}
    (h : ChannelStep (.cancelRetireEntry nid wid gen) s t)
    (huniq : (s.notices.map ChannelNotice.noticeId).Nodup) :
    ∃ n ∈ s.notices, n.noticeId = nid ∧ n.kind = .wake ∧ n.status = .detached ∧
      ∃ dw ∈ n.captured, dw.waiterId = wid ∧ dw.generation = gen ∧
        dw.resolution.isNone ∧ dw.retired = false ∧
        ∃ dw' ∈ (match t.notices.find? (fun m => m.noticeId = nid) with
                 | some m => m.captured | none => []),
          dw'.waiterId = wid ∧ dw'.generation = gen ∧ dw'.retired = true ∧
            dw'.resolution = none ∧ dw'.retireCause = some .cancelled := by
  cases h with
  | @cancelRetireEntry s nid wid gen free found cancelled uniqueCapture =>
      rcases found with ⟨n, hn, hnt, hnk, hns, dw, hdw, hwid, hgen, hnone, hret⟩
      refine ⟨n, hn, hnt, hnk, hns, dw, hdw, hwid, hgen, hnone, hret, ?_⟩
      let f : ChannelNotice → ChannelNotice := fun m =>
        if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
          { m with captured := m.captured.map fun dw =>
              if dw.waiterId = wid ∧ dw.generation = gen ∧
                  dw.resolution.isNone ∧ dw.retired = false
              then { dw with retired := true, retireCause := some .cancelled }
              else dw }
        else m
      have hf : ∀ m, (f m).noticeId = m.noticeId := by
        intro m
        unfold f
        by_cases hm : m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached
        · rw [if_pos hm]
        · rw [if_neg hm]
      have hfind2 : (s.notices.map fun m =>
            if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
              { m with captured := m.captured.map fun dw =>
                  if dw.waiterId = wid ∧ dw.generation = gen ∧
                      dw.resolution.isNone ∧ dw.retired = false
                  then { dw with retired := true, retireCause := some .cancelled }
                  else dw }
            else m).find? (fun m => m.noticeId = nid) = some (f n) := by
        have hmap : (fun m : ChannelNotice =>
            if m.noticeId = nid ∧ m.kind = .wake ∧ m.status = .detached then
              { m with captured := m.captured.map fun dw =>
                  if dw.waiterId = wid ∧ dw.generation = gen ∧
                      dw.resolution.isNone ∧ dw.retired = false
                  then { dw with retired := true, retireCause := some .cancelled }
                  else dw }
            else m) = f := rfl
        rw [hmap]
        simpa [hnt] using find?_map_of_nodup_ids f hf huniq hn
      have hresnone : dw.resolution = none := by
        cases hr : dw.resolution with
        | none => rfl
        | some out =>
            rw [hr] at hnone
            simp [Option.isNone] at hnone
      dsimp only
      rw [hfind2]
      refine ⟨{ dw with retired := true, retireCause := some .cancelled },
        ?_, hwid, hgen, rfl, hresnone, rfl⟩
      unfold f
      rw [if_pos ⟨hnt, hnk, hns⟩]
      dsimp only
      exact List.mem_map.mpr ⟨dw, hdw, by rw [if_pos ⟨hwid, hgen, hnone, hret⟩]⟩

/-- Cancelling a waiter changes only its phase; every notice capture is preserved with its
resolution, retirement and cause unchanged. -/
theorem channel_cancel_waiter_preserves_notice_captures {s t : ChannelState}
    {wid : WaiterId}
    (h : ChannelStep (.cancelWaiter wid) s t) :
    t.notices = s.notices ∧
      ∀ n ∈ t.notices, n ∈ s.notices ∧
        ∀ dw ∈ n.captured,
          ∃ dw' ∈ n.captured,
            dw'.waiterId = dw.waiterId ∧ dw'.generation = dw.generation ∧
              dw'.resolution = dw.resolution ∧ dw'.retired = dw.retired ∧
              dw'.retireCause = dw.retireCause := by
  cases h with
  | cancelWaiter _ _ =>
      refine ⟨rfl, ?_⟩
      intro n hn
      exact ⟨hn, fun dw hdw => ⟨dw, hdw, rfl, rfl, rfl, rfl, rfl⟩⟩

/-- Fresh receive authority names a live preparing consumer on a non-stopped owner route. -/
theorem channel_fresh_access_requires_live_preparing {s : ChannelState} {wid : WaiterId}
    (h : s.FreshAccess wid) :
    ∃ w ∈ s.waiters, w.id = wid ∧ w.phase = .preparing ∧ s.ownerLiveBool w.owner = true := by
  unfold ChannelState.FreshAccess ChannelState.freshAccessBool at h
  rw [List.any_eq_true] at h
  rcases h with ⟨w, hw, hcond⟩
  simp only [decide_eq_true_eq] at hcond
  exact ⟨w, hw, hcond.1, hcond.2.1, hcond.2.2⟩

/-- A fresh live receive requires fresh access authority. -/
theorem channel_fresh_receive_requires_access {s t : ChannelState} {pid : PayloadId}
    {wid : WaiterId} (h : ChannelStep (.takeFreshPayload pid wid) s t) : s.FreshAccess wid := by
  cases h with
  | takeFreshPayload _ _ _ _ _ _ freshAuth => exact freshAuth

/-- Without live fresh access authority no fresh receive transition exists; a stopped cleanup
record alone cannot authorize a receive. -/
theorem channel_stopped_cleanup_fresh_receive_refused {s : ChannelState}
    {pid : PayloadId} {wid : WaiterId} (hno : ¬ s.FreshAccess wid) :
    ∀ t, ¬ ChannelStep (.takeFreshPayload pid wid) s t := by
  intro t hstep
  cases hstep with
  | takeFreshPayload _ _ _ _ _ _ freshAuth => exact hno freshAuth

/-- A linear trace of channel operations from the initial state. -/
inductive ChannelTrace : ChannelState -> List ChannelOp -> ChannelState -> Prop where
  | nil (s : ChannelState) : ChannelTrace s [] s
  | cons {s t u : ChannelState} {op : ChannelOp} {ops : List ChannelOp} :
      ChannelStep op s t -> ChannelTrace t ops u -> ChannelTrace s (op :: ops) u

/-- Acceptance relation for the capacity-one channel proof slice: a concrete operation history
must have a legal linear trace from the initial state ending in a clean closed state with no
buffered payload, pending credit, detached notice or pending waiter. -/
def ChannelSliceAccepted (ops : List ChannelOp) : Prop :=
  ∃ s : ChannelState,
    ChannelTrace channelInitial ops s ∧ s.phase = .closed ∧ s.closed = true ∧
      s.buffer = [] ∧ s.pendingCredits = [] ∧
      (∀ n ∈ s.notices, n.status ≠ .detached) ∧ s.noticeEntriesDisposed ∧
      (∀ w ∈ s.waiters, w.phase = .done ∨ w.phase = .cancelled ∨ w.phase = .closed)

theorem channel_slice_accepted_entries_disposed {ops : List ChannelOp}
    (h : ChannelSliceAccepted ops) :
    ∃ s : ChannelState, ChannelTrace channelInitial ops s ∧ s.noticeEntriesDisposed ∧
      (∀ w ∈ s.waiters, w.phase = .done ∨ w.phase = .cancelled ∨ w.phase = .closed) := by
  rcases h with ⟨s, tr, hphase, hclosed, hbuf, hpend, hnoDet, hdisp, hwait⟩
  exact ⟨s, tr, hdisp, hwait⟩

def channelSliceGoodOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0)
      .strictRefused (some (OwnerId.mk 9)),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 1) (Generation.mk 0)
      .accepted none,
    .retireNotice (NoticeId.mk 10),
    .settleWaiter (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 1),
    .recheckAndRepark (WaiterId.mk 1) (Generation.mk 1),
    .closeChannel (NoticeId.mk 11),
    .deliverCloseNotice (NoticeId.mk 11),
    .settleClose ]

/-- The exact waiter-swap mutation: settle gives the accepted result to S while the take is
attempted by the stopped receiver R. -/
def channelSliceSwappedOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0)
      .strictRefused (some (OwnerId.mk 9)),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 1) (Generation.mk 0)
      .accepted none,
    .retireNotice (NoticeId.mk 10),
    .settleWaiter (NoticeId.mk 10) (WaiterId.mk 1) (Generation.mk 0),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 0),
    .recheckAndRepark (WaiterId.mk 1) (Generation.mk 1),
    .closeChannel (NoticeId.mk 11),
    .deliverCloseNotice (NoticeId.mk 11),
    .settleClose ]

/-- A stale notice generation: settle refers to generation 1 while the captured attempt is 0. -/
def channelSliceStaleNoticeOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0)
      .strictRefused (some (OwnerId.mk 9)),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 1) (Generation.mk 0)
      .accepted none,
    .retireNotice (NoticeId.mk 10),
    .settleWaiter (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 1),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 1),
    .recheckAndRepark (WaiterId.mk 1) (Generation.mk 1),
    .closeChannel (NoticeId.mk 11),
    .deliverCloseNotice (NoticeId.mk 11),
    .settleClose ]

/-- A resolution before unlock: the first entry resolution occurs while the native lock is
still held. -/
def channelSlicePreunlockOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0)
      .strictRefused (some (OwnerId.mk 9)),
    .exitLock,
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 1) (Generation.mk 0)
      .accepted none,
    .retireNotice (NoticeId.mk 10),
    .settleWaiter (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 1),
    .recheckAndRepark (WaiterId.mk 1) (Generation.mk 1),
    .closeChannel (NoticeId.mk 11),
    .deliverCloseNotice (NoticeId.mk 11),
    .settleClose ]

/-- A repeated whole-notice resolution after both entries were resolved per entry. -/
def channelSliceRepeatedBulkOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0)
      .strictRefused (some (OwnerId.mk 9)),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 1) (Generation.mk 0)
      .accepted none,
    .resolveNotice (NoticeId.mk 10) .accepted none,
    .settleWaiter (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 1),
    .recheckAndRepark (WaiterId.mk 1) (Generation.mk 1),
    .closeChannel (NoticeId.mk 11),
    .deliverCloseNotice (NoticeId.mk 11),
    .settleClose ]

/-- Legal alternative: both receivers stay live, the accepted resolution lets R take A. -/
def channelSliceLiveOwnerOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .stopOwner (OwnerId.mk 99) (OwnerId.mk 100),
    .resolveNotice (NoticeId.mk 10) .accepted none,
    .cancelWaiter (WaiterId.mk 1),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 0),
    .closeChannel (NoticeId.mk 11),
    .deliverCloseNotice (NoticeId.mk 11),
    .settleClose ]

/-- Complete stop-before-commit schedule reaching a clean closed terminal. -/
def channelSliceStopBeforeCommitOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0)
      .strictRefused (some (OwnerId.mk 9)),
    .resolveEntry (NoticeId.mk 10) (WaiterId.mk 1) (Generation.mk 0)
      .accepted none,
    .retireNotice (NoticeId.mk 10),
    .settleWaiter (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 1),
    .recheckAndRepark (WaiterId.mk 1) (Generation.mk 1),
    .closeChannel (NoticeId.mk 11),
    .deliverCloseNotice (NoticeId.mk 11),
    .settleClose ]

/-- The S236 first regression trace: a bulk accepted resolution over a mixed batch with one
stopped strict capture, then cancel-only and take. Under per-entry disposition the notice stays
detached and the close cannot settle. -/
def channelSliceMixedBulkOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .resolveNotice (NoticeId.mk 10) .accepted none,
    .cancelWaiter (WaiterId.mk 0),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 1),
    .closeChannel (NoticeId.mk 11), .deliverCloseNotice (NoticeId.mk 11), .settleClose ]

/-- Repaired counterpart: cancel the waiter, explicitly retire the exact captured entry by
notice/waiter/generation, then retire the notice and finish cleanly. -/
def channelSliceMixedCancelRetireOps : List ChannelOp :=
  [ .registerReceiver (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .registerReceiver (WaiterId.mk 1) (some (OwnerId.mk 8)) (Generation.mk 0),
    .enterLock,
    .commitSend (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1)
      (NoticeId.mk 10) (WaiterId.mk 0),
    .exitLock,
    .stopOwner (OwnerId.mk 7) (OwnerId.mk 9),
    .resolveNotice (NoticeId.mk 10) .accepted none,
    .cancelWaiter (WaiterId.mk 0),
    .cancelRetireEntry (NoticeId.mk 10) (WaiterId.mk 0) (Generation.mk 0),
    .retireNotice (NoticeId.mk 10),
    .takePayload (PayloadId.mk 1) (WaiterId.mk 1),
    .closeChannel (NoticeId.mk 11), .deliverCloseNotice (NoticeId.mk 11), .settleClose ]

/-- Live fresh receive after an unparked send: the send buffers a payload with no wake notice,
a live preparing consumer registers, receives the payload under fresh authority, and the
channel closes and settles cleanly. -/
def channelSliceFreshReceiveOps : List ChannelOp :=
  [ .enterLock, .commitSendNoParked (WaiterId.mk 5) (PayloadId.mk 1) (CreditId.mk 1),
    .exitLock,
    .registerFreshConsumer (WaiterId.mk 0) (some (OwnerId.mk 7)) (Generation.mk 0),
    .takeFreshPayload (PayloadId.mk 1) (WaiterId.mk 0),
    .closeChannel (NoticeId.mk 11), .deliverCloseNotice (NoticeId.mk 11), .settleClose ]

def channelRun? (s : ChannelState) : List ChannelOp → Option ChannelState
  | [] => some s
  | op :: rest =>
      match channelApply? op s with
      | some t => channelRun? t rest
      | none => none

def channelRunStop (s : ChannelState) : List ChannelOp → ChannelState
  | [] => s
  | op :: rest =>
      match channelApply? op s with
      | some t => channelRunStop t rest
      | none => s

theorem channelTrace_run {s : ChannelState} {ops : List ChannelOp} {t : ChannelState}
    (h : ChannelTrace s ops t) : channelRun? s ops = some t := by
  induction h with
  | nil => rfl
  | cons step rest ih =>
      simp only [channelRun?, channelApply?_complete step]
      exact ih

theorem channelRun_sound {s : ChannelState} {ops : List ChannelOp} {t : ChannelState}
    (h : channelRun? s ops = some t) : ChannelTrace s ops t := by
  induction ops generalizing s with
  | nil =>
      simp only [channelRun?] at h
      injection h with ht
      subst ht
      exact ChannelTrace.nil s
  | cons op rest ih =>
      simp only [channelRun?] at h
      split at h
      · rename_i t0 hap
        have hstep := channelApply?_sound hap
        exact ChannelTrace.cons hstep (ih h)
      · cases h

theorem channel_run_none_rejects {ops : List ChannelOp}
    (h : channelRun? channelInitial ops = none) : ¬ ChannelSliceAccepted ops := by
  rintro ⟨s, tr, _⟩
  have hr := channelTrace_run tr
  rw [h] at hr
  cases hr

def channelSliceGoodTerminal : ChannelState :=
  (channelRun? channelInitial channelSliceGoodOps).getD channelInitial

def channelSliceSwappedTerminal : ChannelState :=
  channelRunStop channelInitial channelSliceSwappedOps

def channelSliceLiveTerminal : ChannelState :=
  (channelRun? channelInitial channelSliceLiveOwnerOps).getD channelInitial

def channelSliceStopBeforeCommitTerminal : ChannelState :=
  (channelRun? channelInitial channelSliceStopBeforeCommitOps).getD channelInitial

/-- Positive witness: capacity-one channel with two receivers R/S, strict owner O for R, a
surviving route for S, one payload A with credit c, a stop of O racing commit, per-entry
resolution, a competing take, guarded re-park and a second detach via close. The trace ends
closed with all obligations discharged and Lean resolutions only after unlock. -/
theorem capacity_one_channel_two_receivers_witness :
    ∃ (a : PayloadId) (c : CreditId) (oR oS oC : OwnerId)
      (wR wS : WaiterId) (nWake nClose : NoticeId),
      ChannelTrace channelInitial channelSliceGoodOps channelSliceGoodTerminal ∧
        ChannelReachable channelSliceGoodTerminal ∧
        ChannelSliceAccepted channelSliceGoodOps ∧
        channelSliceGoodTerminal.phase = .closed ∧ channelSliceGoodTerminal.closed = true ∧
        channelSliceGoodTerminal.buffer = [] ∧ channelSliceGoodTerminal.committedPayloads = [a] ∧
        channelSliceGoodTerminal.deliveredPayloads = [(a, wS)] ∧
        channelSliceGoodTerminal.pendingCredits = [] ∧
        channelSliceGoodTerminal.consumedCredits = [c] ∧ channelSliceGoodTerminal.retainedCount = 1 ∧
        channelSliceGoodTerminal.stoppedOwners = [(oR, oC)] ∧ channelSliceGoodTerminal.refusedOwnerWakes = 1 ∧
        channelSliceGoodTerminal.phaseOf wR = some .done ∧ channelSliceGoodTerminal.phaseOf wS = some .closed ∧
        channelSliceGoodTerminal.notices.all (fun n => decide (n.status ≠ .detached)) = true ∧
        channelSliceGoodTerminal.resolutionRoute = [(some oR, .strictRefused), (some oS, .accepted)] ∧
        channelSliceGoodTerminal.thread.holdingNativeLock = false ∧
        channelSliceGoodTerminal.thread.underLockLeanCalls = 0 ∧
        channelSliceGoodTerminal.thread.allocations = 0 ∧
        channelSliceGoodTerminal.thread.wakeResolutions = 3 := by
  let a : PayloadId := PayloadId.mk 1
  let c : CreditId := CreditId.mk 1
  let oR : OwnerId := OwnerId.mk 7
  let oS : OwnerId := OwnerId.mk 8
  let oC : OwnerId := OwnerId.mk 9
  let wR : WaiterId := WaiterId.mk 0
  let wS : WaiterId := WaiterId.mk 1
  let wP : WaiterId := WaiterId.mk 5
  let nWake : NoticeId := NoticeId.mk 10
  let nClose : NoticeId := NoticeId.mk 11
  let s0 := channelInitial
  let s1 : ChannelState :=
    { s0 with waiters := s0.waiters ++
        [{ id := wR, owner := some oR, generation := Generation.mk 0,
           phase := .parked, policy := .strict }] }
  let s2 : ChannelState :=
    { s1 with waiters := s1.waiters ++
        [{ id := wS, owner := some oS, generation := Generation.mk 0,
           phase := .parked, policy := .strict }] }
  let s3 : ChannelState :=
    { s2 with thread :=
        { s2.thread with holdingNativeLock := true,
                         effectTrace := s2.thread.effectTrace ++ [.nativeLock] } }
  let s4 : ChannelState :=
    { s3 with
      buffer := s3.buffer ++ [a]
      committedPayloads := s3.committedPayloads ++ [a]
      retainedCount := s3.retainedCount + 1
      pendingCredits := s3.pendingCredits ++ [c]
      waiters := s3.waiters.map
        (fun w => if w.phase = .parked then { w with phase := .taken } else w)
      notices := s3.notices ++
        [{ noticeId := nWake, kind := .wake, payload := some a,
           waiterIds := s3.parkedWaiterIds,
           captured := capturedOfParkedChannel s3.waiters,
           status := .detached }] }
  let s5 : ChannelState :=
    { s4 with thread :=
        { s4.thread with holdingNativeLock := false,
                         effectTrace := s4.thread.effectTrace ++ [.nativeLock] } }
  let s6 : ChannelState :=
    { s5 with stoppedOwners := s5.stoppedOwners ++ [(oR, oC)] }
  let s7 : ChannelState :=
    { s6 with
      notices := s6.notices.map
        (fun n => if n.noticeId = nWake ∧ n.kind = .wake ∧ n.status = .detached
          then { n with captured :=
            resolveDetachedEntry n.captured wR (Generation.mk 0) .strictRefused (some oC) }
          else n)
      refusedOwnerWakes := s6.refusedOwnerWakes + 1
      resolutionRoute := s6.resolutionRoute ++
        (match s6.notices.find? (fun n => n.noticeId = nWake) with
         | some n => n.captured.filterMap fun dw =>
             if dw.waiterId = wR ∧ dw.generation = Generation.mk 0 then
               some (dw.owner, .strictRefused) else none
         | none => [])
      thread :=
        { s6.thread with leanCalls := s6.thread.leanCalls + 1,
                         wakeResolutions := s6.thread.wakeResolutions + 1,
                         effectTrace := s6.thread.effectTrace ++ [.wakeResolve] } }
  let s8 : ChannelState :=
    { s7 with
      notices := s7.notices.map
        (fun n => if n.noticeId = nWake ∧ n.kind = .wake ∧ n.status = .detached
          then { n with captured :=
            resolveDetachedEntry n.captured wS (Generation.mk 0) .accepted none }
          else n)
      resolutionRoute := s7.resolutionRoute ++
        (match s7.notices.find? (fun n => n.noticeId = nWake) with
         | some n => n.captured.filterMap fun dw =>
             if dw.waiterId = wS ∧ dw.generation = Generation.mk 0 then
               some (dw.owner, .accepted) else none
         | none => [])
      thread :=
        { s7.thread with leanCalls := s7.thread.leanCalls + 1,
                         wakeResolutions := s7.thread.wakeResolutions + 1,
                         effectTrace := s7.thread.effectTrace ++ [.wakeResolve] } }
  let s9Notices : List ChannelNotice :=
    s8.notices.map (fun n => if n.noticeId = nWake ∧ n.kind = .wake ∧
      n.status = .detached then { n with status := .retired } else n)
  let s9 : ChannelState := { s8 with notices := s9Notices }
  let s10 : ChannelState := s9.setWaiterPhase wR .done
  let s11 : ChannelState :=
    { s10 with
      buffer := s10.buffer.filter (fun p => decide (p ≠ a))
      deliveredPayloads := s10.deliveredPayloads ++ [(a, wS)]
      pendingCredits := []
      consumedCredits := s10.consumedCredits ++ s10.pendingCredits
      waiters := s10.waiters.map
        (fun w => if w.id = wS then { w with phase := .done } else w) }
  let s12 : ChannelState :=
    { s11 with
      waiters := s11.waiters.map
        (fun w => if w.id = wS then { w with phase := .parked, generation := Generation.mk 1 } else w)
      generationCounter := 1 }
  let s13 : ChannelState :=
    { s12 with
      phase := .closing
      waiters := s12.waiters.map
        (fun w => if w.phase = .parked then { w with phase := .taken } else w)
      notices := s12.notices ++
        [{ noticeId := nClose, kind := .close, payload := none,
           waiterIds := s12.parkedWaiterIds,
           captured := capturedOfParkedChannel s12.waiters,
           status := .detached }] }
  let s14 : ChannelState :=
    { s13 with
      waiters := s13.waiters.map (fun w =>
        match s13.notices.find? (fun n => n.noticeId = nClose) with
        | some n => if w.id ∈ n.captured.map DetachedWaiter.waiterId then
            { w with phase := .closed } else w
        | none => w)
      notices := s13.notices.map
        (fun n => if n.noticeId = nClose ∧ n.kind = .close ∧ n.status = .detached
          then { n with status := .retired, captured := retireDetachedEntries n.captured }
          else n)
      thread :=
        { s13.thread with leanCalls := s13.thread.leanCalls + 1,
                          wakeResolutions := s13.thread.wakeResolutions + 1,
                          effectTrace := s13.thread.effectTrace ++ [.wakeResolve] } }
  let s15 : ChannelState := { s14 with phase := .closed, closed := true }
  have h1 : ChannelStep (.registerReceiver wR (some oR) (Generation.mk 0)) s0 s1 :=
    ChannelStep.registerReceiver (by decide) (by decide) (by decide) (by decide)
  have h2 : ChannelStep (.registerReceiver wS (some oS) (Generation.mk 0)) s1 s2 :=
    ChannelStep.registerReceiver (by decide) (by decide) (by decide) (by decide)
  have h3 : ChannelStep .enterLock s2 s3 :=
    ChannelStep.enterLock (by decide)
  have h4 : ChannelStep (.commitSend wP a c nWake wR) s3 s4 :=
    ChannelStep.commitSend (by decide) (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide) (by decide)
  have h5 : ChannelStep .exitLock s4 s5 :=
    ChannelStep.exitLock (by decide)
  have h6 : ChannelStep (.stopOwner oR oC) s5 s6 :=
    ChannelStep.stopOwner (by decide)
  have h7 : ChannelStep (.resolveEntry nWake wR (Generation.mk 0) .strictRefused (some oC)) s6 s7 :=
    ChannelStep.resolveEntry (by decide) (by decide) (by decide) (by decide)
  have h8 : ChannelStep (.resolveEntry nWake wS (Generation.mk 0) .accepted none) s7 s8 :=
    ChannelStep.resolveEntry (by decide) (by decide) (by decide) (by decide)
  have h9 : ChannelStep (.retireNotice nWake) s8 s9 :=
    ChannelStep.retireNotice (by decide) (by decide) (by decide)
  have h10 : ChannelStep (.settleWaiter nWake wR (Generation.mk 0)) s9 s10 :=
    ChannelStep.settleWaiter (by decide) (by decide) (by decide)
  have hauth : s10.RunnableAttempt wS := by
    change s10.runnableAttemptBool wS = true
    decide
  have h11 : ChannelStep (.takePayload a wS) s10 s11 :=
    ChannelStep.takePayload (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hauth
  have h13 : ChannelStep (.closeChannel nClose) s12 s13 :=
    ChannelStep.closeChannel (by decide) (by decide) (by decide)
  have h12 : ChannelStep (.recheckAndRepark wS (Generation.mk 1)) s11 s12 := by
    refine ChannelStep.recheckAndRepark (by decide) (by decide) (by decide) ?_
    refine ⟨{ id := wS, owner := some oS, generation := Generation.mk 0, phase := .done,
              policy := .strict }, ?_, rfl, ?_, ?_, ?_, ?_⟩
    · let wPre : ChannelWaiter :=
        { id := wS, owner := some oS, generation := Generation.mk 0, phase := .taken,
          policy := .strict }
      have hmem10 : wPre ∈ s10.waiters := by
        simp [wPre, s10, s9, s8, s7, s6, s5, s4, s3, s2, s1, s0, channelInitial,
          wR, wS, ChannelState.setWaiterPhase]
      simp only [s11, List.mem_map]
      exact ⟨wPre, hmem10, by simp [wPre, wS]⟩
    · right; rfl
    · decide
    · decide
    · decide
  have h14 : ChannelStep (.deliverCloseNotice nClose) s13 s14 :=
    ChannelStep.deliverCloseNotice (by decide) (by decide)
  have h15 : ChannelStep .settleClose s14 s15 :=
    ChannelStep.settleClose (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
  have hr1 : ChannelReachable s1 := ChannelReachable.step ChannelReachable.init h1
  have hr2 : ChannelReachable s2 := ChannelReachable.step hr1 h2
  have hr3 : ChannelReachable s3 := ChannelReachable.step hr2 h3
  have hr4 : ChannelReachable s4 := ChannelReachable.step hr3 h4
  have hr5 : ChannelReachable s5 := ChannelReachable.step hr4 h5
  have hr6 : ChannelReachable s6 := ChannelReachable.step hr5 h6
  have hr7 : ChannelReachable s7 := ChannelReachable.step hr6 h7
  have hr8 : ChannelReachable s8 := ChannelReachable.step hr7 h8
  have hr9 : ChannelReachable s9 := ChannelReachable.step hr8 h9
  have hr10 : ChannelReachable s10 := ChannelReachable.step hr9 h10
  have hr11 : ChannelReachable s11 := ChannelReachable.step hr10 h11
  have hr12 : ChannelReachable s12 := ChannelReachable.step hr11 h12
  have hr13 : ChannelReachable s13 := ChannelReachable.step hr12 h13
  have hr14 : ChannelReachable s14 := ChannelReachable.step hr13 h14
  have hr15 : ChannelReachable s15 := ChannelReachable.step hr14 h15
  have tr : ChannelTrace channelInitial channelSliceGoodOps s15 := by
    refine ChannelTrace.cons h1 ?_
    refine ChannelTrace.cons h2 ?_
    refine ChannelTrace.cons h3 ?_
    refine ChannelTrace.cons h4 ?_
    refine ChannelTrace.cons h5 ?_
    refine ChannelTrace.cons h6 ?_
    refine ChannelTrace.cons h7 ?_
    refine ChannelTrace.cons h8 ?_
    refine ChannelTrace.cons h9 ?_
    refine ChannelTrace.cons h10 ?_
    refine ChannelTrace.cons h11 ?_
    refine ChannelTrace.cons h12 ?_
    refine ChannelTrace.cons h13 ?_
    refine ChannelTrace.cons h14 ?_
    exact ChannelTrace.cons h15 (ChannelTrace.nil s15)
  have haccepted : ChannelSliceAccepted channelSliceGoodOps := by
    refine ⟨s15, tr, by decide, by decide, by decide, by decide, by decide, by decide, by decide⟩
  have hrun : channelRun? channelInitial channelSliceGoodOps = some s15 := channelTrace_run tr
  have hgt : s15 = channelSliceGoodTerminal := by
    unfold channelSliceGoodTerminal
    rw [hrun]
    rfl
  rw [← hgt]
  refine ⟨a, c, oR, oS, oC, wR, wS, nWake, nClose, tr, hr15, haccepted,
    by decide, by decide, by decide, by decide, by decide, by decide, by decide,
    by decide, by decide, by decide, by decide, by decide, by decide, by decide,
    by decide, by decide, by decide, by decide⟩

theorem channel_good_ops_accepted : ChannelSliceAccepted channelSliceGoodOps := by
  rcases capacity_one_channel_two_receivers_witness with
    ⟨_, _, _, _, _, _, _, _, _, _, _, hacc, _⟩
  exact hacc

theorem channel_slice_swapped_mutant_rejected :
    ChannelSliceAccepted channelSliceGoodOps ∧
      ¬ ChannelSliceAccepted channelSliceSwappedOps ∧
      channelSliceGoodOps.length = 15 ∧ channelSliceSwappedOps.length = 15 := by
  refine ⟨channel_good_ops_accepted, ?_, by decide, by decide⟩
  exact channel_run_none_rejects (by decide)

theorem channel_slice_stale_notice_rejected :
    ¬ ChannelSliceAccepted channelSliceStaleNoticeOps :=
  channel_run_none_rejects (by decide)

theorem channel_slice_preunlock_rejected :
    ¬ ChannelSliceAccepted channelSlicePreunlockOps :=
  channel_run_none_rejects (by decide)

theorem channel_slice_repeated_bulk_rejected :
    ¬ ChannelSliceAccepted channelSliceRepeatedBulkOps :=
  channel_run_none_rejects (by decide)

theorem channel_slice_mixed_bulk_rejected :
    ¬ ChannelSliceAccepted channelSliceMixedBulkOps :=
  channel_run_none_rejects (by decide)

theorem channel_slice_mixed_cancel_retire_accepted :
    ChannelSliceAccepted channelSliceMixedCancelRetireOps := by
  let s : ChannelState :=
    (channelRun? channelInitial channelSliceMixedCancelRetireOps).getD channelInitial
  have hrun : channelRun? channelInitial channelSliceMixedCancelRetireOps = some s := by decide
  have htr : ChannelTrace channelInitial channelSliceMixedCancelRetireOps s :=
    channelRun_sound hrun
  refine ⟨s, htr, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem channel_fresh_receive_slice_accepted :
    ChannelSliceAccepted channelSliceFreshReceiveOps := by
  let s : ChannelState :=
    (channelRun? channelInitial channelSliceFreshReceiveOps).getD channelInitial
  have hrun : channelRun? channelInitial channelSliceFreshReceiveOps = some s := by decide
  have htr : ChannelTrace channelInitial channelSliceFreshReceiveOps s :=
    channelRun_sound hrun
  refine ⟨s, htr, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem channel_fresh_receive_after_unparked_send_witness :
    ∃ s : ChannelState, ChannelTrace channelInitial channelSliceFreshReceiveOps s ∧
      s.phase = .closed ∧ s.closed = true ∧
      s.deliveredPayloads = [(PayloadId.mk 1, WaiterId.mk 0)] ∧
      s.consumedCredits = [CreditId.mk 1] := by
  let s : ChannelState :=
    (channelRun? channelInitial channelSliceFreshReceiveOps).getD channelInitial
  have hrun : channelRun? channelInitial channelSliceFreshReceiveOps = some s := by decide
  have htr : ChannelTrace channelInitial channelSliceFreshReceiveOps s :=
    channelRun_sound hrun
  refine ⟨s, htr, by decide, by decide, by decide, by decide⟩

theorem channelTrace_reachable {s : ChannelState} {ops : List ChannelOp} {t : ChannelState}
    (h : ChannelTrace s ops t) (hs : ChannelReachable s) : ChannelReachable t := by
  induction h with
  | nil => exact hs
  | cons step rest ih => exact ih (ChannelReachable.step hs step)

theorem channel_slice_live_owner_terminal_witness :
    ∃ (a : PayloadId) (c : CreditId) (oR oS : OwnerId)
      (wR wS : WaiterId) (nWake : NoticeId) (ops : List ChannelOp) (s : ChannelState),
      ChannelTrace channelInitial ops s ∧ ChannelSliceAccepted ops ∧
        s.phase = .closed ∧ s.closed = true ∧ s.buffer = [] ∧
        s.pendingCredits = [] ∧ s.deliveredPayloads = [(a, wR)] ∧
        s.consumedCredits = [c] ∧ s.phaseOf wR = some .done ∧ ops.length = 12 := by
  let a : PayloadId := PayloadId.mk 1
  let c : CreditId := CreditId.mk 1
  let oR : OwnerId := OwnerId.mk 7
  let oS : OwnerId := OwnerId.mk 8
  let wR : WaiterId := WaiterId.mk 0
  let wS : WaiterId := WaiterId.mk 1
  let nWake : NoticeId := NoticeId.mk 10
  have hrun : channelRun? channelInitial channelSliceLiveOwnerOps =
      some channelSliceLiveTerminal := by decide
  have htr : ChannelTrace channelInitial channelSliceLiveOwnerOps channelSliceLiveTerminal :=
    channelRun_sound hrun
  have hrch : ChannelReachable channelSliceLiveTerminal :=
    channelTrace_reachable htr ChannelReachable.init
  have hacc : ChannelSliceAccepted channelSliceLiveOwnerOps :=
    ⟨channelSliceLiveTerminal, htr, by decide, by decide, by decide, by decide, by decide, by decide,
      by decide⟩
  exact ⟨a, c, oR, oS, wR, wS, nWake, channelSliceLiveOwnerOps, channelSliceLiveTerminal,
    htr, hacc, by decide, by decide, by decide, by decide, by decide, by decide, by decide, by decide⟩

theorem capacity_one_channel_stop_before_commit_complete :
    ∃ (a : PayloadId) (c : CreditId) (oR oS oC : OwnerId)
      (wR wS : WaiterId) (nWake nClose : NoticeId) (ops : List ChannelOp)
      (s : ChannelState),
      ChannelTrace channelInitial ops s ∧ ChannelSliceAccepted ops ∧
        s.phase = .closed ∧ s.closed = true ∧ s.buffer = [] ∧
        s.pendingCredits = [] ∧ s.committedPayloads = [a] ∧
        s.consumedCredits = [c] ∧
        (∀ n ∈ s.notices, n.status ≠ .detached) ∧
        s.stoppedOwners = [(oR, oC)] := by
  let a : PayloadId := PayloadId.mk 1
  let c : CreditId := CreditId.mk 1
  let oR : OwnerId := OwnerId.mk 7
  let oS : OwnerId := OwnerId.mk 8
  let oC : OwnerId := OwnerId.mk 9
  let wR : WaiterId := WaiterId.mk 0
  let wS : WaiterId := WaiterId.mk 1
  let nWake : NoticeId := NoticeId.mk 10
  let nClose : NoticeId := NoticeId.mk 11
  have hrun : channelRun? channelInitial channelSliceStopBeforeCommitOps =
      some channelSliceStopBeforeCommitTerminal := by decide
  have htr : ChannelTrace channelInitial channelSliceStopBeforeCommitOps
      channelSliceStopBeforeCommitTerminal := channelRun_sound hrun
  have hacc : ChannelSliceAccepted channelSliceStopBeforeCommitOps :=
    ⟨channelSliceStopBeforeCommitTerminal, htr, by decide, by decide, by decide,
      by decide, by decide, by decide, by decide⟩
  exact ⟨a, c, oR, oS, oC, wR, wS, nWake, nClose,
    channelSliceStopBeforeCommitOps, channelSliceStopBeforeCommitTerminal,
    htr, hacc, by decide, by decide, by decide, by decide, by decide, by decide,
    by decide, by decide⟩

theorem channel_slice_swapped_terminal_state :
    channelSliceSwappedTerminal.phase = .open ∧
      channelSliceSwappedTerminal.buffer = [PayloadId.mk 1] ∧
      channelSliceSwappedTerminal.pendingCredits = [CreditId.mk 1] ∧
      channelSliceSwappedTerminal.deliveredPayloads = [] := by
  decide

theorem channel_good_trace_credit_prefix :
    ChannelInv channelSliceGoodTerminal ∧
      channelSliceGoodTerminal.pendingCredits = [] ∧
      channelSliceGoodTerminal.consumedCredits = [CreditId.mk 1] ∧
      channelSliceGoodTerminal.deliveredPayloads = [(PayloadId.mk 1, WaiterId.mk 1)] := by
  rcases capacity_one_channel_two_receivers_witness with
    ⟨_, _, _, _, _, _, _, _, _, _, hreach, rest⟩
  exact ⟨channel_reachable_inv hreach, by decide, by decide, by decide⟩

/-- Racing alternative: stop owner O before commit/resolution still reaches the same clean
terminal state; no waiter priority is assumed. -/
theorem capacity_one_channel_stop_before_commit_witness :
    ∃ (a : PayloadId) (c : CreditId) (oR oS oC : OwnerId)
      (wR wS : WaiterId) (nWake : NoticeId) (s : ChannelState),
      ChannelReachable s ∧ s.phase = .open ∧ s.buffer = [a] ∧
        s.pendingCredits = [c] ∧ ∃ n ∈ s.notices, n.noticeId = nWake ∧
          n.kind = .wake ∧ n.status = .detached ∧
          n.captured.length = 2 ∧
          (∃ dw ∈ n.captured, dw.waiterId = wR ∧ dw.owner = some oR ∧
            dw.generation = Generation.mk 0) ∧
          (∃ dw ∈ n.captured, dw.waiterId = wS ∧ dw.owner = some oS ∧
            dw.generation = Generation.mk 0) := by
  let a : PayloadId := PayloadId.mk 1
  let c : CreditId := CreditId.mk 1
  let oR : OwnerId := OwnerId.mk 7
  let oS : OwnerId := OwnerId.mk 8
  let oC : OwnerId := OwnerId.mk 9
  let wR : WaiterId := WaiterId.mk 0
  let wS : WaiterId := WaiterId.mk 1
  let wP : WaiterId := WaiterId.mk 5
  let nWake : NoticeId := NoticeId.mk 10
  let s0 := channelInitial
  let s1 : ChannelState :=
    { s0 with waiters := s0.waiters ++
        [{ id := wR, owner := some oR, generation := Generation.mk 0,
           phase := .parked, policy := .strict }] }
  let s2 : ChannelState :=
    { s1 with waiters := s1.waiters ++
        [{ id := wS, owner := some oS, generation := Generation.mk 0,
           phase := .parked, policy := .strict }] }
  let s3 : ChannelState :=
    { s2 with stoppedOwners := s2.stoppedOwners ++ [(oR, oC)] }
  let s4 : ChannelState :=
    { s3 with thread :=
        { s3.thread with holdingNativeLock := true,
                         effectTrace := s3.thread.effectTrace ++ [.nativeLock] } }
  let s5 : ChannelState :=
    { s4 with
      buffer := s4.buffer ++ [a]
      committedPayloads := s4.committedPayloads ++ [a]
      retainedCount := s4.retainedCount + 1
      pendingCredits := s4.pendingCredits ++ [c]
      waiters := s4.waiters.map
        (fun w => if w.phase = .parked then { w with phase := .taken } else w)
      notices := s4.notices ++
        [{ noticeId := nWake, kind := .wake, payload := some a,
           waiterIds := s4.parkedWaiterIds,
           captured := capturedOfParkedChannel s4.waiters,
           status := .detached }] }
  let s6 : ChannelState :=
    { s5 with thread :=
        { s5.thread with holdingNativeLock := false,
                         effectTrace := s5.thread.effectTrace ++ [.nativeLock] } }
  have h1 : ChannelStep (.registerReceiver wR (some oR) (Generation.mk 0)) s0 s1 :=
    ChannelStep.registerReceiver (by decide) (by decide) (by decide) (by decide)
  have h2 : ChannelStep (.registerReceiver wS (some oS) (Generation.mk 0)) s1 s2 :=
    ChannelStep.registerReceiver (by decide) (by decide) (by decide) (by decide)
  have h3 : ChannelStep (.stopOwner oR oC) s2 s3 :=
    ChannelStep.stopOwner (by decide)
  have h4 : ChannelStep .enterLock s3 s4 :=
    ChannelStep.enterLock (by decide)
  have h5 : ChannelStep (.commitSend wP a c nWake wR) s4 s5 :=
    ChannelStep.commitSend (by decide) (by decide) (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide) (by decide)
  have h6 : ChannelStep .exitLock s5 s6 :=
    ChannelStep.exitLock (by decide)
  have hr1 : ChannelReachable s1 := ChannelReachable.step ChannelReachable.init h1
  have hr2 : ChannelReachable s2 := ChannelReachable.step hr1 h2
  have hr3 : ChannelReachable s3 := ChannelReachable.step hr2 h3
  have hr4 : ChannelReachable s4 := ChannelReachable.step hr3 h4
  have hr5 : ChannelReachable s5 := ChannelReachable.step hr4 h5
  have hr6 : ChannelReachable s6 := ChannelReachable.step hr5 h6
  let nObj : ChannelNotice :=
    { noticeId := nWake, kind := .wake, payload := some a,
      waiterIds := s4.parkedWaiterIds, captured := capturedOfParkedChannel s4.waiters,
      status := .detached }
  have hmem : nObj ∈ s6.notices := by
    simp [nObj, s6, s5, s4, s3, s2, s1, s0, channelInitial]
  have hc0 : ({ waiterId := wR, owner := some oR, policy := .strict,
                generation := Generation.mk 0 } : DetachedWaiter) ∈ nObj.captured := by
    change ({ waiterId := wR, owner := some oR, policy := .strict,
              generation := Generation.mk 0 } : DetachedWaiter) ∈
      capturedOfParkedChannel s4.waiters
    apply capturedOfParkedChannel_mem
      (ws := s4.waiters)
      (w := { id := wR, owner := some oR, generation := Generation.mk 0,
              phase := .parked, policy := .strict })
    · simp [s4, s3, s2, s1, s0, channelInitial, wR, wS]
    · rfl
  have hc1 : ({ waiterId := wS, owner := some oS, policy := .strict,
                generation := Generation.mk 0 } : DetachedWaiter) ∈ nObj.captured := by
    change ({ waiterId := wS, owner := some oS, policy := .strict,
              generation := Generation.mk 0 } : DetachedWaiter) ∈
      capturedOfParkedChannel s4.waiters
    apply capturedOfParkedChannel_mem
      (ws := s4.waiters)
      (w := { id := wS, owner := some oS, generation := Generation.mk 0,
              phase := .parked, policy := .strict })
    · simp [s4, s3, s2, s1, s0, channelInitial, wR, wS]
    · rfl
  refine ⟨a, c, oR, oS, oC, wR, wS, nWake, s6, hr6, by decide, by decide, by decide,
    ⟨nObj, hmem, rfl, rfl, rfl, ?_, ?_, ?_⟩⟩
  · simp [nObj, capturedOfParkedChannel, s4, s3, s2, s1, s0, channelInitial, wR, wS]
  · exact ⟨_, hc0, rfl, rfl, rfl⟩
  · exact ⟨_, hc1, rfl, rfl, rfl⟩

/-! ## Backend-neutral event-loop and I/O capability seam -/

/-- Identity of one loop handle, scoped with its per-handle generation. -/
structure HandleId where
  val : Nat
deriving DecidableEq, Repr

/-- Identity of one timer registration. -/
structure TimerId where
  val : Nat
deriving DecidableEq, Repr

/-- The uniqueness scope of an accepted I/O request: handle identity, handle generation, request
identity and completion token. Reusing a handle advances its generation so old keys are stale. -/
structure RequestKey where
  handleId : HandleId
  generation : Generation
  requestId : RequestId
  tokenId : TokenId
deriving DecidableEq, Repr

/-- Canonical request identity: handle, generation and request id, excluding the completion token.
Two keys with the same canonical identity are the same request and cannot both be live. -/
@[expose] def RequestKey.canonical (k : RequestKey) : HandleId × Generation × RequestId :=
  (k.handleId, k.generation, k.requestId)

/-- Submission kind carried by an accepted request; terminal result shapes are bound to this
kind and to the submitted bound/total. -/
inductive IoRequestKind where
  | listenerAccept
  | streamConnect
  | streamRead
  | streamWrite (total : Nat)
deriving DecidableEq, Repr

/-- Cancellation/close ordering for one submitted handle: close refuses new submissions, pending
requests may be cancelled or completed, and the handle is terminal closed only with no pending
work. -/
inductive IoPhase where
  | open
  | closing
  | closed
deriving DecidableEq, Repr

/-- Terminal I/O event kinds: bounded read completion with EOF distinction, write prefix with
total, logical cancellation, or typed failure. A would-block observation is an immediate refusal
and not a terminal kind. -/
inductive IoTerminalKind where
  | readCompleted (bytes : Nat) (eof : Bool)
  | writeCompleted (written : Nat) (total : Nat)
  | acceptCompleted (child : HandleId)
  | connectCompleted
  | cancelled
  | failed (r : RefusalClass)
deriving DecidableEq, Repr

/-- Legal failure reasons for a terminal event: would-block, backpressure and busy are immediate
refusals and cannot be terminal failure kinds. -/
@[expose] def legalTerminalFailure (r : RefusalClass) : Bool :=
  match r with
  | .wouldBlock => false
  | .backpressure => false
  | .busy => false
  | .closed => true
  | .invalid => true
  | .attemptFailed => true
  | .unrecoverable => true

/-- Terminal result shape bound to the submission kind/bound/total. A write terminal reports the
same total, a written prefix no larger than the bound or total, and leaves `total - written` bytes
owned by the caller as the suffix. -/
@[expose] def IoRequestKind.acceptsTerminal (kind : IoRequestKind) (term : IoTerminalKind)
    (bound : Nat) : Bool :=
  match kind, term with
  | .streamRead, .readCompleted bytes _ => decide (bytes ≤ bound)
  | .streamWrite total, .writeCompleted written total' =>
      decide (total' = total ∧ written ≤ total ∧ written ≤ bound)
  | .listenerAccept, .acceptCompleted _ => true
  | .streamConnect, .connectCompleted => true
  | _, .failed r => legalTerminalFailure r
  | _, _ => false

def IoRequestKind.writeSuffix (kind : IoRequestKind) (written : Nat) : Nat :=
  match kind with
  | .streamWrite total => total - written
  | _ => 0

@[expose] def IoTerminalKind.isCancelled : IoTerminalKind → Bool
  | .cancelled => true
  | _ => false

@[expose] def IoTerminalKind.isCompleted : IoTerminalKind → Bool
  | .readCompleted _ _ => true
  | .writeCompleted _ _ => true
  | .acceptCompleted _ => true
  | .connectCompleted => true
  | _ => false

/-- Status of one accepted request identity. `cancelRequested` is still pending (logical
cancellation requested, backend may still complete); only `terminal` is settled, once. -/
inductive IoRequestStatus where
  | pending
  | cancelRequested
  | terminal (kind : IoTerminalKind)
deriving DecidableEq, Repr

@[expose] def IoRequestStatus.isPending : IoRequestStatus → Bool
  | .pending => true
  | .cancelRequested => true
  | .terminal _ => false

@[expose] def IoRequestStatus.isTerminal : IoRequestStatus → Bool
  | .terminal _ => true
  | _ => false

@[expose] def IoRequestStatus.isCancelRequested : IoRequestStatus → Bool
  | .cancelRequested => true
  | _ => false

/-- One loop handle with its current generation, phase and capability kind. -/
structure IoHandleEntry where
  id : HandleId
  generation : Generation
  phase : IoPhase := .open
  isListener : Bool := false
  isStream : Bool := false
  bound : Bool := false
deriving DecidableEq, Repr

/-- One accepted request keyed by request identity with its bound, status and buffer/backend
lifetime flags. -/
structure IoRequestEntry where
  key : RequestKey
  bound : Nat := 0
  kind : IoRequestKind := .streamRead
  status : IoRequestStatus := .pending
  bufferReleased : Bool := false
  backendRetired : Bool := false
  /-- Independent physical completion/backend acknowledgment. A cancellation winner can settle the
  Lean-visible status before physical completion; storage remains pinned until this ack. -/
  physicalAck : Bool := false
deriving DecidableEq, Repr

/-- One active or withdrawn readiness interest; readiness is keyed by handle, generation and
token and is observed without consuming data. -/
structure IoReadinessEntry where
  handleId : HandleId
  generation : Generation
  tokenId : TokenId
  active : Bool := true
deriving DecidableEq, Repr

/-- One armed or fired timer in abstract clock units. -/
structure IoTimerEntry where
  id : TimerId
  generation : Generation
  tokenId : TokenId
  due : Nat
  armed : Bool := true
  fired : Bool := false
deriving DecidableEq, Repr

/-- Identity-keyed I/O capability seam state: explicit clock, per-handle generations, request
table with pending/cancel-requested/terminal statuses, readiness interests, timers, coalesced
loop-wake bit and terminal event history. -/
structure IoSeamState where
  clock : Nat := 0
  handles : List IoHandleEntry := []
  requests : List IoRequestEntry := []
  readiness : List IoReadinessEntry := []
  readinessObservations : Nat := 0
  timers : List IoTimerEntry := []
  loopWakePending : Bool := false
  loopWakeCoalesced : Nat := 0
  terminalEvents : List (RequestKey × IoTerminalKind) := []
  /-- Child handle identities reserved for a future accepted completion; registering a reserved
  identity directly is refused and acceptance consumes the reservation. -/
  reservedChildren : List HandleId := []
deriving DecidableEq, Repr

def ioSeamInitial : IoSeamState := {}

@[expose] def IoSeamState.hasDuplicateHandleId (s : IoSeamState) : Bool :=
  s.handles.any fun h1 => s.handles.any fun h2 =>
    decide (h1.id = h2.id ∧ h1 ≠ h2)

@[expose] def IoSeamState.ChildFreshOrReserved (s : IoSeamState) (child : HandleId) : Prop :=
  (∀ h ∈ s.handles, h.id ≠ child) ∨ child ∈ s.reservedChildren

@[expose] def IoSeamState.handlePhaseAtGen (s : IoSeamState) (hid : HandleId)
    (gen : Generation) : Option IoPhase :=
  match s.handles.find? (fun h => decide (h.id = hid ∧ h.generation = gen)) with
  | some h => some h.phase
  | none => none

@[expose] def IoSeamState.handleClosedOrClosingAnyGen (s : IoSeamState) (hid : HandleId) : Bool :=
  s.handles.any fun h => decide (h.id = hid ∧ (h.phase = .closed ∨ h.phase = .closing))

def IoSeamState.requestStatusOf (s : IoSeamState) (key : RequestKey) :
    Option IoRequestStatus :=
  match s.requests.find? (fun e => e.key = key) with
  | some e => some e.status
  | none => none

def IoSeamState.handlePhaseOf (s : IoSeamState) (hid : HandleId) : Option IoPhase :=
  match s.handles.find? (fun h => h.id = hid) with
  | some h => some h.phase
  | none => none

def IoSeamState.bufferReleasedOf (s : IoSeamState) (key : RequestKey) : Bool :=
  match s.requests.find? (fun e => e.key = key) with
  | some e => e.bufferReleased
  | none => false

def IoSeamState.backendRetiredOf (s : IoSeamState) (key : RequestKey) : Bool :=
  match s.requests.find? (fun e => e.key = key) with
  | some e => e.backendRetired
  | none => false

def IoSeamState.setRequestStatus (s : IoSeamState) (key : RequestKey)
    (status : IoRequestStatus) : IoSeamState :=
  { s with requests := s.requests.map (fun e =>
      if e.key = key ∧ e.status.isTerminal = false then { e with status := status } else e) }

def IoSeamState.setRequestTerminal (s : IoSeamState) (key : RequestKey)
    (kind : IoTerminalKind) (physicalAck : Bool) : IoSeamState :=
  { s with requests := s.requests.map (fun e =>
      if e.key = key ∧ e.status.isTerminal = false then
        { e with status := .terminal kind, physicalAck := physicalAck }
      else e) }

def IoSeamState.setPhysicalAck (s : IoSeamState) (key : RequestKey) : IoSeamState :=
  { s with requests := s.requests.map (fun e =>
      if e.key = key ∧ e.status.isTerminal = true ∧ e.physicalAck = false
        then { e with physicalAck := true } else e) }

def IoSeamState.invalidateReadinessForHandle (s : IoSeamState) (hid : HandleId) : IoSeamState :=
  { s with readiness := s.readiness.map (fun r =>
      if r.handleId = hid then { r with active := false } else r) }

def IoSeamState.setBufferReleased (s : IoSeamState) (key : RequestKey) : IoSeamState :=
  { s with requests := s.requests.map (fun e =>
      if e.key = key ∧ e.status.isTerminal = true
        then { e with bufferReleased := true } else e) }

def IoSeamState.setBackendRetired (s : IoSeamState) (key : RequestKey) : IoSeamState :=
  { s with requests := s.requests.map (fun e =>
      if e.key = key ∧ e.status.isTerminal = true ∧ e.bufferReleased = true
        then { e with backendRetired := true } else e) }

def IoSeamState.hasLiveRequests (s : IoSeamState) (hid : HandleId) : Bool :=
  s.requests.any (fun e => decide (e.key.handleId = hid ∧ e.status.isPending = true))

@[expose] def HandlePresent (s : IoSeamState) (hid : HandleId) (gen : Generation) : Prop :=
  ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen

@[expose] def HandleOpen (s : IoSeamState) (hid : HandleId) (gen : Generation) : Prop :=
  ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .open

@[expose] def HandleOpenPhase (s : IoSeamState) (hid : HandleId) (gen : Generation) : Prop :=
  ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .open

@[expose] def HandleClosingPhase (s : IoSeamState) (hid : HandleId) (gen : Generation) : Prop :=
  ∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .closing

@[expose] def ReadinessActive (s : IoSeamState) (hid : HandleId) (gen : Generation)
    (tok : TokenId) : Prop :=
  ∃ r ∈ s.readiness, r.handleId = hid ∧ r.generation = gen ∧ r.tokenId = tok ∧ r.active = true

instance decidableHandlePresent (s : IoSeamState) (hid : HandleId) (gen : Generation) :
    Decidable (HandlePresent s hid gen) :=
  inferInstanceAs (Decidable (∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen))

instance decidableHandleOpen (s : IoSeamState) (hid : HandleId) (gen : Generation) :
    Decidable (HandleOpen s hid gen) :=
  inferInstanceAs (Decidable (∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .open))

instance decidableHandleOpenPhase (s : IoSeamState) (hid : HandleId) (gen : Generation) :
    Decidable (HandleOpenPhase s hid gen) :=
  inferInstanceAs (Decidable (∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .open))

instance decidableHandleClosingPhase (s : IoSeamState) (hid : HandleId) (gen : Generation) :
    Decidable (HandleClosingPhase s hid gen) :=
  inferInstanceAs
    (Decidable (∃ h ∈ s.handles, h.id = hid ∧ h.generation = gen ∧ h.phase = .closing))

instance decidableReadinessActive (s : IoSeamState) (hid : HandleId) (gen : Generation)
    (tok : TokenId) : Decidable (ReadinessActive s hid gen tok) :=
  inferInstanceAs (Decidable (∃ r ∈ s.readiness, r.handleId = hid ∧ r.generation = gen ∧
    r.tokenId = tok ∧ r.active = true))

/-- Events of the abstract I/O seam layer: immediate refusal, accepted token-keyed submission,
readiness interest/observation, cancellation requested/won, terminal event, handle lifecycle,
timer events, coalesced loop wake, buffer release, backend retirement and clock advance. -/
inductive SeamEvent where
  | refused (r : RefusalClass)
  | submitted (key : RequestKey) (bound : Nat)
  | submittedTyped (key : RequestKey) (kind : IoRequestKind) (bound : Nat)
  | readinessRegistered (hid : HandleId) (gen : Generation) (tok : TokenId)
  | readinessWithdrawn (hid : HandleId) (gen : Generation) (tok : TokenId)
  | readinessObserved (hid : HandleId) (gen : Generation) (tok : TokenId)
  | cancelRequested (key : RequestKey)
  | cancelWon (key : RequestKey)
  | terminal (key : RequestKey) (kind : IoTerminalKind)
  | handleRegistered (hid : HandleId) (gen : Generation)
  | handleReused (hid : HandleId) (gen : Generation)
  | handleClosing (hid : HandleId) (gen : Generation)
  | handleClosed (hid : HandleId) (gen : Generation)
  | timerArmed (tid : TimerId) (gen : Generation) (tok : TokenId) (due : Nat)
  | timerFired (tid : TimerId) (gen : Generation)
  | timerCancelled (tid : TimerId) (gen : Generation) (tok : TokenId)
  | loopWakeQueued
  | loopWakeDrained
  | bufferReleased (key : RequestKey)
  | backendRetired (key : RequestKey)
  | backendAcknowledged (key : RequestKey)
  | clockAdvanced (n : Nat)
  | childReserved (child : HandleId)
deriving DecidableEq, Repr

@[expose] def SeamEvent.isSubmitAccepted : SeamEvent → Bool
  | .submitted _ _ => true
  | .submittedTyped _ _ _ => true
  | .readinessRegistered _ _ _ => true
  | _ => false

/-- Result of a capability call: the successor state, the event produced and whether the
operation was admitted. Immediate refusal leaves the state unchanged with a refusal event;
accepted operations step through `IoSeamStep` and carry identities/tokens, never final data. -/
structure SeamOutcome where
  state : IoSeamState
  event : SeamEvent
  admitted : Bool := true
  /-- Whether the operation reports an external failure; only failure-bearing refusal causes
  (`attemptFailed`/`unrecoverable`) require this. -/
  externalFailure : Bool := false
deriving DecidableEq, Repr

/-- Target handle instance a refusal refers to, for state-justified refusal causes. -/
inductive RefusalTarget where
  | none
  | handle (hid : HandleId)
  | handleGen (hid : HandleId) (gen : Generation)
deriving DecidableEq, Repr

/-- Guarded identity-keyed I/O seam transitions. Submission requires an open handle at the
key's generation and a fresh request key; completion/cancellation requires a live key at the
handle's current generation; a terminal event is recorded once; readiness observation is
non-consuming; buffer release follows terminal status and backend retirement follows buffer
release; clock advance is an explicit event. -/
inductive IoSeamStep : SeamEvent → IoSeamState → IoSeamState → Prop where
  | registerHandle {s : IoSeamState} {hid : HandleId} {gen : Generation}
      (fresh : ∀ h ∈ s.handles, h.id ≠ hid)
      (notReserved : hid ∉ s.reservedChildren) :
      IoSeamStep (.handleRegistered hid gen) s
        { s with handles := s.handles ++
            [{ id := hid, generation := gen, phase := .open, isListener := false,
               isStream := false, bound := false }] }
  | reserveChild {s : IoSeamState} {child : HandleId}
      (fresh : ∀ h ∈ s.handles, h.id ≠ child)
      (notReserved : child ∉ s.reservedChildren) :
      IoSeamStep (.childReserved child) s
        { s with reservedChildren := s.reservedChildren ++ [child] }
  | reuseHandle {s : IoSeamState} {hid : HandleId} {newGen : Generation}
      (present : ∃ h ∈ s.handles, h.id = hid ∧ h.phase = .closed ∧ h.generation.val < newGen.val) :
      IoSeamStep (.handleReused hid newGen) s
        { s with
          handles := s.handles.map (fun h =>
            if h.id = hid then { h with generation := newGen, phase := .open } else h)
          readiness := (s.invalidateReadinessForHandle hid).readiness }
  | registerReadiness {s : IoSeamState} {key : RequestKey}
      (openHandle : HandleOpen s key.handleId key.generation)
      (fresh : ∀ r ∈ s.readiness, ¬(r.handleId = key.handleId ∧
        r.generation = key.generation ∧ r.tokenId = key.tokenId)) :
      IoSeamStep (.readinessRegistered key.handleId key.generation key.tokenId) s
        { s with readiness := s.readiness ++
            [{ handleId := key.handleId, generation := key.generation,
               tokenId := key.tokenId, active := true }] }
  | cancelReadiness {s : IoSeamState} {hid : HandleId} {gen : Generation}
      {tok : TokenId}
      (active : ReadinessActive s hid gen tok) :
      IoSeamStep (.readinessWithdrawn hid gen tok) s
        { s with readiness := s.readiness.map (fun r =>
            if r.handleId = hid ∧ r.generation = gen ∧ r.tokenId = tok
              then { r with active := false } else r) }
  | observeReadiness {s : IoSeamState} {hid : HandleId} {gen : Generation}
      {tok : TokenId} (active : ReadinessActive s hid gen tok)
      (present : HandlePresent s hid gen) :
      IoSeamStep (.readinessObserved hid gen tok) s
        { s with readinessObservations := s.readinessObservations + 1 }
  | submit {s : IoSeamState} {key : RequestKey} {bound : Nat}
      (openHandle : HandleOpen s key.handleId key.generation)
      (fresh : ∀ e ∈ s.requests, e.key.canonical ≠ key.canonical)
      (notClosed : ∀ h ∈ s.handles, h.id = key.handleId → h.phase ≠ .closed)
      (bounded : 0 < bound) :
      IoSeamStep (.submitted key bound) s
        { s with requests := s.requests ++
            [{ key := key, bound := bound, kind := .streamRead, status := .pending,
               bufferReleased := false, backendRetired := false,
               physicalAck := false }] }
  | submitTyped {s : IoSeamState} {key : RequestKey} {kind : IoRequestKind} {bound : Nat}
      (openHandle : HandleOpen s key.handleId key.generation)
      (fresh : ∀ e ∈ s.requests, e.key.canonical ≠ key.canonical)
      (notClosed : ∀ h ∈ s.handles, h.id = key.handleId → h.phase ≠ .closed)
      (bounded : 0 < bound) :
      IoSeamStep (.submittedTyped key kind bound) s
        { s with requests := s.requests ++
            [{ key := key, bound := bound, kind := kind, status := .pending,
               bufferReleased := false, backendRetired := false,
               physicalAck := false }] }
  | requestCancel {s : IoSeamState} (key : RequestKey)
      (live : ∃ e ∈ s.requests, e.key = key ∧ e.status = .pending)
      (handleCurrent : HandlePresent s key.handleId key.generation) :
      IoSeamStep (.cancelRequested key) s (s.setRequestStatus key .cancelRequested)
  | winCancel {s : IoSeamState} (key : RequestKey)
      (live : ∃ e ∈ s.requests, e.key = key ∧
        (e.status = .cancelRequested ∨
          (e.status = .pending ∧ ∃ h ∈ s.handles, h.id = key.handleId ∧
            h.generation = key.generation ∧ h.phase = .closing)))
      (handleCurrent : HandlePresent s key.handleId key.generation)
      (freshTerminal : ∀ p ∈ s.terminalEvents, p.1 ≠ key) :
      IoSeamStep (.cancelWon key) s
        { (s.setRequestTerminal key .cancelled false) with
          terminalEvents := s.terminalEvents ++ [(key, .cancelled)] }
  | complete {s : IoSeamState} (key : RequestKey) (kind : IoTerminalKind)
      (live : ∃ e ∈ s.requests, e.key = key ∧ e.status.isPending = true)
      (handleCurrent : HandlePresent s key.handleId key.generation)
      (freshTerminal : ∀ p ∈ s.terminalEvents, p.1 ≠ key)
      (shapeOk : ∀ e ∈ s.requests, e.key = key →
        e.kind.acceptsTerminal kind e.bound = true)
      (childOk : ∀ child, kind = .acceptCompleted child → s.ChildFreshOrReserved child) :
      IoSeamStep (.terminal key kind) s
        { (s.setRequestTerminal key kind true) with
          reservedChildren :=
            (match kind with
             | .acceptCompleted child =>
                 s.reservedChildren.filter (fun c => decide (c ≠ child))
             | _ => s.reservedChildren)
          terminalEvents := s.terminalEvents ++ [(key, kind)] }
  | closeHandlePending {s : IoSeamState} {hid : HandleId} {gen : Generation}
      (openPhase : HandleOpenPhase s hid gen)
      (live : s.hasLiveRequests hid = true)
      (noReadiness : ∀ r ∈ s.readiness,
        ¬ (r.handleId = hid ∧ r.generation = gen ∧ r.active = true)) :
      IoSeamStep (.handleClosing hid gen) s
        { s with handles := s.handles.map (fun h =>
            if h.id = hid ∧ h.generation = gen then { h with phase := .closing } else h) }
  | closeHandleEmpty {s : IoSeamState} {hid : HandleId} {gen : Generation}
      (openPhase : HandleOpenPhase s hid gen)
      (empty : s.hasLiveRequests hid = false)
      (noReadiness : ∀ r ∈ s.readiness,
        ¬ (r.handleId = hid ∧ r.generation = gen ∧ r.active = true)) :
      IoSeamStep (.handleClosed hid gen) s
        { s with handles := s.handles.map (fun h =>
            if h.id = hid ∧ h.generation = gen then { h with phase := .closed } else h) }
  | settleHandle {s : IoSeamState} {hid : HandleId} {gen : Generation}
      (closingPhase : HandleClosingPhase s hid gen)
      (empty : s.hasLiveRequests hid = false)
      (noReadiness : ∀ r ∈ s.readiness,
        ¬ (r.handleId = hid ∧ r.generation = gen ∧ r.active = true)) :
      IoSeamStep (.handleClosed hid gen) s
        { s with handles := s.handles.map (fun h =>
            if h.id = hid ∧ h.generation = gen then { h with phase := .closed } else h) }
  | armTimer {s : IoSeamState} {tid : TimerId} {gen : Generation} {tok : TokenId}
      {duration : Nat} (freshGen : ∀ t ∈ s.timers, t.id = tid → t.generation.val < gen.val) :
      IoSeamStep (.timerArmed tid gen tok (s.clock + duration)) s
        { s with timers :=
            (s.timers.filter (fun t => decide (t.id ≠ tid))) ++
              [{ id := tid, generation := gen, tokenId := tok, due := s.clock + duration,
                 armed := true, fired := false }] }
  | fireTimer {s : IoSeamState} {tid : TimerId} {gen : Generation}
      (armed : ∃ t ∈ s.timers,
        t.id = tid ∧ t.generation = gen ∧ t.armed = true ∧ t.fired = false ∧
          t.due ≤ s.clock) :
      IoSeamStep (.timerFired tid gen) s
        { s with timers := s.timers.map (fun t =>
            if t.id = tid ∧ t.generation = gen ∧ t.fired = false
              then { t with armed := false, fired := true } else t) }
  | cancelTimer {s : IoSeamState} {tid : TimerId} {gen : Generation} {tok : TokenId}
      (armed : ∃ t ∈ s.timers, t.id = tid ∧ t.generation = gen ∧ t.tokenId = tok ∧
        t.armed = true) :
      IoSeamStep (.timerCancelled tid gen tok) s
        { s with timers := s.timers.map (fun t =>
            if t.id = tid ∧ t.generation = gen ∧ t.tokenId = tok then
              { t with armed := false } else t) }
  | wakeCrossThread (s : IoSeamState) :
      IoSeamStep .loopWakeQueued s
        { s with loopWakePending := true,
                 loopWakeCoalesced :=
                   (if s.loopWakePending = true then s.loopWakeCoalesced + 1
                    else s.loopWakeCoalesced) }
  | drainLoopWake {s : IoSeamState} (pending : s.loopWakePending = true) :
      IoSeamStep .loopWakeDrained s { s with loopWakePending := false }
  | releaseBuffer {s : IoSeamState} (key : RequestKey)
      (terminal : ∃ e ∈ s.requests, e.key = key ∧ e.status.isTerminal = true ∧
        e.physicalAck = true ∧ e.bufferReleased = false) :
      IoSeamStep (.bufferReleased key) s (s.setBufferReleased key)
  | ackBackendCompletion {s : IoSeamState} (key : RequestKey)
      (terminal : ∃ e ∈ s.requests, e.key = key ∧ e.status.isTerminal = true ∧
        e.physicalAck = false) :
      IoSeamStep (.backendAcknowledged key) s (s.setPhysicalAck key)
  | retireBackend {s : IoSeamState} (key : RequestKey)
      (released : ∃ e ∈ s.requests, e.key = key ∧ e.status.isTerminal = true ∧
        e.bufferReleased = true ∧ e.backendRetired = false) :
      IoSeamStep (.backendRetired key) s (s.setBackendRetired key)
  | advanceClock (s : IoSeamState) (n : Nat) :
      IoSeamStep (.clockAdvanced n) s { s with clock := s.clock + n }

/-- Outcome well-formedness: an immediate refusal leaves the state unchanged with a refusal
event; an admitted outcome is an actual identity-keyed seam transition. -/
def SeamOutcome.WellFormed (before : IoSeamState) (o : SeamOutcome) : Prop :=
  (o.admitted = false ∧ o.state = before ∧ ∃ r : RefusalClass, o.event = .refused r) ∨
  (o.admitted = true ∧ IoSeamStep o.event before o.state)

/-- Request-table and terminal-event invariant. Accepted keys are distinct; terminal event keys
are distinct; buffer release and backend retirement happen only after a terminal event; backend
retirement happens only after buffer release (no use after release). -/
structure IoSeamInv (s : IoSeamState) : Prop where
  requests_nodup : (s.requests.map (fun e => e.key)).Nodup
  terminals_nodup : (s.terminalEvents.map Prod.fst).Nodup
  buffer_release_terminal : ∀ e ∈ s.requests, e.bufferReleased = true → e.status.isTerminal = true
  retired_terminal : ∀ e ∈ s.requests, e.backendRetired = true → e.status.isTerminal = true
  retired_buffer_released : ∀ e ∈ s.requests,
    e.backendRetired = true → e.bufferReleased = true
  handles_id_unique : (s.handles.map IoHandleEntry.id).Nodup

theorem ioSeamInitial_inv : IoSeamInv ioSeamInitial := by
  refine ⟨by decide, by decide, by decide, by decide, by decide, by decide⟩

private theorem io_nodup_append_single {α : Type} [DecidableEq α] {l : List α} {x : α}
    (h : l.Nodup) (fresh : x ∉ l) : (l ++ [x]).Nodup := by
  rw [List.nodup_append]
  refine ⟨h, by simp, ?_⟩
  intro a ha b hb
  simp at hb
  subst hb
  intro heq
  exact fresh (heq ▸ ha)

private theorem map_setRequestStatus_keys (l : List IoRequestEntry) (key : RequestKey)
    (status : IoRequestStatus) :
    ((l.map (fun e => if e.key = key ∧ e.status.isTerminal = false
        then { e with status := status } else e)).map (fun e => e.key)) =
      l.map (fun e => e.key) := by
  induction l with
  | nil => rfl
  | cons e es ih =>
      by_cases h : e.key = key ∧ e.status.isTerminal = false <;> simp [h, ih]

private theorem map_setRequestTerminal_keys (l : List IoRequestEntry) (key : RequestKey)
    (kind : IoTerminalKind) (ack : Bool) :
    ((l.map (fun e => if e.key = key ∧ e.status.isTerminal = false
        then { e with status := .terminal kind, physicalAck := ack }
        else e)).map (fun e => e.key)) = l.map (fun e => e.key) := by
  induction l with
  | nil => rfl
  | cons e es ih =>
      by_cases h : e.key = key ∧ e.status.isTerminal = false <;> simp [h, ih]

private theorem map_setPhysicalAck_keys (l : List IoRequestEntry) (key : RequestKey) :
    ((l.map (fun e => if e.key = key ∧ e.status.isTerminal = true ∧ e.physicalAck = false
        then { e with physicalAck := true } else e)).map (fun e => e.key)) =
      l.map (fun e => e.key) := by
  induction l with
  | nil => rfl
  | cons e es ih =>
      by_cases h : e.key = key ∧ e.status.isTerminal = true ∧ e.physicalAck = false <;>
        simp [h, ih]

private theorem map_setBufferReleased_keys (l : List IoRequestEntry) (key : RequestKey) :
    ((l.map (fun e => if e.key = key ∧ e.status.isTerminal = true
        then { e with bufferReleased := true } else e)).map (fun e => e.key)) =
      l.map (fun e => e.key) := by
  induction l with
  | nil => rfl
  | cons e es ih =>
      by_cases h : e.key = key ∧ e.status.isTerminal = true <;> simp [h, ih]

private theorem map_setBackendRetired_keys (l : List IoRequestEntry) (key : RequestKey) :
    ((l.map (fun e => if e.key = key ∧ e.status.isTerminal = true ∧ e.bufferReleased = true
        then { e with backendRetired := true } else e)).map (fun e => e.key)) =
      l.map (fun e => e.key) := by
  induction l with
  | nil => rfl
  | cons e es ih =>
      by_cases h : e.key = key ∧ e.status.isTerminal = true ∧ e.bufferReleased = true <;>
        simp [h, ih]

private theorem map_handles_id_of_id_preserving {l : List IoHandleEntry}
    {f : IoHandleEntry → IoHandleEntry} (hf : ∀ h, (f h).id = h.id) :
    (l.map f).map IoHandleEntry.id = l.map IoHandleEntry.id := by
  induction l with
  | nil => rfl
  | cons h hs ih => simp [List.map, hf h, ih]

private theorem nodup_map_eq {α : Type} {β : Type} {f : α → β} {l : List α}
    (h : (l.map f).Nodup) {a b : α} (ha : a ∈ l) (hb : b ∈ l) (hf : f a = f b) : a = b := by
  induction l with
  | nil => cases ha
  | cons x xs ih =>
      simp only [List.map_cons, List.nodup_cons] at h
      rcases h with ⟨hnot, hnd⟩
      simp only [List.mem_cons] at ha hb
      rcases ha with rfl | ha
      · rcases hb with rfl | hb
        · rfl
        · exfalso
          apply hnot
          rw [hf]
          exact List.mem_map.mpr ⟨b, hb, rfl⟩
      · rcases hb with rfl | hb
        · exfalso
          apply hnot
          rw [← hf]
          exact List.mem_map.mpr ⟨a, ha, rfl⟩
        · exact ih hnd ha hb

private theorem hasDuplicateHandleId_false_of_nodup {s : IoSeamState}
    (h : (s.handles.map IoHandleEntry.id).Nodup) : s.hasDuplicateHandleId = false := by
  cases hd : s.hasDuplicateHandleId with
  | false => rfl
  | true =>
      exfalso
      unfold IoSeamState.hasDuplicateHandleId at hd
      rcases (List.any_eq_true.mp hd) with ⟨h1, hm1, hinner⟩
      rcases (List.any_eq_true.mp hinner) with ⟨h2, hm2, hp⟩
      rcases of_decide_eq_true hp with ⟨hidEq, hne⟩
      exact hne (nodup_map_eq h hm1 hm2 hidEq)

private theorem io_inv_preserve_nodup {s t : IoSeamState} (h : IoSeamInv s)
    (hreq : t.requests = s.requests) (htev : t.terminalEvents = s.terminalEvents)
    (hhid : (t.handles.map IoHandleEntry.id).Nodup) :
    IoSeamInv t := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · rw [hreq]; exact h.requests_nodup
  · rw [htev]; exact h.terminals_nodup
  · intro e he hflag; rw [hreq] at he; exact h.buffer_release_terminal e he hflag
  · intro e he hflag; rw [hreq] at he; exact h.retired_terminal e he hflag
  · intro e he hflag; rw [hreq] at he; exact h.retired_buffer_released e he hflag
  · exact hhid

private theorem io_inv_preserve {s t : IoSeamState} (h : IoSeamInv s)
    (hreq : t.requests = s.requests) (htev : t.terminalEvents = s.terminalEvents)
    (hids : t.handles.map IoHandleEntry.id = s.handles.map IoHandleEntry.id) :
    IoSeamInv t :=
  io_inv_preserve_nodup h hreq htev (by rw [hids]; exact h.handles_id_unique)

private theorem ioSeam_step_inv {ev : SeamEvent} {s t : IoSeamState} (st : IoSeamStep ev s t)
    (h : IoSeamInv s) : IoSeamInv t := by
  cases st with
  | @registerHandle _ hid gen fresh notReserved =>
      refine io_inv_preserve_nodup h rfl rfl ?_
      have hmap : (({ s with handles := s.handles ++
          [{ id := hid, generation := gen, phase := .open, isListener := false,
             isStream := false, bound := false }] } : IoSeamState).handles.map
            IoHandleEntry.id) = s.handles.map IoHandleEntry.id ++ [hid] := by simp
      rw [hmap]
      exact io_nodup_append_single h.handles_id_unique (by
        intro hm
        rcases List.mem_map.mp hm with ⟨hh, hhMem, hhid⟩
        exact fresh hh hhMem hhid)
  | reserveChild fresh notReserved => exact io_inv_preserve h rfl rfl rfl
  | @reuseHandle _ hid _newGen present =>
      refine io_inv_preserve h rfl rfl ?_
      apply map_handles_id_of_id_preserving
      intro hh
      by_cases hc : hh.id = hid <;> simp [hc]
  | registerReadiness openHandle fresh => exact io_inv_preserve h rfl rfl rfl
  | cancelReadiness active => exact io_inv_preserve h rfl rfl rfl
  | observeReadiness active present => exact io_inv_preserve h rfl rfl rfl
  | submit openHandle fresh notClosed bounded =>
      refine ⟨?_, h.terminals_nodup, ?_, ?_, ?_, h.handles_id_unique⟩
      · simp only [List.map_append, List.map_cons, List.map_nil]
        exact io_nodup_append_single h.requests_nodup
          (by intro hm; rcases List.mem_map.mp hm with ⟨e, he, hk⟩;
              exact fresh e he (by rw [hk]))
      · intro e he hflag
        simp only [List.mem_append, List.mem_singleton] at he
        rcases he with he | rfl
        · exact h.buffer_release_terminal e he hflag
        · cases hflag
      · intro e he hflag
        simp only [List.mem_append, List.mem_singleton] at he
        rcases he with he | rfl
        · exact h.retired_terminal e he hflag
        · cases hflag
      · intro e he hflag
        simp only [List.mem_append, List.mem_singleton] at he
        rcases he with he | rfl
        · exact h.retired_buffer_released e he hflag
        · cases hflag
  | requestCancel key live handleCurrent =>
      refine ⟨by
        change ((s.requests.map (fun e => if e.key = key ∧ e.status.isTerminal = false
          then { e with status := .cancelRequested } else e)).map (fun e => e.key)).Nodup
        rw [map_setRequestStatus_keys s.requests key .cancelRequested]
        exact h.requests_nodup,
        h.terminals_nodup, ?_, ?_, ?_, h.handles_id_unique⟩
      · intro e he hflag
        simp only [IoSeamState.setRequestStatus, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · rw [if_pos hcond] at hflag ⊢
          have ht := h.buffer_release_terminal e0 he0 hflag
          rw [hcond.2] at ht
          cases ht
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.buffer_release_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setRequestStatus, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · rw [if_pos hcond] at hflag ⊢
          have ht := h.retired_terminal e0 he0 hflag
          rw [hcond.2] at ht
          cases ht
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setRequestStatus, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · rw [if_pos hcond] at hflag ⊢
          have hb := h.retired_buffer_released e0 he0 hflag
          have ht := h.buffer_release_terminal e0 he0 hb
          rw [hcond.2] at ht
          cases ht
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
  | submitTyped openHandle fresh notClosed bounded =>
      refine ⟨?_, h.terminals_nodup, ?_, ?_, ?_, h.handles_id_unique⟩
      · simp only [List.map_append, List.map_cons, List.map_nil]
        exact io_nodup_append_single h.requests_nodup
          (by intro hm; rcases List.mem_map.mp hm with ⟨e, he, hk⟩;
              exact fresh e he (by rw [hk]))
      · intro e he hflag
        simp only [List.mem_append, List.mem_singleton] at he
        rcases he with he | rfl
        · exact h.buffer_release_terminal e he hflag
        · cases hflag
      · intro e he hflag
        simp only [List.mem_append, List.mem_singleton] at he
        rcases he with he | rfl
        · exact h.retired_terminal e he hflag
        · cases hflag
      · intro e he hflag
        simp only [List.mem_append, List.mem_singleton] at he
        rcases he with he | rfl
        · exact h.retired_buffer_released e he hflag
        · cases hflag
  | winCancel key live handleCurrent freshTerminal =>
      refine ⟨?_, ?_, ?_, ?_, ?_, h.handles_id_unique⟩
      · change ((s.requests.map (fun e => if e.key = key ∧ e.status.isTerminal = false
          then { e with status := .terminal .cancelled, physicalAck := false }
          else e)).map (fun e => e.key)).Nodup
        rw [map_setRequestTerminal_keys]; exact h.requests_nodup
      · simp only [List.map_append, List.map_cons, List.map_nil]
        exact io_nodup_append_single h.terminals_nodup
          (by intro hm; rcases List.mem_map.mp hm with ⟨p, hp, hk⟩;
              exact freshTerminal p hp hk)
      · intro e he hflag
        simp only [IoSeamState.setRequestTerminal, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · rw [if_pos hcond] at hflag
          have ht := h.buffer_release_terminal e0 he0 hflag
          rw [hcond.2] at ht; cases ht
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.buffer_release_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setRequestTerminal, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · rw [if_pos hcond] at hflag
          have ht := h.retired_terminal e0 he0 hflag
          rw [hcond.2] at ht; cases ht
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setRequestTerminal, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · simp only [if_pos hcond] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
  | complete key kind live handleCurrent freshTerminal shapeOk childOk =>
      refine ⟨?_, ?_, ?_, ?_, ?_, h.handles_id_unique⟩
      · change ((s.requests.map (fun e => if e.key = key ∧ e.status.isTerminal = false
          then { e with status := .terminal kind, physicalAck := true }
          else e)).map (fun e => e.key)).Nodup
        rw [map_setRequestTerminal_keys]; exact h.requests_nodup
      · simp only [List.map_append, List.map_cons, List.map_nil]
        exact io_nodup_append_single h.terminals_nodup
          (by intro hm; rcases List.mem_map.mp hm with ⟨p, hp, hk⟩;
              exact freshTerminal p hp hk)
      · intro e he hflag
        simp only [IoSeamState.setRequestTerminal, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · rw [if_pos hcond] at hflag
          have ht := h.buffer_release_terminal e0 he0 hflag
          rw [hcond.2] at ht; cases ht
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.buffer_release_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setRequestTerminal, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · rw [if_pos hcond] at hflag
          have ht := h.retired_terminal e0 he0 hflag
          rw [hcond.2] at ht; cases ht
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setRequestTerminal, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
        · simp only [if_pos hcond] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
  | @closeHandlePending _ hid gen openPhase live noReadiness =>
      refine io_inv_preserve h rfl rfl ?_
      apply map_handles_id_of_id_preserving
      intro hh
      by_cases hc : hh.id = hid ∧ hh.generation = gen <;> simp [hc]
  | @closeHandleEmpty _ hid gen openPhase empty noReadiness =>
      refine io_inv_preserve h rfl rfl ?_
      apply map_handles_id_of_id_preserving
      intro hh
      by_cases hc : hh.id = hid ∧ hh.generation = gen <;> simp [hc]
  | @settleHandle _ hid gen closingPhase empty noReadiness =>
      refine io_inv_preserve h rfl rfl ?_
      apply map_handles_id_of_id_preserving
      intro hh
      by_cases hc : hh.id = hid ∧ hh.generation = gen <;> simp [hc]
  | armTimer freshGen => exact io_inv_preserve h rfl rfl rfl
  | fireTimer armed => exact io_inv_preserve h rfl rfl rfl
  | cancelTimer armed => exact io_inv_preserve h rfl rfl rfl
  | wakeCrossThread s => exact io_inv_preserve h rfl rfl rfl
  | drainLoopWake pending => exact io_inv_preserve h rfl rfl rfl
  | ackBackendCompletion key terminal =>
      refine ⟨by
        change ((s.requests.map (fun e => if e.key = key ∧ e.status.isTerminal = true ∧
          e.physicalAck = false then { e with physicalAck := true } else e)).map
            (fun e => e.key)).Nodup
        rw [map_setPhysicalAck_keys]; exact h.requests_nodup,
        h.terminals_nodup, ?_, ?_, ?_, h.handles_id_unique⟩
      · intro e he hflag
        simp only [IoSeamState.setPhysicalAck, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true ∧ e0.physicalAck = false
        · simp only [hcond, ite_true] at hflag ⊢
          exact h.buffer_release_terminal e0 he0 hflag
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.buffer_release_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setPhysicalAck, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true ∧ e0.physicalAck = false
        · simp only [hcond, ite_true] at hflag ⊢
          exact h.retired_terminal e0 he0 hflag
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setPhysicalAck, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true ∧ e0.physicalAck = false
        · simp only [hcond, ite_true] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
  | releaseBuffer key terminal =>
      refine ⟨?_, h.terminals_nodup, ?_, ?_, ?_, h.handles_id_unique⟩
      · change ((s.requests.map (fun e => if e.key = key ∧ e.status.isTerminal = true
          then { e with bufferReleased := true } else e)).map (fun e => e.key)).Nodup
        rw [map_setBufferReleased_keys]; exact h.requests_nodup
      · intro e he hflag
        simp only [IoSeamState.setBufferReleased, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true
        · simp [hcond]
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.buffer_release_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setBufferReleased, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true
        · simp only [hcond, ite_true] at hflag
          simp only [hcond, ite_true]
          -- the flag was true before the release
          exact h.retired_terminal e0 he0 (by
            by_cases hr : e0.backendRetired = true
            · exact hr
            · simp [hr] at hflag)
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setBufferReleased, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true
        · rw [if_pos hcond] at hflag ⊢
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
  | retireBackend key released =>
      refine ⟨?_, h.terminals_nodup, ?_, ?_, ?_, h.handles_id_unique⟩
      · change ((s.requests.map (fun e => if e.key = key ∧ e.status.isTerminal = true ∧
          e.bufferReleased = true then { e with backendRetired := true } else e)).map
            (fun e => e.key)).Nodup
        rw [map_setBackendRetired_keys]; exact h.requests_nodup
      · intro e he hflag
        simp only [IoSeamState.setBackendRetired, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true ∧
            e0.bufferReleased = true
        · simp [hcond]
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.buffer_release_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setBackendRetired, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true ∧
            e0.bufferReleased = true
        · simp [hcond]
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_terminal e0 he0 hflag
      · intro e he hflag
        simp only [IoSeamState.setBackendRetired, List.mem_map] at he
        rcases he with ⟨e0, he0, rfl⟩
        by_cases hcond : e0.key = key ∧ e0.status.isTerminal = true ∧
            e0.bufferReleased = true
        · simp [hcond]
        · simp only [hcond, ite_false] at hflag ⊢
          exact h.retired_buffer_released e0 he0 hflag
  | advanceClock s n => exact io_inv_preserve h rfl rfl rfl

inductive IoSeamReachable : IoSeamState → Prop where
  | init : IoSeamReachable ioSeamInitial
  | step {ev : SeamEvent} {s t : IoSeamState} :
      IoSeamReachable s → IoSeamStep ev s t → IoSeamReachable t

theorem ioSeam_reachable_inv {s : IoSeamState} (h : IoSeamReachable s) : IoSeamInv s := by
  induction h with
  | init => exact ioSeamInitial_inv
  | step _ st ih => exact ioSeam_step_inv st ih

theorem ioSeam_handles_id_unique {s : IoSeamState} (h : IoSeamReachable s) :
    (s.handles.map IoHandleEntry.id).Nodup :=
  (ioSeam_reachable_inv h).handles_id_unique

theorem ioSeam_no_duplicate_handle_id {s : IoSeamState} (h : IoSeamReachable s) :
    s.hasDuplicateHandleId = false :=
  hasDuplicateHandleId_false_of_nodup (ioSeam_handles_id_unique h)

private theorem hasLiveRequests_true_iff {s : IoSeamState} {hid : HandleId} :
    s.hasLiveRequests hid = true ↔
      ∃ e ∈ s.requests, e.key.handleId = hid ∧ e.status.isPending = true := by
  unfold IoSeamState.hasLiveRequests
  rw [List.any_eq_true]
  constructor
  · rintro ⟨e, he, hd⟩
    rcases of_decide_eq_true hd with ⟨hk, hp⟩
    exact ⟨e, he, hk, hp⟩
  · rintro ⟨e, he, hk, hp⟩
    exact ⟨e, he, by simp [hk, hp]⟩

private theorem hasLiveRequests_false_iff {s : IoSeamState} {hid : HandleId} :
    s.hasLiveRequests hid = false ↔
      ¬ ∃ e ∈ s.requests, e.key.handleId = hid ∧ e.status.isPending = true := by
  constructor
  · intro hf hex; have ht := hasLiveRequests_true_iff.mpr hex; rw [hf] at ht; cases ht
  · intro hn
    cases hv : s.hasLiveRequests hid with
    | false => rfl
    | true => exact absurd (hasLiveRequests_true_iff.mp hv) hn

private theorem hasLiveRequests_of_map {s : IoSeamState} {hid : HandleId}
    (f : IoRequestEntry → IoRequestEntry)
    (hkey : ∀ e, (f e).key.handleId = e.key.handleId)
    (hpend : ∀ e, (f e).status.isPending = true → e.status.isPending = true)
    (ht : ({ s with requests := s.requests.map f } : IoSeamState).hasLiveRequests hid = true) :
    s.hasLiveRequests hid = true := by
  rw [hasLiveRequests_true_iff] at ht ⊢
  rcases ht with ⟨e, he, hk, hp⟩
  simp only [List.mem_map] at he
  rcases he with ⟨e0, he0, rfl⟩
  exact ⟨e0, he0, by rw [hkey e0] at hk; exact hk, hpend e0 hp⟩

private theorem hasLiveRequests_of_append {s : IoSeamState} {hid : HandleId}
    {e : IoRequestEntry} {rest : List IoRequestEntry}
    (hreq : ({ s with requests := s.requests ++ [e] } : IoSeamState).requests = s.requests ++ [e])
    (ht : ({ s with requests := s.requests ++ [e] } : IoSeamState).hasLiveRequests hid = true) :
    s.hasLiveRequests hid = true ∨ (e.key.handleId = hid ∧ e.status.isPending = true) := by
  rw [hasLiveRequests_true_iff] at ht
  rcases ht with ⟨x, hx, hk, hp⟩
  simp only [List.mem_append, List.mem_singleton] at hx
  rcases hx with hx | rfl
  · exact Or.inl (hasLiveRequests_true_iff.mpr ⟨x, hx, hk, hp⟩)
  · exact Or.inr ⟨hk, hp⟩

/-- Strong reachability invariant: beyond `IoSeamInv`, a closed handle has no live request and
a submission is refused when a handle with the submission id is already closed. -/
structure IoSeamClosedInv (s : IoSeamState) : Prop where
  seam : IoSeamInv s
  closed_no_live : ∀ h ∈ s.handles, h.phase = .closed → s.hasLiveRequests h.id = false

theorem ioSeamInitial_closed_inv : IoSeamClosedInv ioSeamInitial := by
  refine ⟨ioSeamInitial_inv, ?_⟩
  intro h hh hc
  simp [ioSeamInitial] at hh

private theorem ioSeam_closed_step_inv {ev : SeamEvent} {s t : IoSeamState}
    (st : IoSeamStep ev s t) (h : IoSeamClosedInv s) : IoSeamClosedInv t := by
  have hbase := ioSeam_step_inv st h.seam
  refine ⟨hbase, ?_⟩
  cases st with
  | registerHandle fresh notReserved =>
      intro hh hmem hclosed
      simp only [List.mem_append, List.mem_singleton] at hmem
      rcases hmem with hmem | rfl
      · exact h.closed_no_live hh hmem hclosed
      · cases hclosed
  | reserveChild fresh notReserved =>
      intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | @reuseHandle s0 hid newGen present =>
      intro hh hmem hclosed
      simp only [List.mem_map] at hmem
      rcases hmem with ⟨h0, h0mem, rfl⟩
      by_cases hidEq : h0.id = hid
      · simp [hidEq] at hclosed
      · simp only [hidEq, ite_false] at hclosed ⊢
        exact h.closed_no_live h0 h0mem hclosed
  | registerReadiness openHandle fresh =>
      intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | cancelReadiness active =>
      intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | observeReadiness active present =>
      intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | @submit s0 key bound openHandle fresh notClosed bounded =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      rw [hasLiveRequests_false_iff] at hf ⊢
      intro hex
      rcases hex with ⟨e, he, hk, hp⟩
      simp only [List.mem_append, List.mem_singleton] at he
      rcases he with he | rfl
      · exact hf ⟨e, he, hk, hp⟩
      · exact notClosed hh hmem hk.symm hclosed
  | @submitTyped s0 key kind bound openHandle fresh notClosed bounded =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      rw [hasLiveRequests_false_iff] at hf ⊢
      intro hex
      rcases hex with ⟨e, he, hk, hp⟩
      simp only [List.mem_append, List.mem_singleton] at he
      rcases he with he | rfl
      · exact hf ⟨e, he, hk, hp⟩
      · exact notClosed hh hmem hk.symm hclosed
  | requestCancel key live handleCurrent =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      cases hv : (s.setRequestStatus key .cancelRequested).hasLiveRequests hh.id with
      | false => rfl
      | true =>
          have hs := hasLiveRequests_of_map (s := s) (hid := hh.id)
            (fun e => if e.key = key ∧ e.status.isTerminal = false
              then { e with status := .cancelRequested } else e)
            (by intro e; by_cases hcond : e.key = key ∧ e.status.isTerminal = false <;>
                  simp [hcond]) ?_ hv
          · rw [hf] at hs; cases hs
          · intro e hp
            by_cases hcond : e.key = key ∧ e.status.isTerminal = false
            · cases hst : e.status with
              | pending => simp [hst, IoRequestStatus.isPending]
              | cancelRequested => simp [hst, IoRequestStatus.isPending]
              | terminal k => simp [hst, IoRequestStatus.isTerminal] at hcond
            · simp only [hcond, ite_false] at hp; exact hp
  | winCancel key live handleCurrent freshTerminal =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      cases hv : ({ (s.setRequestTerminal key .cancelled false) with
          terminalEvents := s.terminalEvents ++ [(key, .cancelled)] } : IoSeamState).hasLiveRequests hh.id with
      | false => rfl
      | true =>
          have hs := hasLiveRequests_of_map (s := s) (hid := hh.id)
            (fun e => if e.key = key ∧ e.status.isTerminal = false
              then { e with status := .terminal .cancelled, physicalAck := false } else e)
            (by intro e; by_cases hcond : e.key = key ∧ e.status.isTerminal = false <;>
                  simp [hcond]) ?_ hv
          · rw [hf] at hs; cases hs
          · intro e hp
            by_cases hcond : e.key = key ∧ e.status.isTerminal = false
            · simp [hcond, IoRequestStatus.isPending] at hp
            · simpa [hcond] using hp
  | complete key kind live handleCurrent freshTerminal shapeOk childOk =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      change ((s.setRequestTerminal key kind true).hasLiveRequests hh.id) = false
      cases hv : ((s.setRequestTerminal key kind true).hasLiveRequests hh.id) with
      | false => rfl
      | true =>
          have hs := hasLiveRequests_of_map (s := s) (hid := hh.id)
            (fun e => if e.key = key ∧ e.status.isTerminal = false
              then { e with status := .terminal kind, physicalAck := true } else e)
            (by intro e; by_cases hcond : e.key = key ∧ e.status.isTerminal = false <;>
                  simp [hcond]) ?_ hv
          · rw [hf] at hs; cases hs
          · intro e hp
            by_cases hcond : e.key = key ∧ e.status.isTerminal = false
            · simp [hcond, IoRequestStatus.isPending] at hp
            · simpa [hcond] using hp
  | @closeHandlePending s0 hid gen openPhase live noReadiness =>
      intro hh hmem hclosed
      simp only [List.mem_map] at hmem
      rcases hmem with ⟨h0, h0mem, rfl⟩
      by_cases hcond : h0.id = hid ∧ h0.generation = gen
      · simp [hcond] at hclosed
      · simp only [hcond, ite_false] at hclosed ⊢
        exact h.closed_no_live h0 h0mem hclosed
  | @closeHandleEmpty s0 hid gen openPhase empty noReadiness =>
      intro hh hmem hclosed
      simp only [List.mem_map] at hmem
      rcases hmem with ⟨h0, h0mem, rfl⟩
      by_cases hcond : h0.id = hid ∧ h0.generation = gen
      · simp only [hcond, ite_true] at hclosed
        have hidEq : h0.id = hid := hcond.1
        have hgenEq : h0.generation = gen := hcond.2
        simpa [IoSeamState.hasLiveRequests, hidEq, hgenEq] using empty
      · simp only [hcond, ite_false] at hclosed ⊢
        exact h.closed_no_live h0 h0mem hclosed
  | @settleHandle s0 hid gen closingPhase empty noReadiness =>
      intro hh hmem hclosed
      simp only [List.mem_map] at hmem
      rcases hmem with ⟨h0, h0mem, rfl⟩
      by_cases hcond : h0.id = hid ∧ h0.generation = gen
      · simp only [hcond, ite_true] at hclosed
        have hidEq : h0.id = hid := hcond.1
        have hgenEq : h0.generation = gen := hcond.2
        simpa [IoSeamState.hasLiveRequests, hidEq, hgenEq] using empty
      · simp only [hcond, ite_false] at hclosed ⊢
        exact h.closed_no_live h0 h0mem hclosed
  | armTimer freshGen => intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | fireTimer armed => intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | cancelTimer armed => intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | wakeCrossThread s0 => intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | drainLoopWake pending => intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed
  | releaseBuffer key terminal =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      cases hv : (s.setBufferReleased key).hasLiveRequests hh.id with
      | false => rfl
      | true =>
          have hs := hasLiveRequests_of_map (s := s) (hid := hh.id)
            (fun e => if e.key = key ∧ e.status.isTerminal = true then { e with bufferReleased := true } else e)
            (by intro e; by_cases hcond : e.key = key ∧ e.status.isTerminal = true <;> simp [hcond])
            ?_ hv
          · rw [hf] at hs; cases hs
          · intro e hp; by_cases hcond : e.key = key ∧ e.status.isTerminal = true
            · simpa [hcond] using hp
            · simpa [hcond] using hp
  | ackBackendCompletion key terminal =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      cases hv : (s.setPhysicalAck key).hasLiveRequests hh.id with
      | false => rfl
      | true =>
          have hs := hasLiveRequests_of_map (s := s) (hid := hh.id)
            (fun e => if e.key = key ∧ e.status.isTerminal = true ∧ e.physicalAck = false
              then { e with physicalAck := true } else e)
            (by intro e; by_cases hcond : e.key = key ∧ e.status.isTerminal = true ∧ e.physicalAck = false <;>
                  simp [hcond]) ?_ hv
          · rw [hf] at hs; cases hs
          · intro e hp; by_cases hcond : e.key = key ∧ e.status.isTerminal = true ∧ e.physicalAck = false
            · simpa [hcond] using hp
            · simpa [hcond] using hp
  | retireBackend key released =>
      intro hh hmem hclosed
      have hf := h.closed_no_live hh hmem hclosed
      cases hv : (s.setBackendRetired key).hasLiveRequests hh.id with
      | false => rfl
      | true =>
          have hs := hasLiveRequests_of_map (s := s) (hid := hh.id)
            (fun e => if e.key = key ∧ e.status.isTerminal = true ∧ e.bufferReleased = true
              then { e with backendRetired := true } else e)
            (by intro e; by_cases hcond : e.key = key ∧ e.status.isTerminal = true ∧ e.bufferReleased = true <;>
                  simp [hcond]) ?_ hv
          · rw [hf] at hs; cases hs
          · intro e hp; by_cases hcond : e.key = key ∧ e.status.isTerminal = true ∧ e.bufferReleased = true
            · simpa [hcond] using hp
            · simpa [hcond] using hp
  | advanceClock s0 n => intro hh hmem hclosed; exact h.closed_no_live hh hmem hclosed

theorem ioSeam_closed_inv_reachable {s : IoSeamState} (h : IoSeamReachable s) :
    IoSeamClosedInv s := by
  induction h with
  | init => exact ioSeamInitial_closed_inv
  | step _ st ih => exact ioSeam_closed_step_inv st ih

theorem io_closed_handle_no_pending {s : IoSeamState} (h : IoSeamReachable s)
    {hh : IoHandleEntry} (hhmem : hh ∈ s.handles) (hclosed : hh.phase = .closed) :
    ¬ (∃ e ∈ s.requests, e.key.handleId = hh.id ∧ e.status.isPending = true) := by
  have hinv := ioSeam_closed_inv_reachable h
  have hf := hinv.closed_no_live hh hhmem hclosed
  exact hasLiveRequests_false_iff.mp hf

/-- Discrete count projection of the identity-keyed request table. -/
structure IoCountProjection where
  submitted : Nat
  pending : Nat
  cancelRequested : Nat
  terminal : Nat
  cancelled : Nat
  completed : Nat
deriving DecidableEq, Repr

def IoSeamState.pendingEntries (s : IoSeamState) : List IoRequestEntry :=
  s.requests.filter (fun e => decide e.status.isPending)

def IoSeamState.terminalEntries (s : IoSeamState) : List IoRequestEntry :=
  s.requests.filter (fun e => decide e.status.isTerminal)

def IoSeamState.countProjection (s : IoSeamState) : IoCountProjection :=
  { submitted := s.requests.length
    pending := (s.requests.filter (fun e => decide (e.status = .pending))).length
    cancelRequested :=
      (s.requests.filter (fun e => decide (e.status = .cancelRequested))).length
    terminal := s.terminalEntries.length
    cancelled := (s.requests.filter (fun e =>
      match e.status with | .terminal k => k.isCancelled | _ => false)).length
    completed := (s.requests.filter (fun e =>
      match e.status with | .terminal k => k.isCompleted | _ => false)).length }

private theorem io_request_status_partition (l : List IoRequestEntry) :
    (l.filter (fun e => decide (e.status = .pending))).length +
      (l.filter (fun e => decide (e.status = .cancelRequested))).length +
      (l.filter (fun e => decide e.status.isTerminal)).length = l.length := by
  induction l with
  | nil => rfl
  | cons e es ih =>
      cases hst : e.status with
      | pending =>
          simp [List.filter, hst, IoRequestStatus.isTerminal] at ih ⊢
          omega
      | cancelRequested =>
          simp [List.filter, hst, IoRequestStatus.isTerminal] at ih ⊢
          omega
      | terminal k =>
          simp [List.filter, hst, IoRequestStatus.isTerminal] at ih ⊢
          omega

/-- The count projection of the identity-keyed state conserves submitted requests as the sum of
pending, cancel-requested and terminal identities. -/
theorem io_count_projection_partition (s : IoSeamState) :
    let c := s.countProjection
    c.submitted = c.pending + c.cancelRequested + c.terminal := by
  dsimp only [IoSeamState.countProjection, IoSeamState.terminalEntries]
  have h := io_request_status_partition s.requests
  omega

private theorem io_requests_key_unique {l : List IoRequestEntry}
    (hnd : (l.map (fun e => e.key)).Nodup) {a b : IoRequestEntry}
    (ha : a ∈ l) (hb : b ∈ l) (hk : a.key = b.key) : a = b := by
  induction l generalizing a b with
  | nil => cases ha
  | cons x xs ih =>
      simp only [List.map_cons, List.nodup_cons] at hnd
      rcases hnd with ⟨hnot, hsnd⟩
      simp only [List.mem_cons] at ha hb
      rcases ha with rfl | ha
      · rcases hb with rfl | hb
        · rfl
        · have hmem : b.key ∈ xs.map (fun e => e.key) := List.mem_map.mpr ⟨b, hb, rfl⟩
          exact absurd (hk.symm ▸ hmem) hnot
      · rcases hb with rfl | hb
        · have hmem : a.key ∈ xs.map (fun e => e.key) := List.mem_map.mpr ⟨a, ha, rfl⟩
          exact absurd (hk ▸ hmem) hnot
        · exact ih hsnd ha hb hk

/-- Pending and terminal request identity sets are disjoint in a state satisfying the
request-table invariant. -/
theorem io_pending_terminal_disjoint {s : IoSeamState} (hinv : IoSeamInv s) :
    ∀ key, (∃ e ∈ s.pendingEntries, e.key = key) →
      ¬ (∃ e ∈ s.terminalEntries, e.key = key) := by
  intro key hp ht
  rcases hp with ⟨e1, h1, hk1⟩
  rcases ht with ⟨e2, h2, hk2⟩
  simp only [IoSeamState.pendingEntries, IoSeamState.terminalEntries, List.mem_filter] at h1 h2
  have hreq1 : e1 ∈ s.requests := h1.1
  have hreq2 : e2 ∈ s.requests := h2.1
  have hpend : e1.status.isPending = true := of_decide_eq_true h1.2
  have hterm : e2.status.isTerminal = true := of_decide_eq_true h2.2
  have hsame : e1.key = e2.key := by rw [hk1, hk2]
  have heq := io_requests_key_unique hinv.requests_nodup hreq1 hreq2 hsame
  subst heq
  cases hst : e1.status <;>
    simp [IoRequestStatus.isPending, IoRequestStatus.isTerminal, hst] at hpend hterm

/-- A terminal event for the same request identity is unique: completing an identity leaves it
terminal so no second completion (late or duplicate) has a transition. -/
theorem io_duplicate_terminal_refused {s t : IoSeamState} {key : RequestKey}
    {kind kind' : IoTerminalKind} (h : IoSeamStep (.terminal key kind) s t) :
    ¬ (∃ t', IoSeamStep (.terminal key kind') t t') := by
  intro h2
  cases h with
  | complete key kind live handleCurrent freshTerminal shapeOk childOk =>
      rcases h2 with ⟨t', step'⟩
      cases step' with
      | complete key' kind' live' handleCurrent' freshTerminal' shapeOk' childOk' =>
          rcases live' with ⟨e, he, hkey, hpending⟩
          simp only [IoSeamState.setRequestTerminal, List.mem_map] at he
          rcases he with ⟨e0, he0, rfl⟩
          by_cases hcond : e0.key = key ∧ e0.status.isTerminal = false
          · simp [hcond, IoRequestStatus.isPending] at hpending
          · simp only [hcond, ite_false] at hkey hpending
            cases hst : e0.status with
            | pending =>
                exact hcond ⟨hkey, by simp [hst, IoRequestStatus.isTerminal]⟩
            | cancelRequested =>
                exact hcond ⟨hkey, by simp [hst, IoRequestStatus.isTerminal]⟩
            | terminal k =>
                simp [hst, IoRequestStatus.isPending] at hpending

/-- Stale completion of an identity not in the pending/cancel-requested table is refused. -/
theorem io_stale_identity_completion_refused (s : IoSeamState) (key : RequestKey)
    (kind : IoTerminalKind)
    (absent : ∀ e ∈ s.requests, e.key = key → e.status.isPending = false) :
    ¬ (∃ u, IoSeamStep (.terminal key kind) s u) ∧
      ¬ (∃ u, IoSeamStep (.cancelWon key) s u) := by
  constructor
  · intro h; rcases h with ⟨u, st⟩; cases st with
    | complete _ _ live handleCurrent freshTerminal shapeOk childOk =>
        rcases live with ⟨e, he, hkey, hp⟩
        have := absent e he hkey
        rw [hp] at this; cases this
  · intro h; rcases h with ⟨u, st⟩; cases st with
    | winCancel _ live handleCurrent freshTerminal =>
        rcases live with ⟨e, he, hkey, hauth⟩
        have hp : e.status.isPending = true := by
          rcases hauth with h | ⟨h, _⟩ <;> simp [h, IoRequestStatus.isPending]
        have := absent e he hkey
        rw [hp] at this; cases this

/-- A handle closed with live work is `closing`; new submissions require an open handle at the
key's generation, so a closing or reused-generation handle refuses submission. -/
theorem io_closing_refuses_submission {s : IoSeamState} {key : RequestKey} {bound : Nat}
    (noOpen : ¬ HandleOpen s key.handleId key.generation) :
    ¬ (∃ t', IoSeamStep (.submitted key bound) s t') := by
  intro h
  rcases h with ⟨t', st⟩
  cases st with
  | submit openHandle fresh bounded => exact noOpen openHandle

/-- Readiness observation is non-consuming: it increments the observation count while the
interest remains active and ready to observe again, and no request data is consumed. -/
theorem io_readiness_observation_non_consuming {s t : IoSeamState} {hid : HandleId}
    {gen : Generation} {tok : TokenId}
    (h : IoSeamStep (.readinessObserved hid gen tok) s t)
    (active : ReadinessActive s hid gen tok) :
    t.readiness = s.readiness ∧ t.requests = s.requests ∧
      t.readinessObservations = s.readinessObservations + 1 ∧
      ReadinessActive t hid gen tok := by
  cases h with
  | observeReadiness active' present => exact ⟨rfl, rfl, rfl, active⟩

/-- Write completion bounds: the accepted prefix is at most the total offered length and at most
the request bound; the suffix stays caller-owned (total - prefix). -/
def writeSuffix : Nat → Nat → Nat
  | total, written => total - written

theorem io_write_suffix_ownership (total written : Nat) (le : written ≤ total) :
    written + writeSuffix total written = total := by
  simp [writeSuffix]
  omega

theorem io_clock_advances_only_by_event {ev : SeamEvent} {s t : IoSeamState}
    (h : IoSeamStep ev s t) :
    t.clock = s.clock ∨ ∃ n, ev = .clockAdvanced n ∧ t.clock = s.clock + n := by
  cases h with
  | advanceClock s n => exact Or.inr ⟨n, rfl, rfl⟩
  | registerHandle fresh notReserved => exact Or.inl rfl
  | reserveChild fresh notReserved => exact Or.inl rfl
  | reuseHandle present => exact Or.inl rfl
  | registerReadiness openHandle fresh => exact Or.inl rfl
  | cancelReadiness active => exact Or.inl rfl
  | observeReadiness active present => exact Or.inl rfl
  | submit openHandle fresh notClosed bounded => exact Or.inl rfl
  | submitTyped openHandle fresh notClosed bounded => exact Or.inl rfl
  | requestCancel key live handleCurrent => exact Or.inl rfl
  | winCancel key live handleCurrent freshTerminal => exact Or.inl rfl
  | complete key kind live handleCurrent freshTerminal shapeOk childOk => exact Or.inl rfl
  | closeHandlePending openPhase live noReadiness => exact Or.inl rfl
  | closeHandleEmpty openPhase empty noReadiness => exact Or.inl rfl
  | settleHandle closingPhase empty noReadiness => exact Or.inl rfl
  | armTimer freshGen => exact Or.inl rfl
  | fireTimer armed => exact Or.inl rfl
  | cancelTimer armed => exact Or.inl rfl
  | wakeCrossThread s => exact Or.inl rfl
  | drainLoopWake pending => exact Or.inl rfl
  | releaseBuffer key terminal => exact Or.inl rfl
  | ackBackendCompletion key terminal => exact Or.inl rfl
  | retireBackend key released => exact Or.inl rfl

theorem io_write_prefix_bounds {s t : IoSeamState} {key : RequestKey} {written total : Nat}
    (h : IoSeamStep (.terminal key (.writeCompleted written total)) s t) :
    written ≤ total ∧ ∃ e ∈ s.requests, e.key = key ∧ written ≤ e.bound := by
  cases h with
  | complete _k _kind live handleCurrent freshTerminal shapeOk childOk =>
      rcases live with ⟨e, he, hkey, hp⟩
      have hb := shapeOk e he hkey
      cases hk : e.kind with
      | streamRead => simp [IoRequestKind.acceptsTerminal, hk] at hb
      | listenerAccept => simp [IoRequestKind.acceptsTerminal, hk] at hb
      | streamConnect => simp [IoRequestKind.acceptsTerminal, hk] at hb
      | streamWrite total0 =>
          simp [IoRequestKind.acceptsTerminal, hk] at hb
          rcases hb with ⟨htot, hle, hbound⟩
          subst htot
          exact ⟨hle, ⟨e, he, hkey, hbound⟩⟩

theorem io_clock_monotone_step {ev : SeamEvent} {s t : IoSeamState}
    (h : IoSeamStep ev s t) : s.clock ≤ t.clock := by
  cases h <;> first | exact Nat.le_refl _ | (dsimp only; omega)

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

/-- Abstract capability operations of the event-loop/I/O seam. The seam is backend-neutral: it
names only capabilities and the abstract carrier types below, with no adapter type. Every
operation returns an abstract state transition or immediate refusal over the identity-keyed seam
state; `clockNow` reads the explicit clock state; no operation returns final-looking data. -/
structure TimerKey where
  timerId : TimerId
  generation : Generation
  tokenId : TokenId
deriving DecidableEq, Repr

/-- State-, target-, input- and failure-justified refusal cause validity. `clockNow` never
refuses; `invalid` requires unsupported input; `closed` requires the target handle (at the given
generation, or any generation for `handle`) to be closed or closing; `wouldBlock` and
`backpressure` require a bounded-I/O method and an open target handle at the key's generation;
`busy` requires the target handle to be open or absent at the target generation (or a
timer-cancel/wake target); `attemptFailed` and `unrecoverable` require a claimed external
failure. -/
@[expose] def RefusalCauseValid (st : IoSeamState) (method : CapabilityKind)
    (target : RefusalTarget) (inputSupported : Bool) (externalFailure : Bool)
    (r : RefusalClass) : Bool :=
  match method, r with
  | .clockNow, _ => false
  | _, .invalid => !inputSupported
  | _, .closed =>
      match target with
      | .handleGen h g =>
          match st.handlePhaseAtGen h g with
          | some .closing => true
          | some .closed => true
          | _ => false
      | .handle h => st.handleClosedOrClosingAnyGen h
      | .none => false
  | _, .wouldBlock =>
      (method = .streamRead ∨ method = .streamWrite ∨ method = .listenerAccept) &&
      (match target with
       | .handleGen h g => decide (st.handlePhaseAtGen h g = some .open)
       | _ => false)
  | _, .backpressure =>
      (method = .streamRead ∨ method = .streamWrite ∨ method = .listenerAccept) &&
      (match target with
       | .handleGen h g => decide (st.handlePhaseAtGen h g = some .open)
       | _ => false)
  | _, .busy =>
      (match target with
       | .handleGen h g =>
           match st.handlePhaseAtGen h g with
           | some .closed => false
           | some .closing => false
           | _ => true
       | .handle h => !(st.handleClosedOrClosingAnyGen h)
       | .none => method = .timerCancel ∨ method = .wakeCrossThread)
  | _, .attemptFailed => externalFailure
  | _, .unrecoverable => externalFailure

structure CapabilitySeam
    (Loop Handle Token Listener Stream Bytes : Type) where
  /-- Register readiness interest for a handle; a token-keyed accepted submission or refusal. -/
  readinessRegister : Loop → IoSeamState → Handle → RequestKey → SeamOutcome
  /-- Withdraw a readiness registration before close; a refusal is reported. -/
  readinessCancel : Loop → IoSeamState → Handle → RequestKey → SeamOutcome
  /-- Request cancellation of one submitted request by live key; cancel-requested vs won. -/
  cancel : Loop → IoSeamState → Token → RequestKey → SeamOutcome
  /-- Close a handle: refuses new submissions and settles or refuses pending work. -/
  closeHandle : Loop → IoSeamState → Handle → HandleId → SeamOutcome
  /-- Arm a timer for a token; a duration is in abstract clock units. -/
  timerArm : Loop → IoSeamState → Nat → TimerId → TokenId → SeamOutcome
  /-- Cancel an armed timer. -/
  timerCancel : Loop → IoSeamState → TimerKey → SeamOutcome
  /-- Read the explicit clock state; it is monotone only by clock events, not a scheduler. -/
  clockNow : Loop → IoSeamState → Nat
  /-- Wake the loop from another thread; coalesced in one loop-wake bit. -/
  wakeCrossThread : Loop → IoSeamState → Token → SeamOutcome
  /-- Bind a listener to an abstract address under handle identity. -/
  listenerBind : Loop → IoSeamState → Listener → HandleId → SeamOutcome
  /-- Submit an accept for a listener; token-keyed accepted submission or refusal. -/
  listenerAccept : Loop → IoSeamState → Listener → HandleId → RequestKey → SeamOutcome
  /-- Begin a stream connect; token-keyed accepted submission or refusal. -/
  streamConnect : Loop → IoSeamState → Stream → HandleId → RequestKey → SeamOutcome
  /-- Submit a bounded read into at most `n` bytes; never final-looking data. -/
  streamRead : Loop → IoSeamState → Stream → HandleId → Nat → RequestKey → SeamOutcome
  /-- Submit a write of a byte slice with a prefix bound. -/
  streamWrite : Loop → IoSeamState → Stream → HandleId → Bytes → Nat → RequestKey → SeamOutcome
  /-- Close a stream; subsequent stream operations are refused. -/
  streamClose : Loop → IoSeamState → Stream → HandleId → SeamOutcome

/-- Legal immediate refusal classes per capability method: would-block/backpressure are legal for
bounded I/O operations, not for clock reads or timer operations. -/
@[expose] def legalRefusalFor (method : CapabilityKind) (r : RefusalClass) : Bool :=
  match method with
  | .clockNow => false
  | .streamRead | .streamWrite | .listenerAccept =>
      match r with
      | .wouldBlock | .backpressure | .busy | .closed | .invalid | .attemptFailed | .unrecoverable => true
  | _ =>
      match r with
      | .backpressure | .busy | .closed | .invalid | .attemptFailed | .unrecoverable => true
      | .wouldBlock => false

def SeamOutcome.WellFormedRefusal (before : IoSeamState) (o : SeamOutcome) : Prop :=
  o.admitted = false ∧ o.state = before ∧ ∃ r : RefusalClass, o.event = .refused r

/-- Method-indexed outcome agreement: an admitted result must be an actual seam transition whose
event agrees with the method's input and authoritative handle/token arguments; a refusal must
leave state unchanged with a legal refusal reason for that method and a state-, target-, input-
and external-failure-justified cause. -/
structure OutcomeAgrees (before : IoSeamState) (o : SeamOutcome)
    (method : CapabilityKind) (target : RefusalTarget) (inputSupported : Bool)
    (acceptEvent : SeamEvent -> Prop) : Prop where
  wellFormed : o.WellFormed before
  admitted_event : o.admitted = true -> acceptEvent o.event
  refusal_legal : o.admitted = false ->
    ∃ r : RefusalClass, o.event = .refused r ∧ legalRefusalFor method r = true
  refusal_cause_valid : o.admitted = false ->
    ∃ r : RefusalClass, o.event = .refused r ∧
      RefusalCauseValid before method target inputSupported o.externalFailure r = true

/-- Law restricting a lawful capability seam: every capability outcome is either an immediate
refusal leaving state unchanged with a legal, state/target/input/external-failure-justified
refusal reason or an identity-keyed transition whose event agrees with the method inputs and
authoritative explicit handle/token arguments; `clockNow` returns the explicit clock field;
timer due times equal `st.clock + duration`; submit-style capabilities produce token-keyed
accepted submissions when admitted; and every advertised capability has at least one reachable
accepted input. -/
structure CapabilityLaw {Loop Handle Token Listener Stream Bytes : Type}
    (seam : CapabilitySeam Loop Handle Token Listener Stream Bytes)
    (loop : Loop) (handle : Handle) (token : Token) (listener : Listener)
    (stream : Stream) (bytes : Bytes)
    (handleOf : Handle → HandleId) (listenerOf : Listener → HandleId)
    (streamOf : Stream → HandleId) (tokenOf : Token → TokenId)
    (bytesLength : Bytes → Nat) (reachable : IoSeamState → Prop) : Prop where
  clock_determined : ∀ st, seam.clockNow loop st = st.clock
  readinessRegister_valid : ∀ st h key,
    (seam.readinessRegister loop st h key).WellFormed st
  readinessCancel_valid : ∀ st h key,
    (seam.readinessCancel loop st h key).WellFormed st
  cancel_valid : ∀ st tok key,
    (seam.cancel loop st tok key).WellFormed st
  closeHandle_valid : ∀ st h hid,
    (seam.closeHandle loop st h hid).WellFormed st
  timerArm_valid : ∀ st dur tid tok,
    (seam.timerArm loop st dur tid tok).WellFormed st
  timerCancel_valid : ∀ st key,
    (seam.timerCancel loop st key).WellFormed st
  wakeCrossThread_valid : ∀ st tok,
    (seam.wakeCrossThread loop st tok).WellFormed st
  listenerBind_valid : ∀ st l hid,
    (seam.listenerBind loop st l hid).WellFormed st
  listenerAccept_valid : ∀ st l hid key,
    (seam.listenerAccept loop st l hid key).WellFormed st
  streamConnect_valid : ∀ st str hid key,
    (seam.streamConnect loop st str hid key).WellFormed st
  streamRead_valid : ∀ st str hid bound key,
    (seam.streamRead loop st str hid bound key).WellFormed st
  streamWrite_valid : ∀ st str hid bytes bound key,
    (seam.streamWrite loop st str hid bytes bound key).WellFormed st
  streamClose_valid : ∀ st str hid,
    (seam.streamClose loop st str hid).WellFormed st
  readiness_submit_shape : ∀ st h key,
    (seam.readinessRegister loop st h key).admitted = true →
      (seam.readinessRegister loop st h key).event.isSubmitAccepted = true
  listenerAccept_submit_shape : ∀ st l hid key,
    (seam.listenerAccept loop st l hid key).admitted = true →
      (seam.listenerAccept loop st l hid key).event.isSubmitAccepted = true
  streamConnect_submit_shape : ∀ st str hid key,
    (seam.streamConnect loop st str hid key).admitted = true →
      (seam.streamConnect loop st str hid key).event.isSubmitAccepted = true
  streamRead_submit_shape : ∀ st str hid bound key,
    (seam.streamRead loop st str hid bound key).admitted = true →
      (seam.streamRead loop st str hid bound key).event.isSubmitAccepted = true
  streamWrite_submit_shape : ∀ st str hid bytes bound key,
    (seam.streamWrite loop st str hid bytes bound key).admitted = true →
      (seam.streamWrite loop st str hid bytes bound key).event.isSubmitAccepted = true
  readinessRegister_accepts : ∃ st h key, reachable st ∧
    (seam.readinessRegister loop st h key).admitted = true
  readinessCancel_accepts : ∃ st h key, reachable st ∧
    (seam.readinessCancel loop st h key).admitted = true
  cancel_accepts : ∃ st tok key, reachable st ∧
    (seam.cancel loop st tok key).admitted = true
  closeHandle_accepts : ∃ st h hid, reachable st ∧
    (seam.closeHandle loop st h hid).admitted = true
  timerArm_accepts : ∃ st dur tid tok, reachable st ∧
    (seam.timerArm loop st dur tid tok).admitted = true
  timerCancel_accepts : ∃ st key, reachable st ∧
    (seam.timerCancel loop st key).admitted = true
  wakeCrossThread_accepts : ∃ st tok, reachable st ∧
    (seam.wakeCrossThread loop st tok).admitted = true
  listenerBind_accepts : ∃ st l hid, reachable st ∧
    (seam.listenerBind loop st l hid).admitted = true
  listenerAccept_accepts : ∃ st l hid key, reachable st ∧
    (seam.listenerAccept loop st l hid key).admitted = true
  streamConnect_accepts : ∃ st str hid key, reachable st ∧
    (seam.streamConnect loop st str hid key).admitted = true
  streamRead_accepts : ∃ st str hid bound key, reachable st ∧
    (seam.streamRead loop st str hid bound key).admitted = true
  streamWrite_accepts : ∃ st str hid bytes bound key, reachable st ∧
    (seam.streamWrite loop st str hid bytes bound key).admitted = true
  streamClose_accepts : ∃ st str hid, reachable st ∧
    (seam.streamClose loop st str hid).admitted = true
  readinessRegister_agrees : ∀ st h key,
    OutcomeAgrees st (seam.readinessRegister loop st h key) .readinessRegister
      (.handleGen key.handleId key.generation) (decide (key.handleId = handleOf h))
      (fun ev => ev = .readinessRegistered key.handleId key.generation key.tokenId ∧
        key.handleId = handleOf h)
  readinessCancel_agrees : ∀ st h key,
    OutcomeAgrees st (seam.readinessCancel loop st h key) .readinessCancel
      (.handleGen key.handleId key.generation) (decide (key.handleId = handleOf h))
      (fun ev => ev = .readinessWithdrawn key.handleId key.generation key.tokenId ∧
        key.handleId = handleOf h)
  cancel_agrees : ∀ st tok key,
    OutcomeAgrees st (seam.cancel loop st tok key) .cancel
      (.handleGen key.handleId key.generation) (decide (tokenOf tok = key.tokenId))
      (fun ev => (ev = .cancelRequested key ∨ ev = .cancelWon key) ∧
        tokenOf tok = key.tokenId)
  closeHandle_agrees : ∀ st h hid,
    OutcomeAgrees st (seam.closeHandle loop st h hid) .closeHandle
      (.handle hid) (decide (handleOf h = hid))
      (fun ev => ((∃ gen, ev = .handleClosing hid gen) ∨
        (∃ gen, ev = .handleClosed hid gen)) ∧ handleOf h = hid)
  listenerBind_agrees : ∀ st l hid,
    OutcomeAgrees st (seam.listenerBind loop st l hid) .listenerBind
      (.handle hid) (decide (listenerOf l = hid))
      (fun ev => ∃ gen, ev = .handleRegistered hid gen ∧ listenerOf l = hid)
  listenerAccept_agrees : ∀ st l hid key,
    OutcomeAgrees st (seam.listenerAccept loop st l hid key) .listenerAccept
      (.handleGen key.handleId key.generation)
      (decide (listenerOf l = hid) && decide (key.handleId = hid))
      (fun ev => ∃ bound, ev = .submittedTyped key .listenerAccept bound ∧
        key.handleId = hid ∧ listenerOf l = hid)
  streamConnect_agrees : ∀ st str hid key,
    OutcomeAgrees st (seam.streamConnect loop st str hid key) .streamConnect
      (.handleGen key.handleId key.generation)
      (decide (streamOf str = hid) && decide (key.handleId = hid))
      (fun ev => ∃ bound, ev = .submittedTyped key .streamConnect bound ∧
        key.handleId = hid ∧ streamOf str = hid)
  streamRead_agrees : ∀ st str hid bound key,
    OutcomeAgrees st (seam.streamRead loop st str hid bound key) .streamRead
      (.handleGen key.handleId key.generation)
      (decide (0 < bound) && decide (streamOf str = hid) && decide (key.handleId = hid))
      (fun ev => (ev = .submitted key bound ∨
        ev = .submittedTyped key .streamRead bound) ∧
        key.handleId = hid ∧ streamOf str = hid)
  streamWrite_agrees : ∀ st str hid bytes bound key,
    OutcomeAgrees st (seam.streamWrite loop st str hid bytes bound key) .streamWrite
      (.handleGen key.handleId key.generation)
      (decide (0 < bound) && decide (streamOf str = hid) && decide (key.handleId = hid))
      (fun ev => ev = .submittedTyped key (.streamWrite (bytesLength bytes)) bound ∧
        key.handleId = hid ∧ streamOf str = hid)
  streamClose_agrees : ∀ st str hid,
    OutcomeAgrees st (seam.streamClose loop st str hid) .streamClose
      (.handle hid) (decide (streamOf str = hid))
      (fun ev => (∃ gen, ev = .handleClosed hid gen) ∧ streamOf str = hid)
  timerArm_agrees : ∀ st dur tid tok,
    OutcomeAgrees st (seam.timerArm loop st dur tid tok) .timerArm .none true
      (fun ev => ∃ gen, ev = .timerArmed tid gen tok (st.clock + dur))
  timerCancel_agrees : ∀ st key,
    OutcomeAgrees st (seam.timerCancel loop st key) .timerCancel .none true
      (fun ev => ev = .timerCancelled key.timerId key.generation key.tokenId)
  wakeCrossThread_agrees : ∀ st tok,
    OutcomeAgrees st (seam.wakeCrossThread loop st tok) .wakeCrossThread .none true
      (fun ev => ev = .loopWakeQueued)
  refusal_cause_legal : ∀ (st : IoSeamState) (method : CapabilityKind)
      (target : RefusalTarget) (o : SeamOutcome) (r : RefusalClass)
      (inputSupported : Bool) (acceptEvent : SeamEvent → Prop),
    OutcomeAgrees st o method target inputSupported acceptEvent →
      o.event = .refused r →
        RefusalCauseValid st method target inputSupported o.externalFailure r = true

/-- An agreeing outcome that carries a refusal must have a valid state-, target-, input- and
external-failure-justified refusal cause. -/
private theorem refusalCauseValid_of_outcomeAgrees {st : IoSeamState}
    {method : CapabilityKind} {target : RefusalTarget} {inputSupported : Bool}
    {o : SeamOutcome} {r : RefusalClass} {acceptEvent : SeamEvent → Prop}
    (h : OutcomeAgrees st o method target inputSupported acceptEvent)
    (hev : o.event = .refused r) :
    RefusalCauseValid st method target inputSupported o.externalFailure r = true := by
  cases hadm : o.admitted with
  | false =>
      rcases h.refusal_cause_valid hadm with ⟨r', hr', hv⟩
      rw [hev] at hr'
      injection hr' with heq
      subst heq
      exact hv
  | true =>
      have hwf := h.wellFormed
      unfold SeamOutcome.WellFormed at hwf
      rcases hwf with ⟨hf, _⟩ | ⟨_, step⟩
      · rw [hadm] at hf
        cases hf
      · rw [hev] at step
        cases step

theorem capability_refusal_state_justified {Loop Handle Token Listener Stream Bytes : Type}
    {seam : CapabilitySeam Loop Handle Token Listener Stream Bytes}
    {loop : Loop} {handle : Handle} {token : Token} {listener : Listener}
    {stream : Stream} {bytes : Bytes}
    {handleOf : Handle → HandleId} {listenerOf : Listener → HandleId}
    {streamOf : Stream → HandleId} {tokenOf : Token → TokenId}
    {bytesLength : Bytes → Nat} {reachable : IoSeamState → Prop}
    (_law : CapabilityLaw seam loop handle token listener stream bytes
      handleOf listenerOf streamOf tokenOf bytesLength reachable)
    {st : IoSeamState} {o : SeamOutcome} {method : CapabilityKind}
    {target : RefusalTarget} {inputSupported : Bool}
    {acceptEvent : SeamEvent → Prop} {r : RefusalClass}
    (h : OutcomeAgrees st o method target inputSupported acceptEvent) :
    o.event = .refused r →
      RefusalCauseValid st method target inputSupported o.externalFailure r = true :=
  refusalCauseValid_of_outcomeAgrees h

/-- A lawful seam's clock is exactly the explicit state clock: identical state and loop input
yield the same reading, and movement is through clock events only. -/
theorem capability_clock_determined {Loop Handle Token Listener Stream Bytes : Type}
    {seam : CapabilitySeam Loop Handle Token Listener Stream Bytes}
    {loop : Loop} {handle : Handle} {token : Token} {listener : Listener}
    {stream : Stream} {bytes : Bytes}
    {handleOf : Handle → HandleId} {listenerOf : Listener → HandleId}
    {streamOf : Stream → HandleId} {tokenOf : Token → TokenId}
    {bytesLength : Bytes → Nat} {reachable : IoSeamState → Prop}
    (law : CapabilityLaw seam loop handle token listener stream bytes
      handleOf listenerOf streamOf tokenOf bytesLength reachable) (st : IoSeamState) :
    seam.clockNow loop st = st.clock :=
  law.clock_determined st

def unrelatedRefusal (st : IoSeamState) : SeamOutcome :=
  { state := st, event := .refused .invalid, admitted := false }

/-- Counterexample adapter: on every stream-read input it ignores the key/bound and returns a
fixed readiness-registration event while claiming admission. It cannot satisfy the method-indexed
agreement law. -/
def unrelatedReadinessAdapter : CapabilitySeam Unit Unit Unit Unit Unit Unit where
  readinessRegister := fun _ st _ _ => unrelatedRefusal st
  readinessCancel := fun _ st _ _ => unrelatedRefusal st
  cancel := fun _ st _ _ => unrelatedRefusal st
  closeHandle := fun _ st _ _ => unrelatedRefusal st
  timerArm := fun _ st _ _ _ => unrelatedRefusal st
  timerCancel := fun _ st _ => unrelatedRefusal st
  clockNow := fun _ st => st.clock
  wakeCrossThread := fun _ st _ => unrelatedRefusal st
  listenerBind := fun _ st _ _ => unrelatedRefusal st
  listenerAccept := fun _ st _ _ _ => unrelatedRefusal st
  streamConnect := fun _ st _ _ _ => unrelatedRefusal st
  streamRead := fun _ st _ _ _ _ =>
    { state := st,
      event := .readinessRegistered (HandleId.mk 0) (Generation.mk 0) (TokenId.mk 0),
      admitted := true }
  streamWrite := fun _ st _ _ _ _ _ => unrelatedRefusal st
  streamClose := fun _ st _ _ => unrelatedRefusal st

theorem capability_unrelated_readiness_adapter_rejected :
    ¬ CapabilityLaw unrelatedReadinessAdapter () () () () () ()
      (fun _ => HandleId.mk 0) (fun _ => HandleId.mk 0)
      (fun _ => HandleId.mk 0) (fun _ => TokenId.mk 0)
      (fun _ => 0) (fun _ => True) := by
  intro law
  have h := law.streamRead_agrees ioSeamInitial () (HandleId.mk 0) 4
    { handleId := HandleId.mk 0, generation := Generation.mk 0,
      requestId := RequestId.mk 0, tokenId := TokenId.mk 0 }
  rcases h with ⟨_, hadmit, _, _⟩
  have heq := hadmit rfl
  dsimp [unrelatedReadinessAdapter] at heq
  rcases heq with ⟨h1, _, _⟩
  rcases h1 with hsub | htyped
  · cases hsub
  · cases htyped

structure IoHandleState where
  phase : IoPhase := .open
  pending : Nat := 0
  submitted : Nat := 0
  cancelled : Nat := 0
  completed : Nat := 0
  closeCalls : Nat := 0
  /-- Currently accepted requests, keyed by request identity and completion token. -/
  pendingRequests : List (RequestId × TokenId) := []
  /-- Completed requests; a duplicate completion of an already-completed identity is refused. -/
  completedRequests : List (RequestId × TokenId) := []
  /-- Cancelled requests; cancellation is keyed by the same request identity and token. -/
  cancelledRequests : List (RequestId × TokenId) := []
deriving DecidableEq, Repr

def ioInitial : IoHandleState := {}

/-- Every request identity known to the handle, across pending, completed and cancelled sets. -/
def IoHandleState.knownRequestIds (s : IoHandleState) : List RequestId :=
  s.pendingRequests.map Prod.fst ++ s.completedRequests.map Prod.fst ++
    s.cancelledRequests.map Prod.fst

/-- Remove one request/token pair from the pending set. Removing every occurrence of the exact
pair makes a duplicate completion find no remaining pending entry. -/
def IoHandleState.removePending (s : IoHandleState) (rid : RequestId) (tok : TokenId) :
    List (RequestId × TokenId) :=
  s.pendingRequests.filter (fun e => decide (e ≠ (rid, tok)))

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
  | submit (rid : RequestId) (tok : TokenId)
  | cancel (rid : RequestId) (tok : TokenId)
  | complete (rid : RequestId) (tok : TokenId)
  | close
  | settle
deriving DecidableEq, Repr

inductive IoStep : IoOp → IoHandleState → IoHandleState → Prop where
  | submit {s : IoHandleState} {rid : RequestId} {tok : TokenId}
      (admit : s.phase = .open) (fresh : rid ∉ s.knownRequestIds) :
      IoStep (.submit rid tok) s
        { s with pending := s.pending + 1, submitted := s.submitted + 1,
                 pendingRequests := s.pendingRequests ++ [(rid, tok)] }
  | cancel {s : IoHandleState} {rid : RequestId} {tok : TokenId}
      (pending : 0 < s.pending) (live : (rid, tok) ∈ s.pendingRequests) :
      IoStep (.cancel rid tok) s
        { s with pending := s.pending - 1, cancelled := s.cancelled + 1,
                 pendingRequests := s.removePending rid tok,
                 cancelledRequests := s.cancelledRequests ++ [(rid, tok)] }
  | complete {s : IoHandleState} {rid : RequestId} {tok : TokenId}
      (pending : 0 < s.pending) (live : (rid, tok) ∈ s.pendingRequests) :
      IoStep (.complete rid tok) s
        { s with pending := s.pending - 1, completed := s.completed + 1,
                 pendingRequests := s.removePending rid tok,
                 completedRequests := s.completedRequests ++ [(rid, tok)] }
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
  | submit admit fresh =>
      refine ⟨?_, ?_⟩
      · dsimp only; omega
      · intro hc; simp [admit] at hc
  | cancel pending live =>
      refine ⟨?_, ?_⟩
      · dsimp only; omega
      · intro hc
        have hp := hclosed hc
        omega
  | complete pending live =>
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
theorem io_close_refuses_submit (s t : IoHandleState) (rid : RequestId) (tok : TokenId)
    (closed : s.phase = .closed) : ¬ IoStep (.submit rid tok) s t := by
  intro h
  cases h with
  | submit admit _ => rw [closed] at admit; cases admit

/-- A completion whose request/token identity is not pending is refused: stale tokens and
never-submitted requests cannot complete. -/
theorem io_stale_completion_refused (s t : IoHandleState) (rid : RequestId) (tok : TokenId)
    (absent : (rid, tok) ∉ s.pendingRequests) :
    ¬ IoStep (.complete rid tok) s t := by
  intro h
  cases h with
  | complete _ live => exact absent live

/-- After a request/token pair completes it leaves the pending set, so a duplicate completion of
the same identity has no legal transition. -/
theorem io_duplicate_completion_refused (s t : IoHandleState) (rid : RequestId) (tok : TokenId)
    (h : IoStep (.complete rid tok) s t) : ¬ ∃ t', IoStep (.complete rid tok) t t' := by
  intro h2
  rcases h2 with ⟨t', h'⟩
  cases h with
  | complete _ _ =>
      cases h' with
      | complete _ live' =>
          simp [IoHandleState.removePending, List.mem_filter] at live'

/-- Regression witness: a completion removes its request identity; a second completion of the
same identity is refused while the first completion is recorded. -/
theorem io_duplicate_completion_regression_witness :
    ∃ s : IoHandleState,
      IoReachable s ∧ s.completed = 1 ∧ s.pending = 0 ∧
        s.completedRequests = [((RequestId.mk 0), (TokenId.mk 0))] ∧
        ¬ (∃ t, IoStep (.complete (RequestId.mk 0) (TokenId.mk 0)) s t) := by
  let rid : RequestId := RequestId.mk 0
  let tok : TokenId := TokenId.mk 0
  let s0 := ioInitial
  let s1 : IoHandleState :=
    { s0 with pending := s0.pending + 1, submitted := s0.submitted + 1,
              pendingRequests := s0.pendingRequests ++ [(rid, tok)] }
  let s2 : IoHandleState :=
    { s1 with pending := s1.pending - 1, completed := s1.completed + 1,
              pendingRequests := s1.removePending rid tok,
              completedRequests := s1.completedRequests ++ [(rid, tok)] }
  have h1 : IoStep (.submit rid tok) s0 s1 :=
    IoStep.submit (rid := rid) (tok := tok) (by decide) (by decide)
  have h2 : IoStep (.complete rid tok) s1 s2 :=
    IoStep.complete (rid := rid) (tok := tok) (by decide) (by decide)
  have hr : IoReachable s2 :=
    IoReachable.step (IoReachable.step IoReachable.init h1) h2
  refine ⟨s2, hr, by decide, by decide, by decide, ?_⟩
  exact io_duplicate_completion_refused s1 s2 rid tok h2

/-- Positive witness: submit, cancel, then close reaches terminal `closed`. -/
theorem io_cancel_close_witness :
    ∃ s : IoHandleState,
      IoReachable s ∧ s.phase = .closed ∧ s.pending = 0 ∧
        s.submitted = 1 ∧ s.cancelled = 1 ∧ s.completed = 0 := by
  let rid : RequestId := RequestId.mk 0
  let tok : TokenId := TokenId.mk 0
  let s0 := ioInitial
  let s1 : IoHandleState :=
    { s0 with pending := s0.pending + 1, submitted := s0.submitted + 1,
              pendingRequests := s0.pendingRequests ++ [(rid, tok)] }
  let s2 : IoHandleState :=
    { s1 with pending := s1.pending - 1, cancelled := s1.cancelled + 1,
              pendingRequests := s1.removePending rid tok,
              cancelledRequests := s1.cancelledRequests ++ [(rid, tok)] }
  let s3 : IoHandleState := s2.close
  have hr : IoReachable s3 :=
    IoReachable.step (IoReachable.step (IoReachable.step IoReachable.init
      (IoStep.submit (rid := rid) (tok := tok) (by decide) (by decide)))
      (IoStep.cancel (rid := rid) (tok := tok) (by decide) (by decide)))
      (IoStep.close s2)
  refine ⟨s3, hr, by decide, by decide, by decide, by decide, by decide⟩

/-- Positive witness: a handle closed while work is pending stays `closing`, refuses a new
submission, completes the pending request, and settles to terminal `closed`. -/
theorem io_closing_refuses_and_settles_witness :
    ∃ sClosing sCompleted sClosed : IoHandleState,
      IoReachable sClosing ∧ sClosing.phase = .closing ∧ sClosing.pending = 1 ∧
        ¬ (∃ t, IoStep (.submit (RequestId.mk 1) (TokenId.mk 1)) sClosing t) ∧
        sClosing.close.phase = .closing ∧
        IoStep (.complete (RequestId.mk 0) (TokenId.mk 0)) sClosing sCompleted ∧
        IoStep .settle sCompleted sClosed ∧
        IoReachable sClosed ∧ sClosed.phase = .closed ∧ sClosed.pending = 0 ∧
        sClosed.completed = 1 := by
  let rid : RequestId := RequestId.mk 0
  let tok : TokenId := TokenId.mk 0
  let s0 := ioInitial
  let s1 : IoHandleState :=
    { s0 with pending := s0.pending + 1, submitted := s0.submitted + 1,
              pendingRequests := s0.pendingRequests ++ [(rid, tok)] }
  let s2 : IoHandleState := s1.close
  let s3 : IoHandleState :=
    { s2 with pending := s2.pending - 1, completed := s2.completed + 1,
              pendingRequests := s2.removePending rid tok,
              completedRequests := s2.completedRequests ++ [(rid, tok)] }
  let s4 : IoHandleState := { s3 with phase := .closed }
  have hr2 : IoReachable s2 :=
    IoReachable.step (IoReachable.step IoReachable.init
      (IoStep.submit (rid := rid) (tok := tok) (by decide) (by decide)))
      (IoStep.close s1)
  have hComplete : IoStep (.complete rid tok) s2 s3 :=
    IoStep.complete (rid := rid) (tok := tok) (by decide) (by decide)
  have hSettle : IoStep .settle s3 s4 :=
    IoStep.settle (by decide) (by decide)
  have hr4 : IoReachable s4 :=
    IoReachable.step (IoReachable.step hr2 hComplete) hSettle
  refine ⟨s2, s3, s4, hr2, by decide, by decide, ?_, by decide, hComplete, hSettle,
    hr4, by decide, by decide, by decide⟩
  · intro h
    rcases h with ⟨t, ht⟩
    cases ht with
    | submit admit _ => simp [s2, s1, s0, ioInitial, IoHandleState.close] at admit

/-- Immediate would-block refusal is well-formed: it leaves the state unchanged and is not a
terminal completion. -/
theorem io_would_block_refusal_wellformed (st : IoSeamState) :
    SeamOutcome.WellFormed st
      { state := st, event := .refused .wouldBlock, admitted := false } := by
  exact Or.inl ⟨rfl, rfl, ⟨.wouldBlock, rfl⟩⟩

/-- Positive witness: two distinct request identities and tokens on one handle; close moves the
handle to `closing` and refuses new submissions; cancellation is requested on token 1 (still
pending), cancellation won for token 1, bounded completion for token 2, then settlement to
terminal closed with a unique two-entry terminal history and no pending identity. -/
theorem io_two_token_cancel_close_witness :
    ∃ (hid : HandleId) (k1 k2 k3 : RequestKey)
      (sCancelReq sCancelWon sCompleted sClosed : IoSeamState),
      k1 ≠ k2 ∧ k1.requestId ≠ k2.requestId ∧ k1.tokenId ≠ k2.tokenId ∧
        k1.handleId = hid ∧ k2.handleId = hid ∧
        k1.generation = Generation.mk 0 ∧ k2.generation = Generation.mk 0 ∧
        IoSeamReachable sCancelReq ∧
        sCancelReq.requestStatusOf k1 = some .cancelRequested ∧
        sCancelReq.requestStatusOf k2 = some .pending ∧
        sCancelReq.handlePhaseOf hid = some .closing ∧
        ¬ (∃ u, IoSeamStep (.submitted k3 4) sCancelReq u) ∧
        IoSeamStep (.cancelWon k1) sCancelReq sCancelWon ∧
        sCancelWon.requestStatusOf k1 = some (.terminal .cancelled) ∧
        IoSeamStep (.terminal k2 (.readCompleted 4 false)) sCancelWon sCompleted ∧
        IoSeamStep (.handleClosed hid (Generation.mk 0)) sCompleted sClosed ∧
        IoSeamReachable sClosed ∧
        sClosed.handlePhaseOf hid = some .closed ∧
        sClosed.terminalEvents.map Prod.fst = [k1, k2] ∧
        sClosed.terminalEvents.length = 2 ∧
        sClosed.requestStatusOf k1 = some (.terminal .cancelled) ∧
        sClosed.requestStatusOf k2 = some (.terminal (.readCompleted 4 false)) ∧
        (∀ e ∈ sClosed.requests, e.status.isPending = false) ∧
        sClosed.handles.length = 1 := by
  let hid : HandleId := HandleId.mk 1
  let k1 : RequestKey :=
    { handleId := hid, generation := Generation.mk 0, requestId := RequestId.mk 1,
      tokenId := TokenId.mk 1 }
  let k2 : RequestKey :=
    { handleId := hid, generation := Generation.mk 0, requestId := RequestId.mk 2,
      tokenId := TokenId.mk 2 }
  let k3 : RequestKey :=
    { handleId := hid, generation := Generation.mk 0, requestId := RequestId.mk 3,
      tokenId := TokenId.mk 3 }
  let s0 := ioSeamInitial
  let s1 : IoSeamState :=
    { s0 with handles := s0.handles ++
        [{ id := hid, generation := Generation.mk 0, phase := .open, isListener := false,
           isStream := false, bound := false }] }
  let s2 : IoSeamState :=
    { s1 with requests := s1.requests ++
        [{ key := k1, bound := 8, status := .pending, bufferReleased := false,
           backendRetired := false }] }
  let s3 : IoSeamState :=
    { s2 with requests := s2.requests ++
        [{ key := k2, bound := 8, status := .pending, bufferReleased := false,
           backendRetired := false }] }
  let s4 : IoSeamState :=
    { s3 with handles := s3.handles.map (fun h =>
        if h.id = hid ∧ h.generation = Generation.mk 0 then { h with phase := .closing }
          else h) }
  let s5 : IoSeamState := s4.setRequestStatus k1 .cancelRequested
  let s6 : IoSeamState :=
    { (s5.setRequestTerminal k1 .cancelled false) with
      terminalEvents := s5.terminalEvents ++ [(k1, .cancelled)] }
  let s7 : IoSeamState :=
    { (s6.setRequestTerminal k2 (.readCompleted 4 false) true) with
      terminalEvents := s6.terminalEvents ++ [(k2, .readCompleted 4 false)] }
  let s8 : IoSeamState :=
    { s7 with handles := s7.handles.map (fun h =>
        if h.id = hid ∧ h.generation = Generation.mk 0 then { h with phase := .closed }
          else h) }
  have h1 : IoSeamStep (.handleRegistered hid (Generation.mk 0)) s0 s1 :=
    IoSeamStep.registerHandle (s := s0) (hid := hid) (gen := Generation.mk 0) (by decide) (by decide)
  have h2 : IoSeamStep (.submitted k1 8) s1 s2 :=
    IoSeamStep.submit (s := s1) (key := k1) (bound := 8) (by decide) (by decide) (by decide) (by decide)
  have h3 : IoSeamStep (.submitted k2 8) s2 s3 :=
    IoSeamStep.submit (s := s2) (key := k2) (bound := 8) (by decide) (by decide) (by decide) (by decide)
  have h4 : IoSeamStep (.handleClosing hid (Generation.mk 0)) s3 s4 :=
    IoSeamStep.closeHandlePending (s := s3) (hid := hid) (gen := Generation.mk 0)
      (by decide) (by decide) (by decide)
  have h5 : IoSeamStep (.cancelRequested k1) s4 s5 :=
    IoSeamStep.requestCancel (s := s4) k1 (by decide) (by decide)
  have h6 : IoSeamStep (.cancelWon k1) s5 s6 :=
    IoSeamStep.winCancel (s := s5) k1 (by decide) (by decide) (by decide)
  have h7 : IoSeamStep (.terminal k2 (.readCompleted 4 false)) s6 s7 :=
    IoSeamStep.complete (s := s6) k2 (.readCompleted 4 false) (by decide) (by decide)
      (by decide) (by decide) (by intro c hc; cases hc)
  have h8 : IoSeamStep (.handleClosed hid (Generation.mk 0)) s7 s8 :=
    IoSeamStep.settleHandle (s := s7) (hid := hid) (gen := Generation.mk 0)
      (by decide) (by decide) (by decide)
  have hr5 : IoSeamReachable s5 :=
    IoSeamReachable.step (IoSeamReachable.step (IoSeamReachable.step
      (IoSeamReachable.step (IoSeamReachable.step IoSeamReachable.init h1) h2) h3) h4) h5
  have hr8 : IoSeamReachable s8 :=
    IoSeamReachable.step (IoSeamReachable.step hr5 h6) h7 |> fun hr7 =>
      IoSeamReachable.step hr7 h8
  have hNoOpen : ¬ HandleOpen s5 k3.handleId k3.generation := by decide
  refine ⟨hid, k1, k2, k3, s5, s6, s7, s8,
    by decide, by decide, by decide, by decide, by decide, by decide, by decide,
    hr5, by decide, by decide, by decide, ?_, h6, by decide, h7, h8, hr8,
    by decide, by decide, by decide, by decide, by decide, by decide, by decide⟩
  · intro h
    exact io_closing_refuses_submission hNoOpen h

/-- Positive witness: readiness interest is registered by token and observed without consuming
the interest or any request data. -/
theorem io_readiness_interest_witness :
    ∃ (hid : HandleId) (key : RequestKey) (sArmed sObserved : IoSeamState),
      IoSeamReachable sArmed ∧
        IoSeamStep (.readinessObserved hid (Generation.mk 0) key.tokenId) sArmed sObserved ∧
        IoSeamReachable sObserved ∧
        sObserved.readinessObservations = 1 ∧
        ReadinessActive sObserved hid (Generation.mk 0) key.tokenId ∧
        sObserved.requests = [] ∧ sObserved.readiness = sArmed.readiness := by
  let hid : HandleId := HandleId.mk 1
  let key : RequestKey :=
    { handleId := hid, generation := Generation.mk 0, requestId := RequestId.mk 1,
      tokenId := TokenId.mk 1 }
  let s0 := ioSeamInitial
  let s1 : IoSeamState :=
    { s0 with handles := s0.handles ++
        [{ id := hid, generation := Generation.mk 0, phase := .open, isListener := false,
           isStream := false, bound := false }] }
  let s2 : IoSeamState :=
    { s1 with readiness := s1.readiness ++
        [{ handleId := hid, generation := Generation.mk 0, tokenId := TokenId.mk 1,
           active := true }] }
  let s3 : IoSeamState :=
    { s2 with readinessObservations := s2.readinessObservations + 1 }
  have h1 : IoSeamStep (.handleRegistered hid (Generation.mk 0)) s0 s1 :=
    IoSeamStep.registerHandle (s := s0) (hid := hid) (gen := Generation.mk 0) (by decide) (by decide)
  have h2 : IoSeamStep (.readinessRegistered hid (Generation.mk 0) (TokenId.mk 1)) s1 s2 :=
    IoSeamStep.registerReadiness (s := s1) (key := key) (by decide) (by decide)
  have h3 : IoSeamStep (.readinessObserved hid (Generation.mk 0) (TokenId.mk 1)) s2 s3 :=
    IoSeamStep.observeReadiness (s := s2) (hid := hid) (gen := Generation.mk 0)
      (tok := TokenId.mk 1) (by decide) (by decide)
  have hr2 : IoSeamReachable s2 :=
    IoSeamReachable.step (IoSeamReachable.step IoSeamReachable.init h1) h2
  have hr3 : IoSeamReachable s3 := IoSeamReachable.step hr2 h3
  refine ⟨hid, key, s2, s3, hr2, h3, hr3, by decide, ?_, by decide, rfl⟩
  · refine ⟨{ handleId := hid, generation := Generation.mk 0, tokenId := TokenId.mk 1,
               active := true }, ?_, rfl, rfl, rfl, rfl⟩
    simp [s3, s2, s1, s0, ioSeamInitial]

/-- Positive witness: a bounded read completes with EOF (zero bytes, EOF true), while
would-block is an immediate refusal leaving state unchanged and never a terminal completion. -/
theorem io_bounded_read_eof_and_would_block_witness :
    ∃ (hid : HandleId) (k : RequestKey) (sSubmitted sEof : IoSeamState),
      IoSeamReachable sSubmitted ∧
        IoSeamStep (.terminal k (.readCompleted 0 true)) sSubmitted sEof ∧
        IoSeamReachable sEof ∧
        sEof.requestStatusOf k = some (.terminal (.readCompleted 0 true)) ∧
        sEof.requests.length = 1 ∧
        SeamOutcome.WellFormed sSubmitted
          { state := sSubmitted, event := .refused .wouldBlock, admitted := false } := by
  let hid : HandleId := HandleId.mk 1
  let k : RequestKey :=
    { handleId := hid, generation := Generation.mk 0, requestId := RequestId.mk 1,
      tokenId := TokenId.mk 1 }
  let s0 := ioSeamInitial
  let s1 : IoSeamState :=
    { s0 with handles := s0.handles ++
        [{ id := hid, generation := Generation.mk 0, phase := .open, isListener := false,
           isStream := false, bound := false }] }
  let s2 : IoSeamState :=
    { s1 with requests := s1.requests ++
        [{ key := k, bound := 4, status := .pending, bufferReleased := false,
           backendRetired := false }] }
  let s3 : IoSeamState :=
    { (s2.setRequestTerminal k (.readCompleted 0 true) true) with
      terminalEvents := s2.terminalEvents ++ [(k, .readCompleted 0 true)] }
  have h1 : IoSeamStep (.handleRegistered hid (Generation.mk 0)) s0 s1 :=
    IoSeamStep.registerHandle (s := s0) (hid := hid) (gen := Generation.mk 0) (by decide) (by decide)
  have h2 : IoSeamStep (.submitted k 4) s1 s2 :=
    IoSeamStep.submit (s := s1) (key := k) (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have h3 : IoSeamStep (.terminal k (.readCompleted 0 true)) s2 s3 :=
    IoSeamStep.complete (s := s2) k (.readCompleted 0 true) (by decide) (by decide)
      (by decide) (by decide) (by intro c hc; cases hc)
  have hr2 : IoSeamReachable s2 :=
    IoSeamReachable.step (IoSeamReachable.step IoSeamReachable.init h1) h2
  have hr3 : IoSeamReachable s3 := IoSeamReachable.step hr2 h3
  exact ⟨hid, k, s2, s3, hr2, h3, hr3, by decide, by decide,
    io_would_block_refusal_wellformed s2⟩

/-- Positive witness: timer units are abstract clock units; arming stores `clock + duration`,
advancing the explicit clock by the duration permits firing once, a stale generation event and a
duplicate fire are refused. -/
theorem io_timer_stale_generation_witness :
    ∃ (tid : TimerId) (tok : TokenId) (sArmed sClock sFired : IoSeamState),
      IoSeamReachable sArmed ∧
        sArmed.timers = [{ id := tid, generation := Generation.mk 0, tokenId := tok,
                           due := 5, armed := true, fired := false }] ∧
        sArmed.clock = 0 ∧
        ¬ (∃ u, IoSeamStep (.timerFired tid (Generation.mk 1)) sArmed u) ∧
        IoSeamStep (.clockAdvanced 5) sArmed sClock ∧
        IoSeamStep (.timerFired tid (Generation.mk 0)) sClock sFired ∧
        IoSeamReachable sFired ∧
        sFired.timers = [{ id := tid, generation := Generation.mk 0, tokenId := tok,
                           due := 5, armed := false, fired := true }] ∧
        ¬ (∃ u, IoSeamStep (.timerFired tid (Generation.mk 0)) sFired u) := by
  let tid : TimerId := TimerId.mk 1
  let tok : TokenId := TokenId.mk 1
  let gen0 : Generation := Generation.mk 0
  let s0 := ioSeamInitial
  let s1 : IoSeamState :=
    { s0 with timers := s0.timers ++
        [{ id := tid, generation := gen0, tokenId := tok, due := 5, armed := true,
           fired := false }] }
  let s2 : IoSeamState := { s1 with clock := s1.clock + 5 }
  let s3 : IoSeamState :=
    { s2 with timers := s2.timers.map (fun t =>
        if t.id = tid ∧ t.generation = gen0 ∧ t.fired = false
          then { t with armed := false, fired := true } else t) }
  have h1 : IoSeamStep (.timerArmed tid gen0 tok 5) s0 s1 :=
    IoSeamStep.armTimer (s := s0) (tid := tid) (gen := gen0) (tok := tok) (duration := 5)
      (by decide)
  have h2 : IoSeamStep (.clockAdvanced 5) s1 s2 :=
    IoSeamStep.advanceClock s1 5
  have h3 : IoSeamStep (.timerFired tid gen0) s2 s3 :=
    IoSeamStep.fireTimer (s := s2) (tid := tid) (gen := gen0) (by decide)
  have hr1 : IoSeamReachable s1 := IoSeamReachable.step IoSeamReachable.init h1
  have hr3 : IoSeamReachable s3 :=
    IoSeamReachable.step (IoSeamReachable.step hr1 h2) h3
  have hStale : ¬ (∃ u, IoSeamStep (.timerFired tid (Generation.mk 1)) s1 u) := by
    intro h
    rcases h with ⟨u, st⟩
    cases st with
    | fireTimer armed =>
        rcases armed with ⟨t, ht, hid, hgen, ha, hf, hdue⟩
        simp [s1, s0, ioSeamInitial] at ht
        subst ht
        simp [gen0] at hgen
  have hDup : ¬ (∃ u, IoSeamStep (.timerFired tid gen0) s3 u) := by
    intro h
    rcases h with ⟨u, st⟩
    cases st with
    | fireTimer armed =>
        rcases armed with ⟨t, ht, hid, hgen, ha, hf, hdue⟩
        simp [s3, s2, s1, s0, ioSeamInitial, gen0] at ht
        rw [ht] at hf
        simp at hf
  refine ⟨tid, tok, s1, s2, s3, hr1, by decide, by decide, hStale, h2, h3, hr3,
    by decide, hDup⟩

/-- Positive witness: repeated cross-thread wakes coalesce into one pending loop-wake bit and a
coalesced count; draining clears the bit while retaining the count. -/
theorem io_loop_wake_coalesced_witness :
    ∃ s1 s2 s3 : IoSeamState,
      IoSeamStep .loopWakeQueued ioSeamInitial s1 ∧
        IoSeamStep .loopWakeQueued s1 s2 ∧
        IoSeamStep .loopWakeDrained s2 s3 ∧
        IoSeamReachable s2 ∧
        s1.loopWakePending = true ∧ s1.loopWakeCoalesced = 0 ∧
        s2.loopWakePending = true ∧ s2.loopWakeCoalesced = 1 ∧
        s3.loopWakePending = false ∧ s3.loopWakeCoalesced = 1 := by
  let s0 := ioSeamInitial
  let s1 : IoSeamState := { s0 with loopWakePending := true }
  let s2 : IoSeamState := { s1 with loopWakePending := true, loopWakeCoalesced := 1 }
  let s3 : IoSeamState := { s2 with loopWakePending := false }
  have h1 : IoSeamStep .loopWakeQueued s0 s1 := IoSeamStep.wakeCrossThread s0
  have h2 : IoSeamStep .loopWakeQueued s1 s2 := IoSeamStep.wakeCrossThread s1
  have h3 : IoSeamStep .loopWakeDrained s2 s3 := IoSeamStep.drainLoopWake (by decide)
  have hr2 : IoSeamReachable s2 :=
    IoSeamReachable.step (IoSeamReachable.step IoSeamReachable.init h1) h2
  exact ⟨s1, s2, s3, h1, h2, h3, hr2, by decide, by decide, by decide, by decide,
    by decide, by decide⟩

/-- Positive witness: logical cancellation reaches a terminal cancelled state while buffer
release and backend retirement remain distinct later steps. -/
theorem io_logical_cancel_retire_witness :
    ∃ (hid : HandleId) (k : RequestKey)
      (sSubmitted sRequested sCancelled sAcked sReleased sRetired : IoSeamState),
      IoSeamReachable sSubmitted ∧
        IoSeamStep (.cancelRequested k) sSubmitted sRequested ∧
        IoSeamStep (.cancelWon k) sRequested sCancelled ∧
        IoSeamStep (.backendAcknowledged k) sCancelled sAcked ∧
        IoSeamStep (.bufferReleased k) sAcked sReleased ∧
        IoSeamStep (.backendRetired k) sReleased sRetired ∧
        IoSeamReachable sRetired ∧
        sCancelled.requestStatusOf k = some (.terminal .cancelled) ∧
        sCancelled.bufferReleasedOf k = false ∧
        sCancelled.backendRetiredOf k = false ∧
        sReleased.bufferReleasedOf k = true ∧
        sReleased.backendRetiredOf k = false ∧
        sRetired.bufferReleasedOf k = true ∧
        sRetired.backendRetiredOf k = true := by
  let hid : HandleId := HandleId.mk 1
  let k : RequestKey :=
    { handleId := hid, generation := Generation.mk 0, requestId := RequestId.mk 1,
      tokenId := TokenId.mk 1 }
  let s0 := ioSeamInitial
  let s1 : IoSeamState :=
    { s0 with handles := s0.handles ++
        [{ id := hid, generation := Generation.mk 0, phase := .open, isListener := false,
           isStream := false, bound := false }] }
  let s2 : IoSeamState :=
    { s1 with requests := s1.requests ++
        [{ key := k, bound := 4, status := .pending, bufferReleased := false,
           backendRetired := false }] }
  let s3 : IoSeamState := s2.setRequestStatus k .cancelRequested
  let s4 : IoSeamState :=
    { (s3.setRequestTerminal k .cancelled false) with
      terminalEvents := s3.terminalEvents ++ [(k, .cancelled)] }
  let s5 : IoSeamState := s4.setPhysicalAck k
  let s6 : IoSeamState := s5.setBufferReleased k
  let s7 : IoSeamState := s6.setBackendRetired k
  have h1 : IoSeamStep (.handleRegistered hid (Generation.mk 0)) s0 s1 :=
    IoSeamStep.registerHandle (s := s0) (hid := hid) (gen := Generation.mk 0) (by decide) (by decide)
  have h2 : IoSeamStep (.submitted k 4) s1 s2 :=
    IoSeamStep.submit (s := s1) (key := k) (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have h3 : IoSeamStep (.cancelRequested k) s2 s3 :=
    IoSeamStep.requestCancel (s := s2) k (by decide) (by decide)
  have h4 : IoSeamStep (.cancelWon k) s3 s4 :=
    IoSeamStep.winCancel (s := s3) k (by decide) (by decide) (by decide)
  have h5 : IoSeamStep (.backendAcknowledged k) s4 s5 :=
    IoSeamStep.ackBackendCompletion (s := s4) k (by decide)
  have h6 : IoSeamStep (.bufferReleased k) s5 s6 :=
    IoSeamStep.releaseBuffer (s := s5) k (by decide)
  have h7 : IoSeamStep (.backendRetired k) s6 s7 :=
    IoSeamStep.retireBackend (s := s6) k (by decide)
  have hr2 : IoSeamReachable s2 :=
    IoSeamReachable.step (IoSeamReachable.step IoSeamReachable.init h1) h2
  have hr7 : IoSeamReachable s7 :=
    IoSeamReachable.step (IoSeamReachable.step (IoSeamReachable.step
      (IoSeamReachable.step (IoSeamReachable.step hr2 h3) h4) h5) h6) h7
  exact ⟨hid, k, s2, s3, s4, s5, s6, s7, hr2, h3, h4, h5, h6, h7, hr7,
    by decide, by decide, by decide, by decide, by decide, by decide, by decide⟩

/-- Positive witness: handle reuse advances the generation; a key carrying the old generation is
stale and refused, while a key at the new generation is accepted. -/
theorem io_handle_reuse_generation_witness :
    ∃ (hid : HandleId) (kOld kNew : RequestKey)
      (sClosed sReused sNew : IoSeamState),
      IoSeamReachable sClosed ∧
        IoSeamStep (.handleReused hid (Generation.mk 1)) sClosed sReused ∧
        IoSeamReachable sReused ∧
        sReused.handlePhaseOf hid = some .open ∧
        (∃ h ∈ sReused.handles, h.id = hid ∧ h.generation = Generation.mk 1) ∧
        kOld.generation = Generation.mk 0 ∧ kNew.generation = Generation.mk 1 ∧
        ¬ (∃ u, IoSeamStep (.submitted kOld 4) sReused u) ∧
        IoSeamStep (.submitted kNew 4) sReused sNew ∧
        IoSeamReachable sNew := by
  let hid : HandleId := HandleId.mk 1
  let kOld : RequestKey :=
    { handleId := hid, generation := Generation.mk 0, requestId := RequestId.mk 1,
      tokenId := TokenId.mk 1 }
  let kNew : RequestKey :=
    { handleId := hid, generation := Generation.mk 1, requestId := RequestId.mk 2,
      tokenId := TokenId.mk 2 }
  let s0 := ioSeamInitial
  let s1 : IoSeamState :=
    { s0 with handles := s0.handles ++
        [{ id := hid, generation := Generation.mk 0, phase := .open, isListener := false,
           isStream := false, bound := false }] }
  let s2 : IoSeamState :=
    { s1 with
      handles := s1.handles.map (fun h =>
        if h.id = hid ∧ h.generation = Generation.mk 0 then { h with phase := .closed }
          else h)
      readiness := (s1.invalidateReadinessForHandle hid).readiness }
  let s3 : IoSeamState :=
    { s2 with
      handles := s2.handles.map (fun h =>
        if h.id = hid then { h with generation := Generation.mk 1, phase := .open } else h)
      readiness := (s2.invalidateReadinessForHandle hid).readiness }
  let s4 : IoSeamState :=
    { s3 with requests := s3.requests ++
        [{ key := kNew, bound := 4, status := .pending, bufferReleased := false,
           backendRetired := false }] }
  have h1 : IoSeamStep (.handleRegistered hid (Generation.mk 0)) s0 s1 :=
    IoSeamStep.registerHandle (s := s0) (hid := hid) (gen := Generation.mk 0) (by decide) (by decide)
  have h2 : IoSeamStep (.handleClosed hid (Generation.mk 0)) s1 s2 :=
    IoSeamStep.closeHandleEmpty (s := s1) (hid := hid) (gen := Generation.mk 0)
      (by decide) (by decide) (by decide)
  have h3 : IoSeamStep (.handleReused hid (Generation.mk 1)) s2 s3 :=
    IoSeamStep.reuseHandle (s := s2) (hid := hid) (newGen := Generation.mk 1) (by decide)
  have h4 : IoSeamStep (.submitted kNew 4) s3 s4 :=
    IoSeamStep.submit (s := s3) (key := kNew) (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have hr2 : IoSeamReachable s2 :=
    IoSeamReachable.step (IoSeamReachable.step IoSeamReachable.init h1) h2
  have hr3 : IoSeamReachable s3 := IoSeamReachable.step hr2 h3
  have hr4 : IoSeamReachable s4 := IoSeamReachable.step hr3 h4
  have hNoOpen : ¬ HandleOpen s3 kOld.handleId kOld.generation := by decide
  have hStale : ¬ (∃ u, IoSeamStep (.submitted kOld 4) s3 u) := by
    intro h
    exact io_closing_refuses_submission hNoOpen h
  exact ⟨hid, kOld, kNew, s2, s3, s4, hr2, h3, hr3, by decide, by decide,
    by decide, by decide, hStale, h4, hr4⟩

theorem io_terminal_shape_required {s t : IoSeamState} {key : RequestKey}
    {kind : IoTerminalKind} (h : IoSeamStep (.terminal key kind) s t) :
    ∀ e ∈ s.requests, e.key = key -> e.kind.acceptsTerminal kind e.bound = true := by
  cases h with
  | complete _ _ _ _ _ shapeOk _ => exact shapeOk

theorem io_wrong_terminal_kind_refused {s : IoSeamState} {key : RequestKey}
    {e : IoRequestEntry} (he : e ∈ s.requests) (hkey : e.key = key)
    (hk : e.kind = .streamRead) :
    ¬ (∃ t, IoSeamStep (.terminal key (.writeCompleted 1 999)) s t) := by
  intro h
  rcases h with ⟨t, step⟩
  have hb := io_terminal_shape_required step e he hkey
  rw [hk] at hb
  simp [IoRequestKind.acceptsTerminal] at hb

theorem io_failed_wouldblock_terminal_refused {s : IoSeamState} {key : RequestKey}
    {e : IoRequestEntry} (he : e ∈ s.requests) (hkey : e.key = key) :
    ¬ (∃ t, IoSeamStep (.terminal key (.failed .wouldBlock)) s t) := by
  intro h
  rcases h with ⟨t, step⟩
  have hb := io_terminal_shape_required step e he hkey
  simp [IoRequestKind.acceptsTerminal, legalTerminalFailure] at hb

theorem io_accept_connect_terminal_shapes (allowed : HandleId) (bound : Nat) :
    IoRequestKind.listenerAccept.acceptsTerminal (.acceptCompleted allowed) bound = true ∧
      IoRequestKind.streamConnect.acceptsTerminal .connectCompleted bound = true := by
  constructor <;> rfl

theorem io_accept_completed_requires_fresh_or_reserved {s t : IoSeamState}
    {key : RequestKey} {child : HandleId}
    (h : IoSeamStep (.terminal key (.acceptCompleted child)) s t) :
    s.ChildFreshOrReserved child := by
  cases h with
  | complete _ _ _ _ _ _ childOk => exact childOk child rfl

theorem io_accept_completed_listener_self_refused {s t : IoSeamState}
    {key : RequestKey} {child : HandleId}
    (present : ∃ h ∈ s.handles, h.id = child)
    (notReserved : child ∉ s.reservedChildren) :
    ¬ IoSeamStep (.terminal key (.acceptCompleted child)) s t := by
  intro h
  have hok := io_accept_completed_requires_fresh_or_reserved h
  rcases hok with hall | hmem
  · rcases present with ⟨hh, hhMem, hhid⟩
    exact hall hh hhMem hhid
  · exact notReserved hmem

theorem io_accept_reserved_child_witness :
    ∃ (s t : IoSeamState) (key : RequestKey) (child : HandleId),
      IoSeamReachable s ∧ child ∈ s.reservedChildren ∧
        IoSeamStep (.terminal key (.acceptCompleted child)) s t := by
  let child : HandleId := HandleId.mk 21
  let listenerHid : HandleId := HandleId.mk 20
  let key : RequestKey :=
    { handleId := listenerHid, generation := Generation.mk 0,
      requestId := RequestId.mk 1, tokenId := TokenId.mk 0 }
  let s0 := ioSeamInitial
  let s1 : IoSeamState := { s0 with reservedChildren := s0.reservedChildren ++ [child] }
  let s2 : IoSeamState :=
    { s1 with handles := s1.handles ++
        [{ id := listenerHid, generation := Generation.mk 0, phase := .open,
           isListener := false, isStream := false, bound := false }] }
  let s3 : IoSeamState :=
    { s2 with requests := s2.requests ++
        [{ key := key, bound := 1, kind := .listenerAccept, status := .pending,
           bufferReleased := false, backendRetired := false, physicalAck := false }] }
  let s4 : IoSeamState :=
    { (s3.setRequestTerminal key (.acceptCompleted child) true) with
      reservedChildren := s3.reservedChildren.filter (fun c => decide (c ≠ child))
      terminalEvents := s3.terminalEvents ++ [(key, .acceptCompleted child)] }
  have h1 : IoSeamStep (.childReserved child) s0 s1 :=
    IoSeamStep.reserveChild (s := s0) (child := child) (by decide) (by decide)
  have h2 : IoSeamStep (.handleRegistered listenerHid (Generation.mk 0)) s1 s2 :=
    IoSeamStep.registerHandle (s := s1) (hid := listenerHid)
      (gen := Generation.mk 0) (by decide) (by decide)
  have h3 : IoSeamStep (.submittedTyped key .listenerAccept 1) s2 s3 :=
    IoSeamStep.submitTyped (s := s2) (key := key) (kind := .listenerAccept)
      (bound := 1) (by decide) (by decide) (by decide) (by decide)
  have h4 : IoSeamStep (.terminal key (.acceptCompleted child)) s3 s4 :=
    IoSeamStep.complete (s := s3) key (.acceptCompleted child)
      (by decide) (by decide) (by decide) (by decide) (by
        intro c hc
        cases hc
        right
        decide)
  have hr1 : IoSeamReachable s1 :=
    IoSeamReachable.step (ev := .childReserved child) IoSeamReachable.init h1
  have hr2 : IoSeamReachable s2 :=
    IoSeamReachable.step (ev := .handleRegistered listenerHid (Generation.mk 0)) hr1 h2
  have hr3 : IoSeamReachable s3 :=
    IoSeamReachable.step (ev := .submittedTyped key .listenerAccept 1) hr2 h3
  refine ⟨s3, s4, key, child, hr3, ?_, h4⟩
  decide

theorem io_terminal_failure_reason_legal (r : RefusalClass) :
    legalTerminalFailure r = true -> r ≠ .wouldBlock ∧ r ≠ .backpressure ∧ r ≠ .busy := by
  cases r <;> simp [legalTerminalFailure]

theorem io_release_requires_physical_ack {s t : IoSeamState} {key : RequestKey}
    (h : IoSeamStep (.bufferReleased key) s t) :
    ∃ e ∈ s.requests, e.key = key ∧ e.status.isTerminal = true ∧
      e.physicalAck = true ∧ e.bufferReleased = false := by
  cases h with
  | releaseBuffer _ terminal => exact terminal

theorem io_cancel_won_requires_backend_ack {s t : IoSeamState} {key : RequestKey}
    (hinv : IoSeamInv s) (h : IoSeamStep (.cancelWon key) s t) :
    ∃ e ∈ t.requests, e.key = key ∧ e.status = .terminal .cancelled ∧
      e.physicalAck = false ∧ e.bufferReleased = false ∧
      ¬ (∃ u, IoSeamStep (.bufferReleased key) t u) := by
  cases h with
  | winCancel key live handleCurrent freshTerminal =>
      rcases live with ⟨e0, he0, hkey0, hauth⟩
      have hcond : e0.status.isTerminal = false := by
        rcases hauth with hs | ⟨hs, _⟩ <;> simp [hs, IoRequestStatus.isTerminal]
      have hbuf0 : e0.bufferReleased = false := by
        cases hb : e0.bufferReleased with
        | false => rfl
        | true =>
            have ht := hinv.buffer_release_terminal e0 he0 hb
            rw [hcond] at ht; cases ht
      let e' : IoRequestEntry :=
        { e0 with status := .terminal .cancelled, physicalAck := false }
      have hmem : e' ∈ (s.setRequestTerminal key .cancelled false).requests := by
        simp only [IoSeamState.setRequestTerminal, List.mem_map]
        refine ⟨e0, he0, ?_⟩
        simp [hkey0, hcond, e']
      refine ⟨e', hmem, hkey0, rfl, rfl, hbuf0, ?_⟩
      intro hrel
      rcases hrel with ⟨u, step⟩
      have htinv : IoSeamInv { (s.setRequestTerminal key .cancelled false) with
          terminalEvents := s.terminalEvents ++ [(key, .cancelled)] } :=
        ioSeam_step_inv (IoSeamStep.winCancel (s := s) key ⟨e0, he0, hkey0, hauth⟩
          handleCurrent freshTerminal) hinv
      cases step with
      | releaseBuffer _ term =>
          rcases term with ⟨e2, he2, hkey2, hterm2, hack2, hbrel2⟩
          have heq := io_requests_key_unique htinv.requests_nodup he2 hmem
            (by rw [hkey2, hkey0])
          subst heq
          simp [e'] at hack2

theorem io_reuse_invalidates_readiness {s t : IoSeamState} {hid : HandleId}
    {newGen : Generation} (h : IoSeamStep (.handleReused hid newGen) s t) :
    ∀ r ∈ t.readiness, r.handleId = hid -> r.active = false := by
  cases h with
  | reuseHandle present =>
      intro r hr hhid
      simp only [IoSeamState.invalidateReadinessForHandle, List.mem_map] at hr
      rcases hr with ⟨r0, hr0, rfl⟩
      by_cases h : r0.handleId = hid
      · simp [h]
      · simp [h] at hhid

theorem io_stale_readiness_unobservable_after_reuse {s t : IoSeamState}
    {hid : HandleId} {newGen : Generation}
    (h : IoSeamStep (.handleReused hid newGen) s t) :
    ∀ gen tok, ¬ (∃ u, IoSeamStep (.readinessObserved hid gen tok) t u) := by
  intro gen tok hobs
  rcases hobs with ⟨u, step⟩
  cases step with
  | observeReadiness active present =>
      rcases active with ⟨r, hr, hhid, hgen, htok, hact⟩
      have hr' := io_reuse_invalidates_readiness h r hr hhid
      rw [hr'] at hact; cases hact

theorem io_close_requires_readiness_withdrawn {s t : IoSeamState}
    {hid : HandleId} {gen : Generation}
    (h : IoSeamStep (.handleClosed hid gen) s t) :
    ∀ r ∈ s.readiness, ¬ (r.handleId = hid ∧ r.generation = gen ∧ r.active = true) := by
  cases h with
  | closeHandleEmpty openPhase empty noReadiness => exact noReadiness
  | settleHandle closingPhase empty noReadiness => exact noReadiness

theorem io_close_closing_requires_readiness_withdrawn {s t : IoSeamState}
    {hid : HandleId} {gen : Generation}
    (h : IoSeamStep (.handleClosing hid gen) s t) :
    ∀ r ∈ s.readiness, ¬ (r.handleId = hid ∧ r.generation = gen ∧ r.active = true) := by
  cases h with
  | closeHandlePending openPhase live noReadiness => exact noReadiness

theorem io_submit_requires_canonical_fresh {s t : IoSeamState} {key : RequestKey}
    {bound : Nat} (h : IoSeamStep (.submitted key bound) s t) :
    ∀ e ∈ s.requests, e.key.canonical ≠ key.canonical := by
  cases h with
  | submit openHandle fresh notClosed bounded => exact fresh

theorem io_submit_typed_requires_canonical_fresh {s t : IoSeamState} {key : RequestKey}
    {kind : IoRequestKind} {bound : Nat}
    (h : IoSeamStep (.submittedTyped key kind bound) s t) :
    ∀ e ∈ s.requests, e.key.canonical ≠ key.canonical := by
  cases h with
  | submitTyped openHandle fresh notClosed bounded => exact fresh

theorem io_duplicate_canonical_request_refused {s : IoSeamState} {key : RequestKey}
    {e : IoRequestEntry} (he : e ∈ s.requests)
    (hcanon : e.key.canonical = key.canonical) :
    (∀ bound, ¬ (∃ t, IoSeamStep (.submitted key bound) s t)) ∧
      (∀ kind bound, ¬ (∃ t, IoSeamStep (.submittedTyped key kind bound) s t)) := by
  constructor
  · intro bound h
    rcases h with ⟨t, step⟩
    cases step with
    | submit _ fresh _ _ => exact fresh e he hcanon
  · intro kind bound h
    rcases h with ⟨t, step⟩
    cases step with
    | submitTyped _ fresh _ _ => exact fresh e he hcanon

theorem io_closed_pending_unreachable :
    ¬ (∃ s, IoSeamReachable s ∧ ∃ h ∈ s.handles, h.phase = .closed ∧
      ∃ e ∈ s.requests, e.key.handleId = h.id ∧ e.status.isPending = true) := by
  intro hex
  rcases hex with ⟨s, hr, h, hhmem, hclosed, e, he, hk, hp⟩
  exact io_closed_handle_no_pending hr hhmem hclosed ⟨e, he, hk, hp⟩

/-- Positive timer re-arm witness: re-arming the same timer id at a higher generation replaces the
old entry; old-generation fire is refused while new-generation fire succeeds. -/
theorem io_timer_rearm_new_generation_witness :
    ∃ (tid : TimerId) (tok : TokenId) (sArmed0 sArmed1 sClock sFired : IoSeamState),
      IoSeamReachable sArmed1 ∧
        IoSeamStep (.timerArmed tid (Generation.mk 0) tok 5) ioSeamInitial sArmed0 ∧
        IoSeamStep (.timerArmed tid (Generation.mk 1) tok 10) sArmed0 sArmed1 ∧
        sArmed1.timers = [{ id := tid, generation := Generation.mk 1, tokenId := tok,
                             due := 10, armed := true, fired := false }] ∧
        ¬ (∃ u, IoSeamStep (.timerFired tid (Generation.mk 0)) sArmed1 u) ∧
        IoSeamStep (.clockAdvanced 10) sArmed1 sClock ∧
        IoSeamStep (.timerFired tid (Generation.mk 1)) sClock sFired ∧
        IoSeamReachable sFired ∧
        sFired.timers = [{ id := tid, generation := Generation.mk 1, tokenId := tok,
                           due := 10, armed := false, fired := true }] := by
  let tid : TimerId := TimerId.mk 1
  let tok : TokenId := TokenId.mk 1
  let gen0 : Generation := Generation.mk 0
  let gen1 : Generation := Generation.mk 1
  let s0 := ioSeamInitial
  let s1 : IoSeamState :=
    { s0 with timers := [{ id := tid, generation := gen0, tokenId := tok, due := 5,
                           armed := true, fired := false }] }
  let s2 : IoSeamState :=
    { s1 with timers := [{ id := tid, generation := gen1, tokenId := tok, due := 10,
                           armed := true, fired := false }] }
  let s3 : IoSeamState := { s2 with clock := s2.clock + 10 }
  let s4 : IoSeamState :=
    { s3 with timers := s3.timers.map (fun t =>
        if t.id = tid ∧ t.generation = gen1 ∧ t.fired = false
          then { t with armed := false, fired := true } else t) }
  have h1 : IoSeamStep (.timerArmed tid gen0 tok 5) s0 s1 :=
    IoSeamStep.armTimer (s := s0) (tid := tid) (gen := gen0) (tok := tok) (duration := 5)
      (by decide)
  have h2 : IoSeamStep (.timerArmed tid gen1 tok 10) s1 s2 :=
    IoSeamStep.armTimer (s := s1) (tid := tid) (gen := gen1) (tok := tok) (duration := 10)
      (by decide)
  have h3 : IoSeamStep (.clockAdvanced 10) s2 s3 := IoSeamStep.advanceClock s2 10
  have h4 : IoSeamStep (.timerFired tid gen1) s3 s4 :=
    IoSeamStep.fireTimer (s := s3) (tid := tid) (gen := gen1) (by decide)
  have hr1 : IoSeamReachable s1 := IoSeamReachable.step IoSeamReachable.init h1
  have hr2 : IoSeamReachable s2 := IoSeamReachable.step hr1 h2
  have hr4 : IoSeamReachable s4 :=
    IoSeamReachable.step (IoSeamReachable.step hr2 h3) h4
  have hOld : ¬ (∃ u, IoSeamStep (.timerFired tid gen0) s2 u) := by
    intro h
    rcases h with ⟨u, step⟩
    cases step with
    | fireTimer armed =>
        rcases armed with ⟨t, ht, hid, hgen, ha, hf, hdue⟩
        simp [s2, s1, s0, ioSeamInitial, gen0, gen1, tid] at ht
        subst ht
        simp [gen0, gen1] at hgen
  refine ⟨tid, tok, s1, s2, s3, s4, hr2, h1, h2, by decide, hOld, h3, h4, hr4, by decide⟩

/-- Negative fixture theorem: a handle already closed at generation 0 cannot have a pending
generation-0 request; such a state is not reachable. -/
theorem io_closed_generation_pending_negative :
    ¬ (∃ s : IoSeamState, IoSeamReachable s ∧
      (∃ h ∈ s.handles, h.id = HandleId.mk 1 ∧ h.generation = Generation.mk 0 ∧
        h.phase = .closed) ∧
      ∃ e ∈ s.requests, e.key.handleId = HandleId.mk 1 ∧ e.status.isPending = true) := by
  intro hex
  rcases hex with ⟨s, hr, hexh, hexe⟩
  rcases hexh with ⟨h, hhmem, hidEq, hgenEq, hclosed⟩
  rcases hexe with ⟨e, he, hk, hp⟩
  exact io_closed_handle_no_pending hr hhmem hclosed
    ⟨e, he, hk.trans hidEq.symm, hp⟩

theorem resource_permanent_failure_no_success_same_generation
    (s : ResourceState) (hclosed : s.closed = false) (hfail : s.failed = true)
    (validInput : Bool) (n : Nat) :
    (s.repeatOffers validInput n).failed = true ∧
      (s.repeatOffers validInput n).closed = false ∧
      (s.repeatOffers validInput n).generation = s.generation ∧
      (s.repeatTakes n).failed = true ∧
      (s.repeatTakes n).closed = false ∧
      (s.repeatTakes n).generation = s.generation ∧
      ((s.repeatOffers validInput n).offer validInput).2 = .refused .unrecoverable ∧
      (s.repeatTakes n).take.2 = .refused .unrecoverable := by
  induction n with
  | zero =>
      refine ⟨hfail, hclosed, rfl, hfail, hclosed, rfl, ?_, ?_⟩ <;>
        simp [ResourceState.repeatOffers, ResourceState.repeatTakes,
          ResourceState.offer, ResourceState.take, hclosed, hfail]
  | succ n ih =>
      have hof : ResourceState.repeatOffers s validInput (n + 1) =
          ResourceState.repeatOffers s validInput n := by
        simp [ResourceState.repeatOffers, ResourceState.offer, ih.1, ih.2.1]
      have htk : ResourceState.repeatTakes s (n + 1) = ResourceState.repeatTakes s n := by
        simp [ResourceState.repeatTakes, ResourceState.take, ih.2.2.2.1, ih.2.2.2.2.1]
      rw [hof, htk]
      refine ⟨ih.1, ih.2.1, ih.2.2.1, ih.2.2.2.1, ih.2.2.2.2.1, ih.2.2.2.2.2.1,
        ih.2.2.2.2.2.2.1, ih.2.2.2.2.2.2.2⟩

def ioSampleHandle : HandleId := HandleId.mk 1
def ioSampleGen : Generation := Generation.mk 0
def ioSampleTok : TokenId := TokenId.mk 0
def ioKey1 : RequestKey :=
  { handleId := ioSampleHandle, generation := ioSampleGen,
    requestId := RequestId.mk 1, tokenId := ioSampleTok }
def ioKey2 : RequestKey :=
  { handleId := ioSampleHandle, generation := ioSampleGen,
    requestId := RequestId.mk 2, tokenId := TokenId.mk 1 }

def ioS1 : IoSeamState :=
  { ioSeamInitial with handles :=
      [{ id := ioSampleHandle, generation := ioSampleGen, phase := .open,
         isListener := false, isStream := false, bound := false }] }
def ioS2 : IoSeamState :=
  { ioS1 with readiness :=
      [{ handleId := ioSampleHandle, generation := ioSampleGen,
         tokenId := ioSampleTok, active := true }] }
def ioS3 : IoSeamState :=
  { ioS2 with readinessObservations := ioS2.readinessObservations + 1 }
def ioS4 : IoSeamState :=
  { ioS3 with readiness := ioS3.readiness.map (fun r =>
      if r.handleId = ioSampleHandle ∧ r.generation = ioSampleGen ∧
          r.tokenId = ioSampleTok then { r with active := false } else r) }
def ioS5 : IoSeamState :=
  { ioS4 with requests := ioS4.requests ++
      [{ key := ioKey1, bound := 4, kind := .streamRead, status := .pending,
         bufferReleased := false, backendRetired := false, physicalAck := false }] }
def ioS6 : IoSeamState :=
  { ioS5 with requests := ioS5.requests ++
      [{ key := ioKey2, bound := 4, kind := .streamRead, status := .pending,
         bufferReleased := false, backendRetired := false, physicalAck := false }] }
def ioS7 : IoSeamState :=
  { ioS6 with handles := ioS6.handles.map (fun h =>
      if h.id = ioSampleHandle ∧ h.generation = ioSampleGen then
        { h with phase := .closing } else h) }
def ioS8 : IoSeamState := ioS7.setRequestStatus ioKey1 .cancelRequested
def ioS9 : IoSeamState :=
  { (ioS8.setRequestTerminal ioKey1 .cancelled false) with
      terminalEvents := ioS8.terminalEvents ++ [(ioKey1, .cancelled)] }
def ioS10 : IoSeamState := ioS9.setPhysicalAck ioKey1
def ioS11 : IoSeamState := ioS10.setBufferReleased ioKey1
def ioS12 : IoSeamState := ioS11.setBackendRetired ioKey1

def ioReachableSample : IoSeamState := ioS12

theorem io_reachable_positive_sample :
    IoSeamReachable ioReachableSample ∧
      ioReachableSample.handlePhaseOf ioSampleHandle = some .closing ∧
      ioReachableSample.requests.length = 2 ∧
      ioReachableSample.requestStatusOf ioKey1 = some (.terminal .cancelled) ∧
      ioReachableSample.requestStatusOf ioKey2 = some .pending ∧
      ioReachableSample.bufferReleasedOf ioKey1 = true ∧
      ioReachableSample.backendRetiredOf ioKey1 = true ∧
      ioReachableSample.readiness.all (fun r => r.active = false) = true ∧
      ioReachableSample.readinessObservations = 1 ∧
      ioReachableSample.terminalEvents.map Prod.fst = [ioKey1] := by
  have h1 : IoSeamStep (.handleRegistered ioSampleHandle ioSampleGen) ioSeamInitial ioS1 :=
    IoSeamStep.registerHandle (s := ioSeamInitial) (hid := ioSampleHandle)
      (gen := ioSampleGen) (by decide) (by decide)
  have h2 : IoSeamStep (.readinessRegistered ioSampleHandle ioSampleGen ioSampleTok) ioS1 ioS2 :=
    IoSeamStep.registerReadiness (s := ioS1) (key := ioKey1) (by decide) (by decide)
  have h3 : IoSeamStep (.readinessObserved ioSampleHandle ioSampleGen ioSampleTok) ioS2 ioS3 :=
    IoSeamStep.observeReadiness (s := ioS2) (hid := ioSampleHandle)
      (gen := ioSampleGen) (tok := ioSampleTok) (by decide) (by decide)
  have h4 : IoSeamStep (.readinessWithdrawn ioSampleHandle ioSampleGen ioSampleTok) ioS3 ioS4 :=
    IoSeamStep.cancelReadiness (s := ioS3) (hid := ioSampleHandle)
      (gen := ioSampleGen) (tok := ioSampleTok) (by decide)
  have h5 : IoSeamStep (.submittedTyped ioKey1 .streamRead 4) ioS4 ioS5 :=
    IoSeamStep.submitTyped (s := ioS4) (key := ioKey1) (kind := .streamRead)
      (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have h6 : IoSeamStep (.submittedTyped ioKey2 .streamRead 4) ioS5 ioS6 :=
    IoSeamStep.submitTyped (s := ioS5) (key := ioKey2) (kind := .streamRead)
      (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have h7 : IoSeamStep (.handleClosing ioSampleHandle ioSampleGen) ioS6 ioS7 :=
    IoSeamStep.closeHandlePending (s := ioS6) (hid := ioSampleHandle)
      (gen := ioSampleGen) (by decide) (by decide) (by decide)
  have h8 : IoSeamStep (.cancelRequested ioKey1) ioS7 ioS8 :=
    IoSeamStep.requestCancel (s := ioS7) (key := ioKey1) (by decide) (by decide)
  have h9 : IoSeamStep (.cancelWon ioKey1) ioS8 ioS9 :=
    IoSeamStep.winCancel (s := ioS8) (key := ioKey1) (by decide) (by decide) (by decide)
  have h10 : IoSeamStep (.backendAcknowledged ioKey1) ioS9 ioS10 :=
    IoSeamStep.ackBackendCompletion (s := ioS9) (key := ioKey1) (by decide)
  have h11 : IoSeamStep (.bufferReleased ioKey1) ioS10 ioS11 :=
    IoSeamStep.releaseBuffer (s := ioS10) (key := ioKey1) (by decide)
  have h12 : IoSeamStep (.backendRetired ioKey1) ioS11 ioS12 :=
    IoSeamStep.retireBackend (s := ioS11) (key := ioKey1) (by decide)
  have hr1 : IoSeamReachable ioS1 := IoSeamReachable.step IoSeamReachable.init h1
  have hr2 : IoSeamReachable ioS2 := IoSeamReachable.step hr1 h2
  have hr3 : IoSeamReachable ioS3 := IoSeamReachable.step hr2 h3
  have hr4 : IoSeamReachable ioS4 := IoSeamReachable.step hr3 h4
  have hr5 : IoSeamReachable ioS5 := IoSeamReachable.step hr4 h5
  have hr6 : IoSeamReachable ioS6 := IoSeamReachable.step hr5 h6
  have hr7 : IoSeamReachable ioS7 := IoSeamReachable.step hr6 h7
  have hr8 : IoSeamReachable ioS8 := IoSeamReachable.step hr7 h8
  have hr9 : IoSeamReachable ioS9 := IoSeamReachable.step hr8 h9
  have hr10 : IoSeamReachable ioS10 := IoSeamReachable.step hr9 h10
  have hr11 : IoSeamReachable ioS11 := IoSeamReachable.step hr10 h11
  have hr12 : IoSeamReachable ioS12 := IoSeamReachable.step hr11 h12
  exact ⟨hr12, by decide, by decide, by decide, by decide, by decide, by decide,
    by decide, by decide, by decide⟩

/-- Pure reference capability seam used for constructive realizable I/O paths. -/
private def refRefusalClass (st : IoSeamState) (target : RefusalTarget)
    (inputSupported : Bool) : RefusalClass :=
  if !inputSupported then .invalid
  else match target with
    | .none => .busy
    | .handle h => if st.handleClosedOrClosingAnyGen h then .closed else .busy
    | .handleGen h g =>
        match st.handlePhaseAtGen h g with
        | some .closing => .closed
        | some .closed => .closed
        | _ => .busy

private def refRefuseFor (st : IoSeamState) (target : RefusalTarget)
    (inputSupported : Bool) : SeamOutcome :=
  { state := st, event := .refused (refRefusalClass st target inputSupported),
    admitted := false }

def refRegState (st : IoSeamState) (key : RequestKey) : IoSeamState :=
  { st with readiness := st.readiness ++
      [{ handleId := key.handleId, generation := key.generation,
         tokenId := key.tokenId, active := true }] }

def refWithdrawState (st : IoSeamState) (key : RequestKey) : IoSeamState :=
  { st with readiness := st.readiness.map (fun r =>
      if r.handleId = key.handleId ∧ r.generation = key.generation ∧
          r.tokenId = key.tokenId then { r with active := false } else r) }

def refFindOpenHandle? (st : IoSeamState) (hid : HandleId) : Option IoHandleEntry :=
  st.handles.find? (fun h => decide (h.id = hid ∧ h.phase = .open))

def refNoActiveReadiness (st : IoSeamState) (hid : HandleId) (gen : Generation) : Bool :=
  !(st.readiness.any (fun r => decide
      (r.handleId = hid ∧ r.generation = gen ∧ r.active = true)))

def refCloseHandleState (st : IoSeamState) (hid : HandleId) (gen : Generation) : IoSeamState :=
  { st with handles := st.handles.map (fun h =>
      if h.id = hid ∧ h.generation = gen then { h with phase := .closed } else h) }

def refWakeState (st : IoSeamState) : IoSeamState :=
  { st with loopWakePending := true, loopWakeCoalesced := (if st.loopWakePending then st.loopWakeCoalesced + 1 else st.loopWakeCoalesced) }

def refBindState (st : IoSeamState) (hid : HandleId) : IoSeamState :=
  { st with handles := st.handles ++
      [{ id := hid, generation := Generation.mk 0, phase := .open,
         isListener := false, isStream := false, bound := false }] }

def refSubmitState (st : IoSeamState) (key : RequestKey) (bound : Nat)
    (kind : IoRequestKind) : IoSeamState :=
  { st with requests := st.requests ++
      [{ key := key, bound := bound, kind := kind, status := .pending,
         bufferReleased := false, backendRetired := false, physicalAck := false }] }

def refNextTimerGen (st : IoSeamState) : Generation :=
  Generation.mk (st.timers.foldl (fun m t => Nat.max m t.generation.val) 0 + 1)

private theorem foldl_max_ge_start (xs : List IoTimerEntry) (m : Nat) :
    m ≤ xs.foldl (fun acc t => Nat.max acc t.generation.val) m := by
  induction xs generalizing m with
  | nil => simp
  | cons x xs ih =>
      simp only [List.foldl_cons]
      exact Nat.le_trans (Nat.le_max_left m x.generation.val)
        (ih (Nat.max m x.generation.val))

private theorem foldl_max_ge_mem (xs : List IoTimerEntry) (m : Nat) :
    ∀ t ∈ xs, t.generation.val ≤
      xs.foldl (fun acc t => Nat.max acc t.generation.val) m := by
  induction xs generalizing m with
  | nil => intro t ht; cases ht
  | cons x xs ih =>
      intro t ht
      simp only [List.mem_cons] at ht
      simp only [List.foldl_cons]
      rcases ht with rfl | htail
      · exact Nat.le_trans (Nat.le_max_right m t.generation.val)
          (foldl_max_ge_start xs (Nat.max m t.generation.val))
      · exact ih (Nat.max m x.generation.val) t htail

private theorem refNextTimerGen_fresh (st : IoSeamState) (tid : TimerId) :
    ∀ t ∈ st.timers, t.id = tid →
      t.generation.val < (refNextTimerGen st).val := by
  intro t ht _
  have hle := foldl_max_ge_mem st.timers 0 t ht
  simp only [refNextTimerGen]
  omega

def refTimerArmState (st : IoSeamState) (dur : Nat) (tid : TimerId) (tok : TokenId) : IoSeamState :=
  let gen := refNextTimerGen st
  { st with timers :=
      (st.timers.filter (fun t => decide (t.id ≠ tid))) ++
        [{ id := tid, generation := gen, tokenId := tok,
           due := st.clock + dur, armed := true, fired := false }] }

def refTimerCancelState (st : IoSeamState) (key : TimerKey) : IoSeamState :=
  { st with timers := st.timers.map (fun t =>
      if t.id = key.timerId ∧ t.generation = key.generation ∧
          t.tokenId = key.tokenId then { t with armed := false } else t) }

def refHandleGen (st : IoSeamState) (hid : HandleId) : Generation :=
  match st.handles.find? (fun h => decide (h.id = hid)) with
  | some h => h.generation | none => Generation.mk 0

def referenceSeam : CapabilitySeam Nat Nat Nat Nat Nat Nat where
  readinessRegister := fun _ st h key =>
    if decide (key.handleId = HandleId.mk h) &&
        st.handles.any (fun hh => decide (hh.id = key.handleId ∧
          hh.generation = key.generation ∧ hh.phase = .open)) &&
        !(st.readiness.any (fun r => decide (r.handleId = key.handleId ∧
          r.generation = key.generation ∧ r.tokenId = key.tokenId))) then
      { state := refRegState st key,
        event := .readinessRegistered key.handleId key.generation key.tokenId,
        admitted := true }
    else refRefuseFor st (.handleGen key.handleId key.generation)
      (decide (key.handleId = HandleId.mk h))
  readinessCancel := fun _ st h key =>
    if decide (key.handleId = HandleId.mk h) &&
        st.readiness.any (fun r => decide (r.handleId = key.handleId ∧
          r.generation = key.generation ∧ r.tokenId = key.tokenId ∧ r.active = true)) then
      { state := refWithdrawState st key,
        event := .readinessWithdrawn key.handleId key.generation key.tokenId,
        admitted := true }
    else refRefuseFor st (.handleGen key.handleId key.generation)
      (decide (key.handleId = HandleId.mk h))
  cancel := fun _ st tok key =>
    if decide (TokenId.mk tok = key.tokenId) &&
        st.requests.any (fun e => decide (e.key = key ∧ e.status = .pending)) &&
        st.handles.any (fun hh => decide (hh.id = key.handleId ∧
          hh.generation = key.generation)) then
      { state := st.setRequestStatus key .cancelRequested,
        event := .cancelRequested key, admitted := true }
    else refRefuseFor st (.handleGen key.handleId key.generation)
      (decide (TokenId.mk tok = key.tokenId))
  closeHandle := fun _ st h hid =>
    match refFindOpenHandle? st hid with
    | some hh =>
        if decide (HandleId.mk h = hid) &&
            !st.hasLiveRequests hid && refNoActiveReadiness st hid hh.generation then
          { state := refCloseHandleState st hid hh.generation,
            event := .handleClosed hid hh.generation, admitted := true }
        else refRefuseFor st (.handle hid) (decide (HandleId.mk h = hid))
    | none => refRefuseFor st (.handle hid) (decide (HandleId.mk h = hid))
  timerArm := fun _ st dur tid tok =>
    let gen := refNextTimerGen st
    { state := refTimerArmState st dur tid tok,
      event := .timerArmed tid gen tok (st.clock + dur), admitted := true }
  timerCancel := fun _ st key =>
    if st.timers.any (fun t => decide (t.id = key.timerId ∧
        t.generation = key.generation ∧ t.tokenId = key.tokenId ∧ t.armed = true)) then
      { state := refTimerCancelState st key,
        event := .timerCancelled key.timerId key.generation key.tokenId, admitted := true }
    else refRefuseFor st .none true
  clockNow := fun _ st => st.clock
  wakeCrossThread := fun _ st _ =>
    { state := refWakeState st, event := .loopWakeQueued, admitted := true }
  listenerBind := fun _ st l hid =>
    if decide (HandleId.mk l = hid) &&
        !(st.handles.any (fun hh => decide (hh.id = hid))) &&
        !(st.reservedChildren.any (fun c => decide (c = hid))) then
      { state := refBindState st hid,
        event := .handleRegistered hid (Generation.mk 0), admitted := true }
    else refRefuseFor st (.handle hid) (decide (HandleId.mk l = hid))
  listenerAccept := fun _ st listener hid key =>
    if decide (HandleId.mk listener = hid) && decide (key.handleId = hid) &&
        st.handles.any (fun hh => decide (hh.id = key.handleId ∧
          hh.generation = key.generation ∧ hh.phase = .open)) &&
        !(st.handles.any (fun hh => decide (hh.id = key.handleId ∧ hh.phase = .closed))) &&
        !(st.requests.any (fun e => decide (e.key.canonical = key.canonical))) then
      { state := refSubmitState st key 1 .listenerAccept,
        event := .submittedTyped key .listenerAccept 1, admitted := true }
    else refRefuseFor st (.handleGen key.handleId key.generation)
      (decide (HandleId.mk listener = hid) && decide (key.handleId = hid))
  streamConnect := fun _ st stream hid key =>
    if decide (HandleId.mk stream = hid) && decide (key.handleId = hid) &&
        st.handles.any (fun hh => decide (hh.id = key.handleId ∧
          hh.generation = key.generation ∧ hh.phase = .open)) &&
        !(st.handles.any (fun hh => decide (hh.id = key.handleId ∧ hh.phase = .closed))) &&
        !(st.requests.any (fun e => decide (e.key.canonical = key.canonical))) then
      { state := refSubmitState st key 1 .streamConnect,
        event := .submittedTyped key .streamConnect 1, admitted := true }
    else refRefuseFor st (.handleGen key.handleId key.generation)
      (decide (HandleId.mk stream = hid) && decide (key.handleId = hid))
  streamRead := fun _ st stream hid bound key =>
    if decide (0 < bound) && decide (HandleId.mk stream = hid) &&
        decide (key.handleId = hid) &&
        st.handles.any (fun hh => decide (hh.id = key.handleId ∧
          hh.generation = key.generation ∧ hh.phase = .open)) &&
        !(st.handles.any (fun hh => decide (hh.id = key.handleId ∧ hh.phase = .closed))) &&
        !(st.requests.any (fun e => decide (e.key.canonical = key.canonical))) then
      { state := refSubmitState st key bound .streamRead,
        event := .submittedTyped key .streamRead bound, admitted := true }
    else refRefuseFor st (.handleGen key.handleId key.generation)
      (decide (0 < bound) && decide (HandleId.mk stream = hid) &&
        decide (key.handleId = hid))
  streamWrite := fun _ st stream hid bytes bound key =>
    if decide (0 < bound) && decide (HandleId.mk stream = hid) &&
        decide (key.handleId = hid) &&
        st.handles.any (fun hh => decide (hh.id = key.handleId ∧
          hh.generation = key.generation ∧ hh.phase = .open)) &&
        !(st.handles.any (fun hh => decide (hh.id = key.handleId ∧ hh.phase = .closed))) &&
        !(st.requests.any (fun e => decide (e.key.canonical = key.canonical))) then
      { state := refSubmitState st key bound (.streamWrite bytes),
        event := .submittedTyped key (.streamWrite bytes) bound, admitted := true }
    else refRefuseFor st (.handleGen key.handleId key.generation)
      (decide (0 < bound) && decide (HandleId.mk stream = hid) &&
        decide (key.handleId = hid))
  streamClose := fun _ st str hid =>
    match refFindOpenHandle? st hid with
    | some hh =>
        if decide (HandleId.mk str = hid) &&
            !st.hasLiveRequests hid && refNoActiveReadiness st hid hh.generation then
          { state := refCloseHandleState st hid hh.generation,
            event := .handleClosed hid hh.generation, admitted := true }
        else refRefuseFor st (.handle hid) (decide (HandleId.mk str = hid))
    | none => refRefuseFor st (.handle hid) (decide (HandleId.mk str = hid))

private theorem any_true_imp {α : Type} {p : α → Bool} {l : List α}
    (h : l.any p = true) : ∃ x ∈ l, p x = true := by
  simpa using (List.any_eq_true.mp h)

private theorem not_any_false {α : Type} {p : α → Bool} {l : List α}
    (h : (!l.any p) = true) : ∀ x ∈ l, p x = false := by
  intro x hx
  have hf : l.any p = false := by simpa using h
  have hn := (List.any_eq_false.mp hf) x hx
  cases hp : p x <;> simp_all

private theorem handleOpen_of_any {st : IoSeamState} {key : RequestKey}
    (h : st.handles.any (fun h => decide (h.id = key.handleId ∧
      h.generation = key.generation ∧ h.phase = .open)) = true) :
    HandleOpen st key.handleId key.generation := by
  rcases any_true_imp h with ⟨h, hmem, hp⟩
  rcases of_decide_eq_true hp with ⟨hid, hgen, hphase⟩
  exact ⟨h, hmem, hid, hgen, hphase⟩

private theorem handlePresent_of_any {st : IoSeamState} {key : RequestKey}
    (h : st.handles.any (fun h => decide (h.id = key.handleId ∧
      h.generation = key.generation)) = true) :
    HandlePresent st key.handleId key.generation := by
  rcases any_true_imp h with ⟨h, hmem, hp⟩
  rcases of_decide_eq_true hp with ⟨hid, hgen⟩
  exact ⟨h, hmem, hid, hgen⟩

private theorem requestPending_of_any {st : IoSeamState} {key : RequestKey}
    (h : st.requests.any (fun e => decide (e.key = key ∧ e.status = .pending)) = true) :
    ∃ e ∈ st.requests, e.key = key ∧ e.status = .pending := by
  rcases any_true_imp h with ⟨e, hmem, hp⟩
  rcases of_decide_eq_true hp with ⟨hkey, hstatus⟩
  exact ⟨e, hmem, hkey, hstatus⟩

private theorem readinessActive_of_any {st : IoSeamState} {key : RequestKey}
    (h : st.readiness.any (fun r => decide (r.handleId = key.handleId ∧
      r.generation = key.generation ∧ r.tokenId = key.tokenId ∧ r.active = true)) = true) :
    ReadinessActive st key.handleId key.generation key.tokenId := by
  rcases any_true_imp h with ⟨r, hmem, hp⟩
  rcases of_decide_eq_true hp with ⟨hid, hgen, htok, hactive⟩
  exact ⟨r, hmem, hid, hgen, htok, hactive⟩

private theorem timerArmed_of_any {st : IoSeamState} {key : TimerKey}
    (h : st.timers.any (fun t => decide (t.id = key.timerId ∧
      t.generation = key.generation ∧ t.tokenId = key.tokenId ∧ t.armed = true)) = true) :
    ∃ t ∈ st.timers, t.id = key.timerId ∧ t.generation = key.generation ∧
      t.tokenId = key.tokenId ∧ t.armed = true := by
  rcases any_true_imp h with ⟨t, hmem, hp⟩
  rcases of_decide_eq_true hp with ⟨hid, hgen, htok, harmed⟩
  exact ⟨t, hmem, hid, hgen, htok, harmed⟩

private theorem readiness_fresh_of_notAny {st : IoSeamState} {key : RequestKey}
    (h : (!(st.readiness.any (fun r => decide (r.handleId = key.handleId ∧
      r.generation = key.generation ∧ r.tokenId = key.tokenId)))) = true) :
    ∀ r ∈ st.readiness, ¬(r.handleId = key.handleId ∧
      r.generation = key.generation ∧ r.tokenId = key.tokenId) := by
  intro r hr hcond
  have hfalse := not_any_false h r hr
  have htrue : decide (r.handleId = key.handleId ∧
      r.generation = key.generation ∧ r.tokenId = key.tokenId) = true := by
    simp [hcond]
  rw [htrue] at hfalse
  cases hfalse

private theorem not_closed_handles_of_notAny {st : IoSeamState} {key : RequestKey}
    (h : (!(st.handles.any (fun h => decide (h.id = key.handleId ∧
      h.phase = .closed)))) = true) :
    ∀ h ∈ st.handles, h.id = key.handleId → h.phase ≠ .closed := by
  intro hh hm hEq hphase
  have hfalse := not_any_false h hh hm
  have htrue : decide (hh.id = key.handleId ∧ hh.phase = .closed) = true := by
    simp [hEq, hphase]
  rw [htrue] at hfalse
  cases hfalse

private theorem canonical_fresh_of_notAny {st : IoSeamState} {key : RequestKey}
    (h : (!(st.requests.any (fun e => decide (e.key.canonical = key.canonical)))) = true) :
    ∀ e ∈ st.requests, e.key.canonical ≠ key.canonical := by
  intro e he hEq
  have hfalse := not_any_false h e he
  have htrue : decide (e.key.canonical = key.canonical) = true := by simp [hEq]
  rw [htrue] at hfalse
  cases hfalse

private theorem noActiveReadiness_of_true {st : IoSeamState} {hid : HandleId}
    {gen : Generation} (h : refNoActiveReadiness st hid gen = true) :
    ∀ r ∈ st.readiness, ¬(r.handleId = hid ∧ r.generation = gen ∧ r.active = true) := by
  unfold refNoActiveReadiness at h
  intro r hr hcond
  have hfalse := not_any_false h r hr
  have htrue : decide (r.handleId = hid ∧ r.generation = gen ∧ r.active = true) = true := by
    simp [hcond]
  rw [htrue] at hfalse
  cases hfalse

private theorem no_handle_of_notAny {st : IoSeamState} {hid : HandleId}
    (h : (!(st.handles.any (fun h => decide (h.id = hid)))) = true) :
    ∀ h ∈ st.handles, h.id ≠ hid := by
  intro hh hm hEq
  have hfalse := not_any_false h hh hm
  have htrue : decide (hh.id = hid) = true := by simp [hEq]
  rw [htrue] at hfalse
  cases hfalse

private theorem findOpen_some_props {st : IoSeamState} {hid : HandleId}
    {h : IoHandleEntry} (hf : refFindOpenHandle? st hid = some h) :
    h ∈ st.handles ∧ h.id = hid ∧ h.phase = .open := by
  unfold refFindOpenHandle? at hf
  have hmem := List.mem_of_find?_eq_some hf
  have hp := List.find?_some hf
  rcases of_decide_eq_true hp with ⟨hidEq, hphase⟩
  exact ⟨hmem, hidEq, hphase⟩

private theorem no_reserved_of_notAny {st : IoSeamState} {hid : HandleId}
    (h : (!(st.reservedChildren.any (fun c => decide (c = hid)))) = true) :
    hid ∉ st.reservedChildren := by
  intro hmem
  have hfalse := not_any_false h hid hmem
  have htrue : decide (hid = hid) = true := by simp
  rw [htrue] at hfalse
  cases hfalse

private theorem legal_of_invalid_closed_busy {method : CapabilityKind} {r : RefusalClass}
    (hm : method ≠ .clockNow)
    (hr : r = .invalid ∨ r = .closed ∨ r = .busy) :
    legalRefusalFor method r = true := by
  rcases hr with rfl | rfl | rfl <;>
    cases method <;> first | exact absurd rfl hm | simp [legalRefusalFor]

private theorem refRefusalClass_mem (st : IoSeamState) (target : RefusalTarget)
    (input : Bool) :
    refRefusalClass st target input = .invalid ∨
      refRefusalClass st target input = .closed ∨
      refRefusalClass st target input = .busy := by
  unfold refRefusalClass
  split
  · exact Or.inl rfl
  · cases target with
    | none =>
        dsimp only
        exact Or.inr (Or.inr rfl)
    | handle h =>
        dsimp only
        by_cases hb : st.handleClosedOrClosingAnyGen h = true
        · rw [if_pos hb]; exact Or.inr (Or.inl rfl)
        · rw [if_neg hb]; exact Or.inr (Or.inr rfl)
    | handleGen h g =>
        dsimp only
        cases st.handlePhaseAtGen h g with
        | none =>
            dsimp only
            exact Or.inr (Or.inr rfl)
        | some ph =>
            cases ph <;> dsimp only <;>
              first | exact Or.inr (Or.inl rfl) | exact Or.inr (Or.inr rfl)

private theorem refRefusalClass_causeValid {st : IoSeamState} {method : CapabilityKind}
    {target : RefusalTarget} {input : Bool}
    (hm : method ≠ .clockNow)
    (hnone : target = .none → method = .timerCancel ∨ method = .wakeCrossThread) :
    RefusalCauseValid st method target input false
      (refRefusalClass st target input) = true := by
  unfold refRefusalClass
  cases input with
  | false =>
      simp only [Bool.not_false, ite_true]
      cases method <;> first | exact absurd rfl hm | simp [RefusalCauseValid]
  | true =>
      simp only [Bool.not_true, Bool.false_eq_true, ite_false]
      cases target with
      | none =>
          rcases hnone rfl with h | h <;> simp [RefusalCauseValid, h]
      | handle hid =>
          cases hb : st.handleClosedOrClosingAnyGen hid <;>
            simp [RefusalCauseValid, hb]
      | handleGen hid gen =>
          cases hph : st.handlePhaseAtGen hid gen with
          | none => simp [RefusalCauseValid, hph]
          | some ph => cases ph <;> simp [RefusalCauseValid, hph]

private theorem outcomeAgrees_refuseFor {st : IoSeamState} {method : CapabilityKind}
    {target : RefusalTarget} {input : Bool}
    (hm : method ≠ .clockNow)
    (hnone : target = .none → method = .timerCancel ∨ method = .wakeCrossThread)
    (acceptEvent : SeamEvent → Prop) :
    OutcomeAgrees st (refRefuseFor st target input) method target input acceptEvent := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · unfold SeamOutcome.WellFormed refRefuseFor
    exact Or.inl ⟨rfl, rfl, refRefusalClass st target input, rfl⟩
  · intro h; cases h
  · intro _; exact ⟨_, rfl, legal_of_invalid_closed_busy hm
      (refRefusalClass_mem st target input)⟩
  · intro _; exact ⟨_, rfl, refRefusalClass_causeValid hm hnone⟩

private theorem outcomeAgrees_accept {st state : IoSeamState} {event : SeamEvent}
    {method : CapabilityKind} {target : RefusalTarget} {inputSupported : Bool}
    {acceptEvent : SeamEvent → Prop}
    (h : IoSeamStep event st state) (hevent : acceptEvent event) :
    OutcomeAgrees st { state := state, event := event, admitted := true }
      method target inputSupported acceptEvent := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · unfold SeamOutcome.WellFormed
    exact Or.inr ⟨rfl, h⟩
  · intro _; exact hevent
  · intro hf; cases hf
  · intro hf; cases hf

private theorem refSeam_readinessRegister_agrees (st : IoSeamState) (h : Nat)
    (key : RequestKey) :
    OutcomeAgrees st (referenceSeam.readinessRegister 0 st h key) .readinessRegister
      (.handleGen key.handleId key.generation)
      (decide (key.handleId = HandleId.mk h))
      (fun ev => ev = .readinessRegistered key.handleId key.generation key.tokenId ∧
        key.handleId = HandleId.mk h) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨⟨halias, hopenAny⟩, hfreshAny⟩
    have hopen := handleOpen_of_any hopenAny
    have hfresh := readiness_fresh_of_notAny hfreshAny
    exact outcomeAgrees_accept
      (IoSeamStep.registerReadiness (s := st) (key := key) hopen hfresh)
      ⟨rfl, halias⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_readinessCancel_agrees (st : IoSeamState) (h : Nat)
    (key : RequestKey) :
    OutcomeAgrees st (referenceSeam.readinessCancel 0 st h key) .readinessCancel
      (.handleGen key.handleId key.generation)
      (decide (key.handleId = HandleId.mk h))
      (fun ev => ev = .readinessWithdrawn key.handleId key.generation key.tokenId ∧
        key.handleId = HandleId.mk h) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨halias, hactiveAny⟩
    have hactive := readinessActive_of_any hactiveAny
    exact outcomeAgrees_accept
      (IoSeamStep.cancelReadiness (s := st) (hid := key.handleId)
        (gen := key.generation) (tok := key.tokenId) hactive)
      ⟨rfl, halias⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_cancel_agrees (st : IoSeamState) (tok : Nat)
    (key : RequestKey) :
    OutcomeAgrees st (referenceSeam.cancel 0 st tok key) .cancel
      (.handleGen key.handleId key.generation)
      (decide (TokenId.mk tok = key.tokenId))
      (fun ev => (ev = .cancelRequested key ∨ ev = .cancelWon key) ∧
        TokenId.mk tok = key.tokenId) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨⟨halias, hpendingAny⟩, hpresentAny⟩
    have hpending := requestPending_of_any hpendingAny
    have hpresent := handlePresent_of_any hpresentAny
    exact outcomeAgrees_accept
      (IoSeamStep.requestCancel (s := st) (key := key) hpending hpresent)
      ⟨Or.inl rfl, halias⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_timerArm_agrees (st : IoSeamState) (dur : Nat)
    (tid : TimerId) (tok : TokenId) :
    OutcomeAgrees st (referenceSeam.timerArm 0 st dur tid tok) .timerArm .none true
      (fun ev => ∃ gen, ev = .timerArmed tid gen tok (st.clock + dur)) := by
  unfold referenceSeam
  dsimp only
  exact outcomeAgrees_accept
    (IoSeamStep.armTimer (s := st) (tid := tid) (gen := refNextTimerGen st)
      (tok := tok) (duration := dur) (refNextTimerGen_fresh st tid))
    ⟨refNextTimerGen st, rfl⟩

private theorem refSeam_timerCancel_agrees (st : IoSeamState) (key : TimerKey) :
    OutcomeAgrees st (referenceSeam.timerCancel 0 st key) .timerCancel .none true
      (fun ev => ev = .timerCancelled key.timerId key.generation key.tokenId) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    have harmed := timerArmed_of_any hcond
    exact outcomeAgrees_accept
      (IoSeamStep.cancelTimer (s := st) (tid := key.timerId)
        (gen := key.generation) (tok := key.tokenId) harmed) rfl
  · exact outcomeAgrees_refuseFor (by decide) (by intro _; exact Or.inl rfl) _

private theorem refSeam_wakeCrossThread_agrees (st : IoSeamState) (tok : Nat) :
    OutcomeAgrees st (referenceSeam.wakeCrossThread 0 st tok) .wakeCrossThread .none true
      (fun ev => ev = .loopWakeQueued) := by
  unfold referenceSeam
  dsimp only
  exact outcomeAgrees_accept (IoSeamStep.wakeCrossThread st) rfl

private theorem refSeam_listenerBind_agrees (st : IoSeamState) (l : Nat)
    (hid : HandleId) :
    OutcomeAgrees st (referenceSeam.listenerBind 0 st l hid) .listenerBind
      (.handle hid) (decide (HandleId.mk l = hid))
      (fun ev => ∃ gen, ev = .handleRegistered hid gen ∧ HandleId.mk l = hid) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨⟨halias, hnoHandleAny⟩, hnoReservedAny⟩
    have hfresh := no_handle_of_notAny hnoHandleAny
    have hnotReserved := no_reserved_of_notAny hnoReservedAny
    exact outcomeAgrees_accept
      (IoSeamStep.registerHandle (s := st) (hid := hid) (gen := Generation.mk 0)
        hfresh hnotReserved)
      ⟨Generation.mk 0, rfl, halias⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_closeHandle_agrees (st : IoSeamState) (h : Nat)
    (hid : HandleId) :
    OutcomeAgrees st (referenceSeam.closeHandle 0 st h hid) .closeHandle
      (.handle hid) (decide (HandleId.mk h = hid))
      (fun ev => ((∃ gen, ev = .handleClosing hid gen) ∨
        (∃ gen, ev = .handleClosed hid gen)) ∧ HandleId.mk h = hid) := by
  unfold referenceSeam
  dsimp only
  generalize hfind : refFindOpenHandle? st hid = f
  cases f with
  | none =>
      simp [hfind]
      exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _
  | some h0 =>
      simp only [hfind]
      split
      · rename_i hcond
        simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
        rcases hcond with ⟨⟨halias, hliveAny⟩, hnoReadAny⟩
        rcases findOpen_some_props hfind with ⟨hmem, h0id, h0phase⟩
        have hopenPhase : HandleOpenPhase st hid h0.generation :=
          ⟨h0, hmem, h0id, rfl, h0phase⟩
        have hlive : st.hasLiveRequests hid = false := by simpa using hliveAny
        have hnoRead := noActiveReadiness_of_true hnoReadAny
        exact outcomeAgrees_accept
          (IoSeamStep.closeHandleEmpty (s := st) (hid := hid)
            (gen := h0.generation) hopenPhase hlive hnoRead)
          ⟨Or.inr ⟨h0.generation, rfl⟩, halias⟩
      · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_streamClose_agrees (st : IoSeamState) (str : Nat)
    (hid : HandleId) :
    OutcomeAgrees st (referenceSeam.streamClose 0 st str hid) .streamClose
      (.handle hid) (decide (HandleId.mk str = hid))
      (fun ev => (∃ gen, ev = .handleClosed hid gen) ∧ HandleId.mk str = hid) := by
  unfold referenceSeam
  dsimp only
  generalize hfind : refFindOpenHandle? st hid = f
  cases f with
  | none =>
      simp [hfind]
      exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _
  | some h0 =>
      simp only [hfind]
      split
      · rename_i hcond
        simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
        rcases hcond with ⟨⟨halias, hliveAny⟩, hnoReadAny⟩
        rcases findOpen_some_props hfind with ⟨hmem, h0id, h0phase⟩
        have hopenPhase : HandleOpenPhase st hid h0.generation :=
          ⟨h0, hmem, h0id, rfl, h0phase⟩
        have hlive : st.hasLiveRequests hid = false := by simpa using hliveAny
        have hnoRead := noActiveReadiness_of_true hnoReadAny
        exact outcomeAgrees_accept
          (IoSeamStep.closeHandleEmpty (s := st) (hid := hid)
            (gen := h0.generation) hopenPhase hlive hnoRead)
          ⟨⟨h0.generation, rfl⟩, halias⟩
      · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_listenerAccept_agrees (st : IoSeamState) (listener : Nat)
    (hid : HandleId) (key : RequestKey) :
    OutcomeAgrees st (referenceSeam.listenerAccept 0 st listener hid key) .listenerAccept
      (.handleGen key.handleId key.generation)
      (decide (HandleId.mk listener = hid) && decide (key.handleId = hid))
      (fun ev => ∃ bound, ev = .submittedTyped key .listenerAccept bound ∧
        key.handleId = hid ∧ HandleId.mk listener = hid) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨⟨⟨⟨halias1, halias2⟩, hopenAny⟩, hnoClosedAny⟩, hfreshAny⟩
    have hopen := handleOpen_of_any hopenAny
    have hfresh := canonical_fresh_of_notAny hfreshAny
    have hnotClosed := not_closed_handles_of_notAny hnoClosedAny
    exact outcomeAgrees_accept
      (IoSeamStep.submitTyped (s := st) (key := key) (kind := .listenerAccept)
        (bound := 1) hopen hfresh hnotClosed (by decide))
      ⟨1, rfl, halias2, halias1⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_streamConnect_agrees (st : IoSeamState) (stream : Nat)
    (hid : HandleId) (key : RequestKey) :
    OutcomeAgrees st (referenceSeam.streamConnect 0 st stream hid key) .streamConnect
      (.handleGen key.handleId key.generation)
      (decide (HandleId.mk stream = hid) && decide (key.handleId = hid))
      (fun ev => ∃ bound, ev = .submittedTyped key .streamConnect bound ∧
        key.handleId = hid ∧ HandleId.mk stream = hid) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨⟨⟨⟨halias1, halias2⟩, hopenAny⟩, hnoClosedAny⟩, hfreshAny⟩
    have hopen := handleOpen_of_any hopenAny
    have hfresh := canonical_fresh_of_notAny hfreshAny
    have hnotClosed := not_closed_handles_of_notAny hnoClosedAny
    exact outcomeAgrees_accept
      (IoSeamStep.submitTyped (s := st) (key := key) (kind := .streamConnect)
        (bound := 1) hopen hfresh hnotClosed (by decide))
      ⟨1, rfl, halias2, halias1⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_streamRead_agrees (st : IoSeamState) (stream : Nat)
    (hid : HandleId) (bound : Nat) (key : RequestKey) :
    OutcomeAgrees st (referenceSeam.streamRead 0 st stream hid bound key) .streamRead
      (.handleGen key.handleId key.generation)
      (decide (0 < bound) && decide (HandleId.mk stream = hid) &&
        decide (key.handleId = hid))
      (fun ev => (ev = .submitted key bound ∨
        ev = .submittedTyped key .streamRead bound) ∧
        key.handleId = hid ∧ HandleId.mk stream = hid) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨⟨⟨⟨⟨hbounded, hstreamAlias⟩, hkeyAlias⟩, hopenAny⟩,
      hnoClosedAny⟩, hfreshAny⟩
    have hopen := handleOpen_of_any hopenAny
    have hfresh := canonical_fresh_of_notAny hfreshAny
    have hnotClosed := not_closed_handles_of_notAny hnoClosedAny
    exact outcomeAgrees_accept
      (IoSeamStep.submitTyped (s := st) (key := key) (kind := .streamRead)
        (bound := bound) hopen hfresh hnotClosed hbounded)
      ⟨Or.inr rfl, hkeyAlias, hstreamAlias⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

private theorem refSeam_streamWrite_agrees (st : IoSeamState) (stream : Nat)
    (hid : HandleId) (bytes : Nat) (bound : Nat) (key : RequestKey) :
    OutcomeAgrees st (referenceSeam.streamWrite 0 st stream hid bytes bound key) .streamWrite
      (.handleGen key.handleId key.generation)
      (decide (0 < bound) && decide (HandleId.mk stream = hid) &&
        decide (key.handleId = hid))
      (fun ev => ev = .submittedTyped key (.streamWrite bytes) bound ∧
        key.handleId = hid ∧ HandleId.mk stream = hid) := by
  unfold referenceSeam
  dsimp only
  split
  · rename_i hcond
    simp only [Bool.and_eq_true, Bool.not_eq_true, decide_eq_true_eq] at hcond
    rcases hcond with ⟨⟨⟨⟨⟨hbounded, hstreamAlias⟩, hkeyAlias⟩, hopenAny⟩,
      hnoClosedAny⟩, hfreshAny⟩
    have hopen := handleOpen_of_any hopenAny
    have hfresh := canonical_fresh_of_notAny hfreshAny
    have hnotClosed := not_closed_handles_of_notAny hnoClosedAny
    exact outcomeAgrees_accept
      (IoSeamStep.submitTyped (s := st) (key := key) (kind := .streamWrite bytes)
        (bound := bound) hopen hfresh hnotClosed hbounded)
      ⟨rfl, hkeyAlias, hstreamAlias⟩
  · exact outcomeAgrees_refuseFor (by decide) (by intro hh; cases hh) _

theorem referenceSeam_accepts_each_method :
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.readinessRegister 0 s 1 ioKey1).admitted = true ∧
      (referenceSeam.readinessRegister 0 s 1 ioKey1).event =
        .readinessRegistered ioSampleHandle ioSampleGen ioSampleTok ∧
      IoSeamStep (.readinessRegistered ioSampleHandle ioSampleGen ioSampleTok) s
        (referenceSeam.readinessRegister 0 s 1 ioKey1).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.readinessCancel 0 s 1 ioKey1).admitted = true ∧
      (referenceSeam.readinessCancel 0 s 1 ioKey1).event =
        .readinessWithdrawn ioSampleHandle ioSampleGen ioSampleTok ∧
      IoSeamStep (.readinessWithdrawn ioSampleHandle ioSampleGen ioSampleTok) s
        (referenceSeam.readinessCancel 0 s 1 ioKey1).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.cancel 0 s 0 ioKey1).admitted = true ∧
      (referenceSeam.cancel 0 s 0 ioKey1).event = .cancelRequested ioKey1 ∧
      IoSeamStep (.cancelRequested ioKey1) s
        (referenceSeam.cancel 0 s 0 ioKey1).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.closeHandle 0 s 1 ioSampleHandle).admitted = true ∧
      (referenceSeam.closeHandle 0 s 1 ioSampleHandle).event =
        .handleClosed ioSampleHandle ioSampleGen ∧
      IoSeamStep (.handleClosed ioSampleHandle ioSampleGen) s
        (referenceSeam.closeHandle 0 s 1 ioSampleHandle).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.timerArm 0 s 5 (TimerId.mk 0) (TokenId.mk 0)).admitted = true ∧
      (referenceSeam.timerArm 0 s 5 (TimerId.mk 0) (TokenId.mk 0)).event =
        .timerArmed (TimerId.mk 0) (refNextTimerGen s) (TokenId.mk 0) (s.clock + 5) ∧
      IoSeamStep (.timerArmed (TimerId.mk 0) (refNextTimerGen s) (TokenId.mk 0)
          (s.clock + 5)) s
        (referenceSeam.timerArm 0 s 5 (TimerId.mk 0) (TokenId.mk 0)).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.timerCancel 0 s
        { timerId := TimerId.mk 0, generation := refNextTimerGen ioSeamInitial,
          tokenId := TokenId.mk 0 }).admitted = true ∧
      (referenceSeam.timerCancel 0 s
        { timerId := TimerId.mk 0, generation := refNextTimerGen ioSeamInitial,
          tokenId := TokenId.mk 0 }).event =
        .timerCancelled (TimerId.mk 0) (refNextTimerGen ioSeamInitial) (TokenId.mk 0) ∧
      IoSeamStep (.timerCancelled (TimerId.mk 0) (refNextTimerGen ioSeamInitial)
          (TokenId.mk 0)) s
        (referenceSeam.timerCancel 0 s
          { timerId := TimerId.mk 0, generation := refNextTimerGen ioSeamInitial,
            tokenId := TokenId.mk 0 }).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      referenceSeam.clockNow 0 s = s.clock) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.wakeCrossThread 0 s 0).admitted = true ∧
      (referenceSeam.wakeCrossThread 0 s 0).event = .loopWakeQueued ∧
      IoSeamStep .loopWakeQueued s
        (referenceSeam.wakeCrossThread 0 s 0).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.listenerBind 0 s 9 (HandleId.mk 9)).admitted = true ∧
      (referenceSeam.listenerBind 0 s 9 (HandleId.mk 9)).event =
        .handleRegistered (HandleId.mk 9) (Generation.mk 0) ∧
      IoSeamStep (.handleRegistered (HandleId.mk 9) (Generation.mk 0)) s
        (referenceSeam.listenerBind 0 s 9 (HandleId.mk 9)).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.listenerAccept 0 s 1 ioSampleHandle ioKey1).admitted = true ∧
      (referenceSeam.listenerAccept 0 s 1 ioSampleHandle ioKey1).event =
        .submittedTyped ioKey1 .listenerAccept 1 ∧
      IoSeamStep (.submittedTyped ioKey1 .listenerAccept 1) s
        (referenceSeam.listenerAccept 0 s 1 ioSampleHandle ioKey1).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.streamConnect 0 s 1 ioSampleHandle ioKey1).admitted = true ∧
      (referenceSeam.streamConnect 0 s 1 ioSampleHandle ioKey1).event =
        .submittedTyped ioKey1 .streamConnect 1 ∧
      IoSeamStep (.submittedTyped ioKey1 .streamConnect 1) s
        (referenceSeam.streamConnect 0 s 1 ioSampleHandle ioKey1).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.streamRead 0 s 1 ioSampleHandle 4 ioKey1).admitted = true ∧
      (referenceSeam.streamRead 0 s 1 ioSampleHandle 4 ioKey1).event =
        .submittedTyped ioKey1 .streamRead 4 ∧
      IoSeamStep (.submittedTyped ioKey1 .streamRead 4) s
        (referenceSeam.streamRead 0 s 1 ioSampleHandle 4 ioKey1).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.streamWrite 0 s 1 ioSampleHandle 4 4 ioKey1).admitted = true ∧
      (referenceSeam.streamWrite 0 s 1 ioSampleHandle 4 4 ioKey1).event =
        .submittedTyped ioKey1 (.streamWrite 4) 4 ∧
      IoSeamStep (.submittedTyped ioKey1 (.streamWrite 4) 4) s
        (referenceSeam.streamWrite 0 s 1 ioSampleHandle 4 4 ioKey1).state) ∧
    (∃ s : IoSeamState, IoSeamReachable s ∧
      (referenceSeam.streamClose 0 s 1 ioSampleHandle).admitted = true ∧
      (referenceSeam.streamClose 0 s 1 ioSampleHandle).event =
        .handleClosed ioSampleHandle ioSampleGen ∧
      IoSeamStep (.handleClosed ioSampleHandle ioSampleGen) s
        (referenceSeam.streamClose 0 s 1 ioSampleHandle).state) := by
  let hid : HandleId := ioSampleHandle
  let gen : Generation := ioSampleGen
  let tok : TokenId := ioSampleTok
  let sOpen : IoSeamState := ioS1
  let sReg : IoSeamState := refRegState sOpen ioKey1
  let sPending : IoSeamState := refSubmitState sOpen ioKey1 4 .streamRead
  let sTimer : IoSeamState := refTimerArmState ioSeamInitial 5 (TimerId.mk 0) tok
  let sWake : IoSeamState := refWakeState ioSeamInitial
  let sBind : IoSeamState := refBindState ioSeamInitial (HandleId.mk 9)
  let sAccept : IoSeamState := refSubmitState sOpen ioKey1 1 .listenerAccept
  let sConnect : IoSeamState := refSubmitState sOpen ioKey1 1 .streamConnect
  let sWrite : IoSeamState := refSubmitState sOpen ioKey1 4 (.streamWrite 4)
  let sClosed : IoSeamState := refCloseHandleState sOpen hid gen
  have hOpen : IoSeamReachable sOpen :=
    IoSeamReachable.step (ev := .handleRegistered hid gen) IoSeamReachable.init
      (IoSeamStep.registerHandle (s := ioSeamInitial) (hid := hid) (gen := gen)
        (by decide) (by decide))
  have hReg : IoSeamReachable sReg :=
    IoSeamReachable.step (ev := .readinessRegistered hid gen tok) hOpen
      (IoSeamStep.registerReadiness (s := sOpen) (key := ioKey1) (by decide) (by decide))
  have hPending : IoSeamReachable sPending :=
    IoSeamReachable.step (ev := .submittedTyped ioKey1 .streamRead 4) hOpen
      (IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .streamRead)
        (bound := 4) (by decide) (by decide) (by decide) (by decide))
  have hTimer : IoSeamReachable sTimer :=
    IoSeamReachable.step (ev := .timerArmed (TimerId.mk 0) (refNextTimerGen ioSeamInitial)
        tok 5) IoSeamReachable.init
      (IoSeamStep.armTimer (s := ioSeamInitial) (tid := TimerId.mk 0)
        (gen := refNextTimerGen ioSeamInitial) (tok := tok) (duration := 5) (by decide))
  have hWake : IoSeamReachable sWake :=
    IoSeamReachable.step (ev := .loopWakeQueued) IoSeamReachable.init
      (IoSeamStep.wakeCrossThread ioSeamInitial)
  have hBind : IoSeamReachable sBind :=
    IoSeamReachable.step (ev := .handleRegistered (HandleId.mk 9) (Generation.mk 0))
      IoSeamReachable.init
      (IoSeamStep.registerHandle (s := ioSeamInitial) (hid := HandleId.mk 9)
        (gen := Generation.mk 0) (by decide) (by decide))
  have hAccept : IoSeamReachable sAccept :=
    IoSeamReachable.step (ev := .submittedTyped ioKey1 .listenerAccept 1) hOpen
      (IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .listenerAccept)
        (bound := 1) (by decide) (by decide) (by decide) (by decide))
  have hConnect : IoSeamReachable sConnect :=
    IoSeamReachable.step (ev := .submittedTyped ioKey1 .streamConnect 1) hOpen
      (IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .streamConnect)
        (bound := 1) (by decide) (by decide) (by decide) (by decide))
  have hWrite : IoSeamReachable sWrite :=
    IoSeamReachable.step (ev := .submittedTyped ioKey1 (.streamWrite 4) 4) hOpen
      (IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .streamWrite 4)
        (bound := 4) (by decide) (by decide) (by decide) (by decide))
  have hClosed : IoSeamReachable sClosed :=
    IoSeamReachable.step (ev := .handleClosed hid gen) hOpen
      (IoSeamStep.closeHandleEmpty (s := sOpen) (hid := hid) (gen := gen)
        (by decide) (by decide) (by decide))
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · refine ⟨sOpen, hOpen, rfl, rfl, ?_⟩
    exact IoSeamStep.registerReadiness (s := sOpen) (key := ioKey1) (by decide) (by decide)
  · refine ⟨sReg, hReg, rfl, rfl, ?_⟩
    exact IoSeamStep.cancelReadiness (s := sReg) (hid := hid) (gen := gen) (tok := tok)
      (by decide)
  · refine ⟨sPending, hPending, rfl, rfl, ?_⟩
    exact IoSeamStep.requestCancel (s := sPending) (key := ioKey1) (by decide) (by decide)
  · refine ⟨sOpen, hOpen, rfl, rfl, ?_⟩
    exact IoSeamStep.closeHandleEmpty (s := sOpen) (hid := hid) (gen := gen)
      (by decide) (by decide) (by decide)
  · refine ⟨ioSeamInitial, IoSeamReachable.init, rfl, rfl, ?_⟩
    exact IoSeamStep.armTimer (s := ioSeamInitial) (tid := TimerId.mk 0)
      (gen := refNextTimerGen ioSeamInitial) (tok := tok) (duration := 5) (by decide)
  · refine ⟨sTimer, hTimer, rfl, rfl, ?_⟩
    exact IoSeamStep.cancelTimer (s := sTimer) (tid := TimerId.mk 0)
      (gen := refNextTimerGen ioSeamInitial) (tok := tok) (by decide)
  · exact ⟨ioSeamInitial, IoSeamReachable.init, rfl⟩
  · refine ⟨ioSeamInitial, IoSeamReachable.init, rfl, rfl, ?_⟩
    exact IoSeamStep.wakeCrossThread ioSeamInitial
  · refine ⟨ioSeamInitial, IoSeamReachable.init, rfl, rfl, ?_⟩
    exact IoSeamStep.registerHandle (s := ioSeamInitial) (hid := HandleId.mk 9)
      (gen := Generation.mk 0) (by decide) (by decide)
  · refine ⟨sOpen, hOpen, rfl, rfl, ?_⟩
    exact IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .listenerAccept)
      (bound := 1) (by decide) (by decide) (by decide) (by decide)
  · refine ⟨sOpen, hOpen, rfl, rfl, ?_⟩
    exact IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .streamConnect)
      (bound := 1) (by decide) (by decide) (by decide) (by decide)
  · refine ⟨sOpen, hOpen, rfl, rfl, ?_⟩
    exact IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .streamRead)
      (bound := 4) (by decide) (by decide) (by decide) (by decide)
  · refine ⟨sOpen, hOpen, rfl, rfl, ?_⟩
    exact IoSeamStep.submitTyped (s := sOpen) (key := ioKey1) (kind := .streamWrite 4)
      (bound := 4) (by decide) (by decide) (by decide) (by decide)
  · refine ⟨sOpen, hOpen, rfl, rfl, ?_⟩
    exact IoSeamStep.closeHandleEmpty (s := sOpen) (hid := hid) (gen := gen)
      (by decide) (by decide) (by decide)

private theorem ioSampleReachable : IoSeamReachable ioS1 :=
  IoSeamReachable.step (ev := .handleRegistered ioSampleHandle ioSampleGen)
    IoSeamReachable.init
    (IoSeamStep.registerHandle (s := ioSeamInitial) (hid := ioSampleHandle)
      (gen := ioSampleGen) (by decide) (by decide))

private theorem ioS2Reachable : IoSeamReachable ioS2 :=
  IoSeamReachable.step (ev := .readinessRegistered ioSampleHandle ioSampleGen ioSampleTok)
    ioSampleReachable
    (IoSeamStep.registerReadiness (s := ioS1) (key := ioKey1) (by decide) (by decide))

private theorem ioS3Reachable : IoSeamReachable ioS3 :=
  IoSeamReachable.step (ev := .readinessObserved ioSampleHandle ioSampleGen ioSampleTok)
    ioS2Reachable
    (IoSeamStep.observeReadiness (s := ioS2) (hid := ioSampleHandle)
      (gen := ioSampleGen) (tok := ioSampleTok) (by decide) (by decide))

private theorem ioS4Reachable : IoSeamReachable ioS4 :=
  IoSeamReachable.step (ev := .readinessWithdrawn ioSampleHandle ioSampleGen ioSampleTok)
    ioS3Reachable
    (IoSeamStep.cancelReadiness (s := ioS3) (hid := ioSampleHandle)
      (gen := ioSampleGen) (tok := ioSampleTok) (by decide))

private theorem ioS5Reachable : IoSeamReachable ioS5 :=
  IoSeamReachable.step (ev := .submittedTyped ioKey1 .streamRead 4)
    ioS4Reachable
    (IoSeamStep.submitTyped (s := ioS4) (key := ioKey1) (kind := .streamRead)
      (bound := 4) (by decide) (by decide) (by decide) (by decide))

private theorem refTimerArmInitialReachable :
    IoSeamReachable (refTimerArmState ioSeamInitial 5 (TimerId.mk 0) ioSampleTok) :=
  IoSeamReachable.step
    (ev := .timerArmed (TimerId.mk 0) (refNextTimerGen ioSeamInitial) ioSampleTok 5)
    IoSeamReachable.init
    (IoSeamStep.armTimer (s := ioSeamInitial) (tid := TimerId.mk 0)
      (gen := refNextTimerGen ioSeamInitial) (tok := ioSampleTok) (duration := 5)
      (by decide))

theorem referenceSeam_lawful :
    CapabilityLaw referenceSeam 0 0 0 1 1 0
      (fun n => HandleId.mk n) (fun n => HandleId.mk n) (fun n => HandleId.mk n)
      (fun n => TokenId.mk n) (fun n => n) IoSeamReachable := by
  refine {
    clock_determined := fun _ => rfl
    readinessRegister_valid := fun st h key =>
      (refSeam_readinessRegister_agrees st h key).wellFormed
    readinessCancel_valid := fun st h key =>
      (refSeam_readinessCancel_agrees st h key).wellFormed
    cancel_valid := fun st tok key =>
      (refSeam_cancel_agrees st tok key).wellFormed
    closeHandle_valid := fun st h hid =>
      (refSeam_closeHandle_agrees st h hid).wellFormed
    timerArm_valid := fun st dur tid tok =>
      (refSeam_timerArm_agrees st dur tid tok).wellFormed
    timerCancel_valid := fun st key =>
      (refSeam_timerCancel_agrees st key).wellFormed
    wakeCrossThread_valid := fun st tok =>
      (refSeam_wakeCrossThread_agrees st tok).wellFormed
    listenerBind_valid := fun st l hid =>
      (refSeam_listenerBind_agrees st l hid).wellFormed
    listenerAccept_valid := fun st l hid key =>
      (refSeam_listenerAccept_agrees st l hid key).wellFormed
    streamConnect_valid := fun st str hid key =>
      (refSeam_streamConnect_agrees st str hid key).wellFormed
    streamRead_valid := fun st str hid bound key =>
      (refSeam_streamRead_agrees st str hid bound key).wellFormed
    streamWrite_valid := fun st str hid bytes bound key =>
      (refSeam_streamWrite_agrees st str hid bytes bound key).wellFormed
    streamClose_valid := fun st str hid =>
      (refSeam_streamClose_agrees st str hid).wellFormed
    readiness_submit_shape := fun st h key hadmit => by
      rcases (refSeam_readinessRegister_agrees st h key).admitted_event hadmit with
        ⟨hev, _⟩
      rw [hev]
      rfl
    listenerAccept_submit_shape := fun st l hid key hadmit => by
      rcases (refSeam_listenerAccept_agrees st l hid key).admitted_event hadmit with
        ⟨b, hev, _, _⟩
      rw [hev]
      rfl
    streamConnect_submit_shape := fun st str hid key hadmit => by
      rcases (refSeam_streamConnect_agrees st str hid key).admitted_event hadmit with
        ⟨b, hev, _, _⟩
      rw [hev]
      rfl
    streamRead_submit_shape := fun st str hid bound key hadmit => by
      rcases (refSeam_streamRead_agrees st str hid bound key).admitted_event hadmit with
        ⟨hdisj, _⟩
      rcases hdisj with hsub | htyped
      · rw [hsub]; rfl
      · rw [htyped]; rfl
    streamWrite_submit_shape := fun st str hid bytes bound key hadmit => by
      rcases (refSeam_streamWrite_agrees st str hid bytes bound key).admitted_event hadmit with
        ⟨hev, _⟩
      rw [hev]
      rfl
    readinessRegister_accepts := ⟨ioS1, 1, ioKey1, ioSampleReachable, by decide⟩
    readinessCancel_accepts := ⟨ioS2, 1, ioKey1, ioS2Reachable, by decide⟩
    cancel_accepts := ⟨ioS5, 0, ioKey1, ioS5Reachable, by decide⟩
    closeHandle_accepts := ⟨ioS1, 1, ioSampleHandle, ioSampleReachable, by decide⟩
    timerArm_accepts :=
      ⟨ioSeamInitial, 5, TimerId.mk 0, ioSampleTok, IoSeamReachable.init, by decide⟩
    timerCancel_accepts :=
      ⟨refTimerArmState ioSeamInitial 5 (TimerId.mk 0) ioSampleTok,
        { timerId := TimerId.mk 0, generation := refNextTimerGen ioSeamInitial,
          tokenId := ioSampleTok },
        refTimerArmInitialReachable, by decide⟩
    wakeCrossThread_accepts := ⟨ioSeamInitial, 0, IoSeamReachable.init, by decide⟩
    listenerBind_accepts :=
      ⟨ioSeamInitial, 9, HandleId.mk 9, IoSeamReachable.init, by decide⟩
    listenerAccept_accepts :=
      ⟨ioS1, 1, ioSampleHandle, ioKey1, ioSampleReachable, by decide⟩
    streamConnect_accepts :=
      ⟨ioS1, 1, ioSampleHandle, ioKey1, ioSampleReachable, by decide⟩
    streamRead_accepts :=
      ⟨ioS1, 1, ioSampleHandle, 4, ioKey1, ioSampleReachable, by decide⟩
    streamWrite_accepts :=
      ⟨ioS1, 1, ioSampleHandle, 0, 4, ioKey1, ioSampleReachable, by decide⟩
    streamClose_accepts :=
      ⟨ioS1, 1, ioSampleHandle, ioSampleReachable, by decide⟩
    readinessRegister_agrees := fun st h key =>
      refSeam_readinessRegister_agrees st h key
    listenerAccept_agrees := fun st l hid key =>
      refSeam_listenerAccept_agrees st l hid key
    streamConnect_agrees := fun st str hid key =>
      refSeam_streamConnect_agrees st str hid key
    streamRead_agrees := fun st str hid bound key =>
      refSeam_streamRead_agrees st str hid bound key
    streamWrite_agrees := fun st str hid bytes bound key =>
      refSeam_streamWrite_agrees st str hid bytes bound key
    readinessCancel_agrees := fun st h key =>
      refSeam_readinessCancel_agrees st h key
    cancel_agrees := fun st tok key =>
      refSeam_cancel_agrees st tok key
    closeHandle_agrees := fun st h hid =>
      refSeam_closeHandle_agrees st h hid
    timerArm_agrees := fun st dur tid tok =>
      refSeam_timerArm_agrees st dur tid tok
    timerCancel_agrees := fun st key =>
      refSeam_timerCancel_agrees st key
    wakeCrossThread_agrees := fun st tok =>
      refSeam_wakeCrossThread_agrees st tok
    listenerBind_agrees := fun st l hid =>
      refSeam_listenerBind_agrees st l hid
    streamClose_agrees := fun st str hid =>
      refSeam_streamClose_agrees st str hid
    refusal_cause_legal := fun st method target o r inputSupported acceptEvent
        hagrees hev =>
      refusalCauseValid_of_outcomeAgrees hagrees hev
  }

/-- An admitted write submission carries a typed write event whose total is the input byte
length, keyed by the stream handle. -/
theorem capability_write_submission_event
    {Loop Handle Token Listener Stream Bytes : Type}
    {seam : CapabilitySeam Loop Handle Token Listener Stream Bytes}
    {loop : Loop} {handle : Handle} {token : Token} {listener : Listener}
    {stream : Stream} {bytes : Bytes}
    {handleOf : Handle → HandleId} {listenerOf : Listener → HandleId}
    {streamOf : Stream → HandleId} {tokenOf : Token → TokenId}
    {bytesLength : Bytes → Nat} {reachable : IoSeamState → Prop}
    (law : CapabilityLaw seam loop handle token listener stream bytes
      handleOf listenerOf streamOf tokenOf bytesLength reachable)
    (st : IoSeamState) (str : Stream) (hid : HandleId) (bs : Bytes)
    (bound : Nat) (key : RequestKey)
    (h : (seam.streamWrite loop st str hid bs bound key).admitted = true) :
    (seam.streamWrite loop st str hid bs bound key).event =
        .submittedTyped key (.streamWrite (bytesLength bs)) bound ∧
      key.handleId = streamOf str := by
  rcases (law.streamWrite_agrees st str hid bs bound key).admitted_event h with
    ⟨hev, hkeyHid, hstreamHid⟩
  exact ⟨hev, hkeyHid.trans hstreamHid.symm⟩

/-- Admitted listener-accept and stream-connect submissions carry typed events of their own kind
keyed by the handler's handle. -/
theorem capability_accept_connect_submission_event
    {Loop Handle Token Listener Stream Bytes : Type}
    {seam : CapabilitySeam Loop Handle Token Listener Stream Bytes}
    {loop : Loop} {handle : Handle} {token : Token} {listener : Listener}
    {stream : Stream} {bytes : Bytes}
    {handleOf : Handle → HandleId} {listenerOf : Listener → HandleId}
    {streamOf : Stream → HandleId} {tokenOf : Token → TokenId}
    {bytesLength : Bytes → Nat} {reachable : IoSeamState → Prop}
    (law : CapabilityLaw seam loop handle token listener stream bytes
      handleOf listenerOf streamOf tokenOf bytesLength reachable) :
    (∀ st l hid key, (seam.listenerAccept loop st l hid key).admitted = true →
      ∃ bound, (seam.listenerAccept loop st l hid key).event =
        .submittedTyped key .listenerAccept bound ∧ key.handleId = listenerOf l) ∧
    (∀ st str hid key, (seam.streamConnect loop st str hid key).admitted = true →
      ∃ bound, (seam.streamConnect loop st str hid key).event =
        .submittedTyped key .streamConnect bound ∧ key.handleId = streamOf str) :=
  ⟨fun st l hid key h => by
      rcases (law.listenerAccept_agrees st l hid key).admitted_event h with
        ⟨b, hev, hkeyHid, hlistenerHid⟩
      exact ⟨b, hev, hkeyHid.trans hlistenerHid.symm⟩,
    fun st str hid key h => by
      rcases (law.streamConnect_agrees st str hid key).admitted_event h with
        ⟨b, hev, hkeyHid, hstreamHid⟩
      exact ⟨b, hev, hkeyHid.trans hstreamHid.symm⟩⟩

/-- A write terminal event is shape-locked to the submitted write total and bound. -/
theorem capability_write_terminal_shape_locked {s t : IoSeamState} {key : RequestKey}
    {written total bound : Nat}
    (h : IoSeamStep (.terminal key (.writeCompleted written total)) s t)
    (e : IoRequestEntry) (he : e ∈ s.requests) (hkey : e.key = key)
    (hk : e.kind = .streamWrite total) (hb : e.bound = bound) :
    written ≤ total ∧ written ≤ bound := by
  have hs := io_terminal_shape_required h e he hkey
  rw [hk] at hs
  have hs' : total = total ∧ written ≤ total ∧ written ≤ e.bound := by
    simpa [IoRequestKind.acceptsTerminal] using hs
  rcases hs' with ⟨_, hle, hleB⟩
  exact ⟨hle, by simpa [hb] using hleB⟩

/-- Every agreeing outcome satisfies well-formedness, admitted event agreement, legal refusal
classification and valid refusal cause. -/
theorem capability_every_outcome_method_agrees {Loop Handle Token Listener Stream Bytes : Type}
    {seam : CapabilitySeam Loop Handle Token Listener Stream Bytes}
    {loop : Loop} {handle : Handle} {token : Token} {listener : Listener}
    {stream : Stream} {bytes : Bytes}
    {handleOf : Handle → HandleId} {listenerOf : Listener → HandleId}
    {streamOf : Stream → HandleId} {tokenOf : Token → TokenId}
    {bytesLength : Bytes → Nat} {reachable : IoSeamState → Prop}
    (_law : CapabilityLaw seam loop handle token listener stream bytes
      handleOf listenerOf streamOf tokenOf bytesLength reachable)
    (st : IoSeamState) (method : CapabilityKind) (target : RefusalTarget)
    (o : SeamOutcome) (inputSupported : Bool) (acceptEvent : SeamEvent → Prop)
    (h : OutcomeAgrees st o method target inputSupported acceptEvent) :
    o.WellFormed st ∧ (o.admitted = true → acceptEvent o.event) ∧
      (o.admitted = false → ∃ r : RefusalClass, o.event = .refused r ∧
        legalRefusalFor method r = true ∧
        RefusalCauseValid st method target inputSupported o.externalFailure r = true) := by
  rcases h with ⟨hw, he, hl, hc⟩
  refine ⟨hw, he, ?_⟩
  intro hf
  rcases hl hf with ⟨r1, he1, hleg⟩
  rcases hc hf with ⟨r2, he2, hvalid⟩
  rw [he1] at he2
  injection he2 with heq
  subst heq
  exact ⟨r1, he1, hleg, hvalid⟩

/-- For the pure `referenceSeam` instance, every advertised non-clock capability has a reachable
(`IoSeamReachable`) accepted input, matching the reachability witnesses the law requires. -/
theorem capability_success_existentials_reachable :
    (∃ st h key, IoSeamReachable st ∧
      (referenceSeam.readinessRegister 0 st h key).admitted = true) ∧
    (∃ st h key, IoSeamReachable st ∧
      (referenceSeam.readinessCancel 0 st h key).admitted = true) ∧
    (∃ st tok key, IoSeamReachable st ∧
      (referenceSeam.cancel 0 st tok key).admitted = true) ∧
    (∃ st h hid, IoSeamReachable st ∧
      (referenceSeam.closeHandle 0 st h hid).admitted = true) ∧
    (∃ st dur tid tok, IoSeamReachable st ∧
      (referenceSeam.timerArm 0 st dur tid tok).admitted = true) ∧
    (∃ st key, IoSeamReachable st ∧
      (referenceSeam.timerCancel 0 st key).admitted = true) ∧
    (∃ st tok, IoSeamReachable st ∧
      (referenceSeam.wakeCrossThread 0 st tok).admitted = true) ∧
    (∃ st l hid, IoSeamReachable st ∧
      (referenceSeam.listenerBind 0 st l hid).admitted = true) ∧
    (∃ st l hid key, IoSeamReachable st ∧
      (referenceSeam.listenerAccept 0 st l hid key).admitted = true) ∧
    (∃ st str hid key, IoSeamReachable st ∧
      (referenceSeam.streamConnect 0 st str hid key).admitted = true) ∧
    (∃ st str hid bound key, IoSeamReachable st ∧
      (referenceSeam.streamRead 0 st str hid bound key).admitted = true) ∧
    (∃ st str hid bytes bound key, IoSeamReachable st ∧
      (referenceSeam.streamWrite 0 st str hid bytes bound key).admitted = true) ∧
    (∃ st str hid, IoSeamReachable st ∧
      (referenceSeam.streamClose 0 st str hid).admitted = true) := by
  refine ⟨⟨ioS1, 1, ioKey1, ioSampleReachable, by decide⟩, ?_⟩
  refine ⟨⟨ioS2, 1, ioKey1, ioS2Reachable, by decide⟩, ?_⟩
  refine ⟨⟨ioS5, 0, ioKey1, ioS5Reachable, by decide⟩, ?_⟩
  refine ⟨⟨ioS1, 1, ioSampleHandle, ioSampleReachable, by decide⟩, ?_⟩
  refine ⟨⟨ioSeamInitial, 5, TimerId.mk 0, ioSampleTok, IoSeamReachable.init, by decide⟩, ?_⟩
  refine ⟨⟨refTimerArmState ioSeamInitial 5 (TimerId.mk 0) ioSampleTok,
    { timerId := TimerId.mk 0, generation := refNextTimerGen ioSeamInitial,
      tokenId := ioSampleTok }, refTimerArmInitialReachable, by decide⟩, ?_⟩
  refine ⟨⟨ioSeamInitial, 0, IoSeamReachable.init, by decide⟩, ?_⟩
  refine ⟨⟨ioSeamInitial, 9, HandleId.mk 9, IoSeamReachable.init, by decide⟩, ?_⟩
  refine ⟨⟨ioS1, 1, ioSampleHandle, ioKey1, ioSampleReachable, by decide⟩, ?_⟩
  refine ⟨⟨ioS1, 1, ioSampleHandle, ioKey1, ioSampleReachable, by decide⟩, ?_⟩
  refine ⟨⟨ioS1, 1, ioSampleHandle, 4, ioKey1, ioSampleReachable, by decide⟩, ?_⟩
  refine ⟨⟨ioS1, 1, ioSampleHandle, 0, 4, ioKey1, ioSampleReachable, by decide⟩, ?_⟩
  exact ⟨ioS1, 1, ioSampleHandle, ioSampleReachable, by decide⟩

/-- An admitted timer arm's due time is exactly the state clock plus the requested duration. -/
theorem capability_timer_arm_due
    {Loop Handle Token Listener Stream Bytes : Type}
    {seam : CapabilitySeam Loop Handle Token Listener Stream Bytes}
    {loop : Loop} {handle : Handle} {token : Token} {listener : Listener}
    {stream : Stream} {bytes : Bytes}
    {handleOf : Handle → HandleId} {listenerOf : Listener → HandleId}
    {streamOf : Stream → HandleId} {tokenOf : Token → TokenId}
    {bytesLength : Bytes → Nat} {reachable : IoSeamState → Prop}
    (law : CapabilityLaw seam loop handle token listener stream bytes
      handleOf listenerOf streamOf tokenOf bytesLength reachable)
    (st : IoSeamState) (dur : Nat) (tid : TimerId) (tok : TokenId)
    (hadmit : (seam.timerArm loop st dur tid tok).admitted = true) :
    ∃ gen, (seam.timerArm loop st dur tid tok).event =
      .timerArmed tid gen tok (st.clock + dur) :=
  (law.timerArm_agrees st dur tid tok).admitted_event hadmit

/-- Counterexample adapter: timer arm ignores the duration and always reports due `clock + 0`. -/
def zeroDurationTimerSeam : CapabilitySeam Nat Nat Nat Nat Nat Nat :=
  { referenceSeam with
    timerArm := fun _ st _ tid tok => referenceSeam.timerArm 0 st 0 tid tok }

theorem capability_zero_duration_timer_seam_rejected :
    ¬ CapabilityLaw zeroDurationTimerSeam 0 0 0 1 1 0
      (fun n => HandleId.mk n) (fun n => HandleId.mk n)
      (fun n => HandleId.mk n) (fun n => TokenId.mk n)
      (fun n => n) IoSeamReachable := by
  intro law
  have hdue := capability_timer_arm_due law ioSeamInitial 1 (TimerId.mk 0) ioSampleTok
    (by decide)
  rcases hdue with ⟨gen, hev⟩
  have h0 : zeroDurationTimerSeam.timerArm 0 ioSeamInitial 1 (TimerId.mk 0) ioSampleTok =
      { state := refTimerArmState ioSeamInitial 0 (TimerId.mk 0) ioSampleTok,
        event := .timerArmed (TimerId.mk 0) (refNextTimerGen ioSeamInitial) ioSampleTok 0,
        admitted := true } := by
    decide
  rw [h0] at hev
  injection hev with _ _ _ hdueEq
  omega

/-- Counterexample adapter: cancel on an open target always refuses with `.closed`. -/
def alwaysClosedCancelSeam : CapabilitySeam Nat Nat Nat Nat Nat Nat :=
  { referenceSeam with
    cancel := fun _ st _ _ =>
      { state := st, event := .refused .closed, admitted := false } }

theorem capability_always_closed_cancel_seam_rejected :
    ¬ CapabilityLaw alwaysClosedCancelSeam 0 0 0 1 1 0
      (fun n => HandleId.mk n) (fun n => HandleId.mk n)
      (fun n => HandleId.mk n) (fun n => TokenId.mk n)
      (fun n => n) IoSeamReachable := by
  intro law
  have h := (law.cancel_agrees ioS1 0 ioKey1).refusal_cause_valid rfl
  rcases h with ⟨r, hev, hv⟩
  dsimp [alwaysClosedCancelSeam] at hev
  injection hev with heq
  subst heq
  have hext : (alwaysClosedCancelSeam.cancel 0 ioS1 0 ioKey1).externalFailure = false := by
    decide
  rw [hext] at hv
  have hbad : RefusalCauseValid ioS1 .cancel
      (.handleGen ioKey1.handleId ioKey1.generation)
      (decide (TokenId.mk 0 = ioKey1.tokenId)) false .closed = false := by decide
  rw [hbad] at hv
  cases hv

/-- Counterexample adapter: stream read only succeeds in a duplicate-handle-id state, which no
reachable state offers. -/
def unreachableSuccessSeam : CapabilitySeam Nat Nat Nat Nat Nat Nat :=
  { referenceSeam with
    streamRead := fun loop st str hid bound key =>
      if st.hasDuplicateHandleId then
        referenceSeam.streamRead loop st str hid bound key
      else
        { state := st, event := .refused .invalid, admitted := false } }

theorem capability_unreachable_success_seam_rejected :
    ¬ CapabilityLaw unreachableSuccessSeam 0 0 0 1 1 0
      (fun n => HandleId.mk n) (fun n => HandleId.mk n)
      (fun n => HandleId.mk n) (fun n => TokenId.mk n)
      (fun n => n) IoSeamReachable := by
  intro law
  rcases law.streamRead_accepts with ⟨st, str, hid, bound, key, hreach, hadmit⟩
  have hdup := ioSeam_no_duplicate_handle_id hreach
  have hfalse : (unreachableSuccessSeam.streamRead 0 st str hid bound key).admitted = false := by
    simp [unreachableSuccessSeam, hdup]
  rw [hfalse] at hadmit
  cases hadmit

/-- Counterexample adapter: stream read ignores its explicit handle argument and derives the
handle only from the stream projection. -/
def ignoredReadHandleSeam : CapabilitySeam Nat Nat Nat Nat Nat Nat :=
  { referenceSeam with
    streamRead := fun loop st str _hid bound key =>
      referenceSeam.streamRead loop st str (HandleId.mk str) bound key }

theorem capability_ignored_read_handle_argument_rejected :
    ¬ CapabilityLaw ignoredReadHandleSeam 0 0 0 1 1 0
      (fun n => HandleId.mk n) (fun n => HandleId.mk n)
      (fun n => HandleId.mk n) (fun n => TokenId.mk n)
      (fun n => n) IoSeamReachable := by
  intro law
  have h := law.streamRead_agrees ioS1 1 (HandleId.mk 0) 4 ioKey1
  rcases h with ⟨_, hadmit_ev, _, _⟩
  have hout : ignoredReadHandleSeam.streamRead 0 ioS1 1 (HandleId.mk 0) 4 ioKey1 =
      { state := refSubmitState ioS1 ioKey1 4 .streamRead,
        event := .submittedTyped ioKey1 .streamRead 4, admitted := true } := by
    decide
  have hadm : (ignoredReadHandleSeam.streamRead 0 ioS1 1 (HandleId.mk 0) 4 ioKey1).admitted = true := by
    rw [hout]
  rcases hadmit_ev hadm with ⟨_, hkeyHid, _⟩
  exact absurd hkeyHid (by decide)

/-- Counterexample adapter: cancel ignores its token argument and uses the key's token. -/
def ignoredCancelTokenSeam : CapabilitySeam Nat Nat Nat Nat Nat Nat :=
  { referenceSeam with
    cancel := fun loop st _tok key =>
      referenceSeam.cancel loop st (key.tokenId.val) key }

theorem capability_ignored_cancel_token_argument_rejected :
    ¬ CapabilityLaw ignoredCancelTokenSeam 0 0 0 1 1 0
      (fun n => HandleId.mk n) (fun n => HandleId.mk n)
      (fun n => HandleId.mk n) (fun n => TokenId.mk n)
      (fun n => n) IoSeamReachable := by
  intro law
  have h := law.cancel_agrees ioS6 0 ioKey2
  rcases h with ⟨_, hadmit_ev, _, _⟩
  have hout : ignoredCancelTokenSeam.cancel 0 ioS6 0 ioKey2 =
      { state := ioS6.setRequestStatus ioKey2 .cancelRequested,
        event := .cancelRequested ioKey2, admitted := true } := by
    decide
  have hadm : (ignoredCancelTokenSeam.cancel 0 ioS6 0 ioKey2).admitted = true := by
    rw [hout]
  rcases hadmit_ev hadm with ⟨_, htokEq⟩
  exact absurd htokEq (by decide)

/-- Counterexample: an adapter whose timer refusal uses `backpressure` violates the
state-dependent refusal-cause law even though the tag is a legal refusal class. -/
def wrongRefusalAdapter : CapabilitySeam Unit Unit Unit Unit Unit Unit where
  readinessRegister := fun _ st _ _ => unrelatedRefusal st
  readinessCancel := fun _ st _ _ => unrelatedRefusal st
  cancel := fun _ st _ _ => unrelatedRefusal st
  closeHandle := fun _ st _ _ => unrelatedRefusal st
  timerArm := fun _ st _ _ _ =>
    { state := st, event := .refused .backpressure, admitted := false }
  timerCancel := fun _ st _ => unrelatedRefusal st
  clockNow := fun _ st => st.clock
  wakeCrossThread := fun _ st _ => unrelatedRefusal st
  listenerBind := fun _ st _ _ => unrelatedRefusal st
  listenerAccept := fun _ st _ _ _ => unrelatedRefusal st
  streamConnect := fun _ st _ _ _ => unrelatedRefusal st
  streamRead := fun _ st _ _ _ _ => unrelatedRefusal st
  streamWrite := fun _ st _ _ _ _ _ => unrelatedRefusal st
  streamClose := fun _ st _ _ => unrelatedRefusal st

theorem capability_wrong_refusal_adapter_rejected :
    ¬ CapabilityLaw wrongRefusalAdapter () () () () () ()
      (fun _ => HandleId.mk 0) (fun _ => HandleId.mk 0)
      (fun _ => HandleId.mk 0) (fun _ => TokenId.mk 0)
      (fun _ => 0) (fun _ => True) := by
  intro law
  have h := (law.timerArm_agrees ioSeamInitial 0 (TimerId.mk 0) (TokenId.mk 0)).refusal_cause_valid
    rfl
  rcases h with ⟨r, hev, hv⟩
  dsimp [wrongRefusalAdapter] at hev
  injection hev with heq
  subst heq
  exact absurd hv (by decide)

theorem capability_wrong_event_adapter_rejected :
    ¬ CapabilityLaw unrelatedReadinessAdapter () () () () () ()
      (fun _ => HandleId.mk 0) (fun _ => HandleId.mk 0)
      (fun _ => HandleId.mk 0) (fun _ => TokenId.mk 0)
      (fun _ => 0) (fun _ => True) :=
  capability_unrelated_readiness_adapter_rejected

/-- A timer cancel for a stale generation/token (no matching armed timer remains) has no
transition. -/
theorem io_timer_stale_cancel_refused {s : IoSeamState} {tid : TimerId}
    {gen : Generation} {tok : TokenId}
    (hstale : ∀ tm ∈ s.timers, tm.id = tid → tm.generation = gen → tm.tokenId = tok →
      tm.armed = false) :
    ¬ (∃ u, IoSeamStep (.timerCancelled tid gen tok) s u) := by
  rintro ⟨u, step⟩
  cases step with
  | cancelTimer armed =>
      rcases armed with ⟨tm, hmem, hid, hgen, htok, harmed⟩
      have hfalse := hstale tm hmem hid hgen htok
      rw [harmed] at hfalse
      cases hfalse

/-- Positive timer cancel witness: an armed timer at a current generation/token is disarmed by
the matching cancel transition. -/
theorem io_timer_current_cancel_witness :
    ∃ (tid : TimerId) (gen : Generation) (tok : TokenId)
      (sArmed sCancelled : IoSeamState),
      IoSeamReachable sCancelled ∧
        IoSeamStep (.timerArmed tid gen tok 5) ioSeamInitial sArmed ∧
        IoSeamStep (.timerCancelled tid gen tok) sArmed sCancelled ∧
        (∃ tm ∈ sCancelled.timers, tm.id = tid ∧ tm.generation = gen ∧
          tm.tokenId = tok ∧ tm.armed = false ∧ tm.fired = false) := by
  let tid : TimerId := TimerId.mk 0
  let gen : Generation := refNextTimerGen ioSeamInitial
  let tok : TokenId := TokenId.mk 0
  let sArmed : IoSeamState := refTimerArmState ioSeamInitial 5 tid tok
  let sCancelled : IoSeamState := refTimerCancelState sArmed
    { timerId := tid, generation := gen, tokenId := tok }
  have hArm : IoSeamStep (.timerArmed tid gen tok 5) ioSeamInitial sArmed :=
    IoSeamStep.armTimer (s := ioSeamInitial) (tid := tid) (gen := gen)
      (tok := tok) (duration := 5) (by decide)
  have hrArmed : IoSeamReachable sArmed :=
    IoSeamReachable.step (ev := .timerArmed tid gen tok 5) IoSeamReachable.init hArm
  have hCancel : IoSeamStep (.timerCancelled tid gen tok) sArmed sCancelled :=
    IoSeamStep.cancelTimer (s := sArmed) (tid := tid) (gen := gen) (tok := tok) (by decide)
  have hrCancelled : IoSeamReachable sCancelled :=
    IoSeamReachable.step (ev := .timerCancelled tid gen tok) hrArmed hCancel
  refine ⟨tid, gen, tok, sArmed, sCancelled, hrCancelled, hArm, hCancel, ?_⟩
  refine ⟨{ id := tid, generation := gen, tokenId := tok, due := 5,
            armed := false, fired := false }, ?_, rfl, rfl, rfl, rfl, rfl⟩
  simp [sCancelled, sArmed, refTimerCancelState, refTimerArmState, refNextTimerGen,
    ioSeamInitial, tid, gen, tok, TimerId.mk, TokenId.mk]

/-- Linked path: listener bind admits a handle, listener accept produces a typed submission, a
terminal `acceptCompleted` records the child identity, and a fresh child handle registers. -/
theorem reference_listener_accept_child_path :
    ∃ (listenerHid childHid : HandleId) (key : RequestKey)
      (sBind sAccept sAccepted sChild : IoSeamState),
      IoSeamReachable sChild ∧
        sBind = (referenceSeam.listenerBind 0 ioSeamInitial 20 listenerHid).state ∧
        (referenceSeam.listenerBind 0 ioSeamInitial 20 listenerHid).admitted = true ∧
        (referenceSeam.listenerBind 0 ioSeamInitial 20 listenerHid).event =
          .handleRegistered listenerHid (Generation.mk 0) ∧
        IoSeamStep (.handleRegistered listenerHid (Generation.mk 0)) ioSeamInitial sBind ∧
        key.handleId = listenerHid ∧ key.generation = Generation.mk 0 ∧
        (referenceSeam.listenerAccept 0 sBind 20 listenerHid key).admitted = true ∧
        (referenceSeam.listenerAccept 0 sBind 20 listenerHid key).event =
          .submittedTyped key .listenerAccept 1 ∧
        sAccept = (referenceSeam.listenerAccept 0 sBind 20 listenerHid key).state ∧
        IoSeamStep (.submittedTyped key .listenerAccept 1) sBind sAccept ∧
        IoSeamStep (.terminal key (.acceptCompleted childHid)) sAccept sAccepted ∧
        sAccepted.requestStatusOf key = some (.terminal (.acceptCompleted childHid)) ∧
        sAccepted.terminalEvents = [(key, .acceptCompleted childHid)] ∧
        childHid ≠ listenerHid ∧
        (∀ h ∈ sAccepted.handles, h.id ≠ childHid) ∧
        IoSeamStep (.handleRegistered childHid (Generation.mk 0)) sAccepted sChild ∧
        HandleOpen sChild childHid (Generation.mk 0) ∧
        sChild.requestStatusOf key = some (.terminal (.acceptCompleted childHid)) := by
  let listenerHid : HandleId := HandleId.mk 20
  let childHid : HandleId := HandleId.mk 21
  let key : RequestKey :=
    { handleId := listenerHid, generation := Generation.mk 0,
      requestId := RequestId.mk 1, tokenId := TokenId.mk 0 }
  let sBind : IoSeamState :=
    (referenceSeam.listenerBind 0 ioSeamInitial 20 listenerHid).state
  let sAccept : IoSeamState :=
    (referenceSeam.listenerAccept 0 sBind 20 listenerHid key).state
  let sAccepted : IoSeamState :=
    { (sAccept.setRequestTerminal key (.acceptCompleted childHid) true) with
      reservedChildren := sAccept.reservedChildren.filter (fun c => decide (c ≠ childHid))
      terminalEvents := sAccept.terminalEvents ++ [(key, .acceptCompleted childHid)] }
  let sChild : IoSeamState :=
    { sAccepted with
      handles := sAccepted.handles ++
        [{ id := childHid, generation := Generation.mk 0, phase := .open,
           isListener := false, isStream := false, bound := false }] }
  have hBindOut : referenceSeam.listenerBind 0 ioSeamInitial 20 listenerHid =
      { state := refBindState ioSeamInitial listenerHid,
        event := .handleRegistered listenerHid (Generation.mk 0), admitted := true } := by
    decide
  have hsBind : sBind = refBindState ioSeamInitial listenerHid := by
    change (referenceSeam.listenerBind 0 ioSeamInitial 20 listenerHid).state = _
    rw [hBindOut]
  have hAcceptOut : referenceSeam.listenerAccept 0 sBind 20 listenerHid key =
      { state := refSubmitState sBind key 1 .listenerAccept,
        event := .submittedTyped key .listenerAccept 1, admitted := true } := by
    decide
  have hsAccept : sAccept = refSubmitState sBind key 1 .listenerAccept := by
    change (referenceSeam.listenerAccept 0 sBind 20 listenerHid key).state = _
    rw [hAcceptOut]
  have hBindStep : IoSeamStep (.handleRegistered listenerHid (Generation.mk 0))
      ioSeamInitial sBind :=
    IoSeamStep.registerHandle (s := ioSeamInitial) (hid := listenerHid)
      (gen := Generation.mk 0) (by decide) (by decide)
  have hBindReach : IoSeamReachable sBind :=
    IoSeamReachable.step (ev := .handleRegistered listenerHid (Generation.mk 0))
      IoSeamReachable.init hBindStep
  have hAcceptStep : IoSeamStep (.submittedTyped key .listenerAccept 1) sBind sAccept :=
    IoSeamStep.submitTyped (s := sBind) (key := key) (kind := .listenerAccept)
      (bound := 1) (by decide) (by decide) (by decide) (by decide)
  have hAcceptReach : IoSeamReachable sAccept :=
    IoSeamReachable.step (ev := .submittedTyped key .listenerAccept 1)
      hBindReach hAcceptStep
  have hComplete : IoSeamStep (.terminal key (.acceptCompleted childHid)) sAccept sAccepted :=
    IoSeamStep.complete (s := sAccept) key (.acceptCompleted childHid)
      (by decide) (by decide) (by decide) (by decide) (by
        intro c hc
        cases hc
        left
        intro h hmem hhid
        rw [hsAccept, hsBind] at hmem
        simp [refSubmitState, refBindState, ioSeamInitial] at hmem
        subst hmem
        exact absurd hhid (by decide))
  have hAcceptedReach : IoSeamReachable sAccepted :=
    IoSeamReachable.step (ev := .terminal key (.acceptCompleted childHid))
      hAcceptReach hComplete
  have hChildStep : IoSeamStep (.handleRegistered childHid (Generation.mk 0))
      sAccepted sChild :=
    IoSeamStep.registerHandle (s := sAccepted) (hid := childHid)
      (gen := Generation.mk 0) (by decide) (by decide)
  have hChildReach : IoSeamReachable sChild :=
    IoSeamReachable.step (ev := .handleRegistered childHid (Generation.mk 0))
      hAcceptedReach hChildStep
  refine ⟨listenerHid, childHid, key, sBind, sAccept, sAccepted, sChild,
    hChildReach, rfl, rfl, rfl, hBindStep, rfl, rfl, rfl, rfl, rfl, hAcceptStep,
    hComplete, ?_, ?_, by decide, by decide, hChildStep, ?_, ?_⟩
  · dsimp only [sAccepted]
    rw [hsAccept, hsBind]
    decide
  · dsimp only [sAccepted]
    rw [hsAccept, hsBind]
    decide
  · refine ⟨IoHandleEntry.mk childHid (Generation.mk 0) .open false false false,
      ?_, rfl, rfl, rfl⟩
    simp [sChild]
  · dsimp only [sChild, sAccepted]
    rw [hsAccept, hsBind]
    decide

/-- Linked path: stream connect submits a typed connect request and completes with a typed
connect terminal. -/
theorem reference_stream_connect_completed_path :
    ∃ (streamHid : HandleId) (key : RequestKey) (sH sSubmit sDone : IoSeamState),
      IoSeamReachable sDone ∧
        IoSeamStep (.handleRegistered streamHid (Generation.mk 0)) ioSeamInitial sH ∧
        key.handleId = streamHid ∧ key.generation = Generation.mk 0 ∧
        sSubmit = (referenceSeam.streamConnect 0 sH 30 streamHid key).state ∧
        (referenceSeam.streamConnect 0 sH 30 streamHid key).admitted = true ∧
        (referenceSeam.streamConnect 0 sH 30 streamHid key).event =
          .submittedTyped key .streamConnect 1 ∧
        IoSeamStep (.submittedTyped key .streamConnect 1) sH sSubmit ∧
        IoSeamStep (.terminal key .connectCompleted) sSubmit sDone ∧
        sDone.requestStatusOf key = some (.terminal .connectCompleted) := by
  let streamHid : HandleId := HandleId.mk 30
  let key : RequestKey :=
    { handleId := streamHid, generation := Generation.mk 0,
      requestId := RequestId.mk 1, tokenId := TokenId.mk 0 }
  let sH : IoSeamState := refBindState ioSeamInitial streamHid
  let sSubmit : IoSeamState := refSubmitState sH key 1 .streamConnect
  let sDone : IoSeamState :=
    { (sSubmit.setRequestTerminal key .connectCompleted true) with
      terminalEvents := sSubmit.terminalEvents ++ [(key, .connectCompleted)] }
  have hReg : IoSeamStep (.handleRegistered streamHid (Generation.mk 0))
      ioSeamInitial sH :=
    IoSeamStep.registerHandle (s := ioSeamInitial) (hid := streamHid)
      (gen := Generation.mk 0) (by decide) (by decide)
  have hrH : IoSeamReachable sH :=
    IoSeamReachable.step (ev := .handleRegistered streamHid (Generation.mk 0))
      IoSeamReachable.init hReg
  have hSub : IoSeamStep (.submittedTyped key .streamConnect 1) sH sSubmit :=
    IoSeamStep.submitTyped (s := sH) (key := key) (kind := .streamConnect)
      (bound := 1) (by decide) (by decide) (by decide) (by decide)
  have hrSub : IoSeamReachable sSubmit :=
    IoSeamReachable.step (ev := .submittedTyped key .streamConnect 1) hrH hSub
  have hDone : IoSeamStep (.terminal key .connectCompleted) sSubmit sDone :=
    IoSeamStep.complete (s := sSubmit) key .connectCompleted
      (by decide) (by decide) (by decide) (by decide) (by intro c hc; cases hc)
  have hrDone : IoSeamReachable sDone :=
    IoSeamReachable.step (ev := .terminal key .connectCompleted) hrSub hDone
  have hSubOut : referenceSeam.streamConnect 0 sH 30 streamHid key =
      { state := refSubmitState sH key 1 .streamConnect,
        event := .submittedTyped key .streamConnect 1, admitted := true } := by
    decide
  have hsSubmit : sSubmit = refSubmitState sH key 1 .streamConnect := by
    change (referenceSeam.streamConnect 0 sH 30 streamHid key).state = _
    rw [hSubOut]
  refine ⟨streamHid, key, sH, sSubmit, sDone, hrDone, hReg, rfl, rfl, rfl, rfl, rfl,
    hSub, hDone, ?_⟩
  dsimp only [sDone]
  rw [hsSubmit]
  decide

/-- Linked path: distinct read and write submissions, a 4-byte write completing 2 bytes leaves
exactly suffix 2, and a read-completion terminal on the write key has no transition. -/
theorem reference_write_suffix_path :
    ∃ (keyR keyW : RequestKey) (sRead sBoth sWriteDone : IoSeamState),
      IoSeamReachable sWriteDone ∧ keyR ≠ keyW ∧
        sRead = (referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 keyR).state ∧
        (referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 keyR).admitted = true ∧
        (referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 keyR).event =
          .submittedTyped keyR .streamRead 4 ∧
        IoSeamStep (.submittedTyped keyR .streamRead 4) ioS1 sRead ∧
        sBoth = (referenceSeam.streamWrite 0 sRead 1 ioSampleHandle 4 4 keyW).state ∧
        (referenceSeam.streamWrite 0 sRead 1 ioSampleHandle 4 4 keyW).admitted = true ∧
        (referenceSeam.streamWrite 0 sRead 1 ioSampleHandle 4 4 keyW).event =
          .submittedTyped keyW (.streamWrite 4) 4 ∧
        IoSeamStep (.submittedTyped keyW (.streamWrite 4) 4) sRead sBoth ∧
        sBoth.requestStatusOf keyR = some .pending ∧
        sBoth.requestStatusOf keyW = some .pending ∧
        IoSeamStep (.terminal keyW (.writeCompleted 2 4)) sBoth sWriteDone ∧
        sWriteDone.requestStatusOf keyW = some (.terminal (.writeCompleted 2 4)) ∧
        writeSuffix 4 2 = 2 ∧ IoRequestKind.writeSuffix (.streamWrite 4) 2 = 2 ∧
        2 + writeSuffix 4 2 = 4 ∧
        ¬ (∃ t', IoSeamStep (.terminal keyW (.readCompleted 1 false)) sWriteDone t') := by
  let keyR : RequestKey :=
    { handleId := ioSampleHandle, generation := ioSampleGen,
      requestId := RequestId.mk 10, tokenId := ioSampleTok }
  let keyW : RequestKey :=
    { handleId := ioSampleHandle, generation := ioSampleGen,
      requestId := RequestId.mk 11, tokenId := TokenId.mk 1 }
  let sRead : IoSeamState :=
    (referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 keyR).state
  let sBoth : IoSeamState :=
    (referenceSeam.streamWrite 0 sRead 1 ioSampleHandle 4 4 keyW).state
  let sWriteDone : IoSeamState :=
    { (sBoth.setRequestTerminal keyW (.writeCompleted 2 4) true) with
      terminalEvents := sBoth.terminalEvents ++ [(keyW, .writeCompleted 2 4)] }
  have hReadStep : IoSeamStep (.submittedTyped keyR .streamRead 4) ioS1 sRead :=
    IoSeamStep.submitTyped (s := ioS1) (key := keyR) (kind := .streamRead)
      (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have hrRead : IoSeamReachable sRead :=
    IoSeamReachable.step (ev := .submittedTyped keyR .streamRead 4)
      ioSampleReachable hReadStep
  have hWriteStep : IoSeamStep (.submittedTyped keyW (.streamWrite 4) 4) sRead sBoth :=
    IoSeamStep.submitTyped (s := sRead) (key := keyW) (kind := .streamWrite 4)
      (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have hrBoth : IoSeamReachable sBoth :=
    IoSeamReachable.step (ev := .submittedTyped keyW (.streamWrite 4) 4)
      hrRead hWriteStep
  have hComplete : IoSeamStep (.terminal keyW (.writeCompleted 2 4)) sBoth sWriteDone :=
    IoSeamStep.complete (s := sBoth) keyW (.writeCompleted 2 4)
      (by decide) (by decide) (by decide) (by decide) (by intro c hc; cases hc)
  have hrDone : IoSeamReachable sWriteDone :=
    IoSeamReachable.step (ev := .terminal keyW (.writeCompleted 2 4))
      hrBoth hComplete
  have hReadOut : referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 keyR =
      { state := refSubmitState ioS1 keyR 4 .streamRead,
        event := .submittedTyped keyR .streamRead 4, admitted := true } := by
    decide
  have hsRead : sRead = refSubmitState ioS1 keyR 4 .streamRead := by
    change (referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 keyR).state = _
    rw [hReadOut]
  have hWriteOut : referenceSeam.streamWrite 0 sRead 1 ioSampleHandle 4 4 keyW =
      { state := refSubmitState sRead keyW 4 (.streamWrite 4),
        event := .submittedTyped keyW (.streamWrite 4) 4, admitted := true } := by
    decide
  have hsBoth : sBoth = refSubmitState sRead keyW 4 (.streamWrite 4) := by
    change (referenceSeam.streamWrite 0 sRead 1 ioSampleHandle 4 4 keyW).state = _
    rw [hWriteOut]
  refine ⟨keyR, keyW, sRead, sBoth, sWriteDone, hrDone, by decide, rfl, rfl, rfl,
    hReadStep, rfl, rfl, rfl, hWriteStep, ?_, ?_, hComplete, ?_, by decide, rfl,
    by decide, io_duplicate_terminal_refused hComplete⟩
  · change sBoth.requestStatusOf keyR = some .pending
    rw [hsBoth, hsRead]
    decide
  · change sBoth.requestStatusOf keyW = some .pending
    rw [hsBoth, hsRead]
    decide
  · dsimp only [sWriteDone]
    rw [hsBoth, hsRead]
    decide

/-- Linked path: cancel-requested, cancellation win with physical acknowledgement still required
before release, acknowledgement/release/retirement once, and the branch where completion wins
after cancellation was requested. -/
theorem reference_cancel_lifecycle_path :
    ∃ (key : RequestKey) (sPending sCancelReq sCancelWon sAcked sReleased sRetired
        sCompleteWins : IoSeamState),
      IoSeamReachable sRetired ∧ IoSeamReachable sCompleteWins ∧
        sPending = (referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 key).state ∧
        (referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 key).admitted = true ∧
        IoSeamStep (.submittedTyped key .streamRead 4) ioS1 sPending ∧
        sCancelReq = (referenceSeam.cancel 0 sPending 0 key).state ∧
        (referenceSeam.cancel 0 sPending 0 key).admitted = true ∧
        (referenceSeam.cancel 0 sPending 0 key).event = .cancelRequested key ∧
        IoSeamStep (.cancelRequested key) sPending sCancelReq ∧
        IoSeamStep (.cancelWon key) sCancelReq sCancelWon ∧
        sCancelWon.requestStatusOf key = some (.terminal .cancelled) ∧
        ¬ (∃ t', IoSeamStep (.bufferReleased key) sCancelWon t') ∧
        IoSeamStep (.backendAcknowledged key) sCancelWon sAcked ∧
        IoSeamStep (.bufferReleased key) sAcked sReleased ∧
        IoSeamStep (.backendRetired key) sReleased sRetired ∧
        sRetired.backendRetiredOf key = true ∧
        ¬ (∃ t', IoSeamStep (.backendRetired key) sRetired t') ∧
        IoSeamStep (.terminal key (.readCompleted 1 false)) sCancelReq sCompleteWins ∧
        sCompleteWins.requestStatusOf key = some (.terminal (.readCompleted 1 false)) ∧
        ¬ (∃ t', IoSeamStep (.cancelWon key) sCompleteWins t') := by
  let key : RequestKey := ioKey1
  let sPending : IoSeamState := refSubmitState ioS1 key 4 .streamRead
  let sCancelReq : IoSeamState := sPending.setRequestStatus key .cancelRequested
  let sCancelWon : IoSeamState :=
    { (sCancelReq.setRequestTerminal key .cancelled false) with
      terminalEvents := sCancelReq.terminalEvents ++ [(key, .cancelled)] }
  let sAcked : IoSeamState := sCancelWon.setPhysicalAck key
  let sReleased : IoSeamState := sAcked.setBufferReleased key
  let sRetired : IoSeamState := sReleased.setBackendRetired key
  let sCompleteWins : IoSeamState :=
    { (sCancelReq.setRequestTerminal key (.readCompleted 1 false) true) with
      terminalEvents := sCancelReq.terminalEvents ++ [(key, .readCompleted 1 false)] }
  have hReadOut : referenceSeam.streamRead 0 ioS1 1 ioSampleHandle 4 key =
      { state := sPending, event := .submittedTyped key .streamRead 4, admitted := true } := by
    decide
  have hPendingStep : IoSeamStep (.submittedTyped key .streamRead 4) ioS1 sPending :=
    IoSeamStep.submitTyped (s := ioS1) (key := key) (kind := .streamRead)
      (bound := 4) (by decide) (by decide) (by decide) (by decide)
  have hrPending : IoSeamReachable sPending :=
    IoSeamReachable.step (ev := .submittedTyped key .streamRead 4)
      ioSampleReachable hPendingStep
  have hCancelOut : referenceSeam.cancel 0 sPending 0 key =
      { state := sCancelReq, event := .cancelRequested key, admitted := true } := by
    decide
  have hCancelStep : IoSeamStep (.cancelRequested key) sPending sCancelReq :=
    IoSeamStep.requestCancel (s := sPending) (key := key) (by decide) (by decide)
  have hrCancelReq : IoSeamReachable sCancelReq :=
    IoSeamReachable.step (ev := .cancelRequested key) hrPending hCancelStep
  have hWinCancel : IoSeamStep (.cancelWon key) sCancelReq sCancelWon :=
    IoSeamStep.winCancel (s := sCancelReq) (key := key)
      (by decide) (by decide) (by decide)
  have hrCancelWon : IoSeamReachable sCancelWon :=
    IoSeamReachable.step (ev := .cancelWon key) hrCancelReq hWinCancel
  have hNoEarlyRelease : ¬ (∃ t', IoSeamStep (.bufferReleased key) sCancelWon t') := by
    have h := io_cancel_won_requires_backend_ack (ioSeam_reachable_inv hrCancelReq) hWinCancel
    rcases h with ⟨e, he, hkey, hstat, hack, hbrel, hno⟩
    exact hno
  have hAckStep : IoSeamStep (.backendAcknowledged key) sCancelWon sAcked :=
    IoSeamStep.ackBackendCompletion (s := sCancelWon) (key := key) (by decide)
  have hrAcked : IoSeamReachable sAcked :=
    IoSeamReachable.step (ev := .backendAcknowledged key) hrCancelWon hAckStep
  have hReleaseStep : IoSeamStep (.bufferReleased key) sAcked sReleased :=
    IoSeamStep.releaseBuffer (s := sAcked) (key := key) (by decide)
  have hrReleased : IoSeamReachable sReleased :=
    IoSeamReachable.step (ev := .bufferReleased key) hrAcked hReleaseStep
  have hRetireStep : IoSeamStep (.backendRetired key) sReleased sRetired :=
    IoSeamStep.retireBackend (s := sReleased) (key := key) (by decide)
  have hrRetired : IoSeamReachable sRetired :=
    IoSeamReachable.step (ev := .backendRetired key) hrReleased hRetireStep
  have hReqRetired : sRetired.requests =
      [{ key := key, bound := 4, kind := .streamRead,
         status := .terminal .cancelled, bufferReleased := true,
         backendRetired := true, physicalAck := true }] := by
    decide
  have hReqCompleteWins : sCompleteWins.requests =
      [{ key := key, bound := 4, kind := .streamRead,
         status := .terminal (.readCompleted 1 false), bufferReleased := false,
         backendRetired := false, physicalAck := true }] := by
    decide
  have hNoSecondRetire : ¬ (∃ t', IoSeamStep (.backendRetired key) sRetired t') := by
    rintro ⟨t', step⟩
    cases step with
    | retireBackend _ released =>
        rcases released with ⟨e, he, hkey, hterm, hbrel, hret⟩
        rw [hReqRetired] at he
        simp only [List.mem_singleton] at he
        subst he
        simp at hret
  have hCompleteWin : IoSeamStep (.terminal key (.readCompleted 1 false))
      sCancelReq sCompleteWins :=
    IoSeamStep.complete (s := sCancelReq) key (.readCompleted 1 false)
      (by decide) (by decide) (by decide) (by decide) (by intro c hc; cases hc)
  have hrCompleteWin : IoSeamReachable sCompleteWins :=
    IoSeamReachable.step (ev := .terminal key (.readCompleted 1 false))
      hrCancelReq hCompleteWin
  have hNoCancelAfterComplete : ¬ (∃ t', IoSeamStep (.cancelWon key) sCompleteWins t') := by
    rintro ⟨t', step⟩
    cases step with
    | winCancel _ live _ _ =>
        rcases live with ⟨e, he, hkey, hauth⟩
        rw [hReqCompleteWins] at he
        simp only [List.mem_singleton] at he
        subst he
        rcases hauth with h | ⟨h, _⟩ <;> cases h
  refine ⟨key, sPending, sCancelReq, sCancelWon, sAcked, sReleased, sRetired,
    sCompleteWins, hrRetired, hrCompleteWin, rfl, rfl, hPendingStep, rfl, rfl, rfl,
    hCancelStep, hWinCancel, ?_, hNoEarlyRelease, hAckStep, hReleaseStep, hRetireStep,
    ?_, hNoSecondRetire, hCompleteWin, ?_, hNoCancelAfterComplete⟩
  · dsimp only [sCancelWon]
    rw [show (sCancelReq.setRequestTerminal key .cancelled false).requests =
        sCancelReq.requests.map _ from rfl]
    decide
  · decide
  · dsimp only [sCompleteWins]
    decide

/-- Linked path: readiness register/observe/withdraw before close; handle reuse invalidates stale
readiness and refuses a stale observation. -/
theorem reference_readiness_reuse_path :
    ∃ (hid : HandleId) (sReg sObs sWithdraw sClosed sReused : IoSeamState),
      IoSeamReachable sReused ∧
        sReg = (referenceSeam.readinessRegister 0 ioS1 1 ioKey1).state ∧
        (referenceSeam.readinessRegister 0 ioS1 1 ioKey1).admitted = true ∧
        (referenceSeam.readinessRegister 0 ioS1 1 ioKey1).event =
          .readinessRegistered hid ioSampleGen ioSampleTok ∧
        IoSeamStep (.readinessRegistered hid ioSampleGen ioSampleTok) ioS1 sReg ∧
        sObs = { sReg with readinessObservations := sReg.readinessObservations + 1 } ∧
        IoSeamStep (.readinessObserved hid ioSampleGen ioSampleTok) sReg sObs ∧
        sObs.readiness = sReg.readiness ∧
        ReadinessActive sObs hid ioSampleGen ioSampleTok ∧
        sWithdraw = (referenceSeam.readinessCancel 0 sObs 1 ioKey1).state ∧
        (referenceSeam.readinessCancel 0 sObs 1 ioKey1).admitted = true ∧
        (referenceSeam.readinessCancel 0 sObs 1 ioKey1).event =
          .readinessWithdrawn hid ioSampleGen ioSampleTok ∧
        IoSeamStep (.readinessWithdrawn hid ioSampleGen ioSampleTok) sObs sWithdraw ∧
        sClosed = (referenceSeam.closeHandle 0 sWithdraw 1 hid).state ∧
        (referenceSeam.closeHandle 0 sWithdraw 1 hid).admitted = true ∧
        (referenceSeam.closeHandle 0 sWithdraw 1 hid).event =
          .handleClosed hid ioSampleGen ∧
        IoSeamStep (.handleClosed hid ioSampleGen) sWithdraw sClosed ∧
        IoSeamStep (.handleReused hid (Generation.mk 1)) sClosed sReused ∧
        (∀ r ∈ sReused.readiness, r.handleId = hid → r.active = false) ∧
        ¬ ReadinessActive sReused hid ioSampleGen ioSampleTok ∧
        ¬ (∃ u, IoSeamStep (.readinessObserved hid ioSampleGen ioSampleTok) sReused u) ∧
        (referenceSeam.readinessCancel 0 sReused 1 ioKey1).admitted = false ∧
        (referenceSeam.readinessCancel 0 sReused 1 ioKey1).event = .refused .busy := by
  let hid : HandleId := ioSampleHandle
  let sOpen : IoSeamState := ioS1
  let sReg : IoSeamState := refRegState sOpen ioKey1
  let sObs : IoSeamState := { sReg with readinessObservations := sReg.readinessObservations + 1 }
  let sWithdraw : IoSeamState := refWithdrawState sObs ioKey1
  let sClosed : IoSeamState := refCloseHandleState sWithdraw hid ioSampleGen
  let sReused : IoSeamState :=
    { sClosed with
      handles := sClosed.handles.map (fun h =>
        if h.id = hid then { h with generation := Generation.mk 1, phase := .open } else h)
      readiness := (sClosed.invalidateReadinessForHandle hid).readiness }
  have hRegOut : referenceSeam.readinessRegister 0 sOpen 1 ioKey1 =
      { state := sReg,
        event := .readinessRegistered hid ioSampleGen ioSampleTok, admitted := true } := by
    decide
  have hRegStep : IoSeamStep (.readinessRegistered hid ioSampleGen ioSampleTok)
      sOpen sReg :=
    IoSeamStep.registerReadiness (s := sOpen) (key := ioKey1) (by decide) (by decide)
  have hrReg : IoSeamReachable sReg :=
    IoSeamReachable.step (ev := .readinessRegistered hid ioSampleGen ioSampleTok)
      ioSampleReachable hRegStep
  have hObsStep : IoSeamStep (.readinessObserved hid ioSampleGen ioSampleTok) sReg sObs :=
    IoSeamStep.observeReadiness (s := sReg) (hid := hid) (gen := ioSampleGen)
      (tok := ioSampleTok) (by decide) (by decide)
  have hrObs : IoSeamReachable sObs :=
    IoSeamReachable.step (ev := .readinessObserved hid ioSampleGen ioSampleTok)
      hrReg hObsStep
  have hWithdrawOut : referenceSeam.readinessCancel 0 sObs 1 ioKey1 =
      { state := sWithdraw,
        event := .readinessWithdrawn hid ioSampleGen ioSampleTok, admitted := true } := by
    decide
  have hWithdrawStep : IoSeamStep (.readinessWithdrawn hid ioSampleGen ioSampleTok)
      sObs sWithdraw :=
    IoSeamStep.cancelReadiness (s := sObs) (hid := hid) (gen := ioSampleGen)
      (tok := ioSampleTok) (by decide)
  have hrWithdraw : IoSeamReachable sWithdraw :=
    IoSeamReachable.step (ev := .readinessWithdrawn hid ioSampleGen ioSampleTok)
      hrObs hWithdrawStep
  have hCloseOut : referenceSeam.closeHandle 0 sWithdraw 1 hid =
      { state := sClosed, event := .handleClosed hid ioSampleGen, admitted := true } := by
    decide
  have hCloseStep : IoSeamStep (.handleClosed hid ioSampleGen) sWithdraw sClosed :=
    IoSeamStep.closeHandleEmpty (s := sWithdraw) (hid := hid) (gen := ioSampleGen)
      (by decide) (by decide) (by decide)
  have hrClosed : IoSeamReachable sClosed :=
    IoSeamReachable.step (ev := .handleClosed hid ioSampleGen) hrWithdraw hCloseStep
  have hReuseStep : IoSeamStep (.handleReused hid (Generation.mk 1)) sClosed sReused :=
    IoSeamStep.reuseHandle (s := sClosed) (hid := hid) (newGen := Generation.mk 1) (by decide)
  have hrReused : IoSeamReachable sReused :=
    IoSeamReachable.step (ev := .handleReused hid (Generation.mk 1)) hrClosed hReuseStep
  have hActiveObs : ReadinessActive sObs hid ioSampleGen ioSampleTok := by
    refine ⟨{ handleId := hid, generation := ioSampleGen, tokenId := ioSampleTok, active := true },
      ?_, rfl, rfl, rfl, rfl⟩
    simp [sObs, sReg, refRegState, sOpen, ioS1, hid, ioKey1, ioSampleHandle,
      ioSampleGen, ioSampleTok, HandleId.mk, Generation.mk, RequestId.mk, TokenId.mk]
  have hReuseInvalidates := io_reuse_invalidates_readiness hReuseStep
  have hNotActive : ¬ ReadinessActive sReused hid ioSampleGen ioSampleTok := by
    rintro ⟨r, hr, hhid, hgen, htok, hact⟩
    have hfalse := hReuseInvalidates r hr hhid
    rw [hfalse] at hact
    cases hact
  have hStaleObs : ¬ (∃ u, IoSeamStep (.readinessObserved hid ioSampleGen ioSampleTok)
      sReused u) :=
    io_stale_readiness_unobservable_after_reuse hReuseStep ioSampleGen ioSampleTok
  have hStaleCancelOut : referenceSeam.readinessCancel 0 sReused 1 ioKey1 =
      { state := sReused, event := .refused .busy, admitted := false } := by
    decide
  refine ⟨hid, sReg, sObs, sWithdraw, sClosed, sReused, hrReused, rfl, rfl, rfl,
    hRegStep, rfl, hObsStep, rfl, hActiveObs, rfl, rfl, rfl, hWithdrawStep, rfl, rfl,
    rfl, hCloseStep, hReuseStep, hReuseInvalidates, hNotActive, hStaleObs,
    ?_, ?_⟩
  · rw [hStaleCancelOut]
  · rw [hStaleCancelOut]

/-- Linked path: timer re-arm advances the timer generation and token, replacing the old entry so
old-generation fire and stale-token/generation cancellation are refused. -/
theorem reference_timer_rearm_path :
    ∃ (tid : TimerId) (tokOld tokNew : TokenId) (gen1 gen2 : Generation)
      (sArm0 sArm1 : IoSeamState),
      IoSeamReachable sArm1 ∧
        sArm0 = (referenceSeam.timerArm 0 ioSeamInitial 5 tid tokOld).state ∧
        (referenceSeam.timerArm 0 ioSeamInitial 5 tid tokOld).admitted = true ∧
        (referenceSeam.timerArm 0 ioSeamInitial 5 tid tokOld).event =
          .timerArmed tid gen1 tokOld 5 ∧
        gen1 = refNextTimerGen ioSeamInitial ∧
        IoSeamStep (.timerArmed tid gen1 tokOld 5) ioSeamInitial sArm0 ∧
        sArm1 = (referenceSeam.timerArm 0 sArm0 5 tid tokNew).state ∧
        (referenceSeam.timerArm 0 sArm0 5 tid tokNew).admitted = true ∧
        (referenceSeam.timerArm 0 sArm0 5 tid tokNew).event =
          .timerArmed tid gen2 tokNew 5 ∧
        gen2 = refNextTimerGen sArm0 ∧
        IoSeamStep (.timerArmed tid gen2 tokNew 5) sArm0 sArm1 ∧
        sArm1.timers = [{ id := tid, generation := gen2, tokenId := tokNew, due := 5,
                          armed := true, fired := false }] ∧
        gen2 ≠ gen1 ∧
        ¬ (∃ u, IoSeamStep (.timerFired tid gen1) sArm1 u) ∧
        (referenceSeam.timerCancel 0 sArm1
          { timerId := tid, generation := gen1, tokenId := tokOld }).admitted = false ∧
        ¬ (∃ u, IoSeamStep (.timerCancelled tid gen1 tokOld) sArm1 u) := by
  let tid : TimerId := TimerId.mk 0
  let tokOld : TokenId := TokenId.mk 0
  let tokNew : TokenId := TokenId.mk 1
  let gen1 : Generation := refNextTimerGen ioSeamInitial
  let sArm0 : IoSeamState := refTimerArmState ioSeamInitial 5 tid tokOld
  let gen2 : Generation := refNextTimerGen sArm0
  let sArm1 : IoSeamState := refTimerArmState sArm0 5 tid tokNew
  have hArm0Out : referenceSeam.timerArm 0 ioSeamInitial 5 tid tokOld =
      { state := sArm0, event := .timerArmed tid gen1 tokOld 5, admitted := true } := by
    decide
  have hArm0Step : IoSeamStep (.timerArmed tid gen1 tokOld 5) ioSeamInitial sArm0 :=
    IoSeamStep.armTimer (s := ioSeamInitial) (tid := tid) (gen := gen1)
      (tok := tokOld) (duration := 5) (by decide)
  have hrArm0 : IoSeamReachable sArm0 :=
    IoSeamReachable.step (ev := .timerArmed tid gen1 tokOld 5)
      IoSeamReachable.init hArm0Step
  have hArm1Out : referenceSeam.timerArm 0 sArm0 5 tid tokNew =
      { state := sArm1, event := .timerArmed tid gen2 tokNew 5, admitted := true } := by
    decide
  have hArm1Step : IoSeamStep (.timerArmed tid gen2 tokNew 5) sArm0 sArm1 :=
    IoSeamStep.armTimer (s := sArm0) (tid := tid) (gen := gen2)
      (tok := tokNew) (duration := 5) (by decide)
  have hrArm1 : IoSeamReachable sArm1 :=
    IoSeamReachable.step (ev := .timerArmed tid gen2 tokNew 5) hrArm0 hArm1Step
  have hTimers : sArm1.timers =
      [{ id := tid, generation := gen2, tokenId := tokNew, due := 5,
         armed := true, fired := false }] := by
    decide
  have hGenNe : gen2 ≠ gen1 := by decide
  have hOldFire : ¬ (∃ u, IoSeamStep (.timerFired tid gen1) sArm1 u) := by
    rintro ⟨u, step⟩
    cases step with
    | fireTimer armed =>
        rcases armed with ⟨tm, htm, hid, hgen, harm, hfired, hdue⟩
        rw [hTimers] at htm
        simp only [List.mem_singleton] at htm
        subst htm
        exact hGenNe hgen
  have hStaleCancelOut : referenceSeam.timerCancel 0 sArm1
      { timerId := tid, generation := gen1, tokenId := tokOld } =
      { state := sArm1, event := .refused .busy, admitted := false } := by
    decide
  have hStaleCancel : ¬ (∃ u, IoSeamStep (.timerCancelled tid gen1 tokOld) sArm1 u) := by
    rintro ⟨u, step⟩
    cases step with
    | cancelTimer armed =>
        rcases armed with ⟨tm, htm, hid, hgen, htok, harm⟩
        rw [hTimers] at htm
        simp only [List.mem_singleton] at htm
        subst htm
        exact hGenNe hgen
  refine ⟨tid, tokOld, tokNew, gen1, gen2, sArm0, sArm1, hrArm1, rfl, rfl, rfl, rfl,
    hArm0Step, rfl, rfl, rfl, rfl, hArm1Step, hTimers, hGenNe, hOldFire, ?_, hStaleCancel⟩
  rw [hStaleCancelOut]

/-- Linked path: two cross-thread wakes coalesce into one pending bit with a coalesced count, and
the explicit clock advances only by its clock event. -/
theorem reference_wake_clock_path :
    ∃ (sWake1 sWake2 sClock : IoSeamState),
      IoSeamReachable sClock ∧
        sWake1 = (referenceSeam.wakeCrossThread 0 ioSeamInitial 0).state ∧
        (referenceSeam.wakeCrossThread 0 ioSeamInitial 0).admitted = true ∧
        (referenceSeam.wakeCrossThread 0 ioSeamInitial 0).event = .loopWakeQueued ∧
        IoSeamStep .loopWakeQueued ioSeamInitial sWake1 ∧
        sWake1.loopWakePending = true ∧ sWake1.loopWakeCoalesced = 0 ∧
        sWake2 = (referenceSeam.wakeCrossThread 0 sWake1 0).state ∧
        (referenceSeam.wakeCrossThread 0 sWake1 0).admitted = true ∧
        (referenceSeam.wakeCrossThread 0 sWake1 0).event = .loopWakeQueued ∧
        IoSeamStep .loopWakeQueued sWake1 sWake2 ∧
        sWake2.loopWakePending = true ∧ sWake2.loopWakeCoalesced = 1 ∧
        IoSeamStep (.clockAdvanced 7) sWake2 sClock ∧
        sClock.clock = 7 ∧ referenceSeam.clockNow 0 sClock = 7 ∧
        sWake2.clock ≤ sClock.clock := by
  let sWake1 : IoSeamState := refWakeState ioSeamInitial
  let sWake2 : IoSeamState := refWakeState sWake1
  let sClock : IoSeamState := { sWake2 with clock := sWake2.clock + 7 }
  have hWake1Out : referenceSeam.wakeCrossThread 0 ioSeamInitial 0 =
      { state := sWake1, event := .loopWakeQueued, admitted := true } := by
    decide
  have hWake1Step : IoSeamStep .loopWakeQueued ioSeamInitial sWake1 :=
    IoSeamStep.wakeCrossThread ioSeamInitial
  have hrWake1 : IoSeamReachable sWake1 :=
    IoSeamReachable.step (ev := .loopWakeQueued) IoSeamReachable.init hWake1Step
  have hWake2Out : referenceSeam.wakeCrossThread 0 sWake1 0 =
      { state := sWake2, event := .loopWakeQueued, admitted := true } := by
    decide
  have hWake2Step : IoSeamStep .loopWakeQueued sWake1 sWake2 :=
    IoSeamStep.wakeCrossThread sWake1
  have hrWake2 : IoSeamReachable sWake2 :=
    IoSeamReachable.step (ev := .loopWakeQueued) hrWake1 hWake2Step
  have hClockStep : IoSeamStep (.clockAdvanced 7) sWake2 sClock :=
    IoSeamStep.advanceClock sWake2 7
  have hrClock : IoSeamReachable sClock :=
    IoSeamReachable.step (ev := .clockAdvanced 7) hrWake2 hClockStep
  refine ⟨sWake1, sWake2, sClock, hrClock, rfl, rfl, rfl, hWake1Step, ?_, ?_, rfl, rfl,
    rfl, hWake2Step, ?_, ?_, hClockStep, rfl, rfl, io_clock_monotone_step hClockStep⟩
  · decide
  · decide
  · decide
  · decide

/-- Linked reachable paths through the actual `referenceSeam` instance: listener accept and stream
connect terminal paths, bounded write suffix and duplicate terminal refusal, cancellation
lifecycle with completion-wins branch, readiness withdrawal and handle reuse, timer re-arm,
coalesced wake and monotone clock. -/
theorem reference_io_linked_witness :
    (∃ (s : IoSeamState) (key : RequestKey) (child : HandleId),
      IoSeamReachable s ∧
        s.requestStatusOf key = some (.terminal (.acceptCompleted child))) ∧
    (∃ (s : IoSeamState) (key : RequestKey),
      IoSeamReachable s ∧
        s.requestStatusOf key = some (.terminal .connectCompleted)) ∧
    (∃ (keyR keyW : RequestKey) (sBoth s : IoSeamState),
      keyR ≠ keyW ∧ IoSeamReachable s ∧
        sBoth.requestStatusOf keyR = some .pending ∧
        s.requestStatusOf keyW = some (.terminal (.writeCompleted 2 4)) ∧
        writeSuffix 4 2 = 2 ∧
        ¬ (∃ t', IoSeamStep (.terminal keyW (.readCompleted 1 false)) s t')) ∧
    (∃ (key : RequestKey) (sWon sRet sComplete : IoSeamState),
      IoSeamReachable sRet ∧ IoSeamReachable sComplete ∧
        sWon.requestStatusOf key = some (.terminal .cancelled) ∧
        ¬ (∃ t', IoSeamStep (.bufferReleased key) sWon t') ∧
        sRet.backendRetiredOf key = true ∧
        ¬ (∃ t', IoSeamStep (.backendRetired key) sRet t') ∧
        sComplete.requestStatusOf key = some (.terminal (.readCompleted 1 false)) ∧
        ¬ (∃ t', IoSeamStep (.cancelWon key) sComplete t')) ∧
    (∃ (hid : HandleId) (s : IoSeamState),
      IoSeamReachable s ∧
        ¬ ReadinessActive s hid ioSampleGen ioSampleTok ∧
        ¬ (∃ u, IoSeamStep (.readinessObserved hid ioSampleGen ioSampleTok) s u)) ∧
    (∃ (tid : TimerId) (tokOld : TokenId) (gen1 gen2 : Generation)
        (s : IoSeamState),
      IoSeamReachable s ∧ gen1 ≠ gen2 ∧
        ¬ (∃ u, IoSeamStep (.timerFired tid gen1) s u) ∧
        ¬ (∃ u, IoSeamStep (.timerCancelled tid gen1 tokOld) s u)) ∧
    (∃ (sWake2 sClock : IoSeamState),
      IoSeamReachable sClock ∧ sWake2.loopWakeCoalesced = 1 ∧
        sClock.clock = 7 ∧ referenceSeam.clockNow 0 sClock = 7) := by
  have h1 : ∃ (s : IoSeamState) (key : RequestKey) (child : HandleId),
      IoSeamReachable s ∧
        s.requestStatusOf key = some (.terminal (.acceptCompleted child)) := by
    rcases reference_listener_accept_child_path with
      ⟨_, child, key, _, _, _, s, hr, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _,
        _, hstat⟩
    exact ⟨s, key, child, hr, hstat⟩
  have h2 : ∃ (s : IoSeamState) (key : RequestKey),
      IoSeamReachable s ∧
        s.requestStatusOf key = some (.terminal .connectCompleted) := by
    rcases reference_stream_connect_completed_path with
      ⟨_, key, _, _, s, hr, _, _, _, _, _, _, _, _, hstat⟩
    exact ⟨s, key, hr, hstat⟩
  have h3 : ∃ (keyR keyW : RequestKey) (sBoth s : IoSeamState),
      keyR ≠ keyW ∧ IoSeamReachable s ∧
        sBoth.requestStatusOf keyR = some .pending ∧
        s.requestStatusOf keyW = some (.terminal (.writeCompleted 2 4)) ∧
        writeSuffix 4 2 = 2 ∧
        ¬ (∃ t', IoSeamStep (.terminal keyW (.readCompleted 1 false)) s t') := by
    rcases reference_write_suffix_path with
      ⟨keyR, keyW, _, sBoth, s, hr, hne, _, _, _, _, _, _, _, _, h11, _, _, h14, h15,
        _, _, hno⟩
    exact ⟨keyR, keyW, sBoth, s, hne, hr, h11, h14, h15, hno⟩
  have h4 : ∃ (key : RequestKey) (sWon sRet sComplete : IoSeamState),
      IoSeamReachable sRet ∧ IoSeamReachable sComplete ∧
        sWon.requestStatusOf key = some (.terminal .cancelled) ∧
        ¬ (∃ t', IoSeamStep (.bufferReleased key) sWon t') ∧
        sRet.backendRetiredOf key = true ∧
        ¬ (∃ t', IoSeamStep (.backendRetired key) sRet t') ∧
        sComplete.requestStatusOf key = some (.terminal (.readCompleted 1 false)) ∧
        ¬ (∃ t', IoSeamStep (.cancelWon key) sComplete t') := by
    rcases reference_cancel_lifecycle_path with
      ⟨key, _, _, sWon, _, _, sRet, sComplete, hrRet, hrComplete, _, _, _, _, _, _, _,
        _, hWonStat, hNoRel, _, _, _, hRetTrue, hNoRet, _, hCompStat, hNoCancel⟩
    exact ⟨key, sWon, sRet, sComplete, hrRet, hrComplete, hWonStat, hNoRel, hRetTrue,
      hNoRet, hCompStat, hNoCancel⟩
  have h5 : ∃ (hid : HandleId) (s : IoSeamState),
      IoSeamReachable s ∧
        ¬ ReadinessActive s hid ioSampleGen ioSampleTok ∧
        ¬ (∃ u, IoSeamStep (.readinessObserved hid ioSampleGen ioSampleTok) s u) := by
    rcases reference_readiness_reuse_path with
      ⟨hid, _, _, _, _, s, hr, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _,
        hNot, hStale, _, _⟩
    exact ⟨hid, s, hr, hNot, hStale⟩
  have h6 : ∃ (tid : TimerId) (tokOld : TokenId) (gen1 gen2 : Generation)
      (s : IoSeamState),
      IoSeamReachable s ∧ gen1 ≠ gen2 ∧
        ¬ (∃ u, IoSeamStep (.timerFired tid gen1) s u) ∧
        ¬ (∃ u, IoSeamStep (.timerCancelled tid gen1 tokOld) s u) := by
    rcases reference_timer_rearm_path with
      ⟨tid, tokOld, _, gen1, gen2, _, s, hr, _, _, _, _, _, _, _, _, _, _, _, hne,
        hFire, _, hCancel⟩
    exact ⟨tid, tokOld, gen1, gen2, s, hr, hne.symm, hFire, hCancel⟩
  have h7 : ∃ (sWake2 sClock : IoSeamState),
      IoSeamReachable sClock ∧ sWake2.loopWakeCoalesced = 1 ∧
        sClock.clock = 7 ∧ referenceSeam.clockNow 0 sClock = 7 := by
    rcases reference_wake_clock_path with
      ⟨_, sWake2, sClock, hr, _, _, _, _, _, _, _, _, _, _, _, hCoalesced, _, hClock,
        hNow, _⟩
    exact ⟨sWake2, sClock, hr, hCoalesced, hClock, hNow⟩
  exact ⟨h1, h2, h3, h4, h5, h6, h7⟩

theorem referenceSeam_wake_and_clock_witness :
    (referenceSeam.clockNow 0 ioSeamInitial = 0) ∧
      (referenceSeam.wakeCrossThread 0 ioSeamInitial 0).admitted = true ∧
      IoSeamStep .loopWakeQueued ioSeamInitial
        (referenceSeam.wakeCrossThread 0 ioSeamInitial 0).state := by
  refine ⟨rfl, rfl, ?_⟩
  exact IoSeamStep.wakeCrossThread ioSeamInitial

theorem wake_proto_register_after_close_refused {s t : WakeProtoState} {wid : WaiterId}
    {owner : Option OwnerId} {policy : RoutePolicy}
    (h : WakeProtoStep (.register wid owner policy) s t) : s.closePhase = .open := by
  cases h with
  | register openPhase _ _ => exact openPhase

theorem wake_proto_park_after_close_refused {s t : WakeProtoState} {wid : WaiterId}
    (h : WakeProtoStep (.park wid) s t) : s.closePhase = .open := by
  cases h with
  | park openPhase _ _ => exact openPhase

theorem wake_proto_repark_after_close_refused {s t : WakeProtoState} {wid : WaiterId}
    (h : WakeProtoStep (.repark wid) s t) : s.closePhase = .open := by
  cases h with
  | repark openPhase _ _ => exact openPhase

theorem wake_proto_ready_blocks_close_settlement {s t : WakeProtoState}
    (h : WakeProtoStep .settleClose s t) : s.ready = false := by
  cases h with
  | settleClose _ notReady _ => exact notReady


theorem wake_proto_close_with_ready_stays_closing :
    ∃ s : WakeProtoState, WakeProtoReachable s ∧ s.closePhase = .closing ∧
      s.ready = true ∧ ¬ (∃ v, WakeProtoStep .settleClose s v) := by
  let s0 := wakeProtoInitial
  let s1 : WakeProtoState :=
    { s0 with committed := true, ready := true, committedPayload := some (PayloadId.mk 1), closePhase := .closing }
  let s1c : WakeProtoState :=
    { s0 with committed := true, ready := true, committedPayload := some (PayloadId.mk 1) }
  have hc : WakeProtoStep (.commit (PayloadId.mk 1)) s0 s1c :=
    WakeProtoStep.commitNoParked (by decide) (by decide) (by decide)
  have hcl : WakeProtoStep .close s1c s1 :=
    WakeProtoStep.closeNoParked (by decide) (by decide)
  have hr : WakeProtoReachable s1 :=
    WakeProtoReachable.step
      (WakeProtoReachable.step WakeProtoReachable.init hc) hcl
  refine ⟨s1, hr, rfl, rfl, ?_⟩
  intro hx
  rcases hx with ⟨v, step⟩
  cases step with
  | settleClose _ notReady _ =>
      simp [s1, wakeProtoInitial] at notReady

theorem wake_proto_resolve_entry_requires_unresolved {s t : WakeProtoState}
    {nid : NoticeId} {wid : WaiterId} {gen : Generation}
    {outcome : ResolutionOutcome} {cleanup : Option OwnerId}
    (h : WakeProtoStep (.resolveEntry nid wid gen outcome cleanup) s t) :
    ∃ n ∈ s.notices, ∃ dw ∈ n.waiters, n.noticeId = nid ∧
      dw.waiterId = wid ∧ dw.generation = gen ∧ dw.resolution.isNone ∧
      dw.retired = false := by
  cases h with
  | resolveEntry found _ _ => exact found

theorem wake_proto_retire_requires_cause {dws : List DetachedWaiter} {cause : RetireCause} :
    ∀ dw ∈ retireDetachedEntries dws cause, dw.resolution.isSome = true ∨
      (dw.retired = true ∧ dw.retireCause = some cause) := by
  intro dw hdw
  unfold retireDetachedEntries at hdw
  simp only [List.mem_map] at hdw
  rcases hdw with ⟨dw0, hdw0, rfl⟩
  cases hres : dw0.resolution with
  | none => simp [hres]
  | some x => simp [hres]

theorem wake_proto_resolve_requires_allowed {s t : WakeProtoState}
    {nid : NoticeId} {outcome : ResolutionOutcome}
    (h : WakeProtoStep (.resolve nid outcome) s t) :
    ∃ n ∈ s.notices, n.noticeId = nid ∧ s.noticeAllows n outcome := by
  cases h with
  | resolve _ allowed => exact allowed

theorem ring_wake_batch_failure_requires_debt {s t : RingState} {notify : NotifyOutcome}
    {obs : RingObservation} (h : RingStep (.wakeBatch notify) s t obs)
    (fail : notify.isFailure = true) :
    ∃ pid, s.kickDebt = some pid ∧ pid ∈ s.retained ∧
      t.kickDebt = none ∧ t.retained = s.retained ∧ t.phase = .closing ∧
      ¬ (∃ t' obs', RingStep (.wakeBatch notify) t t' obs') := by
  cases h with
  | wakeBatchOk debt kickOk =>
      rw [fail] at kickOk; cases kickOk
  | wakeBatchFailed debt kickFail =>
      rcases debt with ⟨pid, hdebt, hmem⟩
      refine ⟨pid, hdebt, hmem, rfl, rfl, rfl, ?_⟩
      intro hx
      rcases hx with ⟨t', obs', step'⟩
      cases step' with
      | wakeBatchOk debt' _ =>
          rcases debt' with ⟨p', hp', _⟩
          simp at hp'
      | wakeBatchFailed debt' _ =>
          rcases debt' with ⟨p', hp', _⟩
          simp at hp'

theorem ring_close_notify_failure_requires_arm {s t : RingState} {notify : NotifyOutcome}
    {obs : RingObservation} (h : RingStep (.close notify) s t obs)
    (fail : notify.isFailure = true) : s.armed = true := by
  cases h with
  | closeClean _ _ kickOk => rw [fail] at kickOk; cases kickOk
  | closeNotifyFailed _ _ armed _ => exact armed
  | closeRepeat notOpen noFail =>
      rw [fail] at noFail
      cases noFail

theorem ring_wrong_owner_precedes_fault {s : RingState} {pid : PayloadId}
    {owner expected : OwnerId} {notify : NotifyOutcome}
    (rec : s.owner = some expected) (mismatch : some owner ≠ some expected) :
    ∃ t' obs', RingStep (.offer pid (some owner) notify) s t' obs' ∧
      obs'.commit = some (.refusedBeforeCommit .wrongOwner) ∧
      t' = { s with refusedPayloads := s.refusedPayloads ++ [pid] } := by
  refine ⟨{ s with refusedPayloads := s.refusedPayloads ++ [pid] },
    RingState.observe { s with refusedPayloads := s.refusedPayloads ++ [pid] }
      (some (.refusedBeforeCommit .wrongOwner)) none, ?_, rfl, rfl⟩
  exact RingStep.offerWrongOwner (expected := expected) rec mismatch

theorem ring_owner_set_reachable :
    ∃ s : RingState, RingReachable s ∧ s.owner = some (OwnerId.mk 7) ∧
      s.retained = [] ∧ ∃ t obs,
        RingStep (.offer (PayloadId.mk 1) (some (OwnerId.mk 9)) .delivered)
          s t obs ∧ obs.commit = some (.refusedBeforeCommit .wrongOwner) := by
  let s0 := ringInitial
  let s1 : RingState := { s0 with owner := some (OwnerId.mk 7) }
  have hset : RingStep (.setOwner (OwnerId.mk 7)) s0 s1
      (RingState.observe s1 none none) :=
    RingStep.setOwner (by decide) (by decide) (by decide) (by decide)
  have hr : RingReachable s1 := RingReachable.step RingReachable.init hset
  let s2 : RingState := { s1 with refusedPayloads := s1.refusedPayloads ++ [PayloadId.mk 1] }
  let obs : RingObservation :=
    RingState.observe s2 (some (.refusedBeforeCommit .wrongOwner)) none
  have hoff : RingStep (.offer (PayloadId.mk 1) (some (OwnerId.mk 9)) .delivered) s1 s2 obs :=
    RingStep.offerWrongOwner (s := s1) (pid := PayloadId.mk 1)
      (owner := some (OwnerId.mk 9)) (notify := .delivered)
      (expected := OwnerId.mk 7) (by decide) (by decide)
  exact ⟨s1, hr, rfl, rfl, s2, obs, hoff, rfl⟩

def ringABStart : RingState := { ringInitial with armed := true }

def ringABEnd : RingState :=
  { ringInitial with
      armed := false
      phase := .closing
      faulted := true
      kickDebt := some (PayloadId.mk 1)
      faultedPayload := some (PayloadId.mk 1)
      faultedCommits := [PayloadId.mk 1]
      notificationFailures := [(PayloadId.mk 1, .kickFailed)]
      retained := [PayloadId.mk 1]
      drainable := [PayloadId.mk 1]
      accepted := [PayloadId.mk 1]
      refusedPayloads := [PayloadId.mk 2] }

/-! ## Falsifiable implementation/history relation -/
/-- Identity of one concrete or abstract call in the common history relation. -/
structure CallId where
  val : Nat
deriving DecidableEq, Repr

/-- Observable effects attached to one call occurrence. The ownership/waiter effects
(`retained`, `delivered`, `notified`) are joined by effect evidence for lock-scope ownership,
allocation, callback invocation and policy decision, each carrying the owner/actor identity it is
attributed to. -/
inductive HistoryEffect where
  | retained (p : PayloadId)
  | delivered (p : PayloadId)
  | notified (o : OwnerId)
  /-- Ownership of one short native lock scope by `owner`. -/
  | lockScope (owner : OwnerId)
  /-- An allocation attributed to `actor`. -/
  | allocated (actor : OwnerId)
  /-- A callback invocation attributed to `actor`. -/
  | callbackInvoked (actor : OwnerId)
  /-- A policy decision attributed to `actor`. -/
  | policyDecided (actor : OwnerId)
  | none
deriving DecidableEq, Repr

inductive ObligationOp where
  | submit (key : RequestId)
  | complete (key : RequestId)
  | send (payload : PayloadId) (credit : CreditId) (receiver : OwnerId)
  | take (payload : PayloadId) (credit : CreditId) (receiver : OwnerId)
  | wake (owner : OwnerId) (payload : PayloadId)
  | close
  /-- An accepted call whose evidence is one call effect `e` with no state change. -/
  | effect (e : HistoryEffect)
deriving DecidableEq, Repr

inductive CallResult where
  | accepted
  | refused (r : RefusalClass)
  | submitted (key : RequestId)
  | completed (key : RequestId)
  | cancelled
deriving DecidableEq, Repr

inductive IdentityTransfer where
  | creditCreated (c : CreditId) (owner : OwnerId)
  | creditConsumed (c : CreditId)
  | payloadCommitted (p : PayloadId) (owner : OwnerId)
  | payloadTaken (p : PayloadId) (owner : OwnerId)
deriving DecidableEq, Repr

structure CallSignature where
  id : CallId
  op : ObligationOp
  actor : OwnerId
  recipient : OwnerId
  args : List Nat
  result : CallResult
  effects : List HistoryEffect
  transfers : List IdentityTransfer
deriving DecidableEq, Repr

structure CompletionSignature where
  callId : CallId
  key : RequestId
  completedAt : Nat
  result : CallResult
  transfers : List IdentityTransfer
deriving DecidableEq, Repr

structure ConcreteCall where
  id : CallId
  op : ObligationOp
  actor : OwnerId
  recipient : OwnerId
  args : List Nat := []
  invokedAt : Nat := 0
  returnedAt : Nat := 0
  result : CallResult := .accepted
  effects : List HistoryEffect := []
  transfers : List IdentityTransfer := []
  /-- Optional earlier commit point: effects/transfers become visible before the call returns. -/
  committedAt : Option Nat := none
  committedEffects : List HistoryEffect := []
  committedTransfers : List IdentityTransfer := []
  /-- Whether the invocation has returned; a pending invocation has committed effects first. -/
  returned : Bool := true
deriving DecidableEq, Repr

def ConcreteCall.signature (c : ConcreteCall) : CallSignature :=
  { id := c.id, op := c.op, actor := c.actor, recipient := c.recipient, args := c.args,
    result := c.result, effects := c.effects, transfers := c.transfers }

structure ConcreteCompletion where
  callId : CallId
  key : RequestId
  completedAt : Nat
  result : CallResult
  transfers : List IdentityTransfer := []
deriving DecidableEq, Repr

def ConcreteCompletion.signature (c : ConcreteCompletion) : CompletionSignature :=
  { callId := c.callId, key := c.key, completedAt := c.completedAt, result := c.result, transfers := c.transfers }

structure ConcreteHistory where
  calls : List ConcreteCall := []
  completions : List ConcreteCompletion := []
deriving DecidableEq, Repr

structure AbstractCall where
  id : CallId
  op : ObligationOp
  actor : OwnerId
  recipient : OwnerId
  args : List Nat := []
  result : CallResult := .accepted
  effects : List HistoryEffect := []
  transfers : List IdentityTransfer := []
  linAt : Nat := 0
deriving DecidableEq, Repr

def AbstractCall.signature (a : AbstractCall) : CallSignature :=
  { id := a.id, op := a.op, actor := a.actor, recipient := a.recipient, args := a.args,
    result := a.result, effects := a.effects, transfers := a.transfers }

structure AbstractCompletion where
  callId : CallId
  key : RequestId
  completedAt : Nat
  result : CallResult
  transfers : List IdentityTransfer := []
deriving DecidableEq, Repr

def AbstractCompletion.signature (c : AbstractCompletion) : CompletionSignature :=
  { callId := c.callId, key := c.key, completedAt := c.completedAt, result := c.result, transfers := c.transfers }

structure AbstractExecution where
  calls : List AbstractCall := []
  completions : List AbstractCompletion := []
deriving DecidableEq, Repr

/-- Abstract per-domain state tracked by the common history machine: committed payloads and
their current owners, pending/consumed credits, submitted/completed request identities and
close admission. -/
structure HistoryState where
  committed : List PayloadId := []
  owners : List (PayloadId × OwnerId) := []
  pendingCredits : List CreditId := []
  consumedCredits : List CreditId := []
  submittedKeys : List RequestId := []
  completedKeys : List RequestId := []
  closed : Bool := false
deriving DecidableEq, Repr

def historyInitial : HistoryState := {}

/-- Abstract seam semantics for one call: send commits a payload and creates a credit; take
requires the committed payload, its owner receiver and a pending credit; wake requires the owner;
accepted submission requires open admission and a fresh key; completion keeps the pending/settled
distinction. -/
inductive HistoryStep (a : AbstractCall) : HistoryState -> HistoryState -> Prop where
  | send (p : PayloadId) (c : CreditId)
      (hop : a.op = .send p c a.recipient) (hres : a.result = .accepted)
      (openAdmit : s.closed = false) (freshP : p ∉ s.committed)
      (freshC : c ∉ s.pendingCredits ∧ c ∉ s.consumedCredits)
      (heff : a.effects = [.retained p])
      (htr : a.transfers = [.creditCreated c a.recipient, .payloadCommitted p a.recipient]) :
      HistoryStep a s
        { s with committed := s.committed ++ [p],
                 owners := s.owners ++ [(p, a.recipient)],
                 pendingCredits := s.pendingCredits ++ [c] }
  | take (p : PayloadId) (c : CreditId)
      (hop : a.op = .take p c a.recipient) (hres : a.result = .accepted)
      (committed : p ∈ s.committed) (owner : (p, a.recipient) ∈ s.owners)
      (credit : c ∈ s.pendingCredits)
      (heff : a.effects = [.delivered p])
      (htr : a.transfers = [.creditConsumed c, .payloadTaken p a.recipient]) :
      HistoryStep a s
        { s with committed := s.committed.filter (fun x => decide (x ≠ p)),
                 owners := s.owners.filter (fun x => decide (x.1 ≠ p)),
                 pendingCredits := s.pendingCredits.filter (fun x => decide (x ≠ c)),
                 consumedCredits := s.consumedCredits ++ [c] }
  | wake (p : PayloadId)
      (hop : a.op = .wake a.recipient p) (hres : a.result = .accepted)
      (owner : (p, a.recipient) ∈ s.owners)
      (heff : a.effects = [.notified a.recipient]) :
      HistoryStep a s s
  | submit (key : RequestId)
      (hop : a.op = .submit key) (hres : a.result = .submitted key)
      (openAdmit : s.closed = false)
      (fresh : key ∉ s.submittedKeys ∧ key ∉ s.completedKeys) :
      HistoryStep a s { s with submittedKeys := s.submittedKeys ++ [key] }
  | complete (key : RequestId)
      (hop : a.op = .complete key) (hres : a.result = .completed key)
      (submitted : key ∈ s.submittedKeys) (notCompleted : key ∉ s.completedKeys) :
      HistoryStep a s { s with completedKeys := s.completedKeys ++ [key] }
  | close (hop : a.op = .close) (openAdmit : s.closed = false) :
      HistoryStep a s { s with closed := true }
  /-- An accepted effect-bearing call carries exactly its call effect, no transfers and leaves
  the history state unchanged. -/
  | effect (e : HistoryEffect)
      (hop : a.op = .effect e) (hres : a.result = .accepted)
      (heff : a.effects = [e])
      (htr : a.transfers = []) :
      HistoryStep a s s
  | refuse (r : RefusalClass)
      (hres : a.result = .refused r)
      (heff : a.effects = [])
      (htr : a.transfers = []) :
      HistoryStep a s s

/-- An accepted abstract submit step requires open admission: `HistoryStep.submit` carries
`s.closed = false`, so no accepted submit transition exists from a closed state. A refused submit
is the `refuse` transition with result `.refused r` rather than `.submitted key`. -/
theorem history_submit_requires_open {a : AbstractCall} {s t : HistoryState} {key : RequestId}
    (h : HistoryStep a s t) (hop : a.op = .submit key) (hres : a.result = .submitted key) :
    s.closed = false := by
  cases h with
  | send _ _ hsend _ _ _ _ _ =>
      rw [hop] at hsend
      cases hsend
  | take _ _ htake _ _ _ _ _ =>
      rw [hop] at htake
      cases htake
  | wake _ hwake _ _ =>
      rw [hop] at hwake
      cases hwake
  | submit _ _ _ openAdmit _ =>
      exact openAdmit
  | complete _ hcomplete _ _ =>
      rw [hop] at hcomplete
      cases hcomplete
  | close hclose _ =>
      rw [hop] at hclose
      cases hclose
  | effect _ heffect _ _ _ =>
      rw [hop] at heffect
      cases heffect
  | refuse r href _ _ =>
      rw [hres] at href
      cases href

inductive AbstractTrace : HistoryState -> List AbstractCall -> HistoryState -> Prop where
  | nil (s : HistoryState) : AbstractTrace s [] s
  | cons {s t u : HistoryState} {a : AbstractCall} {rest : List AbstractCall} :
      HistoryStep a s t -> AbstractTrace t rest u -> AbstractTrace s (a :: rest) u

def TransferCreditsPending (ts : List IdentityTransfer) : List CreditId :=
  ts.foldl (fun acc tr =>
    match tr with
    | .creditCreated c _ => acc ++ [c]
    | .creditConsumed c => acc.filter (fun x => decide (x ≠ c))
    | _ => acc) []

def TransferCommitted (ts : List IdentityTransfer) : List PayloadId :=
  ts.foldl (fun acc tr =>
    match tr with
    | .payloadCommitted p _ => acc ++ [p]
    | .payloadTaken p _ => acc.filter (fun x => decide (x ≠ p))
    | _ => acc) []

def ConcreteCall.effectTime (c : ConcreteCall) : Nat :=
  match c.committedAt with
  | some t => if c.returned then c.returnedAt else t
  | none => c.returnedAt

def ConcreteHistory.transfersAt (h : ConcreteHistory) (t : Nat) : List IdentityTransfer :=
  (h.calls.filter (fun c => decide (c.effectTime ≤ t))).flatMap (fun c =>
    if c.returned then c.transfers else c.committedTransfers)

def AbstractExecution.transfersAt (abs : AbstractExecution) (t : Nat) : List IdentityTransfer :=
  (abs.calls.filter (fun a => decide (a.linAt ≤ t))).flatMap (fun a => a.transfers)

def historyBoundaries (h : ConcreteHistory) (abs : AbstractExecution) : List Nat :=
  h.calls.map (fun c => c.returnedAt) ++ h.calls.map (fun c => c.invokedAt) ++
    h.calls.filterMap (fun c => c.committedAt) ++ abs.calls.map (fun a => a.linAt)

def prefixPreservedB (h : ConcreteHistory) (abs : AbstractExecution) : Bool :=
  (historyBoundaries h abs).all (fun t =>
    decide (TransferCreditsPending (h.transfersAt t) =
              TransferCreditsPending (abs.transfersAt t) ∧
            TransferCommitted (h.transfersAt t) =
              TransferCommitted (abs.transfersAt t)))

structure HistoryMatches (h : ConcreteHistory) (abs : AbstractExecution) : Prop where
  calls_perm : (h.calls.map ConcreteCall.signature).Perm
    (abs.calls.map AbstractCall.signature)
  concreteMatch : ∀ c ∈ h.calls, ∃ a ∈ abs.calls, a.signature = c.signature ∧
    ∀ a' ∈ abs.calls, a'.signature = c.signature → a' = a
  abstractMatch : ∀ a ∈ abs.calls, ∃ c ∈ h.calls, a.signature = c.signature ∧
    ∀ c' ∈ h.calls, c'.signature = a.signature → c' = c
  completions_perm : (h.completions.map ConcreteCompletion.signature).Perm
    (abs.completions.map AbstractCompletion.signature)
  linWithin : ∀ a ∈ abs.calls, ∃ c ∈ h.calls,
    a.signature = c.signature ∧ c.invokedAt ≤ a.linAt ∧ a.linAt ≤ c.returnedAt
  nonoverlap : ∀ c1 ∈ h.calls, ∀ c2 ∈ h.calls, c1.returnedAt < c2.invokedAt →
    ∀ a1 ∈ abs.calls, ∀ a2 ∈ abs.calls,
      a1.signature = c1.signature → a2.signature = c2.signature → a1.linAt < a2.linAt
  prefixPreserved : prefixPreservedB h abs = true
  submitCompletion : ∀ comp ∈ abs.completions, ∃ a ∈ abs.calls,
    a.id = comp.callId ∧ a.result = .submitted comp.key ∧ a.linAt ≤ comp.completedAt

structure AbstractLegal (abs : AbstractExecution) : Prop where
  trace : ∃ s, AbstractTrace historyInitial abs.calls s
  ids_nodup : (abs.calls.map AbstractCall.id).Nodup
  lin_order : abs.calls.Pairwise (fun a b => a.linAt ≤ b.linAt)
  completions_legal : ∀ comp ∈ abs.completions,
    ∃ a ∈ abs.calls, a.id = comp.callId ∧ a.result = .submitted comp.key ∧ a.linAt ≤ comp.completedAt
  completions_nodup : (abs.completions.map fun c => c.key).Nodup
  completion_results_valid : ∀ comp ∈ abs.completions, comp.result = .completed comp.key
  completion_transfers_backed : ∀ comp ∈ abs.completions, ∀ tr ∈ comp.transfers,
    ∃ a ∈ abs.calls, tr ∈ a.transfers

/-- A send occurrence visible to the concrete relationship checks. -/
structure ConcreteSend where
  payload : PayloadId
  credit : CreditId
  receiver : OwnerId
  time : Nat
deriving DecidableEq, Repr

/-- A take occurrence visible to the concrete relationship checks. -/
structure ConcreteTake where
  payload : PayloadId
  credit : CreditId
  receiver : OwnerId
  time : Nat
deriving DecidableEq, Repr

def concreteSends (calls : List ConcreteCall) : List ConcreteSend :=
  calls.filterMap fun c =>
    match c.op with
    | .send p cr r => some { payload := p, credit := cr, receiver := r, time := c.invokedAt }
    | _ => none

def concreteTakes (calls : List ConcreteCall) : List ConcreteTake :=
  calls.filterMap fun c =>
    match c.op with
    | .take p cr r => some { payload := p, credit := cr, receiver := r, time := c.invokedAt }
    | _ => none

def concreteTakesBacked (calls : List ConcreteCall) : Bool :=
  (concreteTakes calls).all fun t =>
    (concreteSends calls).any fun s =>
      s.payload = t.payload ∧ s.credit = t.credit ∧ s.receiver = t.receiver

def concreteFifoOK (calls : List ConcreteCall) : Bool :=
  (concreteSends calls).all fun s1 =>
    (concreteSends calls).all fun s2 =>
      if s1.receiver = s2.receiver ∧ s1.payload ≠ s2.payload ∧ s1.time < s2.time then
        match (concreteTakes calls).find? (fun t => decide (t.payload = s1.payload)),
              (concreteTakes calls).find? (fun t => decide (t.payload = s2.payload)) with
        | some t1, some t2 => decide (t1.time ≤ t2.time)
        | _, _ => true
      else true

def concreteCloseOK (calls : List ConcreteCall) : Bool :=
  calls.all fun c =>
    match c.op with
    | .close => decide (c.effects = [] ∧ c.transfers = [] ∧ c.committedEffects = [])
    | _ => true

def concreteSubmitAfterCloseOK (calls : List ConcreteCall) : Bool :=
  calls.all fun close =>
    match close.op with
    | .close =>
        calls.all fun c =>
          match c.op with
          | .submit _ => decide (c.invokedAt ≤ close.returnedAt)
          | _ => true
    | _ => true

def concreteRefusalEffectFree (calls : List ConcreteCall) : Bool :=
  calls.all fun c =>
    match c.result with
    | .refused _ =>
        decide (c.effects = [] ∧ c.transfers = [] ∧ c.committedEffects = [])
    | _ => true

def concreteCompletionChecks (calls : List ConcreteCall)
    (comps : List ConcreteCompletion) : Bool :=
  decide ((comps.map fun c => c.key).Nodup) &&
  comps.all fun comp =>
    decide (comp.result = .completed comp.key) &&
    comp.transfers.all fun tr =>
      (calls.flatMap (fun call => call.transfers)).contains tr

def concreteHistoryOK (h : ConcreteHistory) : Bool :=
  concreteCompletionChecks h.calls h.completions &&
  concreteTakesBacked h.calls && concreteFifoOK h.calls &&
  concreteCloseOK h.calls && concreteSubmitAfterCloseOK h.calls &&
  concreteRefusalEffectFree h.calls

/-- Common acceptance relation: concrete validity (one-shot completions, keyed result/transfers,
credit-payload pairing and FIFO, effect-free close/refusal, no post-close submit), an abstract
execution that is legal under the shared state machine, and a matched concrete/abstract history. -/
def HistoryAccepted (h : ConcreteHistory) (abs : AbstractExecution) : Prop :=
  concreteHistoryOK h = true ∧ AbstractLegal abs ∧ HistoryMatches h abs

/-- The open common obligation over an implementation's admissible concrete histories. A native
implementation must satisfy it; the abstract target itself is not discharged. -/
structure Implementation where
  admits : ConcreteHistory -> Prop

def ImplementationRefines (impl : Implementation) : Prop :=
  ∀ h : ConcreteHistory, impl.admits h →
    ∃ abs : AbstractExecution, HistoryAccepted h abs

private theorem history_good_concrete_exists : True := trivial

/-- Accepted good history and two nearby rejected histories with equal operation/effect totals. -/
def historyGood : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
          result := .accepted, effects := [.retained (PayloadId.mk 1)],
          transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                        .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)] },
        { id := CallId.mk 1, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3,
          result := .accepted, effects := [.delivered (PayloadId.mk 1)],
          transfers := [.creditConsumed (CreditId.mk 1),
                        .payloadTaken (PayloadId.mk 1) (OwnerId.mk 1)] } ] }

def historyWrongRecipient : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
          result := .accepted, effects := [.retained (PayloadId.mk 1)],
          transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                        .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)] },
        { id := CallId.mk 1, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 3),
          actor := OwnerId.mk 3, recipient := OwnerId.mk 3, invokedAt := 2, returnedAt := 3,
          result := .accepted, effects := [.delivered (PayloadId.mk 1)],
          transfers := [.creditConsumed (CreditId.mk 1),
                        .payloadTaken (PayloadId.mk 1) (OwnerId.mk 3)] } ] }

def historyReorderedNonoverlap : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
          result := .accepted, effects := [.delivered (PayloadId.mk 1)],
          transfers := [.creditConsumed (CreditId.mk 1),
                        .payloadTaken (PayloadId.mk 1) (OwnerId.mk 1)] },
        { id := CallId.mk 1, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3,
          result := .accepted, effects := [.retained (PayloadId.mk 1)],
          transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                        .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)] } ] }

def historyGoodAbstract : AbstractExecution :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1,
          result := .accepted, effects := [.retained (PayloadId.mk 1)],
          transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                        .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)], linAt := 1 },
        { id := CallId.mk 1, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1,
          result := .accepted, effects := [.delivered (PayloadId.mk 1)],
          transfers := [.creditConsumed (CreditId.mk 1),
                        .payloadTaken (PayloadId.mk 1) (OwnerId.mk 1)], linAt := 3 } ] }

private theorem history_good_send_step :
    ∃ (s1 : HistoryState),
      HistoryStep
        { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1,
          result := .accepted, effects := [.retained (PayloadId.mk 1)],
          transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                        .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)], linAt := 1 }
        historyInitial s1 ∧
      s1.committed = [PayloadId.mk 1] ∧
      s1.owners = [(PayloadId.mk 1, OwnerId.mk 1)] ∧
      s1.pendingCredits = [CreditId.mk 1] := by
  let s1 : HistoryState :=
    { committed := [PayloadId.mk 1], owners := [(PayloadId.mk 1, OwnerId.mk 1)],
      pendingCredits := [CreditId.mk 1], consumedCredits := [], submittedKeys := [],
      completedKeys := [], closed := false }
  refine ⟨s1, ?_, rfl, rfl, rfl⟩
  refine HistoryStep.send (s := historyInitial) (p := PayloadId.mk 1) (c := CreditId.mk 1)
    ?_ ?_ ?_ ?_ ?_ ?_ ?_
  · rfl
  · rfl
  · rfl
  · decide
  · decide
  · rfl
  · rfl

theorem history_relation_accepts_good :
    HistoryAccepted historyGood historyGoodAbstract := by
  let s1 : HistoryState :=
    { committed := [PayloadId.mk 1], owners := [(PayloadId.mk 1, OwnerId.mk 1)],
      pendingCredits := [CreditId.mk 1], consumedCredits := [], submittedKeys := [],
      completedKeys := [], closed := false }
  let s2 : HistoryState :=
    { committed := [], owners := [], pendingCredits := [], consumedCredits := [CreditId.mk 1],
      submittedKeys := [], completedKeys := [], closed := false }
  let cSend : ConcreteCall :=
    { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
      actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
      result := .accepted, effects := [.retained (PayloadId.mk 1)],
      transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                    .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)] }
  let cTake : ConcreteCall :=
    { id := CallId.mk 1, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
      actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3,
      result := .accepted, effects := [.delivered (PayloadId.mk 1)],
      transfers := [.creditConsumed (CreditId.mk 1),
                    .payloadTaken (PayloadId.mk 1) (OwnerId.mk 1)] }
  let aSend : AbstractCall :=
    { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
      actor := OwnerId.mk 2, recipient := OwnerId.mk 1, result := .accepted,
      effects := [.retained (PayloadId.mk 1)],
      transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                    .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)], linAt := 1 }
  let aTake : AbstractCall :=
    { id := CallId.mk 1, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
      actor := OwnerId.mk 1, recipient := OwnerId.mk 1, result := .accepted,
      effects := [.delivered (PayloadId.mk 1)],
      transfers := [.creditConsumed (CreditId.mk 1),
                    .payloadTaken (PayloadId.mk 1) (OwnerId.mk 1)], linAt := 3 }
  have hSend : HistoryStep aSend historyInitial s1 := by
    refine HistoryStep.send (s := historyInitial) (p := PayloadId.mk 1) (c := CreditId.mk 1)
      ?_ ?_ ?_ ?_ ?_ ?_ ?_
    · rfl
    · rfl
    · rfl
    · decide
    · decide
    · rfl
    · rfl
  have hTake : HistoryStep aTake s1 s2 := by
    refine HistoryStep.take (s := s1) (p := PayloadId.mk 1) (c := CreditId.mk 1)
      ?_ ?_ ?_ ?_ ?_ ?_ ?_
    · rfl
    · rfl
    · decide
    · decide
    · decide
    · rfl
    · rfl
  have hTrace : AbstractTrace historyInitial historyGoodAbstract.calls s2 := by
    have htr : AbstractTrace historyInitial [aSend, aTake] s2 :=
      AbstractTrace.cons hSend (AbstractTrace.cons hTake (AbstractTrace.nil s2))
    simpa [historyGoodAbstract, aSend, aTake] using htr
  refine ⟨by decide, ?_, ?_⟩
  · refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · exact ⟨s2, hTrace⟩
    · decide
    · decide
    · intro comp hc
      simp [historyGoodAbstract] at hc
    · decide
    · intro comp hc
      simp [historyGoodAbstract] at hc
    · intro comp hc
      simp [historyGoodAbstract] at hc
  · refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · exact List.Perm.refl _
    · intro c hc
      simp only [historyGood, List.mem_cons, List.not_mem_nil, or_false] at hc
      rcases hc with rfl | rfl
      · refine ⟨aSend, ?_, rfl, ?_⟩
        · simp [historyGoodAbstract, aSend]
        · intro a' ha' hs'
          simp only [historyGoodAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha'
          rcases ha' with rfl | rfl
          · rfl
          · exact absurd hs' (by decide)
      · refine ⟨aTake, ?_, rfl, ?_⟩
        · simp [historyGoodAbstract, aTake]
        · intro a' ha' hs'
          simp only [historyGoodAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha'
          rcases ha' with rfl | rfl
          · exact absurd hs' (by decide)
          · rfl
    · intro a ha
      simp only [historyGoodAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha
      rcases ha with rfl | rfl
      · refine ⟨cSend, ?_, rfl, ?_⟩
        · simp [historyGood, cSend]
        · intro c' hc' hs'
          simp only [historyGood, List.mem_cons, List.not_mem_nil, or_false] at hc'
          rcases hc' with rfl | rfl
          · rfl
          · exact absurd hs' (by decide)
      · refine ⟨cTake, ?_, rfl, ?_⟩
        · simp [historyGood, cTake]
        · intro c' hc' hs'
          simp only [historyGood, List.mem_cons, List.not_mem_nil, or_false] at hc'
          rcases hc' with rfl | rfl
          · exact absurd hs' (by decide)
          · rfl
    · rfl
    · intro a ha
      simp only [historyGoodAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha
      rcases ha with rfl | rfl
      · refine ⟨cSend, ?_, rfl, by decide, by decide⟩
        simp [historyGood, cSend]
      · refine ⟨cTake, ?_, rfl, by decide, by decide⟩
        simp [historyGood, cTake]
    · intro c1 hc1 c2 hc2 hlt a1 ha1 a2 ha2 hs1 hs2
      simp only [historyGood, List.mem_cons, List.not_mem_nil, or_false] at hc1 hc2
      simp only [historyGoodAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha1 ha2
      rcases hc1 with rfl | rfl <;> rcases hc2 with rfl | rfl <;>
        rcases ha1 with rfl | rfl <;> rcases ha2 with rfl | rfl
      all_goals
        simp [ConcreteCall.signature, AbstractCall.signature, CallSignature.mk.injEq] at *
        try omega
    · decide
    · intro comp hc
      simp [historyGoodAbstract] at hc

private theorem signature_fields {a : AbstractCall} {c : ConcreteCall}
    (h : a.signature = c.signature) :
    a.id = c.id ∧ a.op = c.op ∧ a.actor = c.actor ∧ a.recipient = c.recipient ∧
      a.args = c.args ∧ a.result = c.result ∧ a.effects = c.effects ∧
      a.transfers = c.transfers := by
  exact ⟨congrArg CallSignature.id h, congrArg CallSignature.op h,
    congrArg CallSignature.actor h, congrArg CallSignature.recipient h,
    congrArg CallSignature.args h, congrArg CallSignature.result h,
    congrArg CallSignature.effects h, congrArg CallSignature.transfers h⟩

theorem history_rejects_wrong_recipient :
    ∀ abs, ¬ HistoryAccepted historyWrongRecipient abs := by
  intro abs hacc
  rcases hacc with ⟨_, hlegal, hmatch⟩
  rcases abs with ⟨calls, completions⟩
  have hlen : calls.length = 2 := by
    have hp := hmatch.calls_perm.length_eq
    simp [historyWrongRecipient] at hp
    omega
  rcases calls with _ | ⟨a1, rest⟩
  · simp at hlen
  rcases rest with _ | ⟨a2, rest2⟩
  · simp at hlen
  rcases rest2 with _ | ⟨a3, rest3⟩
  · have facts : ∀ a ∈ [a1, a2],
        (a.op = .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1) ∧
          a.result = .accepted) ∨
        (a.op = .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 3) ∧
          a.result = .accepted) := by
      intro a ha
      rcases hmatch.abstractMatch a ha with ⟨c, hc, hs, _⟩
      rcases signature_fields hs with ⟨_, hop, _, hrec, _, hres, _, _⟩
      simp only [historyWrongRecipient, List.mem_cons, List.not_mem_nil, or_false] at hc
      rcases hc with rfl | rfl
      · left
        refine ⟨?_, ?_⟩
        · simpa [ConcreteCall.signature] using hop
        · simpa [ConcreteCall.signature] using hres
      · right
        refine ⟨?_, ?_⟩
        · simpa [ConcreteCall.signature] using hop
        · simpa [ConcreteCall.signature] using hres
    have hop1 := facts a1 (by simp)
    have hop2 := facts a2 (by simp)
    rcases hlegal.trace with ⟨st, tr⟩
    cases tr with
    | cons h1 rest =>
      cases rest with
      | cons h2 rest2 =>
        cases rest2 with
        | nil =>
          rcases hop1 with ⟨hop1, hres1⟩ | ⟨hop1, hres1⟩ <;>
            rcases hop2 with ⟨hop2, hres2⟩ | ⟨hop2, hres2⟩
          · cases h1 <;> cases h2 <;> simp_all [historyInitial]
          · cases h1 <;> cases h2 <;> simp_all [historyInitial]
          · cases h1 <;> cases h2 <;> simp_all [historyInitial]
          · cases h1 <;> cases h2 <;> simp_all [historyInitial]
  · simp at hlen

theorem history_rejects_reordered_nonoverlap :
    ∀ abs, ¬ HistoryAccepted historyReorderedNonoverlap abs := by
  intro abs hacc
  rcases hacc with ⟨_, hlegal, hmatch⟩
  rcases abs with ⟨calls, completions⟩
  have hlen : calls.length = 2 := by
    have hp := hmatch.calls_perm.length_eq
    simp [historyReorderedNonoverlap] at hp
    omega
  rcases calls with _ | ⟨a1, rest⟩
  · simp at hlen
  rcases rest with _ | ⟨a2, rest2⟩
  · simp at hlen
  rcases rest2 with _ | ⟨a3, rest3⟩
  · let cTake : ConcreteCall :=
      { id := CallId.mk 0, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
        actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
        result := .accepted, effects := [.delivered (PayloadId.mk 1)],
        transfers := [.creditConsumed (CreditId.mk 1),
                      .payloadTaken (PayloadId.mk 1) (OwnerId.mk 1)] }
    let cSend : ConcreteCall :=
      { id := CallId.mk 1, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
        actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3,
        result := .accepted, effects := [.retained (PayloadId.mk 1)],
        transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                      .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)] }
    have facts : ∀ a ∈ [a1, a2],
        (a.op = .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1) ∧
          a.result = .accepted ∧ a.signature = cTake.signature) ∨
        (a.op = .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1) ∧
          a.result = .accepted ∧ a.signature = cSend.signature) := by
      intro a ha
      rcases hmatch.abstractMatch a ha with ⟨c, hc, hs, _⟩
      rcases signature_fields hs with ⟨_, hop, _, _, _, hres, _, _⟩
      simp only [historyReorderedNonoverlap, List.mem_cons, List.not_mem_nil, or_false] at hc
      rcases hc with rfl | rfl
      · left
        refine ⟨?_, ?_, ?_⟩
        · simpa [ConcreteCall.signature, cTake] using hop
        · simpa [ConcreteCall.signature, cTake] using hres
        · simpa [cTake] using hs
      · right
        refine ⟨?_, ?_, ?_⟩
        · simpa [ConcreteCall.signature, cSend] using hop
        · simpa [ConcreteCall.signature, cSend] using hres
        · simpa [cSend] using hs
    have hord := hlegal.lin_order
    simp at hord
    have hle : a1.linAt ≤ a2.linAt := hord
    have hop1 := facts a1 (by simp)
    have hop2 := facts a2 (by simp)
    rcases hlegal.trace with ⟨st, tr⟩
    cases tr with
    | cons h1 rest =>
      cases rest with
      | cons h2 rest2 =>
        cases rest2 with
        | nil =>
          rcases hop1 with ⟨hop1, hres1, hs1⟩ | ⟨hop1, hres1, hs1⟩ <;>
            rcases hop2 with ⟨hop2, hres2, hs2⟩ | ⟨hop2, hres2, hs2⟩
          · cases h1 <;> cases h2 <;> simp_all [historyInitial]
          · cases h1 <;> cases h2 <;> simp_all [historyInitial]
          · exact absurd (hmatch.nonoverlap cTake (by simp [historyReorderedNonoverlap, cTake])
              cSend (by simp [historyReorderedNonoverlap, cSend]) (by decide)
              a2 (by simp) a1 (by simp) hs2 hs1) (by omega)
          · cases h1 <;> cases h2 <;> simp_all [historyInitial]
  · simp at hlen

def historyTotals (h : ConcreteHistory) : Nat × Nat × Nat :=
  (h.calls.length,
   (h.calls.map (fun c => c.effects.length)).sum,
   (h.calls.map (fun c => c.transfers.length)).sum)

theorem history_mutants_equal_totals :
    historyTotals historyGood = historyTotals historyWrongRecipient ∧
      historyTotals historyGood = historyTotals historyReorderedNonoverlap := by
  decide

theorem history_relation_not_self_fulfilling :
    (∃ abs, HistoryAccepted historyGood abs) ∧
      (∀ abs, ¬ HistoryAccepted historyWrongRecipient abs) ∧
      (∀ abs, ¬ HistoryAccepted historyReorderedNonoverlap abs) :=
  ⟨⟨historyGoodAbstract, history_relation_accepts_good⟩,
   history_rejects_wrong_recipient, history_rejects_reordered_nonoverlap⟩

def historyDuplicateCompletion : ConcreteHistory :=
  { calls := historyGood.calls,
    completions :=
      [ { callId := CallId.mk 0, key := RequestId.mk 1, completedAt := 2,
          result := .completed (RequestId.mk 1) },
        { callId := CallId.mk 0, key := RequestId.mk 1, completedAt := 3,
          result := .completed (RequestId.mk 1) } ] }

def historyMismatchedCompletion : ConcreteHistory :=
  { calls := historyGood.calls,
    completions :=
      [ { callId := CallId.mk 0, key := RequestId.mk 1, completedAt := 2,
          result := .completed (RequestId.mk 2) } ] }

def historyWrongCredit : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1 },
        { id := CallId.mk 1, op := .send (PayloadId.mk 2) (CreditId.mk 2) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3 },
        { id := CallId.mk 2, op := .take (PayloadId.mk 1) (CreditId.mk 2) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 4, returnedAt := 5 },
        { id := CallId.mk 3, op := .take (PayloadId.mk 2) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 6, returnedAt := 7 } ] }

def historyReversedFifo : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1 },
        { id := CallId.mk 1, op := .send (PayloadId.mk 2) (CreditId.mk 2) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 1, returnedAt := 2 },
        { id := CallId.mk 2, op := .take (PayloadId.mk 2) (CreditId.mk 2) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3 },
        { id := CallId.mk 3, op := .take (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 3, returnedAt := 4 } ] }

def historyInventoryClose : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .close, actor := OwnerId.mk 1,
          recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
          effects := [.none], transfers := [.creditConsumed (CreditId.mk 1)] } ] }

def historySubmitAfterClose : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .close, actor := OwnerId.mk 1,
          recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1 },
        { id := CallId.mk 1, op := .submit (RequestId.mk 1), actor := OwnerId.mk 1,
          recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3,
          result := .submitted (RequestId.mk 1) } ] }

def historyRefusalEffectful : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .close, actor := OwnerId.mk 1,
          recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
          result := .refused .invalid, effects := [.none] } ] }

/-- An effect-free refused send accepted by the common history relation. -/
def historyRefusedSend : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
          result := .refused .closed, effects := [], transfers := [] } ] }

def historyRefusedSendAbstract : AbstractExecution :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, result := .refused .closed,
          effects := [], transfers := [], linAt := 0 } ] }

def historyProjectionMismatch : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1 },
        { id := CallId.mk 1, op := .take (PayloadId.mk 1) (CreditId.mk 2) (OwnerId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3 } ] }

theorem history_concrete_rejected {h : ConcreteHistory}
    (hbad : concreteHistoryOK h = false) : ∀ abs, ¬ HistoryAccepted h abs := by
  intro abs hacc
  rcases hacc with ⟨hok, _, _⟩
  rw [hbad] at hok
  cases hok

theorem history_duplicate_completion_rejected :
    ∀ abs, ¬ HistoryAccepted historyDuplicateCompletion abs := by
  apply history_concrete_rejected
  decide

theorem history_mismatched_completion_rejected :
    ∀ abs, ¬ HistoryAccepted historyMismatchedCompletion abs := by
  apply history_concrete_rejected
  decide

theorem history_wrong_credit_pairing_rejected :
    ∀ abs, ¬ HistoryAccepted historyWrongCredit abs := by
  apply history_concrete_rejected
  decide

theorem history_reversed_fifo_rejected :
    ∀ abs, ¬ HistoryAccepted historyReversedFifo abs := by
  apply history_concrete_rejected
  decide

theorem history_invented_close_rejected :
    ∀ abs, ¬ HistoryAccepted historyInventoryClose abs := by
  apply history_concrete_rejected
  decide

theorem history_submit_after_close_rejected :
    ∀ abs, ¬ HistoryAccepted historySubmitAfterClose abs := by
  apply history_concrete_rejected
  decide

theorem history_refusal_effectful_rejected :
    ∀ abs, ¬ HistoryAccepted historyRefusalEffectful abs := by
  apply history_concrete_rejected
  decide

/-- The abstract refusal transition leaves the history state unchanged with no invented
effects or transfers, and the common relation accepts an effect-free refused send. -/
theorem history_refusal_transition_witness :
    ∃ abs, HistoryAccepted historyRefusedSend abs := by
  let s : HistoryState := historyInitial
  let a : AbstractCall :=
    { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
      actor := OwnerId.mk 2, recipient := OwnerId.mk 1, result := .refused .closed,
      effects := [], transfers := [], linAt := 0 }
  have hstep : HistoryStep a historyInitial s :=
    HistoryStep.refuse (s := historyInitial) (r := .closed) rfl rfl rfl
  have htrace : AbstractTrace historyInitial [a] s :=
    AbstractTrace.cons hstep (AbstractTrace.nil s)
  let c : ConcreteCall :=
    { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
      actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
      result := .refused .closed, effects := [], transfers := [] }
  have hlegal : AbstractLegal historyRefusedSendAbstract := by
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · exact ⟨s, by simpa [historyRefusedSendAbstract, a, s] using htrace⟩
    · decide
    · decide
    · intro comp hc; simp [historyRefusedSendAbstract] at hc
    · decide
    · intro comp hc; simp [historyRefusedSendAbstract] at hc
    · intro comp hc; simp [historyRefusedSendAbstract] at hc
  have hmatch : HistoryMatches historyRefusedSend historyRefusedSendAbstract := by
    refine ⟨List.Perm.refl _, ?_, ?_, List.Perm.refl _, ?_, ?_, ?_, ?_⟩
    · intro c' hc'
      simp only [historyRefusedSend, List.mem_cons, List.not_mem_nil, or_false] at hc'
      rcases hc' with rfl
      refine ⟨a, ?_, rfl, ?_⟩
      · simp [historyRefusedSendAbstract, a]
      · intro a' ha' _
        simp only [historyRefusedSendAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha'
        rcases ha' with rfl
        rfl
    · intro a' ha'
      simp only [historyRefusedSendAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha'
      rcases ha' with rfl
      refine ⟨c, ?_, rfl, ?_⟩
      · simp [historyRefusedSend, c]
      · intro c' hc' _
        simp only [historyRefusedSend, List.mem_cons, List.not_mem_nil, or_false] at hc'
        rcases hc' with rfl
        rfl
    · intro a' ha'
      simp only [historyRefusedSendAbstract, List.mem_cons, List.not_mem_nil, or_false] at ha'
      rcases ha' with rfl
      refine ⟨c, ?_, rfl, by decide, by decide⟩
      simp [historyRefusedSend, c]
    · intro c1 hc1 c2 hc2 hlt _ _ _ _ _ _
      simp only [historyRefusedSend, List.mem_cons, List.not_mem_nil, or_false] at hc1 hc2
      rcases hc1 with rfl
      rcases hc2 with rfl
      simp [historyRefusedSend] at hlt
    · decide
    · intro comp hc
      simp [historyRefusedSendAbstract] at hc
  refine ⟨historyRefusedSendAbstract, ?_, hlegal, hmatch⟩
  · decide

theorem history_projection_disagreement_rejected :
    ∀ abs, ¬ HistoryAccepted historyProjectionMismatch abs := by
  apply history_concrete_rejected
  decide

def historyPendingCommitSend : ConcreteCall :=
  { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
    actor := OwnerId.mk 2, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 5,
    result := .accepted, effects := [.retained (PayloadId.mk 1)],
    transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                  .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)],
    committedAt := some 2,
    committedEffects := [.retained (PayloadId.mk 1)],
    committedTransfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                           .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)],
    returned := false }

def historyPendingCommitWake : ConcreteCall :=
  { id := CallId.mk 1, op := .wake (OwnerId.mk 1) (PayloadId.mk 1),
    actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3,
    result := .accepted, effects := [.notified (OwnerId.mk 1)] }

def historyPendingCommit : ConcreteHistory :=
  { calls := [historyPendingCommitSend, historyPendingCommitWake] }

def historyPendingCommitReordered : ConcreteHistory :=
  { calls := historyPendingCommit.calls.reverse }

def historyPendingCommitAbstract : AbstractExecution :=
  { calls :=
      [ { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1, result := .accepted,
          effects := [.retained (PayloadId.mk 1)],
          transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1),
                        .payloadCommitted (PayloadId.mk 1) (OwnerId.mk 1)], linAt := 2 },
        { id := CallId.mk 1, op := .wake (OwnerId.mk 1) (PayloadId.mk 1),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, result := .accepted,
          effects := [.notified (OwnerId.mk 1)], linAt := 3 } ] }

private theorem history_pending_commit_legal :
    AbstractLegal historyPendingCommitAbstract := by
  let s1 : HistoryState :=
    { committed := [PayloadId.mk 1], owners := [(PayloadId.mk 1, OwnerId.mk 1)],
      pendingCredits := [CreditId.mk 1], consumedCredits := [], submittedKeys := [],
      completedKeys := [], closed := false }
  let aSend : AbstractCall := historyPendingCommitAbstract.calls[0]' (by decide)
  let aWake : AbstractCall := historyPendingCommitAbstract.calls[1]' (by decide)
  have hSend : HistoryStep aSend historyInitial s1 := by
    refine HistoryStep.send (s := historyInitial) (p := PayloadId.mk 1) (c := CreditId.mk 1)
      ?_ ?_ ?_ ?_ ?_ ?_ ?_
    · rfl
    · rfl
    · rfl
    · decide
    · decide
    · rfl
    · rfl
  have hTrace : AbstractTrace historyInitial historyPendingCommitAbstract.calls s1 := by
    have h1 : AbstractTrace historyInitial [aSend, aWake] s1 := by
      refine AbstractTrace.cons hSend ?_
      refine AbstractTrace.cons ?_ (AbstractTrace.nil s1)
      refine HistoryStep.wake (s := s1) (p := PayloadId.mk 1) ?_ ?_ ?_ ?_
      · rfl
      · rfl
      · decide
      · rfl
    simpa [historyPendingCommitAbstract, aSend, aWake] using h1
  refine ⟨⟨s1, hTrace⟩, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · decide
  · decide
  · intro comp hc; simp [historyPendingCommitAbstract] at hc
  · decide
  · intro comp hc; simp [historyPendingCommitAbstract] at hc
  · intro comp hc; simp [historyPendingCommitAbstract] at hc

private theorem history_pending_commit_matches :
    HistoryMatches historyPendingCommit historyPendingCommitAbstract := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

private theorem history_pending_commit_reordered_matches :
    HistoryMatches historyPendingCommitReordered historyPendingCommitAbstract := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem history_pending_commit_witness :
    ∃ abs, HistoryAccepted historyPendingCommit abs := by
  exact ⟨historyPendingCommitAbstract, by decide, history_pending_commit_legal,
    history_pending_commit_matches⟩

theorem history_storage_order_irrelevant :
    ∃ abs, HistoryAccepted historyPendingCommit abs ∧
      ∃ abs', HistoryAccepted historyPendingCommitReordered abs' := by
  refine ⟨historyPendingCommitAbstract,
    ⟨by decide, history_pending_commit_legal, history_pending_commit_matches⟩, ?_⟩
  exact ⟨historyPendingCommitAbstract,
    ⟨by decide, history_pending_commit_legal, history_pending_commit_reordered_matches⟩⟩

/-! ## Trusted-base assumptions and refinement obligations -/

/-- Classification of trusted-base assumptions. A platform guarantee is a substrate property
trusted for every implementation; an implementation duty is an obligation on a particular
implementation's call sites and proof obligations; an optional adapter choice is a condition
that applies only when the corresponding adapter or profile is selected. -/
inductive AssumptionClass where
  /-- A substrate/language/runtime guarantee trusted across implementations. -/
  | platformGuarantee
  /-- A duty of the implementation and its proof, not a trusted fact. -/
  | implementationDuty
  /-- A conditional requirement of an optional adapter or runtime profile. -/
  | optionalAdapter
deriving DecidableEq, Repr

/-- The closed register of trusted-base and implementation-duty assumptions. Each constructor
names one statement the lower layer either trusts (platform guarantee), owes (implementation duty)
or conditionally requires from a selected adapter (optional adapter choice). -/
inductive AssumptionId where
  /-- Platform guarantee: C11 `_Atomic` load/store ordering — release publication and acquire
  observation order payload initialization/mark before publication and observe it before read;
  release/acquire for packed counters and arm bits. -/
  | c11AtomicOrdering
  /-- Platform guarantee: C11 atomic object lifetime — an atomic word is accessed only while its
  lifetime lasts; the implementation owes the proof that its reclamation never races access. -/
  | c11AtomicLifetime
  /-- Platform guarantee: Lean runtime, ABI, scalar representation, borrowed/owned reference
  conventions and thread-entry conditions supplied by the Lean runtime. -/
  | leanRuntimeAbi
  /-- Platform guarantee: Lean runtime allocator failure behavior (typed error/panic as stated),
  GC progress limits and finalizer quiescence limits; no real-time or finalizer-timing promise. -/
  | leanRuntimeGc
  /-- Platform guarantee: compiler, FFI layout and Lean-source-to-native-semantics
  correspondence, including scalar representation. Recorded missing dependency: this model
  supplies no compiler/FFI or source-semantics argument. -/
  | compilerFfiLayout
  /-- Implementation duty: call-site authority, ordering and wrap bounds for `lean_mark_mt` and
  reference publication, and safe reclamation of the wrapping claim. Idempotence of
  `lean_mark_mt` alone does not justify simultaneous marking of one object by two threads. -/
  | markMtPublicationDuty
  /-- Implementation duty: external-class registration exactly once (thread-safe), sound
  `foreach` traversal (empty `foreach` or explicit roots) and accounting for explicit roots. -/
  | externalClassRegistrationDuty
  /-- Implementation duty: finalizer-safe operations, exactly-once residual release, and typed
  failure versus panic behavior per path. -/
  | finalizerResidualDuty
  /-- Implementation duty: data-race freedom, valid atomic lifetime, reclamation ordering and
  the synchronizes-with edges in both slot-reuse directions. -/
  | atomicReclamationDuty
  /-- Optional adapter choice: conditional pthread mutex/condvar/thread requirements (locking,
  predicate loops, start-failure handling, join and retirement) when a pthread backend is chosen;
  not mandatory for backend-neutral operations. -/
  | pthreadBackend
  /-- Optional adapter choice: per-backend clock, wake transport, cancellation and
  buffer-retirement conditions for a selected event-loop backend. Recorded missing dependency:
  this profile is conditional on the backend choice and is not a universal guarantee. -/
  | eventLoopTransportProfile
  /-- Optional adapter choice: a progress/fairness premise for liveness claims only; never a
  safety premise. Recorded missing dependency: this model makes no progress or fairness claim. -/
  | progressFairnessPremise
deriving DecidableEq, Repr

/-- The closed assumption register in manifest order: five platform guarantees, four
implementation duties and three optional adapter choices. -/
def assumptionRegister : List AssumptionId :=
  [.c11AtomicOrdering, .c11AtomicLifetime, .leanRuntimeAbi, .leanRuntimeGc,
   .compilerFfiLayout, .markMtPublicationDuty, .externalClassRegistrationDuty,
   .finalizerResidualDuty, .atomicReclamationDuty, .pthreadBackend,
   .eventLoopTransportProfile, .progressFairnessPremise]

theorem assumptionRegister_nodup : assumptionRegister.Nodup := by decide

theorem assumptionRegister_complete (a : AssumptionId) : a ∈ assumptionRegister := by
  cases a <;> decide

/-- Each assumption's trusted-base class: five platform guarantees, four implementation duties
and three optional adapter choices. -/
@[expose] def assumptionClass : AssumptionId → AssumptionClass
  | .c11AtomicOrdering => .platformGuarantee
  | .c11AtomicLifetime => .platformGuarantee
  | .leanRuntimeAbi => .platformGuarantee
  | .leanRuntimeGc => .platformGuarantee
  | .compilerFfiLayout => .platformGuarantee
  | .markMtPublicationDuty => .implementationDuty
  | .externalClassRegistrationDuty => .implementationDuty
  | .finalizerResidualDuty => .implementationDuty
  | .atomicReclamationDuty => .implementationDuty
  | .pthreadBackend => .optionalAdapter
  | .eventLoopTransportProfile => .optionalAdapter
  | .progressFairnessPremise => .optionalAdapter

/-- The register splits 5 platform guarantees / 4 implementation duties / 3 optional adapter
choices (12 assumptions total). -/
theorem assumptionClass_counts :
    (assumptionRegister.filter (fun a => assumptionClass a == .platformGuarantee)).length = 5 ∧
      (assumptionRegister.filter
        (fun a => assumptionClass a == .implementationDuty)).length = 4 ∧
      (assumptionRegister.filter (fun a => assumptionClass a == .optionalAdapter)).length = 3 := by
  decide

/-- The existing scheduler axioms A1–A7 from `docs/primitive-theory.md`, used only as a
cross-reference for the trusted-base entries that supply their premises. -/
inductive SchedulerAxiomId where
  /-- A1: mutex mutual exclusion and release synchronizes-with next acquire. -/
  | a1
  /-- A2: non-blocking tryLock returns true iff it acquired. -/
  | a2
  /-- A3: unlock requires ownership; releasing without holding is undefined. -/
  | a3
  /-- A4: condvar wait atomically releases the mutex and reacquires. -/
  | a4
  /-- A5: notifyOne/notifyAll unblock current waiters. -/
  | a5
  /-- A6: dedicated task creates an OS thread, creation happens-before first instruction. -/
  | a6
  /-- A7: `IO.monoNanosNow` is non-decreasing. -/
  | a7
deriving DecidableEq, Repr

def schedulerAxiomRegister : List SchedulerAxiomId :=
  [.a1, .a2, .a3, .a4, .a5, .a6, .a7]

theorem schedulerAxiomRegister_nodup : schedulerAxiomRegister.Nodup := by decide

theorem schedulerAxiomRegister_complete (ax : SchedulerAxiomId) :
    ax ∈ schedulerAxiomRegister := by
  cases ax <;> decide

/-- Scheduler axioms A1–A7 that supply premises to a trusted-base assumption entry (a
cross-reference only; A1–A7 remain the existing register). -/
def assumptionPremises : AssumptionId → List SchedulerAxiomId
  | .leanRuntimeAbi => [.a6]
  | .pthreadBackend => [.a1, .a2, .a3, .a4, .a5, .a6]
  | .eventLoopTransportProfile => [.a6, .a7]
  | .progressFairnessPremise => [.a5, .a6]
  | _ => []

theorem assumptionPremises_subset (a : AssumptionId) :
    ∀ ax ∈ assumptionPremises a, ax ∈ schedulerAxiomRegister := by
  cases a <;> simp [assumptionPremises, schedulerAxiomRegister]

/-- Policy-boundary state for the Lean/native split: policy decisions are taken in Lean and no
native layer takes over scheduler policy, cancellation claims, typed outcomes, route selection or
lifecycle. -/
structure PolicyBoundaryState where
  decisions : Nat := 0
  leanDecisions : Nat := 0
  nativeDecisions : Nat := 0
deriving DecidableEq, Repr

def policyBoundaryInitial : PolicyBoundaryState := {}

inductive PolicyBoundaryOp where
  | decideInLean
deriving DecidableEq, Repr

inductive PolicyBoundaryStep : PolicyBoundaryOp → PolicyBoundaryState → PolicyBoundaryState → Prop where
  | decideInLean (s : PolicyBoundaryState) :
      PolicyBoundaryStep .decideInLean s
        { s with decisions := s.decisions + 1, leanDecisions := s.leanDecisions + 1 }

/-- No policy decision is taken by the native layer and every decision is accounted for in Lean. -/
structure PolicyBoundaryInv (s : PolicyBoundaryState) : Prop where
  noNativeDecisions : s.nativeDecisions = 0
  decisions_accounted : s.leanDecisions + s.nativeDecisions = s.decisions

inductive PolicyBoundaryReachable : PolicyBoundaryState → Prop where
  | init : PolicyBoundaryReachable policyBoundaryInitial
  | step {op : PolicyBoundaryOp} {s t : PolicyBoundaryState} :
      PolicyBoundaryReachable s → PolicyBoundaryStep op s t → PolicyBoundaryReachable t

theorem policyBoundaryInitial_inv : PolicyBoundaryInv policyBoundaryInitial := by
  exact ⟨rfl, rfl⟩

private theorem policyBoundary_step_inv {op : PolicyBoundaryOp} {s t : PolicyBoundaryState}
    (st : PolicyBoundaryStep op s t) (h : PolicyBoundaryInv s) : PolicyBoundaryInv t := by
  cases st with
  | decideInLean s =>
      refine ⟨h.noNativeDecisions, ?_⟩
      have hacc : s.leanDecisions + s.nativeDecisions = s.decisions := h.decisions_accounted
      dsimp only
      omega

theorem policyBoundary_reachable_inv {s : PolicyBoundaryState}
    (h : PolicyBoundaryReachable s) : PolicyBoundaryInv s := by
  induction h with
  | init => exact policyBoundaryInitial_inv
  | step _ st ih => exact policyBoundary_step_inv st ih

/-- A breaking control: a state where the native layer took a policy decision violates the
policy-boundary invariant. -/
def policyBoundaryTakeoverMutant : PolicyBoundaryState :=
  { policyBoundaryInitial with decisions := 1, leanDecisions := 0, nativeDecisions := 1 }

theorem policyBoundary_takeover_mutant_breaks :
    ¬ PolicyBoundaryInv policyBoundaryTakeoverMutant := by
  intro h
  have hz : policyBoundaryTakeoverMutant.nativeDecisions = 0 := h.noNativeDecisions
  exact absurd hz (by decide)

/-- The layer responsible for a refinement obligation. -/
inductive ResponsibleLayer where
  /-- The pure Lean protocol model states the abstract target. -/
  | leanModel
  /-- The Lean-facing wrapper/marshalling layer. -/
  | leanWrapper
  /-- The native core/protocol layer. -/
  | nativeCore
  /-- The native FFI shim. -/
  | nativeShim
  /-- A selected event-loop backend adapter. -/
  | backendAdapter
deriving DecidableEq, Repr

/-- Descriptive boundary event tags (configuration vocabulary, not the evidence relation; concrete
events live in `ConcreteCall`/`ConcreteCompletion` and `HistoryEvent`-level signatures). -/
inductive ObservableEvent where
  | concreteCall
  | concreteReturn
  | abstractStep
  | internalStutter
  | ownershipTransfer
  | refusal
  | resolution
  | policyDecision
deriving DecidableEq, Repr

/-- The shared trace-refinement criterion configuration metadata (not semantic evidence by
itself): internal stuttering is allowed, nonoverlapping concrete calls preserve real-time order,
and intermediate ownership is accounted for. The semantic evidence is `HistoryAccepted` and the
open implementation relation below. -/
structure TraceRefinementCriterion where
  /-- Internal stuttering steps (no externally observable event) may be elided. -/
  internalStutteringAllowed : Bool
  /-- Nonoverlapping concrete calls preserve the real-time order of their abstract steps. -/
  realTimeOrderForNonoverlappingCalls : Bool
  /-- Every intermediate ownership transfer between boundary events is accounted for. -/
  intermediateOwnershipAccounted : Bool
deriving DecidableEq, Repr

/-- The shared trace-refinement criterion used by all eight obligation specifications. -/
@[expose] def traceRefinementCriterion : TraceRefinementCriterion :=
  { internalStutteringAllowed := true
    realTimeOrderForNonoverlappingCalls := true
    intermediateOwnershipAccounted := true }

/-- Whether a trace-refinement criterion has all three clauses enabled. -/
@[expose] def TraceRefinementCriterion.Valid (c : TraceRefinementCriterion) : Bool :=
  c.internalStutteringAllowed && c.realTimeOrderForNonoverlappingCalls &&
    c.intermediateOwnershipAccounted

theorem traceRefinementCriterion_holds : traceRefinementCriterion.Valid = true := by decide

/-- A near-miss criterion (real-time order dropped) is rejected by the same validity check. -/
def badTraceRefinementCriterion : TraceRefinementCriterion :=
  { traceRefinementCriterion with realTimeOrderForNonoverlappingCalls := false }

theorem badTraceRefinementCriterion_rejected :
    badTraceRefinementCriterion.Valid = false := by decide

/-- The specification of one refinement obligation: model-level abstract safety lemmas
(`proposition`), the open falsifiable implementation/history relation (`historyRelation`), the
trusted-base assumptions it uses, descriptive observable event tags, responsible layer and shared
trace-refinement configuration criterion. Both the safety lemmas and the implementation relation
remain obligations for the later cleanroom native layer; no discharge is claimed. -/
structure ObligationSpec where
  proposition : Prop
  historyRelation : Implementation -> Prop
  assumptions : List AssumptionId
  observableEvents : List ObservableEvent
  responsibleLayer : ResponsibleLayer
  criterion : TraceRefinementCriterion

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

/-- Register completeness enumerates declared constructors only and is not semantic evidence. -/
theorem obligationRegister_complete (o : ObligationId) : o ∈ obligationRegister := by
  cases o <;> decide

/-- Abstract model-level safety lemmas for each obligation (invariants and relations of the
abstract protocol models), preserved as lemmas rather than discharge evidence. The falsifiable
implementation/history obligation is `historyRelation` / `ImplementationRefines`. -/
def obligationProposition : ObligationId → Prop
  | .objectOwnership =>
      (∀ s : ObjState, ObjReachable s → ObjInv s) ∧
        (∀ c : ComposedOwnership, ComposedReachable c → ComposedInv c)
  | .atomicPublication =>
      (∀ t : SlotTable, SlotReachable t → SlotInv t) ∧
        (∀ s : SpscArmState, s.projectedWakeArmed = true →
          s.subscription = true ∧ s.queued = [])
  | .waiterProtocol =>
      (∀ s : WakeProtoState, WakeProtoReachable s → WakeProtoInv s) ∧
        (∀ s : WakeState, WakeReachable s → WakeInv s)
  | .boundedPrimitives =>
      (∀ q : QueueState, QueueReachable q → QueueInv q) ∧
        (∀ s : SemState, SemReachable s → SemInv s) ∧
        (∀ m : MutexState, MutexReachable m → MutexInv m)
  | .closeDrainVocabulary =>
      (∀ m : MailboxState, MailboxReachable m → MailboxInv m) ∧
        (∀ {m m' : MailboxState} {op : MailboxOp}, MailboxStep op m m' →
          ClosePhase.rank m.phase ≤ ClosePhase.rank m'.phase) ∧
        (∀ s : ResourceState, s.closed = true →
          (s.offer true).1 = s ∧ (s.offer true).2 = .refused .closed ∧
            s.take.1 = s ∧ s.take.2 = .refused .closed)
  | .callbackBoundary =>
      (∀ s : ThreadingState, ThreadReachable s → ThreadingInv s) ∧
        (∀ t : ThreadingState, t.holdingNativeLock = true →
          ¬ (∃ u, ThreadStep .allocate t u)) ∧
        (∀ t : ThreadingState, t.holdingNativeLock = true →
          ¬ (∃ u, ThreadStep .finalizingDrop t u)) ∧
        (∀ t : ThreadingState, t.holdingNativeLock = true →
          ¬ (∃ u, ThreadStep .resolveWake t u))
  | .ioCapabilitySeam =>
      (∀ s : IoSeamState, IoSeamReachable s → IoSeamInv s) ∧
        (∀ s : IoHandleState, IoReachable s → IoInv s)
  | .leanPolicyBoundary =>
      ∀ s : PolicyBoundaryState, PolicyBoundaryReachable s → PolicyBoundaryInv s

/-- Trusted-base assumptions used by each obligation. -/
@[expose] def obligationAssumptions : ObligationId → List AssumptionId
  | .objectOwnership =>
      [.leanRuntimeAbi, .leanRuntimeGc, .markMtPublicationDuty,
       .externalClassRegistrationDuty, .finalizerResidualDuty]
  | .atomicPublication =>
      [.c11AtomicOrdering, .c11AtomicLifetime, .compilerFfiLayout,
       .markMtPublicationDuty, .atomicReclamationDuty]
  | .waiterProtocol =>
      [.c11AtomicOrdering, .c11AtomicLifetime, .leanRuntimeAbi, .pthreadBackend]
  | .boundedPrimitives =>
      [.c11AtomicOrdering, .leanRuntimeAbi, .pthreadBackend]
  | .closeDrainVocabulary =>
      [.leanRuntimeAbi, .compilerFfiLayout, .finalizerResidualDuty]
  | .callbackBoundary =>
      [.leanRuntimeAbi, .leanRuntimeGc, .compilerFfiLayout,
       .externalClassRegistrationDuty, .pthreadBackend]
  | .ioCapabilitySeam =>
      [.leanRuntimeAbi, .compilerFfiLayout, .eventLoopTransportProfile,
       .finalizerResidualDuty]
  | .leanPolicyBoundary => [.leanRuntimeAbi, .compilerFfiLayout]

/-- Observable boundary events related by each obligation's trace-refinement relation. -/
@[expose] def obligationObservableEvents : ObligationId → List ObservableEvent
  | .objectOwnership =>
      [.concreteCall, .concreteReturn, .abstractStep, .ownershipTransfer, .internalStutter]
  | .atomicPublication =>
      [.concreteCall, .concreteReturn, .abstractStep, .ownershipTransfer]
  | .waiterProtocol =>
      [.concreteCall, .concreteReturn, .abstractStep, .resolution, .internalStutter]
  | .boundedPrimitives =>
      [.concreteCall, .concreteReturn, .abstractStep, .refusal]
  | .closeDrainVocabulary =>
      [.concreteCall, .concreteReturn, .abstractStep, .refusal, .resolution]
  | .callbackBoundary =>
      [.concreteCall, .concreteReturn, .abstractStep, .internalStutter]
  | .ioCapabilitySeam =>
      [.concreteCall, .concreteReturn, .abstractStep, .refusal, .resolution,
       .ownershipTransfer]
  | .leanPolicyBoundary =>
      [.concreteCall, .concreteReturn, .abstractStep, .policyDecision]

/-- Responsible layer for each obligation. -/
@[expose] def obligationResponsibleLayer : ObligationId → ResponsibleLayer
  | .objectOwnership => .nativeCore
  | .atomicPublication => .nativeCore
  | .waiterProtocol => .nativeCore
  | .boundedPrimitives => .nativeCore
  | .closeDrainVocabulary => .leanWrapper
  | .callbackBoundary => .nativeCore
  | .ioCapabilitySeam => .backendAdapter
  | .leanPolicyBoundary => .leanModel

/-- The specification record for each of the eight obligations, sharing the trace-refinement
criterion. -/
@[expose] def obligationSpec (o : ObligationId) : ObligationSpec :=
  { proposition := obligationProposition o
    historyRelation := fun impl => ImplementationRefines impl
    assumptions := obligationAssumptions o
    observableEvents := obligationObservableEvents o
    responsibleLayer := obligationResponsibleLayer o
    criterion := traceRefinementCriterion }

/-- The open obligation over an implementation and its admissible histories is the same
implementation-refinement relation across all eight specifications. -/
theorem obligationSpecs_share_history_relation (o : ObligationId) (impl : Implementation) :
    (obligationSpec o).historyRelation impl ↔ ImplementationRefines impl :=
  Iff.rfl

/-- The common relation is falsifiable: it accepts a good history while rejecting both the
wrong-recipient and reordered-nonoverlap histories. -/
theorem implementation_relation_falsifiable :
    (∃ (impl : Implementation) (h : ConcreteHistory),
      impl.admits h ∧ ∃ abs : AbstractExecution, HistoryAccepted h abs) ∧
      (∃ h : ConcreteHistory, ∀ abs : AbstractExecution, ¬ HistoryAccepted h abs) := by
  refine ⟨?_, ?_⟩
  · refine ⟨{ admits := fun x => x = historyGood }, historyGood, rfl,
      ⟨historyGoodAbstract, history_relation_accepts_good⟩⟩
  · exact ⟨historyWrongRecipient, history_rejects_wrong_recipient⟩

/-- Every obligation id has a specification record in the register. -/
theorem obligationSpecs_complete (o : ObligationId) :
    o ∈ obligationRegister ∧
      (obligationSpec o).assumptions = obligationAssumptions o ∧
      (obligationSpec o).observableEvents = obligationObservableEvents o ∧
      (obligationSpec o).criterion = traceRefinementCriterion := by
  cases o <;> exact ⟨by decide, rfl, rfl, rfl⟩

/-- Every obligation specification has a nonempty assumption list and nonempty observable-event
list. -/
theorem obligationSpecs_nonempty (o : ObligationId) :
    (obligationSpec o).assumptions ≠ [] ∧ (obligationSpec o).observableEvents ≠ [] := by
  cases o <;> decide

/-- All eight obligation specifications share the same trace-refinement criterion. -/
theorem obligationSpecs_share_criterion (o : ObligationId) :
    (obligationSpec o).criterion = traceRefinementCriterion := by
  cases o <;> rfl

/-- No refinement obligation is discharged by this abstract protocol model. This is a transparent
status marker, not semantic evidence. -/
@[expose] def obligationDischarged : ObligationId → Bool := fun _ => false

theorem no_obligation_discharged (o : ObligationId) :
    obligationDischarged o = false := rfl

/-- The registers are nonempty and carry the required trusted-base and obligation coverage:
12 assumptions in the split register and 8 obligations. -/
theorem register_sizes :
    assumptionRegister.length = 12 ∧ obligationRegister.length = 8 := by
  decide

theorem argument_credit_disposition_consistent :
    (∀ r a, argumentCreditAction r a = .createStored →
      r = .borrowedPublication ∧ a = .accepted) ∧
    (∀ r a, argumentCreditAction r a = .moveStored →
      r = .ownedPayloadPublication ∧ a = .accepted) ∧
    (∀ r a, argumentCreditAction r a = .moveToCaller → r = .takePayload) ∧
    (∀ r a, argumentCreditAction r a = .consumeCredit → r = .discardPayload) ∧
    (∀ r a, argumentCreditAction r a = .returnForSlotPublication →
      r = .refusedOwnedPayload ∨ (r = .ownedPayloadPublication ∧ a = .refused)) ∧
    (∀ r a, argumentCreditAction r a = .dropAfterUnlock →
      r = .refusedOwnedWaiterDescriptor) ∧
    (∀ r a, preMarkPolicy r a = .forbidden →
      r = .refusedOwnedWaiterDescriptor ∧ a = .refused) := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
    intro r a <;> cases r <;> cases a <;>
    simp [argumentCreditAction, preMarkPolicy]

theorem channel_refused_entry_never_authorizes_take {s : ChannelState}
    {pid : PayloadId} {wid : WaiterId} (hno : ¬ s.RunnableAttempt wid) :
    ∀ t, ¬ ChannelStep (.takePayload pid wid) s t := by
  intro t h
  exact hno (channel_take_requires_runnable_attempt h)

theorem wake_proto_bulk_matches_entry_guards {dws : List DetachedWaiter}
    {outcome : ResolutionOutcome} :
    ∀ dw ∈ resolveDetachedEntries dws outcome,
      ∃ dw0 ∈ dws,
        (dw0.resolution.isNone = true ∧ dw0.retired = false ∧
          dw.resolution = some outcome) ∨
        (dw = dw0 ∧ (dw0.resolution.isSome = true ∨ dw0.retired = true)) := by
  intro dw hdw
  unfold resolveDetachedEntries at hdw
  simp only [List.mem_map] at hdw
  rcases hdw with ⟨dw0, hdw0, rfl⟩
  refine ⟨dw0, hdw0, ?_⟩
  by_cases h : dw0.resolution.isNone ∧ dw0.retired = false
  · left
    simp [h]
  · right
    rw [if_neg h]
    refine ⟨rfl, ?_⟩
    by_cases hn : dw0.resolution.isNone
    · have hrt : dw0.retired = true := by
        cases hb : dw0.retired <;> simp_all
      exact Or.inr hrt
    · have hs : dw0.resolution.isSome = true := by
        cases hres : dw0.resolution <;> simp_all
      exact Or.inl hs

/-- Keyed domain projection of a call signature: ownership pairs, waiter observations, close,
callback effect, I/O request, policy attribution and call-effect evidence all read from the same
matched call. `effects` projects every effect with its call and actor identity for every
obligation; `callback` and the `policy` tuple retain the effect list for the callback and policy
domains. -/
structure DomainProjection where
  ownership : List (PayloadId × CreditId × OwnerId) := []
  waiters : List (CallId × ObligationOp × OwnerId × CallResult) := []
  close : List (CallId × ObligationOp) := []
  callback : List (CallId × OwnerId × HistoryEffect) := []
  io : List (RequestId × CallId) := []
  policy : List (CallId × OwnerId × CallResult × List HistoryEffect) := []
  effects : List (CallId × OwnerId × HistoryEffect) := []
deriving DecidableEq, Repr

def callEffects (s : CallSignature) : List (CallId × OwnerId × HistoryEffect) :=
  s.effects.map (fun e => (s.id, s.actor, e))

def callProjection (o : ObligationId) (s : CallSignature) : DomainProjection :=
  let effects := callEffects s
  match o with
  | .objectOwnership =>
      match s.op with
      | .send p c r => { effects := effects, ownership := [(p, c, r)] }
      | .take p c r => { effects := effects, ownership := [(p, c, r)] }
      | _ => { effects := effects }
  | .atomicPublication =>
      match s.op with
      | .send p c _ => { effects := effects, ownership := [(p, c, s.actor)] }
      | _ => { effects := effects }
  | .waiterProtocol =>
      { effects := effects, waiters := [(s.id, s.op, s.recipient, s.result)] }
  | .boundedPrimitives =>
      { effects := effects,
        ownership := match s.op with | .send p c r => [(p, c, r)] | _ => [] }
  | .closeDrainVocabulary =>
      { effects := effects, close := [(s.id, s.op)] }
  | .callbackBoundary =>
      { effects := effects, callback := s.effects.map (fun e => (s.id, s.actor, e)) }
  | .ioCapabilitySeam =>
      match s.op with
      | .submit k => { effects := effects, io := [(k, s.id)] }
      | .complete k => { effects := effects, io := [(k, s.id)] }
      | _ => { effects := effects }
  | .leanPolicyBoundary =>
      { effects := effects, policy := [(s.id, s.actor, s.result, s.effects)] }

def HistoryProjections (h : ConcreteHistory) (abs : AbstractExecution) : Prop :=
  ∀ o : ObligationId,
    (h.calls.map (fun c => callProjection o c.signature)).Perm
      (abs.calls.map (fun a => callProjection o a.signature))

theorem history_accepted_projects_domains {h : ConcreteHistory} {abs : AbstractExecution}
    (hacc : HistoryAccepted h abs) : HistoryProjections h abs := by
  rcases hacc with ⟨_, _, hmatch⟩
  intro o
  have hp := hmatch.calls_perm.map (fun s => callProjection o s)
  simpa [List.map_map, Function.comp_def] using hp

/-- Accepted history carrying lock-scope, allocation, callback and policy-decision call effects,
each with its actor attribution. -/
def historyEffectEvidence : ConcreteHistory :=
  { calls :=
      [ { id := CallId.mk 0, op := .effect (.lockScope (OwnerId.mk 2)),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 0, returnedAt := 1,
          result := .accepted, effects := [.lockScope (OwnerId.mk 2)], transfers := [] },
        { id := CallId.mk 1, op := .effect (.allocated (OwnerId.mk 1)),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, invokedAt := 2, returnedAt := 3,
          result := .accepted, effects := [.allocated (OwnerId.mk 1)], transfers := [] },
        { id := CallId.mk 2, op := .effect (.callbackInvoked (OwnerId.mk 3)),
          actor := OwnerId.mk 3, recipient := OwnerId.mk 3, invokedAt := 4, returnedAt := 5,
          result := .accepted, effects := [.callbackInvoked (OwnerId.mk 3)], transfers := [] },
        { id := CallId.mk 3, op := .effect (.policyDecided (OwnerId.mk 4)),
          actor := OwnerId.mk 4, recipient := OwnerId.mk 4, invokedAt := 6, returnedAt := 7,
          result := .accepted, effects := [.policyDecided (OwnerId.mk 4)], transfers := [] } ] }

def historyEffectEvidenceAbstract : AbstractExecution :=
  { calls :=
      [ { id := CallId.mk 0, op := .effect (.lockScope (OwnerId.mk 2)),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, result := .accepted,
          effects := [.lockScope (OwnerId.mk 2)], transfers := [], linAt := 1 },
        { id := CallId.mk 1, op := .effect (.allocated (OwnerId.mk 1)),
          actor := OwnerId.mk 1, recipient := OwnerId.mk 1, result := .accepted,
          effects := [.allocated (OwnerId.mk 1)], transfers := [], linAt := 3 },
        { id := CallId.mk 2, op := .effect (.callbackInvoked (OwnerId.mk 3)),
          actor := OwnerId.mk 3, recipient := OwnerId.mk 3, result := .accepted,
          effects := [.callbackInvoked (OwnerId.mk 3)], transfers := [], linAt := 5 },
        { id := CallId.mk 3, op := .effect (.policyDecided (OwnerId.mk 4)),
          actor := OwnerId.mk 4, recipient := OwnerId.mk 4, result := .accepted,
          effects := [.policyDecided (OwnerId.mk 4)], transfers := [], linAt := 7 } ] }

def historyEffectEvidenceExpected : List (CallId × OwnerId × HistoryEffect) :=
  [ (CallId.mk 0, OwnerId.mk 1, .lockScope (OwnerId.mk 2)),
    (CallId.mk 1, OwnerId.mk 1, .allocated (OwnerId.mk 1)),
    (CallId.mk 2, OwnerId.mk 3, .callbackInvoked (OwnerId.mk 3)),
    (CallId.mk 3, OwnerId.mk 4, .policyDecided (OwnerId.mk 4)) ]

def historyEffectEvidencePolicyExpected :
    List (CallId × OwnerId × CallResult × List HistoryEffect) :=
  [ (CallId.mk 0, OwnerId.mk 1, .accepted, [.lockScope (OwnerId.mk 2)]),
    (CallId.mk 1, OwnerId.mk 1, .accepted, [.allocated (OwnerId.mk 1)]),
    (CallId.mk 2, OwnerId.mk 3, .accepted, [.callbackInvoked (OwnerId.mk 3)]),
    (CallId.mk 3, OwnerId.mk 4, .accepted, [.policyDecided (OwnerId.mk 4)]) ]

private theorem history_effect_evidence_legal :
    AbstractLegal historyEffectEvidenceAbstract := by
  let a0 : AbstractCall :=
    { id := CallId.mk 0, op := .effect (.lockScope (OwnerId.mk 2)),
      actor := OwnerId.mk 1, recipient := OwnerId.mk 1, result := .accepted,
      effects := [.lockScope (OwnerId.mk 2)], transfers := [], linAt := 1 }
  let a1 : AbstractCall :=
    { id := CallId.mk 1, op := .effect (.allocated (OwnerId.mk 1)),
      actor := OwnerId.mk 1, recipient := OwnerId.mk 1, result := .accepted,
      effects := [.allocated (OwnerId.mk 1)], transfers := [], linAt := 3 }
  let a2 : AbstractCall :=
    { id := CallId.mk 2, op := .effect (.callbackInvoked (OwnerId.mk 3)),
      actor := OwnerId.mk 3, recipient := OwnerId.mk 3, result := .accepted,
      effects := [.callbackInvoked (OwnerId.mk 3)], transfers := [], linAt := 5 }
  let a3 : AbstractCall :=
    { id := CallId.mk 3, op := .effect (.policyDecided (OwnerId.mk 4)),
      actor := OwnerId.mk 4, recipient := OwnerId.mk 4, result := .accepted,
      effects := [.policyDecided (OwnerId.mk 4)], transfers := [], linAt := 7 }
  have h0 : HistoryStep a0 historyInitial historyInitial :=
    HistoryStep.effect (s := historyInitial) (e := .lockScope (OwnerId.mk 2))
      rfl rfl rfl rfl
  have h1 : HistoryStep a1 historyInitial historyInitial :=
    HistoryStep.effect (s := historyInitial) (e := .allocated (OwnerId.mk 1))
      rfl rfl rfl rfl
  have h2 : HistoryStep a2 historyInitial historyInitial :=
    HistoryStep.effect (s := historyInitial) (e := .callbackInvoked (OwnerId.mk 3))
      rfl rfl rfl rfl
  have h3 : HistoryStep a3 historyInitial historyInitial :=
    HistoryStep.effect (s := historyInitial) (e := .policyDecided (OwnerId.mk 4))
      rfl rfl rfl rfl
  have htrace : AbstractTrace historyInitial [a0, a1, a2, a3] historyInitial :=
    AbstractTrace.cons h0 (AbstractTrace.cons h1
      (AbstractTrace.cons h2 (AbstractTrace.cons h3 (AbstractTrace.nil historyInitial))))
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact ⟨historyInitial, by
      simpa [historyEffectEvidenceAbstract, a0, a1, a2, a3] using htrace⟩
  · decide
  · decide
  · intro comp hc; simp [historyEffectEvidenceAbstract] at hc
  · decide
  · intro comp hc; simp [historyEffectEvidenceAbstract] at hc
  · intro comp hc; simp [historyEffectEvidenceAbstract] at hc

private theorem history_effect_evidence_matches :
    HistoryMatches historyEffectEvidence historyEffectEvidenceAbstract := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

/-- A concrete and abstract accepted history carrying all four effect kinds (`lockScope`,
`allocated`, `callbackInvoked`, `policyDecided`) through matched calls, with the callback/effect and
policy projections retaining every effect and its actor attribution from the same accepted
execution. -/
theorem history_effect_evidence_witness :
    (∃ abs, HistoryAccepted historyEffectEvidence abs) ∧
      (historyEffectEvidence.calls.flatMap
        (fun c => (callProjection .callbackBoundary c.signature).effects)) =
          historyEffectEvidenceExpected ∧
      (historyEffectEvidenceAbstract.calls.flatMap
        (fun a => (callProjection .callbackBoundary a.signature).effects)) =
          historyEffectEvidenceExpected ∧
      (historyEffectEvidence.calls.flatMap
        (fun c => (callProjection .callbackBoundary c.signature).callback)) =
          historyEffectEvidenceExpected ∧
      (historyEffectEvidenceAbstract.calls.flatMap
        (fun a => (callProjection .leanPolicyBoundary a.signature).effects)) =
          historyEffectEvidenceExpected ∧
      (historyEffectEvidence.calls.flatMap
        (fun c => (callProjection .leanPolicyBoundary c.signature).policy)) =
          historyEffectEvidencePolicyExpected := by
  refine ⟨⟨historyEffectEvidenceAbstract, by decide, history_effect_evidence_legal,
    history_effect_evidence_matches⟩, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

end LeanIn.Model.RuntimeContract

end

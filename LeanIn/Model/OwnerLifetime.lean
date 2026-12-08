module

public import Std


public section
/-!
# The native owner record, and its teardown

The C3 native owner record's protocol as a finite transition system: registration, owner bind,
admission and release of ticketed uses, the seal that stops new admission, the drain predicate that
excludes exactly the record's own credit, retryable partial teardown, loop retirement, the callback
gate on registry removal, the record-credit release, and storage free.

## The property

**Reachable states keep their credit books and their retirement book**: live use and callback tokens
are distinct and none is also spent, the record holds at most its own single credit, and a record
that has released that credit holds none. That is `reachable_invariant`.

## What the transitions encode

The guards are part of the model, not restated as separate promises. An admitted use needs an open,
unsealed, bound record; a callback token can be acquired only before sealing and released until loop
retirement; the drain predicate is exactly `uses.count + recordCredit = recordCredit`, so only
admitted uses other than the record's own credit hold it back. A retryable partial teardown reopens
the record and withdraws the seal of an attempt that released nothing, without debiting any credit,
so the reopened record admits a new use; this is the native partial-teardown path, which keeps the
loop and storage for a retry. It is distinct from the post-loop path: a record that reaches loop
retirement with a residual callback token stays sealed and is retained fail-closed, with no removal
transition and no retry, and that is not a liveness promise.

## A modelling rule that is not a C guard

The model refuses a callback release after loop retirement (`.cbRelease` has no transition once the
phase is `.loopGone`). That refusal is an abstract rule of this protocol model, not a guard in the C
source; the concrete argument that no late callback can arrive rests on successful native loop-close
semantics and is a refinement obligation, not something this module proves.

## What this is not

This models the protocol. It does not claim that the C registry, owner record or its counters
implement it, and its `Nat` credit ledger says nothing about concrete counter width, overflow or the
C runtime's own reference counting.
-/

namespace LeanIn.Model.OwnerLifetime

/-- Ghost credit ledger: live token identities, spent token identities, and the
live count derived from `live`. A token is either live or spent, never both. -/
structure Credit where
  live : List Nat
  spent : List Nat
deriving DecidableEq, Repr

namespace Credit

/-- No live and no spent tokens. -/
def empty : Credit := ⟨[], []⟩

/-- The number of live tokens. -/
def count (c : Credit) : Nat := c.live.length

/-- Record a newly acquired token. -/
def retain (c : Credit) (id : Nat) : Credit := ⟨id :: c.live, c.spent⟩

/-- Spend a live token. -/
def drop (c : Credit) (id : Nat) : Credit := ⟨c.live.erase id, id :: c.spent⟩

/-- The ledger discipline: live tokens are distinct and no token is both live
and spent. -/
def Sound (c : Credit) : Prop := c.live.Nodup ∧ ∀ x, x ∈ c.live → x ∉ c.spent

theorem sound_empty : empty.Sound := by
  refine ⟨List.nodup_nil, ?_⟩
  intro x hx
  exact absurd hx (List.not_mem_nil)

theorem sound_retain {c : Credit} {id : Nat} (h : c.Sound)
    (freshLive : id ∉ c.live) (freshSpent : id ∉ c.spent) : (c.retain id).Sound := by
  refine ⟨?_, ?_⟩
  · exact List.nodup_cons.mpr ⟨freshLive, h.1⟩
  · intro x hx
    rcases List.mem_cons.mp hx with rfl | hx
    · exact freshSpent
    · exact h.2 x hx

theorem sound_drop {c : Credit} {id : Nat} (h : c.Sound) : (c.drop id).Sound := by
  have notMem : ∀ (l : List Nat) (a : Nat), l.Nodup → a ∉ l.erase a := by
    intro l
    induction l with
    | nil =>
      intro a _
      simp
    | cons b tail ih =>
      intro a hnodup
      by_cases hba : (b == a) = true
      · have hb : b = a := LawfulBEq.eq_of_beq hba
        subst hb
        rw [List.erase_cons_head]
        intro hmem
        exact (List.nodup_cons.mp hnodup).1 hmem
      · rw [List.erase_cons_tail hba]
        have hb_ne : b ≠ a := by
          intro h_eq
          exact hba (beq_iff_eq.mpr h_eq)
        intro hmem
        rcases List.mem_cons.mp hmem with h' | h'
        · exact hb_ne h'.symm
        · exact ih a (List.nodup_cons.mp hnodup).2 h'
  refine ⟨?_, ?_⟩
  · exact List.Nodup.erase id h.1
  · intro x hx
    have hx' := List.mem_of_mem_erase hx
    have hne : x ≠ id := by
      intro hxid
      exact notMem c.live id h.1 (hxid ▸ hx)
    intro hs
    rcases List.mem_cons.mp hs with rfl | hs
    · exact hne rfl
    · exact h.2 x hx' hs

theorem count_pos {c : Credit} {id : Nat} (held : id ∈ c.live) : 0 < c.count :=
  List.length_pos_iff_exists_mem.mpr ⟨id, held⟩

theorem count_drop_add_one {c : Credit} {id : Nat} (held : id ∈ c.live) :
    (c.drop id).count + 1 = c.count := by
  have lengthErase : ∀ (l : List Nat) (a : Nat), a ∈ l → (l.erase a).length + 1 = l.length := by
    intro l
    induction l with
    | nil =>
      intro a hmem
      cases hmem
    | cons b tail ih =>
      intro a hmem
      by_cases hba : (b == a) = true
      · have hb : b = a := LawfulBEq.eq_of_beq hba
        subst hb
        rw [List.erase_cons_head]
        rfl
      · rw [List.erase_cons_tail hba]
        have hb_ne : b ≠ a := by
          intro h_eq
          exact hba (beq_iff_eq.mpr h_eq)
        have hmem' : a ∈ tail := by
          rcases List.mem_cons.mp hmem with h' | h'
          · exact absurd h'.symm hb_ne
          · exact h'
        rw [List.length_cons, List.length_cons]
        rw [ih a hmem']
  show (c.live.erase id).length + 1 = c.live.length
  exact lengthErase c.live id held

end Credit

/-- The owner record's teardown phase. -/
inductive Phase where
  /-- Allocated, not yet registered. -/
  | fresh
  /-- Registered and admitting calls until sealed. -/
  | open_
  /-- Sealed and drained. -/
  | drained
  /-- The native loop retired. -/
  | loopGone
  /-- The registry entry is removed. -/
  | removed
  /-- The record's own credit is released. -/
  | released
  /-- The storage is freed. -/
  | freed
deriving DecidableEq, Repr

/-- Observations of the native owner record. -/
structure State where
  /-- Teardown phase. -/
  phase : Phase
  /-- Whether the record was sealed, which stops new admission. -/
  sealed : Bool
  /-- The published owner, if the record was bound. -/
  owner : Option Nat
  /-- The record's own credit, present once bound. -/
  recordCredit : Nat
  /-- Record credits already released. -/
  recordDrops : Nat
  /-- Live and spent admitted uses. -/
  uses : Credit
  /-- Live and spent callback tokens. -/
  callbacks : Credit
deriving DecidableEq, Repr

/-- The state before the record is allocated. -/
def init : State where
  phase := .fresh
  sealed := false
  owner := none
  recordCredit := 0
  recordDrops := 0
  uses := .empty
  callbacks := .empty

/-- Total admitted-use credits, including the record's own credit. -/
abbrev State.totalUses (s : State) : Nat := s.uses.count + s.recordCredit

/-- The drain predicate: only credits beyond the record's own credit block it. -/
abbrev State.drainReady (s : State) : Prop := s.totalUses = s.recordCredit

/-- Actions of the owner-record protocol. -/
inductive Op where
  | register
  | bind (owner : Nat) (wins : Bool) (publishes : Bool)
  | acquire (id : Nat)
  | release (id : Nat)
  | cbAcquire (id : Nat)
  | cbRelease (id : Nat)
  | seal (actor : Nat)
  | drain
  | retry
  | loopGone
  | remove
  | releaseRecord
  | freeStorage
deriving DecidableEq, Repr

/-- The owner-record transitions. A bind publishes the owner and takes the
record's own credit; admission needs an open, unsealed, bound record; sealing
needs the owner to be absent or the requesting actor's; the drain predicate
excludes exactly the record's credit; retry reopens a drained record, withdraws
the seal of an attempt that released nothing and debits nothing, so the record
admits new uses again; removal needs loop retirement, a drained record and no
live callback;
the record credit is released only after removal and free only after release.
A callback release has no transition once the loop is retired. -/
inductive Step : Op → State → State → Prop where
  | register {s : State} (fresh : s.phase = .fresh) :
      Step .register s { s with phase := .open_ }
  | bind {s : State} {owner : Nat} {wins publishes : Bool}
      (phase : s.phase = .open_) (unsealed : s.sealed = false)
      (unbound : s.owner = none) (won : wins = true) (published : publishes = true) :
      Step (.bind owner wins publishes) s { s with owner := some owner, recordCredit := 1 }
  | acquire {s : State} {id : Nat}
      (phase : s.phase = .open_) (unsealed : s.sealed = false)
      (bound : ∃ o, s.owner = some o)
      (freshLive : id ∉ s.uses.live) (freshSpent : id ∉ s.uses.spent) :
      Step (.acquire id) s { s with uses := s.uses.retain id }
  | release {s : State} {id : Nat} (held : id ∈ s.uses.live) :
      Step (.release id) s { s with uses := s.uses.drop id }
  | cbAcquire {s : State} {id : Nat}
      (phase : s.phase = .open_) (unsealed : s.sealed = false)
      (freshLive : id ∉ s.callbacks.live) (freshSpent : id ∉ s.callbacks.spent) :
      Step (.cbAcquire id) s { s with callbacks := s.callbacks.retain id }
  | cbRelease {s : State} {id : Nat}
      (held : id ∈ s.callbacks.live) (retired : s.phase ≠ .loopGone) :
      Step (.cbRelease id) s { s with callbacks := s.callbacks.drop id }
  | seal {s : State} {actor : Nat}
      (phase : s.phase = .open_) (unsealed : s.sealed = false)
      (allowed : s.owner = none ∨ s.owner = some actor) :
      Step (.seal actor) s { s with sealed := true }
  | drain {s : State}
      (phase : s.phase = .open_) (sealed : s.sealed = true) (ready : s.drainReady) :
      Step .drain s { s with phase := .drained }
  | retry {s : State} (drained : s.phase = .drained) :
      Step .retry s { s with phase := .open_, sealed := false }
  | loopGone {s : State} (drained : s.phase = .drained) :
      Step .loopGone s { s with phase := .loopGone }
  | remove {s : State}
      (retired : s.phase = .loopGone) (ready : s.drainReady) (quiet : s.callbacks.count = 0) :
      Step .remove s { s with phase := .removed }
  | releaseRecord {s : State} (removed : s.phase = .removed) :
      Step .releaseRecord s
        { s with phase := .released, recordCredit := 0, recordDrops := s.recordDrops + s.recordCredit }
  | freeStorage {s : State} (released : s.phase = .released) :
      Step .freeStorage s { s with phase := .freed }

/-- A finite sequence of protocol transitions. -/
inductive Trace (step : Op → State → State → Prop) : State → List Op → State → Prop where
  | nil (s : State) : Trace step s [] s
  | cons {op : Op} {s t : State} {ops : List Op} {u : State}
      (h : step op s t) (rest : Trace step t ops u) : Trace step s (op :: ops) u

/-- The credit and retirement bookkeeping every reachable state satisfies. -/
structure Inv (s : State) : Prop where
  uses : s.uses.Sound
  callbacks : s.callbacks.Sound
  recordCredit_le_one : s.recordCredit ≤ 1
  released_no_credit : s.phase = .released ∨ s.phase = .freed → s.recordCredit = 0

theorem init_inv : Inv init := by
  refine ⟨Credit.sound_empty, Credit.sound_empty, ?_, ?_⟩
  · exact Nat.zero_le 1
  · intro h; exact absurd h (by decide)

theorem step_preserves_inv {op : Op} {s t : State} (st : Step op s t) (inv : Inv s) :
    Inv t := by
  cases st with
  | register fresh =>
      refine ⟨inv.uses, inv.callbacks, inv.recordCredit_le_one, ?_⟩
      intro h; rcases h with h | h <;> cases h
  | bind phase unsealed unbound won published =>
      refine ⟨inv.uses, inv.callbacks, ?_, ?_⟩
      · show (1 : Nat) ≤ 1
        exact Nat.le_refl 1
      · intro h
        rcases h with h | h
        · have h' : s.phase = .released := h
          rw [phase] at h'
          cases h'
        · have h' : s.phase = .freed := h
          rw [phase] at h'
          cases h'
  | acquire phase unsealed bound freshLive freshSpent =>
      exact ⟨Credit.sound_retain inv.uses freshLive freshSpent, inv.callbacks,
        inv.recordCredit_le_one, inv.released_no_credit⟩
  | release held =>
      exact ⟨Credit.sound_drop inv.uses, inv.callbacks,
        inv.recordCredit_le_one, inv.released_no_credit⟩
  | cbAcquire phase unsealed freshLive freshSpent =>
      exact ⟨inv.uses, Credit.sound_retain inv.callbacks freshLive freshSpent,
        inv.recordCredit_le_one, inv.released_no_credit⟩
  | cbRelease held retired =>
      exact ⟨inv.uses, Credit.sound_drop inv.callbacks,
        inv.recordCredit_le_one, inv.released_no_credit⟩
  | «seal» phase unsealed allowed =>
      exact ⟨inv.uses, inv.callbacks, inv.recordCredit_le_one, inv.released_no_credit⟩
  | drain phase sealed ready =>
      refine ⟨inv.uses, inv.callbacks, inv.recordCredit_le_one, ?_⟩
      intro h; rcases h with h | h <;> cases h
  | retry drained =>
      refine ⟨inv.uses, inv.callbacks, inv.recordCredit_le_one, ?_⟩
      intro h; rcases h with h | h <;> cases h
  | loopGone drained =>
      refine ⟨inv.uses, inv.callbacks, inv.recordCredit_le_one, ?_⟩
      intro h; rcases h with h | h <;> cases h
  | remove retired ready quiet =>
      refine ⟨inv.uses, inv.callbacks, inv.recordCredit_le_one, ?_⟩
      intro h; rcases h with h | h <;> cases h
  | releaseRecord removed =>
      refine ⟨inv.uses, inv.callbacks, ?_, ?_⟩
      · show (0 : Nat) ≤ 1
        exact Nat.zero_le 1
      · intro _; rfl
  | freeStorage released =>
      refine ⟨inv.uses, inv.callbacks, inv.recordCredit_le_one, ?_⟩
      intro _
      exact inv.released_no_credit (Or.inl released)

theorem trace_invariant {s : State} {ops : List Op} {t : State}
    (tr : Trace Step s ops t) (inv : Inv s) : Inv t := by
  induction tr with
  | nil => exact inv
  | cons h _ ih => exact ih (step_preserves_inv h inv)

theorem reachable_invariant {ops : List Op} {s : State}
    (tr : Trace Step init ops s) : Inv s :=
  trace_invariant tr init_inv

theorem bound_entry_refuses_off_owner_seal {actor owner : Nat} {s t u : State}
    (bound : Step (.bind owner true true) s t)
    (unbound : s.owner = none) (different : actor ≠ owner) :
    ¬ Step (.seal actor) t u := by
  intro st
  cases bound with
  | bind _ _ _ _ _ =>
    cases st with
    | «seal» _ _ allowed =>
      rcases allowed with h | h
      · cases h
      · exact different (Option.some.inj h).symm

theorem sealed_entry_refuses_later_publication {actor other : Nat} {s t u : State}
    (sealed : Step (.seal actor) s t) :
    ¬ Step (.bind other true true) t u := by
  intro st
  cases sealed with
  | «seal» _ _ _ =>
    cases st with
    | bind _ unsealed _ _ _ => cases unsealed

theorem admitted_use_blocks_drain {s t : State} {id : Nat}
    (inv : Inv s) (held : id ∈ s.uses.live) : ¬ Step .drain s t := by
  intro st
  cases st with
  | drain _ _ ready =>
    have hpos := Credit.count_pos held
    have hready : s.uses.count + s.recordCredit = s.recordCredit := ready
    have hlt : s.recordCredit < s.uses.count + s.recordCredit :=
      Nat.lt_add_of_pos_left hpos
    rw [hready] at hlt
    exact Nat.lt_irrefl _ hlt

theorem drain_excludes_exact_record_credit (s : State) :
    s.drainReady ↔ s.uses.count + s.recordCredit = s.recordCredit :=
  Iff.rfl

/-- A retryable partial teardown reopens the record and withdraws its seal,
preserving the record's own credit and its admitted uses. -/
theorem retryable_partial_teardown_reopens_without_debit {s t : State}
    (retry : Step .retry s t) :
    s.phase = .drained ∧ t.phase = .open_ ∧
      t.recordCredit = s.recordCredit ∧ t.uses = s.uses := by
  cases retry with
  | retry drained => exact ⟨drained, rfl, rfl, rfl⟩

/-- The seal a partial teardown withdraws: retry clears `sealed` and preserves
the record credit, admitted uses, callback tokens and released-credit count. -/
theorem retry_clears_seal_and_preserves_credits {s t : State}
    (retry : Step .retry s t) :
    s.phase = .drained ∧ t.phase = .open_ ∧ t.sealed = false ∧
      t.recordCredit = s.recordCredit ∧ t.uses = s.uses ∧
      t.callbacks = s.callbacks ∧ t.recordDrops = s.recordDrops := by
  cases retry with
  | retry drained => exact ⟨drained, rfl, rfl, rfl, rfl, rfl, rfl⟩

/-- A transition-built partial teardown: register, bind, seal, drain, retry,
then a new admitted use from the reopened record, which shows the retry
withdrew the seal rather than retaining the record fail-closed. -/
theorem retry_reopens_admission_witness :
    ∃ s : State,
      Trace Step init
        [.register, .bind 7 true true, .seal 7, .drain, .retry, .acquire 41] s ∧
      41 ∈ s.uses.live ∧ s.sealed = false := by
  let r1 : State := { init with phase := .open_ }
  let b2 : State := { r1 with owner := some 7, recordCredit := 1 }
  let s3 : State := { b2 with sealed := true }
  let d4 : State := { s3 with phase := .drained }
  let o5 : State := { d4 with phase := .open_, sealed := false }
  let a6 : State := { o5 with uses := o5.uses.retain 41 }
  refine ⟨a6, ?_, by decide, by decide⟩
  exact Trace.cons (Step.register rfl)
    (Trace.cons (Step.bind rfl rfl rfl rfl rfl)
    (Trace.cons (Step.seal rfl rfl (Or.inr rfl))
    (Trace.cons (Step.drain rfl rfl (by decide))
    (Trace.cons (Step.retry rfl)
    (Trace.cons (Step.acquire rfl rfl ⟨7, rfl⟩ (by decide) (by decide)) (Trace.nil a6))))))

theorem removal_requires_loop_retirement_and_quiescence {s t : State}
    (remove : Step .remove s t) :
    s.phase = .loopGone ∧ s.drainReady ∧ s.callbacks.count = 0 := by
  cases remove with
  | remove retired ready quiet => exact ⟨retired, ready, quiet⟩

theorem live_callback_blocks_removal {s t : State} {id : Nat}
    (inv : Inv s) (held : id ∈ s.callbacks.live) : ¬ Step .remove s t := by
  intro st
  cases st with
  | remove _ _ quiet =>
    have hpos := Credit.count_pos held
    exact (Nat.pos_iff_ne_zero.mp hpos) quiet

theorem model_callback_release_refused_after_loop_retirement {s t : State} {id : Nat}
    (retired : s.phase = .loopGone) : ¬ Step (.cbRelease id) s t := by
  intro st
  cases st with
  | cbRelease _ notRetired => exact notRetired retired

theorem use_release_decrements_one {s : State} {id : Nat}
    (inv : Inv s) (held : id ∈ s.uses.live) :
    0 < s.uses.count ∧ (s.uses.drop id).count + 1 = s.uses.count :=
  ⟨Credit.count_pos held, Credit.count_drop_add_one held⟩

theorem callback_release_decrements_one {s : State} {id : Nat}
    (inv : Inv s) (held : id ∈ s.callbacks.live) :
    0 < s.callbacks.count ∧ (s.callbacks.drop id).count + 1 = s.callbacks.count :=
  ⟨Credit.count_pos held, Credit.count_drop_add_one held⟩

theorem record_credit_release_follows_removal {s t : State}
    (inv : Inv s) (release : Step .releaseRecord s t) :
    s.phase = .removed ∧ t.recordCredit = 0 ∧
      t.recordDrops = s.recordDrops + s.recordCredit := by
  cases release with
  | releaseRecord removed => exact ⟨removed, rfl, rfl⟩

theorem released_record_credit_cannot_be_released_twice {ops : List Op}
    {s t u : State} (tr : Trace Step s ops t)
    (done : t.phase = .released ∨ t.phase = .freed) :
    ¬ Step .releaseRecord t u := by
  intro st
  cases st with
  | releaseRecord removed =>
    rcases done with h | h
    · rw [removed] at h; exact absurd h (by decide)
    · rw [removed] at h; exact absurd h (by decide)

theorem admitted_call_then_free :
    ∃ finalState : State,
      Trace Step init
        [.register, .bind 7 true true, .acquire 41, .seal 7, .release 41,
         .drain, .loopGone, .remove, .releaseRecord, .freeStorage]
        finalState ∧ finalState.phase = .freed := by
  let r1 : State := { init with phase := .open_ }
  let b2 : State := { r1 with owner := some 7, recordCredit := 1 }
  let a3 : State := { b2 with uses := b2.uses.retain 41 }
  let s4 : State := { a3 with sealed := true }
  let u5 : State := { s4 with uses := s4.uses.drop 41 }
  let d6 : State := { u5 with phase := .drained }
  let l7 : State := { d6 with phase := .loopGone }
  let m8 : State := { l7 with phase := .removed }
  let rel9 : State :=
    { m8 with phase := .released, recordCredit := 0, recordDrops := m8.recordDrops + m8.recordCredit }
  let f10 : State := { rel9 with phase := .freed }
  refine ⟨f10, ?_, by decide⟩
  exact Trace.cons (Step.register rfl)
    (Trace.cons (Step.bind rfl rfl rfl rfl rfl)
    (Trace.cons (Step.acquire rfl rfl ⟨7, rfl⟩ (by decide) (by decide))
    (Trace.cons (Step.seal rfl rfl (Or.inr rfl))
    (Trace.cons (Step.release (by decide))
    (Trace.cons (Step.drain rfl rfl (by decide))
    (Trace.cons (Step.loopGone rfl)
    (Trace.cons (Step.remove rfl (by decide) (by decide))
    (Trace.cons (Step.releaseRecord rfl)
    (Trace.cons (Step.freeStorage rfl) (Trace.nil f10))))))))))

theorem residual_callback_after_loop_is_fail_closed :
    ∃ s : State,
      Trace Step init [.register, .cbAcquire 41, .seal 9, .drain, .loopGone] s ∧
        41 ∈ s.callbacks.live ∧
        ∀ t : State, ¬ Step .remove s t := by
  let r1 : State := { init with phase := .open_ }
  let c2 : State := { r1 with callbacks := r1.callbacks.retain 41 }
  let s3 : State := { c2 with sealed := true }
  let d4 : State := { s3 with phase := .drained }
  let l5 : State := { d4 with phase := .loopGone }
  refine ⟨l5, ?_, by decide, ?_⟩
  · exact Trace.cons (Step.register rfl)
      (Trace.cons (Step.cbAcquire rfl rfl (by decide) (by decide))
      (Trace.cons (Step.seal rfl rfl (Or.inl rfl))
      (Trace.cons (Step.drain rfl rfl (by decide))
      (Trace.cons (Step.loopGone rfl) (Trace.nil l5)))))
  · intro t h
    cases h with
    | remove retired ready quiet => exact absurd quiet (by decide)

theorem unbound_free_without_publication :
    ∃ finalState : State,
      Trace Step init
        [.register, .seal 9, .drain, .loopGone, .remove, .releaseRecord, .freeStorage]
        finalState ∧ finalState.owner = none ∧ finalState.recordDrops = 0 ∧
          finalState.phase = .freed := by
  let r1 : State := { init with phase := .open_ }
  let s2 : State := { r1 with sealed := true }
  let d3 : State := { s2 with phase := .drained }
  let l4 : State := { d3 with phase := .loopGone }
  let m5 : State := { l4 with phase := .removed }
  let rel6 : State :=
    { m5 with phase := .released, recordCredit := 0, recordDrops := m5.recordDrops + m5.recordCredit }
  let f7 : State := { rel6 with phase := .freed }
  refine ⟨f7, ?_, by decide, by decide, by decide⟩
  exact Trace.cons (Step.register rfl)
    (Trace.cons (Step.seal rfl rfl (Or.inl rfl))
    (Trace.cons (Step.drain rfl rfl (by decide))
    (Trace.cons (Step.loopGone rfl)
    (Trace.cons (Step.remove rfl (by decide) (by decide))
    (Trace.cons (Step.releaseRecord rfl)
    (Trace.cons (Step.freeStorage rfl) (Trace.nil f7)))))))

theorem bind_vs_seal_witness :
    (∃ bound : State,
      Trace Step init [.register, .bind 7 true true] bound ∧
      bound.owner = some 7 ∧
      ∀ t : State, ¬ Step (.seal 9) bound t) ∧
    (∃ sealed : State,
      Trace Step init [.register, .seal 9] sealed ∧
      sealed.owner = none ∧
      ∀ t : State, ¬ Step (.bind 7 true true) sealed t) := by
  constructor
  · let b1 : State := { init with phase := .open_ }
    let b2 : State := { b1 with owner := some 7, recordCredit := 1 }
    refine ⟨b2, ?_, by decide, ?_⟩
    · exact Trace.cons (Step.register rfl)
        (Trace.cons (Step.bind rfl rfl rfl rfl rfl) (Trace.nil b2))
    · intro t h
      cases h with
      | «seal» phase unsealed allowed =>
          rcases allowed with h | h
          · cases h
          · cases h
  · let s1 : State := { init with phase := .open_ }
    let s2 : State := { s1 with sealed := true }
    refine ⟨s2, ?_, by decide, ?_⟩
    · exact Trace.cons (Step.register rfl)
        (Trace.cons (Step.seal rfl rfl (Or.inl rfl)) (Trace.nil s2))
    · intro t h
      cases h with
      | bind phase unsealed unbound won published => cases unsealed

theorem admitted_use_blocks_drain_witness :
    ∃ s : State,
      Trace Step init [.register, .bind 7 true true, .acquire 41, .seal 7] s ∧
      41 ∈ s.uses.live ∧
      ∀ t : State, ¬ Step .drain s t := by
  let r1 : State := { init with phase := .open_ }
  let b2 : State := { r1 with owner := some 7, recordCredit := 1 }
  let a3 : State := { b2 with uses := b2.uses.retain 41 }
  let s4 : State := { a3 with sealed := true }
  refine ⟨s4, ?_, by decide, ?_⟩
  · exact Trace.cons (Step.register rfl)
      (Trace.cons (Step.bind rfl rfl rfl rfl rfl)
      (Trace.cons (Step.acquire rfl rfl ⟨7, rfl⟩ (by decide) (by decide))
      (Trace.cons (Step.seal rfl rfl (Or.inr rfl)) (Trace.nil s4))))
  · intro t h
    cases h with
    | drain phase sealed ready => exact absurd ready (by decide)

theorem exact_credit_release_witness :
    ∃ released : State,
      Trace Step init
        [.register, .bind 7 true true, .acquire 41, .cbAcquire 42, .seal 7,
         .release 41, .cbRelease 42, .drain, .loopGone, .remove, .releaseRecord]
        released ∧ released.uses.count = 0 ∧
        released.callbacks.count = 0 ∧ released.recordCredit = 0 ∧
        released.recordDrops = 1 := by
  let r1 : State := { init with phase := .open_ }
  let b2 : State := { r1 with owner := some 7, recordCredit := 1 }
  let a3 : State := { b2 with uses := b2.uses.retain 41 }
  let c4 : State := { a3 with callbacks := a3.callbacks.retain 42 }
  let s5 : State := { c4 with sealed := true }
  let u6 : State := { s5 with uses := s5.uses.drop 41 }
  let cb7 : State := { u6 with callbacks := u6.callbacks.drop 42 }
  let d8 : State := { cb7 with phase := .drained }
  let l9 : State := { d8 with phase := .loopGone }
  let m10 : State := { l9 with phase := .removed }
  let rel11 : State :=
    { m10 with phase := .released, recordCredit := 0, recordDrops := m10.recordDrops + m10.recordCredit }
  refine ⟨rel11, ?_, by decide, by decide, by decide, by decide⟩
  exact Trace.cons (Step.register rfl)
    (Trace.cons (Step.bind rfl rfl rfl rfl rfl)
    (Trace.cons (Step.acquire rfl rfl ⟨7, rfl⟩ (by decide) (by decide))
    (Trace.cons (Step.cbAcquire rfl rfl (by decide) (by decide))
    (Trace.cons (Step.seal rfl rfl (Or.inr rfl))
    (Trace.cons (Step.release (by decide))
    (Trace.cons (Step.cbRelease (by decide) (by decide))
    (Trace.cons (Step.drain rfl rfl (by decide))
    (Trace.cons (Step.loopGone rfl)
    (Trace.cons (Step.remove rfl (by decide) (by decide))
    (Trace.cons (Step.releaseRecord rfl) (Trace.nil rel11)))))))))))

theorem spent_use_cannot_be_released_again {ops : List Op} {s t u : State}
    {id : Nat} (tr : Trace Step s ops t)
    (spent : id ∈ t.uses.spent) (inv : Inv t) :
    ¬ Step (.release id) t u := by
  intro st
  cases st with
  | release held => exact (inv.uses.2 id held) spent

theorem spent_callback_cannot_be_released_again {ops : List Op} {s t u : State}
    {id : Nat} (tr : Trace Step s ops t)
    (spent : id ∈ t.callbacks.spent) (inv : Inv t) :
    ¬ Step (.cbRelease id) t u := by
  intro st
  cases st with
  | cbRelease held _ => exact (inv.callbacks.2 id held) spent

end LeanIn.Model.OwnerLifetime

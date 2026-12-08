module

public import Std


public section
/-!
# The delivery cell, and its one-shot publication

The P4 route-cell protocol as a finite transition system: a one-shot descriptor slot, cell borrows
held across load-and-retain, descriptor-reader credits, a socket-close observation and a finalizer
credit. The state is abstracted to exactly what the lifetime protocol cares about — whether the slot
is occupied, which borrows and readers are live, and whether the cell extent is still alive — not to
the payload or to the C representation.

## The property

**Reachable states keep their credit books**: live borrows and live reader credits are distinct and
none is also spent, a finalized cell holds no finalizer credit, and no borrow is live after
finalization. That is `reachable_invariant` below.

The transitions themselves encode the protocol's guards, which the later theorems read off directly:
a winning publication requires an empty slot and a held borrow, a losing publication requires an
occupied slot and leaves it unchanged, reading a descriptor requires the exact published descriptor
and a fresh reader credit, and finalization has no transition while any borrow is live.

## What this is not

This is a model of the protocol. It does not claim that `c/netuv.c` or the Lean FFI wrappers
implement it, and its `Nat` credit ledger says nothing about concrete counter width or the C
runtime's reference counting. Those refinement obligations are separate.
-/

namespace LeanIn.Model.Cell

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

/-- A list element is not a member of the list after its own removal. The
standard library lemma carries a classical choice dependency, so this proof
reasons by cases on the head comparison instead. -/
private theorem not_mem_erase_self (l : List Nat) (h : l.Nodup) (a : Nat) :
    a ∉ l.erase a := by
  induction l with
  | nil => simp
  | cons b tail ih =>
    by_cases hba : (b == a) = true
    · have hb : b = a := LawfulBEq.eq_of_beq hba
      subst hb
      rw [List.erase_cons_head]
      intro hmem
      exact (List.nodup_cons.mp h).1 hmem
    · rw [List.erase_cons_tail hba]
      have hb_ne : b ≠ a := by
        intro h_eq
        exact hba (beq_iff_eq.mpr h_eq)
      intro hmem
      rcases List.mem_cons.mp hmem with h' | h'
      · exact hb_ne h'.symm
      · exact ih (List.nodup_cons.mp h).2 h'

/-- Removing a member shortens the list by exactly one. The standard library
lemma carries a classical choice dependency, so this proof reasons by cases on
the head comparison instead. -/
private theorem length_erase_add_one (l : List Nat) {a : Nat} (h : a ∈ l) :
    (l.erase a).length + 1 = l.length := by
  induction l with
  | nil => cases h
  | cons b tail ih =>
    by_cases hba : (b == a) = true
    · have hb : b = a := LawfulBEq.eq_of_beq hba
      subst hb
      rw [List.erase_cons_head]
      rfl
    · rw [List.erase_cons_tail hba]
      have hb_ne : b ≠ a := by
        intro h_eq
        exact hba (beq_iff_eq.mpr h_eq)
      have hmem : a ∈ tail := by
        rcases List.mem_cons.mp h with h' | h'
        · exact absurd h'.symm hb_ne
        · exact h'
      rw [List.length_cons, List.length_cons]
      rw [ih hmem]

theorem sound_drop {c : Credit} {id : Nat} (h : c.Sound) : (c.drop id).Sound := by
  refine ⟨?_, ?_⟩
  · exact List.Nodup.erase id h.1
  · intro x hx
    have hx' := List.mem_of_mem_erase hx
    have hne : x ≠ id := by
      intro hxid
      exact not_mem_erase_self c.live h.1 id (hxid ▸ hx)
    intro hs
    rcases List.mem_cons.mp hs with rfl | hs
    · exact hne rfl
    · exact h.2 x hx' hs

theorem count_pos {c : Credit} {id : Nat} (held : id ∈ c.live) : 0 < c.count :=
  List.length_pos_iff_exists_mem.mpr ⟨id, held⟩

theorem count_drop_add_one {c : Credit} {id : Nat} (held : id ∈ c.live) :
    (c.drop id).count + 1 = c.count := by
  show (c.live.erase id).length + 1 = c.live.length
  exact length_erase_add_one c.live held

end Credit

/-- Observations the delivery cell exposes to its protocol partners. -/
structure State where
  /-- The descriptor published into the one-shot slot, if any. -/
  published : Option Nat
  /-- Live and spent borrows of the cell. -/
  borrows : Credit
  /-- Live and spent descriptor-reader credits. -/
  readers : Credit
  /-- Whether the cell extent is still live. -/
  cellLive : Bool
  /-- The finalizer's own credit, held until finalization. -/
  cellCredit : Nat
  /-- Finalizer credits already dropped. -/
  cellDrops : Nat
  /-- Whether the socket was closed. -/
  closed : Bool
deriving DecidableEq, Repr

/-- The state before the cell is allocated. -/
def init : State where
  published := none
  borrows := .empty
  readers := .empty
  cellLive := true
  cellCredit := 1
  cellDrops := 0
  closed := false

/-- Actions of the cell protocol. -/
inductive Op where
  | borrow (id : Nat)
  | endBorrow (id : Nat)
  | prepare (descriptor : Nat)
  | publish (borrow candidate : Nat) (wins : Bool)
  | read (borrow reader : Nat) (descriptor : Option Nat)
  | close
  | finalize
  | release (reader : Nat)
deriving DecidableEq, Repr

/-- The cell's transitions. A borrow requires a live cell and a fresh token; a
winning publish requires an empty slot and a held borrow; a losing publish
requires a held borrow and an occupied slot and leaves the state unchanged; a
read with a descriptor requires the exact published descriptor and a fresh
reader token, while a read with none requires an empty slot and creates no
reader; finalization requires that no borrow is live; release spends a live
reader token. -/
inductive Step : Op → State → State → Prop where
  | borrow {s : State} {id : Nat}
      (freshLive : id ∉ s.borrows.live) (freshSpent : id ∉ s.borrows.spent)
      (alive : s.cellLive = true) :
      Step (.borrow id) s { s with borrows := s.borrows.retain id }
  | endBorrow {s : State} {id : Nat} (held : id ∈ s.borrows.live) :
      Step (.endBorrow id) s { s with borrows := s.borrows.drop id }
  | prepare {s : State} {descriptor : Nat} :
      Step (.prepare descriptor) s s
  | publishWon {s : State} {borrow candidate : Nat}
      (held : borrow ∈ s.borrows.live) (empty : s.published = none) :
      Step (.publish borrow candidate true) s { s with published := some candidate }
  | publishLost {s : State} {borrow candidate winner : Nat}
      (held : borrow ∈ s.borrows.live) (occupied : s.published = some winner) :
      Step (.publish borrow candidate false) s s
  | readNone {s : State} {borrow reader : Nat}
      (held : borrow ∈ s.borrows.live) (empty : s.published = none) :
      Step (.read borrow reader none) s s
  | readSome {s : State} {borrow reader descriptor : Nat}
      (held : borrow ∈ s.borrows.live) (published : s.published = some descriptor)
      (freshLive : reader ∉ s.readers.live) (freshSpent : reader ∉ s.readers.spent) :
      Step (.read borrow reader (some descriptor)) s
        { s with readers := s.readers.retain reader }
  | close {s : State} :
      Step .close s { s with closed := true }
  | finalize {s : State}
      (quiet : s.borrows.live = []) (alive : s.cellLive = true) :
      Step .finalize s
        { s with cellLive := false, cellDrops := s.cellDrops + s.cellCredit, cellCredit := 0 }
  | release {s : State} {reader : Nat} (held : reader ∈ s.readers.live) :
      Step (.release reader) s { s with readers := s.readers.drop reader }

/-- A finite sequence of protocol transitions. -/
inductive Trace (step : Op → State → State → Prop) : State → List Op → State → Prop where
  | nil (s : State) : Trace step s [] s
  | cons {op : Op} {s t : State} {ops : List Op} {u : State}
      (h : step op s t) (rest : Trace step t ops u) : Trace step s (op :: ops) u

/-- The credit and lifetime bookkeeping every reachable state satisfies. -/
structure Inv (s : State) : Prop where
  readers : s.readers.Sound
  borrows : s.borrows.Sound
  finalized_no_credit : s.cellLive = false → s.cellCredit = 0
  finalized_no_borrow : s.cellLive = false → s.borrows.live = []

theorem init_inv : Inv init := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · exact Credit.sound_empty
  · exact Credit.sound_empty
  · intro h; exact absurd h (by decide)
  · intro h; exact absurd h (by decide)

theorem step_preserves_inv {op : Op} {s t : State} (st : Step op s t) (inv : Inv s) :
    Inv t := by
  cases st with
  | borrow freshLive freshSpent alive =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · exact inv.readers
      · exact Credit.sound_retain inv.borrows freshLive freshSpent
      · intro h; exact absurd (alive.symm.trans h) (by decide)
      · intro h; exact absurd (alive.symm.trans h) (by decide)
  | endBorrow held =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · exact inv.readers
      · exact Credit.sound_drop inv.borrows
      · intro h; exact inv.finalized_no_credit h
      · intro h
        exact absurd held (by
          rw [inv.finalized_no_borrow h]
          exact List.not_mem_nil)
  | prepare =>
      exact inv
  | publishWon held empty =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · exact inv.readers
      · exact inv.borrows
      · intro h; exact inv.finalized_no_credit h
      · intro h; exact inv.finalized_no_borrow h
  | publishLost held occupied =>
      exact inv
  | readNone held empty =>
      exact inv
  | readSome held published freshLive freshSpent =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · exact Credit.sound_retain inv.readers freshLive freshSpent
      · exact inv.borrows
      · intro h; exact inv.finalized_no_credit h
      · intro h; exact inv.finalized_no_borrow h
  | close =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · exact inv.readers
      · exact inv.borrows
      · intro h; exact inv.finalized_no_credit h
      · intro h; exact inv.finalized_no_borrow h
  | finalize quiet alive =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · exact inv.readers
      · refine ⟨?_, ?_⟩
        · rw [quiet]; exact List.nodup_nil
        · rw [quiet]; intro x hx; exact absurd hx (List.not_mem_nil)
      · intro h; exact rfl
      · intro h; exact quiet
  | release held =>
      refine ⟨?_, ?_, ?_, ?_⟩
      · exact Credit.sound_drop inv.readers
      · exact inv.borrows
      · intro h; exact inv.finalized_no_credit h
      · intro h; exact inv.finalized_no_borrow h

theorem trace_invariant {s : State} {ops : List Op} {t : State}
    (tr : Trace Step s ops t) (inv : Inv s) : Inv t := by
  induction tr with
  | nil => exact inv
  | cons h _ ih => exact ih (step_preserves_inv h inv)

theorem reachable_invariant {ops : List Op} {s : State}
    (tr : Trace Step init ops s) : Inv s :=
  trace_invariant tr init_inv

/-- A step that starts with an occupied publication slot keeps the same
descriptor there: only a winning compare-exchange writes the slot, and it
requires an empty one. -/
private theorem step_preserves_published {op : Op} {s t : State} {descriptor : Nat}
    (st : Step op s t) (published : s.published = some descriptor) :
    t.published = some descriptor := by
  cases st with
  | borrow _ _ _ => exact published
  | endBorrow _ => exact published
  | prepare => exact published
  | publishWon _ empty => exact absurd (empty.symm.trans published) (by intro h; cases h)
  | publishLost _ _ => exact published
  | readNone _ _ => exact published
  | readSome _ _ _ _ => exact published
  | close => exact published
  | finalize _ _ => exact published
  | release _ => exact published

theorem publication_permanent {ops : List Op} {s t : State} {descriptor : Nat}
    (tr : Trace Step s ops t) (published : s.published = some descriptor) :
    t.published = some descriptor := by
  induction tr with
  | nil => exact published
  | cons hstep _ ih => exact ih (step_preserves_published hstep published)

theorem refused_compare_exchange_keeps_winner {s t : State} {borrow candidate : Nat}
    (st : Step (.publish borrow candidate false) s t) :
    ∃ winner : Nat, s.published = some winner ∧ t.published = some winner := by
  cases st with
  | publishLost _ occupied => exact ⟨_, occupied, occupied⟩

theorem early_read_is_none_and_creates_no_reader {s : State} {borrow reader : Nat}
    (held : borrow ∈ s.borrows.live) (empty : s.published = none) :
    Step (.read borrow reader none) s s ∧
      ∀ (descriptor : Nat) (t : State),
        ¬ Step (.read borrow reader (some descriptor)) s t := by
  refine ⟨Step.readNone held empty, ?_⟩
  intro descriptor t st
  cases st with
  | readSome _ published _ _ => exact absurd (empty.symm.trans published) (by intro h; cases h)

theorem live_borrow_blocks_finalization {s t : State} {borrow : Nat}
    (held : borrow ∈ s.borrows.live) : ¬ Step .finalize s t := by
  intro st
  cases st with
  | finalize quiet _ => exact absurd held (by rw [quiet]; exact List.not_mem_nil)

theorem finalization_preserves_descriptor_readers {s t : State}
    (inv : Inv s) (st : Step .finalize s t) :
    t.cellLive = false ∧ t.readers = s.readers ∧
      t.cellDrops = s.cellDrops + s.cellCredit := by
  cases st with
  | finalize _ _ => exact ⟨rfl, rfl, rfl⟩

theorem reader_release_decrements_one {s : State} {reader : Nat}
    (inv : Inv s) (held : reader ∈ s.readers.live) :
    0 < s.readers.count ∧ (s.readers.drop reader).count + 1 = s.readers.count :=
  ⟨Credit.count_pos held, Credit.count_drop_add_one held⟩

theorem spent_reader_cannot_be_released_again {ops : List Op} {s t u : State}
    {reader : Nat} (tr : Trace Step s ops t)
    (spent : reader ∈ t.readers.spent) (inv : Inv t) :
    ¬ Step (.release reader) t u := by
  intro st
  cases st with
  | release held => exact (inv.readers.2 reader held) spent

theorem reader_outlives_socket_close_and_finalization :
    ∃ finalState : State,
      Trace Step init
        [.borrow 10, .prepare 20, .publish 10 20 true, .read 10 40 (some 20),
         .close, .endBorrow 10, .finalize]
        finalState ∧ finalState.closed = true ∧ finalState.cellLive = false ∧
          40 ∈ finalState.readers.live ∧ finalState.readers.count = 1 := by
  let s1 : State := { init with borrows := init.borrows.retain 10 }
  let s2 : State := s1
  let s3 : State := { s2 with published := some 20 }
  let s4 : State := { s3 with readers := s3.readers.retain 40 }
  let s5 : State := { s4 with closed := true }
  let s6 : State := { s5 with borrows := s5.borrows.drop 10 }
  let s7 : State :=
    { s6 with cellLive := false, cellDrops := s6.cellDrops + s6.cellCredit, cellCredit := 0 }
  refine ⟨s7, ?_, by decide, by decide, by decide, by decide⟩
  exact Trace.cons (Step.borrow (by decide) (by decide) rfl)
    (Trace.cons Step.prepare
    (Trace.cons (Step.publishWon (by decide) rfl)
    (Trace.cons (Step.readSome (by decide) rfl (by decide) (by decide))
    (Trace.cons Step.close
    (Trace.cons (Step.endBorrow (by decide))
    (Trace.cons (Step.finalize (by decide) rfl) (Trace.nil s7)))))))

theorem losing_cas_witness :
    ∃ winnerState loserState : State,
      Trace Step init
        [.borrow 10, .prepare 20, .prepare 30, .publish 10 20 true]
        winnerState ∧
      Step (.publish 10 30 false) winnerState loserState ∧
      winnerState.published = some 20 ∧ loserState.published = some 20 := by
  let w1 : State := { init with borrows := init.borrows.retain 10 }
  let w2 : State := w1
  let w3 : State := w2
  let w4 : State := { w3 with published := some 20 }
  let l5 : State := w4
  refine ⟨w4, l5, ?_, ?_, by decide, by decide⟩
  · exact Trace.cons (Step.borrow (by decide) (by decide) rfl)
      (Trace.cons Step.prepare (Trace.cons Step.prepare
        (Trace.cons (Step.publishWon (by decide) rfl) (Trace.nil w4))))
  · exact Step.publishLost (by decide) rfl

theorem empty_read_live_borrow_witness :
    ∃ s : State,
      Trace Step init [.borrow 10] s ∧
      10 ∈ s.borrows.live ∧ s.published = none ∧
      Step (.read 10 40 none) s s ∧
      ∀ t : State, ¬ Step .finalize s t := by
  let s1 : State := { init with borrows := init.borrows.retain 10 }
  refine ⟨s1, Trace.cons (Step.borrow (by decide) (by decide) rfl) (Trace.nil s1),
    by decide, by decide, Step.readNone (by decide) rfl, ?_⟩
  intro t st
  cases st with
  | finalize quiet _ => exact absurd quiet (by decide)

end LeanIn.Model.Cell

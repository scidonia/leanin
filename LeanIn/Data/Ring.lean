module

public import Std
public import LeanIn.Data.Slots
public import LeanIn.Data.Deque


public section
-- `toList` is the only declaration that needs `Inhabited`; the laws about `WF` and the operations do
-- not, so the section variable is unused in those. Kept as a section variable for readability.
set_option linter.unusedSectionVars false

/-!
# The ring buffer

The container the pool model describes (D12). `Pool.ring : List α` is the *specification*; this is the
implementation, and `Ring.toList` is the ghost view that ties the two together — so every proof
downstream of here is about a list and never about an index.

## Shape

A **bounded** store — `LeanIn.Data.Slots`'s fields, with `cap` a type parameter — an index of the oldest
live element, and a live count. `push` writes at `(head + size) % cap` and `pop` clears `head % cap` and
advances, so neither moves any other element. The store is an `Array` and not a `List` because that is the
whole point: `Array.set` modifies in place when the array is uniquely referenced, whereas `List.set` copies
a prefix. The `List` in this file appears **only** in the ghost view, where its algebraic lemmas make the
proofs short — the split Lean's own containers use, e.g. `Std.DHashMap` (Array implementation, `List` model,
laws in a separate file).

The view is `Slots.toList` at the ring's own index function, `fun i => (head + i) % cap`: the store and its
index arithmetic live in `LeanIn.Data.Slots`. What is the ring's alone is the capacity: `cap` is a **type parameter**, `WF` ties the store's
length to it, and `Bounded` is the law that its live range never exceeds it.

`push` and `pop` use `Array.setIfInBounds` rather than `Array.set`: the latter demands a bound proof, and
the operations should be total and independent of `WF`. The bounds are available wherever a law needs them,
which is where the `_of_lt` lemmas below come in.

`Ring.WF` carries three conjuncts, and the third is the interesting one: the live range is **dense**, so
`toList` reads real elements rather than falling back to a default. `pop_isSome` is what makes that
conjunct load-bearing — without it, a `pop` on a non-empty ring could return `none`.

## Where the arithmetic lives

In `LeanIn.slot_ne`, and nowhere else. It says distinct live indices occupy distinct slots, so the ghost
view reads distinct elements and a write at the free position cannot disturb a live one. Nothing below the
ghost view ever sees `%`.

The scheduler's own ring is a second, separate container defined at the end of this file. It is bounded like
the public ring but built on the two-list `Deque`, because its ordinary path must not copy a store: on a cell
another thread has already reached, a marked `Array` is never exclusive. Its ordinary cost is O(1) amortised,
not a worst-case bound. The public ring above stays unchanged: it is the Array-backed baseline and the
container the historical measurements price.
-/

namespace LeanIn

/-- A bounded FIFO ring buffer. -/
structure Ring (α : Type) (cap : Nat) extends Slots α
deriving Inhabited, Repr

/-- The all-empty ring: a store of `cap` empty slots. Written out so examples reduce — and note that
`slots` must have size `cap`, which the vacuity checks below are what caught. -/
def emptyRing (α : Type) (cap : Nat) : Ring α cap :=
  { slots := Array.replicate cap none, head := 0, size := 0 }

variable {α : Type} [Inhabited α]

/-- **The ghost view.** The live elements, oldest first. All reasoning happens here: the shared store's
view at the ring's index function, which wraps at `cap` and is the only place a modulus appears. -/
@[expose] def Ring.toList (r : Ring α cap) : List α :=
  r.toSlots.toList (fun i => (r.head + i) % cap)

/-- Well-formedness.

`slots_size` says the store is exactly `cap` slots and `size_le` that the live range fits; `dense` says the
live slots hold **elements**, not merely that the slots exist — note the `join`, without which a slot
containing `none` would satisfy the conjunct while `toList` quietly fell back to a default. -/
@[expose] def Ring.WF (r : Ring α cap) : Prop :=
  r.slots.size = cap ∧ r.size ≤ cap ∧
  ∀ i, i < r.size → ((r.slots[(r.head + i) % cap]?).join).isSome

/-- Push at the free end. No element moves. -/
@[expose] def Ring.push (r : Ring α cap) (x : α) : Ring α cap :=
  { r with slots := r.slots.setIfInBounds ((r.head + r.size) % cap) (some x), size := r.size + 1 }

/-- Pop the oldest. No element moves. -/
@[expose] def Ring.pop (r : Ring α cap) : Option α × Ring α cap :=
  if 0 < r.size then
    match r.slots[r.head % cap]? with
    | some (some x) =>
      (some x, { r with slots := r.slots.setIfInBounds (r.head % cap) none,
                        head  := (r.head + 1) % cap,
                        size  := r.size - 1 })
    | _ => (none, r)
  else (none, r)

/-! ### The laws tying the container to the spec -/

/-- A fresh ring is well-formed: `cap` empty slots and nothing live. -/
theorem emptyRing_wf (cap : Nat) : (emptyRing α cap).WF := by
  refine ⟨by simp [emptyRing], by simp [emptyRing], ?_⟩
  intro i hi
  exact (Nat.not_lt_zero i hi).elim

theorem push_toList (r : Ring α cap) (x : α) (hw : r.WF) (hroom : r.size < cap) :
    (r.push x).toList = r.toList ++ [x] := by
  have hcap : 0 < cap := Nat.lt_of_le_of_lt (Nat.zero_le _) hroom
  unfold Ring.push Ring.toList Slots.toList
  rw [List.range_succ, List.map_append, List.map_cons, List.map_nil]
  congr 1
  · apply List.map_congr_left
    intro i hi
    simp only [List.mem_range] at hi
    have hne : (r.head + i) % cap ≠ (r.head + r.size) % cap := slot_ne hcap hi hroom
    simp only [Array.getElem?_setIfInBounds_ne hne.symm]
  · have hw' : (r.head + r.size) % cap < r.slots.size := by
      rw [hw.1]; exact Nat.mod_lt _ hcap
    simp [Array.getElem?_setIfInBounds_self_of_lt hw']

/-- **The ghost view has as many elements as the ring reports.** Not conditional on `WF`: `toList` maps
over `List.range r.size`, so a slot holding `none` contributes its `default` rather than disappearing —
which is why `dense` is needed for *element* reasoning and is not needed here. -/
theorem toList_length (r : Ring α cap) : r.toList.length = r.size := by
  unfold Ring.toList
  exact Slots.toList_length _ _

/-- **Density does work.** A non-empty ring can always be popped — exactly the `dense` conjunct of
`WF`, and false without it: a slot holding `none` would satisfy the weaker form. -/
theorem pop_isSome (r : Ring α cap) (hw : r.WF) (hpos : 0 < r.size) : (r.pop).1.isSome := by
  have hden := hw.2.2 0 hpos
  simp only [Nat.add_zero] at hden
  unfold Ring.pop
  rw [ite_eq_left hpos]
  cases hm : r.slots[r.head % cap]? with
  | none => rw [hm] at hden; simp at hden
  | some v =>
    cases v with
    | none => rw [hm] at hden; simp at hden
    | some x => simp

-- Some arguments of the `simp only` below are redundant. They are kept because trimming them changes
-- what `simp` rewrites and breaks the proof, so the warning is silenced here rather than left as noise.
set_option linter.unusedSimpArgs false in
theorem pop_toList (r : Ring α cap) (hw : r.WF) (hpos : 0 < r.size) :
    ∃ x, (r.pop).1 = some x ∧ r.toList = x :: (r.pop).2.toList := by
  have hcap : 0 < cap := Nat.lt_of_lt_of_le hpos hw.2.1
  have hden := hw.2.2 0 hpos
  simp only [Nat.add_zero] at hden
  obtain ⟨k, hk⟩ : ∃ k, r.size = k + 1 := ⟨r.size - 1, by omega⟩
  unfold Ring.pop
  rw [ite_eq_left hpos]
  cases hm : r.slots[r.head % cap]? with
  | none => rw [hm] at hden; simp at hden
  | some v =>
    cases v with
    | none => rw [hm] at hden; simp at hden
    | some x =>
      refine ⟨x, rfl, ?_⟩
      unfold Ring.toList Slots.toList
      simp only [hm, hk, Option.join, Option.getD_some, Nat.add_assoc]
      rw [List.range_succ_eq_map, List.map_cons, List.map_map]
      congr 1
      · simp [hm]
      · apply List.map_congr_left
        intro i hi
        simp only [List.mem_range] at hi
        have hle : r.size ≤ cap := hw.2.1
        have hi2 : i + 1 < cap := by omega
        have hne : (r.head + 0) % cap ≠ (r.head + (i + 1)) % cap :=
          slot_ne hcap (by omega) hi2
        simp only [Nat.add_zero] at hne
        have hshift : ((r.head + 1) % cap + i) % cap = (r.head + (i + 1)) % cap := by
          rw [Nat.mod_add_mod]; congr 1; omega
        simp only [Function.comp_apply, hshift, Array.getElem?_setIfInBounds_ne hne]

/-! ### The invariant is preserved

Without these the laws above would be one-shot: a container that does not preserve its own
well-formedness is not a container. -/

theorem push_wf (r : Ring α cap) (x : α) (hw : r.WF) (hroom : r.size < cap) :
    (r.push x).WF := by
  have hcap : 0 < cap := Nat.lt_of_le_of_lt (Nat.zero_le _) hroom
  refine ⟨?_, ?_, ?_⟩
  · simp [Ring.push, hw.1]
  · simp only [Ring.push]; omega
  · intro i hi
    simp only [Ring.push] at hi ⊢
    by_cases hic : i < r.size
    · have hne : (r.head + i) % cap ≠ (r.head + r.size) % cap := slot_ne hcap hic hroom
      simp only [Array.getElem?_setIfInBounds_ne hne.symm]
      exact hw.2.2 i hic
    · have hie : i = r.size := by omega
      subst hie
      have hw' : (r.head + r.size) % cap < r.slots.size := by
        rw [hw.1]; exact Nat.mod_lt _ hcap
      simp [Array.getElem?_setIfInBounds_self_of_lt hw']

/-- **Popping leaves one fewer element.** The companion to `pop_toList` for reasoning about counts rather
than order: `pop_toList` gives the sequence, `toList_length` turns it into arithmetic, and this is what the
pool's `take` needs to say that it holds one fewer item afterwards. -/
theorem pop_size (r : Ring α cap) (hw : r.WF) (hpos : 0 < r.size) : (r.pop).2.size + 1 = r.size := by
  obtain ⟨x, _, hlist⟩ := pop_toList r hw hpos
  have h := congrArg List.length hlist
  simp only [List.length_cons] at h
  rw [toList_length, toList_length] at h
  omega

theorem pop_wf (r : Ring α cap) (hw : r.WF) (hpos : 0 < r.size) : (r.pop).2.WF := by
  have hcap : 0 < cap := Nat.lt_of_lt_of_le hpos hw.2.1
  have hden := hw.2.2 0 hpos
  simp only [Nat.add_zero] at hden
  unfold Ring.pop
  rw [ite_eq_left hpos]
  cases hm : r.slots[r.head % cap]? with
  | none => rw [hm] at hden; simp at hden
  | some v =>
    cases v with
    | none => rw [hm] at hden; simp at hden
    | some x =>
      have hle : r.size ≤ cap := hw.2.1
      show (r.slots.setIfInBounds (r.head % cap) none).size = cap ∧ (r.size - 1 ≤ cap) ∧
           ∀ i, i < r.size - 1 →
             ((r.slots.setIfInBounds (r.head % cap) none)[((r.head + 1) % cap + i) % cap]?).join.isSome
      refine ⟨?_, ?_, ?_⟩
      · simp [hw.1]
      · omega
      · intro i hi
        have hi2 : i + 1 < cap := by omega
        have hne : (r.head + 0) % cap ≠ (r.head + (i + 1)) % cap :=
          slot_ne hcap (by omega) hi2
        simp only [Nat.add_zero] at hne
        have hshift : ((r.head + 1) % cap + i) % cap = (r.head + (i + 1)) % cap := by
          rw [Nat.mod_add_mod]; congr 1; omega
        rw [hshift]
        simp only [Array.getElem?_setIfInBounds_ne hne]
        exact hw.2.2 (i + 1) (by omega)

/-! ### Shedding from the back, by index

Tokio's `push_overflow` removes the newer half of a full queue by **claiming it with indices** and copying those
tasks out, with no read-out and no refill (`queue.rs`, "Add back the first half of tasks"). The same move is
available here and is cheaper still, because `WF` constrains only the live range: a slot outside `[head, head +
size)` is never read by `toList`, and `push` recycles it in order as the ring wraps. So shedding the back of the
live range is **one assignment to `size`** — nothing is copied, shifted or re-filled, and the values that leave
are read exactly once by whoever needs them. -/

/-- **Keep the first `k` live elements and shed the rest.** The index trick: the shed elements leave by moving
the live count, so only the caller's read of what it still holds costs anything.

`min k r.size` rather than `k`, so a caller cannot demand more than is there. -/
@[expose] def Ring.keepFirst (r : Ring α cap) (k : Nat) : Ring α cap :=
  { r with size := min k r.size }

/-- `map` commutes with `take`, in the direction the next lemma needs. Proved here rather than cited: the core
lemma for this has different names across versions, and it is four cases. -/
theorem map_take {β : Type} (f : Nat → β) : ∀ (l : List Nat) (n : Nat),
    (l.map f).take n = (l.take n).map f
  | [], 0 => rfl
  | [], _ + 1 => rfl
  | _ :: _, 0 => rfl
  | a :: l, n + 1 => by
    show f a :: (l.map f).take n = f a :: (l.take n).map f
    rw [map_take f l n]

/-- **Shedding from the back does not disturb the front.** The kept ring's view is the first `min k size` of the
old view — the split the specification states as `take`. -/
theorem keepFirst_toList (r : Ring α cap) (k : Nat) :
    (r.keepFirst k).toList = r.toList.take (min k r.size) := by
  unfold Ring.keepFirst Ring.toList Slots.toList
  simp only [map_take, List.take_range, Nat.min_assoc, Nat.min_self]

/-- Shedding keeps well-formedness: the live range is a prefix of what it was. -/
theorem keepFirst_wf (r : Ring α cap) (k : Nat) (hw : r.WF) : (r.keepFirst k).WF := by
  have hle : r.size ≤ cap := hw.2.1
  refine ⟨hw.1, by simp only [Ring.keepFirst]; omega, ?_⟩
  intro i hi
  simp only [Ring.keepFirst] at hi
  exact hw.2.2 i (by omega)

/-- A pop that returned an element had one: the `none` arms only run on an empty ring. -/
theorem pop_isSome_size {r : Ring α cap} (h : (r.pop).1.isSome) : 0 < r.size := by
  unfold Ring.pop at h
  split at h
  · assumption
  · simp at h

/-! ### Vacuity and the audit

`WF` must be shown to **distinguish**, or the laws above could be true of nothing. The checks below
use defeq coercion rather than `simp`: `(emptyRing Nat 4).size` reduces to `0` definitionally, but it
is not a `simp` target, which is what defeated three earlier attempts. -/

/-- A fresh ring is well-formed. -/
example : (emptyRing Nat 4).WF := emptyRing_wf 4

/-- …and a ring whose live count exceeds its capacity is **not**, so `WF` is not true of everything. -/
example : ¬ (Ring.WF (α := Nat) (cap := 4) { slots := Array.replicate 4 none, head := 0, size := 5 }) := by
  intro h
  have hle := h.2.1
  have h5 : (5 : Nat) ≤ 4 := hle
  omega

/-- The laws compose: a push preserves `WF`, and a pop of it can always proceed. -/
example : (Ring.pop (Ring.push (emptyRing Nat 4) 7)).1.isSome := by
  have hw : (emptyRing Nat 4).WF := by
    refine ⟨by simp [emptyRing], by simp [emptyRing], ?_⟩
    intro i hi
    exact (Nat.not_lt_zero i hi).elim
  have hroom : (emptyRing Nat 4).size < 4 := by simp [emptyRing]
  exact pop_isSome _ (push_wf _ _ hw hroom) (by simp [Ring.push, emptyRing])

/-! ### The audit

`#print axioms` reports what each law rests on. -/

#print axioms LeanIn.slot_ne
#print axioms LeanIn.push_toList
#print axioms LeanIn.pop_toList
#print axioms LeanIn.push_wf
#print axioms LeanIn.pop_wf

/-! ### The owner ring

The public container above is the Array-backed baseline. The scheduler's own ring needs the same surface over
a bound, but it is written by one owner while that owner holds the pool's mutex, and a cell another thread has
already reached stores a marked value: a marked `Array` is never exclusive, so every `Ring.push` copies all
`cap` slots (`docs/PERFORMANCE.md`, §4.5). `OwnerRing` therefore keeps its elements the way the shared inject
does: `LeanIn.Data.Deque`'s two lists, a push consing one cell onto `back` and a pop reading the head of
`front`.

The ordinary owner operation is **O(1) amortised**: a pop that finds `front` empty reverses `back` into it,
and that walk is linear in the backlog and paid once. It is not a worst-case bound. The full-ring overflow in
`LeanIn.Sched.Pool.toRing` rebuilds the kept half, and is the separately covered path.

The store's count and its two sides agree **intrinsically**: `storeWF` is a field, so every value of this
public structure carries the proof, `size` is the store's own stored count (O(1)), and `toList` is exact for
every value rather than for one a caller was told to assume well-formed. `WF` is then only the bound.
-/

section
omit [Inhabited α]

/-- A bounded owner ring over the two-list deque. `cap` is a type parameter, not a field: the bound is a
static claim about the value's use, and `WF` ties the count to it. -/
structure OwnerRing (α : Type) (cap : Nat) where
  /-- The two-list store: pushes enter at the back, reads leave the front. -/
  store : Deque α
  /-- The store's own consistency: its count is its two sides' lengths. A proof field, so it costs nothing
  at runtime and every value is exact. -/
  storeWF : store.WF

namespace OwnerRing

/-- Live elements: the store's own count, a stored field, so the capacity test never walks a list. -/
@[expose] def size (r : OwnerRing α cap) : Nat := r.store.size

/-- **The ghost view**: the store's live elements, oldest first. Exact for every value because the store's
consistency is carried. -/
@[expose] def toList (r : OwnerRing α cap) : List α := r.store.toList

/-- Well-formedness for a bounded ring: the live count fits the capacity. The store's own consistency is
intrinsic, so this is the one part a value can still fail. -/
@[expose] def WF (r : OwnerRing α cap) : Prop := r.size ≤ cap

instance : Inhabited (OwnerRing α cap) where
  default := { store := { front := [], back := [], size := 0 }, storeWF := by simp [Deque.WF] }

instance [Repr α] : Repr (OwnerRing α cap) where
  reprPrec r n := Repr.reprPrec r.store n

/-- The empty owner ring: no store cells and nothing held. -/
def empty (α : Type) (cap : Nat) : OwnerRing α cap :=
  { store := { front := [], back := [], size := 0 }, storeWF := by simp [Deque.WF] }

/-- A fresh owner ring is well-formed: nothing is held. -/
theorem empty_wf (cap : Nat) : (empty α cap).WF := by
  show (empty α cap).size ≤ cap
  unfold empty size
  simp

/-- **The ghost view has as many elements as the ring reports.** Unconditional: `storeWF` is carried by the
value, so the store's view and its count agree for every public value. -/
theorem toList_length (r : OwnerRing α cap) : r.toList.length = r.size := by
  unfold toList size
  exact Deque.toList_length r.store r.storeWF

/-- Push at the back: one new cell, nothing existing written. -/
@[expose] def push (r : OwnerRing α cap) (x : α) : OwnerRing α cap :=
  { store := r.store.push x, storeWF := Deque.push_wf r.store x r.storeWF }

/-- **A push appends to the view.** -/
theorem push_toList (r : OwnerRing α cap) (x : α) : (r.push x).toList = r.toList ++ [x] :=
  Deque.push_toList r.store x

/-- A push adds one to the count, with no store walk. -/
theorem push_size (r : OwnerRing α cap) (x : α) : (r.push x).size = r.size + 1 := rfl

/-- A push keeps the bound when there was room. -/
theorem push_wf (r : OwnerRing α cap) (x : α) (hroom : r.size < cap) : (r.push x).WF := by
  have h : r.size + 1 ≤ cap := by omega
  simpa only [WF, push_size] using h

/-- A successful pop's store is well-formed: the deque's own pop preserves it. -/
theorem pop_store_wf (r : OwnerRing α cap) (hpos : 0 < r.size) : (r.store.pop).2.WF :=
  Deque.pop_wf r.store r.storeWF (by simpa only [size] using hpos)

/-- Pop the oldest: the head of the read side, reversing the write side into it when the read side is empty.
The guard is the count, so a value outside the bound cannot be popped past what it counts. -/
@[expose] def pop (r : OwnerRing α cap) : Option α × OwnerRing α cap :=
  if h : 0 < r.size then
    let p := r.store.pop
    match p.1 with
    | some x => (some x, { store := p.2, storeWF := pop_store_wf r h })
    | none   => (none, r)
  else (none, r)

/-- **A pop removes from the front of the view.** -/
theorem pop_toList (r : OwnerRing α cap) (hpos : 0 < r.size) :
    ∃ x, (r.pop).1 = some x ∧ r.toList = x :: (r.pop).2.toList := by
  have hsz : 0 < r.store.size := by simpa only [size] using hpos
  obtain ⟨x, hx, hlist⟩ := Deque.pop_toList r.store r.storeWF hsz
  unfold pop
  rw [dite_eq_left hpos]
  dsimp only
  rw [hx]
  exact ⟨x, rfl, hlist⟩

/-- **Popping leaves one fewer element.** -/
theorem pop_size (r : OwnerRing α cap) (hpos : 0 < r.size) :
    (r.pop).2.size + 1 = r.size := by
  obtain ⟨x, _, hlist⟩ := pop_toList r hpos
  have h := congrArg List.length hlist
  simp only [List.length_cons] at h
  rw [toList_length, toList_length] at h
  omega

/-- A pop that returned an element had one: the guard is the count. -/
theorem pop_isSome_size {r : OwnerRing α cap} (h : (r.pop).1.isSome) : 0 < r.size := by
  by_cases hpos : 0 < r.size
  · exact hpos
  · unfold pop at h
    rw [dite_eq_right hpos] at h
    simp at h

/-- Keep the first `min k size` live elements and shed the rest. Rebuilding the kept prefix from a list view
is proportional to the ring size and is used on the full-ring overflow path, and it is not the only
linear-time operation: ordinary pushes are O(1), pops are O(1) amortized, but a single Deque `pop` may
reverse `back` into `front` and be linear. -/
@[expose] def keepFirst (r : OwnerRing α cap) (k : Nat) : OwnerRing α cap :=
  let n := min k r.size
  { store := { front := r.store.toList.take n, back := [], size := n },
    storeWF := by
      show n = (r.store.toList.take n).length + [].length
      rw [List.length_take]
      have hn : n ≤ r.store.toList.length := by
        have hlen : r.store.toList.length = r.size := by
          have h := toList_length r
          unfold toList at h
          exact h
        rw [hlen]
        exact Nat.min_le_right _ _
      rw [Nat.min_eq_left hn]
      simp }

/-- The kept ring's count is the prefix length, with no store walk. -/
theorem keepFirst_size (r : OwnerRing α cap) (k : Nat) :
    (r.keepFirst k).size = min k r.size := rfl

/-- **Shedding from the back does not disturb the front.** The kept ring's view is the first `min k size` of
the old view — the specification's `take`. -/
theorem keepFirst_toList (r : OwnerRing α cap) (k : Nat) :
    (r.keepFirst k).toList = r.toList.take (min k r.size) := by
  unfold keepFirst toList size
  simp only [Deque.toList, List.reverse_nil, List.append_nil]

/-- Shedding keeps the bound. -/
theorem keepFirst_wf (r : OwnerRing α cap) (k : Nat) (hw : r.WF) : (r.keepFirst k).WF := by
  unfold WF at hw ⊢
  rw [keepFirst_size]
  exact Nat.le_trans (Nat.min_le_right _ _) hw

/-! ### Vacuity and the audit -/

/-- A fresh owner ring is well-formed. -/
example : (OwnerRing.empty Nat 8).WF := OwnerRing.empty_wf 8

/-- …and a ring holding more than its capacity is **not**, so `WF` is not true of everything. -/
example : ¬ (WF (α := Nat) (cap := 4)
    { store := { front := [1, 2, 3, 4, 5], back := [], size := 5 }, storeWF := rfl }) := by
  simp [WF, size]

/-- The laws compose: a push is visible in the view. -/
example : ((OwnerRing.empty Nat 4).push 7).toList = [7] := by
  rw [OwnerRing.push_toList]
  simp [OwnerRing.empty, OwnerRing.toList, Deque.toList]

-- The audit: the owner ring's reasoning is Lean's own.
#print axioms LeanIn.OwnerRing.toList_length
#print axioms LeanIn.OwnerRing.push_toList
#print axioms LeanIn.OwnerRing.pop_toList
#print axioms LeanIn.OwnerRing.pop_size
#print axioms LeanIn.OwnerRing.keepFirst_toList

end OwnerRing

end

end LeanIn

end

module

public import Std


public section

namespace LeanIn.Model.ReadSize

def effectiveReadSize (n : Nat) : Nat :=
  min (if n = 0 then 65536 else n) 65536

def splitRead {α : Type} (n : Nat) (bytes : List α) : List α × List α :=
  (bytes.take (effectiveReadSize n), bytes.drop (effectiveReadSize n))

theorem split_read_conserves {α : Type} (n : Nat) (bytes : List α) :
    (let (chunk, suffix) := splitRead n bytes;
     chunk ++ suffix = bytes ∧ chunk.length ≤ effectiveReadSize n) := by
  dsimp only [splitRead]
  refine ⟨?_, ?_⟩
  · exact List.take_append_drop _ _
  · rw [List.length_take]
    exact Nat.min_le_left _ _

/-! ## Witnesses

The split is non-trivial: at size two, `[1, 2, 3]` divides into the two-byte prefix `[1, 2]` and the
retained suffix `[3]`. Zero normalizes to the 65,536-byte cap before any split happens. -/

/-- A two-byte split keeps the prefix and its exact suffix. -/
example : splitRead 2 [1, 2, 3] = ([1, 2], [3]) := by decide

/-- The conservation law instantiated at that split: the prefix and suffix concatenate back to the
input, and the prefix is at most the effective size. -/
example :
    (let (chunk, suffix) := splitRead 2 [1, 2, 3];
     chunk ++ suffix = [1, 2, 3] ∧ chunk.length ≤ effectiveReadSize 2) :=
  split_read_conserves 2 [1, 2, 3]

/-- Zero normalizes to the cap rather than yielding an empty read. -/
example : effectiveReadSize 0 = 65536 := by decide

/-! ## The audit

The split law rests on nothing beyond Lean's own axioms: it is `List.take` and `List.drop` over an
arbitrary list, plus arithmetic on `Nat`. -/

#print axioms LeanIn.Model.ReadSize.split_read_conserves

end LeanIn.Model.ReadSize

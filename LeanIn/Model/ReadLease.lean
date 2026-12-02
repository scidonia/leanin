module

public import Std


public section

namespace LeanIn.Model.ReadLease

inductive Event where
  | acquire
  | taskCancel
  | carrierSettled
  | release
  deriving DecidableEq, Repr

inductive Phase where
  | idle
  | reading (cancelRequested : Bool)
  | settled (cancelRequested : Bool)
  | released
  deriving DecidableEq, Repr

def transition : Phase → Event → Option Phase
  | .idle, .acquire => some (.reading false)
  | .reading _, .taskCancel => some (.reading true)
  | .reading cancelled, .carrierSettled => some (.settled cancelled)
  | .settled _, .release => some .released
  | _, _ => none

def run : Phase → List Event → Option Phase
  | phase, [] => some phase
  | phase, event :: rest =>
      (transition phase event).bind fun next => run next rest

def Accepted (events : List Event) : Prop :=
  ∃ finalPhase, run .idle events = some finalPhase

def countEvent (needle : Event) : List Event → Nat
  | [] => 0
  | event :: rest =>
      (if event = needle then 1 else 0) + countEvent needle rest

theorem release_after_settlement_and_once
    (events : List Event) (h : Accepted events) :
    (∀ pre post, events = pre ++ [.release] ++ post →
      ∃ before middle, pre = before ++ [.carrierSettled] ++ middle) ∧
    countEvent .release events ≤ 1 := by
  -- A release transition is only possible from a settled phase.
  have carrierSettled_of_settled : ∀ (s : Phase) (e : Event) (c : Bool),
      transition s e = some (.settled c) → e = .carrierSettled := by
    intro s e c ht
    cases s <;> cases e
    all_goals first | rfl | cases ht
  have settled_of_release : ∀ (s s' : Phase),
      transition s .release = some s' → ∃ c, s = .settled c := by
    intro s s' ht
    cases s with
    | idle => cases ht
    | reading b => cases ht
    | settled b => exact ⟨b, rfl⟩
    | released => cases ht
  have released_of_release : ∀ (s s' : Phase),
      transition s .release = some s' → s' = .released := by
    intro s s' ht
    cases s with
    | idle => cases ht
    | reading b => cases ht
    | settled b =>
      have h2 : (some Phase.released : Option Phase) = some s' := ht
      injection h2 with h3
      exact h3.symm
    | released => cases ht
  have released_nil : ∀ (rest : List Event) (f : Phase),
      run .released rest = some f → rest = [] := by
    intro rest
    cases rest with
    | nil => intro f _; rfl
    | cons x xs =>
      intro f hr
      have ht : transition .released x = none := rfl
      simp only [run, ht] at hr
      cases hr
  -- The general invariant, over any starting phase; the idle start is the theorem.
  have key : ∀ (events : List Event) (s f : Phase), run s events = some f →
      (∀ pre post, events = pre ++ [.release] ++ post →
        (∃ before middle, pre = before ++ [.carrierSettled] ++ middle)
          ∨ ∃ c, s = .settled c) ∧
      countEvent .release events ≤ 1 := by
    intro events
    induction events with
    | nil =>
      intro s f hr
      refine ⟨?_, ?_⟩
      · intro pre post hp
        have hlen := congrArg List.length hp
        simp only [List.length_nil, List.length_append, List.length_cons] at hlen
        omega
      · simp [countEvent]
    | cons e rest ih =>
      intro s f hr
      cases ht : transition s e with
      | none => simp [run, ht] at hr
      | some s' =>
        have hrest : run s' rest = some f := by
          simpa [run, ht] using hr
        obtain ⟨ih_order, ih_count⟩ := ih s' f hrest
        refine ⟨?_, ?_⟩
        · intro pre post hp
          cases pre with
          | nil =>
            simp only [List.nil_append, List.cons_append, List.cons.injEq] at hp
            obtain ⟨he, _⟩ := hp
            subst he
            exact Or.inr (settled_of_release s s' ht)
          | cons p0 pre' =>
            simp only [List.cons_append, List.cons.injEq] at hp
            obtain ⟨he, hp'⟩ := hp
            rcases ih_order pre' post hp' with ⟨before, middle, hbm⟩ | ⟨c, hc⟩
            · refine Or.inl ⟨p0 :: before, middle, ?_⟩
              simp [hbm]
            · have hecs : e = .carrierSettled := by
                rw [hc] at ht
                exact carrierSettled_of_settled s e c ht
              rw [he] at hecs
              subst hecs
              exact Or.inl ⟨[], pre', rfl⟩
        · have hstep : countEvent .release (e :: rest)
              = (if e = .release then 1 else 0) + countEvent .release rest := rfl
          rw [hstep]
          by_cases he : e = .release
          · subst he
            obtain ⟨c, rfl⟩ := settled_of_release s s' ht
            have hs' : s' = .released := released_of_release (.settled c) s' ht
            have hnil : rest = [] := released_nil rest f (by simpa [hs'] using hrest)
            subst hnil
            simp [countEvent]
          · have hz : (if e = .release then 1 else 0) = 0 := by simp [he]
            rw [hz]
            simpa using ih_count
  obtain ⟨finalPhase, hrun⟩ := h
  obtain ⟨horder, hcount⟩ := key events .idle finalPhase hrun
  refine ⟨?_, hcount⟩
  intro pre post hp
  rcases horder pre post hp with hpre | ⟨c, hc⟩
  · exact hpre
  · cases hc

/-! ### Witnesses

The accepted trace settles the carrier before it releases the lease. The rejected trace releases
first, which no transition sequence accepts. -/

example : run .idle [.acquire, .taskCancel, .carrierSettled, .release] = some .released := by
  decide

example : countEvent .release [.acquire, .taskCancel, .carrierSettled, .release] = 1 := by
  decide

example : (∀ pre post,
      ([.acquire, .taskCancel, .carrierSettled, .release] : List Event) = pre ++ [.release] ++ post →
        ∃ before middle, pre = before ++ [.carrierSettled] ++ middle) ∧
    countEvent .release [.acquire, .taskCancel, .carrierSettled, .release] ≤ 1 :=
  release_after_settlement_and_once [.acquire, .taskCancel, .carrierSettled, .release]
    ⟨.released, by decide⟩

example : run .idle [.acquire, .taskCancel, .release, .carrierSettled] = none := by
  decide

example : ¬ Accepted [.acquire, .taskCancel, .release, .carrierSettled] := by
  intro h
  obtain ⟨f, hf⟩ := h
  have hnone : run .idle [.acquire, .taskCancel, .release, .carrierSettled] = none := by
    decide
  rw [hnone] at hf
  cases hf

-- The audit: the lease theorem rests on nothing beyond Lean's own axioms.
#print axioms LeanIn.Model.ReadLease.release_after_settlement_and_once

end LeanIn.Model.ReadLease

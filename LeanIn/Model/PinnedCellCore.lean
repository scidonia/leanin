module

public import Std


public section
/-!
# The pinned cell's owner and foreign queues

A concrete sequential model of the private pinned cell's worker-side queues: the owner-only FIFO,
the lock-protected foreign inbound FIFO, the owner-only detached foreign backlog, the readiness
word, diagnostic counters, admission/tombstone flags and the ghost ownership ledgers. The model
follows the operations exposed by `c/pinned_cell.c` under the single-threaded serialized trace
assumption, and abstracts the observable state into `View` for the independent specification
`spec`.

The ghost ledgers (`seen`, `marked`, `held`, `released`) are outside the native cell's storage:
they record whether an item is known to the cell, whether it was marked before publication,
whether a take transferred ownership to the caller, and whether a refused or torn-down item was
released. `Inv` relates the ledgers to the native queues and to the marking discipline; `Step`
preserves it and refines `spec`.

This is a model of the sequential operation semantics. It does not claim that `c/pinned_cell.c`
implements the transitions, nor does it model concurrency, weak memory, allocation failure or
counter wrap.
-/

namespace LeanIn.Model.PinnedCellCore

/-- The identity of a payload queued in a pinned cell. -/
abbrev ItemId := Nat

/-- Native queue state, flags, counters, owner preference and the ghost ownership ledgers. -/
structure State where
  owner : List ItemId := []
  foreign : List ItemId := []
  backlog : List ItemId := []
  ready : Bool := false
  depth : Nat := 0
  taken : Nat := 0
  prefer : UInt64 := 0
  closed : Bool := false
  destroyed : Bool := false
  seen : List ItemId := []
  marked : List ItemId := []
  held : List ItemId := []
  released : List ItemId := []
deriving DecidableEq, Repr

/-- The observable projection of a cell's state. -/
structure View where
  owner : List ItemId := []
  foreign : List ItemId := []
  backlog : List ItemId := []
  ready : Bool := false
  depth : Nat := 0
  taken : Nat := 0
  prefer : UInt64 := 0
  closed : Bool := false
  destroyed : Bool := false
deriving DecidableEq, Repr

/-- A push's outcome: accepted into a queue, or refused and released unmarked. -/
inductive PushOutcome where
  | accepted
  | refused
deriving DecidableEq, Repr

/-- A take's outcome: none, or the ownership transferred for one item. -/
inductive TakeOutcome where
  | none
  | some (item : ItemId)
deriving DecidableEq, Repr

/-- The observable outcome of one cell operation. -/
inductive Outcome where
  | push (p : PushOutcome)
  | take (t : TakeOutcome)
  | unit
deriving DecidableEq, Repr

/-- Operations of the pinned cell. `dropHeld` is the caller's own release of a taken-out item; it
has no cell export. `finalize` is the shell finalizer's teardown and uses the same queued release
path as `destroy`. -/
inductive Op where
  | pushOwner (item : ItemId)
  | tryPushForeign (item : ItemId)
  | pushAfterClose (item : ItemId)
  | take
  | dropHeld (item : ItemId)
  | closeAdmission
  | setPrefer (value : UInt64)
  | destroy
  | finalize
deriving DecidableEq, Repr

/-- The fresh item named by a push operation, if the operation is a push. -/
def Op.pushItem? : Op → Option ItemId
  | .pushOwner item => some item
  | .tryPushForeign item => some item
  | .pushAfterClose item => some item
  | _ => none

/-- The initial cell: empty queues and ledgers, all flags clear, all counters zero. -/
def init : State where
  owner := []
  foreign := []
  backlog := []
  ready := false
  depth := 0
  taken := 0
  prefer := 0
  closed := false
  destroyed := false
  seen := []
  marked := []
  held := []
  released := []

/-- The observable projection, dropping the ghost ledgers. -/
def project (s : State) : View where
  owner := s.owner
  foreign := s.foreign
  backlog := s.backlog
  ready := s.ready
  depth := s.depth
  taken := s.taken
  prefer := s.prefer
  closed := s.closed
  destroyed := s.destroyed

/-- The independent abstract specification over the observable view. -/
def spec (v : View) : Op → Outcome × View
  | .pushOwner item =>
      match v.destroyed with
      | true => (.push .refused, v)
      | false =>
          (.push .accepted,
            { v with owner := v.owner ++ [item], depth := v.depth + 1 })
  | .tryPushForeign item =>
      match (v.closed || v.destroyed) with
      | true => (.push .refused, v)
      | false =>
          (.push .accepted,
            { v with foreign := v.foreign ++ [item], ready := true, depth := v.depth + 1 })
  | .pushAfterClose item =>
      match v.destroyed with
      | true => (.push .refused, v)
      | false =>
          (.push .accepted,
            { v with foreign := v.foreign ++ [item], ready := true, depth := v.depth + 1 })
  | .take =>
      match v.destroyed with
      | true => (.take .none, v)
      | false =>
          match v.owner with
          | x :: xs =>
              (.take (.some x),
                { v with owner := xs, depth := v.depth - 1, taken := v.taken + 1, prefer := 0 })
          | [] =>
              match v.backlog with
              | y :: ys =>
                  (.take (.some y),
                    { v with backlog := ys, depth := v.depth - 1, taken := v.taken + 1,
                             prefer := 0 })
              | [] =>
                  match v.ready with
                  | true =>
                      match v.foreign with
                      | z :: zs =>
                          (.take (.some z),
                            { v with foreign := [], backlog := zs, ready := false,
                                     depth := v.depth - 1, taken := v.taken + 1, prefer := 0 })
                      | [] =>
                          (.take .none, { v with ready := false })
                  | false => (.take .none, v)
  | .dropHeld _ => (.unit, v)
  | .closeAdmission => (.unit, { v with closed := true })
  | .setPrefer value => (.unit, { v with prefer := value })
  | .destroy =>
      match v.destroyed with
      | true => (.unit, v)
      | false =>
          (.unit,
            { v with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
                     ready := false, depth := 0 })
  | .finalize =>
      match v.destroyed with
      | true => (.unit, v)
      | false =>
          (.unit,
            { v with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
                     ready := false, depth := 0 })

/-- The concrete transitions, including the ghost ledger changes. -/
inductive Step : Op → State → Outcome → State → Prop where
  | pushOwnerAccepted {s : State} (item : ItemId)
      (fresh : item ∉ s.seen) (live : s.destroyed = false) :
      Step (.pushOwner item) s (.push .accepted)
        { s with owner := s.owner ++ [item], depth := s.depth + 1,
                 seen := item :: s.seen, marked := item :: s.marked }
  | pushOwnerRefused {s : State} (item : ItemId)
      (fresh : item ∉ s.seen) (dead : s.destroyed = true) :
      Step (.pushOwner item) s (.push .refused)
        { s with seen := item :: s.seen, released := item :: s.released }
  | tryPushForeignAccepted {s : State} (item : ItemId)
      (fresh : item ∉ s.seen) (admissible : s.closed = false) (live : s.destroyed = false) :
      Step (.tryPushForeign item) s (.push .accepted)
        { s with foreign := s.foreign ++ [item], depth := s.depth + 1, ready := true,
                 seen := item :: s.seen, marked := item :: s.marked }
  | tryPushForeignRefused {s : State} (item : ItemId)
      (fresh : item ∉ s.seen) (blocked : s.closed = true ∨ s.destroyed = true) :
      Step (.tryPushForeign item) s (.push .refused)
        { s with seen := item :: s.seen, released := item :: s.released }
  | pushAfterCloseAccepted {s : State} (item : ItemId)
      (fresh : item ∉ s.seen) (live : s.destroyed = false) :
      Step (.pushAfterClose item) s (.push .accepted)
        { s with foreign := s.foreign ++ [item], depth := s.depth + 1, ready := true,
                 seen := item :: s.seen, marked := item :: s.marked }
  | pushAfterCloseRefused {s : State} (item : ItemId)
      (fresh : item ∉ s.seen) (dead : s.destroyed = true) :
      Step (.pushAfterClose item) s (.push .refused)
        { s with seen := item :: s.seen, released := item :: s.released }
  | takeDestroyed {s : State} (dead : s.destroyed = true) :
      Step .take s (.take .none) s
  | takeOwner {s : State} (item : ItemId) (rest : List ItemId)
      (live : s.destroyed = false) (h : s.owner = item :: rest) :
      Step .take s (.take (.some item))
        { s with owner := rest, depth := s.depth - 1, taken := s.taken + 1,
                 prefer := 0, held := item :: s.held }
  | takeBacklog {s : State} (item : ItemId) (rest : List ItemId)
      (live : s.destroyed = false) (hOwner : s.owner = [])
      (hBacklog : s.backlog = item :: rest) :
      Step .take s (.take (.some item))
        { s with backlog := rest, depth := s.depth - 1, taken := s.taken + 1,
                 prefer := 0, held := item :: s.held }
  | takeInbound {s : State} (item : ItemId) (rest : List ItemId)
      (live : s.destroyed = false) (hOwner : s.owner = []) (hBacklog : s.backlog = [])
      (hReady : s.ready = true) (hForeign : s.foreign = item :: rest) :
      Step .take s (.take (.some item))
        { s with foreign := [], backlog := rest, ready := false, depth := s.depth - 1,
                 taken := s.taken + 1, prefer := 0, held := item :: s.held }
  | takeStaleReady {s : State}
      (live : s.destroyed = false) (hOwner : s.owner = []) (hBacklog : s.backlog = [])
      (hForeign : s.foreign = []) (hReady : s.ready = true) :
      Step .take s (.take .none) { s with ready := false }
  | takeEmpty {s : State}
      (live : s.destroyed = false) (hOwner : s.owner = []) (hBacklog : s.backlog = [])
      (hReady : s.ready = false) :
      Step .take s (.take .none) s
  | dropHeld {s : State} (item : ItemId) (held : item ∈ s.held) :
      Step (.dropHeld item) s .unit
        { s with held := s.held.erase item, released := item :: s.released }
  | closeAdmission {s : State} :
      Step .closeAdmission s .unit { s with closed := true }
  | setPrefer {s : State} (value : UInt64) :
      Step (.setPrefer value) s .unit { s with prefer := value }
  | destroyLive {s : State} (live : s.destroyed = false) :
      Step .destroy s .unit
        { s with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
                 ready := false, depth := 0,
                 released := s.released ++ s.owner ++ s.foreign ++ s.backlog }
  | destroyDestroyed {s : State} (dead : s.destroyed = true) :
      Step .destroy s .unit s
  | finalizeLive {s : State} (live : s.destroyed = false) :
      Step .finalize s .unit
        { s with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
                 ready := false, depth := 0,
                 released := s.released ++ s.owner ++ s.foreign ++ s.backlog }
  | finalizeDestroyed {s : State} (dead : s.destroyed = true) :
      Step .finalize s .unit s

/-- Executable sequential transition matching `Step`. Pushes assume a fresh item id; `dropHeld`
on an item that is not currently held stutters. -/
def apply (s : State) (op : Op) : Outcome × State :=
  match op with
  | .pushOwner item =>
      match s.destroyed with
      | true =>
          (.push .refused,
            { s with seen := item :: s.seen, released := item :: s.released })
      | false =>
          (.push .accepted,
            { s with owner := s.owner ++ [item], depth := s.depth + 1,
                     seen := item :: s.seen, marked := item :: s.marked })
  | .tryPushForeign item =>
      match (s.closed || s.destroyed) with
      | true =>
          (.push .refused,
            { s with seen := item :: s.seen, released := item :: s.released })
      | false =>
          (.push .accepted,
            { s with foreign := s.foreign ++ [item], depth := s.depth + 1, ready := true,
                     seen := item :: s.seen, marked := item :: s.marked })
  | .pushAfterClose item =>
      match s.destroyed with
      | true =>
          (.push .refused,
            { s with seen := item :: s.seen, released := item :: s.released })
      | false =>
          (.push .accepted,
            { s with foreign := s.foreign ++ [item], depth := s.depth + 1, ready := true,
                     seen := item :: s.seen, marked := item :: s.marked })
  | .take =>
      match s.destroyed with
      | true => (.take .none, s)
      | false =>
          match s.owner with
          | x :: xs =>
              (.take (.some x),
                { s with owner := xs, depth := s.depth - 1, taken := s.taken + 1,
                         prefer := 0, held := x :: s.held })
          | [] =>
              match s.backlog with
              | y :: ys =>
                  (.take (.some y),
                    { s with backlog := ys, depth := s.depth - 1, taken := s.taken + 1,
                             prefer := 0, held := y :: s.held })
              | [] =>
                  match s.ready with
                  | true =>
                      match s.foreign with
                      | z :: zs =>
                          (.take (.some z),
                            { s with foreign := [], backlog := zs, ready := false,
                                     depth := s.depth - 1, taken := s.taken + 1,
                                     prefer := 0, held := z :: s.held })
                      | [] => (.take .none, { s with ready := false })
                  | false => (.take .none, s)
  | .dropHeld item =>
      if item ∈ s.held then
        (.unit, { s with held := s.held.erase item, released := item :: s.released })
      else
        (.unit, s)
  | .closeAdmission => (.unit, { s with closed := true })
  | .setPrefer value => (.unit, { s with prefer := value })
  | .destroy =>
      match s.destroyed with
      | true => (.unit, s)
      | false =>
          (.unit,
            { s with closed := true, destroyed := true, owner := [], foreign := [],
                     backlog := [], ready := false, depth := 0,
                     released := s.released ++ s.owner ++ s.foreign ++ s.backlog })
  | .finalize =>
      match s.destroyed with
      | true => (.unit, s)
      | false =>
          (.unit,
            { s with closed := true, destroyed := true, owner := [], foreign := [],
                     backlog := [], ready := false, depth := 0,
                     released := s.released ++ s.owner ++ s.foreign ++ s.backlog })

/-- Every concrete step agrees with the executable transition `apply`. -/
theorem step_apply {op : Op} {s : State} {out : Outcome} {t : State}
    (h : Step op s out t) : (out, t) = apply s op := by
  cases h with
  | pushOwnerAccepted item fresh live =>
      dsimp [apply]
      rw [live]
  | pushOwnerRefused item fresh dead =>
      dsimp [apply]
      rw [dead]
  | tryPushForeignAccepted item fresh admissible live =>
      dsimp [apply]
      rw [admissible, live]
      rfl
  | tryPushForeignRefused item fresh blocked =>
      dsimp [apply]
      have hbool : (s.closed || s.destroyed) = true := by
        cases blocked with
        | inl hc => rw [hc]; rfl
        | inr hd => rw [hd]; cases s.closed <;> rfl
      rw [hbool]
  | pushAfterCloseAccepted item fresh live =>
      dsimp [apply]
      rw [live]
  | pushAfterCloseRefused item fresh dead =>
      dsimp [apply]
      rw [dead]
  | takeDestroyed dead =>
      dsimp [apply]
      rw [dead]
  | takeOwner item rest live hOwner =>
      dsimp [apply]
      rw [live, hOwner]
  | takeBacklog item rest live hOwner hBacklog =>
      dsimp [apply]
      rw [live, hOwner, hBacklog]
  | takeInbound item rest live hOwner hBacklog hReady hForeign =>
      dsimp [apply]
      rw [live, hOwner, hBacklog, hReady, hForeign]
  | takeStaleReady live hOwner hBacklog hForeign hReady =>
      dsimp [apply]
      rw [live, hOwner, hBacklog, hReady, hForeign]
  | takeEmpty live hOwner hBacklog hReady =>
      dsimp [apply]
      rw [live, hOwner, hBacklog, hReady]
  | dropHeld item held =>
      dsimp [apply]
      rw [ite_eq_left held]
  | closeAdmission =>
      dsimp [apply]
  | setPrefer value =>
      dsimp [apply]
  | destroyLive live =>
      dsimp [apply]
      rw [live]
  | destroyDestroyed dead =>
      dsimp [apply]
      rw [dead]
  | finalizeLive live =>
      dsimp [apply]
      rw [live]
  | finalizeDestroyed dead =>
      dsimp [apply]
      rw [dead]

/-- The state invariant: the ghost ledgers partition the seen items, the counters match the queues,
readiness matches the inbound queue, a tombstone empties every queue, and queued or held items
were marked while seen items are the union of all ledger segments. -/
structure Inv (s : State) : Prop where
  seen_nodup : s.seen.Nodup
  partition_nodup :
    (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released).Nodup
  seen_partition :
    s.seen.Perm (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)
  depth_eq : s.depth = s.owner.length + s.foreign.length + s.backlog.length
  ready_iff : s.ready = !(s.foreign.isEmpty)
  destroyed_shape : s.destroyed = true →
    s.closed = true ∧ s.owner = [] ∧ s.foreign = [] ∧ s.backlog = [] ∧
      s.ready = false ∧ s.depth = 0
  queued_marked : ∀ x ∈ s.owner ++ s.foreign ++ s.backlog, x ∈ s.marked
  held_marked : ∀ x ∈ s.held, x ∈ s.marked
  marked_subset : ∀ x ∈ s.marked, x ∈ s.seen
  marked_nodup : s.marked.Nodup

/-- A finite trace of operations with their observable outcomes. -/
inductive Trace (step : Op → State → Outcome → State → Prop) :
    State → List Op → List Outcome → State → Prop where
  | nil (s : State) : Trace step s [] [] s
  | cons {op : Op} {out : Outcome} {s t : State}
      {ops : List Op} {outs : List Outcome} {u : State}
      (h : step op s out t) (rest : Trace step t ops outs u) :
      Trace step s (op :: ops) (out :: outs) u

/-! ## List and invariant helpers -/

/-- Moving a head item past a prefix is a permutation. -/
theorem perm_cons_append {α : Type} (x : α) (a b : List α) :
    (x :: (a ++ b)).Perm (a ++ x :: b) := by
  induction a with
  | nil => exact List.Perm.refl _
  | cons y ys ih =>
      exact (List.Perm.swap y x (ys ++ b)).trans (List.Perm.cons y ih)

/-- Removing an item from a list and prepending it to a following list is a permutation. -/
theorem perm_erase_cons {α : Type} [BEq α] [LawfulBEq α] (x : α) (l r : List α)
    (hx : x ∈ l) : (l.erase x ++ x :: r).Perm (l ++ r) := by
  induction l with
  | nil => cases hx
  | cons y ys ih =>
      by_cases hyx : (y == x) = true
      · have hyeq : y = x := LawfulBEq.eq_of_beq hyx
        subst y
        rw [List.erase_cons_head]
        exact (perm_cons_append x ys r).symm
      · rw [List.erase_cons_tail hyx]
        have hyne : y ≠ x := by
          intro heq
          exact hyx (beq_iff_eq.mpr heq)
        have hxys : x ∈ ys := by
          rcases List.mem_cons.mp hx with h | h
          · exact absurd h.symm hyne
          · exact h
        have hperm := ih hxys
        simpa [List.append_assoc] using List.Perm.cons y hperm

/-- In a concatenation `l ++ x :: r`, a nodup list puts `x` outside both `l` and `r`. -/
theorem not_mem_of_nodup_append_cons {α : Type} {l r : List α} {x : α}
    (h : (l ++ x :: r).Nodup) : x ∉ l ∧ x ∉ r := by
  rw [List.nodup_append] at h
  obtain ⟨_, hxr, hdisj⟩ := h
  refine ⟨?_, ?_⟩
  · intro hx
    exact (hdisj x hx x (by simp)) rfl
  · exact (List.nodup_cons.mp hxr).1

/-- Membership in the queue concatenation, split into the three queue segments. -/
theorem mem_queues_iff {s : State} {x : ItemId} :
    x ∈ s.owner ++ s.foreign ++ s.backlog ↔
      x ∈ s.owner ∨ x ∈ s.foreign ∨ x ∈ s.backlog := by
  simp only [List.mem_append]
  constructor
  · intro h
    rcases h with (ho | hf) | hb
    · exact Or.inl ho
    · exact Or.inr (Or.inl hf)
    · exact Or.inr (Or.inr hb)
  · intro h
    rcases h with ho | hf | hb
    · exact Or.inl (Or.inl ho)
    · exact Or.inl (Or.inr hf)
    · exact Or.inr hb

theorem mem_queues_owner {s : State} {x : ItemId} (h : x ∈ s.owner) :
    x ∈ s.owner ++ s.foreign ++ s.backlog := by
  rw [mem_queues_iff]
  exact Or.inl h

theorem mem_queues_foreign {s : State} {x : ItemId} (h : x ∈ s.foreign) :
    x ∈ s.owner ++ s.foreign ++ s.backlog := by
  rw [mem_queues_iff]
  exact Or.inr (Or.inl h)

theorem mem_queues_backlog {s : State} {x : ItemId} (h : x ∈ s.backlog) :
    x ∈ s.owner ++ s.foreign ++ s.backlog := by
  rw [mem_queues_iff]
  exact Or.inr (Or.inr h)

/-- Membership after appending an item to the owner queue. -/
theorem queues_owner_append {s : State} {x item : ItemId}
    (h : x ∈ (s.owner ++ [item]) ++ s.foreign ++ s.backlog) :
    x ∈ s.owner ++ s.foreign ++ s.backlog ∨ x = item := by
  have h' : x ∈ (s.owner ++ [item]) ++ (s.foreign ++ s.backlog) := by
    simpa [List.append_assoc] using h
  rcases List.mem_append.mp h' with h1 | h2
  · rcases List.mem_append.mp h1 with ho | hi
    · exact Or.inl (mem_queues_owner ho)
    · exact Or.inr (List.mem_singleton.mp hi)
  · rcases List.mem_append.mp h2 with hf | hb
    · exact Or.inl (mem_queues_foreign hf)
    · exact Or.inl (mem_queues_backlog hb)

/-- Membership after appending an item to the foreign queue. -/
theorem queues_foreign_append {s : State} {x item : ItemId}
    (h : x ∈ s.owner ++ (s.foreign ++ [item]) ++ s.backlog) :
    x ∈ s.owner ++ s.foreign ++ s.backlog ∨ x = item := by
  have h' : x ∈ s.owner ++ ((s.foreign ++ [item]) ++ s.backlog) := by
    simpa [List.append_assoc] using h
  rcases List.mem_append.mp h' with ho | h2
  · exact Or.inl (mem_queues_owner ho)
  · rcases List.mem_append.mp h2 with h2a | hb
    · rcases List.mem_append.mp h2a with hf | hi
      · exact Or.inl (mem_queues_foreign hf)
      · exact Or.inr (List.mem_singleton.mp hi)
    · exact Or.inl (mem_queues_backlog hb)

theorem queues_take_owner {s : State} {x item : ItemId} {rest : List ItemId}
    (hOwner : s.owner = item :: rest)
    (h : x ∈ rest ++ s.foreign ++ s.backlog) :
    x ∈ s.owner ++ s.foreign ++ s.backlog := by
  rw [mem_queues_iff]
  have h' : x ∈ rest ++ (s.foreign ++ s.backlog) := by
    simpa [List.append_assoc] using h
  rcases List.mem_append.mp h' with ho | h2
  · exact Or.inl (by rw [hOwner]; exact List.mem_cons.mpr (Or.inr ho))
  · rcases List.mem_append.mp h2 with hf | hb
    · exact Or.inr (Or.inl hf)
    · exact Or.inr (Or.inr hb)

theorem queues_take_backlog {s : State} {x item : ItemId} {rest : List ItemId}
    (hBacklog : s.backlog = item :: rest)
    (h : x ∈ s.owner ++ s.foreign ++ rest) :
    x ∈ s.owner ++ s.foreign ++ s.backlog := by
  rw [mem_queues_iff]
  have h' : x ∈ (s.owner ++ s.foreign) ++ rest := h
  rcases List.mem_append.mp h' with hof | hr
  · rcases List.mem_append.mp hof with ho | hf
    · exact Or.inl ho
    · exact Or.inr (Or.inl hf)
  · exact Or.inr (Or.inr (by rw [hBacklog]; exact List.mem_cons.mpr (Or.inr hr)))

theorem queues_take_inbound {s : State} {x item : ItemId} {rest : List ItemId}
    (hForeign : s.foreign = item :: rest)
    (h : x ∈ rest) :
    x ∈ s.owner ++ s.foreign ++ s.backlog := by
  rw [mem_queues_iff]
  exact Or.inr (Or.inl (by rw [hForeign]; exact List.mem_cons.mpr (Or.inr h)))

theorem isEmpty_append_singleton {α : Type} (l : List α) (x : α) :
    (l ++ [x]).isEmpty = false := by
  cases l <;> rfl

/-! ## Invariant initialization and preservation -/

theorem init_inv : Inv init := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact List.nodup_nil
  · exact List.nodup_nil
  · exact List.Perm.refl _
  · rfl
  · rfl
  · intro h
    exact absurd h (by decide)
  · intro x hx
    simp [init] at hx
  · intro x hx
    simp [init] at hx
  · intro x hx
    simp [init] at hx
  · exact List.nodup_nil

/-- The teardown result of a live cell: both `destroy` and `finalize` use it. -/
theorem teardown_state_inv {s : State} (hinv : Inv s) :
    Inv { s with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
                  ready := false, depth := 0,
                  released := s.released ++ s.owner ++ s.foreign ++ s.backlog } := by
  have hperm : (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released).Perm
      ((s.held ++ s.released) ++ (s.owner ++ s.foreign ++ s.backlog)) := by
    have h := List.perm_append_comm (l₁ := s.owner ++ s.foreign ++ s.backlog)
      (l₂ := s.held ++ s.released)
    simpa [List.append_assoc] using h
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact hinv.seen_nodup
  · have hnd := List.Perm.nodup hperm hinv.partition_nodup
    simpa [List.append_assoc] using hnd
  · simpa [List.append_assoc] using hinv.seen_partition.trans hperm
  · simp
  · simp
  · intro _
    exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩
  · intro x hx
    simp at hx
  · exact hinv.held_marked
  · exact hinv.marked_subset
  · exact hinv.marked_nodup

/-- Every concrete transition preserves the invariant. -/
theorem step_preserves_inv {op : Op} {s t : State} {out : Outcome}
    (h : Step op s out t) : Inv s → Inv t := by
  intro hinv
  cases h with
  | pushOwnerAccepted item fresh live =>
      have hOldNew :
          (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Perm
            ((s.owner ++ [item]) ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
        simpa [List.append_assoc] using
          perm_cons_append item s.owner
            (s.foreign ++ s.backlog ++ s.held ++ s.released)
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.nodup_cons.mpr ⟨fresh, hinv.seen_nodup⟩
      · have notMem : item ∉
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
          intro hmem
          exact fresh ((hinv.seen_partition.mem_iff).mpr hmem)
        have hcons :
            (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Nodup :=
          List.nodup_cons.mpr ⟨notMem, hinv.partition_nodup⟩
        have hnew := List.Perm.nodup hOldNew hcons
        simpa [List.append_assoc] using hnew
      · exact (List.Perm.cons item hinv.seen_partition).trans hOldNew
      · rw [hinv.depth_eq]
        simp only [List.length_append, List.length_singleton]
        omega
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        rw [live] at hd'
        cases hd'
      · intro x hx
        rcases queues_owner_append hx with hq | rfl
        · exact List.mem_cons.mpr (Or.inr (hinv.queued_marked x hq))
        · exact List.mem_cons.mpr (Or.inl rfl)
      · intro x hx
        exact List.mem_cons.mpr (Or.inr (hinv.held_marked x hx))
      · intro x hx
        rcases List.mem_cons.mp hx with rfl | hx'
        · exact List.mem_cons.mpr (Or.inl rfl)
        · exact List.mem_cons.mpr (Or.inr (hinv.marked_subset x hx'))
      · have notMem : item ∉ s.marked := by
          intro hmem
          exact fresh (hinv.marked_subset item hmem)
        exact List.nodup_cons.mpr ⟨notMem, hinv.marked_nodup⟩
  | pushOwnerRefused item fresh dead =>
      have hOldNew :
          (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Perm
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ (item :: s.released)) := by
        simpa [List.append_assoc] using
          perm_cons_append item (s.owner ++ s.foreign ++ s.backlog ++ s.held) s.released
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.nodup_cons.mpr ⟨fresh, hinv.seen_nodup⟩
      · have notMem : item ∉
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
          intro hmem
          exact fresh ((hinv.seen_partition.mem_iff).mpr hmem)
        have hcons :
            (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Nodup :=
          List.nodup_cons.mpr ⟨notMem, hinv.partition_nodup⟩
        have hnew := List.Perm.nodup hOldNew hcons
        simpa [List.append_assoc] using hnew
      · exact (List.Perm.cons item hinv.seen_partition).trans hOldNew
      · exact hinv.depth_eq
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        obtain ⟨hc, ho, hf, hb, hr, hdp⟩ := hinv.destroyed_shape hd'
        exact ⟨hc, ho, hf, hb, hr, hdp⟩
      · exact hinv.queued_marked
      · exact hinv.held_marked
      · intro x hx
        exact List.mem_cons.mpr (Or.inr (hinv.marked_subset x hx))
      · exact hinv.marked_nodup
  | tryPushForeignAccepted item fresh admissible live =>
      have hOldNew :
          (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Perm
            (s.owner ++ (s.foreign ++ [item]) ++ s.backlog ++ s.held ++ s.released) := by
        simpa [List.append_assoc] using
          perm_cons_append item (s.owner ++ s.foreign)
            (s.backlog ++ s.held ++ s.released)
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.nodup_cons.mpr ⟨fresh, hinv.seen_nodup⟩
      · have notMem : item ∉
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
          intro hmem
          exact fresh ((hinv.seen_partition.mem_iff).mpr hmem)
        have hcons :
            (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Nodup :=
          List.nodup_cons.mpr ⟨notMem, hinv.partition_nodup⟩
        have hnew := List.Perm.nodup hOldNew hcons
        simpa [List.append_assoc] using hnew
      · exact (List.Perm.cons item hinv.seen_partition).trans hOldNew
      · rw [hinv.depth_eq]
        simp only [List.length_append, List.length_singleton]
        omega
      · show true = !((s.foreign ++ [item]).isEmpty)
        rw [isEmpty_append_singleton]
        rfl
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        rw [live] at hd'
        cases hd'
      · intro x hx
        have hx' : x ∈ s.owner ++ (s.foreign ++ [item]) ++ s.backlog := by simpa using hx
        rcases queues_foreign_append hx' with hq | hxeq
        · exact List.mem_cons.mpr (Or.inr (hinv.queued_marked x hq))
        · rw [hxeq]
          exact List.mem_cons.mpr (Or.inl rfl)
      · intro x hx
        exact List.mem_cons.mpr (Or.inr (hinv.held_marked x hx))
      · intro x hx
        rcases List.mem_cons.mp hx with hxeq | hx'
        · rw [hxeq]
          exact List.mem_cons.mpr (Or.inl rfl)
        · exact List.mem_cons.mpr (Or.inr (hinv.marked_subset x hx'))
      · have notMem : item ∉ s.marked := by
          intro hmem
          exact fresh (hinv.marked_subset item hmem)
        exact List.nodup_cons.mpr ⟨notMem, hinv.marked_nodup⟩
  | tryPushForeignRefused item fresh blocked =>
      have hOldNew :
          (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Perm
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ (item :: s.released)) := by
        simpa [List.append_assoc] using
          perm_cons_append item (s.owner ++ s.foreign ++ s.backlog ++ s.held) s.released
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.nodup_cons.mpr ⟨fresh, hinv.seen_nodup⟩
      · have notMem : item ∉
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
          intro hmem
          exact fresh ((hinv.seen_partition.mem_iff).mpr hmem)
        have hcons :
            (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Nodup :=
          List.nodup_cons.mpr ⟨notMem, hinv.partition_nodup⟩
        have hnew := List.Perm.nodup hOldNew hcons
        simpa [List.append_assoc] using hnew
      · exact (List.Perm.cons item hinv.seen_partition).trans hOldNew
      · exact hinv.depth_eq
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        obtain ⟨hc, ho, hf, hb, hr, hdp⟩ := hinv.destroyed_shape hd'
        exact ⟨hc, ho, hf, hb, hr, hdp⟩
      · exact hinv.queued_marked
      · exact hinv.held_marked
      · intro x hx
        exact List.mem_cons.mpr (Or.inr (hinv.marked_subset x hx))
      · exact hinv.marked_nodup
  | pushAfterCloseAccepted item fresh live =>
      have hOldNew :
          (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Perm
            (s.owner ++ (s.foreign ++ [item]) ++ s.backlog ++ s.held ++ s.released) := by
        simpa [List.append_assoc] using
          perm_cons_append item (s.owner ++ s.foreign)
            (s.backlog ++ s.held ++ s.released)
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.nodup_cons.mpr ⟨fresh, hinv.seen_nodup⟩
      · have notMem : item ∉
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
          intro hmem
          exact fresh ((hinv.seen_partition.mem_iff).mpr hmem)
        have hcons :
            (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Nodup :=
          List.nodup_cons.mpr ⟨notMem, hinv.partition_nodup⟩
        have hnew := List.Perm.nodup hOldNew hcons
        simpa [List.append_assoc] using hnew
      · exact (List.Perm.cons item hinv.seen_partition).trans hOldNew
      · rw [hinv.depth_eq]
        simp only [List.length_append, List.length_singleton]
        omega
      · show true = !((s.foreign ++ [item]).isEmpty)
        rw [isEmpty_append_singleton]
        rfl
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        rw [live] at hd'
        cases hd'
      · intro x hx
        have hx' : x ∈ s.owner ++ (s.foreign ++ [item]) ++ s.backlog := by simpa using hx
        rcases queues_foreign_append hx' with hq | hxeq
        · exact List.mem_cons.mpr (Or.inr (hinv.queued_marked x hq))
        · rw [hxeq]
          exact List.mem_cons.mpr (Or.inl rfl)
      · intro x hx
        exact List.mem_cons.mpr (Or.inr (hinv.held_marked x hx))
      · intro x hx
        rcases List.mem_cons.mp hx with hxeq | hx'
        · rw [hxeq]
          exact List.mem_cons.mpr (Or.inl rfl)
        · exact List.mem_cons.mpr (Or.inr (hinv.marked_subset x hx'))
      · have notMem : item ∉ s.marked := by
          intro hmem
          exact fresh (hinv.marked_subset item hmem)
        exact List.nodup_cons.mpr ⟨notMem, hinv.marked_nodup⟩
  | pushAfterCloseRefused item fresh dead =>
      have hOldNew :
          (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Perm
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ (item :: s.released)) := by
        simpa [List.append_assoc] using
          perm_cons_append item (s.owner ++ s.foreign ++ s.backlog ++ s.held) s.released
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.nodup_cons.mpr ⟨fresh, hinv.seen_nodup⟩
      · have notMem : item ∉
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
          intro hmem
          exact fresh ((hinv.seen_partition.mem_iff).mpr hmem)
        have hcons :
            (item :: (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Nodup :=
          List.nodup_cons.mpr ⟨notMem, hinv.partition_nodup⟩
        have hnew := List.Perm.nodup hOldNew hcons
        simpa [List.append_assoc] using hnew
      · exact (List.Perm.cons item hinv.seen_partition).trans hOldNew
      · exact hinv.depth_eq
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        obtain ⟨hc, ho, hf, hb, hr, hdp⟩ := hinv.destroyed_shape hd'
        exact ⟨hc, ho, hf, hb, hr, hdp⟩
      · exact hinv.queued_marked
      · exact hinv.held_marked
      · intro x hx
        exact List.mem_cons.mpr (Or.inr (hinv.marked_subset x hx))
      · exact hinv.marked_nodup
  | takeDestroyed dead =>
      exact hinv
  | takeOwner item rest live hOwner =>
      have hOldNew :
          (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released).Perm
            (rest ++ s.foreign ++ s.backlog ++ (item :: s.held) ++ s.released) := by
        have h := perm_cons_append item (rest ++ s.foreign ++ s.backlog)
          (s.held ++ s.released)
        rw [hOwner]
        simpa [List.append_assoc] using h
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact hinv.seen_nodup
      · have hnd := List.Perm.nodup hOldNew hinv.partition_nodup
        simpa [List.append_assoc] using hnd
      · have := hinv.seen_partition.trans hOldNew
        simpa [List.append_assoc] using this
      · rw [hinv.depth_eq, hOwner]
        simp only [List.length_cons]
        omega
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        rw [live] at hd'
        cases hd'
      · intro x hx
        exact hinv.queued_marked x (queues_take_owner hOwner hx)
      · intro x hx
        rcases List.mem_cons.mp hx with hxeq | hx'
        · rw [hxeq]
          exact hinv.queued_marked item
            (mem_queues_owner (by rw [hOwner]; exact List.mem_cons.mpr (Or.inl rfl)))
        · exact hinv.held_marked x hx'
      · exact hinv.marked_subset
      · exact hinv.marked_nodup
  | takeBacklog item rest live hOwner hBacklog =>
      have hOldNew :
          (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released).Perm
            (s.owner ++ s.foreign ++ rest ++ (item :: s.held) ++ s.released) := by
        have hinner := perm_cons_append item rest (s.held ++ s.released)
        have happ := List.Perm.append_left s.foreign hinner
        rw [hOwner, hBacklog]
        simpa [List.append_assoc] using happ
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact hinv.seen_nodup
      · have hnd := List.Perm.nodup hOldNew hinv.partition_nodup
        simpa [List.append_assoc] using hnd
      · have := hinv.seen_partition.trans hOldNew
        simpa [List.append_assoc] using this
      · rw [hinv.depth_eq, hOwner, hBacklog]
        simp only [List.length_cons, List.length_nil]
        omega
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        rw [live] at hd'
        cases hd'
      · intro x hx
        exact hinv.queued_marked x (queues_take_backlog hBacklog hx)
      · intro x hx
        rcases List.mem_cons.mp hx with hxeq | hx'
        · rw [hxeq]
          exact hinv.queued_marked item
            (mem_queues_backlog (by rw [hBacklog]; exact List.mem_cons.mpr (Or.inl rfl)))
        · exact hinv.held_marked x hx'
      · exact hinv.marked_subset
      · exact hinv.marked_nodup
  | takeInbound item rest live hOwner hBacklog hReady hForeign =>
      have hOldNew :
          (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released).Perm
            (s.owner ++ [] ++ rest ++ (item :: s.held) ++ s.released) := by
        have h := perm_cons_append item rest (s.held ++ s.released)
        rw [hOwner, hBacklog, hForeign]
        simpa [List.append_assoc] using h
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact hinv.seen_nodup
      · have hnd := List.Perm.nodup hOldNew hinv.partition_nodup
        simpa [List.append_assoc] using hnd
      · have := hinv.seen_partition.trans hOldNew
        simpa [List.append_assoc] using this
      · rw [hinv.depth_eq, hOwner, hBacklog, hForeign]
        simp only [List.length_cons, List.length_nil]
        omega
      · show false = !(([] : List ItemId).isEmpty)
        rfl
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        rw [live] at hd'
        cases hd'
      · intro x hx
        have hx' : x ∈ rest := by simpa [hOwner] using hx
        exact hinv.queued_marked x (queues_take_inbound hForeign hx')
      · intro x hx
        rcases List.mem_cons.mp hx with hxeq | hx'
        · rw [hxeq]
          exact hinv.queued_marked item
            (mem_queues_foreign (by rw [hForeign]; exact List.mem_cons.mpr (Or.inl rfl)))
        · exact hinv.held_marked x hx'
      · exact hinv.marked_subset
      · exact hinv.marked_nodup
  | takeStaleReady live hOwner hBacklog hForeign hReady =>
      exfalso
      have hr := hinv.ready_iff
      rw [hReady, hForeign] at hr
      simp at hr
  | takeEmpty live hOwner hBacklog hReady =>
      exact hinv
  | dropHeld item held =>
      have hNewOld :
          ((s.owner ++ s.foreign ++ s.backlog ++ s.held.erase item ++
            (item :: s.released))).Perm
            (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released) := by
        have hinner := perm_erase_cons item s.held s.released held
        have h := List.Perm.append_left (s.owner ++ s.foreign ++ s.backlog) hinner
        simpa [List.append_assoc] using h
      have hOldNew :
          (s.owner ++ s.foreign ++ s.backlog ++ s.held ++ s.released).Perm
            (s.owner ++ s.foreign ++ s.backlog ++ s.held.erase item ++
              (item :: s.released)) := hNewOld.symm
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact hinv.seen_nodup
      · have hnd := List.Perm.nodup hOldNew hinv.partition_nodup
        simpa [List.append_assoc] using hnd
      · have := hinv.seen_partition.trans hOldNew
        simpa [List.append_assoc] using this
      · exact hinv.depth_eq
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        obtain ⟨hc, ho, hf, hb, hr, hdp⟩ := hinv.destroyed_shape hd'
        exact ⟨hc, ho, hf, hb, hr, hdp⟩
      · exact hinv.queued_marked
      · intro x hx
        exact hinv.held_marked x (List.mem_of_mem_erase hx)
      · exact hinv.marked_subset
      · exact hinv.marked_nodup
  | closeAdmission =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact hinv.seen_nodup
      · exact hinv.partition_nodup
      · exact hinv.seen_partition
      · exact hinv.depth_eq
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        obtain ⟨_, ho, hf, hb, hr, hdp⟩ := hinv.destroyed_shape hd'
        exact ⟨rfl, ho, hf, hb, hr, hdp⟩
      · exact hinv.queued_marked
      · exact hinv.held_marked
      · exact hinv.marked_subset
      · exact hinv.marked_nodup
  | setPrefer value =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact hinv.seen_nodup
      · exact hinv.partition_nodup
      · exact hinv.seen_partition
      · exact hinv.depth_eq
      · exact hinv.ready_iff
      · intro hd
        have hd' : s.destroyed = true := by simpa using hd
        exact hinv.destroyed_shape hd'
      · exact hinv.queued_marked
      · exact hinv.held_marked
      · exact hinv.marked_subset
      · exact hinv.marked_nodup
  | destroyLive live =>
      exact teardown_state_inv hinv
  | destroyDestroyed dead =>
      exact hinv
  | finalizeLive live =>
      exact teardown_state_inv hinv
  | finalizeDestroyed dead =>
      exact hinv

/-- Inserting a member of the left list into a concatenation keeps the item a member. -/
theorem mem_append_of_mem_left {α : Type} {l r : List α} {x : α}
    (h : x ∈ l) : x ∈ l ++ r :=
  List.mem_append.mpr (Or.inl h)

/-- A finite trace starting at an invariant state ends at an invariant state. -/
theorem trace_invariant {s t : State} {ops : List Op} {outs : List Outcome}
    (tr : Trace Step s ops outs t) (hinv : Inv s) : Inv t := by
  induction tr with
  | nil => exact hinv
  | cons h rest ih => exact ih (step_preserves_inv h hinv)

theorem trace_preserves_inv {s : State} {ops : List Op} {outs : List Outcome}
    (tr : Trace Step init ops outs s) : Inv s :=
  trace_invariant tr init_inv

/-- Every concrete transition refines the abstract view specification. -/
theorem step_refines_spec {op : Op} {s t : State} {out : Outcome}
    (h : Step op s out t) : (out, project t) = spec (project s) op := by
  cases h with
  | pushOwnerAccepted item fresh live =>
      dsimp [spec, project]
      rw [live]
  | pushOwnerRefused item fresh dead =>
      dsimp [spec, project]
      rw [dead]
  | tryPushForeignAccepted item fresh admissible live =>
      dsimp [spec, project]
      rw [admissible, live]
      rfl
  | tryPushForeignRefused item fresh blocked =>
      dsimp [spec, project]
      have hbool : (s.closed || s.destroyed) = true := by
        cases blocked with
        | inl hc => rw [hc]; rfl
        | inr hd => rw [hd]; cases s.closed <;> rfl
      rw [hbool]
  | pushAfterCloseAccepted item fresh live =>
      dsimp [spec, project]
      rw [live]
  | pushAfterCloseRefused item fresh dead =>
      dsimp [spec, project]
      rw [dead]
  | takeDestroyed dead =>
      dsimp [spec, project]
      rw [dead]
  | takeOwner item rest live hOwner =>
      dsimp [spec, project]
      rw [live, hOwner]
  | takeBacklog item rest live hOwner hBacklog =>
      dsimp [spec, project]
      rw [live, hOwner, hBacklog]
  | takeInbound item rest live hOwner hBacklog hReady hForeign =>
      dsimp [spec, project]
      rw [live, hOwner, hBacklog, hReady, hForeign]
  | takeStaleReady live hOwner hBacklog hForeign hReady =>
      dsimp [spec, project]
      rw [live, hOwner, hBacklog, hReady, hForeign]
  | takeEmpty live hOwner hBacklog hReady =>
      dsimp [spec, project]
      rw [live, hOwner, hBacklog, hReady]
  | dropHeld item held =>
      dsimp [spec, project]
  | closeAdmission =>
      dsimp [spec, project]
  | setPrefer value =>
      dsimp [spec, project]
  | destroyLive live =>
      dsimp [spec, project]
      rw [live]
  | destroyDestroyed dead =>
      dsimp [spec, project]
      rw [dead]
  | finalizeLive live =>
      dsimp [spec, project]
      rw [live]
  | finalizeDestroyed dead =>
      dsimp [spec, project]
      rw [dead]

/-! ## Ownership and lifecycle theorems -/

theorem refused_push_releases_item_unmarked
    {op : Op} {s t : State} {item : ItemId}
    (h : Step op s (.push .refused) t)
    (hitem : op.pushItem? = some item) (hinv : Inv s) :
    item ∈ t.seen ∧ item ∈ t.released ∧ item ∉ t.marked ∧
      t.owner = s.owner ∧ t.foreign = s.foreign ∧ t.backlog = s.backlog ∧
      t.ready = s.ready ∧ t.depth = s.depth ∧ t.taken = s.taken ∧
      t.prefer = s.prefer := by
  cases h with
  | pushOwnerRefused i fresh dead =>
      have hi : i = item := by
        simp only [Op.pushItem?] at hitem
        injection hitem with h
      rw [hi]
      rw [hi] at fresh
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · exact List.mem_cons.mpr (Or.inl rfl)
      · intro hmem
        exact fresh (hinv.marked_subset item hmem)
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
  | tryPushForeignRefused i fresh blocked =>
      have hi : i = item := by
        simp only [Op.pushItem?] at hitem
        injection hitem with h
      rw [hi]
      rw [hi] at fresh
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · exact List.mem_cons.mpr (Or.inl rfl)
      · intro hmem
        exact fresh (hinv.marked_subset item hmem)
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
  | pushAfterCloseRefused i fresh dead =>
      have hi : i = item := by
        simp only [Op.pushItem?] at hitem
        injection hitem with h
      rw [hi]
      rw [hi] at fresh
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · exact List.mem_cons.mpr (Or.inl rfl)
      · intro hmem
        exact fresh (hinv.marked_subset item hmem)
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl

theorem accepted_push_marks_and_queues
    {op : Op} {s t : State} {item : ItemId}
    (h : Step op s (.push .accepted) t)
    (hitem : op.pushItem? = some item) (hinv : Inv s) :
    item ∈ t.seen ∧ item ∈ t.marked ∧ t.depth = s.depth + 1 ∧
      (op = .pushOwner item → t.owner = s.owner ++ [item] ∧ t.ready = s.ready) ∧
      (op ≠ .pushOwner item → t.foreign = s.foreign ++ [item] ∧ t.ready = true) := by
  have _ := hinv
  cases h with
  | pushOwnerAccepted i fresh live =>
      have hi : i = item := by
        simp only [Op.pushItem?] at hitem
        injection hitem with h
      rw [hi]
      refine ⟨?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · exact List.mem_cons.mpr (Or.inl rfl)
      · rfl
      · intro _
        exact ⟨rfl, rfl⟩
      · intro hne
        exact absurd rfl hne
  | tryPushForeignAccepted i fresh admissible live =>
      have hi : i = item := by
        simp only [Op.pushItem?] at hitem
        injection hitem with h
      rw [hi]
      refine ⟨?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · exact List.mem_cons.mpr (Or.inl rfl)
      · rfl
      · intro hEq
        cases hEq
      · intro _
        exact ⟨rfl, rfl⟩
  | pushAfterCloseAccepted i fresh live =>
      have hi : i = item := by
        simp only [Op.pushItem?] at hitem
        injection hitem with h
      rw [hi]
      refine ⟨?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · exact List.mem_cons.mpr (Or.inl rfl)
      · rfl
      · intro hEq
        cases hEq
      · intro _
        exact ⟨rfl, rfl⟩

theorem take_transfers_owned_ref {s t : State} {item : ItemId}
    (h : Step .take s (.take (.some item)) t) (hinv : Inv s) :
    item ∈ t.held ∧ item ∉ (t.owner ++ t.foreign ++ t.backlog) ∧
      t.depth + 1 = s.depth ∧ t.taken = s.taken + 1 ∧ t.prefer = 0 ∧
      t.closed = s.closed ∧ t.destroyed = s.destroyed := by
  cases h with
  | takeOwner _ rest live hOwner =>
      have hnot : item ∉ (rest ++ s.foreign ++ s.backlog) := by
        have hnd :
            (item :: (rest ++ s.foreign ++ s.backlog ++ s.held ++ s.released)).Nodup := by
          have h := hinv.partition_nodup
          rw [hOwner] at h
          simpa [List.append_assoc] using h
        have hnotAll := (List.nodup_cons.mp hnd).1
        intro hmem
        exact hnotAll (by
          have h1 : item ∈ (rest ++ s.foreign ++ s.backlog) ++ (s.held ++ s.released) :=
            mem_append_of_mem_left hmem
          simpa [List.append_assoc] using h1)
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · simpa using hnot
      · rw [hinv.depth_eq, hOwner]
        simp only [List.length_cons]
        omega
      · rfl
      · rfl
      · rfl
      · rfl
  | takeBacklog _ rest live hOwner hBacklog =>
      have hnd : (s.foreign ++ item :: (rest ++ s.held ++ s.released)).Nodup := by
        have h := hinv.partition_nodup
        rw [hOwner, hBacklog] at h
        simpa [List.append_assoc] using h
      obtain ⟨hF, hrestAll⟩ := not_mem_of_nodup_append_cons hnd
      have hrest : item ∉ rest := by
        intro hr
        exact hrestAll (by
          have h1 : item ∈ rest ++ (s.held ++ s.released) := mem_append_of_mem_left hr
          simpa [List.append_assoc] using h1)
      have hnot : item ∉ (s.owner ++ s.foreign ++ rest) := by
        intro hmem
        have hmem' : item ∈ s.foreign ++ rest := by simpa [hOwner] using hmem
        rcases List.mem_append.mp hmem' with hf | hr
        · exact hF hf
        · exact hrest hr
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · simpa [hOwner] using hnot
      · rw [hinv.depth_eq, hOwner, hBacklog]
        simp only [List.length_cons, List.length_nil]
        omega
      · rfl
      · rfl
      · rfl
      · rfl
  | takeInbound _ rest live hOwner hBacklog hReady hForeign =>
      have hnd : (item :: (rest ++ s.held ++ s.released)).Nodup := by
        have h := hinv.partition_nodup
        rw [hOwner, hBacklog, hForeign] at h
        simpa [List.append_assoc] using h
      have hrest : item ∉ rest := by
        have hnotAll := (List.nodup_cons.mp hnd).1
        intro hr
        exact hnotAll (by
          have h1 : item ∈ rest ++ (s.held ++ s.released) := mem_append_of_mem_left hr
          simpa [List.append_assoc] using h1)
      have hnot : item ∉ (s.owner ++ ([] : List ItemId) ++ rest) := by
        intro hmem
        have hmem' : item ∈ rest := by simpa [hOwner, hBacklog] using hmem
        exact hrest hmem'
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · exact List.mem_cons.mpr (Or.inl rfl)
      · simpa [hOwner, hBacklog] using hnot
      · rw [hinv.depth_eq, hOwner, hBacklog, hForeign]
        simp only [List.length_cons, List.length_nil]
        omega
      · rfl
      · rfl
      · rfl
      · rfl

theorem take_none_is_stutter {s t : State}
    (h : Step .take s (.take .none) t) (hinv : Inv s) : t = s := by
  cases h with
  | takeDestroyed dead => rfl
  | takeStaleReady live hOwner hBacklog hForeign hReady =>
      exfalso
      have hr := hinv.ready_iff
      rw [hReady, hForeign] at hr
      simp at hr
  | takeEmpty live hOwner hBacklog hReady => rfl

theorem stale_ready_unreachable {s : State} (hinv : Inv s) :
    s.ready = true → s.foreign ≠ [] := by
  intro hready hforeign
  have h := hinv.ready_iff
  rw [hready, hforeign] at h
  simp at h

theorem destroy_releases_queues_once {s t : State}
    (h : Step .destroy s .unit t) (hinv : Inv s) (hlive : s.destroyed = false) :
    t.closed = true ∧ t.destroyed = true ∧ t.owner = [] ∧ t.foreign = [] ∧
      t.backlog = [] ∧ t.ready = false ∧ t.depth = 0 ∧ t.taken = s.taken ∧
      t.prefer = s.prefer ∧ t.held = s.held ∧
      t.released.Perm (s.released ++ s.owner ++ s.foreign ++ s.backlog) := by
  have _ := hinv
  cases h with
  | destroyLive live =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · exact List.Perm.refl _
  | destroyDestroyed dead =>
      rw [hlive] at dead
      cases dead

theorem finalize_releases_queues_once {s t : State}
    (h : Step .finalize s .unit t) (hinv : Inv s) (hlive : s.destroyed = false) :
    t.closed = true ∧ t.destroyed = true ∧ t.owner = [] ∧ t.foreign = [] ∧
      t.backlog = [] ∧ t.ready = false ∧ t.depth = 0 ∧ t.taken = s.taken ∧
      t.prefer = s.prefer ∧ t.held = s.held ∧
      t.released.Perm (s.released ++ s.owner ++ s.foreign ++ s.backlog) := by
  have _ := hinv
  cases h with
  | finalizeLive live =>
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · rfl
      · exact List.Perm.refl _
  | finalizeDestroyed dead =>
      rw [hlive] at dead
      cases dead

theorem destroy_finalize_idempotent {s t u : State}
    (h1 : Step .destroy s .unit t) (h2 : Step .finalize t .unit u)
    (hinv : Inv s) : u = t := by
  have _ := hinv
  have htd : t.destroyed = true := by
    cases h1 with
    | destroyLive live => rfl
    | destroyDestroyed dead => exact dead
  cases h2 with
  | finalizeLive live =>
      rw [htd] at live
      cases live
  | finalizeDestroyed dead => rfl

theorem finalize_destroy_idempotent {s t u : State}
    (h1 : Step .finalize s .unit t) (h2 : Step .destroy t .unit u)
    (hinv : Inv s) : u = t := by
  have _ := hinv
  have htd : t.destroyed = true := by
    cases h1 with
    | finalizeLive live => rfl
    | finalizeDestroyed dead => exact dead
  cases h2 with
  | destroyLive live =>
      rw [htd] at live
      cases live
  | destroyDestroyed dead => rfl

/-! ## Reachable witnesses and mutation controls -/

theorem reachable_take_order_witness :
    ∃ s : State,
      Trace Step init
        [.pushOwner 1, .pushOwner 2, .tryPushForeign 3, .take, .take,
         .tryPushForeign 4, .take, .take, .take]
        [.push .accepted, .push .accepted, .push .accepted,
         .take (.some 1), .take (.some 2), .push .accepted,
         .take (.some 3), .take (.some 4), .take .none] s ∧
      s.owner = [] ∧ s.foreign = [] ∧ s.backlog = [] ∧
      s.depth = 0 ∧ s.taken = 4 ∧ s.prefer = 0 := by
  let s1 : State :=
    { init with owner := init.owner ++ [1], depth := init.depth + 1,
                seen := 1 :: init.seen, marked := 1 :: init.marked }
  let s2 : State :=
    { s1 with owner := s1.owner ++ [2], depth := s1.depth + 1,
               seen := 2 :: s1.seen, marked := 2 :: s1.marked }
  let s3 : State :=
    { s2 with foreign := s2.foreign ++ [3], depth := s2.depth + 1, ready := true,
               seen := 3 :: s2.seen, marked := 3 :: s2.marked }
  let s4 : State :=
    { s3 with owner := [2], depth := s3.depth - 1, taken := s3.taken + 1,
               prefer := 0, held := 1 :: s3.held }
  let s5 : State :=
    { s4 with owner := [], depth := s4.depth - 1, taken := s4.taken + 1,
               prefer := 0, held := 2 :: s4.held }
  let s6 : State :=
    { s5 with foreign := s5.foreign ++ [4], depth := s5.depth + 1, ready := true,
               seen := 4 :: s5.seen, marked := 4 :: s5.marked }
  let s7 : State :=
    { s6 with foreign := [], backlog := [4], ready := false, depth := s6.depth - 1,
               taken := s6.taken + 1, prefer := 0, held := 3 :: s6.held }
  let s8 : State :=
    { s7 with backlog := [], depth := s7.depth - 1, taken := s7.taken + 1,
               prefer := 0, held := 4 :: s7.held }
  let s9 : State := s8
  have h1 : Step (.pushOwner 1) init (.push .accepted) s1 :=
    Step.pushOwnerAccepted 1 (by decide) rfl
  have h2 : Step (.pushOwner 2) s1 (.push .accepted) s2 :=
    Step.pushOwnerAccepted 2 (by decide) rfl
  have h3 : Step (.tryPushForeign 3) s2 (.push .accepted) s3 :=
    Step.tryPushForeignAccepted 3 (by decide) rfl rfl
  have h4 : Step .take s3 (.take (.some 1)) s4 :=
    Step.takeOwner 1 [2] rfl (by decide)
  have h5 : Step .take s4 (.take (.some 2)) s5 :=
    Step.takeOwner 2 [] rfl (by decide)
  have h6 : Step (.tryPushForeign 4) s5 (.push .accepted) s6 :=
    Step.tryPushForeignAccepted 4 (by decide) rfl rfl
  have h7 : Step .take s6 (.take (.some 3)) s7 :=
    Step.takeInbound 3 [4] rfl (by decide) (by decide) (by decide) (by decide)
  have h8 : Step .take s7 (.take (.some 4)) s8 :=
    Step.takeBacklog 4 [] rfl (by decide) (by decide)
  have h9 : Step .take s8 (.take .none) s9 :=
    Step.takeEmpty rfl (by decide) (by decide) (by decide)
  have tr : Trace Step init
      [.pushOwner 1, .pushOwner 2, .tryPushForeign 3, .take, .take,
       .tryPushForeign 4, .take, .take, .take]
      [.push .accepted, .push .accepted, .push .accepted,
       .take (.some 1), .take (.some 2), .push .accepted,
       .take (.some 3), .take (.some 4), .take .none] s9 :=
    Trace.cons h1 (Trace.cons h2 (Trace.cons h3 (Trace.cons h4 (Trace.cons h5
      (Trace.cons h6 (Trace.cons h7 (Trace.cons h8 (Trace.cons h9 (Trace.nil s9)))))))))
  refine ⟨s9, tr, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide

theorem reachable_close_destroy_witness :
    ∃ s : State,
      Trace Step init
        [.tryPushForeign 10, .closeAdmission, .tryPushForeign 11, .pushOwner 12,
         .pushAfterClose 13, .take, .take, .destroy, .destroy, .finalize]
        [.push .accepted, .unit, .push .refused, .push .accepted, .push .accepted,
         .take (.some 12), .take (.some 10), .unit, .unit, .unit] s ∧
      s.closed = true ∧ s.destroyed = true ∧
      s.owner = [] ∧ s.foreign = [] ∧ s.backlog = [] ∧ s.ready = false ∧
      s.depth = 0 ∧ s.taken = 2 ∧ s.prefer = 0 ∧
      s.held = [10, 12] ∧ s.released = [11, 13] ∧
      11 ∈ s.released ∧ 11 ∉ s.marked ∧
      Step .destroy s .unit s ∧ Step .finalize s .unit s := by
  let s1 : State :=
    { init with foreign := init.foreign ++ [10], depth := init.depth + 1, ready := true,
                seen := 10 :: init.seen, marked := 10 :: init.marked }
  let s2 : State := { s1 with closed := true }
  let s3 : State := { s2 with seen := 11 :: s2.seen, released := 11 :: s2.released }
  let s4 : State :=
    { s3 with owner := s3.owner ++ [12], depth := s3.depth + 1,
               seen := 12 :: s3.seen, marked := 12 :: s3.marked }
  let s5 : State :=
    { s4 with foreign := s4.foreign ++ [13], depth := s4.depth + 1, ready := true,
               seen := 13 :: s4.seen, marked := 13 :: s4.marked }
  let s6 : State :=
    { s5 with owner := [], depth := s5.depth - 1, taken := s5.taken + 1,
               prefer := 0, held := 12 :: s5.held }
  let s7 : State :=
    { s6 with foreign := [], backlog := [13], ready := false, depth := s6.depth - 1,
               taken := s6.taken + 1, prefer := 0, held := 10 :: s6.held }
  let s8 : State :=
    { s7 with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
               ready := false, depth := 0,
               released := s7.released ++ s7.owner ++ s7.foreign ++ s7.backlog }
  let s9 : State := s8
  let s10 : State := s9
  have h1 : Step (.tryPushForeign 10) init (.push .accepted) s1 :=
    Step.tryPushForeignAccepted 10 (by decide) rfl rfl
  have h2 : Step .closeAdmission s1 .unit s2 :=
    Step.closeAdmission (s := s1)
  have h3 : Step (.tryPushForeign 11) s2 (.push .refused) s3 :=
    Step.tryPushForeignRefused 11 (by decide) (Or.inl rfl)
  have h4 : Step (.pushOwner 12) s3 (.push .accepted) s4 :=
    Step.pushOwnerAccepted 12 (by decide) rfl
  have h5 : Step (.pushAfterClose 13) s4 (.push .accepted) s5 :=
    Step.pushAfterCloseAccepted 13 (by decide) rfl
  have h6 : Step .take s5 (.take (.some 12)) s6 :=
    Step.takeOwner 12 [] rfl (by decide)
  have h7 : Step .take s6 (.take (.some 10)) s7 :=
    Step.takeInbound 10 [13] rfl (by decide) (by decide) (by decide) (by decide)
  have h8 : Step .destroy s7 .unit s8 :=
    Step.destroyLive (s := s7) rfl
  have h9 : Step .destroy s8 .unit s9 :=
    Step.destroyDestroyed (s := s8) rfl
  have h10 : Step .finalize s9 .unit s10 :=
    Step.finalizeDestroyed (s := s9) rfl
  have tr : Trace Step init
      [.tryPushForeign 10, .closeAdmission, .tryPushForeign 11, .pushOwner 12,
       .pushAfterClose 13, .take, .take, .destroy, .destroy, .finalize]
      [.push .accepted, .unit, .push .refused, .push .accepted, .push .accepted,
       .take (.some 12), .take (.some 10), .unit, .unit, .unit] s10 :=
    Trace.cons h1 (Trace.cons h2 (Trace.cons h3 (Trace.cons h4 (Trace.cons h5
      (Trace.cons h6 (Trace.cons h7 (Trace.cons h8 (Trace.cons h9
        (Trace.cons h10 (Trace.nil s10))))))))))
  refine ⟨s10, tr, ?_⟩
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · decide
  · exact Step.destroyDestroyed (s := s10) rfl
  · exact Step.finalizeDestroyed (s := s10) rfl

theorem reachable_prefer_witness :
    ∃ (sPref sFail sCleared sFinal : State),
      Trace Step init [.setPrefer 42] [.unit] sPref ∧
      Step .take sPref (.take .none) sFail ∧
      sFail.prefer = 42 ∧
      Trace Step sFail [.pushOwner 1, .take]
        [.push .accepted, .take (.some 1)] sCleared ∧
      sCleared.prefer = 0 ∧
      Trace Step sCleared [.setPrefer 7, .pushOwner 2, .destroy]
        [.unit, .push .accepted, .unit] sFinal ∧
      sFinal.prefer = 7 ∧ sFinal.destroyed = true ∧
      sFinal.held = [1] ∧ sFinal.released = [2] := by
  let sPref : State := { init with prefer := 42 }
  let sFail : State := sPref
  let s3 : State :=
    { sFail with owner := sFail.owner ++ [1], depth := sFail.depth + 1,
                 seen := 1 :: sFail.seen, marked := 1 :: sFail.marked }
  let sCleared : State :=
    { s3 with owner := [], depth := s3.depth - 1, taken := s3.taken + 1,
               prefer := 0, held := 1 :: s3.held }
  let s5 : State := { sCleared with prefer := 7 }
  let s6 : State :=
    { s5 with owner := s5.owner ++ [2], depth := s5.depth + 1,
               seen := 2 :: s5.seen, marked := 2 :: s5.marked }
  let sFinal : State :=
    { s6 with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
               ready := false, depth := 0,
               released := s6.released ++ s6.owner ++ s6.foreign ++ s6.backlog }
  have hPref : Step (.setPrefer 42) init .unit sPref :=
    Step.setPrefer (s := init) 42
  have trPref : Trace Step init [.setPrefer 42] [.unit] sPref :=
    Trace.cons hPref (Trace.nil sPref)
  have hFail : Step .take sPref (.take .none) sFail :=
    Step.takeEmpty (s := sPref) rfl (by decide) (by decide) (by decide)
  have hPush1 : Step (.pushOwner 1) sFail (.push .accepted) s3 :=
    Step.pushOwnerAccepted 1 (by decide) rfl
  have hTake1 : Step .take s3 (.take (.some 1)) sCleared :=
    Step.takeOwner 1 [] rfl (by decide)
  have trCleared : Trace Step sFail [.pushOwner 1, .take]
      [.push .accepted, .take (.some 1)] sCleared :=
    Trace.cons hPush1 (Trace.cons hTake1 (Trace.nil sCleared))
  have hSet7 : Step (.setPrefer 7) sCleared .unit s5 :=
    Step.setPrefer (s := sCleared) 7
  have hPush2 : Step (.pushOwner 2) s5 (.push .accepted) s6 :=
    Step.pushOwnerAccepted 2 (by decide) rfl
  have hDestroy : Step .destroy s6 .unit sFinal :=
    Step.destroyLive (s := s6) rfl
  have trFinal : Trace Step sCleared [.setPrefer 7, .pushOwner 2, .destroy]
      [.unit, .push .accepted, .unit] sFinal :=
    Trace.cons hSet7 (Trace.cons hPush2 (Trace.cons hDestroy (Trace.nil sFinal)))
  refine ⟨sPref, sFail, sCleared, sFinal, trPref, hFail, by decide,
    trCleared, by decide, trFinal, by decide, by decide, by decide, by decide⟩

theorem mutant_unmarked_foreign_push_breaks_inv :
    ∃ (s t t' : State),
      Trace Step init [.tryPushForeign 0] [.push .accepted] s ∧
      Step (.tryPushForeign 1) s (.push .accepted) t ∧
      t' = { t with marked := s.marked } ∧
      1 ∈ t'.owner ++ t'.foreign ++ t'.backlog ∧ 1 ∉ t'.marked ∧
      ¬ Inv t' := by
  let s : State :=
    { init with foreign := init.foreign ++ [0], depth := init.depth + 1, ready := true,
                seen := 0 :: init.seen, marked := 0 :: init.marked }
  let t : State :=
    { s with foreign := s.foreign ++ [1], depth := s.depth + 1, ready := true,
               seen := 1 :: s.seen, marked := 1 :: s.marked }
  let t' : State := { t with marked := s.marked }
  have hPre : Step (.tryPushForeign 0) init (.push .accepted) s :=
    Step.tryPushForeignAccepted 0 (by decide) rfl rfl
  have trPre : Trace Step init [.tryPushForeign 0] [.push .accepted] s :=
    Trace.cons hPre (Trace.nil s)
  have hStep : Step (.tryPushForeign 1) s (.push .accepted) t :=
    Step.tryPushForeignAccepted 1 (by decide) rfl rfl
  refine ⟨s, t, t', trPre, hStep, rfl, by decide, by decide, ?_⟩
  intro hinv
  have hq : 1 ∈ t'.owner ++ t'.foreign ++ t'.backlog := by decide
  have hn : 1 ∉ t'.marked := by decide
  exact hn (hinv.queued_marked 1 hq)

theorem mutant_foreign_push_missing_ready_breaks_inv :
    ∃ (s t t' : State),
      Trace Step init [.pushOwner 0] [.push .accepted] s ∧
      Step (.tryPushForeign 1) s (.push .accepted) t ∧
      t' = { t with ready := s.ready } ∧
      t'.foreign = [1] ∧ t'.ready = false ∧
      ¬ Inv t' := by
  let s : State :=
    { init with owner := init.owner ++ [0], depth := init.depth + 1,
                seen := 0 :: init.seen, marked := 0 :: init.marked }
  let t : State :=
    { s with foreign := s.foreign ++ [1], depth := s.depth + 1, ready := true,
               seen := 1 :: s.seen, marked := 1 :: s.marked }
  let t' : State := { t with ready := s.ready }
  have hPre : Step (.pushOwner 0) init (.push .accepted) s :=
    Step.pushOwnerAccepted 0 (by decide) rfl
  have trPre : Trace Step init [.pushOwner 0] [.push .accepted] s :=
    Trace.cons hPre (Trace.nil s)
  have hStep : Step (.tryPushForeign 1) s (.push .accepted) t :=
    Step.tryPushForeignAccepted 1 (by decide) rfl rfl
  refine ⟨s, t, t', trPre, hStep, rfl, by decide, by decide, ?_⟩
  intro hinv
  have hf : t'.foreign = [1] := by decide
  have hr : t'.ready = false := by decide
  have h := hinv.ready_iff
  rw [hf, hr] at h
  exact absurd h (by decide)

theorem mutant_foreign_push_ignoring_close_breaks_spec :
    ∃ (s t' : State),
      Trace Step init [.closeAdmission] [.unit] s ∧
      s.closed = true ∧ s.destroyed = false ∧
      t' = { s with foreign := s.foreign ++ [1], depth := s.depth + 1, ready := true, seen := 1 :: s.seen, marked := 1 :: s.marked } ∧
      (spec (project s) (.tryPushForeign 1)).1 = .push .refused ∧
      (.push .accepted, project t') ≠ spec (project s) (.tryPushForeign 1) := by
  let s : State := { init with closed := true }
  let t' : State :=
    { s with foreign := s.foreign ++ [1], depth := s.depth + 1, ready := true,
               seen := 1 :: s.seen, marked := 1 :: s.marked }
  have hPre : Step .closeAdmission init .unit s :=
    Step.closeAdmission (s := init)
  have trPre : Trace Step init [.closeAdmission] [.unit] s :=
    Trace.cons hPre (Trace.nil s)
  have hSpec : spec (project s) (.tryPushForeign 1) = (.push .refused, project s) := by
    decide
  refine ⟨s, t', trPre, by decide, by decide, rfl, ?_, ?_⟩
  · rw [hSpec]
  · rw [hSpec]
    intro hpair
    injection hpair with hout _
    injection hout with hp
    cases hp

theorem mutant_take_skipping_backlog_breaks_order :
    ∃ (s tMut : State),
      Trace Step init
        [.tryPushForeign 1, .tryPushForeign 2, .take, .tryPushForeign 3]
        [.push .accepted, .push .accepted, .take (.some 1), .push .accepted] s ∧
      s.owner = [] ∧ s.backlog = [2] ∧ s.foreign = [3] ∧ s.ready = true ∧
      (spec (project s) .take).1 = .take (.some 2) ∧
      tMut = { s with foreign := [], backlog := [], ready := false, depth := s.depth - 1, taken := s.taken + 1, prefer := 0, held := 3 :: s.held } ∧
      (.take (.some 3), project tMut) ≠ spec (project s) .take := by
  let s1 : State :=
    { init with foreign := init.foreign ++ [1], depth := init.depth + 1, ready := true,
                seen := 1 :: init.seen, marked := 1 :: init.marked }
  let s2 : State :=
    { s1 with foreign := s1.foreign ++ [2], depth := s1.depth + 1, ready := true,
               seen := 2 :: s1.seen, marked := 2 :: s1.marked }
  let s3 : State :=
    { s2 with foreign := [], backlog := [2], ready := false, depth := s2.depth - 1,
               taken := s2.taken + 1, prefer := 0, held := 1 :: s2.held }
  let s : State :=
    { s3 with foreign := s3.foreign ++ [3], depth := s3.depth + 1, ready := true,
               seen := 3 :: s3.seen, marked := 3 :: s3.marked }
  let tMut : State :=
    { s with foreign := [], backlog := [], ready := false, depth := s.depth - 1,
             taken := s.taken + 1, prefer := 0, held := 3 :: s.held }
  have h1 : Step (.tryPushForeign 1) init (.push .accepted) s1 :=
    Step.tryPushForeignAccepted 1 (by decide) rfl rfl
  have h2 : Step (.tryPushForeign 2) s1 (.push .accepted) s2 :=
    Step.tryPushForeignAccepted 2 (by decide) rfl rfl
  have h3 : Step .take s2 (.take (.some 1)) s3 :=
    Step.takeInbound 1 [2] rfl (by decide) (by decide) (by decide) (by decide)
  have h4 : Step (.tryPushForeign 3) s3 (.push .accepted) s :=
    Step.tryPushForeignAccepted 3 (by decide) rfl rfl
  have tr : Trace Step init
      [.tryPushForeign 1, .tryPushForeign 2, .take, .tryPushForeign 3]
      [.push .accepted, .push .accepted, .take (.some 1), .push .accepted] s :=
    Trace.cons h1 (Trace.cons h2 (Trace.cons h3 (Trace.cons h4 (Trace.nil s))))
  have hSpec : (spec (project s) .take).1 = .take (.some 2) := by
    decide
  refine ⟨s, tMut, tr, by decide, by decide, by decide, by decide, hSpec, rfl, ?_⟩
  intro hpair
  injection hpair with hout _
  injection hout with hsome
  injection hsome with hnum
  cases hnum

theorem mutant_failed_take_clearing_prefer_breaks_spec :
    ∃ (s tMut : State),
      Trace Step init [.setPrefer 7] [.unit] s ∧
      s.prefer = 7 ∧ s.owner = [] ∧ s.backlog = [] ∧ s.ready = false ∧
      tMut = { s with prefer := 0 } ∧
      (spec (project s) .take).1 = .take .none ∧
      (spec (project s) .take).2.prefer = 7 ∧
      (.take .none, project tMut) ≠ spec (project s) .take := by
  let s : State := { init with prefer := 7 }
  let tMut : State := { s with prefer := 0 }
  have hPre : Step (.setPrefer 7) init .unit s :=
    Step.setPrefer (s := init) 7
  have trPre : Trace Step init [.setPrefer 7] [.unit] s :=
    Trace.cons hPre (Trace.nil s)
  have hSpec : spec (project s) .take = (.take .none, project s) := by
    decide
  refine ⟨s, tMut, trPre, by decide, by decide, by decide, by decide, rfl, ?_, ?_, ?_⟩
  · rw [hSpec]
  · rw [hSpec]
    decide
  · rw [hSpec]
    intro hpair
    injection hpair with _ hv
    have hp := congrArg View.prefer hv
    have h0 : (project tMut).prefer = 0 := by decide
    have h7 : (project s).prefer = 7 := by decide
    rw [h0, h7] at hp
    exact absurd hp (by decide)

theorem mutant_destroy_leaving_queues_breaks_inv :
    ∃ (s tMut : State),
      Trace Step init [.pushOwner 1] [.push .accepted] s ∧
      s.owner = [1] ∧ s.depth = 1 ∧ s.destroyed = false ∧
      tMut = { s with closed := true, destroyed := true } ∧
      tMut.destroyed = true ∧ tMut.owner = [1] ∧
      ¬ Inv tMut := by
  let s : State :=
    { init with owner := init.owner ++ [1], depth := init.depth + 1,
                seen := 1 :: init.seen, marked := 1 :: init.marked }
  let tMut : State := { s with closed := true, destroyed := true }
  have hPre : Step (.pushOwner 1) init (.push .accepted) s :=
    Step.pushOwnerAccepted 1 (by decide) rfl
  have trPre : Trace Step init [.pushOwner 1] [.push .accepted] s :=
    Trace.cons hPre (Trace.nil s)
  refine ⟨s, tMut, trPre, by decide, by decide, by decide, rfl, by decide, by decide, ?_⟩
  intro hinv
  have hshape := hinv.destroyed_shape (by decide : tMut.destroyed = true)
  have howner : tMut.owner = [] := hshape.2.1
  have howner1 : tMut.owner = [1] := by decide
  rw [howner1] at howner
  cases howner

theorem mutant_destroy_releasing_held_breaks_inv :
    ∃ (s tMut : State),
      Trace Step init [.pushOwner 1, .take]
        [.push .accepted, .take (.some 1)] s ∧
      1 ∈ s.held ∧ s.owner = [] ∧
      tMut = { s with closed := true, destroyed := true, owner := [], foreign := [], backlog := [], ready := false, depth := 0, released := s.released ++ s.owner ++ s.foreign ++ s.backlog ++ s.held } ∧
      tMut.held = [1] ∧ tMut.released = [1] ∧
      ¬ (tMut.owner ++ tMut.foreign ++ tMut.backlog ++ tMut.held ++
          tMut.released).Nodup ∧
      ¬ Inv tMut := by
  let s1 : State :=
    { init with owner := init.owner ++ [1], depth := init.depth + 1,
                seen := 1 :: init.seen, marked := 1 :: init.marked }
  let s : State :=
    { s1 with owner := [], depth := s1.depth - 1, taken := s1.taken + 1,
               prefer := 0, held := 1 :: s1.held }
  let tMut : State :=
    { s with closed := true, destroyed := true, owner := [], foreign := [], backlog := [],
             ready := false, depth := 0,
             released := s.released ++ s.owner ++ s.foreign ++ s.backlog ++ s.held }
  have h1 : Step (.pushOwner 1) init (.push .accepted) s1 :=
    Step.pushOwnerAccepted 1 (by decide) rfl
  have h2 : Step .take s1 (.take (.some 1)) s :=
    Step.takeOwner 1 [] rfl (by decide)
  have trPre : Trace Step init [.pushOwner 1, .take]
      [.push .accepted, .take (.some 1)] s :=
    Trace.cons h1 (Trace.cons h2 (Trace.nil s))
  have hpart : tMut.owner ++ tMut.foreign ++ tMut.backlog ++ tMut.held ++
      tMut.released = [1, 1] := by decide
  have hnot : ¬ (tMut.owner ++ tMut.foreign ++ tMut.backlog ++ tMut.held ++
      tMut.released).Nodup := by
    rw [hpart]
    intro hnd
    exact (List.nodup_cons.mp hnd).1 (by simp)
  refine ⟨s, tMut, trPre, by decide, by decide, rfl, by decide, by decide, hnot, ?_⟩
  intro hinv
  exact hnot hinv.partition_nodup

end LeanIn.Model.PinnedCellCore

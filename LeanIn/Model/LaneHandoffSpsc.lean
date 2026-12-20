module

public import Std

public section
/-!
# The lane-handoff single-producer/single-consumer arm and doorbell core

A concrete state and transition model for the bounded single-producer/single-consumer
ring in `c/lane_handoff_spsc.c`: the capacity, slot array, head and packed tail/armed
word, phase, cancellation and sticky wake fault, endpoint owners, a coalesced doorbell
bit, the marked payload ledger, dropped residuals and shell references.

The operations are serialized in script order under the ordered atomic operations as
written in the C source. The model is pure; it imports no runtime module.
-/

namespace LeanIn.Model.LaneHandoffSpsc

def spscCounterMod : Nat := 2 ^ 63
def spscMaxCapacity : Nat := 2 ^ 62
def spscWrap (n : Nat) : Nat := n % spscCounterMod
def spscOcc (head tail : Nat) : Nat := (tail + spscCounterMod - head) % spscCounterMod
def spscIsPow2 (n : Nat) : Bool := (List.range 62).any (fun k => n == 2 ^ k)
def spscValidCapacity (cap : Nat) : Bool :=
  decide (0 < cap ∧ cap < spscMaxCapacity) && spscIsPow2 cap

inductive SpscPhase where
  | open | closing | closed
deriving DecidableEq, Repr

inductive SpscOfferOutcome where
  | accepted | full | closed | wrongOwner | wakeFailed
deriving DecidableEq, Repr

inductive SpscCutOutcome where
  | cut | alreadyCut | wrongOwner | wakeFailed
deriving DecidableEq, Repr

inductive SpscTakeOutcome where
  | item (payload : Nat) | empty | closed | wrongOwner
deriving DecidableEq, Repr

inductive SpscArmOutcome where
  | armed | drain | closed | wrongOwner | wakeFailed
deriving DecidableEq, Repr

inductive SpscWakeDrainOutcome where
  | noWake | woke | wrongOwner | wakeFailed
deriving DecidableEq, Repr

inductive SpscAttachOutcome where
  | attached | alreadyAttached | closed
deriving DecidableEq, Repr

inductive SpscPayloadEffect where
  | untouched | markedAndRetained | movedOut | droppedResidual
deriving DecidableEq, Repr

inductive SpscKickOutcome where
  | delivered | failed
deriving DecidableEq, Repr

inductive SpscDoorbellRead where
  | woke | empty | failed
deriving DecidableEq, Repr

structure SpscState where
  capacity : Nat := 1
  slots : List (Option Nat) := [none]
  head : Nat := 0
  tail : Nat := 0
  armed : Bool := false
  phase : SpscPhase := .open
  cancelled : Bool := false
  wakeFailed : Bool := false
  producerOwner : Option Nat := none
  consumerOwner : Option Nat := none
  doorbellPending : Bool := false
  marked : List Nat := []
  dropped : List Nat := []
  shellCount : Nat := 1
deriving DecidableEq, Repr

def spscInitial : SpscState := {}

def spscSlotIndex (s : SpscState) (i : Nat) : Nat :=
  if s.capacity = 0 then 0 else (s.head + i) % s.capacity

def spscQueued (s : SpscState) : List Nat :=
  if s.capacity = 0 then []
  else (List.range (spscOcc s.head s.tail)).filterMap (fun i =>
    match s.slots[spscSlotIndex s i]? with
    | some (some pid) => some pid
    | _ => none)

structure SpscInv (s : SpscState) : Prop where
  capacity_valid : spscValidCapacity s.capacity = true
  head_bound : s.head < spscCounterMod
  tail_bound : s.tail < spscCounterMod
  occupied_bound : spscOcc s.head s.tail ≤ s.capacity
  slots_length : s.slots.length = s.capacity
  slots_canonical : ∀ i < s.capacity,
    (s.slots[(s.head + i) % s.capacity]?).join.isSome =
      decide (i < spscOcc s.head s.tail)
  nonopen_unarmed_unless_faulted : s.phase ≠ .open → s.wakeFailed = false → s.armed = false
  cancelled_nonopen : s.cancelled = true → s.phase ≠ .open
  wake_failed_nonopen : s.wakeFailed = true → s.phase ≠ .open
  marked_nodup : s.marked.Nodup
  shell_dead_quiescent : s.shellCount = 0 →
    s.slots = List.replicate s.capacity none ∧ s.head = 0 ∧ s.tail = 0 ∧
      s.armed = false ∧ s.phase = .closed ∧ s.doorbellPending = false

structure SpscOfferResult where
  state : SpscState
  outcome : SpscOfferOutcome
  effect : SpscPayloadEffect

structure SpscCutResult where
  state : SpscState
  outcome : SpscCutOutcome

structure SpscTakeResult where
  state : SpscState
  outcome : SpscTakeOutcome
  effect : SpscPayloadEffect

structure SpscArmResult where
  state : SpscState
  outcome : SpscArmOutcome

structure SpscWakeDrainResult where
  state : SpscState
  outcome : SpscWakeDrainOutcome

structure SpscAttachResult where
  state : SpscState
  outcome : SpscAttachOutcome

structure SpscReleaseResult where
  state : SpscState
  dropped : List Nat

def spscNew (capacity : Nat) : Option SpscState :=
  if spscValidCapacity capacity then
    some { spscInitial with capacity := capacity, slots := List.replicate capacity none }
  else none

def spscAttachProducer (s : SpscState) (owner : Nat) : SpscAttachResult :=
  if s.phase ≠ .open then
    { state := s, outcome := .closed }
  else if s.producerOwner.isSome then
    { state := s, outcome := .alreadyAttached }
  else
    { state := { s with producerOwner := some owner, shellCount := s.shellCount + 1 },
      outcome := .attached }

def spscAttachConsumer (s : SpscState) (owner : Nat) : SpscAttachResult :=
  if s.phase ≠ .open then
    { state := s, outcome := .closed }
  else if s.consumerOwner.isSome then
    { state := s, outcome := .alreadyAttached }
  else
    { state := { s with consumerOwner := some owner, shellCount := s.shellCount + 1 },
      outcome := .attached }

def spscOffer (s : SpscState) (owner : Nat) (pid : Nat) (kick : SpscKickOutcome) :
    SpscOfferResult :=
  if s.shellCount = 0 ∨ s.producerOwner ≠ some owner then
    { state := s, outcome := .wrongOwner, effect := .untouched }
  else if s.wakeFailed = true then
    { state := s, outcome := .wakeFailed, effect := .untouched }
  else if s.phase ≠ .open then
    { state := s, outcome := .closed, effect := .untouched }
  else if spscOcc s.head s.tail = s.capacity then
    { state := s, outcome := .full, effect := .untouched }
  else
    let idx := s.tail % s.capacity
    let published : SpscState :=
      { s with
          slots := s.slots.set idx (some pid)
          tail := spscWrap (s.tail + 1)
          armed := false
          marked := if pid ∈ s.marked then s.marked else s.marked ++ [pid] }
    if s.armed = true then
      match kick with
      | .delivered =>
          { state := { published with doorbellPending := true },
            outcome := .accepted, effect := .markedAndRetained }
      | .failed =>
          { state := { published with wakeFailed := true, phase := .closing },
            outcome := .wakeFailed, effect := .markedAndRetained }
    else
      { state := published, outcome := .accepted, effect := .markedAndRetained }

def spscCut (s : SpscState) (owner : Nat) (cancel : Bool) (kick : SpscKickOutcome) :
    SpscCutResult :=
  if s.shellCount = 0 ∨ s.producerOwner ≠ some owner then
    { state := s, outcome := .wrongOwner }
  else if s.wakeFailed = true then
    { state := s, outcome := .wakeFailed }
  else if s.phase ≠ .open then
    { state := s, outcome := .alreadyCut }
  else
    let base : SpscState :=
      { s with phase := .closing, cancelled := s.cancelled || cancel, armed := false }
    if s.armed = true then
      match kick with
      | .failed =>
          { state := { base with wakeFailed := true }, outcome := .wakeFailed }
      | .delivered =>
          { state := { base with doorbellPending := true }, outcome := .cut }
    else
      { state := base, outcome := .cut }

def spscClose (s : SpscState) (owner : Nat) (kick : SpscKickOutcome) : SpscCutResult :=
  spscCut s owner false kick
def spscCancel (s : SpscState) (owner : Nat) (kick : SpscKickOutcome) : SpscCutResult :=
  spscCut s owner true kick

def spscTake (s : SpscState) (owner : Nat) : SpscTakeResult :=
  if s.shellCount = 0 ∨ s.consumerOwner ≠ some owner then
    { state := s, outcome := .wrongOwner, effect := .untouched }
  else if spscOcc s.head s.tail > 0 then
    let idx := s.head % s.capacity
    let pid := match s.slots[idx]? with
      | some (some p) => p
      | _ => 0
    { state := { s with slots := s.slots.set idx none, head := spscWrap (s.head + 1) },
      outcome := .item pid, effect := .movedOut }
  else if s.phase = .open then
    { state := s, outcome := .empty, effect := .untouched }
  else
    { state := { s with phase := if s.phase = .closing then .closed else s.phase },
      outcome := .closed, effect := .untouched }

def spscArm (s : SpscState) (owner : Nat) : SpscArmResult :=
  if s.shellCount = 0 ∨ s.consumerOwner ≠ some owner then
    { state := s, outcome := .wrongOwner }
  else if s.wakeFailed = true then
    { state := s, outcome := .wakeFailed }
  else if spscOcc s.head s.tail > 0 then
    { state := s, outcome := .drain }
  else if s.phase ≠ .open then
    { state := { s with phase := if s.phase = .closing then .closed else s.phase },
      outcome := .closed }
  else if s.armed = true then
    { state := s, outcome := .armed }
  else
    { state := { s with armed := true }, outcome := .armed }

def spscDrainWake (s : SpscState) (owner : Nat) (read : SpscDoorbellRead) :
    SpscWakeDrainResult :=
  if s.shellCount = 0 ∨ s.consumerOwner ≠ some owner then
    { state := s, outcome := .wrongOwner }
  else
    match read with
    | .woke =>
        { state := { s with doorbellPending := false }, outcome := .woke }
    | .empty =>
        if s.wakeFailed = true then
          { state := s, outcome := .wakeFailed }
        else
          { state := s, outcome := .noWake }
    | .failed =>
        { state := { s with
            wakeFailed := true
            phase := (if s.phase = .open then .closing else s.phase) },
          outcome := .wakeFailed }

def spscReleaseShell (s : SpscState) : SpscReleaseResult :=
  if s.shellCount = 0 then
    { state := s, dropped := [] }
  else if s.shellCount > 1 then
    { state := { s with shellCount := s.shellCount - 1 }, dropped := [] }
  else
    let residual := spscQueued s
    { state := { s with
        shellCount := 0
        slots := List.replicate s.capacity none
        head := 0
        tail := 0
        armed := false
        phase := .closed
        doorbellPending := false
        dropped := s.dropped ++ residual },
      dropped := residual }

inductive SpscReach : SpscState → Prop where
  | new {capacity : Nat} {s : SpscState} : spscNew capacity = some s → SpscReach s
  | attachProducer {s : SpscState} {owner : Nat} {r : SpscAttachResult} :
      SpscReach s → spscAttachProducer s owner = r → SpscReach r.state
  | attachConsumer {s : SpscState} {owner : Nat} {r : SpscAttachResult} :
      SpscReach s → spscAttachConsumer s owner = r → SpscReach r.state
  | offer {s : SpscState} {owner pid : Nat} {kick : SpscKickOutcome}
      {r : SpscOfferResult} :
      SpscReach s → spscOffer s owner pid kick = r → SpscReach r.state
  | cut {s : SpscState} {owner : Nat} {cancel : Bool} {kick : SpscKickOutcome}
      {r : SpscCutResult} :
      SpscReach s → spscCut s owner cancel kick = r → SpscReach r.state
  | take {s : SpscState} {owner : Nat} {r : SpscTakeResult} :
      SpscReach s → spscTake s owner = r → SpscReach r.state
  | arm {s : SpscState} {owner : Nat} {r : SpscArmResult} :
      SpscReach s → spscArm s owner = r → SpscReach r.state
  | drainWake {s : SpscState} {owner : Nat} {read : SpscDoorbellRead}
      {r : SpscWakeDrainResult} :
      SpscReach s → spscDrainWake s owner read = r → SpscReach r.state
  | releaseShell {s : SpscState} {r : SpscReleaseResult} :
      SpscReach s → spscReleaseShell s = r → SpscReach r.state

private theorem spscCounterMod_pos : 0 < spscCounterMod := by
  unfold spscCounterMod
  decide

private theorem spscMaxCapacity_lt_counterMod : spscMaxCapacity < spscCounterMod := by
  unfold spscMaxCapacity spscCounterMod
  decide

private theorem valid_capacity_parts {cap : Nat} (h : spscValidCapacity cap = true) :
    0 < cap ∧ cap < spscMaxCapacity ∧ ∃ k < 62, cap = 2 ^ k := by
  unfold spscValidCapacity at h
  rw [Bool.and_eq_true] at h
  obtain ⟨hdec, hp2⟩ := h
  rw [decide_eq_true_eq] at hdec
  obtain ⟨k, hk, hkbeq⟩ := List.any_eq_true.mp hp2
  have hklt : k < 62 := List.mem_range.mp hk
  have hkeq : cap = 2 ^ k := beq_iff_eq.mp hkbeq
  exact ⟨hdec.1, hdec.2, k, hklt, hkeq⟩

private theorem valid_capacity_pos {cap : Nat} (h : spscValidCapacity cap = true) : 0 < cap :=
  (valid_capacity_parts h).1

private theorem valid_capacity_lt_max {cap : Nat} (h : spscValidCapacity cap = true) :
    cap < spscMaxCapacity :=
  (valid_capacity_parts h).2.1

private theorem valid_capacity_pow2 {cap : Nat} (h : spscValidCapacity cap = true) :
    ∃ k < 62, cap = 2 ^ k :=
  (valid_capacity_parts h).2.2

private theorem valid_capacity_lt_counterMod {cap : Nat} (h : spscValidCapacity cap = true) :
    cap < spscCounterMod := by
  have h1 := valid_capacity_lt_max h
  have h2 := spscMaxCapacity_lt_counterMod
  omega

private theorem pow2_dvd_counterMod {cap : Nat} (h : ∃ k < 62, cap = 2 ^ k) :
    cap ∣ spscCounterMod := by
  obtain ⟨k, hk, rfl⟩ := h
  unfold spscCounterMod
  exact Nat.pow_dvd_pow 2 (by omega)

private theorem mod_counterMod_mod_cap {cap : Nat}
    (hcap : ∃ k < 62, cap = 2 ^ k) (x : Nat) :
    x % spscCounterMod % cap = x % cap := by
  obtain ⟨q, hq⟩ := pow2_dvd_counterMod hcap
  rw [hq]
  exact Nat.mod_mul_right_mod x cap q

private theorem spscWrap_lt (n : Nat) : spscWrap n < spscCounterMod :=
  Nat.mod_lt n spscCounterMod_pos

private theorem spscWrap_mod_cap {cap : Nat} (hcap : ∃ k < 62, cap = 2 ^ k) (n : Nat) :
    spscWrap n % cap = n % cap :=
  mod_counterMod_mod_cap hcap n

private theorem spscWrap_add_mod_cap {cap n i : Nat}
    (hcap : ∃ k < 62, cap = 2 ^ k) :
    (spscWrap (n + 1) + i) % cap = (n + 1 + i) % cap := by
  rw [Nat.add_mod, spscWrap_mod_cap hcap]
  exact (Nat.add_mod (n + 1) i cap).symm

private theorem spscWrap_eq_of_lt {n : Nat} (h : n < spscCounterMod) :
    spscWrap n = n := by
  unfold spscWrap
  exact Nat.mod_eq_of_lt h

private theorem spscOcc_le_eq {head tail : Nat} (ht : tail < spscCounterMod)
    (hle : head ≤ tail) :
    spscOcc head tail = tail - head := by
  unfold spscOcc
  have hrew : tail + spscCounterMod - head = tail - head + spscCounterMod := by
    omega
  rw [hrew, Nat.add_mod_right]
  exact Nat.mod_eq_of_lt (by omega)

private theorem spscOcc_gt_eq {head tail : Nat} (hh : head < spscCounterMod)
    (ht : tail < spscCounterMod) (hgt : tail < head) :
    spscOcc head tail = tail + spscCounterMod - head := by
  unfold spscOcc
  exact Nat.mod_eq_of_lt (by omega)

private theorem spscOcc_lt_counterMod (head tail : Nat) :
    spscOcc head tail < spscCounterMod :=
  Nat.mod_lt _ spscCounterMod_pos

private theorem tail_mod_cap_eq {s : SpscState} (h : SpscInv s) :
    s.tail % s.capacity = (s.head + spscOcc s.head s.tail) % s.capacity := by
  have hp2 := valid_capacity_pow2 h.capacity_valid
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hhead_lt : s.head < spscCounterMod := h.head_bound
  have h1 : spscOcc s.head s.tail % s.capacity =
      (s.tail + spscCounterMod - s.head) % s.capacity := by
    unfold spscOcc
    exact mod_counterMod_mod_cap hp2 (s.tail + spscCounterMod - s.head)
  have h2 : (s.head + spscOcc s.head s.tail) % s.capacity =
      (s.head + (s.tail + spscCounterMod - s.head)) % s.capacity := by
    calc
      (s.head + spscOcc s.head s.tail) % s.capacity
          = (s.head % s.capacity + spscOcc s.head s.tail % s.capacity) % s.capacity :=
              Nat.add_mod _ _ _
      _ = (s.head % s.capacity +
            (s.tail + spscCounterMod - s.head) % s.capacity) % s.capacity := by rw [h1]
      _ = (s.head + (s.tail + spscCounterMod - s.head)) % s.capacity :=
              (Nat.add_mod _ _ _).symm
  have h3 : s.head + (s.tail + spscCounterMod - s.head) = s.tail + spscCounterMod := by
    have hstep1 : s.tail + spscCounterMod - s.head =
        s.tail + (spscCounterMod - s.head) := by
      rw [Nat.add_sub_assoc (n := s.tail) (m := spscCounterMod) (k := s.head)
        (Nat.le_of_lt hhead_lt)]
    have hstep2 : s.head + (s.tail + (spscCounterMod - s.head)) =
        s.tail + (s.head + (spscCounterMod - s.head)) := by ac_rfl
    have hstep3 : s.head + (spscCounterMod - s.head) = spscCounterMod := by
      omega
    rw [hstep1, hstep2, hstep3, Nat.add_comm]
  have hmod : spscCounterMod % s.capacity = 0 :=
    (Nat.dvd_iff_mod_eq_zero).mp (pow2_dvd_counterMod hp2)
  rw [h2, h3, Nat.add_mod, hmod, Nat.add_zero]
  exact (Nat.mod_mod s.tail s.capacity).symm

private theorem spscOcc_tail_wrap {head tail : Nat} (hh : head < spscCounterMod)
    (hsmall : spscOcc head tail + 1 < spscCounterMod) :
    spscOcc head (spscWrap (tail + 1)) = spscOcc head tail + 1 := by
  have hMpos := spscCounterMod_pos
  have hle : head ≤ spscCounterMod := by omega
  have hdecomp : spscWrap (tail + 1) + spscCounterMod - head =
      spscWrap (tail + 1) + (spscCounterMod - head) := by
    rw [Nat.add_sub_assoc hle]
  unfold spscOcc
  rw [hdecomp]
  calc
    (spscWrap (tail + 1) + (spscCounterMod - head)) % spscCounterMod
        = ((tail + 1) % spscCounterMod + (spscCounterMod - head)) % spscCounterMod := by
            unfold spscWrap; rfl
    _ = (((tail + 1) % spscCounterMod % spscCounterMod +
            (spscCounterMod - head) % spscCounterMod) % spscCounterMod) :=
            Nat.add_mod _ _ _
    _ = (((tail + 1) % spscCounterMod +
            (spscCounterMod - head) % spscCounterMod) % spscCounterMod) := by
            rw [Nat.mod_mod]
    _ = ((tail + 1) + (spscCounterMod - head)) % spscCounterMod :=
            (Nat.add_mod (tail + 1) (spscCounterMod - head) spscCounterMod).symm
    _ = (tail + spscCounterMod - head + 1) % spscCounterMod := by
            congr 1; omega
    _ = ((tail + spscCounterMod - head) % spscCounterMod + 1) % spscCounterMod := by
            rw [Nat.add_mod (tail + spscCounterMod - head) 1 spscCounterMod]
            rw [show 1 % spscCounterMod = 1 from Nat.mod_eq_of_lt (by omega)]
    _ = spscOcc head tail + 1 := by
            unfold spscOcc
            exact Nat.mod_eq_of_lt hsmall

private theorem spscOcc_head_wrap {head tail : Nat} (hh : head < spscCounterMod)
    (ht : tail < spscCounterMod) (hpos : 0 < spscOcc head tail) :
    spscOcc (spscWrap (head + 1)) tail = spscOcc head tail - 1 := by
  by_cases hle : head ≤ tail
  · have hlt : head < tail := by
      have hocc := spscOcc_le_eq ht hle
      omega
    have hwrap : spscWrap (head + 1) = head + 1 :=
      spscWrap_eq_of_lt (by omega)
    rw [hwrap,
      spscOcc_le_eq ht (by omega),
      spscOcc_le_eq ht hle]
    omega
  · have hgt : tail < head := by omega
    have hold := spscOcc_gt_eq hh ht hgt
    rw [hold]
    by_cases hM : head + 1 < spscCounterMod
    · have hwrap : spscWrap (head + 1) = head + 1 := spscWrap_eq_of_lt hM
      rw [hwrap]
      have hnew2 := spscOcc_gt_eq (head := head + 1) (tail := tail)
        (by omega) ht (by omega)
      rw [hnew2]
      omega
    · have hhead : head = spscCounterMod - 1 := by omega
      have hwrap : spscWrap (head + 1) = 0 := by
        have : head + 1 = spscCounterMod := by omega
        rw [this]
        unfold spscWrap
        exact Nat.mod_self _
      rw [hwrap, spscOcc_le_eq ht (by omega), hhead]
      omega

private theorem mod_eq_sub_of_ge {x cap : Nat} (hx : x < 2 * cap) (hge : cap ≤ x) :
    x % cap = x - cap := by
  rw [Nat.mod_eq_sub_mod (show x ≥ cap from hge),
    Nat.mod_eq_of_lt (show x - cap < cap by omega)]

private theorem head_add_mod_eq (head i cap : Nat) (hi : i < cap) :
    (head + i) % cap = (head % cap + i) % cap := by
  rw [Nat.add_mod, Nat.mod_eq_of_lt hi]

private theorem logical_index_inj {cap head i j : Nat}
    (hi : i < cap) (hj : j < cap)
    (heq : (head + i) % cap = (head + j) % cap) : i = j := by
  have hcap_pos : 0 < cap := by omega
  rw [head_add_mod_eq head i cap hi, head_add_mod_eq head j cap hj] at heq
  have ha : head % cap < cap := Nat.mod_lt head hcap_pos
  have hsi : head % cap + i < 2 * cap := by omega
  have hsj : head % cap + j < 2 * cap := by omega
  by_cases hli : head % cap + i < cap <;>
    by_cases hlj : head % cap + j < cap
  · rw [Nat.mod_eq_of_lt hli, Nat.mod_eq_of_lt hlj] at heq
    omega
  · rw [Nat.mod_eq_of_lt hli, mod_eq_sub_of_ge hsj (by omega)] at heq
    omega
  · rw [mod_eq_sub_of_ge hsi (by omega), Nat.mod_eq_of_lt hlj] at heq
    omega
  · rw [mod_eq_sub_of_ge hsi (by omega), mod_eq_sub_of_ge hsj (by omega)] at heq
    omega

private theorem logical_index_ne_head {head i cap : Nat} (cap_pos : 0 < cap)
    (hi_pos : 0 < i) (hi : i < cap) :
    (head + i) % cap ≠ head % cap := by
  intro heq
  have h0 : (head + 0) % cap = head % cap := by rw [Nat.add_zero]
  have hzero : i = 0 :=
    logical_index_inj hi (by omega : 0 < cap) (heq.trans h0.symm)
  omega

private theorem filterMap_congr {α β : Type} {f g : α → Option β} :
    ∀ (l : List α), (∀ x ∈ l, f x = g x) →
      List.filterMap f l = List.filterMap g l
  | [], _ => rfl
  | a :: l, h => by
      have ha : f a = g a := h a (by simp)
      rw [List.filterMap_cons, List.filterMap_cons, ha]
      have hrest : List.filterMap f l = List.filterMap g l :=
        filterMap_congr l (fun x hx => h x (by simp [hx]))
      cases g a with
      | none => exact hrest
      | some b => rw [hrest]

private theorem join_eq_some_iff {α : Type} {o : Option (Option α)} {a : α} :
    o.join = some a ↔ o = some (some a) := by
  cases o with
  | none => simp [Option.join]
  | some inner =>
      cases inner with
      | none => simp [Option.join]
      | some b => simp [Option.join]

private theorem slot_some_of_lt_occ {s : SpscState} (h : SpscInv s) {i : Nat}
    (hi : i < spscOcc s.head s.tail) :
    ∃ pid, s.slots[(s.head + i) % s.capacity]? = some (some pid) := by
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hiCap : i < s.capacity := by
    have hocc := h.occupied_bound
    omega
  have hc := h.slots_canonical i hiCap
  have hdec : decide (i < spscOcc s.head s.tail) = true := decide_eq_true_eq.mpr hi
  rw [hdec] at hc
  obtain ⟨p, hp⟩ := Option.isSome_iff_exists.mp hc
  rw [join_eq_some_iff] at hp
  exact ⟨p, hp⟩

private theorem spscSlotIndex_eq {s : SpscState} (hcap : s.capacity ≠ 0) (i : Nat) :
    spscSlotIndex s i = (s.head + i) % s.capacity := by
  unfold spscSlotIndex
  rw [ite_eq_right hcap]

private theorem spscQueued_pos_eq {s : SpscState} (hcap : s.capacity ≠ 0) :
    spscQueued s = (List.range (spscOcc s.head s.tail)).filterMap (fun i =>
      match s.slots[(s.head + i) % s.capacity]? with
      | some (some pid) => some pid
      | _ => none) := by
  unfold spscQueued
  rw [ite_eq_right hcap]
  have hfun : (fun i => match s.slots[spscSlotIndex s i]? with
      | some (some pid) => some pid
      | _ => none) =
      (fun i => match s.slots[(s.head + i) % s.capacity]? with
      | some (some pid) => some pid
      | _ => none) := by
    funext i
    rw [spscSlotIndex_eq hcap]
  rw [hfun]

private theorem spscQueued_congr {a b : SpscState}
    (hc : a.capacity = b.capacity) (hs : a.slots = b.slots)
    (hh : a.head = b.head) (ht : a.tail = b.tail) :
    spscQueued a = spscQueued b := by
  unfold spscQueued spscSlotIndex spscOcc
  simp only [hc, hs, hh, ht]

private theorem queued_published_fields {s s' : SpscState} {pid : Nat}
    (h : SpscInv s) (space : spscOcc s.head s.tail < s.capacity)
    (hcap : s'.capacity = s.capacity)
    (hslots : s'.slots = s.slots.set (s.tail % s.capacity) (some pid))
    (hhead : s'.head = s.head)
    (htail : s'.tail = spscWrap (s.tail + 1)) :
    spscQueued s' = spscQueued s ++ [pid] := by
  have hp2 := valid_capacity_pow2 h.capacity_valid
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hcap_lt_M := valid_capacity_lt_counterMod h.capacity_valid
  have hsmall : spscOcc s.head s.tail + 1 < spscCounterMod := by omega
  have hnewocc : spscOcc s.head (spscWrap (s.tail + 1)) =
      spscOcc s.head s.tail + 1 := spscOcc_tail_wrap h.head_bound hsmall
  have hcap_ne : s.capacity ≠ 0 := by omega
  have hcap_ne' : s'.capacity ≠ 0 := by rw [hcap]; exact hcap_ne
  have htailcap : s.tail % s.capacity = (s.head + spscOcc s.head s.tail) % s.capacity :=
    tail_mod_cap_eq h
  rw [spscQueued_pos_eq hcap_ne', spscQueued_pos_eq hcap_ne]
  simp only [hcap, hslots, hhead, htail]
  rw [hnewocc, List.range_succ, List.filterMap_append]
  have hprefix : List.filterMap
      (fun i => match (s.slots.set (s.tail % s.capacity) (some pid))[
          (s.head + i) % s.capacity]? with
        | some (some p) => some p
        | _ => none) (List.range (spscOcc s.head s.tail)) =
      List.filterMap
        (fun i => match s.slots[(s.head + i) % s.capacity]? with
          | some (some p) => some p
          | _ => none) (List.range (spscOcc s.head s.tail)) := by
    apply filterMap_congr
    intro x hx
    have hxlt : x < spscOcc s.head s.tail := List.mem_range.mp hx
    have hxcap : x < s.capacity := by
      have hocc := h.occupied_bound
      omega
    have hneq : (s.head + x) % s.capacity ≠ s.tail % s.capacity := by
      rw [htailcap]
      intro heq
      have hxocc : x = spscOcc s.head s.tail :=
        logical_index_inj hxcap (by omega) heq
      omega
    rw [List.getElem?_set_ne (Ne.symm hneq)]
  have hlast : List.filterMap
      (fun i => match (s.slots.set (s.tail % s.capacity) (some pid))[
          (s.head + i) % s.capacity]? with
        | some (some p) => some p
        | _ => none) [spscOcc s.head s.tail] = [pid] := by
    rw [List.filterMap_cons, List.filterMap_nil]
    have hidxlt : s.tail % s.capacity < s.slots.length := by
      rw [h.slots_length]
      exact Nat.mod_lt s.tail hcap_pos
    have hindex : (s.head + spscOcc s.head s.tail) % s.capacity =
        s.tail % s.capacity := htailcap.symm
    have hsl : (s.slots.set (s.tail % s.capacity) (some pid))[
        (s.head + spscOcc s.head s.tail) % s.capacity]? = some (some pid) := by
      rw [hindex]
      exact List.getElem?_set_self hidxlt
    rw [hsl]
  rw [hprefix, hlast]

private theorem bool_eq_false_of_not_true {b : Bool} (h : ¬ b = true) : b = false := by
  cases b with
  | false => rfl
  | true => exact (h rfl).elim

private theorem bool_not_true {b : Bool} (h : b = false) : ¬ (b = true) := by
  intro hh
  rw [h] at hh
  exact Bool.false_ne_true hh

private theorem not_phase_ne_open {s : SpscState} (h : s.phase = .open) :
    ¬ (s.phase ≠ .open) := by
  intro hh
  exact hh h

private theorem phase_closed_of_ne {s : SpscState}
    (hopen : s.phase ≠ .open) (hclosing : s.phase ≠ .closing) :
    s.phase = .closed :=
  match h : s.phase with
  | .open => (hopen h).elim
  | .closing => (hclosing h).elim
  | .closed => rfl

private theorem producer_guard_neg {s : SpscState} {owner : Nat}
    (live : s.shellCount > 0) (ok : s.producerOwner = some owner) :
    ¬ (s.shellCount = 0 ∨ s.producerOwner ≠ some owner) := by
  intro hh
  rcases hh with h0 | hne
  · omega
  · exact hne ok

private theorem consumer_guard_neg {s : SpscState} {owner : Nat}
    (live : s.shellCount > 0) (ok : s.consumerOwner = some owner) :
    ¬ (s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) := by
  intro hh
  rcases hh with h0 | hne
  · omega
  · exact hne ok

private theorem Inv_phase_closed {s : SpscState} (h : SpscInv s)
    (hnonopen : s.phase ≠ .open) :
    SpscInv { s with phase := .closed } := by
  refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
    h.slots_length, h.slots_canonical, ?_, ?_, ?_, h.marked_nodup, ?_⟩
  · intro _ hwf
    dsimp at hwf ⊢
    exact h.nonopen_unarmed_unless_faulted hnonopen hwf
  · intro _
    dsimp only
    decide
  · intro _
    dsimp only
    decide
  · intro h0
    have hsd := h.shell_dead_quiescent h0
    exact ⟨hsd.1, hsd.2.1, hsd.2.2.1, hsd.2.2.2.1, rfl, hsd.2.2.2.2.2⟩

private theorem Inv_set_armed_open {s : SpscState} (h : SpscInv s)
    (hopen : s.phase = .open) :
    SpscInv { s with armed := true } := by
  refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
    h.slots_length, h.slots_canonical, ?_, ?_, ?_, h.marked_nodup, ?_⟩
  · intro hne _
    exact (hne hopen).elim
  · intro hc
    have hne := h.cancelled_nonopen hc
    exact (hne hopen).elim
  · intro hw
    have hne := h.wake_failed_nonopen hw
    exact (hne hopen).elim
  · intro h0
    have hsd := h.shell_dead_quiescent h0
    have hph := hsd.2.2.2.2.1
    rw [hopen] at hph
    cases hph

private theorem Inv_set_doorbell {s : SpscState} (h : SpscInv s)
    (live : s.shellCount > 0) (b : Bool) :
    SpscInv { s with doorbellPending := b } := by
  refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
    h.slots_length, h.slots_canonical, h.nonopen_unarmed_unless_faulted,
    h.cancelled_nonopen, h.wake_failed_nonopen, h.marked_nodup, ?_⟩
  intro h0
  dsimp at h0
  omega

private theorem Inv_phase_closing_fault {s : SpscState} (h : SpscInv s)
    (live : s.shellCount > 0) :
    SpscInv { s with wakeFailed := true, phase := .closing } := by
  refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
    h.slots_length, h.slots_canonical, ?_, ?_, ?_, h.marked_nodup, ?_⟩
  · intro _ hwf
    dsimp at hwf
    cases hwf
  · intro _
    dsimp only
    decide
  · intro _
    dsimp only
    decide
  · intro h0
    dsimp at h0
    omega

private theorem Inv_set_fault_keep_phase {s : SpscState} (h : SpscInv s)
    (live : s.shellCount > 0) (hnonopen : s.phase ≠ .open) :
    SpscInv { s with wakeFailed := true } := by
  refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
    h.slots_length, h.slots_canonical, ?_, ?_, ?_, h.marked_nodup, ?_⟩
  · intro _ hwf
    dsimp at hwf
    cases hwf
  · intro hc
    dsimp only
    exact h.cancelled_nonopen hc
  · intro _
    dsimp only
    exact hnonopen
  · intro h0
    dsimp at h0
    omega

private theorem Inv_cut_base {s : SpscState} (h : SpscInv s) (live : s.shellCount > 0)
    (noFault : s.wakeFailed = false) (cancel : Bool) :
    SpscInv { s with phase := .closing, cancelled := s.cancelled || cancel, armed := false } := by
  refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
    h.slots_length, h.slots_canonical, ?_, ?_, ?_, h.marked_nodup, ?_⟩
  · intro _ _
    rfl
  · intro _
    dsimp only
    decide
  · intro hw
    rw [noFault] at hw
    cases hw
  · intro h0
    dsimp at h0
    omega

private theorem Inv_cut_base_fault {s : SpscState} (h : SpscInv s)
    (live : s.shellCount > 0) (cancel : Bool) :
    SpscInv { s with
      phase := .closing, cancelled := s.cancelled || cancel, armed := false,
      wakeFailed := true } := by
  refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
    h.slots_length, h.slots_canonical, ?_, ?_, ?_, h.marked_nodup, ?_⟩
  · intro _ hwf
    dsimp at hwf
    cases hwf
  · intro _
    dsimp only
    decide
  · intro _
    dsimp only
    decide
  · intro h0
    dsimp at h0
    omega

private theorem Inv_published_core {s : SpscState} {pid : Nat}
    (h : SpscInv s) (live : s.shellCount > 0)
    (hopen : s.phase = .open) (noFault : s.wakeFailed = false)
    (space : spscOcc s.head s.tail < s.capacity) :
    SpscInv { s with
      slots := s.slots.set (s.tail % s.capacity) (some pid)
      tail := spscWrap (s.tail + 1)
      armed := false
      marked := if pid ∈ s.marked then s.marked else s.marked ++ [pid] } := by
  have hp2 := valid_capacity_pow2 h.capacity_valid
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hcap_lt := valid_capacity_lt_counterMod h.capacity_valid
  have hsmall : spscOcc s.head s.tail + 1 < spscCounterMod := by omega
  have hnewocc : spscOcc s.head (spscWrap (s.tail + 1)) =
      spscOcc s.head s.tail + 1 := spscOcc_tail_wrap h.head_bound hsmall
  have htailcap : s.tail % s.capacity =
      (s.head + spscOcc s.head s.tail) % s.capacity := tail_mod_cap_eq h
  refine ⟨h.capacity_valid, h.head_bound, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact spscWrap_lt (s.tail + 1)
  · dsimp only
    rw [hnewocc]
    omega
  · dsimp only
    rw [List.length_set, h.slots_length]
  · dsimp only
    intro i hi
    rw [hnewocc]
    have hocc_lt_cap : spscOcc s.head s.tail < s.capacity := space
    have hcanon := h.slots_canonical i hi
    by_cases hiocc : i < spscOcc s.head s.tail
    · have hidx_ne : s.tail % s.capacity ≠ (s.head + i) % s.capacity := by
        rw [htailcap]
        intro heq
        have hEq := logical_index_inj (cap := s.capacity) (head := s.head)
          (show spscOcc s.head s.tail < s.capacity from by omega) hi heq
        omega
      rw [List.getElem?_set_ne hidx_ne]
      rw [hcanon]
      rw [decide_eq_true_eq.mpr hiocc,
        decide_eq_true_eq.mpr (by omega : i < spscOcc s.head s.tail + 1)]
    · by_cases hieq : i = spscOcc s.head s.tail
      · subst hieq
        have hidx : (s.head + spscOcc s.head s.tail) % s.capacity =
            s.tail % s.capacity := htailcap.symm
        rw [hidx]
        have hlen : s.tail % s.capacity < s.slots.length := by
          rw [h.slots_length]
          exact Nat.mod_lt s.tail hcap_pos
        rw [List.getElem?_set_self hlen]
        rw [decide_eq_true_eq.mpr (by omega : spscOcc s.head s.tail < spscOcc s.head s.tail + 1)]
        rfl
      · have higt : spscOcc s.head s.tail < i := by omega
        have hidx_ne : s.tail % s.capacity ≠ (s.head + i) % s.capacity := by
          rw [htailcap]
          intro heq
          have hEq := logical_index_inj (cap := s.capacity) (head := s.head)
            (show spscOcc s.head s.tail < s.capacity from by omega) hi heq
          omega
        rw [List.getElem?_set_ne hidx_ne]
        rw [hcanon]
        rw [decide_eq_false (by omega : ¬ i < spscOcc s.head s.tail),
          decide_eq_false (by omega : ¬ i < spscOcc s.head s.tail + 1)]
  · intro hne _
    dsimp at hne
    exact (hne hopen).elim
  · intro hc
    dsimp at hc
    have hne := h.cancelled_nonopen hc
    exact (hne hopen).elim
  · intro hw
    dsimp at hw
    rw [noFault] at hw
    cases hw
  · dsimp only
    by_cases hmem : pid ∈ s.marked
    · rw [ite_eq_left hmem]
      exact h.marked_nodup
    · rw [ite_eq_right hmem]
      refine List.nodup_append.mpr ⟨h.marked_nodup, by simp, ?_⟩
      intro a ha b hb
      have hb' : b = pid := by simpa using hb
      subst hb'
      intro hEq
      subst hEq
      exact hmem ha
  · intro h0
    dsimp at h0
    omega

private theorem queued_take_fields {s s' : SpscState} {p : Nat}
    (h : SpscInv s) (nonempty : spscOcc s.head s.tail > 0)
    (hslot : s.slots[s.head % s.capacity]? = some (some p))
    (hcap : s'.capacity = s.capacity)
    (hslots : s'.slots = s.slots.set (s.head % s.capacity) none)
    (hhead : s'.head = spscWrap (s.head + 1))
    (htail : s'.tail = s.tail) :
    spscQueued s = p :: spscQueued s' := by
  have hp2 := valid_capacity_pow2 h.capacity_valid
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hcap_ne : s.capacity ≠ 0 := by omega
  have hcap_ne' : s'.capacity ≠ 0 := by rw [hcap]; exact hcap_ne
  have hnewocc : spscOcc (spscWrap (s.head + 1)) s.tail =
      spscOcc s.head s.tail - 1 :=
    spscOcc_head_wrap h.head_bound h.tail_bound nonempty
  rw [spscQueued_pos_eq hcap_ne, spscQueued_pos_eq hcap_ne']
  simp only [hcap, hslots, hhead, htail]
  rw [hnewocc]
  have hrange : List.range (spscOcc s.head s.tail) =
      0 :: List.map Nat.succ (List.range (spscOcc s.head s.tail - 1)) := by
    have h := List.range_succ_eq_map (n := spscOcc s.head s.tail - 1)
    have hsum : (spscOcc s.head s.tail - 1) + 1 = spscOcc s.head s.tail := by omega
    rw [hsum] at h
    exact h
  rw [hrange, List.filterMap_cons, List.filterMap_map]
  have hf0 : (match s.slots[(s.head + 0) % s.capacity]? with
      | some (some pid) => some pid
      | _ => none) = some p := by
    rw [show s.head + 0 = s.head by omega, hslot]
  rw [hf0]
  dsimp only
  congr 1
  apply filterMap_congr
  intro i hi
  have hilt : i < spscOcc s.head s.tail - 1 := List.mem_range.mp hi
  have hocc_le := h.occupied_bound
  have hjcap : i + 1 < s.capacity := by omega
  have hjpos : 0 < i + 1 := by omega
  have hneq : s.head % s.capacity ≠ (s.head + (i + 1)) % s.capacity :=
    (logical_index_ne_head (head := s.head) (i := i + 1) (cap := s.capacity)
      hcap_pos hjpos hjcap).symm
  dsimp only [Function.comp]
  rw [spscWrap_add_mod_cap (cap := s.capacity) hp2]
  rw [show s.head + 1 + i = s.head + (i + 1) by omega]
  rw [List.getElem?_set_ne hneq]

theorem spsc_initial_inv : SpscInv spscInitial := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · decide
  · exact spscCounterMod_pos
  · exact spscCounterMod_pos
  · unfold spscOcc spscInitial
    decide
  · rfl
  · intro i hi
    have hcap : spscInitial.capacity = 1 := rfl
    have hi0 : i = 0 := by omega
    subst i
    unfold spscOcc spscInitial spscCounterMod
    decide
  · intro h
    exact (h rfl).elim
  · intro h
    have hc : spscInitial.cancelled = false := rfl
    rw [hc] at h
    exact (Bool.false_ne_true h).elim
  · intro h
    have hw : spscInitial.wakeFailed = false := rfl
    rw [hw] at h
    exact (Bool.false_ne_true h).elim
  · exact List.nodup_nil
  · intro h
    have hs : spscInitial.shellCount = 1 := rfl
    rw [hs] at h
    omega

theorem spsc_new_some_iff (capacity : Nat) :
    (∃ s, spscNew capacity = some s) ↔ spscValidCapacity capacity = true := by
  unfold spscNew
  by_cases h : spscValidCapacity capacity = true
  · rw [ite_eq_left h]
    constructor
    · intro _
      exact h
    · intro _
      exact ⟨_, rfl⟩
  · rw [ite_eq_right h]
    constructor
    · intro ⟨s, hs⟩
      cases hs
    · intro hh
      exact absurd hh h

theorem spsc_new_inv (capacity : Nat) {s : SpscState}
    (h : spscNew capacity = some s) : SpscInv s := by
  unfold spscNew at h
  by_cases hv : spscValidCapacity capacity = true
  · rw [ite_eq_left hv] at h
    injection h with hs
    subst hs
    change SpscInv
      { capacity := capacity, slots := List.replicate capacity none, head := 0, tail := 0,
        armed := false, phase := .open, cancelled := false, wakeFailed := false,
        producerOwner := none, consumerOwner := none, doorbellPending := false,
        marked := [], dropped := [], shellCount := 1 }
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · dsimp only
      exact hv
    · dsimp only
      exact spscCounterMod_pos
    · dsimp only
      exact spscCounterMod_pos
    · dsimp only
      unfold spscOcc
      rw [Nat.zero_add, Nat.sub_zero, Nat.mod_self]
      exact Nat.zero_le capacity
    · dsimp only
      exact List.length_replicate
    · dsimp only
      intro i hi
      have hidx : (0 + i) % capacity = i := by
        rw [Nat.zero_add, Nat.mod_eq_of_lt hi]
      rw [hidx]
      have hget : (List.replicate capacity (none : Option Nat))[i]? =
          some (none : Option Nat) := by
        rw [List.getElem?_replicate]
        exact ite_eq_left hi
      rw [hget]
      have hocc0 : spscOcc 0 0 = 0 := by
        unfold spscOcc
        rw [Nat.zero_add, Nat.sub_zero, Nat.mod_self]
      rw [hocc0]
      rw [decide_eq_false (by omega : ¬ i < 0)]
      rfl
    · dsimp only
      intro hp
      exact (hp rfl).elim
    · dsimp only
      intro hc
      exact (Bool.false_ne_true hc).elim
    · dsimp only
      intro hw
      exact (Bool.false_ne_true hw).elim
    · dsimp only
      exact List.nodup_nil
    · dsimp only
      intro hz
      omega
  · rw [ite_eq_right hv] at h
    cases h

theorem spsc_offer_inv {s : SpscState} {owner pid : Nat} {kick : SpscKickOutcome}
    (h : SpscInv s) : SpscInv (spscOffer s owner pid kick).state := by
  unfold spscOffer
  by_cases hg : s.shellCount = 0 ∨ s.producerOwner ≠ some owner
  · rw [ite_eq_left hg]
    exact h
  · rw [ite_eq_right hg]
    by_cases hf : s.wakeFailed = true
    · rw [ite_eq_left hf]
      exact h
    · rw [ite_eq_right hf]
      by_cases hc : s.phase ≠ .open
      · rw [ite_eq_left hc]
        exact h
      · rw [ite_eq_right hc]
        by_cases hfull : spscOcc s.head s.tail = s.capacity
        · rw [ite_eq_left hfull]
          exact h
        · rw [ite_eq_right hfull]
          have live : s.shellCount > 0 := by
            have hnot : ¬ (s.shellCount = 0) := by
              intro h0
              exact hg (Or.inl h0)
            omega
          have hopen : s.phase = .open := by
            by_cases hp : s.phase = .open
            · exact hp
            · exact (hc hp).elim
          have noFault : s.wakeFailed = false := bool_eq_false_of_not_true hf
          have space : spscOcc s.head s.tail < s.capacity := by
            have hle := h.occupied_bound
            omega
          dsimp only
          have hcore := Inv_published_core (s := s) (pid := pid) h live hopen noFault space
          by_cases ha : s.armed = true
          · rw [ite_eq_left ha]
            cases kick with
            | delivered =>
                exact Inv_set_doorbell hcore live true
            | failed =>
                exact Inv_phase_closing_fault hcore live
          · rw [ite_eq_right ha]
            exact hcore
theorem spsc_cut_inv {s : SpscState} {owner : Nat} {cancel : Bool}
    {kick : SpscKickOutcome} (h : SpscInv s) :
    SpscInv (spscCut s owner cancel kick).state := by
  unfold spscCut
  by_cases hg : s.shellCount = 0 ∨ s.producerOwner ≠ some owner
  · rw [ite_eq_left hg]
    exact h
  · rw [ite_eq_right hg]
    by_cases hf : s.wakeFailed = true
    · rw [ite_eq_left hf]
      exact h
    · rw [ite_eq_right hf]
      by_cases hc : s.phase ≠ .open
      · rw [ite_eq_left hc]
        exact h
      · rw [ite_eq_right hc]
        have live : s.shellCount > 0 := by
          have hnot : ¬ (s.shellCount = 0) := by
            intro h0
            exact hg (Or.inl h0)
          omega
        have noFault : s.wakeFailed = false := bool_eq_false_of_not_true hf
        by_cases ha : s.armed = true
        · rw [ite_eq_left ha]
          cases kick with
          | failed =>
              exact Inv_cut_base_fault h live cancel
          | delivered =>
              have hbase := Inv_cut_base h live noFault cancel
              exact Inv_set_doorbell hbase live true
        · rw [ite_eq_right ha]
          exact Inv_cut_base h live noFault cancel
private theorem Inv_take_item {s : SpscState} (h : SpscInv s)
    (live : s.shellCount > 0) (hne : spscOcc s.head s.tail > 0) :
    SpscInv { s with
      slots := s.slots.set (s.head % s.capacity) none
      head := spscWrap (s.head + 1) } := by
  have hp2 := valid_capacity_pow2 h.capacity_valid
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hocc_le := h.occupied_bound
  have hnewocc : spscOcc (spscWrap (s.head + 1)) s.tail =
      spscOcc s.head s.tail - 1 := spscOcc_head_wrap h.head_bound h.tail_bound hne
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · dsimp only
    exact h.capacity_valid
  · dsimp only
    exact spscWrap_lt (s.head + 1)
  · dsimp only
    exact h.tail_bound
  · dsimp only
    rw [hnewocc]
    omega
  · dsimp only
    rw [List.length_set, h.slots_length]
  · dsimp only
    intro i hi
    rw [spscWrap_add_mod_cap (cap := s.capacity) hp2]
    rw [show s.head + 1 + i = s.head + (i + 1) by omega]
    rw [hnewocc]
    by_cases hiNew : i < spscOcc s.head s.tail - 1
    · have hjcap : i + 1 < s.capacity := by omega
      have hneq : s.head % s.capacity ≠ (s.head + (i + 1)) % s.capacity :=
        (logical_index_ne_head (head := s.head) (i := i + 1) (cap := s.capacity)
          hcap_pos (by omega) hjcap).symm
      rw [List.getElem?_set_ne hneq]
      have hcanon := h.slots_canonical (i + 1) hjcap
      rw [hcanon]
      rw [decide_eq_true_eq.mpr (by omega : i + 1 < spscOcc s.head s.tail),
        decide_eq_true_eq.mpr hiNew]
    · have hnotOld : ¬ (i + 1 < spscOcc s.head s.tail) := by omega
      have hjle : i + 1 ≤ s.capacity := by omega
      by_cases hidxEq : (s.head + (i + 1)) % s.capacity = s.head % s.capacity
      · rw [hidxEq]
        have hlen : s.head % s.capacity < s.slots.length := by
          rw [h.slots_length]
          exact Nat.mod_lt s.head hcap_pos
        rw [List.getElem?_set_self hlen]
        rw [decide_eq_false (by omega : ¬ i < spscOcc s.head s.tail - 1)]
        rfl
      · have hjlt : i + 1 < s.capacity := by
          by_cases hlt : i + 1 < s.capacity
          · exact hlt
          · have heq : i + 1 = s.capacity := by omega
            have hcontr : (s.head + (i + 1)) % s.capacity = s.head % s.capacity := by
              rw [heq, Nat.add_mod, Nat.mod_self, Nat.add_zero, Nat.mod_mod]
            exact (hidxEq hcontr).elim
        rw [List.getElem?_set_ne (Ne.symm hidxEq)]
        have hcanon := h.slots_canonical (i + 1) hjlt
        rw [hcanon]
        rw [decide_eq_false hnotOld,
          decide_eq_false (by omega : ¬ i < spscOcc s.head s.tail - 1)]
  · dsimp only
    intro hp hw
    exact h.nonopen_unarmed_unless_faulted hp hw
  · dsimp only
    intro hc
    exact h.cancelled_nonopen hc
  · dsimp only
    intro hw
    exact h.wake_failed_nonopen hw
  · dsimp only
    exact h.marked_nodup
  · dsimp only
    intro h0
    omega

theorem spsc_take_inv {s : SpscState} {owner : Nat} (h : SpscInv s) :
    SpscInv (spscTake s owner).state := by
  unfold spscTake
  by_cases hg : s.shellCount = 0 ∨ s.consumerOwner ≠ some owner
  · rw [ite_eq_left hg]
    exact h
  · rw [ite_eq_right hg]
    have live : s.shellCount > 0 := by
      have hnot : ¬ (s.shellCount = 0) := by
        intro h0
        exact hg (Or.inl h0)
      omega
    by_cases hne : spscOcc s.head s.tail > 0
    · rw [ite_eq_left hne]
      dsimp only
      exact Inv_take_item h live hne
    · rw [ite_eq_right hne]
      by_cases hopen : s.phase = .open
      · rw [ite_eq_left hopen]
        exact h
      · rw [ite_eq_right hopen]
        by_cases hcl : s.phase = .closing
        · rw [ite_eq_left hcl]
          exact Inv_phase_closed h hopen
        · rw [ite_eq_right hcl]
          change SpscInv s
          exact h
theorem spsc_arm_inv {s : SpscState} {owner : Nat} (h : SpscInv s) :
    SpscInv (spscArm s owner).state := by
  unfold spscArm
  by_cases hg : s.shellCount = 0 ∨ s.consumerOwner ≠ some owner
  · rw [ite_eq_left hg]
    exact h
  · rw [ite_eq_right hg]
    by_cases hf : s.wakeFailed = true
    · rw [ite_eq_left hf]
      exact h
    · rw [ite_eq_right hf]
      by_cases hw : spscOcc s.head s.tail > 0
      · rw [ite_eq_left hw]
        exact h
      · rw [ite_eq_right hw]
        by_cases hc : s.phase ≠ .open
        · rw [ite_eq_left hc]
          by_cases hcl : s.phase = .closing
          · rw [ite_eq_left hcl]
            exact Inv_phase_closed h hc
          · rw [ite_eq_right hcl]
            change SpscInv s
            exact h
        · rw [ite_eq_right hc]
          have hopen : s.phase = .open := by
            by_cases hp : s.phase = .open
            · exact hp
            · exact (hc hp).elim
          by_cases ha : s.armed = true
          · rw [ite_eq_left ha]
            exact h
          · rw [ite_eq_right ha]
            exact Inv_set_armed_open h hopen
theorem spsc_drainWake_inv {s : SpscState} {owner : Nat} {read : SpscDoorbellRead}
    (h : SpscInv s) : SpscInv (spscDrainWake s owner read).state := by
  unfold spscDrainWake
  by_cases hg : s.shellCount = 0 ∨ s.consumerOwner ≠ some owner
  · rw [ite_eq_left hg]
    exact h
  · rw [ite_eq_right hg]
    have live : s.shellCount > 0 := by
      have hnot : ¬ (s.shellCount = 0) := by
        intro h0
        exact hg (Or.inl h0)
      omega
    cases read with
    | woke =>
        exact Inv_set_doorbell h live false
    | empty =>
        by_cases hf : s.wakeFailed = true
        · rw [ite_eq_left hf]
          exact h
        · rw [ite_eq_right hf]
          exact h
    | failed =>
        by_cases hopen : s.phase = .open
        · rw [ite_eq_left hopen]
          exact Inv_phase_closing_fault h live
        · rw [ite_eq_right hopen]
          change SpscInv { s with wakeFailed := true }
          exact Inv_set_fault_keep_phase h live hopen
theorem spsc_attachProducer_inv {s : SpscState} {owner : Nat} (h : SpscInv s) :
    SpscInv (spscAttachProducer s owner).state := by
  unfold spscAttachProducer
  by_cases hclosed : s.phase ≠ .open
  · rw [ite_eq_left hclosed]
    exact h
  · rw [ite_eq_right hclosed]
    by_cases halready : s.producerOwner.isSome = true
    · rw [ite_eq_left halready]
      exact h
    · rw [ite_eq_right halready]
      refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
        h.slots_length, h.slots_canonical, h.nonopen_unarmed_unless_faulted,
        h.cancelled_nonopen, h.wake_failed_nonopen, h.marked_nodup, ?_⟩
      intro h0
      dsimp at h0
      omega

theorem spsc_attachConsumer_inv {s : SpscState} {owner : Nat} (h : SpscInv s) :
    SpscInv (spscAttachConsumer s owner).state := by
  unfold spscAttachConsumer
  by_cases hclosed : s.phase ≠ .open
  · rw [ite_eq_left hclosed]
    exact h
  · rw [ite_eq_right hclosed]
    by_cases halready : s.consumerOwner.isSome = true
    · rw [ite_eq_left halready]
      exact h
    · rw [ite_eq_right halready]
      refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
        h.slots_length, h.slots_canonical, h.nonopen_unarmed_unless_faulted,
        h.cancelled_nonopen, h.wake_failed_nonopen, h.marked_nodup, ?_⟩
      intro h0
      dsimp at h0
      omega
theorem spsc_releaseShell_inv {s : SpscState} (h : SpscInv s) :
    SpscInv (spscReleaseShell s).state := by
  unfold spscReleaseShell
  by_cases h0 : s.shellCount = 0
  · rw [ite_eq_left h0]
    exact h
  · rw [ite_eq_right h0]
    by_cases hmany : s.shellCount > 1
    · rw [ite_eq_left hmany]
      refine ⟨h.capacity_valid, h.head_bound, h.tail_bound, h.occupied_bound,
        h.slots_length, h.slots_canonical, h.nonopen_unarmed_unless_faulted,
        h.cancelled_nonopen, h.wake_failed_nonopen, h.marked_nodup, ?_⟩
      intro hz
      dsimp at hz
      omega
    · rw [ite_eq_right hmany]
      dsimp only
      have hcap_pos := valid_capacity_pos h.capacity_valid
      refine ⟨h.capacity_valid, spscCounterMod_pos, spscCounterMod_pos, ?_, ?_, ?_, ?_, ?_, ?_, h.marked_nodup, ?_⟩
      · unfold spscOcc
        rw [Nat.zero_add, Nat.sub_zero, Nat.mod_self]
        exact Nat.zero_le s.capacity
      · exact List.length_replicate
      · intro i hi
        have hidx : (0 + i) % s.capacity = i := by
          rw [Nat.zero_add, Nat.mod_eq_of_lt hi]
        rw [hidx]
        have hget : (List.replicate s.capacity (none : Option Nat))[i]? =
            some (none : Option Nat) := by
          rw [List.getElem?_replicate]
          exact ite_eq_left hi
        rw [hget]
        have hocc0 : spscOcc 0 0 = 0 := by
          unfold spscOcc
          rw [Nat.zero_add, Nat.sub_zero, Nat.mod_self]
        rw [hocc0]
        rw [decide_eq_false (by omega : ¬ i < 0)]
        rfl
      · intro _ _
        rfl
      · intro _
        dsimp only
        decide
      · intro _
        dsimp only
        decide
      · intro h0
        dsimp only
        exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem spsc_reachable_inv {s : SpscState} (h : SpscReach s) : SpscInv s := by
  induction h with
  | new hnew =>
      exact spsc_new_inv _ hnew
  | attachProducer hreach hstep ih =>
      rw [← hstep]
      exact spsc_attachProducer_inv ih
  | attachConsumer hreach hstep ih =>
      rw [← hstep]
      exact spsc_attachConsumer_inv ih
  | offer hreach hstep ih =>
      rw [← hstep]
      exact spsc_offer_inv ih
  | cut hreach hstep ih =>
      rw [← hstep]
      exact spsc_cut_inv ih
  | take hreach hstep ih =>
      rw [← hstep]
      exact spsc_take_inv ih
  | arm hreach hstep ih =>
      rw [← hstep]
      exact spsc_arm_inv ih
  | drainWake hreach hstep ih =>
      rw [← hstep]
      exact spsc_drainWake_inv ih
  | releaseShell hreach hstep ih =>
      rw [← hstep]
      exact spsc_releaseShell_inv ih

theorem spsc_offer_wrong_owner_precedes_fault (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome) (h : s.shellCount = 0 ∨ s.producerOwner ≠ some owner) :
    (spscOffer s owner pid kick).outcome = .wrongOwner ∧
      (spscOffer s owner pid kick).effect = .untouched ∧
      (spscOffer s owner pid kick).state = s := by
  unfold spscOffer
  rw [ite_eq_left h]
  exact ⟨rfl, rfl, rfl⟩

theorem spsc_cut_wrong_owner_precedes_fault (s : SpscState) (owner : Nat)
    (cancel : Bool) (kick : SpscKickOutcome)
    (h : s.shellCount = 0 ∨ s.producerOwner ≠ some owner) :
    (spscCut s owner cancel kick).outcome = .wrongOwner ∧
      (spscCut s owner cancel kick).state = s := by
  unfold spscCut
  rw [ite_eq_left h]
  exact ⟨rfl, rfl⟩

theorem spsc_take_wrong_owner_precedes_closed (s : SpscState) (owner : Nat)
    (h : s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) :
    (spscTake s owner).outcome = .wrongOwner ∧
      (spscTake s owner).effect = .untouched ∧
      (spscTake s owner).state = s := by
  unfold spscTake
  rw [ite_eq_left h]
  exact ⟨rfl, rfl, rfl⟩

theorem spsc_arm_wrong_owner_precedes_fault (s : SpscState) (owner : Nat)
    (h : s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) :
    (spscArm s owner).outcome = .wrongOwner ∧ (spscArm s owner).state = s := by
  unfold spscArm
  rw [ite_eq_left h]
  exact ⟨rfl, rfl⟩

theorem spsc_drainWake_wrong_owner_precedes_fault (s : SpscState) (owner : Nat)
    (read : SpscDoorbellRead)
    (h : s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) :
    (spscDrainWake s owner read).outcome = .wrongOwner ∧
      (spscDrainWake s owner read).state = s := by
  unfold spscDrainWake
  rw [ite_eq_left h]
  exact ⟨rfl, rfl⟩

theorem spsc_offer_prepublication_refusal_untouched (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome)
    (h : (spscOffer s owner pid kick).outcome = .full ∨
         (spscOffer s owner pid kick).outcome = .closed ∨
         (spscOffer s owner pid kick).outcome = .wrongOwner) :
    (spscOffer s owner pid kick).effect = .untouched ∧
      (spscOffer s owner pid kick).state = s := by
  unfold spscOffer at h ⊢
  by_cases hg : s.shellCount = 0 ∨ s.producerOwner ≠ some owner
  · rw [ite_eq_left hg] at h ⊢
    exact ⟨rfl, rfl⟩
  · rw [ite_eq_right hg] at h ⊢
    by_cases hf : s.wakeFailed = true
    · rw [ite_eq_left hf] at h ⊢
      rcases h with h | h | h <;> cases h
    · rw [ite_eq_right hf] at h ⊢
      by_cases hc : s.phase ≠ .open
      · rw [ite_eq_left hc] at h ⊢
        exact ⟨rfl, rfl⟩
      · rw [ite_eq_right hc] at h ⊢
        by_cases hfull : spscOcc s.head s.tail = s.capacity
        · rw [ite_eq_left hfull] at h ⊢
          exact ⟨rfl, rfl⟩
        · rw [ite_eq_right hfull] at h ⊢
          by_cases ha : s.armed = true
          · rw [ite_eq_left ha] at h ⊢
            cases kick with
            | delivered =>
                rcases h with h | h | h <;> cases h
            | failed =>
                rcases h with h | h | h <;> cases h
          · rw [ite_eq_right ha] at h ⊢
            rcases h with h | h | h <;> cases h

theorem spsc_offer_faulted_refusal_untouched (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (f : s.wakeFailed = true) :
    (spscOffer s owner pid kick).outcome = .wakeFailed ∧
      (spscOffer s owner pid kick).effect = .untouched ∧
      (spscOffer s owner pid kick).state = s := by
  have guard : ¬ (s.shellCount = 0 ∨ s.producerOwner ≠ some owner) := by
    intro hh
    rcases hh with h0 | hne
    · omega
    · exact hne ok
  unfold spscOffer
  rw [ite_eq_right guard, ite_eq_left f]
  exact ⟨rfl, rfl, rfl⟩

theorem spsc_offer_full_refusal_untouched (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome) (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open)
    (full : spscOcc s.head s.tail = s.capacity) :
    (spscOffer s owner pid kick).outcome = .full ∧
      (spscOffer s owner pid kick).effect = .untouched ∧
      (spscOffer s owner pid kick).state = s := by
  have guard : ¬ (s.shellCount = 0 ∨ s.producerOwner ≠ some owner) := by
    intro hh
    rcases hh with h0 | hne
    · omega
    · exact hne ok
  have nf : ¬ (s.wakeFailed = true) := by
    intro hh; rw [noFault] at hh; exact Bool.false_ne_true hh
  have no : ¬ (s.phase ≠ .open) := by
    intro hh; exact hh openPhase
  unfold spscOffer
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right no, ite_eq_left full]
  exact ⟨rfl, rfl, rfl⟩

theorem spsc_offer_unarmed_publishes (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome) (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open)
    (space : spscOcc s.head s.tail < s.capacity) (unarmed : s.armed = false) :
    (spscOffer s owner pid kick).outcome = .accepted ∧
      (spscOffer s owner pid kick).effect = .markedAndRetained ∧
      (spscOffer s owner pid kick).state.slots[s.tail % s.capacity]? = some (some pid) ∧
      (spscOffer s owner pid kick).state.tail = spscWrap (s.tail + 1) ∧
      (spscOffer s owner pid kick).state.armed = false ∧
      (spscOffer s owner pid kick).state.doorbellPending = s.doorbellPending ∧
      pid ∈ (spscOffer s owner pid kick).state.marked ∧
      spscQueued (spscOffer s owner pid kick).state = spscQueued s ++ [pid] := by
  have guard := producer_guard_neg live ok
  have nf := bool_not_true noFault
  have no := not_phase_ne_open openPhase
  have nfull : ¬ (spscOcc s.head s.tail = s.capacity) := by omega
  have narm : ¬ (s.armed = true) := bool_not_true unarmed
  unfold spscOffer
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right no, ite_eq_right nfull,
    ite_eq_right narm]
  dsimp only
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hlen : s.tail % s.capacity < s.slots.length := by
    rw [h.slots_length]
    exact Nat.mod_lt s.tail hcap_pos
  refine ⟨rfl, rfl, List.getElem?_set_self hlen, rfl, rfl, rfl, ?_, ?_⟩
  · by_cases hmem : pid ∈ s.marked
    · rw [ite_eq_left hmem]
      exact hmem
    · rw [ite_eq_right hmem]
      rw [List.mem_append]
      exact Or.inr (by simp)
  · exact queued_published_fields (s := s) (pid := pid) h space rfl rfl rfl rfl

theorem spsc_offer_armed_delivered_wakes (s : SpscState) (owner pid : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open)
    (space : spscOcc s.head s.tail < s.capacity) (armed : s.armed = true) :
    (spscOffer s owner pid .delivered).outcome = .accepted ∧
      (spscOffer s owner pid .delivered).effect = .markedAndRetained ∧
      (spscOffer s owner pid .delivered).state.armed = false ∧
      (spscOffer s owner pid .delivered).state.doorbellPending = true ∧
      spscQueued (spscOffer s owner pid .delivered).state = spscQueued s ++ [pid] := by
  have guard := producer_guard_neg live ok
  have nf := bool_not_true noFault
  have no := not_phase_ne_open openPhase
  have nfull : ¬ (spscOcc s.head s.tail = s.capacity) := by omega
  unfold spscOffer
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right no, ite_eq_right nfull,
    ite_eq_left armed]
  dsimp only
  refine ⟨rfl, rfl, rfl, rfl, ?_⟩
  exact queued_published_fields (s := s) (pid := pid) h space rfl rfl rfl rfl

theorem spsc_offer_armed_failed_faults (s : SpscState) (owner pid : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open)
    (space : spscOcc s.head s.tail < s.capacity) (armed : s.armed = true) :
    (spscOffer s owner pid .failed).outcome = .wakeFailed ∧
      (spscOffer s owner pid .failed).effect = .markedAndRetained ∧
      (spscOffer s owner pid .failed).state.wakeFailed = true ∧
      (spscOffer s owner pid .failed).state.phase = .closing ∧
      (spscOffer s owner pid .failed).state.armed = false ∧
      (spscOffer s owner pid .failed).state.slots[s.tail % s.capacity]? =
        some (some pid) ∧
      (spscOffer s owner pid .failed).state.tail = spscWrap (s.tail + 1) ∧
      spscQueued (spscOffer s owner pid .failed).state = spscQueued s ++ [pid] := by
  have guard := producer_guard_neg live ok
  have nf := bool_not_true noFault
  have no := not_phase_ne_open openPhase
  have nfull : ¬ (spscOcc s.head s.tail = s.capacity) := by omega
  unfold spscOffer
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right no, ite_eq_right nfull,
    ite_eq_left armed]
  dsimp only
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hlen : s.tail % s.capacity < s.slots.length := by
    rw [h.slots_length]
    exact Nat.mod_lt s.tail hcap_pos
  refine ⟨rfl, rfl, rfl, rfl, rfl, List.getElem?_set_self hlen, rfl, ?_⟩
  exact queued_published_fields (s := s) (pid := pid) h space rfl rfl rfl rfl

theorem spsc_take_item_moves_one (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner)
    (nonempty : spscOcc s.head s.tail > 0) :
    ∃ pid, (spscTake s owner).outcome = .item pid ∧
      (spscTake s owner).effect = .movedOut ∧
      spscQueued s = pid :: spscQueued (spscTake s owner).state ∧
      (spscTake s owner).state.head = spscWrap (s.head + 1) ∧
      (spscTake s owner).state.slots[s.head % s.capacity]? = some none := by
  have guard := consumer_guard_neg live ok
  obtain ⟨p, hp⟩ := slot_some_of_lt_occ h nonempty
  rw [show s.head + 0 = s.head by omega] at hp
  unfold spscTake
  rw [ite_eq_right guard, ite_eq_left nonempty]
  dsimp only
  rw [hp]
  refine ⟨p, rfl, rfl, ?_, rfl, ?_⟩
  · exact queued_take_fields (s := s) (p := p) h nonempty hp rfl rfl rfl rfl
  · have hcap_pos := valid_capacity_pos h.capacity_valid
    have hlen : s.head % s.capacity < s.slots.length := by
      rw [h.slots_length]
      exact Nat.mod_lt s.head hcap_pos
    exact List.getElem?_set_self hlen

theorem spsc_take_empty_or_closed_untouched (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner)
    (empty : spscOcc s.head s.tail = 0) :
    ((spscTake s owner).outcome = .empty ∨
      (spscTake s owner).outcome = .closed) ∧
      (spscTake s owner).effect = .untouched ∧
      (spscTake s owner).state.slots = s.slots ∧
      (spscTake s owner).state.head = s.head ∧
      (spscTake s owner).state.tail = s.tail ∧
      (s.phase = .open → (spscTake s owner).outcome = .empty ∧
        (spscTake s owner).state = s) ∧
      (s.phase ≠ .open → (spscTake s owner).outcome = .closed ∧
        (spscTake s owner).state.phase = .closed) := by
  have guard := consumer_guard_neg live ok
  have hnempty : ¬ (spscOcc s.head s.tail > 0) := by omega
  unfold spscTake
  rw [ite_eq_right guard, ite_eq_right hnempty]
  by_cases hopen : s.phase = .open
  · rw [ite_eq_left hopen]
    refine ⟨Or.inl rfl, rfl, rfl, rfl, rfl, ?_, ?_⟩
    · intro _
      exact ⟨rfl, rfl⟩
    · intro hne
      exact (hne hopen).elim
  · rw [ite_eq_right hopen]
    refine ⟨Or.inr rfl, rfl, rfl, rfl, rfl, ?_, ?_⟩
    · intro hp
      exact (hopen hp).elim
    · intro _
      refine ⟨rfl, ?_⟩
      by_cases hcl : s.phase = .closing
      · rw [ite_eq_left hcl]
      · rw [ite_eq_right hcl]
        exact phase_closed_of_ne hopen hcl

theorem spsc_arm_empty_sets_armed (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open) (empty : spscOcc s.head s.tail = 0) :
    (spscArm s owner).outcome = .armed ∧
      (spscArm s owner).state.armed = true ∧
      (spscArm s owner).state.slots = s.slots ∧
      (spscArm s owner).state.head = s.head ∧
      (spscArm s owner).state.tail = s.tail ∧
      (spscArm s owner).state.phase = s.phase ∧
      (spscArm s owner).state.doorbellPending = s.doorbellPending := by
  have guard := consumer_guard_neg live ok
  have nf := bool_not_true noFault
  have nwork : ¬ (spscOcc s.head s.tail > 0) := by omega
  have no := not_phase_ne_open openPhase
  unfold spscArm
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right nwork, ite_eq_right no]
  by_cases ha : s.armed = true
  · rw [ite_eq_left ha]
    dsimp only
    exact ⟨rfl, ha, rfl, rfl, rfl, rfl, rfl⟩
  · rw [ite_eq_right ha]
    dsimp only
    exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem spsc_arm_visible_work_drains (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner) (noFault : s.wakeFailed = false)
    (nonempty : spscOcc s.head s.tail > 0) :
    (spscArm s owner).outcome = .drain ∧ (spscArm s owner).state = s := by
  have guard := consumer_guard_neg live ok
  have nf := bool_not_true noFault
  unfold spscArm
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_left nonempty]
  exact ⟨rfl, rfl⟩

theorem spsc_arm_closing_empty_closes (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner) (noFault : s.wakeFailed = false)
    (closing : s.phase = .closing) (empty : spscOcc s.head s.tail = 0) :
    (spscArm s owner).outcome = .closed ∧
      (spscArm s owner).state.phase = .closed ∧
      (spscArm s owner).state.armed = s.armed ∧
      (spscArm s owner).state.doorbellPending = s.doorbellPending := by
  have guard := consumer_guard_neg live ok
  have nf := bool_not_true noFault
  have nwork : ¬ (spscOcc s.head s.tail > 0) := by omega
  have hnonopen : s.phase ≠ .open := by rw [closing]; decide
  unfold spscArm
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right nwork, ite_eq_left hnonopen]
  rw [ite_eq_left closing]
  dsimp only
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem spsc_arm_faulted_fails (s : SpscState) (owner : Nat)
    (h : s.shellCount > 0 ∧ s.consumerOwner = some owner)
    (f : s.wakeFailed = true) :
    (spscArm s owner).outcome = .wakeFailed ∧ (spscArm s owner).state = s := by
  have guard : ¬ (s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) := by
    intro hh
    rcases hh with h0 | hne
    · omega
    · exact hne h.2
  unfold spscArm
  rw [ite_eq_right guard, ite_eq_left f]
  exact ⟨rfl, rfl⟩

theorem spsc_arm_armed_offer_wakes (s : SpscState)
    (consumerOwner producerOwner pid : Nat) (h : SpscInv s)
    (live : s.shellCount > 0) (cok : s.consumerOwner = some consumerOwner)
    (pok : s.producerOwner = some producerOwner)
    (armed : (spscArm s consumerOwner).outcome = .armed) :
    let s1 := (spscArm s consumerOwner).state
    let r := spscOffer s1 producerOwner pid .delivered
    r.outcome = .accepted ∧ r.state.armed = false ∧
      r.state.doorbellPending = true ∧ r.effect = .markedAndRetained := by
  have guard := consumer_guard_neg live cok
  have noFault : s.wakeFailed = false := by
    by_cases hf : s.wakeFailed = true
    · unfold spscArm at armed
      rw [ite_eq_right guard, ite_eq_left hf] at armed
      cases armed
    · exact bool_eq_false_of_not_true hf
  have nf := bool_not_true noFault
  have hnwork : ¬ (spscOcc s.head s.tail > 0) := by
    intro hw
    unfold spscArm at armed
    rw [ite_eq_right guard, ite_eq_right nf, ite_eq_left hw] at armed
    cases armed
  have hopen : s.phase = .open := by
    by_cases hc : s.phase ≠ .open
    · unfold spscArm at armed
      rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right hnwork,
        ite_eq_left hc] at armed
      cases armed
    · by_cases hp : s.phase = .open
      · exact hp
      · exact (hc hp).elim
  have no := not_phase_ne_open hopen
  have hstate : (spscArm s consumerOwner).state =
      if s.armed = true then s else { s with armed := true } := by
    unfold spscArm
    rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right hnwork, ite_eq_right no]
    by_cases ha : s.armed = true
    · rw [ite_eq_left ha]
      dsimp only
      rw [ite_eq_left ha]
    · rw [ite_eq_right ha]
      dsimp only
      rw [ite_eq_right ha]
  have live1 : (spscArm s consumerOwner).state.shellCount > 0 := by
    rw [hstate]
    by_cases ha : s.armed = true
    · rw [ite_eq_left ha]
      exact live
    · rw [ite_eq_right ha]
      exact live
  have ok1 : (spscArm s consumerOwner).state.producerOwner = some producerOwner := by
    rw [hstate]
    by_cases ha : s.armed = true
    · rw [ite_eq_left ha]
      exact pok
    · rw [ite_eq_right ha]
      exact pok
  have wf1 : (spscArm s consumerOwner).state.wakeFailed = false := by
    rw [hstate]
    by_cases ha : s.armed = true
    · rw [ite_eq_left ha]
      exact noFault
    · rw [ite_eq_right ha]
      exact noFault
  have open1 : (spscArm s consumerOwner).state.phase = .open := by
    rw [hstate]
    by_cases ha : s.armed = true
    · rw [ite_eq_left ha]
      exact hopen
    · rw [ite_eq_right ha]
      exact hopen
  have armed1 : (spscArm s consumerOwner).state.armed = true := by
    rw [hstate]
    by_cases ha : s.armed = true
    · rw [ite_eq_left ha]
      exact ha
    · rw [ite_eq_right ha]
  have cap_pos := valid_capacity_pos h.capacity_valid
  have occ0 : spscOcc s.head s.tail = 0 := by omega
  have space1 : spscOcc (spscArm s consumerOwner).state.head
      (spscArm s consumerOwner).state.tail <
        (spscArm s consumerOwner).state.capacity := by
    rw [hstate]
    by_cases ha : s.armed = true
    · rw [ite_eq_left ha]
      rw [occ0]
      exact cap_pos
    · rw [ite_eq_right ha]
      dsimp only
      rw [occ0]
      exact cap_pos
  dsimp only
  have ho := spsc_offer_armed_delivered_wakes
    (s := (spscArm s consumerOwner).state) (owner := producerOwner) (pid := pid)
    (spsc_arm_inv h) live1 ok1 wf1 open1 space1 armed1
  exact ⟨ho.1, ho.2.2.1, ho.2.2.2.1, ho.2.1⟩

private theorem cut_cut_state_facts {s : SpscState} {owner : Nat} {cancel : Bool}
    {kick : SpscKickOutcome}
    (first : (spscCut s owner cancel kick).outcome = .cut) :
    (spscCut s owner cancel kick).state.phase = .closing ∧
      (spscCut s owner cancel kick).state.wakeFailed = false ∧
      (spscCut s owner cancel kick).state.producerOwner = s.producerOwner ∧
      (spscCut s owner cancel kick).state.shellCount = s.shellCount := by
  unfold spscCut at first ⊢
  by_cases hg : s.shellCount = 0 ∨ s.producerOwner ≠ some owner
  · rw [ite_eq_left hg] at first ⊢
    dsimp only at first
    cases first
  · rw [ite_eq_right hg] at first ⊢
    by_cases hf : s.wakeFailed = true
    · rw [ite_eq_left hf] at first ⊢
      dsimp only at first
      cases first
    · rw [ite_eq_right hf] at first ⊢
      by_cases hc : s.phase ≠ .open
      · rw [ite_eq_left hc] at first ⊢
        dsimp only at first
        cases first
      · rw [ite_eq_right hc] at first ⊢
        by_cases ha : s.armed = true
        · rw [ite_eq_left ha] at first ⊢
          cases kick with
          | delivered =>
              dsimp only
              exact ⟨rfl, bool_eq_false_of_not_true hf, rfl, rfl⟩
          | failed =>
              dsimp only at first
              cases first
        · rw [ite_eq_right ha] at first ⊢
          dsimp only
          exact ⟨rfl, bool_eq_false_of_not_true hf, rfl, rfl⟩

private theorem cut_already_eq (s : SpscState) (owner : Nat) (cancel : Bool)
    (kick : SpscKickOutcome)
    (guard : ¬ (s.shellCount = 0 ∨ s.producerOwner ≠ some owner))
    (nf : ¬ (s.wakeFailed = true)) (hnonopen : s.phase ≠ .open) :
    spscCut s owner cancel kick = { state := s, outcome := .alreadyCut } := by
  unfold spscCut
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_left hnonopen]

theorem spsc_cut_armed_delivered_kicks (s : SpscState) (owner : Nat) (cancel : Bool)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open) (armed : s.armed = true) :
    (spscCut s owner cancel .delivered).outcome = .cut ∧
      (spscCut s owner cancel .delivered).state.phase = .closing ∧
      (spscCut s owner cancel .delivered).state.armed = false ∧
      (spscCut s owner cancel .delivered).state.doorbellPending = true ∧
      (spscCut s owner cancel .delivered).state.cancelled = (s.cancelled || cancel) := by
  have guard := producer_guard_neg live ok
  have nf := bool_not_true noFault
  have no := not_phase_ne_open openPhase
  unfold spscCut
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right no, ite_eq_left armed]
  dsimp only
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem spsc_cut_armed_failed_faults (s : SpscState) (owner : Nat) (cancel : Bool)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open) (armed : s.armed = true) :
    (spscCut s owner cancel .failed).outcome = .wakeFailed ∧
      (spscCut s owner cancel .failed).state.wakeFailed = true ∧
      (spscCut s owner cancel .failed).state.phase = .closing ∧
      (spscCut s owner cancel .failed).state.armed = false ∧
      (spscCut s owner cancel .failed).state.cancelled = (s.cancelled || cancel) ∧
      spscQueued (spscCut s owner cancel .failed).state = spscQueued s := by
  have guard := producer_guard_neg live ok
  have nf := bool_not_true noFault
  have no := not_phase_ne_open openPhase
  unfold spscCut
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right no, ite_eq_left armed]
  dsimp only
  refine ⟨rfl, rfl, rfl, rfl, rfl, ?_⟩
  exact spscQueued_congr rfl rfl rfl rfl

theorem spsc_cut_unarmed_no_kick (s : SpscState) (owner : Nat) (cancel : Bool)
    (kick : SpscKickOutcome) (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open) (unarmed : s.armed = false) :
    (spscCut s owner cancel kick).outcome = .cut ∧
      (spscCut s owner cancel kick).state.phase = .closing ∧
      (spscCut s owner cancel kick).state.cancelled = (s.cancelled || cancel) ∧
      (spscCut s owner cancel kick).state.doorbellPending = s.doorbellPending := by
  have guard := producer_guard_neg live ok
  have nf := bool_not_true noFault
  have no := not_phase_ne_open openPhase
  have nu := bool_not_true unarmed
  unfold spscCut
  rw [ite_eq_right guard, ite_eq_right nf, ite_eq_right no, ite_eq_right nu]
  dsimp only
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem spsc_cut_second_already (s : SpscState) (owner : Nat)
    (cancel1 cancel2 : Bool) (kick1 : SpscKickOutcome)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.producerOwner = some owner) (noFault : s.wakeFailed = false)
    (openPhase : s.phase = .open)
    (first : (spscCut s owner cancel1 kick1).outcome = .cut) :
    let s1 := (spscCut s owner cancel1 kick1).state
    (spscCut s1 owner cancel2 .delivered).outcome = .alreadyCut ∧
      (spscCut s1 owner cancel2 .delivered).state = s1 := by
  have hfacts := cut_cut_state_facts (s := s) (owner := owner)
    (cancel := cancel1) (kick := kick1) first
  have s1live : (spscCut s owner cancel1 kick1).state.shellCount > 0 := by
    rw [hfacts.2.2.2]
    exact live
  have s1ok : (spscCut s owner cancel1 kick1).state.producerOwner = some owner := by
    rw [hfacts.2.2.1]
    exact ok
  have s1wf : (spscCut s owner cancel1 kick1).state.wakeFailed = false := hfacts.2.1
  have s1phase : (spscCut s owner cancel1 kick1).state.phase = .closing := hfacts.1
  have guard2 := producer_guard_neg s1live s1ok
  have nf2 := bool_not_true s1wf
  have hc2 : (spscCut s owner cancel1 kick1).state.phase ≠ .open := by
    rw [s1phase]
    decide
  dsimp only
  rw [cut_already_eq (s := (spscCut s owner cancel1 kick1).state) (owner := owner)
    (cancel := cancel2) (kick := .delivered) guard2 nf2 hc2]
  exact ⟨rfl, rfl⟩

theorem spsc_drain_wake_woke_consumes (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner) :
    (spscDrainWake s owner .woke).outcome = .woke ∧
      (spscDrainWake s owner .woke).state.doorbellPending = false ∧
      (spscDrainWake s owner .woke).state.slots = s.slots ∧
      (spscDrainWake s owner .woke).state.phase = s.phase := by
  have guard := consumer_guard_neg live ok
  unfold spscDrainWake
  rw [ite_eq_right guard]
  dsimp only
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem spsc_drain_wake_empty_no_wake (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner) (noFault : s.wakeFailed = false) :
    (spscDrainWake s owner .empty).outcome = .noWake ∧
      (spscDrainWake s owner .empty).state = s := by
  have guard := consumer_guard_neg live ok
  have nf := bool_not_true noFault
  unfold spscDrainWake
  rw [ite_eq_right guard]
  dsimp only
  rw [ite_eq_right nf]
  exact ⟨rfl, rfl⟩

theorem spsc_drain_wake_failed_faults (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0)
    (ok : s.consumerOwner = some owner) :
    (spscDrainWake s owner .failed).outcome = .wakeFailed ∧
      (spscDrainWake s owner .failed).state.wakeFailed = true ∧
      (spscDrainWake s owner .failed).state.phase =
        (if s.phase = .open then .closing else s.phase) ∧
      (spscDrainWake s owner .failed).state.armed = s.armed ∧
      spscQueued (spscDrainWake s owner .failed).state = spscQueued s := by
  have guard := consumer_guard_neg live ok
  unfold spscDrainWake
  rw [ite_eq_right guard]
  dsimp only
  refine ⟨rfl, rfl, rfl, rfl, ?_⟩
  exact spscQueued_congr rfl rfl rfl rfl

theorem spsc_drain_wake_faulted_empty_fails (s : SpscState) (owner : Nat)
    (h : s.shellCount > 0 ∧ s.consumerOwner = some owner)
    (f : s.wakeFailed = true) :
    (spscDrainWake s owner .empty).outcome = .wakeFailed ∧
      (spscDrainWake s owner .empty).state = s := by
  have guard : ¬ (s.shellCount = 0 ∨ s.consumerOwner ≠ some owner) := by
    intro hh
    rcases hh with h0 | hne
    · omega
    · exact hne h.2
  unfold spscDrainWake
  rw [ite_eq_right guard]
  dsimp only
  rw [ite_eq_left f]
  exact ⟨rfl, rfl⟩

theorem spsc_attach_producer_once (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0) (openPhase : s.phase = .open)
    (noneYet : s.producerOwner = none) :
    (spscAttachProducer s owner).outcome = .attached ∧
      (spscAttachProducer s owner).state.producerOwner = some owner ∧
      (spscAttachProducer s owner).state.shellCount = s.shellCount + 1 ∧
      (spscAttachProducer (spscAttachProducer s owner).state owner).outcome =
        .alreadyAttached ∧
      (spscAttachProducer (spscAttachProducer s owner).state owner).state =
        (spscAttachProducer s owner).state := by
  have no := not_phase_ne_open openPhase
  have hnot : ¬ (s.producerOwner.isSome = true) := by
    rw [noneYet]
    decide
  have h1 : spscAttachProducer s owner =
      { state := { s with
          producerOwner := some owner
          shellCount := s.shellCount + 1 },
        outcome := .attached } := by
    unfold spscAttachProducer
    rw [ite_eq_right no, ite_eq_right hnot]
  have h2 : spscAttachProducer
      { s with
          producerOwner := some owner
          shellCount := s.shellCount + 1 } owner =
      { state := { s with
          producerOwner := some owner
          shellCount := s.shellCount + 1 },
        outcome := .alreadyAttached } := by
    have no2 : ¬ (({ s with
        producerOwner := some owner
        shellCount := s.shellCount + 1 }).phase ≠ .open) := by
      change ¬ (s.phase ≠ .open)
      exact no
    have some2 : ({ s with
        producerOwner := some owner
        shellCount := s.shellCount + 1 }).producerOwner.isSome = true := rfl
    unfold spscAttachProducer
    rw [ite_eq_right no2, ite_eq_left some2]
  rw [h1, h2]
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem spsc_attach_consumer_once (s : SpscState) (owner : Nat)
    (h : SpscInv s) (live : s.shellCount > 0) (openPhase : s.phase = .open)
    (noneYet : s.consumerOwner = none) :
    (spscAttachConsumer s owner).outcome = .attached ∧
      (spscAttachConsumer s owner).state.consumerOwner = some owner ∧
      (spscAttachConsumer s owner).state.shellCount = s.shellCount + 1 ∧
      (spscAttachConsumer (spscAttachConsumer s owner).state owner).outcome =
        .alreadyAttached ∧
      (spscAttachConsumer (spscAttachConsumer s owner).state owner).state =
        (spscAttachConsumer s owner).state := by
  have no := not_phase_ne_open openPhase
  have hnot : ¬ (s.consumerOwner.isSome = true) := by
    rw [noneYet]
    decide
  have h1 : spscAttachConsumer s owner =
      { state := { s with
          consumerOwner := some owner
          shellCount := s.shellCount + 1 },
        outcome := .attached } := by
    unfold spscAttachConsumer
    rw [ite_eq_right no, ite_eq_right hnot]
  have h2 : spscAttachConsumer
      { s with
          consumerOwner := some owner
          shellCount := s.shellCount + 1 } owner =
      { state := { s with
          consumerOwner := some owner
          shellCount := s.shellCount + 1 },
        outcome := .alreadyAttached } := by
    have no2 : ¬ (({ s with
        consumerOwner := some owner
        shellCount := s.shellCount + 1 }).phase ≠ .open) := by
      change ¬ (s.phase ≠ .open)
      exact no
    have some2 : ({ s with
        consumerOwner := some owner
        shellCount := s.shellCount + 1 }).consumerOwner.isSome = true := rfl
    unfold spscAttachConsumer
    rw [ite_eq_right no2, ite_eq_left some2]
  rw [h1, h2]
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem spsc_attach_closed_when_cut (s : SpscState) (owner : Nat)
    (h : s.phase ≠ .open) :
    (spscAttachProducer s owner).outcome = .closed ∧
      (spscAttachProducer s owner).state = s ∧
      (spscAttachConsumer s owner).outcome = .closed ∧
      (spscAttachConsumer s owner).state = s := by
  unfold spscAttachProducer spscAttachConsumer
  rw [ite_eq_left h, ite_eq_left h]
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem spsc_release_not_last_keeps_queued (s : SpscState) (h : SpscInv s)
    (many : s.shellCount > 1) :
    (spscReleaseShell s).dropped = [] ∧
      (spscReleaseShell s).state.shellCount = s.shellCount - 1 ∧
      (spscReleaseShell s).state.slots = s.slots ∧
      (spscReleaseShell s).state.head = s.head ∧
      (spscReleaseShell s).state.tail = s.tail ∧
      spscQueued (spscReleaseShell s).state = spscQueued s := by
  have n0 : ¬ (s.shellCount = 0) := by omega
  have many' : s.shellCount > 1 := many
  unfold spscReleaseShell
  rw [ite_eq_right n0, ite_eq_left many']
  exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem releaseShell_zero (s : SpscState) (h0 : s.shellCount = 0) :
    spscReleaseShell s = { state := s, dropped := [] } := by
  unfold spscReleaseShell
  rw [ite_eq_left h0]

theorem spsc_release_last_drops_residual_once (s : SpscState) (h : SpscInv s)
    (last : s.shellCount = 1) :
    (spscReleaseShell s).dropped = spscQueued s ∧
      (spscReleaseShell s).state.dropped = s.dropped ++ spscQueued s ∧
      (spscReleaseShell s).state.shellCount = 0 ∧
      spscQueued (spscReleaseShell s).state = [] ∧
      (spscReleaseShell s).state.phase = .closed ∧
      (spscReleaseShell (spscReleaseShell s).state).dropped = [] ∧
      (spscReleaseShell (spscReleaseShell s).state).state =
        (spscReleaseShell s).state := by
  have h0 : ¬ (s.shellCount = 0) := by omega
  have hmany : ¬ (s.shellCount > 1) := by omega
  have hrel : spscReleaseShell s =
      { state := { s with
          shellCount := 0
          slots := List.replicate s.capacity none
          head := 0
          tail := 0
          armed := false
          phase := .closed
          doorbellPending := false
          dropped := s.dropped ++ spscQueued s },
        dropped := spscQueued s } := by
    unfold spscReleaseShell
    rw [ite_eq_right h0, ite_eq_right hmany]
  have hzero : (spscReleaseShell s).state.shellCount = 0 := by
    rw [hrel]
  have hrel2 := releaseShell_zero (spscReleaseShell s).state hzero
  rw [hrel2, hrel]
  dsimp only
  have hcap_pos := valid_capacity_pos h.capacity_valid
  have hcap_ne : s.capacity ≠ 0 := by omega
  refine ⟨rfl, rfl, rfl, ?_, rfl, rfl, rfl⟩
  unfold spscQueued
  dsimp only
  rw [ite_eq_right hcap_ne]
  have hocc0 : spscOcc 0 0 = 0 := by
    unfold spscOcc
    rw [Nat.zero_add, Nat.sub_zero, Nat.mod_self]
  rw [hocc0]
  rw [List.range_eq_nil.mpr rfl, List.filterMap_nil]

private theorem reach_new_one : SpscReach spscInitial := by
  refine SpscReach.new (capacity := 1) ?_
  unfold spscNew spscValidCapacity spscIsPow2 spscMaxCapacity spscInitial
  decide

private theorem reach_attachProducer {s : SpscState} (h : SpscReach s) (owner : Nat) :
    SpscReach (spscAttachProducer s owner).state :=
  SpscReach.attachProducer h rfl

private theorem reach_attachConsumer {s : SpscState} (h : SpscReach s) (owner : Nat) :
    SpscReach (spscAttachConsumer s owner).state :=
  SpscReach.attachConsumer h rfl

private theorem reach_offer {s : SpscState} (h : SpscReach s) (owner pid : Nat)
    (kick : SpscKickOutcome) : SpscReach (spscOffer s owner pid kick).state :=
  SpscReach.offer h rfl

private theorem reach_cut {s : SpscState} (h : SpscReach s) (owner : Nat)
    (cancel : Bool) (kick : SpscKickOutcome) :
    SpscReach (spscCut s owner cancel kick).state :=
  SpscReach.cut h rfl

private theorem reach_take {s : SpscState} (h : SpscReach s) (owner : Nat) :
    SpscReach (spscTake s owner).state :=
  SpscReach.take h rfl

private theorem reach_arm {s : SpscState} (h : SpscReach s) (owner : Nat) :
    SpscReach (spscArm s owner).state :=
  SpscReach.arm h rfl

private theorem reach_drainWake {s : SpscState} (h : SpscReach s) (owner : Nat)
    (read : SpscDoorbellRead) : SpscReach (spscDrainWake s owner read).state :=
  SpscReach.drainWake h rfl

private theorem reach_releaseShell {s : SpscState} (h : SpscReach s) :
    SpscReach (spscReleaseShell s).state :=
  SpscReach.releaseShell h rfl

theorem spsc_reachable_armed_witness :
    ∃ s : SpscState, SpscReach s ∧ s.phase = .open ∧ s.armed = true ∧
      spscQueued s = [] ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscArm s2 9).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_arm hr2 9
  refine ⟨s3, hr3, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem spsc_reachable_full_refusal_witness :
    ∃ s : SpscState, SpscReach s ∧ spscOcc s.head s.tail = s.capacity ∧
      s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧
      (spscOffer s 7 11 .delivered).outcome = .full ∧
      (spscOffer s 7 11 .delivered).effect = .untouched := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscOffer s2 7 10 .delivered).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_offer hr2 7 10 .delivered
  refine ⟨s3, hr3, ?_, ?_, ?_, ?_, ?_⟩ <;> decide

theorem spsc_reachable_armed_offer_wake_witness :
    ∃ s : SpscState, SpscReach s ∧ s.armed = true ∧ s.phase = .open ∧
      s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ s.wakeFailed = false ∧
      (spscOffer s 7 11 .delivered).outcome = .accepted ∧
      (spscOffer s 7 11 .delivered).state.armed = false ∧
      (spscOffer s 7 11 .delivered).state.doorbellPending = true ∧
      SpscReach (spscOffer s 7 11 .delivered).state := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscArm s2 9).state
  let s4 : SpscState := (spscOffer s3 7 11 .delivered).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_arm hr2 9
  have hr4 : SpscReach s4 := reach_offer hr3 7 11 .delivered
  refine ⟨s3, hr3, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, hr4⟩ <;> decide

theorem spsc_reachable_armed_offer_fault_witness :
    ∃ s : SpscState, SpscReach s ∧ s.armed = true ∧ s.phase = .open ∧
      s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ s.wakeFailed = false ∧
      (spscOffer s 7 11 .failed).outcome = .wakeFailed ∧
      (spscOffer s 7 11 .failed).state.wakeFailed = true ∧
      spscQueued (spscOffer s 7 11 .failed).state = [11] ∧
      SpscReach (spscOffer s 7 11 .failed).state := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscArm s2 9).state
  let s4 : SpscState := (spscOffer s3 7 11 .failed).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_arm hr2 9
  have hr4 : SpscReach s4 := reach_offer hr3 7 11 .failed
  refine ⟨s3, hr3, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, hr4⟩ <;> decide

theorem spsc_reachable_close_drain_witness :
    ∃ (s sCut sTaken sClosed : SpscState),
      SpscReach s ∧ s.capacity = 1 ∧ s.phase = .open ∧ spscQueued s = [10] ∧
      s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧
      (spscClose s 7 .delivered).outcome = .cut ∧
      (spscClose s 7 .delivered).state = sCut ∧
      SpscReach sCut ∧ sCut.phase = .closing ∧ spscQueued sCut = [10] ∧
      (spscTake sCut 9).outcome = .item 10 ∧
      (spscTake sCut 9).state = sTaken ∧
      SpscReach sTaken ∧ sTaken.phase = .closing ∧ spscQueued sTaken = [] ∧
      (spscTake sTaken 9).outcome = .closed ∧
      (spscTake sTaken 9).state = sClosed ∧
      SpscReach sClosed ∧ sClosed.phase = .closed ∧ spscQueued sClosed = [] ∧
      sClosed.producerOwner = some 7 ∧ sClosed.consumerOwner = some 9 := by
  let root : SpscState := spscInitial
  let sAttached : SpscState := (spscAttachProducer root 7).state
  let s : SpscState := (spscAttachConsumer sAttached 9).state
  let sQueued : SpscState := (spscOffer s 7 10 .delivered).state
  let sCut : SpscState := (spscCut sQueued 7 false .delivered).state
  let sTaken : SpscState := (spscTake sCut 9).state
  let sClosed : SpscState := (spscTake sTaken 9).state
  have hroot : SpscReach root := reach_new_one
  have hAttached : SpscReach sAttached := reach_attachProducer hroot 7
  have hr : SpscReach s := reach_attachConsumer hAttached 9
  have hQueued : SpscReach sQueued := reach_offer hr 7 10 .delivered
  have hrCut : SpscReach sCut := reach_cut hQueued 7 false .delivered
  have hrTaken : SpscReach sTaken := reach_take hrCut 9
  have hrClosed : SpscReach sClosed := reach_take hrTaken 9
  refine ⟨sQueued, sCut, sTaken, sClosed, hQueued, ?_, ?_, ?_, ?_, ?_, ?_,
    rfl, hrCut, ?_, ?_, ?_, rfl, hrTaken, ?_, ?_, ?_, rfl, hrClosed, ?_, ?_, ?_, ?_⟩
  <;> decide

theorem spsc_reachable_capacity_one_reuse_witness :
    ∃ (s0 s1 s2 s3 s4 : SpscState),
      SpscReach s0 ∧ s0.capacity = 1 ∧ s0.phase = .open ∧
      s0.producerOwner = some 7 ∧ s0.consumerOwner = some 9 ∧
      spscQueued s0 = [] ∧
      (spscOffer s0 7 10 .delivered).outcome = .accepted ∧
      (spscOffer s0 7 10 .delivered).state = s1 ∧
      SpscReach s1 ∧ spscQueued s1 = [10] ∧ s1.slots = [some 10] ∧
      s1.head = 0 ∧ s1.tail = 1 ∧
      (spscTake s1 9).outcome = .item 10 ∧
      (spscTake s1 9).state = s2 ∧
      SpscReach s2 ∧ spscQueued s2 = [] ∧ s2.slots = [none] ∧
      s2.head = 1 ∧ s2.tail = 1 ∧
      (spscOffer s2 7 11 .delivered).outcome = .accepted ∧
      (spscOffer s2 7 11 .delivered).state = s3 ∧
      SpscReach s3 ∧ spscQueued s3 = [11] ∧ s3.slots = [some 11] ∧
      s3.head = 1 ∧ s3.tail = 2 ∧
      (spscTake s3 9).outcome = .item 11 ∧
      (spscTake s3 9).state = s4 ∧
      SpscReach s4 ∧ spscQueued s4 = [] ∧ s4.slots = [none] ∧
      s4.head = 2 ∧ s4.tail = 2 ∧
      s4.capacity = 1 ∧ s4.shellCount = 3 := by
  let root : SpscState := spscInitial
  let sAttached : SpscState := (spscAttachProducer root 7).state
  let s0 : SpscState := (spscAttachConsumer sAttached 9).state
  let s1 : SpscState := (spscOffer s0 7 10 .delivered).state
  let s2 : SpscState := (spscTake s1 9).state
  let s3 : SpscState := (spscOffer s2 7 11 .delivered).state
  let s4 : SpscState := (spscTake s3 9).state
  have hroot : SpscReach root := reach_new_one
  have hAttached : SpscReach sAttached := reach_attachProducer hroot 7
  have hr0 : SpscReach s0 := reach_attachConsumer hAttached 9
  have hr1 : SpscReach s1 := reach_offer hr0 7 10 .delivered
  have hr2 : SpscReach s2 := reach_take hr1 9
  have hr3 : SpscReach s3 := reach_offer hr2 7 11 .delivered
  have hr4 : SpscReach s4 := reach_take hr3 9
  refine ⟨s0, s1, s2, s3, s4, hr0, ?_, ?_, ?_, ?_, ?_, ?_, rfl, hr1, ?_, ?_, ?_,
    ?_, ?_, rfl, hr2, ?_, ?_, ?_, ?_, ?_, rfl, hr3, ?_, ?_, ?_, ?_, ?_, rfl, hr4,
    ?_, ?_, ?_, ?_, ?_, ?_⟩
  <;> decide

theorem spsc_reachable_release_residual_witness :
    ∃ s : SpscState, SpscReach s ∧ s.shellCount = 1 ∧ spscQueued s = [11] ∧
      (spscReleaseShell s).dropped = [11] ∧
      SpscReach (spscReleaseShell s).state := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscOffer s2 7 11 .delivered).state
  let s4 : SpscState := (spscReleaseShell s3).state
  let s5 : SpscState := (spscReleaseShell s4).state
  let s6 : SpscState := (spscReleaseShell s5).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_offer hr2 7 11 .delivered
  have hr4 : SpscReach s4 := reach_releaseShell hr3
  have hr5 : SpscReach s5 := reach_releaseShell hr4
  have hr6 : SpscReach s6 := reach_releaseShell hr5
  refine ⟨s5, hr5, ?_, ?_, ?_, hr6⟩ <;> decide

theorem spsc_reachable_wrong_owner_witness :
    ∃ s : SpscState, SpscReach s ∧ s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧
      (spscOffer s 8 11 .delivered).outcome = .wrongOwner ∧
      (spscOffer s 8 11 .delivered).effect = .untouched := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  refine ⟨s2, hr2, ?_, ?_, ?_, ?_⟩ <;> decide

def spscOfferNoWakeMutant (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome) : SpscOfferResult :=
  let r := spscOffer s owner pid kick
  if r.outcome == .accepted && s.armed then
    { r with state := { r.state with doorbellPending := false } }
  else r

def SpscOfferArmedWakeOk (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome) (r : SpscOfferResult) : Prop :=
  s.armed = true → s.phase = .open → s.wakeFailed = false →
    s.producerOwner = some owner → spscOcc s.head s.tail < s.capacity →
      r.outcome = .accepted → r.state.armed = false →
        r.state.doorbellPending = true

theorem bad_offer_no_wake_mutant_rejected :
    ∃ s : SpscState, SpscReach s ∧ s.armed = true ∧ s.phase = .open ∧
      s.producerOwner = some 7 ∧ s.consumerOwner = some 9 ∧ s.wakeFailed = false ∧
      ¬ SpscOfferArmedWakeOk s 7 11 .delivered
        (spscOfferNoWakeMutant s 7 11 .delivered) := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscArm s2 9).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_arm hr2 9
  refine ⟨s3, hr3, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · decide
  · decide
  · decide
  · decide
  · decide
  · intro h
    unfold SpscOfferArmedWakeOk at h
    have h1 : s3.armed = true := by decide
    have h2 : s3.phase = .open := by decide
    have h3 : s3.wakeFailed = false := by decide
    have h4 : s3.producerOwner = some 7 := by decide
    have h5 : spscOcc s3.head s3.tail < s3.capacity := by decide
    have h6 : (spscOfferNoWakeMutant s3 7 11 .delivered).outcome = .accepted := by
      decide
    have h7 : (spscOfferNoWakeMutant s3 7 11 .delivered).state.armed = false := by
      decide
    have hd : (spscOfferNoWakeMutant s3 7 11 .delivered).state.doorbellPending =
        true := h h1 h2 h3 h4 h5 h6 h7
    have hf : (spscOfferNoWakeMutant s3 7 11 .delivered).state.doorbellPending =
        false := by decide
    rw [hf] at hd
    exact Bool.false_ne_true hd

def spscTakeNoClearMutant (s : SpscState) (owner : Nat) : SpscTakeResult :=
  let r := spscTake s owner
  if r.effect == .movedOut then
    { r with state := { r.state with slots := s.slots } }
  else r

theorem bad_take_no_clear_mutant_breaks_inv :
    ∃ s : SpscState, SpscReach s ∧ s.consumerOwner = some 9 ∧
      spscOcc s.head s.tail > 0 ∧
      ¬ SpscInv (spscTakeNoClearMutant s 9).state := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscOffer s2 7 11 .delivered).state
  let m : SpscState := (spscTakeNoClearMutant s3 9).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_offer hr2 7 11 .delivered
  refine ⟨s3, hr3, ?_, ?_, ?_⟩
  · decide
  · decide
  · change ¬ SpscInv m
    intro hinv
    have hi0 : 0 < m.capacity := by decide
    have hc := hinv.slots_canonical 0 hi0
    have hnot : ¬ (m.slots[(m.head + 0) % m.capacity]?).join.isSome =
        decide (0 < spscOcc m.head m.tail) := by decide
    exact hnot hc

def spscArmClosedMutant (s : SpscState) (owner : Nat) : SpscArmResult :=
  let r := spscArm s owner
  if r.outcome == .closed then
    { r with state := { r.state with armed := true } }
  else r

theorem bad_arm_closed_arms_mutant_breaks_inv :
    ∃ s : SpscState, SpscReach s ∧ s.consumerOwner = some 9 ∧ s.phase = .closed ∧
      s.wakeFailed = false ∧
      ¬ SpscInv (spscArmClosedMutant s 9).state := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscCut s2 7 false .delivered).state
  let s4 : SpscState := (spscArm s3 9).state
  let m : SpscState := (spscArmClosedMutant s4 9).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_cut hr2 7 false .delivered
  have hr4 : SpscReach s4 := reach_arm hr3 9
  refine ⟨s4, hr4, ?_, ?_, ?_, ?_⟩
  · decide
  · decide
  · decide
  · change ¬ SpscInv m
    intro hinv
    have hnonopen : m.phase ≠ .open := by decide
    have hwf : m.wakeFailed = false := by decide
    have harm : m.armed = true := by decide
    have hfalse := hinv.nonopen_unarmed_unless_faulted hnonopen hwf
    rw [hfalse] at harm
    exact (Bool.false_ne_true harm).elim

def spscReleasePartialMutant (s : SpscState) : SpscReleaseResult :=
  let r := spscReleaseShell s
  if !r.dropped.isEmpty then
    { r with state := { r.state with slots := s.slots } }
  else r

theorem bad_release_partial_mutant_breaks_inv :
    ∃ s : SpscState, SpscReach s ∧ s.shellCount = 1 ∧
      !(spscQueued s).isEmpty ∧
      ¬ SpscInv (spscReleasePartialMutant s).state := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscOffer s2 7 11 .delivered).state
  let s4 : SpscState := (spscReleaseShell s3).state
  let s5 : SpscState := (spscReleaseShell s4).state
  let m : SpscState := (spscReleasePartialMutant s5).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_offer hr2 7 11 .delivered
  have hr4 : SpscReach s4 := reach_releaseShell hr3
  have hr5 : SpscReach s5 := reach_releaseShell hr4
  refine ⟨s5, hr5, ?_, ?_, ?_⟩
  · decide
  · decide
  · change ¬ SpscInv m
    intro hinv
    have hi0 : 0 < m.capacity := by decide
    have hc := hinv.slots_canonical 0 hi0
    have hnot : ¬ (m.slots[(m.head + 0) % m.capacity]?).join.isSome =
        decide (0 < spscOcc m.head m.tail) := by decide
    exact hnot hc

def spscOfferOwnerOrderMutant (s : SpscState) (owner pid : Nat)
    (kick : SpscKickOutcome) : SpscOfferResult :=
  if s.wakeFailed then
    { state := s, outcome := .wakeFailed, effect := .untouched }
  else spscOffer s owner pid kick

theorem bad_offer_owner_order_mutant_rejected :
    ∃ s : SpscState, SpscReach s ∧ s.wakeFailed = true ∧
      s.producerOwner = some 7 ∧
      (spscOfferOwnerOrderMutant s 8 11 .delivered).outcome = .wakeFailed ∧
      ¬ ((spscOfferOwnerOrderMutant s 8 11 .delivered).outcome = .wrongOwner ∧
         (spscOfferOwnerOrderMutant s 8 11 .delivered).effect = .untouched ∧
         (spscOfferOwnerOrderMutant s 8 11 .delivered).state = s) := by
  let s0 : SpscState := spscInitial
  let s1 : SpscState := (spscAttachProducer s0 7).state
  let s2 : SpscState := (spscAttachConsumer s1 9).state
  let s3 : SpscState := (spscArm s2 9).state
  let s4 : SpscState := (spscOffer s3 7 11 .failed).state
  have hr0 : SpscReach s0 := reach_new_one
  have hr1 : SpscReach s1 := reach_attachProducer hr0 7
  have hr2 : SpscReach s2 := reach_attachConsumer hr1 9
  have hr3 : SpscReach s3 := reach_arm hr2 9
  have hr4 : SpscReach s4 := reach_offer hr3 7 11 .failed
  refine ⟨s4, hr4, ?_, ?_, ?_, ?_⟩ <;> decide

end LeanIn.Model.LaneHandoffSpsc

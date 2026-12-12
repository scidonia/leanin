module

public import Std
public import LeanIn.Model.Cell
public import LeanIn.Model.Multi


public section
/-!
# The one-ticket foreign wake, release/acquire ordering, and the pinned order contract

Three independent models live here. The first is the wake protocol for a single
delivery ticket: a completion claimant claims the wake, the owner or a foreign
thread pushes the ticket into the queue, a parked target is notified, and the
owner takes the ticket or the claim is given up or lost. The second is the
event-level release/acquire argument for one publication with several fields:
a field write is ordered before its read exactly when the publication's release
is matched by a read-from-the-same-publication acquire, or some separately
justified cross-thread edge supplies the ordering. The third is the pinned order
contract: an owner's push into its own carrier lane retains owner-push order,
and a foreign producer's submissions retain that producer's submission order,
while no global cross-producer oldest-first order is promised. The owner lane is
`Multi.pinned`, whose transitions `LeanIn.Model.Multi` defines; the foreign side
is the `Pinned.ForeignQueues` order abstraction, an order-only model of one lane
per producer, not the cell's shared foreign FIFO and not a C/FFI refinement.

## The wake property

**A successful foreign push is not lost.** Once a ticket has been enqueued by
the foreign verb, every later finite state either has that exact ticket
resolved, or still has it queued and ready, with a parked target notified. That
is `foreign_push_keeps_ticket_queued_ready_or_resolved` below, the first
declared theorem of the module.

The transitions encode the protocol's guards directly: a claim records the
winning completion claimant, a push requires that recorded winner and refuses a
claimant recorded as losing, readiness refuses a park, a resolved wake refuses
every push, the owner's push sets the ticket without a foreign readiness or
notification change, and taking a queued ticket resolves exactly that ticket.

## The ordering property

A release/acquire pair that reads from the same publication orders each field
write before its corresponding read, so the initialized value is the only
possible outcome. With the cross-thread edge removed and no other
synchronization, the abstract model admits a mixed observation, with one field
initialized and another still at its sentinel.

## What this is not

These are protocol models. They do not claim that the C runtime, the Lean FFI
wrappers or a concrete C schedule implement them. The wake model has no
fairness, eventual-polling or native-libuv-progress theorem: a ticket that stays
queued forever is a permitted behaviour. The ordering outcomes are event-graph
witnesses, not a compilation of release/acquire into machine instructions, and
the mixed observation is a counterfactual litmus for the absent edge, not a
claim about any executed program.
-/

namespace LeanIn.Model.Ordering

namespace Wake

/-- The phase of the single wake ticket: nobody has claimed it, a completion
claimant holds it, it is enqueued, or it has been resolved. -/
inductive Phase where
  | waiting
  | claimed
  | queued
  | resolved
deriving DecidableEq, Repr

/-- The wake state: the current phase, the completion claimant that won the
claim, the claimants that lost it, the queued and resolved ticket identities,
and the readiness, parking and notification bits. -/
structure State where
  phase : Phase := .waiting
  claimedBy : Option Nat := none
  losingClaimants : List Nat := []
  queuedTicket : Option Nat := none
  resolvedTicket : Option Nat := none
  ready : Bool := false
  parked : Bool := false
  notified : Bool := false
deriving DecidableEq, Repr

/-- The initial wake state: unclaimed, empty and not ready. -/
def init : State := {}

/-- The operations the wake protocol observes. A claim, a loss and a foreign
push carry the completion claimant's identity; a foreign push also carries the
ticket being enqueued. -/
inductive Op where
  | miss
  | park
  | claim (claimant : Nat)
  | lose (claimant : Nat)
  | giveUp
  | ownerPush (ticket : Nat)
  | foreignPush (claimant ticket : Nat)
  | leavePark
  | take
deriving DecidableEq, Repr

/-- The wake transitions. A successful claim records its claimant as the
winner. A push by the owner sets the ticket without touching readiness or
notification; a foreign push additionally sets readiness and notifies a parked
target. Readiness refuses a park. A foreign push requires a claimed wake whose
recorded winner is the caller, and a caller that is not a recorded loser, so a
losing or already-resolved claimant cannot enqueue. A loss requires a recorded
winner distinct from its claimant, and records that claimant among the losers.
Taking a queued ticket resolves exactly that ticket. -/
inductive Step : Op → State → State → Prop where
  | miss {s : State} (ready : s.ready = false) :
      Step .miss s s
  | park {s : State} (ready : s.ready = false) (parked : s.parked = false) :
      Step .park s { s with parked := true, notified := false }
  | claim {s : State} {claimant : Nat} (phase : s.phase = .waiting) :
      Step (.claim claimant) s
        { s with phase := .claimed, claimedBy := some claimant }
  | lose {s : State} {claimant winner : Nat}
      (claimed : s.claimedBy = some winner) (different : claimant ≠ winner) :
      Step (.lose claimant) s
        { s with losingClaimants := claimant :: s.losingClaimants }
  | giveUp {s : State} (phase : s.phase = .waiting) :
      Step .giveUp s { s with phase := .resolved }
  | ownerPush {s : State} {ticket : Nat} (phase : s.phase = .waiting) :
      Step (.ownerPush ticket) s
        { s with phase := .queued, queuedTicket := some ticket }
  | foreignPush {s : State} {claimant ticket : Nat}
      (phase : s.phase = .claimed) (winner : s.claimedBy = some claimant)
      (notLost : claimant ∉ s.losingClaimants) :
      Step (.foreignPush claimant ticket) s
        { s with
            phase := .queued
            queuedTicket := some ticket
            ready := true
            notified := s.parked }
  | leavePark {s : State} (parked : s.parked = true) (notified : s.notified = true) :
      Step .leavePark s { s with parked := false, notified := false }
  | take {s : State} (phase : s.phase = .queued) (parked : s.parked = false) :
      Step .take s
        { s with
            phase := .resolved
            resolvedTicket := s.queuedTicket
            queuedTicket := none
            ready := false }

/-- A finite sequence of wake transitions. -/
inductive Trace (step : Op → State → State → Prop) : State → List Op → State → Prop where
  | nil (s : State) : Trace step s [] s
  | cons {op : Op} {s t : State} {ops : List Op} {u : State}
      (h : step op s t) (rest : Trace step t ops u) : Trace step s (op :: ops) u

end Wake

namespace Order

/-- An event in the publication's event graph: a write to one field, the
publication, a load of the published value, or a read from one field. -/
inductive Event where
  | fieldWrite (field : Nat)
  | publish
  | load
  | fieldRead
deriving DecidableEq, Repr

/-- The synchronization a load uses: a release, an acquire, whether the load
reads from this specific winning publication, and any separately justified
cross-thread ordering such as a lock handoff. -/
structure Mode where
  release : Bool
  acquire : Bool
  readsFrom : Bool
  otherSync : Bool
deriving DecidableEq, Repr

/-- A load is ordered after its publication by a matching release/acquire pair
that reads from that publication, or by a separately justified edge. -/
def Mode.cross (m : Mode) : Prop :=
  (m.release = true ∧ m.acquire = true ∧ m.readsFrom = true) ∨ m.otherSync = true

/-- The event-graph edges: each field write precedes the publication, a
cross-thread edge orders the publication before the load, and the load precedes
each field read. -/
inductive Edge (m : Mode) : Event → Event → Prop where
  | writer (field : Nat) : Edge m (.fieldWrite field) .publish
  | cross (sync : m.cross) : Edge m .publish .load
  | reader : Edge m .load .fieldRead

/-- Happens-before is the transitive closure of the event-graph edges. -/
inductive HB (m : Mode) : Event → Event → Prop where
  | one {x y : Event} : Edge m x y → HB m x y
  | trans {x y z : Event} : HB m x y → HB m y z → HB m x z

/-- Whether an event belongs to the reading side of the publication. -/
def onReader : Event → Bool
  | .load | .fieldRead => true
  | .fieldWrite _ | .publish => false

/-- The read outcome for one field: the load reads from this publication, and
if the field write happens before the field read then the initialized value is
the one observed. -/
def FieldOutcome (m : Mode) (field : Nat) (initialized : Bool) : Prop :=
  m.readsFrom = true ∧
    (HB m (.fieldWrite field) .fieldRead → initialized = true)

end Order

namespace Pinned

/-- One foreign producer's submission lane: an order abstraction that keeps each producer's submitted
items in submission order. It is not the pinned cell's physical layout, where every foreign producer
appends to one shared FIFO. -/
structure ForeignQueues (α : Type) (n : Nat) where
  /-- The submitted items of each producer, oldest first. -/
  lanes : Fin n → List α

namespace ForeignQueues

/-- No producer has submitted anything. -/
def empty (α : Type) (n : Nat) : Pinned.ForeignQueues α n := { lanes := fun _ => [] }

/-- Append an item to the submitting producer's own lane. -/
def push {α : Type} {n : Nat} (queues : Pinned.ForeignQueues α n) (producer : Fin n) (item : α) :
    Pinned.ForeignQueues α n :=
  { queues with
      lanes := fun j => if j = producer then queues.lanes j ++ [item] else queues.lanes j }

/-- Remove the chosen producer's oldest pending item, returning it with the queues that remain. -/
def take {α : Type} {n : Nat} (queues : Pinned.ForeignQueues α n) (producer : Fin n) :
    Option (α × Pinned.ForeignQueues α n) :=
  match queues.lanes producer with
  | [] => none
  | x :: rest =>
      some (x, { queues with
        lanes := fun j => if j = producer then rest else queues.lanes j })

end ForeignQueues

end Pinned

/-- A successful foreign push is not lost: after it, every finite state either
resolves the exact ticket, or still holds that ticket queued and ready, with a
parked target notified. -/
theorem foreign_push_keeps_ticket_queued_ready_or_resolved
    {s t u : Wake.State} {claimant ticket : Nat} {ops : List Wake.Op}
    (push : Wake.Step (.foreignPush claimant ticket) s t)
    (tr : Wake.Trace Wake.Step t ops u) :
    u.resolvedTicket = some ticket ∨
      (u.queuedTicket = some ticket ∧ u.ready = true ∧
        (u.parked = true → u.notified = true)) := by
  let Good : Wake.State → Prop := fun v =>
    (v.phase = .resolved ∧ v.resolvedTicket = some ticket) ∨
      (v.phase = .queued ∧ v.queuedTicket = some ticket ∧ v.ready = true ∧
        (v.parked = true → v.notified = true))
  have pushed : Good t := by
    cases push with
    | foreignPush _ _ _ =>
      refine Or.inr ⟨rfl, rfl, rfl, ?_⟩
      intro hp
      exact hp
  have stepGood : ∀ {a b : Wake.State} {op : Wake.Op},
      Good a → Wake.Step op a b → Good b := by
    intro a b op ha st
    change ((a.phase = .resolved ∧ a.resolvedTicket = some ticket) ∨
      (a.phase = .queued ∧ a.queuedTicket = some ticket ∧ a.ready = true ∧
        (a.parked = true → a.notified = true))) at ha
    rcases ha with ⟨hphase, hres⟩ | ⟨hphase, hq, hr, hn⟩
    · cases st with
      | miss _ => exact Or.inl ⟨hphase, hres⟩
      | park _ _ => exact Or.inl ⟨hphase, hres⟩
      | claim phase => exact absurd (hphase.symm.trans phase) (by decide)
      | lose _ _ => exact Or.inl ⟨hphase, hres⟩
      | giveUp phase => exact absurd (hphase.symm.trans phase) (by decide)
      | ownerPush phase => exact absurd (hphase.symm.trans phase) (by decide)
      | foreignPush phase _ _ => exact absurd (hphase.symm.trans phase) (by decide)
      | leavePark _ _ => exact Or.inl ⟨hphase, hres⟩
      | take phase _ => exact absurd (hphase.symm.trans phase) (by decide)
    · cases st with
      | miss ready => exact absurd (hr.symm.trans ready) (by decide)
      | park ready _ => exact absurd (hr.symm.trans ready) (by decide)
      | claim phase => exact absurd (hphase.symm.trans phase) (by decide)
      | lose _ _ => exact Or.inr ⟨hphase, hq, hr, hn⟩
      | giveUp phase => exact absurd (hphase.symm.trans phase) (by decide)
      | ownerPush phase => exact absurd (hphase.symm.trans phase) (by decide)
      | foreignPush phase _ _ => exact absurd (hphase.symm.trans phase) (by decide)
      | leavePark _ _ =>
        refine Or.inr ⟨hphase, hq, hr, ?_⟩
        intro hp
        exact hp
      | take _ _ => exact Or.inl ⟨rfl, hq⟩
  have traceGood : ∀ {v : Wake.State}, Wake.Trace Wake.Step t ops v → Good v := by
    intro v hv
    exact Wake.Trace.rec (motive := fun s _ v _ => Good s → Good v)
      (fun _ hs => hs)
      (fun h _ ih hs => ih (stepGood hs h))
      hv pushed
  have reached := traceGood tr
  change ((u.phase = .resolved ∧ u.resolvedTicket = some ticket) ∨
    (u.phase = .queued ∧ u.queuedTicket = some ticket ∧ u.ready = true ∧
      (u.parked = true → u.notified = true))) at reached
  rcases reached with ⟨_, hres⟩ | ⟨_, hq, hr, hn⟩
  · exact Or.inl hres
  · exact Or.inr ⟨hq, hr, hn⟩

/-- Readiness refuses a park: a ready wake cannot be parked. -/
theorem readiness_refuses_park {s t : Wake.State}
    (ready : s.ready = true) : ¬ Wake.Step .park s t := by
  intro st
  cases st with
  | park notReady _ => exact absurd notReady (by rw [ready]; decide)

/-- The owner's push stores the ticket without a foreign readiness or
notification change: the queued ticket is the pushed one, and readiness and
notification are inherited from the source state. -/
theorem owner_push_does_not_foreign_wake {s t : Wake.State} {ticket : Nat}
    (push : Wake.Step (.ownerPush ticket) s t) :
    t.queuedTicket = some ticket ∧ t.ready = s.ready ∧ t.notified = s.notified := by
  cases push with
  | ownerPush _ => exact ⟨rfl, rfl, rfl⟩

/-- A claimant that has already resolved the wake cannot enqueue a foreign
push. -/
theorem resolved_loser_cannot_enqueue {s t : Wake.State} {claimant ticket : Nat}
    (resolved : s.phase = .resolved) :
    ¬ Wake.Step (.foreignPush claimant ticket) s t := by
  intro st
  cases st with
  | foreignPush claimed _ _ => exact absurd (resolved.symm.trans claimed) (by decide)

/-- A claimant recorded among the wake's losers cannot enqueue a foreign
push. -/
theorem losing_claimant_cannot_enqueue {s t : Wake.State} {claimant ticket : Nat}
    (lost : claimant ∈ s.losingClaimants) :
    ¬ Wake.Step (.foreignPush claimant ticket) s t := by
  intro st
  cases st with
  | foreignPush _ _ notLost => exact notLost lost

/-- The two schedules for an enqueue and a park of the same wake: enqueueing
first leaves readiness set, so the later park is refused; parking first lets
the enqueue set readiness and notify the parked target. -/
theorem both_enqueue_park_orders :
    (∃ pushedFirst : Wake.State,
      Wake.Trace Wake.Step Wake.init
        [.miss, .claim 17, .foreignPush 17 17] pushedFirst ∧
      pushedFirst.queuedTicket = some 17 ∧ pushedFirst.ready = true ∧
      ∀ t : Wake.State, ¬ Wake.Step .park pushedFirst t) ∧
    (∃ parkedFirst : Wake.State,
      Wake.Trace Wake.Step Wake.init
        [.miss, .claim 17, .park, .foreignPush 17 17] parkedFirst ∧
      parkedFirst.queuedTicket = some 17 ∧ parkedFirst.ready = true ∧
      parkedFirst.parked = true ∧ parkedFirst.notified = true) := by
  constructor
  · let pushedFirst : Wake.State :=
      { Wake.init with
        phase := .queued
        claimedBy := some 17
        queuedTicket := some 17
        ready := true }
    refine ⟨pushedFirst, ?_, rfl, rfl, ?_⟩
    · refine Wake.Trace.cons (Wake.Step.miss rfl) ?_
      refine Wake.Trace.cons (Wake.Step.claim rfl) ?_
      exact Wake.Trace.cons
        (Wake.Step.foreignPush rfl rfl (by exact List.not_mem_nil)) (Wake.Trace.nil pushedFirst)
    · intro t
      exact readiness_refuses_park (s := pushedFirst) rfl
  · let parkedFirst : Wake.State :=
      { Wake.init with
        phase := .queued
        claimedBy := some 17
        queuedTicket := some 17
        ready := true
        parked := true
        notified := true }
    refine ⟨parkedFirst, ?_, rfl, rfl, rfl, rfl⟩
    refine Wake.Trace.cons (Wake.Step.miss rfl) ?_
    refine Wake.Trace.cons (Wake.Step.claim rfl) ?_
    refine Wake.Trace.cons (Wake.Step.park rfl rfl) ?_
    exact Wake.Trace.cons
      (Wake.Step.foreignPush rfl rfl (by exact List.not_mem_nil)) (Wake.Trace.nil parkedFirst)

/-- A foreign push that reaches the wake from a live route reader keeps that
reader's descriptor credit positive and leaves the ticket queued and ready. -/
theorem routed_foreign_push_keeps_descriptor_credit
    {route : LeanIn.Model.Cell.State} {wake next : Wake.State}
    {reader claimant ticket : Nat} {ops : List Wake.Op}
    (routeInv : LeanIn.Model.Cell.Inv route)
    (held : reader ∈ route.readers.live)
    (push : Wake.Step (.foreignPush claimant ticket) wake next) :
    0 < route.readers.count ∧ next.queuedTicket = some ticket ∧ next.ready = true := by
  refine ⟨LeanIn.Model.Cell.Credit.count_pos held, ?_, ?_⟩
  · cases push with
    | foreignPush _ _ _ => rfl
  · cases push with
    | foreignPush _ _ _ => rfl

/-- A release/acquire pair that reads from the same publication orders each
field write before its read: the initialized value is the only outcome. -/
theorem release_acquire_orders_each_field {m : Order.Mode} {field : Nat}
    {initialized : Bool}
    (release : m.release = true) (acquire : m.acquire = true)
    (readsFromSamePublication : m.readsFrom = true)
    (outcome : Order.FieldOutcome m field initialized) :
    initialized = true :=
  outcome.2 (Order.HB.trans
    (Order.HB.one (Order.Edge.writer field))
    (Order.HB.trans
      (Order.HB.one (Order.Edge.cross
        (Or.inl ⟨release, acquire, readsFromSamePublication⟩)))
      (Order.HB.one Order.Edge.reader)))

/-- With the cross-thread edge removed and no other synchronization, the event
graph admits a mixed observation: one field stays at its sentinel while
another is initialized. This is a counterfactual litmus, not an executed
schedule. -/
theorem removing_cross_thread_edge_allows_mixed_fields :
    Order.FieldOutcome ⟨false, true, true, false⟩ 0 true ∧
    Order.FieldOutcome ⟨false, true, true, false⟩ 1 false := by
  refine ⟨⟨rfl, fun _ => rfl⟩, rfl, ?_⟩
  intro hb
  have noEdge : ∀ {x y : Order.Event},
      Order.Edge (⟨false, true, true, false⟩ : Order.Mode) x y →
        Order.onReader x = Order.onReader y := by
    intro x y e
    cases e with
    | writer field => rfl
    | cross sync =>
        rcases sync with ⟨notReleased, _, _⟩ | notSynced
        · exact absurd notReleased (by decide)
        · exact absurd notSynced (by decide)
    | reader => rfl
  have noHB : ∀ {x y : Order.Event},
      Order.HB (⟨false, true, true, false⟩ : Order.Mode) x y →
        Order.onReader x = Order.onReader y := by
    intro x y h
    induction h with
    | one e => exact noEdge e
    | trans _ _ ih1 ih2 => exact ih1.trans ih2
  exact absurd (noHB hb) (by decide)

/-- A concrete resolved wake reached by a winning claim, a foreign push of
ticket 29 and a take; claimant 23 then loses, and that recorded loser's later
foreign enqueue is refused. -/
theorem resolved_loser_witness :
    ∃ resolved : Wake.State,
      Wake.Trace Wake.Step Wake.init
        [.miss, .claim 17, .foreignPush 17 29, .take, .lose 23] resolved ∧
      resolved.phase = .resolved ∧ resolved.resolvedTicket = some 29 ∧
      23 ∈ resolved.losingClaimants ∧
      ∀ t : Wake.State, ¬ Wake.Step (.foreignPush 23 31) resolved t := by
  let resolved : Wake.State :=
    { Wake.init with
        phase := .resolved
        claimedBy := some 17
        resolvedTicket := some 29
        losingClaimants := [23] }
  refine ⟨resolved, ?_, rfl, rfl, by exact List.mem_cons_self, ?_⟩
  · refine Wake.Trace.cons (Wake.Step.miss rfl) ?_
    refine Wake.Trace.cons (Wake.Step.claim rfl) ?_
    refine Wake.Trace.cons
      (Wake.Step.foreignPush rfl rfl (by exact List.not_mem_nil)) ?_
    refine Wake.Trace.cons (Wake.Step.take rfl rfl) ?_
    exact Wake.Trace.cons (Wake.Step.lose rfl (by decide)) (Wake.Trace.nil resolved)
  · intro t st
    cases st with
    | foreignPush claimed _ _ =>
      exact absurd claimed (by decide)

/-- A wake reached by a winning claim and a recorded loss: claimant 23 loses
while the wake is still claimed, so that recorded loser's later foreign
enqueue is refused. -/
theorem losing_claimant_witness :
    ∃ rejected : Wake.State,
      Wake.Trace Wake.Step Wake.init
        [.miss, .claim 17, .lose 23] rejected ∧
      rejected.phase = .claimed ∧ rejected.claimedBy = some 17 ∧
      23 ∈ rejected.losingClaimants ∧
      ∀ t : Wake.State, ¬ Wake.Step (.foreignPush 23 29) rejected t := by
  let rejected : Wake.State :=
    { Wake.init with
        phase := .claimed
        claimedBy := some 17
        losingClaimants := [23] }
  refine ⟨rejected, ?_, rfl, rfl, by exact List.mem_cons_self, ?_⟩
  · refine Wake.Trace.cons (Wake.Step.miss rfl) ?_
    refine Wake.Trace.cons (Wake.Step.claim rfl) ?_
    exact Wake.Trace.cons (Wake.Step.lose rfl (by decide)) (Wake.Trace.nil rejected)
  · intro t st
    cases st with
    | foreignPush _ _ notLost =>
      exact notLost (by exact List.mem_cons_self)

/-- Each field of a release/read-from/acquire publication is initialized: the
event-graph counterpart of the per-field ordering theorem, for every field. -/
theorem release_acquire_field_witness (field : Nat) :
    Order.FieldOutcome ⟨true, true, true, false⟩ field true :=
  ⟨rfl, fun _ => rfl⟩

/-- One composite transition-built witness: a route reader survives socket close
and cell finalization as the exactly one live descriptor credit, and a concrete
foreign push on a claimed, parked wake keeps that credit positive while queueing
the exact ticket and marking the wake ready. -/
theorem routed_foreign_push_live_reader_witness :
    ∃ (route : LeanIn.Model.Cell.State) (wake next : Wake.State),
      LeanIn.Model.Cell.Trace LeanIn.Model.Cell.Step LeanIn.Model.Cell.init
        [.borrow 10, .prepare 20, .publish 10 20 true, .read 10 40 (some 20),
         .close, .endBorrow 10, .finalize] route ∧
      route.readers.count = 1 ∧ 40 ∈ route.readers.live ∧
      Wake.Trace Wake.Step Wake.init [.miss, .claim 7, .park] wake ∧
      Wake.Step (.foreignPush 7 17) wake next ∧
      0 < route.readers.count ∧ next.queuedTicket = some 17 ∧ next.ready = true := by
  obtain ⟨route, cellTrace, _closed, _cellLive, live, countOne⟩ :=
    LeanIn.Model.Cell.reader_outlives_socket_close_and_finalization
  let wake : Wake.State :=
    { Wake.init with phase := .claimed, claimedBy := some 7, parked := true, notified := false }
  let next : Wake.State :=
    { wake with phase := .queued, queuedTicket := some 17, ready := true, notified := wake.parked }
  have wakeTrace : Wake.Trace Wake.Step Wake.init [.miss, .claim 7, .park] wake := by
    refine Wake.Trace.cons (Wake.Step.miss rfl) ?_
    refine Wake.Trace.cons (Wake.Step.claim rfl) ?_
    exact Wake.Trace.cons (Wake.Step.park rfl rfl) (Wake.Trace.nil wake)
  have push : Wake.Step (.foreignPush 7 17) wake next :=
    Wake.Step.foreignPush rfl rfl (by decide)
  have routeInv : LeanIn.Model.Cell.Inv route :=
    LeanIn.Model.Cell.reachable_invariant cellTrace
  have routed : 0 < route.readers.count ∧ next.queuedTicket = some 17 ∧ next.ready = true :=
    routed_foreign_push_keeps_descriptor_credit (ops := []) routeInv live push
  exact ⟨route, wake, next, cellTrace, countOne, live, wakeTrace, push,
    routed.1, routed.2.1, routed.2.2⟩

/-- An owner push appends to the target carrier's owner-only lane, and its next owner take removes the
previous head: the owner lane returns owner-pushed items in owner-push order. -/
theorem owner_push_take_fifo_step {α : Type} {cap : Nat} {m m₁ m₂ : Multi α cap} {i : Nat} {x : α} {lane : List α} (laneAt : m.pinned[i]? = some lane) (pushed : m.pushPinned i x = some m₁) (taken : m₁.takePinned i = some m₂) : m₂.pinned[i]? = some ((lane ++ [x]).drop 1) := by
  obtain ⟨lane', hp, hm₁⟩ := pushPinned_spec pushed
  have hlane : lane' = lane := by
    rw [laneAt] at hp
    exact Option.some.inj hp.symm
  have hlen : i < m.pinned.length := length_of_getElem? laneAt
  have hm₁pinned : m₁.pinned = setAt m.pinned i (lane ++ [x]) := by
    rw [hm₁, hlane]
  have hpinned : m₁.pinned[i]? = some (lane ++ [x]) := by
    rw [hm₁pinned]
    exact getElem?_setAt_self hlen
  obtain ⟨y, rest, hhead, hm₂⟩ := takePinned_spec taken
  have hyrest : y :: rest = lane ++ [x] := by
    rw [hpinned] at hhead
    exact Option.some.inj hhead.symm
  have hrest : (lane ++ [x]).drop 1 = rest := by
    rw [← hyrest]
    rfl
  have hlen₁ : i < m₁.pinned.length := length_of_getElem? hpinned
  have hm₂pinned : m₂.pinned = setAt m₁.pinned i rest := by
    rw [hm₂]
  calc
    m₂.pinned[i]? = (setAt m₁.pinned i rest)[i]? := by rw [hm₂pinned]
    _ = some rest := getElem?_setAt_self hlen₁
    _ = some ((lane ++ [x]).drop 1) := by rw [hrest]

/-- After a producer's submission is appended to that producer's foreign lane, taking that producer's lane
returns the lane's head: a producer's submissions are taken in submission order. -/
theorem Pinned.foreign_push_take_fifo_step {α : Type} {n : Nat} (queues : Pinned.ForeignQueues α n) (producer : Fin n) (item : α) : (Pinned.ForeignQueues.take (Pinned.ForeignQueues.push queues producer item) producer).map Prod.fst = (queues.lanes producer ++ [item]).head? := by
  cases queues with
  | mk lane =>
    cases h : lane producer with
    | nil => simp [Pinned.ForeignQueues.push, Pinned.ForeignQueues.take, h]
    | cons x rest => simp [Pinned.ForeignQueues.push, Pinned.ForeignQueues.take, h]

/-- Producer 1 submits 21, then 22, then 23 through the push transition; taking that producer's lane
returns 21, its earliest submission. -/
example :
    (Pinned.ForeignQueues.take
      (Pinned.ForeignQueues.push
        (Pinned.ForeignQueues.push
          (Pinned.ForeignQueues.push (Pinned.ForeignQueues.empty Nat 2) 1 21) 1 22)
        1 23) 1).map Prod.fst = some 21 := by
  rw [Pinned.foreign_push_take_fifo_step]
  simp [Pinned.ForeignQueues.push, Pinned.ForeignQueues.empty]

/-- A later producer's item can be taken while an earlier different producer's item is still queued: the
foreign order abstraction promises each producer's own order and no global cross-producer oldest-first
order. -/
theorem Pinned.cross_producer_reordering_witness : ∃ (first later : Fin 2), first ≠ later ∧ let taken := Pinned.ForeignQueues.take (Pinned.ForeignQueues.push (Pinned.ForeignQueues.push (Pinned.ForeignQueues.empty Nat 2) first 11) later 22) later; taken.map Prod.fst = some 22 ∧ taken.map (fun result => result.2.lanes first) = some [11] := by
  refine ⟨0, 1, by decide, ?_⟩
  constructor <;> rfl

end LeanIn.Model.Ordering

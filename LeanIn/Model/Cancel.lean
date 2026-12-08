module

public import Std


public section
/-!
# The cancellation model: counted cleanup, receipt ownership, and settlement

The pure protocol behind a cancelled task's counted cleanup work, as one transition machine. It covers
four coupled ledgers:

* the **counted slots** — a finalizer admitted to a counted execution slot raises the task's pending
  count, and the slot's one terminal accounting event lowers it again;
* the **receipt** of each finalizer's outcome, whose states are exactly `absent | unowned |
  ownedOrdinary | ownedCancellation`, moved only by `recordOutcome`, `acceptAtCompletion` and
  `adoptAtClaim`;
* the **cancellation batch** — the claim/adoption transition is distinct from the later
  `takeCleanups` transition that snapshots the eligible open entries, counts them and closes the
  batch gate together, and from the accounting of a late unowned receipt that the batch captures
  without consuming it;
* the **settlement fence** — the pre-settlement withdrawal phase, counted cleanup, the terminal
  observer release, and the one owner-only publication that writes the typed cancellation cell.

## What this file models, and what it does not

Modelled: registration and its close-time rule, admission to a counted slot, the stored pending
counter and the ledger of accepted/accounted finalizer IDs, hook-start and terminal-accounting
counts, the receipt states and their ownership transitions, the cancellation batch's take/close
boundary and its registration-ordered contribution ledger, the phase/observer/cell settlement
order, the owner-only one-shot publication, the cleanup accessor's projection, and reachability as a
finite event trace from `initial`.

Not modelled: the runtime's locks, routes, worker identities or scheduler. The route labels below are
abstract owner identities, not carriers; the model says nothing about which worker runs a
continuation, whether a waiter is resumed on the caller's carrier, or whether the owner loop makes
progress. Those are refinement obligations stated in the item's refinement record, not theorems of
this machine. The model also does not model libuv, the C atomics, or any IO, and it proves no
end-to-end Lean/IO correspondence.

The machine is pure: no runtime, task, IO or FFI module is imported, and a state is reachable only by
executing the transition function from `initial` — never by asserting a record that happens to
satisfy the property under study.
-/

namespace LeanIn

-- The pure model lives under `LeanIn.Model`, matching its file path, so the abstract vocabulary cannot
-- be mistaken for `LeanIn.Task.Cancel`'s implementation namespace.
namespace Model

/-! ## Vocabulary -/

/-- A finalizer's identity. The protocol only compares identities: it never inspects the hook. -/
abbrev FinalizerId := Nat

/-- An abstract route owner. The runtime binds this to a worker lane; here it is only a label. -/
abbrev OwnerId := Nat

/-- The cancellation cleanup batch. This machine has at most one. -/
abbrev BatchId := Nat

/-- A cleanup failure code. -/
abbrev ErrorCode := Nat

/-- A cleanup outcome: success, or a failure carrying a code. -/
inductive Outcome where
  | ok (value : Unit)
  | error (code : ErrorCode)
deriving Repr, DecidableEq

/-- The typed error a settled task cell carries: the caller's cancellation error. -/
abbrev CancelCause := Nat

/-- The one cancellation batch of this machine. -/
abbrev cancellationBatch : BatchId := 0

/-- The receipt state of a finalizer's outcome. Exactly four states: no outcome recorded, an unowned
outcome, an outcome owned by ordinary completion, and an outcome adopted by cancellation. -/
inductive ReceiptState where
  | absent
  | unowned (outcome : Outcome)
  | ownedOrdinary (outcome : Outcome)
  | ownedCancellation (outcome : Outcome)
deriving Repr, DecidableEq

/-- Which path consumed a registered entry. `unclaimed` is still open and eligible for the batch;
`ordinary` was started by the ordinary path and `cancellation` belongs to the cancellation batch. -/
inductive SlotOwner where
  | unclaimed
  | ordinary
  | cancellation
deriving Repr, DecidableEq

/-- The first-wins claim of the task's settlement. -/
inductive Claim where
  | undecided
  | completed
  | cancelled (cause : CancelCause)
deriving Repr, DecidableEq

/-- One registered finalizer. Registration order is the entry list's order. -/
structure Entry where
  id : FinalizerId
  owner : SlotOwner := .unclaimed
deriving Repr, DecidableEq

/-- One published cleanup result: the batch, its owner route, and the terminal aggregate. -/
structure Publication where
  batch : BatchId
  owner : OwnerId
  outcome : Outcome
deriving Repr, DecidableEq

/-- The cancellation machine's state. Every field is finite data, so the machine needs no choice
principle to compute or reason about a trace. -/
structure State where
  /-- Accepted finalizer slots without a terminal accounting event, in acceptance order. -/
  slots : List FinalizerId := []
  /-- Finalizer slots whose single terminal accounting event has happened. -/
  accounted : List FinalizerId := []
  /-- The pending-slot counter carried for the task's cancellation token. -/
  pending : Nat := 0
  /-- Finalizer IDs whose hook was successfully delivered and started. -/
  started : List FinalizerId := []
  /-- Registered finalizers, in registration order. -/
  entries : List Entry := []
  /-- Recorded receipts; absent IDs are not stored. -/
  receipts : List (FinalizerId × ReceiptState) := []
  /-- The first-wins settlement claim. -/
  claim : Claim := .undecided
  /-- Whether the cancellation batch still accepts new eligible entries. -/
  batchOpen : Bool := false
  /-- The one cancellation batch and its captured owner route. -/
  batch : Option (BatchId × OwnerId) := none
  /-- The IDs taken into the cancellation batch by `takeCleanups`. -/
  batchTaken : List FinalizerId := []
  /-- Outcomes captured for IDs at `takeCleanups`; the receipt itself is not consumed. -/
  batchReceipt : List (FinalizerId × Outcome) := []
  /-- Terminal accounting outcomes of counted slots that contribute to the batch. -/
  batchResults : List (FinalizerId × Outcome) := []
  /-- The terminal cleanup publications. At most one on a reachable trace. -/
  published : List Publication := []
  /-- How many `takeCleanups` transitions ran; at most one. -/
  takeCount : Nat := 0
  /-- Outcomes recorded after the cancellation claim and before the batch take. -/
  preTakeRecorded : List (FinalizerId × Outcome) := []
  /-- The IDs whose receipt was absent when the winning cancellation claim observed it. -/
  adoptObservedAbsent : List FinalizerId := []
  /-- The pre-settlement external-work withdrawal phase completed. -/
  phaseDone : Bool := false
  /-- The terminal settlement observers were released. -/
  terminalObserversReleased : Bool := false
  /-- The task cell settled. -/
  settled : Bool := false
  /-- The task cell's value once settled. -/
  cell : Option Outcome := none
  /-- The task's owning route label. -/
  taskOwner : OwnerId := 0
  /-- The route label that initiated the cancellation (possibly foreign/off-owner). -/
  canceller : OwnerId := 0
  /-- Finalizer IDs ever registered in this task. Registration is never undone, so an ID that was
  once admitted can never become fresh again. -/
  registeredIds : List FinalizerId := []
  /-- Finalizer IDs invoked detached after settlement. -/
  detachedInvoked : List FinalizerId := []
deriving Repr, DecidableEq

/-! ## Projections of the state -/

/-- Accepted finalizer slots with no terminal accounting event. Computed from the ledger, never from
`s.pending`. -/
@[expose] def PendingSlots (s : State) : Nat := s.slots.length

/-- `id` was admitted to a counted execution slot. Registration alone is not acceptance. -/
@[expose] def Accepted (s : State) (id : FinalizerId) : Prop := id ∈ s.slots ∨ id ∈ s.accounted

/-- Terminal accounting events recorded for `id`. -/
@[expose] def AccountCount (s : State) (id : FinalizerId) : Nat := s.accounted.count id

/-- Successful hook deliveries recorded for `id`. -/
@[expose] def StartCount (s : State) (id : FinalizerId) : Nat := s.started.count id

/-- `id`'s hook was delivered and started. -/
@[expose] def Started (s : State) (id : FinalizerId) : Prop := id ∈ s.started

/-- Every accepted slot has exactly one terminal accounting event. -/
@[expose] def AllAcceptedAccounted (s : State) : Prop :=
  ∀ id, Accepted s id → AccountCount s id = 1

/-- The current receipt of `id`, `.absent` when the ID has no stored receipt. -/
@[expose] def Receipt (s : State) (id : FinalizerId) : ReceiptState :=
  match s.receipts.find? (fun p => p.1 == id) with
  | some p => p.2
  | none => .absent

/-- Look one outcome up by finalizer identity. -/
@[expose] def lookupOutcome (l : List (FinalizerId × Outcome))
    (id : FinalizerId) : Option Outcome :=
  (l.find? (fun p => p.1 == id)).map (fun p => p.2)

/-- The outcome the cancellation batch captured for `id` at `takeCleanups`. -/
@[expose] def BatchReceipt (s : State) (id : FinalizerId) : Option Outcome :=
  lookupOutcome s.batchReceipt id

/-- The terminal outcome a counted slot contributed to the batch at accounting time. -/
@[expose] def BatchResult (s : State) (id : FinalizerId) : Option Outcome :=
  lookupOutcome s.batchResults id

/-- The batch's contribution for `id`, with exactly one precedence: an adopted
`ownedCancellation` receipt, else a captured `BatchReceipt`, else a counted runner result. An unowned
receipt alone is never a contribution, and neither is an `ownedOrdinary` receipt. -/
@[expose] def Contribution (s : State) (id : FinalizerId) : Option Outcome :=
  match Receipt s id with
  | .ownedCancellation o => some o
  | _ =>
      match BatchReceipt s id with
      | some o => some o
      | none => BatchResult s id

/-- The batch's captured owner route, at the batch it belongs to. -/
@[expose] def BatchOwner (s : State) (batch : BatchId) : Option OwnerId :=
  match s.batch with
  | some (b, o) => if b == batch then some o else none
  | none => none

/-- The cancellation batch's registration-ordered ledger of unique owner contributions. -/
@[expose] def BatchOutcomes (s : State) (batch : BatchId) : List Outcome :=
  if BatchOwner s batch = none then []
  else s.entries.filterMap (fun e => Contribution s e.id)

/-- The first failure in a list of contributions, or `.ok ()` for none. The empty batch aggregates
`.ok ()`. -/
@[expose] def FirstFailureOrOk : List Outcome → Outcome
  | [] => .ok ()
  | .ok _ :: rest => FirstFailureOrOk rest
  | .error e :: _ => .error e

/-- The batch's deterministic aggregate over its contribution ledger. -/
@[expose] def ExpectedBatchResult (s : State) (batch : BatchId) : Outcome :=
  FirstFailureOrOk (BatchOutcomes s batch)

/-- The recorded publication for a batch, if any. -/
@[expose] def PublicationFor (s : State) (batch : BatchId) : Option Publication :=
  s.published.find? (fun p => p.batch == batch)

/-- The outcome recorded by the batch's publication. -/
@[expose] def PublishedOutcome (s : State) (batch : BatchId) : Option Outcome :=
  (PublicationFor s batch).map (fun p => p.outcome)

/-- The owner route recorded by the batch's publication. -/
@[expose] def PublicationOwner (s : State) (batch : BatchId) : Option OwnerId :=
  (PublicationFor s batch).map (fun p => p.owner)

/-- The owner and outcome recorded by the batch's publication. -/
@[expose] def CleanupPublication (s : State) (batch : BatchId) : Option (OwnerId × Outcome) :=
  (PublicationFor s batch).map (fun p => (p.owner, p.outcome))

/-- Publication events recorded for a batch on the executed trace. -/
@[expose] def PublishCount (s : State) (batch : BatchId) : Nat :=
  (s.published.filter (fun p => p.batch == batch)).length

/-- The batch has a recorded publication. -/
@[expose] def Published (s : State) (batch : BatchId) : Prop :=
  ∃ p ∈ s.published, p.batch = batch

/-- The outcome the cleanup accessor would report from the recorded publication. -/
@[expose] def PublishedResult (s : State) : Option Outcome :=
  match s.batch with
  | some (b, _) => (PublicationFor s b).map (fun p => p.outcome)
  | none => none

/-- A computable test for the terminal publication conditions. -/
@[expose] def terminalB (s : State) : Bool :=
  s.phaseDone && (s.pending == 0) && !s.published.isEmpty

/-- No cancellation claim won. Ordinary completion (or no claim at all) is the accessor's `.ok ()`
case. -/
@[expose] def NoCancellationClaim (s : State) : Prop := ¬ ∃ cause, s.claim = .cancelled cause

/-- A cancellation claim won. -/
@[expose] def CancelledClaim (s : State) : Prop := ∃ cause, s.claim = .cancelled cause

/-- A cancelled claim whose task cell is nonempty. This does not require the cell's error to already
match the claim — that is a theorem, not the definition. -/
@[expose] def CancelledSettled (s : State) : Prop := CancelledClaim s ∧ s.cell.isSome

/-- A cancelled claim with a published `.ok ()` cleanup result. -/
@[expose] def CancelledCleanupOk (s : State) : Prop :=
  CancelledClaim s ∧ ∃ batch owner, CleanupPublication s batch = some (owner, .ok ())

/-- The cleanup accessor's terminal condition: the phase is done, no accepted slot is pending, all
accepted slots are accounted, and an owner-published cleanup result exists. Defined without reference
to `CleanupPoll`. -/
@[expose] def CancellationCleanupTerminal (s : State) : Prop :=
  s.phaseDone = true ∧ s.pending = 0 ∧ AllAcceptedAccounted s ∧
    ∃ batch owner outcome, CleanupPublication s batch = some (owner, outcome)

/-- The cleanup accessor's observation. Without a cancellation claim it is `.ok ()`. After a
cancellation claim it is `none` until the terminal conditions hold, and then the published owner
outcome. The definition does not depend on the settlement transition. -/
@[expose] def CleanupPoll (s : State) : Option Outcome :=
  match s.claim with
  | .cancelled _ => if terminalB s then PublishedResult s else none
  | _ => some (.ok ())

/-- The IDs of the still-open, unaccepted entries eligible for the batch take. This predicate is
computed from the pre-state only; it does not mention the post-state taken set. -/
@[expose] def eligibleIds (s : State) : List FinalizerId :=
  (s.entries.filter (fun e =>
    (e.owner == SlotOwner.unclaimed) &&
    !(decide (e.id ∈ s.slots)) &&
    !(decide (e.id ∈ s.accounted)))).map Entry.id

/-- `id` is an eligible open entry for a `takeCleanups` transition from `s`. -/
@[expose] def EligibleAtTake (s : State) (id : FinalizerId) : Prop := id ∈ eligibleIds s

/-- The number of eligible open entries before `takeCleanups`. -/
@[expose] def EligibleCount (s : State) : Nat := (eligibleIds s).length

/-- `id` is an unused finalizer identity: absent from every ledger that records a use, including the
persistent registered set, so a completed or previously admitted identity can never become fresh
again. -/
@[expose] def FreshRegistration (s : State) (id : FinalizerId) : Prop :=
  id ∉ s.entries.map Entry.id ∧ id ∉ s.batchTaken ∧ id ∉ s.slots ∧
    id ∉ s.started ∧ id ∉ s.accounted ∧
    id ∉ s.receipts.map (fun p => p.1) ∧ id ∉ s.batchReceipt.map (fun p => p.1) ∧
    id ∉ s.registeredIds

/-- A cancelled claim whose cancellation batch gate has closed. -/
@[expose] def ClosedCancellation (s : State) : Prop :=
  match s.claim with
  | .cancelled _ => s.batchOpen = false
  | _ => False

instance (s : State) : Decidable (ClosedCancellation s) := by
  unfold ClosedCancellation
  split <;> infer_instance

instance (s : State) (id : FinalizerId) : Decidable (FreshRegistration s id) := by
  unfold FreshRegistration
  infer_instance

/-- `id`'s entry belongs to the cancellation batch. -/
@[expose] def CancellationOwned (s : State) (id : FinalizerId) : Prop :=
  ∃ e ∈ s.entries, e.id = id ∧ e.owner = SlotOwner.cancellation

/-- `id` was newly added to the taken set by the transition from `s` to `s'`. -/
@[expose] def NewlyTaken (s s' : State) (id : FinalizerId) : Prop :=
  id ∈ s'.batchTaken ∧ id ∉ s.batchTaken

/-- The history of a late unowned record: a winning cancellation claim observed this ID's receipt as
absent, the finalizer recorded its outcome before the batch was taken, and the receipt is still
unowned. Acceptance is required: `recordOutcome` records a counted finalizer's outcome, not an
unregistered ID's. -/
@[expose] def LateUnownedRecord (s : State) (id : FinalizerId) (outcome : Outcome) : Prop :=
  CancelledClaim s ∧ id ∈ s.adoptObservedAbsent ∧ (id, outcome) ∈ s.preTakeRecorded ∧
    Receipt s id = .unowned outcome ∧ Accepted s id

/-- A late unowned record that the coming `takeCleanups` transition must capture, with no accounting
and no prior capture. -/
@[expose] def LateReceiptPendingTake (s : State) (id : FinalizerId) (outcome : Outcome) : Prop :=
  LateUnownedRecord s id outcome ∧ AccountCount s id = 0 ∧ BatchReceipt s id = none

/-- The owned-ordinary receipts in registration order. -/
@[expose] def OrdinaryOutcomes (s : State) : List Outcome :=
  s.entries.filterMap (fun e =>
    match Receipt s e.id with
    | .ownedOrdinary o => some o
    | _ => none)

/-- The ordinary completion's cell value: the first owned-ordinary failure, or `.ok ()`. -/
@[expose] def OrdinaryResult (s : State) : Outcome := FirstFailureOrOk (OrdinaryOutcomes s)

/-! ## Transitions -/

/-- The state before anything happened. -/
@[expose] def initial : State := {}

/-- The machine's events. -/
inductive Action where
  /-- Register a finalizer. -/
  | register (id : FinalizerId)
  /-- Start a registered finalizer on the ordinary path: it is accepted to a counted slot and its
  hook is delivered. -/
  | beginOrdinary (id : FinalizerId)
  /-- Admit a finalizer to a counted slot. -/
  | acceptSlot (id : FinalizerId)
  /-- Deliver a cancellation batch's hook for an accepted slot. -/
  | startSlot (id : FinalizerId)
  /-- Account an accepted slot once, with its terminal outcome. -/
  | accountOutcome (id : FinalizerId) (outcome : Outcome)
  /-- Snapshot the eligible open entries, count them and close the batch gate, atomically. -/
  | takeCleanups
  /-- Record a finalizer's outcome as unowned. -/
  | recordOutcome (id : FinalizerId) (outcome : Outcome)
  /-- Claim `.completed` and take unowned receipts into the ordinary result. -/
  | acceptAtCompletion
  /-- Claim `.cancelled` and adopt receipts already unowned at this claim. -/
  | adoptAtClaim (cause : CancelCause)
  /-- Complete the pre-settlement external-work withdrawal phase. -/
  | phaseDone
  /-- Release the terminal settlement observers. -/
  | releaseObservers
  /-- Publish the batch's owner result. The event carries no caller-selected outcome: the result is
  computed from the contribution ledger. -/
  | publish (batch : BatchId) (owner : OwnerId)
  /-- Settle a completed task's cell with its ordinary result. -/
  | settleOrdinary
  /-- An off-owner (foreign/timer) route initiated the cancellation; records its label. -/
  | routeCaller (who : OwnerId)
  /-- Invoke a fresh finalizer detached from the counted cleanup batch after settlement. The runtime
  supplies it outside counted cleanup; the model records only the invocation. -/
  | invokeDetachedFinalizer (id : FinalizerId)
deriving Repr, DecidableEq
/-- Account a slot successfully, using the successful cleanup outcome. -/
@[expose] def Action.accountSlot (id : FinalizerId) : Action :=
  .accountOutcome id (.ok ())

/-- One model transition. Each accepted event is one atomic transaction; a refused event is no
transition at all. -/
@[expose] def Transition (s : State) : Action → Option State
  | .acceptSlot id =>
      if id ∈ s.slots ∨ id ∈ s.started ∨ id ∈ s.accounted then
        none
      else if id ∈ s.entries.map Entry.id ∧ s.settled = false
          ∧ ¬ ClosedCancellation s then
        some { s with slots := s.slots ++ [id], pending := s.pending + 1 }
      else
        none
  | .register id =>
      if FreshRegistration s id then
        match s.claim with
        | .undecided =>
            some { s with
              entries := s.entries ++ [{ id := id, owner := .unclaimed }]
              registeredIds := s.registeredIds ++ [id] }
        | .completed => none
        | .cancelled _ =>
            if s.batchOpen then
              some { s with
                entries := s.entries ++ [{ id := id, owner := .unclaimed }]
                registeredIds := s.registeredIds ++ [id] }
            else if s.settled then
              none
            else
              some { s with
                entries := s.entries ++ [{ id := id, owner := .cancellation }]
                slots := s.slots ++ [id]
                pending := s.pending + 1
                registeredIds := s.registeredIds ++ [id] }
      else
        none
  | .beginOrdinary id =>
      if s.claim = .undecided
          ∧ s.entries.any (fun e => e.id == id && e.owner == .unclaimed)
          ∧ id ∉ s.slots ∧ id ∉ s.accounted then
        some { s with
          entries := s.entries.map (fun e =>
            if e.id == id then { e with owner := .ordinary } else e)
          slots := s.slots ++ [id]
          started := s.started ++ [id]
          pending := s.pending + 1 }
      else
        none
  | .startSlot id =>
      if id ∈ s.slots ∧ id ∉ s.started then
        some { s with started := s.started ++ [id] }
      else
        none
  | .accountOutcome id outcome =>
      if id ∈ s.slots ∧ id ∉ s.accounted then
        let s1 : State := { s with
          slots := s.slots.erase id
          accounted := s.accounted ++ [id]
          pending := s.pending - 1 }
        let hasContribution : Bool :=
          (match Receipt s id with
           | .ownedCancellation _ => true
           | _ => false)
          || (s.batchReceipt.any (fun p => p.1 == id))
          || (s.batchResults.any (fun p => p.1 == id))
        match s.claim with
        | .cancelled _ =>
            if hasContribution then
              some s1
            else
              some { s1 with batchResults := s1.batchResults ++ [(id, outcome)] }
        | _ => some s1
      else
        none
  | .takeCleanups =>
      match s.claim with
      | .cancelled _ =>
          if s.batchOpen then
            let eligible := eligibleIds s
            let captures := s.preTakeRecorded.filter (fun p =>
              (Receipt s p.1 == .unowned p.2) &&
              !(s.batchReceipt.any (fun q => q.1 == p.1)))
            some { s with
              entries := s.entries.map (fun e =>
                if e.id ∈ eligible then { e with owner := .cancellation } else e)
              slots := s.slots ++ eligible
              pending := s.pending + eligible.length
              batchTaken := s.batchTaken ++ eligible
              batchReceipt := s.batchReceipt ++ captures
              batchOpen := false
              takeCount := s.takeCount + 1 }
          else
            none
      | _ => none
  | .recordOutcome id outcome =>
      if Receipt s id = .absent then
        let s1 : State := { s with receipts := (id, .unowned outcome) :: s.receipts }
        match s.claim with
        | .cancelled _ =>
            if s.takeCount = 0 ∧ id ∈ s.adoptObservedAbsent then
              some { s1 with preTakeRecorded := s.preTakeRecorded ++ [(id, outcome)] }
            else
              some s1
        | _ => some s1
      else
        none
  | .acceptAtCompletion =>
      if s.claim = .undecided ∧ s.pending = 0 then
        some { s with
          claim := .completed
          receipts := s.receipts.map (fun p =>
            (p.1, match p.2 with
                  | .unowned o => .ownedOrdinary o
                  | r => r)) }
      else
        none
  | .adoptAtClaim cause =>
      if s.claim = .undecided then
        some { s with
          claim := .cancelled cause
          batchOpen := true
          batch := some (cancellationBatch, s.taskOwner)
          adoptObservedAbsent :=
            (s.entries.filter (fun e => decide (Receipt s e.id = .absent))).map Entry.id
          receipts := s.receipts.map (fun p =>
            (p.1, match p.2 with
                  | .unowned o => .ownedCancellation o
                  | r => r)) }
      else
        none
  | .phaseDone =>
      match s.claim with
      | .cancelled _ =>
          if s.phaseDone then none else some { s with phaseDone := true }
      | _ => none
  | .releaseObservers =>
      match s.claim with
      | .cancelled _ =>
          if s.phaseDone && (s.pending == 0) && !s.terminalObserversReleased then
            some { s with terminalObserversReleased := true }
          else
            none
      | _ => none
  | .publish batch owner =>
      match s.claim with
      | .cancelled cause =>
          if (!s.batchOpen) && s.phaseDone && (s.pending == 0)
              && s.terminalObserversReleased
              && (s.batch == some (batch, owner))
              && (PublicationFor s batch).isNone then
            some { s with
              published := s.published ++
                [{ batch := batch, owner := owner,
                   outcome := ExpectedBatchResult s batch }]
              settled := true
              cell := some (.error cause) }
          else
            none
      | _ => none
  | .settleOrdinary =>
      match s.claim with
      | .completed =>
          if (s.pending == 0) && s.cell.isNone then
            some { s with cell := some (OrdinaryResult s), settled := true }
          else
            none
      | _ => none
  | .routeCaller who =>
      some { s with canceller := who }
  | .invokeDetachedFinalizer id =>
      if s.settled = true ∧ FreshRegistration s id then
        some { s with
          registeredIds := s.registeredIds ++ [id]
          detachedInvoked := s.detachedInvoked ++ [id] }
      else
        none

/-- Run a finite event trace from a state through the transition function. A trace is the model's
execution: each event is one transition, and a refused event stops the trace. -/
@[expose] def run (s : State) : List Action → Option State
  | [] => some s
  | a :: rest => (Transition s a).bind fun s' => run s' rest

/-- States the machine can actually produce: a finite event trace from `initial`. -/
inductive Reachable : State → Prop where
  | init : Reachable initial
  | step {s s' : State} (a : Action) : Reachable s → Transition s a = some s' → Reachable s'


/-! ## Pending-slot conservation -/

/-- **Pending conservation.** On every state the machine can reach, the stored pending counter equals
the number of accepted slots without terminal accounting. -/
theorem pending_conservation (s : State) (h : Reachable s) : s.pending = PendingSlots s := by
  have lengthErase : ∀ (l : List FinalizerId) (a : FinalizerId), a ∈ l →
      (l.erase a).length = l.length - 1 := by
    intro l a hl
    induction l with
    | nil => cases hl
    | cons b rest ihLen =>
      simp only [List.erase]
      split
      · simp
      · rename_i hb
        have hne : a ≠ b := by
          intro hab
          have : (b == a) = true := beq_iff_eq.mpr hab.symm
          rw [this] at hb
          exact Bool.noConfusion hb
        have hmem : a ∈ rest := by
          cases hl with
          | head => exact absurd rfl hne
          | tail _ h' => exact h'
        have hrec := ihLen hmem
        have hpos : 0 < rest.length := List.length_pos_of_mem hmem
        simp only [List.length_cons]
        omega
  have stepLemma : ∀ {s s' : State} {a : Action}, Transition s a = some s' →
      s.pending = s.slots.length → s'.pending = s'.slots.length := by
    intro s s' a htrans hp
    cases a with
    | acceptSlot id =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | register id =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | beginOrdinary id =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | startSlot id =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | accountOutcome id outcome =>
      simp only [Transition] at htrans
      by_cases hslice : id ∈ s.slots ∧ id ∉ s.accounted
      · rw [if_pos hslice] at htrans
        obtain ⟨hid, -⟩ := hslice
        split at htrans
        all_goals try split at htrans
        all_goals try split at htrans
        all_goals
          (simp only [Option.some.injEq] at htrans
           subst htrans
           change s.pending - 1 = (s.slots.erase id).length
           rw [lengthErase s.slots id hid]
           omega)
      · rw [if_neg hslice] at htrans
        cases htrans
    | takeCleanups =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | recordOutcome id outcome =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | acceptAtCompletion =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | adoptAtClaim cause =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | phaseDone =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | releaseObservers =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | publish batch owner =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | settleOrdinary =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | routeCaller who =>
      simp only [Transition] at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
    | invokeDetachedFinalizer id =>
      simp only [Transition] at htrans
      split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals try split at htrans
      all_goals
        first
        | (simp only [Option.some.injEq] at htrans
           subst htrans
           try simp only [List.length_append, List.length_singleton] at *
           omega)
        | (cases htrans)
        | (cases htrans)
  induction h with
  | init => rfl
  | step a hreach htrans ih =>
      exact stepLemma htrans ih

/-- internal: reachability is preserved by one more successful run suffix. -/
theorem reachable_of_run (s : State) (actions : List Action) (s' : State)
    (h : Reachable s) (hrun : run s actions = some s') : Reachable s' := by
  induction actions generalizing s with
  | nil =>
    simp [run] at hrun
    cases hrun
    exact h
  | cons action rest ih =>
    cases htransition : Transition s action with
    | none => simp [run, htransition] at hrun
    | some middle =>
      have hrun' : run middle rest = some s' := by
        simpa [run, htransition] using hrun
      exact ih middle (Reachable.step action h htransition) hrun'

/-- The witness trace registers a finalizer, admits it to a counted slot, then accounts it. -/
@[expose] def witnessTrace : List Action :=
  [.register 0, .acceptSlot 0, .accountSlot 0]

/-- **The invariant is not vacuous.** A nonempty trace from `initial` registers one finalizer,
admits it to one counted slot and then accounts it exactly once, returning both count projections
to zero. -/
theorem pending_conservation_witness :
    ∃ s₁ s₂ : State,
      run initial [.register 0, .acceptSlot 0] = some s₁ ∧
      run initial witnessTrace = some s₂ ∧
      Reachable s₁ ∧ Reachable s₂ ∧
      s₁.pending = 1 ∧ PendingSlots s₁ = 1 ∧ Accepted s₁ 0 ∧
      AccountCount s₂ 0 = 1 ∧ s₂.pending = 0 ∧ PendingSlots s₂ = 0 := by
  let s₁ := (run initial [.register 0, .acceptSlot 0]).getD initial
  let s₂ := (run initial witnessTrace).getD initial
  have h₁ : run initial [.register 0, .acceptSlot 0] = some s₁ := by
    dsimp only [s₁]
    decide
  have h₂ : run initial witnessTrace = some s₂ := by
    dsimp only [s₂, witnessTrace]
    decide
  refine ⟨s₁, s₂, h₁, h₂,
    reachable_of_run initial [.register 0, .acceptSlot 0] s₁ Reachable.init h₁,
    reachable_of_run initial witnessTrace s₂ Reachable.init h₂, ?_, ?_, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [s₁, s₂, Accepted, PendingSlots, AccountCount]
    decide

/-- The pre-guard acceptance trace is refused: admission requires a currently registered entry. -/
theorem accept_slot_before_registration_rejected :
    run initial [.acceptSlot 0] = none := by
  decide

/-- **Detached invocation after settlement.** A fresh finalizer invoked detached is recorded and
leaves the task's pending count, cell and projected cleanup result unchanged. -/
theorem detached_finalizer_preserves_task
    (s s' : State) (id : FinalizerId) (h : Reachable s) :
    s.settled = true →
    FreshRegistration s id →
    Transition s (.invokeDetachedFinalizer id) = some s' →
      id ∈ s'.detachedInvoked ∧
        s'.pending = s.pending ∧
        s'.cell = s.cell ∧
        CleanupPoll s' = CleanupPoll s := by
  intro hsettled hfresh htrans
  simp only [Transition] at htrans
  by_cases hg : s.settled = true ∧ FreshRegistration s id
  · rw [if_pos hg] at htrans
    simp only [Option.some.injEq] at htrans
    subst htrans
    have hid : id ∈ s.detachedInvoked ++ [id] :=
      List.mem_append_right _ (List.mem_singleton_self _)
    exact ⟨hid, rfl, rfl, rfl⟩
  · rw [if_neg hg] at htrans
    cases htrans

/-- **Detached invocation is reachable after settlement.** The empty-batch cancellation trace
settles the task, then a fresh finalizer is invoked detached. -/
theorem detached_finalizer_after_settlement_witness :
    ∃ s s' : State,
      run initial
        [.adoptAtClaim 0, .takeCleanups, .phaseDone, .releaseObservers,
         .publish 0 0] = some s ∧
      Reachable s ∧ s.settled = true ∧ FreshRegistration s 1 ∧
      run s [.invokeDetachedFinalizer 1] = some s' ∧
      1 ∈ s'.detachedInvoked ∧
      s'.pending = s.pending ∧ s'.cell = s.cell ∧
      CleanupPoll s' = CleanupPoll s := by
  let s := (run initial
    [.adoptAtClaim 0, .takeCleanups, .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  let s' := (run s [.invokeDetachedFinalizer 1]).getD initial
  have hrun : run initial
      [.adoptAtClaim 0, .takeCleanups, .phaseDone, .releaseObservers,
       .publish 0 0] = some s := by
    dsimp only [s]
    decide
  have hreach : Reachable s :=
    reachable_of_run initial _ s Reachable.init hrun
  have hsettled : s.settled = true := by
    dsimp only [s]
    decide
  have hfresh : FreshRegistration s 1 := by
    dsimp only [s]
    decide
  have hrun' : run s [.invokeDetachedFinalizer 1] = some s' := by
    dsimp only [s']
    decide
  refine ⟨s, s', hrun, hreach, hsettled, hfresh, hrun', ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [s, s']
    decide

/-- T1 control: `.acceptSlot` without a registered entry is refused by the live-registration
guard. -/
theorem t1_accept_slot_without_registration_rejected :
    run initial [.acceptSlot 5] = none := by
  decide

/-- T2 control: the duplicate-account suffix is unreachable because its prefix is refused at the
live-registration guard. -/
theorem t2_duplicate_account_suffix_unreachable :
    run initial
      [.acceptSlot 5, .startSlot 5, .adoptAtClaim 0, .takeCleanups,
       .accountOutcome 5 (.ok ()), .accountOutcome 5 (.ok ()),
       .phaseDone, .releaseObservers, .publish 0 0] = none := by
  decide

/-- T2 positive prefix: the first accounting of a registered, accepted slot succeeds and the second
is refused by the `id ∉ accounted` guard. -/
theorem t2_account_outcome_second_rejected :
    run initial
      [.register 5, .acceptSlot 5, .accountOutcome 5 (.ok ()),
       .accountOutcome 5 (.ok ())] = none :=
  by decide

/-- T2 control positive prefix: the first accounting of that registered, accepted slot succeeds. -/
theorem t2_account_outcome_first_accepted :
    (run initial
      [.register 5, .acceptSlot 5, .accountOutcome 5 (.ok ())]).isSome = true := by
  decide

/-- T3 control: `.acceptSlot` after settlement is refused by the settled-state guard. -/
theorem t3_accept_slot_after_settlement_rejected :
    Transition ((run initial
      [.adoptAtClaim 0, .takeCleanups, .phaseDone, .releaseObservers, .publish 0 0]).getD initial)
      (.acceptSlot 5) = none := by
  decide

/-- T4 control: the alias event is refused at the live-registration guard, so the later duplicate
registration of that ID is unreachable. -/
theorem t4_alias_prefix_unreachable :
    run initial [.acceptSlot 5, .startSlot 5, .adoptAtClaim 0, .takeCleanups] = none := by
  decide
/-- Recording an outcome turns an absent receipt into exactly that unowned outcome, and only an
absent receipt can be recorded. -/
theorem receipt_recording_is_unowned
    (s s' : State) (id : FinalizerId) (outcome : Outcome) (h : Reachable s) :
    Transition s (.recordOutcome id outcome) = some s' →
      Receipt s id = .absent ∧ Receipt s' id = .unowned outcome := by
  intro htrans
  simp only [Transition] at htrans
  split at htrans
  · repeat (split at htrans)
    all_goals
      simp only [Option.some.injEq] at htrans
      subst htrans
      constructor
      · assumption
      · simp [Receipt]
  · cases htrans

/-- A publication is stamped with the batch's captured owner and records exactly one publication
event for that batch. -/
theorem publish_requires_owner
    (s s' : State) (batch : BatchId) (owner : OwnerId) (h : Reachable s) :
    Transition s (.publish batch owner) = some s' →
      BatchOwner s batch = some owner ∧
        PublishCount s' batch = PublishCount s batch + 1 := by
  intro htrans
  simp only [Transition] at htrans
  split at htrans
  · split at htrans
    · have hg : (!s.batchOpen && s.phaseDone && (s.pending == 0) && s.terminalObserversReleased &&
          (s.batch == some (batch, owner)) && (PublicationFor s batch).isNone) = true := by assumption
      have hb : (s.batch == some (batch, owner)) = true :=
        (Bool.and_eq_true_iff.mp (Bool.and_eq_true_iff.mp hg).1).2
      have hbatch : s.batch = some (batch, owner) := beq_iff_eq.mp hb
      simp only [Option.some.injEq] at htrans
      subst htrans
      constructor
      · simp [BatchOwner, hbatch, beq_iff_eq]
      · simp [PublishCount, List.filter_append, beq_iff_eq]
    · cases htrans
  · cases htrans


/-- Without a cancellation claim the cleanup accessor reports `.ok ()` immediately. -/
theorem ordinary_poll_is_ok (s : State) (h : Reachable s) :
    NoCancellationClaim s → CleanupPoll s = some (.ok ()) := by
  intro hno
  cases hclaim : s.claim with
  | undecided => rw [CleanupPoll, hclaim]
  | completed => rw [CleanupPoll, hclaim]
  | cancelled cause => exact absurd ⟨cause, hclaim⟩ hno

/-- A registration after the batch closed admits a fresh ID as cancellation-owned and counted before
dispatch while unsettled, and is refused after settlement; it never starts outside registration. -/
theorem close_registration_no_gap
    (s : State) (id : FinalizerId) (h : Reachable s)
    (hCancelled : ∃ cause, s.claim = .cancelled cause)
    (hClosed : s.batchOpen = false) (hFresh : FreshRegistration s id) :
    (s.settled = true →
      Transition s (.register id) = none) ∧
    (s.settled = false →
      ∃ s', Transition s (.register id) = some s' ∧
        Accepted s' id ∧ CancellationOwned s' id ∧
        s'.pending = s.pending + 1 ∧ ¬ Started s' id) := by
  obtain ⟨cause, hclaim⟩ := hCancelled
  constructor
  · intro hsettled
    simp [Transition, hFresh, hclaim, hClosed, hsettled]
  · intro hsettled
    refine ⟨{ s with
      entries := s.entries ++ [{ id := id, owner := .cancellation }]
      slots := s.slots ++ [id]
      pending := s.pending + 1
      registeredIds := s.registeredIds ++ [id] }, ?_, ?_, ?_, ?_, ?_⟩
    · simp [Transition, hFresh, hclaim, hClosed, hsettled]
    · simp [Accepted]
    · refine ⟨{ id := id, owner := .cancellation }, ?_, rfl, rfl⟩
      simp
    · rfl
    · intro hs
      exact hFresh.2.2.2.1 hs

/-- internal: split a one-step transition into its guards and outcomes. -/
macro "transition_cases " loc:Lean.Parser.Tactic.locationHyp : tactic =>
  `(tactic| (simp only [Transition] at $loc; all_goals (try split at $loc); all_goals (try split at $loc); all_goals (try split at $loc); all_goals (try split at $loc); all_goals (try split at $loc); all_goals (try split at $loc)))

/-- internal: the accounting ledger never records a second event for one identity. -/
theorem accounted_step (s s' : State) (a : Action)
    (htrans : Transition s a = some s')
    (ih : ∀ id, AccountCount s id ≤ 1) :
    ∀ id, AccountCount s' id ≤ 1 := by
  have hframe : s'.accounted = s.accounted ∨
      ∃ fid, s'.accounted = s.accounted ++ [fid] ∧ fid ∉ s.accounted := by
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;> simp_all [List.mem_cons]))
  intro x
  rcases hframe with h | ⟨fid, h, hnot⟩
  · simpa [AccountCount, h] using ih x
  · rw [AccountCount, h, List.count_append]
    by_cases hx : x = fid
    · subst hx
      have hz : s.accounted.count x = 0 := List.count_eq_zero.mpr hnot
      simp [hz]
    · have hz : ([fid] : List FinalizerId).count x = 0 := by
        simp [List.count_eq_zero, hx]
      simp only [hz, Nat.add_zero]
      simpa [AccountCount] using ih x

/-- internal: mapping the receipt state of a receipt ledger commutes with the ledger lookup. -/
theorem receipt_lookup_map (l : List (FinalizerId × ReceiptState))
    (f : ReceiptState → ReceiptState) (id : FinalizerId) :
    (match (l.map (fun p => (p.1, f p.2))).find? (fun p => p.1 == id) with
     | some p => p.2
     | none => .absent) =
    (match l.find? (fun p => p.1 == id) with
     | some p => f p.2
     | none => .absent) := by
  rw [List.find?_map]
  have hcomp : ((fun p : FinalizerId × ReceiptState => p.1 == id) ∘
      (fun p : FinalizerId × ReceiptState => (p.1, f p.2))) =
      (fun p : FinalizerId × ReceiptState => p.1 == id) := by
    funext p; rfl
  rw [hcomp]
  cases h : l.find? (fun p => p.1 == id) with
  | none => rfl
  | some p => rfl

/-- internal: the receipt lookup after a pointwise state map, in ledger form. -/
theorem Receipt_map (s : State) (f : ReceiptState → ReceiptState) (id : FinalizerId) :
    Receipt { s with receipts := s.receipts.map (fun p => (p.1, f p.2)) } id =
      (match s.receipts.find? (fun p => p.1 == id) with
       | some p => f p.2
       | none => .absent) := by
  unfold Receipt
  exact receipt_lookup_map s.receipts f id

/-- internal: a non-absent receipt comes from a concrete ledger entry. -/
theorem find_of_Receipt_ne_absent (s : State) (id : FinalizerId) (r : ReceiptState)
    (h : Receipt s id = r) (hr : r ≠ .absent) :
    ∃ p, s.receipts.find? (fun p => p.1 == id) = some p ∧ p.2 = r := by
  unfold Receipt at h
  cases hf : s.receipts.find? (fun p => p.1 == id) with
  | none =>
    simp only [hf] at h
    exact absurd h.symm hr
  | some p =>
    rw [hf] at h
    exact ⟨p, rfl, h⟩

/-- internal: a ledger whose every entry with a given key carries one value looks that value up. -/
theorem lookupOutcome_eq_some_of_forall (l : List (FinalizerId × Outcome))
    (id : FinalizerId) (o : Outcome)
    (hmem : (id, o) ∈ l)
    (hall : ∀ o', (id, o') ∈ l → o' = o) :
    lookupOutcome l id = some o := by
  unfold lookupOutcome
  cases h : l.find? (fun p => p.1 == id) with
  | none =>
    have hn := (List.find?_eq_none.mp h) (id, o) hmem
    simp at hn
  | some p =>
    obtain ⟨a, b⟩ := p
    have hp : ((fun p : FinalizerId × Outcome => p.1 == id) (a, b)) = true :=
      List.find?_some (p := fun p : FinalizerId × Outcome => p.1 == id) h
    have hmem' : (a, b) ∈ l := List.mem_of_find?_eq_some h
    simp only [Prod.fst] at hp
    have ha : a = id := beq_iff_eq.mp hp
    have hb : b = o := hall b (by rw [← ha]; exact hmem')
    simp [ha, hb]

/-- internal: the ordinary-completion receipt transfer. -/
def toOwnedOrdinary : ReceiptState → ReceiptState
  | .unowned o => .ownedOrdinary o
  | r => r

/-- internal: the cancellation-adoption receipt transfer. -/
def toOwnedCancellation : ReceiptState → ReceiptState
  | .unowned o => .ownedCancellation o
  | r => r

/-- `acceptAtCompletion` claims ordinary completion and transfers exactly the unowned receipts to
ordinary ownership, leaving already-owned receipts unchanged. -/
theorem receipt_claim_ownership (s s' : State) (h : Reachable s) :
    Transition s .acceptAtCompletion = some s' →
      s'.claim = .completed ∧
        (∀ id outcome, Receipt s id = .unowned outcome →
          Receipt s' id = .ownedOrdinary outcome) ∧
        (∀ id outcome, Receipt s id = .ownedOrdinary outcome →
          Receipt s' id = .ownedOrdinary outcome) ∧
        (∀ id outcome, Receipt s id = .ownedCancellation outcome →
          Receipt s' id = .ownedCancellation outcome) := by
  intro htrans
  simp only [Transition] at htrans
  split at htrans
  · simp only [Option.some.injEq] at htrans
    subst htrans
    refine ⟨rfl, ?_, ?_, ?_⟩
    · intro id outcome hrec
      obtain ⟨p, hfind, hp2⟩ :=
        find_of_Receipt_ne_absent s id (.unowned outcome) hrec (by simp)
      change Receipt ({ s with receipts := s.receipts.map (fun p => (p.1, toOwnedOrdinary p.2)) }) id = .ownedOrdinary outcome
      rw [Receipt_map, hfind]
      simp [toOwnedOrdinary, hp2]
    · intro id outcome hrec
      obtain ⟨p, hfind, hp2⟩ :=
        find_of_Receipt_ne_absent s id (.ownedOrdinary outcome) hrec (by simp)
      change Receipt ({ s with receipts := s.receipts.map (fun p => (p.1, toOwnedOrdinary p.2)) }) id = .ownedOrdinary outcome
      rw [Receipt_map, hfind]
      simp [toOwnedOrdinary, hp2]
    · intro id outcome hrec
      obtain ⟨p, hfind, hp2⟩ :=
        find_of_Receipt_ne_absent s id (.ownedCancellation outcome) hrec (by simp)
      change Receipt ({ s with receipts := s.receipts.map (fun p => (p.1, toOwnedOrdinary p.2)) }) id = .ownedCancellation outcome
      rw [Receipt_map, hfind]
      simp [toOwnedOrdinary, hp2]
  · cases htrans

/-- `adoptAtClaim` claims cancellation and transfers exactly the unowned receipts to cancellation
ownership, leaving already-owned receipts unchanged. -/
theorem receipt_cancel_adoption (s s' : State) (cause : CancelCause) (h : Reachable s) :
    Transition s (.adoptAtClaim cause) = some s' →
      s'.claim = .cancelled cause ∧
        (∀ id outcome, Receipt s id = .unowned outcome →
          Receipt s' id = .ownedCancellation outcome) ∧
        (∀ id outcome, Receipt s id = .ownedOrdinary outcome →
          Receipt s' id = .ownedOrdinary outcome) ∧
        (∀ id outcome, Receipt s id = .ownedCancellation outcome →
          Receipt s' id = .ownedCancellation outcome) := by
  intro htrans
  simp only [Transition] at htrans
  split at htrans
  · simp only [Option.some.injEq] at htrans
    subst htrans
    refine ⟨rfl, ?_, ?_, ?_⟩
    · intro id outcome hrec
      obtain ⟨p, hfind, hp2⟩ :=
        find_of_Receipt_ne_absent s id (.unowned outcome) hrec (by simp)
      change Receipt ({ s with receipts := s.receipts.map (fun p => (p.1, toOwnedCancellation p.2)) }) id = .ownedCancellation outcome
      rw [Receipt_map, hfind]
      simp [toOwnedCancellation, hp2]
    · intro id outcome hrec
      obtain ⟨p, hfind, hp2⟩ :=
        find_of_Receipt_ne_absent s id (.ownedOrdinary outcome) hrec (by simp)
      change Receipt ({ s with receipts := s.receipts.map (fun p => (p.1, toOwnedCancellation p.2)) }) id = .ownedOrdinary outcome
      rw [Receipt_map, hfind]
      simp [toOwnedCancellation, hp2]
    · intro id outcome hrec
      obtain ⟨p, hfind, hp2⟩ :=
        find_of_Receipt_ne_absent s id (.ownedCancellation outcome) hrec (by simp)
      change Receipt ({ s with receipts := s.receipts.map (fun p => (p.1, toOwnedCancellation p.2)) }) id = .ownedCancellation outcome
      rw [Receipt_map, hfind]
      simp [toOwnedCancellation, hp2]
  · cases htrans

/-- A publication is stamped with its batch's captured owner and records exactly the deterministic
owner result. -/
theorem publication_reports_exact_owner_outcome
    (s s' : State) (batch : BatchId) (owner : OwnerId) (h : Reachable s) :
    Transition s (.publish batch owner) = some s' →
      BatchOwner s batch = some owner ∧
        PublishedOutcome s' batch = some (ExpectedBatchResult s batch) ∧
        CleanupPublication s' batch = some (owner, ExpectedBatchResult s batch) := by
  intro htrans
  simp only [Transition] at htrans
  split at htrans
  · split at htrans
    · rename_i hg
      simp only [Bool.and_eq_true] at hg
      obtain ⟨⟨⟨⟨⟨hopen, hphase⟩, hpending⟩, hobs⟩, hbatch⟩, hpub⟩ := hg
      have hbeq : s.batch = some (batch, owner) := beq_iff_eq.mp hbatch
      have hnone : s.published.find? (fun p => p.batch == batch) = none := by
        simpa [PublicationFor] using hpub
      simp only [Option.some.injEq] at htrans
      subst htrans
      refine ⟨?_, ?_, ?_⟩
      · simp [BatchOwner, hbeq]
      · unfold PublishedOutcome PublicationFor
        rw [List.find?_append, hnone]
        simp
      · unfold CleanupPublication PublicationFor
        rw [List.find?_append, hnone]
        simp
    · cases htrans
  · cases htrans

/-- Persistent registration identities survive every transition: a finalizer ID once recorded is
never dropped. -/
theorem registered_ids_persist (s s' : State) (action : Action) :
    Transition s action = some s' →
      ∀ id, id ∈ s.registeredIds → id ∈ s'.registeredIds := by
  intro htrans id hid
  have hframe : s'.registeredIds = s.registeredIds ∨
      ∃ fid, s'.registeredIds = s.registeredIds ++ [fid] := by
    cases action <;>
      (transition_cases htrans
       all_goals (cases htrans <;> simp_all))
  rcases hframe with h | ⟨fid, h⟩
  · rw [h]; exact hid
  · rw [h]; exact List.mem_append_left _ hid

/-- internal: erasing a different identity preserves membership. -/
theorem mem_erase_of_ne_clean {α : Type} [DecidableEq α] {a b : α} {l : List α}
    (h : a ∈ l) (hne : a ≠ b) : a ∈ l.erase b := by
  induction l with
  | nil => cases h
  | cons x xs ih =>
    by_cases hxb : x = b
    · subst hxb
      simp only [List.erase_cons_head]
      simp only [List.mem_cons] at h
      rcases h with rfl | h
      · exact absurd rfl hne
      · exact h
    · rw [List.erase_cons_tail (by simpa using hxb)]
      simp only [List.mem_cons] at h ⊢
      rcases h with rfl | h
      · exact Or.inl rfl
      · exact Or.inr (ih h)

/-- internal: the settled-state and cell facts every reachable state carries. -/
structure CoreInv (s : State) : Prop where
  accounted_le_one : ∀ id, AccountCount s id ≤ 1
  started_subset : ∀ id, id ∈ s.started → id ∈ s.slots ∨ id ∈ s.accounted
  started_nodup : s.started.Nodup
  settled_pending : s.settled = true → s.pending = 0
  settled_claim : s.settled = true → s.claim ≠ .undecided
  settled_closed : s.settled = true → ∀ c, s.claim = .cancelled c → s.batchOpen = false
  cell_settled : s.cell.isSome → s.settled = true
  cell_phase : s.cell.isSome → s.phaseDone = true ∨ s.claim = .completed
  cell_observers : s.cell.isSome → s.terminalObserversReleased = true ∨ s.claim = .completed
  cell_shape : s.cell.isSome →
    (∃ c, s.claim = .cancelled c ∧ s.cell = some (.error c)) ∨ s.claim = .completed
  batch_open_empty : s.batchOpen = true → s.batchTaken = [] ∧ s.takeCount = 0
  undecided_untaken : s.claim = .undecided → s.batchTaken = [] ∧ s.takeCount = 0
  cancelled_open_or_taken : ∀ c, s.claim = .cancelled c → s.batchOpen = true ∨ s.takeCount ≥ 1
  take_at_most_one : s.takeCount ≤ 1
  batch_receipt_empty_before_take : s.takeCount = 0 → s.batchReceipt = []
  published_settled : ∀ p ∈ s.published, s.settled = true

theorem core_step (s s' : State) (a : Action)
    (hreach : Reachable s) (htrans : Transition s a = some s')
    (core : CoreInv s) : CoreInv s' := by
  have hpc := pending_conservation s hreach
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact accounted_step _ _ _ htrans core.accounted_le_one
  · intro id hid
    cases a with
    | acceptSlot fid =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots ++ [fid] := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      rcases core.started_subset id hid with h | h
      · exact Or.inl (List.mem_append_left _ h)
      · exact Or.inr h
    | beginOrdinary fid =>
      have hst : s'.started = s.started ++ [fid] := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots ++ [fid] := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      rcases List.mem_append.mp hid with hold | hnew
      · rcases core.started_subset id hold with h | h
        · exact Or.inl (List.mem_append_left _ h)
        · exact Or.inr h
      · exact Or.inl (List.mem_append_right _ hnew)
    | startSlot fid =>
      have hst : s'.started = s.started ++ [fid] := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hguard : fid ∈ s.slots := by
        transition_cases htrans
        all_goals (cases htrans <;> simp_all)
      rw [hst] at hid
      rw [hsl, hac]
      rcases List.mem_append.mp hid with hold | hnew
      · rcases core.started_subset id hold with h | h
        · exact Or.inl h
        · exact Or.inr h
      · have hidf : id = fid := by simpa using hnew
        subst hidf
        exact Or.inl hguard
    | accountOutcome fid oc =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots.erase fid := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted ++ [fid] := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      rcases core.started_subset id hid with h | h
      · by_cases hidf : id = fid
        · subst hidf
          exact Or.inr (List.mem_append_right _ (List.mem_singleton_self _))
        · exact Or.inl (mem_erase_of_ne_clean h hidf)
      · exact Or.inr (List.mem_append_left _ h)
    | takeCleanups =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots ++ eligibleIds s := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      rcases core.started_subset id hid with h | h
      · exact Or.inl (List.mem_append_left _ h)
      · exact Or.inr h
    | register fid =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots ∨ s'.slots = s.slots ++ [fid] := by
        transition_cases htrans
        all_goals (cases htrans <;> first | exact Or.inl rfl | exact Or.inr rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rcases core.started_subset id hid with h | h
      · rcases hsl with hsl | hsl
        · rw [hsl, hac]
          exact Or.inl h
        · rw [hsl, hac]
          exact Or.inl (List.mem_append_left _ h)
      · rw [hac]
        exact Or.inr h
    | recordOutcome fid oc =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | acceptAtCompletion =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | adoptAtClaim cause =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | phaseDone =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | releaseObservers =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | publish batch owner =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | settleOrdinary =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | routeCaller who =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
    | invokeDetachedFinalizer fid =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hsl : s'.slots = s.slots := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hac : s'.accounted = s.accounted := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst] at hid
      rw [hsl, hac]
      exact core.started_subset id hid
  · cases a with
    | beginOrdinary fid =>
      have hst : s'.started = s.started ++ [fid] := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hnot : fid ∉ s.started := by
        intro hs
        rcases core.started_subset fid hs with h | h
        · have hguard : fid ∉ s.slots := by
            transition_cases htrans
            all_goals (cases htrans <;> simp_all)
          exact hguard h
        · have hguard : fid ∉ s.accounted := by
            transition_cases htrans
            all_goals (cases htrans <;> simp_all)
          exact hguard h
      rw [hst, List.nodup_append]
      refine ⟨core.started_nodup, by simp, ?_⟩
      intro x hx y hy hxy
      simp only [List.mem_singleton] at hy
      subst hy
      subst hxy
      exact hnot hx
    | startSlot fid =>
      have hst : s'.started = s.started ++ [fid] := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      have hguard : fid ∉ s.started := by
        transition_cases htrans
        all_goals (cases htrans <;> simp_all)
      rw [hst, List.nodup_append]
      refine ⟨core.started_nodup, by simp, ?_⟩
      intro x hx y hy hxy
      simp only [List.mem_singleton] at hy
      subst hy
      subst hxy
      exact hguard hx
    | register fid =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | acceptSlot fid =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | accountOutcome fid oc =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | takeCleanups =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | recordOutcome fid oc =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | acceptAtCompletion =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | adoptAtClaim cause =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | phaseDone =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | releaseObservers =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | publish batch owner =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | settleOrdinary =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | routeCaller who =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
    | invokeDetachedFinalizer fid =>
      have hst : s'.started = s.started := by transition_cases htrans; all_goals (cases htrans <;> rfl)
      rw [hst]
      exact core.started_nodup
  · intro hs
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.settled_pending, CoreInv.settled_claim,
             CoreInv.settled_closed, PendingSlots]))
  · intro hs hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.settled_claim, CoreInv.settled_closed]))
  · intro hs c hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.settled_closed, CoreInv.settled_claim]))
  · intro hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.cell_settled, CoreInv.settled_claim]))
  · intro hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           (first
            | (have hcs : s.cell.isSome := by simpa using hc
               rcases core.cell_phase hcs with h | h
               · simp_all
               · simp_all)
            | (simp_all [CoreInv.cell_settled, CoreInv.settled_claim, CoreInv.cell_phase]))))
  · intro hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           (first
            | (have hcs : s.cell.isSome := by simpa using hc
               rcases core.cell_observers hcs with h | h
               · simp_all
               · simp_all)
            | (simp_all [CoreInv.cell_settled, CoreInv.settled_claim, CoreInv.cell_observers]))))
  · intro hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           (first
            | (exact Or.inl ⟨_, by assumption, by assumption⟩)
            | (exact Or.inr (by assumption))
            | (have hcs : s.cell.isSome := by simpa using hc
               exact core.cell_shape hcs)
            | (simp_all [CoreInv.cell_settled, CoreInv.settled_claim, CoreInv.cell_shape]))))
  · intro ho
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.batch_open_empty, CoreInv.undecided_untaken]))
  · intro hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.undecided_untaken, CoreInv.batch_open_empty]))
  · intro c hc
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           (first
            | (exact core.cancelled_open_or_taken _ (by assumption))
            | (exact Or.inl rfl)
            | (exact Or.inr (by omega))
            | (simp_all [CoreInv.batch_open_empty, CoreInv.take_at_most_one]))))
  · cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.take_at_most_one, CoreInv.batch_open_empty]))
  · intro hz
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           simp_all [CoreInv.batch_receipt_empty_before_take]))
  · intro p hp
    cases a <;>
      (transition_cases htrans
       all_goals
         (cases htrans <;>
           (first
            | (exact core.published_settled _ hp)
            | (simp_all [CoreInv.published_settled, List.mem_append]))))

theorem core_inv (s : State) (h : Reachable s) : CoreInv s := by
  induction h with
  | init =>
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
      simp [initial, AccountCount]
  | step a hreach htrans ih => exact core_step _ _ _ hreach htrans ih

/-- An accepted slot starts at most once and is terminally accounted at most once; once the
cancellation cell has settled, it is accounted exactly once. -/
theorem accepted_slot_accounting (s : State) (h : Reachable s) :
    ∀ id, Accepted s id →
      StartCount s id ≤ 1 ∧ AccountCount s id ≤ 1 ∧
        (CancelledSettled s → AccountCount s id = 1) := by
  intro id hacc
  refine ⟨?_, (core_inv s h).accounted_le_one id, ?_⟩
  · simpa [StartCount] using
      (List.nodup_iff_count.mp (core_inv s h).started_nodup) id
  · intro hcs
    have hsettled : s.settled = true := (core_inv s h).cell_settled hcs.2
    have hpending : s.pending = 0 := (core_inv s h).settled_pending hsettled
    have hpc : s.pending = PendingSlots s := pending_conservation s h
    have hslots : s.slots = [] := by
      apply List.eq_nil_of_length_eq_zero
      have : s.slots.length = 0 := by simpa [PendingSlots, hpc] using hpending
      exact this
    have hmem : id ∈ s.accounted := by
      rcases hacc with hm | hm
      · simp [hslots] at hm
      · exact hm
    have hpos : 0 < AccountCount s id := by
      unfold AccountCount
      exact Nat.pos_of_ne_zero (fun hz => (List.count_eq_zero.mp hz) hmem)
    have hle := (core_inv s h).accounted_le_one id
    omega

/-- `takeCleanups` snapshots every eligible open entry, counts it, and closes the batch gate in one
transition; the snapshot is exactly the set of newly taken and accepted identities. -/
theorem take_cleanups_captures_counts_and_closes
    (s s' : State) (h : Reachable s) :
    Transition s .takeCleanups = some s' →
      s.batchOpen = true ∧ s'.batchOpen = false ∧
        (∀ id, EligibleAtTake s id ↔ (NewlyTaken s s' id ∧ Accepted s' id)) ∧
        s'.pending = s.pending + EligibleCount s := by
  intro htrans
  have hopen : s.batchOpen = true := by
    transition_cases htrans
    all_goals (cases htrans <;> simp_all)
  have hslots : s'.slots = s.slots ++ eligibleIds s := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have hpending : s'.pending = s.pending + (eligibleIds s).length := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have hbatchTaken : s'.batchTaken = s.batchTaken ++ eligibleIds s := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have hclosed : s'.batchOpen = false := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have hempty := (core_inv s h).batch_open_empty hopen
  refine ⟨hopen, hclosed, ?_, ?_⟩
  · intro id
    constructor
    · intro helig
      have hnot : id ∉ s.batchTaken := by
        rw [hempty.1]
        simp
      refine ⟨?_, ?_⟩
      · unfold NewlyTaken
        rw [hbatchTaken]
        exact ⟨List.mem_append_right _ helig, hnot⟩
      · unfold Accepted
        rw [hslots]
        exact Or.inl (List.mem_append_right _ helig)
    · rintro ⟨hnew, -⟩
      unfold NewlyTaken at hnew
      rw [hbatchTaken] at hnew
      exact (List.mem_append.mp hnew.1).resolve_left hnew.2
  · rw [hpending]
    rfl

/-- The `takeCleanups` snapshot captures a late unowned receipt recorded before the take without
consuming it, counts its slot and leaves the receipt unowned and unaccounted. -/
theorem take_cleanups_captures_late_receipt
    (s s' : State) (id : FinalizerId) (outcome : Outcome)
    (h : Reachable s) :
    LateReceiptPendingTake s id outcome →
    Transition s .takeCleanups = some s' →
      BatchReceipt s' id = some outcome ∧
        Receipt s' id = .unowned outcome ∧ Accepted s' id ∧
        AccountCount s' id = 0 := by
  intro hlate htrans
  obtain ⟨hlate', hacc0, hbrnone⟩ := hlate
  obtain ⟨hclaim, hadopt, hpre, hrec, hacc⟩ := hlate'
  have hbreceipt_post : s'.batchReceipt = s.batchReceipt ++
      (s.preTakeRecorded.filter (fun p =>
        (Receipt s p.1 == .unowned p.2) &&
        !(s.batchReceipt.any (fun q => q.1 == p.1)))) := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have hreceipts : s'.receipts = s.receipts := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have hslots : s'.slots = s.slots ++ eligibleIds s := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have haccounted : s'.accounted = s.accounted := by
    transition_cases htrans
    all_goals (cases htrans <;> rfl)
  have hfind : s.batchReceipt.find? (fun p => p.1 == id) = none := by
    cases hf : s.batchReceipt.find? (fun p => p.1 == id) with
    | none => rfl
    | some p => simp [BatchReceipt, lookupOutcome, hf] at hbrnone
  have hany : s.batchReceipt.any (fun q => q.1 == id) = false := by
    rw [List.any_eq_false]
    intro q hq hpred
    exact (List.find?_eq_none.mp hfind) q hq hpred
  have hmem : (id, outcome) ∈ s.preTakeRecorded.filter (fun p =>
      (Receipt s p.1 == .unowned p.2) &&
      !(s.batchReceipt.any (fun q => q.1 == p.1))) := by
    rw [List.mem_filter]
    refine ⟨hpre, ?_⟩
    rw [hany]
    simp [hrec]
  refine ⟨?_, ?_, ?_, ?_⟩
  · unfold BatchReceipt
    rw [hbreceipt_post]
    apply lookupOutcome_eq_some_of_forall
    · exact List.mem_append_right _ hmem
    · intro o' ho'
      rcases List.mem_append.mp ho' with hold | hcap
      · exact absurd hold (by
          intro hc
          exact (List.find?_eq_none.mp hfind) (id, o') hc (by simp))
      · have hcond := (List.mem_filter.mp hcap).2
        have hrecv : Receipt s id = .unowned o' :=
          beq_iff_eq.mp (Bool.and_eq_true_iff.mp hcond).1
        rw [hrec] at hrecv
        exact (ReceiptState.unowned.inj hrecv).symm
  · unfold Receipt at hrec ⊢
    rw [hreceipts]
    exact hrec
  · rcases hacc with hm | hm
    · exact Or.inl (by rw [hslots]; exact List.mem_append_left _ hm)
    · exact Or.inr (by rw [haccounted]; exact hm)
  · simpa [AccountCount, haccounted] using hacc0

/-- internal: every recorded pre-take outcome belongs to a cancellation claim and is still the
unowned receipt. -/
theorem pre_take_inv (s : State) (h : Reachable s) :
    ∀ p ∈ s.preTakeRecorded, CancelledClaim s ∧ Receipt s p.1 = .unowned p.2 := by
  have step : ∀ {s s' : State} {a : Action}, Transition s a = some s' →
      (∀ p ∈ s.preTakeRecorded, CancelledClaim s ∧ Receipt s p.1 = .unowned p.2) →
      (∀ p ∈ s'.preTakeRecorded, CancelledClaim s' ∧ Receipt s' p.1 = .unowned p.2) := by
    intro s s' a htrans ih p hp
    cases a with
    | recordOutcome fid o =>
      have hpre : s'.preTakeRecorded = s.preTakeRecorded ∨
          (s'.preTakeRecorded = s.preTakeRecorded ++ [(fid, o)] ∧ CancelledClaim s) := by
        transition_cases htrans
        all_goals (cases htrans <;> first
          | exact Or.inl rfl
          | (exact Or.inr ⟨rfl, ⟨_, by assumption⟩⟩))
      have hrecs : s'.receipts = (fid, .unowned o) :: s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      have hclaim : s'.claim = s.claim := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      have habsent : Receipt s fid = .absent := by
        simp only [Transition] at htrans
        split at htrans
        · rename_i hg
          exact hg
        · cases htrans
      rcases hpre with hpre | ⟨hpre, hcancel⟩
      · rw [hpre] at hp
        rcases ih p hp with ⟨hcancel, hrec⟩
        refine ⟨?_, ?_⟩
        · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
        · have hne : p.1 ≠ fid := by
            intro hEq
            rw [hEq] at hrec
            rw [hrec] at habsent
            cases habsent
          unfold Receipt
          rw [hrecs]
          have hb : (fid == p.1) = false :=
            beq_eq_false_iff_ne.mpr (fun hh => hne hh.symm)
          simp only [List.find?_cons, hb]
          simpa only [Receipt] using hrec
      · rw [hpre] at hp
        rcases List.mem_append.mp hp with hold | hnew
        · rcases ih p hold with ⟨hcancel, hrec⟩
          refine ⟨?_, ?_⟩
          · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
          · have hne : p.1 ≠ fid := by
              intro hEq
              rw [hEq] at hrec
              rw [hrec] at habsent
              cases habsent
            unfold Receipt
            rw [hrecs]
            have hb : (fid == p.1) = false :=
              beq_eq_false_iff_ne.mpr (fun hh => hne hh.symm)
            simp only [List.find?_cons, hb]
            simpa only [Receipt] using hrec
        · have hnew' : p = (fid, o) := by simpa using hnew
          subst hnew'
          refine ⟨?_, ?_⟩
          · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
          · unfold Receipt
            rw [hrecs, List.find?_cons]
            have hself : (fid == fid) = true := beq_iff_eq.mpr rfl
            rw [hself]
    | acceptAtCompletion =>
      have hpre : s'.preTakeRecorded = s.preTakeRecorded := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, _⟩
      obtain ⟨c, hc⟩ := hcancel
      have hund : s.claim = .undecided := by
        simp only [Transition] at htrans
        split at htrans
        · rename_i hg
          exact hg.1
        · cases htrans
      rw [hc] at hund
      cases hund
    | adoptAtClaim cause =>
      have hpre : s'.preTakeRecorded = s.preTakeRecorded := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, _⟩
      obtain ⟨c, hc⟩ := hcancel
      have hund : s.claim = .undecided := by
        simp only [Transition] at htrans
        split at htrans
        · rename_i hg
          exact hg
        · cases htrans
      rw [hc] at hund
      cases hund
    | register fid =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | beginOrdinary fid =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | acceptSlot fid =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | startSlot fid =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | accountOutcome fid oc =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | takeCleanups =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | phaseDone =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | releaseObservers =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | publish batch owner =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | settleOrdinary =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | routeCaller who =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
    | invokeDetachedFinalizer fid =>
      have hf : s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.claim = s.claim ∧ s'.receipts = s.receipts := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨hpre, hclaim, hrecs⟩
      rw [hpre] at hp
      rcases ih p hp with ⟨hcancel, hrec⟩
      refine ⟨?_, ?_⟩
      · obtain ⟨c, hc⟩ := hcancel; exact ⟨c, by rw [hclaim]; exact hc⟩
      · unfold Receipt at hrec ⊢
        rw [hrecs]
        exact hrec
  induction h with
  | init => intro p hp; simp [initial] at hp
  | step a hreach htrans ih => exact step htrans ih

/-- internal: after the batch is taken, every recorded pre-take outcome is the batch receipt. -/
theorem pre_take_captured_inv (s : State) (h : Reachable s) :
    s.takeCount ≥ 1 → ∀ p ∈ s.preTakeRecorded, BatchReceipt s p.1 = some p.2 := by
  have step : ∀ {s s' : State} {a : Action}, Reachable s → Transition s a = some s' →
      (s.takeCount ≥ 1 → ∀ p ∈ s.preTakeRecorded, BatchReceipt s p.1 = some p.2) →
      (s'.takeCount ≥ 1 → ∀ p ∈ s'.preTakeRecorded, BatchReceipt s' p.1 = some p.2) := by
    intro s s' a hreach htrans ih ht p hp
    cases a with
    | takeCleanups =>
      have hopen : s.batchOpen = true := by
        transition_cases htrans
        all_goals (cases htrans <;> simp_all)
      have hsource : s.takeCount = 0 := ((core_inv s hreach).batch_open_empty hopen).2
      have hpre_eq : s'.preTakeRecorded = s.preTakeRecorded := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpre_eq] at hp
      have hbr0 : s.batchReceipt = [] :=
        (core_inv s hreach).batch_receipt_empty_before_take hsource
      have hpre := pre_take_inv s hreach p hp
      have hany : s.batchReceipt.any (fun q => q.1 == p.1) = false := by
        rw [hbr0]
        simp
      have hmem : p ∈ s.preTakeRecorded.filter (fun q =>
          (Receipt s q.1 == .unowned q.2) &&
          !(s.batchReceipt.any (fun r => r.1 == q.1))) := by
        rw [List.mem_filter]
        refine ⟨hp, ?_⟩
        rw [hany]
        simp [hpre.2]
      have hpost : s'.batchReceipt = s.batchReceipt ++
          (s.preTakeRecorded.filter (fun q =>
            (Receipt s q.1 == .unowned q.2) &&
            !(s.batchReceipt.any (fun r => r.1 == q.1)))) := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hbr0] at hmem
      unfold BatchReceipt
      rw [hpost, hbr0]
      simp only [List.nil_append] at hmem ⊢
      apply lookupOutcome_eq_some_of_forall
      · exact hmem
      · intro o' ho'
        have hcond := (List.mem_filter.mp ho').2
        have hrecv : Receipt s p.1 = .unowned o' :=
          beq_iff_eq.mp (Bool.and_eq_true_iff.mp hcond).1
        rw [hpre.2] at hrecv
        exact (ReceiptState.unowned.inj hrecv).symm
    | recordOutcome fid o =>
      have htc : s'.takeCount = s.takeCount := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      have hsrc : s.takeCount ≥ 1 := by
        rw [htc] at ht
        exact ht
      have hpre : s'.preTakeRecorded = s.preTakeRecorded := by
        transition_cases htrans
        all_goals (cases htrans <;> first | rfl | simp_all)
      have hbr : s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih hsrc p hp
    | register fid =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | beginOrdinary fid =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | acceptSlot fid =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | startSlot fid =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | accountOutcome fid oc =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | acceptAtCompletion =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | adoptAtClaim cause =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | phaseDone =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | releaseObservers =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | publish batch owner =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | settleOrdinary =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | routeCaller who =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
    | invokeDetachedFinalizer fid =>
      have hf : s'.takeCount = s.takeCount ∧ s'.preTakeRecorded = s.preTakeRecorded ∧
          s'.batchReceipt = s.batchReceipt := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl⟩)
      rcases hf with ⟨htc, hpre, hbr⟩
      rw [htc] at ht
      rw [hpre] at hp
      unfold BatchReceipt
      rw [hbr]
      exact ih ht p hp
  induction h with
  | init => intro ht; simp [initial] at ht
  | step a hreach htrans ih => exact step hreach htrans ih

/-- A late unowned receipt recorded before the take is captured by the batch and, once the
cancellation reaches its terminal publication, is counted exactly once while staying unowned. -/
theorem late_receipt_terminal_accounted_once
    (s : State) (id : FinalizerId) (outcome : Outcome)
    (h : Reachable s) :
    LateUnownedRecord s id outcome →
    CancellationCleanupTerminal s →
      BatchReceipt s id = some outcome ∧
        AccountCount s id = 1 ∧ Receipt s id = .unowned outcome := by
  intro hlate hterm
  obtain ⟨hclaim, hadopt, hpre, hrec, hacc⟩ := hlate
  obtain ⟨hphase, hpending, hall, hpub⟩ := hterm
  have htake : s.takeCount ≥ 1 := by
    obtain ⟨batch, owner, outc, hcpub⟩ := hpub
    have hpubmem : ∃ p ∈ s.published, True := by
      unfold CleanupPublication PublicationFor at hcpub
      cases hf : s.published.find? (fun p => p.batch == batch) with
      | none => simp [hf] at hcpub
      | some p => exact ⟨p, List.mem_of_find?_eq_some hf, trivial⟩
    obtain ⟨p, hp, -⟩ := hpubmem
    have hs : s.settled = true := (core_inv s h).published_settled p hp
    obtain ⟨c, hc⟩ := hclaim
    have hclosed : s.batchOpen = false := (core_inv s h).settled_closed hs c hc
    rcases (core_inv s h).cancelled_open_or_taken c hc with ho | ht
    · rw [hclosed] at ho
      cases ho
    · exact ht
  refine ⟨?_, hall id hacc, hrec⟩
  simpa using pre_take_captured_inv s h htake (id, outcome) hpre

/-- A settled cancellation has completed its withdrawal phase, has no pending slot and has
accounted every accepted slot. -/
theorem cancelled_settlement_waits (s : State) (h : Reachable s) :
    CancelledSettled s →
      s.phaseDone = true ∧ s.pending = 0 ∧ AllAcceptedAccounted s := by
  intro hcs
  obtain ⟨hclaim, hcell⟩ := hcs
  have hsettled : s.settled = true := (core_inv s h).cell_settled hcell
  have hpending : s.pending = 0 := (core_inv s h).settled_pending hsettled
  have hphase : s.phaseDone = true := by
    rcases (core_inv s h).cell_phase hcell with hp | hc
    · exact hp
    · obtain ⟨c, hc'⟩ := hclaim
      rw [hc'] at hc
      cases hc
  refine ⟨hphase, hpending, ?_⟩
  intro id hacc
  have hpc : s.pending = PendingSlots s := pending_conservation s h
  have hslots : s.slots = [] := by
    apply List.eq_nil_of_length_eq_zero
    have : s.slots.length = 0 := by simpa [PendingSlots, hpc] using hpending
    exact this
  have hmem : id ∈ s.accounted := by
    rcases hacc with hm | hm
    · simp [hslots] at hm
    · exact hm
  have hpos : 0 < AccountCount s id := by
    unfold AccountCount
    exact Nat.pos_of_ne_zero (fun hz => (List.count_eq_zero.mp hz) hmem)
  have hle := (core_inv s h).accounted_le_one id
  omega

/-- internal: any reachable state with a recorded publication has completed its withdrawal
phase. -/
theorem published_phase (s : State) (h : Reachable s) :
    (∃ p ∈ s.published, True) → s.phaseDone = true := by
  have step : ∀ {s s' : State} {a : Action}, Transition s a = some s' →
      ((∃ p ∈ s.published, True) → s.phaseDone = true) →
      ((∃ p ∈ s'.published, True) → s'.phaseDone = true) := by
    intro s s' a htrans ih hp
    cases a with
    | publish batch owner =>
      have hphase : s.phaseDone = true := by
        simp only [Transition] at htrans
        split at htrans
        · split at htrans
          · rename_i hg
            simp only [Bool.and_eq_true] at hg
            obtain ⟨⟨⟨⟨⟨hopen, hphase⟩, hpending⟩, hobs⟩, hbatch⟩, hpub⟩ := hg
            exact hphase
          · cases htrans
        · cases htrans
      have hpost : s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpost]
      exact hphase
    | phaseDone =>
      have hpost : s'.phaseDone = true := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      exact hpost
    | register fid =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | beginOrdinary fid =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | acceptSlot fid =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | startSlot fid =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | accountOutcome fid oc =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | takeCleanups =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | recordOutcome fid oc =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | acceptAtCompletion =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | adoptAtClaim cause =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | releaseObservers =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | settleOrdinary =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | routeCaller who =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
    | invokeDetachedFinalizer fid =>
      have hf : s'.published = s.published ∧ s'.phaseDone = s.phaseDone := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      rcases hf with ⟨hpub, hphase⟩
      rcases hp with ⟨p, hp, _⟩
      rw [hpub] at hp
      rw [hphase]
      exact ih ⟨p, hp, trivial⟩
  induction h with
  | init => intro hp; simp [initial] at hp
  | step a hreach htrans ih => exact step htrans ih

/-- A cancelled claim whose cleanup publication is `.ok ()` is already at the terminal settlement
conditions. -/
theorem cancelled_ok_is_terminal (s : State) (h : Reachable s) :
    CancelledCleanupOk s →
      s.phaseDone = true ∧ s.pending = 0 ∧ AllAcceptedAccounted s := by
  intro hok
  obtain ⟨hclaim, batch, owner, hcpub⟩ := hok
  have hpubmem : ∃ p ∈ s.published, True := by
    unfold CleanupPublication PublicationFor at hcpub
    cases hf : s.published.find? (fun p => p.batch == batch) with
    | none => simp [hf] at hcpub
    | some p => exact ⟨p, List.mem_of_find?_eq_some hf, trivial⟩
  have hphase : s.phaseDone = true := published_phase s h hpubmem
  obtain ⟨p, hp, -⟩ := hpubmem
  have hsettled : s.settled = true := (core_inv s h).published_settled p hp
  have hpending : s.pending = 0 := (core_inv s h).settled_pending hsettled
  refine ⟨hphase, hpending, ?_⟩
  intro id hacc
  have hpc : s.pending = PendingSlots s := pending_conservation s h
  have hslots : s.slots = [] := by
    apply List.eq_nil_of_length_eq_zero
    have : s.slots.length = 0 := by simpa [PendingSlots, hpc] using hpending
    exact this
  have hmem : id ∈ s.accounted := by
    rcases hacc with hm | hm
    · simp [hslots] at hm
    · exact hm
  have hpos : 0 < AccountCount s id := by
    unfold AccountCount
    exact Nat.pos_of_ne_zero (fun hz => (List.count_eq_zero.mp hz) hmem)
  have hle := (core_inv s h).accounted_le_one id
  omega

/-- Before the terminal settlement conditions hold, a cancelled claim's cleanup accessor parks
without a provisional result. -/
theorem cancelled_poll_parks_before_terminal (s : State) (h : Reachable s) :
    (∃ cause, s.claim = .cancelled cause) →
      ¬ CancellationCleanupTerminal s → CleanupPoll s = none := by
  intro hclaim hnot
  obtain ⟨c, hc⟩ := hclaim
  unfold CleanupPoll
  rw [hc]
  by_cases htb : terminalB s
  · exfalso
    apply hnot
    simp only [terminalB, Bool.and_eq_true, beq_iff_eq] at htb
    obtain ⟨⟨hphase, hpending⟩, hempty⟩ := htb
    have hall : AllAcceptedAccounted s := by
      intro id hacc
      have hpc : s.pending = PendingSlots s := pending_conservation s h
      have hslots : s.slots = [] := by
        apply List.eq_nil_of_length_eq_zero
        have : s.slots.length = 0 := by simpa [PendingSlots, hpc] using hpending
        exact this
      have hmem : id ∈ s.accounted := by
        rcases hacc with hm | hm
        · simp [hslots] at hm
        · exact hm
      have hpos : 0 < AccountCount s id := by
        unfold AccountCount
        exact Nat.pos_of_ne_zero (fun hz => (List.count_eq_zero.mp hz) hmem)
      have hle := (core_inv s h).accounted_le_one id
      omega
    have hne : s.published ≠ [] := by
      intro hnil
      rw [hnil] at hempty
      simp at hempty
    obtain ⟨p, hp⟩ := List.exists_mem_of_ne_nil s.published hne
    refine ⟨hphase, hpending, hall, ?_⟩
    cases hf : s.published.find? (fun q => q.batch == p.batch) with
    | none =>
      have := List.find?_eq_none.mp hf p hp
      simp at this
    | some q =>
      exact ⟨p.batch, q.owner, q.outcome, by
        unfold CleanupPublication PublicationFor
        rw [hf]
        rfl⟩
  · have hfalse : terminalB s = false := by simpa using htb
    simp [hfalse]

/-- internal: the batch aggregate depends only on the captured owner, the entry order, and each
entry's contribution. -/
theorem ExpectedBatchResult_congr (s s' : State) (batch : BatchId)
    (hbatch : BatchOwner s' batch = BatchOwner s batch)
    (hentries : s'.entries = s.entries)
    (hcontrib : ∀ id, Contribution s' id = Contribution s id) :
    ExpectedBatchResult s' batch = ExpectedBatchResult s batch := by
  have hout : BatchOutcomes s' batch = BatchOutcomes s batch := by
    unfold BatchOutcomes
    simp [hbatch, hentries, hcontrib]
  unfold ExpectedBatchResult
  rw [hout]

/-- internal: the batch aggregate is unchanged by a transition that leaves the captured owner, the
entry order, the receipts and both batch ledgers untouched. -/
theorem ExpectedBatchResult_frame (s s' : State) (batch : BatchId)
    (he : s'.entries = s.entries) (hr : s'.receipts = s.receipts)
    (hbr : s'.batchReceipt = s.batchReceipt) (hbs : s'.batchResults = s.batchResults)
    (hb : s'.batch = s.batch) :
    ExpectedBatchResult s' batch = ExpectedBatchResult s batch := by
  apply ExpectedBatchResult_congr
  · unfold BatchOwner
    rw [hb]
  · exact he
  · intro id
    simp [Contribution, Receipt, BatchReceipt, BatchResult, hr, hbr, hbs]

/-- internal: recording an absent receipt as unowned leaves the batch aggregate unchanged. -/
theorem expected_record_unowned (s : State) (id : FinalizerId) (o : Outcome)
    (habsent : Receipt s id = .absent) (batch : BatchId)
    (preTake : List (FinalizerId × Outcome)) :
    ExpectedBatchResult { s with receipts := (id, .unowned o) :: s.receipts,
                                  preTakeRecorded := preTake } batch
      = ExpectedBatchResult s batch := by
  apply ExpectedBatchResult_congr
  · rfl
  · rfl
  · intro x
    unfold Contribution
    by_cases hx : x = id
    · rw [hx]
      have hself : Receipt { s with receipts := (id, .unowned o) :: s.receipts,
                                      preTakeRecorded := preTake } id = .unowned o := by
        simp [Receipt]
      simp [hself, habsent, BatchReceipt, BatchResult]
    · have hother : Receipt { s with receipts := (id, .unowned o) :: s.receipts,
                                       preTakeRecorded := preTake } x = Receipt s x := by
        simp [Receipt, beq_iff_eq, Ne.symm hx]
      simp [hother, BatchReceipt, BatchResult]

/-- internal: every recorded publication carries the result the batch contributes at that
publication's own batch. -/
theorem published_expected_inv (s : State) (h : Reachable s) :
    ∀ p ∈ s.published, p.outcome = ExpectedBatchResult s p.batch := by
  have step : ∀ {s s' : State} {a : Action}, Transition s a = some s' →
      Reachable s →
      (∀ p ∈ s.published, p.outcome = ExpectedBatchResult s p.batch) →
      ∀ p ∈ s'.published, p.outcome = ExpectedBatchResult s' p.batch := by
    intro s s' a htrans hreach ih p hp
    have facts : ∀ q, q ∈ s.published →
        s.settled = true ∧ s.pending = 0 ∧ s.slots = [] := by
      intro q hq
      have hs : s.settled = true := (core_inv s hreach).published_settled q hq
      have hp0 : s.pending = 0 := (core_inv s hreach).settled_pending hs
      refine ⟨hs, hp0, ?_⟩
      apply List.eq_nil_of_length_eq_zero
      have hpc := pending_conservation s hreach
      have hlen : s.slots.length = 0 := by simpa [PendingSlots, hpc] using hp0
      exact hlen
    cases a with
    | publish batch owner =>
      have hpub' : s'.published =
          s.published ++ [{ batch := batch, owner := owner,
                            outcome := ExpectedBatchResult s batch }] := by
        simp only [Transition] at htrans
        split at htrans
        · split at htrans
          · simp only [Option.some.injEq] at htrans
            subst htrans
            rfl
          · cases htrans
        · cases htrans
      have hstab : ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        intro b
        simp only [Transition] at htrans
        split at htrans
        · split at htrans
          · simp only [Option.some.injEq] at htrans
            subst htrans
            apply ExpectedBatchResult_frame
            all_goals rfl
          · cases htrans
        · cases htrans
      rw [hpub'] at hp
      rcases List.mem_append.mp hp with hp | hp
      · rw [hstab]
        exact ih p hp
      · simp only [List.mem_singleton] at hp
        subst hp
        exact (hstab batch).symm
    | recordOutcome fid oc =>
      have hframe : s'.published = s.published ∧
          ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        simp only [Transition] at htrans
        split at htrans
        · rename_i habsent
          repeat (split at htrans)
          all_goals
            simp only [Option.some.injEq] at htrans
            subst htrans
            refine ⟨rfl, ?_⟩
            intro b
            exact expected_record_unowned s fid oc habsent b _
        · cases htrans
      obtain ⟨hpub, hstab⟩ := hframe
      rw [hpub] at hp
      rw [hstab]
      exact ih p hp
    | register fid =>
      have hpub : s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpub] at hp
      obtain ⟨hsettled, -, -⟩ := facts p hp
      have hstab : ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        intro b
        cases hclaim : s.claim with
        | undecided => exact absurd hclaim ((core_inv s hreach).settled_claim hsettled)
        | completed =>
            have hnone : Transition s (.register fid) = none := by
              simp only [Transition, hclaim]
              split <;> rfl
            rw [hnone] at htrans
            cases htrans
        | cancelled c =>
            have hclosed := (core_inv s hreach).settled_closed hsettled c hclaim
            have hnone : Transition s (.register fid) = none := by
              simp only [Transition, hclaim, hclosed, hsettled]
              split <;> rfl
            rw [hnone] at htrans
            cases htrans
      rw [hstab]
      exact ih p hp
    | beginOrdinary fid =>
      have hpub : s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpub] at hp
      obtain ⟨hsettled, -, -⟩ := facts p hp
      have hstab : ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        intro b
        cases hclaim : s.claim with
        | undecided => exact absurd hclaim ((core_inv s hreach).settled_claim hsettled)
        | completed =>
            have hnone : Transition s (.beginOrdinary fid) = none := by
              simp [Transition, hclaim]
            rw [hnone] at htrans
            cases htrans
        | cancelled c =>
            have hnone : Transition s (.beginOrdinary fid) = none := by
              simp [Transition, hclaim]
            rw [hnone] at htrans
            cases htrans
      rw [hstab]
      exact ih p hp
    | accountOutcome fid oc =>
      have hpub : s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpub] at hp
      obtain ⟨-, -, hslots⟩ := facts p hp
      have hstab : ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        intro b
        have hnone : Transition s (.accountOutcome fid oc) = none := by
          simp [Transition, hslots]
        rw [hnone] at htrans
        cases htrans
      rw [hstab]
      exact ih p hp
    | takeCleanups =>
      have hpub : s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpub] at hp
      obtain ⟨hsettled, -, -⟩ := facts p hp
      have hstab : ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        intro b
        cases hclaim : s.claim with
        | undecided => exact absurd hclaim ((core_inv s hreach).settled_claim hsettled)
        | completed =>
            have hnone : Transition s .takeCleanups = none := by
              simp [Transition, hclaim]
            rw [hnone] at htrans
            cases htrans
        | cancelled c =>
            have hclosed := (core_inv s hreach).settled_closed hsettled c hclaim
            have hnone : Transition s .takeCleanups = none := by
              simp [Transition, hclaim, hclosed]
            rw [hnone] at htrans
            cases htrans
      rw [hstab]
      exact ih p hp
    | acceptAtCompletion =>
      have hpub : s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpub] at hp
      obtain ⟨hsettled, -, -⟩ := facts p hp
      have hstab : ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        intro b
        cases hclaim : s.claim with
        | undecided => exact absurd hclaim ((core_inv s hreach).settled_claim hsettled)
        | completed =>
            have hnone : Transition s .acceptAtCompletion = none := by
              simp [Transition, hclaim]
            rw [hnone] at htrans
            cases htrans
        | cancelled c =>
            have hnone : Transition s .acceptAtCompletion = none := by
              simp [Transition, hclaim]
            rw [hnone] at htrans
            cases htrans
      rw [hstab]
      exact ih p hp
    | adoptAtClaim cause =>
      have hpub : s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpub] at hp
      obtain ⟨hsettled, -, -⟩ := facts p hp
      have hstab : ∀ b, ExpectedBatchResult s' b = ExpectedBatchResult s b := by
        intro b
        cases hclaim : s.claim with
        | undecided => exact absurd hclaim ((core_inv s hreach).settled_claim hsettled)
        | completed =>
            have hnone : Transition s (.adoptAtClaim cause) = none := by
              simp [Transition, hclaim]
            rw [hnone] at htrans
            cases htrans
        | cancelled c =>
            have hnone : Transition s (.adoptAtClaim cause) = none := by
              simp [Transition, hclaim]
            rw [hnone] at htrans
            cases htrans
      rw [hstab]
      exact ih p hp
    | acceptSlot fid =>
      have hf : s'.published = s.published ∧ s'.entries = s.entries ∧
          s'.receipts = s.receipts ∧ s'.batchReceipt = s.batchReceipt ∧
          s'.batchResults = s.batchResults ∧ s'.batch = s.batch := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)
      obtain ⟨hpub, he, hr, hbr, hbs, hb⟩ := hf
      rw [hpub] at hp
      rw [ExpectedBatchResult_frame s s' p.batch he hr hbr hbs hb]
      exact ih p hp
    | startSlot fid =>
      have hf : s'.published = s.published ∧ s'.entries = s.entries ∧
          s'.receipts = s.receipts ∧ s'.batchReceipt = s.batchReceipt ∧
          s'.batchResults = s.batchResults ∧ s'.batch = s.batch := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)
      obtain ⟨hpub, he, hr, hbr, hbs, hb⟩ := hf
      rw [hpub] at hp
      rw [ExpectedBatchResult_frame s s' p.batch he hr hbr hbs hb]
      exact ih p hp
    | phaseDone =>
      have hf : s'.published = s.published ∧ s'.entries = s.entries ∧
          s'.receipts = s.receipts ∧ s'.batchReceipt = s.batchReceipt ∧
          s'.batchResults = s.batchResults ∧ s'.batch = s.batch := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)
      obtain ⟨hpub, he, hr, hbr, hbs, hb⟩ := hf
      rw [hpub] at hp
      rw [ExpectedBatchResult_frame s s' p.batch he hr hbr hbs hb]
      exact ih p hp
    | releaseObservers =>
      have hf : s'.published = s.published ∧ s'.entries = s.entries ∧
          s'.receipts = s.receipts ∧ s'.batchReceipt = s.batchReceipt ∧
          s'.batchResults = s.batchResults ∧ s'.batch = s.batch := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)
      obtain ⟨hpub, he, hr, hbr, hbs, hb⟩ := hf
      rw [hpub] at hp
      rw [ExpectedBatchResult_frame s s' p.batch he hr hbr hbs hb]
      exact ih p hp
    | settleOrdinary =>
      have hf : s'.published = s.published ∧ s'.entries = s.entries ∧
          s'.receipts = s.receipts ∧ s'.batchReceipt = s.batchReceipt ∧
          s'.batchResults = s.batchResults ∧ s'.batch = s.batch := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)
      obtain ⟨hpub, he, hr, hbr, hbs, hb⟩ := hf
      rw [hpub] at hp
      rw [ExpectedBatchResult_frame s s' p.batch he hr hbr hbs hb]
      exact ih p hp
    | routeCaller who =>
      have hf : s'.published = s.published ∧ s'.entries = s.entries ∧
          s'.receipts = s.receipts ∧ s'.batchReceipt = s.batchReceipt ∧
          s'.batchResults = s.batchResults ∧ s'.batch = s.batch := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)
      obtain ⟨hpub, he, hr, hbr, hbs, hb⟩ := hf
      rw [hpub] at hp
      rw [ExpectedBatchResult_frame s s' p.batch he hr hbr hbs hb]
      exact ih p hp
    | invokeDetachedFinalizer fid =>
      have hf : s'.published = s.published ∧ s'.entries = s.entries ∧
          s'.receipts = s.receipts ∧ s'.batchReceipt = s.batchReceipt ∧
          s'.batchResults = s.batchResults ∧ s'.batch = s.batch := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)
      obtain ⟨hpub, he, hr, hbr, hbs, hb⟩ := hf
      rw [hpub] at hp
      rw [ExpectedBatchResult_frame s s' p.batch he hr hbr hbs hb]
      exact ih p hp
  induction h with
  | init =>
      intro p hp
      simp [initial] at hp
  | step a hreach htrans ih =>
      exact step htrans hreach ih

/-- internal: every recorded publication belongs to the batch the state captured. -/
theorem published_batch_is_current (s : State) (h : Reachable s) :
    ∀ p ∈ s.published, s.batch = some (p.batch, p.owner) := by
  have step : ∀ {s s' : State} {a : Action}, Transition s a = some s' →
      Reachable s →
      (∀ p ∈ s.published, s.batch = some (p.batch, p.owner)) →
      ∀ p ∈ s'.published, s'.batch = some (p.batch, p.owner) := by
    intro s s' a htrans hreach ih p hp
    cases a with
    | publish batch owner =>
      have hstate : s'.batch = s.batch ∧
          s'.published = s.published ++
            [{ batch := batch, owner := owner, outcome := ExpectedBatchResult s batch }] ∧
          s.batch = some (batch, owner) := by
        simp only [Transition] at htrans
        split at htrans
        · split at htrans
          · rename_i hg
            simp only [Bool.and_eq_true] at hg
            obtain ⟨⟨⟨⟨⟨-, -⟩, -⟩, -⟩, hbatch⟩, -⟩ := hg
            simp only [Option.some.injEq] at htrans
            subst htrans
            exact ⟨rfl, rfl, beq_iff_eq.mp hbatch⟩
          · cases htrans
        · cases htrans
      obtain ⟨hb, hpub, hbeq⟩ := hstate
      rw [hpub] at hp
      rcases List.mem_append.mp hp with hp | hp
      · rw [hb]
        exact ih p hp
      · simp only [List.mem_singleton] at hp
        subst hp
        rw [hb]
        exact hbeq
    | adoptAtClaim cause =>
      have hpub : s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> rfl)
      rw [hpub] at hp
      have hsettled : s.settled = true := (core_inv s hreach).published_settled p hp
      have hnot : s.claim ≠ .undecided := (core_inv s hreach).settled_claim hsettled
      have hnone : Transition s (.adoptAtClaim cause) = none := by
        simp only [Transition]
        cases hclaim : s.claim with
        | undecided => exact absurd hclaim hnot
        | completed => rfl
        | cancelled c => rfl
      rw [hnone] at htrans
      cases htrans
    | register _fid | beginOrdinary _fid | acceptSlot _fid | startSlot _fid
    | invokeDetachedFinalizer _fid =>
      have hf : s'.batch = s.batch ∧ s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      obtain ⟨hb, hpub⟩ := hf
      rw [hpub] at hp
      rw [hb]
      exact ih p hp
    | accountOutcome _fid _oc | recordOutcome _fid _oc =>
      have hf : s'.batch = s.batch ∧ s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      obtain ⟨hb, hpub⟩ := hf
      rw [hpub] at hp
      rw [hb]
      exact ih p hp
    | takeCleanups | acceptAtCompletion | phaseDone | releaseObservers | settleOrdinary =>
      have hf : s'.batch = s.batch ∧ s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      obtain ⟨hb, hpub⟩ := hf
      rw [hpub] at hp
      rw [hb]
      exact ih p hp
    | routeCaller _who =>
      have hf : s'.batch = s.batch ∧ s'.published = s.published := by
        transition_cases htrans
        all_goals (cases htrans <;> exact ⟨rfl, rfl⟩)
      obtain ⟨hb, hpub⟩ := hf
      rw [hpub] at hp
      rw [hb]
      exact ih p hp
  induction h with
  | init =>
      intro p hp
      simp [initial] at hp
  | step a hreach htrans ih =>
      exact step htrans hreach ih

/-- A terminal cancellation reports the exact result its owner publication recorded. -/
theorem cancelled_poll_reports_owner_result
    (s : State) (h : Reachable s) :
  (∃ cause, s.claim = .cancelled cause) →
    CancellationCleanupTerminal s →
      ∃ result, CleanupPoll s = some result ∧
        s.phaseDone = true ∧ s.pending = 0 ∧ AllAcceptedAccounted s ∧
          (∃ batch owner, CleanupPublication s batch = some (owner, result) ∧
            result = ExpectedBatchResult s batch) := by
  intro hclaim hterm
  obtain ⟨cause, hc⟩ := hclaim
  obtain ⟨hphase, hpending, hall, batch, owner, result, hcpub⟩ := hterm
  obtain ⟨p, hf, hpo, hpres⟩ : ∃ p, s.published.find? (fun q => q.batch == batch) = some p ∧
      p.owner = owner ∧ p.outcome = result := by
    unfold CleanupPublication PublicationFor at hcpub
    cases hf : s.published.find? (fun q => q.batch == batch) with
    | none =>
        rw [hf] at hcpub
        cases hcpub
    | some p =>
        rw [hf] at hcpub
        simp at hcpub
        exact ⟨p, rfl, hcpub⟩
  have hmem : p ∈ s.published := List.mem_of_find?_eq_some hf
  have hparam : s.batch = some (p.batch, p.owner) := published_batch_is_current s h p hmem
  have hpbeq : p.batch = batch :=
    beq_iff_eq.mp (List.find?_some (p := fun q : Publication => q.batch == batch) hf)
  have hbatchOwner : s.batch = some (batch, owner) := by
    rw [hparam]
    simp [hpbeq, hpo]
  have hne : s.published ≠ [] := by
    intro hnil
    rw [hnil] at hmem
    simp at hmem
  have hempty : s.published.isEmpty = false := by
    cases hl : s.published with
    | nil => exact absurd hl hne
    | cons x xs => rfl
  have htb : terminalB s = true := by
    simp [terminalB, hphase, hpending, hempty]
  have hpoll : CleanupPoll s = some result := by
    rw [CleanupPoll, hc, htb]
    simp [PublishedResult, hbatchOwner, PublicationFor, hf, hpres]
  have hres : result = ExpectedBatchResult s batch := by
    rw [← hpres, ← hpbeq]
    exact published_expected_inv s h p hmem
  exact ⟨result, hpoll, hphase, hpending, hall, batch, owner, hcpub, hres⟩

/-- The observer release and the cell settle in order: a released terminal observer sees the
completed withdrawal phase, and a settled cell implies the observers were released. -/
theorem observer_and_cell_order (s : State) (h : Reachable s) :
  CancelledSettled s →
    (s.terminalObserversReleased →
      s.phaseDone = true ∧ s.pending = 0 ∧ AllAcceptedAccounted s) ∧
    (s.cell.isSome → s.terminalObserversReleased) := by
  intro hcs
  obtain ⟨⟨cause, hc⟩, hcell⟩ := hcs
  refine ⟨fun _ => cancelled_settlement_waits s h ⟨⟨cause, hc⟩, hcell⟩, ?_⟩
  intro _
  rcases (core_inv s h).cell_observers hcell with hobs | hcomp
  · exact hobs
  · rw [hc] at hcomp
    cases hcomp

/-- A settled cancellation carries the caller's cause in both the claim and the cell. -/
theorem cancelled_cell_keeps_cause (s : State) (h : Reachable s) :
  CancelledSettled s →
    ∃ cause, s.claim = .cancelled cause ∧ s.cell = some (.error cause) := by
  intro hcs
  obtain ⟨⟨cause, hc⟩, hcell⟩ := hcs
  rcases (core_inv s h).cell_shape hcell with ⟨c, hcc, hcelle⟩ | hcomp
  · exact ⟨c, hcc, hcelle⟩
  · rw [hc] at hcomp
    cases hcomp

/-- At most one publication is recorded per batch, and a recorded publication carries its owner. -/
theorem publication_has_one_owner (s : State) (h : Reachable s) :
  ∀ batch, PublishCount s batch ≤ 1 ∧
    (Published s batch → ∃ owner, PublicationOwner s batch = some owner) := by
  have atMostOne : s.published.length ≤ 1 := by
    have step : ∀ {s s' : State} {a : Action}, Transition s a = some s' →
        Reachable s → s.published.length ≤ 1 → s'.published.length ≤ 1 := by
      intro s s' a htrans hreach ih
      cases a with
      | publish batch owner =>
        have hstate : s'.published = s.published ++
            [{ batch := batch, owner := owner, outcome := ExpectedBatchResult s batch }] ∧
            s.batch = some (batch, owner) ∧ (PublicationFor s batch).isNone = true := by
          simp only [Transition] at htrans
          split at htrans
          · split at htrans
            · rename_i hg
              simp only [Bool.and_eq_true] at hg
              obtain ⟨⟨⟨⟨⟨-, -⟩, -⟩, -⟩, hbatch⟩, hpubb⟩ := hg
              simp only [Option.some.injEq] at htrans
              subst htrans
              exact ⟨rfl, beq_iff_eq.mp hbatch, hpubb⟩
            · cases htrans
          · cases htrans
        obtain ⟨hpub, hbeq, hpubb⟩ := hstate
        have hnone : PublicationFor s batch = none := by simpa [PublicationFor] using hpubb
        have hempty : s.published = [] := by
          by_cases hnil : s.published = []
          · exact hnil
          · exfalso
            obtain ⟨q, hq⟩ := List.exists_mem_of_ne_nil s.published hnil
            have hcur := published_batch_is_current s hreach q hq
            have hpair : (q.batch, q.owner) = (batch, owner) := by
              have := hcur.symm.trans hbeq
              exact Option.some.inj this
            have hqbatch : q.batch = batch := congrArg Prod.fst hpair
            have hfalse := (List.find?_eq_none.mp hnone) q hq
            rw [hqbatch] at hfalse
            simp at hfalse
        rw [hpub, hempty]
        simp
      | register _fid | beginOrdinary _fid | acceptSlot _fid | startSlot _fid
      | invokeDetachedFinalizer _fid =>
        have hpub : s'.published = s.published := by
          transition_cases htrans
          all_goals (cases htrans <;> rfl)
        rw [hpub]
        exact ih
      | accountOutcome _fid _oc | recordOutcome _fid _oc =>
        have hpub : s'.published = s.published := by
          transition_cases htrans
          all_goals (cases htrans <;> rfl)
        rw [hpub]
        exact ih
      | takeCleanups | acceptAtCompletion | phaseDone | releaseObservers | settleOrdinary =>
        have hpub : s'.published = s.published := by
          transition_cases htrans
          all_goals (cases htrans <;> rfl)
        rw [hpub]
        exact ih
      | adoptAtClaim _cause =>
        have hpub : s'.published = s.published := by
          transition_cases htrans
          all_goals (cases htrans <;> rfl)
        rw [hpub]
        exact ih
      | routeCaller _who =>
        have hpub : s'.published = s.published := by
          transition_cases htrans
          all_goals (cases htrans <;> rfl)
        rw [hpub]
        exact ih
    induction h with
    | init => simp [initial]
    | step a hreach htrans ih => exact step htrans hreach ih
  intro batch
  refine ⟨?_, ?_⟩
  · exact Nat.le_trans (List.length_filter_le (fun q => q.batch == batch) s.published) atMostOne
  · intro hpub
    obtain ⟨q, hq, hqb⟩ := hpub
    cases hf : s.published.find? (fun r => r.batch == batch) with
    | none =>
        have hn := (List.find?_eq_none.mp hf) q hq
        rw [hqb] at hn
        simp at hn
    | some r =>
        exact ⟨r.owner, by
          unfold PublicationOwner PublicationFor
          rw [hf]
          rfl⟩

#print axioms pending_conservation
#print axioms pending_conservation_witness
#print axioms accounted_step
#print axioms receipt_lookup_map
#print axioms Receipt_map
#print axioms find_of_Receipt_ne_absent
#print axioms lookupOutcome_eq_some_of_forall
#print axioms receipt_claim_ownership
#print axioms receipt_cancel_adoption
#print axioms publication_reports_exact_owner_outcome
#print axioms registered_ids_persist
#print axioms mem_erase_of_ne_clean
#print axioms core_step
#print axioms core_inv
#print axioms accepted_slot_accounting
#print axioms take_cleanups_captures_counts_and_closes
#print axioms take_cleanups_captures_late_receipt
#print axioms pre_take_inv
#print axioms pre_take_captured_inv
#print axioms late_receipt_terminal_accounted_once
#print axioms cancelled_settlement_waits
#print axioms published_phase
#print axioms cancelled_ok_is_terminal
#print axioms cancelled_poll_parks_before_terminal
#print axioms receipt_recording_is_unowned
#print axioms publish_requires_owner
#print axioms reachable_of_run
#print axioms accept_slot_before_registration_rejected
#print axioms detached_finalizer_preserves_task
#print axioms detached_finalizer_after_settlement_witness
#print axioms t1_accept_slot_without_registration_rejected
#print axioms t2_duplicate_account_suffix_unreachable
#print axioms t2_account_outcome_second_rejected
#print axioms t2_account_outcome_first_accepted
#print axioms t3_accept_slot_after_settlement_rejected
#print axioms t4_alias_prefix_unreachable
#print axioms ordinary_poll_is_ok
#print axioms close_registration_no_gap
#print axioms ExpectedBatchResult_congr
#print axioms ExpectedBatchResult_frame
#print axioms expected_record_unowned
#print axioms published_expected_inv
#print axioms published_batch_is_current
#print axioms cancelled_poll_reports_owner_result
#print axioms observer_and_cell_order
#print axioms cancelled_cell_keeps_cause
#print axioms publication_has_one_owner

theorem trace1_ordinary_completion_late_cancel_witness :
  ∃ sBefore s : State,
    run initial
      [.register 1, .recordOutcome 1 (.error 11), .beginOrdinary 1,
       .accountOutcome 1 (.ok ())] = some sBefore ∧
    Reachable sBefore ∧ sBefore.claim = .undecided ∧
    Receipt sBefore 1 = .unowned (.error 11) ∧ sBefore.pending = 0 ∧
    run sBefore [.acceptAtCompletion, .settleOrdinary] = some s ∧
    Reachable s ∧ s.claim = .completed ∧
    Receipt s 1 = .ownedOrdinary (.error 11) ∧
    StartCount s 1 = 1 ∧ AccountCount s 1 = 1 ∧ s.pending = 0 ∧
    s.cell = some (.error 11) ∧ s.settled = true ∧
    CleanupPoll s = some (.ok ()) ∧
    Transition s (.adoptAtClaim 12) = none ∧
    Transition s .settleOrdinary = none := by
  let sBefore := (run initial
    [.register 1, .recordOutcome 1 (.error 11), .beginOrdinary 1,
     .accountOutcome 1 (.ok ())]).getD initial
  let s := (run sBefore [.acceptAtCompletion, .settleOrdinary]).getD initial
  have hrun : run initial
      [.register 1, .recordOutcome 1 (.error 11), .beginOrdinary 1,
       .accountOutcome 1 (.ok ())] = some sBefore := by
    dsimp only [sBefore]
    decide
  have hreach : Reachable sBefore :=
    reachable_of_run initial _ sBefore Reachable.init hrun
  have hrun' : run sBefore [.acceptAtCompletion, .settleOrdinary] = some s := by
    dsimp only [sBefore, s]
    decide
  have hreach' : Reachable s := reachable_of_run sBefore _ s hreach hrun'
  refine ⟨sBefore, s, hrun, hreach, ?_, ?_, ?_, hrun', hreach', ?_⟩
  all_goals
    dsimp only [sBefore, s]
    decide

theorem trace2_unowned_failure_adoption_witness :
  ∃ sBefore s : State,
    run initial
      [.register 2, .beginOrdinary 2, .recordOutcome 2 (.error 22),
       .accountOutcome 2 (.ok ())] = some sBefore ∧
    Reachable sBefore ∧ sBefore.claim = .undecided ∧
    sBefore.entries = [{ id := 2, owner := SlotOwner.ordinary }] ∧
    StartCount sBefore 2 = 1 ∧ AccountCount sBefore 2 = 1 ∧
    sBefore.pending = 0 ∧ eligibleIds sBefore = [] ∧
    run sBefore
      [.adoptAtClaim 20, .takeCleanups, .phaseDone, .releaseObservers,
       .publish 0 0] = some s ∧
    Reachable s ∧ Receipt s 2 = .ownedCancellation (.error 22) ∧
    BatchReceipt s 2 = none ∧ s.batchTaken = [] ∧ s.takeCount = 1 ∧
    StartCount s 2 = 1 ∧ AccountCount s 2 = 1 ∧ s.pending = 0 ∧
    ExpectedBatchResult s 0 = .error 22 ∧
    CleanupPublication s 0 = some (0, .error 22) ∧
    CleanupPoll s = some (.error 22) ∧
    s.cell = some (.error 20) ∧ s.settled = true := by
  let sBefore := (run initial
    [.register 2, .beginOrdinary 2, .recordOutcome 2 (.error 22),
     .accountOutcome 2 (.ok ())]).getD initial
  let s := (run sBefore
    [.adoptAtClaim 20, .takeCleanups, .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  have hrun : run initial
      [.register 2, .beginOrdinary 2, .recordOutcome 2 (.error 22),
       .accountOutcome 2 (.ok ())] = some sBefore := by
    dsimp only [sBefore]
    decide
  have hreach : Reachable sBefore :=
    reachable_of_run initial _ sBefore Reachable.init hrun
  have hrun' : run sBefore
      [.adoptAtClaim 20, .takeCleanups, .phaseDone, .releaseObservers,
       .publish 0 0] = some s := by
    dsimp only [sBefore, s]
    decide
  have hreach' : Reachable s := reachable_of_run sBefore _ s hreach hrun'
  refine ⟨sBefore, s, hrun, hreach, ?_, ?_, ?_, ?_, ?_, ?_, hrun', hreach', ?_⟩
  all_goals
    dsimp only [sBefore, s, eligibleIds, Receipt, lookupOutcome, BatchReceipt,
      Contribution, BatchOwner, BatchOutcomes, FirstFailureOrOk,
      ExpectedBatchResult, PublicationFor, PublishedResult, CleanupPublication,
      CleanupPoll, terminalB, StartCount, AccountCount]
    decide

theorem trace3_unowned_success_adoption_witness :
  ∃ sBefore s : State,
    run initial
      [.register 3, .beginOrdinary 3, .recordOutcome 3 (.ok ()),
       .accountOutcome 3 (.ok ())] = some sBefore ∧
    Reachable sBefore ∧ sBefore.claim = .undecided ∧
    sBefore.entries = [{ id := 3, owner := SlotOwner.ordinary }] ∧
    StartCount sBefore 3 = 1 ∧ AccountCount sBefore 3 = 1 ∧
    sBefore.pending = 0 ∧ eligibleIds sBefore = [] ∧
    run sBefore
      [.adoptAtClaim 30, .takeCleanups, .phaseDone, .releaseObservers,
       .publish 0 0] = some s ∧
    Reachable s ∧ Receipt s 3 = .ownedCancellation (.ok ()) ∧
    BatchReceipt s 3 = none ∧ s.batchTaken = [] ∧ s.takeCount = 1 ∧
    StartCount s 3 = 1 ∧ AccountCount s 3 = 1 ∧ s.pending = 0 ∧
    ExpectedBatchResult s 0 = .ok () ∧
    CleanupPublication s 0 = some (0, .ok ()) ∧
    CleanupPoll s = some (.ok ()) ∧
    s.cell = some (.error 30) ∧ s.settled = true := by
  let sBefore := (run initial
    [.register 3, .beginOrdinary 3, .recordOutcome 3 (.ok ()),
     .accountOutcome 3 (.ok ())]).getD initial
  let s := (run sBefore
    [.adoptAtClaim 30, .takeCleanups, .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  have hrun : run initial
      [.register 3, .beginOrdinary 3, .recordOutcome 3 (.ok ()),
       .accountOutcome 3 (.ok ())] = some sBefore := by
    dsimp only [sBefore]
    decide
  have hreach : Reachable sBefore :=
    reachable_of_run initial _ sBefore Reachable.init hrun
  have hrun' : run sBefore
      [.adoptAtClaim 30, .takeCleanups, .phaseDone, .releaseObservers,
       .publish 0 0] = some s := by
    dsimp only [sBefore, s]
    decide
  have hreach' : Reachable s := reachable_of_run sBefore _ s hreach hrun'
  refine ⟨sBefore, s, hrun, hreach, ?_, ?_, ?_, ?_, ?_, ?_, hrun', hreach', ?_⟩
  all_goals
    dsimp only [sBefore, s, eligibleIds, Receipt, lookupOutcome, BatchReceipt,
      Contribution, BatchOwner, BatchOutcomes, FirstFailureOrOk,
      ExpectedBatchResult, PublicationFor, PublishedResult, CleanupPublication,
      CleanupPoll, terminalB, StartCount, AccountCount]
    decide

theorem trace4_late_failure_receipt_witness :
  ∃ sClaim sRecorded sTaken sDone : State,
    run initial
      [.register 4, .beginOrdinary 4, .adoptAtClaim 40] = some sClaim ∧
    Reachable sClaim ∧ sClaim.pending = 1 ∧ 4 ∈ sClaim.slots ∧
    sClaim.entries = [{ id := 4, owner := SlotOwner.ordinary }] ∧
    StartCount sClaim 4 = 1 ∧ 4 ∉ eligibleIds sClaim ∧
    4 ∈ sClaim.adoptObservedAbsent ∧ Receipt sClaim 4 = .absent ∧
    run sClaim [.recordOutcome 4 (.error 44)] = some sRecorded ∧
    Reachable sRecorded ∧ sRecorded.pending = 1 ∧
    sRecorded.entries = sClaim.entries ∧
    Receipt sRecorded 4 = .unowned (.error 44) ∧
    (4, .error 44) ∈ sRecorded.preTakeRecorded ∧
    BatchReceipt sRecorded 4 = none ∧ CleanupPoll sRecorded = none ∧
    4 ∉ eligibleIds sRecorded ∧
    run sRecorded [.takeCleanups] = some sTaken ∧
    Reachable sTaken ∧ sTaken.batchOpen = false ∧ sTaken.takeCount = 1 ∧
    sTaken.batchTaken = [] ∧ sTaken.pending = sRecorded.pending ∧
    sTaken.entries = sRecorded.entries ∧
    StartCount sTaken 4 = 1 ∧ Receipt sTaken 4 = .unowned (.error 44) ∧
    BatchReceipt sTaken 4 = some (.error 44) ∧ AccountCount sTaken 4 = 0 ∧
    run sTaken
      [.accountOutcome 4 (.ok ()), .phaseDone, .releaseObservers, .publish 0 0] =
        some sDone ∧
    Reachable sDone ∧ sDone.pending = 0 ∧ AllAcceptedAccounted sDone ∧
    StartCount sDone 4 = 1 ∧ AccountCount sDone 4 = 1 ∧
    Receipt sDone 4 = .unowned (.error 44) ∧
    BatchReceipt sDone 4 = some (.error 44) ∧ BatchResult sDone 4 = none ∧
    BatchOutcomes sDone 0 = [.error 44] ∧
    ExpectedBatchResult sDone 0 = .error 44 ∧
    CleanupPublication sDone 0 = some (0, .error 44) ∧
    CleanupPoll sDone = some (.error 44) ∧
    sDone.cell = some (.error 40) ∧ sDone.settled = true ∧
    PublishCount sDone 0 = 1 := by
  let sClaim := (run initial
    [.register 4, .beginOrdinary 4, .adoptAtClaim 40]).getD initial
  let sRecorded := (run sClaim [.recordOutcome 4 (.error 44)]).getD initial
  let sTaken := (run sRecorded [.takeCleanups]).getD initial
  let sDone := (run sTaken
    [.accountOutcome 4 (.ok ()), .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  have hrunClaim : run initial
      [.register 4, .beginOrdinary 4, .adoptAtClaim 40] = some sClaim := by
    dsimp only [sClaim]
    decide
  have hreachClaim : Reachable sClaim :=
    reachable_of_run initial _ sClaim Reachable.init hrunClaim
  have hrunRecorded : run sClaim [.recordOutcome 4 (.error 44)] = some sRecorded := by
    dsimp only [sClaim, sRecorded]
    decide
  have hreachRecorded : Reachable sRecorded :=
    reachable_of_run sClaim _ sRecorded hreachClaim hrunRecorded
  have hrunTaken : run sRecorded [.takeCleanups] = some sTaken := by
    dsimp only [sRecorded, sTaken]
    decide
  have hreachTaken : Reachable sTaken :=
    reachable_of_run sRecorded _ sTaken hreachRecorded hrunTaken
  have hrunDone : run sTaken
      [.accountOutcome 4 (.ok ()), .phaseDone, .releaseObservers, .publish 0 0] =
        some sDone := by
    dsimp only [sTaken, sDone]
    decide
  have hreachDone : Reachable sDone :=
    reachable_of_run sTaken _ sDone hreachTaken hrunDone
  have hall : AllAcceptedAccounted sDone := by
    intro id hid
    have hcancelled : CancelledClaim sDone :=
      ⟨40, by dsimp only [sDone]; decide⟩
    have hcell : sDone.cell.isSome = true := by dsimp only [sDone]; decide
    exact (accepted_slot_accounting sDone hreachDone id hid).2.2 ⟨hcancelled, hcell⟩
  refine ⟨sClaim, sRecorded, sTaken, sDone, hrunClaim, hreachClaim,
    ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrunRecorded, hreachRecorded, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrunTaken, hreachTaken, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrunDone, hreachDone, ?_, hall, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [sClaim, sRecorded, sTaken, sDone, eligibleIds, Receipt, lookupOutcome,
      BatchReceipt, BatchResult, Contribution, BatchOwner, BatchOutcomes, FirstFailureOrOk,
      ExpectedBatchResult, PublicationFor, PublishedResult, CleanupPublication, CleanupPoll,
      terminalB, StartCount, AccountCount, PublishCount]
    decide

theorem trace4_late_success_receipt_witness :
  ∃ sClaim sRecorded sTaken sDone : State,
    run initial
      [.register 5, .beginOrdinary 5, .adoptAtClaim 50] = some sClaim ∧
    Reachable sClaim ∧ sClaim.pending = 1 ∧ 5 ∈ sClaim.slots ∧
    sClaim.entries = [{ id := 5, owner := SlotOwner.ordinary }] ∧
    StartCount sClaim 5 = 1 ∧ 5 ∉ eligibleIds sClaim ∧
    5 ∈ sClaim.adoptObservedAbsent ∧ Receipt sClaim 5 = .absent ∧
    run sClaim [.recordOutcome 5 (.ok ())] = some sRecorded ∧
    Reachable sRecorded ∧ sRecorded.pending = 1 ∧
    sRecorded.entries = sClaim.entries ∧
    Receipt sRecorded 5 = .unowned (.ok ()) ∧
    (5, .ok ()) ∈ sRecorded.preTakeRecorded ∧
    BatchReceipt sRecorded 5 = none ∧ CleanupPoll sRecorded = none ∧
    5 ∉ eligibleIds sRecorded ∧
    run sRecorded [.takeCleanups] = some sTaken ∧
    Reachable sTaken ∧ sTaken.batchOpen = false ∧ sTaken.takeCount = 1 ∧
    sTaken.batchTaken = [] ∧ sTaken.pending = sRecorded.pending ∧
    sTaken.entries = sRecorded.entries ∧
    StartCount sTaken 5 = 1 ∧ Receipt sTaken 5 = .unowned (.ok ()) ∧
    BatchReceipt sTaken 5 = some (.ok ()) ∧ AccountCount sTaken 5 = 0 ∧
    run sTaken
      [.accountOutcome 5 (.ok ()), .phaseDone, .releaseObservers, .publish 0 0] =
        some sDone ∧
    Reachable sDone ∧ sDone.pending = 0 ∧ AllAcceptedAccounted sDone ∧
    StartCount sDone 5 = 1 ∧ AccountCount sDone 5 = 1 ∧
    Receipt sDone 5 = .unowned (.ok ()) ∧
    BatchReceipt sDone 5 = some (.ok ()) ∧ BatchResult sDone 5 = none ∧
    BatchOutcomes sDone 0 = [.ok ()] ∧
    ExpectedBatchResult sDone 0 = .ok () ∧
    CleanupPublication sDone 0 = some (0, .ok ()) ∧
    CleanupPoll sDone = some (.ok ()) ∧
    sDone.cell = some (.error 50) ∧ sDone.settled = true ∧
    PublishCount sDone 0 = 1 := by
  let sClaim := (run initial
    [.register 5, .beginOrdinary 5, .adoptAtClaim 50]).getD initial
  let sRecorded := (run sClaim [.recordOutcome 5 (.ok ())]).getD initial
  let sTaken := (run sRecorded [.takeCleanups]).getD initial
  let sDone := (run sTaken
    [.accountOutcome 5 (.ok ()), .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  have hrunClaim : run initial
      [.register 5, .beginOrdinary 5, .adoptAtClaim 50] = some sClaim := by
    dsimp only [sClaim]
    decide
  have hreachClaim : Reachable sClaim :=
    reachable_of_run initial _ sClaim Reachable.init hrunClaim
  have hrunRecorded : run sClaim [.recordOutcome 5 (.ok ())] = some sRecorded := by
    dsimp only [sClaim, sRecorded]
    decide
  have hreachRecorded : Reachable sRecorded :=
    reachable_of_run sClaim _ sRecorded hreachClaim hrunRecorded
  have hrunTaken : run sRecorded [.takeCleanups] = some sTaken := by
    dsimp only [sRecorded, sTaken]
    decide
  have hreachTaken : Reachable sTaken :=
    reachable_of_run sRecorded _ sTaken hreachRecorded hrunTaken
  have hrunDone : run sTaken
      [.accountOutcome 5 (.ok ()), .phaseDone, .releaseObservers, .publish 0 0] =
        some sDone := by
    dsimp only [sTaken, sDone]
    decide
  have hreachDone : Reachable sDone :=
    reachable_of_run sTaken _ sDone hreachTaken hrunDone
  have hall : AllAcceptedAccounted sDone := by
    intro id hid
    have hcancelled : CancelledClaim sDone :=
      ⟨50, by dsimp only [sDone]; decide⟩
    have hcell : sDone.cell.isSome = true := by dsimp only [sDone]; decide
    exact (accepted_slot_accounting sDone hreachDone id hid).2.2 ⟨hcancelled, hcell⟩
  refine ⟨sClaim, sRecorded, sTaken, sDone, hrunClaim, hreachClaim,
    ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrunRecorded, hreachRecorded, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrunTaken, hreachTaken, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrunDone, hreachDone, ?_, hall, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [sClaim, sRecorded, sTaken, sDone, eligibleIds, Receipt, lookupOutcome,
      BatchReceipt, BatchResult, Contribution, BatchOwner, BatchOutcomes, FirstFailureOrOk,
      ExpectedBatchResult, PublicationFor, PublishedResult, CleanupPublication, CleanupPoll,
      terminalB, StartCount, AccountCount, PublishCount]
    decide

theorem trace6_nested_adoption_outer_pending_witness :
  ∃ sBeforeClaim sNested sDone : State,
    run initial
      [.register 6, .beginOrdinary 6, .register 7, .beginOrdinary 7,
       .recordOutcome 7 (.error 77), .accountOutcome 7 (.ok ())] =
        some sBeforeClaim ∧
    Reachable sBeforeClaim ∧ sBeforeClaim.pending = 1 ∧
    sBeforeClaim.entries =
      [{ id := 6, owner := SlotOwner.ordinary },
       { id := 7, owner := SlotOwner.ordinary }] ∧
    StartCount sBeforeClaim 6 = 1 ∧ StartCount sBeforeClaim 7 = 1 ∧
    AccountCount sBeforeClaim 7 = 1 ∧ AccountCount sBeforeClaim 6 = 0 ∧
    Receipt sBeforeClaim 7 = .unowned (.error 77) ∧
    run sBeforeClaim [.adoptAtClaim 60, .takeCleanups] = some sNested ∧
    Reachable sNested ∧ sNested.pending = 1 ∧
    sNested.batchTaken = [] ∧
    sNested.entries = sBeforeClaim.entries ∧
    Receipt sNested 7 = .ownedCancellation (.error 77) ∧
    AccountCount sNested 7 = 1 ∧ AccountCount sNested 6 = 0 ∧
    Transition sNested (.accountOutcome 7 (.ok ())) = none ∧
    run sNested
      [.accountOutcome 6 (.ok ()), .phaseDone, .releaseObservers,
       .publish 0 0] = some sDone ∧
    Reachable sDone ∧ sDone.pending = 0 ∧
    StartCount sDone 6 = 1 ∧ StartCount sDone 7 = 1 ∧
    AccountCount sDone 6 = 1 ∧ AccountCount sDone 7 = 1 ∧
    AllAcceptedAccounted sDone ∧ PublishCount sDone 0 = 1 ∧
    BatchOutcomes sDone 0 = [.ok (), .error 77] ∧
    ExpectedBatchResult sDone 0 = .error 77 ∧
    CleanupPoll sDone = some (.error 77) := by
  let sBeforeClaim := (run initial
    [.register 6, .beginOrdinary 6, .register 7, .beginOrdinary 7,
     .recordOutcome 7 (.error 77), .accountOutcome 7 (.ok ())]).getD initial
  let sNested := (run sBeforeClaim [.adoptAtClaim 60, .takeCleanups]).getD initial
  let sDone := (run sNested
    [.accountOutcome 6 (.ok ()), .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  have hrun : run initial
      [.register 6, .beginOrdinary 6, .register 7, .beginOrdinary 7,
       .recordOutcome 7 (.error 77), .accountOutcome 7 (.ok ())] =
        some sBeforeClaim := by
    dsimp only [sBeforeClaim]
    decide
  have hreach : Reachable sBeforeClaim :=
    reachable_of_run initial _ sBeforeClaim Reachable.init hrun
  have hrun' : run sBeforeClaim [.adoptAtClaim 60, .takeCleanups] = some sNested := by
    dsimp only [sBeforeClaim, sNested]
    decide
  have hreach' : Reachable sNested :=
    reachable_of_run sBeforeClaim _ sNested hreach hrun'
  have hrun'' : run sNested
      [.accountOutcome 6 (.ok ()), .phaseDone, .releaseObservers, .publish 0 0] =
        some sDone := by
    dsimp only [sNested, sDone]
    decide
  have hreach'' : Reachable sDone :=
    reachable_of_run sNested _ sDone hreach' hrun''
  have hall : AllAcceptedAccounted sDone := by
    intro id hid
    have hcancelled : CancelledClaim sDone :=
      ⟨60, by dsimp only [sDone]; decide⟩
    have hcell : sDone.cell.isSome = true := by dsimp only [sDone]; decide
    exact (accepted_slot_accounting sDone hreach'' id hid).2.2 ⟨hcancelled, hcell⟩
  refine ⟨sBeforeClaim, sNested, sDone, hrun, hreach,
    ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrun', hreach', ?_, ?_, ?_, ?_, ?_, ?_, ?_,
    hrun'', hreach'', ?_, ?_, ?_, ?_, ?_,
    hall, ?_⟩
  all_goals
    dsimp only [sBeforeClaim, sNested, sDone, eligibleIds, Receipt, lookupOutcome,
      BatchReceipt, BatchResult, Contribution, BatchOwner, BatchOutcomes, FirstFailureOrOk,
      ExpectedBatchResult, PublicationFor, PublishedResult, CleanupPublication, CleanupPoll,
      terminalB, StartCount, AccountCount, PublishCount]
    decide

theorem trace7_empty_batch_pre_take_poll_witness :
  ∃ s : State,
    run initial [.adoptAtClaim 0] = some s ∧
    Reachable s ∧ s.batchOpen = true ∧ s.batchTaken = [] ∧
    s.pending = 0 ∧ ¬ CancellationCleanupTerminal s ∧
    CleanupPoll s = none ∧ s.cell = none := by
  let s := (run initial [.adoptAtClaim 0]).getD initial
  have hrun : run initial [.adoptAtClaim 0] = some s := by
    dsimp only [s]
    decide
  have hreach : Reachable s := reachable_of_run initial _ s Reachable.init hrun
  have hnotTerm : ¬ CancellationCleanupTerminal s := by
    intro h
    have hphase : s.phaseDone = false := by
      dsimp only [s]
      decide
    exact absurd (h.1.symm.trans hphase) (by decide)
  refine ⟨s, hrun, hreach, ?_, ?_, ?_, hnotTerm, ?_, ?_⟩
  all_goals
    dsimp only [s, CleanupPoll, terminalB]
    decide

theorem trace8_nonempty_batch_poll_witness :
  ∃ sOpen sTaken sRunning sDone : State,
    run initial [.register 8, .adoptAtClaim 80] = some sOpen ∧
    Reachable sOpen ∧ EligibleAtTake sOpen 8 ∧ sOpen.batchOpen = true ∧
    sOpen.pending = 0 ∧ CleanupPoll sOpen = none ∧
    run sOpen [.takeCleanups] = some sTaken ∧
    Reachable sTaken ∧ 8 ∈ sTaken.batchTaken ∧
    sTaken.batchOpen = false ∧ sTaken.pending = 1 ∧
    8 ∉ sTaken.started ∧ CleanupPoll sTaken = none ∧
    run sTaken [.startSlot 8] = some sRunning ∧
    Reachable sRunning ∧ sRunning.pending = 1 ∧
    StartCount sRunning 8 = 1 ∧ AccountCount sRunning 8 = 0 ∧
    CleanupPoll sRunning = none ∧
    run sRunning
      [.accountOutcome 8 (.error 88), .phaseDone, .releaseObservers,
       .publish 0 0] = some sDone ∧
    Reachable sDone ∧ sDone.pending = 0 ∧ AllAcceptedAccounted sDone ∧
    StartCount sDone 8 = 1 ∧ AccountCount sDone 8 = 1 ∧
    CleanupPublication sDone 0 = some (0, .error 88) ∧
    CleanupPoll sDone = some (.error 88) := by
  let sOpen := (run initial [.register 8, .adoptAtClaim 80]).getD initial
  let sTaken := (run sOpen [.takeCleanups]).getD initial
  let sRunning := (run sTaken [.startSlot 8]).getD initial
  let sDone := (run sRunning
    [.accountOutcome 8 (.error 88), .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  have hrunOpen : run initial [.register 8, .adoptAtClaim 80] = some sOpen := by
    dsimp only [sOpen]
    decide
  have hreachOpen : Reachable sOpen :=
    reachable_of_run initial _ sOpen Reachable.init hrunOpen
  have hrunTaken : run sOpen [.takeCleanups] = some sTaken := by
    dsimp only [sOpen, sTaken]
    decide
  have hreachTaken : Reachable sTaken :=
    reachable_of_run sOpen _ sTaken hreachOpen hrunTaken
  have hrunRunning : run sTaken [.startSlot 8] = some sRunning := by
    dsimp only [sTaken, sRunning]
    decide
  have hreachRunning : Reachable sRunning :=
    reachable_of_run sTaken _ sRunning hreachTaken hrunRunning
  have hrunDone : run sRunning
      [.accountOutcome 8 (.error 88), .phaseDone, .releaseObservers,
       .publish 0 0] = some sDone := by
    dsimp only [sRunning, sDone]
    decide
  have hreachDone : Reachable sDone :=
    reachable_of_run sRunning _ sDone hreachRunning hrunDone
  have hall : AllAcceptedAccounted sDone := by
    intro id hid
    have hcancelled : CancelledClaim sDone :=
      ⟨80, by dsimp only [sDone]; decide⟩
    have hcell : sDone.cell.isSome = true := by dsimp only [sDone]; decide
    exact (accepted_slot_accounting sDone hreachDone id hid).2.2 ⟨hcancelled, hcell⟩
  refine ⟨sOpen, sTaken, sRunning, sDone, hrunOpen, hreachOpen, ?_, ?_, ?_, ?_,
    hrunTaken, hreachTaken, ?_, ?_, ?_, ?_, ?_,
    hrunRunning, hreachRunning, ?_, ?_, ?_, ?_,
    hrunDone, hreachDone, ?_, hall, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [sOpen, sTaken, sRunning, sDone, EligibleAtTake, eligibleIds, Receipt,
      lookupOutcome, BatchReceipt, BatchResult, Contribution, BatchOwner, BatchOutcomes,
      FirstFailureOrOk, ExpectedBatchResult, PublicationFor, PublishedResult,
      CleanupPublication, CleanupPoll, terminalB, StartCount, AccountCount, PublishCount]
    decide

theorem trace9_uncancelled_ordinary_poll_witness :
  ∃ s : State,
    run initial [.register 9, .beginOrdinary 9] = some s ∧
    Reachable s ∧ NoCancellationClaim s ∧ s.pending = 1 ∧
    StartCount s 9 = 1 ∧ AccountCount s 9 = 0 ∧ s.cell = none ∧
    CleanupPoll s = some (.ok ()) := by
  let s := (run initial [.register 9, .beginOrdinary 9]).getD initial
  have hrun : run initial [.register 9, .beginOrdinary 9] = some s := by
    dsimp only [s]
    decide
  have hreach : Reachable s := reachable_of_run initial _ s Reachable.init hrun
  have hclaim : s.claim = .undecided := by
    dsimp only [s]
    decide
  have hno : NoCancellationClaim s := by
    intro h
    obtain ⟨cause, hcause⟩ := h
    rw [hclaim] at hcause
    cases hcause
  refine ⟨s, hrun, hreach, hno, ?_, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [s, CleanupPoll, terminalB, StartCount, AccountCount]
    decide

theorem trace11_foreign_caller_owner_labels_witness :
  ∃ s : State,
    run initial
      [.routeCaller 91, .adoptAtClaim 90, .takeCleanups, .phaseDone,
       .releaseObservers, .publish 0 0] = some s ∧
    Reachable s ∧ s.canceller = 91 ∧ s.taskOwner = 0 ∧
    s.canceller ≠ s.taskOwner ∧ BatchOwner s 0 = some 0 ∧
    CleanupPublication s 0 = some (0, .ok ()) ∧
    CleanupPoll s = some (.ok ()) := by
  let s : State :=
    (run initial
      [.routeCaller 91, .adoptAtClaim 90, .takeCleanups, .phaseDone,
       .releaseObservers, .publish 0 0]).getD initial
  have hrun : run initial
      [.routeCaller 91, .adoptAtClaim 90, .takeCleanups, .phaseDone,
       .releaseObservers, .publish 0 0] = some s := by
    dsimp only [s]
    decide
  have hreach : Reachable s := reachable_of_run initial _ s Reachable.init hrun
  refine ⟨s, hrun, hreach, ?_, ?_, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [s, BatchOwner, BatchOutcomes, ExpectedBatchResult,
      FirstFailureOrOk, PublicationFor, PublishedResult, CleanupPublication,
      CleanupPoll, terminalB]
    decide

theorem trace12_start_account_once_witness :
  ∃ s : State,
    run initial
      [.register 12, .acceptSlot 12, .accountOutcome 12 (.ok ())] = some s ∧
    Reachable s ∧ StartCount s 12 = 0 ∧ AccountCount s 12 = 1 ∧
    s.pending = 0 ∧
    Transition s (.accountOutcome 12 (.ok ())) = none := by
  let s := (run initial
    [.register 12, .acceptSlot 12, .accountOutcome 12 (.ok ())]).getD initial
  have hrun : run initial
      [.register 12, .acceptSlot 12, .accountOutcome 12 (.ok ())] = some s := by
    dsimp only [s]
    decide
  have hreach : Reachable s := reachable_of_run initial _ s Reachable.init hrun
  refine ⟨s, hrun, hreach, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [s, StartCount, AccountCount]
    decide

#print axioms trace1_ordinary_completion_late_cancel_witness
#print axioms trace2_unowned_failure_adoption_witness
#print axioms trace3_unowned_success_adoption_witness
#print axioms trace4_late_failure_receipt_witness
#print axioms trace4_late_success_receipt_witness
#print axioms trace6_nested_adoption_outer_pending_witness
#print axioms trace7_empty_batch_pre_take_poll_witness
#print axioms trace8_nonempty_batch_poll_witness
#print axioms trace9_uncancelled_ordinary_poll_witness
#print axioms trace11_foreign_caller_owner_labels_witness
#print axioms trace12_start_account_once_witness
theorem trace13_empty_batch_ok_witness :
  ∃ s : State,
    run initial
      [.adoptAtClaim 0, .takeCleanups, .phaseDone, .releaseObservers,
       .publish 0 0] = some s ∧
    Reachable s ∧ s.phaseDone = true ∧ s.pending = 0 ∧
    AllAcceptedAccounted s ∧ s.terminalObserversReleased = true ∧
    CleanupPublication s 0 = some (0, .ok ()) ∧
    ExpectedBatchResult s 0 = .ok () ∧
    CleanupPoll s = some (.ok ()) ∧
    s.cell = some (.error 0) ∧ s.settled = true ∧ PublishCount s 0 = 1 := by
  let s := (run initial
    [.adoptAtClaim 0, .takeCleanups, .phaseDone, .releaseObservers,
     .publish 0 0]).getD initial
  have hrun : run initial
      [.adoptAtClaim 0, .takeCleanups, .phaseDone, .releaseObservers,
       .publish 0 0] = some s := by
    dsimp only [s]
    decide
  have hreach : Reachable s := reachable_of_run initial _ s Reachable.init hrun
  have hall : AllAcceptedAccounted s := by
    have hslots : s.slots = [] := by
      dsimp only [s]
      decide
    have haccounted : s.accounted = [] := by
      dsimp only [s]
      decide
    intro id hid
    dsimp only [Accepted] at hid
    rw [hslots, haccounted] at hid
    simp at hid
  refine ⟨s, hrun, hreach, ?_, ?_, hall, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  all_goals
    dsimp only [s, BatchOwner, BatchOutcomes, ExpectedBatchResult, FirstFailureOrOk,
      PublicationFor, PublishedResult, CleanupPublication, CleanupPoll, terminalB,
      PublishCount]
    decide

#print axioms trace13_empty_batch_ok_witness

theorem trace15_phase_observer_cell_order_witness :
  ∃ sPhase sTaken sAccounted sReleased sDone : State,
    run initial
      [.register 15, .acceptSlot 15, .adoptAtClaim 150, .phaseDone] =
        some sPhase ∧
    Reachable sPhase ∧ sPhase.phaseDone = true ∧ sPhase.pending = 1 ∧
    sPhase.terminalObserversReleased = false ∧ sPhase.cell = none ∧
    run sPhase [.takeCleanups] = some sTaken ∧
    Reachable sTaken ∧ sTaken.pending = 1 ∧
    run sTaken
      [.startSlot 15, .accountOutcome 15 (.ok ())] = some sAccounted ∧
    Reachable sAccounted ∧ sAccounted.pending = 0 ∧
    AccountCount sAccounted 15 = 1 ∧ AllAcceptedAccounted sAccounted ∧
    sAccounted.terminalObserversReleased = false ∧ sAccounted.cell = none ∧
    run sAccounted [.releaseObservers] = some sReleased ∧
    Reachable sReleased ∧ sReleased.terminalObserversReleased = true ∧
    sReleased.cell = none ∧
    run sReleased [.publish 0 0] = some sDone ∧
    Reachable sDone ∧ sDone.terminalObserversReleased = true ∧
    sDone.cell = some (.error 150) ∧ sDone.settled = true := by
  let sPhase := (run initial
    [.register 15, .acceptSlot 15, .adoptAtClaim 150, .phaseDone]).getD initial
  let sTaken := (run sPhase [.takeCleanups]).getD initial
  let sAccounted := (run sTaken
    [.startSlot 15, .accountOutcome 15 (.ok ())]).getD initial
  let sReleased := (run sAccounted [.releaseObservers]).getD initial
  let sDone := (run sReleased [.publish 0 0]).getD initial
  have hrunPhase : run initial
      [.register 15, .acceptSlot 15, .adoptAtClaim 150, .phaseDone] =
        some sPhase := by
    dsimp only [sPhase]
    decide
  have hreachPhase : Reachable sPhase :=
    reachable_of_run initial _ sPhase Reachable.init hrunPhase
  have hrunTaken : run sPhase [.takeCleanups] = some sTaken := by
    dsimp only [sPhase, sTaken]
    decide
  have hreachTaken : Reachable sTaken :=
    reachable_of_run sPhase _ sTaken hreachPhase hrunTaken
  have hrunAccounted : run sTaken
      [.startSlot 15, .accountOutcome 15 (.ok ())] = some sAccounted := by
    dsimp only [sTaken, sAccounted]
    decide
  have hreachAccounted : Reachable sAccounted :=
    reachable_of_run sTaken _ sAccounted hreachTaken hrunAccounted
  have hrunReleased : run sAccounted [.releaseObservers] = some sReleased := by
    dsimp only [sAccounted, sReleased]
    decide
  have hreachReleased : Reachable sReleased :=
    reachable_of_run sAccounted _ sReleased hreachAccounted hrunReleased
  have hrunDone : run sReleased [.publish 0 0] = some sDone := by
    dsimp only [sReleased, sDone]
    decide
  have hreachDone : Reachable sDone :=
    reachable_of_run sReleased _ sDone hreachReleased hrunDone
  have hall : AllAcceptedAccounted sAccounted := by
    have hslots : sAccounted.slots = [] := by
      dsimp only [sPhase, sTaken, sAccounted]
      decide
    have haccounted : sAccounted.accounted = [15] := by
      dsimp only [sPhase, sTaken, sAccounted]
      decide
    intro id hid
    dsimp only [Accepted] at hid
    rw [hslots, haccounted] at hid
    simp only [List.mem_nil_iff, false_or, List.mem_singleton] at hid
    subst hid
    dsimp only [AccountCount]
    rw [haccounted]
    decide
  refine ⟨sPhase, sTaken, sAccounted, sReleased, sDone, hrunPhase, hreachPhase,
    ?_, ?_, ?_, ?_, hrunTaken, hreachTaken, ?_, hrunAccounted, hreachAccounted,
    ?_, ?_, hall, ?_, ?_, hrunReleased, hreachReleased, ?_, ?_, hrunDone,
    hreachDone, ?_, ?_, ?_⟩
  all_goals
    dsimp only [sPhase, sTaken, sAccounted, sReleased, sDone, AccountCount]
    decide

#print axioms trace15_phase_observer_cell_order_witness

theorem trace16_take_close_registration_no_gap_witness :
  ∃ sOpen sTaken sAfterB sDone : State,
    run initial [.register 16, .adoptAtClaim 160] = some sOpen ∧
    Reachable sOpen ∧ sOpen.batchOpen = true ∧
    EligibleAtTake sOpen 16 ∧ eligibleIds sOpen = [16] ∧ sOpen.pending = 0 ∧
    run sOpen [.takeCleanups] = some sTaken ∧
    Reachable sTaken ∧ sTaken.batchTaken = [16] ∧ sTaken.takeCount = 1 ∧
    sTaken.batchOpen = false ∧ sTaken.pending = sOpen.pending + 1 ∧
    run sTaken [.register 17] = some sAfterB ∧
    Reachable sAfterB ∧ FreshRegistration sTaken 17 ∧
    Accepted sAfterB 17 ∧ CancellationOwned sAfterB 17 ∧
    sAfterB.pending = sTaken.pending + 1 ∧ ¬ Started sAfterB 17 ∧
    run sAfterB
      [.startSlot 16, .accountOutcome 16 (.ok ()),
       .startSlot 17, .accountOutcome 17 (.ok ()),
       .phaseDone, .releaseObservers, .publish 0 0] = some sDone ∧
    Reachable sDone ∧ sDone.settled = true ∧ sDone.pending = 0 ∧
    AccountCount sDone 16 = 1 ∧ AccountCount sDone 17 = 1 ∧
    AllAcceptedAccounted sDone ∧
    FreshRegistration sDone 18 ∧ Transition sDone (.register 18) = none := by
  let sOpen := (run initial [.register 16, .adoptAtClaim 160]).getD initial
  let sTaken := (run sOpen [.takeCleanups]).getD initial
  let sAfterB := (run sTaken [.register 17]).getD initial
  let sDone := (run sAfterB
    [.startSlot 16, .accountOutcome 16 (.ok ()),
     .startSlot 17, .accountOutcome 17 (.ok ()),
     .phaseDone, .releaseObservers, .publish 0 0]).getD initial
  have hrunOpen : run initial [.register 16, .adoptAtClaim 160] = some sOpen := by
    dsimp only [sOpen]
    decide
  have hreachOpen : Reachable sOpen :=
    reachable_of_run initial _ sOpen Reachable.init hrunOpen
  have hrunTaken : run sOpen [.takeCleanups] = some sTaken := by
    dsimp only [sOpen, sTaken]
    decide
  have hreachTaken : Reachable sTaken :=
    reachable_of_run sOpen _ sTaken hreachOpen hrunTaken
  have hrunAfterB : run sTaken [.register 17] = some sAfterB := by
    dsimp only [sOpen, sTaken, sAfterB]
    decide
  have hreachAfterB : Reachable sAfterB :=
    reachable_of_run sTaken _ sAfterB hreachTaken hrunAfterB
  have hrunDone : run sAfterB
      [.startSlot 16, .accountOutcome 16 (.ok ()),
       .startSlot 17, .accountOutcome 17 (.ok ()),
       .phaseDone, .releaseObservers, .publish 0 0] = some sDone := by
    dsimp only [sOpen, sTaken, sAfterB, sDone]
    decide
  have hreachDone : Reachable sDone :=
    reachable_of_run sAfterB _ sDone hreachAfterB hrunDone
  have howned : CancellationOwned sAfterB 17 := by
    have hentries : sAfterB.entries =
        [{ id := 16, owner := .cancellation },
         { id := 17, owner := .cancellation }] := by
      dsimp only [sOpen, sTaken, sAfterB]
      decide
    dsimp only [CancellationOwned]
    rw [hentries]
    refine ⟨{ id := 17, owner := .cancellation }, ?_, rfl, rfl⟩
    decide
  have hall : AllAcceptedAccounted sDone := by
    have hslots : sDone.slots = [] := by
      dsimp only [sOpen, sTaken, sAfterB, sDone]
      decide
    have haccounted : sDone.accounted = [16, 17] := by
      dsimp only [sOpen, sTaken, sAfterB, sDone]
      decide
    intro id hid
    dsimp only [Accepted] at hid
    rw [hslots, haccounted] at hid
    simp at hid
    rcases hid with rfl | rfl
    · dsimp only [AccountCount]
      rw [haccounted]
      decide
    · dsimp only [AccountCount]
      rw [haccounted]
      decide
  refine ⟨sOpen, sTaken, sAfterB, sDone, hrunOpen, hreachOpen, ?_, ?_, ?_, ?_,
    hrunTaken, hreachTaken, ?_, ?_, ?_, ?_,
    hrunAfterB, hreachAfterB, ?_, ?_, howned, ?_, ?_,
    hrunDone, hreachDone, ?_, ?_, ?_, ?_, hall, ?_, ?_⟩
  all_goals
    dsimp only [sOpen, sTaken, sAfterB, sDone, AccountCount, EligibleAtTake, Accepted,
      Started]
    decide

#print axioms trace16_take_close_registration_no_gap_witness

theorem t4_registered_id_rejected_after_close_with_fresh_control :
  ∃ s sFresh : State,
    run initial [.register 5, .adoptAtClaim 0, .takeCleanups] = some s ∧
    Reachable s ∧ s.batchOpen = false ∧ s.settled = false ∧
    5 ∈ s.registeredIds ∧ ¬ FreshRegistration s 5 ∧
    run s [.register 5] = none ∧ FreshRegistration s 6 ∧
    run s [.register 6] = some sFresh ∧ Reachable sFresh ∧
    Accepted sFresh 6 ∧ CancellationOwned sFresh 6 ∧
    sFresh.pending = s.pending + 1 ∧ ¬ Started sFresh 6 := by
  let s := (run initial [.register 5, .adoptAtClaim 0, .takeCleanups]).getD initial
  let sFresh := (run s [.register 6]).getD initial
  have hrunS : run initial [.register 5, .adoptAtClaim 0, .takeCleanups] = some s := by
    dsimp only [s]
    decide
  have hreachS : Reachable s :=
    reachable_of_run initial _ s Reachable.init hrunS
  have hrunFresh : run s [.register 6] = some sFresh := by
    dsimp only [s, sFresh]
    decide
  have hreachFresh : Reachable sFresh :=
    reachable_of_run s _ sFresh hreachS hrunFresh
  have howned : CancellationOwned sFresh 6 := by
    have hentries : sFresh.entries =
        [{ id := 5, owner := .cancellation },
         { id := 6, owner := .cancellation }] := by
      dsimp only [s, sFresh]
      decide
    dsimp only [CancellationOwned]
    rw [hentries]
    refine ⟨{ id := 6, owner := .cancellation }, ?_, rfl, rfl⟩
    decide
  refine ⟨s, sFresh, hrunS, hreachS, ?_, ?_, ?_, ?_, ?_, ?_, hrunFresh, hreachFresh,
    ?_, howned, ?_, ?_⟩
  all_goals
    dsimp only [s, sFresh, FreshRegistration, Accepted, Started]
    decide

#print axioms t4_registered_id_rejected_after_close_with_fresh_control

end Model
end LeanIn

end

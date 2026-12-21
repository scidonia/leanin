module

public import Std
public import LeanIn.Task.Slot
public import LeanIn.Task.Basic
public import LeanIn.Runtime.LaneHandoff.Core
public import LeanIn.Runtime.LaneHandoff.Mpsc
public import Std.Sync.Mutex

public section
/-!
# Bounded stream job mailbox

`StreamMailbox α β` is a bounded producer/owner mailbox for stream jobs over the native
`LaneHandoff.Mpsc` data ring (with a control ring of capacity 1) and a per-job `Task.Slot` completion
cell. A job carries the producer's payload `α` and a completion slot for the owner's `Except IO.Error β`
result. The mailbox keeps only a simple `Std.Mutex` state beside the ring: a monotonically increasing
job id, a lifecycle phase (`open`, `sealed` or `cancelled`) and a list of outstanding `(id, slot)`
entries used for close and cancellation settlement. It allocates no `Task.Sync.Channel`, no `Task.Task`
handle and no per-request owner-lane item; the driver's ownership and wake behavior is the attached
`Mpsc` ring's.

**Submission and completion.** `new capacity` refuses a zero capacity with a typed `IO.Error.userError`
naming the capacity, then creates the ring with `capacity` data slots and one control slot. `trySubmit`
registers a fresh slot and id in the outstanding list before offering a `Job` with `Mpsc.tryOffer`;
an accepted offer returns `.submitted ticket` and keeps the entry outstanding, while `.full` and
`.closed` remove the entry and return the refusal. `submit` is the parking form over `Mpsc.offer`: it
registers the outstanding entry and marks its id pending before the offer, watches the submitting token
so cancellation before admission removes the pending entry and enqueues nothing without calling the
continuation, and unwatches on the offer continuation. Cancellation before admission removes the pending
entry and enqueues nothing; an accepted ticket stays outstanding across a cancellation-watch race (the
accepted continuation clears pending and re-inserts `(id, slot)` in outstanding unless cancellation has
already claimed the mailbox or the slot is already settled by the owner's `Job.complete`) and is settled
by `cancel`/`destroy` or by the owner's `Job.complete` exactly once; cancellation after acceptance does
not retract the accepted job. An accepted offer returns
`.submitted ticket`; `.closed` or defensive `.full` removes both the pending and outstanding entries and
returns that refusal. `Job.complete result` calls `Task.Slot.complete` first-wins and then
removes the job's id from the outstanding and pending lists, returning whether this call won; it may run on the owner
lane or another thread, and `Task.Slot.complete` delivers waiting tickets through each waiter's captured
shared route. `Ticket.await` delegates to `Task.Slot.await` (inline when the slot is already settled,
deferred otherwise) and `Ticket.value?` reads the slot synchronously.

**Owner wake and draining.** `attachOwner` delegates to `Mpsc.attachOwner`, which requires a target
carrying `ownerPush` and refuses a missing or duplicate route with no shared fallback. `awaitOwner`
delegates to `Mpsc.awaitOwner`; `takeBatch max` delegates to `Mpsc.takeDataBatch` and returns a FIFO
batch of `Job` values, `.empty`, or `.closed`; `settle count` delegates to `Mpsc.settleInFlight` and
returns the remaining in-flight count.

**Sealing, closing and cancellation.** `sealData` and `close` are the same graceful seal: `sealData`
moves an `open` phase to `sealed` (leaving a `cancelled` phase alone) and calls `Mpsc.sealData`. Later
`trySubmit` calls return `.closed` and a parked `submit` settles `.closed`; jobs accepted before the
seal remain drainable by the owner, and their tickets remain pending until `Job.complete` or an explicit
`cancel`/`destroy` settles them. There is no automatic ticket settlement on seal. `cancel` and `destroy`
are the same abrupt, idempotent cancellation: under the state lock the first call claims cancellation,
sets the phase to `cancelled` and takes the outstanding list while clearing both the outstanding and
pending lists; a repeated call returns without redoing the work. Outside the lock the ring is destroyed
(sealing admission, dropping queued jobs, waking parked
producers `.closed` and the owner) and every taken slot is completed first-wins with
`StreamMailbox.closedError`; no state lock is held across the `Mpsc` or `Task.Slot` calls. Every entry
is removed from the outstanding list on refusal, `Job.complete` or cancellation, and every accepted
ticket is settled by its owner or by cancellation exactly once.

**Limits.** Capacity is an exact bound `>= 1` (`Mpsc` enforces its `1..UInt64.max` bound). Per-submit
allocation of one `Task.Slot` and its ticket remains, and a parked `submit` uses `Mpsc.offer`'s own
waiter machinery; the outstanding and pending lists use O(n) filtering for removal on `Job.complete`
and O(n) claim on `cancel`/`destroy`. There is no `ParkedLane.Home`, `Task.Sync.Channel` or serve-route
integration here, and no throughput, fairness, progress or ordering claim beyond the existing `Mpsc`
ring semantics: this primitive makes no proof claim.
-/

namespace LeanIn.Runtime

namespace StreamMailbox

/-- The lifecycle phase of a mailbox: open to submissions, gracefully sealed, or abruptly cancelled. -/
private inductive MailboxPhase where
  | open
  | sealed
  | cancelled

/-- The private mailbox state guarded by one mutex: the next job id, the phase, the outstanding
`(id, slot)` entries still eligible for close/cancel settlement, and the ids of `submit` entries not
yet admitted or refused. -/
private structure MailboxState (β : Type) where
  nextId : Nat := 0
  phase : MailboxPhase := .open
  outstanding : List (Nat × LeanIn.Task.Slot (Except IO.Error β)) := []
  pending : List Nat := []

/-- The private representation of a ticket: its completion slot. -/
private structure TicketImpl (β : Type) where
  slot : LeanIn.Task.Slot (Except IO.Error β)

/-- The private operations behind a ticket type. -/
private structure TicketSpec (β : Type) where
  ty : Type
  ofImpl : TicketImpl β → ty
  toImpl : ty → TicketImpl β

private def ticketSpecImpl (β : Type) : TicketSpec β where
  ty := TicketImpl β
  ofImpl := id
  toImpl := id

private opaque ticketSpec (β : Type) : TicketSpec β := ticketSpecImpl β

/-- **A stream-job completion ticket.** A value of this type is opaque: its slot representation is
private, so a holder can await or read it but cannot construct one, read its fields or match on it. -/
def Ticket (β : Type) : Type := (ticketSpec β).ty

private def Ticket.ofImpl {β : Type} (i : TicketImpl β) : Ticket β := (ticketSpec β).ofImpl i
private def Ticket.toImpl {β : Type} (t : Ticket β) : TicketImpl β := (ticketSpec β).toImpl t

/-- The private representation of a job: the producer payload, its id, its completion slot and the
mailbox state shared with the mailbox that issued it. -/
private structure JobImpl (α β : Type) where
  payload : α
  id : Nat
  slot : LeanIn.Task.Slot (Except IO.Error β)
  state : Std.Mutex (MailboxState β)

/-- The private operations behind a job type. -/
private structure JobSpec (α β : Type) where
  ty : Type
  ofImpl : JobImpl α β → ty
  toImpl : ty → JobImpl α β

private def jobSpecImpl (α β : Type) : JobSpec α β where
  ty := JobImpl α β
  ofImpl := id
  toImpl := id

private opaque jobSpec (α β : Type) : JobSpec α β := jobSpecImpl α β

/-- **A queued stream job.** A value of this type is opaque: its payload, id, slot and mailbox state are
private, and the owner's view is `Job.payload` and `Job.complete`. -/
def Job (α β : Type) : Type := (jobSpec α β).ty

private def Job.ofImpl {α β : Type} (i : JobImpl α β) : Job α β := (jobSpec α β).ofImpl i
private def Job.toImpl {α β : Type} (j : Job α β) : JobImpl α β := (jobSpec α β).toImpl j

/-- The private representation of a mailbox: the native MPSC ring and the state mutex. -/
private structure StreamMailboxImpl (α β : Type) where
  ring : LaneHandoff.Mpsc
  state : Std.Mutex (MailboxState β)

/-- The private operations behind a mailbox type. -/
private structure StreamMailboxSpec (α β : Type) where
  ty : Type
  ofImpl : StreamMailboxImpl α β → ty
  toImpl : ty → StreamMailboxImpl α β

private def streamMailboxSpecImpl (α β : Type) : StreamMailboxSpec α β where
  ty := StreamMailboxImpl α β
  ofImpl := id
  toImpl := id

private opaque streamMailboxSpec (α β : Type) : StreamMailboxSpec α β :=
  streamMailboxSpecImpl α β

end StreamMailbox

/-- **A bounded stream job mailbox.** A value of this type is opaque: its ring, phase and outstanding
list are private, so a holder can submit jobs and drain it but cannot construct one, read its fields
or pattern-match on it. -/
def StreamMailbox (α β : Type) : Type := (StreamMailbox.streamMailboxSpec α β).ty

namespace StreamMailbox

private def ofImpl {α β : Type} (i : StreamMailboxImpl α β) : StreamMailbox α β :=
  (streamMailboxSpec α β).ofImpl i
private def toImpl {α β : Type} (mb : StreamMailbox α β) : StreamMailboxImpl α β :=
  (streamMailboxSpec α β).toImpl mb

private def mkTicket {β : Type} (slot : LeanIn.Task.Slot (Except IO.Error β)) : Ticket β :=
  Ticket.ofImpl ⟨slot⟩

private def mkJob {α β : Type} (impl : StreamMailboxImpl α β) (id : Nat)
    (slot : LeanIn.Task.Slot (Except IO.Error β)) (payload : α) : Job α β :=
  Job.ofImpl { payload := payload, id := id, slot := slot, state := impl.state }

/-- **The stable error delivered to unfinished tickets when the mailbox is cancelled.** -/
def closedError : IO.Error :=
  .userError "StreamMailbox: the mailbox closed before the job completed"

/-- **The outcome of submitting one stream job**: a ticket for its eventual completion or result, or
the refusal that the ring was full or closed. -/
inductive SubmitResult (β : Type) where
  | submitted (ticket : Ticket β)
  | full
  | closed

/-- Remove one entry by id from both the outstanding and pending lists, leaving them unchanged when
the id is absent. -/
private def removeOutstanding {β : Type} (state : Std.Mutex (MailboxState β)) (id : Nat) : IO Unit := do
  state.atomically do
    let st ← get
    let kept := st.outstanding.filter fun entry => entry.1 != id
    let pending' := st.pending.filter fun x => x != id
    if kept.length != st.outstanding.length || pending'.length != st.pending.length then
      set { st with outstanding := kept, pending := pending' }

/-- Remove a not-yet-admitted submission from `pending`; only when the id was still pending is it also
removed from `outstanding`, so a watch action that races admission is a no-op once admission has
cleared `pending`. -/
private def removePending {β : Type} (state : Std.Mutex (MailboxState β)) (id : Nat) : IO Unit := do
  state.atomically do
    let st ← get
    if st.pending.contains id then
      set { st with pending := st.pending.filter fun x => x != id,
                    outstanding := st.outstanding.filter fun entry => entry.1 != id }

/-- Under the state lock, check that the phase is open and register a fresh `(id, slot)` entry,
adding the id to `pending` when `markPending` is set. Returns `none` when the mailbox is sealed or
cancelled. -/
private def registerEntry {β : Type} (state : Std.Mutex (MailboxState β)) (markPending : Bool) :
    IO (Option (Nat × LeanIn.Task.Slot (Except IO.Error β))) := do
  state.atomically do
    let st ← get
    match st.phase with
    | .open =>
        let slot ← liftM (LeanIn.Task.Slot.new : IO (LeanIn.Task.Slot (Except IO.Error β)))
        let id := st.nextId
        set { st with nextId := id + 1, outstanding := (id, slot) :: st.outstanding,
                      pending := if markPending then id :: st.pending else st.pending }
        return some (id, slot)
    | .sealed => return none
    | .cancelled => return none

/-- **Allocate an empty mailbox whose data ring holds `capacity` jobs and whose control ring holds
one.**

A zero capacity is refused with a typed `IO.Error.userError` naming the capacity; out-of-range
capacities are refused by `LaneHandoff.Mpsc.new` with its own typed error naming the capacity. The
mailbox starts open with no outstanding ticket, an id counter at zero and no attached owner route.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new {α β : Type} (capacity : Nat) : IO (StreamMailbox α β) := do
  if capacity == 0 then
    throw (IO.userError s!"StreamMailbox: capacity must be at least 1 (got {capacity})")
  let ring ← LaneHandoff.Mpsc.new capacity 1
  let state ← Std.Mutex.new ({} : MailboxState β)
  return ofImpl ⟨ring, state⟩

/-- **Attach the strict owner wake route.** Delegates to `LaneHandoff.Mpsc.attachOwner`: the target
must carry `ownerPush = some push`, and a target with no owner route or a duplicate attach is refused
with the ring's typed `IO.Error.userError`; the shared fallback is never stored or invoked.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def attachOwner {α β : Type} (mb : StreamMailbox α β) (target : LaneHandoff.WakeTarget) : IO Unit := do
  let impl := toImpl mb
  LaneHandoff.Mpsc.attachOwner impl.ring target

/-- **Try to submit one job without parking.**

Under the state lock, a non-open mailbox returns `.closed`; an open mailbox allocates the next id,
creates the job's completion slot and registers `(id, slot)` in the outstanding list before offering a
`Job` carrying the payload, id, slot and mailbox state through `Mpsc.tryOffer`. An accepted offer
retains the job in the ring and returns `.submitted ticket` with the outstanding entry left in place;
a `.full` or `.closed` refusal removes the entry and returns that refusal. No owner-lane item or task
handle is allocated; an accepted job's ticket is settled later by `Job.complete` or by cancellation.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def trySubmit {α β : Type} (mb : StreamMailbox α β) (payload : α) : IO (SubmitResult β) := do
  let impl := toImpl mb
  match ← registerEntry impl.state false with
  | none => return .closed
  | some (id, slot) =>
      let job := mkJob impl id slot payload
      match ← LaneHandoff.Mpsc.tryOffer impl.ring job with
      | .accepted => return .submitted (mkTicket slot)
      | .full =>
          removeOutstanding impl.state id
          return .full
      | .closed =>
          removeOutstanding impl.state id
          return .closed

/-- **Submit one job, parking the submitting computation when the ring is full.**

The step first checks the phase under the state lock: a non-open mailbox calls `k .closed ctx` without
offering. Otherwise it allocates the slot and id and registers the outstanding entry together with the
id in `pending` before the offer, so cancellation cannot miss an accepted job. It then registers a
cancellation watch on `ctx.cancel` whose action removes the pending entry and, only while the id is
still pending, also removes its outstanding entry; when the watch is refused because the token is
already set, the pending entry is removed and the step returns without offering or calling `k`.
Otherwise the step runs `Mpsc.offer` for the job. The offer continuation unwatches `ctx.cancel`, then
under the state lock clears the pending id and inspects the phase: when the phase is not `cancelled`
it keeps `(id, slot)` in outstanding, or re-inserts it only when the watch race removed it and the slot
is not already settled by the owner, and calls `k .submitted` with the ticket; when the phase is
`cancelled` it ensures the entry is not in outstanding, completes the slot first-wins with `closedError`
outside the lock and calls `k .closed`. An already owner-completed slot is therefore never resurrected
as a stale outstanding entry. A `.closed` or defensive `.full` outcome removes both entries and returns
that refusal. Cancellation
before admission enqueues nothing; cancellation after acceptance follows `Mpsc.offer`'s first-wins
behavior and never retracts the accepted job, and the accepted ticket remains settleable by `cancel`/
`destroy` or the owner's `Job.complete` exactly once.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def submit {α β : Type} (mb : StreamMailbox α β) (payload : α) :
    LeanIn.Task.Async (SubmitResult β) :=
  ⟨fun k ctx => do
    let impl := toImpl mb
    match ← registerEntry impl.state true with
    | none => k .closed ctx
    | some (id, slot) =>
        let job := mkJob impl id slot payload
        let remove : IO Unit := removePending impl.state id
        match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
        | none =>
            remove
            pure ()
        | some watchId =>
            (LaneHandoff.Mpsc.offer impl.ring job).step
              (fun outcome ctx' => do
                LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                match outcome with
                | .accepted =>
                    let keep ← impl.state.atomically do
                      let st ← get
                      let pending' := st.pending.filter fun x => x != id
                      match st.phase with
                      | .cancelled =>
                          let outstanding' := st.outstanding.filter fun entry => entry.1 != id
                          set { st with pending := pending', outstanding := outstanding' }
                          return false
                      | _ =>
                          let present := st.outstanding.any fun entry => entry.1 == id
                          let outstanding' ←
                            if present then
                              pure st.outstanding
                            else do
                              match ← liftM
                                (LeanIn.Task.Slot.value? slot :
                                  IO (Option (Except IO.Error β))) with
                              | some _ => pure st.outstanding
                              | none => pure ((id, slot) :: st.outstanding)
                          set { st with pending := pending', outstanding := outstanding' }
                          return true
                    if keep then
                      k (.submitted (mkTicket slot)) ctx'
                    else
                      let _ ← LeanIn.Task.Slot.complete slot (.error closedError)
                      k .closed ctx'
                | .full =>
                    removeOutstanding impl.state id
                    k .full ctx'
                | .closed =>
                    removeOutstanding impl.state id
                    k .closed ctx') ctx⟩

/-- **Wait for the owner to have work, a seal or a close.** Delegates to `LaneHandoff.Mpsc.awaitOwner`
and preserves its strict owner wake, arm/wake and owner-stop settlement behavior.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitOwner {α β : Type} (mb : StreamMailbox α β) :
    LeanIn.Task.Async LaneHandoff.OwnerReady :=
  let impl := toImpl mb
  LaneHandoff.Mpsc.awaitOwner impl.ring

/-- **Take up to `max` queued jobs in FIFO order.** Delegates to `LaneHandoff.Mpsc.takeDataBatch` and
returns a non-empty batch, `.empty` for an open-and-empty ring, or `.closed` for a sealed/drained
ring. Taken jobs are charged to the ring's in-flight count until settled with `settle`; each taken job
owns its completion slot and outstanding entry until `Job.complete` or cancellation.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def takeBatch {α β : Type} (mb : StreamMailbox α β) (max : Nat) :
    IO (LaneHandoff.BatchOutcome (Job α β)) := do
  let impl := toImpl mb
  LaneHandoff.Mpsc.takeDataBatch (α := Job α β) impl.ring max

/-- **Account settled owner work.** Delegates to `LaneHandoff.Mpsc.settleInFlight`, subtracting
`min count inFlight` and returning the remaining in-flight count so the caller can observe zero. Never
drops a job payload; ticket settlement is `Job.complete`'s responsibility.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def settle {α β : Type} (mb : StreamMailbox α β) (count : Nat) : IO UInt64 := do
  let impl := toImpl mb
  let remaining ← LaneHandoff.Mpsc.settleInFlight impl.ring count
  return remaining

/-- **Gracefully seal data admission.** Moves an `open` phase to `sealed` (leaving a `sealed` or
`cancelled` phase unchanged) and calls `LaneHandoff.Mpsc.sealData`, which makes later offers return
`.closed` and wakes parked producers so their `submit` settles `.closed`. Idempotent; jobs accepted
before the seal remain drainable by the owner and their tickets remain pending until `Job.complete` or
an explicit `cancel`/`destroy`. No ticket is settled automatically.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def sealData {α β : Type} (mb : StreamMailbox α β) : IO Unit := do
  let impl := toImpl mb
  impl.state.atomically do
    let st ← get
    match st.phase with
    | .open => set { st with phase := .sealed }
    | .sealed => pure ()
    | .cancelled => pure ()
  LaneHandoff.Mpsc.sealData impl.ring

/-- **Gracefully close data admission.** Alias of `sealData`: seals the ring after moving an `open`
phase to `sealed` (leaving `cancelled` unchanged), waking parked producers `.closed` and leaving
already accepted jobs drainable and their tickets pending until completed or cancelled. Idempotent.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close {α β : Type} (mb : StreamMailbox α β) : IO Unit :=
  sealData mb

/-- **Abruptly cancel the mailbox and settle every unfinished ticket.**

Under the state lock the first call claims cancellation: an already `cancelled` mailbox returns
without redoing any work, and otherwise the phase becomes `cancelled`, the outstanding list is taken
and both the outstanding and pending lists are cleared. Outside the lock the ring is destroyed, which
seals admission, drops queued jobs,
wakes parked producers `.closed` and wakes the owner, and every taken slot is completed first-wins
with `StreamMailbox.closedError`. Repeated calls are idempotent; no state lock is held across the
`Mpsc` or `Task.Slot` calls, and no outstanding ticket is left unsettled.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def cancel {α β : Type} (mb : StreamMailbox α β) : IO Unit := do
  let impl := toImpl mb
  let taken ← impl.state.atomically do
    let st ← get
    match st.phase with
    | .cancelled => return none
    | _ =>
        set { st with phase := .cancelled, pending := ([] : List Nat), outstanding := ([] : List (Nat × LeanIn.Task.Slot (Except IO.Error β))) }
        return some st.outstanding
  match taken with
  | none => pure ()
  | some entries =>
      LaneHandoff.Mpsc.destroy impl.ring
      for entry in entries do
        let _ ← LeanIn.Task.Slot.complete entry.2 (.error closedError)
        pure ()

/-- **Abruptly destroy the mailbox.** Alias of `cancel`: claims cancellation once, destroys the ring
and settles every outstanding ticket first-wins with `StreamMailbox.closedError`. Idempotent.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def destroy {α β : Type} (mb : StreamMailbox α β) : IO Unit :=
  cancel mb

namespace Ticket

/-- **Await the job's result.** Delegates to `Task.Slot.await`: an already settled slot calls the
continuation inline with the recorded value, and a pending slot registers a waiter whose cancellation
watch is removed on settlement. The result is the owner's `Except IO.Error β`, or
`StreamMailbox.closedError` when cancellation settled the ticket first.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def await {β : Type} (t : Ticket β) : LeanIn.Task.Async (Except IO.Error β) :=
  LeanIn.Task.Slot.await (Ticket.toImpl t).slot

/-- **Read the job's result synchronously**, returning `none` until the slot is settled. Delegates to
`Task.Slot.value?` under the slot lock.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def value? {β : Type} (t : Ticket β) : IO (Option (Except IO.Error β)) :=
  LeanIn.Task.Slot.value? (Ticket.toImpl t).slot

end Ticket

namespace Job

/-- The job's producer payload. Pure; reads the payload stored in the job. -/
def payload {α β : Type} (j : Job α β) : α :=
  (Job.toImpl j).payload

/-- **Complete the job first-wins and release its outstanding entry.**

Calls `Task.Slot.complete` with `result` under the slot lock, which returns whether this call won and
delivers any taken waiters through each waiter's captured shared route when it wins. After the slot
call returns, the job's id is removed from the mailbox outstanding and pending lists under the state
lock (idempotent when absent, including when a concurrent cancellation already claimed the lists). That
order makes a concurrent `cancel` and `Job.complete` race first-wins on the slot: the first settlement
publishes its value and the second returns `false` or is ignored. `Job.complete` may run on the owner
lane or any other thread; waiters are delivered through their own captured route, not the caller's.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def complete {α β : Type} (job : Job α β) (result : Except IO.Error β) : IO Bool := do
  let impl := Job.toImpl job
  let won ← LeanIn.Task.Slot.complete impl.slot result
  removeOutstanding impl.state impl.id
  return won

end Job

end StreamMailbox

end LeanIn.Runtime

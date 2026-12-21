module

public import Std
public import LeanIn.Runtime.Clock


public section
/-!
# Cancellation scopes

`Scope` is the shared request-scope foundation: one cancellation token, the cancellation waits currently
registered under it, the child scopes, and the cleanup actions a request registered. A cancellation wait is the
single registration a parked suspension (a timer retirement or a VM effect's withdrawal) places with `addWait`;
cancellation sets the token and runs every registered wait once. The computation aborts at its next interpreter
step or through its suspension's cancellation path. `exit` runs the cleanup list exactly once, whether the
computation succeeded, raised, or aborted.

The representation is private. A caller can hold a `Scope` and hand it to the operations here, but cannot
construct one, read its fields, or reach the cancellation token. `cancelled?` reports the one bit an
interpreter's per-step check needs, and `scheduleCancel` binds the private token to a clock's timer; neither
hands the token out.
-/

namespace LeanIn.Runtime

/-- **A cancellation scope**: one token, the timers currently waiting under it, the child scopes, and the
cleanup actions a request registered. Cancellation sets the token and runs the registered timer retirements;
the computation aborts at its next interpreter step or at the timer it was parked on. `exit` runs the cleanup
list exactly once, whether the computation succeeded, raised, or aborted. -/
private structure ScopeState where
  /-- Live timers: identity and the action that retires one. -/
  waits : List (Nat × IO Unit) := []
  /-- Actions run once when the scope exits. -/
  exits : List (IO Unit) := []
  /-- Child cancel actions, cancelled with the parent. -/
  children : List (Nat × IO Unit) := []
  nextId : Nat := 0
  exited : Bool := false
  /-- The cancellation abort has been delivered; a late step or timer must not deliver a second. -/
  cancelDelivered : Bool := false

/-- The representation behind a `Scope`: its id, its cancellation token, the parent's state cell for
unregistering on exit, and its own state cell. Private: the public `Scope` below is the only type a caller
sees. -/
private structure ScopeImpl where
  id : Nat
  cancel : Task.Cancel
  /-- The parent's state cell, for unregistering on exit. -/
  parent : Option (Std.Mutex ScopeState)
  state : Std.Mutex ScopeState

/-- The operations behind a scope, kept in a private spec so the public type has no public eliminator: no
`cases` can reach the token, parent cell or state behind a scope. -/
private structure ScopeSpec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : ScopeImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → ScopeImpl

private def scopeSpecImpl : ScopeSpec where
  ty := ScopeImpl
  ofImpl := id
  toImpl := id

private opaque scopeSpec : ScopeSpec := scopeSpecImpl

/-- **A cancellation scope.** A token rather than a record: its representation is the private spec above, so a
caller can hold one and hand it to the operations here but cannot construct one, read its fields, or
pattern-match it. -/
def Scope : Type := scopeSpec.ty

private def Scope.ofImpl (s : ScopeImpl) : Scope := scopeSpec.ofImpl s
private def Scope.toImpl (s : Scope) : ScopeImpl := scopeSpec.toImpl s

namespace Scope

/-- **Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new : IO Scope := do
  let cancel ← Task.Cancel.new
  let state ← Std.Mutex.new ({} : ScopeState)
  return Scope.ofImpl { id := 0, cancel := cancel, parent := none, state := state }

/-- Register one cancellation wait for a parked suspension. The returned action removes that exact registration
(normal completion, or a retired suspension); it is idempotent and touches no other wait. `cancelNow` takes the
registered waits atomically, so a normal removal racing with the take either wins (the wait never runs) or
loses (the wait was already taken and runs once). A registration that a cancellation outruns is reconciled by
the registrant's post-registration `cancelled?` check (as `scheduleCancel` and the VM effects do), which runs
the same idempotent withdrawal path.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def addWait (s : Scope) (retire : IO Unit) : IO (IO Unit) := do
  let si := Scope.toImpl s
  let id ← si.state.atomically do
    let st ← get
    let id := st.nextId
    set { st with nextId := id + 1, waits := (id, retire) :: st.waits }
    return id
  return (si.state.atomically (modify (fun st => { st with waits := st.waits.filter (·.1 != id) })) : IO Unit)

/-- Register cleanup to run on the scope's single exit.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def onExit (s : Scope) (act : IO Unit) : IO Unit :=
  (Scope.toImpl s).state.atomically (modify (fun st => { st with exits := act :: st.exits }))

/-- Cancel: set the token, atomically take and clear the registered waits and children, run each wait once (its
action is idempotent and first-wins with its suspension's completion), then cancel the children. Their abort
continuations (or the interpreter's next step) deliver the abort; `exit` then runs cleanup once. A repeated call
finds no waits or children and is a no-op; `exit` drops any waits left for an exiting scope.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def cancelNow (s : Scope) : IO Unit := do
  let si := Scope.toImpl s
  Task.Cancel.set si.cancel
  let (waits, children) ← si.state.atomically do
    let st ← get
    set { st with waits := [], children := [] }
    return (st.waits.map (·.2), st.children.map (·.2))
  for retire in waits do retire
  for cancelChild in children do cancelChild

/-- Whether the scope's cancellation has been published. The token itself stays private: this is the one bit
an interpreter's per-step check needs.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def cancelled? (s : Scope) : IO Bool :=
  Task.Cancel.isSet (Scope.toImpl s).cancel

/-- Arm a timer under the scope's own cancellation token: the clock's timer carries the same token `cancelNow`
publishes, so a cancellation that lands before the timer is dequeued selects `onCancel` rather than leaving the
computation to abort at a later interpreter step. The timer's retirement is registered with the scope, so a
later `cancelNow` retires it; that registration is dropped before either continuation runs. A cancellation that
outpaced the registration retired nothing, so it is applied here — on this thread — which runs `onCancel` with
this timer's own reason.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def scheduleCancel (s : Scope) (clock : Clock) (d : Std.Time.Millisecond.Offset)
    (fire onCancel : IO Unit) : IO Unit := do
  let cancel := (Scope.toImpl s).cancel
  -- The retirement action is installed by this thread and read by the clock's fire (or by the cancel path),
  -- so the slot is mutex-guarded rather than a plain `IO.Ref`: the timer and a cancelling carrier can reach
  -- it from different threads.
  let unreg ← Std.Mutex.new ((Pure.pure () : IO Unit))
  let unregister : IO Unit := do
    let retire ← unreg.atomically do get
    retire
  let retire ← clock.scheduleCancel d cancel (do unregister; fire) (do unregister; onCancel)
  let retireWait ← s.addWait retire
  unreg.atomically do set retireWait
  -- A cancel that took the wait list before this registration still owns the token.
  if ← Task.Cancel.isSet cancel then retire

/-- A child scope: it is cancelled with its parent and unregisters itself when it exits.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def child (p : Scope) : IO Scope := do
  let pi := Scope.toImpl p
  let c ← Scope.new
  let ci := Scope.toImpl c
  let id ← pi.state.atomically do
    let st ← get
    let id := st.nextId
    set { st with nextId := id + 1, children := (id, c.cancelNow) :: st.children }
    return id
  return Scope.ofImpl { ci with id := id, parent := some pi.state }

/-- First request for the cancellation abort. False once one was delivered, so a step and a timer cannot both
run the abort continuation.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def claimCancel (s : Scope) : IO Bool := do
  (Scope.toImpl s).state.atomically do
    let st ← get
    if st.cancelDelivered then return false
    set { st with cancelDelivered := true }
    return true

/-- Run the cleanup list once and drop any waits still registered. A second call, whether from another
terminal path or an explicit call, does nothing.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def exit (s : Scope) : IO Unit := do
  let si := Scope.toImpl s
  let exits? ← si.state.atomically do
    let st ← get
    if st.exited then return none
    set { st with exited := true, waits := [], children := [] }
    return some st.exits
  match exits? with
  | none => pure ()
  | some exits =>
      for act in exits do act
      match si.parent with
      | none => pure ()
      | some p =>
          p.atomically (modify (fun st => { st with children := st.children.filter (·.1 != si.id) }))

end Scope

namespace Drain

/-- How a `Drain.close` episode ended. -/
inductive CloseKind where
  | closed
  | timedOut
  | aborted
  deriving BEq, Repr

/-- The counted outcome of a `Drain.close` episode: the kind the first close claimed, the number of
tickets admitted, the number settled first-wins, the number of unsettled tickets for which a timeout or
abort policy requested cancellation, and the number of cancel actions that threw. -/
structure Report where
  kind : CloseKind
  accepted : Nat
  settled : Nat
  cancelRequested : Nat
  cancelFailures : Nat
  deriving BEq, Repr

/-- The terminal policy supplied to `Drain.close`: wait for all accepted tickets to settle, cancel any
still-unsettled tickets after the supplied clock's deadline, or cancel them immediately. -/
inductive Policy where
  | settle
  | cancelAfter (clock : Clock) (after : Std.Time.Millisecond.Offset)
  | abort

end Drain

/-- The episode state shared by a drain, its tickets and its close waiters, all under one lock. -/
private structure DrainState where
  /-- Whether admission is still open. `stopAccepting` and `close` clear it. -/
  admitting : Bool := true
  /-- Tickets admitted so far. -/
  accepted : Nat := 0
  /-- Tickets whose first `Ticket.settle` claimed settlement. -/
  settled : Nat := 0
  /-- Unsettled tickets for which timeout/abort requested cancellation. -/
  cancelRequested : Nat := 0
  /-- Cancel actions that threw `IO.Error`. -/
  cancelFailures : Nat := 0
  /-- Cancel actions taken by a timeout/abort trigger and not yet returned. -/
  cancelActionsOutstanding : Nat := 0
  /-- Unsettled tickets, keyed by ticket identity, each carrying its one-shot cancel action. The map holds
  only unsettled tickets: `Drain.admit` inserts in expected O(1) and `Drain.Ticket.settle` checks and erases
  in expected O(1), so there is no separate ticket-order list and no unbounded order memory. A timeout/abort
  takes the live entries' actions once and sorts their ids descending (expected O(n log n)) solely on that
  path; settled entries are erased and their settled order is not retained. -/
  tickets : Std.HashMap Nat (Option (IO Unit)) := {}
  /-- The next ticket identity. -/
  nextTicketId : Nat := 0
  /-- Whether the first `close` claimed the terminal policy. -/
  closeClaimed : Bool := false
  /-- The terminal kind once decided. `none` while a `.settle`/`.cancelAfter` close is still waiting for
  every accepted ticket to settle. -/
  kind : Option Drain.CloseKind := none
  /-- Whether the terminal report has been published into the report cell. -/
  reportPublished : Bool := false
  /-- The shared delivery route captured from the first close's step, used to resolve the report cell from
  whichever thread drives terminal completion. -/
  sharedPush : Option (Task.Item → BaseIO Unit) := none
  /-- The cancel token of a `.cancelAfter` deadline timer, when one was armed or about to be armed. -/
  deadlineCancel : Option Task.Cancel := none
  /-- Whether completion won the `.cancelAfter` timer race. -/
  deadlineWon : Bool := false
  /-- The retirement action returned by the clock's `scheduleCancel`, until completion takes it. -/
  deadlineRetire : Option (IO Unit) := none

/-- The value-level effects a state transition asks the caller to run outside the episode lock: cancel
actions, timer retirement, and the terminal report publication. -/
private structure DrainEffects where
  cancels : List (IO Unit) := []
  deadlineCancel : Option Task.Cancel := none
  retire : Option (IO Unit) := none
  finalize : Option Drain.Report := none
  push : Option (Task.Item → BaseIO Unit) := none

private structure DrainImpl where
  state : Std.Mutex DrainState
  reportCell : Task.Join Drain.Report

private structure DrainSpec where
  ty : Type
  ofImpl : DrainImpl → ty
  toImpl : ty → DrainImpl

private def drainSpecImpl : DrainSpec where
  ty := DrainImpl
  ofImpl := id
  toImpl := id

private opaque drainSpec : DrainSpec := drainSpecImpl

/-- **An opaque drain combinator episode.** Produced only by `Drain.new`; admission, stopping, policy close
and counted outcomes go through the operations below. -/
def Drain : Type := drainSpec.ty

private structure DrainTicketImpl where
  drain : DrainImpl
  id : Nat

private structure DrainTicketSpec where
  ty : Type
  ofImpl : DrainTicketImpl → ty
  toImpl : ty → DrainTicketImpl

private def drainTicketSpecImpl : DrainTicketSpec where
  ty := DrainTicketImpl
  ofImpl := id
  toImpl := id

private opaque drainTicketSpec : DrainTicketSpec := drainTicketSpecImpl

/-- The terminal report, if the episode is complete and its cancel-action batch has finished, with the route
needed to publish it. -/
private def drainMaybeFinish (s : DrainState) :
    DrainState × Option (Drain.Report × Option (Task.Item → BaseIO Unit)) :=
  match s.kind, s.reportPublished with
  | some k, false =>
      if s.settled == s.accepted && s.cancelActionsOutstanding == 0 then
        let r : Drain.Report :=
          { kind := k, accepted := s.accepted, settled := s.settled,
            cancelRequested := s.cancelRequested, cancelFailures := s.cancelFailures }
        ({ s with reportPublished := true }, some (r, s.sharedPush))
      else (s, none)
  | _, _ => (s, none)

/-- Fold a possible terminal completion into the transition's effects. -/
private def drainFinish (s : DrainState) (fx : DrainEffects) : DrainState × DrainEffects :=
  let (s', fin?) := drainMaybeFinish s
  match fin? with
  | some (r, push?) => (s', { fx with finalize := some r, push := push? })
  | none => (s', fx)

/-- Take the one-shot cancel action of every unsettled ticket and count the cancellations requested under
the lock. The live entries are visited once; each carried action is cleared to `none` in the map while the
entry stays until its ticket settles. Actions are returned newest-first (ticket ids descending) and run
outside the lock, so the descending-id sort is paid only on this timeout/abort path. -/
private def drainTakeCancels (s : DrainState) : DrainState × List (IO Unit) :=
  let (tickets', taken) :=
    s.tickets.fold
      (fun (m, acc) id cancel =>
        match cancel with
        | some act => (m.insert id none, (id, act) :: acc)
        | none => (m, acc))
      (s.tickets, [])
  let acts := (taken.mergeSort (fun a b => a.1 > b.1)).map Prod.snd
  let n := acts.length
  ({ s with tickets := tickets',
             cancelRequested := s.cancelRequested + n,
             cancelActionsOutstanding := s.cancelActionsOutstanding + n }, acts)

/-- The refusal `Drain` reports when its terminal report has no delivery route for its waiters. -/
def drainNoDeliveryRouteMessage : String :=
  "Drain: the terminal report has no delivery route for its waiters; close the Drain from a runtime step in an executor context so the report can be delivered instead of from a standalone IO action"

private def drainResolveReport (reportCell : Task.Join Drain.Report)
    (push? : Option (Task.Item → BaseIO Unit)) (r : Drain.Report) : IO Unit :=
  match push? with
  | some push => Task.Join.resolveFirst reportCell push r
  | none => throw (IO.userError drainNoDeliveryRouteMessage)

/-- Run a transition's outside-lock effects in order: stop the deadline timer when completion won, run the
requested cancel actions one by one with failure accounting, and publish the terminal report when the
episode is complete. -/
private def drainRunEffects (impl : DrainImpl) (fx : DrainEffects) : IO Unit := do
  if let some tok := fx.deadlineCancel then Task.Cancel.set tok
  if let some retire := fx.retire then retire
  for act in fx.cancels do
    let failed ← try
        act
        pure false
      catch _ => pure true
    let fin? ← impl.state.atomically do
      let s ← get
      let outstanding := if s.cancelActionsOutstanding > 0 then s.cancelActionsOutstanding - 1 else 0
      let s1 := { s with cancelActionsOutstanding := outstanding,
                         cancelFailures := if failed then s.cancelFailures + 1 else s.cancelFailures }
      let (s2, fin?) := drainMaybeFinish s1
      set s2
      return fin?
    match fin? with
    | some (rep, push?) => drainResolveReport impl.reportCell push? rep
    | none => pure ()
  match fx.finalize with
  | some rep => drainResolveReport impl.reportCell fx.push rep
  | none => pure ()

/-- The deadline fire of a `.cancelAfter` close: if completion already claimed the episode, return without
changing anything; if completion raced to all-settled, close `.closed`; otherwise claim `.timedOut`, request
cancellation of every still-unsettled ticket once, and wait for their settlements. -/
private def drainDeadlineFire (impl : DrainImpl) : IO Unit := do
  let fx ← impl.state.atomically do
    let s ← get
    if s.reportPublished then
      return ({} : DrainEffects)
    else
      match s.kind with
      | some _ => return ({} : DrainEffects)
      | none =>
          if s.settled == s.accepted then
            let oldRetire := s.deadlineRetire
            let s1 := { s with kind := some .closed, deadlineWon := true, deadlineRetire := none }
            let (s2, fx) := drainFinish s1 { deadlineCancel := s.deadlineCancel, retire := oldRetire }
            set s2
            return fx
          else
            let s1 := { s with kind := some .timedOut }
            let (s2, cancels) := drainTakeCancels s1
            let (s3, fx) := drainFinish s2 { cancels := cancels }
            set s3
            return fx
  drainRunEffects impl fx

namespace Drain

private def ofImpl (i : DrainImpl) : Drain := drainSpec.ofImpl i
private def toImpl (d : Drain) : DrainImpl := drainSpec.toImpl d

/-- **An opaque drain ticket.** Produced only by an accepted `Drain.admit`; its sole operation is
`Drain.Ticket.settle`. -/
def Ticket : Type := drainTicketSpec.ty

namespace Ticket

private def ofImpl (i : DrainTicketImpl) : Ticket := drainTicketSpec.ofImpl i
private def toImpl (t : Ticket) : DrainTicketImpl := drainTicketSpec.toImpl t

/-- **Settle this ticket first-wins.** The first call under the episode lock claims settlement by checking
and erasing its ticket in the live map (expected O(1), no scan of other tickets), counts it once, decrements
the outstanding count once and wakes a close waiting on it, returning `true`; every later call finds no
entry, returns `false` and changes no count.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def settle (t : Ticket) : IO Bool := do
  let impl := Ticket.toImpl t
  let core := impl.drain
  let (won, fx) ← core.state.atomically do
    let s ← get
    if !(s.tickets.contains impl.id) then
      return (false, ({} : DrainEffects))
    else
      let s1 := { s with tickets := s.tickets.erase impl.id,
                         settled := s.settled + 1 }
      let (s2, fx0) :=
        if s1.closeClaimed && s1.kind.isNone && s1.settled == s1.accepted then
          let oldRetire := s1.deadlineRetire
          let sA := { s1 with kind := some .closed,
                              deadlineWon := s1.deadlineCancel.isSome || s1.deadlineWon,
                              deadlineRetire := none }
          let fx : DrainEffects :=
            if s1.deadlineCancel.isSome then
              { deadlineCancel := s1.deadlineCancel, retire := oldRetire }
            else
              {}
          (sA, fx)
        else (s1, {})
      let (s3, fx1) := drainFinish s2 fx0
      set s3
      return (true, fx1)
  drainRunEffects core fx
  return won

end Ticket

/-- What `Drain.admit` returns: an accepted ticket, or the named refusal `.refused` when admission has
stopped or closed. A refused call counts nothing and registers no cancel action. -/
inductive Admission where
  | accepted (ticket : Ticket)
  | refused

/-- **Create an open drain episode** with zero accepted items and its terminal report cell empty.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new : IO Drain := do
  let state ← Std.Mutex.new ({} : DrainState)
  let reportCell ← (Task.Join.new : IO (Task.Join Report))
  return Drain.ofImpl { state := state, reportCell := reportCell }

/-- **Admit one item atomically.** Under the episode lock, if admission is open it accepts: the accepted
count increments and the ticket's one cancel action is registered in the live map (expected O(1)), returning
`.accepted ticket`. Otherwise it returns the named refusal `.refused`, counting nothing and registering no
action. Acceptance is atomic with respect to `stopAccepting` and `close`, so a just-returned accepted ticket
is always counted. The map holds only unsettled tickets; settling erases the entry.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def admit (d : Drain) (onCancel : IO Unit) : IO Admission := do
  let impl := Drain.toImpl d
  let ticketId? ← impl.state.atomically do
    let s ← get
    if !s.admitting then
      return (none : Option Nat)
    else
      let id := s.nextTicketId
      set { s with accepted := s.accepted + 1, nextTicketId := id + 1,
                    tickets := s.tickets.insert id (some onCancel) }
      return (some id)
  match ticketId? with
  | some id => return .accepted (Ticket.ofImpl { drain := impl, id := id })
  | none => return .refused

/-- **Stop accepting new work.** Idempotent: clears admission so later `admit` calls return `.refused`. It
does not cancel or wait for already-accepted items.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def stopAccepting (d : Drain) : IO Unit :=
  (Drain.toImpl d).state.atomically (modify (fun s => { s with admitting := false }))

/-- **Close the episode under the supplied policy.** First-wins and idempotent: the first call stops
admission, claims the terminal policy once and owns the terminal wait/cancellation work; any later call
(any policy) awaits and returns the same report. `.settle` waits until every accepted ticket settles and
reports `.closed`. `.cancelAfter clock after` waits on only the supplied clock's deadline: completion before
the deadline retires the timer and reports `.closed` with no cancel requests; the deadline wins by
requesting cancellation once for each still-unsettled ticket and then waiting for every settlement, reporting
`.timedOut`. `.abort` requests cancellation once for each still-unsettled ticket immediately and reports
`.aborted`. Cancel actions run outside the episode lock so they may settle their own tickets; a cancel action
that throws `IO.Error` is caught and counted in `cancelFailures` without settling its ticket or aborting the
close, so an uncancellable item keeps the close waiting until its own `Ticket.settle` arrives. The returned
report always has `settled == accepted`.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def close (d : Drain) (policy : Policy) : Task.Async Report :=
  ⟨fun k ctx => do
    let impl := Drain.toImpl d
    let sharedPush : Task.Item → BaseIO Unit := ctx.resumeShared
    let deadlineToken ← Task.Cancel.new
    let claimedResult :
        Bool × Option (Clock × Std.Time.Millisecond.Offset × Task.Cancel) × DrainEffects ←
      impl.state.atomically do
        let s ← get
        if s.closeClaimed then
          return (false, (none : Option (Clock × Std.Time.Millisecond.Offset × Task.Cancel)),
                  ({} : DrainEffects))
        else
          let s0 := { s with admitting := false, closeClaimed := true, sharedPush := some sharedPush }
          match policy with
          | .settle =>
              let s1 := if s0.settled == s0.accepted then { s0 with kind := some .closed } else s0
              let (s2, fx) := drainFinish s1 {}
              set s2
              return (true, none, fx)
          | .abort =>
              let s1 := { s0 with kind := some .aborted }
              let (s2, cancels) := drainTakeCancels s1
              let (s3, fx) := drainFinish s2 { cancels := cancels }
              set s3
              return (true, none, fx)
          | .cancelAfter clock after =>
              if s0.settled == s0.accepted then
                let s1 := { s0 with kind := some .closed }
                let (s2, fx) := drainFinish s1 {}
                set s2
                return (true, none, fx)
              else
                set { s0 with deadlineCancel := some deadlineToken }
                return (true, some (clock, after, deadlineToken), {})
    let (_, arm?, fx) := claimedResult
    match arm? with
    | some (clock, after, token) =>
        let retire ← clock.scheduleCancel after token (drainDeadlineFire impl) (pure ())
        let retireNow ← impl.state.atomically do
          let s ← get
          if s.deadlineWon || s.kind.isSome then
            set { s with deadlineRetire := none }
            return true
          else
            set { s with deadlineRetire := some retire }
            return false
        if retireNow then
          Task.Cancel.set token
          retire
    | none => pure ()
    drainRunEffects impl fx
    match ← impl.reportCell.value? with
    | some r => k r ctx
    | none => Task.Join.onReady impl.reportCell ctx k⟩

end Drain

end LeanIn.Runtime

end

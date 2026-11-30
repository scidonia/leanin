module

public import LeanIn.Async
public import LeanIn.Async.Op
public import LeanIn.Task.Sync


public section
/-!
# A service shell over the closeable channel and the outstanding-work wait

A service accepts a request, runs one handler machine for it, observes the handler's result, publishes that
result, and counts the whole unit — the handler and its publication — so a drain waits for everything it
accepted. This module is the shell; the handler is the application's, written as a compiled `async def` machine
or as an `IO` function through the explicit bridge.

**The accepted-payload proof.** `Accepted α` has a private constructor, so a value of it exists only where the
shell minted one: `Service.accept` mints the proof for the request it accepted and the handler receives that
same value. Nothing downstream can fabricate an accepted request or substitute a different payload.

**Counting.** `accept` adds one unit to the `WaitGroup` *before* handing the request to the dispatch channel, so a
queued request is outstanding work even before its handler starts. The unit is done exactly once: after the
publication completes, after a handler failure, or at the moment the entry is cancelled. `drain` closes the
accepted channel — refused sends report `closed` to their caller, never a silent drop — and waits for the group.
A queued request is still processed: the dispatcher drains the channel before it observes the close.

**Cancellation.** Every entry carries a stop handle (`Task.Task Unit`), visible to the handler on its accepted
request. `Entry.cancel` settles the unit immediately, so drain stops waiting for it, and resolves the stop
handle, which is what a stop-aware operation (a transport read, a request/reply) uses to return. A handler that
ignores its stop handle keeps running; its later completion is dropped, and drain does not wait for it. An entry
whose answer is already being published cannot be cancelled (`cancel` returns `false`); bytes already sent
stand.

**Publication.** A handler's result is not published by the handler: the shell starts the supplied `publish`
computation and done-counts the entry only after that computation completes. A publish failure goes to the
fault channel and still done-counts. A handler failure goes to the fault channel and done-counts without
publishing an answer.

**Two handler constructors.** `Handler.machine` takes the generated `run` shape with the executor's inject
supplied — a compiled machine. `Handler.io` is the compatibility bridge: the `IO` action runs as the body of one
executor step on the dispatcher's carrier, so it **blocks that carrier until it returns**, is not interrupted by
cancellation (the stop handle is advisory; the body may poll it), and is counted and waited for like a machine.
Both constructors publish through the same path and report failures through the same fault channel.
-/

namespace LeanIn.Async.Service

/-- What the handler is given: the accepted payload and the stop handle of the entry that owns it. -/
structure Request (Req : Type) where
  /-- The payload the service accepted. -/
  payload : Req
  /-- Resolved by `Entry.cancel`; an operation that takes a stop handle returns when it is resolved. -/
  stop : LeanIn.Task.Task Unit

/-- **An accepted request.** The constructor is private, so the only values of this type are the ones
`Service.accept` mints for a request it took; a handler can rely on the payload being the accepted one. -/
structure Accepted (α : Type) where
  private mk ::
  /-- The accepted value. -/
  payload : α

/-- The shell's fault channel: a handler failure and a publication failure are distinct causes. -/
inductive Fault (ε : Type) where
  /-- The handler's completion delivered an `IO.Error`. -/
  | handler (error : IO.Error)
  /-- The publication computation failed. -/
  | publish (error : ε)

/-- The lifecycle of one accepted entry. `running` admits cancellation; `publishing` does not. -/
inductive EntryPhase where
  | running
  | publishing
  | done
  | cancelled
  deriving BEq, Repr

/-- Per-entry bookkeeping. Public so `Entry` can carry it; the shell is its only writer. -/
structure EntryState where
  phase : EntryPhase := .running
  settled : Bool := false

/-- One accepted request's handle. `cancel` is its public operation; the fields exist so the shell can settle
and cancel it. -/
structure Entry where
  private mk ::
  /-- The accept order, for diagnostics. -/
  id : Nat
  /-- The stop handle the handler sees; resolving it is what a cancellation does. -/
  stop : LeanIn.Task.Task Unit
  /-- The shell's own bookkeeping. -/
  private state : IO.Ref EntryState

/-- The dispatch channel's element: the accepted request travels with the entry whose completion and
cancellation the shell tracks. The handler never sees this pairing. -/
structure Handoff (Req : Type) where
  entry : Entry
  accepted : Accepted (Request Req)

/-- The generated machine `run` shape, with the executor's inject supplied by the shell. -/
abbrev Runner (Req Res : Type) :=
  (LeanIn.Task.Item → BaseIO Unit) → Accepted (Request Req) → LeanIn.Async.Completion Res → IO Unit

/-- A handler: a compiled machine's runner, or the `IO` bridge. -/
structure Handler (Req Res : Type) where
  run : Runner Req Res

namespace Handler

/-- **A compiled machine handler.** `f` calls the machine's generated `run`, passing the shell's inject and
closing over the carried value and parameters; the machine's `Completion.done`/`fail` are the shell's. -/
def machine (f : Runner Req Res) : Handler Req Res := ⟨f⟩

/-- **The `IO` compatibility bridge.** The action runs as one executor step, blocking the dispatcher's carrier
until it returns; it is not interrupted by cancellation, and drain counts it and waits for it. A thrown
`IO.Error` is delivered to the handler's failure channel. -/
def io (f : Accepted (Request Req) → IO Res) : Handler Req Res :=
  ⟨fun _push acc done => do
    let r : Except IO.Error Res ←
      try
        pure (.ok (← f acc))
      catch e =>
        pure (.error e)
    match r with
    | .ok v => done.done v
    | .error e => done.fail e⟩

end Handler

/-- **The service shell.** Created by `new`; `accept` submits a request, `drain` stops accepting and waits for
every accepted handler and its publication, and `Entry.cancel` retires one accepted entry early. -/
structure Service (Req Res ε : Type) where
  handler : Handler Req Res
  publish : Res → LeanIn.Task.EAsync ε Unit
  onFault : Fault ε → IO Unit
  push : LeanIn.Task.Item → BaseIO Unit
  accepted : LeanIn.Task.Sync.Channel (Handoff Req)
  pending : LeanIn.Task.Sync.WaitGroup
  ids : IO.Ref Nat
  /-- Whether the dispatcher was started, so `accept` and `start` together start exactly one. -/
  started : IO.Ref Bool

/-- **Settle one entry exactly once.** The first of handler completion, publication completion, failure, or
cancellation settles; every later attempt is ignored. The wait-group unit added by `accept` is done here. -/
private def settle {Req Res ε : Type} (s : Service Req Res ε) (e : Entry) : IO Bool := do
  let claim ← e.state.modifyGet fun st =>
    if st.settled then (false, st) else (true, { st with settled := true })
  if !claim then return false
  LeanIn.Task.Sync.WaitGroup.done s.pending
  return true

/-- **Cancel an accepted entry.** Succeeds only while the handler is running: the unit is settled immediately
(so drain no longer waits for it), the stop handle is resolved with `()`, and a stop-aware operation returns.
Returns `false` once the answer is being published or the entry has finished; an answer already going out
cannot be withdrawn. -/
def Entry.cancel {Req Res ε : Type} (s : Service Req Res ε) (e : Entry) : IO Bool := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .running => (true, { st with phase := .cancelled })
    | _ => (false, st)
  if !claim then return false
  LeanIn.Task.Task.cancel e.stop s.push ()
  let _ ← settle s e
  return true

/-- A handler failure: the fault is reported and the unit settled without any answer. A completion for an entry
that was cancelled (or already finished) is dropped. -/
private def finishFail {Req Res ε : Type} (s : Service Req Res ε) (e : Entry) (err : IO.Error) : IO Unit := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .running => (true, { st with phase := .done })
    | _ => (false, st)
  if !claim then return
  let _ ← settle s e
  s.onFault (.handler err)

/-- A handler result: start the publication computation, and settle only after it completes. A publish failure
is reported on the fault channel and settles too; a result for a cancelled entry is dropped. -/
private def finishOk {Req Res ε : Type} (s : Service Req Res ε) (e : Entry) (res : Res) : IO Unit := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .running => (true, { st with phase := .publishing })
    | _ => (false, st)
  if !claim then return
  LeanIn.Async.awaitOp s.push (s.publish res) (fun r => do
    e.state.modify fun st => { st with phase := .done }
    let _ ← settle s e
    match r with
    | .ok () => pure ()
    | .error err => s.onFault (.publish err))

/-- One handler machine on the dispatcher's carrier. The machine may suspend; its completion callbacks settle
the entry. -/
private def runEntry {Req Res ε : Type} (s : Service Req Res ε) (acc : Accepted (Request Req))
    (e : Entry) : LeanIn.Task.Async Unit :=
  LeanIn.Task.Async.ofIO do
    -- A handler's own `run` can throw before it registers a completion (an `IO` leaf in its first step, a
    -- malformed machine). The shell is the boundary: settle the entry and report it rather than leaving the
    -- accepted unit stranded and the failure observed by nobody.
    try
      s.handler.run s.push acc
        { done := fun res => finishOk s e res
          fail := fun err => finishFail s e err }
    catch err =>
      finishFail s e err

/-- The dispatcher: one handler machine per accepted request, until the channel is closed and drained. -/
private partial def loop {Req Res ε : Type} (s : Service Req Res ε) : LeanIn.Task.Async Unit := do
  match ← LeanIn.Task.Sync.Channel.recv s.accepted with
  | .value h =>
      let _ ← LeanIn.Task.Async.spawn (runEntry s h.accepted h.entry)
      loop s
  | .closed => return ()
  | .empty =>
      -- A blocking receive reports only `.value` or `.closed`; reaching `empty` means the primitive changed
      -- under this shell. Fail loudly rather than spin the dispatcher.
      LeanIn.Task.Async.ofIO
        (throw (IO.userError "Service.loop: a blocking receive reported an empty open channel"))

/-- Build a service. `cap` is the dispatch channel's capacity; zero is refused by the channel. `publish` is the
response publication, counted with the handler that produced its result; `onFault` receives handler and
publication failures. -/
def new {Req Res ε : Type} (handler : Handler Req Res)
    (publish : Res → LeanIn.Task.EAsync ε Unit) (onFault : Fault ε → IO Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) (cap : Nat) : IO (Service Req Res ε) := do
  return {
    handler := handler
    publish := publish
    onFault := onFault
    push := push
    accepted := ← LeanIn.Task.Sync.Channel.new (Handoff Req) cap
    pending := ← LeanIn.Task.Sync.WaitGroup.new
    ids := ← IO.mkRef 0
    started := ← IO.mkRef false }

/-- **Start the dispatcher**, exactly once. Returns the dispatcher's handle the first time and `none` after;
`accept` starts it too, so a caller never has to. The handle resolves after `drain` closes the channel and the
dispatcher has drained it. Cancelling the handle stops the dispatcher from taking further handoffs but does not
settle entries already queued: drain would then wait for work no one starts, so cancel it only once nothing is
accepted. -/
def start {Req Res ε : Type} (s : Service Req Res ε) :
    LeanIn.Task.Async (Option (LeanIn.Task.Task Unit)) := do
  let first ← LeanIn.Task.Async.ofIO
    (s.started.modifyGet fun b => if b then (false, b) else (true, true))
  if first then
    let h ← LeanIn.Task.Async.spawn (loop s)
    return some h
  else return none

/-- What an accept did: the entry that can be cancelled, a refusal because the dispatch queue is full, or a
refusal because the service is draining. -/
inductive AcceptResult where
  | accepted (entry : Entry)
  | full
  | closed

/-- **Accept a request.** The unit is counted before the handoff, so a queued request is outstanding work. The
handoff is a non-parking send: a full dispatch queue reports `full` and a draining service reports `closed`, and
both roll the unit back. Neither path suspends between counting and the handoff, so a cancelled accepting
computation cannot leave a counted request that was never handed over. A successful accept starts the dispatcher
if it is not running. -/
def accept {Req Res ε : Type} (s : Service Req Res ε) (req : Req) : LeanIn.Task.Async AcceptResult := do
  let built ← LeanIn.Task.Async.ofIO do
    let id ← s.ids.modifyGet fun n => (n, n + 1)
    let cell ← LeanIn.Task.Join.new (α := Unit)
    let token ← LeanIn.Task.Cancel.new
    let stop : LeanIn.Task.Task Unit := ⟨cell, token⟩
    let state ← IO.mkRef ({} : EntryState)
    let entry : Entry := ⟨id, stop, state⟩
    let accepted : Accepted (Request Req) := ⟨{ payload := req, stop := stop }⟩
    return (entry, Handoff.mk entry accepted)
  let entry := built.1
  LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.WaitGroup.add s.pending)
  match ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.trySend s.accepted built.2 s.push) with
  | .sent =>
      let _ ← start s
      return .accepted entry
  | .closed =>
      LeanIn.Task.Async.ofIO do
        entry.state.set { phase := .cancelled }
        let _ ← settle s entry
      return .closed
  | .full =>
      LeanIn.Task.Async.ofIO do
        entry.state.set { phase := .cancelled }
        let _ ← settle s entry
      return .full

/-- **Drain.** Stop accepting, let the dispatcher process what was already queued, and wait until every
accepted handler and every response publication has finished. An entry cancelled before its answer was
published is already settled, so drain does not wait for it. -/
def drain {Req Res ε : Type} (s : Service Req Res ε) : LeanIn.Task.Async Unit := do
  LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close s.accepted)
  LeanIn.Task.Sync.WaitGroup.wait s.pending

/-- The outstanding accepted units, for a diagnostic or a drain decision. Never parks. -/
def outstanding {Req Res ε : Type} (s : Service Req Res ε) : IO Nat :=
  LeanIn.Task.Sync.WaitGroup.pending s.pending

end LeanIn.Async.Service

end

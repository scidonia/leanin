module

public import LeanIn.Async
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

**Initial entry placement is best effort.** The dispatcher starts each accepted request's handler machine with
`LeanIn.Task.Async.spawn`, which enqueues the child's first step through the *receiving step's* local route: the
new task takes that carrier's LIFO slot, and a task the slot already held is displaced into that worker's ring.
A thief can take a ring item, but not the slot. If a slot remains occupied when its LIFO polling allowance expires,
the executor flushes it to the shared inject, where an ordinary take by any carrier may consume it. Thus an entry
may run on another carrier through a ring steal or shared-inject take; neither path selects a worker. That is the
whole guarantee: no round-robin, no fairness, no N-on-N distribution (one entry per carrier) and no
per-subscription order, and a caller that needs an entry on a particular carrier must build that policy itself.

**The entry's carrier capability.** When an entry's handler first fires, the shell mints that entry's `Local`
from the firing step's recorded-owner route (`Ctx.ownerWake?`): the entry carrier's foreign-safe pinned-lane
push. A compiled handler that resumes through `Local.onOwner` keeps its own continuations on the entry's
carrier, even when a shared serving push completes the pending computation on another carrier. The capability
follows the carrier that actually fires the entry, not a worker selected for it: it is continuation affinity,
and it neither pins the entry's first step nor repairs the best-effort placement above.

**Two handler constructors, and a second service.** `Handler.machine` takes the generated `run` shape with the
executor's inject supplied — a compiled machine on the **shared-resume** path: its own continuations resume on
whichever carrier completes a pending computation. `Handler.io` is the compatibility bridge: the `IO` action
runs as the body of the entry's first executor step on whichever carrier
takes it: the dispatcher can run it from its local LIFO slot; a thief can take
it from the ring after displacement; and any carrier can take it from the shared
inject after the slot's LIFO allowance expires. It **blocks that carrier until
it returns**; on the dispatcher's carrier, the dispatch loop takes no further
handoff until the action returns, so admission backs up behind the dispatch
capacity. Cancellation does not interrupt it (the stop handle is advisory; the
body may poll it): a successful `Entry.cancel` settles the entry's unit
immediately, so drain may return while the synchronous action is still running.
Both are built into the ordinary `Service` by `Service.new`, publish through the same
path, and report failures through the same fault channel.

**The affine service.** `Handler.machineLocal` builds a `LocalHandler` instead: a body that is handed the
entry's capability when it fires, and that resumes its own continuations through `Local.onOwner`.
`Service.newLocal` builds that handler into a separate `LocalService`, which runs every entry on that route and
shares the ordinary service's lifecycle. A `LocalHandler` is not a `Handler` and a `LocalService` is not a
`Service`: the affine path is entered by choosing them, so a caller that builds `Handler.machine` or
`Service.new` — or that accepts through `Service.accept` — stays on the shared-resume path and is **not**
affine.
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

/-- The capability's private implementation: the entry carrier's foreign-safe pinned-lane push. -/
private structure LocalImpl where
  /-- Deliver one item to the entry's carrier, through the carrier's foreign-safe pinned lane. -/
  push : LeanIn.Task.Item → BaseIO Unit

namespace Local

/-- The capability's private spec: the type a `Local` has, and the conversions between that type and the
implementation. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap an implementation the shell minted. -/
  ofImpl : LocalImpl → ty
  /-- Unwrap a value for an operation inside this file. -/
  toImpl : ty → LocalImpl

private def specImpl : Spec where
  ty := LocalImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Local

/-- **An entry's carrier capability.** Minted by the shell when the entry's handler first fires, from that
step's recorded-owner route (`Ctx.ownerWake?`): the entry carrier's foreign-safe pinned-lane push. A completion
another carrier delivers can therefore put the handler's own continuation back on the entry's carrier. It
records the carrier that actually fired the entry, not one chosen for it — the first step's carrier is the local
spawn's best-effort placement — so this is continuation affinity and no placement promise.

The type is the private spec's, so it has no public eliminator: a `cases` or recursor over a `Local` reaches
neither the push behind it nor any other way to deliver an item, and `Local.onOwner` is the only operation this
file exposes on one. A `LocalHandler` receives the capability and hands it to `Local.onOwner`, the supported
resume route. A context built outside the runtime records no owner, and the capability then falls back to the
service's shared inject — the item is still delivered, but that context promises no carrier. -/
def Local : Type := (Local.spec).ty

namespace Local

/-- The capability minted from a carrier's foreign-safe pinned-lane push. Private: only this file mints one. -/
private def ofPush (push : LeanIn.Task.Item → BaseIO Unit) : Local :=
  (Local.spec).ofImpl ⟨push⟩

/-- **Await a pending computation and resume on the handler's carrier.** The capability delivers the awaited
computation's result to its carrier rather than running the continuation on whichever thread completed the
computation:

```lean
let answer : ByteArray := await (LeanIn.Async.awaitOp push (Local.onOwner l op))
```

The outer `LeanIn.Async.awaitOp` is the form the `async` generator classifies; `Local.onOwner` is ordinary
elaboration of that call's second argument. It routes the continuation, not the waiter: the pending
computation's own registration and wake path is unchanged. -/
def onOwner {α : Type} (l : Local) (op : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun resume ctx =>
    let impl := (Local.spec).toImpl l
    op.step (fun v ctx' =>
      impl.push (LeanIn.Task.Item.ofDeferred ctx' (fun ctx'' => resume v ctx''))) ctx⟩

end Local

/-- The generated machine `run` shape, with the executor's inject supplied by the shell. -/
abbrev Runner (Req Res : Type) :=
  (LeanIn.Task.Item → BaseIO Unit) → Accepted (Request Req) → LeanIn.Async.Completion Res → IO Unit

/-- A handler: a compiled machine's runner, or the `IO` bridge, on the **shared-resume** path. The structure
has this one field and no others, so both `{ run := f }` and `⟨f⟩` construct it; the affine path is a
`LocalHandler`, which only `Service.newLocal` accepts. -/
structure Handler (Req Res : Type) where
  /-- Run one entry. Non-affine: a continuation of the handler resumes on whichever carrier completes its
  pending computation. -/
  run : Runner Req Res

/-- **A handler on the affine path.** The body is handed the entry's capability when it fires and resumes its
own continuations through `Local.onOwner`, so they stay on that carrier. Built by `Handler.machineLocal` and
accepted by `Service.newLocal`; a `Handler` is not this type, so a caller chooses the route by choosing the
type rather than a flag. -/
structure LocalHandler (Req Res : Type) where
  /-- Run one entry with the capability minted from that entry's first fired step. -/
  run : Local → Runner Req Res

namespace Handler

/-- **A compiled machine handler on the shared-resume path.** `f` calls the machine's generated `run`, passing
the shell's inject and closing over the carried value and parameters; the machine's `Completion.done`/`fail`
are the shell's. Its own continuations resume on whichever thread completes its pending computations, which is
why this route is not affine; `Handler.machineLocal` is. -/
def machine (f : Runner Req Res) : Handler Req Res := ⟨f⟩

/-- **A compiled machine handler on the affine path.** The body is handed the capability the shell minted from
the entry's first fired step, and awaits through `LeanIn.Async.awaitOp push (Local.onOwner l op)` so that its
own continuations are delivered to that carrier. The result is a `LocalHandler`: `Service.newLocal` accepts it
and the ordinary `Service.new` does not. -/
def machineLocal (f : Local → Runner Req Res) : LocalHandler Req Res := ⟨f⟩

/-- **The `IO` compatibility bridge.** The action runs as the body of the entry's first executor step, blocking
the carrier that fires it until it returns: on the dispatcher's carrier the dispatch loop takes no further handoff
until it returns, so admission backs up behind the dispatch queue's capacity, and a carrier that runs a stolen,
displaced entry blocks on it too. It is not interrupted by cancellation; a successful `Entry.cancel` settles the
entry's unit immediately, so drain may return while this synchronous action is still running. A thrown `IO.Error`
is delivered to the handler's failure channel. -/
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

/-- The same body on the shared-resume route: a capability built outside the runtime records the service's
shared inject, so the body's `Local.onOwner` delivers through it. It is what the core `Service` of a
`LocalService` holds, and never what that service's entries run through. -/
private def LocalHandler.shared {Req Res : Type} (h : LocalHandler Req Res) : Handler Req Res :=
  ⟨fun push acc done => h.run (Local.ofPush push) push acc done⟩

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

/-- The ordinary launcher: the handler's own runner, which ignores the firing context. -/
private def legacyLaunch {Req Res ε : Type} (s : Service Req Res ε) :
    LeanIn.Task.Ctx → Runner Req Res :=
  fun _ => s.handler.run

/-- The affine launcher: the entry's `Local` is minted from the firing step's recorded owner
(`Ctx.ownerWake?`), the carrier's foreign-safe pinned-lane push, and never from the shared inject. A context
built outside the runtime records no owner, so the capability falls back to the service's inject, which still
delivers the item but promises no carrier. A recorded owner whose executor has closed admission refuses the
push: the entry's next unit is not enqueued, there is no fallback route to take in its place — the delivery was
for that carrier — and the unit stops at the refusal, which is the same stop the executor is making. -/
private def localLaunch {Req Res ε : Type} (s : Service Req Res ε) (h : LocalHandler Req Res) :
    LeanIn.Task.Ctx → Runner Req Res :=
  fun ctx =>
    let push : LeanIn.Task.Item → BaseIO Unit :=
      match ctx.ownerWake? with
      | some wake =>
          fun it => do
            match ← wake it with
            | .accepted => pure ()
            | .refused  => pure ()
      | none => s.push
    h.run (Local.ofPush push)

/-- One handler machine on the carrier that fires this entry's first step — best effort, never a chosen worker.
Initial placement is the dispatcher's carrier, but the entry can leave it before firing: a later spawn displaces
the occupied LIFO slot into that worker's ring, where a thief may steal it, or the slot's LIFO allowance is spent
and flushes it to the shared inject, where another carrier's ordinary take may pick it up. `launch` starts the
handler body, and the machine may suspend while its completion callbacks settle the entry. -/
private def runEntry {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → Runner Req Res) (acc : Accepted (Request Req))
    (e : Entry) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
    let completion : LeanIn.Async.Completion Res :=
      { done := fun res => finishOk s e res
        fail := fun err => finishFail s e err }
    -- A handler's own runner can throw before it registers a completion (an `IO` leaf in its first step, a
    -- malformed machine). The shell is the boundary: settle the entry and report it rather than leaving the
    -- accepted unit stranded and the failure observed by nobody.
    try
      launch ctx s.push acc completion
    catch err =>
      finishFail s e err
    k () ctx⟩

/-- The dispatcher: one handler machine per accepted request, until the channel is closed and drained. Each entry
is spawned through the receiving step's local route and first occupies that carrier's LIFO slot; if it remains
there when the LIFO allowance is exhausted, the executor flushes it to the shared inject, where another carrier
may take it. A later spawn may instead displace it into the ring for a thief to steal. Placement is best effort,
never a worker choice. `launch` is the route the owning service dispatches through, so both services share this
loop. -/
private partial def loop {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → Runner Req Res) : LeanIn.Task.Async Unit := do
  match ← LeanIn.Task.Sync.Channel.recv s.accepted with
  | .value h =>
      let _ ← LeanIn.Task.Async.spawn (runEntry s launch h.accepted h.entry)
      loop s launch
  | .closed => return ()
  | .empty =>
      -- A blocking receive reports only `.value` or `.closed`; reaching `empty` means the primitive changed
      -- under this shell. Fail loudly rather than spin the dispatcher.
      LeanIn.Task.Async.ofIO
        (throw (IO.userError "Service.loop: a blocking receive reported an empty open channel"))

/-- The lifecycle body of `start`, parameterized by the route the dispatcher dispatches through: the
dispatcher is spawned exactly once, and a later call reports that it is already running. -/
private def startWith {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → Runner Req Res) :
    LeanIn.Task.Async (Option (LeanIn.Task.Task Unit)) := do
  let first ← LeanIn.Task.Async.ofIO
    (s.started.modifyGet fun b => if b then (false, b) else (true, true))
  if first then
    let h ← LeanIn.Task.Async.spawn (loop s launch)
    return some h
  else return none

/-- What an accept did: the entry that can be cancelled, a refusal because the dispatch queue is full, or a
refusal because the service is draining. -/
inductive AcceptResult where
  | accepted (entry : Entry)
  | full
  | closed

/-- The lifecycle body of `accept`, parameterized by the route the dispatcher dispatches through. -/
private def acceptWith {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → Runner Req Res) (req : Req) : LeanIn.Task.Async AcceptResult := do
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
      let _ ← startWith s launch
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

/-- **Start the dispatcher**, exactly once. Returns the dispatcher's handle the first time and `none` after;
`accept` starts it too, so a caller never has to. The handle resolves after `drain` closes the channel and the
dispatcher has drained it. Cancelling the handle stops the dispatcher from taking further handoffs but does not
settle entries already queued: drain would then wait for work no one starts, so cancel it only once nothing is
accepted. This is the ordinary service's shared-resume dispatcher; a `LocalService` starts its own through
`LocalService.start`. -/
def start {Req Res ε : Type} (s : Service Req Res ε) :
    LeanIn.Task.Async (Option (LeanIn.Task.Task Unit)) :=
  startWith s (legacyLaunch s)

/-- **Accept a request.** The unit is counted before the handoff, so a queued request is outstanding work. The
handoff is a non-parking send: a full dispatch queue reports `full` and a draining service reports `closed`, and
both roll the unit back. Neither path suspends between counting and the handoff, so a cancelled accepting
computation cannot leave a counted request that was never handed over. A successful accept starts the dispatcher
if it is not running. This is the ordinary service's shared-resume path; a `LocalService` accepts its own
through `LocalService.accept`. -/
def accept {Req Res ε : Type} (s : Service Req Res ε) (req : Req) : LeanIn.Task.Async AcceptResult :=
  acceptWith s (legacyLaunch s) req

/-- Build a service. `cap` is the dispatch channel's capacity; zero is refused by the channel. `publish` is the
response publication, counted with the handler that produced its result; `onFault` receives handler and
publication failures. Every entry runs on the shared-resume path: a body that must resume on its own carrier is
an affine handler, built into a `LocalService` by `Service.newLocal`. -/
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

/-- **Drain.** Stop accepting, let the dispatcher process what was already queued, and wait until every
accepted handler and every response publication has finished. An entry cancelled before its answer was
published is already settled, so drain does not wait for it. -/
def drain {Req Res ε : Type} (s : Service Req Res ε) : LeanIn.Task.Async Unit := do
  LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close s.accepted)
  LeanIn.Task.Sync.WaitGroup.wait s.pending

/-- The outstanding accepted units, for a diagnostic or a drain decision. Never parks. -/
def outstanding {Req Res ε : Type} (s : Service Req Res ε) : IO Nat :=
  LeanIn.Task.Sync.WaitGroup.pending s.pending

/-- The affine service's private implementation: the ordinary `Service` that holds the lifecycle, and the
`LocalHandler` its entries run. -/
private structure LocalServiceImpl (Req Res ε : Type) where
  /-- The accepted-entry lifecycle shared with an ordinary `Service`. -/
  core : Service Req Res ε
  /-- The affine body every entry of this service runs. -/
  handler : LocalHandler Req Res

namespace LocalService

/-- The affine service's private spec: the type a `LocalService` has, and the conversions between that type and
the implementation. -/
private structure Spec (Req Res ε : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap an implementation `Service.newLocal` built. -/
  ofImpl : LocalServiceImpl Req Res ε → ty
  /-- Unwrap a value for the lifecycle operations. -/
  toImpl : ty → LocalServiceImpl Req Res ε

private def specImpl (Req Res ε : Type) : Spec Req Res ε where
  ty := LocalServiceImpl Req Res ε
  ofImpl := id
  toImpl := id

private opaque spec (Req Res ε : Type) : Spec Req Res ε := specImpl Req Res ε

end LocalService

/-- **The affine service.** Every entry runs through the `LocalHandler`, with the capability minted from the
entry's first fired step, while the dispatch channel, the outstanding count, the entry ids and the dispatcher
flag are the ordinary `Service`'s: the lifecycle is one implementation, and this type is distinct from `Service`,
so accepting or starting through it cannot fall back to the shared-resume route by accident. Built by
`Service.newLocal`.

The type is the private spec's, so it has no public eliminator: a `cases` or recursor over a `LocalService`
reaches neither the core `Service` nor the `LocalHandler`, and the lifecycle operations below are its whole public
interface. -/
def LocalService (Req Res ε : Type) : Type := (LocalService.spec Req Res ε).ty

namespace LocalService

/-- Wrap an implementation `Service.newLocal` built; private, so this file is its only caller. -/
private def ofImpl {Req Res ε : Type} (impl : LocalServiceImpl Req Res ε) : LocalService Req Res ε :=
  (LocalService.spec Req Res ε).ofImpl impl

/-- The implementation a lifecycle operation runs on; private, for this file's operations. -/
private def toImpl {Req Res ε : Type} (s : LocalService Req Res ε) : LocalServiceImpl Req Res ε :=
  (LocalService.spec Req Res ε).toImpl s

/-- **Accept a request** on the affine path: `Service.accept`'s lifecycle with the entry's handler body run
through the `LocalHandler`. -/
def accept {Req Res ε : Type} (s : LocalService Req Res ε) (req : Req) :
    LeanIn.Task.Async AcceptResult :=
  let impl := toImpl s
  acceptWith impl.core (localLaunch impl.core impl.handler) req

/-- **Start the dispatcher**, exactly once, dispatching every entry through the `LocalHandler`. -/
def start {Req Res ε : Type} (s : LocalService Req Res ε) :
    LeanIn.Task.Async (Option (LeanIn.Task.Task Unit)) :=
  let impl := toImpl s
  startWith impl.core (localLaunch impl.core impl.handler)

/-- **Drain** the affine service: the shared `Service.drain` on the lifecycle it was built on. -/
def drain {Req Res ε : Type} (s : LocalService Req Res ε) : LeanIn.Task.Async Unit :=
  Service.drain (toImpl s).core

/-- The outstanding accepted units, for a diagnostic or a drain decision. Never parks. -/
def outstanding {Req Res ε : Type} (s : LocalService Req Res ε) : IO Nat :=
  Service.outstanding (toImpl s).core

/-- **Cancel an accepted entry** of the affine service: `Entry.cancel` on the shared lifecycle, so the unit is
settled immediately, the stop handle is resolved, and an answer already being published cannot be withdrawn. -/
def cancel {Req Res ε : Type} (s : LocalService Req Res ε) (e : Entry) : IO Bool :=
  Entry.cancel (toImpl s).core e

end LocalService

/-- **Build an affine service.** The arguments are `Service.new`'s, with a `LocalHandler` in place of the
`Handler` — the same capacity, publication, fault channel, inject and lifecycle. Every entry's body is run with
the capability minted from that entry's first fired step, so a body that resumes through `Local.onOwner` keeps its
continuations on the entry's carrier. The core `Service` holds the handler's shared-resume form, which no entry of
this service runs. -/
def newLocal {Req Res ε : Type} (handler : LocalHandler Req Res)
    (publish : Res → LeanIn.Task.EAsync ε Unit) (onFault : Fault ε → IO Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) (cap : Nat) : IO (LocalService Req Res ε) := do
  let core ← new handler.shared publish onFault push cap
  return LocalService.ofImpl ⟨core, handler⟩

end LeanIn.Async.Service

end

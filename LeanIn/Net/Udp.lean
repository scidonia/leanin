module

public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Clock
public import LeanIn.Task.Error
public import LeanIn.Net.Error

public section
/-!
# UDP datagram sockets

This is the shared datagram core: a runtime-allocated `Client` bound to one endpoint, `sendTo` to a target
endpoint, and `recvFrom maxSize` reading at most one datagram bounded by the caller's `maxSize`. The
completion reports the payload's first `maxSize` bytes, the sender's source address, the sender's actual
datagram size and whether the datagram exceeded `maxSize`; bytes are never dropped silently.

Datagram semantics are the kernel's: there is no reliability, ordering or deduplication promise here. An
armed receive is settled by `close` as `none`, and `none` is also the accepted socket's terminal answer when
its owning loop is gone; after a closed handle has been closed, every operation fails loudly with an error
naming the operation and the closed state. One receive is admitted at a time; a concurrent receive is refused
with a busy error.

`recvFromWith?` adds per-call controls (`RecvFromControls`: `maxSize`, optional deadline on an explicit
`Runtime.Clock`, optional stop handle) and typed outcomes. One retained reader owns every native receive and
publishes a full-cap datagram into a private capacity-one slot shared by both receive forms; a stop or deadline
ends only the wait and never consumes a datagram, and a later receive takes the preserved datagram.

A `Client` is an opaque wrapper: its representation is private, so a caller cannot forge a handle or read the
shim identity and lifecycle state it carries.
-/

namespace LeanIn.Net.Udp

/-- The failing-async idiom the transport modules share: `IO.Error` rides in the value. -/
abbrev Async (α : Type) := Task.EAsync IO.Error α

/-- One received datagram: the payload bounded by the requested `maxSize`, the sender's source endpoint, the
sender's actual datagram size, and whether the datagram exceeded `maxSize`. -/
structure RecvFrom where
  payload : ByteArray
  source : Std.Net.SocketAddress
  datagramSize : Nat
  truncated : Bool

/-- Per-call controls for controlled datagram receive. -/
structure RecvFromControls where
  /-- The maximum number of payload bytes this call returns. Zero returns an empty payload; values above the
  full datagram cap 65536 are capped there. `datagramSize` and `truncated` still report the sender's datagram. -/
  maxSize : Nat := 65536
  /-- Optional per-call deadline measured on the supplied clock. `none` arms no timer. -/
  deadline : Option Std.Time.Millisecond.Offset := none
  /-- Optional caller-owned stop handle, observed on both its token and its cell. -/
  stop : Option (Task.Task Unit) := none

/-- The outcome the retained reader stores in its capacity-one slot: a full-cap datagram, the terminal closed
state, or a carrier failure. -/
private inductive RecvOutcome where
  | datagram (raw : RecvFrom)
  | closed
  | failed (e : IO.Error)

/-- What wakes a waiting receive, decided first-wins by its cell. -/
private inductive RecvEvent where
  | ready
  | stopped
  | expired

/-- A receive caller waiting for the slot to hold a datagram or close. The wake uses the route the waiter
captured, so an owner-lane caller resumes on its own route. -/
private structure RecvWaiter where
  id : Nat
  wake : Task.Join RecvEvent
  resumeShared : Task.Item → BaseIO Unit

/-- The retained reader waiting for the slot to empty before arming the next native receive. -/
private structure SpaceWaiter where
  wake : Task.Join Unit
  resumeShared : Task.Item → BaseIO Unit

private structure DatagramSlotState where
  value : Option RecvOutcome := none
  closed : Bool := false
  ready : Option RecvWaiter := none
  space : List SpaceWaiter := []
  nextId : Nat := 0

/-- A capacity-one datagram slot: one retained reader publishes a completed full-cap receive, one admitted
caller waits for readiness and takes the datagram, and the publisher waits for space before arming another
native receive. State is private to this module. -/
private structure DatagramSlot where
  state : Std.Mutex DatagramSlotState

private inductive ReadyReg where
  | parked (id : Nat)
  | readyNow

private inductive TakeResult where
  | value (outcome : RecvOutcome)
  | closed
  | empty

private inductive TakeStep where
  | taken (outcome : RecvOutcome) (space : List SpaceWaiter)
  | closed
  | empty

private inductive PublishStep where
  | stored (ready? : Option RecvWaiter)
  | closed
  | full

/-- Mutable lifecycle state behind one client: whether `close` has started, whether a receive is admitted, and
whether the retained receive reader has been started. -/
private structure ClientState where
  closed : Bool := false
  recvBusy : Bool := false
  readerStarted : Bool := false

private structure ClientImpl where
  /-- The runtime datagram endpoint (shim identity, owning loop and bound address). -/
  sock : Runtime.Io.UdpSocket
  /-- The handle's lifecycle state, shared by copies of the same client. -/
  state : Std.Mutex ClientState
  /-- The capacity-one datagram slot fed by the handle's retained reader. -/
  slot : DatagramSlot

namespace Client

/-- The operations behind a client, kept in a private spec so the public handle has no eliminator: a caller
can hold it and hand it back to the operations below but cannot reach the shim identity or lifecycle state. -/
private structure Spec where
  ty : Type
  ofImpl : ClientImpl → ty
  toImpl : ty → ClientImpl

private def specImpl : Spec where
  ty := ClientImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Client

/-- **A bound UDP datagram client.** The representation is private, so a caller can neither construct one nor
pattern-match it; `open` creates one and the operations below are its surface. -/
def Client : Type := (Client.spec).ty

private def Client.ofImpl (c : ClientImpl) : Client := (Client.spec).ofImpl c
private def Client.toImpl (c : Client) : ClientImpl := (Client.spec).toImpl c

/-- The loud refusal of an operation on a closed handle: it names the operation and the closed state. -/
private def closedError (op : String) : IO.Error :=
  .userError s!"Udp.Client: {op}: the socket is closed"

/-- The typed refusal of a second concurrent receive. -/
private def busyError : IO.Error :=
  .userError "Udp.Client: a receive is already in progress"

/-- Whether a runtime failure is the owning loop's terminal state rather than a failed operation: the loop was
released, stopped, or aborted the parked operation. `recvFrom` reports that terminal state as `none`. -/
private def udpTerminal (e : IO.Error) : Bool :=
  Runtime.Io.isLoopGone e || Runtime.Io.isStoppedLoop e ||
    match e with
    | .userError m =>
        m == "Io: the loop aborted an operation that was parked"
    | _ => false

/-- The full datagram cap the retained reader requests from the native receive seam. -/
private def udpDatagramCap : Nat := 65536

private def DatagramSlot.new : IO DatagramSlot := do
  let state ← Std.Mutex.new ({} : DatagramSlotState)
  pure { state := state }

/-- Register this caller as the slot's single readiness waiter, or report that the slot already holds a
datagram or is closed. -/
private def DatagramSlot.registerReady (slot : DatagramSlot) (wake : Task.Join RecvEvent)
    (resumeShared : Task.Item → BaseIO Unit) : IO ReadyReg :=
  slot.state.atomically do
    let st ← get
    if st.closed || st.value.isSome then return ReadyReg.readyNow
    else
      let id := st.nextId
      set { st with ready := some { id := id, wake := wake, resumeShared := resumeShared },
                    nextId := id + 1 }
      return ReadyReg.parked id

/-- Drop this call's readiness registration if it is still present. -/
private def DatagramSlot.removeReady (slot : DatagramSlot) (id : Nat) : IO Unit :=
  slot.state.atomically do
    let st ← get
    match st.ready with
    | some w => if w.id == id then set { st with ready := none } else pure ()
    | none => pure ()

/-- Remove the buffered outcome if readiness has said one is there, waking the retained reader for space.
A closed slot reports closed; an open empty slot is the single-consumer invariant violation and is reported
as empty. -/
private def DatagramSlot.takeReady (slot : DatagramSlot) : IO TakeResult := do
  let step : TakeStep ← slot.state.atomically do
    let st ← get
    match st.value with
    | some v =>
        set { st with value := none, space := [] }
        return (TakeStep.taken v st.space)
    | none =>
        if st.closed then return TakeStep.closed else return TakeStep.empty
  match step with
  | .taken v ws =>
      for w in ws do Task.Join.resolveFirst w.wake w.resumeShared ()
      pure (.value v)
  | .closed => pure .closed
  | .empty => pure .empty

/-- Try to store the completed receive into an empty slot, returning the readiness waiter to wake outside
the lock. -/
private def DatagramSlot.tryPublish (slot : DatagramSlot) (outcome : RecvOutcome) : IO PublishStep :=
  slot.state.atomically do
    let st ← get
    if st.closed then return PublishStep.closed
    else if st.value.isNone then
      set { st with value := some outcome, ready := none }
      return PublishStep.stored st.ready
    else return PublishStep.full

/-- Wait until the slot is empty and open: `false` when the slot is closed, `true` when a datagram may be
written or a native receive armed. -/
private partial def DatagramSlot.waitSpaceStep (slot : DatagramSlot)
    (k : Bool → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  let cell ← (Task.Join.new : IO (Task.Join Unit))
  let parked : Option Bool ← slot.state.atomically do
    let st ← get
    if st.closed then return some false
    else if st.value.isNone then return some true
    else
      set { st with space := { wake := cell, resumeShared := ctx.resumeShared } :: st.space }
      return none
  match parked with
  | some b => k b ctx
  | none => Task.Join.onReady cell ctx (fun _ ctx' => DatagramSlot.waitSpaceStep slot k ctx')

private def DatagramSlot.waitSpace (slot : DatagramSlot) : Task.Async Bool :=
  ⟨fun k ctx => DatagramSlot.waitSpaceStep slot k ctx⟩

/-- Publish a completed receive into the slot, parking on space while it is occupied and refusing when the
slot is closed. The wake uses the readiness waiter's captured route. -/
private partial def DatagramSlot.publish (slot : DatagramSlot) (outcome : RecvOutcome) :
    Task.Async Bool := do
  let step ← Task.Async.ofIO (DatagramSlot.tryPublish slot outcome)
  match step with
  | .closed => return false
  | .stored ready? =>
      match ready? with
      | some w => Task.Async.ofIO (Task.Join.resolveFirst w.wake w.resumeShared RecvEvent.ready)
      | none => pure ()
      return true
  | .full =>
      let go ← DatagramSlot.waitSpace slot
      if go then DatagramSlot.publish slot outcome else return false

/-- Close the slot: idempotent, discards a buffered outcome (terminal close), wakes a waiting receive as ready
so it observes the closed slot, and wakes the retained reader for space so it exits. -/
private def DatagramSlot.close (slot : DatagramSlot) : IO Unit := do
  let (ready?, space?) ← slot.state.atomically do
    let st ← get
    if st.closed then return ((none : Option RecvWaiter), ([] : List SpaceWaiter))
    else
      set { st with closed := true, value := none, ready := none, space := [] }
      return (st.ready, st.space)
  match ready? with
  | some w => Task.Join.resolveFirst w.wake w.resumeShared RecvEvent.ready
  | none => pure ()
  for w in space? do Task.Join.resolveFirst w.wake w.resumeShared ()

/-- Map one native receive completion: an armed receive settled by close and a terminal loop failure are the
closed outcome; a nonterminal carrier failure is preserved. -/
private def readerOutcome (r : Except IO.Error (Option Runtime.Io.UdpDatagram)) : RecvOutcome :=
  match r with
  | .ok none => .closed
  | .ok (some d) =>
      .datagram { payload := d.payload, source := d.source,
                  datagramSize := d.datagramSize, truncated := d.truncated }
  | .error e => if udpTerminal e then .closed else .failed e

/-- Slice a full-cap retained datagram by the caller's maximum. Payload is the first `min maxSize 65536`
bytes, `datagramSize` is the sender's actual byte count, and truncation is honest about both the raw
full-cap receive and the caller's smaller bound. -/
private def sliceDatagram (raw : RecvFrom) (maxSize : Nat) : RecvFrom :=
  let cap := min maxSize udpDatagramCap
  let n := min cap raw.payload.size
  let payload := if n == raw.payload.size then raw.payload else raw.payload.extract 0 n
  { payload := payload
    source := raw.source
    datagramSize := raw.datagramSize
    truncated := raw.truncated || raw.datagramSize > cap }

/-- The one retained reader: wait for space, submit one full-cap native receive, publish its outcome, repeat.
A terminal close stops it; a buffered or failed outcome keeps it parked until the slot is taken. -/
private partial def readerLoop (slot : DatagramSlot) (sock : Runtime.Io.UdpSocket) :
    Task.Async Unit := do
  let go ← DatagramSlot.waitSpace slot
  if !go then pure ()
  else
    let r ← (show Task.Async (Except IO.Error (Option Runtime.Io.UdpDatagram)) from
      ⟨fun k ctx => (Runtime.Io.UdpSocket.recvFrom sock udpDatagramCap).step k ctx⟩)
    match readerOutcome r with
    | .closed =>
        let _ ← Task.Async.ofIO (DatagramSlot.close slot)
        pure ()
    | outcome =>
        let stored ← DatagramSlot.publish slot outcome
        if stored then readerLoop slot sock else pure ()

/-- Run an `IO` action with the current step's context. -/
private def withStepCtx {α : Type} (f : Task.Ctx → IO α) : Task.Async α :=
  ⟨fun k ctx => do
    let v ← f ctx
    k v ctx⟩

/-- The settlement of one receive wait: the slot's outcome or a stop/deadline winner. -/
private inductive WaitOutcome where
  | result (outcome : RecvOutcome)
  | cancelled
  | deadline

private def takeOutcome : TakeResult → WaitOutcome
  | .value o => .result o
  | .closed => .result .closed
  | .empty => .result (.failed (IO.userError "Udp: receive readiness won with an empty open slot"))

/-- Wait for one receive after admission: start the retained reader when first needed, observe the optional
stop handle on both its token and its cell, arm the optional deadline with eager retirement on early win, and
register this call's non-consuming readiness wait. The first winner settles the wait; cleanup detaches both
stop observers, removes the readiness waiter, retires the timer, and clears admission exactly once. A stop or
deadline winner leaves any datagram in the slot. -/
private def recvWait (slot : DatagramSlot) (reader? : Option (Task.Async Unit))
    (stop? : Option (Task.Task Unit))
    (timer? : Option (Runtime.Clock × Std.Time.Millisecond.Offset))
    (release : IO Unit) : Task.Async WaitOutcome := do
  match reader? with
  | some reader =>
      let _ ← Task.Async.spawn reader
      pure ()
  | none => pure ()
  let fired? ← Task.Async.ofIO do
    match stop? with
    | some stop =>
        if ← stop.token.isSet then pure true
        else pure ((← stop.cell.value?).isSome)
    | none => pure false
  if fired? then
    let _ ← Task.Async.ofIO release
    return .cancelled
  let wake ← Task.Async.ofIO (Task.Join.new : IO (Task.Join RecvEvent))
  let waitToken ← Task.Async.ofIO Task.Cancel.new
  let push ← Task.Async.resumeShared
  let stopAct : IO Unit := do
    let _ ← Task.Join.resolveFirst? wake push RecvEvent.stopped
    pure ()
  let watchId? ← Task.Async.ofIO do
    match stop? with
    | some stop => Task.Cancel.watch stop.token stopAct
    | none => pure (none : Option Nat)
  let armCancel? ← Task.Async.ofIO do
    match stop? with
    | some _ =>
        let ac ← Task.Cancel.new
        pure (some ac)
    | none => pure (none : Option Task.Cancel)
  match stop?, armCancel? with
  | some stop, some ac =>
      let _ ← withStepCtx fun ctx => do
        Task.Join.onReady stop.cell { ctx with cancel := ac } (fun _ _ => stopAct)
        pure ()
      pure ()
  | _, _ => pure ()
  let timerCancel ← Task.Async.ofIO Task.Cancel.new
  let cleanup (readyId? : Option Nat) (retire? : Option (IO Unit)) : IO Unit := do
    try
      match stop?, watchId? with
      | some stop, some wid => Task.Cancel.unwatch stop.token wid
      | _, _ => pure ()
      match armCancel? with
      | some ac => Task.Cancel.cancel ac
      | none => pure ()
      Task.Cancel.set timerCancel
      match retire? with
      | some retire => retire
      | none => pure ()
      match readyId? with
      | some id => DatagramSlot.removeReady slot id
      | none => pure ()
    finally
      release
  let timerArm : Except IO.Error (Option (IO Unit)) ← Task.Async.ofIO do
    let pre ← Task.Join.value? wake
    match pre, timer? with
    | none, some (clock, d) =>
        try
          let fire : IO Unit := do
            unless ← Task.Cancel.isSet timerCancel do
              let _ ← Task.Join.resolveFirst? wake push RecvEvent.expired
              pure ()
          let retire ← clock.scheduleCancel d timerCancel fire (pure ())
          pure (.ok (some retire))
        catch e =>
          pure (.error e)
    | _, _ => pure (.ok (none : Option (IO Unit)))
  match timerArm with
  | .error e =>
      let _ ← Task.Async.ofIO (cleanup none none)
      return .result (.failed e)
  | .ok timerRetire? =>
      let reg ← Task.Async.ofIO (DatagramSlot.registerReady slot wake push)
      match reg with
      | .readyNow =>
          let ev? ← Task.Async.ofIO (Task.Join.value? wake)
          match ev? with
          | some RecvEvent.stopped =>
              let _ ← Task.Async.ofIO (cleanup none timerRetire?)
              return .cancelled
          | some RecvEvent.expired =>
              let _ ← Task.Async.ofIO (cleanup none timerRetire?)
              return .deadline
          | _ =>
              let take ← Task.Async.ofIO (DatagramSlot.takeReady slot)
              let _ ← Task.Async.ofIO (cleanup none timerRetire?)
              return takeOutcome take
      | .parked id =>
          let ev ← Task.Async.await (show Task.Task RecvEvent from ⟨wake, waitToken⟩)
          match ev with
          | .stopped =>
              let _ ← Task.Async.ofIO (cleanup (some id) timerRetire?)
              return .cancelled
          | .expired =>
              let _ ← Task.Async.ofIO (cleanup (some id) timerRetire?)
              return .deadline
          | .ready =>
              let take ← Task.Async.ofIO (DatagramSlot.takeReady slot)
              let _ ← Task.Async.ofIO (cleanup (some id) timerRetire?)
              return takeOutcome take

/-- Admit one receive across the legacy and controlled paths, reporting whether the retained reader must be
started. -/
private inductive Admission where
  | ok (startReader : Bool)
  | closed
  | busy

private def admitReceive (impl : ClientImpl) : IO Admission :=
  impl.state.atomically do
    let st ← get
    if st.closed then return .closed
    else if st.recvBusy then return .busy
    else
      let start := !st.readerStarted
      set { st with recvBusy := true, readerStarted := true }
      return .ok start

/-- Clear the shared receive admission bit. -/
private def releaseReceive (impl : ClientImpl) : IO Unit :=
  impl.state.atomically do
    modify fun st => { st with recvBusy := false }

/-- Run an operation only while the handle is open, refusing with the operation's closed voice otherwise. -/
private def guardOpen {α : Type} (impl : ClientImpl) (op : String) (run : Unit → Async α) : Async α :=
  ⟨fun k ctx => do
    let closed ← impl.state.atomically do pure (← get).closed
    if closed then k (.error (closedError op)) ctx
    else (run ()).step k ctx⟩

/-- **Open a UDP datagram client** bound to `addr`. The runtime allocates the handle; a failed bind is an
`IO.Error` naming the native cause.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def «open» (addr : Std.Net.SocketAddress) : Async Client := do
  let sock ← Runtime.Io.udpBind addr
  let state ← monadLift (Std.Mutex.new ({} : ClientState) : IO (Std.Mutex ClientState))
  let slot ← monadLift DatagramSlot.new
  return Client.ofImpl { sock := sock, state := state, slot := slot }

/-- **Send one datagram** to `target`. Datagram delivery is the kernel's: this completes when the native send
reports its status and promises no reliability or ordering.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Client.sendTo (s : Client) (payload : ByteArray) (target : Std.Net.SocketAddress) : Async Unit :=
  let impl := Client.toImpl s
  guardOpen impl "sendTo" fun _ => Runtime.Io.UdpSocket.sendTo impl.sock payload target

/-- **Receive one datagram**, bounded by `maxSize`. `none` is reserved for the open socket's terminal state:
an in-flight receive settled by `close`, or the owning loop gone. A second concurrent receive is refused with a
busy error; a closed handle is refused loudly. The receive reads the handle's retained full-cap reader and
capacity-one slot, slicing the buffered datagram by `maxSize`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Client.recvFrom (s : Client) (maxSize : Nat) : Async (Option RecvFrom) :=
  let impl := Client.toImpl s
  ⟨fun k ctx => do
    match ← admitReceive impl with
    | .closed => k (.error (closedError "recvFrom")) ctx
    | .busy => k (.error busyError) ctx
    | .ok start =>
        let reader? : Option (Task.Async Unit) :=
          if start then some (readerLoop impl.slot impl.sock) else none
        (recvWait impl.slot reader? none none (releaseReceive impl)).step
          (fun w ctx' => do
            let out : Except IO.Error (Option RecvFrom) :=
              match w with
              | .result (.datagram raw) => .ok (some (sliceDatagram raw maxSize))
              | .result .closed => .ok none
              | .result (.failed e) => .error e
              | .cancelled | .deadline =>
                  .error (.userError
                    "Udp.Client: recvFrom: a receive wait settled without a stop handle or deadline")
            k out ctx') ctx⟩

/-- **Receive one datagram with per-call controls.** `controls.maxSize` bounds the returned payload while
`datagramSize` and `truncated` stay honest about a full-cap retained datagram. Data is `.ok`; a closed handle,
close-settled wait or terminal loop is `.error .closed`; a deadline is `.error .deadline`; a caller stop is
`.error .cancelled`; a second concurrent receive is `.error .busy`; a carrier failure is `.error (.io …)`.
A stop or deadline ends only the wait and never consumes a datagram. A deadline is measured on the supplied
clock, arms no timer when `none`, and its timer is retired eagerly when another event wins.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Client.recvFromWith? (s : Client) (clock : Runtime.Clock)
    (controls : RecvFromControls := {}) : Task.EAsync LeanIn.Net.Error RecvFrom :=
  let impl := Client.toImpl s
  ⟨fun k ctx => do
    match ← admitReceive impl with
    | .closed => k (.error .closed) ctx
    | .busy => k (.error .busy) ctx
    | .ok start =>
        let reader? : Option (Task.Async Unit) :=
          if start then some (readerLoop impl.slot impl.sock) else none
        let timer? : Option (Runtime.Clock × Std.Time.Millisecond.Offset) :=
          match controls.deadline with
          | some d => some (clock, d)
          | none => none
        (recvWait impl.slot reader? controls.stop timer? (releaseReceive impl)).step
          (fun w ctx' => k (match w with
            | .result (.datagram raw) => .ok (sliceDatagram raw controls.maxSize)
            | .result .closed => .error .closed
            | .result (.failed e) => .error (.io (toString e))
            | .cancelled => .error .cancelled
            | .deadline => .error .deadline) ctx') ctx⟩

/-- **Close the client**, awaiting the native close acknowledgement. The retained reader and slot are closed
first, so an outstanding legacy receive settles as `none` and an outstanding controlled receive as `.closed`
with no waiter left. A client that is already closed returns without a second close.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Client.close (s : Client) : Async Unit :=
  let impl := Client.toImpl s
  ⟨fun k ctx => do
    let wasClosed ← impl.state.atomically do
      let st ← get
      if st.closed then return true
      set { st with closed := true }
      return false
    if wasClosed then k (.ok ()) ctx
    else
      DatagramSlot.close impl.slot
      (Runtime.Io.UdpSocket.close impl.sock).step
        (fun r ctx' => k (match r with
          | .ok () => .ok ()
          | .error e => if udpTerminal e then .ok () else .error e) ctx') ctx⟩

/-- Read the endpoint this client is bound to. A closed handle fails loudly with the operation's closed voice;
the observation changes no socket state.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Client.localAddr (s : Client) : IO Std.Net.SocketAddress := do
  let impl := Client.toImpl s
  let closed ← impl.state.atomically do pure (← get).closed
  if closed then throw (closedError "localAddr")
  else pure (Runtime.Io.UdpSocket.localAddr impl.sock)

/-! ## The owner-pinned datagram client

`PinnedClient` is the datagram handle pinned to one executor worker lane: `open` captures the step's owner-stop
capability and its normalized worker index, every operation's gate compares the firing lane through
`Ctx.matchesCurrentOwnerStop` (with the captured capability as the no-identity fallback operand), and an
off-owner step is refused with the operation's owner-refusal sentence before any native submission. Completions
are delivered on the owner's pinned lane through the runtime's registered owner route, regardless of which thread
submitted the operation. Datagram semantics remain the kernel's: no reliability, ordering or deduplication
promise is added. -/

namespace PinnedClient

/-- One caller waiting on the elected close, in the established owner-stop shape: a step carrying the
owner-stop capability parks on its one-shot registration and retains the capability, a step carrying only the
typed shared-admission route parks on that route, and the leader delivers the close result to each through the
route the step parked with. Both kinds keep the context they parked with, so the settlement is built from the
follower's own token rather than the leader's. -/
private structure CloseWaiter where
  stop : Option (Sched.Executor.OwnerStop Task.Item × Nat) := none
  admission : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none
  ctx : Task.Ctx
  run : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit

/-- The handle's lifecycle behind one lock: the close election and its waiting callers, the closed state, the
one admitted receive and whether the retained reader has been started. -/
private structure State where
  closed : Bool := false
  closing : Bool := false
  recvBusy : Bool := false
  readerStarted : Bool := false
  closeWaiters : List CloseWaiter := []

/-- The representation: the runtime datagram handle, the owner-stop capability captured at open, the owner
worker index used in refusal sentences, the locked lifecycle state, and the capacity-one datagram slot fed by
the handle's retained reader. -/
private structure Impl where
  sock : Runtime.Io.UdpSocket
  /-- The owner-stop capability of the lane `open` ran on: the full worker identity every operation's firing
  lane must name through `Ctx.matchesCurrentOwnerStop`, and the fallback operand for a context with no current
  identity. -/
  ownerStop : Sched.Executor.OwnerStop Task.Item
  /-- The normalized worker index of that lane, reported in the per-operation owner-refusal sentence. -/
  ownerWorker : Nat
  state : Std.Mutex State
  /-- The capacity-one datagram slot fed by the handle's retained reader. -/
  slot : DatagramSlot

/-- The operations behind a pinned client, kept in a private spec so the public type has no public eliminator:
no `casesOn` can reach the socket, the owner capability or the lifecycle behind one. -/
private structure Spec where
  ty : Type
  ofImpl : Impl → ty
  toImpl : ty → Impl

private def specImpl : Spec where
  ty := Impl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end PinnedClient

/-- **A bound UDP datagram client pinned to the owner lane that opened it.** A token rather than a record: its
representation is the private spec above, so a caller can hold one and hand it back to this file's operations
but cannot construct one, read its socket or lifecycle, or pattern-match it. -/
def PinnedClient : Type := (PinnedClient.spec).ty

namespace PinnedClient

private def ofImpl (i : Impl) : PinnedClient := (PinnedClient.spec).ofImpl i
private def toImpl (pc : PinnedClient) : Impl := (PinnedClient.spec).toImpl pc

/-- The refusal `Udp.PinnedClient.open` reports when the calling step carries no owner-stop capability. -/
def pinnedClientOpenNoOwnerMessage : String :=
  "Udp.PinnedClient.open: the calling step carried no owner-stop capability (Ctx.ownerStop); open requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop"

/-- The refusal `Udp.PinnedClient.open` reports when the step does not fire on the lane its owner-stop
capability names. -/
def pinnedClientOpenWrongLaneMessage : String :=
  "Udp.PinnedClient.open: the step is not firing on its owner-stop capability's lane; run open on the lane whose Ctx.ownerStop the step carries"

/-- The refusal `Udp.PinnedClient.open` reports when the step carries no current firing identity. -/
def pinnedClientOpenNoIdentityMessage : String :=
  "Udp.PinnedClient.open: the step carries no current firing identity, so its owner lane cannot be checked; open the client from a runtime step on an executor lane"

/-- The per-operation owner-refusal sentence when the step fires on another worker (or executor) than the
client's owner worker. -/
def pinnedClientOwnerWrongWorkerMessage (op : String) (firing owner : Nat) : String :=
  s!"Udp.PinnedClient.{op}: the step is firing on worker {firing}, not the client's owner worker {owner} (or it is on another executor); run the operation on the client's owner lane"

/-- The per-operation owner-refusal sentence when the step carries no current firing identity. -/
def pinnedClientOwnerNoIdentityMessage (op : String) : String :=
  s!"Udp.PinnedClient.{op}: the step carries no current firing identity, so the client's owner lane cannot be checked; run the operation on the client's owner lane"

/-- The transport channel's reading of a carrier failure: the runtime's "owning loop is gone" refusal is
`.closed`; every other carrier failure keeps its `.io` description. -/
private def ofCarrierIO (e : IO.Error) : LeanIn.Net.Error :=
  if Runtime.Io.isLoopGone e then .closed else .ofIO e

/-- The step's context rebased so a datagram operation's awaited completions are delivered on the owner's
pinned lane: the runtime's registered owner route for the firing identity's normalized worker index. A context
with no recorded owner route keeps its route (the same fallback freedom the owner gate gives a synthetic
context); production runtime contexts always carry the owner route table. -/
private def onOwnerLane {α : Type} (a : Task.EAsync IO.Error α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx =>
    match ctx.ownerWake, ctx.currentOwnerLane? with
    | some table, some (_, index) =>
        let admission := table index
        let push : Task.Item → BaseIO Unit := fun it => do
          let _ ← admission it
          pure ()
        a.step (fun r ctx' => do
          let restored : Task.Ctx :=
            { ctx' with resumeShared := ctx.resumeShared,
                        resumeSharedAdmission := ctx.resumeSharedAdmission }
          k r restored)
          { ctx with resumeShared := push, resumeSharedAdmission := some admission }
    | _, _ => a.step k ctx⟩

/-- The `Task.Async` counterpart of `onOwnerLane` for a computation body: deliveries awaited inside the body use
the owner's foreign-safe lane route, and the caller's continuation is restored to its own routes when the body
returns. -/
private def onOwnerLaneAsync {α : Type} (a : Task.Async α) : Task.Async α :=
  ⟨fun k ctx =>
    match ctx.ownerWake, ctx.currentOwnerLane? with
    | some table, some (_, index) =>
        let admission := table index
        let push : Task.Item → BaseIO Unit := fun it => do
          let _ ← admission it
          pure ()
        a.step (fun r ctx' => do
          let restored : Task.Ctx :=
            { ctx' with resumeShared := ctx.resumeShared,
                        resumeSharedAdmission := ctx.resumeSharedAdmission }
          k r restored)
          { ctx with resumeShared := push, resumeSharedAdmission := some admission }
    | _, _ => a.step k ctx⟩

/-- Whether the step fires on the lane the captured capability names, with the captured capability as the
no-identity fallback operand. A token-bearing context with no current identity is foreign and is never
overridden by the fallback; the writable `Ctx.worker`/`workerKnown` pair is never read. -/
private def ownerHere? (impl : Impl) (ctx : Task.Ctx) : IO Bool := do
  match ← ctx.matchesCurrentOwnerStop impl.ownerStop with
  | some b => pure b
  | none =>
      if ctx.executorToken.isNone then
        match ctx.ownerStop with
        | some own => pure (Sched.Executor.OwnerStop.same own impl.ownerStop)
        | none     => pure false
      else pure false

/-- The per-operation owner-refusal sentence in the established shape, naming the firing worker and the owner
worker; a context with no current firing identity reports that instead. -/
private def ownerRefusalText (impl : Impl) (ctx : Task.Ctx) (op : String) : String :=
  match ctx.currentOwnerLane? with
  | some (_, firing) => pinnedClientOwnerWrongWorkerMessage op firing impl.ownerWorker
  | none => pinnedClientOwnerNoIdentityMessage op

/-- Refuse with the operation's owner-refusal sentence unless the step fires on the owner lane. -/
private def ownerRefusal (impl : Impl) (ctx : Task.Ctx) (op : String) :
    IO (Option LeanIn.Net.Error) := do
  if ← ownerHere? impl ctx then pure none
  else pure (some (.io (ownerRefusalText impl ctx op)))

/-- Admit one receive across the pinned legacy and controlled paths, reporting whether the retained reader must
be started. A closing or busy handle is refused as busy; a closed handle as closed. -/
private def admitReceivePinned (impl : Impl) : IO (Except LeanIn.Net.Error Bool) :=
  impl.state.atomically do
    let st ← get
    if st.closed then return .error .closed
    else if st.closing then return .error .busy
    else if st.recvBusy then return .error .busy
    else
      let start := !st.readerStarted
      set { st with recvBusy := true, readerStarted := true }
      return .ok start

/-- Clear the pinned handle's shared receive admission bit. -/
private def releaseReceivePinned (impl : Impl) : IO Unit :=
  impl.state.atomically do
    modify fun st => { st with recvBusy := false }

/-- **Open a pinned datagram client** bound to `addr`. The step must carry an owner-stop capability and fire
on that capability's registered lane; the capability and normalized worker index are captured here, and the
bind's completion is delivered on the owner lane.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def «open» (addr : Std.Net.SocketAddress) : Task.EAsync LeanIn.Net.Error PinnedClient :=
  ⟨fun k ctx => do
    match ctx.ownerStop with
    | none =>
        k (.error (.io pinnedClientOpenNoOwnerMessage)) ctx
    | some cap =>
        match ← ctx.matchesCurrentOwnerStop cap, ctx.currentOwnerLane? with
        | some true, some (_, index) =>
            (onOwnerLane (Runtime.Io.udpBind addr)).step
              (fun r ctx' => do
                match r with
                | .error e => k (.error (ofCarrierIO e)) ctx'
                | .ok sock => do
                    let state ← Std.Mutex.new ({} : State)
                    let slot ← DatagramSlot.new
                    k (.ok (ofImpl { sock := sock, ownerStop := cap, ownerWorker := index,
                                     state := state, slot := slot })) ctx')
              ctx
        | some false, _ =>
            k (.error (.io pinnedClientOpenWrongLaneMessage)) ctx
        | _, _ =>
            k (.error (.io pinnedClientOpenNoIdentityMessage)) ctx⟩

/-- **Send one datagram** to `target` on the owner lane. A foreign firing lane is refused with the exact
`Udp.PinnedClient.sendTo` owner-refusal sentence before any lifecycle check or native submission.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def sendTo (pc : PinnedClient) (payload : ByteArray) (target : Std.Net.SocketAddress) :
    Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    match ← ownerRefusal impl ctx "sendTo" with
    | some e => k (.error e) ctx
    | none =>
        let st ← impl.state.atomically do pure (← get)
        if st.closed then k (.error .closed) ctx
        else if st.closing then k (.error .busy) ctx
        else
          (onOwnerLane (Runtime.Io.UdpSocket.sendTo impl.sock payload target)).step
            (fun r ctx' => k (match r with
              | .ok () => .ok ()
              | .error e => .error (ofCarrierIO e)) ctx') ctx⟩

/-- **Receive one datagram**, bounded by `maxSize`, on the owner lane. One receive is admitted at a time; a
foreign firing lane is refused with the exact `Udp.PinnedClient.recvFrom` owner-refusal sentence before any
lifecycle or native work. `none` is the terminal answer of an armed receive settled by close or a gone loop. The
receive reads the handle's retained full-cap reader and capacity-one slot, slicing the buffered datagram by
`maxSize`; every outcome continuation is delivered on the owner lane.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvFrom (pc : PinnedClient) (maxSize : Nat) :
    Task.EAsync LeanIn.Net.Error (Option RecvFrom) :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    match ← ownerRefusal impl ctx "recvFrom" with
    | some e => k (.error e) ctx
    | none =>
        match ← admitReceivePinned impl with
        | .error e => k (.error e) ctx
        | .ok start =>
            let reader? : Option (Task.Async Unit) :=
              if start then some (readerLoop impl.slot impl.sock) else none
            (onOwnerLaneAsync
              (recvWait impl.slot reader? none none (releaseReceivePinned impl))).step
              (fun w ctx' =>
                let out : Except LeanIn.Net.Error (Option RecvFrom) :=
                  match w with
                  | .result (.datagram raw) => .ok (some (sliceDatagram raw maxSize))
                  | .result .closed => .ok none
                  | .result (.failed e) => .error (ofCarrierIO e)
                  | .cancelled | .deadline =>
                      .error (.io
                        "Udp.PinnedClient: recvFrom: a receive wait settled without a stop handle or deadline")
                k out ctx') ctx⟩

/-- **Receive one datagram with per-call controls** on the owner lane. `controls.maxSize` bounds the returned
payload while `datagramSize` and `truncated` stay honest about the full-cap retained datagram. Data is `.ok`; a
closed handle, close-settled wait or terminal loop is `.error .closed`; a deadline is `.error .deadline`; a caller
stop is `.error .cancelled`; a second concurrent receive is `.error .busy`; a carrier failure is `.error (.io …)`.
A stop or deadline ends only the wait and never consumes a datagram; a deadline is measured on the supplied
clock, arms no timer when `none`, and is retired eagerly when another event wins. A foreign firing lane is refused
with the exact `Udp.PinnedClient.recvFromWith?` owner-refusal sentence before any admission or socket work. Every
outcome continuation, readiness wake, stop and deadline wake, and close wake is delivered on the owner lane;
while a receive is parked the owner lane remains schedulable, so `sendTo` on this handle and timers on the
supplied clock run on the owner lane.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvFromWith? (pc : PinnedClient) (clock : Runtime.Clock)
    (controls : RecvFromControls := {}) : Task.EAsync LeanIn.Net.Error RecvFrom :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    match ← ownerRefusal impl ctx "recvFromWith?" with
    | some e => k (.error e) ctx
    | none =>
        match ← admitReceivePinned impl with
        | .error e => k (.error e) ctx
        | .ok start =>
            let reader? : Option (Task.Async Unit) :=
              if start then some (readerLoop impl.slot impl.sock) else none
            let timer? : Option (Runtime.Clock × Std.Time.Millisecond.Offset) :=
              match controls.deadline with
              | some d => some (clock, d)
              | none => none
            (onOwnerLaneAsync
              (recvWait impl.slot reader? controls.stop timer? (releaseReceivePinned impl))).step
              (fun w ctx' => k (match w with
                | .result (.datagram raw) => .ok (sliceDatagram raw controls.maxSize)
                | .result .closed => .error .closed
                | .result (.failed e) => .error (ofCarrierIO e)
                | .cancelled => .error .cancelled
                | .deadline => .error .deadline) ctx') ctx⟩

/-- The role one close call took: nothing left to do, joining the elected attempt, leading it, refused by a
registration closed to new settlements, or unroutable because the step carries neither settlement route. -/
private inductive CloseRole where
  | done
  | follower
  | refused
  | unroutable
  | leader

/-- The refusal a joining close reports when its step carries neither the owner-stop capability nor the typed
shared-admission route, so no parked result could observe the executor's stop refusal. -/
private def unroutableCloseError : LeanIn.Net.Error :=
  .io "Udp.PinnedClient.close: the joining step carries neither an owner-stop registration nor a typed \
    shared-admission route, so the close result cannot observe the executor's refusal"

/-- **Close the client** on the owner lane. The first call leads the native close; later calls while it is in
flight join its result through the owner-stop registration or typed shared-admission route they carry, and a
call on a released handle is a no-op. A failed attempt leaves the handle unreleased so a later call leads a fresh
attempt rather than reporting success for a socket that is still open. An elected close closes the retained
reader's slot first, so a parked legacy receive settles as `none` and a parked controlled receive as `.closed`
with no waiter, timer or stop observer left; the native close settles an armed native receive and the reader
exits.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def close (pc : PinnedClient) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    match ← ownerRefusal impl ctx "close" with
    | some e => k (.error e) ctx
    | none =>
        let closedItem : Task.Item := Task.Item.ofDeferred ctx fun ctx' => k (.error .closed) ctx'
        let role ← impl.state.atomically do
          let s ← get
          if s.closed then return CloseRole.done
          else if s.closing then
            match ctx.ownerStop with
            | some cap =>
                match ← Sched.Executor.OwnerStop.register cap closedItem with
                | some id =>
                    set { s with closeWaiters :=
                      { stop := some (cap, id), ctx := ctx, run := k } :: s.closeWaiters }
                    return CloseRole.follower
                | none => return CloseRole.refused
            | none =>
                match ctx.resumeSharedAdmission with
                | some admission =>
                    set { s with closeWaiters :=
                      { admission := some admission, ctx := ctx, run := k } :: s.closeWaiters }
                    return CloseRole.follower
                | none => return CloseRole.unroutable
          else
            set { s with closing := true }
            return CloseRole.leader
        match role with
        | .done => k (.ok ()) ctx
        | .refused => k (.error .closed) ctx
        | .unroutable => k (.error unroutableCloseError) ctx
        | .follower => pure ()
        | .leader => do
            DatagramSlot.close impl.slot
            (onOwnerLane (Runtime.Io.UdpSocket.close impl.sock)).step
              (fun r ctx2 => do
                let result : Except LeanIn.Net.Error Unit :=
                  match r with
                  | .ok () => .ok ()
                  | .error e => if udpTerminal e then .ok () else .error (ofCarrierIO e)
                let waiters ← impl.state.atomically do
                  let s ← get
                  let closed := match result with
                    | .ok () => true
                    | .error _ => s.closed
                  let ws := s.closeWaiters
                  set { s with closing := false, closed := closed, closeWaiters := [] }
                  return ws
                for w in waiters do
                  let item : Task.Item := Task.Item.ofDeferred w.ctx fun ctx' => w.run result ctx'
                  match w.stop with
                  | some (cap, stopId) =>
                      match ← ctx2.matchesCurrentOwnerStop cap with
                      | some true =>
                          let _ ← Sched.Executor.OwnerStop.commitOwner cap stopId item
                          pure ()
                      | some false =>
                          let _ ← Sched.Executor.OwnerStop.commit cap stopId item
                          pure ()
                      | none =>
                          let _ ← Sched.Executor.OwnerStop.commit cap stopId item
                          pure ()
                  | none =>
                      match w.admission with
                      | some typed =>
                          match ← typed item with
                          | .accepted => pure ()
                          | .refused =>
                              let fallback : Task.Item :=
                                Task.Item.ofDeferred w.ctx fun ctx' => w.run (.error .closed) ctx'
                              match w.ctx.currentOwnerLane? with
                              | some (_, lane) => fallback.fireWith lane
                              | none =>
                                  unless ← fallback.cancelled do
                                    w.run (.error .closed) w.ctx
                      | none => w.run (.error unroutableCloseError) w.ctx
                k result ctx2) ctx⟩

/-- Read the endpoint this client is bound to. A closed handle fails loudly with the operation's closed voice;
the observation changes no socket state.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def localAddr (pc : PinnedClient) : IO Std.Net.SocketAddress := do
  let impl := toImpl pc
  let closed ← impl.state.atomically do pure (← get).closed
  if closed then throw (IO.userError "Udp.PinnedClient: localAddr: the socket is closed")
  else pure (Runtime.Io.UdpSocket.localAddr impl.sock)

end PinnedClient

end LeanIn.Net.Udp

end

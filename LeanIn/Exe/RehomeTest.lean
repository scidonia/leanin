module

import LeanIn

/-!
# Rehome behavior fixture

`lake exe rehomeTest <scenario>` drives the public `Conn.rehome` operation: a fresh accepted connection is moved
to a chosen carrier loop by duplicating its descriptor on the loop that owns it and adopting it on the target.
Every scenario uses same-host loopback peers only and reaches no external service.

The harness runs each extra loop on its own dedicated thread with a real `Executor`, a real executor park, and
the same owner-wake install the runtime performs (one no-op item on the owner's foreign pinned lane). That
thread's shift drives the loop, so an idle loop parks in the executor's condition variable exactly as a carrier
does; the rehome's owner wake is what reaches it.

Each scenario prints one `rh|scenario=...` record whose fields the shell fixture binds. The executable asserts no
relation itself: it prints the values the public operations produced and exits 0 once the record is printed.
A staging failure is named in `failure`, a peer's own failure in `clientFailure`, and a refused cleanup in its
own field rather than discarded. Scenario controls:

- **RH1** — a fresh connection accepted on an idle-but-live source loop is rehomed to an idle-but-live target
  loop; both owners are parked before the call, both are woken by it, and success names the target as the moved
  connection's loop.
- **RH2** — the same move to the calling thread's own loop; the moved connection receives the peer's bytes and
  the original handle refuses further I/O.
- **RH3** — a connection that has already read is refused by rehome, and the original connection keeps working.
- **RH4** — a stopped target loop refuses the move.
- **RH5** — a target whose accept side is stopped refuses the move loudly.
- **RH6** — a target whose submission queue is full refuses the move.
- **RH7** — under the shell's lowered descriptor limit completed public connect/accept pairs fill the process's
  descriptors and both `Conn`s of every pair stay retained; the next public connect then reports the actual
  `EMFILE` with no accept outstanding, the move on the source connection is refused at descriptor duplication,
  and only after the pairs are explicitly closed does the source serve its peer.
- **RH8** — moving a connection to its own loop is refused.
- **RH9** — a connection that has already written is refused by rehome, and the peer still reads its bytes.
- **RH10** — a target whose connection-slot table is full refuses the move.
- **RH11** — a source loop with no room to reserve the move's commit refuses before the target adopts, and the
  original connection keeps serving its peer.
- **RH12** — a retained connection whose source loop was released refuses the move without hanging or reporting
  success.
- **RH13** — two fresh connections exercise both source-admission orders of a move and a close; the first admitted
  operation wins and the other reports an ordinary `IO.Error`.
- **RH10a** — a target whose public listener has accepted and retained `MAX_CONN` connections refuses one fresh
  public accept with the exact `Io.noSlot` message while the retained connections stay live.
- **RH14** — a target loop created but never bound is refused with the typed missing-owner error while the
  source owner is gated, and the source connection still serves its peer afterwards.
- **RH15** — a listener whose loop was displaced from the thread registry refuses a foreign public accept with the
  missing-owner error; on the unfixed direct claim the abort settles it with the distinct abort error instead.
- **RH16** — the same displaced-registry setup for the raw accept callback form.
- **RH18** — two public accepts admitted in order while the target owner is held receive the two peers in
  admission order after the owner is released.
- **RH19** — a move cancelled while its source owner is gated settles with the caller's sentinel and leaves the
  source usable, and the target can still be filled to `MAX_CONN`; a move cancelled after the source commit is
  admitted but before delivery resolves `.ok moved`, keeps the moved `Conn` and its target loop; a source
  worker torn down after the commit is admitted still delivers the moved `Conn`; a source slot freed by the
  commit's close is reused by a later public accept on that same source loop while a held caller executor keeps
  the move's cell pending, and a cancellation before delivery still selects that cell's `.ok moved`; a target
  worker torn down after it adopted but before delivery closes the adopted handle and refuses, with the peer
  reading end of stream; a standalone target stop issued while the caller continuation is held before the
  target drive settles the same public task refused, not `.ok moved`, with the peer reading end of stream; a
  default-context source whose pump exited is restarted by the move and serves both directions after adopting
  the target loop.
- **RH20** — a foreign thread's stop through the fixture's private runtime alias is refused before any stop
  effect with the typed owner-required error while the same executor first reports a held item and then a parked
  waiter; the owner's own stop/release completes and leaves no held work or parked waiter.
- **RH21** — a fresh ordinary connection accepted from a plain listener on a distinct source loop is rehomed
  before any I/O to the caller's target loop, then served through `Conn.servePinned` from that target loop's
  registered owner lane; the moved loop id, the pinned connection's loop id and the handler-entry thread all
  name the target owner, and one loopback peer's request/reply round trip returns the exact reply.
- **RP2** — a default-context pump failure staged through `Io.stageDefaultPumpFault` settles the pending move
  with the typed `Io.rehome: the default loop's pump failed before the move settled:` error and leaves the
  original connection usable; the next move starts a fresh pump, reaches the target loop and completes its
  target round trip, and a `Join.value?` reading of the settled move's cell is the affirmative control for
  the pending-cell detector.
- **RP3** — a default-context pump failure after a move's target adoption was admitted settles both the
  waiting finish registration and a second parked move with the typed prefix; the first connection's peer
  reads end of stream once the fresh pump drains the queued commit and the target drive services the
  settlement's queued close while the target loop stays live, and a restart rehome on a fresh default-source
  connection is the settled-cell affirmative control.

RH6 and RH11 read `REHOME_MAX_SUBMIT`, and RH10 and RH10a read `REHOME_MAX_CONN`, from the environment. The
contract shell extracts them from the production C source (`c/netuv.c`) and passes them, so no capacity bound is
copied into Lean; a run without them is a setup error (exit 2). RH7 reads `REHOME_FD_LIMIT` from the shell, which
sets the descriptor limit for that scenario.
-/

open LeanIn

set_option maxRecDepth 4000

namespace RehomeTest

abbrev Ex := LeanIn.Runtime.Executor 256

/-! ## Record helpers -/

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def boolText (b : Bool) : String := if b then "1" else "0"

private def natText : Option Nat → String
  | some n => toString n
  | none => "-"

private def outcomeText : Option (String × String) → String
  | some (k, _) => if k == "ok" then "ok" else "refused"
  | none => "none"

private def kindText : Option (String × String) → String
  | some (k, _) => k
  | none => "none"

private def textText : Option (String × String) → String
  | some (_, t) => if t.isEmpty then "-" else t
  | none => "-"

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def threadNat : IO Nat := do return (← IO.getTID).toNat

/-- The capacity bound the contract shell supplies from the production C source, so the fixture never copies
`MAX_CONN` or `MAX_SUBMIT` as a Lean literal. -/
private def envNat (name : String) : IO (Option Nat) := do
  match ← IO.getEnv name with
  | some text => pure text.toNat?
  | none => pure none

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def recordFailure (r : IO.Ref (Option String)) (err : IO.Error) : IO Unit :=
  r.set (some (errorKind err ++ ":" ++ errorText err))

/-! ## A one-shot latch -/

private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

private initialize rehomeTraceOn : Bool ← do
  return (← IO.getEnv "REHOME_TRACE").isSome

private def trace (s : String) : IO Unit := do
  if rehomeTraceOn then
    IO.eprintln s!"TRACE {s}"
    (← IO.getStderr).flush

private initialize diagCell : Std.Mutex (List String) ← Std.Mutex.new []
private initialize diagDone : Std.Mutex Bool ← Std.Mutex.new false

private def diag (s : String) : IO Unit :=
  diagCell.atomically do
    set ((s :: (← get)).take 400)

/-- Each active wait has its own token so concurrent tasks remove only their own diagnostic label. -/
private structure ActiveWait where
  token : Nat
  label : String
  sinceMs : Nat

private initialize activeWaits : Std.Mutex (List ActiveWait) ← Std.Mutex.new []
private initialize waitToken : Std.Mutex Nat ← Std.Mutex.new 0
private def waitEnter (label : String) : IO Nat := do
  let token ← waitToken.atomically do
    let n ← get
    set (n + 1)
    pure (n + 1)
  let sinceMs := (← IO.monoNanosNow) / 1000000
  activeWaits.atomically do
    modify (fun marks => { token := token, label := label, sinceMs := sinceMs } :: marks)
  pure token
private def waitLeave (token : Nat) : IO Unit :=
  activeWaits.atomically do
    modify (fun marks => marks.filter (fun mark => mark.token != token))

/-- One registered loop worker's terminal-state cell, for the stuck report. -/
private initialize workerFailures : Std.Mutex (List (IO.Ref (Option String))) ← Std.Mutex.new []
private def registerWorkerFailure (cell : IO.Ref (Option String)) : IO Unit :=
  workerFailures.atomically do set ((← get) ++ [cell])

private def stuckReport (stale : List ActiveWait) : IO Unit := do
  let entries ← diagCell.atomically do pure ((← get).reverse)
  for e in entries do IO.eprintln s!"DIAG {e}"
  let cells ← workerFailures.atomically do pure (← get)
  for cell in cells do
    IO.eprintln s!"WORKER_FAILURE {(← cell.get).getD "none"}"
  for wait in stale do
    IO.eprintln s!"STUCK {wait.label}"
  (← IO.getStderr).flush
  IO.Process.exit 70

private def startStuckWatchdog : IO Unit := do
  let _ ← IO.asTask (do
      while !(← diagDone.atomically do pure (← get)) do
        IO.sleep 250
        let now ← IO.monoNanosNow
        let active ← activeWaits.atomically do pure (← get)
        -- A gate is released by the scenario after the operation under test, so holding one is deliberate
        -- rather than stuck; the shell's watchdog still bounds a scenario that never releases it.
        let stale := active.filter
          (fun wait => !wait.label.endsWith "gate" && now / 1000000 - wait.sinceMs > 5000)
        if !stale.isEmpty then stuckReport stale
      pure ()) _root_.Task.Priority.dedicated
  pure ()

/-- Fixture-private alias for the runtime's internal `Io.wakeCarrierLoop`, so this executable names one local
entry point for the owner wake it drives. `Runtime.Io` declares that helper internal to itself; the alias
neither widens that nor promises anything about its shape. -/
private def wakeOwnerLoop (l : LeanIn.Runtime.Io.CarrierLoop) : BaseIO Unit :=
  LeanIn.Runtime.Io.wakeCarrierLoop l

/-! ## A loop worker: one real executor and one loop owned by a dedicated thread -/

private structure LoopWorker where
  name      : String
  exec      : Ex
  loop      : LeanIn.Runtime.Io.CarrierLoop
  tid       : Nat
  wakeCount : IO.Ref Nat
  stop      : IO.Ref Bool
  failure   : IO.Ref (Option String)
  thread    : _root_.Task (Except IO.Error Unit)

private partial def workerShift (name : String) (exec : Ex) (lp : LeanIn.Runtime.Io.CarrierLoop)
    (stop : IO.Ref Bool) : IO Unit := do
  let mut go := true
  while go do
    trace s!"{name}: loop"
    match ← LeanIn.Sched.Executor.takeFor exec 0 with
    | some it =>
        trace s!"{name}: take"
        diag s!"{name}: take"
        it.fireWith 0
    | none =>
      if ← stop.get then
        trace s!"{name}: stopping"
        go := false
      else
        let drove ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true
        trace s!"{name}: drive={drove}"
        if !drove then
          diag s!"{name}: idle"
          trace s!"{name}: parking"
          let _ ← LeanIn.Sched.Executor.park exec 0
          diag s!"{name}: woke"
          trace s!"{name}: woke"
        else pure ()

private def startLoopWorker (name : String) : IO LoopWorker := do
  let exec ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let stop ← IO.mkRef false
  let wakeCount ← IO.mkRef 0
  let failure ← IO.mkRef (none : Option String)
  let ready ← Latch.new
  let lpRef ← IO.mkRef (none : Option LeanIn.Runtime.Io.CarrierLoop)
  let tidRef ← IO.mkRef 0
  registerWorkerFailure failure
  let thread ← IO.asTask (do
      try
        let lp ← LeanIn.Runtime.Io.CarrierLoop.new
        try
          lp.bootstrap
          LeanIn.Runtime.Io.registerCarrierLoop lp
          lp.installOwnerWake (do
            wakeCount.modify (fun n => n + 1)
            let item := LeanIn.Task.Item.ofAction (pure ())
            let _ ← LeanIn.Sched.Executor.tryPushPinnedRaw exec 0
              (LeanIn.Task.Item.sendable item).val
            pure ())
          tidRef.set (← threadNat)
          lpRef.set (some lp)
          ready.signal
          workerShift name exec lp stop
        catch err =>
          recordFailure failure err
        finally
          ready.signal
          lp.shutdownAndFree
      catch err =>
        recordFailure failure err
        ready.signal) _root_.Task.Priority.dedicated
  ready.wait
  match ← lpRef.get with
  | some lp => return ⟨name, exec, lp, ← tidRef.get, wakeCount, stop, failure, thread⟩
  | none =>
      let why ← failure.get
      throw (IO.userError s!"rehomeTest: loop worker {name} did not publish its loop: {why.getD "no recorded failure"}")

private def LoopWorker.requestStop (w : LoopWorker) : IO Unit := do
  w.stop.set true
  wakeOwnerLoop w.loop

private def LoopWorker.runItem (w : LoopWorker) (act : IO Unit) : IO Unit := do
  let item := LeanIn.Task.Item.ofAction act
  trace s!"{w.name}: push item"
  match ← LeanIn.Sched.Executor.tryPushPinnedRaw w.exec 0 (LeanIn.Task.Item.sendable item).val with
  | .accepted => pure ()
  | .refused => throw (IO.userError s!"rehomeTest: worker {w.name} refused its item")

private def LoopWorker.finish (w : LoopWorker) : IO (Option String) := do
  w.requestStop
  let waitToken ← waitEnter "worker finish"
  let outcome ← try
    IO.wait w.thread
  finally
    waitLeave waitToken
  match outcome with
  | .error e => return some (errorKind e ++ ":" ++ errorText e)
  | .ok () => return (← w.failure.get)

private def LoopWorker.parked (w : LoopWorker) : IO Nat := do
  let (_, p) ← LeanIn.Sched.Executor.observe w.exec
  return p

private def LoopWorker.waitParked (w : LoopWorker) (bound : Nat) : IO Bool := do
  let mut n := 0
  let mut parked := false
  while !parked && n < bound do
    parked := (← w.parked) ≥ 1
    if !parked then
      IO.sleep 1
      n := n + 1
  return parked

/-- Push one item onto an executor's worker-`0` lane, raising when the executor refuses it. -/
private def pushRaw (exec : Ex) (name : String) (act : IO Unit) : IO Unit := do
  let item := LeanIn.Task.Item.ofAction act
  match ← LeanIn.Sched.Executor.tryPushPinnedRaw exec 0 (LeanIn.Task.Item.sendable item).val with
  | .accepted => pure ()
  | .refused => throw (IO.userError s!"rehomeTest: {name} refused its item")

/-- Push one item onto the executor's shared list, the same lane an awaited continuation is delivered on.
This keeps two fixture items in FIFO order relative to each other; `takeFor` serves the pinned lane first. -/
private def pushShared (exec : Ex) (act : IO Unit) : IO Unit :=
  LeanIn.Runtime.sharedPush exec (LeanIn.Task.Item.ofAction act)

/-- One executor's worker-`0` shift: fire queued items, and park only when the queue is empty and the executor
has not been told to stop. It has no carrier loop of its own, so it drives nothing but the executor's items. -/
private partial def heldCallerShift (e : Ex) (stop : IO.Ref Bool) : IO Unit := do
  let mut go := true
  while go do
    match ← LeanIn.Sched.Executor.takeFor e 0 with
    | some it => it.fireWith 0
    | none =>
      if ← stop.get then
        go := false
      else
        let _ ← LeanIn.Sched.Executor.park e 0

/-- A one-worker executor whose shift thread can be held at one ordinary latch item, so every completion queued
behind it stays undelivered until the latch is signalled. The rehome step and the replacement accept's public
completion resume on this executor, which is how the scenario keeps the move's cell pending across the
cancellation while the target has already admitted the commit. -/
private structure HeldExecutor where
  exec   : Ex
  stop   : IO.Ref Bool
  thread : _root_.Task (Except IO.Error Unit)

private def startHeldExecutor : IO HeldExecutor := do
  let exec ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let stop ← IO.mkRef false
  let thread ← IO.asTask (heldCallerShift exec stop) _root_.Task.Priority.dedicated
  return ⟨exec, stop, thread⟩

/-- Let the shift finish every queued item and exit, reporting any failure of its own thread. -/
private def HeldExecutor.finish (h : HeldExecutor) (name : String) : IO (Option String) := do
  h.stop.set true
  pushRaw h.exec name (pure ())
  match ← IO.wait h.thread with
  | .error e => return some (errorKind e ++ ":" ++ errorText e)
  | .ok () => return none

/-- Accept every connection a listener receives and drop the returned `Conn` without closing it: the native slot
(and its descriptor) stays owned by the loop, which is how a scenario can hold the process descriptor table full
through real sockets and release it by tearing that loop down. -/
private partial def acceptForever (e : Ex) (w : LoopWorker) (l : LeanIn.Runtime.Listener) : IO Unit := do
  -- Re-register on a fresh stack: `acceptRaw` hands an already-arrived connection inline, so a burst the shim
  -- accepted while no accept was parked would otherwise recurse once per connection.
  let resume : Except IO.Error LeanIn.Runtime.Conn → IO Unit := fun _ =>
    w.runItem (acceptForever e w l)
  try
    LeanIn.Runtime.Io.acceptRaw l (LeanIn.Runtime.sharedPush e) resume
    wakeOwnerLoop w.loop
  catch _ => pure ()

/-! ## Join cells -/

/-- Run one operation while the stuck watchdog knows its name. The marker is cleared on success and on failure,
so a report names the operation that is actually outstanding. -/
private def withWait {α : Type} (label : String) (act : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync IO.Error α := do
  let waitToken ← liftIO (waitEnter label)
  try
    let v ← act
    liftIO (waitLeave waitToken)
    return v
  catch err =>
    liftIO (waitLeave waitToken)
    throw err

private def awaitCellL {α : Type} (label : String) (cell : LeanIn.Task.Join α) :
    LeanIn.Task.EAsync IO.Error α :=
  withWait label
    ⟨fun k ctx => do
      let cancel ← LeanIn.Task.Cancel.new
      (LeanIn.Task.Async.await (show LeanIn.Task.Task α from ⟨cell, cancel⟩)).step
        (fun v ctx' => k (.ok v) ctx') ctx⟩

private def awaitCell {α : Type} (cell : LeanIn.Task.Join α) :
    LeanIn.Task.EAsync IO.Error α :=
  awaitCellL "join" cell

private def recvL (label : String) (c : LeanIn.Runtime.Conn) (hooks : LeanIn.Runtime.Hooks)
    (size : UInt64) : LeanIn.Task.EAsync IO.Error (Option ByteArray) :=
  withWait label (LeanIn.Runtime.Conn.recv c hooks size)

private def sendL (label : String) (c : LeanIn.Runtime.Conn) (hooks : LeanIn.Runtime.Hooks)
    (data : ByteArray) : LeanIn.Task.EAsync IO.Error Unit :=
  withWait label (LeanIn.Runtime.Conn.send c hooks data)

private def connectL (label : String) (addr : Std.Net.SocketAddress) (timeout : UInt32) :
    LeanIn.Task.EAsync IO.Error LeanIn.Runtime.Conn :=
  withWait label (LeanIn.Runtime.Io.connect addr timeout)

private def closeWaitL (label : String) (c : LeanIn.Runtime.Conn) :
    LeanIn.Task.EAsync IO.Error Unit :=
  withWait label (LeanIn.Runtime.Io.closeWait c)

private def resolveCell {α : Type} (e : Ex) (cell : LeanIn.Task.Join α) (v : α) : IO Unit :=
  LeanIn.Task.Join.resolve cell (LeanIn.Runtime.sharedPush e) v

/-! ## A source listener on a loop worker -/

private structure Accepted where
  listener : LeanIn.Runtime.Listener
  conn : LeanIn.Runtime.Conn

private def startAccept (e : Ex) (w : LoopWorker) (addrCell : LeanIn.Task.Join Std.Net.SocketAddress)
    (connCell : LeanIn.Task.Join (Except IO.Error Accepted)) : IO Unit := do
  w.runItem (do
    trace s!"{w.name}: accept item"
    try
      let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
      let addr ← LeanIn.Runtime.Listener.sockName l
      resolveCell e addrCell addr
      trace s!"{w.name}: accept addr"
      -- A parked accept keeps the source loop's drive obligation alive, so its owner polls the native loop and
      -- the connection arrives without any test-side driving of the loop.
      LeanIn.Runtime.Io.acceptRaw l (LeanIn.Runtime.sharedPush e) (fun r => do
        trace s!"{w.name}: accept resume"
        diag s!"{w.name}: accept resume"
        resolveCell e connCell (match r with
        | .ok c => .ok ⟨l, c⟩
        | .error err => .error err))
      trace s!"{w.name}: accept registered"
    catch err =>
      resolveCell e connCell (.error err))

/-! ## The peers -/

private structure ClientObs where
  sent     : ByteArray := ByteArray.empty
  received : ByteArray := ByteArray.empty
  eof      : Bool := false
  failed?  : Option String := none
deriving Inhabited

private def clientFail (obs : IO.Ref ClientObs) (err : IO.Error) : IO Unit :=
  obs.modify fun o => { o with failed? := some (errorKind err ++ ":" ++ errorText err) }

private partial def readConnAll (hooks : LeanIn.Runtime.Hooks) (c : LeanIn.Runtime.Conn)
    (acc : ByteArray) : LeanIn.Task.EAsync IO.Error ByteArray := do
  match ← recvL "recv" c hooks 65536 with
  | none => return acc
  | some bs => readConnAll hooks c (acc ++ bs)

private partial def readAtLeast (hooks : LeanIn.Runtime.Hooks) (c : LeanIn.Runtime.Conn)
    (need : Nat) (acc : ByteArray) : LeanIn.Task.EAsync IO.Error ByteArray := do
  if acc.size >= need then return acc
  match ← recvL "recv" c hooks 65536 with
  | none => return acc
  | some bs => readAtLeast hooks c need (acc ++ bs)

/-- A peer that connects, waits for `gate`, then closes. -/
private def clientMinimal (_hooks : LeanIn.Runtime.Hooks) (addr : Std.Net.SocketAddress)
    (gate : LeanIn.Task.Join Unit) (obs : IO.Ref ClientObs) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    let c ← connectL "connect" addr 5000
    awaitCellL "peer gate" gate
    liftIO (LeanIn.Runtime.Io.close c)
    liftIO (obs.modify fun o => { o with eof := true })
  catch err =>
    liftIO (clientFail obs err)

/-- A peer that connects, waits for `gate`, sends `request`, then reads to the end of stream. -/
private def clientExchange (hooks : LeanIn.Runtime.Hooks) (addr : Std.Net.SocketAddress)
    (request : ByteArray) (gate : LeanIn.Task.Join Unit) (obs : IO.Ref ClientObs) :
    LeanIn.Task.EAsync IO.Error Unit := do
  try
    liftIO (diag "client: connect")
    let c ← connectL "connect" addr 5000
    liftIO (diag "client: connected")
    awaitCellL "peer gate" gate
    liftIO (diag "client: gate")
    liftIO (obs.modify fun o => { o with sent := request })
    if request.size > 0 then
      sendL "send" c hooks request
      liftIO (diag "client: sent")
    liftIO (diag "client: reading")
    let received ← readConnAll hooks c ByteArray.empty
    liftIO (diag "client: read")
    liftIO (obs.modify fun o => { o with received := received, eof := true })
    liftIO (LeanIn.Runtime.Io.close c)
    liftIO (diag "client: closed")
  catch err =>
    liftIO (clientFail obs err)

/-- A peer that sends `first` immediately, then `second` after `secondGate`, resolves `secondSent`, and reads to
the end of stream. -/
private def clientPhased (e : Ex) (hooks : LeanIn.Runtime.Hooks) (addr : Std.Net.SocketAddress)
    (first second : ByteArray) (secondGate secondSent : LeanIn.Task.Join Unit)
    (obs : IO.Ref ClientObs) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    let c ← connectL "connect" addr 5000
    sendL "send" c hooks first
    liftIO (obs.modify fun o => { o with sent := first })
    awaitCellL "second gate" secondGate
    sendL "send" c hooks second
    liftIO (obs.modify fun o => { o with sent := o.sent ++ second })
    liftIO (resolveCell e secondSent ())
    let received ← readConnAll hooks c ByteArray.empty
    liftIO (obs.modify fun o => { o with received := received, eof := true })
    liftIO (LeanIn.Runtime.Io.close c)
  catch err =>
    liftIO (clientFail obs err)

/-- Serve one request/reply round-trip on `c` after a refused move: release the peer's gate, read exactly the
request, reply, close, and wait for the peer. This is the source-usability observation for every refusal kind. -/
private def serveAfterRefusal (e : Ex) (hooks : LeanIn.Runtime.Hooks) (c : LeanIn.Runtime.Conn)
    (request reply : ByteArray) (gate : LeanIn.Task.Join Unit)
    (clientTask : LeanIn.Task.Task (Except IO.Error Unit)) (_client : IO.Ref ClientObs)
    (serverRead : IO.Ref ByteArray) (closeFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  liftIO (resolveCell e gate ())
  let got ← readAtLeast hooks c request.size ByteArray.empty
  liftIO (serverRead.set got)
  sendL "send" c hooks reply
  let closed ←
    try
      closeWaitL "close" c
      pure true
    catch err => do
      liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
      pure false
  if closed then
    let _ ← withWait "await client" (LeanIn.Task.Async.await clientTask)
    pure ()
  else pure ()

/-! ## Running a program on the caller's own loop -/

private def runOnCaller
    (program : Ex → LeanIn.Runtime.Io.CarrierLoop → LeanIn.Task.EAsync IO.Error Unit) :
    IO (Except IO.Error Unit) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  trace "runOnCaller enter"
  let out ← IO.mkRef (Except.error (.userError "rehomeTest: the program did not run") : Except IO.Error Unit)
  let run : IO Unit := do
    try
      LeanIn.Runtime.withCarrierLoop (fun lp => do
        try
        trace "runOnCaller runOn"
        let v ← LeanIn.Runtime.runOn lp e (program e lp)
        trace "runOnCaller returned"
        out.set v
        catch err => out.set (.error err))
    catch err =>
      out.set (.error err)
  run
  return ← out.get

private def recordRehome (r : IO.Ref (Option (String × String)))
    (act : LeanIn.Task.EAsync IO.Error α) : LeanIn.Task.EAsync IO.Error (Option α) := do
  try
    let v ← act
    liftIO (r.set (some ("ok", "")))
    return some v
  catch err =>
    liftIO (r.set (some (errorKind err, errorText err)))
    return none

/-! ## RH1 — both loops idle and live -/

private def rh1 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let srcParked ← IO.mkRef false
  let tgtParked ← IO.mkRef false
  let srcWakes ← IO.mkRef 0
  let tgtWakes ← IO.mkRef 0
  let movedLoop ← IO.mkRef (none : Option Nat)
  let src ← startLoopWorker "source"
  let tgt ← startLoopWorker "target"
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src addrCell connCell)
      let addr ← awaitCellL "addr" addrCell
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _clientTask ← liftIO (LeanIn.Runtime.spawnShared e (clientMinimal hooks addr gate client))
      let accepted ← awaitCellL "conn" connCell
      match accepted with
      | .error err => throw err
      | .ok acc =>
        let c := acc.conn
        liftIO do
          srcParked.set (← src.waitParked 2000)
          tgtParked.set (← tgt.waitParked 2000)
          srcWakes.set (← src.wakeCount.get)
          tgtWakes.set (← tgt.wakeCount.get)
        let moved? ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
        match moved? with
        | some moved => do
            let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
            liftIO (movedLoop.set ml)
        | none => pure ()
        liftIO do
          srcWakes.set ((← src.wakeCount.get) - (← srcWakes.get))
          tgtWakes.set ((← tgt.wakeCount.get) - (← tgtWakes.get))
          resolveCell e gate ()
        pure ()
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH1|sourceTid={src.tid}|targetTid={tgt.tid}"
    ++ s!"|sourceParked={boolText (← srcParked.get)}|targetParked={boolText (← tgtParked.get)}"
    ++ s!"|sourceWakes={← srcWakes.get}|targetWakes={← tgtWakes.get}"
    ++ s!"|movedLoop={natText (← movedLoop.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH2 — move to the caller's own loop, then use the moved connection -/

private def rh2 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let movedLoop ← IO.mkRef (none : Option Nat)
  let callerTid ← IO.mkRef 0
  let movedRecv ← IO.mkRef ByteArray.empty
  let oldRecv ← IO.mkRef (none : Option (String × String))
  let oldSend ← IO.mkRef (none : Option (String × String))
  let closeFailure ← IO.mkRef (none : Option String)
  let src ← startLoopWorker "source"
  let request : ByteArray := "rh2-request\n".toUTF8
  let outcome ←
    runOnCaller fun e lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src addrCell connCell)
      liftIO (trace "RH2 accept started")
      let addr ← awaitCellL "addr" addrCell
      liftIO (trace "RH2 addr")
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks addr request gate client))
      liftIO (trace "RH2 client spawned")
      let accepted ← awaitCellL "conn" connCell
      liftIO (trace "RH2 conn")
      liftIO (diag "RH2 conn")
      match accepted with
      | .error err => throw err
      | .ok acc =>
        let c := acc.conn
        let tid ← liftIO threadNat
        liftIO (callerTid.set tid)
        liftIO (trace "RH2 rehome call")
        liftIO (diag "RH2 rehome call")
        let moved? ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c lp)
        liftIO (trace "RH2 rehome returned")
        liftIO (diag "RH2 rehome returned")
        match moved? with
        | none => liftIO (resolveCell e gate ())
        | some moved =>
          let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
          liftIO (movedLoop.set ml)
          liftIO (trace "RH2 gate")
          liftIO (diag "RH2 gate")
          liftIO (resolveCell e gate ())
          let bytes ← readAtLeast hooks moved request.size ByteArray.empty
          liftIO (movedRecv.set bytes)
          liftIO (trace "RH2 moved recv")
          liftIO (diag "RH2 moved recv")
          -- The original handle is consumed by a successful move.
          let recvOut ←
            try
              let _ ← recvL "old recv" c hooks 1
              pure (some ("ok", ""))
            catch err => pure (some (errorKind err, errorText err))
          liftIO (oldRecv.set recvOut)
          let sendOut ←
            try
              sendL "send" c hooks "x".toUTF8
              pure (some ("ok", ""))
            catch err => pure (some (errorKind err, errorText err))
          liftIO (oldSend.set sendOut)
          liftIO (trace "RH2 old ops")
          liftIO (diag "RH2 old ops")
          let closed ←
            try
              closeWaitL "close" moved
              pure true
            catch err => do
              liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
              pure false
          if closed then
            liftIO (trace "RH2 close done")
            liftIO (diag "RH2 close done")
            let _ ← LeanIn.Task.Async.await clientTask
            liftIO (trace "RH2 client awaited")
            liftIO (diag "RH2 client awaited")
            pure ()
          else pure ()
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let rh := ← rehome.get
  let rr := ← oldRecv.get
  let rs := ← oldSend.get
  say (s!"rh|scenario=RH2|sourceTid={src.tid}|callerTid={← callerTid.get}"
    ++ s!"|movedLoop={natText (← movedLoop.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|movedRecvHex={hexBytes (← movedRecv.get)}|movedRecvLen={(← movedRecv.get).size}"
    ++ s!"|requestLen={request.size}"
    ++ s!"|oldRecv={outcomeText rr}|oldRecvKind={kindText rr}|oldRecvText={textText rr}"
    ++ s!"|oldSend={outcomeText rs}|oldSendKind={kindText rs}|oldSendText={textText rs}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientEof={boolText (← client.get).eof}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH3 — a connection that has already read is refused, and stays usable -/

private def rh3 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let firstRead ← IO.mkRef ByteArray.empty
  let secondRead ← IO.mkRef ByteArray.empty
  let closeFailure ← IO.mkRef (none : Option String)
  let tgt ← startLoopWorker "target"
  let first : ByteArray := "rh3-first\n".toUTF8
  let second : ByteArray := "rh3-second\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
        let hooks ← liftIO LeanIn.Runtime.Hooks.new
        let secondGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let secondSent ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
        let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
        let _clientTask ← liftIO (LeanIn.Runtime.spawnShared e
          (clientPhased e hooks addr first second secondGate secondSent client))
        let c ← withWait "accept" (LeanIn.Runtime.Listener.accept l hooks)
        let got1 ← readAtLeast hooks c first.size ByteArray.empty
        liftIO (firstRead.set got1)
        let moved? ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
        match moved? with
        | some _ => pure ()
        | none =>
          liftIO (resolveCell e secondGate ())
          let _ ← awaitCellL "second sent" secondSent
          let got2 ← readAtLeast hooks c second.size ByteArray.empty
          liftIO (secondRead.set got2)
        match moved? with
        | some _ => pure ()
        | none =>
          try
            closeWaitL "close" c
          catch err =>
            liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH3|targetTid={tgt.tid}"
    ++ s!"|firstReadHex={hexBytes (← firstRead.get)}|firstReadLen={(← firstRead.get).size}"
    ++ s!"|secondReadHex={hexBytes (← secondRead.get)}|secondReadLen={(← secondRead.get).size}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientSentLen={(← client.get).sent.size}|clientEof={boolText (← client.get).eof}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## Stopped / accept-stopped / queue-full / same-loop targets -/

private def rh4 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let tgt ← startLoopWorker "target"
  let stopped ← IO.mkRef false
  let outcome ←
    runOnCaller fun e _lp => do
        let hooks ← liftIO LeanIn.Runtime.Hooks.new
        let stopCell ← liftIO (LeanIn.Task.Join.new (α := Unit))
        liftIO (tgt.runItem (do
          tgt.loop.stop
          resolveCell e stopCell ()))
        let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
        let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
        let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _clientTask ← liftIO (LeanIn.Runtime.spawnShared e (clientMinimal hooks addr gate client))
        let c ← withWait "accept" (LeanIn.Runtime.Listener.accept l hooks)
        let _ ← awaitCellL "stop" stopCell
        liftIO (stopped.set true)
        let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
        liftIO (resolveCell e gate ())
        try
          closeWaitL "close" c
        catch err =>
          liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH4|targetTid={tgt.tid}|targetStopped={boolText (← stopped.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

private def rh5 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let acceptsStopped ← IO.mkRef false
  let serverRead ← IO.mkRef ByteArray.empty
  let tgt ← startLoopWorker "target"
  let request : ByteArray := "rh5-request\n".toUTF8
  let reply : ByteArray := "rh5-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
        let hooks ← liftIO LeanIn.Runtime.Hooks.new
        let setupCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
        liftIO (tgt.runItem (do
          let r : Except IO.Error Unit ←
            try
              let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
              LeanIn.Runtime.Listener.abortAccept l
              pure (.ok ())
            catch err => pure (.error err)
          resolveCell e setupCell r))
        let setup ← awaitCellL "setup" setupCell
        match setup with
        | .error err => throw err
        | .ok () =>
          liftIO (acceptsStopped.set true)
          let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
          let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
          let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
            (clientExchange hooks addr request gate client))
          let c ← withWait "accept" (LeanIn.Runtime.Listener.accept l hooks)
          let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
          -- The refused move leaves the original connection serving its peer: the peer sends the request and
          -- the original connection answers it.
          serveAfterRefusal e hooks c request reply gate clientTask client serverRead closeFailure
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH5|targetTid={tgt.tid}"
    ++ s!"|acceptsStopped={boolText (← acceptsStopped.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes reply}|serverSentLen={reply.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

private def rh6 : IO UInt32 := do
  -- The saturation bound comes from the production C source through the contract shell.
  let some maxSubmit ← envNat "REHOME_MAX_SUBMIT" |
    do
      IO.eprintln "rehomeTest: RH6 requires REHOME_MAX_SUBMIT from the contract shell"
      return 2
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let fillSubmitted ← IO.mkRef 0
  let targetQueueFull ← IO.mkRef false
  let serverRead ← IO.mkRef ByteArray.empty
  let tgt ← startLoopWorker "target"
  let release ← Latch.new
  let request : ByteArray := "rh6-request\n".toUTF8
  let reply : ByteArray := "rh6-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
        let hooks ← liftIO LeanIn.Runtime.Hooks.new
        let filled ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error (Nat × Bool)))
        liftIO (tgt.runItem (do
          let r : Except IO.Error (Nat × Bool) ←
            try
              let mut refused := false
              let mut queued := 0
              for _ in [:maxSubmit + 8] do
                if !refused then
                  let s ← LeanIn.Runtime.npUvConnect (0x7F000001 : UInt32) 9 (0xFFFFFFF0 : UInt32) 0
                  if s != 0 then queued := queued + 1 else refused := true
              pure (.ok (queued, refused))
            catch err => pure (.error err)
          resolveCell e filled r
          release.wait
          tgt.loop.stop))
        match ← awaitCellL "filled" filled with
        | .error err => throw err
        | .ok (queued, refused) => liftIO do
            fillSubmitted.set queued
            targetQueueFull.set refused
        let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
        let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
        let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
          (clientExchange hooks addr request gate client))
        let c ← withWait "accept" (LeanIn.Runtime.Listener.accept l hooks)
        let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
        liftIO (release.signal)
        serveAfterRefusal e hooks c request reply gate clientTask client serverRead closeFailure
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH6|targetTid={tgt.tid}|maxSubmitExpected={maxSubmit}"
    ++ s!"|fillSubmitted={← fillSubmitted.get}"
    ++ s!"|targetQueueFull={boolText (← targetQueueFull.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes reply}|serverSentLen={reply.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

private def isEmfile (err : IO.Error) : Bool :=
  ((errorText err).splitOn "EMFILE").length > 1

/-- Fill the descriptor table with completed public connect/accept pairs until the next public connect fails.
Each successful connect is paired with a completed public accept on the target listener and both `Conn`s are
retained. The failed connect ends the fill and no accept is started after it, so no accept is outstanding when
the caller attempts the move. A fill that never exhausts its budget is a setup failure, not an outcome. -/
private partial def rh7Fill (e : Ex) (hooks : LeanIn.Runtime.Hooks)
    (tgtListener : LeanIn.Runtime.Listener) (tgtAddr : Std.Net.SocketAddress)
    (peers served : IO.Ref (Array LeanIn.Runtime.Conn))
    (outstanding : Std.Mutex Nat) (finalError : IO.Ref (Option IO.Error)) (budget : Nat) :
    LeanIn.Task.EAsync IO.Error Unit := do
  if budget == 0 then
    throw (.userError "rehomeTest: RH7 did not reach descriptor exhaustion")
  let attempt : Except IO.Error LeanIn.Runtime.Conn ←
    try
      pure (.ok (← connectL "fill connect" tgtAddr 5000))
    catch err => pure (.error err)
  match attempt with
  | .error err => liftIO (finalError.set (some err))
  | .ok peer =>
      liftIO (outstanding.atomically do
        let n ← get
        set (n + 1))
      let acceptTask ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Listener.accept tgtListener hooks))
      let accepted ←
        try
          let c ← withWait "target accept" (LeanIn.Task.Async.await acceptTask)
          liftIO (outstanding.atomically do
            let n ← get
            set (n - 1))
          pure c
        catch err =>
          liftIO (outstanding.atomically do
            let n ← get
            set (n - 1))
          throw err
      liftIO do
        peers.modify (fun cs => cs.push peer)
        served.modify (fun cs => cs.push accepted)
      rh7Fill e hooks tgtListener tgtAddr peers served outstanding finalError (budget - 1)

private def rh7 : IO UInt32 := do
  let some limit ← envNat "REHOME_FD_LIMIT" |
    do
      IO.eprintln "rehomeTest: RH7 requires REHOME_FD_LIMIT from the contract shell"
      return 2
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let serverRead ← IO.mkRef ByteArray.empty
  let finalConnectName ← IO.mkRef "none"
  let finalConnectText ← IO.mkRef "none"
  let pendingAcceptsAtFail ← IO.mkRef 0
  let fillConnectedRef ← IO.mkRef 0
  let targetAcceptedRef ← IO.mkRef 0
  let targetRetainedRef ← IO.mkRef 0
  let fillersHeldRef ← IO.mkRef 0
  let targetHeldRef ← IO.mkRef 0
  let allClientConnectedRef ← IO.mkRef 0
  let fillersClosedRef ← IO.mkRef 0
  let targetConnsClosedRef ← IO.mkRef 0
  let targetReleasedRef ← IO.mkRef false
  let fillResourcesReleasedRef ← IO.mkRef false
  let targetFailure ← IO.mkRef (none : Option String)
  let tgtFinished ← IO.mkRef false
  let tgt ← startLoopWorker "target"
  let request : ByteArray := "rh7-request\n".toUTF8
  let reply : ByteArray := "rh7-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let setup ← liftIO (LeanIn.Task.Join.new
        (α := Except IO.Error (LeanIn.Runtime.Listener × Std.Net.SocketAddress)))
      liftIO (tgt.runItem (do
        try
          let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
          let addr ← LeanIn.Runtime.Listener.sockName l
          resolveCell e setup (.ok (l, addr))
        catch err => resolveCell e setup (.error err)))
      let (tgtListener, tgtAddr) ←
        match ← awaitCellL "addr" setup with
        | .ok pair => pure pair
        | .error err => throw err
      -- The source connection and its peer stay open on this loop through the fill.
      let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
      let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr request gate client))
      let c ← withWait "accept" (LeanIn.Runtime.Listener.accept l hooks)
      -- The source listener has done its work: close it so its descriptor is not counted as part of the
      -- source connection the fill must retain, and so the retained-pair arithmetic is deterministic.
      liftIO (LeanIn.Runtime.Listener.close l)
      let peers ← liftIO (IO.mkRef (#[] : Array LeanIn.Runtime.Conn))
      let served ← liftIO (IO.mkRef (#[] : Array LeanIn.Runtime.Conn))
      let outstanding ← liftIO (Std.Mutex.new 0)
      let finalError ← liftIO (IO.mkRef (none : Option IO.Error))
      rh7Fill e hooks tgtListener tgtAddr peers served outstanding finalError limit
      let heldPairs ← liftIO (peers.get)
      let heldServed ← liftIO (served.get)
      liftIO do
        fillConnectedRef.set heldPairs.size
        targetAcceptedRef.set heldServed.size
        targetRetainedRef.set heldServed.size
        fillersHeldRef.set heldPairs.size
        targetHeldRef.set heldServed.size
        allClientConnectedRef.set heldPairs.size
      unless heldPairs.size == heldServed.size do
        throw (.userError "rehomeTest: RH7 did not retain every completed pair")
      -- Every pair's accept was awaited before the final connect, so none is outstanding at the failure.
      let pendingAtFail ← liftIO (outstanding.atomically do pure (← get))
      let some finalErr ← liftIO (finalError.get)
        | throw (.userError "rehomeTest: RH7 did not reach descriptor exhaustion")
      liftIO do
        pendingAcceptsAtFail.set pendingAtFail
        finalConnectName.set (if isEmfile finalErr then "EMFILE" else errorText finalErr)
        finalConnectText.set (errorText finalErr)
      -- The move must fail at descriptor duplication while every pair, the source and its peer stay open; the
      -- target is live and its admission is never reached.
      let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
      -- The accepted connections are owned by the target worker, so their closes are foreign submissions: park
      -- one accept there so its owner keeps polling the loop instead of sleeping through them.
      liftIO (LeanIn.Runtime.Io.acceptRaw tgtListener (LeanIn.Runtime.sharedPush e) (fun _ => pure ()))
      -- Release only after the refusal: every held client and accepted target connection first.
      let mut closedClients := 0
      for peer in heldPairs do
        try
          liftIO (LeanIn.Runtime.Io.close peer)
          closedClients := closedClients + 1
        catch _ => pure ()
      let mut closedServed := 0
      for conn in heldServed do
        try
          liftIO (LeanIn.Runtime.Io.close conn)
          closedServed := closedServed + 1
        catch _ => pure ()
      let tf ← liftIO tgt.finish
      liftIO do
        fillersClosedRef.set closedClients
        targetConnsClosedRef.set closedServed
        targetReleasedRef.set tf.isNone
        fillResourcesReleasedRef.set
          (closedClients == heldPairs.size && closedServed == heldServed.size)
        targetFailure.set tf
        tgtFinished.set true
      -- Only now is the source connection exercised: it must have survived the refused move.
      serveAfterRefusal e hooks c request reply gate clientTask client serverRead closeFailure
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  unless ← tgtFinished.get do
    let tf ← tgt.finish
    targetFailure.set tf
    tgtFinished.set true
  let rh := ← rehome.get
  say (s!"rh|scenario=RH7|targetTid={tgt.tid}|fdLimit={limit}"
    ++ s!"|finalConnectError={← finalConnectName.get}"
    ++ s!"|finalConnectText={← finalConnectText.get}"
    ++ s!"|pendingAcceptsAtFail={← pendingAcceptsAtFail.get}"
    ++ s!"|fillConnected={← fillConnectedRef.get}"
    ++ s!"|targetAccepted={← targetAcceptedRef.get}|targetRetained={← targetRetainedRef.get}"
    ++ s!"|fillersHeldAtRehome={← fillersHeldRef.get}|targetHeldAtRehome={← targetHeldRef.get}"
    ++ s!"|allClientConnected={← allClientConnectedRef.get}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|fillersClosed={← fillersClosedRef.get}|targetConnsClosed={← targetConnsClosedRef.get}"
    ++ s!"|targetReleased={boolText (← targetReleasedRef.get)}"
    ++ s!"|fillResourcesReleased={boolText (← fillResourcesReleasedRef.get)}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes reply}|serverSentLen={reply.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|targetFailure={(← targetFailure.get).getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH8 — the connection's own loop -/

private def rh8 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let sourceOwner ← IO.mkRef (none : Option Nat)
  let targetArg ← IO.mkRef (none : Option Nat)
  let src ← startLoopWorker "source"
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src addrCell connCell)
      let addr ← awaitCellL "addr" addrCell
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _clientTask ← liftIO (LeanIn.Runtime.spawnShared e (clientMinimal hooks addr gate client))
      let accepted ← awaitCellL "conn" connCell
      match accepted with
      | .error err => throw err
      | .ok acc =>
        -- The two operands are read separately: the connection's own recorded owner, and the owner of the
        -- exact loop value passed as the target argument.
        let owner ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? acc.conn)
        liftIO (sourceOwner.set owner)
        let tOwner ← liftIO (LeanIn.Runtime.Io.CarrierLoop.ownerTid? src.loop)
        liftIO (targetArg.set tOwner)
        let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome acc.conn src.loop)
        liftIO (resolveCell e gate ())
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH8|sourceTid={src.tid}|sourceOwner={natText (← sourceOwner.get)}"
    ++ s!"|targetArgOwner={natText (← targetArg.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH9 — a connection that has already written is refused -/

private def rh9 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let written ← IO.mkRef false
  let closeFailure ← IO.mkRef (none : Option String)
  let tgt ← startLoopWorker "target"
  let writtenBytes : ByteArray := "rh9-write\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
      let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr ByteArray.empty gate client))
      let c ← withWait "accept" (LeanIn.Runtime.Listener.accept l hooks)
      sendL "send" c hooks writtenBytes
      liftIO (written.set true)
      let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
      liftIO (resolveCell e gate ())
      let closed ←
        try
          closeWaitL "close" c
          pure true
        catch err => do
          liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
          pure false
      if closed then
        let _ ← LeanIn.Task.Async.await clientTask
        pure ()
      else pure ()
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH9|targetTid={tgt.tid}|written={boolText (← written.get)}"
    ++ s!"|writtenLen={writtenBytes.size}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}"
    ++ s!"|clientRecvLen={(← client.get).received.size}|clientEof={boolText (← client.get).eof}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH10 — a target with no free connection slot refuses the move -/

/-- The target's public accept loop: keep one parked `acceptRaw` registered, hand every returned connection to
the scenario's pending cell, and resolve `filled` once `maxConn` connections have been accepted. The returned
`Conn` values are what the scenario counts and retains, so the table fills through the public listener boundary. -/
private partial def acceptPump (e : Ex) (w : LoopWorker) (l : LeanIn.Runtime.Listener)
    (pending : Std.Mutex (Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn))))
    (maxConn : Nat) (n : Nat)
    (filled : LeanIn.Task.Join (Except IO.Error Nat)) : IO Unit := do
  let resume : Except IO.Error LeanIn.Runtime.Conn → IO Unit := fun r => do
    let cell ← pending.atomically do
      let cur : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn)) ← get
      set (none : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn)))
      pure cur
    match cell with
    | some cell => resolveCell e cell r
    | none => pure ()
    match r with
    | .error err => resolveCell e filled (.error err)
    | .ok _ =>
      if n + 1 < maxConn then
        acceptPump e w l pending maxConn (n + 1) filled
      else
        resolveCell e filled (.ok (n + 1))
  try
    LeanIn.Runtime.Io.acceptRaw l (LeanIn.Runtime.sharedPush e) resume
    -- A newly parked accept does not wake an owner already asleep in its executor: the loop's own owner wake
    -- is what makes it poll the listener promptly. The first registration runs on the owner itself.
    wakeOwnerLoop w.loop
  catch err =>
    resolveCell e filled (.error err)

private def rh10 : IO UInt32 := do
  -- The capacity bound comes from the production C source through the contract shell, never from a Lean copy.
  let some maxConn ← envNat "REHOME_MAX_CONN" |
    do
      IO.eprintln "rehomeTest: RH10 requires REHOME_MAX_CONN from the contract shell"
      return 2
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let filledSlots ← IO.mkRef 0
  let targetQueueIdle ← IO.mkRef false
  let serverRead ← IO.mkRef ByteArray.empty
  let tgt ← startLoopWorker "target"
  let request : ByteArray := "rh10-request\n".toUTF8
  let reply : ByteArray := "rh10-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let filled ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Nat))
      let pending ← liftIO
        (Std.Mutex.new (none : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn))))
      -- The target binds the listener and keeps one parked accept registered until it has accepted `maxConn`
      -- connections; every returned `Conn` is handed back here and retained, so the table fills through the
      -- public listener boundary and the count is the number of connections the target actually returned.
      liftIO (tgt.runItem (do
        try
          let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
          let addr ← LeanIn.Runtime.Listener.sockName l
          resolveCell e addrCell addr
          acceptPump e tgt l pending maxConn 0 filled
        catch err => resolveCell e filled (.error err)))
      let addr ← awaitCellL "addr" addrCell
      let accepted ← liftIO (IO.mkRef (#[] : Array LeanIn.Runtime.Conn))
      for _ in [:maxConn] do
        let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
        liftIO (pending.atomically do set (some cell : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn))))
        let peer ← connectL "connect" addr 5000
        match ← awaitCellL "target accept" cell with
        | .ok served => liftIO (accepted.modify (fun cs => cs.push served))
        | .error err => throw err
        closeWaitL "close" peer
      match ← awaitCellL "filled" filled with
      | .error err => throw err
      | .ok _ => pure ()
      -- The public owner observation: the target has no parked work left once the fill is complete.
      let parked ← liftIO (tgt.waitParked 8000)
      liftIO (targetQueueIdle.set parked)
      -- The final source connection is on this loop; a full target must refuse the move, and the source must
      -- still serve its peer.
      let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
      let addr2 ← liftIO (LeanIn.Runtime.Listener.sockName l)
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr2 request gate client))
      let c ← withWait "accept" (LeanIn.Runtime.Listener.accept l hooks)
      let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
      serveAfterRefusal e hooks c request reply gate clientTask client serverRead closeFailure
      -- Keep the retained target connections live across the move and count what the target actually returned.
      let kept ← liftIO (accepted.get)
      liftIO (filledSlots.set kept.size)
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH10|targetTid={tgt.tid}|maxConnExpected={maxConn}"
    ++ s!"|filledSlots={← filledSlots.get}|targetQueueIdle={boolText (← targetQueueIdle.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes reply}|serverSentLen={reply.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH10a — a full slot table refuses one fresh public accept -/

/-- The full target table's own accept error, observed without a move: fill the public listener to `MAX_CONN`
retained connections, park one fresh public accept, then let one extra public peer connect. The connection that
arrives has no slot, so the waiter settles with the shim's slot error. This is the status-0 no-slot path, not the
listener callback's negative status, and it is a same-mode control rather than evidence for that branch. -/
private def rh10a : IO UInt32 := do
  let some maxConn ← envNat "REHOME_MAX_CONN" |
    do
      IO.eprintln "rehomeTest: RH10a requires REHOME_MAX_CONN from the contract shell"
      return 2
  let failure ← IO.mkRef (none : Option String)
  let filledSlots ← IO.mkRef 0
  let acceptedAfterSlotReject ← IO.mkRef 0
  let targetQueueIdle ← IO.mkRef false
  let slotOutcome ← IO.mkRef (none : Option (String × String))
  let slotAcceptDone ← IO.mkRef false
  let slotReturnedConn ← IO.mkRef false
  let slotPeerConnect ← IO.mkRef false
  let slotPeerClosed ← IO.mkRef false
  let tgt ← startLoopWorker "target"
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let setup ← liftIO (LeanIn.Task.Join.new
        (α := Except IO.Error (LeanIn.Runtime.Listener × Std.Net.SocketAddress)))
      let filled ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Nat))
      let pending ← liftIO
        (Std.Mutex.new (none : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn))))
      -- The target binds the listener and keeps one parked accept registered until it has accepted `maxConn`
      -- connections; every returned `Conn` is handed back here and retained.
      liftIO (tgt.runItem (do
        try
          let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
          let addr ← LeanIn.Runtime.Listener.sockName l
          resolveCell e setup (.ok (l, addr))
          acceptPump e tgt l pending maxConn 0 filled
        catch err => resolveCell e filled (.error err)))
      let (tgtListener, addr) ←
        match ← awaitCellL "addr" setup with
        | .ok pair => pure pair
        | .error err => throw err
      let accepted ← liftIO (IO.mkRef (#[] : Array LeanIn.Runtime.Conn))
      for _ in [:maxConn] do
        let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
        liftIO (pending.atomically do
          set (some cell : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn))))
        let peer ← connectL "connect" addr 5000
        match ← awaitCellL "target accept" cell with
        | .ok served => liftIO (accepted.modify (fun cs => cs.push served))
        | .error err => throw err
        closeWaitL "close" peer
      match ← awaitCellL "filled" filled with
      | .error err => throw err
      | .ok _ => pure ()
      -- With the fill complete the target has no parked accept left; the retained connections are the table.
      let parked ← liftIO (tgt.waitParked 8000)
      liftIO (targetQueueIdle.set parked)
      -- One fresh public accept parks on the target listener, then one extra public peer connects.
      let waiter ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Listener.accept tgtListener hooks))
      let bar ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _ ← liftIO (LeanIn.Runtime.spawnShared e (do liftIO (resolveCell e bar ())))
      let _ ← awaitCellL "slot accept launch" bar
      let slotPeer ← liftIO (IO.mkRef (none : Option LeanIn.Runtime.Conn))
      let connectOk ←
        try
          let peer ← connectL "slot connect" addr 5000
          liftIO (slotPeer.set (some peer))
          pure true
        catch _ => pure false
      liftIO (slotPeerConnect.set connectOk)
      let slotSettled ← liftIO
        (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
      let _ ← liftIO (LeanIn.Runtime.spawnShared e (do
        let result ← LeanIn.Task.Async.await waiter
        liftIO (resolveCell e slotSettled result)))
      let slotRes : Except IO.Error LeanIn.Runtime.Conn ←
        try
          let result ← awaitCellL "slot accept" slotSettled
          liftIO (slotAcceptDone.set true)
          pure result
        catch err => pure (.error err)
      match slotRes with
      | .ok c =>
          liftIO do
            slotOutcome.set (some ("ok", ""))
            slotReturnedConn.set true
          try closeWaitL "close slot accept" c catch _ => pure ()
      | .error err =>
          liftIO (slotOutcome.set (some (errorKind err, errorText err)))
      -- Whatever the waiter produced, the retained table must still hold the full set.
      let kept ← liftIO (accepted.get)
      let extraAccepted := if ← slotReturnedConn.get then 1 else 0
      liftIO do
        filledSlots.set kept.size
        acceptedAfterSlotReject.set (kept.size + extraAccepted)
      match ← liftIO (slotPeer.get) with
      | some peer =>
          try
            closeWaitL "close slot peer" peer
            liftIO (slotPeerClosed.set true)
          catch _ => pure ()
      | none => pure ()
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let so := ← slotOutcome.get
  say (s!"rh|scenario=RH10a|targetTid={tgt.tid}|maxConnExpected={maxConn}"
    ++ s!"|filledSlots={← filledSlots.get}|acceptedAfterSlotReject={← acceptedAfterSlotReject.get}"
    ++ s!"|targetQueueIdle={boolText (← targetQueueIdle.get)}"
    ++ s!"|slotAcceptOutcome={outcomeText so}|slotAcceptKind={kindText so}|slotAcceptText={textText so}"
    ++ s!"|slotAcceptDone={boolText (← slotAcceptDone.get)}"
    ++ s!"|slotAcceptReturnedConn={boolText (← slotReturnedConn.get)}"
    ++ s!"|extraPeerConnected={boolText (← slotPeerConnect.get)}|slotPeerClosed={boolText (← slotPeerClosed.get)}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH11 — the source has no room to reserve the commit -/

private def rh11 : IO UInt32 := do
  let some maxSubmit ← envNat "REHOME_MAX_SUBMIT" |
    do
      IO.eprintln "rehomeTest: RH11 requires REHOME_MAX_SUBMIT from the contract shell"
      return 2
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let fillSubmitted ← IO.mkRef 0
  let fillAfterParked ← IO.mkRef false
  let serverRead ← IO.mkRef ByteArray.empty
  -- Written by the source worker from inside its gate, never by the caller.
  let sourceParked ← Std.Mutex.new false
  let src ← startLoopWorker "source"
  let tgt ← startLoopWorker "target"
  let request : ByteArray := "rh11-request\n".toUTF8
  let reply : ByteArray := "rh11-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src addrCell connCell)
      let addr ← awaitCellL "addr" addrCell
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr request gate client))
      let accepted ← awaitCellL "conn" connCell
      match accepted with
      | .error err => throw err
      | .ok acc =>
        let c := acc.conn
        let ack ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let ownerGate ← liftIO Latch.new
        -- The worker itself enters the gate: it publishes the parked fact, acknowledges, and then blocks on
        -- the gate. The shift is inside this item, so the owner cannot return to native polling.
        liftIO (src.runItem (do
          sourceParked.atomically do set true
          resolveCell e ack ()
          ownerGate.wait))
        let _ ← awaitCellL "ack" ack
        -- Only after the worker-published acknowledgement does the separate caller fill exactly
        -- `maxSubmit - 1` records on the source context, then ask for the move while the owner stays gated.
        liftIO do
          let mut n := 0
          let mut ok := true
          for _ in [:maxSubmit - 1] do
            if ok then
              let s ← LeanIn.Runtime.npUvCtxConnect src.loop.nativeHandle (0x7F000001 : UInt32) 9
                (0xFFFFFFF0 : UInt32) 0
              if s != 0 then n := n + 1 else ok := false
          fillSubmitted.set n
          unless ok do
            throw (.userError "rehomeTest: the source queue refused a filler record")
          fillAfterParked.set true
        let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c tgt.loop)
        -- Keep a parked accept on the source so the owner drains the fillers after the gate opens, then serve
        -- the round-trip on the original connection.
        liftIO (LeanIn.Runtime.Io.acceptRaw acc.listener (LeanIn.Runtime.sharedPush e) (fun _ => pure ()))
        liftIO (ownerGate.signal)
        liftIO (wakeOwnerLoop src.loop)
        serveAfterRefusal e hooks c request reply gate clientTask client serverRead closeFailure
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  let parkedText ← sourceParked.atomically do pure (← get)
  say (s!"rh|scenario=RH11|sourceTid={src.tid}|targetTid={tgt.tid}"
    ++ s!"|maxSubmitExpected={maxSubmit}|fillSubmitted={← fillSubmitted.get}"
    ++ s!"|sourceParked={boolText parkedText}"
    ++ s!"|fillAfterParked={boolText (← fillAfterParked.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes reply}|serverSentLen={reply.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH12 — a gone source loop refuses without hanging -/

private def rh12 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let sourceGone ← IO.mkRef false
  let sourceFailure ← IO.mkRef (none : Option String)
  let src ← startLoopWorker "source"
  let tgt ← startLoopWorker "target"
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src addrCell connCell)
      let addr ← awaitCellL "addr" addrCell
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _clientTask ← liftIO (LeanIn.Runtime.spawnShared e (clientMinimal hooks addr gate client))
      let accepted ← awaitCellL "conn" connCell
      match accepted with
      | .error err => throw err
      | .ok acc =>
        -- Release the connection's source owner and wait for the free before asking for the move: the retained
        -- Conn now names a context that no longer exists.
        liftIO do
          src.requestStop
          let r ← IO.wait src.thread
          match r with
          | .error err => sourceFailure.set (some (errorKind err ++ ":" ++ errorText err))
          | .ok () => pure ()
          sourceGone.set true
        let _ ← recordRehome rehome (LeanIn.Runtime.Conn.rehome acc.conn tgt.loop)
        liftIO (resolveCell e gate ())
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH12|sourceTid={src.tid}|targetTid={tgt.tid}"
    ++ s!"|sourceGone={boolText (← sourceGone.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|sourceFailure={(← sourceFailure.get).getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH13 - a close that races an admitted move is an ordinary refusal -/

/-- A client holds a fresh accepted connection on a gated source worker and moves it to the caller's loop. The
source owner is held in a fixture gate while the public move is submitted and suspended (a launch barrier queued
after the move's first step confirms that). A `Io.closeWait` of the original handle then must finish with an
ordinary `IO.Error` without being queued; releasing the owner lets the move complete and the moved handle serves
the peer. -/
private def rh13 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let callerTid ← IO.mkRef 0
  let movedLoop ← IO.mkRef (none : Option Nat)
  let closeOut ← IO.mkRef (none : Option (String × String))
  let oldRecv ← IO.mkRef (none : Option (String × String))
  let closeFailure ← IO.mkRef (none : Option String)
  let serverRead ← IO.mkRef ByteArray.empty
  let closeFirstClose ← IO.mkRef (none : Option (String × String))
  let closeFirstRehome ← IO.mkRef (none : Option (String × String))
  let admissionPending ← IO.mkRef false
  let client2 ← IO.mkRef ({} : ClientObs)
  let src ← startLoopWorker "source"
  let src2 ← startLoopWorker "source2"
  let request : ByteArray := "rh13-request\n".toUTF8
  let reply : ByteArray := "rh13-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e lp => do
      let tid ← liftIO threadNat
      liftIO (callerTid.set tid)
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src addrCell connCell)
      let addr ← awaitCellL "addr" addrCell
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr request gate client))
      let accepted ← awaitCellL "conn" connCell
      match accepted with
      | .error err => throw err
      | .ok acc =>
        let c := acc.conn
        -- Hold the source owner in a fixture gate; it cannot drive, so the admitted move has not been applied.
        let gateAck ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let ownerGate ← liftIO Latch.new
        liftIO (src.runItem (do
          try
            resolveCell e gateAck ()
            ownerGate.wait
          catch _ =>
            resolveCell e gateAck ()))
        let _ ← awaitCellL "source gate" gateAck
        -- Launch the public move, then a barrier queued after its first step: when the barrier resolves the
        -- move's first step has run (registration, source admission and suspend, or a refusal). The close
        -- refusal below is the proof that admission succeeded and the move is suspended awaiting completion.
        let rehomeTask ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Conn.rehome c lp))
        let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _barrierTask ← liftIO (LeanIn.Runtime.spawnShared e
          (do liftIO (resolveCell e barrier ())))
        let _ ← awaitCellL "launch barrier" barrier
        -- Public admission/suspension proof: the spawned public rehome's completion cell is still unresolved
        -- after its first step ran, while the source owner is gated. A refused admission would have resolved
        -- it with an error; a success could not have completed before the target is released. So the move has
        -- read+reserved the source slot and is suspended awaiting the target's adoption, with no FD handed over.
        let admission ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell)
        match admission with
        | none => liftIO (admissionPending.set true)
        | some res =>
            match res with
            | .error err =>
                throw (.userError s!"rehomeTest: the move's source admission failed before the close: {errorText err}")
            | .ok _ =>
                throw (.userError "rehomeTest: the move completed before the close was attempted")
        -- The close must be an ordinary refusal: it is not queued and does not retire the source.
        let closeRes ←
          try
            closeWaitL "close" c
            pure (some ("ok", ""))
          catch err => pure (some (errorKind err, errorText err))
        liftIO (closeOut.set closeRes)
        -- Release the owner; the move completes and owns the connection.
        liftIO (ownerGate.signal)
        let movedOut ←
          try
            let moved ← LeanIn.Task.Async.await rehomeTask
            liftIO (rehome.set (some ("ok", "")))
            pure (some moved)
          catch err => do
            liftIO (rehome.set (some (errorKind err, errorText err)))
            pure none
        match movedOut with
        | none =>
            liftIO (resolveCell e gate ())
        | some moved =>
            let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
            liftIO (movedLoop.set ml)
            let recvOut ←
              try
                let _ ← recvL "old recv" c hooks 1
                pure (some ("ok", ""))
              catch err => pure (some (errorKind err, errorText err))
            liftIO (oldRecv.set recvOut)
            serveAfterRefusal e hooks moved request reply gate clientTask client serverRead closeFailure
      -- Second fresh connection: here the close is admitted first, and the move must refuse with the
      -- close-specific error without duplicating or adopting the descriptor.
      let addrCell2 ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell2 ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src2 addrCell2 connCell2)
      let addr2 ← awaitCellL "addr2" addrCell2
      let gate2 ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let client2Task ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr2 ByteArray.empty gate2 client2))
      let accepted2 ← awaitCellL "conn2" connCell2
      match accepted2 with
      | .error err => throw err
      | .ok acc2 =>
        let c2 := acc2.conn
        let gateAck2 ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let ownerGate2 ← liftIO Latch.new
        liftIO (src2.runItem (do
          try
            resolveCell e gateAck2 ()
            ownerGate2.wait
          catch _ =>
            resolveCell e gateAck2 ()))
        let _ ← awaitCellL "source2 gate" gateAck2
        let closeTask2 ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Io.closeWait c2))
        let barA ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _ba ← liftIO (LeanIn.Runtime.spawnShared e (do liftIO (resolveCell e barA ())))
        let _ ← awaitCellL "close launch" barA
        let rehomeTask2 ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Conn.rehome c2 lp))
        let barB ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _bb ← liftIO (LeanIn.Runtime.spawnShared e (do liftIO (resolveCell e barB ())))
        let _ ← awaitCellL "rehome2 launch" barB
        liftIO (ownerGate2.signal)
        let closeRes2 ←
          try
            let _ ← LeanIn.Task.Async.await closeTask2
            pure (some ("ok", ""))
          catch err => pure (some (errorKind err, errorText err))
        liftIO (closeFirstClose.set closeRes2)
        let rehomeRes2 ←
          try
            let _ ← LeanIn.Task.Async.await rehomeTask2
            pure (some ("ok", ""))
          catch err => pure (some (errorKind err, errorText err))
        liftIO (closeFirstRehome.set rehomeRes2)
        liftIO (resolveCell e gate2 ())
        let _ ← LeanIn.Task.Async.await client2Task
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let src2Fail ← src2.finish
  let rh := ← rehome.get
  let co := ← closeOut.get
  let cc := ← closeFirstClose.get
  let cr := ← closeFirstRehome.get
  let oldR ← oldRecv.get
  say (s!"rh|scenario=RH13|sourceTid={src.tid}"
    ++ s!"|targetTid={← callerTid.get}"
    ++ s!"|movedLoop={natText (← movedLoop.get)}"
    ++ s!"|close={outcomeText co}|closeKind={kindText co}|closeText={textText co}"
    ++ s!"|closeMoveFirst={outcomeText co}|closeMoveFirstKind={kindText co}"
    ++ s!"|closeMoveFirstDone=1"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|rehomeMoveFirst={outcomeText rh}|rehomeMoveFirstDone=1"
    ++ s!"|admissionPending={boolText (← admissionPending.get)}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes reply}|serverSentLen={reply.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|oldRecv={outcomeText oldR}|oldRecvKind={kindText oldR}|oldRecvText={textText oldR}"
    ++ s!"|closeFirstClose={outcomeText cc}|closeFirstCloseKind={kindText cc}"
    ++ s!"|closeFirstDone=1"
    ++ s!"|closeFirstRehome={outcomeText cr}|closeFirstRehomeKind={kindText cr}"
    ++ s!"|closeFirstRehomeText={textText cr}|closeFirstRehomeDone=1"
    ++ s!"|client2RecvLen={(← client2.get).received.size}|client2Eof={boolText (← client2.get).eof}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}"
    ++ s!"|source2Failure={src2Fail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH14 — an unbound target refuses before the source owner is released -/

private def rh14 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rehome ← IO.mkRef (none : Option (String × String))
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let serverRead ← IO.mkRef ByteArray.empty
  let sourceOwner ← IO.mkRef (none : Option Nat)
  let targetOwner ← IO.mkRef (none : Option Nat)
  let src ← startLoopWorker "source"
  let request : ByteArray := "rh14-request\n".toUTF8
  let reply : ByteArray := "rh14-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e src addrCell connCell)
      let addr ← awaitCellL "addr" addrCell
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr request gate client))
      let accepted ← awaitCellL "conn" connCell
      match accepted with
      | .error err => throw err
      | .ok acc =>
        -- A target loop that no thread ever bound: nothing will drive it, so the typed refusal must come
        -- from the move's own check rather than from a target that might eventually apply the work.
        let target ← liftIO LeanIn.Runtime.Io.CarrierLoop.newUnbound
        let boundOwner ← liftIO (LeanIn.Runtime.Io.CarrierLoop.ownerTid? target)
        liftIO (targetOwner.set boundOwner)
        -- The same getter's affirmative control: the bound source loop reports its owner in this run, so
        -- the target's absent owner is not an unexercised detector.
        let srcOwner ← liftIO (LeanIn.Runtime.Io.CarrierLoop.ownerTid? src.loop)
        liftIO (sourceOwner.set srcOwner)
        let ack ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let ownerGate ← liftIO Latch.new
        liftIO (src.runItem (do
          try
            resolveCell e ack ()
            ownerGate.wait
          catch _ => resolveCell e ack ()))
        let _ ← awaitCellL "source gate" ack
        let _ ← withWait "rehome" (recordRehome rehome (LeanIn.Runtime.Conn.rehome acc.conn target))
        -- The read and close below submit from this thread; a parked accept on the source listener keeps its
        -- owner polling after the gate opens instead of sleeping in its executor and missing them.
        liftIO (LeanIn.Runtime.Io.acceptRaw acc.listener (LeanIn.Runtime.sharedPush e) (fun _ => pure ()))
        liftIO (ownerGate.signal)
        liftIO (wakeOwnerLoop src.loop)
        serveAfterRefusal e hooks acc.conn request reply gate clientTask client serverRead closeFailure
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let rh := ← rehome.get
  say (s!"rh|scenario=RH14|sourceTid={src.tid}|sourceOwner={natText (← sourceOwner.get)}"
    ++ s!"|targetOwner={natText (← targetOwner.get)}"
    ++ s!"|rehome={outcomeText rh}|rehomeKind={kindText rh}|rehomeText={textText rh}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes reply}|serverSentLen={reply.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH15/RH16 — a displaced registry owner refuses a foreign accept -/

private structure DisplacedSetup where
  listener : LeanIn.Runtime.Listener
  newLoop : LeanIn.Runtime.Io.CarrierLoop

/-- Bind a listener on a worker's loop, then register a second loop for the same carrier thread. The registry
keys loops by thread id and replaces the old entry, so the listener is still live and its native context still
exists while no owner resolves for it. That state is reachable through the public registration call; the
scenario checks that a foreign accept is refused rather than parked where no owner can wake it. -/
private def startDisplacedListener (e : Ex) (w : LoopWorker) :
    LeanIn.Task.EAsync IO.Error DisplacedSetup := do
  let setup ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error DisplacedSetup))
  liftIO (w.runItem (do
    try
      let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
      let lp2 ← LeanIn.Runtime.Io.CarrierLoop.newUnbound
      lp2.bindOwner
      lp2.bootstrap
      LeanIn.Runtime.Io.registerCarrierLoop lp2
      -- Publish only after the displacement: the foreign accept must see the listener's owner unresolved.
      resolveCell e setup (.ok ⟨l, lp2⟩)
    catch err => resolveCell e setup (.error err)))
  match ← awaitCellL "displaced setup" setup with
  | .ok setup => return setup
  | .error err => throw err

/-- Release the second loop from the thread that owns it, before the worker's own loop is torn down. -/
private def stopDisplacedListener (e : Ex) (w : LoopWorker)
    (setup : DisplacedSetup) : LeanIn.Task.EAsync IO.Error Unit := do
  let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  liftIO (w.runItem (do
    try
      setup.newLoop.shutdownAndFree
      resolveCell e cell (.ok ())
    catch err => resolveCell e cell (.error err)))
  match ← awaitCellL "displaced teardown" cell with
  | .ok () => pure ()
  | .error err => throw err

private def rh15 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let acceptOutcome ← IO.mkRef (none : Option (String × String))
  let acceptDone ← IO.mkRef false
  let abortFailure ← IO.mkRef (none : Option String)
  let src ← startLoopWorker "owner"
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let setup ← startDisplacedListener e src
      let task ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Listener.accept setup.listener hooks))
      let bar ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _ ← liftIO (LeanIn.Runtime.spawnShared e (do liftIO (resolveCell e bar ())))
      let _ ← awaitCellL "accept launch" bar
      let abort ←
        try
          liftIO (LeanIn.Runtime.Listener.abortAccept setup.listener)
          pure (none : Option String)
        catch err => pure (some (errorKind err ++ ":" ++ errorText err))
      liftIO (abortFailure.set abort)
      let acceptSettled ← liftIO
        (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
      let _ ← liftIO (LeanIn.Runtime.spawnShared e (do
        let result ← LeanIn.Task.Async.await task
        liftIO (resolveCell e acceptSettled result)))
      let res : Except IO.Error LeanIn.Runtime.Conn ←
        try
          let result ← awaitCellL "foreign accept" acceptSettled
          liftIO (acceptDone.set true)
          pure result
        catch err => pure (.error err)
      match res with
      | .ok c =>
          try closeWaitL "close foreign accept" c catch _ => pure ()
      | .error err =>
          liftIO (acceptOutcome.set (some (errorKind err, errorText err)))
      stopDisplacedListener e src setup
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let ao := ← acceptOutcome.get
  say (s!"rh|scenario=RH15|ownerTid={src.tid}"
    ++ s!"|acceptOutcome={outcomeText ao}|acceptKind={kindText ao}|acceptText={textText ao}"
    ++ s!"|acceptDone={boolText (← acceptDone.get)}"
    ++ s!"|abortFailure={(← abortFailure.get).getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

private def rh16 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let rawOutcome ← IO.mkRef (none : Option (String × String))
  let rawDone ← IO.mkRef false
  let rawFailure ← IO.mkRef (none : Option String)
  let abortFailure ← IO.mkRef (none : Option String)
  let src ← startLoopWorker "owner"
  let outcome ←
    runOnCaller fun e _lp => do
      let setup ← startDisplacedListener e src
      let rawCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
      let callFailure ←
        try
          liftIO (LeanIn.Runtime.Io.acceptRaw setup.listener (LeanIn.Runtime.sharedPush e)
            (fun r => resolveCell e rawCell r))
          pure (none : Option String)
        catch err => pure (some (errorKind err ++ ":" ++ errorText err))
      liftIO (rawFailure.set callFailure)
      let bar ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _ ← liftIO (LeanIn.Runtime.spawnShared e (do liftIO (resolveCell e bar ())))
      let _ ← awaitCellL "raw accept launch" bar
      let abort ←
        try
          liftIO (LeanIn.Runtime.Listener.abortAccept setup.listener)
          pure (none : Option String)
        catch err => pure (some (errorKind err ++ ":" ++ errorText err))
      liftIO (abortFailure.set abort)
      match callFailure with
      | some _ => pure ()
      | none =>
          let res ← withWait "raw accept" (awaitCellL "raw accept cell" rawCell)
          liftIO (rawDone.set true)
          match res with
          | .ok c =>
              try closeWaitL "close raw accept" c catch _ => pure ()
          | .error err =>
              liftIO (rawOutcome.set (some (errorKind err, errorText err)))
      stopDisplacedListener e src setup
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  let ro := ← rawOutcome.get
  say (s!"rh|scenario=RH16|ownerTid={src.tid}"
    ++ s!"|acceptRawOutcome={outcomeText ro}|acceptRawKind={kindText ro}|acceptRawText={textText ro}"
    ++ s!"|acceptRawDone={boolText (← rawDone.get)}"
    ++ s!"|acceptRawFailure={(← rawFailure.get).getD "none"}"
    ++ s!"|abortFailure={(← abortFailure.get).getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH18 — two admitted accepts keep their admission order -/

private def tagTextOf (bytes : ByteArray) : String :=
  match String.fromUTF8? bytes with
  | some text => oneLine text
  | none => "-"

/-- A peer that connects, announces its tag, and reads to the end of stream. `connected` is resolved right
after the public connect completes, which is how the scenario orders the two peers. -/
private def taggedPeer (e : Ex) (hooks : LeanIn.Runtime.Hooks) (addr : Std.Net.SocketAddress)
    (tag : ByteArray) (connected : LeanIn.Task.Join Unit) (obs : IO.Ref ClientObs) :
    LeanIn.Task.EAsync IO.Error Unit := do
  try
    let c ← connectL "connect" addr 5000
    liftIO (resolveCell e connected ())
    liftIO (obs.modify (fun o => { o with sent := tag }))
    sendL "send" c hooks tag
    let received ← readConnAll hooks c ByteArray.empty
    liftIO (obs.modify (fun o => { o with received := received, eof := true }))
    liftIO (LeanIn.Runtime.Io.close c)
  catch err =>
    liftIO (clientFail obs err)

private def rh18 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let clientA ← IO.mkRef ({} : ClientObs)
  let clientB ← IO.mkRef ({} : ClientObs)
  let firstTag ← IO.mkRef "-"
  let secondTag ← IO.mkRef "-"
  let firstHex ← IO.mkRef ByteArray.empty
  let secondHex ← IO.mkRef ByteArray.empty
  let firstOutcome ← IO.mkRef (none : Option (String × String))
  let secondOutcome ← IO.mkRef (none : Option (String × String))
  let tgt ← startLoopWorker "target"
  let tagA : ByteArray := "A".toUTF8
  let tagB : ByteArray := "B".toUTF8
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let setup ← liftIO (LeanIn.Task.Join.new
        (α := Except IO.Error (LeanIn.Runtime.Listener × Std.Net.SocketAddress)))
      let gateAck ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let ownerGate ← liftIO Latch.new
      -- The target binds its listener and then leaves native polling: the accept queue cannot drain until
      -- the gate opens, so the two registrations sit in the order the caller admits them.
      liftIO (tgt.runItem (do
        try
          let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
          let addr ← LeanIn.Runtime.Listener.sockName l
          resolveCell e setup (.ok (l, addr))
          resolveCell e gateAck ()
          ownerGate.wait
        catch err => resolveCell e setup (.error err)))
      let (tgtListener, addr) ←
        match ← awaitCellL "addr" setup with
        | .ok pair => pure pair
        | .error err => throw err
      let _ ← awaitCellL "target gate" gateAck
      -- First public accept, then a FIFO launch barrier that proves its initial step ran.
      let acc1 ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Listener.accept tgtListener hooks))
      let bar1 ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _ ← liftIO (LeanIn.Runtime.spawnShared e (do liftIO (resolveCell e bar1 ())))
      let _ ← awaitCellL "first accept launch" bar1
      -- Second public accept, admitted after the first, with the same launch barrier.
      let acc2 ← liftIO (LeanIn.Runtime.spawnShared e (LeanIn.Runtime.Listener.accept tgtListener hooks))
      let bar2 ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let _ ← liftIO (LeanIn.Runtime.spawnShared e (do liftIO (resolveCell e bar2 ())))
      let _ ← awaitCellL "second accept launch" bar2
      -- Peers A then B, each awaited at its connect completion, so the connection order is known.
      let connA ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let taskA ← liftIO (LeanIn.Runtime.spawnShared e
        (taggedPeer e hooks addr tagA connA clientA))
      let _ ← awaitCellL "peer A connected" connA
      let connB ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let taskB ← liftIO (LeanIn.Runtime.spawnShared e
        (taggedPeer e hooks addr tagB connB clientB))
      let _ ← awaitCellL "peer B connected" connB
      liftIO (ownerGate.signal)
      let res1 : Except IO.Error LeanIn.Runtime.Conn ←
        try
          let c ← withWait "first accept" (LeanIn.Task.Async.await acc1)
          pure (.ok c)
        catch err => pure (.error err)
      let res2 : Except IO.Error LeanIn.Runtime.Conn ←
        try
          let c ← withWait "second accept" (LeanIn.Task.Async.await acc2)
          pure (.ok c)
        catch err => pure (.error err)
      -- Both peers are taken now, so one more parked accept cannot steal a tag; it keeps the target owner
      -- polling while the tags are read and the connections closed from this thread.
      liftIO (LeanIn.Runtime.Io.acceptRaw tgtListener (LeanIn.Runtime.sharedPush e) (fun _ => pure ()))
      let _ ←
        match res1 with
        | .error err =>
            liftIO (firstOutcome.set (some (errorKind err, errorText err)))
            pure "-"
        | .ok c =>
            let bytes ← readAtLeast hooks c 1 ByteArray.empty
            liftIO do
              firstHex.set bytes
              firstOutcome.set (some ("ok", ""))
              firstTag.set (tagTextOf bytes)
            try closeWaitL "close first accept" c catch _ => pure ()
            pure (tagTextOf bytes)
      let _ ←
        match res2 with
        | .error err =>
            liftIO (secondOutcome.set (some (errorKind err, errorText err)))
            pure "-"
        | .ok c =>
            let bytes ← readAtLeast hooks c 1 ByteArray.empty
            liftIO do
              secondHex.set bytes
              secondOutcome.set (some ("ok", ""))
              secondTag.set (tagTextOf bytes)
            try closeWaitL "close second accept" c catch _ => pure ()
            pure (tagTextOf bytes)
      let _ ← withWait "peer A done" (LeanIn.Task.Async.await taskA)
      let _ ← withWait "peer B done" (LeanIn.Task.Async.await taskB)
      pure ()
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let fo := ← firstOutcome.get
  let so := ← secondOutcome.get
  say (s!"rh|scenario=RH18|targetTid={tgt.tid}"
    ++ s!"|firstAcceptPeerTag={← firstTag.get}|secondAcceptPeerTag={← secondTag.get}"
    ++ s!"|firstAcceptHex={hexBytes (← firstHex.get)}|secondAcceptHex={hexBytes (← secondHex.get)}"
    ++ s!"|firstAcceptOutcome={outcomeText fo}|secondAcceptOutcome={outcomeText so}"
    ++ s!"|peerSentAHex={hexBytes (← clientA.get).sent}|peerSentBHex={hexBytes (← clientB.get).sent}"
    ++ s!"|clientFailureA={(← clientA.get).failed?.getD "none"}"
    ++ s!"|clientFailureB={(← clientB.get).failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH19 — cancellation across the source commit and a default-context source -/

/-- Hold a loop worker outside native polling: the worker acknowledges that it has entered an item that blocks on
the returned latch, so no drive can happen until the latch is signalled. -/
private def gateWorker (e : Ex) (w : LoopWorker) : LeanIn.Task.EAsync IO.Error Latch := do
  let hold ← liftIO Latch.new
  let ack ← liftIO (LeanIn.Task.Join.new (α := Unit))
  liftIO (w.runItem (do
    resolveCell e ack ()
    hold.wait))
  let _ ← awaitCellL "worker gate" ack
  return hold

/-- Release a gated worker for exactly one public `CarrierLoop.driveOnce`, then re-gate it (`keep = true`) or let
it resume normal driving (`keep = false`). The drive item resolves `done` after the drive returns and, when
`keep`, blocks on the next latch inside the same item, so no further drive can happen until that latch is
signalled. -/
private def stepWorker (e : Ex) (w : LoopWorker) (hold : Latch) (drive keep : Bool) :
    LeanIn.Task.EAsync IO.Error (Latch × LeanIn.Task.Join Unit) := do
  let done ← liftIO (LeanIn.Task.Join.new (α := Unit))
  let next ← liftIO Latch.new
  liftIO (w.runItem (do
    if drive then
      let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce w.loop true
      pure ()
    resolveCell e done ()
    if keep then next.wait))
  liftIO (hold.signal)
  return (next, done)

/-- Fill a target loop's public listener to `maxConn` retained connections through public connect/accept pairs.
Every returned `Conn` is retained. The connecting peers run on `peerW`, not on the caller: retaining `maxConn`
clients would otherwise fill the caller loop's own connection-slot table, and the caller loop is also the target
of the later moves this scenario exercises. -/
private def rh19FillTarget (e : Ex) (w peerW : LoopWorker) (maxConn : Nat)
    (accepted clients : IO.Ref (Array LeanIn.Runtime.Conn))
    (state : IO.Ref (Nat × Nat)) : LeanIn.Task.EAsync IO.Error Unit := do
  let setup ← liftIO (LeanIn.Task.Join.new
    (α := Except IO.Error (LeanIn.Runtime.Listener × Std.Net.SocketAddress)))
  let filled ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Nat))
  let pending ← liftIO
    (Std.Mutex.new (none : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn))))
  liftIO (w.runItem (do
    try
      let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
      let addr ← LeanIn.Runtime.Listener.sockName l
      resolveCell e setup (.ok (l, addr))
      acceptPump e w l pending maxConn 0 filled
    catch err => resolveCell e filled (.error err)))
  let addr ←
    match ← awaitCellL "fill addr" setup with
    | .ok (_, addr) => pure addr
    | .error err => throw err
  for _ in [:maxConn] do
    let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
    liftIO (pending.atomically do
      set (some cell : Option (LeanIn.Task.Join (Except IO.Error LeanIn.Runtime.Conn))))
    let peerCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
    let connectCancel ← liftIO LeanIn.Task.Cancel.new
    let connectCtx := LeanIn.Task.Ctx.unbound connectCancel (LeanIn.Runtime.sharedPush e)
    liftIO (peerW.runItem
      ((LeanIn.Runtime.Io.connect addr 5000).step (fun r _ => resolveCell e peerCell r) connectCtx))
    let peer ←
      match ← awaitCellL "fill connect" peerCell with
      | .ok peer => pure peer
      | .error err => throw err
    liftIO (clients.modify (fun cs => cs.push peer))
    match ← awaitCellL "fill accept" cell with
    | .ok served => liftIO (accepted.modify (fun cs => cs.push served))
    | .error err => throw err
  match ← awaitCellL "fill done" filled with
  | .error err => throw err
  | .ok _ => pure ()
  let kept ← liftIO (accepted.get)
  liftIO (state.set (kept.size, kept.size))

/-- The peer for RH19's post-commit round trip: it reads the moved connection's request, echoes that request
back, and then reads the connection's reply. That gives the pinned operand pairs: the moved connection sent and
read the request, and the peer received the reply. -/
private def rh19EchoClient (hooks : LeanIn.Runtime.Hooks) (addr : Std.Net.SocketAddress)
    (gate : LeanIn.Task.Join Unit) (request reply : ByteArray) (obs : IO.Ref ClientObs) :
    LeanIn.Task.EAsync IO.Error Unit := do
  try
    let c ← connectL "connect" addr 5000
    awaitCellL "echo gate" gate
    let got ← readAtLeast hooks c request.size ByteArray.empty
    liftIO (obs.modify fun o => { o with sent := got })
    sendL "echo" c hooks got
    let back ← readAtLeast hooks c reply.size ByteArray.empty
    liftIO (obs.modify fun o => { o with received := back, eof := true })
    liftIO (LeanIn.Runtime.Io.close c)
  catch err => liftIO (clientFail obs err)

/-- The peer for RH19's target-teardown subcase: it connects, waits for the gate, reads to the end of stream, and
closes, recording only its own close failure. It sends nothing, so the observation is the end of stream the
source commit produces once both the source and the adopted target descriptors are gone. -/
private def rh19AbortPeer (hooks : LeanIn.Runtime.Hooks) (addr : Std.Net.SocketAddress)
    (gate : LeanIn.Task.Join Unit) (obs : IO.Ref ClientObs) (closeFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  try
    let c ← connectL "connect" addr 5000
    awaitCellL "abort peer gate" gate
    let received ← readConnAll hooks c ByteArray.empty
    liftIO (obs.modify fun o => { o with received := received, eof := true })
    let _closed ←
      try
        liftIO (LeanIn.Runtime.Io.close c)
        pure true
      catch err => do
        liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
        pure false
    pure ()
  catch err => liftIO (clientFail obs err)

/-- Carry the moved connection's side of the same round trip: send the request, read the peer's echo of it, send
the reply, and close. -/
private def rh19MovedExchange (e : Ex) (hooks : LeanIn.Runtime.Hooks) (moved : LeanIn.Runtime.Conn)
    (request reply : ByteArray) (gate : LeanIn.Task.Join Unit)
    (clientTask : LeanIn.Task.Task (Except IO.Error Unit))
    (serverRead : IO.Ref ByteArray) (closeFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  liftIO (resolveCell e gate ())
  sendL "send request" moved hooks request
  let got ← readAtLeast hooks moved request.size ByteArray.empty
  liftIO (serverRead.set got)
  sendL "send reply" moved hooks reply
  let closed ←
    try
      closeWaitL "close" moved
      pure true
    catch err => do
      liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
      pure false
  if closed then
    let _ ← withWait "await client" (LeanIn.Task.Async.await clientTask)
    pure ()
  else pure ()

/-- Render a pinned connect's typed failure for the staging record. -/
private def connectFailureText : LeanIn.Runtime.Io.ConnectFailure → String
  | .timedOut => "timedOut"
  | .failed message => "failed: " ++ message
  | .local message => "local: " ++ message

/-- The accepted side of a pinned outbound peer: read the client's request, echo it, read its reply, and close.
The observation keeps the bytes it read and its own failure only. -/
private def rh19AcceptedEcho (hooks : LeanIn.Runtime.Hooks) (c : LeanIn.Runtime.Conn)
    (request reply : ByteArray) (obs : IO.Ref ClientObs) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    let got ← readAtLeast hooks c request.size ByteArray.empty
    liftIO (obs.modify fun o => { o with sent := got })
    sendL "accepted echo" c hooks got
    let back ← readAtLeast hooks c reply.size ByteArray.empty
    liftIO (obs.modify fun o => { o with received := back, eof := true })
    liftIO (LeanIn.Runtime.Io.close c)
  catch err => liftIO (clientFail obs err)

/-- The moved client's side of the pinned round trip: send the request, read its echo, send the reply, and close
the moved connection. -/
private def rh19MovedRoundTrip (hooks : LeanIn.Runtime.Hooks) (moved : LeanIn.Runtime.Conn)
    (request reply : ByteArray) (echoRead : IO.Ref ByteArray)
    (closeFailure : IO.Ref (Option String)) : LeanIn.Task.EAsync IO.Error Unit := do
  sendL "send pinned request" moved hooks request
  let got ← readAtLeast hooks moved request.size ByteArray.empty
  liftIO (echoRead.set got)
  sendL "send pinned reply" moved hooks reply
  let _ ←
    try
      closeWaitL "close pinned moved" moved
      pure true
    catch err => do
      liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
      pure false
  pure ()

private def rh19 : IO UInt32 := do
  -- The capacity bound comes from the production C source through the contract shell, never from a Lean copy.
  let some maxConn ← envNat "REHOME_MAX_CONN" |
    do
      IO.eprintln "rehomeTest: RH19 requires REHOME_MAX_CONN from the contract shell"
      return 2
  let failure ← IO.mkRef (none : Option String)
  let preApplyPending ← IO.mkRef false
  let preCancel ← IO.mkRef (none : Option (String × String))
  let preServerRead ← IO.mkRef ByteArray.empty
  let preClient ← IO.mkRef ({} : ClientObs)
  let preCloseFailure ← IO.mkRef (none : Option String)
  let fillConnected ← IO.mkRef 0
  let targetAccepted ← IO.mkRef 0
  let targetRetained ← IO.mkRef 0
  let postCancelResult ← IO.mkRef "none"
  let postCancelMovedLoop ← IO.mkRef (none : Option Nat)
  let postServerRead ← IO.mkRef ByteArray.empty
  let postClient ← IO.mkRef ({} : ClientObs)
  let postCloseFailure ← IO.mkRef (none : Option String)
  let taskPendingAtCancel ← IO.mkRef false
  let postCommitSourceDrove ← IO.mkRef false
  let postCommitTargetDrove ← IO.mkRef false
  let postCommitCancel ← IO.mkRef (none : Option (String × String))
  let postCommitMovedLoop ← IO.mkRef (none : Option Nat)
  let postCommitServerRead ← IO.mkRef ByteArray.empty
  let postCommitClient ← IO.mkRef ({} : ClientObs)
  let postCommitCloseFailure ← IO.mkRef (none : Option String)
  let teardownSourceDrove ← IO.mkRef false
  let teardownTargetDrove ← IO.mkRef false
  let teardownTaskPending ← IO.mkRef false
  let teardownSourceFinished ← IO.mkRef false
  let teardownWorkerFailure ← IO.mkRef "none"
  let teardownResult ← IO.mkRef "none"
  let teardownMovedLoop ← IO.mkRef (none : Option Nat)
  let teardownServerRead ← IO.mkRef ByteArray.empty
  let teardownClient ← IO.mkRef ({} : ClientObs)
  let teardownCloseFailure ← IO.mkRef (none : Option String)
  let targetAbortSourceDrove ← IO.mkRef false
  let targetAbortTargetDrove ← IO.mkRef false
  let targetAbortTaskPendingAtTeardown ← IO.mkRef false
  let targetAbortWorkerFinished ← IO.mkRef false
  let targetAbortTaskPendingAfterTargetFinish ← IO.mkRef false
  let targetAbortWorkerFinishedBeforeResult ← IO.mkRef false
  let targetAbortResult ← IO.mkRef "none"
  let targetAbortKind ← IO.mkRef "none"
  let targetAbortText ← IO.mkRef "none"
  let targetAbortPeerEof ← IO.mkRef false
  let targetAbortWorkerFailure ← IO.mkRef "none"
  let targetAbortPeerFailure ← IO.mkRef "none"
  let targetAbortCloseFailure ← IO.mkRef (none : Option String)
  let targetAbortPeer ← IO.mkRef ({} : ClientObs)
  let pumpBefore ← IO.mkRef "none"
  let pumpAfterClose ← IO.mkRef "none"
  let defaultMovedLoop ← IO.mkRef (none : Option Nat)
  let defaultServerRead ← IO.mkRef ByteArray.empty
  let defaultClient ← IO.mkRef ({} : ClientObs)
  let defaultCloseFailure ← IO.mkRef (none : Option String)
  let targetTidRef ← IO.mkRef 0
  let reuseSourceTid ← IO.mkRef 0
  let reuseTargetTid ← IO.mkRef 0
  let reuseSourceDrove ← IO.mkRef false
  let reuseTargetDrove ← IO.mkRef false
  let reuseCommitDrove ← IO.mkRef false
  let reuseAcceptDrove ← IO.mkRef false
  let reuseTaskPendingAtCancel ← IO.mkRef false
  let reuseAccept ← IO.mkRef (none : Option (String × String))
  let reuseAcceptDone ← IO.mkRef false
  let reuseAcceptReturnedConn ← IO.mkRef false
  let reuseAcceptLoop ← IO.mkRef (none : Option Nat)
  let reuseCancel ← IO.mkRef (none : Option (String × String))
  let reuseMovedLoop ← IO.mkRef (none : Option Nat)
  let reuseServerRead ← IO.mkRef ByteArray.empty
  let reuseClient ← IO.mkRef ({} : ClientObs)
  let reuseAcceptCloseFailure ← IO.mkRef (none : Option String)
  let reuseCloseFailure ← IO.mkRef (none : Option String)
  let pinnedSourceTid ← IO.mkRef (none : Option Nat)
  let pinnedTargetTid ← IO.mkRef (none : Option Nat)
  let pinnedPinsBefore ← IO.mkRef false
  let pinnedPinsAfter ← IO.mkRef false
  let pinnedRouteBeforeTid ← IO.mkRef (none : Option Nat)
  let pinnedRouteAfterTid ← IO.mkRef (none : Option Nat)
  let pinnedRouteFailure ← IO.mkRef (none : Option String)
  let pinnedResult ← IO.mkRef (none : Option (String × String))
  let pinnedMovedLoop ← IO.mkRef (none : Option Nat)
  let pinnedServerRead ← IO.mkRef ByteArray.empty
  let pinnedPeerObs ← IO.mkRef ({} : ClientObs)
  let pinnedCloseFailure ← IO.mkRef (none : Option String)
  let stopSourceTid ← IO.mkRef (none : Option Nat)
  let stopTargetTid ← IO.mkRef (none : Option Nat)
  let stopTaskPendingAtRequest ← IO.mkRef false
  let stopHeldAtRequest ← IO.mkRef false
  let stopRequestIssued ← IO.mkRef false
  let stopResult ← IO.mkRef (none : Option (String × String))
  let stopMovedLoop ← IO.mkRef (none : Option Nat)
  let stopRouteTid ← IO.mkRef (none : Option Nat)
  let stopRouteFailure ← IO.mkRef (none : Option String)
  let stopWorkerFinished ← IO.mkRef false
  let stopWorkerFailure ← IO.mkRef (none : Option String)
  let stopBeforeSourceTid ← IO.mkRef (none : Option Nat)
  let stopBeforeTargetTid ← IO.mkRef (none : Option Nat)
  let stopBeforeSourceDrove ← IO.mkRef false
  let stopBeforeTargetDrove ← IO.mkRef false
  let stopBeforeTaskPendingAtRequest ← IO.mkRef false
  let stopBeforeStopStarted ← IO.mkRef false
  let stopBeforeStopPendingBeforeRelease ← IO.mkRef false
  let stopBeforeStopSettledAfterRelease ← IO.mkRef false
  let stopBeforeResult ← IO.mkRef (none : Option (String × String))
  let stopBeforeMovedLoop ← IO.mkRef (none : Option Nat)
  let stopBeforePeerEof ← IO.mkRef false
  let stopBeforePeer ← IO.mkRef ({} : ClientObs)
  let stopBeforeCloseFailure ← IO.mkRef (none : Option String)
  let stopBeforeTgtFinished ← IO.mkRef false
  let parkTargetTid ← IO.mkRef (none : Option Nat)
  let parkedAck ← IO.mkRef false
  let parkTaskPendingAtCancel ← IO.mkRef false
  let parkCancelIssued ← IO.mkRef false
  let parkPendingAfterCancel ← IO.mkRef false
  let parkGateReleased ← IO.mkRef false
  let parkTaskSettled ← IO.mkRef false
  let parkResult ← IO.mkRef "none"
  let parkMovedLoop ← IO.mkRef (none : Option Nat)
  let parkMovedConn ← IO.mkRef (none : Option LeanIn.Runtime.Conn)
  let parkClient ← IO.mkRef ({} : ClientObs)
  let parkServerRead ← IO.mkRef ByteArray.empty
  let parkCloseFailure ← IO.mkRef (none : Option String)
  let parkPeerFailure ← IO.mkRef "none"
  -- A listener bound here, before any carrier loop exists on this thread, belongs to the default context (0).
  let defaultBound ←
    try
      let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
      let addr ← LeanIn.Runtime.Listener.sockName l
      pure (some ((l, addr) : LeanIn.Runtime.Listener × Std.Net.SocketAddress))
    catch _ => pure none
  let preSrc ← startLoopWorker "pre-source"
  let preTgt ← startLoopWorker "pre-target"
  let postSrc ← startLoopWorker "post-source"
  let fillPeers ← startLoopWorker "fill-peers"
  let commitSrc ← startLoopWorker "commit-source"
  let teardownSrc ← startLoopWorker "teardown-source"
  let targetAbortSrc ← startLoopWorker "target-abort-source"
  let targetAbortTgt ← startLoopWorker "target-abort-target"
  let reuseSrc ← startLoopWorker "reuse-source"
  let reuseTgt ← startLoopWorker "reuse-target"
  let reuseCaller ← startHeldExecutor
  let pinPeerW ← startLoopWorker "pinned-peer"
  let pinnedTgt ← startLoopWorker "pinned-target"
  let stopPeerW ← startLoopWorker "stop-peer"
  let stopTgt ← startLoopWorker "stop-target"
  let stopCaller ← startHeldExecutor
  let stopBeforeSrc ← startLoopWorker "stop-before-source"
  let stopBeforeTgt ← startLoopWorker "stop-before-target"
  let stopBeforeCaller ← startHeldExecutor
  let abortCaller ← startHeldExecutor
  let parkSrc ← startLoopWorker "park-source"
  let parkTgt ← startLoopWorker "park-target"
  let parkCaller ← startHeldExecutor
  let preRequest : ByteArray := "rh19-request\n".toUTF8
  let preReply : ByteArray := "rh19-reply\n".toUTF8
  let movedRequest : ByteArray := "rh19-moved-request\n".toUTF8
  let movedReply : ByteArray := "rh19-moved-reply\n".toUTF8
  let defRequest : ByteArray := "rh19-default-request\n".toUTF8
  let defReply : ByteArray := "rh19-default-reply\n".toUTF8
  let commitRequest : ByteArray := "rh19-post-commit-request\n".toUTF8
  let commitReply : ByteArray := "rh19-post-commit-reply\n".toUTF8
  let teardownRequest : ByteArray := "rh19-post-teardown-request\n".toUTF8
  let teardownReply : ByteArray := "rh19-post-teardown-reply\n".toUTF8
  let reuseRequest : ByteArray := "rh19-reuse-request\n".toUTF8
  let reuseReply : ByteArray := "rh19-reuse-reply\n".toUTF8
  let pinnedRequest : ByteArray := "rh19-pinned-request\n".toUTF8
  let pinnedReply : ByteArray := "rh19-pinned-reply\n".toUTF8
  let parkRequest : ByteArray := "rh19-composed-request\n".toUTF8
  let parkReply : ByteArray := "rh19-composed-reply\n".toUTF8
  let outcome ←
    runOnCaller fun e lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let callerTid ← liftIO threadNat
      liftIO (targetTidRef.set callerTid)
      -- ── the default-context source lost its pump and is restarted by the move ──
      -- This runs before any carrier loop binds a listener: `Io.pumpTid?` reports a carrier listener's owner
      -- first when one is registered, and the contract observes the default pump itself.
      match defaultBound with
      | none => throw (.userError "rehomeTest: RH19 could not bind the default-context listener")
      | some (defaultListener, defaultAddr) =>
        let before ← liftIO LeanIn.Runtime.Io.pumpTid?
        liftIO (pumpBefore.set (match before with
          | some tid => s!"some {tid}"
          | none => "none"))
        let defaultGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let defaultClientTask ← liftIO (LeanIn.Runtime.spawnShared e
          (clientExchange hooks defaultAddr defRequest defaultGate defaultClient))
        let defaultConn ← withWait "default accept" (LeanIn.Runtime.Listener.accept defaultListener hooks)
        -- Closing the default listener stops its accept side. The public driver handoff then retires the pump
        -- (the contract's "after close" observation); only the pump's own exit sets `pumpTid?` to none.
        liftIO (LeanIn.Runtime.Listener.close defaultListener)
        let evicted ← try
            liftIO LeanIn.Runtime.Io.takeover
            liftIO LeanIn.Runtime.Io.releaseDriver
            pure true
          catch _ => pure false
        unless evicted do
          throw (.userError "rehomeTest: RH19 could not retire the default pump")
        -- The public observation must be waited for, not sampled: the pump's own exit is what clears it, and
        -- a single read can catch the thread still inside its final iteration.
        let rec waitPumpGone : Nat → LeanIn.Task.EAsync IO.Error Bool
          | 0 => pure false
          | n + 1 => do
              match ← liftIO LeanIn.Runtime.Io.pumpTid? with
              | none => pure true
              | some _ => do
                  liftIO (IO.sleep 1)
                  waitPumpGone n
        unless ← waitPumpGone 5000 do
          throw (.userError "rehomeTest: RH19 the default pump did not report its exit")
        let after ← liftIO LeanIn.Runtime.Io.pumpTid?
        liftIO (pumpAfterClose.set (match after with
          | some tid => s!"some {tid}"
          | none => "none"))
        let defaultTask ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Conn.rehome defaultConn lp))
        let defaultMoved ← withWait "default rehome" (LeanIn.Task.Async.await defaultTask)
        let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? defaultMoved)
        liftIO (defaultMovedLoop.set ml)
        serveAfterRefusal e hooks defaultMoved defRequest defReply defaultGate defaultClientTask
          defaultClient defaultServerRead defaultCloseFailure
        -- The restarted pump would otherwise keep polling the default loop and hold the process at exit;
        -- retire it through the same public handoff and wait for its own exit before reporting.
        let _ ← try
            liftIO LeanIn.Runtime.Io.takeover
            liftIO LeanIn.Runtime.Io.releaseDriver
          catch _ => pure ()
        unless ← waitPumpGone 5000 do
          throw (.userError "rehomeTest: RH19 the restarted default pump did not report its exit")
      -- ── admitted, not applied: cancellation before the source commit ──
      let addrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let connCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e preSrc addrCell connCell)
      let addr ← awaitCellL "pre addr" addrCell
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr preRequest gate preClient))
      let accepted ← awaitCellL "pre conn" connCell
      match accepted with
      | .error err => throw err
      | .ok acc =>
        let c := acc.conn
        -- Hold the source owner outside native polling, so the queued move cannot be applied.
        let gateAck ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let ownerGate ← liftIO Latch.new
        liftIO (preSrc.runItem (do
          try
            resolveCell e gateAck ()
            ownerGate.wait
          catch _ => resolveCell e gateAck ()))
        let _ ← awaitCellL "pre source gate" gateAck
        let rehomeTask ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Conn.rehome c preTgt.loop))
        let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _barrierTask ← liftIO (LeanIn.Runtime.spawnShared e
          (do liftIO (resolveCell e barrier ())))
        let _ ← awaitCellL "pre launch barrier" barrier
        -- The task's cell is unresolved after its first step while the source cannot apply the move: the move
        -- is admitted (its in-flight mark and commit reservation published) and still unapplied.
        match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
        | none => liftIO (preApplyPending.set true)
        | some _ => throw (.userError
            "rehomeTest: RH19 the move completed or refused before its source owner was released")
        -- Cancel while the source is still gated, then await the same cell as the cleanup barrier.
        liftIO (LeanIn.Task.Task.cancel rehomeTask (LeanIn.Runtime.sharedPush e)
          (.error (.userError "RH19 cancellation sentinel")))
        let cancelled ← awaitCellL "pre cancel" rehomeTask.cell
        liftIO (preCancel.set (some
          (match cancelled with
            | .error err => (errorKind err, errorText err)
            | .ok _ => ("ok", ""))))
        -- Only after cleanup: release the source owner and prove the original connection still serves. A
        -- parked foreign accept keeps that owner polling while this carrier submits the round trip; without it
        -- the worker would park in its executor and miss the submissions.
        liftIO (ownerGate.signal)
        let _keepalive ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Listener.accept acc.listener hooks))
        serveAfterRefusal e hooks c preRequest preReply gate clientTask preClient preServerRead
          preCloseFailure
      -- ── the cancelled move must leave no adopted connection or slot behind ──
      let preAccepted ← liftIO (IO.mkRef (#[] : Array LeanIn.Runtime.Conn))
      let preClients ← liftIO (IO.mkRef (#[] : Array LeanIn.Runtime.Conn))
      let fillState ← liftIO (IO.mkRef (0, 0))
      rh19FillTarget e preTgt fillPeers maxConn preAccepted preClients fillState
      let (filled, retained) ← liftIO (fillState.get)
      liftIO do
        fillConnected.set filled
        targetAccepted.set filled
        targetRetained.set retained
      -- ── completion wins after the source commit ──
      let postAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let postConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e postSrc postAddrCell postConnCell)
      let postAddr ← awaitCellL "post addr" postAddrCell
      let movedGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let movedClientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (rh19EchoClient hooks postAddr movedGate movedRequest movedReply postClient))
      let postAccepted ← awaitCellL "post conn" postConnCell
      match postAccepted with
      | .error err => throw err
      | .ok acc =>
        let movedTask ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Conn.rehome acc.conn lp))
        let delivered ← awaitCellL "post rehome" movedTask.cell
        match delivered with
        | .error err => throw err
        | .ok _ => do
            -- Cancel after delivery: the cell must keep the moved Conn and the loop it names.
            liftIO (LeanIn.Task.Task.cancel movedTask (LeanIn.Runtime.sharedPush e)
              (.error (.userError "RH19 cancellation sentinel")))
            match ← liftIO (LeanIn.Task.Join.value? movedTask.cell) with
            | some (.ok kept) => do
                liftIO (postCancelResult.set "ok")
                let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? kept)
                liftIO (postCancelMovedLoop.set ml)
                rh19MovedExchange e hooks kept movedRequest movedReply movedGate movedClientTask
                  postServerRead postCloseFailure
            | some (.error err) =>
                liftIO (postCancelResult.set (errorKind err))
            | none => liftIO (postCancelResult.set "none")
      -- ── commit admitted, delivery pending: cancellation loses and the moved Conn is delivered ──
      let cAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let cConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e commitSrc cAddrCell cConnCell)
      let cAddr ← awaitCellL "commit src addr" cAddrCell
      let cGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let cClientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks cAddr commitRequest cGate postCommitClient))
      let cAccepted ← awaitCellL "commit src conn" cConnCell
      match cAccepted with
      | .error err => throw err
      | .ok ac =>
        -- The source owner is held outside native polling before the move starts: the move is admitted by its
        -- native submission but cannot be applied until this step releases it for exactly one drive. The target
        -- is the caller's own loop, whose owner is this thread, so this step can drive it once itself; the
        -- source then stays gated ahead of applying the commit that drive admits.
        let srcHold ← gateWorker e commitSrc
        let srcHoldRef ← liftIO (IO.mkRef (some srcHold))
        let releaseSrc : IO Unit := do
          match ← srcHoldRef.get with
          | some h => h.signal
          | none => pure ()
        let gated : LeanIn.Task.EAsync IO.Error Unit := do
          let rehomeTask ← liftIO (LeanIn.Runtime.spawnShared e
            (LeanIn.Runtime.Conn.rehome ac.conn lp))
          let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let _barrierTask ← liftIO (LeanIn.Runtime.spawnShared e
            (do liftIO (resolveCell e barrier ())))
          let _ ← awaitCellL "commit launch barrier" barrier
          match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
          | none => pure ()
          | some _ => throw (.userError
              "rehomeTest: RH19 the move settled before the source applied it")
          -- One source drive applies SUB_REHOME and queues the duplicated descriptor; the item then blocks, so
          -- the source cannot apply the commit the target has not admitted yet.
          let (srcHold1, srcDone) ← stepWorker e commitSrc srcHold true true
          liftIO (srcHoldRef.set (some srcHold1))
          let _ ← awaitCellL "commit src apply" srcDone
          liftIO (postCommitSourceDrove.set true)
          -- One drive of this caller's loop applies SUB_REHOME_FD and admits the source commit. Its adoption
          -- acknowledgement is queued for the executor rather than run inline, so the public task cell is
          -- still unresolved when the cancellation below is requested.
          -- The run-on driver may already have driven this loop while the source drive was awaited; this
          -- call flushes the adoption if it has not, and the returned value says only which of the two
          -- happened. The pending task cell below and the delivered Conn establish that the commit is owned.
          let _ ← liftIO (LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true)
          liftIO (postCommitTargetDrove.set true)
          -- Commit is admitted and the source has not applied it: only a cancellation can decide now, and the
          -- cell must still be unresolved when it is requested.
          match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
          | none => liftIO (taskPendingAtCancel.set true)
          | some _ => throw (.userError
              "rehomeTest: RH19 the move settled before the post-commit cancellation")
          liftIO (LeanIn.Task.Task.cancel rehomeTask (LeanIn.Runtime.sharedPush e)
            (.error (.userError "RH19 cancellation sentinel")))
          -- Release the source permanently; it applies the commit and the reserved completion must win.
          let (_srcNext, srcDone2) ← stepWorker e commitSrc srcHold1 true false
          liftIO (srcHoldRef.set none)
          let _ ← awaitCellL "commit src release" srcDone2
          match ← awaitCellL "commit result" rehomeTask.cell with
          | .error err =>
              liftIO (postCommitCancel.set (some (errorKind err, errorText err)))
              liftIO (recordFailure failure err)
          | .ok moved =>
              liftIO (postCommitCancel.set (some ("ok", "")))
              let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
              liftIO (postCommitMovedLoop.set ml)
              serveAfterRefusal e hooks moved commitRequest commitReply cGate cClientTask
                postCommitClient postCommitServerRead postCommitCloseFailure
              match ← liftIO (postCommitCloseFailure.get) with
              | some s => throw (.userError s!"rehomeTest: RH19 post-commit close: {s}")
              | none => pure ()
        try
          gated
        catch err =>
          liftIO releaseSrc
          throw err
        liftIO releaseSrc
      -- ── source-worker teardown, before delivery: the admitted commit still delivers ──
      let tAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let tConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e teardownSrc tAddrCell tConnCell)
      let tAddr ← awaitCellL "teardown src addr" tAddrCell
      let tGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let tClientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks tAddr teardownRequest tGate teardownClient))
      let tAccepted ← awaitCellL "teardown src conn" tConnCell
      match tAccepted with
      | .error err => throw err
      | .ok ac =>
        -- The same ordered gate: source held, public rehome spawned with its cell pending, one source drive
        -- that applies SUB_REHOME and queues the descriptor, then the owner re-gated ahead of another drive.
        let srcHold ← gateWorker e teardownSrc
        let rehomeTask ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Conn.rehome ac.conn lp))
        let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _barrierTask ← liftIO (LeanIn.Runtime.spawnShared e
          (do liftIO (resolveCell e barrier ())))
        let _ ← awaitCellL "teardown launch barrier" barrier
        match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
        | none => pure ()
        | some _ => throw (.userError
            "rehomeTest: RH19 the teardown move settled before the source applied it")
        let (srcHold1, srcDone) ← stepWorker e teardownSrc srcHold true true
        let _ ← awaitCellL "teardown src apply" srcDone
        liftIO (teardownSourceDrove.set true)
        -- The caller's own loop applies SUB_REHOME_FD and admits the source commit; the adoption
        -- acknowledgement is queued rather than run inline, so the task cell is still pending afterwards.
        -- The run-on driver may already have driven this loop while the source drive was awaited; this call
        -- flushes the adoption if it has not. The pending task cell and the delivered Conn establish that the
        -- commit is owned before the source owner is torn down.
        let _ ← liftIO (LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true)
        liftIO (teardownTargetDrove.set true)
        match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
        | none => liftIO (teardownTaskPending.set true)
        | some _ => throw (.userError
            "rehomeTest: RH19 the teardown move settled before the source teardown")
        -- Request the owner's stop before releasing the gate, so its next iteration observes the stop
        -- instead of applying the admitted commit; the worker then runs its own loop teardown and exits.
        liftIO (teardownSrc.stop.set true)
        liftIO (srcHold1.signal)
        let wf ← liftIO teardownSrc.finish
        liftIO do
          teardownSourceFinished.set true
          teardownWorkerFailure.set (wf.getD "none")
        match ← awaitCellL "teardown result" rehomeTask.cell with
        | .error err => liftIO (teardownResult.set (errorKind err))
        | .ok moved =>
            liftIO (teardownResult.set "ok")
            let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
            liftIO (teardownMovedLoop.set ml)
            serveAfterRefusal e hooks moved teardownRequest teardownReply tGate tClientTask
              teardownClient teardownServerRead teardownCloseFailure
            match ← liftIO (teardownCloseFailure.get) with
            | some s => throw (.userError s!"rehomeTest: RH19 teardown close: {s}")
            | none => pure ()
      -- ── target stop requested before its adoption drive, before delivery: stop wins before reservation ──
      -- A distinct target worker owns the target loop, so its stop is a public stop rather than the caller
      -- loop's own drive. The source drives once to queue the duplicated descriptor; the public target stop is
      -- then requested on the target's owner lane before the target's adoption/reservation drive, so that drive
      -- cannot publish `.ok moved` or take the delivery reservation. The target is finished and joined while the
      -- source stays gated, then the source is released and the public result is read.
      let taAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let taConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e targetAbortSrc taAddrCell taConnCell)
      let taAddr ← awaitCellL "target-abort src addr" taAddrCell
      let taGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let taClientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (rh19AbortPeer hooks taAddr taGate targetAbortPeer targetAbortCloseFailure))
      let taAccepted ← awaitCellL "target-abort src conn" taConnCell
      match taAccepted with
      | .error err => throw err
      | .ok ac =>
        let tgtHoldRef ← liftIO (IO.mkRef (none : Option Latch))
        let srcHoldRef ← liftIO (IO.mkRef (none : Option Latch))
        let callerHoldRef ← liftIO (IO.mkRef (none : Option Latch))
        let releaseHolds : IO Unit := do
          match ← tgtHoldRef.get with
          | some h => h.signal
          | none => pure ()
          match ← srcHoldRef.get with
          | some h => h.signal
          | none => pure ()
          match ← callerHoldRef.get with
          | some h => h.signal
          | none => pure ()
        let gated : LeanIn.Task.EAsync IO.Error Unit := do
          -- Gate the target before it can apply the adoption and the source before it can apply the commit.
          let tgtHold ← gateWorker e targetAbortTgt
          liftIO (tgtHoldRef.set (some tgtHold))
          let srcHold ← gateWorker e targetAbortSrc
          liftIO (srcHoldRef.set (some srcHold))
          -- The caller's move runs on a held executor: its `.ok` handoff must not acquire a delivery
          -- reservation before the target stop is requested, so this target abort is a pre-handoff stop and
          -- the delivery later refuses through close-before-refusal.
          let rehomeTask ← liftIO (LeanIn.Runtime.spawnShared abortCaller.exec
            (LeanIn.Runtime.Conn.rehome ac.conn targetAbortTgt.loop))
          let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let _barrierTask ← liftIO (LeanIn.Runtime.spawnShared abortCaller.exec
            (do liftIO (resolveCell e barrier ())))
          let _ ← awaitCellL "target-abort launch barrier" barrier
          let callerHold ← liftIO Latch.new
          let holdAck ← liftIO Latch.new
          liftIO (callerHoldRef.set (some callerHold))
          liftIO (pushRaw abortCaller.exec "target-abort caller" (do
            holdAck.signal
            callerHold.wait))
          liftIO holdAck.wait
          match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
          | none => pure ()
          | some _ => throw (.userError
              "rehomeTest: RH19 the target-abort move settled before the source applied it")
          -- One source drive applies SUB_REHOME and queues the duplicated descriptor; the owner is re-gated
          -- ahead of another drive so it cannot apply the commit the target has not admitted yet.
          let (srcHold1, srcDone) ← stepWorker e targetAbortSrc srcHold true true
          liftIO (srcHoldRef.set (some srcHold1))
          let _ ← awaitCellL "target-abort src apply" srcDone
          liftIO (targetAbortSourceDrove.set true)
          -- Request the public target stop on the target's own owner lane before the target's adoption drive.
          -- Nothing is reserved on the target here, so the stop cannot wait on the held caller, and it settles
          -- the pending target-side handoff with the typed teardown refusal. The ordered item queue then runs
          -- the target's adoption drive after that stop: it reaches the native run, so the queued transfer is
          -- applied and its commit queued, but the stopping target cannot publish `.ok moved` or take a
          -- delivery reservation.
          let stopDone ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let driveDone ← liftIO (LeanIn.Task.Join.new (α := Unit))
          liftIO (targetAbortTgt.runItem (do
            LeanIn.Runtime.Io.CarrierLoop.stop targetAbortTgt.loop
            resolveCell e stopDone ()))
          liftIO (targetAbortTgt.runItem (do
            let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce targetAbortTgt.loop false
            resolveCell e driveDone ()))
          liftIO (tgtHoldRef.set none)
          liftIO (tgtHold.signal)
          let _ ← awaitCellL "target-abort target stop" stopDone
          let _ ← awaitCellL "target-abort tgt drive" driveDone
          liftIO (targetAbortTargetDrove.set true)
          match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
          | none => liftIO (targetAbortTaskPendingAtTeardown.set true)
          | some _ => throw (.userError
              "rehomeTest: RH19 the target-abort move settled before the target teardown")
          -- Finish and join the target worker while the source is still gated: the target loop and whatever
          -- handle its adoption drive took are gone before the source releases the commit.
          let twf ← liftIO targetAbortTgt.finish
          liftIO do
            targetAbortWorkerFinished.set true
            targetAbortWorkerFailure.set (twf.getD "none")
          match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
          | none =>
              liftIO do
                targetAbortTaskPendingAfterTargetFinish.set true
                targetAbortWorkerFinishedBeforeResult.set true
          | some _ => throw (.userError
              "rehomeTest: RH19 the target-abort move settled before the target worker finished")
          -- Release the source owner permanently; it applies the admitted commit and closes the old descriptor.
          let (_srcNext, srcDone2) ← stepWorker e targetAbortSrc srcHold1 true false
          liftIO (srcHoldRef.set none)
          let _ ← awaitCellL "target-abort src release" srcDone2
          -- Release the held caller: the stop that preceded the adoption drive already refused the handoff.
          liftIO (callerHold.signal)
          liftIO (callerHoldRef.set none)
          match ← awaitCellL "target-abort result" rehomeTask.cell with
          | .error err => liftIO do
              targetAbortResult.set "refused"
              targetAbortKind.set (errorKind err)
              targetAbortText.set (errorText err)
          | .ok _ => liftIO do
              targetAbortResult.set "ok"
              targetAbortKind.set "ok"
              targetAbortText.set ""
          -- The peer reads end of stream once both the source and the adopted target descriptors are gone.
          liftIO (resolveCell e taGate ())
          let _ ← withWait "target-abort await peer" (LeanIn.Task.Async.await taClientTask)
          let taObs ← liftIO targetAbortPeer.get
          liftIO do
            targetAbortPeerEof.set taObs.eof
            targetAbortPeerFailure.set (taObs.failed?.getD "none")
        try
          gated
        catch err =>
          liftIO releaseHolds
          throw err
      -- ── source slot reused after the commit, before delivery: the same cell still yields the moved Conn ──
      -- A fresh source loop holds exactly one accepted connection in its only occupied slot; the target is a
      -- distinct worker; the rehome step and every completion it produces resume on a held one-worker caller
      -- executor. Ordering is the public gate sequence: source apply, target commit, source commit, replacement
      -- peer, replacement accept, and only then the cancellation and the caller's release.
      let rAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let rConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e reuseSrc rAddrCell rConnCell)
      let rAddr ← awaitCellL "reuse src addr" rAddrCell
      let rGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let rClientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (rh19EchoClient hooks rAddr rGate reuseRequest reuseReply reuseClient))
      let rAccepted ← awaitCellL "reuse src conn" rConnCell
      match rAccepted with
      | .error err => throw err
      | .ok rAc => do
        liftIO do
          reuseSourceTid.set reuseSrc.tid
          reuseTargetTid.set reuseTgt.tid
        -- A parked foreign accept keeps a loop's owner polling, which is what lets this step submit work whose
        -- completion that owner must drive: the replacement connection's close on the source loop and the moved
        -- connection's round trip on the target loop. The target loop has no listener of its own, so one is
        -- bound for this purpose. Each keepalive is an ordinary public accept that never completes.
        let tgtListenerCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Listener))
        liftIO (reuseTgt.runItem (do
          let r ← try pure (.ok (← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)))
                   catch err => pure (.error err)
          resolveCell e tgtListenerCell r))
        let tgtListener ←
          match ← awaitCellL "reuse target listener" tgtListenerCell with
          | .ok l => pure l
          | .error err => throw err
        let keepPolling (l : LeanIn.Runtime.Listener) : LeanIn.Task.EAsync IO.Error Unit := do
          let _ ← LeanIn.Runtime.Listener.accept l hooks
          pure ()
        let _tgtKeepalive ← liftIO (LeanIn.Runtime.spawnShared e (keepPolling tgtListener))
        let srcHoldRef ← liftIO (IO.mkRef (none : Option Latch))
        let tgtHoldRef ← liftIO (IO.mkRef (none : Option Latch))
        let callerHoldRef ← liftIO (IO.mkRef (none : Option Latch))
        let releaseHolds : IO Unit := do
          match ← srcHoldRef.get with
          | some h => h.signal
          | none => pure ()
          match ← tgtHoldRef.get with
          | some h => h.signal
          | none => pure ()
          match ← callerHoldRef.get with
          | some h => h.signal
          | none => pure ()
        let gated : LeanIn.Task.EAsync IO.Error Unit := do
          -- Both owners are gated before the move starts, so neither the source apply nor the target adoption
          -- runs until this step releases it for exactly one drive.
          let srcHold ← gateWorker e reuseSrc
          liftIO (srcHoldRef.set (some srcHold))
          let tgtHold ← gateWorker e reuseTgt
          liftIO (tgtHoldRef.set (some tgtHold))
          let rehomeTask ← liftIO (LeanIn.Runtime.spawnShared reuseCaller.exec
            (LeanIn.Runtime.Conn.rehome rAc.conn reuseTgt.loop))
          let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let _barrierTask ← liftIO (LeanIn.Runtime.spawnShared reuseCaller.exec
            (do liftIO (resolveCell e barrier ())))
          let _ ← awaitCellL "reuse launch barrier" barrier
          match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
          | none => pure ()
          | some _ => throw (.userError
              "rehomeTest: RH19 the reuse move settled before the source applied it")
          -- One source drive applies SUB_REHOME and queues the duplicated descriptor; the owner is re-gated
          -- ahead of another drive, so it cannot apply the commit the target has not admitted yet.
          let (srcHold1, srcDone) ← stepWorker e reuseSrc srcHold true true
          liftIO (srcHoldRef.set (some srcHold1))
          let _ ← awaitCellL "reuse source apply" srcDone
          liftIO (reuseSourceDrove.set true)
          -- Hold the caller executor at one plain latch item before the target drive: the adoption
          -- acknowledgement the target queues cannot run until this latch is signalled.
          let callerAck ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let callerHold ← liftIO Latch.new
          liftIO (callerHoldRef.set (some callerHold))
          liftIO (pushRaw reuseCaller.exec "reuse caller" (do
            resolveCell e callerAck ()
            callerHold.wait))
          let _ ← awaitCellL "reuse caller hold" callerAck
          -- One target drive applies SUB_REHOME_FD and admits the commit.
          let (_tgtHold1, tgtDone) ← stepWorker e reuseTgt tgtHold true false
          liftIO (tgtHoldRef.set none)
          let _ ← awaitCellL "reuse target apply" tgtDone
          liftIO (reuseTargetDrove.set true)
          -- One more source drive applies SUB_REHOME_COMMIT; its poll runs the close callback that frees the
          -- source slot before the drive returns.
          let (srcHold2, commitDone) ← stepWorker e reuseSrc srcHold1 true true
          liftIO (srcHoldRef.set (some srcHold2))
          let _ ← awaitCellL "reuse commit drive" commitDone
          liftIO (reuseCommitDrove.set true)
          -- Only after that drive returned does the replacement peer connect.
          let replPeerCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
          let replTask : LeanIn.Task.EAsync IO.Error Unit := do
            let r ← try pure (.ok (← connectL "reuse replacement peer" rAddr 5000))
                     catch err => pure (.error err)
            liftIO (resolveCell e replPeerCell r)
          let _replTask ← liftIO (LeanIn.Runtime.spawnShared e replTask)
          let replPeer ←
            match ← awaitCellL "reuse replacement peer" replPeerCell with
            | .ok c => pure c
            | .error err => throw err
          -- The public accept is registered on the same source listener with its completion resumed on the
          -- held caller executor, and the source owner then drives once more into the freed first slot.
          let acceptCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Conn))
          let acceptCancel ← liftIO LeanIn.Task.Cancel.new
          let acceptCtx := LeanIn.Task.Ctx.unbound acceptCancel (LeanIn.Runtime.sharedPush reuseCaller.exec)
          liftIO ((LeanIn.Runtime.Listener.accept rAc.listener hooks).step
            (fun r _ => resolveCell e acceptCell r) acceptCtx)
          let (_srcHold3, acceptDone) ← stepWorker e reuseSrc srcHold2 true false
          liftIO (srcHoldRef.set none)
          let _ ← awaitCellL "reuse accept drive" acceptDone
          liftIO (reuseAcceptDrove.set true)
          -- Keep the source owner polling for the replacement connection's close below; the keepalive accept
          -- never completes and only holds that loop's drive obligation open.
          let _srcKeepalive ← liftIO (LeanIn.Runtime.spawnShared e (keepPolling rAc.listener))
          -- The accept's completion is queued behind the held latch and the rehome cell is still unresolved.
          match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
          | none => liftIO (reuseTaskPendingAtCancel.set true)
          | some _ => throw (.userError
              "rehomeTest: RH19 the reuse move settled before the cancellation")
          liftIO (LeanIn.Task.Task.cancel rehomeTask (LeanIn.Runtime.sharedPush e)
            (.error (.userError "RH19 cancellation sentinel")))
          -- Release the held caller executor; the queued adoption, finish and accept completions run, and the
          -- committed move must still resolve this same cell with the moved Conn.
          liftIO (callerHold.signal)
          let delivered ← awaitCellL "reuse result" rehomeTask.cell
          let acceptResult ← awaitCellL "reuse accept" acceptCell
          liftIO (reuseAcceptDone.set true)
          match acceptResult with
          | .ok served =>
              liftIO do
                reuseAccept.set (some ("ok", ""))
                reuseAcceptReturnedConn.set true
              let al ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? served)
              liftIO (reuseAcceptLoop.set al)
              let _ ←
                try
                  closeWaitL "reuse accept close" served
                  pure true
                catch err => do
                  liftIO (reuseAcceptCloseFailure.set (some (errorKind err ++ ":" ++ errorText err)))
                  pure false
              match delivered with
              | .error err => liftIO (reuseCancel.set (some (errorKind err, errorText err)))
              | .ok moved =>
                  liftIO (reuseCancel.set (some ("ok", "")))
                  let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
                  liftIO (reuseMovedLoop.set ml)
                  rh19MovedExchange e hooks moved reuseRequest reuseReply rGate rClientTask
                    reuseServerRead reuseCloseFailure
              liftIO (LeanIn.Runtime.Io.close replPeer)
          | .error err =>
              liftIO (reuseAccept.set (some (errorKind err, errorText err)))
              match delivered with
              | .error e2 => liftIO (reuseCancel.set (some (errorKind e2, errorText e2)))
              | .ok moved =>
                  liftIO (reuseCancel.set (some ("ok", "")))
                  let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
                  liftIO (reuseMovedLoop.set ml)
                  rh19MovedExchange e hooks moved reuseRequest reuseReply rGate rClientTask
                    reuseServerRead reuseCloseFailure
              liftIO (LeanIn.Runtime.Io.close replPeer)
        try
          gated
        catch err =>
          liftIO releaseHolds
          throw err
      -- ── pinned outbound route: the moved Conn keeps its original pinned source-owner route ──
      let pinAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let pinConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e pinPeerW pinAddrCell pinConnCell)
      let pinAddr ← awaitCellL "pinned peer addr" pinAddrCell
      let pinCell ← liftIO (LeanIn.Task.Join.new (α := Except LeanIn.Runtime.Io.ConnectFailure
        (LeanIn.Runtime.Conn × LeanIn.Sched.Executor.OwnerToken × Nat)))
      let pinConnect : LeanIn.Task.EAsync LeanIn.Runtime.Io.ConnectFailure
          (LeanIn.Runtime.Conn × LeanIn.Sched.Executor.OwnerToken × Nat) :=
        LeanIn.Runtime.Io.connectPinnedChecked pinAddr 5000
      let pinConnectTask : LeanIn.Task.EAsync LeanIn.Runtime.Io.ConnectFailure Unit := do
        let r ← try
            let x ← pinConnect
            pure (.ok x)
          catch cf => pure (.error cf)
        LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (resolveCell e pinCell r))
      let _pinConnectTask ← liftIO (LeanIn.Runtime.spawnShared e pinConnectTask)
      let pinConn ←
        match ← awaitCellL "pinned connect" pinCell with
        | .ok (c, _, _) => pure c
        | .error cf => throw (.userError s!"rehomeTest: RH19 pinned connect: {connectFailureText cf}")
      let pinAccepted ← awaitCellL "pinned peer conn" pinConnCell
      match pinAccepted with
      | .error err => throw err
      | .ok pinPeer => do
        liftIO do
          pinnedSourceTid.set (some (← threadNat))
          pinnedTargetTid.set (some pinnedTgt.tid)
          pinnedPinsBefore.set (← LeanIn.Runtime.Conn.pinsOwner? pinConn)
        let pinPeerTask ← liftIO (LeanIn.Runtime.spawnShared e
          (rh19AcceptedEcho hooks pinPeer.conn pinnedRequest pinnedReply pinnedPeerObs))
        let _pinPeerKeep ← liftIO (LeanIn.Runtime.spawnShared e
          (do let _ ← LeanIn.Runtime.Listener.accept pinPeer.listener hooks; pure ()))
        let pinTgtListenerCell ← liftIO (LeanIn.Task.Join.new
          (α := Except IO.Error LeanIn.Runtime.Listener))
        liftIO (pinnedTgt.runItem (do
          let r ← try pure (.ok (← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)))
                   catch err => pure (.error err)
          resolveCell e pinTgtListenerCell r))
        let pinTgtListener ←
          match ← awaitCellL "pinned target listener" pinTgtListenerCell with
          | .ok l => pure l
          | .error err => throw err
        let _pinTgtKeep ← liftIO (LeanIn.Runtime.spawnShared e
          (do let _ ← LeanIn.Runtime.Listener.accept pinTgtListener hooks; pure ()))
        -- Pre-move route control: the callback must run on the pinned source-owner lane.
        let pinBefore ← liftIO (LeanIn.Task.Join.new (α := Nat))
        liftIO (LeanIn.Runtime.Conn.deliverOnOwner pinConn
          (fun _ => do let t ← threadNat; resolveCell e pinBefore t) ())
        liftIO (pinnedRouteBeforeTid.set (some (← awaitCellL "pinned route before" pinBefore)))
        let pinTask ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Conn.rehome pinConn pinnedTgt.loop))
        let pinDelivered ← awaitCellL "pinned rehome" pinTask.cell
        match pinDelivered with
        | .error err =>
            liftIO do
              pinnedResult.set (some (errorKind err, errorText err))
              recordFailure failure err
        | .ok pinMoved =>
            liftIO do
              pinnedResult.set (some ("ok", ""))
              pinnedPinsAfter.set (← LeanIn.Runtime.Conn.pinsOwner? pinMoved)
            let pml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? pinMoved)
            liftIO (pinnedMovedLoop.set pml)
            let pinAfter ← liftIO (LeanIn.Task.Join.new (α := Nat))
            try
              liftIO (LeanIn.Runtime.Conn.deliverOnOwner pinMoved
                (fun _ => do let t ← threadNat; resolveCell e pinAfter t) ())
              liftIO (pinnedRouteAfterTid.set (some (← awaitCellL "pinned route after" pinAfter)))
            catch err =>
              liftIO (pinnedRouteFailure.set (some (errorKind err ++ ":" ++ errorText err)))
            try
              rh19MovedRoundTrip hooks pinMoved pinnedRequest pinnedReply
                pinnedServerRead pinnedCloseFailure
            catch err => liftIO (recordFailure failure err)
            let _ ← withWait "pinned await peer" (LeanIn.Task.Async.await pinPeerTask)
            pure ()
      -- ── delivery held, stop requested: the reserved `.ok` handoff delivers through the retained route ──
      let stopAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let stopConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e stopPeerW stopAddrCell stopConnCell)
      let stopAddr ← awaitCellL "stop peer addr" stopAddrCell
      let stopPinCell ← liftIO (LeanIn.Task.Join.new (α := Except LeanIn.Runtime.Io.ConnectFailure
        (LeanIn.Runtime.Conn × LeanIn.Sched.Executor.OwnerToken × Nat)))
      let stopConnect : LeanIn.Task.EAsync LeanIn.Runtime.Io.ConnectFailure
          (LeanIn.Runtime.Conn × LeanIn.Sched.Executor.OwnerToken × Nat) :=
        LeanIn.Runtime.Io.connectPinnedChecked stopAddr 5000
      let stopConnectTask : LeanIn.Task.EAsync LeanIn.Runtime.Io.ConnectFailure Unit := do
        let r ← try
            let x ← stopConnect
            pure (.ok x)
          catch cf => pure (.error cf)
        LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (resolveCell e stopPinCell r))
      let _stopConnectTask ← liftIO (LeanIn.Runtime.spawnShared e stopConnectTask)
      let stopConn ←
        match ← awaitCellL "stop pinned connect" stopPinCell with
        | .ok (c, _, _) => pure c
        | .error cf => throw (.userError s!"rehomeTest: RH19 stop pinned connect: {connectFailureText cf}")
      let stopAccepted ← awaitCellL "stop peer conn" stopConnCell
      match stopAccepted with
      | .error err => throw err
      | .ok _stopPeer => do
        liftIO do
          stopSourceTid.set (some (← threadNat))
          stopTargetTid.set (some stopTgt.tid)
        -- Gate the target owner so its adoption drive is controlled.
        let tgtHold ← gateWorker e stopTgt
        -- The caller continuation: the move is composed inline in a task on the held caller executor, so the
        -- post-move callback runs inside the delivery's `k` before the reservation is released.
        let routeTidRef ← liftIO (IO.mkRef (none : Option Nat))
        let routeFailureRef ← liftIO (IO.mkRef (none : Option String))
        let routeLatch ← liftIO Latch.new
        let rehomeWrapper : LeanIn.Task.EAsync IO.Error LeanIn.Runtime.Conn := do
          let moved ← LeanIn.Runtime.Conn.rehome stopConn stopTgt.loop
          try
            liftIO (LeanIn.Runtime.Conn.deliverOnOwner moved
              (fun _ => do
                 let t ← threadNat
                 routeTidRef.set (some t)
                 routeLatch.signal)
              ())
          catch err => do
            liftIO (routeFailureRef.set (some (errorKind err ++ ":" ++ errorText err)))
            liftIO routeLatch.signal
          liftIO routeLatch.wait
          pure moved
        let rehomeTask ← liftIO (LeanIn.Runtime.spawnShared stopCaller.exec rehomeWrapper)
        let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _barrierTask ← liftIO (LeanIn.Runtime.spawnShared stopCaller.exec
          (do liftIO (resolveCell e barrier ())))
        let _ ← awaitCellL "stop launch barrier" barrier
        match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
        | none => pure ()
        | some _ => throw (.userError
            "rehomeTest: RH19 the stop move settled before the target applied it")
        -- One target drive, awaited synchronously so this thread's driver does not apply the source commit.
        let tgtDone ← liftIO Latch.new
        liftIO (stopTgt.runItem (do
          let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce stopTgt.loop true
          tgtDone.signal))
        liftIO (tgtHold.signal)
        liftIO tgtDone.wait
        -- Hold the caller executor after the `.ok` handoff item and before the finish continuation.
        let callerHold ← liftIO Latch.new
        let holdAck ← liftIO Latch.new
        liftIO (pushShared stopCaller.exec (do
          holdAck.signal
          callerHold.wait))
        liftIO holdAck.wait
        match ← liftIO (LeanIn.Task.Join.value? rehomeTask.cell) with
        | none => liftIO (stopTaskPendingAtRequest.set true)
        | some _ => throw (.userError
            "rehomeTest: RH19 the stop move settled before the stop request")
        liftIO (stopHeldAtRequest.set true)
        -- Issue the target worker's stop through the fixture's finish control while the caller is held.
        let reqL ← liftIO Latch.new
        let joinCell ← liftIO (LeanIn.Task.Join.new (α := Option String))
        let _joinTask ← liftIO (IO.asTask (do
            stopTgt.requestStop
            reqL.signal
            let f ← stopTgt.finish
            resolveCell e joinCell f) _root_.Task.Priority.dedicated)
        liftIO reqL.wait
        liftIO (stopRequestIssued.set true)
        -- Release the held continuation and apply the queued source commit once on its owner thread.
        liftIO callerHold.signal
        let _ ← liftIO (LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true)
        let stopDelivered ← awaitCellL "stop result" rehomeTask.cell
        match stopDelivered with
        | .error err => liftIO (stopResult.set (some (errorKind err, errorText err)))
        | .ok moved =>
            liftIO (stopResult.set (some ("ok", "")))
            let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
            liftIO (stopMovedLoop.set ml)
        liftIO (stopRouteTid.set (← routeTidRef.get))
        liftIO (stopRouteFailure.set (← routeFailureRef.get))
        let wf ← awaitCellL "stop worker join" joinCell
        liftIO do
          stopWorkerFinished.set true
          stopWorkerFailure.set wf
      -- ── standalone target stop after the delivery reservation ──
      -- The target owner drives the handoff before the stop is requested, so that drive takes the atomic
      -- delivery reservation before publishing `.ok`. The caller continuation is held behind a FIFO item
      -- queued ahead of the delivery continuation, so the queued handoff delivery cannot run while the
      -- caller is held. The target owner then runs the public stop on its own lane. The fixture records that
      -- the stop call started without awaiting it, nonblockingly samples the same public stop-completion
      -- cell while the caller is still held, releases the caller, applies the queued source commit on the
      -- source owner, and only then reads the same stop cell and the same rehome task cell. A stop that
      -- completed while held, or a task cell that is not `.ok moved` after the release, contradicts the
      -- Then; the peer reads end of stream only after the fixture's later loop teardown.
      let sbAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let sbConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e stopBeforeSrc sbAddrCell sbConnCell)
      let sbAddr ← awaitCellL "stop-before src addr" sbAddrCell
      let sbGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let sbPeerTask ← liftIO (LeanIn.Runtime.spawnShared e
        (rh19AbortPeer hooks sbAddr sbGate stopBeforePeer stopBeforeCloseFailure))
      let sbAccepted ← awaitCellL "stop-before src conn" sbConnCell
      match sbAccepted with
      | .error err => throw err
      | .ok ac => do
        liftIO do
          stopBeforeSourceTid.set (some stopBeforeSrc.tid)
          stopBeforeTargetTid.set (some stopBeforeTgt.tid)
        let srcHold ← gateWorker e stopBeforeSrc
        let tgtHold ← gateWorker e stopBeforeTgt
        -- The hold is queued behind the rehome task's first step and ahead of the delivery continuation
        -- the target drive queues, so the caller is held before that continuation.
        let callerHold ← liftIO Latch.new
        let callerAck ← liftIO Latch.new
        let sbTask ← liftIO (LeanIn.Runtime.spawnShared stopBeforeCaller.exec
          (LeanIn.Runtime.Conn.rehome ac.conn stopBeforeTgt.loop))
        liftIO (pushShared stopBeforeCaller.exec (do
          callerAck.signal
          callerHold.wait))
        liftIO callerAck.wait
        match ← liftIO (LeanIn.Task.Join.value? sbTask.cell) with
        | none => liftIO (stopBeforeTaskPendingAtRequest.set true)
        | some _ => throw (.userError
            "rehomeTest: RH19 the stop-before move settled before the target drove it")
        -- Source owner: one public drive applies the queued move and queues the target handoff; the owner
        -- is re-gated ahead of any further drive.
        let (srcHold1, srcDone) ← stepWorker e stopBeforeSrc srcHold true true
        let _ ← awaitCellL "stop-before source apply" srcDone
        liftIO (stopBeforeSourceDrove.set true)
        -- Target owner: one public drive applies the handoff and acknowledges after it returns; under the
        -- reserved handoff that drive also takes the delivery reservation before publishing `.ok`.
        let (tgtHold1, tgtDone) ← stepWorker e stopBeforeTgt tgtHold true true
        let _ ← awaitCellL "stop-before target apply" tgtDone
        liftIO (stopBeforeTargetDrove.set true)
        -- Request the public stop on the target's owner lane while the caller is held. The item records
        -- that the stop call started before invoking it; the fixture never awaits the stop before release.
        let stopStarted ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let stopDone ← liftIO (LeanIn.Task.Join.new (α := Unit))
        liftIO (stopBeforeTgt.runItem (do
          resolveCell e stopStarted ()
          LeanIn.Runtime.Io.CarrierLoop.stop stopBeforeTgt.loop
          resolveCell e stopDone ()))
        liftIO tgtHold1.signal
        let _ ← awaitCellL "stop-before stop started" stopStarted
        liftIO (stopBeforeStopStarted.set true)
        -- Nonblocking public sample of the same stop-completion cell while the caller is still held.
        match ← liftIO (LeanIn.Task.Join.value? stopDone) with
        | none => liftIO (stopBeforeStopPendingBeforeRelease.set true)
        | some _ => pure ()
        -- Release the held caller; the reserved handoff continuation runs, and the source owner applies the
        -- queued commit. Only after the release does the fixture await the stop cell, then read both public
        -- cells without blocking again.
        liftIO callerHold.signal
        let (_srcNext, srcDone2) ← stepWorker e stopBeforeSrc srcHold1 true false
        let _ ← awaitCellL "stop-before source commit" srcDone2
        let _ ← awaitCellL "stop-before stop settle" stopDone
        match ← liftIO (LeanIn.Task.Join.value? stopDone) with
        | some () => liftIO (stopBeforeStopSettledAfterRelease.set true)
        | none => pure ()
        match ← liftIO (LeanIn.Task.Join.value? sbTask.cell) with
        | none => pure ()
        | some (.error err) => liftIO (stopBeforeResult.set (some (errorKind err, errorText err)))
        | some (.ok moved) => liftIO do
            stopBeforeResult.set (some ("ok", ""))
            stopBeforeMovedLoop.set (← LeanIn.Runtime.Conn.acceptedLoopId? moved)
        -- Test-side cleanup only after both readings: the target loop finishes and frees its context, after
        -- which the peer reads end of stream. That bit is the later teardown's consequence, not a claim
        -- about which native descriptor closed first.
        let sbTgtFail ← liftIO stopBeforeTgt.finish
        liftIO (stopBeforeTgtFinished.set true)
        liftIO do
          match sbTgtFail with
          | some f => if (← failure.get).isNone then failure.set (some f)
          | none => pure ()
        liftIO (resolveCell e sbGate ())
        let _ ← withWait "stop-before await peer" (LeanIn.Task.Async.await sbPeerTask)
        let sbObs ← liftIO stopBeforePeer.get
        liftIO (stopBeforePeerEof.set sbObs.eof)
      -- ── composed park-then-cancel: the terminal publication survives a set cancellation flag ──
      -- A fresh accepted Conn is rehomed to a distinct target loop while both owners are driven in order.
      -- The composed task's `.ok moved` continuation resolves a public handoff and parks on a separate
      -- gate. The controller awaits the handoff on the same one-worker FIFO, so it cannot run until the
      -- composed step has registered the gate waiter and returned. It samples the same public cell before
      -- and after the cancellation, releases the gate, awaits that cell for the eventual publication,
      -- reads it again afterwards, and proves the returned Conn with the target round trip. A parked
      -- foreign accept keeps the target owner polling, so the returned Conn's round trip on that loop is
      -- submitted and completed rather than missed while the worker is parked in its executor.
      let parkAddrCell ← liftIO (LeanIn.Task.Join.new (α := Std.Net.SocketAddress))
      let parkConnCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Accepted))
      liftIO (startAccept e parkSrc parkAddrCell parkConnCell)
      let parkAddr ← awaitCellL "park src addr" parkAddrCell
      let parkPeerGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let parkClientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (rh19EchoClient hooks parkAddr parkPeerGate parkRequest parkReply parkClient))
      let parkAccepted ← awaitCellL "park src conn" parkConnCell
      match parkAccepted with
      | .error err => throw err
      | .ok ac => do
        liftIO (parkTargetTid.set (some parkTgt.tid))
        -- The target loop has no listener of its own and the round trip runs after both gated drives, so
        -- one is bound and left with a parked accept: that keeps the loop's drive obligation alive, and the
        -- owner polls instead of parking in its executor where a foreign submission cannot reach it.
        let parkTgtListenerCell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Listener))
        liftIO (parkTgt.runItem (do
          let r ← try pure (.ok (← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)))
                   catch err => pure (.error err)
          resolveCell e parkTgtListenerCell r))
        let parkTgtListener ←
          match ← awaitCellL "park target listener" parkTgtListenerCell with
          | .ok l => pure l
          | .error err => throw err
        let _parkTgtKeepalive ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Listener.accept parkTgtListener hooks))
        -- Both owners are gated before the move starts, so the ordered drives below are deterministic.
        let parkSrcHold ← gateWorker e parkSrc
        let parkTgtHold ← gateWorker e parkTgt
        let parked ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let parkGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let parkDone ← liftIO (LeanIn.Task.Join.new (α := Unit))
        -- The composed task: the `.ok moved` continuation resolves the handoff and registers the gate
        -- waiter before it returns.
        let parkWrapper : LeanIn.Task.EAsync IO.Error LeanIn.Runtime.Conn := do
          let moved ← LeanIn.Runtime.Conn.rehome ac.conn parkTgt.loop
          liftIO (resolveCell parkCaller.exec parked ())
          let _ ← awaitCellL "park gate" parkGate
          pure moved
        let parkTask ← liftIO (LeanIn.Runtime.spawnShared parkCaller.exec parkWrapper)
        let parkController : LeanIn.Task.EAsync IO.Error Unit := do
          -- This waits on the same one-worker FIFO the composed step resumes on, so it runs only after that
          -- step has resolved the parked handoff and registered the gate waiter.
          let _ ← awaitCellL "parked ack" parked
          liftIO (parkedAck.set true)
          let beforeCancel ← liftIO (LeanIn.Task.Join.value? parkTask.cell)
          if beforeCancel.isNone then
            liftIO (parkTaskPendingAtCancel.set true)
          else
            pure ()
          liftIO (LeanIn.Task.Task.cancel parkTask (LeanIn.Runtime.sharedPush parkCaller.exec)
            (.error (.userError "RH19 cancellation sentinel")))
          liftIO (parkCancelIssued.set true)
          let afterCancel ← liftIO (LeanIn.Task.Join.value? parkTask.cell)
          if afterCancel.isNone then
            liftIO (parkPendingAfterCancel.set true)
          else
            pure ()
          liftIO (resolveCell parkCaller.exec parkGate ())
          liftIO (parkGateReleased.set true)
          -- The reserved terminal continuation may run here or only schedule its publisher, so the eventual
          -- outcome is observed by awaiting the same public cell, not at a same-item checkpoint.
          let settled ← awaitCellL "park task settle" parkTask.cell
          liftIO (parkTaskSettled.set true)
          let confirmed ← liftIO (LeanIn.Task.Join.value? parkTask.cell)
          match settled with
          | .error _ =>
              -- An error in the composed task is a valid absent-move record: the scenario's own
              -- assertion fails, not the record's setup.
              liftIO (parkResult.set "refused")
          | .ok _ =>
              match confirmed with
              | some (.ok moved) =>
                  liftIO do
                    parkResult.set "ok"
                    parkMovedLoop.set (← LeanIn.Runtime.Conn.acceptedLoopId? moved)
                    parkMovedConn.set (some moved)
              | some (.error _) => liftIO (parkResult.set "refused")
              | none => liftIO (parkResult.set "none")
          -- The cell now holds the eventual publication; the returned Conn still serves its target loop
          -- through the same round trip the other committed-move subcases use.
          let moved? ← liftIO (parkMovedConn.get)
          if let some moved := moved? then
            rh19MovedExchange e hooks moved parkRequest parkReply parkPeerGate parkClientTask
              parkServerRead parkCloseFailure
            let _ ← withWait "park await peer" (LeanIn.Task.Async.await parkClientTask)
            liftIO (parkPeerFailure.set ((← parkClient.get).failed?.getD "none"))
          else
            pure ()
          liftIO (resolveCell e parkDone ())
        let _parkControllerTask ← liftIO (LeanIn.Runtime.spawnShared parkCaller.exec parkController)
        let parkBarrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _parkBarrierTask ← liftIO (LeanIn.Runtime.spawnShared parkCaller.exec
          (do liftIO (resolveCell e parkBarrier ())))
        let _ ← awaitCellL "park launch barrier" parkBarrier
        -- Source apply, target adoption/commit, then source finish: the same ordered gate the other
        -- committed-move subcases drive.
        let (parkSrcHold1, parkSrcDone) ← stepWorker e parkSrc parkSrcHold true true
        let _ ← awaitCellL "park source apply" parkSrcDone
        let (_parkTgtNext, parkTgtDone) ← stepWorker e parkTgt parkTgtHold true false
        let _ ← awaitCellL "park target apply" parkTgtDone
        let (_parkSrcNext, parkCommitDone) ← stepWorker e parkSrc parkSrcHold1 true false
        let _ ← awaitCellL "park commit drive" parkCommitDone
        let _ ← awaitCellL "park done" parkDone
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let preSrcFail ← preSrc.finish
  let preTgtFail ← preTgt.finish
  let postSrcFail ← postSrc.finish
  let fillPeersFail ← fillPeers.finish
  let commitSrcFail ← commitSrc.finish
  let teardownSrcFail ←
    if ← teardownSourceFinished.get then pure none
    else teardownSrc.finish
  let targetAbortSrcFail ← targetAbortSrc.finish
  let targetAbortTgtFail ←
    if ← targetAbortWorkerFinished.get then pure none
    else targetAbortTgt.finish
  let reuseSrcFail ← reuseSrc.finish
  let reuseTgtFail ← reuseTgt.finish
  let reuseCallerFail ← reuseCaller.finish "reuse-caller"
  let pinPeerWFail ← pinPeerW.finish
  let pinnedTgtFail ← pinnedTgt.finish
  let stopPeerWFail ← stopPeerW.finish
  let stopTgtFail ←
    if ← stopWorkerFinished.get then pure none
    else stopTgt.finish
  let stopCallerFail ← stopCaller.finish "stop-caller"
  let stopBeforeTgtFail ←
    if ← stopBeforeTgtFinished.get then pure none
    else stopBeforeTgt.finish
  let stopBeforeSrcFail ← stopBeforeSrc.finish
  let stopBeforeCallerFail ← stopBeforeCaller.finish "stop-before-caller"
  let abortCallerFail ← abortCaller.finish "abort-caller"
  let parkSrcFail ← parkSrc.finish
  let parkTgtFail ← parkTgt.finish
  let parkCallerFail ← parkCaller.finish "park-caller"
  let pc := ← preCancel.get
  let pcf := ← preCloseFailure.get
  let pot := ← postCloseFailure.get
  let dcf := ← defaultCloseFailure.get
  let others := [preSrcFail, preTgtFail, postSrcFail, fillPeersFail, commitSrcFail, teardownSrcFail,
    targetAbortSrcFail, targetAbortTgtFail, reuseSrcFail, reuseTgtFail, reuseCallerFail,
    pinPeerWFail, pinnedTgtFail, stopPeerWFail, stopTgtFail, stopCallerFail,
    stopBeforeTgtFail, stopBeforeSrcFail, stopBeforeCallerFail,
    abortCallerFail, parkSrcFail, parkTgtFail, parkCallerFail].filterMap id
  let preClientObs ← preClient.get
  let postClientObs ← postClient.get
  let defaultClientObs ← defaultClient.get
  say (s!"rh|scenario=RH19|targetTid={← targetTidRef.get}|maxConn={maxConn}"
    ++ s!"|preApplyPending={boolText (← preApplyPending.get)}"
    ++ s!"|preCancelKind={kindText pc}|preCancelText={textText pc}"
    ++ s!"|clientSentHex={hexBytes preClientObs.sent}|sourceReadHex={hexBytes (← preServerRead.get)}"
    ++ s!"|sourceSentHex={hexBytes preReply}|clientRecvHex={hexBytes preClientObs.received}"
    ++ s!"|clientSentLen={preClientObs.sent.size}|sourceReadLen={(← preServerRead.get).size}"
    ++ s!"|sourceSentLen={preReply.size}|clientRecvLen={preClientObs.received.size}"
    ++ s!"|fillConnected={← fillConnected.get}"
    ++ s!"|targetAccepted={← targetAccepted.get}|targetRetained={← targetRetained.get}"
    ++ s!"|postCommitSourceDrove={boolText (← postCommitSourceDrove.get)}"
    ++ s!"|postCommitTargetDrove={boolText (← postCommitTargetDrove.get)}"
    ++ s!"|taskPendingAtCancel={boolText (← taskPendingAtCancel.get)}"
    ++ s!"|postCommitCancelResult={outcomeText (← postCommitCancel.get)}"
    ++ s!"|postCommitMovedLoop={natText (← postCommitMovedLoop.get)}"
    ++ s!"|postCommitSentHex={hexBytes commitRequest}"
    ++ s!"|postCommitReadHex={hexBytes (← postCommitServerRead.get)}"
    ++ s!"|postCommitReplyHex={hexBytes commitReply}"
    ++ s!"|postCommitRecvHex={hexBytes (← postCommitClient.get).received}"
    ++ s!"|postCommitSentLen={commitRequest.size}"
    ++ s!"|postCommitReadLen={(← postCommitServerRead.get).size}"
    ++ s!"|postCommitReplyLen={commitReply.size}"
    ++ s!"|postCommitRecvLen={(← postCommitClient.get).received.size}"
    ++ s!"|reuseSourceTid={← reuseSourceTid.get}|reuseTargetTid={← reuseTargetTid.get}"
    ++ s!"|reuseSourceDrove={boolText (← reuseSourceDrove.get)}"
    ++ s!"|reuseTargetDrove={boolText (← reuseTargetDrove.get)}"
    ++ s!"|reuseCommitDrove={boolText (← reuseCommitDrove.get)}"
    ++ s!"|reuseAcceptDrove={boolText (← reuseAcceptDrove.get)}"
    ++ s!"|reuseTaskPendingAtCancel={boolText (← reuseTaskPendingAtCancel.get)}"
    ++ s!"|reuseAcceptOutcome={outcomeText (← reuseAccept.get)}"
    ++ s!"|reuseAcceptKind={kindText (← reuseAccept.get)}|reuseAcceptText={textText (← reuseAccept.get)}"
    ++ s!"|reuseAcceptDone={boolText (← reuseAcceptDone.get)}"
    ++ s!"|reuseAcceptReturnedConn={boolText (← reuseAcceptReturnedConn.get)}"
    ++ s!"|reuseAcceptLoop={natText (← reuseAcceptLoop.get)}"
    ++ s!"|reuseCancelResult={outcomeText (← reuseCancel.get)}"
    ++ s!"|reuseMovedLoop={natText (← reuseMovedLoop.get)}"
    ++ s!"|reuseSentHex={hexBytes reuseRequest}|reuseReadHex={hexBytes (← reuseServerRead.get)}"
    ++ s!"|reuseReplyHex={hexBytes reuseReply}|reuseRecvHex={hexBytes (← reuseClient.get).received}"
    ++ s!"|reuseSentLen={reuseRequest.size}|reuseReadLen={(← reuseServerRead.get).size}"
    ++ s!"|reuseReplyLen={reuseReply.size}|reuseRecvLen={(← reuseClient.get).received.size}"
    ++ s!"|reuseAcceptCloseFailure={(← reuseAcceptCloseFailure.get).getD "none"}"
    ++ s!"|reuseCloseFailure={(← reuseCloseFailure.get).getD "none"}"
    ++ s!"|reuseFailure={(← reuseClient.get).failed?.getD "none"}"
    ++ s!"|teardownSourceDrove={boolText (← teardownSourceDrove.get)}"
    ++ s!"|teardownTargetDrove={boolText (← teardownTargetDrove.get)}"
    ++ s!"|teardownTaskPending={boolText (← teardownTaskPending.get)}"
    ++ s!"|teardownSourceFinished={boolText (← teardownSourceFinished.get)}"
    ++ s!"|teardownWorkerFailure={← teardownWorkerFailure.get}"
    ++ s!"|teardownResult={← teardownResult.get}"
    ++ s!"|teardownMovedLoop={natText (← teardownMovedLoop.get)}"
    ++ s!"|teardownSentHex={hexBytes teardownRequest}"
    ++ s!"|teardownReadHex={hexBytes (← teardownServerRead.get)}"
    ++ s!"|teardownReplyHex={hexBytes teardownReply}"
    ++ s!"|teardownRecvHex={hexBytes (← teardownClient.get).received}"
    ++ s!"|teardownSentLen={teardownRequest.size}"
    ++ s!"|teardownReadLen={(← teardownServerRead.get).size}"
    ++ s!"|teardownReplyLen={teardownReply.size}"
    ++ s!"|teardownRecvLen={(← teardownClient.get).received.size}"
    ++ s!"|teardownCloseFailure={(← teardownCloseFailure.get).getD "none"}"
    ++ s!"|targetAbortSourceDrove={boolText (← targetAbortSourceDrove.get)}"
    ++ s!"|targetAbortTargetDrove={boolText (← targetAbortTargetDrove.get)}"
    ++ s!"|targetAbortTaskPendingAtTeardown={boolText (← targetAbortTaskPendingAtTeardown.get)}"
    ++ s!"|targetAbortTaskPendingAfterTargetFinish={boolText (← targetAbortTaskPendingAfterTargetFinish.get)}"
    ++ s!"|targetAbortWorkerFinished={boolText (← targetAbortWorkerFinished.get)}"
    ++ s!"|targetAbortWorkerFailure={← targetAbortWorkerFailure.get}"
    ++ s!"|targetAbortWorkerFinishedBeforeResult={boolText (← targetAbortWorkerFinishedBeforeResult.get)}"
    ++ s!"|targetAbortResult={← targetAbortResult.get}"
    ++ s!"|targetAbortKind={← targetAbortKind.get}"
    ++ s!"|targetAbortText={← targetAbortText.get}"
    ++ s!"|targetAbortPeerEof={boolText (← targetAbortPeerEof.get)}"
    ++ s!"|targetAbortPeerFailure={← targetAbortPeerFailure.get}"
    ++ s!"|targetAbortCloseFailure={(← targetAbortCloseFailure.get).getD "none"}"
    ++ s!"|pinnedSourceTid={natText (← pinnedSourceTid.get)}"
    ++ s!"|pinnedTargetTid={natText (← pinnedTargetTid.get)}"
    ++ s!"|pinnedPinsBefore={boolText (← pinnedPinsBefore.get)}"
    ++ s!"|pinnedPinsAfter={boolText (← pinnedPinsAfter.get)}"
    ++ s!"|pinnedRouteBeforeTid={natText (← pinnedRouteBeforeTid.get)}"
    ++ s!"|pinnedRouteAfterTid={natText (← pinnedRouteAfterTid.get)}"
    ++ s!"|pinnedRouteFailure={(← pinnedRouteFailure.get).getD "none"}"
    ++ s!"|pinnedResult={outcomeText (← pinnedResult.get)}"
    ++ s!"|pinnedMovedLoop={natText (← pinnedMovedLoop.get)}"
    ++ s!"|pinnedSentHex={hexBytes pinnedRequest}|pinnedReadHex={hexBytes (← pinnedServerRead.get)}"
    ++ s!"|pinnedReplyHex={hexBytes pinnedReply}|pinnedRecvHex={hexBytes (← pinnedPeerObs.get).received}"
    ++ s!"|pinnedSentLen={pinnedRequest.size}|pinnedReadLen={(← pinnedServerRead.get).size}"
    ++ s!"|pinnedReplyLen={pinnedReply.size}|pinnedRecvLen={(← pinnedPeerObs.get).received.size}"
    ++ s!"|pinnedCloseFailure={(← pinnedCloseFailure.get).getD "none"}"
    ++ s!"|pinnedPeerFailure={(← pinnedPeerObs.get).failed?.getD "none"}"
    ++ s!"|stopSourceTid={natText (← stopSourceTid.get)}"
    ++ s!"|stopTargetTid={natText (← stopTargetTid.get)}"
    ++ s!"|stopTaskPendingAtRequest={boolText (← stopTaskPendingAtRequest.get)}"
    ++ s!"|stopHeldAtRequest={boolText (← stopHeldAtRequest.get)}"
    ++ s!"|stopRequestIssued={boolText (← stopRequestIssued.get)}"
    ++ s!"|stopResult={outcomeText (← stopResult.get)}"
    ++ s!"|stopMovedLoop={natText (← stopMovedLoop.get)}"
    ++ s!"|stopRouteTid={natText (← stopRouteTid.get)}"
    ++ s!"|stopRouteFailure={(← stopRouteFailure.get).getD "none"}"
    ++ s!"|stopWorkerFinished={boolText (← stopWorkerFinished.get)}"
    ++ s!"|stopWorkerFailure={(← stopWorkerFailure.get).getD "none"}"
    ++ s!"|stopBeforeSourceTid={natText (← stopBeforeSourceTid.get)}"
    ++ s!"|stopBeforeTargetTid={natText (← stopBeforeTargetTid.get)}"
    ++ s!"|stopBeforeSourceDrove={boolText (← stopBeforeSourceDrove.get)}"
    ++ s!"|stopBeforeTargetDrove={boolText (← stopBeforeTargetDrove.get)}"
    ++ s!"|stopBeforeTaskPendingAtRequest={boolText (← stopBeforeTaskPendingAtRequest.get)}"
    ++ s!"|stopBeforeStopStarted={boolText (← stopBeforeStopStarted.get)}"
    ++ s!"|stopBeforeStopPendingBeforeRelease={boolText (← stopBeforeStopPendingBeforeRelease.get)}"
    ++ s!"|stopBeforeStopSettledAfterRelease={boolText (← stopBeforeStopSettledAfterRelease.get)}"
    ++ s!"|stopBeforeResult={outcomeText (← stopBeforeResult.get)}"
    ++ s!"|stopBeforeMovedLoop={natText (← stopBeforeMovedLoop.get)}"
    ++ s!"|stopBeforeKind={kindText (← stopBeforeResult.get)}"
    ++ s!"|stopBeforeText={textText (← stopBeforeResult.get)}"
    ++ s!"|stopBeforePeerEof={boolText (← stopBeforePeerEof.get)}"
    ++ s!"|stopBeforePeerFailure={(← stopBeforePeer.get).failed?.getD "none"}"
    ++ s!"|stopBeforeCloseFailure={(← stopBeforeCloseFailure.get).getD "none"}"
    ++ s!"|parkTargetTid={natText (← parkTargetTid.get)}"
    ++ s!"|parkedAck={boolText (← parkedAck.get)}"
    ++ s!"|parkTaskPendingAtCancel={boolText (← parkTaskPendingAtCancel.get)}"
    ++ s!"|parkCancelIssued={boolText (← parkCancelIssued.get)}"
    ++ s!"|parkPendingAfterCancel={boolText (← parkPendingAfterCancel.get)}"
    ++ s!"|parkGateReleased={boolText (← parkGateReleased.get)}"
    ++ s!"|parkTaskSettled={boolText (← parkTaskSettled.get)}"
    ++ s!"|parkResult={← parkResult.get}"
    ++ s!"|parkMovedLoop={natText (← parkMovedLoop.get)}"
    ++ s!"|parkSentHex={hexBytes parkRequest}|parkReadHex={hexBytes (← parkServerRead.get)}"
    ++ s!"|parkReplyHex={hexBytes parkReply}|parkRecvHex={hexBytes (← parkClient.get).received}"
    ++ s!"|parkSentLen={parkRequest.size}|parkReadLen={(← parkServerRead.get).size}"
    ++ s!"|parkReplyLen={parkReply.size}|parkRecvLen={(← parkClient.get).received.size}"
    ++ s!"|parkCloseFailure={(← parkCloseFailure.get).getD "none"}"
    ++ s!"|parkPeerFailure={← parkPeerFailure.get}"
    ++ s!"|postCancelResult={← postCancelResult.get}"
    ++ s!"|postCancelMovedLoop={natText (← postCancelMovedLoop.get)}"
    ++ s!"|movedSentHex={hexBytes movedRequest}|movedReadHex={hexBytes (← postServerRead.get)}"
    ++ s!"|movedReplyHex={hexBytes movedReply}|clientReplyHex={hexBytes postClientObs.received}"
    ++ s!"|movedSentLen={movedRequest.size}|movedReadLen={(← postServerRead.get).size}"
    ++ s!"|movedReplyLen={movedReply.size}|clientReplyLen={postClientObs.received.size}"
    ++ s!"|pumpBefore={← pumpBefore.get}|pumpAfterClose={← pumpAfterClose.get}"
    ++ s!"|defaultMovedLoop={natText (← defaultMovedLoop.get)}"
    ++ s!"|defaultClientSentHex={hexBytes defaultClientObs.sent}"
    ++ s!"|defaultMovedReadHex={hexBytes (← defaultServerRead.get)}"
    ++ s!"|defaultMovedSentHex={hexBytes defReply}"
    ++ s!"|defaultClientRecvHex={hexBytes defaultClientObs.received}"
    ++ s!"|defaultClientSentLen={defaultClientObs.sent.size}"
    ++ s!"|defaultMovedReadLen={(← defaultServerRead.get).size}"
    ++ s!"|defaultMovedSentLen={defReply.size}"
    ++ s!"|defaultClientRecvLen={defaultClientObs.received.size}"
    ++ s!"|preFailure={(← preClient.get).failed?.getD "none"}"
    ++ s!"|postFailure={postClientObs.failed?.getD "none"}"
    ++ s!"|defaultFailure={defaultClientObs.failed?.getD "none"}"
    ++ s!"|closeFailure={pcf.getD "none"}"
    ++ s!"|postCloseFailure={pot.getD "none"}"
    ++ s!"|defaultCloseFailure={dcf.getD "none"}"
    ++ s!"|workerFailures={if others.isEmpty then "none" else String.intercalate "," others}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH20 — an off-owner stop is refused and the owner still tears the loop down -/

/-- The test-only alias to the runtime module's stop path, reached from a thread that does not own the loop. It is
private to this fixture and wraps the runtime's own `CarrierLoop.stop`, so the executable adds no public stop
route; the alias is the seam the scenario drives, not an advertised operation. -/
private def carrierLoopStopAlias (l : LeanIn.Runtime.Io.CarrierLoop) : IO Unit :=
  LeanIn.Runtime.Io.CarrierLoop.stop l

/-- The same executor's held-work and parked-waiter readings: `held` counts the queued foreign pinned item while
the owner is gated, and `parked` counts the owner once it has drained that item and parked. -/
private def LoopWorker.observed (w : LoopWorker) : IO (Nat × Nat) :=
  LeanIn.Sched.Executor.observe w.exec

private def rh20 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let callerTid ← threadNat
  let ownerTid ← IO.mkRef 0
  let heldBefore ← IO.mkRef 0
  let parkedBefore ← IO.mkRef 0
  let stopOutcome ← IO.mkRef (none : Option (String × String))
  let ownerCleanup ← IO.mkRef (none : Option (String × String))
  let ownerFinished ← IO.mkRef false
  let heldAfter ← IO.mkRef 0
  let parkedAfter ← IO.mkRef 0
  let owner? ← try
      pure (some (← startLoopWorker "owner"))
    catch err => do
      recordFailure failure err
      pure (none : Option LoopWorker)
  match owner? with
  | none => pure ()
  | some w => do
      ownerTid.set w.tid
      -- Hold the owner outside executor service: the queued no-op stays held and observable while the gate is
      -- closed, and the same item is what the owner drains before it parks.
      let hold ← Latch.new
      let gated ← Latch.new
      let noopDone ← Latch.new
      try
        w.runItem (do gated.signal; hold.wait)
        gated.wait
        w.runItem (do noopDone.signal)
        let (held0, _) ← w.observed
        heldBefore.set held0
        hold.signal
        noopDone.wait
        let parkedOk ← w.waitParked 1000
        let (_, parked0) ← w.observed
        parkedBefore.set parked0
        unless parkedOk do
          throw (IO.userError
            "rehomeTest: RH20 the owner executor did not park before the foreign stop")
        -- The foreign thread's stop: the runtime's owner guard must refuse before any stop effect.
        let stopped ← try
            carrierLoopStopAlias w.loop
            pure true
          catch err => do
            stopOutcome.set (some (errorKind err, errorText err))
            pure false
        if stopped then stopOutcome.set (some ("ok", ""))
      catch err => recordFailure failure err
      -- Release the gate even on a failure path, so the owner can leave its item before cleanup.
      hold.signal
      let cleanup ← w.finish
      ownerFinished.set true
      match cleanup with
      | none => ownerCleanup.set (some ("ok", ""))
      | some text =>
          match text.splitOn ":" with
          | kind :: rest => ownerCleanup.set (some (kind, String.intercalate ":" rest))
          | [] => ownerCleanup.set (some ("otherError", text))
      let (heldA, parkedA) ← w.observed
      heldAfter.set heldA
      parkedAfter.set parkedA
  let so ← stopOutcome.get
  let cleanup ← ownerCleanup.get
  say (s!"rh|scenario=RH20|ownerTid={← ownerTid.get}|callerTid={callerTid}"
    ++ s!"|heldBefore={← heldBefore.get}|parkedBefore={← parkedBefore.get}"
    ++ s!"|stopOutcome={outcomeText so}|stopKind={kindText so}|stopText={textText so}"
    ++ s!"|ownerCleanup={outcomeText cleanup}|ownerCleanupKind={kindText cleanup}"
    ++ s!"|ownerCleanupText={textText cleanup}"
    ++ s!"|ownerFinished={boolText (← ownerFinished.get)}"
    ++ s!"|heldAfter={← heldAfter.get}|parkedAfter={← parkedAfter.get}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RH21 — a fresh accepted Conn rehomes before I/O and serves pinned on the target owner -/

/-- Run one `IO` action on a pinned connection's carrier and return its result. The completion is registered
through the public `PinnedConn.awaitLeaf` surface, so the action runs on the connection owner and the pinned
continuation resumes there. -/
private def rh21OwnerIO {α : Type} (pc : LeanIn.Runtime.PinnedConn) (act : IO α) :
    LeanIn.Runtime.Pinned α := do
  match ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- Read pinned bytes until one line has arrived or the peer closes, keeping every byte. -/
private partial def rh21ReadPinnedLine (pc : LeanIn.Runtime.PinnedConn) (acc : ByteArray) :
    LeanIn.Runtime.Pinned ByteArray := do
  if acc.toList.any (fun b => b == (10 : UInt8)) then return acc
  match ← LeanIn.Runtime.PinnedConn.recv pc 65536 with
  | none => return acc
  | some bs => rh21ReadPinnedLine pc (acc ++ bs)

/-- The RH21 handler: record the entry thread and the pinned connection's loop id, read the peer's request
line, and send the literal reply. -/
private def rh21Body (entries : IO.Ref Nat) (entryTid : IO.Ref (Option Nat))
    (pinnedLoop : IO.Ref (Option Nat)) (serverRead serverSent : IO.Ref ByteArray)
    (reply : ByteArray) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  rh21OwnerIO pc (entries.modify (· + 1))
  let tid ← rh21OwnerIO pc threadNat
  let loopId ← LeanIn.Runtime.PinnedConn.acceptedLoopId? pc
  let received ← rh21ReadPinnedLine pc ByteArray.empty
  rh21OwnerIO pc do
    entryTid.set (some tid)
    pinnedLoop.set loopId
    serverRead.set received
    serverSent.set reply
  LeanIn.Runtime.PinnedConn.send pc reply

private def rh21 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let targetTid ← IO.mkRef (none : Option Nat)
  let listenerLoop ← IO.mkRef (none : Option Nat)
  let acceptedBefore ← IO.mkRef (none : Option Nat)
  let rehome ← IO.mkRef (none : Option (String × String))
  let movedLoop ← IO.mkRef (none : Option Nat)
  let serve ← IO.mkRef (none : Option (String × String))
  let pinnedLoop ← IO.mkRef (none : Option Nat)
  let entries ← IO.mkRef 0
  let entryTid ← IO.mkRef (none : Option Nat)
  let serverRead ← IO.mkRef ByteArray.empty
  let serverSent ← IO.mkRef ByteArray.empty
  let client ← IO.mkRef ({} : ClientObs)
  let closeFailure ← IO.mkRef (none : Option String)
  let request : ByteArray := "rh21-request\n".toUTF8
  let reply : ByteArray := "rh21-reply\n".toUTF8
  let src ← startLoopWorker "rh21-source"
  let outcome ←
    runOnCaller fun e lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      let targetOwner? ← liftIO (LeanIn.Runtime.Io.CarrierLoop.ownerTid? lp)
      match targetOwner? with
      | none => throw (.userError "rehomeTest: RH21 the target carrier loop has no bound owner")
      | some tid => liftIO (targetTid.set (some tid))
      -- Bind the plain listener on the distinct source loop, using public `Listener.bind`.
      let listenerCell ← liftIO (LeanIn.Task.Join.new
        (α := Except IO.Error (LeanIn.Runtime.Listener × Std.Net.SocketAddress)))
      liftIO (src.runItem (do
        try
          let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
          let addr ← LeanIn.Runtime.Listener.sockName l
          resolveCell e listenerCell (.ok (l, addr))
        catch err => resolveCell e listenerCell (.error err)))
      let (listener, addr) ←
        match ← awaitCellL "RH21 listener" listenerCell with
        | .ok pair => pure pair
        | .error err => throw err
      let lLoop ← liftIO (LeanIn.Runtime.Listener.acceptedLoopId? listener)
      liftIO (listenerLoop.set lLoop)
      let gate ← liftIO (LeanIn.Task.Join.new (α := Unit))
      let clientTask ← liftIO (LeanIn.Runtime.spawnShared e
        (clientExchange hooks addr request gate client))
      -- Public accept on the source loop's plain listener; the continuation runs on this target-owner lane.
      let c ← LeanIn.Runtime.Listener.accept listener hooks
      let before ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? c)
      liftIO (acceptedBefore.set before)
      let moved? ← recordRehome rehome (LeanIn.Runtime.Conn.rehome c lp)
      match moved? with
      | none =>
          liftIO (resolveCell e gate ())
          pure ()
      | some moved =>
          let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
          liftIO (movedLoop.set ml)
          liftIO (resolveCell e gate ())
          let serveOk ←
            try
              LeanIn.Runtime.Conn.servePinned e moved
                (rh21Body entries entryTid pinnedLoop serverRead serverSent reply)
              liftIO (serve.set (some ("ok", "")))
              pure true
            catch err => do
              liftIO (serve.set (some (errorKind err, errorText err)))
              pure false
          if serveOk then
            let _ ← LeanIn.Task.Async.await clientTask
            pure ()
          else
            let closed ←
              try
                closeWaitL "RH21 close" moved
                pure true
              catch err => do
                liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))
                pure false
            if closed then
              let _ ← LeanIn.Task.Async.await clientTask
              pure ()
            else pure ()
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let srcFail ← src.finish
  say (s!"rh|scenario=RH21|sourceTid={src.tid}"
    ++ s!"|targetTid={natText (← targetTid.get)}"
    ++ s!"|listenerLoop={natText (← listenerLoop.get)}"
    ++ s!"|acceptedBefore={natText (← acceptedBefore.get)}"
    ++ s!"|rehome={outcomeText (← rehome.get)}|rehomeKind={kindText (← rehome.get)}"
    ++ s!"|rehomeText={textText (← rehome.get)}"
    ++ s!"|movedLoop={natText (← movedLoop.get)}"
    ++ s!"|serve={outcomeText (← serve.get)}|serveKind={kindText (← serve.get)}"
    ++ s!"|serveText={textText (← serve.get)}"
    ++ s!"|pinnedLoop={natText (← pinnedLoop.get)}"
    ++ s!"|bodyEntries={← entries.get}|bodyEntryTid={natText (← entryTid.get)}"
    ++ s!"|serverReadHex={hexBytes (← serverRead.get)}|serverReadLen={(← serverRead.get).size}"
    ++ s!"|serverSentHex={hexBytes (← serverSent.get)}|serverSentLen={(← serverSent.get).size}"
    ++ s!"|clientSentHex={hexBytes (← client.get).sent}|clientSentLen={(← client.get).sent.size}"
    ++ s!"|clientRecvHex={hexBytes (← client.get).received}"
    ++ s!"|clientRecvLen={(← client.get).received.size}"
    ++ s!"|clientEof={boolText (← client.get).eof}"
    ++ s!"|clientFailure={(← client.get).failed?.getD "none"}"
    ++ s!"|closeFailure={(← closeFailure.get).getD "none"}"
    ++ s!"|sourceFailure={srcFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RP2 — a failed default pump settles a pending move and the next move restarts it -/

private def rp2 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let targetTid ← IO.mkRef (none : Option Nat)
  let pumpBefore ← IO.mkRef "none"
  let pumpAfterFault ← IO.mkRef "none"
  let echoRound ← IO.mkRef false
  let echoFailure ← IO.mkRef "none"
  let rehome1Cell ← IO.mkRef "none"
  let rehome1Out ← IO.mkRef (none : Option (String × String))
  let rehome2Cell ← IO.mkRef "none"
  let rehome2Out ← IO.mkRef (none : Option (String × String))
  let movedLoop ← IO.mkRef (none : Option Nat)
  let movedServerRead ← IO.mkRef ByteArray.empty
  let movedClient ← IO.mkRef ({} : ClientObs)
  let movedCloseFailure ← IO.mkRef (none : Option String)
  let oldProbed ← IO.mkRef false
  let oldServerRead ← IO.mkRef ByteArray.empty
  let oldClient ← IO.mkRef ({} : ClientObs)
  let oldCloseFailure ← IO.mkRef (none : Option String)
  let echoClient ← IO.mkRef ({} : ClientObs)
  let echoServerRead ← IO.mkRef ByteArray.empty
  let echoCloseFailure ← IO.mkRef (none : Option String)
  let oldRequest : ByteArray := "rp2-old-request\n".toUTF8
  let oldReply : ByteArray := "rp2-old-reply\n".toUTF8
  let movedRequest : ByteArray := "rp2-moved-request\n".toUTF8
  let movedReply : ByteArray := "rp2-moved-reply\n".toUTF8
  let echoRequest : ByteArray := "rp2-echo-request\n".toUTF8
  let echoReply : ByteArray := "rp2-echo-reply\n".toUTF8
  -- Bind the listener before any carrier loop exists on this thread: it belongs to the default context and
  -- starts the default pump.
  let defaultBound ←
    try
      let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
      let addr ← LeanIn.Runtime.Listener.sockName l
      pure (some ((l, addr) : LeanIn.Runtime.Listener × Std.Net.SocketAddress))
    catch _ => pure none
  let tgt ← startLoopWorker "rp2-target"
  let outcome ←
    runOnCaller fun e _lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      liftIO (targetTid.set (some tgt.tid))
      match defaultBound with
      | none => throw (.userError "rehomeTest: RP2 could not bind the default-context listener")
      | some (listener, addr) =>
        -- Two fresh default-context sources, each with its own loopback peer parked at a gate.
        let gate1 ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let client1Task ← liftIO (LeanIn.Runtime.spawnShared e
          (clientExchange hooks addr oldRequest gate1 oldClient))
        let c1 ← withWait "rp2 first accept" (LeanIn.Runtime.Listener.accept listener hooks)
        let gate2 ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let client2Task ← liftIO (LeanIn.Runtime.spawnShared e
          (clientExchange hooks addr movedRequest gate2 movedClient))
        let c2 ← withWait "rp2 second accept" (LeanIn.Runtime.Listener.accept listener hooks)
        -- The completed echo round trip is the sync point: the pump has serviced the connection and the
        -- default submission queue is empty.
        let echoGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let echoClientTask ← liftIO (LeanIn.Runtime.spawnShared e
          (clientExchange hooks addr echoRequest echoGate echoClient))
        let echoConn ← withWait "rp2 echo accept" (LeanIn.Runtime.Listener.accept listener hooks)
        serveAfterRefusal e hooks echoConn echoRequest echoReply echoGate echoClientTask
          echoClient echoServerRead echoCloseFailure
        let echoClose ← liftIO (echoCloseFailure.get)
        let echoObs ← liftIO (echoClient.get)
        let echoServer ← liftIO (echoServerRead.get)
        let echoErr := match echoObs.failed?, echoClose with
          | some f, _ => f
          | none, some f => f
          | none, none => "none"
        liftIO do
          echoFailure.set echoErr
          echoRound.set (echoErr == "none"
            && echoObs.sent.toList == echoRequest.toList
            && echoObs.received.toList == echoReply.toList
            && echoServer.toList == echoRequest.toList)
        -- Stage the fault while the pump is parked, then invoke move #1 from the default context.
        let before ← liftIO LeanIn.Runtime.Io.pumpTid?
        liftIO (pumpBefore.set (match before with
          | some tid => s!"some {tid}"
          | none => "none"))
        -- Start clean: empty any staged fault through the seam's clear half so this staged fault is the only one the pump can take.
        liftIO LeanIn.Runtime.Io.clearDefaultPumpFault
        liftIO (LeanIn.Runtime.Io.stageDefaultPumpFault (.userError "rp2 staged pump fault"))
        let rehome1Task ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Conn.rehome c1 tgt.loop))
        let barrier1 ← liftIO (LeanIn.Task.Join.new (α := Unit))
        let _barrier1Task ← liftIO (LeanIn.Runtime.spawnShared e
          (do liftIO (resolveCell e barrier1 ())))
        let _ ← awaitCellL "rp2 launch barrier" barrier1
        -- The pump's own exit clears pumpTid? on both trees: the fixed tree after settling the parked move,
        -- the cut tree after ending the pump task with its failure.
        let rec waitPumpGone : Nat → LeanIn.Task.EAsync IO.Error Bool
          | 0 => pure false
          | n + 1 => do
              match ← liftIO LeanIn.Runtime.Io.pumpTid? with
              | none => pure true
              | some _ => do
                  liftIO (IO.sleep 1)
                  waitPumpGone n
        unless ← waitPumpGone 5000 do
          throw (.userError "rehomeTest: RP2 the default pump did not report its exit")
        let after ← liftIO LeanIn.Runtime.Io.pumpTid?
        liftIO (pumpAfterFault.set (match after with
          | some tid => s!"some {tid}"
          | none => "none"))
        -- Move #2 starts a fresh pump on the fixed tree; the cut tree rethrows the failed pump's error.
        let rehome2Task ← liftIO (LeanIn.Runtime.spawnShared e
          (LeanIn.Runtime.Conn.rehome c2 tgt.loop))
        let moved? ←
          try
            let moved ← withWait "rp2 rehome2" (LeanIn.Task.Async.await rehome2Task)
            liftIO (rehome2Out.set (some ("ok", "")))
            pure (some moved)
          catch err =>
            liftIO (rehome2Out.set (some (errorKind err, errorText err)))
            pure none
        -- Both cells are read by the same non-blocking Join.value? detector after move #2 completes; move
        -- #2's settled cell is the affirmative control for the pending-cell reading of move #1.
        let cell1 ← liftIO (LeanIn.Task.Join.value? rehome1Task.cell)
        let cell2 ← liftIO (LeanIn.Task.Join.value? rehome2Task.cell)
        liftIO do
          rehome1Cell.set (if cell1.isSome then "resolved" else "pending")
          rehome2Cell.set (if cell2.isSome then "resolved" else "pending")
          match cell1 with
          | some (.ok _) => rehome1Out.set (some ("ok", ""))
          | some (.error err) => rehome1Out.set (some (errorKind err, errorText err))
          | none => pure ()
        match moved? with
        | none => pure ()
        | some moved =>
            let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
            liftIO (movedLoop.set ml)
            -- Bind the target listener only now: a carrier listener makes `Io.pumpTid?` report the carrier
            -- owner instead of the default pump, and the pump-exit observation above has already run. The
            -- parked accept keeps the target owner driving while the moved connection's I/O is outstanding.
            let tgtListenerCell ← liftIO
              (LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Runtime.Listener))
            liftIO (tgt.runItem (do
              let r ← try pure (.ok (← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)))
                       catch err => pure (.error err)
              resolveCell e tgtListenerCell r))
            let tgtListener ←
              match ← awaitCellL "rp2 target listener" tgtListenerCell with
              | .ok l => pure l
              | .error err => throw err
            let _tgtKeepalive ← liftIO (LeanIn.Runtime.spawnShared e
              (do let _ ← LeanIn.Runtime.Listener.accept tgtListener hooks; pure ()))
            serveAfterRefusal e hooks moved movedRequest movedReply gate2 client2Task
              movedClient movedServerRead movedCloseFailure
        -- Only if move #1's cell resolved: await its public task (its cell settles after the rollback ran)
        -- and probe the original connection with one request/reply round trip.
        match cell1 with
        | none => pure ()
        | some _ =>
            let _ ← try
                let _ ← withWait "rp2 rehome1 await" (LeanIn.Task.Async.await rehome1Task)
                pure ()
              catch _ => pure ()
            liftIO (oldProbed.set true)
            serveAfterRefusal e hooks c1 oldRequest oldReply gate1 client1Task
              oldClient oldServerRead oldCloseFailure
        -- A move #2 success means the fresh pump is live, so retire it through the public handoff so the
        -- process can exit. The cut tree's rehome #2 refused and its failed pump is already gone; its
        -- recorded failure is not resurrected here.
        match moved? with
        | none => pure ()
        | some _ =>
            let _ ← try
                liftIO LeanIn.Runtime.Io.takeover
                liftIO LeanIn.Runtime.Io.releaseDriver
                pure true
              catch _ => pure false
            pure ()
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  let tgtFail ← tgt.finish
  let rh1 := ← rehome1Out.get
  let rh2 := ← rehome2Out.get
  let oldc := ← oldClient.get
  let movedc := ← movedClient.get
  say (s!"rh|scenario=RP2|targetTid={natText (← targetTid.get)}"
    ++ s!"|pumpBefore={← pumpBefore.get}|pumpAfterFault={← pumpAfterFault.get}"
    ++ s!"|echoRound={boolText (← echoRound.get)}|echoFailure={← echoFailure.get}"
    ++ s!"|rehome1Cell={← rehome1Cell.get}"
    ++ s!"|rehome1={outcomeText rh1}|rehome1Kind={kindText rh1}|rehome1Text={textText rh1}"
    ++ s!"|rehome2Cell={← rehome2Cell.get}"
    ++ s!"|rehome2={outcomeText rh2}|rehome2Kind={kindText rh2}|rehome2Text={textText rh2}"
    ++ s!"|movedLoop={natText (← movedLoop.get)}"
    ++ s!"|movedReadHex={hexBytes (← movedServerRead.get)}"
    ++ s!"|movedReadLen={(← movedServerRead.get).size}"
    ++ s!"|movedReplyHex={hexBytes movedReply}|movedReplyLen={movedReply.size}"
    ++ s!"|movedPeerSentHex={hexBytes movedc.sent}|movedPeerSentLen={movedc.sent.size}"
    ++ s!"|movedPeerRecvHex={hexBytes movedc.received}|movedPeerRecvLen={movedc.received.size}"
    ++ s!"|oldProbed={boolText (← oldProbed.get)}"
    ++ s!"|oldReadHex={hexBytes (← oldServerRead.get)}"
    ++ s!"|oldReadLen={(← oldServerRead.get).size}"
    ++ s!"|oldReplyHex={hexBytes oldReply}|oldReplyLen={oldReply.size}"
    ++ s!"|oldPeerSentHex={hexBytes oldc.sent}|oldPeerSentLen={oldc.sent.size}"
    ++ s!"|oldPeerRecvHex={hexBytes oldc.received}|oldPeerRecvLen={oldc.received.size}"
    ++ s!"|movedCloseFailure={(← movedCloseFailure.get).getD "none"}"
    ++ s!"|oldCloseFailure={(← oldCloseFailure.get).getD "none"}"
    ++ s!"|movedPeerFailure={movedc.failed?.getD "none"}"
    ++ s!"|oldPeerFailure={oldc.failed?.getD "none"}"
    ++ s!"|targetFailure={tgtFail.getD "none"}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  return 0

/-! ## RP3 — a default-pump failure after the target admitted a move's commit -/

private def rp3Drain (e : Ex) (label : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let barrier ← liftIO (LeanIn.Task.Join.new (α := Unit))
  let _ ← liftIO (LeanIn.Runtime.spawnShared e
    (do liftIO (resolveCell e barrier ())))
  let _ ← awaitCellL label barrier
  pure ()

private def rp3 : IO UInt32 := do
  let failure ← IO.mkRef (none : Option String)
  let targetTid ← IO.mkRef (none : Option Nat)
  let callerTid ← IO.mkRef (none : Option Nat)
  let pumpBefore ← IO.mkRef "none"
  let pumpAfterFault ← IO.mkRef "none"
  let echoRound ← IO.mkRef false
  let echoFailure ← IO.mkRef "none"
  let rehome1Cell ← IO.mkRef "none"
  let rehome1Out ← IO.mkRef (none : Option (String × String))
  let rehome2Cell ← IO.mkRef "none"
  let rehome2Out ← IO.mkRef (none : Option (String × String))
  let restartCell ← IO.mkRef "none"
  let restartEcho ← IO.mkRef (none : Option (String × String))
  let restartMovedLoop ← IO.mkRef (none : Option Nat)
  let restartServerRead ← IO.mkRef ByteArray.empty
  let restartCloseFailure ← IO.mkRef (none : Option String)
  let restartPeerObs ← IO.mkRef ({} : ClientObs)
  let peerCell ← IO.mkRef "none"
  let peerEof ← IO.mkRef false
  let peer1Obs ← IO.mkRef ({} : ClientObs)
  let peer1CloseFailure ← IO.mkRef (none : Option String)
  let targetLive ← IO.mkRef false
  let targetFailure ← IO.mkRef "none"
  let echoRequest : ByteArray := "rp3-echo-request\n".toUTF8
  let echoReply : ByteArray := "rp3-echo-reply\n".toUTF8
  let restartRequest : ByteArray := "rp3-restart-request\n".toUTF8
  let restartReply : ByteArray := "rp3-restart-reply\n".toUTF8
  let defaultBound ←
    try
      let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
      let addr ← LeanIn.Runtime.Listener.sockName l
      pure (some ((l, addr) : LeanIn.Runtime.Listener × Std.Net.SocketAddress))
    catch _ => pure none
  let tgt ← startLoopWorker "rp3-target"
  let tgtHoldRef ← IO.mkRef (none : Option Latch)
  let outcome ←
    runOnCaller fun e lp => do
      let hooks ← liftIO LeanIn.Runtime.Hooks.new
      liftIO (targetTid.set (some tgt.tid))
      let caller ← liftIO threadNat
      liftIO (callerTid.set (some caller))
      match defaultBound with
      | none => throw (.userError "rehomeTest: RP3 could not bind the default-context listener")
      | some (listener, addr) =>
        try
          -- The completed echo round trip is the default pump's sync point.
          let echoGate ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let echoClient ← liftIO (IO.mkRef ({} : ClientObs))
          let echoServerRead ← liftIO (IO.mkRef ByteArray.empty)
          let echoCloseFailure ← liftIO (IO.mkRef (none : Option String))
          let echoClientTask ← liftIO (LeanIn.Runtime.spawnShared e
            (clientExchange hooks addr echoRequest echoGate echoClient))
          let echoConn ← withWait "rp3 echo accept" (LeanIn.Runtime.Listener.accept listener hooks)
          serveAfterRefusal e hooks echoConn echoRequest echoReply echoGate echoClientTask
            echoClient echoServerRead echoCloseFailure
          let echoClose ← liftIO echoCloseFailure.get
          let echoObs ← liftIO echoClient.get
          let echoServer ← liftIO echoServerRead.get
          let echoErr := match echoObs.failed?, echoClose with
            | some f, _ => f
            | none, some f => f
            | none, none => "none"
          liftIO do
            echoFailure.set echoErr
            echoRound.set (echoErr == "none"
              && echoObs.sent.toList == echoRequest.toList
              && echoObs.received.toList == echoReply.toList
              && echoServer.toList == echoRequest.toList)
          let before ← liftIO LeanIn.Runtime.Io.pumpTid?
          liftIO (pumpBefore.set (match before with
            | some tid => s!"some {tid}"
            | none => "none"))
          -- Gate the target worker before any move reaches it.
          let tgtHold0 ← gateWorker e tgt
          liftIO (tgtHoldRef.set (some tgtHold0))
          -- First fresh default-source connection: its peer only waits for a gate and reads to EOF.
          let gate1 ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let peer1Done ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let _peer1Task ← liftIO (LeanIn.Runtime.spawnShared e
            (show LeanIn.Task.EAsync IO.Error Unit from do
              let _ ← rh19AbortPeer hooks addr gate1 peer1Obs peer1CloseFailure
              liftIO (resolveCell e peer1Done ())))
          let c1 ← withWait "rp3 first accept" (LeanIn.Runtime.Listener.accept listener hooks)
          -- Third fresh default-source connection: the restart echo peer.
          let gate3 ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let peer3Task ← liftIO (LeanIn.Runtime.spawnShared e
            (clientExchange hooks addr restartRequest gate3 restartPeerObs))
          let c3 ← withWait "rp3 restart accept" (LeanIn.Runtime.Listener.accept listener hooks)
          -- Move #1: its spawn plus launch barrier queues the source move on the default pump.
          let rehome1Task ← liftIO (LeanIn.Runtime.spawnShared e
            (LeanIn.Runtime.Conn.rehome c1 tgt.loop))
          let barrier1 ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let _barrier1Task ← liftIO (LeanIn.Runtime.spawnShared e
            (do liftIO (resolveCell e barrier1 ())))
          let _ ← awaitCellL "rp3 rehome1 launch" barrier1
          -- Accepting the second fresh connection needs a default-pump iteration after the move was queued,
          -- so its completion syncs that the pump applied SUB_REHOME and queued the target handoff.
          let gate2 ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let peer2Obs ← liftIO (IO.mkRef ({} : ClientObs))
          let _peer2Task ← liftIO (LeanIn.Runtime.spawnShared e
            (clientMinimal hooks addr gate2 peer2Obs))
          let c2 ← withWait "rp3 second accept" (LeanIn.Runtime.Listener.accept listener hooks)
          -- Hold the default loop in a driver session so the target drive's queued commit is not applied
          -- before the staged fault is taken.
          liftIO LeanIn.Runtime.Io.takeover
          -- One gated target-owner drive applies SUB_REHOME_FD, admits the commit, and dispatches the
          -- adoption acknowledgement; the waiting step then parks at the finish await.
          let (tgtHold1, tgtDone1) ← stepWorker e tgt tgtHold0 true true
          liftIO (tgtHoldRef.set (some tgtHold1))
          let _ ← awaitCellL "rp3 target adoption drive" tgtDone1
          -- Stage the fault, release the session, and spawn move #2; its fresh pump takes the fault at its
          -- top and dies before applying anything.
          -- Start clean: empty any staged fault through the seam's clear half so this staged fault is the only one the pump can take.
          liftIO LeanIn.Runtime.Io.clearDefaultPumpFault
          liftIO (LeanIn.Runtime.Io.stageDefaultPumpFault (.userError "rp3 staged pump fault"))
          liftIO LeanIn.Runtime.Io.releaseDriver
          let rehome2Task ← liftIO (LeanIn.Runtime.spawnShared e
            (LeanIn.Runtime.Conn.rehome c2 tgt.loop))
          let barrier2 ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let _barrier2Task ← liftIO (LeanIn.Runtime.spawnShared e
            (do liftIO (resolveCell e barrier2 ())))
          let _ ← awaitCellL "rp3 rehome2 launch" barrier2
          -- Wait for the pump task's own exit through the public takeover/reapPump route: on the fixed tree
          -- the entry is already dropped, on the cut tree the reaping wait observes the failed task.
          -- An IO throw from takeover's reap is caught at the IO level, because liftIO passes an IO
          -- exception through rather than as an EAsync error.
          let took ← liftIO (try
              LeanIn.Runtime.Io.takeover
              pure true
            catch _ => pure false)
          if took then liftIO LeanIn.Runtime.Io.releaseDriver
          let rec waitPumpGone : Nat → LeanIn.Task.EAsync IO.Error Bool
            | 0 => pure false
            | n + 1 => do
                match ← liftIO LeanIn.Runtime.Io.pumpTid? with
                | none => pure true
                | some _ => do
                    liftIO (IO.sleep 1)
                    waitPumpGone n
          unless ← waitPumpGone 5000 do
            throw (.userError "rehomeTest: RP3 the default pump did not report its exit")
          let after ← liftIO LeanIn.Runtime.Io.pumpTid?
          liftIO (pumpAfterFault.set (match after with
            | some tid => s!"some {tid}"
            | none => "none"))
          -- Let the settled continuations run on the caller executor before non-blocking cell reads.
          for _ in [:8] do rp3Drain e "rp3 settlement drain"
          let cell1 ← liftIO (LeanIn.Task.Join.value? rehome1Task.cell)
          let cell2 ← liftIO (LeanIn.Task.Join.value? rehome2Task.cell)
          liftIO do
            rehome1Cell.set (if cell1.isSome then "resolved" else "pending")
            rehome2Cell.set (if cell2.isSome then "resolved" else "pending")
            match cell1 with
            | some (.ok _) => rehome1Out.set (some ("ok", ""))
            | some (.error err) => rehome1Out.set (some (errorKind err, errorText err))
            | none => pure ()
            match cell2 with
            | some (.ok _) => rehome2Out.set (some ("ok", ""))
            | some (.error err) => rehome2Out.set (some (errorKind err, errorText err))
            | none => pure ()
          -- Restart the default pump through a public move of the third fresh connection to the caller's
          -- live loop; its cell settles on both trees, making it the pending-cell detector's control.
          let rehome3Task ← liftIO (LeanIn.Runtime.spawnShared e
            (LeanIn.Runtime.Conn.rehome c3 lp))
          let restartMoved? ←
            try
              let moved ← withWait "rp3 restart rehome" (LeanIn.Task.Async.await rehome3Task)
              liftIO (restartEcho.set (some ("ok", "")))
              pure (some moved)
            catch err =>
              liftIO (restartEcho.set (some (errorKind err, errorText err)))
              pure none
          let cell3 ← liftIO (LeanIn.Task.Join.value? rehome3Task.cell)
          liftIO (restartCell.set (if cell3.isSome then "resolved" else "pending"))
          match restartMoved? with
          | none => pure ()
          | some moved =>
              let ml ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? moved)
              liftIO (restartMovedLoop.set ml)
              try
                serveAfterRefusal e hooks moved restartRequest restartReply gate3 peer3Task
                  restartPeerObs restartServerRead restartCloseFailure
              catch err =>
                liftIO (restartEcho.set (some (errorKind err, errorText err)))
          -- One gated target-owner drive services the settlement's queued SUB_CLOSE while the target
          -- loop stays live. It uses the pump-shaped drive so a target loop with no parked entry still
          -- reaches the native submission queue carrying the close.
          let tgtDone2 ← liftIO (LeanIn.Task.Join.new (α := Unit))
          let tgtHold2 ← liftIO Latch.new
          liftIO (tgt.runItem (do
            let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce tgt.loop false
            resolveCell e tgtDone2 ()
            tgtHold2.wait))
          liftIO (tgtHoldRef.set (some tgtHold2))
          liftIO tgtHold1.signal
          let _ ← awaitCellL "rp3 target close drive" tgtDone2
          -- Release the first peer's gate and read its end-of-stream observation non-blockingly.
          liftIO (resolveCell e gate1 ())
          rp3Drain e "rp3 peer read submit"
          let _ ← liftIO (LeanIn.Runtime.Io.driveOnce true)
          rp3Drain e "rp3 peer read result"
          let peerDoneVal ← liftIO (LeanIn.Task.Join.value? peer1Done)
          let peerObs ← liftIO peer1Obs.get
          liftIO do
            peerCell.set (if peerDoneVal.isSome then "resolved" else "pending")
            peerEof.set peerObs.eof
          let owner ← liftIO tgt.loop.ownerTid?
          liftIO (targetLive.set (owner == some tgt.tid))
          -- Release the target worker's gate for the final join; the observation above is while it is live.
          liftIO (match ← tgtHoldRef.get with
            | some h => h.signal
            | none => pure ())
          liftIO (tgtHoldRef.set none)
          -- Retire the restarted pump on the fixed tree so the process can exit; the cut tree's recorded
          -- failed pump entry surfaces the rethrow here and is ignored by cleanup.
          let _ ← liftIO (try
              LeanIn.Runtime.Io.takeover
              LeanIn.Runtime.Io.releaseDriver
              pure true
            catch _ => pure false)
          pure ()
        catch err =>
          liftIO (match ← tgtHoldRef.get with
            | some h => h.signal
            | none => pure ())
          liftIO (tgtHoldRef.set none)
          throw err
  match outcome with
  | .error err => recordFailure failure err
  | .ok () => pure ()
  -- A resolved move #1 released the target's delivery reservation, so the target worker joins normally.
  -- When its cell stays pending the reservation is still held and a stop would drain without end, so that
  -- tree does not join the target; the scenario has already observed the live target and exits with its
  -- record, leaving the held loop to process exit.
  if (← rehome1Cell.get) == "resolved" then
    let tgtFail ← tgt.finish
    targetFailure.set (tgtFail.getD "none")
  let rh1 := ← rehome1Out.get
  let rh2 := ← rehome2Out.get
  let restart := ← restartEcho.get
  let restartServer ← restartServerRead.get
  let restartPeer := ← restartPeerObs.get
  let peerObs := ← peer1Obs.get
  say (s!"rh|scenario=RP3|targetTid={natText (← targetTid.get)}"
    ++ s!"|callerTid={natText (← callerTid.get)}"
    ++ s!"|pumpBefore={← pumpBefore.get}|pumpAfterFault={← pumpAfterFault.get}"
    ++ s!"|echoRound={boolText (← echoRound.get)}|echoFailure={← echoFailure.get}"
    ++ s!"|rehome1Cell={← rehome1Cell.get}"
    ++ s!"|rehome1={outcomeText rh1}|rehome1Kind={kindText rh1}|rehome1Text={textText rh1}"
    ++ s!"|rehome2Cell={← rehome2Cell.get}"
    ++ s!"|rehome2={outcomeText rh2}|rehome2Kind={kindText rh2}|rehome2Text={textText rh2}"
    ++ s!"|restartCell={← restartCell.get}"
    ++ s!"|restartEcho={outcomeText restart}|restartEchoKind={kindText restart}|restartEchoText={textText restart}"
    ++ s!"|restartMovedLoop={natText (← restartMovedLoop.get)}"
    ++ s!"|restartReadHex={hexBytes restartServer}|restartReadLen={restartServer.size}"
    ++ s!"|restartReplyHex={hexBytes restartReply}|restartReplyLen={restartReply.size}"
    ++ s!"|restartPeerSentHex={hexBytes restartPeer.sent}|restartPeerSentLen={restartPeer.sent.size}"
    ++ s!"|restartPeerRecvHex={hexBytes restartPeer.received}|restartPeerRecvLen={restartPeer.received.size}"
    ++ s!"|restartPeerEof={boolText restartPeer.eof}"
    ++ s!"|restartPeerFailure={restartPeer.failed?.getD "none"}"
    ++ s!"|restartCloseFailure={(← restartCloseFailure.get).getD "none"}"
    ++ s!"|targetLive={boolText (← targetLive.get)}"
    ++ s!"|peerCell={← peerCell.get}"
    ++ s!"|peerEof={boolText (← peerEof.get)}"
    ++ s!"|peerFailure={peerObs.failed?.getD "none"}"
    ++ s!"|peerCloseFailure={(← peer1CloseFailure.get).getD "none"}"
    ++ s!"|targetFailure={← targetFailure.get}"
    ++ s!"|failure={(← failure.get).getD "none"}|done=1")
  -- On the tree whose move #1 cell stayed pending, the held delivery reservation keeps the target
  -- loop's teardown draining without bound; the record is complete, so end the process here instead of
  -- waiting on that teardown.
  if (← rehome1Cell.get) != "resolved" then
    IO.Process.exit 0
  return 0

end RehomeTest

/-- `lake exe rehomeTest <RH1|RH2|RH3|RH4|RH5|RH6|RH7|RH8|RH9|RH10|RH10a|RH11|RH12|RH13|RH14|RH15|RH16|RH18|RH19|RH20|RH21|RP2|RP3>`. -/
public def main (args : List String) : IO UInt32 := do
  RehomeTest.startStuckWatchdog
  let code ←
    match args with
    | [scenario] =>
        match scenario with
        | "RH1" => RehomeTest.rh1
        | "RH2" => RehomeTest.rh2
        | "RH3" => RehomeTest.rh3
        | "RH4" => RehomeTest.rh4
        | "RH5" => RehomeTest.rh5
        | "RH6" => RehomeTest.rh6
        | "RH7" => RehomeTest.rh7
        | "RH8" => RehomeTest.rh8
        | "RH9" => RehomeTest.rh9
        | "RH10" => RehomeTest.rh10
        | "RH10a" => RehomeTest.rh10a
        | "RH11" => RehomeTest.rh11
        | "RH12" => RehomeTest.rh12
        | "RH13" => RehomeTest.rh13
        | "RH14" => RehomeTest.rh14
        | "RH15" => RehomeTest.rh15
        | "RH16" => RehomeTest.rh16
        | "RH18" => RehomeTest.rh18
        | "RH19" => RehomeTest.rh19
        | "RH20" => RehomeTest.rh20
        | "RH21" => RehomeTest.rh21
        | "RP2" => RehomeTest.rp2
        | "RP3" => RehomeTest.rp3
        | other => do
            IO.eprintln s!"rehomeTest: unknown scenario {other}"
            return 2
    | _ => do
        IO.eprintln "usage: rehomeTest <RH1|RH2|RH3|RH4|RH5|RH6|RH7|RH8|RH9|RH10|RH10a|RH11|RH12|RH13|RH14|RH15|RH16|RH18|RH19|RH20|RH21|RP2|RP3>"
        return 2
  RehomeTest.diagDone.atomically do set true
  return code

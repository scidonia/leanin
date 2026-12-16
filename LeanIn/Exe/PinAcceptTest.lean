module

import LeanIn

/-!
# Pin-at-accept behavior fixture

`lake exe pinAcceptTest <scenario>` drives `Conn.servePinned`, the opt-in that runs an ordinary/exclusive
accepted connection's body and completions on the carrier that accepted it. Every scenario builds its own
executor and listeners, uses same-host loopback peers only, and reaches no external service and no live clock. A
peer is a second computation in the same process, so the bytes each side sees are observable together.

The program is started on worker `0`'s pinned lane (`Runtime.Spawn.spawnCallerLane`), so the listener it binds and the
accepts it claims belong to worker `0`'s loop, and `IO.getTID` inside the accept continuation is the accepting
loop's thread. That entry also makes worker `0`'s pinned lane the chain's shared route, so a parked
`Listener.accept` resumes on the accepting carrier rather than wherever the shared inject lands.

Each scenario prints one `pa|scenario=...` record whose fields the shell fixture binds. The executable asserts no
relation itself: it prints the values the public operations produced and exits 0 once the record is printed. A
staging step's failure is named in `failure`, a peer's own failure in that peer's `...ClientFailure` field, and a
refused cleanup close in the scenario's `...CloseFailure` field rather than being discarded or waited on.
Scenario controls:

- **PA1** — an ordinary accepted connection's accepting-loop identity, body-entry thread, and the thread after a
  completed receive and send are recorded for the same connection; the peer records what it sent and read.
- **PA2** — a control connection is served by its owner, then a second accepted connection from the same
  ordinary listener is handed through an in-process gate to worker `1` of the same executor, which attempts
  `Conn.servePinned` and reports its refusal. The selector also accepts a connection from a general shared-root
  task on a listener bound on another executor's carrier loop, so the connection records that loop's accepting
  thread while its accept completion always resumes on this executor's shared inject; `Conn.servePinned`
  refuses it there before the body or any socket work.
- **PA3** — the same shape, with the second connection handed to worker `0` of a distinct executor; the attempt
  names the accepting executor, so an equal worker index is not ownership.
- **PA4** — one connection is served once, then `Conn.servePinned` is called a second time for it; the body-entry
  count stays at one.
- **PA5** — an ordinary connection is served as the control, then a connection accepted from the public
  low-level group-listener surface is passed to `Conn.servePinned` and refused before its body runs.
-/

open LeanIn

namespace PinAcceptTest

/-! ## Record helpers -/

/-- A record field holds one `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

/-- The constructor word of an `IO.Error`, so the record names the failure's kind and not only its text. -/
private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

/-- The error's payload for a `userError`, and the rendering for any other constructor. -/
private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Lower-case hexadecimal of every byte, with no separators. The record states the length separately, so a
retained newline or a trailing byte is visible rather than folded away. -/
private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def natText : Option Nat → String
  | some n => toString n
  | none => "-"

/-- A recorded byte observation as bytes. An absent observation prints as the empty byte string; the record's
separate length and EOF fields carry the distinction, so this never stands in for the observation itself. -/
private def bytesOrEmpty : Option ByteArray → ByteArray
  | some bytes => bytes
  | none => ByteArray.empty

private def boolText (b : Bool) : String := if b then "1" else "0"

private def outcomeText (outcome : Option (String × String)) : String :=
  match outcome with
  | some (kind, _) => if kind == "ok" then "ok" else "refused"
  | none => "none"

private def kindText (outcome : Option (String × String)) : String :=
  match outcome with
  | some (kind, _) => kind
  | none => "none"

private def textText (outcome : Option (String × String)) : String :=
  match outcome with
  | some (_, text) => if text.isEmpty then "-" else text
  | none => "-"

/-- One line per record, flushed, so a caller stopped at the fixture's bound still leaves what it reached. -/
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def threadNat : IO Nat := do return (← IO.getTID).toNat

/-- An `IO` action lifted into the fixture's error-carrying computation. -/
private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

/-! ## A one-shot completion latch, so the driver thread waits without a clock -/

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

/-! ## Connection helpers -/

/-- The peer's observations: what it sent, every byte it read to the end of stream, and whether it saw that
end. -/
private structure ClientObs where
  sent      : ByteArray := ByteArray.empty
  received  : ByteArray := ByteArray.empty
  eof       : Bool := false
  failed?   : Option String := none
deriving Inhabited

/-- Read a shared connection to the end of stream, keeping every byte. -/
private partial def readConnAll (hooks : LeanIn.Runtime.Hooks) (c : LeanIn.Runtime.Conn)
    (acc : ByteArray) : LeanIn.Task.EAsync IO.Error ByteArray := do
  match ← LeanIn.Runtime.Conn.recv c hooks 65536 with
  | none => return acc
  | some bs => readConnAll hooks c (acc ++ bs)

/-- Read a pinned connection until one line has arrived or the peer closes, keeping every byte. -/
private partial def readPinnedLine (pc : LeanIn.Runtime.PinnedConn) (acc : ByteArray) :
    LeanIn.Runtime.Pinned ByteArray := do
  if acc.toList.any (fun b => b == (10 : UInt8)) then return acc
  match ← LeanIn.Runtime.PinnedConn.recv pc 65536 with
  | none => return acc
  | some bs => readPinnedLine pc (acc ++ bs)

/-- Run an `IO` action on the pinned connection's carrier and return its result. -/
private def ownerIO (pc : LeanIn.Runtime.PinnedConn) (act : IO α) : LeanIn.Runtime.Pinned α := do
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

/-- The peer side: connect, optionally send one line, then read to the end of stream. -/
private def clientExchange (hooks : LeanIn.Runtime.Hooks) (addr : Std.Net.SocketAddress)
    (request : ByteArray) (obs : IO.Ref ClientObs) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    let c ← LeanIn.Runtime.Io.connect addr 5000
    liftIO (obs.modify fun o => { o with sent := request })
    if request.size > 0 then
      LeanIn.Runtime.Conn.send c hooks request
    let received ← readConnAll hooks c ByteArray.empty
    -- Record what the peer read before its own close: a close submission that fails is then an additional
    -- failure, not a reason to drop the bytes and EOF the peer already observed.
    liftIO (obs.modify fun o => { o with received := received, eof := true })
    liftIO (LeanIn.Runtime.Io.close c)
  catch err =>
    liftIO (obs.modify fun o => { o with failed? := some (errorKind err ++ ":" ++ errorText err) })

/-! ## Bodies -/

/-- What the PA1 body recorded: the thread that entered it and the thread after each completed operation. -/
private structure Pa1BodyObs where
  entryTid : Nat := 0
  recvTid  : Nat := 0
  sendTid  : Nat := 0
  received : ByteArray := ByteArray.empty
deriving Inhabited

private def pa1Request : ByteArray := "pa1-request\n".toUTF8
private def pa1Reply : ByteArray := "pa1-reply\n".toUTF8
private def controlRequest : ByteArray := "control-request\n".toUTF8
private def controlReply : ByteArray := "control-reply\n".toUTF8
private def attemptEnteredMarker : ByteArray := "attempt-entered\n".toUTF8

/-- The PA1 body: entry thread, a completed receive, a completed send, and the thread after each. -/
private def pa1Body (entries : IO.Ref Nat) (obs : IO.Ref Pa1BodyObs) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  ownerIO pc (entries.modify (· + 1))
  let entryTid ← ownerIO pc threadNat
  let received ← readPinnedLine pc ByteArray.empty
  let recvTid ← ownerIO pc threadNat
  LeanIn.Runtime.PinnedConn.send pc pa1Reply
  let sendTid ← ownerIO pc threadNat
  ownerIO pc (obs.modify fun o =>
    { o with entryTid := entryTid, recvTid := recvTid, sendTid := sendTid, received := received })

/-- A control body: enter, count the entry, read the peer's line, record it and answer with a marker. -/
private def controlBody (entries : IO.Ref Nat) (received : IO.Ref (Option ByteArray))
    (reply : ByteArray) : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  ownerIO pc (entries.modify (· + 1))
  let request ← readPinnedLine pc ByteArray.empty
  ownerIO pc (received.set (some request))
  LeanIn.Runtime.PinnedConn.send pc reply

/-- The marker a body leaves if it is entered at all: a refused attempt must leave no bytes on the peer. -/
private def attemptBody (entries : IO.Ref Nat) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  ownerIO pc (entries.modify (· + 1))
  LeanIn.Runtime.PinnedConn.send pc attemptEnteredMarker

/-! ## The cross-worker / cross-executor attempt -/

/-- Place `attempt` on `worker`'s pinned lane. The item's firing index is the worker it is pushed to, so the
computation's context names that lane. -/
private def pushAttempt {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (attemptCancel : LeanIn.Task.Cancel) (attempt : LeanIn.Task.EAsync IO.Error Unit) : IO Unit := do
  let item := LeanIn.Task.Item.ofIndexed (some attemptCancel)
    (fun i => LeanIn.Runtime.fired attemptCancel e attempt (fun _ _ => pure ()) i)
  match ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable item).val with
  | .accepted => pure ()
  | .refused => throw (IO.userError "pinAcceptTest: the attempt item was refused")

/-- Run `act` on `worker`'s pinned lane and wait for it from the calling step. The item's completion publishes
the outcome to a join cell, so the caller parks rather than blocking its carrier; an `IO` exception that escapes
the action is caught on that lane and delivered as the outcome, because the item runs on a carrier thread that
no other step may take down. -/
private def runOnLane {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (act : LeanIn.Task.EAsync IO.Error Unit) : LeanIn.Task.EAsync IO.Error Unit := do
  -- The item's outcome travels inside the join cell: resolving it is what resumes the caller, so the value
  -- must already be there. Both the computation's own finish and an `IO` exception that escapes it settle the
  -- same cell, and first-wins makes the second settlement a no-op.
  let cell ← liftIO (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let cancel ← liftIO LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (fun i => do
      try
        LeanIn.Runtime.fired cancel e act
          (fun v _ => LeanIn.Task.Join.resolveFirst cell (LeanIn.Runtime.sharedPush e) v) i
      catch err =>
        LeanIn.Task.Join.resolveFirst cell (LeanIn.Runtime.sharedPush e) (.error err))
  match ← liftM (LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable item).val) with
  | .accepted => pure ()
  | .refused => throw (IO.userError "pinAcceptTest: the lane item was refused")
  let outcome ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.await (show LeanIn.Task.Task (Except IO.Error Unit) from ⟨cell, cancel⟩))
  match outcome with
  | .ok () => pure ()
  | .error err => throw err

/-- Close a connection whose serving call was refused, recording the failure instead of discarding it. A
refused wrapper installs no route and runs no body, so this close is what releases the peer; its failure is an
additional observed failure after the primary outcome, and the caller skips a peer wait that the failed close
would otherwise strand. The close is awaited: a bare submission would sit in the connection's loop queue until
some unrelated work woke that loop's carrier, and the registration the await leaves is what keeps the owner
driving until the native close has run, so the peer can read its end of stream. A successful close records
nothing, and a recorded failure is never cleared: a selector with more than one refusal cleanup reports any of
them. -/
private def closeRefused (c : LeanIn.Runtime.Conn) (closeFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit :=
  try
    LeanIn.Runtime.Io.closeWait c
  catch err =>
    liftIO (closeFailure.set (some (errorKind err ++ ":" ++ errorText err)))

/-- One attempted serve of a connection the attempt step does not own. The outcome is recorded whatever the
wrapper reports; a refused serve is followed by a close whose own failure is recorded rather than discarded (a
wrapper that already closed after a body failure makes that close a no-op, and any error it does report is
surfaced too). The waiting program is released through `resolvePush` — the accepting executor's shared route, so
its continuation runs on that executor rather than on the attempt's. -/
private def attemptServe {cap : Nat} (callExec : LeanIn.Runtime.Executor cap)
    (resolvePush : LeanIn.Task.Item → BaseIO Unit) (c : LeanIn.Runtime.Conn)
    (entries : IO.Ref Nat) (outcome : IO.Ref (Option (String × String)))
    (closeFailure : IO.Ref (Option String))
    (doneCell : LeanIn.Task.Join Unit) : LeanIn.Task.EAsync IO.Error Unit := do
  let refused ←
    try
      LeanIn.Runtime.Conn.servePinned callExec c (attemptBody entries)
      liftIO (outcome.set (some ("ok", "")))
      pure false
    catch err =>
      liftIO (outcome.set (some (errorKind err, errorText err)))
      pure true
  if refused then
    closeRefused c closeFailure
  liftIO (LeanIn.Task.Join.resolve doneCell resolvePush ())

/-! ## Scenario programs -/

/-- PA1: one ordinary accepted connection, pinned and driven by its accepting carrier. -/
private def pa1Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (entries : IO.Ref Nat) (bodyObs : IO.Ref Pa1BodyObs) (clientObs : IO.Ref ClientObs)
    (acceptedLoop : IO.Ref (Option Nat)) (serve : IO.Ref (Option (String × String)))
    (serveCloseFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
  let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
  let client ← liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks addr pa1Request clientObs))
  let c ← LeanIn.Runtime.Listener.accept l hooks
  let loopId ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? c)
  liftIO (acceptedLoop.set loopId)
  let ok ←
    try
      LeanIn.Runtime.Conn.servePinned e c (pa1Body entries bodyObs)
      liftIO (serve.set (some ("ok", "")))
      pure true
    catch err =>
      liftIO (serve.set (some (errorKind err, errorText err)))
      pure false
  liftIO (LeanIn.Runtime.Listener.close l)
  if ok then
    let _ ← LeanIn.Task.Async.await client
    pure ()
  else
    closeRefused c serveCloseFailure
    match ← liftIO serveCloseFailure.get with
    | some _ => pure ()
    | none =>
        let _ ← LeanIn.Task.Async.await client
        pure ()

/-- PA2/PA3 common shape: a control connection served by its owner, then a second accepted connection from the
same ordinary listener handed to `attempt` on `attemptWorker` of `foreign`. A loop context has one listener at
a time, so one listener serves both connections; the control peer connects and its connection is accepted and
served before the attempt peer is started, which keeps which connection is which independent of accept order. -/
private def attemptProgram {cap : Nat} (e foreign : LeanIn.Runtime.Executor cap)
    (attemptWorker : Nat)
    (controlEntries attemptEntries : IO.Ref Nat)
    (controlReceived : IO.Ref (Option ByteArray))
    (controlClient attemptClient : IO.Ref ClientObs)
    (controlLoop attemptLoop : IO.Ref (Option Nat))
    (attemptOutcome : IO.Ref (Option (String × String)))
    (attemptCloseFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let listener ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
  let addr ← liftIO (LeanIn.Runtime.Listener.sockName listener)
  let client1 ←
    liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks addr controlRequest controlClient))
  let c1 ← LeanIn.Runtime.Listener.accept listener hooks
  let loop1 ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? c1)
  liftIO (controlLoop.set loop1)
  -- The control body closes its connection when it returns, so this step is still the accepting carrier when
  -- the attempt peer is started.
  LeanIn.Runtime.Conn.servePinned e c1 (controlBody controlEntries controlReceived controlReply)
  let client2 ←
    liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks addr ByteArray.empty attemptClient))
  let c2 ← LeanIn.Runtime.Listener.accept listener hooks
  let loop2 ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? c2)
  liftIO (attemptLoop.set loop2)
  -- Both connections are accepted, and this step is still the accepting carrier: retire the listener here
  -- rather than after the hand-off, whose completion may resume on another carrier.
  liftIO (LeanIn.Runtime.Listener.close listener)
  let doneCell ← liftIO (LeanIn.Task.Join.new (α := Unit))
  let attemptCancel ← liftIO LeanIn.Task.Cancel.new
  let attempt : LeanIn.Task.EAsync IO.Error Unit :=
    -- The attempt names the accepting executor, so a caller running on another executor's lane has its
    -- worker-index claim checked against the accepting executor's token.
    attemptServe e (LeanIn.Runtime.sharedPush e) c2 attemptEntries attemptOutcome attemptCloseFailure doneCell
  liftIO (pushAttempt foreign attemptWorker attemptCancel attempt)
  let waitCancel ← liftIO LeanIn.Task.Cancel.new
  let waitTask : LeanIn.Task.Task Unit := ⟨doneCell, waitCancel⟩
  let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await waitTask)
  let attemptClose ← liftIO attemptCloseFailure.get
  let _ ← LeanIn.Task.Async.await client1
  -- A refused serve whose cleanup close failed leaves the attempt peer with no EOF; awaiting it would strand
  -- the scenario, so the recorded close failure is the observation instead and the peer wait is skipped.
  match attemptClose with
  | some _ => pure ()
  | none =>
      let _ ← LeanIn.Task.Async.await client2
      pure ()

/-- Bind the general shared-root subcase's ordinary listener on this carrier loop, start its peer on `e`'s
shared inject, and accept the peer here, on the same caller/carrier loop. The connection therefore records this
loop's accepting thread before any shared-root step sees it, and the listener is retired once it has handed the
connection over. -/
private def sharedSetup {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (conn : IO.Ref (Option LeanIn.Runtime.Conn))
    (peer : IO.Ref (Option (LeanIn.Task.Task (Except IO.Error Unit))))
    (client : IO.Ref ClientObs) : LeanIn.Task.EAsync IO.Error Unit := do
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
  let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
  let peerTask ← liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks addr ByteArray.empty client))
  liftIO (peer.set (some peerTask))
  let c ← LeanIn.Runtime.Listener.accept l hooks
  liftIO (conn.set (some c))
  liftIO (LeanIn.Runtime.Listener.close l)

/-- The general shared-root subcase of PA2: an ordinary connection that was accepted on another executor's
carrier loop — so it records that loop's accepting thread — is offered to `Conn.servePinned` from a task on `e`'s
shared inject. That completion can only resume on an `e` carrier, which is never the accepting thread, so the
wrapper's accept-time proof refuses it deterministically before the body or any socket work. -/
private def sharedServeProgram {cap sharedCap : Nat} (e : LeanIn.Runtime.Executor cap)
    (sharedExec : LeanIn.Runtime.Executor sharedCap)
    (sharedConn : LeanIn.Runtime.Conn)
    (sharedPeer : LeanIn.Task.Task (Except IO.Error Unit))
    (sharedEntries : IO.Ref Nat)
    (sharedLoop : IO.Ref (Option Nat))
    (sharedOutcome : IO.Ref (Option (String × String)))
    (sharedCloseFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let serveStep : LeanIn.Task.EAsync IO.Error Unit := do
    let loopId ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? sharedConn)
    liftIO (sharedLoop.set loopId)
    let refused ←
      try
        LeanIn.Runtime.Conn.servePinned e sharedConn (attemptBody sharedEntries)
        liftIO (sharedOutcome.set (some ("ok", "")))
        pure false
      catch err =>
        liftIO (sharedOutcome.set (some (errorKind err, errorText err)))
        pure true
    if refused then
      -- The connection is owned by `sharedExec`'s loop, so its close runs on that loop's owner lane: an
      -- awaited close from an `e` carrier would register on a loop whose carrier the `e`-side pushes never
      -- wake, and the peer would wait for an end of stream that never arrives.
      runOnLane sharedExec 0 (closeRefused sharedConn sharedCloseFailure)
  let served ← liftIO (LeanIn.Runtime.spawnShared e serveStep)
  let _ ← LeanIn.Task.Async.await served
  -- The refused connection is closed by the subcase, so the peer reaches an end of stream; a close the loop
  -- refused is already recorded and would strand this wait, so it is not awaited.
  match ← liftIO sharedCloseFailure.get with
  | some _ => pure ()
  | none =>
      let _ ← LeanIn.Task.Async.await sharedPeer
      pure ()

/-- PA2: the attempt runs on worker `1` of the accepting executor, and the selector then runs the general
shared-root subcase, so one selection reports both refusals a foreign step can meet. -/
private def pa2Program {cap sharedCap : Nat} (e : LeanIn.Runtime.Executor cap)
    (sharedExec : LeanIn.Runtime.Executor sharedCap)
    (controlEntries attemptEntries : IO.Ref Nat) (controlReceived : IO.Ref (Option ByteArray))
    (controlClient attemptClient : IO.Ref ClientObs)
    (controlLoop attemptLoop : IO.Ref (Option Nat))
    (attemptOutcome : IO.Ref (Option (String × String)))
    (attemptCloseFailure : IO.Ref (Option String))
    (sharedConn : LeanIn.Runtime.Conn)
    (sharedPeer : LeanIn.Task.Task (Except IO.Error Unit))
    (sharedEntries : IO.Ref Nat)
    (sharedLoop : IO.Ref (Option Nat)) (sharedOutcome : IO.Ref (Option (String × String)))
    (sharedCloseFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  attemptProgram e e 1 controlEntries attemptEntries controlReceived controlClient attemptClient
    controlLoop attemptLoop attemptOutcome attemptCloseFailure
  sharedServeProgram e sharedExec sharedConn sharedPeer sharedEntries sharedLoop sharedOutcome sharedCloseFailure

/-- PA3: the attempt runs on worker `0` of a distinct executor, and names the accepting executor, so the
executor token is what refuses it. -/
private def pa3Program {cap : Nat} (e foreign : LeanIn.Runtime.Executor cap)
    (controlEntries attemptEntries : IO.Ref Nat) (controlReceived : IO.Ref (Option ByteArray))
    (controlClient attemptClient : IO.Ref ClientObs)
    (controlLoop attemptLoop : IO.Ref (Option Nat))
    (attemptOutcome : IO.Ref (Option (String × String)))
    (attemptCloseFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit :=
  attemptProgram e foreign 0 controlEntries attemptEntries controlReceived controlClient attemptClient
    controlLoop attemptLoop attemptOutcome attemptCloseFailure

/-- PA4: the same connection is offered to `Conn.servePinned` twice. -/
private def pa4Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (entries : IO.Ref Nat) (received : IO.Ref (Option ByteArray)) (clientObs : IO.Ref ClientObs)
    (acceptedLoop : IO.Ref (Option Nat))
    (first second : IO.Ref (Option (String × String)))
    (serveCloseFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
  let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
  let client ← liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks addr controlRequest clientObs))
  let c ← LeanIn.Runtime.Listener.accept l hooks
  let loopId ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? c)
  liftIO (acceptedLoop.set loopId)
  let firstOk ←
    try
      LeanIn.Runtime.Conn.servePinned e c (controlBody entries received controlReply)
      liftIO (first.set (some ("ok", "")))
      pure true
    catch err =>
      liftIO (first.set (some (errorKind err, errorText err)))
      pure false
  liftIO (LeanIn.Runtime.Listener.close l)
  if firstOk then
    -- The second publication is refused by the connection's delivery route, and that refusal is raised as an
    -- `IO` exception rather than through the wrapper's typed channel; running the call on the accepting lane
    -- through `runOnLane` is what lets the scenario observe it as the typed `userError` it is, instead of
    -- letting it escape the carrier thread.
    let _ ←
      try
        runOnLane e 0 do
          LeanIn.Runtime.Conn.servePinned e c (controlBody entries received controlReply)
        liftIO (second.set (some ("ok", "")))
      catch err =>
        liftIO (second.set (some (errorKind err, errorText err)))
    let _ ← LeanIn.Task.Async.await client
    pure ()
  else
    closeRefused c serveCloseFailure
    match ← liftIO serveCloseFailure.get with
    | some _ => pure ()
    | none =>
        let _ ← LeanIn.Task.Async.await client
        pure ()

/-- PA5: an ordinary control connection, then a connection accepted from the public low-level group-listener
surface. -/
private def pa5Program {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (controlEntries groupEntries : IO.Ref Nat) (controlReceived : IO.Ref (Option ByteArray))
    (controlClient groupClient : IO.Ref ClientObs)
    (controlLoop groupLoop : IO.Ref (Option Nat)) (groupPinned : IO.Ref (Option Bool))
    (groupOutcome : IO.Ref (Option (String × String)))
    (groupCloseFailure : IO.Ref (Option String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  -- An ordinary listener and a group listener cannot share a shim context, so the control listener is bound on
  -- this root's own carrier (worker 0) and the group listener on worker 1's. The group listener is bound, armed
  -- and accepted on its own carrier; its refusal is the construction-time pinned marker, which the wrapper
  -- checks before any owner comparison, so which carrier the accept completion lands on cannot change it.
  let l ← liftIO (LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0))
  let addr ← liftIO (LeanIn.Runtime.Listener.sockName l)
  let groupListener ← liftIO (IO.mkRef (none : Option LeanIn.Runtime.Listener))
  let groupAddr ← liftIO (IO.mkRef (none : Option Std.Net.SocketAddress))
  runOnLane e 1 do
    let gl ← liftIO (LeanIn.Runtime.startGroupListener (LeanIn.Runtime.loopback 0) true 1)
    match ← liftIO (LeanIn.Runtime.Listener.routeOf gl) with
    | .handoff => liftIO (LeanIn.Runtime.Io.Listener.armAccept gl)
    | _ => pure ()
    let bound ← liftIO (LeanIn.Runtime.Listener.sockName gl)
    liftIO (groupListener.set (some gl))
    liftIO (groupAddr.set (some bound))
  let some gl ← liftIO groupListener.get
    | throw (IO.userError "pinAcceptTest: the PA5 group listener was not bound")
  let some groupBound ← liftIO groupAddr.get
    | throw (IO.userError "pinAcceptTest: the PA5 group listener has no bound address")
  let controlClientTask ←
    liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks addr controlRequest controlClient))
  let groupClientTask ←
    liftIO (LeanIn.Runtime.spawnShared e (clientExchange hooks groupBound ByteArray.empty groupClient))
  let c1 ← LeanIn.Runtime.Listener.accept l hooks
  let loop1 ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? c1)
  liftIO (controlLoop.set loop1)
  LeanIn.Runtime.Conn.servePinned e c1 (controlBody controlEntries controlReceived controlReply)
  runOnLane e 1 do
    let c2 ← LeanIn.Runtime.Listener.accept gl hooks
    let loop2 ← liftIO (LeanIn.Runtime.Conn.acceptedLoopId? c2)
    liftIO (groupLoop.set loop2)
    let pinned ← liftIO (LeanIn.Runtime.Conn.pinsOwner? c2)
    liftIO (groupPinned.set (some pinned))
    let refused ←
      try
        LeanIn.Runtime.Conn.servePinned e c2 (attemptBody groupEntries)
        liftIO (groupOutcome.set (some ("ok", "")))
        pure false
      catch err =>
        liftIO (groupOutcome.set (some (errorKind err, errorText err)))
        pure true
    if refused then
      closeRefused c2 groupCloseFailure
    -- The group listener is retired on its own carrier, after its connection has been refused and closed.
    liftIO (LeanIn.Runtime.Listener.close gl)
  liftIO (LeanIn.Runtime.Listener.close l)
  let _ ← LeanIn.Task.Async.await controlClientTask
  -- The same rule as the attempt: a failed cleanup close leaves the refused group peer with no EOF, so the
  -- recorded close failure stands in for that wait instead of stranding the scenario.
  match ← liftIO groupCloseFailure.get with
  | some _ => pure ()
  | none =>
      let _ ← LeanIn.Task.Async.await groupClientTask
      pure ()

/-! ## Runners -/

/-- Start `program` on worker `0`'s pinned lane, wait for its latch, and record a staging failure. -/
private def runWorker0 {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (program : LeanIn.Task.EAsync IO.Error Unit) (failure : IO.Ref (Option String)) : IO Unit := do
  let done ← Latch.new
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      program
    catch err =>
      liftIO (failure.set (some (errorKind err ++ ":" ++ errorText err)))
    liftIO done.signal
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
  done.wait

private def runPa1 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let failure ← IO.mkRef (none : Option String)
  let entries ← IO.mkRef 0
  let bodyObs ← IO.mkRef ({} : Pa1BodyObs)
  let clientObs ← IO.mkRef ({} : ClientObs)
  let acceptedLoop ← IO.mkRef (none : Option Nat)
  let serve ← IO.mkRef (none : Option (String × String))
  let serveCloseFailure ← IO.mkRef (none : Option String)
  runWorker0 e (pa1Program e entries bodyObs clientObs acceptedLoop serve serveCloseFailure) failure
  LeanIn.Runtime.Carriers.stop carriers
  LeanIn.Runtime.Carriers.join carriers
  let b ← bodyObs.get
  let cl ← clientObs.get
  let acc ← acceptedLoop.get
  let srv ← serve.get
  let fail ← failure.get
  let clientFailure := cl.failed?.getD "none"
  let failText := fail.getD "none"
  let serveCloseText := (← serveCloseFailure.get).getD "none"
  say (s!"pa|scenario=PA1|acceptedLoop={natText acc}|ownerTid={natText acc}|bodyEntry={b.entryTid}"
    ++ s!"|recvCompletion={b.recvTid}|sendCompletion={b.sendTid}"
    ++ s!"|handlerRecvHex={hexBytes b.received}|handlerRecvLen={b.received.size}"
    ++ s!"|handlerSentHex={hexBytes pa1Reply}|handlerSentLen={pa1Reply.size}"
    ++ s!"|clientSentHex={hexBytes cl.sent}|clientSentLen={cl.sent.size}"
    ++ s!"|clientRecvHex={hexBytes cl.received}|clientRecvLen={cl.received.size}"
    ++ s!"|clientEof={boolText cl.eof}|clientFailure={clientFailure}"
    ++ s!"|serve={outcomeText srv}|serveKind={kindText srv}|serveText={textText srv}"
    ++ s!"|serveCloseFailure={serveCloseText}|failure={failText}|done=1")
  return 0

private def runPa2 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  -- The shared-root subcase's listener belongs to a carrier loop of an executor that serves none of this
  -- selector's steps: a connection it accepts records a real accepting thread, while the general shared-root
  -- serve on `e` can only resume on an `e` carrier, which is never that thread, so the wrapper's accept-time
  -- proof refuses it deterministically. A default-context listener would record no accepting loop at all, and a
  -- listener on `e`'s own loop could accept the shared-root completion on the accepting carrier itself.
  let sharedExec ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let sharedCarriers ← LeanIn.Runtime.startCarriers sharedExec 1
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let failure ← IO.mkRef (none : Option String)
  let setupFailure ← IO.mkRef (none : Option String)
  let sharedConn ← IO.mkRef (none : Option LeanIn.Runtime.Conn)
  let sharedPeer ← IO.mkRef (none : Option (LeanIn.Task.Task (Except IO.Error Unit)))
  let sharedClient ← IO.mkRef ({} : ClientObs)
  -- The accept runs on the shared listener's own caller/carrier lane, with `e`'s carriers already serving the
  -- peer's connect, so the connection records that lane's accepting thread before any shared-root step exists.
  runWorker0 sharedExec (sharedSetup e sharedConn sharedPeer sharedClient) setupFailure
  let controlEntries ← IO.mkRef 0
  let attemptEntries ← IO.mkRef 0
  let controlReceived ← IO.mkRef (none : Option ByteArray)
  let controlClient ← IO.mkRef ({} : ClientObs)
  let attemptClient ← IO.mkRef ({} : ClientObs)
  let controlLoop ← IO.mkRef (none : Option Nat)
  let attemptLoop ← IO.mkRef (none : Option Nat)
  let attemptOutcome ← IO.mkRef (none : Option (String × String))
  let attemptCloseFailure ← IO.mkRef (none : Option String)
  let sharedEntries ← IO.mkRef 0
  let sharedLoop ← IO.mkRef (none : Option Nat)
  let sharedOutcome ← IO.mkRef (none : Option (String × String))
  let sharedCloseFailure ← IO.mkRef (none : Option String)
  let sharedConn? ← sharedConn.get
  let sharedPeer? ← sharedPeer.get
  match sharedConn?, sharedPeer? with
  | some sharedConn, some sharedPeer =>
      runWorker0 e
        (pa2Program e sharedExec controlEntries attemptEntries controlReceived controlClient attemptClient
          controlLoop attemptLoop attemptOutcome attemptCloseFailure sharedConn sharedPeer sharedEntries
          sharedLoop sharedOutcome sharedCloseFailure) failure
  | _, _ =>
      failure.set (some ((← setupFailure.get).getD
        "pinAcceptTest: the shared connection was not accepted"))
  LeanIn.Runtime.Carriers.stop carriers
  LeanIn.Runtime.Carriers.join carriers
  LeanIn.Runtime.Carriers.stop sharedCarriers
  LeanIn.Runtime.Carriers.join sharedCarriers
  let cl ← controlClient.get
  let al ← attemptClient.get
  let cLoop ← controlLoop.get
  let aLoop ← attemptLoop.get
  let outcome ← attemptOutcome.get
  let fail ← failure.get
  let controlCount ← controlEntries.get
  let attemptCount ← attemptEntries.get
  let controlBytes ← controlReceived.get
  let failText := fail.getD "none"
  let attemptCloseText := (← attemptCloseFailure.get).getD "none"
  let controlClientFailure := cl.failed?.getD "none"
  let attemptClientFailure := al.failed?.getD "none"
  let sl ← sharedClient.get
  let sLoop ← sharedLoop.get
  let sOutcome ← sharedOutcome.get
  let sharedCount ← sharedEntries.get
  let sharedClientFailure := sl.failed?.getD "none"
  let sharedCloseText := (← sharedCloseFailure.get).getD "none"
  say (s!"pa|scenario=PA2|controlAcceptedLoop={natText cLoop}|controlEntries={controlCount}"
    ++ s!"|controlBodyRecvHex={hexBytes (bytesOrEmpty controlBytes)}"
    ++ s!"|controlReplyHex={hexBytes controlReply}"
    ++ s!"|controlClientRecvHex={hexBytes cl.received}|controlClientEof={boolText cl.eof}"
    ++ s!"|controlClientFailure={controlClientFailure}"
    ++ s!"|attemptAcceptedLoop={natText aLoop}|attemptEntries={attemptCount}"
    ++ s!"|attemptResult={outcomeText outcome}|attemptKind={kindText outcome}|attemptText={textText outcome}"
    ++ s!"|attemptClientRecvHex={hexBytes al.received}|attemptClientRecvLen={al.received.size}"
    ++ s!"|attemptClientEof={boolText al.eof}|attemptClientFailure={attemptClientFailure}"
    ++ s!"|sharedAcceptedLoop={natText sLoop}|sharedEntries={sharedCount}"
    ++ s!"|sharedResult={outcomeText sOutcome}|sharedKind={kindText sOutcome}"
    ++ s!"|sharedText={textText sOutcome}"
    ++ s!"|sharedClientRecvHex={hexBytes sl.received}|sharedClientRecvLen={sl.received.size}"
    ++ s!"|sharedClientEof={boolText sl.eof}|sharedClientFailure={sharedClientFailure}"
    ++ s!"|sharedCloseFailure={sharedCloseText}"
    ++ s!"|attemptCloseFailure={attemptCloseText}|failure={failText}|done=1")
  return 0

private def runPa3 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let foreign ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let foreignCarriers ← LeanIn.Runtime.startCarriers foreign 1
  let failure ← IO.mkRef (none : Option String)
  let controlEntries ← IO.mkRef 0
  let attemptEntries ← IO.mkRef 0
  let controlReceived ← IO.mkRef (none : Option ByteArray)
  let controlClient ← IO.mkRef ({} : ClientObs)
  let attemptClient ← IO.mkRef ({} : ClientObs)
  let controlLoop ← IO.mkRef (none : Option Nat)
  let attemptLoop ← IO.mkRef (none : Option Nat)
  let attemptOutcome ← IO.mkRef (none : Option (String × String))
  let attemptCloseFailure ← IO.mkRef (none : Option String)
  runWorker0 e
    (pa3Program e foreign controlEntries attemptEntries controlReceived controlClient attemptClient
      controlLoop attemptLoop attemptOutcome attemptCloseFailure) failure
  LeanIn.Runtime.Carriers.stop carriers
  LeanIn.Runtime.Carriers.join carriers
  LeanIn.Runtime.Carriers.stop foreignCarriers
  LeanIn.Runtime.Carriers.join foreignCarriers
  let cl ← controlClient.get
  let al ← attemptClient.get
  let cLoop ← controlLoop.get
  let aLoop ← attemptLoop.get
  let outcome ← attemptOutcome.get
  let fail ← failure.get
  let controlCount ← controlEntries.get
  let attemptCount ← attemptEntries.get
  let controlBytes ← controlReceived.get
  let failText := fail.getD "none"
  let attemptCloseText := (← attemptCloseFailure.get).getD "none"
  let controlClientFailure := cl.failed?.getD "none"
  let attemptClientFailure := al.failed?.getD "none"
  say (s!"pa|scenario=PA3|controlAcceptedLoop={natText cLoop}|controlEntries={controlCount}"
    ++ s!"|controlBodyRecvHex={hexBytes (bytesOrEmpty controlBytes)}"
    ++ s!"|controlReplyHex={hexBytes controlReply}"
    ++ s!"|controlClientRecvHex={hexBytes cl.received}|controlClientEof={boolText cl.eof}"
    ++ s!"|controlClientFailure={controlClientFailure}"
    ++ s!"|attemptAcceptedLoop={natText aLoop}|attemptEntries={attemptCount}"
    ++ s!"|attemptResult={outcomeText outcome}|attemptKind={kindText outcome}|attemptText={textText outcome}"
    ++ s!"|attemptClientRecvHex={hexBytes al.received}|attemptClientRecvLen={al.received.size}"
    ++ s!"|attemptClientEof={boolText al.eof}|attemptClientFailure={attemptClientFailure}"
    ++ s!"|attemptCloseFailure={attemptCloseText}|failure={failText}|done=1")
  return 0

private def runPa4 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let failure ← IO.mkRef (none : Option String)
  let entries ← IO.mkRef 0
  let received ← IO.mkRef (none : Option ByteArray)
  let clientObs ← IO.mkRef ({} : ClientObs)
  let acceptedLoop ← IO.mkRef (none : Option Nat)
  let first ← IO.mkRef (none : Option (String × String))
  let second ← IO.mkRef (none : Option (String × String))
  let serveCloseFailure ← IO.mkRef (none : Option String)
  runWorker0 e (pa4Program e entries received clientObs acceptedLoop first second serveCloseFailure) failure
  LeanIn.Runtime.Carriers.stop carriers
  LeanIn.Runtime.Carriers.join carriers
  let cl ← clientObs.get
  let srv ← first.get
  let secondOutcome ← second.get
  let fail ← failure.get
  let loopId ← acceptedLoop.get
  let entryCount ← entries.get
  let receivedBytes ← received.get
  let failText := fail.getD "none"
  let serveCloseText := (← serveCloseFailure.get).getD "none"
  let clientFailure := cl.failed?.getD "none"
  say (s!"pa|scenario=PA4|acceptedLoop={natText loopId}"
    ++ s!"|bodyEntries={entryCount}|firstResult={outcomeText srv}"
    ++ s!"|firstReceivedHex={hexBytes (bytesOrEmpty receivedBytes)}"
    ++ s!"|clientRecvHex={hexBytes cl.received}|clientEof={boolText cl.eof}"
    ++ s!"|clientFailure={clientFailure}"
    ++ s!"|secondResult={outcomeText secondOutcome}|secondKind={kindText secondOutcome}"
    ++ s!"|secondText={textText secondOutcome}"
    ++ s!"|serveCloseFailure={serveCloseText}|failure={failText}|done=1")
  return 0

private def runPa5 : IO UInt32 := do
  -- Worker 1 owns the group listener, so one carrier is not enough: the control listener stays on worker 0's
  -- loop and the group listener is bound on worker 1's.
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let failure ← IO.mkRef (none : Option String)
  let controlEntries ← IO.mkRef 0
  let groupEntries ← IO.mkRef 0
  let controlReceived ← IO.mkRef (none : Option ByteArray)
  let controlClient ← IO.mkRef ({} : ClientObs)
  let groupClient ← IO.mkRef ({} : ClientObs)
  let controlLoop ← IO.mkRef (none : Option Nat)
  let groupLoop ← IO.mkRef (none : Option Nat)
  let groupPinned ← IO.mkRef (none : Option Bool)
  let groupOutcome ← IO.mkRef (none : Option (String × String))
  let groupCloseFailure ← IO.mkRef (none : Option String)
  runWorker0 e
    (pa5Program e controlEntries groupEntries controlReceived controlClient groupClient
      controlLoop groupLoop groupPinned groupOutcome groupCloseFailure) failure
  LeanIn.Runtime.Carriers.stop carriers
  LeanIn.Runtime.Carriers.join carriers
  let cc ← controlClient.get
  let gc ← groupClient.get
  let cLoop ← controlLoop.get
  let gLoop ← groupLoop.get
  let pinned ← groupPinned.get
  let outcome ← groupOutcome.get
  let fail ← failure.get
  let pinnedText : String :=
    match pinned with
    | some b => boolText b
    | none => "-"
  let controlCount ← controlEntries.get
  let groupCount ← groupEntries.get
  let failText := fail.getD "none"
  let groupCloseText := (← groupCloseFailure.get).getD "none"
  let controlClientFailure := cc.failed?.getD "none"
  let groupClientFailure := gc.failed?.getD "none"
  say (s!"pa|scenario=PA5|controlAcceptedLoop={natText cLoop}|controlEntries={controlCount}"
    ++ s!"|controlReplyHex={hexBytes controlReply}"
    ++ s!"|controlClientRecvHex={hexBytes cc.received}|controlClientEof={boolText cc.eof}"
    ++ s!"|controlClientFailure={controlClientFailure}"
    ++ s!"|groupPinned={pinnedText}|groupAcceptedLoop={natText gLoop}"
    ++ s!"|groupResult={outcomeText outcome}|groupKind={kindText outcome}|groupText={textText outcome}"
    ++ s!"|groupEntries={groupCount}"
    ++ s!"|groupClientRecvHex={hexBytes gc.received}|groupClientRecvLen={gc.received.size}"
    ++ s!"|groupClientEof={boolText gc.eof}|groupClientFailure={groupClientFailure}"
    ++ s!"|groupCloseFailure={groupCloseText}|failure={failText}|done=1")
  return 0

end PinAcceptTest

/-- `lake exe pinAcceptTest <PA1|PA2|PA3|PA4|PA5>`. -/
public def main (args : List String) : IO UInt32 :=
  match args with
  | [scenario] =>
      match scenario with
      | "PA1" => PinAcceptTest.runPa1
      | "PA2" => PinAcceptTest.runPa2
      | "PA3" => PinAcceptTest.runPa3
      | "PA4" => PinAcceptTest.runPa4
      | "PA5" => PinAcceptTest.runPa5
      | other => do
          IO.eprintln s!"pinAcceptTest: unknown scenario {other}"
          return 2
  | _ => do
      IO.eprintln "usage: pinAcceptTest <PA1|PA2|PA3|PA4|PA5>"
      return 2

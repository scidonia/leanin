module

import LeanIn
import LeanIn.Net.Tcp

/-! `lake exe tcpClient <port> <message>`: connect to `127.0.0.1:<port>`, send one message, read one reply,
and print `tcpClient|sent=<n>|received=<text>`. The test fixture runs it against a local echo server.

The additional modes are the public boundaries `tests/tcp-client-contract.sh` drives:

* `v6 <port> <message>` — the same exchange over `::1`;
* `host <host> <port> <message>` — connect by name, letting `connectHost` resolve A and AAAA;
* `refused <port>` — report which typed connect failure a refused IPv4 connect produced;
* `deadline <host> <port> <ms>` — the same report for a connect whose deadline expires;
* `stop <port>` — a parked `recv?` loses to stop without consuming, a second concurrent read is `.busy`,
  and the next read receives the bytes the fixture sends after the stop;
* `close <port>` — a parked read and a parked write both complete within the fixture's bound after `close`;
* `ps1 <port>` — the pinned transport's `recvSized?` path: a sized prefix and the retained suffix, a stop
  before payload leaves it unconsumed, and a typed deadline, plus the same choreography on the unpinned
  `Tcp.transport` as an affirmative control.
* `ps2 <port>` — the `recv?` field of `PinnedClient.connectedStream` over real pinned ends: data-first on one
  connection, then a typed `.deadline` on a silent second connection.
* `ps3 <port>` — the `recv?` field of `PinnedClient.connectedStream` stop-first: a parked read loses to stop
  without consuming, and the next call receives the payload the peer sends after the stop.
* `pinnedbody <port>` — one `Runtime.connectPinned` episode whose body runs three echo rounds on the one
  `PinnedConn` handle and reports the done arm, owner lane, round count and each round's echoed hex.
* `pinnedbodylost <port>` — the same route with one echo round followed by the peer's scripted close; the body
  returns the typed cause on the pinned channel and the record reports the lost arm and the completed round.
* `pinnedbodyrefuse <port>` — a `Runtime.connectPinned` call fired from another executor's lane is refused
  before any socket work or body run; the record reports the typed local refusal and the same run's owner-lane
  affirmative control episode.
* `pinnedbodyretry <port>` — an outer unpinned retry loop runs two episodes with one reusable body closure over
  a scripted peer: the first episode is staged-lost, the second completes, and the closure's session state shows
  survival across the redial.
* `pinnedrecvstop <port>` — four `Runtime.connectPinned` episodes exercising `PinnedConn.recv?` on the raw
  pinned route, plus a declared-type inspection of the stream dictionary's `recv?` field: the first parks in
  the receive while the peer sends its scripted payload, so the read completion wins with `some (some bytes)`;
  the second parks in the receive and the driver closes the owner executor while it is parked, so the stop wins
  with outer `none`; the third observes a graceful peer close as `some none`; the fourth observes an abortive
  peer close as a read `IO.Error` caught on the pinned error channel with `Pinned.handle`. Each arm runs on its
  own fresh executor and carrier.
* `pinnedrace2 <port>` — three `Runtime.connectPinned` episodes racing the raw pinned read
  (`PinnedConn.recv`) against a channel await with `Pinned.race2`: channel-wins with the parked loser read later
  completing and discarded, read-wins with the channel arm left parked, and a two-carrier episode whose
  channel producer runs on another carrier and settles the race exactly once.
* `phc1 <refusePort> <servePort> <a|b>` — connect through a scripted two-address resolver whose order starts with
  the refusing port (`a`) or the tagging echo port (`b`), exchange `hello`, and report which tagged address served
  it and whether it is the second scripted entry.
* `phc2 <targetPort> <budgetMs> <dnsMs>` — connect through a scripted resolver that sleeps `dnsMs` on the live
  clock before answering, and report the typed failure with the monotonic elapsed milliseconds around the connect.
-/

open LeanIn

private def modeErrorName : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def modeErrorDetail : LeanIn.Net.Error → String
  | .connect m => m
  | .dns m     => m
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io m      => m

private abbrev EA := LeanIn.Task.EAsync LeanIn.Net.Error

private def toNet {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v    => .ok v
    | .error e => .error (.io (toString e))) ctx') ctx⟩

private def ioNet {α : Type} (act : IO α) : LeanIn.Task.EAsync LeanIn.Net.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def ioErr {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def captureNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def neverStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← LeanIn.Task.Join.new
  let token ← LeanIn.Task.Cancel.new
  return ⟨cell, token⟩

/-- Resolve `signal` and then run `op` in the same step. The continuation of an awaited signal runs only after
this step returns — which is when `op` has either parked or completed — so the main computation observes a
started operation, not a merely spawned one. -/
private def signalBefore (signal : LeanIn.Task.Join Unit) (op : LeanIn.Task.Async α) :
    LeanIn.Task.Async α :=
  ⟨fun k ctx => do
    LeanIn.Task.Join.resolveFirst signal ctx.resumeShared ()
    op.step k ctx⟩

private def awaitSignal (signal : LeanIn.Task.Join Unit) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let token ← ioNet LeanIn.Task.Cancel.new
  let _ ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨signal, token⟩))
  pure ()

private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event :=
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit :=
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit :=
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def putOpt {α : Type} (m : Std.Mutex (Option α)) (v : α) : IO Unit :=
  m.atomically do set (some v)

private def takeOpt {α : Type} (m : Std.Mutex (Option α)) : IO (Option α) :=
  m.atomically get

private def actorItem {α : Type} {cap : Nat} (cancel : LeanIn.Task.Cancel)
    (e : LeanIn.Sched.Executor LeanIn.Task.Item cap) (a : LeanIn.Task.Async α)
    (done : α → LeanIn.Task.Ctx → IO Unit) : LeanIn.Task.Item :=
  LeanIn.Task.Item.ofIndexed (some cancel) (fun i => LeanIn.Runtime.fired cancel e a done i)

private def pushActor {α : Type} (e : LeanIn.Sched.Executor LeanIn.Task.Item 256)
    (worker : Nat) (a : EA α) (done : Except LeanIn.Net.Error α → IO Unit) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  e.pushPinnedRaw worker (actorItem cancel e a (fun r _ => done r))

private def loopbackResolver (port : UInt16) : LeanIn.Net.Resolver :=
  { resolve := fun _ _ => pure #[LeanIn.Net.Resolved.ofAddress (Runtime.loopback port)] }

private def failureResolver (message : String) : LeanIn.Net.Resolver :=
  { resolve := fun _ _ => throw (.failed message) }

private def emptyResolver : LeanIn.Net.Resolver :=
  { resolve := fun _ _ => pure (#[] : Array LeanIn.Net.Resolved) }

private def phcFailoverResolver (refusePort servePort : UInt16) (first : String) :
    LeanIn.Net.Resolver :=
  let a := LeanIn.Net.Resolved.ofAddress (Runtime.loopback refusePort)
  let b := LeanIn.Net.Resolved.ofAddress (Runtime.loopback servePort)
  let order := if first == "a" then #[a, b] else #[b, a]
  { resolve := fun _ _ => pure order }

private def phcDnsDelayResolver (clock : Runtime.Clock) (port : UInt16) (dnsMs : Nat) :
    LeanIn.Net.Resolver :=
  { resolve := fun _ _ => do
      let _ ← LeanIn.Task.EAsync.ofAsync (clock.sleep (Std.Time.Millisecond.Offset.ofNat dnsMs))
      pure #[LeanIn.Net.Resolved.ofAddress (Runtime.loopback port)] }

private def parkedResolver : IO LeanIn.Net.Resolver := do
  let cell ← LeanIn.Task.Join.new
  let token ← LeanIn.Task.Cancel.new
  let parked : LeanIn.Task.Task Unit := ⟨cell, token⟩
  return {
    resolve := fun _ _ => do
      let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await parked)
      pure (#[] : Array LeanIn.Net.Resolved)
  }

/-- Run one computation through `withCarrierLoop` and `runOn`, reporting a typed failure as `tcpClient|error=`. -/
private def runCarrierTyped (prog : EA Unit) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except LeanIn.Net.Error Unit ←
    Runtime.withCarrierLoop fun lp => Runtime.runOn lp e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
      IO.eprintln s!"tcpClient|error={modeErrorName err}"
      return 1

private def runTyped (prog : LeanIn.Task.EAsync LeanIn.Net.Error Unit) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except LeanIn.Net.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
      IO.eprintln s!"tcpClient|error={modeErrorName err}"
      return 1

private def ipv6Loopback (port : UInt16) : Std.Net.SocketAddress :=
  .v6 ⟨Std.Net.IPv6Addr.ofParts 0 0 0 0 0 0 0 1, port⟩

/-- Send one message and print the echo. Used by the `v6` and `host` modes after their own connect. -/
private def exchange (label : String) (c : LeanIn.Net.Tcp.Client) (message : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  toNet (LeanIn.Net.Tcp.send c message.toUTF8)
  match ← toNet (LeanIn.Net.Tcp.recv c 4096 none) with
  | some bytes =>
      ioNet (IO.println s!"tcpClient|{label}|sent={message.toUTF8.size}|received={String.fromUTF8! bytes}")
      toNet (LeanIn.Net.Tcp.close c)
  | none => throw (.io "tcpClient: EOF instead of an echo")

private def runV6 (port : UInt16) (message : String) : IO UInt32 :=
  runTyped do
    let c ← LeanIn.Net.Tcp.connectAddr (ipv6Loopback port)
    exchange "v6" c message

private def runHost (host : String) (port : UInt16) (message : String) : IO UInt32 :=
  runTyped do
    let c ← LeanIn.Net.Tcp.connectHost host port
    exchange s!"host={host}" c message

/-- Report which typed failure a connect produced, without deciding here whether it is the expected one. -/
private def reportConnect (result : Except LeanIn.Net.Error LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  match result with
  | .ok c =>
      ioNet (IO.println "tcpClient|connectError=none")
      toNet (LeanIn.Net.Tcp.close c)
  | .error err =>
      ioNet (IO.println s!"tcpClient|connectError={modeErrorName err}")

private def runRefused (port : UInt16) : IO UInt32 :=
  runTyped do
    let result ← captureNet (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port))
    reportConnect result

private def runDeadline (host : String) (port : UInt16) (ms : Nat) : IO UInt32 :=
  runTyped do
    let result ← captureNet (LeanIn.Net.Tcp.connectHost host port
      (Std.Time.Millisecond.Offset.ofNat ms))
    reportConnect result

/-- Pinned hostname connect with one owner carrier: worker 0 owns the handle and runs the echo exchange and the
owner control; an attempt fired for worker 1 refuses with the owner error without damaging the connection. -/
private def runPinnedHost (port : UInt16) (message : String) : IO UInt32 := do
  let resolver := loopbackResolver port
  let payload := message.toUTF8
  let control := "control".toUTF8
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let store ← Std.Mutex.new (none : Option LeanIn.Net.Tcp.PinnedClient)
  let sentSize ← Std.Mutex.new (none : Option Nat)
  let receivedText ← Std.Mutex.new (none : Option String)
  let connectError ← Std.Mutex.new (none : Option String)
  let connected ← Event.new
  pushActor e 0 (do
      let pc ← LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver
      let _ ← LeanIn.Net.Tcp.PinnedClient.send pc payload
      match ← LeanIn.Net.Tcp.PinnedClient.recv pc 4096 with
      | some bytes =>
          ioNet do
            putOpt store pc
            putOpt sentSize payload.size
            putOpt receivedText (String.fromUTF8! bytes)
            connected.signal
      | none => throw (.io "tcpClient: EOF instead of an echo"))
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err =>
          putOpt connectError (modeErrorName err)
          connected.signal)
  connected.wait
  if let some name ← takeOpt connectError then
    carriers.stop
    carriers.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|error={name}"
    return 1
  let foreignError ← Std.Mutex.new (none : Option String)
  let foreignDetail ← Std.Mutex.new (none : Option String)
  let foreignDone ← Event.new
  let foreignCancel ← LeanIn.Task.Cancel.new
  let foreignItem := actorItem foreignCancel e (show EA Unit from do
      match ← ioNet (takeOpt store) with
      | none => throw (.io "tcpClient: the pinned client was not published")
      | some pc =>
          match ← captureNet (LeanIn.Net.Tcp.PinnedClient.recv pc 64) with
          | .ok _ => ioNet do
              putOpt foreignError "none"
              putOpt foreignDetail "none"
              foreignDone.signal
          | .error err => ioNet do
              putOpt foreignError (modeErrorName err)
              putOpt foreignDetail (modeErrorDetail err)
              foreignDone.signal)
    (fun result _ => do
      match result with
      | .ok () => pure ()
      | .error err =>
          putOpt foreignError (modeErrorName err)
          foreignDone.signal)
  let foreignThread ← IO.asTask (foreignItem.fireWith 1)
  foreignDone.wait
  let _ ← IO.wait foreignThread
  let ownerControl ← Std.Mutex.new (none : Option String)
  let controlError ← Std.Mutex.new (none : Option String)
  let controlDone ← Event.new
  pushActor e 0 (do
      match ← ioNet (takeOpt store) with
      | none => throw (.io "tcpClient: the pinned client was not published")
      | some pc =>
          let _ ← LeanIn.Net.Tcp.PinnedClient.send pc control
          match ← LeanIn.Net.Tcp.PinnedClient.recv pc 4096 with
          | some bytes =>
              ioNet do
                putOpt ownerControl (String.fromUTF8! bytes)
                controlDone.signal
          | none => throw (.io "tcpClient: EOF instead of the control echo"))
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err =>
          putOpt controlError (modeErrorName err)
          controlDone.signal)
  controlDone.wait
  if let some name ← takeOpt controlError then
    carriers.stop
    carriers.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|error={name}"
    return 1
  let closeResult ← Std.Mutex.new (none : Option String)
  let closeDone ← Event.new
  pushActor e 0 (do
      match ← ioNet (takeOpt store) with
      | none => throw (.io "tcpClient: the pinned client was not published")
      | some pc =>
          match ← captureNet (LeanIn.Net.Tcp.PinnedClient.close pc) with
          | .ok () => ioNet do
              putOpt closeResult "ok"
              closeDone.signal
          | .error err => ioNet do
              putOpt closeResult (modeErrorName err)
              closeDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err =>
          putOpt closeResult (modeErrorName err)
          closeDone.signal)
  closeDone.wait
  carriers.stop
  carriers.join
  Runtime.Io.stop
  let sent := (← takeOpt sentSize).getD 0
  let received := (← takeOpt receivedText).getD ""
  let fErr := (← takeOpt foreignError).getD "none"
  let fDetail := (← takeOpt foreignDetail).getD "none"
  let own := (← takeOpt ownerControl).getD "none"
  let closed := (← takeOpt closeResult).getD "none"
  IO.println s!"tcpClient|pinnedhost|connect=ok|sent={sent}|received={received}|foreignError={fErr}|foreignDetail={fDetail}|ownerReceived={own}|close={closed}"
  return 0

private def runPinnedHostFail (port : UInt16) : IO UInt32 :=
  runCarrierTyped do
    let resolver := failureResolver "scripted resolution failure"
    let result ← captureNet (LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver)
    let (errName, errDetail) ← match result with
      | .ok pc =>
          let _ ← captureNet (LeanIn.Net.Tcp.PinnedClient.close pc)
          pure ("none", "none")
      | .error err => pure (modeErrorName err, modeErrorDetail err)
    let control ← LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)
    let _ ← LeanIn.Net.Tcp.PinnedClient.send control "control".toUTF8
    match ← LeanIn.Net.Tcp.PinnedClient.recv control 4096 with
    | some bytes =>
        let text := String.fromUTF8! bytes
        LeanIn.Net.Tcp.PinnedClient.close control
        ioNet (IO.println s!"tcpClient|pinnedhostfail|connectError={errName}|connectDetail={errDetail}|control=ok|received={text}")
    | none => throw (.io "tcpClient: EOF instead of the control echo")

private def runPinnedHostStall (port : UInt16) (ms : Nat) : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let resolver ← parkedResolver
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : EA Unit := do
    let result ← captureNet (LeanIn.Net.Tcp.PinnedClient.connectHostWithClock
      "pinned.test" port clock (Std.Time.Millisecond.Offset.ofNat ms) resolver)
    match result with
    | .ok pc =>
        let _ ← captureNet (LeanIn.Net.Tcp.PinnedClient.close pc)
        ioNet (IO.println "tcpClient|pinnedhoststall|connectError=none|completed=yes")
    | .error err =>
        ioNet (IO.println s!"tcpClient|pinnedhoststall|connectError={modeErrorName err}|completed=yes")
  let outcome : Except LeanIn.Net.Error Unit ← Runtime.runVirtual hc e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
      IO.eprintln s!"tcpClient|error={modeErrorName err}"
      return 1

private def runPinnedHostDeadline (port : UInt16) (ms : Nat) : IO UInt32 :=
  runCarrierTyped do
    let resolver := loopbackResolver port
    let result ← captureNet (LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port
      (Std.Time.Millisecond.Offset.ofNat ms) resolver)
    match result with
    | .ok pc =>
        let _ ← captureNet (LeanIn.Net.Tcp.PinnedClient.close pc)
        ioNet (IO.println "tcpClient|pinnedhostdeadline|connectError=none")
    | .error err =>
        ioNet (IO.println s!"tcpClient|pinnedhostdeadline|connectError={modeErrorName err}")

private def runPinnedHostEmpty (port : UInt16) : IO UInt32 :=
  runCarrierTyped do
    let resolver := emptyResolver
    let result ← captureNet (LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver)
    match result with
    | .ok pc =>
        let _ ← captureNet (LeanIn.Net.Tcp.PinnedClient.close pc)
        ioNet (IO.println "tcpClient|pinnedhostempty|connectError=none|connectDetail=none")
    | .error err =>
        ioNet (IO.println s!"tcpClient|pinnedhostempty|connectError={modeErrorName err}|connectDetail={modeErrorDetail err}")

/-- Lower-case hexadecimal of every byte, with no separators. -/
private def modeHexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Lower-case hexadecimal of every byte, with no separators. -/
private def modeHex (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (modeHexDigit (x.toNat / 16)) |>.push (modeHexDigit (x.toNat % 16)))
    ""

/-- Map the producer's typed connect failure onto the mode's `Net.Error` channel. -/
private def mapConnectPinned {α : Type} (a : LeanIn.Task.EAsync Runtime.Io.ConnectFailure α) :
    EA α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v                => .ok v
    | .error .timedOut     => .error .deadline
    | .error (.failed msg) => .error (.connect msg)
    | .error (.local msg)  => .error (.io msg)) ctx') ctx⟩

/-- The text of a typed cause as the record reports it: a `userError`'s message, else its rendering. -/
private def causeText : IO.Error → String
  | .userError message => message
  | other => toString other

/-- The constructor name of a typed connect failure, as the record reports it. -/
private def connectFailureName : Runtime.Io.ConnectFailure → String
  | .timedOut  => "timedOut"
  | .failed _  => "failed"
  | .local _   => "local"

/-- The detail of a typed connect failure, as the record reports it. -/
private def connectFailureDetail : Runtime.Io.ConnectFailure → String
  | .timedOut  => "timedOut"
  | .failed m  => m
  | .local m   => m

/-- Classify a pinned stop-raced receive outcome for the `pinnedrecvstop` record. -/
private def pinnedRecvKind : Option (Option ByteArray) → String
  | none          => "stop"
  | some none     => "eof"
  | some (some _) => "data"

/-- Run one pinned computation on owner worker 0's pinned lane and return its outcome, throwing a refused
placement on the pinned error channel. -/
private def pinnedOwnerAsync {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    Runtime.Pinned α := do
  match ← Runtime.Pinned.placeOn 0 .strict a with
  | .ok v => pure v
  | .error e => throw e

/-- Run one `IO` action on owner worker 0's pinned lane. -/
private def pinnedOwnerIO {α : Type} (act : IO α) : Runtime.Pinned α :=
  pinnedOwnerAsync (ioErr act)

/-- Resolve a join cell with the current pinned step's own route. -/
private def resolveCellE {α : Type} (cell : LeanIn.Task.Join α) (v : α) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  monadLift (LeanIn.Task.Join.resolveFirst cell push v)

/-- Await a task handle from inside a pinned computation through the shared crossing. -/
private def awaitPinnedTask {α : Type} (h : LeanIn.Task.Task α) : Runtime.Pinned α := do
  let result ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (show LeanIn.Task.EAsync IO.Error α from
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)))
  pure result

/-- Increment a pinned owner-lane continuation counter and report the new value. -/
private def bumpPinnedCount (ref : IO.Ref Nat) : Runtime.Pinned Nat :=
  pinnedOwnerIO do
    let n ← ref.get
    let next := n + 1
    ref.set next
    pure next

/-- Send a value on a channel from inside a pinned computation, parking on the channel's own wait if needed. -/
private def pinnedChannelSend {α : Type} (c : LeanIn.Task.Sync.Channel α) (v : α) :
    Runtime.Pinned LeanIn.Task.Sync.SendResult := do
  let result ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (show LeanIn.Task.EAsync IO.Error LeanIn.Task.Sync.SendResult from
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Sync.Channel.send c v)))
  pure result

/-- Receive a value from a channel from inside a pinned computation, parking on the channel's own wait. -/
private def pinnedChannelRecv {α : Type} (c : LeanIn.Task.Sync.Channel α) :
    Runtime.Pinned (LeanIn.Task.Sync.RecvResult α) := do
  let result ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (show LeanIn.Task.EAsync IO.Error (LeanIn.Task.Sync.RecvResult α) from
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Sync.Channel.recv c)))
  pure result

/-- The read arm's completion observer for a race episode: the arm itself is the raw `PinnedConn.recv`; after it
settles (whether with data, end of stream or an error), the loser cell records its outcome and the arm returns
the original outcome or rethrows the original error. -/
private def race2ReadArm (pc : Runtime.PinnedConn)
    (loserCell : LeanIn.Task.Join (Except IO.Error (Option ByteArray))) :
    Runtime.Pinned (Option ByteArray) := do
  let outcome ← Runtime.Pinned.handle
      (show Runtime.Pinned (Option ByteArray) from Runtime.PinnedConn.recv pc 4096)
      (fun e => do
        let _ ← pinnedOwnerAsync (resolveCellE loserCell (.error e))
        throw e)
  let _ ← pinnedOwnerAsync (resolveCellE loserCell (.ok outcome))
  pure outcome

/-- Send one unit on the gate channel from a pinned child. -/
private def race2GateSignaller (gate : LeanIn.Task.Sync.Channel Unit) : Runtime.Pinned Unit := do
  match ← pinnedChannelSend gate () with
  | .sent => pure ()
  | .full => throw (.userError "pinnedrace2: the gate channel was full before the signal")
  | .closed => throw (.userError "pinnedrace2: the gate channel was closed before the signal")

/-- Channel arm: spawn a signaller child before parking on the value channel. The child's first step can run
only after the arm's own step has parked on `values`, so the signaller's gate send is ordered after the arm is
parked on the channel's receive. -/
private def race2GatedChannelArm (gate : LeanIn.Task.Sync.Channel Unit)
    (values : LeanIn.Task.Sync.Channel String) : Runtime.Pinned String := do
  let _ ← Runtime.Pinned.spawn (race2GateSignaller gate)
  match ← pinnedChannelRecv values with
  | .value v => pure v
  | .empty => throw (.userError "pinnedrace2: the channel receive returned empty")
  | .closed => throw (.userError "pinnedrace2: the channel closed before delivering a value")

/-- A channel producer actor: record its carrier thread id, wait on the gate channel (parking on its recv), and
send the fixed value on the value channel. -/
private def race2Producer (gate : LeanIn.Task.Sync.Channel Unit)
    (values : LeanIn.Task.Sync.Channel String) (value : String)
    (tidCell : Std.Mutex (Option Nat)) : EA Unit := do
  let tid ← ioNet IO.getTID
  ioNet (putOpt tidCell tid.toNat)
  match ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Sync.Channel.recv gate) with
  | .value () => pure ()
  | .empty => throw (.io "pinnedrace2: the producer's gate receive returned empty")
  | .closed => throw (.io "pinnedrace2: the producer's gate channel closed before the signal")
  match ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Sync.Channel.send values value) with
  | .sent => pure ()
  | .full => throw (.io "pinnedrace2: the producer's channel send reported full")
  | .closed => throw (.io "pinnedrace2: the producer's channel send reported closed")

/-- The carrier worker index that owns `tid`, when a started carrier recorded it. -/
private def race2WorkerOf (carriers : LeanIn.Runtime.Carriers 256) (tid : Nat) :
    IO (Option Nat) := do
  let observations ← carriers.loopObservations
  pure ((observations.find? (fun o => o.ownerTid == some tid)).map (fun o => o.workerIndex))

/-- The fixed payloads the `pinnedrace2` mode pairs with its fixture. -/
private def race2ChanValue : String := "race2-chan"
private def race2ChanLate : String := "race2-late"
private def race2ReadValue : String := "race2-read"
private def race2CrossValue : String := "race2-cross"
private def race2CrossLate : String := "race2-cross-late"

/-- What one `pinnedrace2` episode's body verified before returning. -/
private structure Race2BodyResult where
  winner : String
  value : String
  loser : String
  continuations : Nat

/-- Keep a connect-and-run producer's failure on its own typed `ConnectFailure` channel instead of mapping it. -/
private def captureConnectPinned {α : Type}
    (a : LeanIn.Task.EAsync Runtime.Io.ConnectFailure α) :
    EA (Except Runtime.Io.ConnectFailure α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- PB1: one `Runtime.connectPinned` episode on worker 0's pinned lane. The body performs three sequential echo
rounds (`pb1-round1`, `pb1-round2`, `pb1-round3`) on the one `PinnedConn` handle; each round places a handler
dispatch on worker 0's pinned lane and resumes on the owner lane, and each read parks and resumes. The record
binds the done arm, the recorded invoke lane, the round count, and the exact echoed bytes per round. -/
private def runPinnedBody (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let outcomeCell ← Std.Mutex.new (none : Option String)
  let repliesCell ← Std.Mutex.new (none : Option (Array ByteArray))
  let causeCell ← Std.Mutex.new (none : Option String)
  let modeError ← Std.Mutex.new (none : Option String)
  let doneEvent ← Event.new
  let payloads : Array ByteArray :=
    #["pb1-round1".toUTF8, "pb1-round2".toUTF8, "pb1-round3".toUTF8]
  pushActor e 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Array ByteArray) e
        (Runtime.loopback port) 5000
        (fun pc => do
          let mut replies : Array ByteArray := #[]
          for payload in payloads do
            match ← Runtime.Pinned.placeOn 0 .strict
                (show LeanIn.Task.EAsync IO.Error String from pure (modeHex payload)) with
            | .ok expectedHex =>
                unless expectedHex == modeHex payload do
                  throw (.userError "pinnedbody: the worker-0 handler computed the wrong payload hex")
            | .error err => throw err
            Runtime.PinnedConn.send pc payload
            match ← Runtime.PinnedConn.recv pc 4096 with
            | some bytes =>
                unless bytes == payload do
                  throw (.userError "pinnedbody: the echoed bytes did not match the round payload")
                replies := replies.push bytes
            | none =>
                throw (.userError "pinnedbody: the read reached end of stream before three rounds completed")
          pure (.ok replies)))
      match result with
      | .done replies => ioNet do
          putOpt outcomeCell "done"
          putOpt repliesCell replies
          doneEvent.signal
      | .lost cause => ioNet do
          putOpt outcomeCell "lost"
          putOpt causeCell (causeText cause)
          doneEvent.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt modeError (modeErrorName err)
      doneEvent.signal)
  doneEvent.wait
  carriers.stop
  carriers.join
  Runtime.Io.stop
  if let some name ← takeOpt modeError then
    IO.eprintln s!"tcpClient|error={name}"
    return 1
  match (← takeOpt outcomeCell).getD "missing" with
  | "done" =>
      let replies := (← takeOpt repliesCell).getD #[]
      match replies.toList with
      | [r1, r2, r3] =>
          IO.println s!"tcpClient|pinnedbody|outcome=done|ownerWorker=0|rounds=3|received1Hex={modeHex r1}|received2Hex={modeHex r2}|received3Hex={modeHex r3}"
          return 0
      | _ =>
          IO.eprintln s!"tcpClient|pinnedbody|failure=expected 3 echo rounds, received {replies.size}"
          return 1
  | "lost" =>
      let cause := (← takeOpt causeCell).getD ""
      IO.eprintln s!"tcpClient|pinnedbody|failure={cause}"
      return 1
  | other =>
      IO.eprintln s!"tcpClient|pinnedbody|failure=unexpected outcome {other}"
      return 1

/-- PB2: one `Runtime.connectPinned` episode on worker 0's pinned lane with a peer that closes after one echo
round (`pb2-round1`). Round 1 sends and verifies the echo; round 2's read observes the clean end of stream and
the body returns the exact typed cause on the pinned channel. Any other path reports `failure=<detail>`. -/
private def runPinnedBodyLost (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let outcomeCell ← Std.Mutex.new (none : Option String)
  let roundsCell ← Std.Mutex.new (none : Option Nat)
  let receivedCell ← Std.Mutex.new (none : Option ByteArray)
  let causeCell ← Std.Mutex.new (none : Option String)
  let modeError ← Std.Mutex.new (none : Option String)
  let doneEvent ← Event.new
  let payload : ByteArray := "pb2-round1".toUTF8
  let stagedCause := "pinnedbodylost: the round-2 read observed the peer's staged close after round 1"
  pushActor e 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Unit) e
        (Runtime.loopback port) 5000
        (fun pc => do
          Runtime.PinnedConn.send pc payload
          match ← Runtime.PinnedConn.recv pc 4096 with
          | none =>
              throw (.userError "pinnedbodylost: the round-1 read observed end of stream")
          | some bytes =>
              unless bytes == payload do
                throw (.userError "pinnedbodylost: the round-1 echo did not match the sent payload")
              match ← Runtime.Pinned.placeOn 0 .strict
                  (show LeanIn.Task.EAsync IO.Error Unit from
                    LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO do
                      putOpt receivedCell bytes
                      putOpt roundsCell 1)) with
              | .ok () => pure ()
              | .error err => throw err
              match ← Runtime.PinnedConn.recv pc 4096 with
              | some _ =>
                  throw (.userError "pinnedbodylost: the round-2 read received bytes instead of the staged close")
              | none =>
                  return (.error (.userError stagedCause))))
      match result with
      | .done () => ioNet do
          putOpt outcomeCell "done"
          doneEvent.signal
      | .lost cause => ioNet do
          putOpt outcomeCell "lost"
          putOpt causeCell (causeText cause)
          doneEvent.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt modeError (modeErrorName err)
      doneEvent.signal)
  doneEvent.wait
  carriers.stop
  carriers.join
  Runtime.Io.stop
  if let some name ← takeOpt modeError then
    IO.eprintln s!"tcpClient|error={name}"
    return 1
  match (← takeOpt outcomeCell).getD "missing" with
  | "lost" =>
      let cause := (← takeOpt causeCell).getD ""
      let rounds := (← takeOpt roundsCell).getD 0
      match (← takeOpt receivedCell) with
      | some bytes =>
          if cause == stagedCause && rounds == 1 then
            IO.println s!"tcpClient|pinnedbodylost|outcome=lost|ownerWorker=0|rounds={rounds}|received1Hex={modeHex bytes}|cause={cause}"
            return 0
          else
            IO.eprintln s!"tcpClient|pinnedbodylost|failure=cause or round count did not match the staged close"
            return 1
      | none =>
          IO.eprintln s!"tcpClient|pinnedbodylost|failure=round 1 echo was not recorded"
          return 1
  | other =>
      IO.eprintln s!"tcpClient|pinnedbodylost|failure=unexpected outcome {other}"
      return 1

/-- PB3: a foreign firing identity is refused before any socket work or body run, with the same run's
owner-lane affirmative control. The refusal and the control target executor `e`; the refused call fires on a
second executor's worker-0 lane, so its firing identity names a different executor than `e`'s and
`Runtime.connectPinned` refuses with the typed local connect failure. The refused call's body increments a
counter it would leave at 1 if it ran; the control then dials `e` on its own worker-0 lane and completes one
echo episode. The peer's accepted-connection count is the fixture's observation: zero for the refused call and
one for the control. -/
private def runPinnedBodyRefuse (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let foreignE ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let foreignCarriers ← Runtime.startCarriers foreignE 1
  let refusalTypeCell ← Std.Mutex.new (none : Option String)
  let refusalDetailCell ← Std.Mutex.new (none : Option String)
  let refusalErrorCell ← Std.Mutex.new (none : Option String)
  let controlEchoCell ← Std.Mutex.new (none : Option String)
  let modeError ← Std.Mutex.new (none : Option String)
  let refusedBodyRuns ← IO.mkRef (0 : Nat)
  let refusedDone ← Event.new
  let controlDone ← Event.new
  let refusedBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun _ => do
    match ← Runtime.Pinned.placeOn 0 .strict
        (show LeanIn.Task.EAsync IO.Error Unit from ioErr do
          let n ← refusedBodyRuns.get
          refusedBodyRuns.set (n + 1)) with
    | .ok () => pure (.ok ())
    | .error err => throw err
  pushActor foreignE 0 (do
      let result ← captureConnectPinned (Runtime.connectPinned (α := Unit) e
        (Runtime.loopback port) 5000 refusedBody)
      match result with
      | .error err => ioNet do
          putOpt refusalTypeCell (connectFailureName err)
          putOpt refusalDetailCell (connectFailureDetail err)
          refusedDone.signal
      | .ok (.done ()) => ioNet do
          putOpt refusalErrorCell "the foreign connectPinned unexpectedly completed an episode"
          refusedDone.signal
      | .ok (.lost cause) => ioNet do
          putOpt refusalErrorCell
            s!"the foreign connectPinned unexpectedly ran its body and reported lost: {causeText cause}"
          refusedDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err =>
          putOpt modeError (modeErrorName err)
          refusedDone.signal)
  refusedDone.wait
  if let some msg ← takeOpt refusalErrorCell then
    carriers.stop
    foreignCarriers.stop
    carriers.join
    foreignCarriers.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedbodyrefuse|failure={msg}"
    return 1
  if let some name ← takeOpt modeError then
    carriers.stop
    foreignCarriers.stop
    carriers.join
    foreignCarriers.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedbodyrefuse|failure={name}"
    return 1
  let controlPayload : ByteArray := "pb-refuse-control".toUTF8
  let controlBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error ByteArray) := fun pc => do
    Runtime.PinnedConn.send pc controlPayload
    match ← Runtime.PinnedConn.recv pc 4096 with
    | none => throw (.userError "pinnedbodyrefuse: the control read observed end of stream")
    | some bytes => pure (.ok bytes)
  pushActor e 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := ByteArray) e
        (Runtime.loopback port) 5000 controlBody)
      match result with
      | .done bytes => ioNet do
          putOpt controlEchoCell (String.fromUTF8! bytes)
          controlDone.signal
      | .lost cause => ioNet do
          putOpt modeError s!"the control episode reported lost: {causeText cause}"
          controlDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err =>
          putOpt modeError (modeErrorName err)
          controlDone.signal)
  controlDone.wait
  carriers.stop
  foreignCarriers.stop
  carriers.join
  foreignCarriers.join
  Runtime.Io.stop
  if let some name ← takeOpt modeError then
    IO.eprintln s!"tcpClient|pinnedbodyrefuse|failure={name}"
    return 1
  let refusalType := (← takeOpt refusalTypeCell).getD "missing"
  let refusalDetail := (← takeOpt refusalDetailCell).getD "missing"
  let controlEcho := (← takeOpt controlEchoCell).getD "missing"
  let bodyRuns ← refusedBodyRuns.get
  if bodyRuns != 0 then
    IO.eprintln s!"tcpClient|pinnedbodyrefuse|failure=the refused body ran {bodyRuns} time(s)"
    return 1
  IO.println s!"tcpClient|pinnedbodyrefuse|outcome=refused|refusalType={refusalType}|refusalDetail={refusalDetail}|bodyRuns={bodyRuns}|control=done|controlEcho={controlEcho}|controlEchoHex={modeHex controlEcho.toUTF8}"
  return 0

/-- PRS: the four outcomes of the stop-raced receive on the raw `PinnedConn` route over four
`Runtime.connectPinned` episodes, each on its own fresh executor and carrier, preceded by a declared-type
inspection of `PinnedConn.stream`'s `recv?` field. Episode 1 (`pinnedrecv-data\n`) parks in `recv?` while the
peer sends its scripted payload; the read completes first and the body returns `some (some bytes)`. Episode 2
(`pinnedrecv-stop\n`) spawns a child before entering `recv?`, so the child's signal runs only after the receive
step has registered its close settlement, submitted the read and parked; the driver then closes the owner
executor while the read is parked, and the stop wins with outer `none`. Episode 3 (`pinnedrecv-eos\n`) parks
in `recv?` while the peer closes gracefully, so the read completes with `some none`. Episode 4
(`pinnedrecv-err\n`) parks in `recv?` while the peer closes abortively, and the body catches the read's
`IO.Error` with `Pinned.handle` and returns its detail; the body's `done` arm proves the catch completed it.
The record binds the stream field inspection, all four exit arms and receive classes, the payload hex, the stop
arm's arming observation, and the caught error detail. -/
private def runPinnedRecvStop (port : UInt16) : IO UInt32 := do
  -- Declared-type inspection of the stream dictionary's additive stop-raced field, before any episode.
  let streamRecv? :
      Option (Runtime.PinnedConn → UInt64 → Runtime.Pinned (Option (Option ByteArray))) :=
    (Runtime.PinnedConn.stream : Runtime.PinnedStream Runtime.PinnedConn).recv?
  let streamRecvSome := match streamRecv? with
    | some _ => "yes"
    | none   => "no"
  -- Episode 1: read completion first.
  let dataOutcomeCell ← Std.Mutex.new (none : Option String)
  let dataRecvCell ← Std.Mutex.new (none : Option (Option (Option ByteArray)))
  let dataCauseCell ← Std.Mutex.new (none : Option String)
  let dataModeError ← Std.Mutex.new (none : Option String)
  let dataDone ← Event.new
  let eData ← Sched.Executor.new LeanIn.Task.Item 256 2
  let cData ← Runtime.startCarriers eData 1
  pushActor eData 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Option (Option ByteArray)) eData
        (Runtime.loopback port) 5000
        (fun pc => do
          Runtime.PinnedConn.send pc "pinnedrecv-data\n".toUTF8
          let received ← Runtime.PinnedConn.recv? pc 4096
          pure (.ok received)))
      match result with
      | .done received => ioNet do
          putOpt dataOutcomeCell "done"
          putOpt dataRecvCell received
          dataDone.signal
      | .lost cause => ioNet do
          putOpt dataOutcomeCell "lost"
          putOpt dataCauseCell (causeText cause)
          dataDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt dataModeError (modeErrorName err)
      dataDone.signal)
  dataDone.wait
  cData.stop
  cData.join
  -- Episode 2: owner executor close while the receive is parked.
  let stopOutcomeCell ← Std.Mutex.new (none : Option String)
  let stopRecvCell ← Std.Mutex.new (none : Option (Option (Option ByteArray)))
  let stopCauseCell ← Std.Mutex.new (none : Option String)
  let stopModeError ← Std.Mutex.new (none : Option String)
  let stopArmed ← Event.new
  let stopDone ← Event.new
  let eStop ← Sched.Executor.new LeanIn.Task.Item 256 2
  let cStop ← Runtime.startCarriers eStop 1
  pushActor eStop 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Option (Option ByteArray)) eStop
        (Runtime.loopback port) 5000
        (fun pc => do
          Runtime.PinnedConn.send pc "pinnedrecv-stop\n".toUTF8
          -- The child's first step is queued before `recv?` runs and can be taken only after this step has
          -- registered the close settlement, submitted the read and parked, so its signal arms the driver's
          -- executor stop strictly after the read is armed.
          let _trigger ← Runtime.Pinned.spawn (do
            match ← Runtime.Pinned.placeOn 0 .strict
                (show LeanIn.Task.EAsync IO.Error Unit from ioErr do
                  stopArmed.signal) with
            | .ok () => pure ()
            | .error _ => pure ())
          let received ← Runtime.PinnedConn.recv? pc 4096
          pure (.ok received)))
      match result with
      | .done received => ioNet do
          putOpt stopOutcomeCell "done"
          putOpt stopRecvCell received
          stopDone.signal
      | .lost cause => ioNet do
          putOpt stopOutcomeCell "lost"
          putOpt stopCauseCell (causeText cause)
          stopDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt stopModeError (modeErrorName err)
      stopDone.signal)
  stopArmed.wait
  eStop.stop
  stopDone.wait
  cStop.join
  -- Episode 3: clean end of stream from a graceful peer close.
  let eosOutcomeCell ← Std.Mutex.new (none : Option String)
  let eosRecvCell ← Std.Mutex.new (none : Option (Option (Option ByteArray)))
  let eosCauseCell ← Std.Mutex.new (none : Option String)
  let eosModeError ← Std.Mutex.new (none : Option String)
  let eosDone ← Event.new
  let eEos ← Sched.Executor.new LeanIn.Task.Item 256 2
  let cEos ← Runtime.startCarriers eEos 1
  pushActor eEos 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Option (Option ByteArray)) eEos
        (Runtime.loopback port) 5000
        (fun pc => do
          Runtime.PinnedConn.send pc "pinnedrecv-eos\n".toUTF8
          let received ← Runtime.PinnedConn.recv? pc 4096
          pure (.ok received)))
      match result with
      | .done received => ioNet do
          putOpt eosOutcomeCell "done"
          putOpt eosRecvCell received
          eosDone.signal
      | .lost cause => ioNet do
          putOpt eosOutcomeCell "lost"
          putOpt eosCauseCell (causeText cause)
          eosDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt eosModeError (modeErrorName err)
      eosDone.signal)
  eosDone.wait
  cEos.stop
  cEos.join
  -- Episode 4: read failure on the pinned error channel, caught by the body with Pinned.handle.
  let errOutcomeCell ← Std.Mutex.new (none : Option String)
  let errDetailCell ← Std.Mutex.new (none : Option String)
  let errCauseCell ← Std.Mutex.new (none : Option String)
  let errModeError ← Std.Mutex.new (none : Option String)
  let errDone ← Event.new
  let eErr ← Sched.Executor.new LeanIn.Task.Item 256 2
  let cErr ← Runtime.startCarriers eErr 1
  pushActor eErr 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := String) eErr
        (Runtime.loopback port) 5000
        (fun pc => do
          Runtime.PinnedConn.send pc "pinnedrecv-err\n".toUTF8
          match ← Runtime.Pinned.handle
              (show Runtime.Pinned (Except IO.Error (Option (Option ByteArray))) from do
                let received ← Runtime.PinnedConn.recv? pc 4096
                pure (.ok received))
              (fun e => pure (.error e)) with
          | .error e => pure (.ok (causeText e))
          | .ok received =>
              throw (.userError
                s!"pinnedrecvstop: the error-episode receive completed with {pinnedRecvKind received} instead of failing")))
      match result with
      | .done detail => ioNet do
          putOpt errOutcomeCell "done"
          putOpt errDetailCell detail
          errDone.signal
      | .lost cause => ioNet do
          putOpt errOutcomeCell "lost"
          putOpt errCauseCell (causeText cause)
          errDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt errModeError (modeErrorName err)
      errDone.signal)
  errDone.wait
  cErr.stop
  cErr.join
  Runtime.Io.stop
  if let some name ← takeOpt dataModeError then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=data episode transport error {name}"
    return 1
  if let some name ← takeOpt stopModeError then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=stop episode transport error {name}"
    return 1
  let dataOutcome := (← takeOpt dataOutcomeCell).getD "missing"
  let stopOutcome := (← takeOpt stopOutcomeCell).getD "missing"
  let dataRecv := (← takeOpt dataRecvCell).getD (none : Option (Option ByteArray))
  let stopRecv := (← takeOpt stopRecvCell).getD (none : Option (Option ByteArray))
  let dataKind := pinnedRecvKind dataRecv
  let stopKind := pinnedRecvKind stopRecv
  let dataHex := match dataRecv with
    | some (some bytes) => modeHex bytes
    | _ => ""
  let dataCause := (← takeOpt dataCauseCell).getD ""
  let stopCause := (← takeOpt stopCauseCell).getD ""
  if dataOutcome != "done" || dataKind != "data" then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=data episode outcome={dataOutcome}|kind={dataKind}|cause={dataCause}"
    return 1
  if stopOutcome != "done" || stopKind != "stop" then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=stop episode outcome={stopOutcome}|kind={stopKind}|cause={stopCause}"
    return 1
  if let some name ← takeOpt eosModeError then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=eos episode transport error {name}"
    return 1
  if let some name ← takeOpt errModeError then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=error episode transport error {name}"
    return 1
  let eosOutcome := (← takeOpt eosOutcomeCell).getD "missing"
  let errOutcome := (← takeOpt errOutcomeCell).getD "missing"
  let eosRecv := (← takeOpt eosRecvCell).getD (none : Option (Option ByteArray))
  let eosKind := pinnedRecvKind eosRecv
  let eosCause := (← takeOpt eosCauseCell).getD ""
  let errDetailStored ← takeOpt errDetailCell
  let errCauseStored ← takeOpt errCauseCell
  let errDetail := match errDetailStored with
    | some detail => detail
    | none => errCauseStored.getD ""
  let errCaught := if errOutcome == "done" then "yes" else "no"
  if eosOutcome != "done" || eosKind != "eof" then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=eos episode outcome={eosOutcome}|kind={eosKind}|cause={eosCause}"
    return 1
  if errOutcome != "done" || errCaught != "yes" || errDetail.isEmpty then
    IO.eprintln s!"tcpClient|pinnedrecvstop|failure=error episode outcome={errOutcome}|caught={errCaught}|detail={errDetail}"
    return 1
  IO.println s!"tcpClient|pinnedrecvstop|streamRecvSome={streamRecvSome}|dataOutcome=done|dataRecv=data|dataHex={dataHex}|stopOutcome=done|stopRecv=stop|stopArmed=yes|eosOutcome=done|eosRecv=eof|errOutcome=done|errCaught=yes|errDetail={errDetail}|ownerWorker=0"
  return 0

/-- `pinnedrace2`: three `Runtime.connectPinned` episodes exercising `Pinned.race2` between the connection's
next read (`PinnedConn.recv`) and a channel await over three fixed fixtures:
1. `pinnedrace2-chan\n` — the peer is silent while a channel value arrives from a producer parked on the gate
   channel; the signaller child runs only after the channel arm has parked on its receive, so the race settles
   `.inr` while the read arm stays parked. The body then sends `pinnedrace2-chan-late\n`, the peer sends
   `race2-late`, and the body awaits the read arm's own completion observer: its bytes are consumed by the
   already-settled race's losing arm and discarded, and the continuation counter stays at one.
2. `pinnedrace2-read\n` — the peer sends `race2-read`; the race settles `.inl` with the read's bytes and the
   empty channel arm stays parked (its completion marker stays false). No channel producer runs.
3. `pinnedrace2-cross\n` — a two-carrier executor whose owner is worker 0, with the channel producer pushed to
   worker 1 through the gate channel and value channel; the wake crosses carriers, the race settles `.inr`, the
   loser read completes on the late `pinnedrace2-cross-late\n` and is discarded, and the continuation counter
   remains one (exactly-once across carriers).
The record binds ownerWorker, each episode's done arm, winner and value, the loser observations and the
continuation counts, plus the producer's measured worker and the `crossed` relation for episode 3. -/
private def runPinnedRace2 (port : UInt16) : IO UInt32 := do
  -- Episode 1: channel wins, then the parked loser read completes and is discarded.
  let eChan ← Sched.Executor.new LeanIn.Task.Item 256 2
  let cChan ← Runtime.startCarriers eChan 1
  let gate1 ← LeanIn.Task.Sync.Channel.new Unit 1
  let values1 ← LeanIn.Task.Sync.Channel.new String 1
  let producerTid1 ← Std.Mutex.new (none : Option Nat)
  let producerOutcome1 ← Std.Mutex.new (none : Option String)
  let producerDone1 ← Event.new
  pushActor eChan 0 (race2Producer gate1 values1 race2ChanValue producerTid1)
    (fun result => do
      match result with
      | .ok () => putOpt producerOutcome1 "ok"
      | .error err => putOpt producerOutcome1 s!"error:{modeErrorName err}"
      producerDone1.signal)
  let loserCell1 ← (LeanIn.Task.Join.new :
    IO (LeanIn.Task.Join (Except IO.Error (Option ByteArray))))
  let loserToken1 ← LeanIn.Task.Cancel.new
  let loserHandle1 : LeanIn.Task.Task (Except IO.Error (Option ByteArray)) :=
    ⟨loserCell1, loserToken1⟩
  let continuations1 ← IO.mkRef (0 : Nat)
  let chanOutcomeCell ← Std.Mutex.new (none : Option String)
  let chanCauseCell ← Std.Mutex.new (none : Option String)
  let chanModeError ← Std.Mutex.new (none : Option String)
  let chanReportCell ← Std.Mutex.new (none : Option Race2BodyResult)
  let chanDone ← Event.new
  let chanBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Race2BodyResult) :=
    fun pc => do
      Runtime.PinnedConn.send pc "pinnedrace2-chan\n".toUTF8
      let readArm : Runtime.Pinned (Option ByteArray) := race2ReadArm pc loserCell1
      let channelArm : Runtime.Pinned String := race2GatedChannelArm gate1 values1
      let raceResult ← Runtime.Pinned.race2 readArm channelArm
      let conts ← bumpPinnedCount continuations1
      match raceResult with
      | .inl _ =>
          throw (.userError "pinnedrace2: the channel-win episode settled on the read arm")
      | .inr value =>
          unless value == race2ChanValue do
            throw (.userError
              s!"pinnedrace2: the channel-win episode received unexpected value {value}")
          Runtime.PinnedConn.send pc "pinnedrace2-chan-late\n".toUTF8
          let lateHex ← match ← awaitPinnedTask loserHandle1 with
            | .ok (some bytes) => pure (modeHex bytes)
            | .ok none =>
                throw (.userError "pinnedrace2: the loser read observed end of stream after the late send")
            | .error e =>
                throw (.userError s!"pinnedrace2: the loser read failed after the late send: {causeText e}")
          unless lateHex == modeHex race2ChanLate.toUTF8 do
            throw (.userError s!"pinnedrace2: the loser read observed unexpected bytes {lateHex}")
          let finalCount ← pinnedOwnerIO continuations1.get
          unless conts == 1 && finalCount == 1 do
            throw (.userError s!"pinnedrace2: the channel-win race settled {finalCount} time(s)")
          pure (.ok { winner := "inr", value := value, loser := lateHex, continuations := finalCount })
  pushActor eChan 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Race2BodyResult) eChan
        (Runtime.loopback port) 5000 chanBody)
      match result with
      | .done report => ioNet do
          putOpt chanReportCell report
          putOpt chanOutcomeCell "done"
          chanDone.signal
      | .lost cause => ioNet do
          putOpt chanOutcomeCell "lost"
          putOpt chanCauseCell (causeText cause)
          chanDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt chanModeError (modeErrorName err)
      chanDone.signal)
  chanDone.wait
  if let some name ← takeOpt chanModeError then
    cChan.stop
    cChan.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=channel-wins episode transport error {name}"
    return 1
  let chanOutcome := (← takeOpt chanOutcomeCell).getD "missing"
  if chanOutcome != "done" then
    let cause := (← takeOpt chanCauseCell).getD ""
    cChan.stop
    cChan.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=channel-wins episode outcome={chanOutcome}|cause={cause}"
    return 1
  producerDone1.wait
  cChan.stop
  cChan.join
  let chanReport := (← takeOpt chanReportCell).getD
    { winner := "missing", value := "", loser := "", continuations := 0 }
  let chanProducer := (← takeOpt producerOutcome1).getD "missing"
  if chanProducer != "ok" then
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=channel-wins producer {chanProducer}"
    return 1
  -- Episode 2: read wins while the channel arm stays parked.
  let eRead ← Sched.Executor.new LeanIn.Task.Item 256 2
  let cRead ← Runtime.startCarriers eRead 1
  let values2 ← LeanIn.Task.Sync.Channel.new String 1
  let readChannelCompleted ← IO.mkRef false
  let continuations2 ← IO.mkRef (0 : Nat)
  let readOutcomeCell ← Std.Mutex.new (none : Option String)
  let readCauseCell ← Std.Mutex.new (none : Option String)
  let readModeError ← Std.Mutex.new (none : Option String)
  let readReportCell ← Std.Mutex.new (none : Option Race2BodyResult)
  let readDone ← Event.new
  let readBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Race2BodyResult) :=
    fun pc => do
      Runtime.PinnedConn.send pc "pinnedrace2-read\n".toUTF8
      let readArm : Runtime.Pinned (Option ByteArray) := Runtime.PinnedConn.recv pc 4096
      let channelArm : Runtime.Pinned String := do
        let v ← match ← pinnedChannelRecv values2 with
          | .value v => pure v
          | .empty => throw (.userError "pinnedrace2: the read-win channel arm returned empty")
          | .closed => throw (.userError "pinnedrace2: the read-win channel arm observed a close")
        let _ ← pinnedOwnerIO (readChannelCompleted.set true)
        pure v
      let raceResult ← Runtime.Pinned.race2 readArm channelArm
      let conts ← bumpPinnedCount continuations2
      match raceResult with
      | .inr v =>
          throw (.userError
            s!"pinnedrace2: the read-win episode settled on the channel arm with value {v}")
      | .inl none =>
          throw (.userError "pinnedrace2: the read-win episode's read observed end of stream")
      | .inl (some bytes) =>
          let readHex := modeHex bytes
          unless readHex == modeHex race2ReadValue.toUTF8 do
            throw (.userError s!"pinnedrace2: the read-win episode received unexpected bytes {readHex}")
          let channelCompleted ← pinnedOwnerIO readChannelCompleted.get
          if channelCompleted then
            throw (.userError "pinnedrace2: the read-win episode's channel arm completed instead of parking")
          unless conts == 1 do
            throw (.userError s!"pinnedrace2: the read-win race settled {conts} time(s)")
          pure (.ok { winner := "inl", value := readHex, loser := "parked", continuations := conts })
  pushActor eRead 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Race2BodyResult) eRead
        (Runtime.loopback port) 5000 readBody)
      match result with
      | .done report => ioNet do
          putOpt readReportCell report
          putOpt readOutcomeCell "done"
          readDone.signal
      | .lost cause => ioNet do
          putOpt readOutcomeCell "lost"
          putOpt readCauseCell (causeText cause)
          readDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt readModeError (modeErrorName err)
      readDone.signal)
  readDone.wait
  cRead.stop
  cRead.join
  if let some name ← takeOpt readModeError then
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=read-wins episode transport error {name}"
    return 1
  let readOutcome := (← takeOpt readOutcomeCell).getD "missing"
  if readOutcome != "done" then
    let cause := (← takeOpt readCauseCell).getD ""
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=read-wins episode outcome={readOutcome}|cause={cause}"
    return 1
  let readReport := (← takeOpt readReportCell).getD
    { winner := "missing", value := "", loser := "", continuations := 0 }
  let readLoserStillParked ← readChannelCompleted.get
  if readLoserStillParked then
    Runtime.Io.stop
    IO.eprintln "tcpClient|pinnedrace2|failure=read-wins episode's channel arm completed"
    return 1
  -- Episode 3: channel wins across two carriers, exactly once.
  let eCross ← Sched.Executor.new LeanIn.Task.Item 256 2
  let cCross ← Runtime.startCarriers eCross 2
  let gate3 ← LeanIn.Task.Sync.Channel.new Unit 1
  let values3 ← LeanIn.Task.Sync.Channel.new String 1
  let producerTid3 ← Std.Mutex.new (none : Option Nat)
  let producerOutcome3 ← Std.Mutex.new (none : Option String)
  let producerDone3 ← Event.new
  pushActor eCross 1 (race2Producer gate3 values3 race2CrossValue producerTid3)
    (fun result => do
      match result with
      | .ok () => putOpt producerOutcome3 "ok"
      | .error err => putOpt producerOutcome3 s!"error:{modeErrorName err}"
      producerDone3.signal)
  let loserCell3 ← (LeanIn.Task.Join.new :
    IO (LeanIn.Task.Join (Except IO.Error (Option ByteArray))))
  let loserToken3 ← LeanIn.Task.Cancel.new
  let loserHandle3 : LeanIn.Task.Task (Except IO.Error (Option ByteArray)) :=
    ⟨loserCell3, loserToken3⟩
  let continuations3 ← IO.mkRef (0 : Nat)
  let crossOutcomeCell ← Std.Mutex.new (none : Option String)
  let crossCauseCell ← Std.Mutex.new (none : Option String)
  let crossModeError ← Std.Mutex.new (none : Option String)
  let crossReportCell ← Std.Mutex.new (none : Option Race2BodyResult)
  let crossDone ← Event.new
  let crossBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Race2BodyResult) :=
    fun pc => do
      Runtime.PinnedConn.send pc "pinnedrace2-cross\n".toUTF8
      let readArm : Runtime.Pinned (Option ByteArray) := race2ReadArm pc loserCell3
      let channelArm : Runtime.Pinned String := race2GatedChannelArm gate3 values3
      let raceResult ← Runtime.Pinned.race2 readArm channelArm
      let conts ← bumpPinnedCount continuations3
      match raceResult with
      | .inl _ =>
          throw (.userError "pinnedrace2: the cross-carrier episode settled on the read arm")
      | .inr value =>
          unless value == race2CrossValue do
            throw (.userError
              s!"pinnedrace2: the cross-carrier episode received unexpected value {value}")
          Runtime.PinnedConn.send pc "pinnedrace2-cross-late\n".toUTF8
          let lateHex ← match ← awaitPinnedTask loserHandle3 with
            | .ok (some bytes) => pure (modeHex bytes)
            | .ok none =>
                throw (.userError "pinnedrace2: the cross-carrier loser read observed end of stream")
            | .error e =>
                throw (.userError
                  s!"pinnedrace2: the cross-carrier loser read failed after the late send: {causeText e}")
          unless lateHex == modeHex race2CrossLate.toUTF8 do
            throw (.userError
              s!"pinnedrace2: the cross-carrier loser read observed unexpected bytes {lateHex}")
          let finalCount ← pinnedOwnerIO continuations3.get
          unless conts == 1 && finalCount == 1 do
            throw (.userError
              s!"pinnedrace2: the cross-carrier race settled {finalCount} time(s)")
          pure (.ok { winner := "inr", value := value, loser := lateHex, continuations := finalCount })
  pushActor eCross 0 (do
      let result ← mapConnectPinned (Runtime.connectPinned (α := Race2BodyResult) eCross
        (Runtime.loopback port) 5000 crossBody)
      match result with
      | .done report => ioNet do
          putOpt crossReportCell report
          putOpt crossOutcomeCell "done"
          crossDone.signal
      | .lost cause => ioNet do
          putOpt crossOutcomeCell "lost"
          putOpt crossCauseCell (causeText cause)
          crossDone.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt crossModeError (modeErrorName err)
      crossDone.signal)
  crossDone.wait
  if let some name ← takeOpt crossModeError then
    cCross.stop
    cCross.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=cross-carrier episode transport error {name}"
    return 1
  let crossOutcome := (← takeOpt crossOutcomeCell).getD "missing"
  if crossOutcome != "done" then
    let cause := (← takeOpt crossCauseCell).getD ""
    cCross.stop
    cCross.join
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=cross-carrier episode outcome={crossOutcome}|cause={cause}"
    return 1
  producerDone3.wait
  let producerTid ← takeOpt producerTid3
  let producerWorker ← match producerTid with
    | some tid => race2WorkerOf cCross tid
    | none => pure none
  cCross.stop
  cCross.join
  let crossReport := (← takeOpt crossReportCell).getD
    { winner := "missing", value := "", loser := "", continuations := 0 }
  let crossProducer := (← takeOpt producerOutcome3).getD "missing"
  if crossProducer != "ok" then
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=cross-carrier producer {crossProducer}"
    return 1
  let producerWorkerText := match producerWorker with
    | some w => toString w
    | none => "missing"
  if producerWorker != some 1 then
    Runtime.Io.stop
    IO.eprintln s!"tcpClient|pinnedrace2|failure=cross-carrier producer worker={producerWorkerText}|expected=1"
    return 1
  Runtime.Io.stop
  let crossed := if producerWorker != some 0 then "yes" else "no"
  IO.println s!"tcpClient|pinnedrace2|ownerWorker=0|chanOutcome=done|chanWinner={chanReport.winner}|chanValue={chanReport.value}|chanLoser=completed|chanLateHex={chanReport.loser}|chanSettlements={chanReport.continuations}|readOutcome=done|readWinner={readReport.winner}|readHex={readReport.value}|readLoser={readReport.loser}|readSettlements={readReport.continuations}|crossOutcome=done|crossWinner={crossReport.winner}|crossValue={crossReport.value}|crossLateHex={crossReport.loser}|crossOwnerWorker=0|crossProducerWorker={producerWorkerText}|crossed={crossed}|crossSettlements={crossReport.continuations}"
  return 0

/-- PB4: two episodes through one reusable body closure and one outer unpinned retry loop. The peer completes the
first connection's one echo round and then closes; the body observes the staged end of stream on its second
read and returns the typed cause on the pinned channel, so the loop's first episode is `lost`. The loop calls
`Runtime.connectPinned` again with the same closure on a fresh connection; the closed-over session counter has
survived and reads 2, the body's episode-2 payload is derived from it (`pb4-episode2`), and the episode
completes as `done` with the echoed bytes. -/
private def runPinnedBodyRetry (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let session ← IO.mkRef (0 : Nat)
  let echoes ← IO.mkRef (#[] : Array ByteArray)
  let outcomesCell ← Std.Mutex.new (none : Option (Array String))
  let causesCell ← Std.Mutex.new (none : Option (Array String))
  let doneValueCell ← Std.Mutex.new (none : Option ByteArray)
  let modeError ← Std.Mutex.new (none : Option String)
  let doneEvent ← Event.new
  let stagedCause := "pinnedbodyretry: the episode 1 second read observed the peer's staged close"
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error ByteArray) := fun pc => do
    let n ← match ← Runtime.Pinned.placeOn 0 .strict
        (show LeanIn.Task.EAsync IO.Error Nat from ioErr do
          let prev ← session.get
          let next := prev + 1
          session.set next
          pure next) with
      | .ok n => pure n
      | .error err => throw err
    let payload := s!"pb4-episode{n}".toUTF8
    Runtime.PinnedConn.send pc payload
    match ← Runtime.PinnedConn.recv pc 4096 with
    | none => throw (.userError s!"pinnedbodyretry: the read for episode {n} observed end of stream")
    | some bytes =>
        unless bytes == payload do
          throw (.userError s!"pinnedbodyretry: the echo for episode {n} did not match the payload")
        match ← Runtime.Pinned.placeOn 0 .strict
            (show LeanIn.Task.EAsync IO.Error Unit from ioErr do
              let arr ← echoes.get
              echoes.set (arr.push bytes)) with
        | .ok () => pure ()
        | .error err => throw err
        if n == 1 then
          match ← Runtime.PinnedConn.recv pc 4096 with
          | some _ =>
              throw (.userError "pinnedbodyretry: episode 1's second read received bytes instead of the staged close")
          | none =>
              return (.error (.userError stagedCause))
        else
          return (.ok bytes)
  pushActor e 0 (do
      let outcomesRef ← ioNet (IO.mkRef (#[] : Array String))
      let causesRef ← ioNet (IO.mkRef (#[] : Array String))
      let doneRef ← ioNet (IO.mkRef (none : Option ByteArray))
      let mut continuing := true
      for _ in [:2] do
        if continuing then
          let result ← mapConnectPinned (Runtime.connectPinned (α := ByteArray) e
            (Runtime.loopback port) 5000 body)
          match result with
          | .done bytes =>
              continuing := false
              ioNet do
                outcomesRef.modify (·.push "done")
                doneRef.set (some bytes)
          | .lost cause =>
              ioNet do
                outcomesRef.modify (·.push "lost")
                causesRef.modify (·.push (causeText cause))
      let outcomes ← ioNet outcomesRef.get
      let causes ← ioNet causesRef.get
      let doneBytes ← ioNet doneRef.get
      ioNet do
        putOpt outcomesCell outcomes
        putOpt causesCell causes
        match doneBytes with
        | some b => putOpt doneValueCell b
        | none => pure ()
        doneEvent.signal)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err =>
          putOpt modeError (modeErrorName err)
          doneEvent.signal)
  doneEvent.wait
  carriers.stop
  carriers.join
  Runtime.Io.stop
  if let some name ← takeOpt modeError then
    IO.eprintln s!"tcpClient|pinnedbodyretry|failure={name}"
    return 1
  let outcomes := (← takeOpt outcomesCell).getD #[]
  let causes := (← takeOpt causesCell).getD #[]
  let doneValue := (← takeOpt doneValueCell).getD ByteArray.empty
  let sessionState ← session.get
  let echoesFinal ← echoes.get
  let episode1 := (outcomes[0]?).getD "missing"
  let episode2 := (outcomes[1]?).getD "missing"
  let episode1Cause := (causes[0]?).getD "missing"
  let echo1 := (echoesFinal[0]?).getD ByteArray.empty
  let echo2 := (echoesFinal[1]?).getD ByteArray.empty
  if outcomes.size != 2 || episode1 != "lost" || episode2 != "done" ||
      episode1Cause != stagedCause || sessionState != 2 || echoesFinal.size != 2 then
    IO.eprintln s!"tcpClient|pinnedbodyretry|failure=episodes did not match the staged lost-then-done shape: outcomes={outcomes}|causes={causes}|sessionState={sessionState}|echoes={echoesFinal.size}"
    return 1
  IO.println s!"tcpClient|pinnedbodyretry|episode1={episode1}|episode1Cause={episode1Cause}|episode1EchoHex={modeHex echo1}|episode2={episode2}|episode2ValueHex={modeHex doneValue}|episode2EchoHex={modeHex echo2}|sessionState={sessionState}|episodes={outcomes.size}"
  return 0

/-- Exercise `Transport.recvSized?` and `Transport.recv` on `Tcp.PinnedClient.transport` over three fresh
pinned connections: a stopped plain `recv?` leaves an oversized chunk buffered for a size-4 sized read and its
8-byte suffix for a plain read; a stopped sized read consumes nothing for the next plain read; and a sized read
with no stop reports the typed deadline on a silent connection. A fourth fresh unpinned connection mirrors the
first branch on `Tcp.transport` as the affirmative control for the two dictionary inspections. -/
private def runPS1 (port : UInt16) : IO UInt32 := do
  let resolver := loopbackResolver port
  -- The record's first two fields are pure declared-type inspections of the two dictionaries.
  let pinnedSized :
      Option (Runtime.Hooks → Runtime.Clock → LeanIn.Net.Tcp.PinnedClient → UInt64 →
        LeanIn.Task.Task Unit → Option Std.Time.Millisecond.Offset →
        LeanIn.Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))) :=
    LeanIn.Net.Transport.recvSized? LeanIn.Net.Tcp.PinnedClient.transport
  let unpinnedSized :
      Option (Runtime.Hooks → Runtime.Clock → LeanIn.Net.Tcp.Client → UInt64 →
        LeanIn.Task.Task Unit → Option Std.Time.Millisecond.Offset →
        LeanIn.Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))) :=
    LeanIn.Net.Transport.recvSized? LeanIn.Net.Tcp.transport
  let pinnedSome := match pinnedSized with | some _ => "yes" | none => "no"
  let unpinnedSome := match unpinnedSized with | some _ => "yes" | none => "no"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let b1Stop ← Std.Mutex.new (none : Option String)
  let b1Prefix ← Std.Mutex.new (none : Option String)
  let b1Suffix ← Std.Mutex.new (none : Option String)
  let b2Stop ← Std.Mutex.new (none : Option String)
  let b2Payload ← Std.Mutex.new (none : Option String)
  let b3Deadline ← Std.Mutex.new (none : Option String)
  let ctlPrefix ← Std.Mutex.new (none : Option String)
  let ctlSuffix ← Std.Mutex.new (none : Option String)
  let modeError ← Std.Mutex.new (none : Option String)
  let doneEvent ← Event.new
  pushActor e 0 (do
      let dict := LeanIn.Net.Tcp.PinnedClient.transport
      let unpinnedDict := LeanIn.Net.Tcp.transport
      match pinnedSized with
      | none =>
          throw (.io "tcpClient: the pinned transport does not advertise recvSized?")
      | some readSized => do
          let hooks ← ioNet Runtime.Hooks.new
          let clock := Runtime.Clock.live hooks
          -- Branch 1: the stopped plain read starts an inflight native read; the fixture sends its 12-byte
          -- payload as one write only after the stop resolved and the mode's trigger line, so the payload is
          -- published into the slot as one oversized chunk. The sized read splits it and retains the suffix.
          let pc1 ← LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver
          let stop1Cell ← ioNet LeanIn.Task.Join.new
          let stop1Token ← ioNet LeanIn.Task.Cancel.new
          let stop1 : LeanIn.Task.Task Unit := ⟨stop1Cell, stop1Token⟩
          let signal1 ← ioNet LeanIn.Task.Join.new
          let h1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
            (signalBefore signal1
              (LeanIn.Net.Transport.recv? dict hooks clock pc1 stop1 none)))
          awaitSignal signal1
          let push1 ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
          ioNet (LeanIn.Task.Join.resolveFirst stop1Cell push1 ())
          let first1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h1)
          match first1 with
          | .ok none => ioNet (putOpt b1Stop "none")
          | .ok _ => throw (.io "tcpClient: PS1 branch 1 parked recv? did not report the stop")
          | .error err =>
              throw (.io s!"tcpClient: PS1 branch 1 parked recv? failed: {modeErrorName err}")
          let _ ← LeanIn.Net.Tcp.PinnedClient.send pc1 "b1-stop-resolved\n".toUTF8
          let stopSized1 ← ioNet neverStop
          match ← readSized hooks clock pc1 4 stopSized1 none with
          | some (some bytes) =>
              ioNet (putOpt b1Prefix (String.fromUTF8! bytes))
          | _ => throw (.io "tcpClient: PS1 branch 1 sized read did not return the prefix")
          match ← LeanIn.Net.Transport.recv dict pc1 65536 with
          | some bytes =>
              ioNet (putOpt b1Suffix (String.fromUTF8! bytes))
          | none => throw (.io "tcpClient: PS1 branch 1 suffix read reached EOF")
          let _ ← LeanIn.Net.Tcp.PinnedClient.close pc1
          -- Branch 2: a fresh connection's sized read is parked before its stop resolves. The fixture sends its
          -- payload only after the trigger line that follows the stop, and the next plain read sees all of it.
          let pc2 ← LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver
          let stop2Cell ← ioNet LeanIn.Task.Join.new
          let stop2Token ← ioNet LeanIn.Task.Cancel.new
          let stop2 : LeanIn.Task.Task Unit := ⟨stop2Cell, stop2Token⟩
          let signal2 ← ioNet LeanIn.Task.Join.new
          let h2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
            (signalBefore signal2 (readSized hooks clock pc2 64 stop2 none)))
          awaitSignal signal2
          let push2 ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
          ioNet (LeanIn.Task.Join.resolveFirst stop2Cell push2 ())
          let first2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h2)
          match first2 with
          | .ok none => ioNet (putOpt b2Stop "none")
          | .ok _ => throw (.io "tcpClient: PS1 branch 2 parked sized read did not report the stop")
          | .error err =>
              throw (.io s!"tcpClient: PS1 branch 2 parked sized read failed: {modeErrorName err}")
          let _ ← LeanIn.Net.Tcp.PinnedClient.send pc2 "b2-stop-resolved\n".toUTF8
          match ← LeanIn.Net.Transport.recv dict pc2 65536 with
          | some bytes =>
              ioNet (putOpt b2Payload (String.fromUTF8! bytes))
          | none => throw (.io "tcpClient: PS1 branch 2 post-stop read reached EOF")
          let _ ← LeanIn.Net.Tcp.PinnedClient.close pc2
          -- Branch 3: a fresh silent connection's sized read with no stop expires at the typed deadline.
          let pc3 ← LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver
          let stop3 ← ioNet neverStop
          let deadline : Option Std.Time.Millisecond.Offset :=
            some (Std.Time.Millisecond.Offset.ofNat 100)
          match ← captureNet (readSized hooks clock pc3 4 stop3 deadline) with
          | .error .deadline =>
              ioNet (putOpt b3Deadline (modeErrorName (.deadline : LeanIn.Net.Error)))
          | .error err =>
              throw (.io s!"tcpClient: PS1 branch 3 sized read failed with {modeErrorName err}, not deadline")
          | .ok _ =>
              throw (.io "tcpClient: PS1 branch 3 sized read completed instead of timing out")
          let _ ← LeanIn.Net.Tcp.PinnedClient.close pc3
          -- Branch 4: the affirmative control mirrors branch 1's choreography on the unpinned dictionary. A
          -- parked plain `recv?` leaves an oversized chunk in the unpinned slot; a size-4 sized read splits it
          -- and retains the suffix for the next plain read.
          let pc4 ← LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)
          let stop4Cell ← ioNet LeanIn.Task.Join.new
          let stop4Token ← ioNet LeanIn.Task.Cancel.new
          let stop4 : LeanIn.Task.Task Unit := ⟨stop4Cell, stop4Token⟩
          let signal4 ← ioNet LeanIn.Task.Join.new
          let h4 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
            (signalBefore signal4
              (LeanIn.Net.Transport.recv? unpinnedDict hooks clock pc4 stop4 none)))
          awaitSignal signal4
          let push4 ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
          ioNet (LeanIn.Task.Join.resolveFirst stop4Cell push4 ())
          let first4 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h4)
          match first4 with
          | .ok none => pure ()
          | .ok _ => throw (.io "tcpClient: PS1 control parked recv? did not report the stop")
          | .error err =>
              throw (.io s!"tcpClient: PS1 control parked recv? failed: {modeErrorName err}")
          toNet (LeanIn.Net.Tcp.send pc4 "ctl-stop-resolved\n".toUTF8)
          match unpinnedSized with
          | none => throw (.io "tcpClient: the unpinned transport does not advertise recvSized?")
          | some readSizedUnpinned => do
              let stopSized4 ← ioNet neverStop
              match ← readSizedUnpinned hooks clock pc4 4 stopSized4 none with
              | some (some bytes) =>
                  ioNet (putOpt ctlPrefix (String.fromUTF8! bytes))
              | _ => throw (.io "tcpClient: PS1 control sized read did not return the prefix")
              match ← LeanIn.Net.Transport.recv unpinnedDict pc4 65536 with
              | some bytes =>
                  ioNet (putOpt ctlSuffix (String.fromUTF8! bytes))
              | none => throw (.io "tcpClient: PS1 control suffix read reached EOF")
          toNet (LeanIn.Net.Tcp.close pc4))
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt modeError (modeErrorName err)
      doneEvent.signal)
  doneEvent.wait
  carriers.stop
  carriers.join
  Runtime.Io.stop
  if let some name ← takeOpt modeError then
    IO.eprintln s!"tcpClient|error={name}"
    return 1
  let stop1Val := (← takeOpt b1Stop).getD "none"
  let prefixVal := (← takeOpt b1Prefix).getD "none"
  let suffixVal := (← takeOpt b1Suffix).getD "none"
  let stop2Val := (← takeOpt b2Stop).getD "none"
  let payload2Val := (← takeOpt b2Payload).getD "none"
  let deadlineVal := (← takeOpt b3Deadline).getD "none"
  let ctlPrefixVal := (← takeOpt ctlPrefix).getD "none"
  let ctlSuffixVal := (← takeOpt ctlSuffix).getD "none"
  IO.println s!"tcpClient|PS1|pinnedSizedSome={pinnedSome}|unpinnedSizedSome={unpinnedSome}|b1Stop={stop1Val}|b1Prefix={prefixVal}|b1Suffix={suffixVal}|b2Stop={stop2Val}|b2Payload={payload2Val}|b3Deadline={deadlineVal}|ctlPrefix={ctlPrefixVal}|ctlSuffix={ctlSuffixVal}"
  return 0

/-- The `recv?` field of `PinnedClient.connectedStream`, or a typed failure when the dictionary does not
advertise it. `Tcp.PinnedClient.connectedStream` is the subject, not `Transport.recv?`. -/
private def pinnedStreamRecv? :
    EA (Runtime.Hooks → Runtime.Clock → LeanIn.Net.Tcp.PinnedClient →
      LeanIn.Task.Task Unit → Option Std.Time.Millisecond.Offset →
      EA (Option (Option ByteArray))) :=
  match LeanIn.Net.ConnectedStream.recv?
      (LeanIn.Net.Tcp.PinnedClient.connectedStream :
        LeanIn.Net.ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.PinnedClient) with
  | some read? => pure read?
  | none => throw (.io "tcpClient: PinnedClient.connectedStream does not advertise recv?")

/-- PS2: data-first and a typed `.deadline` through `PinnedClient.connectedStream`'s `recv?` field over two
fresh pinned connections. Branch 1 sends `ps2-data\n`, the fixture replies with its scripted payload, and the
field returns `some (some bytes)`. Branch 2 sends `ps2-deadline\n` and the fixture stays silent; the field's
100 ms deadline expires as the typed `.deadline` error on the `Net.Error` channel. One owner-loop computation. -/
private def runPS2 (port : UInt16) : IO UInt32 := do
  let resolver := loopbackResolver port
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let dataVal ← Std.Mutex.new (none : Option String)
  let deadlineVal ← Std.Mutex.new (none : Option String)
  let modeError ← Std.Mutex.new (none : Option String)
  let doneEvent ← Event.new
  pushActor e 0 (do
      let read? ← pinnedStreamRecv?
      let hooks ← ioNet Runtime.Hooks.new
      let clock := Runtime.Clock.live hooks
      -- Branch 1: data-first through the dictionary field on a fresh pinned connection.
      let pc1 ← LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver
      let _ ← LeanIn.Net.Tcp.PinnedClient.send pc1 "ps2-data\n".toUTF8
      let stop1 ← ioNet neverStop
      match ← read? hooks clock pc1 stop1 none with
      | some (some bytes) =>
          ioNet (putOpt dataVal (String.fromUTF8! bytes))
      | some none => throw (.io "tcpClient: PS2 recv? reported end of stream instead of data")
      | none => throw (.io "tcpClient: PS2 recv? reported stop instead of data")
      let _ ← LeanIn.Net.Tcp.PinnedClient.close pc1
      -- Branch 2: a fresh silent connection whose field read expires as the typed `.deadline`.
      let pc2 ← LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver
      let _ ← LeanIn.Net.Tcp.PinnedClient.send pc2 "ps2-deadline\n".toUTF8
      let stop2 ← ioNet neverStop
      let deadline : Option Std.Time.Millisecond.Offset :=
        some (Std.Time.Millisecond.Offset.ofNat 100)
      match ← captureNet (read? hooks clock pc2 stop2 deadline) with
      | .error .deadline =>
          ioNet (putOpt deadlineVal (modeErrorName (.deadline : LeanIn.Net.Error)))
      | .error err =>
          throw (.io s!"tcpClient: PS2 deadline read failed with {modeErrorName err}, not deadline")
      | .ok _ =>
          throw (.io "tcpClient: PS2 deadline read completed instead of timing out")
      let _ ← LeanIn.Net.Tcp.PinnedClient.close pc2)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt modeError (modeErrorName err)
      doneEvent.signal)
  doneEvent.wait
  carriers.stop
  carriers.join
  Runtime.Io.stop
  if let some name ← takeOpt modeError then
    IO.eprintln s!"tcpClient|error={name}"
    return 1
  let dataText := (← takeOpt dataVal).getD "none"
  let deadlineText := (← takeOpt deadlineVal).getD "none"
  IO.println s!"tcpClient|PS2|data={dataText}|deadline={deadlineText}"
  return 0

/-- PS3: stop-first through `PinnedClient.connectedStream`'s `recv?` field. A read parked before its stop
resolves reports outer `none`; the peer sends its payload only after the `ps3-stop-resolved\n` trigger line,
and the next dictionary read receives every byte (slot-backed determinism). One owner-loop computation. -/
private def runPS3 (port : UInt16) : IO UInt32 := do
  let resolver := loopbackResolver port
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let stopVal ← Std.Mutex.new (none : Option String)
  let afterVal ← Std.Mutex.new (none : Option String)
  let modeError ← Std.Mutex.new (none : Option String)
  let doneEvent ← Event.new
  pushActor e 0 (do
      let read? ← pinnedStreamRecv?
      let hooks ← ioNet Runtime.Hooks.new
      let clock := Runtime.Clock.live hooks
      let pc ← LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" port 10000 resolver
      let stopCell ← ioNet LeanIn.Task.Join.new
      let stopToken ← ioNet LeanIn.Task.Cancel.new
      let stop : LeanIn.Task.Task Unit := ⟨stopCell, stopToken⟩
      let signal ← ioNet LeanIn.Task.Join.new
      let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
        (signalBefore signal (read? hooks clock pc stop none)))
      awaitSignal signal
      let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
      ioNet (LeanIn.Task.Join.resolveFirst stopCell push ())
      let first ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
      match first with
      | .ok none => ioNet (putOpt stopVal "none")
      | .ok _ => throw (.io "tcpClient: PS3 parked recv? did not report the stop")
      | .error err =>
          throw (.io s!"tcpClient: PS3 parked recv? failed: {modeErrorName err}")
      let _ ← LeanIn.Net.Tcp.PinnedClient.send pc "ps3-stop-resolved\n".toUTF8
      let stop2 ← ioNet neverStop
      match ← read? hooks clock pc stop2 none with
      | some (some bytes) =>
          ioNet (putOpt afterVal (String.fromUTF8! bytes))
      | some none => throw (.io "tcpClient: PS3 read after the stop reached end of stream")
      | none => throw (.io "tcpClient: PS3 read after the stop reported stop")
      let _ ← LeanIn.Net.Tcp.PinnedClient.close pc)
    (fun result => do
      match result with
      | .ok () => pure ()
      | .error err => putOpt modeError (modeErrorName err)
      doneEvent.signal)
  doneEvent.wait
  carriers.stop
  carriers.join
  Runtime.Io.stop
  if let some name ← takeOpt modeError then
    IO.eprintln s!"tcpClient|error={name}"
    return 1
  let stopText := (← takeOpt stopVal).getD "none"
  let afterText := (← takeOpt afterVal).getD "none"
  IO.println s!"tcpClient|PS3|stop={stopText}|after={afterText}"
  return 0

private def runStop (port : UInt16) : IO UInt32 :=
  runTyped do
    let c ← LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)
    let hooks ← ioNet Runtime.Hooks.new
    let clock := Runtime.Clock.live hooks
    toNet (LeanIn.Net.Tcp.send c "go\n".toUTF8)
    let stopCell ← ioNet LeanIn.Task.Join.new
    let stopToken ← ioNet LeanIn.Task.Cancel.new
    let stop : LeanIn.Task.Task Unit := ⟨stopCell, stopToken⟩
    let readSignal ← ioNet LeanIn.Task.Join.new
    let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
      (signalBefore readSignal (LeanIn.Net.Tcp.recv? c hooks clock stop none)))
    awaitSignal readSignal
    -- The first read has acquired the reader admission and parked; a second caller is refused.
    let busy ← captureNet (LeanIn.Net.Tcp.recv? c hooks clock stop none)
    match busy with
    | .error .busy => pure ()
    | _ => throw (.io "tcpClient: a second concurrent recv? was not .busy")
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    ioNet (LeanIn.Task.Join.resolveFirst stopCell push ())
    let first ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
    match first with
    | .ok none => pure ()
    | _ => throw (.io "tcpClient: the stopped read did not report the stop")
    toNet (LeanIn.Net.Tcp.send c "after\n".toUTF8)
    let stop2 ← ioNet neverStop
    match ← LeanIn.Net.Tcp.recv? c hooks clock stop2 none with
    | some (some bytes) =>
        ioNet (IO.println s!"tcpClient|stop|busy=busy|first=stopped|second={String.fromUTF8! bytes}")
        toNet (LeanIn.Net.Tcp.close c)
    | _ => throw (.io "tcpClient: the read after the stop did not receive the later bytes")

/-- Close while the shim's submission queue is full: `closeWait` is refused, so this drives the recovery
branch (abort the still-parked read, join the reader, return the native close failure) without a test hook in
the client API. The queue is saturated with connect submissions from one step, before the loop can apply them. -/
private def runCloseSaturated (port : UInt16) : IO UInt32 :=
  runTyped do
    let c ← LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)
    let hooks ← ioNet Runtime.Hooks.new
    let clock := Runtime.Clock.live hooks
    let stop ← ioNet neverStop
    let readSignal ← ioNet LeanIn.Task.Join.new
    let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
      (signalBefore readSignal (LeanIn.Net.Tcp.recv? c hooks clock stop none)))
    awaitSignal readSignal
    -- The reader acknowledges once its native read is registered; the fill then makes the close submission
    -- fail while that registration is still parked.
    LeanIn.Net.Tcp.waitReaderStart c
    let mut filled := false
    for _ in [:9000] do
      if !filled then
        let r ← ioNet (Runtime.npUvConnect (0x7F000001 : UInt32) 9 (0xFFFFFFF0 : UInt32) 0)
        if r == 0 then filled := true
    unless filled do throw (.io "tcpClient: could not fill the shim submission queue")
    let closed ← captureNet (toNet (LeanIn.Net.Tcp.close c))
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
    let closeName := match closed with
      | .error e => modeErrorName e
      | .ok ()   => "none"
    -- A failed close must stay retryable: the second call must not report success while the socket is open.
    let retried ← captureNet (toNet (LeanIn.Net.Tcp.close c))
    let retryName := match retried with
      | .error e => modeErrorName e
      | .ok ()   => "none"
    let aborted ← ioNet (LeanIn.Net.Tcp.abortedRead c)
    let abortedText := if aborted then "yes" else "no"
    let attempts ← ioNet (LeanIn.Net.Tcp.closeAttemptCount c)
    ioNet (IO.println s!"tcpClient|close-failure|closeError={closeName}|closeRetry={retryName}|closeAttempts={attempts}|readerJoined=yes|abortedRead={abortedText}")

/-- Two closes start before either can finish; the second joins the first attempt. -/
private def runCloseSerial (port : UInt16) : IO UInt32 :=
  runTyped do
    let c ← LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)
    let h1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (LeanIn.Net.Tcp.close c))
    let h2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (LeanIn.Net.Tcp.close c))
    let h3 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (LeanIn.Net.Tcp.close c))
    let r1 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.await (show LeanIn.Task.Task (Except IO.Error Unit) from h1))
    let r2 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.await (show LeanIn.Task.Task (Except IO.Error Unit) from h2))
    let r3 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.await (show LeanIn.Task.Task (Except IO.Error Unit) from h3))
    let name1 := match r1 with | .ok () => "ok" | .error _ => "error"
    let name2 := match r2 with | .ok () => "ok" | .error _ => "error"
    let name3 := match r3 with | .ok () => "ok" | .error _ => "error"
    let joined ← ioNet (LeanIn.Net.Tcp.closeJoins c)
    ioNet (IO.println s!"tcpClient|close-serial|closeA={name1}|closeB={name2}|closeC={name3}|joined={joined}")

private def runClose (port : UInt16) : IO UInt32 :=
  runTyped do
    let c ← LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)
    let hooks ← ioNet Runtime.Hooks.new
    let clock := Runtime.Clock.live hooks
    let readDone ← ioNet (IO.mkRef false)
    let writeDone ← ioNet (IO.mkRef false)
    let stop ← ioNet neverStop
    let readRun : LeanIn.Task.Async Unit :=
      ⟨fun k ctx => (LeanIn.Net.Tcp.recv? c hooks clock stop none).step
        (fun _ ctx' => do readDone.set true; k () ctx') ctx⟩
    let chunk : ByteArray := ByteArray.mk (Array.replicate (1024 * 1024) 0)
    let chunks : Array ByteArray := Array.replicate 16 chunk
    let writeRun : LeanIn.Task.Async Unit :=
      ⟨fun k ctx => (toNet (LeanIn.Net.Tcp.sendAll c chunks)).step
        (fun _ ctx' => do writeDone.set true; k () ctx') ctx⟩
    let readSignal ← ioNet LeanIn.Task.Join.new
    let writeSignal ← ioNet LeanIn.Task.Join.new
    let readTask ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (signalBefore readSignal readRun))
    let writeTask ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (signalBefore writeSignal writeRun))
    awaitSignal readSignal
    awaitSignal writeSignal
    let readBefore ← ioNet readDone.get
    let writeBefore ← ioNet writeDone.get
    toNet (LeanIn.Net.Tcp.close c)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await readTask)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await writeTask)
    let readAfter ← ioNet readDone.get
    let writeAfter ← ioNet writeDone.get
    let b1 := if readBefore then "yes" else "no"
    let b2 := if writeBefore then "yes" else "no"
    let b3 := if readAfter then "yes" else "no"
    let b4 := if writeAfter then "yes" else "no"
    ioNet (IO.println s!"tcpClient|close|readBefore={b1}|writeBefore={b2}|readAfter={b3}|writeAfter={b4}")

/-- `phc1 <refusePort> <servePort> <first>`: connect through the scripted two-address resolver, exchange one
`hello`, and report which scripted address's tag served the exchange and whether it is the second entry. -/
private def runPhc1 (refusePort servePort : UInt16) (first : String) : IO UInt32 := do
  if first != "a" && first != "b" then
    IO.eprintln "usage: tcpClient phc1 <refusePort> <servePort> <a|b>"
    return 2
  runCarrierTyped do
    let resolver := phcFailoverResolver refusePort servePort first
    let expect := if first == "a" then "b" else "a"
    let result ← captureNet (LeanIn.Net.Tcp.PinnedClient.connectHost "pinned.test" servePort 10000 resolver)
    match result with
    | .ok pc =>
        let _ ← LeanIn.Net.Tcp.PinnedClient.send pc "hello".toUTF8
        match ← LeanIn.Net.Tcp.PinnedClient.recv pc 4096 with
        | some bytes =>
            let received := String.fromUTF8! bytes
            let _ ← LeanIn.Net.Tcp.PinnedClient.close pc
            let servedBy :=
              if received.startsWith "A:" then "a"
              else if received.startsWith "B:" then "b"
              else "none"
            let matched := if servedBy == expect then "yes" else "no"
            ioNet (IO.println s!"tcpClient|phc1|order={first}|connectError=none|received={received}|servedBy={servedBy}|expect={expect}|match={matched}")
        | none =>
            let _ ← LeanIn.Net.Tcp.PinnedClient.close pc
            throw (.io "tcpClient: EOF instead of the phc1 echo")
    | .error err =>
        ioNet (IO.println s!"tcpClient|phc1|order={first}|connectError={modeErrorName err}|received=none|servedBy=none|expect={expect}|match=no")

/-- `phc2 <targetPort> <budgetMs> <dnsMs>`: connect through the scripted resolver that sleeps `dnsMs` on the live
clock before answering, and report the typed failure and the monotonic elapsed milliseconds around the connect. -/
private def runPhc2 (targetPort : UInt16) (budgetMs : Nat) (dnsMs : Nat) : IO UInt32 :=
  runCarrierTyped do
    let hooks ← ioNet Runtime.Hooks.new
    let clock := Runtime.Clock.live hooks
    let resolver := phcDnsDelayResolver clock targetPort dnsMs
    let start ← ioNet IO.monoNanosNow
    let result ← captureNet (LeanIn.Net.Tcp.PinnedClient.connectHostWithClock
      "pinned.test" targetPort clock (Std.Time.Millisecond.Offset.ofNat budgetMs) resolver)
    let stop ← ioNet IO.monoNanosNow
    let elapsedMs := (stop - start) / 1000000
    match result with
    | .ok pc =>
        let _ ← captureNet (LeanIn.Net.Tcp.PinnedClient.close pc)
        ioNet (IO.println s!"tcpClient|phc2|connectError=none|elapsedMs={elapsedMs}|budgetMs={budgetMs}|dnsMs={dnsMs}")
    | .error err =>
        ioNet (IO.println s!"tcpClient|phc2|connectError={modeErrorName err}|elapsedMs={elapsedMs}|budgetMs={budgetMs}|dnsMs={dnsMs}")

public def main (args : List String) : IO UInt32 := do
  match args with
  | "v6" :: p :: m :: _ =>
      return ← runV6 ((p.toNat?.getD 0).toUInt16) m
  | "host" :: h :: p :: m :: _ =>
      return ← runHost h ((p.toNat?.getD 0).toUInt16) m
  | "refused" :: p :: _ =>
      return ← runRefused ((p.toNat?.getD 0).toUInt16)
  | "deadline" :: h :: p :: ms :: _ =>
      return ← runDeadline h ((p.toNat?.getD 0).toUInt16) (ms.toNat?.getD 0)
  | "pinnedhost" :: p :: m :: _ =>
      return ← runPinnedHost ((p.toNat?.getD 0).toUInt16) m
  | "pinnedhostfail" :: p :: _ =>
      return ← runPinnedHostFail ((p.toNat?.getD 0).toUInt16)
  | "pinnedhoststall" :: p :: ms :: _ =>
      return ← runPinnedHostStall ((p.toNat?.getD 0).toUInt16) (ms.toNat?.getD 0)
  | "pinnedhostdeadline" :: p :: ms :: _ =>
      return ← runPinnedHostDeadline ((p.toNat?.getD 0).toUInt16) (ms.toNat?.getD 0)
  | "pinnedhostempty" :: p :: _ =>
      return ← runPinnedHostEmpty ((p.toNat?.getD 0).toUInt16)
  | "phc1" :: refusePort :: servePort :: first :: _ =>
      return ← runPhc1 ((refusePort.toNat?.getD 0).toUInt16) ((servePort.toNat?.getD 0).toUInt16) first
  | "phc2" :: targetPort :: budgetMs :: dnsMs :: _ =>
      return ← runPhc2 ((targetPort.toNat?.getD 0).toUInt16) (budgetMs.toNat?.getD 0) (dnsMs.toNat?.getD 0)
  | "pinnedbody" :: p :: _ =>
      return ← runPinnedBody ((p.toNat?.getD 0).toUInt16)
  | "pinnedbodylost" :: p :: _ =>
      return ← runPinnedBodyLost ((p.toNat?.getD 0).toUInt16)
  | "pinnedbodyrefuse" :: p :: _ =>
      return ← runPinnedBodyRefuse ((p.toNat?.getD 0).toUInt16)
  | "pinnedbodyretry" :: p :: _ =>
      return ← runPinnedBodyRetry ((p.toNat?.getD 0).toUInt16)
  | "pinnedrecvstop" :: p :: _ =>
      return ← runPinnedRecvStop ((p.toNat?.getD 0).toUInt16)
  | "pinnedrace2" :: p :: _ =>
      return ← runPinnedRace2 ((p.toNat?.getD 0).toUInt16)
  | "ps1" :: p :: _ =>
      return ← runPS1 ((p.toNat?.getD 0).toUInt16)
  | "ps2" :: p :: _ =>
      return ← runPS2 ((p.toNat?.getD 0).toUInt16)
  | "ps3" :: p :: _ =>
      return ← runPS3 ((p.toNat?.getD 0).toUInt16)
  | "stop" :: p :: _ =>
      return ← runStop ((p.toNat?.getD 0).toUInt16)
  | "close" :: p :: _ =>
      return ← runClose ((p.toNat?.getD 0).toUInt16)
  | "closesaturated" :: p :: _ =>
      return ← runCloseSaturated ((p.toNat?.getD 0).toUInt16)
  | "closeserial" :: p :: _ =>
      return ← runCloseSerial ((p.toNat?.getD 0).toUInt16)
  | _ =>
      let port : UInt16 :=
        match args with
        | p :: _ => (p.toNat?.getD 0).toUInt16
        | [] => 0
      let message : String :=
        match args with
        | _ :: m :: _ => m
        | _ => "hello"
      let idleTimeout : Option Std.Time.Millisecond.Offset :=
        match args with
        | _ :: _ :: t :: _ => t.toNat?.map (fun n => Std.Time.Millisecond.Offset.ofNat n)
        | _ => none
      let e ← Sched.Executor.new LeanIn.Task.Item 256 1
      let prog : LeanIn.Task.EAsync IO.Error Unit := do
        Net.Tcp.withClient (Runtime.loopback port) fun c => do
          let bytes := message.toUTF8
          let a := bytes.size / 3
          let b := (2 * bytes.size) / 3
          Net.Tcp.sendAll c #[bytes.extract 0 a, bytes.extract a b, bytes.extract b bytes.size]
          match ← Net.Tcp.recv c 4096 idleTimeout with
          | some bytes =>
            monadLift (IO.println s!"tcpClient|sent={message.toUTF8.size}|received={String.fromUTF8! bytes}")
          | none =>
            monadLift (IO.println "tcpClient|eof")
      let outcome : Except IO.Error Unit ← Runtime.run e prog
      Runtime.Io.stop
      match outcome with
      | .ok () => return 0
      | .error err =>
          IO.eprintln s!"tcpClient|error={err}"
          return 1

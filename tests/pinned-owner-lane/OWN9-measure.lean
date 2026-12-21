module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Async
import LeanIn.Net.Error

open LeanIn

namespace PinnedOwnerLaneMeasure

@[extern "ol_peer_start"] opaque peerStart : IO UInt32
@[extern "ol_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "ol_peer_write"] opaque peerWrite (slot : UInt32) (text : String) : IO UInt32
@[extern "ol_peer_read_all_hex"] opaque peerReadAllHex (slot : UInt32) (cap : UInt32) : IO String
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def netText : LeanIn.Net.Error → String
  | .connect m => m
  | .dns m     => m
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io m      => m

private def awaitEAsync {ε α : Type} (a : LeanIn.Task.EAsync ε α) :
    LeanIn.Task.EAsync IO.Error (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def parseNat (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinnedSendMeasure: invalid count argument: {s}")

private def payload64 : ByteArray :=
  ByteArray.mk (Array.replicate 64 (0x61 : UInt8))

private def chunks64 : Array ByteArray :=
  let part := ByteArray.mk (Array.replicate 32 (0x61 : UInt8))
  #[part, ByteArray.empty, part]

private partial def directByteLoop (pc : Runtime.PinnedConn) (payload : ByteArray) :
    Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let r ← Runtime.PinnedConn.sendOnDeliverRoute pc payload
      let n ← directByteLoop pc payload k
      match r with
      | .ok () => pure (n + 1)
      | .error _ => pure n

private partial def directVectorLoop (pc : Runtime.PinnedConn)
    (chunks : Array ByteArray) : Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let r ← Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks
      let n ← directVectorLoop pc chunks k
      match r with
      | .ok () => pure (n + 1)
      | .error _ => pure n

private partial def pinnedByteLoop (pc : Runtime.PinnedConn) (payload : ByteArray) :
    Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let _ ← Runtime.PinnedConn.send pc payload
      let n ← pinnedByteLoop pc payload k
      pure (n + 1)

private partial def pinnedVectorLoop (pc : Runtime.PinnedConn)
    (chunks : Array ByteArray) : Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let _ ← Runtime.PinnedConn.sendAll pc chunks
      let n ← pinnedVectorLoop pc chunks k
      pure (n + 1)

private partial def fallbackControlLoop (pc : Runtime.PinnedConn) (payload : ByteArray) :
    Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let r ← Runtime.PinnedConn.sendOnDeliverRoute pc payload
      let n ← fallbackControlLoop pc payload k
      match r with
      | .ok () => pure (n + 1)
      | .error _ => pure n

private partial def fallbackRecvLoop (pc : Runtime.PinnedConn) :
    Nat → Nat → Runtime.Pinned Nat
  | 0, okCount => pure okCount
  | k + 1, okCount => do
      let r ← Runtime.Pinned.handle
        (do
          let v ← Runtime.PinnedConn.recvOnDeliverRoute pc 8
          pure (some v : Option (Option ByteArray)))
        (fun _ => pure (none : Option (Option ByteArray)))
      let okCount :=
        match r with
        | some _ => okCount + 1
        | none => okCount
      fallbackRecvLoop pc k okCount

private def fallbackRecvBody (clock : Runtime.Clock) (n : Nat) :
    Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Nat) := fun pc => do
  let _ ← Runtime.PinnedConn.close pc
  let warm ← Runtime.PinnedConn.recvWithPinned pc clock
    { size := 8, deadline := none, stop := none }
  match warm with
  | .error (.io _) => pure ()
  | _ => throw (IO.userError "pinnedSendMeasure: recv-fallback warm-up did not fail .error .io")
  let okCount ← fallbackRecvLoop pc n 0
  pure (.ok okCount)

private def check8 (b : ByteArray) : Bool :=
  b.size == 8 && b.toList.all (fun x => x == (0x62 : UInt8))

private def routeRead (pc : Runtime.PinnedConn) :
    Runtime.Pinned (Except String (Option ByteArray)) :=
  Runtime.Pinned.handle
    (do
      let v ← Runtime.PinnedConn.recvOnDeliverRoute pc 8
      pure (.ok v : Except String (Option ByteArray)))
    (fun e => pure (.error (errorText e) : Except String (Option ByteArray)))

private def withRead (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    Runtime.Pinned (Except String (Option (Option ByteArray))) :=
  Runtime.Pinned.handle
    (do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 8, deadline := none, stop := none }
      match r with
      | .ok shape => pure (.ok shape)
      | .error e => pure (.error (netText e)))
    (fun e => pure (.error (errorText e)))

private def withQueryRead (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    Runtime.Pinned (Except String (Option (Option ByteArray))) :=
  Runtime.Pinned.handle
    (do
      let r ← (Runtime.PinnedConn.route pc).run
        (fun pc' => awaitEAsync
          (Runtime.PinnedConn.recvWith? pc' clock { size := 8, deadline := none, stop := none }))
      match r with
      | .ok (.ok shape) => pure (.ok shape)
      | .ok (.error e) => pure (.error (netText e))
      | .error e => pure (.error (errorText e)))
    (fun e => pure (.error (errorText e)))

private partial def routeRecvLoop (pc : Runtime.PinnedConn) :
    Nat → Nat → Runtime.Pinned (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← routeRead pc
      match r with
      | .ok (some b) =>
          if check8 b then routeRecvLoop pc k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-fast read returned unexpected bytes")
      | .ok none => pure (.error "pinnedSendMeasure: recv-fast read reached EOF early")
      | .error msg => pure (.error msg)

private partial def withRecvLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    Nat → Nat → Runtime.Pinned (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← withRead pc clock
      match r with
      | .ok (some (some b)) =>
          if check8 b then withRecvLoop pc clock k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-with-fast read returned unexpected bytes")
      | .ok (some none) => pure (.error "pinnedSendMeasure: recv-with-fast read reached EOF early")
      | .ok none => pure (.error "pinnedSendMeasure: recv-with-fast read timed out")
      | .error msg => pure (.error msg)

private partial def withQueryRecvLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    Nat → Nat → Runtime.Pinned (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← withQueryRead pc clock
      match r with
      | .ok (some (some b)) =>
          if check8 b then withQueryRecvLoop pc clock k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-with-query-fast read returned unexpected bytes")
      | .ok (some none) =>
          pure (.error "pinnedSendMeasure: recv-with-query-fast read reached EOF early")
      | .ok none => pure (.error "pinnedSendMeasure: recv-with-query-fast read timed out")
      | .error msg => pure (.error msg)

private def runReceiveMeasure (n : Nat) (mode : String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let gateEv ← Event.new
  let doneEv ← Event.new
  let resultCell ← Std.Mutex.new (none : Option (Except String Nat))
  let portCell ← Std.Mutex.new (none : Option UInt16)
  let arrived ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    match addr with
    | .v4 a =>
        portCell.atomically do set (some a.port)
        Event.signal arrived
    | .v6 _ =>
        throw (IO.userError "pinnedSendMeasure: route announced a non-IPv4 address")
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gateEv)
    let res ←
      match mode with
      | "recv-fast" => routeRecvLoop pc n 0
      | "recv-with-fast" => withRecvLoop pc clock n 0
      | "recv-with-query-fast" => withQueryRecvLoop pc clock n 0
      | _ => pure (.error "pinnedSendMeasure: unknown receive mode")
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      resultCell.atomically do set (some res)
      Event.signal doneEv
      pure ())
    pure ()
  let routeTask ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) none true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "pinnedSendMeasure: route published no port")
  let slot ← peerConnect port.toUInt32
  if slot == 0xffffffff then
    throw (IO.userError "pinnedSendMeasure: peer connect failed")
  let payload := String.mk (List.replicate 8192 'b')
  let ok ← peerWrite slot payload
  if ok != 1 then
    throw (IO.userError "pinnedSendMeasure: peer write failed")
  Event.signal gateEv
  Event.wait doneEv
  let resOpt ← resultCell.atomically do pure (← get)
  let res ← match resOpt with
    | some r => pure r
    | none => throw (IO.userError "pinnedSendMeasure: no receive count recorded")
  Sched.Executor.stop e
  match ← IO.wait routeTask with
  | .ok _ => pure ()
  | .error err => throw (IO.userError s!"pinnedSendMeasure: route task failed: {errorText err}")
  let _ ← peerClose slot
  match res with
  | .error msg => throw (IO.userError msg)
  | .ok got =>
      if got != n then
        throw (IO.userError s!"pinnedSendMeasure: received {got} reads, expected {n}")
      IO.println s!"pinnedSendMeasure|n={n}|mode={mode}|sent={got}|done=1"
      (← IO.getStdout).flush
      pure 0

private def mkCtx (e : Sched.Executor LeanIn.Task.Item 256) (tok : LeanIn.Task.Cancel) :
    LeanIn.Task.Ctx :=
  LeanIn.Task.Ctx.at tok
    (fun _ it => Runtime.sharedPush e it)
    (Runtime.sharedPush e)
    (fun n it => Sched.Executor.tryPushPinnedRaw e n (LeanIn.Task.Item.sendable it).val)
    (Sched.Executor.ownerToken e)
    ({} : LeanIn.Task.Local)
    0
    none
    (some (Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)))
    (Runtime.ownerIdentities e)

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k v ctx')⟩

private abbrev ConnResult (α : Type) : Type :=
  Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit α)

private def bodyFor (mode : String) (n : Nat) :
    Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Nat) :=
  fun pc => do
    let got ←
      match mode with
      | "direct-byte" => directByteLoop pc payload64 n
      | "direct-vector" => directVectorLoop pc chunks64 n
      | "pinned-byte" => pinnedByteLoop pc payload64 n
      | "pinned-vector" => pinnedVectorLoop pc chunks64 n
      | "fallback-control" => do
          let _ ← Runtime.PinnedConn.close pc
          fallbackControlLoop pc payload64 n
      | _ => throw (IO.userError s!"pinnedSendMeasure: unknown mode: {mode}")
    pure (.ok got)

private def runMeasure (n : Nat) (mode : String) : IO UInt32 := do
  match mode with
  | "direct-byte" | "direct-vector" | "pinned-byte" | "pinned-vector"
  | "fallback-control" | "recv-fallback" => pure ()
  | _ => throw (IO.userError s!"pinnedSendMeasure: unknown mode: {mode}")
  let sentCell ← Std.Mutex.new (none : Option Nat)
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedSendMeasure: peer listener did not bind")
  let expectedBytes :=
    if mode == "fallback-control" || mode == "recv-fallback" then 0 else n * 64
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let addr := Runtime.loopback port.toUInt16
  let body ←
    if mode == "recv-fallback" then pure (fallbackRecvBody clock n)
    else pure (bodyFor mode n)
  let caller : LeanIn.Task.Async Unit := do
    let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let cell ← LeanIn.Task.Join.new
    (Runtime.connectPinned e addr (5000 : UInt32) body).step
      (fun (res : ConnResult Nat) _ => do
        match res with
        | .ok (.done got) => sentCell.atomically do set (some got)
        | _ => pure ()
        let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) res
        pure ()) ctx
    let _ ← awaitJoin cell
    LeanIn.Task.Async.ofIO (Sched.Executor.stop e)
    pure ()
  Runtime.runFresh e caller
  let sentOpt : Option Nat ← sentCell.atomically do pure (← get)
  let sent ← match sentOpt with
    | some k => pure k
    | none => throw (IO.userError "pinnedSendMeasure: no send count recorded")
  let hex ← peerReadAllHex 0 (UInt32.ofNat expectedBytes)
  let _ ← peerClose 0
  let bytes := hex.toUTF8.size / 2
  if bytes != expectedBytes then
    throw (IO.userError s!"pinnedSendMeasure: peer received {bytes} bytes, expected {expectedBytes}")
  if mode == "recv-fallback" then
    if sent != 0 then
      throw (IO.userError
        s!"pinnedSendMeasure: recv-fallback recorded {sent} successful reads, expected 0")
    IO.println s!"pinnedSendMeasure|n={n}|mode={mode}|sent=0|done=1"
  else
    IO.println s!"pinnedSendMeasure|n={n}|mode={mode}|sent={sent}|done=1"
  (← IO.getStdout).flush
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["measure", nStr, mode] =>
      try
        let n ← parseNat nStr
        match mode with
        | "recv-fast" | "recv-with-fast" | "recv-with-query-fast" =>
            runReceiveMeasure n mode
        | _ => runMeasure n mode
      catch err =>
        IO.eprintln s!"pinnedSendMeasure: setup failure: {err}"
        pure 2
  | _ =>
      IO.eprintln "usage: OWN9-measure measure <N> <mode>"
      pure 2

end PinnedOwnerLaneMeasure

public def main (args : List String) : IO UInt32 :=
  PinnedOwnerLaneMeasure.main args

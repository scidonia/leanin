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
@[extern "ol_peer_shutdown"] opaque peerShutdown (slot : UInt32) : IO UInt32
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

private def checkWarm (b : ByteArray) : Bool :=
  b.size == 1 && b.toList.all (fun x => x == (0x62 : UInt8))

private def routeReadSize (pc : Runtime.PinnedConn) (size : UInt64) :
    Runtime.Pinned (Except String (Option ByteArray)) :=
  Runtime.Pinned.handle
    (do
      let v ← Runtime.PinnedConn.recvOnDeliverRoute pc size
      pure (.ok v : Except String (Option ByteArray)))
    (fun e => pure (.error (errorText e) : Except String (Option ByteArray)))

private def recvQSize (pc : Runtime.PinnedConn) (size : UInt64) :
    Runtime.Pinned (Except String (Option (Option ByteArray))) :=
  Runtime.Pinned.handle
    (do
      let v ← Runtime.PinnedConn.recv? pc size
      pure (.ok v : Except String (Option (Option ByteArray))))
    (fun e => pure (.error (errorText e) : Except String (Option (Option ByteArray))))

private def withReadSize (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (size : UInt64) :
    Runtime.Pinned (Except String (Option (Option ByteArray))) :=
  Runtime.Pinned.handle
    (do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := size, deadline := none, stop := none }
      match r with
      | .ok shape => pure (.ok shape)
      | .error e => pure (.error (netText e)))
    (fun e => pure (.error (errorText e)))

private def recvWithQAsync (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (size : UInt64) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error (Option (Option ByteArray))) :=
  awaitEAsync (Runtime.PinnedConn.recvWith? pc clock
    { size := size, deadline := none, stop := none })

private partial def queryReadsLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    Nat → Nat → LeanIn.Task.EAsync IO.Error (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← recvWithQAsync pc clock 8
      match r with
      | .ok (some (some b)) =>
          if check8 b then queryReadsLoop pc clock k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-with-query-fast read returned unexpected bytes")
      | .ok (some none) =>
          pure (.error "pinnedSendMeasure: recv-with-query-fast read reached EOF early")
      | .ok none =>
          pure (.error "pinnedSendMeasure: recv-with-query-fast read timed out")
      | .error e => pure (.error (netText e))

private def queryWarmLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    LeanIn.Task.EAsync IO.Error (Except String Nat) := do
  let r ← recvWithQAsync pc clock 1
  match r with
  | .ok (some (some b)) =>
      if checkWarm b then pure (.ok 0)
      else pure (.error "pinnedSendMeasure: recv-with-query-fast warm-up returned unexpected bytes")
  | .ok (some none) =>
      pure (.error "pinnedSendMeasure: recv-with-query-fast warm-up reached EOF")
  | .ok none =>
      pure (.error "pinnedSendMeasure: recv-with-query-fast warm-up timed out")
  | .error e => pure (.error (netText e))

private def queryLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (n : Nat) : LeanIn.Task.EAsync IO.Error (Except String Nat) := do
  let w ← queryWarmLoop pc clock
  match w with
  | .ok 0 => queryReadsLoop pc clock n 0
  | .ok _ => pure (.error "pinnedSendMeasure: recv-with-query-fast warm-up count unexpected")
  | .error msg => pure (.error msg)

private def recvAsyncAsync (pc : Runtime.PinnedConn) (size : UInt64) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error (Option ByteArray)) :=
  awaitEAsync (Runtime.PinnedConn.recvAsync pc size)

private partial def asyncReadsLoop (pc : Runtime.PinnedConn) :
    Nat → Nat → LeanIn.Task.EAsync IO.Error (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← recvAsyncAsync pc 8
      match r with
      | .ok (some b) =>
          if check8 b then asyncReadsLoop pc k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-async-fast read returned unexpected bytes")
      | .ok none =>
          pure (.error "pinnedSendMeasure: recv-async-fast read reached EOF early")
      | .error e => pure (.error (netText e))

private def asyncWarmLoop (pc : Runtime.PinnedConn) :
    LeanIn.Task.EAsync IO.Error (Except String Nat) := do
  let r ← recvAsyncAsync pc 1
  match r with
  | .ok (some b) =>
      if checkWarm b then pure (.ok 0)
      else pure (.error "pinnedSendMeasure: recv-async-fast warm-up returned unexpected bytes")
  | .ok none =>
      pure (.error "pinnedSendMeasure: recv-async-fast warm-up reached EOF")
  | .error e => pure (.error (netText e))

private def asyncLoop (pc : Runtime.PinnedConn) (n : Nat) :
    LeanIn.Task.EAsync IO.Error (Except String Nat) := do
  let w ← asyncWarmLoop pc
  match w with
  | .ok 0 => asyncReadsLoop pc n 0
  | .ok _ => pure (.error "pinnedSendMeasure: recv-async-fast warm-up count unexpected")
  | .error msg => pure (.error msg)

private async def compiledWithWarm (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock) : Nat := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 1, deadline := none, stop := none }))
  match r with
  | .ok (some (some b)) =>
      if checkWarm b then return 1
      else throw (IO.userError "pinnedSendMeasure: recv-compiled-with-fast warm-up returned unexpected bytes")
  | .ok (some none) =>
      throw (IO.userError "pinnedSendMeasure: recv-compiled-with-fast warm-up reached EOF")
  | .ok none =>
      throw (IO.userError "pinnedSendMeasure: recv-compiled-with-fast warm-up timed out")
  | .error e =>
      throw (IO.userError s!"pinnedSendMeasure: recv-compiled-with-fast warm-up failed: {netText e}")

private async def compiledWithReadsLoop (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) (total : Nat) (i : Nat) : Nat := do
  if i < total then
    let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
      await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvWith? c clock controls))
    match r with
    | .ok (some (some b)) =>
        if check8 b then
          let i := i + 1
          recurse
        else
          throw (IO.userError "pinnedSendMeasure: recv-compiled-with-fast read returned unexpected bytes")
    | .ok (some none) =>
        throw (IO.userError "pinnedSendMeasure: recv-compiled-with-fast read reached EOF early")
    | .ok none =>
        throw (IO.userError "pinnedSendMeasure: recv-compiled-with-fast read timed out")
    | .error e =>
        throw (IO.userError s!"pinnedSendMeasure: recv-compiled-with-fast read failed: {netText e}")
  else
    return i

private async def compiledWithLoop (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) (total : Nat) : Nat := do
  let _warm : Nat := await (compiledWithWarm.run c push clock)
  let got : Nat := await (compiledWithReadsLoop.run c push clock controls total 0)
  return got

private async def compiledAsyncWarm (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) : Nat := do
  let r : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 1))
  match r with
  | .ok (some b) =>
      if checkWarm b then return 1
      else throw (IO.userError "pinnedSendMeasure: recv-compiled-async-fast warm-up returned unexpected bytes")
  | .ok none =>
      throw (IO.userError "pinnedSendMeasure: recv-compiled-async-fast warm-up reached EOF")
  | .error e =>
      throw (IO.userError s!"pinnedSendMeasure: recv-compiled-async-fast warm-up failed: {netText e}")

private async def compiledAsyncReadsLoop (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (total : Nat) (i : Nat) : Nat := do
  if i < total then
    let r : Except LeanIn.Net.Error (Option ByteArray) :=
      await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 8))
    match r with
    | .ok (some b) =>
        if check8 b then
          let i := i + 1
          recurse
        else
          throw (IO.userError "pinnedSendMeasure: recv-compiled-async-fast read returned unexpected bytes")
    | .ok none =>
        throw (IO.userError "pinnedSendMeasure: recv-compiled-async-fast read reached EOF early")
    | .error e =>
        throw (IO.userError s!"pinnedSendMeasure: recv-compiled-async-fast read failed: {netText e}")
  else
    return i

private async def compiledAsyncLoop (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (total : Nat) : Nat := do
  let _warm : Nat := await (compiledAsyncWarm.run c push)
  let got : Nat := await (compiledAsyncReadsLoop.run c push total 0)
  return got

private def checkResult (what : String) (r : Except IO.Error (Except String Nat))
    (n : Nat) : Runtime.Pinned (Except String Nat) :=
  match r with
  | .error e => pure (.error (errorText e))
  | .ok (.error msg) => pure (.error msg)
  | .ok (.ok got) =>
      if got == n then pure (.ok got)
      else pure (.error s!"pinnedSendMeasure: {what} received {got} reads, expected {n}")

private partial def routeRecvLoop (pc : Runtime.PinnedConn) :
    Nat → Nat → Runtime.Pinned (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← routeReadSize pc 8
      match r with
      | .ok (some b) =>
          if check8 b then routeRecvLoop pc k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-fast read returned unexpected bytes")
      | .ok none => pure (.error "pinnedSendMeasure: recv-fast read reached EOF early")
      | .error msg => pure (.error msg)

private partial def recvQRecvLoop (pc : Runtime.PinnedConn) :
    Nat → Nat → Runtime.Pinned (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← recvQSize pc 8
      match r with
      | .ok (some (some b)) =>
          if check8 b then recvQRecvLoop pc k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-q-fast read returned unexpected bytes")
      | .ok (some none) => pure (.error "pinnedSendMeasure: recv-q-fast read reached EOF early")
      | .ok none => pure (.error "pinnedSendMeasure: recv-q-fast read timed out")
      | .error msg => pure (.error msg)

private partial def withRecvLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    Nat → Nat → Runtime.Pinned (Except String Nat)
  | 0, got => pure (.ok got)
  | k + 1, got => do
      let r ← withReadSize pc clock 8
      match r with
      | .ok (some (some b)) =>
          if check8 b then withRecvLoop pc clock k (got + 1)
          else pure (.error "pinnedSendMeasure: recv-with-fast read returned unexpected bytes")
      | .ok (some none) => pure (.error "pinnedSendMeasure: recv-with-fast read reached EOF early")
      | .ok none => pure (.error "pinnedSendMeasure: recv-with-fast read timed out")
      | .error msg => pure (.error msg)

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

private def recvModeBody (e : Sched.Executor LeanIn.Task.Item 256) (clock : Runtime.Clock)
    (mode : String) (n : Nat) (pc : Runtime.PinnedConn) :
    Runtime.Pinned (Except String Nat) := do
  match mode with
  | "recv-fast" => do
      let w ← routeReadSize pc 1
      match w with
      | .ok (some b) =>
          if checkWarm b then routeRecvLoop pc n 0
          else pure (.error "pinnedSendMeasure: recv-fast warm-up returned unexpected bytes")
      | .ok none => pure (.error "pinnedSendMeasure: recv-fast warm-up reached EOF")
      | .error msg => pure (.error msg)
  | "recv-q-fast" => do
      let w ← recvQSize pc 1
      match w with
      | .ok (some (some b)) =>
          if checkWarm b then recvQRecvLoop pc n 0
          else pure (.error "pinnedSendMeasure: recv-q-fast warm-up returned unexpected bytes")
      | .ok (some none) => pure (.error "pinnedSendMeasure: recv-q-fast warm-up reached EOF")
      | .ok none => pure (.error "pinnedSendMeasure: recv-q-fast warm-up timed out")
      | .error msg => pure (.error msg)
  | "recv-with-fast" => do
      let w ← withReadSize pc clock 1
      match w with
      | .ok (some (some b)) =>
          if checkWarm b then withRecvLoop pc clock n 0
          else pure (.error "pinnedSendMeasure: recv-with-fast warm-up returned unexpected bytes")
      | .ok (some none) => pure (.error "pinnedSendMeasure: recv-with-fast warm-up reached EOF")
      | .ok none => pure (.error "pinnedSendMeasure: recv-with-fast warm-up timed out")
      | .error msg => pure (.error msg)
  | "recv-with-query-fast" => do
      let r ← (Runtime.PinnedConn.route pc).run
        (fun pc' => queryLoop pc' clock n)
      checkResult mode r n
  | "recv-async-fast" => do
      let r ← (Runtime.PinnedConn.route pc).run
        (fun pc' => asyncLoop pc' n)
      checkResult mode r n
  | "recv-compiled-with-fast" => do
      let r ← (Runtime.PinnedConn.route pc).run
        (fun pc' => compiledWithLoop pc' (Runtime.sharedPush e) clock
          { size := 8, deadline := none, stop := none } n)
      match r with
      | .error err => pure (.error (errorText err))
      | .ok got =>
          if got == n then pure (.ok got)
          else pure (.error s!"pinnedSendMeasure: {mode} received {got} reads, expected {n}")
  | "recv-compiled-async-fast" => do
      let r ← (Runtime.PinnedConn.route pc).run
        (fun pc' => compiledAsyncLoop pc' (Runtime.sharedPush e) n)
      match r with
      | .error err => pure (.error (errorText err))
      | .ok got =>
          if got == n then pure (.ok got)
          else pure (.error s!"pinnedSendMeasure: {mode} received {got} reads, expected {n}")
  | _ => pure (.error "pinnedSendMeasure: unknown receive mode")

private def runReceiveMeasure (n : Nat) (mode : String) : IO UInt32 := do
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedSendMeasure: peer listener did not bind")
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let addr := Runtime.loopback port.toUInt16
  let gateEv ← Event.new
  let payload := String.mk (List.replicate 8192 'b')
  let sentCell ← Std.Mutex.new (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Nat) := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let ok ← peerWrite 0 payload
      if ok != 1 then throw (IO.userError "pinnedSendMeasure: peer write failed")
      let shut ← peerShutdown 0
      if shut != 1 then throw (IO.userError "pinnedSendMeasure: peer shutdown failed")
      Event.signal gateEv
      pure ())
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gateEv)
    let res ← recvModeBody e clock mode n pc
    match res with
    | .ok got => pure (.ok got)
    | .error msg => throw (IO.userError msg)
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
  let _ ← peerClose 0
  let sentOpt : Option Nat ← sentCell.atomically do pure (← get)
  let sent ← match sentOpt with
    | some k => pure k
    | none => throw (IO.userError "pinnedSendMeasure: no receive count recorded")
  if sent != n then
    throw (IO.userError s!"pinnedSendMeasure: received {sent} reads, expected {n}")
  IO.println s!"pinnedSendMeasure|n={n}|mode={mode}|sent={sent}|done=1"
  (← IO.getStdout).flush
  pure 0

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
        | "recv-fast" | "recv-q-fast" | "recv-with-fast" | "recv-with-query-fast"
        | "recv-async-fast" | "recv-compiled-with-fast" | "recv-compiled-async-fast" =>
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

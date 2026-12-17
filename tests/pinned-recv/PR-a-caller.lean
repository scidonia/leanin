module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor

open LeanIn

@[extern "pr_peer_start"] opaque prPeerStart : IO UInt32
@[extern "pr_peer_write"] opaque prPeerWrite (pair : UInt32) (text : String) : IO UInt32
@[extern "pr_peer_shutdown"] opaque prPeerShutdown (pair : UInt32) : IO UInt32
@[extern "pr_peer_close"] opaque prPeerClose (pair : UInt32) : IO UInt32

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def errorDetail (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private structure Obs where
  count : Nat := 0
  cls   : String := "none"
  hex   : String := ""
  len   : Nat := 0
  dhex  : String := ""
  dlen  : Nat := 0
deriving Inhabited

private def readObs (st : Std.Mutex Obs) : IO Obs :=
  st.atomically do pure (← get)

private def mkResume (push : LeanIn.Task.Item → BaseIO Unit) (st : Std.Mutex Obs)
    (cell : LeanIn.Task.Join Unit) :
    Option (Except IO.Error (Option ByteArray)) → IO Unit :=
  fun r => do
    let cls := match r with
      | none                => "none"
      | some (.ok (some _)) => "data"
      | some (.ok none)     => "eof"
      | some (.error _)     => "error"
    let (hx, ln, dhx, dl) := match r with
      | some (.ok (some b)) => (hexBytes b, b.size, "", 0)
      | some (.error err) =>
          let s := errorDetail err
          ("", 0, hexBytes s.toUTF8, s.toUTF8.size)
      | _ => ("", 0, "", 0)
    let first ← st.atomically do
      let o ← get
      let first := o.count == 0
      set { o with
            count := o.count + 1
            cls   := if first then cls else o.cls
            hex   := if first then hx else o.hex
            len   := if first then ln else o.len
            dhex  := if first then dhx else o.dhex
            dlen  := if first then dl else o.dlen }
      pure first
    if first then
      LeanIn.Task.Join.resolveFirst cell push ()

private def awaitJoin (lp : Runtime.Io.CarrierLoop)
    (e : Sched.Executor LeanIn.Task.Item 256)
    (cell : LeanIn.Task.Join Unit) (cancel : LeanIn.Task.Cancel) : IO Unit := do
  let _ ← Runtime.runOn lp e
    (LeanIn.Task.Async.await (LeanIn.Task.Task.mk cell cancel))
  pure ()

private def armMarker (e : Sched.Executor LeanIn.Task.Item 256)
    (hc : Runtime.HarnessClock) (ms : Nat) : IO (LeanIn.Task.Join Unit × LeanIn.Task.Cancel) := do
  let cell ← LeanIn.Task.Join.new
  let waitCancel ← LeanIn.Task.Cancel.new
  let timerCancel ← LeanIn.Task.Cancel.new
  let clock := Runtime.HarnessClock.clock hc
  clock.schedule (Std.Time.Millisecond.Offset.ofNat ms) timerCancel
    (LeanIn.Task.Join.resolveFirst cell (Runtime.sharedPush e) ())
  pure (cell, waitCancel)

private def silentMarker (hc : Runtime.HarnessClock) (ms : Nat) : IO Unit := do
  let timerCancel ← LeanIn.Task.Cancel.new
  let clock := Runtime.HarnessClock.clock hc
  clock.schedule (Std.Time.Millisecond.Offset.ofNat ms) timerCancel (pure ())

private def advanceTo (hc : Runtime.HarnessClock) (what : String) : IO Unit := do
  let moved ← Runtime.HarnessClock.advance hc
  unless moved do
    throw (IO.userError s!"{what}: the harness clock had no pending deadline to advance to")

private def runEpisodes (lp : Runtime.Io.CarrierLoop) (port : UInt16) : IO String := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  -- Install the harness clock on this carrier loop's wheel with a deadline far beyond every episode.
  let dummyCancel ← LeanIn.Task.Cancel.new
  clock.schedule (600000 : Std.Time.Millisecond.Offset) dummyCancel (pure ())

  let openConn : IO Runtime.Conn := do
    match ← Runtime.runOn lp e (Runtime.Io.connect (Runtime.loopback port) 5000) with
    | .ok c => pure c
    | .error err => throw (IO.userError s!"connect: {err}")

  -- Episode 1: peer data before expiry; requested size 64, payload shorter than the request.
  let c0 ← openConn
  let obs0 ← Std.Mutex.new ({} : Obs)
  let cell0 ← LeanIn.Task.Join.new
  let wait0 ← LeanIn.Task.Cancel.new
  let _ ← Runtime.Io.recvStallWithdrawable c0 (60000 : Std.Time.Millisecond.Offset) 64
    (mkResume (Runtime.sharedPush e) obs0 cell0)
  unless (← prPeerWrite 0 "pr-a-short") == 1 do
    throw (IO.userError "peer write data payload")
  awaitJoin lp e cell0 wait0
  let o0 ← readObs obs0

  -- Episode 2: clean EOF from the peer.
  let c1 ← openConn
  let obs1 ← Std.Mutex.new ({} : Obs)
  let cell1 ← LeanIn.Task.Join.new
  let wait1 ← LeanIn.Task.Cancel.new
  let _ ← Runtime.Io.recvStallWithdrawable c1 (60000 : Std.Time.Millisecond.Offset) 64
    (mkResume (Runtime.sharedPush e) obs1 cell1)
  unless (← prPeerShutdown 1) == 1 do
    throw (IO.userError "peer shutdown for clean EOF")
  awaitJoin lp e cell1 wait1
  let o1 ← readObs obs1

  -- Episode 3: silent peer, harness wheel advanced to the stall deadline; sweep expiry is `none`.
  let c2 ← openConn
  let obs2 ← Std.Mutex.new ({} : Obs)
  let cell2 ← LeanIn.Task.Join.new
  let wait2 ← LeanIn.Task.Cancel.new
  silentMarker hc 10
  let _ ← Runtime.Io.recvStallWithdrawable c2 (10 : Std.Time.Millisecond.Offset) 64
    (mkResume (Runtime.sharedPush e) obs2 cell2)
  advanceTo hc "sweep expiry"
  awaitJoin lp e cell2 wait2
  let o2Sweep ← readObs obs2
  -- A later wheel advance alone must not resume it a second time.
  let (m2a, m2aw) ← armMarker e hc 5
  advanceTo hc "sweep later advance"
  awaitJoin lp e m2a m2aw
  let o2Adv ← readObs obs2
  -- A late native completion after expiry must not resume it either.
  unless (← prPeerWrite 2 "late-sweep") == 1 do
    throw (IO.userError "peer write late after sweep")
  let (m2b, m2bw) ← armMarker e hc 5
  advanceTo hc "sweep late completion"
  awaitJoin lp e m2b m2bw
  let o2Late ← readObs obs2

  -- Episode 4: parked read withdrawn; withdraw is idempotent, never resumes, and a later wheel
  -- advance and late native completion leave the resume count unchanged.
  let c3 ← openConn
  let obs3 ← Std.Mutex.new ({} : Obs)
  let cell3 ← LeanIn.Task.Join.new
  let wait3 ← LeanIn.Task.Cancel.new
  let (m3, m3w) ← armMarker e hc 10
  let w3 ← Runtime.Io.recvStallWithdrawable c3 (10 : Std.Time.Millisecond.Offset) 64
    (mkResume (Runtime.sharedPush e) obs3 cell3)
  w3
  let o3Imm ← readObs obs3
  w3
  let o3Rep ← readObs obs3
  advanceTo hc "withdraw sweep"
  awaitJoin lp e m3 m3w
  let o3Sweep ← readObs obs3
  unless (← prPeerWrite 3 "late-after-withdraw") == 1 do
    throw (IO.userError "peer write late after withdrawal")
  let (m3b, m3bw) ← armMarker e hc 5
  advanceTo hc "withdraw late completion"
  awaitJoin lp e m3b m3bw
  let o3Late ← readObs obs3
  let (m3c, m3cw) ← armMarker e hc 5
  advanceTo hc "withdraw later sweep"
  awaitJoin lp e m3c m3cw
  let o3Later ← readObs obs3

  -- Episode 5: exact-slot relation on one connection. Read A (10 ms) is withdrawn while read B
  -- (20 ms) stays live; the 10 ms advance cannot resume A or erase B, and the 20 ms advance sweeps B
  -- exactly once.
  let c4 ← openConn
  let obsA ← Std.Mutex.new ({} : Obs)
  let cellA ← LeanIn.Task.Join.new
  let waitA ← LeanIn.Task.Cancel.new
  let obsB ← Std.Mutex.new ({} : Obs)
  let cellB ← LeanIn.Task.Join.new
  let waitB ← LeanIn.Task.Cancel.new
  let (m10, m10w) ← armMarker e hc 10
  let (m20, m20w) ← armMarker e hc 20
  let wA ← Runtime.Io.recvStallWithdrawable c4 (10 : Std.Time.Millisecond.Offset) 64
    (mkResume (Runtime.sharedPush e) obsA cellA)
  let _wB ← Runtime.Io.recvStallWithdrawable c4 (20 : Std.Time.Millisecond.Offset) 64
    (mkResume (Runtime.sharedPush e) obsB cellB)
  wA
  wA
  let aBefore ← readObs obsA
  advanceTo hc "exact-slot first advance"
  awaitJoin lp e m10 m10w
  let oA1 ← readObs obsA
  let oB1 ← readObs obsB
  advanceTo hc "exact-slot second advance"
  awaitJoin lp e m20 m20w
  let oB2 ← readObs obsB
  let oA2 ← readObs obsA

  -- Episode 6: public refusal route. A connection is created on a carrier loop that is then retired;
  -- calling the public receive on the retained connection yields the loop-gone refusal and an inert
  -- withdraw action.
  let refusalConn ← IO.wait (← IO.asTask (do
      Runtime.withCarrierLoop fun lp2 => do
        let e2 ← Sched.Executor.new LeanIn.Task.Item 256 1
        Runtime.runOn lp2 e2 (Runtime.Io.connect (Runtime.loopback port) 5000))
    _root_.Task.Priority.dedicated)
  let c5 ← match refusalConn with
    | .ok (.ok c) => pure c
    | .ok (.error err) => throw (IO.userError s!"refusal connect: {err}")
    | .error err => throw (IO.userError s!"refusal carrier: {err}")
  let obsR ← Std.Mutex.new ({} : Obs)
  let cellR ← LeanIn.Task.Join.new
  let wR ← Runtime.Io.recvStallWithdrawable c5 (10 : Std.Time.Millisecond.Offset) 64
    (mkResume (fun _ => pure ()) obsR cellR)
  let oRImm ← readObs obsR
  wR
  wR
  let oRRep ← readObs obsR

  return s!"record:pinnedRecv|case=PR-a" ++
    s!"|dataCount={o0.count}|dataClass={o0.cls}|dataHex={o0.hex}|dataLen={o0.len}|dataSize=64" ++
    s!"|eofCount={o1.count}|eofClass={o1.cls}" ++
    s!"|sweepCount={o2Sweep.count}|sweepClass={o2Sweep.cls}" ++
    s!"|sweepAfterAdvanceCount={o2Adv.count}|sweepAfterLateCount={o2Late.count}" ++
    s!"|withdrawImmediateCount={o3Imm.count}|withdrawRepeatCount={o3Rep.count}" ++
    s!"|withdrawSweepCount={o3Sweep.count}|withdrawLateCount={o3Late.count}" ++
    s!"|withdrawLaterSweepCount={o3Later.count}" ++
    s!"|slotACount={aBefore.count}|slotAAfterFirstAdvance={oA1.count}" ++
    s!"|slotBAfterFirstAdvance={oB1.count}|slotBCount={oB2.count}|slotBClass={oB2.cls}" ++
    s!"|slotALater={oA2.count}" ++
    s!"|refusalRoute=retired-loop|refusalCount={oRImm.count}|refusalClass={oRImm.cls}" ++
    s!"|refusalDetailLen={oRImm.dlen}|refusalRepeatCount={oRRep.count}|done=1"

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["PR-a"] =>
      let port ← prPeerStart
      if port == 0 then
        IO.eprintln "setup: peer listener did not bind"
        return 2
      try
        let line ← Runtime.withCarrierLoop fun lp => runEpisodes lp port.toUInt16
        IO.println line
        return 0
      catch e =>
        IO.eprintln s!"setup: {e}"
        return 2
  | _ =>
      IO.eprintln "usage: PR-a"
      return 2

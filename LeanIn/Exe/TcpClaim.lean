module

import LeanIn
import LeanIn.Net.Tcp
import LeanIn.Task.Sync

/-! `lake exe tcpClaim <case> <port>`: exercise `Tcp.Client.claim` through its public surface.

The cases are the branches the handoff contract names: a claim refused while a receive or a write is admitted, a
second claim on a claimed client, a claim on a closed or shut-down client, and the operations a claimed client
refuses. Each run prints one `tcpClaim|…` line whose fields the shell fixture asserts; a fixture that does not
hold exits nonzero.

The fixture for every case is a local Python peer that accepts the states the case needs (a silent held
connection, a peer that never reads, or an echo).
-/

open LeanIn

namespace TcpClaim

private def say (line : String) : Task.EAsync IO.Error Unit :=
  Task.EAsync.ofAsync (Task.Async.ofIO (IO.println line))

private def netErrorName : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

/-- A `Net.Error` computation as an `IO.Error` one, keeping the whole result so a case can name the constructor
it observed. -/
private def captureNet (a : Task.EAsync LeanIn.Net.Error α) :
    Task.EAsync IO.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def connect (port : UInt16) : Task.EAsync IO.Error Net.Tcp.Client :=
  Net.Tcp.connect (Runtime.loopback port) 5000

/-- The claim's outcome as the one word a contract field carries. -/
private def claimWord (r : Except LeanIn.Net.Error α) : String :=
  match r with
  | .ok _ => "ok"
  | .error e => netErrorName e

/-- Run one operation and report whether it was admitted or refused, without failing the program. -/
private def outcome (a : Task.EAsync IO.Error α) : Task.EAsync IO.Error String :=
  try
    let _ ← a
    return "ok"
  catch _ =>
    return "refused"

/-- The control every branch carries: a claim on an idle connection of its own must succeed, so a `busy` or
`closed` on the target is the target's state rather than a claim that never works. -/
private def controlClaim (port : UInt16) : Task.EAsync IO.Error String := do
  let c ← connect port
  let r ← captureNet (Net.Tcp.claim c)
  let word := claimWord r
  let _ ← outcome (Net.Tcp.close c)
  return word

private def secondClaim (port : UInt16) : Task.EAsync IO.Error Unit := do
  let control ← controlClaim port
  let c ← connect port
  let first ← captureNet (Net.Tcp.claim c)
  let second ← captureNet (Net.Tcp.claim c)
  say s!"tcpClaim|case=second-claim|control={control}|first={claimWord first}|second={claimWord second}"
  let _ ← outcome (Net.Tcp.close c)

private def readBusy (port : UInt16) : Task.EAsync IO.Error Unit := do
  let control ← controlClaim port
  -- The second connection is the target. The fixture holds both open and silent.
  let c ← connect port
  let started ← Task.EAsync.ofAsync (Task.Async.ofIO (Task.Sync.Channel.new Unit 1))
  let reader : Task.EAsync IO.Error Unit := do
    match ← Task.EAsync.ofAsync (started.send ()) with
    | .sent => pure ()
    | .closed => throw (IO.userError "tcpClaim: the signal channel closed")
    | .full => throw (IO.userError "tcpClaim: the signal channel was full")
    let _ ← Net.Tcp.recv c 4096
    pure ()
  let h : Task.Task (Except IO.Error Unit) ← Task.EAsync.ofAsync (Task.Async.spawn reader)
  match ← Task.EAsync.ofAsync (started.recv) with
  | .value () => pure ()
  | .closed => throw (IO.userError "tcpClaim: the signal channel closed")
  | .empty => throw (IO.userError "tcpClaim: the signal channel was empty")
  let claimed ← captureNet (Net.Tcp.claim c)
  say s!"tcpClaim|case=read-busy|control={control}|claim={claimWord claimed}"
  let _ ← outcome (Net.Tcp.close c)
  let _ := h

private def writeBusy (port : UInt16) : Task.EAsync IO.Error Unit := do
  let control ← controlClaim port
  let c ← connect port
  let started ← Task.EAsync.ofAsync (Task.Async.ofIO (Task.Sync.Channel.new Unit 1))
  -- Larger than any kernel socket buffer, and the fixture never reads, so the admitted write cannot complete.
  let huge : ByteArray := ByteArray.mk (Array.replicate (16 * 1024 * 1024) (0 : UInt8))
  let writer : Task.EAsync IO.Error Unit := do
    match ← Task.EAsync.ofAsync (started.send ()) with
    | .sent => pure ()
    | .closed => throw (IO.userError "tcpClaim: the signal channel closed")
    | .full => throw (IO.userError "tcpClaim: the signal channel was full")
    let _ ← Net.Tcp.sendAll c #[huge]
    pure ()
  let h : Task.Task (Except IO.Error Unit) ← Task.EAsync.ofAsync (Task.Async.spawn writer)
  match ← Task.EAsync.ofAsync (started.recv) with
  | .value () => pure ()
  | .closed => throw (IO.userError "tcpClaim: the signal channel closed")
  | .empty => throw (IO.userError "tcpClaim: the signal channel was empty")
  let claimed ← captureNet (Net.Tcp.claim c)
  say s!"tcpClaim|case=write-busy|control={control}|claim={claimWord claimed}"
  let _ ← outcome (Net.Tcp.close c)
  let _ := h

private def closedAfterClose (port : UInt16) : Task.EAsync IO.Error Unit := do
  let control ← controlClaim port
  let c ← connect port
  let firstClose ← outcome (Net.Tcp.close c)
  let secondClose ← outcome (Net.Tcp.close c)
  let claimed ← captureNet (Net.Tcp.claim c)
  say s!"tcpClaim|case=closed-after-close|control={control}|close1={firstClose}|close2={secondClose}|claim={claimWord claimed}"

private def closedAfterShutdown (port : UInt16) : Task.EAsync IO.Error Unit := do
  let control ← controlClaim port
  let c ← connect port
  let shut ← outcome (Net.Tcp.shutdown c)
  let claimed ← captureNet (Net.Tcp.claim c)
  say s!"tcpClaim|case=closed-after-shutdown|control={control}|shutdown={shut}|claim={claimWord claimed}"

private def refusedAfterClaim (port : UInt16) : Task.EAsync IO.Error Unit := do
  -- The control performs the same four operations on an unclaimed client, so the refusals below are the claim's
  -- effect rather than operations that never work.
  let cc ← connect port
  let cRecv ← outcome (Net.Tcp.recv cc 4096)
  let cSend ← outcome (Net.Tcp.send cc "c".toUTF8)
  let cSendAll ← outcome (Net.Tcp.sendAll cc #["c".toUTF8])
  let cShut ← outcome (Net.Tcp.shutdown cc)
  -- No `close` after `shutdown`: the shim's drain-on-close waits for a read callback, and this control has
  -- stopped issuing reads. The socket is closed by the runtime's own teardown.
  pure ()
  let c ← connect port
  let claimed ← captureNet (Net.Tcp.claim c)
  let tRecv ← outcome (Net.Tcp.recv c 4096)
  let tSend ← outcome (Net.Tcp.send c "t".toUTF8)
  let tSendAll ← outcome (Net.Tcp.sendAll c #["t".toUTF8])
  let tShut ← outcome (Net.Tcp.shutdown c)
  let close1 ← outcome (Net.Tcp.close c)
  let close2 ← outcome (Net.Tcp.close c)
  let control := s!"{cRecv},{cSend},{cSendAll},{cShut}"
  let target := s!"{tRecv},{tSend},{tSendAll},{tShut}"
  say s!"tcpClaim|case=refused-after-claim|claim={claimWord claimed}|control={control}|target={target}|close={close1},{close2}"

end TcpClaim

open TcpClaim

public def main (args : List String) : IO UInt32 := do
  let (mode, port) : String × UInt16 :=
    match args with
    | m :: p :: _ => (m, (p.toNat?.getD 0).toUInt16)
    | [m] => (m, 0)
    | [] => ("", 0)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.EAsync IO.Error Unit :=
    match mode with
    | "second-claim" => secondClaim port
    | "read-busy" => readBusy port
    | "write-busy" => writeBusy port
    | "closed-after-close" => closedAfterClose port
    | "closed-after-shutdown" => closedAfterShutdown port
    | "refused-after-claim" => refusedAfterClaim port
    | other => throw (IO.userError s!"tcpClaim: unknown case {other}")
  let outcome : Except IO.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
    IO.eprintln s!"tcpClaim|error={err}"
    return 1

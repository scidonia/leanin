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
* `close <port>` — a parked read and a parked write both complete within the fixture's bound after `close`.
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

private def toNet {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v    => .ok v
    | .error e => .error (.io (toString e))) ctx') ctx⟩

private def ioNet {α : Type} (act : IO α) : LeanIn.Task.EAsync LeanIn.Net.Error α :=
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

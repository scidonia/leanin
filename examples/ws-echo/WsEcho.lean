module

import LeanIn
import LeanIn.Net.WebSocket
import LeanIn.Net.Tls
import LeanIn.Net.Tcp

/-!
# `wsEcho` — the `ws://` and `wss://` binary-echo example

`wsEcho ws <port>` dials `ws://127.0.0.1:<port>/` through the TCP transport. `wsEcho wss <port> <caFile>` also
dials TCP first, upgrades the same socket with `Tls.start` using the PEM authority named by `<caFile>`, and runs
the same upgrade and message layer over the TLS stream's `Transport`.

Both carriers send one 262-byte binary message — every byte value followed by `leanin` — read the echo, compare
the received array with the sent array, and close. Each run prints one `wsEcho|` line and exits 0 only when the
echo is byte-for-byte equal and the close completed. A negative result is the client's own assertion failure, not
a setup error.

`wsEcho failSend <port>` is fixture scaffolding, not a carrier: it upgrades a `ws` connection normally and then
fails the binary frame's write with a fixed transport cause, so `run.sh` can observe that the send-error branch
still closes the connection. Readers use `ws` and `wss`; `run.sh failSend` owns this mode.

The peers are `examples/ws-echo/peer.py`; `examples/ws-echo/run.sh` starts them, generates the CA through
`tests/tls-fixture.sh`, and requires both the client's and the peer's observations. Exact commands are in
`examples/ws-echo/README.md`.
-/

open LeanIn
open LeanIn.Net
open LeanIn.Net.WebSocket

private def sayA (line : String) : Task.Async Unit :=
  Task.Async.ofIO (IO.println line)

/-- The underlying `Except` of a transport computation, so each step reports the constructor it observed. -/
private def captureE {ε α : Type} (a : Task.EAsync ε α) : Task.Async (Except ε α) := a

private def netWord : LeanIn.Net.Error → String
  | .connect m => s!"connect|{m}"
  | .dns m => s!"dns|{m}"
  | .deadline => "deadline|"
  | .cancelled => "cancelled|"
  | .busy => "busy|"
  | .closed => "closed|"
  | .io m => s!"io|{m}"

private def tlsWord : LeanIn.Net.Tls.Error → String
  | .connect m => s!"connect|{m}"
  | .timeout => "timeout|"
  | .io m => s!"io|{m}"

private def outcomeWord : CloseOutcome → String
  | .peerClosed => "peerClosed"
  | .bounded => "bounded"

private def hex (b : ByteArray) : String :=
  let digits := "0123456789abcdef".toList.toArray
  String.join (b.toList.map fun x =>
    let hi := digits[(x.toNat >>> 4) &&& 15]!
    let lo := digits[x.toNat &&& 15]!
    String.ofList [hi, lo])

/-- Every byte value followed by `leanin`: a truncation, a chunk boundary, or a one-byte slip is visible on either
side of the exchange, and the frame uses the 16-bit length encoding. -/
private def binaryPayload : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for i in [0:256] do out := out.push i.toUInt8
  for c in "leanin".toUTF8.toList do out := out.push c
  return out

/-- Close the upgraded client and report the close on its own: whether `WebSocket.close` returned an outcome,
and the label the printed line carries. A close failure keeps its cause rather than reading as an outcome. -/
private def closeReport {α : Type} (ws : Client α) : Task.Async (Bool × String) := do
  match ← captureE (WebSocket.close ws) with
  | .ok outcome => pure (true, outcomeWord outcome)
  | .error err => pure (false, s!"error({err.describe})")

/-- Send the payload, read one message, close, and print one line. The result is 0 only for an exact binary echo
whose close also completed; the close is attempted on every path that reached an upgraded client, including a
failed send, whose error stays on the line beside the close's own result. -/
private def exchange {α : Type} (mode : String) (ws : Client α) : Task.Async UInt32 := do
  match ← captureE (WebSocket.sendBinary ws binaryPayload) with
  | .error err => do
      let (_, closeWord) ← closeReport ws
      sayA s!"wsEcho|{mode}|error={err.describe}|close={closeWord}"
      pure 1
  | .ok () =>
    let received ← captureE (WebSocket.recv ws)
    let (closeOk, closeWord) ← closeReport ws
    match received with
    | .ok (some (.binary got)) =>
      if got == binaryPayload then
        do
          sayA s!"wsEcho|{mode}|sent={binaryPayload.size}|echo=exact|close={closeWord}"
          pure (if closeOk then 0 else 1)
      else
        do
          sayA s!"wsEcho|{mode}|sent={binaryPayload.size}|echo=mismatch|got={hex got}|close={closeWord}"
          pure 1
    | .ok (some _) => do
        sayA s!"wsEcho|{mode}|echo=not-binary|close={closeWord}"
        pure 1
    | .ok none => do
        sayA s!"wsEcho|{mode}|echo=eof|close={closeWord}"
        pure 1
    | .error err => do
        sayA s!"wsEcho|{mode}|error={err.describe}|close={closeWord}"
        pure 1

/-- The `ws` client program over one transport: connect, upgrade, exchange. The injected-failure mode differs only
in the transport it hands to the upgrade, so the exchange and its teardown stay one shared path. -/
private def runWsOver (port : UInt16) (label : String) (carrier : Transport LeanIn.Net.Tcp.Client) :
    IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let authority := s!"127.0.0.1:{port}"
  let prog : Task.Async UInt32 := do
    match ← captureE (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)) with
    | .error err => do
        sayA s!"wsEcho|{label}|connect={netWord err}"
        pure 1
    | .ok tcp =>
      match ← captureE (WebSocket.connectOver carrier hooks clock tcp authority "/") with
      | .error err => do
          sayA s!"wsEcho|{label}|error={err.describe}"
          pure 1
      | .ok ws => exchange label ws
  let rc ← Runtime.run e prog
  Runtime.Io.stop
  return rc

/-- The `ws://` carrier: `Tcp.connectAddr` supplies the connection and `Tcp.transport` the byte transport. -/
private def runWs (port : UInt16) : IO UInt32 :=
  runWsOver port "ws" LeanIn.Net.Tcp.transport

/-- **The fixture's injected send failure.** A `ws` carrier identical to `Tcp.transport` except that a binary data
frame's write reports a fixed transport cause, so the exchange's send-error branch and the close it must attempt
run against a real peer with no peer reset and no timing race. The upgrade request and the close frame are written
normally: exactly one write fails, on the message the exchange sends. This is test scaffolding for
`run.sh failSend`; no carrier, default, or reader path constructs it. -/
private def failBinarySend (base : Transport LeanIn.Net.Tcp.Client) : Transport LeanIn.Net.Tcp.Client where
  recv := base.recv
  sendAll := fun conn bufs =>
    match bufs[0]? with
    | some bytes =>
      if bytes.size > 0 && ((bytes[0]!.toNat &&& 0x0F) == 0x2) then throw (.io "injected send failure")
      else base.sendAll conn bufs
    | none => base.sendAll conn bufs
  recv? := base.recv?
  close := base.close

/-- The test-only `failSend` mode: an ordinary `ws` upgrade over `failBinarySend`, labelled with the mode so its
failure line is never mistaken for a carrier result. -/
private def runFailSend (port : UInt16) : IO UInt32 :=
  runWsOver port "failSend" (failBinarySend LeanIn.Net.Tcp.transport)

/-- The `wss://` carrier: `Tls.start` takes the claimed TCP client and verifies the peer; the same
`WebSocket.connectOver` then runs over the TLS stream's transport. -/
private def runWss (port : UInt16) (ca : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let authority := s!"127.0.0.1:{port}"
  let prog : Task.Async UInt32 := do
    match ← captureE (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)) with
    | .error err => do
        sayA s!"wsEcho|wss|connect={netWord err}"
        pure 1
    | .ok tcp =>
      match ← captureE (LeanIn.Net.Tls.start tcp "127.0.0.1" { caFile := some ca }
          (Std.Time.Millisecond.Offset.ofNat 10000)) with
      | .error err => do
          sayA s!"wsEcho|wss|tls={tlsWord err}"
          pure 1
      | .ok stream =>
        let transport := LeanIn.Net.Tls.Stream.transport stream
        match ← captureE (WebSocket.connectOver transport hooks clock stream authority "/") with
        | .error err => do
            sayA s!"wsEcho|wss|error={err.describe}"
            pure 1
        | .ok ws => exchange "wss" ws
  let rc ← Runtime.run e prog
  Runtime.Io.stop
  return rc

private def parsePort? (s : String) : Option UInt16 :=
  match s.toNat? with
  | some n => if n ≤ 65535 then some n.toUInt16 else none
  | none => none

private def usage : IO UInt32 := do
  IO.eprintln "wsEcho: expected `wsEcho ws <port>`, `wsEcho wss <port> <caFile>`, or the fixture-only \
    `wsEcho failSend <port>`"
  return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["ws", port] =>
    match parsePort? port with
    | some p => runWs p
    | none => usage
  | ["wss", port, ca] =>
    match parsePort? port with
    | some p => runWss p ca
    | none => usage
  | ["failSend", port] =>
    match parsePort? port with
    | some p => runFailSend p
    | none => usage
  | _ => usage

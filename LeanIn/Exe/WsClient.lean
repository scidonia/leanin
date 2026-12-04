module

import LeanIn
import LeanIn.Net.WebSocket
import LeanIn.Net.Tls
import LeanIn.Net.Tcp
import LeanIn.Test.WebSocketScripted

/-! `wsClient scripted <mode>`: drive the generic WebSocket client over the scripted byte transport and print one
line per observed outcome. See `tests/websocket-client-contract.md`. -/

open LeanIn
open LeanIn.Net
open LeanIn.Net.WebSocket
open LeanIn.Test.WebSocketScripted

private abbrev WsAsync := Task.EAsync WebSocket.Error

private def say (line : String) : WsAsync Unit :=
  Task.EAsync.ofAsync (Task.Async.ofIO (IO.println line))

private def liftIO {α : Type} (act : IO α) : WsAsync α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- A transport failure mapped onto the WebSocket channel. -/
private def liftNet {α : Type} (a : Task.EAsync LeanIn.Net.Error α) : WsAsync α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v    => .ok v
    | .error e => .error (.transport e)) ctx') ctx⟩

private def hex (b : ByteArray) : String :=
  let digits := "0123456789abcdef".toList.toArray
  String.join (b.toList.map fun x =>
    let hi := digits[(x.toNat >>> 4) &&& 15]!
    let lo := digits[x.toNat &&& 15]!
    String.ofList [hi, lo])

private def closeText (payload : ByteArray) : String :=
  if payload.size < 2 then "none"
  else
    let code := (payload[0]!.toNat <<< 8) ||| payload[1]!.toNat
    let reason := String.fromUTF8! (payload.extract 2 payload.size)
    s!"{code}:{reason}"

private def outcomeText : CloseOutcome → String
  | .peerClosed => "peerClosed"
  | .bounded => "bounded"

private def runOneWith (plan : Fake) (maxMessage : Nat) (authority target : String)
    (body : Client Script → WsAsync Unit) : IO UInt32 := do
  let script ← Std.Mutex.new plan
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : WsAsync Unit := do
    let ws ← WebSocket.connectOver scriptTransport hooks clock script authority target maxMessage
    body ws
  let outcome : Except WebSocket.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  let st ← script.atomically do return (← get)
  match st.sentClose with
  | some payload => IO.println s!"wsClient|sentClose={closeText payload}"
  | none => pure ()
  match st.pongs.head? with
  | some payload => IO.println s!"wsClient|pongSent={String.fromUTF8! payload}"
  | none => pure ()
  IO.println s!"wsClient|closed={st.closed}"
  match outcome with
  | .ok () => return 0
  | .error err =>
    IO.println s!"wsClient|error={err.describe}"
    return 1

private def runOne (plan : Fake) (maxMessage : Nat) (target : String)
    (body : Client Script → WsAsync Unit) : IO UInt32 := do
  runOneWith plan maxMessage "127.0.0.1" target body

private def fragmentBody (ws : Client Script) : WsAsync Unit := do
  match ← WebSocket.recv ws with
  | some (.binary value) => say s!"wsClient|binary={hex value}"
  | some (.text value) => say s!"wsClient|text={value}"
  | _ => say "wsClient|unexpected"
  let _ ← WebSocket.close ws
  pure ()

private def limitBody (ws : Client Script) : WsAsync Unit := do
  let _ ← WebSocket.recv ws
  pure ()

private def closeBody (ws : Client Script) : WsAsync Unit := do
  let outcome ← WebSocket.close ws (some 1000) "bye"
  say s!"wsClient|close={outcomeText outcome}"

private def readEvents (ws : Client Script) (count : Nat) : WsAsync Unit := do
  for _ in [0:count] do
    match ← WebSocket.recv ws with
    | some (.text value) => say s!"wsClient|text={value}"
    | some (.binary value) => say s!"wsClient|binary={hex value}"
    | some (.ping value) => say s!"wsClient|ping={String.fromUTF8! value}"
    | some (.pong value) => say s!"wsClient|pong={String.fromUTF8! value}"
    | some (.close code reason) => say s!"wsClient|close={code}|{reason}"
    | none => say "wsClient|eof"

private def textBinaryBody (ws : Client Script) : WsAsync Unit := do
  readEvents ws 5
  let outcome ← WebSocket.close ws
  say s!"wsClient|close={outcomeText outcome}"

private def badCloseBody (ws : Client Script) : WsAsync Unit := do
  let _ ← WebSocket.close ws (some 1005) "bye"
  pure ()

private def noopBody (_ : Client Script) : WsAsync Unit := pure ()

/-! ## The live `ws://` carrier

The generic layer names no carrier; the executable wires the TCP transport instance to it. The transport's own
reader owns the socket reads behind `recv?`, so a stop or deadline cancels only the caller's readiness wait. -/

private def connectLive (port : UInt16) (hooks : Runtime.Hooks) (clock : Runtime.Clock) :
    WsAsync (Client LeanIn.Net.Tcp.Client) := do
  let client ← liftNet (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port))
  WebSocket.connectOver LeanIn.Net.Tcp.transport hooks clock client s!"127.0.0.1:{port}" "/"
    (readSize := some 2)

private def runLive (port : UInt16)
    (body : Runtime.Clock → Client LeanIn.Net.Tcp.Client → WsAsync Unit) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : WsAsync Unit := do
    let ws ← connectLive port hooks clock
    body clock ws
  let outcome : Except WebSocket.Error Unit ← Runtime.run e prog
  Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
    IO.println s!"wsClient|error={err.describe}"
    return 1

private def liveTextBody (message : String) (_ : Runtime.Clock)
    (ws : Client LeanIn.Net.Tcp.Client) : WsAsync Unit := do
  WebSocket.sendText ws message
  match ← WebSocket.recv ws with
  | some (.text value) => say s!"wsClient|text={value}"
  | some (.binary value) => say s!"wsClient|binary={hex value}"
  | some (.ping _) => say "wsClient|ping"
  | some (.pong _) => say "wsClient|pong"
  | some (.close code reason) => say s!"wsClient|close={code}|{reason}"
  | none => say "wsClient|eof"
  let _ ← WebSocket.close ws
  pure ()

/-- Every byte value followed by a few more, so a truncation, a re-chunking or a single-byte slip is visible. -/
private def binaryPayload : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for i in [0:256] do out := out.push i.toUInt8
  for c in "leanin".toUTF8.toList do out := out.push c
  return out

private def liveBinaryBody (_ : Runtime.Clock) (ws : Client LeanIn.Net.Tcp.Client) : WsAsync Unit := do
  let payload := binaryPayload
  WebSocket.sendBinary ws payload
  match ← WebSocket.recv ws with
  | some (.binary got) =>
    if got == payload then say "wsClient|binary=exact"
    else say s!"wsClient|binary=mismatch|sent={hex payload}|got={hex got}"
  | _ => say "wsClient|binary=missing"
  let _ ← WebSocket.close ws
  pure ()

/-- Read one message, park a read whose stop fires while nothing is pending, check that a second concurrent read
is refused, then read the message the fixture sends only after that stop returned. -/
private def liveStopBody (clock : Runtime.Clock) (ws : Client LeanIn.Net.Tcp.Client) : WsAsync Unit := do
  match ← WebSocket.recv ws with
  | some (.text value) => say s!"wsClient|first={value}"
  | _ => say "wsClient|first=unexpected"
  let cell ← liftIO (Task.Join.new : IO (Task.Join Unit))
  let token ← liftIO Task.Cancel.new
  let stop : Task.Task Unit := ⟨cell, token⟩
  let timer : Task.Async Unit := do
    let _ ← clock.sleep (Std.Time.Millisecond.Offset.ofNat 500)
    let push ← Task.Async.push
    Task.Async.ofIO (Task.Join.resolveFirst cell push ())
  let _ ← Task.EAsync.ofAsync (Task.Async.spawn timer)
  let read1 : Task.Task (Except WebSocket.Error (Option (Option Message))) ←
    Task.EAsync.ofAsync (Task.Async.spawn (WebSocket.recv? ws stop none))
  let _ ← Task.EAsync.ofAsync (clock.sleep (Std.Time.Millisecond.Offset.ofNat 20))
  let neverCell ← liftIO (Task.Join.new : IO (Task.Join Unit))
  let neverToken ← liftIO Task.Cancel.new
  let never : Task.Task Unit := ⟨neverCell, neverToken⟩
  let busy ← MonadExcept.tryCatch (m := Task.EAsync WebSocket.Error)
    (do let _ ← WebSocket.recv? ws never none; pure false)
    (fun e => match e with
      | .busy => pure true
      | _ => throw e)
  say (if busy then "wsClient|busy=busy" else "wsClient|busy=missing")
  match ← Task.Async.await read1 with
  | none => say "wsClient|stop=stopped"
  | some _ => say "wsClient|stop=missing"
  WebSocket.sendText ws "go"
  match ← WebSocket.recv ws with
  | some (.text value) => say s!"wsClient|next={value}"
  | _ => say "wsClient|next=missing"
  let _ ← WebSocket.close ws
  pure ()

private def parsePort (s : String) : UInt16 := (s.toNat?.getD 0).toUInt16

/-! ## The live `wss://` carrier

Establishment is the TLS layer's: `Tls.start` verifies the peer and reports a typed `Tls.Error`, which the
executable prints as it stands. Once established, the same generic message layer runs over the TLS stream's
transport. -/

private def sayA (line : String) : Task.Async Unit := Task.Async.ofIO (IO.println line)

/-- The underlying `Except` of a transport computation, so a mode can report the constructor it observed. -/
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

private def tlsConfig (ca : String) : LeanIn.Net.Tls.Config := { caFile := some ca }

private def runWss (port : UInt16) (ca host : String) (timeoutMs : Nat)
    (body : Runtime.Hooks → Runtime.Clock → LeanIn.Net.Tls.Stream → Task.Async UInt32) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : Task.Async UInt32 := do
    match ← captureE (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)) with
    | .error err => do sayA s!"wsClient|connect={netWord err}"; pure 1
    | .ok tcp =>
      match ← captureE (LeanIn.Net.Tls.start tcp host (tlsConfig ca)
          (Std.Time.Millisecond.Offset.ofNat timeoutMs)) with
      | .error err => do sayA s!"wsClient|tls={tlsWord err}"; pure 1
      | .ok stream => body hooks clock stream
  let rc ← Runtime.run e prog
  Runtime.Io.stop
  return rc

private def wssBinaryBody (port : UInt16) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stream : LeanIn.Net.Tls.Stream) : Task.Async UInt32 := do
  let tr := LeanIn.Net.Tls.Stream.transport stream
  match ← captureE (WebSocket.connectOver tr hooks clock stream s!"127.0.0.1:{port}" "/"
      (readSize := some 2)) with
  | .error err => do sayA s!"wsClient|error={err.describe}"; pure 1
  | .ok ws =>
    let payload := binaryPayload
    match ← captureE (WebSocket.sendBinary ws payload) with
    | .error err => do sayA s!"wsClient|error={err.describe}"; pure 1
    | .ok () =>
      match ← captureE (WebSocket.recv ws) with
      | .error err => do sayA s!"wsClient|error={err.describe}"; pure 1
      | .ok (some (.binary got)) =>
        let _ ← captureE (WebSocket.close ws)
        if got == payload then do sayA "wsClient|binary=exact"; pure 0
        else do sayA s!"wsClient|binary=mismatch|sent={hex payload}|got={hex got}"; pure 1
      | .ok _ => do sayA "wsClient|binary=missing"; pure 1

private def wssStartBody (_ : Runtime.Hooks) (_ : Runtime.Clock)
    (stream : LeanIn.Net.Tls.Stream) : Task.Async UInt32 := do
  sayA "wsClient|tls=ok"
  let _ ← captureE (LeanIn.Net.Tls.close stream)
  pure 0

private def wssCutBody (port : UInt16) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stream : LeanIn.Net.Tls.Stream) : Task.Async UInt32 := do
  let tr := LeanIn.Net.Tls.Stream.transport stream
  match ← captureE (WebSocket.connectOver tr hooks clock stream s!"127.0.0.1:{port}" "/"
      (readSize := some 2)) with
  | .error err => do sayA s!"wsClient|error={err.describe}"; pure 1
  | .ok ws =>
    match ← captureE (WebSocket.recv ws) with
    | .error err => do sayA s!"wsClient|error={err.describe}"; pure 1
    | .ok _ => do sayA "wsClient|unexpected"; pure 1

private def repeatedA (count : Nat) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for _ in [0:count] do out := out.push 0x41
  return out

/-- A response head with a byte that is not valid UTF-8. -/
private def invalidHead : ByteArray :=
  ByteArray.append "HTTP/1.1 101 ".toUTF8
    (ByteArray.append (ByteArray.mk #[0xff])
      "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".toUTF8)

private def controlTarget : String := String.ofList ['/', Char.ofNat 0]

/-- The scripted scenarios. Each plan's server frames are listed in delivery order. -/
private def scripted (name : String) : IO UInt32 :=
  match name with
  | "fragment" =>
    runOne
      { frames := [serverFrame false 0x2 "frag".toUTF8, serverFrame true 0x0 "ment".toUTF8] }
      0x800000 "/" fragmentBody
  | "limit" =>
    runOne
      { frames := [serverFramePrefix true 0x2 100 "0123456789".toUTF8] }
      64 "/" limitBody
  | "close-ack" => runOne {} 0x800000 "/" closeBody
  | "close-silent" => runOne { closeReply := false, stall := true } 0x800000 "/" closeBody
  | "text-binary" =>
    runOne
      { frames := [
          serverFrame true 0x1 "text-ok".toUTF8,
          serverFrame true 0x2 "text-ok".toUTF8,
          serverFrame true 0x2 (ByteArray.mk #[0xff, 0x00, 0xfe]),
          serverFrame true 0x9 "p".toUTF8,
          serverFrame true 0xA "q".toUTF8 ] }
      0x800000 "/" textBinaryBody
  | "control-limit" =>
    runOne { frames := [serverFramePrefix true 0x9 200 "p".toUTF8] } 0x800000 "/" limitBody
  | "bad-close-code" => runOne {} 0x800000 "/" badCloseBody
  | "close-write-fails" => runOne { failWritesAfterUpgrade := true } 0x800000 "/" closeBody
  | "close-read-fails" => runOne { failReadsAfterUpgrade := true, closeReply := false } 0x800000 "/" closeBody
  | "upgrade-status" => runOne { status := 200 } 0x800000 "/" noopBody
  | "upgrade-no-accept" => runOne { withAccept := false } 0x800000 "/" noopBody
  | "upgrade-head-too-large" => runOne { headBytes := some (repeatedA 70000) } 0x800000 "/" noopBody
  | "upgrade-head-invalid" => runOne { headBytes := some invalidHead } 0x800000 "/" noopBody
  | "bad-target" => runOne {} 0x800000 "nopath" noopBody
  | "bad-target-control" => runOne {} 0x800000 controlTarget noopBody
  | "bad-target-syntax" => runOne {} 0x800000 "/a|b" noopBody
  | "bad-authority" => runOneWith {} 0x800000 "host:abc" "/" noopBody
  | "bad-authority-literal" => runOneWith {} 0x800000 "[deadbeef]" "/" noopBody
  | "bad-authority-ipv4-position" => runOneWith {} 0x800000 "[192.0.2.1::]" "/" noopBody
  | "bad-authority-octet" => runOneWith {} 0x800000 "[::ffff:192.168.001.1]" "/" noopBody
  | "authority-ipv6" =>
    runOneWith { frames := [serverFrame true 0x2 "ok".toUTF8] } 0x800000 "[::1]" "/" fragmentBody
  | "authority-ipv4-mapped" =>
    runOneWith { frames := [serverFrame true 0x2 "ok".toUTF8] } 0x800000 "[::ffff:192.0.2.1]" "/" fragmentBody
  | other => do
    IO.eprintln s!"wsClient: unknown scripted scenario: {other}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["scripted", name] => scripted name
  | [port] => runLive (parsePort port) (liveTextBody "hello")
  | [port, message] => runLive (parsePort port) (liveTextBody message)
  | [port, _message, "binary"] => runLive (parsePort port) liveBinaryBody
  | [port, _message, "stop"] => runLive (parsePort port) liveStopBody
  | ["wss", port, ca, "binary"] =>
    runWss (parsePort port) ca "127.0.0.1" 10000 (wssBinaryBody (parsePort port))
  | ["wss-start", port, ca, host] => runWss (parsePort port) ca host 10000 wssStartBody
  | ["wss-start", port, ca, host, timeoutMs] =>
    runWss (parsePort port) ca host (timeoutMs.toNat?.getD 2000) wssStartBody
  | ["wss-cut", port, ca] => runWss (parsePort port) ca "127.0.0.1" 10000 (wssCutBody (parsePort port))
  | _ => do
    IO.eprintln "wsClient: expected `wsClient <port> [message] [binary|stop]` or `wsClient scripted <mode>`"
    return 2

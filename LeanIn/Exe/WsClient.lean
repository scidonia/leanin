module

import LeanIn
import LeanIn.Net.WebSocket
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
  | _ => do
    IO.eprintln "wsClient: the TCP transport instance is not present; only `wsClient scripted <mode>` is available"
    return 2

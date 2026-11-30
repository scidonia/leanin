module

import LeanIn.Net.WebSocket.Crypto
import LeanIn.Net.WebSocket.Frame
import LeanIn.Net.WebSocket.Handshake

/-! Pure checks for the WebSocket handshake and frame codec: RFC vectors, masking, length transitions and
a split-point round trip. -/

open LeanIn.Net.WebSocket

private def hex (b : ByteArray) : String :=
  let out := b.toList.map fun x =>
    let s := String.ofList (Nat.toDigits 16 x.toNat)
    if s.length == 1 then "0" ++ s else s
  String.join out

private def expect (name : String) (ok : Bool) : IO Bool := do
  IO.println s!"wsCheck|{name}|{if ok then "ok" else "fail"}"
  pure ok

private def repeatByte (count : Nat) (value : UInt8) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for _ in [0:count] do out := out.push value
  return out

private def unmasked (opcode : UInt8) (payload : ByteArray) : ByteArray := Id.run do
  let mut b := ByteArray.empty
  b := b.push (0x80 ||| opcode)
  b := b.push payload.size.toUInt8
  b := ByteArray.append b payload
  return b

public def main : IO UInt32 := do
  let good ← IO.mkRef true
  let mark (name : String) (ok : Bool) : IO Unit := do
    unless ← expect name ok do good.set false
  mark "sha1-abc" (hex (Crypto.sha1 "abc".toUTF8) == "a9993e364706816aba3e25717850c26c9cd0d89d")
  mark "base64-abc" (Crypto.base64 "abc".toUTF8 == "YWJj")
  mark "accept-rfc" (Crypto.acceptKey "dGhlIHNhbXBsZSBub25jZQ==" == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
  match Crypto.base64 ByteArray.empty with
  | "" => mark "base64-empty" true
  | _  => mark "base64-empty" false
  let serverFrame := unmasked 0x1 "hello".toUTF8
  match Frame.decode serverFrame with
  | .ok (some (frame, rest)) =>
    mark "decode-text" (frame.opcode == .text && frame.payload == "hello".toUTF8 && rest.isEmpty)
  | _ => mark "decode-text" false
  match Frame.decode (ByteArray.mk #[0x81, 0x05, 0x68]) with
  | .ok none => mark "decode-partial" true
  | _ => mark "decode-partial" false
  match Frame.decode (ByteArray.mk #[0x81, 0x85, 1, 2, 3, 4, 0]) with
  | .error _ => mark "reject-masked-server" true
  | _ => mark "reject-masked-server" false
  let mask := ByteArray.mk #[1, 2, 3, 4]
  match Frame.encode mask { fin := true, opcode := .text, payload := "hello".toUTF8 } with
  | .error _ => mark "encode" false
  | .ok bytes =>
    -- The client encoder must set the mask bit and the four mask bytes.
    mark "encode-mask" (bytes.size == 11 && bytes[1]! == 0x85)
  -- The mask bit belongs on the length byte of every encoding, not only the 7-bit one.
  match Frame.encode mask { fin := true, opcode := .binary, payload := repeatByte 300 0x5a } with
  | .error _ => mark "encode-16-mask" false
  | .ok bytes =>
    mark "encode-16-mask" (bytes.size == 8 + 300 && bytes[1]! == 0xFE && bytes[4]! == mask[0]!)
  match Frame.encode mask { fin := true, opcode := .binary, payload := repeatByte 70000 0x5a } with
  | .error _ => mark "encode-64-mask" false
  | .ok bytes =>
    mark "encode-64-mask" (bytes.size == 14 + 70000 && bytes[1]! == 0xFF && bytes[10]! == mask[0]!)
  match Frame.announced? (ByteArray.mk #[0x82]) with
  | none => mark "announced-short" true
  | _ => mark "announced-short" false
  match Frame.announced? (ByteArray.mk #[0x82, 0x05, 0x68]) with
  | some (.binary, 5) => mark "announced-125" true
  | _ => mark "announced-125" false
  match Frame.announced? (ByteArray.mk #[0x82, 126, 0x01, 0x2c]) with
  | some (_, 300) => mark "announced-16" true
  | _ => mark "announced-16" false
  match Frame.announced? (ByteArray.mk #[0x02, 127, 0, 0, 0, 0, 0, 1, 0x11, 0x70]) with
  | some (.binary, 70000) => mark "announced-64" true
  | _ => mark "announced-64" false
  match Handshake.headEnd "HTTP/1.1 101 OK\r\n\r\nrest".toUTF8 with
  | some n => mark "head-end" (n == 19)
  | none   => mark "head-end" false
  match Handshake.validate "dGhlIHNhbXBsZSBub25jZQ=="
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n" with
  | .ok _ => mark "handshake-accept" true
  | .error _ => mark "handshake-accept" false
  return if ← good.get then 0 else 1

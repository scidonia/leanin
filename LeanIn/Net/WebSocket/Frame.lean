module

public import Std

public section
/-!
# RFC 6455 frame codec

The encoder is client-only: every client frame is masked. The decoder is server-frame-only: a masked frame is a
protocol error. Lengths are decoded before allocation, and the decoder returns `none` for a partial frame rather
than copying a growing prefix.
-/

namespace LeanIn.Net.WebSocket.Frame

inductive Opcode where
  | continuation
  | text
  | binary
  | close
  | ping
  | pong
  deriving DecidableEq, Repr

structure Frame where
  fin : Bool
  opcode : Opcode
  payload : ByteArray

def opcodeByte : Opcode → UInt8
  | .continuation => 0x0
  | .text         => 0x1
  | .binary       => 0x2
  | .close        => 0x8
  | .ping         => 0x9
  | .pong         => 0xA

def opcodeOf? (b : UInt8) : Option Opcode :=
  match b &&& 0x0F with
  | 0x0 => some .continuation
  | 0x1 => some .text
  | 0x2 => some .binary
  | 0x8 => some .close
  | 0x9 => some .ping
  | 0xA => some .pong
  | _   => none

private def masked (payload mask : ByteArray) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for i in [0:payload.size] do
    out := out.push (payload[i]! ^^^ mask[i % 4]!)
  return out

/-- Encode a client frame. `mask` must be four bytes; the caller obtains a fresh one for every frame. -/
def encode (mask : ByteArray) (frame : Frame) : Except String ByteArray := do
  if mask.size != 4 then throw "a websocket client mask must be four bytes"
  if frame.payload.size > 0xFFFFFFFF then throw "a websocket frame is too large"
  let n := frame.payload.size
  let mut out := ByteArray.empty
  out := out.push ((if frame.fin then 0x80 else 0x00) ||| opcodeByte frame.opcode)
  if n ≤ 125 then
    out := out.push (0x80 ||| n.toUInt8)
  else if n ≤ 65535 then
    out := out.push (0x80 ||| 126)
    out := out.push ((n >>> 8).toUInt8)
    out := out.push n.toUInt8
  else
    out := out.push (0x80 ||| 127)
    for i in [0:8] do
      out := out.push ((n >>> (56 - i * 8)).toUInt8)
  out := ByteArray.append out mask
  return ByteArray.append out (masked frame.payload mask)

/-- **The opcode and payload length a frame's header announces**, once the length field is complete; `none`
while fewer bytes than the header are present or the opcode is unknown.

The decoder waits for a complete payload before returning, so a peer that announces a huge payload could grow a
caller's buffer without bound while the decoder waits. A caller with a message bound reads this before it waits
for more bytes, and refuses a data frame whose announced length is past its bound. -/
def announced? (input : ByteArray) : Option (Opcode × Nat) := Id.run do
  if input.size < 2 then return none
  let opcode ← match opcodeOf? input[0]! with
    | some o => pure o
    | none   => return none
  let len7 := input[1]! &&& 0x7F
  if len7 < 126 then return some (opcode, len7.toNat)
  if len7 == 126 then
    if input.size < 4 then return none
    return some (opcode, (input[2]!.toNat <<< 8) ||| input[3]!.toNat)
  if input.size < 10 then return none
  let mut n : Nat := 0
  for i in [0:8] do
    n := (n <<< 8) ||| input[2 + i]!.toNat
  return some (opcode, n)

/-- Decode one unmasked server frame, or `none` when more bytes are needed. -/
def decode (input : ByteArray) : Except String (Option (Frame × ByteArray)) := do
  if input.size < 2 then return none
  let b0 := input[0]!
  let b1 := input[1]!
  if b0 &&& 0x70 != 0 then throw "a frame has non-zero RSV bits"
  let fin := b0 &&& 0x80 != 0
  let opcode ← match opcodeOf? b0 with
    | some o => pure o
    | none   => throw "a frame has an unknown opcode"
  if b1 &&& 0x80 != 0 then throw "a server frame is masked"
  let len7 := b1 &&& 0x7F
  let mut off := 2
  let len : Nat ←
    if len7 < 126 then pure len7.toNat
    else if len7 == 126 then
      if input.size < 4 then return none
      let n := (input[2]!.toNat <<< 8) ||| input[3]!.toNat
      off := 4
      pure n
    else
      if input.size < 10 then return none
      let mut n : Nat := 0
      for i in [0:8] do
        n := (n <<< 8) ||| input[2 + i]!.toNat
      if n >= 2 ^ 63 then throw "a 64-bit frame length has its high bit set"
      off := 10
      pure n
  if input.size < off + len then return none
  let payload := input.extract off (off + len)
  let suffix := input.extract (off + len) input.size
  if opcode == .close || opcode == .ping || opcode == .pong then
    if !fin then throw "a control frame is fragmented"
    if len > 125 then throw "a control frame is larger than 125 bytes"
  return some ({ fin, opcode, payload }, suffix)

end LeanIn.Net.WebSocket.Frame

end

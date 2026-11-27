module

public import Std

public section
/-!
# SHA-1 and base64 for the WebSocket handshake

The accept value is `base64(SHA-1(key ++ GUID))`; both are pure and tested against the RFC vectors. This is not
a general cryptography module, and it does not add a dependency: the client's only use is the RFC 6455 check.
-/

namespace LeanIn.Net.WebSocket.Crypto

private def rotl (x : UInt32) (n : Nat) : UInt32 :=
  (x <<< n.toUInt32) ||| (x >>> (32 - n).toUInt32)

private def add (a b : UInt32) : UInt32 := a + b

private def word (b : ByteArray) (off : Nat) : UInt32 :=
  (b[off]!.toUInt32 <<< 24) ||| (b[off + 1]!.toUInt32 <<< 16) |||
    (b[off + 2]!.toUInt32 <<< 8) ||| b[off + 3]!.toUInt32

/-- SHA-1 over a byte string, as a 20-byte big-endian digest. -/
def sha1 (input : ByteArray) : ByteArray := Id.run do
  let bitLen := input.size.toUInt64 * 8
  let mut msg := input
  msg := msg.push 0x80
  while msg.size % 64 != 56 do
    msg := msg.push 0
  for i in [0:8] do
    msg := msg.push ((bitLen >>> (56 - i * 8).toUInt64).toUInt8)
  let mut h0 : UInt32 := 0x67452301
  let mut h1 : UInt32 := 0xEFCDAB89
  let mut h2 : UInt32 := 0x98BADCFE
  let mut h3 : UInt32 := 0x10325476
  let mut h4 : UInt32 := 0xC3D2E1F0
  let blocks := msg.size / 64
  for block in [0:blocks] do
    let base := block * 64
    let mut w : Array UInt32 := Array.mkEmpty 80
    for i in [0:16] do
      w := w.push (word msg (base + i * 4))
    for i in [16:80] do
      let x := w[i - 3]! ^^^ w[i - 8]! ^^^ w[i - 14]! ^^^ w[i - 16]!
      w := w.push (rotl x 1)
    let mut a := h0
    let mut b := h1
    let mut c := h2
    let mut d := h3
    let mut e := h4
    for i in [0:80] do
      let f : UInt32 :=
        if i < 20 then ((b &&& c) ||| ((~~~b) &&& d))
        else if i < 40 then (b ^^^ c ^^^ d)
        else if i < 60 then ((b &&& c) ||| (b &&& d) ||| (c &&& d))
        else (b ^^^ c ^^^ d)
      let k : UInt32 :=
        if i < 20 then 0x5A827999
        else if i < 40 then 0x6ED9EBA1
        else if i < 60 then 0x8F1BBCDC
        else 0xCA62C1D6
      let temp := add (add (add (add (rotl a 5) f) e) k) w[i]!
      e := d
      d := c
      c := rotl b 30
      b := a
      a := temp
    h0 := add h0 a
    h1 := add h1 b
    h2 := add h2 c
    h3 := add h3 d
    h4 := add h4 e
  let mut out := ByteArray.empty
  for h in [h0, h1, h2, h3, h4] do
    out := out.push ((h >>> (24 : UInt32)).toUInt8)
    out := out.push ((h >>> (16 : UInt32)).toUInt8)
    out := out.push ((h >>> (8 : UInt32)).toUInt8)
    out := out.push h.toUInt8
  return out

private def alphabet : String :=
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

private def chars : Array Char := alphabet.toList.toArray

/-- RFC 4648 base64 encoding. -/
def base64 (input : ByteArray) : String := Id.run do
  let mut out := ""
  let mut i := 0
  while i + 3 ≤ input.size do
    let x := (input[i]!.toNat <<< 16) ||| (input[i + 1]!.toNat <<< 8) ||| input[i + 2]!.toNat
    out := out.push (chars[(x >>> 18) &&& 63]!)
    out := out.push (chars[(x >>> 12) &&& 63]!)
    out := out.push (chars[(x >>> 6) &&& 63]!)
    out := out.push (chars[x &&& 63]!)
    i := i + 3
  if input.size - i == 1 then
    let x := input[i]!.toNat <<< 16
    out := out.push (chars[(x >>> 18) &&& 63]!)
    out := out.push (chars[(x >>> 12) &&& 63]!)
    out := out.push '='
    out := out.push '='
  else if input.size - i == 2 then
    let x := (input[i]!.toNat <<< 16) ||| (input[i + 1]!.toNat <<< 8)
    out := out.push (chars[(x >>> 18) &&& 63]!)
    out := out.push (chars[(x >>> 12) &&& 63]!)
    out := out.push (chars[(x >>> 6) &&& 63]!)
    out := out.push '='
  return out

/-- The RFC 6455 GUID and the accept value it derives. -/
def websocketGuid : String := "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

def acceptKey (key : String) : String :=
  base64 (sha1 (key.toUTF8.append websocketGuid.toUTF8))

end LeanIn.Net.WebSocket.Crypto

end

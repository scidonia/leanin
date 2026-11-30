module

public import LeanIn.Net.WebSocket.Crypto

public section
/-!
# RFC 6455 client handshake

The request builder and response validator are pure. The effectful client reads a bounded head and hands it
here; bytes after the blank line are returned by the caller as frame input, never discarded.
-/

namespace LeanIn.Net.WebSocket.Handshake

structure Response where
  status : Nat
  headers : List (String × String)

private def trim (s : String) : String := (String.trimAscii s).toString

private def lower (s : String) : String := s.toLower

/-- All values for a header name, preserving duplicates so the accept-field rule can be enforced. -/
def values (r : Response) (name : String) : List String :=
  r.headers.filterMap fun (k, v) => if lower k == lower name then some (trim v) else none

def header? (r : Response) (name : String) : Option String :=
  (values r name).head?

private def tokens (s : String) : List String :=
  (s.splitOn ",").map (fun t => lower (trim t))

/-- Parse an HTTP/1.1 response head. The caller has already bounded its size. -/
def parseResponse (head : String) : Except String Response := do
  let lines := head.splitOn "\r\n"
  let statusLine ← match lines with
    | l :: _ => pure l
    | []     => throw "empty response head"
  let parts := statusLine.splitOn " "
  let code ← match parts with
    | _ :: code :: _ => match code.toNat? with
      | some n => pure n
      | none   => throw "the response has a non-numeric status"
    | _ => throw "the response has no status line"
  let hs ← (List.drop 1 lines).filterMapM (fun line =>
    if line.isEmpty then pure none
    else
      match line.splitOn ":" with
      | k :: rest =>
        if rest.isEmpty then throw "a response header has no ':'" else pure (some (k, trim (String.intercalate ":" rest)))
      | [] => throw "a response header is empty")
  return { status := code, headers := hs }

/-- Validate the server's 101 response against the nonce this client sent. -/
def validate (key : String) (head : String) : Except String Response := do
  let r ← parseResponse head
  if r.status != 101 then
    throw s!"the websocket upgrade returned HTTP {r.status}"
  match header? r "upgrade" with
  | some v => unless (tokens v).contains "websocket" do throw "the upgrade header does not name websocket"
  | none   => throw "the response has no Upgrade header"
  match header? r "connection" with
  | some v => unless (tokens v).contains "upgrade" do throw "the response does not contain Connection: Upgrade"
  | none   => throw "the response has no Connection header"
  let accepts := values r "sec-websocket-accept"
  match accepts with
  | [v] =>
    if v != Crypto.acceptKey key then
      throw "the Sec-WebSocket-Accept value does not match the nonce"
  | []  => throw "the response has no Sec-WebSocket-Accept"
  | _   => throw "the response has more than one Sec-WebSocket-Accept"
  if (header? r "sec-websocket-extensions").isSome then
    throw "the server selected an extension this client did not offer"
  if (header? r "sec-websocket-protocol").isSome then
    throw "the server selected a subprotocol this client did not offer"
  return r

/-- A request with the required upgrade fields, CRLF terminated. The key is already base64. -/
def request (authority target key : String) : String :=
  s!"GET {target} HTTP/1.1\r\n" ++
  s!"Host: {authority}\r\n" ++
  "Upgrade: websocket\r\n" ++
  "Connection: Upgrade\r\n" ++
  s!"Sec-WebSocket-Key: {key}\r\n" ++
  "Sec-WebSocket-Version: 13\r\n\r\n"

/-- The request line carries visible ASCII: a control character, a space or a non-ASCII byte would end or
split the request line the peer parses. -/
private def visibleAscii (s : String) : Bool :=
  s.toList.all fun c => 0x21 ≤ c.toNat && c.toNat ≤ 0x7e

private def isHexDigit (c : Char) : Bool :=
  let n := c.toNat
  (0x30 ≤ n && n ≤ 0x39) || (0x41 ≤ n && n ≤ 0x46) || (0x61 ≤ n && n ≤ 0x66)

/-- Every `%` begins a two-hex-digit escape. -/
private def pctEscapesOk : List Char → Bool
  | '%' :: a :: b :: rest => isHexDigit a && isHexDigit b && pctEscapesOk rest
  | '%' :: _ => false
  | _ :: rest => pctEscapesOk rest
  | [] => true

/-- RFC 3986's `pchar`: unreserved, sub-delims, `:` and `@`. A percent sign is admitted here and checked by
`pctEscapesOk`. -/
private def pchar (c : Char) : Bool :=
  let n := c.toNat
  (0x41 ≤ n && n ≤ 0x5a) || (0x61 ≤ n && n ≤ 0x7a) || (0x30 ≤ n && n ≤ 0x39) ||
  "-._~%!$&'()*+,;=:@".toList.contains c

private def digitsOk (s : String) : Bool :=
  !s.isEmpty && s.toList.all fun c => 0x30 ≤ c.toNat && c.toNat ≤ 0x39

/-- A decimal port, at most five digits and within the 16-bit range. -/
private def portOk (s : String) : Bool :=
  digitsOk s && s.length ≤ 5 && (s.toNat?.getD 65536) ≤ 65535

/-- A registered name or IPv4 host: `pchar` without the colon and the `@` that would begin user information. -/
private def hostOk (s : String) : Bool :=
  !s.isEmpty && s.toList.all fun c => pchar c && c != ':' && c != '@'

private def digit (c : Char) : Bool := 0x30 ≤ c.toNat && c.toNat ≤ 0x39

private def nonzeroDigit (c : Char) : Bool := 0x31 ≤ c.toNat && c.toNat ≤ 0x39

/-- RFC 3986's `dec-octet`: one to three digits, no leading zero, and at most 255. -/
private def decOctetOk (s : String) : Bool :=
  match s.toList with
  | [d] => digit d
  | [a, b] => nonzeroDigit a && digit b
  | [a, b, c] => nonzeroDigit a && digit b && digit c && (s.toNat?.getD 256) ≤ 255
  | _ => false

private def ipv4Ok (s : String) : Bool :=
  match s.splitOn "." with
  | [a, b, c, d] => decOctetOk a && decOctetOk b && decOctetOk c && decOctetOk d
  | _ => false

private def hexGroupOk (s : String) : Bool :=
  !s.isEmpty && s.length ≤ 4 && s.toList.all isHexDigit

/-- The groups an IPv6 side contributes: a trailing dotted quad counts as two, and is accepted only in the last
position of the whole literal (`allowIpv4`, false for the left side of `::`). `none` when a group is neither a
1–4 digit hex group nor such a dotted quad. -/
private def ipv6Groups (allowIpv4 : Bool) (groups : List String) : Option Nat :=
  let total := groups.length
  let rec go (gs : List String) (i : Nat) (acc : Nat) : Option Nat :=
    match gs with
    | [] => some acc
    | g :: rest =>
      if g.toList.contains '.' then
        if allowIpv4 && i + 1 == total && ipv4Ok g then some (acc + 2) else none
      else if hexGroupOk g then go rest (i + 1) (acc + 1)
      else none
  go groups 0 0

/-- **An IPv6 literal**: eight groups, or fewer with one `::` compressing at least one group, and a trailing
dotted quad counting as two. A literal without a colon is not an IPv6 address. IPvFuture is not accepted. -/
private def ipv6Ok (s : String) : Bool :=
  match s.splitOn "::" with
  | [single] =>
    match ipv6Groups true (single.splitOn ":") with
    | some n => n == 8
    | none => false
  | [left, right] =>
    let leftCount := if left.isEmpty then some 0 else ipv6Groups false (left.splitOn ":")
    let rightCount := if right.isEmpty then some 0 else ipv6Groups true (right.splitOn ":")
    match leftCount, rightCount with
    | some l, some r => l + r ≤ 7
    | _, _ => false
  | _ => false

private def ipLiteralOk (s : String) : Bool := ipv6Ok s

/-- **A `Host` authority**: a registered name, an IP literal in brackets, and an optional decimal port. User
information is not part of the authority this client accepts. -/
private def authorityOk (s : String) : Bool :=
  if s.startsWith "[" then
    match s.splitOn "]" with
    | [literal, rest] =>
      ipLiteralOk (literal.drop 1).toString &&
        (rest == "" || (rest.startsWith ":" && portOk (rest.drop 1).toString))
    | _ => false
  else
    match s.splitOn ":" with
    | [host] => hostOk host
    | [host, port] => hostOk host && portOk port
    | _ => false

/-- An origin-form request target: a path and optional query, with no fragment. -/
private def targetOk (s : String) : Bool :=
  s.toList.all fun c => pchar c || c == '/' || c == '?'

/-- Basic authority/target validation, before a socket is opened. -/
def validateTarget (authority target : String) : Except String Unit := do
  if authority.isEmpty then throw "the websocket authority is empty"
  if authority.toList.any Char.isWhitespace then throw "the websocket authority contains whitespace"
  if !visibleAscii authority then throw "the websocket authority contains a control or non-ASCII character"
  if !authorityOk authority then throw "the websocket authority is not a valid host authority"
  if !pctEscapesOk authority.toList then throw "the websocket authority has a malformed percent escape"
  if (authority.splitOn "/").length != 1 then throw "the websocket authority must not contain a path"
  if !target.startsWith "/" then throw "the websocket target must be an origin-form path"
  if target.startsWith "//" then throw "the websocket target must not begin with //"
  if (target.splitOn "#").length != 1 then throw "the websocket target must not contain a fragment"
  if target.toList.any Char.isWhitespace then throw "the websocket target contains whitespace"
  if !visibleAscii target then throw "the websocket target contains a control or non-ASCII character"
  if !targetOk target then throw "the websocket target is not a valid origin-form request target"
  if !pctEscapesOk target.toList then throw "the websocket target has a malformed percent escape"

/-- Find the end of a response head, returning the byte just past the blank line. -/
partial def headEnd (b : ByteArray) : Option Nat :=
  let rec go i : Option Nat :=
    if i + 4 > b.size then none
    else if b[i]! == 13 && b[i + 1]! == 10 && b[i + 2]! == 13 && b[i + 3]! == 10 then some (i + 4)
    else go (i + 1)
  go 0

end LeanIn.Net.WebSocket.Handshake

end

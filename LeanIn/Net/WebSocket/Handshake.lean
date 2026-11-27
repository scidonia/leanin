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

/-- Basic authority/target validation, before a socket is opened. -/
def validateTarget (authority target : String) : Except String Unit := do
  if authority.isEmpty then throw "the websocket authority is empty"
  if authority.toList.any Char.isWhitespace then throw "the websocket authority contains whitespace"
  if (authority.splitOn "/").length != 1 then throw "the websocket authority must not contain a path"
  if !target.startsWith "/" then throw "the websocket target must be an origin-form path"
  if target.startsWith "//" then throw "the websocket target must not begin with //"
  if (target.splitOn "#").length != 1 then throw "the websocket target must not contain a fragment"
  if target.toList.any Char.isWhitespace then throw "the websocket target contains whitespace"

/-- Find the end of a response head, returning the byte just past the blank line. -/
partial def headEnd (b : ByteArray) : Option Nat :=
  let rec go i : Option Nat :=
    if i + 4 > b.size then none
    else if b[i]! == 13 && b[i + 1]! == 10 && b[i + 2]! == 13 && b[i + 3]! == 10 then some (i + 4)
    else go (i + 1)
  go 0

end LeanIn.Net.WebSocket.Handshake

end

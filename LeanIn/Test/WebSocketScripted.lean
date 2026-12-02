module

public import LeanIn.Net.WebSocket

public section
/-!
# A scripted byte transport for the WebSocket frame and message checks

The WebSocket layer is generic over `LeanIn.Net.Transport`. This module supplies the transport a scenario drives
when the repository has no TCP carrier: an in-process double whose upgrade response and server frames are fixed
by the scenario, and which records the client's masked frames so a control can assert what the client actually
wrote.

The double implements the transport's four operations. Its `recv?` delivers the queued chunks in order, reports
`.ok none` when the queue is empty and the caller's stop is resolved, reports `.error .deadline` when it is
scripted to stall and the caller gave a deadline, and reports `.ok none` otherwise. Its `sendAll` answers the
client's request head once, parses the client's frames (a client masks every frame), records a pong's payload and
the close payload, and answers a client close with a server close when scripted to. It reaches no socket, clock,
or other external system.

The double is scripted input, not a stand-in for the transport's own correctness: a scenario using it can
establish this layer's frame, message and upgrade decisions, and cannot establish anything about a real
transport's reads or writes.
-/

namespace LeanIn.Test.WebSocketScripted

open LeanIn
open LeanIn.Net
open LeanIn.Net.WebSocket

/-- The scripted transport's whole state: the script it answers from and what the client wrote. -/
structure Fake where
  /-- The upgrade response's status. A value other than 101 is sent as an ordinary HTTP response. -/
  status : Nat := 101
  /-- Whether the 101 response carries `Upgrade`/`Connection`. -/
  withUpgrade : Bool := true
  /-- Whether the 101 response carries the accept value derived from the client's nonce. -/
  withAccept : Bool := true
  /-- Whether a client close frame is answered with a server close frame. -/
  closeReply : Bool := true
  /-- Whether a `recv?` given a deadline reports `.error .deadline` instead of the queue's end. -/
  stall : Bool := false
  /-- Whether every write after the upgrade request fails with a transport `.io` error. -/
  failWritesAfterUpgrade : Bool := false
  /-- Whether every `recv?` after the upgrade request fails with a transport `.io` error. -/
  failReadsAfterUpgrade : Bool := false
  /-- A raw upgrade response, replacing the one built from the request. -/
  headBytes : Option ByteArray := none
  /-- Server frames queued after the upgrade response, in delivery order. -/
  frames : List ByteArray := []
  /-- Chunks still to deliver. -/
  inbox : List ByteArray := []
  /-- Whether the next write after the upgrade request parks until `writeGate` is resolved. -/
  holdNextWrite : Bool := false
  /-- The cell a gated write parks on; the scenario resolves it to let the retained pong proceed. -/
  writeGate : Option (Task.Join Unit) := none
  /-- Every byte the client wrote. -/
  received : ByteArray := ByteArray.empty
  /-- Client bytes not yet a complete frame. -/
  parseBuf : ByteArray := ByteArray.empty
  /-- Whether the client's request head has been seen. -/
  requestSeen : Bool := false
  /-- Payloads of the pong frames the client wrote, newest first. -/
  pongs : List ByteArray := []
  /-- The payload of the close frame the client wrote. -/
  sentClose : Option ByteArray := none
  /-- The transport was closed by the client. -/
  closed : Bool := false
  deriving Inhabited

abbrev Script := Std.Mutex Fake

private def ioE {α : Type} (act : IO α) : Task.EAsync LeanIn.Net.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def unmask (payload mask : ByteArray) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  for i in [0:payload.size] do
    out := out.push (payload[i]! ^^^ mask[i % 4]!)
  return out

/-- Parse every complete masked client frame in `buf`, newest last, and return the incomplete remainder. -/
private partial def parseFrames (buf : ByteArray) (acc : List (UInt8 × ByteArray)) :
    ByteArray × List (UInt8 × ByteArray) :=
  if buf.size < 2 then (buf, acc.reverse)
  else
    let opcode := buf[0]! &&& 0x0F
    let len7 := buf[1]! &&& 0x7F
    let header? : Option (Nat × Nat) :=
      if len7 < 126 then some (2, len7.toNat)
      else if len7 == 126 then
        if buf.size < 4 then none
        else some (4, (buf[2]!.toNat <<< 8) ||| buf[3]!.toNat)
      else
        if buf.size < 10 then none
        else some (10, Id.run do
          let mut n : Nat := 0
          for i in [0:8] do
            n := (n <<< 8) ||| buf[2 + i]!.toNat
          return n)
    match header? with
    | none => (buf, acc.reverse)
    | some (off, len) =>
      if buf.size < off + 4 + len then (buf, acc.reverse)
      else
        let mask := buf.extract off (off + 4)
        let payload := unmask (buf.extract (off + 4) (off + 4 + len)) mask
        parseFrames (buf.extract (off + 4 + len) buf.size) ((opcode, payload) :: acc)

/-- One unmasked server frame, for the scripted reply. -/
def serverFrame (fin : Bool) (opcode : UInt8) (payload : ByteArray) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  out := out.push ((if fin then 0x80 else 0x00) ||| opcode)
  let n := payload.size
  if n ≤ 125 then
    out := out.push n.toUInt8
  else if n ≤ 65535 then
    out := out.push 126
    out := out.push (n >>> 8).toUInt8
    out := out.push n.toUInt8
  else
    out := out.push 127
    for i in [0:8] do
      out := out.push (n >>> (56 - i * 8)).toUInt8
  return ByteArray.append out payload

/-- A server frame header announcing `len`, followed by only the first `prefix` bytes of its payload. -/
def serverFramePrefix (fin : Bool) (opcode : UInt8) (len : Nat) (head : ByteArray) : ByteArray := Id.run do
  let mut out := ByteArray.empty
  out := out.push ((if fin then 0x80 else 0x00) ||| opcode)
  if len ≤ 125 then
    out := out.push len.toUInt8
  else if len ≤ 65535 then
    out := out.push 126
    out := out.push (len >>> 8).toUInt8
    out := out.push len.toUInt8
  else
    out := out.push 127
    for i in [0:8] do
      out := out.push (len >>> (56 - i * 8)).toUInt8
  return ByteArray.append out head

private def headerValue (head name : String) : Option String :=
  let found := (head.splitOn "\r\n").filterMap fun line =>
    match line.splitOn ":" with
    | k :: rest =>
      if k.trimAscii.toString.toLower == name.toLower then
        some (String.intercalate ":" rest).trimAscii.toString
      else none
    | [] => none
  found.head?

private def responseHead (st : Fake) (key : String) : ByteArray :=
  match st.headBytes with
  | some bytes => bytes
  | none =>
    if st.status != 101 then
      s!"HTTP/1.1 {st.status} Scripted\r\nContent-Length: 0\r\n\r\n".toUTF8
    else
      let upgrade := if st.withUpgrade then "Upgrade: websocket\r\nConnection: Upgrade\r\n" else ""
      let accept := if st.withAccept then s!"Sec-WebSocket-Accept: {Crypto.acceptKey key}\r\n" else ""
      s!"HTTP/1.1 101 Switching Protocols\r\n{upgrade}{accept}\r\n".toUTF8

/-- Record the client's writes: answer the request head once, then parse frames and answer a close if scripted. -/
private def record (s : Script) (chunks : Array ByteArray) : IO Unit :=
  s.atomically do
    let st ← get
    let mut fresh := ByteArray.empty
    for c in chunks do fresh := ByteArray.append fresh c
    let mut buf := ByteArray.append st.received fresh
    let mut st := { st with received := buf }
    if !st.requestSeen then
      match Handshake.headEnd buf with
      | some stop =>
        let head := String.fromUTF8! (buf.extract 0 stop)
        let key := (headerValue head "Sec-WebSocket-Key").getD ""
        st := { st with
          requestSeen := true
          parseBuf := buf.extract stop buf.size
          inbox := st.inbox ++ [responseHead st key] ++ st.frames
          frames := [] }
      | none => pure ()
    else
      st := { st with parseBuf := ByteArray.append st.parseBuf fresh }
    if st.requestSeen then
      let (rest, frames) := parseFrames st.parseBuf []
      st := { st with parseBuf := rest }
      for (opcode, payload) in frames do
        if opcode == 0xA then
          st := { st with pongs := payload :: st.pongs }
        if opcode == 0x8 then
          st := { st with sentClose := some payload }
          if st.closeReply then
            st := { st with inbox := st.inbox ++ [serverFrame true 0x8 payload] }
    set st

private def deliver (s : Script) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) :
    IO (Except LeanIn.Net.Error (Option (Option ByteArray))) :=
  s.atomically do
    let st ← get
    match st.inbox with
    | chunk :: rest =>
      set { st with inbox := rest }
      return .ok (some chunk)
    | [] =>
      match ← Task.Join.value? stop.cell with
      | some _ => return .ok none
      | none =>
        if st.failReadsAfterUpgrade && st.requestSeen then
          return .error (.io "scripted read failure")
        else if st.stall && deadline.isSome then return .error .deadline
        else if st.closed then return .error .closed
        else return .ok none

/-- Record one write, with the transport's own refusal rules: a closed transport and a scripted post-upgrade
failure are errors, and a pong gate does not bypass them once it is released. -/
private def writeChunks (s : Script) (chunks : Array ByteArray) : IO (Except LeanIn.Net.Error Unit) := do
  let st ← s.atomically do return (← get)
  if st.closed then return .error .closed
  else if st.failWritesAfterUpgrade && st.requestSeen then
    return .error (.io "scripted write failure")
  else
    record s chunks
    return .ok ()

/-- The scripted transport. -/
def scriptTransport : Transport Script where
  recv := fun s _ => ioE (s.atomically do
    let st ← get
    match st.inbox with
    | chunk :: rest => set { st with inbox := rest }; return (some chunk)
    | [] => return none)
  sendAll := fun s chunks => do
    let gate ← ioE (s.atomically do
      let st ← get
      if st.requestSeen && st.holdNextWrite then
        set { st with holdNextWrite := false }
        return st.writeGate
      else return none)
    match gate with
    | some cell =>
        let token ← ioE (Task.Cancel.new : IO Task.Cancel)
        let _ ← Task.EAsync.ofAsync
          (Task.Async.await (show Task.Task Unit from ⟨cell, token⟩))
        Task.Async.ofIO (writeChunks s chunks)
    | none => Task.Async.ofIO (writeChunks s chunks)
  recv? := fun _ _ s stop deadline => Task.Async.ofIO (deliver s stop deadline)
  close := fun s => ioE (s.atomically do set { (← get) with closed := true })

end LeanIn.Test.WebSocketScripted

end

module

public import LeanIn.Net.Transport
public import LeanIn.Net.WebSocket.Crypto
public import LeanIn.Net.WebSocket.Frame
public import LeanIn.Net.WebSocket.Handshake

public section
/-!
# RFC 6455 WebSocket client over a byte transport

The handshake and frame codec are pure. This module owns the upgrade and the message layer over **any**
`LeanIn.Net.Transport`: `ws://` is a TCP transport and `wss://` is the TLS stream's transport, and nothing here
names either. Bytes that arrived after the upgrade head are kept as the first frame input, fragmented messages are
reassembled under a message bound, control frames are answered, and a close is bounded.

**The read.** Every byte read is the transport's `recv?`, so the transport's own reader owns the parked socket
read and a caller's stop or deadline cancels only that non-consuming readiness wait (the shape
`docs/nats-transport-plan.md` §6.1 records). The frame layer adds no second reader: bytes it has already taken from
the transport stay in `pending`, and fragments stay in the state, so a stop or deadline that wins a read leaves
both in place for the next call. The caller's admission bit makes a second concurrent receive a typed `.busy`
rather than a second reader. The failures this layer adds to the transport's channel are its own: a protocol
refusal, a message past the bound, and the concurrent-read refusal.

The layer takes ownership of the connected value `connectOver` is handed: a failed upgrade or a failed protocol
step closes it.
-/

namespace LeanIn.Net.WebSocket

/-- **Why a WebSocket operation failed.** The transport keeps its own channel: a failure below is reported as
`.transport` with the cause intact, so a caller still branches on `.deadline`, `.closed` or `.busy` from the
carrier. `protocol` is a peer or upgrade violation, `messageLimit` the refusal past the message bound, and `busy`
a second concurrent receive. -/
inductive Error where
  /-- The byte transport below failed; the cause is the carrier's own constructor. -/
  | transport (cause : LeanIn.Net.Error)
  /-- The peer's bytes, or the upgrade, broke RFC 6455 or this client's rules. -/
  | protocol (message : String)
  /-- A message's size passed the client's bound; `bound` is that bound. -/
  | messageLimit (bound : Nat)
  /-- A receive is already in progress. -/
  | busy

/-- A failure in one line, keeping the transport's constructor visible. -/
def Error.describe : Error → String
  | .transport (.connect message) => "transport.connect:" ++ message
  | .transport (.dns message)     => "transport.dns:" ++ message
  | .transport .deadline          => "transport.deadline"
  | .transport .cancelled         => "transport.cancelled"
  | .transport .busy              => "transport.busy"
  | .transport .closed            => "transport.closed"
  | .transport (.io message)      => "transport.io:" ++ message
  | .protocol message             => "protocol:" ++ message
  | .messageLimit bound           => s!"messageLimit:{bound}"
  | .busy                         => "busy"

instance : ToString Error := ⟨Error.describe⟩

abbrev Async (α : Type) := Task.EAsync Error α

/-- One application message or control event. A close's `code` is the peer's wire code when it sent one. -/
inductive Message where
  | text (value : String)
  | binary (value : ByteArray)
  | ping (value : ByteArray)
  | pong (value : ByteArray)
  | close (code : Option UInt16) (reason : String)

/-- Whether a close observed the peer's answering close frame before its bound elapsed. -/
inductive CloseOutcome where
  /-- The peer's close frame arrived within the bound. -/
  | peerClosed
  /-- The bound elapsed, the transport ended, or a read owned the connection; the transport was still closed. -/
  | bounded

structure State where
  /-- Bytes read from the transport that are not yet one complete frame. -/
  pending : ByteArray := ByteArray.empty
  /-- A receive is parked or assembling. -/
  reading : Bool := false
  /-- This side has closed or the transport has ended. -/
  closed : Bool := false
  /-- The peer's close frame was observed. -/
  peerClosed : Bool := false
  /-- The opcode of the message whose fragments are being collected. -/
  fragmented : Option Frame.Opcode := none
  /-- The fragments collected so far. -/
  fragments : ByteArray := ByteArray.empty

/-- **A WebSocket client over one connected transport value.** The transport, the connected value, and the
runtime seams the cancelable read needs are kept together; the message state is private. -/
structure Client (α : Type) where
  private mk ::
  private transport : Transport α
  private conn : α
  private hooks : Runtime.Hooks
  private clock : Runtime.Clock
  private state : Std.Mutex State
  private maxMessage : Nat

private def liftIO {α : Type} (act : IO α) : Async α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- Map the transport's failure channel onto this layer's: the cause stays intact at `.transport`. -/
private def mapError {α : Type} (a : Task.EAsync LeanIn.Net.Error α) : Async α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v    => .ok v
    | .error e => .error (.transport e)) ctx') ctx⟩

private def catchE {α : Type} (a : Async α) (h : Error → Async α) : Async α :=
  MonadExcept.tryCatch (m := Task.EAsync Error) a h

/-- Run an action and keep its failure as a value, so a teardown can run before it is reported. -/
private def capture {α : Type} (a : Async α) : Async (Except Error α) :=
  catchE (do let v ← a; pure (.ok v)) (fun e => pure (.error e))

private def readState (c : Client α) : IO State := c.state.atomically do return (← get)

/-- Replace only the buffered bytes, so a concurrent close or protocol decision is not overwritten by a
receive's older snapshot. -/
private def setPending (c : Client α) (pending : ByteArray) : IO Unit :=
  c.state.atomically do set { (← get) with pending }

private def appendPending (c : Client α) (bytes : ByteArray) : IO Unit :=
  c.state.atomically do
    let s ← get
    set { s with pending := ByteArray.append s.pending bytes }

/-- Mark the client closed. `peer` records that the peer's close frame was seen; an earlier observation is never
cleared. -/
private def markClosed (c : Client α) (peer : Bool) : IO Unit :=
  c.state.atomically do
    let s ← get
    set { s with closed := true, peerClosed := s.peerClosed || peer }

/-- A protocol failure ends the connection and drops any partial message; only the fields it owns are changed. -/
private def markFailed (c : Client α) : IO Unit :=
  c.state.atomically do
    let s ← get
    set { s with closed := true, fragmented := none, fragments := ByteArray.empty }

/-- Replace the fragmentation state only. -/
private def setFragments (c : Client α) (fragmented : Option Frame.Opcode) (fragments : ByteArray) : IO Unit :=
  c.state.atomically do set { (← get) with fragmented, fragments }

private def setPeerClosed (c : Client α) (peer : Bool) : IO Unit :=
  c.state.atomically do set { (← get) with peerClosed := peer }

/-- Take the one receive admission. A closed client refuses with the transport's `.closed`; a second concurrent
receive refuses with `.busy`. -/
private def acquireRead (c : Client α) : IO (Except Error Unit) :=
  c.state.atomically do
    let s ← get
    if s.closed then return .error (.transport .closed)
    if s.reading then return .error .busy
    set ({ s with reading := true } : State)
    return .ok ()

private def releaseRead (c : Client α) : IO Unit :=
  c.state.atomically do
    let s ← get
    set ({ s with reading := false } : State)

/-- A handle that never becomes ready, for a read with no caller stop. -/
private def neverStop : IO (Task.Task Unit) := do
  let cell ← (Task.Join.new : IO (Task.Join Unit))
  let token ← Task.Cancel.new
  return ⟨cell, token⟩

private def append (a b : ByteArray) : ByteArray := ByteArray.append a b

private def mask : IO ByteArray := IO.getRandomBytes 4

private def textOf (b : ByteArray) : Except Error String :=
  match String.fromUTF8? b with
  | some s => .ok s
  | none   => .error (.protocol "a text message is not valid UTF-8")

private def closeInfo (payload : ByteArray) : Except Error (Option UInt16 × String) := do
  if payload.size == 0 then return (none, "")
  if payload.size == 1 then throw (.protocol "a close frame has a one-byte payload")
  let code := ((payload[0]!.toNat <<< 8) ||| payload[1]!.toNat).toUInt16
  if code.toNat < 1000 || code.toNat > 4999 || code == 1004 || code == 1005 ||
      code == 1006 || code == 1015 then
    throw (.protocol s!"close code {code} is not a wire code")
  let reason ← textOf (payload.extract 2 payload.size)
  return (some code, reason)

/-- Mask and write one client frame. A transport write failure is reported with its cause. -/
private def sendFrame (c : Client α) (frame : Frame.Frame) : Async Unit := do
  let m ← liftIO mask
  let bytes ← match Frame.encode m frame with
    | .error e => throw (.protocol e)
    | .ok bytes => pure bytes
  let _ ← mapError (Transport.sendAll c.transport c.conn #[bytes])
  pure ()

/-- **A protocol refusal ends the connection.** The violation is the reported cause; the transport is closed as
cleanup, and a cleanup failure does not replace the protocol cause. -/
private def failProtocol {α : Type} (c : Client β) (e : Error) : Async α := do
  liftIO (markFailed c)
  catchE (mapError (Transport.close c.transport c.conn)) (fun _ => pure ())
  throw e

/-! ## The upgrade

The upgrade reads through the same transport `recv?`, with a stop handle that is never resolved, so the head is
read in bounded chunks and nothing after the head is discarded. -/

private def readChunk (transport : Transport β) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (conn : β) (stop : Task.Task Unit) : Async ByteArray := do
  let r ← mapError (Transport.recv? transport hooks clock conn stop none)
  match r with
  | none => throw (.protocol "the upgrade read was stopped")
  | some none => throw (.protocol "EOF during the upgrade")
  | some (some bytes) => return bytes

/-- The upgrade head's byte bound. The read's fuel bounds the number of chunks; this bounds their total, so a
peer that never terminates its response head cannot grow the buffer past a fixed size. -/
private def maxHeadBytes : Nat := 65536

private partial def readHead (transport : Transport β) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (conn : β) (stop : Task.Task Unit) (buf : ByteArray) (fuel : Nat) : Async (String × ByteArray) := do
  if fuel == 0 then throw (.protocol "the upgrade head is too large")
  match Handshake.headEnd buf with
  | some stopAt =>
    if stopAt > maxHeadBytes then throw (.protocol "the upgrade head is too large")
    let head ← match String.fromUTF8? (buf.extract 0 stopAt) with
      | some head => pure head
      | none => throw (.protocol "the upgrade head is not valid UTF-8")
    return (head, buf.extract stopAt buf.size)
  | none =>
    if buf.size > maxHeadBytes then throw (.protocol "the upgrade head is too large")
    let bytes ← readChunk transport hooks clock conn stop
    readHead transport hooks clock conn stop (append buf bytes) (fuel - 1)

private def handshake (transport : Transport β) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (conn : β) (authority target : String) : Async ByteArray := do
  let nonce ← liftIO (IO.getRandomBytes 16)
  let key := Crypto.base64 nonce
  let _ ← mapError (Transport.sendAll transport conn #[(Handshake.request authority target key).toUTF8])
  let stop ← liftIO neverStop
  let (head, rest) ← readHead transport hooks clock conn stop ByteArray.empty 8
  match Handshake.validate key head with
  | .ok _ => return rest
  | .error e => throw (.protocol e)

/-- **Upgrade a connected transport value.** `authority` is the `Host` field and `target` the origin-form request
path; both are validated before the transport is written. `maxMessage` bounds a single data frame's payload and a
reassembled message. The client takes ownership of `conn`: a failed upgrade closes it.

For `ws://` the caller passes a TCP transport and connection; for `wss://` the TLS stream's transport and stream.
No TLS or socket code is reached from this module. -/
def connectOver (transport : Transport α) (hooks : Runtime.Hooks) (clock : Runtime.Clock) (conn : α)
    (authority target : String) (maxMessage : Nat := 8 * 1024 * 1024) : Async (Client α) := do
  match Handshake.validateTarget authority target with
  | .error e =>
    catchE (mapError (Transport.close transport conn)) (fun _ => pure ())
    throw (.protocol e)
  | .ok () => pure ()
  let rest ← catchE (handshake transport hooks clock conn authority target)
    (fun e => do
      catchE (mapError (Transport.close transport conn)) (fun _ => pure ())
      throw e)
  let state ← liftIO (Std.Mutex.new ({ pending := rest } : State))
  return ⟨transport, conn, hooks, clock, state, maxMessage⟩

/-! ## Frames and messages -/

/-- One step of a read: the caller's stop, end of stream, or an event. -/
private inductive Step where
  | stopped
  | eof
  | message (message : Message)

/-- **The milliseconds still owed to this read**, measured from the read's start, so a peer that delivers one
message in many chunks cannot extend the caller's bound past the deadline it chose. `none` means the read has no
deadline. -/
private def remainingMs (c : Client α) (deadline : Option Std.Time.Millisecond.Offset)
    (begun : Option Nat) : Async (Option Int) := do
  match deadline, begun with
  | some offset, some start => do
      let now ← liftIO c.clock.now
      let elapsedMs := (now - start) / 1000000
      return some (offset.toInt - Int.ofNat elapsedMs)
  | _, _ => return none

/-- **One transport read with the deadline still owed to the whole read.** An exhausted budget reports
`.transport .deadline` without reading again, so a peer that delivered chunks just under the bound cannot keep a
message read alive indefinitely. -/
private def nextChunk (c : Client α) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) (begun : Option Nat) :
    Async (Option (Option ByteArray)) := do
  match ← remainingMs c deadline begun with
  | some ms =>
    if ms ≤ 0 then throw (.transport .deadline)
    else
      mapError (Transport.recv? c.transport c.hooks c.clock c.conn stop
        (some (Std.Time.Millisecond.Offset.ofInt ms)))
  | none => mapError (Transport.recv? c.transport c.hooks c.clock c.conn stop none)

mutual
  /-- Read one frame's worth of input, appending to `pending` until a frame decodes. The announced length is
  refused before the payload is buffered, and a message past the bound is refused before it is joined. -/
  private partial def pump (c : Client α) (stop : Task.Task Unit)
      (deadline : Option Std.Time.Millisecond.Offset) (begun : Option Nat) : Async Step := do
    let s ← liftIO (readState c)
    if s.closed then return .eof
    match Frame.decode s.pending with
    | .error e => failProtocol c (.protocol e)
    | .ok (some (frame, rest)) =>
      liftIO (setPending c rest)
      handleFrame c stop deadline begun s frame
    | .ok none =>
      match Frame.announced? s.pending with
      | some (opcode, n) =>
        if opcode == .close || opcode == .ping || opcode == .pong then
          if n > 125 then failProtocol c (.protocol "a control frame announces more than 125 bytes")
          else readMore c stop deadline begun
        else if n > c.maxMessage then
          failProtocol c (.messageLimit c.maxMessage)
        else readMore c stop deadline begun
      | none => readMore c stop deadline begun

  private partial def readMore (c : Client α) (stop : Task.Task Unit)
      (deadline : Option Std.Time.Millisecond.Offset) (begun : Option Nat) : Async Step := do
    let r ← nextChunk c stop deadline begun
    match r with
    | none => return .stopped
    | some none =>
      liftIO (markClosed c false)
      return .eof
    | some (some bytes) =>
      liftIO (appendPending c bytes)
      pump c stop deadline begun

  private partial def handleFrame (c : Client α) (stop : Task.Task Unit)
      (deadline : Option Std.Time.Millisecond.Offset) (begun : Option Nat) (s : State)
      (frame : Frame.Frame) : Async Step := do
    match frame.opcode with
    | .ping =>
      sendFrame c { fin := true, opcode := .pong, payload := frame.payload }
      return .message (.ping frame.payload)
    | .pong => return .message (.pong frame.payload)
    | .close =>
      let (code, reason) ← match closeInfo frame.payload with
        | .ok x => pure x
        | .error e => failProtocol c e
      liftIO (markClosed c true)
      catchE (sendFrame c { fin := true, opcode := .close, payload := frame.payload })
        (fun _ => pure ())
      mapError (Transport.close c.transport c.conn)
      return .message (.close code reason)
    | .text =>
      match s.fragmented with
      | none =>
        if frame.fin then
          if frame.payload.size > c.maxMessage then failProtocol c (.messageLimit c.maxMessage)
          else
            match textOf frame.payload with
            | .ok text => return .message (.text text)
            | .error e => failProtocol c e
        else
          if frame.payload.size > c.maxMessage then failProtocol c (.messageLimit c.maxMessage)
          else
            liftIO (setFragments c (some .text) frame.payload)
            pump c stop deadline begun
      | some _ => failProtocol c (.protocol "a new data frame arrived during fragmentation")
    | .binary =>
      match s.fragmented with
      | none =>
        if frame.fin then
          if frame.payload.size > c.maxMessage then failProtocol c (.messageLimit c.maxMessage)
          else return .message (.binary frame.payload)
        else
          if frame.payload.size > c.maxMessage then failProtocol c (.messageLimit c.maxMessage)
          else
            liftIO (setFragments c (some .binary) frame.payload)
            pump c stop deadline begun
      | some _ => failProtocol c (.protocol "a new data frame arrived during fragmentation")
    | .continuation =>
      match s.fragmented with
      | none => failProtocol c (.protocol "a continuation frame has no message")
      | some opcode =>
        let joined := append s.fragments frame.payload
        if joined.size > c.maxMessage then failProtocol c (.messageLimit c.maxMessage)
        else if frame.fin then
          liftIO (setFragments c none ByteArray.empty)
          if opcode == .text then
            match textOf joined with
            | .ok text => return .message (.text text)
            | .error e => failProtocol c e
          else return .message (.binary joined)
        else
          liftIO (setFragments c s.fragmented joined)
          pump c stop deadline begun
end

/-- **Receive one message or control event, cancelably.** Outer `none` is the caller's stop; `some none` is end
of stream; `some (some message)` is an event. A deadline reports `.transport .deadline`, a closed client
`.transport .closed`, and a second concurrent receive `.busy`. A stop or deadline that wins consumes nothing: the
transport keeps the unread outcome and this layer keeps every byte it had already taken. The deadline bounds the
whole message read, measured from the call, so a peer that delivers one message in several chunks cannot extend
it. -/
def recv? (c : Client α) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) : Async (Option (Option Message)) := do
  let begun ← match deadline with
    | none => pure none
    | some _ => do
        let now ← liftIO c.clock.now
        pure (some now)
  match ← liftIO (acquireRead c) with
  | .error e => throw e
  | .ok () =>
    catchE
      (do
        let step ← pump c stop deadline begun
        liftIO (releaseRead c)
        match step with
        | .stopped => return none
        | .eof => return (some none)
        | .message m => return (some (some m)))
      (fun e => do
        liftIO (releaseRead c)
        throw e)

/-- Receive one message or control event without a stop or deadline. `none` is end of stream. -/
def recv (c : Client α) : Async (Option Message) := do
  let stop ← liftIO neverStop
  match ← recv? c stop none with
  | none => return none
  | some none => return none
  | some (some m) => return (some m)

private def ensureOpen (c : Client α) : Async Unit := do
  let s ← liftIO (readState c)
  if s.closed then throw (.transport .closed)

/-- Send a text message as one text frame. -/
def sendText (c : Client α) (value : String) : Async Unit := do
  ensureOpen c
  sendFrame c { fin := true, opcode := .text, payload := value.toUTF8 }

/-- Send a binary message as one binary frame, byte for byte. -/
def sendBinary (c : Client α) (value : ByteArray) : Async Unit := do
  ensureOpen c
  sendFrame c { fin := true, opcode := .binary, payload := value }

/-! ## Close -/

/-- Read until the peer's close frame, or until the bound or the transport ends. A data frame that arrives
during the close is consumed: the connection is ending. A deadline, a closed transport and an ordinary end of
stream report `false` — the peer's answering close was not observed. A malformed frame, a malformed close payload
and any other transport failure are thrown after the connection is released, so they surface rather than becoming
a plausible `.bounded`. -/
private partial def awaitPeerClose (c : Client α) (wait : Std.Time.Millisecond.Offset) (begun : Nat) :
    Async Bool := do
  let s ← liftIO (readState c)
  match Frame.decode s.pending with
  | .error e => throw (.protocol e)
  | .ok (some (frame, rest)) =>
    liftIO (setPending c rest)
    if frame.opcode == .close then
      let _ ← match closeInfo frame.payload with
        | .ok info => pure info
        | .error e => throw e
      return true
    else awaitPeerClose c wait begun
  | .ok none =>
    let stop ← liftIO neverStop
    let r ← catchE
      (nextChunk c stop (some wait) (some begun))
      (fun e => match e with
        | .transport .deadline => pure (some none : Option (Option ByteArray))
        | .transport .closed => pure (some none : Option (Option ByteArray))
        | _ => throw e)
    match r with
    | none => return false
    | some none => return false
    | some (some bytes) =>
      liftIO (appendPending c bytes)
      awaitPeerClose c wait begun

/-- **Send a close frame and release the transport.** The wait for the peer's answering close frame is bounded by
`wait`, measured from before the close frame is written; `peerClosed` reports that it arrived, `bounded` that the
connection was released without it. Idempotent: a client already closed reports the outcome it recorded. The bound
is the whole wait: a peer that keeps sending frames other than its close cannot hold the close open past `wait`,
and an exhausted budget refuses to read again. A close frame the transport refuses to write, a malformed peer
frame, a malformed close payload and any other transport failure are thrown after the release, never reported as
`.bounded`; a failure of the release itself takes precedence, as with a finalizer. `Transport.sendAll` carries no
deadline, so a write the carrier parks is the carrier's to bound; this layer bounds the wait that follows it. A
reason requires a code and is limited to 123 UTF-8 bytes. -/
def close (c : Client α) (code : Option UInt16 := some 1000) (reason : String := "")
    (wait : Std.Time.Millisecond.Offset := 2000) : Async CloseOutcome := do
  let reasonBytes := reason.toUTF8
  if reasonBytes.size > 123 then throw (.protocol "a close reason exceeds 123 bytes")
  let payload ← match code with
    | none =>
      if !reason.isEmpty then throw (.protocol "a close reason requires a code")
      pure ByteArray.empty
    | some code =>
      if code.toNat < 1000 || code.toNat > 4999 || code == 1004 || code == 1005 ||
          code == 1006 || code == 1015 then
        throw (.protocol s!"close code {code} is not a wire code")
      let hi := (code.toNat / 256).toUInt8
      let lo := (code.toNat % 256).toUInt8
      pure (append (ByteArray.mk #[hi, lo]) reasonBytes)
  let s ← liftIO (readState c)
  if s.closed then
    return (if s.peerClosed then CloseOutcome.peerClosed else CloseOutcome.bounded)
  if s.peerClosed then
    liftIO (markClosed c true)
    mapError (Transport.close c.transport c.conn)
    return CloseOutcome.peerClosed
  let canWait ← liftIO (c.state.atomically do
    let s ← get
    if s.closed then return false
    if s.reading then
      set ({ s with closed := true } : State)
      return false
    set ({ s with closed := true, reading := true } : State)
    return true)
  unless canWait do
    mapError (Transport.close c.transport c.conn)
    return CloseOutcome.bounded
  let begun ← liftIO c.clock.now
  let written ← capture (sendFrame c { fin := true, opcode := .close, payload })
  match written with
  | .error e =>
    liftIO (releaseRead c)
    match ← capture (mapError (Transport.close c.transport c.conn)) with
    | .error cleanup => throw cleanup
    | .ok () => throw e
  | .ok () =>
    let waited ← capture (awaitPeerClose c wait begun)
    liftIO (releaseRead c)
    let released ← capture (mapError (Transport.close c.transport c.conn))
    match waited with
    | .error e =>
      match released with
      | .error cleanup => throw cleanup
      | .ok () => throw e
    | .ok observed =>
      match released with
      | .error e => throw e
      | .ok () =>
        liftIO (setPeerClosed c observed)
        return (if observed then CloseOutcome.peerClosed else CloseOutcome.bounded)

end LeanIn.Net.WebSocket

end

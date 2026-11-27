module

public import LeanIn.Net.Tcp
public import LeanIn.Net.WebSocket.Crypto
public import LeanIn.Net.WebSocket.Frame
public import LeanIn.Net.WebSocket.Handshake

public section
/-!
# RFC 6455 WebSocket client

The handshake and frame codec are pure. This module owns the TCP connection, keeps bytes that arrived after the
upgrade head as the first frame input, and assembles fragmented messages. It is client-only and offers no
extensions, compression or TLS.
-/

namespace LeanIn.Net.WebSocket

abbrev Async (α : Type) := Task.EAsync IO.Error α

inductive Message where
  | text (value : String)
  | binary (value : ByteArray)
  | ping (value : ByteArray)
  | pong (value : ByteArray)
  | close (code : Option UInt16) (reason : String)

structure State where
  pending : ByteArray := ByteArray.empty
  reading : Bool := false
  closed : Bool := false
  fragmented : Option Frame.Opcode := none
  fragments : ByteArray := ByteArray.empty

structure Client where
  private mk ::
  private tcp : Tcp.Client
  private state : Std.Mutex State
  private maxMessage : Nat

private def catchE (a : Task.EAsync IO.Error α) (h : IO.Error → Task.EAsync IO.Error α) :
    Task.EAsync IO.Error α :=
  MonadExcept.tryCatch (m := Task.EAsync IO.Error) a h

private def readState (c : Client) : IO State := c.state.atomically do return (← get)

private def setState (c : Client) (s : State) : IO Unit := c.state.atomically do set s

private def acquireRead (c : Client) : IO Bool :=
  c.state.atomically do
    let s : State ← get
    if s.closed || s.reading then return false
    set ({ s with reading := true } : State)
    return true

private def releaseRead (c : Client) : IO Unit :=
  c.state.atomically do
    let s : State ← get
    set ({ s with reading := false } : State)

private def append (a b : ByteArray) : ByteArray := ByteArray.append a b

private def textOf (b : ByteArray) : Except IO.Error String :=
  match String.fromUTF8? b with
  | some s => pure s
  | none   => throw (.userError "WebSocket: a text message is not valid UTF-8")

private def closeInfo (payload : ByteArray) : Except IO.Error (Option UInt16 × String) := do
  if payload.size == 0 then return (none, "")
  if payload.size == 1 then throw (.userError "WebSocket: a close frame has a one-byte payload")
  let code := ((payload[0]!.toNat <<< 8) ||| payload[1]!.toNat).toUInt16
  if code == 1005 || code == 1006 || code == 1015 then
    throw (.userError s!"WebSocket: close code {code} is not a wire code")
  let reason ← textOf (payload.extract 2 payload.size)
  return (some code, reason)

private def mask : IO ByteArray := IO.getRandomBytes 4

private def sendFrame (c : Client) (frame : Frame.Frame) : Async Unit := do
  let m ← monadLift mask
  match Frame.encode m frame with
  | .error e => throw (.userError e)
  | .ok bytes => Tcp.send c.tcp bytes

private partial def readHead (tcp : Tcp.Client) (buf : ByteArray) (fuel : Nat) :
    Async (String × ByteArray) := do
  if fuel == 0 then throw (.userError "WebSocket: the upgrade head is too large")
  match Handshake.headEnd buf with
  | some stop =>
    let head := String.fromUTF8! (buf.extract 0 stop)
    let rest := buf.extract stop buf.size
    return (head, rest)
  | none =>
    match ← Tcp.recv tcp 4096 with
    | some bytes => readHead tcp (append buf bytes) (fuel - 1)
    | none       => throw (.userError "WebSocket: EOF during the upgrade")

private def handshake (tcp : Tcp.Client) (authority target : String) :
    Async (String × ByteArray) := do
  let nonce ← monadLift (IO.getRandomBytes 16)
  let key := Crypto.base64 nonce
  Tcp.send tcp (Handshake.request authority target key).toUTF8
  let (head, rest) ← readHead tcp ByteArray.empty 8
  match Handshake.validate key head with
  | .ok _ => pure (head, rest)
  | .error e => throw (.userError s!"WebSocket: {e}")

/-- Upgrade a TCP connection and return a WebSocket client. The handshake failure closes the owned socket. -/
def connect (addr : Std.Net.SocketAddress) (authority target : String) :
    Async Client := do
  match Handshake.validateTarget authority target with
  | .error e => throw (.userError s!"WebSocket: {e}")
  | .ok () => pure ()
  let tcp ← Tcp.connect addr
  let result ← catchE (handshake tcp authority target)
    (fun e => do
      Tcp.close tcp
      throw e)
  let (_, rest) := result
  let state ← monadLift (Std.Mutex.new ({ pending := rest } : State))
  return ⟨tcp, state, 8 * 1024 * 1024⟩

mutual
  private partial def processFrame (c : Client) (frame : Frame.Frame) : Async (Option Message) := do
    let s ← monadLift (readState c)
    match frame.opcode with
    | .ping =>
      sendFrame c { fin := true, opcode := .pong, payload := frame.payload }
      return some (.ping frame.payload)
    | .pong => return some (.pong frame.payload)
    | .close =>
      let (code, reason) ← match closeInfo frame.payload with
        | .ok x => pure x
        | .error e => throw e
      let already := s.closed
      monadLift (setState c ({ s with closed := true } : State))
      unless already do
        catchE
          (sendFrame c { fin := true, opcode := .close, payload := frame.payload })
          (fun _ => pure ())
      Tcp.close c.tcp
      return some (.close code reason)
    | .text =>
      match s.fragmented with
      | none =>
        if frame.fin then
          let text ← match textOf frame.payload with
            | .ok x => pure x
            | .error e => throw e
          return some (.text text)
        else
          if frame.payload.size > c.maxMessage then throw (.userError "WebSocket: message limit exceeded")
          monadLift (setState c ({ s with fragmented := some .text, fragments := frame.payload } : State))
          recvLoop c
      | some _ => throw (.userError "WebSocket: a new data frame arrived during fragmentation")
    | .binary =>
      match s.fragmented with
      | none =>
        if frame.fin then return some (.binary frame.payload)
        else
          if frame.payload.size > c.maxMessage then throw (.userError "WebSocket: message limit exceeded")
          monadLift (setState c ({ s with fragmented := some .binary, fragments := frame.payload } : State))
          recvLoop c
      | some _ => throw (.userError "WebSocket: a new data frame arrived during fragmentation")
    | .continuation =>
      match s.fragmented with
      | none => throw (.userError "WebSocket: a continuation has no message")
      | some op =>
        let joined := append s.fragments frame.payload
        if joined.size > c.maxMessage then throw (.userError "WebSocket: message limit exceeded")
        if frame.fin then
          monadLift (setState c ({ s with fragmented := none, fragments := ByteArray.empty } : State))
          if op == .text then
            let text ← match textOf joined with
              | .ok x => pure x
              | .error e => throw e
            return some (.text text)
          else return some (.binary joined)
        else
          monadLift (setState c ({ s with fragments := joined } : State))
          recvLoop c

  private partial def recvLoop (c : Client) : Async (Option Message) := do
    let s ← monadLift (readState c)
    if s.closed then return none
    match Frame.decode s.pending with
    | .error e => throw (.userError e)
    | .ok (some (frame, rest)) =>
      monadLift (setState c ({ s with pending := rest } : State))
      processFrame c frame
    | .ok none =>
      match ← Tcp.recv c.tcp 65536 with
      | some bytes =>
        monadLift (setState c ({ s with pending := append s.pending bytes } : State))
        recvLoop c
      | none => return none
end

/-- Receive one application message or control event. A pending second receive is an error. -/
partial def recv (c : Client) : Async (Option Message) := do
  unless (← monadLift (acquireRead c)) do
    throw (.userError "WebSocket: a receive is already in progress")
  catchE
    (do
      let r ← recvLoop c
      monadLift (releaseRead c)
      return r)
    (fun e => do
      monadLift (releaseRead c)
      throw e)

/-- Send a text message. -/
def sendText (c : Client) (value : String) : Async Unit :=
  sendFrame c { fin := true, opcode := .text, payload := value.toUTF8 }

/-- Send a binary message. -/
def sendBinary (c : Client) (value : ByteArray) : Async Unit :=
  sendFrame c { fin := true, opcode := .binary, payload := value }

/-- Send a close frame and release the transport. A reason requires a code and is limited to 123 UTF-8 bytes. -/
def close (c : Client) (code : Option UInt16 := some 1000) (reason : String := "") : Async Unit := do
  let s ← monadLift (readState c)
  if s.closed then return
  let reasonBytes := reason.toUTF8
  if reasonBytes.size > 123 then throw (.userError "WebSocket: close reason exceeds 123 bytes")
  let payload ← match code with
    | none =>
      if !reason.isEmpty then throw (.userError "WebSocket: a close reason requires a code")
      pure ByteArray.empty
    | some code =>
      let hi := (code.toNat / 256).toUInt8
      let lo := (code.toNat % 256).toUInt8
      pure (ByteArray.append (ByteArray.mk #[hi, lo]) reasonBytes)
  monadLift (setState c ({ s with closed := true } : State))
  catchE
    (sendFrame c { fin := true, opcode := .close, payload := payload })
    (fun _ => pure ())
  Tcp.close c.tcp

end LeanIn.Net.WebSocket

end

module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Io
public import LeanIn.Task.Error

public section
/-!
# A TCP client on LeanIn's own loop

This is the client half of `Runtime.Io`: it uses the same shim, the same event queue and the same `Task.EAsync`
parking as the server-side `Conn`, and it imports neither `Std.Async` nor the HTTP server.

One reader and one writer are admitted at a time. A copy of `Client` names the same lifecycle record, so the
admission checks are shared across copies rather than copied with the structure.
-/

namespace LeanIn.Net.Tcp

abbrev Async (α : Type) := Task.EAsync IO.Error α

/-- The mutable part of a client: the admission bits and the terminal state. -/
structure State where
  /-- A receive is parked or being set up. -/
  reading : Bool := false
  /-- A write is parked or being set up. -/
  writing : Bool := false
  /-- `shutdown` has been requested. -/
  shutting : Bool := false
  /-- `close` has been requested or completed. -/
  closed : Bool := false

/-- A connected TCP socket. The constructor is private; only `connect` creates one. -/
structure Client where
  private mk ::
  private conn : LeanIn.Runtime.Conn
  private state : Std.Mutex State

private def busy (what : String) : IO.Error :=
  .userError s!"Tcp.Client: {what} is already in progress"

private def closedError : IO.Error :=
  .userError "Tcp.Client: the connection is closed"

private def acquire (c : Client) (reading : Bool) : IO Bool :=
  c.state.atomically do
    let s ← get
    if s.closed then return false
    if reading then
      if s.reading then return false
      set { s with reading := true }
    else
      if s.writing || s.shutting then return false
      set { s with writing := true }
    return true

private def release (c : Client) (reading : Bool) : IO Unit :=
  c.state.atomically do
    let s ← get
    set (if reading then { s with reading := false } else { s with writing := false })

private def readState (c : Client) : IO State :=
  c.state.atomically do return (← get)

/-- The error channel for `Async`, written directly so the module does not need a `MonadFinally`
instance for the bare `Async` structure. -/
private def failE (e : IO.Error) : Task.EAsync IO.Error α :=
  Task.EAsync.fail e

private def catchE (a : Task.EAsync IO.Error α)
    (h : IO.Error → Task.EAsync IO.Error α) : Task.EAsync IO.Error α :=
  MonadExcept.tryCatch (m := Task.EAsync IO.Error) a h

/-- Re-expose an `EAsync` action as the underlying `Async` of its `Except` value, so a caller can bind it
without the `EAsync` monad's short-circuit hiding the failure. -/
private def capture (a : Task.EAsync IO.Error α) : Task.EAsync IO.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def beginShutdown (c : Client) : IO Bool :=
  c.state.atomically do
    let s : State ← get
    if s.closed || s.shutting then return false
    set ({ s with shutting := true } : State)
    return true

private def markClosed (c : Client) : IO Bool :=
  c.state.atomically do
    let s ← get
    if s.closed then return false
    set { s with closed := true, reading := false, writing := false }
    return true

/-- **Connect** to a caller-resolved IPv4 address. A refused connect is an `IO.Error`; no `Client` is returned
for a socket that never connected. -/
def connect (addr : Std.Net.SocketAddress)
    (timeout : Std.Time.Millisecond.Offset := 10000) : Task.EAsync IO.Error Client := do
  let ms := timeout.toInt
  let timeoutMs : UInt32 := if ms <= 0 then 0 else ms.toNat.min 0xFFFFFFFF |>.toUInt32
  let conn ← Runtime.Io.connect addr timeoutMs
  let state ← (monadLift (Std.Mutex.new ({} : State) : IO (Std.Mutex State)))
  return ⟨conn, state⟩

/-- Receive up to `maxBytes`, or `none` at end of stream. A second concurrent receive is an error rather than a
second reader racing the first. -/
def recv (c : Client) (maxBytes : UInt64 := 65536)
    (idleTimeout : Option Std.Time.Millisecond.Offset := none) : Task.EAsync IO.Error (Option ByteArray) := do
  unless (← monadLift (acquire c true)) do
    let s ← monadLift (readState c)
    if s.closed then throw closedError else throw (busy "a receive")
  let r ← catchE
    (match idleTimeout with
      | none => Runtime.Io.recv c.conn maxBytes
      | some d => do
        match ← Runtime.Io.recvStall c.conn d maxBytes with
        | none => throw (IO.Error.userError "Tcp.Client: the receive deadline expired")
        | some r => pure r)
    (fun e => do
      monadLift (release c true)
      throw e)
  monadLift (release c true)
  return r

/-- Send one buffer, completing when the native write completed. -/
def send (c : Client) (bytes : ByteArray) : Task.EAsync IO.Error Unit := do
  unless (← monadLift (acquire c false)) do
    let s ← monadLift (readState c)
    if s.closed then throw closedError
    else if s.shutting then throw (IO.Error.userError "Tcp.Client: the write side is shut down")
    else throw (busy "a write")
  catchE (Runtime.Io.send c.conn bytes)
    (fun e => do
      monadLift (release c false)
      throw e)
  monadLift (release c false)

/-- Send several buffers as one write. -/
def sendAll (c : Client) (chunks : Array ByteArray) : Task.EAsync IO.Error Unit := do
  unless (← monadLift (acquire c false)) do
    let s ← monadLift (readState c)
    if s.closed then throw closedError
    else if s.shutting then throw (IO.Error.userError "Tcp.Client: the write side is shut down")
    else throw (busy "a write")
  catchE (Runtime.Io.sendAll c.conn chunks)
    (fun e => do
      monadLift (release c false)
      throw e)
  monadLift (release c false)

/-- Shut down the write side. Repeated shutdown joins the same operation rather than becoming a second one. -/
def shutdown (c : Client) : Task.EAsync IO.Error Unit := do
  let first ← monadLift (beginShutdown c)
  if first then Runtime.Io.shutdown c.conn

/-- Close the connection. Idempotent; a second close returns immediately after the first one has requested the
native close. -/
def close (c : Client) : Task.EAsync IO.Error Unit := do
  if ← monadLift (markClosed c) then Runtime.Io.closeWait c.conn

/-- **Acquire, run, and close on every path.** If cleanup fails, the cleanup failure is reported; the body's
failure is retained only as a local diagnostic path and is not allowed to replace a failed close, matching the
runtime's finalizer precedence. -/
def withClient (addr : Std.Net.SocketAddress)
    (body : Client → Task.EAsync IO.Error α)
    (timeout : Std.Time.Millisecond.Offset := 10000) : Task.EAsync IO.Error α := do
  let c ← connect addr timeout
  let bodyResult ← capture (body c)
  let closeResult ← capture (close c)
  match closeResult with
  | .error e => throw e
  | .ok () =>
    match bodyResult with
    | .ok v => pure v
    | .error e => throw e

end LeanIn.Net.Tcp

end

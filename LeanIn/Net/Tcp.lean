module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Io
public import LeanIn.Task.Error
public import LeanIn.Net.Error

public section
/-!
# A TCP client on LeanIn's own loop

This is the client half of `Runtime.Io`: it uses the same shim, the same event queue and the same `Task.EAsync`
parking as the server-side `Conn`, and it imports neither `Std.Async` nor the HTTP server.

One reader and one writer are admitted at a time. A copy of `Client` names the same lifecycle record, so the
admission checks are shared across copies rather than copied with the structure. `claim` is the exclusive
read-and-write handoff a later layer takes before it owns the socket itself; it is the only admission operation
that reports on `LeanIn.Net.Error` rather than on `IO.Error`.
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
  /-- `claim` has handed the socket to another owner. -/
  claimed : Bool := false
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
    if s.claimed then return false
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

/-- An `IO` action in the transport's error channel. The task layer's own lift is for `EAsync IO.Error`, so the
`LeanIn.Net.Error` channel spells the lift out here rather than gaining a second instance. -/
private def liftIO {α : Type} (act : IO α) : Task.EAsync LeanIn.Net.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def beginShutdown (c : Client) : IO (Except IO.Error Bool) :=
  c.state.atomically do
    let s : State ← get
    if s.claimed then
      return .error (IO.userError "Tcp.Client: the connection is claimed by another owner")
    if s.closed || s.shutting then return .ok false
    set ({ s with shutting := true } : State)
    return .ok true

private def markClosed (c : Client) : IO Bool :=
  c.state.atomically do
    let s ← get
    if s.closed then return false
    set { s with closed := true, reading := false, writing := false }
    return true

/-- The claim's one critical section: closed or shut down refuses with `.closed`, an active read, an active
write, or an earlier claim refuses with `.busy`, and otherwise the claim bit is set and the socket handed out. -/
private def beginClaim (c : Client) : IO (Except LeanIn.Net.Error LeanIn.Runtime.Conn) :=
  c.state.atomically do
    let s ← get
    if s.closed || s.shutting then return .error .closed
    if s.claimed || s.reading || s.writing then return .error .busy
    set { s with claimed := true }
    return .ok c.conn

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

/-- Shut down the write side. Repeated shutdown joins the same operation rather than becoming a second one, and a
closed client is left as it was because its write side is already down. A **claimed** client refuses with an
error naming the state, rather than reporting a shutdown another owner did not ask for. -/
def shutdown (c : Client) : Task.EAsync IO.Error Unit := do
  match ← monadLift (beginShutdown c) with
  | .error e => throw e
  | .ok true => Runtime.Io.shutdown c.conn
  | .ok false => pure ()

/-- Close the connection. Idempotent; a second close returns immediately after the first one has requested the
native close. -/
def close (c : Client) : Task.EAsync IO.Error Unit := do
  if ← monadLift (markClosed c) then Runtime.Io.closeWait c.conn

/-- **Take exclusive read-and-write ownership of the socket.** The claim is atomic over the shared lifecycle
record: a closed or shut-down client refuses with `.closed`, a client with an admitted read or write — or one
already claimed — refuses with the typed `.busy`, and otherwise the claim bit is set and the underlying
`Runtime.Conn` is returned, so a later layer can own both directions without the admission record escaping.

After a claim, `recv`, `send`, `sendAll` and `shutdown` refuse further socket work, while `close` remains
available and idempotent for teardown. An unclaimed client behaves exactly as before. -/
def claim (c : Client) : Task.EAsync LeanIn.Net.Error LeanIn.Runtime.Conn := do
  match ← liftIO (beginClaim c) with
  | .ok conn  => return conn
  | .error e  => throw e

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

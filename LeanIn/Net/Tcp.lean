module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Io
public import LeanIn.Task.Error
public import LeanIn.Net.Error
public import LeanIn.Net.Transport

public section
/-!
# A TCP client on LeanIn's own loop

This is the client half of `Runtime.Io`: it uses the same shim, the same event queue and the same `Task.EAsync`
parking as the server-side `Conn`, and it imports neither `Std.Async` nor the HTTP server.

One reader and one writer are admitted at a time. A copy of `Client` names the same lifecycle record, so the
admission checks are shared across copies rather than copied with the structure. `claim` is the exclusive
read-and-write handoff a later layer takes before it owns the socket itself; it is the only admission operation
that reports on `LeanIn.Net.Error` rather than on `IO.Error`.

**The read path is one long-lived reader task and one `ReadSlot`.** The reader owns every socket read the client
makes: a caller's `recv?` asks the reader for one read (through a private demand gate), the reader parks in
`Runtime.Io.recv`, and it publishes the completed outcome into the client's slot. `recv?` then delegates to
`ReadSlot.recv?`, whose race covers only the non-consuming readiness wait — a stop or deadline winner leaves the
reader and the slot untouched, so the next caller receives the bytes. `recv` uses the same path with a never-set
stop handle, and its read size is the size the request records for the reader.

The reader is started when the client is created and lives as long as the client. It does not keep a socket read
outstanding when no caller has asked for one, so `claim` can take the socket without a reader stealing the next
layer's bytes: the demand gate is part of the same lifecycle record as the admission bits, and a claim or a close
stops the reader under that lock. `close` closes the slot, stops the reader, wakes a parked readiness waiter with
`.closed`, closes the socket and waits for both the native close acknowledgement and the reader's retirement.

**Hostname connects resolve on the loop.** `connectHost` calls `Runtime.Io.resolveHost`, which submits
`uv_getaddrinfo` to the client's own loop: libuv runs the resolver on its threadpool and completes the callback on
the loop, so no carrier calls `getaddrinfo` and no carrier blocks. The resolver returns A and AAAA records in its
own order, and `connectHost` tries each address under one total connect deadline.

**Failures are typed where the operation reports them.** `connectAddr`/`connectHost` report `.dns`, `.connect` or
`.deadline`; `recv?` reports `.deadline`, `.busy`, `.closed` or `.io`; `claim` reports `.busy` or `.closed`. The
established `IO.Error` surface of `connect`, `recv`, `send`, `sendAll`, `shutdown` and `close` is unchanged.
-/

namespace LeanIn.Net.Tcp

abbrev Async (α : Type) := Task.EAsync IO.Error α

/-- The mutable part of a client: the admission bits, the reader's demand gate, and the terminal state. -/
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
  /-- The reader has a socket read outstanding. -/
  inflight : Bool := false
  /-- The reader's completed outcome is buffered in the slot and has not been taken. -/
  buffered : Bool := false
  /-- A caller asked for a read and the reader has not started it yet. -/
  pending : Bool := false
  /-- The size the reader must pass to its next socket read. -/
  pendingSize : UInt64 := 65536
  /-- The reader is parked here; the route is the one it registered with. -/
  waiter : Option (Task.Join Unit × (Task.Item → BaseIO Unit)) := none
  /-- The reader must retire. -/
  readerStop : Bool := false
  /-- The last close's recovery aborted a still-parked native read. Diagnostic, not carrier surface. -/
  abortedRead : Bool := false
  /-- The reader has registered a native read at least once. Diagnostic. -/
  readerStarted : Bool := false
  /-- The reader's current setup has registered and submitted its native read. -/
  readerRegistered : Bool := false
  /-- Diagnostic waiters for the reader's first registration. -/
  startWaiters : List (Task.Join Unit × (Task.Item → BaseIO Unit)) := []
  /-- Callers waiting for the reader's current setup to settle (registered or failed). -/
  setupWaiters : List (Task.Join Unit × (Task.Item → BaseIO Unit)) := []
  /-- The native close has been acknowledged; a failed close is retryable. -/
  nativeClosed : Bool := false
  /-- One close attempt is in progress; later callers join it. -/
  closeInFlight : Bool := false
  /-- Callers waiting for the in-progress close's result. -/
  closeWaiters : List (Task.Join (Except IO.Error Unit) × (Task.Item → BaseIO Unit)) := []
  /-- Diagnostic: how many close calls joined another attempt. -/
  closeJoins : Nat := 0
  /-- Diagnostic: how many close attempts began. -/
  closeAttempts : Nat := 0

/-- A connected TCP socket. The constructor is private; only `connect` creates one. -/
structure Client where
  private mk ::
  private conn : LeanIn.Runtime.Conn
  private state : Std.Mutex State
  private slot : ReadSlot
  /-- The hooks used by this client's own non-cancelable `recv` (`recv?` takes the caller's). -/
  private hooks : Runtime.Hooks
  /-- The live clock used by `recv`'s idle deadline. -/
  private clock : Runtime.Clock
  /-- The reader task, published once it starts. -/
  private reader : IO.Ref (Option (Task.Task Unit))
  /-- Plaintext from a completed slot outcome that a sized read did not return. One consumer (the admitted
  reader) reaches it, and a later read of either shape drains it before asking the reader for more. -/
  private suffix : Std.Mutex ByteArray

private def busy (what : String) : IO.Error :=
  .userError s!"Tcp.Client: {what} is already in progress"

private def closedError : IO.Error :=
  .userError "Tcp.Client: the connection is closed"

/-- The `IO.Error` a typed receive failure reports on the old `recv` surface. The deadline message is the one the
established `TC3` check asserts. -/
private def ioErrorOf (e : LeanIn.Net.Error) : IO.Error :=
  match e with
  | .deadline => .userError "Tcp.Client: the receive deadline expired"
  | .closed   => closedError
  | .busy     => busy "a receive"
  | .connect m | .dns m | .io m => .userError m

/-- An `IO.Error` channel's result as a value on the transport channel, so `recv?` can clear its buffered bit
before it releases admission and then report the failure. -/
private def captureError {α : Type} (a : Task.EAsync LeanIn.Net.Error α) :
    Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- The `IO.Error`-typed read as a value, so the reader can publish a failed read into the slot instead of
retiring on it. -/
private def captureIO {α : Type} (a : Task.EAsync IO.Error α) :
    Task.EAsync LeanIn.Net.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- The reader's own failure is its retirement signal; the client reports it through the slot's `.closed`. -/
private def discardNet {α : Type} (a : Task.EAsync LeanIn.Net.Error α) : Task.Async Unit :=
  ⟨fun k ctx => a.step (fun _ ctx' => k () ctx') ctx⟩

private def withCtx {α : Type} (f : Task.Ctx → IO α) : Task.Async α :=
  ⟨fun k ctx => do
    let v ← f ctx
    k v ctx⟩

/-- The result of the reader's one gate critical section. -/
private inductive GateStep where
  /-- The client is closing or claimed; retire. -/
  | stop
  /-- A caller asked for a read; do it. -/
  | go
  /-- Nothing asked yet; park until a caller does. -/
  | parked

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

/-- The close attempt's result as a value, so a leader can hand it to joiners before it rethrows. -/
private def captureClose (a : Task.EAsync IO.Error Unit) :
    Task.EAsync IO.Error (Except IO.Error Unit) :=
  capture a

/-- An `IO` action in the transport's error channel. The task layer's own lift is for `EAsync IO.Error`, so the
`LeanIn.Net.Error` channel spells the lift out here rather than gaining a second instance. -/
private def liftIO {α : Type} (act : IO α) : Task.EAsync LeanIn.Net.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- Convert an `IO.Error` channel action to the transport channel. -/
private def mapIO {α : Type} (a : Task.EAsync IO.Error α) : Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (LeanIn.Net.Error.ofIO e)) ctx') ctx⟩

/-- Convert the transport channel back to the established `IO.Error` surface, preserving the deadline message
`TC3` asserts. -/
private def mapErrorToIO {α : Type} (a : Task.EAsync LeanIn.Net.Error α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (ioErrorOf e)) ctx') ctx⟩

/-- A stop handle that is never set: the ordinary read's race has no caller stop. -/
private def neverStop : IO (Task.Task Unit) := do
  let cell ← Task.Join.new
  let token ← Task.Cancel.new
  return ⟨cell, token⟩

/-- The reader's registration acknowledgement: set the started bit and resolve every diagnostic waiter outside
the state lock. -/
private def noteReaderStarted (c : Client) : IO Unit := do
  let (starts, setups) ← c.state.atomically do
    let s ← get
    set { s with readerStarted := true, readerRegistered := true,
                 startWaiters := [], setupWaiters := [] }
    return (s.startWaiters, s.setupWaiters)
  for (cell, push) in starts ++ setups do Task.Join.resolveFirst cell push ()

/-- Wait for the reader's current setup to finish (registered or failed), so a close cannot submit the native
close while the reader is between taking its demand and registering the read. -/
private def awaitReadSetup (c : Client) : Task.EAsync LeanIn.Net.Error Unit := do
  let cell ← liftIO (Task.Join.new : IO (Task.Join Unit))
  let token ← liftIO Task.Cancel.new
  let wait ← Task.EAsync.ofAsync (withCtx fun ctx =>
    c.state.atomically do
      let s ← get
      if s.inflight && !s.readerRegistered then
        set { s with setupWaiters := (cell, ctx.resumeShared) :: s.setupWaiters }
        return true
      else return false)
  if wait then
    let _ ← Task.EAsync.ofAsync
      (Task.Async.await (show Task.Task Unit from ⟨cell, token⟩))
    pure ()

/-- **Wait until the reader has registered a native read.** Diagnostic in the same sense as
`ReadSlot.readyCount`: a teardown scenario uses it to know the read is in place before it makes a native close
fail. Not carrier surface. -/
def waitReaderStart (c : Client) : Task.EAsync LeanIn.Net.Error Unit := do
  let cell ← liftIO (Task.Join.new : IO (Task.Join Unit))
  let token ← liftIO Task.Cancel.new
  let immediate ← Task.EAsync.ofAsync (withCtx fun ctx =>
    c.state.atomically do
      let s ← get
      if s.readerStarted then return true
      else
        set { s with startWaiters := (cell, ctx.resumeShared) :: s.startWaiters }
        return false)
  if immediate then return ()
  let _ ← Task.EAsync.ofAsync
    (Task.Async.await (show Task.Task Unit from ⟨cell, token⟩))
  pure ()

/-- Ask the reader for one read of at most `size` bytes, unless one is already outstanding or its outcome is
already buffered. The reader is woken through the route it registered with, because this runs in the caller's
step and the reader belongs to its own. -/
private def requestRead (c : Client) (size : UInt64) : IO Unit := do
  let wake ← c.state.atomically do
    let s ← get
    if s.closed || s.readerStop || s.inflight || s.buffered then
      return none
    else
      set { s with pending := true, pendingSize := size, waiter := none }
      return s.waiter
  match wake with
  | some (cell, push) => Task.Join.resolveFirst cell push ()
  | none              => pure ()

/-- The reader's parked demand wait. A `.go` marks the read in flight under the same lock that a claim or close
reads, so no socket read can start after the handoff or the close. -/
private partial def waitGate (c : Client) : Task.EAsync LeanIn.Net.Error Unit := do
  let cell ← liftIO (Task.Join.new : IO (Task.Join Unit))
  let token ← liftIO Task.Cancel.new
  let step ← Task.EAsync.ofAsync (withCtx fun ctx =>
    c.state.atomically do
      let s ← get
      if s.closed || s.readerStop then return GateStep.stop
      else if s.pending then
        set { s with pending := false, inflight := true, readerRegistered := false }
        return GateStep.go
      else
        set { s with waiter := some (cell, ctx.resumeShared) }
        return GateStep.parked)
  match step with
  | .stop   => throw .closed
  | .go     => pure ()
  | .parked =>
      let _ ← Task.EAsync.ofAsync
        (Task.Async.await (show Task.Task Unit from ⟨cell, token⟩))
      waitGate c

/-- The one reader: wait for a request, read the socket, publish the completed outcome, repeat. A closed slot is
the reader's retirement signal; a close has already marked the client and closed the slot, so there is nothing
left to publish into. -/
private partial def readerLoop (c : Client) : Task.EAsync LeanIn.Net.Error Unit := do
  waitGate c
  let size : UInt64 ← liftIO (c.state.atomically do return (← get).pendingSize)
  let r ← captureIO (Runtime.Io.recvOnRegistered c.conn size (noteReaderStarted c))
  let outcome : Except LeanIn.Net.Error (Option ByteArray) :=
    match r with
    | .ok v    => .ok v
    | .error e => .error (.ofIO e)
  let (live, setups) ← liftIO (c.state.atomically do
    let s ← get
    set { s with inflight := false, buffered := true, setupWaiters := [] }
    return (!s.closed && !s.readerStop, s.setupWaiters))
  for (cell, push) in setups do
    liftIO (Task.Join.resolveFirst cell push ())
  if !live then
    liftIO (c.state.atomically (modify fun s => { s with buffered := false }))
    return ()
  match ← captureError (ReadSlot.publish c.slot outcome) with
  | .ok () => readerLoop c
  | .error _ =>
      -- The slot was closed between the check above and the publication, so the value was not stored.
      liftIO (c.state.atomically (modify fun s => { s with buffered := false }))

/-- Consume one outcome through the cancelling read, then clear the buffered bit iff the outcome was taken. The
`took` decision is made from the read's result rather than from the slot's internals: a readiness win always
returns the outcome or the read failure the reader published, while a stop, a deadline and a closed empty slot
take nothing. -/
private def consume (c : Client) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) := do
  let r ← captureError (ReadSlot.recv? c.slot hooks clock stop deadline)
  let took := match r with
    | .ok (some _) => true
    | .error (.io _) => true   -- the reader's published read failure; the slot's invariant error is the same
    | _ => false
  if took then
    liftIO (c.state.atomically (modify fun s => { s with buffered := false }))
  match r with
  | .ok v    => return v
  | .error e => throw e

/-- Public demand for one read of `size` bytes, used by both `recv` and `recv?`. -/
private def startRead (c : Client) (size : UInt64) : IO Unit := requestRead c size

/-- The number of bytes a read of `size` returns from a buffer of `total`: a zero size takes the whole buffer,
matching the unsized read's "all pending plaintext" rule. -/
private def splitAt (size : UInt64) (total : Nat) : Nat :=
  if size == 0 then total else min size.toNat total

/-- Bytes a previous sized read already took from the slot but did not return. One admitted reader reaches this;
its own step is the only one that changes it. -/
private def takeSuffix (c : Client) (size : UInt64) : IO (Option ByteArray) :=
  c.suffix.atomically do
    let buffered ← get
    if buffered.isEmpty then return none
    else
      let count := splitAt size buffered.size
      set (buffered.extract count buffered.size)
      return some (buffered.extract 0 count)

/-- Retain the part of a slot outcome the caller's maximum did not return, so the next read reports those
bytes before any later socket read. -/
private def storeSuffix (c : Client) (bytes : ByteArray) : IO Unit :=
  c.suffix.atomically do set bytes

private def beginShutdown (c : Client) : IO (Except IO.Error Bool) :=
  c.state.atomically do
    let s : State ← get
    if s.claimed then
      return .error (IO.userError "Tcp.Client: the connection is claimed by another owner")
    if s.closed || s.shutting then return .ok false
    set ({ s with shutting := true } : State)
    return .ok true

/-- A relative deadline as the shim's millisecond budget. -/
private def timeoutMs (timeout : Std.Time.Millisecond.Offset) : UInt32 :=
  let ms := timeout.toInt
  if ms <= 0 then 0 else ms.toNat.min 0xFFFFFFFF |>.toUInt32

/-- Build a client around an already connected socket and start its reader. -/
private def makeClient (conn : Runtime.Conn) : Task.EAsync IO.Error Client := do
  let state ← (monadLift (Std.Mutex.new ({} : State) : IO (Std.Mutex State)))
  let slot ← (monadLift (ReadSlot.new : IO ReadSlot))
  let hooks ← (monadLift Runtime.Hooks.new)
  let reader ← (monadLift (IO.mkRef (none : Option (Task.Task Unit))))
  let suffix ← (monadLift (Std.Mutex.new ByteArray.empty))
  let c : Client :=
    { conn := conn, state := state, slot := slot, hooks := hooks,
      clock := Runtime.Clock.live hooks, reader := reader, suffix := suffix }
  let h ← Task.EAsync.ofAsync (Task.Async.spawn (discardNet (readerLoop c)))
  Task.EAsync.ofAsync (Task.Async.ofIO (reader.set (some h)))
  return c

/-- **Connect** to a caller-resolved address. A refused connect is an `IO.Error`; no `Client` is returned for a
socket that never connected. The reader is started before the client is returned. -/
def connect (addr : Std.Net.SocketAddress)
    (timeout : Std.Time.Millisecond.Offset := 10000) : Task.EAsync IO.Error Client := do
  let conn ← Runtime.Io.connect addr (timeoutMs timeout)
  makeClient conn

/-- Map the runtime's typed connect failure onto the transport channel: an expired connect deadline is
`.deadline`, and every other cause is `.connect` with libuv's description. -/
private def mapConnect {α : Type} (a : Task.EAsync Runtime.Io.ConnectFailure α) :
    Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v                => .ok v
    | .error .timedOut     => .error .deadline
    | .error (.failed msg) => .error (.connect msg)
    | .error (.local msg)  => .error (.io msg)) ctx') ctx⟩

/-- Map a resolution failure onto `.dns`, keeping the resolver's description. -/
private def mapDNS {α : Type} (a : Task.EAsync IO.Error α) : Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v    => .ok v
    | .error e => .error (.dns (toString e))) ctx') ctx⟩

/-- Connect to one resolved address on the transport channel, with a typed connect deadline. -/
private def connectOne (addr : Std.Net.SocketAddress) (ms : UInt32) :
    Task.EAsync LeanIn.Net.Error Client := do
  let conn ← mapConnect (Runtime.Io.connectChecked addr ms)
  mapIO (makeClient conn)

/-- **Connect to a caller-resolved address** on the transport channel: a refused connect is `.connect`, an
expired connect deadline `.deadline`, and a local loop/socket failure `.io`. -/
def connectAddr (addr : Std.Net.SocketAddress)
    (timeout : Std.Time.Millisecond.Offset := 10000) :
    Task.EAsync LeanIn.Net.Error Client :=
  connectOne addr (timeoutMs timeout)

/-- **Connect by host and port**: resolve A and AAAA records under the same total deadline, then try each
address with the remaining budget. A resolution refusal is `.dns`, a local resolution/loop failure is `.io`, an
expired budget or attempt is `.deadline`, a refusal on one address moves to the next, and the last connect
failure is reported if none succeeds. -/
def connectHost (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset := 10000) :
    Task.EAsync LeanIn.Net.Error Client := do
  let requested := timeoutMs timeout
  let total := requested.toNat * 1000000
  let start ← liftIO IO.monoNanosNow
  let hooks ← liftIO Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let resolution ← Task.EAsync.ofAsync (Task.Async.spawn (Runtime.Io.resolveChecked host port))
  let timeoutValue : Except Runtime.Io.ResolveFailure (Array Std.Net.SocketAddress) :=
    .error (.failed "the connect deadline expired during resolution")
  let timeoutTask : Task.Async (Except Runtime.Io.ResolveFailure (Array Std.Net.SocketAddress)) := do
    let _ ← clock.sleep (Std.Time.Millisecond.Offset.ofNat requested.toNat)
    pure timeoutValue
  let limit ← Task.EAsync.ofAsync (Task.Async.spawn timeoutTask)
  let (winner, value) ← Task.EAsync.ofAsync (Runtime.race hooks timeoutValue resolution [limit])
  let addrs : Array Std.Net.SocketAddress ←
    if winner != 0 then throw .deadline
    else match value with
      | .ok a                => pure a
      | .error (.failed m)   => throw (.dns m)
      | .error (.local m)    => throw (.io m)
  if addrs.isEmpty then throw (.dns s!"no A or AAAA records for {host}")
  let mut last : Option LeanIn.Net.Error := none
  for addr in addrs.toList do
    let now ← liftIO IO.monoNanosNow
    let spent := now - start
    if spent >= total then throw .deadline
    let remaining := total - spent
    let ms : UInt32 := ((remaining / 1000000).max 1).min 0xFFFFFFFF |>.toUInt32
    match ← captureError (connectOne addr ms) with
    | .ok c            => return c
    | .error .deadline => throw .deadline
    | .error e         => last := some e
  throw (last.getD (.connect s!"no address of {host} connected"))

/-- The read on the transport channel: admission failures are `.busy`/`.closed`, the slot's outcome is data, an
end of stream is `none`, and a deadline or read failure keeps its typed cause. -/
private def recvChecked (c : Client) (maxBytes : UInt64)
    (idleTimeout : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option ByteArray) := do
  unless (← liftIO (acquire c true)) do
    let s ← liftIO (readState c)
    if s.closed then throw .closed else throw .busy
  match ← liftIO (takeSuffix c maxBytes) with
  | some bytes =>
      liftIO (release c true)
      return some bytes
  | none =>
      liftIO (startRead c maxBytes)
      let stop ← liftIO neverStop
      let r ← captureError (consume c c.hooks c.clock stop idleTimeout)
      match r with
      | .ok (some none) =>
          liftIO (release c true)
          return none
      | .ok (some (some bytes)) =>
          let count := splitAt maxBytes bytes.size
          if count < bytes.size then liftIO (storeSuffix c (bytes.extract count bytes.size))
          liftIO (release c true)
          return some (bytes.extract 0 count)
      | .ok none =>
          liftIO (release c true)
          throw (.io "Tcp.Client: the receive stopped")
      | .error e =>
          liftIO (release c true)
          throw e

/-- **Receive up to `maxBytes`**, or `none` at end of stream. The ordinary read has no caller stop; its idle
deadline is the slot's deadline watcher, so an expiry consumes nothing and a later read still receives the bytes.
A second concurrent receive is an error rather than a second reader racing the first. -/
def recv (c : Client) (maxBytes : UInt64 := 65536)
    (idleTimeout : Option Std.Time.Millisecond.Offset := none) : Task.EAsync IO.Error (Option ByteArray) :=
  mapErrorToIO (recvChecked c maxBytes idleTimeout)

/-- **The cancelable read.** It admits one reader, asks the reader task for one read if none is buffered or in
flight, and delegates the wait to `ReadSlot.recv?`. A stop winner reports `.ok none`; a deadline winner
`.error .deadline`; neither has taken anything from the slot, so the next call receives the bytes. A closed
client, or a closed slot, reports `.error .closed`; a second concurrent caller reports `.error .busy`. -/
def recv? (c : Client) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) := do
  unless (← liftIO (acquire c true)) do
    let s ← liftIO (readState c)
    if s.closed then throw .closed else throw .busy
  match ← liftIO (takeSuffix c 0) with
  | some bytes =>
      liftIO (release c true)
      return some (some bytes)
  | none =>
      liftIO (startRead c 65536)
      let r ← captureError (consume c hooks clock stop deadline)
      liftIO (release c true)
      match r with
      | .ok v    => return v
      | .error e => throw e

/-- **The size-aware cancelable read.** Delegates to the same slot readiness wait as `recv?`, but the returned
chunk is bounded by `maxBytes` after normalization: zero and values above 65,536 become 65,536. Plaintext a
previous sized read took from the slot but did not return is reported first, so the bytes cross exactly once and
in order. A stop winner reports `.ok none`; a deadline `.error .deadline`. -/
def recvSized? (c : Client) (maxBytes : UInt64) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) := do
  unless (← liftIO (acquire c true)) do
    let s ← liftIO (readState c)
    if s.closed then throw .closed else throw .busy
  let size := normalizeReadSize maxBytes
  match ← liftIO (takeSuffix c size) with
  | some bytes =>
      liftIO (release c true)
      return some (some bytes)
  | none =>
      liftIO (startRead c size)
      let r ← captureError (consume c hooks clock stop deadline)
      match r with
      | .ok none =>
          liftIO (release c true)
          return none
      | .ok (some none) =>
          liftIO (release c true)
          return some none
      | .ok (some (some bytes)) =>
          let count := splitAt size bytes.size
          if count < bytes.size then liftIO (storeSuffix c (bytes.extract count bytes.size))
          liftIO (release c true)
          return some (some (bytes.extract 0 count))
      | .error e =>
          liftIO (release c true)
          throw e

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

/-- The write on the transport channel: admission failures are `.busy`/`.closed`, and a write failure is `.io`. -/
private def sendAllChecked (c : Client) (chunks : Array ByteArray) :
    Task.EAsync LeanIn.Net.Error Unit := do
  unless (← liftIO (acquire c false)) do
    let s ← liftIO (readState c)
    if s.closed then throw .closed
    else if s.shutting then throw (.io "Tcp.Client: the write side is shut down")
    else throw .busy
  match ← captureIO (Runtime.Io.sendAll c.conn chunks) with
  | .ok () =>
      liftIO (release c false)
  | .error e =>
      liftIO (release c false)
      throw (.ofIO e)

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

/-- The role of one close call: already done, joining an attempt in flight, or leading a new attempt. -/
private inductive CloseRole where
  | done
  | follower
  | leader

private def closeRole (c : Client) (cell : Task.Join (Except IO.Error Unit)) :
    Task.EAsync IO.Error (CloseRole × Option (Task.Join Unit × (Task.Item → BaseIO Unit))) := do
  let role ← Task.EAsync.ofAsync (withCtx fun ctx =>
    c.state.atomically do
      let s ← get
      -- In-flight first: a successful native acknowledgement is recorded before the reader is joined, so a
      -- caller in that interval must still join the attempt rather than observe "done" early.
      if s.closeInFlight then
        set { s with closeWaiters := (cell, ctx.resumeShared) :: s.closeWaiters,
                     closeJoins := s.closeJoins + 1 }
        return (CloseRole.follower, none)
      else if s.nativeClosed then return (CloseRole.done, none)
      else
        -- Election and the admission cut are one critical section: no read or write can be admitted after
        -- this point by observing a stale `closed`.
        let wake := if s.closed then none else s.waiter
        set { s with closeInFlight := true, closed := true, reading := false, writing := false,
                     readerStop := true, waiter := none }
        return (CloseRole.leader, wake))
  return role

/-- One close attempt: mark the client closed, close the slot, wait for the reader's setup, submit the native
close, abort a still-parked read if it was refused, join the reader, and report the native result. A later call
retries after a failure. -/
private def closeOnce (c : Client) (wake : Option (Task.Join Unit × (Task.Item → BaseIO Unit))) :
    Task.EAsync IO.Error Unit := do
  Task.EAsync.ofAsync (Task.Async.ofIO
    (c.state.atomically do
      let s : State ← get
      set { s with closeAttempts := s.closeAttempts + 1 }))
  match wake with
  | some (cell, push) => monadLift (Task.Join.resolveFirst cell push ())
  | none              => pure ()
  monadLift (ReadSlot.close c.slot)
  -- A read that is between taking its demand and registering would race the native close: wait for that setup
  -- to settle (registered, or failed and retired) before submitting the close.
  let _ ← mapErrorToIO (awaitReadSetup c)
  let closed ← capture (Runtime.Io.closeWait c.conn)
  match closed with
  | .error _ =>
      let took ← Task.EAsync.ofAsync (Task.Async.ofIO (Runtime.Io.abortRead c.conn))
      Task.EAsync.ofAsync (Task.Async.ofIO
        (c.state.atomically do
          let s : State ← get
          set { s with abortedRead := s.abortedRead || took }))
  | .ok () => pure ()
  let reader ← Task.EAsync.ofAsync (Task.Async.ofIO (c.reader.get))
  match reader with
  | some h =>
      let _ ← Task.EAsync.ofAsync (Task.Async.await h)
      pure ()
  | none => pure ()
  match closed with
  | .ok () =>
      -- The attempt is complete only once the reader retired, so a joiner has waited for all of it.
      Task.EAsync.ofAsync (Task.Async.ofIO
        (c.state.atomically do
          let s : State ← get
          set { s with nativeClosed := true }))
  | .error e => throw e

/-- Close the connection. Callers racing one close share a single attempt and its result; after the native close
is acknowledged later calls are no-ops, and after a failed attempt a later call retries and reports the failure
rather than returning success for a socket still open. -/
def close (c : Client) : Task.EAsync IO.Error Unit := do
  let cell ← Task.EAsync.ofAsync
    (Task.Async.ofIO (Task.Join.new : IO (Task.Join (Except IO.Error Unit))))
  let token ← Task.EAsync.ofAsync (Task.Async.ofIO Task.Cancel.new)
  let (role, wake) ← closeRole c cell
  match role with
  | .done => pure ()
  | .follower =>
      let r ← Task.EAsync.ofAsync
        (Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨cell, token⟩))
      match r with
      | .ok ()   => pure ()
      | .error e => throw e
  | .leader =>
      let result ← captureClose (closeOnce c wake)
      let ws ← Task.EAsync.ofAsync (Task.Async.ofIO
        (c.state.atomically do
          let s : State ← get
          set { s with closeInFlight := false, closeWaiters := [] }
          return s.closeWaiters))
      for (cell, push) in ws do
        Task.EAsync.ofAsync (Task.Async.ofIO (Task.Join.resolveFirst cell push result))
      match result with
      | .ok ()   => pure ()
      | .error e => throw e

/-- **How many close calls joined another attempt.** Diagnostic for the concurrent-close scenario, not carrier
surface. -/
def closeJoins (c : Client) : IO Nat :=
  c.state.atomically do return (← get).closeJoins

/-- **How many close attempts began.** Diagnostic for the retry scenario, not carrier surface. -/
def closeAttemptCount (c : Client) : IO Nat :=
  c.state.atomically do return (← get).closeAttempts

/-- **Take exclusive read-and-write ownership of the socket.** The claim is atomic over the shared lifecycle
record: a closed or shut-down client refuses with `.closed`, a client with an admitted read or write, an
outstanding or buffered reader outcome — or one already claimed — refuses with the typed `.busy`, and otherwise
the claim bit is set, the reader is stopped under the same lock, and the underlying `Runtime.Conn` is returned.

After a claim, `recv`, `send`, `sendAll` and `shutdown` refuse further socket work, while `close` remains
available and idempotent for teardown. An unclaimed client behaves exactly as before. -/
def claim (c : Client) : Task.EAsync LeanIn.Net.Error LeanIn.Runtime.Conn := do
  let pair : Except Error LeanIn.Runtime.Conn ×
      Option (Task.Join Unit × (Task.Item → BaseIO Unit)) ←
    liftIO (c.state.atomically do
      let s ← get
      if s.closed || s.shutting then
        return (Except.error Error.closed, none)
      if s.claimed || s.reading || s.writing || s.inflight || s.buffered then
        return (Except.error Error.busy, none)
      set { s with claimed := true, readerStop := true, waiter := none }
      return (Except.ok c.conn, s.waiter))
  let (result, wake) := pair
  match wake with
  | some (cell, push) => liftIO (Task.Join.resolveFirst cell push ())
  | none              => pure ()
  match result with
  | .ok conn => return conn
  | .error e => throw e

/-- **The `Transport` dictionary for a TCP client.** A failed carrier operation maps through
`LeanIn.Net.Error.ofIO`; `recv?` is the slot-backed cancelable read and `close` is the idempotent teardown. -/
def transport : Transport Client where
  recv := fun c size => recvChecked c size none
  sendAll := fun c chunks => sendAllChecked c chunks
  recv? := fun hooks clock c stop deadline => recv? c hooks clock stop deadline
  close := fun c => mapIO (close c)
  recvSized? := some (fun hooks clock c size stop deadline => recvSized? c size hooks clock stop deadline)

/-- **Whether the last close's recovery aborted a still-parked native read.** Diagnostic for the
close-recovery scenario, like `ReadSlot.readyCount`; it is not carrier surface and no carrier branches on it. -/
def abortedRead (c : Client) : IO Bool :=
  c.state.atomically do return (← get).abortedRead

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

module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Io
public import LeanIn.Task.Error
public import LeanIn.Net.Error
public import LeanIn.Net.Resolver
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

**Hostname connects resolve through a `Resolver`.** `connectHost` calls the resolver it is given — by default
`Resolver.default` — once, then tries the returned addresses in order under one total connect deadline measured
from before the lookup. With `happyEyeballsDelay := none` (the default) it keeps the sequential path: an address
is attempted only after the previous one fails. With a delay configured it starts the first address at once and
starts each later address after that delay — or at once when the previous attempt fails — in the resolver's
order; the first success wins and the remaining attempts clean themselves up. `connectAddr` and `connect` take
an already resolved `SocketAddress` and never consult a resolver.

The default resolver is `Runtime.Io.resolveChecked`, which submits `uv_getaddrinfo` to the client's own loop:
libuv runs the platform's `getaddrinfo` on its threadpool and completes the callback on the loop, so no carrier
blocks. That lookup follows the platform's `/etc/hosts` and search domains; those are the default resolver's
semantics, and a custom resolver promises only its own implementation's behaviour. The default keeps the
resolver's A/AAAA order, and the total-deadline race cancels it with the resolution task when the deadline wins.

**Staggered attempts are not cancelled.** A native connect attempt has no cancellation in the runtime, so
`connectHost` never cancels an attempt it has started. If the caller's own computation is cancelled while a
staggered connect is in flight, the attempt tasks continue; an attempt that claims the first success after that
cancellation has no coordinator left to receive or close its `Client`, so that connection may remain unobserved.

**Failures are typed where the operation reports them.** `connectAddr`/`connectHost` report `.dns`, `.connect` or
`.deadline`; a resolver's `.failed` is `.dns` and its `.local` is `.io`. `recv?` reports `.deadline`, `.busy`,
`.closed` or `.io`; `claim` reports `.busy` or `.closed`. The established `IO.Error` surface of `connect`, `recv`,
`send`, `sendAll`, `shutdown` and `close` is unchanged.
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

/- One event on the coordinator's channel for a staggered host connect: an attempt's outcome, the timer that
starts the next address, or the one total budget expiring. It carries no `Client`, so a Retire group can hold
the attempt handles before the client type is declared. -/
private inductive StaggerEvent where
  /-- The attempt at `index` finished; `error` is its typed connect failure when it had one. -/
  | done (index : Nat) (error : Option LeanIn.Net.Error)
  /-- The stagger timer for the next address elapsed. -/
  | startNext
  /-- The total connect budget elapsed. -/
  | expired

/- The Retire group of a staggered host connect. Admission and sealing are one critical section, so a start
either joins the group before the winner is handed off and before the close snapshot, or never submits a native
connect at all. -/
private structure RetireState where
  /-- Admission is closed: no further attempt handle can join. -/
  sealed : Bool := false
  /-- An attempt has claimed the first-success election. -/
  winner : Bool := false
  /-- Every admitted attempt handle, in start order. -/
  handles : Array (Task.Task StaggerEvent) := #[]
  /-- Closes that failed and must be retried, each retaining its client. -/
  failed : Array (Task.EAsync IO.Error Unit) := #[]
  /-- One group-level drain is retrying the retained closes; later callers join it. -/
  draining : Bool := false
  /-- Callers waiting for the active drain's result. -/
  drainWaiters : List (Task.Join (Except IO.Error Unit) × (Task.Item → BaseIO Unit)) := []

/- A shared Retire group for one staggered connect. -/
private structure RetireGroup where
  state : Std.Mutex RetireState

private def RetireGroup.new : IO RetireGroup :=
  return ⟨← Std.Mutex.new ({} : RetireState)⟩

/-- An attempt's admission gate. A start refused by the Retire group wakes on `abort` and never connects. -/
private inductive StartGate where
  | go
  | abort

/-- The coordinator's mutable state for one staggered connect. -/
private structure StaggerRun where
  /-- The next resolver-order index to start. -/
  nextIdx : Nat
  /-- The started attempts, with their resolver-order indices. -/
  active : List (Nat × Task.Task StaggerEvent)
  /-- The armed timer for the next start, if one is pending. -/
  timer? : Option (Task.Task StaggerEvent)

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
  /- The retained cleanup a staggered-connect winner owns; `none` for every other client. -/
  private retire : IO.Ref (Option (Task.EAsync IO.Error Unit))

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

/-- Admit one started attempt handle, unless the Retire group is already sealed. Admission and sealing share the
group's lock, so a handle cannot register after the winner's close snapshot or the no-winner barrier. -/
private def retireAdmit (g : RetireGroup) (h : Task.Task StaggerEvent) : IO Bool :=
  g.state.atomically do
    let s ← get
    if s.sealed then return false
    set { s with handles := s.handles.push h }
    return true

/-- Seal admission and report whether an attempt claimed the first-success election before the seal. -/
private def retireSeal (g : RetireGroup) : IO Bool :=
  g.state.atomically do
    let s ← get
    set { s with sealed := true }
    return s.winner

/-- Whether an attempt has already claimed the election. -/
private def retireWon (g : RetireGroup) : IO Bool :=
  g.state.atomically do return (← get).winner

/-- Claim the first-success election. Every later success is a loser. -/
private def retireClaimWinner (g : RetireGroup) : IO Bool :=
  g.state.atomically do
    let s ← get
    if s.sealed || s.winner then return false
    set { s with winner := true }
    return true

/-- Retain a failed loser close so a later close retries it. -/
private def retireKeepFailed (g : RetireGroup) (a : Task.EAsync IO.Error Unit) : IO Unit :=
  g.state.atomically do
    let s ← get
    set { s with failed := s.failed.push a }

/-- Seal admission and snapshot the handles, in one critical section. -/
private def retireSealAndHandles (g : RetireGroup) :
    IO (Bool × Array (Task.Task StaggerEvent)) :=
  g.state.atomically do
    let s ← get
    set { s with sealed := true }
    return (s.winner, s.handles)

/-- The role of one Retire drain call: nothing to retry, joining an active drain, or leading a new one. -/
private inductive DrainRole where
  | done
  | follower
  | leader

/-- Elect the one leader for a group's retained closes, or register as a follower under the same lock. Every
caller of `drainRetire` therefore either retries the queue itself or waits for the active retry, so a concurrent
close cannot observe an emptied queue and return while the retry is still running. -/
private def drainRole (g : RetireGroup) (cell : Task.Join (Except IO.Error Unit)) :
    Task.EAsync IO.Error DrainRole :=
  Task.EAsync.ofAsync (withCtx fun ctx =>
    g.state.atomically do
      let s ← get
      if s.draining then
        set { s with drainWaiters := (cell, ctx.resumeShared) :: s.drainWaiters }
        return DrainRole.follower
      else if s.failed.isEmpty then
        return DrainRole.done
      else
        set { s with draining := true }
        return DrainRole.leader)

/-- Retry every retained loser close under one group-level leader. A close that fails again is retained for the
next attempt, and the first failure is reported after the whole batch has run. Concurrent callers wait for the
active leader's result instead of observing the cleared queue, and a failed close stays queued for a later
sequential retry. -/
private def drainRetire (g : RetireGroup) : Task.EAsync IO.Error Unit := do
  let cell ← Task.EAsync.ofAsync
    (Task.Async.ofIO (Task.Join.new : IO (Task.Join (Except IO.Error Unit))))
  let token ← Task.EAsync.ofAsync (Task.Async.ofIO Task.Cancel.new)
  match ← drainRole g cell with
  | .done => pure ()
  | .follower =>
      let r ← Task.EAsync.ofAsync
        (Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨cell, token⟩))
      match r with
      | .ok ()   => pure ()
      | .error e => throw e
  | .leader =>
      let actions ← Task.EAsync.ofAsync (Task.Async.ofIO (g.state.atomically do
        let s ← get
        let pending := s.failed
        set { s with failed := #[] }
        return pending))
      let mut retained : Array (Task.EAsync IO.Error Unit) := #[]
      let mut firstErr : Option IO.Error := none
      for a in actions do
        match ← capture a with
        | .ok () => pure ()
        | .error e =>
            retained := retained.push a
            if firstErr.isNone then firstErr := some e
            pure ()
      let result : Except IO.Error Unit :=
        match firstErr with
        | some e => .error e
        | none   => .ok ()
      let ws ← Task.EAsync.ofAsync (Task.Async.ofIO (g.state.atomically do
        let s ← get
        set { s with draining := false, failed := s.failed ++ retained, drainWaiters := [] }
        return s.drainWaiters))
      for (cell, push) in ws do
        Task.EAsync.ofAsync (Task.Async.ofIO (Task.Join.resolveFirst cell push result))
      match result with
      | .ok ()   => pure ()
      | .error e => throw e

/-- Await every admitted attempt, then retry the loser closes that failed. The attempt handles are snapshotted
only after admission is sealed, and each handle completes after its own cleanup attempt, so the Retire drain
that follows sees every retained close. -/
private def retireGroupBarrier (g : RetireGroup) : Task.EAsync IO.Error Unit := do
  let (_, hs) ← Task.EAsync.ofAsync (Task.Async.ofIO (retireSealAndHandles g))
  for h in hs do
    let _ ← Task.EAsync.ofAsync (Task.Async.await h)
    pure ()
  drainRetire g

/-- Run the cleanup a client retained, if it has one. -/
private def retireBarrier (c : Client) : Task.EAsync IO.Error Unit := do
  let cleanup? ← Task.EAsync.ofAsync (Task.Async.ofIO c.retire.get)
  match cleanup? with
  | none          => pure ()
  | some cleanup  => cleanup

/-- Arm a one-shot timer that resolves an event cell on the shared route, so a returning coordinator leaves no
parked task and no unarmed start. -/
private def armStaggerTimer (clock : Runtime.Clock) (shared : Task.Item → BaseIO Unit)
    (ms : Nat) (ev : StaggerEvent) : IO (Task.Task StaggerEvent) := do
  let cell ← Task.Join.new
  let token ← Task.Cancel.new
  clock.schedule (Std.Time.Millisecond.Offset.ofNat ms) token
    (Task.Join.resolveFirst cell shared ev)
  return ⟨cell, token⟩

/-- Make a timer inert without cancelling any connect attempt. -/
private def inertStaggerTask (t : Task.Task StaggerEvent) : IO Unit :=
  t.token.set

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
  let retire ← (monadLift (IO.mkRef (none : Option (Task.EAsync IO.Error Unit))))
  let c : Client :=
    { conn := conn, state := state, slot := slot, hooks := hooks,
      clock := Runtime.Clock.live hooks, reader := reader, retire := retire }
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

/-- The read on the transport channel: admission failures are `.busy`/`.closed`, the slot's outcome is data, an
end of stream is `none`, and a deadline or read failure keeps its typed cause. -/
private def recvChecked (c : Client) (maxBytes : UInt64)
    (idleTimeout : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option ByteArray) := do
  unless (← liftIO (acquire c true)) do
    let s ← liftIO (readState c)
    if s.closed then throw .closed else throw .busy
  liftIO (startRead c maxBytes)
  let stop ← liftIO neverStop
  let r ← captureError (consume c c.hooks c.clock stop idleTimeout)
  liftIO (release c true)
  match r with
  | .ok (some bytes) => return bytes
  | .ok none         => throw (.io "Tcp.Client: the receive stopped")
  | .error e         => throw e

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
  liftIO (startRead c 65536)
  let r ← captureError (consume c hooks clock stop deadline)
  liftIO (release c true)
  match r with
  | .ok v    => return v
  | .error e => throw e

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
  let own : Except IO.Error Unit ← capture (match role with
    | .done => pure ()
    | .follower => do
        let r ← Task.EAsync.ofAsync
          (Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨cell, token⟩))
        match r with
        | .ok ()   => pure ()
        | .error e => throw e
    | .leader => do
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
        | .error e => throw e)
  -- A staggered winner owns the Retire group, and every close call — including one whose own native close is
  -- already done — awaits the admitted attempts and retries the loser closes that failed.
  let cleanup : Except IO.Error Unit ← capture (retireBarrier c)
  match own with
  | .error e => throw e
  | .ok () =>
      match cleanup with
      | .ok ()   => pure ()
      | .error e => throw e

/-- **How many close calls joined another attempt.** Diagnostic for the concurrent-close scenario, not carrier
surface. -/
def closeJoins (c : Client) : IO Nat :=
  c.state.atomically do return (← get).closeJoins

/-- **How many close attempts began.** Diagnostic for the retry scenario, not carrier surface. -/
def closeAttemptCount (c : Client) : IO Nat :=
  c.state.atomically do return (← get).closeAttempts

/-- Map one attempt's outcome onto the coordinator's event channel. -/
private def attemptEvent (index : Nat) (a : Task.EAsync LeanIn.Net.Error Unit) :
    Task.Async StaggerEvent :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.done index (match r with
    | .ok ()    => none
    | .error e  => some e)) ctx') ctx⟩

/-- One staggered attempt: wait until its handle is admitted, connect within the budget left at its start, then
take part in the first-success election. The first success moves its client to the winner; any later success
closes its own client and retains it there when that close fails. -/
private def staggeredAttempt (group : RetireGroup) (winnerCell : Task.Join Client)
    (gate : Task.Task StartGate) (addr : Std.Net.SocketAddress) (ms : UInt32) :
    Task.EAsync LeanIn.Net.Error Unit := do
  match ← Task.EAsync.ofAsync (Task.Async.await gate) with
  | .abort => pure ()
  | .go =>
      match ← captureError (connectOne addr ms) with
      | .error e => throw e
      | .ok c =>
          if ← liftIO (retireClaimWinner group) then
            liftIO (c.retire.set (some (retireGroupBarrier group)))
            let push ← Task.EAsync.ofAsync Task.Async.push
            liftIO (Task.Join.resolveFirst winnerCell push c)
            pure ()
          else
            match ← captureError (mapIO (close c)) with
            | .ok () => pure ()
            | .error _ =>
                liftIO (retireKeepFailed group (close c))

/-- Spawn one attempt behind an admission gate and admit its handle atomically with the Retire group's seal.
The gate is resolved only after admission, so a refused start never submits a native connect. -/
private def startStaggeredAttempt (group : RetireGroup) (winnerCell : Task.Join Client)
    (index : Nat) (addr : Std.Net.SocketAddress) (ms : UInt32) :
    Task.EAsync LeanIn.Net.Error (Option (Task.Task StaggerEvent)) := do
  let gateCell ← liftIO (Task.Join.new : IO (Task.Join StartGate))
  let gateToken ← liftIO Task.Cancel.new
  let gate : Task.Task StartGate := ⟨gateCell, gateToken⟩
  let handle ← Task.EAsync.ofAsync
    (Task.Async.spawn (attemptEvent index (staggeredAttempt group winnerCell gate addr ms)))
  let admitted ← liftIO (retireAdmit group handle)
  let push ← Task.EAsync.ofAsync Task.Async.push
  liftIO (Task.Join.resolveFirst gateCell push
    (if admitted then StartGate.go else StartGate.abort))
  if admitted then return some handle else return none

/-- The native connect timeout left before the total deadline, floored to at least one millisecond as the
existing sequential path does. -/
private def remainingConnectMs (start total : Nat) : IO (Option UInt32) := do
  let now ← IO.monoNanosNow
  let spent := now - start
  if spent >= total then return none
  let remaining := total - spent
  return some ((((remaining / 1000000).max 1).min 0xFFFFFFFF).toUInt32)

/-- The total budget left, rounded up so the coordinator's own deadline does not fire before the budget the
attempts were given. -/
private def remainingCeilMs (start total : Nat) : IO (Option Nat) := do
  let now ← IO.monoNanosNow
  let spent := now - start
  if spent >= total then return none
  let remaining := total - spent
  return some ((remaining + 999999) / 1000000)

/-- Start the next resolver-order address and arm the timer for the one after it. `none` means the total budget
had already expired, so the coordinator finishes without starting anything else. -/
private def startAttemptNow (group : RetireGroup) (winnerCell : Task.Join Client)
    (clock : Runtime.Clock) (shared : Task.Item → BaseIO Unit)
    (addrs : Array Std.Net.SocketAddress) (start total delayMs : Nat) (st : StaggerRun) :
    Task.EAsync LeanIn.Net.Error (Option StaggerRun) := do
  match ← liftIO (remainingConnectMs start total) with
  | none => return none
  | some ms =>
      let index := st.nextIdx
      match addrs[index]? with
      | none => return none
      | some addr =>
        match ← startStaggeredAttempt group winnerCell index addr ms with
        | none => return none
        | some handle =>
          let next := index + 1
          let timer? ←
            if next < addrs.size then
              let t ← liftIO (armStaggerTimer clock shared delayMs StaggerEvent.startNext)
              pure (some t)
            else
              pure (none : Option (Task.Task StaggerEvent))
          return some { nextIdx := next, active := st.active ++ [(index, handle)], timer? := timer? }

/-- Finish a staggered connect that collected no winner: seal admission first, then await every admitted attempt,
then drain and propagate the retained loser closes. If an attempt claimed the election before the seal, hand
its client off instead so a pre-deadline success is not lost. -/
private def finishStagger (group : RetireGroup) (winnerTask : Task.Task Client)
    (terminal : LeanIn.Net.Error) : Task.EAsync LeanIn.Net.Error Client := do
  let (won, hs) ← liftIO (retireSealAndHandles group)
  if won then
    Task.EAsync.ofAsync (Task.Async.await winnerTask)
  else
    for h in hs do
      let _ ← Task.EAsync.ofAsync (Task.Async.await h)
      pure ()
    match ← captureError (mapIO (drainRetire group)) with
    | .ok ()   => throw terminal
    | .error e => throw e

/-- The last failure in resolver order, which is the failure the sequential path reports when every address
fails. -/
private def lastStaggerError (errors : Array (Option LeanIn.Net.Error)) :
    Option LeanIn.Net.Error :=
  errors.toList.foldl (fun acc e => match e with
    | some x => some x
    | none   => acc) none

/-- Run the staggered attempts: start the next address when its delay is due or when the previous attempt
fails, elect the first success, and let every later success clean itself up. The winner is returned without
joining the other attempts; admission is sealed first so nothing can start after the handoff. -/
private partial def staggeredLoop
    (group : RetireGroup) (winnerCell : Task.Join Client) (winnerTask : Task.Task Client)
    (clock : Runtime.Clock) (shared : Task.Item → BaseIO Unit)
    (addrs : Array Std.Net.SocketAddress) (host : String) (start total delayMs : Nat)
    (deadlineTask : Task.Task StaggerEvent)
    (errors : Array (Option LeanIn.Net.Error)) (st : StaggerRun) :
    Task.EAsync LeanIn.Net.Error Client := do
  let events : List (Task.Task StaggerEvent) :=
    match st.active with
    | [] => deadlineTask :: st.timer?.toList
    | (_, h) :: rest =>
        h :: (rest.map (fun p => p.2) ++ st.timer?.toList ++ [deadlineTask])
  let (_, ev) ← Task.EAsync.ofAsync
    (match events with
     | [] => Task.select deadlineTask []
     | h :: hs => Task.select h hs)
  if ← liftIO (retireWon group) then
    -- Seal admission before the client is handed off; no attempt can join after this point.
    let _ ← liftIO (retireSeal group)
    liftIO (inertStaggerTask deadlineTask)
    match st.timer? with
    | some t => liftIO (inertStaggerTask t)
    | none   => pure ()
    Task.EAsync.ofAsync (Task.Async.await winnerTask)
  else
    match ev with
    | .startNext =>
        let st' := { st with timer? := none }
        if st'.nextIdx >= addrs.size then
          staggeredLoop group winnerCell winnerTask clock shared addrs host start total delayMs
            deadlineTask errors st'
        else
          match ← startAttemptNow group winnerCell clock shared addrs start total delayMs st' with
          | none =>
              liftIO (inertStaggerTask deadlineTask)
              finishStagger group winnerTask .deadline
          | some run =>
              staggeredLoop group winnerCell winnerTask clock shared addrs host start total delayMs
                deadlineTask errors run
    | .done index err =>
        let active := st.active.filter (fun p => p.1 != index)
        let errors := match err with
          | some e => errors.set! index (some e)
          | none   => errors
        match err with
        | some .deadline =>
            liftIO (inertStaggerTask deadlineTask)
            match st.timer? with
            | some t => liftIO (inertStaggerTask t)
            | none   => pure ()
            finishStagger group winnerTask .deadline
        | _ =>
            if st.nextIdx < addrs.size then
              -- A failed attempt starts the next address at once rather than holding the stagger.
              match st.timer? with
              | some t => liftIO (inertStaggerTask t)
              | none   => pure ()
              match ← startAttemptNow group winnerCell clock shared addrs start total delayMs
                  { nextIdx := st.nextIdx, active := active, timer? := none } with
              | none =>
                  liftIO (inertStaggerTask deadlineTask)
                  finishStagger group winnerTask .deadline
              | some run =>
                  staggeredLoop group winnerCell winnerTask clock shared addrs host start total delayMs
                    deadlineTask errors run
            else if active.isEmpty then
              liftIO (inertStaggerTask deadlineTask)
              finishStagger group winnerTask
                ((lastStaggerError errors).getD (.connect s!"no address of {host} connected"))
            else
              staggeredLoop group winnerCell winnerTask clock shared addrs host start total delayMs
                deadlineTask errors { st with active := active }
    | .expired =>
        liftIO (inertStaggerTask deadlineTask)
        match st.timer? with
        | some t => liftIO (inertStaggerTask t)
        | none   => pure ()
        finishStagger group winnerTask .deadline

/-- The staggered branch of `connectHost`. One absolute budget is measured from before resolution; the first
address starts at once and later addresses are staggered. -/
private def staggeredConnect (host : String) (addrs : Array Std.Net.SocketAddress)
    (start total : Nat) (delay : Std.Time.Millisecond.Offset) (clock : Runtime.Clock) :
    Task.EAsync LeanIn.Net.Error Client := do
  let delayMs := if delay.toInt <= 0 then 0 else delay.toInt.toNat
  let shared ← Task.EAsync.ofAsync Task.Async.resumeShared
  match ← liftIO (remainingCeilMs start total) with
  | none => throw .deadline
  | some deadlineMs =>
      let deadlineTask ← liftIO (armStaggerTimer clock shared deadlineMs StaggerEvent.expired)
      let winnerCell ← liftIO (Task.Join.new : IO (Task.Join Client))
      let winnerToken ← liftIO Task.Cancel.new
      let winnerTask : Task.Task Client := ⟨winnerCell, winnerToken⟩
      let group ← liftIO RetireGroup.new
      let errors : Array (Option LeanIn.Net.Error) :=
        addrs.map (fun _ => (none : Option LeanIn.Net.Error))
      let st0 : StaggerRun := { nextIdx := 0, active := [], timer? := none }
      match ← startAttemptNow group winnerCell clock shared addrs start total delayMs st0 with
      | none =>
          liftIO (inertStaggerTask deadlineTask)
          throw .deadline
      | some st =>
          staggeredLoop group winnerCell winnerTask clock shared addrs host start total delayMs
            deadlineTask errors st

/-- **Connect by host and port**: resolve once through `resolver` (the cancellation-aware libuv default unless
one is supplied), then try the returned addresses in order with the remaining budget under one total deadline
measured from before the lookup. `happyEyeballsDelay := none` (the default) keeps the sequential path; with a
delay configured the first address starts at once and each later one is staggered in resolver order, with the
first success winning. A resolution refusal is `.dns`, a local resolution/loop failure is `.io`, an expired
budget or attempt is `.deadline`, a refusal on one address moves to the next, and the last connect failure is
reported if none succeeds. Native connect attempts are never cancelled; if the caller's computation is cancelled
while a staggered connect is in flight, an attempt that claims the election afterwards has no coordinator left
to receive or close its `Client`. -/
def connectHost (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset := 10000)
    (resolver : Resolver := Resolver.default)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset := none) :
    Task.EAsync LeanIn.Net.Error Client := do
  let requested := timeoutMs timeout
  let total := requested.toNat * 1000000
  let start ← liftIO IO.monoNanosNow
  let hooks ← liftIO Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let resolution ← Task.EAsync.ofAsync (Task.Async.spawn (resolver.resolve host port.toNat))
  let timeoutValue : Except Runtime.Io.ResolveFailure (Array Resolved) :=
    .error (.failed "the connect deadline expired during resolution")
  let timeoutTask : Task.Async (Except Runtime.Io.ResolveFailure (Array Resolved)) := do
    let _ ← clock.sleep (Std.Time.Millisecond.Offset.ofNat requested.toNat)
    pure timeoutValue
  let limit ← Task.EAsync.ofAsync (Task.Async.spawn timeoutTask)
  let (winner, value) ← Task.EAsync.ofAsync (Runtime.race hooks timeoutValue resolution [limit])
  let addrs : Array Std.Net.SocketAddress ←
    if winner != 0 then throw .deadline
    else match value with
      | .ok resolved         => pure (resolved.map Resolved.address)
      | .error (.failed m)   => throw (.dns m)
      | .error (.local m)    => throw (.io m)
  if addrs.isEmpty then throw (.dns s!"the resolver returned no addresses for {host}")
  match happyEyeballsDelay with
  | none =>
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
  | some delay => staggeredConnect host addrs start total delay clock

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

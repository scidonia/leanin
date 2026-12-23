module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Net
public import LeanIn.Task.Error
public import LeanIn.Net.Error
public import LeanIn.Net.Resolver
public import LeanIn.Net.Transport
public import LeanIn.Net.Capability
import LeanIn.Runtime.OwnerLaneCell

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

**The runtime-managed deadlines come from one clock.** A host connect's total budget, its stagger timers and the
returned client's stored clock — the clock `recv`'s idle deadline is measured on — are one `Runtime.Clock`. The
production entries `connect`, `connectAddr`, `connectHost` and `connectHostRoot` build `Clock.live`, and their
`WithClock` variants take the caller's clock instead; a `WithClock` path never selects a live one. The
per-attempt connect timer is outside that seam: it belongs to the native libuv connect behind
`Runtime.Io.connect`/`connectChecked` and keeps its own timer on every route.

**Staggered attempts are not cancelled.** A native connect attempt has no cancellation in the runtime, so
`connectHost` never cancels an attempt it has started. If the caller's own computation is cancelled while a
staggered connect is in flight, the attempt tasks continue. A connect entered through `connectHostRoot` publishes
its winning client to the root stage from the attempt's own body, so one that succeeds after the root was
cancelled closes its client instead of leaving it open. Plain `connectHost` — including one called inside a
composition that itself runs as a direct root — has no root stage, and an attempt that claims the first success
after that cancellation has no coordinator left to receive or close its `Client`, so that connection may remain
unobserved.

**Failures are typed where the operation reports them.** `connectAddr`/`connectHost` report `.dns`, `.connect` or
`.deadline`; a resolver's `.failed` is `.dns` and its `.local` is `.io`. An explicitly cancelled computation
observes the cancellation value its caller supplied — `.cancelled` on the public path — which stays distinct from
the budget's `.deadline`. `recv?` reports `.deadline`, `.busy`, `.closed` or `.io`; `claim` reports `.busy` or
`.closed`. The established `IO.Error` surface of `connect`, `recv`, `send`, `sendAll`, `shutdown` and `close` is
unchanged.
-/

namespace LeanIn.Net.Tcp

abbrev Async (α : Type) := Task.EAsync IO.Error α

/-- **Who owns the client's one native close submission.** A native close may be submitted once: a second
submission is a second `SUB_CLOSE`, not a harmless repeat. An ordinary close records `intent` as soon as it is
elected, then submits after the reader's setup settles; a direct root's cancellation cleanup may take that
submission over instead, because a close waiting there belongs to the cancelled computation and cannot resume.
`Client.closeGate` serializes the two submitters, so a state that says a submission has started is also a state
no other submitter can be inside. It is public because `State`, which carries it, is a public structure and a
public field may not name a private type. -/
inductive CloseSubmission where
  /-- No close call has recorded submission intent. -/
  | idle
  /-- An ordinary close leader is elected; it will submit once the reader's setup settles. -/
  | intent
  /-- The holder of `Client.closeGate` is issuing, or has just issued, the native submission. Another path
  never observes this for long: the holder keeps the gate until the outcome is recorded. -/
  | starting
  /-- A native close submission was accepted. -/
  | submitted
  /-- A native close submission was refused; the failure is retained so a path that did not make the
  submission reports it rather than submitting again. -/
  | refused (failure : IO.Error)

/-- The mutable part of a client: the admission bits, the reader's demand gate, and the terminal state. -/
structure State where
  /-- A receive is parked or being set up. -/
  reading : Bool := false
  /-- A write is parked or being set up. -/
  writing : Bool := false
  /-- `shutdown` or finish has been requested; writes refuse once set. A caller observing this without
  `writeFinished` set joins the in-flight submission's shared shutdown completion instead of reporting success
  before its result. -/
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
  /-- Who owns the client's one native close submission. -/
  closeSubmission : CloseSubmission := .idle
  /-- A write-side finish or shutdown has completed successfully; a later repeated finish or shutdown is a
  no-op and later writes refuse. -/
  writeFinished : Bool := false
  /-- The terminal typed failure of the first write-side finish attempt, retained for later finish callers. -/
  finishFailed : Option LeanIn.Net.Error := none
  /-- The original carrier failure of the terminal write-side shutdown or finish attempt, retained beside
  `finishFailed` so later `shutdown` callers report the failure instead of idempotent success. The first
  stored failure is kept. -/
  shutdownFailure : Option IO.Error := none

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
  /-- Serializes the ordinary close's native submission step with the direct root's cleanup submission, so
  exactly one of them calls `Runtime.Io.closeWaitWithRefusal`/`Runtime.Io.close` for the connection. -/
  private closeGate : Std.BaseMutex
  private slot : ReadSlot
  /-- The hooks used by this client's own non-cancelable `recv` (`recv?` takes the caller's). -/
  private hooks : Runtime.Hooks
  /-- The clock `recv`'s idle deadline is measured on: the production live clock on `connect`/`connectAddr`, the
  caller's clock on `connectWithClock`/`connectAddrWithClock`. -/
  private clock : Runtime.Clock
  /-- The reader task, published once it starts. -/
  private reader : IO.Ref (Option (Task.Task Unit))
  /- The retained cleanup a staggered-connect winner owns; `none` for every other client. -/
  private retire : IO.Ref (Option (Task.EAsync IO.Error Unit))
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
  | .deadline  => .userError "Tcp.Client: the receive deadline expired"
  | .cancelled => .userError "Tcp.Client: the operation was cancelled"
  | .closed    => closedError
  | .busy      => busy "a receive"
  | .connect m | .dns m | .io m => .userError m

/-- The transport channel's reading of a carrier failure: the runtime's "owning loop is gone" refusal is
`.closed`, because the connection's loop no longer exists and every operation on that handle will be refused; a
handle whose loop is gone is a closed handle. Every other carrier failure keeps its `.io` description. -/
private def ofCarrierIO (e : IO.Error) : LeanIn.Net.Error :=
  if LeanIn.Runtime.Io.isLoopGone e then .closed else .ofIO e

/-- The transport channel's reading of a write-side finish failure: a close refusal or a handle whose owning
loop is gone is `.closed`, because the write side is terminated; every other carrier failure keeps its `.io`
description. -/
private def finishErrorOf (e : IO.Error) : LeanIn.Net.Error :=
  if LeanIn.Runtime.isConnClosed e then .closed else ofCarrierIO e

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

/-- Convert an `IO.Error` channel action to the transport channel through `ofCarrierIO`: a carrier failure that
identifies a released owning loop is `.closed`, and every other failure keeps its `.io` description. -/
private def mapCarrierIO {α : Type} (a : Task.EAsync IO.Error α) : Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (ofCarrierIO e)) ctx') ctx⟩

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
fail. Not carrier surface.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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
    | .error e => .error (ofCarrierIO e)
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
    | .error .closed => true   -- a closed slot, or the reader's published dead-loop refusal, is terminal too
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

/-- Put bytes back ahead of whatever the suffix cell already retains, preserving their original stream
order: restored scanned bytes and over-delivered bytes both precede the bytes a later read has not seen. -/
private def prependSuffix (c : Client) (bytes : ByteArray) : IO Unit := do
  if !bytes.isEmpty then
    c.suffix.atomically do
      let current ← get
      set (bytes ++ current)

/-- The delimiter scan over one admitted TCP reader, with the same suffix-cell discipline as `recvSized?`:
the suffix cell is drained first in bounded windows, an empty suffix refills through the slot's cancelable
read, over-delivered bytes after a hit go back ahead of the retained suffix, and a cap, a stop or a failure
restores every scanned byte ahead of it. `acc` holds the scanned bytes not yet returned or restored; the scan
recompares a bounded tail across refills so a delimiter straddling deliveries is found. -/
private partial def scanUntilClient (c : Client) (delim : ByteArray) (maxLen : Nat)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) (acc : ByteArray) :
    Task.EAsync LeanIn.Net.Error (Option (Option RecvUntilResult)) := do
  let room := maxLen - acc.size
  if room == 0 then
    liftIO (prependSuffix c acc)
    return some (some .capped)
  else
    match ← liftIO (takeSuffix c room.toUInt64) with
    | some chunk =>
        let combined := acc ++ chunk
        let start := acc.size - (delim.size - 1)
        match findDelimiter delim combined start with
        | some e =>
            liftIO (prependSuffix c (combined.extract e combined.size))
            return some (some (.found (combined.extract 0 e)))
        | none =>
            if combined.size >= maxLen then
              liftIO (prependSuffix c combined)
              return some (some .capped)
            else
              scanUntilClient c delim maxLen hooks clock stop deadline combined
    | none =>
        liftIO (startRead c 65536)
        let r ← captureError (consume c hooks clock stop deadline)
        match r with
        | .error e =>
            liftIO (prependSuffix c acc)
            throw e
        | .ok none =>
            liftIO (prependSuffix c acc)
            return none
        | .ok (some none) =>
            if acc.isEmpty then return some none
            else return some (some (.eof acc))
        | .ok (some (some chunk)) =>
            if chunk.isEmpty then
              if acc.isEmpty then return some none
              else return some (some (.eof acc))
            else
              let n := min room chunk.size
              let consumed := chunk.extract 0 n
              let leftover := chunk.extract n chunk.size
              let combined := acc ++ consumed
              let start := acc.size - (delim.size - 1)
              match findDelimiter delim combined start with
              | some e =>
                  let after := combined.extract e combined.size
                  liftIO (prependSuffix c (after ++ leftover))
                  return some (some (.found (combined.extract 0 e)))
              | none =>
                  if combined.size >= maxLen then
                    liftIO (prependSuffix c (combined ++ leftover))
                    return some (some .capped)
                  else
                    liftIO (prependSuffix c leftover)
                    scanUntilClient c delim maxLen hooks clock stop deadline combined

/-- The decision `Tcp.Client.shutdown` takes under the client state lock. A claimed client refuses, a closed
client is done, a stored shutdown or finish failure is reported again, a completed successful shutdown or finish
is done, and an in-flight shutdown or finish (shutting set, writeFinished unset) is joined on the connection's
shared shutdown completion. Only a write side neither shutting nor finished starts a fresh shutdown. -/
private inductive ShutdownDecision where
  /-- Refuse with this failure, or report a stored one. -/
  | error (failure : IO.Error)
  /-- The write side is already down successfully, or the client is closed. -/
  | done
  /-- A shutdown or finish is in flight; join its shared completion and await its actual result. -/
  | join
  /-- This caller starts the shutdown and records its outcome. -/
  | submit

private def beginShutdown (c : Client) : IO ShutdownDecision :=
  c.state.atomically do
    let s : State ← get
    if s.claimed then
      return .error (IO.userError "Tcp.Client: the connection is claimed by another owner")
    if s.closed then return .done
    match s.shutdownFailure with
    | some e => return .error e
    | none =>
        if s.writeFinished then return .done
        else if s.shutting then return .join
        else
          set ({ s with shutting := true } : State)
          return .submit

/-- A relative deadline as the shim's millisecond budget. -/
private def timeoutMs (timeout : Std.Time.Millisecond.Offset) : UInt32 :=
  let ms := timeout.toInt
  if ms <= 0 then 0 else ms.toNat.min 0xFFFFFFFF |>.toUInt32

/-- Build a client around an already connected socket and start its reader. `hooks` are the client's own
registrations for `recv`, and `clock` is what that receive's idle deadline is measured on. -/
private def makeClient (hooks : Runtime.Hooks) (clock : Runtime.Clock) (conn : Runtime.Conn) :
    Task.EAsync IO.Error Client := do
  let state ← (monadLift (Std.Mutex.new ({} : State) : IO (Std.Mutex State)))
  let closeGate ← (monadLift (Std.BaseMutex.new : IO Std.BaseMutex))
  let slot ← (monadLift (ReadSlot.new : IO ReadSlot))
  let reader ← (monadLift (IO.mkRef (none : Option (Task.Task Unit))))
  let retire ← (monadLift (IO.mkRef (none : Option (Task.EAsync IO.Error Unit))))
  let suffix ← (monadLift (Std.Mutex.new ByteArray.empty))
  let c : Client :=
    { conn := conn, state := state, closeGate := closeGate, slot := slot, hooks := hooks,
      clock := clock, reader := reader, retire := retire, suffix := suffix }
  let h ← Task.EAsync.ofAsync (Task.Async.spawn (discardNet (readerLoop c)))
  Task.EAsync.ofAsync (Task.Async.ofIO (reader.set (some h)))
  return c

/-- **Connect** to a caller-resolved address. A refused connect is an `IO.Error`; no `Client` is returned for a
socket that never connected. The reader is started before the client is returned.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connect (addr : Std.Net.SocketAddress)
    (timeout : Std.Time.Millisecond.Offset := 10000) : Task.EAsync IO.Error Client := do
  let conn ← Runtime.Io.connect addr (timeoutMs timeout)
  let hooks ← monadLift Runtime.Hooks.new
  makeClient hooks (Runtime.Clock.live hooks) conn

/-- **Connect** to a caller-resolved address on the caller's clock. The native attempt and the reader are
`connect`'s; the supplied clock is what the returned client's `recv` measures its idle deadline on, and nothing
here selects a live clock. The per-attempt connect timer is still the native one behind `Runtime.Io.connect`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectWithClock (addr : Std.Net.SocketAddress) (clock : Runtime.Clock)
    (timeout : Std.Time.Millisecond.Offset := 10000) : Task.EAsync IO.Error Client := do
  let conn ← Runtime.Io.connect addr (timeoutMs timeout)
  let hooks ← monadLift Runtime.Hooks.new
  makeClient hooks clock conn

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

/-- Connect to one resolved address on the transport channel, with a typed connect deadline. The client is built
with `hooks` as its own registrations and `clock` as its stored clock. -/
private def connectOne (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (addr : Std.Net.SocketAddress) (ms : UInt32) :
    Task.EAsync LeanIn.Net.Error Client := do
  let conn ← mapConnect (Runtime.Io.connectChecked addr ms)
  mapIO (makeClient hooks clock conn)

/-- **Connect to a caller-resolved address** on the transport channel: a refused connect is `.connect`, an
expired connect deadline `.deadline`, and a local loop/socket failure `.io`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectAddr (addr : Std.Net.SocketAddress)
    (timeout : Std.Time.Millisecond.Offset := 10000) :
    Task.EAsync LeanIn.Net.Error Client := do
  let hooks ← liftIO Runtime.Hooks.new
  connectOne hooks (Runtime.Clock.live hooks) addr (timeoutMs timeout)

/-- **Connect to a caller-resolved address on the caller's clock.** The result channels and the native attempt
timer are `connectAddr`'s; the supplied clock is the returned client's stored clock, and nothing here selects a
live clock.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectAddrWithClock (addr : Std.Net.SocketAddress) (clock : Runtime.Clock)
    (timeout : Std.Time.Millisecond.Offset := 10000) :
    Task.EAsync LeanIn.Net.Error Client := do
  let hooks ← liftIO Runtime.Hooks.new
  connectOne hooks clock addr (timeoutMs timeout)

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
A second concurrent receive is an error rather than a second reader racing the first.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recv (c : Client) (maxBytes : UInt64 := 65536)
    (idleTimeout : Option Std.Time.Millisecond.Offset := none) : Task.EAsync IO.Error (Option ByteArray) :=
  mapErrorToIO (recvChecked c maxBytes idleTimeout)

/-- **The cancelable read.** It admits one reader, asks the reader task for one read if none is buffered or in
flight, and delegates the wait to `ReadSlot.recv?`. A stop winner reports `.ok none`; a deadline winner
`.error .deadline`; neither has taken anything from the slot, so the next call receives the bytes. A closed
client, or a closed slot, reports `.error .closed`; a second concurrent caller reports `.error .busy`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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
in order. A stop winner reports `.ok none`; a deadline `.error .deadline`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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

/-- **The delimiter-delimited cancelable read.** It holds the one read admission for the whole scan and
uses the slot-backed read path with the suffix-cell discipline `recvSized?` establishes: the suffix cell is
drained first, empty-suffix refills go through the slot's cancelable read, over-delivered bytes after a hit
are retained ahead of the suffix, and a cap, a stop or a failure restores every scanned byte. The outcome
shapes are `recv?`'s: outer `none` is the caller's stop, `some none` is end of stream with nothing
collected, and `some (some r)` carries `RecvUntilResult`. An empty delimiter returns `found` with no bytes
before any read, and `maxLen = 0` with a nonempty delimiter returns `capped` immediately; `maxLen` is never
normalized, because it bounds the returned slice rather than the carrier's read size.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvUntil? (c : Client) (delim : ByteArray) (maxLen : UInt64)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option RecvUntilResult)) := do
  unless (← liftIO (acquire c true)) do
    let s ← liftIO (readState c)
    if s.closed then throw .closed else throw .busy
  let r ← captureError do
    if delim.size == 0 then
      return some (some (.found ByteArray.empty))
    else if maxLen == 0 then
      return some (some .capped)
    else
      scanUntilClient c delim maxLen.toNat hooks clock stop deadline ByteArray.empty
  liftIO (release c true)
  match r with
  | .ok v    => return v
  | .error e => throw e

/-- Send one buffer, completing when the native write completed.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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

/-- The write on the transport channel: admission failures are `.busy`/`.closed`, a write failure whose owning
loop is gone is `.closed`, and every other write failure is `.io`. -/
private def sendAllChecked (c : Client) (chunks : Array ByteArray) :
    Task.EAsync LeanIn.Net.Error Unit := do
  unless (← liftIO (acquire c false)) do
    let s ← liftIO (readState c)
    if s.closed then throw .closed
    else if s.shutting then throw (.io "Tcp.Client: the write side is shut down")
    else throw .busy
  match ← captureIO (Runtime.Io.sendAllWithRefusal c.conn chunks Runtime.Io.loopGoneError) with
  | .ok () =>
      liftIO (release c false)
  | .error e =>
      liftIO (release c false)
      throw (ofCarrierIO e)

/-- Send several buffers as one write.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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

/-- Shut down the write side. A repeated shutdown, or one concurrent with an in-flight shutdown or finish,
joins the connection's shared shutdown completion rather than making a second native submission or reporting
success before its result; success is reported only after the shutdown or finish completed successfully. A
closed client is left as it was because its write side is already down, and a stored shutdown or finish failure
is reported again rather than as idempotent success. A **claimed** client refuses with an error naming the
state, rather than reporting a shutdown another owner did not ask for.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def shutdown (c : Client) : Task.EAsync IO.Error Unit := do
  match ← monadLift (beginShutdown c) with
  | .error e => throw e
  | .done => pure ()
  | .join | .submit =>
      match ← capture (Runtime.Io.shutdown c.conn) with
      | .ok () =>
          Task.EAsync.ofAsync (Task.Async.ofIO (c.state.atomically do
            let s ← get
            set ({ s with writeFinished := true, shutdownFailure := none } : State)))
      | .error e =>
          Task.EAsync.ofAsync (Task.Async.ofIO (c.state.atomically do
            let s ← get
            if s.shutdownFailure.isSome then pure ()
            else set ({ s with shutdownFailure := some e } : State)))
          throw e

/-- The role of one close call: already done, joining an attempt in flight, or leading a new attempt. -/
private inductive CloseRole where
  | done
  | follower
  | leader

/-- The role decision. It is taken under `Client.closeGate`, so a submission in progress (`starting` in the
record) is either invisible here or has already recorded its `submitted`/`refused` outcome. -/
private def closeRole (c : Client) (cell : Task.Join (Except IO.Error Unit)) :
    Task.EAsync IO.Error (CloseRole × Option (Task.Join Unit × (Task.Item → BaseIO Unit))) := do
  let role ← Task.EAsync.ofAsync (withCtx fun ctx => do
    Std.BaseMutex.lock c.closeGate
    let decided ← c.state.atomically do
      let s ← get
      -- In-flight first: the attempt is concluded only after its own result is recorded, so a caller in that
      -- interval must still join the attempt rather than observe "done" early.
      if s.closeInFlight then
        set { s with closeWaiters := (cell, ctx.resumeShared) :: s.closeWaiters,
                     closeJoins := s.closeJoins + 1 }
        return (CloseRole.follower, none)
      else if s.nativeClosed then return (CloseRole.done, none)
      else
        match s.closeSubmission with
        | .submitted => return (CloseRole.done, none)
        | _ =>
            -- Election and the admission cut are one critical section: no read or write can be admitted
            -- after this point by observing a stale `closed`. A direct root's cleanup may take this
            -- submission over while the attempt waits at `awaitReadSetup`.
            let wake := if s.closed then none else s.waiter
            set { s with closeInFlight := true, closed := true, reading := false, writing := false,
                         readerStop := true, waiter := none, closeSubmission := .intent }
            return (CloseRole.leader, wake)
    Std.BaseMutex.unlock c.closeGate
    return decided)
  return role

/-- What one close submission's first step and its continuation have published. The continuation may run
inline (a refusal, or an acknowledgement already ready) or later on another carrier, and `Client.closeGate` is
a native, non-reentrant mutex: only the thread that locked it may release it, so only that thread may report a
continuation. A continuation arriving before the release stores its result and context here, and the owning
thread reports it once the gate is gone. -/
private structure CloseSubmitGate where
  /-- The gate has been released: a continuation arriving now reports its own result directly. -/
  released : Bool := false
  /-- The result and context a continuation reported while the gate was still held. -/
  inline   : Option (Task.Ctx × Except IO.Error Unit) := none

/-- **Make the ordinary close's native submission, exactly once.** The attempt holds `Client.closeGate` across
`closeWaitWithRefusal`'s first step: that step registers and calls the native submission synchronously, then
either reports a refusal inline or parks on the acknowledgement. Because the gate is held until that step
returns, a direct root's cleanup — which takes the same gate — cannot interleave its own submission. The
`submitted`/`refused` outcome is recorded before the gate is released, so no other path can observe `starting`,
and an acceptance (`.ok true`) is reported only for a submission this attempt itself awaited. A `false` result
means the outcome belongs to another path's submission, which is reported rather than repeated.

The gate is released by this thread alone: `closeWaitWithRefusal`'s continuation can be delivered on another
carrier, and a native mutex must be released by the thread that locked it. A continuation that arrives while the
gate is held therefore does not report to the caller itself — a public continuation can re-enter `close`, which
takes the same non-reentrant gate, so reporting it there would deadlock. It leaves its result and context in the
handshake instead, and this thread reports them after `finally` has recorded the outcome and released the gate.
A continuation that arrives after the release reports its result directly and cannot change the recorded
submission.

The native close reports `Runtime.Io.loopGoneError` when the connection's owning loop has been released. That
canonical refusal is what the attempt records and shares, so a joiner cannot inherit the leader's caller-specific
shape; `closeWith` maps it to each caller's own contract after the attempt settles. -/
private def submitClose (c : Client) : Task.EAsync IO.Error Bool :=
  ⟨fun k ctx => do
    Std.BaseMutex.lock c.closeGate
    let (own, known) ← c.state.atomically do
      let s : State ← get
      match s.closeSubmission with
      | .idle | .intent =>
          set { s with closeSubmission := .starting }
          return (true, (none : Option (Except IO.Error Unit)))
      | .submitted => return (false, some (.ok ()))
      | .refused e => return (false, some (.error e))
      | .starting =>
          -- Unreachable: only the holder of the gate writes `starting`.
          return (false, none)
    match own with
    | false =>
        Std.BaseMutex.unlock c.closeGate
        match known with
        | some result => k (match result with | .ok () => .ok false | .error e => .error e) ctx
        | none => k (.ok false) ctx
    | true =>
        let gateState ← (Std.Mutex.new ({} : CloseSubmitGate) : IO (Std.Mutex CloseSubmitGate))
        let report (result : Except IO.Error Unit) (ctx' : Task.Ctx) : IO Unit :=
          k (match result with | .ok () => .ok true | .error e => .error e) ctx'
        let finish (result : Except IO.Error Unit) (ctx' : Task.Ctx) : IO Unit := do
          let late ← gateState.atomically do
            let g ← get
            if g.released then
              return true
            else
              set { g with inline := some (ctx', result) }
              return false
          if late then report result ctx'
        -- The first step has returned. Take any result its continuation reported inline, record the
        -- submission outcome, release the gate, and only then report the held results to the caller.
        let settle : IO Unit := do
          let first ← gateState.atomically do
            let g ← get
            set { g with inline := none }
            return g.inline
          match first with
          | some (_, .error e) =>
              c.state.atomically do
                let s : State ← get
                set { s with closeSubmission := .refused e }
          | _ =>
              c.state.atomically do
                let s : State ← get
                set { s with closeSubmission := .submitted }
          Std.BaseMutex.unlock c.closeGate
          -- A continuation may have arrived after the capture above but before the release; it is
          -- reported here too, by the thread that no longer holds the gate.
          let rest ← gateState.atomically do
            let g ← get
            set { g with released := true, inline := none }
            return g.inline
          match first with
          | some (ctx', result) => report result ctx'
          | none => pure ()
          match rest with
          | some (ctx', result) => report result ctx'
          | none => pure ()
        -- The attempt records the runtime's canonical loop-gone refusal; `closeWith` maps it per caller.
        let wait : Task.EAsync IO.Error Unit :=
          Runtime.Io.closeWaitWithRefusal c.conn Runtime.Io.loopGoneError
        try
          wait.step finish ctx
        finally
          settle⟩

/-- One close attempt: mark the client closed, close the slot, wait for the reader's setup, submit the native
close — or observe the direct root's cleanup submission — abort a still-parked read if it was refused, join the
reader, and report the native result. A later call retries after a failure. The attempt's close refuses with the
runtime's canonical `loopGoneError`; the caller that observes the result maps it to its own contract. -/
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
  let closed ← capture (submitClose c)
  match closed with
  | .error _ =>
      let took ← Task.EAsync.ofAsync (Task.Async.ofIO (Runtime.Io.abortRead c.conn))
      Task.EAsync.ofAsync (Task.Async.ofIO
        (c.state.atomically do
          let s : State ← get
          set { s with abortedRead := s.abortedRead || took }))
  | .ok _ => pure ()
  let reader ← Task.EAsync.ofAsync (Task.Async.ofIO (c.reader.get))
  match reader with
  | some h =>
      let _ ← Task.EAsync.ofAsync (Task.Async.await h)
      pure ()
  | none => pure ()
  match closed with
  | .ok true =>
      -- This attempt made the submission and awaited its acknowledgement; the attempt is complete only once
      -- the reader retired, so a joiner has waited for all of it.
      Task.EAsync.ofAsync (Task.Async.ofIO
        (c.state.atomically do
          let s : State ← get
          set { s with nativeClosed := true }))
  | .ok false =>
      -- The direct root's cleanup made the submission. It makes no acknowledgement claim, and this attempt
      -- must not claim one for it.
      pure ()
  | .error e => throw e

/-- Close the connection. Callers racing one close share a single attempt and its canonical result. The attempt
reports `Runtime.Io.loopGoneError` when the owning loop has been released, and each caller maps that outcome to
its own contract: an ordinary close reports `Runtime.Io.stoppedLoopError`, while the transport's typed close
keeps `loopGoneError` so `ofCarrierIO` reads a handle whose loop is gone as closed. Every other close failure
passes through unchanged, whoever led the attempt. -/
private def closeWith (c : Client) (loopGone : IO.Error) : Task.EAsync IO.Error Unit := do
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
        | .error e => throw (if Runtime.Io.isLoopGone e then loopGone else e)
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
        | .error e => throw (if Runtime.Io.isLoopGone e then loopGone else e))
  -- A staggered winner owns the Retire group, and every close call — including one whose own native close is
  -- already done — awaits the admitted attempts and retries the loser closes that failed.
  let cleanup : Except IO.Error Unit ← capture (retireBarrier c)
  match own with
  | .error e => throw e
  | .ok () =>
      match cleanup with
      | .ok ()   => pure ()
      | .error e => throw e

/-- Close the connection. Callers racing one close share a single attempt and its result; after the native close
is acknowledged later calls are no-ops, and after a failed attempt a later call retries and reports the failure
rather than returning success for a socket still open. A direct root's cancellation cleanup may take the native
submission over while an attempt is still waiting for the reader's setup; that attempt then reports the
cleanup's submission outcome instead of submitting a second close, and later calls are no-ops because the
submission is recorded even though its acknowledgement is not awaited on the cleanup path. This takeover occurs only while the client is staged by a direct-root `connectHostRoot` before handoff; a client already delivered to an ordinary or nested caller remains that caller's close responsibility.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def close (c : Client) : Task.EAsync IO.Error Unit := closeWith c Runtime.Io.stoppedLoopError

/-- **How many close calls joined another attempt.** Diagnostic for the concurrent-close scenario, not carrier
surface.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def closeJoins (c : Client) : IO Nat :=
  c.state.atomically do return (← get).closeJoins

/-- **How many close attempts began.** Diagnostic for the retry scenario, not carrier surface.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def closeAttemptCount (c : Client) : IO Nat :=
  c.state.atomically do return (← get).closeAttempts

/-! ## The direct root's staged client

A connect entered through the public `Tcp.connectHostRoot` does not hand its client over when the body finishes:
the root cell has not settled yet, and the result-ready continuation may still park. The client is staged instead,
and the root token's settlement decides what happens. A completion takes the staged client and leaves it usable; a
cancellation disposes of it before its value is visible. Staging applies with or without a trace sink; only the
events a settlement reports are conditional. Plain `connectHost` never stages, even when a composition that calls
it runs as a direct root.

A staggered attempt publishes here from its own body at the moment it claims the first-success election. An
attempt runs on its own token rather than the root's, so it still reaches that publication after the root's
cancellation has skipped every continuation of the root's body: a winner whose coordinator is gone is closed by
the attempt instead of being left in a handoff no continuation will read. -/

/-- A produced client waiting for the direct root's settlement. -/
private structure RootStagedClient where
  client : Client
  addr   : Std.Net.SocketAddress
  wonAt  : Nat

/-- The direct root's stage: the client it would hand over, and whether a winning cancellation already claimed
the handoff. The two writers publish or take under this state's lock, so a client produced after the cancellation
is closed by its producer rather than leaking. -/
private structure RootStageState where
  staged : Option RootStagedClient := none
  cancelled : Bool := false

private structure RootStage where
  state : Std.Mutex RootStageState

private def RootStage.new : IO RootStage := return ⟨← Std.Mutex.new ({} : RootStageState)⟩

/-- Publish a produced client for a root whose settlement has not cancelled it. `false` means the cancellation
already took the handoff, so the producer must close the client it holds instead of returning it. -/
private def RootStage.publish (g : RootStage) (c : Client) (addr : Std.Net.SocketAddress) (wonAt : Nat) :
    IO Bool :=
  g.state.atomically do
    let s ← get
    if s.cancelled then return false
    set { s with staged := some { client := c, addr := addr, wonAt := wonAt } }
    return true

/-- Take the staged client for the completion's success callback. The client is not closed: the root is handing
it to the caller. -/
private def RootStage.takeWon (g : RootStage) : IO (Option RootStagedClient) :=
  g.state.atomically do
    let s ← get
    set { s with staged := none }
    return s.staged

/-- Mark the root cancelled and take any staged client for IO cleanup. A later publication is refused. -/
private def RootStage.takeCancelled (g : RootStage) : IO (Option RootStagedClient) :=
  g.state.atomically do
    let s ← get
    set { s with staged := none, cancelled := true }
    return s.staged

/-- **Ensure the client's one native close has been submitted.** The direct root's cleanup calls this after it
cuts admission. It takes `Client.closeGate`, the gate the ordinary close holds across its own submission step,
so the two submissions cannot interleave. From `idle` or `intent` it takes the submission — an ordinary close
waiting at `awaitReadSetup` is exactly the `intent` case — calls the synchronous `Runtime.Io.close`, and records
`submitted` or `refused` before releasing the gate. From `submitted` it does nothing. From `refused` it reports
the retained failure instead of submitting a second close. The outcome, and therefore a refusal's propagation,
exists before the gate is released and before the cancellation value is visible. -/
private def ensureCloseSubmitted (c : Client) : IO Unit := do
  Std.BaseMutex.lock c.closeGate
  let (own, known) ← c.state.atomically do
    let s : State ← get
    match s.closeSubmission with
    | .idle | .intent =>
        set { s with closeSubmission := .starting }
        return (true, (none : Option IO.Error))
    | .submitted => return (false, none)
    | .refused e => return (false, some e)
    | .starting =>
        -- Unreachable: only the holder of the gate writes `starting`, and this call holds it.
        return (false, none)
  if !own then
    Std.BaseMutex.unlock c.closeGate
    match known with
    | some e => throw e
    | none => pure ()
  else
    let failure ←
      try
        Runtime.Io.close c.conn
        pure (none : Option IO.Error)
      catch e => pure (some e)
    c.state.atomically do
      let s : State ← get
      let s := match failure with
        | some e => { s with closeSubmission := .refused e }
        | none   => { s with closeSubmission := .submitted }
      set s
    Std.BaseMutex.unlock c.closeGate
    match failure with
    | some e => throw e
    | none => pure ()

/-- **Cut admission and ensure the native close has been submitted, without waiting.** The direct root's
cancellation cleanup. Before it returns — and therefore before the cancellation value is visible — admission is
cut, the slot is closed, and one native close submission has either been accepted or its refusal has been
thrown. A close already waiting at `awaitReadSetup` is taken over exactly once by `ensureCloseSubmitted`; a
close that already submitted is never submitted again, and a retained refusal is propagated rather than
resubmitted. It makes no claim about the native close acknowledgement, the reader's retirement, or the Retire
barrier; those continue asynchronously. -/
private def closePending (c : Client) : IO Unit := do
  let wake ← c.state.atomically do
    let s ← get
    if s.closed then return none
    let wake := s.waiter
    set { s with closed := true, reading := false, writing := false, readerStop := true, waiter := none }
    return wake
  match wake with
  | some (cell, push) => Task.Join.resolveFirst cell push ()
  | none => pure ()
  -- The slot close stays ahead of the native submission, as it does on the ordinary path. An ordinary close
  -- that already reached the submission closed the slot itself, so this is idempotent for that case.
  let slotFailure ←
    try
      ReadSlot.close c.slot
      pure (none : Option IO.Error)
    catch e => pure (some e)
  let closeFailure ←
    try
      ensureCloseSubmitted c
      pure (none : Option IO.Error)
    catch e => pure (some e)
  let failure := match slotFailure with
    | some e => some e
    | none   => closeFailure
  if let some e := failure then throw e

/-- Close a just-produced client on the transport channel and report the refusal to the step that made it. A step
whose caller is gone but whose own handle must still settle uses this rather than `closeLoser`, which never
resumes: the attempt's completion is what lets the Retire group see it. -/
private def closePendingNet (c : Client) : Task.EAsync LeanIn.Net.Error Unit := do
  let failure ← liftIO
    (try
      closePending c
      pure (none : Option IO.Error)
    catch e => pure (some e))
  match failure with
  | some e => throw (.io (toString e))
  | none   => pure ()

/-- Map one attempt's outcome onto the coordinator's event channel. -/
private def attemptEvent (index : Nat) (a : Task.EAsync LeanIn.Net.Error Unit) :
    Task.Async StaggerEvent :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.done index (match r with
    | .ok ()    => none
    | .error e  => some e)) ctx') ctx⟩

/-- One staggered attempt: wait until its handle is admitted, connect within the budget left at its start, then
take part in the first-success election. A direct root's first success publishes its client to the root stage
from its own body, so the publication does not depend on a continuation of the root's body running: a winner that
arrives after the root was cancelled is closed by this attempt rather than left in a handoff no continuation will
read. A first success on the ordinary route moves its client to the winner. Any later success closes its own
client and retains it there when that close fails. -/
private def staggeredAttempt (group : RetireGroup)
    (winnerCell : Task.Join (Client × Std.Net.SocketAddress))
    (root? : Option RootStage) (clock : Runtime.Clock)
    (gate : Task.Task StartGate) (addr : Std.Net.SocketAddress) (ms : UInt32) :
    Task.EAsync LeanIn.Net.Error Unit := do
  match ← Task.EAsync.ofAsync (Task.Async.await gate) with
  | .abort => pure ()
  | .go =>
      let clientHooks ← liftIO Runtime.Hooks.new
      match ← captureError (connectOne clientHooks clock addr ms) with
      | .error e => throw e
      | .ok c =>
          if ← liftIO (retireClaimWinner group) then
            liftIO (c.retire.set (some (retireGroupBarrier group)))
            match root? with
            | some stage =>
                let wonAt ← liftIO IO.monoNanosNow
                if ← liftIO (stage.publish c addr wonAt) then
                  let push ← Task.EAsync.ofAsync Task.Async.push
                  liftIO (Task.Join.resolveFirst winnerCell push (c, addr))
                  pure ()
                else
                  -- The root's settlement took the handoff first. This attempt runs on its own token, while the
                  -- root's body has stopped running, so the disposal is synchronous here and the attempt still
                  -- settles: a close refusal is its own outcome, reported through `attemptEvent`.
                  closePendingNet c
            | none =>
                let push ← Task.EAsync.ofAsync Task.Async.push
                liftIO (Task.Join.resolveFirst winnerCell push (c, addr))
                pure ()
          else
            match ← captureError (mapIO (close c)) with
            | .ok () => pure ()
            | .error _ =>
                liftIO (retireKeepFailed group (close c))

/-- Spawn one attempt behind an admission gate and admit its handle atomically with the Retire group's seal.
The gate is resolved only after admission, so a refused start never submits a native connect. -/
private def startStaggeredAttempt (group : RetireGroup)
    (winnerCell : Task.Join (Client × Std.Net.SocketAddress))
    (root? : Option RootStage) (clock : Runtime.Clock)
    (index : Nat) (addr : Std.Net.SocketAddress) (ms : UInt32) :
    Task.EAsync LeanIn.Net.Error (Option (Task.Task StaggerEvent)) := do
  let gateCell ← liftIO (Task.Join.new : IO (Task.Join StartGate))
  let gateToken ← liftIO Task.Cancel.new
  let gate : Task.Task StartGate := ⟨gateCell, gateToken⟩
  let handle ← Task.EAsync.ofAsync
    (Task.Async.spawn (attemptEvent index (staggeredAttempt group winnerCell root? clock gate addr ms)))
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
private def startAttemptNow (group : RetireGroup)
    (winnerCell : Task.Join (Client × Std.Net.SocketAddress))
    (root? : Option RootStage)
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
        match ← startStaggeredAttempt group winnerCell root? clock index addr ms with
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
private def finishStagger (group : RetireGroup)
    (winnerTask : Task.Task (Client × Std.Net.SocketAddress))
    (terminal : LeanIn.Net.Error) :
    Task.EAsync LeanIn.Net.Error (Client × Std.Net.SocketAddress) := do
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
    (group : RetireGroup) (winnerCell : Task.Join (Client × Std.Net.SocketAddress))
    (root? : Option RootStage)
    (winnerTask : Task.Task (Client × Std.Net.SocketAddress))
    (clock : Runtime.Clock) (shared : Task.Item → BaseIO Unit)
    (addrs : Array Std.Net.SocketAddress) (host : String) (start total delayMs : Nat)
    (deadlineTask : Task.Task StaggerEvent)
    (errors : Array (Option LeanIn.Net.Error)) (st : StaggerRun) :
    Task.EAsync LeanIn.Net.Error (Client × Std.Net.SocketAddress) := do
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
          staggeredLoop group winnerCell root? winnerTask clock shared addrs host start total delayMs
            deadlineTask errors st'
        else
          match ← startAttemptNow group winnerCell root? clock shared addrs start total delayMs st' with
          | none =>
              liftIO (inertStaggerTask deadlineTask)
              finishStagger group winnerTask .deadline
          | some run =>
              staggeredLoop group winnerCell root? winnerTask clock shared addrs host start total delayMs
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
              match ← startAttemptNow group winnerCell root? clock shared addrs start total delayMs
                  { nextIdx := st.nextIdx, active := active, timer? := none } with
              | none =>
                  liftIO (inertStaggerTask deadlineTask)
                  finishStagger group winnerTask .deadline
              | some run =>
                  staggeredLoop group winnerCell root? winnerTask clock shared addrs host start total delayMs
                    deadlineTask errors run
            else if active.isEmpty then
              liftIO (inertStaggerTask deadlineTask)
              finishStagger group winnerTask
                ((lastStaggerError errors).getD (.connect s!"no address of {host} connected"))
            else
              staggeredLoop group winnerCell root? winnerTask clock shared addrs host start total delayMs
                deadlineTask errors { st with active := active }
    | .expired =>
        liftIO (inertStaggerTask deadlineTask)
        match st.timer? with
        | some t => liftIO (inertStaggerTask t)
        | none   => pure ()
        finishStagger group winnerTask .deadline

/-- The staggered branch of `connectHost`. One absolute budget is measured from before resolution; the first
address starts at once and later addresses are staggered. On a direct root the winning attempt has already
published its client to `root?` when this returns it, so the caller delivers or disposes of that same client
instead of publishing a second time. -/
private def staggeredConnect (host : String) (addrs : Array Std.Net.SocketAddress)
    (start total : Nat) (delay : Std.Time.Millisecond.Offset) (clock : Runtime.Clock)
    (root? : Option RootStage) :
    Task.EAsync LeanIn.Net.Error (Client × Std.Net.SocketAddress) := do
  let delayMs := if delay.toInt <= 0 then 0 else delay.toInt.toNat
  let shared ← Task.EAsync.ofAsync Task.Async.resumeShared
  match ← liftIO (remainingCeilMs start total) with
  | none => throw .deadline
  | some deadlineMs =>
      let deadlineTask ← liftIO (armStaggerTimer clock shared deadlineMs StaggerEvent.expired)
      let winnerCell ← liftIO
        (Task.Join.new : IO (Task.Join (Client × Std.Net.SocketAddress)))
      let winnerToken ← liftIO Task.Cancel.new
      let winnerTask : Task.Task (Client × Std.Net.SocketAddress) := ⟨winnerCell, winnerToken⟩
      let group ← liftIO RetireGroup.new
      let errors : Array (Option LeanIn.Net.Error) :=
        addrs.map (fun _ => (none : Option LeanIn.Net.Error))
      let st0 : StaggerRun := { nextIdx := 0, active := [], timer? := none }
      match ← startAttemptNow group winnerCell root? clock shared addrs start total delayMs st0 with
      | none =>
          liftIO (inertStaggerTask deadlineTask)
          throw .deadline
      | some st =>
          staggeredLoop group winnerCell root? winnerTask clock shared addrs host start total delayMs
            deadlineTask errors st

/-! ## Connect-path telemetry

`connectHost` reports what it observed only when its resolver carries a trace sink. Nothing here runs as a
continuous tracer: each event is emitted from the step that observed it, and with no sink no trace state is
allocated and the path is unchanged.

The in-flight reading belongs to the **traced resolver**, not to the process: `Resolver.withTrace` installs a
gauge with the sink, a lookup through that resolver increments it just before its child is spawned, and the child's
terminal step or the connect that withdraws it decrements it exactly once. Another resolver instance's lookups are
not counted, and a resolver without a sink has no gauge and pays no count update. The runtime's native gauge
(`Runtime.Io.resolveStats`) remains the separate process-wide reading D1 defines. A submitted `uv_getaddrinfo` is
not promised to abort: an already-started lookup may complete after its cancellation is requested, and the
gauge's zero reading is asserted for the queued-before-submission case, not while submitted work is outstanding.

With a sink, an observer is registered on this computation's own token before the resolution and budget children
are published. Publication of both handles and the cancellation's claim happen inside `TraceRun`'s one lock, so
the observer either sees every published child — and withdraws both before reporting `resolveCancelled …
.caller` and `connectCancelled` — or the publication is refused and no child is spawned. The resolution child
claims its own terminal outcome under that lock as it completes, so a cancellation that arrives before the
connect body resumes reports the completion that exists rather than a withdrawal, and the body and the observer
never both report the same resolution. A terminal event that has no resolved record (empty answer, failure,
deadline or caller cancellation) carries the resolver's actual source, not a label inferred from records. With no
sink there is no trace cancellation observer and no trace state; a direct root still registers its settlement
callbacks for staging and disposal. A native connect attempt that has started is still not cancelled: a direct
root's staggered winner publishes to the root stage from the attempt itself, which closes its client when the
stage was already cancelled, while the same winner on an ordinary or nested route has no coordinator left to
receive its `Client`. -/

/-- The value a resolution child produces under the connect path: the resolver's addresses and the actual source
of the path that produced them, on both the success and failure channels. -/
private abbrev TracedResult :=
  Except (Runtime.Io.ResolveFailure × ResolvedSource) (Array Resolved × ResolvedSource)

/-- A handle to one resolution child. -/
private abbrev ResolutionTask := Task.Task TracedResult

/-- The per-call trace state: the resolution and timer children an observer may have to withdraw, the outcome the
resolution child observed, whether the resolution's terminal event and the connect have already been claimed,
and whether this lookup has been retired from its resolver's gauge. Publication and cancellation are serialized by
this state's lock: a child is spawned and stored inside one critical section, and a cancellation claims `finished`
inside the same section, so an observer either sees every published child or the publication never happens. The
resolution child claims `outcome?` under the same lock before it delivers, so exactly one of the body, the
observer and the child decides what the resolution's terminal event is. -/
private structure TraceRun where
  startNanos : Nat
  /-- The resolver child, once spawned and published. -/
  resolution : Option ResolutionTask := none
  /-- The budget timer child, once spawned and published. -/
  limit : Option ResolutionTask := none
  /-- The resolution child's own outcome, recorded before it delivered it. -/
  outcome? : Option TracedResult := none
  /-- The resolution's terminal event has been claimed for emission: the connect body, or a cancellation that
  found no claim, emits it, and never both. -/
  emitted : Bool := false
  /-- The connect's terminal observation has been claimed. -/
  finished : Bool := false
  /-- A direct root's cancellation has claimed the handoff: no later child publication is allowed, no result
  completion after this claim is recorded, and both terminal events are left to the root's settlement
  callback. -/
  cancelling : Bool := false
  /-- The gauge reading recorded when this lookup was retired, so a terminal event the cancellation emits at
  settlement time reports the reading it was retired with. -/
  inflight : Nat := 0
  /-- The lookup has been retired from its resolver's gauge. -/
  retired : Bool := false
  /-- The actual source the resolution reported before it delivered its outcome, when it got that far. -/
  source? : Option ResolvedSource := none
  /-- The monotonic instant at which the resolution child recorded its outcome. A terminal event that reports an
  already-completed resolution uses this instant, not the later one at which the cancellation or the connect
  observed it; only a resolution that has not finished is reported with a cancellation- or deadline-time end. -/
  resolutionEndNanos? : Option Nat := none

/-- Retire this connect's lookup from its traced resolver's gauge exactly once, and return the gauge's reading.
The resolution child, the connect body and a cancellation observer can all reach a retirement path; the per-call
`retired` claim makes every later one a read rather than a second decrement. Without a gauge this is the no-sink
path and does nothing. -/
private def traceRetireInFlight (gauge? : Option TraceGauge) (run? : Option (Std.Mutex TraceRun)) : IO Nat :=
  match gauge?, run? with
  | some gauge, some run =>
      run.atomically do
        let s ← get
        if s.retired then
          liftM (TraceGauge.current gauge)
        else do
          let n ← liftM (TraceGauge.lookupFinished gauge)
          set { s with retired := true, inflight := n }
          return n
  | _, _ => return 0

/-- The traced resolution child claims its own terminal outcome under the run's lock before it delivers it: it
records the result, its actual source and the instant it completed, so a cancellation arriving before the connect
body resumes reports the completion that exists rather than a withdrawal. A cancellation that already claimed the
terminal, or a direct root's cancellation claim, keeps it: a result that completes after that claim is not
recorded, so the root reports the cancellation rather than a completion it outran. The lookup is retired from its
resolver's gauge exactly once before delivery. -/
private def countedTracedResolution (gauge : TraceGauge) (run : Std.Mutex TraceRun)
    (a : Task.Async TracedResult) : Task.Async TracedResult :=
  ⟨fun k ctx => a.step (fun r ctx' => do
    let endNanos ← IO.monoNanosNow
    let source := match r with
      | .ok (_, source) => source
      | .error (_, source) => source
    run.atomically do
      modify fun s =>
        if s.emitted || s.finished || s.cancelling then s
        else { s with outcome? := some r, source? := some source, resolutionEndNanos? := some endNanos }
    let _ ← traceRetireInFlight (some gauge) (some run)
    k r ctx') ctx⟩

/-- The source to report for a terminal event that has no resolved record: the recorded completion source when
the lookup finished before the event, and the resolver's declared source when it did not. -/
private def traceEventSource (resolver : Resolver) (run? : Option (Std.Mutex TraceRun)) :
    IO ResolvedSource :=
  match run? with
  | none => return resolver.source
  | some run =>
      run.atomically do return ((← get).source?).getD resolver.source

private def emitTrace (resolver : Resolver) (event : TraceEvent) : IO Unit :=
  match resolver.trace? with
  | some sink => sink event
  | none      => pure ()

/-- What the connect body got when it claimed the resolution's terminal observation. -/
private structure ResolveTerminalClaim where
  /-- The body emits the resolution's terminal event. -/
  emit : Bool
  /-- The outcome the resolution child recorded before the race was decided, when it got that far. -/
  completed? : Option TracedResult := none
  /-- The instant the resolution child recorded that outcome, when it recorded one. -/
  resolutionEndNanos? : Option Nat := none

/-- Claim the resolution's terminal observation for the connect body. A cancellation, or the child, that already
claimed it makes this non-emitting; so does a direct root's cancellation claim, whose settlement callback owns
the events from that point on. Without a sink there is nothing to claim and the body's ordinary observation is
emitted. -/
private def traceResolveEnded (run? : Option (Std.Mutex TraceRun)) : IO ResolveTerminalClaim :=
  match run? with
  | none => return { emit := true }
  | some run =>
      run.atomically do
        let s ← get
        if s.finished || s.emitted || s.cancelling then return { emit := false }
        set { s with emitted := true }
        return { emit := true, completed? := s.outcome?,
                 resolutionEndNanos? := s.resolutionEndNanos? }

/-- Emit the resolution's terminal event for an outcome the resolution child recorded. -/
private def emitResolveTerminal (resolver : Resolver) (host : String) (port : Nat)
    (startNanos endNanos inflight : Nat) (result : TracedResult) : IO Unit :=
  match result with
  | .ok (resolved, source) =>
      emitTrace resolver
        (.resolveDone host port startNanos endNanos inflight source resolved.size)
  | .error ((.failed m), source) =>
      emitTrace resolver
        (.resolveFailed host port startNanos endNanos inflight (.failed m) source)
  | .error ((.local m), source) =>
      emitTrace resolver
        (.resolveFailed host port startNanos endNanos inflight (.local m) source)

/-- Claim the connect's terminal observation. `false` means a cancellation already claimed it, or a direct
root's cancellation claimed the handoff and left the event to its settlement callback; without a sink there is
nothing to claim. -/
private def traceConnectEnded (run? : Option (Std.Mutex TraceRun)) : IO Bool :=
  match run? with
  | none => return true
  | some run =>
      run.atomically do
        let s ← get
        if s.finished || s.cancelling then return false
        set { s with finished := true }
        return true

/-- What an explicit cancellation must report, decided under the run's lock against the resolution child's and
the body's claims. -/
private structure CancellationClaim where
  /-- The run's state at the claim: the children to withdraw and the source already recorded. -/
  state : TraceRun
  /-- No one claimed the resolution's terminal event yet, so this cancellation emits it. -/
  mustEmit : Bool
  /-- The outcome the resolution child recorded before the cancellation, when it got that far. -/
  completed? : Option TracedResult

/-- Claim both observations for an explicit cancellation. `none` means the connect already reported its end; the
outcome it reports is the one recorded before this claim. -/
private def traceCancellation (run : Std.Mutex TraceRun) : IO (Option CancellationClaim) :=
  run.atomically do
    let s ← get
    if s.finished then return none
    set { s with emitted := true, finished := true }
    return some { state := s, mustEmit := !s.emitted, completed? := s.outcome? }

/-- Spawn one child and return its handle. `Async.spawn` always calls its continuation synchronously, so the
reference is filled before this returns; an empty reference would be an invariant violation, not a fallback. -/
private def spawnChild {α : Type} (step : Task.Async (Task.Task α)) (ctx : Task.Ctx) :
    IO (Task.Task α) := do
  let cell ← IO.mkRef (none : Option (Task.Task α))
  step.step (fun t _ => cell.set (some t)) ctx
  match ← cell.get with
  | some t => return t
  | none   => throw (IO.userError "Tcp.connectHost: a spawned child produced no handle")

/-- **A child whose handle is settled first-wins.** The traced resolution and budget children are cancelled with
`Runtime.Leaf.cancel`, which settles their cells with `Join.resolveFirst`, while the child's own callback settles its
cell as it completes. `Async.spawn` completes through `Join.resolve`, which is loud on a second write; it is right
for an ordinary computation whose one writer owns the handle, and wrong here: `Item.fireWith` checks the token
only before it runs a step, so a callback already executing can outlive its token being set and then find a cell
the cancellation has already settled. This is the same spawn shape — fresh cell and token, the parent's ambient
context, the first step enqueued on the parent's own route with the rebind at the firing index — with
`Join.resolveFirst` at the completion, so whichever writer arrives first is the handle's value and the other is
ignored rather than a defect. The no-sink path keeps `Async.spawn`. -/
private def spawnChildFirst {α : Type} (a : Task.Async α) : Task.Async (Task.Task α) := ⟨fun k ctx => do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  ctx.resume (Task.Item.ofIndexed (some cancel) (fun i =>
    a.step (fun v ctx' => Task.Join.resolveFirst cell ctx'.resume v)
           { ctx.rebind i with cancel := cancel }))
  k ⟨cell, cancel⟩ ctx⟩

/-- **Publish the resolution and budget children atomically against cancellation.** The lock is held across both
spawns and their stores, so a cancellation either runs before publication and leaves `finished` set (the body
then spawns nothing), or runs after it and sees both handles to withdraw. This is the linearization that the
previous separate spawn/store sequence lacked. -/
private def publishChildren (run : Std.Mutex TraceRun) (ctx : Task.Ctx)
    (resolutionStep limitStep : Task.Async ResolutionTask) :
    IO (Option ResolutionTask × Option ResolutionTask) :=
  run.atomically do
    let s ← get
    if s.finished || s.cancelling then return (none, none)
    let resolution ← liftM (spawnChild resolutionStep ctx)
    let limit ← liftM (spawnChild limitStep ctx)
    set { s with resolution := some resolution, limit := some limit }
    return (some resolution, some limit)

/-- The observer installed when a trace sink is present. It claims the cancellation against publication, so every
published child is in `state`, then withdraws both children even if the first withdrawal refuses, retires the
lookup from the gauge, and reports the terminal events. A resolution that already completed reports its own
outcome, not a withdrawal. The first withdrawal failure is rethrown after the events, so a native refusal cannot
suppress the gauge retirement or the events; the cancellation still does not claim that a submitted lookup aborted.
-/
private def traceCancelled (resolver : Resolver) (run : Std.Mutex TraceRun) (gauge : TraceGauge)
    (host : String) (port : Nat) (hooks : Runtime.Hooks) (push : Task.Item → BaseIO Unit)
    (cancelValue : TracedResult) : IO Unit := do
  match ← traceCancellation run with
  | none => pure ()
  | some claim =>
      let state := claim.state
      let failures ← IO.mkRef (none : Option IO.Error)
      let withdraw (child? : Option ResolutionTask) : IO Unit := do
        match child? with
        | some child =>
            try
              Runtime.Leaf.cancel hooks child push cancelValue
            catch e => do
              if (← failures.get).isNone then failures.set (some e) else pure ()
        | none => pure ()
      withdraw state.resolution
      withdraw state.limit
      let endNanos ← IO.monoNanosNow
      let resolutionEnd := (state.resolutionEndNanos?).getD endNanos
      let inflight ← traceRetireInFlight (some gauge) (some run)
      let source := (state.source?).getD resolver.source
      if claim.mustEmit then
        match claim.completed? with
        | some result =>
            emitResolveTerminal resolver host port state.startNanos resolutionEnd inflight result
        | none =>
            emitTrace resolver
              (.resolveCancelled host port state.startNanos endNanos inflight .caller source)
      emitTrace resolver (.connectCancelled host port endNanos source)
      -- The task layer cannot reach this computation's registry, so an observer that captures the `Hooks` its
      -- own runtime paths registered under retires them here, during the cancellation's finalization. A
      -- `Task.cancel` that drains this observer therefore retires the same registrations `Runtime.Leaf.cancel` would.
      hooks.retire
      match ← failures.get with
      | some e => throw e
      | none => pure ()

/-- Run a connect's final step and then remove its cancellation observer on every ordinary outcome. A
cancellation itself removes the observer before it runs, so the cleanup never races it. -/
private def traceFinally {ε α : Type} (a : Task.EAsync ε α) (cleanup : IO Unit) :
    Task.EAsync ε α :=
  ⟨fun k ctx => a.step (fun r ctx' => do cleanup; k r ctx') ctx⟩

/-- A step that never resumes: the caller's cancellation owns the handle, so the body must not resolve it. -/
private def abandonConnect {α : Type} : Task.EAsync LeanIn.Net.Error α := ⟨fun _ _ => pure ()⟩

/-! ## The direct root's settlement callbacks

The root stage itself is defined beside the staggered attempts, because a direct root's winning attempt publishes
there from its own body. A completion takes the staged client and leaves it usable, reporting `.connectWon` when
the resolver carries a trace sink; a cancellation runs the loser cleanup — admission cut and native close
submission — before its value is visible, so the staged client refuses writes and a traced root reports
`.connectCancelled` exactly once. Cleanup applies with or without a sink; only the events are conditional. An
ordinary `Task.Async.spawn` or a nested `connectHost` call registers no root observer and keeps its existing
ownership: its client transfers ownership at the handoff, so a later enclosing-task cancellation is the caller's
exposure rather than a root cleanup. -/

/-- **Dispose a client whose handoff a cancellation took.** The producing step is already past the point where a
caller could receive the client, so the cleanup is the synchronous admission cut and native-close submission:
a public `Tcp.send` observes the client-closed refusal and the loop owns the close. It runs in the step's own
body rather than as a task step, so a set token does not skip it, and the IO refusal is rethrown once the
cancellation's terminal events have claimed the result. -/
private def closeLoser {α : Type} (c : Client) : Task.EAsync LeanIn.Net.Error α := do
  let failure ← liftIO
    (try
      closePending c
      pure (none : Option IO.Error)
    catch e => pure (some e))
  match failure with
  | some e => throw (.io (toString e))
  | none   => abandonConnect

/-- The direct root's pre-cancellation observer: stop a later child publication, withdraw the resolution and
budget children, and retire the lookup from its gauge. Its claim under the run's lock is the linearization
point that freezes the record: a resolution completion recorded before it is reported with its own instant, and
one that completes after it is refused. It deliberately does not claim or emit the connect's terminal event;
that is the settlement callback's job, so the event follows the root cell's actual winner. -/
private def traceWithdrawRoot (run : Std.Mutex TraceRun) (gauge : TraceGauge)
    (hooks : Runtime.Hooks) (push : Task.Item → BaseIO Unit) (cancelValue : TracedResult) : IO Unit := do
  let state ← run.atomically do
    let s ← get
    set { s with cancelling := true }
    return s
  let failures ← IO.mkRef (none : Option IO.Error)
  let withdraw (child? : Option ResolutionTask) : IO Unit := do
    match child? with
    | some child =>
        try
          Runtime.Leaf.cancel hooks child push cancelValue
        catch e => do
          if (← failures.get).isNone then failures.set (some e) else pure ()
    | none => pure ()
  withdraw state.resolution
  withdraw state.limit
  let _ ← traceRetireInFlight (some gauge) (some run)
  -- The observer's own `Hooks` retire here: a `Task.cancel` drains this observer and has no `Hooks` of its own,
  -- so finalization is where the traced connect's registrations leave the registry.
  hooks.retire
  match ← failures.get with
  | some e => throw e
  | none   => pure ()

/-- The direct root's cancellation settlement callback: dispose the staged client and report the cancellation
terminal events. The pre-observer already withdrew the children, retired the gauge and froze the record; this
claims both terminal observations under the run's lock, so exactly one `.connectCancelled` is emitted for the
winning cancellation. A resolution recorded before the freeze is reported with its own completion instant, and a
resolution with no such record is reported as a withdrawal. -/
private def rootCancelled (resolver : Resolver) (run? : Option (Std.Mutex TraceRun)) (stage : RootStage)
    (host : String) (port : Nat) (hooks : Runtime.Hooks) : IO Unit := do
  let closeFailure ←
    match ← stage.takeCancelled with
    | some s =>
        try
          closePending s.client
          pure (none : Option IO.Error)
        catch e => pure (some e)
    | none => pure none
  -- A `Task.cancel` reaches this callback without holding the connect's `Hooks`, so the finalization retires
  -- them here; a traced root also reports its terminal events. A no-sink root has no trace state and reports
  -- none, but its pending client is disposed by the same callback.
  hooks.retire
  match run? with
  | none => pure ()
  | some run =>
      match ← traceCancellation run with
      | none => pure ()
      | some claim =>
          let endNanos ← IO.monoNanosNow
          let resolutionEnd := (claim.state.resolutionEndNanos?).getD endNanos
          let source := (claim.state.source?).getD resolver.source
          if claim.mustEmit then
            match claim.completed? with
            | some result =>
                emitResolveTerminal resolver host port claim.state.startNanos resolutionEnd
                  claim.state.inflight result
            | none =>
                emitTrace resolver
                  (.resolveCancelled host port claim.state.startNanos endNanos claim.state.inflight .caller
                    source)
          emitTrace resolver (.connectCancelled host port endNanos source)
  match closeFailure with
  | some e => throw e
  | none   => pure ()

/-- The direct root's completion settlement callback: claim the winning connect and emit `.connectWon` for the
staged client before the root cell is written. A body that already emitted a terminal (a failure) has set
`finished`, so a completion that carries no client emits nothing. A no-sink root has no trace state: its callback
only clears the stage, so the client is handed over exactly as an ordinary successful completion would. -/
private def rootCompleted (resolver : Resolver) (run? : Option (Std.Mutex TraceRun)) (stage : RootStage)
    (host : String) (port : Nat) (start : Nat) : IO Unit := do
  match ← stage.takeWon with
  | none => pure ()
  | some s =>
      match run? with
      | none => pure ()
      | some run =>
          if ← traceConnectEnded (some run) then
            emitTrace resolver (.connectWon host port s.addr start s.wonAt)
          else
            pure ()

/-- The connect body shared by both paths. `start` is the connect's monotonic start, `gauge?` this resolver's
traced in-flight gauge (absent without a sink), `run?` the per-call trace state (absent without a sink),
`timeoutValue` the budget's own value, and `hooks` the runtime hooks every child registration is attributed to.
`clock` is the clock the budget's own sleep and every attempt's client are measured on: the production live clock
for `connectHost`/`connectHostRoot`, the caller's for their `WithClock` variants. `root?` is present only when the
caller entered through `connectHostRoot`: a winning client is staged there instead of being handed over, so the
root token's settlement decides whether it is delivered or disposed. Whether the resolver has a trace sink changes
only the events, not the staging. -/
private def connectHostBody (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset) (resolver : Resolver)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset)
    (start : Nat) (hooks : Runtime.Hooks) (gauge? : Option TraceGauge)
    (run? : Option (Std.Mutex TraceRun)) (timeoutValue : TracedResult)
    (clock : Runtime.Clock) (resolution limit : ResolutionTask) (root? : Option RootStage) :
    Task.EAsync LeanIn.Net.Error (Client × Std.Net.SocketAddress) := do
  let requested := timeoutMs timeout
  let total := requested.toNat * 1000000
  let (winner, value) ← Task.EAsync.ofAsync (Runtime.Leaf.race hooks timeoutValue resolution [limit])
  let endNanos ← liftIO IO.monoNanosNow
  let claim ← liftIO (traceResolveEnded run?)
  -- A resolution that recorded its own outcome reports that instant. Only a resolution the budget or the
  -- caller cancelled before it finished is reported with the instant this observation noticed it.
  let resolutionEnd := claim.resolutionEndNanos?.getD endNanos
  if !claim.emit then
    -- A caller cancellation claimed the resolution; the observer owns the handle and the terminal events.
    abandonConnect
  else if winner != 0 then do
    -- The budget won the race, so it cancelled the resolution: this is a deadline, not a caller cancellation.
    -- A resolution that completed before the budget did records its own terminal instead of a withdrawal.
    let source ← liftIO (traceEventSource resolver run?)
    let inflight ← liftIO (traceRetireInFlight gauge? run?)
    match claim.completed? with
    | some result =>
        liftIO (emitResolveTerminal resolver host port.toNat start resolutionEnd inflight result)
    | none =>
        liftIO (emitTrace resolver
          (.resolveCancelled host port.toNat start endNanos inflight .deadline source))
    let finished ← liftIO (traceConnectEnded run?)
    if finished then do
      liftIO (emitTrace resolver
        (.connectFailed host port.toNat endNanos .deadline source))
      throw .deadline
    else
      abandonConnect
  else match value with
    | .error ((.failed m), source) => do
        let inflight ← liftIO (traceRetireInFlight gauge? run?)
        liftIO (emitTrace resolver
          (.resolveFailed host port.toNat start resolutionEnd inflight (.failed m) source))
        let finished ← liftIO (traceConnectEnded run?)
        if finished then do
          liftIO (emitTrace resolver (.connectFailed host port.toNat endNanos (.dns m) source))
          throw (.dns m)
        else
          abandonConnect
    | .error ((.local m), source) => do
        let inflight ← liftIO (traceRetireInFlight gauge? run?)
        liftIO (emitTrace resolver
          (.resolveFailed host port.toNat start resolutionEnd inflight (.local m) source))
        let finished ← liftIO (traceConnectEnded run?)
        if finished then do
          liftIO (emitTrace resolver (.connectFailed host port.toNat endNanos (.io m) source))
          throw (.io m)
        else
          abandonConnect
    | .ok (resolved, source) => do
        let inflight ← liftIO (traceRetireInFlight gauge? run?)
        liftIO (emitTrace resolver
          (.resolveDone host port.toNat start resolutionEnd inflight source resolved.size))
        let addrs : Array Std.Net.SocketAddress := resolved.map Resolved.address
        if addrs.isEmpty then do
          let message := s!"the resolver returned no addresses for {host}"
          let finished ← liftIO (traceConnectEnded run?)
          if finished then do
            liftIO (emitTrace resolver
              (.connectFailed host port.toNat endNanos (.dns message) source))
            throw (.dns message)
          else
            abandonConnect
        else match happyEyeballsDelay with
        | none =>
            let mut last : Option LeanIn.Net.Error := none
            for addr in addrs.toList do
              let now ← liftIO IO.monoNanosNow
              let spent := now - start
              if spent >= total then do
                let finished ← liftIO (traceConnectEnded run?)
                if finished then do
                  liftIO (emitTrace resolver
                    (.connectFailed host port.toNat now .deadline source))
                  throw .deadline
                else
                  abandonConnect
              let remaining := total - spent
              let ms : UInt32 := ((remaining / 1000000).max 1).min 0xFFFFFFFF |>.toUInt32
              let attemptHooks ← liftIO Runtime.Hooks.new
              match ← captureError (connectOne attemptHooks clock addr ms) with
              | .ok c =>
                  match root? with
                  | some stage =>
                      let wonAt ← liftIO IO.monoNanosNow
                      if ← liftIO (stage.publish c addr wonAt) then
                        return (c, addr)
                      else do
                        -- A winning cancellation took the handoff; do not hand the client to a caller that is
                        -- already gone. The cleanup is synchronous, because this computation's token is set and
                        -- an async close's steps would be skipped.
                        closeLoser c
                  | none =>
                      let wonAt ← liftIO IO.monoNanosNow
                      let finished ← liftIO (traceConnectEnded run?)
                      if finished then do
                        liftIO (emitTrace resolver (.connectWon host port.toNat addr start wonAt))
                        return (c, addr)
                      else do
                        -- A cancellation claimed the end after this attempt connected; do not hand the client
                        -- to a caller that is already gone. The cleanup is synchronous, because this
                        -- computation's token is set and an async close's steps would be skipped.
                        closeLoser c
              | .error .deadline => do
                  let now ← liftIO IO.monoNanosNow
                  let finished ← liftIO (traceConnectEnded run?)
                  if finished then do
                    liftIO (emitTrace resolver
                      (.connectFailed host port.toNat now .deadline source))
                    throw .deadline
                  else
                    abandonConnect
              | .error e => last := some e
            let failure := last.getD (.connect s!"no address of {host} connected")
            let now ← liftIO IO.monoNanosNow
            let finished ← liftIO (traceConnectEnded run?)
            if finished then do
              liftIO (emitTrace resolver (.connectFailed host port.toNat now failure source))
              throw failure
            else
              abandonConnect
        | some delay =>
            match ← captureError (staggeredConnect host addrs start total delay clock root?) with
            | .ok (c, addr) =>
                match root? with
                | some _ =>
                    -- The winning attempt published this client to the root stage when it claimed the election,
                    -- so the settlement delivers or disposes of it; the body adds no second publication.
                    return (c, addr)
                | none =>
                    let wonAt ← liftIO IO.monoNanosNow
                    let finished ← liftIO (traceConnectEnded run?)
                    if finished then do
                      liftIO (emitTrace resolver (.connectWon host port.toNat addr start wonAt))
                      return (c, addr)
                    else do
                      closeLoser c
            | .error e => do
                let now ← liftIO IO.monoNanosNow
                let finished ← liftIO (traceConnectEnded run?)
                if finished then do
                  liftIO (emitTrace resolver (.connectFailed host port.toNat now e source))
                  throw e
                else
                  abandonConnect

/-- One connect, returning the client and the address whose attempt produced it. With a trace sink, this
resolver's own gauge counts the lookup, an observer is registered before the children are published, and
publication and cancellation share `TraceRun`'s lock, so an observer either sees both children or the publication
is refused and nothing is spawned. Without a sink no trace state is allocated, no gauge is touched, and no trace
cancellation observer is installed.

The staged-client route is selected only by the caller: `connectHostRoot` enables it, and the winning client is
staged so the root token's settlement decides the outcome. A winning completion reports `.connectWon` (a traced
root only) before handing the client over; a winning cancellation cuts the staged client's admission and submits
its native close, reporting `.connectCancelled` when the root is traced. This applies with or without a sink.
Plain `connectHost` never enables it — neither as an ordinary `Task.Async.spawn` nor as a nested call inside a
composition that runs as a direct root — so its client transfers ownership at the `connectHost` handoff, and a
later cancellation of an enclosing task is the caller's exposure.

`hooks` is the connect's own registration set, and `clock` is the one clock its runtime-managed deadlines use:
the total budget and each stagger timer, plus the clock every attempt stores on the client it builds. The
production entries pass `Clock.live`, and the `WithClock` entries pass the caller's clock; the native
per-attempt timer behind `Runtime.Io.connectChecked` is the same on both. -/
private def connectHostCore (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset) (resolver : Resolver)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) (stageRoot : Bool) :
    Task.EAsync LeanIn.Net.Error (Client × Std.Net.SocketAddress) :=
  ⟨fun k ctx => do
    let start ← IO.monoNanosNow
    let requested := timeoutMs timeout
    let timeoutValue : TracedResult :=
      .error ((.failed "the connect deadline expired during resolution"), resolver.source)
    let timeoutTask : Task.Async TracedResult := do
      let _ ← clock.sleep (Std.Time.Millisecond.Offset.ofNat requested.toNat)
      pure timeoutValue
    -- Only `connectHostRoot` enables staging: it stages its winning client and registers its settlement callbacks
    -- whether or not the resolver carries a trace sink, so the root cell's winner decides whether the client is
    -- handed over or disposed. A plain `connectHost` call registers nothing, whatever token it runs on.
    let rootStage? ← if stageRoot then some <$> RootStage.new else pure none
    match resolver.trace? with
    | none =>
        -- No sink: no trace state, no gauge update, and no trace cancellation observer. A direct root still stages
        -- its client and registers its settlement callbacks for staging and disposal, because that does not
        -- depend on tracing; an ordinary or nested spawn is unchanged.
        match rootStage? with
        | some stage =>
            let _ ← Task.Cancel.onSettled ctx.cancel (fun outcome =>
              match outcome with
              | .completed => rootCompleted resolver none stage host port.toNat start
              | .cancelled => rootCancelled resolver none stage host port.toNat hooks)
            pure ()
        | none => pure ()
        let resolutionStep : Task.Async ResolutionTask :=
          Task.Async.spawn (resolver.resolveUntracked host port.toNat)
        let limitStep : Task.Async ResolutionTask := Task.Async.spawn timeoutTask
        (do
          let resolution ← Task.EAsync.ofAsync resolutionStep
          let limit ← Task.EAsync.ofAsync limitStep
          connectHostBody host port timeout resolver happyEyeballsDelay start hooks none
            none timeoutValue clock resolution limit rootStage?).step k ctx
    | some _ =>
        let run ← Std.Mutex.new ({ startNanos := start } : TraceRun)
        -- `withTrace` installs the resolver's gauge. A sink installed directly on the raw field has no shared
        -- gauge; give that connect its own so its events still report a truthful count.
        let gauge ← match resolver.traceGauge? with
          | some gauge => pure gauge
          | none       => TraceGauge.new
        let inflight ← TraceGauge.lookupStarted gauge
        emitTrace resolver (.resolveStart host port.toNat start inflight)
        let resolutionStep : Task.Async ResolutionTask :=
          spawnChildFirst
            (countedTracedResolution gauge run (resolver.resolveTraced host port.toNat))
        -- Both traced children can be cancelled through their cells while a callback is still executing.
        let limitStep : Task.Async ResolutionTask := spawnChildFirst timeoutTask
        let cancelValue : TracedResult :=
          .error ((.failed "the connect was cancelled"), resolver.source)
        -- The direct-root route reports the terminal event from the root token's settlement; an ordinary or
        -- nested call keeps the existing in-body terminal event and ownership.
        match rootStage? with
        | some stage =>
            let _ ← Task.Cancel.onSettled ctx.cancel (fun outcome =>
              match outcome with
              | .completed => rootCompleted resolver (some run) stage host port.toNat start
              | .cancelled => rootCancelled resolver (some run) stage host port.toNat hooks)
            pure ()
        | none => pure ()
        let observer := match rootStage? with
          | some _ => traceWithdrawRoot run gauge hooks ctx.resumeShared cancelValue
          | none   =>
              traceCancelled resolver run gauge host port.toNat hooks ctx.resumeShared cancelValue
        match ← Runtime.Leaf.watchCancel ctx.cancel observer with
        | none =>
            -- The observer already ran: no child was published, and its events are complete.
            pure ()
        | some registration =>
            let (resolution?, limit?) ← publishChildren run ctx resolutionStep limitStep
            match resolution?, limit? with
            | some resolution, some limit =>
                let body := connectHostBody host port timeout resolver happyEyeballsDelay start hooks
                  (some gauge) (some run) timeoutValue clock resolution limit rootStage?
                (traceFinally body (Runtime.Leaf.unwatchCancel ctx.cancel registration)).step k ctx
            | _, _ =>
                -- A cancellation claimed the publication; the observer owns the children and the events.
                pure ()⟩

/-- **Connect by host and port**: resolve once through `resolver` (the cancellation-aware libuv default unless
one is supplied), then try the returned addresses in order with the remaining budget under one total deadline
measured from before the lookup. `happyEyeballsDelay := none` (the default) keeps the sequential path; with a
delay configured the first address starts at once and each later one is staggered in resolver order, with the
first success winning. A resolution refusal is `.dns`, a local resolution/loop failure is `.io`, an expired
budget or attempt is `.deadline`, a refusal on one address moves to the next, and the last connect failure is
reported if none succeeds. A caller's own cancellation is delivered as the cancellation value it supplies
(`.error .cancelled` on the public path, which the caller then observes unchanged); with a trace sink present the
connect withdraws its resolution child and reports that cancellation as `.caller`, never as the budget's
`.deadline`. Every terminal event reports the source of the path that actually ran, including one with no
resolved record, and a resolution that had already completed reports the instant it recorded its own outcome
rather than the later instant a cancellation or deadline noticed it. A result that completes after a direct
root's cancellation claim is not reported as completed; the root reports the cancellation instead.

**The direct-root cleanup boundary.** A connect entered through `connectHostRoot` — with or without a trace sink
— stages its winning client until the root handle settles. A winning completion hands the client over (reporting
`.connectWon` when traced) before the value is delivered; a winning cancellation cuts the staged client's
admission and submits its native close before the cancellation value is visible, and a traced root also reports
`.connectCancelled` exactly once. Plain `connectHost`, including a nested call inside a composition that runs as a
direct root, and `withClient` transfer the client's ownership at the connect handoff, so cancelling an enclosing
task later is the caller's exposure: no root cleanup and no `.connectWon`/`.connectCancelled` guarantee is made
for those routes. Native connect attempts are never cancelled; a `connectHostRoot` attempt that claims the
election after the root was cancelled closes its own client before returning, while the same case on an ordinary
or nested route has no coordinator left to receive or close its `Client`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectHost (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset := 10000)
    (resolver : Resolver := Resolver.default)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset := none) :
    Task.EAsync LeanIn.Net.Error Client := do
  let hooks ← liftIO Runtime.Hooks.new
  let (client, _) ← connectHostCore host port timeout resolver happyEyeballsDelay hooks
    (Runtime.Clock.live hooks) false
  return client

/-- **`connectHost` on the caller's clock.** Resolution, attempts, typed errors, trace events and the ownership
handoff are `connectHost`'s; the supplied clock drives the total connect budget, every stagger timer and the
returned client's stored clock, and nothing here selects a live clock. The native per-attempt connect timer is
unchanged, so a deterministic caller decides the host budget rather than the C shim's timeout.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectHostWithClock (host : String) (port : UInt16) (clock : Runtime.Clock)
    (timeout : Std.Time.Millisecond.Offset := 10000)
    (resolver : Resolver := Resolver.default)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset := none) :
    Task.EAsync LeanIn.Net.Error Client := do
  let hooks ← liftIO Runtime.Hooks.new
  let (client, _) ← connectHostCore host port timeout resolver happyEyeballsDelay hooks clock false
  return client

/-- **Connect by host and port, taking the direct root's ownership.** This is the entry for a computation run as
`Task.Async.spawnRoot`: the winning client is staged instead of handed over when the connect body finishes, and
the root token's settlement delivers it on completion or disposes of it on cancellation. The option is explicit,
so a plain `connectHost` — even one called inside a composition that runs as a direct root — never stages and
keeps the ordinary handoff. Otherwise resolution, attempts, trace events and error mapping are the same as
`connectHost`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectHostRoot (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset := 10000)
    (resolver : Resolver := Resolver.default)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset := none) :
    Task.EAsync LeanIn.Net.Error Client := do
  let hooks ← liftIO Runtime.Hooks.new
  let (client, _) ← connectHostCore host port timeout resolver happyEyeballsDelay hooks
    (Runtime.Clock.live hooks) true
  return client

/-- **`connectHostRoot` on the caller's clock.** The direct root's staging, settlement callbacks, typed errors and
trace events are `connectHostRoot`'s; the supplied clock drives the total connect budget, every stagger timer and
the returned client's stored clock, and nothing here selects a live clock. The native per-attempt connect timer is
unchanged.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectHostRootWithClock (host : String) (port : UInt16) (clock : Runtime.Clock)
    (timeout : Std.Time.Millisecond.Offset := 10000)
    (resolver : Resolver := Resolver.default)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset := none) :
    Task.EAsync LeanIn.Net.Error Client := do
  let hooks ← liftIO Runtime.Hooks.new
  let (client, _) ← connectHostCore host port timeout resolver happyEyeballsDelay hooks clock true
  return client

/-- **Take exclusive read-and-write ownership of the socket.** The claim is atomic over the shared lifecycle
record: a closed or shut-down client refuses with `.closed`, a client with an admitted read or write, an
outstanding or buffered reader outcome — or one already claimed — refuses with the typed `.busy`, and otherwise
the claim bit is set, the reader is stopped under the same lock, and the underlying `Runtime.Conn` is returned.

After a claim, `recv`, `send`, `sendAll` and `shutdown` refuse further socket work, while `close` remains
available and idempotent for teardown. An unclaimed client behaves exactly as before.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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

/-- **The `Transport` dictionary for a TCP client.** A write or close whose owning carrier loop is gone fails
with `.closed` and every other carrier failure keeps its `.io` description; `recv?` is the slot-backed cancelable
read and `close` is the idempotent teardown. -/
def transport : Transport Client where
  recv := fun c size => recvChecked c size none
  sendAll := fun c chunks => sendAllChecked c chunks
  recv? := fun hooks clock c stop deadline => recv? c hooks clock stop deadline
  close := fun c => mapCarrierIO (closeWith c Runtime.Io.loopGoneError)
  recvSized? := some (fun hooks clock c size stop deadline => recvSized? c size hooks clock stop deadline)

/-- **The write-side finish for `Tcp.connectedStream`.** Under the client state lock a closed client refuses
`.closed`, a claimed client or one with a write in progress refuses `.busy`, a stored terminal finish failure is
reported without carrier I/O, and an already-finished write side reports success without carrier I/O. Otherwise
the write admission is taken with `shutting` set and `Runtime.Io.shutdown` runs outside the lock, joining an
in-flight shutdown's shared completion when one was started by `Tcp.Client.shutdown`; its success marks
`writeFinished`, clears any stored shutdown failure, and leaves `shutting` set so later writes refuse as the
existing write paths already do, while a native failure is stored as the terminal typed `finishFailed` (`.closed`
for a closed or loop-gone handle, otherwise `.io` with the carrier's description) together with the original
carrier error for later `Tcp.Client.shutdown` callers (the first stored failure is kept). The write admission is
released on every path, and reads stay admitted and usable after finish because their admission does not consult
the finish state. -/
private def finishClient (c : Client) : Task.EAsync LeanIn.Net.Error Unit := do
  let plan : Except LeanIn.Net.Error Bool ← liftIO (c.state.atomically do
    let s ← get
    if s.closed then return .error .closed
    else if s.claimed || s.writing then return .error .busy
    else
      match s.finishFailed with
      | some e => return .error e
      | none =>
          if s.writeFinished then return .ok false
          else
            set ({ s with writing := true, shutting := true } : State)
            return .ok true)
  match plan with
  | .error e => throw e
  | .ok false => pure ()
  | .ok true =>
      match ← captureIO (Runtime.Io.shutdown c.conn) with
      | .ok () =>
          liftIO (c.state.atomically do
            let s ← get
            set ({ s with writing := false, writeFinished := true, shutdownFailure := none } : State))
      | .error e =>
          let mapped := finishErrorOf e
          liftIO (c.state.atomically do
            let s ← get
            set ({ s with writing := false, finishFailed := some mapped,
                           shutdownFailure :=
                             match s.shutdownFailure with
                             | some _ => s.shutdownFailure
                             | none => some e } : State))
          throw mapped

/-- **The `ConnectedStream` dictionary for a TCP client.** The carrier keeps its `LeanIn.Net.Error` channel:
`read` is the typed receive, `write` sends the whole buffer and reports its length because native TCP writes are
unbuffered, `flush` succeeds without native work, `close` is the idempotent teardown that reports a refusal, and
`finish?` is the idempotent write-side half-close over `Runtime.Io.shutdown` (`finishClient`), leaving the read
side usable while later writes refuse, joining a concurrent in-flight shutdown's shared completion so success
follows its result, and retaining a failed finish's original carrier error for `Tcp.Client.shutdown`. The legacy
`Tcp.transport` dictionary above is unchanged. -/
def connectedStream : ConnectedStream LeanIn.Net.Error Client where
  read := fun c size => recvChecked c size none
  write := fun c bytes => do
    sendAllChecked c #[bytes]
    return bytes.size
  flush := fun _ => pure ()
  close := fun c => mapCarrierIO (closeWith c Runtime.Io.loopGoneError)
  recv? := some (fun hooks clock c stop deadline => LeanIn.Net.Tcp.recv? c hooks clock stop deadline)
  recvUntil? := some (fun hooks clock c delim maxLen stop deadline =>
    LeanIn.Net.Tcp.recvUntil? c delim maxLen hooks clock stop deadline)
  finish? := some finishClient

/-- **Whether the last close's recovery aborted a still-parked native read.** Diagnostic for the
close-recovery scenario, like `ReadSlot.readyCount`; it is not carrier surface and no carrier branches on it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def abortedRead (c : Client) : IO Bool :=
  c.state.atomically do return (← get).abortedRead

/-- **Acquire, run, and close on every path.** If cleanup fails, the cleanup failure is reported; the body's
failure is retained only as a local diagnostic path and is not allowed to replace a failed close, matching the
runtime's finalizer precedence.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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

/-! ## The owner-only pinned client

A distinct client-side handle over the same ticketed runtime connection. It is pinned where its connect ran: the
connect captures the registering step's owner route, native loop and owner-stop capability, registers on that loop,
submits there, and publishes the connection's delivery route before returning. Every operation must come from that
owner; a step whose firing lane carries a different capability — another worker, or the same worker index of
another executor — is refused before any socket work, on the existing `LeanIn.Net.Error.io` channel. The handle
keeps a minimal locked duplex lifecycle: one read and one write may be active together, a second operation in an
occupied direction is `.busy`, one close is elected and moves the handle from open through closing to terminal, a
new operation while that close awaits native release is also `.busy`, and a released handle refuses new
operations as `.closed`. A receive's native read is parked on the connection until it completes, and its completed
outcome is stored in a one-slot buffer; the selectable read races only a non-consuming readiness wait against the
caller's stop and deadline, so bytes that arrive after a lost wait stay for the next receive. TLS, a shared
client and per-write cancellation are not part of this surface. -/

namespace PinnedClient

/-- One readiness waiter of the pinned client's private one-slot receive buffer. `wake` is the cell the waiting
step parked on; `resume` is the route a plain-IO wake (`close` or a readiness dequeue) enqueues it through; `token`
is the waiting computation's cancellation token, read by the bounded sweep so cancelled readiness registrations are
dropped without a separate watcher task. -/
private structure PinnedSlotWaiter where
  wake : Task.Join Unit
  resume : Task.Item → BaseIO Unit
  token : Task.Cancel

/-- The private one-slot receive buffer of a pinned client: at most one buffered outcome, the terminal closed bit,
publishers parked while the slot is occupied, and the non-consuming readiness waiters. The controlled receive
keeps this same shape as the transport's shared slot; the no-controls receive registers one plain readiness waiter
that resolves on publication or close with no stop or deadline watcher task. -/
private structure PinnedSlotState where
  /-- The buffered read outcome, if the reader has published one. -/
  value : Option (Except LeanIn.Net.Error (Option ByteArray)) := none
  /-- `close` has been requested. Later publication is refused; a buffered outcome is still takeable. -/
  closed : Bool := false
  /-- Publishers parked because the slot was occupied, newest first. -/
  space : List PinnedSlotWaiter := []
  /-- Readiness callers parked for a buffered outcome or a close, newest first. A wake transfers nothing, so a
  readiness waiter never removes the buffered outcome. -/
  ready : List PinnedSlotWaiter := []
  /-- The length of `ready`, kept so a sweep can decide whether to walk without walking. -/
  readyLen : Nat := 0
  /-- The `ready` length at the previous sweep; the next walk is due when the list exceeds twice it. -/
  readyScanned : Nat := 0

/-- The pinned client's private capacity-one receive slot. All state is behind this slot's own mutex because a
publication may be resumed from a plain-IO wake and the no-controls wait's wake route can cross the slot boundary;
the slot's operations keep the same one-consumer and bounded-waiter discipline as the shared transport slot. -/
private structure PinnedSlot where
  state : Std.Mutex PinnedSlotState
  /-- A slot-owned never-set cancellation token for the no-controls readiness waiter. The waiter registers and
  is delivered under this token, so a no-controls receive ignores caller cancellation while waiting exactly as
  the never-set stop did, without a fresh token per wait; the caller's own context token is restored for the
  continuation. -/
  neverCancel : Task.Cancel

/-- Resolve every waiter on `ws` outside the slot lock, through each waiter's own route. A wake is a hint and
`resolveFirst` makes a second wake for the same cell harmless. -/
private def wakePinnedSlotWaiters (push : Task.Item → BaseIO Unit)
    (ws : List PinnedSlotWaiter) : IO Unit :=
  for w in ws do Task.Join.resolveFirst w.wake push ()

/-- The readiness waiters whose tokens are not yet set. Polymorphic so the walk can run inside the slot's critical
section without a lift at the call site. -/
private def livePinnedSlotWaiters {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    (ws : List PinnedSlotWaiter) : m (List PinnedSlotWaiter) :=
  ws.filterM fun w => do
    let gone ← liftM (w.token.isSet : BaseIO Bool)
    return !gone

/-- The readiness list, walked only when it has grown past twice its last-scanned length, so a stalled read that
absorbs many deadlines stays linear in the number of registrations. -/
private def sweepPinnedSlotReady {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    (ws : List PinnedSlotWaiter) (len scanned : Nat) :
    m (Option (List PinnedSlotWaiter × Nat)) := do
  if len > 2 * scanned then
    let ws' ← livePinnedSlotWaiters ws
    return some (ws', ws'.length)
  else
    return none

/-- A slot state with the bounded readiness-list sweep applied. -/
private def prunePinnedSlotReady {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    (st : PinnedSlotState) : m PinnedSlotState := do
  let swept ← sweepPinnedSlotReady st.ready st.readyLen st.readyScanned
  return match swept with
    | some (ws, len) => { st with ready := ws, readyLen := len, readyScanned := len }
    | none           => st

/-- The result of a publication's first critical section. -/
private inductive PinnedSlotPublishStep where
  | stored (space ready : List PinnedSlotWaiter)
  | closed

/-- The result of a second critical section: a settled outcome or the registration that must park. -/
private inductive PinnedSlotParked (α : Type) where
  | ready (result : α)
  | waiting

/-- The result of a readiness dequeue's one critical section. -/
private inductive PinnedSlotReadyStep where
  | taken (value : Except LeanIn.Net.Error (Option ByteArray)) (space : List PinnedSlotWaiter)
  | closed
  | empty

/-- The result of a no-controls readiness wait's critical section. -/
private inductive PinnedSlotTakeStep where
  | taken (value : Except LeanIn.Net.Error (Option ByteArray)) (space : List PinnedSlotWaiter)
  | closed
  | waiting

/-- Publish one completed read outcome, parking while the slot is occupied. A closed slot refuses with `.closed`.
Storing an outcome wakes the parked publishers and every readiness waiter through the publishing step's own route;
a wake that loses to a cancellation is ignored by `resolveFirst`. -/
private partial def pinnedSlotPublishStep (slot : PinnedSlot)
    (outcome : Except LeanIn.Net.Error (Option ByteArray))
    (k : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  let ready : Option PinnedSlotPublishStep ← slot.state.atomically do
    let st ← get
    if st.closed then return some .closed
    else if st.value.isNone then
      set { st with value := some outcome, space := [], ready := [], readyLen := 0, readyScanned := 0 }
      return some (.stored st.space st.ready)
    else return none
  match ready with
  | some .closed          => k (.error .closed) ctx
  | some (.stored ws rws) =>
      wakePinnedSlotWaiters ctx.resume ws
      wakePinnedSlotWaiters ctx.resume rws
      k (.ok ()) ctx
  | none                  =>
      let j : Task.Join Unit ← Task.Join.new
      let parked : PinnedSlotParked PinnedSlotPublishStep ← slot.state.atomically do
        let st ← get
        if st.closed then return .ready .closed
        else if st.value.isNone then
          set { st with value := some outcome, space := [], ready := [], readyLen := 0, readyScanned := 0 }
          return .ready (.stored st.space st.ready)
        else
          set { st with space := ⟨j, ctx.resumeShared, ctx.cancel⟩ :: st.space }
          return .waiting
      match parked with
      | .ready .closed         => k (.error .closed) ctx
      | .ready (.stored ws rws) =>
          wakePinnedSlotWaiters ctx.resume ws
          wakePinnedSlotWaiters ctx.resume rws
          k (.ok ()) ctx
      | .waiting               => Task.Join.onReady j ctx (fun () ctx' => pinnedSlotPublishStep slot outcome k ctx')

/-- **Publish a completed pinned-client read outcome.** -/
private def PinnedSlot.publish (slot : PinnedSlot)
    (outcome : Except LeanIn.Net.Error (Option ByteArray)) :
    Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => pinnedSlotPublishStep slot outcome k ctx⟩

/-- Register one controlled readiness waiter and return its handle. The handle is backed by its own `Join` cell and
a fresh cancellation token, and readiness is non-consuming; a waiter whose token is already set is dropped by the
bounded sweep before the new registration is appended. -/
private def PinnedSlot.waitReady (slot : PinnedSlot) (resumeShared : Task.Item → BaseIO Unit) :
    IO (Task.Task Unit) := do
  let cell : Task.Join Unit ← Task.Join.new
  let token ← Task.Cancel.new
  let parked : Bool ← slot.state.atomically do
    let st ← prunePinnedSlotReady (← get)
    if st.value.isSome || st.closed then
      set st
      return false
    else
      set { st with ready := ⟨cell, resumeShared, token⟩ :: st.ready, readyLen := st.readyLen + 1 }
      return true
  unless parked do Task.Join.resolveFirst cell resumeShared ()
  return ⟨cell, token⟩

/-- Remove the buffered outcome, if readiness has said one is there. Atomic and non-parking; freeing the slot wakes
any parked publisher through that publisher's captured route. A closed slot still reports a buffered outcome before
`.error .closed`; readiness winning with an empty open slot is the single-consumer invariant failure. -/
private def PinnedSlot.takeReady (slot : PinnedSlot) :
    IO (Except LeanIn.Net.Error (Option ByteArray)) := do
  let step : PinnedSlotReadyStep ← slot.state.atomically do
    let st ← get
    match st.value with
    | some v =>
        set { st with value := none, space := [] }
        return .taken v st.space
    | none => return if st.closed then .closed else .empty
  match step with
  | .taken v ws =>
      for w in ws do Task.Join.resolveFirst w.wake w.resume ()
      return v
  | .closed => return .error .closed
  | .empty =>
      return .error (.io
        ("PinnedSlot.takeReady: readiness won with an empty open slot; " ++
         "a slot has one consumer, which takes in one style"))

/-- A slot with no outcome and nothing parked. -/
private def PinnedSlot.new : IO PinnedSlot := do
  let state ← Std.Mutex.new ({} : PinnedSlotState)
  let neverCancel ← Task.Cancel.new
  return ⟨state, neverCancel⟩

/-- **Close the pinned-client slot.** Idempotent. Every parked publisher and readiness waiter is woken, later
publication is refused, and an already-buffered outcome stays takeable before `.error .closed`. -/
private def PinnedSlot.close (slot : PinnedSlot) : IO Unit := do
  let (space, ready) ← slot.state.atomically do
    let st ← get
    if st.closed then return (([], []) : List PinnedSlotWaiter × List PinnedSlotWaiter)
    else
      set { st with closed := true, space := [], ready := [], readyLen := 0, readyScanned := 0 }
      return (st.space, st.ready)
  for w in space do Task.Join.resolveFirst w.wake w.resume ()
  for w in ready do Task.Join.resolveFirst w.wake w.resume ()

/-- **The controlled pinned receive**, mirroring the transport slot's shape: a readiness handle raced against the
caller's stop and optional deadline by `Runtime.Leaf.race`. A stop reports outer `none`, an expiry `.error
.deadline`, and neither consumes the buffered outcome; a readiness winner dequeues after the race through the
non-parking `takeReady`, so no cancellation can interleave with the removal. -/
private def PinnedSlot.recv? (slot : PinnedSlot) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) := do
  let hReady : Task.Task Unit ←
    Task.EAsync.ofAsync (withCtx fun ctx => slot.waitReady ctx.resumeShared)
  let stopTask : Task.Async Unit := do
    let _ ← Task.Async.await stop
    pure ()
  let hStop : Task.Task Unit ← Task.EAsync.ofAsync (Task.Async.spawn stopTask)
  let others : List (Task.Task Unit) ←
    match deadline with
    | none => pure [hStop]
    | some d =>
      let expiry : Task.Async Unit := do
        let _ ← clock.sleep d
        pure ()
      let hExpiry : Task.Task Unit ← Task.EAsync.ofAsync (Task.Async.spawn expiry)
      pure [hStop, hExpiry]
  let (winner, _) ← Task.EAsync.ofAsync (Runtime.Leaf.race hooks () hReady others)
  if winner = 0 then
    let buffered ← Task.Async.ofIO (slot.takeReady)
    return some buffered
  else if winner = 1 then return none
  else throw .deadline

/-- **The no-controls readiness wait.** Registers one plain waiter on the slot's readiness list with the slot's
never-set token and the waiting step's local route, with no stop handle, watcher task, `Leaf.race` or fresh
cancellation token per wait. A buffered outcome or a closed slot settles inline; otherwise the waiter parks on one
`Join` cell and is woken by publication or close. The bounded readiness sweep is shared with the controlled
waiters, so cancelled waiters are dropped without growing the list. The waiter registers and is delivered under
the slot's never-set token so a caller cancellation cannot remove or skip it while waiting, and the continuation
restores the caller's own context token and firing-lane fields. The dequeued outcome is handed to `k`; a closed
slot reports `.error .closed`. -/
private partial def pinnedSlotTakeNoControlsStep (slot : PinnedSlot)
    (k : Except LeanIn.Net.Error (Option ByteArray) → Task.Ctx → IO Unit)
    (ctx : Task.Ctx) : IO Unit := do
  let ready : PinnedSlotTakeStep ← slot.state.atomically do
    let st ← get
    match st.value with
    | some v =>
        set { st with value := none, space := [] }
        return .taken v st.space
    | none =>
        if st.closed then return .closed else return .waiting
  match ready with
  | .taken v ws => wakePinnedSlotWaiters ctx.resume ws; k v ctx
  | .closed => k (.error .closed) ctx
  | .waiting =>
      let j : Task.Join Unit ← Task.Join.new
      let parked : PinnedSlotTakeStep ← slot.state.atomically do
        let st ← prunePinnedSlotReady (← get)
        match st.value with
        | some v =>
            set { st with value := none, space := [] }
            return .taken v st.space
        | none =>
            if st.closed then
              set st
              return .closed
            else
              set { st with
                ready := ⟨j, ctx.resume, slot.neverCancel⟩ :: st.ready,
                readyLen := st.readyLen + 1 }
              return .waiting
      match parked with
      | .taken v ws => wakePinnedSlotWaiters ctx.resume ws; k v ctx
      | .closed => k (.error .closed) ctx
      | .waiting =>
          let waitCtx : Task.Ctx := { ctx with cancel := slot.neverCancel }
          Task.Join.onReady j waitCtx (fun () ctx' =>
            pinnedSlotTakeNoControlsStep slot k { ctx' with cancel := ctx.cancel })

/-- One caller waiting on the elected close. A step that carries the owner-stop capability parks on its
one-shot registration and retains the capability it registered with; a step without one parks on the typed
shared-admission route it recorded, and the leader delivers the result there — settling it closed when that
route reports the executor's closed admission. A step that carries neither is not parked at all: it is refused
before this structure is built, because a Unit-only route cannot report that refusal. Either kind also keeps
the context it parked with, and the settlement is built from it, so the item carries the follower's own token
rather than the leader's. -/
private structure CloseWaiter where
  /-- The registration's capability and retirement number, when the waiting step carried the capability. The
  capability is the one `register` was called on, so the settlement commits through that same full worker
  identity rather than the leader's context. -/
  stop : Option (Sched.Executor.OwnerStop Task.Item × Nat) := none
  /-- The typed shared route of a step that carried no capability, answering the executor's admission decision
  so a refused delivery is never reported as delivered. `none` for a step that parked on its registration. -/
  admission : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none
  /-- The waiting step's own context, captured where it parked. The result item and the closed fallback are
  built from this context, so the follower's own token and ambient context travel with the settlement: the
  leader's token is not the follower's, and cancelling it after the commit retires the registration must not
  skip a follower that is still live. -/
  ctx : Task.Ctx
  /-- The joining caller's continuation; the item the arbitration selects resumes it. -/
  run : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit

/-- The handle's lifecycle, behind one lock: the two directional admissions, the close election, the terminal
bit, and the read-path bookkeeping that keeps one native read and one buffered outcome at a time. -/
private structure State where
  /-- One admitted read holds the read direction. -/
  reading : Bool := false
  /-- One admitted write holds the write direction. -/
  writing : Bool := false
  /-- A close attempt has been elected and is in flight. -/
  closing : Bool := false
  /-- The handle has been released; new operations refuse as `.closed`. -/
  closed : Bool := false
  /-- Calls waiting on the elected close. Each carries either its owner-stop registration or the ordinary
  route it recorded, so a joined caller whose executor has closed admission is settled rather than assumed
  resumed. -/
  closeWaiters : List CloseWaiter := []
  /-- One native read is outstanding; no second native read starts until its outcome has been published. -/
  inflight : Bool := false
  /-- A completed read outcome waits in the slot and has not been taken. -/
  buffered : Bool := false
  /-- A write-side finish has completed successfully; repeated finish is a no-op and later writes refuse. -/
  writeFinished : Bool := false
  /-- The terminal typed failure of the first write-side finish attempt, retained for later callers. -/
  finishFailed : Option LeanIn.Net.Error := none
  /-- A prior write failed and closed the native connection; later writes run the existing queued path so its
  closed refusal and error voice are unchanged. -/
  writeFallback : Bool := false

/-- The representation: the connection, the owner-stop capability of the lane its connect ran on, the lifecycle
lock, and the one-slot read path that retains a completed read across a lost caller wait. -/
private structure Impl where
  conn : LeanIn.Runtime.Conn
  /-- The route/settlement capability the connect captured: the full worker identity — the executor's minted
  token and the normalized worker index — every operation's firing lane must name, and the operation's thread to
  be registered by the runtime as that lane. It is the reference
  `Ctx.matchesCurrentOwnerStop` compares against (and the fallback `OwnerStop.same` operand for a context with
  no current identity), so the gate never trusts the writable `Ctx.worker`/`workerKnown` pair. -/
  ownerStop : Sched.Executor.OwnerStop Task.Item
  /-- The lifecycle and read-path bookkeeping. It stays behind a mutex: a controlled receive's stop, deadline
  or close continuation can be delivered off-owner through the shared route, and a token-less context with the
  matching owner-stop capability also passes the owner gate without a lane registration, so an owner-lane cell
  would have off-owner readers and writers. -/
  state : Std.Mutex State
  /-- The one-slot read path: a native read publishes its completed outcome here, and a caller takes it only
  after the readiness wait has won. -/
  slot : PinnedSlot
  /-- Plaintext a sized receive took from one slot outcome but did not return, reported before any later read.
  It shares `state`'s mutex reason: a controlled stop or deadline continuation can restore scanned bytes from
  off-owner. -/
  suffix : Std.Mutex ByteArray

/-- The operations behind a pinned client, kept in a private spec so the public type has no public eliminator:
no `casesOn` can reach the connection, the owner, or the lifecycle behind one. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation a constructor produced. -/
  ofImpl : Impl → ty
  /-- Unwrap a value for an operation inside this file. -/
  toImpl : ty → Impl

private def specImpl : Spec where
  ty := Impl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end PinnedClient

/-- **A client pinned to the carrier that opened it.** A token rather than a record: its representation is the
private spec above, so a caller can hold one and hand it back to this file's operations, but cannot construct
one, read its connection or lifecycle, or pattern-match it. `PinnedClient.connect`,
`PinnedClient.connectHost` and `PinnedClient.connectHostWithClock` are its producers. -/
def PinnedClient : Type := (PinnedClient.spec).ty

namespace PinnedClient

private def ofImpl (i : Impl) : PinnedClient := (PinnedClient.spec).ofImpl i
private def toImpl (pc : PinnedClient) : Impl := (PinnedClient.spec).toImpl pc

/-- The refusal `PinnedClient.connect` reports when the calling step carries no owner-stop capability. -/
def pinnedClientConnectNoOwnerMessage : String :=
  "PinnedClient.connect: the calling step carried no owner-stop capability (Ctx.ownerStop); connect requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop"

/-- The refusal every `PinnedClient` operation reports for a step not firing on its owning carrier. `{op}` is
the public operation name. -/
def pinnedClientOwnerRefusalMessage (op : String) : String :=
  s!"{op}: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane"

/-- The refusal a foreign or unbound step gets: the existing `io` channel, so no error constructor is added. -/
private def ownerRefusal (op : String) : LeanIn.Net.Error :=
  .io (pinnedClientOwnerRefusalMessage op)

/-- The optional settlement/route capability the step's context carries, read at that step. It is only the
connection's captured owner here: the owner gate compares the firing lane's current identity through
`Ctx.matchesCurrentOwnerStop` and keeps this capability as the fallback comparison for a context that carries
no current identity. `Ctx.at` stores it for settlement routing alone. -/
private def stepOwner? : Task.Async (Option (Sched.Executor.OwnerStop Task.Item)) :=
  withCtx fun ctx => pure ctx.ownerStop

/-- Whether the step's firing lane is the lane `routeCap` names. `Ctx.matchesCurrentOwnerStop` answers `some true`
or `some false` when a current identity exists; a missing or mismatched executor token is a known non-match, and
so is a firing thread the runtime did not register as that lane — another lane's thread or an unregistered one.
It answers `none` only when the context carries no current identity. A token-bearing context with no current
identity is foreign and cannot use its settlement capability as a substitute; only a context with no executor
token and no current identity falls back to comparing the optional settlement `ctx.ownerStop` with `routeCap`.
The writable `Ctx.worker`/`workerKnown` pair is never read. -/
private def ownerHere? (c : Task.Ctx) (routeCap : Sched.Executor.OwnerStop Task.Item) : IO Bool := do
  match ← c.matchesCurrentOwnerStop routeCap with
  | some b => pure b
  | none =>
      if c.executorToken.isNone then
        match c.ownerStop with
        | some own => pure (Sched.Executor.OwnerStop.same own routeCap)
        | none     => pure false
      else pure false

/-- Owner gate for one synchronous session or stream step, run directly in `Pinned.liftIO`. The runtime's
registered-lane authority must name the pinned client's owning carrier (`some true`); only then does `act` run,
so every other answer returns the exact operation refusal before any state, cell, source or socket work.
`Pinned.liftIO` performs the environment lane, route-live and explicit-close checks before this action, and on
public pinned routes the current context identity names that lane, so the registered-lane check is the owner
authority without a task await or stop registration. -/
private def ownerGateP {α : Type} (pc : PinnedClient) (op : String)
    (act : IO (Except LeanIn.Net.Error α)) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error α) :=
  LeanIn.Runtime.Pinned.liftIO do
    match ← Sched.Executor.OwnerStop.firesOnRegisteredLane? (toImpl pc).ownerStop with
    | some true => act
    | _ => pure (.error (ownerRefusal op))

/-- What a directional admission decided. -/
private inductive Direction where
  | admitted
  /-- The write direction is admitted on a handle whose previous write failed; use the queued path. -/
  | admittedFallback
  | busy
  | closed
  /-- The write direction is closed by a successful finish or a terminal finish failure. -/
  | writeShut

/-- The typed write-side-shut-down refusal reported for a write after a successful finish or a terminal finish
failure. -/
private def writeShutDownError : LeanIn.Net.Error :=
  .io "PinnedClient: the write side is shut down"

/-- Admit one direction of the duplex handle, holding it until `releaseDirectionImpl`. A released handle refuses
`.closed`; a close that has been elected but has not yet seen native release, and an occupied direction, refuse
`.busy`: only the acknowledgement's terminal publication turns the handle into `.closed`. A write after a
successful finish or a terminal finish failure is refused as the write-side-shut-down typed `.io` refusal, while
reads use the independent read direction and stay admitted. -/
private def admitImpl (impl : Impl) (reading : Bool) : IO Direction :=
  impl.state.atomically do
    let s ← get
    if s.closed then return .closed
    else if s.closing then return .busy
    else if reading then
      if s.reading then return .busy
      else
        set { s with reading := true }
        return .admitted
    else if s.writeFinished || s.finishFailed.isSome then return .writeShut
    else if s.writing then return .busy
    else
      set { s with writing := true }
      return if s.writeFallback then .admittedFallback else .admitted

/-- Release one admitted direction. -/
private def releaseDirectionImpl (impl : Impl) (reading : Bool) : IO Unit :=
  impl.state.atomically do
    let s ← get
    if reading then set { s with reading := false } else set { s with writing := false }

/-- Release a write direction whose operation failed and closed the connection, so later writes run the queued
path and observe the same closed refusal and error voice the pre-eager path reported. -/
private def releaseWriteFailed (impl : Impl) : IO Unit :=
  impl.state.atomically do
    let s ← get
    set { s with writing := false, writeFallback := true }

/-- **Open a pinned client** to a caller-resolved address. The connect registers on the caller's own carrier: its
waiter is submitted on that native context, its completion is enqueued on the owner lane and woken there, and the
connection's delivery route is published before this returns. The handle's owner is the route capability of the
lane that ran the connect, captured here and compared by every later operation's firing identity; the runtime
refuses a step without that capability before native submission rather than falling back to shared delivery.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connect (addr : Std.Net.SocketAddress)
    (timeout : Std.Time.Millisecond.Offset := 10000) :
    Task.EAsync LeanIn.Net.Error PinnedClient := do
  -- Capture the settlement/route capability the pinned connect validates (`ctx.ownerStop`) from the same step,
  -- so the stored owner is exactly the lane the native route will run on; every later operation compares its
  -- current firing identity against it. The runtime's own preflight refuses a step without this capability
  -- before any native submission, so this local refusal states the same precondition.
  let some ownerStop ← Task.EAsync.ofAsync stepOwner?
    | throw (.io pinnedClientConnectNoOwnerMessage)
  let (conn, _, _) ← mapConnect (Runtime.Io.connectPinnedChecked addr (timeoutMs timeout))
  let state ← liftIO (Std.Mutex.new ({} : State))
  let slot ← liftIO (PinnedSlot.new : IO PinnedSlot)
  let suffix ← liftIO (Std.Mutex.new ByteArray.empty)
  return PinnedClient.ofImpl ⟨conn, ownerStop, state, slot, suffix⟩

/-- The shared body of the pinned hostname connects. Resolution runs once as a spawned child through the
caller's resolver, raced against the total budget on `clock`; the attempt loop then runs inline in the caller's
own step context, so each `PinnedClient.connect` captures the caller's carrier as its owner. -/
private def connectHostPinnedCore (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset) (resolver : Resolver)
    (_happyEyeballsDelay : Option Std.Time.Millisecond.Offset)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) :
    Task.EAsync LeanIn.Net.Error PinnedClient := do
  let start ← liftIO IO.monoNanosNow
  let requested := timeoutMs timeout
  let timeoutValue : TracedResult :=
    .error ((.failed "the connect deadline expired during resolution"), resolver.source)
  let timeoutTask : Task.Async TracedResult := do
    let _ ← clock.sleep (Std.Time.Millisecond.Offset.ofNat requested.toNat)
    pure timeoutValue
  let resolutionStep : Task.Async ResolutionTask :=
    Task.Async.spawn (resolver.resolveUntracked host port.toNat)
  let limitStep : Task.Async ResolutionTask := Task.Async.spawn timeoutTask
  let resolution ← Task.EAsync.ofAsync resolutionStep
  let limit ← Task.EAsync.ofAsync limitStep
  let (winner, value) ← Task.EAsync.ofAsync (Runtime.Leaf.race hooks timeoutValue resolution [limit])
  if winner != 0 then
    -- The budget won the race, so it cancelled the outstanding lookup: this is a deadline, not a caller
    -- cancellation.
    throw .deadline
  match value with
  | .error ((.failed m), _) => throw (.dns m)
  | .error ((.local m), _) => throw (.io m)
  | .ok (resolved, _) =>
      let total := requested.toNat * 1000000
      let addrs : Array Std.Net.SocketAddress := resolved.map Resolved.address
      if addrs.isEmpty then
        throw (.dns s!"the resolver returned no addresses for {host}")
      let mut last : Option LeanIn.Net.Error := none
      for addr in addrs.toList do
        let now ← liftIO IO.monoNanosNow
        let spent := now - start
        if spent >= total then
          throw .deadline
        let remaining := total - spent
        let ms : UInt32 := ((remaining / 1000000).max 1).min 0xFFFFFFFF |>.toUInt32
        match ← captureError (connect addr (Std.Time.Millisecond.Offset.ofNat ms.toNat)) with
        | .ok pc => return pc
        | .error .deadline => throw .deadline
        | .error e => last := some e
      throw (last.getD (.connect s!"no address of {host} connected"))

/-- **Connect by host and port and return a pinned client.** Resolve once through `resolver` (the default is
`Resolver.default` unless one is supplied), then try the returned addresses in the resolver's order through
`PinnedClient.connect`, each awaited inline on the caller's own step context so the returned client is owned by
the caller's carrier. The first success wins; one total deadline measured from before the lookup covers both
resolution and attempts, and a deadline that wins the lookup race cancels the outstanding lookup. A started
native connect attempt is never cancelled; the pinned connect's own native timer governs that attempt and this
body only observes its typed outcome.

A resolver refusal is `.dns`, a local resolution or loop failure is `.io`, an empty answer is `.dns` with the
message `the resolver returned no addresses for {host}`, an expired budget or attempt deadline is `.deadline`, and
the last failed attempt is reported if none succeeds. A caller's own cancellation is delivered as the cancellation
value it supplies. The attempt phase measures its remaining budget against the total captured before the lookup
on the monotonic clock and arms each attempt's own native timer, as the unpinned sequential path does.
`happyEyeballsDelay` is accepted for shape parity with `connectHost`; a configured delay still follows the
sequential path. The pinned path emits no resolver trace events, even when the resolver carries a trace sink.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectHost (host : String) (port : UInt16)
    (timeout : Std.Time.Millisecond.Offset := 10000)
    (resolver : Resolver := Resolver.default)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset := none) :
    Task.EAsync LeanIn.Net.Error PinnedClient := do
  let hooks ← liftIO Runtime.Hooks.new
  connectHostPinnedCore host port timeout resolver happyEyeballsDelay hooks
    (Runtime.Clock.live hooks)

/-- **`PinnedClient.connectHost` on the caller's clock.** Resolution, inline pinned attempts, typed errors and
the total-deadline semantics are `PinnedClient.connectHost`'s; the supplied clock drives the lookup budget's
sleep in the race, and nothing here selects a live clock. The attempt phase measures its remaining budget on the
monotonic clock and arms each attempt's own native timer, as in `connectHost`, so the caller's clock governs the
lookup's deadline rather than the attempt timers. A started native attempt is not cancelled.
The pinned path emits no resolver trace events, even when the resolver carries a trace sink, and a configured
`happyEyeballsDelay` still follows the sequential path.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectHostWithClock (host : String) (port : UInt16) (clock : Runtime.Clock)
    (timeout : Std.Time.Millisecond.Offset := 10000)
    (resolver : Resolver := Resolver.default)
    (happyEyeballsDelay : Option Std.Time.Millisecond.Offset := none) :
    Task.EAsync LeanIn.Net.Error PinnedClient := do
  let hooks ← liftIO Runtime.Hooks.new
  connectHostPinnedCore host port timeout resolver happyEyeballsDelay hooks clock

/-- The bytes a previous sized take left from one slot outcome, in order, bounded by `limit`; a zero limit takes
the whole suffix. -/
private def takeReadSuffix (impl : Impl) (limit : UInt64) : IO (Option ByteArray) :=
  impl.suffix.atomically do
    let pending ← get
    if pending.isEmpty then return none
    else
      let count := splitAt limit pending.size
      set (pending.extract count pending.size)
      return some (pending.extract 0 count)

/-- Retain the part of a chunk the caller's maximum did not return. -/
private def storeReadSuffix (impl : Impl) (bytes : ByteArray) : IO Unit :=
  impl.suffix.atomically do set bytes

/-- Put bytes back ahead of whatever the pinned client's suffix cell already retains, preserving stream
order. -/
private def prependReadSuffix (impl : Impl) (bytes : ByteArray) : IO Unit := do
  if !bytes.isEmpty then
    impl.suffix.atomically do
      let current ← get
      set (bytes ++ current)

/-- **One native read, whose outcome is published into the slot.** It runs as its own computation so a caller
that stops waiting for it cannot cancel it: a stop or deadline settles only the caller's readiness wait, and the
bytes this read produces are stored in the slot for the next receive. `inflight` is cleared once the publication
has settled, whether it stored the outcome or was refused by a closed slot. -/
private def readOnceImpl (impl : Impl) (size : UInt64) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx =>
    (Runtime.Io.recv impl.conn size).step (fun r ctx' => do
      let outcome : Except LeanIn.Net.Error (Option ByteArray) :=
        match r with
        | .ok v    => .ok v
        | .error e => .error (ofCarrierIO e)
      (PinnedSlot.publish impl.slot outcome).step (fun stored ctx'' => do
        let buffered := match stored with
          | .ok ()   => true
          | .error _ => false
        impl.state.atomically do
          let s ← get
          set { s with inflight := false, buffered := buffered || s.buffered }
        k (.ok ()) ctx'') ctx') ctx⟩

/-- **Ask for one native read** unless one is outstanding or a completed outcome waits in the slot. The decision
is made under the state lock, so two admitted receives cannot start a second native read; the read itself is a
spawned computation that outlives the caller's wait. -/
private def startReadImpl (impl : Impl) (size : UInt64) (ctx : Task.Ctx) : IO Unit := do
  let go ← impl.state.atomically do
    let s ← get
    if s.inflight || s.buffered then return false
    else
      set { s with inflight := true }
      return true
  if go then
    (Task.Async.spawn (discardNet (readOnceImpl impl size))).step (fun _ _ => pure ()) ctx

/-- The EAsync spelling of `startReadImpl`, for computations that carry their own step context. -/
private def startRead (impl : Impl) (size : UInt64) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    startReadImpl impl size ctx
    k (.ok ()) ctx⟩

/-- **Take the slot's outcome after readiness wins**, clearing the buffered bit iff an outcome or a terminal
slot state was taken. A stop (`outer none`) and a deadline take nothing, so the read's outcome stays in the slot
for the next receive. -/
private def consumeImpl (impl : Impl) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) :=
  ⟨fun k ctx =>
    (PinnedSlot.recv? impl.slot hooks clock stop deadline).step (fun r ctx' => do
      let took := match r with
        | .ok (some _)   => true
        | .error (.io _) => true
        | .error .closed => true
        | _              => false
      if took then
        impl.state.atomically (modify fun s => { s with buffered := false })
      match r with
      | .ok v    => k (.ok v) ctx'
      | .error e => k (.error e) ctx') ctx⟩

/-- **Take the slot's outcome on the no-controls path.** The readiness wait registers one plain waiter on the
slot and dequeues the outcome (`some none` end of stream, `some (some bytes)` data, `.error .closed` a closed
slot); no stop handle or deadline exists, so the stop shape `none` is never produced here. The buffered flag is
cleared on every dequeued outcome, matching the controlled consume. -/
private def consumeNoControls (impl : Impl) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) :=
  ⟨fun k ctx =>
    pinnedSlotTakeNoControlsStep impl.slot (fun outcome ctx' => do
      impl.state.atomically (modify fun s => { s with buffered := false })
      match outcome with
      | .ok v    => k (.ok (some v)) ctx'
      | .error e => k (.error e) ctx') ctx⟩

/-- **One admitted selectable read.** The caller has passed the owner check; bytes a previous sized take left
in the suffix are reported first, otherwise the native read is requested if none is outstanding, and the caller
waits on the slot's non-consuming readiness, which the controlled slot races against `stop` and the optional
deadline. The admission is released on every path, and a losing wait leaves the read running and its outcome
buffered. -/
private def selectBody (impl : Impl) (readSize suffixLimit : UInt64)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset)
    (k : Except LeanIn.Net.Error (Option (Option ByteArray)) → Task.Ctx → IO Unit)
    (ctx : Task.Ctx) : IO Unit := do
  match ← admitImpl impl true with
  | .closed    => k (.error .closed) ctx
  | .busy      => k (.error .busy) ctx
  | .writeShut => k (.error writeShutDownError) ctx
  | .admitted | .admittedFallback =>
      match ← takeReadSuffix impl suffixLimit with
      | some bytes =>
          releaseDirectionImpl impl true
          k (.ok (some (some bytes))) ctx
      | none =>
          startReadImpl impl readSize ctx
          (consumeImpl impl hooks clock stop deadline).step (fun r ctx' => do
            releaseDirectionImpl impl true
            match r with
            | .ok v    => k (.ok v) ctx'
            | .error e => k (.error e) ctx') ctx

/-- **The selectable read over one admitted direction.** Owner-checked, then the suffix-then-wait body runs in
the same step with `admitImpl`/`releaseDirectionImpl` folded around it. -/
private def select (pc : PinnedClient) (op : String) (readSize suffixLimit : UInt64)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    if ← ownerHere? ctx impl.ownerStop then
      selectBody impl readSize suffixLimit hooks clock stop deadline k ctx
    else
      k (.error (ownerRefusal op)) ctx⟩

/-- The delimiter scan over one admitted pinned reader, with the same suffix-cell discipline as the client's
sized read: the suffix cell is drained first in bounded windows, an empty suffix refills through the slot's
cancelable read, over-delivered bytes after a hit are retained ahead of the suffix, and a cap, a stop or a
failure restores every scanned byte ahead of it. -/
private partial def scanUntilPinned (impl : Impl) (delim : ByteArray) (maxLen : Nat)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) (acc : ByteArray) :
    Task.EAsync LeanIn.Net.Error (Option (Option RecvUntilResult)) := do
  let room := maxLen - acc.size
  if room == 0 then
    liftIO (prependReadSuffix impl acc)
    return some (some .capped)
  else
    match ← liftIO (takeReadSuffix impl room.toUInt64) with
    | some chunk =>
        let combined := acc ++ chunk
        let start := acc.size - (delim.size - 1)
        match findDelimiter delim combined start with
        | some e =>
            liftIO (prependReadSuffix impl (combined.extract e combined.size))
            return some (some (.found (combined.extract 0 e)))
        | none =>
            if combined.size >= maxLen then
              liftIO (prependReadSuffix impl combined)
              return some (some .capped)
            else
              scanUntilPinned impl delim maxLen hooks clock stop deadline combined
    | none =>
        startRead impl 65536
        let r ← captureError (consumeImpl impl hooks clock stop deadline)
        match r with
        | .error e =>
            liftIO (prependReadSuffix impl acc)
            throw e
        | .ok none =>
            liftIO (prependReadSuffix impl acc)
            return none
        | .ok (some none) =>
            if acc.isEmpty then return some none
            else return some (some (.eof acc))
        | .ok (some (some chunk)) =>
            if chunk.isEmpty then
              if acc.isEmpty then return some none
              else return some (some (.eof acc))
            else
              let n := min room chunk.size
              let consumed := chunk.extract 0 n
              let leftover := chunk.extract n chunk.size
              let combined := acc ++ consumed
              let start := acc.size - (delim.size - 1)
              match findDelimiter delim combined start with
              | some e =>
                  let after := combined.extract e combined.size
                  liftIO (prependReadSuffix impl (after ++ leftover))
                  return some (some (.found (combined.extract 0 e)))
              | none =>
                  if combined.size >= maxLen then
                    liftIO (prependReadSuffix impl (combined ++ leftover))
                    return some (some .capped)
                  else
                    liftIO (prependReadSuffix impl leftover)
                    scanUntilPinned impl delim maxLen hooks clock stop deadline combined

/-- Apply the public `recv` size rule to bytes produced by either the owner-native buffered take or the slot
wait: cap the returned prefix by `splitAt size` and retain the tail in the suffix ahead of later reads. -/
private def deliverRecvBytes (impl : Impl) (size : UInt64) (bytes : ByteArray) :
    IO ByteArray := do
  let count := splitAt size bytes.size
  if count < bytes.size then storeReadSuffix impl (bytes.extract count bytes.size)
  return bytes.extract 0 count

/-- **The no-controls receive body.** Owner admitted and the read direction held; bytes a previous sized take
left in the suffix are reported first; otherwise one owner-lane buffered take is attempted through the connection's
native guarded export, and only a decline (or an already-cancelled operation) falls back to starting one in-flight
native read and waiting for it through the slot's plain single readiness waiter. The read direction is released on
every path, and the public `recv` outcome shapes are mapped here. -/
private def recvBody (impl : Impl) (size : UInt64)
    (k : Except LeanIn.Net.Error (Option ByteArray) → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  match ← admitImpl impl true with
  | .closed    => k (.error .closed) ctx
  | .busy      => k (.error .busy) ctx
  | .writeShut => k (.error writeShutDownError) ctx
  | .admitted | .admittedFallback =>
      match ← takeReadSuffix impl size with
      | some bytes =>
          releaseDirectionImpl impl true
          k (.ok (some bytes)) ctx
      | none =>
          let waitAndConsume : IO Unit := do
            startReadImpl impl size ctx
            (consumeNoControls impl).step (fun r ctx' => do
              releaseDirectionImpl impl true
              match r with
              | .ok (some none) => k (.ok none) ctx'
              | .ok (some (some bytes)) =>
                  let out ← deliverRecvBytes impl size bytes
                  k (.ok (some out)) ctx'
              | .ok none => k (.error (.io "PinnedClient: the receive stopped")) ctx'
              | .error e => k (.error e) ctx') ctx
          let slotBusy ← impl.state.atomically do
            let s ← get
            return s.inflight || s.buffered
          if (← Task.Cancel.isSet ctx.cancel) || slotBusy then
            waitAndConsume
          else
            let take ← try
                (Runtime.Io.ownerBufferedRead impl.conn size).run
              catch e =>
                releaseDirectionImpl impl true
                throw e
            match take with
            | .data bytes =>
                releaseDirectionImpl impl true
                let out ← deliverRecvBytes impl size bytes
                k (.ok (some out)) ctx
            | .eof =>
                releaseDirectionImpl impl true
                k (.ok none) ctx
            | .declined => waitAndConsume

/-- **Receive up to `size` bytes**, `none` at end of stream. Owner-only; one read at a time. Bytes a stopped or
expired selectable read left in the slot are reported first, a chunk larger than `size` keeps its tail for the
next receive, and the no-controls path first attempts the owner-lane buffered take on the connection's native
guarded export before parking one in-flight native read on the private slot's single readiness wait.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recv (pc : PinnedClient) (size : UInt64 := 65536) :
    Task.EAsync LeanIn.Net.Error (Option ByteArray) :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    if ← ownerHere? ctx impl.ownerStop then
      recvBody impl size k ctx
    else
      k (.error (ownerRefusal "PinnedClient.recv")) ctx⟩

/-- The receive body for a stream handler that has already passed its own owner check. -/
private def recvOwned (pc : PinnedClient) (size : UInt64 := 65536) :
    Task.EAsync LeanIn.Net.Error (Option ByteArray) :=
  ⟨fun k ctx => recvBody (toImpl pc) size k ctx⟩

/-- **The selectable read.** The slot's readiness wait is raced against the caller's `stop` and optional deadline:
a stop reports outer `none`, an expired deadline `.error .deadline`, and neither takes anything from the slot, so
the next receive reports the bytes the read produced. Owner-only; a second concurrent read is `.busy`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recv? (pc : PinnedClient) (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) :=
  select pc "PinnedClient.recv?" 65536 0 hooks clock stop deadline

/-- **The delimiter-delimited cancelable read.** Owner-only and one read at a time over the slot-backed
pinned path, with the suffix-cell discipline the pinned sized read already uses: the suffix cell is drained
first, empty-suffix refills go through the slot's cancelable read, over-delivered bytes after a hit are
retained ahead of the suffix, and a cap, a stop or a failure restores every scanned byte. The outcome shapes
are `recv?`'s: outer `none` is the caller's stop, `some none` is end of stream with nothing collected, and
`some (some r)` carries `RecvUntilResult`. An empty delimiter returns `found` with no bytes before any read,
and `maxLen = 0` with a nonempty delimiter returns `capped` immediately; `maxLen` is never normalized.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvUntil? (pc : PinnedClient) (delim : ByteArray) (maxLen : UInt64)
    (hooks : Runtime.Hooks) (clock : Runtime.Clock)
    (stop : Task.Task Unit) (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync LeanIn.Net.Error (Option (Option RecvUntilResult)) :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    if ← ownerHere? ctx impl.ownerStop then
      match ← admitImpl impl true with
      | .closed    => k (.error .closed) ctx
      | .busy      => k (.error .busy) ctx
      | .writeShut => k (.error writeShutDownError) ctx
      | .admitted | .admittedFallback =>
          if delim.size == 0 then
            releaseDirectionImpl impl true
            k (.ok (some (some (.found ByteArray.empty)))) ctx
          else if maxLen == 0 then
            releaseDirectionImpl impl true
            k (.ok (some (some .capped))) ctx
          else
            (scanUntilPinned impl delim maxLen.toNat hooks clock stop deadline ByteArray.empty).step
              (fun r ctx' => do
                releaseDirectionImpl impl true
                match r with
                | .ok v    => k (.ok v) ctx'
                | .error e => k (.error e) ctx') ctx
    else
      k (.error (ownerRefusal "PinnedClient.recvUntil?")) ctx⟩

/-- The total byte count of a chunk array, in array order. -/
private def pinnedChunksTotalBytes (chunks : Array ByteArray) : Nat := Id.run do
  let mut total := 0
  for c in chunks do
    total := total + c.size
  return total

/-- The exact remainder of `chunks` after its first `written` bytes: the remaining zero-length chunks are kept
and only the chunk the prefix ended inside is sliced. -/
private def pinnedChunksAfterPrefix (chunks : Array ByteArray) (written : Nat) : Array ByteArray := Id.run do
  let mut rest : Array ByteArray := #[]
  let mut skip := written
  let mut cutting := true
  for c in chunks do
    let n := c.size
    if cutting then
      if skip >= n then
        skip := skip - n
      else
        cutting := false
        rest := rest.push (c.extract skip n)
        skip := 0
    else
      rest := rest.push c
  return rest

/-- The existing queued single-buffer write, with the direction released before the outcome is reported and a
carrier failure mapped through `ofCarrierIO` so a released owning loop reads as `.closed`. -/
private def sendFallback (impl : Impl) (data : ByteArray)
    (k : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit :=
  (Runtime.Io.send impl.conn data).step (fun r ctx' => do
    match r with
    | .ok ()    =>
        releaseDirectionImpl impl false
        k (.ok ()) ctx'
    | .error e  =>
        releaseWriteFailed impl
        k (.error (ofCarrierIO e)) ctx') ctx

/-- The existing queued vectored write, with the same release and error mapping as `sendFallback`. -/
private def sendAllFallback (impl : Impl) (data : Array ByteArray)
    (k : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit :=
  (Runtime.Io.sendAll impl.conn data).step (fun r ctx' => do
    match r with
    | .ok ()    =>
        releaseDirectionImpl impl false
        k (.ok ()) ctx'
    | .error e  =>
        releaseWriteFailed impl
        k (.error (ofCarrierIO e)) ctx') ctx

/-- One admitted single-buffer write: an owner-lane eager attempt while the operation is not already cancelled,
falling back to the existing queued write with the full input on decline and with exactly the unwritten remainder
on a partial prefix; a full eager write releases the direction and returns `.ok ()` with no queued submission,
and an eager failure releases the direction and reports through the carrier mapping. -/
private def sendBody (impl : Impl) (data : ByteArray)
    (k : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  match ← admitImpl impl false with
  | .closed    => k (.error .closed) ctx
  | .busy      => k (.error .busy) ctx
  | .writeShut => k (.error writeShutDownError) ctx
  | .admittedFallback => sendFallback impl data k ctx
  | .admitted =>
      if ← Task.Cancel.isSet ctx.cancel then
        sendFallback impl data k ctx
      else
        let outcome ← try
            (Runtime.Io.ownerWritePlan impl.conn).runBytes data
          catch e =>
            releaseDirectionImpl impl false
            throw e
        match outcome with
        | .declined => sendFallback impl data k ctx
        | .failed e =>
            releaseWriteFailed impl
            k (.error (ofCarrierIO e)) ctx
        | .written n =>
            if n == data.size then
              releaseDirectionImpl impl false
              k (.ok ()) ctx
            else
              sendFallback impl (data.extract n data.size) k ctx

/-- One admitted vectored write with the same eager, partial-remainder, failure and cancellation discipline as
`sendBody`. -/
private def sendAllBody (impl : Impl) (data : Array ByteArray)
    (k : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  match ← admitImpl impl false with
  | .closed    => k (.error .closed) ctx
  | .busy      => k (.error .busy) ctx
  | .writeShut => k (.error writeShutDownError) ctx
  | .admittedFallback => sendAllFallback impl data k ctx
  | .admitted =>
      let total := pinnedChunksTotalBytes data
      if ← Task.Cancel.isSet ctx.cancel then
        sendAllFallback impl data k ctx
      else
        let outcome ← try
            (Runtime.Io.ownerWritePlan impl.conn).runChunks data
          catch e =>
            releaseDirectionImpl impl false
            throw e
        match outcome with
        | .declined => sendAllFallback impl data k ctx
        | .failed e =>
            releaseWriteFailed impl
            k (.error (ofCarrierIO e)) ctx
        | .written n =>
            if n == total then
              releaseDirectionImpl impl false
              k (.ok ()) ctx
            else
              sendAllFallback impl (pinnedChunksAfterPrefix data n) k ctx

/-- **Send one buffer.** Owner-only; shares the write direction with `sendAll`. An owner-lane full eager write
returns `.ok ()` with no queued submission; a decline or partial prefix falls back to the queued write for the
exact unwritten bytes.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def send (pc : PinnedClient) (data : ByteArray) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    if ← ownerHere? ctx impl.ownerStop then
      sendBody impl data k ctx
    else
      k (.error (ownerRefusal "PinnedClient.send")) ctx⟩

/-- The single-buffer write body for a stream handler that has already passed its own owner check. -/
private def sendOwned (pc : PinnedClient) (data : ByteArray) :
    Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => sendBody (toImpl pc) data k ctx⟩

/-- **Send several buffers as one write.** Owner-only; shares the write direction with `send`. An owner-lane
full eager write returns `.ok ()` with no queued submission; a decline or partial prefix falls back to the queued
vectored write for the exact unwritten chunks.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def sendAll (pc : PinnedClient) (data : Array ByteArray) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    if ← ownerHere? ctx impl.ownerStop then
      sendAllBody impl data k ctx
    else
      k (.error (ownerRefusal "PinnedClient.sendAll")) ctx⟩

/-- The role one close call took: nothing left to do, joining the elected attempt, leading it, or failing
before a settlement could be installed. -/
private inductive CloseRole where
  | done
  | follower
  /-- The close already took its registrations: no settlement can be installed, so settle the caller closed. -/
  | refused
  /-- The step carries neither the owner-stop capability nor the typed shared-admission route, so no route of
  its own can observe the executor's stop refusal. Nothing was registered or parked; the call is failed
  locally rather than settled as if the executor had closed. -/
  | unroutable
  | leader

/-- The error a joining close reports when its step has neither the owner-stop capability nor the typed
shared-admission route: its parked result would have no route that could observe the executor's stop refusal.
This is a local route failure, not the executor's closed admission. -/
private def unroutableCloseError : LeanIn.Net.Error :=
  .io "PinnedClient.close: the joining step carries neither an owner-stop registration nor a typed \
    shared-admission route, so the close result cannot observe the executor's refusal"

/-- The close body for a step that has already passed the owner check. The first call leads; calls that arrive
while it is in flight join its result, and a call on a released handle is a no-op; a leader's native acknowledgement
settles the election and every joiner on the owner lane. -/
private def closeStep (impl : Impl)
    (k : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit) (ctx1 : Task.Ctx) : IO Unit := do
  -- The joining caller's settlement is built from this step's own continuation, so the item the arbitration
  -- selects is what resumes it.
  let closedItem : Task.Item :=
    Task.Item.ofDeferred ctx1 fun ctx' => k (.error .closed) ctx'
  -- Classify and, for a joiner, install its closed settlement in the same state section: a leader or a released
  -- handle therefore never leaves a registration for the stop section to drain, and a joiner cannot be missed by
  -- a leader that drains `closeWaiters` first. The registration is not made speculatively, because
  -- `OwnerStop.cancel` cannot retract a hook the stop section has taken.
  let role ← impl.state.atomically do
    let s ← get
    if s.closed then return CloseRole.done
    else if s.closing then
      match ctx1.ownerStop with
      | some cap =>
          match ← Sched.Executor.OwnerStop.register cap closedItem with
          | some id =>
              set { s with closeWaiters :=
                { stop := some (cap, id), ctx := ctx1, run := k } :: s.closeWaiters }
              return CloseRole.follower
          | none =>
              -- The close already took its registrations: no settlement can be installed and no route
              -- outlives the closed admission, so settle this caller closed now.
              return CloseRole.refused
      | none =>
          -- No capability: the typed shared-admission sidecar is the only route that reports the executor's
          -- stop refusal. A context that records no executor identity was refused by the owner check above,
          -- so what reaches here is an owner-bearing `Task.Ctx.at`, which may default `ownerStop` to none.
          -- Without the sidecar its Unit-only `resumeShared` cannot observe that refusal, so refuse the call
          -- locally before any registration or waiter is installed rather than park it and silently report
          -- it delivered.
          match ctx1.resumeSharedAdmission with
          | some admission =>
              set { s with closeWaiters :=
                { admission := some admission, ctx := ctx1, run := k } :: s.closeWaiters }
              return CloseRole.follower
          | none =>
              return CloseRole.unroutable
    else
      set { s with closing := true }
      return CloseRole.leader
  match role with
  | .done => k (.ok ()) ctx1
  | .refused => k (.error .closed) ctx1
  | .unroutable => k (.error unroutableCloseError) ctx1
  | .follower => pure ()
  | .leader =>
      PinnedSlot.close impl.slot
      (Runtime.Io.closeWaitWithRefusal impl.conn Runtime.Io.loopGoneError).step
        (fun r ctx2 => do
          -- `closeWaitWithRefusal` carries the carrier failure on its own channel; unwrap it into the one leader
          -- outcome the joiners must observe.
          let result : Except LeanIn.Net.Error Unit :=
            match r with
            | .ok ()   => .ok ()
            | .error e => .error (ofCarrierIO e)
          -- The attempt is terminal on either outcome, so the election and every joiner are detached under the
          -- one state lock before any of them is resumed: a later `close` leads a fresh attempt (a failure
          -- leaves the handle unreleased), and no joined caller is left on a stop hook. The leader's own
          -- outcome is the joiners' committed result; when the stop section already took a registration its
          -- closed item is that joiner's settlement instead.
          let waiters ← impl.state.atomically do
            let s ← get
            let closed := match result with
              | .ok ()   => true
              | .error _ => s.closed
            let ws := s.closeWaiters
            set { s with closing := false, closed := closed, closeWaiters := [] }
            return ws
          for w in waiters do
            -- Each waiter's settlement is built from the context it parked with: its own token and ambient
            -- context, with only the route read at the worker that fires it. Building the item from the
            -- leader's context here would stamp it with the leader's token, and a cancellation of that token
            -- after the commit above retired the registration would skip the still-live follower entirely.
            let item : Task.Item :=
              Task.Item.ofDeferred w.ctx fun ctx' => w.run result ctx'
            match w.stop with
            | some (cap, stopId) =>
                -- The delivery origin is the leader's current firing lane alone: a current identity that names
                -- the follower's route cap is owner-made and takes the lane without a wake; a different
                -- identity, or no current identity at all, is foreign and makes the lane ready and wakes the
                -- parked owner. The settlement target stays this waiter's `cap`/`stopId`, and the item stays
                -- stamped with `w.ctx`, so it still runs under the follower's own context.
                let laneOwned ← ctx2.matchesCurrentOwnerStop cap
                match laneOwned with
                | some true =>
                    let _ ← Sched.Executor.OwnerStop.commitOwner cap stopId item
                    pure ()

                | some false =>
                    let _ ← Sched.Executor.OwnerStop.commit cap stopId item
                    pure ()
                | none =>
                    let _ ← Sched.Executor.OwnerStop.commit cap stopId item
                    pure ()
            | none =>
                -- A caller with no capability parked on its typed shared-admission route, and the item and the
                -- closed fallback both carry its own stored context: a live delivery succeeds on that route,
                -- and a refused delivery settles the follower closed.
                match w.admission with
                | some typed =>
                    match ← typed item with
                    | .accepted => pure ()
                    | .refused  =>
                        -- The route refused: the executor's pinned admission is closed, so nothing is queued on
                        -- the stopped owner lane. The follower's own deferred item is fired through its token
                        -- gate on the read-only lane its context records; the writable `worker` field selects
                        -- no lane here.
                        let fallback : Task.Item :=
                          Task.Item.ofDeferred w.ctx fun ctx' => w.run (.error .closed) ctx'
                        match w.ctx.currentOwnerLane? with
                        | some (_, lane) =>
                            fallback.fireWith lane
                        | none =>
                            -- No current identity: no lane can be selected without the writable worker field,
                            -- so there is no `fireWith` target. The follower's own token still gates its
                            -- terminal: a cancelled follower takes its local cancellation terminal and its
                            -- continuation is not invoked, and a live one gets exactly `.error .closed` under
                            -- its own saved context.
                            unless ← fallback.cancelled do
                              w.run (.error .closed) w.ctx
                | none =>
                    -- No waiter is installed without a registration or the typed route, so this cannot arise;
                    -- fail loudly rather than claim a delivery no route made.
                    w.run (.error unroutableCloseError) w.ctx
          match result with
          | .ok ()   => k (.ok ()) ctx2
          | .error e => k (.error e) ctx2) ctx1

/-- **Close the connection.** Owner-only. The first call leads; calls that arrive while it is in flight join its
result, and a call on a released handle is a no-op. A failed attempt leaves the handle unreleased, so a later call
leads a fresh attempt rather than reporting success for a socket that is still open.

A joining call is classified first and installs its closed settlement in the same state section that makes it a
joiner, before its step ends without resuming: a leader or a released handle never leaves a registration behind,
and `OwnerStop.cancel` is never relied on to retract a hook the stop section may already have drained.
`OwnerStop.commit` is the single arbitration, made through the capability the registration retained so it acts on
the registering step's own worker identity. The leader chooses the no-wake `commitOwner` when its current firing
identity names that same lane, and the foreign `commit` (which makes the lane ready and wakes a parked carrier)
otherwise; the item it commits still carries the follower's saved context. If the leader's commit wins it
retires the registration and queues the exact result item on the owner's lane; if the stop wins, the stop section
places the registered closed item instead. Either way exactly one item runs, and it calls the joining caller's own
continuation - with the committed result or with the closed error.

A joining step whose context carries no capability cannot install a stop settlement; it parks only when its
context also carries the typed shared-admission route, and the leader then delivers the result on that route.
When the route reports the executor's closed admission, the leader settles the follower closed by firing a
closed fallback item through the item's own token gate on the read-only lane the follower's context records
(`Ctx.currentOwnerLane?`) — not by calling its continuation directly, not by queueing on the stopped lane, and
never from the writable `worker` field — so a follower whose token was cancelled meanwhile is skipped and a live
one gets exactly `.error .closed` under its own rebound context. A follower context that records no current lane
does not fabricate one: its own token gate still decides, so a cancelled follower takes its local cancellation
terminal without its continuation running, and a live one gets `.error .closed` under its saved context. A
context with neither the capability nor that sidecar is refused before any registration or waiter is installed:
a Unit-only route cannot observe a refused delivery, so parking on it would silently strand the caller, and
reporting it closed would fabricate the executor's admission. The refusal is a local `.io` route error. A
capability whose `register` already answers `none` means the close took its registrations, so that call settles
closed at once instead of parking on nothing. A parked follower's registered item and closed fallback are built
from the context that step parked with, so cancelling the leader's token after the commit retires the
registration does not skip the follower.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def close (pc : PinnedClient) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    if ← ownerHere? ctx impl.ownerStop then
      closeStep impl k ctx
    else
      k (.error (ownerRefusal "PinnedClient.close")) ctx⟩

/-- The close body for a session or stream handler that has already passed its own owner check. -/
private def closeOwned (pc : PinnedClient) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => closeStep (toImpl pc) k ctx⟩

/-- **The `Transport` dictionary for a pinned client.** The selectable read is the slot-backed `recv?`: a stop
returns outer `none`, an expired deadline `.error .deadline`, and neither consumes the read's outcome. A carrier
failure whose owning loop is gone reads as `.closed`. The size-aware selectable read `recvSized?` is advertised:
it bounds the returned chunk by the requested size, normalizing zero and values above 65,536 to the 65,536-byte
cap, retains any unreturned suffix for the next read, and inherits `recv?`'s stop, deadline and result shapes. -/
def transport : Transport PinnedClient where
  recv := fun pc size => recv pc size
  sendAll := fun pc chunks => sendAll pc chunks
  recv? := fun hooks clock pc stop deadline => recv? pc hooks clock stop deadline
  close := fun pc => close pc
  recvSized? := some (fun hooks clock pc size stop deadline => do
    let size := normalizeReadSize size
    let r ← select pc "PinnedClient.recvSized?" size size hooks clock stop deadline
    match r with
    | some (some bytes) =>
        let count := splitAt size bytes.size
        if count < bytes.size then
          liftIO (storeReadSuffix (toImpl pc) (bytes.extract count bytes.size))
        return some (some (bytes.extract 0 count))
    | other => return other)

/-- **The owner-gated write-side finish for `PinnedClient.connectedStream`.** The owner check runs before any
state or socket work. Under the state lock a closed handle refuses `.closed`, a closing handle refuses `.busy`,
a stored terminal finish failure is reported without carrier I/O, an already-finished write side reports success
without carrier I/O, and a write in progress refuses `.busy`. Otherwise the write direction is taken with
`writing` set and `Runtime.Io.shutdown` runs outside the lock; its success sets `writeFinished` so later writes
refuse while reads stay admitted, and a native failure is stored as the terminal typed `finishFailed` (`.closed`
for a closed or loop-gone handle, otherwise `.io` with the carrier's description). The write direction is
released on every path. -/
private def finishStep (impl : Impl)
    (k : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  let plan : Except LeanIn.Net.Error Bool ← impl.state.atomically do
    let s ← get
    if s.closed then return .error .closed
    else if s.closing then return .error .busy
    else
      match s.finishFailed with
      | some e => return .error e
      | none =>
          if s.writeFinished then return .ok false
          else if s.writing then return .error .busy
          else
            set { s with writing := true }
            return .ok true
  match plan with
  | .error e => k (.error e) ctx
  | .ok false => k (.ok ()) ctx
  | .ok true =>
      (Runtime.Io.shutdown impl.conn).step (fun r ctx' => do
        match r with
        | .ok () =>
            impl.state.atomically do
              let s ← get
              set { s with writing := false, writeFinished := true }
            k (.ok ()) ctx'
        | .error e =>
            let mapped := finishErrorOf e
            impl.state.atomically do
              let s ← get
              set { s with writing := false, finishFailed := some mapped }
            k (.error mapped) ctx') ctx

private def finishPinnedClient (pc : PinnedClient) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    if ← ownerHere? ctx impl.ownerStop then
      finishStep impl k ctx
    else
      k (.error (ownerRefusal "PinnedClient.finish")) ctx⟩

/-- The finish body for a stream handler that has already passed its own owner check. -/
private def finishOwned (pc : PinnedClient) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => finishStep (toImpl pc) k ctx⟩

/-- **The `ConnectedStream` dictionary for a pinned client.** The handle stays owner-only and keeps its
`LeanIn.Net.Error` channel: `read` and `write` run through the owner-checked receive and send, `write` reports
the whole buffer because native TCP writes are unbuffered, `flush` succeeds without native work, `close`
reports a refusal, and `finish?` is the owner-gated idempotent write-side half-close (`finishPinnedClient`)
whose later writes refuse while reads stay usable. The legacy `PinnedClient.transport` dictionary above is
unchanged. -/
def connectedStream : ConnectedStream LeanIn.Net.Error PinnedClient where
  read := fun pc size => recv pc size
  write := fun pc bytes => do
    send pc bytes
    return bytes.size
  flush := fun _ => pure ()
  close := fun pc => close pc
  recv? := some (fun hooks clock pc stop deadline => LeanIn.Net.Tcp.PinnedClient.recv? pc hooks clock stop deadline)
  recvUntil? := some (fun hooks clock pc delim maxLen stop deadline =>
    LeanIn.Net.Tcp.PinnedClient.recvUntil? pc delim maxLen hooks clock stop deadline)
  finish? := some finishPinnedClient

end PinnedClient

/-! ## Pinned streaming exchange

The session and stream tokens below sit on top of the owner-only pinned client: a session admits one active
stream at a time over its connection and closes the session's client on an unclean teardown, while a stream
exposes a pull-based request body and a pull-based response body. Every operation is a `Pinned` computation whose
first step re-checks the pinned client's owner lane through the client's own refusal; every state transition runs
on the owner lane in an `OwnerLaneCell` whose stored cell is published at creation so a handle dropped on any
thread can finalize it safely, while the cells are never destroyed because a closed session or stream still
answers idempotent close and terminal refusals from its state. A typed `LeanIn.Net.Error` refusal travels on the
returned `Except` rather than thrown. -/

/-- **A pull-based body source whose operations run on the owner lane.** `next` pulls the next chunk, with
`.ok none` at end of stream, and `close` releases the source; both carry the source's own typed
`LeanIn.Net.Error` failure on the `Except` channel. -/
structure PinnedBodySource where
  /-- Pull the next chunk; `.ok none` is end of stream. -/
  next : LeanIn.Runtime.Pinned (Except LeanIn.Net.Error (Option ByteArray))
  /-- Release the source; best-effort callers ignore its outcome. -/
  close : LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit)

/-- The phase of one stream handle: open, cancelled, or closed. -/
private inductive StreamPhase
  | «open»
  | cancelled
  | closed

/-- The session's lifecycle in an owner-lane cell: closed, one active stream id, and the next id to allocate. -/
private structure SessionState where
  closed : Bool := false
  active : Option Nat := none
  nextId : Nat := 0

/-- One stream's lifecycle in an owner-lane cell: its phase, the request pump's busy and finished bits, and the
response reader's reading and done bits. -/
private structure StreamState where
  phase : StreamPhase := .«open»
  requestBusy : Bool := false
  requestFinished : Bool := false
  responseReading : Bool := false
  responseDone : Bool := false
  responseClosed : Bool := false

private instance : Nonempty SessionState := ⟨{}⟩
private instance : Nonempty StreamState := ⟨{}⟩

private structure ClientSessionImpl where
  client : PinnedClient
  state : Runtime.OwnerLaneCell SessionState

private structure StreamImpl where
  client : PinnedClient
  session : ClientSessionImpl
  id : Nat
  request : PinnedBodySource
  state : Runtime.OwnerLaneCell StreamState

namespace ClientSession
private structure Spec where
  ty : Type
  ofImpl : ClientSessionImpl → ty
  toImpl : ty → ClientSessionImpl

private def specImpl : Spec where
  ty := ClientSessionImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl
end ClientSession

/-- **A pinned client session.** A token over the private implementation: it owns the client handle and the
session's one-active-stream lifecycle, and is held and handed back to `ClientSession`'s operations without exposing
its representation. `PinnedClient.openSession` is its producer. -/
def ClientSession : Type := (ClientSession.spec).ty

namespace ClientSession

private def ofImpl (i : ClientSessionImpl) : ClientSession := (ClientSession.spec).ofImpl i
private def toImpl (s : ClientSession) : ClientSessionImpl := (ClientSession.spec).toImpl s

end ClientSession

namespace StreamHandle
private structure Spec where
  ty : Type
  ofImpl : StreamImpl → ty
  toImpl : ty → StreamImpl

private def specImpl : Spec where
  ty := StreamImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl
end StreamHandle

/-- **A pinned stream handle.** A token over the private implementation: one admitted stream id on a session,
with its request body source and response/request state. `ClientSession.openStream` is its producer. -/
def StreamHandle : Type := (StreamHandle.spec).ty

namespace StreamHandle

private def ofImpl (i : StreamImpl) : StreamHandle := (StreamHandle.spec).ofImpl i
private def toImpl (h : StreamHandle) : StreamImpl := (StreamHandle.spec).toImpl h

end StreamHandle

namespace ClientSession

/-- **Open one stream on the session.** Owner-only through the session's client. A closed session refuses
`.closed`, a session with an active stream refuses `.busy`, and otherwise the next id is allocated and recorded
as the active stream. The stream's request source is the supplied `PinnedBodySource`, pulled one chunk at a time
by `StreamHandle.pumpRequest`.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def openStream (s : ClientSession) (request : PinnedBodySource) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error StreamHandle) :=
  let impl := ClientSession.toImpl s
  PinnedClient.ownerGateP impl.client "ClientSession.openStream" do
    let st ← Runtime.OwnerLaneCell.get impl.state
    if st.closed then pure (.error .closed)
    else
      match st.active with
      | some _ => pure (.error .busy)
      | none =>
          let id := st.nextId
          Runtime.OwnerLaneCell.set impl.state { st with nextId := id + 1, active := some id }
          let state ← Runtime.OwnerLaneCell.new ({} : StreamState)
          let _ ← Runtime.OwnerLaneCell.markOnPublish state
          pure (.ok (StreamHandle.ofImpl ⟨impl.client, impl, id, request, state⟩))

/-- **Close the session.** Owner-only. A closed session returns `.ok ()` idempotently; otherwise the session is
marked closed with no active stream, and the client is closed through the pinned client's close path, whose typed
outcome is returned. A previously opened stream observes the session as closed and refuses further stream
operations or tears down its socket on an unclean close.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def close (s : ClientSession) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit) := do
  let impl := ClientSession.toImpl s
  let gate : LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Bool) :=
    PinnedClient.ownerGateP impl.client "ClientSession.close" do
      let st ← Runtime.OwnerLaneCell.get impl.state
      if st.closed then pure (.ok true)
      else
        Runtime.OwnerLaneCell.set impl.state { st with closed := true, active := none }
        pure (.ok false)
  match ← gate with
  | .error e => pure (.error e)
  | .ok true => pure (.ok ())
  | .ok false => LeanIn.Runtime.Pinned.awaitTask (PinnedClient.closeOwned impl.client)

end ClientSession

namespace StreamHandle

/-- Pull exactly the request source's next chunk, ignoring a raised `IO.Error` in favour of an inline empty
cleanup. -/
private def closeSourceBestEffort (impl : StreamImpl) : LeanIn.Runtime.Pinned Unit :=
  LeanIn.Runtime.Pinned.handle
    (do
      let _ ← impl.request.close
      pure ())
    (fun _ => pure ())

/-- Pull one raw chunk from the request source, mapping a raised `IO.Error` to `.io (toString e)`. -/
private def pullRequestRaw (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error (Option ByteArray)) :=
  LeanIn.Runtime.Pinned.handle
    impl.request.next
    (fun e => pure (.error (LeanIn.Net.Error.io (toString e))))

/-- Clear the request pump's busy bit in the owner-lane stream cell. -/
private def clearRequestBusy (impl : StreamImpl) : IO Unit := do
  let st ← Runtime.OwnerLaneCell.get impl.state
  Runtime.OwnerLaneCell.set impl.state { st with requestBusy := false }

/-- Clear the request busy bit and record the request's write-side finish. -/
private def markRequestFinished (impl : StreamImpl) : IO Unit := do
  let st ← Runtime.OwnerLaneCell.get impl.state
  Runtime.OwnerLaneCell.set impl.state { st with requestBusy := false, requestFinished := true }

/-- One owner-gated request-side step: cancelled and closed phases refuse their typed outcomes, a busy request
refuses `.busy`, a finished request reports `false` after the session-closed check, and an open request is
admitted by setting the busy bit and clearing it again if the session closed before the admission. -/
private def requestGateP (impl : StreamImpl) (op : String) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Bool) :=
  PinnedClient.ownerGateP impl.client op do
    let st ← Runtime.OwnerLaneCell.get impl.state
    match st.phase with
    | .cancelled => pure (.error .cancelled)
    | .closed => pure (.error .closed)
    | .«open» =>
        if st.requestBusy then pure (.error .busy)
        else if st.requestFinished then
          if (← Runtime.OwnerLaneCell.get impl.session.state).closed then pure (.error .closed)
          else pure (.ok false)
        else
          Runtime.OwnerLaneCell.set impl.state { st with requestBusy := true }
          if (← Runtime.OwnerLaneCell.get impl.session.state).closed then
            clearRequestBusy impl
            pure (.error .closed)
          else pure (.ok true)

/-- **Pull one request chunk without sending it.** Owner-only. A cancelled stream refuses `.cancelled`, a closed
stream or a closed session refuses `.closed`, a concurrent request operation refuses `.busy`, a finished request
returns `.ok none`, and otherwise the stream admits one pull and reads the next chunk from the request source
directly (no send and no finish). The busy bit is cleared before returning the source's error or chunk.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
private def requestNextImpl (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error (Option ByteArray)) := do
  match ← requestGateP impl "StreamHandle.requestBody.next" with
  | .error e => pure (.error e)
  | .ok admitted =>
      if !admitted then pure (.ok none)
      else
        match ← pullRequestRaw impl with
        | .error e =>
            let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
            pure (.error e)
        | .ok none =>
            let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
            pure (.ok none)
        | .ok (some chunk) =>
            let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
            pure (.ok (some chunk))

/-- **Close the stream's request source.** Owner-only. A cancelled stream refuses `.cancelled`, a closed stream
or a closed session refuses `.closed`, and a concurrent request operation refuses `.busy`; otherwise the request
source is closed best-effort and `.ok ()` is returned.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
private def requestCloseGateP (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit) :=
  PinnedClient.ownerGateP impl.client "StreamHandle.requestBody.close" do
    let st ← Runtime.OwnerLaneCell.get impl.state
    match st.phase with
    | .cancelled => pure (.error .cancelled)
    | .closed => pure (.error .closed)
    | .«open» =>
        if st.requestBusy then pure (.error .busy)
        else if (← Runtime.OwnerLaneCell.get impl.session.state).closed then pure (.error .closed)
        else pure (.ok ())

private def requestCloseImpl (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit) := do
  match ← requestCloseGateP impl with
  | .error e => pure (.error e)
  | .ok () =>
      let _ ← closeSourceBestEffort impl
      pure (.ok ())

/-- **Take the stream's request body source.** Owner-only. A cancelled stream refuses `.cancelled`, a closed
stream or a closed session refuses `.closed`, and an open stream returns a source whose `next` pulls a chunk from
the request source directly without sending (`requestNextImpl`, concurrent request operations refused `.busy`)
and whose `close` closes the request source best-effort (`requestCloseImpl`, concurrent request operations
refused `.busy`).
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def requestBody (h : StreamHandle) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error PinnedBodySource) :=
  let impl := StreamHandle.toImpl h
  PinnedClient.ownerGateP impl.client "StreamHandle.requestBody" do
    let st ← Runtime.OwnerLaneCell.get impl.state
    match st.phase with
    | .cancelled => pure (.error .cancelled)
    | .closed => pure (.error .closed)
    | .«open» =>
        if (← Runtime.OwnerLaneCell.get impl.session.state).closed then pure (.error .closed)
        else pure (.ok { next := requestNextImpl impl, close := requestCloseImpl impl })

private def cancelGateP (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Bool) :=
  PinnedClient.ownerGateP impl.client "StreamHandle.cancel" do
    let st ← Runtime.OwnerLaneCell.get impl.state
    match st.phase with
    | .closed => pure (.error .closed)
    | .cancelled => pure (.ok false)
    | .«open» =>
        Runtime.OwnerLaneCell.set impl.state { st with phase := .cancelled }
        let ss ← Runtime.OwnerLaneCell.get impl.session.state
        if ss.closed then
          let st2 ← Runtime.OwnerLaneCell.get impl.state
          match st2.phase with
          | .cancelled => Runtime.OwnerLaneCell.set impl.state { st2 with phase := .«open» }
          | _ => pure ()
          pure (.error .closed)
        else
          Runtime.OwnerLaneCell.set impl.session.state { ss with closed := true, active := none }
          pure (.ok true)

/-- **Cancel the stream.** Owner-only. A closed stream refuses `.closed`; a cancelled stream returns `.ok ()`
idempotently without repeating teardown. An open stream on a closed session refuses `.closed`. Otherwise an open
stream moves to the cancelled phase, marks its session closed with no active stream, closes the request source
best-effort, and closes the underlying pinned client, returning that close's typed outcome. Cancellation
therefore terminates the whole session's connection rather than only this stream.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def cancel (h : StreamHandle) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit) := do
  let impl := StreamHandle.toImpl h
  match ← cancelGateP impl with
  | .error e => pure (.error e)
  | .ok admitted =>
      if admitted then
        let _ ← closeSourceBestEffort impl
        LeanIn.Runtime.Pinned.awaitTask (PinnedClient.closeOwned impl.client)
      else pure (.ok ())

/-- **Pull one response chunk directly from the pinned client.** Owner-only. A cancelled stream refuses
`.cancelled`, a closed stream or a closed session refuses `.closed`, a completed response returns `.ok none`
without another read, and a second concurrent read refuses `.busy`. Otherwise one read of up to 65536 bytes is
awaited through `PinnedClient.recv`; a read error clears the in-flight bit and returns that error, end of stream
marks the response done, and a chunk clears the in-flight bit and returns `.ok (some chunk)`. One chunk per call,
with no background task.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
private def responseNextAsync (impl : StreamImpl) :
    Task.EAsync LeanIn.Net.Error (Option ByteArray) :=
  ⟨fun k ctx => do
    let pcImpl := PinnedClient.toImpl impl.client
    if ← PinnedClient.ownerHere? ctx pcImpl.ownerStop then
      let st ← Runtime.OwnerLaneCell.get impl.state
      match st.phase with
      | .cancelled => k (.error .cancelled) ctx
      | .closed => k (.error .closed) ctx
      | .«open» =>
          if st.responseClosed then k (.error .closed) ctx
          else if st.responseDone then
            if (← Runtime.OwnerLaneCell.get impl.session.state).closed then k (.error .closed) ctx
            else k (.ok none) ctx
          else if st.responseReading then k (.error .busy) ctx
          else
            Runtime.OwnerLaneCell.set impl.state { st with responseReading := true }
            if (← Runtime.OwnerLaneCell.get impl.session.state).closed then
              let st2 ← Runtime.OwnerLaneCell.get impl.state
              Runtime.OwnerLaneCell.set impl.state { st2 with responseReading := false }
              k (.error .closed) ctx
            else
              (PinnedClient.recvOwned impl.client 65536).step (fun r ctx' => do
                match r with
                | .error e =>
                    let st2 ← Runtime.OwnerLaneCell.get impl.state
                    Runtime.OwnerLaneCell.set impl.state { st2 with responseReading := false }
                    k (.error e) ctx'
                | .ok none =>
                    let st2 ← Runtime.OwnerLaneCell.get impl.state
                    Runtime.OwnerLaneCell.set impl.state
                      { st2 with responseReading := false, responseDone := true }
                    k (.ok none) ctx'
                | .ok (some chunk) =>
                    let st2 ← Runtime.OwnerLaneCell.get impl.state
                    Runtime.OwnerLaneCell.set impl.state { st2 with responseReading := false }
                    k (.ok (some chunk)) ctx') ctx
    else
      k (.error (PinnedClient.ownerRefusal "StreamHandle.responseBody.next")) ctx⟩

private def responseNext (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error (Option ByteArray)) :=
  LeanIn.Runtime.Pinned.awaitTask (responseNextAsync impl)

/-- **Close the stream's response source.** Owner-only. A cancelled stream refuses `.cancelled`, a closed stream
or a closed session refuses `.closed`, and a concurrent read refuses `.busy`; otherwise the response source is
marked closed (returning `.ok ()` idempotently when already closed). `responseNext` then refuses `.closed`.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
private def responseCloseImpl (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit) :=
  PinnedClient.ownerGateP impl.client "StreamHandle.responseBody.close" do
    let st ← Runtime.OwnerLaneCell.get impl.state
    match st.phase with
    | .cancelled => pure (.error .cancelled)
    | .closed => pure (.error .closed)
    | .«open» =>
        if st.responseReading then pure (.error .busy)
        else if st.responseClosed then
          if (← Runtime.OwnerLaneCell.get impl.session.state).closed then pure (.error .closed)
          else pure (.ok ())
        else
          Runtime.OwnerLaneCell.set impl.state { st with responseClosed := true }
          if (← Runtime.OwnerLaneCell.get impl.session.state).closed then
            let st2 ← Runtime.OwnerLaneCell.get impl.state
            Runtime.OwnerLaneCell.set impl.state { st2 with responseClosed := false }
            pure (.error .closed)
          else pure (.ok ())

/-- **Take a pull-based response body source.** Owner-only. A cancelled stream refuses `.cancelled`, a closed
stream or a closed session refuses `.closed`, and an open stream returns a source whose `next` is `responseNext`
(one bounded chunk per call, concurrent reads refused `.busy`) and whose `close` is `responseCloseImpl` (marks
only the response source closed, refusing `.busy` during an in-flight read).
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def responseBody (h : StreamHandle) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error PinnedBodySource) :=
  let impl := StreamHandle.toImpl h
  PinnedClient.ownerGateP impl.client "StreamHandle.responseBody" do
    let st ← Runtime.OwnerLaneCell.get impl.state
    match st.phase with
    | .cancelled => pure (.error .cancelled)
    | .closed => pure (.error .closed)
    | .«open» =>
        if (← Runtime.OwnerLaneCell.get impl.session.state).closed then pure (.error .closed)
        else pure (.ok { next := responseNext impl, close := responseCloseImpl impl })

/-- **Pull and send one request chunk.** Owner-only. A cancelled stream refuses `.cancelled`, a closed stream or
a closed session refuses `.closed`, a concurrent pump refuses `.busy`, a finished request returns `.ok none`, and
otherwise the stream admits one pump. The request source is pulled with a raised `IO.Error` mapped to
`.io (toString e)`; a source error clears the busy bit, closes the source best-effort and returns the error;
`.ok none` awaits the client's write-side finish, marks the request finished on success and closes the source
best-effort; a chunk is sent through `PinnedClient.send` and returned on success. One chunk per call, with no
background task.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def pumpRequest (h : StreamHandle) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error (Option ByteArray)) := do
  let impl := StreamHandle.toImpl h
  match ← requestGateP impl "StreamHandle.pumpRequest" with
  | .error e => pure (.error e)
  | .ok admitted =>
      if !admitted then pure (.ok none)
      else
        match ← pullRequestRaw impl with
        | .error e =>
            let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
            let _ ← closeSourceBestEffort impl
            pure (.error e)
        | .ok none =>
            match ← LeanIn.Runtime.Pinned.awaitTask (PinnedClient.finishOwned impl.client) with
            | .ok () =>
                let _ ← LeanIn.Runtime.Pinned.liftIO (markRequestFinished impl)
                let _ ← closeSourceBestEffort impl
                pure (.ok none)
            | .error e =>
                let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
                pure (.error e)
        | .ok (some chunk) =>
            match ← LeanIn.Runtime.Pinned.awaitTask (PinnedClient.sendOwned impl.client chunk) with
            | .ok () =>
                let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
                pure (.ok (some chunk))
            | .error e =>
                let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
                pure (.error e)

/-- **Finish the request side.** Owner-only. A cancelled stream refuses `.cancelled`, a closed stream or a
closed session refuses `.closed`, an in-flight pump refuses `.busy`, and an already finished request returns
`.ok ()` idempotently. Otherwise the stream admits the finish, awaits the pinned client's write-side finish,
marks the request finished and closes the source best-effort on success, and clears the busy bit on failure.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def finishRequest (h : StreamHandle) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit) := do
  let impl := StreamHandle.toImpl h
  match ← requestGateP impl "StreamHandle.finishRequest" with
  | .error e => pure (.error e)
  | .ok admitted =>
      if !admitted then pure (.ok ())
      else
        match ← LeanIn.Runtime.Pinned.awaitTask (PinnedClient.finishOwned impl.client) with
        | .ok () =>
            let _ ← LeanIn.Runtime.Pinned.liftIO (markRequestFinished impl)
            let _ ← closeSourceBestEffort impl
            pure (.ok ())
        | .error e =>
            let _ ← LeanIn.Runtime.Pinned.liftIO (clearRequestBusy impl)
            pure (.error e)

/-- **Close the stream.** Owner-only. A closed stream returns `.ok ()` idempotently; a cancelled stream moves to
the closed phase and returns `.ok ()` without repeating teardown. An open stream on a closed session refuses
`.closed`. Otherwise an open stream moves to the closed phase: if both the request is finished and the response is
done its session's active slot is cleared when it still names this stream and the call returns `.ok ()`;
otherwise the session is marked closed with no active stream, the request source is closed best-effort, and the
pinned client is closed, returning that close's typed outcome.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
private def closeGateP (impl : StreamImpl) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Bool) :=
  PinnedClient.ownerGateP impl.client "StreamHandle.close" do
    let st ← Runtime.OwnerLaneCell.get impl.state
    match st.phase with
    | .closed => pure (.ok false)
    | .cancelled =>
        Runtime.OwnerLaneCell.set impl.state { st with phase := .closed }
        pure (.ok false)
    | .«open» =>
        let clean := st.requestFinished && st.responseDone
        Runtime.OwnerLaneCell.set impl.state { st with phase := .closed }
        let ss ← Runtime.OwnerLaneCell.get impl.session.state
        if ss.closed then
          let st2 ← Runtime.OwnerLaneCell.get impl.state
          match st2.phase with
          | .closed => Runtime.OwnerLaneCell.set impl.state { st2 with phase := .«open» }
          | _ => pure ()
          pure (.error .closed)
        else if clean then
          let ss2 ← Runtime.OwnerLaneCell.get impl.session.state
          match ss2.active with
          | some aid =>
              if aid == impl.id then
                Runtime.OwnerLaneCell.set impl.session.state { ss2 with active := none }
          | none => pure ()
          pure (.ok false)
        else
          Runtime.OwnerLaneCell.set impl.session.state { ss with closed := true, active := none }
          pure (.ok true)

def close (h : StreamHandle) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error Unit) := do
  let impl := StreamHandle.toImpl h
  match ← closeGateP impl with
  | .error e => pure (.error e)
  | .ok dirty =>
      if dirty then
        let _ ← closeSourceBestEffort impl
        LeanIn.Runtime.Pinned.awaitTask (PinnedClient.closeOwned impl.client)
      else pure (.ok ())

end StreamHandle

namespace PinnedClient

/-- **Open a pinned client session.** Owner-only through the client's own owner check. The returned session owns
the supplied client handle and its owner-lane one-active-stream lifecycle; a fresh `SessionState` starts open with
no active stream and id zero. The session state cell is created and published for cross-thread handle
finalization before the opaque session value is returned.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def openSession (pc : PinnedClient) :
    LeanIn.Runtime.Pinned (Except LeanIn.Net.Error ClientSession) :=
  ownerGateP pc "PinnedClient.openSession" do
    let state ← Runtime.OwnerLaneCell.new ({} : SessionState)
    let _ ← Runtime.OwnerLaneCell.markOnPublish state
    pure (.ok (ClientSession.ofImpl ⟨pc, state⟩))

end PinnedClient

/-! ## The TCP capabilities

`Tcp` itself is a transport with all three roles: a `ConnectedStream` over its `Client`, a `Connector` that
reaches an address, and a `Listener` over the runtime listener. The roles are separate values, so a consumer that
only needs one names only that one. Both the connector and the listener hand back the same `Client` handle, and
that handle is used through `Tcp.connectedStream` on the `LeanIn.Net.Error` channel. -/

/-- **The connector capability.** `connect` is the established `Tcp.connect` with its default timeout, so the
reached handle is the same `Client` the stream dictionary serves. -/
def connector : Connector IO.Error Client where
  connect := fun addr => connect addr

/-- **The listener capability** over `Runtime.Listener` with the runtime's defaults (backlog 1024, no
dual-stack). Each accept gets its own `Runtime.Hooks`, accepts the runtime connection, and wraps it in the
`Client` that `Tcp.connectedStream` serves on the `LeanIn.Net.Error` channel, with that same hooks value and its
live clock. -/
def listener : Listener IO.Error Runtime.Listener Client where
  bind := fun addr => Task.EAsync.ofAsync (Task.Async.ofIO (Runtime.Listener.bind addr))
  sockName := fun l => Task.EAsync.ofAsync (Task.Async.ofIO (Runtime.Listener.sockName l))
  accept := fun l => do
    let hooks ← Task.EAsync.ofAsync (Task.Async.ofIO Runtime.Hooks.new)
    let conn ← Runtime.Listener.accept l hooks
    makeClient hooks (Runtime.Clock.live hooks) conn
  close := fun l => Task.EAsync.ofAsync (Task.Async.ofIO (Runtime.Listener.close l))

end LeanIn.Net.Tcp

end

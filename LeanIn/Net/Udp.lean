module

public import LeanIn.Runtime.Io
public import LeanIn.Task.Error
public import LeanIn.Net.Error

public section
/-!
# UDP datagram sockets

This is the shared datagram core: a runtime-allocated `Client` bound to one endpoint, `sendTo` to a target
endpoint, and `recvFrom maxSize` reading at most one datagram bounded by the caller's `maxSize`. The
completion reports the payload's first `maxSize` bytes, the sender's source address, the sender's actual
datagram size and whether the datagram exceeded `maxSize`; bytes are never dropped silently.

Datagram semantics are the kernel's: there is no reliability, ordering or deduplication promise here. An
armed receive is settled by `close` as `none`, and `none` is also the accepted socket's terminal answer when
its owning loop is gone; after a closed handle has been closed, every operation fails loudly with an error
naming the operation and the closed state. One receive is admitted at a time; a concurrent receive is refused
with a busy error.

A `Client` is an opaque wrapper: its representation is private, so a caller cannot forge a handle or read the
shim identity and lifecycle state it carries.
-/

namespace LeanIn.Net.Udp

/-- The failing-async idiom the transport modules share: `IO.Error` rides in the value. -/
abbrev Async (α : Type) := Task.EAsync IO.Error α

/-- One received datagram: the payload bounded by the requested `maxSize`, the sender's source endpoint, the
sender's actual datagram size, and whether the datagram exceeded `maxSize`. -/
structure RecvFrom where
  payload : ByteArray
  source : Std.Net.SocketAddress
  datagramSize : Nat
  truncated : Bool

/-- Mutable lifecycle state behind one client: whether `close` has started, and whether a receive is admitted. -/
private structure ClientState where
  closed : Bool := false
  recvBusy : Bool := false

private structure ClientImpl where
  /-- The runtime datagram endpoint (shim identity, owning loop and bound address). -/
  sock : Runtime.Io.UdpSocket
  /-- The handle's lifecycle state, shared by copies of the same client. -/
  state : Std.Mutex ClientState

namespace Client

/-- The operations behind a client, kept in a private spec so the public handle has no eliminator: a caller
can hold it and hand it back to the operations below but cannot reach the shim identity or lifecycle state. -/
private structure Spec where
  ty : Type
  ofImpl : ClientImpl → ty
  toImpl : ty → ClientImpl

private def specImpl : Spec where
  ty := ClientImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Client

/-- **A bound UDP datagram client.** The representation is private, so a caller can neither construct one nor
pattern-match it; `open` creates one and the operations below are its surface. -/
def Client : Type := (Client.spec).ty

private def Client.ofImpl (c : ClientImpl) : Client := (Client.spec).ofImpl c
private def Client.toImpl (c : Client) : ClientImpl := (Client.spec).toImpl c

/-- The loud refusal of an operation on a closed handle: it names the operation and the closed state. -/
private def closedError (op : String) : IO.Error :=
  .userError s!"Udp.Client: {op}: the socket is closed"

/-- The typed refusal of a second concurrent receive. -/
private def busyError : IO.Error :=
  .userError "Udp.Client: a receive is already in progress"

/-- Whether a runtime failure is the owning loop's terminal state rather than a failed operation: the loop was
released, stopped, or aborted the parked operation. `recvFrom` reports that terminal state as `none`. -/
private def udpTerminal (e : IO.Error) : Bool :=
  Runtime.Io.isLoopGone e || Runtime.Io.isStoppedLoop e ||
    match e with
    | .userError m =>
        m == "Io: the loop aborted an operation that was parked"
    | _ => false

/-- Run an operation only while the handle is open, refusing with the operation's closed voice otherwise. -/
private def guardOpen {α : Type} (impl : ClientImpl) (op : String) (run : Unit → Async α) : Async α :=
  ⟨fun k ctx => do
    let closed ← impl.state.atomically do pure (← get).closed
    if closed then k (.error (closedError op)) ctx
    else (run ()).step k ctx⟩

/-- **Open a UDP datagram client** bound to `addr`. The runtime allocates the handle; a failed bind is an
`IO.Error` naming the native cause.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def «open» (addr : Std.Net.SocketAddress) : Async Client := do
  let sock ← Runtime.Io.udpBind addr
  let state ← monadLift (Std.Mutex.new ({} : ClientState) : IO (Std.Mutex ClientState))
  return Client.ofImpl { sock := sock, state := state }

/-- **Send one datagram** to `target`. Datagram delivery is the kernel's: this completes when the native send
reports its status and promises no reliability or ordering.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Client.sendTo (s : Client) (payload : ByteArray) (target : Std.Net.SocketAddress) : Async Unit :=
  let impl := Client.toImpl s
  guardOpen impl "sendTo" fun _ => Runtime.Io.UdpSocket.sendTo impl.sock payload target

/-- **Receive one datagram**, bounded by `maxSize`. `none` is reserved for the open socket's terminal state:
an in-flight receive settled by `close`, or the owning loop gone. A second concurrent receive is refused with a
busy error; a closed handle is refused loudly.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Client.recvFrom (s : Client) (maxSize : Nat) : Async (Option RecvFrom) :=
  let impl := Client.toImpl s
  ⟨fun k ctx => do
    let admission : Except IO.Error Unit ← impl.state.atomically do
      let st ← get
      if st.closed then return (Except.error (closedError "recvFrom"))
      if st.recvBusy then return (Except.error busyError)
      set { st with recvBusy := true }
      return (Except.ok ())
    match admission with
    | .error e => k (.error e) ctx
    | .ok () =>
        (Runtime.Io.UdpSocket.recvFrom impl.sock maxSize).step
          (fun r ctx' => do
            impl.state.atomically do
              let st ← get
              set { st with recvBusy := false }
            let out ← match r with
              | .ok none => pure (.ok (none : Option RecvFrom))
              | .ok (some d) =>
                  pure (.ok (some { payload := d.payload, source := d.source,
                                    datagramSize := d.datagramSize, truncated := d.truncated }))
              | .error e =>
                  if udpTerminal e then pure (.ok (none : Option RecvFrom))
                  else pure (.error e)
            k out ctx') ctx⟩

/-- **Close the client**, awaiting the native close acknowledgement. An outstanding receive is settled as
`none`; a client that is already closed returns without a second close.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Client.close (s : Client) : Async Unit :=
  let impl := Client.toImpl s
  ⟨fun k ctx => do
    let wasClosed ← impl.state.atomically do
      let st ← get
      if st.closed then return true
      set { st with closed := true }
      return false
    if wasClosed then k (.ok ()) ctx
    else
      (Runtime.Io.UdpSocket.close impl.sock).step
        (fun r ctx' => k (match r with
          | .ok () => .ok ()
          | .error e => if udpTerminal e then .ok () else .error e) ctx') ctx⟩

/-- Read the endpoint this client is bound to. A closed handle fails loudly with the operation's closed voice;
the observation changes no socket state.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Client.localAddr (s : Client) : IO Std.Net.SocketAddress := do
  let impl := Client.toImpl s
  let closed ← impl.state.atomically do pure (← get).closed
  if closed then throw (closedError "localAddr")
  else pure (Runtime.Io.UdpSocket.localAddr impl.sock)

/-! ## The owner-pinned datagram client

`PinnedClient` is the datagram handle pinned to one executor worker lane: `open` captures the step's owner-stop
capability and its normalized worker index, every operation's gate compares the firing lane through
`Ctx.matchesCurrentOwnerStop` (with the captured capability as the no-identity fallback operand), and an
off-owner step is refused with the operation's owner-refusal sentence before any native submission. Completions
are delivered on the owner's pinned lane through the runtime's registered owner route, regardless of which thread
submitted the operation. Datagram semantics remain the kernel's: no reliability, ordering or deduplication
promise is added. -/

namespace PinnedClient

/-- One caller waiting on the elected close, in the established owner-stop shape: a step carrying the
owner-stop capability parks on its one-shot registration and retains the capability, a step carrying only the
typed shared-admission route parks on that route, and the leader delivers the close result to each through the
route the step parked with. Both kinds keep the context they parked with, so the settlement is built from the
follower's own token rather than the leader's. -/
private structure CloseWaiter where
  stop : Option (Sched.Executor.OwnerStop Task.Item × Nat) := none
  admission : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none
  ctx : Task.Ctx
  run : Except LeanIn.Net.Error Unit → Task.Ctx → IO Unit

/-- The handle's lifecycle behind one lock: the close election and its waiting callers, the closed state and
the one admitted receive slot. -/
private structure State where
  closed : Bool := false
  closing : Bool := false
  recvBusy : Bool := false
  closeWaiters : List CloseWaiter := []

/-- The representation: the slice-1 runtime datagram handle, the owner-stop capability captured at open, the
owner worker index used in refusal sentences, and the locked lifecycle/one-slot receive state. -/
private structure Impl where
  sock : Runtime.Io.UdpSocket
  /-- The owner-stop capability of the lane `open` ran on: the full worker identity every operation's firing
  lane must name through `Ctx.matchesCurrentOwnerStop`, and the fallback operand for a context with no current
  identity. -/
  ownerStop : Sched.Executor.OwnerStop Task.Item
  /-- The normalized worker index of that lane, reported in the per-operation owner-refusal sentence. -/
  ownerWorker : Nat
  state : Std.Mutex State

/-- The operations behind a pinned client, kept in a private spec so the public type has no public eliminator:
no `casesOn` can reach the socket, the owner capability or the lifecycle behind one. -/
private structure Spec where
  ty : Type
  ofImpl : Impl → ty
  toImpl : ty → Impl

private def specImpl : Spec where
  ty := Impl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end PinnedClient

/-- **A bound UDP datagram client pinned to the owner lane that opened it.** A token rather than a record: its
representation is the private spec above, so a caller can hold one and hand it back to this file's operations
but cannot construct one, read its socket or lifecycle, or pattern-match it. -/
def PinnedClient : Type := (PinnedClient.spec).ty

namespace PinnedClient

private def ofImpl (i : Impl) : PinnedClient := (PinnedClient.spec).ofImpl i
private def toImpl (pc : PinnedClient) : Impl := (PinnedClient.spec).toImpl pc

/-- The refusal `Udp.PinnedClient.open` reports when the calling step carries no owner-stop capability. -/
def pinnedClientOpenNoOwnerMessage : String :=
  "Udp.PinnedClient.open: the calling step carried no owner-stop capability (Ctx.ownerStop); open requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop"

/-- The refusal `Udp.PinnedClient.open` reports when the step does not fire on the lane its owner-stop
capability names. -/
def pinnedClientOpenWrongLaneMessage : String :=
  "Udp.PinnedClient.open: the step is not firing on its owner-stop capability's lane; run open on the lane whose Ctx.ownerStop the step carries"

/-- The refusal `Udp.PinnedClient.open` reports when the step carries no current firing identity. -/
def pinnedClientOpenNoIdentityMessage : String :=
  "Udp.PinnedClient.open: the step carries no current firing identity, so its owner lane cannot be checked; open the client from a runtime step on an executor lane"

/-- The per-operation owner-refusal sentence when the step fires on another worker (or executor) than the
client's owner worker. -/
def pinnedClientOwnerWrongWorkerMessage (op : String) (firing owner : Nat) : String :=
  s!"Udp.PinnedClient.{op}: the step is firing on worker {firing}, not the client's owner worker {owner} (or it is on another executor); run the operation on the client's owner lane"

/-- The per-operation owner-refusal sentence when the step carries no current firing identity. -/
def pinnedClientOwnerNoIdentityMessage (op : String) : String :=
  s!"Udp.PinnedClient.{op}: the step carries no current firing identity, so the client's owner lane cannot be checked; run the operation on the client's owner lane"

/-- The transport channel's reading of a carrier failure: the runtime's "owning loop is gone" refusal is
`.closed`; every other carrier failure keeps its `.io` description. -/
private def ofCarrierIO (e : IO.Error) : LeanIn.Net.Error :=
  if Runtime.Io.isLoopGone e then .closed else .ofIO e

/-- The step's context rebased so a datagram operation's awaited completions are delivered on the owner's
pinned lane: the runtime's registered owner route for the firing identity's normalized worker index. A context
with no recorded owner route keeps its route (the same fallback freedom the owner gate gives a synthetic
context); production runtime contexts always carry the owner route table. -/
private def onOwnerLane {α : Type} (a : Task.EAsync IO.Error α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx =>
    match ctx.ownerWake, ctx.currentOwnerLane? with
    | some table, some (_, index) =>
        let admission := table index
        let push : Task.Item → BaseIO Unit := fun it => do
          let _ ← admission it
          pure ()
        a.step (fun r ctx' => do
          let restored : Task.Ctx :=
            { ctx' with resumeShared := ctx.resumeShared,
                        resumeSharedAdmission := ctx.resumeSharedAdmission }
          k r restored)
          { ctx with resumeShared := push, resumeSharedAdmission := some admission }
    | _, _ => a.step k ctx⟩

/-- Whether the step fires on the lane the captured capability names, with the captured capability as the
no-identity fallback operand. A token-bearing context with no current identity is foreign and is never
overridden by the fallback; the writable `Ctx.worker`/`workerKnown` pair is never read. -/
private def ownerHere? (impl : Impl) (ctx : Task.Ctx) : IO Bool := do
  match ← ctx.matchesCurrentOwnerStop impl.ownerStop with
  | some b => pure b
  | none =>
      if ctx.executorToken.isNone then
        match ctx.ownerStop with
        | some own => pure (Sched.Executor.OwnerStop.same own impl.ownerStop)
        | none     => pure false
      else pure false

/-- The per-operation owner-refusal sentence in the established shape, naming the firing worker and the owner
worker; a context with no current firing identity reports that instead. -/
private def ownerRefusalText (impl : Impl) (ctx : Task.Ctx) (op : String) : String :=
  match ctx.currentOwnerLane? with
  | some (_, firing) => pinnedClientOwnerWrongWorkerMessage op firing impl.ownerWorker
  | none => pinnedClientOwnerNoIdentityMessage op

/-- Refuse with the operation's owner-refusal sentence unless the step fires on the owner lane. -/
private def ownerRefusal (impl : Impl) (ctx : Task.Ctx) (op : String) :
    IO (Option LeanIn.Net.Error) := do
  if ← ownerHere? impl ctx then pure none
  else pure (some (.io (ownerRefusalText impl ctx op)))

/-- **Open a pinned datagram client** bound to `addr`. The step must carry an owner-stop capability and fire
on that capability's registered lane; the capability and normalized worker index are captured here, and the
bind's completion is delivered on the owner lane.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def «open» (addr : Std.Net.SocketAddress) : Task.EAsync LeanIn.Net.Error PinnedClient :=
  ⟨fun k ctx => do
    match ctx.ownerStop with
    | none =>
        k (.error (.io pinnedClientOpenNoOwnerMessage)) ctx
    | some cap =>
        match ← ctx.matchesCurrentOwnerStop cap, ctx.currentOwnerLane? with
        | some true, some (_, index) =>
            (onOwnerLane (Runtime.Io.udpBind addr)).step
              (fun r ctx' => do
                match r with
                | .error e => k (.error (ofCarrierIO e)) ctx'
                | .ok sock => do
                    let state ← Std.Mutex.new ({} : State)
                    k (.ok (ofImpl { sock := sock, ownerStop := cap, ownerWorker := index,
                                     state := state })) ctx')
              ctx
        | some false, _ =>
            k (.error (.io pinnedClientOpenWrongLaneMessage)) ctx
        | _, _ =>
            k (.error (.io pinnedClientOpenNoIdentityMessage)) ctx⟩

/-- **Send one datagram** to `target` on the owner lane. A foreign firing lane is refused with the exact
`Udp.PinnedClient.sendTo` owner-refusal sentence before any lifecycle check or native submission.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def sendTo (pc : PinnedClient) (payload : ByteArray) (target : Std.Net.SocketAddress) :
    Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    match ← ownerRefusal impl ctx "sendTo" with
    | some e => k (.error e) ctx
    | none =>
        let st ← impl.state.atomically do pure (← get)
        if st.closed then k (.error .closed) ctx
        else if st.closing then k (.error .busy) ctx
        else
          (onOwnerLane (Runtime.Io.UdpSocket.sendTo impl.sock payload target)).step
            (fun r ctx' => k (match r with
              | .ok () => .ok ()
              | .error e => .error (ofCarrierIO e)) ctx') ctx⟩

/-- **Receive one datagram**, bounded by `maxSize`, on the owner lane. One receive is admitted at a time; a
foreign firing lane is refused with the exact `Udp.PinnedClient.recvFrom` owner-refusal sentence before any
lifecycle or native work. `none` is the terminal answer of an armed receive settled by close or a gone loop.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvFrom (pc : PinnedClient) (maxSize : Nat) :
    Task.EAsync LeanIn.Net.Error (Option RecvFrom) :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    match ← ownerRefusal impl ctx "recvFrom" with
    | some e => k (.error e) ctx
    | none =>
        let admission : Except LeanIn.Net.Error Unit ← impl.state.atomically do
          let st ← get
          if st.closed then return .error .closed
          else if st.closing then return .error .busy
          else if st.recvBusy then return .error .busy
          else
            set { st with recvBusy := true }
            return .ok ()
        match admission with
        | .error e => k (.error e) ctx
        | .ok () =>
            (onOwnerLane (Runtime.Io.UdpSocket.recvFrom impl.sock maxSize)).step
              (fun r ctx' => do
                impl.state.atomically do
                  let st ← get
                  set { st with recvBusy := false }
                let out : Except LeanIn.Net.Error (Option RecvFrom) :=
                  match r with
                  | .ok none => .ok none
                  | .ok (some d) =>
                      .ok (some { payload := d.payload, source := d.source,
                                  datagramSize := d.datagramSize, truncated := d.truncated })
                  | .error e =>
                      if udpTerminal e then .ok none
                      else .error (ofCarrierIO e)
                k out ctx') ctx⟩

/-- The role one close call took: nothing left to do, joining the elected attempt, leading it, refused by a
registration closed to new settlements, or unroutable because the step carries neither settlement route. -/
private inductive CloseRole where
  | done
  | follower
  | refused
  | unroutable
  | leader

/-- The refusal a joining close reports when its step carries neither the owner-stop capability nor the typed
shared-admission route, so no parked result could observe the executor's stop refusal. -/
private def unroutableCloseError : LeanIn.Net.Error :=
  .io "Udp.PinnedClient.close: the joining step carries neither an owner-stop registration nor a typed \
    shared-admission route, so the close result cannot observe the executor's refusal"

/-- **Close the client** on the owner lane. The first call leads the native close; later calls while it is in
flight join its result through the owner-stop registration or typed shared-admission route they carry, and a
call on a released handle is a no-op. A failed attempt leaves the handle unreleased so a later call leads a fresh
attempt rather than reporting success for a socket that is still open. An armed receive is settled as `none` by
the native close.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def close (pc : PinnedClient) : Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let impl := toImpl pc
    match ← ownerRefusal impl ctx "close" with
    | some e => k (.error e) ctx
    | none =>
        let closedItem : Task.Item := Task.Item.ofDeferred ctx fun ctx' => k (.error .closed) ctx'
        let role ← impl.state.atomically do
          let s ← get
          if s.closed then return CloseRole.done
          else if s.closing then
            match ctx.ownerStop with
            | some cap =>
                match ← Sched.Executor.OwnerStop.register cap closedItem with
                | some id =>
                    set { s with closeWaiters :=
                      { stop := some (cap, id), ctx := ctx, run := k } :: s.closeWaiters }
                    return CloseRole.follower
                | none => return CloseRole.refused
            | none =>
                match ctx.resumeSharedAdmission with
                | some admission =>
                    set { s with closeWaiters :=
                      { admission := some admission, ctx := ctx, run := k } :: s.closeWaiters }
                    return CloseRole.follower
                | none => return CloseRole.unroutable
          else
            set { s with closing := true }
            return CloseRole.leader
        match role with
        | .done => k (.ok ()) ctx
        | .refused => k (.error .closed) ctx
        | .unroutable => k (.error unroutableCloseError) ctx
        | .follower => pure ()
        | .leader =>
            (onOwnerLane (Runtime.Io.UdpSocket.close impl.sock)).step
              (fun r ctx2 => do
                let result : Except LeanIn.Net.Error Unit :=
                  match r with
                  | .ok () => .ok ()
                  | .error e => if udpTerminal e then .ok () else .error (ofCarrierIO e)
                let waiters ← impl.state.atomically do
                  let s ← get
                  let closed := match result with
                    | .ok () => true
                    | .error _ => s.closed
                  let ws := s.closeWaiters
                  set { s with closing := false, closed := closed, closeWaiters := [] }
                  return ws
                for w in waiters do
                  let item : Task.Item := Task.Item.ofDeferred w.ctx fun ctx' => w.run result ctx'
                  match w.stop with
                  | some (cap, stopId) =>
                      match ← ctx2.matchesCurrentOwnerStop cap with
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
                      match w.admission with
                      | some typed =>
                          match ← typed item with
                          | .accepted => pure ()
                          | .refused =>
                              let fallback : Task.Item :=
                                Task.Item.ofDeferred w.ctx fun ctx' => w.run (.error .closed) ctx'
                              match w.ctx.currentOwnerLane? with
                              | some (_, lane) => fallback.fireWith lane
                              | none =>
                                  unless ← fallback.cancelled do
                                    w.run (.error .closed) w.ctx
                      | none => w.run (.error unroutableCloseError) w.ctx
                k result ctx2) ctx⟩

/-- Read the endpoint this client is bound to. A closed handle fails loudly with the operation's closed voice;
the observation changes no socket state.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def localAddr (pc : PinnedClient) : IO Std.Net.SocketAddress := do
  let impl := toImpl pc
  let closed ← impl.state.atomically do pure (← get).closed
  if closed then throw (IO.userError "Udp.PinnedClient: localAddr: the socket is closed")
  else pure (Runtime.Io.UdpSocket.localAddr impl.sock)

end PinnedClient

end LeanIn.Net.Udp

end

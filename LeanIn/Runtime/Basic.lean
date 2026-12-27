module

public import Std
public import LeanIn.Task.Send
public import LeanIn.Runtime.Io
import LeanIn.Runtime.AtomicUInt64
import LeanIn.Runtime.Driver
import LeanIn.Sched.LaneProvenance


public section
/-!
# The runtime: P carriers, and the driver on the calling thread

`interface.md` §3's `blockOn` and §4's task layer wired to `Sched.Executor`: the executor holds `Item`s, and
this file is what decides *where* they run.

**A loop per carrier.** `Runtime.startCarriers e p` runs the runtime's carrier shift on `p` dedicated threads.
Each carrier gets a shim loop context of its own, adopts it as its owner, drives it whenever its executor queue
is empty (a bounded poll, then a recheck for work before parking), and frees it on the way out. The driver
(`run`/`runWith`/`blockOn`) runs worker `0`'s executor loop **on the calling thread**, through the same
executor operations. `run` gives that driver a loop context of its own — a single-carrier run is worker `0`
driving the caller's loop — unless a default-context loop is already bound for a listener, where the existing
default driver is kept: that loop persists, so a client created through it remains usable across later calls,
while only the fresh, call-owned loop dies with the call. `runFresh` selects the fresh-loop branch even then, so
a caller can ask for its own loop while a listener stays on the default context. `withCarrierLoop` creates a
loop whose lifetime spans its continuation, and `runOn` drives it, so a handle created in one call stays usable
in the next.

**Routes.** A computation's re-enqueue route is never captured at a spawn site: the *worker that fires a step*
supplies it. `fired` builds a root's `Ctx` with that worker's own route as the local one, the runtime's route
*table* beside it, and the executor's foreign-safe owner-wake table, which a sync waiter records as its target,
so a step's re-enqueue takes the route of the worker that fires it — `docs/interface.md` §3's
rule ("a chain stays on the core its parent ran on") stated at P carriers — and a continuation another worker
delivers (`Task.Item.ofDeferred`) reads the table at the index it is fired with rather than holding a route that
was resolved before it ran. The root of a chain is normally submitted to the **shared list**
(`Executor.pushInject`), because no worker owns it, and the owner-wake table does not narrow that route: a
delivery made from a thread that owns no queue still takes the inject. `runFresh` — and `run` through its fresh
branch — is the exception: it fires the root itself on the calling thread under worker `0`'s index. That loop is
the caller's own, and a client connected in the root records the loop of the thread the root runs on, so the
root runs on the thread that owns and drives that loop. That root also gets worker `0`'s pinned lane as its
shared-route verb, so a delivery made from another thread wakes the calling driver instead of landing on the
list any carrier could take from. Worker `0` belongs to the calling driver on this route, so a carrier must not
be started for it; carriers started at nonzero indices may still resume continuations, and the client
submissions a continuation makes stay on the connection's recorded loop.

**What crosses a carrier boundary.** Every push into a carrier's queue goes through `Task.Send.lean`'s marker
(`Executor.pushInject`/`spawnLocal`/`submitLocal`, all of which take a `Sendable`), so the values that cross
are the ones this library built. `Handle` is the capability an off-carrier thread gets; a spawn through it
goes to the shared list, which is what a thread that is not a carrier can reach.

No worker threads beyond `startCarriers`, no pool: an item is taken and run on the thread that took it, and
`Executor.takeFor` parks that thread when there is nothing to take — which is exactly why a completion
arriving from another thread may only *enqueue*.
-/

namespace LeanIn.Runtime

/-- Threads currently inside `launchCarrier`'s teardown binding and `shutdownAndFree`. Carried in an `Option`
cell because `AtomicUInt64` has no `Inhabited` instance for an `initialize`-bound constant. -/
private initialize carrierTeardownDepthCell : IO.Ref (Option LeanIn.Runtime.AtomicUInt64) ← do
  let cell ← LeanIn.Runtime.AtomicUInt64.new 0
  IO.mkRef (some cell)

/-- The teardown-depth cell, or `none` if module initialization did not fill it. -/
private def carrierTeardownDepth? : BaseIO (Option LeanIn.Runtime.AtomicUInt64) :=
  carrierTeardownDepthCell.get

/-- **Whether any carrier-loop teardown is in progress.** Reads the process-wide teardown-depth cell: `true`
while any thread is inside a `CarrierLoop.shutdownAndFree` reached through `launchCarrier`, `runFresh` or
`withCarrierLoop`, and `false` only when every such teardown has returned. The depth is shared across threads,
so a carrier thread can observe `true` while another thread is inside teardown. A delivery drained by that
teardown uses this to avoid an owner-only lane push onto a lane whose drain has already ended; routing
conservatively while any teardown is active matches `sharedPush`, and an uninitialised depth cell answers
`true` for the same reason.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def inCarrierTeardown : BaseIO Bool := do
  match ← carrierTeardownDepth? with
  | some depth => pure ((← LeanIn.Runtime.AtomicUInt64.loadAcquire depth) != 0)
  | none => pure true

/-- Run one loop teardown under the process-wide teardown-depth counter: every delivery observes
`inCarrierTeardown` as `true` until this teardown returns, and any other thread concurrently inside a loop
teardown also keeps it `true`. -/
private def withCarrierTeardown (what : String) (act : IO α) : IO α := do
  let some depth ← carrierTeardownDepth?
    | throw (IO.userError s!"{what}: the carrier teardown-depth cell was not initialised")
  let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed depth 1
  try
    act
  finally
    let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed depth (UInt64.ofNat 18446744073709551615)

/-- The runtime's executor: it holds task steps. -/
abbrev Executor (cap : Nat) := Sched.Executor Task.Item cap

/-- **Where a spawn asks the executor to place the task's first step.** `.high` is the owner-local one-slot LIFO
buffer, served before the ring while the tick's allowance lasts; `.normal` is the FIFO ring. It is a placement
request and promises nothing about *when* the task runs. -/
inductive Priority where
  | high
  | normal

/-- **The runtime's complete owner wake: the default context's wheel wake and every registered carrier loop.** A
parked owner sits in one of two places, and the executor holds no handle to either: a carrier loop the shim
registered, which `Io.wakeCarrierLoops` reaches, or the default context a `blockOnIo` driver owns, which that
registry does not contain and whose park only the wheel wake ends. Kept as the process-wide compatibility wake
and the `Executor.setCarrierWake` fallback; the runtime-driven loop entries register a per-worker raw native
wheel wake through `Executor.setWorkerWake` and wake only the target lane.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def wakeOwnerLoops : BaseIO Unit := Driver.wakeOwnerLoops

/-- **The shared route as a push function**: the inject, whose push unparks a parked waiter. A thread that is not
a carrier reaches the composition through this for off-carrier deliveries that intentionally use the Unit
shared route; producers whose public result must distinguish refusal use a typed route instead. The shared route
needs no wake flag of its own. It is the `Ctx.resumeShared` of every root the shared entries fire; `runFresh`
gives its root the worker-`0` lane push (`callerRootPush`) instead, because the driver that must be woken is its
own.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def sharedPush (e : Executor cap) : Task.Item → BaseIO Unit :=
  fun it => do
    -- This route is `BaseIO`, which has no exception channel, so the raw admission is consumed here rather than
    -- reported: a live push gets the wakes below, and a refusal appended nothing, so no delivery exists for a
    -- wake to release. The same refusal is propagated on the producer channels beside this route:
    -- `Executor.pushInjectIO` (IO) and the context's typed `resumeSharedAdmission`; neither turns this route's
    -- consumed value into a success claim.
    match ← Sched.Executor.tryPushInjectRaw e (Task.Item.sendable it).val with
    | .accepted =>
        -- A delivery from a thread outside this executor's lanes — a stock-task completion, a `Handle.spawn`,
        -- an off-carrier resolution, the default pump — must also end an owner park reached through this
        -- executor's lanes, because a single-carrier driver parks on its loop, not on the executor's condvar,
        -- and its installed per-worker wake reaches that park. Every installed worker wake on this executor runs
        -- once (or the installed `carrierWake` fallback once when no worker wake is installed); loops of other
        -- executors are not woken. The shim sends a native wheel wake whenever the loop and its wake handle are
        -- live, not only when the loop is parked, so a busy driver's own pushes may also be woken. A delivery
        -- from a thread bound to a lane of this executor needs no wake while that lane is still driven:
        -- `carrierShift`'s `LaneProvenance.withLane` wraps the whole driver loop, which continues taking and
        -- checks the shared list before it can park or enter its native poll, reaching the accepted item
        -- eventually even though `takeFor` serves its pinned and ordinary queues before the shared list. After
        -- the shift ends, however, `launchCarrier` rebinds the same lane around `lp.shutdownAndFree`; no next
        -- take on that lane is guaranteed, and teardown invokes outstanding raw callbacks whose non-pinned route
        -- can come back here. Any active teardown therefore forces the lane wake, while only an on-lane push
        -- outside teardown may skip it.
        let onLane ← LeanIn.Sched.LaneProvenance.isInstance (Sched.Executor.ownerInstanceId e)
        let teardownDepth ← match ← carrierTeardownDepth? with
          | some depth => LeanIn.Runtime.AtomicUInt64.loadAcquire depth
          | none => pure (1 : UInt64)
        unless onLane && teardownDepth == 0 do
          Sched.Executor.wakeOwnerLanes e
    | .refused =>
        -- Consumed, not discarded through a Unit producer: the item was refused, so it is not on the shared
        -- list and the wakes have nothing to release.
        pure ()

/-- **Owner-origin-aware pinned-lane push for runtime owner-wake tables.** On the calling thread that is
already the registered driver for `worker` of `e` (the runtime's lane registration), the item takes the owner
append (`Executor.pushPinnedOwnerRaw`), which is admitted even after `Executor.stop` publishes `stopping` so
the owner lane's own stop-drain chain is served before its drain ends. Any other caller uses the
admission-reporting foreign push (`Executor.tryPushPinnedRaw`), which sets the lane's readiness, wakes a parked
carrier and reports refusal instead of terminating the process as a foreign maker. Returns the admission.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def ownerLanePush (e : Executor cap) (worker : Nat) (it : Task.Item) :
    BaseIO Sched.Executor.PinnedAdmission := do
  let cap := Sched.Executor.ownerStop e (Sched.Executor.workerId e worker)
  match ← Sched.Executor.OwnerStop.firesOnRegisteredLane? cap with
  | some true =>
      Sched.Executor.pushPinnedOwnerRaw e worker (Task.Item.sendable it).val
      pure .accepted
  | _ => Sched.Executor.tryPushPinnedRaw e worker (Task.Item.sendable it).val

/-- **The current-firing identity lookup for one executor**, supplied to `Task.Ctx.at` and used by manual
fixtures: index `i` resolves to the stable worker identity `Executor.workerId` mints, so a firing context names
its lane without reading a writable `worker` field. It is identity data, not a capability: no register/commit
crosses this boundary, and a capability-less context keeps `ctx.ownerStop = none`. -/
def ownerIdentities (e : Executor cap) : Nat → Option Sched.Executor.WorkerId :=
  fun i => some (Sched.Executor.workerId e i)

/-- **`fired` with the root `Ctx`'s shared-route verb supplied by the entry.** The verb is what a delivery made
from a thread that is not the owning carrier uses — an ordinary connection's awaited completion among them — so
an entry that owns its loop supplies a push that wakes *its* driver. `fired` passes `sharedPush e`, which keeps
every other entry's behavior as it was; `runFresh` passes `callerRootPush e`. -/
private def firedWithShared (cancel : Task.Cancel) (e : Executor cap) (a : Task.Async α)
    (done : α → Task.Ctx → IO Unit) (shared : Task.Item → BaseIO Unit)
    (sharedAdmission : Option (Task.Item → BaseIO Sched.Executor.PinnedAdmission) := none)
    (i : Nat) : IO Unit := do
  match cancel.lifecycle? with
  | some lc => lc.noteFirstFire
  | none => pure ()
  a.step done (Task.Ctx.at cancel (fun n it => (e.route n).enqueue it) shared
    (fun n it => ownerLanePush e n it)
    (Sched.Executor.ownerToken e) {} i sharedAdmission
    -- The owner's lane, named by this step's own identity. While the close is still open the completion is
    -- registered with the owner-keyed close hook and answers `accepted`; the stop section places it on that lane,
    -- where the owner's take or final drain serves it. Once the close is published there is no owner lane left,
    -- so the route answers `refused`: nothing is written to a lane a drain has already passed, and the refusal
    -- reaches the producer.
    (some (Sched.Executor.ownerStop e (Sched.Executor.workerId e i)))
    -- The current-firing identity lookup, independent of the optional settlement capability above: it is
    -- identities only, so no register/commit crosses this boundary. `Ctx.at` derives `currentOwnerStop` for the
    -- index the item is fired with, and `Ctx.rebind` rederives it at the index the deferred item actually fires
    -- on. The lookup is built from the executor's minted token and firing index via `Executor.workerId` — never
    -- from a context's writable `worker` field.
    (ownerIdentities e) (e.taskLifecycle?))

/-- **The fire entry for an `ofIndexed` root**: run computation `a` on the worker whose index is `i`, with that
worker's own route and the runtime's route *table* on the `Ctx`.

The local route is the *firing* worker's (`Executor.route e i`), so a child a step spawns follows the worker
that ran the parent — `docs/interface.md` §3's rule at P carriers — and the table is that same route for every
worker, which is what lets a continuation another worker delivers read *its* route at the index it is fired with
(`Task.Item.ofDeferred`). The owner-wake table beside it is the runtime's **owner-origin-aware** pinned-lane
push (`ownerLanePush`) for each worker: the registered driver takes the owner append, admitted even after
`Executor.stop` publishes `stopping` so its own stop drain serves the chain, while any other caller takes the
admission-reporting foreign push; a waiter that records its owner (`Ctx.ownerWake?`, e.g. a `Channel` waiter)
takes that lane, so a step on another carrier can wake it before its retry dequeues. The shared route is the
inject, for the deliveries made from a thread that is not the owning carrier; it is a parameter at the private seam
(`firedWithShared`), and `fired` passes the inject while `runFresh` passes worker `0`'s lane push. The context
also names this executor's minted identity, so an owner check can tell this executor's worker `i` from the same
index of another executor. `done` is the computation's finish, and it takes the context of the step that
finished, so a completion delivers its awaiter on that worker's own queue.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def fired (cancel : Task.Cancel) (e : Executor cap) (a : Task.Async α) (done : α → Task.Ctx → IO Unit)
    (i : Nat) : IO Unit :=
  firedWithShared cancel e a done (sharedPush e)
    (some fun it => Sched.Executor.tryPushInjectRaw e (Task.Item.sendable it).val) i

/-- **The fresh entry's shared-route verb: worker `0`'s pinned lane, with the wakes that reach the calling
driver.** A root `Ctx`'s `resumeShared` is what an ordinary connection's awaited completion delivers through
(`ConnImpl.joinPush`), so giving `runFresh`'s root this verb keeps that continuation on the lane the calling
driver drains instead of on the shared list, which any carrier could take from. Worker `0` is the calling
driver's on this route, so a carrier must not be started for it: the lane has one consumer, and this thread is
the one that takes the completion. The push is the lane's **foreign** verb — the resolver may be the caller's
own loop or another thread — so it sets the lane's readiness bit and broadcasts, which releases a caller parked
in `Executor.waitForWork`. The accepted foreign push also takes its target lane's installed wake, so a driver
parked in the loop it owns is released too; an owner-lane push takes the fast path and issues no wake.

**A refused delivery is offered to the serving session that owns it, when this route carries one.** Worker `0`'s
lane closes with the stop, but the stop is a drain and the chain this verb delivers for was admitted before the
close: its completion is exactly what the drain is waiting on, so discarding it strands the serving program.
`session` is the owner-poll key a serving route opened before any body it launched could park; the refusal hands
the item to that session's sink instead, which stays open while the session is live and is fired by the owner
drain. Without a session — `runFresh`'s own loop, and any chain no serving route launched — a refusal has no
drain to hand the item to, and there is nothing for a wake to release. -/
private def callerRootPush (e : Executor cap) (session : Option Nat) : Task.Item → BaseIO Unit :=
  fun it => do
    match ← Sched.Executor.tryPushPinnedRaw e 0 (Task.Item.sendable it).val with
    | .accepted =>
        -- The accepted push ran its targeted wake on the foreign path; the owner fast path issues none, so no
        -- second wake is needed here.
        pure ()
    | .refused =>
        match session with
        | some key => Sched.Executor.offerOwnerItem e key (Task.Item.sendable it).val
        | none     => pure ()

/-- **Why a chosen-worker placement or target was refused.** A typed refusal rather than a fixed error message,
so a caller can branch on the cause and an accepted placement is never confused with a refused one.
-/
inductive WorkerPlacementRefusal where
  /-- The worker index lies outside the executor's lane range (`worker < e.workerCount` is required, with no
  modulo normalization), or a target worker/loop description supplied to a route is invalid. -/
  | invalidWorker
  /-- The named worker or loop belongs to another executor or another worker, or the caller/acceptor is foreign
  to the requested target. -/
  | foreignWorker
  /-- The executor is stopping or the target lane's pinned-cell admission has closed, so nothing was admitted
  and no body ran. -/
  | stoppedLane
deriving Inhabited, BEq, Repr

namespace Spawn

/-- **Spawn from the calling thread**: the placement `prio` asks for, on worker `0` — `.high` puts the step in
the LIFO slot and `.normal` in the ring — so the lane keeps the mechanism `SC16` asserts. A `.high` task is
served sooner, never promised to run.

The push is worker `0`'s own queue. It owes no wake only when the calling thread is worker `0`'s registered
driver or stand-in: the runtime's firing-lane registration (`LeanIn/Sched/LaneProvenance`) names this executor
instance and worker `0`'s normalized index. A push from any other thread is foreign to that queue; it
publishes worker `0`'s local-ready word and broadcasts, so a parked driver is woken and takes it. A spawn from
a thread that owns no queue can instead use `Handle.spawn`, which takes the shared route.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def spawn (e : Executor cap) (prio : Priority) (a : Task.Async α) : IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let cancel := Task.Cancel.withLifecycle cancel e.taskLifecycle?
  let it := Task.Item.ofIndexed (some cancel)
    (fired cancel e a (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resume v))
  match prio with
  | .high   => e.spawnLocal 0 (Task.Item.sendable it)
  | .normal => e.submitLocal 0 (Task.Item.sendable it)
  match e.taskLifecycle? with
  | some lc => lc.noteSpawn
  | none => pure ()
  return ⟨cell, cancel⟩

/-- The refusal `Runtime.Spawn.spawnCallerLane` reports when worker 0's pinned lane has closed admission before
the launch root can be enqueued. -/
def spawnCallerLaneClosedMessage : String :=
  "Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission, so the launch root was not enqueued; launch before the executor stops admitting work or use Runtime.serveShared, which opens an owner-poll session for drain deliveries"

/-- **Spawn a computation whose root belongs to the calling driver's lane.** The root is enqueued on worker
`0`'s pinned lane rather than the shared list, so no carrier takes it, and the root `Ctx`'s shared-route verb
is `callerRootPush`, so a delivery the chain makes from another thread wakes the driver draining that lane.
The completion is the generic `Join` settlement on `ctx.resumeShared` — the Unit push, carrying no admission
answer and no closed result. With a `session` a refusal during the drain still reaches the cell, through the
session's sink rather than a lane append (`callerRootPush`), so the delivery is not lost; with `none` a refused
shared push enqueues nothing and the waiter is left unsettled. Neither is a *closed* settlement, so this
handle's generic `Join` is not the stop-safe terminal a caller may await: `serveShared` awaits its own private
body slot instead, and no helper or API is added for direct handle awaits. A caller that needs a stop-safe
terminal must use an owner-settled route. The push is the
lane's foreign verb because the step that spawns may itself have resumed on another carrier; it is safe on
the owner's thread too. If worker `0`'s lane has closed admission the root push is refused, and that refusal
is thrown before a task handle is returned: nothing was enqueued, so the wakes have nothing to publish.

`session` is the serving route's owner-poll key, when the launch belongs to one. It is *not* an admission for
the root: the root push below is still refused loudly once worker `0`'s lane has closed, because a body that
has not started is new work. The key only tells the chain's own completion deliveries where to go when the lane
refuses them during the drain (`callerRootPush`); `none` leaves that refusal empty-handed, for `runFresh` and
for a chain no serving route launched.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def spawnCallerLaneOn (e : Executor cap) (session : Option Nat) (a : Task.Async α) :
    IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let cancel := Task.Cancel.withLifecycle cancel e.taskLifecycle?
  let it := Task.Item.ofIndexed (some cancel)
    (firedWithShared cancel e a (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resumeShared v)
      (callerRootPush e session)
      (some fun item => Sched.Executor.tryPushPinnedRaw e 0 (Task.Item.sendable item).val))
  match ← Sched.Executor.tryPushPinnedRaw e 0 (Task.Item.sendable it).val with
  | .accepted =>
      -- `tryPushPinnedRaw` already ran the target lane's wake on its accepted foreign path and issued none on
      -- its owner fast path.
      match e.taskLifecycle? with
      | some lc => lc.noteSpawn
      | none => pure ()
  | .refused =>
      throw (.userError spawnCallerLaneClosedMessage)
  return ⟨cell, cancel⟩

/-- **Spawn a computation whose root belongs to the calling driver's lane**, for a chain no serving session owns.
The `session = none` spelling of `spawnCallerLaneOn`; see that entry for what the key buys a serving route.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def spawnCallerLane (e : Executor cap) (a : Task.Async α) : IO (Task.Task α) :=
  spawnCallerLaneOn e none a

/-- **Spawn a computation whose root is placed on a chosen worker's home lane.** The worker is an exact index:
`worker < e.workerCount` is required, and an out-of-range worker returns `.error .invalidWorker` before a join
cell, cancel token or item is allocated, with no modulo normalization onto another worker's lane. On a valid
worker the root item is built like `Spawn.spawn` — its completion settles the returned handle through the
running context's local route — but is enqueued on that worker's existing pinned cell through
`Executor.tryPushHomeRaw` instead of worker `0`'s pool. The root context carries that worker's own local route
(`Executor.route e worker`), the shared route `Executor.pushHome e worker`, the typed shared admission
`Executor.tryPushHomeRaw e worker`, and its item action runs with the firing index the lane supplies. A
legitimate firing of the item taken from worker `worker`'s lane supplies `worker`, so the first step and the
continuations it schedules run on that worker; a mismatched or manual firing names its own index rather than
forging the chosen worker.

The push is the pinned lane's foreign verb, so it is safe from any thread and any lane; the explicit executor
and worker authorize the target, and no caller-lane check refuses it. Acceptance sets the target lane's
readiness, broadcasts when a waiter is parked, and runs only that worker's installed home wake, never
`wakeOwnerLoops`; the accepted item is consumed by that worker's owner lane or by the stop drain. A closed
admission returns `.error .stoppedLane` with nothing appended and no body run, and no handle is returned. A
valid worker whose carrier has not started yet still admits the root, but nothing consumes it until that
worker's owner lane is driven. The route opens no owner-poll session: a later delivery this root makes through
its home shared route is refused once admission closes.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def spawnOn (e : Executor cap) (worker : Nat) (a : Task.Async α) :
    IO (Except WorkerPlacementRefusal (Task.Task α)) := do
  if worker >= e.workerCount then
    return .error .invalidWorker
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let cancel := Task.Cancel.withLifecycle cancel e.taskLifecycle?
  let it := Task.Item.ofIndexed (some cancel)
    (fun i => firedWithShared cancel e a
      (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resume v)
      (fun item => Sched.Executor.pushHome e worker (Task.Item.sendable item).val)
      (some fun item => Sched.Executor.tryPushHomeRaw e worker (Task.Item.sendable item).val)
      i)
  match ← Sched.Executor.tryPushHomeRaw e worker (Task.Item.sendable it).val with
  | .accepted =>
      match e.taskLifecycle? with
      | some lc => lc.noteSpawn
      | none => pure ()
      return .ok ⟨cell, cancel⟩
  | .refused => return .error .stoppedLane

end Spawn

/-- **The counters a handle reports.**

`ready` and `parked` are the composition's two numbers as `Executor.observe` reads them: every worker's own
queue and pinned lane, the shared list, the owner-poll sink's pending items, and the parked count out of the
shared cell, read component by component under each component's own lock. The sink's scope is exact: it is one
per executor (not one per worker), and `ready` counts its pending items owed a firing, not its session-key
bookkeeping or its live-session set. A snapshot is a sequence of readings rather than one globally atomic view,
and its equality with a reachable `Model.Multi` state is D30's argued, unproved relation. `carriers` is
per carrier, index `i` for worker `i`, and `some` only for an executor built metered. -/
structure Metrics where
  /-- Work ready to be taken: every worker's own queue and pinned lane, the shared list, and the owner-poll
  sink's pending prompts. -/
  ready    : Nat
  /-- Waiters parked now: carriers and the calling-thread driver, each wait having recorded itself. -/
  parked   : Nat
  /-- Per-carrier counters, `some` only for a metered executor. -/
  carriers : Option (List Sched.CarrierCounters)
  /-- Aggregate task lifecycle counters, `some` only for a metered executor. -/
  lifecycle : Option Sched.TaskLifecycleCounters := none
deriving Repr

/-- **The capability handed to a thread that is not a carrier.**

It holds the executor and offers the runtime helpers an off-carrier caller is meant to use — `spawn`, `submit`,
`stop`, `metrics` and `workerCount`. That list is the intended surface, not a boundary the type enforces: `e` is
a public field, the structure command generates a public `casesOn`, and `handle` builds a handle from any
executor, so a caller can project the executor out and reach its operations through it. The private constructor
withholds only an anonymous `⟨e⟩` outside this module; it does not make the executor inaccessible.

The off-carrier soundness argument is scoped to the audited helpers, not to arbitrary executor access: every
shared cell those helpers reach is read and written inside that cell's own lock, so their critical sections are
serializable against a carrier's, and a spawn from a parked-against thread cannot be lost because the push's
unpark is issued inside the same lock the parking predicate is re-checked under. That is an argument, not a
theorem — it needs the serializability lemma `docs/primitive-theory.md` §4 states as unproved — and it says
nothing about operations a caller reaches directly through `e`. It is not a `Send` marker: it fixes one object
by audit and checks nothing a caller shares with a thread. -/
structure Handle (α : Type) (cap : Nat) where
  private mk ::
    /-- The executor the handle holds. The constructor is **private**, so an anonymous `⟨e⟩` cannot forge a
    `Handle` outside this module; `handle` is the public route that builds one, and this field is readable. -/
    e : Sched.Executor α cap

/-- **Build a handle around an executor.** This is the public constructor route; the constructor itself is
private. -/
def handle (e : Sched.Executor α cap) [Inhabited α] : Handle α cap := ⟨e⟩

/-- **Spawn from a thread that is not a carrier.** The handle must be one over a task executor — the runtime's
only executor, whose items are steps — because the child's first step is what it enqueues; the item it builds
carries the child's completion cell and the child's token, and its route is supplied by whichever carrier fires
it. The step goes to the **shared list**, the queue an off-carrier thread can reach. The typed IO adapter throws
the closed `IO.Error` on refusal before this function returns a handle; after acceptance, this executor's
installed lane wakes (or its carrier-wake fallback) are run so the root can run. `prio` is **ignored** on this
route: the signature binds it and the body never reads it, so a handle's spawn is placed like any other shared
push and no route consults `prio`.
`Runtime.Spawn.spawn` is the route that selects a lane from a `Priority`.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Handle.spawn (h : Handle Task.Item cap) (_prio : Priority) (a : Task.Async α) : IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let cancel := Task.Cancel.withLifecycle cancel h.e.taskLifecycle?
  let it := Task.Item.ofIndexed (some cancel)
    (fired cancel h.e a (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resume v))
  match ← Sched.Executor.tryPushInjectRaw h.e (Task.Item.sendable it).val with
  | .accepted =>
      match h.e.taskLifecycle? with
      | some lc => lc.noteSpawn
      | none => pure ()
      Sched.Executor.wakeOwnerLanes h.e
  | .refused =>
      throw Sched.Executor.closedSharedError
  return ⟨cell, cancel⟩

/- **One blocking submit's wait cell.** The outcome once the submitted computation's join cell settles, and
whether the caller's stop handle has asked for cancellation. Both fields are written and read under this cell's
own lock, which is the lock the waiting thread's predicate is re-checked under, so no wake can be lost. -/
private structure SubmitWait (α : Type) where
  value   : Option (Except IO.Error α)
  stopped : Bool

/- **Publish a settled computation to a blocked submit and wake it.** Runs with the join cell's lock released,
so it only takes the wait cell's lock. It does not throw: a continuation that raised here would escape
`Join.onReady` on the registering thread or on the carrier that fired it, and the blocked caller would never be
woken. -/
private def publishSubmitted {α : Type} (w : Std.Mutex (SubmitWait α)) (cv : Std.Condvar)
    (v : Except IO.Error α) : IO Unit :=
  w.atomically do
    let s ← get
    set { s with value := some v }
    cv.notifyAll

/- **Record a stop request and wake a blocked submit.** The same thread-safety and no-throw rule as
`publishSubmitted`. -/
private def stopSubmitted {α : Type} (w : Std.Mutex (SubmitWait α)) (cv : Std.Condvar) : IO Unit :=
  w.atomically do
    let s ← get
    set { s with stopped := true }
    cv.notifyAll

/- **Submit an error-carrying computation and await it on the calling thread.** The computation is built and
routed exactly as `Handle.spawn` builds one — its first step goes to the shared list, so a carrier takes it — and
this call blocks on a mutex/condition-variable cell of its own; the caller never drives the loop or the executor.

**Two waiters, one live token.** The wait registers one continuation on the child's join cell and one on
`stop`'s cell, both stamped with a fresh per-submit token that nothing sets, so `Item.fireWith` never skips a
delivery. A continuation runs synchronously on the registering thread when the cell is already settled, and later
on a carrier when it is not; each only takes the wait cell's lock, publishes and notifies, so both paths are safe
and every outcome wakes the blocked caller.

**Stopping is settling the stop handle through the task protocol.** The caller settles `stop` with
`Task.Task.cancel stop (Runtime.sharedPush h.e) ()` or `Runtime.Leaf.cancel`, the shared route being what queues the
stop delivery where a carrier takes it and wakes a parked loop; a bare `Task.Cancel.set` sets the flag but settles
no cell and therefore cannot wake this wait, so it is not the route. `stop` is per-submission: a waiter left on a
stop cell that never settles lives as long as that cell, because a `Join` cell exposes no per-waiter removal.

**Cancellation is the child's own protocol, and settlement is observed.** A stop observed before the computation
settles calls `Task.Task.cancel child (sharedPush h.e) cancelled`. `Task.cancelCore` sets the child's token and
claims its settlement; a winning claim finalizes the cell only once the pre-settlement phase is done and the
counted cleanup has reached terminal, a losing claim writes nothing, and the return promises neither outcome. The
wait therefore continues until the child cell's registered continuation observes the actual settlement. A clean
return then reports that cell's value: the cancellation value when the stop won, and the computation's own
outcome when the claim was lost to a completion. A failing return is reported only after that settlement as well,
in place of the value: such a failure means this call's claim won and the cancellation protocol surfaced a
pre-settlement or cleanup failure, so the caller learns the stop did not complete cleanly rather than receiving
the cancellation value as if it had. -/
private def submitAwait {cap : Nat} {α : Type} (h : Handle Task.Item cap) (stop : Task.Task Unit)
    (a : Task.EAsync IO.Error α) : IO (Except IO.Error α) := do
  let child ← h.spawn .normal a
  let w ← Std.Mutex.new (⟨none, false⟩ : SubmitWait α)
  let cv ← Std.Condvar.new
  -- The wait's own token, used by both waiter contexts. Nothing sets it, so a deferred delivery is never
  -- skipped. It is fresh per submit, but its context can outlive this call: the per-submission stop cell
  -- retains that waiter (and this token) until the cell settles, so an unsettled stop cell keeps it alive.
  let waiterToken ← Task.Cancel.new
  let push := sharedPush h.e
  let waiterCtx : Task.Ctx := Task.Ctx.unbound waiterToken push
  Task.Join.onReady child.cell waiterCtx
    (fun v _ => publishSubmitted w cv v)
  Task.Join.onReady stop.cell waiterCtx
    (fun _ _ => stopSubmitted w cv)
  let first ← w.atomicallyOnce cv
    (pred := do
      let s ← get
      return s.value.isSome || s.stopped)
    (k := do return (← get).value)
  match first with
  | some v => return v
  | none   =>
      let cancelled : Except IO.Error α :=
        .error (IO.userError "Runtime.Handle.submit: the submission was cancelled")
      let cancelFailure ←
        try
          Task.Task.cancel child push cancelled
          pure (none : Option IO.Error)
        catch e =>
          pure (some e)
      let settled ← w.atomicallyOnce cv
        (pred := do return (← get).value.isSome)
        (k := do return (← get).value)
      match settled with
      | some v =>
          -- The child cell has settled. A failed cancellation call means this submit's claim won and the
          -- cancellation protocol surfaced a pre-settlement or cleanup failure, so report that failure instead of
          -- the cancellation value the settlement carries. A clean return reports the settled value: the
          -- cancellation value when the stop won, the computation's own outcome when the claim was lost.
          match cancelFailure with
          | some e => throw e
          | none   => return v
      | none   =>
          throw (IO.userError
            "Runtime.Handle.submit: the child cell did not settle after cancellation")

/-- **Submit a computation through the handle and await its result, watching a per-submission stop handle.**

`submit h stop a` builds the computation's first step and routes it to the shared list exactly as `Handle.spawn`
does, then blocks the calling thread until the child's join cell settles; it does not return while work is merely
pending. The result is that cell's settled value, except that a cancellation call that throws is reported in its
place after settlement.

`stop` is one `Task.Task Unit` per submission, not a handle returned with pending work. The caller requests a
stop by settling that task through the task protocol — `Task.Task.cancel stop (Runtime.sharedPush h.e) ()`, or
`Runtime.Leaf.cancel` where the runtime's cancellation phase belongs — and the shared route is what carries the
delivery to a carrier. A bare `Task.Cancel.set` only marks the token, settles no cell and wakes nobody, so it
does not stop a submission.

A stop observed before the computation settles asks the child to cancel through the same protocol. `Task.cancel`
returning, or throwing, promises neither outcome: a losing claim writes nothing, and a winning claim finalizes
the cell only after the pre-settlement phase and counted cleanup reach terminal. `submit` therefore keeps
waiting for the child cell's actual settlement even when the cancellation call returns or throws first. After
settlement a clean cancellation call reports the settled value — the cancellation value when the stop won, the
computation's own outcome when the claim was lost — while a throwing call reports that failure in place of the
value, because it means this submission's claim won and the protocol surfaced a pre-settlement or cleanup
failure. A cancellation protocol that never reaches terminal settlement can leave `submit` waiting, and an
unsettled stop cell retains its registered waiter and token until it settles.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Handle.submit (h : Handle Task.Item cap) (stop : Task.Task Unit) (a : Task.EAsync IO.Error α) :
    IO (Except IO.Error α) :=
  submitAwait h stop a

/-- Stop the executor: `Executor.stop`, so a later iteration of a serving loop sees the flag.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
@[expose] def Handle.stop (h : Handle α cap) [Inhabited α] : IO Unit := h.e.stop

/-- The two counts and the per-carrier counters, read without mutating or notifying anything.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Handle.metrics (h : Handle α cap) [Inhabited α] : IO Metrics := do
  let (ready, parked) ← h.e.observe
  let carriers ← h.e.metrics
  let lifecycle ← h.e.lifecycleCounters
  return { ready, parked, carriers, lifecycle }

/-- The handle's own carrier count, for a client that reads the composition rather than the counters. -/
def Handle.workerCount (h : Handle α cap) [Inhabited α] : Nat := h.e.workerCount

/-- **One carrier's loop, as the carrier capability reports it.** The owner, poll count and signal-waiter
record are read from the same loop object the worker was recorded with, so a record cannot pair one carrier's
owner with another carrier's context. `pollCount` moves only when that loop's owner runs the native context
poll; `signalWaiter` is the last terminal resolution or refusal that loop recorded. -/
structure CarrierLoopObservation where
  /-- The executor worker index this loop belongs to. -/
  workerIndex  : Nat
  /-- The OS thread id of the carrier that adopted the loop, or `none` before adoption. -/
  ownerTid     : Option Nat
  /-- The shim's native context handle for this loop. -/
  nativeHandle : UInt64
  /-- Bounded native polls the owner has run on this context. -/
  pollCount    : Nat
  /-- The last terminal signal-waiter resolution or refusal this loop recorded, when it has one. -/
  signalWaiter : Option Io.SignalWaiterObservation
deriving Repr

/-- **The carriers, as a capability**: the executor they run on, the threads themselves, the thread ids they
recorded as they started, and the native loop context each carrier owns.

The fields are private and the constructor with them, so a caller can stop, join and read the carriers but
cannot reach the carrier-side operations on them. -/
structure Carriers (cap : Nat) where
  private mk ::
    e               : Executor cap
    private threads : Array (_root_.Task (Except IO.Error Unit))
    private ids     : Std.Mutex (List UInt64)
    /-- Each carrier's worker index and the loop it adopted, in worker order. Filled while
    `startCarriersFrom` runs — an entry is appended before that iteration's thread is launched — and published
    with the returned `Carriers` only after startup completes; it is read-only thereafter. The collection
    therefore needs no lock of its own, and any loop state a read needs is taken under that loop's own lock. -/
    private loops   : Array (Nat × Io.CarrierLoop)

/-- **Launch one carrier's thread.** The thread runs `onStart` on the worker index it was given as its very
first action, then records its id, adopts and registers the loop context started for it, and runs the runtime's
carrier shift. Running the hook first is what lets a caller name the thread, set thread-local storage, or
install a profiling hook from inside the thread it describes. A hook that throws ends this carrier before it
adopts the loop or enters the shift, so its loop is released while it is still unbound; its id is recorded on
that failure path too, so the carrier stays accountable. `onExit` runs on that same thread after the shift ends
and before `shutdownAndFree` releases the loop, so a raw exception that ended the shift still passes through it —
a start hook that threw never reaches the shift and therefore does not reach `onExit` either. A failing callback
is reported as the thread's failure in place of the shift's own. -/
private def launchCarrier (e : Executor cap) (worker : Nat) (onStart onExit : Nat → IO Unit)
    (lp : Io.CarrierLoop) (ids : Std.Mutex (List UInt64)) :
    IO (_root_.Task (Except IO.Error Unit)) :=
  IO.asTask (do
      -- Install this worker's targeted wake around the whole launch lifecycle, including teardown: teardown
      -- invokes outstanding raw callbacks whose non-pinned shared pushes may come back here while the shift
      -- has already restored its own slot. The previous slot is restored only after `shutdownAndFree` so no
      -- stale wake names a freed loop. `carrierShift` saves and restores this same value for its own loop.
      let wakeLane := (e.workerId worker).index
      let wakePrev ← e.setWorkerWake wakeLane (some (npUvCtxWheelWake lp.nativeHandle))
      try
        let recordTid : IO Unit := ids.atomically do set ((← get) ++ [← IO.getTID])
        try
          try
            onStart worker
          finally
            recordTid
          try
            lp.bindOwner
            lp.bootstrap
            Io.registerCarrierLoop lp
            -- The shift's own entry binds this thread to worker `i`: the launched thread is that lane.
            Driver.carrierShift e (fun idx it => it.fireWith idx) worker lp
          finally
            onExit worker
        finally
          let some depth ← carrierTeardownDepth?
            | throw (IO.userError "Runtime.launchCarrier: the carrier teardown-depth cell was not initialised")
          let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed depth 1
          try
            LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId wakeLane
              lp.shutdownAndFree
        finally
          try
            Sched.Executor.clearHomeWake e worker lp.nativeHandle
          finally
            let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed depth (UInt64.ofNat 18446744073709551615)
            pure ()
      finally
        let _ ← e.setWorkerWake wakeLane wakePrev
        e.noteCarrierExit) _root_.Task.Priority.dedicated

/-- Install `lp`'s owner wake for `worker` of `e`: one no-op item pushed through the executor's foreign pinned
lane. The push marks that lane ready and broadcasts to a carrier parked on the executor's condition variable,
which a wake of the loop's own native poll does not reach; a stopped executor refuses it and a wake has
nothing left to do. -/
private def installOwnerWake {cap : Nat} (e : Executor cap) (worker : Nat) (lp : Io.CarrierLoop) : IO Unit :=
  lp.installOwnerWake (do
    let item := LeanIn.Task.Item.ofAction (pure ())
    let _ ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable item).val
    pure ())

-- Internal carrier startup shared by the exit-hook and start-hook routes: validate the worker range, allocate one
-- unbound loop per carrier, and launch `p` dedicated threads that each run their start hook before adopting
-- their loop.
private def startCarriersOn (e : Executor cap) (first p : Nat) (onStart onExit : Nat → IO Unit) :
    IO (Carriers cap) := do
  if p > 0 && (first > e.workerCount || p > e.workerCount - first) then
    throw (IO.userError s!"Runtime.startCarriersFrom: carriers {first}..{first + p - 1} exceed the executor's {e.workerCount} workers")
  -- Each carrier installs its loop's raw native wheel wake as its worker's targeted wake in `launchCarrier` (and
  -- again in `carrierShift`), so a stop wakes every lane of this executor and an accepted foreign push or commit
  -- wakes its target lane without a process-wide registry. No executor-wide carrier wake is installed here.
  -- Reset the carrier-exit count before any carrier thread runs, so a pre-shift failure still publishes its
  -- exit after the reset.
  e.resetCarrierExit
  let tids ← Std.Mutex.new ([] : List UInt64)
  let mut ts : Array (_root_.Task (Except IO.Error Unit)) := #[]
  let mut loops : Array (Nat × Io.CarrierLoop) := #[]
  for i in List.range p do
    let worker := first + i
    let lp ← Io.CarrierLoop.newUnbound
    installOwnerWake e worker lp
    Sched.Executor.installHomeWake e worker lp.nativeHandle
      (do LeanIn.Runtime.wakeCarrierLoopIfRegistered lp)
    lp.installOwnerStopping (Sched.Executor.isStopping e)
    loops := loops.push (worker, lp)
    let t ← launchCarrier e worker onStart onExit lp tids
    ts := ts.push t
  return ⟨e, ts, tids, loops⟩

-- Internal Basic→Net bridge: starts `p` carriers and runs the group cleanup on the carrier after its shift ends,
-- before the loop is shut down and freed. Not part of the runtime's public per-carrier callback surface. Its
-- start hook is the no-op callback every carrier thread runs first; after it returns, the launch records the
-- thread's TID (visible through `Carriers.tids`) before binding it as its loop's owner.
/-- **Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startCarriersFromOnExit (e : Executor cap) (first p : Nat) (onExit : Nat → IO Unit) :
    IO (Carriers cap) :=
  startCarriersOn e first p (fun _ => pure ()) onExit

-- Internal startup bridge for the public start-hook route: same range validation and launch path as the
-- exit-hook bridge, with a no-op exit hook.
private def startCarriersFromOnStart (e : Executor cap) (first p : Nat) (onStart : Nat → IO Unit) :
    IO (Carriers cap) :=
  startCarriersOn e first p onStart (fun _ => pure ())

/-- **Start `p` carriers for worker indices beginning at `first`** — `first`, `first + 1`, …, `first + p - 1`.
Each is a dedicated thread that adopts the shim loop context started for it and runs the runtime's carrier shift
on the index it was given: once the start hook this route supplies (a no-op) has returned and its thread id is
recorded, it binds that loop as its owner and enters the shift. The step runs on the worker's own route, so a
chain stays where its parent ran, and an idle step drives that carrier's own loop. The loop association and
the thread's id are recorded before the shift, which is what makes "which carriers, and which loop each owns"
readable without the client keeping a log. On the way out the carrier releases its loop's Lean bookkeeping
and frees its native context.

A nonempty range outside `[0, e.workerCount)` is refused before any carrier is allocated or started, because a
worker index the executor has no lane for would alias another carrier's readiness state. The bound is checked as
`first <= e.workerCount` and then `p <= e.workerCount - first`, so the test never forms the `first + p` sum; a
zero-carrier range starts nothing and remains valid.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startCarriersFrom (e : Executor cap) (first p : Nat) : IO (Carriers cap) :=
  startCarriersFromOnExit e first p (fun _ => pure ())

/-- **Start `p` carriers**, one for each of worker indices `0 … p - 1`.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startCarriers (e : Executor cap) (p : Nat) : IO (Carriers cap) :=
  startCarriersFrom e 0 p

/-- **Start `p` carriers for worker indices beginning at `first`, running `onStart` on each carrier's own
thread as its first action** — before that thread adopts its loop, records itself as the loop's owner, enters
the runtime's carrier shift, or takes any work. The callback receives the absolute worker index it was started
for (`first + i`), and because it runs inside the carrier rather than on the calling thread, user code can set a
thread name, thread-local storage, a profiling hook, or CPU affinity from inside the thread it describes.

This is a starting point, not a placement policy. The runtime offers **no placement guarantee** for a carrier or
for its work, and it does not pin, name, or otherwise schedule carriers on its own: whatever the hook installs
belongs to the caller, and nothing here promises a particular core, a stable affinity, or that the hook's
effects outlive the thread.

A hook that throws fails that carrier alone. The carrier never enters the shift or takes work, its fresh loop
context is released while it is still unbound, and `Carriers.join` raises the hook's error after the other
carriers have been awaited. Range validation and the zero-carrier case are those of `startCarriersFrom`.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def startCarriersWith (e : Executor cap) (first p : Nat) (onStart : Nat → IO Unit) :
    IO (Carriers cap) :=
  startCarriersFromOnStart e first p onStart

/-- Stop the carriers: the flag, and every parked carrier woken. A stop is a drain rather than a cut — a
worker's loop leaves only when the flag is set and it has nothing left to take.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
@[expose] def Carriers.stop (c : Carriers cap) : IO Unit := c.e.stop

/-- Wait for every carrier thread to exit, then surface the first failure a worker reported. A carrier's
teardown reports a refused native close or a refused loop release as a task error, and a worker's own work can
end that way too; a join that dropped it would report a clean shutdown for a worker that did not have one. Every
thread is awaited before the error is raised, so one worker's failure does not leave the others running.

A worker that never returns makes this wait unbounded, which is stated rather than promised away —
`BlockingPool.shutdownAndWait`'s existing wording.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def Carriers.join (c : Carriers cap) : IO Unit := do
  let mut failure : Option IO.Error := none
  for t in c.threads do
    match ← IO.wait t with
    | .ok _ => pure ()
    | .error e =>
        if failure.isNone then failure := some e
  match failure with
  | some e => throw e
  | none => pure ()

/-- How many carriers this capability started. -/
def Carriers.count (c : Carriers cap) : Nat := c.threads.size

/-- **Whether any carrier has stopped running.** Read-only: it asks each carrier thread's own task state and
reports `true` as soon as one is no longer running, whether that thread returned or failed. It waits on nothing,
so a carrier that finished still contributes its result to `Carriers.join`, which is where its failure is raised.

The capability exists because a carrier that raises ends its thread without delivering anything: a caller
waiting only for the program's completion would wait for an arrival that cannot happen. It exposes the fact that
a carrier left, not the tasks themselves — the array and the thread handles stay private.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Carriers.anyFinished (c : Carriers cap) : IO Bool := do
  let mut any := false
  for t in c.threads do
    if !any then any ← IO.hasFinished t
  return any

/-- The thread ids the carriers recorded as they started. A carrier records its id after its start hook has
returned or thrown, on that carrier's own thread, so an id is included even when the hook failed and the carrier
never adopted its loop or entered service: a recorded id says which threads ran, not that every one of them did
work.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Carriers.tids (c : Carriers cap) : IO (List UInt64) :=
  c.ids.atomically do return (← get)

/-- **One observation per carrier that started**, in the order the carriers were recorded: the worker index, the
owner that adopted its loop, the context handle, how many bounded native polls that owner has completed on it,
and the last terminal signal-waiter resolution or refusal the loop recorded. The identity, the activity and the
waiter record are read from the loop object itself, so they belong to the same loop. Read-only: it changes no
loop state and no decision reads it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Carriers.loopObservations (c : Carriers cap) : IO (List CarrierLoopObservation) := do
  c.loops.toList.mapM fun entry => do
    let owner ← (entry.2).ownerTid?
    let polls ← (entry.2).pollCount
    let waiter ← (entry.2).signalWaiterObservation
    let observation : CarrierLoopObservation :=
      { workerIndex := entry.1
      , ownerTid := owner
      , nativeHandle := (entry.2).nativeHandle
      , pollCount := polls
      , signalWaiter := waiter }
    return observation

/-- **The started carrier loop for an exact worker index, when this capability started one.** Scans the
started loops in worker order with equality on `worker`: an unstarted or out-of-range worker returns `none`
with no modulo normalization and no loop is allocated. The returned handle is the existing loop capability and
transfers no ownership; read-only with no monadic effect.
**Awaitability:** pure — pure accessor returning a value; no monadic effect. -/
def Carriers.loopFor? (c : Carriers cap) (worker : Nat) : Option Io.CarrierLoop :=
  match c.loops.find? (fun entry => entry.1 == worker) with
  | some entry => some entry.2
  | none       => none

/-- **The targeted home-wake dispatch count per started carrier.** Returns one `(workerIndex, count)` pair per
started carrier, in started-carrier order, where `count` is `Sched.Executor.homeWakeCount c.e workerIndex`:
the number of accepted home pushes that invoked that worker's installed home wake. Read-only: it changes no
counter, lane or loop state and reads no payload.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Carriers.homeWakeCounts (c : Carriers cap) : IO (List (Nat × Nat)) := do
  c.loops.toList.mapM fun entry => do
    let count ← Sched.Executor.homeWakeCount c.e entry.1
    return (entry.1, count)

/-- **One started carrier, joining the loop observation with the executor's plain snapshot fields.** All
fields are approximations read at snapshot time, not one globally atomic view: `pollCount` is the loop-layer
bounded native-context poll count, while `parkCount`/`unparkCount` count executor condition-variable wait
boundaries; a native loop poll before `Executor.park` is not an executor park. No clock is read, and the row
carries no `fired` or `busyNanos` field. -/
structure CarrierLoopSnapshot where
  /-- The executor worker index this carrier runs. -/
  workerIndex : Nat
  /-- The OS thread id of the carrier that adopted its loop, or `none` before adoption. -/
  ownerTid    : Option Nat
  /-- Bounded native polls the owner has completed on its context. -/
  pollCount   : Nat
  /-- Recorded executor waits (parks) this carrier entered since executor construction. -/
  parkCount   : Nat
  /-- Recorded executor waits this carrier exited since executor construction. -/
  unparkCount : Nat
  /-- This worker's own pool in-flight items (ring + LIFO slot) at the read. -/
  queueDepth  : Nat
  /-- This worker's pinned-lane queued depth at the read. -/
  pinnedDepth : Nat
deriving Repr, Inhabited

/-- **One snapshot per started carrier, in loop-observation order.** Reads each carrier's loop observation
and joins it with `Sched.Executor.carrierSnapshots c.e` by `workerIndex` field equality — not by list
position — so every row pairs one loop's `ownerTid`/`pollCount` with the same worker's executor snapshot
fields. Read-only: it changes no loop, executor or counter state, and no decision reads it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Carriers.carrierSnapshots (c : Carriers cap) : IO (List CarrierLoopSnapshot) := do
  let observations ← c.loopObservations
  let executorRows ← Sched.Executor.carrierSnapshots c.e
  observations.mapM fun observation => do
    match executorRows.find? (fun row => row.workerIndex == observation.workerIndex) with
    | some row =>
        return { workerIndex := observation.workerIndex
               , ownerTid := observation.ownerTid
               , pollCount := observation.pollCount
               , parkCount := row.parkCount
               , unparkCount := row.unparkCount
               , queueDepth := row.queueDepth
               , pinnedDepth := row.pinnedDepth }
    | none =>
        throw (IO.userError
          s!"Carriers.carrierSnapshots: executor snapshot has no row for carrier worker {observation.workerIndex}")

/-- The carriers' metrics, read through the shared cell and the per-carrier counters.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Carriers.metrics (c : Carriers cap) : IO Metrics := (handle c.e).metrics

/-- **An executor that accumulates per-carrier `fired`/`busyNanos` counters and aggregate task-lifecycle
counters.** `Executor.new` leaves metering off, so the default item path pays one test and neither a lock nor a
clock read; this is the configuration the cost rows measure.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def Executor.newMetered (cap workers : Nat) : IO (Executor cap) :=
  Sched.Executor.newMetered Task.Item cap workers

/-- **Stop an executor with a deadline.** `e.stop` stops admission and lets in-flight work drain;
`Io.stop` at the deadline aborts what is left, including parked timers (whose cancellation
continuation runs) and socket operations. Call from a thread that is not the loop's driver.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def stopWithDeadline (e : Executor cap) (graceMs : Nat) : IO Unit := do
  e.stop
  IO.sleep graceMs.toUInt32
  Io.stop

/-- **Drive worker `0`'s loop on the caller's thread** until `finished` holds, with a hook for a driver that
has somewhere to advance to.

This is the single-carrier claim as code: there is no other thread to hand the wait to, so the caller runs the
item itself and parks in `Executor.workWith` when nothing is ready. That park is the protocol's — the
predicate is re-checked under the same lock a push notifies under — so a completion arriving while this thread
is parked wakes it rather than being lost.

`idle` reaches `Executor.workWith`, which asks it only when the queue is empty while the executor still runs,
so a driver with nothing to advance to behaves exactly as before. `now` is read around each item's run when
the executor is metered, and never otherwise.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def blockOnWith (e : Executor cap) (now : IO Nat) (idle : IO Bool) (finished : IO Bool) : IO Unit :=
  Driver.blockOnWith e now idle finished

/-- **Drive worker `0`'s loop on the caller's thread, and the I/O loop with it** — the single-carrier entry, and
the one the server runs through. When the queues are empty the driver does not park on the executor's condvar:
it takes the loop over (`Io.takeover`) and *pumps* it (`Io.driveOnce`), so a socket completion or a timer is
serviced by the same thread that runs the continuations it produces — the loop and the handler share one thread,
with no handoff to a second worker. With nothing to drive — no listener, no timer — it falls back to the
executor's own park, so a program that does no I/O behaves exactly as before. The flag is released on the way
out so a later entry can start a pump again.

The driver binds worker `0`'s firing-lane registration for the calling thread inside its own loop, so an
owner-origin check made from a step it fires can tell worker `0` from a context that names it.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def blockOnIo (e : Executor cap) (now : IO Nat) (finished : IO Bool) : IO Unit :=
  Driver.blockOnIo e now finished

/-- **Drive worker `0`'s loop on the caller's thread** until `finished` holds.

The single-carrier driver — `blockOnIo` with a clock that is read for metering only — which every existing
scenario runs through.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def blockOn (e : Executor cap) (finished : IO Bool) : IO Unit :=
  blockOnIo e IO.monoNanosNow finished

/-- **Submit a computation's root to the shared list.** No worker owns the root of a chain, so an entry that
does not fire it itself hands it to the inject; the worker that fires it supplies the route its children
follow. -/
private def submitRootShared (e : Executor cap) (it : Task.Item) : IO Unit :=
  e.pushInjectIO (Task.Item.sendable it)

/-- **The driver body the entries share**: submit the computation's root, then drive worker `0` on this thread
until the completion cell holds the value. `rootShared` is the root `Ctx`'s shared-route verb — the shared
inject for every entry but `runFresh`, which supplies worker `0`'s lane push so its own driver is the one woken
— and `submit` is the root's placement: the shared list for those other entries, a direct fire on the calling
thread for `runFresh`. `drive` is the entry's idle and stop step: a virtual clock for `runWith`, the caller's
carrier loop for `run`, `runFresh` and `runOn`.

Every entry that reaches here drives worker `0` on the calling thread, including `runFresh`'s root fired inline
before the drive. The driver loops it reaches install worker `0`'s firing-lane registration for the calling
thread themselves, so an owner-origin check made from a step the driver fires can tell worker `0` from a context
that names it. -/
private def runDriving (e : Executor cap) (a : Task.Async α)
    (rootShared : Task.Item → BaseIO Unit) (submit : Task.Item → IO Unit)
    (drive : (IO Bool) → IO Unit) : IO α := do
  -- **The completion cell is lock-guarded, and the completion records itself in the cell the driver waits on.**
  -- The program's last step may run on a carrier while the driver is parked on the calling thread, so the value
  -- cell is cross-thread state (D8) and a plain `IO.Ref` would be a violation; and a driver parked on the
  -- shared cell cannot be reached by a carrier that only finishes the program, so `noteFinished` writes the
  -- stop condition and notifies in that cell's own section, which is the lock its predicate is evaluated under.
  let done ← Std.Mutex.new (none : Option α)
  e.clearFinished
  -- The driver's own computation carries no token and no handle: the driver is a caller's thread waiting, and
  -- the computation it drives is not one another task holds a handle to.
  let cancel ← Task.Cancel.new
  -- The driver's completion needs no route: it records itself in the cell the driver waits on, and the driver
  -- is the thread that waits, so nothing is delivered to a queue. The context is therefore ignored.
  let finish : α → Task.Ctx → IO Unit := fun v _ => do
    let (_, failure) ← Task.Cancel.settle cancel .completed
    done.atomically do set (some v)
    e.noteFinished
    if let some e := failure then throw e
  let it := Task.Item.ofIndexed (some cancel)
    (firedWithShared cancel e a finish rootShared
      (some fun item => Sched.Executor.tryPushInjectRaw e (Task.Item.sendable item).val))
  submit it
  drive (do return (← done.atomically do return (← get)).isSome)
  match ← done.atomically do return (← get) with
  | some v => return v
  | none   => throw (IO.userError "Runtime.run: the driver stopped before the computation finished")

/-- **The driver body for the entries whose root placement and root shared route are both the shared ones**:
`runWith`, `run`'s listener-bound branch and `runOn`. -/
private def runDrivingShared (e : Executor cap) (a : Task.Async α)
    (drive : (IO Bool) → IO Unit) : IO α := do
  -- A driver that owns a loop registers worker `0`'s raw native wheel wake before it drives (`blockOnIo`,
  -- `blockOnCarrierLoop`, `blockOnPinnedCarrierLoop`); a driver without a loop (`blockOnWith`) parks on the
  -- executor's condvar, which the shared cell's notification reaches. The driver loops bind worker `0`
  -- themselves.
  runDriving e a (sharedPush e) (submitRootShared e) drive

/-- Run one computation to completion on the caller's thread and return its value, driving it with `now` and
`idle`: `idle` is the driver's own step when nothing in the queues can run, which is where a virtual clock
advances.

The computation's first step goes to the **shared list**, because no worker owns the root of a chain; the
worker that takes it supplies the route its children follow. The completion is a cell the computation's own
last step writes, so the driver's stop condition is the value arriving rather than a clock or a count. If the
driver stops for another reason — the executor stopping — the missing value is reported rather than filled in
with a default.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runWith (e : Executor cap) (now : IO Nat) (idle : IO Bool) (a : Task.Async α) : IO α :=
  runDrivingShared e a (fun finished => blockOnWith e now idle finished)

/-- **Run one computation on a loop this call creates for the calling thread.** This names `run`'s fresh branch
explicitly: a listener bound on the default context can stay there while the program runs on a fresh loop
instead of the listener's default driver.

**The root runs on the calling thread, on this call's loop.** The loop is bootstrapped and recorded for the
calling thread's carrier identity before the root is fired, and the root is fired directly there, under worker
`0`'s index, rather than submitted to the shared list — a carrier does not take it. A `Tcp.Client` connected
during that step records this call's loop, and only this calling thread drives that loop, so the connection's
submissions are dispatched on it. **The root's shared-route verb is worker `0`'s pinned lane, not the shared
list**: an awaited client completion is enqueued on the lane this thread drains, and its push sets the lane's
readiness bit and broadcasts, so a caller parked waiting for work is released, as is a driver parked in the
loop's own poll. **Worker `0` is the calling driver's on this route, so a carrier must not be started for
worker `0`**: with that lane reserved, an awaited client completion is taken by this calling thread and
continues there, while the submissions it makes still reach the loop the connection recorded. No general
continuation OS-thread placement is promised; only this client-completion path is caller-bound. One call at a
time on one executor.
A client first created by a later continuation that resumes on a carrier binds that continuation's current loop;
this caller-loop guarantee is for the client created in the caller-rooted step and that stored client's
completion/submission chain.

With a listener pre-bound, the listener's default-context loop is neither taken over nor driven here, and the
program has no listener unless it binds one on this loop itself. A program that serves a listener bound on the
default context belongs on `run`, which keeps that listener's driver.

**The pinned observable is the client's post-return send refusal.** A `Tcp.Client` created in the caller-rooted
step, and the completion/submission chain it stores, records the loop this call created; the loop is gone once
the entry returns, and that client's next send is refused. Worker `0` is caller-reserved on this route, so
carriers begin at index `1` and never take that client's deliveries. The entry promises that refusal about the
caller-rooted client and its stored chain together with the caller-loop ownership above: the root runs on the
calling thread, and that connection's submissions are serviced by this call's loop. A client first created by a
continuation resumed on a carrier binds that continuation's loop, which this entry does not promise about. **Entry-form classification:** plain-run-safe — the calling thread owns a registered carrier loop for the duration of this call and none after it, so a handle adopted on that loop works within the call and a post-return operation is refused; see `docs/interface.md` §8.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runFresh (e : Executor cap) (a : Task.Async α) : IO α := do
  let lp ← Io.CarrierLoop.new
  try
    lp.bootstrap
    Io.registerCarrierLoop lp
    installOwnerWake e 0 lp
    Sched.Executor.installHomeWake e 0 lp.nativeHandle
      (do LeanIn.Runtime.wakeCarrierLoopIfRegistered lp)
    -- The root is fired here, on the calling thread, rather than handed to the shared list: the fresh loop is
    -- this call's own, so the root that binds a client to it runs on the thread that owns and drives it. Its
    -- shared-route verb is worker 0's lane, so an awaited delivery wakes this driver instead of landing on the
    -- list any carrier could take from.
    -- The root is fired through the driver's own worker-`0` entry, and the loop it drives binds worker `0`
    -- itself; no caller-supplied binding exists on this route.
    runDriving e a (callerRootPush e none) (fun it => Driver.fireRoot e it)
      (fun finished => Driver.blockOnCarrierLoop e lp IO.monoNanosNow finished)
  finally
    try
      withCarrierTeardown "Runtime.runFresh" lp.shutdownAndFree
    finally
      Sched.Executor.clearHomeWake e 0 lp.nativeHandle

/-- Run one computation to completion on the caller's thread and return its value.

The caller-thread API is unchanged: the caller drives worker `0`'s executor loop on this thread. What the
client operations reach depends on the loop the thread has. A default-context loop that was already bound for a
listener keeps the existing driver (`blockOnIo`), so a listener bound before this entry is served exactly as
before; the program's root there still goes to the shared list. Otherwise `run` runs through `runFresh`, which
creates a loop context of the caller's own, records it for this thread's carrier identity, fires the program's
root on this thread, and drives the loop on this thread — the caller reserves worker `0` for this route, and
carriers start at index `1` and never take it — releasing it on the way out. A client created in the
caller-rooted step therefore records that context and parks in its table, instead of the default one; an awaited
completion of that client is delivered on worker `0`'s lane, whose push wakes the calling driver, rather than on
the shared list, and worker `0` is that caller's lane, so a carrier must not be started for it. A client first
created by a later continuation resumed on a carrier binds that continuation's current loop instead. A caller
that wants its own loop even with a listener bound names `runFresh` directly.

**The two branches have different loop lifetimes.** On the fresh branch — `runFresh`, taken here when no
listener is bound — the context is this call's: `shutdownAndFree` runs in a `finally`, so the client created in
the caller-rooted step records that context, and an operation issued on that client after this call returns has
no loop to submit on, because the loop is gone. On this branch the root runs on the calling thread and that
connection's client submissions are serviced by this call's loop; an awaited client completion is delivered on
worker `0`'s lane with a wake for the calling driver, and worker `0` is caller-reserved here — carriers begin at
index `1` and never take that lane — so a carrier must not be started for worker `0` on this branch. No general
continuation OS-thread placement is promised, and a client first created by a continuation resumed on a carrier
binds that continuation's loop. A handle that must outlive one operation is opened under `withCarrierLoop` and
used through `runOn`. On the listener-bound branch the driver uses the default-context loop already bound for the
listener, not a loop of this call's own, and that loop is not released when `run` returns: a client created
inside such a run remains usable across later calls. **Entry-form classification:** plain-run-safe on both branches, conditional on the branch: the fresh branch registers the calling thread's carrier loop for this call and releases it on return, while the listener-bound branch drives the default-context loop, which is not the calling thread's registered carrier loop; see `docs/interface.md` §8.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def run (e : Executor cap) (a : Task.Async α) : IO α := do
  if ← Io.hasListener then
    runDrivingShared e a (fun finished => blockOnIo e IO.monoNanosNow finished)
  else
    runFresh e a

/-- **Run one computation against a loop the caller already has.** The drive is the one `run` uses for its own
loop: worker `0`'s executor loop is driven on the calling thread while `lp` supplies the idle step. The
computation's root goes to the shared list, as it does for `runWith` and `run`'s listener-bound branch;
`runFresh` and `run`'s fresh branch fire it on the calling thread instead. Because the loop is neither created
nor released here, the handles a computation leaves behind — a connected `Tcp.Client`, its reader task, a
listener's accepted connection — keep the loop their operations submit on, and a later `runOn` call against the
same `lp` can issue more of them.

`lp` must be the calling thread's own registered loop; `withCarrierLoop` establishes that for the continuation it
runs. The executor is the one whose worker `0` the computation's continuations resume through, so every `runOn`
call in a chain passes the same executor and the same loop. The loop is not driven between calls: an operation
left parked when a call returns is serviced when the next call drives the loop. **Entry-form classification:** loop-required — the calling thread must own the registered carrier loop `lp` (`withCarrierLoop` establishes it), because handles created on that loop keep submitting on it; see `docs/interface.md` §8.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runOn (lp : Io.CarrierLoop) (e : Executor cap) (a : Task.Async α) : IO α := do
  installOwnerWake e 0 lp
  Sched.Executor.installHomeWake e 0 lp.nativeHandle
    (do LeanIn.Runtime.wakeCarrierLoopIfRegistered lp)
  try
    runDrivingShared e a (fun finished => Driver.blockOnCarrierLoop e lp IO.monoNanosNow finished)
  finally
    Sched.Executor.clearHomeWake e 0 lp.nativeHandle

/-- The refusal `withCarrierLoop` reports when the calling thread already owns a carrier loop. -/
def withCarrierLoopNestedMessage : String :=
  "Runtime.withCarrierLoop: nested call refused because the calling thread already owns a carrier loop; run nested operations on that loop with Runtime.runOn instead of creating a second loop"

/-- The `IO.Error` form of `withCarrierLoopNestedMessage`. -/
def withCarrierLoopNestedError : IO.Error := .userError withCarrierLoopNestedMessage

/-- **Give a carrier loop a lifetime that spans several operations.** Creates a fresh loop of the calling
thread's own, binds it to this thread, bootstraps it, records it for this thread's carrier identity, and runs `k`
with it; `shutdownAndFree` runs in a `finally`, so the loop — and every handle whose operations submit on it —
lives exactly as long as the continuation. Operations are issued through `runOn` against the same loop and
executor, which is how one connected `Tcp.Client` is used across separate calls:

```
Runtime.withCarrierLoop fun lp => do
  let c ← Runtime.runOn lp e (connectAndSend …)
  Runtime.runOn lp e (receive c)
```

Call it with no loop already registered for the calling thread: a nested call would replace the outer thread's
registration, so it is refused instead with `withCarrierLoopNestedMessage`. A listener bound before this entry
keeps its own default-context loop, and that loop is untouched here. **Entry-form classification:** loop-required for handles whose lifetime spans operations — this entry creates and registers the calling thread's carrier loop for the continuation and releases it at the end; see `docs/interface.md` §8.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def withCarrierLoop (k : Io.CarrierLoop → IO α) : IO α := do
  if ← Io.ownsCarrierLoop then
    throw withCarrierLoopNestedError
  let lp ← Io.CarrierLoop.new
  try
    lp.bootstrap
    Io.registerCarrierLoop lp
    k lp
  finally
    withCarrierTeardown "Runtime.withCarrierLoop" lp.shutdownAndFree

/-- **The parallel entry**: run a computation on `p` dedicated carriers, stop and join them, then return them
with the program's value.

`p` dedicated carriers for workers `0 … p − 1` — `startCarriersFrom e 0 p` — with the computation's root on
the shared list, so any carrier may take it and each step's children follow the worker that ran their parent.
The caller **only waits** on the program's own cell: it does not run worker `0`'s loop, because worker `0`
already has a carrier thread, and a second thread on the same worker is not a wider driver but a second
consumer of one queue. The completion records itself in the cell the caller waits on (`noteFinished`), so a
program finished on a carrier ends the wait.

Once the program has completed, the entry stops the carriers and joins them before it returns. A stop is a
drain, so a carrier that still holds work finishes it. The join awaits every carrier thread before raising the
first worker failure it reports; that failure is not returned as a clean run. The same cleanup runs before a
caller-side error after `startCarriersFrom` returns is propagated. A carrier that exits before recording program
completion can leave the completion wait unfulfilled. The returned capability is the one that was started; its
recorded ids and loop observations stay
readable after the join. **Entry-form classification:** plain-run-safe — each of the `p` carriers owns and registers its own carrier loop, and the calling thread itself owns no loop; see `docs/interface.md` §8.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runCarriers (e : Executor cap) (p : Nat) (a : Task.Async α) : IO (Carriers cap × α) := do
  let c ← startCarriersFrom e 0 p
  -- Everything after startup is under one cleanup: a failure in this thread — allocating the completion
  -- cell, clearing the flag, pushing the root, or the wait itself — stops the carriers it started and joins
  -- them before it is propagated. `Carriers.join` awaits every thread before raising, so a failure does not
  -- skip the carriers after the one that reported it.
  let result ←
    try
      let done ← Std.Mutex.new (none : Option α)
      e.clearFinished
      let cancel ← Task.Cancel.new
      -- The driver's completion needs no route: it records itself in the cell the driver waits on, and the
      -- driver is the thread that waits, so nothing is delivered to a queue. The context is therefore ignored.
      let finish : α → Task.Ctx → IO Unit := fun v _ => do
        let (_, failure) ← Task.Cancel.settle cancel .completed
        done.atomically do set (some v)
        e.noteFinished
        if let some e := failure then throw e
      let it := Task.Item.ofIndexed (some cancel) (fired cancel e a finish)
      e.pushInjectIO (Task.Item.sendable it)
      e.waitFinished
      done.atomically do return (← get)
    finally
      -- A stop that throws must not skip the join: joining is what awaits every carrier and surfaces a
      -- worker's failure, so it is attempted unconditionally.
      try
        c.stop
      finally
        c.join
  match result with
  | some v => return (c, v)
  | none   => throw (IO.userError "Runtime.runCarriers: the carriers stopped before the computation finished")

end LeanIn.Runtime

end

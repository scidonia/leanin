module

public import LeanIn.Async
public import LeanIn.Task.Sync
public import LeanIn.Runtime.Scope


public section
/-!
# A service shell over the closeable channel and the outstanding-work wait

A service accepts a request, runs one handler machine for it, observes the handler's result, publishes that
result, and counts the whole unit — the handler and its publication — so a drain waits for everything it
accepted. This module is the shell; the handler is the application's, written as a compiled `async def` machine
or as an `IO` function through the explicit bridge.

**The accepted-payload proof.** `Accepted α` has a private constructor, so a value of it exists only where the
shell minted one: `Service.accept` mints the proof for the request it accepted and the handler receives that
same value. Nothing downstream can fabricate an accepted request or substitute a different payload.

**Counting.** `accept` adds one unit to the `WaitGroup` *before* handing the request to the dispatch channel, so a
queued request is outstanding work even before its handler starts. The unit is done exactly once: after the
publication completes, after the publication can no longer be delivered, after a handler failure, or at the
moment the entry is cancelled. `drain` closes the accepted channel — refused sends report `closed` to their
caller, never a silent drop — and waits for the group.
A queued request is still processed: the dispatcher drains the channel before it observes the close.

**Cancellation.** Every entry carries a stop handle (`Task.Task Unit`), visible to the handler on its accepted
request. `Entry.cancel` settles the unit immediately, so drain stops waiting for it, and resolves the stop
handle, which is what a stop-aware operation (a transport read, a request/reply) uses to return. A handler that
ignores its stop handle keeps running; its later completion is dropped, and drain does not wait for it. An entry
whose answer is already being published cannot be cancelled (`cancel` returns `false`); bytes already sent
stand.

**Publication.** A handler's result is not published by the handler: the shell starts the supplied `publish`
computation and done-counts the entry only after that computation completes. A publish failure goes to the
fault channel and still done-counts. The publication's step context carries the entry's accept
`LeanIn.Task.Local` (carried into the firing step's context; an entry accepted from a synthetic or unbound
context keeps the default empty `{}`), so a compiled publication
observes the entry local while keeping its shared routes and direct-caller raw-throw semantics. The
publication's result is committed through the same owner-stop registration the entry's local continuations
use, so a carrier that closes admission before the result is delivered settles the entry — once — through a
closed terminal instead of leaving it outstanding, and a publication completion that arrives after that
settlement is ignored. A handler failure goes to the fault channel and done-counts without publishing an
answer.

**Per-entry accept `Local`.** `accept` reads the accepting step's ambient `LeanIn.Task.Local` and records it in the
`Handoff`. The dispatcher spawns each entry under `LeanIn.Task.Async.withLocal h.«local»`, so the entry firing
step's context carries the accepting step's local (`ctx.«local»`), which the local-aware handler route receives and
which the publication step context carries. `Handler.machine`/`Handler.io` and `Service.new` still ignore the
entry local (a compiled `Handler.machine` body seeds `{}`), so they remain default-empty unless a local-aware
route installs it. An entry accepted from a synthetic or unbound context carries the default empty `{}`.

**Initial entry placement is best effort.** The dispatcher starts each accepted request's handler machine with
`LeanIn.Task.Async.spawn` under the entry's accept local, which enqueues the child's first step through the
*receiving step's* local route: the
new task takes that carrier's LIFO slot, and a task the slot already held is displaced into that worker's ring.
A thief can take a ring item, but not the slot. If a slot remains occupied when its LIFO polling allowance expires,
the executor flushes it to the shared inject, where an ordinary take by any carrier may consume it. Thus an entry
may run on another carrier through a ring steal or shared-inject take; neither path selects a worker. That is the
whole guarantee: no round-robin, no fairness, no N-on-N distribution (one entry per carrier) and no
per-subscription order, and a caller that needs an entry on a particular carrier must build that policy itself.

**The entry's carrier capability.** When an entry's handler first fires, the shell mints that entry's `Local`
from the firing step's recorded-owner route (`Ctx.ownerWake?`) and, for a step the runtime built, from that
step's owner-stop capability (`Ctx.ownerStop`) together with the runner's `Completion.fail`. A compiled handler
that resumes through `Local.onOwner` keeps its own continuations on the entry's carrier, even when a shared
serving push completes the pending computation on another carrier: `Local.onOwner` registers a closed
settlement under the entry's owner-stop capability before an awaited operation starts and commits the
continuation through the same registration, so a carrier that closes admission before the continuation is
delivered settles the accepted entry through its failure channel instead of dropping it. The capability
follows the carrier that actually fires the entry, not a worker selected for it: it is continuation affinity,
and it neither pins the entry's first step nor repairs the best-effort placement above.

**Handler shapes and the second service.** `Handler` keeps its single `run` field, so both `{ run := f }` and
`⟨f⟩` construction remain source-compatible; `Handler.machine` takes the generated `run` shape with the
executor's inject supplied — a compiled machine on the **shared-resume** path: its own continuations resume on
whichever carrier completes a pending computation. `HandlerWithLocal` is the distinct additive local-aware
shared-resume route: `Handler.machineWithLocal` builds it and `Service.newWithLocal` installs it, so its body
receives the entry's accept `LeanIn.Task.Local` (and publication step contexts carry the same local). Ordinary
`Handler.machine`/`Handler.io` and `Service.new` ignore the entry local and stay default-empty. `Handler.io`
is the compatibility bridge: the `IO` action
runs as the body of the entry's first executor step on whichever carrier
takes it: the dispatcher can run it from its local LIFO slot; a thief can take
it from the ring after displacement; and any carrier can take it from the shared
inject after the slot's LIFO allowance expires. It **blocks that carrier until
it returns**; on the dispatcher's carrier, the dispatch loop takes no further
handoff until the action returns, so admission backs up behind the dispatch
capacity. Cancellation does not interrupt it (the stop handle is advisory; the
body may poll it): a successful `Entry.cancel` settles the entry's unit
immediately, so drain may return while the synchronous action is still running.
Both are built into the ordinary `Service` by `Service.new`, publish through the same
path, and report failures through the same fault channel.

**The affine service.** `Handler.machineLocal` builds a `LocalHandler` instead: a body that is handed the
entry's capability when it fires, and that resumes its own continuations through `Local.onOwner`.
`Service.newLocal` builds that handler into a separate `LocalService`, which runs every entry on that route and
shares the ordinary service's lifecycle. The affine `Local` is the separate `Service.Local` carrier capability
(not `LeanIn.Task.Local`); the entry's ambient `LeanIn.Task.Local` reaches only the shared-resume
`HandlerWithLocal` route and publication contexts. A `LocalHandler` is not a `Handler` and a `LocalService` is
not a `Service`: the affine path is entered by choosing them, so a caller that builds `Handler.machine` or
`Service.new` — or that accepts through `Service.accept` — stays on the shared-resume path and is **not**
affine.
-/

namespace LeanIn.Async.Service

/-- What the handler is given: the accepted payload and the stop handle of the entry that owns it. -/
structure Request (Req : Type) where
  /-- The payload the service accepted. -/
  payload : Req
  /-- Resolved by `Entry.cancel`; an operation that takes a stop handle returns when it is resolved. -/
  stop : LeanIn.Task.Task Unit

/-- **An accepted request.** The constructor is private, so the only values of this type are the ones
`Service.accept` mints for a request it took; a handler can rely on the payload being the accepted one. -/
structure Accepted (α : Type) where
  private mk ::
  /-- The accepted value. -/
  payload : α

/-- The shell's fault channel: an `IO.Error` failure and an application publication error are distinct
causes. -/
inductive Fault (ε : Type) where
  /-- An `IO.Error`: a handler failure, a synchronous publication setup failure, or an accepted entry's local
  continuation or publication result that could not be delivered because its owner executor closed admission.
  These are runtime or handler failures and are reported here; an application publication error stays
  `publish`. -/
  | handler (error : IO.Error)
  /-- The publication computation delivered an application error in its `Except ε` result, never a runtime
  closure or setup `IO.Error`. -/
  | publish (error : ε)

/-- The lifecycle of one accepted entry. `running` admits cancellation; `publishing` does not. -/
inductive EntryPhase where
  | running
  | publishing
  | done
  | cancelled
  deriving BEq, Repr

/-- Per-entry bookkeeping. Public so `Entry` can carry it; the shell is its only writer. -/
structure EntryState where
  phase : EntryPhase := .running
  settled : Bool := false

/-- Per-entry admission link, guarded so a claimed settlement cannot run its wait-group `done`/ticket
settlement before the matching `add` and ticket installation. `ready` marks that both are installed;
`pendingDone` records a settlement claimed before then, which arming performs once. -/
private structure EntryLink where
  ticket : Option LeanIn.Runtime.Drain.Ticket := none
  ready : Bool := false
  pendingDone : Bool := false

/-- What one `Local.onOwner` invocation has claimed, decided by that invocation's one-shot registration and
recorded so a throw can be reported once without duplicating the queued terminal. The claim belongs to the
invocation, so concurrent awaits on the same entry settle independently. -/
private inductive LocalClaim where
  /-- No local terminal is involved: a throw is the shell's handler failure to settle. -/
  | none
  /-- The result callback's commit queued the continuation, and the entry continues through it. -/
  | continuation
  /-- A terminal owns the settlement: the step's exact error item, or the close's queued closed item. -/
  | terminal
  /-- The fault reporter was started for the current throw; an exception it throws is surfaced unchanged rather
  than reported again. -/
  | reporting
  /-- An `OwnerStop.commit` (or its wake) is in flight for this entry; a throw from it is surfaced unchanged
  rather than reported or settled as a declared terminal. -/
  | committing

/-- The invocation's once-only continuation report: atomically move `.continuation → .reporting` and answer
`true`; any other state answers `false`. Shared by the synchronous `op.step` catch and the resumed-item catch so
the fault reporter runs at most once for this invocation. -/
private def claimReport (claim : Std.Mutex LocalClaim) : IO Bool :=
  claim.atomically do
    match ← get with
    | .continuation =>
        set LocalClaim.reporting
        return true
    | _ => return false

/-- One accepted request's handle. `cancel` is its public operation; the fields exist so the shell can settle
and cancel it. -/
structure Entry where
  private mk ::
  /-- The accept order, for diagnostics. -/
  id : Nat
  /-- The stop handle the handler sees; resolving it is what a cancellation does. -/
  stop : LeanIn.Task.Task Unit
  /-- The shell's own bookkeeping. -/
  private state : IO.Ref EntryState
  /-- The shell's admission link to this entry's drain ticket and counted settlement. -/
  private link : Std.Mutex EntryLink

/-- The dispatch channel's element: the accepted request travels with the entry whose completion and
cancellation the shell tracks. The handler never sees this pairing. -/
structure Handoff (Req : Type) where
  entry : Entry
  accepted : Accepted (Request Req)
  /-- The accepting step's ambient `LeanIn.Task.Local`, installed on the entry firing step's context. -/
  «local» : LeanIn.Task.Local := {}

/-- The failure an accepted entry reports when its owner executor closed admission before its local
continuation was delivered: the registration was answered `none`, so there is no owner lane left to resume on
and the entry is settled through its own failure channel instead of being left waiting for a delivery no
carrier will make. -/
private def localClosedError : IO.Error :=
  IO.userError "Service.Local.onOwner: the owner executor closed admission before the local continuation was \
    delivered, so the accepted entry is failed instead of resumed"

/-- The failure an accepted entry reports when its firing step names an executor but carries no owner-stop
capability: no registration can be made, so closure of that executor could not settle the entry, and `runEntry`
fails it before either launcher runs a handler body rather than run one with a continuation no close can settle. -/
private def entryNoCapabilityError : IO.Error :=
  IO.userError "Service.runEntry: the entry's step names an executor but carries no owner-stop capability, so \
    owner-executor closure could not settle its accepted entry; the entry is failed instead of started"

/-- The failure a publishing entry reports when its owner executor closed admission before the publication's
result could be delivered: the registration for the result was refused or taken by the close, so the entry is
settled as a publish-phase closure instead of being left counted until drain. -/
private def publishClosedError : IO.Error :=
  IO.userError "Service.finishOk: the owner executor closed admission before the publication's result was \
    delivered, so the accepted entry is settled as a publish failure instead of left outstanding"

/-- A fresh opaque identity: 128 bits from the process random source, hex-rendered. It is not a counter or
derived from error text, so a user error cannot guess a live identity. -/
private def randomToken : IO String := do
  let bytes ← IO.getRandomBytes 16
  let digit (n : Nat) : Char := "0123456789abcdef".toList.getD n '0'
  return String.ofList (bytes.toList.flatMap fun b =>
    let n := b.toNat
    [digit (n / 16), digit (n % 16)])

/-- One invocation's escaped reporter or commit/wake exception: its opaque origin identity and the exact
original error. The tag message carries only `(origin, key)`; this record is the authoritative payload. -/
private structure EscapeRecord where
  origin : String
  key : String
  error : IO.Error

/-- The per-entry escape table. Origins and keys are opaque and unique, and only this file inserts records, so
recognition is table membership rather than a message prefix a user error could imitate. -/
private structure EscapeTable where
  entries : Std.Mutex (List EscapeRecord)

private def EscapeTable.new : IO EscapeTable := do
  return { entries := ← Std.Mutex.new [] }

/-- The `(origin, key)` a tag-shaped error carries; the table decides whether it is a real escape. -/
private def escapeTagOf (err : IO.Error) : Option (String × String) :=
  match err with
  | .userError msg =>
      match msg.splitOn ":" with
      | [origin, key] => if origin.isEmpty || key.isEmpty then none else some (origin, key)
      | _ => none
  | _ => none

/-- What a caught error is relative to the catching invocation. -/
private inductive EscapeKind where
  /-- Not a registered escape: an ordinary error, handled by the local claim path. -/
  | opaque
  /-- A registered escape whose origin is another invocation: propagate it unchanged. -/
  | foreign
  /-- A registered escape whose origin is this invocation: no catch produces one; propagate unchanged. -/
  | same

/-- Classify a caught error against `myOrigin`. Only a record inserted by this file with a matching opaque
origin and key counts, so a prefix-shaped user error answers `opaque` and keeps its own local claim. -/
private def EscapeTable.classify (t : EscapeTable) (myOrigin : String) (err : IO.Error) : IO EscapeKind :=
  match escapeTagOf err with
  | none => return .opaque
  | some (origin, key) =>
      t.entries.atomically do
        match (← get).find? (fun r => r.origin == origin && r.key == key) with
        | none => return .opaque
        | some r => return (if r.origin == myOrigin then .same else .foreign)

/-- Escalate an error from a local invocation with one of the two opaque keys it reserved before user code ran
(`keyStep` for the synchronous step path, `keyItem` for the resumed-item path). An authentic tag is propagated
unchanged, so a nested invocation's tag is never rewritten under the catching invocation's origin; an opaque
error becomes this invocation's escape, carrying the exact original error. Each reserved key is one-use, so the
step and resumed-item reports cannot collide or drop each other's record; classify-first propagates any later
authentic tag. No random source is called here; the insertion is a mutex get/set of a pure record, and any
runtime failure surfaces loudly rather than returning an unregistered error. -/
private def EscapeTable.tagWith (t : EscapeTable) (origin : String) (key : String) (err : IO.Error) :
    IO IO.Error := do
  match ← t.classify origin err with
  | .opaque =>
      t.entries.atomically do set ({ origin, key, error := err } :: (← get))
      return IO.userError (origin ++ ":" ++ key)
  | _ => return err

/-- **The invocation item's boundary.** Remove the record only when the escaped exception names this
invocation's own origin; a foreign-origin tag is left in the table and keeps propagating, so an inner catch
that correctly classified it as foreign cannot unwrap it at the wrong boundary. A tag-shaped user error
answers `none`. -/
private def EscapeTable.takeFor (t : EscapeTable) (myOrigin : String) (err : IO.Error) :
    IO (Option IO.Error) :=
  match escapeTagOf err with
  | none => return none
  | some (origin, key) =>
      if origin != myOrigin then return none
      else
        t.entries.atomically do
          let entries ← get
          match entries.find? (fun r => r.origin == myOrigin && r.key == key) with
          | some r =>
              set (entries.filter fun entry => entry.origin != myOrigin || entry.key != key)
              return (some r.error)
          | none => return none

/-- **The entry-level final boundary.** Remove any authentic table record a tagged escape names and answer the
exact original error; `runEntry` does not have a nested invocation's origin, so this final unwrap is by table
membership only. A tag-shaped user error answers `none`. -/
private def EscapeTable.takeAny (t : EscapeTable) (err : IO.Error) : IO (Option IO.Error) :=
  match escapeTagOf err with
  | none => return none
  | some (origin, key) =>
      t.entries.atomically do
        let entries ← get
        match entries.find? (fun r => r.origin == origin && r.key == key) with
        | some r =>
            set (entries.filter fun entry => entry.origin != origin || entry.key != key)
            return (some r.error)
        | none => return none

/-- **A committed deferred item's per-entry outer boundary.** Run the item's action; an authentic table escape
that reaches here (an invocation's `takeFor` left a foreign-origin tag untouched) is restored to the exact
original error, and a non-table error is rethrown unchanged. The wrapper sits inside the item's action, so the
item's context, cancellation token and firing index are preserved. -/
private def EscapeTable.guardItem (t : EscapeTable) (act : IO Unit) : IO Unit := do
  try
    act
  catch err =>
    match ← t.takeAny err with
    | some original => throw original
    | none => throw err

/-- The affine entry's owner-stop terminal: the capability a `Local.onOwner` registration and terminal commit
act through, the entry's own failure channel, and the fault reporter for a throw a committed continuation
owns. -/
private structure LocalOwner where
  /-- The capability the registration and terminal commit act through. -/
  cap : LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item
  /-- The entry's own failure channel; a close that takes the registration runs its closed item through it. -/
  fail : IO.Error → IO Unit
  /-- Report a step's throw on the service's fault channel, used once when the committed continuation owns the
  entry. -/
  reportFault : IO.Error → IO Unit
  /-- The entry's escape table: the authoritative identities an escaping local exception may carry. -/
  escapes : EscapeTable
  /-- The per-entry outer boundary of a committed deferred item: `takeAny` restores an authentic table escape
  to its exact original error. -/
  guardItem : IO Unit → IO Unit

/-- The capability's private implementation: the entry carrier's foreign-safe pinned-lane push, and, for a
`Local` the shell minted for an affine entry, that entry's owner-stop terminal. -/
private structure LocalImpl where
  /-- Deliver one item to the entry's carrier, through the carrier's foreign-safe pinned lane. A capability
  carrying an owner-stop terminal settles its `Local.onOwner` delivery through that terminal instead. -/
  push : LeanIn.Task.Item → BaseIO Unit
  /-- The affine entry's owner-stop terminal; `none` for the synthetic/shared capability, which keeps the plain
  push above. -/
  owner : Option LocalOwner := none

namespace Local

/-- The capability's private spec: the type a `Local` has, and the conversions between that type and the
implementation. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap an implementation the shell minted. -/
  ofImpl : LocalImpl → ty
  /-- Unwrap a value for an operation inside this file. -/
  toImpl : ty → LocalImpl

private def specImpl : Spec where
  ty := LocalImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Local

/-- **An entry's carrier capability.** Minted by the shell when the entry's handler first fires, from that
step's recorded-owner route (`Ctx.ownerWake?`) — the entry carrier's foreign-safe pinned-lane push — and, for a
step the runtime built, from that step's owner-stop capability (`Ctx.ownerStop`) together with the runner's
`Completion.fail`. A completion another carrier delivers can therefore put the handler's own continuation back
on the entry's carrier. It records the carrier that actually fired the entry, not one chosen for it — the first
step's carrier is the local spawn's best-effort placement — so this is continuation affinity and no placement
promise.

The owner-stop terminal keeps an accepted entry from being dropped when that carrier closes admission before a
local continuation is delivered: `Local.onOwner` registers a closed settlement under it before an awaited
operation starts and commits the continuation through the same registration, so a close takes exactly one of
the two — the continuation is queued on the entry's carrier, or the closed settlement fails the accepted entry
through its own failure channel.

The type is the private spec's, so it has no public eliminator: a `cases` or recursor over a `Local` reaches
neither the push behind it nor any other way to deliver an item, and `Local.onOwner` is the only operation this
file exposes on one. A `LocalHandler` receives the capability and hands it to `Local.onOwner`, the supported
resume route. A context built outside the runtime records no owner and no owner-stop capability: the
synthetic/shared capability falls back to the service's shared inject — the item is still delivered, but that
context promises no carrier and no close settlement. -/
def Local : Type := (Local.spec).ty

namespace Local

/-- The synthetic/shared capability: the plain push, with no owner-stop terminal, so `Local.onOwner` delivers
through it as it always has. Private: only this file mints one. -/
private def ofPush (push : LeanIn.Task.Item → BaseIO Unit) : Local :=
  (Local.spec).ofImpl ⟨push, none⟩

/-- The capability minted for one affine entry: the entry's owner-stop capability, its own failure channel,
and the fault reporter a committed continuation's throw is reported on, so `Local.onOwner` can settle the
accepted entry when the owner executor closes admission before the terminal is delivered and handle a step's
throw in every step instead of letting it leave the firing item. The push is the entry's recorded-owner route;
a capability with a terminal settles through the terminal instead. Private: only this file mints one. -/
private def ofOwner (push : LeanIn.Task.Item → BaseIO Unit)
    (stop : LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item) (failEntry : IO.Error → IO Unit)
    (reportFault : IO.Error → IO Unit) (escapes : EscapeTable) (guardItem : IO Unit → IO Unit) : Local :=
  (Local.spec).ofImpl ⟨push, some ⟨stop, failEntry, reportFault, escapes, guardItem⟩⟩

/-- **Await a pending computation and resume on the handler's carrier.** The capability delivers the awaited
computation's result to its carrier rather than running the continuation on whichever thread completed the
computation:

```lean
let answer : ByteArray := await (LeanIn.Async.awaitOp push (Local.onOwner l op))
```

The outer `LeanIn.Async.awaitOp` is the form the `async` generator classifies; `Local.onOwner` is ordinary
elaboration of that call's second argument. It routes the continuation, not the waiter: the pending
computation's own registration and wake path is unchanged.

A capability the shell minted for an affine entry also carries that entry's owner-stop terminal. Before the
operation starts, `Local.onOwner` registers a closed item — stamped with the current context and addressed to
the entry's own failure channel — under that terminal; the operation is not started otherwise. The claim and the
`(cap, id)` registration belong to this invocation, so concurrent awaits on the same entry settle independently.
When the result callback runs it commits the continuation item through the same registration at once and records
this invocation's claim as continuing through it, so a concurrent close is decided by that commit. A step that
throws `claimTerminal`s the invocation and consumes the throw here — in the entry's first step and in every later
step alike: a continuation that already committed keeps the entry, gets the one fault report, and runs; a
terminal-owned settlement is left to the queued error or closed item, which reports when it runs. Each commit's
origin follows the firing context it is delivered from — the callback's own `ctx'`, and for a pre-callback error
the `op.step` that threw — through `Ctx.matchesCurrentOwnerStop` against this capability: the owner's lane takes
the lane-only `commitOwner`, and a different lane or no current identity takes the foreign `commit` with its
wake; the writable worker index never selects. The committed continuation item runs the resumed continuation
under this invocation's claim-aware catch, so its throw is reported once unless a nested terminal owns the
settlement. A fault reporter's start and an `OwnerStop.commit` (or its wake) in progress are recorded on the
claim before they run, and such an exception is tagged with the invocation's escape, so every enclosing catch
propagates it unchanged and only the boundary restores the exact original, rather than reporting or settling it
again. Nothing is duplicated and no throw escapes
past the firing item. An accepted commit retires the hook and queues exactly one item on the entry's carrier,
and a refused commit means the close already took the registration and its queued closed item is the entry's
sole terminal. A registration refused before the operation starts means the close has already taken its
registrations: the entry is failed immediately rather than left waiting for a continuation no carrier will
deliver. A capability minted for the synthetic/shared path has no such terminal and keeps the plain push. -/
def onOwner {α : Type} (l : Local) (op : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun resume ctx =>
    let impl := (Local.spec).toImpl l
    let deliver : α → LeanIn.Task.Ctx → IO Unit :=
      fun v ctx' =>
        impl.push (LeanIn.Task.Item.ofDeferred ctx' (fun ctx'' => resume v ctx''))
    match impl.owner with
    | none => op.step deliver ctx
    | some owner => do
        -- The origin identifies this invocation: an escaped exception carries it, and only the boundary that
        -- validates it against the entry's escape table unwraps the original.
        let origin ← randomToken
        -- Reserve this invocation's two escape keys before any user code or reporter runs, so escaping never
        -- calls the random source and the synchronous step report and the resumed-item report cannot collide.
        let keyStep ← randomToken
        let keyItem ← randomToken
        -- The entry's closed settlement, built from this step's context and addressed to the entry's own
        -- failure channel: when the close takes the registration it runs on the entry's carrier and settles
        -- the accepted unit instead of resuming a continuation no carrier can deliver.
        let closed : LeanIn.Task.Item :=
          LeanIn.Task.Item.ofDeferred ctx (fun _ => owner.fail localClosedError)
        match ← LeanIn.Sched.Executor.OwnerStop.register owner.cap closed with
        | none =>
            -- The close already took its registrations: there is no owner lane left to resume on, so settle
            -- the accepted entry now and never start an operation with no settlement. A reporter exception it
            -- throws is tagged with this invocation's escape, so an enclosing catch propagates it unchanged
            -- and the boundary restores the original instead of reporting it again.
            try
              owner.fail localClosedError
            catch err =>
              throw (← owner.escapes.tagWith origin keyStep err)
        | some id =>
            -- The claim belongs to this invocation, so a concurrent or later await on the same entry settles
            -- independently of this one.
            let claim ← Std.Mutex.new LocalClaim.none
            -- The commit's origin follows the firing lane the item is delivered from: the owner's own lane
            -- takes the lane-only `commitOwner` (no readiness word, no wake, because that carrier is running
            -- our step), while a different lane, a thread the runtime did not register as this owner's lane, or
            -- no current identity takes the foreign `commit`, which makes the lane ready and wakes a parked
            -- owner. The registration target stays `(owner.cap, id)` either way, and the comparison is the
            -- opaque firing identity together with the runtime registration, never the writable worker index.

            let commitFor (c : LeanIn.Task.Ctx) (item : LeanIn.Task.Item) :
                BaseIO LeanIn.Sched.Executor.PinnedAdmission := do
              match ← c.matchesCurrentOwnerStop owner.cap with
              | some true => LeanIn.Sched.Executor.OwnerStop.commitOwner owner.cap id item
              | _ => LeanIn.Sched.Executor.OwnerStop.commit owner.cap id item
            -- The result callback commits at invocation inside this claim's critical section, so the one-shot
            -- registration and the recorded claim cannot disagree: accepted means the entry continues through
            -- the queued continuation, refused means the close's closed item already owns the settlement.
            let commitContinuation (ctx' : LeanIn.Task.Ctx) (item : LeanIn.Task.Item) : IO Unit :=
              claim.atomically do
                match ← get with
                | .none =>
                    -- Record the commit in progress before the runtime call: a throw from the commit or its
                    -- wake is surfaced unchanged, never taken for a declared terminal, and an accepted commit
                    -- keeps its queued continuation because nothing here retracts it.
                    set LocalClaim.committing
                    let admission ← commitFor ctx' item
                    set (match admission with
                      | .accepted => LocalClaim.continuation
                      | .refused  => LocalClaim.terminal)
                | _ => pure ()
            -- Without a callback the exact error is committed as this entry's terminal item through the same
            -- registration, in the same section that records the terminal claim: accepted queues the error
            -- item, refused leaves the close's closed item as the sole terminal. The origin is the firing
            -- lane of the `op.step` that threw, which is this step's own context. The claim it leaves is
            -- returned so the throw's handling can be decided without a second read.
            let claimTerminal (err : IO.Error) : IO LocalClaim :=
              claim.atomically do
                match ← get with
                | .none =>
                    -- The error item's commit is recorded in progress first: its own throw is surfaced
                    -- unchanged rather than reported or settled as a terminal.
                    set LocalClaim.committing
                    let _ ← commitFor ctx (LeanIn.Task.Item.ofAction (owner.fail err))
                    set LocalClaim.terminal
                    return LocalClaim.terminal
                | claim => return claim
            try
              op.step (fun v ctx' => do
                -- The committed item runs the resumed continuation under this invocation's claim, so a throw
                -- from that continuation is reported once unless a nested terminal owns the settlement.
                let item : LeanIn.Task.Item :=
                  LeanIn.Task.Item.ofDeferred ctx' (fun ctx'' => do
                    try
                      (do
                        try
                          resume v ctx''
                        catch err => do
                          match ← owner.escapes.classify origin err with
                          | .opaque =>
                              -- An ordinary or user error: this invocation's claim decides its handling.
                              match ← claim.atomically do return (← get) with
                              | .terminal => pure ()
                              | .committing => throw (← owner.escapes.tagWith origin keyItem err)
                              | .reporting => throw (← owner.escapes.tagWith origin keyItem err)
                              | _ =>
                                  if ← claimReport claim then
                                    try
                                      owner.reportFault err
                                    catch reporterErr =>
                                      throw (← owner.escapes.tagWith origin keyItem reporterErr)
                                  else do
                                    -- The invocation's one report belongs to the other catch; this distinct
                                    -- error still surfaces, tagged under the resumed-item key, with no second
                                    -- report.
                                    match ← claim.atomically do return (← get) with
                                    | .reporting => throw (← owner.escapes.tagWith origin keyItem err)
                                    | _ => pure ()
                          | _ =>
                              -- A registered escape from another invocation: propagate it unchanged.
                              throw err)
                    catch err =>
                      -- The invocation's own-origin escape is taken first; a foreign-origin tag it rethrows is
                      -- restored by the per-entry outer boundary of this deferred item.
                      owner.guardItem (do
                        match ← owner.escapes.takeFor origin err with
                        | some original => throw original
                        | none => throw err))
                commitContinuation ctx' item) ctx
            catch err => do
              -- The step threw and is consumed here, in whatever step it ran: a continuation that already
              -- committed keeps the entry and gets this one fault report; a terminal-owned settlement stays
              -- silent because the queued error item or the close's closed item reports when it runs.
              match ← owner.escapes.classify origin err with
              | .opaque =>
                  let claimState ←
                    try claimTerminal err
                    catch termErr => throw (← owner.escapes.tagWith origin keyStep termErr)
                  match claimState with
                  | .committing =>
                      -- This invocation's commit or its wake threw: tag it so enclosing catches propagate it
                      -- and the boundary restores the original, without reporting or settling.
                      throw (← owner.escapes.tagWith origin keyStep err)
                  | .continuation =>
                      -- The continuation-owner reports exactly once; the resumed item's catch shares this
                      -- claim. A reporter exception is tagged so it is surfaced unchanged.
                      if ← claimReport claim then
                        try
                          owner.reportFault err
                        catch reporterErr => throw (← owner.escapes.tagWith origin keyStep reporterErr)
                      else do
                        -- The invocation's one report belongs to the other catch; this distinct error still
                        -- surfaces, tagged under the step key, with no second report.
                        match ← claim.atomically do return (← get) with
                        | .reporting => throw (← owner.escapes.tagWith origin keyStep err)
                        | _ => pure ()
                  | .reporting =>
                      throw (← owner.escapes.tagWith origin keyStep err)
                  | _ => pure ()
              | _ =>
                  -- A registered escape from another invocation: propagate it unchanged.
                  throw err⟩

end Local

/-- The generated machine `run` shape, with the executor's inject supplied by the shell. -/
abbrev Runner (Req Res : Type) :=
  (LeanIn.Task.Item → BaseIO Unit) → Accepted (Request Req) → LeanIn.Async.Completion Res → IO Unit

/-- A handler: a compiled machine's runner, or the `IO` bridge, on the **shared-resume** path. The structure
has this one field and no others, so both `{ run := f }` and `⟨f⟩` construct it; the affine path is a
`LocalHandler`, which only `Service.newLocal` accepts. The local-aware shared-resume route is the distinct
`HandlerWithLocal` (`Handler.machineWithLocal` / `Service.newWithLocal`), so this one-field shape and both
constructors stay source-compatible. -/
structure Handler (Req Res : Type) where
  /-- Run one entry. Non-affine: a continuation of the handler resumes on whichever carrier completes its
  pending computation. -/
  run : Runner Req Res

/-- **A local-aware handler on the shared-resume path.** Its body receives the entry's accept
`LeanIn.Task.Local` (carried into the firing step's context) together with the executor's inject (`Runner`'s
first argument), the accepted request and the completion; it resumes on whichever carrier completes its pending
computation, like `Handler`. Kept distinct from the one-field `Handler` so ordinary `{ run := f }` and `⟨f⟩`
construction remains unchanged. -/
structure HandlerWithLocal (Req Res : Type) where
  /-- Run one entry with the entry's accept `Local`. -/
  runWithLocal : LeanIn.Task.Local → Runner Req Res

/-- **A handler on the affine path.** The body is handed the entry's capability when it fires and resumes its
own continuations through `Local.onOwner`, so they stay on that carrier. Built by `Handler.machineLocal` and
accepted by `Service.newLocal`; a `Handler` is not this type, so a caller chooses the route by choosing the
type rather than a flag. -/
structure LocalHandler (Req Res : Type) where
  /-- Run one entry with the capability minted from that entry's first fired step. -/
  run : Local → Runner Req Res

namespace Handler

/-- **A compiled machine handler on the shared-resume path.** `f` calls the machine's generated `run`, passing
the shell's inject and closing over the carried value and parameters; the machine's `Completion.done`/`fail`
are the shell's. Its own continuations resume on whichever thread completes its pending computations, which is
why this route is not affine; `Handler.machineLocal` is. This ordinary route carries no entry `Local`: a
compiled machine's public `run` seeds `{}`, so use `Handler.machineWithLocal` with `Service.newWithLocal` when
an awaited operation must observe the entry firing `Local`. -/
def machine (f : Runner Req Res) : Handler Req Res := ⟨f⟩

/-- **A local-aware compiled machine handler on the shared-resume path.** `f` receives the entry firing step's
ambient `Local` and builds the runner from it — typically closing over a compiled machine's generated internal
runner (`runWithAbort c local params done AbortDestination.unscoped`) so the hidden local seeds its state and
awaited ops, or running a hand-written `Task.Async` under the supplied local. Build it into a `Service` with
`Service.newWithLocal`; ordinary `Handler.machine`/`Handler.io` and `Service.new` stay default-empty. -/
def machineWithLocal (f : LeanIn.Task.Local → Runner Req Res) : HandlerWithLocal Req Res := ⟨f⟩

/-- **A compiled machine handler on the affine path.** The body is handed the capability the shell minted from
the entry's first fired step, and awaits through `LeanIn.Async.awaitOp push (Local.onOwner l op)` so that its
own continuations are delivered to that carrier. The result is a `LocalHandler`: `Service.newLocal` accepts it
and the ordinary `Service.new` does not. -/
def machineLocal (f : Local → Runner Req Res) : LocalHandler Req Res := ⟨f⟩

/-- **The `IO` compatibility bridge.** The action runs as the body of the entry's first executor step, blocking
the carrier that fires it until it returns: on the dispatcher's carrier the dispatch loop takes no further handoff
until it returns, so admission backs up behind the dispatch queue's capacity, and a carrier that runs a stolen,
displaced entry blocks on it too. It is not interrupted by cancellation; a successful `Entry.cancel` settles the
entry's unit immediately, so drain may return while this synchronous action is still running. A thrown `IO.Error`
is delivered to the handler's failure channel. This ordinary route carries no entry `Local`: use
`Handler.machineWithLocal` with `Service.newWithLocal` when a handler must observe the entry firing `Local`. -/
def io (f : Accepted (Request Req) → IO Res) : Handler Req Res :=
  ⟨fun _push acc done => do
    let r : Except IO.Error Res ←
      try
        pure (.ok (← f acc))
      catch e =>
        pure (.error e)
    match r with
    | .ok v => done.done v
    | .error e => done.fail e⟩

end Handler

/-- The same body on the shared-resume route: a capability built outside the runtime records the service's
shared inject, so the body's `Local.onOwner` delivers through it. It is what the core `Service` of a
`LocalService` holds, and never what that service's entries run through. -/
private def LocalHandler.shared {Req Res : Type} (h : LocalHandler Req Res) : Handler Req Res :=
  ⟨fun push acc done => h.run (Local.ofPush push) push acc done⟩

/-- **The service shell.** Created by `new` or `newWithLocal`; `accept` submits a request, `drain` stops
accepting and waits for every accepted handler and its publication, and `Entry.cancel` retires one accepted
entry early. -/
structure Service (Req Res ε : Type) where
  /-- The ordinary one-field handler. Entries use this runner when `handlerWithLocal` is `none`; its
  continuations resume on whichever carrier completes the pending computation. -/
  handler : Handler Req Res
  /-- The additive local-aware handler route, set by `Service.newWithLocal`: when present, entries pass the
  accepting step's `Local` (carried into the firing step's context) to `runWithLocal`. `Service.new` leaves it
  `none`. -/
  handlerWithLocal : Option (HandlerWithLocal Req Res) := none
  publish : Res → LeanIn.Task.EAsync ε Unit
  onFault : Fault ε → IO Unit
  push : LeanIn.Task.Item → BaseIO Unit
  accepted : LeanIn.Task.Sync.Channel (Handoff Req)
  pending : LeanIn.Task.Sync.WaitGroup
  ids : IO.Ref Nat
  /-- Whether the dispatcher was started, so `accept` and `start` together start exactly one. -/
  started : IO.Ref Bool
  /-- The service's drain gate: admission and counted settlement for every accepted entry. -/
  gate : LeanIn.Runtime.Drain

/-- Complete one claimed settlement's physical work: done-count the wait-group unit and settle the entry's
drain ticket once. The caller has already established that the matching `add` and ticket installation ran. -/
private def completeEntrySettle {Req Res ε : Type} (s : Service Req Res ε)
    (ticket? : Option LeanIn.Runtime.Drain.Ticket) : IO Unit := do
  LeanIn.Task.Sync.WaitGroup.done s.pending
  match ticket? with
  | some ticket =>
      let _ ← LeanIn.Runtime.Drain.Ticket.settle ticket
      pure ()
  | none => pure ()

/-- Install an admitted entry's drain ticket after its wait-group unit was added, and perform a settlement
that was claimed before this arming step exactly once. -/
private def armEntry {Req Res ε : Type} (s : Service Req Res ε) (e : Entry)
    (ticket : LeanIn.Runtime.Drain.Ticket) : IO Unit := do
  let pending ← e.link.atomically do
    let link ← get
    if link.pendingDone then
      set { link with ready := true, pendingDone := false, ticket := none }
      return true
    else
      set { link with ready := true, ticket := some ticket }
      return false
  if pending then
    completeEntrySettle s (some ticket)

/-- **Settle one entry exactly once.** The first of handler completion, publication completion, failure, or
cancellation settles; every later attempt is ignored. The wait-group unit added by `accept` is done here together
with the entry's drain-ticket settlement. A settlement claimed before `accept` armed the entry stays pending
until arming performs both once. -/
private def settle {Req Res ε : Type} (s : Service Req Res ε) (e : Entry) : IO Bool := do
  let claim ← e.state.modifyGet fun st =>
    if st.settled then (false, st) else (true, { st with settled := true })
  if !claim then return false
  let todo? ← e.link.atomically do
    let link ← get
    if link.ready then
      set { link with ticket := none }
      return some link.ticket
    else
      set { link with pendingDone := true }
      return none
  match todo? with
  | some ticket? => completeEntrySettle s ticket?
  | none => pure ()
  return true

/-- **Cancel an accepted entry.** Succeeds only while the handler is running: the unit is settled immediately
(so drain no longer waits for it), the stop handle is resolved with `()`, and a stop-aware operation returns.
Returns `false` once the answer is being published or the entry has finished; an answer already going out
cannot be withdrawn. -/
def Entry.cancel {Req Res ε : Type} (s : Service Req Res ε) (e : Entry) : IO Bool := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .running => (true, { st with phase := .cancelled })
    | _ => (false, st)
  if !claim then return false
  LeanIn.Task.Task.cancel e.stop s.push ()
  let _ ← settle s e
  return true

/-- A handler failure: the fault is reported and the unit settled without any answer. A completion for an entry
that was cancelled (or already finished) is dropped. -/
private def finishFail {Req Res ε : Type} (s : Service Req Res ε) (e : Entry) (err : IO.Error) : IO Unit := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .running => (true, { st with phase := .done })
    | _ => (false, st)
  if !claim then return
  let _ ← settle s e
  s.onFault (.handler err)

/-- A publication completion: claim the publishing phase exactly once, settle the accepted unit, and report a
publication failure. A completion that arrives after the entry was settled another way — the owner executor's
closed terminal — is ignored. -/
private def finishPublish {Req Res ε : Type} (s : Service Req Res ε) (e : Entry)
    (r : Except ε Unit) : IO Unit := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .publishing => (true, { st with phase := .done })
    | _ => (false, st)
  if !claim then return
  let _ ← settle s e
  match r with
  | .ok () => pure ()
  | .error err => s.onFault (.publish err)

/-- **The owner executor's closed terminal for a publishing entry.** Claims the publishing phase exactly once,
settles the accepted unit, and reports the closure on the fault channel; a publication completion that still
arrives later is ignored. This is the one settlement of a result the stopped carrier can no longer deliver, so
drain stops waiting for it. -/
private def finishPublishFail {Req Res ε : Type} (s : Service Req Res ε) (e : Entry)
    (err : IO.Error) : IO Unit := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .publishing => (true, { st with phase := .done })
    | _ => (false, st)
  if !claim then return
  let _ ← settle s e
  s.onFault (.handler err)

/-- A handler result: claim the publishing phase, then route the publication's result through the entry's owner-stop registration. `stop` is the firing step's capability, captured when the dispatcher started the
entry, and `localCtx` is the entry's accept `Local` (carried into the firing step's context). With a capability,
a close either queues the
result on the owner's lane or leaves the stop section's closed terminal as the entry's one settlement, and the
publication's own internal awaits keep the shared route they have always had with the publication step context
carrying `localCtx`, while only its result is routed through the registration. A step without a capability is
genuinely synthetic here: `runEntry` refuses one that names an executor before any handler body runs, and the
synthetic context keeps the shared publication route and carries `localCtx` (the synthetic default `{}` when no
entry local was installed). A synchronous failure there settles through the same terminal when the completion
has not run yet — its phase is already `.publishing` — while a throw from the completion's own reporting after
it started is surfaced to its caller rather than replaced by a second terminal. A result for a cancelled entry
is dropped. On the capability path, a synchronous failure before the result callback runs retires the
registration and settles the entry as a publish-phase failure, while a throw after the callback has started is
surfaced to its caller rather than replaced by a second terminal. -/
private def finishOk {Req Res ε : Type} (s : Service Req Res ε) (e : Entry)
    (stop : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item))
    (localCtx : LeanIn.Task.Local) (res : Res) : IO Unit := do
  let claim ← e.state.modifyGet fun st =>
    match st.phase with
    | .running => (true, { st with phase := .publishing })
    | _ => (false, st)
  if !claim then return
  match stop with
  | none =>
      -- No capability: `runEntry` has already refused a step that names an executor, so this is a context
      -- built outside the runtime. Keep the shared publication route, with the result still claimed once by
      -- `finishPublish`. A synchronous setup failure has no registration to retire and no shared route that
      -- could observe its result, so it settles through the same terminal the capability path uses; the phase
      -- is already `.publishing`, so this terminal — not a later completion — done-counts the unit.
      let callbackStarted ← IO.mkRef false
      try
        -- Build the same direct/unbound publication context as `LeanIn.Async.awaitOp` and install the entry
        -- firing local, preserving direct-caller raw-throw propagation and the existing try/catch semantics.
        let cancel ← LeanIn.Task.Cancel.new
        let pubCtx : LeanIn.Task.Ctx :=
          { LeanIn.Task.Ctx.unbound cancel s.push with «local» := localCtx }
        (s.publish res).step (fun r _ => do
          -- Mark before `finishPublish` claims the phase: a throw from the completion's own reporting after
          -- that claim belongs to its caller, not to a second terminal here. An asynchronous completion runs
          -- after this section and is not caught by it.
          callbackStarted.set true
          finishPublish s e r) pubCtx
      catch err =>
        if ← callbackStarted.get then
          -- The completion already ran; its terminal is not ours to replace, so surface the throw.
          throw err
        else
          finishPublishFail s e err
  | some stop =>
      -- The closed settlement, placed by the stop section if it takes the registration before the result is
      -- committed: it claims the publishing phase, settles the unit, and reports the closure.
      let closed : LeanIn.Task.Item :=
        LeanIn.Task.Item.ofAction (finishPublishFail s e publishClosedError)
      match ← LeanIn.Sched.Executor.OwnerStop.register stop closed with
      | none =>
          -- The close already took its registrations: no owner lane is left for the result, so settle the
          -- entry now and do not start the publication.
          finishPublishFail s e publishClosedError
      | some id =>
          -- The publication's own step context: a mixed computation has no carrier, so its internal awaits
          -- keep the shared route the service has always given them and carry the entry firing local. Its
          -- result is ours, committed through the registration above; the closed item is the other
          -- settlement the runtime may select.
          let cancel ← LeanIn.Task.Cancel.new
          let ctx : LeanIn.Task.Ctx :=
            { cancel := cancel
              resume := s.push
              routeAt := fun _ => s.push
              resumeShared := s.push
              ownerWake := none
              executorToken := none
              «local» := localCtx }
          let callbackStarted ← IO.mkRef false
          try
            (s.publish res).step (fun r _ => do
              -- Mark before the callback body runs: once the result is being committed, a throw belongs to its
              -- caller, not to a setup-failure terminal that would retire the registration under it.
              callbackStarted.set true
              -- One arbitration: an accepted commit retires the hook and queues the publication's completion;
              -- a refused commit means the close already took the registration and its closed item settles
              -- this entry, so nothing is appended here.
              let item : LeanIn.Task.Item :=
                LeanIn.Task.Item.ofAction (finishPublish s e r)
              let _ ← LeanIn.Sched.Executor.OwnerStop.commit stop id item
              pure ()) ctx
          catch err =>
            if ← callbackStarted.get then
              -- The result callback already ran; the commit's arbitration is its terminal, so surface the throw
              -- without cancelling the registration or queueing a second one.
              throw err
            else do
              -- The publication failed its own setup before settling: retire the registration, then settle the
              -- entry as a publish-phase failure. The phase is already `.publishing`, so this terminal — not a
              -- later completion — is what done-counts the unit.
              LeanIn.Sched.Executor.OwnerStop.cancel stop id
              finishPublishFail s e err

/-- The ordinary launcher: when the service carries a `HandlerWithLocal` (`Service.newWithLocal`), the
handler's local-aware runner receives the entry firing step's ambient `Local` (the accepting step's local,
carried through the entry's `Handoff`); otherwise the one-field `Handler.run` runs unchanged and ignores the
firing context (so `Handler.machine`/`Handler.io` and `Service.new` keep their default-empty behavior). An entry
accepted from a synthetic/unbound context carries the default empty `{}` local. -/
private def legacyLaunch {Req Res ε : Type} (s : Service Req Res ε) :
    LeanIn.Task.Ctx → EscapeTable → Runner Req Res :=
  fun ctx _ =>
    match s.handlerWithLocal with
    | some h => h.runWithLocal ctx.«local»
    | none => s.handler.run

/-- The affine launcher: the entry's `Local` is minted from the firing step's recorded owner
(`Ctx.ownerWake?`) — the carrier's foreign-safe pinned-lane push — and, for a step the runtime built, from that
step's owner-stop capability (`Ctx.ownerStop`) together with the runner's `Completion.fail`. `Local.onOwner`
registers a closed item under that capability before an awaited operation starts and commits the continuation
through the same registration, so an owner executor that closes admission before the continuation is delivered
fails the accepted entry through its own failure channel and settles its unit: there is no fallback route once
the close has taken the registration — the delivery was for that carrier — and the operation is never started
without that settlement.

A runtime-shaped step is guaranteed to carry the capability: `runEntry` refuses one that names an executor but
carries none before either launcher runs a handler body. Only a context built outside the runtime records no
owner and no executor identity, and it keeps the synthetic/shared capability: the plain push, which still
delivers the item but promises no carrier and no close settlement.

An exception thrown by a fault reporter or by an `OwnerStop.commit`/wake is tagged at its invocation, so every
enclosing catch propagates it unchanged and only the boundary restores the exact original instead of reporting
or settling it again. -/
private def localLaunch {Req Res ε : Type} (s : Service Req Res ε) (h : LocalHandler Req Res) :
    LeanIn.Task.Ctx → EscapeTable → Runner Req Res :=
  fun ctx escapes =>
    let guardItem : IO Unit → IO Unit := fun act => escapes.guardItem act
    let push : LeanIn.Task.Item → BaseIO Unit :=
      match ctx.ownerWake? with
      | some wake =>
          fun it => do
            match ← wake it with
            | .accepted => pure ()
            | .refused  => pure ()
      | none => s.push
    fun inject acc completion =>
      match ctx.ownerStop with
      | some stop =>
          h.run (Local.ofOwner push stop completion.fail (fun err => s.onFault (.handler err)) escapes
            guardItem) inject acc completion
      | none => h.run (Local.ofPush push) inject acc completion

/-- One handler machine on the carrier that fires this entry's first step — best effort, never a chosen worker.
Initial placement is the dispatcher's carrier, but the entry can leave it before firing: a later spawn displaces
the occupied LIFO slot into that worker's ring, where a thief may steal it, or the slot's LIFO allowance is spent
and flushes it to the shared inject, where another carrier's ordinary take may pick it up. `launch` starts the
handler body, and the machine may suspend while its completion callbacks settle the entry.

A step that names an executor (`Ctx.executorToken`) but carries no owner-stop capability is refused here,
before either launcher runs a handler body: no registration could settle the accepted entry when that executor
closes, so the entry is failed through its existing completion channel. A synthetic context that records neither
is supported and keeps its launcher's shared path.

`Local.onOwner` consumes a step's throw inside the step itself, and a committed continuation item consumes a
throw from the resumed continuation, so this catch is the fallback for a non-local exception. With no
completion started and no local exception in flight, the entry is settled here as a handler failure; a tagged
escape raised by a local fault reporter or `OwnerStop.commit`/wake is unwrapped here and its exact original
surfaced instead of being reported or settled again. -/
private def runEntry {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → EscapeTable → Runner Req Res) (acc : Accepted (Request Req))
    (e : Entry) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
    let escapes ← EscapeTable.new
    -- Whether the handler has reached its completion channel. A throw before that point is the handler's own
    -- setup failure and the shell settles it; a throw after the completion started (a reporter or a post-done
    -- handler throw) belongs to its caller and is surfaced rather than replaced by a second terminal.
    let completionStarted ← IO.mkRef false
    let completion : LeanIn.Async.Completion Res :=
      { done := fun res => do
          completionStarted.set true
          finishOk s e ctx.ownerStop ctx.«local» res
        fail := fun err => do
          completionStarted.set true
          finishFail s e err }
    if ctx.executorToken.isSome && ctx.ownerStop.isNone then
      -- A step the runtime built names an executor but carries no owner-stop capability: no registration could
      -- settle the accepted entry when that executor closes, so fail it here, before either launcher runs a
      -- handler body. A synthetic context that records neither keeps its launcher's shared path.
      completion.fail entryNoCapabilityError
    else
      -- A handler's own runner can throw before it registers a completion (an `IO` leaf in its first step, a
      -- malformed machine). The shell is the boundary: settle the entry and report it rather than leaving the
      -- accepted unit stranded and the failure observed by nobody. A local step's own throw is consumed in
      -- `Local.onOwner` or its committed continuation item, so what reaches here is a non-local exception,
      -- unless a local reporter or commit/wake exception is already propagating.
      try
        launch ctx escapes s.push acc completion
      catch err =>
        match ← escapes.takeAny err with
        | some original =>
          -- A local reporter or commit/wake escape reached the entry-level final boundary: expose its exact
          -- original.
          throw original
        | none =>
            if ← completionStarted.get then
              throw err
            else
              finishFail s e err
    k () ctx⟩

/-- The dispatcher: one handler machine per accepted request, until the channel is closed and drained. Each entry
is spawned through the receiving step's local route and first occupies that carrier's LIFO slot; if it remains
there when the LIFO allowance is exhausted, the executor flushes it to the shared inject, where another carrier
may take it. A later spawn may instead displace it into the ring for a thief to steal. Placement is best effort,
never a worker choice. `launch` is the route the owning service dispatches through, so both services share this
loop. -/
private partial def loop {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → EscapeTable → Runner Req Res) : LeanIn.Task.Async Unit := do
  match ← LeanIn.Task.Sync.Channel.recv s.accepted with
  | .value h =>
      let _ ← LeanIn.Task.Async.spawn
        (LeanIn.Task.Async.withLocal h.«local» (runEntry s launch h.accepted h.entry))
      loop s launch
  | .closed => return ()
  | .empty =>
      -- A blocking receive reports only `.value` or `.closed`; reaching `empty` means the primitive changed
      -- under this shell. Fail loudly rather than spin the dispatcher.
      LeanIn.Task.Async.ofIO
        (throw (IO.userError "Service.loop: a blocking receive reported an empty open channel"))

/-- The lifecycle body of `start`, parameterized by the route the dispatcher dispatches through: the
dispatcher is spawned exactly once, and a later call reports that it is already running. -/
private def startWith {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → EscapeTable → Runner Req Res) :
    LeanIn.Task.Async (Option (LeanIn.Task.Task Unit)) := do
  let first ← LeanIn.Task.Async.ofIO
    (s.started.modifyGet fun b => if b then (false, b) else (true, true))
  if first then
    let h ← LeanIn.Task.Async.spawn (loop s launch)
    return some h
  else return none

/-- What an accept did: the entry that can be cancelled, a refusal because the dispatch queue is full, or a
refusal because the service is draining. -/
inductive AcceptResult where
  | accepted (entry : Entry)
  | full
  | closed

/-- The lifecycle body of `accept`, parameterized by the route the dispatcher dispatches through. -/
private def acceptWith {Req Res ε : Type} (s : Service Req Res ε)
    (launch : LeanIn.Task.Ctx → EscapeTable → Runner Req Res) (req : Req) : LeanIn.Task.Async AcceptResult := do
  let entryLocal ← LeanIn.Task.Async.local
  let built ← LeanIn.Task.Async.ofIO do
    let id ← s.ids.modifyGet fun n => (n, n + 1)
    let cell ← LeanIn.Task.Join.new (α := Unit)
    let token ← LeanIn.Task.Cancel.new
    let stop : LeanIn.Task.Task Unit := ⟨cell, token⟩
    let state ← IO.mkRef ({} : EntryState)
    let link ← Std.Mutex.new ({} : EntryLink)
    let entry : Entry := ⟨id, stop, state, link⟩
    let accepted : Accepted (Request Req) := ⟨{ payload := req, stop := stop }⟩
    return (entry, { entry := entry, accepted := accepted, «local» := entryLocal })
  let entry := built.1
  match ← LeanIn.Task.Async.ofIO
      (LeanIn.Runtime.Drain.admit s.gate (do
        let _ ← Entry.cancel s entry
        pure ())) with
  | .refused =>
      return .closed
  | .accepted ticket =>
      let sendResult ← LeanIn.Task.Async.ofIO do
        LeanIn.Task.Sync.WaitGroup.add s.pending
        armEntry s entry ticket
        LeanIn.Task.Sync.Channel.trySend s.accepted built.2 s.push
      match sendResult with
      | .sent =>
          let _ ← startWith s launch
          return .accepted entry
      | .closed =>
          LeanIn.Task.Async.ofIO do
            entry.state.set { phase := .cancelled }
            let _ ← settle s entry
          return .closed
      | .full =>
          LeanIn.Task.Async.ofIO do
            entry.state.set { phase := .cancelled }
            let _ ← settle s entry
          return .full

/-- **Start the dispatcher**, exactly once. Returns the dispatcher's handle the first time and `none` after;
`accept` starts it too, so a caller never has to. The handle resolves after `drain` closes the channel and the
dispatcher has drained it. Cancelling the handle stops the dispatcher from taking further handoffs but does not
settle entries already queued: drain would then wait for work no one starts, so cancel it only once nothing is
accepted. This is the ordinary service's shared-resume dispatcher; a `LocalService` starts its own through
`LocalService.start`. -/
def start {Req Res ε : Type} (s : Service Req Res ε) :
    LeanIn.Task.Async (Option (LeanIn.Task.Task Unit)) :=
  startWith s (legacyLaunch s)

/-- **Accept a request.** The unit is counted before the handoff, so a queued request is outstanding work. The
accepting step's ambient `LeanIn.Task.Local` is recorded with the handoff and installed as the entry firing
step's local. The handoff is a non-parking send: a full dispatch queue reports `full` and a draining service
reports `closed`, and both roll the unit back. Neither path suspends between counting and the handoff, so a
cancelled accepting computation cannot leave a counted request that was never handed over. A successful accept
starts the dispatcher if it is not running. This is the ordinary service's shared-resume path; a `LocalService`
accepts its own through `LocalService.accept`. -/
def accept {Req Res ε : Type} (s : Service Req Res ε) (req : Req) : LeanIn.Task.Async AcceptResult :=
  acceptWith s (legacyLaunch s) req

/-- Build a service. `cap` is the dispatch channel's capacity; zero is refused by the channel. `publish` is the
response publication, counted with the handler that produced its result; `onFault` receives handler and
publication failures. Every entry runs on the shared-resume path through `handler.run` with no entry `Local`
(`handlerWithLocal` stays `none`); build a `Handler.machineWithLocal` handler into a service with
`Service.newWithLocal` when a handler must observe the entry firing `Local`. A body that must resume on its own
carrier is an affine handler, built into a `LocalService` by `Service.newLocal`. -/
def new {Req Res ε : Type} (handler : Handler Req Res)
    (publish : Res → LeanIn.Task.EAsync ε Unit) (onFault : Fault ε → IO Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) (cap : Nat) : IO (Service Req Res ε) := do
  return {
    handler := handler
    publish := publish
    onFault := onFault
    push := push
    accepted := ← LeanIn.Task.Sync.Channel.new (Handoff Req) cap
    pending := ← LeanIn.Task.Sync.WaitGroup.new
    ids := ← IO.mkRef 0
    started := ← IO.mkRef false
    gate := ← LeanIn.Runtime.Drain.new }

/-- **Build a service with a local-aware shared-resume handler.** Like `Service.new`, but the handler is a
`HandlerWithLocal` (`Handler.machineWithLocal`): every entry's runner receives the accepting step's ambient
`LeanIn.Task.Local` (carried into the entry firing step's context), and the publication step context carries
the same local. The `handler` field holds a
default-empty wrapper (`{}` local) for the shared-resume shape, while `handlerWithLocal` carries the local-aware
route; ordinary `Service.new` and `Handler.machine`/`Handler.io` stay default-empty. -/
def newWithLocal {Req Res ε : Type} (handler : HandlerWithLocal Req Res)
    (publish : Res → LeanIn.Task.EAsync ε Unit) (onFault : Fault ε → IO Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) (cap : Nat) : IO (Service Req Res ε) := do
  let wrapper : Handler Req Res :=
    { run := fun p acc done => handler.runWithLocal {} p acc done }
  let s ← new wrapper publish onFault push cap
  return { s with handlerWithLocal := some handler }

/-- **Drain.** Stop accepting, let the dispatcher process what was already queued, and wait until every
accepted handler and every response publication has finished. An entry cancelled before its answer was
published is already settled, so drain does not wait for it. -/
def drain {Req Res ε : Type} (s : Service Req Res ε) : LeanIn.Task.Async Unit := do
  LeanIn.Task.Async.ofIO (LeanIn.Runtime.Drain.stopAccepting s.gate)
  LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close s.accepted)
  LeanIn.Task.Sync.WaitGroup.wait s.pending

/-- **Drain under an explicit policy.** Stop admission, close the accepted dispatch channel so the dispatcher
drains already-queued handoffs, and close the service's drain gate with `policy`. The first call claims the
policy and every later call awaits the same report. A `.cancelAfter` or `.abort` deadline requests cancellation
of each still-running entry through `Entry.cancel`, which resolves its stop handle and settles it
immediately; an entry whose answer is already being published is not withdrawn and keeps the close waiting
until its publication completes. -/
def drainWith {Req Res ε : Type} (s : Service Req Res ε)
    (policy : LeanIn.Runtime.Drain.Policy) : LeanIn.Task.Async LeanIn.Runtime.Drain.Report := do
  LeanIn.Task.Async.ofIO (LeanIn.Runtime.Drain.stopAccepting s.gate)
  LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close s.accepted)
  LeanIn.Runtime.Drain.close s.gate policy

/-- The outstanding accepted units, for a diagnostic or a drain decision. Never parks. -/
def outstanding {Req Res ε : Type} (s : Service Req Res ε) : IO Nat :=
  LeanIn.Task.Sync.WaitGroup.pending s.pending

/-- The affine service's private implementation: the ordinary `Service` that holds the lifecycle, and the
`LocalHandler` its entries run. -/
private structure LocalServiceImpl (Req Res ε : Type) where
  /-- The accepted-entry lifecycle shared with an ordinary `Service`. -/
  core : Service Req Res ε
  /-- The affine body every entry of this service runs. -/
  handler : LocalHandler Req Res

namespace LocalService

/-- The affine service's private spec: the type a `LocalService` has, and the conversions between that type and
the implementation. -/
private structure Spec (Req Res ε : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap an implementation `Service.newLocal` built. -/
  ofImpl : LocalServiceImpl Req Res ε → ty
  /-- Unwrap a value for the lifecycle operations. -/
  toImpl : ty → LocalServiceImpl Req Res ε

private def specImpl (Req Res ε : Type) : Spec Req Res ε where
  ty := LocalServiceImpl Req Res ε
  ofImpl := id
  toImpl := id

private opaque spec (Req Res ε : Type) : Spec Req Res ε := specImpl Req Res ε

end LocalService

/-- **The affine service.** Every entry runs through the `LocalHandler`, with the capability minted from the
entry's first fired step, while the dispatch channel, the outstanding count, the entry ids and the dispatcher
flag are the ordinary `Service`'s: the lifecycle is one implementation, and this type is distinct from `Service`,
so accepting or starting through it cannot fall back to the shared-resume route by accident. Built by
`Service.newLocal`.

The type is the private spec's, so it has no public eliminator: a `cases` or recursor over a `LocalService`
reaches neither the core `Service` nor the `LocalHandler`, and the lifecycle operations below are its whole public
interface. -/
def LocalService (Req Res ε : Type) : Type := (LocalService.spec Req Res ε).ty

namespace LocalService

/-- Wrap an implementation `Service.newLocal` built; private, so this file is its only caller. -/
private def ofImpl {Req Res ε : Type} (impl : LocalServiceImpl Req Res ε) : LocalService Req Res ε :=
  (LocalService.spec Req Res ε).ofImpl impl

/-- The implementation a lifecycle operation runs on; private, for this file's operations. -/
private def toImpl {Req Res ε : Type} (s : LocalService Req Res ε) : LocalServiceImpl Req Res ε :=
  (LocalService.spec Req Res ε).toImpl s

/-- **Accept a request** on the affine path: `Service.accept`'s lifecycle with the entry's handler body run
through the `LocalHandler`. -/
def accept {Req Res ε : Type} (s : LocalService Req Res ε) (req : Req) :
    LeanIn.Task.Async AcceptResult :=
  let impl := toImpl s
  acceptWith impl.core (localLaunch impl.core impl.handler) req

/-- **Start the dispatcher**, exactly once, dispatching every entry through the `LocalHandler`. -/
def start {Req Res ε : Type} (s : LocalService Req Res ε) :
    LeanIn.Task.Async (Option (LeanIn.Task.Task Unit)) :=
  let impl := toImpl s
  startWith impl.core (localLaunch impl.core impl.handler)

/-- **Drain** the affine service: the shared `Service.drain` on the lifecycle it was built on. -/
def drain {Req Res ε : Type} (s : LocalService Req Res ε) : LeanIn.Task.Async Unit :=
  Service.drain (toImpl s).core

/-- **Drain under an explicit policy**: `Service.drainWith` on the lifecycle the affine service was built on. -/
def drainWith {Req Res ε : Type} (s : LocalService Req Res ε)
    (policy : LeanIn.Runtime.Drain.Policy) : LeanIn.Task.Async LeanIn.Runtime.Drain.Report :=
  Service.drainWith (toImpl s).core policy

/-- The outstanding accepted units, for a diagnostic or a drain decision. Never parks. -/
def outstanding {Req Res ε : Type} (s : LocalService Req Res ε) : IO Nat :=
  Service.outstanding (toImpl s).core

/-- **Cancel an accepted entry** of the affine service: `Entry.cancel` on the shared lifecycle, so the unit is
settled immediately, the stop handle is resolved, and an answer already being published cannot be withdrawn. -/
def cancel {Req Res ε : Type} (s : LocalService Req Res ε) (e : Entry) : IO Bool :=
  Entry.cancel (toImpl s).core e

end LocalService

/-- **Build an affine service.** The arguments are `Service.new`'s, with a `LocalHandler` in place of the
`Handler` — the same capacity, publication, fault channel, inject and lifecycle. Every entry's body is run with
the capability minted from that entry's first fired step, so a body that resumes through `Local.onOwner` keeps its
continuations on the entry's carrier. The core `Service` holds the handler's shared-resume form, which no entry of
this service runs. -/
def newLocal {Req Res ε : Type} (handler : LocalHandler Req Res)
    (publish : Res → LeanIn.Task.EAsync ε Unit) (onFault : Fault ε → IO Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) (cap : Nat) : IO (LocalService Req Res ε) := do
  let core ← new handler.shared publish onFault push cap
  return LocalService.ofImpl ⟨core, handler⟩

end LeanIn.Async.Service

end

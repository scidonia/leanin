module

public import Std
public import LeanIn.Task.Basic
public import LeanIn.Task.Error


public import Std.Sync.Mutex
public section
/-!
# A `JoinSet`

A set of spawned computations awaited as a group and drained, shaped like Tokio's `JoinSet`: `spawn` starts a
member and keeps its handle, or returns a typed `IO.Error` failure once the set is closed,
`joinNext`/`tryJoinNext` return one settled member, `joinAll` returns every remaining result, on the normal path,
`abortAll` requests cancellation of every current member, and `shutdown` closes the set, takes its membership,
and on the normal path cancels exactly those members and waits for them to finish. It sits at the same layer as
`Task.Registry`: a member is a computation and every operation here is a step of a computation (or, for
`abortAll`/`tryJoinNext`, an `IO` action a step can run), and the set holds no executor state or leaf
registration. It is a separate structure, not a reuse of `Task.Registry`: the registry stores handles and its
`drain` only takes and awaits them, whereas a join set's `shutdown` must hold the closed bit and each member's
captured cancel push route beside the membership under the same lock, so one critical section decides the exact
members it closes over, and the cancellation through those routes and the await then run outside that lock.

**Membership is a `List` under one `Std.Mutex`, newest first, beside the set's closed flag, and it is
unbounded.** Each entry is the member's handle together with the **public shared push** (`Ctx.resumeShared`)
captured at that member's spawn step. The push is what makes `abortAll` an `IO` action: `Task.cancel` settles a
cancelled member's cell through a route, and a cancellation issued from a `Scope.onExit` action runs on whichever
thread runs the scope's exit, which owns no carrier queue. `Ctx.resumeShared` is the public route for a delivery
made from such a thread — it is not `Cancel.set` alone, and no route is read from a worker the cancelling thread
does not own.

**Policy-free.** A member's failure stays in its value. Nothing here cancels a sibling when one member fails,
and nothing here turns a member's failure into the set's failure: `joinNext`, `tryJoinNext` and `joinAll` return
the `Except` the member produced, and a caller that wants fail-fast writes that loop itself (see below). The
public task and cancellation protocol is unchanged: `spawn` uses the ordinary `Async.spawn`, whose fresh token is
independent of the parent's, so cancelling a parent computation does not stop a member.

**No ordering among completed members.** `joinNext`/`tryJoinNext` return one settled member; when several are
ready at once the selection depends on scheduling and on membership order, and no relative order among them is
promised. A caller that needs a defined order uses `joinAll`, which returns results in **spawn order**. The API
shape matches Tokio's `JoinSet`, whose `join_next` also promises no order, and the corrected task-group shape
(#127) deliberately keeps that relaxation. Strict settlement order is not observable through this layer: the set
learns that a member settled only from its handle's cell, and recording which settlement happened first would
require a generic non-root settlement observer registered at the member's spawn. No such hook is added — the task
and root layers are unchanged — so settlement order is a non-goal, not an unstated guarantee. This is an ordering
limit, separate from the identity limit: which member produced a result is the `joinNextWithId`-shaped non-goal
stated below.

**The result names no member.** `joinNext`/`tryJoinNext` return the member's `Except` and nothing that identifies
which member produced it, and every cancelled member's cell is settled with the same value, so an error's text
does not tell a cancelled member from its sibling either. A caller that needs the member's identity needs a
different operation; if that need is established, the shape would be a separate `joinNextWithId`-style call that
returns the handle's token alongside the result. No such operation is provided here, and this paragraph does not
promise one.

**Cancellation is a request, not a completion.** On the normal path, `abortAll` runs `Task.cancel` on every
member of its snapshot and returns once each request is issued. It does not remove the members, and a cancelled
member's cell settles only when its cancellation's registered cleanup reaches terminal, so `Scope.onExit scope
(JoinSet.abortAll set)` requests cancellation; it does not mean the members' cleanups finished. For that guarantee
use `Async.finally body (JoinSet.shutdown set)`: `shutdown` closes the set, takes the membership, cancels exactly
the members it took, and on its normal path returns only after every one of those handles has settled. Behavior
when a cancellation request raises a failure is not part of this contract: which members are attempted or
awaited, whether the failure is rethrown to the caller of `abortAll` or `shutdown`, and how failures across
members are grouped are all unspecified. A failure that surfaces later from asynchronous finalizer or cleanup
work is likewise outside this contract.

**Each drain has one linearization point, taken under the lock.** `abortAll` linearizes at its locked membership
snapshot: the members it requests cancellation of are exactly the members present at that point, and it removes
none of them. `shutdown` linearizes at its locked close-and-take: its cancellation set and its drain set are the
same taken list. A member is therefore never in a later worker's snapshot as well as this drain's, and every
handle `shutdown` awaits had that member's cancellation requested before the await — `shutdown` cannot hang on a
member of its own snapshot whose cell settles only on cancellation.

**`shutdown` closes the set.** One critical section under the membership lock marks the set closed and takes
every current member; that close-and-take is `shutdown`'s linearization point, and the taken list is both its
cancellation set and its drain set. A `spawn` whose registration reaches the lock before the close is in that
snapshot and is drained by the `shutdown`; a `spawn` whose registration reaches it after finds the set closed,
returns a typed `IO.Error` failure in its `Except` channel, registers no member, and runs no user code from the
spawned computation. The lock totally orders registration against the close, so a racing `spawn` is either
registered-and-drained or refused — never left in limbo. A second `shutdown` is a no-op: the set is already
closed and its membership already taken. `abortAll` never closes the set. Once closed,
the set stays empty: `joinNext` and `tryJoinNext` report `none`, `joinAll` returns `[]`, and no new member can be
registered. The set cannot be reused after `shutdown`.

**Fail-fast is a recipe, not a method.** A failure returned by `joinNext` does not cancel siblings. The explicit
recipe is: loop on `joinNext`, and on the first `.error` call `abortAll` and then `shutdown`. Combining that
with `Async.finally body (JoinSet.shutdown set)` gives the drain even when the loop itself fails.

**Liveness is not claimed.** A member that neither finishes nor is cancelled, or a cancelled member whose
registered cleanup never finishes, leaves its handle unresolved and makes `shutdown`/`joinAll` wait unbounded —
the same gap `Task.Registry.drain` states. -/

namespace LeanIn.Task

/-- The representation behind a `JoinSet`: one lock over the membership list and the set's closed flag. The
flag lives under the same lock as the membership so a `spawn`'s registration and `shutdown`'s close-and-take
share one lock and are totally ordered. Private — a caller holding a set cannot reach the mutex or the handles
through it. -/
private structure JoinSetImpl (α : Type) where
  /-- Whether the set has been closed by `shutdown`, together with the members, newest first, each with the
  shared push captured at its spawn step. -/
  state : Std.Mutex (Bool × List (Task (Except IO.Error α) × (Item → BaseIO Unit)))

/-- The operations behind a set, kept in a private spec so the public type has no public eliminator: no `cases`
or `rec` can reach the mutex or the membership behind a set. -/
private structure JoinSetSpec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : JoinSetImpl α → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → JoinSetImpl α

private def joinSetSpecImpl (α : Type) : JoinSetSpec α where
  ty := JoinSetImpl α
  ofImpl := id
  toImpl := id

private opaque joinSetSpec (α : Type) : JoinSetSpec α := joinSetSpecImpl α

/-- **A set of spawned computations**, awaited as a group. One lock over the membership list, so a spawn's
registration and a take are single critical sections and no reader sees a half-updated set.

A value of this type, not a record: the representation is the private spec above, so a holder can hand it to the
operations here but cannot construct one, read its fields, or pattern-match it. The membership and the mutex
stay an implementation detail; everything a caller needs is an operation below. -/
def JoinSet (α : Type) : Type := (joinSetSpec α).ty

private def JoinSet.ofImpl {α : Type} (s : JoinSetImpl α) : JoinSet α :=
  (joinSetSpec α).ofImpl s

private def JoinSet.toImpl {α : Type} (s : JoinSet α) : JoinSetImpl α :=
  (joinSetSpec α).toImpl s

/-- The membership-and-closed cell, for this module's own operations only. -/
private def JoinSet.state {α : Type} (s : JoinSet α) :
    Std.Mutex (Bool × List (Task (Except IO.Error α) × (Item → BaseIO Unit))) :=
  (JoinSet.toImpl s).state

/-- An empty, open set.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def JoinSet.new : IO (JoinSet α) :=
  return JoinSet.ofImpl
    ⟨← Std.Mutex.new ((false, []) :
      Bool × List (Task (Except IO.Error α) × (Item → BaseIO Unit)))⟩

/-- The membership, snapshotted under the lock and released before anything is awaited or resolved. The closed
flag is the caller's to check in the same critical section when it needs the two together. -/
private def JoinSet.snapshot (s : JoinSet α) :
    IO (List (Task (Except IO.Error α) × (Item → BaseIO Unit))) :=
  s.state.atomically (do return (← get).2)

/-- Take the whole membership, leaving the set empty but **open**: this is `joinAll`'s consume, not `shutdown`'s
close. The handles are awaited outside the lock by the caller. -/
private def JoinSet.takeAll (s : JoinSet α) :
    IO (List (Task (Except IO.Error α) × (Item → BaseIO Unit))) :=
  s.state.atomically do
    let (closed, ms) ← get
    set (closed, ([] : List (Task (Except IO.Error α) × (Item → BaseIO Unit))))
    return ms

/-- Take the member whose token has identity `id`, if it is still registered. Identity is the token's id, which
distinguishes the tokens alive at one moment — the handles a set holds. -/
private def JoinSet.take (s : JoinSet α) (id : Nat) :
    IO (Option (Task (Except IO.Error α) × (Item → BaseIO Unit))) :=
  s.state.atomically do
    let (closed, ms) ← get
    match ms.find? (fun m => m.1.token.id == id) with
    | none => return none
    | some m =>
        set (closed, ms.filter (fun m => m.1.token.id != id))
        return some m

/-- Close the set and take its membership in one critical section. A set that is already closed yields `none`:
the take is the close's linearization point, so the second caller has nothing to cancel or drain. -/
private def JoinSet.closeAndTake (s : JoinSet α) :
    IO (Option (List (Task (Except IO.Error α) × (Item → BaseIO Unit)))) :=
  s.state.atomically do
    let (closed, ms) ← get
    if closed then return none
    set (true, ([] : List (Task (Except IO.Error α) × (Item → BaseIO Unit))))
    return some ms

/-- The value a cancelled member's cell is settled with. It is a value, like every other result here, so an
awaiter reads the member's cancellation as an `Except` rather than having to observe the token. -/
private def JoinSet.cancelledValue {α : Type} : Except IO.Error α :=
  .error (.userError "JoinSet: the member was cancelled")

/-- The failure a `spawn` returns once the set is closed. -/
private def JoinSet.closedSpawnError : IO.Error :=
  .userError "JoinSet: spawn on a closed set"

/-- **Spawn a member and register it, unless the set is closed.** On an open set the member is started with its
own fresh cancellation token and the returned handle is registered in the set; the shared push captured here is
the route this member's cancellation uses. On a closed set the result is a typed `IO.Error` failure in the
`Except` channel: no member is registered and no user code from the spawned computation runs. The registration
decision — the decisive closed check together with the insert — takes the same lock as `shutdown`'s
close-and-take, so a spawn is totally ordered against the close: a registration that wins is in the shutdown's
snapshot and is drained by it, and one that loses is refused. The set cannot be reused after `shutdown`.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def JoinSet.spawn (s : JoinSet α) (a : EAsync IO.Error α) :
    EAsync IO.Error (Task (Except IO.Error α)) :=
  ⟨fun k ctx => do
    -- A set already closed must not start anything: this check is under the membership lock and returns before
    -- a release cell, wrapper, scheduling, cancellation, or await exists.
    if ← s.state.atomically do return (← get).1 then
      k (.error JoinSet.closedSpawnError) ctx
    else
      -- The wrapper's first act is to await the release cell, so a context that schedules it before the
      -- registration lock below (a shared-route context) can only park it: the user body is reached solely
      -- through the continuation the accepting path resolves.
      let release ← (Join.new : IO (Join Unit))
      let wrapped : EAsync IO.Error α :=
        ⟨fun k ctx => Join.onReady release ctx (fun _ ctx' => a.step k ctx')⟩
      (Async.spawn wrapped).step (fun h ctx' => do
        -- One critical section, shared with `closeAndTake`, decides the linearization: insert or refuse.
        let registered ← s.state.atomically do
          let (closed, ms) ← get
          if closed then return false
          set (false, (h, ctx'.resumeShared) :: ms)
          return true
        if registered then
          -- Release only after the lock: from here the handle is a registered member.
          Join.resolve release ctx'.resume ()
          k (.ok h) ctx'
        else
          -- Losing the race must not park the refusal path: the parked wrapper is cancelled without an await.
          -- The release cell is never resolved, so the wrapper's continuation cannot reach the user body, and a
          -- wrapper still queued is skipped by its now-set token.
          Task.cancel h ctx'.resumeShared (JoinSet.cancelledValue (α := α))
          k (.error JoinSet.closedSpawnError) ctx') ctx⟩

/-- Implementation note: not a public guarantee. It runs `Task.cancel` on each supplied member and returns the
first observed failure; the loop continues past a throwing cancel. The members are supplied by the caller — a
locked snapshot for `abortAll`, a locked take for `shutdown` — so the cancellation set is decided before any
cancel call runs, by the critical section that read it. The public documentation makes no promise about
cancellation-request failures; this helper's continuation past a throwing cancel and its reported-first failure
are internal coordination only. -/
private def JoinSet.cancelAllCatching {α : Type}
    (ms : List (Task (Except IO.Error α) × (Item → BaseIO Unit))) : IO (Option IO.Error) := do
  let rec go : List (Task (Except IO.Error α) × (Item → BaseIO Unit)) → Option IO.Error →
      IO (Option IO.Error)
    | [], first => pure first
    | (h, push) :: rest, first => do
        try
          Task.cancel h push (JoinSet.cancelledValue (α := α))
          go rest first
        catch e => go rest (if first.isNone then some e else first)
  go ms none

/-- **Request cancellation of every member current at one instant.** The members are snapshotted under the lock,
and that locked snapshot is the operation's linearization point: exactly those members are cancelled through the
existing `Task.cancel` with the shared push captured at each member's spawn step. The members are not removed —
this is a request, not a drain — so a cancelled member's cell settles only when its registered cleanup reaches
terminal and the member stays joinable. Behavior when a cancellation request raises a failure is not part of
this contract: which members of the snapshot are attempted, whether the failure is rethrown, and how failures
across members are grouped are all unspecified. A failure that surfaces later from asynchronous finalizer or
cleanup work is likewise outside this contract.

This is the action `Scope.onExit` can register: it runs on the scope's exiting thread and needs no carrier
route, because each member's push was captured when the member was spawned. It does **not** guarantee that the
members' cleanups have finished; `shutdown` is what waits for that. It never closes the set.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def JoinSet.abortAll (s : JoinSet α) : IO Unit := do
  let ms ← s.snapshot
  if let some e ← JoinSet.cancelAllCatching ms then throw e

/-- **Close the set, cancel exactly the members it held, and wait until every one has settled.** One critical
section marks the set closed and takes the membership; that close-and-take is the operation's linearization
point, and the taken list is its cancellation set as well as its drain set. On the normal path the members are
cancelled before they are awaited, and the await runs outside the lock, so the return means each taken member's
handle resolved — for a cancelled member, that its cancellation's registered cleanup reached terminal. The drain
is promised only on that normal path, and behavior when a cancellation request raises a failure is not part of
this contract: which taken members are attempted or awaited, whether the failure is rethrown, and how failures
across members are grouped are all unspecified. A failure that surfaces later from asynchronous finalizer or
cleanup work is likewise outside this contract. Awaiting a member that already finished costs no scheduling
round.

Because every handle it awaits had its cancellation requested first, `shutdown` cannot hang waiting on a member of
its own snapshot whose cell settles only on cancellation. The close is what makes the membership final: a `spawn`
whose registration wins the same lock before this critical section is in the snapshot and is drained here; one
that reaches the lock after it is refused with an `IO.Error`. A second `shutdown` finds the set already closed and
has nothing to take, so it returns without cancelling or awaiting anything.

Use this as the finalizer that gives the completion guarantee: `Async.finally body (JoinSet.shutdown set)`.
`abortAll` alone, as in `Scope.onExit scope (JoinSet.abortAll set)`, only requests cancellation.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def JoinSet.shutdown (s : JoinSet α) : Async Unit := ⟨fun k ctx => do
  let some ms ← s.closeAndTake | k () ctx
  let first ← JoinSet.cancelAllCatching ms
  let rec drain : List (Task (Except IO.Error α) × (Item → BaseIO Unit)) → Ctx → IO Unit
    | [], ctx' =>
        match first with
        | some e => throw e
        | none   => k () ctx'
    | (h, _) :: rest, ctx' => (Async.await h).step (fun _ ctx'' => drain rest ctx'') ctx'
  drain ms ctx⟩

/-- **Consume the remaining members and return their results in spawn order.** No member is cancelled, and no
failure affects a sibling: each member's `Except` is returned as the member produced it. The membership is taken
under the lock and awaited outside it; unlike `shutdown`, this take does not close the set, so it stays open for
later spawns. A closed set has no remaining membership, so `joinAll` returns `[]`. The drain is unbounded for a
member that never settles, as `shutdown`'s is.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def JoinSet.joinAll (s : JoinSet α) : Async (List (Except IO.Error α)) := do
  let ms ← monadLift s.takeAll
  (ms.reverse.map (fun m => m.1)).mapM Async.await

/-- The scan behind `tryJoinNext`: a snapshot, the first ready handle in membership order, and its removal. -/
private partial def JoinSet.tryJoinNextLoop (s : JoinSet α) : IO (Option (Except IO.Error α)) := do
  let ms ← s.snapshot
  let rec scan : List (Task (Except IO.Error α) × (Item → BaseIO Unit)) →
      IO (Option (Task (Except IO.Error α)))
    | [] => pure none
    | (h, _) :: rest => do
        match ← h.cell.value? with
        | some _ => pure (some h)
        | none   => scan rest
  match ← scan ms with
  | none => pure none
  | some h =>
      -- A member that was ready may have been taken by another poller between the scan and the take; the take
      -- is what decides, and a lost take means the membership changed, so scan again.
      match ← s.take h.token.id with
      | none => s.tryJoinNextLoop
      | some taken =>
          match ← taken.1.cell.value? with
          | some v => pure (some v)
          | none   => throw (.userError "JoinSet.tryJoinNext: a ready member lost its value")

/-- **Nonblocking poll for one settled member.** Scans a snapshot for a handle whose cell already holds its
value, removes that member, and returns its result; none when the set is empty or nothing has settled. It never
awaits, so nothing in it can park the calling step. As with `joinNext`, no relative order among several ready
members is promised.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def JoinSet.tryJoinNext (s : JoinSet α) : IO (Option (Except IO.Error α)) :=
  s.tryJoinNextLoop

/-- The scan-and-park loop behind `joinNext`. Recursion is unbounded: a step may park and be resumed for as
many resolutions as the set outlives, so this is `partial` like the sync layer's registration loops. -/
private partial def JoinSet.joinNextLoop (s : JoinSet α)
    (k : Option (Except IO.Error α) → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  let ms ← s.snapshot
  if ms.isEmpty then
    k none ctx
  else
    let rec scan : List (Task (Except IO.Error α) × (Item → BaseIO Unit)) →
        IO (Option (Task (Except IO.Error α)))
      | [] => pure none
      | (h, _) :: rest => do
          match ← h.cell.value? with
          | some _ => pure (some h)
          | none   => scan rest
    match ← scan ms with
    | some h =>
        match ← s.take h.token.id with
        | none => s.joinNextLoop k ctx
        | some taken =>
            match ← taken.1.cell.value? with
            | some v => k (some v) ctx
            | none   => throw (.userError "JoinSet.joinNext: a ready member lost its value")
    | none =>
        -- Nothing is ready: one shared cell is the wake, and every member's resolution reaches it. A member
        -- that settles during this loop resolves the wake in `Join.onReady`'s already-there path, so the wait
        -- below does not park.
        let wake ← (Join.new : IO (Join Unit))
        for (h, _) in ms do
          Join.onReady h.cell ctx (fun _ ctx' => Join.resolveFirst wake ctx'.resume ())
        Join.onReady wake ctx (fun _ ctx' => s.joinNextLoop k ctx')

/-- **Wait for one settled member and return its result.** A member taken and awaited directly when its cell
already holds its value; otherwise the step registers on every member and parks until one resolves, then the
set is scanned again and the settled member is removed. `none` only when the set is empty, never as "nothing is
ready yet".

The registration delivers on the resolving member's route and the resumed step runs there (`Join.onReady`
semantics), so the wait follows the worker that settled the member. When several members are ready at once, the
one returned depends on scheduling and membership order; no relative order among them is promised. A failure
stays a value: sibling members are not cancelled, and the recipe for fail-fast is the caller's loop over
`joinNext` with `abortAll`/`shutdown` on the first `.error`.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def JoinSet.joinNext (s : JoinSet α) : Async (Option (Except IO.Error α)) :=
  ⟨fun k ctx => s.joinNextLoop k ctx⟩

end LeanIn.Task

end

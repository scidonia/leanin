module

public import Std
public import LeanIn.Task.Basic


public import Std.Sync.Mutex
public section
/-!
# A `JoinSet`-shaped set of handles

`docs/interface.md` §4: a set of spawned computations that can be awaited as a group and drained, without the
caller threading a `List` of handles through every recursion. It is task-layer code like `Sync.lean`, because its
members are computations and its operations are steps of computations; it holds no executor state and no leaf
registration, so `Runtime.pending` does not count a registered handle.

**Membership is a `List` under one `Std.Mutex`, and the registry is unbounded.** A `JoinSet` holds handles; it
does not meter admissions. The connection limit already lives in the caller's `Task.Sync.Semaphore` at the accept
boundary — `serveBounded` takes a permit before `Listener.accept`, and that permit is what `Service.Bounded` is
proved against — so a second bound inside the registry would be a second place the limit lives, and it would make
`add` a parking operation, which is wrong for a drain path. Tokio makes the same split.

**No operation awaits inside a critical section.** Every case is pure list code over one `Std.Mutex`; the awaits
happen *outside* the lock, on a snapshot the lock has released. This is `Join.resolve`'s rule
(`LeanIn/Task/Basic.lean`: running the continuations inside would enqueue — which takes the executor's lock —
while holding this one) restated for a registry, and it is also why no `Async` is ever called under `atomically`.
An `await` under the lock would wedge the single carrier: the continuation it enqueues could never be taken while
this step still holds the lock.

**The registry holds handles, not ownership.** Dropping it aborts nothing — Lean has no drop hook that could
(W5: drop-driven cancellation is a stated non-goal), and a `Task` is a value whose cell is the value's home, so a
handle the registry took is still awaitable by anyone else holding it. `drain` does not cancel; cancelling what it
holds is also `Registry.cancelAll` (or, item by item, `Task.cancel`/`Runtime.Leaf.cancel`), issued by whoever holds the
clock, which is why the arm still takes the caller's route and settlement value explicitly.

**Two propositions, argued rather than proved.** `Registry.Sound`: what the registry still holds plus what it has
drained accounts for what was added — `held.length + drained.length = added.length` at quiescent points, under the
discipline that every `add` is followed by exactly one `drain`-take — and no handle is awaited twice. It holds by
construction on one carrier: `held` is the single `Std.Mutex`-guarded list below, whose `add` and take are each a
single critical section, and on one carrier steps do not interleave, so the accounting is a list lemma about a
cons and a take rather than a property of concurrent state. `Local.Inherited`: a spawned child's context is its
parent's local — the one line `«local» := ctx.«local»` in `Async.spawn` (`Task/Basic.lean`) — so `Async.local` read
by a child is the innermost enclosing `withLocal` value at its spawn site. It too holds by construction: `spawn`
copies `ctx.«local»` into the child and every continuation closes over the `Ctx` that built it, so the value is
the termination rule of the term, not runtime state any step has to inspect. Both are **argued, not proved**: no
refinement theorem links the code to a model (`docs/primitive-theory.md` §4), so the argument is the whole of
what is claimed here, and SC15 is its executable half.

**The liveness half of `Registry.Sound` is named and not claimed.** That a `drain` *terminates* is not derivable
from the available axioms: a handler that neither finishes nor is cancelled, or a cancelled handler whose
registered cleanup never finishes, leaves its `await` parked forever, so the drain is unbounded — exactly as
`shutdownAndWait`'s wait is unbounded (`Blocking.lean`). This is the part of the proposition no argument on these
axioms closes, stated rather than omitted. -/

namespace LeanIn.Task

/-- **A set of handles.** One lock over the membership list, so `add` and a take are single critical sections and
no reader ever sees a half-updated set. -/
structure Registry (α : Type) where
  /-- The handles currently registered, newest first (the registry promises no order). -/
  state : Std.Mutex (List (Task α))

/-- An empty registry.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Registry.new : IO (Registry α) :=
  return ⟨← Std.Mutex.new ([] : List (Task α))⟩

/-- **Register a handle.** One critical section, a cons under the lock; there is nothing to release and so nothing
to await. A cons, not an append, because the registry has no specified order — a `JoinSet` promises none, and no
clause of SC15 reads it — so the newest handle at the head is the whole of the shape, and O(1) rather than the
O(queue length) an append costs in a serving path.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Registry.add (r : Registry α) (h : Task α) : IO Unit :=
  r.state.atomically do set (h :: (← get))

/-- **Spawn and register in one step.** The handle is added as soon as the spawn's step runs, so a caller that
holds the registry has it without a second bookkeeping step of its own.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Registry.spawn (r : Registry α) (a : Async α) : Async (Task α) := do
  let h ← Async.spawn a
  monadLift (r.add h)
  return h

/-- **How many handles are registered.** The list's length, read under the lock.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Registry.size (r : Registry α) : IO Nat :=
  r.state.atomically do return (← get).length

/-- **Await every registered handle, keeping them registered.** The membership is snapshotted under the lock and
released, then each handle is awaited in turn *outside* it. A handle that was already resolved costs no scheduling
round (`Async.await`'s "already there" path), and the registry keeps its list so a later `size` or `joinAll`
still sees it.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Registry.joinAll (r : Registry α) : Async Unit := do
  let hs ← monadLift (r.state.atomically (do return (← get)) : IO (List (Task α)))
  for h in hs do
    let _ ← Async.await h
  return ()

/-- **Internal group-listener utility.** The runtime uses this result-preserving drain to surface body errors; it
is not a public serving or loop API. Await every registered handle, keeping them registered, and report the first
failure the values carry. The wait is `joinAll`'s — snapshot under the lock, release it, await each handle outside
it — but a handle's value is kept instead of dropped: for a registry of failing computations the `Except` is the
only place the failure exists, so a caller that awaits such a registry has to read it or the failure is gone.
Awaiting continues past a failure, because this return must still mean every handle it awaited finished; the error
reported is the first one found while awaiting the membership, whose order the registry does not specify.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Registry.joinAllFirstError (r : Registry (Except ε α)) : Async (Option ε) := do
  let hs ← monadLift (r.state.atomically (do return (← get)) : IO (List (Task (Except ε α))))
  let found : Option ε ← hs.foldlM (fun first h => do
    match ← Async.await h with
    | .ok _ => pure first
    | .error e => pure (if first.isNone then some e else first)) none
  return found

/-- **Take the whole membership, clear the registry, and await every handle taken.** One critical section takes
the list and leaves the registry empty; the take is what makes a drain a registry operation rather than a caller's
`List.forM`. The taken handles are then awaited *outside* the lock, in the step that took them.

The await is what makes the drain's return mean the handlers finished: a drain that took the handles and dropped
them would report a return the handlers had not earned. Awaiting costs nothing extra for a handle already
resolved — `Async.await`'s "already there" path runs the continuation in this step without a scheduling round —
but a cancelled handle is resolved by `Task.cancel` through `Join.resolveFirst` only once the cancellation's
registered cleanup reaches terminal, so awaiting it may cooperatively park until that completes rather than take
the already-there path; registered cleanup can therefore prolong the drain. A handler that neither finishes nor
is cancelled, or whose cancellation's registered cleanup never finishes, makes the drain unbounded; that liveness
gap is stated in `docs/decisions.md` D16, as `shutdownAndWait`'s unbounded wait is stated in `Blocking.lean`.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Registry.drain (r : Registry α) : Async Unit := do
  let hs ← monadLift (r.state.atomically (do
    let hs ← get
    set ([] : List (Task α))
    return hs) : IO (List (Task α)))
  for h in hs do
    let _ ← Async.await h
  return ()

/-- **The result of a membership cancellation request.** Counts only — the result names no member — because the
operation is a request over an unordered membership, not a per-handle settlement report. -/
structure Registry.CancelReport where
  /-- Cancellation requests issued to members that were unsettled at their probe. -/
  cancelled : Nat
  /-- Members already settled at their probe, which received no cancellation request and kept their value. -/
  completed : Nat
  /-- The first cancellation-request failure, as a value; the loop continued past it. `none` when every request
  returned normally. -/
  failure? : Option IO.Error

/-- Implementation note: not a public guarantee beyond what `Registry.cancelAll` states. Runs `Task.cancel` on each
member of the already-taken snapshot outside any lock, counting each member as `cancelled` once its probe found its
cell unsettled and as `completed` once its probe found a value; the loop continues past a throwing cancel and keeps
the first failure. -/
private def Registry.cancelAllLoop {α : Type} (hs : List (Task α))
    (push : Item → BaseIO Unit) (v : α) : IO Registry.CancelReport := do
  let rec go : List (Task α) → Nat → Nat → Option IO.Error → IO Registry.CancelReport
    | [], cancelled, completed, failure? => pure ⟨cancelled, completed, failure?⟩
    | h :: rest, cancelled, completed, failure? => do
        match ← h.cell.value? with
        | some _ => go rest cancelled (completed + 1) failure?
        | none => do
            try
              Task.cancel h push v
              go rest (cancelled + 1) completed failure?
            catch e =>
              go rest (cancelled + 1) completed (if failure?.isNone then some e else failure?)
  go hs 0 0 none

/-- **Request cancellation of every member current at one instant.** The membership is snapshotted under the
`r.state` lock and the lock is released before any probe or cancel runs; that locked snapshot is the operation's
linearization point, so exactly the members present at that point are probed and, if unsettled, cancelled through
the existing per-member `Task.cancel` path.

This is a request, not a drain: no member is removed, nothing is awaited, and the registry stays open and reusable
(`size` still reports the membership, and a later `drain` still awaits it). `drain` still awaits and never cancels;
a cancelled member's cell settles only when its own cancellation protocol reaches terminal, so it may prolong a
later drain through its registered cleanup, and that drain-liveness gap is unchanged (D16). A cancelled member's
cell settles with the supplied cancellation value `v`, exactly as an individual `Task.cancel` settles it; the
drain-vs-cancel split stands as D18 records it.

Classification is decided per member at its probe. A member whose `h.cell.value?` probe — the same settledness probe
`JoinSet.tryJoinNext` uses — already reports a value is counted `completed` and receives no cancellation request. A
member unsettled at its probe receives one `Task.cancel h push v` and is counted `cancelled`. The probe and the
request are not one atomic step: a member that completes in that window is counted `cancelled`, and the first-wins
claim protocol decides its settlement (its completion value if the completion reserved first, `v` otherwise), so
exactly-once settlement holds under either winner; a member's classification in that window is
scheduling-dependent and is not pinned.

Errors are values: a throwing `Task.cancel` is caught, the loop continues to the remaining members, and the first
failure is reported in `failure?`. The result carries only the `cancelled`/`completed` counts and that first
failure; it names no member — no member identity is reported.

The caller supplies both the route and the settlement value, because no route is captured per member (the registry
holds bare `Task` handles under one mutex, including handles registered with `add`). Read the route at the
delivering step: pass `Async.push` when the call runs as a step of a computation, `Async.resumeShared` from a step
that owns no queue, or `Runtime.sharedPush h.e` off-carrier — the same idiom `Handle.submit` uses for its stop
route (`Task.Task.cancel stop (Runtime.sharedPush h.e) ()`).

The arm's cancellation set is exactly the snapshot membership and it does not follow nested registration: a child
that a member registered into this registry before the linearization point is a member and is cancelled like any
other; a child spawned after the snapshot, or into another registry, keeps its fresh token and is not cancelled by
this arm. That is forced by the fresh-token spawn rule (`Async.spawn`): cancelling a parent does not stop a child,
and this arm composes per-member cancels without adding a parent-child edge. A caller that wants children stopped
cancels the registry or member that holds them.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Registry.cancelAll (r : Registry α) (push : Item → BaseIO Unit) (v : α) :
    IO Registry.CancelReport := do
  let hs ← r.state.atomically (do return (← get))
  Registry.cancelAllLoop hs push v

end LeanIn.Task

end

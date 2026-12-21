module

public import Std
public import LeanIn.Task.Basic
public import Std.Sync.Mutex

public section
/-!
# Reusable completion slots

`Slot α` is a reusable single-assignment completion cell for the task layer. It stores one published
`Option α` and the waiters registered before the value arrived, all behind one `Std.Mutex`; it uses no
native join cell and allocates no per-await `Task`, `Task.Cancel` or `Task.Join` handle.

`complete` is first-wins: the first caller to publish a value stores it under the lock and takes the
registered waiters, and every later caller returns `false` without touching the waiter list. The taken
waiters are settled outside the lock: each waiter's cancellation watch is retired first, then the waiter
is resumed through its captured shared route as a deferred item carrying its own token and context, so
the continuation is skipped by the item's token gate if that token was cancelled. Waiters are delivered
newest registration first, which matches the prepending registration list; no clause reads that order.

`await` has an inline fast path: a value already published is returned through `k v ctx` without taking
a watch, inserting a waiter or yielding. Otherwise it registers a cancellation watch on the awaiting
token, rechecks the published value and the token after registration, and either runs `k` inline,
returns because the token is already set, or prepends one waiter carrying the encoded watch id. The watch
action removes every waiter carrying the same token identity, so one token's cancellation removes all of
its waits on this slot. The waiter list is a private linked list with no separate order list.

`reset` makes the slot reusable after a result has been consumed: while any waiter is still registered
it refuses and leaves the slot unchanged, and otherwise it clears the published value to `none`
(idempotent on an already-empty slot). A slot that is being awaited cannot be reset until the waiters
have been taken by a completion or removed by cancellation and the waiter list is empty.
-/

namespace LeanIn.Task

namespace Slot

/-- **A waiter on a slot**: the waiting computation's context, its continuation and the encoded
cancellation watch id. `0` means no watch was registered and `id + 1` means `Cancel` watch `id`, so a
registered waiter needs no separate option wrapper. Lists are newest first. -/
private inductive Waiter (α : Type) where
  | nil
  | cons (ctx : Ctx) (run : α → Ctx → IO Unit) (watchId : Nat) (next : Waiter α)

end Slot

/-- The private representation of a slot: the published value and the waiter list under one lock. -/
private structure SlotState (α : Type) where
  /-- The published value, empty until the first winning completion. -/
  value : Option α := none
  /-- The waiters registered before the value arrived, newest first. -/
  waiters : Slot.Waiter α := .nil

/-- The state cell behind a slot. -/
private structure SlotImpl (α : Type) where
  state : Std.Mutex (SlotState α)

/-- The operations behind a slot, kept in a private spec so the public type has no public eliminator: no
`cases` can reach the mutex or the waiter list behind a slot. -/
private structure SlotSpec (α : Type) where
  ty : Type
  ofImpl : SlotImpl α → ty
  toImpl : ty → SlotImpl α

private def slotSpecImpl (α : Type) : SlotSpec α where
  ty := SlotImpl α
  ofImpl := id
  toImpl := id

private opaque slotSpec (α : Type) : SlotSpec α := slotSpecImpl α

/-- **A reusable completion slot.** A value of this type is the opaque cell; its representation is
private, so a holder can hand it to the operations here but cannot construct one, read its fields or
pattern-match it. -/
def Slot (α : Type) : Type := (slotSpec α).ty

private def Slot.ofImpl {α : Type} (s : SlotImpl α) : Slot α := (slotSpec α).ofImpl s
private def Slot.toImpl {α : Type} (s : Slot α) : SlotImpl α := (slotSpec α).toImpl s

namespace Slot

/-- Remove every waiter whose context token has identity `tokenId`, preserving the remaining order. -/
private def removeToken {α : Type} (tokenId : Nat) : Waiter α → Waiter α
  | .nil => .nil
  | .cons ctx run watchId next =>
      if Cancel.id ctx.cancel == tokenId then
        removeToken tokenId next
      else
        .cons ctx run watchId (removeToken tokenId next)

/-- Retire the cancellation watch of every taken waiter, if it registered one, before delivery. -/
private def retireEntries {α : Type} : Waiter α → IO Unit
  | .nil => pure ()
  | .cons ctx _ watchId next => do
      if watchId != 0 then
        Cancel.unwatch ctx.cancel (watchId - 1)
      retireEntries next

/-- Deliver the taken waiters newest first, each through its captured shared route as a deferred item
carrying the waiter's token and context. -/
private def deliverWaiters {α : Type} (v : α) : Waiter α → BaseIO Unit
  | .nil => pure ()
  | .cons ctx run _ next => do
      ctx.resumeShared (Item.ofDeferred ctx (fun ctx' => run v ctx'))
      deliverWaiters v next

/-- **An empty slot.**
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new {α : Type} : IO (Slot α) := do
  let state ← Std.Mutex.new ({} : SlotState α)
  return Slot.ofImpl (⟨state⟩ : SlotImpl α)

/-- **Publish a value first-wins, reporting whether this call won.**
Under the lock, an empty slot stores `v` and takes its waiter list; a slot that already holds a value
returns `false` and touches no waiter. The taken waiters are delivered outside the lock: each waiter's
cancellation watch is unwatched, then its continuation is pushed on its captured shared route as a
deferred item carrying the waiter's own token and context, newest first. A waiter whose token was set
meanwhile is skipped by the item's token gate.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def complete {α : Type} (s : Slot α) (v : α) : IO Bool := do
  let (won, ws) ← (Slot.toImpl s).state.atomically do
    let st ← get
    match st.value with
    | some _ => return (false, (Waiter.nil : Waiter α))
    | none =>
        set { st with value := some v, waiters := (Waiter.nil : Waiter α) }
        return (true, st.waiters)
  if !won then
    return false
  retireEntries ws
  deliverWaiters v ws
  return true

/-- **Read the published value synchronously**, under the slot lock.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def value? {α : Type} (s : Slot α) : IO (Option α) := do
  (Slot.toImpl s).state.atomically do
    return (← get).value

/-- **Make the slot reusable after its result has been consumed.**
Under the lock, a non-empty waiter list refuses the reset and leaves the slot unchanged. Otherwise the
published value is cleared to `none` and this returns `true`; an already-empty slot is idempotent and
reports `true`.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def reset {α : Type} (s : Slot α) : IO Bool := do
  (Slot.toImpl s).state.atomically do
    let st ← get
    match st.waiters with
    | .nil =>
        if st.value.isNone then
          return true
        set { st with value := none }
        return true
    | .cons .. => return false

/-- **A scheduleable await of the slot's value.**
If the slot already holds a value, `k v ctx` runs inline with no watch, no waiter node and no yield.
Otherwise this registers a cancellation watch on `ctx.cancel` whose action removes every waiter carrying
that token identity, then rechecks the value and the token under the slot lock. A value that appeared
means the watch is retired and `k v ctx` runs inline; a token that is already set means the watch is
retired and the step returns without inserting a waiter; otherwise one waiter `(ctx, k, id + 1)` is
prepended to the list and the step returns.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def await {α : Type} (s : Slot α) : Async α := ⟨fun k ctx => do
  let state := (Slot.toImpl s).state
  let ready ← state.atomically do
    return (← get).value
  match ready with
  | some v => k v ctx
  | none =>
      let token := ctx.cancel
      let tokenId := Cancel.id token
      let remove : IO Unit := do
        state.atomically do
          let st ← get
          set { st with waiters := removeToken tokenId st.waiters }
      match ← Cancel.watch token remove with
      | none => pure ()
      | some id =>
          let outcome : Option (Option α) ← state.atomically do
            let st ← get
            match st.value with
            | some v => return (some (some v))
            | none =>
                if ← liftM (token.isSet : BaseIO Bool) then
                  return (some none)
                else
                  set { st with waiters := Waiter.cons ctx k (id + 1) st.waiters }
                  return none
          match outcome with
          | some (some v) =>
              Cancel.unwatch token id
              k v ctx
          | some none =>
              Cancel.unwatch token id
              pure ()
          | none => pure ()
⟩

end Slot

end LeanIn.Task

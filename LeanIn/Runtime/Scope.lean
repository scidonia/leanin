module

public import Std
public import LeanIn.Runtime.Clock


public section
/-!
# Cancellation scopes

`Scope` is the shared request-scope foundation: one cancellation token, the cancellation waits currently
registered under it, the child scopes, and the cleanup actions a request registered. A cancellation wait is the
single registration a parked suspension (a timer retirement or a VM effect's withdrawal) places with `addWait`;
cancellation sets the token and runs every registered wait once. The computation aborts at its next interpreter
step or through its suspension's cancellation path. `exit` runs the cleanup list exactly once, whether the
computation succeeded, raised, or aborted.

The representation is private. A caller can hold a `Scope` and hand it to the operations here, but cannot
construct one, read its fields, or reach the cancellation token. `cancelled?` reports the one bit an
interpreter's per-step check needs, and `scheduleCancel` binds the private token to a clock's timer; neither
hands the token out.
-/

namespace LeanIn.Runtime

/-- **A cancellation scope**: one token, the timers currently waiting under it, the child scopes, and the
cleanup actions a request registered. Cancellation sets the token and runs the registered timer retirements;
the computation aborts at its next interpreter step or at the timer it was parked on. `exit` runs the cleanup
list exactly once, whether the computation succeeded, raised, or aborted. -/
private structure ScopeState where
  /-- Live timers: identity and the action that retires one. -/
  waits : List (Nat × IO Unit) := []
  /-- Actions run once when the scope exits. -/
  exits : List (IO Unit) := []
  /-- Child cancel actions, cancelled with the parent. -/
  children : List (Nat × IO Unit) := []
  nextId : Nat := 0
  exited : Bool := false
  /-- The cancellation abort has been delivered; a late step or timer must not deliver a second. -/
  cancelDelivered : Bool := false

/-- The representation behind a `Scope`: its id, its cancellation token, the parent's state cell for
unregistering on exit, and its own state cell. Private: the public `Scope` below is the only type a caller
sees. -/
private structure ScopeImpl where
  id : Nat
  cancel : Task.Cancel
  /-- The parent's state cell, for unregistering on exit. -/
  parent : Option (Std.Mutex ScopeState)
  state : Std.Mutex ScopeState

/-- The operations behind a scope, kept in a private spec so the public type has no public eliminator: no
`cases` can reach the token, parent cell or state behind a scope. -/
private structure ScopeSpec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : ScopeImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → ScopeImpl

private def scopeSpecImpl : ScopeSpec where
  ty := ScopeImpl
  ofImpl := id
  toImpl := id

private opaque scopeSpec : ScopeSpec := scopeSpecImpl

/-- **A cancellation scope.** A token rather than a record: its representation is the private spec above, so a
caller can hold one and hand it to the operations here but cannot construct one, read its fields, or
pattern-match it. -/
def Scope : Type := scopeSpec.ty

private def Scope.ofImpl (s : ScopeImpl) : Scope := scopeSpec.ofImpl s
private def Scope.toImpl (s : Scope) : ScopeImpl := scopeSpec.toImpl s

namespace Scope

/-- **Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new : IO Scope := do
  let cancel ← Task.Cancel.new
  let state ← Std.Mutex.new ({} : ScopeState)
  return Scope.ofImpl { id := 0, cancel := cancel, parent := none, state := state }

/-- Register one cancellation wait for a parked suspension. The returned action removes that exact registration
(normal completion, or a retired suspension); it is idempotent and touches no other wait. `cancelNow` takes the
registered waits atomically, so a normal removal racing with the take either wins (the wait never runs) or
loses (the wait was already taken and runs once). A registration that a cancellation outruns is reconciled by
the registrant's post-registration `cancelled?` check (as `scheduleCancel` and the VM effects do), which runs
the same idempotent withdrawal path.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def addWait (s : Scope) (retire : IO Unit) : IO (IO Unit) := do
  let si := Scope.toImpl s
  let id ← si.state.atomically do
    let st ← get
    let id := st.nextId
    set { st with nextId := id + 1, waits := (id, retire) :: st.waits }
    return id
  return (si.state.atomically (modify (fun st => { st with waits := st.waits.filter (·.1 != id) })) : IO Unit)

/-- Register cleanup to run on the scope's single exit.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def onExit (s : Scope) (act : IO Unit) : IO Unit :=
  (Scope.toImpl s).state.atomically (modify (fun st => { st with exits := act :: st.exits }))

/-- Cancel: set the token, atomically take and clear the registered waits and children, run each wait once (its
action is idempotent and first-wins with its suspension's completion), then cancel the children. Their abort
continuations (or the interpreter's next step) deliver the abort; `exit` then runs cleanup once. A repeated call
finds no waits or children and is a no-op; `exit` drops any waits left for an exiting scope.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def cancelNow (s : Scope) : IO Unit := do
  let si := Scope.toImpl s
  Task.Cancel.set si.cancel
  let (waits, children) ← si.state.atomically do
    let st ← get
    set { st with waits := [], children := [] }
    return (st.waits.map (·.2), st.children.map (·.2))
  for retire in waits do retire
  for cancelChild in children do cancelChild

/-- Whether the scope's cancellation has been published. The token itself stays private: this is the one bit
an interpreter's per-step check needs.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def cancelled? (s : Scope) : IO Bool :=
  Task.Cancel.isSet (Scope.toImpl s).cancel

/-- Arm a timer under the scope's own cancellation token: the clock's timer carries the same token `cancelNow`
publishes, so a cancellation that lands before the timer is dequeued selects `onCancel` rather than leaving the
computation to abort at a later interpreter step. The timer's retirement is registered with the scope, so a
later `cancelNow` retires it; that registration is dropped before either continuation runs. A cancellation that
outpaced the registration retired nothing, so it is applied here — on this thread — which runs `onCancel` with
this timer's own reason.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def scheduleCancel (s : Scope) (clock : Clock) (d : Std.Time.Millisecond.Offset)
    (fire onCancel : IO Unit) : IO Unit := do
  let cancel := (Scope.toImpl s).cancel
  -- The retirement action is installed by this thread and read by the clock's fire (or by the cancel path),
  -- so the slot is mutex-guarded rather than a plain `IO.Ref`: the timer and a cancelling carrier can reach
  -- it from different threads.
  let unreg ← Std.Mutex.new ((Pure.pure () : IO Unit))
  let unregister : IO Unit := do
    let retire ← unreg.atomically do get
    retire
  let retire ← clock.scheduleCancel d cancel (do unregister; fire) (do unregister; onCancel)
  let retireWait ← s.addWait retire
  unreg.atomically do set retireWait
  -- A cancel that took the wait list before this registration still owns the token.
  if ← Task.Cancel.isSet cancel then retire

/-- A child scope: it is cancelled with its parent and unregisters itself when it exits.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def child (p : Scope) : IO Scope := do
  let pi := Scope.toImpl p
  let c ← Scope.new
  let ci := Scope.toImpl c
  let id ← pi.state.atomically do
    let st ← get
    let id := st.nextId
    set { st with nextId := id + 1, children := (id, c.cancelNow) :: st.children }
    return id
  return Scope.ofImpl { ci with id := id, parent := some pi.state }

/-- First request for the cancellation abort. False once one was delivered, so a step and a timer cannot both
run the abort continuation.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def claimCancel (s : Scope) : IO Bool := do
  (Scope.toImpl s).state.atomically do
    let st ← get
    if st.cancelDelivered then return false
    set { st with cancelDelivered := true }
    return true

/-- Run the cleanup list once and drop any waits still registered. A second call, whether from another
terminal path or an explicit call, does nothing.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def exit (s : Scope) : IO Unit := do
  let si := Scope.toImpl s
  let exits? ← si.state.atomically do
    let st ← get
    if st.exited then return none
    set { st with exited := true, waits := [], children := [] }
    return some st.exits
  match exits? with
  | none => pure ()
  | some exits =>
      for act in exits do act
      match si.parent with
      | none => pure ()
      | some p =>
          p.atomically (modify (fun st => { st with children := st.children.filter (·.1 != si.id) }))

end Scope

end LeanIn.Runtime

end

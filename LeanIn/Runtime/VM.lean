module

public import LeanIn.Runtime.Net
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Clock
public import LeanIn.Runtime.Scope


public section
/-!
# A defunctionalizing task monad (experiment)

`VMOf ε α` is a free machine over the engine's effects — reactor (`recv`/`send`/`sendAll`/`close`), timers
(`recvTimeout`, `sleep`), an `IO` leaf (`ioE`) for what the engine's own effects do not cover, a raise/catch
pair (`throwE`/`tryE`) over the machine's raise type `ε` for the failure a connection loop answers rather
than dies on, and a **separate abort channel** (`abortE`/`tryAbortE`, always `IO.Error`) for a transport
failure. `VM α` is the compatibility abbrev `VMOf IO.Error α`. A client writes ordinary `do`; the incremental
interpreter drives it by **raw resume**: socket completions on the loop thread, sub-computation completions
through a raw cell, never a `Join`/`Item`/inject.

**Two failure channels, and why.** An ordinary raise is the application's: a connection loop answers it, a
middleware may turn it into a response, and `tryE` catches it wherever it happens. Its type is `ε`, narrowed
by the client; `VM` keeps `ε = IO.Error`. A transport failure is the connection's own cancellation — the peer
closed its write side mid-body, or a send could not reach a socket that is gone. It does **not** mean the peer
cannot read: a half-closed peer may still read, and bytes already sent stand, but the request cannot be
completed on that connection, so the driver closes it rather than attempting another response. It therefore
does not travel the raise channel at all: the abort channel stays `IO.Error` at every `ε`, a raw transport
operation under `abortOnFailure` delivers its own failure to the abort channel, and an abort passes every
`tryE`/`attempt` unchanged, synchronously and after any resume. Only `tryAbort` handles one, and the request
boundary uses that to turn the abort into a tagged `OutcomeOf` the driver reads.

**Where raw `IO.Error` enters the raise channel.** `IntoRaise ε` maps an `IO.Error` into the machine's raise
type; its default instance at `IO.Error` is the identity. Every raw `IO.Error` in the raise channel is mapped
**exactly once**, at its production site — the effect nodes' and the close refusal's raw failures in `runK`,
and the leaf construction in `ioE` and `MonadLift IO`. Everything above sees `ε` only, so a catch chain never
maps twice. The abort channel is never mapped. Symmetrically, an uncaught raise leaving a top-level runner is
mapped back to `IO.Error` through `OutOfRaise` (identity at `IO.Error`).

`runAsync` — run a machine to a raw cell and park the caller's continuation on it — makes it a concurrency
engine rather than a socket driver. On a single carrier it is *cooperative*: a spawned machine's effects resume
on the same loop thread as the parent's, and its completion resolves the raw cell the awaiter is parked on —
no second carrier, no parallelism, the single-carrier design.

**The same-type shape.** `runAsync` is uniform at `α` — the spawned machine, its cell, and the
parent share one result type. That is the form a *parameterized* result type admits without an existential: a
fully general `spawn : VM β → VM (RawCell β)` needs a `VM` indexed by its *result* type whose existential
constructors hit Lean's predicativity wall (an indexed free monad whose effects bind types and mention the
monad or functions into it), which this session's attempts confirmed is a real obstacle, not a naming detail.
A uniform error parameter does not hit that wall: its fourteen constructors keep the same fields with `ε`
threaded through the machine recursion and the raise channel only — `ioLeaf`'s raise continuation, `throwE`,
`tryE`'s handler — while the result type stays a plain parameter. The same-type form covers the common
concurrency patterns — spawn a handler and join it, race two computations of one type — which is most of what
a connection loop does. A worker producing a *different* type writes it into a shared cell the parent owns,
returning `Unit` both ways.

The representation is the parameterized free machine: `Monad.bind` is `partial` (O(depth) re-wrap, fine for
connection loops), and `runK` interprets incrementally by raw resume.
-/

namespace LeanIn.Runtime

/-- The cell's coordination state: where a completion lands and who is waiting for it. -/
private structure RawCellState (α : Type) where
  result : Option α := none
  waiters : List (α → IO Unit) := []

/-- The representation behind a `RawCell`: one mutex-guarded cell. A resolution and a wait may run on
different carriers — the loop completion that resolves the cell and the parked awaiter — so the
read-modify-write in `resolve`/`await` must exclude the other thread. Continuations run after the lock is
released. -/
private structure RawCellImpl (α : Type) where
  state : Std.Mutex (RawCellState α)

/-- The operations behind a raw cell, kept in a private spec so the public type has no public eliminator:
the result slot and its mutex cannot be reached from outside this module. -/
private structure RawCellSpec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : RawCellImpl α → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → RawCellImpl α

private def rawCellSpecImpl (α : Type) : RawCellSpec α where
  ty := RawCellImpl α
  ofImpl := id
  toImpl := id

private opaque rawCellSpec (α : Type) : RawCellSpec α := rawCellSpecImpl α

/-- **A raw completion cell**: a result slot plus the raw waiters to run on resolution, first-wins. The task
analogue of the socket layer's raw delivery — a `resolve` runs its waiters on the resolving thread, never
through a `Join` cell's `Item`. A token rather than a record: its representation is the private spec above, so
a caller can hold one and hand it to `new`/`resolve`/`await` but cannot read the slot or construct one. -/
def RawCell (α : Type) : Type := (rawCellSpec α).ty

private def RawCell.ofImpl (c : RawCellImpl α) : RawCell α := (rawCellSpec α).ofImpl c
private def RawCell.toImpl (c : RawCell α) : RawCellImpl α := (rawCellSpec α).toImpl c

namespace RawCell

/-- A fresh cell with no result and no waiter.
**Awaitability:** machine-direct — recognized in-step by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def new : IO (RawCell α) := return RawCell.ofImpl ⟨← Std.Mutex.new {}⟩

/-- Resolve, first-wins: a later resolve is ignored (a race's loser, or a redundant completion). The waiters
are taken inside the lock and run after it is released, so a continuation that resolves or awaits another
cell cannot deadlock against this one.
**Awaitability:** machine-direct — recognized in-step by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def resolve (cell : RawCell α) (v : α) : IO Unit := do
  let waiters ← (RawCell.toImpl cell).state.atomically do
    let st ← get
    match st.result with
    | some _ => return ([] : List (α → IO Unit))
    | none   =>
        set { st with result := some v, waiters := [] }
        return st.waiters
  for w in waiters do w v

/-- Park a raw waiter, or run it now if the cell already holds a value.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def await (cell : RawCell α) (resume : α → IO Unit) : IO Unit := do
  let ready? ← (RawCell.toImpl cell).state.atomically do
    let st ← get
    match st.result with
    | some v => return some v
    | none   =>
        set { st with waiters := st.waiters ++ [resume] }
        return none
  match ready? with
  | some v => resume v
  | none   => pure ()

end RawCell

/-- **Select, raw**: first-wins over two completion cells of one type. The first cell to resolve resumes the
waiter with its index and value; the other's resolution is ignored (its waiter stays registered and no-ops
when it fires). Registration order is the tie rule — the first cell registers first, so an already-resolved
first handle wins — as `Task.select` documents. The two cells may complete on different carriers, so the
winner is claimed under a mutex and the chosen continuation runs after that lock is released.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def selectRaw (h0 : RawCell α) (h1 : RawCell α) (resume : Nat × α → IO Unit) : IO Unit := do
  let won ← Std.Mutex.new false
  let once (i : Nat) : α → IO Unit := fun v => do
    let first ← won.atomically do
      let taken ← get
      if taken then return false
      else
        set true
        return true
    if first then resume (i, v)
  RawCell.await h0 (once 0)
  RawCell.await h1 (once 1)
/-- **Arm a one-shot timer as a cell completion**: `cell` is resolved with `v` at the deadline, first-wins,
so the timer composes with `selectRaw` and the shared-cell race idiom as a direct arm — no wrapper machine
is needed for a timer arm.

**Fire delivery.** The fire is executor-delivered, never inline: it pushes the resolve as a
`Task.Item.ofAction` step through `push`, so the resolution runs on a worker and the cell's waiters resume
there. An inline fire — a bare `RawCell.resolve` on the thread that advances the clock — strands a virtual
driver: a waiter it resumes inside `HarnessClock.advance` that parks on another pending harness timer is
never re-entered, because the driver is inside its own advance. The push is the standing inject route every
other completion uses, not a new wake rule.

**Retirement protocol.** The returned action is the arm's retirement (`Clock.scheduleCancel`'s own): running
it removes the wheel entry exactly once, whether it runs before the fire (the entry is dropped, nothing
fires) or after it (the advance already took the entry, so it is a no-op). The token `cancel` is the
caller's: setting it before the due makes an already-taken fire inert. A timer retired without firing leaves
the cell unresolved — the caller owns the cell's fate.
**Awaitability:** machine-direct — recognized in-step by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def timerRaw (push : LeanIn.Task.Item → BaseIO Unit) (c : Clock)
    (d : Std.Time.Millisecond.Offset) (cancel : Task.Cancel)
    (cell : RawCell α) (v : α) : IO (IO Unit) :=
  c.scheduleCancel d cancel
    (do push (LeanIn.Task.Item.ofAction (RawCell.resolve cell v)))
    (pure ())

/-- **Race a suspension against a deadline** through one first-wins `RawCell (Option α)`: `start` begins the
body with the completion to invoke, and the first of {body completion, deadline fire} claims the cell — the
body's value as `some v`, the deadline as `none`. The caller parks on the returned cell with `RawCell.await`.

**Delivery.** Both arms' resolutions are executor-delivered through `push`: the deadline fire pushes the
`none` resolve as a `Task.Item.ofAction` step, and the body completion handed to `start` is wrapped the same
way. A body arm whose completion source is the harness clock — a `sleep`, or a machine call whose child
sleeps — completes inline inside `HarnessClock.advance` under `runVirtual`; the wrapping keeps the awaiting
parent's continuation off the advancing thread, where a bare inline resolve would strand it if it parks
again (the push re-enters it as a worker step).

**Retirement.** The deadline is armed through `Clock.scheduleCancel` with its own `Task.Cancel`. A body win
sets the token and runs the retirement before it claims the cell, so the wheel entry is removed eagerly and
exactly once; a deadline win let the fire run, and the body arm's later retirement is a no-op. Both arrival
orders converge on the single fire-or-retire outcome the timer's token decides (the `DeadlineRetirement`
shape of `Runtime/Time.lean`'s `withDeadline`, at cell grain, used not copied). Retiring before the claim is
what makes the reading deterministic: the entry is off the wheel before the winner's continuation can
observe the clock.

**Loser protocol.** Losers settle via their own paths; nothing is withdrawn. A mid-leaf loser — one whose
effect is already submitted — finishes its own work and its result is discarded by the race's first-wins
claim. A parked loser settles through its own operation's path with no registration withdrawn; its eventual
completion is a no-op against the already-resolved race. The retirement is the only forceful cancellation,
and it is the timer's: a running body is never interrupted (forceful cancellation of a running machine
stays absent — a body that must stop takes its own stop handle).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def deadlineCell (push : LeanIn.Task.Item → BaseIO Unit) (c : Clock)
    (d : Std.Time.Millisecond.Offset)
    (start : (α → IO Unit) → IO Unit) : IO (RawCell (Option α)) := do
  let cell ← RawCell.new
  let timerCancel ← Task.Cancel.new
  -- The deadline is armed before `start` runs, so the retirement is known before a body completion can
  -- be pushed.
  let timerRetire ← c.scheduleCancel d timerCancel
    (do push (LeanIn.Task.Item.ofAction (RawCell.resolve cell none)))
    (pure ())
  -- The body's completion: set the timer's token (an already-taken fire is inert), retire the wheel
  -- entry eagerly, then claim the cell first-wins — a deadline-already-won resolve is a no-op, and so is
  -- a retirement whose entry the advance already took.
  start (fun v => do
    push (LeanIn.Task.Item.ofAction (do
      Task.Cancel.set timerCancel
      timerRetire
      RawCell.resolve cell (some v))))
  return cell


/-- What one native select call's shared claim has decided so far. `pendingWin` records the winner during the
registration barrier without settling the result cell; a terminal completion changes it to `won` before
withdrawing losers, and cancellation changes an unclaimed select to `cancelled`. -/
private inductive SelectOutcome (ρ : Type) where
  | pending
  | pendingWin (value : ρ) (route : Task.Item → BaseIO Unit) (armId : Nat)
  | won
  | cancelled

/-- The private claim state of one `select` call: the registration barrier, the shared first-wins outcome and
the per-arm withdrawal actions recorded as registration proceeds, all under one mutex. -/
private structure SelectState (ρ : Type) where
  barrierOpen : Bool := true
  outcome : SelectOutcome ρ := .pending
  pendingTimer : Option (ρ × (Task.Item → BaseIO Unit) × Nat) := none
  withdrawals : List (Nat × IO Unit) := []

/-- What the registration pass must do after it closes the barrier. -/
private inductive SelectClose (ρ : Type) where
  | proceed
  | settle (withdrawals : List (Nat × IO Unit)) (winnerId : Nat)
      (route : Task.Item → BaseIO Unit) (value : ρ)
  | withdraw (withdrawals : List (Nat × IO Unit))

/-- One arm of a native heterogeneous select: a completion cell mapped into the common result type,
or a one-shot timer that produces its value on fire. -/
inductive SelectArm (ρ : Type) where
  | cell {α : Type} (cell : Task.Join α) (onValue : α → ρ)
  | timer (clock : Clock) (delay : Std.Time.Millisecond.Offset) (onFire : ρ)

/-- First-ready native select over one or more heterogeneous arms. No child task is spawned.
Among cell arms already resolved at the call, list order wins; while waiting, the first completion
to take the shared first-wins claim wins. Timer arms become ready only when their executor-delivered
fire runs, so an already-resolved later cell arm wins over an earlier timer arm. On selection, every
losing cell waiter and every losing timer wheel entry is withdrawn synchronously before the winning
continuation runs. The select withdraws only its own registrations; it does not cancel producers.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def select {ρ : Type} (arm : SelectArm ρ) (arms : List (SelectArm ρ)) : Task.Async ρ :=
  ⟨fun k ctx => do
    let result ← (Task.Join.new : IO (Task.Join ρ))
    let state ← Std.Mutex.new ({} : SelectState ρ)
    let watchIdCell ← Std.Mutex.new (none : Option Nat)
    let readWatchId : IO (Option Nat) := watchIdCell.atomically do get
    let unwatchSelect : IO Unit := do
      match ← readWatchId with
      | some id => Task.Cancel.unwatch ctx.cancel id
      | none    => pure ()
    let settleWin (ws : List (Nat × IO Unit)) (winnerId : Nat)
        (route : Task.Item → BaseIO Unit) (value : ρ) : IO Unit := do
      unwatchSelect
      for p in ws do
        if p.1 != winnerId then p.2
      let _ ← Task.Join.resolveFirst? result route value
      pure ()
    let cancelAct : IO Unit := do
      let ws? ← state.atomically do
        let s : SelectState ρ ← get
        match s.outcome with
        | .pending | .pendingWin _ _ _ =>
            set ({ s with outcome := .cancelled, pendingTimer := none } : SelectState ρ)
            if s.barrierOpen then
              return (none : Option (List (Nat × IO Unit)))
            else
              return (some s.withdrawals)
        | _ => return (none : Option (List (Nat × IO Unit)))
      match ws? with
      | none   => pure ()
      | some ws => do
          unwatchSelect
          for p in ws do p.2
    let watchId ← Task.Cancel.watch ctx.cancel cancelAct
    watchIdCell.atomically do set watchId
    let rec go (rest : List (SelectArm ρ)) (nextId : Nat) : IO Unit := do
      match rest with
      | [] => pure ()
      | a :: rest' => do
          let stillPending ← state.atomically do
            let s : SelectState ρ ← get
            return s.barrierOpen && match s.outcome with
              | .pending => true
              | _ => false
          if !stillPending then
            pure ()
          else
            match a with
            | .cell (α := α) cell onValue => do
                let id := nextId
                let armToken ← Task.Cancel.new
                let wrapper : Task.Ctx := { ctx with cancel := armToken }
                Task.Join.onReady cell wrapper (fun (v : α) (armCtx : Task.Ctx) => do
                  let value := onValue v
                  let route := armCtx.resume
                  let ws? ← state.atomically do
                    let s : SelectState ρ ← get
                    match s.outcome with
                    | .pending =>
                        if s.barrierOpen then
                          set ({ s with outcome := .pendingWin value route id } : SelectState ρ)
                          return (none : Option (List (Nat × IO Unit)))
                        else
                          set ({ s with outcome := .won } : SelectState ρ)
                          return (some s.withdrawals)
                    | _ => return (none : Option (List (Nat × IO Unit)))
                  match ws? with
                  | none    => pure ()
                  | some ws => settleWin ws id route value)
                let withdraw : IO Unit := Task.Cancel.cancel armToken
                state.atomically do
                  let s : SelectState ρ ← get
                  set ({ s with withdrawals := s.withdrawals ++ [(id, withdraw)] } : SelectState ρ)
                go rest' (nextId + 1)
            | .timer clock delay onFire => do
                let id := nextId
                let timerToken ← Task.Cancel.new
                let fireItem : IO Unit := do
                  if ← Task.Cancel.isSet timerToken then
                    pure ()
                  else do
                    let ws? ← state.atomically do
                      let s : SelectState ρ ← get
                      match s.outcome with
                      | .pending =>
                          if s.barrierOpen then
                            match s.pendingTimer with
                            | some _ => return (none : Option (List (Nat × IO Unit)))
                            | none =>
                                set ({ s with pendingTimer := some (onFire, ctx.resumeShared, id) } : SelectState ρ)
                                return (none : Option (List (Nat × IO Unit)))
                          else
                            set ({ s with outcome := .won } : SelectState ρ)
                            return (some s.withdrawals)
                      | _ => return (none : Option (List (Nat × IO Unit)))
                    match ws? with
                    | none    => pure ()
                    | some ws => settleWin ws id ctx.resumeShared onFire
                let fire : IO Unit := do
                  ctx.resumeShared (Task.Item.ofAction fireItem)
                let retire ← clock.scheduleCancel delay timerToken fire (pure ())
                let withdraw : IO Unit := do
                  Task.Cancel.set timerToken
                  retire
                state.atomically do
                  let s : SelectState ρ ← get
                  set ({ s with withdrawals := s.withdrawals ++ [(id, withdraw)] } : SelectState ρ)
                go rest' (nextId + 1)
    go (arm :: arms) 0
    let close ← state.atomically do
      let s : SelectState ρ ← get
      match s.outcome with
      | .cancelled =>
          set ({ s with barrierOpen := false, pendingTimer := none } : SelectState ρ)
          return (SelectClose.withdraw s.withdrawals)
      | .pendingWin value route winnerId =>
          set ({ s with barrierOpen := false, outcome := .won, pendingTimer := none } : SelectState ρ)
          return (SelectClose.settle s.withdrawals winnerId route value)
      | .pending =>
          match s.pendingTimer with
          | some (value, route, winnerId) =>
              set ({ s with barrierOpen := false, outcome := .won, pendingTimer := none } : SelectState ρ)
              return (SelectClose.settle s.withdrawals winnerId route value)
          | none =>
              set ({ s with barrierOpen := false } : SelectState ρ)
              return (SelectClose.proceed : SelectClose ρ)
      | .won =>
          set ({ s with barrierOpen := false } : SelectState ρ)
          return (SelectClose.proceed : SelectClose ρ)
    let deliverStep : IO Unit := do
      match ← Task.Join.value? result with
      | some w => k w ctx
      | none   => Task.Join.onReady result ctx k
    match close with
    | .proceed => deliverStep
    | .settle ws winnerId route value => do
        settleWin ws winnerId route value
        deliverStep
    | .withdraw ws => do
        unwatchSelect
        for p in ws do p.2⟩

/-- **How a machine ended under its scope.** The request boundary gets an ordinary raise and a transport abort
as *values*, so it can distinguish them: an ordinary raise is answered, an abort is only closed. The raise
carries the machine's `ε`; the abort reason stays `IO.Error` at every `ε`. -/
inductive OutcomeOf (ε : Type) (α : Type) where
  /-- The machine produced a value. -/
  | ok (v : α)
  /-- The machine raised an error no catch answered. -/
  | error (e : ε)
  /-- A transport operation aborted the machine; `reason` is the transport failure that did it. -/
  | aborted (reason : IO.Error)

/-- The `IO.Error`-raised outcome, the compat surface for existing callers. -/
abbrev Outcome (α : Type) := OutcomeOf IO.Error α

/-- Raw `IO.Error` failures entering the raise channel are mapped through this class. The default instance
makes `ε = IO.Error` the identity.

The mapping rule: every raw `IO.Error` that enters the raise channel is mapped **exactly once**, at its
production site — effect-node and close-refusal failures in `runK`, and leaf construction in `ioE` and
`MonadLift IO`. Everything downstream sees `ε` only, so a catch chain never maps twice. The abort channel
(`abortE`/`tryAbortE`, scope cancellation, `abortOnFailure`) is `IO.Error` and is never mapped. -/
class IntoRaise (ε : Type) where
  ofIOError : IO.Error → ε

/-- At `ε = IO.Error` the mapping is the identity. -/
instance : IntoRaise IO.Error where ofIOError := id

/-- A raise leaving a top-level runner as an `IO` exception is mapped back through this class. The default
instance makes `ε = IO.Error` the identity, so an uncaught `VM` raise is the original `IO.Error`. This is the
exit side only; entering the raise channel uses `IntoRaise`. -/
class OutOfRaise (ε : Type) where
  toIOError : ε → IO.Error

/-- At `ε = IO.Error` the exit mapping is the identity. -/
instance : OutOfRaise IO.Error where toIOError := id

/-- A defunctionalized computation: the raise channel is `ε`, the abort channel is always `IO.Error`. -/
inductive VMOf (ε : Type) (α : Type) where
  | pure (v : α)
  | recvE (c : Conn) (k : Option ByteArray → VMOf ε α)
  | recvTimeoutE (c : Conn) (clock : Clock) (d : Std.Time.Millisecond.Offset)
      (k : Option (Option ByteArray) → VMOf ε α)
  | sendE (c : Conn) (bs : ByteArray) (k : VMOf ε α)
  | sendAllE (c : Conn) (chunks : Array ByteArray) (k : VMOf ε α)
  | closeE (c : Conn) (k : VMOf ε α)
  | sleepE (clock : Clock) (d : Std.Time.Millisecond.Offset) (k : VMOf ε α)
  /-- An ordinary `IO` action, as a leaf: whatever the engine's own effects do not cover, a client still runs.
  Carried in continuation-passing form -- a value continuation, a raise continuation and an abort continuation
  rather than `IO α` -- because that is what makes the node rebindable: with the result in an output position,
  `bind` at another type could not rebuild it, whereas here the type appears only in continuation positions,
  exactly as it does for the other effects. The raise continuation is `ε`-typed, so it lets a `bind` thread a
  `tryE`'s catch through the leaf, and the abort continuation is what lets an abort raised in the leaf's
  continuation stay an abort instead of being caught as a raise. Under a scope, a public leaf is wrapped by the
  interpreter with a delivery-vs-cancellation first-wins guard and one scope wait; a leaf that suspends may
  register its own idempotent withdrawal with `Scope.addWait`. With no scope there is no cancellation to race,
  so the interpreter runs the leaf directly. -/
  | ioLeaf (act : Option Scope → (α → IO Unit) → (ε → IO Unit) → (IO.Error → IO Unit) → IO Unit)
  /-- An internal structural node emitted by `VMOf.bind` for the `tryE`/`tryAbortE`/`scopeE` wrapper encodings,
  with the same stored-action shape as `ioLeaf`. It is not a client effect: the interpreter runs it without an
  outer guard or scope wait so the inner machine's own catches, abort handlers and scopes receive cancellation
  with the correct continuations. -/
  | leafBlock (act : Option Scope → (α → IO Unit) → (ε → IO Unit) → (IO.Error → IO Unit) → IO Unit)
  /-- A raise, and its catch. A connection loop answers a failed handler rather than dying with it. -/
  | throwE (err : ε)
  | tryE (body : VMOf ε α) (handler : ε → VMOf ε α)
  /-- An abort: the transport's own cancellation. It is not a raise — `throwE`'s catch and `attempt` never see
  it — so nothing may answer a cancelled request as if it were an application failure. -/
  | abortE (reason : IO.Error)
  /-- **An abort scope**: an abort in the enclosed machine becomes the handler's to run, exactly as `tryE` does
  for raises. A request boundary uses it to turn cancellation into a tagged `OutcomeOf`; nothing narrower
  does. -/
  | tryAbortE (body : VMOf ε α) (handler : IO.Error → VMOf ε α)
  /-- A nested cancellation scope: create it (as a child when one is already active), publish it, run the
  body, and exit it on every terminal path. -/
  | scopeE (onScope : Scope → IO Unit) (body : VMOf ε α)
  | empty

/-- The `IO.Error`-raised machine, the compat surface for existing callers. -/
abbrev VM (α : Type) := VMOf IO.Error α

namespace VM

/-- The lifted action's outcome as a value: its own `IO` failure becomes `Except.error`, which the leaf then
takes to the raise continuation. `EIO.catchExceptions` names the monad, so the catch is the `IO` one rather than
whichever `MonadExcept` instance a `try` would search for.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def liftStep (act : IO α) : IO (Except IO.Error α) :=
  EIO.catchExceptions (Except.ok <$> act)
    (fun (e : IO.Error) => (Pure.pure (Except.error e) : BaseIO (Except IO.Error α)))

end VM

namespace VMOf

/-- First-wins claim of a parking effect's delivery-vs-cancellation guard. -/
private def claimGate (won : Std.Mutex Bool) : IO Bool :=
  won.atomically do
    if ← get then return false
    set true
    return true

/-- Whether a guard was already claimed, without claiming it. -/
private def gateTaken (won : Std.Mutex Bool) : IO Bool := won.atomically do get

/-- Read a late-bound retirement/removal action stored behind a mutex. -/
private def readRetire (cell : Std.Mutex (IO Unit)) : IO (IO Unit) :=
  cell.atomically do get

/-- Register one cancellation wait for a parking effect under `scope`. The wait action takes the same first-wins
guard as the effect's delivery path, removes its own registration, runs the effect's withdrawal, and hands the
abort to `kab` through `Scope.claimCancel` at most once. The registration is installed with `Scope.addWait`; a
cancellation that outpaced it is reconciled by the post-registration `cancelled?` check, and a delivery that
already claimed the guard drops the now-unneeded registration. -/
private def installGateWait (scope : Option Scope) (won : Std.Mutex Bool)
    (unreg : Std.Mutex (IO Unit)) (withdraw : IO Unit) (reason : IO.Error)
    (kab : IO.Error → IO Unit) : IO Unit := do
  match scope with
  | none => (Pure.pure () : IO Unit)
  | some s =>
      let waitAct : IO Unit := do
        if ← claimGate won then
          let remove ← readRetire unreg
          remove
          withdraw
          if ← s.claimCancel then kab reason
      let rem ← s.addWait waitAct
      unreg.atomically do set rem
      if ← s.cancelled? then waitAct
      if ← gateTaken won then
        let remove ← readRetire unreg
        remove

/-- **The incremental interpreter**, in three-continuation form: `kok` takes the final value, `kerr` takes a
raise to the innermost catch a `tryE` opened, and `kab` takes an abort. All three travel in every effect's
callback — and, because `ioLeaf`'s stored action receives *all three*, through a `bind`'s rewritten `IO`
continuation too — so a raise is caught *wherever* it happens: synchronously, after a suspension, or behind a
`monadLift`. An abort is never caught by those: `kerr` is what `tryE` and `attempt` replace, `kab` is what only
`tryAbort` replaces, so a cancellation passes every ordinary catch on its way to the request boundary. The
top-level entries throw for both — an uncaught raise through `OutOfRaise.toIOError`, an uncaught abort as its
`IO.Error` — so a machine nobody scopes fails loudly where it resumes. Raw effect failures are mapped into the
raise channel here through `IntoRaise.ofIOError`. `partial` because a connection loop has no bound.

**No-scope fast path.** With `scope = none` no cancellation can race a parking effect, so `recvE`, `sendE`,
`sendAllE`, `recvTimeoutE`, and `ioLeaf` submit their raw operation and continuation directly, with no
per-leaf `Std.Mutex` delivery-vs-cancellation gate, registration cell, or withdrawable wrapper. A `scopeE`
node still creates a scope and runs its body with `scope = some`, which takes the guarded path below:
top-of-step `cancelled?` check, per-leaf `won`/`unreg` mutexes, withdrawable raw operations, and the
leaf's guarded continuations and scope wait, all unchanged.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
partial def runK [IntoRaise ε] (scope : Option Scope) (m : VMOf ε α) (kok : α → IO Unit)
    (kerr : ε → IO Unit) (kab : IO.Error → IO Unit) : IO Unit := do
  match scope with
  | some s =>
      if ← s.cancelled? then
        if ← s.claimCancel then
          kab (.userError "VM: the scope was cancelled")
          return
  | none => (Pure.pure () : IO Unit)
  match m with
  | .pure v => kok v
  | .recvE c kk =>
      match scope with
      | none =>
          Io.recvRaw c 65536 (fun r => match r with
            | .ok d    => runK none (kk d) kok kerr kab
            | .error e => kerr (IntoRaise.ofIOError e))
      | some _ => do
          let won ← Std.Mutex.new false
          let unreg ← Std.Mutex.new ((Pure.pure () : IO Unit))
          let onResult : Except IO.Error (Option ByteArray) → IO Unit := fun r => do
            if ← claimGate won then
              let remove ← readRetire unreg
              remove
              match r with
              | .ok d    => runK scope (kk d) kok kerr kab
              | .error e => kerr (IntoRaise.ofIOError e)
          let withdraw ← Io.recvWithdrawable c 65536 onResult
          installGateWait scope won unreg withdraw (.userError "VM: the scope was cancelled") kab
  | .sendE c bs kk =>
      match scope with
      | none =>
          Io.sendRaw c bs (fun r => match r with
            | .ok _    => runK none kk kok kerr kab
            | .error e => kerr (IntoRaise.ofIOError e))
      | some _ => do
          let won ← Std.Mutex.new false
          let unreg ← Std.Mutex.new ((Pure.pure () : IO Unit))
          let onResult : Except IO.Error Unit → IO Unit := fun r => do
            if ← claimGate won then
              let remove ← readRetire unreg
              remove
              match r with
              | .ok _    => runK scope kk kok kerr kab
              | .error e => kerr (IntoRaise.ofIOError e)
          let withdraw ← Io.sendWithdrawable c bs onResult
          installGateWait scope won unreg withdraw (.userError "VM: the scope was cancelled") kab
  | .sendAllE c cs kk =>
      match scope with
      | none =>
          Io.sendAllRaw c cs (fun r => match r with
            | .ok _    => runK none kk kok kerr kab
            | .error e => kerr (IntoRaise.ofIOError e))
      | some _ => do
          let won ← Std.Mutex.new false
          let unreg ← Std.Mutex.new ((Pure.pure () : IO Unit))
          let onResult : Except IO.Error Unit → IO Unit := fun r => do
            if ← claimGate won then
              let remove ← readRetire unreg
              remove
              match r with
              | .ok _    => runK scope kk kok kerr kab
              | .error e => kerr (IntoRaise.ofIOError e)
          let withdraw ← Io.sendAllWithdrawable c cs onResult
          installGateWait scope won unreg withdraw (.userError "VM: the scope was cancelled") kab
  | .recvTimeoutE c cl d kk =>
      match scope with
      | none =>
          Io.recvTimeoutRaw c cl.schedule d 65536 (fun r => match r with
            | none            => runK none (kk none) kok kerr kab
            | some (.ok d)    => runK none (kk (some d)) kok kerr kab
            | some (.error e) => kerr (IntoRaise.ofIOError e))
      | some _ => do
          let won ← Std.Mutex.new false
          let unreg ← Std.Mutex.new ((Pure.pure () : IO Unit))
          let onResult : Option (Except IO.Error (Option ByteArray)) → IO Unit := fun r => do
            if ← claimGate won then
              let remove ← readRetire unreg
              remove
              match r with
              | none            => runK scope (kk none) kok kerr kab
              | some (.ok d)    => runK scope (kk (some d)) kok kerr kab
              | some (.error e) => kerr (IntoRaise.ofIOError e)
          let withdraw ← Io.recvTimeoutWithdrawable c cl.scheduleCancel d 65536 onResult
          installGateWait scope won unreg withdraw (.userError "VM: the scope was cancelled") kab
  | .sleepE cl d kk =>
    match scope with
    | some s =>
        let won ← Std.Mutex.new false
        let fire : IO Unit := do
          if ← claimGate won then
            runK scope kk kok kerr kab
        let onCancel : IO Unit := do
          if ← claimGate won then
            if ← s.claimCancel then
              kab (.userError "VM: the sleep was cancelled by its scope")
        s.scheduleCancel cl d fire onCancel
    | none =>
        let cancel ← Task.Cancel.new
        let _ ← cl.scheduleCancel d cancel
          (runK scope kk kok kerr kab)
          (kab (.userError "VM: the sleep was cancelled"))
  | .closeE c kk => do
    if (← Io.closeRaw c) then
      runK scope kk kok kerr kab
    else
      kerr (IntoRaise.ofIOError (.userError "Io.closeRaw: the loop refused a close submission"))
  | .ioLeaf act =>
      match scope with
      | none => act none kok kerr kab
      | some _ => do
          let won ← Std.Mutex.new false
          let unreg ← Std.Mutex.new ((Pure.pure () : IO Unit))
          let guardedKok : α → IO Unit := fun v => do
            if ← claimGate won then
              let remove ← readRetire unreg
              remove
              kok v
          let guardedKerr : ε → IO Unit := fun e => do
            if ← claimGate won then
              let remove ← readRetire unreg
              remove
              kerr e
          let guardedKab : IO.Error → IO Unit := fun r => do
            if ← claimGate won then
              let remove ← readRetire unreg
              remove
              kab r
          installGateWait scope won unreg (Pure.pure ()) (.userError "VM: the scope was cancelled") kab
          if ← gateTaken won then
            (Pure.pure () : IO Unit)
          else
            try
              act scope guardedKok guardedKerr guardedKab
            catch e =>
              let remove ← readRetire unreg
              remove
              throw e
  | .leafBlock act => act scope kok kerr kab
  | .throwE e => kerr e
  | .tryE b h => runK scope b kok (fun e => runK scope (h e) kok kerr kab) kab
  | .abortE r => kab r
  | .tryAbortE b h => runK scope b kok kerr (fun r => runK scope (h r) kok kerr kab)
  | .scopeE onScope body => do
      let sc ← match scope with
        | some p => Scope.child p
        | none   => Scope.new
      onScope sc
      runK (some sc) body
        (fun v => do sc.exit; kok v)
        (fun e => do sc.exit; kerr e)
        (fun r => do sc.exit; kab r)
  | .empty    => (Pure.pure () : IO Unit)

/-- A default for the `partial` bind's unreachable fallback — never produced by a real machine. -/
instance : Inhabited (VMOf ε α) where
  default := .empty

/-- **Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
protected partial def bind [IntoRaise ε] : VMOf ε α → (α → VMOf ε β) → VMOf ε β
  | .pure v, f => f v
  | .recvE c k, f => .recvE c (fun r => VMOf.bind (k r) f)
  | .recvTimeoutE c cl d k, f => .recvTimeoutE c cl d (fun r => VMOf.bind (k r) f)
  | .sendE c bs k, f => .sendE c bs (VMOf.bind k f)
  | .sendAllE c cs k, f => .sendAllE c cs (VMOf.bind k f)
  | .closeE c k, f => .closeE c (VMOf.bind k f)
  | .sleepE cl d k, f => .sleepE cl d (VMOf.bind k f)
  | .ioLeaf act, f =>
    .ioLeaf (fun scope kok kerr kab =>
      act scope (fun v => VMOf.runK scope (f v) kok kerr kab) kerr kab)
  | .leafBlock act, f =>
    .leafBlock (fun scope kok kerr kab =>
      act scope (fun v => VMOf.runK scope (f v) kok kerr kab) kerr kab)
  | .throwE e, _ => .throwE e
  | .tryE b h, f =>
      .leafBlock (fun scope kok kerr kab =>
        runK scope b
          (fun v => runK scope (f v) kok kerr kab)
          (fun e => runK scope (h e) (fun v => runK scope (f v) kok kerr kab) kerr kab)
          kab)
  | .abortE r, _ => .abortE r
  | .tryAbortE b h, f =>
      .leafBlock (fun scope kok kerr kab =>
        runK scope b
          (fun v => runK scope (f v) kok kerr kab)
          kerr
          (fun r => runK scope (h r) (fun v => runK scope (f v) kok kerr kab) kerr kab))
  | .scopeE on body, f =>
      .leafBlock (fun scope kok kerr kab =>
        runK scope (.scopeE on body) (fun v => runK scope (f v) kok kerr kab) kerr kab)
  | .empty, _ => .empty

instance [IntoRaise ε] : Monad (VMOf ε) where
  pure := .pure
  bind := VMOf.bind

/-- `IO` as a `VMOf` leaf, so a client's ordinary IO runs in the same machine. The leaf's own failure takes the
raise continuation, exactly as a `throwE` does, mapped once through `IntoRaise.ofIOError`. The catch surrounds
the **lifted action only**: the value continuation then runs outside it, so a failure raised downstream —
including an abort on its way to the request scope — is never reclassified as this leaf's ordinary error. -/
instance [IntoRaise ε] : MonadLift IO (VMOf ε) where
  monadLift act := .ioLeaf (fun _ kok kerr _ => do
    match ← VM.liftStep act with
    | .ok v => kok v
    | .error e => kerr (IntoRaise.ofIOError e))

/-- Raise and catch, for the failure a connection answers rather than dies on. -/
instance : MonadExcept ε (VMOf ε) where
  throw err := .throwE err
  tryCatch body handler := .tryE body handler

/-- The `MonadExceptOf` form, which transformer instances such as `ReaderT` are stated over. `VMOf`'s
`MonadExcept` instance supplies the same two operations. -/
instance : MonadExceptOf ε (VMOf ε) where
  throw err := .throwE err
  tryCatch body handler := .tryE body handler

/-- `finally` over both raise and abort channels: the finalizer runs with the value on success and
with `none` on either failure channel, and the original failure is then re-raised. A finalizer that
fails replaces the original failure, as `MonadFinally` specifies. -/
instance [IntoRaise ε] : MonadFinally (VMOf ε) where
  tryFinally' body finalizer :=
    VMOf.bind
      (VMOf.tryAbortE
        (VMOf.tryE body (fun e => do
          let _ ← finalizer none
          throw e))
        (fun r => do
          let _ ← finalizer none
          .abortE r))
      (fun v => do
        let b ← finalizer (some v)
        return (v, b))

end VMOf

namespace VM

/-- **Attempt**: run `m`, turning a raise into an `Except` value — *wherever* the raise happens, before or
after a suspension: the interpreter carries the catch's stack in every effect's callback, so a handler that
reads a backend and then fails is caught exactly as one that fails at once. An abort is not a raise and is not
caught here.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def attempt [IntoRaise ε] (m : VMOf ε α) : VMOf ε (Except ε α) :=
  .tryE (VMOf.bind m (fun a => .pure (.ok a))) (fun e => .pure (.error e))

/-- **Abort**: the transport's own cancellation, which no `throwE`, `tryE` or `attempt` catches. Only `tryAbort`
handles it. The reason is always `IO.Error` at every raise type `ε`.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def abort {ε : Type} (reason : IO.Error) : VMOf ε α := .abortE reason

/-- **The transport wrapper**: one raw completion whose *own* failure is delivered to the abort channel, so it
is an abort rather than a raise the nearest `tryE` would catch. `act` receives the value continuation and that
failure continuation; it is the only place the classification lives, so a `bind`'s later steps — including a
client's `throwE` — run with the ordinary error channel and stay ordinary. The failure channel is always
`IO.Error`, independent of the raise type `ε`.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def abortOnFailure (act : (α → IO Unit) → (IO.Error → IO Unit) → IO Unit) : VMOf ε α :=
  .ioLeaf (fun _ kok _kerr kab => act kok kab)

/-- **A read with a deadline as the transport's**: a raw read failure aborts at the read. The caller still
decides what a deadline or an end of stream means — the streaming body reader aborts both.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def recvTimeoutTransport (c : Conn) (clock : Clock) (d : Std.Time.Millisecond.Offset) :
    VMOf ε (Option (Option ByteArray)) :=
  abortOnFailure fun kok fail => Io.recvTimeoutRaw c clock.schedule d 65536 (fun
    | none            => kok none
    | some (.ok data) => kok (some data)
    | some (.error e) => fail e)

/-- **A send as the transport's**: a failed raw send aborts.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def sendTransport (c : Conn) (bs : ByteArray) : VMOf ε Unit :=
  abortOnFailure fun kok fail => Io.sendRaw c bs (fun
    | .ok _    => kok ()
    | .error e => fail e)

/-- **A batched send as the transport's**: a failed raw send aborts.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def sendAllTransport (c : Conn) (chunks : Array ByteArray) : VMOf ε Unit :=
  abortOnFailure fun kok fail => Io.sendAllRaw c chunks (fun
    | .ok _    => kok ()
    | .error e => fail e)

/-- **An abort scope**: run `m`, handing an abort to `handler` instead of letting it reach the runner. Without
it, an abort has no catch at all and the machine fails loudly where it resumes.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def tryAbort (m : VMOf ε α) (handler : IO.Error → VMOf ε α) : VMOf ε α := .tryAbortE m handler

/-- **A cancellation scope around `m`.** The scope is created when the node runs, published through
`onScope`, and exited exactly once whether `m` returns, raises or aborts. A scope inside another is created as
its child, so the parent's cancellation reaches it.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def withScope (onScope : Scope → IO Unit) (m : VMOf ε α) : VMOf ε α := .scopeE onScope m

/-- **The request scope**: run `m` and tag how it ended, so a driver distinguishes an ordinary raise, which it
may answer, from a transport abort, which it may only close. The raise carries `ε`; the abort reason stays
`IO.Error`.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def requestScope [IntoRaise ε] (m : VMOf ε α) : VMOf ε (OutcomeOf ε α) :=
  VM.tryAbort (do
    match ← VM.attempt m with
    | .ok v => return .ok v
    | .error e => return .error e)
    (fun reason => return .aborted reason)

/-- The effects, as the operations a client writes with `←`.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def recv {ε : Type} (c : Conn) : VMOf ε (Option ByteArray) := .recvE c .pure
/-- **Read with a deadline**: `none` if `d` elapses first (the peer stalled), `some result` for the read.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def recvTimeout {ε : Type} (c : Conn) (clock : Clock) (d : Std.Time.Millisecond.Offset) :
    VMOf ε (Option (Option ByteArray)) := .recvTimeoutE c clock d .pure
/-- **Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def send {ε : Type} (c : Conn) (bs : ByteArray) : VMOf ε Unit := .sendE c bs (.pure ())
/-- **Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def sendAll {ε : Type} (c : Conn) (chunks : Array ByteArray) : VMOf ε Unit := .sendAllE c chunks (.pure ())
/-- **Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def sleep {ε : Type} (clock : Clock) (d : Std.Time.Millisecond.Offset) : VMOf ε Unit :=
  .sleepE clock d (.pure ())
/-- **Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def close {ε : Type} (c : Conn) : VMOf ε Unit := .closeE c (.pure ())

/-- An `IO` action as a leaf with a value continuation and an `IO.Error` continuation; the failure is mapped
once through `IntoRaise.ofIOError` into the machine's raise continuation. The machine's abort channel passes
through the leaf untouched, so a leaf's failure is an ordinary raise unless a `transport` scope is what
encloses it.
**Awaitability:** vmof — VMOf monad effect; not a direct await form — run via VM.run/runAsync. -/
def ioE [IntoRaise ε] (act : (α → IO Unit) → (IO.Error → IO Unit) → IO Unit) : VMOf ε α :=
  .ioLeaf (fun _ kok kerr _ => act kok (fun e => kerr (IntoRaise.ofIOError e)))

/-- **Run a connection loop** (fire-and-forget: the result is `Unit`; a raise nobody catches fails where the
machine resumes through `OutOfRaise`, and so does an abort nobody scopes — both are `throw`s here rather than
a silent close).
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def run [IntoRaise ε] [OutOfRaise ε] (m : VMOf ε Unit) : IO Unit :=
  VMOf.runK none m (fun _ => (Pure.pure () : IO Unit))
    (fun e => throw (OutOfRaise.toIOError e)) (fun r => throw r)

/-- **Run a machine to a raw cell** (drive it, resolve the cell on completion; a raise nobody catches fails
where the machine resumes through `OutOfRaise`, and an abort nobody scopes fails there too).
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runToCell [IntoRaise ε] [OutOfRaise ε] (m : VMOf ε α) (cell : RawCell α) : IO Unit :=
  VMOf.runK none m (fun v => RawCell.resolve cell v)
    (fun e => throw (OutOfRaise.toIOError e)) (fun r => throw r)

/-- **The private single-shot cell behind `VM.runAsync`.** A native Lean external object with two atomic slots
— an owned result published by a first-wins compare-exchange, and an owned awaited resume closure claimed or
withdrawn by one atomic exchange — so a machine completion and its awaiting continuation coordinate across
threads without a `Std.Mutex`. `vmCellResolve` returns the claimed waiter so the resolver invokes it on the
resolving thread; `vmCellAwait` returns an already-published result so the awaiter resumes inline. Marked
multi-threaded at creation, reports both retained slots to `foreach`, and drops both in its finalizer. -/
private opaque VmCell (α : Type) : Type

/-- **A fresh empty completion cell**, marked multi-threaded at creation.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_vm_cell_new"] private opaque vmCellNew : IO (VmCell α)

/-- **Publish `v` first-wins**, taking ownership of the reference, and report a parked waiter to invoke with
`v` on the resolving thread or `none` when no waiter was parked. A duplicate resolution drops `v` and reports
`none`. The value is marked multi-threaded before publication. -/
@[extern "np_vm_cell_resolve"] private opaque vmCellResolve (cell : @& VmCell α) (v : α) :
  IO (Option (α → IO Unit))

/-- **Park `resume`**, taking ownership of it, or return an already-published result as `some result` (owning
a reference and dropping the unused resume). Crosses the resolver's publication with an atomic exchange
handshake, so exactly one side runs `resume`. The closure is marked multi-threaded before it becomes reachable
from another thread. -/
@[extern "np_vm_cell_await"] private opaque vmCellAwait (cell : @& VmCell α) (resume : α → IO Unit) :
  IO (Option α)

/-- Normalize a pure machine through `tryE`/`tryAbortE` wrappers to its value. A pure body cannot raise or
abort, so those handlers cannot run and the result is the same as running the wrapper. -/
private partial def pureBody? {ε α : Type} : VMOf ε α → Option α
  | .pure v => some v
  | .tryE m _ => pureBody? m
  | .tryAbortE m _ => pureBody? m
  | _ => none

/-- **Spawn a machine and await its result** (run it to a fresh single-shot cell, park `resume` on it). This is
the effect an `async` uses to await a sub-computation — a handler that itself suspends: the machine is driven
with no scope and resolves a private lock-free cell when it finishes, and the caller's continuation is parked on
that cell, which the machine's final resolution fires. A machine wrapped in `requestScope` resolves the cell on
success, ordinary error and abort alike, because all three are values it produced; an unscoped abort has no
value to resolve and fails loudly where the machine resumes.

A pure machine, including `tryE`/`tryAbortE` over a pure body whose handlers cannot run, resumes inline with
no cell and no interpreter step. Any other machine uses the private lock-free cell above (one native
allocation, no `Std.Mutex`): a synchronous completion resolves before the await and resumes inline, a later
completion (including on another thread) claims the parked continuation and runs it on the resolving thread
once, and a duplicate resolution is ignored. The public mutex-guarded `RawCell` API, `runToCell`,
`runAsyncScoped`, and the scoped `runK` path stay unchanged and guarded.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def runAsync [IntoRaise ε] [OutOfRaise ε] (m : VMOf ε α) (resume : α → IO Unit) : IO Unit :=
  match m with
  | .pure v => resume v      -- nothing to suspend on: no cell, no park
  | _ =>
    match pureBody? m with
    | some v => resume v     -- pure body under tryE/tryAbortE: no cell, no runK step
    | none => do
      let cell ← vmCellNew
      VMOf.runK none m
        (fun v => do
          match ← vmCellResolve cell v with
          | none   => pure ()
          | some w => w v)
        (fun e => throw (OutOfRaise.toIOError e))
        (fun r => throw r)
      match ← vmCellAwait cell resume with
      | some v => resume v
      | none   => pure ()

/-- **Run a machine under a cancellation scope.** The scope's token is read at every interpreter step and its
registered timer retirements are run by `cancelNow`; the terminal continuation — value, raise or abort — runs
the scope's cleanup exactly once. Wrap the machine in `requestScope` when the caller wants cancellation and
transport aborts as an `Outcome` rather than a throw.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runAsyncScoped [IntoRaise ε] [OutOfRaise ε] (scope : Scope) (m : VMOf ε α) (resume : α → IO Unit) : IO Unit :=
  match m with
  | .pure v => do
      scope.exit
      resume v
  | _ => do
      let cell ← RawCell.new
      VMOf.runK (some scope) m
        (fun v => do scope.exit; RawCell.resolve cell v)
        (fun e => do scope.exit; throw (OutOfRaise.toIOError e))
        (fun r => do scope.exit; throw r)
      RawCell.await cell resume

end VM

end LeanIn.Runtime

end

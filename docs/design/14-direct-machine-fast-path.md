# 14 — Direct-machine fast-path design and evaluation

This chapter began as a bounded design and benchmark evaluation of whether compiled machine
spawn/select/channel/timer operations can lower directly to handoff/wake/sync primitives without a
per-operation `Task.Async`/`Join`/outcome-cell/closure wrapper. It relates to the M4 spawned/select
compiled surface in #185, the machine-entry substrate in #188, the evaluation tracked by #220,
decisions D33/D36/D38 and D39 in [`docs/decisions.md`](../decisions.md), and the lower-layer runtime contract in
[chapter 13](13-runtime-contract.md). The narrowed fast path recommended by the #220 evaluation is now
implemented by M227 (see [Implemented lowering](#implemented-lowering-m227) and
[M227 measurement on 44d778b](#m227-measurement-on-44d778b)); the candidate's parked native waiter
descriptor and standalone timer lowering remain unimplemented and deferred, as [What is contract and
what is not](#what-is-contract-and-what-is-not) states. The implemented lowering adds no new machine
surface: no authoring syntax, no public API, no awaitability row, no new classifier-recognized
top-level name and no generated declaration name; it moves no scheduler or cancellation policy out of
Lean, and writes no Sealean or zigolean code. CPS (`EAsync`/`Task`)/reference semantics are unchanged,
as are the VM interpreter, the native sync core and the lower-layer contract.

Cross-references: the machine spec and its spawn/select/timer forms are in
[chapter 12](12-machine-spec.md); the authoring model and M4 history are in the
[async workplan](../async-workplan.md); the runtime contract's Lean/native boundary is in
[chapter 13](13-runtime-contract.md).

## Pre-implementation lowering inventory (evaluated at d4669d0)

The compiled forms at the evaluation revision already classify machine operations and lower them onto
a small set of raw runtime leaves. What they did not yet remove was the per-operation task wrapper
around those leaves; the [Implemented lowering](#implemented-lowering-m227) below now removes it on
the ready channel/sync/select paths and the immediate spawn+join collapse, while the fallback and CPS
paths still pay the wrappers recorded here.

### Await and classifier/codegen

- **`awaitOp`** ([`LeanIn/Async.lean:242-259`](../../LeanIn/Async.lean#L242-L259)) is the non-pinned
  backend of the neutral awaiting form. Per call it allocates a fresh `Task.Cancel` and a synthetic
  `Task.Ctx` record (`cancel`, `resume := push`, `routeAt := fun _ => push`, `resumeShared := push`,
  `ownerWake := none`, `executorToken := none`, `local := {}`), then calls `op.step` with a continuation
  that invokes the machine resume. The synthetic context is ownerless by construction: it carries no
  waiter owner route, no executor token and no close-hook capability.
- **Classifier** ([`LeanIn/Async.lean:1086-1240`](../../LeanIn/Async.lean#L1086-L1240)) recognizes the
  generated `Foo.spawn`/`Foo.spawnAwait` names, the `LeanIn.Runtime.RawCell.await`/`new`/`resolve`
  leaves, `LeanIn.Runtime.selectRaw`, `timerRaw`, `timeoutRaw`, `LeanIn.Runtime.Io.sleepRaw`, the
  channel operations (through `classifyChannelOp`), machine calls and callbacks. The matching emission
  (`emitEffect`, [`LeanIn/Async.lean:2113-2395`](../../LeanIn/Async.lean#L2113-L2395)) emits the leaves
  directly into the generated state machine:
  - `.spawnAwait` emits a direct child start through `withAbort` and the caller's done/fail
    continuations (non-pinned), with no cell in the resume path; a pinned body wraps both
    continuations in `PinnedConn.route.commitStart2`.
  - `.awaitOp`/channel operations emitted `Machine.awaitOp` (non-pinned) or
    `PinnedConn.route.awaitOp` (pinned body); the implemented lowering keeps this wrapper on the
    not-ready fallback, while a ready channel/sync/select outcome continues in-step.
  - `.spawn` emits the generated spawn call; the caller joins with `.join` (`RawCell.await`, or
    `PinnedConn.route.commitStart` in a pinned body). The implemented lowering collapses only the
    immediate single-use bound pair to `spawnAwaitWithAbort`; every other spawn shape keeps this path.
  - `.select` emits `selectRaw h0 h1 k`; `.timerRaw` emits `timerRaw` and binds its retirement
    action; `.timeout` emits `deadlineCell` followed by `RawCell.await` on the race cell.
- **Generated `spawn`/`spawnAwait`** ([`LeanIn/Async.lean:3333-3400`](../../LeanIn/Async.lean#L3333-L3400)):
  `Foo.spawnWithAbort` allocates a `RawCell (Except ε α)` with `RawCell.new`, pushes
  `Task.Item.ofAction (Foo.runWithAbort ...)`, and returns the cell as the handle. Its done and fail
  callbacks resolve that cell. `Foo.spawnAwaitWithAbort` pushes the same `runWithAbort` item but
  passes the caller's done continuation directly, so the child's terminal step resumes the parent
  inline on the completing thread and no cell or handle exists.
- **Neutral awaiting capability** ([`LeanIn/Async/Machine.lean:66-90`](../../LeanIn/Async/Machine.lean#L66-L90)):
  the `Awaitable` class and `Machine.awaitOp` choose the backend for a route and operation. Under the
  LeanIn `Machine.Awaitable` instance, a guarded runner in `LeanIn.Async` starts the `Task.Async` under the
  ownerless context and routes a raw `IO.Error` from the computation's synchronous `op.step`, from an
  awaited-token item, or from an item pushed through `resume`/`routeAt`/`resumeShared` once into the
  machine failure channel (compiled finalizers and spawned child-handle settlement follow that fail path;
  `tests/compiled-item-guard-contract.md` CIG1–CIG4). Direct public `LeanIn.Async.awaitOp` keeps its
  signature, has no failure channel and keeps raw-throw propagation; the other limits are the pinned
  `PinnedConnRoute.awaitOp`, generic `Task.Async.spawn` children with no failure value, hand-written
  `Async.finallyWith`/`Process.withSpawn` bodies, and a foreign-context inline callback.

### Runtime primitives behind the compiled leaves

- **Raw completion cell** ([`LeanIn/Runtime/VM.lean:74-146`](../../LeanIn/Runtime/VM.lean#L74-L146)):
  `RawCellState` holds `result : Option α` and `waiters : List (α → IO Unit)`; `RawCellImpl` guards
  them with one `Std.Mutex`. `RawCell.new` allocates that mutex and cell; `resolve` is first-wins and
  takes the waiter list under the lock, running waiters after release; `await` either resumes inline
  from the stored value or appends the continuation to the waiter list, where an abandoned waiter
  stays until resolution and then runs as a no-op closure.
- **`selectRaw`** ([`LeanIn/Runtime/VM.lean:148-165`](../../LeanIn/Runtime/VM.lean#L148-L165)): two
  same-typed `RawCell`s plus a fresh `Std.Mutex Bool` first-wins claim. It registers an `once i`
  closure on both cells; the losing waiter remains registered and ignores its later fire. It has no
  withdrawal of a losing cell registration and no heterogeneous arm or timer support.
- **`timerRaw`** ([`LeanIn/Runtime/VM.lean:166-188`](../../LeanIn/Runtime/VM.lean#L166-L188)): arms
  one shot on a caller-supplied `Task.Cancel` and a caller-owned `RawCell`, returning the wheel
  retirement action. The fire is executor-delivered: the clock callback pushes
  `Task.Item.ofAction (RawCell.resolve cell v)` through `push`; retirement removes the wheel entry
  exactly once and leaves the cell unresolved when the timer is cancelled. The cell, its waiter
  list and the `resolve` item are per-arm wrapper state around the timer wheel.
- **`deadlineCell`** ([`LeanIn/Runtime/VM.lean:190-234`](../../LeanIn/Runtime/VM.lean#L190-L234)):
  allocates a `RawCell (Option α)` and its own `Task.Cancel`, arms `clock.scheduleCancel`, and wraps
  both body completion and deadline fire as `Task.Item.ofAction` pushes that set the timer token,
  retire the entry and resolve the first-wins cell. The timeout lowering then parks on that cell with
  `RawCell.await`.
- **`SelectArm`/`Runtime.select`/`selectOwner`** ([`LeanIn/Runtime/VM.lean:238,367,402,409,460-464,482,771-775,810-822`](../../LeanIn/Runtime/VM.lean#L238)):
  first-ready selection over heterogeneous cell, one-shot timer, retained submitted-operation
  (`SelectArm.submitted` over opaque `Submitted`) and absolute clock deadline (`SelectArm.deadline`)
  arms, with no child task; `Runtime.select` returns `Task.Async ρ` and the owner-lane `selectOwner`
  entry returns `Task.EAsync OwnerArmRefusal ρ` after preflight owner-stop/current-identity/owner-route
  and submitted-lane validation with typed refusals and no shared-route fallback. The current
  implementation allocates a `Task.Join (Except OwnerArmRefusal ρ)` result (plain `select` unwraps
  `.ok`), a `Std.Mutex SelectState`, a `Std.Mutex (Option Nat)` watch-id cell, and per-arm state only
  for arms that register: `.cell` and unspent `.submitted` arms get one `Task.Cancel` and one wrapper
  `Task.Ctx` each, while `.timer` and scheduled future `.deadline` arms get one `Task.Cancel` each (a
  future deadline creates its timer token only when armed, `LeanIn/Runtime/VM.lean:546`); already-spent
  submitted slots are skipped during the scan with no waiter wrapper or token allocation
  (`LeanIn/Runtime/VM.lean:618`), and already-due deadlines are immediately ready and bypass the `Clock`
  timer setup and token (`LeanIn/Runtime/VM.lean:699`). The implementation also holds
  `Task.Join.onReady` registrations for the registered cell and unspent-submitted arms, a
  `Task.Cancel.watch ctx.cancel cancelAct` watch, and withdrawal closures for those registered arms.
  A submitted arm claims its slot atomically once under the select state mutex
  (a ready-barrier arm before/with its pending winner, so a committed winner cannot lose; plain loss
  leaves other arms eligible, owner loss settles `.spentSubmitted "selectOwner"`); timer and deadline
  fire items push `Task.Item.ofAction fireItem` through `ctx.resumeShared` (`selectOwner` uses its
  captured owner route). Settlement unwatches, runs losing withdrawals synchronously, then calls
  `Task.Join.resolveFirst?`; delivery reads the result cell or parks on it. A winning submitted
  arm's shared atomic claim delivers its value once (a second consumer gets `none` or refuses), and a
  losing arm or winner withdraws only Lean registrations without cancelling the submitted operation;
  no public lossless-cancelable receive promise is made, no C-source, weak-memory, FFI or source-level
  end-to-end IO proof is claimed, and no compiler form, classifier-recognized name, `Awaitable`
  instance or awaitability class is added.
- **Sleep, raw** ([`LeanIn/Runtime/Io.lean:8211-8216`](../../LeanIn/Runtime/Io.lean#L8211-L8216)):
  `sleepRaw` allocates one `Task.Cancel` per wait and calls the injected clock's `schedule` with the
  raw resume as its callback. The resume is invoked on the clock's fire thread; there is no cell, but
  the token is per wait and the continuation is the schedule callback rather than a machine-owned
  entry/select token.
- **Channels, mutexes and semaphores** ([`LeanIn/Task/Sync.lean:530-901`](../../LeanIn/Task/Sync.lean#L530-L901)
  and [`LeanIn/Task/Sync.lean:281-426`](../../LeanIn/Task/Sync.lean#L281-L426)):
  `Channel.send` and `Channel.recv` are `Task.Async` steps over the native `ChanCore`; `sendStep`
  takes the native try path (`chanTrySend`) and, on `.full`, allocates a native waiter node and a
  Lean `Item.ofDeferred` retry closure, then registers a stop registration or a `Cancel.watch`
  watcher and attaches a `ChanWaiter` descriptor holding the retry, owner wake, shared route, token,
  stop capability and watch id. `recvStep` mirrors this for `.empty`. `Channel.trySend`/`tryRecv`,
  `Mutex.tryLock` and `Semaphore.tryAcquire` are synchronous IO over the same native core;
  `Mutex.lock` and `Semaphore.acquire` are `Task.Async` steps over `SemCore` that park on native
  waiter nodes. At the evaluation revision a compiled `await` of these operations paid the `awaitOp`
  `Task.Cancel` and synthetic `Task.Ctx`, and a CPS caller still pays the `Task.Async` closure/step and
  `Task.Async.await` `Join` outcome cell. The implemented lowering removes that wrapper on a ready
  outcome and retains it on the `.full`/`.empty`/`false` fallback and parked path.
- **Owner-lane route** ([`LeanIn/Runtime/Net.lean:2389-2620`](../../LeanIn/Runtime/Net.lean#L2389-L2620)):
  `PinnedConnRoute` carries the captured owner-lane verb set: `run`, `closedError`, `onStopItem`,
  `commitStop`, `commitStopOwner`, `cancelStop`, `admissionPush`, `pinnedPush`, `newOpCtx`, `opCtx`,
  `awaitOp`, `commitStart` and `commitStart2`. A pinned-body compiled machine routes its awaits and
  joins through `PinnedConn.route`; `commitStart`/`commitStart2` register the closed settlement under
  the owner stop capability before starting and commit the caller's continuation as an item on the
  owner lane. A refused commit means the stop owns settlement and invokes no caller code. Strict owner
  routes have no shared fallback.

### What each compiled operation allocated or wrapped at the evaluation revision

| operation | wrapper/allocation at the evaluation revision (retained on the fallback path where noted) |
| --- | --- |
| `spawn` + `RawCell.await` | non-collapsed spawn+join: generated `RawCell` (one `Std.Mutex`, result slot, waiter list), `CompletionOf` closure record, `Task.Item.ofAction` start item, waiter list entry on join |
| channel/mutex/semaphore in `async` | not-ready fallback/parked path: `awaitOp` `Task.Cancel` + synthetic `Task.Ctx` per await, `Task.Async` closure/step; on park an `Item.ofDeferred` retry, native node, `Cancel.watch` or stop registration and `ChanWaiter`/semaphore waiter descriptor |
| channel/mutex/semaphore in `cps` | `Task.Async` closure/step and `Task.Async.await` `Join` outcome cell per awaited op |
| `timerRaw` / `timeout` | `RawCell` per arm/race, `Task.Cancel`, wheel entry, `Task.Item.ofAction` fire/resolve hop; timeout also allocates the race `RawCell` and parks on it |
| `sleepRaw` | `Task.Cancel` per wait; continuation is the clock schedule callback |
| `selectRaw` | `Std.Mutex Bool` claim and two `RawCell.await` registrations; losing waiter stays registered as a no-op |
| `Runtime.select` | no-ready fallback path: result `Task.Join`, `SelectState` `Std.Mutex`, watch-id `Std.Mutex`, per-cell-arm `Task.Cancel` + wrapper `Task.Ctx`, per-timer-arm `Task.Cancel`, `Task.Join.onReady`, `Task.Cancel.watch`, withdrawal closures, `Task.Item.ofAction` fire push |

## Candidate direct lowering

The candidate is an **internal and bounded** machine-level operation descriptor consumed by the
compiler's existing forms. It adds no authoring syntax, no public API and no awaitability row. The
descriptor carries:

- **start**: the operation's submission step, run in-step on the executing carrier with the machine
  continuation directly;
- **completion**: the machine continuation and typed outcome for the operation;
- **retirement**: an idempotent action that removes this operation's temporary registration (waiter
  node, timer wheel entry or select arm) without transferring a value or permit;
- **machine-owned cancel token**: one token owned by the entry/finalizer/scope state, or one shared
  token per select entry, rather than one allocated per operation;
- **captured source route/owner-lane capability**: the existing push route and, for a pinned body, the
  existing `PinnedConnRoute` owner-stop commit capability.

The compiler selects this descriptor for the existing spawn/channel/mutex/semaphore/timer/select forms.
The runtime leaf remains the existing native primitive; only the wrapper between the machine
continuation and that primitive changes.

| existing form | candidate direct lowering | existing primitive used | wrapper removed on the direct path |
| --- | --- | --- | --- |
| single-use immediate `Foo.spawn` + `RawCell.await` | collapse to the existing generated `Foo.spawnAwait` direct continuation; no completion cell is created | generated `spawnAwait` push of `runWithAbort` | `RawCell` and its waiter mutex/list; join waiter entry |
| escaping spawn handle | a machine completion cell is kept, because the handle outlives the call site | `RawCell` (or owner-lane completion cell) | no cell removal while the handle escapes |
| channel/mutex/semaphore | attempt the native ready operation in-step with a direct continuation: `trySend`/`tryRecv`/`tryLock`/`tryAcquire`; only park by registering a machine waiter descriptor (continuation + token + route/owner-stop capability) on the existing native waiter node/`ChanCore`/`SemCore` | native sync core (`leanin-core/c/sync_core.c`) try path and native waiter node | `Task.Async` closure/step, `awaitOp` `Task.Cancel`, synthetic `Task.Ctx`, `Item.ofDeferred` retry wrapper, `Task.Join` outcome cell, per-op `Cancel.watch` closure where the machine token/route carries it |
| timer/pure sleep | arm `clock.scheduleCancel` with the machine continuation and a machine-owned token (one per entry/select, not per operation); store the retirement action in the selecting state; a pure sleep or timer needs no `RawCell`; the fire is executor-delivered via push | existing clock timer wheel (`Clock.scheduleCancel`) and executor push | per-op `Task.Cancel`, per-arm `RawCell`/`resolve` hop for the timer itself |
| select | one shared first-wins machine claim state; scan ready arms in list order at call time over cells, channels and timers; register direct arm continuations; withdraw losing arms synchronously before running the winner continuation; a timer arm shares the claim state rather than resolving a `RawCell` | existing `Task.Join` cells, native channel/semaphore waiters and clock timer wheel | result `Task.Join`, `SelectState` `Std.Mutex`, watch-id `Std.Mutex`, `Task.Cancel.watch`, per-arm `Task.Cancel` and wrapper `Task.Ctx`, per-arm withdrawal closures |

The candidate is deliberately narrow: it does not introduce a new awaitability class, a new effect
verb or a new public type. It does not change the CPS reference route, the VM interpreter, or the
native sync core's storage responsibilities.

## Implemented lowering (M227)

The narrowed GO is implemented in the existing compiled-machine lowering in `LeanIn/Async.lean`
(behavior complete at commit `44d778b720a867b1a10cb6bed5bcd92420621fe7`, preceded by the ready
channel/sync and ready-first select commits). It adds no public declaration, public type, attribute,
effect verb, awaitability table row, classifier-recognized top-level name or generated declaration
name; the classifier top-level groups stay the existing 15 `Runtime` and 6 `Async` names (`EN2`), and
no scheduler, cancellation or route policy moves into native code. All lowering changes are inside
generated `step` bodies; the generated declaration family is unchanged.

### Ready channel, mutex and semaphore

- **Recognition and operand binding.** A compiled await of `Channel.send`/`Channel.recv`,
  `Mutex.lock` or `Semaphore.acquire` spelled as the op operand of either `awaitOp` form
  (`LeanIn.Async.Machine.awaitOp` or `LeanIn.Async.awaitOp`, qualified or under an open
  `LeanIn.Task.Sync` namespace) is recognized through the existing generic op-operand resolution
  (`classifyChannelOp`), with no new top-level classifier pattern or effect-naming group. The push,
  channel/mutex/semaphore operand and sent value are bound to fresh locals once and reused by both
  the ready attempt and the fallback wrapper.
- **In-step ready attempt.** The generated step calls the public synchronous
  `Channel.trySend`/`Channel.tryRecv`, `Mutex.tryLock` or `Semaphore.tryAcquire` on those bound
  operands. Ready outcomes — `.sent`, `.value x`, `.closed` (send and recv), or `true` — continue
  directly in-step with the typed result: `SendResult`, `RecvResult α` or `Unit`, with no
  `Task.Cancel`, synthetic `Task.Ctx`, operation context or stop registration.
- **Task-local propagation (0.35.0).** Compiled non-pinned op-route awaits emit the existing
  `Machine.awaitOp` over the public `Machine.ContextRoute (L ρ)` `{ local, push }` route value
  (`ContextRoute.mk __asyncLocal push`), with a specialized LeanIn `Awaitable` instance reading
  `route.local`, a low-priority generic compatibility fallback ignoring local, and a generic
  `StdAsync` `ContextRoute L Unit` instance; that compiled op-route lowering adds no classifier name,
  effect verb, public helper def or awaitability row. Pinned bodies call the local-first
  `PinnedConnRoute.awaitOp __asyncLocal …`; eager helpers accept and forward the local; direct public
  `LeanIn.Async.awaitOp` and `Ctx.unbound` keep empty. There is still no machine-level dynamic
  `withLocal`; #325 `Pinned.spawn` owner-lane behavior is preserved.
- **Pinned-monad local context (issue #334).** `Pinned.local : Pinned Task.Local` (source spelling
  `Pinned.«local»`) reads the ambient local of the enclosing pinned environment and
  `Pinned.withLocal : Task.Local → Pinned α → Pinned α` installs a value in both that environment and
  the step `Task.Ctx` for its scope with lexical restore on the continuation, leaving the outer
  environment unchanged, matching `Task.Async.withLocal`. Both are additive `pinned` awaitability
  rows with no `Awaitable` instance, classifier name or effect verb. The private `PinnedEnv.local`
  field defaults to `{}` and is seeded from the firing step's `Task.Ctx.«local»` at every Pinned
  entry that constructs `PinnedEnv`; `Pinned.bind`/`handle`/`ret`/`fail` thread the environment unchanged,
  and derived `Task.Ctx`/`Task.Item` contexts in `Pinned.spawn`, `Pinned.await`/`awaitTask`/`awaitShared`/`cancelShared`,
  `Pinned.finally`/`finallyEntryPinned`, `Pinned.placeOn`, `PinnedConn.route` and leaf/stop/receive/
  send operations carry it, so a compiled pinned-body machine or hand-written `Task.EAsync` wrapper
  inside `Pinned.withLocal` observes the installed local in `ctx.«local»`. A keep-alive handler
  installs each request with `Pinned.withLocal` without re-seeding the connection-wide environment;
  existing Pinned signatures, refusals and settlement behavior are unchanged. Evidence:
  `tests/local-propagation-contract.md` LP13–LP20 (`new surface` at pinned base
  `919801f4aae2acb81992d727fce05d5dc84fe33e`, pinned green).
- **Wrapped fallback.** `.full`, `.empty` or `false` falls back to the existing blocking wrapper
  (`Channel.send`/`Channel.recv`, `Mutex.lock`, `Semaphore.acquire`) through
  `Machine.awaitOp (Machine.ContextRoute.mk __asyncLocal push) … k fail` for a non-pinned machine or
  `(LeanIn.Runtime.PinnedConn.route c).awaitOp __asyncLocal push … k fail __asyncAbort` for a pinned
  body (the hidden entry `Local` is carried from the entry `ctx.«local»`; compatibility
  `PinnedConnRoute.newOpCtx`/`opCtx` keep their signatures and use bound local else `{}`). The
  fallback therefore retains the existing parking, wake, closed settlement, cancellation, cleanup and
  owner-stop behaviour unchanged.
- **Pinned body and Tier-1 timeout bodies.** A pinned body's ready continuation executes inline on
  its current owner-lane step and runs the caller's continuation on that owner lane; only the
  fallback suspends through the pinned `awaitOp` route. A Tier-1 `timeoutRaw` body over a channel
  send/receive, mutex lock or semaphore acquire uses the same ready/fallback rule; the timeout
  body-element type infers `Unit` for mutex/semaphore (preserving the existing Tier-1 acceptance).

### Ready-first select

- **Recognition and operand binding.** A compiled await of `LeanIn.Runtime.select arm arms` through
  either `awaitOp` spelling is recognized in the same generic op-operand resolution, with no new
  top-level classifier name (`EN2` groups unchanged) and no new public helper. Push, `arm` and `arms`
  are bound once and reused by the ready scan and the fallback wrapper.
- **In-step ready scan.** The generated step scans `arm :: arms` in list order and reads
  `Task.Join.value?` on each `.cell cell onValue` arm. The first ready cell arm maps its value through
  `onValue` and continues directly in-step. `.timer` arms are skipped by the synchronous scan: a
  timer becomes ready only through its executor-delivered fire, so an earlier timer does not beat an
  already-resolved later cell; `.submitted` and `.deadline` arms are likewise skipped by the
  synchronous scan because it does not probe retained submissions or deadlines.
- **Wrapped fallback.** When no `.cell` arm is ready, the generated step calls the existing
  `Runtime.select` wrapper on the same bound `arm`/`arms` through `Machine.awaitOp` (non-pinned) or
  `(LeanIn.Runtime.PinnedConn.route c).awaitOp` (pinned body). The ready scan registers, withdraws
  and claims nothing; the fallback carries the existing first-completion claim, loser withdrawal,
  producer retention, cancellation, timer/deadline retirement and owner-lane commit unchanged.
- **Scope limits.** `selectRaw` is unchanged because `RawCell` exposes no public readiness probe.
  Standalone timer lowering is not implemented (#220 `NO-GO`); a timer arm exists only inside the
  `Runtime.select` fallback, and timer arms are not synchronously ready-scanned; `.submitted` and
  `.deadline` arms are handled only inside that fallback too and are not synchronously ready-scanned.

### Immediate single-use spawn+join collapse

- **Collapse predicate.** An awaited `Foo.spawn push c args` bound to a simple non-anonymous cell
  binder and immediately followed, in the same item list and `try` extent, by an awaited
  `RawCell.await` of that same cell collapses to the generated internal `spawnAwaitWithAbort` direct
  continuation when the cell is single-use and non-escaping: its only occurrence is the join operand,
  and it appears nowhere after the join, including branches, loops, nested binders and type
  ascriptions. No completion cell is created: the generated step contains no `RawCell.new`,
  `RawCell.await`, `RawCell.resolve`, `spawnWithAbort` call, cell state field or intermediate cell
  state.
- **Value shape and abort route.** The child's done continuation maps `v` to `.ok v` and its typed
  fail continuation maps `e` to `.error e`, both into the same join continuation typed
  `Except ε R`. A child typed failure therefore stays an `.error` **value**: a parent typed
  `try`/`catch` is not entered unless the parent itself rethrows or delivers that value. The child
  inherits the caller's `__asyncAbort`, so a child transport abort reaches that abort destination
  directly and is never mapped into the `.error` value.
- **Pinned body, ascription and explicit form.** A pinned body routes the collapse through
  `(LeanIn.Runtime.PinnedConn.route c).commitStart2`, so both delivered branches commit onto the
  connection owner lane and a refused commit, stop or late child runs no caller code. A dropped
  spawn-cell ascription is still type-checked at elaboration (`rfl` equality against
  `RawCell (Except ε R)`). Explicit `Foo.spawnAwait` lowering is unchanged.
- **Retained cell path.** Escaping or stored handles, two joins, multi-use, unbound or anonymous
  spawns, non-adjacent spawn+join with an intervening action (for example MA5/MA10), non-spawn
  `RawCell.await`, and a join ascription mentioning the cell keep the existing
  `spawnWithAbort` + `RawCell` cell path, including the pinned `commitStart` join. MA5–MA7 and
  MA10–MA11 stop, abort, cleanup and owner-lane behavior is preserved.

### Pinned receive eager/fallback lowering exception (P300)

- **Recognition and scope.** A compiled `await` of `PinnedConn.recvWith?` (two or three arguments) or `PinnedConn.recvAsync` (one or two arguments) as the op operand of either `awaitOp` spelling, inside a pinned body whose op operand 0 is syntactically the carried connection (`ctx.conn`), is recognized by private lowering-time helpers. No existing public API/signature/typed-outcome/field or consumer semantic change is made; the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability table row or effect verb and is excluded by EN1, and no classifier-recognized top-level name or generated declaration name is added; classifier groups stay the existing 15 `Runtime` and 6 `Async` names, and `docs/interface.md` awaitability rows are unchanged. Stored, aliased, ascribed or different-`PinnedConn` operands keep the existing generic `(PinnedConn.route c).awaitOp` lowering exactly.
- **In-step eager receive and wrapped fallback.** For a recognized carried no-controls operand, lowering emits the internal pure-headed `PinnedConnEagerAwaitPlan` helper (`PinnedConn.awaitEagerRecvWith?` or `PinnedConn.awaitEagerRecvAsync`, applied with `.run`), which first drains any connection-private lookahead (`takeLookahead`) and then attempts the owner-lane eager buffered receive through `np_ctx_owner_read_buffered` and calls the caller continuation inline on the owner lane when bytes or observed EOF are available. Controls-present, parked or empty buffer, closed/cancelled/error state, first EOF before EOF observation, identity mismatch, or an aliased/stored/ascribed/different-`PinnedConn` operand falls back to the exact existing `(PinnedConn.route c).awaitOp` call with the same typed result and closed-abort/fresh-token/stop-registration semantics. Eager success settles inline with no per-request stop registration, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration; first EOF before EOF observation falls back while repeated EOF is eager. Eager inline continuation is bounded by buffered volume and `MAX_BUF`; no fairness or stack-depth promise is made.
- **Unchanged surfaces.** This exception changes no authoring syntax, awaitability table row, classifier group, generated declaration family or public API; CPS/reference semantics, the VM interpreter, `LeanIn/Task/Sync.lean` and the native sync core are unchanged. The M227 measurement above remains a historical record for its own revision; the more recent paired measurement and limits are in [`docs/PERFORMANCE.md`](../PERFORMANCE.md#p300-owner-lane-no-controls-eager-receivesettlement-fast-path-measured-on-df0a20b-against-f9f2456).

### Evidence and unchanged surfaces

The implemented lowering and its wrapped fallbacks are pinned by the DM3–DM5 structural and runtime
contracts in [`tests/direct-machine-fast-path-contract.sh`](../../tests/direct-machine-fast-path-contract.sh)
alongside the existing DM1/DM2 pins, `EN1`/`EN2` (awaitability table and classifier groups unchanged),
`MA1`–`MA11` (pinned owner-lane, stop, abort, cleanup and MA5/MA10 non-adjacent cell shapes), `LI1`–`LI8`
and `base`, `MI1`–`MI6`, `DC1`–`DC5`, `NA1` and `SL1`–`SL5`. No new public declaration, awaitability
row, effect verb, classifier top-level name or generated declaration name is added; the CPS/reference
implementation, the VM interpreter, `LeanIn/Task/Sync.lean` and the native sync core are unchanged.

## Semantics

The implemented direct lowering preserves the existing public semantics of each form; the following
sections state the cases that must remain true under it.

### Cancellation

- **Token and stop source.** A machine operation's cancel token and stop capability come from the
  existing entry/finalizer/scope/task token, or from the captured owner-lane stop capability for a
  pinned body. A plain-run machine's internal token is not a new public cancellation surface: no new
  handle, API or spelling exposes it.
- **Parked cancellation.** Cancelling a parked operation unlinks its native waiter node (or retires
  its timer watch entry) and its owner-stop registration. It consumes no channel value, semaphore
  permit or mutex slot, and it runs no continuation.
- **Select cancellation.** Cancelling a select claims the shared state as cancelled, withdraws all
  registered arms (cell waiters, channel/semaphore waiter nodes, timer wheel entries) and runs no
  continuation.
- **Claim ordering.** Cancellation after a winner has claimed the select never replaces that winner.
  A cancellation arriving after an operation has been submitted does not preempt already-submitted
  work; it can only affect registrations that have not yet completed.

### Loser settlement

- **First-wins claim.** All select arms share one first-wins claim. At call time, ready arms are
  checked in list order and the first ready arm in that order wins. While waiting, the first arm
  completion to take the claim wins.
- **Synchronous withdrawal.** The winner synchronously withdraws all losing registrations before its
  continuation runs: losing cell waiters are withdrawn, losing timer wheel entries are retired (the
  retirement is idempotent with fire and with the arm token), and losing channel/semaphore waiter
  nodes are unlinked without consuming a value, permit or slot.
- **Producers and retained values.** A select never cancels a producer. When a losing cell has a later
  completion, its value remains available for another awaiter; withdrawal removes only the select's
  own registration.
- **Ordering across suspension kinds.** A timer or virtual-driver fire is executor-delivered via the
  push item; it is never run inline on the thread advancing a virtual clock. A mid-leaf loser (for
  example a body whose effect has already been submitted) keeps its own completion path, and a losing
  cell or channel value is settled by its own primitive, not by the select.
- **Timeout body.** A `timeout`/deadline loser body keeps its own path. There is no forceful
  cancellation of a running body beyond the stop handle that body already holds; retirement is the
  timer's, and first-wins settlement only decides which result the race observes.

### Owner lane

- **Captured route.** A machine operation captures its source route and, in a pinned body, the
  owner-lane capability before any suspension. Non-pinned machines use the inject/shared push route,
  as they do today: `awaitOp`'s source push is the executor's inject and the waiters it registers
  keep the shared fallback.
- **Pinned-body commit.** A pinned-body machine keeps `PinnedConn.route` owner-lane commit
  (`commitStart`/`commitStart2`) and its owner-stop registration. The committed continuation runs on
  the owner lane. A refused commit drops the caller's code and settles with the closed/named error;
  it never runs caller code on the completing carrier.
- **Strict owner routes.** Strict owner routes have no shared fallback: a refused owner push or
  commit is recorded as a refusal, not silently retried on a shared queue.
- **Withdrawal thread.** Internal withdrawal of a losing registration may run on the completing
  thread, but no caller-visible continuation runs on the wrong lane. Continuations resume on their
  captured route or through the owner-lane commit, as the existing forms require.

### Typed outcomes, failure and abort

- **Typed result mapping is unchanged.** `SendResult`/`RecvResult`, `Unit`, `Except` and select's
  mapped result value keep their current shapes and meanings in the direct lowering.
  `IntoRaise` mapping happens once, where the current lowering performs it.
- **Abort is distinct from typed failure.** A transport abort's destination remains distinct from the
  machine's typed `fail` channel: it is not mapped into the raise type and does not enter a typed
  handler. No new error classes are introduced.
- **Wake is a hint, not a transfer.** A native wake still notifies a waiter to recheck the primitive;
  it does not hand a value, permit or slot to the waiter by itself. Cancellation and refusal rules
  above still apply to the recheck.
- **Policy stays in Lean.** Scheduler policy, cancellation policy and route selection remain in Lean.
  The native layer supplies only storage, atomics, waiter node storage and the timer wheel, as
  [chapter 13](13-runtime-contract.md) states.

## Benchmark evaluation

### Scenario and arms

The evaluation uses `perfDispatch --scenario machine-fastpath`. One invocation runs one operator in
one mode on one single-carrier executor with `iterations=1000`; every operation calls `OpSampler`
between raw begin/end clock reads (`OpSampler.beginOp`/`endOp`) and the driver records the nearest-rank
`p50Ns`, `p99Ns` and `p999Ns` of the 1000 per-operation samples plus `nsPerOp` and `wallNs`. The
shapes and fallbacks are the ones recorded in [`bench/PROTOCOL.md`](../../bench/PROTOCOL.md):

- `spawn`: spawns and joins a child returning `i + 1`. `async` uses a compiled `async def` with
  `RawCell.await` (generated `spawn`); `cps` uses hand-written `Task.Async.spawn`/`await`; `direct`
  uses the generated `spawnAwait` direct continuation with no cell.
- `channel`: capacity-one send/recv round trips with verified values. `async` uses compiled `awaitOp`
  on `Channel.send`/`recv`; `cps` uses `Task.Sync.Channel` steps; `direct` uses the public
  `Channel.trySend`/`tryRecv` ready path with send/recv fallback for `.full`/`.empty` and error on
  `.closed`.
- `select`: repeatedly selects over two pre-resolved `Task.Join` cells holding 1 and 2 plus an
  unreached harness timer arm, requiring list-order value 1. `async` awaits `Runtime.select` through
  `awaitOp`; `cps` is a hand-written `Task.EAsync` loop over `Runtime.select`; `direct` is a
  hand-written ready-first `Task.Join.value?` order check with the `Runtime.select` fallback.
- `timer`: `N` sequential 1 ms virtual waits on `Runtime.HarnessClock` under `Runtime.runVirtual`,
  verifying the virtual clock advanced exactly `N * 1_000_000` ns with no pending timer. `async` uses
  compiled `Io.sleepRaw`; `cps` uses `Runtime.Time.sleep`; `direct` is a hand-written
  `clock.schedule` continuation loop with one `Task.Cancel` reused per loop.

At the evaluation revision the `async` arm is the then-current compiled lowering; `cps` is the
`EAsync`/awaitable reference baseline; `direct` is the candidate prototype described above. The direct prototypes call public API only and
do not include compiler state-machine dispatch or native waiter integration; their channel and select
arms measure the ready fast path (fallbacks keep the current path; parked and cancellation paths are
not measured in this arm).

### Provenance and measurement command

Measured on code commit `d4669d05275809efdb96e38eef7d73c814df4b8f` (`d4669d0`) on 2026-12-17, on local
host `guanyin`, 32 online logical CPUs, AMD Ryzen 9 7950X3D 16-Core Processor, kernel `6.18.67`,
NixOS 27.05, with `--pin-cpus none`. The raw records carry `cores=32`, `pinning=0-31`, `kernel=6.18.67`,
`cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor`, and the host load range recorded in them is
`2.92-3.00 / 3.93-3.98 / 4.62-4.64` (1/5/15-minute). No cloud worker was created, reused or deleted.
The raw records are [`bench/results/machine-fastpath-d4669d0.txt`](../../bench/results/machine-fastpath-d4669d0.txt)
and the sidecar is [`bench/results/campaign-d4669d0.md`](../../bench/results/campaign-d4669d0.md).

The record was produced by this 5-cycle interleaved loop:

```bash
M=d4669d05275809efdb96e38eef7d73c814df4b8f
out=bench/results/machine-fastpath-d4669d0.txt
: > "$out"
for op in spawn select channel timer; do
  for cycle in 1 2 3 4 5; do
    if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi
    for mode in "${modes[@]}"; do
      bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" \
        --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch \
        --commit "$M" >> "$out"
    done
  done
done
```

### Median-of-5 results

Each cell is the median over the 5 interleaved cycles of the per-invocation value, in nanoseconds
(`nsPerOp / p50 / p99 / p999`); all rows are measured on `d4669d0`.

| operator | mode | nsPerOp (ns) | p50 (ns) | p99 (ns) | p999 (ns) | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| spawn | async | 2769 | 1393 | 2134 | 14418 | `d4669d0` |
| spawn | cps | 5150 | 3606 | 8406 | 27983 | `d4669d0` |
| spawn | direct | 2266 | 1102 | 1834 | 6813 | `d4669d0` |
| select | async | 1798 | 1092 | 4248 | 10109 | `d4669d0` |
| select | cps | 2033 | 962 | 3266 | 6171 | `d4669d0` |
| select | direct | 517 | 40 | 130 | 221 | `d4669d0` |
| channel | async | 1470 | 511 | 3947 | 6773 | `d4669d0` |
| channel | cps | 1385 | 231 | 2254 | 3807 | `d4669d0` |
| channel | direct | 557 | 80 | 151 | 531 | `d4669d0` |
| timer | async | 2591 | 1823 | 2876 | 16582 | `d4669d0` |
| timer | cps | 2645 | 1994 | 3056 | 7364 | `d4669d0` |
| timer | direct | 2166 | 1654 | 2585 | 6071 | `d4669d0` |

### Findings and attribution

- **spawn.** Direct `spawnAwait` p50 is 1102 ns against the compiled `async` path's 1393 ns
  (`nsPerOp` 2266 vs 2769). The direct shape removes the `RawCell` and its waiter mutex, but the
  gain is modest because the child's executor-delivered step and wake still dominate. The `cps` row
  is 3606 ns p50.
- **channel.** Direct ready path p50 is 80 ns against `async` 511 ns; wall `nsPerOp` is 557 vs 1470 ns
  (`cps` p50 231 ns). The direct try path removes the `awaitOp` `Task.Cancel`/synthetic `Task.Ctx` and
  the `Task.Async` step on each ready send/receive. The per-invocation p50/p99 figures exclude the
  first-use ring allocation and outliers; the raw p999/outlier tail remains in the record.
- **select.** Direct ready-first check p50 is 40 ns against `async` 1092 ns (`cps` 962 ns). The
  direct shape removes the result `Task.Join`, the state mutex, `Cancel.watch` and per-arm cancel
  tokens, replacing them with two `Task.Join.value?` reads on already-resolved cells; the
  `Runtime.select` fallback is only reached when neither cell is ready.
- **timer.** Direct p50 is 1654 ns against `async` 1823 ns (`cps` 1994 ns; `nsPerOp` 2166 vs 2591).
  The direct loop reuses one `Task.Cancel` per invocation instead of allocating one per wait, so the
  gain is modest: the virtual clock advance and driver delivery dominate the wait.
- **Sampling and outliers.** `p50`/`p99`/`p999` are nearest-rank percentiles within each 1000-sample
  invocation, then the median across the 5 interleaved cycles. The raw samples include first-use
  allocation and scheduling outliers, visible in the p999 and `nsPerOp` columns (for example direct
  select's p999 221 ns against p50 40 ns). The single carrier on one local host provides no
  cross-machine ratio and is not a claim about another machine's absolute cost.
- **No profile.** No `perf stat`/`perfstat` counters and no callgrind profile were collected for this
  campaign. Parked and cancellation/close shapes were not rerun; the public-versus-C-direct
  attribution bounds in §14.6 and §14.7 of [`docs/PERFORMANCE.md`](../PERFORMANCE.md) remain the
  reference for parked headroom and are cited here, not replaced.

## Go/no-go and recommendation

**Criterion.** GO for an operator when the direct candidate shows a consistent ≥20% p50 reduction
over the current compiled path across the interleaved medians, without adding a new public surface or
moving scheduler/cancellation policy out of Lean. NO-GO for a standalone lowering when the difference
is within about 10% or within local noise.

Applying the criterion to the medians measured on `d4669d0`:

- **spawn (GO, narrowed).** 1393 → 1102 ns p50 is about 20.9% at the threshold; the direct shape
  already exists as generated `spawnAwait`, so the follow-up is to collapse a single-use immediate
  `spawn` + `RawCell.await` onto it rather than to build a new spawn primitive. An escaping handle
  keeps its cell.
- **channel (GO, narrowed).** 511 → 80 ns p50 (about 84%) supports an in-step ready
  channel/mutex/semaphore path with a direct continuation and no `Task.Async`/`awaitOp` allocation.
  Only the ready path is measured; parked integration is deferred below.
- **select (GO, narrowed).** 1092 → 40 ns p50 (about 96%) supports ready-first direct lowering of
  select over cells/channels/timers with one shared first-wins claim and synchronous loser
  withdrawal.
- **timer (NO-GO standalone).** 1823 → 1654 ns p50 is about 9%, within the ~10% threshold and
  dominated by the virtual clock/driver. Do not build a standalone timer-only lowering; absorb the
  shared-token timer arm only inside the select form.

**Decision.** GO for a narrowed #185 follow-up for (1) select ready-first direct lowering, (2) an
in-step ready channel/mutex/semaphore path with a direct continuation, and (3) collapsing a
single-use spawn + join to the existing `spawnAwait` direct continuation. NO-GO for standalone timer-only lowering. Direct parked channel/sync/select waiter integration — a machine waiter
descriptor on the native sync core — is deferred to the #188 machine-entry substrate work or a
focused follow-up; it is not a separate public surface. Do not port this lowering to
Sealean/zigolean and do not move scheduler, cancellation or route policy into native code. CPS stays
the reference semantics.

**#185 versus #188.** #185 (M4 spawned/select compiled surface) owns the compiler-side lowering in
the existing machine forms: select's ready-first claim and withdrawal, the in-step ready
channel/mutex/semaphore path, and single-use spawn+join collapse to `spawnAwait`, plus the shared
timer arm inside select. #188 (machine-entry substrate) owns the native waiter/route integration
needed to park a machine continuation without a `Task.Async`/`Join` outcome cell; a focused
follow-up may carry that waiter descriptor work.

## M227 measurement on 44d778b

### Provenance and command

Measured on code commit `44d778b720a867b1a10cb6bed5bcd92420621fe7` (`44d778b`) at
`2026-12-17T22:41:45Z` UTC on local host `guanyin`, kernel `6.18.67`, AMD Ryzen 9 7950X3D 16-Core
Processor, 32 online logical CPUs, with `--pin-cpus none` and ambient host load range
`5.04-5.24 / 7.28-7.39 / 6.57-6.59` (1/5/15-minute). The run produced 60 raw records in 5
interleaved cycles alternating the mode order
(`async cps direct` on odd cycles, `direct cps async` on even cycles) with
`--scenario machine-fastpath --iterations 1000 --repeats 1 --pin-cpus none --binary
.lake/build/bin/perfDispatch --commit 44d778b720a867b1a10cb6bed5bcd92420621fe7`. The command was:

```bash
M=44d778b720a867b1a10cb6bed5bcd92420621fe7
out="${TMPDIR:-/tmp}/machine-fastpath-44d778b.txt"
for op in spawn select channel timer; do
  for cycle in 1 2 3 4 5; do
    if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi
    for mode in "${modes[@]}"; do
      bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch --commit "$M" >> "$out"
    done
  done
done
```

Commit `44d778b` carries all implemented lowering behavior; only documentation and module-docstring
edits follow it. The raw 60-line stream was produced by the documented loop but is not committed
under `bench/results/`.

### Median-of-5 results

Each cell is the median over the 5 interleaved cycles of the per-invocation value, in nanoseconds
(`nsPerOp / p50 / p99 / p999`); all rows are measured on `44d778b`.

| operator | mode | nsPerOp (ns) | p50 (ns) | p99 (ns) | p999 (ns) | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| spawn | async | 2317 | 1102 | 1933 | 8516 | `44d778b` |
| spawn | cps | 4880 | 3517 | 5460 | 21031 | `44d778b` |
| spawn | direct | 2265 | 1142 | 1934 | 14808 | `44d778b` |
| select | async | 473 | 90 | 160 | 310 | `44d778b` |
| select | cps | 2079 | 942 | 3457 | 10580 | `44d778b` |
| select | direct | 498 | 50 | 121 | 160 | `44d778b` |
| channel | async | 558 | 101 | 330 | 511 | `44d778b` |
| channel | cps | 1278 | 221 | 2495 | 4539 | `44d778b` |
| channel | direct | 473 | 70 | 140 | 521 | `44d778b` |
| timer | async | 2437 | 1833 | 3176 | 7304 | `44d778b` |
| timer | cps | 2775 | 1944 | 3357 | 13867 | `44d778b` |
| timer | direct | 2271 | 1654 | 3326 | 7704 | `44d778b` |

### Observations and limits

- The direct arm prototypes in `perfDispatch` are the unchanged hand-written public-API shapes. The
  compiled `async` arm now exercises the implemented lowering: spawn is collapsed to the existing
  `spawnAwait` direct continuation, channel uses the ready `trySend`/`tryRecv` path, and select uses
  the ready-first `Task.Join.value?` cell scan. Timer is unchanged because no standalone timer
  lowering is implemented.
- Compared on this run, host and commit: async spawn p50 `1102` vs direct `1142` (old `d4669d0`
  async `1393`); async channel p50 `101` vs direct `70` (old async `511`); async select p50 `90` vs
  direct `50` (old async `1092`); async timer p50 `1833` vs direct `1654` (old async `1823`, with no
  timer code change).
- These are records, not thresholds: no ratio, percentage, speedup target or fixed-worker claim is
  asserted. The run is one local host, one carrier and one commit; the ambient load range above is
  higher than the `d4669d0` run's `2.92-3.00 / 3.93-3.98 / 4.62-4.64`, so cross-run comparison is
  illustrative rather than paired over time.
- The scenario does not measure parked, cancellation or closed paths, nor select/cell registration
  overhead; the timer arm uses `Runtime.HarnessClock` under `Runtime.runVirtual`. No `perfstat` or
  callgrind counters were collected. The raw stream is not committed in this repository.

## What is contract and what is not

This chapter began as a design evaluation and now also records the narrowed runtime lowering
implemented by M227 (ready channel/mutex/semaphore, ready-first select cell scan and immediate
single-use spawn+join collapse). The original candidate's parked native waiter descriptor on the
native sync core and standalone timer lowering remain unimplemented and deferred; `selectRaw` keeps
its existing lowering, CPS/reference semantics are unchanged, and the historical `d4669d0` prototype
evaluation above remains the record of the candidate decision rather than a description of the
implemented compiled path. The benchmark records show what the hand-written public-API prototypes
and the corresponding compiled paths cost on one local host and one carrier; they are evidence for
the bounded decision and the implementation record above, not a threshold contract, a general
speedup guarantee or a proof of parked/cancellation semantics. The limits stated in the benchmark
sections, in the M227 measurement section and in
[`bench/results/campaign-d4669d0.md`](../../bench/results/campaign-d4669d0.md) apply to every number in
this chapter.

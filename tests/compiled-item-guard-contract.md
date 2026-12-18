# Compiled awaited-item guard contract

A compiled `async def` child machine spawned as a `Task.Async` handle catches a raw `IO.Error` thrown by a
caller-supplied `Task.Async` operation it awaits through `LeanIn.Async.awaitOp` (the compiled
`Machine.awaitOp` path), routes the failure once into the machine's failure channel, runs its top-level
`finally do` finalizer before delivering the result, and settles the child handle before the enclosing
`Task.select` or `Runtime.Leaf.race` returns, leaving no unsettled child handle. Normal completion, typed
failure, transport abort and cancellation keep their existing behavior.

## Actor, boundary and observables

- **Actor.** A root `Task.Async` program on one bounded in-process `Runtime.runFresh` driver over a fresh
  single-carrier `Sched.Executor.new LeanIn.Task.Item 256 1`, a spawned compiled child machine declared inline
  with `async def` and a top-level `finally do` finalizer, and the caller-supplied `Task.Async` operation that
  child awaits.
- **Boundary.** The public `LeanIn.Task.Async.spawn` handle, the compiled `async def` entry and generated
  `Machine.awaitOp` lowering, `Task.select`, `Runtime.Leaf.race` with `Runtime.Hooks.new`, `Task.Join.value?`,
  `Task.Join.waiterCount`, `Task.Task.cancel`, `Task.Sync.Channel`, `Task.Item.ofAction`, the awaited context's
  public `resume`/`routeAt`/`resumeShared` routes, and the generated `runWithAbort` entry with a custom
  `AbortDestination`. Observations are held in mutex-guarded slots and an `IO.Ref`/`Std.Mutex` recorder.
- **Given/When/Then per scenario** are stated below. The child machine's finalizer increments a per-run
  counter and a per-run sequence; the enclosing operation records a return sequence when it returns, so a
  finalizer sequence before the return sequence shows the finalizer ran before delivery.
- **Why.** A raw throw from an awaited caller item must not escape the carrier or leave a spawned child handle
  unresolved while `select`/`race` reports completion; the machine's existing failure, finalizer and handle
  settlement paths must carry it.

No scenario reaches a socket, network service, language model, live clock or external filesystem. The only
synchronization is an in-process single-carrier executor, a capacity-1 `Task.Sync.Channel`, public `Join`
gates, and mutex-guarded recorder slots.

## Records

Each invocation prints exactly one record line with prefix `cig1|`, `cig2|` or `cig3|`; fields are
`key=value` separated by `|`, in the order written below. Numeric fields are decimal; enum fields are closed to
the values listed. Message text is asserted only as an equality relation to that record's same-run payload
field (or the stated fixed control payload), never as an unrelated free-form claim.

The subject fields, in order, are:

```text
payload | escaped | escapeKind | escapeMessage | enclosing | returned | winnerIndex |
valueChannel | valueKind | valueMessage | settledAtReturn | handleChannel | handleKind |
handleMessage | waiterCount | leakedChildren | finalizerCount | finalizerSeq | returnSeq
```

`escaped`, `returned` and `settledAtReturn` are `yes`/`no`; `escapeKind`, `valueKind`, `handleKind` and
`typedKind` are `userError`/`other`/`none`; `valueChannel`, `handleChannel`, `normalChannel`, `typedChannel`
and `cancelChannel` are `ok`/`error`/`none`; `enclosing` is `task.select`/`leaf.race`/`none`.

The three scenario record shapes are:

```text
cig1|<subject fields>|normalChannel|normalValue|normalFinalizerCount|typedChannel|typedKind|typedMessage|typedFinalizerCount
cig2|<subject fields>|normalChannel|normalValue|normalFinalizerCount|cancelChannel|cancelKind|cancelMessage|cancelFinalizerCount|cancelEscaped
cig3|<resume subject fields>|<routeAt subject fields>|<shared subject fields>|normalChannel|normalValue|normalFinalizerCount|abortObserverCount|abortReasonMatches|abortTypedHandlerCount
```

For `cig3`, each arm's subject fields are prefixed `resume`, `routeAt` or `shared` with the field name
capitalized: `${arm}Payload`, `${arm}Escaped`, `${arm}EscapeKind`, `${arm}EscapeMessage`, `${arm}Enclosing`,
`${arm}Returned`, `${arm}WinnerIndex`, `${arm}ValueChannel`, `${arm}ValueKind`, `${arm}ValueMessage`,
`${arm}SettledAtReturn`, `${arm}HandleChannel`, `${arm}HandleKind`, `${arm}HandleMessage`, `${arm}WaiterCount`,
`${arm}LeakedChildren`, `${arm}FinalizerCount`, `${arm}FinalizerSeq`, `${arm}ReturnSeq`.

The shell detector validates the exact key order and closed enums before its own Then, and in each invocation
its self-control accepts a canonical record and rejects near misses (`escaped=yes`, `returned=no`,
`settledAtReturn=no`, a broken payload-equality on value or handle message, a wrong error kind, nonzero
`waiterCount`/`leakedChildren`, `finalizerSeq` not before `returnSeq`, wrong/missing control fields, and wrong
abort counts). A detector self-control failure is a setup error (exit 2); a shape-valid record that fails its
own Then is exit 1.

## CIG1 — synchronous raw throw from the awaited step, with `Task.select`

**Actor.** The root `Task.Async` program on a fresh single-carrier driver and the spawned compiled child
machine with its top-level `finally do` finalizer.

**Boundary.** `Task.Async.spawn`, the compiled `async def` entry and `LeanIn.Async.awaitOp` lowering,
`Task.select`, `Task.Join.value?`, `Task.Join.waiterCount` and the mutex-guarded recorder.

**Given.** The caller-supplied operation's step throws `IO.Error.userError "cig1-sync-payload"` synchronously.
Before the subject, the same child runs with the normal operation `(fun k ctx => k (.ok ()) ctx)` (recording
`cig1-normal` as the child's returned value) and with an operation returning
`.error (IO.Error.userError "cig1-typed-payload")` for the child to rethrow as a typed failure; each control
spawns and selects its child and records its finalizer count. The subject child is then spawned and recorded
in a mutex-guarded slot before `Task.select subjectHandle []` is called.

**When.** The driver fires the spawned child's item; the awaited step throws; the guard routes the failure
through the machine failure/completion path, runs the finalizer before delivery, settles the child handle and
lets `Task.select` return `(0, .error e)`. The child handle's `Join.value?` and `Join.waiterCount` are read at
the moment `select` returns, and the finalizer sequence is compared with the return sequence. The whole
`Runtime.runFresh` call is wrapped in a fixture `try ... catch` that records an escaped throw and then reads
the held child handle, so the base behavior is a recorded Then failure rather than a hang or setup error.

**Then.** The subject record has `enclosing=task.select`, `payload=cig1-sync-payload`, `escaped=no`,
`escapeKind=none`, `escapeMessage=none`, `returned=yes`, `winnerIndex=0`, `valueChannel=error`,
`valueKind=userError`, `valueMessage=payload`, `settledAtReturn=yes`, `handleChannel=error`,
`handleKind=userError`, `handleMessage=payload`, `waiterCount=0`, `leakedChildren=0`, `finalizerCount=1`,
`finalizerSeq < returnSeq`; the normal control has `normalChannel=ok`, `normalValue=cig1-normal`,
`normalFinalizerCount=1`; the typed control has `typedChannel=error`, `typedKind=userError`,
`typedMessage=cig1-typed-payload`, `typedFinalizerCount=1`.

## CIG2 — raw throw after real channel resumption, with `Runtime.Leaf.race`

**Actor.** As CIG1 plus a capacity-1 `Task.Sync.Channel` and a sender child program.

**Boundary.** As CIG1 plus `Task.Sync.Channel.recv`/`send`, `Runtime.Leaf.race` with `Runtime.Hooks.new`, and
`Task.Task.cancel`.

**Given.** Controls first run a normal child (recording `cig2-normal`) and a cancellation child parked on a
never-resuming operation whose handle is cancelled by
`Task.Task.cancel h push (.error (IO.Error.userError "cig2-cancel-payload"))` and then observed settled.
The subject operation awaits `Task.Sync.Channel.recv ch`, and after `recv` has parked signals a public `Join`
gate; the root spawns the subject child followed by a sender child that waits on that gate and then executes
`Task.Sync.Channel.send ch ()`. The root records the subject handle (and the sender handle for the leaked
count) in mutex-guarded slots and calls `Runtime.Leaf.race hooks (.ok "cig2-unused") subjectHandle []` (with an
empty loser list the race placeholder value is never used; its type is the child's `Except IO.Error String`
result type).

**When.** The sender's `send` enqueues the value and wakes the parked receiver retry as an `Item.ofDeferred`
carrying the awaited context token; the resumed continuation executes a raw `IO` throw
`"cig2-resumed-payload"`; the guard routes it once to machine fail, runs the finalizer, settles the handle and
lets race return.

**Then.** The subject record has `enclosing=leaf.race`, `payload=cig2-resumed-payload`, `escaped=no`,
`escapeKind=none`, `escapeMessage=none`, `returned=yes`, `winnerIndex=0`, `valueChannel=error`,
`valueKind=userError`, `valueMessage=payload`, `settledAtReturn=yes`, `handleChannel=error`,
`handleKind=userError`, `handleMessage=payload`, `waiterCount=0`, `leakedChildren=0`, `finalizerCount=1`,
`finalizerSeq < returnSeq`; the normal control has `normalChannel=ok`, `normalValue=cig2-normal`,
`normalFinalizerCount=1`; the cancellation control has `cancelChannel=error`, `cancelKind=userError`,
`cancelMessage=cig2-cancel-payload`, `cancelFinalizerCount=1`, `cancelEscaped=no`. `leakedChildren` counts
unresolved handles among the subject and sender children.

## CIG3 — raw throw from cancel-less route-pushed items, with transport-abort control

**Actor.** As CIG1 plus `Task.Item.ofAction`, the awaited context's `resume`/`routeAt`/`resumeShared` routes,
and the compiled `Op.Interface` abort path through generated `runWithAbort`.

**Boundary.** As CIG1 plus `Task.Item.ofAction` passed through the awaited context's three routes and the
compiled `Op.Interface` abort path with a custom `AbortDestination` observer.

**Given.** Controls first run the normal child (recording `cig3-normal`) and a direct `runWithAbort` abort
machine whose scripted `Op.Interface.sendFn` invokes its resume with
`.error (IO.Error.userError "cig3-abort-payload")`, recording the custom abort destination and the typed
handler count. Then three subject arms each spawn a child whose awaited operation step calls `ctx.resume`,
`ctx.routeAt 0` or `ctx.resumeShared` respectively with
`Task.Item.ofAction (throw (IO.userError "<arm>-payload"))` (a cancel-less action), each under its own
`Task.select` or `Runtime.Leaf.race` observation and recording the same subject fields with its arm prefix.

**When.** The driver fires each pushed cancel-less item; the wrapped awaited-context route catches the raw
throw, sets the awaited token, routes fail once, runs the finalizer, settles the child, and returns the
enclosing operation.

**Then.** The normal control has `normalChannel=ok`, `normalValue=cig3-normal`, `normalFinalizerCount=1`; the
abort control has `abortObserverCount=1`, `abortReasonMatches=yes`, `abortTypedHandlerCount=0`; each of the
three arms (`resume`, `routeAt`, `shared`) has `escaped=no`, `escapeKind=none`, `escapeMessage=none`,
`returned=yes`, `winnerIndex=0`, `valueChannel=error`, `valueKind=userError`, `valueMessage` equal to its
same-run `${arm}Payload` field, `settledAtReturn=yes`, `handleChannel=error`, `handleKind=userError`,
`handleMessage` equal to `${arm}Payload`, `waiterCount=0`, `leakedChildren=0`, `finalizerCount=1`,
`finalizerSeq < returnSeq`. The arm payloads are `resume-payload`, `routeAt-payload` and `shared-payload`.

## Commands

Run one scenario per invocation from the repository root:

```bash
nix develop -c bash tests/compiled-item-guard-contract.sh CIG1
nix develop -c bash tests/compiled-item-guard-contract.sh CIG2
nix develop -c bash tests/compiled-item-guard-contract.sh CIG3
```

The fixture performs its bounded setup (`lake build controls`), copies the `controls` link response after
removing its root object, compiles the embedded temporary Lean caller with `lake env lean --stdin -c`, links
it with `lake env leanc` and the socket shim, and runs the driver under the fixture watchdog. It leaves no
tracked or temporary shared state.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | the selected scenario's record and same-run controls hold, and the detector self-control passed |
| 1 | the selected scenario's own Then failed on a shape-valid record |
| 2 | setup failure: build, compile, link, run, watchdog, missing/repeated/malformed record, or a detector self-control that did not accept the canonical record or reject a near miss |

Exit 2 is never a check result: the run did not reach the assertion.

## Reachability and base observation

**Reachability: `red`** for `CIG1`, `CIG2` and `CIG3` at the nominated pre-slice base
`aa369d03d5466ddd944d6def7c1df6986905e923`. The same fixture bytes and base-existing public APIs compile and
run at that base; no cut is staged.

**Base observation / expected failure.** The controls run first and pass. In each subject, the unguarded
awaited item throws a raw `IO.Error` that escapes `Item.fireWith` and `Runtime.runFresh`, is caught by the
fixture's outer `try/catch`, and leaves the subject child's `Join` cell unresolved. The record has
`escaped=yes`, `escapeKind=userError`, `escapeMessage` equal to the subject payload, `returned=no` and
`settledAtReturn=no`, `handleChannel=none`, `leakedChildren>=1` and `finalizerCount=0`; the scenario's own Then
assertion fails with exit 1. This is an assertion red, not a skip, missing fixture, compile/link failure,
setup error, timeout or hang. The external watchdog bounds only unintended hangs and is not a red.

## Limits

- **Caller-child failure mapping.** Direct hand-written `Task.Async.spawn` children whose result type carries
  no failure value cannot map a raw `IO.Error` into an `α`; this contract uses a compiled `async def` child
  whose result is `Except IO.Error String` through `Task.Async.spawn` and observes the settled `Except` value.
- **Foreign-context callback limit.** A raw throw raised inline inside a callback invoked by an item whose
  route or token belongs to another context and which was not pushed through the awaited context routes remains
  outside the guard.
- **Direct public `LeanIn.Async.awaitOp`.** The direct public call keeps its propagation; the contract drives
  the compiled `async def` lowering.
- **Pinned route and hand-written combinators.** `PinnedConnRoute.awaitOp`, hand-written
  `Async.finallyWith`/`Process.withSpawn` bodies and direct generated-body raw IO-lift throws remain outside
  this contract.
- **Queue ordering.** The single-carrier local route's slot order is not used as an ordering promise; CIG2 and
  the cancellation control use a public `Join` gate so the sender/canceller runs only after the subject
  receiver/child has parked.
- **No external system or live clock.** The executor, channels, gates and recorder are entirely in-process.

## Existing regression scope

The existing compiled/task contracts remain unchanged and are re-run alongside this one:
`tests/machine-await-contract.sh` `MA1`–`MA11`, `tests/machine-bracket-contract.sh` `MB1`–`MB17`,
`tests/process-contract.sh` `SS1`–`SS4` and `tests/awaitable-contract.sh` `AC1`. This contract does not edit
those files or any production source.

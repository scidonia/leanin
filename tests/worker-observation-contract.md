# Worker and owner-lane observation contract

The public `Task.Async` computations `LeanIn.Task.Async.currentOwnerLane?` and `LeanIn.Task.Async.worker?` read the context of the step that runs, never the context at computation construction time. This page pins the observations a task or compiled machine may rely on: on a live executor carrier the owner-lane observation reports the opaque executor token and normalized worker and agrees with the firing worker's scheduling metadata; unbound and no-identity synthetic contexts answer `none` for both observations, while a metadata-only synthetic context reports `worker?` metadata and `currentOwnerLane?` `none`, each agreeing with the direct `Ctx.currentOwnerLane?`/`Ctx.worker?` accessors; a continuation delivered to another worker reads the new firing worker; a pinned connection's monadic and compiled owner-lane steps observe the same owner lane, token and carrier; a non-pinned compiled machine awaits under an ownerless operation context and sees `none`; and the four reader pages carry the matching task-op rows and observation paragraphs.

The actor in every Lean scenario is a caller composing public `Task.Async` computations and driving a metered executor or pinned connection. The boundary is the public `Task.Async.currentOwnerLane?`/`Task.Async.worker?` pair composed in `Task.Async` or awaited in a compiled `async def` body, with the executor's public `Sched.Executor.ownerToken`, `Sched.Executor.OwnerToken.same`, `Sched.Executor.metrics`, public `Ctx` constructors/fields and accessors, public `Task.Async.step`/`await`, public pinned pushes and `Runtime.serveGroupCarriers`. No scenario reads a private `OwnerState` or `OwnerToken` representation, private queue/waiter/cell state, or an internal hook; no scenario reaches an external service, a live clock or a model. WO4 uses one same-host loopback client and nothing outside loopback.

**Limits.** The observation is read-only identity data, not a capability or an authorization result: the returned token is compared with `OwnerToken.same` and grants nothing, and `worker?` is writable scheduling metadata. The live carrier scenarios use a two-worker metered executor; no placement, fairness, performance or timing claim is made beyond the worker-ordered metric thread ids read after carriers start. A synthetic context is built only through public `Ctx.unbound`/record fields and never mints an `OwnerToken` or `OwnerState`. The non-pinned compiled scenario pins the documented ownerless operation context and does not claim per-worker ambient context for generated machines. The watchdog bounds setup and unintended hangs only; it is never a scenario assertion.

## Records

The Lean caller prints one `wo|...` line per arm with `|`-separated `key=value` named fields. The shell detector parses named fields and compares operands bound to their intended fields; it never reads a thread id as an index and never checks token presence in text. Every scenario runs its affirmative controls and its same-run near-miss detector controls in one invocation: a mutated record or docs literal must be rejected with exit 1.

```
wo|scenario=WO1|arm=<0|1>|firedTid=<tid>|metricTid0=<tid>|metricTid1=<tid>|lanePresent=<some|none>|laneTokenSame=<true|false>|laneWorker=<w|none>|workerPresent=<some|none>|workerValue=<w|none>|done=1
wo|scenario=WO2|arm=<unbound|synthetic-noidentity|metadata-only|live>|lanePresent=<some|none>|laneValue=<none|some w>|laneTokenSame=<true|false>|workerPresent=<some|none>|workerValue=<none|some n>|directLanePresent=<some|none>|directLaneValue=<none|some w>|directLaneTokenSame=<true|false>|directWorkerPresent=<some|none>|directWorkerValue=<none|some n>|livePresent=<some|none>|done=1
wo|scenario=WO3|phase=<pre|post>|firedTid=<tid>|metricTid0=<tid>|metricTid1=<tid>|lanePresent=<some|none>|laneTokenSame=<true|false>|laneWorker=<w|none>|workerValue=<w|none>|done=1
wo|scenario=WO4|monoLanePresent=<some|none>|monoTokenSame=<true|false>|monoWorker=<w|none>|monoWorkerPresent=<some|none>|monoWorkerValue=<w|none>|monoTid=<tid|none>|monoOutcome=<ok|except|error>|compiledLanePresent=<some|none>|compiledTokenSame=<true|false>|compiledWorker=<w|none>|compiledWorkerPresent=<some|none>|compiledWorkerValue=<w|none>|compiledTid=<tid|none>|compiledOutcome=<ok|except|error>|peerAddrResult=<ok-some|ok-none|refused>|peerAddr=<host:port|none>|metricTid0=<tid>|metricTid1=<tid>
wo|scenario=WO5|compiledLanePresent=<some|none>|compiledLaneValue=<w|none>|compiledWorkerPresent=<some|none>|compiledWorkerValue=<n|none>|compiledCompleted=<yes|no>|liveLanePresent=<some|none>|liveTokenSame=<true|false>|liveFiredTid=<tid|none>|liveLaneWorker=<w|none>|liveWorkerPresent=<some|none>|liveWorkerValue=<n|none>|metricTid0=<tid>|metricTid1=<tid>
```

Thread ids are compared by equality against the worker-ordered `Sched.Executor.metrics` carrier list (`metricTid0` is worker 0's recorded thread id, `metricTid1` worker 1's), and the worker index of a fired step is the position of its `firedTid` in that list.

## WO1 — live carrier identity

**Actor.** A caller composing public `Task.Async` observations and driving a two-worker metered executor.

**Boundary.** `LeanIn.Task.Async.currentOwnerLane?` and `Task.Async.worker?` composed in `Task.Async`, with `Sched.Executor.ownerToken`, `OwnerToken.same`, `Sched.Executor.metrics` and `IO.getTID`; deterministic worker placement uses public pinned pushes of `Item.ofDeferred` rebinding a public runtime-shaped `Ctx` to worker 0 and worker 1.

**Given.** Two metered carriers are started; the worker-ordered metric thread ids are read after they start.

**When.** On each live carrier step (worker 0 and worker 1), the computation runs both observations on the firing context and records the firing thread id, both metric thread ids, lane presence, the `OwnerToken.same` check, the lane worker and the `worker?` value.

**Then.** For each arm `w` in {0, 1}, `firedTid = metricTid<w>`, `lanePresent = some`, `workerPresent = some`, `laneTokenSame = true`, `laneWorker = w`, `laneWorker` equals the position of `firedTid` in the worker-ordered metrics, and `workerValue = laneWorker`. Same-run near-miss controls mutate `laneWorker`, `workerValue`, `laneTokenSame`, `lanePresent`, `firedTid` and a missing field, and the detector rejects each with exit 1.

**Why.** A caller deciding which carrier a step runs on needs the executor's stable opaque identity and normalized worker, and the scheduling metadata must agree with the identity the runtime actually fires.

## WO2 — synthetic and unbound contexts answer `none`

**Actor.** A caller invoking public `Task.Async.step` directly with public contexts, beside a live carrier step.

**Boundary.** Public `Task.Async.step`, `Ctx.unbound`, `Cancel.new`, the observation pair and the direct public `Ctx.currentOwnerLane?`/`Ctx.worker?` accessors.

**Given.** Three public contexts: `Ctx.unbound`; a synthetic context with no recorded identity (`executorToken := none`, `ownerState := none`, `workerKnown := false`, `worker := 7`); and a metadata-only context (`worker := 5`, `workerKnown := true`, `executorToken := none`, `ownerState := none`). A same-run metered carrier step supplies the live control.

**When.** Each observation is run under each context via public `Task.Async.step`, and the direct accessors are read on the same context; the live control runs the same observations on a live carrier step.

**Then.** `Ctx.unbound` and the no-identity context both report `laneValue = none` and `workerValue = none`, equal to their direct accessors, with no default worker `0`; the metadata-only context reports `laneValue = none` and `workerValue = some 5`, each equal to its direct accessor; the live control reports `livePresent = some`, both observations `some`, the lane token same as `Sched.Executor.ownerToken e`, and `laneValue = workerValue`, each equal to its direct accessor. `livePresent` is derived in the caller from the observed `lanePresent` and `workerPresent` fields rather than supplied as a constant. The detector binds every observation field to the corresponding direct-accessor field and rejects same-run near-miss records where `none` becomes `some 0`/`some 5` in a lane field, where a value differs from the direct accessor, where the token check is false, or where a field is missing.

**Why.** A synthetic or unbound step carries no executor identity; `worker?` must expose writable metadata without turning it into ownership or inventing a default worker.

## WO3 — rebound continuation reads the new firing worker

**Actor.** A caller starting a computation on worker 0 of a two-worker metered executor, awaiting a public `Task` handle, and resuming it through a public push targeting worker 1.

**Boundary.** `Task.Async.currentOwnerLane?`, `Task.Async.worker?`, `Task.Async.await`, public `Join.new`/`Join.resolve`, `Item.ofDeferred`, `Sched.Executor.pushPinnedRaw`, `IO.getTID`, `Sched.Executor.metrics`, `Sched.Executor.ownerToken` and `OwnerToken.same`.

**Given.** Two metered carriers with worker-ordered metric thread ids; a computation starts on worker 0 through a public pinned deferred item and awaits a public handle.

**When.** The computation reads both observations before the await and after resume; the handle is resolved with a push targeting worker 1 so the resumed continuation runs with the firing index 1.

**Then.** The pre-suspend record has `phase = pre`, `firedTid = metricTid0`, `lanePresent = some`, `laneTokenSame = true`, `laneWorker = 0` and `workerValue = 0`; the post-resume record has `phase = post`, `firedTid = metricTid1`, `lanePresent = some`, `laneTokenSame = true`, `laneWorker = 1` and `workerValue = 1`. The post lane worker differs from the pre lane worker, each phase's `laneWorker` is the position of that phase's `firedTid` in the worker-ordered metrics, and `post.workerValue = post.laneWorker`. Same-run near-miss controls mutate the post worker back to 0, `laneTokenSame` to false, the pre worker to 1, `workerValue` to disagree with `laneWorker`, and remove a field; the detector rejects each.

**Why.** A continuation delivered to another worker must observe the worker that actually fires it, not the worker where the computation was constructed or suspended.

## WO4 — monadic and compiled pinned-body parity at the worker-bound connection step

**Actor.** The served pinned connection handler on worker 0 of a two-worker metered executor, beside one same-host raw loopback client.

**Boundary.** Public `Runtime.serveGroupCarriers` with `Runtime.loopback 0` and `count? := some 1`, public `Runtime.PinnedConn.route`/`PinnedConnRoute.run`, `Pinned.handle`, `PinnedConn.peerAddr`, the compiled `LeanIn.Async.Machine.awaitOp` spelling through a `PinnedConn`-carried `async def` body, the monadic `Task.Async` body via `Task.EAsync.ofAsync`, and the observation pair with `IO.getTID` and metrics.

**Given.** Two metered carriers; a group route whose handler serves one accepted loopback connection. The handler runs a monadic `Task.Async` observation arm, a compiled `PinnedConn`-carried `async def` arm awaiting both observations with result ascriptions, an owner-only `PinnedConn.peerAddr` control under `Pinned.handle`, and closes the connection.

**When.** The connection owner-lane step executes both observation arms; the loopback client connects and reads to close; the driver records both arms, the owner-only control and the worker-ordered metric thread ids.

**Then.** Both arms report `lanePresent = some`, `tokenSame = true` against `Sched.Executor.ownerToken e`, `worker = 0`, `worker? = some 0`, and equal workers; both firing thread ids equal `metricTid0`; the arms' outcomes are `ok`; `peerAddrResult = ok-some` and the returned address equals the loopback client's recorded local address; the group route reports `ok`. Same-run near-miss controls mutate the compiled worker to 1, compiled `tokenSame` to false, the compiled `worker?` value to disagree with the monadic value, the `peerAddr` result to refused, the returned address, the group route outcome to error, and a missing field; the detector rejects each.

**Why.** The compiled pinned-body spelling and the monadic spelling must observe the same bound connection owner lane, so a pinned machine gets the same identity reading as hand-written monadic code.

## WO5 — non-pinned compiled machine's ownerless operation context answers `none`

**Actor.** A caller running a non-pinned compiled `async def` machine through public `Runtime.run`, beside a same-run live monadic carrier step.

**Boundary.** Compiled `async def` awaited through `LeanIn.Async.Machine.awaitOp` with result ascriptions, public `Runtime.run` and `Runtime.runCarriersWait` on metered executors, `Task.Async.currentOwnerLane?`, `Task.Async.worker?`, `IO.getTID` and `Sched.Executor.metrics`.

**Given.** A non-pinned probe machine whose body awaits both observations as `let lane : Option (Sched.Executor.OwnerToken × Nat) := await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.currentOwnerLane?))` and `let w : Option Nat := await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.worker?))`; the same executable runs a live monadic carrier step on a two-worker metered executor.

**When.** The compiled machine runs through public `Runtime.run` under the non-pinned `Machine.awaitOp` ownerless operation context; the live control runs through `Runtime.runCarriersWait` on the two-carrier metered executor.

**Then.** The compiled record has `compiledLanePresent = none`, `compiledWorkerPresent = none` and `compiledCompleted = yes`. The live monadic control has `liveLanePresent = some`, `liveTokenSame = true`, `liveWorkerPresent = some`, and its `liveFiredTid` equals `metricTid<w>` where `w = liveLaneWorker` is the position of the fired thread id in the worker-ordered metrics and `liveWorkerValue = w`. Thus compiled and live presence differ in both observations while the declarations are present and the same-run live control returns `some`. Same-run near-miss controls mutate the compiled `none` to `some`, the live `some` to `none`, the live worker value, the live thread id and a missing field; the detector rejects each.

**Why.** A non-pinned compiled machine has no firing context threaded into its generated await lowering; the observation pair must answer `none` there rather than inventing a lane, while the same declarations answer `some` on a live carrier step.

## WO6 — documentation and awaitability literal detector

**Actor.** A reader/verifier invoking the pure-text documentation detector over the four reader pages.

**Boundary.** Pure text over `docs/interface.md`, `docs/async-guide.md`, `docs/design/12-machine-spec.md` and `docs/design/07-compiled-machines.md`; no Lean build, compile, link, loopback client or clock.

**Given.** The four pages with the two task-op rows and the `**Worker and owner-lane observations.**` paragraph on each page, separated by blank lines from existing note blocks, with existing task-op rows, MA17-pinned rows, MI6 needles and other anchors retained.

**When.** The detector extracts the `### Awaitability table` region and `#### task-op` block from `docs/interface.md` and the named bold-headed paragraphs from all four pages, then checks the exact rows, signatures, compiled and monadic spellings, behavior phrases, retained row counts, ten class headings, retained rows, notes and anchors.

**Then.** All required task-op rows and exact bound paragraph literals are present inside their named blocks and the retained anchors remain, including every existing compiled-form and "What you can await" table row and the CIG4 PR-g row status phrases in that row's status cell. Same-run self-controls build a canonical copy by replacing any existing new rows and paragraph blocks with the canonical required ones, require exit 0 on that copy, and require exit 1 for near-miss copies with a removed new row, a removed paragraph claim, a removed retained task-op row, a removed row-count anchor, a removed retained table row or PR-g status phrase, removed retained anchors, an overgeneralized `worker?` `none` condition, and swapped or inverted signature/type, metadata/identity, monadic `Task.Async` bind/`Task.Async.await` composition and pinned/non-pinned relations.

**Why.** The reader pages advertise the task-op observations and their limits; the rows and paragraphs must bind the declaration names to their signatures, awaitability spellings and behavior so readers do not infer a capability or a new awaitability form.

# Local propagation contract

A compiled `async def` machine carries its entry `LeanIn.Task.Local` in a hidden fixed runner parameter
seeded from the entry `Ctx.local`. Awaited op-route operations observe that value through the route-value
design below, and every bypass — a direct machine call, compiled `spawn`/`spawnAwait`, immediate spawn+join
collapse, kept callbacks and finalizers, and a Tier-1 `timeoutRaw` body over an op-route await — receives
the caller's hidden local. Pinned-body compiled awaits and their finalizers carry the entry `Local` through
the public `PinnedConn.route.run` bound context and local-first route await, while `route.newOpCtx`/`opCtx`
keep their compatibility signatures and answer the bound context's local or empty; public generated pinned
`run` and `WorkerBinding.run` / `OwnerSession.step` / `StreamJobOwner.start` obey their documented entry
rules. Public entry signatures stay unchanged: direct public `run`, `spawn` and `spawnAwait`, direct public
`LeanIn.Async.awaitOp`, `Ctx.unbound`, unbound `route.newOpCtx`/`opCtx`, and `StreamJobOwner.start` keep
the default-empty `Local`.

## Route-value design

A non-pinned compiled op-route await does not introduce a separate awaiting method or effect verb: the
compiler wraps the machine's hidden `__asyncLocal` and the authored push route into a public route value
`LeanIn.Async.Machine.ContextRoute` — `Machine.awaitOp { «local» := __asyncLocal, push := push } op ...`
(`Machine.ContextRoute.mk __asyncLocal push`) — and calls the existing `LeanIn.Async.Machine.awaitOp`
(also reached from the `LeanIn.Async.awaitOp` source spelling). `ContextRoute (L ρ : Type)` pairs a
`«local» : L` field with an underlying `push : ρ` route.

The LeanIn backend supplies a specialized `Machine.Awaitable` instance for
`ContextRoute LeanIn.Task.Local (LeanIn.Task.Item → BaseIO Unit)` over `Task.Async α`: it runs the awaited
computation under an ownerless operation context whose ambient `«local»` is `route.«local»`, with the
guarded route/token/failure-ownership behavior and `route.push` as the inject route. A low-priority generic
compatibility `Machine.Awaitable (ContextRoute L ρ) op α` instance delegates to the underlying
`Awaitable.await route.push ...` and ignores the local value, so existing custom routes and direct
`Machine.awaitOp push op` callers keep compiling and keep their default-empty/unchanged behavior; the LeanIn
plain-route instance delegates to the context-route instance with `{ «local» := {}, push := push }`.
`LeanIn.Async.StdAsync` supplies a generic `ContextRoute L Unit` instance for `Std.Async.Async` that ignores
the local value. A pinned-body machine does not use `ContextRoute`: its op-route awaits still lower through
the local-first `(LeanIn.Runtime.PinnedConn.route c).awaitOp` with the hidden entry local; `PinnedConnRoute`'s
`newOpCtx`/`opCtx` compatibility fields take no local argument and use the per-run bound context's local when
bound, otherwise empty. `finallyEntryPinned` builds its cleanup operation context with the entry
`ctx.«local»`, and the pinned eager-receive helpers forward the supplied local on every `awaitOp` fallback.
`WorkerBinding.run` and `OwnerSession.step` build their root context with the submitting step's
`ctx.«local»`; the IO entry `StreamJobOwner.start` has no submitting context and uses the default-empty local.

## Actor, boundary and mock shape

**Actor.** A public-API Lean probe compiled from one delimited row block of
`tests/local-propagation-contract.lean` against the selected tree. It drives compiled `async def` machines
and public `Task.Async` computations with public `LeanIn.Task.Async.withLocal` / `Async.«local»`, public
`LeanIn.Task.Ctx.unbound`, `Task.Cancel`, `Task.Item` and `LeanIn.Task.Item.fireWith`; LP7/LP8 drive one
public `Runtime.serveGroupCarriers` handler on a fresh one-carrier executor with a staged same-host loopback
Python client; LP9/LP10 drive fresh public `Runtime.startCarriers` carriers, `Runtime.WorkerBinding`,
`Runtime.StreamJobOwner`/`Runtime.StreamMailbox` and `Runtime.OwnerSession` with public `Event`/mutex gates.

**Boundary.** Public compiled machine entries and generated forms (`name`/`name.run`/`name.spawn`/
`name.spawnAwait`/`name.spawnAwaitWithAbort`/`name.spawnWithAbort`), public awaited-operation contexts via the
existing `LeanIn.Async.awaitOp` and `LeanIn.Async.Machine.awaitOp` spellings and the public
`Machine.ContextRoute` route value / `Machine.Awaitable` instances, public kept callback and `finally do`
finalizer entries, public `LeanIn.Runtime.timeoutRaw`, public `LeanIn.Runtime.HarnessClock`, public
`PinnedConn.route`/`route.run`/`newOpCtx`/`opCtx`/`awaitLeaf`, public `Runtime.serveGroupCarriers`,
`Runtime.loopback`, `Runtime.sharedPush`, `Runtime.startCarriers`/`Carriers.stop`/`Carriers.join`/
`Carriers.loopObservations`, `Runtime.Spawn.spawnOn`, `Runtime.WorkerBinding.forWorker`/`.run`,
`Runtime.StreamJobOwner.start`/`.submit`/`.close`/`.awaitDone`, `Runtime.StreamMailbox.Job`/`Ticket.await`,
`Runtime.OwnerSession.new`/`.step`, and public `Local` fields (`requestId`, `deadline`, `trace`). Every row
uses only pre-S3 public API and pre-S1 `Local` fields, so the same row source compiles unchanged at base
`1640384ff664d64f75256c5df079621af6342efb`.

**Mock shape.** LP1–LP6 use deterministic single-threaded public-API driving: a hand-driven `Task.Async` step
with public `Task.Ctx.unbound` and `Async.withLocal`, a public `Task.Item` queue
(`Item.ofAction`/`Item.fireWith`) for compiled spawn/spawnAwait/collapse instead of an executor thread, and
a fresh public `HarnessClock` for LP6. LP7/LP8 use one fresh one-carrier executor
(`Sched.Executor.new LeanIn.Task.Item 256 1`), public `Runtime.serveGroupCarriers` on
`Runtime.loopback 0` with `count? := some 1`, `forceHandoff := true` and an announce address, plus one
staged same-host loopback Python client (`$tmp/lp-client.py`) connecting once to admit the handler; the
handler records via public IO and the client receives EOF when the route closes. LP9/LP10 use one fresh
one-worker executor (`Sched.Executor.new LeanIn.Task.Item 256 1`) with public `Runtime.startCarriers`,
an owner-tid gate (`Runtime.Carriers.loopObservations`), and public `Std.Mutex`/`Std.Condvar` `Event`
gates (the same pattern as `tests/stream-job-ownership-contract.lean`). No live-clock assertion or
elapsed-time measurement is made, and no external network service, model, filesystem value input or
private helper is reached; the loopback peer is same-host only. Setup handshakes are bounded: LP9/LP10
poll the owner-tid gate with `IO.sleep 1` (bounded by a finite fuel loop), LP7/LP8 use a staged client
whose `socket.create_connection` has `timeout=60`, and the external watchdog is the outer bound over all
rows. None of these waits is a `Then` or an elapsed-time assertion.

## Container and row isolation

`tests/local-propagation-contract.lean` is a single container: a common prefix (imports, record/print
helpers, `Sink` item queue, `runMachine` driver, shared `Local`/`Event`/direct-run helpers) followed by row
blocks delimited by `-- @row LPn` and `-- @row-end LPn` for `LP1`–`LP10`. Each row block defines its own
probe machines and its own root `public def main`.

For each invocation, `tests/local-propagation-contract.sh` validates that every `LP1`–`LP10` row has exactly
one start and one end marker in order with no nesting/overlap and a non-empty common prefix before the first
marker, then extracts the common prefix plus only the selected row block with `awk` into a fresh `mktemp`
file. It compiles that file with `lake env lean --stdin -c`, links it with `lake env leanc` against the
built LeanIn static and native archives, and runs it under an external watchdog. LP7/LP8 start the probe in
the background, wait for its `lp|ready=127.0.0.1:<port>` announce line, run the staged same-host Python
client once, then wait for the probe and read its single record line. A whole-container compile is never
performed: later Service rows can be added as new delimited blocks without breaking the base compilation.
The common prefix and each row are deterministic; records are validated for exact ordered field shape with
a repeated/reordered/missing/empty-field parser self-control before each run.

## Rows LP1–LP10

`Local` identity is bound through two non-default fields: entry `{ requestId := 11, trace := "lp-entry" }`
(rendered `11:lp-entry`) and per-op span `{ requestId := 33, trace := "lp-child" }` (rendered
`33:lp-child`); the empty `Local` renders `0:`.

| ID | Scenario | Given / When | Then (observable record fields) |
| --- | --- | --- | --- |
| **LP1** | Entry `Async.withLocal` → compiled machine → awaited `Task.Async.local`, paired with default-empty public-entry controls | A compiled machine awaits `LeanIn.Async.awaitOp push Task.Async.«local»` and returns the `Local`; the probe steps the machine under `Task.Async.withLocal entryLocal`. The same row also invokes public generated `run` directly, public generated `spawn` and `spawnAwait` with child items fired through the test queue, the direct public `LeanIn.Async.awaitOp push Task.Async.«local»`, and a public `Task.Ctx.unbound` stepped through `Task.Async.«local»`. | `entry=11:lp-entry`, `observed=11:lp-entry`, and the paired default-empty fields `publicRun=0:`, `publicSpawn=0:`, `publicSpawnAwait=0:`, `directAwaitOp=0:`, `ctxUnbound=0:`. At base the entry clause observes the empty local: `observed=0:` (own assertion red), while the paired public controls stay `0:`. |
| **LP2** | Per-op `Async.withLocal` scope and restore | Inside one compiled body, the first awaited op is `awaitOp push (Task.Async.withLocal childSpan Task.Async.«local»)` and the second is `awaitOp push Task.Async.«local»`; the machine runs under `withLocal entryLocal`. | `entry=11:lp-entry`, `span=33:lp-child`, `scoped=33:lp-child`, `after=11:lp-entry`. At base `scoped=33:lp-child` holds but the following op observes `after=0:` (own assertion red). |
| **LP3** | Direct compiled machine call | A parent compiled machine under `withLocal entryLocal` awaits a callee machine through its generated `run` (`await (lp3Callee.run push)`); the callee awaits `Task.Async.local`. | `entry=11:lp-entry`, `observed=11:lp-entry`. At base the callee observes `observed=0:` (own assertion red). |
| **LP4** | Compiled `spawn`, explicit `spawnAwait`, immediate collapse and retained spawn inheritance | A parent compiled machine under `withLocal entryLocal` starts one child through a retained non-collapsed `spawn`+`RawCell.await` pair (an intervening pure statement prevents collapse), one through explicit `spawnAwait`, and one through an adjacent single-use bound `spawn`+`RawCell.await` pair that triggers the collapse lowering. Every child awaits `Task.Async.local`; the parent returns the three observed locals comma-joined. | `entry=11:lp-entry`, `observed=11:lp-entry,11:lp-entry,11:lp-entry` (retained spawn, explicit spawnAwait, collapsed child in order). At base all three observe empty: `observed=0:,0:,0:` (own assertion red). |
| **LP5** | Kept callback and finalizer observe Local | A compiled body declares a callback invoked twice (kept, not inlined) and a top-level `finally do` finalizer; both await `Task.Async.local` and append their observed local to a shared `Std.Mutex (List String)`. The machine runs under `withLocal entryLocal`. | `entry=11:lp-entry`, `driver=ok:done`, `seen=11:lp-entry,11:lp-entry,fin:11:lp-entry` (two callback invocations then the finalizer). At base all three observe empty: `seen=0:,0:,fin:0:` (own assertion red). |
| **LP6** | Tier-1 `timeoutRaw` over an op-route await observes Local | A compiled body under `withLocal entryLocal` awaits `LeanIn.Runtime.timeoutRaw push clock (offset 1000) (LeanIn.Async.Machine.awaitOp push Task.Async.«local»)` with a fresh public `HarnessClock` (never advanced); the body's op resolves immediately and wins the race. | `entry=11:lp-entry`, `observed=some:11:lp-entry`. At base the timeout body's awaited local is empty: `observed=some:0:` (own assertion red). |
| **LP7** | Pinned-body entry Local through `PinnedConn.route.run`, unbound `route.newOpCtx`/`opCtx` and public generated pinned `run` controls | A public `Runtime.serveGroupCarriers` handler on a fresh one-carrier executor receives `pc` and calls `(PinnedConn.route pc).run (fun pc' => Task.Async.withLocal entryLocal (lp7PinnedMachine pc' push))`, where the compiled pinned machine awaits `Task.Async.«local»`; in the same row the handler builds unbound `route.newOpCtx push` and `route.opCtx cancel push` and waits on the public generated `lp7PinnedMachine.run pc push` direct entry through `PinnedConn.awaitLeaf`. | `entry=11:lp-entry`, `observed=11:lp-entry`, paired controls `unboundNew=0:`, `unboundOp=0:`, `publicRun=0:`. At base the route body's awaited pinned op observes empty: `observed=0:` while the three controls hold `0:` (own assertion red). |
| **LP8** | Pinned compiled finalizer and body await local under `route.run`, paired direct public pinned `run` control | A compiled pinned-body machine with top-level `finally do` awaits `Task.Async.«local»` in its body and in its finalizer (which appends `fin:<tag>` to a public mutex list), driven under `(route pc).run (fun pc' => Task.Async.withLocal entryLocal (lp8PinnedMachine pc' push finRoute))`; in the same row the direct public `lp8PinnedMachine.run pc push finDirect` entry is awaited through `PinnedConn.awaitLeaf`. | `entry=11:lp-entry`, `body=11:lp-entry`, `fin=fin:11:lp-entry`, paired controls `publicBody=0:`, `publicFin=fin:0:`. At base body and finalizer observe empty: `body=0:`, `fin=fin:0:` while the direct control holds `0:`/`fin:0:` (own assertion red). |
| **LP9** | `WorkerBinding.run` caller Local inheritance with `StreamJobOwner.start` empty control | On a fresh one-worker executor with public `Runtime.startCarriers` and an owner-tid gate, a spawned task awaits `Task.Async.withLocal entryLocal (Runtime.WorkerBinding.run b Task.Async.«local»)`; the same row starts a public `Runtime.StreamJobOwner.start b 1` handler that awaits `Task.Async.local`, submits one job, awaits its ticket and drains the owner. | `entry=11:lp-entry`, `observed=11:lp-entry`, paired control `control=ok:0:`. At base `WorkerBinding.run` observes empty: `observed=0:` while the IO-entry control holds `ok:0:` (own assertion red). |
| **LP10** | `OwnerSession.step` caller Local inheritance | On a fresh one-worker executor with public `Runtime.startCarriers` and an owner-tid gate, a public `Runtime.OwnerSession.new b 0` session executes `Runtime.OwnerSession.step session (fun s => do let l ← Task.Async.«local»; return (l, s + 1))` submitted under `Task.Async.withLocal entryLocal` from a spawned task. | `entry=11:lp-entry`, `observed=11:lp-entry`. At base the closure observes empty: `observed=0:` (own assertion red). |

**Preservation — context-independent awaitability (not a new scenario).** No new behavior boundary is
claimed for the classifier's recognized names or awaitability rows; the existing pins are the evidence:
`nix develop -c bash tests/effect-naming-contract.sh EN1` (awaitability table completeness/truthful labels)
and `nix develop -c bash tests/effect-naming-contract.sh EN2` (classifier groups agree with the table in both
directions), plus existing `nix develop -c bash tests/executor-contract.sh SC15-O1` for Local
inheritance. These are cited as preservation rather than written as a new scenario that would pass at base.

## Base-red observation at `1640384`

The nominated base revision is `1640384ff664d64f75256c5df079621af6342efb`. The intended compiled-machine
local-propagation and pinned-route/binding boundary exists at that revision (compiled machines,
`Async.withLocal`, `Task.Async.local`, generated `run`/`spawn`/`spawnAwait`, callbacks/finalizers,
`timeoutRaw`, `PinnedConn.route.run`/`newOpCtx`/`opCtx`/`awaitLeaf`, `Runtime.serveGroupCarriers`,
`WorkerBinding.run`, `OwnerSession.step` and `StreamJobOwner.start` all compile), but awaited operation
contexts, generated entries, pinned route awaits/finalizer cleanup, `WorkerBinding.run` and
`OwnerSession.step` run with the empty `Local`. LP1–LP10 are therefore assertion-red rows at that revision:
the same row source compiles and runs, and the row's own `Then` comparison fails because the record carries
an empty-local value (`0:` or `some:0:`) instead of the entry local. The paired default-empty controls in
LP1 (`publicRun`, `publicSpawn`, `publicSpawnAwait`, `directAwaitOp`, `ctxUnbound`), LP7 (`unboundNew`,
`unboundOp`, `publicRun`), LP8 (`publicBody`, `publicFin`) and LP9 (`control`) are asserted in the same
record and stay `0:`/`ok:0:`/`fin:0:`; they are part of the assertion-red rows rather than standalone
control rows. No staged cut is used.

`tests/local-propagation-contract.sh BASE` stages an isolated archive of the base revision with `git archive
... | tar -x -C <fresh mktemp outside the repository>`, copies these three contract files into that archive,
builds the base tree there, and runs the same row source against it (including the same shell-staged
loopback client for LP7/LP8). It observes every row LP1–LP10 exiting `1` at the row's own `Then` failure
with its record; there is no standalone control row. `BASE-LPn` selects one row against the same isolated
archive. The worktree and base archive are not modified by base mode.

## Record grammar and exit status

Each row prints one line `record:localpropagation|case=LPn|key=value|...` with the exact field order in the
script's `lp*_fields` arrays. Option values render `none` or `some:<value>`; `Local` values render
`<requestId>:<trace>`; the empty local renders `0:`.

| Status | Meaning |
| --- | --- |
| 0 | every assertion of the selected row's `Then` holds, or BASE observed every expected base red outcome |
| 1 | the selected row's own `Then` failed (field value mismatch), or BASE did not observe the expected red outcome |
| 2 | a setup condition before the assertion: unknown selector, missing/malformed/unpaired row marker, build/compile/link/run failure, watchdog expiry, probe setup error, missing or malformed/repeated record, parser self-control failure, base archive extraction failure or absent base source |

## Commands and build recipe

From the repository root:

```bash
nix develop -c bash tests/local-propagation-contract.sh LP1
nix develop -c bash tests/local-propagation-contract.sh LP2
nix develop -c bash tests/local-propagation-contract.sh LP3
nix develop -c bash tests/local-propagation-contract.sh LP4
nix develop -c bash tests/local-propagation-contract.sh LP5
nix develop -c bash tests/local-propagation-contract.sh LP6
nix develop -c bash tests/local-propagation-contract.sh LP7
nix develop -c bash tests/local-propagation-contract.sh LP8
nix develop -c bash tests/local-propagation-contract.sh LP9
nix develop -c bash tests/local-propagation-contract.sh LP10
nix develop -c bash tests/local-propagation-contract.sh BASE
nix develop -c bash tests/local-propagation-contract.sh BASE-LP1
```

Each non-BASE invocation builds `LeanIn:static` and the native link archives if needed with `lake build
LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core` (and
`@leanin-core/LeanInCore:static.export` when `leanin-core/lakefile.lean` exists), extracts the selected row
into `$tmp/LPn.lean`, compiles with `lake env lean --stdin -c`, links into `$tmp` with `lake env leanc` against
the same archives and `-luv`, and runs it under `timeout` (`LEANIN_LOCAL_PROPAGATION_WATCHDOG`, default 120
seconds; `LEANIN_LOCAL_PROPAGATION_BUILD_WATCHDOG`, default 1800 seconds). BASE bounds each inner base
invocation with `LEANIN_LOCAL_PROPAGATION_BASE_WATCHDOG` (default 2400 seconds) and uses
`LEANIN_LOCAL_PROPAGATION_BASE_REV` (default `1640384ff664d64f75256c5df079621af6342efb`).

## Limits

- LP1–LP6 drive steps in one thread through public `Task.Item.fireWith`, not through a scheduler, carrier
  loop, socket or timer wheel; LP6's `HarnessClock` is never advanced so the deadline arm never fires and only
  the immediate op-route winning path is asserted. LP7/LP8 use one fresh one-carrier executor and one
  same-host loopback connection through public `Runtime.serveGroupCarriers`, waiting on the ready announce
  line and client EOF; no timing, throughput or scheduling-order claim is made. LP9/LP10 use fresh public
  `Runtime.startCarriers` carriers with owner-tid and `Event` gates, and make no timing or throughput claim.
  All waits are setup handshakes, not assertions: LP9/LP10's owner-tid gate polls
  `Runtime.Carriers.loopObservations` with `IO.sleep 1` inside a finite fuel loop, LP7/LP8's staged client
  uses `socket.create_connection(..., timeout=60)`, and the external watchdog is the outer bound.
- The base-red mode builds the isolated archive from source with the same public recipe and assertions; it
  does not reuse a cached base build and does not edit the archive outside copying the three contract files.
- LP7/LP8's loopback client connects once with a 60-second connect timeout and then waits for EOF; the
  shell's ready-line wait and the client wait are bounded setup handshakes under the external watchdog,
  not assertions or timing measurements.
- The paired default-empty assertions in LP1, LP7, LP8 and LP9 hold at both base and worktree; they are
  part of those assertion-red rows rather than standalone control rows. LP7/LP8's only network activity is
  one same-host loopback client connecting to the public `serveGroupCarriers` listener on `127.0.0.1:0`;
  the client is a staged `$tmp/lp-client.py` script, and no external network service, live-clock assertion
  or model is reached.
  Service entry/publication rows remain deferred to an S4 block in the same container.
- The base-red mode rebuilds the isolated base archive from source and runs the same row source and peer
  handshake; it does not reuse a cached base build and does not edit the archive outside copying the three
  contract files.

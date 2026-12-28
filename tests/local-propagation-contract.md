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
the default-empty `Local`. In the Service shell, publication step contexts carry the entry firing step's
ambient `Local` (a synthetic or unbound entry keeps the default empty `{}`), and the additive
`HandlerWithLocal` / `Handler.machineWithLocal` route installed by `Service.newWithLocal` hands the entry
firing `Local` to the handler runner. The one-field `Handler` stays unchanged, so both `{ run := f }` and
`⟨f⟩` construction remain valid; `Service.new`, `Handler.machine` and `Handler.io` keep their default-empty
behavior, and `Service.new`'s `handlerWithLocal` field is `none`.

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
In `LeanIn.Async.Service`, `finishOk` builds the publication step context with the entry firing
`ctx.«local»`; `legacyLaunch` selects `handlerWithLocal.runWithLocal ctx.«local»` when present and otherwise
runs the ordinary `handler.run`. `Service.new` leaves `handlerWithLocal := none`; `Service.newWithLocal`
installs a `HandlerWithLocal` (`Handler.machineWithLocal` or a direct record construction) and keeps the
ordinary wrapper default-empty.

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
`Runtime.OwnerSession.new`/`.step`, public `LeanIn.Async.Service` (`Service.new`/`Service.newWithLocal`/
`Service.accept`/`drain`/`outstanding`, `Handler`/`Handler.machine`/`Handler.io`, both `Handler`
construction forms, and the LP12 public `HandlerWithLocal`/`Handler.machineWithLocal`/
`Service.handlerWithLocal` surface), and public `Local` fields (`requestId`, `deadline`, `trace`). LP1–LP11
use only public API present at base `1640384ff664d64f75256c5df079621af6342efb` (LP1–LP10 also predate the
pinned-route changes), so their row source compiles unchanged there; LP12 is the Service local-aware
`new surface` row whose base observation is the absence search/build probe.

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
gates (the same pattern as `tests/stream-job-ownership-contract.lean`). LP11/LP12 use deterministic
single-threaded hand-driven driving: one public `Task.Item` `Sink` queue and `Item.fireWith`, a public
`Task.Ctx.unbound` with `Task.Async.withLocal` to submit `Service.accept`/`Service.drain`, and public
`Std.Mutex` cells for handler-body and publication observations; each Service path is a fresh Service over
public `Service.new`/`Service.newWithLocal` and compiled `async def` handler machines, with no executor
thread, socket or timer. No live-clock assertion or elapsed-time measurement is made, and no external
network service, model, filesystem value input or private helper is reached; the loopback peer is
same-host only. Setup handshakes are bounded: LP9/LP10 poll the owner-tid gate with `IO.sleep 1` (bounded
by a finite fuel loop), LP7/LP8 use a staged client whose `socket.create_connection` has `timeout=60`, and
the external watchdog is the outer bound over all rows. None of these waits is a `Then` or an elapsed-time
assertion.

## Container and row isolation

`tests/local-propagation-contract.lean` is a single container: a common prefix (imports, record/print
helpers, `Sink` item queue, `runMachine`/Service hand-driven drivers, shared `Local`/`Event`/direct-run
helpers) followed by row blocks delimited by `-- @row LPn` and `-- @row-end LPn` for `LP1`–`LP20`. Each row
block defines its own probe machines and its own root `public def main`.

For each invocation, `tests/local-propagation-contract.sh` validates that every `LP1`–`LP20` row has exactly
one start and one end marker in order with no nesting/overlap and a non-empty common prefix before the first
marker, then extracts the common prefix plus only the selected row block with `awk` into a fresh `mktemp`
file. It compiles that file with `lake env lean --stdin -c`, links it with `lake env leanc` against the
built LeanIn static and native archives, and runs it under an external watchdog. LP7/LP8 start the probe in
the background, wait for its `lp|ready=127.0.0.1:<port>` announce line, run the staged same-host Python
client once, then wait for the probe and read its single record line. A whole-container compile is never
performed: each row block is extracted independently.
The common prefix and each row are deterministic; records are validated for exact ordered field shape with
a repeated/reordered/missing/empty-field parser self-control before each run.

## Rows LP1–LP12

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
| **LP11** | Service publication Local with paired legacy/Handler controls | A fresh `Service.new` service runs a `Handler.machine` handler built from compiled `lp11Machine.run` under `Service.accept` with `Task.Async.withLocal entryLocal`; its publication awaits `Task.Async.local` and records the tag; the handler body also awaits `Task.Async.local` and records its tag. Paired controls in the same row: a context-less `Handler.io` service's publication records `localTag:result`; a context-less `Service.new` default publication records its local; direct `{ run := f }` and `⟨f⟩` `Handler` constructions run through `Service.new` and record `result:localTag`. A second fresh `Service.new` service receives two accepts under different `Task.Async.withLocal` values (`22:lp-A` then `44:lp-B`): the first accept starts the dispatcher under `22:lp-A`; after its publication completes, the second accept under `44:lp-B` must observe its own accept Local, not the dispatcher's or first entry's Local. All entries are accepted and drained through the hand-driven item queue with outstanding count 0 and no faults. | `entry=11:lp-entry`, `published=11:lp-entry`, `legacyMachine=0:`, `ioPublished=0:ok`, `defaultPublished=0:`, `braceForm=ok:0:`, `angleForm=ok:0:`, `lifecycle=ok`, `perEntryA=22:lp-A=A`, `perEntryB=44:lp-B=B`, `perEntryLifecycle=ok`, `faults=none`. At base the source compiles and runs; `published=0:`, `perEntryA=0:=A`, `perEntryB=0:=B` instead of the accept locals while every paired control holds at `0:`/`0:ok`/`ok:0:` and `perEntryLifecycle=ok` (own assertion red). |
| **LP12** | `HandlerWithLocal` / `Handler.machineWithLocal` / `Service.newWithLocal` entry and publication Local | A fresh `Service.newWithLocal` service with `Handler.machineWithLocal` (calling compiled `lp12Machine.runWithAbort` with the supplied local) runs under `Service.accept` with `Task.Async.withLocal entryLocal`: the handler body and the publication both await `Task.Async.local`. A second `Service.newWithLocal` uses a direct `HandlerWithLocal` record construction; paired controls run legacy `Handler.machine` (body and publication `0:`), `Handler.io` publication `0:ok`, `Service.new` context-less publication `0:`, and both `{ run := f }`/`⟨f⟩` `Handler` constructions through `Service.new`. The row also reads `Service.new`'s `handlerWithLocal.isNone` and `Service.newWithLocal`'s `handlerWithLocal.isSome`, drains every service with outstanding count 0 and records no faults. | `entry=11:lp-entry`, `observed=11:lp-entry`, `published=11:lp-entry`, `directObserved=11:lp-entry`, `directPublished=11:lp-entry`, `defaultNone=yes`, `withLocalSome=yes`, `legacyMachine=0:`, `legacyPublished=0:`, `ioPublished=0:ok`, `defaultPublished=0:`, `braceForm=ok:0:`, `angleForm=ok:0:`, `lifecycle=ok`, `faults=none`. At base `1640384` none of `HandlerWithLocal`, `Handler.machineWithLocal`, `Service.handlerWithLocal`, `Service.newWithLocal` or `runWithLocal` exists: LP12 is a `new surface` with the base absence observation below, not a red assertion. |

**Preservation — context-independent awaitability (not a new scenario).** No new behavior boundary is
claimed for the classifier's recognized names or awaitability rows; the existing pins are the evidence:
`nix develop -c bash tests/effect-naming-contract.sh EN1` (awaitability table completeness/truthful labels)
and `nix develop -c bash tests/effect-naming-contract.sh EN2` (classifier groups agree with the table in both
directions), plus existing `nix develop -c bash tests/executor-contract.sh SC15-O1` for Local
inheritance. These are cited as preservation rather than written as a new scenario that would pass at base.

## Base-red observation at `1640384`

The nominated base revision is `1640384ff664d64f75256c5df079621af6342efb`. LP1–LP11's intended boundaries exist at that revision and
compile (compiled machines, `Async.withLocal`, `Task.Async.local`, generated `run`/`spawn`/`spawnAwait`,
callbacks/finalizers, `timeoutRaw`, `PinnedConn.route.run`/`newOpCtx`/`opCtx`/`awaitLeaf`,
`Runtime.serveGroupCarriers`, `WorkerBinding.run`, `OwnerSession.step`, `StreamJobOwner.start`, Service,
one-field `Handler`, `Handler.machine`/`Handler.io` and `Service.new`), but awaited operation contexts,
generated entries, pinned route awaits/finalizer cleanup, `WorkerBinding.run`, `OwnerSession.step` and
Service publication contexts run with the empty `Local`. LP1–LP11 are therefore assertion-red rows at that
revision: the same row source compiles and runs, and the row's own `Then` comparison fails because the
record carries an empty-local value (`0:` or `some:0:`) instead of the entry local. The paired controls in
LP1 (`publicRun`, `publicSpawn`, `publicSpawnAwait`, `directAwaitOp`, `ctxUnbound`), LP7 (`unboundNew`,
`unboundOp`, `publicRun`), LP8 (`publicBody`, `publicFin`), LP9 (`control`) and LP11 (`legacyMachine`,
`ioPublished`, `defaultPublished`, `braceForm`, `angleForm`, `lifecycle`, `perEntryLifecycle`, `faults`) are
asserted in the same records and hold at both base and the current tree; they are part of the assertion-red
rows rather than standalone control rows. No staged cut is used.

LP12 is a `new surface` at `1640384`: none of `HandlerWithLocal`, `Handler.machineWithLocal`,
`Service.handlerWithLocal`, `Service.newWithLocal` or `runWithLocal` exists. The BASE-LP12 observation runs
the same recursive base source search (`base_lp_search` over archived `LeanIn` Lean sources) and the
equivalent-exposure check over base `LeanIn/Async/Service.lean`:

- **Absence evidence:** source search for the five names returns `absentNameHits=0`, and a compile probe
  importing `LeanIn.Async.Service` cannot resolve all five names (`compileRefused=yes`, `unknownNames=yes`).
- **Detector-validity control:** the same recursive source search finds the byte-pinned existing base
  declarations `structure Handler (Req Res : Type) where`, `def machine (f : Runner Req Res) : Handler Req
  Res := ⟨f⟩`, `def io (f : Accepted (Request Req) → IO Res) : Handler Req Res :=` and
  `def new {Req Res ε : Type} (handler : Handler Req Res)` (`declarationHits=4`), and the same compile
  detector resolves the existing `Handler`, `Handler.machine`, `Handler.io`, `Service`, `Service.new`,
  `LocalHandler` and `Handler.machineLocal` declarations (`compileAccepted=yes`).
- **Equivalent-exposure check:** base `LeanIn/Async/Service.lean` has zero `LeanIn.Task.Local`/`Task.Local`
  hits (`taskLocalHits=0`), its existing `LocalHandler`/`machineLocal` is the affine `Service.Local`
  capability rather than `LeanIn.Task.Local`, publication is constructed with the literal `«local» := {}`
  (`publicationEmptyLocal=1`), and `Service.new` has no Local-aware handler option; `exposureOk=yes`.

The BASE-LP12 record is:

```text
record:localpropagationbase|case=LP12|baseRev=1640384ff664d64f75256c5df079621af6342efb|sourceAbsent=yes|compileAbsent=yes|controlSource=present|controlCompile=resolved|exposureOk=yes
```

`tests/local-propagation-contract.sh BASE` stages an isolated archive of the base revision with `git archive
... | tar -x -C <fresh mktemp outside the repository>`, copies these three contract files into that archive,
builds the base tree there, and runs the same row source against it (including the same shell-staged
loopback client for LP7/LP8). It observes every row LP1–LP11 exiting `1` at the row's own `Then` failure
with its record, and then runs the LP12 absence search/build probe and records `new surface` (no red
expected). `BASE-LP11` selects the LP11 red row; `BASE-LP12` selects the LP12 absence observation;
`BASE-LPn` selects one row against the same isolated archive. The current tree and base archive are not
modified by base mode.

## Record grammar and exit status

Each row prints one line `record:localpropagation|case=LPn|key=value|...` with the exact field order in the
script's `lp*_fields` arrays. Option values render `none` or `some:<value>`; `Local` values render
`<requestId>:<trace>`; the empty local renders `0:`. The LP12 base absence observation prints
`record:localpropagationbase|case=LP12|...` with the exact fields shown above; it is produced only by
`BASE` and `BASE-LP12`, not by a current-tree LP12 run.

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
nix develop -c bash tests/local-propagation-contract.sh LP11
nix develop -c bash tests/local-propagation-contract.sh LP12
nix develop -c bash tests/local-propagation-contract.sh BASE
nix develop -c bash tests/local-propagation-contract.sh BASE-LP1
nix develop -c bash tests/local-propagation-contract.sh BASE-LP12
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
  LP11/LP12 drive every Service entry through the single-threaded hand-driven `Sink`/`Item.fireWith` queue
  with fresh Services and no executor thread, socket, timer or live clock. All waits are setup handshakes,
  not assertions: LP9/LP10's owner-tid gate polls `Runtime.Carriers.loopObservations` with `IO.sleep 1`
  inside a finite fuel loop, LP7/LP8's staged client uses `socket.create_connection(..., timeout=60)`, and
  the external watchdog is the outer bound.
- The base-red mode builds the isolated archive from source with the same public recipe and assertions; it
  does not reuse a cached base build and does not edit the archive outside copying the three contract files.
  LP12's base observation runs the same recursive source search and compile probes against the archived
  base `LeanIn.Async.Service` build (with the base tree's `LeanIn.Runtime.AtomicUInt64`/`netuv` interpreter
  loader) and records the new-surface roles rather than a red row.
- LP7/LP8's loopback client connects once with a 60-second connect timeout and then waits for EOF; the
  shell's ready-line wait and the client wait are bounded setup handshakes under the external watchdog,
  not assertions or timing measurements.
- The paired controls in LP1, LP7, LP8, LP9 and LP11 hold at both base and the current tree; they are part of
  those assertion-red rows rather than standalone control rows. LP7/LP8's only network activity is one
  same-host loopback client connecting to the public `serveGroupCarriers` listener on `127.0.0.1:0`; the
  client is a staged `$tmp/lp-client.py` script, and no external network service, live-clock assertion or
  model is reached. LP11/LP12's Service entries are hand-driven on one thread through public items and
  cells; no executor thread, socket or timer is reached.
- The base-red mode rebuilds the isolated base archive from source and runs the same row source and peer
  handshake; it does not reuse a cached base build and does not edit the archive outside copying the three
  contract files.

## Rows LP13–LP15

The public `Runtime.Pinned` entry surface now includes `Pinned.local : Pinned Task.Local` (source spelling
`Pinned.«local»`) and `Pinned.withLocal : Task.Local → Pinned α → Pinned α`, backed by the private
`PinnedEnv.local` field and seeded from the firing `Task.Ctx.«local»` at `Pinned.start`/`Pinned.startOn`
entries. LP13–LP15 pin default-empty reads, entry seeding, lexical restore across nested scopes and existing
Pinned operations.

**Actor.** A public-API Lean probe compiled from one delimited row block of
`tests/local-propagation-contract.lean` against the selected tree; an unpinned `Task.Async` caller root
submitted to worker 0's registered carrier lane (`Runtime.Spawn.spawnOn`/`spawnBodyWait`,
`Runtime.startCarriers`, owner-tid gate, public `Std.Mutex`/`Event` gates, same idiom as LP9/LP10) drives
connectionless public `Runtime.Pinned.start`/`Pinned.startOn` bodies and awaits `Runtime.PinnedEntry.await`.
No driver reaches a private helper or private field.

**Boundary.** Public `LeanIn.Runtime.Pinned.local` (source spelling `Pinned.«local»`), public
`LeanIn.Runtime.Pinned.withLocal : LeanIn.Task.Local → Pinned α → Pinned α`, public
`LeanIn.Runtime.Pinned.start`/`startOn`/`PinnedEntry.await` and public
`LeanIn.Task.Async.withLocal`/`LeanIn.Task.Async.«local»` (existing Task-level controls). Public
`Pinned.bind`, `Pinned.handle`, `Pinned.ret`, `Pinned.fail` and `Pinned.awaitTask` are used inside bodies as
existing Pinned operations. No connection, socket, listener, timer or live clock is needed; no external
network service, model or filesystem value input is reached.

**Mock shape.** Deterministic public-API probes on one fresh one-worker executor
`Sched.Executor.new LeanIn.Task.Item 256 1` with `Runtime.startCarriers e 1` and `waitOwnerTid c 0` (bounded
finite-fuel owner-tid handshake with `IO.sleep 1`, same as LP9/LP10), public
`Runtime.Spawn.spawnOn`/`spawnBodyWait`, public `Task.Async.withLocal` to set the firing step's local
deterministically, public `Std.Mutex` cells for observations, and one shutdown
`Runtime.Carriers.stop`/`Runtime.Carriers.join` before emitting the record. No loopback peer is used (unlike
LP7/LP8); there is no live-clock assertion, no elapsed-time assertion and no scheduler-order claim. The
shell's external watchdog bounds all runs and is a setup bound, never a `Then`.

**Harness limit.** Connectionless `Pinned.start`/`startOn` entries are the publicly driveable firing-context
entry: served-route `PinnedEnv` seeding (`groupLaunchedPinned`, `pinnedInstallAccepted`, `connectPinned`,
`connectPipePinned`) is implemented in the runtime but the accept/connect firing context is internal to the
serving route and not publicly settable to a non-empty local at this base. LP14 pins non-empty
`Pinned.startOn`/`start` entry seeding plus the paired empty control; existing LP7/LP8 preserve route local
behavior.

### LP13

**Scenario — Default-empty `Pinned.local` and a `Pinned.withLocal` scope with restore.**

- **Actor / boundary:** public-API probe row LP13; caller root on worker 0 starts one connectionless `Pinned`
  body with `Runtime.Pinned.startOn e 0` under an explicit empty firing local
  (`Task.Async.withLocal ({} : LeanIn.Task.Local)`), awaits `PinnedEntry.await`; body uses only public
  `Pinned.local`, `Pinned.withLocal`, `Pinned.awaitTask`.
- **Given:** `entryLocal := { requestId := 11, trace := "lp-entry" }`; empty local `{}` rendered `0:`; entry
  firing `Task.Ctx.«local»` explicitly empty.
- **When:** in one `Pinned` body: read `Pinned.local` at entry; enter `Pinned.withLocal entryLocal`, inside
  read `Pinned.local` and `Pinned.awaitTask LeanIn.Task.Async.«local»`; exit the scope and read both again;
  return all observations; caller awaits settlement and emits the record.
- **Then:** exact ordered record
  `record:localpropagation|case=LP13|entry=0:|defaultLocal=0:|scoped=11:lp-entry|after=0:|ctxScoped=11:lp-entry|ctxAfter=0:|settlement=completed`.
  `defaultLocal` binds the entry `Pinned.local` read to the empty firing local; `scoped` binds a separate
  read inside the `Pinned.withLocal entryLocal` scope to `entryLocal`'s tag; `after` binds a later read
  after the scope to the restored empty value; `ctxScoped` and `ctxAfter` bind `Task.Async.«local»` through
  public `Pinned.awaitTask` inside and after the scope to the same installed/restored operands;
  `settlement=completed` proves the body ran.
- **Why:** pins default-empty `Pinned.local` at an empty entry and `Pinned.withLocal`'s lexical
  install/restore in both the pinned environment and the step `Task.Ctx`.

### LP14

**Scenario — Entry seeding from firing `Task.Ctx.«local»` with paired empty control.**

- **Actor / boundary:** public-API probe row LP14; caller root on worker 0 drives `Runtime.Pinned.start e`
  (current-lane start) and `Runtime.Pinned.startOn e 0` (explicit-worker start) from a `Task.Async` step
  under explicit `Task.Async.withLocal entryLocal`, and a same-entry `Pinned.startOn e 0` under explicit
  `Task.Async.withLocal ({} : Local)` as the paired default-empty control; each body reads public
  `Pinned.local` and returns its tag; each handle is awaited via public `PinnedEntry.await`.
- **Given:** `entryLocal := { requestId := 11, trace := "lp-entry" }`, empty `{}` rendered `0:`; fresh
  one-worker executor with worker 0 carrier started and owner-tid observed.
- **When:** sequentially start and await three bodies on the same executor/carrier:
  (1) `Pinned.start e body` under `withLocal entryLocal`;
  (2) `Pinned.startOn e 0 body` under `withLocal entryLocal`;
  (3) `Pinned.startOn e 0 body` under `withLocal ({} : Local)`.
  Each body's `Pinned.local` read is bound to the firing local of that start call, not to a value passed
  into the body.
- **Then:** exact ordered record
  `record:localpropagation|case=LP14|entry=11:lp-entry|currentSeeded=11:lp-entry|explicitSeeded=11:lp-entry|emptyControl=0:|settlement=completed`.
  `currentSeeded` and `explicitSeeded` bind `Pinned.local` observations to `entryLocal`'s tag at both public
  start entry forms; `emptyControl=0:` binds the same `Pinned.local` detector under an empty firing local to
  the empty tag; `settlement=completed` proves all three bodies ran and completed.
- **Why:** pins that `Pinned.start`/`Pinned.startOn` seed `PinnedEnv.local` from the firing step's
  `Task.Ctx.«local»` and default to empty when the firing context is empty.

### LP15

**Scenario — Lexical restore across nested scopes, bind, handle, ret and fail.**

- **Actor / boundary:** public-API probe row LP15; caller root on worker 0 starts one connectionless `Pinned`
  body with `Runtime.Pinned.startOn e 0` under an explicit empty firing local; body exercises public
  `Pinned.local`, `Pinned.withLocal`, `Pinned.bind`, `Pinned.handle`, `Pinned.ret`, `Pinned.fail`; caller
  awaits `PinnedEntry.await`.
- **Given:** `entryLocal := { requestId := 11, trace := "lp-entry" }`, `childSpan := { requestId := 33,
  trace := "lp-child" }` (the existing `Local` values), entry firing local empty.
- **When:** in one `Pinned` body: read `atEntry ← Pinned.local`; inside outer `Pinned.withLocal entryLocal`:
  read `outer ← Pinned.local`, run an inner `Pinned.withLocal childSpan Pinned.local` (`inner`), run
  `Pinned.bind (Pinned.withLocal childSpan Pinned.local) (fun v => do let after ← Pinned.local; return (v,
  after))` (`bindInner`, `afterBind`), run `Pinned.withLocal childSpan (Pinned.ret ())` then read
  `afterRet ← Pinned.local`, run `Pinned.handle (Pinned.withLocal childSpan (Pinned.fail (IO.userError
  "lp15-boom"))) (fun _ => Pinned.local)` (`handler`) then read `afterError ← Pinned.local`; after the outer
  scope read `afterOuter ← Pinned.local`; return observations.
- **Then:** exact ordered record
  `record:localpropagation|case=LP15|entry=0:|atEntry=0:|outer=11:lp-entry|inner=33:lp-child|bindInner=33:lp-child|afterBind=11:lp-entry|afterRet=11:lp-entry|handler=11:lp-entry|afterError=11:lp-entry|afterOuter=0:|settlement=completed`.
  Each inner scope read binds to `childSpan`'s exact tag `33:lp-child` (both direct and through
  `Pinned.bind`), each enclosing read after success/ret/fail recovery binds to the enclosing outer scope's
  `entryLocal` tag `11:lp-entry`, and `atEntry`/`afterOuter` bind to the restored empty tag `0:`. `handler`
  is the recovery arm's `Pinned.local` after the inner `Pinned.fail`, bound to the enclosing `entryLocal`
  rather than to the failed inner `childSpan` or to empty; `afterError` confirms the enclosing scope after
  recovery; `settlement=completed` proves the body ran to completion.
- **Why:** pins that `Pinned.withLocal` restores the enclosing/entry local lexically for successive `Pinned`
  operations after nested completion, `Pinned.bind` continuations, `Pinned.ret`, and `Pinned.handle`
  recovery over `Pinned.fail`.

## Pinned-base absence observation at `919801f4aae2acb81992d727fce05d5dc84fe33e`

LP13–LP15 are `new surface` at the nominated pre-item-start base
`919801f4aae2acb81992d727fce05d5dc84fe33e`: the intended public boundary
(`LeanIn.Runtime.Pinned.local` and `LeanIn.Runtime.Pinned.withLocal`, backed by `PinnedEnv.local`) is
genuinely absent there under any name. There is no pre-fix assertion red and no staged cut; the contract
bytes are pinned and run green on the final tree, and the base observation records the absence with two
separately named roles on the same detectors plus an equivalent-exposure check.

The pinned-base mode stages an isolated archive of
`919801f4aae2acb81992d727fce05d5dc84fe33e` outside the repository with
`git archive ... | tar -x -C <fresh mktemp outside the repository>`, never against the worktree and never by
a staged cut. `LEANIN_LOCAL_PROPAGATION_PINNED_BASE_REV` overrides that pinned base revision; the existing
`LEANIN_LOCAL_PROPAGATION_BASE_REV`/`base_rev` default
`1640384ff664d64f75256c5df079621af6342efb` for LP1–LP12 stays unchanged. `BASE` continues to observe LP1–LP11
red and LP12 new surface at `1640384ff664d64f75256c5df079621af6342efb` and additionally runs the LP13–LP15
pinned-base absence observation at `919801f4aae2acb81992d727fce05d5dc84fe33e`.

- **Absence evidence (observed at base):** recursive source search over archived base `LeanIn/**/*.lean` for
  `Pinned.local`, `Pinned.withLocal` and `Pinned.«local»` reports `absentNameHits=0`; archived
  `LeanIn/Runtime/Net.lean` has zero `def «local»`/`def withLocal` hits; the archived `PinnedEnv` structure
  block (`private structure PinnedEnv where` up to `namespace Pinned`, 17 fields at base) has zero
  `«local»`/`local` fields. A compile probe against the archived base importing `LeanIn.Runtime.Net`
  executes `#check LeanIn.Runtime.Pinned.«local»` and `#check LeanIn.Runtime.Pinned.withLocal` and fails
  with unknown-identifier/unknown-constant diagnostics naming both public names
  (`compileRefused=yes`, `unknownNames=yes`); any failed probe for a non-absence reason is a setup failure.
- **Detector-validity control (separate role, not absence evidence):** the same recursive base source
  search finds the byte-pinned existing base declarations `def ret {α : Type} (v : α) : Pinned α :=`,
  `def bind {α β : Type} (a : Pinned α) (f : α → Pinned β) : Pinned β :=`,
  `def fail {α : Type} (e : IO.Error) : Pinned α :=`,
  `def handle {α : Type} (a : Pinned α) (h : IO.Error → Pinned α) : Pinned α :=`,
  `def awaitTask {α : Type} (a : Task.Async α) : Pinned α :=` and
  `def placeOn {α : Type} (worker : Nat) (policy : PlacementPolicy := .strict)` (`declarationHits > 0`,
  base lines 564, 570, 577, 583, 1973 and 1866). The same compile-probe detector resolves existing
  `LeanIn.Runtime.Pinned.ret`, `.bind`, `.handle`, `.awaitTask`, `.placeOn` and `.«finally»` at base
  (`compileAccepted=yes`). This control is green while the absent names fail.
- **Equivalent-exposure check:** base `LeanIn/Task/Basic.lean` has `Task.Async.withLocal` at line 1868,
  scoping only a `Task.Async` step's `Task.Ctx` and restoring its continuation; it does not install into a
  `Pinned` environment and has no `Pinned` entry point. Base `LeanIn/Runtime/Net.lean` has
  `Pinned.awaitTask` at line 1973 and `Task.Async.«local»` can read the ambient `Task.Ctx.«local»` through
  a task operation context (`Pinned.startOnCore` places `callerLocal` in its body `Task.Ctx` at base lines
  5589/5661, and private `compatLocal`/`buildOpCtx` fill operation contexts from a bound ctx), but that is a
  Task-level ambient read, not a public Pinned-local read or install. Base `Pinned.placeOn`'s child context
  `{ ctx.rebind i with cancel := bodyCancel, lifecycle := env.lifecycle }` at base line 1901 has no
  `«local»`; base `PinnedConn.route.run` is `Pinned.ofRun fun _ => ...` and runs with the connection
  environment, dropping any caller-env local; private `compatLocal` is private and only a compatibility
  local for `opCtx`/`newOpCtx`. Therefore no public Pinned-local read/install operation exists under another
  name (`publicPinnedLocalOps=0`, `pinnedEnvLocalFields=0`, `exposureOk=yes`).

Each of `BASE-LP13`, `BASE-LP14` and `BASE-LP15` prints one line with exact field order:

```text
record:localpropagationbase|case=LPn|baseRev=919801f4aae2acb81992d727fce05d5dc84fe33e|sourceAbsent=yes|compileAbsent=yes|controlSource=present|controlCompile=resolved|exposureOk=yes
```

and stderr role lines naming both roles and the exposure check separately:

```text
role=absence-evidence-source|baseRev=919801f4aae2acb81992d727fce05d5dc84fe33e|absentNameHits=0
role=absence-evidence-compile|compileRefused=yes|unknownNames=yes
role=detector-validity-control-source|declarationHits=<n>
role=detector-validity-control-compile|compileAccepted=yes
role=equivalent-exposure-check|pinnedEnvLocalFields=0|publicPinnedLocalOps=0|taskAsyncWithLocal=present|awaitTaskReadsTaskCtx=present|routeRunIgnoresCallerLocal=present|placeOnChildLocal=absent|exposureOk=yes
```

`BASE-LP13`, `BASE-LP14` and `BASE-LP15` exit `0` when all three conditions hold, `2` for
setup/archive/build/probe-mechanics failure, and `1` when a new-surface condition does not hold. `BASE`
additionally runs all three pinned-base observations in one staged pinned archive.

## Pinned-base record grammar, commands and limits

The LP13–LP15 current-tree records use the same `record:localpropagation|case=LPn|...` grammar and exact
field arrays in the script as LP1–LP12; option values render `none` or `some:<value>`, `Local` values render
`<requestId>:<trace>`, and the empty local renders `0:`. Each row's settlement field is `completed` only
when every started body settled as `.completed`; refusal, non-completion or a missing observation renders
`incomplete` (or a sentinel field value) so the row's own `Then` fails.

Additional commands:

```bash
nix develop -c bash tests/local-propagation-contract.sh LP13
nix develop -c bash tests/local-propagation-contract.sh LP14
nix develop -c bash tests/local-propagation-contract.sh LP15
nix develop -c bash tests/local-propagation-contract.sh BASE-LP13
nix develop -c bash tests/local-propagation-contract.sh BASE-LP14
nix develop -c bash tests/local-propagation-contract.sh BASE-LP15
```

LP13–LP15 use the same build recipe (`lake build LeanIn:static netuv pinned_cell lane_handoff_common
lane_handoff_mpsc lane_handoff_spsc sync_core`), row extraction, watchdog and link path as LP1–LP12; no new
contract framework is introduced. The pinned-base observation builds the archived base
`LeanIn.Runtime.Net` module (plus the base `LeanIn.Runtime.AtomicUInt64:c.o.export` interpreter object and
`netuv` socket shim used by the existing base absence recipe) in the isolated archive and does not edit the
archive outside copying the three contract files.

## Rows LP16–LP20

LP16–LP20 extend the pinned local-propagation contract to propagation through `Pinned.spawn`/`await`,
`awaitShared`/`detach`/`cancelShared`, `Pinned.awaitTask`, `Pinned.finally`, `Pinned.placeOn`, leaf and stop
derived contexts, keep-alive per-request scopes on one served connection handler, a compiled pinned-body machine
with a top-level `finally do`, and a hand-written `Task.EAsync` wrapper run inside `Pinned.withLocal`.

**Actor.** A public-API Lean probe compiled from one delimited row block of
`tests/local-propagation-contract.lean` against the selected tree. LP16 and LP20 use an unpinned `Task.Async`
caller root submitted to worker 0's registered carrier lane (`Runtime.Spawn.spawnOn`/`spawnBodyWait`,
`Runtime.startCarriers`, `waitOwnerTid`, public `Std.Mutex`/`Event` gates, same idiom as LP9/LP10/LP13–LP15)
driving connectionless public `Runtime.Pinned.startOn` bodies and awaiting `Runtime.PinnedEntry.await`. LP17,
LP18 and LP19 use the public served connection handler `Runtime.serveGroupCarriers` (`PinnedConn → Pinned Unit`)
on one fresh one-worker executor with `Runtime.loopback 0`, `count? := some 1`, `forceHandoff := true`, an
announce callback printing `lp|ready=127.0.0.1:<port>`, and one staged same-host loopback Python client
(`$tmp/lp-client.py`) connecting once and waiting for EOF. No driver reaches a private helper or private field.

**Boundary.** Public `LeanIn.Runtime.Pinned.«local»`, `Pinned.withLocal`, `Pinned.bind`/`handle`/`ret`/`fail`,
`Pinned.spawn`, `Pinned.await`, `Pinned.detach`, `Pinned.cancelShared`, `Pinned.awaitShared`, `Pinned.awaitTask`,
`Pinned.finally`, `Pinned.placeOn`, `Pinned.startOn`/`PinnedEntry.await`, `PinnedConn.awaitLeaf`,
`PinnedConn.recvWithPinned`, `PinnedConn.close`, `PinnedConn.route`/`route.run`; public
`LeanIn.Task.Async.withLocal`/`«local»`, `LeanIn.Task.Async` structure constructor and
`LeanIn.Task.EAsync.ofAsync`, public `LeanIn.Task.Local` fields; public `Runtime.serveGroupCarriers`,
`Runtime.loopback`, `Runtime.sharedPush`, `Runtime.startCarriers`/`Carriers.stop`/`Carriers.join`,
`Runtime.Spawn.spawnOn`, `Sched.Executor.new`/`Sched.Executor.stop`, `Runtime.HarnessClock.new`/`clock`.
Compiled pinned-body machines in LP19 are `async def` definitions taking the public
`LeanIn.Runtime.PinnedConn` carrier parameter and awaiting through public `LeanIn.Async.awaitOp`; public
generated `.run`/hidden runner parameters are used only through the compiler's public entry, never named by the
scenario. No connection, socket, listener, timer or live clock is used except LP17–LP19's same-host loopback
connection; no external network service, model, filesystem value input or private helper is reached.

**Mock shape.** LP16/LP20 use deterministic single-threaded public-API driving on one fresh one-worker executor
`Sched.Executor.new LeanIn.Task.Item 256 1` with `Runtime.startCarriers e 1` and `waitOwnerTid c 0` (bounded
finite-fuel owner-tid handshake with `IO.sleep 1`, same as LP9/LP10), public `Spawn.spawnOn`/`spawnBodyWait`,
public `Task.Async.withLocal` for the firing local, public `Std.Mutex` cells, and one
`Carriers.stop`/`Carriers.join` before emitting the record. LP16 uses one deterministic never-resuming public
`Task.Async Unit := ⟨fun _ _ => pure ()⟩` as the pending child for `Pinned.cancelShared` (public structure
constructor, no clock/network); there is no live clock, elapsed-time assertion or scheduler-order claim.
LP17/LP18/LP19 use one fresh one-worker executor with public `Runtime.serveGroupCarriers` on
`Runtime.loopback 0` (`count? := some 1`, `forceHandoff := true`) and one staged same-host loopback Python
client connecting once (connect timeout 60 s, waiting for EOF); no multiple clients, no wire protocol or HTTP
framing, no external network service. LP18 models a keep-alive request loop as two successive per-request
`Pinned.withLocal` scopes on the single served connection handler; the HTTP keep-alive request loop itself
lives downstream and is not driven here. LP17 uses the public `Shared.ofEAsync`/`Pinned.awaitShared`
observation idiom (`pinnedIO` for IO cell writes and `pinnedDerivedLocal` for `Task.Async.«local»` reads) to
export observations after `PinnedConn.close`, because `Pinned.awaitTask` refuses an explicitly closed
connection (`Net.lean:2002-2007`, `connClosedError`) and `Pinned.liftIO`/`PinnedConn.liftIO` refuse a closed
connection or stopped route (`Net.lean:1958-1975`, `:2267-2280`); the executor stays live so the owner-push
continuation still runs. LP17 does not call `PinnedConn.recvWithPinned` on the closed connection (explicit close
only sets the closed/explicit-close flags and closes the socket; it does not fire the owner close slots, so the
owner-stop `.error .closed` outcome is not reachable this way and no clock is needed). LP19 drives a compiled
`async def` pinned-body machine with a top-level `finally do` through public `PinnedConn.route pc`/`route.run`
inside `Pinned.withLocal`.

**Harness limits.** No live-clock assertion, no elapsed-time measurement, no throughput/scheduling-order claim;
the loopback peer is same-host only; the external watchdog is the outer bound, a setup bound never a `Then`.
LP17 does not stop the owner executor: the owner-stop closed-settlement branch of
`PinnedConn.awaitLeaf`/stop-raced operations and the `PinnedConn.recvWithPinned` closed outcome (`ctxLocal` at
`Net.lean:3035-3042`, `PinnedConn.awaitLeaf` `ctxLocal` `:4189`, closed item `:4198`, result items `:4207`/
`:4225`) is a recorded focused alternative (inspection of those lines and the shared env.local rule): after
`Sched.Executor.stop` route-taking operations `Pinned.awaitTask`/`Pinned.liftIO`/`PinnedConn.liftIO` refuse and
`Pinned.awaitShared`'s owner-push continuation is refused, so no public path both resumes the handler and
exports a post-stop observation; explicit `PinnedConn.close` does not fire owner close slots, so
`PinnedConn.recvWithPinned` has no reachable `.error .closed` outcome and its closed path is not asserted;
LP17 pins the publicly drivable `PinnedConn.awaitLeaf` value continuation and the post-close
`Pinned.local`/`pinnedDerivedLocal` reads under `Pinned.withLocal` (exported via `pinnedIO` while the executor
stays live). LP18's keep-alive is per-request `Pinned.withLocal` scopes on one served connection handler, not a
full HTTP request loop.

**Base observation (`new surface`).** LP16–LP20 are `new surface` at the nominated pre-item-start base
`919801f4aae2acb81992d727fce05d5dc84fe33e`: every row drives the public `Pinned.withLocal`/`Pinned.local`
boundary, which is genuinely absent at that base under any name. No assertion red exists pre-fix and no staged
cut is used; the approved contract bytes are pinned and run green on the final worktree, and `BASE-LP16` through
`BASE-LP20` (and `BASE`, which additionally runs them) record the pinned-base absence observation against an
isolated archive of `919801f4aae2acb81992d727fce05d5dc84fe33e` extracted outside the repository with
`git archive ... | tar -x -C <fresh mktemp outside the repository>`, using the same two-role detectors as
LP13–LP15:

- **Absence evidence:** recursive source search over archived base `LeanIn/**/*.lean` for `Pinned.local`,
  `Pinned.withLocal` and `Pinned.«local»` reports `absentNameHits=0`; archived base `LeanIn/Runtime/Net.lean`
  has zero `def «local»`/`def withLocal` hits; the archived base `PinnedEnv` structure block has zero
  `«local»`/`local` fields (`pinnedEnvLocalFields=0`, 17 fields at base). A compile probe against the archived
  base importing `LeanIn.Runtime.Net` executes `#check LeanIn.Runtime.Pinned.«local»` and
  `#check LeanIn.Runtime.Pinned.withLocal` and fails with `unknown identifier`/`unknown constant` diagnostics
  naming both public names (`compileRefused=yes`, `unknownNames=yes`). Any probe failure for a non-absence
  reason is a setup failure, not absence evidence.
- **Detector-validity control (separate role, not absence evidence):** the same recursive base source search
  finds the byte-pinned existing base declarations (`def ret`, `def bind`, `def fail`, `def handle`,
  `def awaitTask`, `def placeOn`; `declarationHits > 0` at base lines 564, 570, 577, 583, 1973, 1866); the
  same compile-probe detector resolves existing `LeanIn.Runtime.Pinned.ret`, `.bind`, `.handle`, `.awaitTask`,
  `.placeOn` and `.«finally»` at base (`compileAccepted=yes`). It cannot also carry absence evidence.
- **Equivalent-exposure check:** base `LeanIn/Task/Basic.lean` has `Task.Async.withLocal` at line 1868,
  scoping only a `Task.Async` step's `Task.Ctx` and restoring its continuation; it does not install into a
  `Pinned` environment and has no `Pinned` entry point. Base `LeanIn/Runtime/Net.lean` has `Pinned.awaitTask`
  and `Pinned.startOnCore` carrying `callerLocal` into the body `Task.Ctx` at base, and private
  `compatLocal`/`buildOpCtx` fill operation contexts from a bound ctx, but that is a Task-level ambient read,
  not a public Pinned-local read/install. Base
  `Pinned.spawn`/`await`/`awaitShared`/`cancelShared`/`finally`/`placeOn`/`awaitTask`/`awaitLeaf`/
  `recvWithPinned`/`route.run` exist but none exposes a Pinned-local read or install; base
  `Pinned.placeOn`'s child context has no `«local»`, base `Pinned.finally` cleanup context has no `«local»`,
  base `PinnedConn.route.run` drops any caller-env local, and private `compatLocal` is not a public operation.
  Therefore no public Pinned-local read/install operation exists under another name
  (`publicPinnedLocalOps=0`, `pinnedEnvLocalFields=0`, `exposureOk=yes`).

Each of `BASE-LP16` through `BASE-LP20` prints one line with exact field order
`record:localpropagationbase|case=LPn|baseRev=919801f4aae2acb81992d727fce05d5dc84fe33e|sourceAbsent=yes|compileAbsent=yes|controlSource=present|controlCompile=resolved|exposureOk=yes`
and the same separately named stderr role lines as LP13–LP15:
`role=absence-evidence-source|...|absentNameHits=0`,
`role=absence-evidence-compile|compileRefused=yes|unknownNames=yes`,
`role=detector-validity-control-source|declarationHits=<n>`,
`role=detector-validity-control-compile|compileAccepted=yes`,
`role=equivalent-exposure-check|...|exposureOk=yes`. They exit `0` when all three hold, `2` for
setup/archive/build/probe-mechanics failure, and `1` when a new-surface condition does not hold. `BASE`
additionally runs LP16–LP20 pinned-base observations at `919801f4…`.

### LP16

**Scenario — Propagation through `Pinned.spawn`/`await`, `awaitShared` and `cancelShared`.**

- **Actor / boundary:** public-API probe row LP16; caller root on worker 0 starts one connectionless `Pinned`
  body with `Runtime.Pinned.startOn e 0` under an explicit empty firing local
  (`Task.Async.withLocal ({} : LeanIn.Task.Local)`) and awaits `PinnedEntry.await`; body uses public
  `Pinned.local`, `Pinned.withLocal`, `Pinned.spawn`, `Pinned.await`, `Pinned.detach`, `Pinned.awaitShared`,
  `Pinned.cancelShared`, `Pinned.handle`, `Pinned.awaitTask`, and public `Task.Async.«local»`.
- **Given:** `entryLocal := { requestId := 11, trace := "lp-entry" }`; empty local `{}` rendered `0:`; entry
  firing `Task.Ctx.«local»` explicitly empty; `Pinned.bind`/`handle`/`ret`/`fail` lexical restore is already
  pinned by LP15 and is exercised here through the child/recovery operations.
- **When:** in one `Pinned` body: read `entry ← Pinned.local`; inside `Pinned.withLocal entryLocal`:
  (1) `child ← Pinned.spawn` with a body reading `Pinned.local` and `Pinned.awaitTask Task.Async.«local»`,
  then `let (spawnPinned, spawnCtx) ← Pinned.await child`;
  (2) `child2 ← Pinned.spawn` with the same child body, then `Pinned.awaitShared (Pinned.detach child2)`
  observed as `awaitSharedPinned`/`awaitSharedCtx`, then in the same scope
  `afterSharedPinned ← Pinned.local` and `afterSharedCtx ← Pinned.awaitTask Task.Async.«local»`;
  (3) `pending ← Pinned.spawn (Pinned.awaitTask (⟨fun _ _ => pure ()⟩ : LeanIn.Task.Async Unit))`,
  `Pinned.awaitShared (Pinned.cancelShared pending (IO.userError "lp16-cancel"))` observed as
  `cancelStatus=ok`, then `Pinned.handle (Pinned.await pending)` recovery reading `Pinned.local` and
  `Pinned.awaitTask Task.Async.«local»` observed as `cancelledPinned`/`cancelledCtx`; after the outer scope
  read `afterScope ← Pinned.local`; return all observations.
- **Then:** exact ordered record
  `record:localpropagation|case=LP16|entry=0:|spawnPinned=11:lp-entry|spawnCtx=11:lp-entry|awaitSharedPinned=11:lp-entry|awaitSharedCtx=11:lp-entry|afterSharedPinned=11:lp-entry|afterSharedCtx=11:lp-entry|cancelStatus=ok|cancelledPinned=11:lp-entry|cancelledCtx=11:lp-entry|afterScope=0:|settlement=completed`.
  `spawnPinned`/`spawnCtx` bind the spawned child's `Pinned.local` and `Task.Async.local` to the enclosing
  `entryLocal` tag; `awaitSharedPinned`/`awaitSharedCtx` bind the detached child's observations through
  `Pinned.awaitShared` to the same tag; `afterSharedPinned`/`afterSharedCtx` bind the continuation context
  after `awaitShared`'s deferred item to `entryLocal`; `cancelStatus=ok` binds `Pinned.cancelShared` admission
  to the accepted result; `cancelledPinned`/`cancelledCtx` bind the `Pinned.handle` recovery continuation
  after the cancelled child's closed/cancel settlement to `entryLocal`; `afterScope=0:` binds the outer
  restored empty value; `settlement=completed` proves the body ran.
- **Why:** pins local propagation through `Pinned.spawn` child contexts, `Pinned.await` result/deferred items,
  `Pinned.awaitShared` deferred/result items and `Pinned.cancelShared`/`Pinned.handle` cancellation recovery
  inside a `Pinned.withLocal` scope.

### LP17

**Scenario — Propagation through `Pinned.awaitTask`, `Pinned.finally`, `Pinned.placeOn`, `PinnedConn.awaitLeaf`
and post-close reads.**

- **Actor / boundary:** public-API probe row LP17; one served connection handler on a fresh one-worker executor
  via public `Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce handler`
  (foreground route, one staged same-host loopback client, same harness as LP7/LP8; no `IO.asTask` server, clock
  or executor stop). Handler body uses public `Pinned.local`, `Pinned.withLocal`, `Pinned.awaitTask`,
  `Pinned.finally`, `Pinned.placeOn`, `PinnedConn.awaitLeaf`/`close`, public `Task.Async.«local»`, and the public
  `Runtime.Shared.ofEAsync`/`Pinned.awaitShared` observation idiom (`pinnedIO` writing a public cell;
  `pinnedDerivedLocal` reading `Task.Async.«local»` through a shared `ofEAsync` step). `Pinned.awaitTask` is
  called only while the connection is open and the route live; after `PinnedConn.close` all local/derived-local
  reads and IO exports use `Pinned.local`, `pinnedDerivedLocal` and `pinnedIO` (which do not check
  `env.closedFlag` or `env.routeLive`) and the executor remains live so `awaitShared`'s owner-push continuation
  resumes the handler.
- **Given:** `entryLocal := { requestId := 11, trace := "lp-entry" }`; empty local rendered `0:`; connection-wide
  seed empty; a public `Std.Mutex` cell for exported observations.
- **When:** in the served handler body: read `connEntry ← Pinned.local` and export it via `pinnedIO`
  (`connEntry`). In one `Pinned.withLocal entryLocal` scope: read `awaitTaskPinned ← Pinned.local` and
  `awaitTaskCtx ← Pinned.awaitTask Task.Async.«local»`; run `Pinned.finally` with a body reading `Pinned.local`
  and `awaitTask Task.Async.«local»` (`finallyBodyPinned`, `finallyBodyCtx`) and a finalizer reading both and
  exporting them via `pinnedIO` to the cell (`finallyFinPinned`, `finallyFinCtx`); run `Pinned.placeOn 0
  .strict` with a public `Task.EAsync IO.Error String` body that reads `Task.Async.«local»` and returns its
  tag (`placeBody`); call `PinnedConn.awaitLeaf (α := String) pc (fun resume => resume (.value "leaf"))` and
  observe `leafValue` plus continuation `leafPinned ← Pinned.local` and `leafCtx ← Pinned.awaitTask
  Task.Async.«local»` (connection still open); export the collected fields via `pinnedIO`. Then call
  `PinnedConn.close pc`, read `recvPinned ← Pinned.local` and `recvCtx ← pinnedDerivedLocal`, and export via
  `pinnedIO`; exit the scope and read `afterScopePinned ← Pinned.local` and `afterScopeCtx ← pinnedDerivedLocal`,
  and export via `pinnedIO`. The handler then returns; main reads the public cell and emits the record after the
  route returns.
- **Then:** exact ordered record
  `record:localpropagation|case=LP17|entry=11:lp-entry|connEntry=0:|awaitTaskPinned=11:lp-entry|awaitTaskCtx=11:lp-entry|finallyBodyPinned=11:lp-entry|finallyBodyCtx=11:lp-entry|finallyFinPinned=11:lp-entry|finallyFinCtx=11:lp-entry|placeBody=11:lp-entry|leafValue=leaf|leafPinned=11:lp-entry|leafCtx=11:lp-entry|recvPinned=11:lp-entry|recvCtx=11:lp-entry|afterScopePinned=0:|afterScopeCtx=0:|settlement=completed`.
  `connEntry=0:` binds the unchanged connection-wide seed; `awaitTaskPinned`/`awaitTaskCtx` bind
  `Pinned.local` and `Task.Async.local` through `Pinned.awaitTask`'s derived operation context; the
  `finallyBody*`/`finallyFin*` fields bind both body and cleanup context of `Pinned.finally` to `entryLocal`
  (the finalizer literal is the key derived context); `placeBody` binds the placed `Task.EAsync` body's
  `ctx.«local»` to `entryLocal`; `leafValue=leaf` proves `awaitLeaf` ran and `leafPinned`/`leafCtx` bind its
  result continuation context to `entryLocal`; `recvPinned`/`recvCtx` bind the explicit-close post-close
  observation to `entryLocal` through `Pinned.local` and `pinnedDerivedLocal`'s derived context local (both
  reachable after explicit close while the executor stays live); `afterScopePinned`/`afterScopeCtx` bind the
  restored empty value after the scope; `settlement=completed` proves the handler completed and the record was
  exported.
- **Why:** pins local propagation through `Pinned.awaitTask`'s operation context, `Pinned.finally`'s body and
  cleanup contexts, `Pinned.placeOn`'s body context, `PinnedConn.awaitLeaf`'s result continuation, and
  post-close `Pinned.local`/derived-local reads inside `Pinned.withLocal` with restore outside, all exported
  through the public `Shared.ofEAsync`/`Pinned.awaitShared` idiom.
- **Focused alternative (owner-stop and closed-recv branches):** stopping the owner executor would settle
  `PinnedConn.awaitLeaf`'s registered closed item (`ctxLocal` at `Net.lean:4189`, closed item `:4198`, result
  items `:4207`/`:4225`), but after `Sched.Executor.stop` `Pinned.awaitTask` refuses (`routeLive` false),
  `Pinned.liftIO` and `PinnedConn.liftIO` refuse (`routeLive` false/closed), and `Pinned.awaitShared`'s
  continuation push is refused with no remaining resume path; no public boundary both resumes the handler and
  exports a post-stop observation. Explicit `PinnedConn.close` does not fire owner close slots, so
  `PinnedConn.recvWithPinned` has no reachable `.error .closed` outcome and its closed path
  (`ctxLocal` at `Net.lean:3035-3042`) is not asserted. These branches are therefore covered by the
  normal-path contract above (the same `env.local` projection into `ctxLocal`) plus focused inspection of those
  exact source lines, with the limit stated on the contract page; no timeout or manufactured cut is used.

### LP18

**Scenario — Keep-alive per-request local distinction on one served connection handler.**

- **Actor / boundary:** public-API probe row LP18; one served connection handler on a fresh one-worker executor
  via public `Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce handler` with
  one staged same-host loopback client; handler body uses public `Pinned.local`, `Pinned.withLocal`,
  `Pinned.awaitTask`, public `Task.Async.«local»`.
- **Given:** `localA := { requestId := 22, trace := "lp-A" }` rendered `22:lp-A`; `localB := { requestId := 44,
  trace := "lp-B" }` rendered `44:lp-B`; empty local rendered `0:`; connection-wide seed empty; one served
  connection.
- **When:** in the served handler body: read `connEntry ← Pinned.local`; run request A as
  `Pinned.withLocal localA` reading `Pinned.local` and `Pinned.awaitTask Task.Async.«local»`
  (`requestAPinned`, `requestACtx`); read `between ← Pinned.local`; run request B as `Pinned.withLocal localB`
  reading both (`requestBPinned`, `requestBCtx`); read `connAfter ← Pinned.local` and
  `ctxAfter ← Pinned.awaitTask Task.Async.«local»`. The handler returns after both per-request scopes; the
  single connection closes and the client sees EOF.
- **Then:** exact ordered record
  `record:localpropagation|case=LP18|entry=0:|connEntry=0:|requestAPinned=22:lp-A|requestACtx=22:lp-A|between=0:|requestBPinned=44:lp-B|requestBCtx=44:lp-B|connAfter=0:|ctxAfter=0:|settlement=completed`.
  `entry=0:`/`connEntry=0:` bind the connection-wide seed to empty; request A and request B bind both
  `Pinned.local` and `Task.Async.local` to their own distinct request operands (`22:lp-A`, `44:lp-B`),
  rejecting single-value caching or connection-wide overwrite; `between=0:`, `connAfter=0:` and `ctxAfter=0:`
  bind restore between and after requests to the unchanged connection-wide empty seed; `settlement=completed`
  proves the handler ran both requests on one served connection.
- **Why:** pins that a serving route's keep-alive handler installs each request's context through
  `Pinned.withLocal` without re-seeding or contaminating the connection-wide `PinnedEnv.local`; the stated
  limit is that the model uses two per-request `withLocal` scopes on one served connection handler rather than
  an HTTP keep-alive request loop.

### LP19

**Scenario — Compiled pinned-body machine and finalizer inside `Pinned.withLocal` observe installed local in
`ctx.«local»`.**

- **Actor / boundary:** public-API probe row LP19; one served connection handler on a fresh one-worker executor
  via public `Runtime.serveGroupCarriers` with one staged same-host loopback client. The probe defines one
  compiled pinned-body `async def` machine taking the public `LeanIn.Runtime.PinnedConn` carrier parameter and
  `(push : Task.Item → BaseIO Unit)` plus a public observation mutex; the machine's body awaits
  `LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»` and its top-level `finally do` finalizer also awaits
  `LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»` and appends `fin:<tag>` to the mutex. The handler
  drives the machine through public `(PinnedConn.route pc).run (fun pc' => machine pc' push fin)` inside and
  outside `Pinned.withLocal`.
- **Given:** `entryLocal := { requestId := 11, trace := "lp-entry" }`; empty local rendered `0:`; connection-wide
  seed empty; distinct public mutexes for the scoped finalizer and the outside-scope control finalizer.
- **When:** in the served handler body: run
  `let scoped ← Pinned.withLocal entryLocal ((PinnedConn.route pc).run (fun pc' => lp19Machine pc' push finScoped))`;
  observe the body result and the scoped finalizer list (`fin:11:lp-entry`); then run
  `let control ← (PinnedConn.route pc).run (fun pc' => lp19Machine pc' push finControl)` outside any
  `withLocal` scope; observe the control body result (`0:`) and control finalizer (`fin:0:`).
- **Then:** exact ordered record
  `record:localpropagation|case=LP19|entry=11:lp-entry|body=11:lp-entry|fin=fin:11:lp-entry|controlBody=0:|controlFin=fin:0:|settlement=completed`.
  `body=11:lp-entry` binds the compiled pinned machine's awaited `Task.Async.local` (its generated hidden
  local/derived op-context local) to the enclosing `Pinned.withLocal` operand, and `fin=fin:11:lp-entry` binds
  the same machine's `finallyEntryPinned` cleanup context to that operand; `controlBody=0:` and
  `controlFin=fin:0:` bind the paired outside-scope run to the empty local (rejecting an always-installed
  value); `settlement=completed` proves there was no refusal/missing result.
- **Why:** pins that a compiled pinned-body machine and its generated `finallyEntryPinned` finalizer running
  inside `Pinned.withLocal` observe the installed local in their derived `ctx.«local»` (and thus their generated
  hidden local/op-route awaits), with restore outside the scope.

### LP20

**Scenario — Hand-written `Task.EAsync` wrapper inside `Pinned.withLocal` observes installed local in
`ctx.«local»`.**

- **Actor / boundary:** public-API probe row LP20; caller root on worker 0 starts one connectionless `Pinned`
  body with `Runtime.Pinned.startOn e 0` under an explicit empty firing local
  (`Task.Async.withLocal ({} : LeanIn.Task.Local)`) and awaits `PinnedEntry.await`; the body defines/uses a
  hand-written `LeanIn.Task.EAsync IO.Error String` wrapper (writing its step in `Task.Async`/`EAsync`
  directly, not through the compiler) that reads `LeanIn.Task.Async.«local»` and returns that tag as its `.ok`
  value, run through public `Pinned.awaitTask` inside and outside `Pinned.withLocal`.
- **Given:** `entryLocal := { requestId := 11, trace := "lp-entry" }`; empty local rendered `0:`; entry firing
  local explicitly empty; wrapper returns `.ok (localTag l)` so its result renders `ok:<tag>`.
- **When:** in one `Pinned` body: read `entry ← Pinned.local`; inside `Pinned.withLocal entryLocal`: run
  `let scoped ← Pinned.awaitTask lp20Wrapper` (observe `scoped`), then read
  `afterScopedPinned ← Pinned.local` and `afterScopedCtx ← Pinned.awaitTask Task.Async.«local»`; after the scope
  run `let outside ← Pinned.awaitTask lp20Wrapper` (paired outside-scope control). Return the observations.
- **Then:** exact ordered record
  `record:localpropagation|case=LP20|entry=0:|scoped=ok:11:lp-entry|afterScopedPinned=11:lp-entry|afterScopedCtx=11:lp-entry|outside=ok:0:|settlement=completed`.
  `scoped=ok:11:lp-entry` binds the hand-written `Task.EAsync` wrapper's derived operation context
  `ctx.«local»` (read through `Task.Async.local`) to the enclosing `Pinned.withLocal` operand;
  `afterScopedPinned`/`afterScopedCtx` bind the enclosing scope's continuation context to the same operand;
  `outside=ok:0:` binds the same wrapper run outside the scope to the empty local, rejecting an
  always-installed value; `entry=0:` binds the connectionless entry local; `settlement=completed` proves the
  body ran.
- **Why:** pins that a hand-written `Task.EAsync` wrapper run inside `Pinned.withLocal` through the public
  pinned operation boundary observes the installed local in its derived `ctx.«local»`, with restore outside the
  scope.

**Record grammar, commands and limits.** The LP16–LP20 current-tree records use the same
`record:localpropagation|case=LPn|...` grammar and exact field arrays in the script as LP1–LP15; option values
render `none` or `some:<value>`, `Local` values render `<requestId>:<trace>`, and the empty local renders `0:`.
Additional commands:

```bash
nix develop -c bash tests/local-propagation-contract.sh LP16
nix develop -c bash tests/local-propagation-contract.sh LP17
nix develop -c bash tests/local-propagation-contract.sh LP18
nix develop -c bash tests/local-propagation-contract.sh LP19
nix develop -c bash tests/local-propagation-contract.sh LP20
nix develop -c bash tests/local-propagation-contract.sh BASE-LP16
nix develop -c bash tests/local-propagation-contract.sh BASE-LP17
nix develop -c bash tests/local-propagation-contract.sh BASE-LP18
nix develop -c bash tests/local-propagation-contract.sh BASE-LP19
nix develop -c bash tests/local-propagation-contract.sh BASE-LP20
```

LP16–LP20 use the same build recipe (`lake build LeanIn:static netuv pinned_cell lane_handoff_common
lane_handoff_mpsc lane_handoff_spsc sync_core`), row extraction, watchdog and link path as LP1–LP15; no new
contract framework is introduced. LP16–LP20 add no live-clock assertion, elapsed-time measurement or
throughput/scheduling-order claim; the loopback peer is same-host only, and the external watchdog is the outer
bound. The pinned-base observation builds the archived base `LeanIn.Runtime.Net` module (plus the base
`LeanIn.Runtime.AtomicUInt64:c.o.export` interpreter object and `netuv` socket shim used by the existing base
absence recipe) in the isolated archive and does not edit the archive outside copying the three contract files.

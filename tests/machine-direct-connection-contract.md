# Single-owner machine-direct connection contract

This page pins the observable behavior of `Runtime.serveSingleOwner`, the ordinary `Runtime.serveShared`
qualified single-owner direct selection and fallback, the direct-view `Conn` raw fast path, its limits
and general-path fallback, and the VM integration over that route, plus the non-asserting measurement
mode for `docs/PERFORMANCE.md` §17, §18, §19, §20, §21 and §22. The executable checks live in
`tests/machine-direct-connection-contract.sh`.

Run one scenario from the repository root through the pinned dev shell:

```bash
nix develop -c bash tests/machine-direct-connection-contract.sh MD1
nix develop -c bash tests/machine-direct-connection-contract.sh MD2
nix develop -c bash tests/machine-direct-connection-contract.sh MD3
nix develop -c bash tests/machine-direct-connection-contract.sh MD4
nix develop -c bash tests/machine-direct-connection-contract.sh MD5
nix develop -c bash tests/machine-direct-connection-contract.sh MD6
nix develop -c bash tests/machine-direct-connection-contract.sh MD7
nix develop -c bash tests/machine-direct-connection-contract.sh MD8
nix develop -c bash tests/machine-direct-connection-contract.sh MD9
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --help
nix develop -c bash tests/machine-direct-connection-contract.sh SOURCE --help
```

Exit status: `0` every assertion of the selected scenario holds, `MEASURE` printed its record or
`SOURCE` wrote its source; `1` the selected scenario's own `Then` failed; `2` a setup failure before
or around the assertion
(build, compile or link failure, missing executable, unknown selector, missing or malformed record,
absent expected record, missing measurement tool, or watchdog expiry). A watchdog expiry is a setup
error and never a pass or a `Then`.

MD1-MD6, MD8 and MD9 each compile a temporary public LeanIn caller from an embedded heredoc into
`mktemp` scratch and link it against the checkout's objects through the `controls` link response
(minus its controls export); no tracked Lean source is created. MD7 is a pure file-text pin over the
tracked documentation and `docs/PERFORMANCE.md` §17, §18, §19, §20, §21 and §22: it builds and executes nothing and
reads only those files. The only peer for MD1-MD6, MD8 and MD9 is a deterministic Python loopback client on
`127.0.0.1` port 0;
ordering is by marker files and promises; bounded polling waits only detect markers/setup and never
decide an outcome. No scenario reads the live clock for a decision, reaches an external service or model, or
asserts a timing/throughput threshold. The fixture writes only its temporary directory and stdout/stderr;
the `MEASURE` mode writes only to the caller's `--out` directory outside the repository, and the
`SOURCE` mode writes only to its `--out` file outside the repository.

## Public boundary and common limits

**Boundary.** `Runtime.serveSingleOwner`, the ordinary `Runtime.serveShared` single-owner route and its
body `Conn`, the direct-view `Conn` handed to its body, the public raw leaves
`Io.recvRaw`/`Io.recvStallRaw`/`Io.sendAllRaw`/`Io.sendRaw`/`Io.recvWithdrawable`/`Io.closeRaw`, public
awaited `Conn.recv`/`Conn.sendAll`, `Conn.setDelivery`, `Io.CarrierLoop.directOpCounts`, and the VM
public effects. No scenario reads a private field, registry, listener field or internal helper;
`Io.directViewPlan` is not called.

**Counters.** `directOpCounts lp` returns `(directHits, fallbacks)` per loop: `directHits` counts raw
leaves on a direct-view `Conn` that registered in the owner-only direct slot table; `fallbacks`
counts raw leaves on a direct-view `Conn` that took the general ticketed path. `closeRaw` is
synchronous and uncounted. Awaited `Conn.*` general-path operations do not increment either raw-leaf
counter. Each arm uses a fresh loop/process so counters start at zero.

**Common limits.**

- The direct route covers `Runtime.serveSingleOwner` and the qualified ordinary `Runtime.serveShared`
  single-owner body (loop-owned, unpinned, no owner lane, free route cell, calling thread the loop
  owner); unqualified `serveShared` shapes, group routes, pinned connections and the default context
  keep their existing fallback behavior.
- Limits are: default context, group/pinned/owner-lane connections, non-owner-thread calls, an
  already-occupied same-direction slot, withdrawable/timeout/control forms, unswept harness reads,
  awaited `Conn.*`, and `Conn.setDelivery` on a direct view (refused with the typed message). The
  direct route is local loopback only.
- Overlapping same-direction **writes** are supported through the general fallback and are pinned by
  MD2a. Overlapping **reads** on one connection are not supported by the C shim's single native read
  slot; an occupied direct read slot falls back, but two overlapping reads are not promised to both
  complete and are excluded from this contract.
- Deadline expiry on a swept direct read is not exercised: MD1/MD5 arm a long harness timer so the
  wheel reading is virtual 0 and the client data completes the read before any advance; no assertion
  advances the clock or bounds elapsed time.
- H1-shaped bodies here are local fixtures, not the `sc-http-lean` codec; H1 codec-level cost remains
  in sc-http-lean (#141/#142/#143).

## Base observations — `new surface` at 86ff04b

The intended direct entry and observation do not exist at the nominated base
`86ff04b280e12ec58fec810054a1bd214aacf4ec` under any name. The base observation was taken in an
isolated copy outside the repository:

```bash
tmp_base=$(mktemp -d)
git archive 86ff04b280e12ec58fec810054a1bd214aacf4ec | tar -x -C "$tmp_base"
```

**Absence evidence (search detector).** The same base tree was searched for every direct name:

```bash
LC_ALL=C grep -R -n -E 'serveSingleOwner|directOpCounts|directViewPlan|np_ctx_direct' "$tmp_base/LeanIn" "$tmp_base/c"
```

- exit status `1`; zero output lines. The direct entry, counter accessor, bridge helper and native
  `np_ctx_direct*` symbols are all absent from `LeanIn/` and `c/`.

**Absence evidence (compile detector).** A temporary `module` probe in the isolated base copy:

```lean
module
import LeanIn
#check LeanIn.Runtime.serveSingleOwner
#check LeanIn.Runtime.Io.CarrierLoop.directOpCounts
```

compiled with `nix develop -c lake env lean -c f246-base-probe.c f246-base-probe.lean` exited `1`
with:

```
f246-base-probe.lean:3:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.serveSingleOwner`
f246-base-probe.lean:4:7: error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.Io.CarrierLoop.directOpCounts`
```

**Equivalent-exposure check.** The base surface offers only `serveShared` and its group/pinned
general routes and the general ticketed raw leaves; there is no public entry or read-only observation
that exposes a direct single-owner view or direct/fallback counters. The absence search and compile
refusal cover the intended public names and internal direct symbols, so no equivalent direct
boundary exists under another name.

**Detector-validity controls (separate role, same detectors).**

1. The same search detector on the same base tree finds `serveShared`: 44 matching lines in
   `LeanIn/`, proving the detector reads a present public name in the same checkout.
2. `nix develop -c bash tests/caller-loop-serve-contract.sh CL1` in the isolated base copy exited
   `0`, reporting `CL1|ok|loopOwnerTid=...|handlerTid=...|response=cl1-scripted-response|...`.
   This shows the compile/link/serveShared/loopback/record detector accepts a correct general route
   exchange.
3. A temporary base-adapted `serveShared` caller compiled and ran green in the isolated base copy
   over the same loopback client/record detector:
   - raw leaves `recvWithdrawable` (immediately withdrawn) + awaited `recvRaw` + `sendRaw` +
     `closeRaw`: exact client bytes `Cbase-reply` and EOF, `serve=ok`;
   - `Conn.setDelivery` on a general adopted pipe connection: accepted (`setDelivery=accepted`);
   - the same compiled `async def` `Op.Interface` codec over `serveShared` with `Clock.live`:
     exact bytes `md5-request\nmd5-reply\n` and EOF, `serve=ok`;
   - a no-scope VM machine performing `recv`/`sendAll`/`close` over `serveShared`: exact bytes
     `vm-request\nbase-vm-reply\n` and EOF, `serve=ok`.
4. `nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV1` in the isolated base copy exited
   `0` (`value=7`, waiter and resolver on distinct carriers), and
   `nix develop -c bash tests/cancel-handler-contract.sh CH2` / `CH3` exited `0`
   (`CH2 Then holds — forms=..., control=sleepE`; `CH3 Then holds — phases=...`).

These controls establish the compile/link/loopback/close/VM/record detectors are sensitive on the
base tree; they are not equivalent direct boundaries. No reconstructed cut was staged and the
scenarios are `new surface`, not `red`.

## MD1 — direct raw loopback echo, thread identity, counters, and close

**Actor.** A standalone compiled LeanIn application serving one listener through
`Runtime.serveSingleOwner` inside `Runtime.withCarrierLoop`/`Runtime.runOn`, and the fixture's
deterministic loopback client.

**Boundary.** `Runtime.serveSingleOwner`, the direct-view `Conn`, `Io.recvStallRaw`, `Io.sendAllRaw`,
`Io.closeRaw`, `Io.CarrierLoop.directOpCounts`, the announced address, and client-observed bytes/EOF.

**Given.** One listener on loopback port 0 announced to the fixture; a fresh loop and one-worker
executor; a `HarnessClock` whose 60 s timer is armed on the loop so its wheel reads virtual 0.

**When.** The client connects after the announcement and sends the fixed request `md1-request\n`;
the body reads it with `Io.recvStallRaw c (60s) 1024`, derives a reply `md1-request\nmd1-reply\n`,
sends it with `Io.sendAllRaw c #[reply]`, records `Io.closeRaw c`, and calls `completion.done ()`.

**Then.**

- The client receives exactly the derived reply bytes and then EOF.
- The body, the read callback and the write callback all ran on the loop owner thread recorded
  before the route; the request/response hex values are the derived values.
- `directOpCounts` satisfies `afterHits = beforeHits + 2` (one direct read and one direct `sendAll`;
  `closeRaw` is uncounted) and `afterFallbacks = beforeFallbacks`.
- The route returns `.ok ()`.
- After one no-op `Runtime.runOn` on the loop, binding the exact announced address succeeds (the
  affirmative listener-close control), and the rebound listener is closed.

**Reachability / Base observation — `new surface`.** Public `serveSingleOwner` and `directOpCounts`
are absent at `86ff04b`; the absence search and compile-refusal observations above establish that.
Detector-validity controls: base `serveShared` exact loopback exchange (CL1 and the base-adapted raw
echo) are green on the same bytes/EOF/close/rebind detector.

**Explicit limits.** One connection, one request/response; no deadline expiry; no timing or H1 codec
claim.

**Why.** The normal single-owner echo path must move bytes on the loop owner thread through the
direct table without tickets, routes or extra counted fallbacks, and close its connection and
listener exactly once.

## MD2 — fallback: cross-thread, occupied direction, control/withdrawable counter and result semantics

**Actor.** A standalone compiled LeanIn caller serving one connection per fresh arm through
`Runtime.serveSingleOwner`, a deterministic loopback client, and (MD2c) a dedicated OS thread owning
no carrier loop.

**Boundary.** `Runtime.serveSingleOwner`, public raw leaves `sendRaw`, `recvRaw`, `sendAllRaw`,
`recvWithdrawable`, `Io.CarrierLoop.directOpCounts`, callback thread ids, and client bytes.

**Given / When / Then (separate caller process and loop per arm).**

- **MD2a occupied same-direction write.** Body issues two back-to-back `sendRaw c #[A]` and
  `sendRaw c #[B]` on the owner thread; the first takes the direct write slot, the second sees it
  occupied and falls back to the general ticketed path. Both callbacks return `.ok ()` on tids equal
  to the body's loop-owner tid; the client reads to EOF and receives exactly `AB` in order;
  `directHits` delta is `1`, `fallbacks` delta is `1`; the body closes after both callbacks.
- **MD2b control/withdrawable fallback.** Body calls `recvWithdrawable c 1 resume` (fallback), invokes
  the returned withdrawal action before the client sends, then calls `recvRaw c 1` (direct). The
  withdrawable resume count is `0`; the direct read returns exactly one byte `C` on the loop-owner
  tid; the client receives zero further bytes and EOF; counters are `directHits=1, fallbacks=1`.
- **MD2c cross-thread raw leaf.** Body registers a direct `recvRaw c 1` and releases a gate to a
  dedicated non-owner OS thread; that thread calls `sendRaw c #[md2c-foreign]`. The client waits for
  the read-armed marker, sends `R`, and reads exactly `md2c-foreign` then EOF; both the read callback
  and the foreign write callback run on the loop owner tid, the foreign caller tid differs from the
  loop owner tid, both results are `.ok`, and counters are `directHits=1, fallbacks=1`. A foreign
  failure is reported as a scenario failure, not a pass.

**Reachability / Base observation — `new surface`.** The direct-view `Conn` and `directOpCounts` are
absent at `86ff04b`. The base-adapted raw control (withdrawable, `recvRaw`, `sendRaw`, `closeRaw`)
and CL1 pass green over `serveShared`, proving the detector reaches these operations on the general
path; no equivalent direct/fallback boundary exists.

**Explicit limits.** Counts are per fresh loop; overlapping same-direction writes only (overlapping
reads excluded by the common limit); the cross-thread callback-on-loop-thread claim is for this
empty-route general fallback shape; withdrawable semantics follow the existing general raw contract
(late completion after withdrawal is ignored); no timer, scope or performance assertion.

**Why.** Every unsupported shape must fall back to the unchanged general path while delivering the
same bytes, order and result semantics, and the direct/fallback counters must distinguish them.

## MD3 — close-on-exit, failure precedence, and stop no-loss

**Actor.** A standalone compiled LeanIn caller serving connections through
`Runtime.serveSingleOwner`, deterministic loopback clients, and a steward thread using
`Sched.Executor.stop`.

**Boundary.** `Runtime.serveSingleOwner` return `Except IO.Error Unit`, body `CompletionOf` terminal
(`done`/`fail`), peer EOF, listener close/rebind, `Sched.Executor.stop`, and loopback bytes/markers.

**Given / When / Then.**

- **MD3a body failure / raw throw / close-on-exit.** One invocation admits two connections
  (`count? = some 2`). Body 1 reads one request byte with direct `recvRaw`, sends the derived reply
  with direct `sendAllRaw`, then `completion.fail (IO.userError "md3-body-fail")`; body 2 reads its
  request byte and throws `IO.userError "md3-raw-throw"` from the raw callback without calling
  completion. Both clients are connected before body 1 fails (body-1/body-2 markers and the reply
  marker order the requests deterministically). The route returns `.error` with `userError`
  `[md3-body-fail]`; both clients observe EOF (client 1 after the derived reply, client 2 with no
  bytes); direct counters record three direct raw registrations (`recvRaw`×2 + `sendAllRaw`) and zero
  fallbacks; after one no-op `runOn` the announced address binds again; the route drained only after
  both bodies reached their terminal.
- **MD3b stop no-loss.** One direct body registers a direct `recvRaw c 1`, writes `bodyReadArmed`
  after the raw leaf returns; the steward waits for that marker, calls `Executor.stop`, then writes
  `stopped`; the client waits for `stopped` before sending `Q`. The body's read completes with `Q`,
  replies `Q-md3b-reply` via direct `sendAllRaw`, calls `completion.done ()` once. The serving call
  returns `.ok ()` after the drain (not early, not hung), the client receives the exact reply and EOF,
  the body terminal count is `1`, the steward reports no error, and counters are `hits=2,
  fallbacks=0`.
- **MD3c explicit body close.** A separate arm whose body calls `Io.closeRaw c` (returns `true`) and
  `completion.done ()`: the route returns `.ok ()`, the client observes EOF with no bytes, and
  counters are `hits=0, fallbacks=0` (close is uncounted).

**Reachability / Base observation — `new surface`.** `Runtime.serveSingleOwner` and
`directOpCounts` are absent at `86ff04b`. CL1 passes green on the same loopback/close/serve-return
detector; the base `serveShared` stop/drain semantics are the existing boundary, not an equivalent
direct entry.

**Explicit limits.** Close-refusal precedence is not force-induced here (covered by `Conn.serve` and
the existing stop/no-loss contracts). MD3b releases the pending direct read through client data after
the stop marker; it does not force abort of a pending direct read by loop teardown. The stop arm uses
the public `Executor.stop` shape, not an internal stop hook. No timing threshold.

**Why.** A body terminating successfully, failing, or throwing before completion must close its
connection once with the same precedence and no lost body, and an executor stop must not drop a
pending direct body or its terminal.

## MD4 — `Conn.setDelivery` refusal on a direct view and awaited `Conn` general fallback

**Actor.** A standalone compiled LeanIn caller whose body receives the direct-view `Conn` from
`Runtime.serveSingleOwner` and the deterministic loopback client.

**Boundary.** `Runtime.serveSingleOwner`, `Conn.setDelivery`, awaited `Conn.recv` (driven through
`Runtime.runOn lp e`), direct `Io.sendAllRaw`, `Io.CarrierLoop.directOpCounts`, and client bytes.

**Given / When / Then.**

- The body calls `Conn.setDelivery c (ownerPush) (foreignPush)` with dummy pushes and catches the
  thrown `IO.Error`. The constructor is `userError` and the message is exactly
  `Conn.setDelivery: this connection is a direct single-owner view; its completions run inline on its owning loop thread and it has no installable delivery route`.
- The refusal leaves the direct view usable: the body awaits `Conn.recv c hooks 1024` on the loop,
  reads the fixed request, sends the derived reply through direct `Io.sendAllRaw`, and completes.
  The client receives exactly `md4-request\nmd4-reply\n` then EOF.
- `directOpCounts` delta is `hits=1, fallbacks=0`: awaited `Conn.recv` did not increment the raw
  counters, and the following direct `sendAllRaw` still took the direct path on the loop owner tid,
  proving no delivery route was published on the direct view. The body and write callback tids equal
  the loop owner tid.

**Reachability / Base observation — `new surface`.** `serveSingleOwner`/direct view is absent at
`86ff04b`. Base `Conn.setDelivery` exists on general connections; the base-adapted control accepted
its route on a general pipe connection, and CL1 plus the base adapted raw echo showed awaited/raw
general-path exchanges green on the same detector.

**Explicit limits.** The exact refusal text is pinned; the fixed 82-row refusal table is not edited
or extended. Awaited `Conn` machine-op wrappers stay on the general Task/Join path and are not
counted in raw-leaf counters. No timing.

**Why.** A direct view must refuse route installation with a typed invariant error without breaking
its subsequent operations, and awaited general operations must keep their existing bytes and
counter semantics.

## MD5 — compiled `Op.Interface` body: direct swept read + unswept fallback

**Actor.** A standalone compiled LeanIn caller running an `async def` handler declared over
`LeanIn.Async.Op.Interface` (using `Op.read`, `Op.sendAll`, `Op.close`), served through
`Runtime.serveSingleOwner` with `Op.leanIn c clock`, and the deterministic loopback client.

**Boundary.** `Runtime.serveSingleOwner`, `LeanIn.Async.Op.Interface`, `Op.read`/`Op.sendAll`/`Op.close`,
`Async.Op.leanIn`, `Io.CarrierLoop.directOpCounts`, and client bytes.

**Given / When / Then.**

- **MD5a swept direct arm.** The body arms a long harness timer on the loop so the wheel reads virtual
  0, builds `clock := { HarnessClock.clock hc with swept := true }`, and runs
  `md5Codec.run (Op.leanIn c clock) completion`. The handler records its entry tid, awaits
  `Op.read` with a 60 s deadline, derives and sends `md5-request\nmd5-reply\n` with `Op.sendAll`, and
  closes with `Op.close`. The client receives those exact bytes and EOF; `serve=ok`; entry, body
  and completion tids equal the loop owner tid; `closeRaw` reported `true`; `directOpCounts` delta is
  `hits=2, fallbacks=0` (direct read + direct `sendAll`; `closeRaw` uncounted).
- **MD5b unswept fallback arm.** The same compiled handler is served with
  `clock := HarnessClock.clock hc` (`swept = false`), whose `Op.read` takes `recvTimeoutRaw` on the
  general path. The request arrives before any deadline advance; the response is sent through direct
  `Op.sendAll`; the client receives the exact derived bytes and EOF; `serve=ok`; tids equal the loop
  owner; `closeRaw` reported `true`; counters are `hits=1, fallbacks=1`.

**Reachability / Base observation — `new surface`.** The direct `serveSingleOwner` boundary and
counters are absent at `86ff04b`. The base-adapted compiled codec over `serveShared` with
`Clock.live` returned the exact loopback response (`md5-request\nmd5-reply\n`, `serve=ok`), and CL1
passes on the same compiled-body/`Op.Interface`/loopback detector.

**Explicit limits.** Local H1-shaped fixture, not the sc-http-lean codec; deadline expiry is not
exercised (the harness instant is not advanced); loopback scheduling is deterministic; no timing
threshold; counts assume no other raw leaves on that fresh loop.

**Why.** The existing `Async.Op.Interface` contract and `Op.leanIn` adapter must run a compiled
machine on the direct path for swept reads and direct sends, and keep the general timeout path for
unswept reads without changing interface types or result bytes.

## MD6 — VM no-scope/runAsync integration, cross-thread first-wins, scoped control, and pure-attempt inline

**Actor.** A standalone compiled LeanIn caller serving a compiled VM machine over the direct route
through `Runtime.serveSingleOwner`, dedicated helper/steward thread(s), and the deterministic
loopback client.

**Boundary.** `Runtime.serveSingleOwner`, public VM/VMOf effects (`VM.recv`, `VM.sendAll`, `VM.ioE`,
`VM.close`, `VM.throw`, `VM.attempt`, `VM.abort`, `VM.requestScope`, `VM.withScope`, `VM.runAsync`,
`VM.runAsyncScoped`, `Scope.*`, `HarnessClock`), `directOpCounts`, and client bytes.

**Given / When / Then.**

- **MD6a no-scope machine over the direct route.** The body builds a `VM` machine doing `VM.recv`,
  `VM.sendAll`, an `ioLeaf` value check and `VM.close`, runs it with `VM.runAsync`, and resumes on
  the loop owner tid exactly once. The client sends `md6a-request\n` and receives exactly
  `md6a-request\nmd6a-reply\n` then EOF; `serve=ok`; `directOpCounts` delta is `hits=2,
  fallbacks=0`; the machine read/reply hex values are the derived values.
- **MD6b raise/abort/ioLeaf outcomes under `requestScope`.** The direct body runs, in one request,
  a `VM.requestScope` machine that throws a user error, one that calls `VM.abort` with a reason, an
  `ioLeaf` value machine returning `11`, and an `ioLeaf` throwing machine, each counted; the response
  bytes carry the exact outcomes `userError:md6b-raise`, `userError:md6b-abort-reason`, `io:11`,
  `userError:md6b-io-throw`, and each machine resumed exactly once (`resumeCounts=1,1,1,1`). The
  client receives the exact derived response + EOF; `serve=ok`; counters `hits=2, fallbacks=0`.
- **MD6c cross-thread `VM.runAsync` first-wins.** A machine suspends on a public `ioLeaf` storing its
  completion callback; a dedicated helper OS thread (owning no carrier loop) invokes the stored
  callback with `7` then `9`. `VM.runAsync`'s resume runs exactly once with value `7` on the
  resolver's tid (equal to the helper tid and different from the registration tid); the duplicate
  resolution is ignored (`resumeCount=1`, `helperFinished=1`, no helper error).
- **MD6d scoped guarded control.** A non-cancelled arm runs a machine under `VM.withScope` +
  `VM.requestScope` through `VM.runAsyncScoped`: it returns `.ok 5`, resumes once, and its
  `Scope.onExit` cleanup runs once. A cancelled arm parks an `ioLeaf` on a gate; a steward thread
  calls `Scope.cancelNow` after the leaf-parked marker; the machine settles `.aborted` with
  `userError:VM: the scope was cancelled`, cleanup runs exactly once across repeated cancel/exit,
  the resume runs once on the steward thread, and a late stored-callback completion after
  cancellation advances no post-step (`postSteps=0`, `lateAccepted=0`).
- **MD6e pure-attempt inline arm.** The direct body runs
  `VM.runAsync (VM.attempt (pure (1 : Nat)))` and records the outcome, resume count, inline/resume
  tid; the result is `ok:1` with exactly one resume that ran inline during the call on the
  loop-owner thread. The body sends a response derived from that value over the direct raw path;
  the client receives `md6e-request\n|md6e|ok:1|inline=1\n` then EOF; `serve=ok`; counters `hits=2,
  fallbacks=0`.

**Reachability / Base observation — `new surface`.** `serveSingleOwner` integration and
`directOpCounts` are absent at `86ff04b`. The VM behavior arms themselves exist at base and are
covered by the base `RV1`, `CH2`/`CH3` controls and by the base-adapted VM machine over
`serveShared` returning exact `vm-request\nbase-vm-reply\n`; the absent boundary is the direct route,
not VM semantics.

**Explicit limits.** VM no-scope semantics and the guarded scoped path are asserted through public
outcomes; MD6e is behavior-only (the no-cell cost is the `MEASURE vm` pure-attempt callgrind arm);
MD6c uses gated ordering rather than a race claim beyond first-wins/one delivery; the scoped arm
mirrors existing CH/RV semantics and adds no cancellation contract; loopback only; no live clock or
timing threshold.

**Why.** The direct route must compose with the VM no-scope leaf path, preserve raise/abort/ioLeaf
outcomes and request-scope cleanup, keep cross-thread first-wins and resolver-thread resumption, and
retain the guarded scoped path and the pure-attempt inline result.

## MD8 — ordinary `serveShared` single-owner raw echo selects the direct path

**Actor.** A standalone compiled LeanIn application serving one connection through
`Runtime.serveShared` inside `Runtime.withCarrierLoop`/`Runtime.runOn`, and the fixture's deterministic
loopback client.

**Boundary.** `Runtime.serveShared`, the body `Conn`, `Io.recvStallRaw`, `Io.sendAllRaw`, `Io.closeRaw`,
`Io.CarrierLoop.directOpCounts`, the announced address, and client-observed bytes/EOF.

**Given.** One listener on loopback port 0 announced to the fixture; a fresh loop and one-worker
executor; a `HarnessClock` whose 60 s timer is armed on the loop from the body so its wheel reads
virtual 0; the body is `Shared.ofEAsync` over a compiled `async def` echo handler.

**When.** The client connects after the announcement and sends the fixed request `md8-request\n`; the
body reads it with `await Io.recvStallRaw c 60s 1024`, derives the reply
`md8-request\nmd8-reply\n`, sends it with `await Io.sendAllRaw c #[reply]`, records `Io.closeRaw c`,
and returns.

**Then.**

- The client receives exactly the derived reply bytes and then EOF.
- The body, the read resume and the write resume all ran on the loop owner thread recorded before the
  route; the request/response hex values are the derived values and `closeRaw` returned `true`.
- `directOpCounts` satisfies `afterHits = beforeHits + 2` (one direct swept read and one direct
  `sendAll`; `closeRaw` is uncounted) and `afterFallbacks = beforeFallbacks`.
- The route returns `.ok ()`.
- After one no-op `Runtime.runOn` on the loop, binding the exact announced address succeeds (the
  affirmative listener-close control), and the rebound listener is closed.

**Reachability / Base observation — `red` (base `c4373a601aeeeda8db413209c01520cfdc202e79`).** At
`c4373a6` the ordinary `serveShared` body receives the general `Conn`; its raw leaves take the general
ticketed path and never touch the direct table, so the observed run fails at its own `Then`:

```
MD8 Then failed: directOpCounts delta is hits=0 fallbacks=0, expected hits=2 fallbacks=0
```

with the same run's record showing the general-route control outcomes green
(`serve=ok|rebind=ok|closeOk=1|requestHex=6d64382d726571756573740a|responseHex=6d64382d726571756573740a6d64382d7265706c790a`,
all three tids equal to `loopOwnerTid`), which establishes that the harness reaches the assertion
through the loopback/close/rebind detector. The boundary exists at base and the behavior is new
only in path selection/counters.

**Explicit limits.** One connection, one request/response; no deadline expiry (the harness instant is
not advanced); no timing or H1 codec claim; counts assume no other raw leaves on that fresh loop.

**Why.** The normal ordinary single-owner echo route must select the owner-only direct slot table on
its qualified shape, move bytes on the loop owner thread, close once and leave the listener rebindable,
without a new serving entry point or a public API change.

## MD9 — ordinary `serveShared` fallback cross-thread/control, close/stop/no-loss, raw-throw precedence

**Actor.** A standalone compiled LeanIn application serving one connection per fresh arm through
`Runtime.serveShared` inside `Runtime.withCarrierLoop`/`Runtime.runOn`, a deterministic loopback
client, a dedicated non-owner OS thread (arm a), a steward thread using `Sched.Executor.stop` (arm c),
and the fixture's affirmative bind-close-rebind control (arms d1/d2).

**Boundary.** `Runtime.serveShared`, the body `Conn`, raw leaves `Io.recvRaw`/`Io.sendRaw`/
`Io.sendAllRaw`/`Io.recvWithdrawable`/`Io.closeRaw`, `Io.CarrierLoop.directOpCounts`, callback thread
ids, loopback bytes/EOF, `Sched.Executor.stop`, and the route return `Except IO.Error Unit`.

**Given / When / Then (separate caller process and fresh loop per arm).**

- **MD9a cross-thread raw leaf.** The body registers a direct `recvRaw c 1` (bridged through a
  `RawCell`), writes the `md9a-read-ordered` marker and releases a gate to a dedicated non-owner OS
  thread. The client waits for the marker, sends `R`, and reads to EOF; the foreign thread waits for
  the gate and calls `sendRaw c #[md9a-foreign]`. Both callbacks run on the loop-owner tid, the foreign
  caller tid differs from it, the read hex is `R`, the foreign write hex is `md9a-foreign`, `closeRaw`
  returned `true`, and the client receives exactly `md9a-foreign` then EOF. Counters are
  `directHits=1, fallbacks=1`.
- **MD9b control/withdrawable fallback.** The body calls `recvWithdrawable c 1 resume` (fallback),
  invokes the returned withdrawal action before the client sends, then registers a direct
  `recvRaw c 1` after writing the `md9b-read-ordered` marker. The withdrawable resume count is `0`;
  the client sends `C` and receives no bytes then EOF; the direct read returns exactly `C` on the
  loop-owner tid; `closeRaw` returned `true`; counters are `directHits=1, fallbacks=1`.
- **MD9c stop no-loss.** The body registers a direct `recvRaw c 1`, writes `bodyReadArmed`; the steward
  waits for that marker, calls `Executor.stop`, then writes `stopped`. The client waits for `stopped`
  before sending `Q`. The body receives `Q`, replies `Q-md9c-reply` with direct `sendAllRaw`, closes
  and reaches its terminal once. The route returns `.ok ()` after the drain (not early, not hung), the
  client receives exactly the reply then EOF, the steward reports no error, and counters are
  `directHits=2, fallbacks=0`.
- **MD9d1 raw callback throw / close-on-exit precedence.** The body registers a direct
  `recvRaw c 1` whose callback throws `IO.userError "md9d-raw-throw"` before any terminal, then parks
  on an unresolved `RawCell`. The client sends `X` and observes EOF with no bytes; the route returns
  `.error` with `userError` `md9d-raw-throw`; the body never reaches its own terminal marker; counters
  are `directHits=1, fallbacks=0`; after one no-op `runOn` the announced address binds again, and the
  affirmative bind-close-rebind control (`rebindControl=ok`) holds in the same invocation. No second
  terminal or close is reported (the serve text is the first user error, not the settled-twice
  refusal).
- **MD9d2 normal body error control.** A separate arm whose body throws `IO.userError "md9d-body-error"`
  on its first step after recording its entry tid: the route returns `.error` with
  `userError` `md9d-body-error`, the client observes EOF with no bytes, the same-run bind-close-rebind
  control holds, the announced address binds again after one no-op `runOn`, and counters are
  `directHits=0, fallbacks=0`.

**Reachability / Base observation — `red` (base `c4373a601aeeeda8db413209c01520cfdc202e79`).** At
`c4373a6` the ordinary `serveShared` body receives the general `Conn`; `recvRaw`/`sendRaw`/
`recvWithdrawable` never touch the direct table, so `directHits` (and `fallbacks`) deltas are `0`. The
observed run fails at MD9a's own counter `Then`:

```
MD9 Then failed: MD9a directOpCounts delta hits=0 fallbacks=0, expected hits=1 fallbacks=1
```

with the same run's record showing the data/thread/close detector green
(`serve=ok|closeOk=1|readHex=52|writeHex=6d6439612d666f726569676e`, read/write/body tids equal to
`loopOwnerTid`, foreign tid distinct). The base run records the same general-path result
for arms (a)-(c) (data/order/stop hold; their counter assertions fail) and arm (d)'s listener
close/rebind and error return already hold at base as the detector control. A failure in build,
marker wait, watchdog or a failed affirmative control is a setup error (`2`), not a scenario `Then`
failure.

**Explicit limits.** Local loopback only; counts are per fresh loop; the cross-thread callback-on-loop
claim is for this empty-route fallback shape; arm (b) follows the existing withdrawable semantics (late
completion after withdrawal is ignored); arm (d1) leaves the parked `RawCell` unresolved after the
first-wins terminal, deliberately not exercising a second callback; arm (d2) has no raw leaf so its
expected counters are 0/0; no timer, deadline expiry or timing/throughput claim.

**Why.** The ordinary route must keep deterministic general-path fallback for cross-thread and
control/withdrawable raw leaves with unchanged bytes, ordering, callback placement and result
semantics, preserve stop/drain no-loss, and close once with first-wins error precedence when a direct
raw callback throws before any terminal.

## MD7 — documentation and measurement-record pin

**Actor.** A documentation reader or verifier invoking the fixture from the repository root.

**Boundary.** Tracked files `docs/interface.md`, `docs/async-guide.md`,
`docs/design/12-machine-spec.md`, `docs/design/07-compiled-machines.md`,
`docs/design/05-cancellation.md` (the two scoped/no-scope wording corrections only),
`docs/PERFORMANCE.md` (§17, §18, §19, §20, §21 and §22), `tests/machine-direct-connection-contract.md` (the `SOURCE`
mode sentence only), and any optional committed `bench/results` sidecar, read as files. No build,
executable, network service, model or live clock is involved.

**Given / When / Then.** MD7 parses document structure and asserts required statements inside their
anchored paragraphs, sections, tables and code blocks instead of searching concatenated page text:

- The issue #338 re-pin on 2026-12-30 adds the two `io` rows `LeanIn.Runtime.servePinnedListener` and `LeanIn.Net.Unix.servePinnedListener` and moves the awaitability table region extraction to 10 class headings, 701 table rows, 681 parsed `LeanIn.*` rows and sha256 `2754ca43138afae9c2a2b74b1cc068535663e1f64e97c4144dee2ae18b16be4f`, superseding the issue #337 699-row / 679-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` value below as history; the 21 machine-direct rows and 82-row refusal table/hash `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719` are unchanged.
- The issue #337 re-pin on 2026-12-30 pins the awaitability region at 10 class headings, 699 table rows, 679 parsed `LeanIn.*` rows and sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`. `docs/interface.md` keeps its awaitability table region pinned (current extraction 699 table rows, sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`, with the additive `LeanIn.Net.Unix.peerCredentials` `machine-op` and `LeanIn.Net.Unix.pinnedPeerCredentials` `pinned` rows, after the sixteen
  P305 per-worker ownership binding and chosen-worker stream-job rows:
  `LeanIn.Runtime.WorkerBinding.forWorker`, `.current`, `.ownsCurrent`, `.requireCurrent`, `.run`,
  `LeanIn.Runtime.OwnerSession.new`, `.step`, `.stepOnOwner`, `.close`, `.isClosed?`, and
  `LeanIn.Runtime.StreamJobOwner.start`, `.submit`, `.trySubmit`, `.awaitDone`, `.close`, `.cancel`,
  the ten bounded stream-job queue rows `LeanIn.Runtime.StreamJob.push`/`awaitOwner` (`machine-op`) and
  `new`/`attachOwner`/`tryPush`/`takeBatch`/`settle`/`close`/`cancel`/`destroy` (`io`),
  the two P303 owner-lane readiness rows `LeanIn.Runtime.PinnedConn.readEvent` (`machine-op`) and
  `LeanIn.Runtime.PinnedConn.state` (`pinned`), the 11 P304 pinned client streaming rows
  `LeanIn.Runtime.Pinned.liftIO`/`awaitTask`, `LeanIn.Net.Tcp.PinnedClient.openSession`,
  `LeanIn.Net.Tcp.ClientSession.openStream`/`close` and
  `LeanIn.Net.Tcp.StreamHandle.requestBody`/`responseBody`/`pumpRequest`/`finishRequest`/`cancel`/`close`,
  the seven owner-lane arms rows `LeanIn.Runtime.Submitted.start`/`cancel`/`drain`/`cancelAndDrain`/
  `LeanIn.Runtime.selectOwner` `task-op` and `LeanIn.Runtime.Submitted.take?`/`waiterCount` `io`; L293's four rows
  `LeanIn.Runtime.Spawn.spawnOn` `task-op`, `LeanIn.Runtime.serveRehomed` `io`,
  `LeanIn.Runtime.Carriers.homeWakeCounts` `io` and `LeanIn.Runtime.wakeCarrierLoopIfRegistered`
  `plumbing`; and the 25 A294 async/executor primitive rows); 10 class headings, sha256
  `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` after the Submitted cancel/drain lifecycle
  adds the three `LeanIn.Runtime.Submitted.cancel`/`.drain`/`.cancelAndDrain` `task-op` rows and the two Runtime plumbing rows
  `LeanIn.Runtime.inCarrierTeardown` and `LeanIn.Runtime.ownerLanePush`, the issue #317 owner-lane readiness addition adds the two
  `LeanIn.Runtime.PinnedConn.readinessAsync` (`machine-op`) and `LeanIn.Runtime.PinnedConn.observeReadiness` (`pinned`) rows, and the P308 pollable descriptor source slice adds the eleven
  `LeanIn.Runtime.Io.IoSource` awaitability rows (six `machine-op`: `adopt`, `close`, `read`, `register`,
  `waitReady`, `write`; three cps-only: `readWithdrawable`, `waitReadyWithdrawable`, `writeWithdrawable`;
  two `io`: `isClosed`, `rawFd?`) and moves from the withdrawn 670-row / `a8167d5a36a3440927c0cfd948e62e4fac7f901166d5368759c316f7e75b5559` value, the 21 machine-direct rows
  unchanged, re-pinned on 2026-12-22 from the P305 branch 647-row /
  `388d11d3fe6d24bdfc61e2d83ef4cecbfe169b636a81732d56bdc1f5baffc24f` value (withdrawn from its
  631-row / `eb6eb8fe120437935b6d6b64dc95318c10779e666e86a71d14c2bb8e8c8fb8d2` branch history),
  the bounded stream-job queue 654-row / `60379389b77d111a712dfc10395fd5d12b8111202526d5b5d8434cf113f8a69e` value
  (and its 641-row / `47ca2365dd08dfc6cc43bd84681ead89c228648d0cd44a58aedae02dea3f7a94` history),
  the P304 644-row / `9a209d2c718fa733ab86db38f5d241d5c92086580437bdbb9dd43ede9cd44ad0` value,
  the P303 633-row / `09cf6c50a76908b1aaa172f66d824440f3661e6fdd62b8bb33450eab6e28ba7a` value, and
  the earlier 627-row / `896ca1fa4b215c974cd11fbdf3e2795a720e65553b1e1835ee2065e4bc7c80a9` value,
  earlier 623-row /
  `637b6b9b9cb5e7ca9a4808d68982df35e78ae1e15c4fd99648e6929c99dfdb3f`, 602-row /
  `c6cdf4d1e3947a5ec4ddf8b4b068537a231d937a2197072957f14df42d6b48c8` and 598-row /
  `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9` values); the S316 submitted cancel/drain lifecycle re-pin moves from the withdrawn 681-row / `1ec15d56dd178d71d7b9f3f45918928d45f565bfd683c1642c2d447e4fc811b1` value
  to the 686-row / `9b2d26408da8423f65d14146822ffdd7528a8450d574701469f52aa61f780f28` value with the three `LeanIn.Runtime.Submitted.cancel`/`.drain`/`.cancelAndDrain` `task-op` rows
  and the two Runtime plumbing rows `LeanIn.Runtime.inCarrierTeardown` and `LeanIn.Runtime.ownerLanePush`, and the issue #317
  owner-lane readiness addition adds the two `LeanIn.Runtime.PinnedConn.readinessAsync` (`machine-op`) and
  `LeanIn.Runtime.PinnedConn.observeReadiness` (`pinned`) rows, moving to the 688-row /
  `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` value; the issue #311 cooperative blocking cancellation re-pin adds the seven `BlockingToken` `task-op` rows and the two `spawnBlockingEWithToken`/`spawnBlockingWithToken` `machine-op` rows, moving to the 695-row /
  `40f40131229c70dc7c5bd668bb2f26bfe1e71b6a699c36fd375003475de68937` value, the 10 class headings and 21 machine-direct rows unchanged, and its 82-row MT refusal table unchanged (sha256
  `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719`), and has the two F246 `io`
  rows `LeanIn.Runtime.serveSingleOwner` and `LeanIn.Runtime.Io.CarrierLoop.directOpCounts`. The
  caller-owned `serveShared` passage pins automatic direct-view delivery on the qualified
  single-owner shape (`ctx != 0`, not pinned, no owner lane, empty delivery route, accepting loop the
  calling thread's current loop and not stopping), with no separate entry point; the raw leaves
  `recvRaw`/`recvStallRaw`/`sendRaw`/`sendAllRaw` taking the owner-only direct slot table with no
  per-operation ticket/raw-registry/`Task`/`Cancel`/route/`OwnerStop` registration and `recvStallRaw`
  wheel deadlines; internal publication of the serving root's delivery route on the direct view for
  awaited `Conn.*`/`Op.Interface` general fallbacks and owner-lane continuations; unqualified shapes
  delegated unchanged to the general path; the exact `Conn.setDelivery` refusal text unchanged;
  unchanged public signatures and `Conn`/`Op.Interface` contracts; and no timing or throughput
  promise. The direct-serve passage names the `serveSingleOwner` signature and body shape, the
  direct raw leaves `recvRaw`/`recvStallRaw`/`sendRaw`/`sendAllRaw`/`closeRaw`, inline owner-thread
  direct slots, `recvStallRaw` wheel deadlines, unchanged opaque `Conn` and
  `Op.Interface`/`Op.leanIn`, every fallback shape (default context, non-qualifying `serveShared`
  shapes, group/pinned, cross-thread, occupied same-direction slot, withdrawable/timeout/control,
  awaited `Conn.*`, `sleepRaw`/`acceptRaw`, unresolvable wheel deadline), overlapping-write fallback
  and unsupported overlapping reads, the exact `Conn.setDelivery` direct-view refusal text,
  general-path per-connection accounting, no timing/throughput promise, and separate local H1-shaped
  fixture cost (`sc-http-lean` `#141/#142/#143`, `docs/PERFORMANCE.md` §17). The `directOpCounts`
  passage pins `(directHits, fallbacks)` semantics, raw-leaf-only counting, uncounted `closeRaw`,
  and uncounted awaited `Conn.*` general-path calls.
- `docs/async-guide.md` has the `### Serving one caller-owned loop directly` section with ordinary
  `Runtime.serveShared` automatic direct delivery on the qualified single-owner shape and no
  separate entry point, the `Shared.ofEAsync` example, the retained opt-in
  `serveSingleOwner`/`CompletionOf` body shape, `Op.Interface`/`Op.leanIn` code form and no new
  classifier builder, the direct/fallback/route-publication/refusal limits and counter rules, no
  timing/throughput promise, and the separate H1 codec cost with the `docs/PERFORMANCE.md` §18
  measurement reference; its VM runner fast-path passage states the no-scope `runK` fast path (raw
  leaves, no per-leaf mutex gate/withdrawable wrapper, unguarded `ioLeaf`), the retained guarded
  scoped path, pure-body `runAsync` inline normalization including `VM.attempt (pure v)`, the
  private lock-free single-shot cell with `Std.Mutex` absent, inline/cross-carrier once-only resume,
  and unchanged public `RawCell`/`runToCell`/`runAsyncScoped`/scoped semantics.
- `docs/design/12-machine-spec.md` and `docs/design/07-compiled-machines.md` state that ordinary
  `Runtime.serveShared` selects direct delivery automatically on the qualified single-owner shape
  with no separate entry point, alongside the retained opt-in `Runtime.serveSingleOwner` entry and
  its caller-owned-loop `IO` body shape; both state that on an ordinary `Runtime.serveShared` body's
  qualified direct view the serving root's delivery route is published internally on the accepted
  connection before the body runs (the direct view shares the accepted connection's route cell), so
  awaited `Conn.*`/`Op.Interface` general fallbacks and owner-lane continuations on that direct view
  keep the existing routing, while the `Runtime.serveSingleOwner` direct view publishes no route; both
  state the owner-thread direct
  raw leaves, the exact fallback list (default context, non-qualifying `serveShared` shapes,
  group/pinned connections, cross-thread calls, occupied same-direction slots,
  withdrawable/timeout/control forms, awaited `Conn.*` and unswept deadlined reads), unsupported
  overlapping reads, refusal of `Conn.setDelivery` on a direct view, unchanged
  `Conn`/`Op.Interface`/`Op.leanIn` lowering, and that direct single-owner connections and VM
  no-scope/pure-body/lock-free `runAsync` paths add no compiler form, awaitability row, generated
  declaration or rewrite while preserving the guarded scoped path and separate H1 codec cost; both
  carry the `docs/PERFORMANCE.md` §17 and §18 measurement references, and
  `docs/design/07-compiled-machines.md` additionally pins unchanged `closeRaw` and wheel-swept
  `recvStallRaw` deadlines and the general-path per-connection accounting. `docs/design/05-cancellation.md` states the
  scoped (`scope = some`) delivery-vs-cancellation
  guard/scope-wait path and that the no-scope/single-owner path bypasses per-leaf guards while
  retaining the guarded general path, with these two anchored paragraphs and no other line on that
  page carrying `single-owner`/`no-scope` wording.
- `docs/PERFORMANCE.md` keeps §1-§22 headings in order (§15, §16, §17, §18, §19, §20, §21 then §22) and retains
  `## 17. Single-owner machine-direct connections and VM no-scope/`runAsync` cost (measured on
  `ec36dfc`)` with §17.1-§17.5 all pinned byte-for-byte: §17.1 measured date/times, host `guanyin`,
  kernel `6.18.67`, CPU `AMD Ryzen 9 7950X3D 16-Core Processor`, 32 online CPUs, head `ec36dfc` and
  base `86ff04b` commits, isolated base archive, local-loopback echo workloads on the normal wheel
  with a 60,000 ms `recvStallRaw` deadline and no `HarnessClock`, H1 workloads with matching
  deterministic `HarnessClock` (`swept = true`) and a loop-armed timer, 1,000-iteration
  whole-process VM workloads, callgrind exchange protocol, exact primary/repeat load snapshots, no
  cloud worker; §17.2, §17.3 and §17.4 table cells compared by exact identity with the recorded
  echo/H1, VM (`runK`, `runAsync`, `pure-attempt`, `scoped`) and six-cycle paired rows with no
  numeric cell bounded or compared against a timing threshold or ratio; §17.4 paired order/load
  note, `inconclusive; no throughput claim` decision, prior-cycle bug and `measure_paired` reset
  note, keep decision, and all residuals/limits; §17.5 the 11 exact `MEASURE` command lines (primary
  echo/H1/VM/paired and repeat echo/H1). It adds
  `## 18. Ordinary serveShared single-owner direct delivery and pinned-body-await S2 profile (measured on 8b87d04)`
  with §18.1-§18.5: §18.1 provenance (`b79cb0d` isolated base archive outside the repository with
  its archive-creation command, head `8b87d04` measured on that clean commit, head rows labeled
  `--commit 8b87d0446c545754fee124801a657053519d0288`, head commands run from a clean checkout at
  `8b87d04`, `--commit` as an unvalidated metadata label against `--tree`, the post-`8b87d04`
  doc-comment-only change to `Io.directViewPlan` leaving `8b87d04` the measured runtime commit,
  no cloud worker), workloads/method and exact
  load snapshots (echo base `10.58,12.88,12.14` / `11.02,12.93,12.16` and head
  `11.02,12.93,12.16` / `10.62,12.82,12.13`; h1 base `10.25,12.71,12.10` / `10.55,12.73,12.11`
  and head `10.55,12.73,12.11` / `9.94,12.57,12.06`); §18.2 exact callgrind tables
  (`ordinary-echo` base 54,131,056/4,158,154 and head 40,920,003/2,051,235; `ordinary-h1` base
  62,781,067/4,592,526 and head 50,472,238/2,549,998) and key-count tables (222,111/190,000/n-a and
  n/a/n/a/702,004 for echo; 222,111/190,000/n-a and n/a/n/a/702,004 for h1), deltas (echo Ir
  −13,211,053/−24.4% and locks −2,106,919/−50.7%; h1 Ir −12,308,829/−19.6% and locks
  −2,042,528/−44.5%), key-count note and decision; §18.3 the six paired rows exact
  (44,865.18/48,839.57/1.0886, 46,645.27/48,803.82/1.0463, 46,467.11/42,217.96/0.9086,
  47,544.34/46,792.38/0.9842, 46,967.32/47,629.03/1.0141, 47,165.81/48,516.84/1.0286), median
  `~1.021`, range `0.9086–1.0886`, `inconclusive; no throughput claim`, paired load note (started
  and held at `10.19,12.57,12.06` through cycle 5, moving to `9.69,12.43,12.02` at cycle 6), and
  limits/residuals; §18.4 exact perf command block (local scratch perf binary copy from the Nix perf
  7.3.8 wrapper store path and CPU-profile output directories), perf 7.3.8 path/GC rationale,
  `perf_event_paranoid=2`, the literal `SOURCE` materialization and four server executables'
  compile/link commands (`lake build controls`, filtered `controls.rsp`, `lake env lean --stdin -c`,
  `lake env leanc -o` with `@rsp`), source note,
  perf table values/sample counts/event counts/loads (echo base 1,016 (header 1K)/1,017,017,016;
  echo head 953/953,953,953; h1 base 556/556,556,556; h1 head 518/518,518,518) and symbol-change
  note with deltas `ordinary-echo` −63,063,063 ns (−6.2%) and `ordinary-h1` −38,038,038 ns (−6.8%);
  §18.5 pinned-await rounds 100/200 rows (21,724,455/782,440 and 43,431,344/1,574,800), deltas
  (21,706,889/792,360 = 217,068.89 Ir/round, 108,534.44 Ir/await, 7,923.6 lock-sum/round), symbol
  self-Ir table (38,400/13,400/18,400/14,800/14,600, sum 99,600 = 996/round = 498/await ~0.46%),
  non-material disposition (#232 S2 deferred/closed, no second fast path, `Async.lean`/
  `DefuncEcho.lean` unchanged, which records the historical §18.5 measured state; a later internal
  pinned-receive lowering update changes `LeanIn/Async.lean` and is superseded by its own performance
  record without altering the §18.5 numbers), limits, and the 7 exact `MEASURE` command lines with scratch out
  directories outside the repository and head
  `--commit 8b87d0446c545754fee124801a657053519d0288`. It also keeps the exact L256
  `## 19. Lock/executor hot-path owner-direct and fallback fast paths (measured on 14a0ea4)`
  heading after §18 with its seven ordered subsections `### 19.1`–`### 19.7` and their measured
  base `c4373a601aeeeda8db413209c01520cfdc202e79`/final
  `14a0ea4db97f4f99762118013ded8914520e82e8` provenance lines. It also requires the exact C275
  heading `## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)` after
  §19, then the exact §21 heading `## 21. Async and executor primitives: paired measurements
  (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)` after §20, and the exact §22 heading
  `## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on
  02b4c9c against 0ced2e6)` after §21, with 22 numbered headings §1-§22 in numeric order (no
  §21 or §22 subsection pins).
  Existing required doc snippets are left to
  the separate existing checks
  (MA17/MI6/LB8/DM2/PR-g/PR-i/EN1/EN2).

**Reachability / Base observation — `red` (base `c4373a601aeeeda8db413209c01520cfdc202e79`).**
At base `c4373a6` the existing §17 pins hold (the unchanged MD7 run exited `0` with `MD7 Then
holds - ... PERFORMANCE §17 metadata/tables/invocations/decision/limits pinned by text identity`),
while the updated `docs/interface.md` serveShared direct-delivery wording, the updated
`docs/async-guide.md` automatic-selection/route-publication wording, and `docs/PERFORMANCE.md` §18
are absent. With the updated test files copied over the isolated base scratch tree,
the same focused command exited `1` at MD7's own assertion:

```
MD7 Then failed: MD7 Then: interface serveShared direct-delivery passage required statement is absent
  statement: On the qualified single-owner shape — the connection is accepted on a carrier-owned context `ctx != 0`, is not pinned, has no owner lane and an empty delivery route, and the accepting loop is the calling thread's current loop and is not stopping — an ordinary `Runtime.serveShared` body receives a direct-view `Conn` automatically, with no separate entry point
```

The same base tree still matches the §17 heading and exact tables (they are untouched), but has no
`## 18.` heading or §18 subsections, no `## 19.` heading or §19 subsections, no `## 20.`
heading or §20 subsections and no `## 21.` heading or §21 subsections. The boundary exists and the
documentation statements are new.

**Explicit limits.** MD7 is a pure documentation/record identity pin: it builds/runs nothing, asserts
no timing magnitude, percentile, ratio or speedup, and calls no internal Lean entry point. Exact
measured numbers are checked only for identity against the recorded §17 and §18 rows, never as a
threshold; existing doc-snippet checks remain separate.

**Why.** The supported direct/VM shape, the ordinary `serveShared` automatic direct selection, its
fallback and scope limits, and the measured §17/§18 and documented §19/§20/§21/§22 evidence must be documented and pinned so a
reader can verify the claims and the recorded numbers by identity without turning measurements into
timing assertions.

## Measurement mode (`MEASURE`) — non-asserting

`MEASURE` is not a scenario and asserts no timing, throughput or ratio bound. It builds temporary
callers from the same embedded sources and link response and prints one `mdmeasure|...` record per
measured row with fixed field order:

`workload`, `side`, `commit`, `shortCommit`, `date` (UTC), `host`, `kernel`, `cpu`, `cpus`,
`loadBefore`, `loadAfter`, `command`, `conns`/`rounds`/`payload`/`iterations`/`cycles` as applicable,
`out`, `ir`, `locks`, `keyCounts`, `decision`, `limits`.

Options: `--workload echo|h1|ordinary-echo|ordinary-h1|pinned-await|vm|paired|paired-ordinary`,
`--side base|head` (single-side), `--tree <repo-root>`,
`--out <scratch-dir-outside-repo>`, `--commit <sha>` (for paired or paired-ordinary, the base commit
when the base tree archive has no `.git`; the head commit is read from the head tree), `--conns`,
`--rounds`, `--payload`, `--iterations`, `--cycles`, plus `--base-tree <base-tree>` for paired or
paired-ordinary when `--tree` is the head tree. Missing required options, its required tools
(`valgrind`, `callgrind_control`,
`callgrind_annotate`, `python3`, `lake`), a setup timeout, a missing commit, an output directory
inside the repository, or a missing expected record exits `2`.

`SOURCE` is a non-asserting helper: `--workload ordinary-echo|ordinary-h1 --side base|head --out
<path-outside-repo>` writes the same embedded ordinary `MEASURE` caller source to the output path
without building, compiling or running it and exits `0`; missing selector arguments or an output
path inside the repository exits `2`.

- `echo`: base `serveShared` general raw body (`recvStallRaw`/`sendAllRaw`/`closeRaw`) and head
  `serveSingleOwner` direct raw body, same compiled async handler and deterministic client
  (`conns × rounds`, `payload` bytes); callgrind protocol enables instrumentation around the client
  phase, dumps, and annotates `$out/echo-$side.cg.$side`.
- `h1`: same compiled `async def` `Op.Interface` handler (`Op.read`/`Op.sendAll`/`Op.close`) served
  by base `serveShared` and head `serveSingleOwner`. Both arms use the same deterministic
  `HarnessClock` with `swept = true` and a long timer armed on the loop owner thread before serving,
  so both read against the same virtual wheel reading (0) and only the route/data-path differs;
  same callgrind protocol. Local H1-shaped fixture only; H1 codec cost remains in sc-http-lean.
- `ordinary-echo`: base and head both compile the ordinary `Runtime.serveShared` raw echo caller
  (`Shared.ofEAsync` over `recvStallRaw`/`sendAllRaw`/`closeRaw`), so a base v0.25 tree and the head
  tree run the identical ordinary caller; same deterministic client and callgrind protocol.
- `ordinary-h1`: base and head both compile the ordinary `Runtime.serveShared` caller over the
  `async def` `Op.Interface` handler (`Op.read`/`Op.sendAll`/`Op.close`) with the same deterministic
  `HarnessClock` `swept = true` setup on both sides; local H1-shaped fixture only, H1 codec cost
  remains in sc-http-lean.
- `pinned-await`: temporary caller with a compiled pinned-body echo handler over `PinnedConn`
  (`awaitOp` over `recvAsync`/`sendAsync`) served through `Runtime.serveGroupCarriers` on a
  one-worker executor with one carrier; the existing echo client protocol drives it and `keyCounts`
  reports `pinnedAwaitOp`, `commitCallerItem`, `OwnerStop_register`, `OwnerStop_commit`,
  `OwnerStop_identifies`, `recvAsync`, `sendAsyncCore`; runs with different `--rounds` values (for
  example 100 and 200 at payload 16) yield per-await count deltas.
- `vm`: standalone temporary executable with arms `runK` (no-scope pipe-pair `recv`/`send` leaves),
  `runAsync` (per-call leaf machine), `pure-attempt`
  (`VM.runAsync (VM.attempt (pure (1 : Nat)))` in a bounded loop, with the no-cell pure return
  measured post-change as well as base), and `scoped` (`VM.withScope` guarded control). Each arm
  runs under `valgrind --tool=callgrind --callgrind-out-file=$out/vm-$side-$arm.cg <exe> <arm>
  <iterations>` and annotates to `$out/vm-$side-$arm.annotate.txt`; the record carries `ir`, `locks`
  (`pthread_mutex_lock` + `pthread_mutex_unlock` sum, recorded symbol), and `keyCounts` for the
  wrapper/registry/direct/VM symbols present (`n/a` when folded or hidden) plus `arm=<arm>`.
- `paired`: one invocation alternates fresh base/head echo servers with the same compiled client for
  `cycles` (odd `base,head`, even `head,base`). Each cycle's rate state is reset and both per-side
  records are emitted after both sides of that cycle complete, so every record carries that cycle's
  `baseRps`, `headRps`, `ratio` (`headRps / baseRps`), order, host/load/commit/command;
  `decision=inconclusive; no throughput claim` and no ratio/duration bound is asserted. Raw logs go
  only to `--out`.
- `paired-ordinary`: the same alternating base/head paired loop as `paired`, with the ordinary
  `Runtime.serveShared` echo caller compiled for both the base tree and the head tree; records carry
  `workload=paired-ordinary`, `decision=inconclusive; no throughput claim`, and no ratio/duration
  bound is asserted. Raw logs go only to `--out`.

`ir` is read from the annotate `PROGRAM TOTALS` row; `locks` from the mutex rows; `keyCounts` from
function rows matching the named wrapper/registry/direct symbols with `n/a` for absent/folded ones.
The raw annotate file is the source of truth; timing/count fields are diagnostic evidence only.
MD7 pins the documentation and the recorded §17 and §18 measurement identity plus the §19 structure and the
§20/§21/§22 heading/order separately in the pure file-text scenario above; it asserts no measured magnitude or timing bound.

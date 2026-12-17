# Direct machine fast path benchmark contract

The machine-fastpath benchmark scenario is pinned at the external executable and driver
boundaries by this page and its adjacent shell fixture,
`tests/direct-machine-fast-path-contract.sh`. Run from the repository root:

```sh
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM1
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM2
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM3
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM4
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM5
```

The fixture drives only external boundaries: DM1 invokes the built `perfDispatch` executable and
`bench/dispatch.sh`, observing their stdout, stderr and exit status; DM2 reads the benchmark record,
design chapter, `docs/PERFORMANCE.md` section and campaign sidecar as files and builds nothing. No
check calls an internal Lean entry point, reaches a network service or model, or reads a live clock as
evidence. Timing fields are diagnostic record fields only: every assertion binds parsed key/value
structure, exact field order, enum tokens, count identities, percentile ordering
(`p50Ns <= p99Ns <= p999Ns`), exit statuses and stdout/stderr separation. No assertion compares an
elapsed duration, `nsPerOp`, process CPU/wall value or percentile magnitude against a bound, and no
assertion claims a ratio between rows or modes.

Fixture paths: `tests/direct-machine-fast-path-contract.md` (this page) and
`tests/direct-machine-fast-path-contract.sh`. Implementation surfaces under check:
`LeanIn/Exe/PerfDispatch.lean` and `bench/dispatch.sh`.

## Exit status

| Exit | Meaning |
| --- | --- |
| `0` | Every assertion of the selected scenario holds. |
| `1` | The selected scenario's own `Then` assertion fails (record contract, value/knob binding, driver selection order/count, refusal class or verification failure). |
| `2` | Setup failure before or around the assertion: `lake build perfDispatch` failure, missing executable, scratch failure, unknown selector or watchdog timeout. A watchdog bounds a hang only; it is never a pass or an assertion red. |

## DM1 — machine-fastpath grammar, value binding, modes and driver surface

- **Actor:** benchmark operator invoking the built `perfDispatch` executable and `bench/dispatch.sh`
  from the repository root.
- **Boundary:** executable stdout/stderr/exit status and driver stdout/stderr/exit status for
  `machine-fastpath` invocations, plus the driver's strict `BENCH-RECORD` validation through a local
  executable stub passed as `--binary`. No internal Lean entry point is called.
- **Given:** the built `perfDispatch` from the tree under work (built in setup via
  `lake build perfDispatch`) and `bench/dispatch.sh`; a scratch executable shell stub that prints
  `$STUB_RECORD` (exact bytes), exits `${STUB_STATUS:-0}` and optionally appends to a marker file
  when invoked.
- **When:** the operator runs direct `perfDispatch --scenario machine-fastpath --mode
  <async|cps|direct> --operator <spawn|select|channel|timer> --iterations 4 --commit dm1commit` for
  all twelve mode × operator combinations, driver selections over operators, modes and repeats, and
  `--scenario all --iterations 4`; runs refusal invocations for each rejected option, mode, value or
  scenario; and runs the driver with the stub binary against one-at-a-time record mutations.
- **Then:**
  - Every direct row across all 3 modes and 4 operators exits 0, prints exactly one `bench|...` record
    on stdout and nothing on stderr. The record has the 19-token required prefix followed by the
    exact optional chain `operator, completed, samples, p50Ns, p99Ns, p999Ns`; `scenario` is
    `machine-fastpath`, `mode` is the requested `async|cps|direct`, `operator` binds the requested
    token, `completed == iterations`, `samples == iterations`, `p50Ns`, `p99Ns` and `p999Ns` are
    nonnegative decimal and ordered `p50Ns <= p99Ns <= p999Ns`, and `commit` binds `--commit`.
    Values are verified by the scenario's exit 0 (spawn returns `i + 1`, channel round trips return
    `i`, select returns list-order value 1, timer advances the virtual clock by
    `N * 1_000_000` ns with no pending timer).
  - Driver selections emit validated records in documented order:
    `--scenario machine-fastpath --iterations 4` emits four mode `cps` records in canonical operator
    order `spawn`, `select`, `channel`, `timer`; `--mode direct --operator select,timer` emits two
    mode `direct` records in order; `--mode async --operator channel --repeats 2` emits two mode
    `async` records with `repeat=1` then `repeat=2`; `--scenario all --iterations 4` emits 27
    records with `native-sync` at record 23 and the four machine-fastpath cps rows for `spawn`,
    `select`, `channel`, `timer` at records 24–27.
  - Executable refusals each exit 2 with empty stdout and a nonempty stderr diagnostic naming the
    rejected option or pair: unknown `--operator bogus`; missing `--operator` value; `--operator` on
    `dispatch`; `--mode direct` on `native-sync` or `dispatch`; `--mode async` on `dispatch`;
    explicit `--workers` or `--streams` on `machine-fastpath`; unknown `--mode bogus` on
    `machine-fastpath`.
  - Driver refusals each exit 2 with empty stdout and a nonempty stderr diagnostic naming the
    rejected option or mode: unknown `--operator bogus`; `--operator` on `dispatch`; `--mode direct`
    on `native-sync`, `dispatch` or `all`; `--mode async` on `dispatch` or `all`; explicit
    `--workers` or `--streams` on `machine-fastpath`; unknown `--mode bogus` on `machine-fastpath`.
    Driver argument refusal happens before invoking the stub (marker absent).
  - Driver record validation through the stub accepts valid machine-fastpath records for `cps`,
    `direct` and `async` and forwards them byte-exactly; one-at-a-time mutations each exit 1 with
    empty stdout and a stderr diagnostic naming `scenario=machine-fastpath` and the defect: missing
    optional key (24 instead of 25 fields), extra field after the optional chain, swapped optional
    keys, duplicate key, empty value, invalid operator enum, operator knob mismatch, invalid
    machine-fastpath mode enum, mode mismatch, completed mismatch, samples mismatch, non-numeric
    percentile, `p50Ns > p99Ns`, and `p99Ns > p999Ns`. Zero stdout lines, two stdout lines and a
    nonzero stub status each exit 1 with empty stdout and a diagnostic naming the line count or
    executable failure.
- **Why:** pins the observable contract of the machine-fastpath records, direct/cps/async arms,
  driver operator selection and refusal classes before the scenario is advertised as benchmark
  evidence.
- **Limits:** timing values (`wallNs`, `nsPerOp`, `process*Ms`, percentile magnitudes) are recorded
  but never bounded or compared; no speedup or cross-mode ratio is asserted; direct candidate arms
  are checked for values, shape and refusals only; no network or live clock is used as evidence.
- **Focused command:** `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM1`.
- **Fixture paths:** `tests/direct-machine-fast-path-contract.md`,
  `tests/direct-machine-fast-path-contract.sh`; sources `LeanIn/Exe/PerfDispatch.lean`,
  `bench/dispatch.sh`.

## DM2 — documentation and benchmark record pin

- **Actor:** benchmark operator or documentation reader invoking
  `tests/direct-machine-fast-path-contract.sh DM2` from the repository root.
- **Boundary:** the tracked files `bench/results/machine-fastpath-d4669d0.txt`,
  `docs/design/14-direct-machine-fast-path.md`, `docs/PERFORMANCE.md` and
  `bench/results/campaign-d4669d0.md`, read as external files. Nothing is built or executed from the
  runtime, and no internal Lean entry point is called.
- **Given:** the repository tree with the measured raw record, design chapter, PERFORMANCE section
  14.8 and campaign sidecar present.
- **When:** the operator runs
  `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM2`.
- **Then:**
  - `bench/results/machine-fastpath-d4669d0.txt` exists with exactly 60 nonempty lines. Every line is
    a `machine-fastpath` `bench` record with the 19 required fields followed by the exact optional
    chain `operator, completed, samples, p50Ns, p99Ns, p999Ns` (25 tokens total), unique keys, mode
    in `async|cps|direct`, operator in `spawn|select|channel|timer`,
    `commit=d4669d05275809efdb96e38eef7d73c814df4b8f`, `iterations=1000`, `repeat=1`,
    `completed=1000`, `samples=1000`, nonnegative decimal percentiles ordered
    `p50Ns <= p99Ns <= p999Ns`, and each operator × mode pair appears exactly 5 times.
  - `docs/design/14-direct-machine-fast-path.md` exists and contains the anchor phrases and sections
    `Direct-machine fast-path`, `## Candidate direct lowering`, `### Cancellation`,
    `### Loser settlement`, `### Owner lane`, `#185`, `#188`, `GO for a narrowed #185 follow-up`,
    `NO-GO for standalone timer-only lowering` and `spawnAwait`.
  - `docs/PERFORMANCE.md` has a `### 14.8 ` section containing `d4669d0`, the raw link
    `../bench/results/machine-fastpath-d4669d0.txt`, the sidecar link
    `../bench/results/campaign-d4669d0.md`, the design-doc link
    `../design/14-direct-machine-fast-path.md`, the command `--scenario machine-fastpath`, the
    go/no-go decision (`NO-GO`, `#185`, `#188`) and a `Limits` passage.
  - `bench/results/campaign-d4669d0.md` exists and contains the full commit
    `d4669d05275809efdb96e38eef7d73c814df4b8f`, `d4669d0`, the date `2026-12-17`, host `guanyin`,
    `## Commands` with `--scenario machine-fastpath`, coverage `60 records`, `## Limits`,
    `## File index` naming `machine-fastpath-d4669d0.txt` and `campaign-d4669d0.md`.
- **Why:** pins the measured benchmark record, the design/evaluation chapter, the PERFORMANCE section
  and the campaign sidecar together so the documented commit, links, shapes, findings and go/no-go
  decision cannot drift from the raw records.
- **Limits:** DM2 is a documentation and record pin only; it builds nothing, runs no benchmark and
  asserts no timing magnitude, percentile bound, ratio or speedup. It does not call an internal Lean
  entry point, use a network service or read a live clock.
- **Focused command:** `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM2`.
- **Fixture paths:** `tests/direct-machine-fast-path-contract.md`,
  `tests/direct-machine-fast-path-contract.sh`; checked records and pages
  `bench/results/machine-fastpath-d4669d0.txt`,
  `bench/results/campaign-d4669d0.md`, `docs/design/14-direct-machine-fast-path.md`,
  `docs/PERFORMANCE.md`.

## DM3 — ready channel/mutex/semaphore direct lowering with wrapped fallback

- **Actor:** module author elaborating an `async def` probe through `lake env lean`, and an
  operator running the fixture's temporary compiled caller on fresh executors, public gates and
  events, and a `HarnessClock` where a virtual deadline is needed.
- **Boundary:** elaborate-time output of the generated machine declarations (`step` expression
  name/dependency extraction and declaration-name set), a pinned source read of `LeanIn/Async.lean`
  (classifier pattern groups and public declaration set), and public runtime records/exit status of
  the temporary caller. No internal Lean entry point, private queue/waiter/state field, live clock,
  external network or model is read. The same-host loopback peer obtains a public `PinnedConn`
  handler for the pinned-body probes.
- **Given:** probe `async def` machines awaiting `awaitOp push (Channel.send ch v)`,
  `awaitOp push (Channel.recv ch)`, `awaitOp push (Mutex.lock m)` and
  `awaitOp push (Semaphore.acquire s)` in non-pinned and pinned-body (`c : LeanIn.Runtime.PinnedConn`)
  forms, with mutex/semaphore bindings ascribed `: Unit`; Tier-1 `timeoutRaw` body probes over a
  channel op and over a mutex/semaphore op with `Option Unit`/typed-result ascriptions and a
  `HarnessClock`; operand-marked probes; finalizer-bearing machines; fresh channels, mutexes,
  semaphores, public gates/events, fresh single/metered executors, an executor-stop cancellation
  control, and a loopback-served handler for the pinned-body probes.
- **When:** elaborate the probe module and extract each generated `step`'s constants, fallback
  wrapper relation and ready-arm leak count, plus the generated declaration-name sets; run the
  temporary caller across ready send/recv/mutex/semaphore, closed-channel, full/empty/false parked
  fallback, operand-once, timeout ready/deadline, finalizer and CPS parity probes; run the pinned
  ready, parked fallback, and executor-stop probes through the loopback handler.
- **Then:**
  - Each probe's generated `step` contains the direct public ready call
    (`LeanIn.Task.Sync.Channel.trySend`/`tryRecv`, `Mutex.tryLock`, `Semaphore.tryAcquire`) and, in
    the same declaration, the corresponding not-ready wrapper (`Channel.send`/`recv`, `Mutex.lock`,
    `Semaphore.acquire`) passed to `LeanIn.Async.Machine.awaitOp` for non-pinned bodies or through
    `LeanIn.Runtime.PinnedConn.route ... .awaitOp` for pinned bodies; the timeout probe's start
    closure carries the same direct call and wrapper with `deadlineCell` present.
  - The ready arm outside the fallback wrapper carries no `Task.Cancel.new`, op context, stop
    registration, route or await-wrapper constant; pinned ready continuations are emitted inline
    in the current step.
  - The classifier top-level pattern set equals the pinned Runtime 15 unique names / Async 6 names
    with the existing 17 Runtime pattern lines, the pinned `LeanIn/Async.lean` public declaration
    set is unchanged, and each probe's generated declaration-name set is the existing family
    (`entry`, `run`, `runWithAbort`, `step`, `spawn`, `spawnAwait`, `spawnWithAbort`,
    `spawnAwaitWithAbort`, and `finally.run`/`finally.step` where declared); same-run affirmative
    hits and synthetic near-miss rejection keep the detectors live.
  - Ready send records `.sent` with the value delivered in-step; ready recv records
    `.value x`; ready mutex and semaphore record `()` and are observably acquired through public
    `tryLock`/`tryAcquire`; closed send and closed empty recv record `.closed`; the timeout ready
    probes record `some` of the typed outcome (`some:sent` / `some:unit`) with the timer retired
    (`pending=0`), and the deadline-win parked probes record `none` with `pending=0`.
  - Parked full/empty/false fallbacks resume once (continuation count 1, wake delivered through the
    public release/send/recv/unlock operation, no polling) with the expected typed outcome and
    observable acquisition; the same channel/value is used on fallback.
  - Each marked operand (push, channel, mutex, semaphore, value) is evaluated exactly once on the
    ready path and exactly once on the parked fallback path.
  - Pinned ready send/recv/mutex/semaphore continuations run on the owner-lane handler thread, and
    the pinned parked fallback resumes on that owner-lane thread (not the releasing carrier thread)
    with the expected value and outcome.
  - A `finally do` machine runs its finalizer once on ready completion and once on typed failure;
    the parked pinned fallback stopped through `Sched.Executor.stop` runs the finalizer once, calls
    the abort destination once, and enters no typed done/fail handler and no post-await body code.
  - The compiled async channel round-trip and the hand-written CPS/public `Task.Async` reference
    record identical typed outcome sequences and final values.
- **Why:** pins the in-step ready channel/mutex/semaphore lowering, its wrapped fallback and its
  no-new-surface boundary so the compiled lowering, preserved fallback semantics and existing
  declaration/effect groups cannot drift apart.
- **Limits:** no timing magnitude, elapsed duration, live clock, external network/model or private
  state is asserted; the timeout probes pin only the existing Tier-1 channel/sync body path under
  the ready lowering and do not change deadline/executor policy; the loopback peer is a same-host
  public transport used only to obtain a `PinnedConn`; the structural checks read elaboration
  output, not runtime timing.
- **Focused command:** `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM3`.
- **Fixture paths:** `tests/direct-machine-fast-path-contract.md`,
  `tests/direct-machine-fast-path-contract.sh`; checked source `LeanIn/Async.lean`.

## DM4 — ready-first select lowering with wrapped fallback and pinned/owner-lane preservation

- **Actor:** module author elaborating `Runtime.select` probe machines through `lake env lean`, and
  an operator running the fixture's temporary compiled caller on fresh executors, public
  `Task.Join` cells, public `SelectArm` values, public gates and events, a `HarnessClock`, and the
  same-host loopback handler for the pinned bodies.
- **Boundary:** elaborate-time output of the generated machine declarations (each select probe's
  `step` scan/fallback/leak relation, the timeout start closure and the generated declaration-name
  sets), a pinned source read of `LeanIn/Async.lean` (classifier top-level pattern group and public
  declaration-name census only), and public runtime records/exit status of the temporary caller. No
  internal Lean entry point, private queue/waiter/state field, live clock, external network or model
  is read. `Task.Join.value?` and `Task.Join.waiterCount` are the public read-only observables;
  `Task.Join.new`/`resolved`/`resolve`, `Runtime.SelectArm`, `Runtime.select`, `Runtime.selectRaw`,
  `Runtime.HarnessClock`, `Sched.Executor`, `Task.Async.spawn`/`Task.Task.cancel` and the loopback
  `PinnedConn` handler are public APIs.
- **Given:** non-pinned and pinned-body (`c : LeanIn.Runtime.PinnedConn`) `async def` probe machines
  awaiting `LeanIn.Runtime.select arm arms` through both `awaitOp` spellings, with literal cell and
  timer arm lists and parameterized `arm`/`arms` operands, a reversed list, a pending-first cell list,
  a timer-before-ready-cell list, a no-ready pending-cell plus timer probe, a marked-operand probe, a
  `Runtime.selectRaw` preservation probe, a Tier-1 `timeoutRaw` probe over `Runtime.select` with an
  explicit `Option Nat` ascription on the awaited binding, and a pinned-body probe; fresh public
  `Task.Join` cells, public `SelectArm` values, fresh executors with a metered executor and loopback
  handler for the pinned probes, a `HarnessClock` with a far virtual deadline, and public gates/events.
- **When:** elaborate the probe module and extract each select probe's structural record and
  declaration-name set plus the shared classifier and `LeanIn/Async.lean` public declaration sets;
  run the temporary caller across ready list-order and reversed-order resolved cells, timer-before-
  ready-cell, pending-cell-before-ready-cell, parameterized ready arms, no-ready cell fallback with
  unresolved loser and producer retention, no-ready fallback timer cell win and timer fire, public
  `Task.Async.spawn`/`Task.Task.cancel` fallback cancellation, marked operands on ready and fallback
  paths, compiled-vs-reference select parity, timeout-over-select ready and deadline-win probes, and
  pinned ready and fallback probes through the loopback handler.
- **Then:**
  - Each select probe's generated `step` carries exactly one direct `LeanIn.Task.Join.value?`
    readiness scan constant and exactly one `LeanIn.Runtime.select` wrapper constant; the wrapper is
    the op operand of exactly one `LeanIn.Async.Machine.awaitOp` for non-pinned bodies or exactly one
    `LeanIn.Runtime.PinnedConnRoute.awaitOp` whose receiver carries `LeanIn.Runtime.PinnedConn.route`
    for the pinned body, with the fallback count exactly one and never both; the ready branch outside
    the fallback awaitOp subtree carries no `Cancel.new`, `Join.onReady`, `Join.resolve`/
    `resolveFirst?`, `RawCell.new`, `Task.Ctx`, route/stop/op-context helper, await wrapper,
    `timerRaw` or clock schedule/now constant; literal-arm probes match their declared
    `SelectArm.cell`/`SelectArm.timer` constructor counts, and the `selectRaw` probe keeps its
    `Runtime.selectRaw` lowering with no scan and no `Runtime.select` wrapper. The timeout-over-select
    start closure carries one `Join.value?` scan and one fallback `Runtime.select` wrapper through the
    applicable await form, with `deadlineCell` present.
  - The classifier top-level pattern group equals the pinned Runtime fifteen unique names (17 pattern
    lines) and Async six names, the pinned `LeanIn/Async.lean` public declaration set is unchanged, and
    each DM4 probe's generated declaration-name set remains
    `entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step`; same-run
    affirmative hits and synthetic near-miss rejection keep the classifier, declaration and
    declaration-set detectors live.
  - Resolved cells with distinct mappings choose the first arm in list order; reversing the arm list
    chooses the other cell's mapped value. A timer arm before a resolved cell is skipped: the cell's
    mapped value is delivered in-step with `HarnessClock.pending=0`. A pending first cell followed by
    a resolved cell selects the resolved cell. On each of these ready paths every cell's
    `Join.waiterCount` is zero, the pending cell stays pending and later resolvable, every resolved
    cell's value remains readable through `Join.value?`, the continuation runs once on the invoking
    step's thread, and the parameterized ready arms behave the same with a timer arm present.
  - With no ready cell, the generated fallback `Runtime.select` wrapper registers the pending cell
    waiters and settles when one cell resolves: the continuation resumes once with that cell's mapped
    value, all cell waiters return to zero, the losing cells stay pending and later resolve to a
    readable value, and the winning cell retains its value for a later awaiter through public
    `Async.await`. With a timer arm present in the cell-win fallback, the timer is retired
    (`HarnessClock.pending=0`) and a later advance does not rerun the continuation.
  - With no ready cell and a timer arm, advancing the `HarnessClock` fires the timer arm: the
    continuation resumes once with `onFire`'s value, cell waiters are withdrawn (`Join.waiterCount`
    zero), the pending cell remains pending and later resolvable through `Join.value?`/`Async.await`,
    and `HarnessClock.pending=0` after the fire.
  - A public selecting task spawned through `Task.Async.spawn` and parked on its no-ready fallback
    over pending cells and a timer is cancelled through `Task.Task.cancel`: no continuation runs, no
    value is registered, every cell waiter and the timer are withdrawn (`Join.waiterCount` zero,
    `HarnessClock.pending=0`), the cells remain pending and later resolve to their values, and a
    later advance runs no continuation.
  - The pinned-body ready continuation runs on the owner-lane handler thread with the mapped value
    inline, zero cell waiters and no pending timer; the pinned-body fallback parks on the route
    `awaitOp`, and a cell resolution from the releasing carrier resumes it once on the owner-lane
    thread (resume thread id equals handler thread id and differs from the releasing carrier thread
    id), with all waiters and timer withdrawn and the resolved cell's value retained.
  - Timeout-over-select ready path completes `some` of the mapped value in-step with
    `HarnessClock.pending=0`, `Join.waiterCount=0` and the cell value readable. Timeout-over-select
    deadline win over pending cells and a far deadline completes `none` with the machine continuation
    run once (`after=1`), retires the deadline timer (`HarnessClock.pending=0`, `postHc=0`), and keeps
    both body-select cell waiters registered at deadline settlement (`preW1=1`, `preW2=1`, `preP=1`,
    `postW1=1`, `postW2=1`); resolving a pending cell later publishes its value
    (`laterValue1=some:11`) and the machine runs no further continuation (`lateAfter=1`).
  - A compiled async machine awaiting `Runtime.select` over a resolved producer cell, an unresolved
    loser cell and a timer arm and an equivalent hand-written public `Runtime.select` reference
    program on fresh executors record identical mapped values, pending state and loser/producer
    `Join.value?`/`Join.waiterCount` observations.
  - Every marked select operand (push, single arm expression and arm-list expression) produces its
    marker exactly once on the ready path and once on the parked fallback path, with no unexpected
    non-marker stderr output; the fallback resumes through the same bound arm that the scan read.
- **Why:** pins the in-step ready-first select scan, its wrapped fallback and pinned owner-lane
  behavior together with the public select semantics it preserves, and keeps the no-new-surface and
  no-selectRaw-change boundary durable alongside the DM3 channel/sync lowering.
- **Limits:** no timing magnitude, elapsed duration, live clock, external network/model or private
  state is asserted; the timeout-over-select probe pins only the existing Tier-1 select body path
  under the ready lowering and its deadlineCell loser semantics, not deadline policy; `selectRaw`
  lowering is checked only as a preserved control, and standalone timer lowering is unchanged and
  not exercised here (no standalone-timer control claim); the loopback peer is the same-host public
  transport used only to obtain a `PinnedConn`.
- **Focused command:** `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM4`.
- **Fixture paths:** `tests/direct-machine-fast-path-contract.md`,
  `tests/direct-machine-fast-path-contract.sh`; checked source `LeanIn/Async.lean`.

## DM5 — spawn+join collapse with escaping/multi-use/non-adjacent fallback and pinned/owner-lane/abort preservation

- **Actor:** module author elaborating `async def` spawn/join probes through `lake env lean`, and
  an operator running the fixture's temporary compiled caller on fresh executors, public child
  machines, public gates/events, a scripted public `LeanIn.Async.Op.Interface`, public
  `Runtime.Scope`, public `RawCell`/`Task.Item` sinks, and the same-host loopback handler for the
  pinned-body probes.
- **Boundary:** elaborate-time output of the generated machine declarations (each probe's generated
  `step` structural relations, declaration-name set, the classifier and `LeanIn/Async.lean` public
  declaration set, and the separate wrong-ascription elaboration diagnostic), plus public runtime
  records and exit status of the temporary caller, and the generated `#print` structural relations of
  `tests/native-abort-contract.sh` in NA1. No internal Lean entry point, private queue/waiter/state
  field, live clock, external network or model is read.
- **Given:** non-pinned adjacent probe machines over `async def` child machines (`ε = IO.Error`) with
  a single adjacent `let cell := await Child.spawn push …; let r := await RawCell.await cell` (plain,
  cell+join ascribed, discard join, a callback path inlined into its host, a `finally do` main body,
  and runtime try/catch, rethrow, abort and finalizer shapes); pinned-body adjacent machines carrying
  `(c : LeanIn.Runtime.PinnedConn)` with an owner-lane value arm, child typed-failure arm and a
  stopped-owner arm with a gated child on a second one-worker metered executor; non-collapsed
  control probes (escaping handle, two joins, non-adjacent intervening action, unbound/anonymous
  spawn, join-ascription mentioning the cell name, non-spawn passed-`RawCell.await`, and explicit
  `Child.spawnAwait`); fresh public executors, public gates/events, public scripted `Op.Interface`,
  public `Runtime.Scope`, public `Task.Item` push sinks, and one same-host raw loopback peer only to
  obtain a `PinnedConn` handler for the pinned-body probes.
- **When:** elaborate the probe module and extract each probe's generated `step` relations (generated
  `spawnAwaitWithAbort`/`spawnWithAbort` calls, `RawCell.new`/`await`/`resolve` and RawCell state
  fields, `PinnedConn.route`/`commitStart2` receiver-and-start relation, caller `__asyncAbort`
  argument, `Except.ok`/`Except.error` completion mapping, and generated declaration-name sets);
  elaborate a separate wrong-cell-ascription scratch module; run the temporary caller across
  collapsed value/ascribed/discard/callback cases, child typed failure as an `.error` value with
  try/catch and rethrow, child `Op.send` typed failure, child transport abort on ready and parked
  arms, finalizer once on success/child-error/parent-fail/abort, non-adjacent/multi-use/escaping/
  passed-cell/join-ascription-mention paths, compiled-vs-reference value/error parity, and the
  pinned ready value/failure arms and stopped-owner arm through the loopback handler.
- **Then:**
  - Each collapsed non-pinned probe's generated `step` calls `spawnAwaitWithAbort` exactly once with
    the caller's `__asyncAbort` and child done/fail mapped to `.ok`/`.error`, and carries zero
    `spawnWithAbort`, `RawCell.new`, `RawCell.await`, `RawCell.resolve`, `RawCell` state field,
    unscoped abort destination or pinned route/commit.
  - Each pinned collapsed probe's generated `step` carries `PinnedConn.route`, exactly one
    `commitStart2` whose receiver is the route and whose start lambda calls `spawnAwaitWithAbort`
    with the caller's `__asyncAbort`, done/fail mapped to `.ok`/`.error`, and zero
    `spawnWithAbort`/`RawCell.*`/state field/unscoped destination.
  - The escaping-after-join, two-joins, non-adjacent, join-ascription-mention and unbound/anonymous
    controls emit `spawnWithAbort` with zero `spawnAwaitWithAbort`, and the passed-cell control
    emits no spawn; each control's `RawCell.await` count is two for two joins, one for escaping,
    non-adjacent, join-ascription-mention and passed-cell, and zero for unbound. The fixture's
    `rawNew` field is composite: it is the parent step's own `RawCell.new` count plus the
    `RawCell.new` count in the called generated `spawnWithAbort` declaration's definition, so the
    non-collapsed cell-path controls record `rawNew=1` from the callee and the collapsed steps
    record `rawNew=0`; the explicit `spawnAwait` control keeps `spawnAwaitWithAbort` with
    `rawNew=0`, `rawAwait=0`, `rawResolve=0`, no `commitStart2`, and the bare `R`/typed-fail
    completion shape.
  - The classifier group equals the pinned Runtime fifteen unique names (17 pattern lines) and
    Async six names, the `LeanIn/Async.lean` public declaration set is unchanged, and every DM5
    probe's generated declaration-name set stays the existing family
    (`entry`, `run`, `runWithAbort`, `spawn`, `spawnAwait`, `spawnAwaitWithAbort`, `spawnWithAbort`,
    `step`, plus `finally.run`/`finally.step` where declared), with same-run affirmative hits and
    synthetic near-miss rejection. `step._unsafe_rec` is stripped from both the observed and
    expected name sets for base compatibility, so the family check pins neither its presence nor
    its absence.
  - The correct cell+join ascription adjacent probe compiles and collapses; the mismatched
    spawn-cell ascription fails elaboration with a type/rfl mismatch diagnostic, not a missing
    declaration or setup failure.
  - Collapsed value, ascribed and discard pairs run the child once, deliver the child value as
    `Except.ok v` to the join continuation once on the invoking step's thread, run the after-join
    continuation once, and keep no late continuation; the callback host and finalizer-bearing value
    path behave the same. A child typed `IO.Error` arrives as an `Except.error e` value with the
    exact error text: a parent `try`/`catch` records zero handler entries, a separate parent that
    matches `.error` and re-throws catches once with the same error and completes its recovery path,
    and a child `Op.send` `.ok ()` failure also arrives as an `.error` value.
  - A child transport abort through the scripted public `Op.Interface` reaches the collapsed
    parent's inherited abort destination once with the original payload (`abortCount=1`) on both
    the ready and parked driver-released arms, with parent done/fail counts zero, no join
    continuation, and the finalizer run once before abort settlement; no late continuation runs
    after settlement.
  - A `finally do` machine with the collapsed pair records finalizer count `1` at settlement on
    child success, child typed-failure value, parent typed failure thrown after the join, and child
    transport abort; no path runs it twice or after settlement.
  - The non-adjacent probe runs its intervening observable stderr action once, parks/resumes on the
    cell and returns `Except.ok v`; the two-joins probe resolves both joins to `.ok v` with two
    continuations; the escaping probe returns its cell handle and a later public `RawCell.await`
    receives `ok`; the join-ascription-mention probe runs the cell path and returns `.ok v`.
  - On the metered executor's owner lane through the loopback handler, the pinned ready value arm
    runs the join continuation on the owner-lane handler thread (distinct from the completing child
    carrier's thread) with `.ok v`, once, with finalizer count one at settlement; the pinned ready
    child typed-failure arm delivers `.error e` as a value on the owner-lane handler thread once,
    with no parent typed fail/abort and finalizer once at settlement. In the stopped-owner arm the
    parent abort destination runs once on the owner lane, cleanup runs once on the owner lane before
    abort settlement, the handler/route settles once closed, and the late child completion on the
    second executor runs no caller continuation or done/fail code while the late child completion
    marker is observed once.
  - A compiled adjacent collapsed value pair and typed-failing pair and equivalent hand-written
    public `Task.Async` spawn/await programs on fresh executors record identical `Except` outcomes
    (`.ok v` and `.error e`) and typed-catch observations, with no timing assertion.
- **Why:** pins the single-use immediate spawn+join collapse, its `Except` value shape, inherited
  abort destination, pinned `commitStart2` owner-lane settlement and ascription elaboration check,
  together with the non-collapsed fallback shapes and the unchanged public surface.
- **Limits:** no timing magnitude, elapsed duration, live clock, external network/model or private
  state is asserted; the collapse predicate is pinned only through the public source forms stated
  here, explicit `spawnAwait` lowering and the non-adjacent/escaping/multi-use cell paths remain
  unchanged, and no new public declaration, classifier pattern, generated declaration family or
  awaitability row is claimed; the loopback peer is the same-host public transport used only to
  obtain a `PinnedConn`.
- **Focused command:** `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM5`.
- **Fixture paths:** `tests/direct-machine-fast-path-contract.md`,
  `tests/direct-machine-fast-path-contract.sh`; checked source `LeanIn/Async.lean`.

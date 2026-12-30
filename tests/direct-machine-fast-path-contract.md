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
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM6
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

## DM6 — documentation, measurement-record and census pin

- **Actor:** documentation reader or benchmark operator invoking
  `tests/direct-machine-fast-path-contract.sh DM6` from the repository root.
- **Boundary:** tracked repository files read as external files only:
  `docs/design/14-direct-machine-fast-path.md`, `docs/design/12-machine-spec.md`,
  `docs/design/07-compiled-machines.md`, `docs/async-guide.md`, `docs/interface.md`,
  `docs/decisions.md`, `LeanIn/Async.lean` (module docstring text only),
  `tests/machine-await-contract.md`, `tests/machine-inlining-contract.md`,
  `tests/dogfood-census-contract.sh` and `tests/dogfood-census-contract.md`, plus the fixture's own
  temporary copies for detector controls. Nothing is built, linked or executed from the Lean runtime;
  no `lake`, `lean`, `leanc`, live clock, network service or language model is invoked.
- **Given:** the repository tree with the implemented lowering documentation, the M227
  `perfDispatch --scenario machine-fastpath` measurement recorded on commit
  `44d778b720a867b1a10cb6bed5bcd92420621fe7` (`44d778b`), the DM1-DM5 contract pages and the census
  fixture/page totals and provenance.
- **When:** the operator runs `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM6`.
  The fixture first runs synthetic detector self-controls, then parses the named files against the
  required documentation, measurement, implementation-limit, interface, decision-register,
  docstring, contract-note and census-pin assertions.
- **Then:**
  - The synthetic detector controls hold in the same run: a present phrase is detected while an
    absent or mutated phrase is rejected; the median table parser accepts a valid row and rejects a
    mutated value and a wrong `measured on` commit; the five-cycle command-block checker accepts a
    concrete scratch `out=` and rejects `out=...` and an `out=` path under `bench/results/`; the
    machine-direct row parser accepts an existing row and rejects an added `LeanIn.Runtime.select`
    row; the table fingerprint distinguishes an added row; the prose detector flags a workflow term
    while leaving domain terms clean.
  - `docs/design/14-direct-machine-fast-path.md` has `## Implemented lowering (M227)` and
    `## M227 measurement on 44d778b`, states that the lowering adds no new authoring syntax, public
    API/declaration, awaitability table row, effect verb, classifier-recognized top-level name or
    generated declaration name, and records that CPS/reference semantics, the VM interpreter,
    `LeanIn/Runtime/VM.lean`, `LeanIn/Task/Sync.lean` and the native sync core are unchanged while
    the parked native waiter descriptor and standalone timer lowering remain unimplemented and
    deferred. The original candidate evaluation and the historical `d4669d0` record stay present:
    all 12 `d4669d0` table rows bind `d4669d0`, and both
    `bench/results/machine-fastpath-d4669d0.txt` and
    `bench/results/campaign-d4669d0.md` links remain. `## What is contract and what is not`
    states the implemented scope, the deferred parked/timer parts and the measurement limits.
  - The M227 measurement section records the full commit
    `44d778b720a867b1a10cb6bed5bcd92420621fe7` and short `44d778b`, code date `2026-12-17`, local
    host `guanyin`, kernel `6.18.67`, CPU `Ryzen 9 7950X3D`, 32 logical CPUs, `--pin-cpus none`,
    ambient load range `5.04-5.24 / 7.28-7.39 / 6.57-6.59`, `--scenario machine-fastpath`,
    `--iterations 1000`, `--repeats 1`, `--binary .lake/build/bin/perfDispatch` and `--commit`
    bound to the measured commit. It states the 60 raw records come from 5 interleaved cycles with
    alternating mode order (`async cps direct` on odd cycles, `direct cps async` on even cycles).
    The displayed fenced 5-cycle loop command contains
    `M=44d778b720a867b1a10cb6bed5bcd92420621fe7`, a concrete `out=` assignment with no ellipsis
    placeholder and not under `bench/results/`, `for op in spawn select channel timer`, `for cycle
    in 1 2 3 4 5`, both alternating `modes=(async cps direct)` and `modes=(direct cps async)`
    branches, `for mode in "${modes[@]}"`, the dispatch command
    `bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" --iterations
    1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch --commit "$M" >> "$out"`,
    and three matching loop terminators. The section states the raw 60-line stream was produced by
    that loop and is not committed under `bench/results/`, and no `bench/results/*44d778b*` file is
    present.
  - The M227 median-of-5 table carries exactly one row for each of the 12 operator x mode pairs, each
    bound to `44d778b` with exact recorded `nsPerOp / p50 / p99 / p999` values: spawn async
    `2317/1102/1933/8516`, spawn cps `4880/3517/5460/21031`, spawn direct `2265/1142/1934/14808`;
    select async `473/90/160/310`, select cps `2079/942/3457/10580`, select direct `498/50/121/160`;
    channel async `558/101/330/511`, channel cps `1278/221/2495/4539`, channel direct
    `473/70/140/521`; timer async `2437/1833/3176/7304`, timer cps `2775/1944/3357/13867`, timer
    direct `2271/1654/3326/7704`. The assertion is exact row equality, never a range, threshold,
    ratio or magnitude bound.
  - The observations and limits record the same-run async-versus-direct p50 observations (spawn
    `1102` vs `1142`, channel `101` vs `70`, select `90` vs `50`, timer `1833` vs `1654`), with no
    threshold, percentage, ratio, speedup target or fixed-worker claim asserted. They state the
    limits: one local host, one carrier and one commit; ambient load higher than the `d4669d0` run
    (`2.92-3.00 / 3.93-3.98 / 4.62-4.64`) so cross-run comparison is illustrative rather than paired
    over time; parked, cancellation and closed paths and select/cell registration overhead are
    unmeasured; the timer arm uses `HarnessClock`/`runVirtual`; no `perfstat` or callgrind counters
    were collected; the raw stream is not committed; timing figures are records, not thresholds. The
    compiled `async` arm description matches the implemented lowering: spawn collapses to the
    existing `spawnAwait` direct continuation, channel uses the ready `trySend`/`tryRecv` path,
    select uses the ready-first `Task.Join.value?` cell scan, and timer is unchanged.
  - The implemented-lowering section states the ready channel/mutex/semaphore path (recognition via
    existing generic op-operand resolution, operands bound once, public
    `trySend`/`tryRecv`/`tryLock`/`tryAcquire` in-step with `SendResult`/`RecvResult α`/`Unit`
    outcomes, `.full`/`.empty`/`false` fallback to the existing wrapper through `Machine.awaitOp` or
    pinned `PinnedConn.route.awaitOp`, Tier-1 `timeoutRaw` body rule with mutex/semaphore `Unit`),
    the ready-first select scope and limits (push/arm/arms bound once, `.cell` arms scanned in list
    order with `Task.Join.value?`, `.timer` arms skipped, existing `Runtime.select` fallback, ready
    scan registers/withdraws/claims nothing, `selectRaw` unchanged, standalone timer lowering not
    implemented, timer arms not synchronously ready-scanned), the immediate single-use spawn+join
    collapse (predicate and retained-cell fallback shapes including escaping/stored, two joins,
    multi-use, unbound/anonymous, non-adjacent/control-flow-separated and join-ascription-mentioning
    cell; child done/fail `.ok`/`.error` into an `Except ε R` join continuation so child typed
    failure is a value; inherited `__asyncAbort`; dropped spawn-cell ascription still checked via
    `rfl` against `RawCell (Except ε R)`; pinned both-branch `commitStart2`; explicit `spawnAwait`
    unchanged), pinned ready-inline/fallback-route behavior, and no new public surface or generated
    declaration.
  - `docs/design/12-machine-spec.md` states `LeanIn.Runtime.select` is not a top-level
    compiler-recognized form (top-level groups stay 15 `Runtime` / 6 `Async`), its awaited operand
    is recognized in the existing generic op-operand resolution, and describes the ordered `.cell`
    scan with `Task.Join.value?`, timer skip (timer ready only via executor-delivered fire; an
    earlier timer does not beat a ready later cell), no-ready fallback through `Machine.awaitOp` or
    pinned `PinnedConn.route.awaitOp`, ready scan registering/withdrawing/claiming nothing,
    `selectRaw` unchanged and standalone timer lowering not implemented; it states the immediate
    single-use spawn+join collapse predicate, value shape/ascription (`rfl` against
    `RawCell (Except ε R)`, child typed failure `.error` value, inherited `__asyncAbort`), pinned
    `commitStart2`, and retained cell/`spawnWithAbort` shapes (including non-adjacent MA5/MA10); it
    states `selectRaw`, `timerRaw` and `deadlineCell` remain unchanged and the pinned ready/fallback
    rules.
  - `docs/design/07-compiled-machines.md` and `docs/async-guide.md` each state the ready
    channel/mutex/semaphore path with `.full`/`.empty`/`false` wrapper fallback (non-pinned
    `Machine.awaitOp`, pinned `PinnedConn.route.awaitOp`), `Runtime.select` ready-first `.cell`
    scan, timer skip, wrapped fallback, `selectRaw` and standalone timer limits, immediate
    single-use spawn+join collapse with `.ok`/`.error` `Except` value shape, inherited
    `__asyncAbort`, dropped-ascription elaboration check, pinned `commitStart2`, retained cell
    shapes, nothing registered on ready paths, and that these ready paths add no new form,
    awaitability row, effect verb, public helper or classifier-recognized top-level name (existing
    15/6 groups and form/effect table unchanged). The async guide's compiled-form table has exactly
    its existing 17 rows with no `Runtime.select`, channel/sync or collapse row.
    `tests/machine-await-contract.md` states MA5/MA10's non-adjacent spawn+join stays on the
    existing cell+`RawCell.await` path under the immediate-only collapse rule, and
    `tests/machine-inlining-contract.md` keeps its existing MI1-MI6 scenario structure.
  - The issue #338 re-pin on 2026-12-30 adds the two `io` rows `LeanIn.Runtime.servePinnedListener` and `LeanIn.Net.Unix.servePinnedListener` and moves the awaitability region extraction to 10 class headings, 701 table rows, 681 parsed `LeanIn.*` rows and sha256 `2754ca43138afae9c2a2b74b1cc068535663e1f64e97c4144dee2ae18b16be4f`, superseding the issue #337 699-row / 679-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` value below as history; the 21 machine-direct rows and 82-row refusal table/hash `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719` are unchanged.
  - The issue #337 re-pin on 2026-12-30 pins the awaitability region at 10 class headings, 699 table rows, 679 parsed `LeanIn.*` rows and sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`. `docs/interface.md` §4 awaitability table has 10 class headings and 699 table rows (current extraction sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`, with the additive `LeanIn.Net.Unix.peerCredentials` `machine-op` and `LeanIn.Net.Unix.pinnedPeerCredentials` `pinned` rows), including
    the ten bounded stream-job queue rows `LeanIn.Runtime.StreamJob.push`/`awaitOwner` (`machine-op`)
    and `new`/`attachOwner`/`tryPush`/`takeBatch`/`settle`/`close`/`cancel`/`destroy` (`io`),
    the seven owner-lane arms rows `LeanIn.Runtime.Submitted.start`/`cancel`/`drain`/`cancelAndDrain`/
    `LeanIn.Runtime.selectOwner` (`task-op`) and `LeanIn.Runtime.Submitted.take?` and
    `LeanIn.Runtime.Submitted.waiterCount` (`io`), the worker and owner-lane observation `task-op` rows `LeanIn.Task.Async.currentOwnerLane?` and
    `LeanIn.Task.Async.worker?`, the controlled UDP receive `machine-op` rows
    `LeanIn.Net.Udp.Client.recvFromWith?` and `LeanIn.Net.Udp.PinnedClient.recvFromWith?`, the two
    F246 single-owner direct-path `io` rows `LeanIn.Runtime.Io.CarrierLoop.directOpCounts` and
    `LeanIn.Runtime.serveSingleOwner`, the pinned caller-owned serve `io` row
    `LeanIn.Runtime.servePinned`, and the eight pinned-lane placement entry rows
    `LeanIn.Runtime.Pinned.start`, `LeanIn.Runtime.Pinned.startOn`,
    `LeanIn.Runtime.Pinned.startShared`, `LeanIn.Runtime.Pinned.startOnShared`,
    `LeanIn.Runtime.PinnedEntry.await`, `LeanIn.Runtime.PinnedEntry.awaitShared`,
    `LeanIn.Runtime.PinnedEntry.cancel` and `LeanIn.Runtime.PinnedEntry.cancelShared`, and the P303
    owner-lane readiness `machine-op` row `LeanIn.Runtime.PinnedConn.readEvent` and `pinned` row
    `LeanIn.Runtime.PinnedConn.state`, the 11 P304 pinned client streaming rows
    `LeanIn.Runtime.Pinned.liftIO`/`awaitTask`, `LeanIn.Net.Tcp.PinnedClient.openSession`,
    `LeanIn.Net.Tcp.ClientSession.openStream`/`close` and
    `LeanIn.Net.Tcp.StreamHandle.requestBody`/`responseBody`/`pumpRequest`/`finishRequest`/`cancel`/`close`,
    and the 16 P305 per-worker ownership binding and chosen-worker stream-job rows
    `LeanIn.Runtime.WorkerBinding.forWorker`, `.current`, `.ownsCurrent`, `.requireCurrent`, `.run`,
    `LeanIn.Runtime.OwnerSession.new`, `.step`, `.stepOnOwner`, `.close`, `.isClosed?`, and
    `LeanIn.Runtime.StreamJobOwner.start`, `.submit`, `.trySubmit`, `.awaitDone`, `.close`, `.cancel`
    (re-pinned on 2026-12-22 with the CIG4/DM6 extraction
    `awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' docs/interface.md`
    from the withdrawn 598-row / `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9`
    value to the 602-row / `c6cdf4d1e3947a5ec4ddf8b4b068537a231d937a2197072957f14df42d6b48c8` value after
    the L293 chosen-worker placement and rehomed serve addition adds the four rows
    `LeanIn.Runtime.Spawn.spawnOn` (`task-op`), `LeanIn.Runtime.serveRehomed` (`io`),
    `LeanIn.Runtime.Carriers.homeWakeCounts` (`io`) and
    `LeanIn.Runtime.wakeCarrierLoopIfRegistered` (`plumbing`) plus the §4 narrative prose, the release
    A294 async and executor primitives addition separately moves the withdrawn 598-row /
    `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9` value to the 623-row /
    `637b6b9b9cb5e7ca9a4808d68982df35e78ae1e15c4fd99648e6929c99dfdb3f` value with the 25 awaitability
    rows for the AwaitSlot, StreamMailbox, Task.Slot, inline start, blocking continuation and
    pool-submission additions, and the replay merge combines both additions, moving from the
    withdrawn 602-row / `c6cdf4d1e3947a5ec4ddf8b4b068537a231d937a2197072957f14df42d6b48c8` and 623-row /
    `637b6b9b9cb5e7ca9a4808d68982df35e78ae1e15c4fd99648e6929c99dfdb3f` values to the 627-row /
    `896ca1fa4b215c974cd11fbdf3e2795a720e65553b1e1835ee2065e4bc7c80a9` value; the bounded stream-job queue
    addition adds the ten `LeanIn.Runtime.StreamJob.*` rows (`push`/`awaitOwner` `machine-op`;
    `new`/`attachOwner`/`tryPush`/`takeBatch`/`settle`/`close`/`cancel`/`destroy` `io`), moving from the
    withdrawn 631-row / `eb6eb8fe120437935b6d6b64dc95318c10779e666e86a71d14c2bb8e8c8fb8d2` value to the
    641-row / `47ca2365dd08dfc6cc43bd84681ead89c228648d0cd44a58aedae02dea3f7a94` value; the P303
    owner-lane readiness addition moves from that withdrawn 627-row /
    `896ca1fa4b215c974cd11fbdf3e2795a720e65553b1e1835ee2065e4bc7c80a9` value to the 633-row /
    `09cf6c50a76908b1aaa172f66d824440f3661e6fdd62b8bb33450eab6e28ba7a` value, the P304 pinned
    client streaming addition moves from that 633-row /
    `09cf6c50a76908b1aaa172f66d824440f3661e6fdd62b8bb33450eab6e28ba7a` value to the 644-row /
    `9a209d2c718fa733ab86db38f5d241d5c92086580437bdbb9dd43ede9cd44ad0` value, the bounded
    stream-job queue addition moves from the withdrawn 641-row /
    `47ca2365dd08dfc6cc43bd84681ead89c228648d0cd44a58aedae02dea3f7a94` value (and the earlier
    631-row / `eb6eb8fe120437935b6d6b64dc95318c10779e666e86a71d14c2bb8e8c8fb8d2` value) to the
    654-row / `60379389b77d111a712dfc10395fd5d12b8111202526d5b5d8434cf113f8a69e` value, and the
    P305 per-worker ownership binding and chosen-worker stream-job addition moves from the branch
    647-row / `388d11d3fe6d24bdfc61e2d83ef4cecbfe169b636a81732d56bdc1f5baffc24f` value (its own
    branch history withdrew the 631-row / `eb6eb8fe120437935b6d6b64dc95318c10779e666e86a71d14c2bb8e8c8fb8d2`
    value) to the combined 670-row /
    `a8167d5a36a3440927c0cfd948e62e4fac7f901166d5368759c316f7e75b5559` value (10 class headings,
    21 machine-direct rows and 82-row refusal table/hash unchanged), and the P308 pollable
    descriptor source slice adds the eleven `LeanIn.Runtime.Io.IoSource` awaitability rows
    (six `machine-op`: `adopt`, `close`, `read`, `register`, `waitReady`, `write`; three cps-only:
    `readWithdrawable`, `waitReadyWithdrawable`, `writeWithdrawable`; two `io`: `isClosed`, `rawFd?`), moving the
    extraction from the withdrawn 670-row / `a8167d5a36a3440927c0cfd948e62e4fac7f901166d5368759c316f7e75b5559` value to the 681-row /
    `1ec15d56dd178d71d7b9f3f45918928d45f565bfd683c1642c2d447e4fc811b1` value (10 class headings, 21 machine-direct rows and 82-row refusal
    table/hash unchanged); the Submitted cancel/drain lifecycle adds the
    three `LeanIn.Runtime.Submitted.cancel`/`.drain`/`.cancelAndDrain` `task-op` rows and the two Runtime plumbing rows
    `LeanIn.Runtime.inCarrierTeardown` and `LeanIn.Runtime.ownerLanePush`, moving the extraction to the 686-row /
    `9b2d26408da8423f65d14146822ffdd7528a8450d574701469f52aa61f780f28` value, and the issue #317 owner-lane readiness addition adds the two
    `LeanIn.Runtime.PinnedConn.readinessAsync` (`machine-op`) and `LeanIn.Runtime.PinnedConn.observeReadiness` (`pinned`) rows,
    moving from the 686-row / `9b2d26408da8423f65d14146822ffdd7528a8450d574701469f52aa61f780f28` value (and the branch's 683-row /
    `0759e8a7c31ea6237844785002edb855615ea8b62f927bac73e0723c3afd9e16` value) to the 688-row /
    `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` value (10 class headings, 21 machine-direct rows and 82-row refusal table/hash unchanged); the issue #311 re-pin adds the seven `BlockingToken` `task-op` rows and the two `spawnBlockingEWithToken`/`spawnBlockingWithToken` `machine-op` rows, moving from the 688-row / `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` value to the 695-row / `40f40131229c70dc7c5bd668bb2f26bfe1e71b6a699c36fd375003475de68937` value (10 class headings, 21 machine-direct rows and 82-row refusal table/hash unchanged); earlier re-pins remain
    recorded from the withdrawn 591-row /
    `79785ded90413ab9c3d53c7cf83a4f6856e0036cc2c359718ec08d930c6f42e1` value, the prior 582-row /
    `2ee3f4b83cd299f2c42b9dca6c274dbc9242f4690c928d88a41bb0d92fe995d8` value and the earlier
    578-row / `0307109fadceccf4bf7dca218cf841e4c696f2107f0f6b80b552c6501d156ebf`,
    580-row / `51ffd998c7221c760bcf5ebc04aca8963e5b3fd512e68fef59a2b4dc1e7702f4` and
    580-row / `a655a3cd4f5abbbf92310af316b7f8968a4c202d227bb7e1affee3da871d9aaa` pins, the earlier
    576-row / `aaee66cc341f51af79f0510d500423eaf13d35a3ba0d836b3165863d5a52a43d` pin and the
    withdrawn 590-row / `ed918fd3ae5326677437b5c894fc41471888b2fdf8b01994d11b378a33cb830f` pin),
    the machine-awaitable pinned send `machine-op` rows `LeanIn.Runtime.PinnedConn.sendAsync` and
    `LeanIn.Runtime.PinnedConn.sendAllAsync` beside C224's `LeanIn.Runtime.PinnedConn.recvAsync` row
    and the retained classes and rows, including `machine-op`, `machine-direct`, `cps-only` and `io`;
    C225's existing `LeanIn.Task.Async.finallyWith` row note remains (695 rows, 10 headings, the same
    21 machine-direct rows and the 82-row refusal table/hash unchanged); the machine-direct rows are
    exactly the same 21 existing
    rows (`LeanIn.Async.Machine.awaitOp`, `LeanIn.Async.Op.close/read/send/sendAll`,
    `LeanIn.Async.awaitOp`,
    `LeanIn.Runtime.Io.acceptRaw/closeRaw/recvRaw/recvStallRaw/recvTimeoutRaw/sendAllRaw/sendRaw/sleepRaw`,
    `LeanIn.Runtime.RawCell.await/new/resolve`, `LeanIn.Runtime.VM.runAsync`,
    `LeanIn.Runtime.selectRaw`, `LeanIn.Runtime.timeoutRaw`, `LeanIn.Runtime.timerRaw`) with no
    class change for those rows. §9 still lists the existing 82 `MT01`-`MT48` refusal rows whose
    parsed table hashes to
    `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719` with no added or modified
    row. The compiled-machine paragraphs state the ready channel/sync path and fallback, ready-first
    `Runtime.select` cell scan and limits (`selectRaw`, standalone timer), immediate spawn+join
    collapse with value/ascription/pinned rules and retained shapes, no new public
    declaration/classifier name/awaitability row/effect verb, and that the effect-set table and
    classifier groups remain unchanged. The owner-lane arms paragraph states the seven awaitability
    rows (`Submitted.start`/`cancel`/`drain`/`cancelAndDrain`/`selectOwner` `task-op` and
    `Submitted.take?`/`waiterCount` `io`), retained opaque `Submitted` operations
    (`Submitted.start`/`take?`/`waiterCount`), the opt-in `Submitted.cancel`/`drain`/`cancelAndDrain`
    owner-lane lifecycle with typed `OwnerArmRefusal` validation, first-wins/no-loss settlement and
    drain-before-route-return/close cleanup, `SelectArm.submitted`/`deadline`, `selectOwner` typed
    `OwnerArmRefusal` preflight refusals with no shared route fallback, single-owner spent-slot
    handling (plain `select` skips, `selectOwner` refuses `.spentSubmitted`), losing-arm Lean-only
    withdrawal that never cancels an accepted native read or submitted operation, and the no
    lossless-cancelable receive promise, no new compiler/classifier/`Awaitable`/`select!` and no
    C/weak-memory limits.
  - `docs/decisions.md` contains `### D39` recording the narrowed direct fast-path decision:
    ready channel/mutex/semaphore in-step/fallback, ready-first select scan/limits, immediate
    single-use spawn+join collapse value/ascription/pinned/fallback shapes, unchanged surfaces and
    limits (deferred native waiter descriptor, `selectRaw`/standalone timer unchanged), DM1-DM5
    contract evidence, and the M227 measurement provenance/limits including commit
    `44d778b720a867b1a10cb6bed5bcd92420621fe7`, host `guanyin`, 32 logical CPUs, `--pin-cpus none`,
    load range, 60 records over 5 interleaved cycles, `--iterations 1000 --repeats 1`, no
    thresholds/ratios/fixed-worker claim and raw stream not committed under `bench/results/`. The
    D33, D36 and D38 headings and stable pre-existing statement phrases remain present and
    unrenumbered, and the register's last-entry sentence names D43.
  - The census fixture and page agree on the current fixture totals: the script's pinned totals are
    `M1 = 303`, `M2 = 331`, `M3a = 896`, `M3b = 697`, the page's pinned table and sum carry the
    same four values and sum `2227` (262 scope files), the live `## DC1` Then states the same four
    values, and the page retains the old-to-new provenance history for the 2026-12-30 listener-generic
    long-lived pinned serve contract fixtures re-pin
    (`tests/unix-long-lived-serve-contract.lean` and `.sh` each contribute `0/0/0/1`; old totals
    `303/331/896/695` -> `303/331/896/697`, sum `2225` -> `2227`, scope `260 -> 262` files), the
    2026-12-30 Unix peer-credentials contract fixtures re-pin
    (`tests/unix-peer-credentials-contract.lean` contributes `2/2/15/0` and
    `tests/unix-peer-credentials-contract.sh` contributes `0/0/0/0`; old totals `301/329/881/695` ->
    `303/331/896/695`, sum `2206` -> `2225`, scope `258 -> 260` files), the 2026-12-27 merged census
    of the task-lifecycle-counters contract fixtures re-pin
    (`tests/task-lifecycle-counters-contract.lean` contributes `1/0/0/12` and
    `tests/task-lifecycle-counters-contract.sh` contributes `0/0/0/1`), the cross-carrier IoSource
    wake contract fixtures re-pin (`tests/iowake-multicarrier-contract.lean` contributes `1/0/0/12`
    and `tests/iowake-multicarrier-contract.sh` contributes `0/0/4/0`, a combined contribution of
    `1/0/4/12`), the P319 pinned receive fast-path fixture re-pin
    (`tests/pinned-recv-fastpath-contract.lean` contributes `0/0/0/1` and
    `tests/pinned-recv-fastpath-contract.sh` contributes `0/0/0/0`), and the P327 local-propagation
    and context fixtures re-pin (`tests/local-propagation-contract.lean` contributes `2/4/0/8`,
    `tests/local-propagation-contract.sh` contributes `0/1/0/0`, `tests/trace-context-contract.lean`
    and `.sh` contribute `0/0/0/0`, `tests/machine-bracket-contract.sh` contributes `0/1/0/0` and
    `tests/vm-errors-contract.sh` contributes `0/2/0/0`, combined `2/8/0/8`; total contribution
    `4/8/4/34`; old totals `295/321/875/640` -> `299/329/879/674`, sum `2131` -> `2181`, scope
    `250 -> 258` files; withdrawn branch figures `296/321/875/653` sum `2145`, 252 files;
    `296/321/879/652` sum `2148`, 252 files; `295/321/875/641` sum `2132`, 248 files; and
    `297/329/875/648` sum `2149`, 254 files are superseded; prior P323 note records `248`) and for
    the 2026-12-23 P323
    filesystem-namespace contract fixtures re-pin (`tests/filesystem-namespace-contract.lean`
    contributes `4/5/1/19` and `tests/filesystem-namespace-contract.sh` contributes `0/0/0/0`;
    pre-P323 totals `291/316/874/621` -> `295/321/875/640`, sum `2102` -> `2131`,
    scope `246 -> 248` files) and for the 2026-12-23 P322
    filesystem-file contract fixtures re-pin (`tests/filesystem-file-contract.lean` contributes
    `4/4/1/22` and `tests/filesystem-file-contract.sh` contributes `0/0/0/0`; pre-P322 totals
    `287/312/873/599` -> `291/316/874/621`, sum `2071` -> `2102`, scope `244 -> 246` files) and
    for the 2026-12-23 merge of
    P302 bounded client-Pinned fast-path contract fixtures with the 0.32.0 S316/M298/#317 collector
    (`tests/pinned-client-fastpath-contract.lean` contributes `1/1/1/8` and
    `tests/pinned-client-fastpath-contract.sh` contributes `0/0/1/0`; pre-P302 totals
    `282/310/851/582` -> `283/311/853/590`, sum `2025` -> `2037`, scope `238 -> 240` files), the
    2026-12-22 S316 submitted cancel/drain lifecycle and M298 owner-wake fixture re-pin
    (`tests/submitted-cancel-contract.lean` contributes `10/6/12/21` adding M1 +10, M2 +6, M3a +12,
    M3b +21; `tests/submitted-cancel-contract.sh` contributes `0/0/0/0`; totals
    `260/292/809/547` -> `270/302/821/568`, sum `1908 -> 1961`, scope `234 -> 236` files),
    and the 2026-12-22 issue #317 owner-lane readiness contract fixture re-pin
    (`tests/owner-lane-readiness-contract.lean` contributes `12/8/30/14` adding M1 +12, M2 +8,
    M3a +30, M3b +14; `tests/owner-lane-readiness-contract.sh` contributes `0/0/0/0`;
    combined totals `270/302/821/568` -> `282/310/851/582`, sum `1961 -> 2025`,
    scope `236 -> 238` files), and from the prior
    P308 pollable descriptor source contract fixture re-pin
    (`tests/pollable-fd-contract.lean` contributes `2/1/9/0` adding M1 +2, M2 +1, M3a +9, M3b +0;
    `tests/pollable-fd-contract.sh` contributes `0/0/0/0`; totals
    `258/291/800/547` -> `260/292/809/547`, sum `1896` -> `1908`, scope `232 -> 234` files, 234 scope files)
    and for the 2026-12-22 combined release/0.30.0 (P303/P304/N298) and P305 re-pin and the
    retained P305, P304, N298 and P303
    branch re-pins (`tests/proxy-owner-readiness-contract.lean` contributes `8/6/24/11` adding
    M1 +8, M2 +6, M3a +24 and M3b +11; `tests/proxy-owner-readiness-contract.sh` contributes
    `0/0/0/0`; `tests/pinned-client-streaming-contract.lean` contributes `1/1/0/1` and
    `tests/pinned-client-streaming-contract.sh` contributes `0/0/0/0`;
    `tests/stream-job-ownership-contract.lean` contributes `1/8/0/23` and
    `tests/stream-job-ownership-contract.sh` contributes `0/0/0/0`;
    `tests/stream-job-queue-contract.lean` contributes `2/34/5/3` and
    `tests/stream-job-queue-contract.sh` contributes `0/0/0/0`; totals
    `246/242/771/509` -> `254/248/795/520` -> `255/249/795/521` -> `256/257/795/544` ->
    `258/291/800/547`, sum `1768` -> `1817` -> `1820` -> `1852` -> `1896`,
    scope `224 -> 226 -> 228 -> 230 -> 232` files;
    old -> new M1 `246 -> 254 -> 255 -> 256 -> 258`, M2 `242 -> 248 -> 249 -> 257 -> 291`,
    M3a `771 -> 795 -> 800`, M3b `509 -> 520 -> 521 -> 544 -> 547`), the 2026-12-21 replay merge
    combined census re-pin (the release combined `245/242/771/483` at 216 scope files plus L293's
    two new fixtures `tests/chosen-worker-placement-contract.sh` contributing `1/0/0/25` adding
    M1 +1 and M3b +25 and `tests/rehomed-serve-contract.sh` contributing `0/0/0/1` adding M3b +1;
    totals `245/242/771/483` -> `246/242/771/509`, sum `1741` -> `1768`, scope 216 -> 218 files,
    with the withdrawn values retained; the release combined re-pin itself combined O290's
    owner-origin fixture `tests/owner-origin-commit-contract.sh` adding M1 +9, M3a +7 and M3b +4
    over A294's `236/242/764/479`, totals `236/242/764/479` -> `245/242/771/483`, sum
    `1721` -> `1741`, scope 215 -> 216 files), the 2026-12-21 A294 async/executor primitives re-pin
    (the four new Lean contract fixtures `tests/await-slot-contract.lean` `9/3/9/11`,
    `tests/direct-blocking-contract.lean` `2/1/8/3`, `tests/inline-start-contract.lean` `8/2/6/9`
    and `tests/stream-mailbox-contract.lean` `2/8/10/3` add M1 +21, M2 +14, M3a +33 and M3b +26;
    six new shell fixtures add `0/0/0/0` and bring the scope to 215 files; totals
    `215/228/731/453` -> `236/242/764/479`, sum `1627` -> `1721`, with the withdrawn values
    retained), the 2026-12-21 L293 chosen-worker placement and rehomed serve fixture re-pin (new
    `tests/chosen-worker-placement-contract.sh` contributes `1/0/0/25` adding M1 +1 and M3b +25;
    new `tests/rehomed-serve-contract.sh` contributes `0/0/0/1` adding M3b +1; the two new scope
    files move the scope from 205 to 207 files; totals `215/228/731/453` -> `216/228/731/479`,
    sum `1627` -> `1654`), the 2026-12-20 owner-lane
    wait-any-of arms fixture re-pin (`tests/owner-lane-arms-contract.lean` contributes `4/4/20/20`
    adding M1 +4, M2 +4, M3a +20 and M3b +20; new `tests/owner-lane-arms-contract.sh` `0/0/0/0`
    adds the 201st scope file; other changed scope fixtures add no marker lines; totals
    `209/222/675/429` -> `215/228/731/453`, sum `1535` -> `1627`), the 2026-12-19 E276
    shared-push wake elision merged collector re-pin (`tests/stop-drain-contract.sh` moved
    `3/7/0/10` -> `4/9/3/11` adding M1 +1, M2 +2, M3a +3, M3b +1; new
    `tests/sync-core-channel-trace-contract.sh` `0/7/0/0` adding M2 +7 and the 194th scope file;
    `LeanIn/Test/Control.lean` adds M3b +2 from the typed `Task.Async` `sigAsync` and `program`
    declarations; other changed E276 scope files `LeanIn/Exe/Controls.lean` and
    `tests/lock-executor-hotpath-contract.sh` add no marker lines; totals
    `208/190/672/423` -> `209/199/675/426`, sum `1493` -> `1509`), the
    `tests/direct-machine-fast-path-contract.sh` (`0/0/0/0` -> `1/0/0/0` -> `2/0/0/4` -> `5/0/2/8`),
    the 2026-12-18 U238 controlled UDP receive re-pin (`tests/udp-contract.sh`
    `3/2/7/0` -> `8/6/34/0`; totals `196/172/643/371` -> `201/176/670/371`, sum `1382` -> `1418`),
    the pinned-lane placement entry re-pin (new `tests/pinned-placement-entry-contract.sh`
    `3/2/2/18`; totals `204/188/670/384` -> `207/190/672/402`, sum `1446` -> `1471`), and the
    2026-12-18 D254 MD8/MD9 re-pin (`tests/machine-direct-connection-contract.sh` moved
    `0/0/0/0` -> `0/0/0/8` with eight typed `LeanIn.Task.Async Unit` `runOn` annotations in the
    embedded MD8/MD9 Lean fixtures; totals `207/190/672/402` -> `207/190/672/410`, sum
    `1471` -> `1479`), and the 2026-12-19 pinned caller-owned serve fixture re-pin (new
    `tests/pinned-caller-owned-serve-contract.sh` `1/0/0/4`; totals `207/190/672/410` ->
    `208/190/672/423`, sum `1479` -> `1493`, with the 9-line M3b base delta at `cd70e64` recorded as
    a withdrawn base discrepancy), with the historical values retained and the detector, affirmative
    needles, ported files and migrated-surface arms unchanged. The `LeanIn/Async.lean` module docstring
    states the ready channel/sync/select lowering and limits, the Tier-1 timeout rule and the
    spawn+join collapse value/ascription/pinned rules. The implemented/measurement prose in design
    chapter 14, the design chapter 12 additions, the design chapter 07, async-guide and interface
    additions, D39 and the module docstring contain none of the excluded vocabulary, while unchanged
    pre-existing domain uses of words outside those regions are untouched.
- **Why:** pins the implemented direct-fast-path documentation, the M227 measurement record and its
  limits, the unchanged public interface/refusal tables, the D39 decision register entry and the
  census totals together so the documented lowering, measurement values and public promises cannot
  drift apart.
- **Limits:** pure text and file reads plus temporary synthetic detector controls; no build, Lean
  execution, live clock, network, language model or private state is used. The 12 timing rows are
  compared only for exact equality to the recorded table, never bounded or compared across runs;
  no speedup, ratio or fixed-worker claim is asserted, and the raw M227 stream is not expected under
  `bench/results/`.
- **Focused command:** `nix develop -c bash tests/direct-machine-fast-path-contract.sh DM6`.
- **Fixture paths:** `tests/direct-machine-fast-path-contract.md`,
  `tests/direct-machine-fast-path-contract.sh`; checked pages and fixtures
  `docs/design/14-direct-machine-fast-path.md`, `docs/design/12-machine-spec.md`,
  `docs/design/07-compiled-machines.md`, `docs/async-guide.md`, `docs/interface.md`,
  `docs/decisions.md`, `LeanIn/Async.lean` (module docstring), `tests/machine-await-contract.md`,
  `tests/machine-inlining-contract.md`, `tests/dogfood-census-contract.sh`,
  `tests/dogfood-census-contract.md`.

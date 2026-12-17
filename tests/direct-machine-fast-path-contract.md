# Direct machine fast path benchmark contract

The machine-fastpath benchmark scenario is pinned at the external executable and driver
boundaries by this page and its adjacent shell fixture,
`tests/direct-machine-fast-path-contract.sh`. Run from the repository root:

```sh
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM1
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM2
nix develop -c bash tests/direct-machine-fast-path-contract.sh DM3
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

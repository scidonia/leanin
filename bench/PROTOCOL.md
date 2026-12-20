# BENCH-RECORD — the runtime benchmark record protocol

`bench/PROTOCOL.md` defines the `BENCH-RECORD` interface produced by
`LeanIn/Exe/PerfBench.lean` (`lake exe perfBench` / `perfBench`),
`LeanIn/Exe/PerfDispatch.lean` (`lake exe perfDispatch` / `perfDispatch`) and
`LeanIn/Exe/PerfWorkloads.lean` (`lake exe perfWorkloads` / `perfWorkloads`), with drivers
`bench/runtime.sh`, `bench/dispatch.sh` and `bench/workloads.sh`; it also defines the record line
grammars of the echo calibration and matched-worker peer executor suite in `bench/run.sh`. The
baseline campaign consumes records from these producers. Benchmarks are instruments: records are
printed, compared, and reported with their host and commit, not asserted as test outcomes.

All `perfBench` scenario implementations live in the public runtime API. The timed scenario loops
use no network and no live timer wait; `timer` shapes advance a `Runtime.HarnessClock` only.
`perfDispatch` uses the public runtime API except its documented local outcome-cell baseline, which
is an explicit measured instrument cell and not a runtime primitive. The dependent-shaped workload
and echo instruments have the transport shapes documented below. Scenario synchronization uses event
gates, except that `owner-lane` setup polls with a bounded `IO.sleep 1` until the carrier records its
owner thread id. The executables do not pin themselves: CPU pinning is a driver responsibility.

## Record grammar

A successful invocation prints exactly one line to stdout:

```
bench|protocol=1|repeat=<R>|scenario=<name>|mode=<mode>|iterations=<N>|wallNs=<N>|nsPerOp=<N>|processWallMs=<N>|processCpuUserMs=<N>|processCpuSysMs=<N>|processCpuMs=<N>|cores=<N>|pinning=<list>|commit=<sha>|kernel=<release>|cpuPlatform=<model>|loadBefore=<1/5/15>|loadAfter=<1/5/15>
```

- Prefix: the first `|`-separated token is the literal `bench`.
- Every subsequent token is `key=value`; keys are unique.
- Required fields appear in the exact order shown above. Optional scenario-specific fields follow
  `loadAfter` in the exact documented order for the producing executable and scenario, and use unique
  keys; they never replace or reorder the required fields.
- Values contain no `|` and no newline. Host-derived strings (`commit`, `kernel`, `cpuPlatform`,
  `pinning`, and load components) are sanitized by replacing `|` with `/` and CR/LF with a space.
  Numeric fields are written in decimal without padding.
- The record is written with a terminating newline before exit; nothing else goes to stdout on a
  successful run.

Required fields, in order:

| field | meaning and source | format |
| --- | --- | --- |
| `protocol` | BENCH-RECORD protocol version | `1` |
| `repeat` | 1-based repeat label supplied by `--repeat R` (default 1); the executable runs the scenario once and stamps the label | integer ≥ 1 |
| `scenario` | selected scenario name | lowercase identifier from the scenario table |
| `mode` | selected mode label | `async`, `cps`, `vm`, or `direct` (`direct` only for `machine-fastpath`) |
| `iterations` | selected operation/cycle count N (`--iterations N`, default 1000) | integer ≥ 1 |
| `wallNs` | measured scenario-loop span from `IO.monoNanosNow`, in nanoseconds; setup lies outside the span | integer ≥ 0 |
| `nsPerOp` | floor division `wallNs / iterations` | integer ≥ 0 |
| `processWallMs` | whole-invocation wall time in milliseconds, floor of the monotonic span from the start of the executable's `main` to just before printing the record | integer ≥ 0 |
| `processCpuUserMs` | process user CPU time in milliseconds, from `/proc/self/stat` field 14 (utime) delta from the start of the scenario setup (after argument parsing, before host metadata reads) to just before printing, multiplied by 10 (Linux `USER_HZ=100` assumption; 10 ms tick granularity) | integer ≥ 0 |
| `processCpuSysMs` | process system CPU time in milliseconds, from `/proc/self/stat` field 15 (stime) delta, same method and assumption | integer ≥ 0 |
| `processCpuMs` | `processCpuUserMs + processCpuSysMs` | integer ≥ 0 |
| `cores` | host online logical CPU count: range-sum of `/sys/devices/system/cpu/online` when readable and parseable, otherwise count of `processor` lines in `/proc/cpuinfo`; zero is a setup error | integer ≥ 1 |
| `pinning` | actual `Cpus_allowed_list` value of this process read from `/proc/self/status` with the host metadata before the scenario invocation (not the requested pin) | Linux CPU list, e.g. `0`, `0-31`, `0,2` |
| `commit` | `--commit <sha>` value if passed, else trimmed stdout of `git rev-parse HEAD`, else `unknown` | sanitized string |
| `kernel` | trimmed `/proc/sys/kernel/osrelease`, else `uname -r`, sanitized | sanitized string |
| `cpuPlatform` | value after the colon on the first `model name` line of `/proc/cpuinfo`, trimmed and sanitized; `unknown` when no `model name` line is present or its value is empty (a missing or unreadable `/proc/cpuinfo` is a setup error, exit 2) | sanitized string |
| `loadBefore` | host load immediately before the scenario invocation, from the first three whitespace-separated fields of `/proc/loadavg` joined by `/` (`1min/5min/15min`) | e.g. `0.12/0.08/0.05` |
| `loadAfter` | same format from `/proc/loadavg` immediately after the scenario invocation returns | e.g. `0.12/0.08/0.05` |

Process CPU method and assumptions: `/proc/self/stat` is parsed after the parenthesised comm field, so
the parenthesised comm may contain spaces or parentheses. The process-wide `utime` (field 14) and
`stime` (field 15) tick counters are read once at the start of scenario setup (after argument parsing,
before host metadata reads) and once after the scenario returns and `loadAfter` is read, just before
printing; the delta in ticks is multiplied by 10 to give milliseconds under Linux `USER_HZ=100`. The
record has a 10 ms granularity in these CPU fields. A missing or unparseable required `/proc` file, a
backwards tick counter, or an unreadable host metadata source exits 2 with a setup diagnostic and
prints no record.

Host load format is exact: `loadBefore=<one-minute>/<five-minute>/<fifteen-minute>` from
`/proc/loadavg`, read immediately before and immediately after the scenario invocation. For scenarios
whose timed span lies inside the computation, these bracket the invocation containing that span.

Measurement limits: records are printed, not asserted. A single reading is one sample, not a ratio or a
claim about the runtime. No cross-invocation ratio is implied; paired comparisons must be interleaved
in one invocation or interpreted with the recorded host load and pinning beside them. `processWallMs`
spans process start, argument parsing, metadata reads, the scenario and `loadAfter`; the CPU fields
span the host metadata reads, the scenario and `loadAfter` (excluding argument parsing before the
initial `/proc/self/stat` read); `wallNs` covers only the documented scenario loop. Results belong to
the commit, kernel, CPU platform, cores, pinning and load recorded on the same line.

## Scenarios

Canonical scenario order is the order printed by the executable's `--list-scenarios`:

| scenario | modes | shape | iterations N means |
| --- | --- | --- | --- |
| `calibration` | `async`, `cps`, `vm` | Host/instrument control: `IO.asTask` of a no-op and `IO.wait`, stock Lean task spawn+join. Not a runtime target; the mode field is only a label. | N stock spawn+join pairs |
| `spawn-join` | `async`, `cps` | Task spawn and join. `async`: compiled `async def` child machines started with the generated `.spawn`/`RawCell` join (using the executor's shared push). `cps`: hand-written `Task.Async.spawn`/`Task.Async.await` in an `EAsync` loop. | N spawn+join cycles |
| `cross-worker-wake` | `async`, `cps` | Cross-carrier wake delivery: a waiter computation on worker 0's pinned lane parks on a `Task.Join`; a waker computation on worker 1's pinned lane resolves it through worker 1's local route. `async` receiver is a compiled `async def` machine awaiting the handle through `LeanIn.Async.awaitOp`; `cps` receiver is a hand-written `Task.Async.await`. Both carriers are real (`Runtime.startCarriers`); the cycle includes the pinned-lane placement, park fence, worker-1 resolution and completion observation. | N cross-worker wake deliveries |
| `channel` | `async`, `cps` | Bounded `Task.Sync.Channel` capacity-one send/receive round trips, checking the sent result and the received value. `async` uses a compiled `async def` machine through `LeanIn.Async.awaitOp` on `Channel.send`/`Channel.recv`; `cps` uses hand-written `Task.Async` channel steps in an `EAsync` loop. | N send/receive round trips |
| `mailbox` | `cps` | `Runtime.ParkedLane.Home` capacity-one request/offer cycles on a lane attached from a public runtime step context: the step returns `Step.continue (a+1)`, each `Home.offer` ticket is awaited and its value checked; the home is closed and the attached lane must exit `.closed`. | N offer/ticket cycles |
| `mutex` | `async`, `cps` | Uncontended `Task.Sync.Mutex` lock/unlock pairs. `async` uses a compiled `async def` machine; `cps` uses hand-written `Task.Async`/`EAsync` steps. | N lock/unlock pairs |
| `semaphore` | `async`, `cps` | Uncontended `Task.Sync.Semaphore` (one permit) acquire/release pairs; compiled machine in `async`, hand-written `EAsync` in `cps`. | N acquire/release pairs |
| `timer` | `async`, `cps`, `vm` | Sequential virtual timer waits on `Runtime.HarnessClock`, driven by `Runtime.runVirtual` with the harness clock composed with the executor wake (`HarnessClock.clockWithWake`). No live sleep: each wait is 1 virtual millisecond, and the record fails if the virtual clock did not advance exactly `N` milliseconds. `async`: compiled `await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)`. `cps`: `Runtime.Time.sleep clock 1`. `vm`: a `Runtime.VM` machine running `Runtime.VM.sleep clock 1`, bridged into a `Task.Async` step with `VM.runToCell` + `RawCell.await`. | N sequential 1 ms virtual timer waits |
| `pinned-lane` | `async`, `cps`, `vm` | Public `Sched.Executor` pinned-lane primitive: `pushPinnedRaw 0` followed by `takePinned 0`, checking the taken value matches. Mode-independent runtime primitive; the mode field labels the invocation. | N push/take deliveries |
| `owner-lane` | `cps` | Channel-owner-lane wake deliveries: a waiter on worker 0's pinned lane parks in `Task.Sync.Channel.recv` under a runtime step context (which records its owner); a waker on worker 1's pinned lane performs `Channel.send`; the retry is committed to the recorded owner's lane and the executable fails if the retry's thread id is not worker 0's owner thread id. | N owner-lane wake deliveries |
| `cancellation-cleanup` | `async`, `cps`, `vm` | N cancellations with exactly-once cleanup observed. `async`: compiled `async def` driver spawns a `Task.Async.finally`-wrapped child through `LeanIn.Async.awaitOp`, waits for its start signal, cancels with `Task.Task.cancel`, awaits the cancelled value, and requires the finalizer counter to be exactly 1. `cps`: the same child/finalizer shape hand-written in `EAsync`. `vm`: `Runtime.Scope` + `Runtime.Scope.onExit` + `VM.runAsyncScoped`/`VM.requestScope` holding a `VM.sleep` on a `HarnessClock`; the scope is cancelled before the 60 s virtual deadline, the outcome must be `.aborted`, the cleanup count must be 1 and remain 1 after a second `cancelNow`/`exit`, and no virtual timer may remain pending. | N cancel-and-cleanup cycles |
| `carrier-scaling` | `cps` | N cross-carrier `Task.Join` wake deliveries distributed across `--carriers` executors and `--waiters` waiters, verifying each delivery value. | N cross-carrier deliveries |
| `worker0-contention` | `cps` | N cross-worker `Task.Join` wake deliveries on two carriers with an optional CPU-spin saturator arm enqueued on worker 0's pinned lane that runs during the measured wake pass (`--saturator 1`, `--saturator-spins N`); every delivery value is verified and a mismatch exits 1. | N cross-worker deliveries |
| `wake-same-carrier` | `cps` | N same-carrier `Task.Sync.Channel` wake deliveries with `--stage` decomposition (`full`, `park`, `placement`, `wake`). | N wake operations |
| `wake-cross-worker` | `cps` | N worker-0 parked `Task.Join` wakes from worker 1 with `--stage` decomposition. | N wake operations |
| `wake-owner-lane` | `cps` | N owner-lane `Task.Sync.Channel.recv` wake deliveries with `--stage` decomposition. | N wake operations |
| `wake-timer` | `cps` | N virtual `Runtime.HarnessClock` timer wakes with `--stage` decomposition; no live wait, and the run verifies virtual-clock progress and that no timer remains pending. | N virtual timer wakes |

Measurement boundaries: for the single-computation scenarios (`spawn-join`, `channel`, `mutex`,
`semaphore`, timer and `cancellation-cleanup` in their supported modes), executor/clock/channel setup is
outside the span and `IO.monoNanosNow` is read inside the computation immediately around the N-iteration
loop. `calibration` and `pinned-lane` time their direct IO loop. `cross-worker-wake`, `mailbox` and
`owner-lane` create executors, carriers, channels and gates outside the span and time the per-iteration
orchestration loop, which includes placement, synchronization and wake delivery. `timer` also advances
the virtual clock; no host time passes for the sleeps. Every scenario verifies its own observable
result (value, sent/received outcome, cleanup count, cancellation outcome, pinning of the retry on the
owner) and exits nonzero if it differs. The new `carrier-scaling`, `worker0-contention` and `wake-*`
scenarios create executors, carriers and gates outside the span and time the per-operation loop;
`wake-timer` advances only a virtual `Runtime.HarnessClock`. Every scenario collects one nanosecond
sample per operation and reports nearest-rank `p50Ns`, `p99Ns` and `p999Ns` beside `nsPerOp`;
latency sampling adds a per-iteration clock read and append and is reported separately from `nsPerOp`.

### Optional record fields and latency percentiles

Optional fields always follow `loadAfter` in the exact order below and never replace or reorder the
required fields. Keys are unique; values contain no `|` or newline; every optional value is decimal
except `stage=full|park|placement|wake`. The new scenarios always collect latency samples; existing
scenarios collect them only when `--latency` is passed. `samples` is the number of per-operation
nanosecond samples (`samples == iterations`); `p50Ns`, `p99Ns` and `p999Ns` are nearest-rank
percentiles over the sorted samples: rank `ceil(p/100 * N)` clamped to `1..N`, index `rank - 1`, with
`p50Ns <= p99Ns <= p999Ns`.

| scenario | optional fields after `loadAfter`, in exact order |
| --- | --- |
| `calibration` | none; with `--latency`: `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `spawn-join`, `cross-worker-wake`, `channel`, `mailbox`, `mutex`, `semaphore`, `timer`, `pinned-lane`, `owner-lane`, `cancellation-cleanup` | `carriers` (configured executor carriers); with `--latency`, append `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `carrier-scaling` | `carriers`, `waiters`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `worker0-contention` | `carriers`, `saturator`, `saturatorSpins`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `wake-same-carrier`, `wake-cross-worker`, `wake-owner-lane`, `wake-timer` | `carriers`, `waiters`, `stage`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |

Optional token values: `stage` is `full`, `park`, `placement` or `wake`; `saturator` is `0` or `1`;
every other optional value is decimal. `carrier-scaling` runs N cross-carrier Join-wake deliveries
distributed across `--carriers` workers with `--waiters` waiters, verifying each value.
`worker0-contention` runs cross-worker Join-wake deliveries with an optional CPU-spin saturator arm on
worker 0's pinned lane during the measured pass. `wake-same-carrier` uses a same-carrier
`Task.Sync.Channel` wake; `wake-cross-worker` uses a worker-0 parked `Task.Join` woken from worker 1;
`wake-owner-lane` uses `Task.Sync.Channel.recv` owner-lane retry; `wake-timer` uses
`Runtime.HarnessClock` virtual timers only (no live wait) and verifies virtual-clock progress.
Stage semantics: `full` = placement + park + wake + resume; `park` = entry placement until waiter
parked; `placement` = enqueue/placement only with no wake wait; `wake` = already-parked waiter woken
to resumed observation. Each stage sample is one operation; cleanup after the measured span drains
the operation.

### Applicability matrix

`yes` means the scenario/mode pair is reachable from the executable; `N/A` is reported as unsupported
(executable exits 2 with a stderr diagnostic and no record).

| scenario | async | cps | vm |
| --- | --- | --- | --- |
| `calibration` | yes | yes | yes |
| `spawn-join` | yes | yes | N/A |
| `cross-worker-wake` | yes | yes | N/A |
| `channel` | yes | yes | N/A |
| `mailbox` | N/A | yes | N/A |
| `mutex` | yes | yes | N/A |
| `semaphore` | yes | yes | N/A |
| `timer` | yes | yes | yes |
| `pinned-lane` | yes | yes | yes |
| `owner-lane` | N/A | yes | N/A |
| `cancellation-cleanup` | yes | yes | yes |
| `carrier-scaling` | N/A | yes | N/A |
| `worker0-contention` | N/A | yes | N/A |
| `wake-same-carrier` | N/A | yes | N/A |
| `wake-cross-worker` | N/A | yes | N/A |
| `wake-owner-lane` | N/A | yes | N/A |
| `wake-timer` | N/A | yes | N/A |

Rationale for N/A pairs:

- `vm` is not a target for `spawn-join`, `cross-worker-wake`, `channel`, `mutex` and `semaphore`:
  these shapes are `Task.Async`/`Task.Sync` runtime primitives, and a `Runtime.VM` machine has its own
  suspension effects (`VM.sleep`, transport, scope) rather than those task-layer operations. The VM
  bridge is exercised where a VM machine meaningfully substitutes for the task-level shape: `timer`
  and `cancellation-cleanup`; `pinned-lane` is mode-independent by definition, and `calibration` is a
  host control labelled by mode.
- `mailbox` is `cps` only because `Runtime.ParkedLane.attach` requires a runtime step owner-stop
  capability and current-owner-lane identity on the calling step's `Task.Ctx`; the compiled `async def`
  channel operations go through `LeanIn.Async.awaitOp`, whose context is the synthetic ownerless
  context, and a VM machine has no runtime step context. Attaching through public API is therefore not
  available in `async` or `vm`.
- `owner-lane` is `cps` only because the recorded owner-wake context is supplied by a runtime step
  (`Runtime.fired` on a carrier's pinned lane); the compiled `async def` `awaitOp` route uses an ownerless
  context, so it cannot register a recorded owner to wake, and VM has no runtime step context.
- The `carrier-scaling`, `worker0-contention` and `wake-*` scenarios are `cps` only: they are
  hand-written `Task.EAsync`/`EAsync` carrier and wake choreography over `Task.Join`,
  `Task.Sync.Channel` and `Runtime.HarnessClock`; the compiled `async def` and `Runtime.VM` forms do not
  expose the worker-0/worker-1 pinned-lane placement and stage decomposition these scenarios measure.

## Executable CLI

```
perfBench --scenario <name> --mode <async|cps|vm> [--iterations N] [--repeat R] [--commit <sha>]
         [--carriers N] [--waiters N] [--saturator 0|1] [--saturator-spins N]
         [--stage full|park|placement|wake] [--latency]
perfBench --list-scenarios
perfBench --help
```

- One invocation runs exactly one scenario in one mode and prints exactly one `bench|...` line to
  stdout on success. `--iterations` defaults to 1000 and must be positive. `--repeat` defaults to 1,
  must be positive, and is a label recorded in the record; it is not a loop count inside the executable.
  `--commit` overrides git commit detection; an empty value is an argument error.
- `--carriers N` selects the executor carrier count, `1..64`; default 1 except
  `cross-worker-wake`, `owner-lane`, `worker0-contention` and `wake-cross-worker`, which default 2 and
  require `N >= 2`. `calibration` rejects an explicit `--carriers` (exit 2). Existing non-calibration
  scenarios apply it to executor construction and record `carriers=<N>`.
- `--waiters N` is in `1..256` (default 1) and is accepted only for `carrier-scaling` and the `wake-*`
  scenarios; explicit use elsewhere is exit 2.
- `--saturator 0|1` (default 0) and `--saturator-spins N` (positive, default 10000) are accepted only
  for `worker0-contention`; explicit use elsewhere is exit 2. `saturator=1` enqueues a foreign CPU-spin
  item on worker 0's pinned lane that runs during the measured wake pass, and the pass verifies every
  wake value and exits 1 on mismatch.
- `--stage full|park|placement|wake` (default `full`) is accepted only for `wake-*`; explicit use
  elsewhere is exit 2.
- `--latency` collects per-operation nanosecond samples and appends the latency percentile fields for
  existing scenarios; the new scenarios always collect them. `--commit`/`BENCH_COMMIT` is optional:
  when set, the driver passes `--commit` to `perfBench` and rejects any record whose `commit` differs
  from the sanitized value with exit 1; when unset the child argv and git-based commit detection are
  unchanged.
- `--list-scenarios` prints one line per scenario in canonical order:

  ```
  scenario|<name>|modes=<comma-separated modes>|description=<text>
  ```

- `--help` prints usage text. Unknown flags, missing flag values, unknown scenarios, unknown modes,
  unsupported scenario+mode pairs, and non-positive iteration/repeat values exit 2 with a stderr
  diagnostic and no record. `--list-scenarios` and `--help` print only their text.
- Exit codes: `0` record printed; `1` scenario runtime/verification failure (including a mismatched
  result, cleanup count, cancellation outcome or virtual clock check); `2` bad arguments, unsupported
  pair, unreadable required `/proc` metadata, or scenario setup failure (e.g. a carrier owner identity
  not recorded within its setup bound). On exit 1 or 2, stdout is empty and the diagnostic is on stderr.

## Driver `bench/runtime.sh`

The driver is executable and lives at `bench/runtime.sh`. From the repository root:

```bash
nix develop -c bash bench/runtime.sh [options]
# or directly when the toolchain and built executable are available
bash bench/runtime.sh [options]
```

The driver prepends `<repo-root>/.lake/build/lib` to `LD_LIBRARY_PATH` for every child `perfBench`
invocation (preserving any existing value and leaving the caller's environment unchanged), for both
the direct and `taskset` invocation paths, because a built binary may dynamically link
`.lake/build/lib/libnetuv.so`. Running the built executable directly therefore needs
`.lake/build/lib` on `LD_LIBRARY_PATH` when it links `libnetuv.so` (for example
`LD_LIBRARY_PATH=.lake/build/lib .lake/build/bin/perfBench --scenario calibration --mode async`),
or use `nix develop -c lake exe perfBench --scenario calibration --mode async`.

Options and environment equivalents (CLI overrides the environment):

| option | env | default | meaning |
| --- | --- | --- | --- |
| `--scenario <name\|all>` | `BENCH_SCENARIO` | `all` | scenario selection |
| `--mode <async\|cps\|vm\|all>` | `BENCH_MODE` | all | one mode or all modes |
| `--modes <csv>` | `BENCH_MODES` | all | comma-separated mode selection, e.g. `async,cps` |
| `--iterations <N>` | `BENCH_ITERATIONS` | `1000` | iterations passed to each invocation |
| `--repeats <N>` | `BENCH_REPEATS` | `1` | repeated invocations per pair, labelled `repeat=1..N` |
| `--pin-cpus <csv\|first\|none>` | `BENCH_PIN_CPUS` | `first` | CPU affinity applied to each invocation |
| `--binary <path>` | `BENCH_BINARY` | `.lake/build/bin/perfBench` | executable path; relative paths resolve from the repository root |
| `--build` | `BENCH_BUILD=1` | off | force `nix develop -c lake build perfBench` |
| `--carriers <csv\|default>` | `BENCH_CARRIERS` | `default` | carrier counts (e.g. `1,2,4,8`); `default` uses each scenario default; `calibration` runs once per mode/repeat |
| `--waiters <csv>` | `BENCH_WAITERS` | `1` | waiter counts for `carrier-scaling` and `wake-*` (`1..256`) |
| `--stage <csv>` | `BENCH_WAKE_STAGE` | `full` | stage(s) for `wake-*` (`full`, `park`, `placement`, `wake`) |
| `--saturator <off\|on>` | `BENCH_SATURATOR` | `off` | saturator arm for `worker0-contention` (`on` passes `--saturator 1`) |
| `--saturator-spins <N>` | `BENCH_SATURATOR_SPINS` | `10000` | positive spin count passed to `worker0-contention` |
| `--latency` | `BENCH_LATENCY=1` | off | pass `--latency` to existing scenarios (new scenarios always sample) |
| `--perf-stat` | `BENCH_PERF_STAT=1` | off | wrap each child in `perf stat` and emit one `perfstat\|` sidecar line per invocation (best-effort; unavailability never fails the record run) |
| `--perf-stat-mode <auto\|hardware\|software>` | `BENCH_PERF_STAT_MODE` | `auto` | counter mode for `--perf-stat`: `auto` prefers hardware counters and falls back to software counters only on a non-permission hardware-probe failure; `hardware` requires hardware counters; `software` forces software counters (see the `perfstat\|` sidecar section) |
| `--perf-stat-out <path>` | `BENCH_PERF_STAT_OUT` | none | append `perfstat\|` lines to path instead of stderr |
| `--commit <sha>` | `BENCH_COMMIT` | unset | pass `--commit <sha>` to `perfBench` and require every record `commit` to equal the sanitized value (mismatch exit 1) |
| `--list` | — | — | print the scenario/mode list (same lines as `perfBench --list-scenarios`) and exit 0 |
| `--help` | — | — | print driver usage and exit 0 |

Set at most one of `--mode`/`BENCH_MODE` and `--modes`/`BENCH_MODES`; setting both is an argument
error. `--pin-cpus` accepts `none` (leave affinity unchanged), `first` (read `Cpus_allowed_list` from
`/proc/self/status`, take its first CPU, and wrap each invocation with `taskset -c <cpu>`), or an
explicit CPU list/ranges passed to `taskset -c`. With any non-`none` pin, taskset absence or a refused
pin preflight is a setup error (exit 2). The record's `pinning` field is always the child process's
actual `Cpus_allowed_list`, so it reports what the kernel applied. `--perf-stat-mode` (or
`BENCH_PERF_STAT_MODE`) is validated even when `--perf-stat` is off: an invalid value exits 2 naming
the accepted modes, and an explicit `--perf-stat-mode` without `--perf-stat` (or
`BENCH_PERF_STAT=1`) exits 2 with `--perf-stat-mode requires --perf-stat`. The environment mode has
no effect while perfstat is disabled.

Build and stdout discipline: if the binary is missing or not executable, the driver runs
`nix develop -c lake build perfBench`; `--build` forces the same build even when the binary exists. All
build output is redirected to stderr so stdout carries only records. If the build fails or the binary
is still missing after it, the driver exits 2. Otherwise only `bench|...` record lines and `--list` /
`--help` text go to stdout; driver progress and skip diagnostics go to stderr.

Selection and order:

1. **Calibration first.** For each selected mode in canonical order (`async`, `cps`, `vm`) and each
   repeat `1..R`, the driver invokes `calibration` for that mode. This happens by default alongside any
   requested scenario. When `--scenario calibration` is selected, only these calibration records are
   emitted.
2. **Selected scenarios.** For each selected scenario in canonical scenario order excluding
   `calibration`, for each selected applicable mode in canonical mode order, for each selected carrier
   value, waiter value, stage value and saturator value, for each repeat `1..R`, the driver invokes the
   executable and prints its record. `--scenario all` runs every applicable scenario/mode pair (subject
   to the mode selection); unsupported pairs are skipped with a stderr note. If a specific scenario is
   selected and none of the selected modes is applicable to it, the driver exits 2 before emitting any
   record. `--carriers default` uses each scenario's default carrier count (2 for
   `cross-worker-wake`, `owner-lane`, `worker0-contention` and `wake-cross-worker`, otherwise 1);
   `calibration` always runs once per selected mode and repeat and rejects an explicit non-default
   `--carriers` (exit 2). The other axis values apply only to scenarios that accept them: an explicit
   scenario with an unsupported axis (`--carriers` on calibration, `--waiters` outside
   `carrier-scaling`/`wake-*`, `--stage` outside `wake-*`, or `--saturator`/`--saturator-spins`
   outside `worker0-contention`) exits 2; under `--scenario all`, the unsupported axis is skipped with
   a stderr note. Carrier values below 2 are skipped for scenarios that require at least 2 carriers
   under `--scenario all` (and rejected under an explicit scenario).

The driver knows the same scenario/mode applicability matrix as the executable. If a selection contains
some applicable and some unsupported pairs, the unsupported cases are reported on stderr as skipped and
do not fail the run. Each invocation must exit 0, print exactly one line, and satisfy the record grammar,
required-key order, uniqueness, required value consistency (`protocol=1`, matching scenario, mode,
repeat and iterations, numeric required fields), and the scenario's exact optional keys, order and
values (`carriers`, `waiters`, `stage`, `saturator`, `saturatorSpins`, `samples == iterations`, and
`p50Ns <= p99Ns <= p999Ns`); otherwise the driver exits 1 immediately with a diagnostic and does not
swallow the nonzero status. With `--perf-stat`, the driver applies the shared `perfstat|` sidecar
grammar documented below; an unavailable status never changes the record run's exit code or suppresses
a record.

Exit codes: `0` every expected record was produced and validated; `1` an executable invocation failed
or its output was missing or malformed; `2` bad argument, no applicable mode for a specific scenario,
taskset/pin setup failure, or build failure.

## Repeated runs and stability

The executable's `--repeat` is a stamp; the driver's `--repeats N` issues N separate invocations with
`--repeat 1` through `--repeat N` (each is its own process, so `processWallMs` and process CPU are
per-invocation). Across repeated invocations with the same selection, the deterministic fields —
`protocol`, `scenario`, `mode`, `iterations`, `cores`, `pinning`, `commit`, `kernel`, `cpuPlatform`
and the record key order — are stable; only `repeat`, the measured wall/CPU fields and
`loadBefore`/`loadAfter` vary with the run. Calibration records precede all scenario records and use
the same required fields and key order.

## Per-stream dispatch and lifecycle records (`perfDispatch` / `bench/dispatch.sh`)

`perfDispatch` (`LeanIn/Exe/PerfDispatch.lean`) is a `BENCH-RECORD` (`protocol=1`) producer for a
non-HTTP per-stream request/reply service, per-stream lifecycle microbenchmarks, indicative handoff
dispatch/matrix shapes, native-sync contention/parked/cancel/close shapes and machine-fastpath
machine-op cycles. One invocation runs one scenario in mode `cps` (or `async`/`cps` for `native-sync`,
`async`/`cps`/`direct` for `machine-fastpath`) and prints one `bench|...` line; `wallNs` covers the N
exchanges, operations or rounds after setup (`nsPerOp = wallNs / iterations`), and every scenario
collects one nanosecond sample per operation/round and reports nearest-rank `p50Ns`, `p99Ns` and
`p999Ns`.

```
perfDispatch --scenario <dispatch|lifecycle-join|lifecycle-rawcell|lifecycle-outcome|lifecycle-spawn-cancel|handoff-dispatch|handoff-matrix|native-sync|machine-fastpath>
             --mode <async|cps|direct> [--iterations N] [--repeat R] [--commit <sha>]
             [--workers N] [--streams C] [--variant inline|shared|mailbox]
             [--outcome-cell join|cell] [--arm spsc|mpsc|channel|home]
             [--path public|ffi] [--capacity C] [--burst B]
             [--wake scheduler|native-poll|external] [--tail none|close|drain|cancel]
             [--route pinned-to-shared|shared-to-pinned|external]
             [--handoff inline|shared|mailbox|spsc|mpsc] [--contention 0|1]
             [--family channel|mutex|semaphore] [--case contention|parked|cancel|close]
             [--waiters N] [--operator spawn|select|channel|timer]
perfDispatch --list-scenarios
perfDispatch --help
```

Canonical scenario order is the order of `--list-scenarios` and `bench/dispatch.sh --scenario all`:

| scenario | modes | shape | iterations N means |
| --- | --- | --- | --- |
| `dispatch` | `cps` | Non-HTTP per-stream request/reply service: setup creates an executor with `workers` carriers and `streams` stream records; each stream performs its share of the N 8-byte request/reply exchanges, checks the byte-exact reply, and records its outcome. `inline`: handler body runs directly in the stream step on its carrier with no inject or mailbox crossing. `shared`: handler body is spawned through `Runtime.spawnShared`/shared inject and runs on any carrier. `mailbox`: request is offered to a capacity-1 `Runtime.ParkedLane.Home` attached through `Runtime.ParkedLane.attach`, and the stream awaits the `ParkedLane.Ticket`, checking its value and completion. `outcome-cell join`: each stream waits on a `Task.Join` resolved by handler completion (value/error checked). `outcome-cell cell`: each stream waits on a per-stream single-assignment outcome cell implemented locally in `PerfDispatch.lean` as one `Std.Mutex` holding `Option (Except IO.Error α)` plus a waiter list, with first-wins publish resuming registered waiters through `ctx.resumeShared` deferred items and no thread allocation per wait; no public `OutcomeCell` primitive exists in `LeanIn`, so this is a measured local baseline cell, not a runtime claim. | N request/reply exchanges |
| `lifecycle-join` | `cps` | Per operation `Task.Join.new`, `Task.Join.resolve` through the shared push, `Task.Async.await` and value check; `streams` splits the N operations across streams. | N Join new/resolve/await cycles |
| `lifecycle-rawcell` | `cps` | Per operation `Runtime.RawCell.new`, resolve, `Runtime.RawCell.await` and value check; `streams` splits N operations. | N RawCell new/resolve/await cycles |
| `lifecycle-outcome` | `cps` | Per operation local single-assignment outcome cell new, publish, await and value check; `streams` splits N operations. | N outcome-cell new/publish/await cycles |
| `lifecycle-spawn-cancel` | `cps` | Per operation `Task.Join.new` + `Task.Cancel.new` + `Task.Async.spawn` of a child parked on a never-resolved await with a `Task.Async.finally` counter, `Task.Task.cancel`, await settlement, cancelled-result requirement, and finalizer count exactly 1; `streams` splits N operations. | N spawn/cancel/settlement cycles |
| `handoff-dispatch` | `cps` | Handoff dispatch across arms `spsc`, `mpsc`, `channel`, `home` and wake modes `scheduler`, `native-poll`, `external` on the public path plus single-thread `ffi` baselines for `spsc`/`mpsc`/`channel`; each burst operation offers and verifies `burst` items, with `none`, `close`, `drain` and `cancel` tails where supported. | N burst operations (`dispatched == completed == N * burst`) |
| `handoff-matrix` | `cps` | Origin-to-destination handoff matrix on routes `pinned-to-shared` (`inline`, `shared`), `shared-to-pinned` (`mailbox`, `spsc`, `mpsc`) and `external` (`inline`, `spsc`, `mpsc`), with capacity/burst/contention/tail axes and verified values. | N burst operations (`dispatched == completed == N * burst`) |
| `native-sync` | `async`, `cps` | Native sync core attribution shapes over families `channel`, `mutex`, `semaphore` and cases `contention`, `parked`, `cancel`, `close` with `waiters` competing/parked computations; public path only (`path=public`), compiled `async def` machines in `async` and hand-written `Task.EAsync` loops in `cps`. | N operations/rounds (`completed == samples == N`) |
| `machine-fastpath` | `async`, `cps`, `direct` | N sequential machine-op cycles on one operator `spawn`, `select`, `channel` or `timer` with one single-carrier executor and a per-op nanosecond sample: `spawn` spawns and joins a child returning `i + 1` (compiled `async def` with `RawCell.await` in `async`, hand-written `Task.Async.spawn`/`await` in `cps`, compiled `spawnAwait` direct continuation with no cell in `direct`); `channel` performs capacity-one send/recv round trips with verified values (compiled `awaitOp` in `async`, `Task.Sync.Channel` steps in `cps`, hand-written direct ready path on public `Channel.trySend`/`tryRecv` with send/recv fallback for `.full`/`.empty` and error on `.closed` in `direct`); `select` repeatedly selects over two pre-resolved `Task.Join` cells holding 1 and 2 plus an unreached harness timer arm, requiring list-order value 1 (compiled `awaitOp` of `Runtime.select` in `async`, `Task.EAsync` `Runtime.select` in `cps`, hand-written ready-first `Task.Join.value?` order check in `direct`); `timer` performs N sequential 1 ms virtual waits on `Runtime.HarnessClock` under `Runtime.runVirtual` and verifies the virtual clock advanced exactly `N * 1_000_000` ns with no timer pending (compiled `Io.sleepRaw` in `async`, `Runtime.Time.sleep` in `cps`, a hand-written `clock.schedule` continuation loop with one `Task.Cancel` per loop in `direct`). | N machine-op cycles (`completed == samples == N`) |

PerfDispatch scenario mode applicability (`yes` means reachable; unsupported pairs exit 2 with a
stderr diagnostic and no record):

| scenario | async | cps | direct |
| --- | --- | --- | --- |
| `dispatch` | N/A | yes | N/A |
| `lifecycle-join`, `lifecycle-rawcell`, `lifecycle-outcome`, `lifecycle-spawn-cancel` | N/A | yes | N/A |
| `handoff-dispatch`, `handoff-matrix` | N/A | yes | N/A |
| `native-sync` | yes | yes | N/A |
| `machine-fastpath` | yes | yes | yes |

Each scenario verifies its `N` completions (`dispatched == completed == N` for `dispatch`,
`completed == N` for lifecycle scenarios) and exits 1 on a shortfall or mismatch. Optional fields
follow `loadAfter` in the exact order below; keys are unique, values contain no `|` or newline, and
every optional value is decimal except the documented token fields (`variant`, `outcomeCell`, and
the new scenario token fields listed below).

| scenario | optional fields after `loadAfter`, in exact order |
| --- | --- |
| `dispatch` | `workers`, `streams`, `variant`, `outcomeCell`, `dispatched`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `lifecycle-join`, `lifecycle-rawcell`, `lifecycle-outcome`, `lifecycle-spawn-cancel` | `workers`, `streams`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `handoff-dispatch` | `workers`, `streams`, `capacity`, `burst`, `arm`, `path`, `wakeMode`, `tail`, `dispatched`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `handoff-matrix` | `workers`, `streams`, `capacity`, `burst`, `route`, `handoff`, `contention`, `tail`, `dispatched`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `native-sync` | `family`, `path`, `case`, `waiters`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |
| `machine-fastpath` | `operator`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns` |

Token values: `operator` is `spawn|select|channel|timer`; `variant` is `inline|shared|mailbox`; `outcomeCell` is `join|cell`; `arm` is
`spsc|mpsc|channel|home`; `path` is `public|ffi|c-direct` (`public` from `perfDispatch`, `ffi` for the
single-thread handoff baseline, `c-direct` from the helper); `wakeMode` is
`scheduler|native-poll|external|none`; `tail` is `none|close|drain|cancel`; `route` is
`pinned-to-shared|shared-to-pinned|external`; `handoff` is `inline|shared|mailbox|spsc|mpsc`;
`family` is `channel|mutex|semaphore`; `case` is `contention|parked|cancel|close`; `contention` is
`0|1`. `dispatched == completed == N` for `dispatch`; `dispatched == completed == N * burst` for
`handoff-dispatch` and `handoff-matrix`; `completed == N` for lifecycle scenarios; `completed == N`
and `samples == N` for `native-sync` and `machine-fastpath` (whose `mode` is the requested
`async|cps|direct`, and whose `operator` binds the requested token); `samples == N` and
`p50Ns <= p99Ns <= p999Ns` use the same nearest-rank rule as `perfBench`.

Defaults and validation: `iterations=1000`, `repeat=1`, `workers=1` (`1..64`; default 2 and
`workers >= 2` required for `handoff-matrix`), `streams=1` (positive, `iterations >= streams`),
`variant=inline`, `outcome-cell=join`, `arm=spsc`, `path=public`, `capacity=8` (`1..65536`; `spsc`
requires a power of two), `burst=1` (`1..64`), `wake=scheduler`, `tail=none`, `route=pinned-to-shared`,
`handoff=inline`, `contention=0`, `family=channel`, `case=parked`, `waiters=1` (`1..256`),
`operator=spawn`.
`--variant` and `--outcome-cell` are valid for `dispatch` only; `--arm`, `--path` and `--wake` for
`handoff-dispatch`; `--route`, `--handoff` and `--contention` for `handoff-matrix`; `--capacity`,
`--burst` and `--tail` for `handoff-dispatch` and `handoff-matrix`; `--family`, `--case` and
`--waiters` for `native-sync`; `--operator` for `machine-fastpath`; explicit use elsewhere is exit 2.
`--path ffi` fixes `workers=1`, `streams=1` and `wakeMode=none`, rejects explicit `--wake`, and
rejects arm `home`. `native-sync` and `machine-fastpath` reject explicit `--workers`/`--streams`;
`--case close` is valid only for family `channel`. Handoff and native-sync applicability and refusal
matrices are listed below. Only mode `cps` is supported for existing and handoff scenarios; `async` is
accepted for `native-sync` and `machine-fastpath`, and `direct` for `machine-fastpath` only.
`--list-scenarios`
prints `scenario|<name>|modes=<csv>|description=<text>` lines in canonical order, and `--help` prints
usage. Exit codes: `0` record printed; `1` scenario runtime/verification failure; `2` bad argument,
invalid knob, unsupported mode/pair, unreadable host metadata or setup failure; no record is printed
on exit 1 or 2.

### Handoff-dispatch axes, wake mappings and tails

`handoff-dispatch` optional fields bind the selected knobs and observed counts: `workers`, `streams`,
`capacity`, `burst`, `arm`, `path`, `wakeMode`, `tail`, `dispatched`, `completed`, `samples`, `p50Ns`,
`p99Ns`, `p999Ns`, with `dispatched == completed == iterations * burst` and
`samples == iterations`. Each stream splits the N burst operations; an operation offers and verifies
`burst` items (FIFO per stream, exact values).

| arm | scheduler (`SharedWake`) | native-poll (`SharedWake`) | external (`ExternalWorker`) | `ffi` (workers=1, streams=1, wakeMode=none) | tails |
| --- | --- | --- | --- | --- | --- |
| `spsc` | yes | yes | yes (explicit `deliverWake` pump) | yes | none, close, drain, cancel |
| `mpsc` | yes | yes (`Mpsc.attachOwner` target) | yes (`Mpsc.attachOwner` target) | yes | none, close, drain |
| `channel` | yes | yes (owner-route `Channel.recv`) | yes (`ExternalWorker.spawn` receiver task) | yes | none, close, drain |
| `home` | yes (`ParkedLane.Home`) | N/A | N/A | N/A | none, close |

Every other arm/wake/path pair exits 2 (or is filtered with a stderr note by `--scenario all` /
multi-value driver selection, erroring only when nothing remains).

Wake-mode mappings and limits:

- `scheduler` (public path): `SharedWake.new e worker` + `attach` registers one live
  `WakeRegistration` per stream with `routeKind = shared`; carriers are started through
  `Runtime.runCarriers`. SPSC consumers arm and park; `tryOffer` publishes,
  and the claimed doorbell kick is drained by `SpscConsumer.deliverWake` with the registration's
  strict owner `target`, whose accepted prompt resumes the owner lane and takes via `tryTake`. MPSC
  attaches the strict target with `Mpsc.attachOwner`, parks on `awaitOwner`, takes with
  `takeDataBatch`, verifies items and calls `settleInFlight`; blocked producers use `Mpsc.offer`.
  Channel uses `Channel.send`/`recv` on the owner lane with the recorded-owner route; drains use
  `trySend` plus owner-lane `tryRecv`. Home attaches a `ParkedLane.Home` lane directly.
- `native-poll` (public path): mirrors the lane-integration native shape: `workers` shared workers
  with a staged `Runtime.Leaf.awaitSignal .sigterm false` task on each worker (the handoff streams
  run across those workers) so `Executor.observe` reports `parked=0` and the carrier loop polls,
  `Sched.Executor.setCarrierWake e Runtime.wakeOwnerLoops`, and the same `SharedWake` registration
  target feeding the handoff operations. Arm `home` is not supported (ParkedLane attached-lane
  setup is not a SharedWake registration path). The observed parked/poll condition is setup
  evidence, not a timing assertion.
- `external` (public path): `ExternalWorker.new` and `attachWake` provide one dedicated OS thread and
  an external registration (`routeKind = external`, `ownerWorker? = none`, `matchesOwner = false`);
  owner tasks are spawned with `ExternalWorker.spawn`. MPSC uses `Mpsc.attachOwner` with the external
  registration target; SPSC uses the external target to drive an explicit `SpscConsumer.deliverWake`
  pump on the external thread (the pump item runs on the external thread and takes/verifies the
  item) — this is not an autonomous blocking SPSC consumer, because SPSC exposes no blocking wait.
  Channel uses an `ExternalWorker.spawn` receiver task; no lane-handoff registration is involved for
  channel dispatch. Producers briefly take the external worker's short mutex when enqueuing;
  teardown closes the registration and calls `shutdownAndWait` outside the timed span. Arm `home`
  is not supported.
- `ffi` (single-thread baseline): `workers=1`, `streams=1`, `wakeMode=none`; the calling thread drives
  the loop with no executor or carriers: SPSC uses `tryOffer`/`tryTake`, MPSC uses
  `tryOffer`/`takeDataBatch`/`settleInFlight`, channel uses `trySend`/`tryRecv` with a no-op push.
  When capacity is smaller than burst, full offers fall back to consuming one buffered item so every
  burst item stays accounted for. Arm `home` is not defined and exits 2.
- Tails: `none` reuses one open handoff per stream; `drain` reuses it and drains each operation
  through the arm's drain (`SpscConsumer.drain`, `takeDataBatch`/`settleInFlight`, `tryRecv` until
  empty); `close` constructs a fresh handoff outside each operation's sample, offers burst items,
  cuts admission (`SpscProducer.close`, `Mpsc.sealData`/`sealControl` + `finish == settled`,
  `Channel.close`, `Home.close` + `Lane.awaitExit == closed`) and accounts every accepted item;
  `cancel` is SPSC only (fresh ring, `SpscProducer.cancel` first cut, `isCancelled == true`,
  `SpscConsumer.drain`, phase `.closed`). Unsupported arm/tail pairs exit 2. External close/cancel
  rows create and tear down a fresh `ExternalWorker` + registration outside each sample.

### Handoff-matrix axes and applicability

`handoff-matrix` optional fields are `workers`, `streams`, `capacity`, `burst`, `route`, `handoff`,
`contention`, `tail`, `dispatched`, `completed`, `samples`, `p50Ns`, `p99Ns`, `p999Ns`, with
`workers >= 2`, `dispatched == completed == iterations * burst`, `samples == iterations` and
`contention` in `0|1`. Route semantics: `pinned-to-shared` places the origin on worker 0's pinned lane
and runs the handler inline or through `Runtime.spawnShared`; `shared-to-pinned` runs origin tasks on
shared carriers and the destination on worker 0 (`ParkedLane.Home` for mailbox, `SharedWake`
registration target for SPSC `deliverWake`/`Mpsc.attachOwner` for MPSC); `external` uses
`ExternalWorker.new`/`attachWake`/`spawn` with `shutdownAndWait` outside the timed span (`inline`
runs the handler on the dedicated external thread and verifies its thread id; `spsc` drives the
explicit `deliverWake` pump on the external thread; `mpsc` uses `Mpsc.attachOwner` with the external
registration target and an owner task spawned on the external worker). `shared` and `mailbox` are
unsupported on `external` (no shared executor inject or ParkedLane attach path).

| route | inline | shared | mailbox | spsc | mpsc |
| --- | --- | --- | --- | --- | --- |
| `pinned-to-shared` | yes | yes | N/A | N/A | N/A |
| `shared-to-pinned` | N/A | N/A | yes | yes | yes |
| `external` | yes | N/A | N/A | yes | yes |

Tail applicability by handoff: `inline`/`shared` accept `none` only; `mailbox` accepts `none` and
`close`; `spsc` accepts `none`, `close`, `drain`, `cancel`; `mpsc` accepts `none`, `close`, `drain`.
Semantics match handoff-dispatch tails, including fresh handoff/worker outside each sample for
`close`/`cancel` and external teardown outside the timed span. `contention=1` enqueues a bounded CPU
spin (fixed 10000 iterations, no record field) on worker 0's pinned lane for the pinned/shared routes
and on the external worker queue via `ExternalWorker.spawn` for the external route during each measured
pass; every value is still verified. Unsupported route×handoff or handoff×tail pairs exit 2 (and are
filtered with stderr notes under driver `all`/multi-value selections).

### Native-sync public shapes, C-direct helper and attribution limits

`native-sync` optional fields are `family`, `path`, `case`, `waiters`, `completed`, `samples`,
`p50Ns`, `p99Ns`, `p999Ns`; `path=public` from `perfDispatch`, `completed == samples == iterations`,
and `waiters` in `1..256`. `mode async` uses compiled `async def` machines with
`LeanIn.Async.awaitOp` on `Task.Sync` operations; `mode cps` uses hand-written `Task.EAsync` loops.
Public cases: `contention` partitions N operations across waiters on a capacity-1 channel, one-permit
mutex, or one-permit semaphore; `parked` parks waiters on an empty channel `recv`, held mutex `lock`,
or exhausted semaphore `acquire` and wakes them via `send`, `unlock`, or `release` (fresh primitive per
round); `cancel` parks waiters under a cancellation token and cancels each via `Task.Task.cancel`,
requiring cancelled settlement, exactly-once finalizer cleanup, and no accepted value/permit after
cancellation; `close` is channel only, parks receivers and closes the channel, requiring every waiter
to settle `.closed`. Explicit `--case close` with mutex/semaphore exits 2; `--workers`/`--streams`
with native-sync exit 2.

The standalone attribution helper is `tests/lane-benchmark/native-sync-direct.lean` (no lake target,
not imported by production sources). It re-declares the private `np_sync_*` C symbols locally with
local ABI mirrors matching constructor tags, never imports `LeanIn.Task.Sync`, and emits the same
required BENCH-RECORD fields with `path=c-direct` and the same native-sync optional field order. It
builds on demand in a temporary directory:

```bash
export TMP="$(mktemp -d)"
nix develop -c lake build LeanIn:static netuv sync_core @leanin-core/LeanInCore:static.export
nix develop -c bash -c 'lake env lean --stdin -c "$TMP/native-sync-direct.c" < tests/lane-benchmark/native-sync-direct.lean'
nix develop -c bash -c 'lake env leanc -o "$TMP/native-sync-direct" "$TMP/native-sync-direct.c" -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export leanin-core/.lake/build/lib/libsync_core.a .lake/build/lib/libnetuv.a -luv -pthread'
```

Shape/attribution limits: the helper's C calls are synchronous at the C layer, so `--mode
async|cps` is only a requested pairing label there; `contention` uses `waiters` stock `IO.asTask`
Lean tasks with start/finish promises driving partitioned direct `try_send`/`try_recv` or
`try_acquire`/`release`; `parked`/`cancel`/`close` use bare native `WaitNode`s parked through direct
`lock` + `park_*_locked` + `unlock` (no attached Lean `Waiter` descriptors), cancelled with direct
`cancel_node` under the core lock (which returns none), woken by direct send/recv or permit release,
and destroyed; channel `close` requires an empty waiter list. The helper exits 0 with one record, 1 on
verification failure, 2 on bad argument/unsupported pair/setup failure, and prints no record on a
nonzero exit. Attribution is represented by paired `path=public` and `path=c-direct` rows under
identical knobs; no ratio between them is asserted. In compiled `async` mode the `cancel` case
cancels the spawned task machine (settled cancelled with exactly-once finalizer cleanup) over a fresh
per-round primitive; the native waiter retired with that primitive is not observed as a permit/value
acquired after cancellation.

### Machine-fastpath shapes and direct candidates

`machine-fastpath` optional fields are `operator`, `completed`, `samples`, `p50Ns`, `p99Ns`,
`p999Ns`, with `completed == samples == iterations`, `operator` in `spawn|select|channel|timer`,
`mode` in `async|cps|direct`, and one single-carrier executor created fresh per invocation (setup
outside the measured span; `Runtime.run` for `spawn`/`select`/`channel`, `Runtime.runVirtual` for
`timer`). Every operation verifies its result and a mismatch exits 1; setup failures exit 2. Per-op
sampling is a raw `IO.monoNanosNow` pair recorded by a local `OpSampler`; compiled `async def` loops
call the raw `beginOp`/`endOp` actions as bare in-step statements, `cps` loops lift them through
`Task.EAsync`, and `direct` loops call them raw. `spawn` cycles spawn and join a child returning
`i + 1`: `async` uses compiled `.spawn` + `RawCell.await`, `cps` uses `Task.Async.spawn` of
`Task.Async.ofIO (pure (i + 1))` + `Task.Async.await`, and `direct` uses the generated `.spawnAwait`
direct continuation with no completion cell. `channel` cycles send `i` and receive on a capacity-one
channel, asserting the received value: `async` awaits `Channel.send`/`recv` through
`LeanIn.Async.awaitOp`, `cps` awaits `Task.Sync.Channel` steps in `Task.EAsync`, and `direct` runs a
ready path on public `Channel.trySend`/`tryRecv` with no `Task.Async`/`Cancel`/`Ctx`/`awaitOp`
wrapper per ready operation, falling back to the existing `Channel.send`/`recv` step on `.full`/
`.empty`, reporting errors on `.closed`, and using an iterative ready loop so N=1000 does not
overflow the stack. `select` repeatedly selects over the same two pre-resolved `Task.Join Nat` cells
(1 and 2) plus an unreached `SelectArm.timer clock 60000 0` arm, requiring list-order value 1: `async`
awaits `Runtime.select` through `awaitOp`, `cps` awaits it in `Task.EAsync`, and `direct` reads
`Task.Join.value?` in arm order and returns the first ready value inline with no `Task.Async`, join
result cell, mutex, cancel watch or arm-token allocation on the ready path, falling back to
`Runtime.select` only if neither cell is ready. `timer` performs N sequential 1 ms virtual waits on a
`Runtime.HarnessClock` clock composed with the executor wake (`HarnessClock.clockWithWake hc
(Runtime.sharedPush e)`) under `Runtime.runVirtual`, and verifies `HarnessClock.now hc == N * 1_000_000`
and `HarnessClock.pending hc == 0` after: `async` uses compiled `await (Io.sleepRaw clock.schedule 1)`,
`cps` uses `Runtime.Time.sleep clock 1`, and `direct` arms `clock.schedule 1 cancel fire` with one
`Task.Cancel` created per loop (not per operation), the fire continuation scheduling the next wait and
completing the root continuation at the end. The `direct` mode labels these direct candidate machine
operations only; it asserts no timing magnitude or cross-mode ratio.

### Driver `bench/dispatch.sh`

From the repository root:

```bash
nix develop -c bash bench/dispatch.sh [options]
```

Options and environment equivalents (CLI overrides the environment):

| option | env | default | meaning |
| --- | --- | --- | --- |
| `--scenario <name\|all>` | `BENCH_DISPATCH_SCENARIO` | `all` | scenario selection, run in canonical order |
| `--mode <async\|cps\|direct>` | `BENCH_DISPATCH_MODE` | `cps` | mode passed to the executable; `async` applies to `native-sync` and `machine-fastpath`; `direct` applies to `machine-fastpath` only |
| `--iterations <N>` | `BENCH_DISPATCH_ITERATIONS` | `1000` | iterations per invocation (positive) |
| `--repeats <N>` | `BENCH_DISPATCH_REPEATS` | `1` | repeated invocations per selection, labelled `repeat=1..N` |
| `--pin-cpus <csv\|first\|none>` | `BENCH_DISPATCH_PIN_CPUS` | `first` | CPU affinity for each invocation |
| `--binary <path>` | `BENCH_DISPATCH_BINARY` | `.lake/build/bin/perfDispatch` | executable path (relative resolves from the repo root) |
| `--build` | `BENCH_DISPATCH_BUILD=1` | off | force `nix develop -c lake build perfDispatch` (env accepts `0` or `1`) |
| `--workers <csv\|default>` | `BENCH_DISPATCH_WORKERS` | `default` (1) | worker/carrier counts, each `1..64` |
| `--streams <csv\|default>` | `BENCH_DISPATCH_STREAMS` | `default` (1) | stream counts, positive and `<= --iterations` |
| `--variant <inline\|shared\|mailbox\|all>` | `BENCH_DISPATCH_VARIANT` | `all` | dispatch variant selection (dispatch only) |
| `--outcome-cell <join\|cell\|all>` | `BENCH_DISPATCH_OUTCOME_CELL` | `all` | outcome-cell selection (dispatch only) |
| `--commit <sha>` | `BENCH_DISPATCH_COMMIT` | unset | pass `--commit` to the executable/helper and require every record `commit` to equal the sanitized value (mismatch exit 1) |
| `--capacity <csv\|default>` | `BENCH_DISPATCH_CAPACITY` | `default` (8) | handoff-dispatch/handoff-matrix capacities, `1..65536` (`spsc` power of two) |
| `--burst <csv\|default>` | `BENCH_DISPATCH_BURST` | `default` (1) | handoff-dispatch/handoff-matrix bursts, `1..64` |
| `--arm <csv\|all>` | `BENCH_DISPATCH_ARM` | `all` | handoff-dispatch arms `spsc,mpsc,channel,home` |
| `--lane-path <public\|ffi\|all>` | `BENCH_DISPATCH_LANE_PATH` | `public` | handoff-dispatch path; `ffi` requires workers=1, streams=1 and wake none; `all` runs public selections then ffi at 1/1/none |
| `--wake <csv\|all>` | `BENCH_DISPATCH_WAKE` | `scheduler` | handoff-dispatch wake modes `scheduler,native-poll,external` (`all` selects all three) |
| `--route <csv\|all>` | `BENCH_DISPATCH_ROUTE` | `all` | handoff-matrix routes `pinned-to-shared,shared-to-pinned,external` |
| `--handoff <csv\|all>` | `BENCH_DISPATCH_HANDOFF` | `all` | handoff-matrix handoffs `inline,shared,mailbox,spsc,mpsc` |
| `--contention <csv>` | `BENCH_DISPATCH_CONTENTION` | `off` | handoff-matrix contention values `off,on` (each csv value passes `--contention 0` or `1`) |
| `--tail <csv\|default>` | `BENCH_DISPATCH_TAIL` | `default` (none) | handoff-dispatch/matrix tails `none,close,drain,cancel` |
| `--family <csv\|all>` | `BENCH_DISPATCH_FAMILY` | `channel` | native-sync families `channel,mutex,semaphore` |
| `--case <csv\|all>` | `BENCH_DISPATCH_CASE` | `parked` | native-sync cases `contention,parked,cancel,close` |
| `--waiters <csv>` | `BENCH_DISPATCH_WAITERS` | `1` | native-sync waiters `1..256` |
| `--native-path <public\|c-direct\|both>` | `BENCH_DISPATCH_NATIVE_PATH` | `public` | native-sync rows: public executable, c-direct helper, or both (comma list `public,c-direct` accepted) |
| `--operator <csv\|all>` | `BENCH_DISPATCH_OPERATOR` | `all` | machine-fastpath operators `spawn,select,channel,timer` (default all in that canonical order) |
| `--perf-stat` | `BENCH_DISPATCH_PERF_STAT=1` | off | wrap each child in `perf stat` and emit `perfstat\|` sidecar lines |
| `--perf-stat-mode <auto\|hardware\|software>` | `BENCH_DISPATCH_PERF_STAT_MODE` | `auto` | counter mode for `--perf-stat`: `auto` prefers hardware counters and falls back to software counters only on a non-permission hardware-probe failure; `hardware` requires hardware counters; `software` forces software counters (see the `perfstat\|` sidecar section) |
| `--perf-stat-out <path>` | `BENCH_DISPATCH_PERF_STAT_OUT` | none | append `perfstat\|` sidecar lines to path instead of stderr |
| `--list` | — | — | print the scenario list (same lines as `perfDispatch --list-scenarios`) and exit 0 |
| `--help` | — | — | print driver usage and exit 0 |

`--perf-stat-mode` (or `BENCH_DISPATCH_PERF_STAT_MODE`) is validated even when `--perf-stat` is off:
an invalid value exits 2 naming the accepted modes, and an explicit `--perf-stat-mode` without
`--perf-stat` (or `BENCH_DISPATCH_PERF_STAT=1`) exits 2 with `--perf-stat-mode requires
--perf-stat`. The environment mode has no effect while perfstat is disabled.

Selection order: scenarios in canonical order; for `dispatch`, variants `inline`, `shared`,
`mailbox`, outcome cells `join`, `cell`, worker counts, stream counts, then repeats `1..N` inside; for
lifecycle scenarios, worker counts, stream counts, then repeats `1..N` inside; for `handoff-dispatch`,
arms, lane paths (public selections first, then ffi at 1/1/none), capacities, bursts, wake modes,
tails, workers, streams, then repeats; for `handoff-matrix`, routes, handoffs, capacities, bursts,
contention, tails, workers, streams, then repeats; for `native-sync`, families, cases, waiters,
repeats with public then c-direct per selection; for `machine-fastpath`, operators (`spawn`,
`select`, `channel`, `timer`, then repeats). The driver validates every argument and knob before
running: `--workers` values in `1..64` (`handoff-matrix` default 2 and requires `>= 2`; explicit `<2`
with `handoff-matrix` is exit 2; under `all` values below 2 are skipped for `handoff-matrix`, with a
stderr note when none remains), `--streams` positive and `<= --iterations`, known scenario, `cps`
mode except `async` for `native-sync` and `machine-fastpath` and `direct` for `machine-fastpath`
only (other modes and `--scenario all` with `async`/`direct` exit 2), and scenario scoping for every
new axis (`--operator` only when `machine-fastpath` is selected; explicit use with a non-supporting
scenario is exit 2; under `--scenario all` the axis applies only to supporting scenarios and
unsupported pairs/values are filtered with stderr notes, erroring only when nothing remains).
`--lane-path ffi` requires selected workers/streams exactly 1 and rejects explicit `--wake`;
`native-sync` and `machine-fastpath` reject explicit `--workers`/`--streams`. With `--binary` missing or not executable, or
`--build` set, it runs `nix develop -c lake build perfDispatch` with build output on stderr; the
binary must exist and be executable afterwards. For native-sync c-direct rows the driver builds
`tests/lane-benchmark/native-sync-direct.lean` once into its temporary directory (`mktemp -d`, removed
on exit) with `lake build LeanIn:static netuv sync_core @leanin-core/LeanInCore:static.export`, `lake env lean --stdin -c`, and `lake env
leanc ... -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export leanin-core/.lake/build/lib/libsync_core.a .lake/build/lib/libnetuv.a -luv -pthread`; helper build output
goes to stderr and a build/setup failure exits 2. The driver prepends `<repo-root>/.lake/build/lib`
to `LD_LIBRARY_PATH` for every child (preserving any existing value and leaving the caller's
environment unchanged) and applies the same pinning and optional perf-stat wrapper to the helper.
Only `bench|...` records and `--list`/`--help` text go to stdout; build output, skip diagnostics and
diagnostics go to stderr. `--commit`/`BENCH_DISPATCH_COMMIT` is optional: when set, the driver passes
`--commit` to the executable and helper and requires every record `commit` to equal the sanitized
value (mismatch exit 1); when unset existing child argv and git-based commit detection are unchanged.

Record validation: each invocation must exit 0, print exactly one line, and satisfy the required
`bench|...` grammar, required-key order, uniqueness and value consistency (`protocol=1`, matching
scenario, mode, repeat and iterations, numeric required fields, and commit when `--commit` is set),
and the exact scenario optional keys in their documented order with values matching the selected
knobs and enum vocabularies: for `dispatch`, `workers`, `streams`, `variant`, `outcomeCell`,
`dispatched == completed == iterations`, `samples == iterations` and ordered percentiles; for
lifecycle scenarios, `workers`, `streams`, `completed == iterations`, `samples == iterations` and
ordered percentiles; for `handoff-dispatch`, `workers`, `streams`, `capacity`, `burst`, `arm`,
`path`, `wakeMode`, `tail`, `dispatched == completed == iterations * burst`, `samples == iterations`
and ordered percentiles; for `handoff-matrix`, `workers`, `streams`, `capacity`, `burst`, `route`,
`handoff`, `contention`, `tail`, `dispatched == completed == iterations * burst`, `samples ==
iterations` and ordered percentiles; for `native-sync`, `family`, `path` (`public` or `c-direct`),
`case`, `waiters`, `completed == iterations`, `samples == iterations` and ordered percentiles; for
`machine-fastpath`, `operator` (`spawn|select|channel|timer`), `mode` (`async|cps|direct`),
`completed == iterations`, `samples == iterations` and ordered percentiles.
Every failure class (missing/extra/reordered/duplicate key, empty value, non-numeric numeric or
percentile field, enum token mismatch, knob/count/percentile mismatch) exits 1 with a stderr
diagnostic naming the scenario, mode, repeat and key defect; no validator checks duration
magnitudes. `--perf-stat` applies the shared sidecar grammar below. Exit codes: `0` every expected
record was produced and validated; `1` an executable invocation failed, or a record was missing,
extra or malformed; `2` bad argument, invalid knob, build/helper build failure or pinning setup
failure.

Records are printed, compared and reported with device, load and commit; no duration, percentile or
ratio threshold is asserted anywhere in this protocol or its drivers.

## `perfstat|` sidecar

Shared by `bench/runtime.sh` and `bench/dispatch.sh` when `--perf-stat` is set.
`--perf-stat-mode <auto|hardware|software>` (env `BENCH_PERF_STAT_MODE` for `runtime.sh`,
`BENCH_DISPATCH_PERF_STAT_MODE` for `dispatch.sh`; default `auto`) chooses which counter path the
driver tries. An invalid mode value (CLI or environment) exits 2 with a diagnostic naming the
accepted values; an explicit `--perf-stat-mode` without `--perf-stat` (or the environment enable
`BENCH_PERF_STAT=1` / `BENCH_DISPATCH_PERF_STAT=1`) exits 2 with `--perf-stat-mode requires
--perf-stat`. The environment mode is still validated for spelling when perfstat is disabled, where
it has no effect.

Each driver resolves the mode with a bounded preflight (`timeout 10`, or a direct call when `timeout`
is unavailable). `command -v perf` failing gives `reason=perf-not-found` in every mode. Otherwise the
hardware probe is `perf stat -e cycles -x, -- true` and the software probe is
`perf stat -e task-clock,context-switches,page-faults -x, -- true`. A failed probe whose stderr
matches `permission|not permitted|paranoid|not allowed|operation not allowed|access denied|denied`
(case-insensitive) is classified `perf-refused`; any other nonzero probe is `perf-failed`.

Mode resolution:

| mode | probes and outcome |
| --- | --- |
| `hardware` | hardware probe only; success uses the hardware path, failure emits `status=unavailable` with the probe's reason |
| `software` | software probe only; success uses the software path, failure emits `status=unavailable` with the probe's reason |
| `auto` | hardware probe first; success uses the hardware path; refusal emits `status=unavailable\|reason=perf-refused` with no software fallback; any other failure runs the software probe, whose success uses the software path and whose failure emits `status=unavailable` with its reason (`perf-refused` or `perf-failed`) |

On the hardware path each child runs under
`perf stat -e cycles,instructions,context-switches,page-faults -x, -o <tmp> -- <child>` with the
driver's CPU pinning and optional `/usr/bin/time` RSS wrapper. On the software path each child runs
under `perf stat -e task-clock,context-switches,page-faults -x, -o <tmp> -- <child>` with the same
pinning and RSS wrapper. `rssKb` is the best-effort `/usr/bin/time -f __RSS__%M` reading when
`/usr/bin/time` exists (hence `rssKb=na` when it does not), not a perf event.

The event parsers accept CSV event tokens equal to the event name or beginning with `name:` (for
example `cycles:u`, `task-clock:u`). The hardware parser requires all four integer counts (`cycles`,
`instructions`, `context-switches`, `page-faults`); a missing or unparseable counter emits
`status=unavailable|reason=perf-failed` with every counter field `na`. The software parser reads
`task-clock`, `context-switches` and `page-faults`: the `task-clock` value must be a non-negative
decimal matching `^[0-9]+(\.[0-9]+)?$` (perf's `msec` value, emitted verbatim as `taskClockMs`), and
`context-switches` and `page-faults` must be non-negative integers. Any missing or invalid software
counter emits `status=unavailable|reason=perf-failed` with every counter field `na`; no value is
fabricated.

One sidecar line is emitted per successful child invocation, in exact order:

```
perfstat|protocol=1|repeat=<R>|scenario=<s>|mode=<m>|status=ok|cycles=<N>|instructions=<N>|contextSwitches=<N>|pageFaults=<N>|rssKb=<N|na>|command=<sanitized>
perfstat|protocol=1|repeat=<R>|scenario=<s>|mode=<m>|status=software|cycles=na|instructions=na|taskClockMs=<decimal>|contextSwitches=<N>|pageFaults=<N>|rssKb=<N|na>|command=<sanitized>
perfstat|protocol=1|repeat=<R>|scenario=<s>|mode=<m>|status=unavailable|reason=<perf-not-found|perf-refused|perf-failed>|cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na|command=<sanitized>
```

`mode=` remains the scenario mode (`async`, `cps`, `vm`, or `direct` where applicable), never the
perfstat mode. Software lines explicitly report `cycles=na` and `instructions=na` as non-claims of
unavailable hardware counters. The hardware and `status=unavailable` grammars are unchanged from
earlier campaigns. `command` is the sanitized child invocation (`|` replaced by `/`, CR/LF by
spaces). Sidecar lines are appended to `--perf-stat-out <path>` when given, otherwise written to
stderr; stdout stays records-only. `status=unavailable` (perf missing, preflight refused for
permission/paranoid, no usable probe in the selected mode, or counter parse failure) never changes
the driver exit code and never suppresses a `BENCH-RECORD`. On a host whose `perf` exposes no
supported `cycles`/`instructions` PMU events (for example a VM where the hardware probe reports
`Error: No supported events found. The cycles:u event is not supported.` and the software probe
succeeds), `auto` uses the software path and emits `status=software` lines, `hardware` emits
`status=unavailable|reason=perf-failed` with every counter field `na`, and `software` emits
`status=software`. When `/usr/bin/time` is absent, `rssKb=na`.

## Dependent-shaped workload records

Dependent-shaped workload benchmarks consume BENCH-RECORD (`protocol=1`) as defined here: workload
records use the same `bench|` prefix, required fields and required key order, may append documented
scenario-specific `key=value` fields after `loadAfter`, and use the same host metadata, load, wall/CPU
and repeat conventions. A workload executable and its driver may extend the scenario set; they do not
change the meaning or order of the required fields defined here.

The dependent-shape producer is `perfWorkloads` (`lake exe perfWorkloads`), with driver
`bench/workloads.sh`. Only mode `cps` is supported. One invocation runs one shape once and prints one
`bench|...` line; `wallNs` covers the exchange/cycle span (for `pinned-serve`, through client close
and the route task's drain return) and `nsPerOp` is `wallNs / iterations`.

### Workload scenario table

Canonical order (the order of `--list-scenarios` and of `bench/workloads.sh --scenario all`):

| scenario | modes | shape | iterations N means |
| --- | --- | --- | --- |
| `pinned-serve` | `cps` | Pinned-group serve loop through public `Runtime.serveGroupCarriersWithReport` (finite accept count, handoff fallback, loopback ephemeral port, `Policy.settle` drain) with a fixed 8-byte request/reply echo handler over `Runtime.PinnedConn.recv`/`send`, `C` concurrent public TCP clients, and `R` refused connect probes after the route has returned and closed its listeners. | N request-reply exchanges |
| `mailbox-loop` | `cps` | Public `Runtime.ParkedLane.Home.new`/`offer`/`close`, `ParkedLane.attach`, `ParkedLane.Ticket.await`, `ParkedLane.Step.continue` and `ParkedLane.Lane.awaitExit` in a runtime step context; offers are `N` cycles in batches of at most `mailboxCapacity`, awaiting each batch's tickets before the next batch. | N Home offer/ticket cycles |
| `tcp-framed` | `cps` | Public `LeanIn.Net.Tcp.listener` (bind, sockName, accept, close) over `Runtime.Listener`/`Conn` and public `LeanIn.Net.Tcp` client `connect`/`send`/`recv`/`close`, exchanging 4-byte big-endian length-prefixed frames carrying `frameBytes` payload bytes over `C` connections. | N framed exchanges |

### Optional record fields

Optional fields follow `loadAfter` in the exact documented order below and never replace or reorder
the required fields. Keys are unique; values contain no `|` or newline; every optional value is decimal
except `drainKind=closed`.

| scenario | optional fields, in order | meanings |
| --- | --- | --- |
| `pinned-serve` | `serveWorkers`, `serveConnections`, `serveRefused`, `accepted`, `served`, `refused`, `settled`, `cancelRequested`, `cancelFailures`, `drainKind` | `serveWorkers` / `serveConnections` / `serveRefused` are the selected scaling inputs; `accepted` is the group drain report's accepted count; `served` is the completed handler body count; `refused` is the failed post-close connect probe count; `settled`, `cancelRequested`, `cancelFailures` and `drainKind` are the `Policy.settle` drain report (`drainKind=closed`). |
| `mailbox-loop` | `mailboxCapacity` | Selected `ParkedLane.Home` capacity/batch depth; offers are batched up to this many in flight, awaiting each batch's tickets before the next. |
| `tcp-framed` | `connections`, `frameBytes` | Selected connection count and frame payload byte count. |

### `perfWorkloads` CLI

```
perfWorkloads --scenario <pinned-serve|mailbox-loop|tcp-framed> --mode cps [options]
perfWorkloads --list-scenarios
perfWorkloads --help
```

`--scenario` and `--mode` are required unless `--list-scenarios` or `--help` is used. `--iterations`
defaults to 1000 (positive); `--repeat` defaults to 1 (positive; a record label, not a loop count);
`--commit` overrides git commit detection (nonempty). Shape knobs: `--serve-workers <P>` in `1..256`
(default 2), `--serve-connections <C>` positive (default 2) and `N >= C` for `pinned-serve`;
`--serve-refused <R>` nonnegative (default 1); `--mailbox-capacity <K>` positive (default 1);
`--tcp-connections <C>` positive (default 1) and `N >= C` for `tcp-framed`; `--tcp-frame-bytes <B>` in
`1..4294967295` (default 64). `--list-scenarios` prints one
`scenario|<name>|modes=cps|description=<text>` line per shape in canonical order; `--help` prints
usage. Exit codes: `0` record printed; `1` scenario runtime or verification failure; `2` bad argument,
invalid knob, unsupported mode, unreadable host metadata or setup failure. The intermittent
`pinned-serve` setup failure `Io.Listener.abortAccept: the listener's accept side was not stopped
(native status 0)` was observed in the recorded `88d4b13` campaign (3 of 13 pinned-serve invocations)
and is fixed in #207 on `release/0.21.0`; it is historical campaign context, not a current contract
caveat. On exit 1 or 2 no record is printed and the diagnostic goes to stderr.

### Driver `bench/workloads.sh`

From the repository root:

```bash
nix develop -c bash bench/workloads.sh [options]
```

Options and environment equivalents (CLI overrides the environment):

| option | env | default | meaning |
| --- | --- | --- | --- |
| `--scenario <pinned-serve\|mailbox-loop\|tcp-framed\|all>` | `BENCH_WORKLOAD_SCENARIO` | `all` | scenario selection, run in canonical order |
| `--mode <cps>` | `BENCH_WORKLOAD_MODE` | `cps` | mode passed to the executable (only `cps`) |
| `--iterations <N>` | `BENCH_WORKLOAD_ITERATIONS` | `1000` | iterations per invocation (positive) |
| `--repeats <N>` | `BENCH_WORKLOAD_REPEATS` | `1` | repeated invocations per scenario, labelled `repeat=1..N` |
| `--pin-cpus <csv\|first\|none>` | `BENCH_WORKLOAD_PIN_CPUS` | `first` | CPU affinity for each invocation |
| `--binary <path>` | `BENCH_WORKLOAD_BINARY` | `.lake/build/bin/perfWorkloads` | executable path (relative resolves from repo root) |
| `--build` | `BENCH_WORKLOAD_BUILD=1` | off | force `nix develop -c lake build perfWorkloads` (env accepts `0` or `1`; empty means `0`) |
| `--serve-workers <P>` | `BENCH_SERVE_WORKERS` | `2` | pinned-serve carrier/executor workers, `1..256` |
| `--serve-connections <C>` | `BENCH_SERVE_CONNECTIONS` | `2` | pinned-serve client connections, positive, `iterations >= C` |
| `--serve-refused <R>` | `BENCH_SERVE_REFUSED` | `1` | pinned-serve post-close refused connect probes, `>= 0` |
| `--mailbox-capacity <K>` | `BENCH_MAILBOX_CAPACITY` | `1` | mailbox-loop `ParkedLane.Home` capacity/batch depth, `>= 1` |
| `--tcp-connections <C>` | `BENCH_TCP_CONNECTIONS` | `1` | tcp-framed connections, positive, `iterations >= C` |
| `--tcp-frame-bytes <B>` | `BENCH_TCP_FRAME_BYTES` | `64` | tcp-framed frame payload bytes, `1..4294967295` |
| `--list` | — | — | print the scenario list (same lines as `perfWorkloads --list-scenarios`) and exit 0 |
| `--help` | — | — | print driver usage and exit 0 |

`--pin-cpus` accepts `none`, `first` (first CPU from `Cpus_allowed_list` in `/proc/self/status`) or an
explicit CPU list/ranges for `taskset -c`; with a non-`none` pin, missing `taskset` or a refused pin
preflight is a setup error (exit 2). The driver prepends `<repo-root>/.lake/build/lib` to
`LD_LIBRARY_PATH` for every child (preserving any existing value and leaving the caller's environment
unchanged). If the binary is missing or not executable, or `--build`/`BENCH_WORKLOAD_BUILD=1` is set,
it runs `nix develop -c lake build perfWorkloads` with build output on stderr; the binary must exist
and be executable afterwards. Only record lines and `--list`/`--help` text go to stdout; progress,
build output and diagnostics go to stderr.

Selection order: each selected scenario in canonical order (`pinned-serve`, `mailbox-loop`,
`tcp-framed`), for each repeat `1..N`. Before running, the driver validates every argument and knob:
iterations/repeats/connection/capacity/frame values positive or bounded as above, `pinned-serve`
`iterations >= serve_connections`, `tcp-framed` `iterations >= tcp_connections`, known scenario and
`cps` mode; any bad value is exit 2.

Record validation: each invocation must exit 0, print exactly one line, and satisfy the required
`bench|...` grammar, required key order, uniqueness and value consistency (`protocol=1`, matching
scenario, mode, repeat and iterations, numeric required fields), and the exact scenario optional keys
in their documented order with values matching the selected knobs:
`pinned-serve` expects `serveWorkers`, `serveConnections`, `serveRefused` equal to the knobs,
`accepted == served == settled == serveConnections`, `refused == serveRefused`,
`cancelRequested == cancelFailures == 0`, `drainKind == closed`; `mailbox-loop` expects
`mailboxCapacity`; `tcp-framed` expects `connections`, `frameBytes`. Any mismatch or nonzero child
status is exit 1.

Exit codes: `0` every expected record was produced and validated; `1` an executable invocation
failed, or a record was missing, extra or malformed; `2` bad argument, invalid knob, invalid
`BENCH_WORKLOAD_BUILD`, build failure or pinning setup failure.

## Echo calibration records (`bench/run.sh`)

`bench/run.sh` is the standing external echo-calibration instrument. It is **not** a `BENCH-RECORD`
producer: it emits its own line grammar below. Usage:

```bash
nix develop -c bash bench/run.sh [--client compiled|python]
nix develop -c bash bench/run.sh --server-host HOST [--client compiled|python]
nix develop -c bash bench/run.sh --serve [--bind-host HOST]
nix develop -c bash bench/run.sh --suite executor [--peer-carriers CSV] [--iterations N]
```

- **Local mode** (default, no `--serve`/`--server-host`): launches and kills one peer per arm per
  cycle on the selected `--bind-host` (default `127.0.0.1`), with `topology=local`. LeanIn arms are
  `bench/echo-lean <port> <mode> --bind-host <bindHost> --workers <lean-workers>` (the `defuncEcho`
  executable) for modes `async`, `cps` and `vm`; the Node arm is `node bench/echo-node.js <port>
  <bindHost>` (`workers=1`, `carriers=1`); the Tokio arm is `bench/echo-tokio/target/release/echo-tokio
  --flavor <tokio-flavor> --workers <tokio-workers> <port> <bindHost>` (`workers=carriers=<tokio-workers>`;
  Tokio version detected and reported, default string `1.54.2`); the client-ceiling arm is
  `bench/echo-client --serve <bindHost> <port>` (`workers=1`, `carriers=1`, the compiled client against
  itself as a control, not a target). Each cycle `c = 1..ROUNDS` selects LeanIn mode `MODES[(c-1) % 3]`
  cycling `async`, `cps`, `vm`, runs arm A (LeanIn), then B (Node), then C (Tokio), then D
  (client-ceiling), each with the selected load client (`bench/echo-client` or
  `bench/echo-client.py`). `connect_host` derives `127.0.0.1` from `0.0.0.0`, `::1` from `::`/`[::]`
  and otherwise uses the bind host.
- **`--client compiled|python`** (default `compiled`; env `CLIENT`, flag overrides) selects the load
  client. In compiled mode the helper builds `bench/echo-client` from `echo-client.rs` with `rustc -O`
  when missing or `BUILD=1`; in python mode it needs `python3`.
- **`--server-host HOST`** (env `SERVER_HOST`): external load-generator mode with `topology=two-worker`.
  It launches no servers, performs no local peer build and no local Node check/observation (`node=` is
  reported as `unobserved`); it only needs the selected load client and detects the Tokio version if
  the binary exists. The selected client connects to `HOST` and the server peer is expected to listen
  there.
- **`--serve`** (with optional `--bind-host HOST`, default `0.0.0.0`; env `BIND_HOST`): server-only
  mode. It validates Node is present (major >= 18), ports are free, and `defuncEcho` / compiled
  client / Tokio peer exist (building on demand or `BUILD=1`), starts all six peers — LeanIn `async`,
  `cps`, `vm`, Node, Tokio and client-ceiling — and waits until `SIGTERM`/`SIGINT`, printing one
  `serve|` line when ready. Every peer, including LeanIn's `defuncEcho`, receives `--bind-host <bind>`
  (LeanIn also receives `--workers <lean-workers>`); `--serve` records `topology=two-worker`.
  `--serve` and `--server-host` together are a bad argument (exit 2).
- **`--suite echo|executor`** (default `echo`; env `SUITE`) selects the echo calibration suite or the
  matched-worker peer executor suite (`--suite executor`, documented below). `--lean-workers N`
  (env `LEAN_WORKERS`, default 1, `1..64`) sets the LeanIn `defuncEcho` carrier/worker count;
  `--tokio-flavor current_thread|multi_thread` (env `TOKIO_FLAVOR`, default `multi_thread`) and
  `--tokio-workers N` (env `TOKIO_WORKERS`, default 1, `1..64`; `current_thread` requires `N=1`) set
  the Tokio peer; `--peer-carriers CSV` (env `PEER_CARRIERS`, default `1,2,4,8`, each `1..64`) and
  `--iterations N` (env `ITERATIONS`, default 1000) configure the executor suite. `--bind-host` sets
  the local bind host (default `127.0.0.1`; `--serve` default `0.0.0.0`).
- Environment knobs: `ROUNDS` (cycles, default 3), `CONNS` (8), `REQS` (10 000),
  `PAYLOAD` (1024 bytes), `BUILD` (0), `CLIENT_TIMEOUT` (120 s), `NODE_KILL` (0; `1` is a
  contract self-check that kills the first Node server once it listens, forcing the unpaired-run
  failure path in local mode), ports `LEAN_PORT` 8391, `NODE_PORT` 8392, `TOKIO_PORT` 8393,
  `CEILING_PORT` 8394, `LEAN_CPS_PORT` 8395, `LEAN_VM_PORT` 8396, and the suite knobs `SUITE`,
  `LEAN_WORKERS`, `TOKIO_FLAVOR`, `TOKIO_WORKERS`, `PEER_CARRIERS`, `ITERATIONS`. Port values must be
  1..65535 and distinct; `ROUNDS`, `CONNS`, `REQS`, `PAYLOAD`, `ITERATIONS`, `LEAN_WORKERS`,
  `TOKIO_WORKERS` and every `PEER_CARRIERS` value must be positive and within their ranges.

### Echo peer CLIs and `defuncEcho` bind-host/workers policy

- **`bench/echo-lean <port> <mode> [--bind-host HOST] [--workers N]`** defaults to `127.0.0.1` and
  `1`, accepts modes `async|cps|vm`, validates the bind host and workers `1..64` (exit 2 otherwise),
  passes both flags to `defuncEcho`, and prints
  `lean-serve|port=<p>|mode=<m>|bindHost=<h>|workers=<N>|carriers=<N>|commit=<sha>` to stderr. It uses
  `.lake/build/bin/defuncEcho` when present and builds it only when `BUILD=1`; otherwise a missing
  binary is exit 2.
- **`echo-tokio`** (`bench/echo-tokio/target/release/echo-tokio`) takes
  `[--flavor current_thread|multi_thread] [--workers N] <port> [bind-host]` with defaults
  `multi_thread`, `1`, `127.0.0.1`; `current_thread` rejects `workers != 1`, workers are `1..64`, and
  `--version` is unchanged.
- **`node bench/echo-node.js <port> [bind-host]`** serves echo (`workers=1`, `carriers=1`),
  with bind-host default `127.0.0.1`; its benchmark mode is
  `node bench/echo-node.js --bench --shape <spawn-join|channel|timer> --iterations N`.
- **`defuncEcho [port] [mode] [--bind-host HOST] [--workers N]`** keeps the existing positional
  `[port] [mode]` form (defaults `8080`, `cps`) and modes byte-compatible; `--help` prints usage and
  exits 0; an unknown option or invalid value exits 2 with a stderr diagnostic; `--workers` is
  `1..64`. Bind policy (`--bind-host` default `127.0.0.1`):

| `--bind-host` | `Runtime.Listener.bind` address | dualStack |
| --- | --- | --- |
| `127.0.0.1` (default) | `Runtime.loopback port` (IPv4 loopback) | false |
| `::1` | IPv6 `::1`, port | false |
| `::ffff:127.0.0.1` | IPv6 v4-mapped loopback, port | false |
| `::` or `[::]` | IPv6 wildcard `::`, port | true |
| `0.0.0.0` | maps to IPv6 wildcard `::`, port | true |

Any other host exits 2 with a diagnostic naming the accepted set and the `0.0.0.0` → `::` mapping.
`Runtime.Listener.bind` admits only loopback addresses by default and `::` only with `dualStack=true`;
IPv4 wildcard is refused by `Listener.bind`, so `0.0.0.0` is mapped explicitly. Workers policy:
`--workers 1` keeps the existing single-loop path — bind the listener on the calling thread,
`Sched.Executor.new Task.Item 256 1`, and run the existing accept loop through `Runtime.run` with no
extra carrier. `--workers N` (`N >= 2`) creates the executor with `N` workers, then runs
`Runtime.runCarriers e N` with a program that binds the listener inside the carrier run and serves
through `Runtime.serveForeverShared hooks e l body`, where `body` is the per-connection mode dispatch;
accepted connection bodies are spawned on the shared inject so any of the `N` carriers may take them,
and the program runs until process termination. `defuncEcho` does not print to stdout except the
existing `sc23|` records in the `parentT` mode.

### Line grammar

Every line goes to stdout, except `setup-error|...`, `forced-kill|...`, `skipped|...`,
`exec-failure|...` and `contract-failure|...` diagnostics which go to stderr. Fields are
`|`-separated; values are sanitized of `|` if printed in diagnostics (`detail`, logs).

- **`order|`** — one line announcing the cycle order. Local full mode prints
  `order|A/B/C/D/A/B/C/D/...|<a1=lean-async,b1=node,c1=tokio,d1=ceiling,a2=lean-cps,...>` with one
  `A/B/C/D` group and four `key=arm` names per cycle. Node-missing local mode prints
  `order|leanin-only|<m1=lean-<mode>,...>`.
- **`session|`** — one line per arm session:
  `session|i=<cycle>|arm=<A|B|C|D>|mode=<async|cps|vm|node|tokio|ceiling>|peer=<leanin|node|tokio|ceiling>|client=<compiled|python>|workers=<N>|carriers=<N>|bindHost=<host>|topology=<local|two-worker>|rounds=<CONNS*REQS>|rps=<float>|loadBefore=<1 5 15>|loadAfter=<1 5 15>`.
  The load triplet is space-separated (from `/proc/loadavg` first three fields). `workers`/`carriers`
  are the arm's configured worker/carrier count (LeanIn `--lean-workers`, Tokio `--tokio-workers`,
  Node/ceiling `1`); `topology=local` when server and client are same-host loopback, and
  `topology=two-worker` when `--serve`/`--server-host` place server peer and load client on separate
  workers/hosts (it labels the topology, including a same-host loopback `--serve`/`--server-host`
  run). An incomplete session prints
  `session|i=...|arm=...|mode=...|peer=...|client=...|workers=<N>|carriers=<N>|bindHost=<host>|topology=<local|two-worker>|status=incomplete|rounds=<n>|rps=0|loadBefore=...|loadAfter=...|detail=<...>`
  where `detail` carries `ready=`, `clientStatus=`, `expectedRounds=`, `observedClientRounds=`,
  `clientLine=`, and optional sanitized `clientErr=`/`serverLog=`; an incomplete session is also a
  `contract-failure|...` on stderr and exit 1 at the end.
- **`pair|`** — one line per pair whose two arms both completed and whose mode matches. Node:
  `pair|i=<cycle>|mode=<mode>|leaninRps=<rps>|nodeRps=<rps>|ratio=<3dp>|leanWorkers=<N>|leanCarriers=<N>|peerWorkers=<N>|peerCarriers=<N>|bindHost=<host>|topology=<local|two-worker>`.
  Tokio replaces `nodeRps` with `tokioRps` and reports the Tokio peer's workers/carriers. Ceiling:
  `pair|i=<cycle>|mode=<mode>|control=client-ceiling|leaninRps=<rps>|ceilingRps=<rps>|ratio=<3dp>|leanWorkers=<N>|leanCarriers=<N>|peerWorkers=1|peerCarriers=1|bindHost=<host>|topology=<local|two-worker>`.
  `ratio` is peer/LeanIn computed from that cycle's own `rps` values (`%.3f`), never across
  invocations. An unpaired cycle adds `contract-failure|...` on stderr and failure exit 1.
- **`summary|`** — after the cycles:
  `summary|commit=<short-sha>|node=<version|absent|unobserved>|kernel=<release>|tokio=<version>|client=<compiled|python>|serverHost=<host|127.0.0.1>|leanWorkers=<N>|leanCarriers=<N>|tokioFlavor=<current_thread|multi_thread>|tokioWorkers=<N>|nodeWorkers=1|bindHost=<host>|topology=<local|two-worker>|cores=<N>|pinning=<list>|cpuPlatform=<model>`,
  then `summary|order=<same order literal>`, then for each mode in `async`, `cps`, `vm`:
  `summary|mode=<m>|pairs=<n>|leaninMinRps=<min>|nodeMinRps=<min>`; the tokio peer
  `summary|mode=<m>|peer=tokio|pairs=<n>|leaninMinRps=<min>|tokioMinRps=<min>`; and the ceiling peer
  `summary|mode=<m>|peer=ceiling|pairs=<n>|leaninMinRps=<min>|ceilingMinRps=<min>`. With zero pairs a
  row prints `pairs=0|...MinRps=na`. Per-mode minima rows are selections, not ratios.
- **`serve|`** — from `--serve` mode once all six peers listen:
  `serve|host=<bind>|ports=<LEAN_PORT>,<LEAN_CPS_PORT>,<LEAN_VM_PORT>,<NODE_PORT>,<TOKIO_PORT>,<CEILING_PORT>|commit=<short-sha>|leanWorkers=<N>|leanCarriers=<N>|tokioFlavor=<current_thread|multi_thread>|tokioWorkers=<N>|nodeWorkers=1|bindHost=<bind>|topology=two-worker`
  (the ports are the actual port numbers in that peer order: async, cps, vm, node, tokio, ceiling).
- **`blocked|`** — when local Node is missing or older than 18, stdout carries
  `blocked|node-missing|need=node>=18|observed=<node|absent>`; only LeanIn sessions run, the summary
  reports `node=absent` and zero-pair rows, and in that no-failure case the script prints
  `record|status=single-sided|reason=node-missing` and exits 0.
- **`record|`** — the single-sided no-Node fallback terminator above; the normal paired path prints no
  `record|` line.
- Setup failures print `setup-error|<kind>|...` to stderr and exit 2 (bad argument, bad parameters,
  duplicate or invalid ports, missing tool/binary, build failure, port in use, serve start failure).
  A nonzero exit is reserved for setup/contract failure; records are printed, never asserted. On
  `SIGINT`/`SIGTERM`/`HUP` the cleanup trap kills active/serve peers and exits 130.

### Matched-worker peer executor suite (`--suite executor`)

`bench/run.sh --suite executor` interleaves LeanIn, Tokio and Node executor rows for the six shapes
in order `spawn-join`, `cross-worker-wake`, `channel`, `mutex`, `semaphore`, `timer` at each selected
carrier count `P` from `--peer-carriers`, with iterations per shape/peer from `--iterations`. It emits
no echo `order|`/`summary|` lines; stdout carries `exec|`, `execpair|` and `execsummary|` rows, and
skip/failure diagnostics go to stderr. The Tokio and Node peer binaries print one `peer|` line:

```
peer|shape=<...>|flavor=<...>|workers=<N>|carriers=<N>|iterations=<N>|wallNs=<N>|nsPerOp=<N>
```

- LeanIn runs `perfBench --scenario <shape> --mode cps --iterations N --carriers P --latency` and is
  reported as `flavor=cps`, `workers=P`, `carriers=P`, with `p50Ns`/`p99Ns`/`p999Ns` from the record.
- Tokio runs `tokio-exec --shape <shape> --flavor <f> --workers P --iterations N` as
  `flavor=current_thread` or `flavor=multi_thread`, `workers=P`, `carriers=P`. `current_thread` is a
  single-thread runtime, so it runs only at `P=1` (`workers=1`, `carriers=1`); at `P>1` it is skipped
  with `skipped|peer=tokio|flavor=current_thread|shape=<shape>|carriers=<P>|reason=carrier-count-unsupported`.
- Node runs `node bench/echo-node.js --bench --shape <shape> --iterations N` as
  `flavor=single_thread`, `workers=1`, `carriers=1`, on meaningful shapes `spawn-join`, `channel` and
  `timer` only; it runs only at `P=1`. At `P>1` it is skipped with
  `reason=carrier-count-unsupported`; on unsupported shapes at `P=1` it is skipped with
  `reason=shape-unsupported`; when Node is absent it is skipped with `reason=node-missing`.
- `cross-worker-wake` requires `P>=2`: at `P=1`, LeanIn, Tokio (`current_thread` and `multi_thread`)
  and Node are all skipped with `reason=carrier-count-unsupported` and no row is emitted for that
  shape at that carrier count.
- Matched carrier-count rule: a peer runs only at a carrier count its runtime actually has, and
  every row reports its real `workers`/`carriers`. Each peer line is checked for exact shape, flavor,
  workers, carriers, iterations and numeric `nsPerOp` before a row is emitted; a failure produces
  `exec-failure|...` on stderr and exit 1.
- Row grammars (fields in order):

```
exec|i=<cycle>|shape=<...>|peer=<leanin|tokio|node>|flavor=<cps|current_thread|multi_thread|single_thread>|workers=<N>|carriers=<N>|iterations=<N>|nsPerOp=<N>|p50Ns=<N|na>|p99Ns=<N|na>|p999Ns=<N|na>|loadBefore=<1 5 15>|loadAfter=<1 5 15>
execpair|i=<cycle>|shape=<...>|peer=<tokio|node>|flavor=<...>|leaninWorkers=<N>|leaninCarriers=<N>|peerWorkers=<N>|peerCarriers=<N>|leaninNsPerOp=<N>|peerNsPerOp=<N>|ratio=<3dp>|topology=local
execsummary|commit=<short-sha>|kernel=<release>|cpuPlatform=<model>|cores=<N>|pinning=<list>|node=<version|absent>|tokio=<version>|clientTopology=local|peer=<tokio|node>|flavor=<...>|workers=<N>|carriers=<N>|minLeaninNsPerOp=<N|na>|minPeerNsPerOp=<N|na>
```

  `exec|` rows carry `p50Ns`/`p99Ns`/`p999Ns` for LeanIn and `na` for peers without samples; load is
  space-separated like the echo rows. `execpair|i=` uses the same cycle index as the LeanIn `exec|`
  row it pairs and its `ratio` is same-cycle peer/LeanIn (never cross-invocation); rows are emitted
  only when both sides succeeded and the shape is pairable. `execsummary|` minima are selections
  across pairs, not ratios; one row is emitted per `(peer, flavor, workers, carriers)` summary key.
- Timer clock mismatch: LeanIn `perfBench --scenario timer` uses the virtual `HarnessClock` with no
  live wait, while Tokio and Node use live ~1 ms timers. `exec|` rows for `timer` are emitted for all
  peers, but no `timer` `execpair|` row is emitted and the emitter prints one stderr note per
  peer/flavor: `skipped|shape=timer|peer=<peer>|flavor=<flavor>|reason=timer-clock-mismatch`; timer is
  excluded from `execsummary|` minima. LeanIn single-driver shapes (`spawn-join`, `channel`, `mutex`,
  `semaphore`, `timer`) construct the executor with `P` carriers and drive the measured loop through
  one `Runtime.run` call, so their `carriers=P` records the configured executor width while the
  Tokio `workers=carriers=P` records the multi-thread runtime worker count.

Limits: one shape (loopback echo, depth-1 ping-pong, configured connections/rounds/payload), one
machine per invocation, one client workload shared by every arm. The client-ceiling arm is a control
for the load client's own ceiling, not a server target. The compiled client bounds what server-side
differences can resolve; the summary minima are selections across pairs, while only the `pair|`
ratios are same-invocation ratios. `--server-host` does not observe the Node version or run local
builds; `BENCH-RECORD`'s slash-separated load format does not apply to echo `session|` lines or
executor `exec|` lines, which use the space-separated `/proc/loadavg` triplet. Executor `execpair|`
ratios are same-cycle comparisons, not cross-invocation ratios, and `timer` produces no ratio rows.

## Baseline campaign artifacts

A recorded baseline campaign ships its raw streams and metadata sidecar under `bench/results/`:

- `runtime-<short-sha>.txt` — `bench/runtime.sh` `BENCH-RECORD` lines (calibration first, then
  selected scenarios × modes × repeats; when a `--perf-stat` wrapped invocation runs, its repeat=1
  stdout records are included in the stream and documented by the sidecar).
- `dispatch-<short-sha>.txt` — `bench/dispatch.sh` `BENCH-RECORD` lines for `dispatch` and the
  `lifecycle-*` scenarios with the documented optional fields (including repeat=1 stdout records
  from any `--perf-stat` wrapped invocation).
- `handoff-dispatch-<short-sha>.txt` — `bench/dispatch.sh` `BENCH-RECORD` lines for
  `handoff-dispatch` rows with the documented optional fields.
- `handoff-matrix-<short-sha>.txt` — `bench/dispatch.sh` `BENCH-RECORD` lines for `handoff-matrix`
  rows with the documented optional fields.
- `native-sync-<short-sha>.txt` — `bench/dispatch.sh` `BENCH-RECORD` lines for `native-sync` rows
  (paired public/c-direct records when `--native-path both` is selected) with the documented optional
  fields.
- `workloads-<short-sha>.txt` — `bench/workloads.sh` `BENCH-RECORD` lines with the documented optional
  fields.
- `echo-<short-sha>.txt` — `bench/run.sh` echo `order|`/`session|`/`pair|`/`summary|` lines (and
  `serve|`/`blocked|`/`record|` where applicable), plus matched-worker executor suite `exec|`/
  `execpair|`/`execsummary|` lines when that suite ran.
- `perfstat-<short-sha>.txt` — `perfstat|` sidecar lines from `--perf-stat` invocations (one line per
  wrapped child: either `status=ok` hardware counters, `status=software` with `taskClockMs`,
  `contextSwitches`, `pageFaults` and `cycles=na|instructions=na`, or
  `status=unavailable|reason=...` with every counter field `na`; a host without supported PMU
  `cycles`/`instructions` events reports `status=software` in `auto` mode or
  `status=unavailable|reason=perf-failed` in `hardware` mode).
- `profile-<target>.txt` — perf/profile summary files: target header, exact command, sample count and
  top self-time symbols; these are not `BENCH-RECORD` lines and their shares are not paired ratios.
- `campaign-<short-sha>.md` — the metadata sidecar for the campaign: measured full commit and date,
  worker name and zone (or the local host when no cloud worker was used), machine shape (vCPU/memory
  or local online CPUs), CPU platform, kernel, OS, online CPUs, exact commands, load ranges, observed
  setup issues/flakes, worker binary setup, setup limits (including unavailable perf counters or a
  same-host two-step echo topology) and the file index. `BENCH-RECORD`
  carries `cores`, `pinning`, `kernel`, `cpuPlatform`, `loadBefore`/`loadAfter` and `commit`, but has
  no worker-name, zone or machine-shape field, so the sidecar is the provenance source for those.
  Raw `perf.data` files are not part of `bench/results/` unless the campaign sidecar says they are
  shipped; the shipped profile files are summaries.

Local shared-host instrument smoke records use distinct `smoke-` names so they are not read as
fixed-worker campaign records: `smoke-runtime-<short-sha>.txt` (`bench/runtime.sh` records),
`smoke-dispatch-<short-sha>.txt` (`bench/dispatch.sh` records), `smoke-echo-<short-sha>.txt`
(`bench/run.sh` echo and/or executor lines), `smoke-perfstat-<short-sha>.txt` (`perfstat|` sidecar
lines), and the sidecar `campaign-smoke-<short-sha>.md` with host/device provenance, exact commands,
load ranges, setup notes and limits. Smoke records are instrument checks on a shared host, not a
fixed-worker campaign.

The v0.20.0 example is `bench/results/campaign-88d4b13.md` together with `runtime-88d4b13.txt`,
`workloads-88d4b13.txt`, `echo-88d4b13.txt` and the thirteen `profile-*.txt` files, measured on
`88d4b1332c64fe48ab61c18a8dd114c243a4d61e`. The 0.21.0 fixed-worker example is
`bench/results/campaign-b4c4a0a.md` with `runtime-b4c4a0a.txt`, `dispatch-b4c4a0a.txt`,
`echo-b4c4a0a.txt` and `perfstat-b4c4a0a.txt`, measured on
`b4c4a0a4b369ee7bf27545e5ef30a5092698b1f4`. The 0.21.0 local smoke example is
`bench/results/campaign-smoke-2780314.md` with the four `smoke-*-2780314.txt` files, measured on
`2780314539dd96202297f55e747a74e0b4edd310`. The 0.21.0 indicative handoff and native-sync
example is `bench/results/campaign-2e95c3a.md` with `handoff-dispatch-2e95c3a.txt`,
`handoff-matrix-2e95c3a.txt` and `native-sync-2e95c3a.txt`, measured on
`2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`.

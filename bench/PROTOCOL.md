# BENCH-RECORD — the runtime benchmark record protocol

`bench/PROTOCOL.md` defines the `BENCH-RECORD` interface produced by `LeanIn/Exe/PerfBench.lean`
(`lake exe perfBench` / `perfBench`) and its driver `bench/runtime.sh`. Dependent-shaped workload
benchmarks consume this protocol for their records, and the baseline campaign consumes records from
both producers. Benchmarks are instruments: records are printed, compared, and reported with their
host and commit, not asserted as test outcomes.

All scenario implementations live in the public runtime API. The timed scenario loops use no network
and no live timer wait; the `timer` shapes advance a `Runtime.HarnessClock` only. Scenario
synchronization uses event gates, except that `owner-lane` setup polls with a bounded `IO.sleep 1`
until the carrier records its owner thread id. The executable does not pin itself: CPU pinning is a
driver responsibility.

## Record grammar

A successful invocation prints exactly one line to stdout:

```
bench|protocol=1|repeat=<R>|scenario=<name>|mode=<mode>|iterations=<N>|wallNs=<N>|nsPerOp=<N>|processWallMs=<N>|processCpuUserMs=<N>|processCpuSysMs=<N>|processCpuMs=<N>|cores=<N>|pinning=<list>|commit=<sha>|kernel=<release>|cpuPlatform=<model>|loadBefore=<1/5/15>|loadAfter=<1/5/15>
```

- Prefix: the first `|`-separated token is the literal `bench`.
- Every subsequent token is `key=value`; keys are unique.
- Required fields appear in the exact order shown above. Optional scenario-specific fields, when a
  producer defines them for a future scenario, follow `loadAfter` in a documented deterministic order
  and use unique keys; they never replace or reorder the required fields.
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
| `mode` | selected mode label | `async`, `cps`, or `vm` |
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

Measurement boundaries: for the single-computation scenarios (`spawn-join`, `channel`, `mutex`,
`semaphore`, timer and `cancellation-cleanup` in their supported modes), executor/clock/channel setup is
outside the span and `IO.monoNanosNow` is read inside the computation immediately around the N-iteration
loop. `calibration` and `pinned-lane` time their direct IO loop. `cross-worker-wake`, `mailbox` and
`owner-lane` create executors, carriers, channels and gates outside the span and time the per-iteration
orchestration loop, which includes placement, synchronization and wake delivery. `timer` also advances
the virtual clock; no host time passes for the sleeps. Every scenario verifies its own observable
result (value, sent/received outcome, cleanup count, cancellation outcome, pinning of the retry on the
owner) and exits nonzero if it differs.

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

## Executable CLI

```
perfBench --scenario <name> --mode <async|cps|vm> [--iterations N] [--repeat R] [--commit <sha>]
perfBench --list-scenarios
perfBench --help
```

- One invocation runs exactly one scenario in one mode and prints exactly one `bench|...` line to
  stdout on success. `--iterations` defaults to 1000 and must be positive. `--repeat` defaults to 1,
  must be positive, and is a label recorded in the record; it is not a loop count inside the executable.
  `--commit` overrides git commit detection; an empty value is an argument error.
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
| `--list` | — | — | print the scenario/mode list (same lines as `perfBench --list-scenarios`) and exit 0 |
| `--help` | — | — | print driver usage and exit 0 |

Set at most one of `--mode`/`BENCH_MODE` and `--modes`/`BENCH_MODES`; setting both is an argument
error. `--pin-cpus` accepts `none` (leave affinity unchanged), `first` (read `Cpus_allowed_list` from
`/proc/self/status`, take its first CPU, and wrap each invocation with `taskset -c <cpu>`), or an
explicit CPU list/ranges passed to `taskset -c`. With any non-`none` pin, taskset absence or a refused
pin preflight is a setup error (exit 2). The record's `pinning` field is always the child process's
actual `Cpus_allowed_list`, so it reports what the kernel applied.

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
   `calibration`, for each selected applicable mode in canonical mode order, for each repeat `1..R`,
   the driver invokes the executable and prints its record. `--scenario all` runs every applicable
   scenario/mode pair (subject to the mode selection); unsupported pairs are skipped with a stderr note.
   If a specific scenario is selected and none of the selected modes is applicable to it, the driver
   exits 2 before emitting any record.

The driver knows the same scenario/mode applicability matrix as the executable. If a selection contains
some applicable and some unsupported pairs, the unsupported cases are reported on stderr as skipped and
do not fail the run. Each invocation must exit 0, print exactly one line, and satisfy the record grammar,
required-key order, uniqueness, required value consistency (`protocol=1`, matching scenario, mode,
repeat and iterations, numeric required fields); otherwise the driver exits 1 immediately with a
diagnostic and does not swallow the nonzero status.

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

## Dependent-shaped workload records

Dependent-shaped workload benchmarks consume BENCH-RECORD (`protocol=1`) as defined here: workload
records use the same `bench|` prefix, required fields and required key order, may append documented
scenario-specific `key=value` fields after `loadAfter`, and use the same host metadata, load, wall/CPU
and repeat conventions. A workload executable and its driver may extend the scenario set; they do not
change the meaning or order of the required fields defined here.

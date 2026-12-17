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
invalid knob, unsupported mode, unreadable host metadata or setup failure (including the observed
intermittent `pinned-serve` setup failure `Io.Listener.abortAccept: the listener's accept side was not
stopped (native status 0)`, which is a recorded campaign flake, not a contract). On exit 1 or 2 no
record is printed and the diagnostic goes to stderr.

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
```

- **Local mode** (default, no `--serve`/`--server-host`): launches and kills one peer per arm per
  cycle on loopback `127.0.0.1`. LeanIn arms are `bench/echo-lean <port> <mode>` (the `defuncEcho`
  executable) for modes `async`, `cps` and `vm`; the Node arm is `node bench/echo-node.js <port>
  127.0.0.1`; the Tokio arm is `bench/echo-tokio/target/release/echo-tokio <port> 127.0.0.1` (Tokio
  version detected and reported, default string `1.54.2`); the client-ceiling arm is
  `bench/echo-client --serve 127.0.0.1 <port>` (the compiled client against itself as a control, not a
  target). Each cycle `c = 1..ROUNDS` selects LeanIn mode `MODES[(c-1) % 3]` cycling `async`, `cps`,
  `vm`, runs arm A (LeanIn), then B (Node), then C (Tokio), then D (client-ceiling), each with the
  selected load client (`bench/echo-client` or `bench/echo-client.py`).
- **`--client compiled|python`** (default `compiled`; env `CLIENT`, flag overrides) selects the load
  client. In compiled mode the helper builds `bench/echo-client` from `echo-client.rs` with `rustc -O`
  when missing or `BUILD=1`; in python mode it needs `python3`.
- **`--server-host HOST`** (env `SERVER_HOST`): external load-generator mode. It launches no servers,
  performs no local peer build and no local Node check/observation (`node=` is reported as
  `unobserved`); it only needs the selected load client and detects the Tokio version if the binary
  exists.
- **`--serve`** (with optional `--bind-host HOST`, default `0.0.0.0`; env `BIND_HOST`): server-only
  mode. It validates Node is present (major >= 18), ports are free, and `defuncEcho` / compiled
  client / Tokio peer exist (building on demand or `BUILD=1`), starts all six peers — LeanIn
  `async`, `cps`, `vm`, Node, Tokio and client-ceiling — and waits until `SIGTERM`/`SIGINT`,
  printing one `serve|` line when ready. LeanIn's `defuncEcho` binds loopback only, so a remote
  LeanIn peer needs forwarding on the server host; Node, Tokio and the ceiling peer listen on
  `--bind-host`. `--serve` and `--server-host` together are a bad argument (exit 2).
- Environment knobs: `ROUNDS` (cycles, default 3), `CONNS` (8), `REQS` (10 000),
  `PAYLOAD` (1024 bytes), `BUILD` (0), `CLIENT_TIMEOUT` (120 s), `NODE_KILL` (0; `1` is a
  contract self-check that kills the first Node server once it listens, forcing the unpaired-run
  failure path in local mode), ports `LEAN_PORT` 8391, `NODE_PORT` 8392, `TOKIO_PORT` 8393,
  `CEILING_PORT` 8394, `LEAN_CPS_PORT` 8395, `LEAN_VM_PORT` 8396. Port values must be 1..65535 and
  distinct; `ROUNDS`, `CONNS`, `REQS`, `PAYLOAD` must be positive integers.

### Line grammar

Every line goes to stdout, except `setup-error|...`, `forced-kill|...` and `contract-failure|...`
diagnostics which go to stderr. Fields are `|`-separated; values are sanitized of `|` if printed in
diagnostics (`detail`, logs).

- **`order|`** — one line announcing the cycle order. Local full mode prints
  `order|A/B/C/D/A/B/C/D/...|<a1=lean-async,b1=node,c1=tokio,d1=ceiling,a2=lean-cps,...>` with one
  `A/B/C/D` group and four `key=arm` names per cycle. Node-missing local mode prints
  `order|leanin-only|<m1=lean-<mode>,...>`.
- **`session|`** — one line per arm session:
  `session|i=<cycle>|arm=<A|B|C|D>|mode=<async|cps|vm|node|tokio|ceiling>|peer=<leanin|node|tokio|ceiling>|client=<compiled|python>|rounds=<CONNS*REQS>|rps=<float>|loadBefore=<1 5 15>|loadAfter=<1 5 15>`.
  The load triplet is space-separated (from `/proc/loadavg` first three fields). An incomplete
  session prints `session|i=...|arm=...|mode=...|peer=...|client=...|status=incomplete|rounds=<n>|rps=0|loadBefore=...|loadAfter=...|detail=<...>`
  where `detail` carries `ready=`, `clientStatus=`, `expectedRounds=`, `observedClientRounds=`,
  `clientLine=`, and optional sanitized `clientErr=`/`serverLog=`; an incomplete session is also a
  `contract-failure|...` on stderr and exit 1 at the end.
- **`pair|`** — one line per pair whose two arms both completed and whose mode matches. Node:
  `pair|i=<cycle>|mode=<mode>|leaninRps=<rps>|nodeRps=<rps>|ratio=<3dp>`. Tokio:
  `pair|i=<cycle>|mode=<mode>|leaninRps=<rps>|tokioRps=<rps>|ratio=<3dp>`. Ceiling:
  `pair|i=<cycle>|mode=<mode>|control=client-ceiling|leaninRps=<rps>|ceilingRps=<rps>|ratio=<3dp>`.
  `ratio` is peer/LeanIn computed from that cycle's own `rps` values (`%.3f`), never across
  invocations. An unpaired cycle adds `contract-failure|...` on stderr and failure exit 1.
- **`summary|`** — after the cycles: `summary|commit=<short-sha>|node=<version|absent|unobserved>|kernel=<release>|tokio=<version>|client=<compiled|python>|serverHost=<host|127.0.0.1>`,
  then `summary|order=<same order literal>`, then for each mode in `async`, `cps`, `vm`:
  `summary|mode=<m>|pairs=<n>|leaninMinRps=<min>|nodeMinRps=<min>`; the tokio peer
  `summary|mode=<m>|peer=tokio|pairs=<n>|leaninMinRps=<min>|tokioMinRps=<min>`; and the ceiling peer
  `summary|mode=<m>|peer=ceiling|pairs=<n>|leaninMinRps=<min>|ceilingMinRps=<min>`. With zero pairs a
  row prints `pairs=0|...MinRps=na`.
- **`serve|`** — from `--serve` mode once all six peers listen:
  `serve|host=<bind>|ports=<LEAN_PORT>,<LEAN_CPS_PORT>,<LEAN_VM_PORT>,<NODE_PORT>,<TOKIO_PORT>,<CEILING_PORT>|commit=<short-sha>`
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

Limits: one shape (loopback echo, depth-1 ping-pong, configured connections/rounds/payload), one
machine per invocation, one client workload shared by every arm. The client-ceiling arm is a control
for the load client's own ceiling, not a server target. The compiled client bounds what server-side
differences can resolve; the summary minima are selections across pairs, while only the `pair|`
ratios are same-invocation ratios. `--server-host` does not observe the Node version or run local
builds; `BENCH-RECORD`'s slash-separated load format does not apply to echo `session|` lines, which
use the space-separated `/proc/loadavg` triplet.

## Baseline campaign artifacts

A recorded baseline campaign ships its raw streams and metadata sidecar under `bench/results/`:

- `runtime-<short-sha>.txt` — `bench/runtime.sh` `BENCH-RECORD` lines (calibration first, then
  selected scenarios × modes × repeats).
- `workloads-<short-sha>.txt` — `bench/workloads.sh` `BENCH-RECORD` lines with the documented optional
  fields.
- `echo-<short-sha>.txt` — `bench/run.sh` `order|`/`session|`/`pair|`/`summary|` lines (and `serve|`/
  `blocked|`/`record|` where applicable).
- `profile-<target>.txt` — perf/profile summary files: target header, exact command, sample count and
  top self-time symbols; these are not `BENCH-RECORD` lines and their shares are not paired ratios.
- `campaign-<short-sha>.md` — the metadata sidecar for the campaign: measured full commit and date,
  worker name, zone, machine shape (vCPU/memory), CPU platform, kernel, OS, online CPUs, exact
  commands, load ranges, observed setup issues/flakes, worker binary setup and the file index.
  `BENCH-RECORD` carries `cores`, `pinning`, `kernel`, `cpuPlatform`, `loadBefore`/`loadAfter` and
  `commit`, but has no worker-name, zone or machine-shape field, so the sidecar is the provenance
  source for those. Raw `perf.data` files are not part of `bench/results/` unless the campaign
  sidecar says they are shipped; the shipped profile files are summaries.

The v0.20.0 example is `bench/results/campaign-88d4b13.md` together with `runtime-88d4b13.txt`,
`workloads-88d4b13.txt`, `echo-88d4b13.txt` and the thirteen `profile-*.txt` files, measured on
`88d4b1332c64fe48ab61c18a8dd114c243a4d61e`.

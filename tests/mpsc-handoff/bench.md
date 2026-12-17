# MPSC dispatch benchmark — arms, knobs, records, and limits

`tests/mpsc-handoff/bench.sh` measures the public `Mpsc` connection-dispatch handoff against the public
`Task.Sync.Channel` and `Runtime.ParkedLane.Home` baselines on the same two-worker dispatch shape. It is
invoked directly by `nix develop -c bash tests/mpsc-handoff/bench.sh` and by selector `MHB1` of
`tests/mpsc-handoff-contract.sh`.

## Knobs

Environment variables (all positive integers):

| variable | default | meaning |
| --- | --- | --- |
| `MHB_PRODUCERS` | `4` | producer tasks per arm |
| `MHB_ITEMS` | `1000` | items each producer submits, `seq = 1..MHB_ITEMS` |
| `MHB_REPEATS` | `3` | repeats; one interleaved invocation of every arm per repeat |
| `MHB_CAPACITY_PARK` | `4` | capacity for the three park arms |
| `MHB_WATCHDOG` | `300` | per-child host watchdog in seconds |
| `MHB_BUILD_WATCHDOG` | `1800` | build/compile/link watchdog in seconds |

`iterations = MHB_PRODUCERS * MHB_ITEMS`; the three hot arms use `capacity = iterations`, the three park arms
use `capacity = MHB_CAPACITY_PARK`. One invocation compiles a temporary Lean driver once under `mktemp -d` and
runs one child process per arm and repeat, in canonical order `mpsc-hot`, `channel-hot`, `home-hot`,
`mpsc-park`, `channel-park`, `home-park`.

## Workload shape

Each arm runs on a fresh two-worker executor: the owner root runs on worker `0` through `Runtime.runFresh`, and
the producer tasks are spawned through `Runtime.spawnShared` and run on the shared route carried by worker `1`.
Each producer submits identified `(producer, seq, payload)` records `seq = 1..K` in order through the public API
of its queue. The owner consumes every item and verifies exactly-once completion and per-producer FIFO order.

- **`mpsc-hot`** — `Mpsc.new capacity 1`; no owner route attached (`attachOwner` absent, no arming); producers
  use `Mpsc.tryOffer`; the owner drains with `Mpsc.takeDataBatch` and `Mpsc.settleInFlight`. The large capacity
  holds the whole dispatch, so no offer is full and the slow path is never entered (`slowPathEntries = 0`,
  `wakePushes = 0`).
- **`channel-hot`** — `Task.Sync.Channel.new DispatchItem capacity`; producers use `trySend`; the owner uses
  `tryRecv` then blocking `recv` on empty. `slowPathEntries = 0`.
- **`home-hot`** — `ParkedLane.Home.new capacity` attached through `ParkedLane.attach` from the owner runtime
  step; producers use `tryOffer` and collect the per-offer `Ticket`s, awaiting them with `Ticket.await`; the
  attached lane verifies each item and returns `Step.continue item` as the ticket reply. `slowPathEntries = 0`.
- **`mpsc-park`** — `Mpsc.new capacity 1` with `Mpsc.attachOwner` of a counting wrapper around the real
  `WakeTarget.ofCtx` owner push (the shared fallback is never stored); producers use `tryOffer` and fall back to
  blocking `Mpsc.offer` on `.full`; the owner drains with `Mpsc.awaitOwner` and `MpscControl.turn`. The wrapper
  counts attached owner-push invocations in `wakePushes`; `wakeRefusals` is `Mpsc.ownerWakeRefusedCount`.
- **`channel-park`** — `Task.Sync.Channel.new DispatchItem capacity`; producers use `trySend` then blocking
  `Channel.send` on `.full`; the owner uses `tryRecv` then blocking `Channel.recv`.
- **`home-park`** — `ParkedLane.Home.new capacity` attached through `ParkedLane.attach`; producers use
  `tryOffer` then blocking `Home.offer` on `.full`, collect the tickets, and await them with `Ticket.await`; the
  attached lane verifies each item and settles the ticket reply.

`slowPathEntries` counts full observations followed by the blocking call (`tryOffer`/`trySend`/`tryOffer`
returned full and the blocking `offer`/`send`/`offer` ran). Hot arms never enter that branch. `wakePushes` is the
MPSC attached owner-push wrapper invocation count (`0` on `mpsc-hot`; `0` on the Channel and Home baselines,
which have no such wrapper). `wakeRefusals` is `Mpsc.ownerWakeRefusedCount` for the MPSC arms and `0` for the
baselines.

## Measurement boundaries and record grammar

Each arm child prints exactly one `bench|...` line on stdout and exits `0` only when every item was dispatched
and completed exactly once with per-producer FIFO verified. On a verification mismatch it prints a diagnostic on
stderr and exits `1` with empty stdout; on a setup failure (arguments, host metadata, build/link, executor or
queue setup) it exits `2` with empty stdout.

The required prefix is the `BENCH-RECORD` protocol line from `bench/PROTOCOL.md`, in exact order:

```text
bench|protocol=1|repeat=<R>|scenario=mpsc-dispatch|mode=cps|iterations=<totalItems>|wallNs=<N>|nsPerOp=<N>|processWallMs=<N>|processCpuUserMs=<N>|processCpuSysMs=<N>|processCpuMs=<N>|cores=<N>|pinning=<list>|commit=<sha>|kernel=<release>|cpuPlatform=<model>|loadBefore=<1/5/15>|loadAfter=<1/5/15>|arm=<arm>|workers=2|producers=<P>|itemsPerProducer=<K>|capacity=<C>|dispatched=<P*K>|completed=<P*K>|verified=1|fifo=per-producer|slowPathEntries=<N>|wakePushes=<N>|wakeRefusals=<N>|samples=<P*K>|p50Ns=<N>|p99Ns=<N>|p999Ns=<N>
```

Optional fields follow `loadAfter` in exactly the order shown: `arm`, `workers`, `producers`,
`itemsPerProducer`, `capacity`, `dispatched`, `completed`, `verified`, `fifo`, `slowPathEntries`,
`wakePushes`, `wakeRefusals`, `samples`, `p50Ns`, `p99Ns`, `p999Ns`. Values contain no `|` or newline; host-derived
strings are sanitized by replacing `|` with `/` and CR/LF with a space.

`wallNs` spans from the release of the start gate (after queues and producers are set up) until the owner has
verified every item and all producer tasks have settled; setup (executor/carrier/queue creation, Home attach,
task creation before the gate) lies outside the span. Per-item samples are collected on the producer around
the submit call and its fallback blocking call where applicable; for Home the `Ticket.await` cycles are inside
`wallNs` and outside the per-item sample. `nsPerOp = floor(wallNs / iterations)`.
`samples = iterations`; `p50Ns`, `p99Ns`, `p999Ns` are nearest-rank percentiles over the sorted samples with
rank `ceil(p/100 * N)` clamped to `1..N` and index `rank - 1`, so `p50Ns <= p99Ns <= p999Ns`.
`processWallMs` is the whole-invocation wall time from the start of `main` to just before printing;
`processCpuUserMs` and `processCpuSysMs` are `/proc/self/stat` field 14/15 tick deltas from scenario setup
(after argument parsing, before host metadata reads) multiplied by 10 (Linux `USER_HZ=100`), and
`processCpuMs = processCpuUserMs + processCpuSysMs`.

## Driver validation and limits

Before printing a line, `bench.sh` strictly parses both required and optional fields in order, checks
`protocol=1`, `scenario=mpsc-dispatch`, `mode=cps`, the selected arm/repeat/knobs, and asserts
`dispatched = completed = iterations`, `verified = 1`, `fifo = per-producer`, `samples = iterations`,
`nsPerOp = floor(wallNs / iterations)`, `processCpuMs = processCpuUserMs + processCpuSysMs`,
`p50Ns <= p99Ns <= p999Ns`, `wakeRefusals = 0`, `slowPathEntries = 0` on hot arms, and `wakePushes = 0` on
`mpsc-hot`. Park arms do not assert a timing threshold or a positive slow-path count. The driver prints no
success summary of its own; on any verification/relation failure it writes a diagnostic to stderr, prints no
rows, and exits `1`. On a setup failure or a structural record fault (wrong field count or order, an empty or
non-decimal field, or an invalid protocol/scenario/mode/arm/pinning/load value, or a missing or repeated child
record) it writes a diagnostic to stderr, prints no rows, and exits `2`.

Records are measurements, not asserted thresholds or a claimed ratio: a single reading is one sample, host load
and scheduling affect it, and only paired/interleaved records from one invocation should be compared beside
their recorded host, commit, pinning, and load fields. The three queues have different work boundaries —
`Mpsc` is a fixed-capacity ring with an owner wake route, `Channel` is a bounded async channel, and `Home` carries
an inherent per-offer ticket and attached-lane return path — so rows are labelled baselines and no downstream
speedup claim is made from them. Raw measured rows and numbers live in the run report/journal, not here and not
in `docs/`.

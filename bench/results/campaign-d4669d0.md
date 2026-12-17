# S220 direct-machine fast-path local benchmark campaign (measured on `d4669d0`)

- Code commit measured: `d4669d05275809efdb96e38eef7d73c814df4b8f` (`d4669d0`).
- Date: 2026-12-17.
- Host: local host `guanyin`, NixOS 27.05, kernel `6.18.67`, AMD Ryzen 9 7950X3D 16-Core
  Processor, 32 online logical CPUs `0-31`. Raw records carry `cores=32`, `pinning=0-31`,
  `kernel=6.18.67`, `cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor`, and load range
  `2.92-3.00 / 3.93-3.98 / 4.62-4.64` (1/5/15-minute, `loadBefore` and `loadAfter` equal within each
  record).
- Scope: the new `perfDispatch --scenario machine-fastpath` scenario and its driver
  (`LeanIn/Exe/PerfDispatch.lean`, `bench/dispatch.sh`). No runtime source changed. This campaign
  evaluates the internal direct-machine candidate described in
  `docs/design/14-direct-machine-fast-path.md`; it adds no machine surface.
- No cloud worker was created, reused or deleted. Measurements are local-host records and claim no
  cross-machine ratio.

## Commands

The complete record is the 4 operators × 3 modes × 5 interleaved cycles loop (`iterations=1000`,
`repeats=1`, single carrier, `--pin-cpus none`):

```bash
M=d4669d05275809efdb96e38eef7d73c814df4b8f
out=bench/results/machine-fastpath-d4669d0.txt
: > "$out"
for op in spawn select channel timer; do
  for cycle in 1 2 3 4 5; do
    if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi
    for mode in "${modes[@]}"; do
      bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" \
        --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch \
        --commit "$M" >> "$out"
    done
  done
done
```

## Coverage and load ranges

| file | rows | contents | load 1/5/15-minute range |
| --- | --- | --- | --- |
| `machine-fastpath-d4669d0.txt` | 60 | `perfDispatch --scenario machine-fastpath`: 4 operators (`spawn`, `select`, `channel`, `timer`) × 3 modes (`async`, `cps`, `direct`) × 5 interleaved cycles; `iterations=1000`, `repeat=1` per cycle, single carrier | 2.92-3.00 / 3.93-3.98 / 4.62-4.64 |

Coverage is 60 records: every operator × mode pair appears 5 times (one record per cycle), and every
record has `completed=1000`, `samples=1000`, `p50Ns <= p99Ns <= p999Ns` and commit
`d4669d05275809efdb96e38eef7d73c814df4b8f`. No raw line was edited. Each output line is one
`BENCH-RECORD` in the `bench/PROTOCOL.md` grammar.

The arms are the scenario shapes recorded in `bench/PROTOCOL.md`: `spawn` spawns and joins a child
returning `i + 1` (compiled `async def` with `RawCell.await` in `async`, hand-written
`Task.Async.spawn`/`await` in `cps`, compiled `spawnAwait` direct continuation with no cell in
`direct`); `channel` performs capacity-one send/recv round trips (compiled `awaitOp` in `async`,
`Task.Sync.Channel` steps in `cps`, hand-written direct ready path on public
`Channel.trySend`/`tryRecv` with fallback on `.full`/`.empty` in `direct`); `select` repeatedly
selects over two pre-resolved `Task.Join` cells holding 1 and 2 plus an unreached harness timer arm,
requiring list-order value 1 (compiled `awaitOp` of `Runtime.select` in `async`, `Task.EAsync`
`Runtime.select` in `cps`, hand-written ready-first `Task.Join.value?` order check in `direct`);
`timer` performs N sequential 1 ms virtual waits on `Runtime.HarnessClock` under `Runtime.runVirtual`
(compiled `Io.sleepRaw` in `async`, `Runtime.Time.sleep` in `cps`, a hand-written `clock.schedule`
continuation loop with one `Task.Cancel` per invocation in `direct`).

## Observed medians

Each row is the median over the 5 interleaved cycles of the per-invocation value, in nanoseconds. All
rows are measured on `d4669d0`.

| operator | mode | nsPerOp (ns) | p50 (ns) | p99 (ns) | p999 (ns) | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| spawn | async | 2769 | 1393 | 2134 | 14418 | `d4669d0` |
| spawn | cps | 5150 | 3606 | 8406 | 27983 | `d4669d0` |
| spawn | direct | 2266 | 1102 | 1834 | 6813 | `d4669d0` |
| select | async | 1798 | 1092 | 4248 | 10109 | `d4669d0` |
| select | cps | 2033 | 962 | 3266 | 6171 | `d4669d0` |
| select | direct | 517 | 40 | 130 | 221 | `d4669d0` |
| channel | async | 1470 | 511 | 3947 | 6773 | `d4669d0` |
| channel | cps | 1385 | 231 | 2254 | 3807 | `d4669d0` |
| channel | direct | 557 | 80 | 151 | 531 | `d4669d0` |
| timer | async | 2591 | 1823 | 2876 | 16582 | `d4669d0` |
| timer | cps | 2645 | 1994 | 3056 | 7364 | `d4669d0` |
| timer | direct | 2166 | 1654 | 2585 | 6071 | `d4669d0` |

## Attribution and findings

- **spawn:** direct `spawnAwait` p50 1102 ns against `async` 1393 ns (`nsPerOp` 2266 vs 2769); the
  direct continuation removes the `RawCell` and its waiter mutex, but child start/wake still
  dominate, so the gain is modest. `cps` p50 is 3606 ns.
- **channel:** direct ready path p50 80 ns against `async` 511 ns (`nsPerOp` 557 vs 1470; `cps` p50
  231 ns). The direct try path removes the `awaitOp` `Task.Cancel`/synthetic `Task.Ctx` and
  `Task.Async` step on each ready send/recv. Per-invocation p50/p99 exclude first-use ring allocation
  and outliers; the raw p999/outlier tail remains in the record.
- **select:** direct ready-first check p50 40 ns against `async` 1092 ns (`cps` 962 ns). It removes
  the result `Task.Join`, state mutex, `Cancel.watch` and per-arm cancel tokens, with two
  `Task.Join.value?` reads on already-resolved cells; the `Runtime.select` fallback is reached only
  when neither cell is ready.
- **timer:** direct p50 1654 ns against `async` 1823 ns (`cps` 1994 ns; `nsPerOp` 2166 vs 2591). One
  reused `Task.Cancel` per invocation versus one per wait gives a modest gain; the virtual clock/driver
  dominates.
- **Prototype and sampling limits:** direct prototypes use public API only, omit compiler state-machine
  dispatch and native waiter integration, and their channel/select arms measure the ready fast path
  only (fallbacks keep the current path; parked/cancellation paths are not measured in this arm).
  `p50`/`p99`/`p999` are nearest-rank percentiles per invocation, then median across 5 interleaved
  cycles. Raw samples include first-use allocation and scheduling outliers (for example direct select
  p999 221 ns against p50 40 ns). Single carrier on one local host; no cross-machine ratio; no
  `perfstat`/callgrind profile. Parked/cancel/close public-versus-C-direct attribution bounds in
  `docs/PERFORMANCE.md` §14.6/§14.7 are cited as context, not rerun here.

## Decision

Criterion: GO for an operator when the direct candidate shows a consistent ≥20% p50 reduction over
the current compiled path across the interleaved medians without adding a new public surface or
moving scheduler/cancellation policy out of Lean; NO-GO for standalone where the difference is
within about 10% or noise. On `d4669d0`: spawn (1393 → 1102 ns, about 20.9%) and channel (511 → 80
ns) and select (1092 → 40 ns) support a narrowed #185 follow-up (collapse single-use spawn+join to
existing `spawnAwait`, in-step ready channel/mutex/semaphore direct path, ready-first select direct
lowering); timer (1823 → 1654 ns, about 9%) is NO-GO as a standalone lowering and its shared-token
arm is absorbed only inside select. Parked channel/sync/select waiter integration is deferred to #188
substrate work or a focused follow-up, not a separate public surface. No Sealean/zigolean port and
no policy move to native; CPS stays reference semantics.

## Limits

- Local host `guanyin`, not the fixed cloud worker; no cross-machine ratio or fixed-worker claim
  against §14.6 (`0ec0edb`) or §14.7 (`e9f9af5`) is made. No cloud worker was created, reused or
  deleted.
- Direct prototypes are hand-written public-API shapes, not the compiled candidate; they omit
  compiler state-machine dispatch and native waiter integration. The direct channel and select arms
  measure only the ready fast path; their fallbacks use the current path and parked/cancellation paths
  were not measured.
- The timer arm runs on `Runtime.HarnessClock` and `Runtime.runVirtual`; virtual-clock and driver cost
  dominates, and no live timer wait is measured.
- Sampling uses `OpSampler.beginOp`/`endOp` raw clock reads around each operation; this adds a
  per-operation clock read and list append, reported beside `nsPerOp` and not separated from it.
- No `perfstat` counters or callgrind profile were collected; no kernel/futex time is separated.
- Timing values are printed records, never asserted thresholds; no automated benchmark cadence was
  added, and the scenario checks values/shape only.
- §14.6 fixed-worker and §14.7 local paired parked/cancel/close rows remain their own records and are
  not rewritten by this campaign.

## File index

- `bench/results/machine-fastpath-d4669d0.txt` — 60 raw `BENCH-RECORD` lines (4 operators × 3 modes ×
  5 cycles, `iterations=1000`).
- `bench/results/campaign-d4669d0.md` — this sidecar (provenance, commands, coverage, medians, decision,
  limits).

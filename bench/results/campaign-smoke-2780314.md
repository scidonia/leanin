# Local smoke campaign — measured on `2780314539dd96202297f55e747a74e0b4edd310`

Campaign metadata sidecar for the local smoke records in this directory. This remains the local
shared-host instrument smoke record, not a cloud or fixed-worker campaign: every record is a
single-invocation reading under high concurrent load on one workstation, intended to check the new
instruments and record grammars. The fixed-worker campaign is recorded separately in
[`campaign-b4c4a0a.md`](campaign-b4c4a0a.md) on `b4c4a0a`, with the open limits that true
separate-host echo was not run and fixed-worker perf counters were unavailable (no PMU
`cycles`/`instructions` events). The `BENCH-RECORD` lines carry `cores`, `pinning`, `kernel`,
`cpuPlatform`, `loadBefore`/`loadAfter` and `commit`; this sidecar records the host, OS, commands
and setup notes that belong with them.

## Provenance

- **Measured commit:** `2780314539dd96202297f55e747a74e0b4edd310` (`2780314`)
- **Date:** 2026-12-17
- **Host:** `guanyin` (shared workstation, local; no cloud worker or zone)
- **Device:** 32 logical CPUs online `0-31`, AMD Ryzen 9 7950X3D 16-Core Processor
- **Kernel:** `6.18.67`
- **OS:** NixOS 27.05
- **Pinning:** `pinning=0-31` on every record (`--pin-cpus none`); unpinned

The runtime and dispatch records carry loads `15.67–33.05 / 6.42–11.31 / 4.48–6.16` (1/5/15-minute
averages); the echo records carry loads `35.29–44.52 / 12.14–16.16 / 6.45–7.94`. The host was under
high concurrent load throughout, so no ratio is claimed from these smoke rows.

## Commands

All commands ran from the repository root on the built tree at `2780314`. The smoke script resolved
`sha=$(git rev-parse --short HEAD)` to `2780314`; the `smoke-<kind>-$sha.txt` outputs below are the
shipped files.

Runtime smoke (`smoke-runtime-2780314.txt`, 43 `BENCH-RECORD` lines: 20 calibration controls + 23
scenario records, `iterations=50`, `repeats=1`, unpinned):

```bash
{ \
  bash bench/runtime.sh --scenario carrier-scaling --mode cps --carriers 1,2,4,8 --waiters 1 --iterations 50 --repeats 1 --pin-cpus none; \
  bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator off --iterations 50 --repeats 1 --pin-cpus none; \
  bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator on --saturator-spins 10000 --iterations 50 --repeats 1 --pin-cpus none; \
  for sc in wake-same-carrier wake-cross-worker wake-owner-lane wake-timer; do \
    c=2; [ "$sc" = wake-same-carrier ] && c=1; \
    for st in full park placement wake; do \
      bash bench/runtime.sh --scenario "$sc" --mode cps --carriers "$c" --waiters 1 --stage "$st" --iterations 50 --repeats 1 --pin-cpus none; \
    done; \
  done; \
  bash bench/runtime.sh --scenario cross-worker-wake --mode async --carriers 2 --iterations 50 --repeats 1 --pin-cpus none --latency; \
} > bench/results/smoke-runtime-2780314.txt 2>/tmp/smoke-runtime.err
```

Dispatch and lifecycle smoke (`smoke-dispatch-2780314.txt`, 13 `BENCH-RECORD` lines, `iterations=50`,
`repeats=1`, unpinned):

```bash
{ \
  bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell all --workers 1 --streams 1 --iterations 50 --repeats 1 --pin-cpus none; \
  bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell join --workers 2 --streams 2 --iterations 50 --repeats 1 --pin-cpus none; \
  for sc in lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel; do \
    bash bench/dispatch.sh --scenario "$sc" --workers 1 --streams 1 --iterations 50 --repeats 1 --pin-cpus none; \
  done; \
} > bench/results/smoke-dispatch-2780314.txt 2>/tmp/smoke-dispatch.err
```

Echo executor suite and local cycle (`smoke-echo-2780314.txt` first 68 lines; `--suite executor
--peer-carriers 1,2 --iterations 20`, then `ROUNDS=1 CONNS=2 REQS=100 PAYLOAD=64`, compiled client,
`--lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2`):

```bash
{ \
  bash bench/run.sh --suite executor --peer-carriers 1,2 --iterations 20; \
  ROUNDS=1 CONNS=2 REQS=100 PAYLOAD=64 bash bench/run.sh --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2; \
} > bench/results/smoke-echo-2780314.txt 2>/tmp/smoke-echo.err
```

Echo two-worker topology cycle (appended to `smoke-echo-2780314.txt` as the `serve|` line and the
second `order|`/`session|`/`pair|`/`summary|` cycle; same-host `--serve` and `--server-host` over
loopback `127.0.0.1`, server stopped after the client run):

```bash
( LD_LIBRARY_PATH=.lake/build/lib bash bench/run.sh --serve --bind-host 127.0.0.1 --lean-workers 2 > /tmp/smoke-serve.out 2>/tmp/smoke-serve.err & echo $! > /tmp/smoke-serve.pid )
for i in $(seq 1 150); do grep -q '^serve|' /tmp/smoke-serve.out 2>/dev/null && break; sleep 0.1; done
ROUNDS=1 CONNS=2 REQS=100 PAYLOAD=64 bash bench/run.sh --server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2 > /tmp/smoke-client.out 2>/tmp/smoke-client.err
kill $(cat /tmp/smoke-serve.pid) 2>/dev/null || true; sleep 0.3; pkill -P $(cat /tmp/smoke-serve.pid) 2>/dev/null || true
cat /tmp/smoke-serve.out >> bench/results/smoke-echo-2780314.txt
cat /tmp/smoke-client.out >> bench/results/smoke-echo-2780314.txt
```

Perf-stat sidecar (`smoke-perfstat-2780314.txt`, 3 `perfstat|` lines; `perf` supplied by
`nix shell nixpkgs#perf`, `iterations=20`, unpinned):

```bash
nix shell nixpkgs#perf -c bash -c 'LD_LIBRARY_PATH=.lake/build/lib bash bench/runtime.sh --scenario wake-same-carrier --mode cps --carriers 1 --waiters 1 --stage full --iterations 20 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/smoke-perfstat-2780314.txt' > /tmp/smoke-ps-runtime.out 2>/tmp/smoke-ps-runtime.err
nix shell nixpkgs#perf -c bash -c 'LD_LIBRARY_PATH=.lake/build/lib bash bench/dispatch.sh --scenario lifecycle-join --workers 1 --streams 1 --iterations 20 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/smoke-perfstat-2780314.txt' > /tmp/smoke-ps-dispatch.out 2>/tmp/smoke-ps-dispatch.err
```

## Load ranges recorded by the runs

- **Runtime suite (`smoke-runtime-2780314.txt`):** 1-minute 15.67–24.31, 5-minute 6.42–8.59, 15-minute
  4.48–5.21 (carrier-scaling and worker0-contention at 15.67/6.42/4.48; wake stages advance through
  21.38/7.75/4.93 and 24.31/8.59/5.21; the async latency check at 24.31/8.59/5.21).
- **Dispatch suite (`smoke-dispatch-2780314.txt`):** 1-minute 31.14–33.05, 5-minute 10.58–11.31,
  15-minute 5.89–6.16 (`workers=1` rows at 31.14/10.58/5.89; `workers=2 shared` spans
  31.14/10.58/5.89 → 33.05/11.31/6.16; later rows at 33.05/11.31/6.16).
- **Echo suite (`smoke-echo-2780314.txt`):** 1-minute 35.29–44.52, 5-minute 12.14–16.16, 15-minute
  6.45–7.94 (executor rows 35.29–40.01 / 12.14–13.91 / 6.45–7.09; local echo cycle
  40.97/14.55/7.33; two-worker echo cycle 41.69–44.52 / 15.13–16.16 / 7.56–7.94).
- **Perf-stat wrap:** the enclosing stdout records for the three wrapped invocations (captured to
  `/tmp/smoke-ps-runtime.out` and `/tmp/smoke-ps-dispatch.out` during the run; not shipped) read
  load `44.52/16.16/7.94` (1/5/15-minute); the sidecar line grammar carries no load or commit field.

## Setup notes and limits

- **Shared-host load.** `guanyin` was heavily loaded by concurrent work (1-minute load 15.67–44.52).
  These are local instrument smoke records at `iterations=50` (runtime/dispatch), `iterations=20`
  (executor) and one cycle per echo topology. The fixed-worker campaign for the added shapes is
  recorded in [`campaign-b4c4a0a.md`](campaign-b4c4a0a.md) on `b4c4a0a`; its limits remain that true
  separate-host echo was not run and fixed-worker perf counters were unavailable because the worker
  VM exposes no supported `cycles`/`instructions` PMU events. No ratios are claimed from these local
  smoke rows.
- **Perf availability and RSS.** `perf` is not on the bare PATH; the two `--perf-stat` invocations ran
  under `nix shell nixpkgs#perf`. `perf_event_paranoid=2`; `/usr/bin/time` is absent on this host, so
  every `rssKb` is `na`. Counters are full child-invocation `perf stat` totals, not profiles of the
  measured span; no `perf record` profiles were taken for this smoke.
- **Echo skip notes and timer mismatch.** `/tmp/smoke-echo.err` recorded `skipped|...` diagnostics
  for `peer=node|flavor=single_thread|shape=mutex|carriers=1|reason=shape-unsupported` and
  `shape=semaphore` (same carrier count), `cross-worker-wake` at `carriers=1` for all peers
  (`reason=carrier-count-unsupported`), Tokio `current_thread` and Node `single_thread` at
  `carriers=2` (`reason=carrier-count-unsupported`), and the three timer notes
  `skipped|shape=timer|peer=<tokio current_thread|tokio multi_thread|node single_thread>|flavor=<...>|reason=timer-clock-mismatch`.
  Timer `exec|` rows are present for all peers, but no timer `execpair|` row is emitted because LeanIn
  uses the virtual `HarnessClock` while Tokio and Node use live ~1 ms timers.
- **Echo server build and stop.** `bench/run.sh` built the Tokio release binary on demand during the
  executor smoke (cargo build output went to stderr); drivers build missing binaries on demand and
  prepend `<repo-root>/.lake/build/lib` to `LD_LIBRARY_PATH`. The two-worker cycle started
  `--serve` with `LD_LIBRARY_PATH=.lake/build/lib` on loopback `127.0.0.1` (serve line
  `tokioWorkers=1` from the serve invocation, client summary `tokioWorkers=2`,
  `node=unobserved`), and the serve process was stopped with `kill`/`pkill -P` after the
  `--server-host` client run. The two-worker topology labels separate server/client processes on the
  same host, not two machines.
- **Outcome-cell baseline.** The `dispatch` and `lifecycle-outcome` `cell` outcome is the local
  `Std.Mutex` waiter-list single-assignment cell in `PerfDispatch.lean`, not a runtime primitive.
- **Host metadata.** `os-release` identifies NixOS 27.05 (`BUILD_ID=27.05.20261215.0e38b80`);
  `/sys/devices/system/cpu/online` is `0-31`; `/proc/cpuinfo` model is AMD Ryzen 9 7950X3D 16-Core
  Processor; kernel `6.18.67`; `Cpus_allowed_list=0-31`.

## File index

| file | producer | contents |
| --- | --- | --- |
| `smoke-runtime-2780314.txt` | `bench/runtime.sh` (`perfBench`) | 43 `BENCH-RECORD` lines: 20 `calibration` controls + 23 new-scenario/`--latency` records (carrier-scaling 4, worker0-contention 2, four wake scenarios × 4 stages = 16, cross-worker-wake async latency check 1), commit `2780314` |
| `smoke-dispatch-2780314.txt` | `bench/dispatch.sh` (`perfDispatch`) | 13 `BENCH-RECORD` lines: 9 dispatch (variants × outcome cells at `workers=1 streams=1`; variants × join at `workers=2 streams=2`) + 4 lifecycle records, commit `2780314` |
| `smoke-echo-2780314.txt` | `bench/run.sh` | 88 lines: 30 `exec\|`, 15 `execpair\|`, 4 `execsummary\|` (executor suite), 1 `serve\|`, plus two echo cycles each with 1 `order\|`, 4 `session\|`, 3 `pair\|`, 11 `summary\|` lines (local and two-worker), commit `2780314` in summaries/serve |
| `smoke-perfstat-2780314.txt` | `bench/runtime.sh` and `bench/dispatch.sh` `--perf-stat` | 3 `perfstat\|` lines with `status=ok` (calibration cps, wake-same-carrier cps, lifecycle-join cps), `rssKb=na` |
| `campaign-smoke-2780314.md` | smoke campaign record | this metadata sidecar: provenance, commands, load ranges, setup notes, limits and file index |

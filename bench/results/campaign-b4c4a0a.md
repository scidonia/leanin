# Fixed-worker campaign — measured on `b4c4a0a4b369ee7bf27545e5ef30a5092698b1f4`

Campaign metadata sidecar for the fixed-worker raw streams in this directory. The sidecar holds
the worker, zone and machine-shape provenance that the `BENCH-RECORD` and echo lines cannot carry
(they record `cores`, `pinning`, `kernel`, `cpuPlatform`, `loadBefore`/`loadAfter`,
`cpuPlatform` and `commit`, but not the worker name, zone or machine shape) and the setup notes
that belong with the run.

## Provenance

- **Measured commit:** `b4c4a0a4b369ee7bf27545e5ef30a5092698b1f4` (`b4c4a0a`)
- **Date:** 2026-12-17
- **Worker:** `bench-01a27fa0`
- **Zone:** `europe-west4-a`
- **Machine shape:** GCE `n4d-standard-8` (8 vCPU / 32 GB)
- **CPU platform:** AMD EPYC 9B45
- **Kernel:** `6.18.64`
- **OS:** NixOS
- **Online CPUs:** `0-7`

The runtime, dispatch and executor-suite records carry `cores=8` and `pinning=0-7` because every
invocation was run with `--pin-cpus none`. The echo `session|`, `summary|` and `serve|` lines carry
`cores=8` and `pinning=0-7`. Echo calibration ran on loopback `127.0.0.1` with compiled client,
Node v24.22.3 and Tokio 1.54.2.

## Commands

All commands ran from the repository root on the built tree at `b4c4a0a` on worker `bench-01a27fa0`.
`bench/runtime.sh` and `bench/dispatch.sh` prepend `<repo-root>/.lake/build/lib` to `LD_LIBRARY_PATH`
for every child invocation.

Runtime suite (`runtime-b4c4a0a.txt`): 21 repeat=3 driver invocations plus 3 perfstat-wrapped
repeat=1 invocations. Each repeat=3 invocation ran with `--iterations 1000 --repeats 3 --pin-cpus none`:

```bash
bash bench/runtime.sh --scenario carrier-scaling --mode cps --carriers 1,2,4,8 --waiters 1 --iterations 1000 --repeats 3 --pin-cpus none
bash bench/runtime.sh --scenario carrier-scaling --mode cps --carriers 2,4,8 --waiters 4 --iterations 1000 --repeats 3 --pin-cpus none
bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator off --iterations 1000 --repeats 3 --pin-cpus none
bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator on --saturator-spins 10000 --iterations 1000 --repeats 3 --pin-cpus none
for sc in wake-same-carrier wake-cross-worker wake-owner-lane wake-timer; do
  c=2; [ "$sc" = wake-same-carrier ] && c=1
  for st in full park placement wake; do
    bash bench/runtime.sh --scenario "$sc" --mode cps --carriers "$c" --waiters 1 --stage "$st" --iterations 1000 --repeats 3 --pin-cpus none
  done
done
bash bench/runtime.sh --scenario wake-cross-worker --mode cps --carriers 2,4,8 --waiters 1,8 --stage full --iterations 1000 --repeats 3 --pin-cpus none
```

The three perfstat-wrapped runtime invocations ran repeat=1 and wrote their `perfstat|` sidecar
lines to `perfstat-b4c4a0a.txt`; their stdout records (3 `calibration` plus 6 scenario rows) are
the final nine lines of `runtime-b4c4a0a.txt`:

```bash
nix shell nixpkgs#perf -c bash bench/runtime.sh --scenario carrier-scaling --mode cps --carriers 1,2,4,8 --waiters 1 --iterations 1000 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/perfstat-b4c4a0a.txt
nix shell nixpkgs#perf -c bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator on --saturator-spins 10000 --iterations 1000 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/perfstat-b4c4a0a.txt
nix shell nixpkgs#perf -c bash bench/runtime.sh --scenario wake-cross-worker --mode cps --carriers 2 --waiters 1 --stage full --iterations 1000 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/perfstat-b4c4a0a.txt
```

Dispatch and lifecycle suite (`dispatch-b4c4a0a.txt`): 10 repeat=3 driver invocations plus 2
perfstat-wrapped repeat=1 invocations. Every repeat=3 invocation ran with `--iterations 1000
--repeats 3 --pin-cpus none`:

```bash
bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell all --workers 1 --streams 1 --iterations 1000 --repeats 3 --pin-cpus none
bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell join --workers 2 --streams 4 --iterations 1000 --repeats 3 --pin-cpus none
for sc in lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel; do
  bash bench/dispatch.sh --scenario "$sc" --workers 1 --streams 1 --iterations 1000 --repeats 3 --pin-cpus none
  bash bench/dispatch.sh --scenario "$sc" --workers 2 --streams 4 --iterations 1000 --repeats 3 --pin-cpus none
done
```

The two perfstat-wrapped dispatch invocations ran repeat=1; their `perfstat|` lines are the last
seven lines of `perfstat-b4c4a0a.txt`, and their stdout records (6 `dispatch` plus 1
`lifecycle-spawn-cancel`) are the final seven lines of `dispatch-b4c4a0a.txt`:

```bash
nix shell nixpkgs#perf -c bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell all --workers 1 --streams 1 --iterations 1000 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/perfstat-b4c4a0a.txt
nix shell nixpkgs#perf -c bash bench/dispatch.sh --scenario lifecycle-spawn-cancel --workers 1 --streams 1 --iterations 1000 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/perfstat-b4c4a0a.txt
```

Echo and matched-worker executor suite (`echo-b4c4a0a.txt`), under
`nix shell nixpkgs#nodejs_24 nixpkgs#perf nixpkgs#python3`: the executor suite ran
`--suite executor --peer-carriers 1,2,4,8 --iterations 1000`; the local echo cycle ran
`ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024` with `--client compiled --lean-workers 2
--tokio-flavor multi_thread --tokio-workers 2`; the two-step serve/server-host cycle started
`bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` and then ran the
client side with `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 --server-host 127.0.0.1 --client
compiled --lean-workers 2 --tokio-workers 2` (recorded summary `tokioFlavor=multi_thread`),
after which the serve process was stopped:

```bash
nix shell nixpkgs#nodejs_24 nixpkgs#perf nixpkgs#python3 -c bash -c 'bash bench/run.sh --suite executor --peer-carriers 1,2,4,8 --iterations 1000'
ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2
( LD_LIBRARY_PATH=.lake/build/lib bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2 > serve.out 2>serve.err & echo $! > serve.pid )
for i in $(seq 1 150); do grep -q '^serve|' serve.out 2>/dev/null && break; sleep 0.1; done
ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-workers 2 > client.out 2>client.err
kill $(cat serve.pid) 2>/dev/null || true; sleep 0.3; pkill -P $(cat serve.pid) 2>/dev/null || true
cat serve.out >> bench/results/echo-b4c4a0a.txt
cat client.out >> bench/results/echo-b4c4a0a.txt
```

The echo `summary|` lines record `commit=b4c4a0a`, `node=v24.22.3` (local cycle) or `node=unobserved`
(two-worker client cycle), `kernel=6.18.64`, `tokio=1.54.2`, `client=compiled`, `pinning=0-7`,
`cores=8`, `cpuPlatform=AMD EPYC 9B45`, and the `serve|` line records `commit=b4c4a0a` with
`bindHost=0.0.0.0` and `topology=two-worker`.

## Load ranges recorded by the runs

- **Runtime suite (`runtime-b4c4a0a.txt`):** 1-minute 0.34–0.67, 5-minute 0.47–0.54, 15-minute
  0.20–0.23. The carrier-scaling `carriers=1 waiters=1` block opened at `0.34/0.47/0.20`; the
  remaining repeat=3 selections and the wrapped stdout records carry `0.55/0.51/0.22` or
  `0.67/0.54/0.23`, with `wake-owner-lane stage=park` repeat 3 transitioning within its block
  from `0.55/0.51/0.22` to `0.67/0.54/0.23`.
- **Dispatch suite (`dispatch-b4c4a0a.txt`):** 1-minute 0.67–0.70, 5-minute 0.54, 15-minute
  0.23 (`workers=1 streams=1` at `0.67/0.54/0.23`; `workers=2 streams=4` and the wrapped
  stdout records at `0.70/0.54/0.23`).
- **Echo suite (`echo-b4c4a0a.txt`):** 1-minute 0.59–2.17, 5-minute 0.53–0.88, 15-minute
  0.23–0.35. Executor `exec|` rows carry `0.59–0.70 / 0.53–0.54 / 0.23`; the local echo cycle
  starts at `0.59/0.53/0.23` and ends at `1.14/0.66/0.28` before the final `loadAfter` moves to
  `2.17/0.88/0.35`; the two-worker cycle ranges `2.08–2.17 / 0.88 / 0.35`.
- **Perf-stat sidecar:** the `perfstat|` grammar carries no load or commit field; the enclosing
  stdout records in the runtime stream carry `0.67/0.54/0.23` and those in the dispatch stream
  carry `0.70/0.54/0.23`.

## Observed issues and setup notes

- **Worker binary setup (no source change).** Prebuilt worker binaries initially carried a generic
  `/lib64` ELF interpreter unavailable on NixOS. On the worker the interpreter was patched with
  `patchelf --set-interpreter /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2`
  (obtained from `nix develop -c gcc -print-file-name=ld-linux-x86-64.so.2`) for `perfBench`,
  `perfDispatch`, `defuncEcho`, `bench/echo-client`, `echo-tokio` and `tokio-exec`. No tracked
  source file changed.
- **Perf unavailable on this VM (16 of 16 lines `perf-failed`).** `perf` 7.3.5 was supplied through
  `nix shell nixpkgs#perf`, with `/proc/sys/kernel/perf_event_paranoid=2`. The worker VM exposes
  no supported `cycles`/`instructions` PMU events: both `perf stat -e cycles -x, -- true` and
  `perf stat -e cycles:u,instructions:u -x, -- true` reported
  `Error: No supported events found. The cycles:u event is not supported.` Software events
  (`task-clock,context-switches,page-faults`) work individually, but the shared `perfstat|`
  preflight requires the `cycles` probe and therefore every wrapped invocation emitted
  `status=unavailable|reason=perf-failed` with `cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na`.
  All 16 lines in `perfstat-b4c4a0a.txt` are unavailable; no counter values were fabricated.
- **No `/usr/bin/time`; `rssKb=na`.** `/usr/bin/time` is absent on this worker host, so every
  `rssKb` value is `na`. Local smoke on `2780314` (host `guanyin`, Ryzen 9 7950X3D) has 3
  `perfstat|` lines with `status=ok` in `smoke-perfstat-2780314.txt`, from a host exposing PMU
  events; those are local instrument-only records and are not this fixed-worker campaign.
- **Echo executor skip notes (45 notes on stderr).** The executor suite emitted 45 `skipped|`
  notes: 4 for `cross-worker-wake` at `carriers=1` (LeanIn, Tokio `current_thread`, Tokio
  `multi_thread` and Node all `carrier-count-unsupported`); 18 for Tokio `current_thread` at
  `carriers=2,4,8` across the six shapes; 18 for Node `single_thread` at `carriers=2,4,8` across
  the six shapes; 2 for Node `mutex` and `semaphore` at `carriers=1` (`shape-unsupported`); and
  3 `timer-clock-mismatch` notes (Tokio `current_thread`, Tokio `multi_thread`, Node
  `single_thread`). Timer `exec|` rows exist for all peers, but no timer `execpair|` row is
  emitted because LeanIn `timer` uses the virtual `HarnessClock` while Tokio and Node use live
  ~1 ms timers.
- **Two-step serve/server-host echo is same-host.** The `serve|` line bound `host=0.0.0.0`
  (`bindHost=0.0.0.0`), which maps to IPv6 dual-stack `::` in `Runtime.Listener.bind`; the client
  connected to `127.0.0.1` on loopback. Server and client ran as separate processes on the same
  worker, and the `session|`/`pair|`/`summary|` rows label that run `topology=two-worker` while
  the summary reports `node=unobserved` because `--server-host` does not observe the server's
  Node version. **True separate-host echo was not run**: no second host or worker was available.
- **Perfstat-wrapped stdout records duplicate selections.** The `--perf-stat` runtime and
  dispatch invocations emitted repeat=1 `bench|` records on stdout alongside their `perfstat|`
  sidecar lines: 3 calibration plus 6 scenario rows at the end of `runtime-b4c4a0a.txt`
  (`carrier-scaling` carriers 1,2,4,8, `worker0-contention` saturator=1, `wake-cross-worker`
  carriers=2 waiters=1 full), and 6 `dispatch` plus 1 `lifecycle-spawn-cancel` rows at the end of
  `dispatch-b4c4a0a.txt`. These repeat=1 duplicates are excluded from the repeat=3 min/range
  tables.
- **Outcome-cell baseline.** The `dispatch`/`lifecycle-outcome` `cell` outcome is the local
  `Std.Mutex` waiter-list single-assignment cell in `PerfDispatch.lean`, not a runtime primitive.

## File index

| file | producer | contents |
| --- | --- | --- |
| `runtime-b4c4a0a.txt` | `bench/runtime.sh` (`perfBench`) | 165 `BENCH-RECORD` lines: 63 calibration lines from the 21 repeat=3 invocations, 93 repeat=3 scenario lines (31 selections × repeats 1..3: `carrier-scaling` 7 selections, `worker0-contention` 2, four `wake-*` scenarios × 4 stages = 16, `wake-cross-worker` sweep 6), plus 3 calibration and 6 scenario repeat=1 stdout lines from the 3 perfstat-wrapped invocations, all commit `b4c4a0a`, `pinning=0-7` |
| `dispatch-b4c4a0a.txt` | `bench/dispatch.sh` (`perfDispatch`) | 58 `BENCH-RECORD` lines: 51 repeat=3 lines (9 `dispatch` selections ×3 =27; 8 lifecycle selections ×3 =24), plus 7 repeat=1 stdout lines from the 2 perfstat-wrapped invocations (`dispatch` six variant/cell pairs and `lifecycle-spawn-cancel`), all commit `b4c4a0a`, `pinning=0-7` |
| `echo-b4c4a0a.txt` | `bench/run.sh` | 194 lines: 54 `exec\|`, 25 `execpair\|`, 6 `execsummary\|`, 2 `order\|`, 48 `session\|`, 36 `pair\|`, 22 `summary\|` and 1 `serve\|` (executor suite with peer-carriers 1,2,4,8 iterations=1000; local echo cycle ROUNDS=9; same-host two-step serve/server-host cycle ROUNDS=3), commit `b4c4a0a` in summaries/serve, `pinning=0-7` |
| `perfstat-b4c4a0a.txt` | `bench/runtime.sh` and `bench/dispatch.sh` (`--perf-stat`) | 16 `perfstat\|` lines (9 runtime, 7 dispatch), all `status=unavailable\|reason=perf-failed` with `cycles=na\|instructions=na\|contextSwitches=na\|pageFaults=na\|rssKb=na` |
| `campaign-b4c4a0a.md` | campaign record | this metadata sidecar: provenance, commands, load ranges, setup notes, limits and file index |

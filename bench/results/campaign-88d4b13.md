# Baseline campaign — measured on `88d4b1332c64fe48ab61c18a8dd114c243a4d61e`

Campaign metadata sidecar for the raw streams in this directory. The sidecar holds the worker, zone and machine-shape provenance that the `BENCH-RECORD` lines cannot carry (they record `cores`, `pinning`, `kernel`, `cpuPlatform`, `loadBefore`/`loadAfter` and `commit`, but not the worker name, zone or machine shape) and the setup notes that belong with the run.

## Provenance

- **Measured commit:** `88d4b1332c64fe48ab61c18a8dd114c243a4d61e` (2026-12-17)
- **Worker:** `bench-01a27fa0`
- **Zone:** `europe-west4-a`
- **Machine shape:** `n4d-standard-8` (8 vCPU / 32 GB)
- **CPU platform:** AMD EPYC 9B45
- **Kernel:** `6.18.64` (`#1-NixOS SMP PREEMPT_DYNAMIC Tue Nov 17 10:11:40 UTC 2026`)
- **OS:** NixOS
- **Online CPUs:** `0-7`

The runtime and workload records report `pinning=0` (the drivers' `--pin-cpus first` applied `taskset -c 0`); the perf profile invocations report `pinning=0-7`. The echo campaign ran on loopback `127.0.0.1` with no CPU pinning and under `nix shell nixpkgs#nodejs_24` (Node v24.22.3, Tokio 1.54.2).

## Commands

Runtime suite (`runtime-88d4b13.txt`, 24 scenario/mode pairs × 3 repeats = 72 records):

```bash
nix develop -c bash bench/runtime.sh --iterations 1000 --repeats 3 --pin-cpus first
```

Workload suite (`workloads-88d4b13.txt`, 9 records; all shapes at their defaults):

```bash
nix develop -c bash bench/workloads.sh --iterations 1000 --repeats 3 --pin-cpus first
```

Echo calibration (`echo-88d4b13.txt`, 9 cycles = 3 paired cycles per mode, 8 connections × 10 000 round trips × 1024-byte payload, compiled client):

```bash
ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled
```

run under `nix shell nixpkgs#nodejs_24 -c bash -c 'cd ~/bench && ...'` with Node v24.22.3 and Tokio 1.54.2.

Perf profiles (`profile-*.txt`): `perf record -e cpu-clock -F 999 -o <out> -- <target>` for every target except `channel`, `mutex` and `semaphore`, which used `-F 4000`. `perf_event_paranoid=2`; user-space samples only, no callgraph. The exact command lines recorded in each profile file are:

```text
perf record -e cpu-clock -F 999 -o /tmp/b4-echo-cps.data -- .lake/build/bin/defuncEcho 18391 cps ; ./bench/echo-client 127.0.0.1 18391 8 20000 1024
perf record -e cpu-clock -F 999 -o /tmp/b4-echo-async.data -- .lake/build/bin/defuncEcho 18392 async ; ./bench/echo-client 127.0.0.1 18392 8 40000 1024
perf record -e cpu-clock -F 999 -o /tmp/b4-spawn-join-cps.data -- .lake/build/bin/perfBench --scenario spawn-join --mode cps --iterations 500000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 999 -o /tmp/b4-spawn-join-async.data -- .lake/build/bin/perfBench --scenario spawn-join --mode async --iterations 1500000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 999 -o /tmp/b4-cross-worker-wake-cps.data -- .lake/build/bin/perfBench --scenario cross-worker-wake --mode cps --iterations 100000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 999 -o /tmp/b4-owner-lane-cps.data -- .lake/build/bin/perfBench --scenario owner-lane --mode cps --iterations 60000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 999 -o /tmp/b4-mailbox-cps.data -- .lake/build/bin/perfBench --scenario mailbox --mode cps --iterations 100000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 999 -o /tmp/b4-workload-mailbox-loop.data -- .lake/build/bin/perfWorkloads --scenario mailbox-loop --mode cps --iterations 50000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 4000 -o /tmp/b4-channel-cps.data -- .lake/build/bin/perfBench --scenario channel --mode cps --iterations 1000000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 4000 -o /tmp/b4-mutex-cps.data -- .lake/build/bin/perfBench --scenario mutex --mode cps --iterations 1000000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 4000 -o /tmp/b4-semaphore-cps.data -- .lake/build/bin/perfBench --scenario semaphore --mode cps --iterations 1000000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 999 -o /tmp/b4-workload-pinned-serve.data -- .lake/build/bin/perfWorkloads --scenario pinned-serve --mode cps --iterations 20000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
perf record -e cpu-clock -F 999 -o /tmp/b4-workload-tcp-framed.data -- .lake/build/bin/perfWorkloads --scenario tcp-framed --mode cps --iterations 10000 --commit 88d4b1332c64fe48ab61c18a8dd114c243a4d61e
```

Only the text summaries (`profile-*.txt`) are shipped here; the underlying `perf.data` files are not retained in `bench/results/`. The echo profile server was stopped with `SIGTERM` after the client completed, so its `perf record` exited 143 with the data written.

## Load ranges recorded by the runs

- **Runtime suite:** 1-minute 0.22–0.28, 5-minute 0.34–0.35, 15-minute 0.18–0.19.
- **Workload suite:** 1-minute 0.22–0.52, 5-minute 0.33–0.40, 15-minute 0.18–0.21 (`pinned-serve` 0.52/0.40/0.21; `mailbox-loop` and `tcp-framed` 0.22/0.33/0.18).
- **Echo calibration:** 1-minute 0.67–0.89, 5-minute 0.46–0.52, 15-minute 0.23–0.26.
- **Perf profiles (before → after; `loadBefore/loadAfter` where a BENCH-RECORD line is present):**
  - `echo-cps`: 0.24/0.45/0.28 → 0.30/0.46/0.29
  - `echo-async`: 0.30/0.46/0.29 → 0.51/0.51/0.30
  - `spawn-join-cps`: 0.45/0.45/0.25 → 0.45/0.45/0.25
  - `spawn-join-async`: 0.45/0.45/0.25 → 0.50/0.46/0.25
  - `cross-worker-wake-cps`: 0.50/0.46/0.25 → 0.50/0.46/0.25
  - `owner-lane-cps`: 0.93/0.56/0.29 → 0.94/0.57/0.30
  - `mailbox-cps`: 0.93/0.56/0.29 → 0.93/0.56/0.29
  - `workload-mailbox-loop`: 0.94/0.57/0.30 → 0.94/0.57/0.30
  - `channel-cps`: 0.81/0.58/0.31 → 0.81/0.58/0.31
  - `mutex-cps`: 0.81/0.58/0.31 → 0.81/0.58/0.31
  - `semaphore-cps`: 0.83/0.59/0.31 → 0.83/0.59/0.31
  - `workload-pinned-serve`: 0.94/0.57/0.30 → 0.94/0.57/0.30
  - `workload-tcp-framed`: 0.94/0.57/0.30 → 0.94/0.57/0.30

## Observed issues and setup notes

- **Intermittent pinned-serve setup failure.** The `pinned-serve` workload invocation intermittently exits 2 with

  ```text
  perfWorkloads: setup: pinned-serve route task failed: Io.Listener.abortAccept: the listener's accept side was not stopped (native status 0)
  ```

  Observed in **3 of 13 observed `pinned-serve` invocations** across the campaign: the first full workload run failed at `pinned-serve` repeat 3 after 2 records; a direct 5-repeat loop failed on repeat 5; the first `pinned-serve` driver re-run failed at repeat 1; the next driver re-run succeeded all 3 repeats (the three records shipped here). Including the successful `--iterations 20000` profile invocation gives 13 observed pinned-serve invocations (3 failed, 10 succeeded). The timed span runs from t0 (after client connect/entered gates) to t1 (after the client handles finish and the route task's drain returns); setup and the post-close refused probes are outside that span, and the N=1000 row's ~140 us/op contains a non-scaling per-invocation component inside t0..t1 (client completion through route-task drain return, likely listener close/drain, not isolated by a controlled experiment). No source change was made; the flake is a recorded limit of this campaign.

- **Stack overflow on larger sync-loop profile runs.** Attempts to profile `channel`, `mutex` and `semaphore` at 2 000 000 and 4 000 000 iterations aborted with `Stack overflow detected. Aborting.` in the scenario process. The 1 000 000-iteration invocations profiled cleanly and are the three records shipped here.

- **Worker binary setup (no source change).** Prebuilt binaries carried a generic `/lib64` ELF interpreter unavailable on NixOS. On the worker the interpreter was patched with `patchelf --set-interpreter $(gcc -print-file-name=ld-linux-x86-64.so.2)` for `perfBench`, `perfWorkloads`, `defuncEcho` and `bench/echo-client`. Untracked `echo-client` and `echo-tokio` binaries present at the repository root were copied to `bench/echo-client` and `bench/echo-tokio/target/release/echo-tokio` for `bench/run.sh`. No tracked source file changed.

## File index

| file                                | producer                                                             | contents                                                                                               |
| ----------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `runtime-88d4b13.txt`               | `bench/runtime.sh` (`perfBench`)                                     | 72 `BENCH-RECORD` lines: 24 scenario/mode pairs × 3 repeats, calibration first                         |
| `workloads-88d4b13.txt`             | `bench/workloads.sh` (`perfWorkloads`)                               | 9 `BENCH-RECORD` lines: `pinned-serve`, `mailbox-loop`, `tcp-framed` × 3 repeats, with optional fields |
| `echo-88d4b13.txt`                  | `bench/run.sh --client compiled`                                     | 9 cycles: 1 \`order                                                                                    |
| `profile-echo-cps.txt`              | `perf record` on `defuncEcho cps` + compiled client                  | 2 261 samples; top self-time symbols and client `rps=52664.6`                                          |
| `profile-echo-async.txt`            | `perf record` on `defuncEcho async` + compiled client                | 979 samples; top self-time symbols and client `rps=153976.5`                                           |
| `profile-spawn-join-cps.txt`        | `perf record` on `perfBench --scenario spawn-join --mode cps`        | 2 227 samples at 500 000 iterations                                                                    |
| `profile-spawn-join-async.txt`      | `perf record` on `perfBench --scenario spawn-join --mode async`      | 2 514 samples at 1 500 000 iterations                                                                  |
| `profile-cross-worker-wake-cps.txt` | `perf record` on `perfBench --scenario cross-worker-wake --mode cps` | 2 900 samples at 100 000 iterations                                                                    |
| `profile-owner-lane-cps.txt`        | `perf record` on `perfBench --scenario owner-lane --mode cps`        | 2 380 samples at 60 000 iterations                                                                     |
| `profile-mailbox-cps.txt`           | `perf record` on `perfBench --scenario mailbox --mode cps`           | 1 963 samples at 100 000 iterations                                                                    |
| `profile-workload-mailbox-loop.txt` | `perf record` on `perfWorkloads --scenario mailbox-loop --mode cps`  | 992 samples at 50 000 iterations                                                                       |
| `profile-channel-cps.txt`           | `perf record` on `perfBench --scenario channel --mode cps`           | 3 143 samples at 1 000 000 iterations, 4 000 Hz                                                        |
| `profile-mutex-cps.txt`             | `perf record` on `perfBench --scenario mutex --mode cps`             | 2 011 samples at 1 000 000 iterations, 4 000 Hz                                                        |
| `profile-semaphore-cps.txt`         | `perf record` on `perfBench --scenario semaphore --mode cps`         | 2 007 samples at 1 000 000 iterations, 4 000 Hz                                                        |
| `profile-workload-pinned-serve.txt` | `perf record` on `perfWorkloads --scenario pinned-serve --mode cps`  | 1 787 samples at 20 000 iterations                                                                     |
| `profile-workload-tcp-framed.txt`   | `perf record` on `perfWorkloads --scenario tcp-framed --mode cps`    | 1 397 samples at 10 000 iterations                                                                     |
| `campaign-88d4b13.md`               | campaign record                                                      | this metadata sidecar: provenance, commands, load ranges, setup notes and file index                   |

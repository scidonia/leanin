# 64-connection and multi-worker saturation profile — measured on `3bd6967`

Campaign metadata sidecar for the paired 64-connection echo streams, deterministic
callgrind records, software `perf` cpu-clock profiles, CPU-time probe and
measurement-only scripts in this directory. The raw echo streams carry commit, node,
kernel, tokio, cores, pinning, cpuPlatform and load fields on their `summary|`,
`session|`, `pair|` and `order|` lines; the perf profile files carry the measured
commit, command, load, client record and full symbol report; the callgrind record
carries the run records, totals, bucket tables, top symbols and caller extracts. This
sidecar records the host/device shape, dates and windows, load ranges, setup notes,
exact commands, coverage and file index, observed results summary, decision note and
limits.

## Provenance

- **Measured commit:** `3bd69674583395742d9953d97a94a9b7fa814949` (`3bd6967`, merge
  v0.26.1 patch into release/0.27.0; includes the v0.26.1 raw-registry slice A).
- **Measured code revision:** `3bd6967` with only the documentation and measurement
  record edits under `docs/PERFORMANCE.md` and `bench/results/` uncommitted. The
  measurement changed no runtime source (`LeanIn/`, `c/`), `README.md`, `bench/run.sh`,
  `bench/PROTOCOL.md` or existing `bench/results/` files; the follow-up PERFORMANCE
  layout integration updates only the section-pin tests
  `tests/echo-allocation-contract.md`/`.sh` and
  `tests/machine-direct-connection-contract.md`/`.sh` (raw measurement records unchanged).
- **Date and UTC windows:** 2026-12-19.
  - Paired echo sweep: 15:56:52Z–15:59:44Z (w1 15:56:52–15:57:26Z; w2
    15:57:26–15:58:08Z; w4 15:58:08–15:58:56Z; w8 15:58:56–15:59:44Z).
  - Callgrind: 16:02:15Z–16:03:30Z (main async w1/w2/w4/w8, cps-w1, vm-w1 16:02:15–16:02:52Z;
    async repeat w1/w2/w4/w8 16:03:07–16:03:30Z).
  - Perf cpu-clock profiles: 16:03:51Z–16:08:13Z (server profiles async-w1/w2/w4/w8,
    cps-w1, cps-w8, vm-w1 16:03:51–16:04:49Z; client-async-w8 16:05:48–16:05:59Z;
    ceiling-server 16:07:47Z; client-ceiling 16:08:12–16:08:13Z).
  - CPU-time probe: ran between the perf and client-ceiling profile measurements; the
    probe line records load before/after but no separate UTC timestamp, and its raw
    stream is committed as `bench/results/cpu-c275-3bd6967.txt`.
- **Host shape:** shared host `guanyin`; kernel `6.18.68`; OS NixOS 27.05 (Axolotl);
  AMD Ryzen 9 7950X3D 16-Core Processor; 32 online logical CPUs (`0-31`); 124 GiB RAM;
  no CPU pinning (`Cpus_allowed_list 0-31`); loopback `127.0.0.1`; no cloud worker
  created, reused or deleted. The host was shared and other jobs were active throughout
  (see load ranges below).
- **Tools:** `perf` 7.3.9; `valgrind` 3.27.1 (`callgrind`); `perf_event_paranoid=2`;
  Node `v24.22.3`; Tokio `1.54.2`; rustc/cargo builds resolved through
  `nix shell nixpkgs#rustc nixpkgs#cargo`; compiled Rust client `bench/echo-client`;
  compiled `defuncEcho` at `.lake/build/bin/defuncEcho`.
- **Builds before the sweep (recorded exit 0):**
  - `nix develop -c lake build defuncEcho perfBench` (129 jobs, exit 0);
  - `nix shell nixpkgs#rustc nixpkgs#cargo -c rustc -O bench/echo-client.rs -o bench/echo-client`;
  - `nix shell nixpkgs#rustc nixpkgs#cargo -c cargo build --release --manifest-path bench/echo-tokio/Cargo.toml`.
  Build output and the client/tokio build logs, and the client/tokio rc files, were kept
  in external scratch outside the repository (the rc files contain `0`).
- **Tree state:** `HEAD` was `3bd69674583395742d9953d97a94a9b7fa814949`; the only
  untracked paths at campaign end were the prebuilt artifacts `bench/echo-client` and
  `bench/echo-tokio/target/` plus the new measurement records under `bench/results/`
  listed below. Raw callgrind dumps and annotations, perf `.data` files, echo
  metadata/stderr captures and scratch helper scripts remained in external scratch
  outside the repository; the shipped streams, reports and records are those listed
  below.
  The prebuilt untracked artifacts `bench/echo-client` and `bench/echo-tokio/target/`
  were present during the measurements and were removed afterward, after the raw
  records were captured. The worktree `.lake/` build directory was retained and
  warmed during the measurements and was removed afterward, after the raw records
  were captured.

## Load ranges

All values are 1/5/15-minute `/proc/loadavg` snapshots recorded in the raw streams and
profile/run records. The shared host ran other jobs throughout.

- **Paired echo, computed from the raw `session|` `loadBefore`/`loadAfter` fields:**
  - w1: `7.95–15.99 / 9.85–11.58 / 11.39–11.92`
  - w2: `14.72–20.20 / 11.58–12.94 / 11.92–12.35`
  - w4: `20.20–27.64 / 12.94–15.97 / 12.35–13.41`
  - w8: `20.14–26.55 / 15.75–16.00 / 13.40–13.51`
  - whole echo sweep: `7.95–27.64 / 9.85–16.00 / 11.39–13.51`
- **Callgrind (main and repeat `CG|` records):** `11.71–21.00 / 13.91–16.24 / 13.15–14.01`.
- **Perf cpu-clock (`PERF|`/`PERFCLIENT|` records):** `14.15–17.09 / 15.18–15.89 / 13.78–14.36`.
- **CPU-time probe:** `14.18–14.57 / 15.13–15.23 / 13.85–13.88`.

## Setup notes (no tracked source change)

- **Harness unchanged.** `bench/run.sh` and `bench/PROTOCOL.md` are byte-identical to
  `3bd6967`; every echo shape uses existing knobs (`ROUNDS`, `CONNS`, `REQS`,
  `PAYLOAD`, `--client compiled`, `--lean-workers`, `--tokio-workers`). No runtime,
  test, driver or existing result file changed.
- **Echo shape.** 64 connections × 2000 rounds per connection (`rounds=128000` per
  session) × 1024 bytes, compiled Rust client, loopback `127.0.0.1`, local topology,
  `ROUNDS=9` giving 3 paired cycles per mode (`async`, `cps`, `vm`) in the A/B/C/D order
  LeanIn / Node / Tokio / ceiling. LeanIn runs `leanWorkers=N` and `leanCarriers=N`;
  Tokio runs `multi_thread` at `tokioWorkers=N`; Node runs single-threaded
  (`nodeWorkers=1`); the ceiling arm is the compiled Rust echo client acting as server
  and client (`bench/echo-client --serve` driven by the same compiled client). Every
  stream's `summary|` line carries `commit=3bd6967`, `node=v24.22.3`, `kernel=6.18.68`,
  `tokio=1.54.2`, `client=compiled`, `serverHost=127.0.0.1`, `topology=local`,
  `cores=32`, `pinning=0-31`, `cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor`.
- **Callgrind shape.** Server-only, `valgrind --tool=callgrind --instr-atstart=no
  --dump-instr=yes --callgrind-out-file=<scratch>/<label>.cg .lake/build/bin/defuncEcho
  <port> <mode> --workers <n>`, instrumentation enabled with `callgrind_control -i on`
  only for the client phase, client `bench/echo-client 127.0.0.1 <port> 64 32 1024`
  (2048 requests), then `callgrind_control -i off` and `--dump`. Labels: async
  workers 1, 2, 4, 8 main and repeat; cps workers 1; vm workers 1. Main and repeat
  outputs share the same external scratch directory under distinct labels.
- **Perf shape.** Software `cpu-clock` at 999 Hz, user-space self-time symbols only,
  no callgraph, no kernel stacks. Server profiles: 64 connections × 8000 rounds per
  connection (512000 client rounds) × 1024 bytes for async workers 1/2/4/8 and vm
  worker 1; cps workers 1 and 8 use 64 connections × 4000 rounds per connection
  (256000 client rounds) × 1024 bytes. Client profile `client-async-w8` profiles the
  compiled client against `defuncEcho async --workers 8` at 64×8000×1024. Ceiling
  profiles use `bench/echo-client --serve 127.0.0.1 19943` as server for
  `ceiling-server` and `bench/echo-client 127.0.0.1 19944 64 8000 1024` as client
  against `bench/echo-client --serve 127.0.0.1 19944` for `client-ceiling`. `perf
  record` was stopped with `SIGINT` after the client completed (`perf-record-rc=130`
  on the recorded host, `client-rc=0`; the harness accepts signal-stop statuses 130 or
  143 after client success). The shipped profile files include the full symbol report
  generated by `perf report --stdio --no-children --percent-limit 0 --sort symbol -i
  <data>`, written to `<outdir>/<label>.report.txt` by the harness; no separate 0.05%
  summary report is used, and bucket sums were computed from that full report.
- **CPU probe shape.** 64 connections × 2000 rounds per connection (128000 requests)
  × 1024 bytes, compiled client, server CPU read from `/proc/<pid>/task/*/stat` before
  and after the client phase and client CPU from `resource.getrusage(RUSAGE_CHILDREN)`
  deltas. The ceiling probe starts `bench/echo-client --serve 127.0.0.1 <port>` and
  records `server_cpu_s=0.000` because its per-connection threads exit before sampling;
  the client CPU and wall are measured and that server-CPU limit is carried in the
  record.
- **Measurement-only scripts.** `c275-profile-harness-3bd6967.sh` is the parameterized
  copy of the scratch `cg`/`perf`/`perfclient` runner; it checks every instrumentation,
  dump, data-file and report step, writes the full symbol report to
  `<outdir>/<label>.report.txt`, and fails with `PROFILE-ERROR|label=...|stage=...`
  context on any failure. `c275-cpu-probe.py` is the parameterized CPU probe; it
  checks the server process is alive before each sample, fails with
  `PROBE-ERROR|label=...|stage=...|pid=...|context=...` and no `CPU|` row when task
  enumeration or stat read/parse fails (including a vanished TID), and prints the
  normal row only for complete samples. `c275-buckets.py` combines the callgrind and
  perf bucket classifiers. The callgrind
  parser captures full symbol names including spaces, strips the file prefix once in
  self and tree rows, and prints `SELF_IR`, `UNACCOUNTED_IR` and `COMPLETENESS`; all
  ten raw `cg-final` labels (async w1/w2/w4/w8 main + repeat, cps-w1, vm-w1) were
  regenerated with `UNACCOUNTED_IR=0` (`COMPLETENESS=ok`). The committed
  `c275-buckets.py perf` reproduces the shipped profile bucket rows (the only printed
  difference is the `FILE=` input path when run from another path).

## Commands

All commands ran from the repository worktree on `3bd6967` using the Nix wrappers shown
below (measured host versions: perf 7.3.9, valgrind 3.27.1, Node v24.22.3, Tokio
1.54.2). Per-run scratch captures (build logs, echo metadata/stderr, raw perf `.data`
and callgrind dumps/annotations) stayed in external scratch outside the repository;
the shipped streams and full symbol reports are listed under Coverage and file index.

Builds and environment setup:

```bash
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
nix develop -c lake build defuncEcho perfBench
nix shell nixpkgs#rustc nixpkgs#cargo -c bash -c '
  rustc -O bench/echo-client.rs -o bench/echo-client
  cargo build --release --manifest-path bench/echo-tokio/Cargo.toml
'
```

Paired echo sweep (four separate invocations; each stream is 75 lines with
`order|`, 36 `session|`, 27 `pair|` and 11 `summary|` lines, stderr empty and rc=0):

```bash
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c '
  export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 1 --tokio-workers 1
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 2 --tokio-workers 2
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 4 --tokio-workers 4
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 8 --tokio-workers 8
'
```

Callgrind (shipped parameterized harness
`bench/results/c275-profile-harness-3bd6967.sh cg <label> <port> <conns> <rounds>
<workers> <mode> <server> <client> <outdir>`; run through the dev shell for
valgrind and callgrind_control):

```bash
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
mkdir -p /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w1     19801 64 32 1 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w2     19802 64 32 2 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w4     19804 64 32 4 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w8     19808 64 32 8 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg cps-w1       19811 64 32 1 cps   .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg vm-w1        19812 64 32 1 vm    .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w1-rep 19821 64 32 1 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w2-rep 19822 64 32 2 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w4-rep 19824 64 32 4 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w8-rep 19828 64 32 8 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
```

Per-label annotation and bucket extract (raw callgrind dumps and annotations are
external scratch; the committed parser regenerates the bucket files with
`UNACCOUNTED_IR=0`):

```text
nix develop -c callgrind_annotate --inclusive=no --auto=no --threshold=100 <outdir>/<label>.cg.1 > <outdir>/<label>.self.txt
nix develop -c callgrind_annotate --inclusive=yes --tree=both --auto=no --threshold=100 <outdir>/<label>.cg.1 > <outdir>/<label>.tree.txt
nix shell nixpkgs#python3 -c python3 bench/results/c275-buckets.py cg <outdir>/<label>.self.txt <outdir>/<label>.tree.txt > <outdir>/<label>.buckets.txt
```

Perf cpu-clock server profiles (shipped parameterized harness
`bench/results/c275-profile-harness-3bd6967.sh perf <label> <port> <conns> <rounds>
<workers> <mode> <server> <client> <perf> <outdir>`; resolves `perf` through Nix and
writes `<outdir>/<label>.data` and the full symbol report
`<outdir>/<label>.report.txt`):

```bash
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
PERF="$(nix shell nixpkgs#perf -c sh -c 'command -v perf')"
mkdir -p /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w1 19901 64 8000 1 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w2 19902 64 8000 2 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w4 19904 64 8000 4 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w8 19908 64 8000 8 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf cps-w1   19911 64 4000 1 cps   .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf cps-w8   19918 64 4000 8 cps   .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf vm-w1    19912 64 8000 1 vm    .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
```

Perf client and ceiling profiles:

```bash
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
PERF="$(nix shell nixpkgs#perf -c sh -c 'command -v perf')"
mkdir -p /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perfclient client-async-w8 19941 64 8000 8 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf       ceiling-server  19943 64 8000 0 server "bench/echo-client --serve" bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perfclient client-ceiling   19944 64 8000 0 server "bench/echo-client --serve" bench/echo-client "$PERF" /tmp/c275-repro-perf
```

The underlying `perf record` and full-report commands for a label are:

```bash
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
PERF="$(nix shell nixpkgs#perf -c sh -c 'command -v perf')"
OUTDIR=/tmp/c275-repro-perf
"$PERF" record -e cpu-clock -F 999 -o "$OUTDIR/<label>.data" -- <server-command>
"$PERF" report --stdio --no-children --percent-limit 0 --sort symbol -i "$OUTDIR/<label>.data" > "$OUTDIR/<label>.report.txt"
nix shell nixpkgs#python3 -c python3 bench/results/c275-buckets.py perf "$OUTDIR/<label>.report.txt"
```

CPU-time probe (shipped parameterized copy
`bench/results/c275-cpu-probe.py <label> <port> <conns> <rounds> <payload> <workers>
<mode> <server> <client>`), run through the Python Nix shell; the recorded raw stream
is committed as `bench/results/cpu-c275-3bd6967.txt` and the commands below reproduce
the `CPU|` rows on stdout:

```bash
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
nix shell nixpkgs#python3 -c bash -c '
  python3 bench/results/c275-cpu-probe.py async-w1 19921 64 2000 1024 1 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py async-w2 19922 64 2000 1024 2 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py async-w4 19924 64 2000 1024 4 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py async-w8 19928 64 2000 1024 8 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py cps-w1   19931 64 2000 1024 1 cps   .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py cps-w8   19938 64 2000 1024 8 cps   .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py vm-w1    19932 64 2000 1024 1 vm    .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py ceiling  19933 64 2000 1024 0 server bench/echo-client bench/echo-client
'
```

## Coverage and file index

| file | lines | contents / measured scope | load 1/5/15 |
| --- | ---: | --- | --- |
| `echo-c275-3bd6967-w1.txt` | 75 | commit `3bd6967`, 64 connections × 2000 rounds × 1024 B, ROUNDS=9 (3 paired cycles per mode), LeanIn/Tokio workers 1, compiled client; 1 `order\|`, 36 `session\|`, 27 `pair\|`, 11 `summary\|`; no blank/error lines; stderr empty, rc=0 | 7.95–15.99 / 9.85–11.58 / 11.39–11.92 |
| `echo-c275-3bd6967-w2.txt` | 75 | same at workers 2; same line composition; stderr empty, rc=0 | 14.72–20.20 / 11.58–12.94 / 11.92–12.35 |
| `echo-c275-3bd6967-w4.txt` | 75 | same at workers 4; same line composition; stderr empty, rc=0 | 20.20–27.64 / 12.94–15.97 / 12.35–13.41 |
| `echo-c275-3bd6967-w8.txt` | 75 | same at workers 8; same line composition; stderr empty, rc=0 | 20.14–26.55 / 15.75–16.00 / 13.40–13.51 |
| `cpu-c275-3bd6967.txt` | 29 | measured commit/full/short, date, host shape, exact probe commands and 64×2000×1024 B note, followed by the eight raw `CPU\|` rows exactly as captured (async w1/w2/w4/w8, cps w1/w8, vm w1, ceiling) | 14.18–14.57 / 15.13–15.23 / 13.85–13.88 |
| `callgrind-c275-3bd6967.txt` | 3761 | metadata, commands, bucket rules, main+repeat run records, bucket tables with `SELF_IR`/`UNACCOUNTED_IR=0`/`COMPLETENESS=ok`, top self/by-bucket symbols and caller extracts for async w1/w2/w4/w8, cps-w1, vm-w1 (2048 requests each) | 11.71–21.00 / 13.91–16.24 / 13.15–14.01 |
| `profile-c275-async-w1.txt` | 141 | server `perf record -e cpu-clock -F 999`, 64×8000×1024, workers 1, full symbol report | 16.03 15.59 13.85 → 15.54 15.50 13.83 |
| `profile-c275-async-w2.txt` | 207 | server, 64×8000×1024, workers 2, full symbol report | 15.54 15.50 13.83 → 15.26 15.44 13.82 |
| `profile-c275-async-w4.txt` | 251 | server, 64×8000×1024, workers 4, full symbol report | 15.16 15.42 13.82 → 14.98 15.38 13.82 |
| `profile-c275-async-w8.txt` | 247 | server, 64×8000×1024, workers 8, full symbol report | 14.98 15.38 13.82 → 14.17 15.18 13.78 |
| `profile-c275-cps-w1.txt` | 243 | server, 64×4000×1024, workers 1, full symbol report | 14.17 15.18 13.78 → 14.80 15.29 13.82 |
| `profile-c275-cps-w8.txt` | 353 | server, 64×4000×1024, workers 8, full symbol report | 14.80 15.29 13.82 → 15.35 15.41 13.88 |
| `profile-c275-vm-w1.txt` | 148 | server, 64×8000×1024, workers 1, full symbol report | 15.35 15.41 13.88 → 15.32 15.40 13.89 |
| `profile-c275-client-async-w8.txt` | 38 | compiled client profiled against async workers 8, 64×8000×1024, full symbol report | 17.09 15.71 14.07 → 17.04 15.77 14.12 |
| `profile-c275-client-ceiling.txt` | 41 | compiled client profiled against ceiling peer, 64×8000×1024, full symbol report | 14.15 15.54 14.28 → 14.15 15.54 14.28 |
| `profile-c275-ceiling-server.txt` | 37 | ceiling peer `bench/echo-client --serve` profiled as server, 64×8000×1024, full symbol report | 15.46 15.89 14.36 → 15.46 15.89 14.36 |
| `campaign-c275-3bd6967.md` | this file | campaign metadata sidecar: provenance, load, setup, commands, coverage, results summary, decision note, limits | all above |
| `c275-profile-harness-3bd6967.sh` | 283 | parameterized `cg` / `perf` / `perfclient` runner; validates labels before any path use, checks instrumentation, dump, data and report steps, writes `<outdir>/<label>.report.txt` full report and fails with `PROFILE-ERROR` context | — |
| `c275-cpu-probe.py` | 176 | parameterized server/client CPU-time probe; strict alive/task-stat validation with `PROBE-ERROR` failure context and no `CPU\|` row on failure | — |
| `c275-buckets.py` | 303 | combined callgrind (`cg`) and perf (`perf`) bucket classifier; prints `SELF_IR`/`UNACCOUNTED_IR`/`COMPLETENESS` and captures space-containing symbols | — |

External scratch outside the repository (not committed) holds the raw outputs and
scratch helpers:

```text
/tmp/c275/perf-final/<label>.{data,report.txt,full.txt,run.txt,buckets.txt,server.log,client.log}
/tmp/c275/cg-final/<label>.{cg,cg.1,self.txt,tree.txt,buckets.txt,run.txt,server.log}
/tmp/c275/cg/ /tmp/c275/perf/ (pilot runs)
external scratch helper scripts (not committed; committed copies in bench/results/)
/tmp/c275-echo-w{1,2,4,8}.{meta,err}
/tmp/c275-build.log /tmp/c275-build2.log /tmp/c275-client-build.log /tmp/c275-tokio-build.log
/tmp/c275-client.rc /tmp/c275-tokio.rc
/tmp/c275-repro-cg/<label>.{cg,cg.1,self.txt,tree.txt,buckets.txt,run.txt,server.log}
/tmp/c275-repro-perf/<label>.{data,report.txt,server.log}
```
The echo streams contain exactly one record per line and no blank lines; no
`setup-error|`, failure or incomplete line appears, stderr is empty for all four and
all four `meta` files record `rc=0`. Every `summary|` line carries `commit=3bd6967`;
the profile files carry the commit on their `# measured on:` line; the callgrind
record carries it on its header.

## Observed results summary

### Paired 64-connection echo (medians of 3 paired cycles; same-cycle ratios)

Each ratio below is the same-invocation `pair|` ratio (peer rps ÷ LeanIn rps);
`ceiling` is the compiled Rust echo server/client control arm. Values are medians
with the 3-cycle range for LeanIn; ratio columns are 3-cycle min–max. Full per-cycle
rows are in the four echo streams and the tables in `docs/PERFORMANCE.md` §20.3.

| workers | mode | LeanIn median rps (range) | Node median rps | Tokio median rps | ceiling median rps | Node/LeanIn | Tokio/LeanIn | ceiling/LeanIn |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | async | 122419.7 (121753.1–135452.5) | 114265.4 | 164403.1 | 1261601.7 | 0.874–0.935 | 1.316–1.343 | 9.597–10.362 |
| 1 | cps | 57612.6 (56576.6–58182.2) | 109648.0 | 170046.3 | 1244660.0 | 1.203–2.092 | 2.226–3.006 | 20.385–22.765 |
| 1 | vm | 135636.4 (115904.4–140822.1) | 111856.5 | 145007.6 | 1122220.6 | 0.747–0.965 | 1.048–1.251 | 7.969–9.411 |
| 2 | async | 76571.8 (76130.5–79858.2) | 114734.1 | 272550.2 | 1287070.1 | 1.437–1.591 | 3.109–3.568 | 14.702–18.937 |
| 2 | cps | 34055.7 (32733.9–34539.8) | 112253.9 | 277032.3 | 1317424.9 | 3.296–3.373 | 8.021–8.660 | 34.946–38.684 |
| 2 | vm | 73974.6 (67514.3–83170.1) | 112247.8 | 252328.3 | 1140490.4 | 0.699–1.617 | 2.655–3.589 | 9.236–16.151 |
| 4 | async | 52325.8 (49642.9–57672.2) | 99073.1 | 333224.0 | 888046.7 | 1.506–1.996 | 3.554–7.087 | 13.258–19.370 |
| 4 | cps | 26290.5 (24316.0–26575.3) | 100686.1 | 423534.1 | 1119941.9 | 3.830–4.293 | 15.937–16.678 | 39.372–50.346 |
| 4 | vm | 57735.1 (53226.3–70101.7) | 87857.4 | 321991.8 | 1015442.8 | 1.522–1.632 | 4.343–6.394 | 15.610–17.588 |
| 8 | async | 50315.3 (48997.2–53056.1) | 114096.5 | 574110.7 | 1326574.6 | 2.172–2.319 | 7.055–11.410 | 22.835–26.620 |
| 8 | cps | 23772.1 (22995.3–25322.2) | 120478.9 | 576130.8 | 1408929.0 | 4.727–5.068 | 23.936–24.236 | 56.801–59.268 |
| 8 | vm | 50369.0 (48064.1–55484.6) | 117989.9 | 586251.8 | 1407984.7 | 2.127–2.420 | 10.799–12.197 | 27.304–28.268 |

At 64 connections LeanIn `async` is 122.4k rps at 1 carrier and 50.3k rps at 8
carriers (medians of this sweep); the same-cycle ceiling control is 0.89–1.41M rps
and the ceiling/LeanIn ratio is 9.60–10.36 at w1 rising to 22.84–26.62 at w8, so
this regime is not client/ceiling-limited. Node stays roughly 99–120k rps across the
sweep, while Tokio `multi_thread` moves from 164.4k rps at w1 to 574.1k rps at w8.
No cross-run speedup is claimed; these are medians of separate worker-count
invocations and same-cycle pair ratios.

### CPU-time probe (server vs client vs ceiling)

All rows: 64 connections × 2000 rounds per connection = 128000 requests × 1024 bytes,
compiled client; raw rows are committed in `bench/results/cpu-c275-3bd6967.txt`.
Server CPU from `/proc/<pid>/task/*/stat`, client CPU from `RUSAGE_CHILDREN` delta;
`µs/request` divides CPU seconds by 128000. The ceiling
server is the Rust echo instrument; its per-connection threads exit before sampling,
so `server_cpu_s=0.000` is not a measured server cost (see limits).

| label | mode | workers | wall s | server CPU s | client CPU s | server µs/req | client µs/req | rps | load before → after (1/5/15) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| async-w1 | async | 1 | 1.066 | 0.680 | 0.864 | 5.31 | 6.75 | 120185.0 | 14.57 15.23 13.88 → 14.57 15.23 13.88 |
| async-w2 | async | 2 | 1.648 | 1.820 | 0.850 | 14.22 | 6.64 | 77739.0 | 14.57 15.23 13.88 → 14.28 15.16 13.86 |
| async-w4 | async | 4 | 1.868 | 3.020 | 0.830 | 23.59 | 6.48 | 68560.5 | 14.28 15.16 13.86 → 14.28 15.16 13.86 |
| async-w8 | async | 8 | 2.428 | 5.670 | 0.855 | 44.30 | 6.68 | 52737.0 | 14.28 15.16 13.86 → 14.18 15.13 13.85 |
| cps-w1 | cps | 1 | 2.321 | 1.910 | 0.904 | 14.92 | 7.06 | 55175.9 | 14.18 15.13 13.85 → 14.18 15.13 13.85 |
| cps-w8 | cps | 8 | 5.777 | 14.080 | 1.001 | 110.00 | 7.82 | 22160.4 | 14.18 15.13 13.85 → 14.43 15.15 13.88 |
| vm-w1 | vm | 1 | 1.951 | 1.050 | 1.097 | 8.20 | 8.57 | 65744.7 | 14.43 15.15 13.88 → 14.43 15.15 13.88 |
| ceiling | server (Rust echo) | 0 | 0.186 | 0.000 (not sampled) | 0.745 | — | 5.82 | 694526.3 | 14.43 15.15 13.88 → 14.43 15.15 13.88 |

Async server CPU per request grows from 5.31 µs at w1 to 44.30 µs at w8 while client
CPU stays 0.830–0.864 s and the ceiling row completes at 0.186 s wall / 0.745 s client
CPU; the CPU probe therefore separates server-side cost growth from a flat client
cost, with the ceiling control bounding the client side.

### Callgrind totals and buckets (2048 requests per label; main and repeat)

| label | workers | total Ir | Ir/req | repeat total Ir | repeat Ir/req | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| async-w1 | 1 | 21910508 | 10698 | 21889587 | 10688 | 31.43% | 8.88% | 1.41% | 41.35% | 16.92% |
| async-w2 | 2 | 54281242 | 26505 | 55375309 | 27039 | 42.00% | 11.37% | 10.65% | 23.70% | 12.29% |
| async-w4 | 4 | 58894569 | 28757 | 58905905 | 28763 | 39.09% | 12.82% | 10.08% | 26.45% | 11.57% |
| async-w8 | 8 | 69350330 | 33862 | 69213298 | 33796 | 34.24% | 15.23% | 9.26% | 30.99% | 10.29% |
| cps-w1 | 1 | 212380177 | 103701 | — | — | 53.58% | 5.27% | 16.33% | 10.08% | 14.74% |
| vm-w1 | 1 | 23738156 | 11591 | — | — | 31.20% | 8.19% | 1.30% | 38.21% | 21.10% |

All ten main and repeat labels report `UNACCOUNTED_IR=0` (`COMPLETENESS=ok`, self sum
equals `TOTAL_IR`); the parser captures full names including spaces, led by
`lean::lean_del_core_other(lean_object*, unsigned char, lean_object*)` (802,175 self
Ir / 3.66% at async-w1 through 1,853,923 / 2.67% at async-w8 and 4,431,680 / 2.09% at
cps-w1) and `_mi_malloc_generic(mi_theap_s*, unsigned long, unsigned long,
mi_page_s**)` (190,689 / 0.87% at async-w1 to 417,126 / 0.60% at async-w8).
Async per-request instructions rise from 10,698 at w1 to 33,862 at w8 (repeat
10,688 to 33,796), with scheduler/executor 1.41% → 9.26%, locks/syscalls 8.88% →
15.23%, heap/refcount/GC 31.43% → 34.24% and loop/libuv/FFI 41.35% → 30.99% (falling
share but larger absolute count, 9.06M → 21.49M self Ir, with `ctx_acquire`,
`ctx_owner_check`, `ctx_release` and `np_uv_ctx_wheel_wake` appearing at w≥2).
Per-shape calls/symbols and caller arcs are in `callgrind-c275-3bd6967.txt` and
`docs/PERFORMANCE.md` §20.5. cps-w1 is heap/refcount/GC-dominated (53.58%, with
`lean_mark_mt` 36,040,745 self Ir / 16.97%, `lean_dec_ref_cold` 35,551,473 / 16.74%
and `lean::lean_del_core_other(...)` 4,431,680 / 2.09%) and its main stop/cancel
symbols total about 6.6% (removeStopHook 8,288,828 / 3.90%); async stop/cancel
symbols are each below 0.1% of total self Ir (combined 0.13–0.32% across w1–w8).
`np_ctx_raw_take_t` and `np_ctx_raw_register_t` calls stay at 4,160 each across
w1–w8.

### Perf cpu-clock bucket shares (user-space self-time)

Percentages are shares of the sampled `cpu-clock:u` event across the listed symbol
rows (the listed total is 99.66–100.14% of the event count; see the profile files for
the exact sample counts and full symbol report). Self-time shares are not paired
ratios.

| profile | file | samples | client rps | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| async w1 | `profile-c275-async-w1.txt` | 757 | 124940.5 | 25.77% | 31.16% | 1.04% | 30.38% | 11.59% |
| async w2 | `profile-c275-async-w2.txt` | 4828 | 78314.5 | 39.48% | 22.64% | 8.93% | 17.77% | 11.01% |
| async w4 | `profile-c275-async-w4.txt` | 8803 | 65074.3 | 34.36% | 25.91% | 13.23% | 18.06% | 8.38% |
| async w8 | `profile-c275-async-w8.txt` | 15747 | 51737.2 | 31.27% | 27.77% | 16.27% | 17.31% | 7.47% |
| cps w1 | `profile-c275-cps-w1.txt` | 2905 | 52996.8 | 49.56% | 11.77% | 13.66% | 10.69% | 13.98% |
| cps w8 | `profile-c275-cps-w8.txt` | 23597 | 20804.8 | 40.87% | 12.03% | 17.14% | 11.68% | 18.12% |
| vm w1 | `profile-c275-vm-w1.txt` | 848 | 123831.0 | 24.07% | 33.04% | 0.24% | 29.51% | 13.28% |
| client-async-w8 | `profile-c275-client-async-w8.txt` | 418 | 48203.4 | 0.00% | 86.13% | 0.00% | 0.00% | 13.87% |
| client-ceiling | `profile-c275-client-ceiling.txt` | 645 | 1323384.5 | 0.00% | 89.77% | 0.00% | 0.00% | 10.26% |
| ceiling-server | `profile-c275-ceiling-server.txt` | 616 | 1415587.1 | 0.00% | 94.32% | 0.00% | 0.00% | 5.69% |

Space-containing heap/refcount/GC symbols also appear in the perf profiles:
`async-w1` lists `_mi_malloc_generic(...)` 1.85%, `lean::fix_args(...)` 0.66% and
`lean::lean_del_core_other(...)` 0.53%; `async-w8` lists
`lean::lean_del_core_other(...)` 1.47% and `_mi_malloc_generic(...)` 0.37%; `cps-w1`
lists `lean::lean_del_core_other(...)` 1.45% and `_mi_malloc_generic(...)` 0.52%.
Top async-w1 symbols: `__syscall_cancel_arch_end` 23.12%, `mi_free` 3.83%,
`apply_submits` 3.70%, `__memmove_avx512_unaligned_erms` 3.57%,
`lean_alloc_small_object_core` 3.43%, `mi_malloc` 3.17%, `lean_free_object` 2.91%,
`np_uv_ctx_writev_t` 2.91%, `pthread_mutex_lock` 2.51%. Top async-w8 symbols:
`lean_dec_ref_cold` 7.06%, `__GI___lll_lock_wake` 5.51%, `lean_st_ref_get` 4.55%,
`pthread_mutex_lock` 4.25%, `mi_free` 3.85%, `carrierShift` repeat loop 3.65%,
`popInject` 3.18%, `lean_alloc_small_object_core` 2.94%, `mi_free_block_mt` 2.81%.
cps-w1 is led by `lean_dec_ref_cold` 18.83%, `lean_mark_mt` 9.09%,
`l_List_reverseAux___redArg` 7.13%, `lean_alloc_small_object_core` 6.09% and
`mi_free` 6.09%; client and ceiling profiles are syscall-bound (86.13–94.32%
locks/syscalls). The full top-symbol lists are in the profile files and
`docs/PERFORMANCE.md` §20.6.

## Decision note

Choose **another bounded optimization** before #261 slice B or #188: target the
multi-carrier shared-executor dispatch/wake path — `Executor.popInject` /
`tryPushInjectRaw` / `stealInto` per-item ST-ref/mark_mt and allocation/Deque churn,
and cross-carrier loop-context handoff (`ctx_acquire` / `ctx_owner_check` /
`np_uv_ctx_wheel_wake` / `ctx_release`), with owner-affinity / batching / lower
per-item state where feasible; bound the scope and preserve existing contracts.

Rationale from the recorded evidence (all on `3bd6967`): at 64 connections LeanIn
`async` is 122.4k rps at 1 carrier and 50.3k rps at 8 carriers (medians of the w1/w8
paired sweeps), while the same-cycle ceiling control is 0.89–1.41M rps and Tokio
`multi_thread` moves from 164.4k to 574.1k rps across the sweep; server CPU per
request grows 5.31 → 44.30 µs from w1 to w8 while client CPU stays 0.830–0.864 s;
callgrind per-request Ir grows 10,698 → 33,862 with scheduler/executor 1.41% → 9.26%,
locks/syscalls 8.88% → 15.23%, heap/refcount/GC 31.43% → 34.24% (including
`lean::lean_del_core_other(...)` 802,175 → 1,853,923 self Ir) and loop/libuv/FFI
41.35% → 30.99% (absolute 9.06M → 21.49M self Ir) with `ctx_acquire` 4,615,433 self
Ir / 49,358 calls, `ctx_owner_check` 2,377,320 / 32,658, `np_uv_ctx_wheel_wake`
2,486,457 / 38,646 and `ctx_release` 841,347 / 49,491 at w8, plus `popInject`/`tryPushInjectRaw`
per-item `lean_mark_mt`/`lean_dec_ref_cold` and Deque/Task allocation callers
(`lean_dec_ref_cold`: popInject 17,202, tryPushInjectRaw boxed 17,152 + lam 12,864,
Conn_deliverOn 12,480, Conn_specImpl boxed 10,560; `lean_alloc_small_object_core`:
recvRawTicket 14,784, freshTicket 12,672, Deque.pop 12,569, attemptPinned 9,479,
popInject lam 8,601, Deque.push 8,576, route_cell_acquire 8,448; `lean_mark_mt`:
lean_st_ref_swap 9,520; `pthread_mutex_lock`: uv_mutex_lock 86,598 +
std::__1::mutex::lock 18,488). `#261 slice B` targets per-awaited-raw-op
stop/cancel/IO.Ref churn: async stop/cancel symbols are each <0.1% of total self Ir
(combined 0.13–0.32%) and `np_ctx_raw_take_t` / `np_ctx_raw_register_t` calls stay at
4,160 each across w1–w8, while cps-w1 has its main stop/cancel symbols at about 6.6%
(removeStopHook alone 3.90%) and cps-w8 scheduler/executor is 17.14%, so slice B
remains relevant to CPS/H2 served paths but does not explain the 64-connection
multi-worker degradation. `#188` is the deeper design-first machine-entry executor
substrate (prerequisite #185/#186) and is not next while a bounded
dispatch/wake/owner-affinity optimization directly targets the measured cost; revisit
#188 if the bounded change leaves the penalty or when trusted-base alignment becomes
the priority. No throughput threshold or cross-run speedup is claimed.

## Limits

- **Shared host, single host, loopback.** All measurements ran on shared host
  `guanyin` with other jobs active (load 8–27 during echo, 11.71–21.00 during
  callgrind, 14.15–17.09 during perf, 14.18–14.57 during the CPU probe) and no CPU
  pinning (`Cpus_allowed_list 0-31`). All traffic was loopback `127.0.0.1`; no separate
  host, second machine or cloud worker was used. Absolute throughput and CPU-time rows
  are conditional on that shared-host load.
- **Client/ceiling separation.** The ceiling arm is the compiled Rust echo instrument
  (`bench/echo-client --serve`) driven by the same compiled client, not LeanIn; it
  bounds the client/ceiling side only and is not a server-capacity measurement. The
  CPU probe's ceiling `server_cpu_s=0.000` is unmeasured (per-connection threads exit
  before sampling), not a zero server cost. Node and Tokio are peer arms and are
  reported with the same-cycle ceiling row rather than as a capacity bound.
- **Callgrind.** Instruction counts are deterministic per symbol but multi-carrier
  scheduling is nondeterministic: repeat totals and per-symbol/caller counts vary a
  few percent across carriers (for example async w2 total Ir 54,281,242 vs repeat
  55,375,309). Callgrind measures instructions, not wall time; it profiles the server
  process only with the client unprofiled, at 2048 requests (64 connections × 32
  rounds), and only async is repeated; cps-w1 and vm-w1 are single main runs. Shares
  and per-request counts are instruction shares, not throughput ratios.
- **Perf cpu-clock.** `perf_event_paranoid=2` restricted sampling to software
  `cpu-clock` (999 Hz), user-space self-time symbols only, with no callgraph and no
  kernel stacks. Sample counts are modest for the shorter profiles (757 samples for
  async-w1, 848 for vm-w1, 616 for ceiling-server, 418 for client-async-w8); self-time
  percentages are not paired ratios and carry sampling noise. The cps profiles use
  4000 rounds per connection (256000 requests) while async/vm use 8000 (512000).
  `perf-record-rc=130` indicates the graceful SIGINT stop after the client completed
  (`client-rc=0`), not a failure.
- **Bucket classification.** The callgrind and perf bucket rules are the exact
  classifier rules in `bench/results/c275-buckets.py`; `other` is a residual bucket
  containing `lean_apply*`, memory intrinsics, `operator new(...)`, `lean::fix_args(...)`
  and application symbols, and Rust client symbols classify into `locks/syscalls` or
  `other` for the client/ceiling profiles. The callgrind parser captures full symbol
  names including spaces and strips the file prefix once in both self and tree rows;
  every label reports `SELF_IR` and `UNACCOUNTED_IR=0` (`COMPLETENESS=ok`), so the
  bucket self Ir sums equal `TOTAL_IR` on all ten main and repeat runs. Bucket shares
  depend on those rules; per-bucket tables and caller extracts are recorded verbatim
  in `callgrind-c275-3bd6967.txt`.
- **No thresholds or cross-run claims.** No timing threshold is asserted and no
  cross-run speedup is claimed. Ratios are same-invocation `pair|` ratios
  (peer/LeanIn) or same-cycle observations; worker-count medians are separate
  invocations in this campaign, not cross-commit or cross-campaign speedups. Existing
  `bench/results/` files, `bench/run.sh`, `bench/PROTOCOL.md` and runtime source are
  unchanged; only the PERFORMANCE section-pin tests `tests/echo-allocation-contract.md`/`.sh`
  and `tests/machine-direct-connection-contract.md`/`.sh` are updated by the follow-up
  layout integration.

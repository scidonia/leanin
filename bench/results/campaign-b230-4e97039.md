# Fixed-worker 0.22-head echo and executor comparison — measured on `4e97039`

Campaign metadata sidecar for the fixed-worker paired echo-cycle and matched-worker executor-suite
raw streams in this directory. The raw `exec|`, `session|`, `pair|` and `order|` lines carry load
fields; the `execsummary|` and metadata `summary|` lines carry the commit, kernel, cpuPlatform,
cores and pinning provenance, and the `serve|` line carries the commit; the sidecar records the
worker/device provenance, setup notes, exact commands, coverage and skip notes, load ranges,
observed results and limits.

## Provenance

- **Measured commit:** `4e970397351c25c2ffc8672f32f807137ee1e6cd` (`4e97039`).
- **Date and time:** 2026-12-17. Preflight `date -u` capture was `2026-12-17T21:09:00Z`; postflight
  capture was `2026-12-17T21:10:28Z`. The executor suite ran `21:09:22Z`–`21:09:36Z`; the local
  echo cycle ran `21:09:41Z`–`21:10:03Z`; the same-host two-worker serve/client cycle ran
  `21:10:09Z`–`21:10:16Z`.
- **Worker:** `bench4-01a27fa0`.
- **Zone:** `europe-west4-a`.
- **Machine shape:** GCE `n4d-standard-8` (8 vCPU / 32 GB).
- **CPU platform:** AMD EPYC 9B45.
- **Kernel:** `6.18.64`.
- **OS:** NixOS 26.05 (Yarara).
- **Online CPUs:** `0-7` (`nproc` = 8).
- **Pinning:** the `execsummary|` and metadata `summary|` lines carry `cores=8`, `pinning=0-7`,
  `kernel=6.18.64` and `cpuPlatform=AMD EPYC 9B45`; the per-row `exec|`, `session|`, `pair|`,
  `order|` and `serve|` lines carry their own fields and no pinning field. `--pin-cpus` is not a
  `bench/run.sh` knob and no CPU pinning or affinity was applied.
- **Node and Tokio versions:** Node `v24.22.3` via `nix shell nixpkgs#nodejs_24`; Tokio `1.54.2`
  (`echo-tokio --version` prints `echo-tokio 0.1.0 (tokio 1.54.2)`; `tokio-exec` reports
  `tokio=1.54.2` in the executor records and `execsummary|` lines; `tokio-exec --version` is not a
  supported option).
- **Clean-tree statement:** the worker repository was on branch `wi/b230` at
  `4e970397351c25c2ffc8672f32f807137ee1e6cd` before and after the campaign. In both the preflight
  and postflight captures, `git status --porcelain` printed only the two expected untracked prebuilt
  artifacts verbatim as `?? bench/echo-client` and `?? bench/echo-tokio/target/`; `git diff --quiet`
  exited `0` and `git diff --cached --quiet` exited `0`, so there was no tracked or staged change.
  The prebuilt artifacts were left in place and not committed.
- **Host load at preflight/postflight:** `0.27/0.50/0.24` before and `0.73/0.58/0.29` after. Both
  captures showed no benchmark processes and no listeners on ports 8391–8396.
- **Recorded load ranges (1/5/15-minute, from all `loadBefore`/`loadAfter` fields):** executor
  `0.22–0.36 / 0.47–0.49 / 0.24–0.25`; local echo `0.33–0.81 / 0.48–0.58 / 0.25–0.29`; same-host
  two-worker echo `0.77–0.87 / 0.58–0.60 / 0.29–0.30`.
- **Profiling:** `perf` was not used; no `--perf-stat`, no perfstat counters, no PMU measurement
  and no `perf record` profile exists for this campaign.

## Setup notes (no tracked source change)

- **Builds, prebuilt binaries and interpreter patching.** Before the campaign, `defuncEcho` and
  `perfBench` were built on the worker with `nix develop -c lake build defuncEcho perfBench`
  (129 jobs, exit 0, 21:05–21:06 UTC). The prebuilt binaries `bench/echo-client`,
  `bench/echo-tokio/target/release/echo-tokio` and `bench/echo-tokio/target/release/tokio-exec`
  carried the generic `/lib64/ld-linux-x86-64.so.2` interpreter (NixOS `stub-ld`), and
  `defuncEcho`/`perfBench` were linked the same way; all five were patched in place with
  `nix develop -c patchelf --set-interpreter
  /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2`. No
  tracked source or driver changed (`.lake/`, `bench/echo-client` and `bench/echo-tokio/target/`
  are ignored/untracked artifacts). The campaign preflight at 21:09 UTC recorded all five
  interpreters resolving to that loader in the worker-side `binary-interpreters-b230.txt` capture;
  no further rebuild or patch was applied during the measurement window.
- **Node shell and libraries.** Node 24 and Python 3 were invoked through
  `nix shell nixpkgs#nodejs_24 nixpkgs#python3`. `LD_LIBRARY_PATH` was set to
  `$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}` so the Lean binaries load the built
  shared libraries.
- **No source, tree or worker change.** No tracked source, driver, test or documentation file was
  modified on the worker, the tracked tree stayed unchanged, and the fixed worker was not created,
  stopped or deleted by this item.

## Commands

All commands ran from the worker repository root on worker `bench4-01a27fa0`. Raw stdout and stderr
were captured in the worker's results directory (`b230-results/`, outside the repository); `RES`
held that path in the capture commands below.

Setup build and interpreter patch (before preflight):

```bash
cd ~/b230
nix develop -c patchelf --set-interpreter \
  /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 \
  bench/echo-client bench/echo-tokio/target/release/echo-tokio bench/echo-tokio/target/release/tokio-exec
nix develop -c lake build defuncEcho perfBench
for f in .lake/build/bin/defuncEcho .lake/build/bin/perfBench; do
  nix develop -c patchelf --set-interpreter \
    /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 "$f"
done
```

Preflight capture (as run):

```bash
mkdir -p ~/b230-results && cd ~/b230 && {
  date -u
  echo "branch=$(git rev-parse --abbrev-ref HEAD)"
  echo "head=$(git rev-parse HEAD)"
  echo "status-begin"
  git status --porcelain
  echo "status-end"
  git diff --quiet; echo "git-diff-quiet=$?"
  git diff --cached --quiet; echo "git-diff-cached-quiet=$?"
  echo "nproc=$(nproc)"
  echo "online-cpus=$(cat /sys/devices/system/cpu/online)"
  echo "kernel=$(uname -r)"
  grep -m1 '^model name' /proc/cpuinfo
  grep -E '^(PRETTY_NAME|ID|VERSION_ID)=' /etc/os-release
  echo "loadavg=$(cut -d' ' -f1-3 /proc/loadavg)"
  echo "processes-begin"
  ps -eo pid,stat,comm | grep -E 'defuncEcho|perfBench|echo-tokio|tokio-exec|echo-node|echo-client' | grep -v grep || true
  echo "processes-end"
  echo "ports-begin"
  ss -ltn | grep -E ':(8391|8392|8393|8394|8395|8396)\b' || true
  echo "ports-end"
} > ~/b230-results/preflight-b230.txt 2>&1
```

Binary interpreter check (as run; no patch applied because every interpreter already resolved to
the loader):

```bash
cd ~/b230
LOADER="$(nix develop -c gcc -print-file-name=ld-linux-x86-64.so.2 2>/dev/null | grep -E '^/nix/store/.*ld-linux-x86-64.so.2$' | tail -1)"
{
  echo "resolved-loader=$LOADER"
  for b in .lake/build/bin/defuncEcho .lake/build/bin/perfBench bench/echo-client \
           bench/echo-tokio/target/release/echo-tokio bench/echo-tokio/target/release/tokio-exec; do
    printf '%s <- %s\n' "$b" "$(nix develop -c patchelf --print-interpreter "$b" 2>/dev/null | grep -E 'ld-linux' | tail -1)"
  done
} | tee ~/b230-results/binary-interpreters-b230.txt
```

Executor suite (1):

```bash
cd ~/b230
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
RES=~/b230-results
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c \
  'node --version >&2; bash bench/run.sh --suite executor --peer-carriers 1,2,4,8 --iterations 1000' \
  > "$RES/b230-executor-4e97039.txt" 2> "$RES/b230-executor-4e97039.err"
```

Local echo cycle (2):

```bash
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c \
  'ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2' \
  > "$RES/b230-echo-local-4e97039.txt" 2> "$RES/b230-echo-local-4e97039.err"
```

Same-host two-worker serve/client cycle (3) and stream merge:

```bash
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c '
  RES=~/b230-results
  ( LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2 \
      > "$RES/b230-serve-4e97039.out" 2> "$RES/b230-serve-4e97039.err" & echo $! > "$RES/b230-serve.pid" )
  for i in $(seq 1 150); do
    grep -q "^serve|" "$RES/b230-serve-4e97039.out" 2>/dev/null && break
    sleep 0.1
  done
  ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --server-host 127.0.0.1 \
    --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2 \
    > "$RES/b230-client-two-worker-4e97039.out" 2> "$RES/b230-client-two-worker-4e97039.err"
  kill "$(cat "$RES/b230-serve.pid")" 2>/dev/null || true
  sleep 0.3
  pkill -P "$(cat "$RES/b230-serve.pid")" 2>/dev/null || true
'
cat "$RES/b230-serve-4e97039.out" "$RES/b230-client-two-worker-4e97039.out" \
  > "$RES/b230-echo-two-worker-4e97039.txt"
cat "$RES/b230-serve-4e97039.err" "$RES/b230-client-two-worker-4e97039.err" \
  > "$RES/b230-echo-two-worker-4e97039.err"
```

The serve stdout contained exactly one `serve|` line before the client started. The serve process
(PID `6118`) and all its children exited on the kill; a follow-up process and listening-port check
returned no output, ports 8391–8396 were free, and no extra kill was needed. The merged client
stderr and serve stderr were both empty.

Postflight capture (as run):

```bash
cd ~/b230 && {
  date -u
  echo "branch=$(git rev-parse --abbrev-ref HEAD)"
  echo "head=$(git rev-parse HEAD)"
  echo "status-begin"
  git status --porcelain
  echo "status-end"
  git diff --quiet; echo "git-diff-quiet=$?"
  git diff --cached --quiet; echo "git-diff-cached-quiet=$?"
  echo "loadavg=$(cut -d' ' -f1-3 /proc/loadavg)"
  echo "ports-begin"
  ss -ltn | grep -E ':(8391|8392|8393|8394|8395|8396)\b' || true
  echo "ports-end"
  echo "processes-begin"
  ps -eo pid,stat,comm | grep -E 'defuncEcho|perfBench|echo-tokio|tokio-exec|echo-node|echo-client' | grep -v grep || true
  echo "processes-end"
} > ~/b230-results/postflight-b230.txt 2>&1
```

## Coverage and skip notes

All raw stdout files contain exactly one record per line and no blank lines; no
`exec-failure|`, `setup-error|` or `status=incomplete`/`failed` line appears in any stdout or
stderr stream. Every `execsummary|` line and the metadata `summary|` line carry `commit=4e97039`,
`cores=8`, `pinning=0-7` and `cpuPlatform=AMD EPYC 9B45`; the `serve|` line carries `commit=4e97039`,
`bindHost=0.0.0.0` and `topology=two-worker`; the `order|` and `summary|order=...` lines carry order
only, and the per-mode `summary|` MinRps lines carry no commit field. Local metadata `summary|`
records `node=v24.22.3`; the two-worker metadata `summary|` records `node=unobserved` and
`topology=two-worker`. Every LeanIn `exec|` row satisfies `p50Ns <= p99Ns <= p999Ns`.

| file | lines | measured commit | production command | shapes covered | load 1/5/15 (1m/5m/15m) |
| --- | --- | --- | --- | --- | --- |
| `b230-executor-4e97039.txt` | 85 | `4e97039` | `bash bench/run.sh --suite executor --peer-carriers 1,2,4,8 --iterations 1000` | 54 `exec\|`, 25 `execpair\|`, 6 `execsummary\|`; six executor shapes at carriers 1,2,4,8 | 0.22–0.36 / 0.47–0.49 / 0.24–0.25 |
| `b230-echo-local-4e97039.txt` | 75 | `4e97039` | `ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2` | 36 `session\|`, 27 `pair\|`, 11 `summary\|`, 1 `order\|`; local loopback, 3 paired cycles per mode (`async`/`cps`/`vm`) | 0.33–0.81 / 0.48–0.58 / 0.25–0.29 |
| `b230-echo-two-worker-4e97039.txt` | 34 | `4e97039` | `--serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` then `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 --server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2` | 12 `session\|`, 9 `pair\|`, 11 `summary\|`, 1 `order\|`, 1 `serve\|`; same-host two-worker, 1 paired cycle per mode | 0.77–0.87 / 0.58–0.60 / 0.29–0.30 |

- **Executor suite (85 lines):** 54 `exec|` (18 at P=1, 12 each at P=2/4/8), 25 `execpair|` (10 at
  P=1, 5 each at P=2/4/8) and 6 `execsummary|`. By peer, `exec|` rows are LeanIn 23 (5 shapes at
  P=1 plus 6 shapes at each of P=2/4/8), Tokio 28 (5 `current_thread` at P=1 plus 5
  `multi_thread` at P=1 and 18 `multi_thread` at P=2/4/8) and Node 3 (spawn-join, channel and
  timer at P=1). By shape, `execpair|` rows are spawn-join 6, cross-worker-wake 3, channel 6,
  mutex 5 and semaphore 5; timer emits no `execpair|` row.
- **Echo suite (109 lines combined):** 48 `session|` (36 local + 12 two-worker), 36 `pair|` (27
  local + 9 two-worker), 22 `summary|` (11 local + 11 two-worker, including one metadata summary
  and one `summary|order=...` line per stream), 2 `order|` (1 local + 1 two-worker) and 1
  `serve|`. Each session reports `rounds=80000` (`CONNS` 8 × `REQS` 10000); `ROUNDS=9` produced 3
  paired cycles per mode (`pairs=3`) and `ROUNDS=3` produced 1 (`pairs=1`).
- **Skip notes (executor stderr, kept outside the repository):** `b230-executor-4e97039.err` has
  46 lines: 1 `node --version` line (`v24.22.3`) and 45 `skipped|` notes, totaling 45 skipped
  selections:
  - 4 `cross-worker-wake` at `carriers=1` (leanin, tokio `current_thread`, tokio `multi_thread`,
    node; `reason=carrier-count-unsupported`);
  - 18 Tokio `current_thread` at `carriers=2/4/8` across the six shapes
    (`reason=carrier-count-unsupported`);
  - 18 Node `single_thread` at `carriers=2/4/8` across the six shapes
    (`reason=carrier-count-unsupported`);
  - 2 Node `mutex` and `semaphore` at `carriers=1` (`reason=shape-unsupported`);
  - 3 `timer-clock-mismatch` notes (Tokio `current_thread`, Tokio `multi_thread`, Node
    `single_thread`).
  Reason totals: `carrier-count-unsupported` 40, `shape-unsupported` 2, `timer-clock-mismatch` 3.
  Timer `exec|` rows exist for all peers at each applicable carrier count, but no timer
  `execpair|` row is emitted because LeanIn `timer` uses the virtual `HarnessClock` while Tokio
  and Node use live ~1 ms timers. The local echo stderr and both two-worker stderr streams are
  empty (0 lines).

## Observed results

### Matched-worker executor suite (`b230-executor-4e97039.txt`)

All rows below are the single `iterations=1000` invocation for that selection (`min nsPerOp` is the
printed `nsPerOp` of the row), commit `4e97039`, device
`bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45`, with the row's recorded load (1/5/15-minute). LeanIn
rows are `flavor=cps` with `workers=carriers=P`; Tokio `multi_thread` runs at matched `P`; Tokio
`current_thread` and Node `single_thread` run only at `P=1`; Node runs spawn-join, channel and timer
only; `cross-worker-wake` requires `P>=2`.

| shape | workers/carriers | peer | flavor | min nsPerOp | p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `spawn-join` | 1/1 | `leanin` | `cps` | 5731 | 4627/6299/15944 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `tokio` | `current_thread` | 602 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `tokio` | `multi_thread` | 8643 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `node` | `single_thread` | 324 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `leanin` | `cps` | 1442 | 231/2324/6931 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `tokio` | `current_thread` | 78 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `tokio` | `multi_thread` | 77 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `node` | `single_thread` | 497 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `leanin` | `cps` | 1372 | 170/2314/3596 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `tokio` | `current_thread` | 57 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `tokio` | `multi_thread` | 39 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `leanin` | `cps` | 1375 | 170/2453/16045 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `tokio` | `current_thread` | 50 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `tokio` | `multi_thread` | 36 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `leanin` | `cps` | 2472 | 1913/2854/11577 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `tokio` | `current_thread` | 2095970 | na/na/na | 0.26/0.48/0.24 → 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `tokio` | `multi_thread` | 2121708 | na/na/na | 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `node` | `single_thread` | 1100481 | na/na/na | 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 2/2 | `leanin` | `cps` | 5722 | 4637/7441/17106 | 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 2/2 | `tokio` | `multi_thread` | 7140 | na/na/na | 0.24/0.47/0.24 → 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 2/2 | `leanin` | `cps` | 27564 | 24777/45649/139933 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 2/2 | `tokio` | `multi_thread` | 7467 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 2/2 | `leanin` | `cps` | 1508 | 271/2684/8112 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 2/2 | `tokio` | `multi_thread` | 69 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 2/2 | `leanin` | `cps` | 1308 | 170/2314/3606 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 2/2 | `tokio` | `multi_thread` | 39 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 2/2 | `leanin` | `cps` | 1350 | 180/2283/3435 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 2/2 | `tokio` | `multi_thread` | 37 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 2/2 | `leanin` | `cps` | 2639 | 2063/3175/12069 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 2/2 | `tokio` | `multi_thread` | 2115646 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 4/4 | `leanin` | `cps` | 5709 | 4607/8313/15593 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 4/4 | `tokio` | `multi_thread` | 8007 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 4/4 | `leanin` | `cps` | 30200 | 26290/96006/223631 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 4/4 | `tokio` | `multi_thread` | 8413 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 4/4 | `leanin` | `cps` | 1447 | 251/2834/11698 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 4/4 | `tokio` | `multi_thread` | 78 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 4/4 | `leanin` | `cps` | 1378 | 180/2344/11617 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 4/4 | `tokio` | `multi_thread` | 43 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 4/4 | `leanin` | `cps` | 1385 | 190/2354/8172 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 4/4 | `tokio` | `multi_thread` | 53 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 4/4 | `leanin` | `cps` | 2680 | 2064/3145/17958 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 4/4 | `tokio` | `multi_thread` | 2120484 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 8/8 | `leanin` | `cps` | 5897 | 4717/10767/25228 | 0.22/0.47/0.24 → 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 8/8 | `tokio` | `multi_thread` | 7512 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 8/8 | `leanin` | `cps` | 42665 | 38779/86872/230461 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 8/8 | `tokio` | `multi_thread` | 7964 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 8/8 | `leanin` | `cps` | 1480 | 240/2514/11077 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 8/8 | `tokio` | `multi_thread` | 81 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 8/8 | `leanin` | `cps` | 1414 | 180/2344/5488 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 8/8 | `tokio` | `multi_thread` | 43 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 8/8 | `leanin` | `cps` | 1397 | 171/2304/8192 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 8/8 | `tokio` | `multi_thread` | 41 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 8/8 | `leanin` | `cps` | 2744 | 2124/3094/17937 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 8/8 | `tokio` | `multi_thread` | 2122209 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

Same-cycle `execpair|` ratios (peer ns/op ÷ LeanIn ns/op from the same cycle; never a
cross-invocation multiplier): `spawn-join` Tokio `current_thread` `0.105`, Tokio `multi_thread`
`1.248–1.508` (P=1/2/4/8: 1.508/1.248/1.403/1.274), Node `0.057`; `channel` Tokio
`current_thread` `0.054`, Tokio `multi_thread` `0.046–0.055` (0.053/0.046/0.054/0.055 at
P=1/2/4/8), Node `0.345`; `cross-worker-wake` Tokio `multi_thread` `0.187–0.279`
(0.271/0.279/0.187 at P=2/4/8); `mutex` Tokio `current_thread` `0.042`, Tokio `multi_thread`
`0.028–0.031` (0.028/0.030/0.031/0.030 at P=1/2/4/8); `semaphore` Tokio `current_thread` `0.036`,
Tokio `multi_thread` `0.026–0.038` (0.026/0.027/0.038/0.029 at P=1/2/4/8); `timer` has no
`execpair|` row (`timer-clock-mismatch`).

`execsummary|` minima (all `commit=4e97039`, `kernel=6.18.64`, `cpuPlatform=AMD EPYC 9B45`,
`cores=8`, `pinning=0-7`, `node=v24.22.3`, `tokio=1.54.2`, `clientTopology=local`):

| peer | flavor | workers/carriers | minLeaninNsPerOp | minPeerNsPerOp | measured on | device |
| --- | --- | --- | --- | --- | --- | --- |
| `tokio` | `current_thread` | 1/1 | 1372 | 50 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 1/1 | 1372 | 36 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `node` | `single_thread` | 1/1 | 1442 | 324 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 2/2 | 1308 | 37 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 4/4 | 1378 | 43 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 8/8 | 1397 | 41 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

### Local echo cycle (`b230-echo-local-4e97039.txt`)

Compiled client, `ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024`, `rounds=80000` per session, three
paired cycles per mode (`pairs=3`), LeanIn `--lean-workers 2` (2/2), Tokio
`--tokio-flavor multi_thread --tokio-workers 2` (2/2), Node (1/1), ceiling (1/1), loopback
`127.0.0.1`, commit `4e97039`, device `bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45` (kernel
`6.18.64`, Node v24.22.3, Tokio 1.54.2, `topology=local`). Minima are selections within the mode's
paired cycles; ratio ranges are the same-cycle peer/LeanIn rps ratios emitted in `pair|` rows
(above 1 means LeanIn is slower), never cross-invocation ratios.

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio range | Tokio min rps (2/2) / ratio range | ceiling min rps (1/1) / ratio range | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `local` | `async` | 3 | 76917.2 | 141870.4 / 1.844–2.029 | 367484.8 / 4.585–4.806 | 752082.7 / 9.463–9.922 | 0.33–0.62/0.48–0.54/0.25–0.27 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `local` | `cps` | 3 | 39683.8 | 141419.6 / 2.749–3.996 | 372027.2 / 7.232–9.617 | 710444.4 / 13.811–19.740 | 0.33–0.81/0.48–0.58/0.25–0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `local` | `vm` | 3 | 70579.9 | 147204.6 / 2.047–2.185 | 367299.5 / 5.106–5.396 | 772520.7 / 10.712–11.046 | 0.47–0.81/0.51–0.58/0.26–0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

### Same-host two-worker echo cycle (`b230-echo-two-worker-4e97039.txt`)

Started `bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` and then ran
`--server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-flavor multi_thread
--tokio-workers 2` with `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024`; the serve line is:

```text
serve|host=0.0.0.0|ports=8391,8395,8396,8392,8393,8394|commit=4e97039|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=0.0.0.0|topology=two-worker
```

The `0.0.0.0` bind maps to IPv6 dual-stack `::` in `Runtime.Listener.bind`; the client connected to
loopback `127.0.0.1`. `ROUNDS=3` gave one paired cycle per mode (`pairs=1`); the summary records
`node=unobserved` (because `--server-host` does not observe the server's Node version) and
`topology=two-worker`. This is a separate server/client process pair on the same worker, not two
hosts; **true separate-host echo was not run**. Ratios are that cycle's same-invocation `pair|`
ratios (peer/LeanIn rps); the `serve|` line carries `commit=4e97039`, `bindHost=0.0.0.0` and
`topology=two-worker`, and the metadata `summary|` line carries `commit=4e97039`, `cores=8`,
`pinning=0-7`, `cpuPlatform=AMD EPYC 9B45`.

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio | Tokio min rps (2/2) / ratio | ceiling min rps (1/1) / ratio | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `two-worker` (same host) | `async` | 1 | 79422.2 | 164512.9 / 2.071 | 383581.0 / 4.830 | 782872.5 / 9.857 | 0.77/0.58/0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (same host) | `cps` | 1 | 56197.8 | 165761.8 / 2.950 | 380409.8 / 6.769 | 772040.0 / 13.738 | 0.77/0.58/0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (same host) | `vm` | 1 | 72388.2 | 163371.7 / 2.257 | 379710.8 / 5.245 | 757408.5 / 10.463 | 0.77–0.87/0.58–0.60/0.29–0.30 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

## Limits

- **Same-host two-worker only.** The two-worker cycle ran a separate server process and client
  process on the same worker (`serve` bound `0.0.0.0`, mapped to IPv6 dual-stack `::`; client
  connected to `127.0.0.1`). **No true separate-host echo was run**; no separate-host network or
  second-worker claim is made.
- **No perfstat/PMU/perf claim.** `perf` was not run, no `--perf-stat` was passed, and no
  perfstat, PMU or `perf record` profile backs any row in this campaign.
- **No cross-machine ratio.** No ratio, speedup or direct comparison is claimed against the B213
  fixed-worker record (`b4c4a0a`), the B222 fixed-worker records (`4dd7281`/`0ec0edb` on
  bench2/bench3), the local guanyin records (§14.1–§14.8, including the P125 record) or any other
  record. The §13 and §14.6–§14.9 historical records and their raw files are unchanged.
- **Timer clock mismatch.** LeanIn `timer` uses the virtual `HarnessClock` while Tokio and Node use
  live ~1 ms timers; timer `exec|` rows are printed for all peers, and no timer `execpair|` row is
  emitted.
- **Printed records, not thresholds.** Every timing value and ratio above is a printed record from
  these raw streams, not an asserted threshold, and ratios are same-invocation `pair|` or same-cycle
  `execpair|` ratios only. No automated benchmark cadence was added.
- **Worker lifecycle untouched.** This campaign did not create, stop or delete any worker; the
  fixed worker's tracked tree stayed unchanged before and after the measurements.

## File index

| file | location | producer | contents |
| --- | --- | --- | --- |
| `b230-executor-4e97039.txt` | committed, `bench/results/` | `bench/run.sh --suite executor` | 85 lines: 54 `exec\|`, 25 `execpair\|`, 6 `execsummary\|`; commit `4e97039`, `cores=8`, `pinning=0-7` |
| `b230-echo-local-4e97039.txt` | committed, `bench/results/` | `bench/run.sh` local echo cycle | 75 lines: 36 `session\|`, 27 `pair\|`, 11 `summary\|`, 1 `order\|`; commit `4e97039` |
| `b230-echo-two-worker-4e97039.txt` | committed, `bench/results/` | `bench/run.sh --serve` + `--server-host` client | 34 lines: 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`; commit `4e97039` |
| `campaign-b230-4e97039.md` | committed, `bench/results/` | campaign record | this metadata sidecar: provenance, setup notes, commands, coverage/skip notes, load ranges, observed results, limits and file index |
| `b230-executor-4e97039.err` | worker only, outside repository | executor command stderr | 46 lines: `v24.22.3` plus 45 `skipped\|` notes |
| `b230-echo-local-4e97039.err` | worker only, outside repository | local echo stderr | 0 lines |
| `b230-serve-4e97039.out` / `.err` | worker only, outside repository | serve step stdout / stderr | 1 `serve\|` line / 0 lines |
| `b230-client-two-worker-4e97039.out` / `.err` | worker only, outside repository | client step stdout / stderr | 33 lines (order, 12 session, 9 pair, 11 summary) / 0 lines |
| `b230-echo-two-worker-4e97039.err` | worker only, outside repository | merged two-worker stderr | 0 lines |
| `preflight-b230.txt`, `postflight-b230.txt`, `binary-interpreters-b230.txt` | worker only, outside repository | provenance captures | preflight/postflight metadata and interpreter records |

# Two-worker echo over IAP tunnel and software perfstat — measured on `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`

Campaign metadata sidecar for the two-worker echo and software perfstat raw streams in this
directory. The echo `serve|`, `session|`, `pair|`, `summary|` lines carry commit, load, cores,
pinning, kernel and cpuPlatform fields for the client and the serve line carries the server
commit; the `bench|` records carry commit, cores, pinning, kernel, cpuPlatform and load; the
`perfstat|` lines carry repeat, scenario, mode, status, counters, rssKb and the sanitized command.
The sidecar records both workers' device and tree provenance, the IAP loopback-tunnel transport
and its limits, setup notes, exact commands, coverage, observed results, load ranges, limits and
the file index.

## Provenance

- **Measured commit:** `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` (`c5c452f`). The raw files,
  sidecar and `docs/PERFORMANCE.md` §14.11 were recorded in a later documentation/records-only
  commit; the measured code commit remains the full `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`.
- **Date:** 2026-12-17 (UTC).
- **Server worker:** `bench5-01a27fa0`, zone `europe-west4-a`, internal IP `10.164.16.18`, GCE
  `n4d-standard-8` (8 vCPU / 32 GB), AMD EPYC 9B45, kernel `6.18.64`, NixOS 26.05 (Yarara),
  online CPUs `0-7` (`nproc` 8), Nix 2.34.9.
- **Client and perfstat worker:** `bench6-01a27fa0`, zone `europe-west4-a`, internal IP
  `10.164.16.19`, GCE `n4d-standard-8` (8 vCPU / 32 GB), AMD EPYC 9B45, kernel `6.18.64`, NixOS
  26.05 (Yarara), online CPUs `0-7` (`nproc` 8), Nix 2.34.9.
- **Preflight/postflight (UTC, 2026-12-17).** Server `bench5-01a27fa0`: preflight capture
  `2026-12-17T22:34:24Z` with loadavg `0.81 0.67 0.29` (1/5/15-minute), `HEAD` full
  `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`, `git status --porcelain` empty, `git diff --quiet`
  exit 0, no benchmark processes and no listeners on ports 8391–8396; postflight capture
  `2026-12-17T23:09:12Z` with loadavg `0.01 0.03 0.05`, the same full `HEAD`, empty
  `git status --porcelain`, `git diff --quiet` and `git diff --cached --quiet` each exit 0,
  ports 8391–8396 empty and no benchmark or server processes. Client/perfstat
  `bench6-01a27fa0`: preflight capture file written `2026-12-17T22:34:24Z` (file write time; the
  capture records no separate date line) with loadavg `0.43 0.54 0.27`, the same full `HEAD`,
  empty `git status --porcelain`, `git diff --quiet` exit 0, no benchmark processes; perf probe
  capture written `2026-12-17T22:34:24Z`; postflight capture `2026-12-17T23:09:26Z` with loadavg
  `0.02 0.04 0.04`, the same full `HEAD`, empty `git status --porcelain`, both diff checks exit
  0, ports 8391–8396 empty and no benchmark or server processes. The recorded tunneled echo
  client ran `2026-12-17T23:04:38Z`–`2026-12-17T23:09:02Z` with bench6 loadavg `0.07 0.05 0.05`
  at start and `0.03 0.05 0.04` at end; the fresh bench5 server started `2026-12-17T23:04:29Z`
  (PID 5284), emitted exactly one `serve|` line and had empty stderr. Perfstat files were last
  written at `22:42:00Z` (worker file mtimes).
- **Clean tree:** both worker repositories were cloned from a bare clone of the `wi/b213f`
  branch, checked out detached at `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`; `git rev-parse HEAD`
  printed that full commit and `git status --porcelain` was empty in both preflight and postflight
  captures. Build artifacts `.lake/`, `bench/echo-client` and `bench/echo-tokio/target/` stayed
  out of tracked status; the worker-local `.git/info/exclude` recorded exactly
  `bench/echo-client` and `bench/echo-tokio/target/` on both workers (metadata only, no tracked
  edit). No tracked source or driver changed on either worker.
- **Pinning:** every perfstat invocation passed `--pin-cpus none`, and its `bench|` record
  carries `cores=8` and `pinning=0-7`; the echo `summary|` and `session|` lines carry `cores=8`
  and `pinning=0-7`. No CPU affinity was applied and `bench/run.sh` has no pin-cpus knob.
- **Tool versions:** Node `v24.22.3` and Python `3.13.18` via `nix shell nixpkgs#nodejs_24
  nixpkgs#python3` for the bench5 serve process; the Tokio echo peer was built on bench5 from
  crates including Tokio `1.54.2`; the bench6 client metadata summary records `node=unobserved`
  and `tokio=1.54.2` (the compiled client host runs no local Node check and no local echo peer);
  `perf` was Linux perf 7.3.5 from `nix shell nixpkgs#perf`.

## Transport, topology and connectivity limits

- **Direct VPC-internal connectivity was blocked.** On `bench5-01a27fa0` the NixOS
  `firewall.service` was active and its generated rules accepted only tcp 22 (plus loopback and
  established connections); ports 8391–8396 had listeners but no accepted host-firewall rule. A
  temporary GCE ingress rule allowing tcp 8391–8396 from `10.164.16.18/32` and `10.164.16.19/32`
  did not overcome the host firewall and was removed. In a preliminary direct attempt
  (`--server-host 10.164.16.18`, server started 22:34 UTC), probes from `bench6-01a27fa0` to
  `10.164.16.18` on every port 8391–8396 failed (timeout wrapper expired; explicit checks
  returned connect exit code 124) and the direct client invocation was stopped; that attempt's
  worker-side captures were archived outside the repository and produced no accepted raw stream.
  No direct VPC-internal echo record exists.
- **Recorded transport was an IAP SSH loopback tunnel through the local workstation.** Two SSH
  connections used the worker SSH key `google_compute_engine` and known-hosts
  `google_compute_known_hosts` in the local SSH directory, and `ProxyCommand` = `gcloud --configuration=agents compute
  start-iap-tunnel %h %p --listen-on-stdin --project=agentic-resources --zone=europe-west4-a
  --verbosity=error`, with `ExitOnForwardFailure=yes`:
  - local ssh to `bench5-01a27fa0` with six `-L` forwards
    `127.0.0.1:18391..18396 -> 127.0.0.1:8391..8396` (bind on bench5 loopback);
  - local ssh to `bench6-01a27fa0` with six `-R` forwards
    `127.0.0.1:8391..8396 -> 127.0.0.1:18391..18396` (bind on bench6 loopback, connect to the
    local `-L` listeners).
  The bench5 server process ran `bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2
  --tokio-workers 2`; the bench6 client process ran `bench/run.sh --server-host 127.0.0.1
  --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2`. A probe
  from bench6 opened `/dev/tcp/127.0.0.1/8391..8396` on all six tunnel ports (recorded in the
  connectivity probe output), while `/dev/tcp/10.164.16.18/8391` remained blocked (timeout). The
  client `summary|` lines therefore record `serverHost=127.0.0.1`; the `serve|` line from bench5
  records `bindHost=0.0.0.0`. The driver labels rows `topology=two-worker`; the separate hosts are
  established by the server process and `serve|` line on `bench5-01a27fa0`, the client process on
  `bench6-01a27fa0`, and the documented tunnel chain. **This is not a true separate-host
  VPC-internal echo, and no such claim is made.**
- **Tunnel throughput probes and bounded workload.** With the bench5 server running and both
  tunnels up, direct compiled-client probes from bench6 over the tunnel measured
  `bench/echo-client 127.0.0.1 8391 8 100 1024` → `client|rounds=800|elapsedUs=2088137|rps=383.1`
  and `bench/echo-client 127.0.0.1 8391 1 20 1024` →
  `client|rounds=20|elapsedUs=444078|rps=45.0` (about 22 ms per roundtrip). A preliminary
  tunneled client invocation with `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024` and
  `CLIENT_TIMEOUT=600` completed the first async cycle (8 lines) in about 14 minutes and was
  aborted at about 17 minutes elapsed because the full 12-session run would take about 42 minutes
  and risk the worker lease; its partial stdout/stderr were archived outside the repository and
  are not committed. A fresh bench5 `--serve` run (one `serve|` line) and the recorded bench6
  client invocation then used
  `ROUNDS=3 CONNS=8 REQS=1000 PAYLOAD=1024` and `CLIENT_TIMEOUT=180` (rounds=8000 per session,
  about 21 s at 383.1 rps, all 12 sessions in about 4–5 minutes), keeping the client flags
  unchanged. Throughput is bottlenecked by the IAP SSH loopback tunnel round-trip latency
  (~380 rps), not by a VPC-internal network or server capacity.

## Setup notes (no tracked source change)

- **Staging.** Each bare worker received an empty `b213f.git` bare repository, the local
  worktree's `wi/b213f` branch was pushed into it, and each worker cloned it into the worker home
  directory as `b213f` and checked out detached `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`. The flake's lock graph was
  copied to both workers with the flake-closure transfer.
- **Lean build closure.** Both workers could not fetch the Lean release tarball
  (`releases.lean-lang.org` timed out in the Nix build of `lean-4.35.0-linux.tar.zst`). The
  locally realised dev-shell environment path `vbiajnbknrlf9kafvh075il4597lyais-leanin-env` and
  Lean path `qkxmpfi6gga0icgry38jmrk2glfj9wn1-lean4-4.35.0` were copied to both workers with
  `nix copy --substitute-on-destination` over SSH; `nix develop -c lake build` then succeeded.
- **Builds.** On bench5: `nix develop -c lake build defuncEcho` (126 jobs, exit 0),
  `nix shell nixpkgs#rustc nixpkgs#gcc -c rustc -O bench/echo-client.rs -o bench/echo-client`,
  and `nix shell nixpkgs#rustc nixpkgs#cargo nixpkgs#gcc -c cargo build --release --manifest-path
  bench/echo-tokio/Cargo.toml` (fetched crates `tokio 1.54.2`, `mio`, `socket2`, `libc`, `bytes`,
  `pin-project-lite`). On bench6: `nix develop -c lake build perfBench perfDispatch` (127 jobs,
  exit 0) and `nix shell nixpkgs#rustc nixpkgs#gcc -c rustc -O bench/echo-client.rs -o
  bench/echo-client`. An initial `nix shell nixpkgs#rustc -c rustc` without gcc failed with
  `linker 'cc' not found` on both workers; rerunning with `nixpkgs#gcc` succeeded.
- **Interpreter patching.** `LOADER` resolved to
  `/nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2`. On bench5,
  `.lake/build/bin/defuncEcho` had `/lib64/ld-linux-x86-64.so.2` and was patched with
  `nix develop -c patchelf --set-interpreter`; `bench/echo-tokio/target/release/echo-tokio` and
  `bench/echo-client` already had
  `/nix/store/pagq7gjgxqbi09g0091x2cxwq2kwxyx8-glibc-2.42-103/lib/ld-linux-x86-64.so.2` and were
  kept. On bench6, `.lake/build/bin/perfBench` and `.lake/build/bin/perfDispatch` had
  `/lib64/ld-linux-x86-64.so.2` and were patched; `bench/echo-client` kept the glibc-2.42 loader.
  The before/after lists are in the worker-side interpreter capture files; the Lean dev-shell
  shell hook printed its `leanin: Lean (version 4.35.0, ...)` banner into the capture while
  patching the Lean executables, recorded verbatim.
- **Perf and probes.** On bench6, `nix shell nixpkgs#perf -c bash -c 'perf --version; ...'`
  reported `perf version 7.3.5`. With `perf_event_paranoid=2`, `perf stat -e cycles -x, -- true`
  exited 1 with `Error:
  No supported events found. The cycles:u event is not supported.` (`cycles-probe=1`), while
  `perf stat -e task-clock,context-switches,page-faults -x, -- true` exited 0 with
  `0.62,msec,task-clock:u,...`, `0,,context-switches:u,...` and `96,,page-faults:u,...`
  (`software-probe=0`). Hardware counters are unavailable on this PMU-less host.
- **Measurements order and no overlap.** The perfstat runs completed at 22:42 UTC while no echo
  server or client process was running on either worker (the preliminary direct-attempt server had
  been stopped and the tunnel echo server was only started afterward). The recorded tunnel echo
  server started at 23:04 UTC after the aborted slow client run was stopped and was stopped before
  postflight. No benchmark process or port listener remained after cleanup.
- **Worker lifecycle and firewall.** No worker was created, stopped or deleted; no firewall rule
  was created, edited, enabled or deleted by the measurement. The temporary GCE rule was removed
  before the tunnel run; the host firewall was left unchanged.

## Commands

Worker staging and builds (as run; the worker clone and outside-repository results directory are
shown with shell tilde paths inside the blocks):

```bash
# on each worker
mkdir -p ~/b213f.git && git -C ~/b213f.git init --bare
# from the local worktree, branch wi/b213f pushed to each worker's ~/b213f.git:
#   git push <worker>:~/b213f.git wi/b213f
git clone ~/b213f.git ~/b213f && git -C ~/b213f checkout --detach c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0
printf 'bench/echo-client\nbench/echo-tokio/target/\n' >> ~/b213f/.git/info/exclude
mkdir -p ~/b213f-results

# bench5 (server)
cd ~/b213f
nix develop -c lake build defuncEcho
nix shell nixpkgs#rustc nixpkgs#gcc -c rustc -O bench/echo-client.rs -o bench/echo-client
nix shell nixpkgs#rustc nixpkgs#cargo nixpkgs#gcc -c cargo build --release \
  --manifest-path bench/echo-tokio/Cargo.toml

# bench6 (client and perfstat)
cd ~/b213f
nix develop -c lake build perfBench perfDispatch
nix shell nixpkgs#rustc nixpkgs#gcc -c rustc -O bench/echo-client.rs -o bench/echo-client
```

Interpreter before/after capture and patch (script shape run per worker with that worker's binary
list above; loader resolved per worker; the per-worker output is in the outside-repository
interpreter captures):

```bash
cd ~/b213f
LOADER="$(nix develop -c gcc -print-file-name=ld-linux-x86-64.so.2 | tail -1)"
{
  echo "worker=<name>"; echo "date=$(date -u +%FT%TZ)"; echo "loader=$LOADER"
  # bench5 list: .lake/build/bin/defuncEcho bench/echo-tokio/target/release/echo-tokio bench/echo-client
  # bench6 list: .lake/build/bin/perfBench .lake/build/bin/perfDispatch bench/echo-client
  for f in $BINARIES; do echo "before $f: $(nix develop -c patchelf --print-interpreter "$f" | tail -1)"; done
  for f in $BINARIES; do
    cur="$(nix develop -c patchelf --print-interpreter "$f" | tail -1)"
    if [ "$cur" = "/lib64/ld-linux-x86-64.so.2" ]; then
      nix develop -c patchelf --set-interpreter "$LOADER" "$f" && echo "patched $f"
    else echo "kept $f"; fi
  done
  for f in $BINARIES; do echo "after $f: $(nix develop -c patchelf --print-interpreter "$f" | tail -1)"; done
} > ~/b213f-results/binary-interpreters-<worker>.txt 2>&1
```

Preflight and perf probes (captured outside the repository):

```bash
cd ~/b213f && {
  date -u
  echo "HEAD=$(git rev-parse HEAD)"
  echo "status_begin"; git status --porcelain; echo "status_end"
  echo "diff_exit=$(git diff --quiet; echo $?)"
  echo "nproc=$(nproc)"; echo "online_cpus=$(cat /sys/devices/system/cpu/online)"
  echo "uname=$(uname -r)"; grep -m1 'model name' /proc/cpuinfo
  cat /etc/os-release; echo "loadavg=$(cat /proc/loadavg)"; echo "nix=$(nix --version)"
  /run/current-system/sw/bin/ss -ltn | grep -E ':(8391|8392|8393|8394|8395|8396)\b' || true
  ps -eo pid,comm,args | grep -E 'defuncEcho|echo-tokio|echo-node|echo-client|perfBench|perfDispatch|perf ' | grep -v grep || true
} > ~/b213f-results/preflight-<worker>.txt 2>&1

# bench6 perf probe
nix shell nixpkgs#perf -c bash -c 'perf --version
  echo perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid)
  perf stat -e cycles -x, -- true 2>&1; echo cycles-probe=$?
  perf stat -e task-clock,context-switches,page-faults -x, -- true 2>&1; echo software-probe=$?' \
  > ~/b213f-results/perf-preflight-bench6-01a27fa0.txt 2>&1
```

Local workstation IAP loopback tunnels (two ssh processes, key/ProxyCommand as above; local
ports 18391–18396 free and bench6 ports 8391–8396 free before start):

```bash
KEY=~/.ssh/google_compute_engine
KH=~/.ssh/google_compute_known_hosts
PROXY='gcloud --configuration=agents compute start-iap-tunnel %h %p --listen-on-stdin --project=agentic-resources --zone=europe-west4-a --verbosity=error'
USER_HOST5=sa_109093299163291667573@bench5-01a27fa0
USER_HOST6=sa_109093299163291667573@bench6-01a27fa0

ssh -F /dev/null -i "$KEY" -o IdentitiesOnly=yes -o UserKnownHostsFile="$KH" \
  -o StrictHostKeyChecking=accept-new -o "ProxyCommand=$PROXY" -NT \
  -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:18391:127.0.0.1:8391 \
  -L 127.0.0.1:18392:127.0.0.1:8392 \
  -L 127.0.0.1:18393:127.0.0.1:8393 \
  -L 127.0.0.1:18394:127.0.0.1:8394 \
  -L 127.0.0.1:18395:127.0.0.1:8395 \
  -L 127.0.0.1:18396:127.0.0.1:8396 "$USER_HOST5" &

ssh -F /dev/null -i "$KEY" -o IdentitiesOnly=yes -o UserKnownHostsFile="$KH" \
  -o StrictHostKeyChecking=accept-new -o "ProxyCommand=$PROXY" -NT \
  -o ExitOnForwardFailure=yes \
  -R 127.0.0.1:8391:127.0.0.1:18391 \
  -R 127.0.0.1:8392:127.0.0.1:18392 \
  -R 127.0.0.1:8393:127.0.0.1:18393 \
  -R 127.0.0.1:8394:127.0.0.1:18394 \
  -R 127.0.0.1:8395:127.0.0.1:18395 \
  -R 127.0.0.1:8396:127.0.0.1:18396 "$USER_HOST6" &
```

Echo server on bench5 (detached with `setsid`, waited for exactly one `serve|` line; node/python3
from nix shell; `LD_LIBRARY_PATH` prefixed with `.lake/build/lib`):

```bash
cd ~/b213f
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c setsid bash -c '
  cd ~/b213f
  export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  exec bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2
' > ~/b213f-results/serve-b213f.out 2> ~/b213f-results/serve-b213f.err < /dev/null &
echo $! > ~/b213f-results/serve.pid
for i in $(seq 1 300); do grep -q '^serve|' ~/b213f-results/serve-b213f.out && break; sleep 0.1; done
grep -c '^serve|' ~/b213f-results/serve-b213f.out
```

Tunnel loopback probe on bench6 (all six tunnel ports open; direct VPC connect still blocked):

```bash
cd ~/b213f
for p in 8391 8392 8393 8394 8395 8396; do
  timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$p" 2>/dev/null \
    && echo "tunnel port $p open" || echo "tunnel port $p failed"
done
timeout 2 bash -c "exec 3<>/dev/tcp/10.164.16.18/8391" 2>/dev/null \
  && echo "direct open" || echo "direct blocked"
```

Observed output: `tunnel port 8391 open`, `tunnel port 8392 open`, `tunnel port 8393 open`,
`tunnel port 8394 open`, `tunnel port 8395 open`, `tunnel port 8396 open`, and `direct blocked`.

```bash
cd ~/b213f
ROUNDS=3 CONNS=8 REQS=1000 PAYLOAD=1024 CLIENT_TIMEOUT=180 bash bench/run.sh \
  --server-host 127.0.0.1 --client compiled --lean-workers 2 \
  --tokio-flavor multi_thread --tokio-workers 2 \
  > ~/b213f-results/client-b213f.out 2> ~/b213f-results/client-b213f.err
```

Perfstat bounded selections on bench6 (after the server/client were stopped), `M` set to the full
measured commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`:

```bash
cd ~/b213f
nix shell nixpkgs#perf -c bash -c '
  cd ~/b213f
  export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  bash bench/runtime.sh --scenario wake-cross-worker --mode cps --carriers 2 --waiters 1 \
    --stage full --iterations 200 --repeats 1 --pin-cpus none --commit '"$M"' \
    --perf-stat --perf-stat-mode software \
    --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
    > ~/b213f-results/runtime-perfstat-c5c452f.txt 2> ~/b213f-results/runtime-perfstat.err
  bash bench/dispatch.sh --scenario dispatch --mode cps --workers 1 --streams 1 \
    --variant inline --outcome-cell join --iterations 200 --repeats 1 --pin-cpus none \
    --commit '"$M"' --perf-stat --perf-stat-mode software \
    --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
    >> ~/b213f-results/dispatch-perfstat-c5c452f.txt 2>> ~/b213f-results/dispatch-perfstat.err
  bash bench/dispatch.sh --scenario lifecycle-join --mode cps --workers 1 --streams 1 \
    --iterations 200 --repeats 1 --pin-cpus none --commit '"$M"' \
    --perf-stat --perf-stat-mode software \
    --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
    >> ~/b213f-results/dispatch-perfstat-c5c452f.txt 2>> ~/b213f-results/dispatch-perfstat.err
'
```

Hardware and auto honesty runs on bench6 (appended to the same perfstat file; stdout/stderr kept
outside the repository):

```bash
nix shell nixpkgs#perf -c bash -c '
  cd ~/b213f
  export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  for mode in hardware auto; do
    bash bench/runtime.sh --scenario calibration --mode cps --iterations 200 --repeats 1 \
      --pin-cpus none --commit '"$M"' --perf-stat --perf-stat-mode "$mode" \
      --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
      >> ~/b213f-results/mode-checks.out 2>> ~/b213f-results/mode-checks.err
    bash bench/dispatch.sh --scenario lifecycle-join --mode cps --workers 1 --streams 1 \
      --iterations 200 --repeats 1 --pin-cpus none --commit '"$M"' --perf-stat \
      --perf-stat-mode "$mode" --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
      >> ~/b213f-results/mode-checks.out 2>> ~/b213f-results/mode-checks.err
  done
'
```

Cleanup and postflight (bench5 server stop, tunnel close, port/process checks, postflight captures):

Bench5 server stop and cleanup check (after the client exited):

```bash
cd ~/b213f
kill -TERM "$(cat ~/b213f-results/serve.pid)"
# follow-up: no defuncEcho/echo-tokio/echo-node/echo-client server processes;
# /run/current-system/sw/bin/ss -ltn | grep -E ':(8391|8392|8393|8394|8395|8396)\b' prints nothing
```

The `serve` process and its children exited on `SIGTERM`; the follow-up process check printed
nothing and ports 8391–8396 were free on bench5. The two local tunnel SSH processes were
terminated and local ports 18391–18396 were confirmed free; on bench6 the tunnel-only user sshd
session holding the `-R` listeners was terminated and ports 8391–8396 were confirmed free.
Postflight capture commands (same shape as preflight, recorded outside the repository):

```bash
cd ~/b213f && {
  date -u +%FT%TZ
  echo "HEAD=$(git rev-parse HEAD)"
  echo "status_begin"; git status --porcelain; echo "status_end"
  echo "diff_exit=$(git diff --quiet; echo $?)"
  echo "cached_diff_exit=$(git diff --cached --quiet; echo $?)"
  echo "loadavg=$(cat /proc/loadavg)"
  echo "ports_begin"
  /run/current-system/sw/bin/ss -ltn | grep -E ':(8391|8392|8393|8394|8395|8396)\b' || true
  echo "ports_end"
  echo "procs_begin"
  ps -eo pid,comm,args | grep -E 'defuncEcho|echo-tokio|echo-node|echo-client|perfBench|perfDispatch|perf |bench/run.sh' | grep -v grep || true
  echo "procs_end"
  echo "exclude:"; cat .git/info/exclude
} > ~/b213f-results/postflight-<worker>.txt 2>&1
```

## Coverage and skip notes

Raw file line counts and field checks:

| file | lines | measured commit | contents | load ranges (1/5/15-minute) |
| --- | --- | --- | --- | --- |
| `b213f-echo-separate-host-c5c452f.txt` | 34 | `c5c452f` | 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`; one paired cycle per mode (`pairs=1`), `rounds=8000` per session (`CONNS` 8 × `REQS` 1000); metadata `summary\|` carries `commit=c5c452f`, `node=unobserved`, `kernel=6.18.64`, `tokio=1.54.2`, `client=compiled`, `serverHost=127.0.0.1`, `leanWorkers=2`, `leanCarriers=2`, `tokioFlavor=multi_thread`, `tokioWorkers=2`, `nodeWorkers=1`, `bindHost=127.0.0.1`, `topology=two-worker`, `cores=8`, `pinning=0-7`, `cpuPlatform=AMD EPYC 9B45`; `serve\|` carries `commit=c5c452f`, `bindHost=0.0.0.0`, `leanWorkers=2`, `tokioWorkers=2`, `topology=two-worker` | 0.02–0.12 / 0.04–0.07 / 0.04–0.05 (bench6 session load fields) |
| `b213f-runtime-perfstat-c5c452f.txt` | 2 | full `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` | 2 `bench\|` lines: `calibration` and `wake-cross-worker` (`carriers=2`, `waiters=1`, `stage=full`, `samples=200`); commit full, `cores=8`, `pinning=0-7`, `kernel=6.18.64`, `cpuPlatform=AMD EPYC 9B45` | 0.00–0.00 / 0.11–0.11 / 0.15–0.15 |
| `b213f-dispatch-perfstat-c5c452f.txt` | 2 | full `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` | 2 `bench\|` lines: `dispatch` (`workers=1`, `streams=1`, `variant=inline`, `outcomeCell=join`, `dispatched=200`, `completed=200`, `samples=200`) and `lifecycle-join` (`workers=1`, `streams=1`, `completed=200`, `samples=200`); same provenance fields | 0.00–0.00 / 0.11–0.11 / 0.15–0.15 |
| `b213f-perfstat-c5c452f.txt` | 8 | full `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` in every `command=` | 6 `status=software` lines (4 software mode, 2 auto mode) and 2 `status=unavailable\|reason=perf-failed` lines (hardware mode); software lines carry `cycles=na`, `instructions=na`, decimal `taskClockMs`, integer `contextSwitches`/`pageFaults`, `rssKb=na`; unavailable lines carry all counters `na`; every line `protocol=1`, `repeat=1`, `mode=cps` (scenario mode) | 0.00/0.11/0.15 from the corresponding bench records (`mode-checks.out` outside the repository for hardware/auto lines) |

No `setup-error|`, `exec-failure|`, `contract-failure|`, `status=incomplete` or `forced-kill|` line
appears in any stdout or stderr stream. Serve stdout has exactly one `serve|` line and empty
stderr; client stdout has 33 lines and empty stderr (34 lines after prepending the `serve|` line);
the runtime, dispatch and mode-checks perfstat stderr captures are empty. The four software
`bench|` stdout records are committed in the two raw runtime/dispatch files. The four hardware/auto
`bench|` stdout records (`mode-checks.out`: calibration and lifecycle-join for `hardware` and
`auto`) are kept outside the repository with the other worker captures and record `commit` full
`c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`, `cores=8`, `pinning=0-7`, `kernel=6.18.64`,
`cpuPlatform=AMD EPYC 9B45` and load `0.00/0.11/0.15`. The preliminary direct attempt
(`attempt-direct-blocked/`) and the aborted `REQS=10000` tunneled client attempt
(`aborted-slow-run/`) are archived outside the repository and are not part of the committed raw
streams; the aborted client produced 8 lines (one async cycle) and its stderr records the
terminated `echo-client` timeout. Cleanup verified no benchmark processes and no listeners on
ports 8391–8396 on either worker after the server and tunnels were stopped.

## Observed results

### Two-worker echo over the IAP loopback tunnel (`b213f-echo-separate-host-c5c452f.txt`)

The server process ran on `bench5-01a27fa0` with `bench/run.sh --serve --bind-host 0.0.0.0
--lean-workers 2 --tokio-workers 2` and emitted exactly one `serve|` line:
`serve|host=0.0.0.0|ports=8391,8395,8396,8392,8393,8394|commit=c5c452f|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=0.0.0.0|topology=two-worker`.
The client process ran on `bench6-01a27fa0` with `ROUNDS=3 CONNS=8 REQS=1000 PAYLOAD=1024
CLIENT_TIMEOUT=180 bash bench/run.sh --server-host 127.0.0.1 --client compiled --lean-workers 2
--tokio-flavor multi_thread --tokio-workers 2` and connected through the IAP loopback tunnel.
`ROUNDS=3` produced one paired cycle per mode (`pairs=1`), 12 `session|`, 9 `pair|` and 11
`summary|` lines (plus the one `serve|` line = 34 lines); every session reports `rounds=8000`,
`client=compiled`, `bindHost=127.0.0.1` and `topology=two-worker`. The metadata `summary|` line is
`summary|commit=c5c452f|node=unobserved|kernel=6.18.64|tokio=1.54.2|client=compiled|serverHost=127.0.0.1|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=127.0.0.1|topology=two-worker|cores=8|pinning=0-7|cpuPlatform=AMD EPYC 9B45`.
`topology=two-worker` is the driver's label; the separate hosts are the server process and
`serve|` line on bench5 and the client process on bench6 via the documented tunnel chain, with
`serverHost=127.0.0.1` and not direct VPC connectivity. Minima are the mode's single paired
session values; ratios are the same-invocation `pair|` ratios (peer rps ÷ LeanIn rps as printed),
never cross-invocation or cross-host ratios. Load is the bench6 client host load (1/5/15-minute)
from the mode's session `loadBefore`/`loadAfter` fields; bench5 server host load is captured in
preflight/postflight.

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio | Tokio min rps (2/2) / ratio | ceiling min rps (1/1) / ratio | load (1/5/15) bench6 | measured on | device (server + client) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `two-worker` (tunnel; serverHost=127.0.0.1) | `async` | 1 | 364.7 | 366.4 / 1.005 | 367.1 / 1.007 | 363.9 / 0.998 | 0.02–0.09/0.04–0.05/0.04–0.05 | `c5c452f` | bench5-01a27fa0 (server) + bench6-01a27fa0 (client) / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (tunnel; serverHost=127.0.0.1) | `cps` | 1 | 352.4 | 370.5 / 1.051 | 364.6 / 1.035 | 357.2 / 1.014 | 0.06–0.12/0.05–0.07/0.04–0.05 | `c5c452f` | bench5-01a27fa0 (server) + bench6-01a27fa0 (client) / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (tunnel; serverHost=127.0.0.1) | `vm` | 1 | 362.2 | 350.9 / 0.969 | 376.9 / 1.041 | 372.9 / 1.030 | 0.03–0.12/0.05–0.07/0.04–0.05 | `c5c452f` | bench5-01a27fa0 (server) + bench6-01a27fa0 (client) / n4d-standard-8 / EPYC 9B45 |

### Software perfstat-wrapped bench records (`b213f-runtime-perfstat-c5c452f.txt`, `b213f-dispatch-perfstat-c5c452f.txt`)

All four records ran on `bench6-01a27fa0` with `--iterations 200 --repeats 1 --pin-cpus none
--commit c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0 --perf-stat --perf-stat-mode software`; each
records `repeat=1`, `cores=8`, `pinning=0-7`, `kernel=6.18.64`, `cpuPlatform=AMD EPYC 9B45`,
`loadBefore`/`loadAfter` = `0.00/0.11/0.15`, and the full commit
`c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`; `processCpuUserMs`/`processCpuSysMs`/`processCpuMs`
were `0` for all four.

| file | scenario | mode | iterations | wallNs | nsPerOp | processWallMs | p50/p99/p999 ns | extra fields | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `b213f-runtime-perfstat-c5c452f.txt` | `calibration` | `cps` | 200 | 1601545 | 8007 | 2 | na/na/na | — | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `b213f-runtime-perfstat-c5c452f.txt` | `wake-cross-worker` | `cps` | 200 | 5288532 | 26442 | 6 | 22784/36315/204847 | `carriers=2`, `waiters=1`, `stage=full`, `samples=200` | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `b213f-dispatch-perfstat-c5c452f.txt` | `dispatch` | `cps` | 200 | 498509 | 2492 | 2 | 1272/2804/8282 | `workers=1`, `streams=1`, `variant=inline`, `outcomeCell=join`, `dispatched=200`, `completed=200`, `samples=200` | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `b213f-dispatch-perfstat-c5c452f.txt` | `lifecycle-join` | `cps` | 200 | 270727 | 1353 | 2 | 360/2724/5208 | `workers=1`, `streams=1`, `completed=200`, `samples=200` | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

### Perfstat counter sidecar (`b213f-perfstat-c5c452f.txt`)

All 8 lines were emitted on `bench6-01a27fa0` by the runs above plus the hardware/auto honesty
runs. Lines 1–4 are `--perf-stat-mode software` (runtime calibration, runtime
`wake-cross-worker`, dispatch `dispatch`, dispatch `lifecycle-join`). Lines 5–6 are
`--perf-stat-mode hardware` (runtime calibration, dispatch `lifecycle-join`) and lines 7–8 are
`--perf-stat-mode auto` (runtime calibration, dispatch `lifecycle-join`); the perfstat grammar
records the scenario mode (`mode=cps`) and not the perfstat mode, so the line sequence is the
order appended to the file. Every line carries `protocol=1`, `repeat=1`, `mode=cps`, and a
`command=` naming the full commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` with
`--iterations 200 --repeat 1`. Hardware-mode lines are
`status=unavailable|reason=perf-failed` with `cycles=na`, `instructions=na`,
`contextSwitches=na`, `pageFaults=na` and `rssKb=na`; no hardware counter is claimed. Auto-mode
lines are `status=software` with `cycles=na|instructions=na`. Software lines carry `rssKb=na`
because `/usr/bin/time` is absent on the worker. Load is `0.00/0.11/0.15` from the corresponding
bench stdout records (`mode-checks.out` outside the repository for the hardware/auto lines, the
committed runtime/dispatch raw files for lines 1–4).

| # | run | scenario | mode | status / reason | taskClockMs | contextSwitches | pageFaults | rssKb | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | runtime `--perf-stat-mode software` | `calibration` | `cps` | `status=software` | 24.83 | 0 | 1813 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 2 | runtime `--perf-stat-mode software` | `wake-cross-worker` | `cps` | `status=software` | 32.84 | 0 | 3139 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 3 | dispatch `--perf-stat-mode software` | `dispatch` | `cps` | `status=software` | 25.91 | 0 | 2634 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 4 | dispatch `--perf-stat-mode software` | `lifecycle-join` | `cps` | `status=software` | 25.77 | 0 | 2578 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 5 | runtime `--perf-stat-mode hardware` | `calibration` | `cps` | `status=unavailable` / `reason=perf-failed` | na | na | na | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 6 | dispatch `--perf-stat-mode hardware` | `lifecycle-join` | `cps` | `status=unavailable` / `reason=perf-failed` | na | na | na | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 7 | runtime `--perf-stat-mode auto` | `calibration` | `cps` | `status=software` | 24.86 | 0 | 1809 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 8 | dispatch `--perf-stat-mode auto` | `lifecycle-join` | `cps` | `status=software` | 25.93 | 0 | 2575 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

## Limits and decision

- No direct VPC-internal separate-host echo exists; the recorded echo used the IAP SSH loopback
  tunnel and records `serverHost=127.0.0.1`. No true separate-host VPC-internal connectivity is
  claimed.
- No cross-machine, cross-host or cross-campaign ratio is claimed here against B213 (`b4c4a0a`),
  B230 (`4e97039`), B222 (`4dd7281`/`0ec0edb`), the local records or any other campaign. Every
  echo ratio quoted is that cycle's same-invocation `pair|` ratio (peer rps ÷ LeanIn rps emitted
  in the same `pair|` line); the tunnel latency dominates the absolute rps so these rows describe
  the tunneled transport, not direct-host performance.
- Software perfstat records only `task-clock,context-switches,page-faults` counters on a PMU-less
  host; `cycles=na` and `instructions=na` are explicit non-claims. Hardware-mode perfstat produced
  `status=unavailable|reason=perf-failed` with all counters `na`; auto mode produced
  `status=software`. No hardware counter or PMU measurement is claimed, and `rssKb=na` records
  that `/usr/bin/time` was absent on the worker.
- No timing magnitude, elapsed duration or threshold is claimed or asserted by these records;
  records are printed evidence. Historical raw files and `docs/PERFORMANCE.md` §13 and §14.1–§14.10
  remain byte-unchanged. No runtime, driver, test or threshold change was made beyond the slice-1
  perfstat mode already in `c5c452f`; no automated benchmark cadence was added; the workers were
  not created, stopped or deleted, and no firewall rule was created, edited, enabled or deleted by
  the recorded measurement (the temporary GCE rule was removed before the tunnel run and the host
  firewall was left unchanged).
- The bounded `REQS=1000` workload, `CLIENT_TIMEOUT=180` watchdog and tunnel transport are
  transit-latency accommodations for the tunneled echo only; `ROUNDS=3 CONNS=8 PAYLOAD=1024` and
  all client flags were unchanged, and throughput (~380 rps across all arms) is bottlenecked by
  the IAP SSH loopback tunnel round-trip latency, not by a VPC-internal network or server
  capacity. The earlier aborted `REQS=10000` attempt is recorded as an incident above and produced
  no accepted stream.

## File index

| file | producer | contents |
| --- | --- | --- |
| `b213f-echo-separate-host-c5c452f.txt` | bench5 `bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` + bench6 `bench/run.sh --server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2` with `ROUNDS=3 CONNS=8 REQS=1000 PAYLOAD=1024 CLIENT_TIMEOUT=180` over the IAP loopback tunnel | 34 lines: 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`; commit `c5c452f`; bench6 load `0.02–0.12/0.04–0.07/0.04–0.05` |
| `b213f-runtime-perfstat-c5c452f.txt` | `bench/runtime.sh --scenario wake-cross-worker --mode cps --carriers 2 --waiters 1 --stage full --iterations 200 --repeats 1 --pin-cpus none --commit ... --perf-stat --perf-stat-mode software` | 2 `bench\|` lines: `calibration` and `wake-cross-worker`; full commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`; load `0.00/0.11/0.15` |
| `b213f-dispatch-perfstat-c5c452f.txt` | `bench/dispatch.sh --scenario dispatch` and `--scenario lifecycle-join` with `--perf-stat --perf-stat-mode software` | 2 `bench\|` lines: `dispatch` and `lifecycle-join`; full commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`; load `0.00/0.11/0.15` |
| `b213f-perfstat-c5c452f.txt` | `--perf-stat-out` sidecar lines for the software runs and the hardware/auto honesty runs | 8 `perfstat\|` lines: 6 `status=software`, 2 `status=unavailable\|reason=perf-failed`; full commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` in every `command=` |
| `campaign-b213f-c5c452f.md` | this sidecar | provenance, transport, setup, commands, coverage, observed tables, limits and file index |

Worker-side captures kept outside the repository: preflight and postflight captures,
`binary-interpreters-<worker>.txt`, `perf-preflight-bench6-01a27fa0.txt`, `mode-checks.out` and
`.err`, `runtime-perfstat.err`, `dispatch-perfstat.err`, `client-b213f.err`, `serve-b213f.err`,
and the archived `attempt-direct-blocked/` and `aborted-slow-run/` captures.

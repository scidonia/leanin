# True VPC-internal separate-host echo — measured on `6936d5ab8acc90e71f6daf75169c6920aeffe2fa`

Campaign metadata sidecar for the true VPC-internal two-worker echo raw stream in this directory.
The echo `serve|`, `session|`, `pair|` and `summary|` lines carry commit, load, cores, pinning,
kernel and cpuPlatform fields for the client, and the `serve|` line carries the server commit and
bind host. The sidecar records both workers' device, tree and transport provenance, the boot
firewall and temporary GCE rule, setup notes, cleanup verification, exact commands, load ranges,
coverage and skip notes, observed results, limits and the file index.

## Provenance

- **Measured commit:** `6936d5ab8acc90e71f6daf75169c6920aeffe2fa` (`6936d5a`). The raw stream,
  this sidecar and `docs/PERFORMANCE.md` §14.12 were recorded in a later
  documentation/records-only commit; the measured code commit remains the full
  `6936d5ab8acc90e71f6daf75169c6920aeffe2fa`.
- **Date:** 2026-12-18 (UTC).
- **Server worker:** `bench-b213g-server-01a27fa0`, internal IP `10.164.16.40`, project
  `agentic-resources`, zone `europe-west4-a`, GCE `n4d-standard-8` (8 vCPU / 32 GB), image-family
  `nixos-x86-64` in image-project `agentic-resources`, AMD EPYC 9B45, kernel `6.18.64`, NixOS
  26.05 (Yarara), online CPUs `0-7` (`nproc` 8), Nix 2.34.9.
- **Client load-generator worker:** `bench-b213g-client-01a27fa0`, internal IP `10.164.16.41`,
  project `agentic-resources`, zone `europe-west4-a`, GCE `n4d-standard-8` (8 vCPU / 32 GB),
  image-family `nixos-x86-64` in image-project `agentic-resources`, AMD EPYC 9B45, kernel
  `6.18.64`, NixOS 26.05 (Yarara), online CPUs `0-7` (`nproc` 8), Nix 2.34.9.
- **Worker metadata and lifecycle:** both workers ran in network `agentic-workers` (subnet
  `agentic-workers-europe-west4`), with no external IPv4 (no `accessConfigs` entry in the
  instance metadata), tag `bench-b213g-echo`, scheduling on-demand `STANDARD` (`preemptible:
  false`), lease metadata `2h`, `peer-ip` metadata set to the other worker
  (`10.164.16.41` on the server, `10.164.16.40` on the client), and service account
  `agentic-worker-metrics@agentic-resources.iam.gserviceaccount.com`. Both workers were created
  for the run and deleted after it.
- **Preflight/postflight (UTC, 2026-12-18).** Server `bench-b213g-server-01a27fa0`:
  preflight capture `2026-12-18T10:24:46Z` with loadavg `1.56 0.83 0.33` (1/5/15-minute),
  `HEAD` full `6936d5ab8acc90e71f6daf75169c6920aeffe2fa`, `git status --porcelain` empty,
  `git diff --quiet` exit 0 and `git diff --cached --quiet` exit 0, no benchmark processes and
  no listeners on ports 8391–8396; postflight capture `2026-12-18T10:25:59Z` with loadavg
  `0.49 0.66 0.30`, the same full `HEAD`, empty `git status --porcelain`, both diff checks exit
  0, ports 8391–8396 empty and no benchmark or server processes. Client
  `bench-b213g-client-01a27fa0`: preflight capture `2026-12-18T10:24:56Z` with loadavg
  `0.75 0.69 0.30`, the same full `HEAD`, empty `git status --porcelain`, both diff checks exit
  0, no benchmark processes; postflight capture `2026-12-18T10:25:53Z` with loadavg
  `0.41 0.60 0.29`, the same full `HEAD`, empty `git status --porcelain`, both diff checks exit
  0, ports 8391–8396 empty and no benchmark or server processes. The server boot firewall marker
  records shell start `2026-12-18T10:20:19Z` and the client marker records shell start
  `2026-12-18T10:20:27Z`.
- **Clean tree:** each worker had a bare `b213g.git` in its home directory, the local branch
  `wi/b213g` was pushed into it, and each worker cloned it to `b213g` in its home directory
  checked out detached at
  `6936d5ab8acc90e71f6daf75169c6920aeffe2fa`; `git rev-parse HEAD` printed that full commit and
  `git status --porcelain` was empty in preflight and postflight. The worker-local
  `.git/info/exclude` recorded `bench/echo-client` and `bench/echo-tokio/target/` on both
  workers (metadata only, no tracked edit). No tracked source, driver or test changed on either
  worker.
- **Pinning:** the echo `session|` and metadata `summary|` lines carry `cores=8` and
  `pinning=0-7`; no CPU affinity was applied and `bench/run.sh` has no `--pin-cpus` knob.
- **Tool versions:** the client metadata `summary|` line records `node=unobserved` and
  `tokio=1.54.2` (the compiled client host runs no local Node check and no local echo peer);
  the first serve start fetched/built Node `24.22.3` (setup stderr 6612 bytes), and the serve was
  restarted after caching so the final serve stderr was 0 bytes. The embedded loader capture
  printed the dev-shell banner `leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit
  eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)` while patching.

## Transport, topology and connectivity

- **Direct VPC-internal connectivity between two distinct workers.** The server process ran on
  `bench-b213g-server-01a27fa0` (`10.164.16.40`) and the client process ran on
  `bench-b213g-client-01a27fa0` (`10.164.16.41`) over the VPC network `agentic-workers`. No IAP
  tunnel and no SSH `-L`/`-R` forwarding was used.
- The server ran `bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2`
  (started `2026-12-18T10:25:17Z`) and emitted exactly one `serve|` line:
  `serve|host=0.0.0.0|ports=8391,8395,8396,8392,8393,8394|commit=6936d5a|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=0.0.0.0|topology=two-worker`.
- The client ran `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 CLIENT_TIMEOUT=300 bash
  bench/run.sh --server-host 10.164.16.40 --client compiled --lean-workers 2 --tokio-flavor
  multi_thread --tokio-workers 2` from `2026-12-18T10:25:23Z` to `2026-12-18T10:25:32Z`. The
  metadata `summary|` line is
  `summary|commit=6936d5a|node=unobserved|kernel=6.18.64|tokio=1.54.2|client=compiled|serverHost=10.164.16.40|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=127.0.0.1|topology=two-worker|cores=8|pinning=0-7|cpuPlatform=AMD EPYC 9B45`.
  `bindHost=127.0.0.1` in the client `session|`/`summary|` rows is the driver's default metadata;
  the actual connection target is `serverHost=10.164.16.40`, and the `serve|` line records
  `bindHost=0.0.0.0`.
- A direct connectivity probe from the client at `2026-12-18T10:25:42Z` to `10.164.16.40`
  (loadavg `0.48 0.62 0.30`) opened all six ports 8391–8396: `direct port 8391 open` through
  `direct port 8396 open`.

## Setup notes (no tracked source change)

- **Staging.** Each worker received an empty bare `b213g.git` in its home directory; branch
  `wi/b213g` was pushed into it; each worker cloned it to `b213g` in its home directory,
  checked out detached at
  `6936d5ab8acc90e71f6daf75169c6920aeffe2fa`; `.git/info/exclude` records `bench/echo-client`
  and `bench/echo-tokio/target/`. The flake closure was copied to both workers with the
  `flake-closure` transfer. The locally realised dev-shell environment
  `/nix/store/vbiajnbknrlf9kafvh075il4597lyais-leanin-env` and Lean path
  `/nix/store/qkxmpfi6gga0icgry38jmrk2glfj9wn1-lean4-4.35.0` were copied with their closure.
  Build artifacts stayed out of tracked status.
- **Builds.** On both workers: `nix develop -c lake build defuncEcho`, `nix shell
  nixpkgs#rustc nixpkgs#gcc -c rustc -O bench/echo-client.rs -o bench/echo-client`, and
  `nix shell nixpkgs#rustc nixpkgs#cargo nixpkgs#gcc -c cargo build --release
  --manifest-path bench/echo-tokio/Cargo.toml` (Tokio `1.54.2`).
- **Interpreter patching.** The loader resolved to
  `/nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2`.
  `.lake/build/bin/defuncEcho` had `/lib64/ld-linux-x86-64.so.2` and was patched to that loader
  on both workers; `bench/echo-tokio/target/release/echo-tokio` and `bench/echo-client` already
  had `/nix/store/pagq7gjgxqbi09g0091x2cxwq2kwxyx8-glibc-2.42-103/lib/ld-linux-x86-64.so.2`
  and kept it. Before/after lists are in the worker-side interpreter captures kept outside the
  repository; the Lean dev-shell printed its banner into the capture while patching Lean
  executables.
- **Boot/host firewall and initial startup-script issue.** The stock `gce-worker-base` image
  enables the NixOS iptables firewall chain `nixos-fw` with only tcp 22 accepted (plus loopback,
  conntrack `ESTABLISHED,RELATED`, icmp echo-request and the final log-refuse rule). A
  benchmark-specific GCE metadata startup-script runs as root via `google-startup-scripts` and
  inserts only the peer `/32` rule on tcp 8391:8396 into `nixos-fw` before
  `nixos-fw-log-refuse`. The first script read `curl` from `PATH` and used `nft`, but
  `google-startup-scripts`' `PATH` lacked `curl` and the stock backend is iptables, so no marker
  was written. The corrected script below was applied via `metadata-from-file` and the instances
  reset, producing the markers on both workers:

```sh
#!/bin/sh
set -eu
out=/tmp/bench-b213g-firewall.txt
{
  echo "date=$(date -u +%FT%TZ)"
  PEER="$(/run/current-system/sw/bin/curl -sfS -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/instance/attributes/peer-ip)"
  echo "peer=$PEER"
  i=0
  until /run/current-system/sw/bin/iptables -w -S nixos-fw >/dev/null 2>&1; do
    i=$((i+1))
    [ "$i" -lt 150 ] || { echo "iptables chain nixos-fw absent"; exit 1; }
    sleep 0.2
  done
  /run/current-system/sw/bin/iptables -w -I nixos-fw 1 -s "$PEER/32" -p tcp --dport 8391:8396 -j nixos-fw-accept
  echo "rule_added=1"
  /run/current-system/sw/bin/iptables -w -S nixos-fw
} > "$out" 2>&1 || true
chmod 0644 "$out" 2>/dev/null || true
```

  Observed marker on the server: `date=2026-12-18T10:20:19Z`, `peer=10.164.16.41`,
  `rule_added=1`, with rule
  `-A nixos-fw -s 10.164.16.41/32 -p tcp -m tcp --dport 8391:8396 -j nixos-fw-accept`.
  Observed marker on the client: `date=2026-12-18T10:20:27Z`, `peer=10.164.16.40`,
  `rule_added=1`, with rule
  `-A nixos-fw -s 10.164.16.40/32 -p tcp -m tcp --dport 8391:8396 -j nixos-fw-accept`.
  Baseline rules shown alongside were `-N nixos-fw`, the peer rule, `-A nixos-fw -i lo -j
  nixos-fw-accept`, `-A nixos-fw -m conntrack --ctstate RELATED,ESTABLISHED -j nixos-fw-accept`,
  `-A nixos-fw -p tcp -m tcp --dport 22 -j nixos-fw-accept`, `-A nixos-fw -p icmp -m icmp
  --icmp-type 8 -j nixos-fw-accept`, and `-A nixos-fw -j nixos-fw-log-refuse`. These rules
  existed only on the ephemeral workers' boot disks and were removed with the workers.
- **Temporary GCE ingress rule.** Rule `bench-b213g-echo` in project `agentic-resources`,
  network `agentic-workers`, direction `INGRESS`, action `ALLOW`, tcp 8391–8396, source ranges
  `10.164.16.40/32` and `10.164.16.41/32`, target tags `bench-b213g-echo`, priority 1000,
  disabled false. Exact create command:

```bash
gcloud compute firewall-rules create bench-b213g-echo --project=agentic-resources \
  --network=agentic-workers --direction=INGRESS --action=ALLOW \
  --rules=tcp:8391-8396 \
  --source-ranges=10.164.16.40/32,10.164.16.41/32 \
  --target-tags=bench-b213g-echo
```

  The rule and both workers were deleted after the measurement; deletion and the
  observed absence are recorded in the next section.
- **Residual setup load.** The preflight and client session load averages include residual
  setup-build load and are recorded as observed, not as idle-zero.

## Cleanup verified

- Postflight captures found no listeners on ports 8391–8396 and no benchmark or server processes
  on either worker (server `2026-12-18T10:25:59Z`, client `2026-12-18T10:25:53Z`); both trees
  remained at `6936d5ab8acc90e71f6daf75169c6920aeffe2fa` with empty status and diff checks.
- Deletion output, verbatim:

```text
DELETE FIREWALL
$ gcloud compute firewall-rules delete bench-b213g-echo --project=agentic-resources --quiet
Deleted [https://www.googleapis.com/compute/v1/projects/agentic-resources/global/firewalls/bench-b213g-echo].
firewall_delete_rc=0

DELETE WORKERS
$ gcloud --configuration=agents compute instances delete bench-b213g-server-01a27fa0 bench-b213g-client-01a27fa0 --project=agentic-resources --zone=europe-west4-a --quiet
WARNING: This command is using service account impersonation. All API calls will be executed as [agentic-worker-provisioner@agentic-resources.iam.gserviceaccount.com].
Deleted [https://www.googleapis.com/compute/v1/projects/agentic-resources/zones/europe-west4-a/instances/bench-b213g-server-01a27fa0].
Deleted [https://www.googleapis.com/compute/v1/projects/agentic-resources/zones/europe-west4-a/instances/bench-b213g-client-01a27fa0].
instances_delete_rc=0

ABSENCE CHECKS
$ gcloud compute firewall-rules list --project=agentic-resources --filter='name=bench-b213g-echo' --format='value(name)'
firewall_list_rc=0 stdout=[]
$ gcloud --configuration=agents compute instances list --project=agentic-resources --filter='name~bench-b213g' --format='value(name)'
instances_list_rc=0 stdout=[]

No GCE firewall rule or bench-b213g instance remains.
```

- The absence capture at `2026-12-18T10:26:57Z` showed empty instance and firewall
  lists (`instances:` empty, `firewall_rules:` empty). The host `nixos-fw` rule existed only on
  the ephemeral workers' boot disks and was deleted with the workers.

## Commands

Worker staging and builds (as run; tilde paths inside the blocks are worker-local and captures
stayed outside the repository):

```bash
# on each worker
mkdir -p ~/b213g.git && git -C ~/b213g.git init --bare
# from the local worktree, branch wi/b213g pushed to each worker's ~/b213g.git:
#   git push <worker>:~/b213g.git wi/b213g
git clone ~/b213g.git ~/b213g && git -C ~/b213g checkout --detach 6936d5ab8acc90e71f6daf75169c6920aeffe2fa
printf 'bench/echo-client\nbench/echo-tokio/target/\n' >> ~/b213g/.git/info/exclude
mkdir -p ~/b213g-results

cd ~/b213g
nix develop -c lake build defuncEcho
nix shell nixpkgs#rustc nixpkgs#gcc -c rustc -O bench/echo-client.rs -o bench/echo-client
nix shell nixpkgs#rustc nixpkgs#cargo nixpkgs#gcc -c cargo build --release \
  --manifest-path bench/echo-tokio/Cargo.toml
```

Interpreter before/after capture and patch (loader resolved per worker; the per-worker output is
in the outside-repository interpreter captures):

```bash
cd ~/b213g
LOADER="$(nix develop -c gcc -print-file-name=ld-linux-x86-64.so.2 | tail -1)"
{
  echo "worker=<name>"; echo "date=$(date -u +%FT%TZ)"; echo "loader=$LOADER"
  for f in .lake/build/bin/defuncEcho bench/echo-tokio/target/release/echo-tokio bench/echo-client; do
    echo "before $f: $(nix develop -c patchelf --print-interpreter "$f" | tail -1)"
  done
  for f in .lake/build/bin/defuncEcho bench/echo-tokio/target/release/echo-tokio bench/echo-client; do
    cur="$(nix develop -c patchelf --print-interpreter "$f" | tail -1)"
    if [ "$cur" = "/lib64/ld-linux-x86-64.so.2" ]; then
      nix develop -c patchelf --set-interpreter "$LOADER" "$f" && echo "patched $f"
    else echo "kept $f"; fi
  done
  for f in .lake/build/bin/defuncEcho bench/echo-tokio/target/release/echo-tokio bench/echo-client; do
    echo "after $f: $(nix develop -c patchelf --print-interpreter "$f" | tail -1)"
  done
} > ~/b213g-results/binary-interpreters-<worker>.txt 2>&1
```

Preflight and postflight captures (outside the repository):

```bash
cd ~/b213g && {
  date -u +%FT%TZ
  echo "HEAD=$(git rev-parse HEAD)"
  echo "status_begin"; git status --porcelain; echo "status_end"
  echo "diff_exit=$(git diff --quiet; echo $?)"
  echo "cached_diff_exit=$(git diff --cached --quiet; echo $?)"
  echo "nproc=$(nproc)"; echo "online_cpus=$(cat /sys/devices/system/cpu/online)"
  echo "uname=$(uname -r)"; grep -m1 'model name' /proc/cpuinfo
  cat /etc/os-release; echo "loadavg=$(cat /proc/loadavg)"; echo "nix=$(nix --version)"
  /run/current-system/sw/bin/ss -ltn | grep -E ':(8391|8392|8393|8394|8395|8396)\b' || true
  ps -eo pid,comm,args | grep -E 'defuncEcho|echo-tokio|echo-node|echo-client|bench/run.sh' | grep -v grep || true
} > ~/b213g-results/preflight-<worker>.txt 2>&1
```

Postflight used the same shape with `ports_begin`/`ports_end`, `procs_begin`/`procs_end` and
`exclude:` showing `.git/info/exclude`, followed by the firewall marker block.

Echo server on `bench-b213g-server-01a27fa0` (detached, waited for exactly one `serve|` line;
`LD_LIBRARY_PATH` prefixed with `.lake/build/lib`):

```bash
cd ~/b213g
# first serve start fetched/built nodejs 24.22.3 (setup stderr 6612 bytes); restarted after caching
exec bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2 \
  > ~/b213g-results/serve-b213g.out 2> ~/b213g-results/serve-b213g.err < /dev/null &
```

Direct connectivity probe on `bench-b213g-client-01a27fa0`:

```bash
for p in 8391 8392 8393 8394 8395 8396; do
  timeout 3 bash -c "exec 3<>/dev/tcp/10.164.16.40/$p" 2>/dev/null \
    && echo "direct port $p open" || echo "direct port $p failed"
done
```

Observed output: `direct port 8391 open` through `direct port 8396 open` (all six).

Recorded client invocation on `bench-b213g-client-01a27fa0`:

```bash
cd ~/b213g
ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 CLIENT_TIMEOUT=300 bash bench/run.sh \
  --server-host 10.164.16.40 --client compiled --lean-workers 2 \
  --tokio-flavor multi_thread --tokio-workers 2 \
  > ~/b213g-results/client-b213g.out 2> ~/b213g-results/client-b213g.err
```

Cleanup commands:

```bash
gcloud compute firewall-rules delete bench-b213g-echo --project=agentic-resources --quiet
gcloud compute instances delete bench-b213g-server-01a27fa0 bench-b213g-client-01a27fa0 \
  --zone=europe-west4-a --project=agentic-resources --quiet
```

The actual instance-delete invocation used `--configuration=agents` as recorded
verbatim in the Cleanup verified section; absence was checked with:

```bash
gcloud compute instances list --filter='name~bench-b213g'
gcloud compute firewall-rules list --filter='name=bench-b213g-echo'
```

## Load ranges

All loads are 1/5/15-minute averages. Figures include residual setup-build load and are not
claimed as idle-zero.

| source | server (1/5/15) | client (1/5/15) |
| --- | --- | --- |
| preflight / postflight captures | 1.56–0.49 / 0.83–0.66 / 0.33–0.30 (pre/post only) | 0.75–0.41 / 0.69–0.60 / 0.30–0.29 (pre/post only) |
| session `loadBefore`/`loadAfter` fields | not recorded in session lines | 0.49–0.57 / 0.63–0.65 / 0.29–0.30 |
| `async` session load | — | 0.49–0.53 / 0.63–0.64 / 0.29–0.30 |
| `cps` session load | — | 0.53 / 0.64 / 0.30 |
| `vm` session load | — | 0.53–0.57 / 0.64–0.65 / 0.30 |

The direct connectivity probe at 10:25:42Z recorded client loadavg `0.48 0.62 0.30`.

## Coverage and skip notes

Raw file line counts and field checks:

| file | lines | measured commit | contents | load ranges (1/5/15-minute) |
| --- | --- | --- | --- | --- |
| `b213g-echo-vpc-internal-6936d5a.txt` | 34 | `6936d5a` | 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`; one paired cycle per mode (`pairs=1`), `rounds=80000` per session (`CONNS` 8 × `REQS` 10000); metadata `summary\|` carries `commit=6936d5a`, `node=unobserved`, `kernel=6.18.64`, `tokio=1.54.2`, `client=compiled`, `serverHost=10.164.16.40`, `leanWorkers=2`, `leanCarriers=2`, `tokioFlavor=multi_thread`, `tokioWorkers=2`, `nodeWorkers=1`, `bindHost=127.0.0.1`, `topology=two-worker`, `cores=8`, `pinning=0-7`, `cpuPlatform=AMD EPYC 9B45`; `serve\|` carries `commit=6936d5a`, `bindHost=0.0.0.0`, `leanWorkers=2`, `tokioWorkers=2`, `topology=two-worker` | client session load `0.49–0.57 / 0.63–0.65 / 0.29–0.30`; server preflight/postflight `1.56–0.49 / 0.83–0.66 / 0.33–0.30`; client preflight/postflight `0.75–0.41 / 0.69–0.60 / 0.30–0.29` |

No `setup-error|`, `exec-failure|`, `contract-failure|`, `status=incomplete`, `forced-kill|` or
`blocked|` line appears in any stdout or stderr stream. The raw file is 34 lines: the single
`serve|` line followed by the 33 client stdout lines (1 `order|`, 12 `session|`, 9 `pair|`,
11 `summary|`); each session reports `rounds=80000`, `client=compiled`, `bindHost=127.0.0.1`
and `topology=two-worker`. Final serve stderr and client stderr are both 0 bytes. The first
serve start's setup stderr was 6612 bytes (Node 24.22.3 fetch/build); the restarted server after
caching produced the committed stream with empty stderr. Worker-side captures (preflight,
postflight, connectivity probe, binary interpreters, first serve stderr and metadata JSON/YAML)
stay outside the repository.

## Observed results

### True VPC-internal separate-host echo (`b213g-echo-vpc-internal-6936d5a.txt`)

The server process ran on `bench-b213g-server-01a27fa0` (`10.164.16.40`) with `bench/run.sh
--serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` and emitted exactly one `serve|`
line as quoted above. The client process ran on `bench-b213g-client-01a27fa0` (`10.164.16.41`)
with `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 CLIENT_TIMEOUT=300 bash bench/run.sh
--server-host 10.164.16.40 --client compiled --lean-workers 2 --tokio-flavor multi_thread
--tokio-workers 2`. `ROUNDS=3` produced one paired cycle per mode (`pairs=1`), 12 `session|`,
9 `pair|` and 11 `summary|` lines (plus the one `serve|` line = 34 lines). `serverHost=10.164.16.40`
is the client connection target; `bindHost=127.0.0.1` in client rows is the driver default
metadata; the `serve|` line records `bindHost=0.0.0.0`. Minima are the mode's single paired
session values; ratios are the same-invocation `pair|` ratios (peer rps ÷ LeanIn rps as printed),
never cross-invocation, cross-host or cross-campaign ratios. Load is the client host load
(1/5/15-minute) from the mode's session `loadBefore`/`loadAfter` fields; server host load is
captured in preflight/postflight and the sidecar load table.

| transport | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio | Tokio min rps (2/2) / ratio | ceiling min rps (1/1) / ratio | load (1/5/15) client | measured on | device (server + client) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| direct VPC-internal (`serverHost=10.164.16.40`; no tunnel) | `async` | 1 | 80514.6 | 135032.2 / 1.677 | 142815.9 / 1.774 | 176013.2 / 2.186 | 0.49–0.53/0.63–0.64/0.29–0.30 | `6936d5a` | bench-b213g-server-01a27fa0 + bench-b213g-client-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| direct VPC-internal (`serverHost=10.164.16.40`; no tunnel) | `cps` | 1 | 61962.4 | 158958.7 / 2.565 | 136350.8 / 2.201 | 164351.2 / 2.652 | 0.53/0.64/0.30 | `6936d5a` | bench-b213g-server-01a27fa0 + bench-b213g-client-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| direct VPC-internal (`serverHost=10.164.16.40`; no tunnel) | `vm` | 1 | 81119.9 | 135695.9 / 1.673 | 142983.2 / 1.763 | 147975.7 / 1.824 | 0.53–0.57/0.64–0.65/0.30 | `6936d5a` | bench-b213g-server-01a27fa0 + bench-b213g-client-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

## Limits and decision

- These are printed records for commit `6936d5ab8acc90e71f6daf75169c6920aeffe2fa` on
  `bench-b213g-server-01a27fa0` (server) and `bench-b213g-client-01a27fa0` (client), both
  `n4d-standard-8 / EPYC 9B45`, kernel `6.18.64`, NixOS 26.05. They are printed records, not
  asserted thresholds.
- Only this invocation's same-invocation `pair|` ratios (peer rps ÷ LeanIn rps emitted in the
  same `pair|` line) are recorded. No cross-machine, cross-host or cross-campaign ratio is
  claimed against B213, B219, B222, B230, B213F or any other record.
- No perfstat or PMU measurement is claimed; this campaign ran no perfstat wrapping. No CPU
  affinity was applied: `cores=8`, `pinning=0-7`, and `bench/run.sh` has no `--pin-cpus` knob.
- Historical raw records under `bench/results` and `docs/PERFORMANCE.md` §13 and §14.1–§14.11
  remain byte-unchanged. No runtime, driver, test or threshold change was made by this campaign,
  and no automated benchmark cadence was added.
- Workers were created for the run and deleted after it; the temporary GCE rule
  `bench-b213g-echo` was deleted and absence was verified. The host `nixos-fw` peer rule existed
  only on the ephemeral workers' boot disks and was removed with them. Worker-side captures stay
  outside the repository.

## File index

| file | producer | contents |
| --- | --- | --- |
| `b213g-echo-vpc-internal-6936d5a.txt` | server `bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` on `bench-b213g-server-01a27fa0` + client `bench/run.sh --server-host 10.164.16.40 --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2` on `bench-b213g-client-01a27fa0` with `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 CLIENT_TIMEOUT=300` over direct VPC-internal connectivity | 34 lines: 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`; commit `6936d5a`, `serverHost=10.164.16.40`, `cores=8`, `pinning=0-7`, `cpuPlatform=AMD EPYC 9B45`; client session load `0.49–0.57/0.63–0.65/0.29–0.30` |
| `campaign-b213g-6936d5a.md` | this sidecar | provenance, transport and topology, boot firewall and GCE rule setup, cleanup verification, exact commands, load ranges, coverage, observed results, limits and file index |

Worker-side captures kept outside the repository: preflight and postflight captures,
`connectivity-probe-client.txt`, `binary-interpreters-<worker>.txt`, `serve-b213g.first.err`
(6612 bytes), `serve-b213g.err` and `client-b213g.err` (both 0 bytes), instance metadata
captures, firewall rule captures and cleanup absence capture.

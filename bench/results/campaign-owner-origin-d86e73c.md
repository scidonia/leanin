# Owner-origin paired campaign — base `260dfda`, head `d86e73c`

Campaign metadata sidecar for the paired raw records in
`bench/results/owner-origin-paired-d86e73c.txt`. The raw file holds the exact
per-invocation commands, `bench|...` records, load samples and derived pair lines;
this sidecar holds provenance, host shape, build state, commands and limits.

## Provenance

- **Base commit:** `260dfda1988fcfa342b0ff178bab494389675663` (`260dfda`).
- **Measured head commit:** `d86e73c83fd9153522dad633547e1491fe1edb1c` (`d86e73c`), branch `wi/o290`.
  The head source bytes are commit `d86e73c`; the new measurement harness file is
  not part of the Lean or C build inputs.
- **Date:** 2026-12-21 (UTC). Paired measurement window 00:04:10Z–00:04:19Z.
- **Host:** `guanyin`, NixOS 27.05 Axolotl, kernel `6.18.68`, AMD Ryzen 9
  7950X3D 16-Core Processor, 32 online logical CPUs, 124.9 GiB RAM. No cloud
  worker was used. No CPU pinning or affinity was applied (`pinning=0-31` in every
  `bench|...` record). `pinned-serve` used within-process loopback connections.
- **Harness:** `bench/results/owner-origin-paired-harness.sh`, parameterized over
  scenario kind, level, iterations, repeat, cycles, arm binaries, arm commits,
  watchdog seconds and retry budget; it writes no files in the repository.
- **Raw record:** `bench/results/owner-origin-paired-d86e73c.txt`.

## Host shape and toolchain

- Lean 4.35.0 (`leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit
  eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)`), built through `nix develop`.
- Both arms are clean source builds with no shared `.lake`: the base tree was
  extracted from `git archive 260dfda1988fcfa342b0ff178bab494389675663` with no
  `.git` and no `.lake`, and the head tree was built in the item worktree.
- Both arms built `perfBench` and `perfWorkloads` in one `nix develop -c lake build
  perfBench perfWorkloads` invocation each; each reported
  `Build completed successfully (132 jobs)`.
- Base and head binary identities:

| arm | binary | SHA-256 |
| --- | --- | --- |
| base | `perfBench` | `b1bfb6e8baa15b5179ab8e1677d481e9358ff59cb37298ae93e300946df52ff6` |
| head | `perfBench` | `8dfb6113e338ff8d9b9724bd6e703dad2356300bd29999bf3822d754294f4e3b` |
| base | `perfWorkloads` | `0c294724ae2dff1485d5daae0a022cfd3bb5214e1f726aeb715c601e428489f7` |
| head | `perfWorkloads` | `f55f35395af283386863a5a0d76bac2b0078a09e54f5c67f7b01020679af7b6f` |

The base extraction tree `/tmp/o290-base-l9wL3m` was removed after capture; only
the committed raw text record and this sidecar remain. The head build output under
`.lake/` is not tracked.

## Build state

Base extraction and both builds were performed under the host heavy-command lock:

```bash
flock /tmp/maren-heavy-build.lock bash -c '
set -e
base=$(mktemp -d /tmp/o290-base-XXXXXX) # /tmp/o290-base-l9wL3m
cd /home/maren/.omp/wt/dag-0.29-5e824a3-run/worktrees/O290
git archive 260dfda1988fcfa342b0ff178bab494389675663 | tar -x -C "$base"
cd "$base" && nix develop -c lake build perfBench perfWorkloads
cd /home/maren/.omp/wt/dag-0.29-5e824a3-run/worktrees/O290 && nix develop -c lake build perfBench perfWorkloads
'
```

## Commands

The complete paired measurement series ran in one shell under the host lock and
wrote the raw record directly:

```bash
flock /tmp/maren-heavy-build.lock bash -c '
base=$(cat /tmp/o290-base-path) # /tmp/o290-base-l9wL3m
wt=/home/maren/.omp/wt/dag-0.29-5e824a3-run/worktrees/O290
cd "$wt"
base_sha=260dfda1988fcfa342b0ff178bab494389675663
head_sha=d86e73c83fd9153522dad633547e1491fe1edb1c
out=bench/results/owner-origin-paired-d86e73c.txt
: > "$out"
# five header comment lines written to $out
bash bench/results/owner-origin-paired-harness.sh perfbench wake-owner-lane cps 1 1000 1 4 \
  "$base/.lake/build/bin/perfBench" "$base_sha" .lake/build/bin/perfBench "$head_sha" 120 1 >> "$out"
bash bench/results/owner-origin-paired-harness.sh perfbench wake-owner-lane cps 8 1000 1 4 \
  "$base/.lake/build/bin/perfBench" "$base_sha" .lake/build/bin/perfBench "$head_sha" 120 1 >> "$out"
bash bench/results/owner-origin-paired-harness.sh workload pinned-serve cps 1 1000 1 4 \
  "$base/.lake/build/bin/perfWorkloads" "$base_sha" .lake/build/bin/perfWorkloads "$head_sha" 120 1 >> "$out"
bash bench/results/owner-origin-paired-harness.sh workload pinned-serve cps 8 1000 1 4 \
  "$base/.lake/build/bin/perfWorkloads" "$base_sha" .lake/build/bin/perfWorkloads "$head_sha" 120 1 >> "$out"
'
```

Each harness invocation is one `pairseries_start`/`pairseries_done` pair in the raw
record (exit 0 for all four). The harness resolves the arm binary paths and runs
each arm directly with its own `.lake/build/lib` prepended to `LD_LIBRARY_PATH` and
under `timeout 120s`:

```text
<arm>/perfBench --scenario wake-owner-lane --mode cps --carriers <1|8> --waiters 1 \
  --stage full --iterations 1000 --repeat 1 --commit <arm sha>
<arm>/perfWorkloads --scenario pinned-serve --mode cps --serve-workers <1|8> \
  --serve-connections 2 --serve-refused 1 --iterations 1000 --repeat 1 --commit <arm sha>
```

Every one of the 32 invocations' exact command line, including its resolved
binary path, commit, `LD_LIBRARY_PATH` and timeout, is recorded on the `pairrun|`
line immediately before its raw `bench|...` line in the raw file. The committed
`bench|...` record carries `commit`, `pinning`, `kernel`, `cpuPlatform`,
`loadBefore`, `loadAfter` and any scenario-specific optional fields.

## Paired design

For each `(scenario, level)` pair, the harness executes exactly 4 alternating
cycles with one invocation per arm per cycle: cycles 1 and 3 in order
`base-head`, cycles 2 and 4 in order `head-base`. Four pairs
(`wake-owner-lane` at n=1 and n=8; `pinned-serve` at n=1 and n=8) give 32
driver invocations in the same measurement window. Each invocation is bounded by
a 120-second watchdog; the retry budget is 1 per arm slot. Every attempt,
including a failed or timed-out attempt, would be printed as `pairfail|` and every
retry as `pairretry|`. None occurred: `pairfail|` count 0, `pairretry|` count 0,
all 32 invocations exited 0 and produced one commit-matching `bench|...` record.

## Load ranges

`/proc/loadavg` 1/5/15-minute values recorded by the harness around each
invocation and by each `bench|...` record (`loadBefore`/`loadAfter`):

- 1-minute: `3.49–3.53`
- 5-minute: `4.52–4.55`
- 15-minute: `4.96–4.97`

The host `guanyin` was shared with other jobs active throughout; no CPU pinning
was applied.

## Observed results

Paired cycle `nsPerOp` values from the `paircycle|` lines (raw `bench|...`
records are in `bench/results/owner-origin-paired-d86e73c.txt`):

| scenario | n | arm | cycle 1 | cycle 2 | cycle 3 | cycle 4 | range (ns/op) |
| --- | ---: | --- | ---: | ---: | ---: | ---: | --- |
| `wake-owner-lane` | 1 | base `260dfda` | 21,064 | 39,980 | 40,597 | 26,941 | 21,064–40,597 |
| `wake-owner-lane` | 1 | head `d86e73c` | 29,873 | 36,483 | 22,015 | 22,502 | 22,015–36,483 |
| `wake-owner-lane` | 8 | base `260dfda` | 46,942 | 56,833 | 37,706 | 64,071 | 37,706–64,071 |
| `wake-owner-lane` | 8 | head `d86e73c` | 42,698 | 44,503 | 43,217 | 57,166 | 42,698–57,166 |
| `pinned-serve` | 1 | base `260dfda` | 47,205 | 45,215 | 48,219 | 45,143 | 45,143–48,219 |
| `pinned-serve` | 1 | head `d86e73c` | 39,813 | 39,784 | 43,017 | 45,014 | 39,784–45,014 |
| `pinned-serve` | 8 | base `260dfda` | 86,090 | 86,909 | 91,631 | 105,463 | 86,090–105,463 |
| `pinned-serve` | 8 | head `d86e73c` | 42,218 | 42,434 | 42,128 | 44,833 | 42,128–44,833 |

All four rows carry the same-session load range above; the head/base direction
per cycle is: `wake-owner-lane` n=1 head lower in cycles 3 and 4, higher in
cycles 1 and 2, ranges overlap; `wake-owner-lane` n=8 head lower in cycles 1, 2
and 4, higher in cycle 3, ranges overlap; `pinned-serve` n=1 head lower in all
four cycles, ranges nearly touch; `pinned-serve` n=8 head lower in all four
cycles, ranges do not overlap.

## Decision

**Keep** the owner-origin settlement, owner-lane fast-path, targeted-wake and TLS
provenance change for the `pinned-serve` rows: the head `nsPerOp` values are lower
in all four paired cycles at both n=1 and n=8, with the clearest separation at
n=8 (`base` 86,090–105,463 vs `head` 42,128–44,833 ns/op). The
`wake-owner-lane` rows are **inconclusive** on this shared host: the paired
directions disagree across cycles and the ranges overlap at both n=1 and n=8.
No timing threshold, no throughput ratio and no cross-run comparison is asserted
or claimed.

## Limits and residual findings

- Same-session paired evidence only: the 32 invocations ran consecutively in one
  measurement window under one host lock; no cross-run or cross-campaign ratio is
  computed. Results belong to the recorded commits, binaries, kernel, CPU platform,
  load and pinning.
- Shared-host noise: host `guanyin` was shared with other jobs active, no CPU
  pinning was applied, and the scenarios are end-to-end (`wake-owner-lane` is a
  Channel owner-lane wake path and `pinned-serve` is loopback serving with two
  connections and one refused probe). They do not isolate per-instruction
  attribution of TLS lane provenance versus owner settlement commits versus
  targeted lane wakes.
- Pre-existing intermittent ~100 ms poll-timeout outliers can appear in paired
  scenarios on this host (see `docs/PERFORMANCE.md` §19.5); a single short cycle
  can therefore contain an outlier and only four cycles per pair were measured.
- `pinned-serve` has a known intermittent setup failure
  (`Io.Listener.abortAccept: the listener's accept side was not stopped (native
  status 0)`, exit 2) recorded in `bench/results/campaign-88d4b13.md`. It did not
  occur in this campaign; a bounded retry budget of 1 was configured and no failed
  invocation or retry needs to be reported.
- No throughput or speedup claim, and no timing threshold, is made. The paired
  `nsPerOp` values are observations from the raw records, not a pass/fail bound.

## File index

| file | producer | contents |
| --- | --- | --- |
| `bench/results/owner-origin-paired-harness.sh` | parameterized paired harness | alternates base/head arms per cycle, records load, exact command, commit and raw record line, emits `paircycle` nsPerOp lines, bounded timeout and recorded retry handling |
| `bench/results/owner-origin-paired-d86e73c.txt` | harness series (4 pairs) | 32 `bench` records and 32 `pairrun` lines: `wake-owner-lane` and `pinned-serve` at n=1 and n=8, 4 alternating cycles each, with 16 `paircycle`, 4 `pairdone`, 0 `pairfail`, 0 `pairretry`, host/load headers and series timing lines |
| `bench/results/campaign-owner-origin-d86e73c.md` | campaign sidecar | this provenance, build state, exact commands, load ranges, observed paired results, decision and limits |

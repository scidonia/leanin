# P280 campaign sidecar — clean-build measurements on `f6d09da` and `de2c552`

Campaign metadata sidecar for the P280 shared-executor inject-cell hot/cold split. It
records the measured base and head identity, host shape, load ranges, measured
toolchain, clean-build provenance, replay setup and exact commands, file index,
observed results, decision, next-bottleneck note and limits for the callgrind, perf,
CPU-time and paired echo records in this directory. All reported rows come from fresh
clean builds with no warmed `.lake`: the retained clean base archive of `f6d09da` and
the clean head archive of `de2c552`. Every build, measurement and focused check command
ran serially in its own
`systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0 -- <command>` scope; no
two build or measurement processes ran concurrently, and no cloud worker was created,
reused or deleted. The clean-tree verification receipt at
`bench/results/p280-clean-verify.txt` exists and records the clean-snapshot verification
on the final reviewed bytes (48 serial selector/verification steps, all exit 0); it is a
separate verification receipt, not part of this measurement capture.

## Provenance

- **Measured base commit:** `f6d09dae536d347972850f9231f586212bb702a4` (`f6d09da`),
  clean archive in external scratch with no `.git` and no `.lake` before build.
- **Measured head commit:** `de2c552881bf11df27de983cfa6626356fb74a2c` (`de2c552`,
  `perf: split shared executor inject cell into hot and cold state`), clean archive in
  external scratch with no `.git` and no `.lake` before build. Source hashes match the
  committed blobs at `de2c552` and the base tree `f6d09da`.
- **Change identity:** `LeanIn/Sched/Executor.lean` splits the shared inject cell's
  private state into a compact hot state (`InjectHot`: `items`, `parked`, `stopping`,
  `served`, `wakes`) and a cold control/diagnostic state (`InjectCold`: `total`,
  `finished`, `pinnedBroadcasts`, `stopHooks`, `stopHookNext`, `pollItems`,
  `pollSessions`, `pollNext`, `pollClosed`) held as two `IO.Ref`s behind one existing
  `Std.BaseMutex` in a private `InjectCell`, with private helpers mirroring
  `Std.Mutex.atomically` / `atomicallyOnce`. The public `InjectState` structure stays
  declared unchanged; every public declaration and signature is unchanged, every
  existing transaction stays under the same one lock, and mirror stores, wake calls and
  pinned-cell calls keep their positions. No C export, Lean extern, primitive, model
  declaration, proof or public API changed.
- **Measured source SHA-256:**
  - `LeanIn/Runtime/Basic.lean`
    `3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede` (same base
    and head)
  - `LeanIn/Runtime/Io.lean`
    `805baafa93fb66cf8334aca69ffb90f4f61219bd27dc406725d0d1f8aeaf6c1e` (same base
    and head)
  - `LeanIn/Sched/Executor.lean` base
    `be4a92f3e6b07254d79567a212fdbe3d09532256150eec2ab51f0e7aaacdf5c7`, head
    `5e1ffca5b03088e672adf0a8bafa56ff8b94622e849858a999acd2d28fde253f`
  - `LeanIn/Test/Control.lean` base
    `f79fe8c2bd6cdf696932c41d91cc2f5476f3620bb5b75c34f7a8a61f7d5964fb`, head
    `90a34a468dcc96986b0f956c53817c1768a165347694856e29d9f824b416dcb8` (test-only;
    does not affect `defuncEcho`)
  - `LeanIn/Exe/Controls.lean` base
    `b34cf6caef6db5c2b4a949cfb0d372368b5fdbc524612a3fbcbea7cce22af547`, head
    `b7a3c3c7c5140deb26353fa19fa4255c315630bdc3a9049155f8cca22ba69825` (documentation-only
    comment; does not affect `defuncEcho`)
  - `bench/echo-client.rs`
    `35d2ccab3641976d118a780a939d8c93cc6ecf54a0da0321e235f1e957e2d118` (same base
    and head)
- **Binary identities:**
  - Base binary `defuncEcho`:
    `329a860d461845467e4d74c0f6706ae4f2fbe9bd13ac96c33850243c2d0551e4` (clean base
    build)
  - Head binary `defuncEcho`:
    `3edfce3b73989caf0d1c3f5187a1039370d35aa29a4ca356be5b6c5bd7735898` (clean head
    build)
  - Base `controls`: `0fad2c3df4fb73a09f4ce401280e9d6f5db7504772a4dde081db930a491f448e`;
    head `controls`:
    `40bed426e3df6c7ee425c927c127e2b3407540ebede862716cca97fbe0ff87c2`
  - Compiled echo client:
    `f3acef582dedf49b1c1903e9a59cf8d85e4929967c39102a5ff9b08c33a3dd62` (built from
    base `bench/echo-client.rs` with the pinned `rustc`; RUNPATH carries nix-store
    libraries only)
- **External scratch (not committed):**

```text
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/base-f6d09da
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/head-de2c552
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/echo-client
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/cg
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/perf
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/cpu
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/echo
```

## Host shape and toolchain

- **Host:** shared host `guanyin`; kernel `6.18.68`; NixOS 27.05 (Axolotl);
  AMD Ryzen 9 7950X3D 16-Core Processor; 32 online logical CPUs; MemTotal
  `130,977,068 kB` (`124.9 GiB`); loopback `127.0.0.1`; no CPU pinning; no cloud
  worker created, reused or deleted; no separate host.
- **Measured toolchain:**
  - `rustc`: `/nix/store/y5xlpz5g3vvg6xm0brsp7s0h7hjld4zp-rust-default-1.103.0-nightly-2026-12-19/bin/rustc`
    — `rustc 1.103.0-nightly (f80689d74 2026-12-18)`.
  - `perf`: `/nix/store/vc6vmrbd28j9hwq4gqr6f9dbz9nyv0w5-perf-linux-7.3.9/bin/perf`
    — `perf version 7.3.9`; `perf_event_paranoid=2`.
  - `valgrind`:
    `/nix/store/px7wv2vfgzjagdqx2709qx5v9167gyj1-valgrind-3.27.1/bin/valgrind`
    — `valgrind-3.27.1`; `callgrind_annotate` at the same store directory —
    `callgrind_annotate-3.27.1`.
  - Lean: `Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit
    eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)`; `Lake version
    5.0.0-src+eb6cafb (Lean version 4.35.0)`; `lake` and `callgrind_annotate` ran
    through `nix develop`.
  - `nix (Nix) 2.35.6`; `Python 3.13.18`.
  - No Node or Tokio same-session echo sweep was run for P280; the compiled Rust echo
    client is the only peer/client used here.

Observed read-only preflight against the retained scratch artifacts (not a full
replay):

```text
host=guanyin kernel=6.18.68
PRETTY_NAME="NixOS 27.05 (Axolotl)"
model name	: AMD Ryzen 9 7950X3D 16-Core Processor
cpus=32
MemTotal:       130977068 kB
rustc 1.103.0-nightly (f80689d74 2026-12-18)
perf version 7.3.9
perf_event_paranoid=2
nix (Nix) 2.35.6
Python 3.13.18
329a860d461845467e4d74c0f6706ae4f2fbe9bd13ac96c33850243c2d0551e4  base defuncEcho
3edfce3b73989caf0d1c3f5187a1039370d35aa29a4ca356be5b6c5bd7735898  head defuncEcho
f3acef582dedf49b1c1903e9a59cf8d85e4929967c39102a5ff9b08c33a3dd62  echo-client
be4a92f3e6b07254d79567a212fdbe3d09532256150eec2ab51f0e7aaacdf5c7  base Executor.lean
5e1ffca5b03088e672adf0a8bafa56ff8b94622e849858a999acd2d28fde253f  head Executor.lean
[dev shell]
leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
/nix/store/xcjsvv8l1rhid9axzlxlc786bzja7phl-lake/bin/lake
/nix/store/px7wv2vfgzjagdqx2709qx5v9167gyj1-valgrind-3.27.1/bin/valgrind
valgrind-3.27.1
/nix/store/px7wv2vfgzjagdqx2709qx5v9167gyj1-valgrind-3.27.1/bin/callgrind_annotate
callgrind_annotate-3.27.1
Lake version 5.0.0-src+eb6cafb (Lean version 4.35.0)
```

## Build state

- **Base clean build:** fresh `git archive` of `f6d09da` with no `.git` and no `.lake`
  before build; `nix develop -c lake build defuncEcho controls` exit 0, `Build
  completed successfully (149 jobs)` (`base-build.log`, closed 2026-12-20T01:00:22Z);
  base binary SHA-256
  `329a860d461845467e4d74c0f6706ae4f2fbe9bd13ac96c33850243c2d0551e4`.
- **Head clean build:** fresh `git archive` of `de2c552` with no `.git` and no `.lake`
  before build; `nix develop -c lake build defuncEcho controls` exit 0, `Build
  completed successfully (149 jobs)` (`head-build-clean.log`, closed
  2026-12-20T01:14:49Z); head binary SHA-256
  `3edfce3b73989caf0d1c3f5187a1039370d35aa29a4ca356be5b6c5bd7735898`.
- **Client build:** compiled from the clean base archive with
  `env -u NIX_LDFLAGS -u NIX_CFLAGS_COMPILE "$RUSTC" -O bench/echo-client.rs -o
  <scratch>/echo-client` (closed 2026-12-20T01:14:53Z); SHA-256
  `f3acef582dedf49b1c1903e9a59cf8d85e4929967c39102a5ff9b08c33a3dd62`.
- **Source identity check:** measured base and head source hashes match the committed
  blobs at `f6d09da` and `de2c552`; no warmed `.lake` was used or cited for any
  reported row. The final clean-tree verification receipt is
  `bench/results/p280-clean-verify.txt`.

## Measurement windows

All windows are UTC on 2026-12-20.

- Clean builds closed 01:00:22Z (base) and 01:14:49Z (head); client built 01:14:53Z.
- Callgrind: base main 01:15:05Z–01:15:30Z; base repeat 01:15:32Z–01:15:57Z; head main
  01:15:58Z–01:16:21Z; head repeat 01:16:22Z–01:16:44Z.
- Perf cpu-clock: base 01:17:09Z–01:17:49Z; head 01:17:51Z–01:18:23Z.
- CPU-time probe: 01:18:29Z–01:18:44Z.
- Paired interleaved echo: 01:18:48Z–01:20:04Z (w1 01:18:48Z–01:19:00Z; w2
  01:19:00Z–01:19:21Z; w4 01:19:21Z–01:19:41Z; w8 01:19:41Z–01:20:04Z).
- No Node/Tokio same-session echo sweep was run.

## Load ranges

All values are 1/5/15-minute `/proc/loadavg` snapshots from the raw records; the shared
host ran other jobs throughout.

- **Callgrind base main:** `10.07-12.08 / 12.11-12.45 / 13.28-13.37`.
- **Callgrind base repeat:** `11.83-17.37 / 12.38-13.57 / 13.34-13.72`.
- **Callgrind head main:** `16.15-17.37 / 13.55-13.65 / 13.71-13.74`.
- **Callgrind head repeat:** `15.30-16.46 / 13.54-13.70 / 13.70-13.75`.
- **Perf cpu-clock base:** `15.11-22.14 / 13.76-15.61 / 13.77-14.39`.
- **Perf cpu-clock head:** `18.44-22.13 / 15.44-15.72 / 14.38-14.43`.
- **CPU-time probe base:** `16.06-16.68 / 15.06-15.16 / 14.27-14.30`.
- **CPU-time probe head:** `14.98-16.06 / 14.86-15.06 / 14.21-14.27`.
- **Paired echo arms:** `13.18-16.81 / 14.47-15.29 / 14.10-14.39`.

## Setup — replay recipe and preflight

The measured toolchain is recorded above. The replay setup below materializes fresh
clean scratch inputs for the replay commands: fresh `git archive` extractions of base
`f6d09da` and head `de2c552`, fresh clean builds in each archived tree, the compiled
client, and a read-only preflight that checks tool versions, dev-shell Valgrind/annotate
availability, output directories and the recorded binary/client hashes with
`sha256sum -c`. It uses fresh overridable destinations `out_base` and `out_head`
(default `/tmp/p280-replay-base` and `/tmp/p280-replay-head`) and refuses occupied
destinations rather than deleting anything. No Node/Tokio peer is built because no
Node/Tokio sweep was run for P280. The replay blocks below use the committed harnesses
`bench/results/c275-profile-harness-3bd6967.sh`, `bench/results/c275-cpu-probe.py`,
`bench/results/c275-buckets.py` and `bench/results/lock-hotpath-harness-14a0ea4.sh`.
The actual measured runs used the retained scratch roots above and the ports, labels and
arguments recorded in each raw record; the observed read-only preflight output in the
previous section was collected against those retained artifacts. A full replay has not
been re-executed for this record and requires empty scratch destinations.

```bash
set -euo pipefail
# 1. Measured tool paths and fresh clean scratch destinations (occupied paths refused).
out_base="${out_base:-/tmp/p280-replay-base}"
out_head="${out_head:-/tmp/p280-replay-head}"
export out_base out_head
for d in "$out_base" "$out_head"; do
  mkdir "$d" 2>/dev/null || { echo "scratch root exists or cannot be created: $d; choose fresh out_base/out_head" >&2; exit 1; }
done
BASE_SRC="$out_base/base-src"
HEAD_SRC="$out_head/head-src"
CLIENT="$out_base/echo-client"
RUSTC=/nix/store/y5xlpz5g3vvg6xm0brsp7s0h7hjld4zp-rust-default-1.103.0-nightly-2026-12-19/bin/rustc
PERF_BIN=/nix/store/vc6vmrbd28j9hwq4gqr6f9dbz9nyv0w5-perf-linux-7.3.9/bin/perf
for tool in "$RUSTC" "$PERF_BIN"; do test -x "$tool" || exit 1; done
mkdir -p "$BASE_SRC" "$HEAD_SRC" "$out_base/base/cg" "$out_base/base/perf" "$out_head/cg" "$out_head/perf" "$out_head/echo" || exit 1

# 2. Base inputs: fresh archive at f6d09da with no .git or .lake before build.
REPO="$PWD"   # run from the reviewed worktree root
git archive f6d09dae536d347972850f9231f586212bb702a4 | tar -x -C "$BASE_SRC" || exit 1
test ! -e "$BASE_SRC/.lake" || exit 1
test ! -e "$BASE_SRC/.git" || exit 1
( cd "$BASE_SRC" && nix develop -c lake build defuncEcho controls ) > "$out_base/base/build.log" 2>&1 || exit 1
cp "$BASE_SRC/.lake/build/bin/defuncEcho" "$out_base/defuncEcho-base" || exit 1

# 3. Head inputs: fresh archive at de2c552 with no .git or .lake before build.
git archive de2c552881bf11df27de983cfa6626356fb74a2c | tar -x -C "$HEAD_SRC" || exit 1
test ! -e "$HEAD_SRC/.lake" || exit 1
test ! -e "$HEAD_SRC/.git" || exit 1
( cd "$HEAD_SRC" && nix develop -c lake build defuncEcho controls ) > "$out_head/build.log" 2>&1 || exit 1
cp "$HEAD_SRC/.lake/build/bin/defuncEcho" "$out_head/defuncEcho-head" || exit 1

# 4. Compiled client from the clean base source with the pinned rustc (RUNPATH only nix-store libraries).
( cd "$BASE_SRC" && env -u NIX_LDFLAGS -u NIX_CFLAGS_COMPILE "$RUSTC" -O bench/echo-client.rs -o "$CLIENT" ) || exit 1
test -x "$CLIENT" || exit 1

# 5. Preflight: output directories, tools, dev-shell Valgrind/annotate, and recorded hashes.
for d in "$out_base/base/cg" "$out_base/base/perf" "$out_head/cg" "$out_head/perf" "$out_head/echo"; do test -d "$d" || exit 1; done
for tool in "$RUSTC" "$PERF_BIN" nix python3 bash git tar sha256sum sed cp mkdir; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 1; }
done
"$RUSTC" --version || exit 1
"$PERF_BIN" --version || exit 1
nix --version || exit 1
python3 --version || exit 1
nix develop -c sh -c 'command -v lake' || exit 1
nix develop -c bash -c '
  set -e
  command -v valgrind >/dev/null || { echo "missing valgrind in nix develop" >&2; exit 1; }
  command -v callgrind_annotate >/dev/null || { echo "missing callgrind_annotate in nix develop" >&2; exit 1; }
  command -v valgrind; valgrind --version
  command -v callgrind_annotate; callgrind_annotate --version | head -n 1
  test "$(valgrind --version)" = "valgrind-3.27.1" || { echo "unexpected valgrind version" >&2; exit 1; }
' || exit 1
test -x "$out_base/defuncEcho-base" || exit 1
test -x "$out_head/defuncEcho-head" || exit 1
printf '%s  %s\n' \
  329a860d461845467e4d74c0f6706ae4f2fbe9bd13ac96c33850243c2d0551e4 "$out_base/defuncEcho-base" \
  3edfce3b73989caf0d1c3f5187a1039370d35aa29a4ca356be5b6c5bd7735898 "$out_head/defuncEcho-head" \
  f3acef582dedf49b1c1903e9a59cf8d85e4929967c39102a5ff9b08c33a3dd62 "$CLIENT" \
  | sha256sum -c - || exit 1
printf '%s  %s\n' \
  be4a92f3e6b07254d79567a212fdbe3d09532256150eec2ab51f0e7aaacdf5c7 "$BASE_SRC/LeanIn/Sched/Executor.lean" \
  5e1ffca5b03088e672adf0a8bafa56ff8b94622e849858a999acd2d28fde253f "$HEAD_SRC/LeanIn/Sched/Executor.lean" \
  | sha256sum -c - || exit 1
```

## Exact commands

Run the setup block and the commands below in the same Bash session so `out_base`,
`out_head`, `BASE_SRC`, `HEAD_SRC`, `CLIENT`, `RUSTC` and `PERF_BIN` carry over. The
callgrind and perf commands use the committed harness path from the reviewed worktree
root (`REPO`); the measured callgrind runs used the same harness path from the head
clean archive with the same labels, ports and arguments. All ports are local loopback
ports on `127.0.0.1`.

```bash
# Callgrind: base main+repeat and head main+repeat, w1/w2/w4/w8 (2048 requests per label).
for spec in \
  'base-cg-async-w1 29101 1 base' 'base-cg-async-w2 29102 2 base' \
  'base-cg-async-w4 29103 4 base' 'base-cg-async-w8 29104 8 base' \
  'base-rep-cg-async-w1 29105 1 base' 'base-rep-cg-async-w2 29106 2 base' \
  'base-rep-cg-async-w4 29107 4 base' 'base-rep-cg-async-w8 29108 8 base' \
  'head-cg-async-w1 29109 1 head' 'head-cg-async-w2 29110 2 head' \
  'head-cg-async-w4 29111 4 head' 'head-cg-async-w8 29112 8 head' \
  'head-rep-cg-async-w1 29113 1 head' 'head-rep-cg-async-w2 29114 2 head' \
  'head-rep-cg-async-w4 29115 4 head' 'head-rep-cg-async-w8 29116 8 head'; do
  set -- $spec; label=$1; port=$2; w=$3; side=$4
  if [ "$side" = base ]; then bin="$out_base/defuncEcho-base"; outdir="$out_base/base/cg"; else bin="$out_head/defuncEcho-head"; outdir="$out_head/cg"; fi
  ( cd "$REPO" && nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg "$label" "$port" 64 32 "$w" async "$bin" "$CLIENT" "$outdir" ) || exit 1
done

# Per-label callgrind annotations and bucket extracts.
for outdir in "$out_base/base/cg" "$out_head/cg"; do
  for dump in "$outdir"/*.cg.1; do
    label="$(basename "$dump" .cg.1)"
    ( cd "$REPO" && nix develop -c callgrind_annotate --inclusive=no --auto=no --threshold=100 "$dump" > "$outdir/$label.self.txt" ) || exit 1
    ( cd "$REPO" && nix develop -c callgrind_annotate --inclusive=yes --tree=both --auto=no --threshold=100 "$dump" > "$outdir/$label.tree.txt" ) || exit 1
    ( cd "$REPO" && python3 bench/results/c275-buckets.py cg "$outdir/$label.self.txt" "$outdir/$label.tree.txt" > "$outdir/$label.buckets.txt" ) || exit 1
  done
done

# Perf cpu-clock: base and head, w1/w2/w4/w8 (64 x 8000 x 1024 = 512000 requests per label).
for spec in \
  'base-perf-async-w1 29201 1 base' 'base-perf-async-w2 29202 2 base' \
  'base-perf-async-w4 29203 4 base' 'base-perf-async-w8 29204 8 base' \
  'head-perf-async-w1 29205 1 head' 'head-perf-async-w2 29206 2 head' \
  'head-perf-async-w4 29207 4 head' 'head-perf-async-w8 29208 8 head'; do
  set -- $spec; label=$1; port=$2; w=$3; side=$4
  if [ "$side" = base ]; then bin="$out_base/defuncEcho-base"; outdir="$out_base/base/perf"; else bin="$out_head/defuncEcho-head"; outdir="$out_head/perf"; fi
  ( cd "$REPO" && nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf "$label" "$port" 64 8000 "$w" async "$bin" "$CLIENT" "$PERF_BIN" "$outdir" ) || exit 1
done
for report in "$out_base/base/perf"/*.report.txt "$out_head/perf"/*.report.txt; do
  ( cd "$REPO" && python3 bench/results/c275-buckets.py perf "$report" > "${report%.report.txt}.buckets.txt" ) || exit 1
done

# CPU-time probe: 64 x 2000 x 1024 = 128000 requests per row.
for spec in \
  'base-cpu-async-w1 29301 1 base' 'base-cpu-async-w2 29302 2 base' \
  'base-cpu-async-w4 29303 4 base' 'base-cpu-async-w8 29304 8 base' \
  'head-cpu-async-w1 29305 1 head' 'head-cpu-async-w2 29306 2 head' \
  'head-cpu-async-w4 29307 4 head' 'head-cpu-async-w8 29308 8 head'; do
  set -- $spec; label=$1; port=$2; w=$3; side=$4
  if [ "$side" = base ]; then bin="$out_base/defuncEcho-base"; else bin="$out_head/defuncEcho-head"; fi
  ( cd "$REPO" && python3 bench/results/c275-cpu-probe.py "$label" "$port" 64 2000 1024 "$w" async "$bin" "$CLIENT" ) || exit 1
done

# Paired interleaved echo: 5 cycles per worker, 64 x 2000 x 1024 = 128000 requests per arm.
for spec in '1 29500' '2 29520' '4 29540' '8 29560'; do
  set -- $spec; w=$1; port0=$2
  ( cd "$REPO" && bash bench/results/lock-hotpath-harness-14a0ea4.sh paired "$w" 64 2000 5 "$port0" "$out_base/defuncEcho-base" "$out_head/defuncEcho-head" "$CLIENT" > "$out_head/echo/paired-w${w}.txt" 2> "$out_head/echo/paired-w${w}.err" ) || exit 1
done
```

## Coverage and file index

- `bench/results/callgrind-p280-f6d09da.txt` — metadata, exact harness invocations,
  annotations, bucket rules, all 16 run records (base/head main+repeat for w1/w2/w4/w8),
  totals with Ir/request, before/after deltas, per-label key symbol attribution,
  base-vs-head w8 main/repeat attribution tables, caller arcs, complete per-label
  bucket extracts (`TOTAL_IR`, `UNACCOUNTED_IR=0`, `COMPLETENESS=ok`, `BUCKET`,
  `TOP_SELF`, `TOP_BY_BUCKET`, `CALLERS`).
- `bench/results/profile-p280-base-async-w{1,2,4,8}.txt` — base perf metadata, record,
  client record, bucket-share lines, top bucket rows and full `perf report` symbol table
  (clean base rows).
- `bench/results/profile-p280-head-async-w{1,2,4,8}.txt` — head perf metadata, record,
  client record, bucket-share lines, top bucket rows and full `perf report` symbol table
  (clean head rows).
- `bench/results/cpu-p280-f6d09da.txt` — CPU-time probe metadata, exact commands, raw
  base/head `CPU|` rows and derived server µs/request rows.
- `bench/results/echo-p280-paired.txt` — paired echo metadata, per-worker cycle lists,
  medians, ranges, base/head RPS medians/ranges and raw `pairrun|`/`pair|`/`paircycle|`
  streams for w1/w2/w4/w8.
- `bench/results/campaign-p280-f6d09da.md` — this sidecar.
- `bench/results/p280-formal-impact.md` — formal-impact disposition rows for
  `LeanIn/Sched/Executor.lean` on its three mapped surfaces and explicit unmapped-path
  prose.
- `bench/results/p280-clean-verify.txt` — final clean-tree verification receipt,
  produced by the clean-tree verification pass on the final reviewed bytes; not part of
  this measurement capture.
- `docs/PERFORMANCE.md` — the P280 section (after E276 and before A255).
- Reused committed harnesses (not new): `bench/results/c275-profile-harness-3bd6967.sh`,
  `bench/results/c275-cpu-probe.py`, `bench/results/c275-buckets.py`,
  `bench/results/lock-hotpath-harness-14a0ea4.sh`.
- Raw callgrind dumps/annotations, perf `.data` files, server logs, CPU and echo raw
  capture files, build logs and clean archive roots stay in external scratch outside the
  repository and are not committed.

## Observed results

### Callgrind (2048 requests per label; deterministic server-phase instruction counts)

| Worker | Base main Ir | Base main Ir/req | Base repeat Ir | Base repeat Ir/req | Head main Ir | Head main Ir/req | Head repeat Ir | Head repeat Ir/req | Main % | Repeat % |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| w1 | 21,916,799 | 10,701.6 | 21,911,245 | 10,698.9 | 21,901,159 | 10,693.9 | 21,906,280 | 10,696.4 | -0.07% | -0.02% |
| w2 | 52,839,166 | 25,800.4 | 52,847,472 | 25,804.4 | 52,012,013 | 25,396.5 | 52,180,628 | 25,478.8 | -1.57% | -1.26% |
| w4 | 53,274,403 | 26,012.9 | 55,045,284 | 26,877.6 | 52,507,892 | 25,638.6 | 52,541,253 | 25,654.9 | -1.44% | -4.55% |
| w8 | 54,274,592 | 26,501.3 | 54,294,972 | 26,511.2 | 53,347,574 | 26,048.6 | 53,767,747 | 26,253.8 | -1.71% | -0.97% |

% = `(head - base) / base × 100` on main Ir / repeat Ir. Every label reports
`UNACCOUNTED_IR=0` and `COMPLETENESS=ok`.

Base w8 bucket shares: heap/refcount/GC 44.64% (24,227,672 self Ir), locks/syscalls
9.70% (5,264,244), scheduler/executor 12.64% (6,861,389), loop/libuv/FFI 19.80%
(10,746,442), other 13.22% (7,174,845). Head w8 bucket shares: heap/refcount/GC 42.95%
(22,913,905), locks/syscalls 8.77% (4,679,531), scheduler/executor 12.45% (6,643,493),
loop/libuv/FFI 20.18% (10,766,799), other 15.64% (8,343,846). The heap/refcount/GC,
locks/syscalls and scheduler/executor absolute self Ir all fall; the `other` bucket rises
because the private lock wrapper's `lean_apply_1`/`lean::fix_args` call overhead is
classified there; net total Ir is lower.

Key w8 attribution (main; repeat in parentheses where useful): `tryPushInjectRaw` redArg
inclusive 7,952,457 -> 7,536,007; its lambda self 788,992 -> 531,586; `popInject` redArg
inclusive 7,917,604 -> 7,524,923; its lambda self 888,792 -> 660,550; `lean_mark_mt`
self 5,323,984 -> 4,123,259; `lean_dec_ref_cold` self 5,752,480 -> 5,256,621;
`lean_st_ref_swap` inclusive 5,521,798 -> 4,320,998; `lean_st_ref_get` self 462,759 ->
461,475; `LaneProvenance.currentLane?` inclusive 2,350,915 -> 2,316,169; `ctx_acquire`
self 531,267 -> 534,108; `ctx_owner_check` 80,752 -> 84,296; `ctx_release` 255,833 ->
255,918; `np_uv_ctx_wheel_wake` self 647 -> 1,941; `Deque.push` 295,221 -> 294,914;
`Deque.pop` 522,050 -> 521,768; `stealInto` 271,380 -> 270,060. The head adds the named
private helpers `InjectCell.withLock` self 116,910 (inclusive 7,026,977, 4,337 calls),
`InjectCell.atomicallyOnceHot` self 2,379 (46 calls) and `InjectCell.atomicallyBoth`
self 150 (3 calls); the base's `Std_Mutex_atomically` `pushItems` (235,895 self) and
`OwnerToken_mint` (308,495 self) wrappers are replaced by the hot/cold cell helpers.
Full per-label attribution and complete bucket outputs are in
`bench/results/callgrind-p280-f6d09da.txt`.

### Perf cpu-clock shares (user-space self-time, 512000 requests per label)

| Worker | Side | Samples (server log exact; report print) | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 710 | 26.48% | 35.49% | 0.00% | 30.65% | 7.30% |
| w1 | head | 794 | 19.91% | 37.29% | 0.64% | 30.82% | 11.49% |
| w2 | base | 4519 (4K) | 39.89% | 24.28% | 9.77% | 15.72% | 10.21% |
| w2 | head | 4916 (4K) | 43.01% | 18.90% | 11.43% | 15.99% | 10.53% |
| w4 | base | 7028 (7K) | 37.07% | 25.00% | 10.92% | 16.96% | 9.95% |
| w4 | head | 6997 (6K) | 34.24% | 25.94% | 15.75% | 14.92% | 8.98% |
| w8 | base | 13839 (13K) | 32.83% | 28.52% | 14.44% | 16.32% | 7.96% |
| w8 | head | 11617 (11K) | 30.94% | 28.10% | 18.90% | 14.77% | 7.36% |

Top self-time symbols at w8 are `lean_dec_ref_cold` 6.66% base / 7.19% head,
`__GI___lll_lock_wake` 6.25% / 6.63%, `syscall` 4.60% / 4.61%, `lean_st_ref_get`
4.21% / 4.36%, `mi_free` 4.26% / 3.95%, `pthread_mutex_lock@@GLIBC_2.2.5` 2.23% /
3.60%, `carrierShift` repeat loop 2.91% / 3.49%, `popInject` redArg 2.29% / 3.44%,
`lean_alloc_small_object_core` 4.64% / 3.34% and `__GI___lll_lock_wait` 2.96% /
3.18%. Perf shares are self-time samples on the shared host, not paired ratios; full
symbol tables and bucket-share lines are in the eight `profile-p280-*` files.

### CPU-time probe (single-session, 128000 requests per row)

| Worker | Side | wall_s | server_cpu_s | server_us/req | client_cpu_s | rps |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 0.880 | 0.570 | 4.45 | 0.733 | 145569.1 |
| w1 | head | 0.822 | 0.540 | 4.22 | 0.694 | 155873.7 |
| w2 | base | 1.370 | 1.470 | 11.48 | 0.765 | 93478.9 |
| w2 | head | 1.309 | 1.320 | 10.31 | 0.795 | 97854.7 |
| w4 | base | 1.581 | 2.570 | 20.08 | 0.801 | 80986.7 |
| w4 | head | 1.463 | 2.390 | 18.67 | 0.775 | 87529.6 |
| w8 | base | 1.988 | 4.780 | 37.34 | 0.802 | 64429.7 |
| w8 | head | 2.246 | 5.160 | 40.31 | 0.925 | 57005.5 |

`server_us/req = server_cpu_s / 128000 × 10^6`; these are single-session rows, not
paired ratios and not a throughput or timing threshold.

### Paired interleaved echo (5 cycles per worker, 128000 requests per arm)

`headOverBase` is `×` and equals `headRps / baseRps` per paircycle; base and head RPS
medians/ranges are in requests/s from the five raw pair arms.

| Worker | headOverBase cycles | Median | Range | Base RPS median [range] | Head RPS median [range] |
| --- | --- | ---: | --- | --- | --- |
| w1 | 0.7027, 0.7750, 1.1750, 0.8355, 1.2681 | 0.8355 | 0.7027–1.2681 | 146,013.3 [121,011.6–157,396.3] | 123,316.5 [110,595.0–153,454.3] |
| w2 | 0.9958, 1.6826, 1.2789, 0.7886, 1.1947 | 1.1947 | 0.7886–1.6826 | 79,246.7 [43,862.9–86,257.9] | 73,804.0 [62,497.7–98,214.9] |
| w4 | 0.9661, 1.2433, 1.0620, 0.9642, 1.2701 | 1.0620 | 0.9642–1.2701 | 67,652.0 [59,938.1–76,304.4] | 73,575.4 [64,667.1–85,752.5] |
| w8 | 1.0908, 1.0201, 0.9260, 1.0484, 1.0271 | 1.0271 | 0.9260–1.0908 | 62,422.3 [52,425.9–69,732.7] | 64,113.1 [57,184.4–66,123.9] |

Every range crosses 1 on the shared host; no wall-clock throughput claim or threshold
is made from these paired rows. No Node/Tokio/ceiling same-session control sweep was run
for P280.

## Decision

**Keep.** The deterministic callgrind totals are lower at head `de2c552` than at base
`f6d09da` in every worker row: w1 main 21,916,799 -> 21,901,159 (-0.07%), repeat
21,911,245 -> 21,906,280 (-0.02%); w2 main 52,839,166 -> 52,012,013 (-1.57%),
repeat 52,847,472 -> 52,180,628 (-1.26%); w4 main 53,274,403 -> 52,507,892 (-1.44%),
repeat 55,045,284 -> 52,541,253 (-4.55%); w8 main 54,274,592 -> 53,347,574 (-1.71%),
repeat 54,294,972 -> 53,767,747 (-0.97%). The largest absolute reduction is w8 main
-927,018 Ir; the largest single attribution reductions are `lean_mark_mt` self
-1,200,725, `lean_dec_ref_cold` self -495,859, `tryPushInjectRaw` lambda self -257,406,
`popInject` lambda self -228,242, and `lean_st_ref_swap` inclusive -1,200,800, offset
by the new private `InjectCell` helper/wrapper cost (`withLock` self 116,910,
`tryPushInjectRaw.redArg` self +124,269, `lean_alloc_object` self +77,076) and the
`other` bucket's `lean_apply_1`/`lean::fix_args` call overhead. No throughput speedup,
wall-clock claim, or timing threshold is made; the paired echo medians and ranges are
reported as observed on the shared host (ranges all cross 1). The keep decision rests
solely on the deterministic multi-worker instruction reductions, which agree with the
hot/cold split removing cold `InjectState` fields from every push/pop marking and
swap transaction.

## Next-bottleneck decision note

At head `de2c552` w8 the remaining named costs are: residual `LaneProvenance.currentLane?`
inclusive 2,316,169 Ir (4.34% of 53,347,574; self 118,244, 4,223 calls) from the
per-push global `Std.Mutex (List LaneEntry)` lookup plus its own `Std_Mutex_atomically`
helper (194,258 self), residual shared-inject work (`tryPushInjectRaw` redArg inclusive
7,536,007; `popInject` redArg inclusive 7,524,923; lambdas self 531,586 and 660,550),
per-item refcount/marking/allocation (`lean_mark_mt` self 4,123,259 / 7.73%,
`lean_dec_ref_cold` self 5,256,621 / 9.85%, `mi_free` self 4,450,072 / 8.34%,
`lean_alloc_small_object_core` self 2,635,639 / 4.94%, `lean_alloc_object` self
606,411, `Deque.push` 294,914, `Deque.pop` 521,768, `stealInto` 270,060), and the
cross-carrier loop-context handoff residual (`ctx_acquire` self 534,108 / inclusive
588,270, 14,922 calls; `ctx_owner_check` 84,296 / 87,356; `ctx_release` 255,918 /
255,918; `np_uv_ctx_wheel_wake` 1,941 / 15,757; `CarrierLoop.driveOnce` self 108,227 /
inclusive 24,466,540; `carrierShift` self 842,604). Bucket shares at head w8 are
heap/refcount/GC 42.95%, locks/syscalls 8.77%, scheduler/executor 12.45%,
loop/libuv/FFI 20.18%, other 15.64%.

**Chosen next target:** the per-push `LaneProvenance.currentLane?` global mutex lookup
on the `Runtime.sharedPush` path (2,316,169 inclusive Ir / 4.34% at head w8, 4,223
calls) together with the residual shared-inject per-item refcount/marking and
allocation work (`lean_mark_mt`/`lean_dec_ref_cold`/`mi_free`/`Deque`/`Task`
allocation). The lane lookup is a bounded, named control-path cost that remains
disproportionate at w8; the residual per-item refcount/marking/allocation is the larger
pool and bounds the next slice after it. Cross-carrier `ctx_*` handoff is now a smaller
named residual after E276 (about 1.0M inclusive Ir total for the named `ctx_*` and
wheel-wake symbols at w8).

**Prior decisions retained:** C275's `#261` slice B targets per-awaited-raw-op
stop/cancel/IO.Ref churn; async stop/cancel symbols are each below 0.1% of total self
Ir (combined 0.13–0.32%) and the raw take/register chain stays at 4,160 calls each
across w1–w8, while cps-w1 has its main stop/cancel symbols at about 6.6% (removeStopHook
3.90%) and cps-w8 scheduler/executor is 17.14%, so slice B remains relevant to CPS/H2
served paths but does not explain the 64-connection multi-worker degradation. `#188`
remains the deeper design-first machine-entry executor substrate follow-up
(prerequisites #185/#186); revisit it if the bounded lane-lookup and per-item
refcount/marking slices leave the penalty or when trusted-base alignment becomes the
priority. No next-target code is changed in this record.

**Remeasurement trigger:** re-measure the P280 rows on a fresh clean base/head archive
pair whenever `LeanIn/Sched/Executor.lean` shared-cell fields or transactions, the
private `InjectCell` helpers, `Std.BaseMutex`/`IO.Ref` usage, Deque/inject mirror paths,
`LaneProvenance` or `Runtime.sharedPush`, `defuncEcho` async/echo paths, or the
committed harnesses change, and before adopting changes that rely on these rows. These
rows describe only measured base `f6d09da` and head `de2c552` bytes.

## Limits and residual findings

- **Shared host and loopback only.** All measurements ran on shared host `guanyin`
  with other jobs active (load ranges above overlap across arms) and no CPU pinning;
  all traffic was loopback `127.0.0.1`; no cloud worker or second host was used.
- **Callgrind.** 2,048 requests per label in the client phase, server process only,
  client work excluded. Multi-carrier callgrind scheduling is nondeterministic across
  carriers, so repeat totals and caller-arc counts vary a few percent (for example base
  w4 repeat 55,045,284 vs main 53,274,403; w8 base repeat 54,294,972 vs main
  54,274,592); instruction counts are not wall timing. Inclusive Ir spans overlap
  callees and are not additive. The bucket extractor merges callgrind `'2` suffix
  aliases in its TOP_SELF/TOP_BY_BUCKET/CALLERS rows (the w8 `lean_dec_ref_cold`
  bucket row 5,752,480 raw exact self plus 6,912 `lean_dec_ref_cold'2` = 5,759,392 at
  base); the per-symbol attribution reports the exact symbol separately.
- **Perf cpu-clock.** `perf_event_paranoid=2` restricted sampling to software
  `cpu-clock` at 999 Hz, user-space self-time symbols only, no callgraph and no kernel
  stacks. Sample counts are modest (710–13K printed), and shares are sampling-based
  self-time percentages, not paired ratios or thresholds.
- **CPU-time probe.** Single-session readings at 128,000 requests per row, not paired
  ratios; the head w8 server CPU row (40.31 µs/request) is above base (37.34) while
  total callgrind Ir is lower, illustrating shared-host/single-session noise; no
  threshold is asserted.
- **Paired echo.** Five paired cycles per worker, fresh server per arm, alternating
  order; ranges are reported because the shared host produces wide variance and every
  range crosses 1. No cross-run ratio, single-session throughput speedup or timing
  threshold is claimed. No Node/Tokio/ceiling same-session echo sweep was run for P280.
- **Residual findings.** The hot/cold split removes cold fields from the per-transaction
  hot marking/swap cost but still swaps a full `InjectHot` ref per transaction and still
  pays the private `withLock`/`atomicallyHot` call overhead; `other` share rises
  accordingly. The chosen next target is recorded above. `LeanIn/Test/Control.lean` is
  test-only and `LeanIn/Exe/Controls.lean` is documentation-only; neither affects the
  `defuncEcho` binary. The binary hashes above identify the measured executables.
  Focused check results for this record are recorded in `docs/PERFORMANCE.md` P280.5 and
  the clean-tree verification receipt `bench/results/p280-clean-verify.txt` (48 serial
  selector/verification steps, all exit 0, on the final reviewed bytes), a separate
  verification receipt, not part of this measurement capture.

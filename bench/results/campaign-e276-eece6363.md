# E276 campaign sidecar — clean-build measurements on `eece6363` + `wi/e276` worktree

Campaign metadata sidecar for the E276 shared-push wake elision with the teardown-depth
guard on multi-carrier workloads. It records the measured base and head identity, host
shape, load ranges, measured toolchain, replay setup and exact commands, clean-build
provenance, file index, observed results, decision and limits for the callgrind, perf,
CPU-time and paired/ceiling echo records in this directory. All reported rows come from
fresh clean builds with no warmed `.lake`: the retained clean base build and the final
clean head build after the teardown fix. The final clean-tree verification receipt is
`bench/results/e276-clean-verify.txt`.

## Provenance

- **Measured base commit:** `eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea`.
- **Measured head revision:** `eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea` plus uncommitted
  worktree changes on branch `wi/e276`: `LeanIn/Runtime/Basic.lean` (shared-push on-lane
  wake elision using `LaneProvenance.currentLane?` and `Sched.Executor.ownerInstanceId`,
  plus the private teardown-depth guard that forces `wakeOwnerLoops` while
  `launchCarrier` runs `shutdownAndFree` under a lane binding), `LeanIn/Runtime/Io.lean`
  (the `drainAcceptRegs` immediate-resolution return and the `driveOnce` pre-poll guard that
  yields to the carrier loop before native poll setup), documentation-only
  `LeanIn/Exe/Controls.lean` (`LH1`–`LH5` comment), test-only `LeanIn/Test/Control.lean`,
  and the lock-executor-hotpath contract files. `LeanIn/Sched/Executor.lean` is
  byte-identical to base. The measurement result files under `bench/results/` were
  regenerated after the measurements; the E276 section in `docs/PERFORMANCE.md` records
  these measurements.
- **Measured source commit:** `425a9b5edae01535ca92dbdefef3fde411e2c034`. The measurements
  were taken on source bytes identical to that commit; the committed blobs match the
  measured source SHA-256 hashes above. The base clean rows and base binary are unchanged.
- **Final measured source file SHA-256:**
  - `LeanIn/Runtime/Basic.lean`: `3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede`
  - `LeanIn/Runtime/Io.lean`: `288711b623858339d95bf095e70fc42f67216f1f16281c3bafe6e96a800330e2`
  - `LeanIn/Sched/Executor.lean`: `40bf39c734556a69b8e33f702cb6de475398bb316631b1fa2ea0c88e73bf0968` (byte-identical to base)
  - `LeanIn/Test/Control.lean`: `f79fe8c2bd6cdf696932c41d91cc2f5476f3620bb5b75c34f7a8a61f7d5964fb` (test-only; does not affect `defuncEcho`)
  - `LeanIn/Exe/Controls.lean`: `b34cf6caef6db5c2b4a949cfb0d372368b5fdbc524612a3fbcbea7cce22af547` (documentation-only comment change; does not affect `defuncEcho`)
  - `tests/lock-executor-hotpath-contract.md`: `b71bb98a277c959865af829b8bda4b0f1ed225e7a06c0c9a3ca91ccea37f8d01`
  - `tests/lock-executor-hotpath-contract.sh`: `336286c05b692fd580476594d840efb68aea4685e738bc112c5471f2b9614269`
- **Binary identities:**
  - Base binary `defuncEcho`: `62c179b022b449515ac7fc4f6f624e5f1cd96e26ea09431ef0f51825ced94874` (clean base build retained; base source/binary unchanged)
  - Head binary `defuncEcho`: `f7c362e8a882560acdd50e5ee4dd0474fb5cac4e48bd185024bea1c90a92bce3` (final clean head build)
  - Compiled echo client: `64fc33d14596816489011eba4769f25f0302d84ad251b3fe65831f6f0b228f41` (RUNPATH only nix-store libraries; no checkout path)
  - `LeanIn/Test/Control.lean` and `LeanIn/Exe/Controls.lean` do not affect the `defuncEcho` binary.
- **Date and UTC windows (2026-12-19):**
  - Base clean snapshot window: 21:47:49Z–21:58:28Z; callgrind base rows 21:52:14Z–21:53:00Z; perf base rows 21:53:41Z–21:54:13Z.
  - Base CPU-time rows ran within the base clean window after the base perf profiles; base rows are retained unchanged.
  - Final head clean snapshot window: 22:58:45Z–23:06:24Z; callgrind head rows 23:01:14Z–23:02:00Z; perf head rows 23:02:00Z–23:02:29Z.
  - CPU-time probe (final head rows): between the final head perf profiles (ending 23:02:29Z) and the paired echo sweep (starting 23:02:36Z).
  - Paired base/head echo sweep: 23:02:36Z–23:03:49Z (base clean binary vs final clean head binary, same session).
  - Head same-session Node/Tokio/ceiling sweep: 23:03:49Z–23:06:24Z (from the final head clean snapshot).
  - Earlier provisional head rows are superseded by this final clean head refresh; only the clean base rows are retained.
- **Host shape:** shared host `guanyin`; kernel `6.18.68`; NixOS 27.05 (Axolotl);
  AMD Ryzen 9 7950X3D 16-Core Processor; 32 online logical CPUs; 124.9 GiB RAM (MemTotal 130,977,068 kB); loopback `127.0.0.1`; no CPU pinning; no cloud worker
  created, reused or deleted.
- **Measured toolchain (the tools actually used for these measurements):**
  - `rustc`: `/nix/store/y5xlpz5g3vvg6xm0brsp7s0h7hjld4zp-rust-default-1.103.0-nightly-2026-12-19/bin/rustc` — `rustc 1.103.0-nightly (f80689d74 2026-12-18)`.
  - `cargo`: `/nix/store/y5xlpz5g3vvg6xm0brsp7s0h7hjld4zp-rust-default-1.103.0-nightly-2026-12-19/bin/cargo` — `cargo 1.103.0-nightly (7eba9fe95 2026-12-11)`.
    Both resolved from the host nix profile `rust-default-1.103.0-nightly-2026-12-19` to that store directory.
  - `perf`: `/nix/store/vc6vmrbd28j9hwq4gqr6f9dbz9nyv0w5-perf-linux-7.3.9/bin/perf` — `perf version 7.3.9`; `perf_event_paranoid=2`. Obtained via `nix shell nixpkgs#perf` (inside the shell, `bash -c 'command -v perf'` printed this store path).
  - `valgrind` and `callgrind_annotate`: provided inside the `nix develop` shell that runs the profile commands, not from an ambient tool: `/nix/store/px7wv2vfgzjagdqx2709qx5v9167gyj1-valgrind-3.27.1/bin/valgrind` (`valgrind-3.27.1`, `callgrind`) and `/nix/store/px7wv2vfgzjagdqx2709qx5v9167gyj1-valgrind-3.27.1/bin/callgrind_annotate` (`callgrind_annotate-3.27.1`).
  - Lean: `Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)` from `/nix/store/gm7x8r9q989shzadl6naq8wzw0i7q14q-lean/bin/lean` (`lean-toolchain`: `leanprover/lean4:v4.35.0`); the `lake`, `callgrind_annotate` and `controls` commands ran through `nix develop`.
  - Node `v24.22.3` (`nixpkgs#nodejs_24`); Tokio `1.54.2` (`bench/echo-tokio/Cargo.lock`, `multi_thread` at `--tokio-workers N`); compiled Rust client `bench/echo-client`.
  - Measured Cargo invocation for the Tokio peer: the clean head snapshot build historically ran `( cd "$HEAD_SRC" && nix develop -c cargo build --release --manifest-path bench/echo-tokio/Cargo.toml )`. The replay block below does not rely on ambient tool lookup: inside the same `nix develop` shell it starts a nested `bash -c` that prepends the pinned rust directory to the dev-shell `PATH` (`PATH="$1:$PATH"`) and sets `RUSTC` and `CARGO` to the pinned store tools before running `cargo build`, fails if the build fails, and requires the Tokio peer executable, the client executable and the recorded binary hashes before any head sweep.
- **Build state (clean builds; no warmed `.lake` cited):**
  - Base clean build (retained): fresh `git archive` of `eece6363` tree with no `.lake` before build;
    `nix develop -c lake build defuncEcho perfBench controls` reported `Build completed successfully (152 jobs)`;
    base binary sha256 `62c179b022b449515ac7fc4f6f624e5f1cd96e26ea09431ef0f51825ced94874`; base source and binary are unchanged by the final head refresh.
  - Final head clean snapshot: clean snapshot of the final reviewed worktree production/Control bytes
    (`Basic.lean` `3c97eaf5…`, `Io.lean` `288711b6…`, `Executor.lean` `40bf39c7…`, `Control.lean` `f79fe8c2…`,
    `Controls.lean` `b34cf6ca…`), excluding `.git`, `.lake`, `bench/echo-client` and `bench/echo-tokio/target`,
    with no `.lake` or `.git` before build; `nix develop -c lake build defuncEcho perfBench controls` reported
    `Build completed successfully (152 jobs)`; head binary sha256 `f7c362e8a882560acdd50e5ee4dd0474fb5cac4e48bd185024bea1c90a92bce3`.
    After the clean build the contract files were updated to final md `b71bb98a…` and sh `336286c0…`
    (contract-only D254 direct-lineset pin; production LeanIn bytes and `Control.lean` unchanged, so the
    binary and build state are unchanged).
  - Compiled client built from the clean base source with `env -u NIX_LDFLAGS -u NIX_CFLAGS_COMPILE "$RUSTC"
    -O bench/echo-client.rs -o <scratch>/echo-client` (measured `rustc` store path above), RUNPATH only
    nix-store libraries; sha256 `64fc33d14596816489011eba4769f25f0302d84ad251b3fe65831f6f0b228f41`.
  - The Tokio peer was built in the clean head snapshot with the historical measured invocation
    `( cd "$HEAD_SRC" && nix develop -c cargo build --release --manifest-path bench/echo-tokio/Cargo.toml )`
    (``Finished `release` profile [optimized] target(s) in 2.82s``), and the replay pins
    `$RUSTC`/`$CARGO` and prepends the pinned rust directory to the dev-shell `PATH` inside
    the same `nix develop` shell and requires the resulting executable.
  - Final clean-tree verification on the final head snapshot (`bench/results/e276-clean-verify.txt`):
    152-job clean build with no `.lake`/`.git` before build; no-git `SCOPE` exit 0; all 82 clean-tree
    step exits (55 initial: SCOPE plus 54 focused and named selectors; plus 27 appended selectors
    on the same final clean head snapshot, including per-carrier SC29) exit 0, each command in its
    own separate systemd-run scope.
  - Earlier provisional values are superseded by these final clean-build measurements: the provisional
    warm-build w8 paired head RPS `56488.4` and the pre-fix clean w8 paired head RPS `68422.3` are replaced by
    the final clean-build paired head RPS median `57030.4` computed from the raw pair arms.

## Load ranges

All values are 1/5/15-minute `/proc/loadavg` snapshots recorded in the raw streams,
profile/run records and probe rows. The shared host ran other jobs throughout.

- **Callgrind base rows:** `8.48-12.60 / 11.88-12.67 / 14.87-15.10`.
- **Callgrind final head rows:** `11.96-16.49 / 13.57-14.50 / 9.61-10.05`.
- **Perf cpu-clock base rows:** `9.18-12.07 / 11.63-12.12 / 14.53-14.67`.
- **Perf cpu-clock final head rows:** `13.61-16.13 / 14.01-14.45 / 10.03-10.06`.
- **CPU-time probe base rows:** `10.00-10.44 / 11.62-11.73 / 14.40-14.45`.
- **CPU-time probe final head rows:** `12.84-13.61 / 13.84-14.01 / 10.01-10.04`.
- **Paired echo (base and final head arms):** `11.68-15.60 / 13.54-14.46 / 9.97-10.50`.
- **Head same-session echo sweep:** `12.95-26.27 / 13.97-17.48 / 10.49-12.29`.

## Setup — replay recipe and preflight

The measured toolchain is recorded separately above. The replay setup below materializes the
clean scratch inputs used by every command in the next section: a fresh archive of base commit
`eece6363` and a clean snapshot of the final reviewed worktree excluding `.git`, `.lake`, the
compiled bench client and the Tokio target directory. It assigns the same measured tool paths
to the replay variables `RUSTC`, `CARGO`, and `PERF_BIN`, defines fresh overridable scratch
destinations `out_base` and `out_head` (default fresh paths, occupied destinations refused with
no deletion), derives the clean paths `CLIENT` and `HEAD_SRC` from them, checks that each
recorded executable and each other tool the commands invoke is
available, and preflights the output directories, tool versions, the Tokio peer executable,
the client executable and all three expected binary/client hashes with `sha256sum -c` (no
ambient tool lookup). The Valgrind and `callgrind_annotate` preflight runs inside the same
`nix develop` shell that runs the profile commands and requires Valgrind 3.27.1 and an
available `callgrind_annotate`, not ambient tools. The replay matches the measured recipes: the
client is built with `"$RUSTC"` from the clean base source, and the Tokio peer is built in the
clean head snapshot with the pinned toolchain inside the same `nix develop` shell (prepending
the pinned rust directory to the dev-shell `PATH` inside the inner `bash -c`):
`( cd "$HEAD_SRC" && nix develop -c bash -c 'PATH="$1:$PATH" RUSTC="$2" CARGO="$3" cargo build --release --manifest-path bench/echo-tokio/Cargo.toml' _ "$(dirname "$RUSTC")" "$RUSTC" "$CARGO" ) || exit 1`.
The Tokio build fails the replay on a nonzero exit, and the replay checks
`test -x "$HEAD_SRC/bench/echo-tokio/target/release/echo-tokio"` and `test -x "$CLIENT"`
before any head sweep. The observed preflight output follows the block (exit 0: all three hash
lines `OK`, plus the dev-shell Valgrind/annotate paths and versions and the Tokio peer
executable from the final head snapshot). The retained clean base rows (base binary `62c179b0…`)
and the final clean head rows (head binary `f7c362e8…`) are identified in every table below;
the contract files were updated after the clean build without changing production/Control bytes.
Historical measured runs used the retained base and final head scratch paths recorded in the
metadata (named in the setup-block comment); this setup and the replay block below use the fresh
`$out_base`/`$out_head` destinations and must run in the same Bash session; observing the preflight
against retained artifacts is not a full replay.

```bash
set -euo pipefail
# 1. Measured tool paths as replay variables and fresh clean scratch destinations. Historical
#    measured runs used the retained paths /tmp/e276-clean and /tmp/e276-final-head recorded in
#    metadata; this replay uses fresh overridable defaults (safe to override before running) and
#    refuses occupied destinations rather than deleting anything (no rm -rf; a full replay
#    requires empty scratch dirs).
out_base="${out_base:-/tmp/e276-replay-clean}"
out_head="${out_head:-/tmp/e276-replay-head}"
export out_base out_head
for d in "$out_base" "$out_head"; do
  mkdir "$d" 2>/dev/null || { echo "scratch root exists or cannot be created: $d; choose fresh out_base/out_head" >&2; exit 1; }
done
HEAD_SRC="$out_head/head-src"
CLIENT="$out_base/echo-client"
RUSTC=/nix/store/y5xlpz5g3vvg6xm0brsp7s0h7hjld4zp-rust-default-1.103.0-nightly-2026-12-19/bin/rustc
CARGO=/nix/store/y5xlpz5g3vvg6xm0brsp7s0h7hjld4zp-rust-default-1.103.0-nightly-2026-12-19/bin/cargo
PERF_BIN=/nix/store/vc6vmrbd28j9hwq4gqr6f9dbz9nyv0w5-perf-linux-7.3.9/bin/perf
for tool in "$RUSTC" "$CARGO" "$PERF_BIN"; do test -x "$tool" || exit 1; done
mkdir -p "$out_base/base/cg" "$out_base/base/perf" "$out_base/base-src" "$out_head/cg" "$out_head/perf" "$out_head/echo" "$HEAD_SRC" || exit 1

# 2. Base inputs: fresh archive at eece6363 with no .lake before build.
REPO="$PWD"   # run from the reviewed worktree root
git archive eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea | tar -x -C "$out_base/base-src" || exit 1
test ! -e "$out_base/base-src/.lake" || exit 1
( cd "$out_base/base-src" && nix develop -c lake build defuncEcho perfBench controls ) > "$out_base/base/build.log" 2>&1 || exit 1
cp "$out_base/base-src/.lake/build/bin/defuncEcho" "$out_base/defuncEcho-base" || exit 1

# 3. Head inputs: clean snapshot of the final reviewed worktree excluding .git/.lake/bench binaries.
rsync -a --exclude .git --exclude .lake --exclude bench/echo-client --exclude bench/echo-tokio/target "$REPO/" "$out_head/head-src/" || exit 1
test ! -e "$out_head/head-src/.lake" || exit 1
test ! -e "$out_head/head-src/.git" || exit 1
cmp "$REPO/LeanIn/Runtime/Basic.lean" "$out_head/head-src/LeanIn/Runtime/Basic.lean" || exit 1
cmp "$REPO/LeanIn/Runtime/Io.lean" "$out_head/head-src/LeanIn/Runtime/Io.lean" || exit 1
cmp "$REPO/LeanIn/Test/Control.lean" "$out_head/head-src/LeanIn/Test/Control.lean" || exit 1
cmp "$REPO/LeanIn/Exe/Controls.lean" "$out_head/head-src/LeanIn/Exe/Controls.lean" || exit 1
cmp "$REPO/tests/lock-executor-hotpath-contract.md" "$out_head/head-src/tests/lock-executor-hotpath-contract.md" || exit 1
cmp "$REPO/tests/lock-executor-hotpath-contract.sh" "$out_head/head-src/tests/lock-executor-hotpath-contract.sh" || exit 1
( cd "$out_head/head-src" && nix develop -c lake build defuncEcho perfBench controls ) > "$out_head/build.log" 2>&1 || exit 1
cp "$out_head/head-src/.lake/build/bin/defuncEcho" "$out_head/defuncEcho-head" || exit 1

# 4. Compiled client and Tokio peer (client RUNPATH carries only nix-store libraries;
#    replay Tokio build prepends the pinned rust dir and pins $RUSTC/$CARGO inside an inner
#    bash -c within the nix develop shell and fails loudly).
( cd "$out_base/base-src" && env -u NIX_LDFLAGS -u NIX_CFLAGS_COMPILE "$RUSTC" -O bench/echo-client.rs -o "$CLIENT" ) || exit 1
test -x "$CLIENT" || exit 1
( cd "$HEAD_SRC" && nix develop -c bash -c 'PATH="$1:$PATH" RUSTC="$2" CARGO="$3" cargo build --release --manifest-path bench/echo-tokio/Cargo.toml' _ "$(dirname "$RUSTC")" "$RUSTC" "$CARGO" ) > "$out_head/tokio-build.log" 2>&1 || exit 1
test -x "$HEAD_SRC/bench/echo-tokio/target/release/echo-tokio" || exit 1
cp "$CLIENT" "$HEAD_SRC/bench/echo-client" || exit 1

# 5. Preflight: output directories, recorded/tool commands and versions, dev-shell Valgrind/annotate,
#    executables, and binary/client hashes.
for d in "$out_base/base/cg" "$out_base/base/perf" "$out_head/cg" "$out_head/perf" "$out_head/echo"; do
  test -d "$d" || exit 1
done
for tool in "$RUSTC" "$CARGO" "$PERF_BIN"; do test -x "$tool" || exit 1; done
for tool in nix python3 bash git rsync tar sha256sum sed cp mkdir; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 1; }
done
"$RUSTC" --version || exit 1
"$CARGO" --version || exit 1
"$PERF_BIN" --version || exit 1
nix --version || exit 1
python3 --version || exit 1
nix develop -c sh -c 'command -v lake' || exit 1
nix develop -c bash -c '
  set -e
  command -v valgrind >/dev/null || { echo "missing valgrind in nix develop" >&2; exit 1; }
  command -v callgrind_annotate >/dev/null || { echo "missing callgrind_annotate in nix develop" >&2; exit 1; }
  command -v valgrind
  valgrind --version
  command -v callgrind_annotate
  annotate_version="$(callgrind_annotate --version)" || { echo "callgrind_annotate failed in nix develop" >&2; exit 1; }
  printf "%s\n" "$annotate_version" | head -n 1
  test "$(valgrind --version)" = "valgrind-3.27.1" || { echo "unexpected valgrind version" >&2; exit 1; }
' || exit 1
test -x "$HEAD_SRC/bench/echo-tokio/target/release/echo-tokio" || exit 1
test -x "$CLIENT" || exit 1
test -x "$out_base/defuncEcho-base" || exit 1
test -x "$out_head/defuncEcho-head" || exit 1
nix shell nixpkgs#nodejs_24 -c node --version || exit 1
printf '%s  %s\n' \
  62c179b022b449515ac7fc4f6f624e5f1cd96e26ea09431ef0f51825ced94874 "$out_base/defuncEcho-base" \
  f7c362e8a882560acdd50e5ee4dd0474fb5cac4e48bd185024bea1c90a92bce3 "$out_head/defuncEcho-head" \
  64fc33d14596816489011eba4769f25f0302d84ad251b3fe65831f6f0b228f41 "$CLIENT" \
  | sha256sum -c - || exit 1
```

Run this setup block and the `## Exact commands` block below in the same Bash session so the
setup variables (`PERF_BIN`, `RUSTC`, `CARGO`, the exported `out_base`/`out_head` output paths
and `HEAD_SRC`) carry over to the commands. Historical measured runs used the retained base and
final head scratch paths recorded in the metadata (named in the setup-block comment); this replay
block uses the setup's fresh `$out_base`/`$out_head` destinations and must be run in the same
Bash session as the setup block. A full replay requires empty scratch destinations (the setup
block refuses occupied paths instead of deleting retained scratch). The observed preflight output
recorded below was produced against the retained measured artifacts at the historical clean base
and final head destinations; observing that preflight against retained artifacts is not a full
replay.

Observed preflight output against the retained clean paths (existing lines retained; the
Valgrind/`callgrind_annotate` and Tokio-executable observations are the C5 replay preflight
additions):

```text
rustc 1.103.0-nightly (f80689d74 2026-12-18)
cargo 1.103.0-nightly (7eba9fe95 2026-12-11)
perf version 7.3.9
nix (Nix) 2.35.6
Python 3.13.18
leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
/nix/store/xcjsvv8l1rhid9axzlxlc786bzja7phl-lake/bin/lake
nix develop -c bash -c 'command -v valgrind; valgrind --version; command -v callgrind_annotate; callgrind_annotate --version | head -n 1':
/nix/store/px7wv2vfgzjagdqx2709qx5v9167gyj1-valgrind-3.27.1/bin/valgrind
valgrind-3.27.1
/nix/store/px7wv2vfgzjagdqx2709qx5v9167gyj1-valgrind-3.27.1/bin/callgrind_annotate
callgrind_annotate-3.27.1
v24.22.3
test -x /tmp/e276-final-head/head-src/bench/echo-tokio/target/release/echo-tokio: present (-rwxr-xr-x 987984 bytes; sha256 c39ed8012fa55d7fb6506e5a842808191f5baf1cf9c5a70ce715e51ade977485)
/tmp/e276-clean/defuncEcho-base: OK
/tmp/e276-final-head/defuncEcho-head: OK
/tmp/e276-clean/echo-client: OK
```

## Exact commands

Every base arm below uses the fresh clean base binary and compiled client from the setup's
`$out_base` scratch destination with clean base output directories; every head arm uses the fresh
clean head binary and the final head output directories under `$out_head`; the head same-session
sweep runs from the fresh head clean snapshot under `$out_head/head-src`. The committed parameterized
harnesses are `bench/results/c275-profile-harness-3bd6967.sh`, `bench/results/c275-cpu-probe.py`,
`bench/results/lock-hotpath-harness-14a0ea4.sh` and `bench/results/c275-buckets.py`.

```bash
# callgrind: base main+repeat from the fresh clean base build and head main+repeat from the
# fresh clean head build, w1/w2/w4/w8.
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-cg-async-w1 26201 64 32 1 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-rep-cg-async-w1 26202 64 32 1 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-cg-async-w2 26203 64 32 2 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-rep-cg-async-w2 26204 64 32 2 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-cg-async-w4 26205 64 32 4 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-rep-cg-async-w4 26206 64 32 4 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-cg-async-w8 26207 64 32 8 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg base-rep-cg-async-w8 26208 64 32 8 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$out_base/base/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-cg-async-w1 28001 64 32 1 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-rep-cg-async-w1 28002 64 32 1 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-cg-async-w2 28003 64 32 2 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-rep-cg-async-w2 28004 64 32 2 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-cg-async-w4 28005 64 32 4 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-rep-cg-async-w4 28006 64 32 4 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-cg-async-w8 28007 64 32 8 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg head-rep-cg-async-w8 28008 64 32 8 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$out_head/cg"

# callgrind annotation and bucket parsing per label
for side in base head; do
  if [ "$side" = base ]; then outdir="$out_base/base/cg"; else outdir="$out_head/cg"; fi
  for label in $(ls "$outdir"/*.cg.1 | sed "s#.*/##; s#\.cg\.1##"); do
    nix develop -c callgrind_annotate --inclusive=no --auto=no --threshold=100 "$outdir/$label.cg.1" > "$outdir/$label.self.txt"
    nix develop -c callgrind_annotate --inclusive=yes --tree=both --auto=no --threshold=100 "$outdir/$label.cg.1" > "$outdir/$label.tree.txt"
    python3 bench/results/c275-buckets.py cg "$outdir/$label.self.txt" "$outdir/$label.tree.txt" > "$outdir/$label.buckets.txt"
  done
done

# perf: base and head (64 x 8000 x 1024 = 512000 requests)
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf base-perf-async-w1 26501 64 8000 1 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$PERF_BIN" "$out_base/base/perf"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf base-perf-async-w2 26502 64 8000 2 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$PERF_BIN" "$out_base/base/perf"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf base-perf-async-w4 26503 64 8000 4 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$PERF_BIN" "$out_base/base/perf"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf base-perf-async-w8 26504 64 8000 8 async "$out_base/defuncEcho-base" "$out_base/echo-client" "$PERF_BIN" "$out_base/base/perf"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf head-perf-async-w1 28101 64 8000 1 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$PERF_BIN" "$out_head/perf"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf head-perf-async-w2 28102 64 8000 2 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$PERF_BIN" "$out_head/perf"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf head-perf-async-w4 28103 64 8000 4 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$PERF_BIN" "$out_head/perf"
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh perf head-perf-async-w8 28104 64 8000 8 async "$out_head/defuncEcho-head" "$out_base/echo-client" "$PERF_BIN" "$out_head/perf"
for side in base head; do
  if [ "$side" = base ]; then outdir="$out_base/base/perf"; else outdir="$out_head/perf"; fi
  for f in "$outdir"/*.report.txt; do
    python3 bench/results/c275-buckets.py perf "$f" > "${f%.report.txt}.buckets.txt"
  done
done

# CPU-time probe (64 x 2000 x 1024 = 128000 requests)
python3 bench/results/c275-cpu-probe.py base-cpu-async-w1 26701 64 2000 1024 1 async "$out_base/defuncEcho-base" "$out_base/echo-client" >> "$out_base/base/cpu.txt"
python3 bench/results/c275-cpu-probe.py base-cpu-async-w2 26702 64 2000 1024 2 async "$out_base/defuncEcho-base" "$out_base/echo-client" >> "$out_base/base/cpu.txt"
python3 bench/results/c275-cpu-probe.py base-cpu-async-w4 26703 64 2000 1024 4 async "$out_base/defuncEcho-base" "$out_base/echo-client" >> "$out_base/base/cpu.txt"
python3 bench/results/c275-cpu-probe.py base-cpu-async-w8 26704 64 2000 1024 8 async "$out_base/defuncEcho-base" "$out_base/echo-client" >> "$out_base/base/cpu.txt"
python3 bench/results/c275-cpu-probe.py head-cpu-async-w1 28201 64 2000 1024 1 async "$out_head/defuncEcho-head" "$out_base/echo-client" >> "$out_head/cpu.txt"
python3 bench/results/c275-cpu-probe.py head-cpu-async-w2 28202 64 2000 1024 2 async "$out_head/defuncEcho-head" "$out_base/echo-client" >> "$out_head/cpu.txt"
python3 bench/results/c275-cpu-probe.py head-cpu-async-w4 28203 64 2000 1024 4 async "$out_head/defuncEcho-head" "$out_base/echo-client" >> "$out_head/cpu.txt"
python3 bench/results/c275-cpu-probe.py head-cpu-async-w8 28204 64 2000 1024 8 async "$out_head/defuncEcho-head" "$out_base/echo-client" >> "$out_head/cpu.txt"

# paired base/head echo (5 cycles per worker; 64 x 2000 x 1024 = 128000 requests per arm)
# ports 28320/28340/28380/28460 for w1/w2/w4/w8
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 1 64 2000 5 28320 "$out_base/defuncEcho-base" "$out_head/defuncEcho-head" "$out_base/echo-client" > "$out_head/echo/paired-w1.txt" 2> "$out_head/echo/paired-w1.err"
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 2 64 2000 5 28340 "$out_base/defuncEcho-base" "$out_head/defuncEcho-head" "$out_base/echo-client" > "$out_head/echo/paired-w2.txt" 2> "$out_head/echo/paired-w2.err"
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 4 64 2000 5 28380 "$out_base/defuncEcho-base" "$out_head/defuncEcho-head" "$out_base/echo-client" > "$out_head/echo/paired-w4.txt" 2> "$out_head/echo/paired-w4.err"
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 8 64 2000 5 28460 "$out_base/defuncEcho-base" "$out_head/defuncEcho-head" "$out_base/echo-client" > "$out_head/echo/paired-w8.txt" 2> "$out_head/echo/paired-w8.err"

# head same-session echo sweep from the fresh head clean snapshot (Node/Tokio/ceiling controls)
for w in 1 2 4 8; do
  nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c '
    w="$1"
    out_head="$2"
    cd "$out_head/head-src"
    export LD_LIBRARY_PATH="$out_head/head-src/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export LEAN_PORT=$((28501 + w * 10)) NODE_PORT=$((28502 + w * 10)) TOKIO_PORT=$((28503 + w * 10)) CEILING_PORT=$((28504 + w * 10)) LEAN_CPS_PORT=$((28505 + w * 10)) LEAN_VM_PORT=$((28506 + w * 10))
    BUILD=0 ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers "$w" --tokio-workers "$w"
  ' _ "$w" "$out_head" > "$out_head/echo/head-echo-w${w}.txt" 2> "$out_head/echo/head-echo-w${w}.err"
done
```

## Coverage and file index

- `bench/results/callgrind-e276-eece6363.txt` — metadata, exact commands, all 16 run
  records (base/head main+repeat for w1/w2/w4/w8; base rows retained from the clean base
  build, head rows from the final clean head build), totals with Ir/request, full bucket
  tables and key symbol/caller attribution, `UNACCOUNTED_IR=0`, `COMPLETENESS=ok`.
- `bench/results/profile-e276-base-async-w{1,2,4,8}.txt` — base perf metadata, record,
  client record and full `perf report` symbol table for each worker count (clean base rows).
- `bench/results/profile-e276-head-async-w{1,2,4,8}.txt` — final head perf metadata, record,
  client record and full `perf report` symbol table for each worker count (final clean head rows).
- `bench/results/cpu-e276-eece6363.txt` — CPU probe metadata, commands and raw base/head
  `CPU|` rows with derived server us/request.
- `bench/results/echo-e276-paired.txt` — metadata, paired raw streams for w1/w2/w4/w8
  and the full head same-session Node/Tokio/ceiling echo streams for w1/w2/w4/w8 (async/cps/vm).
- `bench/results/campaign-e276-eece6363.md` — this sidecar.
- `bench/results/e276-formal-impact.md` — formal-impact disposition rows and explicit
  unmapped-path disposition.
- `bench/results/e276-clean-verify.txt` — clean-tree verification receipt (final source and
  contract hashes, snapshot provenance, no-git `SCOPE` output, all 82 clean-tree step exits and
  outputs: 55 initial steps plus 27 appended selectors).
- Raw callgrind dumps, annotations, perf `.data` files, server logs and scratch-path logs
  remained outside the repository and are not committed.

## Observed results

### Callgrind (deterministic instruction counts; 2048 requests per label)

Base rows are retained from the clean base build (base binary `62c179b0…`); head rows are from the
final clean head build (head binary `f7c362e8…`).

| Worker | Base main Ir | Base main Ir/req | Base repeat Ir | Base repeat Ir/req | Head main Ir | Head main Ir/req | Head repeat Ir | Head repeat Ir/req | Main reduction | Repeat reduction | Unit / construction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| w1 | 21,889,475 | 10,688.2 | 21,889,530 | 10,688.2 | 21,912,649 | 10,699.5 | 22,045,882 | 10,764.6 | +0.11% | +0.71% | % = (head − base) / base × 100 (Main reduction on main Ir; Repeat reduction on repeat Ir) |
| w2 | 55,276,676 | 26,990.6 | 54,456,655 | 26,590.2 | 52,906,381 | 25,833.2 | 54,637,008 | 26,678.2 | -4.29% | +0.33% | % = (head − base) / base × 100 (Main reduction on main Ir; Repeat reduction on repeat Ir) |
| w4 | 58,620,412 | 28,623.2 | 58,618,643 | 28,622.4 | 53,706,693 | 26,224.0 | 53,263,748 | 26,007.7 | -8.38% | -9.14% | % = (head − base) / base × 100 (Main reduction on main Ir; Repeat reduction on repeat Ir) |
| w8 | 68,788,590 | 33,588.2 | 67,197,797 | 32,811.4 | 54,287,493 | 26,507.6 | 54,060,802 | 26,396.9 | -21.08% | -19.55% | % = (head − base) / base × 100 (Main reduction on main Ir; Repeat reduction on repeat Ir) |

- w1 ranges over repeated runs: base 21,889,475–21,889,530, head 21,912,649–22,045,882; reduction main +0.11%, repeat +0.71% (% = (head − base) / base × 100 on main Ir / repeat Ir respectively).
- w2 ranges over repeated runs: base 54,456,655–55,276,676, head 52,906,381–54,637,008; reduction main -4.29%, repeat +0.33% (% = (head − base) / base × 100 on main Ir / repeat Ir respectively).
- w4 ranges over repeated runs: base 58,618,643–58,620,412, head 53,263,748–53,706,693; reduction main -8.38%, repeat -9.14% (% = (head − base) / base × 100 on main Ir / repeat Ir respectively).
- w8 ranges over repeated runs: base 67,197,797–68,788,590, head 54,060,802–54,287,493; reduction main -21.08%, repeat -19.55% (% = (head − base) / base × 100 on main Ir / repeat Ir respectively).

- The w8 reduction is -21.08% main (68,788,590 -> 54,287,493) and -19.55% repeat (67,197,797 -> 54,060,802); over the repeated w8 runs, 12.9–14.7M Ir fewer (~19–22%).
  sharedPush inclusive 24,764,935 -> 11,356,006 main (24,741,752 -> 11,365,897 repeat); `wakeOwnerLoops` 16,829,007 -> 11,519 boxed only (2 calls; repeat 7,502 boxed, 1 call); wakeCarrierLoops 16,509,829 -> 8,467.
  `np_uv_ctx_wheel_wake` self 2,487,104 / 38,656 calls -> 1,294 / 20 calls; `ctx_acquire` self 4,552,692 / 49,317 calls -> 540,811 / 14,920 calls;
  `ctx_owner_check` self 2,365,636 / 32,503 calls -> 92,276 / 2,591 calls; `ctx_release` self 840,616 / 49,448 calls -> 255,884 / 15,052 calls;
  `uv_once` self 244,524 / 34,932 calls -> 5,131 / 733 calls; `pthread_mutex_lock` self 3,669,486 / 104,838 calls -> 1,251,590 / 35,752 calls.
  lane predicate cost: `LaneProvenance.currentLane?` absent at base, adds inclusive 2,466,564 (4,224 calls; self 118,272) at w8 (repeat inclusive 2,465,561); Io pre-poll guard `CarrierLoop.drainAcceptRegs` self 16,854 -> 11,832 (inclusive 827,205 -> 27,781) and `CarrierLoop.driveOnce` self 134,389 -> 111,674 (inclusive 38,705,740 -> 25,021,697) at w8; residual shared-inject `tryPushInjectRaw` inclusive 7,956,114 -> 7,934,952 and `popInject` 7,928,515 -> 7,909,260 remain. w1 is nearly flat
  (+23,174 Ir, +0.11% main; +156,352 Ir, +0.71% repeat).
- w2 and w4 also show lower main-run deterministic totals (w2 main -4.29%, repeat +0.33%; w4 main
  -8.38%, repeat -9.14%). The teardown-depth guard's atomic load/increment operations are not separately
  named symbols in the w8 attribution; the named lane-predicate cost is `LaneProvenance.currentLane?` above, and the
  Io pre-poll guard is `CarrierLoop.drainAcceptRegs`/`CarrierLoop.driveOnce` above. Bucket shares and full
  caller extracts for all 16 labels are in `bench/results/callgrind-e276-eece6363.txt`; all labels report
  `UNACCOUNTED_IR=0` and `COMPLETENESS=ok`.

### Perf cpu-clock shares (non-paired samples; 512000 requests per label)

Base rows are retained from the clean base build; head rows are from the final clean head build after the
teardown fix. Shares are self-time percentages from `perf report --stdio --no-children --percent-limit 0
--sort symbol`; they are not paired ratios.

| Worker | Side | Samples | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 705 | 18.02% | 39.99% | 0.57% | 32.19% | 9.20% |
| w1 | head | 728 | 24.59% | 37.92% | 0.28% | 29.12% | 8.13% |
| w2 | base | 4K | 39.71% | 23.89% | 8.80% | 17.36% | 10.08% |
| w2 | head | 3K | 40.27% | 23.73% | 9.14% | 16.89% | 10.06% |
| w4 | base | 7K | 34.67% | 25.80% | 13.44% | 17.83% | 8.19% |
| w4 | head | 6K | 34.03% | 30.01% | 13.59% | 14.70% | 8.02% |
| w8 | base | 15K | 31.86% | 28.01% | 15.38% | 17.46% | 7.41% |
| w8 | head | 13K | 32.85% | 28.56% | 16.99% | 14.01% | 7.61% |

Full symbol reports are in `bench/results/profile-e276-{base,head}-async-w{1,2,4,8}.txt`.

### CPU-time probe (single-session, 128000 requests per row)

| Worker | Side | wall_s | server_cpu_s | server_us/req | client_cpu_s | rps |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 0.747 | 0.490 | 3.83 | 0.634 | 171672.4 |
| w1 | head | 1.004 | 0.640 | 5.00 | 0.768 | 127629.9 |
| w2 | base | 1.117 | 1.170 | 9.14 | 0.674 | 114764.7 |
| w2 | head | 1.188 | 1.290 | 10.08 | 0.722 | 107831.2 |
| w4 | base | 1.403 | 2.390 | 18.67 | 0.664 | 91333.6 |
| w4 | head | 1.585 | 2.820 | 22.03 | 0.722 | 80822.6 |
| w8 | base | 1.879 | 4.610 | 36.02 | 0.669 | 68160.9 |
| w8 | head | 1.716 | 4.280 | 33.44 | 0.722 | 74655.1 |

Base rows are retained from the clean base build; head rows are from the final clean head build after the
teardown fix. These are single-session probe rows, not paired ratios and not a throughput claim.

### Paired interleaved echo (5 cycles per worker, 128000 requests per arm)

`headOverBase` is a dimensionless multiplier (`×`) equal to `headRps / baseRps` for each
interleaved paircycle. The `headOverBase cycles` column lists the five paircycle
multipliers per worker; the median and range are over those five cycle multipliers.
Base and head RPS medians and ranges are computed from the raw pair arms and are in
requests/s. The `Unit / construction` column states the unit and formula on each row:
`×; head RPS / base RPS per cycle` for the multiplier summary rows.

| Worker | headOverBase cycles (head RPS / base RPS per cycle) | Median headOverBase | Range headOverBase | Base RPS median [range] | Head RPS median [range] | Unit / construction |
| --- | --- | ---: | --- | --- | --- | --- |
| w1 | 0.9787, 0.9708, 1.0231, 0.9650, 0.9968 | 0.9787 | 0.9650–1.0231 | 168,026.1 [159,894.8–169,725.4] | 163,589.7 [157,216.1–169,188.2] | ×; head RPS / base RPS per cycle |
| w2 | 0.5941, 1.3598, 1.3352, 0.8647, 0.8141 | 0.8647 | 0.5941–1.3598 | 88,302.9 [55,805.8–118,523.1] | 76,355.7 [70,415.7–106,703.3] | ×; head RPS / base RPS per cycle |
| w4 | 0.8181, 0.8810, 1.0820, 0.8556, 0.9945 | 0.8810 | 0.8181–1.0820 | 67,993.3 [61,165.3–80,677.0] | 66,181.1 [57,861.0–69,026.0] | ×; head RPS / base RPS per cycle |
| w8 | 0.8284, 0.7403, 1.2001, 0.9490, 1.1819 | 0.9490 | 0.7403–1.2001 | 60,737.2 [51,154.2–67,671.4] | 57,030.4 [48,374.3–71,785.3] | ×; head RPS / base RPS per cycle |

The paired headOverBase medians are w1 0.9787, w2 0.8647, w4 0.8810, w8 0.9490 (all below 1 on the shared host), with every range crossing 1 (w8 median ~0.949, range 0.7403–1.2001). The wide ranges on the shared host mean the paired sweep is not a timing threshold; no throughput speedup is claimed from any single session.
Raw arms and cycles are below in `bench/results/echo-e276-paired.txt`. The paired head RPS median for w8
is `57030.4` (replacing the earlier provisional warm-build `56488.4` and pre-fix clean `68422.3`).

### Head same-session echo controls (async medians and ranges, 3 sessions per arm)

These medians and ranges are in requests/s; Node runs single-threaded, Tokio runs `multi_thread` at the
same worker count, and the ceiling arm is the compiled Rust echo client acting as server and client.

| Worker | LeanIn median [range] | Node median [range] | Tokio median [range] | Ceiling median [range] |
| --- | --- | --- | --- | --- |
| w1 | 158,207.5 [140,675.4–170,364.2] | 127,889.0 [114,911.7–151,214.6] | 199,635.2 [158,590.7–204,542.2] | 1,048,472.1 [1,001,819.3–1,160,449.0] |
| w2 | 82,210.7 [77,588.3–102,980.2] | 115,022.3 [83,331.2–120,227.5] | 279,950.0 [115,064.6–288,693.6] | 1,061,120.2 [432,146.8–1,138,383.2] |
| w4 | 66,767.4 [66,718.8–77,524.8] | 119,496.6 [115,477.9–126,941.8] | 452,509.1 [448,268.4–462,255.4] | 1,075,405.0 [1,047,595.9–1,327,087.0] |
| w8 | 51,432.5 [49,617.9–59,726.3] | 123,968.9 [120,259.0–140,986.5] | 563,410.9 [496,779.9–568,975.8] | 1,076,850.4 [817,278.5–1,175,490.2] |

Same-session cps and vm mode medians and ranges (3 sessions per arm, requests/s):

| Worker | Mode | LeanIn median [range] | Node median [range] | Tokio median [range] | Ceiling median [range] |
| --- | --- | --- | --- | --- | --- |
| w1 | cps | 61,472.5 [61,368.0–63,442.2] | 144,884.0 [122,296.1–147,041.8] | 202,856.6 [175,696.1–212,100.9] | 974,810.9 [837,210.2–1,065,936.9] |
| w1 | vm | 135,639.9 [128,956.4–140,216.4] | 126,560.8 [116,438.0–150,541.7] | 201,007.8 [200,303.0–203,642.7] | 1,054,123.8 [1,051,048.1–1,243,371.2] |
| w2 | cps | 35,492.1 [33,488.7–37,090.1] | 117,049.0 [93,081.7–124,649.2] | 288,306.6 [268,302.7–290,902.0] | 1,025,819.1 [795,940.8–1,324,206.7] |
| w2 | vm | 76,357.1 [74,320.3–109,018.9] | 122,116.6 [118,528.4–122,255.9] | 356,937.2 [273,753.2–368,130.3] | 1,045,347.8 [901,706.0–1,227,549.7] |
| w4 | cps | 29,948.0 [28,314.9–36,610.5] | 125,603.3 [121,343.5–129,631.6] | 472,600.1 [468,405.5–475,501.2] | 1,206,584.5 [1,051,494.9–1,215,329.7] |
| w4 | vm | 64,549.1 [61,456.2–75,333.9] | 114,428.9 [111,420.3–132,970.2] | 473,146.6 [467,998.3–498,361.1] | 1,089,323.1 [1,010,274.1–1,218,746.0] |
| w8 | cps | 23,794.2 [20,696.1–25,223.7] | 111,469.1 [95,927.4–113,466.3] | 585,933.7 [431,791.6–591,445.0] | 1,172,411.3 [922,158.8–1,235,611.2] |
| w8 | vm | 51,201.9 [41,751.8–55,004.7] | 112,975.9 [104,014.2–141,027.1] | 535,830.6 [493,304.9–611,231.6] | 1,120,071.0 [1,092,608.5–1,220,190.0] |

The full raw same-session streams for all modes (async, cps, vm) are included in
`bench/results/echo-e276-paired.txt`; they are same-session controls, not cross-run ratios.

## Regression and pre-existing check notes

Clean-tree verification on the final head bytes (see `bench/results/e276-clean-verify.txt`):
- Snapshot provenance: clean final head snapshot with no `.git` and no `.lake` before the clean
  152-job `controls`/`defuncEcho`/`perfBench` build; final production/Control hashes Basic `3c97eaf5…`,
  Io `288711b6…`, Executor `40bf39c7…`, Control `f79fe8c2…`, Controls `b34cf6ca…`; final contract
  md `b71bb98a…`, sh `336286c0…` (contract-only D254 lineset pin updated after the clean build;
  production/Control bytes unchanged); head binary `f7c362e8…`; base binary `62c179b0…`; client `64fc33d1…`.
  All 55 initial selectors plus the 27 appended selectors (82 total steps) ran on the final
  contract bytes in separate systemd-run scopes.
- No-git `SCOPE` exact output: `SCOPE: Then holds — protected file hashes, c/netuv.c uv_async_send
  count 23 and removed-driver-hook absence verified (no .git metadata: changed-path allowlist
  check skipped)`.
- All 82 clean-tree step exits (55 initial: SCOPE plus 54 focused and named selectors; plus 27
  appended selectors on the same final clean head snapshot, including per-carrier SC29) exit 0,
  each command run serially in its own separate
  `systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0` scope (not one shared scope):
  lock `SCOPE`, `PARSER`, `LH5`, `all`; public-wake `PWC3`, `PWC4`; caller-loop `CL4`;
  lane-integration `LI1`, `LI2`; caller-multicarrier `CMS1`, `CMS2`; executor `SC17`, `SC18`,
  `SC22`; stop-drain `SD42`; `tests/multi-carrier.sh`; `tests/timer-wheel-wake.sh`;
  `NETUV_RAW_CHECK=1 lake exe controls --raw-registry`; pinned-recv `PR-a`–`PR-i` (9);
  machine-await `MA1`–`MA17` (17); pinned-await-owner `PA1`–`PA4` (4); teardown-order `TO1`;
  refusal-message `RM1`–`RM6` (6). The 27 appended selectors are lane-integration `LI3`–`LI5`;
  executor `SC2`, `SC31`; per-carrier `SC28`, `SC29`, `SC31`; stop-drain `SD1`, `SD8`, `SD8T`,
  `SD9`, `SD12`–`SD15`, `SD17`, `SD18`; public-wake `all`; caller-loop `CL1`, `CL2`;
  worker-observation `WO1`–`WO6`; all exit 0. The receipt embeds the full log with all 82 step
  exits and outputs.
- Final formal-impact and documentation checks all exit 0: `tests/formal-impact-contract.sh FI1`,
  `FI2`, and `dispose` over the 20 changed paths (changed=20 mappedPairs=5 unrelated=19;
  the five mapped pairs are `LeanIn/Runtime/Io.lean` on surfaces `raw-registry-withdraw`,
  `wake-waiter`, `owner-stop-close-drain`, `ownership` and `loop-ffi`; no
  `LeanIn/Sched/Executor.lean` path, which is byte-identical to base);
  `tests/echo-allocation-contract.sh EA1`; `tests/machine-direct-connection-contract.sh MD7`.
- Pre-existing failures remain identical to base and were not introduced by this change: `LI8`;
  `PA-api` `PA1`–`PA7` (loader link missing `np_spsc_arm`); `CL3` arm B (`taken=none`); `SD27`;
  `SD11`/`SD18T`/`SD18TN`/`SD24` (known base-identical, not rerun in the final clean receipt);
  and `tests/executor-contract.sh SC29`, an intermittent last-exchange hang seen on both base and
  head (stress runs: base 7/12 pass, head 5/12 pass; both base and head show the same `conn7`
  timeout; not in the final clean receipt). The per-carrier `SC29`
  (`tests/per-carrier-loop-contract.sh SC29`) is a different selector and is included and green
  in the final clean receipt (exit 0, two distinct owner-bound loop rows).

## Decision

**KEEP — not rollback.** The goal is multi-carrier scaling, and the deterministic callgrind
evidence shows multi-carrier instruction reductions: w2 main 55,276,676 -> 52,906,381
(-4.29%; repeat 54,456,655 -> 54,637,008, +0.33%, flat); w4 main 58,620,412 -> 53,706,693
(-8.38%), repeat 58,618,643 -> 53,263,748 (-9.14%); w8 main 68,788,590 -> 54,287,493
(-21.08%), repeat 67,197,797 -> 54,060,802 (-19.55%). The w8 attribution shows the intended
wake/instruction reduction (sharedPush inclusive 24,764,935 -> 11,356,006 main; wakeOwnerLoops
calls 4,224 -> 2 boxed and wakeCarrierLoops calls 4,288 -> 2 main; ctx_acquire,
ctx_owner_check, ctx_release, uv_once and pthread_mutex_lock counts all fall sharply) with
residual shared-inject cost still present. The w1 lane predicate and pre-poll guard add tiny
single-carrier overhead: main 21,889,475 -> 21,912,649 (+0.11%), repeat 21,889,530 ->
22,045,882 (+0.71%). That w1 delta is accepted as tiny lane-check overhead on the
single-carrier workload, not a rollback trigger, and the w4/w8 reductions plus the w2 main
reduction are the deterministic gain.

The paired echo medians are w1 0.9787, w2 0.8647, w4 0.8810, w8 0.9490 (all below 1 on the
shared host; every range crosses 1), so no throughput conclusion is drawn: no throughput
speedup or regression threshold is claimed from any single session. The keep decision rests
on the deterministic multi-carrier instruction reduction, not on a timing threshold.
Rollback or rejection applies only to a consistent multi-worker regression or a failing
required contract, not to this tiny w1 delta.

## Formal-impact disposition summary

- `LeanIn/Runtime/Io.lean` (`288711b623858339d95bf095e70fc42f67216f1f16281c3bafe6e96a800330e2`) is mapped in `tests/formal-impact-contract.md` on five
  surfaces (`raw-registry-withdraw`, `wake-waiter`, `owner-stop-close-drain`, `ownership`,
  `loop-ffi`); `bench/results/e276-formal-impact.md` carries one disposition row per mapped
  surface with `semantics preserved + matching controls` and a mapped scenario evidence token
  from that surface map row.
- `LeanIn/Sched/Executor.lean` is byte-identical to base (`40bf39c734556a69b8e33f702cb6de475398bb316631b1fa2ea0c88e73bf0968`) and carries no row.
- `LeanIn/Runtime/Basic.lean` (`3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede`) is unmapped in `tests/formal-impact-contract.md`; no C
  export, Lean extern, primitive or model declaration changed, and its sharedPush wake
  elision with the teardown-depth guard is recorded in `bench/results/e276-formal-impact.md`
  as semantics preserved with matching controls `LH5`, `LH2`, `PWC4`, `PWC3`, caller-loop,
  `LI1`/`LI2`, `CMS1`/`CMS2`, `SC17`/`SC18`/`SC22`, `SD42` and `TO1`. The verification receipt is
  `bench/results/e276-clean-verify.txt`. `LeanIn/Exe/Controls.lean` changed only its
  documentation comment (`LH1`–`LH4` -> `LH1`–`LH5`); `LeanIn/Test/Control.lean` and the
  contract files are test/contract surfaces, and the result files are measurement surfaces.

## Limits

- Clean-build state: base and final head were both built fresh with no `.lake` before build (152
  jobs each); the base clean rows are retained unchanged (base binary `62c179b0…`) and the final
  head rows are from the clean build (head binary `f7c362e8…`); the client has only nix-store RUNPATH;
  no warmed `.lake` is cited. The contract files were updated after the clean build (contract-only
  D254 pin; production/Control bytes unchanged) and all 82 receipt steps (55 initial + 27 appended
  selectors) ran on the final contract bytes.
  Earlier provisional values are replaced: the warm-build w8 paired head RPS `56488.4` and pre-fix clean
  `68422.3` are superseded by the final clean paired head RPS median `57030.4` computed from raw.
- Shared host (`guanyin`) with other jobs active; load ranges are recorded above and
  overlap across arms; echo and CPU readings are not pinned.
- Loopback `127.0.0.1` only; no separate-host echo and no cloud worker.
- Callgrind runs at 2048 requests per label; multi-carrier callgrind scheduling is
  nondeterministic across carriers, so repeat totals and caller arc counts vary a few
  percent; instruction shares are not wall timing; client work is excluded. The teardown-depth
  guard's atomic operations are not separately named symbols in the w8 attribution.
- Perf profiles are software `cpu-clock` samples at 999 Hz with user-space self-time
  symbols only, no callgraph and no kernel stacks; their shares are not paired ratios.
- CPU-time probe rows are single-session readings at 128000 requests, not paired ratios.
- Paired echo uses 5 cycles per worker; ranges, not single readings, are reported; no
  cross-run ratio is computed between the base baseline sweep and the head sweep; no
  single-session speedup is claimed and no timing threshold is set. The observed paired
  medians are all below 1 on this shared host with wide ranges; they are reported as observed.
- Residual shared-inject cost remains in `tryPushInjectRaw`/`popInject`; w1 is
  approximately flat in total instructions (+23,174 Ir, +0.11% main; +156,352 Ir, +0.71% repeat;
  accepted tiny single-carrier lane-check overhead), w4/w8 and w2 main show lower deterministic
  totals while w2 repeat is flat (+0.33%), and the w8 paired median is ~0.949 (range 0.7403–1.2001).
- `LeanIn/Test/Control.lean` is test-only and `LeanIn/Exe/Controls.lean` is documentation-only;
  neither affects the `defuncEcho` binary, and the binary hashes above identify the measured
  executables. The clean verification snapshot on the final production/Control bytes built the
  152-job tree before the contract-only pin update; all 82 receipt steps (55 initial + 27 appended
  selectors) were then run on the final contract bytes; see `bench/results/e276-clean-verify.txt`.

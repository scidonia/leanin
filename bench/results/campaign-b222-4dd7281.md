# Fixed-worker 0.22 rerun and v0.21 baseline comparison — measured on `4dd7281` and `0ec0edb`

Campaign metadata sidecar for the fixed-worker paired handoff-dispatch, handoff-matrix, native-sync,
machine-fastpath and pinnedPrivateBench raw streams in this directory. The raw `BENCH-RECORD` lines
carry `commit`, `kernel`, `cpuPlatform`, `cores`, `pinning` and `loadBefore`/`loadAfter`; the
`pplmeasure` lines carry the paired measurement fields and no `commit` field. This sidecar records
worker/device provenance, setup notes, exact commands, coverage, load ranges, observed paired
results, the source-level hang observation, the B219 bench2 same-shape reference rows and the limits.

## Provenance

- **Measured commits:** head `4dd72814632a7da5ac50fe2e0bf93ab411ca4091` (`4dd7281`) for
  `*-4dd7281.txt`; base `0ec0edbd2dc7423331813827f5e03fbebed9c181` (`0ec0edb`) for
  `*-0ec0edb.txt`.
- **Date and time:** 2026-12-17. Preflight `date -u` capture was `2026-12-17T20:32:26Z`; postflight
  capture was `2026-12-17T20:42:22Z`. The head-only machine-fastpath loop ran
  `2026-12-17T20:41:42Z`–`2026-12-17T20:41:44Z`; the head-only pinnedPrivateBench invocation ran
  `2026-12-17T20:41:52Z`–`2026-12-17T20:42:13Z`.
- **Worker:** `bench3-01a27fa0`.
- **Zone:** `europe-west4-a`.
- **Machine shape:** GCE `n4d-standard-8` (8 vCPU / 32 GB).
- **CPU platform:** AMD EPYC 9B45.
- **Kernel:** `6.18.64`.
- **OS:** NixOS 26.05 (Yarara).
- **Online CPUs:** `0-7` (`nproc` = 8).
- **Pinning:** every invocation ran with `--pin-cpus none`; every raw record carries `cores=8`,
  `pinning=0-7`, `kernel=6.18.64` and `cpuPlatform=AMD EPYC 9B45`.
- **Clean-tree statement:** the head tree `~/b222` was on branch `dag/0.22` at
  `4dd72814632a7da5ac50fe2e0bf93ab411ca4091` before and after the campaign; the base tree
  `~/b222-base` was detached at `0ec0edbd2dc7423331813827f5e03fbebed9c181` before and after.
  `git status --porcelain` was empty in all four captures (0 lines in `status-head-before.txt`,
  `status-base-before.txt`, `status-head-after.txt` and `status-base-after.txt`, stored outside the
  repository under `~/b222-results/`). Every head-side driver invocation passed `--commit
  4dd72814632a7da5ac50fe2e0bf93ab411ca4091` and every base-side driver invocation passed `--commit
  0ec0edbd2dc7423331813827f5e03fbebed9c181`; every raw record names its side's commit.
- **Host load at preflight/postflight:** `0.16/0.38/0.29` before and `0.74/0.56/0.39` after.
  `perf` is absent on the worker and `/proc/sys/kernel/perf_event_paranoid=2`.
- **Prepared binaries:** head tree had built ignored `.lake/build/bin/perfDispatch` and
  `.lake/build/bin/pinnedPrivateBench`; the base tree's prepared binary set contained only the built
  ignored `.lake/build/bin/perfDispatch`. `bash bench/dispatch.sh --list` on head listed 9 scenarios
  including `machine-fastpath`; on base it listed 8 scenarios (`dispatch`, the four `lifecycle-*`,
  `handoff-dispatch`, `handoff-matrix` and `native-sync`) and did not include `machine-fastpath`.

## Setup notes (no tracked source change)

- **Worker binary interpreter patch (ignored binaries only).** The prebuilt ignored binaries carried
  the generic ELF interpreter `/lib64/ld-linux-x86-64.so.2`, which on this NixOS worker is `stub-ld`.
  Each ignored binary was patched in place with `nix develop -c patchelf --set-interpreter
  /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 <path>` on
  `~/b222/.lake/build/bin/perfDispatch`, `~/b222-base/.lake/build/bin/perfDispatch` and
  `~/b222/.lake/build/bin/pinnedPrivateBench`. `.lake/` is gitignored (`.gitignore:1`), so no tracked
  source, driver or test file changed; the host trees stayed clean.
- **Native-sync helper under a private loader bind mount.** For `c-direct` rows, `bench/dispatch.sh`
  compiles `native-sync-direct` fresh in a temporary directory on each invocation; the helper inherits
  the same `/lib64/ld-linux-x86-64.so.2` stub interpreter. Every native-sync invocation (both `async`
  and `cps`, head and base) ran inside an unprivileged `unshare -rm` mount namespace with only the
  resolved glibc loader bind-mounted over `/lib64/ld-linux-x86-64.so.2`:

  ```bash
  unshare -rm bash -c '
    set -e
    mount --bind /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 /lib64/ld-linux-x86-64.so.2
    cd "$2"
    shift 2
    bash bench/dispatch.sh "$@"
  ' bash "$LOADER" "$repo" --scenario native-sync --mode "$mode" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit "$sha"
  ```

  The bind was confined to that private namespace; no tracked source or driver changed.
  Handoff-dispatch and handoff-matrix ran directly against the patched ignored `perfDispatch`.
- **Direct pinnedPrivateBench invocation.** The patched ignored binary was run directly from `~/b222`
  with `LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"` and
  `.lake/build/bin/pinnedPrivateBench --measure`; no `lake` build was run, stdout went to
  `~/b222-results/b222-pinned-private-bench-4dd7281.txt`, stderr to a separate file, exit status was
  `0`, and stderr was empty. The base tree had no built `pinnedPrivateBench` and its prepared binary
  set contained only `perfDispatch`, so this measurement is head-only on the `4dd7281` build; its
  reference side is the in-process base-replica mechanism, not a whole-revision base binary.
- **Head-only machine-fastpath.** Base revision `0ec0edb` has no `machine-fastpath` scenario, and the
  prepared base binary set contained only `perfDispatch`; the 5-cycle interleaved loop ran only from
  `~/b222` with `--binary .lake/build/bin/perfDispatch`.

## Source-level reliability observation on `4dd7281` (handoff-matrix cycle 2)

During the head handoff-matrix group-1 second ABBA cycle, one `perfDispatch` invocation hung and
emitted no record for its selection:

```text
.lake/build/bin/perfDispatch --scenario handoff-matrix --mode cps --iterations 200 --repeat 1 --workers 4 --streams 4 --capacity 64 --burst 8 --route shared-to-pinned --handoff spsc --contention 0 --tail none --commit 4dd72814632a7da5ac50fe2e0bf93ab411ca4091
```

Its parent was the head group-1 `bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route
pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4
--streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit
4dd72814632a7da5ac50fe2e0bf93ab411ca4091`. The process was stuck for about 5 minutes 32 seconds
(PID 30025; 12 threads: main and four carrier threads in `futex_do_wait`, one thread in
`do_epoll_wait`, one in `hrtimer_nanosleep` and five `io_sq_thread` threads). It had accumulated 2 s CPU
time and 0.6% CPU at the 5:32 capture (1 s CPU and 0.5% around 4:52), while host load was 0.01-0.04.
The same head group 1 completed its first cycle (256 records) normally, and both base group 1 cycles
completed normally (512 records).

The hung `perfDispatch` and its `dispatch.sh` parent were terminated and confirmed gone. The head
handoff-matrix stream had 379 lines at that point: the complete 256-line first cycle plus 123 partial
records from the hung second cycle. The 379-line file and process evidence were preserved outside
both trees at `~/b222-results/evidence/b222-handoff-matrix-4dd7281-partial-379.txt` and
`~/b222-results/evidence/hang-evidence.txt`; the 123 partial records were discarded from the
committed raw stream. This hang is tracked in issue #229; the root cause is not yet isolated, and no
reliability claim is made for the hung selection (`shared-to-pinned` / handoff `spsc`, `workers=4`,
`streams=4`, `capacity=64`, `burst=8`, `contention=0`, `tail=none`). The exact head group-1 command
was rerun once under a bounded timeout — notably
`timeout --signal=TERM --kill-after=30s 600` — as follows:

```bash
cd ~/b222
timeout --signal=TERM --kill-after=30s 600 bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit 4dd72814632a7da5ac50fe2e0bf93ab411ca4091 > ~/b222-results/retry-head-handoff-matrix-cycle2.txt 2> ~/b222-results/retry-head-handoff-matrix-cycle2.err
```

The retry ran under `timeout --signal=TERM --kill-after=30s 600`, exited `0` and produced 256
`bench|...` records, every record with
`commit=4dd72814632a7da5ac50fe2e0bf93ab411ca4091`, and the retry selection-key multiset matched the
first cycle's 256-key set exactly. Committed head raw = complete first 256-line cycle + complete
256-line retry = 512 lines, then the group-2 ABBA head runs added 38 records to reach 550. This is a
source-level reliability observation on `4dd7281`, not a benchmark record; no tracked source, driver
or test file was changed. Issue #229 tracks the hang, the root cause is not yet isolated, and no
reliability claim is made for the hung selection.

## Commands

For every command group below, the side order was **head, base, base, head** (ABBA). Each head run
executed from `~/b222` with `--commit 4dd72814632a7da5ac50fe2e0bf93ab411ca4091`; each base run
executed from `~/b222-base` with `--commit 0ec0edbd2dc7423331813827f5e03fbebed9c181`. Head stdout was
appended to `~/b222-results/b222-<scenario>-4dd7281.txt` and base stdout to
`~/b222-results/b222-<scenario>-0ec0edb.txt`; driver stderr (skip notes, helper build output) was
appended to separate `~/b222-results/b222-<scenario>-4dd7281.err` and `...-0ec0edb.err` files.
`$SHA` below is the side's full commit id and `$repo` is that side's repository root. No invocation
passed `--perf-stat`.

```bash
HEAD=4dd72814632a7da5ac50fe2e0bf93ab411ca4091
BASE=0ec0edbd2dc7423331813827f5e03fbebed9c181

# handoff-dispatch group 1
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 1,8,64,256 --burst 1 --workers 1 --streams 1 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
# handoff-dispatch group 2
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 64 --burst 1,8 --workers 1,2,4 --streams 1,4,16 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
# handoff-dispatch group 3
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake all --capacity 8 --burst 1 --workers 2 --streams 4 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
# handoff-dispatch group 4
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake scheduler --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
# handoff-dispatch group 5
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path public --wake external --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
# handoff-dispatch group 6
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path ffi --capacity 1,8,64,256 --burst 1,8 --tail none --iterations 1000 --repeats 1 --pin-cpus none --commit "$SHA"

# handoff-matrix group 1
bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
# handoff-matrix group 2
bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8 --burst 1 --workers 2 --streams 1 --contention off --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"

# native-sync async and cps groups, each invocation inside the unshare loader-bind wrapper above
for mode in async cps; do
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
done
```

Each command group above was executed four times in head/base/base/head order per side (that is,
head twice and base twice per group, interleaved ABBA), producing two full rounds per side. The
head-only machine-fastpath loop (from `~/b222`, `M=4dd72814632a7da5ac50fe2e0bf93ab411ca4091`):

```bash
M=4dd72814632a7da5ac50fe2e0bf93ab411ca4091
out=~/b222-results/b222-machine-fastpath-4dd7281.txt
: > "$out"
for op in spawn select channel timer; do
  for cycle in 1 2 3 4 5; do
    if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi
    for mode in "${modes[@]}"; do
      bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" \
        --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch \
        --commit "$M" >> "$out"
    done
  done
done
```

The head-only pinnedPrivateBench invocation (from `~/b222`):

```bash
cd ~/b222
LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
  .lake/build/bin/pinnedPrivateBench --measure \
  > ~/b222-results/b222-pinned-private-bench-4dd7281.txt \
  2> ~/b222-results/b222-pinned-private-bench-4dd7281.err
```

## Coverage and skip notes

All raw stdout files contain exactly one record per line and no blank lines. Every `bench` record
names its side's commit, `cores=8`, `pinning=0-7`, `kernel=6.18.64` and `cpuPlatform=AMD EPYC 9B45`;
all 2216 `bench` records satisfy `p50Ns <= p99Ns <= p999Ns`, and the 305 pinned `pplmeasure` lines
were validated separately for pair/ratio counts and ordering. Load ranges below are computed from all
`loadBefore` and `loadAfter` fields in the named raw file (1/5/15-minute values); the pinned file has
no load fields and its sidecar pre/post values are `1.22/0.62/0.41` before and `0.87/0.58/0.40`
after.

| file | rows | measured commit | contents | load 1/5/15-minute range |
| --- | --- | --- | --- | --- |
| `b222-handoff-dispatch-4dd7281.txt` | 288 | `4dd7281` | two ABBA rounds of the 6 handoff-dispatch groups (140 unique selection keys) | 0.14-0.62 / 0.34-0.43 / 0.28-0.31 |
| `b222-handoff-dispatch-0ec0edb.txt` | 288 | `0ec0edb` | two ABBA rounds of the 6 handoff-dispatch groups (140 unique selection keys) | 0.14-0.62 / 0.34-0.43 / 0.28-0.31 |
| `b222-handoff-matrix-4dd7281.txt` | 550 | `4dd7281` | two ABBA rounds of the 2 handoff-matrix groups (267 unique selection keys; cycle 2 retry documented above) | 0.01-0.75 / 0.21-0.47 / 0.26-0.32 |
| `b222-handoff-matrix-0ec0edb.txt` | 550 | `0ec0edb` | two ABBA rounds of the 2 handoff-matrix groups (267 unique selection keys) | 0.26-1.29 / 0.26-0.61 / 0.28-0.38 |
| `b222-native-sync-4dd7281.txt` | 240 | `4dd7281` | two ABBA rounds of async and cps native-sync public + C-direct selections (120 unique selection keys) | 1.12-1.28 / 0.47-0.60 / 0.35-0.40 |
| `b222-native-sync-0ec0edb.txt` | 240 | `0ec0edb` | two ABBA rounds of async and cps native-sync public + C-direct selections (120 unique selection keys) | 1.13-1.30 / 0.54-0.56 / 0.37-0.38 |
| `b222-machine-fastpath-4dd7281.txt` | 60 | `4dd7281` | 4 operators x 3 modes x 5 interleaved cycles (12 operator/mode pairs, 5 records each) | 1.18-1.32 / 0.59-0.63 / 0.39-0.41 |
| `b222-pinned-private-bench-4dd7281.txt` | 305 | `4dd7281` (sidecar; raw `pplmeasure` lines carry no commit field) | 300 `pplmeasure` pair rows (150 reference + 150 candidate) and 5 ratio rows | pinned pre/post `1.22/0.62/0.41` -> `0.87/0.58/0.40` |

Overall raw record load range (the seven listable-stream files): 1-minute `0.01-1.32`, 5-minute
`0.21-0.63`, 15-minute `0.26-0.41`.

- **handoff-dispatch (288 records/side):** 140 unique selection keys per side; 136 keys occur twice
  per side and 4 keys occur four times per side because overlapping command groups select the same
  settings. Arms `spsc` 82 / `channel` 78 / `mpsc` 78 / `home` 50; paths `public` 240 / `ffi` 48;
  wake modes `scheduler` 208 / `native-poll` 6 / `external` 26 / `none` 48; capacities `1` 20 /
  `8` 84 / `64` 164 / `256` 20; bursts `1` 148 / `8` 140; workers `1` 128 / `2` 112 / `4` 48;
  streams `1` 128 / `4` 112 / `16` 48; tails `none` 258 / `close` 14 / `drain` 12 / `cancel` 4;
  iterations 200 on 240 records and 1000 on the 48 `ffi` records. They span all 288 handoff-dispatch
  lines and match one 144-record round doubled.
- **handoff-matrix (550 records/side):** 267 unique selection keys per side; 259 keys occur twice per
  side and 8 keys occur four times per side. Routes `pinned-to-shared` 132 / `shared-to-pinned` 210 /
  `external` 208; handoffs `inline` 132 / `shared` 66 / `mailbox` 68 / `spsc` 144 / `mpsc` 140;
  contention `0` 294 / `1` 256; capacities `8` 294 / `64` 256; bursts `1` 294 / `8` 256; workers
  `2` 294 / `4` 256; streams `1` 294 / `4` 256; tails `none` 528 / `close` 10 / `drain` 8 /
  `cancel` 4; iterations 200 on all 550.
- **native-sync (240 records/side):** 120 unique selection keys per side, each occurring twice per
  side (one per ABBA round); modes `async` 120 / `cps` 120; paths `public` 120 / `c-direct` 120;
  families `channel` 96 / `mutex` 72 / `semaphore` 72; cases `contention` 72 / `parked` 72 /
  `cancel` 72 / `close` 24; waiters `1` 80 / `2` 80 / `8` 80; iterations 200 on all 240. The 60
  unique mode/family/case/waiters selections per mode pair public with c-direct.
- **machine-fastpath (60 head records):** every operator x mode pair appears 5 times; all 60 records
  have `iterations=1000`, `repeat=1`, `completed=1000`, `samples=1000`, `cores=8` and
  `pinning=0-7`, commit `4dd7281`.
- **pinnedPrivateBench (305 head lines):** 300 pair rows = 150 reference + 150 candidate rows;
  `owner-continuation` 60 pair rows + 1 ratio row; `foreign-bulk` 120 pair rows (60
  `producer-delivery` + 60 `bulk-completion`) + 2 ratio rows; `parked-handoff` 60 pair rows + 1
  ratio row; `timer-handoff` 60 pair rows + 1 ratio row. Every pair row has `done=1`; the handoff
  rows carry `parkedAfter=0`, `broadcasts=100`/`pinnedBroadcastsDelta=100`,
  `takenDelta=100`/`pinnedTakenDelta=100`, and timer rows carry `armedOffCarrier=1` and
  `pumpCallback=1`.
- **Skip notes (stderr, no record lines on stderr):** handoff-dispatch `16` skip lines per side across
  two rounds (8 per round: `home` wake `native-poll`/`external`, `mpsc`/`channel` tail `cancel` and
  `home` tail `drain`/`cancel`). Handoff-matrix base `54` skip lines across two rounds (27 per round:
  unsupported route x handoff pairs and unsupported tail pairs); head committed stderr has the same
  `54` committed skip notes (7 in group-1 cycle 1, 7 in the retry of group-1 cycle 2, 20 in each of
  the two group-2 runs), with 5 additional skip notes from the interrupted partial cycle-2 attempt
  retained only in the evidence stderr outside the committed stream. Native-sync `8` skip lines per
  side across two rounds (`mutex` and `semaphore` have no `close` case, 4 per side per round) plus 4
  `dispatch.sh: building native-sync-direct helper` lines per side; the long native-sync stderr files
  also carry the helper build/lake output. Machine-fastpath stderr and pinnedPrivateBench stderr are
  empty (0 lines).

## Paired comparison method

Each table row is one exact selection key. For each side, the reported `nsPerOp / p50 / p99 / p999`
cell is the **minimum** of that integer field across all records for that selection key in that side's
raw stream. Distinct keys have two readings per side (the two ABBA rounds); the 4 handoff-dispatch
keys and 8 handoff-matrix keys selected by overlapping command groups have four readings per side.
Base and head selection-key multisets and sequence order are identical for all three paired scenarios
(validated per record); no key exists on only one side. These are per-side minima of printed values,
not ratios and not asserted thresholds; a single reading is not a ratio and no ratio column is used.
`p50Ns`, `p99Ns` and `p999Ns` are nearest-rank percentiles printed by the driver. All rows below name
their measured commit in the column headings.

## Observed paired handoff-dispatch results (`0ec0edb` vs `4dd7281`)

Per-side minima over all records for each exact selection key; values are `nsPerOp / p50 / p99 / p999`
in nanoseconds. Full 140-key paired table:

| arm | path | wakeMode | cap | burst | workers | streams | tail | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| channel | ffi | none | 1 | 1 | 1 | 1 | none | 219 / 161 / 171 / 481 | 216 / 161 / 171 / 471 |
| channel | ffi | none | 1 | 8 | 1 | 1 | none | 1140 / 1072 / 1102 / 5648 | 1160 / 1082 / 1252 / 6580 |
| channel | ffi | none | 8 | 1 | 1 | 1 | none | 214 / 160 / 171 / 471 | 218 / 170 / 171 / 391 |
| channel | ffi | none | 8 | 8 | 1 | 1 | none | 851 / 781 / 811 / 6230 | 838 / 781 / 811 / 4838 |
| channel | ffi | none | 64 | 1 | 1 | 1 | none | 215 / 160 / 181 / 341 | 222 / 161 / 171 / 4236 |
| channel | ffi | none | 64 | 8 | 1 | 1 | none | 840 / 781 / 812 / 5638 | 851 / 782 / 832 / 5058 |
| channel | ffi | none | 256 | 1 | 1 | 1 | none | 214 / 161 / 171 / 420 | 222 / 160 / 171 / 401 |
| channel | ffi | none | 256 | 8 | 1 | 1 | none | 857 / 781 / 941 / 8573 | 849 / 781 / 812 / 7321 |
| mpsc | ffi | none | 1 | 1 | 1 | 1 | none | 271 / 201 / 250 / 521 | 255 / 200 / 271 / 521 |
| mpsc | ffi | none | 1 | 8 | 1 | 1 | none | 1571 / 1492 / 1922 / 7011 | 1573 / 1493 / 1583 / 9584 |
| mpsc | ffi | none | 8 | 1 | 1 | 1 | none | 249 / 200 / 230 / 501 | 249 / 200 / 240 / 431 |
| mpsc | ffi | none | 8 | 8 | 1 | 1 | none | 707 / 651 / 701 / 4737 | 703 / 641 / 871 / 4928 |
| mpsc | ffi | none | 64 | 1 | 1 | 1 | none | 251 / 200 / 231 / 501 | 261 / 200 / 240 / 4217 |
| mpsc | ffi | none | 64 | 8 | 1 | 1 | none | 708 / 651 / 842 / 4677 | 703 / 641 / 781 / 5979 |
| mpsc | ffi | none | 256 | 1 | 1 | 1 | none | 265 / 200 / 240 / 5458 | 266 / 200 / 250 / 4276 |
| mpsc | ffi | none | 256 | 8 | 1 | 1 | none | 710 / 641 / 781 / 8503 | 718 / 651 / 832 / 4697 |
| spsc | ffi | none | 1 | 1 | 1 | 1 | none | 142 / 80 / 101 / 270 | 138 / 80 / 100 / 320 |
| spsc | ffi | none | 1 | 8 | 1 | 1 | none | 302 / 221 / 270 / 561 | 288 / 221 / 241 / 491 |
| spsc | ffi | none | 8 | 1 | 1 | 1 | none | 139 / 80 / 101 / 361 | 138 / 80 / 100 / 390 |
| spsc | ffi | none | 8 | 8 | 1 | 1 | none | 279 / 200 / 221 / 2594 | 276 / 200 / 300 / 2003 |
| spsc | ffi | none | 64 | 1 | 1 | 1 | none | 148 / 80 / 100 / 250 | 137 / 80 / 91 / 280 |
| spsc | ffi | none | 64 | 8 | 1 | 1 | none | 278 / 200 / 271 / 500 | 260 / 200 / 211 / 521 |
| spsc | ffi | none | 256 | 1 | 1 | 1 | none | 145 / 80 / 91 / 321 | 137 / 80 / 91 / 261 |
| spsc | ffi | none | 256 | 8 | 1 | 1 | none | 274 / 200 / 220 / 381 | 269 / 200 / 270 / 2013 |
| channel | public | external | 8 | 1 | 2 | 4 | none | 4904 / 16675 / 35874 / 47772 | 4468 / 14292 / 32760 / 43005 |
| channel | public | external | 8 | 8 | 2 | 4 | close | 26001 / 7221 / 18348 / 22284 | 25835 / 7612 / 21763 / 25128 |
| channel | public | external | 8 | 8 | 2 | 4 | drain | 12478 / 37877 / 146132 / 342330 | 12022 / 37187 / 54723 / 392405 |
| channel | public | external | 8 | 8 | 2 | 4 | none | 6857 / 23556 / 43356 / 49986 | 5546 / 19019 / 34152 / 44818 |
| mpsc | public | external | 8 | 1 | 2 | 4 | none | 9336 / 33852 / 64097 / 70737 | 9210 / 34302 / 63106 / 72560 |
| mpsc | public | external | 8 | 8 | 2 | 4 | close | 24179 / 5458 / 18548 / 25800 | 28500 / 5428 / 19269 / 30006 |
| mpsc | public | external | 8 | 8 | 2 | 4 | drain | 10801 / 40021 / 77457 / 85600 | 10704 / 38479 / 84819 / 100052 |
| mpsc | public | external | 8 | 8 | 2 | 4 | none | 10991 / 40722 / 60391 / 69696 | 11016 / 39771 / 115835 / 128706 |
| spsc | public | external | 8 | 1 | 2 | 4 | none | 8931 / 30005 / 77658 / 114163 | 9025 / 29915 / 61012 / 117578 |
| spsc | public | external | 8 | 8 | 2 | 4 | cancel | 25056 / 4246 / 12569 / 14912 | 26857 / 4427 / 13921 / 18097 |
| spsc | public | external | 8 | 8 | 2 | 4 | close | 25261 / 4236 / 11417 / 15273 | 25659 / 4167 / 13670 / 17406 |
| spsc | public | external | 8 | 8 | 2 | 4 | drain | 11317 / 32520 / 58689 / 338924 | 11777 / 33220 / 60732 / 287416 |
| spsc | public | external | 8 | 8 | 2 | 4 | none | 13141 / 37798 / 65159 / 304953 | 12759 / 36956 / 64428 / 319986 |
| channel | public | native-poll | 8 | 1 | 2 | 4 | none | 7891 / 18338 / 58729 / 62384 | 7253 / 16185 / 168005 / 174234 |
| mpsc | public | native-poll | 8 | 1 | 2 | 4 | none | 9960 / 35224 / 64108 / 71108 | 9998 / 35364 / 76646 / 94553 |
| spsc | public | native-poll | 8 | 1 | 2 | 4 | none | 7348 / 22975 / 54542 / 89927 | 6981 / 22114 / 58479 / 117829 |
| channel | public | scheduler | 1 | 1 | 1 | 1 | none | 9291 / 8643 / 17296 / 26671 | 7228 / 6680 / 12399 / 22645 |
| channel | public | scheduler | 8 | 1 | 1 | 1 | none | 9515 / 8493 / 21363 / 27662 | 7375 / 6650 / 17627 / 23386 |
| channel | public | scheduler | 8 | 1 | 2 | 4 | none | 8030 / 28373 / 56396 / 57858 | 6596 / 17347 / 86952 / 105450 |
| channel | public | scheduler | 8 | 8 | 2 | 4 | close | 4732 / 3766 / 16065 / 18799 | 4968 / 4076 / 17246 / 24046 |
| channel | public | scheduler | 8 | 8 | 2 | 4 | drain | 10552 / 29004 / 66761 / 242438 | 10254 / 28814 / 62334 / 338493 |
| channel | public | scheduler | 8 | 8 | 2 | 4 | none | 8861 / 27491 / 80272 / 97588 | 7571 / 15594 / 77218 / 100512 |
| channel | public | scheduler | 64 | 1 | 1 | 1 | none | 9029 / 8442 / 14382 / 26100 | 7258 / 6670 / 15493 / 22604 |
| channel | public | scheduler | 64 | 1 | 1 | 4 | none | 9607 / 35865 / 51749 / 57137 | 7423 / 27491 / 42725 / 45639 |
| channel | public | scheduler | 64 | 1 | 1 | 16 | none | 10360 / 156608 / 169677 / 183979 | 7914 / 116717 / 127453 / 142837 |
| channel | public | scheduler | 64 | 1 | 2 | 1 | none | 12303 / 11457 / 23435 / 40582 | 10717 / 9695 / 20411 / 29965 |
| channel | public | scheduler | 64 | 1 | 2 | 4 | none | 7244 / 13150 / 114303 / 333916 | 6631 / 12519 / 142096 / 155676 |
| channel | public | scheduler | 64 | 1 | 2 | 16 | none | 8812 / 108675 / 222467 / 269539 | 7314 / 72861 / 229458 / 267065 |
| channel | public | scheduler | 64 | 1 | 4 | 1 | none | 13546 / 13461 / 24827 / 37377 | 11588 / 9564 / 28062 / 45789 |
| channel | public | scheduler | 64 | 1 | 4 | 4 | none | 6577 / 22844 / 62685 / 81895 | 6149 / 20091 / 54703 / 59760 |
| channel | public | scheduler | 64 | 1 | 4 | 16 | none | 7706 / 103948 / 200674 / 274426 | 7665 / 97288 / 215256 / 229458 |
| channel | public | scheduler | 64 | 8 | 1 | 1 | none | 12245 / 11548 / 23025 / 30686 | 10009 / 9274 / 19520 / 29355 |
| channel | public | scheduler | 64 | 8 | 1 | 4 | none | 12242 / 46390 / 63155 / 67242 | 10267 / 38669 / 51679 / 56566 |
| channel | public | scheduler | 64 | 8 | 1 | 16 | none | 13081 / 197570 / 225051 / 225702 | 10622 / 159812 / 176127 / 183808 |
| channel | public | scheduler | 64 | 8 | 2 | 1 | none | 13583 / 12809 / 22875 / 33691 | 12167 / 11117 / 21242 / 22073 |
| channel | public | scheduler | 64 | 8 | 2 | 4 | none | 9187 / 31878 / 71118 / 85740 | 7108 / 11697 / 53742 / 69656 |
| channel | public | scheduler | 64 | 8 | 2 | 16 | none | 9849 / 112470 / 392204 / 392936 | 8241 / 93252 / 241586 / 264811 |
| channel | public | scheduler | 64 | 8 | 4 | 1 | none | 18475 / 17757 / 26099 / 33110 | 16410 / 14713 / 30747 / 44237 |
| channel | public | scheduler | 64 | 8 | 4 | 4 | none | 6953 / 23526 / 54372 / 58229 | 6777 / 22444 / 57177 / 59731 |
| channel | public | scheduler | 64 | 8 | 4 | 16 | none | 7409 / 106983 / 182227 / 255197 | 8120 / 101103 / 209568 / 246184 |
| channel | public | scheduler | 256 | 1 | 1 | 1 | none | 9774 / 8884 / 17987 / 27532 | 7193 / 6620 / 13650 / 23786 |
| home | public | scheduler | 1 | 1 | 1 | 1 | none | 15222 / 14402 / 23586 / 52109 | 14307 / 13140 / 25339 / 50767 |
| home | public | scheduler | 8 | 1 | 1 | 1 | none | 15395 / 14462 / 21453 / 55874 | 14127 / 12939 / 25358 / 51809 |
| home | public | scheduler | 8 | 1 | 2 | 4 | none | 14723 / 55294 / 80983 / 84428 | 13762 / 25899 / 695866 / 1387295 |
| home | public | scheduler | 8 | 8 | 2 | 4 | close | 121459 / 438635 / 699652 / 706843 | 112610 / 418845 / 726332 / 734744 |
| home | public | scheduler | 8 | 8 | 2 | 4 | none | 105392 / 370603 / 459166 / 518868 | 104980 / 207465 / 523925 / 575193 |
| home | public | scheduler | 64 | 1 | 1 | 1 | none | 15159 / 14252 / 22394 / 52629 | 13809 / 13039 / 22574 / 48363 |
| home | public | scheduler | 64 | 1 | 1 | 4 | none | 15832 / 59880 / 79710 / 84868 | 14771 / 55684 / 71708 / 79640 |
| home | public | scheduler | 64 | 1 | 1 | 16 | none | 19201 / 280746 / 299595 / 299704 | 19603 / 285153 / 302058 / 303880 |
| home | public | scheduler | 64 | 1 | 2 | 1 | none | 19449 / 17327 / 32619 / 62915 | 16664 / 15313 / 26190 / 58219 |
| home | public | scheduler | 64 | 1 | 2 | 4 | none | 13734 / 25188 / 74043 / 1439883 | 13501 / 24978 / 76115 / 89987 |
| home | public | scheduler | 64 | 1 | 2 | 16 | none | 18756 / 35174 / 2705722 / 3206753 | 19065 / 121264 / 2948212 / 3252273 |
| home | public | scheduler | 64 | 1 | 4 | 1 | none | 19545 / 18088 / 34792 / 61613 | 17700 / 15804 / 33461 / 58018 |
| home | public | scheduler | 64 | 1 | 4 | 4 | none | 12838 / 45529 / 95365 / 97718 | 12770 / 46190 / 91288 / 100152 |
| home | public | scheduler | 64 | 1 | 4 | 16 | none | 17913 / 53621 / 2611260 / 3041392 | 20573 / 63246 / 2844241 / 3560778 |
| home | public | scheduler | 64 | 8 | 1 | 1 | none | 114155 / 111229 / 139662 / 151540 | 103123 / 101394 / 117629 / 144539 |
| home | public | scheduler | 64 | 8 | 1 | 4 | none | 120450 / 478887 / 517995 / 518176 | 111313 / 441600 / 476743 / 478225 |
| home | public | scheduler | 64 | 8 | 1 | 16 | none | 139924 / 2204763 / 2280850 / 2284596 | 142288 / 2255182 / 2316972 / 2325345 |
| home | public | scheduler | 64 | 8 | 2 | 1 | none | 146920 / 145761 / 170098 / 197459 | 129686 / 127984 / 144328 / 172552 |
| home | public | scheduler | 64 | 8 | 2 | 4 | none | 103100 / 205181 / 284591 / 10644314 | 102882 / 202396 / 499238 / 522803 |
| home | public | scheduler | 64 | 8 | 2 | 16 | none | 136657 / 279384 / 21697050 / 24740154 | 133270 / 258422 / 21428629 / 23994121 |
| home | public | scheduler | 64 | 8 | 4 | 1 | none | 149094 / 146903 / 173774 / 212953 | 132692 / 129907 / 180944 / 227074 |
| home | public | scheduler | 64 | 8 | 4 | 4 | none | 94781 / 368419 / 500579 / 534441 | 115573 / 307396 / 427388 / 16410529 |
| home | public | scheduler | 64 | 8 | 4 | 16 | none | 139129 / 522433 / 17975894 / 24175047 | 136070 / 388089 / 20517848 / 22026386 |
| home | public | scheduler | 256 | 1 | 1 | 1 | none | 15288 / 14291 / 28714 / 54322 | 14356 / 13360 / 25749 / 51448 |
| mpsc | public | scheduler | 1 | 1 | 1 | 1 | none | 11272 / 10456 / 25309 / 39019 | 11019 / 9965 / 23816 / 42594 |
| mpsc | public | scheduler | 8 | 1 | 1 | 1 | none | 11263 / 10456 / 24367 / 38959 | 10803 / 9925 / 17406 / 39530 |
| mpsc | public | scheduler | 8 | 1 | 2 | 4 | none | 9494 / 34162 / 55254 / 59420 | 8953 / 32700 / 57287 / 78700 |
| mpsc | public | scheduler | 8 | 8 | 2 | 4 | close | 3907 / 4097 / 18489 / 20451 | 4080 / 3064 / 10175 / 22384 |
| mpsc | public | scheduler | 8 | 8 | 2 | 4 | drain | 10130 / 37917 / 59100 / 69396 | 9811 / 36385 / 54973 / 56867 |
| mpsc | public | scheduler | 8 | 8 | 2 | 4 | none | 10034 / 37357 / 55684 / 59049 | 10077 / 37387 / 55935 / 62996 |
| mpsc | public | scheduler | 64 | 1 | 1 | 1 | none | 11190 / 10456 / 18749 / 39129 | 10714 / 9995 / 18038 / 39060 |
| mpsc | public | scheduler | 64 | 1 | 1 | 4 | none | 11680 / 43696 / 63576 / 66211 | 10914 / 40862 / 55203 / 57698 |
| mpsc | public | scheduler | 64 | 1 | 1 | 16 | none | 11997 / 179141 / 193703 / 195296 | 11205 / 167544 / 182937 / 183017 |
| mpsc | public | scheduler | 64 | 1 | 2 | 1 | none | 14398 / 13100 / 23416 / 57127 | 14613 / 13290 / 22214 / 48394 |
| mpsc | public | scheduler | 64 | 1 | 2 | 4 | none | 9359 / 34172 / 52710 / 56426 | 9043 / 33641 / 55514 / 68343 |
| mpsc | public | scheduler | 64 | 1 | 2 | 16 | none | 10911 / 159953 / 211110 / 217119 | 10116 / 143528 / 175766 / 188426 |
| mpsc | public | scheduler | 64 | 1 | 4 | 1 | none | 22415 / 21092 / 36375 / 63476 | 17678 / 15955 / 27562 / 56636 |
| mpsc | public | scheduler | 64 | 1 | 4 | 4 | none | 7930 / 26290 / 61964 / 74914 | 8612 / 27291 / 61313 / 86852 |
| mpsc | public | scheduler | 64 | 1 | 4 | 16 | none | 9374 / 125550 / 205272 / 213724 | 8797 / 122285 / 189988 / 196628 |
| mpsc | public | scheduler | 64 | 8 | 1 | 1 | none | 13981 / 13220 / 21332 / 43886 | 13378 / 12619 / 20642 / 41002 |
| mpsc | public | scheduler | 64 | 8 | 1 | 4 | none | 14393 / 54212 / 75946 / 81965 | 13625 / 51879 / 62394 / 62505 |
| mpsc | public | scheduler | 64 | 8 | 1 | 16 | none | 15061 / 227184 / 246264 / 246283 | 14129 / 212593 / 234315 / 234706 |
| mpsc | public | scheduler | 64 | 8 | 2 | 1 | none | 15134 / 13320 / 29655 / 48934 | 15199 / 13601 / 24908 / 51818 |
| mpsc | public | scheduler | 64 | 8 | 2 | 4 | none | 11093 / 38288 / 79871 / 94694 | 10439 / 37387 / 67423 / 75224 |
| mpsc | public | scheduler | 64 | 8 | 2 | 16 | none | 11413 / 166753 / 215147 / 223509 | 10767 / 158340 / 203498 / 206924 |
| mpsc | public | scheduler | 64 | 8 | 4 | 1 | none | 21107 / 19600 / 42875 / 56105 | 19639 / 18077 / 34492 / 62885 |
| mpsc | public | scheduler | 64 | 8 | 4 | 4 | none | 8477 / 28023 / 59670 / 80332 | 9017 / 27102 / 63336 / 114563 |
| mpsc | public | scheduler | 64 | 8 | 4 | 16 | none | 9264 / 129707 / 183087 / 194715 | 8827 / 122887 / 174215 / 184270 |
| mpsc | public | scheduler | 256 | 1 | 1 | 1 | none | 11168 / 10466 / 17617 / 40572 | 11297 / 10015 / 25148 / 45298 |
| spsc | public | scheduler | 1 | 1 | 1 | 1 | none | 10735 / 9675 / 15744 / 36265 | 10478 / 9405 / 19369 / 36486 |
| spsc | public | scheduler | 8 | 1 | 1 | 1 | none | 10694 / 9635 / 17397 / 36625 | 10407 / 9314 / 18108 / 36886 |
| spsc | public | scheduler | 8 | 1 | 2 | 4 | none | 7190 / 23776 / 56156 / 96146 | 7182 / 22094 / 59230 / 76426 |
| spsc | public | scheduler | 8 | 8 | 2 | 4 | cancel | 3927 / 3365 / 6150 / 12098 | 3853 / 2614 / 12078 / 13911 |
| spsc | public | scheduler | 8 | 8 | 2 | 4 | close | 3862 / 3425 / 11408 / 19990 | 3966 / 3525 / 12820 / 14662 |
| spsc | public | scheduler | 8 | 8 | 2 | 4 | drain | 10819 / 29645 / 64167 / 344733 | 10697 / 29024 / 62094 / 253625 |
| spsc | public | scheduler | 8 | 8 | 2 | 4 | none | 11905 / 33170 / 76606 / 346275 | 10821 / 30246 / 74012 / 355039 |
| spsc | public | scheduler | 64 | 1 | 1 | 1 | none | 10846 / 9775 / 16234 / 37667 | 10536 / 9364 / 16856 / 36755 |
| spsc | public | scheduler | 64 | 1 | 1 | 4 | none | 11010 / 40081 / 68974 / 79981 | 11229 / 40912 / 68284 / 81864 |
| spsc | public | scheduler | 64 | 1 | 1 | 16 | none | 11377 / 159862 / 180053 / 202798 | 10970 / 156478 / 172461 / 185330 |
| spsc | public | scheduler | 64 | 1 | 2 | 1 | none | 12856 / 11988 / 21983 / 53160 | 12948 / 11687 / 19810 / 53601 |
| spsc | public | scheduler | 64 | 1 | 2 | 4 | none | 7356 / 22805 / 56356 / 105861 | 7047 / 22213 / 57056 / 122076 |
| spsc | public | scheduler | 64 | 1 | 2 | 16 | none | 8115 / 107994 / 138109 / 142476 | 8085 / 104789 / 154784 / 157298 |
| spsc | public | scheduler | 64 | 1 | 4 | 1 | none | 16800 / 14863 / 31318 / 50106 | 15501 / 14272 / 26039 / 54793 |
| spsc | public | scheduler | 64 | 1 | 4 | 4 | none | 5170 / 16775 / 45158 / 68644 | 6071 / 18738 / 43436 / 57367 |
| spsc | public | scheduler | 64 | 1 | 4 | 16 | none | 5901 / 74203 / 130047 / 134755 | 5652 / 69806 / 120743 / 137098 |
| spsc | public | scheduler | 64 | 8 | 1 | 1 | none | 16115 / 13971 / 22624 / 42154 | 15816 / 13681 / 24737 / 41332 |
| spsc | public | scheduler | 64 | 8 | 1 | 4 | none | 16213 / 57477 / 112761 / 213574 | 15800 / 55404 / 125000 / 218240 |
| spsc | public | scheduler | 64 | 8 | 1 | 16 | none | 16432 / 229778 / 279224 / 280315 | 16581 / 226904 / 279133 / 279383 |
| spsc | public | scheduler | 64 | 8 | 2 | 1 | none | 17414 / 16515 / 27943 / 67352 | 18183 / 17186 / 27162 / 64158 |
| spsc | public | scheduler | 64 | 8 | 2 | 4 | none | 11186 / 32720 / 76356 / 219913 | 10912 / 30336 / 66842 / 354297 |
| spsc | public | scheduler | 64 | 8 | 2 | 16 | none | 11948 / 137058 / 266445 / 333336 | 12385 / 143518 / 336830 / 339204 |
| spsc | public | scheduler | 64 | 8 | 4 | 1 | none | 20706 / 18408 / 37958 / 65520 | 20272 / 18228 / 39560 / 52039 |
| spsc | public | scheduler | 64 | 8 | 4 | 4 | none | 6958 / 20301 / 55314 / 82025 | 7199 / 21944 / 61483 / 83607 |
| spsc | public | scheduler | 64 | 8 | 4 | 16 | none | 10226 / 96697 / 319134 / 356891 | 9319 / 86361 / 295148 / 313575 |
| spsc | public | scheduler | 256 | 1 | 1 | 1 | none | 10985 / 9785 / 16775 / 38328 | 10316 / 9264 / 14983 / 34572 |

On these paired minima, head `4dd7281` has a lower `nsPerOp` on 101 of 140 keys (1 equal, 38 higher),
lower `p50Ns` on 99 keys (14 equal, 27 higher) and lower `p99Ns` on 73 keys (5 equal, 62 higher).
No threshold or cross-invocation ratio is claimed.

## Observed paired handoff-matrix results (`0ec0edb` vs `4dd7281`)

Per-side minima over all records for each exact selection key; values are `nsPerOp / p50 / p99 / p999`
in nanoseconds. Full 267-key paired table:

| route | handoff | cap | burst | workers | streams | contention | tail | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| external | inline | 8 | 1 | 2 | 1 | 0 | none | 5150 / 4446 / 14221 / 38298 | 4952 / 4096 / 14581 / 40091 |
| external | inline | 8 | 1 | 2 | 1 | 1 | none | 19633 / 18518 / 30827 / 48513 | 19047 / 17836 / 30076 / 53842 |
| external | inline | 8 | 1 | 2 | 4 | 0 | none | 5596 / 18709 / 57468 / 65660 | 5159 / 17236 / 58015 / 62963 |
| external | inline | 8 | 1 | 2 | 4 | 1 | none | 19970 / 75765 / 109988 / 126733 | 19829 / 74500 / 126152 / 140133 |
| external | inline | 8 | 1 | 4 | 1 | 0 | none | 5374 / 4447 / 14893 / 52449 | 5227 / 4156 / 16305 / 51897 |
| external | inline | 8 | 1 | 4 | 1 | 1 | none | 20442 / 18738 / 30316 / 60312 | 18741 / 17817 / 29285 / 55374 |
| external | inline | 8 | 1 | 4 | 4 | 0 | none | 5519 / 18638 / 36205 / 42685 | 5239 / 17217 / 51639 / 64938 |
| external | inline | 8 | 1 | 4 | 4 | 1 | none | 19731 / 74974 / 98209 / 120483 | 18995 / 72420 / 119482 / 122086 |
| external | inline | 8 | 8 | 2 | 1 | 0 | none | 34156 / 32479 / 50116 / 87233 | 31083 / 29835 / 42555 / 75645 |
| external | inline | 8 | 8 | 2 | 1 | 1 | none | 48169 / 46350 / 62145 / 82796 | 45225 / 43575 / 57377 / 101264 |
| external | inline | 8 | 8 | 2 | 4 | 0 | none | 34963 / 133543 / 199113 / 205001 | 31857 / 122020 / 162787 / 170338 |
| external | inline | 8 | 8 | 2 | 4 | 1 | none | 48960 / 189678 / 216299 / 234908 | 45833 / 177632 / 244822 / 255559 |
| external | inline | 8 | 8 | 4 | 1 | 0 | none | 34728 / 32500 / 50067 / 140403 | 32115 / 29724 / 42174 / 126311 |
| external | inline | 8 | 8 | 4 | 1 | 1 | none | 48106 / 46641 / 57758 / 99742 | 46637 / 44656 / 59621 / 94012 |
| external | inline | 8 | 8 | 4 | 4 | 0 | none | 34787 / 132952 / 189809 / 199814 | 32067 / 122726 / 183289 / 208226 |
| external | inline | 8 | 8 | 4 | 4 | 1 | none | 49212 / 190189 / 234256 / 255479 | 46101 / 178924 / 213877 / 244442 |
| external | inline | 64 | 1 | 2 | 1 | 0 | none | 5193 / 4427 / 15884 / 42104 | 5330 / 4337 / 14362 / 38268 |
| external | inline | 64 | 1 | 2 | 1 | 1 | none | 19577 / 18528 / 29816 / 52480 | 19253 / 17816 / 26170 / 84428 |
| external | inline | 64 | 1 | 2 | 4 | 0 | none | 5575 / 18779 / 64708 / 69135 | 4977 / 17177 / 50987 / 54503 |
| external | inline | 64 | 1 | 2 | 4 | 1 | none | 20117 / 75896 / 126832 / 146352 | 19471 / 72430 / 112046 / 120709 |
| external | inline | 64 | 1 | 4 | 1 | 0 | none | 5668 / 4437 / 14602 / 74353 | 4970 / 4116 / 18588 / 48804 |
| external | inline | 64 | 1 | 4 | 1 | 1 | none | 20002 / 18619 / 30507 / 114213 | 19300 / 17756 / 26320 / 82242 |
| external | inline | 64 | 1 | 4 | 4 | 0 | none | 5674 / 18598 / 39991 / 100132 | 5842 / 17397 / 36155 / 73842 |
| external | inline | 64 | 1 | 4 | 4 | 1 | none | 19869 / 75976 / 99762 / 133343 | 19203 / 72450 / 110918 / 124289 |
| external | inline | 64 | 8 | 2 | 1 | 0 | none | 34181 / 32580 / 47382 / 80803 | 31055 / 29875 / 39430 / 76036 |
| external | inline | 64 | 8 | 2 | 1 | 1 | none | 48294 / 46561 / 56887 / 94574 | 44988 / 43466 / 58569 / 92250 |
| external | inline | 64 | 8 | 2 | 4 | 0 | none | 34691 / 133473 / 201637 / 214306 | 31824 / 122165 / 163929 / 180374 |
| external | inline | 64 | 8 | 2 | 4 | 1 | none | 49530 / 193464 / 245854 / 257362 | 46098 / 179152 / 215710 / 251943 |
| external | inline | 64 | 8 | 4 | 1 | 0 | none | 35108 / 32810 / 46731 / 115425 | 31551 / 29755 / 43616 / 125375 |
| external | inline | 64 | 8 | 4 | 1 | 1 | none | 48552 / 47142 / 59090 / 88875 | 45850 / 43536 / 59608 / 182510 |
| external | inline | 64 | 8 | 4 | 4 | 0 | none | 34688 / 134244 / 185933 / 195087 | 32272 / 122311 / 258842 / 275419 |
| external | inline | 64 | 8 | 4 | 4 | 1 | none | 49315 / 192042 / 233145 / 249329 | 46379 / 179142 / 246375 / 259043 |
| external | mpsc | 8 | 1 | 2 | 1 | 0 | close | 24837 / 2564 / 5358 / 19378 | 23304 / 2544 / 19439 / 21041 |
| external | mpsc | 8 | 1 | 2 | 1 | 0 | drain | 15624 / 12879 / 67200 / 78427 | 15916 / 13179 / 64856 / 103223 |
| external | mpsc | 8 | 1 | 2 | 1 | 0 | none | 14330 / 12820 / 29394 / 64598 | 13974 / 12660 / 30756 / 65259 |
| external | mpsc | 8 | 1 | 2 | 1 | 1 | none | 28531 / 26851 / 42314 / 87513 | 28359 / 26579 / 52930 / 96076 |
| external | mpsc | 8 | 1 | 2 | 4 | 0 | none | 9016 / 32820 / 65199 / 70407 | 9227 / 33240 / 91068 / 92140 |
| external | mpsc | 8 | 1 | 2 | 4 | 1 | none | 22832 / 87603 / 130178 / 137399 | 22184 / 84158 / 127905 / 149361 |
| external | mpsc | 8 | 1 | 4 | 1 | 0 | none | 15280 / 13871 / 24687 / 58980 | 16770 / 15033 / 37637 / 55184 |
| external | mpsc | 8 | 1 | 4 | 1 | 1 | none | 31269 / 27382 / 61664 / 98961 | 35338 / 30526 / 82595 / 91239 |
| external | mpsc | 8 | 1 | 4 | 4 | 0 | none | 10069 / 37206 / 80222 / 85871 | 11371 / 36725 / 91239 / 124529 |
| external | mpsc | 8 | 1 | 4 | 4 | 1 | none | 26156 / 100363 / 146433 / 159312 | 25564 / 98189 / 144569 / 164690 |
| external | mpsc | 8 | 8 | 2 | 1 | 0 | none | 15493 / 13921 / 31167 / 70798 | 14935 / 13410 / 27141 / 62435 |
| external | mpsc | 8 | 8 | 2 | 1 | 1 | none | 30049 / 28063 / 55124 / 92420 | 29598 / 27560 / 51907 / 88531 |
| external | mpsc | 8 | 8 | 2 | 4 | 0 | none | 10515 / 38890 / 69536 / 79000 | 10723 / 37897 / 68731 / 73509 |
| external | mpsc | 8 | 8 | 2 | 4 | 1 | none | 24696 / 95385 / 138341 / 147324 | 23710 / 90734 / 136592 / 156221 |
| external | mpsc | 8 | 8 | 4 | 1 | 0 | none | 17268 / 16034 / 25859 / 65980 | 18039 / 16264 / 31868 / 65449 |
| external | mpsc | 8 | 8 | 4 | 1 | 1 | none | 34602 / 29565 / 65890 / 86411 | 32769 / 29365 / 64137 / 92931 |
| external | mpsc | 8 | 8 | 4 | 4 | 0 | none | 11371 / 41403 / 91309 / 110599 | 10985 / 40240 / 80172 / 97884 |
| external | mpsc | 8 | 8 | 4 | 4 | 1 | none | 25421 / 96056 / 149387 / 171481 | 24636 / 94944 / 142616 / 162357 |
| external | mpsc | 64 | 1 | 2 | 1 | 0 | none | 13989 / 12779 / 24747 / 70377 | 13958 / 12669 / 29534 / 55312 |
| external | mpsc | 64 | 1 | 2 | 1 | 1 | none | 29273 / 26961 / 54543 / 101534 | 28702 / 26610 / 53341 / 92931 |
| external | mpsc | 64 | 1 | 2 | 4 | 0 | none | 9399 / 33631 / 94714 / 138932 | 8814 / 32608 / 58899 / 64228 |
| external | mpsc | 64 | 1 | 2 | 4 | 1 | none | 22550 / 87173 / 126733 / 132552 | 22470 / 86448 / 119722 / 138030 |
| external | mpsc | 64 | 1 | 4 | 1 | 0 | none | 15188 / 13991 / 26060 / 52881 | 15541 / 14191 / 34152 / 42783 |
| external | mpsc | 64 | 1 | 4 | 1 | 1 | none | 33153 / 29975 / 68555 / 71539 | 35194 / 30635 / 75281 / 95060 |
| external | mpsc | 64 | 1 | 4 | 4 | 0 | none | 11177 / 42574 / 79792 / 96527 | 11114 / 41041 / 77088 / 90798 |
| external | mpsc | 64 | 1 | 4 | 4 | 1 | none | 24059 / 92992 / 142457 / 159613 | 23205 / 90217 / 155136 / 155466 |
| external | mpsc | 64 | 8 | 2 | 1 | 0 | none | 15714 / 13911 / 38018 / 74513 | 14994 / 13740 / 25299 / 67613 |
| external | mpsc | 64 | 8 | 2 | 1 | 1 | none | 30097 / 28303 / 56145 / 98830 | 29506 / 27642 / 47552 / 89677 |
| external | mpsc | 64 | 8 | 2 | 4 | 0 | none | 11004 / 40141 / 68114 / 74243 | 10536 / 39440 / 76506 / 84408 |
| external | mpsc | 64 | 8 | 2 | 4 | 1 | none | 24426 / 91939 / 128025 / 138691 | 23841 / 91746 / 127834 / 138140 |
| external | mpsc | 64 | 8 | 4 | 1 | 0 | none | 17982 / 15454 / 53581 / 78539 | 17708 / 16224 / 28884 / 60412 |
| external | mpsc | 64 | 8 | 4 | 1 | 1 | none | 33044 / 29195 / 69546 / 90157 | 33729 / 31058 / 48974 / 84358 |
| external | mpsc | 64 | 8 | 4 | 4 | 0 | none | 13351 / 49725 / 82405 / 120954 | 13474 / 49515 / 107389 / 117955 |
| external | mpsc | 64 | 8 | 4 | 4 | 1 | none | 25716 / 98790 / 134074 / 155096 | 24581 / 94294 / 137689 / 161826 |
| external | spsc | 8 | 1 | 2 | 1 | 0 | cancel | 25028 / 1933 / 4066 / 17416 | 26907 / 1973 / 7902 / 18347 |
| external | spsc | 8 | 1 | 2 | 1 | 0 | close | 28043 / 1893 / 9494 / 13861 | 27394 / 1893 / 8483 / 14011 |
| external | spsc | 8 | 1 | 2 | 1 | 0 | drain | 16557 / 14151 / 36214 / 70505 | 17189 / 13820 / 65147 / 144063 |
| external | spsc | 8 | 1 | 2 | 1 | 0 | none | 15932 / 13921 / 29675 / 59651 | 16089 / 13581 / 31226 / 101500 |
| external | spsc | 8 | 1 | 2 | 1 | 1 | none | 29081 / 26500 / 56246 / 102225 | 28816 / 25758 / 57525 / 129812 |
| external | spsc | 8 | 1 | 2 | 4 | 0 | none | 8894 / 30015 / 60241 / 110638 | 8828 / 28934 / 74483 / 88264 |
| external | spsc | 8 | 1 | 2 | 4 | 1 | none | 22175 / 82074 / 110679 / 155066 | 21088 / 78710 / 112571 / 118590 |
| external | spsc | 8 | 1 | 4 | 1 | 0 | none | 16025 / 14462 / 33410 / 60632 | 15898 / 14763 / 27371 / 63086 |
| external | spsc | 8 | 1 | 4 | 1 | 1 | none | 33607 / 30086 / 57517 / 83417 | 30955 / 27692 / 48073 / 90608 |
| external | spsc | 8 | 1 | 4 | 4 | 0 | none | 9879 / 31788 / 71148 / 76877 | 10776 / 38238 / 74813 / 90858 |
| external | spsc | 8 | 1 | 4 | 4 | 1 | none | 23819 / 89275 / 123628 / 142656 | 24593 / 93763 / 142396 / 150078 |
| external | spsc | 8 | 8 | 2 | 1 | 0 | none | 17702 / 16085 / 28684 / 62064 | 18510 / 16135 / 53992 / 113663 |
| external | spsc | 8 | 8 | 2 | 1 | 1 | none | 29087 / 27502 / 46991 / 70367 | 29754 / 27520 / 50135 / 78089 |
| external | spsc | 8 | 8 | 2 | 4 | 0 | none | 12885 / 38428 / 86732 / 370062 | 12357 / 37116 / 85817 / 364700 |
| external | spsc | 8 | 8 | 2 | 4 | 1 | none | 26429 / 92981 / 114414 / 303411 | 25738 / 89436 / 132602 / 388600 |
| external | spsc | 8 | 8 | 4 | 1 | 0 | none | 20480 / 18959 / 35284 / 63837 | 22502 / 18697 / 59370 / 91780 |
| external | spsc | 8 | 8 | 4 | 1 | 1 | none | 34846 / 30617 / 67663 / 79661 | 36660 / 31759 / 89743 / 109882 |
| external | spsc | 8 | 8 | 4 | 4 | 0 | none | 14126 / 39930 / 119773 / 163458 | 12577 / 40391 / 62786 / 65199 |
| external | spsc | 8 | 8 | 4 | 4 | 1 | none | 27441 / 95806 / 139462 / 168256 | 26206 / 92651 / 126071 / 143027 |
| external | spsc | 64 | 1 | 2 | 1 | 0 | none | 16474 / 14151 / 41893 / 67984 | 15917 / 13450 / 28163 / 93108 |
| external | spsc | 64 | 1 | 2 | 1 | 1 | none | 28596 / 26250 / 40221 / 174756 | 28321 / 25949 / 58980 / 92858 |
| external | spsc | 64 | 1 | 2 | 4 | 0 | none | 8564 / 30165 / 50346 / 107274 | 8391 / 27941 / 94380 / 107740 |
| external | spsc | 64 | 1 | 2 | 4 | 1 | none | 21676 / 80813 / 111991 / 151891 | 21593 / 79888 / 114895 / 134024 |
| external | spsc | 64 | 1 | 4 | 1 | 0 | none | 16290 / 14462 / 42304 / 57537 | 15904 / 14302 / 32279 / 59821 |
| external | spsc | 64 | 1 | 4 | 1 | 1 | none | 35022 / 29675 / 72360 / 78038 | 34989 / 32057 / 78620 / 91279 |
| external | spsc | 64 | 1 | 4 | 4 | 0 | none | 9934 / 31849 / 54613 / 79571 | 10841 / 37565 / 84458 / 116142 |
| external | spsc | 64 | 1 | 4 | 4 | 1 | none | 22037 / 83808 / 133213 / 138401 | 25424 / 93853 / 135831 / 183900 |
| external | spsc | 64 | 8 | 2 | 1 | 0 | none | 18247 / 16235 / 42515 / 70137 | 17400 / 15864 / 26560 / 73241 |
| external | spsc | 64 | 8 | 2 | 1 | 1 | none | 29662 / 27592 / 57607 / 66582 | 29412 / 27001 / 71115 / 80529 |
| external | spsc | 64 | 8 | 2 | 4 | 0 | none | 12678 / 37998 / 64979 / 301939 | 12538 / 36396 / 116682 / 177290 |
| external | spsc | 64 | 8 | 2 | 4 | 1 | none | 25021 / 89325 / 116457 / 378335 | 24997 / 90184 / 113162 / 392120 |
| external | spsc | 64 | 8 | 4 | 1 | 0 | none | 21846 / 18488 / 36996 / 69456 | 21196 / 18368 / 54733 / 99251 |
| external | spsc | 64 | 8 | 4 | 1 | 1 | none | 32875 / 29465 / 57377 / 78129 | 35352 / 33881 / 78660 / 100263 |
| external | spsc | 64 | 8 | 4 | 4 | 0 | none | 13149 / 38219 / 74503 / 92911 | 13571 / 38558 / 57237 / 86542 |
| external | spsc | 64 | 8 | 4 | 4 | 1 | none | 28358 / 94994 / 122636 / 131710 | 28373 / 91756 / 136688 / 145481 |
| pinned-to-shared | inline | 8 | 1 | 2 | 1 | 0 | none | 1248 / 181 / 2303 / 4998 | 1153 / 190 / 2383 / 4727 |
| pinned-to-shared | inline | 8 | 1 | 2 | 1 | 1 | none | 2212 / 1402 / 6770 / 13691 | 2378 / 1412 / 9083 / 13550 |
| pinned-to-shared | inline | 8 | 1 | 2 | 4 | 0 | none | 1316 / 171 / 1141 / 4226 | 1122 / 171 / 1292 / 4897 |
| pinned-to-shared | inline | 8 | 1 | 2 | 4 | 1 | none | 1999 / 591 / 3485 / 12549 | 2058 / 581 / 3796 / 7481 |
| pinned-to-shared | inline | 8 | 1 | 4 | 1 | 0 | none | 1199 / 181 / 2384 / 5679 | 1248 / 191 / 2424 / 6991 |
| pinned-to-shared | inline | 8 | 1 | 4 | 1 | 1 | none | 3142 / 2133 / 11006 / 18388 | 3264 / 2133 / 10516 / 11928 |
| pinned-to-shared | inline | 8 | 1 | 4 | 4 | 0 | none | 1225 / 180 / 1181 / 4767 | 1239 / 180 / 1272 / 4778 |
| pinned-to-shared | inline | 8 | 1 | 4 | 4 | 1 | none | 3460 / 1933 / 8704 / 22113 | 3901 / 1943 / 11868 / 18147 |
| pinned-to-shared | inline | 8 | 8 | 2 | 1 | 0 | none | 2146 / 1402 / 2544 / 5889 | 2169 / 1412 / 2694 / 7852 |
| pinned-to-shared | inline | 8 | 8 | 2 | 1 | 1 | none | 3436 / 2514 / 7982 / 11698 | 3373 / 2523 / 8764 / 11638 |
| pinned-to-shared | inline | 8 | 8 | 2 | 4 | 0 | none | 1734 / 401 / 1602 / 4978 | 1891 / 401 / 1583 / 5738 |
| pinned-to-shared | inline | 8 | 8 | 2 | 4 | 1 | none | 2755 / 1543 / 4077 / 11247 | 2823 / 1022 / 3976 / 11107 |
| pinned-to-shared | inline | 8 | 8 | 4 | 1 | 0 | none | 2321 / 1392 / 2694 / 9895 | 2914 / 1342 / 6900 / 38187 |
| pinned-to-shared | inline | 8 | 8 | 4 | 1 | 1 | none | 5064 / 3736 / 9996 / 18288 | 5118 / 3616 / 14051 / 41833 |
| pinned-to-shared | inline | 8 | 8 | 4 | 4 | 0 | none | 2139 / 430 / 2684 / 9244 | 2248 / 410 / 2824 / 5899 |
| pinned-to-shared | inline | 8 | 8 | 4 | 4 | 1 | none | 4119 / 2434 / 8834 / 14072 | 4204 / 2474 / 13020 / 19329 |
| pinned-to-shared | inline | 64 | 1 | 2 | 1 | 0 | none | 1241 / 180 / 2484 / 4737 | 1817 / 181 / 2363 / 6250 |
| pinned-to-shared | inline | 64 | 1 | 2 | 1 | 1 | none | 2427 / 1512 / 7081 / 12369 | 2076 / 1372 / 5979 / 11377 |
| pinned-to-shared | inline | 64 | 1 | 2 | 4 | 0 | none | 1158 / 180 / 1162 / 4798 | 1089 / 171 / 1302 / 5007 |
| pinned-to-shared | inline | 64 | 1 | 2 | 4 | 1 | none | 2804 / 581 / 7772 / 8963 | 2549 / 611 / 12439 / 16525 |
| pinned-to-shared | inline | 64 | 1 | 4 | 1 | 0 | none | 1200 / 200 / 2404 / 7061 | 1366 / 191 / 2253 / 7371 |
| pinned-to-shared | inline | 64 | 1 | 4 | 1 | 1 | none | 3167 / 2094 / 13640 / 14191 | 3233 / 2073 / 9214 / 15323 |
| pinned-to-shared | inline | 64 | 1 | 4 | 4 | 0 | none | 1266 / 170 / 1202 / 4847 | 1245 / 180 / 1192 / 6540 |
| pinned-to-shared | inline | 64 | 1 | 4 | 4 | 1 | none | 2963 / 1843 / 7241 / 15523 | 3116 / 1863 / 9064 / 10776 |
| pinned-to-shared | inline | 64 | 8 | 2 | 1 | 0 | none | 2296 / 1382 / 4257 / 16886 | 2122 / 1362 / 2614 / 4757 |
| pinned-to-shared | inline | 64 | 8 | 2 | 1 | 1 | none | 3535 / 2554 / 7902 / 11758 | 3591 / 2474 / 10045 / 12539 |
| pinned-to-shared | inline | 64 | 8 | 2 | 4 | 0 | none | 1714 / 401 / 1572 / 4827 | 1750 / 401 / 2524 / 5118 |
| pinned-to-shared | inline | 64 | 8 | 2 | 4 | 1 | none | 2557 / 1412 / 10225 / 11227 | 2645 / 1262 / 7581 / 9384 |
| pinned-to-shared | inline | 64 | 8 | 4 | 1 | 0 | none | 2275 / 1422 / 2564 / 4958 | 2350 / 1422 / 3105 / 9274 |
| pinned-to-shared | inline | 64 | 8 | 4 | 1 | 1 | none | 6411 / 4717 / 11598 / 74293 | 5064 / 3465 / 10776 / 16314 |
| pinned-to-shared | inline | 64 | 8 | 4 | 4 | 0 | none | 1957 / 401 / 1682 / 5228 | 1866 / 410 / 1683 / 5058 |
| pinned-to-shared | inline | 64 | 8 | 4 | 4 | 1 | none | 5250 / 3154 / 11678 / 18057 | 3933 / 2454 / 10897 / 18889 |
| pinned-to-shared | shared | 8 | 1 | 2 | 1 | 0 | none | 9103 / 7741 / 16996 / 31217 | 9218 / 7631 / 21092 / 33640 |
| pinned-to-shared | shared | 8 | 1 | 2 | 1 | 1 | none | 7629 / 6350 / 17677 / 54724 | 7980 / 6490 / 20541 / 41823 |
| pinned-to-shared | shared | 8 | 1 | 2 | 4 | 0 | none | 7133 / 24236 / 38819 / 40081 | 6725 / 24045 / 39128 / 42022 |
| pinned-to-shared | shared | 8 | 1 | 2 | 4 | 1 | none | 7569 / 27472 / 44537 / 51489 | 8153 / 27431 / 43887 / 47752 |
| pinned-to-shared | shared | 8 | 1 | 4 | 1 | 0 | none | 13302 / 11247 / 35814 / 37687 | 12463 / 10266 / 35244 / 56907 |
| pinned-to-shared | shared | 8 | 1 | 4 | 1 | 1 | none | 14393 / 12549 / 30997 / 59741 | 14307 / 12319 / 30867 / 73709 |
| pinned-to-shared | shared | 8 | 1 | 4 | 4 | 0 | none | 6584 / 20782 / 64278 / 75995 | 6759 / 21202 / 53381 / 79010 |
| pinned-to-shared | shared | 8 | 1 | 4 | 4 | 1 | none | 6968 / 23626 / 45409 / 53972 | 7428 / 24538 / 52410 / 62745 |
| pinned-to-shared | shared | 8 | 8 | 2 | 1 | 0 | none | 64873 / 63206 / 79912 / 108776 | 65293 / 62702 / 82285 / 120263 |
| pinned-to-shared | shared | 8 | 8 | 2 | 1 | 1 | none | 61086 / 59230 / 74533 / 124109 | 59517 / 58529 / 73321 / 120903 |
| pinned-to-shared | shared | 8 | 8 | 2 | 4 | 0 | none | 49996 / 194265 / 224301 / 235168 | 49099 / 193233 / 227155 / 246384 |
| pinned-to-shared | shared | 8 | 8 | 2 | 4 | 1 | none | 50779 / 200354 / 233405 / 250842 | 50847 / 199202 / 234125 / 243991 |
| pinned-to-shared | shared | 8 | 8 | 4 | 1 | 0 | none | 81805 / 80973 / 120884 / 169247 | 80074 / 77918 / 110818 / 248698 |
| pinned-to-shared | shared | 8 | 8 | 4 | 1 | 1 | none | 84869 / 81144 / 110027 / 232514 | 88289 / 82622 / 113192 / 260745 |
| pinned-to-shared | shared | 8 | 8 | 4 | 4 | 0 | none | 42899 / 165902 / 229129 / 236720 | 49054 / 180306 / 262568 / 289118 |
| pinned-to-shared | shared | 8 | 8 | 4 | 4 | 1 | none | 44151 / 172843 / 242438 / 251983 | 45813 / 170582 / 260054 / 323962 |
| pinned-to-shared | shared | 64 | 1 | 2 | 1 | 0 | none | 9686 / 8342 / 19269 / 35884 | 9581 / 7692 / 18689 / 38739 |
| pinned-to-shared | shared | 64 | 1 | 2 | 1 | 1 | none | 7652 / 6389 / 16425 / 43666 | 7641 / 6189 / 22012 / 39610 |
| pinned-to-shared | shared | 64 | 1 | 2 | 4 | 0 | none | 6790 / 23786 / 38558 / 41373 | 6746 / 23726 / 40240 / 45309 |
| pinned-to-shared | shared | 64 | 1 | 2 | 4 | 1 | none | 7918 / 28293 / 45730 / 51769 | 7479 / 27091 / 40442 / 43296 |
| pinned-to-shared | shared | 64 | 1 | 4 | 1 | 0 | none | 12658 / 10385 / 29364 / 80393 | 13229 / 11417 / 35655 / 77838 |
| pinned-to-shared | shared | 64 | 1 | 4 | 1 | 1 | none | 14292 / 11889 / 33130 / 51258 | 13358 / 11187 / 26539 / 45237 |
| pinned-to-shared | shared | 64 | 1 | 4 | 4 | 0 | none | 6852 / 19900 / 45980 / 74994 | 6607 / 20972 / 59630 / 89466 |
| pinned-to-shared | shared | 64 | 1 | 4 | 4 | 1 | none | 7307 / 24497 / 52560 / 63456 | 7058 / 23265 / 53442 / 131875 |
| pinned-to-shared | shared | 64 | 8 | 2 | 1 | 0 | none | 66007 / 64388 / 76807 / 114183 | 62883 / 60312 / 79500 / 119331 |
| pinned-to-shared | shared | 64 | 8 | 2 | 1 | 1 | none | 61465 / 60031 / 77558 / 114955 | 58941 / 57126 / 78138 / 124484 |
| pinned-to-shared | shared | 64 | 8 | 2 | 4 | 0 | none | 51137 / 201566 / 231973 / 246104 | 49390 / 193244 / 225083 / 231022 |
| pinned-to-shared | shared | 64 | 8 | 2 | 4 | 1 | none | 51329 / 201156 / 236410 / 247236 | 50244 / 196879 / 226825 / 232834 |
| pinned-to-shared | shared | 64 | 8 | 4 | 1 | 0 | none | 85207 / 82896 / 111039 / 207455 | 86086 / 84728 / 108044 / 213024 |
| pinned-to-shared | shared | 64 | 8 | 4 | 1 | 1 | none | 87805 / 84138 / 120834 / 210981 | 81382 / 78356 / 117424 / 212563 |
| pinned-to-shared | shared | 64 | 8 | 4 | 4 | 0 | none | 43252 / 164720 / 229128 / 253576 | 41128 / 157243 / 229429 / 254367 |
| pinned-to-shared | shared | 64 | 8 | 4 | 4 | 1 | none | 44659 / 172262 / 237331 / 246115 | 44111 / 169020 / 235919 / 257360 |
| shared-to-pinned | mailbox | 8 | 1 | 2 | 1 | 0 | close | 38265 / 24606 / 36664 / 74871 | 35100 / 21592 / 38928 / 74561 |
| shared-to-pinned | mailbox | 8 | 1 | 2 | 1 | 0 | none | 19248 / 17516 / 27391 / 71199 | 16811 / 15493 / 28812 / 57458 |
| shared-to-pinned | mailbox | 8 | 1 | 2 | 1 | 1 | none | 32246 / 18318 / 82635 / 1978098 | 17426 / 16075 / 27171 / 68791 |
| shared-to-pinned | mailbox | 8 | 1 | 2 | 4 | 0 | none | 21033 / 20461 / 80693 / 3108887 | 17950 / 16716 / 796248 / 1840044 |
| shared-to-pinned | mailbox | 8 | 1 | 2 | 4 | 1 | none | 32729 / 20291 / 1610388 / 2205303 | 30122 / 17846 / 1930121 / 2835204 |
| shared-to-pinned | mailbox | 8 | 1 | 4 | 1 | 0 | none | 19705 / 17717 / 34993 / 64508 | 20281 / 16785 / 34893 / 71759 |
| shared-to-pinned | mailbox | 8 | 1 | 4 | 1 | 1 | none | 35631 / 22815 / 258503 / 863203 | 20569 / 18468 / 31367 / 94293 |
| shared-to-pinned | mailbox | 8 | 1 | 4 | 4 | 0 | none | 21252 / 19470 / 1104289 / 3076968 | 21031 / 18519 / 1147902 / 3081128 |
| shared-to-pinned | mailbox | 8 | 1 | 4 | 4 | 1 | none | 30680 / 25970 / 2028402 / 4120606 | 35037 / 19800 / 1666570 / 2433254 |
| shared-to-pinned | mailbox | 8 | 8 | 2 | 1 | 0 | none | 148063 / 146593 / 167645 / 233895 | 139014 / 133898 / 176568 / 213914 |
| shared-to-pinned | mailbox | 8 | 8 | 2 | 1 | 1 | none | 147585 / 146092 / 173264 / 197761 | 130703 / 128976 / 145721 / 184120 |
| shared-to-pinned | mailbox | 8 | 8 | 2 | 4 | 0 | none | 155804 / 289089 / 365496 / 23439216 | 135700 / 134014 / 7061221 / 20466365 |
| shared-to-pinned | mailbox | 8 | 8 | 2 | 4 | 1 | none | 165518 / 154695 / 6188754 / 13891192 | 145944 / 134033 / 2660604 / 20413346 |
| shared-to-pinned | mailbox | 8 | 8 | 4 | 1 | 0 | none | 149099 / 146292 / 174986 / 239134 | 127470 / 123242 / 182628 / 219084 |
| shared-to-pinned | mailbox | 8 | 8 | 4 | 1 | 1 | none | 171413 / 155196 / 481982 / 1079892 | 141358 / 127629 / 226023 / 385105 |
| shared-to-pinned | mailbox | 8 | 8 | 4 | 4 | 0 | none | 156395 / 154174 / 8219718 / 17444628 | 140867 / 137574 / 7325292 / 20827210 |
| shared-to-pinned | mailbox | 8 | 8 | 4 | 4 | 1 | none | 202941 / 190780 / 9945943 / 21357214 | 152887 / 139582 / 7108462 / 9797719 |
| shared-to-pinned | mailbox | 64 | 1 | 2 | 1 | 0 | none | 19275 / 17547 / 31307 / 61674 | 16781 / 15393 / 28123 / 58096 |
| shared-to-pinned | mailbox | 64 | 1 | 2 | 1 | 1 | none | 19938 / 18498 / 32529 / 76316 | 18143 / 16004 / 58529 / 113012 |
| shared-to-pinned | mailbox | 64 | 1 | 2 | 4 | 0 | none | 21124 / 34502 / 78380 / 3134342 | 18159 / 16915 / 953160 / 2679132 |
| shared-to-pinned | mailbox | 64 | 1 | 2 | 4 | 1 | none | 33918 / 36796 / 1723539 / 2423162 | 20939 / 17377 / 1585007 / 2974559 |
| shared-to-pinned | mailbox | 64 | 1 | 4 | 1 | 0 | none | 19937 / 18137 / 36596 / 77939 | 16772 / 14872 / 28524 / 60512 |
| shared-to-pinned | mailbox | 64 | 1 | 4 | 1 | 1 | none | 34367 / 23135 / 242799 / 461572 | 22554 / 19450 / 66031 / 138760 |
| shared-to-pinned | mailbox | 64 | 1 | 4 | 4 | 0 | none | 21843 / 19880 / 1085231 / 3131752 | 20651 / 17958 / 968932 / 2126545 |
| shared-to-pinned | mailbox | 64 | 1 | 4 | 4 | 1 | none | 38925 / 26671 / 1976384 / 2627926 | 34244 / 19880 / 2157531 / 2210969 |
| shared-to-pinned | mailbox | 64 | 8 | 2 | 1 | 0 | none | 147481 / 145321 / 180054 / 211682 | 130744 / 128836 / 168279 / 216429 |
| shared-to-pinned | mailbox | 64 | 8 | 2 | 1 | 1 | none | 152722 / 143969 / 169508 / 1442713 | 132405 / 130353 / 149792 / 216460 |
| shared-to-pinned | mailbox | 64 | 8 | 2 | 4 | 0 | none | 156439 / 160424 / 370202 / 23566220 | 132904 / 130819 / 6831974 / 19932206 |
| shared-to-pinned | mailbox | 64 | 8 | 2 | 4 | 1 | none | 168456 / 154345 / 11435538 / 12353253 | 136322 / 131910 / 2120667 / 18462947 |
| shared-to-pinned | mailbox | 64 | 8 | 4 | 1 | 0 | none | 148273 / 146582 / 200165 / 244322 | 133819 / 130523 / 186012 / 219405 |
| shared-to-pinned | mailbox | 64 | 8 | 4 | 1 | 1 | none | 194102 / 182227 / 416173 / 1300036 | 143235 / 128565 / 451517 / 1010554 |
| shared-to-pinned | mailbox | 64 | 8 | 4 | 4 | 0 | none | 153186 / 152401 / 8107840 / 16041945 | 146721 / 145712 / 7161665 / 22017031 |
| shared-to-pinned | mailbox | 64 | 8 | 4 | 4 | 1 | none | 175661 / 160033 / 9151217 / 10654361 | 151816 / 136718 / 7805674 / 15232168 |
| shared-to-pinned | mpsc | 8 | 1 | 2 | 1 | 0 | close | 4653 / 2343 / 4807 / 18627 | 4917 / 2313 / 18457 / 33510 |
| shared-to-pinned | mpsc | 8 | 1 | 2 | 1 | 0 | drain | 14742 / 13110 / 25387 / 50445 | 14175 / 12498 / 36665 / 42203 |
| shared-to-pinned | mpsc | 8 | 1 | 2 | 1 | 0 | none | 14354 / 13050 / 21903 / 47681 | 14149 / 12809 / 23335 / 43036 |
| shared-to-pinned | mpsc | 8 | 1 | 2 | 1 | 1 | none | 26661 / 25239 / 33721 / 79611 | 27138 / 25849 / 36544 / 56584 |
| shared-to-pinned | mpsc | 8 | 1 | 2 | 4 | 0 | none | 13175 / 50537 / 74503 / 76807 | 12983 / 48384 / 67870 / 81541 |
| shared-to-pinned | mpsc | 8 | 1 | 2 | 4 | 1 | none | 26054 / 100403 / 148205 / 165321 | 25265 / 96957 / 116617 / 131240 |
| shared-to-pinned | mpsc | 8 | 1 | 4 | 1 | 0 | none | 18358 / 16345 / 38709 / 63517 | 19269 / 17767 / 30527 / 59180 |
| shared-to-pinned | mpsc | 8 | 1 | 4 | 1 | 1 | none | 30964 / 28504 / 45460 / 71028 | 32644 / 29233 / 50627 / 78409 |
| shared-to-pinned | mpsc | 8 | 1 | 4 | 4 | 0 | none | 17252 / 66321 / 97117 / 106392 | 16837 / 64378 / 92611 / 103738 |
| shared-to-pinned | mpsc | 8 | 1 | 4 | 4 | 1 | none | 30712 / 122186 / 169518 / 179503 | 34565 / 135756 / 188138 / 213095 |
| shared-to-pinned | mpsc | 8 | 8 | 2 | 1 | 0 | none | 15010 / 13160 / 26541 / 63827 | 14685 / 13561 / 22674 / 45539 |
| shared-to-pinned | mpsc | 8 | 8 | 2 | 1 | 1 | none | 27330 / 25939 / 36666 / 51628 | 27036 / 25669 / 38458 / 60932 |
| shared-to-pinned | mpsc | 8 | 8 | 2 | 4 | 0 | none | 14982 / 56476 / 89366 / 105601 | 13837 / 52119 / 74893 / 80392 |
| shared-to-pinned | mpsc | 8 | 8 | 2 | 4 | 1 | none | 27479 / 105711 / 135265 / 140124 | 27006 / 105109 / 124279 / 129937 |
| shared-to-pinned | mpsc | 8 | 8 | 4 | 1 | 0 | none | 22656 / 20781 / 36114 / 60592 | 19211 / 18248 / 34031 / 71145 |
| shared-to-pinned | mpsc | 8 | 8 | 4 | 1 | 1 | none | 32167 / 30667 / 42685 / 83076 | 32829 / 30785 / 48914 / 129386 |
| shared-to-pinned | mpsc | 8 | 8 | 4 | 4 | 0 | none | 18826 / 73471 / 99582 / 135917 | 18877 / 71035 / 113492 / 130864 |
| shared-to-pinned | mpsc | 8 | 8 | 4 | 4 | 1 | none | 32178 / 124479 / 177880 / 214005 | 31051 / 120874 / 172802 / 188256 |
| shared-to-pinned | mpsc | 64 | 1 | 2 | 1 | 0 | none | 14666 / 13220 / 24878 / 45379 | 14031 / 12719 / 24377 / 41831 |
| shared-to-pinned | mpsc | 64 | 1 | 2 | 1 | 1 | none | 27088 / 25729 / 36085 / 48043 | 26740 / 25539 / 38368 / 48844 |
| shared-to-pinned | mpsc | 64 | 1 | 2 | 4 | 0 | none | 13563 / 50376 / 80873 / 86201 | 13054 / 47690 / 64748 / 82956 |
| shared-to-pinned | mpsc | 64 | 1 | 2 | 4 | 1 | none | 26114 / 101224 / 139322 / 155376 | 25575 / 99751 / 116847 / 123788 |
| shared-to-pinned | mpsc | 64 | 1 | 4 | 1 | 0 | none | 17965 / 16395 / 32900 / 69005 | 19358 / 17787 / 33821 / 64679 |
| shared-to-pinned | mpsc | 64 | 1 | 4 | 1 | 1 | none | 30862 / 29005 / 43246 / 67132 | 31316 / 28623 / 44497 / 80032 |
| shared-to-pinned | mpsc | 64 | 1 | 4 | 4 | 0 | none | 18325 / 72490 / 91329 / 119291 | 17328 / 66629 / 87620 / 179526 |
| shared-to-pinned | mpsc | 64 | 1 | 4 | 4 | 1 | none | 29903 / 113973 / 160605 / 199063 | 31247 / 122476 / 162016 / 172522 |
| shared-to-pinned | mpsc | 64 | 8 | 2 | 1 | 0 | none | 14604 / 12799 / 24947 / 50577 | 15108 / 13421 / 25458 / 53980 |
| shared-to-pinned | mpsc | 64 | 8 | 2 | 1 | 1 | none | 27781 / 25810 / 45810 / 64728 | 26553 / 25038 / 37205 / 62455 |
| shared-to-pinned | mpsc | 64 | 8 | 2 | 4 | 0 | none | 14654 / 55734 / 82495 / 102186 | 14470 / 54043 / 76156 / 79451 |
| shared-to-pinned | mpsc | 64 | 8 | 2 | 4 | 1 | none | 27140 / 103617 / 152141 / 168556 | 26767 / 103337 / 165682 / 179974 |
| shared-to-pinned | mpsc | 64 | 8 | 4 | 1 | 0 | none | 19936 / 18658 / 47181 / 77197 | 20382 / 19109 / 33481 / 75151 |
| shared-to-pinned | mpsc | 64 | 8 | 4 | 1 | 1 | none | 33062 / 31378 / 47522 / 78259 | 33251 / 30767 / 49913 / 78229 |
| shared-to-pinned | mpsc | 64 | 8 | 4 | 4 | 0 | none | 18850 / 72009 / 94203 / 115686 | 20545 / 75104 / 119086 / 126276 |
| shared-to-pinned | mpsc | 64 | 8 | 4 | 4 | 1 | none | 32123 / 125201 / 162958 / 205443 | 31210 / 122576 / 154936 / 166202 |
| shared-to-pinned | spsc | 8 | 1 | 2 | 1 | 0 | cancel | 4492 / 1772 / 3686 / 13080 | 4262 / 1752 / 3536 / 15433 |
| shared-to-pinned | spsc | 8 | 1 | 2 | 1 | 0 | close | 4219 / 1643 / 3115 / 11927 | 4067 / 1643 / 6750 / 11778 |
| shared-to-pinned | spsc | 8 | 1 | 2 | 1 | 0 | drain | 12700 / 10896 / 24707 / 58707 | 12608 / 11657 / 23765 / 50555 |
| shared-to-pinned | spsc | 8 | 1 | 2 | 1 | 0 | none | 13188 / 12309 / 22104 / 41652 | 12434 / 11707 / 24116 / 42663 |
| shared-to-pinned | spsc | 8 | 1 | 2 | 1 | 1 | none | 27090 / 26180 / 35224 / 44959 | 26942 / 25399 / 39540 / 59450 |
| shared-to-pinned | spsc | 8 | 1 | 2 | 4 | 0 | none | 8420 / 28393 / 54863 / 91679 | 8271 / 28693 / 52370 / 81611 |
| shared-to-pinned | spsc | 8 | 1 | 2 | 4 | 1 | none | 20955 / 79000 / 111881 / 121876 | 20221 / 77017 / 93311 / 111109 |
| shared-to-pinned | spsc | 8 | 1 | 4 | 1 | 0 | none | 15318 / 14312 / 26831 / 50196 | 17294 / 16004 / 33360 / 58086 |
| shared-to-pinned | spsc | 8 | 1 | 4 | 1 | 1 | none | 30495 / 29094 / 42124 / 51038 | 29443 / 26781 / 41043 / 49735 |
| shared-to-pinned | spsc | 8 | 1 | 4 | 4 | 0 | none | 11035 / 37657 / 61654 / 76517 | 11797 / 45076 / 69716 / 74581 |
| shared-to-pinned | spsc | 8 | 1 | 4 | 4 | 1 | none | 22770 / 85260 / 115926 / 126242 | 21158 / 81434 / 103006 / 114243 |
| shared-to-pinned | spsc | 8 | 8 | 2 | 1 | 0 | none | 18083 / 16976 / 26851 / 62054 | 16794 / 16204 / 25869 / 44607 |
| shared-to-pinned | spsc | 8 | 8 | 2 | 1 | 1 | none | 25954 / 24067 / 37527 / 43967 | 26448 / 23756 / 40332 / 64999 |
| shared-to-pinned | spsc | 8 | 8 | 2 | 4 | 0 | none | 12784 / 37407 / 59120 / 286185 | 12525 / 36626 / 78729 / 307788 |
| shared-to-pinned | spsc | 8 | 8 | 2 | 4 | 1 | none | 25469 / 87833 / 105540 / 314729 | 24991 / 85730 / 107743 / 302467 |
| shared-to-pinned | spsc | 8 | 8 | 4 | 1 | 0 | none | 20724 / 19110 / 29775 / 59871 | 19720 / 18058 / 32580 / 53512 |
| shared-to-pinned | spsc | 8 | 8 | 4 | 1 | 1 | none | 27758 / 24687 / 41874 / 59521 | 29119 / 24547 / 61413 / 105460 |
| shared-to-pinned | spsc | 8 | 8 | 4 | 4 | 0 | none | 14793 / 46501 / 64818 / 77127 | 15487 / 45339 / 66571 / 67793 |
| shared-to-pinned | spsc | 8 | 8 | 4 | 4 | 1 | none | 27253 / 92260 / 127033 / 151511 | 24799 / 92341 / 111650 / 196271 |
| shared-to-pinned | spsc | 64 | 1 | 2 | 1 | 0 | none | 12710 / 12018 / 21312 / 38328 | 12329 / 11487 / 21423 / 40812 |
| shared-to-pinned | spsc | 64 | 1 | 2 | 1 | 1 | none | 27357 / 26069 / 35544 / 60482 | 26781 / 25337 / 37618 / 61964 |
| shared-to-pinned | spsc | 64 | 1 | 2 | 4 | 0 | none | 8728 / 29835 / 58960 / 82736 | 8414 / 28322 / 46168 / 114079 |
| shared-to-pinned | spsc | 64 | 1 | 2 | 4 | 1 | none | 20575 / 78319 / 103918 / 116017 | 20621 / 77558 / 93929 / 114259 |
| shared-to-pinned | spsc | 64 | 1 | 4 | 1 | 0 | none | 15930 / 15213 / 27402 / 47212 | 15577 / 13561 / 30535 / 58229 |
| shared-to-pinned | spsc | 64 | 1 | 4 | 1 | 1 | none | 29630 / 26420 / 46060 / 76046 | 30036 / 28083 / 41752 / 59538 |
| shared-to-pinned | spsc | 64 | 1 | 4 | 4 | 0 | none | 11037 / 39690 / 70036 / 75104 | 10524 / 36065 / 64736 / 74213 |
| shared-to-pinned | spsc | 64 | 1 | 4 | 4 | 1 | none | 21469 / 82685 / 95115 / 100262 | 21052 / 80553 / 101410 / 128616 |
| shared-to-pinned | spsc | 64 | 8 | 2 | 1 | 0 | none | 17600 / 16896 / 28654 / 44708 | 17211 / 16495 / 24657 / 45499 |
| shared-to-pinned | spsc | 64 | 8 | 2 | 1 | 1 | none | 26221 / 24147 / 37067 / 61464 | 25841 / 23907 / 33951 / 62205 |
| shared-to-pinned | spsc | 64 | 8 | 2 | 4 | 0 | none | 12987 / 39029 / 88435 / 370293 | 12371 / 35082 / 78205 / 273805 |
| shared-to-pinned | spsc | 64 | 8 | 2 | 4 | 1 | none | 24868 / 86972 / 104660 / 331514 | 24815 / 86231 / 103818 / 346556 |
| shared-to-pinned | spsc | 64 | 8 | 4 | 1 | 0 | none | 20639 / 18508 / 37577 / 58349 | 20398 / 18408 / 32830 / 117379 |
| shared-to-pinned | spsc | 64 | 8 | 4 | 1 | 1 | none | 30541 / 26040 / 47492 / 76897 | 26691 / 23856 / 39900 / 57547 |
| shared-to-pinned | spsc | 64 | 8 | 4 | 4 | 0 | none | 15822 / 45549 / 75345 / 78089 | 14925 / 43616 / 66721 / 67622 |
| shared-to-pinned | spsc | 64 | 8 | 4 | 4 | 1 | none | 24892 / 91268 / 120523 / 131059 | 25611 / 91439 / 111359 / 132270 |

On these paired minima, head `4dd7281` has a lower `nsPerOp` on 183 of 267 keys (84 higher), lower
`p50Ns` on 198 keys (8 equal, 61 higher) and lower `p99Ns` on 131 keys (136 higher). No threshold or
cross-invocation ratio is claimed.

## Observed paired native-sync results (`0ec0edb` vs `4dd7281`, public and C-direct)

Per-side minima over all records for each exact selection key; values are `nsPerOp / p50 / p99 / p999`
in nanoseconds. Public and C-direct are separate attribution scopes (see Limits), not a claimed
speedup ratio. Full 60-row paired table (120 unique path selections):

| mode | family | case | waiters | public base `0ec0edb` min nsPerOp / p50 / p99 / p999 | public head `4dd7281` min nsPerOp / p50 / p99 / p999 | c-direct base `0ec0edb` min nsPerOp / p50 / p99 / p999 | c-direct head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| async | channel | contention | 1 | 4310 / 1653 / 6169 / 84836 | 4455 / 1733 / 9274 / 85688 | 4209 / 3345 / 7181 / 13180 | 4319 / 3355 / 6209 / 9525 |
| async | channel | contention | 2 | 4168 / 1522 / 10085 / 85908 | 4245 / 1492 / 4557 / 88842 | 4903 / 4456 / 31036 / 236873 | 4817 / 4437 / 26139 / 355068 |
| async | channel | contention | 8 | 3882 / 1432 / 7071 / 10296 | 3738 / 1422 / 3486 / 10426 | 8027 / 5789 / 314037 / 690968 | 7588 / 5358 / 659619 / 723675 |
| async | channel | parked | 1 | 14922 / 6230 / 16024 / 37866 | 13412 / 5408 / 18277 / 31377 | 900 / 180 / 260 / 1862 | 871 / 181 / 241 / 1703 |
| async | channel | parked | 2 | 26488 / 13941 / 28442 / 56394 | 22845 / 11197 / 28011 / 51186 | 998 / 220 / 301 / 1983 | 1009 / 220 / 380 / 1733 |
| async | channel | parked | 8 | 97256 / 60931 / 75953 / 112728 | 81353 / 46539 / 60299 / 91316 | 1876 / 471 / 661 / 2263 | 1859 / 461 / 711 / 2053 |
| async | channel | cancel | 1 | 20896 / 8643 / 30466 / 56555 | 19044 / 8302 / 24887 / 53720 | 873 / 161 / 220 / 1813 | 880 / 170 / 221 / 1712 |
| async | channel | cancel | 2 | 30578 / 14201 / 29243 / 63865 | 28929 / 13890 / 29825 / 63965 | 1066 / 200 / 330 / 1943 | 1177 / 201 / 430 / 1873 |
| async | channel | cancel | 8 | 95913 / 48352 / 85968 / 134320 | 93613 / 47650 / 75412 / 112407 | 1881 / 431 / 661 / 2073 | 1931 / 440 / 671 / 2003 |
| async | channel | close | 1 | 13653 / 6069 / 17195 / 25638 | 12765 / 5368 / 14272 / 23085 | 803 / 150 / 220 / 1513 | 789 / 150 / 230 / 1732 |
| async | channel | close | 2 | 20551 / 9344 / 17396 / 30375 | 18091 / 7922 / 19529 / 32608 | 947 / 190 / 281 / 1833 | 934 / 181 / 260 / 1642 |
| async | channel | close | 8 | 66006 / 30094 / 45448 / 57395 | 53951 / 24006 / 33700 / 44466 | 1975 / 431 / 661 / 1733 | 1817 / 421 / 641 / 1712 |
| async | mutex | contention | 1 | 2781 / 581 / 2864 / 3946 | 2969 / 611 / 2904 / 4316 | 847 / 91 / 150 / 1572 | 860 / 91 / 160 / 1502 |
| async | mutex | contention | 2 | 2649 / 570 / 2965 / 3886 | 2631 / 571 / 2614 / 3836 | 815 / 91 / 150 / 1452 | 1025 / 100 / 1792 / 2684 |
| async | mutex | contention | 8 | 2606 / 561 / 2804 / 5488 | 2545 / 571 / 2804 / 11768 | 2006 / 911 / 23745 / 26158 | 2675 / 1542 / 40941 / 78938 |
| async | mutex | parked | 1 | 15325 / 6290 / 15874 / 30716 | 13477 / 5268 / 18157 / 28342 | 772 / 200 / 290 / 1632 | 765 / 191 / 240 / 1762 |
| async | mutex | parked | 2 | 22094 / 9434 / 13690 / 36325 | 19244 / 7912 / 13239 / 33910 | 940 / 231 / 331 / 1663 | 907 / 231 / 280 / 1733 |
| async | mutex | parked | 8 | 64691 / 28472 / 41722 / 64405 | 56084 / 23174 / 31286 / 49374 | 1873 / 470 / 741 / 1893 | 1796 / 480 / 551 / 2113 |
| async | mutex | cancel | 1 | 22083 / 9875 / 18558 / 63615 | 20402 / 9064 / 18488 / 59749 | 804 / 180 / 231 / 1572 | 770 / 180 / 280 / 1592 |
| async | mutex | cancel | 2 | 36561 / 16745 / 25518 / 72778 | 33037 / 15423 / 30646 / 70125 | 936 / 210 / 281 / 1752 | 906 / 211 / 290 / 1723 |
| async | mutex | cancel | 8 | 121490 / 59198 / 118927 / 152557 | 104729 / 53349 / 85667 / 167248 | 1756 / 460 / 521 / 1963 | 1824 / 450 / 611 / 1963 |
| async | semaphore | contention | 1 | 2914 / 581 / 3225 / 4106 | 2810 / 601 / 3044 / 4136 | 719 / 91 / 140 / 1592 | 781 / 100 / 160 / 1562 |
| async | semaphore | contention | 2 | 2815 / 561 / 2744 / 18998 | 2658 / 581 / 2774 / 3886 | 661 / 91 / 150 / 1562 | 1048 / 140 / 1893 / 2313 |
| async | semaphore | contention | 8 | 2491 / 561 / 1693 / 4757 | 2635 / 591 / 1873 / 4237 | 2280 / 1161 / 13931 / 51536 | 2469 / 3445 / 34462 / 115842 |
| async | semaphore | parked | 1 | 14437 / 6209 / 15983 / 31577 | 13014 / 5378 / 11316 / 34041 | 790 / 180 / 250 / 1773 | 805 / 190 / 240 / 1693 |
| async | semaphore | parked | 2 | 22884 / 9674 / 24276 / 37997 | 18910 / 7892 / 14281 / 35102 | 945 / 220 / 281 / 1823 | 942 / 211 / 290 / 1792 |
| async | semaphore | parked | 8 | 66533 / 29294 / 38978 / 67811 | 56003 / 23765 / 37827 / 51627 | 1860 / 460 / 721 / 1983 | 1952 / 451 / 762 / 2003 |
| async | semaphore | cancel | 1 | 19256 / 8512 / 18798 / 56604 | 18934 / 8202 / 27821 / 52978 | 786 / 161 / 201 / 1502 | 783 / 160 / 241 / 1903 |
| async | semaphore | cancel | 2 | 30566 / 14231 / 25909 / 65618 | 29254 / 13810 / 40951 / 61842 | 954 / 200 / 361 / 1572 | 913 / 191 / 260 / 1652 |
| async | semaphore | cancel | 8 | 94276 / 47871 / 65017 / 138146 | 89509 / 46490 / 65869 / 93709 | 1935 / 431 / 781 / 2333 | 1854 / 441 / 671 / 1943 |
| cps | channel | contention | 1 | 2905 / 601 / 3495 / 12479 | 2765 / 581 / 2734 / 7661 | 4224 / 3375 / 6169 / 11137 | 4161 / 3345 / 6169 / 9524 |
| cps | channel | contention | 2 | 2435 / 551 / 3455 / 8983 | 2455 / 531 / 2764 / 8032 | 4978 / 4277 / 26880 / 228570 | 4937 / 4327 / 23636 / 406767 |
| cps | channel | contention | 8 | 2255 / 510 / 1612 / 8763 | 2142 / 491 / 1863 / 7161 | 7487 / 5849 / 564691 / 752993 | 7951 / 6189 / 492023 / 739212 |
| cps | channel | parked | 1 | 16377 / 6951 / 19449 / 35823 | 14328 / 5798 / 11136 / 31077 | 851 / 180 / 240 / 1803 | 850 / 180 / 260 / 1893 |
| cps | channel | parked | 2 | 35483 / 21211 / 33860 / 59018 | 28167 / 15964 / 31046 / 49464 | 1023 / 221 / 331 / 1793 | 1019 / 221 / 310 / 1843 |
| cps | channel | parked | 8 | 260643 / 216612 / 236943 / 284103 | 193796 / 154761 / 184705 / 198816 | 1893 / 470 / 641 / 2193 | 1948 / 460 / 701 / 2273 |
| cps | channel | cancel | 1 | 20475 / 9484 / 23244 / 63344 | 18692 / 8893 / 21542 / 59198 | 863 / 161 / 231 / 1592 | 881 / 161 / 211 / 1772 |
| cps | channel | cancel | 2 | 32999 / 15884 / 28031 / 73740 | 29573 / 14942 / 27682 / 68422 | 1041 / 200 / 291 / 1693 | 1004 / 200 / 280 / 1782 |
| cps | channel | cancel | 8 | 110263 / 56154 / 69754 / 113129 | 97648 / 51507 / 61561 / 106108 | 1879 / 441 / 631 / 2153 | 1835 / 441 / 570 / 2163 |
| cps | channel | close | 1 | 14871 / 6019 / 17927 / 26008 | 12863 / 5468 / 7592 / 26479 | 870 / 150 / 230 / 1392 | 775 / 150 / 190 / 1472 |
| cps | channel | close | 2 | 22439 / 9534 / 13190 / 33260 | 19153 / 8222 / 11888 / 30455 | 933 / 181 / 281 / 1592 | 1029 / 181 / 301 / 1563 |
| cps | channel | close | 8 | 74301 / 31217 / 52759 / 59809 | 62098 / 27381 / 40931 / 55183 | 1758 / 421 / 491 / 1923 | 1868 / 421 / 701 / 2244 |
| cps | mutex | contention | 1 | 2415 / 290 / 2494 / 4087 | 2375 / 280 / 2394 / 4487 | 1035 / 90 / 190 / 1422 | 755 / 100 / 151 / 1522 |
| cps | mutex | contention | 2 | 2268 / 260 / 2484 / 4036 | 2197 / 251 / 2544 / 4366 | 801 / 100 / 150 / 1533 | 1089 / 1101 / 1953 / 2904 |
| cps | mutex | contention | 8 | 1972 / 250 / 1592 / 4246 | 1916 / 250 / 1262 / 4207 | 2080 / 1352 / 25418 / 30296 | 3372 / 290 / 10075 / 44005 |
| cps | mutex | parked | 1 | 14842 / 6169 / 18557 / 28333 | 13535 / 5568 / 18157 / 27291 | 770 / 200 / 280 / 1623 | 772 / 200 / 280 / 1623 |
| cps | mutex | parked | 2 | 22135 / 9424 / 20580 / 36354 | 18949 / 8012 / 13800 / 31757 | 906 / 231 / 320 / 1763 | 897 / 231 / 311 / 1732 |
| cps | mutex | parked | 8 | 66196 / 28913 / 37415 / 57736 | 53879 / 23364 / 42313 / 50826 | 1877 / 461 / 561 / 1983 | 1789 / 471 / 581 / 2023 |
| cps | mutex | cancel | 1 | 20080 / 9273 / 27851 / 63185 | 18122 / 8733 / 17807 / 55693 | 813 / 180 / 250 / 8723 | 775 / 180 / 251 / 1563 |
| cps | mutex | cancel | 2 | 32907 / 15834 / 27701 / 71426 | 29044 / 14572 / 24997 / 65617 | 953 / 211 / 360 / 1732 | 948 / 230 / 321 / 1933 |
| cps | mutex | cancel | 8 | 99478 / 53119 / 61101 / 108722 | 90597 / 49383 / 68412 / 107130 | 1740 / 451 / 511 / 2003 | 1798 / 461 / 531 / 2434 |
| cps | semaphore | contention | 1 | 2467 / 280 / 2404 / 4306 | 2575 / 281 / 2684 / 4968 | 823 / 91 / 161 / 1613 | 994 / 100 / 150 / 1422 |
| cps | semaphore | contention | 2 | 2154 / 251 / 2474 / 3916 | 2129 / 251 / 2854 / 4657 | 1110 / 802 / 1793 / 2984 | 645 / 100 / 160 / 1582 |
| cps | semaphore | contention | 8 | 1936 / 241 / 1162 / 4226 | 1971 / 250 / 1322 / 4748 | 2554 / 1432 / 20220 / 47721 | 2844 / 2324 / 35133 / 48352 |
| cps | semaphore | parked | 1 | 14511 / 6119 / 8502 / 29845 | 12577 / 5348 / 12288 / 27711 | 784 / 180 / 240 / 1873 | 796 / 181 / 241 / 2023 |
| cps | semaphore | parked | 2 | 21780 / 9324 / 18788 / 34992 | 18550 / 7882 / 10907 / 32749 | 914 / 211 / 280 / 1783 | 924 / 211 / 350 / 1753 |
| cps | semaphore | parked | 8 | 65171 / 28533 / 41943 / 55372 | 54199 / 23315 / 37395 / 52368 | 1805 / 451 / 621 / 2273 | 1877 / 460 / 741 / 2384 |
| cps | semaphore | cancel | 1 | 19382 / 9094 / 25108 / 58808 | 17953 / 8472 / 21231 / 63865 | 858 / 160 / 320 / 1713 | 782 / 161 / 231 / 1843 |
| cps | semaphore | cancel | 2 | 30310 / 15253 / 22954 / 70164 | 28599 / 14451 / 24546 / 63735 | 909 / 200 / 250 / 1633 | 917 / 191 / 261 / 1842 |
| cps | semaphore | cancel | 8 | 99029 / 52238 / 68352 / 110434 | 88397 / 48652 / 62873 / 98337 | 1761 / 431 / 541 / 2063 | 1785 / 440 / 621 / 1963 |

On the public path, head `4dd7281` has lower `p50Ns` and lower `nsPerOp` on all 18 parked selections,
all 18 cancel selections and all 6 close selections; contention is mixed (7 of 18 lower on `p50Ns`
and 11 of 18 lower on `nsPerOp`). C-direct rows are the standalone helper scope and have no claimed
ratio against public. No threshold is asserted.

## Machine-fastpath medians (head-only, measured on `4dd7281`)

The raw file has 60 records: 4 operators (`spawn`, `select`, `channel`, `timer`) x 3 modes (`async`,
`cps`, `direct`) x 5 interleaved cycles (`iterations=1000`, `repeats=1`, `--pin-cpus none`, single
carrier). Each cell below is the median of the five per-invocation values for that operator/mode pair,
in nanoseconds. All rows are measured on `4dd7281`; there is no base machine-fastpath record on this
worker.

| operator | mode | nsPerOp (ns) | p50 (ns) | p99 (ns) | p999 (ns) | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| spawn | async | 2897 | 1733 | 2274 | 13180 | `4dd7281` |
| spawn | cps | 5696 | 4537 | 8473 | 19950 | `4dd7281` |
| spawn | direct | 2556 | 1382 | 1933 | 15743 | `4dd7281` |
| select | async | 1703 | 1032 | 3225 | 10545 | `4dd7281` |
| select | cps | 2000 | 1062 | 3125 | 15613 | `4dd7281` |
| select | direct | 538 | 60 | 91 | 861 | `4dd7281` |
| channel | async | 1178 | 421 | 2654 | 7351 | `4dd7281` |
| channel | cps | 1163 | 221 | 1693 | 6219 | `4dd7281` |
| channel | direct | 601 | 130 | 150 | 231 | `4dd7281` |
| timer | async | 2194 | 1662 | 2524 | 12159 | `4dd7281` |
| timer | cps | 2392 | 1832 | 2704 | 17956 | `4dd7281` |
| timer | direct | 1999 | 1512 | 2293 | 14192 | `4dd7281` |

Direct medians are lower than `async` medians on `p50` for `select` (60 vs 1032 ns), `channel`
(130 vs 421 ns), `spawn` (1382 vs 1733 ns) and `timer` (1512 vs 1662 ns) on `4dd7281`; `cps` p50
medians are 1062, 221, 4537 and 1832 ns respectively. These are head-only printed medians, not
asserted thresholds and not a cross-machine comparison with §14.8.

## pinnedPrivateBench `--measure` (head-only, measured on `4dd7281`)

The raw file has 305 lines = 300 pair rows + 5 ratio rows. The reference side is the harness's
in-process base-replica mechanism (a mutex-backed pinned lane reconstruction), not the base revision
and not a whole-revision comparison. Each ratio row is in multiplier units, constructed as the median
of 30 same-workload per-pair candidate ns/item divided by reference ns/item; the raw pair rows are
preserved unchanged. All rows are measured on `4dd7281`.

| workload | metric | unit | construction | value (candidate / reference) | measured on |
| --- | --- | --- | --- | --- | --- |
| owner-continuation | owner | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 0.669865 | `4dd7281` |
| foreign-bulk | producer-delivery | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 0.301794 | `4dd7281` |
| foreign-bulk | bulk-completion | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 0.252488 | `4dd7281` |
| parked-handoff | handoff | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 1.021126 | `4dd7281` |
| timer-handoff | handoff | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 1.027433 | `4dd7281` |

No timing threshold is asserted.

## B219 bench2 same-shape reference rows (no cross-machine ratio)

The §14.6 rows were measured on worker `bench2-01a27fa0` on `0ec0edb`; the `bench3` columns are this
worker's paired minima measured on `0ec0edb` (base) and `4dd7281` (head). These are different machines
and records, so **no ratio is claimed between columns**; the table is a same-shape reference only.
The bench2 column is recomputed as the per-selection-key minimum from the B219 bench2 raw files
`bench/results/handoff-dispatch-0ec0edb.txt`, `bench/results/handoff-matrix-0ec0edb.txt` and
`bench/results/native-sync-0ec0edb.txt` (the unprefixed §14.6 files), not from the `b222-` base
streams, using the same method as the bench3 columns, so where a bench2 file has duplicate selection
keys it can differ from a single-row value printed in §14.6.

| selection | bench2 `0ec0edb` min nsPerOp / p50 / p99 / p999 | bench3 base `0ec0edb` min nsPerOp / p50 / p99 / p999 | bench3 head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- |
| handoff-dispatch spsc public scheduler cap=1 | 10703 / 9684 / 17816 / 36323 | 10735 / 9675 / 15744 / 36265 | 10478 / 9405 / 19369 / 36486 |
| handoff-dispatch spsc public scheduler cap=8 | 11312 / 9695 / 27301 / 44947 | 10694 / 9635 / 17397 / 36625 | 10407 / 9314 / 18108 / 36886 |
| handoff-dispatch spsc public scheduler cap=64 | 11100 / 9965 / 18207 / 36564 | 10846 / 9775 / 16234 / 37667 | 10536 / 9364 / 16856 / 36755 |
| handoff-dispatch spsc public scheduler cap=256 | 10615 / 9604 / 14451 / 36214 | 10985 / 9785 / 16775 / 38328 | 10316 / 9264 / 14983 / 34572 |
| handoff-dispatch channel external none | 6519 / 22804 / 42223 / 50825 | 6857 / 23556 / 43356 / 49986 | 5546 / 19019 / 34152 / 44818 |
| handoff-dispatch mpsc external none | 10594 / 39889 / 57575 / 100869 | 10991 / 40722 / 60391 / 69696 | 11016 / 39771 / 115835 / 128706 |
| handoff-dispatch spsc external none | 13064 / 38437 / 80809 / 319703 | 13141 / 37798 / 65159 / 304953 | 12759 / 36956 / 64428 / 319986 |
| handoff-dispatch spsc external cancel | 23160 / 4146 / 11958 / 17616 | 25056 / 4246 / 12569 / 14912 | 26857 / 4427 / 13921 / 18097 |
| handoff-dispatch spsc external close | 25029 / 4006 / 12959 / 20030 | 25261 / 4236 / 11417 / 15273 | 25659 / 4167 / 13670 / 17406 |
| handoff-dispatch spsc external drain | 11857 / 32858 / 113137 / 373093 | 11317 / 32520 / 58689 / 338924 | 11777 / 33220 / 60732 / 287416 |
| handoff-matrix external/inline 2/1/64/1 cont=0 | 5091 / 4407 / 15614 / 42204 | 5193 / 4427 / 15884 / 42104 | 5330 / 4337 / 14362 / 38268 |
| handoff-matrix external/mpsc 2/4/64/1 cont=0 | 8994 / 33161 / 79962 / 88896 | 9399 / 33631 / 94714 / 138932 | 8814 / 32608 / 58899 / 64228 |
| handoff-matrix external/spsc 4/4/64/1 cont=0 | 8758 / 30877 / 64458 / 82146 | 9934 / 31849 / 54613 / 79571 | 10841 / 37565 / 84458 / 116142 |
| handoff-matrix pinned-to-shared/inline 4/4/8/1 cont=0 | 1212 / 180 / 1202 / 6469 | 1225 / 180 / 1181 / 4767 | 1239 / 180 / 1272 / 4778 |
| handoff-matrix pinned-to-shared/shared 2/4/8/1 cont=0 | 6754 / 24727 / 39509 / 42683 | 7133 / 24236 / 38819 / 40081 | 6725 / 24045 / 39128 / 42022 |
| handoff-matrix shared-to-pinned/mailbox 2/1/8/1 cont=0 | 19088 / 17676 / 33771 / 69526 | 19248 / 17516 / 27391 / 71199 | 16811 / 15493 / 28812 / 57458 |
| handoff-matrix shared-to-pinned/mpsc 2/4/8/1 cont=0 | 13067 / 49674 / 67560 / 68532 | 13175 / 50537 / 74503 / 76807 | 12983 / 48384 / 67870 / 81541 |
| handoff-matrix shared-to-pinned/spsc 2/4/64/1 cont=0 | 8564 / 28903 / 72237 / 116052 | 8728 / 29835 / 58960 / 82736 | 8414 / 28322 / 46168 / 114079 |
| native-sync cps channel parked waiters=8 public | 261037 / 215077 / 267397 / 275279 | 260643 / 216612 / 236943 / 284103 | 193796 / 154761 / 184705 / 198816 |
| native-sync cps channel close waiters=8 public | 73180 / 31478 / 46120 / 55104 | 74301 / 31217 / 52759 / 59809 | 62098 / 27381 / 40931 / 55183 |
| native-sync cps channel cancel waiters=8 public | 111901 / 56606 / 66120 / 125821 | 110263 / 56154 / 69754 / 113129 | 97648 / 51507 / 61561 / 106108 |
| native-sync cps mutex parked waiters=8 public | 65601 / 28624 / 46471 / 53611 | 66196 / 28913 / 37415 / 57736 | 53879 / 23364 / 42313 / 50826 |
| native-sync cps semaphore parked waiters=8 public | 65508 / 28473 / 36907 / 55525 | 65171 / 28533 / 41943 / 55372 | 54199 / 23315 / 37395 / 52368 |
| native-sync async channel parked waiters=8 public | 95788 / 59821 / 75084 / 120724 | 97256 / 60931 / 75953 / 112728 | 81353 / 46539 / 60299 / 91316 |

## Limits

- **Same-worker paired base/head only.** Every base/head comparison in this campaign ran on fixed
  worker `bench3-01a27fa0` (`europe-west4-a`, `n4d-standard-8`, 8 CPUs `0-7`, kernel `6.18.64`,
  AMD EPYC 9B45) with `--pin-cpus none`. The B219 `bench2-01a27fa0` rows of §14.6 are a fixed-worker
  record on `0ec0edb`, not local `guanyin` rows. The local `guanyin` records are §14.1-§14.5
  (measured on `2e95c3a`), §14.7 (W219, `e9f9af5`) and §14.8 (S220, `d4669d0`), plus the P125 local
  pinned-lane measurement record in `tests/pinned-lane-contract.md`; they remain local/indicative and
  are not rewritten or given cross-machine ratios. Those records and the B219 `bench2-01a27fa0`
  fixed-worker rows are different machines and records from `bench3-01a27fa0` and are cited only as
  same-shape references; no cross-machine ratio, speedup or direct comparison is claimed against
  them.
- **No PMU counters or profiles.** `perf` is absent on the worker and
  `/proc/sys/kernel/perf_event_paranoid=2`; `--perf-stat` was not used and no perfstat counters or
  `perf record` profiles back these rows. No separate-host echo measurement was run, so no
  separate-host echo claim is made.
- **Head-only surfaces and reference scope.** Base revision `0ec0edb` has no `machine-fastpath`
  scenario, and the prepared base binary set contained only `perfDispatch`, so machine-fastpath and
  pinnedPrivateBench are head-only on `4dd7281`. The `pinnedPrivateBench --measure` run used the head
  build against its in-process base-replica reference, not a whole-revision base binary; its ratio
  rows are mechanism-scoped, not whole-revision comparisons.
- **Public versus C-direct attribution scope.** Public native-sync rows measure the Lean wrapper and
  executor/carrier choreography in `async` and `cps`; C-direct rows measure the standalone helper
  calling the native `np_sync_*` core with bare waiter nodes. They are different scopes (C-direct
  omits the Lean waiter registration and continuation costs) and are attribution rows, not a claimed
  speedup ratio.
- **Timing rows are printed evidence.** No contract or driver assertion compares elapsed durations,
  percentiles or ratios against a bound; timing values are printed records, never asserted thresholds.
  The driver validates grammar, field order, knob binding, counts and percentile ordering. No
  automated benchmark cadence was added.
- **Disposable fixed worker.** The benchmark ran on the existing disposable fixed worker
  `bench3-01a27fa0`; no worker was created, stopped or deleted by this campaign, and the worker
  lifecycle was not changed by benchmarking.
- **Hang observation.** The head handoff-matrix cycle-2 hang on `4dd7281` (issue #229) is a
  source-level reliability observation, not a timing row; its root cause is not yet isolated, and no
  reliability claim is made for the hung selection (`shared-to-pinned` / handoff `spsc`, `workers=4`,
  `streams=4`, `capacity=64`, `burst=8`, `contention=0`, `tail=none`). Its 123 partial records were
  discarded from the committed stream and retained as evidence outside the repository at
  `~/b222-results/evidence/hang-evidence.txt` and
  `~/b222-results/evidence/b222-handoff-matrix-4dd7281-partial-379.txt`; the exact head group-1
  command was rerun under `timeout --signal=TERM --kill-after=30s 600` as recorded above, and the
  committed two-round key set matches the base stream.
- **Single-worker settings.** Iterations were 200 for handoff-dispatch public, handoff-matrix and
  native-sync, 1000 for handoff-dispatch `ffi` and machine-fastpath, and 100 pairs per handoff batch
  for pinnedPrivateBench; every `bench` selection ran one repeat per invocation and every selection
  has two ABBA rounds per side (four occurrences for overlapping keys). Timing values include the
  driver's reported process and load fields; kernel/futex time is not separated.

## File index

| file | producer | contents |
| --- | --- | --- |
| [`b222-handoff-dispatch-4dd7281.txt`](b222-handoff-dispatch-4dd7281.txt) | `bench/dispatch.sh` (`perfDispatch`) | 288 `BENCH-RECORD` lines, two ABBA rounds, commit `4dd7281`, `cores=8`, `pinning=0-7` |
| [`b222-handoff-dispatch-0ec0edb.txt`](b222-handoff-dispatch-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch`) | 288 `BENCH-RECORD` lines, two ABBA rounds, commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`b222-handoff-matrix-4dd7281.txt`](b222-handoff-matrix-4dd7281.txt) | `bench/dispatch.sh` (`perfDispatch`) | 550 `BENCH-RECORD` lines, two ABBA rounds (cycle 2 retried after hang), commit `4dd7281`, `cores=8`, `pinning=0-7` |
| [`b222-handoff-matrix-0ec0edb.txt`](b222-handoff-matrix-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch`) | 550 `BENCH-RECORD` lines, two ABBA rounds, commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`b222-native-sync-4dd7281.txt`](b222-native-sync-4dd7281.txt) | `bench/dispatch.sh` (`perfDispatch` + `tests/lane-benchmark/native-sync-direct.lean`) | 240 `BENCH-RECORD` lines, public + C-direct, async/cps, two ABBA rounds, commit `4dd7281`, `cores=8`, `pinning=0-7` |
| [`b222-native-sync-0ec0edb.txt`](b222-native-sync-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch` + `tests/lane-benchmark/native-sync-direct.lean`) | 240 `BENCH-RECORD` lines, public + C-direct, async/cps, two ABBA rounds, commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`b222-machine-fastpath-4dd7281.txt`](b222-machine-fastpath-4dd7281.txt) | `bench/dispatch.sh` (`perfDispatch`) | 60 `BENCH-RECORD` lines, 4 operators x 3 modes x 5 cycles, commit `4dd7281`, `cores=8`, `pinning=0-7` |
| [`b222-pinned-private-bench-4dd7281.txt`](b222-pinned-private-bench-4dd7281.txt) | `pinnedPrivateBench --measure` | measured on `4dd7281` in a head-only direct invocation; 300 `pplmeasure` pair rows + 5 ratio rows; raw `pplmeasure` lines carry no commit field |
| [`campaign-b222-4dd7281.md`](campaign-b222-4dd7281.md) | campaign sidecar | this provenance, setup, commands, coverage, load, observed paired results, reference rows, limits and file index |

Driver stderr, evidence, preflight/postflight metadata and status files for the campaign were kept
outside both repositories under `~/b222-results/` on worker `bench3-01a27fa0`, including
`~/b222-results/evidence/hang-evidence.txt` and
`~/b222-results/evidence/b222-handoff-matrix-4dd7281-partial-379.txt` for issue #229.

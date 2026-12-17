# Fixed-worker handoff and native-sync campaign — measured on `0ec0edbd2dc7423331813827f5e03fbebed9c181`

Campaign metadata sidecar for the fixed-worker handoff-dispatch, handoff-matrix and native-sync raw
streams in this directory. The raw `BENCH-RECORD` lines carry `commit`, `kernel`, `cpuPlatform`,
`cores`, `pinning` and `loadBefore`/`loadAfter`; this sidecar records the worker/device provenance,
setup notes, exact commands, load ranges, observed results, attribution rows and limits.

## Provenance

- **Measured commit:** `0ec0edbd2dc7423331813827f5e03fbebed9c181` (`0ec0edb`)
- **Date:** 2026-12-17 (pre-run `date -u` 2026-12-17T15:11:32Z, post-run 2026-12-17T15:12:03Z)
- **Worker:** `bench2-01a27fa0`
- **Zone:** `europe-west4-a`
- **Machine shape:** GCE `n4d-standard-8` (8 vCPU / 32 GB)
- **CPU platform:** AMD EPYC 9B45
- **Kernel:** `6.18.64`
- **OS:** NixOS 26.05 (Yarara)
- **Online CPUs:** `0-7` (`nproc` = 8)
- **Pinning:** every invocation ran with `--pin-cpus none`; every raw record carries `cores=8` and
  `pinning=0-7`.
- **Clean-tree statement:** remote repository `~/b219` was on branch `wi/b219` at
  `0ec0edbd2dc7423331813827f5e03fbebed9c181` before and after the campaign; `git status --porcelain`
  was empty in both captures (`status-before.txt` and `status-after.txt`, 0 lines each). Each driver
  invocation passed `--commit 0ec0edbd2dc7423331813827f5e03fbebed9c181`, and every raw record names
  that commit.
- **Host load at preflight/post:** `0.66/0.61/0.33` before, `0.97/0.70/0.37` after (`perf` absent,
  `/proc/sys/kernel/perf_event_paranoid=2`).

## Setup notes

- **Worker binary interpreter (no source change).** The prebuilt ignored binary
  `.lake/build/bin/perfDispatch` carried the generic ELF interpreter `/lib64/ld-linux-x86-64.so.2`,
  which on this NixOS worker is `stub-ld`; the first dispatch invocation failed with `status=127`
  before printing any record, and direct execution (plain or under `nix develop`) failed the same way.
  `nix develop -c gcc -print-file-name=ld-linux-x86-64.so.2` resolved the loader path
  `/nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2` (the dev
  shell prints a Lean version banner before the path). The interpreter was patched in place with
  `nix develop -c patchelf --set-interpreter /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 .lake/build/bin/perfDispatch`.
  `.lake/` is gitignored (`.gitignore:1`), so the patch touched only the ignored untracked build
  artifact; no tracked source or driver file changed, and the host git tree stayed clean.
- **Native-sync helper under a private loader bind mount (no source change).** For `c-direct` rows,
  `bench/dispatch.sh` compiles `native-sync-direct` fresh in a temporary directory on each
  invocation; the helper inherits the same `/lib64/ld-linux-x86-64.so.2` stub interpreter and failed
  with `status=127` after the public record. The two native-sync invocations ran under an
  unprivileged private mount namespace with only the resolved glibc loader bind-mounted over
  `/lib64/ld-linux-x86-64.so.2`:
  `unshare -rm bash -c "mount --bind /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 /lib64/ld-linux-x86-64.so.2 && cd ~/b219 && M=0ec0edbd2dc7423331813827f5e03fbebed9c181 && for mode in async cps; do bash bench/dispatch.sh --scenario native-sync --mode \"$mode\" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit \"$M\" >> ~/b219-results/native-sync-0ec0edb.txt 2>> ~/b219-results/campaign-0ec0edb.err; done"`
  The bind was confined to that private namespace; no tracked source or driver changed and the
  worker git tree stayed clean; only the two native-sync invocations used the namespace mount.
  Handoff-dispatch and handoff-matrix ran directly against the patched ignored `perfDispatch`.

## Commands

All commands ran from the repository root `~/b219` at `0ec0edb` on worker `bench2-01a27fa0`
(`nix develop -c lake build perfDispatch` had already succeeded before the campaign; helper build
output and skip diagnostics went to stderr). `M` is `0ec0edbd2dc7423331813827f5e03fbebed9c181`.
Driver stdout was appended to the raw file named below; driver stderr (including skip notes and
the native-sync helper build) was captured separately in `~/b219-results/campaign-0ec0edb.err`.
No invocation passed `--perf-stat`.

```bash
M=0ec0edbd2dc7423331813827f5e03fbebed9c181
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 1,8,64,256 --burst 1 --workers 1 --streams 1 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 64 --burst 1,8 --workers 1,2,4 --streams 1,4,16 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake all --capacity 8 --burst 1 --workers 2 --streams 4 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake scheduler --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path public --wake external --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path ffi --capacity 1,8,64,256 --burst 1,8 --tail none --iterations 1000 --repeats 1 --pin-cpus none --commit "$M"

bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8 --burst 1 --workers 2 --streams 1 --contention off --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"

for mode in async cps; do
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
done
```

## Coverage

- **handoff-dispatch (`handoff-dispatch-0ec0edb.txt`, 144 records):** arms `spsc` 41, `mpsc` 39,
  `channel` 39, `home` 25; paths `public` 120, `ffi` 24; wake modes `scheduler` 104, `native-poll`
  3, `external` 13, `none` 24; capacities `1` 10, `8` 42, `64` 82, `256` 10; bursts `1` 74, `8` 70;
  workers `1` 64, `2` 56, `4` 24; streams `1` 64, `4` 56, `16` 24; tails `none` 129, `close` 7,
  `drain` 6, `cancel` 2; iterations 200 on 120 records and 1000 on the 24 `ffi` records.
- **handoff-matrix (`handoff-matrix-0ec0edb.txt`, 275 records):** routes `pinned-to-shared` 66,
  `shared-to-pinned` 105, `external` 104; handoffs `inline` 66, `shared` 33, `mailbox` 34, `spsc`
  72, `mpsc` 70; contention `0` 147, `1` 128; capacities `8` 147, `64` 128; bursts `1` 147, `8` 128;
  workers `2` 147, `4` 128; streams `1` 147, `4` 128; tails `none` 264, `close` 5, `drain` 4,
  `cancel` 2; iterations 200.
- **native-sync (`native-sync-0ec0edb.txt`, 120 records):** both `async` (60) and `cps` (60);
  families `channel` 48, `mutex` 36, `semaphore` 36; paths `public` 60, `c-direct` 60; cases
  `contention` 36, `parked` 36, `cancel` 36, `close` 12; waiters `1` 40, `2` 40, `8` 40;
  iterations 200.
- **Comparison with B218 baseline:** the B218 campaign (`bench/results/campaign-2e95c3a.md`)
  recorded 144 / 275 / 120 records for handoff-dispatch / handoff-matrix / native-sync. This rerun
  observed the same 144 / 275 / 120 records, and every field distribution above matches the B218
  inventory exactly; no count differences were observed. Unsupported combinations appeared only as
  stderr skip notes.
- **Skip notes (39 `dispatch.sh: skipping ... (not supported)` lines in stderr):**
  - `handoff-dispatch` (8): `home` wake `native-poll`/`external` (2); `mpsc`/`channel` tail
    `cancel` (4 across the two tail sweeps); `home` tail `drain`/`cancel` (2).
  - `handoff-matrix` (27): unsupported route×handoff pairs (`pinned-to-shared` with
    `mailbox`/`spsc`/`mpsc`, `shared-to-pinned` with `inline`/`shared`, `external` with
    `shared`/`mailbox`) and unsupported tail pairs (`inline`/`shared` only `none`, `mailbox`
    `none`/`close`, `mpsc` no `cancel`).
  - `native-sync` (4): `mutex` and `semaphore` have no `close` case (one each per mode).
  - The same stderr log also carries `dispatch.sh: building native-sync-direct helper` twice and
    `lake build`/linter output; no record lines were emitted to stderr.

## Load ranges recorded by the runs

- **handoff-dispatch:** 1-minute 0.66–0.77, 5-minute 0.61–0.64, 15-minute 0.33–0.34.
- **handoff-matrix:** 1-minute 0.70–1.05, 5-minute 0.63–0.70, 15-minute 0.33–0.36.
- **native-sync:** 1-minute 0.97–0.97, 5-minute 0.69–0.70, 15-minute 0.36–0.37.
- **Campaign overall:** 1-minute 0.66–1.05, 5-minute 0.61–0.70, 15-minute 0.33–0.37.

## Observed results

Rows below are selected diagnostic readings from the raw files; every raw line carries `wallNs`,
`nsPerOp`, `processWallMs`, `processCpu*Ms`, `samples` and nearest-rank `p50Ns`/`p99Ns`/`p999Ns`.
Timing rows are printed and compared, never asserted thresholds, and no ratio is claimed across
invocations.

### handoff-dispatch: minimum `nsPerOp` per path / wake mode / arm (`tail=none`)

Settings are `workers/streams/capacity/burst`; values are `nsPerOp / p50Ns / p99Ns / p999Ns`.

| path / wakeMode / arm | settings | nsPerOp / p50 / p99 / p999 |
| --- | --- | --- |
| ffi / none / channel | 1/1/1/1 | 213 / 160 / 200 / 411 |
| ffi / none / mpsc | 1/1/64/1 | 251 / 200 / 230 / 531 |
| ffi / none / spsc | 1/1/1/1 | 139 / 80 / 120 / 381 |
| public / external / channel | 2/4/8/1 | 4865 / 16314 / 36985 / 40751 |
| public / external / mpsc | 2/4/8/1 | 9110 / 34080 / 56955 / 92287 |
| public / external / spsc | 2/4/8/1 | 8860 / 29714 / 77675 / 113038 |
| public / native-poll / channel | 2/4/8/1 | 7942 / 27411 / 59858 / 64085 |
| public / native-poll / mpsc | 2/4/8/1 | 10289 / 37556 / 61111 / 73048 |
| public / native-poll / spsc | 2/4/8/1 | 7372 / 23275 / 57706 / 106297 |
| public / scheduler / channel | 4/4/64/8 | 6828 / 24146 / 52217 / 62312 |
| public / scheduler / home | 2/4/8/1 | 14349 / 26600 / 79828 / 1499330 |
| public / scheduler / mpsc | 4/4/64/8 | 9116 / 31086 / 73469 / 77644 |
| public / scheduler / spsc | 4/4/64/1 | 5151 / 16975 / 42813 / 57235 |

### handoff-dispatch: `spsc`, public `scheduler`, capacity sweep (`workers=1, streams=1, burst=1, tail=none`)

| capacity | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- |
| 1 | 10703 | 9684 | 17816 | 36323 |
| 8 | 11312 | 9695 | 27301 | 44947 |
| 64 | 11100 | 9965 | 21342 | 36564 |
| 256 | 10615 | 9604 | 14451 | 36214 |

### handoff-dispatch: `external` wake tails (`capacity=8, burst=8, workers=2, streams=4`)

| arm | tail | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- | --- |
| channel | close | 24252 | 7050 | 19269 | 24977 |
| channel | drain | 12877 | 37506 | 63364 | 359252 |
| channel | none | 6519 | 22804 | 42223 | 50825 |
| mpsc | close | 22843 | 5278 | 12278 | 18567 |
| mpsc | drain | 10651 | 40420 | 68962 | 74811 |
| mpsc | none | 10594 | 39889 | 57575 | 100869 |
| spsc | cancel | 23160 | 4146 | 11958 | 17616 |
| spsc | close | 25029 | 4006 | 12959 | 20030 |
| spsc | drain | 11857 | 32858 | 113137 | 373093 |
| spsc | none | 13064 | 38437 | 80809 | 319703 |

### handoff-matrix: minimum `nsPerOp` per route / handoff (`tail=none`)

Settings are `workers/streams/capacity/burst`, with contention shown as `cont=`.

| route / handoff | settings | nsPerOp / p50 / p99 / p999 |
| --- | --- | --- |
| external / inline | 2/1/64/1 cont=0 | 5091 / 4407 / 15614 / 42204 |
| external / mpsc | 2/4/64/1 cont=0 | 8994 / 33161 / 79962 / 88896 |
| external / spsc | 4/4/64/1 cont=0 | 8758 / 30877 / 64458 / 82146 |
| pinned-to-shared / inline | 4/4/8/1 cont=0 | 1212 / 180 / 1202 / 6469 |
| pinned-to-shared / shared | 2/4/8/1 cont=0 | 6754 / 24727 / 39509 / 42683 |
| shared-to-pinned / mailbox | 2/1/8/1 cont=0 | 19088 / 17676 / 34471 / 76663 |
| shared-to-pinned / mpsc | 2/4/8/1 cont=0 | 13067 / 49674 / 67560 / 68532 |
| shared-to-pinned / spsc | 2/4/64/1 cont=0 | 8564 / 28903 / 72237 / 116052 |

### handoff-matrix: contention comparison (`capacity=64, burst=1, workers=2, streams=1, tail=none`)

| route | handoff | contention | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- | --- | --- |
| external | inline | 0 | 5091 | 4407 | 15614 | 42204 |
| external | inline | 1 | 19591 | 18167 | 33131 | 70598 |
| external | mpsc | 0 | 13905 | 12740 | 21673 | 95336 |
| external | mpsc | 1 | 28503 | 26941 | 42765 | 90658 |
| external | spsc | 0 | 15795 | 13922 | 27481 | 148888 |
| external | spsc | 1 | 28889 | 26390 | 49606 | 110849 |
| pinned-to-shared | inline | 0 | 1224 | 171 | 2313 | 11677 |
| pinned-to-shared | inline | 1 | 2349 | 1402 | 6570 | 11767 |
| pinned-to-shared | shared | 0 | 9380 | 7942 | 17616 | 40841 |
| pinned-to-shared | shared | 1 | 7823 | 6360 | 19599 | 41221 |
| shared-to-pinned | mailbox | 0 | 19239 | 18127 | 34341 | 65246 |
| shared-to-pinned | mailbox | 1 | 23260 | 18287 | 60389 | 506129 |
| shared-to-pinned | mpsc | 0 | 14158 | 13049 | 22335 | 47333 |
| shared-to-pinned | mpsc | 1 | 26818 | 25559 | 42575 | 54303 |
| shared-to-pinned | spsc | 0 | 13038 | 12138 | 21903 | 53890 |
| shared-to-pinned | spsc | 1 | 26815 | 25658 | 33781 | 58017 |

### handoff-matrix: tails (`workers=2, streams=1, contention=0`)

| route | handoff | tail | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- | --- | --- |
| external | mpsc | close | 23192 | 2614 | 19209 | 21413 |
| external | mpsc | drain | 14510 | 13050 | 37487 | 83648 |
| external | spsc | cancel | 22489 | 1833 | 7031 | 13491 |
| external | spsc | close | 25820 | 1873 | 8353 | 12158 |
| external | spsc | drain | 15852 | 13991 | 26240 | 148786 |
| shared-to-pinned | mailbox | close | 40208 | 25699 | 43907 | 79642 |
| shared-to-pinned | mpsc | close | 4679 | 2273 | 16275 | 19359 |
| shared-to-pinned | mpsc | drain | 14262 | 12970 | 28243 | 50828 |
| shared-to-pinned | spsc | cancel | 4164 | 1663 | 7422 | 17697 |
| shared-to-pinned | spsc | close | 4419 | 1663 | 3335 | 12429 |
| shared-to-pinned | spsc | drain | 12747 | 11908 | 25839 | 55234 |

### native-sync: public versus C-direct attribution

Each cell is `nsPerOp / p50Ns / p99Ns / p999Ns`. `public` is the Lean wrapper and machine/carrier
choreography; `c-direct` is the standalone helper calling the native `np_sync_*` core with bare
wait nodes. The two columns measure different scopes (see Limits) and are attribution rows, not a
claimed speedup ratio.

| mode | family | case | waiters | public | c-direct |
| --- | --- | --- | --- | --- | --- |
| async | channel | cancel | 1 | 18978 / 8453 / 21192 / 62515 | 843 / 160 / 201 / 1762 |
| async | channel | cancel | 2 | 31043 / 14402 / 28934 / 61934 | 995 / 200 / 271 / 1833 |
| async | channel | cancel | 8 | 94175 / 47392 / 73122 / 134965 | 1835 / 431 / 501 / 2253 |
| async | channel | close | 1 | 13742 / 5969 / 16726 / 75214 | 794 / 150 / 211 / 1783 |
| async | channel | close | 2 | 20322 / 9324 / 19130 / 29284 | 931 / 181 / 281 / 1933 |
| async | channel | close | 8 | 62658 / 29284 / 43757 / 48523 | 1751 / 421 / 611 / 1632 |
| async | channel | contention | 1 | 4321 / 1652 / 6410 / 84028 | 4498 / 3776 / 6140 / 9755 |
| async | channel | contention | 2 | 3862 / 1493 / 4707 / 85119 | 4576 / 4146 / 29585 / 308099 |
| async | channel | contention | 8 | 3813 / 1432 / 6751 / 18148 | 6738 / 5398 / 552812 / 834320 |
| async | channel | parked | 1 | 14337 / 6170 / 9645 / 33111 | 832 / 180 / 271 / 1593 |
| async | channel | parked | 2 | 26126 / 13801 / 26480 / 55464 | 994 / 220 / 301 / 1903 |
| async | channel | parked | 8 | 95788 / 59821 / 75084 / 120724 | 1878 / 460 / 551 / 2143 |
| async | mutex | cancel | 1 | 21547 / 9815 / 19039 / 67143 | 785 / 180 / 241 / 1672 |
| async | mutex | cancel | 2 | 36798 / 17076 / 34142 / 87333 | 953 / 211 / 270 / 1792 |
| async | mutex | cancel | 8 | 118079 / 58038 / 113663 / 150529 | 1728 / 450 / 521 / 2163 |
| async | mutex | contention | 1 | 2708 / 581 / 2904 / 4006 | 704 / 91 / 150 / 1692 |
| async | mutex | contention | 2 | 2626 / 560 / 4467 / 14442 | 804 / 91 / 161 / 1363 |
| async | mutex | contention | 8 | 2500 / 551 / 1602 / 5028 | 3253 / 200 / 3625 / 7051 |
| async | mutex | parked | 1 | 14335 / 6080 / 10205 / 39800 | 1005 / 280 / 350 / 2063 |
| async | mutex | parked | 2 | 21574 / 9264 / 19069 / 36335 | 899 / 230 / 301 / 1843 |
| async | mutex | parked | 8 | 63184 / 28443 / 36366 / 54843 | 1767 / 471 / 672 / 2093 |
| async | semaphore | cancel | 1 | 19148 / 8413 / 21864 / 51839 | 795 / 170 / 230 / 1733 |
| async | semaphore | cancel | 2 | 30479 / 14251 / 50107 / 65429 | 923 / 191 / 310 / 1733 |
| async | semaphore | cancel | 8 | 96698 / 48324 / 97298 / 140244 | 1744 / 431 / 481 / 2113 |
| async | semaphore | contention | 1 | 2774 / 581 / 2894 / 3876 | 726 / 100 / 141 / 1422 |
| async | semaphore | contention | 2 | 2561 / 561 / 2504 / 3606 | 753 / 100 / 2073 / 2764 |
| async | semaphore | contention | 8 | 2549 / 551 / 1753 / 4537 | 2444 / 3295 / 25679 / 32359 |
| async | semaphore | parked | 1 | 14698 / 6219 / 15023 / 31688 | 809 / 180 / 321 / 1732 |
| async | semaphore | parked | 2 | 21748 / 9334 / 19910 / 44688 | 952 / 211 / 280 / 1853 |
| async | semaphore | parked | 8 | 64684 / 29184 / 41043 / 57697 | 1860 / 461 / 791 / 2134 |
| cps | channel | cancel | 1 | 20136 / 9374 / 15704 / 61133 | 914 / 180 / 221 / 1643 |
| cps | channel | cancel | 2 | 32258 / 15774 / 24227 / 69746 | 1032 / 200 / 320 / 9074 |
| cps | channel | cancel | 8 | 111901 / 56606 / 66120 / 125821 | 1940 / 431 / 681 / 2234 |
| cps | channel | close | 1 | 14688 / 6159 / 14732 / 26801 | 768 / 150 / 230 / 1352 |
| cps | channel | close | 2 | 22440 / 9474 / 18888 / 33371 | 928 / 181 / 260 / 1882 |
| cps | channel | close | 8 | 73180 / 31478 / 46120 / 55104 | 1794 / 431 / 631 / 2103 |
| cps | channel | contention | 1 | 2762 / 601 / 2684 / 8342 | 4016 / 3355 / 6160 / 9244 |
| cps | channel | contention | 2 | 2408 / 561 / 1742 / 7902 | 4578 / 4397 / 20741 / 292775 |
| cps | channel | contention | 8 | 2303 / 521 / 1342 / 8253 | 7526 / 5718 / 574223 / 665943 |
| cps | channel | parked | 1 | 16549 / 7111 / 12910 / 33361 | 840 / 180 / 260 / 1653 |
| cps | channel | parked | 2 | 34966 / 21162 / 31708 / 58769 | 1017 / 231 / 341 / 2203 |
| cps | channel | parked | 8 | 261037 / 215077 / 267397 / 275279 | 1914 / 461 / 781 / 11007 |
| cps | mutex | cancel | 1 | 20704 / 9424 / 26180 / 60251 | 876 / 191 / 311 / 1763 |
| cps | mutex | cancel | 2 | 31813 / 15564 / 30957 / 66331 | 909 / 210 / 310 / 1622 |
| cps | mutex | cancel | 8 | 98820 / 52940 / 61283 / 102506 | 1856 / 461 / 551 / 2173 |
| cps | mutex | contention | 1 | 2273 / 271 / 2284 / 3786 | 815 / 90 / 200 / 1783 |
| cps | mutex | contention | 2 | 2077 / 251 / 2504 / 4446 | 909 / 120 / 1863 / 1983 |
| cps | mutex | contention | 8 | 1898 / 241 / 1322 / 3996 | 1859 / 611 / 17557 / 22234 |
| cps | mutex | parked | 1 | 14525 / 6150 / 18007 / 28473 | 758 / 200 / 300 / 1662 |
| cps | mutex | parked | 2 | 22143 / 9394 / 23446 / 36666 | 947 / 230 / 370 / 6930 |
| cps | mutex | parked | 8 | 65601 / 28624 / 46471 / 53611 | 1763 / 461 / 531 / 1883 |
| cps | semaphore | cancel | 1 | 18947 / 9054 / 17216 / 56816 | 762 / 160 / 201 / 1633 |
| cps | semaphore | cancel | 2 | 30724 / 15193 / 33671 / 113943 | 903 / 191 / 240 / 2084 |
| cps | semaphore | cancel | 8 | 98231 / 52039 / 83436 / 102425 | 1756 / 440 / 651 / 2484 |
| cps | semaphore | contention | 1 | 2310 / 271 / 2634 / 4407 | 668 / 90 / 200 / 1482 |
| cps | semaphore | contention | 2 | 2209 / 251 / 2644 / 4047 | 1066 / 752 / 1743 / 2183 |
| cps | semaphore | contention | 8 | 1864 / 241 / 1172 / 4146 | 5809 / 3064 / 34232 / 56555 |
| cps | semaphore | parked | 1 | 14492 / 6149 / 13060 / 28373 | 794 / 180 / 290 / 1933 |
| cps | semaphore | parked | 2 | 21723 / 9344 / 15213 / 35123 | 909 / 211 / 271 / 1873 |
| cps | semaphore | parked | 8 | 65508 / 28473 / 36907 / 55525 | 1851 / 441 / 611 / 26701 |

## Limits

- **Fixed cloud worker, separate from the local guanyin campaign.** This campaign ran on worker
  `bench2-01a27fa0` (`europe-west4-a`, `n4d-standard-8`, 8 online CPUs `0-7`, kernel `6.18.64`,
  AMD EPYC 9B45) with `--pin-cpus none`; raw records carry `cores=8`, `pinning=0-7`,
  `kernel=6.18.64`, `cpuPlatform=AMD EPYC 9B45`. The earlier `2e95c3a` campaign in this directory
  (`bench/results/campaign-2e95c3a.md`) ran on local shared host `guanyin` and remains the
  indicative/local record; this rerun adds fixed-worker records and claims no cross-machine ratio or
  comparison against those local rows.
- **Single repeat, 200 or 1000 iterations.** Every selection ran once (`repeats=1`); public and
  matrix rows used `iterations=200` and `ffi` rows `iterations=1000`. A single reading is one sample,
  not a ratio; no paired ratio or speedup claim is made across rows or invocations.
- **No perfstat counters or profiles.** `perf` is absent on the worker and
  `/proc/sys/kernel/perf_event_paranoid=2`; `--perf-stat` was not used and no PMU counters or
  `perf record` profiles back these rows. No perfstat or profiling claim is made.
- **Worker binary setup.** The ignored untracked `.lake/build/bin/perfDispatch` had its ELF
  interpreter patched to the resolved Nix store glibc loader, and the two native-sync invocations ran
  under a private `unshare -rm` mount of that loader for the fresh tmpdir-built helper; no tracked
  source, driver or `PerfDispatch` code changed, and the measured commit remains `0ec0edb`.
- **Wake modes.** `scheduler` and `native-poll` public rows use `Runtime.SharedWake` registrations on
  fixed shared workers; `scheduler` parks the owner computation through the carrier scheduler,
  `native-poll` uses the staged carrier native-poll boundary (`Runtime.Leaf.awaitSignal` +
  `Sched.Executor.setCarrierWake`). `external` rows use `Runtime.ExternalWorker` on one dedicated OS
  thread: MPSC attaches the owner through `Mpsc.attachOwner` with the registration target, SPSC uses
  an explicit `SpscConsumer.deliverWake` pump on the external thread (not an autonomous blocking SPSC
  consumer), and channel spawns a receiver task on the external worker (no lane-handoff
  registration). `ExternalWorker` has one short target-local mutex over its queue/admission, so a
  producer may briefly block on that lock; `shutdownAndWait` runs outside the timed span after work
  settles. `home`/mailbox are not supported on `native-poll`/`external`.
- **Tails.** `close` and `cancel` construct a fresh handoff inside the iteration loop before the
  sample timestamp (outside the timed span); `drain` reuses the open handoff. `channel`/`home` have
  no `cancel` tail; `mpsc` close seals data and control before `Mpsc.finish` reaches `.settled`.
- **Native-sync attribution scope.** Public rows measure `Task.Sync.Channel`/`Mutex`/`Semaphore`
  through the Lean wrapper and executor/carrier choreography in `async` (compiled `async def` +
  `awaitOp`) and `cps` (hand-written `Task.EAsync`). C-direct rows measure the standalone helper's
  direct `np_sync_*` calls in `tests/lane-benchmark/native-sync-direct.lean`; the helper
  re-declares the private C ABI names with local result-type mirrors, uses stock Lean tasks for
  contention, and bare native waiter nodes without attached Lean `Waiter` descriptors for
  parked/cancel/close. C calls are synchronous at the C layer, so `async`/`cps` is a pairing label
  there, not a machine distinction. C-direct cancel/parked/close omit the Lean waiter registration
  and continuation costs that public rows include, so those columns are attribution scopes rather
  than equivalent implementations.
- **Compiled async cancel.** In the public `async` cancel case each round uses a fresh primitive and
  the compiled task machine/finalizer settles while the inner `awaitOp` waiter is retired with that
  round's primitive; the record verifies cancellation settlement and cleanup counts without a timing
  threshold.
- **FFI baselines.** `path=ffi` rows are single-thread public Lean FFI baselines
  (`SpscProducer.tryOffer`/`SpscConsumer.tryTake`, `Mpsc.tryOffer`/`takeDataBatch`/`settleInFlight`,
  `Channel.trySend`/`tryRecv`) with `workers=1`, `streams=1`, `wakeMode=none`; they include Lean/FFI
  wrapper overhead and no executor wake.
- **Timing rows are printed evidence.** No contract or driver assertion compares elapsed durations,
  percentiles or ratios against a bound; contract checks cover grammar, field order, knob binding,
  counts, percentile ordering and refusal classes only. No runtime timing source changed for this
  campaign (`0ec0edb` was measured as prebuilt).

## File index

| file | producer | contents |
| --- | --- | --- |
| [`handoff-dispatch-0ec0edb.txt`](handoff-dispatch-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch`) | 144 `BENCH-RECORD` lines covering public scheduler/native-poll/external and ffi arms across capacities 1/8/64/256, bursts 1/8, workers 1/2/4, streams 1/4/16 and tails none/close/drain/cancel, all commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`handoff-matrix-0ec0edb.txt`](handoff-matrix-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch`) | 275 `BENCH-RECORD` lines covering pinned-to-shared/shared-to-pinned/external routes, inline/shared/mailbox/spsc/mpsc handoffs, capacities 8/64, bursts 1/8, workers 2/4, streams 1/4, contention 0/1 and tails none/close/drain/cancel, all commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`native-sync-0ec0edb.txt`](native-sync-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch` + `tests/lane-benchmark/native-sync-direct.lean`) | 120 `BENCH-RECORD` lines in paired public/c-direct order: 60 `async` + 60 `cps`, families channel/mutex/semaphore, cases contention/parked/cancel/close, waiters 1/2/8, all commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| `campaign-0ec0edb.md` | campaign record | this metadata sidecar: provenance, setup notes, commands, coverage, load ranges, observed p50/p99/p999 and attribution rows, limits and file index |

Driver stderr for the campaign (skip notes, helper build output) was captured outside the tracked tree
at `~/b219-results/campaign-0ec0edb.err` on the worker.

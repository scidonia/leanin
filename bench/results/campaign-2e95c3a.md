# Handoff and native-sync instrumentation campaign — measured on `2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`

Campaign metadata sidecar for the B218 raw streams in this directory. The raw `BENCH-RECORD` lines carry
`commit`, `kernel`, `cpuPlatform`, `cores`, `pinning` and `loadBefore`/`loadAfter`; this sidecar records the
worker/device provenance, exact commands, load ranges, observed results, attribution rows and limits.

## Provenance

- **Measured commit:** `2e95c3a8859c3ba7c62f70b6897ef8422eeb8346` (`2e95c3a`)
- **Prerequisite commit:** `bec0b2a` (I217 S1 public wake adapters), merged into `wi/b218` at `c893760`
- **Date:** 2026-12-17
- **Branch:** `wi/b218`
- **Clean-tree statement:** worktree clean (`git status --porcelain` empty) at `2e95c3a` before and after the
  campaign; each driver invocation passed `--commit 2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`, and every raw
  record names that commit.
- **Host:** `guanyin` (local workstation; no cloud worker or zone)
- **Machine shape:** local host with 32 online logical CPUs
- **CPU platform:** AMD Ryzen 9 7950X3D 16-Core Processor
- **Kernel:** `6.18.67` (`#1-NixOS SMP PREEMPT_DYNAMIC @1796515771 x86_64`)
- **OS:** NixOS 27.05 (Axolotl)
- **Pinning:** every invocation ran with `--pin-cpus none`; records carry `cores=32` and `pinning=0-31`

## Commands

All commands ran from the repository root at `2e95c3a` after
`nix develop -c lake build perfDispatch` had succeeded. `M` is
`2e95c3a8859c3ba7c62f70b6897ef8422eeb8346` and `<sha>` is `2e95c3a`. Driver stdout was redirected to the raw
file; driver stderr (skip notes and helper build output) was captured separately.

```bash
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

The driver filtered unsupported combinations and printed skip notes on stderr:

- `handoff-dispatch --wake all`: `home` has no `native-poll` or `external` arm; those combinations were skipped.
- `handoff-dispatch --tail none,close,drain,cancel`: `mpsc`/`channel` have no `cancel`, `home` has only
  `none`/`close`, `mpsc`/`channel` have no `cancel`; those combinations were skipped.
- `handoff-matrix`: unsupported route×handoff pairs (`pinned-to-shared` with `mailbox`/`spsc`/`mpsc`,
  `shared-to-pinned` with `inline`/`shared`, `external` with `shared`/`mailbox`) and unsupported tail pairs
  (`inline`/`shared` only `none`; `mailbox` `none`/`close`; `mpsc` no `cancel`) were skipped.
- `native-sync`: `mutex` and `semaphore` have no `close` case; those combinations were skipped.

## Coverage

- **handoff-dispatch (`handoff-dispatch-2e95c3a.txt`, 144 records):** arms `spsc` 41, `mpsc` 39, `channel`
  39, `home` 25; paths `public` 120, `ffi` 24; wake modes `scheduler` 104, `native-poll` 3, `external` 13,
  `none` 24; capacities `1` 10, `8` 42, `64` 82, `256` 10; bursts `1` 74, `8` 70; workers `1` 64, `2` 56,
  `4` 24; streams `1` 64, `4` 56, `16` 24; tails `none` 129, `close` 7, `drain` 6, `cancel` 2.
- **handoff-matrix (`handoff-matrix-2e95c3a.txt`, 275 records):** routes `pinned-to-shared` 66,
  `shared-to-pinned` 105, `external` 104; handoffs `inline` 66, `shared` 33, `mailbox` 34, `spsc` 72,
  `mpsc` 70; contention `0` 147, `1` 128; capacities `8` 147, `64` 128; bursts `1` 147, `8` 128; workers
  `2` 147, `4` 128; streams `1` 147, `4` 128; tails `none` 264, `close` 5, `drain` 4, `cancel` 2.
- **native-sync (`native-sync-2e95c3a.txt`, 120 records):** both `async` and `cps`; families `channel` 48,
  `mutex` 36, `semaphore` 36; paths `public` 60, `c-direct` 60; cases `contention` 36, `parked` 36,
  `cancel` 36, `close` 12; waiters `1` 40, `2` 40, `8` 40.

## Load ranges recorded by the runs

- **handoff-dispatch:** 1-minute 1.19–3.02, 5-minute 2.47–2.80, 15-minute 2.78–2.89.
- **handoff-matrix:** 1-minute 2.86–4.38, 5-minute 2.77–3.16, 15-minute 2.88–3.00.
- **native-sync:** 1-minute 3.70–4.28, 5-minute 3.08–3.23, 15-minute 2.98–3.03.
- **Campaign overall:** 1-minute 1.19–4.38, 5-minute 2.47–3.23, 15-minute 2.78–3.03.

## Observed results

Rows below are selected diagnostic readings from the raw files; every raw line carries `wallNs`, `nsPerOp`,
`processWallMs`, `processCpu*Ms`, `samples` and nearest-rank `p50Ns`/`p99Ns`/`p999Ns`. Timing rows are
printed and compared, never asserted thresholds, and no ratio is claimed across invocations.

### handoff-dispatch: minimum `nsPerOp` per path / wake mode / arm (`tail=none`)

Settings are `workers/streams/capacity/burst`; values are `nsPerOp / p50Ns / p99Ns / p999Ns`.

| path / wakeMode / arm | settings | nsPerOp / p50 / p99 / p999 |
| --- | --- | --- |
| ffi / none / channel | 1/1/64/1 | 128 / 80 / 231 / 331 |
| ffi / none / mpsc | 1/1/1/1 | 164 / 120 / 160 / 261 |
| ffi / none / spsc | 1/1/8/1 | 93 / 50 / 131 / 180 |
| public / external / channel | 2/4/8/1 | 5147 / 18575 / 29015 / 43042 |
| public / external / mpsc | 2/4/8/1 | 7277 / 24827 / 75655 / 85122 |
| public / external / spsc | 2/4/8/8 | 12130 / 40487 / 88569 / 173210 |
| public / native-poll / channel | 2/4/8/1 | 7442 / 27432 / 58601 / 63250 |
| public / native-poll / mpsc | 2/4/8/1 | 19080 / 71236 / 143062 / 167980 |
| public / native-poll / spsc | 2/4/8/1 | 14381 / 50195 / 78550 / 83830 |
| public / scheduler / channel | 1/1/256/1 | 6898 / 6492 / 10640 / 17914 |
| public / scheduler / home | 1/4/64/1 | 12547 / 47841 / 63972 / 65465 |
| public / scheduler / mpsc | 1/1/1/1 | 8086 / 7615 / 11632 / 24827 |
| public / scheduler / spsc | 4/4/64/1 | 4715 / 15079 / 29035 / 31430 |

### handoff-dispatch: `spsc`, public `scheduler`, capacity sweep (`workers=1, streams=1, burst=1, tail=none`)

| capacity | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- |
| 1 | 8123 | 7475 | 11332 | 23816 |
| 8 | 8329 | 7574 | 14057 | 27262 |
| 64 | 8794 | 7855 | 13436 | 26601 |
| 256 | 9473 | 8125 | 13455 | 28124 |

### handoff-dispatch: `external` wake tails (`capacity=8, burst=8, workers=2, streams=4`)

| arm | tail | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- | --- |
| channel | close | 32582 | 9909 | 20038 | 20889 |
| channel | drain | 15459 | 46568 | 142241 | 587008 |
| channel | none | 10981 | 40708 | 60616 | 75324 |
| mpsc | close | 33465 | 7465 | 15219 | 20188 |
| mpsc | drain | 18816 | 69392 | 117574 | 123435 |
| mpsc | none | 10415 | 39655 | 55516 | 67488 |
| spsc | cancel | 34885 | 5380 | 14898 | 19577 |
| spsc | close | 31787 | 4939 | 12604 | 17172 |
| spsc | drain | 19970 | 58852 | 92827 | 545098 |
| spsc | none | 12130 | 40487 | 88569 | 173210 |

### handoff-matrix: minimum `nsPerOp` per route / handoff (`tail=none`)

Settings are `workers/streams/capacity/burst`, with contention shown as `cont=`.

| route / handoff | settings | nsPerOp / p50 / p99 / p999 |
| --- | --- | --- |
| external / inline | 2/1/64/1 cont=0 | 3761 / 3005 / 9888 / 27272 |
| external / mpsc | 2/4/8/1 cont=0 | 7444 / 26651 / 58111 / 66296 |
| external / spsc | 2/4/64/8 cont=0 | 9113 / 28143 / 46880 / 186124 |
| pinned-to-shared / inline | 2/1/8/1 cont=0 | 1372 / 161 / 3487 / 7745 |
| pinned-to-shared / shared | 4/4/64/1 cont=0 | 5971 / 18876 / 46709 / 132032 |
| shared-to-pinned / mailbox | 2/1/8/1 cont=0 | 17075 / 15649 / 22803 / 45957 |
| shared-to-pinned / mpsc | 2/4/8/1 cont=0 | 10838 / 41229 / 65284 / 72428 |
| shared-to-pinned / spsc | 4/4/64/8 cont=0 | 10749 / 39254 / 56607 / 62409 |

### handoff-matrix: contention comparison (`capacity=64, burst=1, workers=2, streams=1, tail=none`)

| route | handoff | contention | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- | --- | --- |
| external | inline | 0 | 3761 | 3005 | 9888 | 27272 |
| external | inline | 1 | 14940 | 14317 | 19557 | 43613 |
| pinned-to-shared | inline | 0 | 2123 | 210 | 3757 | 5921 |
| pinned-to-shared | inline | 1 | 3527 | 2094 | 6081 | 12154 |
| pinned-to-shared | shared | 0 | 18074 | 16532 | 30939 | 38453 |
| pinned-to-shared | shared | 1 | 8708 | 7484 | 16401 | 35197 |
| shared-to-pinned | spsc | 0 | 24240 | 23014 | 35547 | 36299 |
| shared-to-pinned | spsc | 1 | 34052 | 32592 | 48212 | 74011 |

### handoff-matrix: tails (`workers=2, streams=1, contention=0`)

| route | handoff | tail | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- | --- | --- |
| external | mpsc | close | 35705 | 3497 | 8436 | 20759 |
| external | mpsc | drain | 20843 | 20599 | 32502 | 47641 |
| external | spsc | cancel | 36963 | 2675 | 10049 | 24997 |
| external | spsc | close | 39984 | 2725 | 8937 | 42722 |
| external | spsc | drain | 21820 | 20098 | 54725 | 101203 |
| shared-to-pinned | mailbox | close | 60453 | 41219 | 66136 | 74522 |
| shared-to-pinned | mpsc | close | 6408 | 3397 | 12444 | 30728 |
| shared-to-pinned | mpsc | drain | 22399 | 20929 | 35979 | 41119 |
| shared-to-pinned | spsc | cancel | 7433 | 2385 | 6713 | 17343 |
| shared-to-pinned | spsc | close | 6586 | 2725 | 6002 | 9969 |
| shared-to-pinned | spsc | drain | 23049 | 20289 | 33353 | 37331 |

### native-sync: public versus C-direct attribution

Each cell is `nsPerOp / p50Ns / p99Ns / p999Ns`. `public` is the Lean wrapper and machine/carrier
choreography; `c-direct` is the standalone helper calling the native `np_sync_*` core with bare wait nodes.
The two columns measure different scopes (see Limits) and are attribution rows, not a claimed speedup ratio.

| mode | family | case | waiters | public | c-direct |
| --- | --- | --- | --- | --- | --- |
| async | channel | cancel | 1 | 16965 / 7374 / 11432 / 39695 | 1695 / 371 / 761 / 851 |
| async | channel | cancel | 2 | 29756 / 12183 / 26079 / 57580 | 1168 / 251 / 320 / 1392 |
| async | channel | cancel | 8 | 78336 / 36029 / 79531 / 107765 | 2038 / 441 / 651 / 1242 |
| async | channel | close | 1 | 10449 / 4428 / 6703 / 22193 | 934 / 170 / 250 / 1012 |
| async | channel | close | 2 | 15961 / 6733 / 10830 / 26982 | 1172 / 240 / 441 / 1513 |
| async | channel | close | 8 | 48809 / 20359 / 26651 / 41879 | 1895 / 401 / 481 / 1513 |
| async | channel | contention | 1 | 5386 / 2695 / 6813 / 80894 | 5280 / 4679 / 8075 / 8186 |
| async | channel | contention | 2 | 4815 / 1783 / 8216 / 12975 | 6586 / 6022 / 39355 / 579684 |
| async | channel | contention | 8 | 2470 / 931 / 4368 / 7995 | 8263 / 6763 / 717987 / 917958 |
| async | channel | parked | 1 | 16138 / 6682 / 12855 / 27262 | 1129 / 231 / 371 / 1082 |
| async | channel | parked | 2 | 22825 / 11071 / 20248 / 39225 | 1411 / 300 / 411 / 1553 |
| async | channel | parked | 8 | 74072 / 44164 / 77808 / 108988 | 2187 / 501 / 582 / 1253 |
| async | mutex | cancel | 1 | 18282 / 8336 / 13195 / 43834 | 993 / 221 / 261 / 761 |
| async | mutex | cancel | 2 | 31151 / 14778 / 24216 / 57199 | 1485 / 361 / 411 / 842 |
| async | mutex | cancel | 8 | 92588 / 44275 / 91004 / 122644 | 3283 / 762 / 1012 / 1844 |
| async | mutex | contention | 1 | 3977 / 1022 / 4829 / 6773 | 1008 / 191 / 241 / 1222 |
| async | mutex | contention | 2 | 2261 / 501 / 2905 / 8657 | 841 / 190 / 1122 / 3757 |
| async | mutex | contention | 8 | 2128 / 481 / 2715 / 5100 | 3214 / 7054 / 63421 / 83238 |
| async | mutex | parked | 1 | 13110 / 4990 / 7855 / 25068 | 1015 / 251 / 321 / 1152 |
| async | mutex | parked | 2 | 21206 / 8776 / 26180 / 40658 | 1383 / 341 / 811 / 5862 |
| async | mutex | parked | 8 | 49870 / 19347 / 34495 / 46148 | 3577 / 852 / 1012 / 1643 |
| async | semaphore | cancel | 1 | 17554 / 7414 / 13906 / 50166 | 1019 / 210 / 251 / 812 |
| async | semaphore | cancel | 2 | 29540 / 13095 / 30478 / 59043 | 1178 / 240 / 341 / 1022 |
| async | semaphore | cancel | 8 | 87281 / 39485 / 84541 / 104880 | 1977 / 421 / 491 / 1232 |
| async | semaphore | contention | 1 | 3225 / 962 / 4589 / 11502 | 756 / 121 / 171 / 2014 |
| async | semaphore | contention | 2 | 2187 / 672 / 4038 / 4238 | 1178 / 941 / 2264 / 2605 |
| async | semaphore | contention | 8 | 1657 / 321 / 2325 / 4609 | 3067 / 4589 / 46689 / 63882 |
| async | semaphore | parked | 1 | 11407 / 4709 / 7655 / 25649 | 1209 / 280 / 350 / 761 |
| async | semaphore | parked | 2 | 26626 / 8526 / 19597 / 41439 | 1217 / 281 / 341 / 932 |
| async | semaphore | parked | 8 | 51972 / 21080 / 29787 / 52500 | 2564 / 501 / 1423 / 2294 |
| cps | channel | cancel | 1 | 19526 / 9237 / 15550 / 52870 | 1086 / 240 / 281 / 1092 |
| cps | channel | cancel | 2 | 28983 / 13676 / 23434 / 70314 | 1199 / 250 / 351 / 1032 |
| cps | channel | cancel | 8 | 83867 / 42050 / 56819 / 86244 | 2095 / 461 / 642 / 1213 |
| cps | channel | close | 1 | 11305 / 4558 / 6914 / 21842 | 921 / 161 / 260 / 932 |
| cps | channel | close | 2 | 16612 / 6703 / 9468 / 24778 | 1332 / 230 / 531 / 902 |
| cps | channel | close | 8 | 51002 / 20188 / 26831 / 39766 | 2084 / 431 / 531 / 872 |
| cps | channel | contention | 1 | 2428 / 612 / 3647 / 5821 | 5527 / 4568 / 8596 / 15940 |
| cps | channel | contention | 2 | 2126 / 551 / 4549 / 5821 | 6010 / 5641 / 20970 / 485985 |
| cps | channel | contention | 8 | 1795 / 561 / 2245 / 3837 | 8517 / 6442 / 820984 / 1068935 |
| cps | channel | parked | 1 | 15750 / 7064 / 11391 / 23735 | 1080 / 231 / 300 / 731 |
| cps | channel | parked | 2 | 29729 / 17052 / 24777 / 47691 | 1862 / 421 / 712 / 1323 |
| cps | channel | parked | 8 | 196240 / 157821 / 219017 / 267971 | 2392 / 511 / 1062 / 1193 |
| cps | mutex | cancel | 1 | 17092 / 7695 / 33193 / 50316 | 1349 / 290 / 370 / 1032 |
| cps | mutex | cancel | 2 | 26170 / 12724 / 21611 / 62699 | 1167 / 260 / 361 / 1002 |
| cps | mutex | cancel | 8 | 74895 / 38212 / 86946 / 106924 | 2061 / 491 / 681 / 1082 |
| cps | mutex | contention | 1 | 3207 / 481 / 2955 / 5531 | 872 / 110 / 131 / 1943 |
| cps | mutex | contention | 2 | 1489 / 180 / 2315 / 3657 | 872 / 160 / 2194 / 3056 |
| cps | mutex | contention | 8 | 1946 / 350 / 1944 / 2505 | 3673 / 7464 / 68781 / 77217 |
| cps | mutex | parked | 1 | 11593 / 4679 / 8276 / 20970 | 1046 / 251 / 501 / 952 |
| cps | mutex | parked | 2 | 16275 / 6793 / 11853 / 24456 | 1369 / 321 / 400 / 881 |
| cps | mutex | parked | 8 | 47746 / 20199 / 25258 / 40907 | 2216 / 511 / 601 / 1412 |
| cps | semaphore | cancel | 1 | 17756 / 8076 / 15620 / 47450 | 1023 / 230 / 261 / 952 |
| cps | semaphore | cancel | 2 | 29555 / 12494 / 47261 / 99881 | 1167 / 270 / 311 / 1283 |
| cps | semaphore | cancel | 8 | 79142 / 38985 / 88249 / 205011 | 2470 / 471 / 1172 / 42341 |
| cps | semaphore | contention | 1 | 2244 / 330 / 3687 / 4739 | 773 / 110 / 130 / 2034 |
| cps | semaphore | contention | 2 | 1386 / 191 / 1974 / 3677 | 857 / 150 / 231 / 1844 |
| cps | semaphore | contention | 8 | 1147 / 170 / 1583 / 2705 | 3368 / 7454 / 63311 / 72158 |
| cps | semaphore | parked | 1 | 10988 / 4639 / 7825 / 21861 | 956 / 220 / 280 / 1163 |
| cps | semaphore | parked | 2 | 18466 / 7364 / 11381 / 27703 | 1483 / 311 / 561 / 1974 |
| cps | semaphore | parked | 8 | 52865 / 20399 / 51268 / 63241 | 2570 / 581 / 771 / 1664 |

## Limits

- **Local host, not fixed-worker.** This campaign ran on the local workstation `guanyin` under shared load
  (1-minute load 1.19–4.38) with `--pin-cpus none`; no cloud worker or fixed machine shape was used. Raw
  records carry `cores=32`, `pinning=0-31`, `kernel=6.18.67`, `cpuPlatform=AMD Ryzen 9 7950X3D 16-Core
  Processor`.
- **Single repeat, 200 iterations.** Every selection ran once (`repeats=1`); public/matrix rows used
  `iterations=200` and FFI rows `iterations=1000`. A single reading is one sample, not a ratio; no paired
  ratio or speedup claim is made across rows or invocations.
- **No perfstat counters or profiles.** `--perf-stat` was not used; no PMU counters or `perf record` profiles
  back these rows.
- **Wake modes.** `scheduler` and `native-poll` public rows use `Runtime.SharedWake` registrations on a fixed
  shared worker; `scheduler` parks the owner computation through the carrier scheduler, `native-poll` uses the
  staged carrier native-poll boundary (`Runtime.Leaf.awaitSignal` + `Scheduler.setCarrierWake`). `external`
  rows use `Runtime.ExternalWorker` on one dedicated OS thread: MPSC attaches the owner through
  `Mpsc.attachOwner` with the registration target, SPSC uses an explicit `SpscConsumer.deliverWake` pump on
  the external thread (not an autonomous blocking SPSC consumer), and channel spawns a receiver task on the
  external worker (no lane-handoff registration). `ExternalWorker` has one short target-local mutex over its
  queue/admission, so a producer may briefly block on that lock; `shutdownAndWait` runs outside the timed span
  after work settles. `home`/mailbox are not supported on `native-poll`/`external`.
- **Tails.** `close` and `cancel` construct a fresh handoff inside the iteration loop before the sample
  timestamp (outside the timed span); `drain` reuses the open handoff. `channel`/`home` have no `cancel` tail;
  `mpsc` close seals data and control before `Mpsc.finish` reaches `.settled`.
- **Native-sync attribution scope.** Public rows measure `Task.Sync.Channel`/`Mutex`/`Semaphore` through the
  Lean wrapper and executor/carrier choreography in `async` (compiled `async def` + `awaitOp`) and `cps`
  (hand-written `Task.EAsync`). C-direct rows measure the standalone helper's direct `np_sync_*` calls in
  `tests/lane-benchmark/native-sync-direct.lean`; the helper re-declares the private C ABI names with local
  result-type mirrors, uses stock Lean tasks for contention, and bare native waiter nodes without attached
  Lean `Waiter` descriptors for parked/cancel/close. C calls are synchronous at the C layer, so `async`/`cps`
  is a pairing label there, not a machine distinction. C-direct cancel/parked/close omit the Lean waiter
  registration and continuation costs that public rows include, so those columns are attribution scopes rather
  than equivalent implementations.
- **Compiled async cancel.** In the public `async` cancel case each round uses a fresh primitive and the
  compiled task machine/finalizer settles while the inner `awaitOp` waiter is retired with that round's
  primitive; the record verifies cancellation settlement and cleanup counts without a timing threshold.
- **FFI baselines.** `path=ffi` rows are single-thread public Lean FFI baselines (`SpscProducer.tryOffer`/
  `SpscConsumer.tryTake`, `Mpsc.tryOffer`/`takeDataBatch`/`settleInFlight`, `Channel.trySend`/`tryRecv`) with
  `workers=1`, `streams=1`, `wakeMode=none`; they include Lean/FFI wrapper overhead and no executor wake.
- **Timing rows are printed evidence.** No contract or driver assertion compares elapsed durations,
  percentiles or ratios against a bound; contract checks cover grammar, field order, knob binding, counts,
  percentile ordering and refusal classes only.

## File index

| file | producer | contents |
| --- | --- | --- |
| [`handoff-dispatch-2e95c3a.txt`](handoff-dispatch-2e95c3a.txt) | `bench/dispatch.sh` (`perfDispatch`) | 144 `BENCH-RECORD` lines covering public scheduler/native-poll/external and ffi arms across capacities 1/8/64/256, bursts 1/8, workers 1/2/4, streams 1/4/16 and tails none/close/drain/cancel, all commit `2e95c3a`, `pinning=0-31` |
| [`handoff-matrix-2e95c3a.txt`](handoff-matrix-2e95c3a.txt) | `bench/dispatch.sh` (`perfDispatch`) | 275 `BENCH-RECORD` lines covering pinned-to-shared/shared-to-pinned/external routes, inline/shared/mailbox/spsc/mpsc handoffs, capacities 8/64, bursts 1/8, workers 2/4, streams 1/4, contention 0/1 and tails none/close/drain/cancel, all commit `2e95c3a`, `pinning=0-31` |
| [`native-sync-2e95c3a.txt`](native-sync-2e95c3a.txt) | `bench/dispatch.sh` (`perfDispatch` + `tests/lane-benchmark/native-sync-direct.lean`) | 120 `BENCH-RECORD` lines in paired public/c-direct order: 60 `async` + 60 `cps`, families channel/mutex/semaphore, cases contention/parked/cancel/close, waiters 1/2/8, all commit `2e95c3a`, `pinning=0-31` |
| `campaign-2e95c3a.md` | campaign record | this metadata sidecar: provenance, commands, coverage, load ranges, observed p50/p99/p999 and attribution rows, limits and file index |

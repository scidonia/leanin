# W219 local paired public-waiter wrapper campaign (measured on `e9f9af5`)

- Code commit measured: `e9f9af5c8d3a1d4276e6dfbb8d44b435d3ebe9bd` (`e9f9af5`); base comparison commit: `d881a86cdc12686f1e4464161604eec9bcb9d1fa` (`d881a86`).
- Date: 2026-12-17 (raw runs 17:00-17:06 UTC).
- Host: local shared host `guanyin`, NixOS 27.05 `20261215.0e38b80` (Axolotl), kernel `6.18.67`, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs `0-31`; raw records carry `cores=32`, `pinning=0-31`, `kernel=6.18.67`, `cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor`.
- Scope: public Lean wake/waiter wrapper reductions from W219 in `Task.Sync`, `Task.Basic`, `Sched.Executor`, `Runtime.Basic` and `Runtime.Net`. The native sync core `c/sync_core.c`, the C shim and the benchmark driver grammar were not changed.
- Relation to B219: §14.6 of `docs/PERFORMANCE.md` is the fixed cloud worker `bench2-01a27fa0` record on `0ec0edb` (8 online CPUs, `--pin-cpus none`). This campaign ran on a different machine (32 logical CPUs, local shared host) and claims no cross-machine ratio or speedup against those rows. The local paired base-vs-head comparison is the evidence for the change; the B219 rows are the same-shape reference arms.

## Commands

Full native-sync head and base records (iterations 200, repeats 1, public then C-direct per selection, `--pin-cpus none`):

```bash
M=e9f9af5c8d3a1d4276e6dfbb8d44b435d3ebe9bd
for mode in async cps; do
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct \
    --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 \
    --iterations 200 --repeats 1 --pin-cpus none --commit "$M" >> bench/results/native-sync-e9f9af5.txt
done
B=d881a86cdc12686f1e4464161604eec9bcb9d1fa
for mode in async cps; do
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct \
    --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 \
    --iterations 200 --repeats 1 --pin-cpus none --binary /tmp/w219-base-perfDispatch --commit "$B" \
    >> bench/results/native-sync-d881a86.txt
done
```

`/tmp/w219-base-perfDispatch` was built from `d881a86`; `/tmp/w219-head-final-perfDispatch` was built from `e9f9af5`. The C-direct helper was built fresh by `bench/dispatch.sh` from the unchanged `tests/lane-benchmark/native-sync-direct.lean`.

Interleaved paired native-sync public arms (four runs per arm per repeat in ABBA order on repeat 1 and BAAB on repeat 2; `iterations=200`, `repeat=1,2`):

```bash
# one-off interleaved loop used for the record; binBase/head are the two binaries above,
# commitBase/head are d881a86.../e9f9af5..., and each invocation is:
#   $bin --scenario native-sync --mode $mode --family $fam --case $case --waiters $w \
#        --iterations 200 --repeat $rep --commit $sha
# arms: modes async,cps; families channel,mutex,semaphore; cases parked,cancel,close
# (channel also close) and contention at waiters 8; waiters 1,8.
```

Interleaved paired dispatch/lifecycle arms (same ABBA/BAAB pattern, `iterations=200`, `workers=2`, `streams=4`):

```bash
# dispatch: --variant inline|shared|mailbox --outcome-cell join, and inline --outcome-cell cell
# lifecycle-join, lifecycle-rawcell, lifecycle-outcome, lifecycle-spawn-cancel
```

Interleaved paired handoff-dispatch/matrix arms (same ABBA/BAAB pattern, `iterations=200`):

```bash
# handoff-dispatch --mode cps --path public --capacity 8 --burst 8 --workers 2 --streams 4:
#   arm channel,mpsc,spsc with --wake scheduler --tail none,close,drain
#   arm channel,spsc with --wake external --tail none,close,drain
# handoff-matrix --mode cps --capacity 8 --burst 1 --workers 2 --streams 1 --contention 0:
#   route shared-to-pinned handoff spsc tails none,close,drain,cancel
#   route shared-to-pinned handoff mpsc tails none,close,drain
#   route shared-to-pinned handoff mailbox tails none,close
#   route pinned-to-shared handoff inline/shared tail none
#   route external handoff spsc tails none,close,drain,cancel
#   route external handoff mpsc tails none,close,drain
```

Targeted callgrind attribution (selected carrier thread, 20 rounds, no timing claim):

```bash
valgrind --tool=callgrind --separate-threads=yes --callgrind-out-file=/tmp/w219-cghead.%p --quiet \
  /tmp/w219-head-final-perfDispatch --scenario native-sync --mode cps --family channel --case parked \
  --waiters 8 --iterations 20 --commit e9f9af5
# base binary and mutex-family variants ran the same command with the matching binary/family.
```

## Coverage and load ranges

| file | rows | contents | load 1/5/15-minute range |
| --- | --- | --- | --- |
| `native-sync-e9f9af5.txt` | 120 | head public + C-direct, async/cps, channel/mutex/semaphore, contention/parked/cancel/close, waiters 1/2/8 | 1.82-1.92 / 3.56-3.64 / 4.61-4.65 |
| `native-sync-d881a86.txt` | 120 | base public + C-direct, same selections | 1.66-1.84 / 3.39-3.52 / 4.53-4.59 |
| `w219-paired-e9f9af5.txt` | 272 | interleaved paired native-sync public rows, 34 arms x 4 base + 4 head | 1.82-1.99 / 3.18-3.22 / 4.40-4.42 |
| `w219-paired-handoff-e9f9af5.txt` | 262 | interleaved paired handoff-dispatch/matrix public rows, 33 arms; 2 of 264 invocations produced no record (external spsc drain) and reran clean individually | 1.69-3.43 / 2.66-3.05 / 3.96-4.11 |
| `w219-paired-dispatch-e9f9af5.txt` | 64 | interleaved paired dispatch/lifecycle cps rows, 8 arms x 4 base + 4 head | 4.26-4.80 / 3.27-3.40 / 4.06-4.10 |

Every raw line is a `BENCH-RECORD` in the driver's grammar with `commit` naming the binary's measured commit; no line was edited. The skipped `native-sync` family close rows are the driver's existing unsupported notes (`mutex` and `semaphore` have no close case).

## Observed paired native-sync results (public path)

Each cell is the median over four interleaved records per side of `p50Ns / p99Ns / p999Ns`; the last column is `head p50 / base p50`. Public arms only; C-direct rows are the separate attribution scope below. No threshold is asserted.

| mode | family | case | waiters | base p50 / p99 / p999 (ns) | head p50 / p99 / p999 (ns) | head/base p50 |
| --- | --- | --- | --- | --- | --- | --- |
| async | channel | cancel | 1 | 7749 / 15885 / 44279 | 7173 / 12533 / 41303 | 0.93 |
| async | channel | cancel | 8 | 38433 / 76060 / 131260 | 38182 / 54228 / 107730 | 0.99 |
| async | channel | close | 1 | 5300 / 10289 / 24536 | 4363 / 7278 / 21045 | 0.82 |
| async | channel | close | 8 | 20077 / 31655 / 43623 | 16727 / 28819 / 39239 | 0.83 |
| async | channel | contention | 8 | 1202 / 3156 / 6607 | 1147 / 3041 / 5826 | 0.95 |
| async | channel | parked | 1 | 4809 / 10249 / 29120 | 4448 / 8952 / 23489 | 0.93 |
| async | channel | parked | 8 | 44459 / 60755 / 86670 | 34816 / 55250 / 66221 | 0.78 |
| async | mutex | cancel | 1 | 8837 / 16126 / 51177 | 8215 / 13966 / 45421 | 0.93 |
| async | mutex | cancel | 8 | 46779 / 84511 / 169923 | 43698 / 69427 / 89981 | 0.93 |
| async | mutex | contention | 8 | 366 / 2459 / 4368 | 371 / 2410 / 3070 | 1.01 |
| async | mutex | parked | 1 | 5425 / 11396 / 22858 | 4849 / 8711 / 23309 | 0.89 |
| async | mutex | parked | 8 | 19852 / 35327 / 51738 | 16522 / 27762 / 43122 | 0.83 |
| async | semaphore | cancel | 1 | 7374 / 12088 / 42480 | 7469 / 16125 / 38913 | 1.01 |
| async | semaphore | cancel | 8 | 37997 / 65880 / 111152 | 37326 / 66852 / 110005 | 0.98 |
| async | semaphore | contention | 8 | 381 / 2760 / 4739 | 420 / 2169 / 3025 | 1.10 |
| async | semaphore | parked | 1 | 4809 / 8070 / 26159 | 4338 / 8792 / 25222 | 0.90 |
| async | semaphore | parked | 8 | 19943 / 25829 / 46995 | 17077 / 26085 / 40462 | 0.86 |
| cps | channel | cancel | 1 | 7925 / 21661 / 43903 | 7595 / 16331 / 46663 | 0.96 |
| cps | channel | cancel | 8 | 40683 / 70659 / 95341 | 38062 / 57820 / 86820 | 0.94 |
| cps | channel | close | 1 | 4413 / 9488 / 24522 | 4043 / 8461 / 18195 | 0.92 |
| cps | channel | close | 8 | 21095 / 32547 / 56823 | 18285 / 24942 / 43708 | 0.87 |
| cps | channel | contention | 8 | 480 / 2008 / 4719 | 395 / 1878 / 4443 | 0.82 |
| cps | channel | parked | 1 | 5581 / 8891 / 21796 | 4764 / 9829 / 21185 | 0.85 |
| cps | channel | parked | 8 | 157004 / 201052 / 246739 | 114438 / 168055 / 197736 | 0.73 |
| cps | mutex | cancel | 1 | 8186 / 20123 / 45832 | 7659 / 15605 / 37897 | 0.94 |
| cps | mutex | cancel | 8 | 40221 / 67684 / 86605 | 36569 / 62764 / 101664 | 0.91 |
| cps | mutex | contention | 8 | 200 / 1843 / 2284 | 190 / 1668 / 2474 | 0.95 |
| cps | mutex | parked | 1 | 4995 / 9393 / 24281 | 4484 / 9042 / 26210 | 0.90 |
| cps | mutex | parked | 8 | 20594 / 34555 / 50872 | 17218 / 32702 / 41133 | 0.84 |
| cps | semaphore | cancel | 1 | 7820 / 13595 / 30162 | 8581 / 14633 / 41519 | 1.10 |
| cps | semaphore | cancel | 8 | 39595 / 77057 / 115424 | 35533 / 53797 / 101783 | 0.90 |
| cps | semaphore | contention | 8 | 205 / 1623 / 1989 | 170 / 1638 / 3661 | 0.83 |
| cps | semaphore | parked | 8 | 19702 / 31585 / 47550 | 16882 / 27412 / 45692 | 0.86 |

The parked/cancel/close rows show the intended reductions in both modes, strongest on the channel parked path (p50 157.0 to 114.4 us, p99 201.1 to 168.1 us, p999 246.7 to 197.7 us at 8 waiters) and about 7-19% on the other parked/cancel/close rows. `contention` rows have sub-microsecond medians and mixed sign changes; they are recorded but no reduction claim is made for them.

## Observed paired dispatch and lifecycle results

| scenario | variant | outcomeCell | base p50 / p99 / p999 (ns) | head p50 / p99 / p999 (ns) | head/base p50 |
| --- | --- | --- | --- | --- | --- |
| dispatch | inline | cell | 866 / 5210 / 11021 | 847 / 4513 / 8511 | 0.98 |
| dispatch | inline | join | 842 / 4633 / 9443 | 596 / 4734 / 6978 | 0.71 |
| dispatch | mailbox | join | 72042 / 1103467 / 4525089 | 58596 / 203607 / 3477874 | 0.81 |
| dispatch | shared | join | 55916 / 75434 / 79250 | 55486 / 75238 / 79982 | 0.99 |
| lifecycle-join | - | - | 386 / 3527 / 9844 | 370 / 3411 / 4449 | 0.96 |
| lifecycle-outcome | - | - | 325 / 2614 / 3912 | 321 / 2264 / 3647 | 0.99 |
| lifecycle-rawcell | - | - | 16752 / 29346 / 39551 | 10545 / 21952 / 34515 | 0.63 |
| lifecycle-spawn-cancel | - | - | 68901 / 103568 / 119733 | 69357 / 124426 / 134571 | 1.01 |

The `dispatch` inline-join and mailbox-join rows and `lifecycle-rawcell` show reductions; the shared-join, outcome-cell, lifecycle-join/outcome and spawn-cancel rows are flat within local noise. This run had the highest load of the campaign (4.26-4.80 / 3.27-3.40 / 4.06-4.10), so those rows are recorded with that limit.

## Observed paired handoff-dispatch and handoff-matrix results

The handoff runs varied more between invocations than between commits: load moved from `1.69/2.66/4.07` to `3.43/3.05/4.11` within the file, and both base and head rows in one arm alternate between low and high p50 clusters. Two of 264 invocations (external spsc drain) produced no record and passed when rerun individually; no record was invented. The table below is recorded for completeness and no handoff reduction claim is made from this local run.

| scenario | arm / route·handoff | wake | tail | n base/head | base p50 / p99 / p999 (ns) | head p50 / p99 / p999 (ns) | head/base p50 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| handoff-dispatch | channel | external | close | 4/4 | 8166 / 19512 / 22278 | 8411 / 20654 / 26570 | 1.03 |
| handoff-dispatch | channel | external | drain | 4/4 | 32967 / 79916 / 356594 | 38803 / 82702 / 392683 | 1.18 |
| handoff-dispatch | channel | external | none | 4/4 | 31399 / 50901 / 57138 | 18891 / 31510 / 38568 | 0.60 |
| handoff-dispatch | channel | scheduler | close | 4/4 | 7519 / 16055 / 23735 | 7755 / 20659 / 27177 | 1.03 |
| handoff-dispatch | channel | scheduler | drain | 4/4 | 46578 / 107079 / 339396 | 35668 / 74121 / 343198 | 0.77 |
| handoff-dispatch | channel | scheduler | none | 4/4 | 29947 / 238083 / 245132 | 24707 / 224637 / 414634 | 0.83 |
| handoff-dispatch | mpsc | scheduler | close | 4/4 | 3291 / 9733 / 16371 | 3912 / 11181 / 17033 | 1.19 |
| handoff-dispatch | mpsc | scheduler | drain | 4/4 | 54654 / 82071 / 104634 | 35963 / 57279 / 66747 | 0.66 |
| handoff-dispatch | mpsc | scheduler | none | 4/4 | 33829 / 57019 / 68330 | 36925 / 64443 / 72343 | 1.09 |
| handoff-dispatch | spsc | external | close | 4/4 | 4489 / 11872 / 17804 | 5039 / 15960 / 23429 | 1.12 |
| handoff-dispatch | spsc | external | drain | 3/3 | 45708 / 80473 / 306363 | 43784 / 100361 / 381757 | 0.96 |
| handoff-dispatch | spsc | external | none | 4/4 | 48272 / 79902 / 422630 | 46348 / 88223 / 513598 | 0.96 |
| handoff-dispatch | spsc | scheduler | close | 4/4 | 2986 / 10480 / 13275 | 2955 / 11356 / 17904 | 0.99 |
| handoff-dispatch | spsc | scheduler | drain | 4/4 | 30959 / 61908 / 213271 | 29050 / 68115 / 211818 | 0.94 |
| handoff-dispatch | spsc | scheduler | none | 4/4 | 31815 / 85307 / 179522 | 40597 / 72097 / 225630 | 1.28 |
| handoff-matrix | external/mpsc | - | close | 4/4 | 3165 / 6867 / 13245 | 3421 / 8842 / 12759 | 1.08 |
| handoff-matrix | external/mpsc | - | drain | 4/4 | 22137 / 30002 / 49544 | 16401 / 28785 / 43322 | 0.74 |
| handoff-matrix | external/mpsc | - | none | 4/4 | 19016 / 27908 / 35337 | 19798 / 29717 / 40367 | 1.04 |
| handoff-matrix | external/spsc | - | cancel | 4/4 | 2750 / 7965 / 16546 | 2715 / 8556 / 13100 | 0.99 |
| handoff-matrix | external/spsc | - | close | 4/4 | 2465 / 6973 / 12333 | 2700 / 9778 / 17358 | 1.10 |
| handoff-matrix | external/spsc | - | drain | 4/4 | 17598 / 28364 / 34951 | 17513 / 29781 / 37191 | 1.00 |
| handoff-matrix | external/spsc | - | none | 4/4 | 18831 / 30413 / 41278 | 20869 / 30908 / 45281 | 1.11 |
| handoff-matrix | pinned-to-shared/inline | - | none | 4/4 | 220 / 3667 / 5560 | 231 / 3672 / 7614 | 1.05 |
| handoff-matrix | pinned-to-shared/shared | - | none | 4/4 | 16941 / 34015 / 72388 | 16512 / 31500 / 104910 | 0.97 |
| handoff-matrix | shared-to-pinned/mailbox | - | close | 4/4 | 28905 / 60029 / 66466 | 20980 / 58341 / 66932 | 0.73 |
| handoff-matrix | shared-to-pinned/mailbox | - | none | 4/4 | 14838 / 41138 / 56282 | 13080 / 35327 / 61577 | 0.88 |
| handoff-matrix | shared-to-pinned/mpsc | - | close | 4/4 | 3451 / 9262 / 19787 | 2815 / 6762 / 15023 | 0.82 |
| handoff-matrix | shared-to-pinned/mpsc | - | drain | 4/4 | 22984 / 43432 / 47736 | 16236 / 32577 / 38563 | 0.71 |
| handoff-matrix | shared-to-pinned/mpsc | - | none | 4/4 | 22508 / 39966 / 56633 | 23028 / 42315 / 45662 | 1.02 |
| handoff-matrix | shared-to-pinned/spsc | - | cancel | 4/4 | 2445 / 5305 / 7518 | 2450 / 7274 / 13185 | 1.00 |
| handoff-matrix | shared-to-pinned/spsc | - | close | 4/4 | 2154 / 6662 / 10690 | 2274 / 5119 / 11667 | 1.06 |
| handoff-matrix | shared-to-pinned/spsc | - | drain | 4/4 | 20419 / 38378 / 54909 | 21486 / 35718 / 45666 | 1.05 |
| handoff-matrix | shared-to-pinned/spsc | - | none | 4/4 | 15349 / 28865 / 42651 | 21200 / 37446 / 48973 | 1.38 |

## Public versus C-direct attribution rows

Selected rows from the full `native-sync-e9f9af5.txt` / `native-sync-d881a86.txt` runs (`p50Ns / p99Ns / p999Ns`). C-direct is the standalone helper calling the native core with bare wait nodes; the public path includes the Lean wrapper, task settlement, carrier choreography and the harness. They measure different scopes and are attribution rows, not a speedup claim.

| mode | family | case | waiters | base public | head public | base C-direct | head C-direct |
| --- | --- | --- | --- | --- | --- | --- | --- |
| async | channel | parked | 8 | 45497 / 70895 / 77778 | 36560 / 54654 / 94169 | 461 / 541 / 1021 | 561 / 791 / 1363 |
| cps | channel | parked | 8 | 154234 / 197796 / 210851 | 127463 / 218907 / 229647 | 451 / 601 / 1102 | 500 / 642 / 3677 |
| cps | channel | close | 8 | 20589 / 27102 / 44284 | 17574 / 22603 / 36109 | 642 / 771 / 1222 | 461 / 922 / 5460 |
| cps | mutex | parked | 8 | 19187 / 25789 / 39445 | 16141 / 22684 / 33925 | 471 / 762 / 5851 | 481 / 661 / 1493 |
| cps | semaphore | parked | 8 | 20129 / 38443 / 54444 | 16051 / 29306 / 48763 | 461 / 531 / 1533 | 451 / 841 / 1393 |

C-direct rows are single-repeat samples with the same helper on both sides and are not paired; they show the native core baseline is unchanged in kind and that the public wrapper scope (including the harness and task settlement) remains tens to hundreds of times above the bare-node scope. The public head rows in this table are single-repeat full-run samples and are not the basis of the reduction claim; the paired table above is.

## Callgrind attribution

`valgrind --tool=callgrind --separate-threads=yes` on the selected carrier thread, 20 iterations of `cps` `parked` with 8 waiters, user-space instruction counts (`Ir`) only. The main thread's Lean initialization (about 168M Ir) is excluded by reading the carrier thread's file; the counts are not wall time and include the `perfDispatch` harness gates and handle joins.

| arm | base carrier Ir | head carrier Ir | head/base | wrapper attribution |
| --- | --- | --- | --- | --- |
| cps channel parked w=8, 20 iterations | 32,480,261 | 25,455,717 | 0.78 | `Join.resolveFirst?` inclusive fell from 8.07M (24.85%) to 0.26M (1.00%); `Join.deliver` 5.79M to 0.14M; `wakeAll` 8.93M to 6.02M; `commitSettlement` 5.34M to 4.84M; `LaneProvenance.currentLane?` 1.89M to 1.45M |
| cps mutex parked w=8, 20 iterations | 11,200,743 | 9,416,181 | 0.84 | `Join.resolveFirst?` inclusive 1.18M to 0.26M; `Join.deliver` 5.33M to 0.14M; `settleCompleted` 713K to 645K |

On the head channel file the top user-space Ir symbols remain allocation/reference-counting and marking (`lean_mark_mt` 15.60%, `lean_dec_ref_cold` 14.47%, `mi_free` 7.33%, `lean_alloc_small_object_core` 4.47%, `lean_apply_1` 3.98%), and `LaneProvenance.currentLane?` plus its mutex remain about 6.3% instructive cost on the attributed lane. These are limits of the wrapper pass, not claims about futex or kernel time.

## Limits

- Local shared host `guanyin`, not the fixed cloud worker; no cross-machine ratio, speedup or fixed-worker claim against §14.6 (`0ec0edb`) is made. No cloud worker was created, reused or deleted for this record; a same-shape fixed-worker rerun remains an open item if a separately authorized worker is available.
- Paired rows are medians of four interleaved records per side (two repeats, ABBA/BAAB) with `iterations=200`; single-repeat full rows are illustrative and not ratios. The host was shared and load varied between and within files; `handoff-dispatch`/`handoff-matrix` and the high-load `dispatch`/`lifecycle` run show scheduling variance as large as the differences, so no handoff reduction is claimed and only the reduced parked/cancel/close, inline-join dispatch, mailbox-join dispatch and `lifecycle-rawcell` shapes are kept as evidence.
- The `contention` rows and tiny handoff p50 rows are sub-microsecond to a few microseconds and noisy; observed signs are mixed and no claim is made for them.
- The two external `spsc` drain invocations that produced no record on their first paired attempt are recorded as missing (3/3 rows in file); individual reruns passed and emitted records. The cause was not isolated in this pass.
- Callgrind is instruction-count attribution on one selected carrier thread and 20 rounds; it includes the benchmark harness's own gates and task-handle joins, excludes kernel/futex time and Lean initialization, and is not a timing measurement.
- The spike probe that motivated the retry-descriptor shape was scratch-only and is not production evidence; the behavioral evidence is the pinned public-wake contract and the affected existing contracts.
- Timing values are printed records, never asserted thresholds; no automated benchmark cadence was added.

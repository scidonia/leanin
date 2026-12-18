# L256 lock/executor hot-path campaign — base `c4373a6`, final `14a0ea4`

Campaign metadata sidecar for the callgrind lock/instruction counts, software CPU-time profiles,
paired same-host throughput and wake-elision sanity record in `lock-hotpath-14a0ea4.txt`. Raw
`.cg` and perf `.data` artifacts stayed in external scratch; this sidecar and the raw text record
carry the exact commands, load, extracts and limits.

## Provenance

- **Base commit:** `c4373a601aeeeda8db413209c01520cfdc202e79` (`c4373a6`, v0.25.0 plus the 0.26.0
  roadmap).
- **Measured final commit:** `14a0ea4db97f4f99762118013ded8914520e82e8` (`14a0ea4`), branch
  `wi/l256`. The measured source bytes are the four commits leading to it: `efd1a48` (Executor
  occupancy mirrors and focused controls/contract files), `f2d3566` (default-context lease and
  loop mirrors), `4bd6504` (raw-registry liveness mirrors and bound-owner context cache) and
  `14a0ea4` (contract base-observation prose correction). The binary measured was built from the
  same source bytes before the prose-only contract correction; no source file changed after the
  build.
- **Date:** 2026-12-18 (UTC).
- **Host:** `guanyin`, NixOS 27.05, kernel `6.18.68`, AMD Ryzen 9 7950X3D 16-Core Processor,
  32 online logical CPUs. No cloud worker was created, reused or deleted. No CPU pinning or
  affinity was applied.
- **Focused contract:** `tests/lock-executor-hotpath-contract.{md,sh}` driven through
  `lake exe controls --lock-hotpath <LH1|LH2|LH3|LH4>`; existing pinned contract/scenario files
  were not edited. The parameterized measurement harness is
  `bench/results/lock-hotpath-harness-14a0ea4.sh`.

## Setup notes

- Base source tree was materialized outside the repository with
  `git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C <scratch>/base-src` and built
  there with `nix develop -c lake build defuncEcho controls`.
- The final tree was built in the item worktree with
  `nix develop -c lake build defuncEcho controls`; both `defuncEcho` binaries were copied to
  external scratch paths and the compiled echo client was built from `bench/echo-client.rs` with
  `rustc -O bench/echo-client.rs -o <scratch>/echo-client`.
- `perf` is not in the development shell on this host; the software `perf` 7.3.9 binary was used
  from `nix shell nixpkgs#linuxPackages.perf` (resolved store path
  `/nix/store/vc6vmrbd28j9hwq4gqr6f9dbz9nyv0w5-perf-linux-7.3.9/bin/perf`). `perf_event_paranoid`
  was `2`; only user-space `cpu-clock` self-time sampling was collected.
- The host was shared and loaded throughout. Load averages (1/5/15-minute) observed during the
  campaign were: callgrind runs `7.15–11.09 / 13.96–14.59 / 12.31–12.46`; perf runs
  `13.26–15.59 / 12.04–12.37 / 7.33–7.35`; paired throughput `11.74–12.69 / 11.80–11.98 /
  7.34–7.43`; first wake sanity session `9.41–11.56 / 11.27–11.75 / 7.42–7.45`. The 16-rep
  2-worker wake sample did not record per-arm load; it ran immediately beside the paired session
  at `9.4–11.6` load.

## Commands and method

Callgrind (deterministic primary evidence; instrumentation only around the client phase):

```text
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind <label> <port> <conns> <rounds> \
  <base|head>-defuncEcho <workers> <scratch>/<label>.cg <scratch>/echo-client
callgrind_annotate --inclusive=yes --auto=no --threshold=100 <scratch>/<label>.cg.1
callgrind_annotate --tree=caller --auto=no --threshold=100 <scratch>/<label>.cg.1
```

Shapes: `async`, payload 1024 B, 1 connection × 1,000 rounds at workers 1 and 2; 8 connections ×
125 rounds at workers 2 and 1. The `.cg.1` dump is the client phase; the label/load/client lines
and selected `callgrind_annotate` extracts are in `lock-hotpath-14a0ea4.txt` §1.

CPU-time profiles (supporting evidence; self-time percentages are not paired ratios):

```text
bash bench/results/lock-hotpath-harness-14a0ea4.sh perf <label> <port> <base|head>-defuncEcho <workers> \
  8 40000 <scratch>/perf <perf-bin> <scratch>/echo-client
perf report --stdio --percent-limit 0.5 -i <scratch>/perf/<label>.data
```

Warm-up send probe: each server was waited on by a short TCP connect/close probe before the
measured client ran; that probe is outside the client-phase instrumentation. Outputs are in
`lock-hotpath-14a0ea4.txt` §2.

Paired interleaved throughput:

```text
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 2 8 5000 6 <port0> <base-bin> <head-bin> <scratch>/echo-client
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 2 8 10000 6 <port0> <base-bin> <head-bin> <scratch>/echo-client
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 1 8 5000 6 <port0> <base-bin> <head-bin> <scratch>/echo-client
```

Each invocation alternated `base head` and `head base` arms over 6 cycles with a fresh server per
arm, a compiled client, 1024 B payload, `/proc/loadavg` before and after every arm and the exact
`client|rounds=...|elapsedUs=...|rps=...` line; raw lines are in `lock-hotpath-14a0ea4.txt` §3.

Wake-elision regression sanity (echo 1 connection × 2,000 rounds × 1024 B):

```text
bash bench/results/lock-hotpath-harness-14a0ea4.sh wake 1 3 <port0> <base-bin> <head-bin> <scratch>/echo-client
bash bench/results/lock-hotpath-harness-14a0ea4.sh wake 2 3 <port0> <base-bin> <head-bin> <scratch>/echo-client
bash bench/results/lock-hotpath-harness-14a0ea4.sh wake 2 16 <port0> <base-bin> <head-bin> <scratch>/echo-client
```

Raw per-arm client lines and loads are in `lock-hotpath-14a0ea4.txt` §4.

## Observed results

### Callgrind (single-run deterministic counts; final `14a0ea4` against base `c4373a6`)

| shape | total Ir base → final | pthread_mutex_lock inclusive Ir, calls base → final | uv_mutex_lock inclusive Ir, calls base → final |
| --- | ---: | ---: | ---: |
| `async` 1c × 1000, workers 1 | 34,384,030 → 24,884,788 (−27.6%) | 1,543,885 (44,111 calls) → 631,890 (18,054 calls) | 673,176 (16,028) → 420,756 (10,018) |
| `async` 1c × 1000, workers 2 | 65,993,671 → 50,632,554 (−23.3%) | 2,664,550 (75,910 calls) → 1,177,363 (33,278 calls) | 1,810,592 (43,001) → 821,980 (19,401) |
| `async` 8c × 125, workers 2 | 31,049,331 → 26,570,129 (−14.4%) | 1,490,930 (42,582 calls) → 880,635 (25,151 calls) | 1,212,750 (28,870) → 691,019 (16,447) |
| `async` 8c × 125, workers 1 | 12,757,122 → 11,345,392 (−11.1%) | 513,170 (14,662 calls) → 332,745 (9,507 calls) | 457,380 (10,890) → 351,078 (8,359) |

Hot-symbol inclusive rows on base `c4373a6` → final `14a0ea4`:

- workers 1: `takeOrdinary` 3,731,215 → 391,851 Ir; `takeOrdinaryReport` 2,038,067 → symbol
  absent (the locked empty take was removed/inlined); `popInject` closure 800,478/752,334 with
  2,006 calls → 1,292/1,225 with 1 call (wrapper 219,249); `withDefaultLease` 27,854,161 →
  21,692,590; `acquireDefaultLease` 2,082,776 → 1,587,438; `releaseDefaultLease` 958,491 →
  704,985; `sweepDue` 1,455,336 → 255,734; `np_uv_ctx_poll_status` 575,455 → 207,671;
  `np_ctx_raw_register_t` 606,408 → 400,143; `np_ctx_raw_take_t` 462,312 → 499,221 (the
  publication store added on each taken entry is retained; net register+take −15.8%).
- workers 2: `takeOrdinary` 20,385,017 → 6,538,100; `takeOrdinaryReport` 7,060,597 → absent;
  `stealInto` 5,302,903 → 1,687,806; `popInject` closure 4,262,871 (6,922 calls) → 3,811,354
  wrapper; `ctx_acquire` 2,309,133 → 1,306,530 plus `ctx_admit_affine` 393,414 → 80,124 and new
  `ctx_owner_check` 350,028.
- 8 connections × 125, workers 2: `takeOrdinary` 8,314,809 → 4,703,368; `takeOrdinaryReport`
  2,374,314 → absent; `stealInto` 1,798,962 → 614,063; `popInject` closure 2,872,540 → wrapper
  3,709,317; `ctx_acquire` 1,693,670 → 907,334 plus `ctx_admit_affine` 47,160 → 8,580 and new
  `ctx_owner_check` 210,290.
- 8 connections × 125, workers 1: `takeOrdinary` 506,797 → 65,066; `takeOrdinaryReport` 272,835
  → absent; `popInject` closure 107,332 → wrapper 41,760.

ICF attribution: `Std_Mutex_atomically at OwnerToken_mint_spec` (1,225,750 → 1,539 Ir) and
`ProcessWaits.register` (9,918,973 + 657,721 → 2,704,343 Ir) are ICF-folded generic
`Std.Mutex.atomically` bodies, not per-operation owner-token or process-wait registrations;
their change follows reduced generic mutex call sites and is not a change to `OwnerToken.mint`.

Submission wake counts on base `c4373a6` → final `14a0ea4`: `push_submit` calls 1,002/1,002
(1c workers 1 and 2), 1,016/1,016 (8c workers 2 and 1); `uv_async_send` calls 2,003/2,003,
6,006/6,006, 6,048/6,048, 2,024/2,024; `uv__async_io` calls 2,002/2,002, 2,039/2,078 (a
scheduler/poll-iteration difference under callgrind), 259/259, 259/259. No TLS driver enter/leave
export or `Runtime/Io.lean` hook is present; every submission wake site is unchanged.

### CPU-time profiles (software `perf` `cpu-clock` 999 Hz; self time)

- workers 1, 8 connections × 40,000 × 1024 B: base `c4373a6` 674 samples (`142,395.3` client rps)
  and final `14a0ea4` 581 samples (`117,146.8` client rps) under load `13.3–15.6`; top self-time
  rows moved from `__syscall_cancel_arch_end` 21.96% / `syscall` 9.50% / `mi_free` 6.38% /
  `pthread_mutex_lock` 2.67% / `uv__io_poll` 1.48% to 24.96% / 11.53% / 2.75% / 2.24% / 2.24%.
  The sample counts and host load
  differ, so these are descriptive self-time shares, not paired ratios.
- workers 2, same shape/load: base `c4373a6` 2,309 samples (`93,452.4` rps) and final `14a0ea4`
  2,624 samples (`80,456.9` rps); full selected rows and top-12 extracts are in
  `lock-hotpath-14a0ea4.txt` §2. No threshold or speedup claim is made from perf self time.

### Paired interleaved throughput (same host, fresh server per arm, load `11.7–12.7 / 11.8–12.0 / 7.3–7.4`)

| invocation | cycles | head/base RPS multipliers per paired cycle | median | range | decision |
| --- | ---: | --- | ---: | ---: | --- |
| 8 conns × 5,000, workers 2 | 6 | 0.9619, 0.9536, 0.8227, 0.9626, 0.8203, 0.8639 | 0.909 | 0.820–0.963 | noisy; no throughput claim |
| 8 conns × 10,000, workers 2 | 6 | 1.0161, 0.8310, 1.1079, 0.9594, 1.1300, 0.8269 | 0.988 | 0.827–1.130 | noisy; no throughput claim |
| 8 conns × 5,000, workers 1 | 6 | 1.1844, 1.2118, 0.8939, 1.1547, 0.9471, 0.8973 | 1.051 | 0.894–1.212 | noisy; no throughput claim |

The host was shared and loaded; paired ratios cross 1 and do not establish a throughput change.
Callgrind deterministic call counts and instruction counts are the primary evidence.

### Wake-elision reversal and final sanity

The intermediate slice was measured on echo 1 connection × 2,000 rounds as a severe latency
regression: base `c4373a6` ~28–32 ms vs that intermediate head ~333 ms (workers 1) / ~132 ms
(workers 2), with `strace` showing `UV_RUN_ONCE` `epoll_pwait` reaching the 100 ms poll cap. The
submission wake elision, `np_uv_default_driver_enter`/`np_uv_default_driver_leave` exports and the
`Runtime/Io.lean` lease-transition hooks were removed; the final bytes retain only the lock/mirror
fast paths and unconditional `uv_async_send`.

Final `14a0ea4` sanity against base `c4373a6` (same session, 1 connection × 2,000 rounds ×
1024 B payload, workers 1 and 2): first 3-rep session, workers 1 base 31,426–33,848 µs
vs final 32,642–36,966 µs; workers 2 base 33,592–44,581 µs vs final 133,527–243,334 µs in that
short session. A second 16-rep alternating workers-2 sample showed base `c4373a6` upper-middle
sample (9th of 16 sorted) 36,272 µs (range 29,254–235,228 µs; three >130 ms samples) and final
`14a0ea4` upper-middle sample 38,288 µs (range 30,047–143,442 µs; five >130 ms samples). Both
base and final therefore exhibit the pre-existing intermittent ~100 ms poll-timeout outliers;
the final upper-middle sample stays in the base range and does not show the reverted systematic
~333 ms / ~132 ms regression. Raw per-arm lines
are in `lock-hotpath-14a0ea4.txt` §4.

## Focused checks and pre-existing failures

Final `14a0ea4` checks run green: `nix develop -c lake build` and `lake build defuncEcho
controls`; `tests/lock-executor-hotpath-contract.sh all` (PARSER and LH1–LH4);
`NETUV_RAW_CHECK=1 lake exe controls --raw-registry`; public-wake PWC3/PWC4/PWC6/PWC7; executor
SC2/SC16/SC18; worker WO1/WO3/WO4; pinned-recv PR-a; pinned-conn SC1; concurrent-driver CD1;
multi-carrier; stop-deadline; drain-deadline; scope-cancel; queue-scaling; native-registration
NR1/NR5/NR5-lease/NR6; `lake build tcpClient`; tcp-client TC1. Pre-existing `#248` failures
reproduced identically on base `c4373a6` and final `14a0ea4`: NR8-timeout, NR24, NR25 and NR26
exit 2 and NR9 times out on both. Pre-existing `#247` stop-drain SD18T/SD18TN/SD24 time out
under the 25 s watchdog on both base `c4373a6` and final `14a0ea4`; SD11 fails on both (base
exit 1, final watchdog exit 124). See raw record §5.

## Limits and residual findings

- Callgrind totals are single runs; event-loop/scheduler work and the pre-existing 100 ms
  poll-timeout outliers move total Ir and `uv__async_io`/poll-wake row counts. Deterministic
  operation counts (`np_ctx_raw_register_t`, `push_submit`, `uv_async_send`, lock-call sums) and
  the paired same-session operation-row counts are the primary evidence.
- Perf self-time shares are not paired ratios; sample counts differ and host load was high and
  shared. `perf` was obtained via `nix shell nixpkgs#linuxPackages.perf`; no PMU counters or
  callgraph were collected.
- Paired throughput ratios are noisy and cross 1; no throughput claim or timing threshold is
  asserted.
- ICF folds generic `Std.Mutex.atomically` bodies; `OwnerToken.mint` and `ProcessWaits.register`
  row names are attribution artifacts, not per-operation calls.
- Deferred/residual sub-paths: `ctx_release` ordering is unchanged (`ctx_release` remains a
  measured residual); no pinned-active fast path was added; carrier-loop registry locking
  (`currentCarrierLoop?`/`carrierLoopForCtx?`) was not changed; `np_ctx_raw_take_t` pays the new
  publication store on taken entries; `ctx_owner_check` is paid on locked cache misses while
  owner-bound hits skip `g_ctx_lock`.
- Direct-delivery/direct-slot paths (D254), allocation/codegen paths (A255), pinned-cell
  internals, `c/sync_core.c`, and historical `docs/PERFORMANCE.md` §§1–17 were not changed.
- Raw `.cg` and perf `.data` files and the base extraction stayed external scratch; the
  parameterized harness is committed at `bench/results/lock-hotpath-harness-14a0ea4.sh`.

## File index

- `bench/results/lock-hotpath-14a0ea4.txt` — raw commands, callgrind run log, inclusive/call
  extracts, caller-tree sections, perf reports, paired throughput streams, wake sanity samples and
  focused-check results.
- `bench/results/campaign-lock-hotpath-14a0ea4.md` — this sidecar.
- `bench/results/lock-hotpath-harness-14a0ea4.sh` — parameterized measurement harness
  (`callgrind`, `perf`, `paired`, `wake` subcommands) for the recorded commands.
- `docs/PERFORMANCE.md` §19 — narrative record, tables, decision, residual and limits.
- `tests/lock-executor-hotpath-contract.md` / `.sh`, `LeanIn/Test/Control.lean` (`--lock-hotpath`
  LH1–LH4) and `LeanIn/Exe/Controls.lean` — pinned focused contract.
- External scratch (not committed): raw `.cg`, `.cg.1`, perf `.data` and server logs for the
  shapes named above.

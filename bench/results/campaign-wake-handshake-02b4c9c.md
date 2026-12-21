# Wake handshake, event-ready loop iteration and write-request allocation — base `0ced2e6`, head `02b4c9c`

Campaign metadata sidecar for the raw record `bench/results/wake-handshake-02b4c9c.txt` (45,497
bytes, 195 lines, SHA-256
`5c4a298187e45b866da1859cf1528ec594ba1fc37b87fbb383218b58aa9694c5`). The record holds the
deterministic wake/mode/allocation observer counts, paired queued-apply latency samples, paired
fresh-server echo throughput arms and per-cycle ratios, and their host load fields. All binaries,
source archives, build logs and server logs stayed in external scratch.

## Provenance

- **Base commit:** `0ced2e6e601d4b009b0e5b911046fd41a4766158` (`0ced2e6`).
- **Measured head commit:** `02b4c9c008740127b728c2d9f0e96c7bd8543707` (`02b4c9c`).
- **Date:** 2026-12-21 (UTC); the header is stamped `2026-12-21T02:03:31Z`, the c-wake header
  `2026-12-21T02:03:35Z`, and the echo arms run from `2026-12-21T02:06:29Z` to
  `2026-12-21T02:10:27Z`.
- **Host:** `guanyin`, kernel `6.18.68`, CPU `AMD Ryzen 9 7950X3D 16-Core Processor`, 32 online
  logical CPUs, `pinning=none`. The host was shared and not isolated for this run.
- **Toolchain:** Lean 4.35.0 (`x86_64-unknown-linux-gnu`, commit
  `eb6cafb7290e8bd5f2937522d8d804f58f02bafc`, Release); Lake 5.0.0-src+eb6cafb; gcc (GCC) 16.2.0;
  rustc 1.103.0-nightly (`1e69bab43`, 2026-12-19); pkg-config `libuv=absent` (the driver links
  `-luv` through `leanc`).
- **Clean archive builds:** both base and head source trees were materialized from `git archive`
  outside the repository (`baseSource=git-archive-outside-repository`,
  `headSource=git-archive-outside-repository`), with no `.lake` directory present before the build
  (`preBuildLakeAbsent=1`). Both clean builds ran `lake build netuv defuncEcho` and exited 0
  (`baseBuildRc=0`, `headBuildRc=0`). The echo client was built with
  `rustc -O bench/echo-client.rs`; the C instrument was compiled with
  `cc -O2 -pthread -I<lean-prefix>/include -c bench/wake-handshake.c` and linked separately
  against each arm with
  `leanc -O2 -pthread <object> <arm>/.lake/build/lib/libnetuv.a -luv <wrap-flags>`.
- **Source and instrument hashes** (from the raw header and c-wake header):

| file | hash | commit |
| --- | --- | --- |
| `c/netuv.c` | `c457092047a6d5ac32bae95dd876ba8651ea33056445c92d82ee8b4c3dc54a38` | base `0ced2e6` |
| `c/netuv.c` | `cfb8dc2b600eb9d251acde78723909c5b7a895cf00f53c27f5bdb2753fae2535` | head `02b4c9c` |
| `LeanIn/Runtime/Io.lean` | `96a62543dc96464425fe9dc607f6d249058e9fe34b268b33b026b988dc973515` | base `0ced2e6` |
| `LeanIn/Runtime/Io.lean` | `1926b84855ecf2e8743dad18222dc2abb1f48eb65ec9c9a91b32e7b486ffd807` | head `02b4c9c` |
| `bench/wake-handshake.c` | `b4c4e92ac5cb7b7aad2dd95024f9a432b3c47b236b97e6e82b1d44045554b868` | worktree file |
| `bench/wake-handshake.sh` | `8eecbc506e8fdfa8c3a9fdb87c6d8c8b8bf3e5e7e3a9025a2e30500a46fda0a9` | worktree file |
| `bench/echo-client.rs` | `35d2ccab3641976d118a780a939d8c93cc6ecf54a0da0321e235f1e957e2d118` | worktree file |
| linked base driver | `0b5dac4772098ba829e379b78e0776b8e86a0e0dd1f80fac8a77210be1b7990b` | base `0ced2e6` |
| linked head driver | `2cbb4b6ec7c4dca289e716b33a4edf5e0f33e433c0ef3ab274bd02f493aaa931` | head `02b4c9c` |

- **Link wrappers (`wrapFlags`):** `-Wl,--wrap=uv_async_init -Wl,--wrap=uv_async_send
  -Wl,--wrap=uv_run -Wl,--wrap=uv_loop_init -Wl,--wrap=uv_timer_init -Wl,--wrap=uv_timer_start
  -Wl,--wrap=uv_timer_stop -Wl,--wrap=uv_close -Wl,--wrap=uv_listen -Wl,--wrap=uv_accept
  -Wl,--wrap=malloc -Wl,--wrap=realloc -Wl,--wrap=calloc -Wl,--wrap=memcpy
  -Wl,--wrap=__memcpy_chk -Wl,--wrap=uv_try_write -Wl,--wrap=uv_write`. Every wrapper forwards the
  real call; no wrapper substitutes a return value, suppresses a call, invents an event or alters
  bytes.

## Commands and method

One outer lock and one development shell ran the whole build and measurement series (no nested
shells; all binaries, logs, archives and scratch stayed outside the repository, and the only
repository file written is `bench/results/wake-handshake-02b4c9c.txt` via the outer stdout
redirect). `header` takes its base and head commits as arguments; the harness reads
`WAKE_BASE_COMMIT` and `WAKE_HEAD_COMMIT` for the `c-wake` and `echo` commit fields when set
(otherwise falling back to `HEAD` and `HEAD~4`), and reads `WAKE_PREBUILD_NO_LAKE`, `WAKE_BASE_BUILD_RC` and
`WAKE_HEAD_BUILD_RC` for the `header|build|...` provenance fields (otherwise `unset`). The block
exports all five inputs: the measured full SHAs, and the recorded build provenance
(`preBuildLakeAbsent=1`, `baseBuildRc=0`, `headBuildRc=0`), whose values are established by the
separate `.lake` absence checks and the `set -e` clean builds that precede `header`. Run the block
from the repository root; replace `<lock>` with the shared build-lock path and `<scratch>` with an
empty external scratch directory:

```text
flock -x <lock> nix develop -c bash -c '
set -euo pipefail
scratch=<scratch>
repo_root="$(pwd)"
export WAKE_BASE_COMMIT=0ced2e6e601d4b009b0e5b911046fd41a4766158
export WAKE_HEAD_COMMIT=02b4c9c008740127b728c2d9f0e96c7bd8543707
mkdir -p "$scratch/base-src" "$scratch/head-src"
git -C "$repo_root" archive 0ced2e6e601d4b009b0e5b911046fd41a4766158 | tar -x -C "$scratch/base-src"
git -C "$repo_root" archive 02b4c9c008740127b728c2d9f0e96c7bd8543707 | tar -x -C "$scratch/head-src"
[ ! -d "$scratch/base-src/.lake" ]
[ ! -d "$scratch/head-src/.lake" ]
export WAKE_PREBUILD_NO_LAKE=1
(cd "$scratch/base-src" && lake build netuv defuncEcho) > "$scratch/base-build.log" 2>&1
export WAKE_BASE_BUILD_RC=0
(cd "$scratch/head-src" && lake build netuv defuncEcho) > "$scratch/head-build.log" 2>&1
export WAKE_HEAD_BUILD_RC=0
rustc -O "$repo_root/bench/echo-client.rs" -o "$scratch/echo-client"
lean_prefix="$(lean --print-prefix)"
cc -O2 -pthread -I"$lean_prefix/include" -c "$repo_root/bench/wake-handshake.c" -o "$scratch/wake-handshake.o"
wrap_flags="-Wl,--wrap=uv_async_init -Wl,--wrap=uv_async_send -Wl,--wrap=uv_run -Wl,--wrap=uv_loop_init -Wl,--wrap=uv_timer_init -Wl,--wrap=uv_timer_start -Wl,--wrap=uv_timer_stop -Wl,--wrap=uv_close -Wl,--wrap=uv_listen -Wl,--wrap=uv_accept -Wl,--wrap=malloc -Wl,--wrap=realloc -Wl,--wrap=calloc -Wl,--wrap=memcpy -Wl,--wrap=__memcpy_chk -Wl,--wrap=uv_try_write -Wl,--wrap=uv_write"
leanc -O2 -pthread -o "$scratch/base-wakebench" "$scratch/wake-handshake.o" "$scratch/base-src/.lake/build/lib/libnetuv.a" -luv $wrap_flags
leanc -O2 -pthread -o "$scratch/head-wakebench" "$scratch/wake-handshake.o" "$scratch/head-src/.lake/build/lib/libnetuv.a" -luv $wrap_flags
{
  bash "$repo_root/bench/wake-handshake.sh" header 0ced2e6e601d4b009b0e5b911046fd41a4766158 02b4c9c008740127b728c2d9f0e96c7bd8543707
  bash "$repo_root/bench/wake-handshake.sh" c-wake "$scratch/base-wakebench" "$scratch/head-wakebench" 100 6
  bash "$repo_root/bench/wake-handshake.sh" counts "$scratch/base-wakebench" "$scratch/head-wakebench"
  i=0
  for w in 1 2 4 8; do for c in 1 8; do
    bash "$repo_root/bench/wake-handshake.sh" echo "$w" "$c" 5000 6 "$((20100 + i * 20))" \
      "$scratch/base-src/.lake/build/bin/defuncEcho" "$scratch/head-src/.lake/build/bin/defuncEcho" "$scratch/echo-client"
    i=$((i + 1))
  done; done
} > "$repo_root/bench/results/wake-handshake-02b4c9c.txt" 2>"$scratch/measure.stderr"
bash "$repo_root/tests/wake-handshake-write-contract.sh" WH7 >>"$scratch/wh7.log" 2>&1
'
```

Per-suite shapes and limits:

- **`c-wake` (paired queued-apply latency):** 100 iterations per arm × 6 interleaved cycles,
  alternating fresh-process arms in order `base head` (cycles 1, 3, 5) and `head base` (cycles 2,
  4, 6). One owner thread and one accepted loopback connection per fresh process on a bound
  nonzero context; a 16-byte single-chunk `np_uv_ctx_writev_t` write is applied in a setup
  `np_uv_ctx_run_once_timeout(ctx, 0)` that consumes the base arm's pending async wake while
  leaving `ev_n > 0`; the measured call is `np_uv_ctx_run_once_timeout(ctx, 100)` with
  `CLOCK_MONOTONIC` sampling around that call only; the peer is drained and events are drained
  after the measured call. `p50`/`p99` are nearest-rank over the 100 samples (rank
  `ceil(p/100 * N)` clamped `1..N`), `max`/`min` are the sorted extremes, and `over50ms` counts
  samples strictly above 50 ms. `headOverBaseMax` is the same-cycle head/base max ratio
  (dimensionless, lower means head lower). **Limit:** the measured call's own queue is empty; the
  recorded event came from the setup `apply_submits`, so the shape isolates the event-ready
  return rather than general echo latency.
- **`counts` (deterministic observer counts):** one fresh-process run per side with four
  scenarios against the real exported `np_uv_ctx_*` ABI and a real loopback listener/accepted
  connection: `owner-unparked-writev` (owner submits a 16-byte one-chunk writev while unparked,
  then calls `np_uv_ctx_run_once_timeout(ctx, 100)`), `parked-foreign-writev` (a deterministic
  wrapper checkpoint at `uv_run` entry proves the owner is parked, a foreign thread submits a 16-byte
  one-chunk writev, and a following drive applies and drains it), `owner-unparked-wheel-wake`
  (owner calls `np_uv_ctx_wheel_wake(handle)` while unparked, then the next timeout iteration),
  and `writev-full-trywrite-alloc` (two chunks 17 + 23 = 40 bytes on a drained loopback
  connection; submission and apply windows record wrapped allocations, `memcpy`, `uv_try_write`
  and `uv_write`). Counts are deterministic observer counts; no timing relation is asserted.
- **`echo` (paired fresh-server throughput):** workers `{1, 2, 4, 8}` × connections `{1, 8}` =
  eight shapes; 5000 rounds per connection (declared `rounds=5000`, client `rounds=40000` for
  `conns=8` and `5000` for `conns=1`), 1024-byte payload, `async` mode, 6 cycles per shape,
  fresh server per arm, alternating order starting `base head`, compiled client, ports starting
  at `20100 + 20 * shape_index`. Each server arm is
  `<defuncEcho> <port> async --bind-host 127.0.0.1 --workers <W>` with `LD_LIBRARY_PATH`
  pointing at that arm's `.lake/build/lib`; readiness uses a TCP connect probe plus a 0.1 s
  settle outside client timing; `/proc/loadavg` is recorded before launch and after wait for
  every arm. `headOverBase` is same-cycle head rps / base rps, dimensionless. No cross-cycle or
  cross-invocation ratio is computed.
- **WH7 (borrowed-write copy cost):** re-verified with
  `nix develop -c bash tests/wake-handshake-write-contract.sh WH7` (the existing deterministic
  fixture `tests/wake-handshake-write-contract.md` is the copy-cost instrument; its output went
  to external scratch `wh7.log`, not into the raw record — see **Limits and residual findings**).

## Observed results

### Deterministic observer counts (base `0ced2e6` → head `02b4c9c`)

Run under load `2.43/2.98/3.03` before and after on both sides. These are deterministic
single-run observer counts and the primary evidence.

| observation | observed (base `0ced2e6`) | observed (head `02b4c9c`) | instrument |
| --- | --- | --- | --- |
| `owner-unparked-writev` targeted / other `uv_async_send` | 1 / 0 | 0 / 0 | link-wrapped `uv_async_send`; ctx handle 1, conn 8192, ticket 33025 |
| `owner-unparked-writev` next iteration `uv_run` ONCE / NOWAIT | 1 / 0 | 0 / 1 | link-wrapped `uv_run`; returns active; wheel timer start/stop 1/1 on both sides |
| `owner-unparked-writev` delivery | 1 event kind 3, conn 8192, arg 0, ticket 33025; peer 16 B exact | same | `np_uv_ctx_events_ticketed` drain + raw peer fd |
| `parked-foreign-writev` parked entry, targeted / other sends | entered 1, 1 / 0 | entered 1, 1 / 0 | deterministic `uv_run` entry checkpoint + link-wrapped `uv_async_send`; same-run positive control |
| `parked-foreign-writev` delivery | 1 event kind 3, conn 12288, arg 0, ticket 33281; peer 16 B exact | same | event drain + raw peer fd |
| `owner-unparked-wheel-wake` targeted / other `uv_async_send` | 1 / 0 | 0 / 0 | link-wrapped `uv_async_send`; raw `BaseIO Unit` result 1, `nextOk=1` on both sides |
| `owner-unparked-wheel-wake` next iteration `uv_run` ONCE / NOWAIT | 1 / 0 | 0 / 1 | link-wrapped `uv_run`; wheel timer start/stop 1/1 on both sides |
| `writev-full-trywrite-alloc` `pre_try_alloc_count` / size | 1 / 224 B | 0 / 0 B | link-wrapped `malloc`/`realloc`/`calloc` before first wrapped `uv_try_write`; block allocation 40 B and two submission `memcpy` calls totalling 40 B on both sides |
| `writev-full-trywrite-alloc` apply calls | `uv_try_write` 1 (len 40, ret 40), `uv_write` 0 | same | link-wrapped `uv_try_write`/`uv_write`; event kind 3, conn 20480, arg 0, ticket 33793 |
| `writev-full-trywrite-alloc` peer bytes | 40 B exact | 40 B exact | raw peer fd; peer exact on both sides |

Limits of these counts: each side runs once; only link-wrapped symbol calls are counted
(compiler-inlined copies and kernel/memory-bandwidth cost are outside the instrument); the
`__memcpy_chk` wrapper is recorded as `memcpy`; no timing relation or threshold is asserted.
**Decision:** keep; these deterministic counts are the primary evidence.

### Paired queued-apply latency (base `0ced2e6` vs head `02b4c9c`)

Per-cycle readings in nanoseconds; each row is a same-session pair (cycle 1, 3, 5 order
`base-head`; cycle 2, 4, 6 order `head-base`). Host load across all 12 arms was
`1.33–2.47 / 2.67–3.13 / 2.92–3.08` (1/5/15-minute averages).

| cycle | base `0ced2e6` p50 / p99 / max / min / over50ms | head `02b4c9c` p50 / p99 / max / min / over50ms | `headOverBaseMax` |
| ---: | --- | --- | ---: |
| 1 | 100111598 / 100119883 / 100122208 / 100074998 / 100 | 421 / 711 / 772 / 400 / 0 | 0.0000 |
| 2 | 100114022 / 100118622 / 100119213 / 100033981 / 100 | 431 / 652 / 851 / 411 / 0 | 0.0000 |
| 3 | 100114393 / 100120305 / 100120916 / 100082693 / 100 | 441 / 602 / 821 / 411 / 0 | 0.0000 |
| 4 | 100114073 / 100121947 / 100122899 / 100019182 / 100 | 471 / 621 / 721 / 410 / 0 | 0.0000 |
| 5 | 100116047 / 100127308 / 100134451 / 100024552 / 100 | 440 / 511 / 641 / 420 / 0 | 0.0000 |
| 6 | 100114745 / 100119333 / 100124632 / 100023210 / 100 | 431 / 481 / 672 / 420 / 0 | 0.0000 |

Six-cycle observed ranges (base `0ced2e6` / head `02b4c9c`): p50 `100111598–100116047` /
`421–471`, p99 `100118622–100127308` / `481–711`, max `100119213–100134451` / `641–851`, min
`100019182–100082693` / `400–420`; samples over 50 ms total `600` (100 in each of 6 cycles) /
`0`. The base wheel-cap readings (about 100.1 ms) and head readings are paired observed
readings, not a threshold or a general latency guarantee; the shape's limit (empty measured-call
queue and a setup-recorded event) is stated in **Commands and method**. **Decision:** keep the
event-ready return, with the deterministic counts as primary evidence; the paired readings
claim no threshold and no guaranteed speedup.

### Paired echo throughput (base `0ced2e6` → head `02b4c9c`)

Six paired fresh-server cycles per shape; per-cycle `headOverBase` in cycle order 1–6; rps is
from the compiled client's `rps=` field. Median of six is the average of the third and fourth
sorted values. Host load per shape is 1/5/15-minute averages recorded on the arms. Overall echo
load across all 96 arms was `2.15–3.88 / 2.89–3.19 / 2.99–3.09`.

| shape (workers×conns) | per-cycle `headOverBase` (base `0ced2e6` → head `02b4c9c`) | base `0ced2e6` rps median (range) | head `02b4c9c` rps median (range) | load 1/5/15m |
| --- | --- | --- | --- | --- |
| `w1-c1` | 1.1081, 1.0919, 1.1388, 1.0699, 1.2298, 1.1395 | 67937.2 (64346.3–69476.1) | 75959.8 (71947.5–79133.3) | 2.36–2.47 / 2.95–2.98 / 3.01–3.03 |
| `w1-c8` | 1.0178, 0.8834, 1.0598, 1.0583, 0.7642, 1.0601 | 158512.5 (156386.6–162527.4) | 163226.5 (121110.8–172005.7) | 2.25–2.36 / 2.92–2.95 / 3.00–3.01 |
| `w2-c1` | 1.0133, 1.1632, 0.9769, 2.6233, 0.9503, 2.5817 | 54400.7 (27280.4–70672.3) | 67653.6 (49660.2–74765.4) | 2.15 / 2.89 / 2.99 |
| `w2-c8` | 0.5118, 0.8738, 1.1063, 1.1224, 0.9502, 0.8031 | 113767.6 (83148.8–123367.6) | 95955.5 (59586.5–117218.2) | 2.26–2.46 / 2.89–2.94 / 2.99–3.01 |
| `w4-c1` | 1.2795, 1.0788, 0.7993, 2.7142, 1.0100, 1.1184 | 57582.4 (26220.9–64206.0) | 64584.9 (50545.0–71168.2) | 3.56 / 3.15 / 3.08 |
| `w4-c8` | 1.0081, 1.0085, 1.0178, 0.8698, 1.2447, 1.0391 | 93170.1 (75664.4–99507.6) | 96470.8 (78621.5–100357.1) | 2.67–2.97 / 3.01–3.08 / 3.04–3.06 |
| `w8-c1` | 1.1242, 1.4678, 1.1894, 1.0681, 1.0485, 2.5125 | 59399.2 (28060.4–64539.1) | 68853.6 (66094.2–70501.6) | 3.41–3.78 / 3.08–3.16 / 3.05–3.08 |
| `w8-c8` | 0.7003, 1.1068, 1.0547, 0.9774, 1.1601, 0.7586 | 72706.4 (64881.4–83456.6) | 72414.4 (50699.0–80809.5) | 3.57–3.88 / 3.14–3.19 / 3.07–3.09 |

**Echo decision:** ratios cross 1 for six of the eight shapes (`w1-c8`, `w2-c1`, `w2-c8`,
`w4-c1`, `w4-c8`, `w8-c8`); `w1-c1` (`1.0699–1.2298`) and `w8-c1` (`1.0485–2.5125`) stay above
1 in all six cycles. The matrix includes low outliers (`0.5118` `w2-c8` cycle 1, `0.7003`
`w8-c8` cycle 1) and high outliers (`2.7142` `w4-c1` cycle 4, `2.6233` `w2-c1` cycle 4,
`2.5817` `w2-c1` cycle 6, `2.5125` `w8-c1` cycle 6) on a shared, loaded host. **Inconclusive;
no throughput claim** and no timing threshold.

### Borrowed-write copy cost (WH7; measured on `02b4c9c`, same assertions green on `0ced2e6`)

The deterministic copy-count instrument is `tests/wake-handshake-write-contract.sh WH7` (pass-through
link-wrapped `malloc`, `realloc`, `calloc`, `memcpy`, `__memcpy_chk` recorded as `memcpy`,
`uv_try_write`, `uv_write`, `uv_run` over the real shim `np_uv_ctx_writev_t` ABI and a real
loopback connection). Command to re-verify:
`nix develop -c bash tests/wake-handshake-write-contract.sh WH7`.

| shape | observed deterministic counts (head `02b4c9c`; same shape assertions passed at base `0ced2e6`) |
| --- | --- |
| A: chunks `[17, 23, 0, 4000]` (3 non-empty, total 4040 B) | 1 copied-block allocation 4040 B; 3 submission `memcpy` calls totalling 4040 B at offsets `0:17`, `17:23`, `40:4000`; 0 apply-window block-overlapping `memcpy`; 1 `uv_try_write` with buffer base = block, length 4040, full return 4040; 0 `uv_write`; event kind 3 arg 0 ticket; exact 4040 peer bytes after caller mutation (`mutated=1`) |
| B: chunks `[0, 0]` (total 0 B) | no copied block, no `memcpy`, no `uv_try_write`/`uv_write`, 0 peer bytes |
| C: chunks `[524288, 524288]` (total 1048576 B, small accepted socket send buffer / peer receive buffer, no peer read during apply) | 1 copied-block allocation 1048576 B; 2 submission `memcpy` calls totalling 1048576 B at `0:524288`, `524288:524288`; 0 block-overlapping apply `memcpy`; 1 partial `uv_try_write` with `0 < try_ret < 1048576`; 1 `uv_write` from `block + try_ret` of length `1048576 - try_ret`; exact 1048576 peer bytes (`peer_exact=1`) |

The fixture records `decision=keep-copy-reject-borrow` and `no_timing_threshold=1`. **Limits:**
only wrapped symbol calls are counted (compiler-inlined copies and kernel/memory-bandwidth cost
are outside the instrument); `__memcpy_chk` is recorded as `memcpy`; Shape C's partial return
magnitude depends on kernel socket buffers, though its counts and remainder offset/length
relation are exact; no timing threshold and no try-write allocation-count relation are asserted
in WH7. **Decision:** keep the current one-block copy per non-empty vectored write and reject
borrowing, conditional on the current absence of a GC-visible pinned/native buffer ownership
facility with a callback-time release path (the shim copies all chunks at submission so the
caller's array and payloads may be dropped or overwritten immediately; holding Lean storage
across an asynchronous libuv completion would need a marking-root/pinning protocol and a
callback-time release path, and shim callbacks never enter Lean). Reopen only if such a facility
is introduced.

## Limits and residual findings

- **Shared host, no pinning.** All runs were on shared host `guanyin` with `pinning=none`,
  local loopback only, no external network and no external LLM. Load moved during the series
  (c-wake `1.33–2.47 / 2.67–3.13 / 2.92–3.08`; echo `2.15–3.88 / 2.89–3.19 / 2.99–3.09`).
- **Deterministic counts are primary evidence.** The four count scenarios ran once per side with
  pass-through wrappers; only wrapped symbol calls are observed, and no timer or scheduler
  timing is inferred from them.
- **Paired queued-apply shape limit.** The measured `run_once_timeout(ctx, 100)` call has an
  empty queue of its own; the recorded event was produced by the setup
  `run_once_timeout(ctx, 0)` apply and remained undrained. The readings isolate the event-ready
  return path, not general echo latency. Six paired cycles are reported as observed readings;
  no threshold and no guaranteed speedup ratio is asserted.
- **Paired echo is noisy and crosses 1.** The compiled-client fresh-server matrix on a shared
  host does not establish a throughput change; decision is inconclusive with no throughput
  claim, no cross-invocation ratio and no timing threshold.
- **WH7 raw-record gap.** The raw record `bench/results/wake-handshake-02b4c9c.txt` contains no
  WH7 or borrowed-write summary lines (its 195 lines are header, cheader, `crun`, `ccycle`,
  `countsrun`, `whbench|counts`, `erun` and `ecycle` records only). The WH7 re-verification
  command in the series above wrote to external scratch `wh7.log`; the committed WH7 record is
  `tests/wake-handshake-write-contract.md` and its instrument is
  `tests/wake-handshake-write-contract.sh`, with deterministic shapes/counts and
  `decision=keep-copy-reject-borrow` stated above. No raw-record result was invented or
  backfilled.
- **No prior number withdrawn.** `docs/PERFORMANCE.md` §§1–17, §19.5 and A255 remain their own
  commits' historical records; §21 does not retroactively compare against them. This campaign
  asserts no timing threshold and no unsupported speedup claim.

## File index

- `bench/results/wake-handshake-02b4c9c.txt` — raw record (45,497 bytes, 195 lines, SHA-256
  `5c4a298187e45b866da1859cf1528ec594ba1fc37b87fbb383218b58aa9694c5`).
- `bench/results/campaign-wake-handshake-02b4c9c.md` — this sidecar.
- `bench/wake-handshake.sh` — measurement harness (`header`, `c-wake`, `counts`, `echo`,
  `help`; SHA-256 `8eecbc506e8fdfa8c3a9fdb87c6d8c8b8bf3e5e7e3a9025a2e30500a46fda0a9`).
- `bench/wake-handshake.c` — C instrument (SHA-256
  `b4c4e92ac5cb7b7aad2dd95024f9a432b3c47b236b97e6e82b1d44045554b868`).
- `bench/echo-client.rs` — compiled echo client (SHA-256
  `35d2ccab3641976d118a780a939d8c93cc6ecf54a0da0321e235f1e957e2d118`).
- `tests/wake-handshake-write-contract.sh` / `tests/wake-handshake-write-contract.md` — WH7
  deterministic copy-cost fixture and its record.
- `docs/PERFORMANCE.md` §21 — narrative record, tables, decision, limits and raw-record index.
- External scratch (not committed): base/head source archives, build logs, driver binaries, echo
  server logs, `measure.stderr` and `wh7.log`.

# P300 paired callgrind campaign — `f9f2456` (base) against `df0a20b` (runtime)

Paired deterministic callgrind campaign for the P300 owner-lane no-controls eager
receive/settlement fast path. Every row in this sidecar is derived from the raw
paired record `bench/results/callgrind-p300-df0a20b.txt`. No wall-time, throughput,
ratio or threshold claim is made: the record carries callgrind instruction counts,
call counts and exact `pinnedSendMeasure` lines only.

## Provenance

- **Measured runtime commit:** `df0a20b826bbed3242a86c0f5bbd783fe651447f`
  (`df0a20b`), on the measured head tree.
- **Measured base commit:** `f9f2456d9c563628c08cf2b2bd275c703e232d55`
  (`f9f2456`), on an isolated base tree.
- **Date (UTC):** 2026-12-22.
- **Host:** `guanyin`; kernel `Linux 6.18.68`; CPU `AMD Ryzen 9 7950X3D 16-Core Processor`;
  `32` online logical CPUs.
- **Load average snapshots (1/5/15-minute, from `/proc/loadavg`):**
  - base before `3.24/3.48/3.34` (2026-12-22T08:52:09Z);
  - base after `3.45/3.31/3.29` (2026-12-22T08:54:51Z);
  - head before `3.45/3.31/3.29` (2026-12-22T08:54:54Z);
  - head after `3.15/3.19/3.24` (2026-12-22T08:56:31Z).
- **Toolchain:** Lean `4.35.0` (`leanprover/lean4:v4.35.0`), valgrind `3.27.1`
  (`--tool=callgrind`), callgrind summary `events: Ir`.
- **Measured fixture source:** `tests/pinned-owner-lane/OWN9-measure.lean` was copied
  byte-identically into the isolated base tree and compared with `cmp` before the
  base runs; both sides compiled the same measurement source
  (`sha256 1b5b386b64e7829defb5b4d182c384bfb30f47c8697003ed7f4b86d48be4b72b58`).
- **Source-hash provenance:**
  `baseAsyncSha256=83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660`,
  `runtimeAsyncSha256=ed0fe693e3b969e3f90ac4c9e5ba332d7d04a6adf431810de41504518167637b`;
  `LeanIn/Runtime/Net.lean` line count at the runtime commit is `8681`.

## Exact commands and staging

The two sides were built and measured serially, one build or measurement process at
a time, with scratch files under an external `<scratch>` directory outside the
repository. No interleaved wall-time run was made.

```text
cd <repo>
nix develop -c lake build controls
```

The same command ran in the isolated base tree. `OWN9-measure` was then compiled on
each side with identical commands (runtime/head tree shown; base tree substituted the
same relative sources and its own `.lake` tree):

```text
nix develop -c bash -euo pipefail -c '
  repo="<repo>"; tmp="<scratch>"; measure="$repo/tests/pinned-owner-lane/OWN9-measure.lean"
  rsp="$repo/.lake/build/bin/controls.rsp"
  link="$tmp/link.rsp"
  grep -v "LeanIn/Exe/Controls\.c\.o\.export" "$rsp" > "$link"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
      Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      printf "\"%s\"\n" "$repo/.lake/build/ir/LeanIn/$name.c.o.export" >> "$link"
    fi
  done
  cc -shared -fPIC -o "$tmp/lp-atomic.so" \
    "$repo/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export" \
    "$repo/.lake/build/lib/libnetuv.a" -luv
  cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/peer.o" \
    "$repo/tests/pinned-owner-lane/OWN1-peer.c"
  lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/OWN9-measure.c" < "$measure"
  lake env leanc -o "$tmp/OWN9-measure" "$tmp/OWN9-measure.c" "$tmp/peer.o" "@$link"
'
```

Each of the 46 measurements ran in a fresh process:

```text
timeout 600 valgrind --tool=callgrind --quiet \
  --callgrind-out-file="<scratch>/<side>/cg/<mode>-<n>.cg" \
  <scratch>/<side>/OWN9-measure measure <n> <mode> \
  >"<scratch>/<side>/log/<mode>-<n>.out" 2>"<scratch>/<side>/log/<mode>-<n>.err"
```

Every run exited `0`, wrote exactly one `pinnedSendMeasure|n=<N>|mode=<mode>|sent=<n>|done=1`
stdout line, and produced a non-empty callgrind dump. The record's `totalIr` is the
callgrind `summary:` Ir value; `P300-SYMBOL` rows report caller-arc `calls` and
symbol self `Ir` for the queried families.

### Modes, staging and warm-up

Seven eager modes were measured at `N=0`, `N=1` and `N=1000`; the closed-connection
`recv-fallback` control was measured at `N=0` and `N=1`, on both sides. In each
receive mode the loopback peer writes a constant 8192-byte payload and shuts down
before a gate releases the pinned body. Each mode performs one unmeasured size-1
warm-up read that arms read-ahead and leaves the remainder buffered, then `N`
measured size-8 reads (for `N=0` only the warm-up floor runs). The `recv-fallback`
control closes the connection and measures general-path declined reads. The
`recv-with-query-fast`, `recv-async-fast`, `recv-compiled-with-fast` and
`recv-compiled-async-fast` modes run one wrapper body for warm-up plus `N` reads, so
their wrapper entry floor is constant in `N`.

## Paired total Ir

| Mode | base N=0 | base N=1 | base N=1000 | head N=0 | head N=1 | head N=1000 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `recv-fast` | 171198474 | 171220169 | 196326803 | 171265508 | 171282351 | 186285177 |
| `recv-q-fast` | 171220976 | 171265655 | 218662606 | 171225777 | 171241808 | 187129923 |
| `recv-with-fast` | 171280304 | 171328921 | 217066171 | 171224815 | 171237322 | 187081822 |
| `recv-with-query-fast` | 171241682 | 171279955 | 209945569 | 171247539 | 171262379 | 185744249 |
| `recv-async-fast` | 171258394 | 171319533 | 228378770 | 171263493 | 171282466 | 184844849 |
| `recv-compiled-with-fast` | 171271705 | 171325654 | 224494337 | 171343335 | 171361127 | 185484913 |
| `recv-compiled-async-fast` | 171284979 | 171426546 | 243060886 | 171299784 | 171310624 | 183994882 |
| `recv-fallback` | 169999806 | 169968869 | — | 169935971 | 169969204 | — |

`N=0` totals include the constant warm-up and wrapper floors; per-read relations are
the `N=0->N=1` and `N=0->N=1000` call deltas in the raw record.

## Paired symbol slopes and probe increments

All relations below are call-count deltas (`calls`), taken from the raw record's
`P300-DELTA` rows. `fromN=0` absorbs the warm-up floor.

| Symbol family | Base `N=0->N=1` / `N=0->N=1000` | Head `N=0->N=1` / `N=0->N=1000` |
| --- | --- | --- |
| `np_ctx_owner_read_buffered` (all 7 eager modes) | `0/0` / `0/0` | `1/1000` on every eager mode |
| `np_ctx_owner_read` (all eager modes) | `1/1000` on every eager mode | `0/0` on every eager mode |
| `np_ctx_owner_read_take` (all eager modes) | `1/1000` on every eager mode | `0/0` on every eager mode |
| `np_uv_ctx_take_t` (all eager modes) | `1/1000` on every eager mode | `0/0` on every eager mode |
| `OwnerStop.register` boxed | `0/0` on `recv-fast`; `1/1000` on `recv-q-fast`/`recv-with-fast`/`recv-with-query-fast`/`recv-async-fast`; `2/2000` on compiled modes | `0/0` on every eager mode |
| `Leaf.watchCancel` | `0/0` on base `recv-fast`, `recv-q-fast`, `recv-with-query-fast` and `recv-compiled-with-fast`; `1/1000` on base `recv-with-fast`, `recv-async-fast` and `recv-compiled-async-fast` | `0/0` on every eager mode |
| `Leaf.unwatchCancel` | `1/1000` on base `recv-with-fast` only; `0/0` on every other base eager mode | `0/0` on every eager mode |
| `Task.Cancel.new` | `0/0` on direct/query/async modes; `1/1000` on base compiled modes | `0/0` on every eager mode |
| `pinnedTaken` family (`np_pinned_cell_take`, push/pop/attempt) | positive per-read slopes on base eager modes (for example `np_pinned_cell_take`: `recv-fast` `2/2000`, `recv-compiled-with-fast` `4/4000`) | `0/0` on every eager mode |
| `PinnedConn.route` accessor | `0/0` on direct/query/async modes; `1/1000` on base compiled modes | `0/0` on every eager mode |
| folded ICF generic `ProcessWaits.register` `Std_Mutex.atomically` family | constant positive startup/fallback floor, no per-read slope asserted on base | `0/0` on every eager mode |

Head absolute `np_ctx_owner_read_buffered` calls are `1->2->1001` for the direct
eager modes and `2->3->1002` for the compiled eager modes (the extra compiled floor
call is the second warm-up entry); every eager mode has the exact slope `N` from
`N=0`. Base has zero `np_ctx_owner_read_buffered` calls in every run.

### Wrapper floors at head `N=0`

Wrapper floors are constant positive counts at `N=0` on the modes that use
`route.run`/compiled entry, with zero `N` slope:

| Head mode | `PinnedConn.route` | `Pinned.placeOn` lam | `OwnerStop.register` boxed | `Task.Join.new` | `np_pinned_cell_take` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `recv-with-query-fast` | 1 | 1 | 2 | 2 | 7 |
| `recv-async-fast` | 1 | 1 | 2 | 2 | 7 |
| `recv-compiled-with-fast` | 2 | 1 | 3 | 2 | 8 |
| `recv-compiled-async-fast` | 2 | 1 | 3 | 2 | 8 |

For `recv-q-fast` and `recv-with-fast`, the `OwnerStop.register` boxed floor is `1`
at `N=0`, constant in `N`; `recv-fast` has none. These N-independent wrapper floors
are attributed to `route.run`/`Pinned.placeOn`/compiled entry and routed to #298
option 2+1; they are not per-eager-read costs. Compiled eager modes carry constant
positive `OwnerStop`/`Task.Cancel.new`/`Task.Join.new`/pinned-cell take floors at
`N=0` with zero per-read slope; `recv-compiled-async-fast` additionally records one
constant `Leaf.watchCancel` call at `N=0` (zero per-read slope), while
`recv-compiled-with-fast` records no `Leaf.watchCancel`/`Leaf.unwatchCancel` calls at
`N=0` (`Leaf.unwatchCancel` is `0` at `N=0` for both compiled modes).

## Fallback control

`recv-fallback` (closed connection, `N=0->N=1`) is positive for the general
declined-read path on both sides and has zero fast-export slope:

| Symbol / measure | Base `N=0 -> N=1` | Head `N=0 -> N=1` |
| --- | --- | --- |
| `np_ctx_owner_read_buffered` | `0 -> 0` (delta `0`) | `0 -> 0` (delta `0`) |
| `np_ctx_owner_read` | `1 -> 2` (delta `1`) | `1 -> 2` (delta `1`) |
| `np_ctx_owner_read_take` | `0 -> 0` (delta `0`) | `0 -> 0` (delta `0`) |
| `np_uv_ctx_take_t` | `0 -> 0` (delta `0`) | `0 -> 0` (delta `0`) |
| `np_uv_ctx_read_t` | `1 -> 2` (delta `1`) | `1 -> 2` (delta `1`) |
| raw registry (`np_ctx_raw_register_t`, `np_ctx_raw_take_t`) | `1 -> 2` (delta `1`) | `1 -> 2` (delta `1`) |
| `np_pinned_cell_take` | `5 -> 7` (delta `2`) | `5 -> 7` (delta `2`) |
| `lean_io_basemutex_lock` | `77 -> 84` (delta `7`) | `77 -> 84` (delta `7`) |
| `OwnerStop.register` boxed / `Leaf.watchCancel` / `Task.Cancel.new` | positive at `N=0` and `N=1` | positive at `N=0` and `N=1` |

The fallback control shows the detector observes the non-fast general path on the
same symbols; it is an affirmative control, not a performance threshold.

### Base observation (pre-fix)

At `f9f2456` the public receive APIs exist and the same 46 runs complete with exact
`pinnedSendMeasure` lines. The eager assertions fail on base because the fast export
is absent (`np_ctx_owner_read_buffered` calls `0` everywhere), owner-read/take/ctx-take
slopes are `N` (`1/1000`), stop/leaf/cancel/pinned-take/route families slope with `N`
on the modes that use them, and compiled modes show positive route/stop/cancel/token
slopes. No reconstructed cut was staged; the paired record records both sides as
measured.

## Target mapping

- `OwnerStop.register`, `OwnerStop.commitOwner`, private `commitStopItemCore` and
  `onStopItem` are mapped to their queried symbols (`OwnerStop.register`/`commitOwner`
  boxed and redArg variants plus the private `commitStopItemCore`/`onStopItem`
  redArg symbols): zero per-read increment on direct and compiled eager modes, with
  positive N-independent wrapper floors at `N=0` only.
- `Leaf.watchCancel`/`unwatchCancel`, `Task.Cancel.new`/private `Task.Cancel.mint`,
  `Task.Join.new`/join completion family and `pinnedTaken`/`PinnedCell`
  take/push (`np_pinned_cell_take`, `np_pinned_cell_push_owner`,
  `pushPinnedOwnerRaw`, `popPinnedRaw`, `attemptPinned`; the inlined owner-side
  `Executor.takePinned` path is observed through the same pinned-cell symbols)
  have zero per-read slope on direct and compiled eager modes.
- folded ICF generic `ProcessWaits.register` mutex
  (`lp_leanin_Std_Mutex_atomically___at___00__private_LeanIn_Runtime_Io_0__LeanIn_Runtime_ProcessWaits_register_spec__0___redArg`,
  its `'2` alias and `___boxed` variant) and the mutex/condvar/lock-extra families
  have zero per-read slope on eager modes.
- `np_ctx_owner_read_buffered` has positive slope `N` on every eager mode:
  `N=0->N=1` delta `1`, `N=0->N=1000` delta `1000`.
- `np_ctx_owner_read`, `np_ctx_owner_read_take` and `np_uv_ctx_take_t` have slope
  `0` on every eager mode; raw/direct/read/write/direct-slot families have slope `0`
  on eager modes.
- `PinnedConn.route` accessor has slope `0` on every eager mode; wrapper-floor
  route/`placeOn`/stop/token/join floors are positive at `N=0` on wrapper modes and
  constant in `N`.
- fallback control (`recv-fallback`) has positive general owner-read/read-submission/
  raw-registry increments and zero fast-export/owner-take slope.
- No direct downstream H1P measurement was run or claimed. The mapping is from the
  deterministic callgrind symbol counts to the target families and is not a
  throughput or wall-time claim.

## Limits and supersession

- No wall-time, throughput, ratio or threshold claim; the raw record carries
  `noWallTimeClaim=1` and `noThresholdRatio=1`, and callgrind serializes execution
  and models no cache hierarchy on a shared host whose load is recorded above.
- Constant `route.run`/`Pinned.placeOn`/compiled-entry wrapper floors at `N=0` are
  recorded separately and routed to #298 option 2+1.
- Stored/aliased/ascribed/different-`PinnedConn` and other generic
  `PinnedConnRoute.awaitOp` shapes keep the existing generic fallback cost; no eager
  fast-path claim is made for them.
- First EOF before the native EOF flag is observed falls back; repeated EOF is eager
  with zero per-read delta. Eager inline continuation is bounded by buffered volume
  and `MAX_BUF`; no fairness or stack-depth guarantee is claimed.
- No lossless-cancelable receive promise; stop/deadline/cancel/close/first-wins and
  no-loss behavior remain owned by the existing fallback and behavior contracts.
- Mailbox handoff/locks, `Task.Join`/`Drain`, and native owner-read `sub_lock`/TLS/
  direct-gate costs are untouched and routed to #298 option 2+1.
- **P297/§18.5 historical supersession:** the P297 current-tree
  `recv-fast`/`recv-with-fast`/`recv-with-query-fast` readings and the §18.5
  `LeanIn/Async.lean`-unchanged statement are retained as historical measured
  records only. P300 supersedes the current-tree receive readings and changes
  `LeanIn/Async.lean` through the authorized internal lowering; A255 metadata
  `asyncSha256` remains the historical base hash `83940...`, while this campaign
  records `runtimeAsyncSha256=ed0fe693e3b969e3f90ac4c9e5ba332d7d04a6adf431810de41504518167637b`.
- **EL8 baseline note:** EL8 reports the same pre-existing changed-path list on the
  isolated base tree and the head tree (unrelated paths already present before this
  work; no P300, `bench/results/`, or `tests/` path appears in that list). This is
  not a green run and is not waived; it is recorded for handoff in the final
  verification output.
- No concrete external scratch path is committed; `<scratch>` stands for the
  temporary directory used for the raw `.cg` dumps and logs.

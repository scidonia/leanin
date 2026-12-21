# Owner-lane non-multi-threaded mutable cell contract

This page is the behavior contract for `LeanIn.Runtime.OwnerLaneCell`, the single-slot owner-lane mutable cell
and its explicit mark-on-publish operation. `tests/pinned-owner-cell-contract.sh` is the fixture; it builds
temporary artifacts into `mktemp` scratch, runs one selected scenario, loads and validates the scenario's single
structured record, and owns the assertions. No tracked file, Lake target or executable is written.

The contract has three scenarios and one base observation:

- **OC1** — owner roundtrip, exact values, ownership and idempotent destroy.
- **OC2** — unpublished marking rule, `IO.Ref` affirmative control, mark-on-publish, published writes and
  worker release.
- **OC3** — production, test and bench symbol boundary and existing pinned-cell preservation.
- **base** — the isolated `new surface` absence observation at `ed65612c4a2e2929de0f86f3d0786d706f84092a`.

## Caller boundary and common fixture

The contract acts at two public surfaces, exercised in one temporary executable per OC1/OC2 invocation:

- the public Lean API `LeanIn.Runtime.OwnerLaneCell` (`new`, `get`, `set`, `swap`, `markOnPublish`, `destroy`)
  reached through the public `import LeanIn`;
- the public C exports `np_owner_lane_cell_new`, `np_owner_lane_cell_get`, `np_owner_lane_cell_set`,
  `np_owner_lane_cell_swap`, `np_owner_lane_cell_mark_on_publish` and `np_owner_lane_cell_destroy` linked from
  `.lake/build/lib/libpinned_cell.a`.

OC1 uses the Lean public API with `OwnerLaneCell Nat` and the driver's direct native call path with counted
payloads. OC2 uses the Lean public API with
`OwnerLaneCell OcPayload` for the unpublished swap/set loop, `markOnPublish`, published `set`/`swap`,
destroy/shell finalizer, and the `IO.Ref` affirmative control; worker releases pass owned payloads or shells to
the driver's pthread helper, which calls only `lean_dec`. No private cell field, class pointer, static symbol,
queue probe, test hook, socket, network, live clock, timer, entropy, language model or external service is used.
No operation after `destroy` is exercised for its return value.

There is no external system. The fakes are:

- the driver's counted external payload class (`oc_payload_t { uint64_t tag; }`) with a non-null empty `foreach`,
  whose finalizer atomically increments a driver counter and frees the payload; its probes read the payload's
  tag, `lean_is_mt` bit, absolute reference count and the finalizer count;
- the driver's `oc_mark_shell_mt` helper, which marks an `IO.Ref` shell MT with the public runtime
  `lean_mark_mt` call, and the read-only `oc_is_mt_obj` shell probe, both used only by the OC2 `IO.Ref`
  affirmative control;
- a fresh pthread worker created and joined inside the driver for each cross-thread published-release check. It
  performs one `lean_dec` and records only the different-thread bit; it uses no barrier timing, clock, sleep or
  shared state race to decide the outcome.

### Build and linking

The fixture requires `lakefile.lean`, `lake-manifest.json`, `c/pinned_cell.c`,
`LeanIn/Runtime/OwnerLaneCell.lean`, `LeanIn.lean`, and the built tree. It builds the needed archives with
`lake build ...` under the build watchdog, compiles `tests/pinned-owner-cell/OC-driver.c` to a temporary object
with `${CC:-cc} -c -O2 -fPIC -pthread -I"$(lean --print-prefix)/include"`, compiles
`tests/pinned-owner-cell/OC-caller.lean` to temporary C with the project's `lake env lean --stdin -c` recipe,
and links one temporary executable with `lake env leanc` against `-L .lake/build/lib -lleanin_LeanIn -lpinned_cell
-lnetuv -luv -pthread`. A missing source, missing build tree, compile/link failure, missing executable or
watchdog expiry is a setup error (exit 2), never an assertion result.

### Record grammar and loader

Every scenario invocation prints exactly one line on stdout:

```
record:pinnedOwnerCell|case=<OC1|OC2|OC3>|<key>=<value>|...|done=1
```

No other stdout line is produced. The shell loader validates before assertions:

- the prefix is exactly `record:pinnedOwnerCell`, the next member is `case=<selected id>`, the remaining key names
  are the scenario's exact expected key names in exact expected order, with no missing, repeated, extra or
  out-of-order key, and `done=1` is last;
- every numeric field is a non-negative decimal (`is_nat`), every bit field is `0` or `1`, and `done` is `1`;
- there is exactly one stdout line: a missing record, a repeated trailing record or any extra output line is a
  setup error (exit 2).

Before the real record is parsed, the loader runs a self-test in subshells on synthetic records: a synthetic
valid record for each scenario ID using its exact key list and in-domain values, plus rejection cases for a wrong
case id, missing key, repeated key, extra key, out-of-order key, a non-decimal numeric field, a negative numeric
field, a non-bit bit field, a wrong `done` value, a wrong prefix, an empty member, a missing record, a duplicate
trailing record and an extra output line. Any loader self-test failure is exit 2. A real record that fails the
loader is exit 2; only a scenario's own `Then` relation failing is exit 1.

Shell assertions bind named record fields and compare them with `-eq`; numeric relations use parsed integers
and named operands (for example `publishSetFinalized = publishBaseFinalized + 1` and
`workerValueAfterFinalized = workerValueBeforeFinalized + 1`), never token presence in rendered text. Affirmative
or present observations are asserted before absence, immutability or no-further-release assertions.

Exit status is `0` when every relation of the selected scenario holds, `1` when one of the scenario's own `Then`
relations fails, and `2` on a setup or precondition failure (usage, missing repository file or built tree,
build/compile/link failure, watchdog timeout, caller nonzero exit, missing/repeated/extra/malformed record or
field, or loader self-test failure). A timeout bounds a hang and is never the `Then`.

### FFI note

`OwnerLaneCell.get` and `swap` take `[Nonempty α]` at Lean elaboration because their result is the opaque
`BaseIO α`; the argument is a proof and is erased at code generation, with no runtime argument and no C ABI
change. Scenarios use `Nat` and the temporary `OcPayload` with a proof-erased `Nonempty OcPayload` instance.
`new` returns an IO-result envelope; `set`, `markOnPublish` and `destroy` return a raw `Unit` (`lean_box(0)`);
`get` and `swap` return raw owned payload references.

## Common reachability and base observation — `new surface` at `ed65612`

At the nominated base `ed65612c4a2e2929de0f86f3d0786d706f84092a` neither the public module
`LeanIn.Runtime.OwnerLaneCell` nor any `np_owner_lane_cell_*` export exists. This is a `new surface`: the
intended external boundary is absent under any name, so no pre-fix red run, staged cut or reconstructed baseline
is used. The observation is an isolated throwaway archive outside the repository with the three base probe and
control files copied into its `tests/pinned-owner-cell/` directory.

### Absence evidence

The base archive is extracted with `git archive ed65612c4a2e2929de0f86f3d0786d706f84092a | tar -x -C <base>` in
a fresh `mktemp` directory, and `tests/pinned-owner-cell/OC-base-module-probe.lean`,
`OC-base-probe.lean` and `OC-base-control.lean` are copied into `<base>/tests/pinned-owner-cell/`.

The observation commands and results, with `<base>` naming the fresh temporary archive directory:

```bash
BASE=$(mktemp -d)
git -C <worktree> archive ed65612c4a2e2929de0f86f3d0786d706f84092a | tar -x -C "$BASE"
mkdir -p "$BASE/tests/pinned-owner-cell"
cp <worktree>/tests/pinned-owner-cell/OC-base-probe.lean \
   <worktree>/tests/pinned-owner-cell/OC-base-module-probe.lean \
   <worktree>/tests/pinned-owner-cell/OC-base-control.lean \
   "$BASE/tests/pinned-owner-cell/"
# each exited 0
```

File and public-import absence:

```text
$ test ! -e "$BASE/LeanIn/Runtime/OwnerLaneCell.lean"
exit 0 (no output)

$ git -C <worktree> ls-tree --name-only ed65612c4a2e2929de0f86f3d0786d706f84092a:LeanIn/Runtime
exit 0
AtomicUInt64.lean
Basic.lean
Blocking.lean
Clock.lean
Driver.lean
Io.lean
LaneHandoff
Leaf.lean
Multi.lean
Net.lean
PinnedCell.lean
Scope.lean
Time.lean
VM.lean
(no OwnerLaneCell.lean entry)

$ cd "$BASE" && grep -rn 'np_owner_lane_cell_' LeanIn/ c/ LeanIn.lean
exit 1, zero output lines

$ cd "$BASE" && grep -rnE 'OwnerLaneCell|owner_lane_cell' LeanIn/ c/ LeanIn.lean
exit 1, zero output lines

$ cd "$BASE" && grep -n 'OwnerLaneCell' LeanIn.lean
exit 1, zero output lines
```

The base `LeanIn.lean` public import list (lines 1-35) has no `public import LeanIn.Runtime.OwnerLaneCell`;
the exact `OwnerLaneCell` search returns no line. The base `LeanIn/Test/Control.lean` contains a local Lean
variable named `ownerLaneCell` at lines 22999, 23002, 23005 and 23008; the exact `OwnerLaneCell` and
`owner_lane_cell` spellings do not match it.

Base builds and interpreter loader (under the machine-wide heavy-build lock):

```text
$ cd "$BASE" && nix develop -c lake build LeanIn
exit 0
Build completed successfully (77 jobs).

$ cd "$BASE" && nix develop -c lake build controls
exit 0
Build completed successfully (151 jobs).

$ cd "$BASE" && cc -shared -fPIC -o "$BASE/lp-atomic.so" \
    .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export \
    .lake/build/lib/libnetuv.a -luv
exit 0 (lp-atomic.so produced)
```

Public module probe (unknown module/file diagnostic):

```text
$ cd "$BASE" && nix develop -c lake env lean tests/pinned-owner-cell/OC-base-module-probe.lean
exit 1
leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
tests/pinned-owner-cell/OC-base-module-probe.lean:1:0: error: object file '$BASE/.lake/build/lib/lean/LeanIn/Runtime/OwnerLaneCell.olean' of module LeanIn.Runtime.OwnerLaneCell does not exist
```

The unloaded interpreter reported the unknown module directly; no loader prerequisite appeared and no
`--load-dynlib` rerun was needed for this probe.

Public identifier probe with the loader (unknown identifier diagnostics):

```text
$ cd "$BASE" && nix develop -c lake env lean --load-dynlib="$BASE/lp-atomic.so" \
    tests/pinned-owner-cell/OC-base-probe.lean
exit 1
leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
tests/pinned-owner-cell/OC-base-probe.lean:3:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OwnerLaneCell`
tests/pinned-owner-cell/OC-base-probe.lean:4:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OwnerLaneCell.new`
tests/pinned-owner-cell/OC-base-probe.lean:5:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OwnerLaneCell.get`
tests/pinned-owner-cell/OC-base-probe.lean:6:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OwnerLaneCell.set`
tests/pinned-owner-cell/OC-base-probe.lean:7:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OwnerLaneCell.swap`
tests/pinned-owner-cell/OC-base-probe.lean:8:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OwnerLaneCell.markOnPublish`
tests/pinned-owner-cell/OC-base-probe.lean:9:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OwnerLaneCell.destroy`
```

This is the absence evidence: the intended public module and every operation name are absent under any name at
the nominated base.

### Detector-validity control (separate role, same detectors)

The same interface detectors—exact source searches, the public-import check and Lean elaboration against the same
base libraries—are shown affirmative on existing names in the same archive. This role carries detector validity
only and does not establish absence.

Same-archive searches on existing names (all exit 0, nonempty):

```text
$ cd "$BASE" && grep -rn 'PinnedCell' LeanIn/
exit 0, 52 lines (for example LeanIn/Exe/PinnedPrivateBench.lean:4 import LeanIn.Runtime.PinnedCell)

$ cd "$BASE" && grep -n 'np_pinned_cell_new' LeanIn/Runtime/PinnedCell.lean
exit 0
60:@[extern "np_pinned_cell_new"] opaque new : IO PinnedCell

$ cd "$BASE" && grep -rn 'AtomicUInt64' LeanIn/
exit 0, 296 lines

$ cd "$BASE" && grep -n 'np_atomic_u64_new' c/netuv.c
exit 0
919:LEAN_EXPORT lean_object *np_atomic_u64_new(uint64_t initial) {
```

Loaded control on the same base libraries (`--load-dynlib="$BASE/lp-atomic.so"` alone; no pinned-cell shared
library was needed):

```text
$ cd "$BASE" && nix develop -c lake env lean --load-dynlib="$BASE/lp-atomic.so" \
    tests/pinned-owner-cell/OC-base-control.lean
exit 0
leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
LeanIn.Runtime.PinnedCell : Type
LeanIn.Runtime.PinnedCell.new : IO LeanIn.Runtime.PinnedCell
LeanIn.Runtime.PinnedCell.pushOwner {α : Type} (cell : LeanIn.Runtime.PinnedCell) (item : α) : BaseIO Unit
LeanIn.Runtime.PinnedCell.tryPushForeign {α : Type} (cell : LeanIn.Runtime.PinnedCell) (item : α) : BaseIO UInt64
LeanIn.Runtime.PinnedCell.take {α : Type} (cell : LeanIn.Runtime.PinnedCell) : BaseIO (Option α)
LeanIn.Runtime.PinnedCell.destroy (cell : LeanIn.Runtime.PinnedCell) : BaseIO Unit
LeanIn.Runtime.AtomicUInt64 : Type
LeanIn.Runtime.AtomicUInt64.new (initial : UInt64) : IO LeanIn.Runtime.AtomicUInt64
LeanIn.Runtime.AtomicUInt64.loadAcquire (cell : LeanIn.Runtime.AtomicUInt64) : BaseIO UInt64
LeanIn.Runtime.AtomicUInt64.storeRelease (cell : LeanIn.Runtime.AtomicUInt64) (value : UInt64) : BaseIO Unit
```

The same exact searches, public-import check and elaboration detector therefore resolve existing public names
at the same base revision, while the exact `OwnerLaneCell` spellings and both probes remain absent.

### Equivalent-exposure check

The same base archive carries no owner-lane non-MT generic mutable cell under another name:

- **`PinnedCell` is a queue, not a generic mutable cell.** Base `LeanIn/Runtime/PinnedCell.lean` declares opaque
  `PinnedCell` with `new`, `pushOwner`, `tryPushForeign`, `pushAfterClose`, `take`, scalar counters/close and
  `destroy`, with no single-slot generic `get`/`set`/`swap`, no unpublished non-marking mode and no explicit
  mark-on-publish. Its `c/pinned_cell.c` calls `lean_mark_mt` on every admitted payload at push
  (`push_owner`, `try_push_foreign`) before taking the queued reference; it exposes no stored-value slot.
- **`AtomicUInt64` is a scalar atomic.** Base `LeanIn/Runtime/AtomicUInt64.lean` declares opaque
  `AtomicUInt64` with `new (initial : UInt64)`, `loadAcquire : BaseIO UInt64`, `storeRelease ... (value : UInt64)`
  and `fetchAddRelaxed`; `c/netuv.c` stores only an unboxed 64-bit word (`np_atomic_u64_new`), never a generic
  `α` payload.
- **`IO.Ref` and `Std.Mutex` are marked-MT cells with per-write marking, not owner-lane non-MT cells.** Base
  `LeanIn/Sched/OwnerCell.lean` is a private mutex plus `IO.Ref α` under `LeanIn.Sched`; its operations take the
  lock and use `IO.Ref.get`/`set`. Lean core `IO.mkRef` creates a single-threaded reference; once a reference is
  MT or persistent, `lean_st_ref_put`/`lean_st_ref_swap` call `lean_mark_mt` on the stored value before storing
  (`Ref.set` is implemented as `Ref.swap`). OC2 includes the same-run affirmative control observing an MT-marked
  `IO.Ref` storing a counted payload with `lean_is_mt == 1`. No existing public operation stores a generic value
  on one owner lane without marking on every write.
- **No owner-lane non-MT generic mutable cell exists under any name.** The exact base searches find no
  `OwnerLaneCell`/`owner_lane_cell`/`np_owner_lane_cell_`; the remaining generic slot surfaces are the
  lock/MT-marked `IO.Ref`, `Std.Mutex` and `Sched.OwnerCell`; `PinnedCell` is a queue and `AtomicUInt64` is a
  scalar. No equivalent external boundary exists under another name.

Observed base anchors on the same archive:

```text
LeanIn/Runtime/PinnedCell.lean
 54: opaque PinnedCell : Type
 60: @[extern "np_pinned_cell_new"] opaque new : IO PinnedCell
 65: @[extern "np_pinned_cell_push_owner"] opaque pushOwner ...
 71: @[extern "np_pinned_cell_try_push_foreign"] opaque tryPushForeign ...
 78: @[extern "np_pinned_cell_push_after_close"] opaque pushAfterClose ...
 85: @[extern "np_pinned_cell_take"] opaque take ...
 89: depth, 92: taken, 96: ready, 99: preferPinned, 102: setPreferPinned,
107: closeAdmission, 113: destroy (scalar counters and lifecycle)
c/pinned_cell.c
270: NP_CELL(push_owner), 290: NP_CELL(try_push_foreign), 310: NP_CELL(push_after_close);
281, 298, 323: lean_mark_mt(item) before each admitted append
(no single-slot generic get/set/swap export)

LeanIn/Runtime/AtomicUInt64.lean
 42: opaque AtomicUInt64 : Type
 48: @[extern "np_atomic_u64_new"] opaque new (initial : UInt64) : IO AtomicUInt64
 52: @[extern "np_atomic_u64_load_acquire"] opaque loadAcquire ... : BaseIO UInt64
 56: @[extern "np_atomic_u64_store_release"] opaque storeRelease ... (value : UInt64) : BaseIO Unit
 62: @[extern "np_atomic_u64_fetch_add_relaxed"] opaque fetchAddRelaxed ...
c/netuv.c
919: np_atomic_u64_new, 933: np_atomic_u64_load_acquire, 940: np_atomic_u64_store_release,
948: np_atomic_u64_fetch_add_relaxed (unboxed 64-bit word only)

LeanIn/Sched/OwnerCell.lean
  8: private structure OwnerCellImpl (α : Type)
  9:   mutex : Std.BaseMutex
 10:   state : IO.Ref α
 48: def new (value : α) : IO (OwnerCell α) (50: IO.mkRef value)
 54: def atomically ... (57: impl.state.get, 59: impl.state.set nextState)

Lean core 4.35.0 (commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc)
Init/System/ST.lean
186: @[extern "lean_st_mk_ref"]
188: @[extern "lean_st_ref_get"]
190: @[extern "lean_st_ref_swap"]
194: @[extern "lean_st_ref_put"]
199: @[inline] def Ref.set ... := do discard <| Ref.swap r a
Std/Sync/Mutex.lean
116: The type `Mutex α` is similar to `IO.Ref α`, except that concurrent accesses are guarded by a mutex
119: structure Mutex (α : Type) ...
```

The toolchain's runtime source at the same commit (`src/runtime/io.cpp:1435-1440, 1457, 1502-1538`) creates
references single-threaded and calls `mark_mt` on the stored value in `lean_st_ref_put`/`lean_st_ref_swap` when
the reference is MT or persistent. No base file defines an owner-lane non-MT generic mutable cell under any
name.

No reconstructed baseline or staged cut is used. The intended boundary is present on the implemented bytes and
is pinned green by OC1 and OC2; OC3 additionally pins the new block's production/test/bench symbol boundary and
preservation of the existing symbol counts.

## Scenario records

All scenarios cite the common `new surface` base observation above and run on the implemented bytes. Values are
fixed constants; fields are decimal unless marked bit (`0|1`).

### OC1 — owner roundtrip, exact values, ownership and idempotent destroy

**Actor.** A public Lean caller on one thread using the public `LeanIn.Runtime.OwnerLaneCell` API over `Nat` and
a temporary counted payload type, plus the temporary driver acting as a direct C caller of the public
`np_owner_lane_cell_*` exports with counted payloads.

**Boundary.** Public Lean module `LeanIn.Runtime.OwnerLaneCell` (`new`, `get`, `set`, `swap`, `markOnPublish`,
`destroy`) reached from `import LeanIn`, and the public C exports `np_owner_lane_cell_*` called directly from
`OC-driver.c`; driver-owned payload probes (`tag`, `is_mt`, `rc`, finalizer count). No private cell state.

**Given.** One fresh scenario process; driver finalizer count reset to 0. Lean path: a cell created with initial
`Nat` 11. Native path: counted payload tags `100` (initial), `101` (set), `102` (swap), and a second cell with
payloads `200` (initial), `201` (set), `202` (swap).

**When.**
1. Lean public API (`OwnerLaneCell Nat`): `new 11`, `get`, `set 22`, `get`, `swap 33`, `get`, `set 33`
   (passing the currently stored value; the cell owns one reference and the caller transfers another), `get`,
   `markOnPublish`, `swap 44`, `get`, then `destroy` twice (repeated destroy is idempotent; no return-value
   assertion after destroy).
2. Native C caller (`OC-driver.c` `oc1_native_run` via the public exports): payload `100` is handed to
   `np_owner_lane_cell_new`; `get` returns an owned alias tag 100 (observe tag, MT flag and rc before dropping
   the alias, then stored rc after the alias is dropped). `set` payload `101` releases payload `100` exactly once
   (finalizer delta 1). `swap` payload `102` returns owned old payload `101` (observe tag, rc 1, MT 0), and
   dropping it releases `101` exactly once (finalizer delta 1). `destroy` releases stored `102` exactly once
   (finalizer delta 1); a second `destroy` and then dropping the shell via `oc_drop_owner_cell` release nothing
   further.
3. Second native cell: payload `200` initial, `set` `201` (releases 200 once), `swap` `202` (returns/drops 201
   once), then drop the shell with `oc_drop_owner_cell` without prior `destroy`; the shell finalizer releases
   stored `202` exactly once and frees the shell. Record the finalizer count immediately before and after the
   shell drop.

**Then.** Lean value relations: `leanNewGet = 11`, `leanSetGet = 22`, `leanSwapOld = 22`, `leanSwapNew = 33`,
`leanSameSetGet = 33`, `leanPublishedSwapOld = 33`, `leanPublishedGet = 44`. Native ownership relations:
`nativeGetTag = 100`, `nativeGetMt = 0`, `nativeGetRc = 2` (stored + owned get alias),
`nativeStoredRcAfterAliasDrop = 1`, `nativeSetTag = 101`, `nativeSetFinalized = 1`,
`nativeSwapOldTag = 101`, `nativeSwapOldRc = 1`, `nativeSwapOldMt = 0`, `nativeSwapFinalized = 2`,
`nativeDestroyFinalized = 3`, `nativeRepeatDestroyFinalized = 3`, `nativeShellAfterDestroyFinalized = 3`,
`nativeLiteralShellBefore = 5`, `nativeLiteralShellAfter = 6` (delta exactly 1). Repeated destroy and the shell
drop after destroy release nothing; the literal shell drop without destroy releases its stored value exactly
once. Operations after destroy (`get`/`set`/`swap`/`markOnPublish`) are not asserted.

**Why.** The cell must return exact stored tags and old values through both the Lean public API and the native C
export ABI, transfer ownership exactly once across `new`/`get`/`set`/`swap`, release stored values exactly once
through `destroy` and the shell finalizer, and make repeated `destroy` idempotent.

**Record line.**

```
record:pinnedOwnerCell|case=OC1|leanNewGet=<n>|leanSetGet=<n>|leanSwapOld=<n>|leanSwapNew=<n>|leanSameSetGet=<n>|leanPublishedSwapOld=<n>|leanPublishedGet=<n>|nativeGetTag=<n>|nativeGetMt=<0|1>|nativeGetRc=<n>|nativeStoredRcAfterAliasDrop=<n>|nativeSetTag=<n>|nativeSetFinalized=<n>|nativeSwapOldTag=<n>|nativeSwapOldRc=<n>|nativeSwapOldMt=<0|1>|nativeSwapFinalized=<n>|nativeDestroyFinalized=<n>|nativeRepeatDestroyFinalized=<n>|nativeShellAfterDestroyFinalized=<n>|nativeLiteralShellBefore=<n>|nativeLiteralShellAfter=<n>|done=1
```

### OC2 — unpublished marking rule, `IO.Ref` control, mark-on-publish, published writes and worker release

**Actor.** A public Lean caller on one thread using `LeanIn.Runtime.OwnerLaneCell` over a temporary counted
payload type and `IO.Ref` for the affirmative control, plus the driver's joined pthread worker for
published-value and published-shell release.

**Boundary.** Public Lean API `OwnerLaneCell.new`/`get`/`set`/`swap`/`markOnPublish`/`destroy`, public
`IO.mkRef`/`IO.Ref.get`/`set`/`swap`, temporary driver payload probes (`tag`, `is_mt`, `rc`, finalizer count),
the driver's `lean_mark_mt` helper on an `IO.Ref` shell, and the driver's owned-transfer helpers
`oc_drop_owner_cell`/`oc_worker_release_payload`/`oc_worker_release_cell`. No private cell state.

**Given.** One fresh scenario process; driver finalizer count reset to 0 before the unpublished loop. A single
`OwnerLaneCell OcPayload`; 128 loop iterations; counted payload tags `1000` (initial), `1100+i` (set in iteration
`i`), `1200+i` (swap in iteration `i`) for `i = 0..127`; control payloads `2000`, `2001`, `2002` in one
`IO.Ref OcPayload`; publication-case payloads `3000`, `3001`, `3002`; worker-value payloads `4000`, `4001`;
worker-shell payload `5000`.

**When.**
1. **Unpublished loop (256 writes: 128 sets and 128 swaps).** Create payload `1000` and the cell. For each `i`
   in `0..127`: (a) create payload `1100+i` (MT 0), `OwnerLaneCell.set cell` it; then `get` the stored value
   twice in succession (dropping each owned alias before the next) and observe tag `1100+i`, `lean_is_mt == 0`
   and alias rc `2` both times; (b) create payload `1200+i` (MT 0), `OwnerLaneCell.swap cell` it, observe the
   returned old value tag `1100+i`, rc `1`, MT `0`, drop it, then observe the stored value through two `get`
   aliases: tag `1200+i`, MT `0`, rc `2`. After the loop observe stored tag `1327`, MT `0`, get alias rc `2` and
   second get alias rc `2`; call `destroy`, observe the finalizer count, call `destroy` again, then drop the shell
   with `oc_drop_owner_cell` and observe the finalizer count unchanged.
2. **Same-run `IO.Ref` affirmative control.** Create `IO.mkRef` holding payload `2000`; call `oc_mark_shell_mt`
   on the ref shell and observe `oc_is_mt_obj` on that shell is `1`; `set` payload `2001`; `get` the stored value
   and observe its tag `2001` and `lean_is_mt == 1`; drop the get alias; `swap` payload `2002`; observe the
   returned old payload tag `2001`, MT `1`, drop it; `get` the new stored value tag `2002`, MT `1`, drop the
   alias. The ref and its final stored payload are left to release at scenario end; no finalizer assertion is
   made on this control.
3. **`markOnPublish` and published writes.** Create payload `3000` and a cell; observe stored MT `0` via `get`.
   Call `markOnPublish`; observe stored MT `1` via `get`; call `markOnPublish` again and observe stored MT stays
   `1` (idempotent). Capture the finalizer count as `publishBaseFinalized` after payload `3000` is alive. `set`
   payload `3001`; observe stored tag `3001`, MT `1` (`publishSetMt`), and finalizer count `publishSetFinalized`
   (old `3000` released once). `swap` payload `3002`; observe returned old tag `3001`, MT `1`, drop it; observe
   stored tag `3002`, MT `1`; capture `publishSwapFinalized`. Call `destroy` and capture
   `publishDestroyFinalized` (stored `3002` released once), call `destroy` again
   (`publishRepeatDestroyFinalized`), then drop the shell with `oc_drop_owner_cell` (`publishShellFinalized`).
4. **Published value released on a worker thread.** Create payload `4000` and a cell; `markOnPublish`; `swap`
   payload `4001` and observe the returned old payload `4000` has MT `1`; capture
   `workerValueBeforeFinalized`; pass owned `4000` to `oc_worker_release_payload`, which calls `lean_dec` on it
   on a fresh pthread worker and joins; capture `workerValueAfterFinalized` and the different-thread bit; clean
   up the cell's stored `4001` by destroying it (not asserted). No unpublished value is handed to a worker.
5. **Published cell shell released on a worker thread.** Create payload `5000` and a cell; `markOnPublish`;
   observe stored MT `1` via `get`; capture `workerCellBeforeFinalized`; pass the owned shell to
   `oc_worker_release_cell`, which decs the shell on a fresh pthread worker so the shell finalizer releases
   stored `5000` there, joins; capture `workerCellAfterFinalized` and the different-thread bit. No unpublished
   cell is dropped off its owner thread.

**Then.** Unpublished loop: `unpubOps = 256`, `unpubUnmarkedStored = 256`, `unpubRcInvariant = 1` (every
stored-get alias rc `2` and every returned old payload rc `1` after a set/swap), `unpubFinalized = 256`,
`unpubStoredTag = 1327`, `unpubStoredMt = 0`, `unpubGetAliasRc = 2`, `unpubSecondGetAliasRc = 2`,
`unpubDestroyFinalized = 257`, `unpubRepeatDestroyFinalized = 257`, `unpubShellFinalized = 257`.
`IO.Ref` control: `ioRefShellMt = 1`, `ioRefStoredTag = 2001`, `ioRefStoredMt = 1`,
`ioRefSwapOldTag = 2001`, `ioRefSwapOldMt = 1`, `ioRefSwapNewTag = 2002`, `ioRefSwapNewMt = 1`.
Publication: `publishBeforeMt = 0`, `publishAfterMt = 1`, `publishGetMt = 1`, `publishSecondMarkMt = 1`,
`publishSetTag = 3001`, `publishSetMt = 1`, `publishSwapOldTag = 3001`, `publishSwapOldMt = 1`,
`publishSwapNewMt = 1`, `publishSetFinalized = publishBaseFinalized + 1`,
`publishSwapFinalized = publishBaseFinalized + 2`,
`publishDestroyFinalized = publishBaseFinalized + 3`,
`publishRepeatDestroyFinalized = publishDestroyFinalized`,
`publishShellFinalized = publishDestroyFinalized`. Worker release: `workerValueMt = 1`,
`workerValueDifferentThread = 1`, `workerValueAfterFinalized = workerValueBeforeFinalized + 1`;
`workerCellStoredMt = 1`, `workerCellDifferentThread = 1`,
`workerCellAfterFinalized = workerCellBeforeFinalized + 1`.

**Why.** The unpublished cell must not call `lean_mark_mt` on stored values (MT stays 0 across a long set/swap
loop with exact ownership and finalization), while the same `lean_is_mt` detector shows the existing MT-marked
`IO.Ref` path marking a stored payload (affirmative control). `markOnPublish` must flip the stored value MT 0 to
1 idempotently and switch later writes to marking before store; `get` after publication must observe MT 1;
published values and the shell finalizer must release safely on another thread exactly once, while unpublished
cross-thread release is outside the documented contract and is not staged.

**Record line.**

```
record:pinnedOwnerCell|case=OC2|unpubOps=<n>|unpubUnmarkedStored=<n>|unpubRcInvariant=<0|1>|unpubFinalized=<n>|unpubStoredTag=<n>|unpubStoredMt=<0|1>|unpubGetAliasRc=<n>|unpubSecondGetAliasRc=<n>|unpubDestroyFinalized=<n>|unpubRepeatDestroyFinalized=<n>|unpubShellFinalized=<n>|ioRefShellMt=<0|1>|ioRefStoredTag=<n>|ioRefStoredMt=<0|1>|ioRefSwapOldTag=<n>|ioRefSwapOldMt=<0|1>|ioRefSwapNewTag=<n>|ioRefSwapNewMt=<0|1>|publishBeforeMt=<0|1>|publishAfterMt=<0|1>|publishGetMt=<0|1>|publishSecondMarkMt=<0|1>|publishSetTag=<n>|publishSetMt=<0|1>|publishSwapOldTag=<n>|publishSwapOldMt=<0|1>|publishSwapNewMt=<0|1>|publishBaseFinalized=<n>|publishSetFinalized=<n>|publishSwapFinalized=<n>|publishDestroyFinalized=<n>|publishRepeatDestroyFinalized=<n>|publishShellFinalized=<n>|workerValueMt=<0|1>|workerValueDifferentThread=<0|1>|workerValueBeforeFinalized=<n>|workerValueAfterFinalized=<n>|workerCellStoredMt=<0|1>|workerCellDifferentThread=<0|1>|workerCellBeforeFinalized=<n>|workerCellAfterFinalized=<n>|done=1
```

### OC3 — production, test and bench symbol boundary and existing pinned-cell preservation

**Actor.** The fixture shell invokes the build and symbol inspectors on the implementation bytes and emits the
preservation record. No Lean caller or network is involved.

**Boundary.** The built archives `.lake/build/lib/libpinned_cell.a` and
`.lake/build/lib/libpinned_cell_bench.a`, and temporary objects compiled from `c/pinned_cell.c` with no define,
with `-DPINNED_CELL_TEST` and with `-DPINNED_CELL_BENCH_ONLY`, inspected with `ar t` and `nm --defined-only`.

**Given.** Built production and bench archives; temporary production, test and bench objects compiled with
`${CC:-cc} -c -O2 -fPIC -pthread -I"$(lean --print-prefix)/include"` and the respective defines.

**When.** Inspect and count `T` symbols:

- production archive and object: exactly twelve existing `np_pinned_cell_*` names (`new`, `push_owner`,
  `try_push_foreign`, `push_after_close`, `take`, `depth`, `taken`, `ready`, `prefer`, `set_prefer`, `close`,
  `destroy`); exactly six `np_owner_lane_cell_*` names (`new`, `get`, `set`, `swap`, `mark_on_publish`,
  `destroy`); zero `np_pinned_test_`, zero `np_pinned_probe_` and zero `np_pinned_bench_cell_` symbols;
- `-DPINNED_CELL_TEST` object: exactly twelve existing `np_pinned_cell_*`, exactly eight `np_pinned_test_*`
  probes (`closed`, `destroyed`, `owner_len`, `foreign_len`, `backlog_len`, `owner_at`, `foreign_at`,
  `backlog_at`), exactly six `np_owner_lane_cell_*`; zero bench or probe symbols;
- bench archive and `-DPINNED_CELL_BENCH_ONLY` object: exactly thirteen `np_pinned_bench_cell_*`, exactly
  eighteen `np_pinned_probe_*`; zero `np_pinned_cell_*`, zero `np_owner_lane_cell_*` and zero `np_pinned_test_*`.

Also verify that the six `np_owner_lane_cell_*` names are exactly the set above (`ownerMissing = 0`,
`ownerExtra = 0`), and that every existing production, test and bench symbol in the lists above is present as a
defined `T` symbol in both archive and object where applicable.

**Then.** `prodArchivePinned = 12`, `prodArchiveOwner = 6`, `prodArchiveTest = 0`, `prodArchiveProbe = 0`,
`prodArchiveBench = 0`, `prodObjectPinned = 12`, `prodObjectOwner = 6`, `prodObjectTest = 0`,
`prodObjectProbe = 0`, `prodObjectBench = 0`, `testObjectPinned = 12`, `testObjectProbes = 8`,
`testObjectOwner = 6`, `testObjectBench = 0`, `testObjectProbe = 0`, `benchArchiveCell = 13`,
`benchArchiveProbes = 18`, `benchArchivePinned = 0`, `benchArchiveOwner = 0`, `benchArchiveTest = 0`,
`benchObjectCell = 13`, `benchObjectProbes = 18`, `benchObjectPinned = 0`, `benchObjectOwner = 0`,
`benchObjectTest = 0`, `ownerMissing = 0`, `ownerExtra = 0`. The new block is present in production and test
builds, absent from the bench build, and the existing symbol sets and counts are unchanged.

**Why.** The append-only owner-cell block under `#ifndef PINNED_CELL_BENCH_ONLY` must not alter the existing
twelve production exports, eight test probes, thirteen bench cell exports or eighteen bench probes, while the new
owner-cell API is available in production and test builds and excluded from the bench build.

**Record line.**

```
record:pinnedOwnerCell|case=OC3|prodArchivePinned=<n>|prodArchiveOwner=<n>|prodArchiveTest=<n>|prodArchiveProbe=<n>|prodArchiveBench=<n>|prodObjectPinned=<n>|prodObjectOwner=<n>|prodObjectTest=<n>|prodObjectProbe=<n>|prodObjectBench=<n>|testObjectPinned=<n>|testObjectProbes=<n>|testObjectOwner=<n>|testObjectBench=<n>|testObjectProbe=<n>|benchArchiveCell=<n>|benchArchiveProbes=<n>|benchArchivePinned=<n>|benchArchiveOwner=<n>|benchArchiveTest=<n>|benchObjectCell=<n>|benchObjectProbes=<n>|benchObjectPinned=<n>|benchObjectOwner=<n>|benchObjectTest=<n>|ownerMissing=<n>|ownerExtra=<n>|done=1
```

## Limits

1. **Owner-thread-only contract; no runtime guard.** Every `OwnerLaneCell` operation is the owner thread's.
   There is no public foreign-thread guard, refusal voice, lock or atomic field; the scenarios do not call
   unpublished operations from another thread and do not stage an unsupported off-owner refusal. A published
   cell's shell finalizer and published values may be released on another thread; unpublished cells and values
   are dropped, destroyed and released on the owner thread. Unpublished cross-thread release is outside the
   contract and is not staged.
2. **Operations after destroy.** Only repeated `destroy` (idempotent) is asserted. `get`, `set`, `swap` and
   `markOnPublish` after `destroy` are outside the contract; their return values and effects are not asserted.
3. **No weak-memory, linearizability or general concurrent-safety claim.** Publication is an explicit
   `lean_mark_mt` plus an ordinary field write; there is no release/acquire ordering promise, no proof of
   concurrent safety, progress or fairness, and no race schedule is staged. The worker checks transfer of an
   already-published value or shell and join determinism only; they do not prove memory ordering.
4. **No allocation-failure path.** `new`'s native allocation failure is not staged; a failed allocation is
   outside these scenarios.
5. **`IO.Ref` control is an affirmative detector control, not a proof.** The control marks a ref shell MT via the
   temporary driver's `lean_mark_mt` helper and observes a fresh stored counted payload MT 1, matching Lean
   runtime `lean_st_ref_swap`/`put` behavior; it does not establish `IO.Ref` or `Std.Mutex` semantics generally.
6. **No documentation or measurement assertions.** Scenarios read no documentation, pin or formal-impact files
   and assert no timing, ratio or other performance threshold; the finalizer and MT readings are exact counts
   and bits.
7. **Temporary driver scope.** The counted payload class, probes, shell-marking helper and pthread worker exist
   only in `tests/pinned-owner-cell/OC-driver.c` compiled into temporary scratch; no test symbol is added to
   production archives and no private cell state is inspected.
8. **`[Nonempty α]` note.** `OwnerLaneCell.get`/`swap` take `[Nonempty α]` at Lean elaboration; `Nat` and the
   temporary `OcPayload` supply proof-erased `Nonempty` instances. The C export signatures take only the
   borrowed cell (and owned new value for `swap`), with no runtime proof argument.

## OC4 — reader-facing documentation detector

**Scope and command.** The separate read-only documentation selector reads
`docs/interface.md`, `docs/async-guide.md`, `docs/design/12-machine-spec.md`, `docs/design/04-pinning.md`,
`docs/PERFORMANCE.md`, `AGENTS.md`, `docs/proof-strategy.md`, `docs/design/18-pinned-cell-refinement.md` and
`docs/releases/0.22.0.md` as ordinary text. It runs with:

```bash
bash tests/pinned-owner-cell-contract.sh OC4
```

The selector is pure text: no `nix`, no `lake`, no compiler, no `.lake` tree or built artifact, no Lean import,
no network, no live clock, no peer and no C driver. A missing required documentation file is a setup error
(exit 2), never an assertion failure. This selector is additive: the runtime scenarios OC1–OC3 and `base` read
no documentation, and the limit that they assert no documentation or measurement claims describes those runtime
scenarios; OC4 is the separate reader-facing documentation detector.

**Claims pinned.** Exact literal matches on the listed pages pin the `OwnerLaneCell` claims: the owner-lane
mutable cell is not a general concurrent cell; it is an opaque owner-thread-only mutable slot declared in
`LeanIn/Runtime/OwnerLaneCell.lean`; its synchronous operations are `new`, `get [Nonempty α]`, `set`,
`swap [Nonempty α]`, `markOnPublish` and `destroy`; it is excluded from the awaitability enumeration and adds no
awaitability table row; every operation is the owner thread's with no runtime foreign-thread guard, refusal
voice, lock or atomic field; an unpublished cell and its stored value must be dropped or destroyed on the owner
thread; unpublished `set` and `swap` store the new owned value without calling `lean_mark_mt`; `markOnPublish`
calls `lean_mark_mt` on the stored value and switches to published mode, where every later `set`/`swap` marks
its new value before storing, and it is idempotent; after publication stored and later values may be released on
another thread, including by the shell finalizer; `destroy` is an idempotent tombstone that detaches and
releases the stored value once and post-destroy operations other than repeated `destroy` and the finalizer are
outside the contract; the cell makes no general weak-memory proof (publication is marking plus an ordinary field
write with no release/acquire ordering), no linearizability, progress or general concurrent-safety claim, and
does not support releasing an unpublished value or dropping or destroying an unpublished cell off its owner
thread; existing `PinnedCell` queue operations, marking and teardown are unchanged. The same claims are pinned
across `docs/interface.md`, `docs/async-guide.md`, `docs/design/12-machine-spec.md` and `docs/design/04-pinning.md`.
The selector also pins the `## P292:` record in `docs/PERFORMANCE.md`: heading presence, top-level
`## P280:` / `## P292:` / `## A255:` order, `## A255:` preceding the exact top-level
`## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)`
heading, the exact top-level `## 22. Wake handshake, event-ready loop iteration and write-request allocation
(measured on 02b4c9c against 0ced2e6)` heading as the last top-level heading, measured commit and date,
paired/ordered/alternating/reversed measurement shape, slopes, the four keep/reject
decisions, per-section shared-host load limits, the `### P292.6 Common limits` subsection including owner-lane cell limits, and
every no-threshold statement. It pins both AGENTS entries for the two owner-lane fixtures, the retained
PCC/PPL/PinnedCell documentation anchors in `docs/interface.md`, `docs/design/04-pinning.md`,
`docs/proof-strategy.md`, `docs/design/18-pinned-cell-refinement.md`, `docs/releases/0.22.0.md` and `AGENTS.md`,
and the absence of any ``| `LeanIn.Runtime.OwnerLaneCell`` awaitability table row in `docs/interface.md` (the
affirmative controls on the same detector prove existing ``| `LeanIn.Runtime.PinnedConn...`` rows are found).
Affirmative pre-existing documentation anchors are recorded first and asserted before every required literal;
structural order and absence fields are asserted last.

**Record line, loader and exit status.** The selector emits exactly one stdout line:

```text
record:pinnedOwnerCell|case=OC4|<key>=<0|1>|...|done=1
```

No other stdout line is produced. The detector writes the record to a scratch file and passes it through a
strict loader before assertions. The loader requires exactly one stdout line, no empty member (`||`, leading or
trailing `|`), exact member count, first member `record:pinnedOwnerCell`, second member `case=OC4`, the exact
key list in exact order with no missing, repeated, extra or out-of-order key, every field value exactly `0` or
`1`, and final member `done=1`. Before running the detector, the selector runs the loader self-test in
subshells over synthetic records and files: the all-1 valid record must exit 0, and the missing record file,
empty record file, repeated record, extra output line, wrong prefix, wrong case id, missing key, repeated key,
extra key, out-of-order key, empty member, non-bit values (`2`, `yes`, empty), `done=0` and missing `done` each
exit 2; a self-test failure is a setup error (exit 2). Exit 0 means every selected field holds and stdout is the
one validated record line; exit 1 means the scenario's own `Then` relation fails, with stderr beginning
`pinned-owner-cell-contract: OC4 assertion failed:` naming the failed field and claim and no record line on
stdout; exit 2 is a setup error (usage or extra argument, missing documented file, loader self-test failure,
missing/repeated/extra/malformed record or field) with a stderr diagnostic and no record line on stdout.

**Reachability / Base observation.** `red` at `260dfda1988fcfa342b0ff178bab494389675663`. The documentation
files exist at that revision, so the pure-text boundary is reached and the selector's own required-literal
assertion fails there. In an isolated throwaway archive outside the repository (`BASE=$(mktemp -d);
git -C <worktree> archive 260dfda1988fcfa342b0ff178bab494389675663 | tar -x -C "$BASE"`), with the updated
`tests/pinned-owner-cell-contract.sh` and `tests/pinned-owner-cell-contract.md` copied into `$BASE/tests/`, the
command `(cd "$BASE" && bash tests/pinned-owner-cell-contract.sh OC4)` exited `1`, printed no stdout, and wrote:

```text
pinned-owner-cell-contract: OC4 assertion failed: ifaceOwnerCellHeading=0: documentation claim does not hold
  claim: **The owner-lane mutable cell is not a general concurrent cell.**
  file: docs/interface.md
  mode: fq
```

The pre-existing `ctl*` control anchors were evaluated and passed before that required `OwnerLaneCell` field
failed; no build command was run. The same selector exits `0` on the implemented tree with the single validated
record line all fields `1`.

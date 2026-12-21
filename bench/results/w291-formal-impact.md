# W291 formal-impact disposition

This revision changes two production paths: `c/netuv.c` (sha256
`cfb8dc2b600eb9d251acde78723909c5b7a895cf00f53c27f5bdb2753fae2535`) and
`LeanIn/Runtime/Io.lean` (sha256
`1926b84855ecf2e8743dad18222dc2abb1f48eb65ec9c9a91b32e7b486ffd807`).

`c/netuv.c` moves submission and explicit wakes onto a private parked/pending handshake under
`sub_lock`: a non-parked loop records a pending bit and an owner-thread submission sends no
`uv_async_send`, a parked loop receives the targeted async wake under the same lock, and the
async handle's readiness and close are serialized with that lock. `np_uv_ctx_run_once_timeout`
takes the event-ready path with the wheel timer armed and stopped around a nonblocking
iteration when events were recorded by the queued-apply pass, and the existing stopped/destroyed,
close/destroy retry and default-context stop/restart behavior is preserved. The nonzero
`SUB_WRITEV` apply path tries `uv_try_write` before allocating or obtaining a `write_req_t`,
with an embedded/pre-reserved request for partial or queued paths and unchanged ordering,
byte counts, status codes and buffer ownership; borrowed vectored writes remain rejected as a
keep-copy decision. One internal `sub_wake_locked` helper is the sole `uv_async_send` call site;
no public API or raw `BaseIO Unit` wake ABI changed.

`LeanIn/Runtime/Io.lean` skips the wheel wake on owner-loop `Conn.deliverOn` deliveries while
keeping the foreign/off-owner parked wake, and `wakeCarrierLoops` snapshots loop handles under
the registry lock and releases the lock before per-loop native wakes. Route admission,
refusal, delivery and registry release semantics are unchanged.

Both paths are mapped in `tests/formal-impact-contract.md` on five surfaces
(`raw-registry-withdraw`, `wake-waiter`, `owner-stop-close-drain`, `ownership` and `loop-ffi`),
so the disposition table carries one row per mapped `(path, surface)` pair. No C export, Lean
extern, native primitive, model declaration, proof file or public API changed;
`tests/formal-impact-contract.md` is structurally unchanged and gets no new map, registry or
table rows. `FI1` and `FI2` remain 241 C primitives, 233 Lean externs, 241 registry rows with
`exactEquality=1`.

## Disposition table

| Changed path | Surface | Disposition | Evidence |
| --- | --- | --- | --- |
| `c/netuv.c` | `raw-registry-withdraw` | `semantics preserved + matching controls` | `scenario:tests/native-registration-contract.md#nr2--distinct-raw-keys-remain-distinct` |
| `c/netuv.c` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal` |
| `c/netuv.c` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `c/netuv.c` | `ownership` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals` |
| `c/netuv.c` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/caller-loop-serve-contract.md#cl4--an-accepted-foreign-pinned-push-runs-the-installed-carrier-wake` |
| `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` | `semantics preserved + matching controls` | `scenario:tests/native-registration-contract.md#nr2--distinct-raw-keys-remain-distinct` |
| `LeanIn/Runtime/Io.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal` |
| `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `LeanIn/Runtime/Io.lean` | `ownership` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals` |
| `LeanIn/Runtime/Io.lean` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/caller-loop-serve-contract.md#cl4--an-accepted-foreign-pinned-push-runs-the-installed-carrier-wake` |

## Matching controls

The mapped surfaces are supported by the existing behavior-contract anchors above and by the
focused wake-handshake controls: `WH1`–`WH3` in `tests/wake-handshake-contract.sh` (queued-apply
event-ready return with wheel-timer arming/stopping, owner/foreign parked-only wake on nonzero
and default contexts, and lifecycle wake across submit/wheel/stop/close/rehome/free with no
send after async close); `WH4`–`WH5` in `tests/wake-handshake-lean-contract.sh` (owner-loop
`Conn.deliverOn` wheel-wake elision with foreign parked wake, and the `wakeCarrierLoops`
lock-release source/stress focused check); and `WH6`–`WH7` in
`tests/wake-handshake-write-contract.sh` (full `uv_try_write` write-request allocation
avoidance with partial/error/plain-write/ordering controls, and the borrowed-write keep-copy
decision).

The lifecycle and raw-registry surfaces are further pinned by the updated `NR12`/`NR14c` parked
controls in `tests/native-registration-contract.sh` (including the `uv_run` parked gate,
pass-through `uv_async_send` and post-unlock `uv_mutex_unlock` hold), `SCOPE` in
`tests/lock-executor-hotpath-contract.sh`, `EL6`–`EL8` in `tests/event-loop-seam-contract.sh`,
`DC1` in `tests/dogfood-census-contract.sh`, the raw `BaseIO Unit` check in
`tests/timer-wheel-wake.sh`, and `FI1`/`FI2`/`dispose` in
`tests/formal-impact-contract.sh`. The remaining changed paths are test, contract, measurement
and repository-instruction surfaces and carry no disposition row.

# P280 formal-impact disposition

This revision changes one production Lean path: `LeanIn/Sched/Executor.lean`
(sha256 `5e1ffca5b03088e672adf0a8bafa56ff8b94622e849858a999acd2d28fde253f`). It
partitions the shared inject cell's private representation into a compact hot state
(`InjectHot`: `items`, `parked`, `stopping`, `served`, `wakes`) and a cold
control/diagnostic state (`InjectCold`: `total`, `finished`, `pinnedBroadcasts`,
`stopHooks`, `stopHookNext`, `pollItems`, `pollSessions`, `pollNext`, `pollClosed`)
held as two `IO.Ref`s behind one existing `Std.BaseMutex` in a new private `InjectCell`,
with private helpers mirroring `Std.Mutex.atomically` / `atomicallyOnce` (lock and
`try/finally` unlock; `Condvar.waitUntil` and action). Every existing single critical
section is preserved: push/pop/wake/park transactions touch only the compact hot ref
(or the cold ref where their state belongs), while transactions spanning hot and cold
fields take the same one lock and load/store both refs under it. The public
`InjectState` structure stays declared unchanged for public API compatibility, and
every public declaration and signature in `LeanIn/Sched/Executor.lean` is unchanged;
only private types, fields and bodies change. No C export, Lean extern, native
primitive, model declaration, proof file or public API changed. Mirror stores
(`injectPendingMirror`, `stoppingMirror`, `finishedMirror`, `pollPendingMirror`),
`notifyOne`/`notifyAll`, pinned-cell calls and the installed `carrierWake` call keep
their existing positions relative to the state mutation and lock release.

`LeanIn/Sched/Executor.lean` is mapped in `tests/formal-impact-contract.md` on three
surfaces (`wake-waiter`, `owner-stop-close-drain` and `handoff`), so the disposition
table carries one row per mapped `(path, surface)` pair.

## Disposition table

| Changed path | Surface | Disposition | Evidence |
| --- | --- | --- | --- |
| `LeanIn/Sched/Executor.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal` |
| `LeanIn/Sched/Executor.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `LeanIn/Sched/Executor.lean` | `handoff` | `semantics preserved + matching controls` | `scenario:tests/mpsc-control-contract.md#mc1--independent-capacities-bounded-control-prefix-before-data-fifo-and-flood-resistance` |

The mapped surfaces are supported by the existing focused contract controls:
`LH1`–`LH6` in `tests/lock-executor-hotpath-contract.sh` (including the multi-worker
shared-inject dispatch/wake/owner-lane/stop/cancel/channel-close/no-loss/no-residue
controls `LH6`), `SD9`/`SD18` in `tests/stop-drain-contract.sh`, `PWC3`/`PWC4` in
`tests/public-wake-contract.sh`, `LI1`/`LI2` in `tests/lane-integration-contract.sh`,
`CMS1`/`CMS2` in `tests/caller-multicarrier-serve-contract.sh`, `SC17`/`SC18`/`SC22`
in `tests/executor-contract.sh`, `TO1` in `tests/teardown-order-contract.sh`,
`CS1`–`CS3` in `tests/carrier-snapshot-contract.sh`, `FI1`/`FI2`/`dispose` in
`tests/formal-impact-contract.sh`, `DC1`–`DC5` in
`tests/dogfood-census-contract.sh`, `EA1` in `tests/echo-allocation-contract.sh` and
`MD7` in `tests/machine-direct-connection-contract.sh`. The final clean-tree
verification receipt `bench/results/p280-clean-verify.txt` records the clean-tree
verification on the final reviewed bytes (48 serial selector/verification steps, all
exit 0), separate from the measurement capture.

The remaining changed paths are unmapped test, contract, documentation and
measurement surfaces and carry no disposition row: `LeanIn/Test/Control.lean`
(test-only `LH6` controls), `LeanIn/Exe/Controls.lean` (documentation-only `LH1`–`LH6`
comment), `tests/lock-executor-hotpath-contract.md` and
`tests/lock-executor-hotpath-contract.sh` (contract/evidence records),
`tests/dogfood-census-contract.md` and `tests/dogfood-census-contract.sh` (measured
census re-pin), `docs/PERFORMANCE.md` (this measure record), and the P280 measurement
files under `bench/results/` (callgrind, perf profiles, CPU probe, paired echo,
campaign sidecar, this disposition file and the final clean-tree verification
receipt). `LeanIn/Runtime/Basic.lean` and `LeanIn/Runtime/Io.lean` are byte-identical
to base in this change (`3c97eaf5…` and `805baafa…`), and no `c/` file or model/proof
file changed.

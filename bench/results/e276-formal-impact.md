# E276 formal-impact disposition

This revision changes two production Lean paths: `LeanIn/Runtime/Io.lean` (the
`CarrierLoop.drainAcceptRegs` immediate-resolution return and the `CarrierLoop.driveOnce` pre-poll
guard that yields to the carrier loop for a `takeFor` recheck before any native poll setup) and
`LeanIn/Runtime/Basic.lean` (shared-push on-lane wake elision with the teardown-depth guard).
`LeanIn/Runtime/Io.lean` is mapped in `tests/formal-impact-contract.md` on five surfaces, so the
disposition table carries one row per mapped `(path, surface)` pair. `LeanIn/Runtime/Basic.lean`
and the non-production changed paths have no mapped surface and carry no table rows.

## Disposition table

| Changed path | Surface | Disposition | Evidence |
| --- | --- | --- | --- |
| `LeanIn/Runtime/Io.lean` | `raw-registry-withdraw` | `semantics preserved + matching controls` | `scenario:tests/native-registration-contract.md#nr2--distinct-raw-keys-remain-distinct` |
| `LeanIn/Runtime/Io.lean` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal` |
| `LeanIn/Runtime/Io.lean` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |
| `LeanIn/Runtime/Io.lean` | `ownership` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals` |
| `LeanIn/Runtime/Io.lean` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/awaitable-contract.md#aa1--a-foreign-threads-serve-completes-a-parked-awaited-receive-on-the-carrier-thread` |

`LeanIn/Runtime/Io.lean` (sha256
`288711b623858339d95bf095e70fc42f67216f1f16281c3bafe6e96a800330e2`) adds no C export, Lean
extern, primitive or model declaration. `drainAcceptRegs` still claims the foreign accept
registrations on the owning carrier and settles immediate `.error`/`.ok (some id)` outcomes
exactly as before; it now reports whether any immediate outcome resolved. `driveOnce` returns
before native poll setup when that report is true, so the carrier loop's `takeFor` drains the
shared continuation the resolution pushed. The direct-route dispatch and completion bodies remain
byte-identical to base; the protected token linesets in `tests/lock-executor-hotpath-contract.sh`
`SCOPE` hold on the final bytes.

`LeanIn/Runtime/Basic.lean` (sha256
`3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede`) is unmapped in
`tests/formal-impact-contract.md`; no C export, Lean extern, primitive or model declaration
changed. Its `Runtime.sharedPush` wake-path change skips `wakeOwnerLoops` only for a delivery
from a thread bound to a lane of the same executor while no carrier teardown is in progress.
`launchCarrier` wraps the `LaneProvenance.withLane` binding around `lp.shutdownAndFree` with a
private teardown-depth counter (incremented before the binding and decremented in `finally`), so
teardown callbacks on the lane-bound thread still force `wakeOwnerLoops`; an on-lane push during
the driving loop may elide it because the loop continues taking and checks the shared list before
it can park or enter its native poll. A non-lane push, a teardown-depth-nonzero push, or a
missing depth cell always wakes. The behavior is preserved with matching controls `LH5`/`LH2` in
`tests/lock-executor-hotpath-contract.sh`, `PWC4`/`PWC3` in `tests/public-wake-contract.sh`, the
caller-loop contract, `LI1`/`LI2` in `tests/lane-integration-contract.sh`, `CMS1`/`CMS2` in
`tests/caller-multicarrier-serve-contract.sh`, `SC17`/`SC18`/`SC22` in
`tests/executor-contract.sh`, `SD42` in `tests/stop-drain-contract.sh`, and `TO1` in
`tests/teardown-order-contract.sh`.

`LeanIn/Sched/Executor.lean` is byte-identical to base
(`40bf39c734556a69b8e33f702cb6de475398bb316631b1fa2ea0c88e73bf0968`) and carries no row. The
remaining changed paths are non-production surfaces and have no mapped surface:
`LeanIn/Exe/Controls.lean` (sha256
`b34cf6caef6db5c2b4a949cfb0d372368b5fdbc524612a3fbcbea7cce22af547`) changes only its
documentation comment (`LH1`–`LH4` to `LH1`–`LH5`), with no behavior change;
`LeanIn/Test/Control.lean` (sha256
`f79fe8c2bd6cdf696932c41d91cc2f5476f3620bb5b75c34f7a8a61f7d5964fb`) is test-only (`LH5`
controls); and the lock-executor-hotpath contract files (`tests/lock-executor-hotpath-contract.md`
sha256 `b71bb98a277c959865af829b8bda4b0f1ed225e7a06c0c9a3ca91ccea37f8d01`,
`tests/lock-executor-hotpath-contract.sh` sha256
`336286c05b692fd580476594d840efb68aea4685e738bc112c5471f2b9614269`) plus the fourteen E276
measurement and verification result files (including `bench/results/e276-clean-verify.txt`) are
test, contract, and measurement surfaces.

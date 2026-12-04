# Name-resolution cancellation — behaviour checks

`Runtime.Io.resolveCheckedOnRegistered` publishes a lookup's registration and native submission before the
operation parks. A cancellation that arrives at that point must leave neither a parked registration nor a queued
lookup that the driver can still start. The check here drives that at the public `controls` executable and reads
the executable's own records, so nothing below asserts an internal call, a delay or an elapsed time.

```sh
nix develop -c bash tests/resolve-cancel-contract.sh RC1
```

The fixture is `tests/resolve-cancel-contract.sh`. Its `When` is one invocation of
`lake exe controls --runtime-resolve-cancel`, a harness-only mode that runs two fresh single-carrier cases and
prints one `resolveCancel|control|` record and one `resolveCancel|canceled|` record, the latter carrying the
cancellation's own outer-handle resolution reading. Both lookups use the fixed
numeric literal `127.0.0.1`, which the resolver parses locally: the mode reaches no socket, no hostname lookup
and no external network service. It reads no live clock and performs no timed wait.

A failure before the check's own assertion — the executable did not run, the library did not build, the records
are absent, repeated or malformed, a required reading is missing, or the affirmative control did not hold — is
reported as a setup error with exit 2, separately from the check's own assertion, which exits 1. The affirmative
control is the same started detector's reading of a lookup that runs; if it does not hold, the cancelled reading
says nothing about a lookup that did not run. After complete, well-shaped records are parsed and the affirmative
control is valid, a nonzero executable status is a check failure rather than context. Timeout, missing, repeated
or malformed records/readings, and an invalid affirmative control remain setup errors with exit 2 even when the
status is nonzero, separately from the check's own assertion.

## RC1 — a cancellation withdraws a queued resolution before it starts

**Actor.** An executable client of the runtime name resolver: the `controls` executable, running one fresh
single-carrier executor per case.

**Boundary.** One invocation of `nix develop -c bash tests/resolve-cancel-contract.sh RC1`, which runs
`lake exe controls --runtime-resolve-cancel` and reads its two records. The lookup, the registration
acknowledgement, the cancellation and the explicit loop pass are the production operations; the counts are the
shim's and the runtime's own readings.

**Given.** The invocation creates two fresh single-carrier runtime cases. The first is the affirmative control:
it submits `127.0.0.1`, records the parked-registration reading and the started reading at the registration
acknowledgement, lets the driver apply the submission, and completes. The second submits the same numeric
lookup, waits for the same registration acknowledgement — the point after the native submission is queued and
before the operation parks — cancels the owning computation while the submission is still queued, records the
parked count at the cancelling computation's outer-handle resolution point, runs one explicit nonblocking loop
pass, and only then reads the parked, native, started and late counts. The outer-handle reading is taken
immediately before the cancelled handle is settled, after whatever withdrawal the cancellation performs: a
cancellation that resolves the handle without first withdrawing the registration is visible there as a parked
registration, even if the subsequent loop pass later clears the table.

**When.** The executable client invokes `--runtime-resolve-cancel` once; the fixture parses exactly one
`control` record and one `canceled` record, each shape-checked and read field by field.

**Then.** Every value is bound to its own record, never to tokens concatenated across records.

- `control`: `parkedAtRegister=1`, `startedAtRegisterDelta=0`, `startedDelta=1`. This is the affirmative
  control for the started detector: the same `startedDelta` reading sees a lookup that ran.
- `canceled`: `parkedAtRegister=1`, `parkedAtOuterResolve=0`, `startedAtRegisterDelta=0`, `parkedAfterPass=0`,
  `startedDelta=0`, `withdrawn=1`, `queuedRemoved=1`. The same started detector that read `1` in the
  affirmative record reads `0` here, and the registration the first reading saw present is gone at the
  outer-handle resolution point and after the explicit pass. `parkedAtOuterResolve` is the parked count sampled
  in the cancellation immediately before the outer handle is resolved, so it distinguishes withdrawing the
  registration first from resolving the handle and only withdrawing afterwards: the former reads `0`, the
  latter reads `1` even if the later pass removes the entry.
- `nativeAfter`, `nativeAfterPass` and `lateDelta` are required numeric readings. The affirmative control gates
  `nativeAfter=0`; after the canceled lookup's explicit pass, the canceled case gates `nativeAfterPass=0` and
  `lateDelta=0`. These are post-completion/withdrawal readings, not assertions immediately after submission; the
  control does not claim a positive active-native midpoint.

**Why.** A cancelled lookup must leave neither a parked resolver nor a queued native submission that starts
after the cancellation. A registration that outlives its computation, or a queue entry the driver applies after
the cancellation, spends a carrier, reaches the resolver, and can complete into a step that has already stopped.

### Limit: the executing lookup is not asserted

Once the loop has applied the submission, the lookup has been handed to libuv's threadpool and can complete
inside the same loop iteration. `nativeAfterPass=1` is therefore not deterministic without a clock or a network
callback hold, neither of which this check uses. This contract documents that limit rather than testing it: it
makes no active-native `1` claim. The queued case above is the deterministic supported case, and its
`startedDelta` is what separates "the queued cancellation prevented the lookup from starting" from "it started
and completed before the reading".

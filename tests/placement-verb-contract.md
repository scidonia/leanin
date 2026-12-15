# The public `Pinned.placeOn` placement verb contract

A served pinned handler calls the public placement verb `Pinned.placeOn` to run a body on a chosen worker's pinned lane of the handler's own executor and resume the calling step on the connection's owner with the body's outcome. This page pins that behaviour at the public boundary: the strict default runs the body's first step on the named lane and resumes the caller on its owner with the body's own value crossing unchanged, with the placed body's later steps following the firing worker's route; a strict placement refused after the executor stops arrives as a thrown typed error with the body never run and the handler continuing on its owner; a strict placement whose body fails arrives as the returned `Except IO.Error` value with the body run; the explicit `.rerouteShared` policy delivers the body once through the shared route after a refused lane placement and settles the caller exactly once on its owner with one of the stated settlements; and a close that wins over a pending placement settles the caller exactly once with the typed closed error arriving as the returned `Except IO.Error` value.

The actor in every scenario is a served pinned handler on a two-worker executor (the verb's caller, running on the connection owner carrier, worker 0), plus the off-carrier caller that gates it. The boundary is the public verb `Runtime.Pinned.placeOn` with its public policy type `Runtime.Pinned.PlacementPolicy` (`.strict` and `.rerouteShared`), observed through the public `Runtime.serveGroupCarriers` route with a `PinnedConn → Pinned Unit` handler and one same-host raw loopback client. The scenarios use only public operations: `Runtime.serveGroupCarriers`, `Runtime.PinnedConn.awaitLeaf` (through the caller-side IO-on-owner helper) for the handler's own IO observations, `Pinned.handle`, `Sched.Executor.stop`, `Sched.Executor.metrics`, `Task.MonadAsync.spawn`, `Task.MonadAwait.await`, `Task.Join` and the verb itself. No scenario enters private queue state or a route table, changes production behavior to make a record appear, or reaches HTTP, TLS, H1, another protocol layer, a remote service or a live clock.

## The fixture

`tests/placement-verb-contract.sh` compiles one temporary Lean caller against the tree under test. It builds the `controls` executable once, copies its link response file after removing the executable's own root object, appends the runtime, task and executor objects a caller may need, compiles the caller with `lake env lean --stdin -c`, and links it with the response file, which carries the socket shim. The caller creates a two-worker metered executor, starts the public group route for two acceptors on an ephemeral loopback port, and prints one `pv|actors|worker0Tid=...|worker1Tid=...|callerTid=...` record: the carrier thread ids are the executor's worker-ordered metered carrier records, and the caller's thread is read off the carrier. A worker index is never derived from a thread id; carrier identities are compared by equality with those recorded thread ids.

The peer is a same-host raw loopback client process in a Python script. It only connects so the serving route admits the handler, writes nothing, and reads to the server's close; its own `client|...` row is recorded and no byte assertion involves it. Synchronization is caller-owned one-shot mutex/condition-variable gates and the route's own completion, never elapsed time. The stop trigger is the public `Sched.Executor.stop`, called from the off-carrier caller thread while the handler holds mid-step at a gate; the stop closes every pinned cell's admission before publishing `stopping` and does not disturb a carrier that is executing a step.

Every handler-side observation of its own IO is performed through the public owner-only helper (`Runtime.PinnedConn.awaitLeaf`) and wrapped in `Runtime.Pinned.handle`: if the handler's step is refused because it resumed off its connection owner, the observation yields the record's sentinel (`none` or `0`) and the handler returns normally. The scenario's caller gates also accept the route's completion, so a wrong-carrier continuation wakes the fixture, keeps the record intact, and fails at the scenario's own Then as exit 1 rather than aborting the route as a setup error.

## Records

`pv|ready=127.0.0.1:<port>` publishes the ephemeral loopback port. Each scenario prints one `pv|actors|...` record, one scenario row, and the route's own `pv|group=...` completion. Numeric fields are decimal, and thread-id fields are the carrier's or caller's recorded thread id, or `none` when the step they name did not run.

```
pv|actors|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>
pv1|bodyTid=<tid|none>|childTid=<tid|none>|bodyLaterTid=<tid|none>|resumeTid=<tid|none>|bodyValue=<text|none>|value=<text|none>|bodyRuns=<n>|resumeRuns=<n>|error=<none|thrown:...|exceptValue:...>|errorMessage=<text>
pv2|phase1BodyTid=<tid|none>|phase1BodyValue=<text|none>|phase1Value=<text|none>|phase1Channel=<value|thrown|exceptValue|none>|phase1Kind=<userError|other|none>|phase1Message=<text>|phase1BodyRuns=<n>|phase2BodyTid=<tid|none>|phase2Value=<text|none>|phase2Channel=<value|thrown|exceptValue|none>|phase2Kind=<userError|other|none>|phase2Message=<text>|phase2BodyRuns=<n>|phase3Channel=<value|thrown|exceptValue|none>|phase3Kind=<userError|other|none>|phase3Message=<text>|phase3BodyRuns=<n>|postRefusalTid=<tid|none>
pv3|bodyRuns=<n>|resumeRuns=<n>|resumeTid=<tid|none>|bodyTid=<tid|none>|bodyValue=<text|none>|outcome=<value:...|error:...|thrown:...|none>|outcomeMessage=<text>
pv4|bodyTid=<tid|none>|bodyRuns=<n>|resumeRuns=<n>|resumeTid=<tid|none>|channel=<value|thrown|exceptValue|none>|kind=<userError|other|none>|message=<text>
pv|group=<ok|error>[|errorKind=<userError|other>|errorText=<payload>]
client|mode=hold|sentHex=|sentLen=0|replyHex=<hex>|replyLen=<n>|eof=<0|1>
```

`bodyTid`, `childTid`, `bodyLaterTid`, `phase1BodyTid`, `phase2BodyTid` and `pv4`'s `bodyTid` are the thread ids the body's own steps recorded (`childTid` by the body's spawned child, `bodyLaterTid` by its post-await continuation); `resumeTid` and `postRefusalTid` are the thread ids the handler's continuation recorded through the public owner-only IO helper; `bodyValue`/`phase1BodyValue` and `pv3`'s `bodyValue` are the values the body itself recorded, and `value`/`phase1Value` are the values the handler received from the verb. Error message fields are diagnostics recorded for readability and never asserted. `phase1Channel`/`phase2Channel`/`phase3Channel` and `pv4`'s `channel` name the arrival shape at the call site: `value` for a returned body value, `exceptValue` for a returned `Except IO.Error` body failure or closed settlement, and `thrown` for an error thrown through the pinned error channel. `pv3`'s `outcome` names the arriving settlement: `value:<v>` for the body's value, `error:<kind>` for a returned `Except IO.Error` failure or closed settlement, and `thrown:<kind>` for a thrown pinned error.

### PV1

**Strict placement runs the body's steps on the named lane's route and resumes the caller on its owner with the body's outcome.**

**Actor.** A served pinned handler (the verb's caller) running on the connection owner carrier (worker 0) of a two-worker executor, plus the off-carrier caller that observes the route.

**Boundary.** The public verb `Pinned.placeOn` with its default strict policy, called from the handler to place a multi-step body on worker 1's pinned lane.

**Given.** A two-worker executor serves the public group route; the accepted connection is owned by worker 0. The body is a `Task.EAsync` whose first step records its own thread id and increments a test-owned body-run counter, spawns a child through the public `Task.MonadAsync.spawn`, and awaits it; the child records its own thread id and completes; the body's post-await continuation records its own thread id and returns a value it also records.

**When.** The handler calls `Runtime.Pinned.placeOn 1 (body := body)` with the policy omitted (the default `.strict`), then observes its own continuation thread through the owner-only IO helper and records the thread and the value it received.

**Then.** Exactly one `pv1` record exists with `error = none`: the body's first step ran exactly once on the worker-1 carrier thread (`bodyTid` equals the actors record's `worker1Tid`; `bodyRuns = 1`); the spawned child ran on worker 1's carrier (`childTid` equals `worker1Tid`) — the placed body's own re-enqueues follow the firing worker's route, not the caller's captured route; the body's post-await continuation ran on worker 1's carrier (`bodyLaterTid` equals `worker1Tid`, the child having resolved the await on worker 1); the handler's continuation ran exactly once on the connection owner thread (`resumeTid` equals the actors record's `worker0Tid`; `resumeRuns = 1`); and the value the handler received equals the value the body itself recorded (`value = bodyValue`), not a token chosen by the handler. The handler's owner-only IO observations are wrapped in `Pinned.handle`: a wrong-carrier resumption yields the sentinel `resumeTid = none` (and `resumeRuns = 0`) with the record intact, so the Then fails as exit 1 and never as a setup error.

**Why.** A placement verb must put the body's first step on the named worker's lane, let the body's later steps follow the firing worker's route, and bring its outcome back to the connection's owner without losing or rewriting it; a continuation left on the worker that resolved the body would move the handler off the carrier that owns its connection.

### PV2

**A refused strict placement throws a typed error with the body unrun, structurally distinct from a body failure value.**

**Actor.** The same served handler, plus the off-carrier caller as the stop trigger.

**Boundary.** `Pinned.placeOn` (strict) observed in the accepted and the refused regimes in one run on one route and one executor: two placements while the executor admits work, then one placement after the caller closes admission with `Sched.Executor.stop`.

**Given.** One two-worker executor serves the group route. One cumulative test-owned `bodyRuns` counter counts every body that actually executes. The strict default policy is used for phase 1; the explicit `.strict` policy is used for phases 2 and 3. The handler holds mid-step at a gate between phase 2 and phase 3 while the off-carrier caller stops the executor.

**When.** In temporal order: phase 1 places a succeeding body on worker 1; phase 2 places a body whose own `Task.EAsync` fails (after recording its thread and advancing `bodyRuns`) on worker 1 before any stop; then the caller waits for the handler to signal that it holds at the gate, calls `Sched.Executor.stop`, and releases the gate; phase 3 places a succeeding body on worker 1 after the stop. The verb's call is wrapped in `Pinned.handle` so the two arrival shapes are kept structurally apart: a thrown pinned error is recorded with `channel = thrown`, a returned body outcome is recorded with `channel = value` or `channel = exceptValue`. Every handler owner-only IO observation is wrapped in `Pinned.handle` so a refused observation leaves its record field at the sentinel (`none`/`0`).

**Then.** Exactly one `pv2` record exists and phases hold in order:

- Phase 1 (the affirmative control for the same detectors): `phase1Channel = value`, `phase1BodyRuns = 1`, `phase1BodyTid` equals `worker1Tid`, and `phase1Value = phase1BodyValue`.
- Phase 2 (structural contrast): the failing body's outcome arrives as the returned `Except IO.Error` value — `phase2Channel = exceptValue`, `phase2Kind = userError` — with cumulative `phase2BodyRuns = 2` and `phase2BodyTid` equal to `worker1Tid`: the body ran and its failure is its outcome.
- Phase 3 (refusal): the strict placement after the stop arrives as a thrown `IO.Error.userError` — `phase3Channel = thrown`, `phase3Kind = userError` — cumulative `phase3BodyRuns` stays `2` (the refused body never ran), and the handler's continuation recorded `postRefusalTid` on the connection owner (`worker0Tid`), so the step was not stranded or moved off its carrier. If the refusal resumes the handler off its owner, the owner-only observation is caught and `postRefusalTid` stays the sentinel `none`, failing at the Then as exit 1 rather than aborting the route as a setup error.

No error message text is asserted; the message fields are diagnostics only.

**Why.** The call site must be able to tell a refused placement from a body that failed: a refusal is not a body result and must never run the body, while a body failure is the outcome value the verb returns. Keeping the two arrival shapes structurally distinct — thrown versus returned `Except`, body-unrun versus body-run — is what lets a caller handle them differently without matching an error message.

### PV3

**The explicit reroute policy delivers the body after a refused lane placement and settles the caller exactly once.**

**Actor.** The same served handler, plus the off-carrier caller as the stop trigger.

**Boundary.** `Pinned.placeOn` with the explicit `.rerouteShared` policy parameter, observed in the refused regime.

**Given.** One two-worker executor serves the group route; the handler holds mid-step at a gate before calling the verb; the caller waits for that gate, calls `Sched.Executor.stop` (closing every pinned cell's admission), and releases the gate. The body records its own thread and increments a test-owned counter, records its own value, and returns that value.

**When.** The handler calls `Runtime.Pinned.placeOn 1 Runtime.Pinned.PlacementPolicy.rerouteShared body` after the stop, observes its own thread and the settlement it received through the owner-only IO helper, signals the fixture's resumption fence, and returns; the caller waits for that fence and for the route's join. Every handler owner-only IO observation is wrapped in `Pinned.handle`.

**Then.** Exactly one `pv3` record exists, the route join returned, and the caller exited cleanly (no strand): the rerouted body ran exactly once (`bodyRuns = 1`), the caller resumed exactly once on its owner thread (`resumeRuns = 1`; `resumeTid` equals the actors record's `worker0Tid`), and the arriving settlement `outcome` is asserted against the stated set — `value:<the body's own recorded value>` (bound to the field the body itself recorded, `bodyValue`, not a value the handler chose) or the typed closed settlement `error:userError`; any other shape, including a `thrown:` placement refusal, fails the Then. The body's carrier (`bodyTid`) is recorded, not asserted, because post-stop delivery is drain-dependent. A wrong-carrier resumption leaves `resumeTid = none` and `outcome = none` (record intact) and fails the Then as exit 1; a strand leaves the resumption fence unset and is bounded by the watchdog as exit 2.

**Why.** When the caller asks to forfeit the lane placement instead of failing, the body must still be delivered exactly once through the shared route and the caller must be settled exactly once on its owner rather than left waiting forever, with only the stated settlements permitted at the boundary.

### PV4

**A close that wins over a pending placement settles the caller exactly once with the typed closed error.**

**Actor.** The same served handler, plus the off-carrier caller as the stop trigger and the gate's owner.

**Boundary.** The verb's close-race settlement — a placement the lane accepted whose body is still pending when `Sched.Executor.stop` runs.

**Given.** One two-worker executor serves the group route. The handler places a succeeding body on worker 1 with the default strict policy; the lane accepts it. The body's first step records its own thread and increments a test-owned counter, signals that it has started, and parks awaiting a cell the caller controls (a public `Task.Join` await).

**When.** The caller waits for the body-started signal, calls `Sched.Executor.stop` — whose inject section takes the verb's settlement registration and places the closed item on the owner's lane — and then releases the cell by resolving it; the body completes and its publication loses the arbitration. The handler's continuation observes its own thread and the settlement it received through the owner-only IO helper, wrapped in `Pinned.handle`.

**Then.** Exactly one `pv4` record exists and the route join completes without a strand: the body ran exactly once (`bodyRuns = 1`) and its completion delivered nothing (the closed item won the arbitration); the calling step resumed exactly once on the owner thread (`resumeRuns = 1`, `resumeTid` equals the actors record's `worker0Tid`); the settlement is the typed closed error arriving as the `Except IO.Error` value (`channel = exceptValue`, `kind = userError`) — not a thrown error (`channel = thrown`) and not the body's value (`channel = value`); and no second settlement arrived. Message text is diagnostic and never asserted.

**Why.** A body whose lane placement was accepted can still be pending when the executor closes; the verb must settle its caller once with the typed closed error rather than stranding it or letting the body's later completion overwrite the close.

## Command

In a clean checkout, run the setup step once; it resolves `.lake/packages` and builds the executable whose response file the fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/placement-verb-contract.sh PV1
```

Substitute `PV2`, `PV3` or `PV4` for `PV1`. The fixture builds `controls` once per invocation, copies its link response, appends the runtime, task and executor objects a caller may need, compiles the temporary caller against the tree it sits in, links it with the socket shim, and drives the loopback peer.

## Exit codes

| status | meaning                                                                                                                                                                                                                       |
| ------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 0      | every assertion of the selected scenario holds                                                                                                                                                                                 |
| 1      | the selected scenario's own Then failed: the body ran a wrong number of times or on the wrong thread, a spawned child or post-await continuation ran off worker 1's route, the caller resumed a wrong number of times or off its owner, a value did not cross, an arrival shape or settlement differed, PV3's settlement fell outside its stated set, PV4's close-race settlement was not the returned typed closed error, or a refusal ran the body |
| 2      | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate or fence did not arrive, the peer did not run, or the watchdog expired |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits

- **Refusal staging is the public `Sched.Executor.stop`.** `Executor.stop` closes every pinned cell's admission before publishing `stopping`; the handler holds mid-step at a gate while the off-carrier caller stops the executor and then releases the gate. In PV2 the failing-body contrast phase runs before the stop, because after the stop no lane body can run; the cumulative `bodyRuns` counter is asserted `1 → 2 → 2` across the phases.
- **PV4's close race is staged stop-before-release.** The body parks on a caller-owned public `Task.Join` cell; the caller waits for the body-started signal, calls `Sched.Executor.stop`, and only then resolves the cell. The release fires the deferred step inline with worker index 1 on the resolving thread through the public `Item.fireWith`, so the release does not depend on post-close executor admission. Because the stop strictly precedes the release, the close item wins the arbitration deterministically; the body completes and its publication loses, and the caller asserts the typed closed settlement as the returned `Except IO.Error` value.
- **Post-stop body placement is drain-dependent.** In PV3 the body is delivered through the shared route after the stop, and whichever carrier the stop drain serves it on is recorded as `bodyTid` and not asserted. The arriving settlement (`outcome`) is asserted against the stated set — the body's own recorded value or the typed closed settlement — because both are stated possibilities under the settlement arbitration; which of the two arrived is printed for readability.
- **Wrong-carrier observations yield sentinels, not setup errors.** Every handler owner-only IO observation is wrapped in `Pinned.handle`; a step that resumed off its connection owner yields the record's sentinel (`none`/`0`), the handler returns, and the route's completion wakes the scenario's gate so the shell's own Then fails as exit 1 with the record intact.
- **A strand is a watchdog setup error.** A resumption that never arrives manifests as the fixture's resumption fence or completion gate never opening and the route join never returning; the shell's watchdog bounds the run and reports it as exit 2, not as the scenario's own assertion.
- **Message text is diagnostic only.** Every recorded error message field is a diagnostic and is never asserted; the scenarios assert the typed constructor (`userError`), the arrival channel (`thrown` vs `exceptValue` vs `value`), the run counts, and the thread identities.
- **No external system or live clock.** The loopback client is a same-host raw TCP peer that only connects and reads to close; no byte assertion involves it. No scenario reaches a network service, a language model or a live clock, and no scenario reads private queue state, a route table, or a waiter record.
- **Thread identities are equality against worker-ordered records.** Carrier identities come from the metered executor's worker-ordered recorded thread ids; a thread id is never treated as a worker index. The caller's actors row records both carrier threads and the off-carrier caller thread, and the relation assertions compare observed thread ids by equality.

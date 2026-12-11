# The pinned cross-carrier cancellation request — owner action

This contract pins the owner-side effect of the public `Pinned.cancelShared` crossing: a non-owner carrier of the
same executor asks the child's owner to cancel it, and the cancellation action itself is observed on the target
owner's own pinned lane. It is distinct from PA10's foreign-wake contract, which records the shared request's
delivery and cannot say where `Task.cancel` ran.

Run the scenario, from the repository root:

```sh
nix develop -c bash tests/cancel-shared-owner-contract.sh CS1
```

Exit status: `0` the scenario and its controls hold; `1` the scenario's own `Then` does not hold; `2` a setup
condition before the assertion — the control executable did not build or run, the public route did not start,
the two worker roles did not materialise, or a record field the fixture stages is not the value it staged.

## CS1 — the cancellation action reaches the target owner's lane

**Actor.** A downstream Lean consumer supplying pinned handlers.

**Boundary.** The public `Runtime.serveGroupCarriers` route. One metered two-carrier executor serves one group;
the accepting handoff places the first connection's handler on worker `0` and the second's on worker `1`. The
worker-`0` handler spawns one public `Pinned.sleep` child on a fake clock that never fires and parks in a
public `PinnedConn.awaitLeaf`; the worker-`1` handler invokes the public
`Pinned.cancelShared (task : PinnedTask α) (reason : IO.Error) : Shared (Except IO.Error Unit)` on the published
handle and awaits the public `Pinned.detach` outcome. The scenario never calls `Task.cancel`, `ConnImpl.joinPush`
or a private route.

**Given.** The metered executor's own `Executor.metrics` carrier thread ids map the two handlers to worker `0`
(owner) and worker `1` (requester); the child has no finalizer and no other owner-lane work exists; the fake
clock's `scheduleCancel` marks the sleep as registered, so the child is parked before the request.

**When.** Exactly one `Pinned.cancelShared` is invoked from the worker-`1` handler, and the requester then awaits
the public detached child outcome.

**Then.** One record with the scenario's fields in order: `scenario ownerWorker requestWorker firstCancelResult
childOutcome beforeTaken afterTaken`. `ownerWorker` and `requestWorker` are distinct and are `0` and `1`.
`firstCancelResult = ok` and `childOutcome = error`. `beforeTaken` and `afterTaken` are
`Snapshot.pinnedTaken` read inside the requester's shared computation — the first before the request and the
second after the detached child outcome, before the handler resumes on any carrier — and
`afterTaken[ownerWorker] - beforeTaken[ownerWorker] = 1`: exactly the one cancellation item taken from the
target owner's pinned lane. Presence of the requester or of a queued wake alone is not evidence.

**Expected own-Then failure.** On the `LeanIn/Runtime/Net.lean` API-bearing change whose `cancelShared` runs
`Task.Task.cancel` directly on the requesting shared carrier instead of enqueuing the action on the captured owner
lane, every control above still holds — `.ok` is returned and the detached child settles `.error` — but
`afterTaken[ownerWorker] - beforeTaken[ownerWorker]` is `0`. That is the scenario's sole own-`Then` red; the
fixed implementation reports `1`. A failed control, a setup failure or a hang is not a red.

**API semantics.** This contract covers one request from a non-owner carrier of the same executor against a
pending public Pinned.sleep target. The request is enqueued on the target owner's pinned lane; .ok means
admitted/enqueued, not that cancellation has completed. The detached target terminates with the supplied
cancellation error. Calls from another executor are outside this contract; the cross-executor case is asserted separately by
`tests/pinned-cross-executor-cancel-contract.*` (PCX1-PCX3). `PCX1` asserts the stopped-route refusal, the
duplicate no-op, and exact-once finalizer/settlement; `PCX2` asserts one foreign wake with exactly one parked
owner waiter. `PA10` itself is excluded and does not run; arbitrary concurrent or multi-waiter cases remain
unclaimed and are tracked in scidonia/leanin#111.

**Why.** Owner-local state belongs to the target's carrier. A request that runs the cancellation on whichever
thread asked breaks ownership for every later operation, while a queued owner-lane item is safe only if the
owner is the one that takes and runs it.

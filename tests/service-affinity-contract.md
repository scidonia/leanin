# Service affinity contract

The public executable is `controls`, in its `--service-affinity-contract` mode, on two runtime carriers. The scenario checks whether a local service handler's post-await continuation returns to the carrier its first step fired on, and compares that route with the ordinary shared-resume service and with a deliberate foreign delivery in the same process.

Command: `nix develop -c lake build controls` (the fixture builds it), then `nix develop -c bash tests/service-affinity-contract.sh SA1`.

The scenario uses runtime carriers, executor items, and one-shot events only. It reads no live clock, calls no network service, and starts no model; the shell's `timeout` only bounds a hang and is not part of any assertion. Exit 2 is a setup failure (the executable did not build or run, the baseline header is absent, a record is absent or repeated, or a field is empty or malformed); exit 1 is the scenario's own Then.

## SA1 — a local service handler's post-await continuation returns to its entry carrier

**Actor.** A service integrator invoking the public `controls` executable on two runtime carriers.

**Boundary.** `nix develop -c bash tests/service-affinity-contract.sh SA1`, which runs `./.lake/build/bin/controls --service-affinity-contract SA1` and asserts on the three `serviceAffinity|` records and the one `serviceAffinityActors|` record that invocation produced. No private field is read; every compared value is a named field of a record.

**Given.** One executor with two started carriers. Each of three arms builds its own service on the shared inject, accepts exactly one request through the public `accept` operation, and awaits one pending `LeanIn.Task.Join` in its compiled handler body: the affine service built by `Service.newLocal` from a `Handler.machineLocal` body that awaits through `Local.onOwner`; the ordinary service built by `Service.new` from `Handler.machine` with no local hop; and the affine service with a body that delivers the awaited continuation through the shared inject instead of the capability it was handed. The arms run serially, and at most one service request and one await are in flight at a time.

**When.** For each arm, after the handler records the carrier its first step fired on, the driver holds that carrier behind one pinned-lane action, resolves the pending handle from its own thread through `LeanIn.Runtime.sharedPush`, waits for a fence on the shared route to report that the waiter was processed, and then releases the held carrier. The driver waits for the hold action's own completion acknowledgement before it waits for the handler's post-await continuation. The hold is the deliberate two-carrier overlap; every other submitted action is one-shot and acknowledged before the next phase.

**Then.** The candidate record's parsed fields satisfy `afterWorker == beforeWorker`: the post-await continuation ran on the carrier that ran the first step, even though the handle was resolved from another thread through the shared route. In the same invocation the legacy and foreign records satisfy `afterWorker != beforeWorker`, so the same relation detector rejects an actual cross-carrier delivery. Each arm also records `published = [7]`, `faults = 0`, and `outstanding = 0`: the handler published its one answer, no fault was reported, and the drain found nothing outstanding.

`beforeWorker` is the worker index the common body recorded at its first step; `afterWorker` is the worker index the same body recorded in its post-await continuation. The fixture parses both as natural numbers and compares them directly; it does not decide the relation from token presence or only from the record's precomputed `continuationOnHandlerCarrier` field, which it checks only for consistency with the parsed pair. Exactly one record is required per arm, and the two started carrier indices must be distinct.

**Why.** The supported local service path promises that a handler resumed through `Local.onOwner` stays on the carrier its entry began on, even when a pending computation is completed from another thread. The ordinary service and the deliberate foreign delivery show in the same run that the checked relation is not a property of every resume route: those arms resume on another carrier while still publishing the same answer and draining cleanly.

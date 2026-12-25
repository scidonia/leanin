# Pinned.spawn first-step placement contract

`Runtime.Pinned.spawn` must place a child's first step on the connection owner's pinned lane rather than
through the spawning step's stealable route. With two or more carriers, a sibling carrier can take a child's
first step from the owner's ordinary queue and fire it under a foreign lane identity; the child then runs its
first step off owner, where every owner-only `PinnedConn`/`Pinned` operation is refused. The child must
instead start on the owner's lane, and when the owner lane refuses the enqueue or the first step fires
off-owner, `Pinned.spawn` must fail loudly through the pinned error channel rather than handing back a
silently dead child. The public surface and the existing `PinnedTask`/`Pinned` API are unchanged.

The actor in every scenario is a downstream Lean server-engine consumer invoking the public pinned APIs from
a handler body, a `connectPinned` body, a `Pinned.start` body, or the public test caller. The boundary is the
public `Runtime.Pinned.spawn`/`await`, `Runtime.Pinned.handle`, `Runtime.PinnedConn.liftIO`,
`Runtime.connectPinned`, `Runtime.Pinned.start`/`PinnedEntry.await`, `Runtime.serveGroupCarriers` and
`Sched.Executor.stop` surface, driven on metered executors with two carriers where a sibling carrier exists and
with a same-host loopback peer from the unchanged `tests/pinned-owner-lane/OWN1-peer.c` fixture. No scenario
reaches into executor queues or scheduler internals, reads a private cell, changes production behavior, or
reaches a non-loopback address or a live clock. The only in-caller synchronization is mutex/condition-variable events;
the external shell timeout watchdog bounds a hang and is a setup error (exit 2), never the `Then`.

## Sibling-steal staging and same-run controls

In PS1-PS3 the handler spawns a target child and then a control child. On the unfixed route the first spawn
occupies the owner worker's LIFO slot and the second spawn displaces the first child's route item into the
owner worker's ring, where the sibling carrier can steal it; the owner handler then pushes a marker item onto
the shared inject and wakes every owner loop, and blocks its own lane in a pinned event wait. The sibling
steals the target item from the owner's ring before taking the marker and releasing the owner. On the fixed
route both children are admitted to the owner's pinned lane behind the blocked handler step, so the sibling
finds no ring item, takes only the marker, and both children run on the owner after the owner lane is released.
The marker's worker is recorded from the metered executor's worker-ordered thread ids and must differ from the
owner worker (a setup check, exit 2), and the control child must complete its owner-only action on the owner
thread in the same run on both base and fixed trees; the target child's owner-only action is the scenario's
`Then`.

The owner-only action observed from each child is the public `Runtime.PinnedConn.liftIO` owner-lane guard (it
checks the step's opaque firing-lane identity against the environment owner before running an IO action; the
owner lane records `IO.getTID` on success and a foreign lane produces a typed `IO.Error.userError` naming the
firing worker and the owner worker). The listener owner worker is derived from the public
`Task.Async.currentOwnerLane?` reading inside the handler and the marker worker from `Sched.Executor.metrics`,
by equality against the per-carrier thread ids; a thread id is never used as a worker index.

PS4 uses a one-worker group route. The handler first runs the same spawn/await detector while admission is
open (the affirmative control), then parks in a public `PinnedConn.awaitLeaf` registration that signals an
armed event. An off-lane dedicated task waits for that event and calls the public `Sched.Executor.stop`. The
stop section closes pinned-lane admission and settles the awaited leaf with `Runtime.pinnedClosedMessage`
during the drain, so the handler continues with admission closed. The handler then calls the public
`Pinned.spawn` (and, if a handle were returned, `Pinned.await`) under `Pinned.handle`; the contract asserts
that the spawn fails through the pinned channel with `IO.Error.userError` naming `Pinned.spawn`, before any
handle is returned.

## Records

Each scenario prints exactly one stdout line:

```text
record:pinnedSpawnFirstStep|case=PS1|ownerTid=<n>|ownerWorker=<w>|markerTid=<n>|markerWorker=<w>|targetResult=<text>|targetTid=<n|none>|controlResult=<text>|controlTid=<n>|done=1
record:pinnedSpawnFirstStep|case=PS2|ownerTid=<n>|ownerWorker=<w>|markerTid=<n>|markerWorker=<w>|targetResult=<text>|targetTid=<n|none>|controlResult=<text>|controlTid=<n>|connectExit=<done|lost:...|refused>|done=1
record:pinnedSpawnFirstStep|case=PS3|ownerTid=<n>|ownerWorker=<w>|markerTid=<n>|markerWorker=<w>|targetResult=<text>|targetTid=<n|none>|controlResult=<text>|controlTid=<n>|entrySettlement=<completed|...>|done=1
record:pinnedSpawnFirstStep|case=PS4|controlResult=<ok:n|error:...>|closedCause=<caught:...|value|...>|postStopSpawn=<error|returned>|postStopKind=<userError|other|value>|postStopMessage=<text>|done=1
```

`ownerTid` is read on the handler's owner step through `PinnedConn.liftIO`; `ownerWorker` is the worker index
from the handler step's opaque owner-lane reading; `markerTid`/`markerWorker` are the marker item's own thread
id and the worker that thread id maps to in the metered executor's metrics. `targetResult`/`targetTid` and
`controlResult`/`controlTid` are the child body's observation of the owner-only `liftIO` action and the thread
id it recorded on success. `closedCause` is the typed outcome the handler caught from the stopped awaited
leaf; `postStopMessage` carries the post-stop spawn attempt's error text or returned handle stage.

Exit codes: 1 when the scenario's own `Then` fails, with stderr beginning
`pinned-spawn-first-step-contract: PSn assertion failed:` naming the failed relation; 2 for setup errors
(usage, missing files/build tree, build/compile/link failure, caller or peer startup failure, watchdog timeout,
caller nonzero exit, missing/repeated/extra/malformed record, or a missed sibling staging check); 0 when the
selected scenario's record holds.

## PS1 — group-served `PinnedConn` with two carriers runs a spawned child's first step on the owner lane

**Actor.** A downstream Lean server-engine consumer supplying a `PinnedConn → Pinned Unit` handler to
`Runtime.serveGroupCarriers`.

**Boundary.** The public two-carrier `Runtime.serveGroupCarriers` route with `count? = some 1` and the public
`Runtime.Pinned.spawn`/`await`/`handle` and `Runtime.PinnedConn.liftIO` operations, with one same-host loopback
client from the unchanged peer fixture.

**Given.** A metered two-worker executor (`p = 2`), a loopback client connected, and the handler running on
the accepting carrier's owner lane. The handler spawns a target child, then a control child, then pushes a
shared-inject marker and blocks its own lane on an event until the sibling carrier wakes, steals any stealable
target item, and runs the marker.

**When.** The handler releases, awaits the target and control children through the public `Pinned.await`
under `Pinned.handle`, and records each child's owner-only `liftIO` outcome and owner thread id.

**Then.** The marker ran on the sibling worker (`markerWorker != ownerWorker`, the staging check), the control
child completed its owner-only action on the owner thread (`controlResult = control=ok`,
`controlTid = ownerTid`), and the target child completed its owner-only action on the owner thread
(`targetResult = target=ok`, `targetTid = ownerTid`). The group route completes cleanly.

**Why.** A handler's connection-bound child work must begin on the connection's owner carrier; a sibling
stealing the child's first step leaves the child refused on a foreign lane even though spawn returned a
handle.

**Reachability / Base observation.** `red` at `48563c90a18c0f5d013b6e06df2ec4b8ebe9e98d`. In an isolated
archive of that revision (`BASE=$(mktemp -d); git archive 48563c90a18c0f5d013b6e06df2ec4b8ebe9e98d | tar -x -C
"$BASE"`), with the scenario and fixture files
`tests/pinned-spawn-first-step-contract.sh`/`.lean` copied into `$BASE/tests/` and controls built with
`nix develop -c lake build controls`, the command
`flock -x /tmp/maren-heavy-build.lock -c 'nix develop -c bash tests/pinned-spawn-first-step-contract.sh PS1'`
exited `1` with:

```text
pinned-spawn-first-step-contract: PS1 assertion failed: the target child's first step was not run on the connection owner lane
  targetResult=target=error:userError:PinnedConn.liftIO: the step is firing on worker 1, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)
  record: record:pinnedSpawnFirstStep|case=PS1|ownerTid=<n>|ownerWorker=0|markerTid=<n>|markerWorker=1|targetResult=target=error:userError:...|targetTid=none|controlResult=control=ok|controlTid=<n>|done=1
```

The control child passed and the marker was on worker 1, so the failure is the target child's own owner-lane
assertion, reached after deterministic sibling stealing. Repeated runs at that revision produced the same
exit-1 assertion. On the fixed worktree (the same `48563c90a18c0f5d013b6e06df2ec4b8ebe9e98d` revision plus the
`Pinned.spawn` patch in `LeanIn/Runtime/Net.lean`), the same contract bytes exited `0` with
`pinned-spawn-first-step-contract|PS1|ownerWorker=0|markerWorker=1|targetResult=target=ok|targetTid=<n>|controlResult=control=ok|controlTid=<n>`.

## PS2 — `connectPinned` body on worker 0 with sibling carrier 1 runs a spawned child's first step on worker 0

**Actor.** A downstream Lean consumer running a `Runtime.connectPinned` body from a `Runtime.runFresh` caller
on worker 0.

**Boundary.** Public `Runtime.connectPinned`, `Runtime.Pinned.spawn`/`await`/`handle`,
`Runtime.PinnedConn.liftIO`, and `Runtime.runFresh` with a loopback listener from the unchanged peer fixture.

**Given.** A metered two-worker executor with only carrier 1 started
(`Runtime.startCarriersFrom e 1 1`); the calling thread drives worker 0 through `Runtime.runFresh` and dials
the same-host loopback peer with `Runtime.connectPinned`. The body spawns target then control, pushes the
marker, and blocks its owner lane as in PS1.

**When.** The body releases, awaits both children under `Pinned.handle`, and records their owner-only
outcomes and thread ids; `connectPinned` returns its exit.

**Then.** The marker ran on worker 1 while the owner was worker 0, the control child completed its owner-only
action on worker 0, the target child completed its owner-only action on worker 0, and `connectPinned` reported
`done`.

**Why.** A connected pinned body's spawned children must start on the connection's owner lane even when
another carrier is running and can steal ordinary queue items.

**Reachability / Base observation.** `red` at `48563c90a18c0f5d013b6e06df2ec4b8ebe9e98d`, same isolated
archive and copied contract files, command with `PS2` exited `1` with:

```text
pinned-spawn-first-step-contract: PS2 assertion failed: the target child's first step was not run on the connection owner lane
  targetResult=target=error:userError:PinnedConn.liftIO: the step is firing on worker 1, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)
  record: record:pinnedSpawnFirstStep|case=PS2|ownerTid=<n>|ownerWorker=0|markerTid=<n>|markerWorker=1|targetResult=target=error:userError:...|targetTid=none|controlResult=control=ok|controlTid=<n>|connectExit=done|done=1
```

The control child and marker worker passed; the target child's own owner-lane assertion failed. Repeated
runs at that revision produced the same exit-1 assertion. On the fixed worktree the same contract bytes exited
`0` with `pinned-spawn-first-step-contract|PS2|ownerWorker=0|markerWorker=1|targetResult=target=ok|targetTid=<n>|controlResult=control=ok|controlTid=<n>`.

## PS3 — connectionless `Pinned.start` on worker 0 with sibling carrier 1 runs a spawned child's first step on worker 0

**Actor.** A downstream Lean consumer running a `Pinned.start` body from a `Runtime.runFresh` caller on
worker 0.

**Boundary.** Public `Runtime.Pinned.start`, `Runtime.PinnedEntry.await`, `Runtime.Pinned.spawn`/`await`/
`handle`, and `Runtime.PinnedConn.liftIO` (the public owner-lane lift that also validates a connectionless
`Pinned.start` environment).

**Given.** A metered two-worker executor with carrier 1 started only; the calling thread drives worker 0
through `Runtime.runFresh` and starts the body with `Runtime.Pinned.start e body`, awaiting the entry with
`PinnedEntry.await`. The body spawns target then control, pushes the marker, and blocks its owner lane as in
PS1.

**When.** The body releases, awaits both children under `Pinned.handle`, and records their owner-only
outcomes and thread ids; the entry settles.

**Then.** The marker ran on worker 1 while the owner was worker 0, the control child completed its owner-only
action on worker 0, the target child completed its owner-only action on worker 0, and `Pinned.start`'s entry
settled `completed`.

**Why.** A connectionless pinned body's children must start on that body's owner lane when a sibling carrier
exists, with the same first-step placement guarantee as a connection body.

**Reachability / Base observation.** `red` at `48563c90a18c0f5d013b6e06df2ec4b8ebe9e98d`, same isolated
archive and copied contract files, command with `PS3` exited `1` with:

```text
pinned-spawn-first-step-contract: PS3 assertion failed: the target child's first step was not run on the connection owner lane
  targetResult=target=error:userError:PinnedConn.liftIO: the step is firing on worker 1, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)
  record: record:pinnedSpawnFirstStep|case=PS3|ownerTid=<n>|ownerWorker=0|markerTid=<n>|markerWorker=1|targetResult=target=error:userError:...|targetTid=none|controlResult=control=ok|controlTid=<n>|entrySettlement=completed|done=1
```

The control child and marker worker passed; the target child's own owner-lane assertion failed. Repeated
runs at that revision produced the same exit-1 assertion. On the fixed worktree the same contract bytes exited
`0` with `pinned-spawn-first-step-contract|PS3|ownerWorker=0|markerWorker=1|targetResult=target=ok|targetTid=<n>|controlResult=control=ok|controlTid=<n>`.

## PS4 — `Pinned.spawn` after executor stop fails loudly through the pinned error channel

**Actor.** A downstream Lean server-engine consumer supplying a `PinnedConn → Pinned Unit` handler, with a
public off-lane task stopping the executor.

**Boundary.** Public `Runtime.serveGroupCarriers` (one carrier, `count? = some 1`), `Sched.Executor.stop`,
`Runtime.Pinned.spawn`/`await`/`handle`, `Runtime.PinnedConn.awaitLeaf`, and the unchanged peer fixture's
loopback client.

**Given.** The handler runs on owner worker 0 and first performs the same-run spawn/await control while
admission is open, recording `ok:7`. It then parks an awaited leaf whose registration signals an armed event
and never resumes; an off-lane dedicated task waits for that event and calls `Sched.Executor.stop e`. The
stop drain settles the leaf closed and the handler continues on the owner lane with admission closed.

**When.** The handler catches the closed leaf cause under `Pinned.handle`, then calls `Runtime.Pinned.spawn
(Pinned.ret 9)` under `Pinned.handle`; if a handle is returned it attempts `Pinned.await` and records whether
the spawn returned or failed, the error constructor, and the error text.

**Then.** The live control returned `ok:7`; the closed awaited leaf was caught as a typed `userError`; the
post-stop spawn did not return a handle (`postStopSpawn = error`); its failure was
`IO.Error.userError` (`postStopKind = userError`); and its message names `Pinned.spawn`.

**Why.** A refused owner-lane admission must not hand back a child handle whose work was never enqueued and
whose await later fails with a generic closed error; the producer must be told loudly through the pinned
error channel that `Pinned.spawn` did not start the child.

**Reachability / Base observation.** `red` at `48563c90a18c0f5d013b6e06df2ec4b8ebe9e98d`, same isolated
archive and copied contract files, command with `PS4` exited `1` with:

```text
pinned-spawn-first-step-contract: PS4 assertion failed: Pinned.spawn returned a handle after the executor stopped admitting pinned work
  postStopMessage=spawnReturned:awaitError:userError:Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle
  record: record:pinnedSpawnFirstStep|case=PS4|controlResult=ok:7|closedCause=caught:userError:Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle|postStopSpawn=returned|postStopKind=value|postStopMessage=spawnReturned:awaitError:userError:Pinned: ...|done=1
```

The live control and closed-leaf staging passed; the post-stop spawn returned a handle and only its await
failed with the closed settlement, so the scenario's own post-stop spawn assertion failed. Repeated runs at
that revision produced the same exit-1 assertion. On the fixed worktree the same contract bytes exited `0`
with `pinned-spawn-first-step-contract|PS4|controlResult=ok:7|closedCause=caught:userError:Pinned: ...|postStopSpawn=error|postStopKind=userError`.

## Command

In a clean checkout, run the setup step once; it resolves `.lake/packages` and builds the executable the
fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/pinned-spawn-first-step-contract.sh PS1
```

Substitute `PS2`, `PS3` or `PS4` for `PS1`. The fixture builds `controls`, copies its link response, appends
the runtime, task and executor objects a caller may need, compiles the unchanged
`tests/pinned-owner-lane/OWN1-peer.c` peer object into scratch, compiles
`tests/pinned-spawn-first-step-contract.lean` from stdin, and links the temporary caller with the peer object.
A missing `.lake/packages`, a tree without `lakefile.lean` or `lake-manifest.json`, a failed build, compile,
link or peer/route startup, a caller or client that does not run, a watchdog expiry, an absent, repeated or
malformed record, or a control the fixture could not stage are setup errors and exit 2. A record whose
asserted relation does not hold is the scenario's own assertion and exits 1. Exit 0 means the selected
scenario's record holds.

## Limits

- PS1-PS3 stage sibling stealing deterministically through the unfixed route's LIFO-slot displacement: a first
  spawn takes the owner's LIFO slot, a second spawn displaces it into the owner's ring, the owner lane blocks
  in a pinned event wait, and a marker pushed to the shared inject wakes the sibling carrier, which checks its
  steal attempt before the shared inject. On the fixed route the children sit on the owner's pinned lane
  instead. The scenarios assert the target's owner-only result and thread id; they do not read executor
  queues or assert which internal route an item took.
- PS1 asserts the owner worker discovered from the accepting handler's lane identity and the marker worker
  from the metered executor's metrics; either worker of the two-worker executor may bind/accept, and the
  sibling is required to differ. PS2/PS3 reserve worker 0 for `Runtime.runFresh` and run carrier 1 only.
- The contract does not pin the full refusal message text of the fixed implementation, only the
  `IO.Error.userError` constructor and the presence of `Pinned.spawn` in the post-stop refusal; the off-owner
  first-step error branch is exercised indirectly by the target child's owner-lane observable.
- No throughput, latency or clock-dependent property is asserted. The external watchdog is a hang bound only
  and reports a setup error (exit 2); a valid red is the scenario's own assertion failure (exit 1).

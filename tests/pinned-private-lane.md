# The private pinned lane — carrier-local lifecycle and scalar diagnostic shape

This contract pins three public promises of the executor's pinned lane. The first is the lane's lifetime: an
application that schedules pinned work, stops its carriers and lets the executor go must have every accepted
payload served exactly once, must not see a post-close payload delivered, and must reach teardown cleanly on each
of the failure states a carrier can start into. The second is the diagnostic shape: a downstream module sees one
scalar depth per worker in `Snapshot.pinned`, and `Snapshot.toModel` projects a snapshot onto the model only when
that projection is exact. The third is the order of owner-lane pushes: the items one producer pushes through
worker 0's public owner push are retrieved in the order it submitted them.

All three scenarios act only at public boundaries. `PPL1` drives the public runtime lifecycle — `Runtime.startCarriers`,
`Runtime.startCarriersWith`, `Sched.Executor.tryPushPinnedRaw`, `Sched.Executor.stop`, `Carriers.join` and the
executor's own release — and never names a cell, a destroy operation or any private route. `PPL2` imports
`LeanIn.Sched.Executor`, elaborates a consumer of the public diagnostic fields, and drives public snapshots
through one accepted push, the public carrier close and join, and a refused post-close push. `PPL3` submits one
producer through worker 0's public runtime driver and records the order in which its owner-lane pushes are
retrieved. No scenario reads source text, a native handle or a thread id as a worker index.

## Command

In a clean checkout, the setup step resolves `.lake/packages`, builds the library's static artifact and the socket
shim, and compiles and links each caller the selected scenario uses:

```bash
nix develop -c bash tests/pinned-private-lane.sh PPL1
nix develop -c bash tests/pinned-private-lane.sh PPL2
nix develop -c bash tests/pinned-private-lane.sh PPL3
```

`PPL1`, `PPL2` and `PPL3` select the three scenarios. `--lifecycle` and `--lifecycle-fallback` are the public subsets:
the owner-exit lifetime, and the two failure-state lifetimes. These run against the tree they sit in, because the
public lifecycle they drive is already there.

Two focused subcases are readable on both trees. `--snapshot-held` drives only the public `Snapshot.held`
aggregate — an empty two-worker composition and its reading after one accepted pinned push — which this change
does not alter, so it holds on the tree beside it as a baseline. `--snapshot-type` and `--snapshot-model` compile
the declared diagnostic shape and run the partial projection, and need the change for that shape.

The selectors that need the lane's instrument are `--native-marking`, `--native-lifecycle`,
`--native-lifecycle-fallback`, `--owner-lock`, `--stress` and `--measure`, dispatching to `lake exe pinnedPrivateBench
--marking|--lifecycle|--lifecycle-fallback|--owner-lock|--stress|--measure`. `--measure` is the PPL1 performance
subcase, not a behavior contract of its own: it invokes that executable once from the repository root, forwards that
invocation's complete output — the interleaved raw pairs for every workload — on its own stdout, and asserts no
timing threshold. On a tree whose implementation does not carry the scalar field, the partial projection, the
candidate cell source or that executable there is no subject to observe; such a selector then reports the absent
subject as a **named prerequisite**, naming the command it tried and quoting the diagnostic, and exits `2`. It
never answers a usage error, and it never reports an assertion result for work it could not reach.

Each caller here is compiled with `lake env leanc`. When the candidate source `c/pinned_cell.c` is present, the
fixture also builds the `pinned_cell` extern target and links the caller with `-lpinned_cell` after
`-lleanin_LeanIn` — `-L .lake/build/lib -lleanin_LeanIn -lpinned_cell -lnetuv -luv` — so the manual link carries
the new cell symbols. On the unchanged tree that source is absent, and the build and the link keep the base shape
(`LeanIn:static netuv` and `-lleanin_LeanIn -lnetuv -luv`). The presence of the source, not of a possibly stale
archive, is what selects the candidate route: a present source whose target or link fails is a setup error (exit
`2`), never the base's absent-prerequisite result. A Lake-built executable such as `pinnedPrivateBench` includes
the package's extern archives itself and needs no extra link argument.

Every selector runs one caller, one probe or the measurement harness once; no selector runs more than one
scenario, and none runs the repository's wider suite.

Exit status: `0` the selected scenario's own relations hold; `1` one of the selected scenario's own relations does
not hold; `2` a setup failure or an absent prerequisite before those relations — the library, a caller, a probe or
an executable is absent or did not build or link, a record is absent, repeated, reordered or malformed, a control
that must pass did not, or a staged premise of the scenario was not reached. A compile, link, watchdog, staging or
prerequisite failure is never a scenario's own result, and the message says which of them it was.

## PPL1 — a carrier's pinned lane is served and released exactly once across teardown

**Actor.** A LeanIn application client that schedules counted pinned payloads, starts carriers, stops them, joins
them, and releases the executor.

**Boundary.** Public carrier start, stop and join (`Runtime.startCarriers`, `Runtime.startCarriersWith`,
`Sched.Executor.stop`, `Carriers.join`) and the executor's release at the end of the client's scope. The client
never reaches a cell, a destroy operation or a readiness word; its observations are the public typed admission
`Sched.Executor.tryPushPinnedRaw` returns and the payloads' own delivery.

**Given.** Counted payloads: each accepted item is `Task.Item.ofIndexed` whose action appends its own identity to a
client-owned list, so a delivery is the payload's own effect rather than a record the harness writes in its place.
The client runs two consecutive executor lifetimes in one process, so each lifetime's public delivery and
post-close result is exercised from a fresh executor rather than once. What a private cell retains across a
teardown is not observable from this boundary; that reading belongs to the native instrumentation below.

**When.** For each lifetime, in order:

1. `Sched.Executor.newMetered LeanIn.Task.Item 256 2` creates a metered two-worker executor; two payloads (`11`
   and `12` in the first lifetime, `21` and `22` in the second) are pushed with `tryPushPinnedRaw` on worker `0`
   before any carrier runs, and each admission is recorded.
1. `Runtime.startCarriers e 2` starts both carriers, `Sched.Executor.stop` publishes the close, and
   `Carriers.join` waits for both threads. The owner of worker `0` takes and fires each accepted payload once in
   its drain.
1. After the join, a third payload (`13`) is pushed with the same public verb; the executor is closed, so this is
   the post-close boundary. Nothing is left to take it, so a delivery here would be a teardown that accepted work
   it cannot serve.
1. The executor goes out of scope, the second lifetime repeats the sequence, and the client reads the payload list
   once more.

**Staged prerequisites.** Both lifetimes must admit their pre-close pushes: `cycle1Accepted = 2` and
`cycle2Accepted = 2`. They establish that the accounting below is of accepted work rather than of a refusal, and
a mismatch is a setup failure (exit `2`) saying the scenario did not stage its premise, not that the lane is
wrong.

**Then.** Parse the one record and assert, in this order (each of these exits `1`):

- `cycle1Join = ok` and `cycle2Join = ok`: each lifetime's carriers left through their own close, and each join
  surfaced no failure.
- `deliveredCount = 4` with `deliveredIds` holding each of `11`, `12`, `21` and `22` exactly once: every accepted
  payload was served exactly once, in either lifetime. A lost payload lowers the count; a duplicated one repeats
  an identity.
- `cycle1Post = refused` and `cycle2Post = refused`: each lifetime's post-close push was refused, so neither
  teardown accepted work behind its drain.
- `deliveredCountAfterPost = 4`: the refused pushes delivered nothing, and no accepted payload was delivered a
  second time by either teardown.

The client asserts no inter-payload order. Order is a producer's own FIFO property and is covered by the pinned
lane's other contracts; this scenario asks only that the accounting is exact.

**Failure states.** Two further records cover the lifetimes that never reach an owner's drain, both driven only
through public calls:

- `case=start-hook`: one payload (`31`) is pushed, then `Runtime.startCarriersWith e 0 1` starts a single carrier
  whose start hook throws. The hook runs on the carrier's own thread before that thread adopts its loop or enters
  service, so the carrier fails alone; `Carriers.join` then raises the hook's error after awaiting the thread. The
  record binds `preAdmission = accepted`, `joinOutcome = error`, `hookKind = userError`, `deliveredCount = 0` (no
  carrier ever took the payload) and `postAdmission = refused` after the client's own `stop`.
- `case=unstarted`: one payload (`41`) is pushed onto an executor whose carriers are never started, the client
  stops the executor, and a second push is refused. The record binds `preAdmission = accepted`, `stopping = 1`,
  `postAdmission = refused` and `deliveredCount = 0`.

These two records are the public statement of what a never-served lane leaves behind: nothing was delivered, the
close was published, and the later push was refused. The native release of the retained references on these paths
is not visible from a public boundary; it is carried by the counted payload instrument and the Valgrind Memcheck
run over the same lifecycle executable, and this scenario does not claim it (see **Limits**).

### Marking and reference transfer

The payloads the lane stores are Lean objects whose references the native cell owns, so the admitting and the
refusing paths carry obligations a Lean consumer cannot see:

- **Admitted owner push.** The payload is marked MT (`lean_mark_mt`) before its reference enters the private
  cell. The owner push takes no mutex, so marking and appending are the owner's own two steps, and the reference
  C takes ownership of is the caller's.
- **Admitted foreign push.** The admission check runs under the lane's submission mutex, and an admitted payload
  is marked before its reference is appended and its readiness published. The mark-under-lock cost belongs to
  the foreign path, not the owner's.
- **Refused push.** The admission check refuses under that same mutex and performs exactly one decrement as its
  only action: nothing is marked, nothing is appended, nothing is retained, and the payload is otherwise
  untouched, so a refused payload is never the object another thread later releases.
- **Refused-by-drop on a tombstone.** After `destroy` leaves its tombstone, a late push — the group-teardown
  route cleanup resuming a parked accept, for instance — is consumed exactly once at the C boundary and
  appended nowhere: no marking, no queue, no counter or readiness mutation. The late push is the race the
  destroy contract defines, not a swallowed error.
- **Release.** Every stored reference is decremented exactly once — by the owner's take, by the cell's destroy
  on owner exit, or by the external finalizer for a carrier that never reached owner teardown. Those paths are
  exclusive, which is what makes the shell finalizer of a destroyed cell a no-op.

The invariant is that every stored payload is MT before C owns the reference, so releasing it from another
thread or from a finalizer is safe. Marking the payload graph MT is not by itself sufficient: a traversal that
reaches an external object inside the marked graph runs that class's `foreach` on the collecting thread, so the
argument rests on a property of the classes this executable links, not on a creation-time MT claim about the
payloads. Every external class in that link set has a **non-locking** `foreach` that touches no concurrently
mutated state. `Std.BaseMutex` and `Std.Condvar` may be single-threaded objects, but their `foreach` is empty;
`IO.Ref` is an inline `LeanRef`, so it contributes no class of its own to the traversal; the lane's own class has
a non-null `foreach` that reports nothing — which is what keeps marking the cell from traversing its queued
payloads — and its shell is marked MT at creation. The classes `c/netuv.c` registers hold to the same rule: the
route and join-value cells report a value that was marked MT and published once, read back with an acquire load
(`route_cell_foreach`, `join_value_cell_foreach`), and the atomic-word cell holds no Lean reference at all
(`atomic_u64_foreach`). A class registered by another program, or an external object a caller captures inside a
payload's own action, is outside this inventory and stays residual risk: the argument covers the payloads this
executable is handed, not an arbitrary downstream one.

An object's MT flag, its reference count and its release are native properties, so no public executor consumer
can observe them; `PPL1`'s record stops at admission, delivery and the refused push's own effect. The marking and
release obligations are therefore verified by the lane's native instrument over the same lifecycle executable: an
affirmative marking control read by the same detector, the admitted and refused states above, and a counted
release matching the accepted payloads exactly. That instrument keeps its own limits: it shows which marks and
counted releases happened, and it cannot turn a scheduling race into a deterministic reading.

## PPL2 — the diagnostic pinned field is scalar, and the model projection is partial

**Actor.** A downstream Lean module author compiling and using the public executor diagnostic interface.

**Boundary.** A consumer module that imports `LeanIn.Sched.Executor` and elaborates against `Sched.Snapshot`, and
a caller compiled against the same module that applies `Snapshot.toModel` to public snapshot values and drives
them with the public `Sched.Executor.tryPushPinnedRaw`, `Runtime.startCarriers`, `Sched.Executor.stop` and
`Carriers.join`. It calls no cell operation.

**Given.** Nothing external: the consumer's evidence is what elaborates, and the caller's evidence is a two-worker
executor's own snapshots — one taken with every pinned depth zero, one taken after a single accepted pinned push,
one taken after the carriers have served that item and been joined, and one taken after a refused post-close push.

**When.** The scenario runs five separate elaborations and then the caller, in this order:

1. `pos-pinned` — `example (s : Sched.Snapshot Nat 256) : List Nat := s.pinned`. This is the consumer's declared
   field type: one `Nat` depth per worker.
2. `pos-model` — `example (s : Sched.Snapshot Nat 256) : Option (Model.Multi Nat 256) := s.toModel`. This is the
   declared projection type.
3. `neg-payloads` — the same field bound to `List (List Nat)`. A payload-valued snapshot must not elaborate.
4. `neg-total` — the projection bound to `Model.Multi Nat 256`. A total projection must not elaborate.
5. `control-bad` — the field bound to `String`. This probe must be refused in the same run, which is what shows
   the rejection detector recognizes a type error at all rather than passing everything through.
6. The caller creates `Sched.Executor.newMetered LeanIn.Task.Item 256 2`, reads the snapshot with every depth
   zero, and applies `Snapshot.toModel`. It then pushes one counted payload with the public `tryPushPinnedRaw` on
   worker `0`, reads the snapshot again, and applies `Snapshot.toModel` again. It then starts both carriers with
   `Runtime.startCarriers`, publishes the close with `Sched.Executor.stop`, joins them with `Carriers.join`, and
   reads the snapshot again. Last, it makes one post-close push with the same public verb, records the refusal,
   and reads the snapshot once more. Every pinned reading is taken from the same `Snapshot.pinned[0]` detector in
   this one run.

**Then.** Parse one record and assert, in this order:

- *Staged premises (exit `2`):* `workerCount = 2`; `zeroDepthSum = 0` and `zeroHeld = 0`, so the first
  snapshot's depths are all zero and it reports an empty composition; and `pushAdmission = accepted`, so the
  retained depth comes from an accepted public push.
- `depthCount = workerCount`: the public field carries one depth per worker.
- `zeroProjection = some`, `zeroModelPinnedLanes = workerCount` and `zeroModelPinnedItems = 0`: with every depth
  zero the projection is exact, and the model's pinned lanes are the worker-many empty lanes that state
  describes.
- `depth0AfterPush = 1`: the same detector that reads the two later zeros reports the retained accepted payload,
  so those zeros are readings of a detector that separates one from zero rather than of a detector that always
  answers zero.
- `depth1AfterPush = 0`: the nonzero depth is the pushed worker's only, so a depth is not a shared total.
- `depthSumAfterPush = 1` and `heldAfterPush = depthSumAfterPush`: with no ordinary worker, inject or owner-poll
  work submitted, the composition's ready-work aggregate is exactly the one pinned depth. Binding both operands
  from the parsed record is what makes this the relation, not the presence of two equal-looking numbers.
- `nonzeroProjection = none`: with a nonzero depth the projection withholds the model rather than inventing an
  empty lane for payloads a scalar snapshot cannot carry.
- `ownerJoin = ok` and `deliveredCount = 1`: the public join completed without a worker failure and the accepted
  payload was served exactly once, so the zero that follows is not a lane whose item was never taken.
- `depth0AfterJoin = 0`: after that drain and join, the same detector reads no retained depth on the pushed
  worker.
- `postAdmission = refused` and `depth0AfterRefusal = 0`: the post-close push was refused, and the refusal left
  no retained depth on that same worker.

The affirmative `1` and the two `0` readings come from the same detector in the same run; the zeros therefore
have a positive control beside them, and a lane whose depth was never read, or a detector that always answered
zero, cannot satisfy all three.

This detector is where the contract's calibrated absence of retained depth lives, and `PPL2` is its only
assignment: `depth0AfterPush = 1` is the same-run positive for the accepted retained payload,
`depth0AfterJoin = 0` is that worker's reading after the public owner drain and join, and
`depth0AfterRefusal = 0` is its reading after the refused post-close push. The native marking marker does not
restate the absence; it reads marking and reference-count state, and this public detector is what calibrates the
queue-retention reading within one run.

The `--snapshot-held` subcase is the same aggregate in isolation: a caller that binds only `Snapshot.held`, never a
pinned payload list, reads `zeroHeld = 0` on an empty two-worker snapshot and `heldAfterPush = 1` after one
accepted worker-0 pinned push. Because it never touches the payload-valued projection, it is the same measurement
on both trees and holds on the unchanged one; it is a subcase here, not a second contract.

The compile-time probes are not part of the `Then`: they establish which shape the public type has, and a shape
that is not the declared one is reported as a setup failure naming the observed type. `Snapshot.held` is bound by
its own probe, so the aggregate's public type is a compile-time observation before any record is read. A probe that fails to
elaborate for an unrelated reason — a missing import, an unknown identifier — is likewise a setup failure, which
the `control-bad` probe's own expected rejection and the two positive probes keep distinct.

## PPL3 — worker 0's owner lane serves a producer's pushes in submission order

**Actor.** A LeanIn application client that submits work through worker 0's public runtime driver.

**Boundary.** Public `Runtime.Spawn.spawn` and `Runtime.blockOnIo` for the driver, `Sched.Executor.pushPinnedOwnerRaw`
for the owner push, `Sched.Executor.ownerStop` with `Sched.Executor.OwnerStop.firesOnRegisteredLane?` for the
producer's own registered lane, and `Task.Item.ofAction` for each pushed step. The record binds the list the
producer iterated to what the pushed items' own actions observed; the scenario names no cell, no private queue,
no socket and no thread id.

**Given.** One metered `LeanIn.Task.Item` executor with capacity `256` and one worker, an in-memory observed list,
and mutex-held records of the producer's own lane answer, whether its step completed without pushing, the list it
submitted and the pushes it issued.

**When.** `Runtime.Spawn.spawn e .normal` schedules one task and `Runtime.blockOnIo e (pure 0) finished` drives worker
`0` with a constant clock. In that task's one `Task.Async.ofIO` step the producer creates
`e.ownerStop (e.workerId 0)` and reads `OwnerStop.firesOnRegisteredLane?`. When the answer is `some true` it calls
`Sched.Executor.pushPinnedOwnerRaw e 0 item` once per ID: first for `[11,12,13]`, then in the same run for
`[23,22,21]`. Each item is a `Task.Item.ofAction` whose action appends the ID it captured to the observed list
when the lane item actually fires. The producer records the exact list its push loop iterates — so the submitted
sequence is that list rather than a retyped constant — and counts the six pushes it issued. No owner dequeue can
interleave with the synchronous producer step, and `blockOnIo` then drives worker `0` until all six item actions
have been observed.

Any other answer takes the no-push branch: the step records the origin, pushes nothing, and completes, so
`blockOnIo` returns on that completed step instead of waiting for entries that were never pushed. The caller then
emits its one record with `ownerLaneOrigin = 0`, `ownerPushCount = 0` and empty sequences.

**Staged premises.** `ownerLaneOrigin = 1` is the producer step's own `firesOnRegisteredLane?` reading: `some
true` says the step fired on worker 0's registered lane, so the push is owner-made rather than foreign. The origin
and `ownerPushCount = 6`, which counts the pushes that returned, are checked before either sequence is parsed, so
the no-push branch reports the missing owner provenance rather than an empty sequence, and it never waits on the
host watchdog. `ownerSubmitted = 11,12,13,23,22,21` is the exact list the push loop consumed, rendered from the
same binding the pushes consume. A staged premise that does not hold is a setup failure (exit `2`).

**Then.** Parse the one record and assert, in this order (each of these exits `1`):

- `ownerRetrievedCount` is `6`: the lane served every pushed item.
- `ownerRetrieved` equals `ownerSubmitted` at every position: the owner retrieved `11`, `12`, `13`, then `23`,
  `22`, `21`, so the same-run reverse batch is retrieved reversed rather than sorted or set-matched.

Each comparison is positional over the parsed sequences, so a token-presence check, a sorted set or a
concatenated string would not satisfy it. This is one producer's own retrieval order; the scenario claims no
cross-producer order.

**Mock shape.** Only an in-memory ordered log, the driver's own constant clock supplied as `pure 0`, and local
`Task.Item` actions. No socket, remote service, live clock or model participates.

## Expected result on the unchanged tree

No scenario is staged to fail first: each is written against public behavior the private lane keeps plus
the diagnostic shape it introduces.

`PPL1`'s public promises are the relations its `Then` asserts: each lifetime's carriers join through their own
close, every accepted payload is delivered exactly once, and each post-close push is refused. Those relations
hold on the tree as it stands, because push, wake, readiness and stop are not what the private cell changes. The
two `cycle*Accepted` readings are not among them — they are the exit-2 staged premises described above, so the
scenario asserts no admission result and nothing about admission is a green. The start-hook and never-started
records say the same kind of thing: a throwing start hook surfacing through `Carriers.join`, the published close
and the refused later push are unchanged baseline behavior of the public runtime, and they are not evidence about
the native lifecycle.

What the tree does not have is the subject `PPL1`'s outcome describes: there is no carrier-local native cell, no
owner-exit destroy and no tombstone/finalizer protocol, so no public before-and-after difference exists for a
boundary to observe. `PPL1` therefore passes on the unchanged tree and is not a red; the destroy, tombstone,
marking and release evidence belongs to the native probe selectors below.

`PPL2` does not reach its `Then` on the unchanged tree: `Snapshot.pinned` is payload-valued there
(`List (List α)`) and `Snapshot.toModel` is total (`Snapshot → Model.Multi α cap`), so the two positive probes
fail to elaborate and the caller does not compile. That is the public API's old type, not an assertion of this
scenario failing, and the run reports it as a setup failure that names the observed type — the diagnostic shape
this scenario pins belongs to the change that introduces the scalar field. The carrier phase is not reached
either, so no depth reading and no join or refusal relation is observed on that tree. Once the field is scalar,
the probes elaborate, the two negative probes are refused, and the record's relations hold.

`PPL3` binds worker `0`'s owner lane to the submission order of one producer's public owner pushes: the owner
lane retrieves this producer's six owner-pushed IDs as `11,12,13,23,22,21`, and the scenario makes no
cross-producer order promise.

## Records

One `|`-separated record per case; every numeric field is decimal.

```
ppl|scenario=PPL1|case=owner-exit|cycle1Accepted=<n>|cycle2Accepted=<n>|cycle1Join=<ok|error>|cycle2Join=<ok|error>|deliveredIds=<ids>|deliveredCount=<n>|cycle1Post=<accepted|refused>|cycle2Post=<accepted|refused>|deliveredCountAfterPost=<n>|done=1
```

```
ppl|scenario=PPL1|case=start-hook|preAdmission=<accepted|refused>|joinOutcome=<ok|error>|hookKind=<userError|other|->|deliveredCount=<n>|postAdmission=<accepted|refused>|deliveredCountAfterPost=<n>|done=1
```

```
ppl|scenario=PPL1|case=unstarted|preAdmission=<accepted|refused>|stopping=<0|1>|postAdmission=<accepted|refused>|deliveredCount=<n>|done=1
```

```
ppl|scenario=PPL2|workerCount=<n>|depthCount=<n>|zeroDepthSum=<n>|zeroHeld=<n>|zeroProjection=<some|none>|zeroModelPinnedLanes=<n>|zeroModelPinnedItems=<n>|pushAdmission=<accepted|refused>|depth0AfterPush=<n>|depth1AfterPush=<n>|depthSumAfterPush=<n>|heldAfterPush=<n>|nonzeroProjection=<some|none>|ownerJoin=<ok|error>|deliveredCount=<n>|depth0AfterJoin=<n>|postAdmission=<accepted|refused>|depth0AfterRefusal=<n>|done=1
```

```
ppl|scenario=PPL3|ownerLaneOrigin=<0|1>|ownerPushCount=<n>|ownerRetrievedCount=<n>|ownerSubmitted=<ids>|ownerRetrieved=<ids>|done=1
```

`deliveredIds` is the payload identities the payloads' own actions appended, comma separated in delivery order; an
empty list is the empty string. `depthCount` is `Snapshot.pinned`'s own length, `zeroDepthSum` the sum of its
depths before any push, and `depth0AfterPush`/`depth1AfterPush` the two workers' depths after the accepted push.
`depth0AfterJoin` is the same worker-`0` depth after the carriers were joined and `deliveredCount` the deliveries
the payload's own action performed. `depth0AfterRefusal` is that same detector's reading after the refused
post-close push, and `postAdmission` that push's public result. `zeroModelPinnedLanes` and
`zeroModelPinnedItems` count the projected model's pinned lanes and the entries in them; they are written `0` for
lanes and items only when the projection did not produce a model.

`ownerLaneOrigin` is `1` when the producer's step read `OwnerStop.firesOnRegisteredLane?` as `some true` for
worker `0`, and `0` for any other answer; `ownerPushCount` counts the owner pushes the producer issued, and
`ownerRetrievedCount` is the length of its observed sequence. `ownerSubmitted` and `ownerRetrieved` are
comma-separated ID lists: the first is rendered from the exact list the push loop iterated, the second from the
pushed items' own actions in firing order.

A missing, repeated, extra, reordered or non-decimal field, an unexpected value in an enumerated field, a record
for a case the selector did not run, or a second record for a case is a setup failure (exit `2`), as is a caller
that exits without its record or is killed by the host watchdog.

## The native probe — selectors that need the instrument

`--native-marking`, `--native-lifecycle`, `--native-lifecycle-fallback`, `--owner-lock` and `--stress` assert
records printed by the lane's own instrument, `lake exe pinnedPrivateBench
--marking|--lifecycle|--lifecycle-fallback|--owner-lock|--stress`.
They are not public scenarios: a payload's MT flag, a reference count, a tombstone, a finalizer's reclamation and
an owner-path mutex attempt have no public surface, which is why the lane carries an instrument for them. What it
can show is which marks, counted releases, lifecycle events and mutex attempts happened; it cannot turn a
scheduling race into a deterministic reading, and Valgrind Memcheck over the same executable stays the separate
instrument for a native leak or double free.

### Marking and reference transfer (`--native-marking`)

Five records, in this order, each exactly once:

```
pplnative|case=owner-accepted|admission=accepted|payloadMt=1|taken=1|releaseCount=1|done=1
pplnative|case=foreign-accepted|admission=accepted|payloadMt=1|taken=1|releaseCount=1|done=1
pplnative|case=foreign-refused|admission=refused|preMt=0|postMt=0|rcBefore=<positive>|rcAfter=<same>|aliasReadable=1|done=1
pplnative|case=mark-control|marker=lean_is_mt|positive=1|negative=0|done=1
pplnative|case=foreach-control|controlVisits=1|afterCellMarkVisits=1|done=1
```

- `owner-accepted` and `foreign-accepted`: `admission = accepted` is the staged premise (a setup failure if
  not). Then `payloadMt = 1`, sampled **immediately after the `lean_mark_mt` call that sets it and before the
  append that transfers the reference into the cell** — so the record observes MT *before* C ownership, on the
  owner path with no mutex and on the foreign path under the submission mutex. `taken = 1` and
  `releaseCount = 1` then report the one take and the one release of the reference C owned.
- `foreign-refused`: `admission = refused` and `preMt = 0` are the staged premises; a payload already marked on
  the way in would leave the case observing nothing. Then `postMt = 0` — the refused payload was not marked —
  `aliasReadable = 1`, and `rcAfter = rcBefore`. The marker stops there: it reads marking and reference-count
  state, and it makes no cell-retention absence claim.
- `mark-control`: the same run's control for the detector. `marker = lean_is_mt`, `positive = 1` and
  `negative = 0` say it separates a marked object from an unmarked one, so the `payloadMt` and `preMt` readings
  above are measurements rather than constants. A control that does not hold is a setup failure (exit `2`).
- `foreach-control`: an object whose `foreach` counts visits, marked with `lean_mark_persistent`, is visited
  exactly once — `controlVisits = 1`, the premise. After the cell itself is marked, `afterCellMarkVisits = 1`
  must still hold: marking the cell must not traverse the payloads it queues, which is the empty `foreach` the
  class registers. A second visit is the scenario's own result (exit `1`).

**What the reference-count pair means.** The sampling schedule is fixed, and the record is only readable with it.
The case holds at least two independent caller aliases of the payload. `rcBefore` is sampled while those aliases
are held, immediately before one test-owned `lean_inc` creates the owned FFI argument the refusal has to consume.
The public foreign push is then called; when it refuses, it consumes that transfer, and `rcAfter` is sampled
through an alias still held. Equal, positive counts therefore say the refused call consumed exactly the reference
it was handed and kept nothing — a semantic statement, not a preserved alias and not a count of `lean_dec`
instructions, which no test can observe.

That reading needs the rest of the record, and only together do they establish it: the payload is ST before and
after (`preMt = 0`, `postMt = 0`) and a retained alias still reads it (`aliasReadable = 1`). A refused payload
that is marked, unreadable, or at a different count is the scenario's own failure.

**No cell-retention absence claim.** No row of this marker asserts that the refused path left nothing queued.
Such a claim needs a same-run positive for the detector that reads retention, and this record carries no such
positive; a retention-absence assertion here would therefore be uncalibrated. The calibrated absence belongs to
`PPL2`'s single-run public `Snapshot.pinned[0]` detector: `depth0AfterPush = 1` for the accepted retained
payload, `depth0AfterJoin = 0` after the public owner drain and join, and `depth0AfterRefusal = 0` after the
refused post-close push.

### Lifecycle (`--native-lifecycle`, `--native-lifecycle-fallback`)

```
pplnative|case=owner-destroy|admission=accepted|payloadMt=1|destroyed=1|tombstone=1|secondDestroy=noop|payloadRefDrop=1|payloadFinalizersAfterDestroy=1|payloadFinalizersAfterShellFinalizer=1|cellFinalizerCalls=1|done=1
```

- `owner-destroy`: with `admission = accepted` as the premise, the owner exit must report `destroyed = 1`,
  `tombstone = 1` and `secondDestroy = noop`, and must release the payload reference exactly once
  (`payloadRefDrop = 1`, `payloadFinalizersAfterDestroy = 1`). `payloadFinalizersAfterShellFinalizer = 1` then
  says the shell finalizer released nothing a second time: the tombstone made it a no-op. `payloadMt` is sampled
  at the same point as in the marking cases: after `lean_mark_mt`, before the append that hands the reference to
  the cell.
- `cellFinalizerCalls` is the one direct cell-shell finalizer count in this contract. It belongs to the bench
  build's own cell class, whose finalizer increments it; the case reads zero before the cell's last reference is
  dropped and one after, so that zero-to-one transition is the witness that the shell finalizer ran exactly once.
  Production compiles neither the counter nor its reader, and the payload counters remain payload evidence:
  `payloadRefDrop`, `payloadFinalizersAfterDestroy` and `payloadFinalizersAfterShellFinalizer` count probe-payload
  releases and are never read as shell counters.

`--lifecycle-fallback` emits three ordered rows, each from a fresh cell with its own counters:

```
pplnative|case=fallback-start-hook|admission=accepted|payloadMt=1|hookOutcome=userError|ownerLoopEntered=0|ownerTeardownReached=0|explicitDestroy=0|payloadRefDrop=1|payloadFinalizers=1|done=1
```

```
pplnative|case=fallback-unstarted-stopped|admission=accepted|payloadMt=1|workerStarted=0|stopRequested=1|ownerTeardownReached=0|explicitDestroy=0|payloadRefDrop=1|payloadFinalizers=1|done=1
```

```
pplnative|case=fallback-unreached-owner-teardown|trigger=work-item-throw|firstAdmission=accepted|pendingAdmission=accepted|firstPayloadMt=1|pendingPayloadMt=1|firstTaken=1|firstAction=userError|joinOutcome=error|stopRequested=0|ownerLoopEntered=1|ownerTeardownReached=0|explicitDestroy=0|pendingCountAfterThrow=1|pendingRefDrop=1|pendingPayloadFinalizers=1|done=1
```

- `fallback-start-hook`: `admission = accepted`, `hookOutcome = userError` and `ownerLoopEntered = 0` are the
  staged path — a start hook that fails before its carrier adopts the loop. Then no owner teardown can happen
  (`ownerTeardownReached = 0`, `explicitDestroy = 0`), and the external finalizer that reclaims the cell is
  observed through its release of the queued probe payload: `payloadRefDrop = 1` and `payloadFinalizers = 1`.
- `fallback-unstarted-stopped`: `workerStarted = 0` and `stopRequested = 1` are the staged path — a worker that
  never ran, with the close published. As above, there is no owner teardown to run the drain, and the external
  finalizer's release of the queued payload is observed exactly once: `payloadRefDrop = 1` and
  `payloadFinalizers = 1`.
- `fallback-unreached-owner-teardown`: this is a public owner loop, not a synthetic cell. The probe pushes a
  throwing first item and a counted second item before starting one public carrier; it observes the first item
  taken, its action failing with the staged user error, `Carriers.join` raising that worker error, and — with no
  `stop` called — the executor scope dropped. `trigger = work-item-throw`, `firstAdmission`/`pendingAdmission =
  accepted` and the two `*PayloadMt = 1` readings are the staged path; then `firstTaken = 1`,
  `firstAction = userError`, `joinOutcome = error`, `stopRequested = 0`, `ownerLoopEntered = 1` and
  `ownerTeardownReached = 0` bind what happened, `pendingCountAfterThrow = 1` says the throw did not consume the
  pending item, and `pendingRefDrop = 1` with `pendingPayloadFinalizers = 1` say the abandoned cell's external
  finalizer released it exactly once.

The three fallback rows report payload-reference evidence only. They carry no `shellReleased`, `shellFinalizer` or
`cellFinalizerCalls` field: on these paths the external finalizer's release of the queued payload is the
observable trace of the shell finalizer's run, so it is indirect evidence for the shell's cleanup rather than a
direct cell-finalizer count. The direct count is the bench cell's own `cellFinalizerCalls` in `owner-destroy`, and
production carries no finalizer hook. Native allocation and free safety is the separate Valgrind Memcheck
instrument described below.

### Owner hot-path lock (`--owner-lock`)

Two rows, in this order, taken from the actual owner cell while a test-owned foreign producer holds the
submission mutex:

```
ppllock|case=owner-push|mutexHeld=1|attempts=0|completedWhileHeld=1|done=1
ppllock|case=empty-take|mutexHeld=1|attempts=0|completedWhileHeld=1|done=1
```

The first row is the owner push. Before the second row, the item that push placed is taken and the cell is
confirmed empty — depth 0 across the private lane, the inbound foreign submission queue and the owner-only
foreign backlog — and only then does the test-owned producer reacquire the submission mutex, so the
`empty-take` row really is the owner take with no foreign submission pending. `mutexHeld = 1` is the staged
premise — the holder was observed to hold the submission mutex while the operation ran — so a row with
`mutexHeld = 0` staged nothing and is a setup failure (exit `2`). Then `attempts = 0` says the owner operation
never attempted that mutex, and `completedWhileHeld = 1` says it completed
anyway: owner work neither waits for nor excludes the foreign submission path. The probe releases the holder if an
operation does attempt the mutex, so the run cannot hang; that outcome is an attempt count above zero with
`completedWhileHeld = 0`, and it is the scenario's own failure (exit `1`). Nothing here is timed: the attempt
count is the evidence, and the watchdog only bounds a hang.

### Stress (`--stress`)

One record from the foreign-submission stress run: four producers of 10,000 identified items over the actual
foreign submission path, and one owner consumer.

```
pplstress|producerCount=4|itemsPerProducer=10000|requested=40000|accepted=40000|delivered=40000|unique=40000|duplicates=0|missing=0|fifoViolations=0|payloadFinalizers=40000|done=1
```

The staged premises (exit `2`) are the harness's own schedule: `producerCount = 4` and
`itemsPerProducer = 10000`, hence `requested = 40000` — all four producers reached the start barrier and submitted
their whole run. Everything else is an outcome: `accepted = 40000`, `delivered = 40000`, `unique = 40000`,
`duplicates = 0`, `missing = 0`, `fifoViolations = 0`, and `payloadFinalizers = 40000`. The order field is
per producer — each producer's sequence is checked against its own identity — and no global cross-producer order
is asserted. The finalizer total is Lean reference-count evidence: every accepted payload reference was released
exactly once. It is not proof about native allocation or free (see the note below).

### Paired measurement (`--measure`)

This is the PPL1 performance subcase, not a third behavior contract. Its actor is a LeanIn developer running the
candidate's paired mechanism measurement through the supported fixture route, and its boundary is exactly one invocation of
`nix develop -c bash tests/pinned-private-lane.sh --measure` from the repository root, which dispatches once to
`lake exe pinnedPrivateBench --measure`. The observable result is the implementation's own four-workload
interleaved reference/candidate readings. Those readings are emitted on stdout, not left only in a temporary file:
the selector captures the harness's complete output unchanged and, once the one invocation has completed, prints
the whole capture on its own stdout before reporting completion. Every raw pair the harness produced for every
workload is therefore preserved in the invocation's stdout, in the harness's own order and with nothing selected,
parsed, filtered or thresholded. No timing threshold is an assertion, and the raw pairs belong to the measurement
record rather than to a behavior relation here.

The four workloads are fixed: 10,000 owner-continuation deliveries; 10,000 foreign deliveries from four producers
of 2,500 each, with a producer-delivery and a bulk-completion span; 100 parked handoff cycles; and 100 timer
handoff cycles. Each workload is warmed once per side and then measured in 30 interleaved pairs, alternating
which side runs first; every raw pair is printed. A ratio row is the median of the 30 same-workload per-pair
candidate ns/item ÷ reference ns/item values, in multiplier units. No threshold is asserted.

Each handoff batch is 100 distinct park→single-push→wake→take cycles, not a loop of pushes against a running
owner. The owner takes, finds nothing, and parks; the producer waits for the executor's actual parked reading (or
the replica's park counter), performs exactly one push, and waits for that cycle's take acknowledgement before
starting the next. A batch emits its measurement row only when the exact structural witnesses hold: the
candidate's `pinnedBroadcasts` delta and the replica's broadcast count are both exactly 100, the corresponding
take deltas are exactly 100, `parkedAfter = 0`, the lane is drained, the delivered identity set is complete, and
every cycle's pre-park take found nothing. A batch that misses any witness is a setup failure (exit `2`) and
emits no row; a non-exact broadcast count is a failed batch, not a sample.

`timer-handoff` arms one actual `Io.liveSchedule` fire per timer item, after the owner has parked. The arming
thread owns no carrier loop, and each fire callback runs on the default pump thread that `Io.pumpTid?` names,
which also owns no carrier loop; the callback sets `t0` and performs exactly one pinned push. Timer pairs
therefore carry `armedOffCarrier=1` and `pumpCallback=1`, and the candidate route is `route=fire-to-push` against
the reference's `route=base-replica`; the direct parked workload's candidate route is
`route=native-pinned-park`. The timer comparison is scoped to the fire, the single push, the parked owner's wake
and the take: it excludes the common `resumeShared -> carrier continuation` hop both sides would pay, so it is
not a whole-revision timer comparison. No numeric threshold applies to any of these rows, and the raw pairs are
the measurement record rather than a behavior relation.

On the unchanged tree there is neither `c/pinned_cell.c` nor that executable, so the selector reports the absent
candidate instrument as a named prerequisite and exits `2` without invoking `lake exe`, taking no measurement,
emitting no pair, and reaching no assertion. A tree that carries the source but whose extern target, executable or
measurement run fails reports a candidate setup error (exit `2`) instead; a completed run with its pairs exits
`0`. The fixture asserts only that the one invocation completed and forwards its output — it never turns a timing
into a pass or fail condition.

### Native allocation and free

The counted finalizers above observe Lean reference releases only, so they cannot establish native allocation or
free. That evidence is a different instrument: Valgrind Memcheck 3.27.1, which detects invalid memory accesses on
the exercised paths — a read or write through a freed, unallocated or out-of-bounds address, use-after-free
included — together with invalid and double frees and definite or indirect leaks. It runs over the stress
executable, over the explicit lifecycle run and over each of the three fallback cases. The commands below run from
the repository root, and the first one builds the executable the rest invoke:

```bash
nix develop -c lake build pinnedPrivateBench
nix develop -c valgrind --tool=memcheck --leak-check=full --show-leak-kinds=definite,indirect --errors-for-leak-kinds=definite,indirect --error-exitcode=99 .lake/build/bin/pinnedPrivateBench --stress
nix develop -c valgrind --tool=memcheck --leak-check=full --show-leak-kinds=definite,indirect --errors-for-leak-kinds=definite,indirect --error-exitcode=99 .lake/build/bin/pinnedPrivateBench --lifecycle
nix develop -c valgrind --tool=memcheck --leak-check=full --show-leak-kinds=definite,indirect --errors-for-leak-kinds=definite,indirect --error-exitcode=99 .lake/build/bin/pinnedPrivateBench --lifecycle-fallback
```

That run belongs to the tree that carries the executable; nothing here runs it, because a tree without the cell
has nothing to inspect and a Memcheck invocation over a missing executable is not a result. A counted finalizer
and a clean Memcheck answer different questions and neither substitutes for the other: Memcheck says nothing
about paths the run never executes, and it does not establish Lean reference counting or marking correctness.

The link-set inventory that the safety argument rests on, and the residual risk outside it, are stated with the
marking obligations above.

## Limits

- **What a public boundary cannot see.** This scenario counts what a payload's own action delivered and what the
  public admission returned. It cannot see a Lean reference count, a native free, a double free or the release
  behind a lane nobody served: those are properties of the C cell and its finalizer, evidenced by the counted
  payload instrument and, where available, Valgrind Memcheck over the same lifecycle executable. The scenario
  therefore does not claim that a never-served lane's retained references were released exactly once; it claims
  that such a lifetime delivered nothing, published its close, and refused later work.
- **No caller-invoked destroy.** There is no public destroy operation to drive, so this scenario does not call
  one, and it does not stage a double destroy or a finalizer-after-destroy step. Those are internal lifecycle
  states and are exercised by the lifecycle instrument, not by a public route.
- **The start-hook failure is one carrier's.** `startCarriersWith`'s hook failure ends that carrier before it
  adopts its loop; `Carriers.join` raises the first such failure after awaiting every thread. The scenario pins
  the error's kind and the accounting, not the order in which the threads ended.
- **Ordering.** `PPL1` asserts an exact multiset of deliveries, never an inter-payload order; `PPL2` asserts pure
  value relations over public snapshots; `PPL3` asserts one producer's own retrieval order and claims no
  cross-producer order. None of them reads a live clock, a network service or a model, and none depends on which
  thread wins a race: the deliveries `PPL1` counts all happen inside a drain the client waits for, `PPL2`'s snapshot
  readings are taken with no carrier running, and `PPL3`'s order is observed inside the single driver run the
  client itself drives.
- **No model edit.** The post-scalar model relation is not this contract's subject: `PPL2` binds
  `Snapshot.toModel`'s public type and its `some`/`none` behavior, and does not claim that any model invariant
  holds of the snapshot.

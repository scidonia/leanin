# The stop/drain admission boundary

This contract pins the public decisions that linearize with executor shutdown: a foreign push on an owner's
pinned lane, a foreign push on the shared list, the drain-owned sink's continuing use, the opaque owner-stop
capability's one-settlement-per-registration arbitration, and the settlement of a parked computation at the
close. In the first two the executor's stop has already published the close, the owner loop
has left, and nothing will read either queue again; the contract is that the push is refused at the door rather
than appended behind a drain that has already passed, and that accepted work queued before the close is
delivered exactly once by the owner. The third pins the capability's register/cancel/commit outcomes, including a
commit or cancel minted for another worker and the closed admission after the stop.

The actors are foreign clients of a public executor: a producer thread that holds no owner identity, and a
capability holder for one worker. The boundary is the public `Sched.Executor` surface — `newMetered`,
`pushPinnedRaw`, `pushInjectRaw`, `stop`, `workerLoop`, `snapshot`, `ownerStop`, and the capability's
`register`/`cancel`/`commit` — with the snapshot's `pinned`, `inject` and `stopping` and the admissions those
operations answer as the observable outcome. No scenario reads a private lane, readiness word, queue internal or
test-only hook, and none uses an elapsed time or a timeout to decide an outcome.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/stop-drain-contract.sh SD1
nix develop -c bash tests/stop-drain-contract.sh SD8
nix develop -c bash tests/stop-drain-contract.sh SD8S
nix develop -c bash tests/stop-drain-contract.sh SD8T
nix develop -c bash tests/stop-drain-contract.sh SD9
nix develop -c bash tests/stop-drain-contract.sh SD13
nix develop -c bash tests/stop-drain-contract.sh SD14
nix develop -c bash tests/stop-drain-contract.sh SD18
nix develop -c bash tests/stop-drain-contract.sh SD18T
nix develop -c bash tests/stop-drain-contract.sh SD20
nix develop -c bash tests/stop-drain-contract.sh SD21
nix develop -c bash tests/stop-drain-contract.sh SD11
nix develop -c bash tests/stop-drain-contract.sh SD12
nix develop -c bash tests/stop-drain-contract.sh SD15
nix develop -c bash tests/stop-drain-contract.sh SD17
```

The pinned settlement scenarios (SD11, SD12, SD15, SD17) serve one real local loopback peer through the public
`Runtime.serveGroupCarriers` route; the fixture starts the peer after the route announces its address. SD18T runs
on a caller-owned carrier loop against a local listener whose two connections the fixture's peer holds. SD2, SD3,
SD4, SD6, SD7, SD10 and SD16 are selectable too; each answers the setup error naming the public boundary that
cannot schedule its distinguishing observation, rather than reporting an assertion result.

Exit status: `0` the selected scenario's `Then` and its staged prerequisites hold; `1` the selected scenario's
own `Then` does not hold; `2` a setup error before the assertion (the fixture's `controls` link inputs did not
build from this tree, the temporary caller did not compile or link, the caller did not run or exit normally, the
record is absent, repeated or malformed, or a staged public state — the pre-close detector reading, exactly-once
delivery of the accepted item, or `stopping` — is not the one the fixture set up). A build, link, invocation or
watchdog failure is never the scenario's own assertion failure.

The shell compiles a temporary Lean caller from the heredoc in `tests/stop-drain-contract.sh` and links it
against this checkout's objects, the way `tests/pinned-cross-executor-cancel-contract.sh` does. Building the
fixture's `controls` target first is what produces the `.c.o.export` objects for the module closure; a library
module build alone does not. No source file is edited and no `LeanIn/Test/Control.lean` mode is added.

## Records

One record line per run, printed by the caller after the executor has stopped and its owner loop has returned:

```
sd|scenario=SD1|preItem=<n>|postItem=<n>|laneAfterPrePush=<n>|deliveredIds=<ids>|deliveredCount=<n>|laneAfterLoop=<n>|stopping=<0|1>|laneBeforePost=<n>|laneAfterPost=<n>|deliveredAfterPost=<ids>|deliveredCountAfterPost=<n>|done=1
```

```
sd|scenario=SD8|preItem=<n>|postItem=<n>|injectAfterPrePush=<n>|deliveredIds=<ids>|injectAfterLoop=<n>|stopping=<0|1>|injectBeforePost=<n>|injectAfterPost=<n>|deliveredAfterPost=<ids>|done=1
```

```
sd|scenario=SD8S|prePushResult=<ok|error>|injectAfterPrePush=<n>|deliveredAfterPre=<n>|injectAfterLoop=<n>|stopping=<0|1>|postPushResult=<ok|error>|postPushKind=<userError|other|->|injectAfterPost=<n>|deliveredAfterPost=<n>|done=1
```

```
sd|scenario=SD8T|preItem=<n>|postItem=<n>|preAdmission=<accepted|refused>|injectAfterPrePush=<n>|deliveredIds=<ids>|injectAfterLoop=<n>|stopping=<0|1>|postAdmission=<accepted|refused>|injectAfterPost=<n>|deliveredAfterPost=<ids>|done=1
```

```
sd|scenario=SD18|workers=<n>|ownerCancel=<ok|none>|wrongOwnerCancel=<ok|none>|wrongOwnerCommit=<accepted|refused>|ownerCommit=<accepted|refused>|repeatCommit=<accepted|refused>|laneAfterWrongOwnerCommit=<n>|laneAfterOwnerCommit=<n>|laneAfterRepeatCommit=<n>|postStopRegister=<some|none>|postStopCommit=<accepted|refused>|laneAfterStop=<n>|laneItems=<ids>|laneWorker1AfterStop=<n>|stopping=<0|1>|laneAfterPostCommit=<n>|done=1
```

```
sd|scenario=SD9|preItem=<n>|postItem=<n>|injectAfterPre=<n>|deliveredIds=<ids>|injectAfterLoop=<n>|stopping=<0|1>|injectAfterPost=<n>|deliveredAfterPost=<ids>|done=1
```

```
sd|scenario=SD13|preRegister=<some|none>|laneBeforeStop=<n>|laneAfterStop=<n>|postRegister=<some|none>|laneAfterPostRegister=<n>|postCommit=<accepted|refused>|laneAfterPostCommit=<n>|stopping=<0|1>|done=1
```

```
sd|scenario=SD14|workers=<n>|register0=<some|none>|register1=<some|none>|lane0=<ids>|lane1=<ids>|stopping=<0|1>|done=1
```

```
sd|scenario=SD18T|connect1=<ok|error:kind>|connect2=<ok|error:kind>|ungatedA=<ok|error:kind>|ungatedB=<ok|error:kind>|gatedA=<ok|error:kind>|gatedB=<ok|error:kind>|done=1
```

```
sd|scenario=SD11|armed=<0|1>|routeOutcome=<text>|control=<n|none>|outcome=<error|value|none>|outcomeKind=<userError|otherError|none>|settles=<n>|contWorker=<n|none>|laneResidue=<n>|stopping=<0|1>|done=1
```

The same record shape is used by SD12, SD15 and SD17. `routeOutcome` is the public route's own outcome text,
`outcome` is the body's recorded result, `settles` counts the settlement continuations that ran, `contWorker` is
the carrier index that ran the settled continuation (from the executor's own carrier counters), and
`laneResidue` is the owner's lane length after the route returned (and, for SD17, after the recorded foreign
completion was fired).

`laneItems` is the owner's public `Snapshot.pinned[0]` list, oldest first, comma separated; `laneWorker1AfterStop`
is the length of the second worker's lane.

`deliveredIds` and `deliveredAfterPost` are the fire callback's own list of item identities, comma separated in
fire order; an empty list is written as the empty string. The shell requires exactly one complete record for the
selected scenario, with exactly the fields above in that order, each once. A missing, repeated, extra, reordered
or non-decimal field is a setup error.

`laneAfterPrePush` and `injectAfterPrePush` are the same public detector the post-close absence is read with,
taken while the accepted pre-close item is known to be queued and no loop is running: they are the affirmative
control that the detector sees work in the same invocation, so `laneAfterPost = 0` and `injectAfterPost = 0` are readings
rather than absences of a detector that cannot fire.

## SD1 — a post-close foreign pinned enqueue is refused and leaves no owner-lane entry

**Actor.** A foreign producer thread using the public executor's raw pinned enqueue; the executor's owner is the
worker `0` carrier.

**Boundary.** The scenario creates one metered executor with one carrier (`Sched.Executor.newMetered Nat 256 1`),
calls the public `pushPinnedRaw` on worker `0`, calls the public `stop`, runs the public `workerLoop` on a
dedicated thread, and reads the public `Snapshot.pinned[0]` and `Snapshot.stopping`.

**Given.** One accepted pre-close pinned item (`11`, the affirmative control) queued before the loop is started,
and a fire callback that appends every fired identity to a caller-owned list.

**When.** In order:

1. `pushPinnedRaw 0 11` — accepted, because no close has been published. The caller samples `Snapshot.pinned[0]`
   (`laneAfterPrePush`, the same detector's positive reading) and starts `workerLoop fire 0` on a dedicated
   thread.
1. `stop` — publishes the close. The owner loop takes and fires `11` exactly once, sees `isStopping`, and
   returns; the caller joins it and samples the lane again (`laneAfterLoop`) and the fired list
   (`deliveredIds`).
1. `pushPinnedRaw 0 22` — the measured boundary: the executor is stopping, the owner loop has returned, and no
   carrier will read the lane again. The caller samples `Snapshot.pinned[0]` and the fired list once more
   (`laneAfterPost`, `deliveredAfterPost`).

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`, a setup error before the Then):* `preItem = 11` and `postItem = 22`; the public lane
  detector read `laneAfterPrePush = 1` with the accepted item queued; `deliveredIds = 11` with
  `deliveredCount = 1`, so the accepted item was delivered exactly once and the loop drained before the close
  was measured; `laneAfterLoop = 0` and `laneBeforePost = 0`; and `stopping = 1`.
- `laneAfterPost = 0`: after the stop, a foreign pinned enqueue leaves no entry on the owner's lane. This is the
  scenario's own `Then`.
- `deliveredAfterPost = 11` and `deliveredCountAfterPost = 1`: the post-close item was never delivered, and the
  accepted item was not delivered a second time.

**Limitations.** The scenario pins the raw enqueue's visible outcome, not its return value: the public spelling
returns `Unit`, and the contract reads the lane and the fire list. It does not claim anything about a typed
admission result for pinned pushes, about a runtime connection's own pinned route, or about the owner-keyed stop
registrations.

## SD8 — a best-effort caller's post-close shared push appends nothing

**Actor.** A foreign producer thread using the public shared inject as a best-effort caller: it issues the push
and discards the admission result, which the raw push's spelling allows.

**Boundary.** One metered executor with one carrier; the public `pushInjectRaw` issued as a statement, `stop`,
`workerLoop`, and the public `Snapshot.inject` and `Snapshot.stopping`.

**Given.** The item identities `11` (the affirmative control) and `22` (the measured push), and a fire callback
recording every fired identity.

**When.** In order:

1. `pushInjectRaw 11` through the public push — the result is discarded. The caller samples `Snapshot.inject`
   (`injectAfterPrePush`, the detector's positive reading), then starts `workerLoop fire 0`.
1. `stop` — the owner loop takes and fires `11` exactly once, sees `isStopping`, and returns. The caller joins it
   and samples `Snapshot.inject` (`injectAfterLoop`) and the fired list (`deliveredIds`).
1. `pushInjectRaw 22` through the public push, its result discarded, and then samples `Snapshot.inject` and the
   fired list.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `preItem = 11` and `postItem = 22`; `injectAfterPrePush = 1`;
  `deliveredIds = 11`; `injectAfterLoop = 0` and `injectBeforePost = 0`; and `stopping = 1`.
- `injectAfterPost = 0`: nothing was appended behind a drain that has already passed. This is the scenario's own
  `Then`.
- `deliveredAfterPost = 11`: the post-close item was never delivered.

**Limitations.** This scenario is the best-effort caller's effect contract; the acceptance caller's typed
admission is pinned by SD8T. It does not cover a synthetic or unbound context that has no typed route.

## SD8S — the `Task.Send` route reports a refused shared admission in its public result

**Actor.** A producer using the cross-carrier send route.

**Boundary.** `Sched.Executor.pushInject` (the `Task.Send` route), the executor's `stop`, `workerLoop`,
`Snapshot.inject` and `Snapshot.stopping`. The route's current return is `BaseIO (Except IO.Error Unit)`: an
accepted admission is `.ok ()` and a refused one is `.error e`, with the refusal carried as the designated typed
`IO.Error` in the value rather than raised outside it. The `BaseIO Unit` route that consumes the send maps
`.error` into its own `IO.Error` channel; it does not widen its signature and never turns a refusal into a
best-effort no-op.

**Given.** One metered executor over `Task.Item`, a fire callback counting deliveries, and a pre-close send that
the owner loop drains.

**When.** The pre-close send runs and its `Except` value is recorded; the owner loop starts; the executor is
stopped; the loop returns; a second send is issued after the close and its `Except` value is recorded.

**Then.** The pre-close send is `.ok ()`, is not delivered before the loop runs, and is drained to exactly one
delivery. The post-close send is `.error e` with the designated typed kind, appends nothing
(`injectAfterPost = 0`), and does not deliver.

**Classification.** The `Except` return is not present on every tree this contract can compile against, so the
fixture compiles this scenario only when it is selected and its result on a tree without that return is a setup
failure, never an assertion result. The admitted/refused value and the empty-append consequence are the
scenario's own `Then`.

## SD8T — an acceptance caller observes the raw shared push's typed admission

**Actor.** A foreign producer thread using the public shared inject as an acceptance caller: it observes the
admission the raw push answers.

**Boundary.** One metered executor with one carrier; the public `pushInjectRaw`'s typed result, `stop`,
`workerLoop`, and `Snapshot.inject`, `Snapshot.stopping`.

**Given.** The item identities `11` (the affirmative control) and `22` (the measured push).

**When.** In order:

1. `pre ← pushInjectRaw 11`; the caller samples `Snapshot.inject` (`injectAfterPrePush`) and starts
   `workerLoop fire 0`.
1. `stop`; the owner loop fires `11` exactly once and returns. The caller joins it and samples `deliveredIds` and
   `Snapshot.inject` (`injectAfterLoop`).
1. `post ← pushInjectRaw 22`; the caller samples `Snapshot.inject` and the fired list.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `preItem = 11` and `postItem = 22`; `preAdmission = accepted`;
  `injectAfterPrePush = 1`; `deliveredIds = 11` with `injectAfterLoop = 0`; and `stopping = 1`.
- `postAdmission = refused`: the post-close push answers the refusal instead of accepting. This is the scenario's
  own `Then`.
- `injectAfterPost = 0` and `deliveredAfterPost = 11`: the refusal appended nothing and delivered nothing.

**Limitations.** This scenario needs the raw push's typed admission, so it is compiled only when it is selected;
SD1 and SD8's caller carries the push in its best-effort form and does not depend on it. The scenario asserts the
admission value and does not cover a synthetic or unbound context that has only the ordinary route.

## SD18 — the owner-stop capability arbitrates one settlement per registration

**Actor.** A foreign client holding an opaque `OwnerStop` capability minted for one worker of a public executor.

**Boundary.** The public `Sched.Executor.ownerStop`, `OwnerStop.register`, `OwnerStop.cancel`, `OwnerStop.commit`,
`stop`, and `Snapshot.pinned` and `Snapshot.stopping`. The capability binds the executor token and the worker
index, so a capability minted for another worker is a different owner and cannot be forged into a pair.

**Given.** This is the same-executor, different-index case: one metered executor with two workers, `cap0`
minted for worker `0` and `cap1` for worker `1`. Three registrations are made through `cap0`: item `11` (the
owner-cancelled control), item `22` (cancelled through `cap1`), and item `33` (the committed item). The
cross-executor equal-index case is SD21, not this scenario.

**When.** In order:

1. `register 11` through `cap0`, then `cancel` it through `cap0`.
1. `register 22` through `cap0`, then `cancel` it through `cap1`.
1. `register 33` through `cap0`; `commit 33` through `cap1`, and sample worker `0`'s lane
   (`laneAfterWrongOwnerCommit`); `commit 33` through `cap0`, and sample again (`laneAfterOwnerCommit`); `commit
   33` through `cap0` a second time, and sample again (`laneAfterRepeatCommit`).
1. `stop`, then sample both lanes. The stop places every still-registered settlement on its registered owner's
   lane inside the section that publishes `stopping`; the pinned admission closes before that publication, so a
   commit or push after the stop is refused.
1. `register 44` through `cap0` after the close, then `commit 44` with the retired registration's id; sample the
   lane again (`laneAfterPostCommit`).

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`, a setup error before the Then):* `workers = 2`; both `cancel` calls ran
  (`ownerCancel = ok`, `wrongOwnerCancel = ok`); and `stopping = 1`.
- `wrongOwnerCommit = refused` and `laneAfterWrongOwnerCommit = 0`: a commit through the other worker's
  capability is refused before any lane mutation. This is the scenario's own `Then` first.
- `ownerCommit = accepted` and `laneAfterOwnerCommit = 1`: the owning capability's commit succeeds and places its
  one item.
- `repeatCommit = refused` and `laneAfterRepeatCommit = 1`: the registration is retired by the first commit, so a
  repeat places no duplicate.
- `laneAfterStop = 2`, `laneItems` contains `22` and `33` and not `11`, and `laneWorker1AfterStop = 0`: the
  owner-cancelled registration is not placed, the wrong-owner cancel left its registration live so the stop
  places it, the committed item is already on the owning lane, and every placement is on the registered owner's
  own lane.
- `postStopRegister = none`, `postStopCommit = refused`, and `laneAfterPostCommit = laneAfterStop`: after the
  close, registration is answered `none`, a commit with a retired id is refused, and neither mutates a lane.

**Limitations.** The scenario pins the capability's arbitration, not its use by a TCP follower: registration
when a follower parks, commitment of the leader's result, retirement, and the admission-window order in which the
pinned admission is closed before `stopping` is published are not constructed here. It also does not cover the
committed-but-unresumed connection await, whose delivery runs through the connection's own join route.

## SD9 — the drain-owned sink stays open after the close

**Actor.** A foreign producer transferring work that was already accepted in a local queue.

**Boundary.** The public `pushItems`, `stop`, `workerLoop` and `Snapshot.inject`.

**Given.** A transfer of `11` queued before the close, and a transfer of `22` issued after the owner loop has
returned.

**When.** `pushItems [11]`; the inject detector reads it; `stop`; the owner loop takes and fires `11` exactly
once and returns; `pushItems [22]`; the inject list and the fired list are sampled again.

**Then.** The pre-close transfer is delivered exactly once, the post-close transfer is appended (`injectAfterPost
= 1`) rather than refused — the drain-owned sink is not a foreign admission door — and it is not delivered
(`deliveredAfterPost = 11`).

**Classification.** This is a preservation control, not a changed-behaviour observation: the drain-owned sink is
deliberately independent of the foreign admission decisions, so the scenario holds whether or not the admission
gates exist. Its pass is a regression guard for the sink's continued openness, and the fixture reports it as such
rather than as a changed-behaviour observation.

## SD2 / SD3 — the runtime carrier's final drain

The carrier loops (`Executor.workerLoop` and the runtime's carrier shift) take before they consult `stopping`, so
work visible to `takeFor` is served by the ordinary take; the accepted item that only the final drain can serve
appears after the loop's own empty take and before its stopping check, or is placed on the lane by the stop
section itself. The fixture cannot place an item inside that window from a public boundary, so the selector
answers the scheduling gap as a setup error rather than a result. The behaviour the drain owes — registered
settlements placed on their owner's lane and served exactly once — is pinned by SD11-SD18.

## SD4 — channel send/receive across a stopped carrier

`Task.Sync` commits the enqueue/dequeue before it issues the wake, so `.sent` and `.value` are the committed
results and a refused wake never rolls them back; a waiter whose carrier has stopped has no delivery left. The
distinguishing observation is the waiter's unresolved public result, which the fixture cannot read without
bounding the wait, so the selector answers the scheduling gap as a setup error. The capability's settlement path
is pinned by SD13/SD18.

## SD6 — a TCP follower observes the leader's committed close result

A follower parks with its close waiter registered, and the leader's committed result is its outcome; the
stop-first order closes it with the designated closed error, and a context with no registration keeps the
ordinary route. The leader's own refusal path is the same promise: a task-level error at ticket creation/registration or
native submission clears `closing` and detaches and clears the waiters atomically, leaves `closed = false`,
delivers that exact error to the leader and to every follower through the owner-keyed registration unless the
stop wins and closes them, and leaves a later close retry possible; no follower stays parked and no hook is
retained. The fixture
cannot separate the leader and follower roles of a single pinned client publicly, so the selector answers the
scheduling gap as a setup error. The registration/commit arbitration the follower uses is pinned by SD18.

## SD7 — a late refused connect settles the captured continuation on its owner's lane

A pinned connect registers its captured continuation `k` through the one-shot `WorkerId`/`OwnerStop`
capability **before native submission**. That registration is for the connect's own `k` and is distinct from
the established connection's delivery route (`Conn.setDelivery.stopPush`), which is installed only once a
connection exists. The registration arbitrates the completion exactly once:

- an **accepted or refused completion** commits the registration one-shot and places `k`'s result on the
  owner's lane — success, or the captured refusal error — where the awaiting continuation observes it once;
- **the stop may win**: when it takes the registration first, the designated closed settlement is what reaches
  the owner's lane, and the late completion places nothing;
- one settlement reaches the owner's lane in every order, no attempt is left unresolved, and no foreign
  callback runs the continuation inline.

A pinned connect with `ctx.ownerStop = none` is **refused loudly at preflight, before any ticket creation or
native submission**: there is no `.plain` connect, no `resumeSharedAdmission` fallback, and no raw
`ctx.resume`/`resumeShared` fallback for it. A synthetic or unbound caller therefore receives an explicit error
and no native work is started. A context that holds the capability keeps its one-shot pre-register/commit
branch, and the foreign callback still never runs `k` inline. A local
owner-context submission failure — already on the owner's thread — uses the direct
`k (.error loopGoneError)` form instead and issues no wheel wake; the accepted path keeps its loop wake. The
fixture cannot schedule a native connect whose completion lands after the owning admission closes (a loopback
connect either completes or refuses immediately), so the selector answers that gap as a setup error.

## SD10 — a committed-but-unresumed connection await

`ConnImpl.joinPush` and the producer cells that publish a completion register the waiter and close before or
atomically with parking. Delivery runs only through `Delivery.stopCap`'s owner-keyed register/commit; the raw
`d.ownerPush`/`d.foreignPush` paths are gone. Two cases define the settlement:

1. **The route has the close capability and the stop has already published**: the register refuses, the caller
   receives the designated closed error, and nothing is appended and nothing is duplicated.
2. **The route has no step or route capability**: the operation returns its own error before any register or
   native submission, and no raw append occurs.

A committed result resumes the caller on the owner's route; a stop that takes the registration first closes it.
No synthetic-live route stands in for either real pinned route, and no refused path returns without an outcome.
The fixture does not construct a live native completion, so the selector answers that gap as a setup error.

## SD11 — a pending await settles closed exactly once at the close

**Actor.** A pinned connection body awaiting a never-completing child.

**Boundary.** A public `Runtime.serveGroupCarriers` route, `Pinned.spawn`, `Pinned.await`, `Pinned.handle`, the
executor's `stop`, the public `Snapshot` and the carrier counters.

**Given.** One metered executor with one carrier; the body spawns a child on a never-firing clock, signals its
staged point, and awaits it.

**When.** The caller stops the executor after the staged point and awaits the route's return.

**Then.** The body's await settles with the designated closed user error exactly once (`settles = 1`), the
settling continuation runs on the owner's carrier (`contWorker = 0`), no settlement remains on the lane
(`laneResidue = 0`), and the route returns a clean outcome.

## SD12 — a pending sleep: timer-versus-stop, both orders

**Actor.** A pinned connection body asleep on a public pending `Pinned.sleep`, with the sleep's timer fire
recorded so the caller can drive either side.

**Boundary.** The same public route as SD11, with two sleeps in one body and the recorded timer actions; the
sleep value slot and its owner-keyed registration are installed before `Join.resolveFirst?` arbitrates.

**When — timer wins.** The body arms the first sleep; the caller fires its recorded timer while the close is
open. The sleep's value slot commits the result and the registration retires, so the body resumes with its value
exactly once.

**When — stop wins.** The body arms the second sleep; the caller stops the executor, awaits the route, and fires
the second timer only after the drain has passed.

**Then.** Order one: `timerWins = value` and `timerWinsSettles = 1`. Order two: `stopWins = error` (the
designated closed outcome), `stopWinsSettles = 1`; the stop section places the registered `closedItem`, and the
late timer's one-shot commit refuses, so `lateAdds = 1` (no second settlement, no lane entry) and
`laneResidue = 0`. The late timer never takes a path that calls a late `ownerStopPush` and then silently returns
`pure ()`.

**Group-result delivery.** The route must return the group's settled outcome, not `no result`. The group
driver's `done` executes **on the finishing carrier** and must resolve the result through **its own
`ctx.resume`** — the local continuation route — not through `ctx.worker?`/`pinnedOwnerPush` and not through the
shared `sharedPush`. The finishing-carrier invariant is what makes that safe: the carrier that finishes the
program is the one whose running step holds the local route, so the resolution is a local delivery that a stop
cannot refuse or strand. The driver contract is wait → wake → re-check → drain: the wake reaches the driver, the
re-check observes the settled result, and the carrier drain completes before the group returns. A publication
that goes through the shared route or an owner-only pinned push from this site can be refused or delayed by the
stop and leave the driver returning `no result`; that is the failure this scenario's `routeOutcome = ok`
assertion names, and the assertion itself is unchanged.

**Cancel-retire order.** When `watchCancel` returns `none` — the token was already cancelled before the sleep
could arm — the sleep cancels and retires its pre-registered owner-stop hook before returning, so a sleep that
never arms or parks leaves no registration behind and a later close has nothing to place. The public fixture
cannot pre-set a pinned child's cancel token before its first step (`Pinned.cancel` enqueues after the child's
own first item, and the handle exposes no token), so this subcase (`SD12N`) is selectable but answers the setup
error naming that scheduling gap rather than an assertion result.

## SD13 — a registration after the close is answered none

**Actor.** A client using the public owner-stop capability.

**Boundary.** `Sched.Executor.ownerStop`, `OwnerStop.register`, `OwnerStop.commit`, `stop`, `Snapshot.pinned`.

**Given.** One registration before the close.

**When.** The registration is made, the executor is stopped, then a second registration and a commit with the
first registration's id are issued.

**Then.** The pre-close registration is placed by the stop (`laneAfterStop = 1`); the post-close registration is
answered `none` and mutates no lane; the commit with the taken id is refused and mutates no lane.

## SD14 — a settlement lands only on its registered owner's lane

Two registrations, one for each of two workers, are placed by the close: worker `0`'s lane holds exactly `11`
and worker `1`'s lane holds exactly `22`, so neither lane receives the other's settlement.

## SD15 — an ordinary child resolution and a close-race settlement

The body first awaits a child that completes normally (`control = 42`), then awaits a pending child when the
executor closes: the control returns its value, and the pending await settles closed exactly once on the owner's
carrier with no residue.

## SD16 — a refused connect close settles an unpolled owner result

A refused connect's close carries an owner-keyed result for a caller that is never polled again; the
pre-registered close settlement must reach the owner's lane and settle the parent once, and the refused child
callback must not claim or cancel it. The fixture cannot place a live refused connect completion from the public
boundary, so the selector answers that gap as a setup error.

## SD17 — a foreign completion after the drain adds nothing

**Actor.** A pinned connection body asleep on a recording clock, plus a foreign completion fired by the caller
after the close.

**Boundary.** The same public route as SD11, with the clock's recorded fire action invoked by the caller after
the route returned.

**Given.** A sleep whose timer the caller can fire.

**When.** The body arms the sleep and signals; the caller stops the executor and awaits the route; then it fires
the recorded timer.

**Then.** The close settles the sleep closed exactly once on the owner's carrier; the late foreign completion
neither delivers a second settlement nor appends to the lane (`laneResidue = 0`), and the route returned a clean
outcome.

## SD20 — the service-affinity fence refuses after a stop

**Actor.** A service integrator driving the public `controls` executable's service-affinity selector.

**Boundary.** `nix develop -c bash tests/service-affinity-contract.sh SA1` (run through this runner as
`nix develop -c bash tests/stop-drain-contract.sh SD20`, which delegates to that focused selector).

**Given.** The service-affinity fixture's two-carrier setup, with the handler's carrier held behind the pinned
hold item and the driver about to fence the shared route.

**When.** The driver calls `stop` before the fence push, then releases `blockerRelease` and the remaining gates
before the carriers are stopped and joined.

**Then.** The fence push answers `.error` (the typed admission refusal); the held carrier is released and the
fixture's gates are signalled before the carrier stop/join, so the invocation returns without a hang and without
leaving the hold item waiting on a release that never comes. On a tree without the typed admission the Control
mode is a setup failure, never an assertion result.

## SD19 — the generic after-stop `Join.deliver` case (not covered)

The generic `Join.deliver` is unchanged in this work. This contract makes **no promise about generic `Join`
behaviour**: a resolve issued after the owner's admission has closed is not asserted here, and the fixture does
not imply that the generic delivery path was altered.

The selected settlements are the connection's own `ConnImpl.joinPush` and producer-cell path (SD10), and the
pinned `Pinned.await` / `Pinned.sleep` capabilities (SD11/SD12), which carry the typed admission or an
owner-keyed registration. For `joinPush`, delivery runs only through `Delivery.stopCap`: a route with the close
capability whose stop has already published refuses the register and returns the designated closed error with no
append and no duplicate; a route with no step or route capability returns the operation's own error before any
register or native submission, with no raw append. No synthetic-live route stands in for either real pinned
route, and no raw `d.ownerPush`/`d.foreignPush` push remains.

The fixture can reach the generic after-stop case only by resolving after `stop`, and whether the settlement item
is drained before the carrier's exit drain is a race with no public gate between the admission closure and that
drain; an unresolved waiter would be observable only by bounding the wait. The selector therefore answers that
scheduling gap as a setup error, and the generic boundary is recorded as not covered rather than asserted.

## SD21 — an equal numeric worker index on another executor is a different owner

**Actor.** A client holding two opaque `OwnerStop` capabilities minted for worker index `0` of two distinct
executors.

**Boundary.** `Sched.Executor.ownerStop`, `OwnerStop.same`, `OwnerStop.register`, `OwnerStop.commit`, `stop`,
and the public `Snapshot.pinned` lanes.

**Given.** Two metered executors, each with one worker; `cap1` is minted for executor 1's worker `0` and `cap2`
for executor 2's worker `0`, so the numeric indices are equal but the capabilities bind different executor
tokens.

**When.** `OwnerStop.same cap1 cap2` is read; an item is registered through `cap1` and committed through
`cap2`; the lane is sampled; the same registration is then committed through `cap1`; a second registration is
made through `cap1`; executor 1 is stopped; both lanes are sampled.

**Then.** `sameIndex = 1` but `sameOwner = 0`: equal numeric indices are not the same owner. The foreign commit
is `refused` with no lane mutation (`laneAfterForeign = 0`), while the owning commit is `accepted` and places one
item; after the stop the owner's lane holds the committed item and the still-registered one (`laneAfterStop = 2`)
and the other executor's lane is empty. A same-index cross-executor commit therefore takes the foreign path, not
the no-wake owner commit.

**Availability.** This is capability-level identity and lane coverage: capability identities, the `same`
comparison, admits/refusals and lane contents are all public. It is **not** an exercise of
`ConnImpl.settlementCommit`'s private route-selection branch: that choice has no public staging seam, because a
foreign completion cannot be injected into a live connection from the public surface. On a tree without the
opaque capability or `same`, this scenario is a setup failure, never an assertion result.

## SD18T — a parked TCP follower settles through the close arbitration

**Actor.** A real loopback `PinnedClient` on a caller-owned carrier loop, with two of its own closes queued.

**Boundary.** `Runtime.withCarrierLoop`, `Runtime.runOn`, `PinnedClient.connect`, `PinnedClient.close`, the
executor's `submit`/`spawn` and `stop`, and the public `Net.Error` outcome of each close.

**Given.** One metered executor with one worker and a local listener whose peer holds two connections. In one
step the program places every queue item before any is taken: `closeA` on the ring, the gate on the ring, and
`closeB` in the LIFO slot. The worker then processes `closeB` (leader), `closeA` (follower), and the gate last,
so the stop the gate performs happens after all three items are placed and after both closes have parked.

**When.** The ungated pair uses a no-op gate: both closes are produced on a live executor. The gated pair uses a
gate that calls `stop`; each close's outcome is read from the caller's own cells after `runOn` returns.

**Then.** The ungated pair reports `ungatedA = ok` and `ungatedB = ok`. In the gated pair both closes report a
`Net.Error` (`error:closed`): the follower's registered closed settlement wins if the stop takes the registration
first, and the leader's refused completion settles closed on its owner's lane, so neither close returns `ok`
after the stop. Each close's completion releases the fixture's barrier on its own owner-local route
(`ctx.resume`), which carries no admission gate and is taken by the still-driving caller loop after the close;
the fixture never uses a shared push after the stop.

**Capability and role-order reasoning, not staged by this fixture.** A pinned close classifies its caller as
leader, follower or done before it parks; the direct-`k` closed item exists only in the follower branch, after
that classification and before the park, while the other branches either route `k` through the one-shot commit
or install nothing. A cancel is never relied on to retract a hook the stop has already drained. The orders
stop-before-classify, done and leader, and a leader's task-level-error refusal (clearing `closing`, detaching and
clearing the waiters atomically, leaving `closed = false`, delivering the exact error unless the stop wins
closed, allowing a later retry), are stated as the capability's own arbitration and are pinned by SD18; the
non-stop task-level-error follower is not publicly constructible. This fixture stages only the ungated and gated
close pairs described above.

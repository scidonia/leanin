# Deadline cancellation — behaviour checks

`Runtime.Time.withDeadline` races a computation against a clock's deadline, and the first writer wins. A deadline
that wins cancels the computation through the full `Runtime.Leaf.cancel` protocol: the loser's token is set, its
counted cleanup runs exactly once, and its leaf-seam registrations are retired rather than merely skipped. A
computation that wins retires the deadline's wheel entry eagerly, through the clock's retirement route, so no
cancelled wheel entry is left for the deadline to reap. The operation has two loser classes, stated here and
in its docstring: a mid-leaf loser finishes its leaf and its result is discarded, and a parked loser settles
through its own operation's path with no registration withdrawn.

The checks drive the public `controls` executable and read the events and readings that executable's own client
recorded, so nothing below asserts an internal call, a live clock or an elapsed time.

```sh
nix develop -c bash tests/deadline-cancel-contract.sh DC1
```

Run the same command with `DC2`, `DC3`, `DC4`, `DC5` or `DC6`.

## The fixture

`tests/deadline-cancel-contract.sh` builds `controls` and runs one mode of `lake exe controls`:
`--deadline-cancel-dc1` for DC1, `--deadline-cancel-dc2` for DC2, and likewise through `--deadline-cancel-dc6`
for DC6. Each mode prints exactly one `deadlineCancel|scenario=DCn|...` record and runs nothing else. Every
mode runs one fresh single-carrier executor and one fresh `Runtime.HarnessClock` through
`Runtime.runVirtual`; timers and instants are the harness clock's in-memory numbers rather than wall time.
Completion of an external leaf is staged through an unresolved `IO.Promise` fake resolved by the root where a
scenario resolves it, and DC4 uses an in-process capacity-one open empty `Channel Nat`. No scenario reads a
live clock, sleeps for real, opens a socket, reaches a network service or model, or touches the filesystem.

A failure before the scenario's own assertion — the executable did not run, the library did not build, the
record is absent, repeated or malformed, or the detector's own affirmative control does not hold — is reported
as a setup error with exit 2, separately from a scenario assertion, which exits 1. A bounded wait is never the
scenario's result. Each detector is exercised inside the same invocation: it accepts a well-formed record and
rejects at least eight synthetic near misses built from the record syntax and the expectation, never from the
executable's output. The synthetic near misses supplement the executable's own affirmative control; they do
not stand in for its actual reading.

## DC1 — the deadline wins and the loser's registrations are retired

**Actor.** The `controls` executable running one fresh single-carrier executor, one fresh `HarnessClock`, one
fresh `Hooks` instance, and one event list.

**Boundary.** One invocation of `nix develop -c bash tests/deadline-cancel-contract.sh DC1`, which runs
`lake exe controls --deadline-cancel-dc1` and reads its single record:

```text
deadlineCancel|scenario=DC1|outcome=...|start=...|after=...|afterDetectedWhenPresent=...|sizeWhenLive=...|sizeAfterWin=...|done=...
```

**Given.** One fresh event list and one `recordAfter` action that appends `after` to it. The detector's
affirmative control runs on a separate clean harness clock: a virtual sleep runs the same `recordAfter`, and
the same `List.contains` reads the marker while it is present, reporting `afterDetectedWhenPresent=true`; the
list is then cleared for the losing run. In that run one fresh `Hooks` instance is made. The loser body records
`start`, parks on `Runtime.Leaf.awaitPromiseE hooks p` with `p` an unresolved `IO.Promise (Except IO.Error Unit)`,
and would record `after` when that park completes. The deadline is at virtual instant 10. A child spawned after
the race starts sleeps to virtual instant 2 and records `sizeWhenLive = Runtime.Hooks.size hooks` while the
loser is parked. The root resolves `p` after the race returns, records `sizeAfterWin = Runtime.Hooks.size
hooks`, then sleeps to instant 50 and records `done`.

**When.** The client invokes `Runtime.Time.withDeadline hooks clock 10 loser` at virtual instant 0, waits for the
`Option Unit` result, records the live and post-win registry sizes, resolves `p`, and advances past instant 50.

**Then.** Exactly one record exists with the fields above, bound to this race's result, this loser's recorder,
this registry's sizes and this run's affirmative control:

| field | requirement |
| --- | --- |
| `outcome` | `none` |
| `start` | `true` |
| `after` | `false` |
| `afterDetectedWhenPresent` | `true` |
| `sizeWhenLive` | `1` |
| `sizeAfterWin` | `0` |
| `done` | `true` |

`outcome` is `none` — the deadline won. `start` is `true` and `after` is `false`: the same recorder and the
same `List.contains` that saw the marker in the affirmative control saw the loser begin and saw nothing after
its park completed, because the cancelled step was token-gated. `sizeWhenLive` is `1` — the same
`Runtime.Hooks.size` detector that must see the registration gone saw it while the loser was parked and live.
`sizeAfterWin` is `0` — the loser's registration was retired, not merely skipped by a set-token filter.
`done` is `true` — the root reached its stated later instant.

**Why.** A deadline that wins must stop the computation and remove what its cancelled work registered. If the
registration remains in the registry, a canceled computation's in-flight resources are still counted and
held; the race result `none` alone does not establish that its registrations were retired.

## DC2 — the task wins and the deadline's wheel entry is retired eagerly

**Actor.** The `controls` executable running one fresh single-carrier executor and one fresh `HarnessClock`.

**Boundary.** One invocation of `nix develop -c bash tests/deadline-cancel-contract.sh DC2`, which runs
`lake exe controls --deadline-cancel-dc2` and reads its single record:

```text
deadlineCancel|scenario=DC2|outcome=...|winnerValue=...|pendingWhenArmed=...|pendingAfterWin=...|done=...
```

**Given.** One fresh `HarnessClock` and a winner body that records a value into its own reference, sleeps to
virtual instant 2, and returns that recorded value `41`. The deadline is at instant 10. The root starts the
race, lets its arms and the winner's sleep arm, then reads `pendingWhenArmed = HarnessClock.pending` before
awaiting the race: both the winner's sleep marker and the deadline marker are armed, so the expected reading is
`2`. After the race returns, the root records the result, reads `pendingAfterWin = HarnessClock.pending` before
any further advance, then sleeps past instant 10 and records `done`.

**When.** The client invokes `Runtime.Time.withDeadline hooks clock 10 winner` at virtual instant 0, waits for the
`Option Nat` result, and reads `HarnessClock.pending` while armed and immediately after the win.

**Then.** Exactly one record exists with the fields above:

| field | requirement |
| --- | --- |
| `outcome` | `some:` followed by the record's own `winnerValue` field |
| `winnerValue` | `41` |
| `pendingWhenArmed` | `2` |
| `pendingAfterWin` | `0` |
| `done` | `true` |

`winnerValue` is the value the winner body itself recorded, and `outcome` is bound to that field rather than
to a detached literal. `pendingWhenArmed` is `2` — the affirmative control: the same reader saw the deadline
marker and the winner's sleep marker while both were armed. `pendingAfterWin` is `0` — the winning computation
retired the deadline's wheel entry eagerly, before any later advance, rather than leaving a cancelled entry for
the sweep. `done` is `true`.

**Why.** A losing timer that is only marked cancelled still occupies the clock's wheel until its deadline.
A deadline race whose task wins should retire the timer immediately so the wheel carries no abandoned entry for
the rest of the interval.

## DC3 — loser cancellation runs the body's cleanup path exactly once

**Actor.** The `controls` executable running one fresh single-carrier executor and one fresh `HarnessClock`.

**Boundary.** One invocation of `nix develop -c bash tests/deadline-cancel-contract.sh DC3`, which runs
`lake exe controls --deadline-cancel-dc3` and reads its single record:

```text
deadlineCancel|scenario=DC3|outcome=...|finCount=...|sizeBeforeFin=...|sizeAfterFin=...
```

**Given.** A loser body wrapped in `Task.Async.«finally»`: the body records nothing before parking on
`Runtime.Leaf.awaitPromiseE hooks p` with `p` unresolved, and its finalizer parks on a second promise `q`, records
`fin` when it runs, and resolves `p` to signal that the finalizer body has recorded its count. The deadline is
at virtual instant 10. After the race returns `none`, the root records `sizeBeforeFin = Runtime.Hooks.size
hooks` while the finalizer is still parked, resolves `q`, awaits the finalizer's own completion signal through
`p` (so the count is read only after the finalizer ran and the handle settled), then advances past instant 30
and records `finCount` and `sizeAfterFin = Runtime.Hooks.size hooks`.

**When.** The client invokes `Runtime.Time.withDeadline hooks clock 10 loser` at virtual instant 0, waits for the
`Option Unit` result, releases the finalizer's gate, waits for its completion signal, advances past instant
30, and reads the cleanup count and registry sizes before and after the finalizer completes.

**Then.** Exactly one record exists with the fields above:

| field | requirement |
| --- | --- |
| `outcome` | `none` |
| `finCount` | `1` |
| `sizeBeforeFin` | `1` |
| `sizeAfterFin` | `0` |

`outcome` is `none` — the deadline won. `finCount` is exactly `1` — the counted cleanup ran the finalizer
once, not zero times and not twice. `sizeBeforeFin` is `1` and `sizeAfterFin` is `0` — the cancellation's
retirement arrived only after the parked finalizer completed, and then removed the registration.

**Why.** Cancellation of a computation with cleanup must run that cleanup once and only once, and its
registry retirement must not race ahead of a finalizer that is still parked. A double finalizer corrupts
resource accounting, and a registration that survives cancellation leaks.

## DC4 — a parked loser settles through its own path and nothing is withdrawn

**Actor.** The `controls` executable running one fresh single-carrier executor, one fresh `HarnessClock`, one
fresh `Hooks` instance, and one capacity-one open empty `Channel Nat`.

**Boundary.** One invocation of `nix develop -c bash tests/deadline-cancel-contract.sh DC4`, which runs
`lake exe controls --deadline-cancel-dc4` and reads its single record:

```text
deadlineCancel|scenario=DC4|outcome=...|start=...|channelAfter=...|postRecv=...
```

**Given.** The loser body records `start`, runs `LeanIn.Task.Sync.Channel.recv ch` on the capacity-one open
empty channel in a spawned child computation and parks awaiting that child, and would record a post-receive
marker only after that join delivered. The child's receive holds its own cancellation token, so the receive
registration is not withdrawn when the loser's token is set and its retry still consumes a later message,
while the loser's resumed step after the join is token-gated. The deadline is at virtual instant 10. After the
race returns `none`, the root calls `trySend ch 41`, yields on the harness clock so the still-parked receive's
retry can run, then calls `tryRecv ch` and records `channelAfter`; it records `postRecv = true` only if the
loser recorded its post-receive marker.

**When.** The client invokes `Runtime.Time.withDeadline hooks clock 10 loser` at virtual instant 0, waits for the
`Option Unit` result, sends `41` to the channel, yields, and reads the channel and the loser's recorder.

**Then.** Exactly one record exists with the fields above:

| field | requirement |
| --- | --- |
| `outcome` | `none` |
| `start` | `true` |
| `channelAfter` | `empty` |
| `postRecv` | `false` |

`outcome` is `none` — the deadline won. `start` is `true` — the same recorder that must not see a post-receive
marker saw the loser begin. `channelAfter` is `empty` — the message sent after the deadline won was consumed
by the still-parked receive's retry, so nothing was withdrawn and `tryRecv` found the channel empty; a
`value:41` reading is the near miss in which the waiter's retry was skipped and the message stayed queued.
`postRecv` is `false` — the loser's resumed step after its join was token-gated, so its post-receive marker
never ran.

**Why.** Cancelling a computation parked on an operation that does not withdraw its wait must not silently
remove the operation's registration: a later completion is still consumed by that operation's own path, while
the cancelled computation's step is skipped. Removing the waiter would leave the message for someone else and
break the documented cancellation behaviour.

## DC5 — a mid-leaf loser finishes and its result is discarded

**Actor.** The `controls` executable running one fresh single-carrier executor, one fresh `HarnessClock` and
one fresh `Hooks` instance.

**Boundary.** One invocation of `nix develop -c bash tests/deadline-cancel-contract.sh DC5`, which runs
`lake exe controls --deadline-cancel-dc5` and reads its single record:

```text
deadlineCancel|scenario=DC5|outcome=...|start=...|leafRan=...|postLeaf=...|done=...
```

**Given.** The loser body records `start`, parks on `Runtime.Leaf.awaitTaskE hooks t`, and would record a post-leaf
marker only if that park delivered. `t` is a stock `IO.asTask` leaf gated on a promise `g`; after `g`
resolves the leaf records `leafRan` in its own body and completes. The deadline is at virtual instant 10. After
the race returns `none`, the root resolves `g`, waits for the leaf to finish, sleeps past the leaf's wake,
records the loser's events and `done`.

**When.** The client invokes `Runtime.Time.withDeadline hooks clock 10 loser` at virtual instant 0, waits for the
`Option Unit` result, resolves the leaf's gate, joins the leaf, advances past its wake, and reads the
recorder.

**Then.** Exactly one record exists with the fields above:

| field | requirement |
| --- | --- |
| `outcome` | `none` |
| `start` | `true` |
| `leafRan` | `true` |
| `postLeaf` | `false` |
| `done` | `true` |

`outcome` is `none` — the deadline won. `start` is `true`. `leafRan` is `true` — the mid-leaf loser's leaf was
not interrupted and ran to completion, with its own recorder showing it. `postLeaf` is `false` — the resumed
step after the leaf is token-gated, so the leaf's result is discarded. `done` is `true` — the delivered
completion did not hang or leak the enqueue.

**Why.** A leaf operation already submitted when a deadline wins may finish on its own; the cancellation
promise is that its result is discarded and never resumes the cancelled computation, while the leaf itself
is allowed to complete.

## DC6 — the deadline race composes inside a spawned body

**Actor.** The `controls` executable running one fresh single-carrier executor and one fresh `HarnessClock`.

**Boundary.** One invocation of `nix develop -c bash tests/deadline-cancel-contract.sh DC6`, which runs
`lake exe controls --deadline-cancel-dc6` and reads its single record:

```text
deadlineCancel|scenario=DC6|childOutcome=...|childStart=...|rootBefore=...|rootAfter=...
```

**Given.** The root records `rootBefore`, spawns a child through `Task.Async.spawn`, and joins it. The child
records `childStart`, runs `Runtime.Time.withDeadline hooks clock 10 loser` where the loser sleeps to virtual
instant 30, then suspends once more on a short sleep after the race returns (so the race outcome is live
across a second suspension) and returns that race outcome. The root records `rootAfter` after the join.

**When.** The client runs the child as a spawned computation at virtual instant 0, joins it, and records the
child's delivered outcome and both actors' start/after markers.

**Then.** Exactly one record exists with the fields above:

| field | requirement |
| --- | --- |
| `childOutcome` | `none` |
| `childStart` | `true` |
| `rootBefore` | `true` |
| `rootAfter` | `true` |

`childOutcome` is `none` — the child's own race result, delivered through the join rather than a value from
elsewhere. `childStart` is `true`, and `rootBefore` and `rootAfter` are `true` — the root began, spawned the
child, and continued after joining it.

**Why.** A deadline race is usable in a serving body only if it composes inside a spawned computation: the
race result must survive a further suspension and arrive through the join while the root continues. A
near-miss binding `childOutcome` to a value other than the child's delivered outcome is rejected.

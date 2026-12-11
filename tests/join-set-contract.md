# JoinSet contract

A join set is a group of spawned computations awaited as a set and drained. `spawn` starts a member with the
ordinary `Async.spawn`, registers its handle and returns an `EAsync` yielding that handle; `joinNext` waits for
one settled member, `tryJoinNext` polls for one and never waits, `joinAll` returns the results of every
remaining member, `abortAll`, on the normal path, requests cancellation of every member of its snapshot and
returns once each request is issued, and `shutdown` closes the set, takes its membership under the same lock,
and on the normal path then cancels and waits until every taken member has settled. A member's failure is a
value:
`joinNext`, `tryJoinNext` and `joinAll` return the member's own `Except`, nothing cancels a sibling when a
member fails, and nothing turns a member's failure into the set's failure. Fail-fast is a caller's loop, not a
method of the set.

After `shutdown` returns the set is closed and cannot be reused: `spawn` returns the typed `.error` result in
its `EAsync IO.Error` — a value in the `Except` channel, not a throw — and no member starts; `joinNext` and
`tryJoinNext` return `none`, `joinAll` returns `[]`, and a second `shutdown` returns normally. The closed
spawn's record field is `spawnAfterClose=<tag>[:<diagnostic>]`: JS6 asserts its `error` tag, and a suffix is
the product's own diagnostic text, recorded but not asserted; no other scenario binds it. Registration and the
close-and-take happen under the same lock, so a `spawn` and a `shutdown`'s close are totally ordered at the
source; that shared-lock ordering is an implementation fact, not a promised outcome here. The claims contracted
here are sequential: a `shutdown` drains the membership it took, and a `spawn` issued after `shutdown`
returned is rejected. No scenario here races a `spawn` against a `shutdown`, so none asserts which side of an
interleaving wins.

`joinAll` returns its results in spawn order. `joinNext` and `tryJoinNext` return one settled member; when
several members are ready at the same time the one returned depends on scheduling and membership order, and no
relative order among them is promised. No scenario here asserts an order among members that are ready together.

## Interface boundary

`JoinSet α` is an opaque handle. Its representation — the membership list and the lock over it — is private, so
nothing here can construct a set, pattern-match one, or read or write its state. Every scenario interacts with
a set only through the public operations named above (`new`, `spawn`, `joinNext`, `tryJoinNext`, `joinAll`,
`abortAll`, `shutdown`), observes members through the public task handles those operations return, and reads a
member's outcome from the handle rather than from the set. No scenario inspects scheduler state, a private
field, or a test-only hook.

The member handles a set holds use fresh cancellation tokens: a parent's cancellation does not reach a member,
and a member's result settles its handle. `abortAll` is a request: a cancelled member's cell settles only when
its registered cleanup reaches terminal, so `abortAll` alone does not say that cleanup finished. `shutdown`
closes the set, takes the membership under that same lock, and on the normal path returns only after every
taken member's handle has resolved. Behavior when a cancellation request itself fails — a `Task.cancel` that
throws synchronously, say — is not part of this contract: it promises nothing about what the caller of
`abortAll` or `shutdown` then observes, whether the remaining members are attempted, or any ordering or
grouping among member failures. A failure that surfaces later from asynchronous finalizer or cleanup work is
outside it too. The closed state is observable only through the public operations' outcomes, never by reading
the lock or the membership.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/join-set-contract.sh JS1
nix develop -c bash tests/join-set-contract.sh JS2
nix develop -c bash tests/join-set-contract.sh JS3
nix develop -c bash tests/join-set-contract.sh JS4
nix develop -c bash tests/join-set-contract.sh JS5
nix develop -c bash tests/join-set-contract.sh JS6
```

`PARSER` is a self-test of the cleanup-count reader alone: it runs no control, and requires
`cleanupCounts=1,1,` for two members to be a setup condition — the trailing comma names a third, empty entry —
while `1,1` passes as one reading per member.

The selector names the scenario; no argument selects `JS1`. The driver runs the public `controls` executable in
its `--join-set <scenario>` record mode and reads its single `record:joinset|case=<scenario>|` record from
stdout, binding each assertion to the record's own named field. It adds no test-only seam. The control reports
observations: once it has produced its scenario record it exits successfully, and every claim about those
observations is asserted here, at its own named assertion. An outcome that does not hold therefore fails the
selected scenario's `Then` (exit `1`); only a missing or malformed record, a non-running executable, or a
watchdog expiry is a setup condition (exit `2`). No scenario reaches a network service, a language model or a
live clock: every gate is a local promise, and a member that must stay pending is held by an unresolved one.

Exit status: `0` the selected scenario's `Then` holds; `1` the selected scenario's own `Then` does not hold;
`2` a setup condition before the assertion — the executable did not run or did not print its baseline header, a
required scenario record or named field is absent, an invocation exceeded its watchdog, or the selector is
unknown.

Every invocation runs under an external `timeout`. The bound exists to turn a hang into a report, not to assert
anything about a clock. If it expires, the driver exits `2` and prints `setup timeout, last stage: <name>`,
using the `<name>` of the last stage marker the control flushed before it was stopped. A process killed
mid-await cannot emit a partial final record, so only its last flushed stage is available; a bounded wait is
never counted as a `Then` that failed or a `Then` that held. The gated scenarios flush `stage=gated` — and JS5
its `recipeGated` and `finalGated` — only after every member has acknowledged startup and is parked at its
gate, so a timeout whose last stage is `gated` means the stall happened after the gates, while output that ends
before that marker means the stall is in reaching them. JS6 gates its member but flushes no stage marker. Once a
record is printed, every claim about it belongs to this driver, including JS2 and JS5: the control reports
observations and exits successfully, and the named shell assertion decides.

## Output grammar

The control writes three kinds of line, and only the first is a record:

- **Record.** Exactly `record:joinset|case=<scenario>|<key>=<value>|...`: one line, fields joined by `|` with
  no trailing `|`, each value free of `|` and of a newline, and each `<key>` present exactly once. It is
  printed last, after every observation it names has been taken, and it is the only line the driver selects:
  `grep "^record:joinset|case=<scenario>|"`, then the defensive `|stage=`, `|failed=` and `|setupError=`
  filters. Zero records, or more than one, is a setup condition (`2`), never a `Then` that failed or held.
- **Stage marker.** Exactly `joinset|case=<scenario>|stage=<name>`, with `<name>` matching
  `[A-Za-z][A-Za-z0-9]*`, flushed when the control reaches the named stage. It is progress, not an assertion,
  and it is never selected as a record. JS2 flushes `gated`, `scopeExited`, `flagsRead`, `gatesReleased`,
  `joinNextTaken` and `drained`; JS5 flushes `recipeGated`, `recipeReleased`, `recipeDrained`, `recipeRead`,
  `finalGated`, `finalPending`, `finalDrained` and `finalRead`.
- **Failure marker.** Exactly `joinset|case=<scenario>|failed=<text>` when the control could not complete the
  scenario, or `joinset|case=<scenario>|setupError=<text>` when a prerequisite of the control was missing.
  Neither is a record — no `Then` was observed — so the driver reports setup (`2`) and prints the marker,
  never a red or a pass.

A marker line that ever carried the record prefix is still rejected: the marker fields are filtered from the
selected lines as defence in depth, so a `stage=`, `failed=` or `setupError=` field can never be bound as the
scenario's record.

## JS1 — an empty set reports the empty state, then each gated member is joined exactly once

**Actor.** A driver of a `JoinSet Nat`.

**Boundary.** `nix develop -c bash tests/join-set-contract.sh JS1`, which invokes
`lake exe controls --join-set JS1`.

**Given.** Four fresh sets. The first is a dedicated empty set used only for the empty-set operations. The
second is a separate fresh set into which three members are spawned, each behind its own gate and each with a
saved handle: the first returns `10`, the second fails with `IO.Error.userError "member-1"`, the third returns
`30`. The third is a separate one-member set into which one member is spawned behind its own gate, with a saved
handle, and returns `40`. The fourth is a separate one-member set into which one member is spawned behind its
own gate, with a saved handle, and returns `41`. Each member signals that it started, and each is released by
resolving its own gate.

**When.** On the dedicated empty set the driver calls `tryJoinNext`, `joinNext`, `joinAll`, `abortAll` and
`shutdown` in that order; no member is ever spawned into that set. On the separate gated set, `tryJoinNext` is
polled once before any release and reports the still-pending set. Then, for each member in spawn order, the
driver releases exactly that member's gate, publicly awaits that member's saved handle, and then calls
`joinNext` once — three times in all — and calls `joinNext` once more on the emptied set. On the separate
one-member set, the driver releases that member's gate, publicly awaits the saved handle so the member's
settlement is certain, then calls `tryJoinNext` once and saves what it returned, calls `tryJoinNext` a second
time and saves that, and calls `shutdown` on the emptied set. On the fourth one-member set, the driver releases
that member's gate, publicly awaits the saved handle so the member's settlement is certain, calls `joinAll`
once, and shuts that set down.

**Then.** The empty-set operations on the dedicated set report the empty state: `emptyTry=none`,
`emptyJoin=none`, `emptyAll=[]`, `emptyAbort=ok` — the `abortAll` called while the set is open returns with no
members to request — and `emptyShutdown=yes` — the following `shutdown` returns while closing the set.
Polling and waiting report nothing and `joinAll` returns the empty list. The separate, freshly settled
one-member set is read through the same operation in the same run, so `nonEmptyAll=ok:41` records that `joinAll`
reports a member's own value when a member is present; the empty list is a property of the dedicated empty set,
not of an operation that can only return nothing. The record is
`members=3|before=none|first=ok:10|second=err:member-1|third=ok:30|rest=none|emptyTry=none|emptyJoin=none|emptyAll=[]|nonEmptyAll=ok:41|emptyShutdown=yes|emptyAbort=ok|trySettled=some:ok:40|tryAfterSettled=none`:
the poll before any release reports nothing; each released member is reported exactly once, identified by the
gate released before its join; the failing member's `IO.Error` stays attached to its own result and is not
attached to a sibling; the sibling released after it still returns its own success; and the final
`joinNext` reports nothing, so the gated set is empty after every member has been joined. On the separate
one-member set, `trySettled=some:ok:40` records the single settled member's own success — `some`, not `none`,
so a member that has already settled is offered without waiting — and `tryAfterSettled=none` records that the
second poll reports nothing because the settled member was consumed. That set has exactly one completed
member, and the scenario makes no order or identity claim among members that settle together. Because exactly one
gate is released, and that member's saved handle is awaited, before each join, the record identifies the
member by its release and the join cannot race settlement; it asserts no order among members that were ready
together.

**Why.** A set's empty state must report nothing rather than wait, a settled member must be offered by
`tryJoinNext` exactly once rather than reported as absent or retained, and a join must return each member's
value once, with the member's own failure and with siblings unaffected.

## JS2 — cancelling through `Scope.onExit` is a request, and `shutdown` drains it

**Actor.** A driver that registers a scope's exit action as a set's cancellation.

**Boundary.** `nix develop -c bash tests/join-set-contract.sh JS2`, which invokes
`lake exe controls --join-set JS2`.

**Given.** A scope and a fresh set. The driver registers `Scope.onExit scope (JoinSet.abortAll set)` before
spawning. Two members are spawned behind their own gates, each returning a distinct value, each wrapped in an
`Async.finally` that increments that member's own cleanup counter. Both signal that they started and then park
on their gates, so both are still pending when the scope exits. The two spawned handles are saved.

**When.** The driver exits the scope, captures each saved handle's public `Task.Cancel.isSet` into the record,
unconditionally resolves both gates, calls `JoinSet.joinNext` exactly once on the set and saves its result
without asserting it, calls `JoinSet.shutdown` on the set, and then awaits both saved handles. The record is
written only after the shutdown returned and both handles were awaited.

**Then.** The record is
`members=2|handleIds=<two ids>|cancelled=true,true|joinNext=error|joinNextValue=error:<message>|results=error,error|cleanupCounts=1,1|shutdown=yes`.
`handleIds` are the two saved handles' public token ids in spawn order, recorded for diagnosis; the shell binds
their count but never an identity, because which parked member `joinNext` returns is scheduling-dependent. The
`cancelled` list is read from the two saved handles and both tokens are set by the exit action while the members
were still parked; because the flags are captured before any gate is released, no member can have finished on its
own when they are read. The single join after the release reports neither `none` — which would mean the
cancellation request removed the member instead of leaving it joinable — nor a member's own success `ok`; its tag
is `error`, and `joinNextValue` carries the cancellation error that decided it. After the drain, each saved
handle has settled with an error, and `cleanupCounts` lists each member's own cleanup counter in spawn order,
one entry per member, every entry exactly `1`, so each member's counted cleanup ran exactly once. A total that
merely equalled the member count could not show this: one member cleaning up twice while another did not clean
up at all would produce the same total, so the claim is made per member. The gates are released unconditionally
before `shutdown` is awaited, so no member's wait can outlive the scenario.

**Why.** `abortAll` registered on a scope's exit must reach every member from the exiting thread, must leave
the member joinable rather than removing it, and `shutdown` must turn the request into settled error handles
with completed cleanup.

## JS3 — `shutdown` returns only after each member's cleanup has run

**Actor.** A driver draining a set after a cancellation request.

**Boundary.** `nix develop -c bash tests/join-set-contract.sh JS3`, which invokes
`lake exe controls --join-set JS3`.

**Given.** Two members spawned into a set behind their own unresolved gates, each wrapped in an `Async.finally`
that increments that member's own cleanup counter. Both have signalled that they started and are still pending.
No cancellation has been requested.

**When.** The driver calls `JoinSet.shutdown` on the set, and only after it returns reads the per-member cleanup
counters and awaits the two saved handles.

**Then.** The record is `members=2|cleanupCounts=1,1|results=error,error|shutdown=yes`: by the time `shutdown`
returned, `cleanupCounts` listed each member's own cleanup counter in spawn order, one entry per member, and
every entry was already exactly `1`, so each member's counted cleanup had run exactly once inside the call; and
both saved handles had settled with an error rather than a value. The counters are read after the return, never
before, so a shutdown that returned before a member's cleanup ran would show that member's own entry as `0` while
a total of the remaining counters could still have equalled the smaller number of members that had finished.

**Why.** The completion guarantee is the difference between `abortAll` and `shutdown`, and it is observable
only as cleanup already done when `shutdown` returns.

## JS4 — `joinAll` reports spawn order, with each member's own outcome

**Actor.** A driver that awaits a whole set after its members have finished.

**Boundary.** `nix develop -c bash tests/join-set-contract.sh JS4`, which invokes
`lake exe controls --join-set JS4`.

**Given.** Three members spawned in order, each with a saved handle: the first returns `10`, the second fails
with `IO.Error.userError "member-1"`, the third returns `30`. Their gates are released in reverse spawn order —
third, then second, then first — and each release is followed by publicly awaiting that member's saved handle
before the next release, so every member has settled before the next one is released. Before that reverse
release, an independent one-member set is spawned behind its own gate, with a saved handle; its member returns
`41`.

**When.** The driver settles and polls the one-member control set first: it releases that member's gate,
publicly awaits the saved handle, calls `tryJoinNext` once, and shuts the control set down. It then releases
the three gated members in reverse spawn order as described, calls `JoinSet.joinAll` on the three-member set
and polls `tryJoinNext` once on that set.

**Then.** The record is `members=3|results=ok:10,err:member-1,ok:30|remaining=none|tryControl=some:ok:41`.
`tryControl=some:ok:41` records that `tryJoinNext` reports a settled member on a non-empty set in this same run,
so the trailing `remaining=none` is the consumed set's answer rather than a poll that never reports anything.
The results have three entries in spawn order, not in completion order: the first is the first-spawned member's
own success, the second is the failing member's own `IO.Error`, and the third is the third-spawned member's own
success. The failure cancelled no sibling, so both siblings return their own values. The trailing poll reports
nothing, because `joinAll` took every member.

**Why.** A caller that needs a defined order gets spawn order from `joinAll`, and a member's failure stays
that member's value.

## JS5 — the fail-fast recipe and the completion-cleanup finalizer, as two separate compositions

Neither behaviour is a method of the set. JS5 runs the two compositions the documentation gives as two
sub-cases, each with its own members, gates and per-member cleanup counters; one record names both.

### JS5a — the caller's fail-fast loop

**Actor.** A caller that wants to stop its siblings when one member fails.

**Boundary.** `nix develop -c bash tests/join-set-contract.sh JS5`, which invokes
`lake exe controls --join-set JS5` and reads its `JS5` record's recipe fields.

**Given.** Three members spawned into a recipe set: the first fails with an error when released, and the other
two are behind gates that stay unresolved. The first member's gate is released. Each member increments its own
cleanup counter when its counted cleanup runs, and that counter is never amended after the recipe returns.

**When.** The caller loops on `JoinSet.joinNext`. On the first `.error` result it explicitly calls
`JoinSet.abortAll` and then `JoinSet.shutdown`; on a success it would continue the loop. Each member's own
cleanup counter is read immediately after the fail-fast loop returns and before the saved handles are
awaited, so `recipeCleanupCounts` is the snapshot taken at the moment the recipe completed. Awaiting the saved
handles afterwards, and releasing the still-parked gates after those awaits, is cleanup and hygiene and not the
measurement.

**Then.** The recipe fields are
`recipeMembers=3|recipeFirst=error|recipeFailFast=abortAll+shutdown|recipeResults=error,error,error|recipeCleanupCounts=1,1,1`.
The first join returned the failing member's error as a value. The two still-pending siblings were cancelled by
the explicit `abortAll` and drained by the explicit `shutdown`, so all three saved handles — the failing member
and both siblings — report error results, and `recipeCleanupCounts`, snapshotted immediately after the recipe
completed and before those handles were awaited, lists each member's own cleanup counter in spawn order, one
entry per member, every entry exactly `1`, so each member's counted cleanup had already run exactly once by the
time the recipe returned.
The record names the recipe the caller ran, not a built-in fail-fast behaviour of the set.

**Why.** Fail-fast is a composition of public operations; the set itself must not cancel siblings on a member's
failure.

### JS5b — completion cleanup through `Async.finally body (JoinSet.shutdown set)`

**Actor.** A caller that wants the group's cleanup guaranteed even when its own body returns with members
still pending.

**Boundary.** `nix develop -c bash tests/join-set-contract.sh JS5`, which invokes
`lake exe controls --join-set JS5` and reads its `JS5` record's finally fields.

**Given.** A fresh finalizer set with two members behind their own unresolved gates, each wrapped in an
`Async.finally` that increments that member's own cleanup counter. The body spawns them, observes both handles
still pending with both counters still zero, and returns; the body does not call `abortAll` or `shutdown`, so the
group is not drained by the body, and neither counter is amended after the wrapper returns.

**When.** The driver runs `Async.finally body (JoinSet.shutdown set)`. The outer finalizer's `shutdown` is the
only abort and the only drain of that set. Each member's own cleanup counter is read immediately after the
outer `Async.finally` wrapper returns and before the saved handles are awaited, so `finallyCleanupCounts` is the
snapshot taken at the moment the wrapper returned. Awaiting the saved handles afterwards, and releasing the
gates after those awaits, is cleanup and hygiene and not the measurement.

**Then.** The finally fields are
`finallyMembers=2|finallyBodyPending=true|finallyResults=error,error|finallyCleanupCounts=1,1`.
`finallyBodyPending=true` means the body returned with both handles pending and both cleanup counters still
zero, so the body did not drain the group and the outer finalizer was the only drain. `finallyCleanupCounts`,
snapshotted immediately after the wrapper returned and before the saved handles were awaited, is the reading
that establishes that by the time the wrapper returned each member's own cleanup counter appeared in spawn
order, one entry per member, every entry exactly `1`, so the outer `shutdown` had cancelled and drained both
members and each member's counted cleanup had run exactly once. Both saved handles settled with an error.

**Why.** `Async.finally body (JoinSet.shutdown set)` is the documented way to guarantee that a group's cleanup
completes even when the body does not drain it; awaiting the wrapper is what makes that guarantee observable.

## JS6 — a closed set refuses new members and reports the closed state

**Actor.** A caller that keeps using a set after `shutdown` has returned.

**Boundary.** `nix develop -c bash tests/join-set-contract.sh JS6`, which invokes
`lake exe controls --join-set JS6`.

**Given.** A fresh set into which one member is spawned before the close, behind an unresolved gate and wrapped
in an `Async.finally` that increments a shared cleanup count; its handle is saved. It signals that it started
and stays parked, so it is still pending when `shutdown` runs. Three further independent one-member sets are
spawned for pre-close positive controls, each behind its own gate and with a saved handle, returning `41`, `42`
and `43` respectively. Each control set is shut down after its positive read and is never reused. A further
fresh one-member set is spawned as the marker's same-run affirmative control: its member's body completes
immediately and sets the same marker a refused spawn's body would set.

**When.** Before closing the gated set, the driver settles each control set on its own: it releases that
member's gate, publicly awaits the saved handle, calls one operation — `tryJoinNext` on the `41` set,
`joinNext` on the `42` set, `joinAll` on the `43` set — and then shuts that control set down. It next
publicly awaits the probe set's saved member handle, reads the marker that body set as `openBodyRan`, resets
that marker, and shuts the probe set down. The caller then calls `JoinSet.shutdown` once on the gated set
without releasing its gate and reads the cleanup count as it returns, then publicly awaits the saved handle.
Sequentially on the closed set, it attempts a `spawn` whose body would complete immediately and set a marker
if it ran — the sequential rejection checks the closed flag and fails before anything starts — and then calls
`tryJoinNext`, `joinNext`, `joinAll` and `shutdown` a second time. No call races another.

**Then.** The record is
`record:joinset|case=JS6|tryControl=some:ok:41|joinControl=some:ok:42|allControl=ok:43|members=1|cleanupAtShutdown=1|shutdown=yes|result=error|spawnAfterClose=error:<diagnostic>|openBodyRan=true|closedBodyRan=false|tryJoinNext=none|joinNext=none|joinAll=[]|secondShutdown=yes`.
`tryControl=some:ok:41`, `joinControl=some:ok:42` and `allControl=ok:43` are the same run's positives: each of
the three operations reports a settled member on a non-empty control set before the close, so the closed set's
`none`, `none` and `[]` are closed-state answers rather than detectors that never report anything. Each control
set is independent of the gated set and is shut down after its read; no control set is reused after the close.
`cleanupAtShutdown` is read immediately after the first `shutdown` returned and equals the member count, so the
close-and-take drained the membership it took. `result` is the saved handle, publicly awaited after that
return, and it has settled with an error because the member was cancelled rather than left pending. The
refused `spawn` returns the typed `.error` result in its `EAsync IO.Error`; `spawnAfterClose` follows the
`<tag>[:<diagnostic>]` grammar, and the `Then` asserts only the `error` tag, treating the suffix as the
product's non-asserted diagnostic. `openBodyRan` is the same marker's same-run affirmative control: the probe
set's member body ran and set it, the control read it as `true`, and then reset it, so the marker is shown to
report `true` when a body known to run executes in this run. After the reset, the body of the refused spawn —
which would set that same marker — never runs, so `closedBodyRan` is `false`: the refusal happened before the
body started, and that absence is backed by both the positive and the absence itself, which the `error` tag
alone cannot show.
`tryJoinNext` and `joinNext` report `none`, `joinAll` returns `[]`, and the second `shutdown` returns
normally.

**Why.** Closing is a state transition, not merely a drain: a caller that still holds the handle must observe
a set that refuses new members and whose remaining operations return their closed-set answers rather than
waiting, failing differently, or admitting a member.

## Deliberate cuts

Two deliberate cuts calibrate these scenarios. Each is applied once in its own disposable copy of the
repository, and the named scenarios are run there; no cut is made in the working tree, and none edits a
scenario or this directory's runner files. The shell neither creates, edits nor runs a copy: a cut is observed
by the same focused command in the copy's root.

- **Post-close spawn rejection.** Disabling the closed-state refusal in `JoinSet.spawn` — so that a post-close
  `spawn` registers a member instead of returning the typed `.error` result — must fail JS6's closed-spawn
  `Then`: `spawnAfterClose` no longer reports the `error` tag.
- **`abortAll` as a no-op.** Making `JoinSet.abortAll` return without touching the membership must fail JS2's
  cancellation `Then`: the `cancelled` flags are not both `true`, and the saved `joinNext` does not report
  `.error`.

Under either cut every other scenario, and the `SC15` and `CF-drain` controls, must remain baseline-equivalent
to its unmutated run. A cut no scenario reaches is inert, and a cut that changes another control's outcome is
a regression of that control: neither is a red for the scenario it was meant to calibrate, and both are
reported rather than counted.

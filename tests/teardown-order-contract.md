# Pinned-group teardown order contract

A live executor that owns a carrier loop serving a pinned group listener has a required teardown order:
stop the owning executor first through `Sched.Executor.stop` (or `Carriers.stop`), and only then call
`Runtime.Io.stop`. Calling `Runtime.Io.stop` while the owning executor is still live and a carrier loop it
started still carries an active pinned-group listener or a parked pinned-group accept is refused before any
mutation. The refusal is a catchable `IO.Error.userError` with the fixed message:

```text
Runtime.Io.stop: an executor-owned carrier loop still has an active pinned-group listener or parked pinned-group accept and its owning executor has not stopped; stop the owning executor first with Sched.Executor.stop (or Carriers.stop), then call Runtime.Io.stop; pinned-group teardown order: executor.stop then Io.stop
```

The message names the attempted operation (`Runtime.Io.stop`), the observed state (an executor-owned carrier
loop with an active pinned-group listener or parked pinned-group accept whose owning executor has not stopped),
and the supported remedy (`Sched.Executor.stop` or `Carriers.stop`, then `Runtime.Io.stop`; `executor.stop`
then `Io.stop`). The refusal performs no default-context guard or abort, no timer or parked-operation
settlement, no carrier-loop abort and no native loop teardown, so the caller observes the executor as not
stopping and can stop the executor and retry `Runtime.Io.stop` successfully.

## Running

From the repository root, through the pinned dev shell, after building the `controls` executable once:

```bash
nix develop -c lake build controls
nix develop -c bash tests/teardown-order-contract.sh TO1
```

The selector names the scenario; a missing or unknown selector is a setup error. The fixture compiles a
temporary native Lean caller against this checkout's build output and runs it twice as two separate caller
processes, one for the wrong-order leg and one for the supported-order leg. Each process starts one public
pinned group route on a fresh one-worker executor at an ephemeral loopback address, admits one handler through
one same-host loopback client connection, reports the body-entered stage, performs its measured teardown call,
and prints one scenario record.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | both legs' `Then` hold |
| 1 | the scenario's own `Then` failed: the wrong-order caller died after the staged prerequisites instead of producing the refusal record, a record field did not equal its required value, the message field lacked a required clause, the supported-order caller did not complete cleanly or wrote to stderr, or an unexpected stderr or record outcome appeared |
| 2 | a setup condition before the assertion: the controls executable did not build, the caller did not compile or link, the route published no address, the body-entered marker was absent, a record was absent, repeated or malformed, a field was absent, repeated, reordered, extra, empty or malformed, or the external watchdog expired |

A watchdog expiry is a setup error, never a check result. The watchdog bounds a hang; it is not an assertion
and no elapsed-time assertion is made.

## Records

All caller output lines start with `to|`. Both legs emit the route announcement and the handler stage line,
flushed before the measured teardown call:

```text
to|ready=127.0.0.1:<port>
to|stage=body|entered=1
```

After the measured call and its recovery or route await, the caller prints one scenario record with fields in
this fixed order:

```text
to|scenario=TO1|leg=<wrong|supported>|outcome=<refused|returned|clean>|kind=<userError|other|none>|message=<text|->|stoppingAfter=<0|1>|cleanup=<ok|failed|none>|route=<returned|raised>
```

The record has exactly nine `|`-separated segments: the leading tag `to`, `scenario=TO1`, and the seven named
fields above in that order. `message` is a single-line text with any `|` or newline replaced by `/`, and `-`
when there is no error message; the pinned literal contains neither `|` nor newline. The fixture parses the
record strictly: an absent, repeated, extra, reordered, empty or malformed field, or a value leaking a `|` or
newline, is a setup error (`2`), not a check result. The fixture also rejects an unexpected or malformed `to|`
line and a repeated or malformed ready or stage line as setup (`2`). Every asserted relation is bound to the
named field or to the `message` field's own value, never to concatenated output.

For the wrong-order leg the caller records the caught `Runtime.Io.stop` outcome, reads the public
`Sched.Executor.isStopping` predicate into `stoppingAfter` before any cleanup, then runs the supported
recovery (`Sched.Executor.stop`, awaits the route task, calls `Runtime.Io.stop` again), recording `cleanup=ok`
only when the recovery stop calls returned and `route` from whether the route task returned its pair or
raised.

For the supported-order leg the caller calls `Sched.Executor.stop` and then `Runtime.Io.stop`, records
`stoppingAfter` from the public `isStopping` reading, sets `cleanup=none`, and records `route` from awaiting
the route task.

## TO1 — wrong-order `Runtime.Io.stop` refuses before mutation and the supported order completes cleanly

**Actor.** A compiled Lean caller using only public APIs: `Sched.Executor.newMetered` with
`LeanIn.Task.Item`, `Sched.Executor.stop`, `Sched.Executor.isStopping`, `Runtime.Hooks.new`,
`Runtime.serveGroupCarriers` on a pinned group route, `Runtime.loopback`, `Runtime.Io.stop`, and one same-host
loopback TCP client.

**Boundary.** `nix develop -c bash tests/teardown-order-contract.sh TO1`, which drives two separate caller
processes against the public `Runtime.Io.stop` and `Sched.Executor.stop` operations on a route started through
the public `Runtime.serveGroupCarriers` entry.

**Given.** Each leg creates a fresh one-worker metered executor
(`Sched.Executor.newMetered LeanIn.Task.Item 256 1`) and starts `Runtime.serveGroupCarriers` with `p = 1`,
`count? = none`, `forceHandoff = true`, and an ephemeral `Runtime.loopback 0` address on a dedicated task. The
route's `announce` publishes the bound address through a one-shot `Std.Mutex`/`Std.Condvar` event. A pinned
handler (`Runtime.PinnedConn → Runtime.Pinned Unit`) uses the public `PinnedConn.awaitLeaf` registration to
print and flush `to|stage=body|entered=1` and signal a one-shot body-entered event before returning. The
handler body runs on the carrier's pinned lane only after the accept loop has enqueued the body and re-parked
the next pinned accept, so the body-entered signal occurs with the next pinned-group accept parked on the
carrier loop. The fixture connects one loopback client after the ready line and waits for the stage line
before the measured call.

**When.** Wrong-order leg: while the executor is live and not stopping and the pinned-group accept is parked,
the caller calls public `Runtime.Io.stop` from its main thread and catches any `IO.Error` it raises; it reads
`Sched.Executor.isStopping`, then runs the supported recovery (`Sched.Executor.stop`, awaits the route task,
calls `Runtime.Io.stop` again). Supported-order leg: on the same shape after the body-entered stage, the
caller calls `Sched.Executor.stop` and then public `Runtime.Io.stop` directly, awaits the route task, and
records the route result.

**Then.** Wrong-order leg: the process exits `0` with empty stderr and prints exactly one wrong record whose
named fields are `leg=wrong`, `outcome=refused`, `kind=userError`, `stoppingAfter=0`, `cleanup=ok` and
`route=returned`, and whose `message` field equals the pinned literal above. Bound to that same `message`
field, the operation clause `Runtime.Io.stop`, the state clauses `executor-owned carrier loop`,
`active pinned-group listener or parked pinned-group accept` and `owning executor has not stopped`, and the
remedy clauses `Sched.Executor.stop`, `Carriers.stop`, `then call Runtime.Io.stop` and
`executor.stop then Io.stop` are each present. `stoppingAfter=0` shows the refusal did not publish the
stopping state on the live executor, and `cleanup=ok` with `route=returned` shows the refused call can be
followed by stopping the executor, seeing the route return its pair, and calling `Runtime.Io.stop` again
cleanly. Supported-order leg: the process exits `0` with empty stderr and prints exactly one record with
`leg=supported`, `outcome=clean`, `kind=none`, `message=-`, `stoppingAfter=1`, `cleanup=none` and
`route=returned`. This leg is the same-run affirmative control on the same `Runtime.Io.stop` boundary.

**Expected failure on the unfixed revision.** At revision
`22630d44d1c4853c00999db45ab7248a59ff3ba2`, the wrong-order leg builds and reaches the ready line and the
body-entered stage line, then `Runtime.Io.stop` aborts the parked pinned accept through an owner-only push from
the main thread: the process exits `1` with stderr equal to
`Executor.foreignMakerRefusalMessage` followed by a newline and prints no wrong scenario record. The fixture
reports its own `Then` failure (exit `1`) because the wrong leg neither returned from `Runtime.Io.stop` with
the refusal record the `Then` reads nor exited cleanly. A missing ready or body-entered line, a compile or
link failure, or a watchdog expiry is a setup error (`2`), not this failure. The supported-order leg is
expected to exit `0` with its record at the same revision.

**Fixed-revision expectation.** Both legs satisfy their `Then`: the wrong-order leg catches the exact
`IO.Error.userError` with the pinned message before any mutation, observes `stoppingAfter=0`, recovers
cleanly and returns the route pair; the supported-order leg completes cleanly with `stoppingAfter=1` and
empty stderr.

**Why.** A pinned-group route whose accept is parked owns a foreign-maker push from anyone but the owning
carrier's driver, and aborting it from a caller that has not stopped the executor kills the process with a
message that names the ownership violation but not the teardown remedy. Refusing the wrong order before any
mutation with the operation, state and remedy in one catchable voice lets the caller stop the executor and
retry, while the supported order stays accepted.

## Limits

- No live clock, remote service, language model or external filesystem is reached. The client is one
  same-host loopback connection; synchronization uses in-process `Std.Mutex`/`Std.Condvar` one-shot events and
  task awaiting. The watchdog bounds a hang and reports setup (`2`), never a check result.
- The caller uses only public declarations present at the unfixed revision, without naming the new message or
  error constants or the internal owner-stopping helper, so the same caller bytes compile there. The fixture
  pins the literal message directly.
- The scenario pins the pinned-group wrong-order refusal and its supported-order control only. It does not
  cover live carrier loops without a pinned-group listener, exclusive listeners, `Runtime.Io.abortAll`, or
  other teardown surfaces.
- The refusal's no-mutation claim is observed through the public `isStopping` reading remaining `0`, the route
  task returning its pair after recovery, and a clean second `Runtime.Io.stop`; it does not inspect private
  tables, timers or native loop state.

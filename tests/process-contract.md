# Subprocess and stdio contract

The public executable is `processTest`. Each check runs one of its driver modes against real local child
processes spawned from the same executable's `child` modes; no network, model, clock, or shell parsing is
involved. The long-lived child blocks on a FIFO under the shell's temporary directory whose writer the driver
holds through kill and reap; if the driver fails, the writer closes and the child reads EOF and exits. The
adjacent `tests/process-contract.sh` holds the assertions and owns the exit statuses: `0` passes,
`1` is the scenario's own `Then`, `2` is a setup failure, and a watchdog bound is neither.

Two launch routes are exercised. The **carrier route** runs the driver through a carrier loop registered for the
calling thread. The **default route** runs it with no loop registered, so `Process.spawn` selects the default
libuv context and the driver pumps that context with `Runtime.Io.driveOnce`. A child is always named by an
absolute executable path, so replacing `PATH` in the supplied child environment cannot change which file runs.

`env := none` inherits the parent process environment. `env := some pairs` supplies exactly those entries with no
merge, and a repeated key resolves to its last value. A NUL in a key or value, `=` in a key, a NUL in the
executable file, a NUL in an argv element, or a NUL in the working directory is refused locally with the typed
`.refused` result and a `result=refused` record that carries no `pid`. For the C1 and C9 invocations
the harness exports `LEANIN_PROC_SENTINEL=parent-sentinel` into the driver's environment; the driver confirms it
through `IO.getEnv` and reports it present in itself as the affirmative control for the replacement case before the
child reports it absent. The sentinel check therefore depends on the harness setting that variable.

## C1 — a carrier-route launch is asynchronous and its environment is exact

**Actor:** a Lean application caller launching children on a carrier loop it registered for its own thread.

**Boundary:** the shell's invocation of `processTest c1 <report-dir> <self>`; the scenario does not call the
native process bindings itself.

**Given:** the parent sentinel variable `LEANIN_PROC_SENTINEL=parent-sentinel` exported by the harness into the
driver's environment and confirmed present through `IO.getEnv`; an absolute `self` executable; and the child's
`env` report file under the shell's temporary directory.

**When:** the caller runs the `c1` mode, which spawns children for `none` inheritance, exact `some` replacement,
a repeated supplied key, three invalid environment entries, three invalid NUL inputs (executable file, argv
element, working directory), and one long-lived child that it then kills.

**Then:** the stdout records show:

* the control record reports the sentinel present with value `parent-sentinel`;
* under `none`, the child reports the sentinel present with value `parent-sentinel`;
* under `some`, the child reports `LEANIN_PROC_SUPPLIED=supplied-value` and reports the omitted inherited
  sentinel absent;
* under the repeated key, the child reports `LEANIN_PROC_DUP=second`;
* each invalid input (NUL key, NUL value, `=` key, NUL in the executable file, NUL in an argv element, NUL in
  the working directory) emits `process|spawn|route=carrier|case=<label>|result=refused` with exactly the
  `route`, `case` and `result` fields and no `pid`; a `.spawnFailed` or a produced process makes the driver
  exit nonzero; the later asynchronous child's records still follow;
* the asynchronous spawn's `result=ok` record with a decimal `pid` precedes its kill and wait records, and the
  wait reports `signalled` with signal `9` for that same child.

The record set is parsed structurally; a missing, repeated, malformed, empty or out-of-order record or field
fails the `Then`, as does an inherited sentinel under `some`, a first-value duplicate, or a refusal record
replaced by a spawn failure or a process.

**Limits:** the scenario observes the values the child reports from its own environment and the typed outcomes
the public operations returned. It does not inspect the native environment block, prove that no other inherited
variable exists beyond the sentinel detector, or establish any elapsed time. The fixture invokes the absolute
`$SELF` path, so it does not test PATH search for a relative executable under either inherited or supplied child
environment. The sentinel
check depends on the harness exporting `LEANIN_PROC_SENTINEL=parent-sentinel` for this invocation: the driver
only reads it through `IO.getEnv`, and `env := none` inherits the parent process environment as it stands.

## C2 — a failed spawn is distinct and leaves the same carrier context usable

**Actor:** a Lean application caller on a carrier loop.

**Boundary:** `processTest c2 <report-dir> <self>`.

**Given:** the absolute path of an executable that does not exist.

**When:** the caller attempts that spawn and then spawns and awaits a valid child on the same loop.

**Then:** the first record is `result=spawnFailed` with a decimal `status` and the requested `name`, not
`refused` and not a process; the second spawn reports `result=ok` with a decimal `pid`; and its wait reports
`exited` with status `0`. The valid spawn's record follows the failed one, so the context remained usable.

**Limits:** the scenario observes the two typed results and the second child's termination. It covers a missing
executable, which fails before a child handle exists, and does not exercise a post-fork partial failure.

## C3 — a normal exit carries its actual status

**Actor:** a Lean application caller on a carrier loop.

**Boundary:** `processTest c3 <report-dir> <self>`.

**Given:** the local child mode `child exit 7`.

**When:** the caller spawns it and awaits termination.

**Then:** the spawn reports `result=ok` with a decimal `pid`, and the wait reports `result=exited` with
`status=7` — a normal-exit result carrying the child's own status, not a signal result.

**Limits:** the scenario observes the typed termination and its status. It does not inspect the native exit
callback ordering.

## C4 — a signalled child yields a distinct signal result

**Actor:** a Lean application caller on a carrier loop.

**Boundary:** `processTest c4 <report-dir> <self>`.

**Given:** the local `child block` mode, which waits for a kill.

**When:** the caller spawns it, kills it with signal `9`, and awaits termination.

**Then:** the spawn reports `result=ok` with a decimal `pid`; the kill record reports `signal=9|result=ok`; and
the wait reports `result=signalled` with `signal=9`, not `exited`.

**Limits:** the scenario observes the typed signal result and the signal number it asked for. It does not
establish the OS delivery path or any elapsed interval.

## C5 — a live child blocks loop release, and release succeeds after kill and reap

**Actor:** a Lean application caller that owns the carrier loop, or drives the default context, on which its
child was launched.

**Boundary:** `processTest c5 <report-dir> <self>`, which drives both routes in one run.

**Given:** one long-lived child per route, spawned and not yet waited on; the carrier route owns its loop through
`CarrierLoop.new`/`bootstrap`/`registerCarrierLoop`, and the default route has no registered loop.

**When:** the caller attempts the loop release (`CarrierLoop.shutdownAndFree` on the carrier route, `Io.stop` on
the default route) while the child is live; after the refusal it kills the child and awaits its terminal result
on the same route; then it retries the release.

**Then:** for each route:

* the first release record reports `result=refused` before any kill or wait record, with a decimal `pid` equal
  to the launch record's `pid`, and a `message` field that contains that same decimal pid;
* the kill record follows the refusal and reports `signal=9|result=ok`, and the wait record reports
  `result=signalled|signal=9`, so kill and wait remained usable after the refusal;
* the second release record reports `result=ok`, after the wait, so reaping the child made the retry succeed;
* no `result=ok` release appears before the wait.

The carrier-route records precede the default-route records. A refusal without the launched pid, a release that
succeeds while the child is live, a retry that fails after reaping, or a missing/duplicated record fails the
`Then`.

**Limits:** the scenario observes the public release outcomes and the identifier the error text names. It does
not inspect the release path's internals, prove which native teardown branch ran, or establish that the refusal
consumed no loop state beyond the retry's success.

## C6 — child stdin, stdout and stderr round-trip on the pipe streams

**Actor:** a Lean application caller on a carrier loop.

**Boundary:** `processTest c6 <report-dir> <self>`.

**Given:** the local `child echo` mode, which writes the fixed banner `process-test-stderr-banner\n` on stderr
and echoes stdin to stdout; the pure accessors `Process.stdin`, `Process.stdout` and `Process.stderr` name the
child's three pipe connections; the fixed 32-byte ASCII payload `0123456789abcdef0123456789abcdef`.

**When:** the caller writes the payload to the child's stdin through `Pipe.connectedStream`, reads the echo from
stdout through the same adapter, reads the banner from stderr through the same adapter, and then closes the
child's stdin through the same adapter as cleanup before awaiting the child's termination.

**Then:** the stdin write record reports the payload's hex and `accepted=32`; the stdout record's `bytes` field
is exactly the payload's hex, and the stderr record's `bytes` field is exactly the banner's hex; the wait record
reports `exited` with status `0`. The stdout value is the bytes written to stdin, and the stderr value is a
different channel's bytes, so neither is a combined-output token search.

**Limits:** the scenario observes the bytes each public adapter accepted and returned. It does not inspect a
native buffer, prescribe a read chunk size, or establish backpressure.

## C7 — closing stdin delivers EOF and child output closes as stream EOF

**Actor:** a Lean application caller on a carrier loop.

**Boundary:** `processTest c7 <report-dir> <self>`.

**Given:** the same `child echo` mode and payload; the pure accessors `Process.stdin`, `Process.stdout` and
`Process.stderr` name the child's three pipe connections.

**When:** the caller writes the payload, closes the child's stdin through `Pipe.connectedStream`, reads stdout
to end of stream, reads stderr to end of stream, and then closes both read streams through the same adapter.

**Then:** the stdin write reports `accepted=32`; the stdin close reports `result=ok`; the stdout `eof` summary
reports `after=32` and a `chunks` count of at least one for the adapter reads that delivered those bytes, and its
bytes field equals the payload; the stderr `eof` summary reports `after` equal to the banner's length with its own
chunk count, and its bytes field equals the banner; both read-stream closes report `result=ok`; and the wait
reports `exited` with status `0`. The EOF summaries follow the bytes they close, so end of stream is observed
after delivery rather than in place of it.

**Limits:** the scenario observes the adapter's returned bytes, its end-of-stream branch, and the public closes.
It does not inspect the native pipe close path or establish when the child's descriptors were released.

## C8 — a spawn cancelled between the delivery claim and handle delivery still settles coherently

**Actor:** a Lean application caller on the default route (no registered carrier loop), driving `processTest
c8 <report-dir> <self>`; the documented test-support gate verbs (`stageSpawnDeliveryGate`,
`releaseSpawnDeliveryGate`, `spawnDeliveryGateReached`, `clearSpawnDeliveryGate`) are driven by the same driver
program from its own thread.

**Boundary:** the shell's invocation `nix develop -c bash tests/process-contract.sh C8`, which runs
`.lake/build/bin/processTest c8` under the watchdog; the scenario never calls native bindings or internals.

**Given:** the FIFO-blocked `child block` fixture with its writer held through the sequence; a two-worker
executor whose worker 1 runs the spawn steps with no registered carrier loop so the default libuv context is
selected, while the driver thread pumps that context with `Runtime.Io.driveOnce`; the gate unstaged, then
staged for the window phase.

**When:** in two phases in one run. Window phase: the driver stages the gate, pushes the spawn of `child block`
on worker 1, pumps and polls `spawnDeliveryGateReached` until the continuation reports it parked between the
delivery claim and the handle delivery, cancels the spawn task with the cancellation marker, releases the gate,
and awaits the spawn outcome; on a delivered handle it kills with signal 9, waits, and retries the default-context
release in a bounded loop; on a cancellation outcome it records the release refusal observed in that state.
Control phase: with the gate unstaged the driver spawns the same `child block` child on the default route, kills
it, waits, releases, and checks `spawnDeliveryGateReached` remains false throughout.

**Then:** the stdout records show, in order:

* `process|gate|route=default|case=window|staged=1`;
* `process|gate|route=default|case=window|reached=1`;
* `process|cancel|route=default|case=window|result=submitted`;
* `process|gate|route=default|case=window|released=1`;
* `process|spawn|route=default|case=window|result=ok|pid=<decimal>`;
* `process|kill|route=default|case=window|signal=9|result=ok`;
* `process|wait|route=default|case=window|result=signalled|signal=9`;
* `process|release|route=default|case=window|attempt=<decimal>|result=ok`, with the attempt count a decimal in
  1..64 naming the last bounded-retry attempt;
* the control phase's `process|spawn|route=default|case=control|result=ok|pid=<decimal>`,
  `process|kill|route=default|case=control|signal=9|result=ok`,
  `process|wait|route=default|case=control|result=signalled|signal=9` and
  `process|release|route=default|case=control|attempt=<decimal>|result=ok`, with the control release after the
  control wait.

`reached=1` precedes the cancel record, which precedes `released=1`, which precedes the window spawn record; no
window kill or wait precedes the window spawn record; the window spawn and control spawn pids are decimal values
bound from their own records; the control release follows the control wait. The record set is parsed
structurally throughout; a missing, repeated, malformed, empty or out-of-order record or field, a pid or attempt
that is not decimal, a spawn record reporting `spawnFailed` or `refused` instead of `ok`, a window release
refusal carrying the cleanup-only wording `Io: child process cleanup for pid ...` where the caller-owned child
was delivered (a wrong revocation), a release `result=ok` before the window wait, a control-phase gate record,
or a `reached=1` at the control phase fails the `Then`.

**Base observation:** at `4b14906` the delivery window is real but not deterministically reachable without a
seam. With the documented test-support gate staged — the hook parks the unpinned continuation strictly after
`claimSpawnDelivery` returned true and strictly before its `k` delivery, and changes no ownership behavior —
the strand is deterministic: the cancellation lands after the caller-owned flip and finalizes the outcome cell
first, so the delivery loses and the caller records `process|spawn|route=default|case=window|result=cancelled`
with a default-context release refusal naming the live caller-owned child. The red is therefore observed on
`4b14906 + seam + scenario`, before the ownership fix; the seam is a test-support surface, not a consumer
contract.

**Limits:** the scenario observes the driver's public outcomes, the records emitted around the gate, and the
release outcomes and wording. The test-support seam is a fault-injection point for the post-claim window and is
not a consumer contract; the scenario does not inspect native signal delivery or the reap path beyond the
release refusal turning to success, and the watchdog bounds a hang only, never the `Then`. The fixture invokes
the absolute `$SELF` path, so it does not test PATH search.

## C9 — the default context preserves the carrier route's outcomes

**Actor:** a Lean application caller with no registered carrier loop.

**Boundary:** `processTest c9 <report-dir> <self>`, driven with `Runtime.Io.driveOnce` pumping the default
context and no bound listener.

**Given:** the same environment cases, invalid inputs, invalid executable, valid exit children and long-lived
child as C1–C4, and the parent sentinel control (`LEANIN_PROC_SENTINEL=parent-sentinel` exported by the
harness).

**When:** the caller runs the default-context mode.

**Then:** every environment relation from C1 holds on the default route (control present, `none` inheritance,
`some` replacement with the inherited sentinel absent, and duplicate last-wins); each invalid input (NUL key,
NUL value, `=` key, NUL in the executable file, NUL in an argv element, NUL in the working directory) emits
`process|spawn|route=default|case=<label>|result=refused` with exactly the `route`, `case` and `result` fields
and no `pid`, and a `.spawnFailed` or a produced process fails the driver; the later default-route children's
records still follow. The missing executable yields `result=spawnFailed` with a decimal status and the requested
name, followed by a valid child on the same context that reports `exited` with status `0`; a normal exit
reports `exited` with status `5`; and a killed child reports `signalled` with signal `9`. The default
`Process.wait` records show the exit events were delivered without a listener, so the default pump stayed live
until completion and reap.

**Limits:** the scenario observes the same typed outcomes and environment values as the carrier route, through
the public default-context pump. It does not inspect the pump's liveness predicate beyond the completed waits,
and it makes no timing claim. The fixture invokes the absolute `$SELF` path, so it does not test PATH search
for a relative executable under either inherited or supplied child environment. The sentinel check depends on the harness exporting
`LEANIN_PROC_SENTINEL=parent-sentinel` for this invocation: the driver only reads it through `IO.getEnv`, and
`env := none` inherits the parent process environment as it stands.

## PP1 — a born-pinned launch runs on the caller's carrier and its stdio ends deliver from birth

**Actor:** three actors in one driver run: the owner-lane launching step carrying the owner-stop capability and
firing on the carrier loop bound to its own worker's thread; a plain shared step with no owner-stop capability;
and a pinned-lane step on the other worker, whose thread has no registered carrier loop.

**Boundary:** `processTest p1 <report-dir> <self>`; the scenario never calls the native process bindings itself.

**Given:** the local `child echo` and `child exit 0` fixture modes, the fixed 32-byte payload and stderr banner,
and the absolute `self` executable path.

**When:** the owner-lane step spawns the `child echo` fixture through `Process.spawnPinned` on its own lane and,
still on that lane, writes the payload to the child's stdin through `Pipe.connectedStream`, reads the stdout
echo and the stderr banner, closes the child's stdin, and awaits termination; the step without the owner-stop
capability and the pinned-lane step on the loop-less worker each attempt `Process.spawnPinned` of `child exit
0`; the owner lane also attempts a pinned spawn whose executable path contains a NUL byte; after the
loop-less refusal the driver reads `Runtime.Io.pumpTid?`, then performs one default-route spawn of `child exit
0` pumped with `Runtime.Io.driveOnce` as C9 does, reads the same accessor again, and releases the default
context with `Runtime.Io.stop`.

**Then:** the stdout records show, in order:

* `process|spawn|route=pinned|case=owner|result=ok|pid=<decimal>|lane=<owner worker index>`;
* `process|stdio|route=pinned|case=owner-roundtrip|op=write|channel=stdin|bytes=<payload hex>|accepted=32`;
* `process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stdout|bytes=<payload hex>`;
* `process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stderr|bytes=<banner hex>`;
* `process|stdio|route=pinned|case=owner-roundtrip|op=close|channel=stdin|result=ok`;
* `process|wait|route=pinned|case=owner|result=exited|status=0`;
* `process|spawn|route=pinned|case=no-capability|result=refused|message=Process.spawnPinned: pinned spawn
  requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it
  from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop` with no `pid` field;
* `process|spawn|route=pinned|case=no-carrier-loop|result=refused|message=Process.spawnPinned: pinned spawn
  requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under
  Runtime.withCarrierLoop with Runtime.runOn` with no `pid` field;
* `process|pump|case=no-carrier-loop|present=0|tid=none`, establishing that the loop-less refusal started no
  default-context pump;
* `process|spawn|route=default|case=pump-control|result=ok|pid=<decimal>` and
  `process|wait|route=default|case=pump-control|result=exited|status=0`, the affirmative control's default-route
  spawn;
* `process|pump|case=pump-control|present=1|tid=<decimal>`, the same accessor reporting a pump thread after the
  control spawn;
* `process|spawn|route=pinned|case=nul-file|result=refused|message=Process.spawnPinned: the executable path
  contains a NUL byte` with no `pid` field.

The stdout bytes field equals the stdin write's bytes field (both the payload), and the stderr bytes field equals
the banner's hex, a different channel's value, so neither is a combined-output token search. Each refusal's
`message` field equals the production wording exactly and its record carries only the route, case, result and
message fields. The record set is parsed structurally; a missing, repeated, malformed, empty or out-of-order
record or field, a `.spawnFailed`, a produced process, a refusal with different wording or with a `pid`, or a
pump observation whose presence disagrees with the accessor's control fails the `Then`.

**Limits:** the scenario observes the records the driver prints from the public operations and the public
`Runtime.Io.pumpTid?` accessor. It does not inspect the native spawn path, the loop table, or a thread listing,
and it makes no timing claim. The fixture invokes the absolute `$SELF` path, so it does not test PATH search.
The owner-capability and loop-less refusals are local preflights, so those two actors need no fixture child.

## PP1B — a born-pinned stdio end refuses an awaited operation attempted off its owner lane

**Actor:** the owner-lane step that spawned the born-pinned stdio end, and a second step pushed to the other
worker's lane.

**Boundary:** `processTest p1b <report-dir> <self>` on a two-worker executor; the attempted operation goes
through the public `Pipe.connectedStream` adapter.

**Given:** the `child echo` fixture mode, the fixed 32-byte payload, and an executor whose owner lane is worker
0 and whose off-owner lane is worker 1.

**When:** the owner lane spawns the `child echo` fixture pinned; the driver pushes an item on the other
worker's lane that attempts a `send` on the child's stdin end; then the owner lane performs the same `send`
itself, closes the child's stdin, and awaits termination.

**Then:** the stdout records show, in order:

* `process|spawn|route=pinned|case=owner|result=ok|pid=<decimal>|lane=<owner worker index>`;
* `process|stdio|route=pinned|case=off-owner-send|op=write|channel=stdin|result=refused|message=Io.Conn.send:
  the step is firing on worker 1, not the connection's owner worker <owner> (or it is on another executor); run
  the operation on the connection's owner lane`, where the worker
  named after `worker` is the off-owner worker the driver pushed the item to and `<owner>` equals that same
  run's spawn record's `lane` value, bound from the record rather than matched as a token;
* after the refusal, the owner-side control `process|stdio|route=pinned|case=owner-send|op=write|channel=stdin|bytes=<payload
  hex>|accepted=32` accepted the payload on the same end, proving the refusal consumed nothing;
* `process|stdio|route=pinned|case=owner-send|op=close|channel=stdin|result=ok`;
* `process|wait|route=pinned|case=owner|result=exited|status=0`.

The off-owner refusal carries the refusal form's `result` and `message` fields rather than the accepted bytes
form. The parser binds the refusal's named worker to the driver's off-owner worker and its owner-worker number
to the spawn record's `lane`; a missing, repeated, malformed, empty or out-of-order record or field, a refusal
with different wording or worker numbers, or a successful off-owner write fails the `Then`.

**Limits:** the scenario observes the public adapter's refused and accepted operations and the bytes relation.
It does not inspect the connection's internal owner record or the scheduling of the off-owner step beyond the
worker it was pushed to. Connections with no owner record are not asserted here; their unchanged behavior is
exercised by the unpinned round-trip scenarios.

## PP1C — a pinned process's termination wake resumes on the owner lane, even when the waiter fires on another lane

**Actor:** the owner-lane step on worker 0 of a two-worker executor as spawner and first waiter; a waiter step
on worker 1 as the second waiter; and the driver holding both children's FIFO writers and the synchronization
cells.

**Boundary:** `processTest p1c <report-dir> <self>`; the scenario acts through the public `Process.spawnPinned`
and `Process.wait` only.

**Given:** the FIFO-blocked `child block` fixture, whose writer the driver holds so the child cannot exit before
release; a two-worker executor with started carriers whose owner lane is worker 0; the fixed `child exit 5`
unpinned control; and the absolute `self` executable path.

**When:** in three phases: (1) owner-lane item A spawns the `child block` fixture pinned and records its lane
index, starts the FIFO writer, queues release item B on worker 0's lane behind itself, then calls
`Process.wait` and parks, so B releases the writer strictly after A's registration and the wake resumes A on
the owner lane, recording its firing lane identity and the lane it called `wait` from; (2) the waiter step W
runs on worker 1 and receives the second pinned `child block` child's handle on worker 1's lane, calls
`Process.wait` and parks, while probes on the same lane prove W parked before owner-lane item C spawns the child
and before release item D closes that child's FIFO writer; the wake lands on the launch owner lane 0 although W
fired on worker 1, and W's continuation records its firing lane identity and the lane it called `wait` from;
(3) the owner lane spawns and waits for the unpinned `child exit 5` control on the carrier route.

**Then:** the stdout records show, in order:

* `process|spawn|route=pinned|case=owner-lane|result=ok|pid=<decimal>|lane=0`;
* `process|wait|route=pinned|case=owner-lane|result=exited|status=0|lane=0|waiter=0`;
* `process|spawn|route=pinned|case=off-owner-waiter|result=ok|pid=<decimal>|lane=0`;
* `process|wait|route=pinned|case=off-owner-waiter|result=exited|status=0|lane=0|waiter=1` — the asserted
  relation: `lane=0` (the continuation carries the owner lane's firing identity) while `waiter=1` (the lane
  whose step called `wait`), so the wake reaches the cross-lane parked waiter with owner-lane identity; the
  registration provably precedes the child's exit (the child cannot exit while the driver holds the FIFO
  writer, and the writer closes only after W registers), so there is no inline resume. This relation does
  not discriminate the delivery route; the route-level fact — that the termination wake takes the pinned
  admission push — is established by PP4's prerequisite-blocked pair (the pre-fix hang at `38b9beb` where the
  empty `.refused` branch drops the waiter, plus the post-fix resolution of the same choreography; a
  shared-routed wake would have delivered at the base because the waiter's shared route lives on the
  still-live E2);
* `process|spawn|route=carrier|case=unpinned-control|result=ok|pid=<decimal>`;
* `process|wait|route=carrier|case=unpinned-control|result=exited|status=5`, with no `lane` field.

Each pinned wait record's `lane` equals that phase's spawn record's `lane` (0), and its `waiter` is the lane
that called `wait` (0 in phase 1, 1 in phase 2); the status is the FIFO-EOF exit status 0 for the two
`child block` children and 5 for the control. The record set is parsed structurally; a wait record missing
`waiter`, a `lane` that is not the spawn record's `lane`, a phase-2 `waiter` that is not 1, a pinned wait record
without `lane`, an unpinned record with `lane`, a status mismatch, or a missing, repeated, malformed, empty or
out-of-order record or field fails the `Then`.

**Limits:** the scenario observes the firing lane identity in the wait's continuation and the typed termination
statuses. It does not inspect the wake's internal route, the executor's lane queues, or elapsed time; the
watchdog bounds a hang only, never the `Then`. It does not assert `kill`; the documented shared-route `kill`
choice is observed by PP2B.

## PP2 — cancelling a pinned launch before the delivery claim leaves a cleanup-only child

**Actor:** the owner-lane launching step whose pinned launch is cancelled before the delivery claim, the
owner-lane release items, and the driver observing from its own lane. No public handle of the cancelled child
ever exists.

**Boundary:** `processTest p2 <report-dir> <self>` on a two-worker executor with the carrier loop bound to
worker 0's thread.

**Given:** the FIFO-blocked `child block` fixture with the driver holding the FIFO's writer through the
sequence; lane synchronization through the driver's deterministic lane pushes and `CarrierLoop.driveOnce`
pumps from the owning carrier's own thread.

**When:** item A on worker 0 binds the carrier loop on its own thread, queues item B on the same lane first,
then calls `Process.spawnPinned` with `child block` and parks, with the native spawn queued on an unpumped
loop; item B cancels A's cancel token while the lane queue is non-empty, drives the loop once so the launch
result is dispatched and adopted as cleanup-only, and queues item C on the same lane; item C calls
`CarrierLoop.shutdownAndFree` before any idle pump reaps the child and records the refusal; the worker idles
and pumps so the cleanup SIGKILL reaps the child; item D pumps and retries the release in a bounded loop of at
most 64 pump-and-attempt rounds until it succeeds and records it; the kill-control phase then spawns a second
pinned `child block` child, kills it with signal `9`, waits, and releases.

**Then:** the stdout records show, in order:

* `process|spawn|route=pinned|case=cancel|result=submitted` with no `pid` field, the launch having been
  cancelled before the delivery claim;
* `process|release|route=pinned|case=cancel|attempt=1|result=refused|pid=<decimal>|message=<text>` where the
  message contains that `pid` field's decimal and matches the cleanup-only production wording `Io: child
  process cleanup for pid <pid> is in progress; retry after reap`; the caller-owned wording `Io: the loop
  still owns live child process ...` and the awaiting-delivery wording `Io: child process ... has not been
  delivered ...` are near-misses that fail the `Then`;
* `process|release|route=pinned|case=cancel|attempt=2|result=ok`, the retry after reap succeeding with no
  driver-side kill or wait of that child;
* `process|kill|route=pinned|case=kill-control|signal=9|result=ok`, the affirmative control's kill record;
* `process|wait|route=pinned|case=kill-control|result=signalled|signal=9`, the control's wait record;
* `process|release|route=pinned|case=kill-control|attempt=1|result=ok`, the control's release record.

No `result=ok` release with `case=cancel` appears before attempt 2, and no `process|kill|` or `process|wait|`
record carrying `case=cancel` exists in the run; the kill-control records in the same run are the affirmative
control that the same parser finds kill, wait and release records, so their absence in the cancellation phase
is a real absence. The record set is parsed structurally throughout; a missing, repeated, malformed, empty or
out-of-order record or field, a refusal naming a different pid or wording, or a cancellation-phase kill or
wait record fails the `Then`.

**Limits:** the scenario observes the public release outcomes and the wording the runtime reported, and the
bounded retry's eventual success. It does not inspect native signal delivery or the reap path beyond the
release refusal turning to success, and the watchdog bounds a hang only, never a `Then`.

## PP2B — cancelling a returned handle's wait never signals the child

**Actor:** the driver step holding a delivered born-pinned handle, its cancelled `wait`, and the owner-lane
kill, wait and release items.

**Boundary:** `processTest p2b <report-dir> <self>`.

**Given:** the FIFO-blocked `child block` fixture with the driver holding the FIFO's writer, so the child
cannot exit; an owner carrier bound to its worker's thread; the handle published to the driver through a
`Join` cell after normal delivery.

**When:** an owner-lane item spawns the `child block` fixture pinned and publishes the handle to the driver
through the `Join` cell; the driver starts `Process.wait` in a task and cancels that task while it is parked;
the owner lane then attempts the release; the driver issues `Process.kill` with signal `9` from its own
context, not the owner lane, waits from a fresh `Process.wait`, and the owner lane retries the release.

**Then:** the stdout records show, in order:

* `process|spawn|route=pinned|case=handle-cancel|result=ok|pid=<decimal>|lane=<n>`;
* `process|wait|route=pinned|case=wait-cancelled|result=cancelled`, the driver's annotation of cancelling the
  parked wait, with no termination value;
* `process|release|route=pinned|case=live-after-cancel|attempt=1|result=refused|pid=<decimal>|message=<text>`,
  whose `pid` equals the spawn record's `pid` and whose message names that pid and matches the caller-owned
  wording `Io: the loop still owns live child process <pid>; kill it and await its termination (reaping)
  before releasing the loop`; the cleanup-only wording is the near-miss that fails, because a cancelled wait
  that had signalled the child would produce it;
* `process|kill|route=pinned|case=explicit|signal=9|result=ok`, the deliberate kill from the driver's own
  context succeeding;
* `process|wait|route=pinned|case=after-kill|result=signalled|signal=9`, the fresh wait still receiving the
  termination the cancelled waiter neither caused nor consumed;
* `process|release|route=pinned|case=live-after-cancel|attempt=2|result=ok`.

The record set is parsed structurally; a missing, repeated, malformed, empty or out-of-order record or field,
a refusal naming another pid or the cleanup-only near-miss wording, or a termination value on the cancelled
wait record fails the `Then`.

**Limits:** the scenario observes the public wait cancellation's annotation record, the release refusals and
their wording, and the kill-and-wait termination. It does not inspect the parked wait's internal cell or
elapsed time, and the kill is observed succeeding from the driver's context as the documented shared-route
choice.

## PP3 — a spawn-created stdio end promotes before first I/O, a born-pinned end refuses, and the default route stays unpromoted

**Actor:** an owner-lane step on the two-worker executor's worker 0 (the carrier loop's owner thread) as the
spawner and the serve caller; the pinned body (`PinnedConn → Pinned Unit`) as the promoted end's I/O actor; the
driver's own loop-less thread as the default-route spawner.

**Boundary:** `processTest pp3 <report-dir> <self>`; the scenario acts through the public
`Process.spawn`/`Process.spawnPinned` and `Conn.servePinned` surfaces and never calls the native bindings
itself.

**Given:** the `child echo` fixture mode, the fixed 32-byte payload, the absolute `self` executable path, and a
two-worker executor whose owner lane is worker 0.

**When:** in three phases in order: (1) the owner-lane step spawns the `child echo` fixture through
`Process.spawn` on the carrier route and then calls `Conn.servePinned` on the child's stdout end before any I/O
on that end, with a pinned body that writes the payload to the child's stdin through the ordinary
`Pipe.connectedStream` adapter, reads the echo from the promoted stdout end through the pinned wrapper, and
reports the bytes; the owner lane then closes the child's stdin through the ordinary adapter and awaits
termination; (2) the owner-lane step spawns the `child echo` fixture through `Process.spawnPinned` and attempts
`Conn.servePinned` on its stdout end from the same lane, then closes that child's stdin through the born-pinned
end and awaits termination; (3) the driver's own loop-less thread spawns the `child echo` fixture through
`Process.spawn` on the default route, pumped with `Runtime.Io.driveOnce` as C9 does, the owner lane attempts
`Conn.servePinned` on that child's stdout end, and the default route awaits the child.

**Then:** the stdout records show, in order:

* `process|spawn|route=carrier|case=promote|result=ok|pid=<decimal>`;
* `process|serve|route=carrier|case=promote|result=ok`;
* `process|stdio|route=carrier|case=promote|op=write|channel=stdin|bytes=<payload hex>|accepted=32`;
* `process|stdio|route=carrier|case=promote|op=bytes|channel=stdout|bytes=<payload hex>`;
* `process|stdio|route=carrier|case=promote|op=close|channel=stdin|result=ok`;
* `process|wait|route=carrier|case=promote|result=exited|status=0`;
* `process|spawn|route=pinned|case=pinned-refusal|result=ok|pid=<decimal>|lane=<n>`;
* `process|serve|route=pinned|case=pinned-refusal|result=refused|message=Conn.servePinned: the connection was
  constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio
  end), so this wrapper does not install its owner route; serve group-listener, pinned-connect and born-pinned
  stdio connections through their existing serving route instead`;
* `process|stdio|route=pinned|case=pinned-refusal|op=close|channel=stdin|result=ok`;
* `process|wait|route=pinned|case=pinned-refusal|result=exited|status=0`;
* `process|spawn|route=default|case=default-unpromoted|result=ok|pid=<decimal>`;
* `process|serve|route=default|case=default-unpromoted|result=refused|message=Conn.servePinned: the connection
  was not accepted on a carrier loop, so there is no current owner loop to pin it to; serve only a connection
  accepted on a carrier loop (or use the runtime client route for a connected handle)`;
* `process|wait|route=default|case=default-unpromoted|result=exited|status=0`.

The promoted body's stdout bytes field equals the stdin write's bytes field, both the payload's hex. Each
refusal's `message` field equals the production wording exactly, and no stdin-write or stdout-byte record
follows a refused serve for that case; the born-pinned end stays usable after the refused serve, as its close
and wait records show. The record set is parsed structurally; a serve that succeeds where a refusal is
asserted, a refusal with different wording, a body byte record after a refused serve, a missing, repeated,
malformed, empty or out-of-order record or field, or a `.spawnFailed` fails the `Then`.

**Limits:** the scenario observes the public serve outcomes, the body's bytes and the children's termination.
It does not inspect the native accept or connection state, prove which route the promoted end delivers on
internally, or make any timing claim. The fixture invokes the absolute `$SELF` path, so it does not test PATH
search. The born-pinned and default-route refusals exercise the same serve-record detector as the promotion's
`result=ok` assertion, and the promotion's body records exercise the same stdio detector the refusal phases
must not produce.

## PP4 — a pinned wait parked across an owner-executor stop still resolves

**Actor:** the owner-lane step of executor E1 (which owns the child's carrier loop) as spawner; a waiter step
on a still-live executor E2; and the driver holding the FIFO writer and calling `Executor.stop E1`.

**Boundary:** `processTest pp4 <report-dir> <self>`; the scenario acts through the public
`Process.spawnPinned`, `Process.wait`, and `Executor.stop` only.

**Given:** the FIFO-blocked `child block` fixture with the driver holding its writer while E1's owner lane
spawns it pinned and E2's lane waits; a one-worker executor E1 burning the child's carrier loop, a separate
still-live one-worker executor E2 whose lane 0 runs the waiter, and the absolute `self` executable path.

**When:** E1's owner lane spawns the pinned `child block` child on E1's carrier loop and publishes the handle;
the driver starts the FIFO writer; the waiter step W runs on E2's lane 0 and calls `Process.wait`, and a probe
queued behind W on the same lane proves W parked before the driver calls `Executor.stop E1`; the driver then
releases the FIFO writer so the child exits and the termination settles on E1's loop; the wake's pinned
admission on the stopped owner executor is refused and the fallback delivers the wait through the waiter's own
shared route on E2.

**Then:** the stdout records show exactly one record:

* `process|wait|route=pinned|case=stop-recovery|result=exited|status=0|lane=0|waiter=0`.

The wait record resolves only after the stop, because the probe queued behind the parked wait runs before the
stop and the FIFO writer is released only after it; its `status` is the FIFO-EOF exit status 0, `lane=0` is
the waiter continuation's firing lane identity on E2, and `waiter=0` is E2's lane that called `wait`. The
record set is parsed structurally: a missing or malformed wait record, extra or repeated records, or a
termination variant or status other than the fixture's normal exit fails the `Then`; a hang reaches the
watchdog bound (neither a pass nor a `Then`). Near-miss controls: the same wait-record detector is exercised by
the process family's PP1C-amended pinned waits through the accepted route, and a wait record with a wrong field
shape, missing `waiter`, or wrong status fails here.

**Limits:** the scenario observes the resolved termination after the owner-executor stop and the waiter's
recorded firing lane. It does not inspect the executor's admission fields, the fallback push, or elapsed time;
the watchdog bounds a hang only, never the `Then`. It does not assert which route delivered the wake
internally.

## SS1 — the happy path reaps, on both routes, with the ESRCH render pinned by same-run observation

**Actor:** an application caller launching children inside `Process.withSpawn` on a carrier loop (phases 0–2,
each its own executor and `CarrierLoop`, released at phase end) and on the default context pumped by
`Runtime.Io.driveOnce` (phase 3).

**Boundary:** `processTest ss1 <tmp> <self>`; the shell invocation is
`nix develop -c bash tests/process-contract.sh SS1`, and the scenario never calls the native bindings or runtime
internals.

**Given:** the local `child block` and `child exit 7` fixture modes, with the FIFO-blocked phases holding the
FIFO descriptor opened `.readWrite` before each spawn and held across the bracket and the release attempt.

**When:** in four ordered phases in one run. Phase 0 (affirmative control, carrier): with the FIFO writer held,
manual `Process.spawn` of `child block`, then attempt the loop release and observe the refusal naming the pid,
then kill with signal `9`, wait, and retry the release. Phase 1 (carrier, body does not wait): with the FIFO
writer held, `Process.withSpawn self #["child","block",fifo] "" none none none none (fun _ => pure ())`, then the bracket's
return value and a first-attempt release. Phase 2 (carrier, self-reap and render observation): (2a) manual spawn
of `child exit 7`, wait for `exited 7`, then `Process.kill` the same handle again and record the refusal's exact
message; (2b) `withSpawn` of `child exit 7` whose body waits on the child, records the wait, and returns, then
release the loop. Phase 3 (default route): with the FIFO writer held, `withSpawn` of `child block` on the
default route pumped by `Runtime.Io.driveOnce`, then the bracket's return value and `Runtime.Io.stop`.

**Then:** the stdout records show, in order:

* phase 0: `process|spawn|route=carrier|case=control|result=ok|pid=<decimal>`, then
  `process|release|route=carrier|case=control|attempt=1|result=refused|pid=<decimal>|message=<text>` whose `pid`
  equals the spawn record's pid and whose message equals
  `Io: the loop still owns live child process <pid>; kill it and await its termination (reaping) before releasing the loop`,
  then `process|kill|route=carrier|case=control|signal=9|result=ok`,
  `process|wait|route=carrier|case=control|result=signalled|signal=9`, and
  `process|release|route=carrier|case=control|attempt=2|result=ok`;
* phase 1: `process|bracket|route=carrier|case=no-wait|result=ok`, then
  `process|release|route=carrier|case=no-wait|attempt=1|result=ok` with the FIFO writer held throughout;
* phase 2a: `process|spawn|route=carrier|case=render|result=ok|pid=<decimal>`,
  `process|wait|route=carrier|case=render|result=exited|status=7`, then
  `process|kill|route=carrier|case=render|signal=9|result=refused|message=signalling a child process failed: ESRCH (-3)`
  — the production render that `alreadyTerminated` prefix-matches, pinned by this same-run observation;
* phase 2b: `process|wait|route=carrier|case=self-reap|result=exited|status=7`, then
  `process|bracket|route=carrier|case=self-reap|result=ok`, then
  `process|release|route=carrier|case=self-reap|attempt=1|result=ok`;
* phase 3: `process|bracket|route=default|case=no-wait|result=ok`, then
  `process|release|route=default|case=no-wait|attempt=1|result=ok` with the FIFO writer held throughout.

The record set is parsed structurally; a release refusal in any bracket phase, a wrong status or render, or any
missing, repeated, malformed, empty or out-of-order record or field fails the `Then`. The phase-0 control is the
same-run affirmative control for the refusal detector, and the held FIFO writer makes the successful release
attributable to the bracket's teardown in phases 1 and 3.

**Base observation:** `new surface`. No `withSpawn` exists at `078051bc` under any name: the symbol-absence
grep finds 0 in `LeanIn/Net/Process.lean`, and the same detector finds `withClient` in `LeanIn/Net/Tcp.lean`
and `spawn`/`spawnPinned` in `LeanIn/Net/Process.lean` as affirmative controls. The equivalent exposure — the
manual spawn-without-wait idiom holds a live caller-owned child that refuses release — is the C5 scenario's
recorded green at base and is re-proven inside the final SS1 run by its phase-0 control. The final contract is
pinned green on the final bytes.

**Limits:** the scenario observes the typed outcomes, the release outcomes and the production render text. It
does not inspect the teardown's internal records (it emits none), the native signal path or elapsed time; the
watchdog bounds a hang only, never the `Then`.

## SS2 — a body error before any wait still reaps, and the error is preserved

**Actor:** an application caller whose bracket body fails before waiting on or killing the child.

**Boundary:** `processTest ss2 <tmp> <self>`; `nix develop -c bash tests/process-contract.sh SS2`.

**Given:** the local `child block` fixture with the FIFO descriptor held across the spawn, bracket and release
attempts of each phase.

**When:** in two phases in one run. Phase 0 (affirmative control, own loop): the un-bracketed leak — manual
`Process.spawn` of `child block` with the FIFO writer held, a recorded body-error annotation
`process|bracket|route=carrier|case=probe|result=error` without killing or waiting, then the release attempt;
after the refusal, kill with signal `9`, wait, and retry the release so the run continues. Phase 1 (bracket
error path, a fresh executor and loop, held FIFO): `Process.withSpawn self #["child","block",fifo] "" none none none none
(fun _ => throw (IO.userError "ss2-body-sentinel"))` — a channel-value error of the `MonadExcept` route,
delivered before any wait or kill.

**Then:** the stdout records show, in order:

* phase 0: `process|spawn|route=carrier|case=probe|result=ok|pid=<decimal>`,
  `process|bracket|route=carrier|case=probe|result=error`,
  `process|release|route=carrier|case=probe|attempt=1|result=refused|pid=<decimal>|message=<text>` whose `pid`
  equals the spawn record's pid and whose message equals the caller-owned refusal wording naming that pid,
  `process|kill|route=carrier|case=probe|signal=9|result=ok`,
  `process|wait|route=carrier|case=probe|result=signalled|signal=9`, and
  `process|release|route=carrier|case=probe|attempt=2|result=ok`;
* phase 1: `process|bracket|route=carrier|case=body-error|result=error|message=ss2-body-sentinel` — the body's
  own error returned from the bracket, not replaced and not swallowed — followed by
  `process|release|route=carrier|case=body-error|attempt=1|result=ok` with the FIFO writer held throughout, so
  the teardown reaped despite the body error.

Phase 0's refusal, bound to its own spawn record's pid, is the same-run affirmative control for the
release-refusal detector whose absence phase 1 asserts. The record set is parsed structurally; a missing,
repeated, malformed, empty or out-of-order record or field, a different message, or a refusal in phase 1 fails
the `Then`.

**Base observation:** `new surface` (same symbol-absence observation and affirmative controls as SS1). The
equivalent-exposure evidence is a standalone probe run against `078051bc` using only base-existing public API:
it opens a `child block` FIFO writer, spawns and deliberately leaves the child live with a body-error
annotation and no wait or kill, observes the first release attempt refused with
`Io: the loop still owns live child process <pid>; kill it and await its termination (reaping) before releasing the loop`
naming the spawned pid, then kills, waits and observes the retry release succeed (exit 0). This is the
equivalent-exposure observation, not an assertion-level red of the final SS2 (whose bracket symbols cannot
exist at base); the final SS2 bytes are accepted by their pinned green run.

**Limits:** the asserted and covered error shape is the EAsync channel-value error. A raw IO-lift step-`throw`
in the body is outside the guarantee (`Async.finallyWith` calls `body.step` unguarded) and SS2 does not observe it;
the docs state that boundary.

## SS3 — cancelling the enclosing task mid-body still reaps, exactly once

**Actor:** a driver that runs the bracket in a spawned task and cancels it while the body is parked.

**Boundary:** `processTest ss3 <tmp> <self>`; `nix develop -c bash tests/process-contract.sh SS3`.

**Given:** the `p2b`-style idiom: `Async.spawn` of the bracket task from a context carrying an owner-stop
capability (runtime-built contexts carry it), `Task.cancel` with a typed sentinel value, `awaitJoin` on cells;
the body parks on `Task.Sync.Channel.recv` of a channel nothing sends to after recording its park and resolving
a parked-marker cell; the FIFO descriptor is held throughout.

**When:** in two phases in one run. Phase 0 (affirmative control, own loop): the manual block-child control as
in SS1 phase 0 — refusal naming the pid, kill, wait, retry release. Phase 1 (bracket task): the bracket task
runs `withSpawn self #["child","block",fifo] "" none none none none (fun _ => record park; resolve marker; park)` on
`child block`; the driver awaits the parked marker, cancels the bracket task with the sentinel, awaits the
task cell and records its settled value, then attempts the loop release with the FIFO writer still held.

**Then:** the stdout records show, in order:

* phase 0: the control's `process|spawn|route=carrier|case=control|result=ok|pid=<decimal>`,
  `process|release|route=carrier|case=control|attempt=1|result=refused|pid=<decimal>|message=<text>` (pid bound
  to the spawn record, caller-owned wording), `process|kill|route=carrier|case=control|signal=9|result=ok`,
  `process|wait|route=carrier|case=control|result=signalled|signal=9`, and
  `process|release|route=carrier|case=control|attempt=2|result=ok`;
* phase 1: `process|bracket|route=carrier|case=parked|result=parked`, preceding
  `process|bracket|route=carrier|case=cancel|result=cancelled|value=ss3-cancelled` (the settled task-cell value
  equal to the sentinel passed to `Task.cancel`), preceding
  `process|release|route=carrier|case=cancel|attempt=1|result=ok` with the FIFO writer held — the child was
  killed and reaped before the bracket task's cell settled, so the teardown is attributable to the bracket
  alone.

Exactly-once is the counted-cleanup protocol's structural property (one registration, one batch, the cell
settles only after the slot is accounted); the single release success is its observable. No "no second kill or
wait record" claim is made — the internal teardown emits no records. The record set is parsed structurally; a
missing, repeated, malformed, empty or out-of-order record or field, a value other than the sentinel, or a
refusal at the release fails the `Then`.

**Base observation:** `new surface` (same base-absence observation and affirmative controls as SS1).

**Limits:** this scenario evidences the task-cancellation settlement protocol only; `Runtime.Scope.cancelNow`
and a VM abort are a flag flip that dispatches no finalizer and are not covered. The pre-body launch window is
the launch's own commit-point semantics, stated in the docs. The scenario does not inspect the finalizer's
internal choreography or elapsed time; the watchdog bounds a hang only, never the `Then`.

## SS4 — the pinned variant reaps on its owner lane; pinned validation is delegated verbatim

**Actor (phase A, reap):** an owner-lane step on the `p2b`-style executor (`startOwnerCarrier e 1`, owner
lane = worker 1, shift drains `takePinned` only), firing the bracket with a firedLane-style pinned-routed
context so the internal launch lands on the pinned lane and no item strands in the ordinary pool. The FIFO
descriptor is held by the driver throughout.

**Actor (phase B, refusal):** a genuinely loop-less firing on a separate executor with no carriers started,
driven by a fresh dedicated helper thread on which no `CarrierLoop` is ever registered. The carrier-loop
registry is per thread id and global across executors and the pinned preflight accepts any registered loop on
the current thread, so this is never the phase-A driver thread. The helper thread enters lane 1 via
`LaneProvenance.withLane`, runs the `withSpawnPinned` actor step inline under a `Ctx.at` carrying worker 1's
owner capability and the lane's push as its routes, and drains `takePinned e 1` with `fireWith 1` until the
bracket's outcome appears.

**Boundary:** `processTest ss4 <tmp> <self>`; `nix develop -c bash tests/process-contract.sh SS4`.

**When:** (1) phase A: the owner-lane item runs
`withSpawnPinned self #["child","block",fifo] "" none (fun p => record lane; pure ())`; (2) phase B: the
loop-less actor attempts `withSpawnPinned self #["child","exit","0"] "" none (fun _ => pure ())`; (3) phase A:
the owner lane attempts the release.

**Then:** the stdout records show, in order:

* `process|bracket|route=pinned|case=body|lane=<owner>` — the body's firing lane, bound to the run's owner
  worker index (worker `1`);
* `process|spawn|route=pinned|case=body|result=ok|pid=<decimal>|lane=<owner>` — the phase-A successful pinned
  spawn's record, the same-run affirmative control for the refused attempt's spawn-record absence detector;
* `process|bracket|route=pinned|case=body|result=ok` — the bracket returned the body's value;
* `process|bracket|route=pinned|case=no-carrier-loop|result=refused|message=Process.spawnPinned: pinned spawn requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn`
  with no `pid` — the byte-exact wording `spawnPinned` itself produces, and a `process|spawn|` record for this
  refused attempt does not exist (the refusal precedes any native submission, so no real child was spawned);
  the same per-case spawn-record detector finds phase A's `case=body` spawn record, proving the absence detector
  finds the record shape when present;
* `process|release|route=pinned|case=teardown|attempt=1|result=ok` with the FIFO writer held — the pinned
  teardown reaped the child.

The record set is parsed structurally; a missing, repeated, malformed, empty or out-of-order record or field, a
wrong body lane or spawn lane, a refusal with different wording or a `pid`, a spawn record for the refused
attempt, or a refused release fails the `Then`.

**Base observation:** `new surface` (same base-absence observation and affirmative controls as SS1).

**Limits:** the teardown wait's wake lane is unasserted — a pinned wait whose terminal result is already
retained resumes inline on the registering step, so any firing-lane observation of the bracket's return is
scheduler-dependent; the owner-lane wake fact for a parked wait stays PP1C's registration-gated evidence and
PP4's, which the docs cite. The teardown's wait is internal to the bracket, so that choreography cannot be
reproduced from public records.

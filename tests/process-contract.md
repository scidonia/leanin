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

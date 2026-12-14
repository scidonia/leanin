# Buffered-writer checks

The subject is `LeanIn.Net.BufferedWriter`, a writer over `LeanIn.Net.ConnectedStream ε α` that buffers what a
caller hands it and submits the buffered batch to the carrier. Its constructor takes a byte threshold: a write
that brings the buffered total to at least the threshold submits the whole accumulated batch, and a threshold of
zero submits every nonempty write immediately. An explicit `flush` submits the buffer and then flushes the
carrier. A normal `close` drains the buffer, calls the carrier's own flush, and then always attempts the
carrier's close even when that flush failed.

Every operation reports on `LeanIn.Net.WriterError ε`: a carrier failure keeps its own typed value as `.stream`,
a carrier write that accepted no bytes is `.noProgress`, an operation after close is `.closed`, and a second
operation while one is in flight is `.busy`.

A carrier `write` or `flush` failure reported as `.stream ε` is terminal: the carrier may have accepted an
unknown prefix before it failed, so the writer does not guess at a suffix or retry it. The writer stores that
stream value; later `write` and `flush` calls return the stored value without touching the carrier; and `close`
skips its drain and carrier flush, makes exactly one carrier-close attempt, returns the stored value if that
close succeeds or the carrier-close error if it fails, and then marks the writer closed. A carrier flush failure
during a normal close is stored the same way: the close still attempts the carrier close, returns the stored
flush error if that close succeeds or the carrier-close error if it fails, and then marks the writer closed. A
carrier-close error therefore wins over the stored error, a repeated close is an idempotent success, and after
the close `write` and `flush` return `.closed`.

A zero-byte acceptance is different: `.noProgress` is retryable because the accepted count is known to be zero,
and `close` reports it while still closing the carrier. A drain that fails with `.noProgress`, a typed write
error, or an already-stored failure does not proceed to the carrier flush; the carrier close is still attempted
once, and a close failure takes precedence over the drain's failure.

Cancellation is outside those failure states. A caller that cancels a parked `write`, `flush` or `close` does not
run that operation's release. The admission stays held, so every later public operation on that handle returns
`.busy`; the batch that operation had taken is not restored; and the handle is not retryable, so the caller must
discard both the writer and its carrier. Carrier progress is indeterminate. This is the fail-closed limitation,
not a cancellation-recovery promise; the `cancel-parked` check below exercises the public-boundary outcome.

`LeanIn.Exe.BufWriterTest` is the test-only consumer these checks drive. Each mode prints one structured stdout
`bufWriterTest|<mode>|field=value` record; `tests/buf-writer.sh` parses the named fields and owns the assertions.
The fake carrier is deterministic and in-process: it records the bytes it actually accepted, the carrier write
calls that carried them, its flush calls, its close calls, and an ordered event log. Its write plan can accept a
chosen prefix, accept zero bytes, or fail with a fixed typed error; its flush and close outcomes are independently
controlled. The overlap check parks the first carrier write on a `Join`, so an overlapping operation is
deterministic rather than timing-dependent. The `cancel-parked` check parks a carrier write, flush, or close on
per-case `Join` cells, cancels the parked task, awaits its sentinel, resolves its release `Join`, drives one
zero-delay `HarnessClock` turn under `Runtime.runVirtual`, and then observes the abandoned handle.

## Building and running

On a fresh checkout, build the test executable before running any check:

```
nix develop -c lake build bufWriterTest
```

Run one check from the repository root:

```
nix develop -c bash tests/buf-writer.sh threshold
```

The other names are `zero-threshold`, `flush`, `flush-error`, `partial-zero`, `close-order`, `close-failure`,
`closed`, `overlap`, `write-error`, and `cancel-parked`. The script's exit status classifies the run exactly:

| status | classification |
| --- | --- |
| `0` | the check passed |
| `1` | the check's own `Then` assertion failed (a missing, malformed or empty record or field) |
| `2` | setup or subject IO failed, including an explicit `bufWriterTest|<mode>|error=...` record |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

Status `1` covers a missing, repeated, malformed or empty `bufWriterTest` record or required field. Status `2`
covers a missing build executable, an unusable invocation, an explicit top-level
`bufWriterTest|<mode>|error=...` record, or GNU `timeout` failing to run the subject (its own statuses
`125`-`127`). The explicit top-level record is a subject IO/setup failure, distinct from an assertion-level
missing, malformed or empty record or field.

`124` and `137` are neither a `Then` failure nor a setup failure: the subject produced no record to assert
against, and the fixture reports the expiry on stderr as `buf-writer: WATCHDOG EXPIRED` (SIGKILL as
`buf-writer: TERMINATED`) rather than folding it into an outcome. The invocation is bounded by `LEANIN_WATCHDOG`
seconds (default `60`).

## The fixture

The fake carrier accepts the whole submitted buffer unless a write plan is present: the plan's steps accept at
most a chosen count, accept zero, or fail with a fixed `IO.userError` text. A fail-after step records an accepted
prefix in the same carrier call and then returns that error without a count, as the single event
`write-failed-after:<prefix>:<text>`. The fake can also be told to fail a flush or a close. Refusals use fixed
text, so a record's `.stream` value can be compared exactly. Accepted bytes are appended to the sink once; a
zero-byte acceptance is recorded as the event `write:0` and increments the carrier write count without adding a
byte. A failed write records the bytes it was offered in `failedOffered`, separate from the accepted sink, so a
check binds the offered input without inferring an accepted count. The overlap check gives the fake two `Join`
cells: the parked write resolves
the first once it is inside the carrier write, and the check releases the second only after it has issued its
overlapping operations. The `cancel-parked` check gives each parked case its own entry and release `Join`; after
cancellation the release is resolved and one zero-delay `HarnessClock` turn is driven, so the skipped
continuation reaches the token check. No check reaches an external network or a live clock.

## threshold — reaching the threshold submits the accumulated batch

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `threshold` mode; the check does not
call internal writer functions.

**Given:** a writer over the fake carrier with threshold `5`, and a carrier whose write accepts every offered
byte.

**When:** the caller writes `ab`, then `cde`.

**Then:** the single `bufWriterTest|threshold|...` record has `first=ok:2`, `firstWritten=none`, and
`firstWrites=0`: the first write buffered two bytes and the carrier received nothing. The second has
`second=ok:3`, `submitted=abcde`, and `submits=1`: the whole accumulated batch reached the carrier once, in
order, when the threshold was reached.

## zero-threshold — zero threshold submits each nonempty write

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `zero-threshold` mode.

**Given:** a writer with threshold `0` and a carrier whose write accepts every offered byte.

**When:** the caller writes `ab`, then `cd`.

**Then:** `first=ok:2`, `afterFirst=ab`, and `firstSubmits=1` after the first write; `second=ok:2`,
`afterSecond=abcd`, and `secondSubmits=2` after the second. Each nonempty write was submitted on its own, in
order, and the public results are the input byte counts.

## flush — an explicit flush submits pending bytes before the carrier flush

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `flush` mode.

**Given:** a writer with threshold `8`, a carrier whose write and flush succeed, and the pending word `flush`.

**When:** the caller writes `flush`, then calls public `flush`.

**Then:** `write=ok:5` and `buffered=none` before the flush; `flush=ok`, `submitted=flush`, `flushes=1`, and
`events=write:flush,flush` after it. The ordered events bind the accepted write before exactly one carrier-flush
event.

## flush-error — typed failures during a flush are stored and later operations report them

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `flush-error` mode.

**Given:** two independent cases. In the first, pending bytes `data`, a carrier write that accepts them, and a
carrier flush that fails with `flush-refused`. In the second, pending bytes `data` and a scripted carrier write
that returns `write-refused` and accepts no bytes when the flush drains.

**When:** for each case the caller invokes public `flush`, then public `write` and `flush` while failed, closes
the writer, then invokes public `write`, public `flush`, and public `close` again.

**Then:** the first case is the positive flush control: `write=ok:4`, `buffered=none`,
`flush=stream:flush-refused`, `submitted=data`, `flushes=0`, `events=write:data,flush-failed`, and
`secondFlushCalls=1` with `closeAfterStoredFlushCalls=1`, so a carrier flush was affirmatively exercised. While
failed and open, `secondWrite=stream:flush-refused` with `secondWritten=data` and `secondWriteCalls=1`; the close
returns `closeAfterStored=stream:flush-refused` with `closeAfterStoredWriteCalls=1` and
`closeAfterStoredEvents=write:data,flush-failed,close`; after it, `postCloseWrite=closed`,
`postCloseFlush=closed`, and `reClose=ok` with `reCloseAttempts=1`.

The second case returns `drainFail=stream:write-refused` with `drainFailBuffered=none`,
`drainFailOffered=data`, `drainFailWriteCalls=1`, `drainFailFlushCalls=0`, and
`drainFailEvents=write-failed:write-refused,close`: the carrier was offered `data` and accepted none of it, so the
offered input and the accepted sink are bound separately and no accepted count is inferred; no carrier flush ran.
While failed and open, `drainFailSecondWrite=stream:write-refused`
with `drainFailSecondWriteCalls=1`, and `drainFailSecondFlush=stream:write-refused` with
`drainFailSecondFlushCalls=0`: neither touched the carrier. The close returns
`drainFailClose=stream:write-refused` with `drainFailCloseAttempts=1`, `drainFailCloseWriteCalls=1`,
`drainFailCloseFlushCalls=0`, and `drainFailCloseEvents=write-failed:write-refused,close`: it skipped the drain
and carrier flush and made one carrier close. `drainFailPostWrite=closed`, `drainFailPostFlush=closed`, and
`drainFailReClose=ok` with `drainFailReCloseAttempts=1` complete the second case.

## partial-zero — partial acceptance then zero progress preserves the suffix

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `partial-zero` mode.

**Given:** a writer with threshold `8` and buffered bytes `abcd`; a scripted carrier that accepts two bytes, then
accepts zero, then accepts the remaining bytes on a later public operation. A third carrier write during the
first operation is scripted to fail with `unexpected-retry`.

**When:** the caller invokes public `flush`, then invokes public `flush` again after the first result.

**Then:** the first result is `first=noProgress` with `firstSubmitted=ab`, `firstWriteCalls=2`,
`firstFlushes=0`, and `firstEvents=write:ab,write:0`: exactly two carrier writes ran and only the accepted prefix
reached the carrier, so the zero result was not spun or retried inside the first flush. The retry has `retry=ok`,
`retrySubmitted=abcd`, `retryWriteCalls=3`, `retryFlushes=1`, and `retryEvents=write:ab,write:0,write:cd,flush`:
the known suffix followed the accepted prefix, in order, with no byte lost or duplicated.

## close-order — close submits, flushes, then closes the carrier

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `close-order` mode.

**Given:** a writer with threshold `8`, buffered bytes `bye`, and a carrier whose write, flush, and close succeed.

**When:** the caller invokes public `close`.

**Then:** `write=ok:3` and `pending=none` before the close; `close=ok`, `submitted=bye`, `flushes=1`,
`events=write:bye,flush,close`, and `closeAttempts=1` after it. The ordered events prove the pending bytes were
submitted, then the carrier was flushed, and only then was the carrier closed; the close ran exactly once.

## close-failure — close attempts cleanup and preserves the selected failure

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `close-failure` mode.

**Given:** seven close cases. In the first, the drain accepts two bytes and then fails with `write-refused`, and
the carrier close succeeds. In the second, the drain accepts zero bytes, and the carrier close succeeds. In the
third, the drain succeeds, the carrier flush fails with `flush-refused`, and the carrier close succeeds. In the
fourth, a prior public write has stored `.stream write-refused`, and the carrier close fails with
`close-refused`. In the fifth, the drain accepts zero bytes and the carrier close fails with `close-refused`.
In the sixth, the drain write fails with `write-refused` during this close and the carrier close fails with
`close-refused`. In the seventh, the drain succeeds, the carrier flush fails with `flush-refused` during this
close, and the carrier close fails with `close-refused`.

**When:** the caller invokes public `close` on each; the fourth case first performs the public write that stores
the terminal error.

**Then:** the first result is `prefix=stream:write-refused` with `prefixWritten=ab`, `prefixWriteCalls=2` (the
prefix was committed once and never retried), `prefixFlushCalls=0`, `prefixCloseAttempts=1`, and
`prefixEvents=write:ab,write-failed:write-refused,close`. The second is `noProgress=noProgress` with
`noProgressWritten=none`, `noProgressWriteCalls=1`, `noProgressFlushCalls=0`, `noProgressCloseAttempts=1`, and
`noProgressEvents=write:0,close`. The third is `flushError=stream:flush-refused` with `flushErrorWritten=data`,
`flushErrorFlushCalls=1`, `flushErrorCloseAttempts=1`, and `flushErrorEvents=write:data,flush-failed,close`: the
carrier close was still attempted and the stored flush error was returned. The fourth has
`closeErrorStored=stream:write-refused` and returns `closeError=stream:close-refused`, taking precedence over the
stored error, with `closeErrorWritten=ab`, `closeErrorWriteCalls=2`, `closeErrorFlushCalls=0`,
`closeErrorCloseAttempts=1`, and `closeErrorEvents=write:ab,write-failed:write-refused,close-failed`: no drain or
flush ran after the prior failure. The fifth returns `noProgressCloseError=stream:close-refused`, again taking
precedence, with `noProgressCloseErrorWritten=none`, `noProgressCloseErrorWriteCalls=1`,
`noProgressCloseErrorFlushCalls=0`, `noProgressCloseErrorAttempts=1`, and
`noProgressCloseErrorEvents=write:0,close-failed`. The sixth returns
`drainAndCloseFail=stream:close-refused`, so the close error wins over the drain failure, with
`drainAndCloseFailWritten=none`, `drainAndCloseFailWriteCalls=1`, `drainAndCloseFailFlushCalls=0`,
`drainAndCloseFailCloseAttempts=1`, and `drainAndCloseFailEvents=write-failed:write-refused,close-failed`;
`drainAndCloseFailPostWrite=closed`, `drainAndCloseFailPostFlush=closed`, and
`drainAndCloseFailReClose=ok` with `drainAndCloseFailReCloseAttempts=1` show the failed close left the writer
closed and added no carrier call. The seventh returns `flushAndCloseFail=stream:close-refused`, again the close
error over the carrier flush error, with `flushAndCloseFailWritten=data`, `flushAndCloseFailWriteCalls=1`,
`flushAndCloseFailFlushCalls=1`, `flushAndCloseFailCloseAttempts=1`, and
`flushAndCloseFailEvents=write:data,flush-failed,close-failed`; `flushAndCloseFailPostWrite=closed`,
`flushAndCloseFailPostFlush=closed`, and `flushAndCloseFailReClose=ok` with
`flushAndCloseFailReCloseAttempts=1` show the same. Every case records one carrier-close attempt, no failed drain
proceeds to the carrier flush, and no typed error is retried.

## closed — a closed writer refuses further operations and a repeated close is harmless

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `closed` mode.

**Given:** a writer with threshold `1` and a carrier whose write, flush, and close succeed.

**When:** the caller writes `control`, closes the writer, then calls public `write`, public `flush`, and public
`close` again.

**Then:** `write=ok:7`, `afterWrite=control`, and `writeCallsAfterWrite=1`: the threshold submitted `control` at
once, and the fake's sink records those bytes exactly once. The close then emits `flush,close` with no pending
writer bytes; `firstClose=ok`; `writeAfter=closed` and `flushAfter=closed`; `reClose=ok`; and the final counts are
`writeCalls=1`, `flushCalls=1`, `flushes=1`, `closeAttempts=1`, with `events=write:control,flush,close`. The sink
and event log are the positive write control: a post-close write would appear there, so the unchanged
`writeCalls=1` and event sequence show the later write and flush never reached the carrier.

## overlap — each overlapping operation is refused while a write is parked

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `overlap` mode.

**Given:** a writer with threshold `4` and a fake whose first carrier write signals entry and waits on a `Join`
until released; the caller starts a threshold-triggered public write of `hold`.

**When:** the caller waits for the fake's entry signal, then calls public `write` with `late`, public `flush`,
and public `close` before releasing the fake; it then releases the fake, awaits the first write, and calls public
`flush` and `close` as healthy controls.

**Then:** `write=busy`, `flush=busy`, and `close=busy` are each bound from their own result; `whileParked=none`,
`whileWriteCalls=0`, `whileFlushCalls=0`, and `whileCloseCalls=0` show no overlapping operation reached the
carrier. After the release, `first=ok:4`, `submitted=hold`, and `submits=1` show the admitted write's four bytes
reached the carrier exactly once and in order. The caller then performs a successful control public `flush` and
`close`: `controlFlush=ok`, `controlClose=ok`, `flushes=2`, `closeAttempts=1`, and
`events=write:hold,flush,flush,close`. The two flush events are the control flush and the healthy close's flush,
followed by the close, so the same flush and close detectors that recorded the busy refusals also observe real
carrier operations in the same invocation.

## write-error — an unknown-prefix write failure is terminal

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `write-error` mode.

**Given:** a writer with threshold `4`; a control write the fake accepts wholly, a control public flush, and then
a scripted carrier write that records the accepted prefix `ab` and fails with `write-refused` in the same
invocation, without returning a count.

**When:** the caller writes `test` and flushes, then triggers the failing write with `abcd`, calls public `write`
and `flush` while failed, closes the writer, and calls public `write`, `flush`, and `close` again.

**Then:** the control write returns `controlWrite=ok:4` with `controlWritten=test` and
`controlWriteCalls=1`; the control flush is `controlFlush=ok` with `controlFlushCalls=1` and
`controlEvents=write:test,flush`. The failing write returns `storedWrite=stream:write-refused`: the same carrier
call recorded the prefix, so `storedWritten=testab`, `storedWrites=2`, and `storedWriteCalls=2`. While failed and
open, `secondWrite=stream:write-refused` with `secondWritten=testab` and `secondWriteCalls=2`, and
`secondFlush=stream:write-refused` with `secondFlushCalls=1`: neither detector advanced beyond its positive
control. The close returns `closeAfterStored=stream:write-refused` with `closeAfterStoredAttempts=1`,
`closeAfterStoredWriteCalls=2`, `closeAfterStoredFlushCalls=1`, and
`closeAfterStoredEvents=write:test,flush,write-failed-after:ab:write-refused,close`: it skipped the drain and
carrier flush and made one carrier close. `reCloseAfterStored=ok` with `reCloseAfterStoredAttempts=1`, and
`postCloseWrite=closed` with `postCloseFlush=closed`.

## cancel-parked — cancelling a parked operation abandons the handle

**Actor:** a downstream Lean application caller using the test-only `bufWriterTest` executable.

**Boundary:** the supported shell command, which launches the executable's `cancel-parked` mode.

**Given:** a healthy control writer, then three fresh writers whose carrier write, carrier flush, or carrier
close parks on per-case `Join` cells. The write case parks before accepting bytes; the flush case records the
drain write and then parks the carrier flush; the close case records the drain write and the carrier flush, then
parks the carrier close.

**When:** for each case the caller starts the public operation, waits for the fake's entry signal, cancels the
task with the supplied `stream:cancel-sentinel`, awaits the handle, resolves that operation's release `Join`,
drives one zero-delay `HarnessClock` turn under `Runtime.runVirtual`, then calls public `write`, public `flush`,
and public `close`.

**Then:** the control record has `controlWrite=ok:7`, `controlFlush=ok`, `controlClose=ok`,
`controlWritten=control`, `controlWriteCalls=1`, `controlFlushCalls=2`, `controlCloseCalls=1`, and
`controlEvents=write:control,flush,flush,close`. Each case's awaited sentinel is `stream:cancel-sentinel`
(`writeCaseCancelled`, `flushCaseCancelled`, `closeCaseCancelled`). The write case's before, after-turn, and
final snapshots are `none`, `0`, `0`, `0`, `none`; the flush case's are `data`, `1`, `0`, `0`, `write:data`;
the close case's are `data`, `1`, `1`, `0`, `write:data,flush`. The after-turn comparison is the fence: the
release is resolved and one scheduling turn runs, so a cancelled continuation that had not yet been discarded
would reach the fake and advance these fields; instead the skipped token check leaves them unchanged. Only after
that turn does every public `write`, `flush`, and `close` return `busy`, with the final snapshots still equal to
the before snapshots. The writer and carrier are abandoned. No sleep, internal buffer inspection, or inferred
accepted count from the cancelled call is used.

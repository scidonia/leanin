# Service runtime contract

The public executable is `controls`, in its `--service-runtime-contract` mode. It drives the runtime primitives the NATS service shell needs: the closeable channel with its drain, the outstanding-work wait, and the reader lifecycle §6.1 of `docs/nats-transport-plan.md` decided. R3 uses no clock at all; R1 uses one harness-clock yield to let woken senders run; R2 uses a harness clock and promises. No socket, no live clock, no real sleep.

Command: `nix develop -c lake build controls` (the fixture builds it), then `nix develop -c bash tests/service-runtime-contract.sh R1` (also `R2`, `R3`).

## R1 — a closed channel drains before it reports closed

**Actor.** The `controls` executable driving a `LeanIn.Task.Sync.Channel` from spawned computations on one carrier.

**Boundary.** `nix develop -c bash tests/service-runtime-contract.sh R1`, which runs `./.lake/build/bin/controls --service-runtime-contract R1` and asserts on the one `serviceChannel|` record. No private field is read; every compared value is a named field of that record.

**Given.** A channel of capacity 2 and four spawned senders, each of which resolves its own start promise and then calls `send` with a distinct value; and a second channel of capacity 2 with one spawned sender of the values 1, 2, 3, whose third send parks. A third channel of capacity 1 is the affirmative control for the closed-channel detectors.

**When.** The senders have all entered `send` (each start promise was awaited), so the channel is full and two senders are parked. The channel is closed, and closed a second time; the receiver drains it; a further send and receive are attempted. Then the single sender's three values are received, its channel is closed, and it is received from once more.

**Then.** `acceptedCount = 2`; `parkedBeforeClose = 2` (the detector sees the parked senders before the close, so its later absence is not vacuous); `noSenderParked = true` (every sender handle is resolved after the close); `closedSenders = 2` (the two parked senders were refused with `SendResult.closed`, not silently dropped and not left parked); `drained` is exactly `acceptedValues`, in the same sorted order, and `valuesMatch = true` (queued values stay readable after the close, and the drain returns them before it reports closed); `drainClosed = true` (the *next* receive reports `RecvResult.closed`, distinctly from a value); `secondClose = true` (a second close, issued after the queue has drained, leaves the channel reporting closed rather than reopening it or failing); `sendAfterClose = closed` and `nothingEnqueuedAfterClose = true` (a send after close is refused and leaves nothing queued); `ctlOpen = value`, `ctlClosed = closed`, `ctlSendAfter = closed` (the affirmative control: on an open channel the same probes report a value and an accepted send, so the closed detectors distinguish open from closed); `fifo = [1,2,3]` and `fifoClosed = true` (one sender's values arrive in enqueue order, then the close is observed).

**Why.** The service shell drains a reader's queue on shutdown: values accepted before the close must not be lost, the end of the queue must be distinguishable from a value, a parked sender must not be stranded, and a second close must be harmless.

## R2 — a spawned consumer's cancel cancels only its wait, and closing the carrier retires the reader

**Actor.** The `controls` executable, with a reader computation that owns each read and a consumer spawned on `LeanIn.Net.ReadSlot.recv?`.

**Boundary.** `nix develop -c bash tests/service-runtime-contract.sh R2`, which runs `./.lake/build/bin/controls --service-runtime-contract R2` and asserts on the one `serviceReader|` record.

**Given.** A `LeanIn.Net.ReadSlot`; a reader spawned on it that awaits its own read's completion (a promise) and publishes what the read returns, retiring when a publication is refused; a consumer spawned on `recv?` with a stop handle; the harness clock.

**When.** The consumer is parked on the empty slot and the stop handle is resolved. The read then completes and a second consumer takes the published bytes. A third consumer reads with a deadline and expires. The slot is closed, the reader's final read completes, and its publication is refused.

**Then.** `stopStopped = true` (the stopped read returns `.ok none`); `stopBound = true` (it returns with no harness-clock advance, so the wait did not depend on the stalled read or a timer); `stopKept = true` (the bytes the reader publishes after the stop are taken by the next read, so the cancelled wait consumed nothing); `readerAliveAfterStop = true` (the reader is still parked after the stop — the stop cancelled the consumer's wait, not the reader); `deadlineExpired = true`, `deadlineBound = true` (the clock advanced exactly to the stated deadline), `deadlineKept = true` (the deadline also consumes nothing); `readerAliveBeforeClose = true` (the reader is still parked at its read when the close is issued); `readerCompleted = true` and `readerRetired = true` (the same `Join.value?` handle check that read the reader as parked after the stop sees it complete after the close, and the reader's publication was refused with `.error .closed`).

**Why, and what the wording asserts.** `docs/nats-transport-plan.md` §6.1 decided that the reader owns the parked socket read and a consumer's stop or deadline cancels only the consumer's **readiness wait**, never the reader or a dequeue. R2 therefore asserts the decided shape — a spawned consumer cancelled against the slot returns within a bound and consumes nothing, and closing the carrier retires the reader at its next publication — and deliberately does **not** assert the superseded "cancel the parked read" shape. The two clauses about absence have affirmative controls in the same run: `stopBound` is paired with `deadlineBound`, where the same clock detector sees the advance; and `readerAliveAfterStop` is paired with `readerCompleted`, where the same handle detector sees the reader complete after the close. `readerRetired` states the separate proposition that the publication itself is refused.

## R3 — outstanding work is counted and waited for, and a failing handler is still counted out

**Actor.** The `controls` executable running a service-shaped shell on `LeanIn.Task.Sync.WaitGroup` and `Channel`.

**Boundary.** `nix develop -c bash tests/service-runtime-contract.sh R3`, which runs `./.lake/build/bin/controls --service-runtime-contract R3` and asserts on the one `serviceWait|` record.

**Given.** A wait group; one channel of capacity 4; four spawned handlers, three of which publish a distinct value and finish and one of which fails before publishing; a waiter computation spawned before the handlers; a gate the handlers park on; and a zero-count wait performed before any work is added.

**When.** Every handler has entered and parked (the last one resolves the all-entered promise), the group's waiter is observed, the gate is opened, `wait` returns, and the channel is closed and drained. A fresh group then receives a `done` with nothing outstanding, and a second group receives a matched `add`/`done`.

**Then.** `zeroWait = true` (waiting on a group with nothing outstanding returns in its own step); `waitBlockedWhileOutstanding = true` (the waiter had not returned while four handlers were outstanding); `waitReturned = true` (it returns once they are done, the affirmative control for the previous clause); `allFinished = 3` and `failureCounted = 1` (the three successful handlers published and the failed one's failure was caught at its own boundary); `pendingAfter = 0` and `pendingAtReturn = 0` (the count reached zero, and the waiter read it as zero); `drained = [100,101,102]` and `drainedMatch = true` (everything the handlers published is still readable after the close); `overdone = refused` (a `done` with nothing outstanding is refused loudly) and `normalDone = accepted` (the affirmative control: a matched `done` is accepted).

**Why.** The service shell must not accept a connection whose handler is not counted, must wait for every accepted handler and its publish attempt before closing, must not lose the count when a handler fails, and must not silently underflow its outstanding count.

## Limits

The checks observe the primitives through the executable's records. R1 does not read the channel's private state: its claims are the send results and the received values, and the "no sender parked" clause is read from the spawned senders' own handles. R2 does not exercise a carrier's socket path: the reader's read is a promise, and the scenario asserts the slot's ownership rule through the reader and the consumers. R3 does not measure scheduling latency; `zeroWait` observes that the continuation ran in the same step, not a wall-clock bound.

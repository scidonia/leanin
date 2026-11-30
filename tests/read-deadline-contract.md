# Read-deadline byte loss — behaviour checks

A read's stall deadline and the read's completion are two answers to one parked operation. The deadline can win
by the driver's sweep taking the read's registration and resuming it as timed out while the shim keeps the read
armed. What happens to the bytes that read was waiting for is the subject here: they must remain readable by the
next read, not be consumed with nobody to hand them to.

```sh
nix develop -c bash tests/read-deadline-contract.sh T7
```

The fixture is `tests/read-deadline-contract.sh`. Its `When` is one invocation of
`lake exe controls --runtime-read-deadline --port <port> --payload <bytes>` against a local Python peer that
accepts two connections, sends the payload on each, and closes. No external network is involved.

**The order is scripted, not timed.** The loss depends on whether the read's completion is dispatched before or
after the caller resubmits, so a socket-timing check would be deciding the scenario by a race. The mode reaches
the same production operations through the driver's public entry points and decides when the driver runs:

1. both runs read one byte normally, then ask for the remainder under a stall deadline;
2. in the expiring run the first read completes but the shim's handle stays armed, so the payload's remainder
   moves into the shim's own buffer with no read pending;
3. the expiring run submits a stall read whose deadline is already due and drives the sweep, which takes that
   read's registration and resumes it as timed out;
4. a second driver step applies the queued submission, dispatching the completion of the read the sweep left
   armed with no registration to receive it;
5. a third read then asks the same connection for what is left.

The mode withdraws, repairs and re-delivers nothing: the sweep, the submission and the read are the production
operations. The control run performs steps 1 and 5 with a deadline far beyond the run, so no sweep intervenes.

## T7 — a sweep that fires while a read is parked does not drop the read's bytes

**Actor.** An executable client of `Runtime.Io`: the `controls` executable running one fresh single-carrier
executor on harness-free, live-loopback connections to a local peer.

**Boundary.** One invocation of `nix develop -c bash tests/read-deadline-contract.sh T7`, which runs
`lake exe controls --runtime-read-deadline` and reads its two `readDeadline|` records: the affirmative control
and the expiring run.

**Given.** A peer that sends the payload `read-deadline-bytes` on each connection and then closes. Two fresh
connections. In both runs, one read of one byte completes, and the still-armed shim read moves the rest of the
payload into the connection's buffer where it waits with no read pending. The control's stall deadline is far
beyond the run; the expiring run's is already due.

**When.** The control submits a stall read for the remainder and drives the loop until it completes, with no
expiry intervening. The expiring run submits the same read with a deadline already due, drives the sweep (which
takes the registration and reports the timeout), drives once more so the queued submission's completion is
delivered, then submits a plain read for what remains and drives until it completes.

**Then.** Each record carries `run`, `head`, `rest`, `expired` and `registry`, each bound to its own named field.
`head` is the first byte the run's opening read consumed, so it is the same byte in both runs. In the expiring
run `expired` is `true` — the scripted sweep happened — and `rest` is exactly the payload's remainder: the bytes
the expiring read was parked on were still there for the next read. `registry` is `0` after both runs: the sweep
took the registration rather than stranding it, and nothing was delivered twice.

The affirmative control is a required precondition: the control run's record must satisfy the same detector with
`expired=false` and the same remainder. A control that cannot read the bytes says nothing about the expiring
run, so its failure is reported as a setup error rather than as this `Then`.

**Why.** Requirements §5 and §3.2: "a read that loses a race must either be canceled before consuming bytes or
preserve the bytes for the next read; silent loss is a defect." A timed-out read that instead consumes the
bytes reports a timeout and silently truncates the stream: the caller retries and sees the tail of the
connection as if the lost bytes never arrived. The pair of records binds the same bytes to the same detector
with and without the expiry, so the expiry is what the difference is attributable to.

The shell exercises the detector inside the same invocation: it accepts a well-formed record and rejects
near misses — a recorded end of stream, a remainder with a byte added, a remainder with a byte removed, the
wrong expiry flag, a stranded registration, the wrong run, a missing field, a repeated field, the wrong first
byte, and an empty remainder. The empty remainder is how a completed-but-byte-less read would appear, and the
end of stream is exactly what the defect produced before the fix.

## Limits

The checks run on Linux loopback and observe the public executable's stdout and exit status. They do not
observe libuv internals, and the buffer's own capacity bound (`MAX_BUF`) is not exercised. The scripted order
covers the sweep and the withdraw-then-resume shape; it does not exercise `recvTimeoutRaw`'s first-wins guard
when a clock is advanced concurrently from another thread, where the guard can discard a completion that has
already been taken. A bounded watchdog only bounds a hang; it does not establish timing or causality.

# Handler placement on a carrier

The public boundary is the `server` executable (`LeanIn/Exe/Server.lean`). It serves `count=N` connections and
exits; for each handled request it prints one record on its own output:

```
  <method> <target> -> 200, on carrier <handlerTid>, pump <pumpTid|none>
```

`handlerTid` is `IO.getTID` read by the handler while it runs the request. `pumpTid` is
`Runtime.Io.pumpTid?`, the OS thread id the socket-loop driver recorded inside its own task when it started,
or `none` when no driver is running. Both are read in the same handler step, so one record relates the carrier
that ran the handler to the thread that was driving the socket loop at that moment.

The fixture uses two test-only selectors, and neither is a default server behaviour. `test-clock` installs a
static `Runtime.HarnessClock` for the driver's read deadlines: the deadlines are armed on that clock, no live
clock is read, and the fixture never advances it, so a deadline cannot fire before the exchange ends.
`--handler-rendezvous` parks each handler after it prints its record until two handlers have arrived, and the
second arrival resumes both. The wait is the handler machine's own suspension, so a parked handler does not
hold a carrier, and no wall-clock or elapsed-time wait is involved. Absent the selectors, ordinary request
handling is unchanged.

## HT1 — two concurrent requests on a `workers=2` server run on distinct carriers, one of which drives the loop

**Actor:** two HTTP clients connecting to one `server` process started as
`server <port> workers=2 count=2 test-clock --handler-rendezvous`.

**When:** the fixture establishes both loopback connections, sends one request on each without waiting for the
first response, reads both responses, and lets the server exit. Both handlers reach the rendezvous before
either returns, so both requests are in flight at the same time.

**Then:** the server output contains exactly two handler records. Their `handlerTid` fields are distinct
decimal numbers; the two `pumpTid` fields are the same decimal number and are not `none`; and exactly one of
the two records has `handlerTid` equal to its `pumpTid`. The two `200 OK` responses and the server's own `0`
exit are the setup of the exchange: a build, startup, connection, response or record problem is a setup error
(exit 2), never this scenario's failure.

**Why:** the multi-carrier server exists to run handlers on its carriers, and the listener's loop is one of
those carriers rather than a separate driver. Two concurrent handlers must be placed on two carrier threads,
and the thread driving the listener's loop must be one of the two carriers that ran them. A server that serves
both handler steps on one dedicated loop thread reports one handler id, and a server whose loop thread is not
one of the handler carriers reports an equality on both records or on neither.

## The affirmative control (same invocation)

Before HT1, the fixture runs the same two-request exchange against
`server <port> workers=1 count=2 test-clock` without the rendezvous. With one carrier both records must report
the same decimal `handlerTid`, and both records must report the same decimal `pumpTid`, which is not `none`.
The fixture makes no equality assertion between the handler and pump fields: on one carrier the two are
expected to agree, and asserting it here would add a clause HT1 does not rely on. What the control establishes
is that the parser reads both numeric fields from both records, that two requests in one exchange were both
served, and that the pump reading is stable across them — so HT1's "the two pump fields are the same", "not
`none`", and "exactly one record names the loop thread" clauses cannot be satisfied by an unread, absent or
moving field. A control that does not hold is a false affirmative control and is reported as a setup error
(exit 2), never as HT1's failure.

## Command

```bash
nix develop -c bash tests/handler-thread-contract.sh HT1
```

The fixture builds `server` with `lake build server` and uses only loopback sockets. Exit status: `0` when the
control and HT1 both hold; `1` when HT1's handler-placement assertion fails; `2` on a setup error — the build,
the server's startup or exit status, the client exchange, an absent, repeated or malformed record, or a false
affirmative control.

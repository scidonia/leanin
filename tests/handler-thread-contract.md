# Handler placement on a carrier

The public boundary is the `server` executable (`LeanIn/Exe/Server.lean`). It serves `count=N` connections and
exits; for each handled request it prints one record on its own output:

```
  <method> <target> -> 200, on carrier <handlerTid>, pump <pumpTid|none>
```

`handlerTid` is `IO.getTID` read by the handler while it runs the request. `pumpTid` is `Runtime.Io.pumpTid?`, the
OS thread id the socket-loop pump recorded inside its own task when it started, or `none` when no pump is running.
Both are read in the same handler step, so one record relates the carrier that ran the handler to the thread that
was driving the socket loop at that moment.

The fixture starts the server with the test-only `--handler-sleep-ms=150` flag. The flag is opt-in and is not a
default server behaviour: after printing its record, the handler parks on a timer for the given number of
milliseconds. Absent, or given as `0`, ordinary request handling is unchanged. The park is a scheduling aid, not a
deadline: no assertion reads elapsed time, and the record is printed before the park, so a run observes the thread
that ran the handler's step, not the thread that later resumed it.

## HT1 — two requests on a `workers=2` server run on distinct carriers, neither the pump

**Actor:** two HTTP clients connecting to one `server` process started as
`server <port> workers=2 count=2 --handler-sleep-ms=150`.

**When:** the fixture establishes both loopback connections, sends one request on each without waiting for the
first response, reads both responses, and lets the server exit.

**Then:** the server output contains exactly two handler records; their `handlerTid` fields differ from each other,
and neither equals its record's `pumpTid`. The two `200 OK` responses and the server's own `0` exit are the setup
of the exchange: a build, startup, connection, response or record problem is a setup error (exit 2), never this
scenario's failure.

**Why:** the multi-carrier server exists to run handlers on its carriers rather than on the thread that drives the
socket loop, and a two-request exchange is the smallest workload in which two handler placements are observable.

## The affirmative control (same invocation)

Before HT1, the fixture runs the same two-request exchange against
`server <port> workers=1 count=2 --handler-sleep-ms=150`. On the single-carrier path one thread both drives the loop
and runs the handler, so each record must satisfy `handlerTid == pumpTid`. The fixture asserts exactly that with the
same record parser and the same equality predicate HT1 uses for "neither equals the pump".

The control is what makes the pump comparison non-vacuous: a parser or predicate that cannot observe equality — a
mis-read field, a `pump none` token, an equality test that never fires — fails the control, and the fixture reports
a false affirmative control as a setup error (exit 2) instead of claiming a red. The control is not a placement
assertion; it passes on the current single-loop path. It names the path it observes, so a later runtime that stops
having one thread both drive the loop and run the handler makes the control a scenario decision rather than a
silent pass.

## Command

```bash
nix develop -c bash tests/handler-thread-contract.sh HT1
```

The fixture builds `server` with `lake build server` and uses only loopback sockets. Exit status: `0` when the
control and HT1 both hold; `1` when HT1's handler-placement assertion fails; `2` on a setup error — the build, the
server's startup or exit status, the client exchange, an absent, repeated or malformed record, or a false
affirmative control.

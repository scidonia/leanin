# The carrier-loop boundary for self-stdio adoption

`LeanIn.Runtime.selfStdout` / `selfStdin` / `selfStderr` adopt a process standard descriptor on the calling
thread's registered carrier loop through `currentCarrierLoop?`, duplicating the descriptor with `npUvStdioDup`
and handing the duplicate to `adoptPipe` (`LeanIn/Runtime/Io.lean`). Plain `LeanIn.Runtime.run` branches on
`Io.hasListener`: with no listener bound it runs `Runtime.runFresh`, which creates, bootstraps and registers a
carrier loop for the calling thread and releases it in `finally`; with a listener bound it drives the
default-context loop, which is not a registered carrier loop of the calling thread (`LeanIn/Runtime/Basic.lean`).
`Runtime.withCarrierLoop` creates and registers the calling thread's loop for a continuation and drives it with
`Runtime.runOn`. This contract observes the boundary from outside: adoption succeeds under plain `Runtime.run`'s
fresh branch for the duration of the call and the adopted connection has no loop left after the call returns,
while `withCarrierLoop` + `runOn` adopts on the caller-owned loop's own native context.

The public executable is `controls`. Its `--loop-boundary` arm drives the two LB1 variants:

```
controls --loop-boundary <LB1 plain|carrier>
```

The fixture is `tests/loop-boundary-contract.sh`; it invokes the public executable and parses each record field
by field and each captured token line with a line detector. No network service, model or live clock is reached:
the only operating-system inputs are the driver's own standard descriptors and temporary files for captured
stdout/stderr. **Mock shape: none.**

Build the executable once, then run the scenario:

```sh
nix develop -c lake build controls
nix develop -c bash tests/loop-boundary-contract.sh LB1
```

## Records

```
record:loopboundary|case=LB1|variant=plain|outcome=<adopted|refused>|isAffinityNoCarrier=<yes|no>|error=<text|none>|loopContext=<n|none>|withinRunSend=<ok|failed|none>|withinRunBytes=<n>|withinRunError=<text|none>|postReturnSend=<ok|failed|none>|postReturnError=<text|none>
record:loopboundary|case=LB1|variant=carrier|outcome=<adopted|refused>|isAffinityNoCarrier=<yes|no>|error=<text|none>|loopContext=<n>|connContext=<n|none>|sameContext=<yes|no>|withinRunSend=<ok|failed|none>|withinRunBytes=<n>|withinRunError=<text|none>
```

The shell binds every compared value to its named field and rejects a missing, repeated, reordered, empty or
malformed field. Exit statuses: `0` the scenario's `Then` holds; `1` the scenario's own `Then` failed (a named
field relation did not hold, or the driver reported its own scenario assertion failed); `2` a setup condition
before the assertion (the executable is missing, an invocation failed, the watchdog expired, a record is
missing/repeated/malformed, or an affirmative control was false). The watchdog bounds a hang only and is never
the scenario's result.

## Base observation

The nominated base is `c7d0742f2bf44ad7647f976f23b41e6f00593ec4`. The behavior this contract pins already exists at
base, so there is no pre-fix red: the driver adds observations only and the library change carries no behavior
change. With the driver wired on the base tree and `nix develop -c lake build controls` green, the two discovery
invocations were run raw and printed:

`controls --loop-boundary LB1 plain` (exit `0`):

```
LB1-PLAIN-WITHIN:END
record:loopboundary|case=LB1|variant=plain|outcome=adopted|isAffinityNoCarrier=no|error=none|loopContext=1|withinRunSend=ok|withinRunBytes=21|withinRunError=none|postReturnSend=failed|postReturnError=Io: the libuv loop has been stopped
```

`controls --loop-boundary LB1 carrier` (exit `0`):

```
LB1-CARRIER-WITHIN:END
record:loopboundary|case=LB1|variant=carrier|outcome=adopted|isAffinityNoCarrier=no|error=none|loopContext=1|connContext=1|sameContext=yes|withinRunSend=ok|withinRunBytes=23|withinRunError=none
```

The plain invocation was repeated three times and printed the identical record line each time; its exit status
was `0` each time. The observed classification is therefore the conditional truth: plain `Runtime.run`'s fresh
branch owns a registered carrier loop for the call, so self-stdio adoption succeeds inside the call and a
within-run send lands on the real fd 1; the loop is released on return, so the post-return send is refused with
the stopped-loop error. `withCarrierLoop` + `runOn` adopts on the loop whose native handle is recorded as
`loopContext`, and the adopted connection's `Conn.nativeContext?` equals that handle.

**Reachability:** behavior pin on existing behavior (no pre-fix red — the boundary already exists at base and
this contract records its observed classification). No manufactured cut is staged.

## LB1 — adoption lifetime under plain `Runtime.run` and under `withCarrierLoop` + `runOn`

**Actor.** Two invocations of the public `controls` executable in one fixture run: `controls --loop-boundary LB1
plain` and `controls --loop-boundary LB1 carrier`, each on a one-worker `Sched.Executor.new LeanIn.Task.Item 256 1`.

**Boundary.** The process's own stdout capture held by the fixture: the record line and any bytes written
through the adopted connection's duplicate of fd 1.

**Given.** The plain invocation awaits `Runtime.selfStdout` inside a plain `Runtime.run` program; on adoption it
sends the fixed token `LB1-PLAIN-WITHIN:END\n` (21 bytes) through `LeanIn.Net.Pipe.connectedStream`, then after
the run returns attempts the fixed token `LB1-PLAIN-POST:END\n` through `connectedStream.write` inside a later
plain `Runtime.run`. The carrier invocation adopts `Runtime.selfStdout` inside
`Runtime.withCarrierLoop fun lp => Runtime.runOn lp e …`, records `lp.nativeHandle` and
`Runtime.Conn.nativeContext?` of the adopted connection, and sends `LB1-CARRIER-WITHIN:END\n` (23 bytes).

**When.** The fixture runs `nix develop -c bash tests/loop-boundary-contract.sh LB1`, invoking
`.lake/build/bin/controls --loop-boundary LB1 plain` and `.lake/build/bin/controls --loop-boundary LB1 carrier`
with stdout and stderr each captured to a temporary file, and binds each record's named fields with the same
field reader.

**Then.** For `plain`: the record has the plain shape with `variant=plain`, `outcome=adopted`,
`isAffinityNoCarrier=no`, `error=none`, decimal `loopContext`, `withinRunSend=ok`, `withinRunBytes=21`,
`withinRunError=none`, `postReturnSend=failed`, and `postReturnError=Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop`; the
captured stdout holds exactly one `LB1-PLAIN-WITHIN:END` line and zero `LB1-PLAIN-POST:END` lines. For `carrier`:
the record has the carrier shape with `variant=carrier`, `outcome=adopted`, `isAffinityNoCarrier=no`,
`error=none`, decimal `loopContext` and `connContext` equal to each other, `sameContext=yes`, `withinRunSend=ok`,
`withinRunBytes=23`, `withinRunError=none`; the captured stdout holds exactly one `LB1-CARRIER-WITHIN:END` line.

**Detector bindings.** Named record fields only: `variant`, `outcome`, `isAffinityNoCarrier`, `error`,
`loopContext`, `connContext`, `sameContext`, `withinRunSend`, `withinRunBytes`, `withinRunError`,
`postReturnSend`, `postReturnError`; raw stream lines are counted by exact line equality against the two sent
tokens and the never-sent post token.

**Affirmative control, same run.** The within-run token line is read by the same exact-line detector that finds
the post-return token absent: the plain capture's `LB1-PLAIN-WITHIN:END` count of one shows the detector sees the
bytes the adopted connection wrote to real fd 1, so its zero count for `LB1-PLAIN-POST:END` is a real absence;
the carrier capture's `LB1-CARRIER-WITHIN:END` count of one confirms the same writer path on the carrier loop.

**Why.** Self-stdio adoption requires the calling thread's registered carrier loop, and the two entry forms give
that loop different lifetimes: plain `Runtime.run`'s fresh branch owns one only for the call, so a connection
adopted there is usable inside the call and refused afterwards; `withCarrierLoop` + `runOn` owns one the caller
holds, and the adopted connection's native context is that loop's own handle.

**Reachability:** behavior pin on existing behavior. **Base observation:** see the discovery run above.
**Mock shape:** none. **Focused command:** `nix develop -c bash tests/loop-boundary-contract.sh LB1` (after
`nix develop -c lake build controls`).

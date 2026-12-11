# Happy-eyeballs connect contract

`Tcp.connectHost` takes an optional trailing `happyEyeballsDelay`. With `none` — the default — it tries the resolver's addresses sequentially, each attempt receiving the total budget left, and the first pending attempt can consume the whole budget. With `some delay`, the first address starts at once, later addresses are staggered by that delay, and every attempt shares one absolute deadline measured from before resolution. The typed failures, the `Resolver` seam and `connectAddr` are unchanged.

These checks drive a downstream Lean client, compiled and linked against the public `LeanIn.Net` exports, through a fake `Resolver` that returns an IPv6 loopback address and then an IPv4 loopback address in that order. Each address carries its own listener's port. The fixture is `tests/happy-eyeballs-contract.sh`: it owns the loopback listeners, and each scenario asserts the client's printed record together with the listeners' observations. No external network service, model or clock reading is involved, and no assertion depends on elapsed time.

The driver is a temporary Lean program, not a repository target: `lean --run` cannot invoke the socket shim's native externs, so the fixture writes the driver into its own temporary directory, compiles it to C with `lake env lean --stdin -c`, and links it with `lake env leanc` against the refreshed `.lake/build/bin/tcpClient.rsp`, with the executable's main object removed and the resolver object added if the response lacks it.

```sh
nix develop -c bash tests/happy-eyeballs-contract.sh HE1 HE2 HE3 HE4
```

A failure before a scenario's own Then — the target did not build, the driver did not compile or link, a record is absent, repeated or malformed, a reading is missing or non-numeric, or a listener's observation is missing — is a setup error with exit 2. A scenario's own Then that does not hold exits 1. The watchdog bounds a hang; it does not establish timing or causality.

These checks divide into the behavior the optional staggering adds and behavior it must leave intact. HE1 is the former: it asserts the staggered second-family win, the closure of the late successful attempt that loses the handoff, and that two concurrent closes on the returned client both outlast the held first-family attempt and its cleanup; its assertions do not hold without the staggered branch. HE2–HE4 are the latter: immediate failover after a refused address, the sequential default when no option is supplied, and a shared deadline that retires both pending attempts without delivering a connection later. Each of those outcomes already holds when the option is absent or ignored, so HE2–HE4 pass in both states and guard against regressions rather than demonstrating the new behavior.

## HE1 — concurrent closes outlast the held first-family attempt and its cleanup

**Actor.** A downstream Lean TCP client calling `Tcp.connectHost` with a stagger delay, plus two concurrent close calls on the client it returns. Each close call reports its own completion on a separate loopback control connection.

**Given.** A fake `Resolver` returning `::1` and then `127.0.0.1`, in that order. The IPv6 loopback listener has its accept backlog held full by pending filler connections, so the client's first-family connect stays pending without ever failing. The IPv4 loopback listener is accepting. A third loopback listener accepts the three control connections. The call supplies `happyEyeballsDelay := some 250` and one total budget of 5000 ms.

**When.** The client calls `connectHost`; the staggered first attempt to the IPv6 listener is pending, the IPv4 attempt starts after the delay and connects, and the client then opens the control connections, starts the two close calls concurrently on the returned client, and reports `won` on the control connection the fixture answers. The fixture keeps the IPv6 backlog held and watches the two close-reporting control connections.

**Then.** Neither close call reports completion while the held first-family attempt is still pending: a completion line arriving before the fixture releases the backlog is an early return and is reported as `early=<A|B>`. With no early completion, the fixture accepts the IPv4 winner, releases the IPv6 backlog, accepts the late IPv6 connection, and observes it end in EOF; only then do both close calls return, each reporting on its own control connection. The fixture answers `winner=v4|early=none|loserClosed=yes|bothClosed=yes` on the `won` connection, the client's record is `happy|he1|result=ok|winner=v4|early=none|loserClosed=yes|bothClosed=yes`, and the fixture's own log is `he1|control=yes|early=none|v6Accepted=<n≥1>|loserEof=yes|bothClosed=yes`.

The fixture holds the backlog for a fixed guard after `won` before releasing it; this bounds the observation and is not a claim about how long either close takes. A close that returns during that hold fails the scenario at its own `Then` through `early=<A|B>`. A released first-family attempt whose socket never reaches EOF fails through `loserClosed=no`; the record's `bothClosed` reports whether both close calls returned after the release.

**Why.** Both close calls must share the staggered winner's cleanup: a concurrent close that returns before the group's still-held attempt completes and is closed lets its caller treat the connection as fully torn down while the group still owns in-flight work. Closing the winner's own socket, or exiting the process, is not enough to establish that the losing attempt is finished.

## HE2 — a refused first family fails over at once, without waiting out the stagger

**Actor.** The same downstream Lean TCP client, with a stagger delay.

**Given.** A fake `Resolver` returning an IPv6 loopback address whose port has no listener, then an IPv4 loopback listener that echoes. The call supplies `happyEyeballsDelay := some 60000`, far longer than its one total budget of 2000 ms.

**When.** The client calls `connectHost`.

**Then.** The IPv6 attempt fails immediately with a refusal, the next address starts at once rather than waiting for the 60-second stagger, and the call returns the IPv4 client inside the 2-second budget. The client sends `he2` and receives the listener's `v4` reply, so its record is `happy|he2|result=ok|received=v4`. The fixture records exactly one accepted IPv4 connection carrying `he2`: `he2|v4Accepted=1|payload=he2`.

Waiting for the stagger instead of failing over would hold the second address until well past the total budget, and the call would report the typed `.deadline` instead of the IPv4 client; that is the failure this scenario's own `Then` names.

**Why.** The staggered branch must keep the pre-existing refusal fallback: a refused address is not the whole connect failing, and it must not consume the attempt's share of the budget or delay the next family.

## HE3 — no option keeps the sequential order

**Actor.** The same downstream Lean TCP client, calling `connectHost` without the option.

**Given.** The same ordered resolver, with the IPv6 listener's backlog held full by pending filler connections so the first attempt stays pending, and an IPv4 listener accepting. The call supplies one total budget of 1500 ms and no stagger option.

**When.** The client calls `connectHost`.

**Then.** The pending IPv6 attempt receives the whole remaining budget, expires with the typed `.deadline`, and the call returns that failure without ever attempting the IPv4 address. The client's record is `happy|he3|result=deadline`, and the fixture observes no IPv4 connection: `he3|v4Accepted=0`.

**Why.** Omitting the option must preserve the sequential behavior exactly, including the case where the first address consumes the entire deadline.

## HE4 — the shared budget ends two pending families without leaking a connection

**Actor.** The same downstream Lean TCP client, calling `connectHost` with a stagger delay, plus the fixture's control connection.

**Given.** Both loopback listeners' accept queues are held full by the fixture's own completed, marked filler connections, so a client attempt to either family stays pending. The fake `Resolver` returns the IPv6 address first and the IPv4 address second. The call supplies `happyEyeballsDelay := some 500` and one total budget of 2500 ms. A third loopback listener carries the fixture's control connection.

**When.** The client calls `connectHost`; the first-family attempt starts and stays pending behind its held backlog, and at the stagger the second-family attempt starts and stays pending behind its own held backlog.

**Then.** The one shared budget ends the call with the typed `.deadline` and no client. The driver then connects to the fixture's control listener and signals `result=deadline` over it. Only after receiving that signal does the fixture release both backlogs, accepting what each listener has queued; the fixture's marked fillers are its own backlog, and any accepted connection that does not carry the filler marker counts as an attempt that outlived the call. The fixture answers `accepted6=0|accepted4=0` on the control connection, the driver's record is `happy|he4|result=deadline|accepted6=0|accepted4=0`, and the fixture's log is `he4|signal=deadline|accepted6=0|accepted4=0`.

This scenario covers the enabled-mode typed `.deadline` and the absence of any accepted connection after the return. It makes no claim about how soon the call returns, and it claims no EOF: a call that returns no client has no client to close, and a started attempt's native connect is closed when the shared budget expires, so no socket remains for either listener to accept. The post-return observation is bounded by an absolute guard timeout only.

**Why.** With two families pending, the single deadline must end the call and retire both started attempts; a path that returns `.deadline` but leaves a pending connection behind would deliver that connection the moment a listener releases its backlog.

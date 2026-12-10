# Per-loop listener contract

The explicit group route of the existing `server` executable gives each carrier loop its own accept
position and reports, per connection, the loop that accepted it. On a platform with TCP
`SO_REUSEPORT` every member loop binds the group port itself, so the kernel hands each client to one
of those listeners. Where the platform does not provide reusable-port load balancing, one loop owns
the only listening socket and dispatches each accepted client to a member loop, whose owner opens it
as its own connection. In both routes the connection belongs to the loop that accepted it, which need
not be the loop that ran the group's initial bind.

The observable boundary is the server's own output plus the client exchanges. For each handled
request the server prints

```
  <method> <target> -> 200, on carrier <handlerTid>, pump <pumpTid|none>[ acceptedLoop=<loopTid>]
```

and the group route adds one route record after the bind announcement and one row per returned carrier
loop after the run:

```
leanin server listening on 127.0.0.1:<port>
perLoop|route=<reuseport|handoff>
  GET /pl1/<i> -> 200, on carrier <handlerTid>, pump <pumpTid|none> acceptedLoop=<loopTid>
loopObservation|worker=<0|1>|owner=some:<loopTid>|handle=<n>|polls=<n>
```

`acceptedLoop` is read from the connection before its body serves the request, so it names the loop
that accepted the socket and not the handler thread that ran the request or the process-global pump
reading. The request ID is the request's own target: each client opens its own connection with a
distinct source port and sends exactly one target on it, so pairing that target's record with its
`acceptedLoop` pairs the connection with its accept loop.

The selectors are test-visible and leave ordinary server behavior unchanged: the group route is
selected by `LEANIN_PER_LOOP_LISTENERS=<value>`, with `handoff` forcing the single-acceptor fallback
and any other value selecting the automatic reuseport-or-fallback decision; `test-clock` installs a
static harness clock for the driver's read deadlines, never advances it, and makes the run print the
returned carrier-loop rows. Without a selector the server keeps its single-listener route: its handler
record carries no `acceptedLoop` field and the run prints no `perLoop|` record.

The accepted-loop operand is bound only to the same request's record and to the loop rows the carrier
capability returns. The handler thread and the pump reading are parsed only as parts of the record
shape and are not used as evidence about the accept loop.

An invocation that does not build or run, a connection or reply failure, or a watchdog expiry is a
setup error, never a `Then`; so is a non-zero server exit for PL1 and PL2, whose scenarios end with the
exchange rather than a shutdown clause. For PL3 the finite group's non-zero exit is part of the
scenario's own `Then`, while a watchdog expiry remains setup. Once the exchange has completed, a
missing, repeated or malformed group record, a request whose record carries no `acceptedLoop`, or an
accept loop that is not one of the reported loop owners is the scenario's own `Then` failure, because
the record the scenario asks for was not produced in the claimed relation. The fixture parses the
server's output leniently: a line that is absent is an absent observation, not a parse or setup error.

## Command

```bash
nix develop -c bash tests/per-loop-listener-contract.sh PL1
```

The same command with `PL2` or `PL3` runs the other per-loop scenarios; use
`nix develop -c bash tests/per-loop-listener-contract.sh C4` for the off-carrier ordinary-bind scenario. Each
invocation builds `server` with `lake build server` before starting the ordinary-route control, and uses only
loopback sockets. A clean tree without `.lake/build/bin/server` builds before the first server launch. The
selected scenario runs against the tree it sits in; the contract is about behavior at that boundary, not a
fixed revision.

## PL1 — the reuseport group serves each request from a loop it accepted on, across both loops

**Actor.** The existing `server` executable started by the fixture, together with `N = 64` loopback
HTTP clients, one connection each on a distinct source port.

**Boundary.** `nix develop -c bash tests/per-loop-listener-contract.sh PL1`, which observes the
client exchanges, the server's own output, and the server's exit status. The server is started as

```
LEANIN_PER_LOOP_LISTENERS=reuseport
  ./.lake/build/bin/server 0 workers=2 count=64 test-clock
```

**Given.** The environment selector names the reuseport group, the executable binds an ephemeral
loopback port, and it serves exactly `count=64` connections on two carrier loops. The fixture holds 64
distinct request targets `/pl1/<i>`, one per client.

**When.** The fixture opens all 64 connections, sends one `GET /pl1/<i>` with `Connection: close` on
each, and reads every reply. Each connection's source port is distinct, so each is a separate
kernel-level flow to the group port. The server serves the finite count and returns.

**Then.** The fixture asserts, from parsed fields and from the sent target set:

- **PL1-O1 — every client target was served exactly once.** The run produced exactly 64 request
  records; their targets are the 64 sent targets, each appearing once. A missing, repeated or
  unexpected target does not satisfy the clause.
- **PL1-O2 — each request record names its connection's accept loop.** Every record carries a
  non-empty, numeric `acceptedLoop`, paired on the same record with that request's target; a record
  without the field, with `acceptedLoop=none`, or with a non-numeric value does not satisfy the clause.
- **PL1-O3 — the accept loops are the two carrier loops, and both are represented.** The run reports
  exactly one `loopObservation` row for each of workers 0 and 1, with digit-only owners that differ;
  every request record's `acceptedLoop` is one of those two owner values, and each of the two owners
  occurs on at least one record. A record whose `acceptedLoop` is any other thread, a single loop for
  all connections, or a report whose two workers share an owner does not satisfy the clause. The
  clause does not assert the kernel's distribution count.
- **PL1-O4 — the run selected the reuseport route.** The run reports exactly one route record, and its
  value is `reuseport`. A run that fell back to the single-acceptor route does not satisfy clause O4
  even if its connections distributed.

**Mechanism.** Worker 0 performs the group-compatible single bind on its own loop; worker 1 binds the
same port independently with `SO_REUSEPORT` on its own loop after that first bind publishes the chosen
port. The kernel assigns each 64-tuple flow to one of the two listening sockets, and the owning loop
accepts it. The accept loop copies its owner thread into the accepted connection, so the handler can
print that connection's accept loop. Distinct source ports are what make the connections independent
flows that the kernel may assign to different listeners.

**Controls, in the same invocation.** The record detector is exercised before the exchange on a
well-formed pair of loop rows and request records and on near misses it must reject: records that name
only one loop owner, a repeated request ID, a request record whose `acceptedLoop` is not a reported
owner, a request record with no `acceptedLoop`, a route record for the other route, and a run with only
one loop row. Before the absence of group fields is asserted, the same raw-log detectors are exercised on
a synthetic group log and must report both the route record and the `acceptedLoop` field, so an empty
extraction or an unseen token cannot pass vacuously. The default-route affirmative control runs the
executable without a group selector on two requests and requires two ordinary handler records, no
`perLoop|` record, and no `acceptedLoop` field. A control that does not hold is a setup error, never the
`Then`.

**Why.** With TCP `SO_REUSEPORT` each member loop can bind the group port itself, so the loop a
connection belongs to is the listener that the kernel chose for that flow, not the loop that performed
the first bind. Pairing each request's own target with its connection's `acceptedLoop` and requiring
that value to be one of the two reported loop owners is what tells per-loop accepting from a single
shared listener: one shared listener can report two handler threads but only one accept loop. Binding
the owners to the returned loop rows, rather than to the handler thread or the pump reading, keeps the
claim about the socket's loop.

**Limits, stated.** (i) The contract asserts that both loops accepted at least one connection, not the
exact split: kernel reuseport hashing is not a contract. With 64 distinct source ports each loop is
expected to be represented, but the clause is about representation and ownership, not a count.
(ii) The reuseport route requires a platform and kernel that load-balance TCP `SO_REUSEPORT`;
otherwise the automatic route chooses the single-acceptor fallback and clause O4 does not hold. PL2
exercises the fallback explicitly. (iii) `test-clock` is a test-only selector; it never advances, so a
read deadline cannot fire, and the run prints the returned loop rows. No scenario assertion consumes
elapsed time.

## PL2 — the single acceptor dispatches to both target loops, and each record names its target loop

**Actor.** The existing `server` executable started by the fixture, together with `N = 64` loopback
HTTP clients, one connection each on a distinct source port.

**Boundary.** `nix develop -c bash tests/per-loop-listener-contract.sh PL2`, which observes the client
exchanges, the server's own output, and the server's exit status. The server is started as

```
LEANIN_PER_LOOP_LISTENERS=handoff
  ./.lake/build/bin/server 0 workers=2 count=64 test-clock
```

**Given.** The selector forces the single-acceptor fallback, the executable binds one ephemeral
loopback port on worker 0's loop, and it serves exactly `count=64` connections on two carrier loops.
The fixture holds 64 distinct request targets `/pl2/<i>`, one per client.

**When.** The fixture opens all 64 connections, sends one `GET /pl2/<i>` with `Connection: close` on
each, reads every reply, and lets the finite group return. The sole acceptor takes each client off the
kernel backlog and hands its descriptor to one of the two registered loop owners; each owner opens it
and serves the request there.

**Then.** The fixture asserts, from parsed fields and from the sent target set:

- **PL2-O1 — every client target was served exactly once.** The run produced exactly 64 request
  records; their targets are the 64 sent targets, each appearing once.
- **PL2-O2 — each request record names its connection's target loop.** Every record carries a
  non-empty, numeric `acceptedLoop` paired with that request's target.
- **PL2-O3 — the target loops are both carrier loops, and both are represented.** The run reports
  exactly one `loopObservation` row for each of workers 0 and 1, with digit-only owners that differ;
  every record's `acceptedLoop` is one of those two values, and each owner occurs on at least one
  record.
- **PL2-O4 — the run selected the single-acceptor handoff route.** The run reports exactly one route
  record, and its value is `handoff`. This is the positive control that the connections were
  distributed by the acceptor's descriptor handoff and not by two independent `SO_REUSEPORT` binds
  that happened to split them.

**Mechanism.** Worker 0 owns the only listening socket and installs the listening callback after every
target loop has registered, so no client can arrive before the dispatch set is complete. The acceptor
accepts a client into a temporary stream, duplicates the accepted descriptor, closes the temporary on
its own loop, and queues a descriptor-adoption submission to a target loop in round-robin order,
including its own loop. The target owner opens the descriptor as a connection slot and resolves its
parked accept, and the connection's accept-loop field is that target loop's owner. The request body
then runs wherever the shared executor schedules it; that handler placement is not the accept loop.

**Controls, in the same invocation.** The record detector is exercised before the exchange with the
same well-formed pair and near misses as PL1, and with a `handoff` run whose records are all attributed
to one loop owner; the detector must reject it. Before the absence of group fields is asserted, the same
raw-log detectors are exercised on a synthetic group log and must report both the route record and the
`acceptedLoop` field. The default-route affirmative control runs the executable without a group selector
and requires the ordinary record shape with no group records. A control that does not hold is a setup
error, never the `Then`.

**Why.** The fallback exists so a platform without reusable-port load balancing still gives each
connection its own accept loop. One listener accepting and dispatching descriptors is distinguishable
from independent listeners only by the route the run reports and by the accept-loop values of the
connections: with handoff, records on both loops can come from one sole listening socket, and at least
one connection's `acceptedLoop` is a loop other than the one that performed the group bind. Both are
asserted, so a run that only ever dispatches to its own loop, or that silently took the reuseport
route, does not satisfy the scenario.

**Limits, stated.** (i) The contract asserts that both target loops received at least one dispatched
connection, not the acceptor's round-robin sequence or an exact count; handler placement is
independent of the target loop and is not asserted. (ii) The fallback's dispatch order and the
per-connection target are observations of the public records, not of the shim's internal queue; the
scenario does not inspect FFI state. (iii) `test-clock` never advances, so a read deadline cannot fire;
no scenario assertion consumes elapsed time.

## PL3 — a finite reuseport group returns both loops and releases the group port

**Actor.** The existing `server` executable started by the fixture, together with `N = 64` loopback
HTTP clients, one connection each on a distinct source port, and the fixture's own port probe.

**Boundary.** `nix develop -c bash tests/per-loop-listener-contract.sh PL3`, which observes the client
exchanges, the server's own output, the server's exit status, a bind attempt against the service while
it is listening, and a bind attempt against the same port after the server exits. The server is started
as

```
LEANIN_PER_LOOP_LISTENERS=reuseport
  ./.lake/build/bin/server 0 workers=2 count=64 test-clock
```

**Given.** The selector names the reuseport group; the executable binds an ephemeral loopback port and
serves exactly `count=64` connections on two carrier loops. The fixture holds 64 distinct request
targets `/pl3/<i>`.

**When.** The fixture opens all 64 connections, sends one `GET /pl3/<i>` with `Connection: close` on
each, and reads every reply; all 64 replies are observed as successful responses bound to their own
targets. With the count then exhausted, the group stops accepting, the executable prints its returned
carrier-loop rows, and the process exits. After the exit the fixture binds the same `127.0.0.1:<port>`
again.

**Then.** The fixture asserts, in this order:

- **PL3-O1 — every client target was served exactly once, across both loops.** The run produced
  exactly 64 request records for the 64 sent targets, each once; each record's numeric `acceptedLoop`
  is one of the two owner values the exactly-two `loopObservation` rows report for workers 0 and 1,
  with both owner values represented and the owners distinct.
- **PL3-O2 — the run selected the reuseport route.** The run reports exactly one route record, and its
  value is `reuseport`.
- **PL3-O3 — the finite group returned both loops and exited with status 0.** The server process
  returns with status 0 after the 64 exchanges; a non-zero status is the scenario's own failure, and a
  watchdog expiry is a setup error rather than an assertion. The two returned loop rows are the evidence
  that both member loops came back from the group rather than only the accepting one.
- **PL3-O4 — the group released its port.** After the process exits, binding and listening on the same
  `127.0.0.1:<port>` succeeds. The same probe run while the service was listening is the affirmative
  control: a plain bind without `SO_REUSEPORT` must fail with the address in use, which shows the port
  was held by the running group and that the post-exit success is a release rather than a probe that
  cannot see a holder.

**Mechanism.** PL3 observes all 64 successful replies, the returned carrier-loop rows, process exit,
and successful same-port binding afterwards. It does not observe a body in flight when the public route
returns, so it cannot establish whether an active body completed or was cancelled relative to that return.
The in-service probe observes the bind conflict before exit; the post-exit probe observes port availability.

**Controls, in the same invocation.** The record detector is exercised before the exchange with the
same well-formed pair and near misses as PL1. Before the absence of group fields is asserted, the
same raw-log detectors are exercised on a synthetic group log and must report both the route record and
the `acceptedLoop` field. The default-route affirmative control requires the ordinary record shape with
no group records. The in-service bind probe is the port detector's affirmative control, and its
unexpected success is a setup error; the post-exit probe's failure is the scenario's own `Then`. A
control that does not hold is a setup error, never the `Then`.

**Why.** PL3 checks a finite reuseport workload by observing all 64 targets served across both loops and
the port available after exit. The returned loop rows and process exit show both loops returned; the
in-service bind control shows the port was held, and the post-exit bind shows it is available. The
accept-loop relation is asserted first so the port-release check concerns a run that actually served both
loops.

**Limits, stated.** (i) The scenario observes count exhaustion stopping accepting, the 64 successful
replies bound to their own targets, the two returned loop rows, process exit with status 0, and the
port's availability afterwards. It does not observe a connection body still in flight when the public
route returns, so it establishes neither completion nor cancellation of an active body relative to that
return. It also does not exercise an individual loop closing its listener while its siblings keep
serving the same port; that mid-service closure is a separate behavior and is not claimed here. (ii) The
post-exit probe uses `SO_REUSEADDR` and binds after the process has exited; it observes port availability
after exit but does not distinguish a listener close from process teardown. (iii) The probe asserts the port's
availability, not that a particular loop closed first or in any
order. (iv) `test-clock` never advances, so a read deadline cannot fire; the watchdog bounds a hang
and its expiry is a setup error, never the `Then`.

## C4 — ordinary listener binding stays exclusive and uses the default pump

**Actor.** The fixture launches a temporary Lean helper and a same-UID Python loopback client and socket probe.

**Boundary.** `nix develop -c bash tests/per-loop-listener-contract.sh C4`. The helper's top-level `main` calls
the existing `Runtime.Listener.bind (Runtime.loopback 0)` directly, without a carrier or a single-carrier
driver, then reports the exact address from `Runtime.Listener.sockName` and the live
`Runtime.Io.pumpTid? = some <tid>`. It imports only `LeanIn.Runtime.Net` and uses no group-bind helper.

**Given.** The helper has bound its ordinary loopback listener and the default pump is running. In the same
fixture invocation, a positive control sets both `SO_REUSEADDR` and `SO_REUSEPORT` on two sockets and
successfully binds/listens them on a separate ephemeral loopback port.

**When.** After the positive control, the Python client connects to the helper's exact address. The helper
accepts that connection with `Runtime.Listener.tryAccept` and keeps the listener open. The Python probe then
sets both reuse options and attempts to bind and listen on that exact address.

**Then.** The same-address bind fails specifically with `EADDRINUSE`. If the reuseport socket successfully
binds and listens beside the ordinary listener, the C4 assertion fails. The positive control establishes that
the platform supports `SO_REUSEPORT` and that the join detector can observe a real group-compatible bind.

**Controls and setup failures.** The existing `server 0 workers=1 count=2 test-clock` control still runs with
no selector and requires two ordinary handler records, no `perLoop|` record, and no `acceptedLoop` field; its
synthetic raw-log controls must affirmatively detect both group markers first. That server binds inside
`runCarriersWait`, so it is retained as an output control and does not establish default-context binding.
Unsupported `SO_REUSEPORT`, a failed positive control, helper compile/start failure, absent pump, client or
accept failure, unrelated socket error, and watchdog expiry are setup failures rather than C4 assertion reds.

**Why.** An ordinary bind outside a carrier must use the default pump as its accept driver without silently
joining a per-loop listener group. The positive reuseport pair ensures `EADDRINUSE` at the helper's address
distinguishes exclusive ordinary binding from a group-compatible listener.

**Limits, stated.** The helper proves the existing base-compatible `Listener.bind` path, not the server's
ordinary route inside `runCarriersWait`. The Python client uses loopback only; the same-UID reuseport probe
demonstrates the host's socket capability for this run and makes no claim about other platforms.

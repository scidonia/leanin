# Per-loop listener contract

The explicit group route of the `controls` executable's raw-TCP serving mode gives each carrier loop its own accept
position and reports, per connection, the loop that accepted it. On a platform with TCP
`SO_REUSEPORT` every member loop binds the group port itself, so the kernel hands each client to one
of those listeners. Where the platform does not provide reusable-port load balancing, one loop owns
the only listening socket and dispatches each accepted client to a member loop, whose owner opens it
as its own connection. In both routes the connection belongs to the loop that accepted it, which need
not be the loop that ran the group's initial bind.

The observable boundary is the control server's own output plus the client exchanges. For each handled
connection the control server prints

```
  <payload> -> echo, on carrier <handlerTid>, pump <pumpTid|none>[ acceptedLoop=<loopTid>]
```

and the group route adds one route record after the bind announcement and one row per returned carrier
loop after the run:

```
leanin server listening on 127.0.0.1:<port>
perLoop|route=<reuseport|handoff>
  /pl1/<i> -> echo, on carrier <handlerTid>, pump <pumpTid|none> acceptedLoop=<loopTid>
loopObservation|worker=<0|1>|owner=some:<loopTid>|handle=<n>|polls=<n>
```

`acceptedLoop` is read from the connection before its body reads the payload, so it names the loop
that accepted the socket and not the handler thread that ran the read or the process-global pump
reading. The connection's identity is its own payload: each client opens its own connection with a
distinct source port and sends exactly one payload token on it, so pairing that payload's record with
its `acceptedLoop` pairs the connection with its accept loop.

The selectors are test-visible and leave ordinary control-server behavior unchanged: the group route is
selected by `LEANIN_PER_LOOP_LISTENERS=<value>`, with `handoff` forcing the single-acceptor fallback
and any other value selecting the automatic reuseport-or-fallback decision; `test-clock` makes the run
print the returned carrier-loop rows. Without a selector the control server keeps its single-listener
route: its handler record carries no `acceptedLoop` field and the run prints no `perLoop|` record.

The accepted-loop operand is bound only to the same connection's record and to the loop rows the carrier
capability returns. The handler thread and the pump reading are parsed only as parts of the record
shape and are not used as evidence about the accept loop.

An invocation that does not build or run, a connection or echo failure, or a watchdog expiry is a
setup error, never a `Then`; so is a non-zero control-server exit for PL1 and PL2, whose scenarios end with the
exchange rather than a shutdown clause. For PL3 the finite group's non-zero exit is part of the
scenario's own `Then`, while a watchdog expiry remains setup. Once the exchange has completed, a
missing, repeated or malformed group record, a connection whose record carries no `acceptedLoop`, or an
accept loop that is not one of the reported loop owners is the scenario's own `Then` failure, because
the record the scenario asks for was not produced in the claimed relation. The fixture parses the
control-server output leniently: a line that is absent is an absent observation, not a parse or setup error.

## Command

```bash
nix develop -c bash tests/per-loop-listener-contract.sh PL1
```

The same command with `PL2` or `PL3` runs the other per-loop scenarios; use
`nix develop -c bash tests/per-loop-listener-contract.sh C4` for the off-carrier ordinary-bind scenario.
PL1–PL3 each build `controls` with `lake build controls`, run the ordinary-route control, and use only
loopback sockets; a clean tree without `.lake/build/bin/controls` builds before the first control-server
launch. C4 starts no control server and skips those serving controls: it runs the pure record-detector
controls and then its own temporary `Listener.bind` helper. The selected scenario runs against the tree it
sits in; the contract is about behavior at that boundary, not a fixed revision.

## PL1 — the reuseport group serves each connection from a loop it accepted on, across both loops

**Actor.** The `controls` executable in its raw-TCP serving mode, started by the fixture, together with
`N = 64` loopback clients, one connection each on a distinct source port.

**Boundary.** `nix develop -c bash tests/per-loop-listener-contract.sh PL1`, which observes the
client exchanges, the control server's own output, and its exit status. The control server is started as

```
LEANIN_PER_LOOP_LISTENERS=reuseport
  ./.lake/build/bin/controls --carrier-server 0 workers=2 count=64 test-clock
```

**Given.** The environment selector names the reuseport group, the executable binds an ephemeral
loopback port, and it serves exactly `count=64` connections on two carrier loops. The fixture holds 64
distinct payloads `/pl1/<i>`, one per client.

**When.** The fixture opens all 64 connections, sends one payload `/pl1/<i>` on each, half-closes each
write side, and reads every echo. Each connection's source port is distinct, so each is a separate
kernel-level flow to the group port. The control server serves the finite count and returns.

**Then.** The fixture asserts, from parsed fields and from the sent payload set:

- **PL1-O1 — every client payload was served exactly once.** The run produced exactly 64 connection
  records; their payloads are the 64 sent payloads, each appearing once. A missing, repeated or
  unexpected payload does not satisfy the clause.
- **PL1-O2 — each connection record names its connection's accept loop.** Every record carries a
  non-empty, numeric `acceptedLoop`, paired on the same record with that connection's payload; a record
  without the field, with `acceptedLoop=none`, or with a non-numeric value does not satisfy the clause.
- **PL1-O3 — the accept loops are the two carrier loops, and both are represented.** The run reports
  exactly one `loopObservation` row for each of workers 0 and 1, with digit-only owners that differ;
  every connection record's `acceptedLoop` is one of those two owner values, and each of the two owners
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
well-formed pair of loop rows and connection records and on near misses it must reject: records that name
only one loop owner, a repeated payload, a connection record whose `acceptedLoop` is not a reported
owner, a connection record with no `acceptedLoop`, a route record for the other route, and a run with only
one loop row. Before the absence of group fields is asserted, the same raw-log detectors are exercised on
a synthetic group log and must report both the route record and the `acceptedLoop` field, so an empty
extraction or an unseen token cannot pass vacuously. The default-route affirmative control runs the
executable without a group selector on two payloads and requires two ordinary handler records, no
`perLoop|` record, and no `acceptedLoop` field. A control that does not hold is a setup error, never the
`Then`.

**Why.** With TCP `SO_REUSEPORT` each member loop can bind the group port itself, so the loop a
connection belongs to is the listener that the kernel chose for that flow, not the loop that performed
the first bind. Pairing each connection's own payload with its connection's `acceptedLoop` and requiring
that value to be one of the two reported loop owners is what tells per-loop accepting from a single
shared listener: one shared listener can report two handler threads but only one accept loop. Binding
the owners to the returned loop rows, rather than to the handler thread or the pump reading, keeps the
claim about the socket's loop.

**Limits, stated.** (i) The contract asserts that both loops accepted at least one connection, not the
exact split: kernel reuseport hashing is not a contract. With 64 distinct source ports each loop is
expected to be represented, but the clause is about representation and ownership, not a count.
(ii) The reuseport route requires a platform and kernel that load-balance TCP `SO_REUSEPORT`;
otherwise the automatic route chooses the single-acceptor fallback and clause O4 does not hold. PL2
exercises the fallback explicitly. (iii) `test-clock` is a test-only selector; the run prints the
returned loop rows, and no scenario assertion consumes elapsed time.

## PL2 — the single acceptor dispatches to both target loops, and each record names its target loop

**Actor.** The `controls` executable in its raw-TCP serving mode, started by the fixture, together with
`N = 64` loopback clients, one connection each on a distinct source port.

**Boundary.** `nix develop -c bash tests/per-loop-listener-contract.sh PL2`, which observes the client
exchanges, the control server's own output, and its exit status. The control server is started as

```
LEANIN_PER_LOOP_LISTENERS=handoff
  ./.lake/build/bin/controls --carrier-server 0 workers=2 count=64 test-clock
```

**Given.** The selector forces the single-acceptor fallback, the executable binds one ephemeral
loopback port on worker 0's loop, and it serves exactly `count=64` connections on two carrier loops.
The fixture holds 64 distinct payloads `/pl2/<i>`, one per client.

**When.** The fixture opens all 64 connections, sends one payload `/pl2/<i>` on each, half-closes each
write side, reads every echo, and lets the finite group return. The sole acceptor takes each client off
the kernel backlog and hands its descriptor to one of the two registered loop owners; each owner opens
it and serves the connection there.

**Then.** The fixture asserts, from parsed fields and from the sent payload set:

- **PL2-O1 — every client payload was served exactly once.** The run produced exactly 64 connection
  records; their payloads are the 64 sent payloads, each appearing once.
- **PL2-O2 — each connection record names its connection's target loop.** Every record carries a
  non-empty, numeric `acceptedLoop` paired with that connection's payload.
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
parked accept, and the connection's accept-loop field is that target loop's owner. The connection body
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
per-connection payload are observations of the public records, not of the shim's internal queue; the
scenario does not inspect FFI state. (iii) `test-clock` makes the run print the returned loop rows, and
no scenario assertion consumes elapsed time.

## PL3 — a finite reuseport group returns both loops and releases the group port

**Actor.** The `controls` executable in its raw-TCP serving mode, started by the fixture, together with
`N = 64` loopback clients, one connection each on a distinct source port, and the fixture's own port probe.

**Boundary.** `nix develop -c bash tests/per-loop-listener-contract.sh PL3`, which observes the client
exchanges, the control server's own output, its exit status, a bind attempt against the service while
it is listening, and a bind attempt against the same port after it exits. The control server is started
as

```
LEANIN_PER_LOOP_LISTENERS=reuseport
  ./.lake/build/bin/controls --carrier-server 0 workers=2 count=64 test-clock
```

**Given.** The selector names the reuseport group; the executable binds an ephemeral loopback port and
serves exactly `count=64` connections on two carrier loops. The fixture holds 64 distinct payloads
`/pl3/<i>`.

**When.** The fixture opens all 64 connections, sends one payload `/pl3/<i>` on each, half-closes each
write side, and reads every echo. The finite group then serves its last body, stops every sibling
acceptor, closes each loop's own listener, drains the bodies, and returns; the executable prints the
returned carrier-loop rows and exits. After the exit the fixture binds the same `127.0.0.1:<port>`
again.

**Then.** The fixture asserts, in this order:

- **PL3-O1 — every client payload was served exactly once, across both loops.** The run produced
  exactly 64 connection records for the 64 sent payloads, each once; each record's numeric `acceptedLoop`
  is one of the two owner values the exactly-two `loopObservation` rows report for workers 0 and 1,
  with both owner values represented and the owners distinct.
- **PL3-O2 — the run selected the reuseport route.** The run reports exactly one route record, and its
  value is `reuseport`.
- **PL3-O3 — the finite group shut down cleanly.** The control-server process returns with status 0 after
  the last of the 64 exchanges; a non-zero status is the scenario's own failure, and a watchdog expiry is
  a setup error rather than an assertion. The two returned loop rows are the evidence that both member
  loops came back from the group rather than only the accepting one.
- **PL3-O4 — the group released its port.** After the process exits, binding and listening on the same
  `127.0.0.1:<port>` succeeds. The same probe run while the service was listening is the affirmative
  control: a plain bind without `SO_REUSEPORT` must fail with the address in use, which shows the port
  was held by the running group and that the post-exit success is a release rather than a probe that
  cannot see a holder.

**Mechanism.** With the count exhausted, one acceptor observes the shared counter at zero and aborts
every sibling's parked accept; each loop then closes its own listener handle and drains the bodies it
accepted before the group returns. On the reuseport route each loop owns an independent listening
socket, so the return path retires both handles; on exit the process releases the descriptors. The
port probe is a separate process on the same user, so it sees the kernel's bind conflict and its later
absence.

**Controls, in the same invocation.** The record detector is exercised before the exchange with the
same well-formed pair and near misses as PL1. Before the absence of group fields is asserted, the
same raw-log detectors are exercised on a synthetic group log and must report both the route record and
the `acceptedLoop` field. The default-route affirmative control requires the ordinary record shape with
no group records. The in-service bind probe is the port detector's affirmative control, and its
unexpected success is a setup error; the post-exit probe's failure is the scenario's own `Then`. A
control that does not hold is a setup error, never the `Then`.

**Why.** The group promises a finite workload that ends with every member loop returned and no
listener still holding the port. The returned loop rows and the process exit show the whole group
returned; the same-port bind after the exit shows no lingering holder, and the in-service bind shows
the check observes a real held port rather than an always-free one. The accept-loop relation is
asserted first so the shutdown claim is made about a run that actually served both loops, not about a
group that never distributed anything.

**Limits, stated.** (i) The scenario observes a full-group close followed by process exit. It does not
exercise an individual loop closing its listener while its siblings keep serving the same port; that
mid-service closure is a separate behavior and is not claimed here. (ii) The post-exit probe uses
`SO_REUSEADDR` and binds after the process has exited, so it shows that the group's listener handles
did not outlive the run; it does not by itself distinguish an in-process close from process teardown.
(iii) The probe asserts the port's availability, not that a particular loop closed first or in any
order. (iv) `test-clock` makes the run print the returned loop rows; the watchdog bounds a hang and its
expiry is a setup error, never the `Then`.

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

**Controls and setup failures.** C4 runs the pure record-detector controls, which need no serving process,
and then its own helper; the ordinary-route serving control belongs to PL1–PL3 and is not part of C4's
setup. Unsupported `SO_REUSEPORT`, a failed positive control, helper compile/start failure, absent pump,
client or accept failure, unrelated socket error, and watchdog expiry are setup failures rather than C4
assertion reds.

**Why.** An ordinary bind outside a carrier must use the default pump as its accept driver without silently
joining a per-loop listener group. The positive reuseport pair ensures `EADDRINUSE` at the helper's address
distinguishes exclusive ordinary binding from a group-compatible listener.

**Limits, stated.** The helper proves the existing base-compatible `Listener.bind` path, not the control
server's ordinary route inside `runCarriersWait`. The Python client uses loopback only; the same-UID
reuseport probe demonstrates the host's socket capability for this run and makes no claim about other
platforms.

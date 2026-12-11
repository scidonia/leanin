# Serving on the caller's own carrier loop with one active carrier

`Runtime.serveShared` binds a listener on a carrier loop the caller created and registered through
`Runtime.withCarrierLoop`, accepts on that loop, and returns once its admissions are served. This scenario pins
the route's composition when one carrier is active at an executor index other than the caller's: an admitted
handler body and the completions of the accepted connection it serves must run on the caller's worker-0 lane, not
on the active carrier. The nested handler client operation through `Runtime.runOn` is not part of this scenario,
and no handler task is started.

The scenario pins that composition from outside: one caller-owned loop and executor, one serving listener on
`127.0.0.1` port `0`, one deterministic local client that withholds its request until the handler's readiness
chunk, and one carrier at index `1`. A caller-thread pump keeps worker `0`'s LIFO slot occupied while it drives
the caller's loop, so the base route's shared body is left to the active carrier. On the same loop the caller then
pins the route's normal return, its use after return, and the listener's close and rebind.

```sh
nix develop -c bash tests/caller-multicarrier-serve-contract.sh CMS1
```

`tests/caller-multicarrier-serve-contract.sh` builds `tcpClient` for its native link response, compiles
`tests/caller-multicarrier-serve-contract.lean` to C, links it against that response with the executable entry
point removed, starts the caller on loopback port `0`, reads the address the caller's `announce` wrote, and runs
the fixture's deterministic loopback client against it. A caller that returns before a usable address exists is
this scenario's own `Then`, not a setup error: its record is read, and the serving outcome that stopped it — or
the announced value that is not a loopback address with a numeric port — is reported as the failure. A caller
that neither announces nor reports a result within the bound is a wait fault and a setup error. The client, the
generated C, the link response and the linked executable live in the fixture's temporary directory and are
removed on exit. The tree each command measures is the tree it is invoked in. No external network, service or
model is reached, and no clock reading or elapsed time is asserted; the client's socket bounds only bound a wait.

## CMS1 — an admitted body and its accepted-connection completions stay on the caller's lane

**Actor.** A standalone compiled LeanIn application caller that serves one listener through
`Runtime.serveShared` from inside `Runtime.withCarrierLoop` with one carrier started at executor index `1`, and
the fixture's deterministic loopback client on `127.0.0.1`.

**Boundary.** The public call itself. The observations are (a) the record the caller prints after the entry
returns — the loop owner's thread, the calling thread, the serve outcome, the handler's entry thread, the
threads it observed after its accepted-connection readiness send, public `Conn.recv` read, and response send,
the response it sent, the result of an operation the caller issues after the entry returned, the announced and
rebound addresses, and the two controls — and (b) the bytes the fixture's client received on the connection it
opened to the announced address. The caller enters through `Runtime.withCarrierLoop`, `Runtime.spawn e .high`,
`Executor.tickFor`, `lp.driveOnce`, `Runtime.startCarriersFrom`, `Runtime.runOn`, `Runtime.serveShared`,
`Runtime.Listener` and the accepted `Conn`; it never inspects a registry, an executor queue, a listener field,
an accept loop or a private serving function.

**Given.** One caller-owned carrier loop and one two-worker executor with no worker-0 carrier. One listener bound
on that loop at `127.0.0.1` port `0`, with `count? = some 1` and an `announce` callback that records the bound
address and writes it to a file. Exactly one carrier started at executor index `1` through
`Runtime.startCarriersFrom e 1 1`. Before the carrier starts, the caller reads `lp.ownerTid?` and its own
`IO.getTID` and records both; these are the same-run owner control. The pump is a worker-0 task whose every step
has this exact order: if its enable flag is clear, resolve the stop cell and return; otherwise call
`lp.driveOnce true`, call `E.tickFor 0`, then re-read the flag; if it is still set, enqueue the next step with
`Runtime.spawn e .high` before returning, and if it was cleared, resolve the stop cell and enqueue no successor.
Its first step is enqueued with `Runtime.spawn e .high` before the carrier starts. The caller's handler action
set is restricted to the accepted connection alone: the public `Conn.sendAll` readiness chunk, the public
`Conn.recv` request read, the public `Conn.sendAll` fixed response, `IO.getTID` observations, the enable-flag
and stop-join synchronization, and the stop finalizer. The handler creates no task, starts no `Runtime.spawn` or
`Task.Async.spawn`, creates no typed `Net.Tcp.Client`, and performs no other operation between those accepted
steps. The fixture client is the only other peer: it connects to the announced address, withholds its request
until the readiness line arrives, sends one request line, and reports the bytes it received.

**When.** Inside the `withCarrierLoop` continuation the caller enqueues the pump's first step, starts the one
carrier at index `1`, and calls `Runtime.serveShared lp e hooks (loopback 0) (some 1) announce body`. The
fixture client's connection is accepted; the handler records its entry thread, sends the fixed readiness chunk
with `Conn.sendAll`, records the thread after that completion, submits the public `Conn.recv` request read,
records the thread after the accepted read completes, sends the fixed response with `Conn.sendAll`, records the
thread after that completion, then clears the enable flag and awaits the stop cell before returning. The pump
stops only after its last drive-and-tick step and enqueues no successor, so the serve call's body drain leaves no
pump behind. The serve call returns its normal result. After the entry returns the caller issues one no-op
through `Runtime.runOn lp e`, then runs the bind/close/flush/rebind control on a separate ephemeral loopback
address: bind, read `Listener.sockName`, close, one no-op `Runtime.runOn`, bind that exact address again, read
`Listener.sockName`, close, one more no-op. It then binds the exact address the `announce` callback recorded,
reads that listener's `Listener.sockName`, closes it, and issues one more no-op through `Runtime.runOn lp e`. It
stops and joins the carrier and prints one record; the client prints the bytes it received.

**Then.** The caller prints one `cms1|result|` record whose fields the fixture parses and binds one by one, in
this order:

`loopOwnerTid`, `callerTid`, `serveOutcome`, `serveKind`, `serveText`, `handlerRan`, `bodyEntryTid`,
`afterReadySendTid`, `afterRecvTid`, `afterResponseSendTid`, `response`, `bodyFailure`, `postReturn`,
`announcedAddress`, `rebindControlOutcome`, `rebindOutcome`, `reboundAddress`, `pumpStopped`.

A missing, repeated, empty, extra or reordered field is a setup error, never a result. The record must satisfy:

- `loopOwnerTid = callerTid`, and the same pair in the `cms1|start|` record written before the carrier started:
  the affirmative control for the owner-thread detector. A control that does not hold is a setup error.
- `serveOutcome=ok`: the entry returned its clean result. A returned error, or an outer `IO` exception the
  caller reports, fails this scenario's `Then`.
- `handlerRan=1`: the handler entered and observed the accepted connection.
- `bodyFailure=none`: the handler's accepted-connection operations completed rather than failing into the
  record.
- `response=cms1-response`: the handler reports the fixed response it sent.
- The fixture client's connection received the readiness line and then exactly the handler's response and a
  newline: the bytes the client received are compared with the value the record reports as `response`, not with
  a retyped constant, and with the fixture's fixed response. A connection that ends with no bytes fails the
  `Then`; a bound expiring with nothing received is a setup error, because a wait is not an absence.
- `postReturn=ok`: a no-op operation the caller issues through `Runtime.runOn lp e` after `serveShared`
  returned succeeds, which is the loop's lifetime surviving the route.
- `rebindControlOutcome=ok`: the separate bind/close/flush/rebind control held in this invocation, so the
  detector that reads the announced address below is shown accepting a correct retire-and-rebind. A control
  that does not hold is a setup error.
- `pumpStopped=1`: the handler's finalizer stopped the caller's pump before the continuation returned. A pump
  left behind is the fixture's own cleanup fault and a setup error.
- `announcedAddress` parses to a loopback host and a numeric port, and that pair is the one the rebind below is
  compared with.
- `rebindOutcome=ok` and `reboundAddress` parses to the same host and the same port as `announcedAddress`:
  after the entry returned and one no-op `Runtime.runOn` let the loop's owner apply queued close work,
  `Listener.bind` on the exact address the route announced succeeds, and `Listener.sockName` on that listener
  reports that address. The comparison is between the two parsed addresses, never between their text alone.
- `bodyEntryTid = loopOwnerTid`: the admitted body began on the caller-owned loop's worker-0 lane.
- `afterReadySendTid = loopOwnerTid`: the body resumed on that lane after its accepted readiness `Conn.sendAll`
  completion.
- `afterRecvTid = loopOwnerTid`: the body resumed on that lane after its accepted `Conn.recv` completion.
- `afterResponseSendTid = loopOwnerTid`: the body resumed on that lane after its accepted response `Conn.sendAll`
  completion.

**Why.** With one active carrier, a body admitted through the shared inject can be taken by that carrier while
the caller's thread drives the loop. That body still answers the request in many shapes while every accepted
connection completion resumes on the carrier, which is the placement this route promises against. Binding the
body's entry thread and the threads it observes after its accepted read and write completions to the loop owner
separates a caller-lane route from one that hands the admitted body to an active carrier. The post-return
operation and the announced address's successful rebind show the route left the caller's loop and listener
lifetime intact; the separate rebind control shows the detector accepting a correct retire-and-rebind in the
same invocation.

## Scope

The scenario says nothing about how the route accepts connections beyond the one it serves, about a handler
body's cancellation, about the order of completions between the handler and the fixture client, about elapsed
time, or about a nested handler client operation through `Runtime.runOn`. It reads no executor queue, loop
registry, listener field or accept loop; the loop owner's thread comes from the public carrier-loop surface, the
handler's threads from public runtime operations, and the client's bytes from the connection it opened.

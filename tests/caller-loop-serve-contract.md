# Serving one request on the caller's own carrier loop

`Runtime.serveShared` binds a listener on a carrier loop the caller created and registered through
`Runtime.withCarrierLoop`, accepts on that loop, and returns once its admissions are served. The loop is not the
route's: it is neither created, registered, stopped nor freed here, so a handler's own `IO` — a client against a
second loopback peer included — enters through `Runtime.runOn` against the same `lp`, and an operation the caller
issues after the route returns still has a live loop to submit on.

The scenario below pins that composition from outside: one caller-owned loop and executor, one serving listener
on `127.0.0.1` port `0`, one deterministic local peer returning a fixed response, and one client that sends one
request at the public boundary. On the same loop it then pins the route's startup-failure boundary: a second
call whose announcement raises must report that exception unchanged and must leave the address it bound free to
bind again.

```sh
nix develop -c bash tests/caller-loop-serve-contract.sh CL1
```

`tests/caller-loop-serve-contract.sh` builds `tcpClient` for its native link response, compiles
`tests/caller-loop-serve-contract.lean` to C, links it against that response with the executable entry point
removed, starts the scripted loopback peer, starts the caller on loopback port `0`, reads the address the
caller's `announce` wrote, and runs the fixture's deterministic loopback client against it. A caller that
returns before a usable address exists is this scenario's own `Then`, not a setup error: its record is read,
and the serving outcome that stopped it — or the announced value that is not a loopback address with a numeric
port — is reported as the failure. A caller that neither announces nor reports a result within the bound is a
wait fault and a setup error. The peer, the client, the generated C, the link response and the linked
executable live in the fixture's temporary directory and are removed on exit. The tree each command measures is
the tree it is invoked in. No external network, service or model is reached, and no clock reading or elapsed
time is asserted; the peer's and the client's socket bounds only bound a wait.

## CL1 — a handler's same-loop client reply reaches the caller's client

**Actor.** A standalone compiled LeanIn application caller that serves one listener through
`Runtime.serveShared` from inside `Runtime.withCarrierLoop`, and the fixture's deterministic loopback client on
`127.0.0.1`.

**Boundary.** The public call itself. The observations are (a) the record the caller prints after the entry
returns — the loop owner's thread, the control and handler client threads, the handler's forwarded peer
response, and the result of a client operation the caller issues after the entry returned — and (b) the bytes
the fixture's client received on the connection it opened to the announced address. The caller enters through
`Runtime.withCarrierLoop`, `Runtime.runOn` and `Runtime.serveShared`; it never inspects a registry, listener
field, accept loop or private serving function.

**Given.** One caller-owned carrier loop and one single-worker executor. One listener bound on that loop at
`127.0.0.1` port `0`, with `count? = some 1` and `announce` writing the bound address to a file. One scripted
loopback peer that accepts connections in order and answers each request line with the fixed response
`cl1-scripted-response`. One fixture client that connects to the announced address and sends the line
`cl1-downstream-request`. The same loop and executor carry the second call below, which binds its own listener
at `127.0.0.1` port `0` and whose `announce` records the bound address and then raises the fixed
`IO.userError` `cl1-announce-refused`.

**When.** Inside the `withCarrierLoop` continuation the caller first runs the same client exchange it will use
from the handler — connect to the peer through `Runtime.runOn lp`, send `cl1-control-request`, read the reply,
close — and records the thread the exchange ran on. It then calls `Runtime.serveShared lp e hooks
(loopback 0) (some 1) announce body`. The fixture client's one request arrives; the handler reads the request
line, enters its own client exchange through `Runtime.runOn lp` against the same loop, sends the derived request
line to the peer, reads the fixed reply, and forwards that reply followed by a newline to the accepted
connection. The handler stores its thread and the exchange's thread in a caller-owned cell, catching any
client or `runOn` failure into that cell and its response rather than letting it escape. Once the entry returns,
the caller runs a third client exchange on the same `lp` through `Runtime.runOn`. Still inside the same
continuation it first runs the affirmative control for the rebind detector below: on another ephemeral loopback
address it binds, reads `Listener.sockName`, closes the listener, issues one no-op through `Runtime.runOn lp e`,
and binds that exact address again, comparing the second `Listener.sockName` with the first. It then calls
`Runtime.serveShared` again, on the same loop, with a no-op body and the raising `announce`, and catches the
exception that call raises. It issues one no-op computation through `Runtime.runOn lp e`, so the loop's owner
applies whatever close work the failed startup queued, then calls `Listener.bind` on the exact address the
raising `announce` recorded and reads that listener's `Listener.sockName`. It closes the rebound listener,
issues one more no-op through `Runtime.runOn lp e`, and then prints one record.

**Then.** The caller prints one `cl1|result|` record whose fields the fixture parses and binds one by one, in
this order:

`loopOwnerTid`, `controlClientTid`, `serveOutcome`, `serveKind`, `serveText`, `handlerRan`, `handlerTid`,
`clientOperationTid`, `clientError`, `peerResponse`, `postReturn`, `announceError`, `announcedAddress`,
`rebindOutcome`, `reboundAddress`.

A missing, repeated, empty, extra or reordered field is a setup error, never a result. The record must satisfy:

- `controlClientTid = loopOwnerTid`: the affirmative control for the same client detector. The control exchange
  ran through `Runtime.runOn` on `lp`, so the detector that will read the handler's exchange is shown accepting
  a same-loop observation in this invocation. A control that does not hold is a setup error.
- `serveOutcome=ok`: the entry returned its clean result. A returned error, or an outer `IO` exception the
  caller reports, fails this scenario's `Then`.
- `handlerRan=1`: the handler observed its request and stored its threads.
- `loopOwnerTid = handlerTid = clientOperationTid`: the handler resumed on the calling thread inside the route's
  own driver, and its client exchange ran on the same thread. This is the scenario's own outcome: a handler
  placed on a loop the route created instead of the caller's reports a different `handlerTid`, and a client
  exchange driven by a foreign loop reports a different `clientOperationTid` or no thread at all.
- `clientError=none`: the handler's client exchange completed rather than failing into the cell.
- `peerResponse=cl1-scripted-response`: the handler's client received exactly the peer's fixed response.
- The fixture client's connection received exactly the handler's client response and a newline: the bytes the
  client received are compared with the value the record reports as `peerResponse`, not with a retyped
  constant, and with the scripted response. A connection that ends with no bytes fails the `Then`; a bound
  expiring with nothing received is a setup error, because a wait is not an absence.
- `postReturn=ok`: a client operation the caller issues through `Runtime.runOn lp` after `serveShared` returned
  succeeds, which is the loop's lifetime surviving the route.
- The rebind control above held in this invocation: an address it bound, closed and bound again after one no-op
  `Runtime.runOn` reported the same address, so the detector that reads the second call's address below is shown
  accepting a correct retire-and-rebind here. A control that does not hold is a setup error.
- `announceError=userError:cl1-announce-refused`: the second call reported the exception its announcement raised,
  with that kind and that exact text. A returned result, or any other kind or text — a cleanup failure standing
  in for the original one included — fails this scenario's `Then`.
- The second call's announcement was reached and its address recorded: `announcedAddress` parses to a loopback
  host and a numeric port, and that pair is the one the rebind below is compared with.
- `rebindOutcome=ok` and `reboundAddress` parses to the same host and the same port as `announcedAddress`:
  after one no-op `Runtime.runOn` has let the loop's owner apply queued close work, `Listener.bind` on the exact
  address the failed startup announced succeeds, and `Listener.sockName` on that listener reports that address.
  A startup failure that leaves the listener bound fails this: the address is still held, so the bind is refused.
  The comparison is between the two parsed addresses, never between their text alone.

**Why.** The handler's `IO` work is the route's advertised use of the caller's loop, and a handler whose client
is driven by some other loop would still answer the request in many shapes while breaking the composition the
route promises. Binding the handler's thread and its client operation's thread to the loop owner, and then
issuing one more operation on the same loop after the route returns, separates a route that leaves the loop
alone from one that takes it over or passes the handler to a loop of its own. The second call's address is the
same promise seen from its failure side: a call that binds and then fails before serving must not leave the
listener it bound holding an address on the caller's loop, and it must report the failure that stopped it rather
than whatever cleaning up afterwards produced.

## Scope

The scenario says nothing about how the route admits connections beyond the one it serves, about a handler
body's cancellation, about the order of completions between the handler's client and the fixture client, or
about elapsed time. It says nothing about how the cleanup reaches the listener — only that the announced address
is free again once the loop's owner has been driven — and nothing about a second close after the program's own
close attempt, which it cannot observe. It reads no loop registry, listener field or accept loop; the loop
owner's thread comes from the public carrier-loop surface and the handler and client threads from the public
runtime operations.

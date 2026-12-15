# Group serving: a handler's typed error and the acceptance it ends

`Runtime.serveGroupCarriers` serves a group of carrier accept loops and places each accepted connection's handler on the carrier whose loop owns it; `Runtime.serveGroupCarriersShared` is its shared counterpart, whose handlers are spawned on the shared inject. Both entries return `IO (Carriers cap × Except IO.Error Unit)`, and that `Except` is the only place a handler body's failure can surface: a body reports its failure as a value rather than raising it. With `count? = none` there is no shared count to exhaust, so the failure itself has to end the group's accepting, or a listener whose handler already failed stays open and serves later connections.

These four scenarios pin both halves from outside: the value the entry returns, and whether a connection opened after the failure is served. The finite shape pins the return value on a group that ends by count anyway. The unbounded shape pins the return value and the stopped acceptance together.

```sh
nix develop -c bash tests/group-serve-contract.sh GS1
nix develop -c bash tests/group-serve-contract.sh GS2
nix develop -c bash tests/group-serve-contract.sh GS3
nix develop -c bash tests/group-serve-contract.sh GS4
```

`tests/group-serve-contract.sh` builds `tcpClient` for its native link response, builds the `AtomicUInt64` interpreter object with the socket shim because imported module initializers run in the interpreter while the caller is elaborated, and compiles `tests/group-serve-contract.lean` to C with that object loaded. It links the C against the link response with the executable entry point removed, starts the caller on loopback port `0`, reads the address the caller's `announce` wrote, and runs a deterministic loopback peer against it. The caller, the peer, the generated C, the interpreter library and the linked executable live in the fixture's temporary directory and are removed on exit. The tree each command measures is the tree it is invoked in. No external network, service or model is reached. The Python loopback peer uses `time.monotonic()` solely for connection/read watchdog bounds; the scenarios make no elapsed-time or clock-behavior assertion.

## Actor and boundary, for all four

**Actor.** A standalone compiled LeanIn application caller serving one listener group through the public entry, and the fixture's deterministic loopback client on `127.0.0.1`.

**Boundary.** The public call itself. The observations are (a) the `Except IO.Error Unit` the public entry returns, which the caller reports as one record the fixture parses field by field, and (b) the bytes the client received on a connection it opened. The caller reports the call's disposition separately from that value: a record says whether the call returned its `(Carriers × Except IO.Error Unit)` pair, and, when it did, which inner value that pair carried. The contract is the inner value of a returned pair. An outer `IO` exception escaping the call is reported as its own disposition and is a failure of the scenario, never a value that can satisfy it. The caller calls no registry helper and no private serving function, and the fixture reads no registry, listener field, accepted-loop identity or accept loop.

**Given.** The chosen typed error is `.userError "group-handler-error"`. The client's requests are `c1-request-fail`, for the connection whose handler fails, and `c1-request-second`, for a connection opened after that failure. A successful handler answers a request with the marker `c1-marker:` followed by the request text itself, so a reply cannot be mistaken for another request's. Every group binds `127.0.0.1` port `0` and passes `forceHandoff = true`, which selects the group's single-acceptor handoff route: one native listener with one acceptor dispatches accepted sockets to the registered sibling loops (`Listener.joinGroup` and `Listener.armAccept` in `LeanIn/Runtime/Io.lean`). The fixture therefore does not depend on `SO_REUSEPORT` being available. `p = 2` is not a second acceptor: it starts two group bootstraps whose completions must both contribute to the group's single result, so a completion that is lost, doubled, or resolved before both have finished is observable at the returned value.

## GS1 — the pinned entry returns its handler's typed error on a finite group

**Given.** In one invocation the fixture runs the caller twice, each with its own loopback address: first in the control shape (`p = 1`, `count? = some 2`, and a handler that answers each request with its marker), then in the finite shape (`p = 1`, `count? = some 1`, and a handler whose first step returns `.userError "group-handler-error"`; it never reads the connection).

**When.** The control's client opens two connections in sequence, sending `c1-request-one` and then `c1-request-two` on a new connection, and the reply detector reads each reply. Then the finite shape's client opens one connection to its announced address and sends `c1-request-fail`; the group admits it, runs the handler, and the handler returns the error. The call then returns.

**Then.** The control's replies are exactly `c1-marker:c1-request-one` and `c1-marker:c1-request-two`: the reply detector has been shown to see a served reply on this invocation. A control that does not hold is a setup error.

The returned pair's inner value is exactly `.error (.userError "group-handler-error")`: the caller reports `disposition=returned`, `outcome=error`, `kind=userError` and `text=group-handler-error`, the fixture binds each field to its own value and requires the kind and the full text for equality — not a prefix, not a substring, not merely a failure. A clean finish, another constructor, a different text, or an outer `IO` exception instead of a returned pair fails this scenario's `Then`.

The finite failure connection carries no bytes: it ends at end of stream or reset with nothing received, the same-run observation that the handler failed before writing. A connection that receives bytes, or is held open past the fixture's read window, breaks that observation and is reported as a setup error rather than as a result.

## GS2 — the shared entry returns its handler's typed error on a finite group

The same scenario as GS1 through `Runtime.serveGroupCarriersShared`: the same control first, with the same reply detector and the same markers, then `p = 1`, `count? = some 1`, the same typed error, the same no-bytes observation on the failure connection and the same exact-value assertion. The handler's failure travels through the shared body's `Except` instead of the pinned one, and the returned pair's inner value must be that same error.

## GS3 — the pinned entry stops its unbounded group and reports the error

**Given.** In one invocation the fixture runs the caller twice, each with its own loopback address: first in the control shape — the same control, handler and detector every scenario runs — then in the unbounded shape.

- Control: `p = 1`, `count? = some 2`, and a handler that reads each request and answers it with the marker derived from it.
- Unbounded: `p = 2`, `count? = none`, and a handler that reads the request, returns `.userError "group-handler-error"` for `c1-request-fail`, and answers any other request with its marker.

**When.** The control's client opens two connections in sequence, sending `c1-request-one` on the first and `c1-request-two` on the second, and the fixture's reply detector reads the second connection's reply. Then the unbounded run begins: its client sends `c1-request-fail` on the first connection and waits for that connection to close; only after it observes the close does it open a second connection and send `c1-request-second`. That ordering is the fixture's barrier, so the second request is never interleaved with the first handler's failure: by the time it is sent, the failing handler has already returned.

**Then.**

- The control's second reply is exactly `c1-marker:c1-request-two`: the reply detector has observed the marker on a route that answers, over the same peer program and record shape it then uses on the scenario's second connection. A control that does not hold is a setup error, never this scenario's result.
- The scenario's second connection is refused, reset, or ends at end of stream, and received no bytes. Those three outcomes with no bytes are absence. Any reply is a `Then` failure: the derived `c1-marker:c1-request-second` — the base revision's observation — as much as any other bytes, including a partial reply. A second connection that neither closes nor is answered within the fixture's read window is a setup error, because a bound expiry is a wait and not an absence.
- The returned pair's inner value is exactly `.error (.userError "group-handler-error")` — the same kind and the same full text as GS1. An outer `IO` exception instead of a returned pair is its own `Then` failure.

## GS4 — the shared entry stops its unbounded group and reports the error

The same scenario as GS3 through `Runtime.serveGroupCarriersShared`: the same control first, with the same detector and the same derived marker, then the same unbounded shape with `p = 2` and `count? = none`, the same second-connection absence rule and the same exact returned value. The shared body may complete on a carrier other than the one that accepted its connection, so its failure report names no carrier; the observable is unchanged.

## Why these two shapes and not one

The finite shape isolates the return value: the count ends the group, so a body's error reaching the result cannot be confused with the group ending for another reason. The unbounded shape isolates the acceptance: nothing but the body's failure can end a group with no count, and the peer's second connection is the observable that separates a group that stopped from one that kept serving. A single finite case would leave the unbounded path's stop unpinned, and a single unbounded case would not tell whether a wrong returned value came from error-result propagation or from the acceptance stop.

## Command, exit status and the base revision

Each scenario is one independent invocation, and the command is the one listed at the top of this page. The fixture's exit status is:

- `0`: the scenario's `Then` holds, and its control held.
- `1`: the scenario's own `Then` does not hold — the call raised an outer exception, the returned pair carried `.ok` or a different value, or the second connection carried a reply.
- `2`: a setup error — the build, the caller's compile or link, a caller that did not announce its address, a missing or malformed caller or peer record, a control that did not hold, a second connection that neither closed nor was answered within the read window, or a bound expiring before the record it reads exists. A bound expiry is a bounded wait, never an outcome.

On the exact base revision `2279576d5d414360b5c4737f5b5999e71b31fc33` each scenario is expected to be red at its own assertion: GS1 and GS2 return `.ok` because `Registry.joinAll` treats the registered handles' `Except` results as ordinary values and the group finishes cleanly; and GS3 and GS4 keep accepting after the first handler returned, so the second connection is admitted and answered with `c1-marker:c1-request-second`. The reds are those observations, not an expiry: the unbounded fixture stops the still-serving caller only after the second reply was actually received, and that cleanup is not part of the assertion. An outer `IO` exception is red on either revision, and is not the base revision's expected observation. The controls hold on both revisions, which is what makes the reds the scenarios' own outcomes rather than a detector that never fires.

## Scope

These scenarios say nothing about elapsed time, about which carrier served a connection, about the `SO_REUSEPORT` route — every run uses the single-acceptor handoff route — or about the order in which the group's workers finish. They do not assert a diagnostic for a connection the group refused, only that the second connection carried no reply, and they do not read the incremental state of the acceptance while the group is stopping: the observable is the second connection on the wire.

Once a connection has been accepted, the scenarios make no claim about when, or whether, its body has completed or been cancelled by the time the public call returns: no drain of already admitted bodies is asserted at this boundary. The serving route's own source waits for the handles it registered before it returns, and that remains an implementation observation rather than a promise of this contract.

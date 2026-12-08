# The explicit fresh-loop entry with a listener already bound

`LeanIn.Runtime.run` keeps the default-context driver when a listener is bound (`LeanIn/Runtime/Basic.lean`), and
otherwise gives the calling thread a loop of its own for the duration of the call. `LeanIn.Runtime.runFresh`
names that fresh branch explicitly, so a caller can keep a listener on the default context and still run on a
loop of its own. That shape is supported for one standalone caller on the calling thread with no other active
carrier that could take the program's root: a started carrier taking the root is unsupported and is not
guaranteed. This contract observes both routes from outside, and the one difference it pins is how long a
client created inside the program stays usable — the fresh entry's client is refused after the call, and a
plain-run client is reused over two calls.

### RF1

## Actor and boundary

The public boundary is a temporary compiled Lean application caller and the deterministic loopback peer it
talks to. The fixture writes both into its own temporary directory; neither is repository source.

**Actor:** one standalone application on the calling thread. It binds a default-context listener on loopback
port `0` through public `LeanIn.Runtime.Listener.bind` and `LeanIn.Runtime.loopback` before either entry, so the
listener-bound state exists without carrying any traffic of its own. It then uses public
`LeanIn.Runtime.runFresh`, public `LeanIn.Runtime.run`, and the public client operations
`LeanIn.Net.Tcp.connect`, `LeanIn.Net.Tcp.sendAll`, and `LeanIn.Net.Tcp.recv` on one
`LeanIn.Sched.Executor`.

The peer is a local process on `127.0.0.1`. No external service, model, live clock, or non-loopback network is
involved, and no elapsed time is an outcome; a watchdog only bounds a hang.

## Given

- One executor, one default-context listener bound on loopback port `0`, and one local echo peer whose port the
  caller receives as its only argument.
- Three exchange ids: `fresh-1`, `plain-1`, and `plain-2`. A request is the single line
  `rf1 <id> payload-<id>` terminated by a newline.
- The peer reads complete lines, records each line together with the connection that carried it in the order it
  accepted connections, and replies exactly `reply:<that line>` on that same connection, leaving the connection
  open for another request.

## When

The caller performs four sequential actions, none nested and none overlapping:

1. It calls public `Runtime.runFresh` with a program that connects to the peer, sends request `fresh-1`, reads
   its reply, and returns both the client and the reply. The call returns.
2. It attempts one more public `Tcp.sendAll` on the returned client, sending request `postreturn`. The attempt
   runs inside a plain `Runtime.run`, which supplies a live driver; it is expected to fail because the call that
   created the client has returned.
3. It calls plain `Runtime.run` with a program that connects a second client to the peer, sends request
   `plain-1`, reads its reply, and returns both. The call returns, and the client is kept.
4. It calls plain `Runtime.run` again with a program that sends request `plain-2` over that same second client
   and reads its reply.

## Then

- The caller emits exactly one parsed exchange record per id, shaped
  `rf1|exchange|who=<who>|id=<id>|reply=<bytes>`, with `who` once each among `fresh`, `plain-1`, `plain-2` and
  each `id` equal to the id its `who` names. A missing, repeated, empty, extra, reordered or misassociated field
  fails this scenario's `Then`.
- The caller emits exactly one parsed post-return record shaped `rf1|postReturn|result=<result>|detail=<text>`,
  and its `result` is not `ok`. The assertion accepts any failure: the constructor and the diagnostic of the
  post-return send are reported in `detail` and are never part of the outcome.
- For every id, the reply the caller recorded equals `reply:` followed by that id's request line, and the peer
  recorded one complete request for that id whose line is the request line that id names, one reply for that id
  whose bytes are the same response, and the reply's connection is the connection its request arrived on.
- The two plain exchanges arrived on one peer connection: the client the caller retained across both calls used
  the same connection in both. That is the observable of one client reused across calls, and connection
  identity is not read here as evidence about which loop ran an exchange — the fresh exchange's connection is
  observed only as the connection its own request and reply were bound to.
- The peer recorded no request for the `postreturn` id and no malformed or unrecognized record.

The caller exiting `0` is reported with the outcome; a caller that exits non-zero after emitting its records has
not completed the run and fails this scenario's `Then` through the same report.

## Detector controls, in the same invocation

The fixture's correlation detector is exercised before the run on a synthetic caller output and peer log built
from the record syntax alone, and on negative controls derived from that pair:

- the well-formed pair must be accepted;
- a pair whose two plain replies are swapped between the records must be rejected;
- a pair whose fresh reply is recorded under a plain id must be rejected;
- a caller output naming another exchange's id must be rejected;
- a caller output missing one exchange record must be rejected;
- a caller output repeating one exchange's `who` must be rejected;
- a post-return record with `result=ok` must be rejected;
- a peer log placing the two plain requests on different connections must be rejected;
- a peer log whose reply bytes are not the response derived from that request line must be rejected;
- a peer log placing a reply on a connection its request did not use must be rejected;
- a peer log holding a request for the post-return id must be rejected.

A control that does not hold is a fixture defect, reported as a setup error, never as this scenario's failure.

## Where this contract stands on the archived base

The pre-item revision `3c7f0704953dc12e82b24eb9c3f1e0d27503863a` has no `Runtime.runFresh`, so this caller does
not compile there and no assertion of this contract can be reached on that tree. The archived revision's
`Unknown identifier \`LeanIn.Runtime.runFresh\`` report is interface absence, not this scenario's red, and this
fixture is not a base-revision check: it is drafted for the tree that carries the entry and its first run is on
that tree.

## Scope

This contract bounds what the entry may be described as promising. Its supported route is one standalone
compiled caller running on the calling thread with no other active carrier that could take the program's root,
and on that route it pins two observables: the fresh entry's client has its post-return send refused, and a
client a listener-bound plain `Runtime.run` created is reused over two calls. An active carrier that takes the
program's root is unsupported and carries no ownership guarantee. The contract asserts nothing about another
thread or carrier, and the plain client's reuse is observed through this caller's own later call, not as a
promise that a driver or carrier outlives the calls for any client. It does not assert a nested-call refusal,
a diagnostic string for the post-return failure, or support for overlapping `Runtime.runFresh` calls on one
executor.

## Exit status

- `0`: the controls hold and the `Then` holds.
- `1`: the `Then` does not hold, including an absent, repeated, malformed, failed, swapped or misassociated
  record, a post-return attempt that succeeded, a peer record that contradicts a request, or a caller that exits
  non-zero after the exchanges.
- `2`: setup — the build, the caller's compile or link, the peer's startup, the caller's start line, a watchdog
  expiry, or a false detector control. A timeout is a bounded wait and not this scenario's assertion.

## Command

```bash
nix develop -c bash tests/run-fresh-contract.sh RF1
```

The fixture builds the tree it is invoked from (`lake build tcpClient`, whose link response the compiled caller
reuses), compiles the caller from `tests/run-fresh-contract.lean`, writes the peer, and runs one caller. The
same command therefore measures whichever revision tree it is invoked in.

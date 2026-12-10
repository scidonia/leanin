# The caller-owned `runFresh` root with a live carrier on worker 1

The public promise is that a caller-rooted `LeanIn.Runtime.runFresh` keeps the root, and the same root-created
`Tcp.Client`'s two sequential exchanges, on the caller-owned loop: the root runs on the calling thread, and the
client created there completes both exchanges on that thread's loop. After the call returns, a send on that
client is refused while a worker `1` carrier remains active. This contract observes exactly that from outside,
with one live carrier on worker `1` and worker `0` left to the caller.

### RFC1

## Actor and boundary

The public boundary is a temporary compiled Lean application caller on the calling thread, one executor with a
live carrier on worker `1`, and the deterministic loopback peer the caller talks to. The fixture writes the
caller and the peer into its own temporary directory; neither is repository source.

**Actor:** a downstream Lean application caller that owns worker `0` while it runs a fresh caller loop. It uses
public `LeanIn.Runtime.runFresh`, public `LeanIn.Runtime.run` for the post-return attempt, public
`LeanIn.Runtime.Carriers.startCarriersFrom`, public `.tids`, `.anyFinished`, `.stop` and `.join` on the returned
`Carriers`, and the public client operations `LeanIn.Net.Tcp.connect`, `LeanIn.Net.Tcp.sendAll` and
`LeanIn.Net.Tcp.recv` on one `LeanIn.Sched.Executor`. It does not call `ConnImpl.joinPush`, `firedWithShared`,
`callerRootPush`, or any other private routing helper.

The peer is a local process on `127.0.0.1`. No external service, model, live clock, or non-loopback network is
involved, and no elapsed time is an outcome; readiness loops and watchdogs only bound a wait.

## Given

- One executor whose calling thread is worker `0`, and exactly one live carrier, started with
  `Runtime.Carriers.startCarriersFrom e 1 1`. No carrier is started for worker `0`.
- The caller waits boundedly for `Carriers.tids` to record exactly one thread id, and requires
  `Carriers.anyFinished = false`, before the call. A shorter or longer id list, or a carrier that already
  finished, is a setup failure rather than this scenario's outcome.
- The membership detector that answers "is this thread id an active carrier id?" is controlled in the same
  run: it must find the remembered worker-`1` TID before the root's TID is asserted absent. A detector that
  cannot find a live carrier's own id is a setup failure, so the absence assertion cannot pass vacuously.
- The caller records `callerTid` before the call; the root's first step records `rootTid`.
- Two fixed exchange ids, `rfc1-1` and `rfc1-2`. A request is the single line `rfc1 <id> payload-<id>`
  terminated by a newline, and the peer replies exactly `reply:<that line>` on the connection that carried it,
  leaving the connection open.
- **What caller-loop ownership covers here.** Only the `Tcp.Client` the caller-rooted step creates, and the
  chain stored with that client — its completions and the submissions they make — are caller-loop-bound. A
  later continuation that resumes on a carrier and creates another client binds that client to the
  continuation's current loop; this contract says nothing about such a client.

## When

The caller performs one outer action at that boundary: it records `callerTid` and invokes public
`Runtime.runFresh` once with a root that records `rootTid` and, inside that root, connects one `Tcp.Client` and
performs two sequential request/reply exchanges on that same client with ids `rfc1-1` and `rfc1-2`. The call
returns. While the worker-`1` carrier is still active, the caller attempts one more public send on that client,
driven by a plain `Runtime.run` call in the way RF1 drives its post-return attempt.

## Then

- The caller emits exactly one parsed caller, carrier, root, post-return and post-attempt record, and exactly
  two parsed exchange records, with the fields the fixture's record syntax names. A missing, repeated, empty
  or extra record fails this scenario's `Then`.
- `rootTid` equals the caller's `callerTid`, and both equal the TID the caller recorded before the call.
- The active carrier id list holds exactly one id. The membership detector finds that remembered id (the
  positive control) and finds no `rootTid`: the root's thread is not an active carrier. The scenario's own
  detector recomputes both results from the parsed id list, so a reported value that contradicts the list
  fails.
- Both exchange records parse, and each reply equals `reply:` followed by that record's own id's request line.
  Both exchanges are present, so both progressed on the one client.
- The peer recorded exactly one request and one reply for each id; each request's line is the line that id
  names, each reply's bytes are the response derived from that request, and each reply arrived on the
  connection its request used. Both requests arrived on one peer connection, which is the one client the root
  connected.
- The post-return attempt's `result` is not `ok`, and the carrier's `anyFinished` is still `false` after the
  attempt, so the refusal is observed while the carrier remains active.
- The peer recorded no malformed request and no request for any other id.

The caller exiting `0` is reported with the outcome; a caller that exits non-zero after emitting its records
has not completed the run and fails this scenario's `Then` through the same report. A caller exit of `2` is a
setup failure: the precondition above could not be established, so no outcome was reached.

## Detector controls, in the same invocation

The fixture's correlation detector is exercised before the run on a synthetic caller output and peer log built
from the record syntax alone, and on negative controls derived from that pair:

- the well-formed pair must be accepted;
- a root TID that differs from the caller's TID must be rejected;
- a carrier id list that omits the remembered carrier's id must be rejected;
- a carrier id list that holds the root's TID must be rejected;
- a `rootAbsent` or `carrierControl` value that contradicts the parsed id list must be rejected;
- two exchange replies swapped between ids must be rejected;
- an exchange record whose index and id disagree must be rejected;
- a missing exchange record must be rejected;
- a post-return attempt reported as a success must be rejected;
- a carrier reported finished after the attempt must be rejected;
- a peer reply not derived from its request must be rejected;
- two requests on different peer connections must be rejected;
- a peer request for another id must be rejected.

A control that does not hold is a fixture defect, reported as a setup error, never as this scenario's failure.

## Scope

This contract bounds the supported shape only: the calling thread owns worker `0`, active carriers start at
worker `1` or above, and no carrier consumes worker `0`'s lane. A carrier started for worker `0` is outside
this promise. Only the `Tcp.Client` created during the caller-rooted step and its stored completion/submission
chain are caller-loop-bound; a client created later by a continuation that resumes on a carrier binds to that
continuation's current loop. The contract asserts no continuation OS-thread placement, no continuation TID, and
no general claim that every client a program creates is caller-bound. It does not promise that the peer
connection survives the call, and the post-return refusal is observed with the worker-`1` carrier still
running, not as a lifetime promise about carriers.

## Exit status

- `0`: the controls hold and the `Then` holds.
- `1`: the `Then` does not hold, including an absent, repeated, malformed or misassociated record, a root TID
  that is not the caller's, a root TID among the active carrier ids, a failed exchange, a successful
  post-return send, a carrier that finished, or a caller that exits non-zero after the exchanges.
- `2`: setup — the build, the caller's compile or link, the peer's startup, a carrier id or liveness
  precondition, the membership positive control, a false detector control, or a watchdog expiry. A timeout is
  a bounded wait and not this scenario's assertion.

## Command

```bash
nix develop -c bash tests/run-fresh-carriers-contract.sh RFC1
```

The fixture builds the tree it is invoked from (`lake build tcpClient`, whose link response the compiled caller
reuses), writes and compiles the caller into its own temporary directory, writes the peer, and runs one caller.
The same command therefore measures whichever revision tree it is invoked in.

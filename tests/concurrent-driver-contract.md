# Concurrent callers on one default-context loop

The public `LeanIn.Runtime.run` entry chooses the default loop context's driver whenever a listener is
bound (`LeanIn/Runtime/Basic.lean`, `blockOnIo`). A program whose pooled transport shares one
`LeanIn.Sched.Executor` between two overlapping computations therefore asks the same default context for
two drivers. This contract observes that route from outside: two concurrent callers each perform their own
loopback request/response exchange, and each must be handed the response derived from its own request.

### CD1

## Actor and boundary

The public boundary is a temporary compiled caller and the local loopback peer it talks to. The fixture
writes both into its own temporary directory; neither is repository source.

**Actor:** two independent application computations, each on its own dedicated OS thread, that call public
`LeanIn.Runtime.run` once on a shared `LeanIn.Sched.Executor`. A default-context listener is bound before
either call through public `LeanIn.Runtime.Listener.bind`; it carries no traffic of its own, so both calls
select the default context's driver.

The peer is a deterministic local process on `127.0.0.1`. No external service, model, live clock, or
non-loopback network is involved, and no elapsed time is an outcome; a watchdog only bounds a hang.

## Given

- One shared `LeanIn.Sched.Executor` and one default-context listener bound with port `0`.
- Exchange `A` uses request id `A` and body `payload-A`; exchange `B` uses id `B` and body `payload-B`.
- A request is the single line `cd1 <id> payload-<id>` terminated by a newline.
- The peer reads complete lines, records each request it has received, and withholds every reply until it
  holds one complete request for each distinct id. It then records a barrier and releases one reply per
  connection: exactly `reply:<that connection's request line>`, after which it closes the connection.

## When

The fixture starts the peer, launches the compiled caller once with the peer's loopback port, and lets it
start both `LeanIn.Runtime.run` computations before either can return. The two-request barrier makes both
computations progress through request submission while each awaits I/O, so neither exchange can finish
before the other has been sent.

## Then

- The peer log holds exactly two complete, well-formed requests, one for id `A` and one for id `B`, and a
  single barrier record that appears after both requests and before either reply.
- The caller's output holds exactly one parsed success record per run, shaped
  `cd1Run|id=<id>|reply=<bytes>`, with ids `A` and `B` once each and no failed record.
- For each id, the recorded reply equals `reply:` followed by the request the peer recorded for that id,
  and equals the reply bytes the peer logged for that id.
- The caller exits `0`.

A missing, repeated, malformed, failed, swapped or misassociated record fails this scenario's `Then`. The
caller's exit status is reported with the assertion because it is the cause: on a revision where the two
calls drive one default context without serialization, the process may abort before either exchange
returns, and the two success records are then absent. The abort alone is not the assertion; the absence of
the bound records is.

## Detector controls, in the same invocation

The fixture's correlation detector is exercised on a synthetic caller output and peer log built from the
record syntax alone, and on negative controls derived from that pair:

- the well-formed pair must be accepted;
- the same pair with the two replies swapped between the records must be rejected;
- the same pair with one record repeating the other's reply must be rejected.

A control that does not hold is a fixture defect, reported as a setup error, never as this scenario's
failure.

## Exit status

- `0`: the controls hold and the `Then` holds.
- `1`: the `Then` does not hold, including an absent, repeated, malformed, failed, swapped or
  misassociated record, or a caller that exits non-zero after the exchanges.
- `2`: setup — the build, the caller's compile or link, the peer's startup, the caller's start line, a
  watchdog expiry, or a false detector control. A timeout is a bounded wait and not this scenario's
  assertion.

## Command

```bash
nix develop -c bash tests/concurrent-driver-contract.sh CD1
```

The fixture builds the tree it is invoked from (`lake build tcpClient`, whose link response the compiled
caller reuses), compiles the caller, writes the peer, and runs one exchange. The same command therefore
measures whichever revision tree it is invoked in.

# Generic endpoint capability contract

The subject is the endpoint type of the shared capability in `LeanIn.Net.Capability`: `Listener ε L C` and
`Connector ε C`. A downstream consumer constructs both records with an endpoint type of its own, and the
existing TCP consumer, written at the capability's default endpoint, keeps compiling and serving. The driver
that consumes the capability is a temporary native executable: `tests/uds-capability-contract.sh` writes its
Lean source into a temporary directory, compiles it from stdin with `lake env lean --stdin -c` and links it
against the existing `tcpClient` link response file after removing the executable's own root object, as
`tests/tcp-client-contract.sh` does for TC9. Before compiling the consumer, the fixture compiles a
two-definition probe that applies `Listener ε L C ConsumerEndpoint` and `Connector ε C ConsumerEndpoint` and
nothing else, so the endpoint-type observation is isolated from the rest of the consumer. Nothing tracked is
added, and no Lake target changes.

The fixture builds the existing `capabilityTest` and `tcpClient` targets itself, so no separate pre-build step is
required. Run the scenario with `nix develop -c bash tests/uds-capability-contract.sh CAPG1`, from the
repository root. The script's exit status classifies the run exactly:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: the default-endpoint control's record or the consumer's record does not bind the fields the outcome names, or the consumer did not elaborate after the probe accepted its endpoint type |
| `2` | setup failed: no scenario id or an unknown one, a target or the interpreter library that did not build, a missing link input, a consumer that did not link, or probe diagnostics that are not the expected endpoint-arity rejection |
| `3` | the probe's error lines are exactly the two endpoint-arity diagnostics, one per capability record, with no unrelated diagnostic: `Listener` and `Connector` do not accept the consumer's endpoint type at this revision, so the driver produced no record and nothing was asserted |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`3` is reported apart from the other nonzero statuses because it is the capability's own public shape rejecting
the consumer: compiling the probe is the observation, and a compiler rejection is not a Then failure when no
record exists to assert against. `Listener` and `Connector` reject the consumer exactly when their `bind` and
`connect` fields still take `Std.Net.SocketAddress`, because a consumer-defined endpoint type is then no
application. The fixture reports `3` only when the probe's error lines are exactly the two endpoint-arity
errors, one per record, and nothing else failed to elaborate; any other probe diagnostic is a setup failure
(`2`), because it would not establish the absent endpoint type. Once the probe accepts the endpoint type, the
consumer's own elaboration is part of the scenario's `Then`: a consumer whose operations do not take the
generic signature — a bound-address report still fixed to `Std.Net.SocketAddress`, for instance — fails with
`1`, not `2`, because the capability accepted the endpoint type and the operation did not. `124` and `137` are
neither a Then
failure nor a setup failure: the subject produced no record to assert against. The invocation is bounded by
`LEANIN_WATCHDOG` seconds (default `60`) and each build by `LEANIN_BUILD_WATCHDOG` seconds (default `300`); a
watchdog bounds a hang and establishes neither timing nor causality.

The fixture parses only a record's `key=value` fields, rejects a field without that form, an empty or malformed
key, and a repeated key, and requires exactly one record line. Every asserted value is bound to its own record
field.

## CAPG1 — a downstream consumer applies the capability to its own endpoint type

**Actor:** a downstream Lean consumer of `LeanIn.Net.Capability`, compiled as the temporary native driver the
fixture builds; the existing `capabilityTest` executable in its `listener-connector` mode is the affirmative
control.

**Boundary:** the public invocation `nix develop -c bash tests/uds-capability-contract.sh CAPG1`; the fixture
observes the compilation of the consumer, the consumer's exit status and stdout, and the control's exit status
and stdout. The consumer's endpoint, listener handle and connection handle are its own structures, unrelated to
`Std.Net.SocketAddress`; the consumer never opens a socket, reads the clock or touches a filesystem path.

**Given:** the consumer defines `ConsumerEndpoint` (a name), `ConsumerListener` (the endpoint it was bound to)
and `ConsumerConn` (the endpoint it reached). It assigns `bind` at `ConsumerEndpoint`, `sockName` and `accept`
at `ConsumerListener` (both reporting the endpoint that listener was bound to), `close` at the listener handle,
and `connect` at `ConsumerEndpoint`. The two endpoint values it passes are the fixed names
`consumer-bind` (to `bind`) and `consumer-connect` (to `connect`), which differ, so a value carried over from one
call can never satisfy the other's binding. The control's `capabilityTest` target applies the capability at
three arguments, so it keeps compiling only while the endpoint type stays defaulted to `Std.Net.SocketAddress`.

**When:** the caller invokes the scenario once.

**Then:** the control exits 0 and prints exactly one `capabilityTest|listener-connector|...` record whose parsed
fields satisfy `bound=v4`, a decimal `port` in `1`–`65535`, `sent=received`, both counts equal to the byte length
of the record's own `payload` field, `match=yes`, and `close=ok`; the fixture derives that length from the
record's payload bytes rather than retyping it. The consumer then compiles, links, exits 0 and prints exactly one
`udsCapability|capg1|...` record whose parsed fields satisfy `bindEndpoint = bound = sockName = accepted` and
`connectEndpoint = reached`. `bound` is the endpoint in the handle `bind` returned, `sockName` is the endpoint
that listener reported for that handle, `accepted` is the endpoint in the connection `accept` returned for the
same listener, and `reached` is the endpoint in the connection `connect` returned. A record whose values merely
repeat the inputs, whose bound-address report names a different endpoint, or whose connection names the other
call's endpoint, fails even while every expected token is present.

**Why:** a transport that uses filesystem-path endpoints and one that uses IP endpoints must be the same
capability, so a downstream consumer must be able to instantiate the listener and connector records at an
endpoint type of its own while a consumer written against the default endpoint keeps working unchanged.

**Limits:** the consumer's capability bodies are in process and report the endpoint they were given; the
scenario establishes that the public records accept a consumer-defined endpoint type and that their operations
run at that type, not that any real transport serves it. It calls `sockName` and requires the bound endpoint, so
the bound-address report is pinned to the endpoint type; the scenario claims no socket address for it. The
control's exchange is one
payload on one ephemeral loopback endpoint inside the existing executable, which is the repository's existing
local fixture shape and not an external service. No assertion depends on elapsed time or on a live-clock
deadline.

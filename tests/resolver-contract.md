# Resolver seam contract

`Tcp.connectHost` takes an optional `Resolver`; when the caller supplies none the connection uses
`Resolver.default`, the runtime's cancellation-aware libuv lookup. These checks drive that public seam from a
downstream Lean client and read the records the client prints. R1–R3 use a loopback-only fixture and a fake
resolver inside the client process; DOC1 reads the seam's documentation and its implementation backing. No
external network service or model is involved, and no assertion depends on elapsed time or on a
monotonic-clock reading.

The fixture is `tests/resolver-contract.sh`. For R1–R3 it builds the existing `tcpClient` target so Lake
refreshes the native link response, writes a temporary Lean driver in its own temporary directory, compiles it
to C with `lake env lean --stdin -c`, and links it with `lake env leanc` against the refreshed
`.lake/build/bin/tcpClient.rsp`, with the executable's `main` object removed and the resolver object added if the
response lacks it. The driver imports `LeanIn` for the public runtime and scheduler support and `LeanIn.Net`
for the network umbrella exports; it calls `LeanIn.Net.Tcp.connectHost` and uses the public
`LeanIn.Net.Resolver` values, importing no private module, so the checks act at the public boundary; no
executable target or repository file is added. `lean --run` cannot invoke the socket shim's
native externs, so it cannot carry these checks.

A failure before a scenario's own assertion — the target did not build, the driver did not compile or link, a
record is absent, repeated or malformed, a required reading is missing or non-numeric, or the affirmative
control did not hold — is a setup error with exit 2. A scenario's own Then that does not hold exits 1. The
fixture's watchdog bounds a hang; it does not establish timing or causality.

```sh
nix develop -c lake build tcpClient
nix develop -c bash tests/resolver-contract.sh R1 R2 R3 DOC1
```

Numeric loopback hosts and a listener on `127.0.0.1` keep the R scenarios local. `connectHost` reads
`IO.monoNanosNow` for its total connect deadline, but no assertion depends on elapsed time or on that reading;
each outcome rests on the resolver-call count, the supplied and accepted addresses, and the typed result.

## R1 — an injected resolver replaces the native lookup and supplies the connected address

**Actor.** A downstream Lean TCP client that imports `LeanIn` for the public runtime and scheduler support and
`LeanIn.Net` for the network umbrella exports, running a default-resolver control and one injected connection in
the same process.

**Given.** A loopback echo fixture listening on `127.0.0.1`. The control host is the numeric literal
`127.0.0.1`. A fake `Resolver` records every `(host, port)` it is asked for and returns
`Resolved.ofAddress (Runtime.loopback port)`, so the returned address and its family come from the production
helper rather than being retyped in the fixture.

**When.** The client calls `Tcp.connectHost "127.0.0.1" port` (default resolver) and exchanges the payload
`control`; then it calls `Tcp.connectHost "127.0.0.2" port (resolver := fake)` and exchanges the payload
`injected`. The two calls are the scenario's two actions in one driver invocation, and the fake is the only
supplied behavior on the second path.

**Then.** The client's single `resolve|r1|` record is parsed field by field, and each value is bound to its own
named field rather than to tokens concatenated across the record:

- `defaultStartedDelta=1` — the affirmative control: the same `Runtime.Io.resolveStats.started` reading sees the
  default lookup run on the control call.
- `injectedStartedDelta=0` — the injected call starts no native lookup.
- `calls=1`, `callHost=127.0.0.2`, `callPort=<port>` — the fake is asked exactly once, for the injected host and
  for the port the connection was opened to.
- `control=control` and `injected=injected` — the payload the fixture echoes back through each connection.
- The fixture's accepted-connection log is exactly `control` then `injected`, so the connection the injected
  call accepted is the one built from the fake's `127.0.0.1` address, not from a lookup of `127.0.0.2`.

The control's started delta and echoed payload are the affirmative control for the detector and the fixture; if
they do not hold, the fixture reports a setup error rather than reading the injected fields.

**Why.** An injected resolver must decide the connection: the supplied address has to reach the socket, and the
native lookup must not also run. A path that ignores the resolver and resolves the host itself fails both the
call count and the accepted payload.

## R2 — a resolver refusal reaches the caller as `.dns`

**Actor.** The same downstream Lean TCP client, making one injected connection.

**Given.** A fake `Resolver` that records its invocation and returns `ResolveFailure.failed` for numeric host
`127.0.0.2`.

**When.** The client calls `Tcp.connectHost "127.0.0.2" port (resolver := fake)` and captures the result.

**Then.** The client's single `resolve|r2|` record is parsed field by field: `calls=1`, `callHost=127.0.0.2`,
`callPort=<port>`, `connect=dns`. The typed failure is the value the fake's refusal produced, not a connection
failure that happened to occur on the host.

**Why.** Callers branch on `.dns` for name resolution and on `.connect` for an attempted address; collapsing a
resolver refusal into `.connect` loses that distinction.

## R3 — a local resolver failure reaches the caller as `.io`

**Actor.** The same downstream Lean TCP client, making one injected connection.

**Given.** A fake `Resolver` that records its invocation and returns `ResolveFailure.local` for numeric host
`127.0.0.2`.

**When.** The client calls `Tcp.connectHost "127.0.0.2" port (resolver := fake)` and captures the result.

**Then.** The client's single `resolve|r3|` record is parsed field by field: `calls=1`, `callHost=127.0.0.2`,
`callPort=<port>`, `connect=io`. The typed failure is the value the fake's local failure produced.

**Why.** A local resolver or loop failure is an I/O failure, distinct from the resolver's own refusal.

## DOC1 — the default resolver's platform semantics and their implementation backing

This is a focused documentation check, not a behaviour scenario: it has no meaningful runtime actor. The check
extracts the module's default-resolver paragraph and the `Resolver.default` docstring and asserts, in those
extracted passages rather than across the concatenated file, that:

- the default submits the platform libc `getaddrinfo` through libuv's threadpool (`uv_getaddrinfo`);
- `/etc/hosts` and search-domain behaviour belong only to `Resolver.default`, and a custom resolver promises
  only its own implementation's behaviour.

It then binds the documentation's claim to the code it names, each relation read from its own named scope:

- `Resolver.default` calls `Runtime.Io.resolveChecked`;
- `Runtime.Io.resolveChecked` reaches `resolveCore`, which submits through `submitResolve`;
- `submitResolve` submits through `npUvResolve`, the `np_uv_resolve` extern;
- `np_uv_resolve` enqueues a `SUB_RESOLVE` submission;
- only inside `apply_submit`'s `if (s->kind == SUB_RESOLVE)` branch does the check require a `uv_getaddrinfo`
  call, and that branch is extracted as a balanced block ending at its own closing brace, so a call in a later
  branch or elsewhere in the file cannot satisfy it. No whole-file search or call count is used.

Each relation is read from its own block, so a sentence in one place and an unrelated occurrence in another
cannot satisfy it. A missing paragraph, docstring, or backing step is the check's own failure (exit 1); a
missing source file is a setup error (exit 2).

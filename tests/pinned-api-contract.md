# Pinned API contract

This contract covers two independent public properties of the pinned serving surface:

- a streamed response's success finalizer runs exactly once, even when it raises;
- the request `BodyReader` remains an opaque, read-only public capability.

Command: `nix develop -c bash tests/pinned-api-contract.sh`. The fixture writes its temporary Lean callers
and probes under `.lake/pinned-api-contract.*` and removes them on exit.

Exit 2 is a setup failure: the imported modules did not build, a probe failed for a reason other than the
one its check expects, an affirmative control did not resolve, or the route and its client did not execute.
Exit 1 is one of the two properties' own assertion. The two properties are reported separately and the
command continues past an assertion failure, so one failing property does not hide the other.

## A failing success finalizer runs exactly once on the public pinned route

**Actor.** A downstream application author returning a streamed response through the `Std.Http`-shaped
handler layer.

**Boundary.** The public `Runtime.serveGroupCarriers` route dispatching the supplied `StdHandler` to
`Server.serveConnStd`, with a local HTTP client over the invocation's ephemeral loopback listener. The
`StdHandler` is built per connection over the route's `PinnedConn`; the fixture never calls an internal
driver or finalizer helper.

**Given.** The handler is a `StdHandler` whose `onRequest` returns a streamed response: its
`ResponseBody.stream` producer writes one chunk through the provided sink and applies the pinned-level
`Pinned.finally` hook over the producer's own result, preserving that result. The finalizer increments a
test-owned `IO.Ref Nat` and then raises a fixed `IO.Error`; the request is `GET`, so the stream is not
skipped by `HEAD` or by a status that forbids a body.

**When.** The local client sends one `GET` through the public pinned route and the one-request fixture
observes route completion.

**Then.** The same invocation's parsed `finalizerCount` is exactly `1`, despite the finalizer raising. The
counter is the effect of the application's own finalizer, not an implementation log; zero or two executions
fails this assertion.

**Why.** Cleanup must execute once when cleanup after a successful body itself fails; duplicate execution
repeats an externally visible cleanup effect.

**Limits.** This scenario observes the success path with a failing finalizer. Exact-once finalization on
error and on abort is the VM-level check in `tests/vm-scope.sh`, which this contract neither repeats nor
extends. The counter increment is the handler's arbitrary IO and runs through the public
`PinnedConn.awaitLeaf` escape; the pinned continuation resumes on the connection's carrier, and no pinned
affinity is claimed for the off-carrier leaf body itself. The route is observed through its public group
form on an OS-selected loopback port; no remote service, live clock, model, or external file participates.

## The request BodyReader remains an opaque read-only public capability

**Actor.** A downstream Lean module importing `LeanIn.Http.Server` that holds a `BodyReader` parameter.

**Boundary.** A separate consumer module; the assertion is public name and type resolution, not inspection
of source internals.

**Given.** The module has `r : Server.BodyReader`. A positive control uses `recv`, `drained`, `leftover`,
`readAll`, and the allowed field projection `r.peer`. Separate probes attempt public construction
(`Server.BodyReader.mk`) and representation elimination (an elaboration-only `#check` of the typed
four-field extraction through `Server.BodyReader.rec`). Each negative probe carries the resolving
`#check @Server.BodyReader.recv` control; the recursor probe also resolves `#check @List.rec`.

**When.** One command compiles the safe controls and each forbidden-access probe with the same import and
toolchain. Every negative probe must fail with exactly one compiler diagnostic of the expected
unknown-constant/identifier class naming that same target. A missing control, an unrelated diagnostic, or
extra diagnostics is a setup failure, not absence evidence.

**Then.** The safe operations, `r.peer`, and `List.rec` resolve, while representation construction and
elimination do not. A forbidden probe that compiles fails this contract's own assertion. The recursor
assertion is `#check` only and never defines a declaration, so Lean's code generation is not asked to
support the recursor.

**Why.** A request body's framing, buffering, and size limit belong to the serving driver. A public
constructor or eliminator exposes the representation those safe operations are meant to hide: a consumer
could build a reader, or take one apart, instead of reading through it.

**Limits.** The contract is compile-time name and type resolution over the probed public names. It does not
claim that the representation is unreachable through helpers this contract does not probe.

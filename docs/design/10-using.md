# 10 — Using

This chapter follows one composition, not a compiled program: a caller owns a carrier loop, serves one listener on it with `Runtime.serveShared`, and composes a downstream pool against the same loop and executor.

The caller creates and registers `lp` through `Runtime.withCarrierLoop`, then serves while `Runtime.runOn lp e` drives the calling thread. The serving entry point creates, registers, stops and frees no loop and starts no carrier, so the loop outlives the call ([Net:1960–1963](../../LeanIn/Runtime/Net.lean#L2051-L2054)). `Runtime.serveShared` gives each admitted body a `Conn`, not a `Req` ([Net:1996–2002](../../LeanIn/Runtime/Net.lean#L2087-L2093)). Admitted bodies are launched on worker `0`'s pinned lane for the caller to drain; a nested `Runtime.runOn lp e` client operation keeps its shared/stealable root placement and carries no caller-thread affinity promise ([Net:1965–1979](../../LeanIn/Runtime/Net.lean#L2056-L2070)). The same-pair composition is documented: an `sc-http-lean` handler can construct its `TransportLeanin.Pool` with this same `lp` and `e`, and its client operations enter that loop through `Runtime.runOn lp e` ([Net:1981–1982](../../LeanIn/Runtime/Net.lean#L2072-L2073), [docs/interface.md:546-564](../interface.md#L546-L564)).

Pool-specific facts below are downstream source, external (`sc-http-lean@4bfc6e952091922dfa13d43b8283f290b9b129e6`); no source for them exists in this tree. The `TransportLeanin.Pool` module defines `TransportLeanin.pooledPool`, constructed with the same `lp` and `e` and a `controls : IO Controls` factory ([downstream Pool.lean:222-226](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L222-L226)). The handler makes one `Http.Session.Pool.sendBounded(pool, request, limit)` request and then replies on the accepted `Conn` ([downstream Http/Session/Pool.lean:1062-1064](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/Http/Session/Pool.lean#L1062-L1064)). This is a prose worked example. The LeanIn fixture uses raw TCP with the Runtime serving entry point ([fixture:203](../../tests/caller-loop-serve-contract.lean#L203)); the downstream C5 same-loop pool contract uses `HttpServerLeanin.serveShared`, not LeanIn's `Runtime.serveShared` ([downstream Server.lean:1338-1353](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/HttpServerLeanin/Server.lean#L1338-L1353), [C5:180-181](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L180-L181), [227](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L227), [253](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L253), [266](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L266)). The C5 same-loop contract covers the downstream serving entry point, not LeanIn's `Runtime.serveShared`, so it is not evidence for it.

The narrative is scoped to one Pool call issued from the handler step that runs on the loop-owning caller thread ([Net:1965–1967](../../LeanIn/Runtime/Net.lean#L2056-L2058)). The downstream `pooledPool` requires every operation and carrier use to stay on the loop-owning caller thread ([downstream Pool.lean:217-220](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L217-L220)). This example does not establish that another pool operation from a nested continuation is safe, because LeanIn's nested `Runtime.runOn` continuation has no caller-thread affinity ([Net:1974–1979](../../LeanIn/Runtime/Net.lean#L2065-L2070)).

## Stop and deadlines

`sendBounded(pool, request, limit)` has no per-request stop or deadline arguments. The Pool's `controls : IO Controls` factory is supplied at construction and invoked separately on the acquire/connect path and on the exchange path ([downstream Pool.lean:187-195](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L187-L195), [107-112](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L107-L112)). `Controls` has `stop`, a per-read `readDeadline`, and an absolute `deadlineAt` ([downstream Config.lean:56-82](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Config.lean#L56-L82)). A stop token closed over by that factory is pool/factory-scoped: it is the stop the reads use, not a per-request `sendBounded` cancellation. This does not claim that a stop reaches an in-flight raw read or write; the transport's stop and deadline race only the non-consuming per-read readiness wait ([docs/transport:20-39](../transport.md#L20-L39)). A stop handle is settled through the task protocol, not by a bare token set ([Task:1069](../../LeanIn/Task/Basic.lean#L1069), [interface:476-479](../interface.md#L476-L479)). Those separate invocations also mean a fresh connection's acquire and exchange can receive separately minted deadline budgets; a reused carrier only does the exchange. That is not one total request or serve deadline. `Runtime.serveShared` itself has no stop or deadline parameter; `count?` only limits admitted connections ([Net:1984–1989](../../LeanIn/Runtime/Net.lean#L2075-L2080)).

### From the systems side

Read this as one loop/executor pair serving inbound connections and driving outbound client work, not a second runtime. The serving entry point owns admission; the pool owns its client calls, and stop/deadline stays per read/exchange.

### From the Lean side

`Runtime.serveShared` runs a `Conn -> Shared` body. The downstream pool is a separate API over the same `lp`/`e`; its `controls` factory is not a per-request `sendBounded` stop or deadline argument.

## Interpreter loading

`lake env lean --run` needs LeanIn's native symbols in the Lean interpreter, and one loader entry is the whole
invocation. Build the self-contained shared library once with `lake build LeanIn:shared`:

```sh
nix develop -c lake build LeanIn:shared
nix develop -c lake env lean --load-dynlib=<LeanIn package>/.lake/build/lib/libleanin_LeanIn.so --run <file.lean>
```

`libleanin_LeanIn.so` folds the root package's production native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`, `stream_job`), the dependency `«leanin-core»`
package's `leanin-core/.lake/build/lib/libsync_core.a`, and the compiled `LeanInCore` Lean objects
into one library, with no root native-library or dependency shared-library `NEEDED` entries. The
root static archive stays flat; a manual static consumer adds
`leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export`. A downstream Lake package builds
the dependency with `nix develop -c lake build @leanin/LeanIn:shared` and passes that package's
`.lake/build/lib/libleanin_LeanIn.so`; the invocation works from arbitrary downstream package and
benchmark directories and from a copied closure holding only the one `libleanin_LeanIn.so` and the
merged root and `LeanInCore` `.olean` tree. No `LD_PRELOAD` or symbol-interposition step is involved,
compiled executables keep their existing static-archive links, and a missing or unreadable loader
path fails the run loudly. The separate proof package builds with
`nix develop -c bash -c 'cd leanin-core-proofs && lake build'` and its concrete models, proofs and
trace harnesses are not in the ordinary LeanIn build graph. The focused contract is
[`tests/interpreter-loader-contract.md`](../../tests/interpreter-loader-contract.md) (`NL1`–`NL4`).


## References

The caller-owned serving entry point and composition are in [`docs/interface.md`](../interface.md); the transport stop/deadline contract is in [`docs/transport.md`](../transport.md); the authoring surface is in [`docs/async-guide.md`](../async-guide.md).

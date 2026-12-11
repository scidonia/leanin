# 08 - Using

This chapter follows one composition, not a compiled program: a caller owns a carrier loop, serves one listener on
it with `Runtime.serveShared`, and composes a downstream pool against the same loop and executor.

The caller creates and registers `lp` through `Runtime.withCarrierLoop`, then serves while `Runtime.runOn lp e`
drives the calling thread. The route creates, registers, stops and frees no loop and starts no carrier, so the loop
outlives the call ([Net:1760-1763](../../LeanIn/Runtime/Net.lean#L1760-L1763)).
`Runtime.serveShared` gives each admitted body a `Conn`, not a `Req`
([Net:1796-1802](../../LeanIn/Runtime/Net.lean#L1796-L1802)).
Admitted bodies are launched on worker `0`'s pinned lane for the caller to drain; a nested `Runtime.runOn lp e`
client operation keeps its shared/stealable root placement and carries no caller-thread affinity promise
([Net:1765-1779](../../LeanIn/Runtime/Net.lean#L1765-L1779)).
The same-pair composition is documented: an `sc-http-lean` handler can construct its `TransportLeanin.Pool` with
this same `lp` and `e`, and its client operations enter that loop through `Runtime.runOn lp e`
([Net:1781-1782](../../LeanIn/Runtime/Net.lean#L1781-L1782),
[docs/interface.md:544-562](../interface.md#L544-L562)).

Pool-specific facts below are downstream source, external
(`sc-http-lean@4bfc6e952091922dfa13d43b8283f290b9b129e6`); no source for them exists in this tree. The `TransportLeanin.Pool` module defines `TransportLeanin.pooledPool`, constructed with the same `lp` and `e` and a
`controls : IO Controls` factory
([downstream Pool.lean:222-226](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L222-L226)).
The handler makes one `Http.Session.Pool.sendBounded(pool, request, limit)` request and then replies on the accepted
`Conn` ([downstream Http/Session/Pool.lean:1062-1064](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/Http/Session/Pool.lean#L1062-L1064)).
This is a prose worked example. The LeanIn fixture uses raw TCP with the Runtime route
([fixture:203](../../tests/caller-loop-serve-contract.lean#L203)); the downstream C5 same-loop pool contract uses
`HttpServerLeanin.serveShared`, not LeanIn's `Runtime.serveShared`
([downstream Server.lean:1338-1353](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/HttpServerLeanin/Server.lean#L1338-L1353),
[C5:180-181](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L180-L181),
[227](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L227),
[253](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L253),
[266](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/http-server-leanin/check/C5SameLoopPoolContract.lean#L266)).
The C5 route is not evidence for the LeanIn Runtime route.

The narrative is scoped to one Pool call issued from the handler step that runs on the loop-owning caller thread
([Net:1765-1767](../../LeanIn/Runtime/Net.lean#L1765-L1767)).
The downstream `pooledPool` requires every operation and carrier use to stay on the loop-owning caller thread
([downstream Pool.lean:217-220](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L217-L220)).
This example does not establish that another pool operation from a nested continuation is safe, because LeanIn's
nested `Runtime.runOn` continuation has no caller-thread affinity
([Net:1774-1779](../../LeanIn/Runtime/Net.lean#L1774-L1779)).
## Stop and deadlines
`sendBounded(pool, request, limit)` has no per-request stop or deadline arguments.
The Pool's `controls : IO Controls` factory is supplied at construction and invoked separately on the acquire/connect
path and on the exchange path
([downstream Pool.lean:187-195](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L187-L195),
[107-112](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Pool.lean#L107-L112)).
`Controls` has `stop`, a per-read `readDeadline`, and an absolute `deadlineAt`
([downstream Config.lean:56-82](https://github.com/scidonia/sc-http-lean/blob/4bfc6e952091922dfa13d43b8283f290b9b129e6/packages/transport-leanin/TransportLeanin/Config.lean#L56-L82)).
A stop token closed over by that factory is pool/factory-scoped: it is the stop the reads use, not a per-request
`sendBounded` cancellation. This does not claim that a stop reaches an in-flight raw read or write; the transport's
stop and deadline race only the non-consuming per-read readiness wait
([docs/transport:20-39](../transport.md#L20-L39)).
A stop handle is settled through the task protocol, not by a bare token set
([Task:1069](../../LeanIn/Task/Basic.lean#L1069),
[interface:474-477](../interface.md#L474-L477)).
Those separate invocations also mean a fresh connection's acquire and exchange can receive separately minted deadline
budgets; a reused carrier only does the exchange. That is not one total request or serve deadline.
`Runtime.serveShared` itself has no stop or deadline parameter; `count?` only limits admitted connections
([Net:1784-1789](../../LeanIn/Runtime/Net.lean#L1784-L1789)).
### From the systems side
Read this as one loop/executor pair serving inbound connections and driving outbound client work, not a second
runtime. The route owns admission; the pool owns its client calls, and stop/deadline stays per read/exchange.
### From the Lean side
`Runtime.serveShared` is a `Conn -> Shared` route. The downstream pool is a separate API over the same `lp`/`e`; its
`controls` factory is not a per-request `sendBounded` stop or deadline argument.
## References
The caller-owned route and composition are in [`docs/interface.md`](../interface.md); the transport stop/deadline
contract is in [`docs/transport.md`](../transport.md); the authoring surface is in
[`docs/async-guide.md`](../async-guide.md).

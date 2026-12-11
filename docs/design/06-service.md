# 06 - Service

A `Service` is a request/response boundary. It accepts `Req` values, a `Handler`/`Runner` transforms an accepted
request to `Res`, and `publish` sends the result. That is the boundary: request payloads and responses, not a TCP
connection body ([Service:195-205](../../LeanIn/Async/Service.lean#L195-L205),
[433-434](../../LeanIn/Async/Service.lean#L433-L434),
[436-452](../../LeanIn/Async/Service.lean#L436-L452)).
Its admission, placement, handler-mode, cancellation and drain mechanics are in
[`docs/async-guide.md:193-236`](../async-guide.md#L193-L236); this page does not repeat them.
## Service is not a TCP route
`Runtime.serveShared` is the connection route: it runs on a caller-owned loop and gives its body a `Conn`, not a
`Req` ([Net:1760-1763](../../LeanIn/Runtime/Net.lean#L1760-L1763),
[1796-1799](../../LeanIn/Runtime/Net.lean#L1796-L1799)).
It also has its own drain accounting: admitted bodies are added to a `Task.Registry` and
`joinAllFirstError` waits for them ([Net:1716-1719](../../LeanIn/Runtime/Net.lean#L1716-L1719),
[1732-1735](../../LeanIn/Runtime/Net.lean#L1732-L1735)).
There is no adapter between that route and a Service. Nested client `IO` on `serveShared` gets no caller-thread
affinity promise ([Net:1774-1779](../../LeanIn/Runtime/Net.lean#L1774-L1779)).
### From the systems side
A `Service` is a request/response boundary: `Req` in, `Res` published. A `serveShared` route is a connection
boundary: `Conn` bodies in, drained by the route.
### From the Lean side
`Runner`/`Handler` and `publish` are the Service's request-to-response interface; `serveShared` instead supplies a
`Conn` body and has its own `Task.Registry` drain, with no adapter.
## References
The interface is in [`docs/interface.md`](../interface.md), the authoring surface is in
[`docs/async-guide.md`](../async-guide.md), and the channel contract is in
[`docs/channels.md`](../channels.md).

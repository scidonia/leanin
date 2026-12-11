# The LeanIO backend's effect signature, after Frank

Status: design decision for the port. It borrows Frank's shape (Lindley, McBride, McLaughlin, "Do Be Do Be Do") for the application-facing interface; it does not claim Frank's type-and-effect system, which Lean does not implement here.

## What we take from Frank

1. **Effects are abilities, named and typed.** A computation is typed by a signature of abilities it may perform; the operations are the abilities' methods, not a bag of monad actions. So the backend's application interface is a **signature**, not `ContextAsync` renamed:

   | ability | operations                                                                    | what a handler must decide                                                                                                   |
   | ------- | ----------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
   | `recv`  | receive up to n bytes, EOF, failure                                           | body framing, limits, unread-body drain                                                                                      |
   | `send`  | write chunks, flush, close                                                    | response framing, backpressure, half-close                                                                                   |
   | `sleep` | wait until an instant or a deadline                                           | cancellation on shutdown; today a peer's disconnect cancels a body read or response write, not an unrelated sleep or a child |
   | `spawn` | child computation, scoped                                                     | ownership of child failure and of its completion                                                                             |
   | `throw` | raise, catch                                                                  | middleware error scope, including across suspensions                                                                         |
   | `abort` | transport failure observed by the driver; not catchable by `throw`'s handlers | nothing — a cancelled request is closed, never answered                                                                      |
   | `io`    | blocking filesystem work                                                      | which pool carries it                                                                                                        |

1. **Handlers are typed transformers of a signature.** Middleware is a handler for a sub-signature: `catchErrors` handles `throw`, `requestLogger` observes (performs nothing), `auth` may perform `recv`/`throw` and must not silently swallow cancellation. Composition order is the nesting order of handlers, which is exactly the property the middleware tests check.

1. **Deep handling and one return clause.** The session's driver is the deep handler for `recv`/`send`/`sleep`: it owns the connection loop, so a suspension does not escape to the route author. A route handler sees only `AppM`; it never sees a completion cell, a push function or a loop.

1. **Reasoning per ability, not per implementation.** Each ability carries a contract (pre/post, and what a handler must preserve). LeanIn already states primitive contracts in `LeanIn/Theory/Bridge.lean` and models the service in `LeanIn/Model/Service.lean`; the backend's signature is the application-level face of those. A handler is correct when it preserves the contracts of the abilities it does not handle and implements the one it does.

## What we deliberately do not take

- **No inferred effect rows.** Frank infers a computation's effects; the `async` compiler here classifies `await` sites syntactically and the application monad is a concrete Lean type. The signature is therefore a documented contract plus a Lean structure, not a checked row system. Saying otherwise would be a false claim, and a `MonadExcept` instance is not evidence of Frank's handler typing.
- **No polymorphic handlers over arbitrary signatures** until the compiler can compile them. The first backend fixes one signature; parameterising it later is a compiler-generalisation step, as the porting plan says.

## Consequences for the first backend

- `AppM` is defined as a computation over the signature above, with operations that map onto LeanIn primitives (`Io.recvRaw`/`recvStallRaw`, `sendRaw`/`sendAllRaw`, `sleepRaw`, spawn, `closeRaw`).
- The request scope (cancellation, cleanup) is a handler *around* the route computation, so a middleware that catches errors cannot accidentally catch a cancellation meant for the scope: they are different abilities. The **native streaming backend now implements the abort half of that**, and only it: `LeanIn.Runtime.VM`'s `abortE`/`tryAbortE`/`Outcome` and the driver's `requestScope` turn a peer's own I/O failure into a tagged outcome; the driver then closes the connection and attempts no further response — bytes already sent stand and are not retracted — while `catchErrors` answers ordinary raises only (D23; HC1 and HC2 in `tests/http-cancel-contract.md`). Still outstanding from this list: user-triggered cancellation of an arbitrary parked handler, child-request and blocking-job cancellation, shutdown/drain, and the cleanup actions a scope would run on exit — none is delivered by that scope, and the buffered entrypoint has no scope at all.
- Each ability gets a contract test at the boundary: body framing and unread-body drain for `recv`, ordering and half-close for `send`, cancellation for `sleep`/spawn, exactly-once cleanup for `throw`/scope exit.
- The method token is preserved (or refused explicitly) at the `recv`/parse boundary rather than collapsed: Std's `Method` has no `other` constructor, so an unknown token must not become a different known method.

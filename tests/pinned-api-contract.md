# Pinned and shared public API contract

`LeanIn.Runtime.Net` publishes the pinned/shared boundary as types. `Pinned α` is work that belongs to one
carrier; `Shared α` is the explicit other side, work with no carrier identity; `PinnedConn` is a connection
whose completions are already routed to its accepting carrier; and `PinnedEnv` is the environment a pinned
serving route supplies. Each value keeps its implementation behind an opaque representation token
(`Pinned.Repr`, `Shared.Repr`), and the raw `Task.EAsync`/`Task.Async` behind a value never crosses the
boundary: no public constructor, operation or field turns a token back into a computation, and the six
carrier-side names that would do so (`Pinned.mk`, `Pinned.repr`, `Pinned.run`, `PinnedEnv.postOwner`,
`PinnedConn.conn`, `PinnedConn.ownerWorker`) are private. A downstream consumer writes its handlers against
the public instances and hands them to the pinned routes; it neither builds nor inspects the carrier-side
values itself. The generated structure eliminators (`Pinned.casesOn`, `Pinned.rec`) are public, and that is
allowed: they reach the opaque token and nothing else.

This contract observes both directions at the Lean compiler, on a separate consumer module whose only import
is `LeanIn.Runtime.Net`: what that module must be able to write, and what the compiler must refuse.

## Command

```bash
nix develop -c bash tests/pinned-api-contract.sh PA1
```

The fixture creates `.lake/` if the checkout does not have one, leaving any existing build tree there intact, and
makes its scratch directory under it. It then builds the `LeanIn.Runtime.Net` target with the build log written
into that scratch directory, writes its probes there, compiles each probe with `lake env lean`, and removes only
its own scratch directory on exit. Exit 2 is a setup failure — `.lake/` or the scratch directory could not be
made, the target did not build, a probe failed for a reason other than the stated refusal, or a detector did not
find its affirmative control. Exit 1 is the contract's own outcome. Nothing is executed beyond the compiler and
the library build; the probes bind no socket, read no clock, and call no external service.

## PA1 — a consumer composes pinned work through the public instances and cannot leave the boundary

**Actor.** A downstream Lean module whose only import is `LeanIn.Runtime.Net`.

**Boundary.** `lake env lean` on that module inside the fixture: the compiler's name resolution, elaboration
and code-generation decisions for the module's public surface.

**Given.** A consumer probe that declares a handler over the published types, a shared value, and an
eliminator-to-token definition; one probe per forbidden operation and per forbidden construction; one probe
per generated eliminator, beside a probe whose signature renders the raw task type; and a probe that scans
the imported environment for public declarations that take a pinned/shared type and return a raw task.

**When.** The fixture compiles each probe in turn, with the refusal probes expected to fail.

**Then.**

1. The composition probe compiles. It declares
   `handler (conn : PinnedConn) : Pinned Unit` in `do` notation, so sequencing, `pure`, `if` and the `IO` lift
   come from the public `Monad`, `MonadExcept` and `MonadLift` instances; it declares a failure handler over
   the same shape with `try`/`catch`; it declares `Shared.ofAsync` on an ordinary `Task.Async`; and it defines
   `onlyToken {α} (p : Pinned α) : Pinned.Repr α` with `Pinned.rec`, so the eliminator is reachable and its
   result is exactly the opaque token.
2. The generated eliminators expose only the token. `#check LeanIn.Runtime.Pinned.casesOn` and
   `#check LeanIn.Runtime.Pinned.rec` each print a signature that names `Pinned.Repr` and does not name the raw
   task type. The check runs beside a rendering control, `#check LeanIn.Runtime.Shared.ofAsync`, whose
   signature does name the raw task type, so the exclusion is observed on output the same printer produces.
3. Each probe of a forbidden access or construction fails to compile with exactly one diagnostic, and that
   diagnostic is the stated refusal:

   | Probe | Refused operation | Diagnostic |
   | --- | --- | --- |
   | `#check LeanIn.Runtime.Pinned.mk` | building the pinned wrapper | ``Unknown constant `LeanIn.Runtime.Pinned.mk` `` |
   | `#check LeanIn.Runtime.Pinned.repr` | reading the representation field by name | ``Unknown constant `LeanIn.Runtime.Pinned.repr` `` |
   | `#check LeanIn.Runtime.Pinned.run` | running pinned work as a raw computation | ``Unknown constant `LeanIn.Runtime.Pinned.run` `` |
   | `#check LeanIn.Runtime.PinnedEnv.postOwner` | posting to the owner lane | ``Unknown constant `LeanIn.Runtime.PinnedEnv.postOwner` `` |
   | `#check LeanIn.Runtime.PinnedConn.conn` | reading the connection out of a pinned connection | ``Unknown constant `LeanIn.Runtime.PinnedConn.conn` `` |
   | `#check LeanIn.Runtime.PinnedConn.ownerWorker` | reading the owner index out of a pinned connection | ``Unknown constant `LeanIn.Runtime.PinnedConn.ownerWorker` `` |
   | `p.repr` on a `Pinned Unit` | the representation field projection | ``Field `repr` from structure `LeanIn.Runtime.Pinned` is private`` |
   | `⟨a⟩ : Pinned Unit` for a raw `Task.Async (Except IO.Error Unit)` | the raw computation as a pinned value | ``Constructor for `LeanIn.Runtime.Pinned` is marked as private`` |
   | `⟨a⟩ : Shared Unit` for a raw `Task.Async Unit` | the raw computation as a shared value | ``Constructor for `LeanIn.Runtime.Shared` is marked as private`` |
   | `⟨…⟩ : Pinned.Repr Unit` | the opaque pinned token | the expected type, named through `Pinned.reprSpec`, is not an inductive type |
   | `⟨…⟩ : Shared.Repr Unit` | the opaque shared token | the expected type, named through `Shared.reprSpec`, is not an inductive type |
   | `↑p` at `Task.EAsync IO.Error Unit` for `p : Pinned Unit` | a coercion out of pinned work | `Type mismatch`, naming `Pinned Unit` and `Task.EAsync IO.Error Unit` |
   | `↑s` at `Task.Async Unit` for `s : Shared Unit` | a coercion out of shared work | `Type mismatch`, naming `Shared Unit` and `Task.Async Unit` |

4. No public operation turns a pinned or shared computation into a raw task. The scan enumerates the imported
   environment's constants, keeps the ones whose type's binders include a `Pinned`, `Pinned.Repr`, `Shared`,
   `Shared.Repr`, `PinnedConn` or `PinnedEnv`, and reports those whose result type's head is
   `LeanIn.Task.Async` (which `Task.EAsync` abbreviates). Private declarations, whose names begin `_private`,
   are outside the published surface and are skipped. The only hit is the probe's own planted control,
   `PinnedApiControl.rawFromPinned`, a public definition with the forbidden shape; any other hit, in
   particular one in the `LeanIn` namespace, fails this scenario.

**Why.** The pinned route's promise is a closed world: a handler is written over `PinnedConn` and `Pinned`, and
the carrier identity and the raw computation stay with the route. If a consumer could build the wrapper, read
the token's field, run the pinned computation itself, or post to the owner lane, the route's placement
guarantee would be advisory rather than a property of the types, and a handler could silently resume on the
wrong carrier.

## Affirmative controls

- The composition probe is the control for the refusal probes' import: the same module resolves and elaborates
  the public `Pinned`, `Shared`, `PinnedConn` and `PinnedEnv` names, their instances, and `Shared.ofAsync`.
- The raw-type rendering control proves the eliminator exclusion is not vacuous: `Shared.ofAsync`'s printed
  signature does contain the raw task type the eliminator signatures must not contain.
- The scan's planted `PinnedApiControl.rawFromPinned` proves the scanner finds the forbidden shape — a public
  operation with a pinned argument and a raw task result — in the very environment it scans. A missing control
  is a setup failure, not a pass.

## Limits

- The checks are compile-time: they observe the compiler's decisions for one downstream module, not where a
  handler runs or which carrier resumes it.
- The generated `Pinned.casesOn`/`Pinned.rec` are allowed to remain public. The contract bounds their printed
  signatures to the opaque token; it does not assert their absence.
- The environment scan reads declaration types, not bodies, and it recognizes a leak only in the shape it
  names: a public constant that takes a pinned/shared type and returns `Task.Async` (or `Task.EAsync`) as its
  result. A conversion routed through some further public wrapper declared outside those types, or through a
  coercion instance whose result type is the class rather than the computation, would not be seen by this scan;
  the `↑` probes cover the coercion-instance shape, and the token-construction and private-name refusals bound
  the rest.
- The eliminator and rendering controls compare the toolchain's pretty-printed `#check` output for the token
  name and the raw type name. A change to the pinned toolchain's printer can make those checks fail or, at the
  rendering control, raise a setup failure; either is reviewed against this text rather than assumed stable.
- The fixture relies on `lake env lean` and a successful `lake build LeanIn.Runtime.Net`; a build failure or a
  refusal probe that fails with other than its one stated diagnostic is a setup failure and demonstrates
  nothing about the boundary.

# The token counter is not a public source name

`LeanIn.Task.Cancel.counter` was a public module-level `initialize` binding of type `Std.Mutex Nat` in 0.12. In
0.13.0 the token allocator is a private `IO.Ref (Option LeanIn.Runtime.AtomicUInt64)`: the binding is
`private initialize`, so no source path outside `LeanIn/Task/Basic.lean` can name it.

This is a public-source API break for 0.13.0: the old name is gone rather than deprecated, and its type changed
from `Std.Mutex Nat` to `IO.Ref (Option AtomicUInt64)`. The allocator's public surface — `Cancel.new`,
`Cancel.newRoot` and `Cancel.id` — is unchanged.

## CV1 — the allocator cell is not a downstream source name

**Actor.** A downstream Lean module consumer.

**Boundary.** The Lean compiler resolving names in a consumer module that imports `LeanIn.Task.Basic`.

**Given.** A generated consumer module that imports only `LeanIn.Task.Basic`, names the public token identity
`LeanIn.Task.Cancel.id`, and attempts `LeanIn.Task.Cancel.counter` in the same module.

**When.** The contract compiles the consumer in the project Lean environment, with the interpreter object and
socket shim loaded so the module's native initializer can run.

**Then.** The public control resolves, so the import and the run are sound; and `LeanIn.Task.Cancel.counter` is
rejected with Lean's unknown-name diagnostic naming that constant. If the consumer compiles, the old public name
is reachable again and the scenario's own `Then` does not hold.

**Why.** A consumer must be able to read a token's identity without being able to name, or therefore depend on,
the allocator cell that closes a 0.13.0 source-level API break.

The compile loads the built `AtomicUInt64` interpreter object and the socket shim, because the module's
initializer creates its atomic cell through the native extern. That loading is fixture scaffolding, not part of
the library's public surface: a missing import or native symbol, or any diagnostic other than the single
unknown-name rejection of `LeanIn.Task.Cancel.counter`, is a setup failure and never the scenario's own failure.

The check reads no source text: the compiler's resolution is the observation.

## Running

```sh
nix develop -c bash tests/cancel-counter-visibility-contract.sh CV1
```

Exit 2 is a setup failure (the library or interpreter loader did not build, the public control did not resolve, or
the compile failed for a reason other than the private name); exit 1 is the consumer resolving
`LeanIn.Task.Cancel.counter`; exit 0 is the private binding remaining unresolvable while the public control
resolves.

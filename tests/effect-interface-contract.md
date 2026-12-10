# Effect interface contract

`LeanIn.Async.awaitOp` is the runtime's awaiting form for a pending computation. It is declared in
`LeanIn.Async`, and `LeanIn.Async.Op` no longer declares it: a module that imported only
`LeanIn.Async.Op` and referred to the qualified name must import `LeanIn.Async` instead. This contract
pins that direct-import compatibility.

Command: `nix develop -c bash tests/effect-interface-contract.sh`. The fixture builds `LeanIn.Async` and
writes its probes under `.lake/`, removing them on exit.

## EI1 — a module that imported only `LeanIn.Async.Op` for the awaiting form must import `LeanIn.Async`

**Actor.** A downstream Lean module that imported only `LeanIn.Async.Op` and referred to
`LeanIn.Async.awaitOp`.

**Boundary.** `nix develop -c bash tests/effect-interface-contract.sh`, which compiles that module with
`lake env lean`.

**Given.** A probe module whose only import is `LeanIn.Async.Op`, containing
`#check LeanIn.Async.awaitOp`.

**When.** The contract compiles the probe.

**Then.** Name resolution fails with `Unknown identifier \`LeanIn.Async.awaitOp\``: the module is present,
and the diagnostic is the resolver's, not a missing import. Any other failure — a missing module, a
malformed probe, a different compiler diagnostic — is a setup failure, not this outcome.

**Why.** `awaitOp` takes the executor's inject and starts a pending computation; it is the runtime's form,
not a runtime-neutral operation. Keeping it in `LeanIn.Async.Op` leaks the runtime into the interface, so
that module no longer declares it and a module importing only it must migrate to `LeanIn.Async`.

The same command also runs two checks beside EI1. It compares the supported import's `#check` output for
`LeanIn.Async.awaitOp` with the pinned baseline signature. It checks that `LeanIn/Async/Op.lean`'s direct
import declarations are exactly `Std`.

## Limits

- EI1 and the signature check are compile-time; the direct-import check reads source declarations. None
  reaches a network service or a live clock.
- The signature comparison is against the baseline pretty-printed `#check` output; a type or argument
  change fails it, while a printer formatting change would need review against the baseline.
- The direct-import check reads the `import` declarations in `LeanIn/Async/Op.lean` itself and requires
  them to be exactly `Std`; it does not follow imports transitively.

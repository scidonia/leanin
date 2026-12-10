# Std.Async driver contract

A compiled `async def` awaits a pending stock computation through the neutral
`LeanIn.Async.Machine.awaitOp` form — route `Unit`, computation `Std.Async.Async` — and submits a
`LeanIn.Async.Op.read` operation through the same `Op.Interface`, then runs through
`LeanIn.Async.StdAsync.drive`. A downstream module whose only import is `LeanIn.Async.StdAsync` names
`MachineEntry` and `drive`, so the driver does not lean on the declaration/compiler module. This
contract pins the generated machine's parsed outcome and that import boundary.

Command: `nix develop -c bash tests/std-async-contract.sh STD1`. The fixture builds
`LeanIn.Async.StdAsync` and `LeanIn.Async`, writes two temporary modules under `.lake/`, runs each with
`lake env lean --run`, and removes them on exit.

## STD1 — a generated `async def` awaits a task-backed `Std.Async.Async` through the neutral form and is driven by `LeanIn.Async.StdAsync.drive`

**Actor.** A downstream Lean application author who writes an `async def` and runs the generated machine
through the public `Std.Async` driver.

**Boundary.** `nix develop -c bash tests/std-async-contract.sh STD1` compiles and runs separate
temporary modules. A driver-only consumer is run through `lake env lean --run` with an import list of
exactly `LeanIn.Async.StdAsync`; it names `MachineEntry` and `drive` and does not import the
declaration/compiler module. A generated-machine source is run through the same entrypoint. The `When`
is that downstream executable invocation: it calls public `LeanIn.Async.StdAsync.drive`, not a private
helper. No `lakefile.lean` target is added.

**Given.** The generated-machine source imports `LeanIn.Async`, `LeanIn.Async.Machine`, and
`LeanIn.Async.StdAsync`. Its one `async def` awaits `LeanIn.Async.Op.read` first, then
`LeanIn.Async.Machine.awaitOp () pending`, with `pending : Std.Async.Async Nat` a stock computation
that resolves `awaitStarted : IO.Promise Unit` and then awaits `release : IO.Promise Nat` through
`Std.Async.MonadAwait.await` — the pinned `MonadAwait IO.Promise` path, so the pending computation is
task-backed rather than a pure value. Neither source uses `LeanIn.Async.awaitOp` or
`LeanIn.Task.Async`.

The fake is a local `LeanIn.Async.StdAsync.Ops`: `read` resolves `readDone` and returns a fixed
successful `ReadResult` holding the bytes `op`; `send`, `sendAll` and `close` return fixed pure success
the machine never submits. Before `drive`, one `IO.asTask` resolver waits on `readDone.result?`, then
`awaitStarted.result?`, then resolves `release` with `37`. On every exit path the program resolves all
three gates and waits for the resolver, so no task is left behind. No network, live clock, or other
external system is reached.

**When.** The contract runs the driver-only consumer, then the generated-machine executable.

**Then.** The machine completes with a structure whose `read` field is `some (.ok (some bytes))` with
`bytes == "op".toUTF8` from `Op.read`, and whose `awaited` field is `.ok 37` from `pending`. Each field
is read from its own named field, so a swapped or missing field fails rather than passing on token
presence. The driver-only consumer completes with `2`, the size of the bytes its entry read, through
`MachineEntry` and `drive` from its single import. A module that does not compile, a driver that
delivers no machine structure, a timeout, or an absent marker is a setup failure, not this outcome.

**Why.** The neutral representation is what lets a second backend drive the same generated machine
without the LeanIn runtime. If the neutral awaiting form did not deliver the stock computation's result
beside the interface's read result, or if a consumer could not build and drive a `MachineEntry` from
`LeanIn.Async.StdAsync` alone, the advertised route would not exist.

## Limits

- Both modules are interpreted through `lake env lean --run`; the fixture writes them under `.lake/` and
  removes them on exit. The invocation is bounded, and an expiry is a setup failure rather than an
  assertion.
- The only scheduling is the promise-gated resolver: `readDone` is resolved by the fake read,
  `awaitStarted` by the pending computation, and `release` by the resolver. No sleep, timer, hook,
  network, or live clock is used.
- The assertion is on the machine's returned structure. The driver-only consumer's completion is a
  separate import-boundary precondition, and the fixture does not assert on `drive`'s internals or on
  generated state names.
- The read's duration and byte count are fixed inputs; the fake ignores them.

# Visibility modifiers on `async def` — behaviour check

An `async def` declaration carrying a `private` or `public` visibility modifier after an optional doc
comment compiles with that visibility applied to the authored declaration and its generated family
(`St`, `step`, `run`, public entry, `spawn`, `spawnAwait`), rather than being rejected or misread. An
explicit `private` inside a `public section` keeps the whole family unexported; an explicit `public`
outside a `public section` exports it and its cross-module machine-call/spawn helper resolution; and an
unmodified `async def` keeps its ambient module/public-section visibility. The fixture compiles scratch
Lean `module` defining modules to oleans and observes visibility through Lean's own name resolution and
export behavior in importing consumers; no source-text grep of `LeanIn` decides visibility. For VM2, a
compiled consumer runs the machine under a fresh single-carrier executor and a fresh in-memory
`HarnessClock` and delivers its result.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/visibility-modifier-contract.sh VM1
nix develop -c bash tests/visibility-modifier-contract.sh VM2
nix develop -c bash tests/visibility-modifier-contract.sh VM3
nix develop -c bash tests/visibility-modifier-contract.sh VM4
```

Exit status: `0` every assertion of the selected scenario holds; `1` the selected scenario's own `Then`
fails (including the compiler rejecting the visibility-modified `async def` declaration at its
declaration line, an expected exported name failing to resolve, a private name resolving, or the
compiled machine failing to deliver its expected result); `2` a setup failure before the assertion —
the library or interpreter loader did not build, the preflight unmodified control failed, the defining
module failed for a reason other than the visibility-modified declaration, an olean was missing after
an exit-0 compile, a probe record was malformed/absent/duplicate, a negative probe failed for an
unrelated diagnostic, a watchdog timed out, or another fixture/environment failure.

## The fixture

The script follows the repository's compile/run idiom (`tests/effect-naming-contract.sh`): it builds
`LeanIn:static`, `netuv` and `pinned_cell`, links a scratch interpreter loader under
`.lake/visibility-modifier-contract.XXXXXX`, writes scratch Lean modules and consumers under that
scratch directory, and removes them on exit. A defining module is written as a Lean `module` file with
a `module` header, compiled with an explicit `--root` and output path to an `.olean` in the scratch
directory. A separate consumer file imports that defining module by its scratch module name and is
compiled with the scratch directory on `LEAN_PATH` and the interpreter loader loaded. Every scenario
first compiles an unmodified control module (`VisControl`) with `public section` and an unmodified
`async def controlMachine (u : Unit) : Nat := do return 13`, and a consumer that resolves
`VisControl.controlMachine` (for VM2, runs it under `HarnessClock` and parses its record as `result=13`)
through the same machinery; a preflight failure is setup exit `2`. No scenario reaches a network
service, a live clock, a language model, or any external system.

## Scenarios

### VM1 — visibility-modified declaration form compiles

**Actor.** A Lean module defining `async def` declarations with explicit visibility modifiers.

**Boundary.** The Lean compiler elaborating the temporary `module` file in
`nix develop -c bash tests/visibility-modifier-contract.sh VM1`.

**Given.** A scratch defining module `Vis1` with `module`, imports `LeanIn` and `LeanIn.Async`, `open
LeanIn`, containing inside `public section`: `/-- hidden -/ private async def visHidden (u : Unit) :
Nat := do return 5` (doc comment before visibility); and outside `public section`: `/-- exposed -/
public async def visExposed (u : Unit) : Nat := do return 41` (doc comment before visibility). The
preflight unmodified control module compiles green in the same invocation.

**When.** The fixture compiles the defining module to an olean in the scratch directory with the
project toolchain; it does not grep source text.

**Then.** The compiler exits 0 and produces a nonempty olean for the defining module: both modifier
placements, with a preceding doc comment, parse and elaborate as `private`/`public` rather than being
rejected or misread. The relation is the compiler's exit status and the presence of its olean artifact;
no weaker token check.

**Why.** The declaration form must accept an optional visibility modifier before `async def` rather
than rejecting it at the command boundary or reading the modifier as part of another declaration.

**Reachability.** `red`.

**Base observation at `335275db0d2047f8f732cf7fc52d538a5bfe8083`.** The pre-fix syntax at
`LeanIn/Async.lean:1694-1695` is `(docComment)? "async " "def "` with no visibility slot, so compiling
the same defining module rejects `private async def` at its declaration line while the preflight
unmodified control compiles green. The command boundary (`async def`) exists at base, so this is
changed behavior on an existing boundary.

**Expected failure (red).** Defining-module compilation exits nonzero with the modifier rejection at
the declaration line; fixture exits 1.

**Mock/fake shape.** Compiler-only observation; no network, clock, model, or external service.

**Focused command.** `nix develop -c bash tests/visibility-modifier-contract.sh VM1`.

**Scenario/fixture paths.** `tests/visibility-modifier-contract.md` (`### VM1`),
`tests/visibility-modifier-contract.sh`.

### VM2 — visibility-modified machine compiles and runs, delivering its result

**Actor.** An importing consumer module that calls and runs a `public async def` machine declared
outside a `public section`.

**Boundary.** The Lean compiler and the compiled consumer's run under
`nix develop -c bash tests/visibility-modifier-contract.sh VM2`.

**Given.** Scratch defining module `VisRun` (`module`, imports `LeanIn`/`LeanIn.Async`, `open LeanIn`)
containing `public async def machine (u : Unit) : Nat := do return 41` outside `public section`. A
scratch consumer imports `VisRun`, and its `main` creates a fresh single-carrier executor
(`Sched.Executor.new` with `LeanIn.Task.Item`, 256 slots) and fresh in-memory `HarnessClock`, runs the
compiled machine via `Runtime.runVirtual hc e (VisRun.machine ())`, and emits
`vis|scenario=VM2|result=<n>` from the delivered `.ok n`. The preflight unmodified control machine
also compiles and runs under `HarnessClock`, delivering its control result `13` (else setup exit 2).

**When.** The fixture compiles the defining module to an olean, compiles and runs the consumer probe
with the interpreter loader, under a watchdog that only bounds execution.

**Then.** The consumer emits exactly one `vis|scenario=VM2|result=<value>` record; the fixture takes
the `result` field, interprets it as an integer, and compares it numerically to the value `41` returned
by the compiled machine's body (equal to the delivered `.ok` payload of the visibility-modified
machine's `Task.EAsync` execution). A missing, duplicate or malformed record, or a runtime failure to
deliver the expected result, fails the scenario; token presence alone is not used.

**Why.** A visibility-modified machine must not only elaborate but execute through the public
`Runtime.runVirtual`/`HarnessClock` surface, delivering the body's value as the same `Task.EAsync`
completion as an unmodified machine.

**Reachability.** `red`.

**Base observation at `335275db0d2047f8f732cf7fc52d538a5bfe8083`.** The pre-fix macro rejects `public
async def machine` at parse in `VisRun` before the defining module can produce an olean, so no
consumer run of the visibility-modified machine is reachable; the unmodified preflight control compiles
and runs green under the same fixture in the same invocation. Existing declaration boundary; changed
behavior.

**Expected failure (red).** Defining-module compile exits nonzero at the visibility-modified
declaration line; fixture exits 1.

**Mock/fake shape.** Deterministic immediate-return machine; fresh single-carrier executor and fresh
in-memory `HarnessClock`; no network, live clock, model, or external service. The watchdog is setup
bound, not the `Then`.

**Focused command.** `nix develop -c bash tests/visibility-modifier-contract.sh VM2`.

**Scenario/fixture paths.** `tests/visibility-modifier-contract.md` (`### VM2`),
`tests/visibility-modifier-contract.sh`.

### VM3 — `private async def` inside a `public section` is not exported; unmodified `async def` visibility is preserved

**Actor.** An importing consumer module resolving names declared in a `module` file that has a
`public section`.

**Boundary.** Lean name resolution/export observed by compiling positive-control and negative consumer
modules against the defining module's olean in
`nix develop -c bash tests/visibility-modifier-contract.sh VM3`.

**Given.** Scratch defining module `VisPriv` (`module`, imports `LeanIn`/`LeanIn.Async`, `open
LeanIn`) containing, outside `public section`: `public def visControl : Nat := 1` (affirmative
control: public declaration in the same defining module) and unmodified `async def defaultPrivate (u :
Unit) : Nat := do return 7` (outside `public section`, so inferred private); and inside `public
section … end`: `private async def hidden (u : Unit) : Nat := do return 5` and unmodified `async def
defaultPublic (u : Unit) : Nat := do return 6` (inside `public section`, so inferred public). The
preflight unmodified control module/consumer compiles green in the same invocation. Two consumer
probes are compiled with the same scratch import path and loader: a positive consumer that imports
`VisPriv` and `#check`s `VisPriv.visControl` and `VisPriv.defaultPublic`; and a negative consumer that
imports `VisPriv` and `#check`s the private family `VisPriv.hidden`, `VisPriv.hidden.St`,
`VisPriv.hidden.step`, `VisPriv.hidden.run`, `VisPriv.hidden.spawn`, `VisPriv.hidden.spawnAwait`, plus
the unmodified outside-section `VisPriv.defaultPrivate`.

**When.** The fixture compiles `VisPriv` to an olean, compiles the positive consumer, and compiles the
negative consumer.

**Then.** The positive consumer compiles with exit 0 and resolves both public controls in the same
module; the negative consumer fails compilation with Lean's unknown-name diagnostic naming each of the
seven names as absent, and no other error. Thus the explicit `private` inside `public section` keeps
the declared machine and all six generated family names unexported, while an unmodified `async def`
inside `public section` remains exported and an unmodified `async def` outside `public section` remains
private (existing behavior). If `VisPriv` compiles and the negative consumer compiles or any listed
name is not rejected as unknown, the scenario's `Then` fails; if the negative probe fails for an
unrelated diagnostic, that is setup exit 2.

**Why.** An explicit `private` modifier must override the ambient `public section` export for the
authored declaration and every generated family member, while leaving unmodified `async def`
visibility behavior unchanged.

**Reachability.** `red`.

**Base observation at `335275db0d2047f8f732cf7fc52d538a5bfe8083`.** The preflight unmodified control
compiles/resolves green at base in the same invocation, while `VisPriv` fails compilation at the
`private async def hidden` declaration line because the base syntax has no visibility slot
(`LeanIn/Async.lean:1694-1695`). The visibility-modified declaration form is on the existing command
boundary; red is the modifier rejection before the consumer probes.

**Expected failure (red).** `VisPriv` compilation exits nonzero at the visibility-modified declaration
line; fixture exits 1. (On the fixed tree the same bytes must produce the positive/negative resolution
relation above.)

**Mock/fake shape.** Compiler name-resolution observation only; no network, clock, model, or external
service.

**Focused command.** `nix develop -c bash tests/visibility-modifier-contract.sh VM3`.

**Scenario/fixture paths.** `tests/visibility-modifier-contract.md` (`### VM3`),
`tests/visibility-modifier-contract.sh`.

### VM4 — `public async def` outside a `public section` is exported, with family/helper resolution

**Actor.** An importing consumer module naming and using a `public async def` machine declared outside
a `public section`.

**Boundary.** Lean compiler name resolution and macro helper/provenance resolution in the consumer
module compiled against the defining module's olean in
`nix develop -c bash tests/visibility-modifier-contract.sh VM4`.

**Given.** Scratch defining module `VisPub` (`module`, imports `LeanIn`/`LeanIn.Async`, `open LeanIn`)
with no `public section`, containing `public def visControl : Nat := 1` (affirmative control: public
declaration in the same defining module) and `public async def exposed (u : Unit) : Nat := do return
41` outside `public section`. A scratch consumer imports `LeanIn`, `LeanIn.Async`, and `VisPub`, and
contains `#check VisPub.visControl`; `#check`s of `VisPub.exposed`, `VisPub.exposed.St`,
`VisPub.exposed.step`, `VisPub.exposed.run`, `VisPub.exposed.spawn`, `VisPub.exposed.spawnAwait`; and
an `async def consumerCaller (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) : Nat := do` that
awaits `VisPub.exposed.run ()` and awaits `VisPub.exposed.spawn push ()` then `RawCell.await`,
returning on `.ok` and `throw`ing the `.error` (exercising cross-module `machineAttr`/`spawnAttr`
lookup and spawn result typing). The preflight unmodified control compiles green in the same
invocation.

**When.** The fixture compiles `VisPub` to an olean and compiles the consumer probe with the scratch
import path and loader.

**Then.** `VisPub` compiles to an olean with exit 0 and the consumer compiles with exit 0: the explicit
`public` modifier outside a `public section` exports the authored entry and all six generated family
names, and cross-module machine-call/spawn helper/provenance resolution compiles for the modified
machine, in the same run where the control public declaration resolves. If the defining module
compiles but the consumer rejects an expected exported name or fails the helper-resolution consumer
body, the scenario's `Then` fails (exit 1); a consumer failure not attributable to the expected
names/helper resolution (e.g. missing import/toolchain) is exit 2.

**Why.** An explicit `public` modifier outside a `public section` must export the entire generated
family and its provenance tags so an importing module can name and call the machine through the same
machine-call/spawn routes as an unmodified public machine.

**Reachability.** `red`.

**Base observation at `335275db0d2047f8f732cf7fc52d538a5bfe8083`.** The preflight unmodified control
compiles green at base in the same invocation, while `VisPub` fails compilation at the `public async
def exposed` declaration line because the base syntax has no visibility slot; the consumer cannot
observe the exported public machine at base.

**Expected failure (red).** `VisPub` compilation exits nonzero at the visibility-modified declaration
line; fixture exits 1.

**Mock/fake shape.** Compiler/name-resolution observation only; no network, clock, model, or external
service.

**Focused command.** `nix develop -c bash tests/visibility-modifier-contract.sh VM4`.

**Scenario/fixture paths.** `tests/visibility-modifier-contract.md` (`### VM4`),
`tests/visibility-modifier-contract.sh`.

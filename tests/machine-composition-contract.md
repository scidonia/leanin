# Machine completion-callback behaviour check

A `callback <name> : <R> := do <body>` declaration inside an `async def` follows the computed
inlining policy: an unexported single-use callback without `recurse`/`halt` within the active merge
bound is compiled into its caller's states, while a kept callback — exported (roots kept), multi-use,
unsafe-terminator (`recurse`/`halt`), over-bound, or compiled with `LeanIn.Async.computedInlining`
false — compiles to its own machine family (`<parent>.<name>.St`, `<parent>.<name>.step`,
`<parent>.<name>.run`) with the captured enclosing parameters threaded in state 0 and direct
`R → IO Unit` / `ε → IO Unit` continuations rather than a fresh `CompletionOf` cell. The MC1–MC7
scenarios use exported public-section hosts, so their callbacks remain kept; eligible unexported
single-use callbacks inline under the computed-inlining policy pinned by
`tests/machine-inlining-contract.md` (MI1–MI6). The callback shares the enclosing declaration's raise
type, and a callback body that awaits a machine of another raise family or throws a value of another
raise type is refused. The Process.reap-shaped callback (join wait, internal-task cancel/await, slot
read, teardown throw) pairs byte-identically with a hand-written reference CPS body through the public
`tracePair` executable.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/machine-composition-contract.sh MC1
nix develop -c bash tests/machine-composition-contract.sh MC2
nix develop -c bash tests/machine-composition-contract.sh MC3
nix develop -c bash tests/machine-composition-contract.sh MC4
nix develop -c bash tests/machine-composition-contract.sh MC5
nix develop -c bash tests/machine-composition-contract.sh MC6
nix develop -c bash tests/machine-composition-contract.sh MC7
```

Exit status: `0` the selected scenario's Then holds; `1` the selected scenario's own Then does not
hold; `2` a setup error before the assertion (the library or executable did not build, a bounded
invocation did not finish, the scratch directory could not be created, or a detector's own controls do
not hold).

The pairing driver is the `controls` executable's mode:

```sh
controls --machine-composition <reap-clean|reap-teardown|raise-share|callback-chain> --side <compiled|reference>
```

Each recorded arm prints `mccomposition-step|case=<case>|step=<label>|value=<value>` and increments
the arm count; the finisher prints `mccomposition-summary|case=<case>|arms=<n>`. The side is never
printed. Unknown, missing or unsupported arguments exit `2` with stderr and no stdout trace. The
driver uses purely in-process scripted effects (`McRecorder`, resolved `Task.Join` publication,
`Task.Task` with a fresh `Task.Cancel`, an `IO.Ref` slot) on a fresh single-carrier executor; no live
clock, process, socket, network, model or external filesystem is reached.

Fixture probes live under `tests/machine-composition/`: `mc-dump.lean` (generated callback
declarations), `mc-cross-raise-await.lean` and `mc-cross-throw.lean` (raise-family refusals),
`mc-same-raise.lean` (same-family affirmative control), `mc-nested.lean`, `mc-duplicate.lean`,
`mc-unknown.lean`, `mc-args.lean`, `mc-local-capture.lean`, `mc-cycle.lean` (named refusal
diagnostics), `mc-baseline.lean` (acyclic positive control) and `mc-chain.lean` (two-callback
acyclic-chain elaboration probe). Every scenario runs its detectors'
self-controls inside the same invocation: a canonical well-formed transcript/diagnostic/dump is
accepted and near misses are rejected. A detector-control failure is a setup error (exit `2`), never
the scenario's Then.

## Scenarios

### MC1 — Process.reap-shaped callback clean path pairs with the reference CPS form

**Actor.** The compiled `async def` host machine `mcReapHost` and its declared callback
`callback reap`, running over the scripted in-process `McRecorder` and task/slot fixtures; paired
against a hand-written reference CPS body by the public `tracePair` executable.

**Boundary.** One invocation of `nix develop -c bash tests/machine-composition-contract.sh MC1`,
which builds `controls` and `tracePair` as setup and runs `tracePair record` on
`controls --machine-composition reap-clean --side compiled`, then `tracePair pair` on
`controls --machine-composition reap-clean --side reference`.

**Given.** A scripted `reap-clean` fixture with `pubCell : LeanIn.Task.Join (Option
(LeanIn.Task.Task Unit))` resolved to `some task` whose settlement cell resolves to `()`, a slot
`IO.Ref (Option McHandle)` holding `none`, a fresh `McRecorder`, and a single-carrier executor. The
host declares `raises McSessionError`, invokes `await (callback reap)`, and records a host-done arm
after it.

**When.** The compiled host runs; its callback awaits the publication join cell, cancels the internal
task on the push route, awaits the task settlement, reads the slot (`none`), returns from the
callback, and the host continues.

**Then.** The recorded compiled transcript is byte-equal to

```text
mccomposition-step|case=reap-clean|step=join-wait|value=published-task
mccomposition-step|case=reap-clean|step=task-cancel|value=requested
mccomposition-step|case=reap-clean|step=task-settled|value=settled
mccomposition-step|case=reap-clean|step=slot-read|value=none
mccomposition-step|case=reap-clean|step=reap-return|value=clean
mccomposition-step|case=reap-clean|step=host-done|value=completed
mccomposition-summary|case=reap-clean|arms=6
```

the record header binds `scenario=MC1`, `base=93842f38edf1c2c6e8eb16341ee243bf9ac43600`, `exit=0`,
`bytes-err=0`, `bytes-out` equal to the transcript byte length, and the declared
`arms=mccomposition-summary|case=reap-clean|:arms` column carries `6`; `tracePair record` exits `0`
and is quiet on stdout; `tracePair pair` exits `0` with exactly one stdout line
`trace-pair|verdict=match|scenario=MC1|base=93842f38edf1c2c6e8eb16341ee243bf9ac43600` and empty
stderr. The fixture's detectors reject near misses (missing or reordered step, wrong value, wrong
arms, extra or missing host-done, wrong header/column/verdict fields).

**Why.** A compiled callback machine must run the Process.reap-shaped sequence (join wait, internal
task cancel/await, slot read, clean return) identically to the reference CPS body and carry equal arm
counts through the public pairing oracle.

**Reachability.** `new surface` — the intended boundary is absent at base
`93842f38edf1c2c6e8eb16341ee243bf9ac43600` (no `callback` syntax or generated callback family, no
`--machine-composition` dispatch). See `### MC1` under Base observations below.

### MC2 — Process.reap-shaped callback teardown failure pairs with the reference CPS form and wins over host completion

**Actor.** The compiled `async def` host machine `mcReapHost` and its callback `callback reap`,
scripted with a delivered handle and teardown-failure throw; paired against the hand-written
reference CPS body by `tracePair`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-composition-contract.sh MC2`,
which builds `controls` and `tracePair` as setup and runs `tracePair record` on
`controls --machine-composition reap-teardown --side compiled`, then `tracePair pair` on
`controls --machine-composition reap-teardown --side reference`.

**Given.** A scripted `reap-teardown` fixture with the publication join cell resolved to `some task`,
the slot holding `some (McHandle.mk "handle")`, a fresh `McRecorder`, and a single-carrier executor.
The host declares `raises McSessionError`, awaits `(callback reap)`, and records
`host-done|value=completed` only after the callback returns.

**When.** The compiled host runs; the callback awaits the join cell, cancels and awaits the internal
task, reads the slot (`some handle`), records the teardown refusal arm and throws
`McSessionError.teardownRefused`; the host's fail channel receives the throw and the driver records
the terminal fail arm; the host's done continuation does not run.

**Then.** The recorded compiled transcript is byte-equal to

```text
mccomposition-step|case=reap-teardown|step=join-wait|value=published-task
mccomposition-step|case=reap-teardown|step=task-cancel|value=requested
mccomposition-step|case=reap-teardown|step=task-settled|value=settled
mccomposition-step|case=reap-teardown|step=slot-read|value=handle
mccomposition-step|case=reap-teardown|step=teardown|value=refused
mccomposition-step|case=reap-teardown|step=host-failed|value=teardownRefused
mccomposition-summary|case=reap-teardown|arms=6
```

with no `host-done` arm; the record header binds `scenario=MC2`,
`base=93842f38edf1c2c6e8eb16341ee243bf9ac43600`, `exit=0`, `bytes-err=0`, expected `bytes-out`, and
declared `arms=mccomposition-summary|case=reap-teardown|:arms` = `6`; `record` exits `0` quiet on
stdout; `pair` exits `0` with exactly one stdout line
`trace-pair|verdict=match|scenario=MC2|base=93842f38edf1c2c6e8eb16341ee243bf9ac43600` and empty
stderr. The teardown-failure throw is matched by constructor through the typed `McSessionError` fail
channel, and the fixture's detectors reject near misses including a transcript carrying
`host-done|value=completed`.

**Why.** A callback's teardown-failure throw must take precedence over delivering the host's
completion value, travel the shared enclosing raise channel, and match the reference CPS trace
exactly.

**Reachability.** `new surface` — same absent callback syntax/family and absent
`--machine-composition` dispatch at base `93842f38edf1c2c6e8eb16341ee243bf9ac43600`. See `### MC2`
under Base observations below.

### MC3 — generated callback declarations: captured parameters in state 0, direct continuations, no CompletionOf cell

**Actor.** A client Lean module `tests/machine-composition/mc-dump.lean` declaring a typed error
family and an `async def` host with a declared callback, elaborated by `nix develop -c lake env
lean`; the shell fixture `tests/machine-composition-contract.sh MC3` is the observer.

**Boundary.** One invocation of `nix develop -c bash tests/machine-composition-contract.sh MC3`,
which elaborates the tracked dump module through `nix develop -c lake env lean
tests/machine-composition/mc-dump.lean` (no loader, setup-only `lake build LeanIn` under the
watchdog; timeout/failure exits `2`), parses its `#print` generated declarations, then elaborates a
surface-ascription companion module (written into the fixture's scratch directory) ascribing
`mcHost.inspect.run`, `mcHost.inspect.step` and `mcHost.inspect.St` at the public boundary.

**Given.** The module declares `McSessionError` (with `IntoRaise`/`OutOfRaise`), `McRecorder`, and:

```lean
async def mcHost (c : Unit) (alpha : Nat) (unused : String) (beta : Bool)
    (rec : McRecorder) (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises McSessionError := do
  callback inspect : Nat := do
    let _marked : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "inspect")))
    if beta then
      return alpha
    else
      throw McSessionError.sessionRefused
  let v : Nat := await (callback inspect)
  return v
```

with `#print` emitted for `mcHost.inspect.St`, `mcHost.inspect.step`, `mcHost.inspect.run`,
`mcHost.St`, `mcHost.step`, `mcHost.run`, and `LeanIn.Async.CompletionOf`.

**When.** The fixture elaborates the dump module, parses the declaration blocks into fields,
parameters and application structure, then elaborates the surface companion.

**Then.** Parsed structure (not token presence) satisfies:

1. `McDump.mcHost.inspect.St` has constructor `s0` whose fields are, in order, `alpha : Nat`,
   `beta : Bool`, `rec : McDump.McRecorder`, `push : LeanIn.Task.Item → BaseIO Unit`, then
   `__asyncDone : Nat → IO Unit`, `__asyncFail : McDump.McSessionError → IO Unit`,
   `__asyncAbort : LeanIn.Async.AbortDestination`. The captured enclosing parameters appear in the
   enclosing declaration's authored order; the carried connection `c` and the unused authored
   parameter `unused` do not appear as state fields.
2. `McDump.mcHost.inspect.step` has `[LeanIn.Runtime.IntoRaise McDump.McSessionError]
   [LeanIn.Runtime.OutOfRaise McDump.McSessionError] (c : Unit)
   (__asyncLocal : LeanIn.Task.Local) : McDump.mcHost.inspect.St → IO Unit`; its return branch applies
   `__asyncDone` directly to `alpha` (a `Nat` expression) and its throw branch applies `__asyncFail`
   directly to `McDump.McSessionError.sessionRefused` (direct function application, not
   `.done`/`.fail` fields).
3. `McDump.mcHost.inspect.run` carries the same two raise instances and parameters `(c : Unit)
   (__asyncLocal : LeanIn.Task.Local) (alpha : Nat) (beta : Bool) (rec : McDump.McRecorder)
   (push : LeanIn.Task.Item → BaseIO Unit) (__asyncDone : Nat → IO Unit) (__asyncFail :
   McDump.McSessionError → IO Unit) (__asyncAbort : LeanIn.Async.AbortDestination) : IO Unit`, and
   its body calls `mcHost.inspect.step c __asyncLocal
   (McDump.mcHost.inspect.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)` in that
   field order.
4. No callback declaration block (`mcHost.inspect.St`, `.step`, `.run`) contains `CompletionOf`,
   `RawCell` or `Task.EAsync`; the host declaration blocks (`mcHost.St`, `mcHost.run`) do carry
   `LeanIn.Async.CompletionOf McDump.McSessionError Nat`.
5. The host `step` state 0's callback invocation expression calls `McDump.mcHost.inspect.run`
   directly with argument order: the connection identifier `c`, the hidden local identifier
   `__asyncLocal`, captured parameter identifiers `alpha`, `beta`, `rec`, `push`, a done continuation
   function accepting `Nat`, a fail continuation
   delegating to the host's typed fail channel (`__asyncDone.fail`), and the host state's
   `__asyncAbort` identifier; the invocation expression contains no `CompletionOf` construction, no
   `RawCell.new`, no `.spawn`, no `Task.EAsync`, and does not pass `AbortDestination.unscoped`.

The fixture's detector self-controls accept a canonical synthetic dump and reject near misses
(field reorder, missing capture, inclusion of `c`/`unused`, `CompletionOf` in a callback
declaration, `.done`/`.fail` in callback step, callback run missing a direct continuation field or
passing fields out of order, host call using `CompletionOf`/`RawCell.new`/`.spawn`/`Task.EAsync`/
`AbortDestination.unscoped`, host declaration without `CompletionOf`); a detector-control failure is
exit `2`.

**Why.** The callback machine family must carry captured enclosing parameters as threaded state-0
fields in authored order, keep the connection and unused parameters out of state, and use direct
continuations with no fresh `CompletionOf` cell at the declaration or call site.

**Reachability.** `new surface` — base has no `callback` declaration syntax or
`<parent>.<name>.St/.step/.run` emission. See `### MC3` under Base observations below.

### MC4 — a callback shares the enclosing raise family and a same-family machine-call await crosses its typed raise unchanged

**Actor.** The compiled `async def` machines in `LeanIn/Test/Control.lean` driven through
`controls --machine-composition raise-share --side compiled`: a host whose callback throws the
enclosing `McSessionError` directly, a host whose callback machine-call awaits a same-family `async
def ... raises McSessionError` callee that throws `McSessionError.calleeRefused`, and a clean
affirmative-control host whose callback returns normally.

**Boundary.** One invocation of `nix develop -c bash tests/machine-composition-contract.sh MC4`,
which builds `controls` as setup and runs `.lake/build/bin/controls --machine-composition
raise-share --side compiled`, reading the single stdout trace and summary.

**Given.** `McSessionError` with distinct constructors `callbackRefused`, `calleeRefused`,
`sessionRefused`, `teardownRefused` and `IntoRaise`/`OutOfRaise` instances; `async def mcRaiseCallee
(c : Unit) : Unit raises McSessionError := do throw McSessionError.calleeRefused`; three hosts
declared `raises McSessionError`; a scripted `McRecorder`; a fresh single-carrier executor.

**When.** The driver runs each host through `LeanIn.Runtime.run`, matches the returned `Except
McSessionError Unit` by constructor (not string), records the outcome arm from the match, and the
clean host's continuation records `clean-after-callback|returned` after `await (callback ...)`.

**Then.** Stdout is byte-equal to

```text
mccomposition-step|case=raise-share|step=direct-outcome|value=error:callbackRefused
mccomposition-step|case=raise-share|step=callee-outcome|value=error:calleeRefused
mccomposition-step|case=raise-share|step=clean-after-callback|value=returned
mccomposition-step|case=raise-share|step=clean-outcome|value=ok
mccomposition-summary|case=raise-share|arms=4
```

with exit `0` and empty stderr; the error hosts' post-callback arms (`direct-after`, `callee-after`)
are absent because their callback throws routed to the host's typed fail channel, while the clean
host's arms are the affirmative control. Fixture detectors bind the record fields and reject near
misses (wrong constructor, `ok` instead of error, extra `direct-after`/`callee-after` arm, missing
clean control, wrong arms, wrong summary case).

**Why.** A callback must inherit the enclosing family's raise type for its fail channel, let a
same-family machine-call await deliver the callee's typed constructor unchanged into the enclosing
host's fail channel, and keep the success continuation off the failure path.

**Reachability.** `new surface` — base has no callback family and no `--machine-composition`
dispatch. See `### MC4` under Base observations below.

### MC5 — raise-family mismatch is refused (cross-family await and wrong-typed throw), same-family control elaborates

**Actor.** Expected-refusal Lean modules under `tests/machine-composition/` elaborated with `nix
develop -c lake env lean`; the shell fixture observes elaboration exit status and diagnostics.

**Boundary.** One invocation of `nix develop -c bash tests/machine-composition-contract.sh MC5`,
which elaborates (a) `mc-cross-raise-await.lean`, (b) `mc-cross-throw.lean`, and (c) the byte-pinned
same-family control `mc-same-raise.lean` in the same run.

**Given.** `mc-cross-raise-await.lean` declares `McSessionError` and `McConverseError` with
`IntoRaise`/`OutOfRaise`, `async def mcCrossCallee (c : Unit) : Unit raises McConverseError := do
throw McConverseError.teardownRefused`, and `async def mcCrossHost (c : Unit) : Unit raises
McSessionError := do callback reap : Unit := do await (mcCrossCallee.run ()); return (); await
(callback reap); return ()`. `mc-cross-throw.lean` declares `async def mcThrowHost (c : Unit) : Unit
raises McSessionError := do callback bad : Unit := do throw McConverseError.teardownRefused; await
(callback bad); return ()`. `mc-same-raise.lean` declares the same two shapes using only
`McSessionError`.

**When.** The fixture runs `lake env lean` on each module, capturing output and exit status; the
refusal detectors parse each diagnostic relation with self-controls accepting the canonical relation
and rejecting near misses (swapped raise types, missing callback name, missing callee, missing
boundary statement, tokens without the relation).

**Then.**

1. `mc-cross-raise-await.lean` exits nonzero with a diagnostic naming the callback `reap`, the
   enclosing declaration `mcCrossHost`, the awaited callee's machine-run name `mcCrossCallee.run`,
   both raise types (`McSessionError` as the enclosing declaration's raise type and
   `McConverseError` as the callee's), and the one-raise-type-per-family boundary (`a callback shares
   the enclosing machine family's raise type and a differing raise type is refused`).
2. `mc-cross-throw.lean` exits nonzero with a type-mismatch diagnostic relating the thrown
   `McConverseError.teardownRefused` value to the expected enclosing fail channel `McSessionError`
   through `__asyncFail`.
3. `mc-same-raise.lean` exits `0` in the same invocation (affirmative control that refusal is
   specific).

**Why.** A callback has no separate raise clause and must inherit the enclosing family's raise type;
a callback body that awaits a different raise family or throws a differently typed value must be
refused loudly with both raise types named.

**Reachability.** `new surface` — base has no `callback` declaration carrying an enclosing family
raise type and no callback diagnostics. See `### MC5` under Base observations below.

### MC6 — callback declaration and invocation diagnostics are named and refused

**Actor.** Expected-refusal Lean modules under `tests/machine-composition/` elaborated with `nix
develop -c lake env lean`; the shell fixture observes elaboration exit status and diagnostics.

**Boundary.** One invocation of `nix develop -c bash tests/machine-composition-contract.sh MC6`,
which elaborates each refusal probe and the baseline positive-control module in the same run.

**Given.** One probe per refusal: `mc-nested.lean` (nested callback declaration inside control flow),
`mc-duplicate.lean` (duplicate callback name), `mc-unknown.lean` (invocation of undeclared callback),
`mc-args.lean` (invocation with arguments), `mc-local-capture.lean` (capture of an enclosing local
binding), `mc-cycle.lean` (two callbacks invoking each other), and baseline control
`mc-baseline.lean` (a top-level acyclic callback invoked via `await (callback greet)`).

**When.** The fixture runs `lake env lean` on each refusal probe and on the baseline; each detector
requires the relational diagnostic naming the offending construct and its boundary clause, with
self-controls accepting a canonical diagnostic and rejecting near misses (wrong construct/name
operand, missing construct name, missing boundary statement, tokens without the relation).

**Then.** Each refusal module exits nonzero with the named diagnostic:

- `mc-nested.lean`: nested `callback inner` refused as a top-level-items violation of the enclosing
  `async def`;
- `mc-duplicate.lean`: duplicate callback `reap` refused with the unique-names clause;
- `mc-unknown.lean`: unknown callback `missing` refused with the no-declaration clause;
- `mc-args.lean`: invocation `callback reap extra` refused with the no-arguments / `await (callback
  <name>)`-only clause;
- `mc-local-capture.lean`: callback `useLocal` capturing enclosing local `localNote` refused with the
  authored-parameters-only clause;
- `mc-cycle.lean`: cycle among `first` and `second` refused with the no-cycle clause;

and `mc-baseline.lean` exits `0` in the same run.

**Why.** The callback surface's refusal set is part of its contract: invalid declarations and
invocations must fail loudly with named diagnostics instead of silently miscompiling.

**Reachability.** `new surface` — base has no callback syntax or callback diagnostics under any
name. See `### MC6` under Base observations below.

### MC7 — acyclic callback-to-callback invocation orders dependency, closes captures and pairs with the reference CPS form

**Actor.** The compiled `async def` host machine `mcChainHost` with two declared callbacks `first`
and `second` (`first` declared before `second`; `first` awaits `second`; `second` captures enclosing
parameters), run over the scripted in-process `McRecorder` and a fresh single-carrier executor,
paired against the hand-written reference CPS body `mcChainRef` by the public `tracePair`
executable. A tracked elaboration probe `tests/machine-composition/mc-chain.lean` carries the
two-callback host shape for the elaboration boundary.

**Boundary.** One invocation of `nix develop -c bash tests/machine-composition-contract.sh MC7`,
which builds `controls`/`tracePair` as setup, runs `tracePair record` on `controls
--machine-composition callback-chain --side compiled`, then `tracePair pair` on `controls
--machine-composition callback-chain --side reference`, and elaborates
`tests/machine-composition/mc-chain.lean` through `nix develop -c lake env lean` expecting exit 0.

**Given.** `McSessionError` with `IntoRaise`/`OutOfRaise`; host `mcChainHost (c : Unit)
(label : String) (seed : Nat) (push : LeanIn.Task.Item → BaseIO Unit) (rec : McRecorder) : Nat
raises McSessionError`; `callback first : Nat` declared before `callback second : Nat`; `first` records
`first-start|label` (capturing `label`), awaits `(callback second)` without naming `seed`, records
`first-resumed|<n>` from the awaited `second` result and returns `n + 1`; `second` records
`second-start|inner`, records `second-seed|<seed>` and returns `seed` (capturing `seed` only;
`first`'s capture set must therefore close over `second`'s captured `seed` to pass it through); the
host awaits `(callback first)`, records `host-done|<result>` and returns the result. Driver
invocation values `label = "outer"` and `seed = 7`; no authored parameter, callback, local binding,
or fixture variable is named `cell`.

**When.** The compiled host runs; `first` records its start arm, calls the dependency-ordered
`second.run` with the closed-over capture values, `second` records its arms and returns 7, `first`
resumes with 7, returns 8, host records `host-done|8`.

**Then.** Compiled stdout transcript byte-equal to exactly:

```text
mccomposition-step|case=callback-chain|step=first-start|value=outer
mccomposition-step|case=callback-chain|step=second-start|value=inner
mccomposition-step|case=callback-chain|step=second-seed|value=7
mccomposition-step|case=callback-chain|step=first-resumed|value=7
mccomposition-step|case=callback-chain|step=host-done|value=8
mccomposition-summary|case=callback-chain|arms=5
```

The record header binds `scenario=MC7`, `base=93842f38edf1c2c6e8eb16341ee243bf9ac43600`, `exit=0`,
`bytes-err=0`, `bytes-out` equal to the transcript byte length, and the declared
`arms=mccomposition-summary|case=callback-chain|:arms` column carries `5`; `tracePair record` exits
`0` quiet on stdout; `tracePair pair` exits `0` with exactly one stdout line
`trace-pair|verdict=match|scenario=MC7|base=93842f38edf1c2c6e8eb16341ee243bf9ac43600` and empty
stderr. Detectors assert parsed structured relations and both operands (not token presence only),
with self-controls accepting canonical output and rejecting near misses (swapped arm order, wrong
seed/result value, missing arm, extra arm, wrong arms count, wrong summary case, wrong
header/column/verdict fields); detector-control failure exits `2`. In the same invocation `lake env
lean tests/machine-composition/mc-chain.lean` exits `0` (positive elaboration probe for dependency
order and capture closure; timeout/nonzero is a setup error exit `2`, positive control must exit
`0`). No live clock, process, socket, network, model, or external filesystem outside the `mktemp`
scratch is reached.

**Why.** An acyclic callback invoking a later-declared callback must compile dependency-ordered,
close the caller's capture set over the callee's captures, and match the hand-written reference CPS
trace exactly.

**Reachability.** `new surface` — base has no callback declaration syntax, callback family, or
`--machine-composition` dispatch. See `### MC7` under Base observations below.

## Base observations at 93842f38edf1c2c6e8eb16341ee243bf9ac43600

All observations below were made in a fresh throwaway extraction outside the repository, leaving the
worktree untouched. Every failure observed at base is an absence observation (`new surface`), not a
red assertion; no cut was staged.

```text
base=$(mktemp -d)   # fresh throwaway extraction under the temporary directory
git -C <worktree> archive 93842f38edf1c2c6e8eb16341ee243bf9ac43600 | tar -x -C "$base"
mkdir -p "$base/tests/machine-composition"
cp <worktree>/tests/machine-composition/*.lean "$base/tests/machine-composition/"
cd "$base"
nix develop -c bash -c 'lake build LeanIn controls tracePair'   # exit 0, 146 jobs
```

A base-only scratch probe `tests/machine-composition/mc-raise-share-base.lean` (the M4 direct-throw
host shape) was written in the throwaway extraction for MC4's elaboration observation and is not
tracked. Commands below were run inside `nix develop -c bash -c '...'` with the command's own
stdout/stderr captured; the dev-shell banner and Nix dirty-tree warning are outside those captures.

### Shared detector-validity controls

Controls dispatch detector (same `controls` executable):

```text
$ .lake/build/bin/controls --vm-errors-raise-pair handler-selection --side compiled
exit 0
vmerrorpair-step|case=handler-selection|step=outer-start|value=begin
vmerrorpair-step|case=handler-selection|step=inner-body|value=before-throw
vmerrorpair-step|case=handler-selection|step=inner-catch|value=handlerSelection
vmerrorpair-step|case=handler-selection|step=after-inner|value=continued
vmerrorpair-step|case=handler-selection|step=after-outer|value=done
vmerrorpair-summary|case=handler-selection|arms=5
```

Elaboration/dump detector (byte-pinned existing base dump probe):

```text
$ lake env lean tests/vm-errors-probe-closeTail.lean
exit 0
def VmErrorsProbeCloseTail.ve6DumpCloseTail.step : [Runtime.IntoRaise VmErrorsProbeCloseTail.SessionError] →
  [Runtime.OutOfRaise VmErrorsProbeCloseTail.SessionError] →
    Runtime.Conn → VmErrorsProbeCloseTail.ve6DumpCloseTail.St → IO Unit :=
...
  | VmErrorsProbeCloseTail.ve6DumpCloseTail.St.s0 __asyncDone __asyncAbort => do
...
```

Refusal detector (byte-pinned existing base expected-refusal probe):

```text
$ lake env lean tests/vm-errors-probe-crossE.lean
exit 1
tests/vm-errors-probe-crossE.lean:28:0: error: async: machine-call await `_private.tests.«vm-errors-probe-crossE».0.VmErrorsProbeCrossE.crossCallee.run` crosses raise types: `crossCaller` raises `SessionError` while the callee raises `ConverseError` — a machine-call await shares the caller's completion and so requires one raise type per machine family; cross families through the value channel (`Task.EAsync` / `attempt`) instead
```

### Shared equivalent-exposure checks

Source search, with affirmative control `vm-errors-raise-pair` returning hits in
`LeanIn/Exe/Controls.lean:16,23` and `LeanIn/Test/Control.lean:12484,12488,12510,12513,12515,12528`:

```text
$ rg -n 'machine-composition|machineComposition' LeanIn docs lakefile.lean tests --glob '!tests/machine-composition/**'
exit 1 (no hits)
$ rg -n 'asyncCallback|callbackDecl|CallbackSig|compiledCbs|callbackOrder|callbackInvocation|syntax.*callback|"callback ' LeanIn/Async.lean
exit 1 (no hits)
```

Base occurrences of the word `callback` in `LeanIn` are comments/docstrings and generic runtime
callbacks (for example `LeanIn/Async.lean:51,577,787,1209,1268` comment on the pre-existing
callback-style `.runMachine`; `LeanIn/Async/Machine.lean:35` mentions "The callback syntax" in a
docstring; `LeanIn/Test/Control.lean` generic publication callbacks). No `callback <name> : <R> := do`
do-item or `await (callback <name>)` syntax, no callback signature/emission helper, and no callback
diagnostic exists in base source. Search for callback diagnostics in `LeanIn`:

```text
$ rg -n 'nested `callback|duplicate callback|unknown callback|captures enclosing local|callback invocation' LeanIn
exit 1 (no hits)
```

Base async-def emitted family: the base dump control prints state types `ve6DumpCloseTail.St` and
`ve6DumpOrdinary.St` only (one family per top-level declaration, no nested callback family), while
base source emits `name.St`/`name.step`/`name.run` with `__asyncDone : CompletionOf ε R`
(`LeanIn/Async.lean:18,44,47,52,515-542`).

Base `tracePair` accepted shapes:

```text
$ .lake/build/bin/tracePair shape --shape callback --side compiled
exit 2
stderr: tracePair: shape: unknown shape [callback] (expected one of [linear, result, trycatch, machinecall, spawnawait, finalizer, timer])
```

No callback shape exists.

### MC1

Absence evidence on the controls dispatch path:

```text
$ .lake/build/bin/controls --machine-composition reap-clean --side compiled
exit 0
stdout: bridge-axiom controls ("controls for the bridge axioms" ... "done"), no mccomposition line
```

The base executable does not dispatch `--machine-composition`; it falls through to the bridge-axiom
controls and produces zero `^mccomposition` lines. Detector-validity control: existing
`--vm-errors-raise-pair handler-selection --side compiled` exits 0 with the expected
`vmerrorpair` trace above. Equivalent-exposure check: no `machine-composition`/`machineComposition`
hit and no callback syntax/family in base source; base `tracePair shape` lists no callback shape;
base async-def dump has no nested callback family. Classification: `new surface`.

### MC2

Absence evidence:

```text
$ .lake/build/bin/controls --machine-composition reap-teardown --side compiled
exit 0
stdout: bridge-axiom controls ("controls for the bridge axioms" ... "done"), no mccomposition line
```

Detector-validity control: same existing `--vm-errors-raise-pair handler-selection --side compiled`
mode exits 0 with its expected `vmerrorpair` trace. Equivalent-exposure check: same base searches and
shape family inspection as MC1. Classification: `new surface`.

### MC3

Absence evidence on the elaboration path:

```text
$ lake env lean tests/machine-composition/mc-dump.lean
exit 1
tests/machine-composition/mc-dump.lean:39:0: error: async: unsupported do-item: (Term.doReassign
 (Term.letPatDecl
  (Term.app `callback [`inspect])
  []
  [(Term.typeSpec ":" `Nat)]
  ":="
  (Term.do ...)))
```

Base fails at the `callback` do-item syntax and emits no `McDump.mcHost.inspect.St/.step/.run`
family; the #print of `LeanIn.Async.CompletionOf` at the tail of the output still prints the
two-field public structure. Detector-validity control: base `lake env lean
tests/vm-errors-probe-closeTail.lean` exits 0 and prints generated `St`/`step` output. Equivalent
exposure: no callback syntax or emission helper in base `LeanIn/Async.lean`; base async-def dump
shows only top-level `<name>.St` families with CompletionOf and no nested callback family; base
`tracePair` shapes list no callback shape. Classification: `new surface`.

### MC4

Absence evidence on the dispatch path and on elaboration:

```text
$ .lake/build/bin/controls --machine-composition raise-share --side compiled
exit 0
stdout: bridge-axiom controls ("controls for the bridge axioms" ... "done"), no mccomposition line
$ lake env lean tests/machine-composition/mc-raise-share-base.lean
exit 1
tests/machine-composition/mc-raise-share-base.lean:26:0: error: async: unsupported do-item: (Term.doReassign
 (Term.letPatDecl
  (Term.app `callback [`failDirect])
  []
  [(Term.typeSpec ":" `Unit)]
  ":="
  (Term.do
   "do"
   (Term.doSeqIndent [(Term.doSeqItem (Term.doExpr (Term.app `throw [`McSessionError.callbackRefused])) [])]))))
```

Detector-validity control: existing base `controls --vm-errors-raise-pair handler-selection --side
compiled` exits 0 with its expected trace. Equivalent exposure: base source exposes typed raise
sharing only for top-level async-def machine-call awaits (base `machineCallChecks` and the existing
`tests/vm-errors-probe-crossE.lean` refusal), not callback declarations; base has no callback syntax
and no `--machine-composition` dispatch. Classification: `new surface`.

### MC5

Absence evidence:

```text
$ lake env lean tests/machine-composition/mc-cross-raise-await.lean
exit 1
tests/machine-composition/mc-cross-raise-await.lean:43:0: error: async: unsupported do-item: (Term.doReassign
 (Term.letPatDecl
  (Term.app `callback [`reap])
  ...
$ lake env lean tests/machine-composition/mc-cross-throw.lean
exit 1
tests/machine-composition/mc-cross-throw.lean:38:0: error: async: unsupported do-item: (Term.doReassign
 (Term.letPatDecl
  (Term.app `callback [`bad])
  ...
$ lake env lean tests/machine-composition/mc-same-raise.lean
exit 1
tests/machine-composition/mc-same-raise.lean:31:0: error: async: unsupported do-item: (Term.doReassign
 (Term.letPatDecl
  (Term.app `callback [`reap])
  ...
```

All three fail at the `callback` do-item syntax; no callback raise-type diagnostic or same-family
elaboration exists at base. Detector-validity control: base `lake env lean
tests/vm-errors-probe-crossE.lean` exits 1 with the existing cross-raise refusal naming
`SessionError` and `ConverseError` above. Equivalent exposure: base source has no callback syntax or
callback diagnostic; base offers the cross-family refusal only for top-level async-def machine-call
awaits, which is the control, not an equivalent callback boundary; base `tracePair` shapes list no
callback shape. Classification: `new surface`.

### MC6

Absence evidence on each probe:

```text
$ lake env lean tests/machine-composition/mc-nested.lean         # exit 1: async: unsupported do-item ... (callback [`inner]) ...
$ lake env lean tests/machine-composition/mc-duplicate.lean      # exit 1: async: unsupported do-item ... (callback [`reap]) ...
$ lake env lean tests/machine-composition/mc-unknown.lean        # exit 1: error: async: unsupported effect in await
$ lake env lean tests/machine-composition/mc-args.lean           # exit 1: async: unsupported do-item ... (callback [`reap]) ...
$ lake env lean tests/machine-composition/mc-local-capture.lean  # exit 1: async: unsupported do-item ... (callback [`useLocal]) ...
$ lake env lean tests/machine-composition/mc-cycle.lean          # exit 1: async: unsupported do-item ... (callback [`first]) ...
$ lake env lean tests/machine-composition/mc-baseline.lean       # exit 1: async: unsupported do-item ... (callback [`greet]) ...
```

No callback named diagnostic appears at base. Detector-validity control: base `lake env lean
tests/vm-errors-probe-crossE.lean` exits 1 with the existing cross-raise refusal on the same
elaboration path above. Equivalent exposure: base source has no callback declaration syntax or
callback diagnostic (search above returns no hits; affirmative `vm-errors-raise-pair` control
returns hits); base `tracePair` shapes list no callback shape; base async-def family is top-level
only. Classification: `new surface`.

### MC7

A fresh throwaway extraction under the temporary directory was taken from base
`93842f38edf1c2c6e8eb16341ee243bf9ac43600`; the tracked `tests/machine-composition/mc-chain.lean`
was copied into it, and `nix develop -c bash -c 'lake build LeanIn controls tracePair'` exited `0`
(146 jobs).

Absence evidence on the controls dispatch path:

```text
$ .lake/build/bin/controls --machine-composition callback-chain --side compiled
exit 0
stdout: bridge-axiom controls ("controls for the bridge axioms" ... "done"); no mccomposition line
        (`grep -c '^mccomposition'` = 0, exit 1)
```

Absence evidence on the elaboration path:

```text
$ lake env lean tests/machine-composition/mc-chain.lean
exit 1
tests/machine-composition/mc-chain.lean:29:0: error: async: unsupported do-item: (Term.doReassign
 (Term.letPatDecl
  (Term.app `callback [`first])
  []
  [(Term.typeSpec ":" `Nat)]
  ":="
  (Term.do
   "do"
   (Term.doSeqIndent
    [(Term.doSeqItem
      (Term.doLet
       "let"
       []
       (Term.letConfig [])
       (Term.letDecl (Term.letIdDecl (Term.letId `_start) [] [(Term.typeSpec ":" `String)] ":=" `label)))
      [])
     ...
```

Base fails at the `callback first` do-item syntax and emits no `McChain.mcChainHost.first` /
`McChain.mcChainHost.second` family.

Detector-validity controls (same base executables/detector paths):

```text
$ .lake/build/bin/controls --vm-errors-raise-pair handler-selection --side compiled
exit 0
vmerrorpair-step|case=handler-selection|step=outer-start|value=begin
vmerrorpair-step|case=handler-selection|step=inner-body|value=before-throw
vmerrorpair-step|case=handler-selection|step=inner-catch|value=handlerSelection
vmerrorpair-step|case=handler-selection|step=after-inner|value=continued
vmerrorpair-step|case=handler-selection|step=after-outer|value=done
vmerrorpair-summary|case=handler-selection|arms=5
```

```text
$ lake env lean tests/vm-errors-probe-closeTail.lean
exit 0
def VmErrorsProbeCloseTail.ve6DumpCloseTail.step : [Runtime.IntoRaise VmErrorsProbeCloseTail.SessionError] →
  [Runtime.OutOfRaise VmErrorsProbeCloseTail.SessionError] →
    Runtime.Conn → VmErrorsProbeCloseTail.ve6DumpCloseTail.St → IO Unit :=
...
```

Equivalent-exposure check on base source and surfaces:

```text
$ rg -n 'machine-composition|machineComposition' LeanIn docs lakefile.lean tests --glob '!tests/machine-composition/**'
exit 1 (no hits)
$ rg -n 'asyncCallback|callbackDecl|CallbackSig|compiledCbs|callbackOrder|callbackInvocation|syntax.*callback|"callback ' LeanIn/Async.lean
exit 1 (no hits)
$ rg -n 'nested `callback|duplicate callback|unknown callback|captures enclosing local|callback invocation|forms a cycle' LeanIn
exit 1 (no hits)
```

Affirmative search control `rg -n 'vm-errors-raise-pair|vmErrorsRaisePair' LeanIn/Exe/Controls.lean
LeanIn/Test/Control.lean` exited `0`, returning hits at `LeanIn/Exe/Controls.lean:16,23` and
`LeanIn/Test/Control.lean:12484,12488,12510,12513,12515,12518,12528`. A base-only scratch probe
`tests/machine-composition/mc-base-async-dump.lean` (`#print McBaseDump.mcBaseHost.St`, not tracked)
exited `0` and printed one top-level family whose state constructor carries
`String → Async.CompletionOf McBaseDump.McSessionError Nat → Async.AbortDestination`, with no nested
callback family; the existing `vm-errors-probe-closeTail.lean` dump shows only the top-level
`ve6DumpCloseTail` and `ve6DumpOrdinary` families. Base `tracePair`:

```text
$ .lake/build/bin/tracePair shape --shape callback --side compiled
exit 2
stderr: tracePair: shape: unknown shape [callback] (expected one of [linear, result, trycatch, machinecall, spawnawait, finalizer, timer])
```

No callback syntax, emission, dispatch, or shape exists at base. Classification: `new surface`.

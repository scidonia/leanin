# Machine computed-inlining behaviour checks

An `async def` declaration can declare local completion callbacks (`callback <name> : <R> := do ...`).
Computed inlining builds an analysis graph over those callback declarations before choosing a policy:
the counted unit is one callback declaration, the known uses are the syntactic invocation sites across the
enclosing body and every callback body, and exported callbacks are kept as roots. An unexported, single-use
callback whose body does not use `recurse`/`halt` and fits the merge bound is compiled into its caller's
state machine with its suspension states merged into the caller's `St`/`step` and no separate callback
family. Exported callbacks and multi-use callbacks keep their separate `<parent>.<name>.St`/`.step`/`.run`
family and the enclosing step calls `<parent>.<name>.run`. The graph report is emitted as deterministic
`async-inlining|kind=graph|...`, `async-inlining|kind=node|...` and `async-inlining|kind=policy|...`
lines when `LeanIn.Async.reportInlining` is true.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/machine-inlining-contract.sh MI1
nix develop -c bash tests/machine-inlining-contract.sh MI2
nix develop -c bash tests/machine-inlining-contract.sh MI3
nix develop -c bash tests/machine-inlining-contract.sh MI4
nix develop -c bash tests/machine-inlining-contract.sh MI5
nix develop -c bash tests/machine-inlining-contract.sh MI6
```

Exit status: `0` the selected scenario's Then holds; `1` the selected scenario's own Then does not hold
(or, for a recorded `new surface`, the base absence observation); `2` a setup error before the assertion
(the library or executable did not build, a probe could not be elaborated for a setup cause, the scratch
directory could not be created, a bounded invocation did not finish, or a detector's own controls do not
hold).

The structural probes elaborate scratch Lean modules written into the fixture's `mktemp` directory under
`lake env lean`. The probes declare a `private` or `public` `async def` host with local callbacks, scripted
placeholder effects (`Task.Async.ofIO` over a no-op `IO Unit` recorder), and emit the generated
declarations through a small meta traversal that prints `mi-decl|name=<name>|status=<present|absent>` and
`#print` for each declaration that exists, so an absent inlined family is reported rather than causing an
elaboration error. The fixture parses each declaration block structurally (headers, state constructors and
`step` block bodies) rather than matching token presence in concatenated text.

The runtime control driver is the `controls` executable's mode:

```sh
controls --machine-inlining <two-wrapper-clean|two-wrapper-teardown|shared-helper> --side <compiled|reference>
```

Each recorded arm prints `mcinlining-step|case=<case>|step=<label>|value=<value>` and increments the arm
count; the finisher prints `mcinlining-summary|case=<case>|arms=<n>`. The side is never printed. The
two-wrapper controls run over purely in-process scripted effects (`MiRecorder`, resolved `Task.Join`
publication cell, fresh `Task.Cancel`/`Task.Task`, `IO.Ref` slot, fresh single-carrier executor); no live
clock, process, socket, network, model or external filesystem is reached. The compiled and reference sides
are paired through the public `tracePair` executable (`tracePair record`/`pair`). The reference side for
`shared-helper` and unknown or missing arguments exit `2` with a stderr diagnostic and no stdout trace.

The capture-lifetime and measurement modes of the same driver are:

```sh
controls --machine-inlining capture
```

Each capture case prints one deterministic
`mcinlining-capture|case=<case>|arm=<arm>|steps=<n>|outcome=ok` line for the retained, small, pruned and
recursion arms over scripted in-process effects (`Array.replicate 1024 1`, `small = 4`, `IO.Ref Nat` step
counter, fresh single-carrier executor); no timing is asserted.

The measurement scenarios emit deterministic generated-size records from a scratch Lean module that
imports `LeanIn.Test.Control` and inspects the environment:

```text
mi-size|shape=<shape>|arm=<inline|kept|bound|retained|small|pruned|recurse>|decls=<n>|states=<n>|fields=<n>|typeBytes=<n>
```

`decls` is the number of environment constants whose name contains the host declaration name, `states` is
the number of state-constructor constants among them, `fields` is the total number of constructor fields of
those state constructors, and `typeBytes` is the UTF-8 byte length of their type strings (recorded, not
asserted). No timing assertion is made in any scenario; runtime cost is the separate
`controls --machine-inlining bench` measurement record.

Every scenario runs its detectors' self-controls inside the same invocation: a canonical well-formed
declaration dump, report and transcript is accepted and near misses are rejected. A detector-control failure
is a setup error (exit `2`), never the scenario's Then.

## Scenarios

### MI1 — A single-use unexported callback inlines into its caller while exported and multi-use callbacks keep their families

**Actor.** A client Lean module elaborated through `nix develop -c lake env lean`, declaring a `private`
`async def` host with one local callback invoked once, a `public` `async def` host with one local callback
invoked once, and a `private` `async def` host with one callback invoked at two call sites, all with the
same scripted in-process effect recorder and typed error family.

**Boundary.** One invocation of `nix develop -c bash tests/machine-inlining-contract.sh MI1`. The fixture
writes its probe module into its own `mktemp` scratch directory, builds `LeanIn` as setup under the
watchdog, elaborates the probe with `lake env lean`, and parses the emitted declaration dump.

**Given.** Three hosts over a public `MiErr` raise vocabulary (`IntoRaise`/`OutOfRaise`) and a public
`Recorder` whose `note` method is a no-op `IO Unit` scripted effect. The `private async def privHost`
declares `callback work : Nat` whose body awaits `awaitOp push (Task.Async.ofIO (rec.note "work-effect"))`
and returns `alpha`; the `public async def pubHost` declares `callback work` with effect `"pub-effect"`; the
`private async def twoUseHost` declares one `callback work` with effect `"two-effect"` and invokes it once
in each arm of `if alpha == 0 then ... else ...` so the host has a single state and its printed step body
shows both call sites. The probe sets no new compiler option.

**When.** The host and callback declarations are elaborated and their generated declarations are dumped.

**Then.** The declaration dump binds, per host, the parsed declaration structure:
- for `MiInlining.privHost`, the `privHost.work.St`, `.step` and `.run` declarations are absent, the host
  `St` has a constructor and the host `step` block contains the callback effect expression
  `Task.Async.ofIO (... note "work-effect")` directly through `awaitOp` and contains no call to
  `MiInlining.privHost.work.run`;
- for `MiInlining.pubHost`, the callback `St`/`.step`/`.run` family is present, the host `step` block calls
  `MiInlining.pubHost.work.run` exactly once and does not contain the callback effect expression directly,
  and the callback `step` block contains `note "pub-effect"` through `awaitOp`;
- for `MiInlining.twoUseHost`, the callback `St`/`.step`/`.run` family is present, the host `step` block
  calls `MiInlining.twoUseHost.work.run` exactly twice and does not contain the callback effect expression
  directly, and the callback `step` block contains `note "two-effect"` through `awaitOp`.

The fixture's structural detectors accept a canonical dump and reject a present callback family as absent,
an inlined host step carrying a `.run` call, a wrong effect string, a kept host step without the expected
`.run` call count, and a kept callback step missing its effect expression.

**Why.** An unexported single-use local callback must compile into the caller's state family with the
callback body directly in the caller's step and no separate family or `.run` call, while exported and
multi-use callbacks stay separate and keep their call sites.

**Reachability.** `red` at base `facf304dd455f583f7281aa921250d06cad8df0d`.

**Base observation.** Base already carries completion-callback syntax and separate generation: elaborating
this probe in an isolated extract of `facf304` exits `0` and prints the `privHost.work.St`/`.step`/`.run`
family with the host step calling `MiInlining.privHost.work.run`. The scenario's own Then fails at the
private single-use host assertion (exit `1`), naming the present callback family and `.run` call.

### MI2 — The declared analysis graph and policy prediction report for the actual Process.reap-shaped controls in LeanIn/Test/Control.lean

**Actor.** The LeanIn library's actual `LeanIn/Test/Control.lean` declarations elaborated directly with
`lake env lean` under the command-line option `LeanIn.Async.reportInlining=true`: the private
Process.reap-shaped two-wrapper host `LeanIn.Test.miTwoWrapperHost` with callbacks `reapA`/`reapB` each
invoked once, the private shared-helper host `LeanIn.Test.miSharedHelperHost` with callback `reap` invoked
twice, and the public-section exported-root control `LeanIn.Test.mcReapHost` with callback `reap` invoked
once.

**Boundary.** One invocation of `nix develop -c bash tests/machine-inlining-contract.sh MI2`. Setup builds
the LeanIn/Control dependencies (`lake build controls`) under the build watchdog; the fixture then runs the
bounded command
`nix develop -c lake env lean -D LeanIn.Async.reportInlining=true LeanIn/Test/Control.lean`, captures its
output, and parses each emitted `async-inlining|` line into its `|`-separated `key=value` fields. Other
exported `mc*` hosts in Control.lean may also emit records; the detector selects records whose `decl` is
one of `LeanIn.Test.mcReapHost`, `LeanIn.Test.miTwoWrapperHost` or `LeanIn.Test.miSharedHelperHost` and
requires exactly the expected record set and order for each.

**Given.** The actual Control.lean controls declare Process.reap-shaped callbacks capturing
`pubCell,slot,push,rec` in authored capture order; observed states are `7` on the S1 tree. The selected
declarations occur in source file order: `LeanIn.Test.mcReapHost`, then
`LeanIn.Test.miTwoWrapperHost`, then `LeanIn.Test.miSharedHelperHost`.

**When.** `LeanIn/Test/Control.lean` elaborates with `LeanIn.Async.reportInlining=true` and the selected
`async-inlining|` records are parsed.

**Then.** The selected report carries exactly eleven `async-inlining|` records in deterministic order
(within each declaration graph line first, node lines in callback declaration order, policy lines in
dependency order) with exact field orders `kind decl unit roots nodes` for graph,
`kind decl node uses exported states captures` for node, and
`kind decl node decision reason bound merge` for policy:
- `LeanIn.Test.mcReapHost`: graph `unit=callback-declaration`, `roots=LeanIn.Test.mcReapHost.reap`,
  `nodes=1`; node `LeanIn.Test.mcReapHost.reap` with `uses=1`, `exported=true`, positive decimal `states`
  and `captures=pubCell,slot,push,rec`; policy binding that node to `decision=keep`,
  `reason=exported-root`, `bound=unbounded`, and `merge` equal to the node's `states`;
- `LeanIn.Test.miTwoWrapperHost`: graph `unit=callback-declaration`, `roots=-`, `nodes=2`; nodes
  `LeanIn.Test.miTwoWrapperHost.reapA` and `.reapB` each bound to their own declaration with `uses=1`,
  `exported=false`, positive decimal `states`, and `captures=pubCell,slot,push,rec`; each policy record
  binds its own node name to `decision=inline`, `reason=single-use-local`, `bound=unbounded`, and `merge`
  equal to that node's `states`;
- `LeanIn.Test.miSharedHelperHost`: graph `unit=callback-declaration`, `roots=-`, `nodes=1`; node
  `LeanIn.Test.miSharedHelperHost.reap` with `uses=2`, `exported=false`, positive decimal `states`, and
  `captures=pubCell,slot,push,rec`; policy binding that node to `decision=keep`, `reason=multi-use`,
  `bound=unbounded`, and `merge` equal to the node's `states`.

The fixture's report detector accepts a canonical actual-control report (ignoring unrelated `mc*` records)
and rejects wrong or swapped use counts, a policy node bound to another callback, `nodes` counting the
enclosing root, a missing or wrong `roots` entry, a policy `merge` not equal to its node's `states`, a
wrong `unit`, reordered or wrong `captures`, `states=0`, missing or duplicated records, swapped declaration
order, and a simple-effect scratch report substituted for the actual controls.

**Why.** Policy and merge-bound decisions must be reported from the computed analysis graph before any
code-size or runtime measurement, with the counted unit, use counts, exported roots and each node's
decision bound to the same callback declaration and state count, for the actual Process.reap-shaped
controls whose prediction drives the measurement record.

**Reachability.** `new surface` at base `facf304dd455f583f7281aa921250d06cad8df0d`.

**Base observation.** Re-observed at `facf304` in an isolated throwaway extract: the
`LeanIn.Async.reportInlining` option and `async-inlining|…` records are absent under any name, and the
actual `LeanIn.Test.miTwoWrapperHost`/`LeanIn.Test.miSharedHelperHost` declarations are absent from base
`LeanIn/Test/Control.lean` (they are S1 additions). Absence evidence: running the MI2 elaboration command
at base fails at the unknown option `LeanIn.Async.reportInlining`, emitting zero `async-inlining|` lines;
the fixture classifies that as the scenario's absence observation (exit `1`), not a setup failure, and a
source search of base Control.lean finds no `miTwoWrapperHost` or `miSharedHelperHost`. Detector-validity
control: the existing byte-pinned elaboration probe `tests/machine-composition/mc-dump.lean` elaborated at
the same base through the same `lake env lean` invocation exits `0` and prints generated declarations.
Equivalent-exposure check: a search over base `LeanIn/`, `tests/` and `docs/` for `reportInlining`,
`async-inlining|`, `InliningGraph`, `inlining graph`, `miTwoWrapperHost` and `miSharedHelperHost` finds no
report, option or control surface, while an affirmative needle search for
`machine-composition`/`machineComposition` finds existing hits. No cut is staged; the approved contract is
pinned green on the final bytes.

### MI5 — The Process.reap-shaped two-wrapper control inlines, pairs byte-identically with the reference CPS trace, and the shared-helper control keeps its family

**Actor.** The compiled private `async def` two-wrapper host `LeanIn.Test.miTwoWrapperHost` with two
independent Process.reap-shaped callbacks (`reapA`, `reapB`, each invoked once), compiled into the public
`controls` executable and driven through `tracePair` against its hand-written reference CPS body for the
clean and teardown paths; the compiled shared-helper host `LeanIn.Test.miSharedHelperHost` with one
Process.reap-shaped callback invoked twice; and a scratch elaboration probe declaring Process.reap-shaped
callbacks of the same two shapes (each body performing join wait, cancel/await, slot read and clean return
or teardown throw over scripted placeholder effects) for the structural relation.

**Boundary.** One invocation of `nix develop -c bash tests/machine-inlining-contract.sh MI5`. Setup builds
`LeanIn`, `controls` and `tracePair`; the fixture elaborates the revised structural probe with
`lake env lean` and checks its parsed declarations first; it then drives
`.lake/build/bin/controls --machine-inlining two-wrapper-clean --side compiled` and `--side reference`
through `tracePair record`/`pair`, then the same for `two-wrapper-teardown`, runs
`controls --machine-inlining shared-helper --side compiled`, and checks the unsupported/unknown
invocations.

**Given.** The structural probe sets no new compiler option and declares
`MiInliningPair.twoWrapperProbe` with two Process.reap-shaped callbacks `reapA` and `reapB` each invoked
once sequentially, and `MiInliningPair.sharedHelperProbe` with one Process.reap-shaped callback `reap`
invoked twice with a between-effect. Each callback body performs scripted awaited join-wait, task-cancel,
task-settled and slot-read placeholder effects over the `Recorder`/`push`/`pubCell`/`slot` placeholders,
then branches on the slot read into the teardown throw (`MiErr.teardownRefused`) or the clean-return
effect. The runtime controls use a resolved `Task.Join` publication cell, fresh `Task.Cancel`/`Task.Task`,
`IO.Ref` slot, fresh single-carrier executor and `MiRecorder` over scripted in-process effects, with the
clean path holding `slot = none` and the teardown path holding a delivered handle.

**When.** The structural probe elaborates (no new option set, so it also elaborates at base); then the
compiled and reference two-wrapper sides run for clean and teardown and are paired through `tracePair`; the
compiled shared-helper side runs; and controls is invoked with unsupported arguments.

**Then.** Structural: in the two-wrapper probe dump the Process.reap-shaped `reapA` and `reapB`
`St`/`.step`/`.run` families are absent, the two-wrapper host `St` is present with more parsed state
constructors than the shared-helper host `St` (the callbacks' suspension states are merged into the host;
multi-state partial `step` bodies may print `opaque`, so the merge relation is carried by the parsed
state-constructor counts, the absent callback families and the successful elaboration), and the
shared-helper probe keeps its `reap.St`/`.step`/`.run` family (the detector-validity control for the
absence detector). Runtime pairing:
- `two-wrapper-clean` compiled stdout is byte-equal to the expected 12-arm transcript (`join-wait`,
  `task-cancel`, `task-settled`, `slot-read=none`, `reap-return=clean`, `wrapper-a-done=returned`, then the
  same five reap steps, then `host-done=completed`, summary `arms=12`); the `trace-record` artifact header
  binds `scenario=MI5`, `base=facf304dd455f583f7281aa921250d06cad8df0d`, `exit=0`, `bytes-out` equal to
  the transcript byte length and `bytes-err=0`; the declared arms column is
  `trace-column|label=arms|where=mcinlining-summary|case=two-wrapper-clean|:arms|value=12`; `tracePair
  pair` exits `0` with exactly one `trace-pair|verdict=match|scenario=MI5|base=facf304dd455f583f7281aa921250d06cad8df0d`
  line and empty stderr;
- `two-wrapper-teardown` compiled stdout is byte-equal to the expected 6-arm transcript (`join-wait`,
  `task-cancel`, `task-settled`, `slot-read=handle`, `teardown=refused`, `host-failed=teardownRefused`,
  summary `arms=6`) with no `host-done` or `wrapper-a-done` arm; its record header and arms=6 column bind
  likewise and `tracePair pair` verdicts `match`;
- `shared-helper --side compiled` exits `0` on empty stderr and stdout is byte-equal to the expected
  12-arm clean sequence with `shared-between=returned` between the two reap sequences and
  `host-done=completed` at the end;
- `shared-helper --side reference` and unknown or missing `--machine-inlining` arguments exit `2` with a
  nonempty stderr diagnostic and empty stdout.

The fixture's detectors accept canonical dumps and transcripts and reject a present two-wrapper callback
family, a missing shared-helper callback family, equal or fewer two-wrapper host `St` constructor counts,
a canonical transcript with a swapped, extra or missing step, a wrong slot value, a wrong arms count, a
teardown transcript carrying `host-done`, a missing summary, and wrong record-header, arms-column or
pair-verdict fields.

**Why.** The two-wrapper Process.reap-shaped control must compile its two independent single-use callbacks
into the host family and preserve the exact observable trace of the reference CPS form on both the clean
and teardown paths, while the shared-helper callback invoked twice stays a separate family and keeps its
paired behavior.

**Reachability.** `red` at base `facf304dd455f583f7281aa921250d06cad8df0d`.

**Base observation.** Re-observed at `facf304` in an isolated throwaway extract with the repaired
Process.reap-shaped structural probe: base callback syntax supports the Process.reap-shaped body (MC1/MC2
callbacks), so `lake env lean` exits `0` and prints separate `reapA` and `reapB` callback families with
the host step calling `.run`. The scenario's own Then structural assertion fails there first (exit `1`),
naming the present Process.reap-shaped `reapA`/`reapB` callback families (or `.run` calls), before any
controls invocation. The base `controls` executable also lacks `--machine-inlining`, but the red is the
structural assertion, not the missing dispatch.

### MI3 — Merge-bound policy, option behavior, and the generated-size sweep over the actual Control hosts

**Actor.** The compiler's `LeanIn.Async.mergeBound` option and `LeanIn.Async.reportInlining` report observed
by a scratch client Lean probe declaring private single-use local callbacks under no bound, under
`mergeBound 1` for an over-bound multi-suspension callback, and under `mergeBound 1` for a one-state
callback; plus the fixture's deterministic generated-size probe reading the actual
`LeanIn.Test.miSweep{Small,Medium,Large}{Inline,Bound}Host`,
`LeanIn.Test.miTwoWrapperHost`/`miTwoWrapperKeptHost` environment declarations.

**Boundary.** One invocation of `nix develop -c bash tests/machine-inlining-contract.sh MI3`. Setup builds
`LeanIn` and `controls` (including `LeanIn.Test.Control`); the fixture elaborates the bounded scratch probe
with `lake env lean`, parses its report lines and declaration dump, then elaborates the generated-size meta
probe importing `LeanIn.Test.Control` and parses its `mi-size|...` records.

**Given.** The scratch namespace `MiBound` declares `overBoundHost` (callback `work` with two sequential
suspensions, states=2, under `mergeBound 1` and `reportInlining true`), `underBoundHost` (callback `work`
with one suspension, states=1, under `mergeBound 1` and `reportInlining true`), and `defaultHost` (callback
`work` with two suspensions, no `mergeBound`, under `reportInlining true`). The size probe reads the actual
Control hosts: `miTwoWrapperHost` vs `miTwoWrapperKeptHost`, and each
`miSweep{Small,Medium,Large}InlineHost` vs its `miSweep{Small,Medium,Large}BoundHost`.

**When.** The scratch probe elaborates and its generated declarations are checked; the generated-size meta
probe emits `mi-size` records for the eight actual Control hosts.

**Then.**
1. Default bound: `MiBound.defaultHost` report policy binds its node to `bound=unbounded`,
   `decision=inline`, `reason=single-use-local`, `merge` equal to the node's positive `states` (>1), and its
   callback `St`/`.step`/`.run` family is absent from the generated declarations.
2. Explicit `mergeBound 1`: `MiBound.overBoundHost` keeps its callback family (`St`/`.step`/`.run` present)
   and its policy binds the node to `decision=keep`, `reason=merge-bound-exceeded`, `bound=1`, `merge`
   equal to the node's `states` (>1); `MiBound.underBoundHost` inlines (family absent) with
   `decision=inline`, `reason=single-use-local`, `bound=1`, `merge=1`.
3. Generated-size sweep: the fixture emits deterministic records
   `mi-size|shape=<shape>|arm=<arm>|decls=<n>|states=<n>|fields=<n>|typeBytes=<n>` for
   `two-wrapper` (`inline`/`kept`), `merge-small`, `merge-medium` and `merge-large` (`inline`/`bound`),
   and asserts strictly fewer declarations, strictly fewer state constructors and strictly fewer fields in
   every inline arm than its paired kept/bound arm; `typeBytes` is recorded without being asserted equal.
   Observed on S2: `two-wrapper` 18/16/116 vs 24/18/130; `merge-small` 6/4/15 vs 9/5/19; `merge-medium`
   10/8/31 vs 13/9/35; `merge-large` 18/16/63 vs 21/17/67.

Detector self-controls accept a canonical report/declaration dump and size set and reject swapped bound
values, a wrong decision, a policy merge differing from node states, a family present for an inlined arm, a
family absent for a kept arm, a substituted scratch report, non-strict declaration/state/field counts,
swapped arms, a nonnumeric `typeBytes` field and a missing size record. No timing is asserted.

**Why.** A positive merge bound is an explicit opt-in policy: it must keep an over-bound callback with the
named reason while leaving the default unbounded, and the deterministic generated-size counts must show
that inlining reduces declarations, states and fields across the sweep without asserting runtime cost here.

**Reachability.** `new surface` at base `facf304dd455f583f7281aa921250d06cad8df0d`.

**Base observation.** At base `facf304` in an isolated throwaway extract, elaborating the scratch probe
fails at the unknown option `LeanIn.Async.mergeBound` with zero `async-inlining|` lines, and base
`LeanIn/Test/Control.lean` has no `miSweep*`, `miTwoWrapperKeptHost` or `mi-size` surface (the report and
bound options are S1/S2 additions). The fixture classifies that as the scenario's absence observation
(exit `1`), not an assertion red and not a setup failure. Detector-validity control: the existing
byte-pinned `tests/machine-composition/mc-dump.lean` elaborated at base through the same `lake env lean`
detector exits `0` and prints generated declarations. Equivalent-exposure check: a search over base
`LeanIn/`, `tests/` and `docs/` for `mergeBound`, `merge-bound-exceeded`, `miSweep`, `mi-size` and
`pruneDeadCaptures` finds no surface, while an affirmative needle search for
`machine-composition`/`machineComposition` finds existing hits. No cut is staged; the approved contract is
pinned green on the final bytes.

### MI4 — Capture-lifetime comparison: retained default, opt-in pruning, and the recursion control

**Actor.** The compiled public capture controls in `LeanIn.Test.Control` (`miCaptureHost` large-capture
default, `miCaptureSmallHost` scalar-capture arm, `miCapturePrunedHost` with `pruneDeadCaptures true`,
`miCaptureRecurseHost` recursion control), their generated state types observed by a scratch elaboration
probe importing `LeanIn.Test.Control`, the fixture's deterministic size probe for these hosts, and the
public `controls --machine-inlining capture` mode.

**Boundary.** One invocation of `nix develop -c bash tests/machine-inlining-contract.sh MI4`. Setup builds
`LeanIn` and `controls`; the fixture elaborates the scratch dump module importing `LeanIn.Test.Control`,
parses the generated `St` constructor field types, elaborates the capture size meta probe, and runs
`.lake/build/bin/controls --machine-inlining capture`, parsing its four capture records.

**Given.** The scratch dump module sets `LeanIn.Async.pruneDeadCaptures true` only around a dummy
declaration (to observe the option surface without changing imported declarations) and `#print`s
`LeanIn.Test.miCaptureHost.work.St`, `.miCaptureSmallHost.work.St`, `.miCapturePrunedHost.work.St` and
`.miCaptureRecurseHost.poll.St`. The four capture hosts each run over scripted in-process effects
(`Array.replicate 1024 1`, `small = 4`, a `steps : IO.Ref Nat` counter, fresh single-carrier executor).

**When.** The dump probe elaborates and its constructor field types are parsed; the size probe emits
`mi-size|shape=capture|arm=<retained|small|pruned|recurse>|...` records; `controls --machine-inlining
capture` runs all four hosts once each.

**Then.**
1. Default retention: `miCaptureHost.work.St` state `s0` and post-first-suspension state `s1` each carry the
   `Array Nat` field (field list `Array Nat`, push, `IO.Ref Nat`, done, fail, abort destination).
   `miCaptureSmallHost.work.St` has the same state shape with scalar `Nat` as its first field instead of
   `Array Nat`.
2. Opt-in pruning: `miCapturePrunedHost.work.St` state `s0` carries `Array Nat`, while its post-first-
   suspension state `s1` drops `Array Nat`, parsed as the five remaining fields (push, `IO.Ref Nat`, done,
   fail, abort destination).
3. Recursion control: `miCaptureRecurseHost.poll.St` state `s0` carries `Array Nat`, and its post-first-
   suspension state `s1` retains `Array Nat` and the trailing `Nat` `before` field (seven fields).
4. Capture records: `controls --machine-inlining capture` exits `0` with empty stderr and exactly the
   records `capture-retained/retained steps=1025`, `capture-small/small steps=5`,
   `capture-pruned/pruned steps=1025`, `capture-recurse/recurse steps=1025`, each `outcome=ok`. No timing
   is asserted.
5. Size records: the four `mi-size` records bind declaration/state/field counts; retained and pruned have
   the same declaration and state counts with retained having exactly one more field than pruned, small has
   the retained shape counts, and the recursion control has one more field than retained (the extra state
   field needed by `recurse`). `typeBytes` is recorded without assertion.

Detector self-controls accept a canonical state dump, size record set and capture record set and reject
missing `Array Nat` in default state 0 or 1, `Array Nat` retained in pruned state 1, a recursion state
dropping `Array Nat`, equal or greater pruned field counts, swapped arms, wrong step counts, a bad outcome,
a missing or duplicated capture record and a missing size record. No timing is asserted.

**Why.** The default must document threaded-parameter retention while opt-in pruning demonstrates the
dead-capture state drop, and the recursion control must keep the capture that `recurse` genuinely needs;
the observable step counts record the runtime completion of both arms without making timing a contract.

**Reachability.** `new surface` at base `facf304dd455f583f7281aa921250d06cad8df0d`.

**Base observation.** At base `facf304` in an isolated throwaway extract, elaborating the dump probe fails at
the unknown option `LeanIn.Async.pruneDeadCaptures` before any state-dump records, and base
`LeanIn/Test/Control.lean` has no `miCaptureHost`/`miCaptureSmallHost`/`miCapturePrunedHost`/
`miCaptureRecurseHost` declarations; `controls --machine-inlining capture` is absent. The fixture classifies
that as the scenario's absence observation (exit `1`), not an assertion red and not a setup failure.
Detector-validity control: the byte-pinned existing elaboration probe `tests/machine-composition/mc-dump.lean`
at base through `lake env lean` exits `0` and prints generated state declarations. Equivalent-exposure
check: a search over base `LeanIn/`, `tests/` and `docs/` for `pruneDeadCaptures`, `miCaptureHost`,
`miCapturePrunedHost`, `miCaptureRecurseHost` and `mcinlining-capture` finds no surface, while an affirmative
needle search for `machine-composition`/`machineComposition` finds existing hits. No cut is staged; the
approved contract is pinned green on the final bytes.

### MI6 — Documentation surfaces and measurement record reflect the implemented policy and decisions

**Actor.** A reader/verifier of the six tracked documentation surfaces: `docs/PERFORMANCE.md`,
`docs/design/12-machine-spec.md`, `docs/design/07-compiled-machines.md`, `docs/interface.md`,
`docs/async-guide.md` and `AGENTS.md`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-inlining-contract.sh MI6`. The fixture
performs a deterministic pure text/record scan over those six tracked files; it runs no executable, build,
socket, network or clock and uses only its `mktemp` scratch directory for canonical and near-miss synthetic
documents.

**Given.** The six tracked documentation surfaces. The five docs surfaces are scanned for the implemented
inlining policy (inline eligibility and kept exported/multi-use/unsafe/over-bound families), the compiler
options (`reportInlining`, `computedInlining`, `mergeBound`, `pruneDeadCaptures`) documented across the
surfaces as diagnostic/policy options not effect verbs or attributes, the merge-bound default-0 and
capture-lifetime default-false documented threaded-parameter decisions with opt-in pruning, and references to
`docs/PERFORMANCE.md` §11 and `tests/machine-inlining-contract.md`. `AGENTS.md` is scanned for the
machine-inlining contract, the scenario command form, `mi-size` and the `controls --machine-inlining bench`
and `controls --machine-inlining capture` modes.

**When.** The fixture runs its stale-phrase scan (with a synthetic stale snippet as affirmative control and a
synthetic legitimate-remaining-limits snippet that must not be flagged), parses the `docs/PERFORMANCE.md`
§11 heading/subsection order, and checks the §11 record relations.

**Then.**
1. Every docs surface states the implemented policy, the relevant option names and diagnostic/policy
   classification, the merge-bound default (`0`, no bound applied) and capture default (`false`, documented
   threaded-parameter cost, opt-in pruning), and references `docs/PERFORMANCE.md` §11 and the
   machine-inlining contract; all four option names appear across the surfaces, and the
   not-effect-verbs-or-attributes classification appears across the surfaces. `AGENTS.md` names the
   contract, its scenario command form, `mi-size`, and the bench/capture modes.
2. The stale-phrase detector finds a hit in a canonical stale snippet (`M3C implements callback-body
   compilation only`, `Computed inlining and dead-capture elimination ... are not implemented`, planned
   transform/capture-lifetime wording, the pre-docs `does not implement computed inlining or dead-capture
   elimination` / `No computed inlining or dead-capture elimination runs` claims) and finds zero hits across
   the six real surfaces, while not flagging legitimate remaining limits (compiled bracket/finalizer
   integration, cleanup-failure policy, state layout not promised, `Process.withSpawn` CPS `reap`).
3. `docs/PERFORMANCE.md` has the `## 11. Computed inlining: graph, merge bound and capture lifetime (M3)`
   heading and subsections 11.1–11.5 in order, with prediction 11.1 before code-size 11.2 and paired-runtime
   11.3; the preamble binds measured commit full OID
   `d329801f0fff2005e4a0a130dd9618b4fb915053`, timestamp `2026-12-16T22:56:42Z`, host load `2.01`, the
   option list and the not-effect-verbs-or-attributes statement; §11.1 binds the graph definition, the actual
   `LeanIn.Test.miTwoWrapperHost`/`miSharedHelperHost`/`mcReapHost` records, captures
   `pubCell,slot,push,rec` and the prediction; §11.2 binds the MI3 command, measured commit, the eight
   `mi-size` table rows (two-wrapper 18/16/116 vs 24/18/130; merge-small 6/4/15 vs 9/5/19; merge-medium
   10/8/31 vs 13/9/35; merge-large 18/16/63 vs 21/17/67), the strict-reduction statement and the recorded
   typeBytes note; §11.3 binds the `controls --machine-inlining bench --iterations 50 --pairs 7` command,
   measured commit/date/load, the five shape rows, the inside-band finding and the withdrawn `5d98e06`
   preliminary rows with their uncommitted/sign-flipped/superseded reason; §11.4 binds the merge-bound
   default-0 decision, evidence and `merge-bound-exceeded` opt-in; §11.5 binds the MI4 and
   `controls --machine-inlining capture` commands, measured commit, the four state-type relations (default
   retained `s0`/`s1` `Array Nat`, scalar small shape, pruned `s1` dropping `Array Nat` with `s0` retaining
   it, recursion `s1` retaining `Array Nat` and `Nat before`), the four capture size rows, capture steps
   1025/5/1025/1025 with `ok`, and the default-false documented-cost decision.
4. Detector self-controls accept a canonical six-surface synthetic set and reject swapped
   prediction/measurement section order, a missing measured commit, a missing size command, a missing
   merge-bound decision default, a missing withdrawn-row reason, a stale phrase reintroduced, a missing
   surface reference and a §11 record missing the capture relations.

**Why.** The documentation surfaces and measurement record are the durable statement of the implemented
inlining policy, its options and its measured decisions; the check pins that they agree with the behaviour
contracts and keep the superseded not-implemented claims out while preserving legitimate remaining limits.

**Reachability.** `red` at pre-docs revision `d329801f0fff2005e4a0a130dd9618b4fb915053`.

**Base observation.** At pre-docs revision `d329801f0fff2005e4a0a130dd9618b4fb915053` in an isolated
throwaway extract, the documentation still carries stale inlining/dead-capture claims (e.g.
`M3C implements callback-body compilation only`, `It is not implemented in M3C`, `computed inlining,
dead-capture elimination, compiled bracket/finalizer integration and cleanup policy are not implemented`,
`does not implement computed inlining or dead-capture elimination`, `No computed inlining or dead-capture
elimination runs`) and `docs/PERFORMANCE.md` has no `## 11. Computed inlining: graph, merge bound and
capture lifetime (M3)` heading. The fixture's own Then fails at exit `1` naming the stale hits and the missing
§11 record; no cut is staged.

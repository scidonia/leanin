# Refusal-message contracts for pinned connect, spawn and placement

The public refusal voices on the pinned connect/spawn/placeOn family state three things: the attempted
operation or action, the missing capability or shape, and the supported alternative. The fixture is
`tests/refusal-message-contract.sh`; it drives the public `controls` executable and, for `RM1` and `RM5`, a
Lean observation probe carried by the fixture and compiled against the tree's built library with only public
APIs. Every observation is a named-field record on stdout, parsed field by field with a strict field-order
parser that rejects an absent, repeated, reordered, empty, extra or malformed field and any `|` or newline
leakage.

Same-process loopback only: no external service, model or live clock is reached. The watchdog bounds a hang
and is reported as a setup condition, never as the scenario's result.

Exit statuses:

- `0` — the scenario's `Then` holds.
- `1` — the scenario's own `Then` failed (a named record field or relation did not hold).
- `2` — setup only (build, compile, link, run, watchdog, record shape, or a detector-validity control failed).

Build the public executable once, then run one scenario from the repository root:

```sh
nix develop -c lake build controls
nix develop -c bash tests/refusal-message-contract.sh RM1
nix develop -c bash tests/refusal-message-contract.sh RM2
nix develop -c bash tests/refusal-message-contract.sh RM5
```

## Records

`RM1` and `RM5` print one case record:

```
record:refusal|case=<RM1|RM5>|field=value|...
```

The fixture's embedded probe and `controls --refusal-message <RM1|RM5>` print the same named fields in the
same order. After the probe record satisfies its `Then`, the fixture also runs the public `controls` mode and
requires its parsed record to equal the probe record byte for byte.

`RM2` drives `controls --refusal-message table` (`--refusal-message RM2` is the alias) and parses thirty-eight
rows in fixed field order:

```
record:refusal|row=<MTxx>|instance=<label>|new=<stable-voice>|old=<recorded-old-voice>|controlSite=<path>:<line>|unchanged=<yes|no>
```

`controlSite` is emitted by the executable as informational source location. The fixture parses it as a
nonempty field but binds neither its path, its line number, nor a range, so source edits that move a
definition do not change the contract.

## RM1 — missing-ownerStop pinned connect refusal

**Actor.** The caller of the public pinned connect operations under a public runtime-shaped `Task.Ctx.at`
context that names the executor and firing lane but carries `ownerStop = none`: the fixture's compiled
observation probe calls `Runtime.Io.connectPinnedChecked`, `Runtime.Io.connectPipePinnedChecked` and
`LeanIn.Net.Tcp.PinnedClient.connect`; `controls --refusal-message RM1` is the same-run executable
observation.

**Boundary.** `nix develop -c bash tests/refusal-message-contract.sh RM1`, driving the compiled observation
probe and the public `controls` executable. Mock shape: none; same-process loopback only, a fresh one-worker
executor, no live clock, no external service or model.

**Given.** A fresh one-worker executor and a public `Task.Ctx.at` context with `ownerStop = none`. A same-run
owner-capable control runs under `Runtime.withCarrierLoop` and `Runtime.runOn` against a bound same-process
loopback listener.

**When.** The fixture compiles and links the embedded public-API probe against the tree's built library, runs
it for `RM1`, reads its single case record, and after the probe `Then` holds runs
`.lake/build/bin/controls --refusal-message RM1` and compares the two records.

**Then.** The probe record bounds every field:

- `connectKind=local`, and `connectMessage` equals exactly
  `Io.connect: pinned connect requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop`,
  not the old voice `Io.connect: a pinned connect requires an owning carrier`;
- `pipeKind=local`, and `pipeMessage` equals exactly
  `Io.connectPipePinned: pinned connect requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop`,
  not the old voice `Io.connectPipePinned: a pinned connect requires an owning carrier`;
- `clientKind=io`, and `clientMessage` on the `LeanIn.Net.Error.io` channel equals exactly
  `PinnedClient.connect: the calling step carried no owner-stop capability (Ctx.ownerStop); connect requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop`,
  not the old voice `PinnedClient.connect: the owning step carried no owner-stop capability`;
- `affirmativeOutcome=connected` and `clientAffirmativeOutcome=connected`: the owner-capable carrier steps
  connect and close rather than receiving a capability refusal;
- each message field contains the three per-field clauses — attempted operation, missing capability, and
  supported alternative — asserted against that field's own bound value, in addition to exact equality with
  the expected literal.

The `controls --refusal-message RM1` record equals the probe record.

**Why.** A pinned connect requires the calling step's settlement capability; both the `Io.connectPinnedChecked`
and `connectPipePinnedChecked` preflight refusals and the local `PinnedClient.connect` refusal report the
missing capability and the carrier-lane alternative on the channels consumers branch on.

**Base observation.** At revision `2468aa0c752fa98a5d2bdcdebc567225ecf59791` the refusal boundaries exist and
emit the old voices. Running the same fixture bytes against an archive copy of that revision exits `1` at the
scenario's own `Then`: `connectMessage` is observed as
`Io.connect: a pinned connect requires an owning carrier` instead of the expected new voice.

## RM2 — stable-voice message table with same-run old-voice contrast

**Actor.** The `controls --refusal-message table` executable mode and the fixture shell, over a compiled
table of the public refusal voices for `MT01`–`MT26`.

**Boundary.** `nix develop -c bash tests/refusal-message-contract.sh RM2`, driving
`.lake/build/bin/controls --refusal-message table`. Mock shape: none; pure text and constant enumeration plus
parser and detector self-controls. `docs/interface.md` is not read or asserted by this scenario.

**Given.** The fixture's embedded expected table of thirty-eight concrete rows over `MT01`–`MT26`: two rows
for each `{P}`/`{Q}` template instantiation, `MT07a`/`MT07b` and their single instances, and the single
`exact`/operandized rows, each with its expected stable voice, recorded old voice, three clause markers and
`unchanged=no`.

**When.** The fixture runs `controls --refusal-message table` and reads every record line through the strict
parser.

**Then.**

- exactly thirty-eight rows are present with the expected `(row, instance)` multiset — no duplicate, missing
  or extra row;
- for every row, observed `new` equals that row's expected stable voice, observed `old` equals that row's
  expected old voice, observed `unchanged` equals `no`, and `new != old`;
- each row's observed `new` contains its three recorded clause markers, checked against that row's own `new`
  field — attempted operation/action, missing capability or shape, and supported alternative — never against
  concatenated output;
- `controlSite` is parsed as nonempty and not bound to a path, line or range.

Same-run detector-validity controls use the same voice, clause and row-set detectors: a synthetic old voice
in the new position is rejected, a matching synthetic new voice is accepted, a row with `new == old` is
rejected for `unchanged=no`, a row marked `unchanged=yes` accepts `new == old`, a missing clause is rejected,
a duplicate row set is rejected, a missing row set is rejected, and the parser self-test reads all
thirty-eight rows of the full table.

**Why.** A table of stable refusal voices with the old voice carried beside it pins the wording change and
rejects a token-preserving near miss or a silent reversion to the old voice, without making source line
numbers part of the contract.

**Base observation.** At revision `2468aa0c752fa98a5d2bdcdebc567225ecf59791` the intended external boundary is
absent under any name: `LeanIn/Exe/Controls.lean` has no `--refusal-message` dispatch, `LeanIn/Test/Control.lean`
has no refusal table or observation helpers, and the new public message constants/builders do not resolve
(a compile `#check` of a new constant fails, while the same compile detector resolves the existing
`Io.affinityNoCarrierMessage`). The search detector finds no existing contract pinning this thirty-eight-row
table; its same-run heading control finds the existing `## EN1` and `## DC1` contract headings.
The fixture holds green against the implemented table at the tested revision.

## RM5 — pinned spawn, strict placeOn and connectPinned owner-check refusals

**Actor.** The fixture's compiled public-API observation probe exercises `Process.spawnPinned` under public
`Task.Ctx.at` contexts and `Runtime.runWith`, calls public `Runtime.connectPinned` and
`Runtime.connectPipePinned` under public contexts, and drives a public `Runtime.serveGroupCarriers` route whose
pinned handler performs an accepted strict `Pinned.placeOn` before `Sched.Executor.stop` and a refused strict
`Pinned.placeOn` after it. `controls --refusal-message RM5` is the same-run executable observation.

**Boundary.** `nix develop -c bash tests/refusal-message-contract.sh RM5`, driving the compiled observation
probe and the public `controls` executable. Mock shape: none; same-process loopback only, fresh executors,
in-process body counters and public event gates. `Process.spawnPinned` stops at its preflight refusals and
spawns no native child. No external service, model or live clock is reached.

**Given.** Two-worker and one-worker fresh executors, public `Task.Ctx.at` contexts carrying no `ownerStop`, a
mismatched-lane capability, no firing identity, and an unregistered thread; two one-worker executors for the
same-worker-index different-executor case; a two-worker metered executor serving a public group route with
`count? = some 1`, and a same-process loopback client.

**When.** The fixture compiles and links the embedded public-API probe against the tree's built library, runs
it for `RM5`, reads its single case record, and after the probe `Then` holds runs
`.lake/build/bin/controls --refusal-message RM5` and compares the two records.

**Then.** The probe record bounds every field:

- `spawnNoOwnerKind=refused` with `spawnNoOwnerMessage` exactly the stable `Process.spawnPinned` missing
  `Ctx.ownerWake?`/`Ctx.ownerStop` voice; `spawnLaneMismatchKind=refused` with the lane-mismatch voice;
  `spawnNoIdentityKind=refused` with the no-identity voice; `spawnNoLoopKind=refused` with the no-carrier-loop
  voice — each distinct from its recorded old voice;
- `connectNoIdentityKind=local`, `connectWrongExecutorKind=local`, `connectNotRegisteredKind=local`, with
  `connectNoIdentityMessage`, `connectWrongExecutorMessage` and `connectNotRegisteredMessage` equal to the
  stable `Runtime.connectPinned` owner-check voices, and the pipe counterparts
  `connectPipeNoIdentityMessage`, `connectPipeWrongExecutorMessage`, `connectPipeNotRegisteredMessage` equal to
  the stable `Runtime.connectPipePinned` voices — each distinct from its recorded old voice;
- `connectIdentityMismatch=not-stageable-via-public-context` is the declared limit field of the public
  observation; `MT12` and `MT19`–`MT21` are bound by the table scenario only and no fabricated observation is
  claimed for them;
- `placeOnWorker=1`, `placeOnAcceptedValue=7`, `placeOnAcceptedRuns=1` for the accepted strict placement made
  before the stop, which is the same-run affirmative control;
- `placeOnRefusalBodyRuns=0`, `placeOnChannel=thrown`, `placeOnKind=userError`, `placeOnMessage` equal to
  `Pinned.placeOn: worker 1's pinned lane refused the placement because its executor stopped accepting pinned work; the placement was not enqueued; use PlacementPolicy.rerouteShared to deliver the body through the calling step's shared route, or place work while the executor admits pinned work`,
  not the old voice `Pinned.placeOn: worker 1's pinned lane refused the placement because its executor stopped accepting pinned work`;
- `placeOnResumedOnOwner=yes`: the refused strict placement resumes the handler on its owner lane;
- each message field contains the three per-field clauses — attempted operation, missing capability or shape,
  and supported alternative — asserted against that field's own bound value, in addition to exact equality with
  the expected literal.

No native spawn affirmative control is claimed. The `controls --refusal-message RM5` record equals the probe
record.

**Why.** Pinned spawn, pinned connect owner verification and strict pinned placement each refuse locally with a
typed voice that names the attempted action, the missing capability or lane/admission shape, and the supported
alternative, while the accepted placement before the stop confirms the same route works when admission is
open.

**Base observation.** At revision `2468aa0c752fa98a5d2bdcdebc567225ecf59791` the refusal boundaries exist
(`Io.processSpawnPinned` preflight, `Pinned.placeOn`, `Runtime.connectPinned`/`connectPipePinned` owner checks)
and emit the old voices. Running the same fixture bytes against an archive copy of that revision exits `1` at
the scenario's own `Then`: `spawnNoOwnerMessage` is observed as
`Process.spawnPinned: a pinned spawn requires an owning carrier` instead of the expected new voice.

# Refusal-message contracts for pinned operations, adoption and entry forms

The public refusal voices on the pinned connect/spawn/placeOn family, self-stdio adoption and entry forms
state three things: the attempted operation or action, the missing capability or shape, and the supported
alternative. The fixture is `tests/refusal-message-contract.sh`; it drives the public `controls` executable
and, for `RM1`, `RM3`, `RM4`, `RM5` and `RM6`, a Lean observation probe carried by the fixture and compiled against
the tree's built library with only public APIs. Every observation is a named-field record on stdout, parsed
field by field with a strict field-order parser that rejects an absent, repeated, reordered, empty, extra or
malformed field and any `|` or newline leakage.

No external service, model or live clock is reached. The watchdog bounds a hang and is reported as a setup
condition, never as the scenario's result.

Exit statuses:

- `0` — the scenario's `Then` holds.
- `1` — the scenario's own `Then` failed (a named record field or relation did not hold).
- `2` — setup only (build, compile, link, run, watchdog, record shape, or a detector-validity control failed).

Build the public executable once, then run one scenario from the repository root:

```sh
nix develop -c lake build controls
nix develop -c bash tests/refusal-message-contract.sh RM1
nix develop -c bash tests/refusal-message-contract.sh RM2
nix develop -c bash tests/refusal-message-contract.sh RM3
nix develop -c bash tests/refusal-message-contract.sh RM4
nix develop -c bash tests/refusal-message-contract.sh RM5
nix develop -c bash tests/refusal-message-contract.sh RM6
```

## Records

`RM1` and `RM5` print one case record:

```
record:refusal|case=<RM1|RM5>|field=value|...
```

The fixture's embedded probe and `controls --refusal-message <RM1|RM5>` print the same named fields in the
same order. After the probe record satisfies its `Then`, the fixture also runs the public `controls` mode and
requires its parsed record to equal the probe record byte for byte.

`RM3` prints one `record:refusal|case=RM3|...` line in fixed field order:

```
record:refusal|case=RM3|stdoutKind=...|stdoutMessage=...|stdoutIsAffinityNoCarrier=...|stdinKind=...|stdinMessage=...|stdinIsAffinityNoCarrier=...|stderrKind=...|stderrMessage=...|stderrIsAffinityNoCarrier=...|affinityKind=...|affinityMessage=...|affinityIsAffinityNoCarrier=...|affinityConstant=...|adoptionOutcome=...|adoptionMessage=...|adoptionIsAffinityNoCarrier=...|loopContext=...|adoptionFirstContext=...|adoptionSecondContext=...|adoptionSameContext=...|adoptionContextMatchesLoop=...|adoptionCloseOutcome=...|newAdoptionVoice=...|oldAdoptionVoice=...|oldEqualsAffinity=...|newDiffersFromOld=...
```

The probe runs in its own process and emits that line on stdout; `controls --refusal-message RM3` emits the
optional controls header before the same fields. After the probe record satisfies its `Then`, the fixture
runs the public `controls` mode, checks the same `Then`, and requires the two records to agree on every
process-stable field; the native-handle fields `loopContext`, `adoptionFirstContext` and
`adoptionSecondContext` are process-scoped and each record independently satisfies the decimal and
`adoptionFirstContext == adoptionSecondContext == loopContext` relation.

`RM4` runs four separate probe processes, one per leg `plain`, `carrier`, `nested` and `drive`, plus
`controls --refusal-message RM4 <leg>` per leg on the same tree. Each process prints one
`record:refusal|case=RM4|leg=<leg>|...` line in fixed field order, and each process's stdout is captured to
its own file. The fixture removes that single record line (and the optional controls header for a `controls`
invocation) from the captured bytes and keeps every other stdout byte exact.

`RM2` drives `controls --refusal-message table` (`--refusal-message RM2` is the alias) and parses eighty-two
rows in fixed field order:

```
record:refusal|row=<MTxx>|instance=<label>|new=<stable-voice>|old=<recorded-old-voice>|controlSite=<path>:<line>|unchanged=<yes|no>
```

`controlSite` is emitted by the executable as informational source location. The fixture parses it as a
nonempty field but binds neither its path, its line number, nor a range, so source edits that move a
definition do not change the contract.

`RM6` prints one `record:refusal|case=RM6|...` line in fixed field order:

```
record:refusal|case=RM6|spawnBefore=...|spawnAfter=...|spawnNoAdmitKind=...|spawnNoAdmitMessage=...|attachNoStopKind=...|attachNoStopMessage=...|attachNoIdentityKind=...|attachNoIdentityMessage=...|attachNotOwnerKind=...|attachNotOwnerMessage=...|homeCapacityKind=...|homeCapacityMessage=...|serveSharedNoLoopKind=...|serveSharedNoLoopMessage=...|groupZeroKind=...|groupZeroMessage=...|groupExcessKind=...|groupExcessMessage=...|groupExcessWorkers=...
```

The probe runs in its own process and emits that line on stdout; `controls --refusal-message RM6` emits the
optional controls header before the same fields. After the probe record satisfies its `Then`, the fixture runs
the public `controls` mode, checks the same `Then`, and requires the two records to agree field for field.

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
table of the public refusal voices for `MT01`–`MT48`.

**Boundary.** `nix develop -c bash tests/refusal-message-contract.sh RM2`, driving
`.lake/build/bin/controls --refusal-message table`. Mock shape: none; pure text and constant enumeration plus
parser and detector self-controls. `docs/interface.md` is not read or asserted by this scenario.

**Given.** The fixture's embedded expected table of eighty-two concrete rows over `MT01`–`MT48`: the first
thirty-eight rows over `MT01`–`MT26` (two rows for each `{P}`/`{Q}` template instantiation,
`MT07a`/`MT07b` and their single instances, and the single `exact`/operandized rows) plus forty-four rows over
`MT27`–`MT48` in the table's fixed order, each with its expected stable voice, recorded old voice, three
clause markers and unchanged marker. `MT40` (one row) and the five `MT48` internal-adoption rows are
`unchanged=yes` with `new == old`; every other row is `unchanged=no` with `new != old`.

**When.** The fixture runs `controls --refusal-message table` and reads every record line through the strict
parser.

**Then.**

- exactly eighty-two rows are present in the expected ordered `(row, instance)` multiset — no duplicate,
  missing, extra or reordered row;
- for every row, observed `new` equals that row's expected stable voice, observed `old` equals that row's
  expected old voice, and observed `unchanged` equals that row's expected marker; `new != old` for every
  `unchanged=no` row and `new == old` for every `unchanged=yes` row;
- each row's observed `new` contains its three recorded clause markers, checked against that row's own `new`
  field — attempted operation/action, missing capability or shape, and supported alternative — never against
  concatenated output;
- `controlSite` is parsed as nonempty and not bound to a path, line or range.

Same-run detector-validity controls use the same voice, clause and row-set detectors: a synthetic old voice
in the new position is rejected, a matching synthetic new voice is accepted, a row with `new == old` is
rejected for `unchanged=no`, a row marked `unchanged=yes` accepts `new == old`, a missing clause is rejected,
a duplicate row set is rejected, a missing row set is rejected, and the parser self-test reads all
eighty-two rows of the full table.

**Why.** A table of stable refusal voices with the old voice carried beside it pins the wording change and
rejects a token-preserving near miss or a silent reversion to the old voice, without making source line
numbers part of the contract.

**Base observation.** At revision `2468aa0c752fa98a5d2bdcdebc567225ecf59791` the intended external boundary is
absent under any name: `LeanIn/Exe/Controls.lean` has no `--refusal-message` dispatch, `LeanIn/Test/Control.lean`
has no refusal table or observation helpers, and the new public message constants/builders do not resolve
(a compile `#check` of a new constant fails, while the same compile detector resolves the existing
`Io.affinityNoCarrierMessage`). The search detector finds no existing contract pinning this eighty-two-row
table; its same-run heading control finds the existing `## EN1` and `## DC1` contract headings on the same
revision, establishing the detector-validity control.

## RM3 — self-stdio adoption entry refusal (no carrier loop) with affinity control

**Actor.** The fixture's compiled public-API observation probe, running as its own process on the main
thread with no registered carrier loop, calling `Runtime.selfStdout`, `Runtime.selfStdin` and
`Runtime.selfStderr` under a public `Task.Ctx.unbound` context, calling
`LeanIn.Runtime.Io.setCarrierAffinity [0]` on the same no-loop main thread, and adopting `Runtime.selfStdout`
twice under public `Runtime.withCarrierLoop`/`Runtime.runOn`; `controls --refusal-message RM3` is the same-run
executable observation.

**Boundary.** `nix develop -c bash tests/refusal-message-contract.sh RM3`, driving the compiled observation
probe in its own process (stdout redirected to a temporary file) and, after the probe `Then` holds,
`.lake/build/bin/controls --refusal-message RM3`. Mock shape: none; real standard descriptors are duplicated,
adopted and closed only in the probe process; no network, live clock, external service or model is reached,
and the watchdog only bounds a hang.

**Given.** A fresh process whose main thread owns no carrier loop, a public `Task.Ctx.unbound` context, and
a fresh one-worker executor for the carrier-loop affirmative control. The three no-loop adoption refusals are
ordered first (the adoption cells stay `none`), the affinity control second, and carrier-loop adoption/close
last.

**When.** The fixture compiles and links the embedded public-API probe against the tree's built library, runs
it for `RM3`, parses its single `record:refusal|case=RM3|...` line with the strict fixed-order field parser,
checks the `Then`, and then runs `.lake/build/bin/controls --refusal-message RM3` and cross-checks its
record.

**Then.** The record binds every field in the fixed order:

- `stdoutKind=userError`, `stdoutMessage` exactly
  `Io.selfStdio: adoption requires the calling thread's registered carrier loop; the thread owns none; run inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)`,
  `stdoutIsAffinityNoCarrier=yes`; the same independently for
  `stdinKind=userError`/`stdinMessage`/`stdinIsAffinityNoCarrier=yes` and
  `stderrKind=userError`/`stderrMessage`/`stderrIsAffinityNoCarrier=yes` — each message field is asserted
  against its own bound value, not concatenated output, and is not the old affinity voice
  `Io: the calling thread owns no carrier loop`;
- `affinityKind=userError`, `affinityMessage` and `affinityConstant` both exactly the unchanged affinity voice
  `Io: the calling thread owns no carrier loop`, and `affinityIsAffinityNoCarrier=yes`;
- `adoptionOutcome=adopted`, `adoptionMessage=-`, `adoptionIsAffinityNoCarrier=no`;
- `loopContext`, `adoptionFirstContext` and `adoptionSecondContext` are nonempty decimal values (not `none`),
  with the relation `adoptionFirstContext == adoptionSecondContext == loopContext` bound on the parsed fields,
  `adoptionSameContext=yes`, `adoptionContextMatchesLoop=yes`, and `adoptionCloseOutcome=ok`;
- `newAdoptionVoice` equals `stdoutMessage` and the new adoption voice exactly; `oldAdoptionVoice` equals the
  affinity old voice `Io: the calling thread owns no carrier loop`; `oldEqualsAffinity=yes` (compared against
  the parsed `affinityConstant` field, and `oldEqualsAffinity` equals the equality relation);
  `newDiffersFromOld=yes`;
- each new adoption message field contains the three per-field clauses — attempted
  `Io.selfStdio: adoption requires`, missing `thread owns none`, alternative `Runtime.withCarrierLoop` with
  `Runtime.runOn` and the plain-`Runtime.run` lifetime note — asserted against that field's own value, in
  addition to exact equality with the literal.

On the same tree, the `controls --refusal-message RM3` record agrees with the probe record on every
process-stable field; the three native-handle fields are process-scoped and each record independently satisfies
the nonempty-decimal and equality relation above.

MT36 (descriptor duplicate failure) is not observable through public contexts without forcing a native `dup`
failure; RM3 claims no observation for MT36.

**Why.** Self-stdio adoption on a thread with no carrier loop refuses with its own stable voice distinct from
the affinity verb's voice, while `isAffinityNoCarrier` continues to classify both and
`affinityNoCarrierMessage` stays byte-identical; carrier-loop adoption succeeds and the adopted connection's
context is the loop's own, confirming the supported alternative in the same run.

**Base observation.** At revision `2468aa0c752fa98a5d2bdcdebc567225ecf59791` the adoption boundary exists and
emits the old affinity voice `Io: the calling thread owns no carrier loop` for `selfStdout`, `selfStdin` and
`selfStderr`, with `isAffinityNoCarrier=yes` for each, successful carrier-loop adoption with matching
contexts, and `oldEqualsAffinity=yes`; the scenario's own `Then` fails with exit `1` on the exact MT35
mismatch and `newDiffersFromOld=no`.

## RM4 — entry-form: plain `Runtime.run` post-return refusal vs `withCarrierLoop`, nested and non-owner drive

**Actor.** The fixture's compiled public-API observation probe, invoked as four separate processes in one
fixture run (the self-stdio cells are process-global), plus `controls --refusal-message RM4 <plain|carrier|nested|drive>`
as the same-run executable observation:
- `plain`: two sequential plain `Runtime.run e` calls each adopting `Runtime.selfStdout` and writing `P1\n`
  then `P2\n` through public `LeanIn.Net.Pipe.connectedStream.write`;
- `carrier`: one `Runtime.withCarrierLoop fun lp => ...` with two sequential `Runtime.runOn lp e` calls
  adopting `Runtime.selfStdout` and writing `C1\n` then `C2\n`;
- `nested`: a public `Runtime.withCarrierLoop` called inside an already-owned carrier loop;
- `drive`: a public `CarrierLoop.newUnbound` loop bound and bootstrapped by a dedicated owner thread that
  then waits on a public mutex/condvar gate; the main thread calls public `CarrierLoop.driveOnce true` while
  the owner waits, then releases the gate and the owner calls public `CarrierLoop.shutdownAndFree`.

**Boundary.** `nix develop -c bash tests/refusal-message-contract.sh RM4`, which runs the probe executable
separately for each leg and, after the probe legs' `Then` holds, runs
`.lake/build/bin/controls --refusal-message RM4 <leg>` separately for each leg. Each process's stdout is
redirected to its own temporary file. Mock shape: none; real standard descriptors with captured stdout; a
fresh one-worker executor per plain/carrier leg; public `IO.asTask` dedicated owner thread and mutex/condvar
gate for drive; no external network, live clock, model or service.

**Given.** A fresh process per leg (so the self-stdio singleton cells start empty and the plain and carrier
legs do not share an adopted connection), captured stdout files, a fresh `Sched.Executor` for plain/carrier,
and for drive one unbound loop, one dedicated owner thread and one waiting main thread.

**When.** The fixture compiles and links the embedded public-API probe, invokes it separately for `RM4 plain`,
`RM4 carrier`, `RM4 nested` and `RM4 drive`, captures each process's stdout bytes, extracts its single
`record:refusal|case=RM4|leg=<leg>|...` line through the strict fixed-order parser, removes that one record
line (and the optional `controls for the bridge axioms` header line when reading a controls invocation) from
the captured bytes, and checks the per-leg `Then`. All four legs are evaluated; any failed leg's own assertion
makes the scenario exit `1`. After the probe legs satisfy their `Then`, the fixture runs
`controls --refusal-message RM4 <leg>` per leg and cross-checks.

**Then.** Per leg, against that leg's own parsed fields and its own captured stdout bytes:

- **plain** (`record:refusal|case=RM4|leg=plain|firstOutcome=ok|firstMessage=-|secondOutcome=refused|secondMessage=<MT37>|secondKind=userError|secondIsStoppedLoop=yes|newStoppedVoice=<MT37>|oldStoppedVoice=Io: the libuv loop has been stopped|oldVoiceDiffers=yes`):
  `firstOutcome=ok`, `firstMessage=-`; `secondOutcome=refused`, `secondKind=userError`;
  `secondMessage` exactly
  `Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop`,
  not the old literal `Io: the libuv loop has been stopped`; `newStoppedVoice` equals `secondMessage` and the
  exact new voice; `oldStoppedVoice` exactly `Io: the libuv loop has been stopped`; `oldVoiceDiffers=yes`
  (the parsed message differs from the parsed old voice); the three clauses of the new voice — attempted
  `Io: the handle's carrier loop has been released`, missing/cause `for example after plain Runtime.run returned`
  and `cannot submit`, alternative `Runtime.withCarrierLoop` + `Runtime.runOn` — are checked against
  `secondMessage`; captured stdout bytes after removing the single record line equal exactly `P1\n` (so
  `P2\n` was never delivered). The probe derives `secondIsStoppedLoop` by exact equality of `secondMessage`
  with the new voice literal because `Io.isStoppedLoop` is absent at the base revision; on the same tree the
  controls record computes it through the production predicate and the record comparison binds them together.
- **carrier** (`record:refusal|case=RM4|leg=carrier|firstOutcome=ok|firstMessage=-|secondOutcome=ok|secondMessage=-`):
  both writes succeeded; captured stdout bytes after removing the single record line equal exactly `C1\nC2\n`.
  This is the same-run affirmative contrast and is green at base.
- **nested** (`record:refusal|case=RM4|leg=nested|kind=userError|message=<MT38>|oldNestedVoice=Runtime.withCarrierLoop: the calling thread already owns a carrier loop; nest operations on one loop through runOn|oldVoiceDiffers=yes`):
  `kind=userError`, `message` exactly
  `Runtime.withCarrierLoop: nested call refused because the calling thread already owns a carrier loop; run nested operations on that loop with Runtime.runOn instead of creating a second loop`,
  not the old literal `Runtime.withCarrierLoop: the calling thread already owns a carrier loop; nest operations on one loop through runOn`;
  `oldNestedVoice` equals that old literal; `oldVoiceDiffers=yes`; the three clauses of the new voice —
  attempted `Runtime.withCarrierLoop: nested call refused`, missing `already owns a carrier loop`, alternative
  `Runtime.runOn` — are checked against `message`.
- **drive** (`record:refusal|case=RM4|leg=drive|kind=userError|message=<new owner/here voice>|ownerTid=<n>|hereTid=<n>|oldOwnerVoice=<old owner/here voice>|oldVoiceDiffers=yes`):
  `kind=userError`; `ownerTid` and `hereTid` are nonempty decimal values and are distinct (the owner is the
  dedicated worker thread, the caller is the main thread); `message` equals exactly
  `Io.CarrierLoop: a loop is driven only by its owning carrier thread ({ownerTid}), not {hereTid}; drive it on its owner thread inside Runtime.withCarrierLoop with Runtime.runOn`
  with both operands constructed from that record's own parsed `ownerTid`/`hereTid` fields (never hardcoded
  digits); `oldOwnerVoice` equals exactly
  `Io.CarrierLoop: a loop is driven only by its owning carrier thread ({ownerTid}), not {hereTid}` constructed
  from those same parsed fields; `oldVoiceDiffers=yes`; the three clauses of the new voice — attempted
  `Io.CarrierLoop: a loop is driven only by its owning carrier thread`, missing/rule `not {hereTid}`, alternative
  `Runtime.withCarrierLoop` + `Runtime.runOn` — are checked against `message`.
- **controls cross-check on the same tree:** plain, carrier and nested fields equal the probe record field for
  field, and their captured stdout after removing the header and record line equals `P1\n` / `C1\nC2\n` /
  empty respectively (nested writes no application bytes). For drive, the two protocols run in different
  processes, so `ownerTid`/`hereTid` values may differ: each record independently satisfies the own-tid
  template, decimal, distinct-tid and old/new relations above, while `kind` and `oldVoiceDiffers=yes` agree
  between probe and controls.

**Why.** Plain `Runtime.run`'s fresh loop is released when the run returns while the self-stdio singleton keeps
returning the adopted connection, so a later plain run's first operation is refused with the stable
released-loop voice naming the carrier-loop alternative; `withCarrierLoop` + repeated `runOn` carries both
writes in the same run; a nested `withCarrierLoop` refuses with its own stable voice; and a non-owner drive
refuses with the full owner-thread voice including the supported alternative.

**Base observation.** At revision `2468aa0c752fa98a5d2bdcdebc567225ecf59791` the boundaries exist: plain
`Runtime.run`'s fresh loop is released on return and the base stopped-loop refusal is
`Io: the libuv loop has been stopped`; the nested `Runtime.withCarrierLoop` guard throws
`Runtime.withCarrierLoop: the calling thread already owns a carrier loop; nest operations on one loop through runOn`;
`CarrierLoop.requireOwner` throws the old full owner voice
`Io.CarrierLoop: a loop is driven only by its owning carrier thread ({tid}), not {here}`. The probe observes
the old MT37, MT38 and MT39 voices with `oldVoiceDiffers=no`, while the carrier leg and captured-stdout checks
are green contrasts; the scenario's own `Then` fails with exit `1` on the exact MT37/MT38/MT39 mismatches.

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

## RM6 — bounded-route delivery refusals

**Actor.** The fixture's compiled public-API observation probe, run as its own process on the main thread,
exercising public `Runtime.Spawn.spawnCallerLane` before and after `Sched.Executor.stop` on a fresh one-worker
executor, public `ParkedLane.attach` under public `Task.Ctx.at` contexts for the missing-owner-stop,
missing-identity/owner-wake and not-owner-lane guards against fresh `ParkedLane.Home.new 2` homes, public
`ParkedLane.Home.new 0`, public `Runtime.serveShared` from the loopless main thread, and public
`Runtime.serveGroupCarriers` with `p = 0` and with `p = 2` on a fresh one-worker executor.
`controls --refusal-message RM6` is the same-run executable observation.

**Boundary.** `nix develop -c bash tests/refusal-message-contract.sh RM6`, compiling and running the
fixture-carried probe in its own process with stdout redirected to a temporary file, then cross-checking
`.lake/build/bin/controls --refusal-message RM6` on the same tree after the probe `Then` holds. Public APIs
only; mock shape: fresh one-worker executors, in-process loopback `0`, no-op `Hooks.new`, `announce`,
`pinnedBody` and `sharedBody`, no private queue, route or state reads, no external network, live clock,
service or model. The watchdog bounds a hang and is reported as a setup condition.

**Given.** Fresh one-worker executors per leg; a public `Task.Ctx.at` context carrying `ownerStop = none`;
a worker-0 stop capability context whose `ownerWake` is `none`, run through a public `Runtime.run` lane
program; a worker-0 stop capability in a synthetic public `Task.Ctx.at` context; fresh `ParkedLane.Home`
homes of capacity 2 and a capacity-0 `Home.new` call; a fresh `Runtime.Io.CarrierLoop.new` handle on the
loopless main thread; and same-process loopback `Runtime.loopback 0` routes with no-op announce and body
handlers.

**When.** The fixture compiles and links the embedded public-API probe against the tree's built library,
runs it for `RM6`, reads its single fixed-order case record through the strict parser, checks the `Then`, and
after the probe `Then` holds runs `.lake/build/bin/controls --refusal-message RM6` and compares the two
records field for field.

**Then.** The record binds every field in fixed order:

- `spawnBefore=ok` (same-run affirmative control); `spawnAfter=refused`,
  `spawnNoAdmitKind=userError`, and `spawnNoAdmitMessage` exactly
  `Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission, so the launch root was not enqueued; launch before the executor stops admitting work or use Runtime.serveShared, which opens an owner-poll session for drain deliveries`,
  not the old voice `Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission`, with MT44's
  three markers checked against that field's own value;
- `attachNoStopKind=userError`, `attachNoStopMessage` exactly
  `ParkedLane.attach: the calling step carries no owner-stop capability (Ctx.ownerStop), so its lane cannot be captured; call attach from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop`,
  not the old voice `ParkedLane.attach: the calling step carries no owner-stop capability, so its lane cannot be captured`;
  `attachNoIdentityKind=userError`, `attachNoIdentityMessage` exactly
  `ParkedLane.attach: the calling step carries neither a current firing identity nor an owner-wake route, so its lane cannot be captured; call attach from a runtime step on an executor lane`,
  not the old voice `ParkedLane.attach: the calling step carries no current firing identity or owner-wake route, so its lane cannot be captured`;
  `attachNotOwnerKind=userError`, `attachNotOwnerMessage` exactly
  `ParkedLane.attach: the calling step is not firing on its recorded owner lane, so its lane cannot be captured; call attach from the lane whose owner-stop capability the step carries`,
  not the old voice `ParkedLane.attach: the calling step is not firing on its recorded owner lane`; each
  message starts `ParkedLane.attach:` and has its MT34 row's three markers checked against that field's own
  value;
- `homeCapacityKind=userError`, `homeCapacityMessage` exactly
  `ParkedLane.Home.new: capacity 0 leaves no room for an offered item; create the home with capacity at least 1, and use Home.tryOffer when the caller must not park on a full mailbox`,
  not the old voice `ParkedLane.Home.new: capacity 0 leaves no room for a value, so an offerer could never be served`,
  with MT34e's three markers checked against that field's own value;
- `serveSharedNoLoopKind=userError` and `serveSharedNoLoopMessage` exactly the unchanged MT40 literal
  `Runtime.serveShared: the calling thread owns no carrier loop; serve on the loop Runtime.withCarrierLoop provides`,
  equal to its old literal (unchanged green control, valid at base), with its three markers checked against
  that field's own value;
- `groupZeroKind=userError`, `groupZeroMessage` exactly
  `Runtime.serveGroupCarriers: at least one carrier is required, so the group was not started; pass p >= 1`,
  not the old voice `Runtime.serveGroupCarriers: at least one carrier is required`, with MT46's three markers
  checked against that field's own value;
- `groupExcessKind=userError`, `groupExcessWorkers` is a nonempty decimal value equal to the fixture's
  configured one-worker executor count `1`, and `groupExcessMessage` equals exactly
  `Runtime.serveGroupCarriers: 2 carriers exceed the executor's {groupExcessWorkers} workers; pass p at most the executor's worker count or use an executor with 2 workers`
  built from that record's own parsed `groupExcessWorkers` field (both operands bound, never hardcoded digits
  in the expected message), not the old voice
  `Runtime.serveGroupCarriers: 2 carriers exceed the executor's {groupExcessWorkers} workers`, with MT47's
  three markers checked against that field's own value;
- on the same tree the `controls --refusal-message RM6` record equals the probe record field for field,
  including `groupExcessWorkers`.

Rows not observed by RM6 — the other MT27–MT34 and MT41–MT48 rows (notably MT34d double attach, MT34f ticket
terminals, MT41 `serveShared` unregistered body, MT42 settled twice, MT43 group connection another loop,
MT45 `Drain` no-route, MT48 internal `adoptPipe` refusals, and the MT27/MT28/MT29/MT30/MT31/MT32/MT33a–g
owner-guard and serving-install rows) — are covered by the RM2 table constants/literals; RM6 makes no
observation for them.

**Why.** Bounded-route delivery refusals name the attempted route or launch, the missing admission, owner
capability or capacity shape, and the supported alternative. The spawn-before control and the unchanged
`serveShared` no-loop control stay green in the same run while each changed refusal is pinned with a
same-run old-voice contrast, and the excess-carrier message is bound relationally to the executor's own
reported worker count.

**Base observation.** At revision `2468aa0c752fa98a5d2bdcdebc567225ecf59791` the refusal boundaries all
exist and emit the old voices for MT44/MT34a/MT34b/MT34c/MT34e/MT46/MT47, while MT40's no-loop literal is
identical old and new. Running the same fixture bytes against an archive copy of that revision builds the
base library, compiles and runs the probe, observes `spawnBefore=ok` and the unchanged MT40 control green,
and exits `1` at the scenario's own `Then` on the changed-row exact-message assertion.

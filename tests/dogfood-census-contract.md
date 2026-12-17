# The internal CPS census count contract

The repository keeps a census of hand-written CPS programs in its internal Lean tree and in the Lean snippets carried by the shell fixtures. This contract pins the final count of that census over the internal source tree and the shell heredoc/standalone Lean fixtures, so a later port or correction that moves a program out of the CPS column changes the expected count in the same commit as the change that moved it rather than drifting silently.

The check is a pure text scan of the source tree: no executable is built or run, no socket is opened, and no clock is read.

## Detector

The detector is a fixed `grep -c` line-count scan over the scope below, run with `LC_ALL=C`. The literal `⟨` matches in the C locale, so no `-P` is needed (`grep -P` is not used). Each marker class is a per-file `grep -c` line count, summed across the scope; a line counts once per marker class even if it carries more than one occurrence of that marker. `grep -c` exits 1 when a file has zero matches while printing `0`, so the printed count is read and the per-file exit status is never treated as the count.

Scope, relative to the repository root:

```
LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh
```

The four marker classes and their exact detector commands:

- **M1** — continuation lambdas: `grep -c '⟨fun'`
- **M2** — direct continuation invocations: `grep -cE '\.step '`
- **M3a** — typed `Task.EAsync` program declarations: `grep -cE ': (LeanIn\.)?Task\.EAsync'`
- **M3b** — typed `Task.Async` program declarations: `grep -cE ': (LeanIn\.)?Task\.Async'`

The pinned unit is the `grep -c` line count. Occurrence counts and unique-line counts over the same scope are recorded as context only and are not pinned.

## Pinned counts

The four totals over the scope are:

| marker | pinned total |
| --- | --- |
| M1 | 142 |
| M2 | 134 |
| M3a | 518 |
| M3b | 261 |

Sum of the four marker-line counts: 1055.

### Re-pin (2026-12-17) — Pinned.race2 and PRS2 retirement

The retirement of `Pinned.race2`, the `pinnedrace2` mode and scenario `PRS2` re-pinned the M3a total on 2026-12-17, measured on the working tree based at `236d214f32ff0eb432106a4fd5a706d10918a521` (uncommitted at measurement time: `LeanIn/Runtime/Net.lean`, `LeanIn/Exe/TcpClient.lean`, `tests/tcp-client-contract.md`, `tests/tcp-client-contract.sh`, the owned/shared documentation updates, and this census edit). Old → new values: M1 142 → 142, M2 134 → 134, M3a 522 → 521, M3b 261 → 261, sum 1059 → 1058. The old M3a and sum values remain recorded above as withdrawn rather than erased. M1, M2 and M3b were re-measured unchanged; affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48; needles (a), (c) and (d), the ported-file arms, and the known non-source M2 lines are unchanged.

Only `LeanIn/Exe/TcpClient.lean` removes a marker line: M3a −1, the deleted private `pinnedOwnerAsync` declaration (`:471` before deletion), which was race2-only. The deleted `runPinnedRace2` and its helpers carried no other census markers, `tests/tcp-client-contract.sh` loses no marker lines (the PRS2 detector/self-test/fixture carry none, and its PB helpers at `:428`/`:431`/`:433` are retained), and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this edit. Measured on 2026-12-17.

### Re-pin (2026-12-17) — migrated TcpClient mode programs

The migration of the bounded, unpinned `TcpClient` programs (`exchange`, `reportConnect`, and the inner
programs of the `v6`, `host`, `refused`, `deadline` and `closeserial` modes) to compiled `async def` machines
re-measured the four totals on 2026-12-17 against `LeanIn/Exe/TcpClient.lean` on the working tree based at
`3f65d846ef6edd1786c20e7823831bdb1f434d84` (uncommitted at measurement time: `LeanIn/Exe/TcpClient.lean`
and this census edit). Old → new values: M1 142 → 142, M2 134 → 134, M3a 521 → 521, M3b 261 → 261,
sum 1058 → 1058. No pinned value or pinned script total changes. The four marker counts in
`LeanIn/Exe/TcpClient.lean` itself are 7/5/8/4 before and after the edit: the migrated declarations keep
the existing CPS adapters and resident programs in place, and the new `async def` machine declarations and
typed state bindings carry none of the four markers. Affirmative needles (a)–(d), the ported-file arms and
the known non-source M2 lines are unchanged and still hold, and `tests/dogfood-census-contract.sh` carries
0/0/0/0 before and after this edit. Measured on 2026-12-17; `DC1` exited 0 with
`M1=142 M2=134 M3a=521 M3b=261`.

### Re-pin (2026-12-17) — migrated StreamContract consumer programs

The migration of the bounded, unpinned `StreamContract` programs (the inner `fake`, `fake-close-refused`
and `tcp` mode programs) to compiled `async def` machines re-pinned the M3a total on 2026-12-17, measured
on the working tree based at `05b21aec65097b80eb78705199b9f18b80303fb3` (uncommitted at measurement time:
`LeanIn/Exe/StreamContract.lean` and this census edit). Old → new values: M1 142 → 142, M2 134 → 134,
M3a 521 → 518, M3b 261 → 261, sum 1058 → 1055. The old M3a and sum values remain recorded above as
withdrawn rather than erased. M1, M2 and M3b were re-measured unchanged; affirmative needle (b)
(`LeanIn/Test/Control.lean` M1) remains 48; needles (a), (c) and (d), the ported-file arms, and the known
non-source M2 lines are unchanged and still hold.

Only `LeanIn/Exe/StreamContract.lean` removes marker lines: M3a −3, the three removed CPS program
declarations `let prog : Task.EAsync …` of the `runFake` close-refused branch (`:246` before deletion),
the `runFake` fake branch (`:256` before deletion) and `runTcp` (`:285` before deletion). The per-file
marker counts in `LeanIn/Exe/StreamContract.lean` are 3/3/16/1 before and 3/3/13/1 after the edit; the
new `async def` machine declarations (`fakeCloseRefusedProgram`, `fakeProgram`, `runTcpProgram`) and
their typed state bindings carry none of the four markers, and the retained CPS programs (`Fake.*`, the
generic read/write helpers, the adapters, `runTcpRecv`, `pinnedProgram`/`runPinned` and
`pipeProgram`/`runPipe`) are unchanged. `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and
after this edit. Measured on 2026-12-17; `DC1` exited 0 with `M1=142 M2=134 M3a=518 M3b=261`.

### Re-pin (2026-12-17) — machine-await contract additions

The pinned-body machine-await contract addition re-pinned the M1, M3a and M3b totals on 2026-12-17, measured
on commit `6c47abe5418013f0e4995725cd459c3c09444bba` (the added `tests/machine-await-contract.md` and
`tests/machine-await-contract.sh`; only the shell fixture is in the census scope) plus this documentation
and census edit on the working tree (docs, `AGENTS.md` and this contract page add no scope marker lines).
Old → new values: M1 131 → 142, M2 134 → 134, M3a 517 → 522, M3b 255 → 261, sum 1037 → 1059; the old M1,
M3a, M3b and sum values remain recorded here as withdrawn rather than erased. M2 was re-measured unchanged,
affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48, needles (a), (c) and (d) and the
ported-file arms are unchanged, and the known non-source M2 lines remain twenty-five of the 134 M2 lines
(the sixteen listed below plus the nine shell text lines in `tests/native-abort-contract.sh`).

Only `tests/machine-await-contract.sh` adds marker lines; `tests/machine-await-contract.md`,
`LeanIn/Test/Control.lean`, `LeanIn/Exe/*.lean`, `LeanIn/Test/*.lean` and every other test fixture add
none, and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this edit. The added marker
lines in `tests/machine-await-contract.sh` are:

- M1 +11: the continuation lambdas at `:363`, `:509`, `:515`, `:523`, `:672`, `:1086`, `:1185`, `:1287`,
  `:1407`, `:1525` and `:1654` (the temporary caller's scripted operation, gate helpers, typed aborts and
  hand-written runner bodies);
- M2 +0: the fixture uses no direct `.step ` invocation;
- M3a +5: the typed `LeanIn.Task.EAsync IO.Error` declarations at `:1086`, `:1292`, `:1412`, `:1530` and
  `:1659` (the abort wrapper and the hand-written `runWithAbort` runners);
- M3b +6: the typed `LeanIn.Task.Async (Except IO.Error Unit)` declarations at `:671`, `:724`, `:773`,
  `:1184`, `:1226` and `:1344` (the scripted operation step, the parent-machine operation parameters
  and the scripted operation value).

The added lines are the public-API observation caller's genuine typed `Task.EAsync`/`Task.Async` programs
and continuation lambdas, not aliases or spellings distorted to avoid the census. The detector, affirmative
needles, ported-file arms and known non-source M2 rules are unchanged and all still hold. Measured on
2026-12-17.

### Re-pin (2026-12-16) — A197 group drain observation additions

The A197 group-route drain contract observation additions re-pinned the M3a and M3b totals on 2026-12-16,
measured on base `24d9501dbe3665a8013de676ebe4f7ac38006667` plus the working-tree S1/S2 changes
(`LeanIn/Runtime/Net.lean`, `LeanIn/Test/Control.lean`, `tests/drain-contract.md`, `tests/drain-contract.sh`).
Old → new values: M1 131 → 131, M2 134 → 134, M3a 513 → 515, M3b 253 → 255, sum 1031 → 1035; the old
M3a, M3b and sum values remain recorded here as withdrawn rather than erased. M1 and M2 were re-measured
unchanged, affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48, needles (a), (c) and (d)
and the ported-file arms are unchanged, and the known non-source M2 lines remain twenty-five of the 134 M2
lines (the sixteen listed below plus the nine shell text lines in `tests/native-abort-contract.sh`).

Only `LeanIn/Test/Control.lean` adds marker lines; the new `tests/drain-contract.sh` carries 0/0/0/0 in
M1/M2/M3a/M3b, and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this edit. The
added marker lines in `LeanIn/Test/Control.lean` are:

- M3a +2: the typed `Task.EAsync` declarations `let bodyAsync : Task.EAsync IO.Error Unit := do` at
  `:16000` (`dcpSharedFiniteHandler`) and `:16052` (`dcpSharedUnboundedHandler`);
- M3b +2: the typed `Task.Async` declarations `let cleanupAsync : Task.Async Unit := do` at `:16008`
  (`dcpSharedFiniteHandler`) and `:16060` (`dcpSharedUnboundedHandler`);
- M1 +0 and M2 +0: the drain-contract observation drivers use no continuation lambda and no direct
  `.step ` invocation.

The added declarations are the public-API observation drivers' typed shared-body and cleanup
computations, not aliases or spellings distorted to avoid the census. The detector, affirmative needles,
ported-file arms and known non-source M2 rules are unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — DRAIN combinator observation additions

The DRAIN episode-drain combinator observation additions re-pinned the M3a total on 2026-12-16, measured
on base `b5d23e7d5781085198bfaa452b1230e7310e7d54` plus S1 commit
`31ad2b35d015efce1324ae0ff4563c716b381783` and S2 commit
`fd9b75b817f1e43b07eba391b946a773f1d755ed`, with the S3 documentation and census edits on top (they add
no marker lines in any scope file). Old → new values: M1 130 → 130, M2 125 → 125, M3a 501 → 512, M3b
245 → 245, sum 1001 → 1012; the old M3a and sum values remain recorded above as withdrawn rather than
erased. M1, M2 and M3b were re-measured unchanged, affirmative needle (b) (`LeanIn/Test/Control.lean`
M1) remains 47, and the known non-source M2 lines remain sixteen of the 125 M2 lines.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/drain-combinator-contract.sh` is new and carries
0/0/0/0 in M1/M2/M3a/M3b, and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this
edit. The added M3a lines in `LeanIn/Test/Control.lean` are:

- M3a +8 from S1: the typed `Task.EAsync IO.Error Unit` helpers at `:15179` (`drainGateMarker`) and
  `:15184` (`drainGateAwait`), and the typed `Task.EAsync IO.Error String` observation program
  declarations at `:15209` (DR1), `:15269` (DR2), `:15321` (DR3), `:15384` (DR4), `:15454` (DR5) and
  `:15554` (DR6);
- M3a +3 from S2: the typed `LeanIn.Task.EAsync IO.Error String` observation program declaration at
  `:15705` and its `acceptReq` helper at `:15706` in DR7, and the typed
  `LeanIn.Task.EAsync IO.Error String` observation program declaration at `:15785` in DR8.

The added lines are the public-API observation drivers and their typed helpers, not aliases or spellings
distorted to avoid the census. The detector, affirmative needles, ported-file arms and known non-source M2
rules are unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — merged M3C and A189 additions

The merged collector combining the M3C completion-callback work and the A189 cancellation work re-pinned
the four totals on 2026-12-16: M1 125 → 130, M2 106 → 125, M3a 483 → 501, M3b 227 → 245, sum
941 → 1001, with affirmative needle (b) at 47 in `LeanIn/Test/Control.lean`. The old totals remain
recorded above as withdrawn rather than erased; the detector, arms and needles are unchanged.

### Re-pin (2026-12-16)

The M3a total was re-pinned from 440 to 450 after measurement on the 0.20.0 line; the old value was pinned at
`d776e9b` and remains recorded here as withdrawn rather than erased. M1 (117), M2 (102) and M3b (221) were
re-measured unchanged; the ported-file arms, affirmative needles and known non-source M2 lines all still hold.
The ten added M3a lines landed after the pin on two of the four post-pin feature commits:
`8f0059d` added nine in `LeanIn/Exe/SelfStdioLineDriver.lean` (`:43`, `:123`, `:194`, `:226`, `:271`, `:348`,
`:389`, `:394`, `:432`) and was merged through `0cc8050`; `bd5acf7` added one in
`LeanIn/Exe/LoopBoundaryDriver.lean` (`:84`) and was merged through `c694478`. The other two named post-pin
commits, `d21827f` and `2260f6a`, added no M3a lines on the measured scope. Measured on 2026-12-16.

### Re-pin (2026-12-16) — M1 pairing-oracle additions

The M1 reference-CPS pairing-oracle additions re-pinned the four totals on 2026-12-16, measured on base
`335275db0d2047f8f732cf7fc52d538a5bfe8083` plus the reference-CPS pairing additions dated
2026-12-16. Old → new values: M1 117 → 119, M2 102 → 103, M3a 450 → 461, M3b 221 → 223, sum 890 → 906.

Only `LeanIn/Test/TracePairing.lean` adds marker lines; `LeanIn/Exe/TracePairing.lean` adds no marker lines.
The added marker lines in `LeanIn/Test/TracePairing.lean` are:

- M1 +2: the continuation lambdas in `shapeSpawnAwaitRef` and in `runFinalizerCompiled`
  (`shapeSpawnAwaitRef`'s genuine continuation lambda and the local program literal in `runFinalizerCompiled`);
- M2 +1: the direct `.step ` invocation in `shapeSpawnAwaitRef`;
- M3a +11: the declarations `shapeLinearRef`, `shapeResultRef`, `shapeTryCatchRef`, `shapeCalleeRef`,
  `shapeMachineCallRef`, `shapeSpawnChildRef`, `shapeSpawnAwaitRef`, `shapeFinalizerBodyRef`,
  `shapeFinalizerBodyRaiseRef`, `shapeFinalizerRef`, and the local `prog : LeanIn.Task.EAsync ...` in
  `runFinalizerCompiled`;
- M3b +2: the declarations `scripted` and `shapeFinalizerFinRef`.

The added reference CPS forms are genuine typed declarations, not aliases or spellings distorted to avoid the
census, and the spawn-await reference keeps its continuation lambda and direct step invocation. The detector,
affirmative needles, ported-file arms and known non-source M2 rules are unchanged and all still hold.

### Re-pin (2026-12-16) — M2 raise-pairing additions

The compiled-versus-reference raise-pairing additions re-pinned the M3a total on 2026-12-16, measured on
base `c121fa5926b935b466d2160f9a281941951feb81` plus the raise-pairing additions dated 2026-12-16.
Old → new values: M3a 461 → 464, sum 906 → 909; the old M3a and sum values remain recorded here as
withdrawn rather than erased. M1 (119), M2 (103) and M3b (223) were re-measured unchanged.

Only `LeanIn/Test/Control.lean` adds marker lines; no other file in the scope changes a marker count.
The three added M3a lines are the reference CPS declarations:

- M3a +3: `vePairHandlerSelectionRef` at `LeanIn/Test/Control.lean:12327`, `vePairRethrowRef` at
  `LeanIn/Test/Control.lean:12392`, and `vePairCloseTailRef` at `LeanIn/Test/Control.lean:12452`, each
  declared with the explicit signature `: LeanIn.Task.EAsync VePairError Unit`.

The added reference CPS forms are genuine typed declarations, not aliases or spellings distorted to avoid
the census. The detector, affirmative needles, ported-file arms and known non-source M2 rules are
unchanged and all still hold.

### Re-pin (2026-12-16) — parked-lane attach control additions

The parked-lane attach additions re-pinned the four totals on 2026-12-16, measured on merged collector
`384b56736658a342f49e928b1a9fcd578b808602` (merge `08dc609` of branch `wi/a195` over base
`335275db0d2047f8f732cf7fc52d538a5bfe8083` plus the reference-CPS pairing and raise-pairing additions).
Old → new values: M1 119 → 125, M2 103 → 106, M3a 464 → 483, M3b 223 → 227, sum 909 → 941.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/parked-lane-contract.sh` adds no marker lines.
The parked-lane observation drivers (`PK1`–`PK4`) and their typed helpers add M1 +6, M2 +3, M3a +19 and
M3b +4 in `LeanIn/Test/Control.lean`, including the six continuation lambdas counted by affirmative
needle (b), which moves from 36 to 42. The added forms are the public-API observation drivers, their
typed helper declarations and their direct step invocations, not aliases or spellings distorted to avoid
the census. The detector, affirmative needles, ported-file arms and known non-source M2 rules are
unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — A189 S1 cancellation observation additions

The A189 S1 task-layer cancellation additions re-pinned the M2 and M3b totals on 2026-12-16, measured on
base `93842f38edf1c2c6e8eb16341ee243bf9ac43600` plus the A189 S1 `LeanIn/Test/Control.lean` additions.
Old → new values: M1 125 → 125, M2 106 → 109, M3a 483 → 483, M3b 227 → 234, sum 941 → 951. The old M2,
M3b and sum values remain recorded here as withdrawn rather than erased. M1 and M3a were re-measured
unchanged, and affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 42.

Only `LeanIn/Test/Control.lean` adds marker lines; the new shell contracts
`tests/cancel-handler-contract.sh` and `tests/cancel-finalizer-contract.sh` add no marker lines in any
class, and `tests/dogfood-census-contract.sh` itself adds none. The added marker lines in
`LeanIn/Test/Control.lean` are:

- M2 +3: direct `.step` invocations at `:8692` and `:8701` in the CF7a script and `:8767` in the CH1
  never-parked control;
- M3b +7: typed `Task.Async` declarations at `:8519`, `:8540`, `:8564` in the CF7a script, `:8650`,
  `:8679`, `:8686` in the CH1 observation driver, and `:8764` in the CH1 never-parked control.

The CF7a and CH1 observation drivers are the public-API task-layer cancellation scripts that the new
task-layer cancellation contracts exercise; they are genuine typed `Task.Async` programs and direct
step invocations, not aliases or spellings distorted to avoid the census. M1 +0: the new driver lines use
no continuation lambdas, so the Control.lean M1 count and needle (b) stay at 42. The detector, affirmative
needles, ported-file arms and known non-source M2 rules are unchanged and all still hold. Measured on
2026-12-16.

### Re-pin (2026-12-16) — A189 S2 scoped-VM cancellation observation additions

The A189 S2 scoped-VM cancellation additions re-pinned the four totals on 2026-12-16, measured on base
`93842f38edf1c2c6e8eb16341ee243bf9ac43600` plus the A189 S1 and S2 `LeanIn/Test/Control.lean` additions,
and equivalently on `9fa4b92` plus the S2 changes. Old → new values: M1 125 → 129, M2 109 → 117,
M3a 483 → 499, M3b 234 → 244, sum 951 → 989. The old values remain recorded here as withdrawn rather than
erased. Affirmative needle (b) (`LeanIn/Test/Control.lean` M1) moves from 42 to 46.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/cancel-handler-contract.sh`,
`tests/cancel-finalizer-contract.sh` and `tests/dogfood-census-contract.sh` add no marker lines in any
class (each measured 0/0/0/0 before and after S2). The added marker lines in `LeanIn/Test/Control.lean` are:

- M1 +4: continuation lambdas at `:14094`, `:14301`, `:14322` in the CH2 launch/release scripts and
  `:14394` in the CH3 phase-d machine launch script;
- M2 +8: the `Ch2Refs.step` helper definition at `:14023` and its seven calls at `:14197`, `:14217`,
  `:14235`, `:14259`, `:14284`, `:14300`, `:14321`. These are Lean source lines matched by the as-is
  `\.step ` detector; none is a continuation invocation or a comment or string literal, and all remain
  in the count under the as-is line rule;
- M3a +16: typed `Task.EAsync` declarations and annotations at `:14031`, `:14093`, `:14094`, `:14198`,
  `:14218`, `:14236`, `:14260`, `:14286`, `:14301`, `:14322`, `:14384`, `:14393`, `:14394`, `:14489`,
  `:14493`, `:14683` (the CH2 setup records and scripts and the CH3 phase-d machine script);
- M3b +10: typed `Task.Async` declarations at `:14542`, `:14556`, `:14604`, `:14617`, `:14620`,
  `:14692`, `:14705`, `:14713`, `:14775`, `:14777` (the CH3 phase-c and phase-d scripts and driver run
  expressions).

The CH2 and CH3 observation drivers are the public-API scoped-VM cancellation scripts that the new
cancellation contracts exercise; they are genuine typed `Task.EAsync`/`Task.Async` programs and
continuation lambdas, not aliases or spellings distorted to avoid the census. No S2 addition is a
comment or string literal, so the known non-source M2 list below is unchanged. The detector,
affirmative needles, ported-file arms and known non-source M2 rules are unchanged and all still hold.
Measured on 2026-12-16.

### Re-pin (2026-12-16) — native select observation additions

The native heterogeneous select controls re-pinned the four totals on 2026-12-16, measured on base
`b5d23e7d5781085198bfaa452b1230e7310e7d54` plus the native-select control additions in
`LeanIn/Test/Control.lean` in worktree `wi/a170`. Old → new values: M1 130 → 131, M2 125 → 125,
M3a 501 → 502, M3b 245 → 251, sum 1001 → 1009. Affirmative needle (b) (`LeanIn/Test/Control.lean` M1)
moves from 47 to 48. The old totals remain recorded above as withdrawn rather than erased.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/dogfood-census-contract.sh` adds no marker
lines in any class. The added marker lines in `LeanIn/Test/Control.lean` are:

- M1 +1: the continuation lambda in the `selectAwaitJoin` gate helper at `:15198`;
- M2 +0: the select observation drivers use no direct `.step ` invocation;
- M3a +1: the typed `Task.EAsync` SL5 program declaration at `:15544`;
- M3b +6: typed `Task.Async` declarations at `:15197`, `:15210`, `:15290`, `:15361`, `:15448`,
  `:15537` (the gate helper, the SL1–SL4 drivers and the SL5 controller actor).

The select observation drivers are public-API scripts over fresh `HarnessClock`s and Join cells, with
the SL5 case using the two-worker metered executor; they are genuine typed `Task.Async`/`Task.EAsync`
programs and a continuation helper, not aliases or spellings distorted to avoid the census. The detector,
affirmative needles, ported-file arms and known non-source M2 rules are unchanged and all still hold.
This measurement is on the worktree base plus the select controls above, before the new select contract
shell fixtures land; re-measure DC1 when those fixtures are added.

### Re-pin (2026-12-16) — persistent-read probe observation additions

The persistent-read probe additions re-pinned the four totals on 2026-12-16, measured on the current tree
base `b5d23e7d5781085198bfaa452b1230e7310e7d54` plus the native-select and persistent-read probe controls in
`LeanIn/Test/Control.lean`, including the `tests/select-contract.sh` fixture from slice S1 (which has 0
matches in all four marker classes) and all other shell fixtures in scope. Old → new values: M1 131 → 131,
M2 125 → 125, M3a 502 → 502, M3b 251 → 253, sum 1009 → 1011. The old M3b and sum values remain recorded
above as withdrawn rather than erased. Affirmative needle (b) (`LeanIn/Test/Control.lean` M1) stays 48.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/select-contract.sh` and
`tests/dogfood-census-contract.sh` add no marker lines in any class (each measured 0/0/0/0). The added
marker lines in `LeanIn/Test/Control.lean` are:

- M1 +0: the persistent-read probe helpers and drivers use no continuation lambda;
- M2 +0: the persistent-read probe helpers and drivers use no direct `.step ` invocation;
- M3a +0: the persistent-read probe helpers and drivers declare no typed `Task.EAsync` program;
- M3b +2: typed `Task.Async` program declarations at `:15646` (`persistentReadPR1`) and `:15729`
  (`persistentReadPR2`), each `let program : Task.Async String := do`.

The persistent-read probe observation drivers and their `persistentReadLive`/`persistentReadWinner`
helpers are public-API scripts over a fresh `HarnessClock` and in-process `Join` cells; the repeated-cycle
driver's local `runCycles` recursion declares no additional typed marker line, and the two added
declarations are genuine typed `Task.Async` programs, not aliases or spellings distorted to avoid the
census. The detector, affirmative needles, ported-file arms and known non-source M2 rules are unchanged
and all still hold. Measured on 2026-12-16.

### Ported-file arms

The ported programs are fully machine-form, so their files carry no CPS markers; `HandlerService.lean` keeps its residue programs (`HS2`/`HS3`/`HS6`/`HS7` and the helpers they consume), so its arm is a pinned nonzero.

| file | M1 | M2 | M3a | M3b |
| --- | --- | --- | --- | --- |
| `LeanIn/Exe/AsyncFailure.lean` | 0 | 0 | 0 | 0 |
| `LeanIn/Exe/AsyncRelay.lean` | 0 | 0 | 0 | 0 |
| `LeanIn/Exe/HandlerService.lean` | 0 | 0 | 7 | 1 |

`HandlerService.lean`'s matching lines are `:47`, `:50`, `:66`, `:176`, `:235`, `:399`, `:434`: line `:47` carries both declarations (`liftA`), so it is one of the 7 M3a lines and the single M3b line; the remaining lines are the `liftIO`/`yield0` helpers (`:50`, `:66`) and the residue HS2/HS3/HS6/HS7 programs (`:176`, `:235`, `:399`, `:434`).

### Known non-source M2 lines

Twenty-five of the 134 M2 lines are not CPS source text and remain in the count under the as-is line rule: the sixteen listed below plus the nine shell text lines in `tests/native-abort-contract.sh` (two `printf` diagnostic string literals at `:707` and `:711`, and seven lines in the NA1 detector's synthetic `#print` dump and near-miss heredoc at `:724`, `:742`, `:776`, `:805`, `:861`, `:895` and `:918`).

- three comment lines: `LeanIn/Test/Control.lean:7555`, `tests/join-fast-path.sh:29`, `tests/stop-drain-contract.sh:3381`;
- thirteen shell string literals: `tests/stop-drain-contract.sh:3384`, `tests/stop-drain-contract.sh:3387`, `tests/vm-errors-contract.sh:486`, `tests/vm-errors-contract.sh:509`, `tests/vm-errors-contract.sh:519`, and the eight MC3 detector/self-control string literals in `tests/machine-composition-contract.sh:644`, `:669`, `:733`, `:749`, `:756`, `:761`, `:768`, `:790`.

The source-only alternative (M2 = 131 excluding comments, or 109 excluding comments and string literals) was considered and rejected: comment- and string-aware exclusion is fragile in shell heredoc text, while the as-is rule is mechanical and byte-reproducible. Any edit touching those lines updates the expected count in the same commit as the edit.

### Affirmative needles

The same run and the same detector evaluate four affirmative needles, each of which must report at least one hit before the absence arms and totals are read, so a detector that matches nothing cannot pass:

- **(a) `cpsEcho` M3a declaration at `LeanIn/Exe/DefuncEcho.lean:113`.** `grep -nE ': (LeanIn\.)?Task\.EAsync' LeanIn/Exe/DefuncEcho.lean` reports line 113, the `partial def cpsEcho … : Task.EAsync IO.Error Unit := do` declaration. The fixture checks that line 113 matches M3a and names `cpsEcho`.
- **(b) M1 = 48 in `LeanIn/Test/Control.lean`.** `grep -c '⟨fun' LeanIn/Test/Control.lean` reports `48` (for example `:1735`).
- **(c) 10 typed-declaration lines in `LeanIn/Test/AwaitControl.lean`** at `:411`, `:463`, `:499`, `:504`, `:567`, `:574`, `:583`, `:713`, `:779`, `:811`. `grep -nE ': (LeanIn\.)?Task\.EAsync|: (LeanIn\.)?Task\.Async' LeanIn/Test/AwaitControl.lean | cut -d: -f1` reports exactly those ten lines.
- **(d) Heredoc needle `tests/multi-chunk-read-contract.sh`.** M1 = 1 and M2 = 1, both at `:162`; M3a = 5 at `:151`, `:154`, `:157`, `:160`, `:199`:
  - `grep -n '⟨fun' tests/multi-chunk-read-contract.sh`
  - `grep -nE '\.step ' tests/multi-chunk-read-contract.sh`
  - `grep -nE ': (LeanIn\.)?Task\.EAsync' tests/multi-chunk-read-contract.sh`

---

## Why each residue program stays

The count above pins the end state; this section records the reason each named program stays in hand-written CPS form — the workplan §3 end-state inventory's reasons, from the census this item's plan delivers. Reason classes: N-VM (interpreted escape hatch), N-CTX (hand-written continuation, step or context manipulation), N-CANCEL (cancellation or stop control of a running computation), N-HET (mixed raise families or one-raise-type-per-family limits), N-SEL (heterogeneous select, registry or JoinSet), N-PIN (owner-lane pinned surfaces), N-API (service or shadow-API contracts returning Task.Async forms).

- `LeanIn/Exe/HandlerService.lean` — HS2, HS3, HS6 and HS7 stay CPS: HS2 needs raw drain spawn and direct gate resolution (N-CANCEL/N-CTX); HS3 the entry-cancel controls (N-API/N-CANCEL); HS6's subject is the CPS `Handler.io` bridge, another item's surface (N-API); HS7 the local owner/cancel controls (N-CTX/N-CANCEL). The typed helper lines the arms count (`liftA`, `liftIO`, `yield0`) are the residue programs' own support.
- `LeanIn/Exe/DefuncEcho.lean` — `cpsEcho` is expressible in the machine form but kept deliberately: it is the CPS reference semantics, the controls' harness, and the CPS arm of every standing measurement (bench cps/async/vm modes) — the no-surface-change rule keeps it. `vmEcho` needs the interpreted escape hatch (N-VM). `acceptLoop` is harness glue: direct `.run` dispatch, monad-lift, and a raw CPS spawn (N-API).
- `LeanIn/Test/AwaitControl.lean` — the four select bodies (SE1–SE4) and the helpers they consume stay CPS: two- and three-branch heterogeneous select over mixed payload types has no compiled equivalent (N-SEL/N-HET; N-CANCEL where the body cancels).
- `LeanIn/Async/Service.lean` — the service shell stays CPS: manual continuation routing through owner-stop registration, completion interception, and shadow-API return contracts (N-API/N-CTX/N-CANCEL/N-HET); the file is another item's surface and untouched by this item.
- The remaining counted lines across the other Exe, Test and tests files are cancellation/context probes, heterogeneous select/registry/JoinSet programs, pinned owner-lane surfaces, interpreted-VM escape hatches, and shadow-API shells — each named per anchor with its class in the census record this plan delivers; they are the interpreted VM's legitimate residue (workplan §3).

---

## DC1 — the census count matches the pinned values

**Actor.** The fixture script reading the source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC1`, which runs the detector over the internal tree and the shell fixtures and asserts on its count record. Nothing reaches into private runtime internals and no executable is run.

**Given.** The repository tree, scanned under `LC_ALL=C` over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` with the four marker commands above. The affirmative needles and the sixteen known non-source M2 lines are part of the tree as stated.

**When.** The fixture runs the detector once over the scope, sums the four per-marker line counts, evaluates the four affirmative needles with the same detector, and then reads the totals and the ported-file arms.

**Then.** The four totals equal their pinned values (`M1 = 142`, `M2 = 134`, `M3a = 518`, `M3b = 261`); `LeanIn/Exe/AsyncFailure.lean` and `LeanIn/Exe/AsyncRelay.lean` are zero for all four markers; `LeanIn/Exe/HandlerService.lean` has `M1 = 0`, `M2 = 0`, `M3a = 7`, `M3b = 1`; and all four affirmative needles report their stated hits. On any divergence the fixture exits 1 with its own message naming the marker class (or needle) and the count it found against the count it expected — it never just prints a count. It exits 0 only when every total, arm and needle matches.

**Why.** The census claims a complete end state for the internal CPS programs that fit the compiled machine form. A pinned count makes that claim durable: an unrecorded port, a reverted program, or an edit touching a counted line diverges from the contract and names itself in the failure instead of silently changing the residue.

## Reachability

**Classification: `new surface`.**

The intended boundary — a scenario pinning the internal CPS census count — is genuinely absent at base `16f1878` under any name. Equivalent-exposure check: no existing fixture under `tests/` greps the source tree for CPS markers at base `16f1878`; a search of `tests/*.sh` for source-tree marker scans finds only linker response-file exclusions, and no census fixture exists.

**Base observation.** The detector run at base `16f1878` observed the pre-port totals `M1 = 117`, `M2 = 102`, `M3a = 445`, `M3b = 221`. At base the ported files carried `AsyncFailure.lean` M3a = 1, `AsyncRelay.lean` M3a = 1, and `HandlerService.lean` M3a = 10, M3b = 1 (other markers zero in those three files). The base totals differ from the pinned post-port values by exactly those five ported M3a markers (AsyncFailure `1 → 0`, AsyncRelay `1 → 0`, HandlerService `10 → 7`); M1, M2 and M3b are unchanged between base and the pinned end state. The same base run finds the needles' markers, which is the affirmative control that the detector counts CPS lines it can find.

No pre-fix red is reconstructed: the contract is pinned green on the final bytes.

## Count is a contract

The expected totals, ported-file arms and needle counts are contract values, not snapshots. If a later correction or port moves a file or program out of the CPS column, or an edit touches any counted line (including one of the sixteen known non-source M2 lines), the expected values in this file and in `tests/dogfood-census-contract.sh` are updated in the same commit as the change that moved it. The fixture script itself is under the `tests/*.sh` scope and contains no line matching any of the four marker detectors.

## Running

```sh
nix develop -c bash tests/dogfood-census-contract.sh DC1
nix develop -c bash tests/dogfood-census-contract.sh DC2
nix develop -c bash tests/dogfood-census-contract.sh DC3
nix develop -c bash tests/dogfood-census-contract.sh DC4
```

`DC1` pins the census totals, ported-file arms and affirmative needles. `DC2` asserts that the retired pinned-selection symbols and contract tokens are absent and that the retirement reason is recorded in the TCP client contract page, gated by same-run affirmative and synthetic detector-validity controls. `DC3` asserts that the migrated `TcpClient` programs carry authored `private async def` machine declarations, that their old plain `private def` declarations are absent, and that the retained per-file marker arm remains pinned, gated by same-run affirmative and synthetic detector-validity controls. `DC4` asserts the same machine-form, plain-def absence and retained per-file marker arm for the migrated `StreamContract` programs, gated by same-run affirmative and synthetic detector-validity controls.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | DC1: every total, ported-file arm and affirmative needle matches its pinned value. DC2: every absence assertion, retirement-content check and control holds. DC3: all seven machine declarations exist once, all seven plain-def forms are absent, the per-file marker arm equals 7/5/8/4, and all controls hold. DC4: all three machine declarations exist once, all three plain-def forms are absent, the per-file marker arm equals 3/3/13/1, and all controls hold |
| 1 | the selected scenario's own Then failed: for DC1 a marker total, ported-file arm or needle count diverged from its pinned value, reported as a message naming the marker class (or needle) with the found and expected values; for DC2 an absence hit or missing required retirement-reason content, reported with the failed pattern, found count and offending `path:line` or missing content; for DC3/DC4 a declaration-form or plain-def absence mismatch or marker-arm divergence, reported with the name, marker class, found and expected values and any matching `path:line` |
| 2 | setup failure: usage other than `DC1`, `DC2`, `DC3` or `DC4`, a missing or empty scope glob family, a missing or unreadable scan file, the detector itself failing to read a file, or a DC2/DC3/DC4 affirmative or synthetic detector-validity control failure |

Exit 1 is the scenario's own assertion failure; exit 2 is never a check result.

## Limits

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **As-is line rule.** The count is line-based and deliberately mechanical: the sixteen documented non-source M2 lines (three comments, thirteen shell string literals) stay in the count, and a line carrying several occurrences of one marker counts once.
- **Marker lines, not semantic classification.** The detector counts the four syntactic marker lines; the census disposition of a program (ported, residue or expressible-but-kept) is recorded by the per-file arms and the pins, not inferred by the scan.
- **Affirmative control.** The four needles — `cpsEcho`, `Control.lean`'s M1 count, `AwaitControl.lean`'s typed declarations and the `multi-chunk-read-contract.sh` heredoc — run in the same invocation and gate the absence arms, so an empty or broken detector cannot pass by finding nothing.

---

## DC2 — the retired pinned-selection symbols and contract tokens are absent

**Actor.** The fixture script `tests/dogfood-census-contract.sh` invoked as scenario `DC2`, reading the repository source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC2` from the repository root, under `LC_ALL=C`. The scenario is a pure text scan: it reads files, runs no executable, opens no socket, reads no clock, and reaches no network or external system. It reaches only the repository's own tracked source and contract files named below.

**Given.** The repository tree, scanned under `LC_ALL=C` over every `*.lean` file under `LeanIn/` (recursive `LeanIn/**/*.lean`), `tests/tcp-client-contract.sh`, and `tests/tcp-client-contract.md`.

**When.** The fixture evaluates the same-run affirmative and synthetic detector-validity controls first, then runs the absence detectors and the retirement-reason content checks once.

**Then.** Scope A — Lean code scope, case-sensitive ERE over `LeanIn/**/*.lean`:

1. The retired combinator symbol is absent: `(^|[^A-Za-z0-9_])race2([^A-Za-z0-9_]|$)` reports **0 matching lines** across `LeanIn/**/*.lean`. The word boundary catches the base `def race2` definition in `LeanIn/Runtime/Net.lean` and every `Pinned.race2`/bare-`race2` definition or call site, while not matching the benign `trace2_unowned_failure_adoption_witness` near-miss.
2. The retired mode, runner and observer names are absent: `pinnedrace2|runPinnedRace2|race2ReadArm` reports **0 matching lines** across `LeanIn/**/*.lean`.
3. The retired fixture tokens are absent from `tests/tcp-client-contract.sh`: `PRS2|prs2|pinnedrace2` reports **0 matching lines** in that file.

Scope B — recorded retirement reason, positive content check in `tests/tcp-client-contract.md`:

4. The contract page contains a line matching `^## Retired: PRS2`, and contains at least one occurrence of `persistent-read-probe` (the replacement-contract pointer) and at least one occurrence of `Pinned.race2` (the named deleted combinator).

The fixture exits 0 only when assertions 1–4 all hold. Assertion failures are DC2's own Then: exit **1**, with a message naming the failed pattern and found count together with the offending `path:line` for absence hits, or naming the missing required content. Absence totals are read only after these same-run controls hold:

- **Positive symbol controls, same detectors and same scopes.** The same ERE detector over `LeanIn/**/*.lean` for `Pinned\.spawn` must report at least one hit, including a hit in `LeanIn/Runtime/Net.lean`; the same detector over `tests/tcp-client-contract.sh` for `PRS1` must report at least one hit.
- **Synthetic near-miss detector-validity controls.** The absence detectors are run over synthetic in-memory strings: lines containing each of `def race2`, `Runtime.Pinned.race2`, `pinnedrace2`, `runPinnedRace2` and `race2ReadArm` must each be flagged; benign lines containing `trace2_unowned_failure_adoption_witness` and `Pinned.spawn` must be unflagged by the race2 word-boundary detector; for the contract-script scope, synthetic `PRS2) prs2` and `pinnedrace2` must be flagged while `PRS1) prs1` is unflagged.
- A failed positive or synthetic control exits **2** with a setup/detector-invalid message naming the control, never 0.

**Why.** The transitional `Pinned.race2` combinator, its `tcpClient pinnedrace2` mode and scenario `PRS2` are retired at the 0.20.0 cutover. The absence assertions keep the deletion from being silently undone, and the content check keeps the retirement reason and its replacement pointer recorded.

**Mock/fake shape.** None. Pure text scan over repository files; synthetic near-miss inputs are in-memory shell variables; no executable under test, no socket, no network, no live clock.

**Reachability — Classification: `red`.**

**Base observation.** At base `236d214f32ff0eb432106a4fd5a706d10918a521`: `LeanIn/Runtime/Net.lean:1119` defines `def race2` inside `namespace Pinned` (docstring and private `onOwnerLane` at `:1071–1148`); `LeanIn/Exe/TcpClient.lean` calls `Runtime.Pinned.race2` at `:1110`, `:1196`, `:1281`, advertises the `pinnedrace2` mode in the header at `:42–43`, defines race2 helpers at `:471–577`, defines `runPinnedRace2` at `:1064–1370`, and dispatches `pinnedrace2` in `main`; `tests/tcp-client-contract.md` has the `PRS2` section at `:471–561` and no `## Retired: PRS2` heading; `tests/tcp-client-contract.sh` carries `PRS2` usage at `:27`, the PRS2 detector/self-test/function at `:1597–1813`, and dispatch at `:2074`. The same-run positive controls already hold at base (`Pinned.spawn` is present in `LeanIn/Runtime/Net.lean`; `PRS1` is present in `tests/tcp-client-contract.sh`), as do the synthetic detector controls.

**Expected own-Then failure.** Running DC2 against an isolated copy of base `236d214f32ff0eb432106a4fd5a706d10918a521` with only these contract bytes added exits **1** from assertions 1–4, naming the positive absence hits (for example `race2` at `LeanIn/Runtime/Net.lean:1119` and the `LeanIn/Exe/TcpClient.lean` call sites/mode/runner lines, the `PRS2`/`prs2` hits in `tests/tcp-client-contract.sh`, and the missing retirement-reason content in `tests/tcp-client-contract.md`). Exit 2, a skip, a missing fixture or any failure before these assertions is not a valid red.

**Limits.**

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **Case-sensitive line scan.** Each absence assertion is a case-sensitive ERE line count under `LC_ALL=C`; the word-boundary pattern deliberately matches neither the benign `trace2_unowned_failure_adoption_witness` nor the uppercase `runPinnedRace2` (the separate deleted-names pattern covers that name), and a line matching a pattern counts once.
- **Fixture hygiene.** `tests/dogfood-census-contract.sh` is inside DC1's `tests/*.sh` scan scope; its DC2 patterns, tokens and synthetic near-miss strings are assembled from split quoted fragments so the script's own bytes carry none of them contiguously and contribute 0/0/0/0 to the DC1 markers.
- **Affirmative control.** The same-run positive symbol controls and synthetic near-miss controls gate the absence readings, so a broken or empty detector exits 2 rather than passing by finding nothing.

---

## DC3 — the migrated TcpClient programs carry machine-form declarations

**Actor.** The fixture script `tests/dogfood-census-contract.sh` invoked as scenario `DC3`, reading the repository source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC3` from the repository root under `LC_ALL=C`. The scenario is a pure text scan: it reads repository files, runs no executable, opens no socket, reads no clock, and reaches no network or external system. It reads only `LeanIn/Exe/TcpClient.lean`, `LeanIn/Test/Control.lean`, `LeanIn/Exe/DefuncEcho.lean`, and its own fixture files.

**Given.** The repository tree at the working revision, scanned under `LC_ALL=C` over `LeanIn/Exe/TcpClient.lean` for the migrated name set `exchange`, `v6Program`, `hostProgram`, `reportConnect`, `refusedProgram`, `deadlineProgram` and `closeSerialProgram`, with the four DC1 marker patterns and `grep -c` line-count detector.

**When.** The fixture evaluates the same-run affirmative and synthetic detector-validity controls first, then checks each migrated name's machine-form declaration, each migrated name's plain-def absence, and the per-file marker arm once.

**Then.**

1. **Machine declarations present with authored `private async def` form.** For each name in the seven-name set, the line count matching the case-sensitive ERE `^private[[:space:]]+async[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/TcpClient.lean` is **exactly 1**. All seven names are evaluated; a mismatch reports the name, found count, expected `1`, and any matching `path:line`.
2. **Old plain-def declarations for migrated names are absent.** For each name in the seven-name set, the line count matching `^private[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/TcpClient.lean` is **0**; any hit reports the name, found count, expected `0`, and the matching `path:line`.
3. **Retained CPS per-file marker arm remains pinned.** Using the same four DC1 marker patterns and `grep -c` line-count detector over `LeanIn/Exe/TcpClient.lean` under `LC_ALL=C`, the counts equal **M1 = 7, M2 = 5, M3a = 8, M3b = 4**. Any divergence names the marker class, found and expected count.

The fixture exits **0** only when assertions 1–3 and all same-run controls hold; exits **1** for any assertion 1–3 failure; exits **2** for usage/setup/read errors or any control failure. Same-run controls, evaluated before the assertions:

- **Async-definition detector positive control.** The same declaration detector over `LeanIn/Test/Control.lean` for `miTwoWrapperHost` must report at least one hit (`private async def miTwoWrapperHost` at `LeanIn/Test/Control.lean:13280`).
- **Plain-definition detector positive control.** The same plain-def detector over `LeanIn/Exe/TcpClient.lean` for retained `runTyped` must report at least one hit (`private def runTyped` at `LeanIn/Exe/TcpClient.lean:183`).
- **Marker detector controls for assertion 3.** The four marker patterns are the DC1 patterns, gated in the same run by the existing marker affirmative controls (`LeanIn/Test/Control.lean` M1 = 48 and `LeanIn/Exe/DefuncEcho.lean:113` M3a `cpsEcho`) plus synthetic near-miss controls: an octal-assembled `⟨fun` line is flagged by M1 while `fun k ctx =>` is unflagged; `a.step k ctx` is flagged by M2 while `a.stepX k ctx` is unflagged; `let x : LeanIn.Task.EAsync IO.Error Unit` is flagged by M3a while `Except LeanIn.Net.Error Unit` is unflagged; `let x : LeanIn.Task.Async Unit` is flagged by M3b while `async def x` is unflagged.
- **Declaration synthetic near-miss controls.** Synthetic `private async def exchange (u : Unit)` is flagged by the async-def detector for `exchange`; `private def exchange (label : String)` is unflagged by the async-def detector and flagged by the plain-def detector for `exchange`; `private async def exchange` is unflagged by the plain-def detector; `private def x : LeanIn.Task.EAsync` is flagged by the M3a marker detector while benign `let x : Except LeanIn.Net.Error Unit` is unflagged. All synthetic strings and marker patterns are assembled from split fragments/`printf` escapes so the fixture's own bytes carry none of the scanned literals contiguously.

**Why.** The machine-migration slice moves the bounded, unpinned `TcpClient` programs to compiled `async def` machines while preserving the retained CPS adapters and resident programs. Pinning both the authored machine declaration form and the absent plain-def form makes the migration durable and localizes any later reversion, while the per-file marker arm keeps the retained residue from drifting silently.

**Mock/fake shape.** None. Pure text scan over repository files; synthetic near-miss inputs are in-memory shell strings; no executable under test, no socket, no network, no live clock.

**Reachability — Classification: `red`.**

**Base observation.** At base `236d214f32ff0eb432106a4fd5a706d10918a521`, `LeanIn/Exe/TcpClient.lean` has plain `private def exchange` and `private def reportConnect` declarations (with `LeanIn.Task.EAsync` on the following signature line), and the `v6`, `host`, `refused`, `deadline` and `closeserial` mode programs are unnamed inline `do` bodies inside their `run*` wrappers. None of the seven names is declared `private async def`, and the plain-def detector finds `private def exchange` and `private def reportConnect`. At this base the per-file marker counts are M1 = 7, M2 = 5, M3a = 9, M3b = 4: the ninth M3a line is the race2-only `pinnedOwnerAsync` declaration that Slice 1 removes, so assertion 3 also diverges at base (found M3a = 9, expected 8). At pre-slice `3f65d846ef6edd1786c20e7823831bdb1f434d84` the counts are 7/5/8/4 and assertion 3 holds while assertions 1–2 remain red. The same-run controls hold at base (`private async def miTwoWrapperHost` in `LeanIn/Test/Control.lean`, `private def runTyped` in `LeanIn/Exe/TcpClient.lean`, and the marker controls).

**Expected own-Then failure.** Running DC3 against an isolated copy of base `236d214f32ff0eb432106a4fd5a706d10918a521` with only these contract bytes added exits **1** from DC3's own assertions: assertion 1 reports `found=0 expected=1` for all seven names, assertion 2 reports `found=1 expected=0` for `exchange` and `reportConnect` with the offending `path:line`, and assertion 3 reports marker M3a `found=9 expected=8` (the Slice 1 race2-retirement line removal is not present at base). At the Slice 2 pre-slice revision `3f65d846ef6edd1786c20e7823831bdb1f434d84`, assertion 3 holds at 7/5/8/4 and assertions 1–2 fail the same way. A setup error (exit 2), a skip, a missing file, or a failure before these assertions is not a valid red.

**Limits.**

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **Authored declaration form.** Assertions 1–2 are line-anchored case-sensitive EREs over `LeanIn/Exe/TcpClient.lean`; a declaration split across lines, indented, or written with a different modifier is not counted as the authored `private async def` form.
- **Retained residue arm.** Assertion 3 pins only the four marker line classes over `LeanIn/Exe/TcpClient.lean`; it does not re-derive semantic residue classification, which stays in the census reasons section.
- **Fixture hygiene.** `tests/dogfood-census-contract.sh` is inside DC1's `tests/*.sh` scan scope; its DC3 marker patterns, declarations and synthetic near-miss strings are assembled from split fragments/`printf` escapes so the script's own bytes carry none of the scanned literals contiguously and contribute 0/0/0/0 to the DC1 markers.
- **Affirmative control.** The same-run declaration, marker and synthetic near-miss controls gate the assertions, so a broken or empty detector exits 2 rather than passing by finding nothing.

---

## DC4 — the migrated StreamContract programs carry machine-form declarations

**Actor.** The fixture script `tests/dogfood-census-contract.sh` invoked as scenario `DC4`, reading the repository source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC4` from the repository root under `LC_ALL=C`. The scenario is a pure text scan: it reads repository files, runs no executable, opens no socket, reads no clock, and reaches no network or external system. It reads only `LeanIn/Exe/StreamContract.lean`, `LeanIn/Test/Control.lean`, `LeanIn/Exe/DefuncEcho.lean`, and its own fixture files.

**Given.** The repository tree at the working revision, scanned under `LC_ALL=C` over `LeanIn/Exe/StreamContract.lean` for the migrated name set `fakeCloseRefusedProgram`, `fakeProgram` and `runTcpProgram`, with the four DC1 marker patterns and `grep -c` line-count detector.

**When.** The fixture evaluates the same-run affirmative and synthetic detector-validity controls first, then checks each migrated name's machine-form declaration, each migrated name's plain-def absence, and the per-file marker arm once.

**Then.**

1. **Machine declarations present with authored `private async def` form.** For each name in the three-name set, the line count matching the case-sensitive ERE `^private[[:space:]]+async[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/StreamContract.lean` is **exactly 1**. All three names are evaluated; a mismatch reports the name, found count, expected `1`, and any matching `path:line`.
2. **Old plain-def declarations for migrated names are absent.** For each name in the three-name set, the line count matching `^private[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/StreamContract.lean` is **0**; any hit reports the name, found count, expected `0`, and the matching `path:line`.
3. **Retained CPS per-file marker arm remains pinned.** Using the same four DC1 marker patterns and `grep -c` line-count detector over `LeanIn/Exe/StreamContract.lean` under `LC_ALL=C`, the counts equal **M1 = 3, M2 = 3, M3a = 13, M3b = 1**. Any divergence names the marker class, found and expected count.

The fixture exits **0** only when assertions 1–3 and all same-run controls hold; exits **1** for any assertion 1–3 failure; exits **2** for usage/setup/read errors or any control failure. Same-run controls, evaluated before the assertions:

- **Async-definition detector positive control.** The same declaration detector over `LeanIn/Test/Control.lean` for `miTwoWrapperHost` must report at least one hit (`private async def miTwoWrapperHost` at `LeanIn/Test/Control.lean:13280`).
- **Plain-definition detector positive control.** The same plain-def detector over `LeanIn/Exe/StreamContract.lean` for retained `runTcpRecv` must report at least one hit (`private def runTcpRecv` at `LeanIn/Exe/StreamContract.lean:429`).
- **Marker detector controls for assertion 3.** The four marker patterns are the DC1 patterns, gated in the same run by the existing marker affirmative controls (`LeanIn/Test/Control.lean` M1 = 48 and `LeanIn/Exe/DefuncEcho.lean:113` M3a `cpsEcho`) plus synthetic near-miss controls: an octal-assembled `⟨fun` line is flagged by M1 while `fun k ctx =>` is unflagged; `a.step k ctx` is flagged by M2 while `a.stepX k ctx` is unflagged; `let x : LeanIn.Task.EAsync IO.Error Unit` is flagged by M3a while `Except LeanIn.Net.Error Unit` is unflagged; `let x : LeanIn.Task.Async Unit` is flagged by M3b while `async def x` is unflagged.
- **Declaration synthetic near-miss controls.** Synthetic `private async def runTcpProgram (u : Unit)` is flagged by the async-def detector for `runTcpProgram`; `private def runTcpProgram (port : UInt16)` is unflagged by the async-def detector and flagged by the plain-def detector for `runTcpProgram`; `private async def runTcpProgram` is unflagged by the plain-def detector; `let prog : LeanIn.Task.EAsync IO.Error Unit` is flagged by the M3a marker detector while benign `let prog : Except LeanIn.Net.Error Unit` is unflagged. All synthetic strings and marker patterns are assembled from split fragments/`printf` escapes so the fixture's own bytes carry none of the scanned literals contiguously.

**Why.** The machine-migration slice moves the bounded, unpinned `StreamContract` programs to compiled `async def` machines while preserving the retained CPS programs (`Fake.*`, the generic read/write helpers, the adapters, `runTcpRecv`, `pinnedProgram`/`runPinned` and `pipeProgram`/`runPipe`). Pinning both the authored machine declaration form and the absent plain-def form makes the migration durable and localizes any later reversion, while the per-file marker arm keeps the retained residue from drifting silently.

**Mock/fake shape.** None. Pure text scan over repository files; synthetic near-miss inputs are in-memory shell strings; no executable under test, no socket, no network, no live clock.

**Reachability — Classification: `red`.**

**Base observation.** At base `236d214f32ff0eb432106a4fd5a706d10918a521`, `LeanIn/Exe/StreamContract.lean` has no `private async def` declarations named `fakeCloseRefusedProgram`, `fakeProgram` or `runTcpProgram`; the `fake`, `fake-close-refused` and `tcp` programs are inline `let prog : LeanIn.Task.EAsync ...` programs inside `runFake`/`runTcp`, and the per-file marker counts are **M1 = 3, M2 = 3, M3a = 16, M3b = 1**. The plain-def detector finds none of the three names, so assertion 2 holds at base. At the Slice 3 pre-slice revision `05b21aec65097b80eb78705199b9f18b80303fb3`, `StreamContract.lean` is unchanged for this subject: markers remain M1 = 3, M2 = 3, M3a = 16, M3b = 1 and none of the three `private async def` declarations exists. The same-run controls hold at base (`private async def miTwoWrapperHost` in `LeanIn/Test/Control.lean`, `private def runTcpRecv` in `LeanIn/Exe/StreamContract.lean`, and the marker controls).

**Expected own-Then failure.** Running DC4 against an isolated copy of base `236d214f32ff0eb432106a4fd5a706d10918a521` and likewise at pre-slice `05b21aec65097b80eb78705199b9f18b80303fb3` with only these contract bytes added exits **1** from DC4's own assertions: assertion 1 reports `found=0 expected=1` for all three names, assertion 2 holds (`found=0 expected=0` for all three), and assertion 3 reports marker M3a `found=16 expected=13`. A setup error (exit 2), a skip, a missing file, or a failure before these assertions is not a valid red.

**Limits.**

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **Authored declaration form.** Assertions 1–2 are line-anchored case-sensitive EREs over `LeanIn/Exe/StreamContract.lean`; a declaration split across lines, indented, or written with a different modifier is not counted as the authored `private async def` form.
- **Retained residue arm.** Assertion 3 pins only the four marker line classes over `LeanIn/Exe/StreamContract.lean`; it does not re-derive semantic residue classification, which stays in the census reasons section.
- **Fixture hygiene.** `tests/dogfood-census-contract.sh` is inside DC1's `tests/*.sh` scan scope; its DC4 marker patterns, declarations and synthetic near-miss strings are assembled from split fragments/`printf` escapes so the script's own bytes carry none of the scanned literals contiguously and contribute 0/0/0/0 to the DC1 markers.
- **Affirmative control.** The same-run declaration, marker and synthetic near-miss controls gate the assertions, so a broken or empty detector exits 2 rather than passing by finding nothing.

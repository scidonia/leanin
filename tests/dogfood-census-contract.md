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
| M1 | 130 |
| M2 | 134 |
| M3a | 503 |
| M3b | 245 |

Sum of the four marker-line counts: 1012.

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

### Re-pin (2026-12-16) — M3C completion-callback additions

The completion-callback additions re-pinned the four totals on 2026-12-16, measured on base
`93842f38edf1c2c6e8eb16341ee243bf9ac43600` plus the M3C completion-callback work dated 2026-12-16.
Old → new values: M1 125 → 126, M2 106 → 114, M3a 483 → 484, M3b 227 → 228, sum 941 → 952. The old
totals remain recorded here as withdrawn rather than erased.

Two files in the measured scope add marker lines: `LeanIn/Test/Control.lean` and
`tests/machine-composition-contract.sh`. `LeanIn/Exe/Controls.lean` adds the `--machine-composition`
dispatch only and adds no marker lines; the Lean probes under `tests/machine-composition/` are outside
the scope (`tests/*.lean` matches top-level files only) and add none. The added marker lines are:

- M1 +1: `LeanIn/Test/Control.lean:12614` — the continuation lambda `⟨fun k ctx => do` in
  `def mcJoinAwait` (the driver-local public-API join-await helper used by both sides of the
  Process.reap-shaped pairing). Affirmative needle (b) moves from 42 to 43.
- M2 +8: the MC3 generated-dump detector and its self-control string literals in
  `tests/machine-composition-contract.sh` at `:644`, `:669`, `:733`, `:749`, `:756`, `:761`, `:768` and
  `:790`, each naming a generated `step` declaration or application in a pattern, canonical synthetic
  dump or near-miss string. These are shell string literals, not CPS source text, and join the known
  non-source M2 lines below.
- M3a +1: `LeanIn/Test/Control.lean:12671` — the signature line
  `(rec : McRecorder) : LeanIn.Task.EAsync McSessionError Unit := do` of the reference CPS declaration
  `def mcReapRef` (starting at `LeanIn/Test/Control.lean:12669`), the hand-written reference form paired
  against the compiled `callback reap` host.
- M3b +1: `LeanIn/Test/Control.lean:12613` — the declaration
  `def mcJoinAwait {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=`, the typed helper
  declaration that joins a `Task.Join` cell for the scripted reap effects.

The added reference CPS form `mcReapRef` is a genuine typed declaration, not an alias or spelling
distorted to avoid the census, and `mcJoinAwait` is a genuine typed `Task.Async` helper with its
continuation lambda. The detector, scope, affirmative needles, ported-file arms and known non-source M2
rules are unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — M3C MC7 callback-chain contract addition

The MC7 acyclic callback-to-callback contract addition re-pinned the M3a total on 2026-12-16, measured on
base `93842f38edf1c2c6e8eb16341ee243bf9ac43600` plus the M3C completion-callback and MC7 callback-chain
work dated 2026-12-16. Old → new values: M3a 484 → 485, sum 952 → 953; the old M3a and sum values remain
recorded here as withdrawn rather than erased. M1 (126), M2 (114) and M3b (228) were re-measured
unchanged, and affirmative needle (b) remains 43.

Only `LeanIn/Test/Control.lean` adds a marker line; the MC7 additions in `tests/machine-composition-contract.sh`
and `tests/machine-composition/mc-chain.lean` add none. The added M3a line is:

- M3a +1: `LeanIn/Test/Control.lean:12840` — the signature line
  `: LeanIn.Task.EAsync McSessionError Nat := do` of the reference CPS declaration `def mcChainRef`
  (starting at `LeanIn/Test/Control.lean:12838`), the hand-written reference form paired against the
  compiled `callback-chain` host.

The added reference CPS form `mcChainRef` is a genuine typed declaration, not an alias or spelling
distorted to avoid the census. The detector, scope, affirmative needles, ported-file arms and known
non-source M2 rules are unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — M3A native-abort contract addition

The M3A native compiled abort contract addition re-pinned the M2 total on 2026-12-16, measured on base
`d4c444a5146009633c4a577b19751f73612a0083` plus the M3A native-abort source and contract additions dated
2026-12-16. Old → new values: M2 114 → 123, sum 953 → 962; the old M2 and sum values remain recorded here as
withdrawn rather than erased. M1 (126), M3a (485) and M3b (228) were re-measured unchanged, and the
ported-file arms, affirmative needles and detector are unchanged and all still hold.

Only `tests/native-abort-contract.sh` adds marker lines; the source changes in `LeanIn/Async.lean`,
`LeanIn/Async/Op.lean` and `LeanIn/Async/Machine.lean` lie outside the measured scope. The nine added M2 lines
are shell text in that fixture, not CPS source programs:

- two `printf` diagnostic string literals at `tests/native-abort-contract.sh:707` and `:711` (NA1's messages
  naming a missing `spawnAwaitWithAbort`/`spawnWithAbort` call);
- seven lines in the NA1 detector's synthetic `#print` dump and near-miss heredoc at `:724`, `:742`, `:776`,
  `:805`, `:861`, `:895` and `:918` (the synthetic `def …step` headers, state-0 step applications and the
  near-miss replacement string).

Measured on 2026-12-16.

### Re-pin (2026-12-16) — M3I machine-inlining control additions

The M3I machine-inlining control additions re-pinned the M3a total on 2026-12-16, measured on base
`facf304dd455f583f7281aa921250d06cad8df0d` plus the M3I computed-inlining additions dated 2026-12-16. Old → new
values: M3a 501 → 503, sum 1010 → 1012; the old M3a and sum values remain recorded here as withdrawn
rather than erased. M1 (130), M2 (134) and M3b (245) were re-measured unchanged, and the ported-file
arms, affirmative needles and detector are unchanged and all still hold.

Only `LeanIn/Test/Control.lean` adds marker lines; `LeanIn/Exe/Controls.lean` adds the
`--machine-inlining` dispatch only and `LeanIn/Async.lean` lies outside the measured scope. The two
added M3a lines are the typed reference CPS declarations:

- M3a +1: `LeanIn/Test/Control.lean:13371` — the signature line
  `(rec : MiRecorder) : LeanIn.Task.EAsync McSessionError Unit := do` of `miReapRefBody`, the reference
  Process.reap-shaped sequence helper.
- M3a +1: `LeanIn/Test/Control.lean:13413` — the signature line
  `(rec : MiRecorder) : LeanIn.Task.EAsync McSessionError Unit := do` of `miTwoWrapperRef`, the
  hand-written two-wrapper reference CPS body.

The added reference CPS forms are genuine typed declarations, not aliases or spellings distorted to
avoid the census. Measured on 2026-12-16.

### Ported-file arms

The ported programs are fully machine-form, so their files carry no CPS markers; `HandlerService.lean` keeps its residue programs (`HS2`/`HS3`/`HS6`/`HS7` and the helpers they consume), so its arm is a pinned nonzero.

| file | M1 | M2 | M3a | M3b |
| --- | --- | --- | --- | --- |
| `LeanIn/Exe/AsyncFailure.lean` | 0 | 0 | 0 | 0 |
| `LeanIn/Exe/AsyncRelay.lean` | 0 | 0 | 0 | 0 |
| `LeanIn/Exe/HandlerService.lean` | 0 | 0 | 7 | 1 |

`HandlerService.lean`'s matching lines are `:47`, `:50`, `:66`, `:176`, `:235`, `:399`, `:434`: line `:47` carries both declarations (`liftA`), so it is one of the 7 M3a lines and the single M3b line; the remaining lines are the `liftIO`/`yield0` helpers (`:50`, `:66`) and the residue HS2/HS3/HS6/HS7 programs (`:176`, `:235`, `:399`, `:434`).

### Known non-source M2 lines

Twenty-five of the 134 M2 lines are not CPS source text and remain in the count under the as-is line rule:

- three comment lines: `LeanIn/Test/Control.lean:7555`, `tests/join-fast-path.sh:29`, `tests/stop-drain-contract.sh:3381`;
- thirteen shell string literals: `tests/stop-drain-contract.sh:3384`, `tests/stop-drain-contract.sh:3387`, `tests/vm-errors-contract.sh:486`, `tests/vm-errors-contract.sh:509`, `tests/vm-errors-contract.sh:519`, and the eight MC3 detector/self-control string literals in `tests/machine-composition-contract.sh:644`, `:669`, `:733`, `:749`, `:756`, `:761`, `:768`, `:790`;
- nine shell text lines in `tests/native-abort-contract.sh`: two `printf` diagnostic string literals at `:707` and `:711`, and seven lines in the NA1 detector's synthetic `#print` dump and near-miss heredoc at `:724`, `:742`, `:776`, `:805`, `:861`, `:895` and `:918`.

The source-only alternative (M2 = 131 excluding comments, or 109 excluding comments and string literals) was considered and rejected: comment- and string-aware exclusion is fragile in shell heredoc text, while the as-is rule is mechanical and byte-reproducible. Any edit touching those lines updates the expected count in the same commit as the edit.

### Affirmative needles

The same run and the same detector evaluate four affirmative needles, each of which must report at least one hit before the absence arms and totals are read, so a detector that matches nothing cannot pass:

- **(a) `cpsEcho` M3a declaration at `LeanIn/Exe/DefuncEcho.lean:113`.** `grep -nE ': (LeanIn\.)?Task\.EAsync' LeanIn/Exe/DefuncEcho.lean` reports line 113, the `partial def cpsEcho … : Task.EAsync IO.Error Unit := do` declaration. The fixture checks that line 113 matches M3a and names `cpsEcho`.
- **(b) M1 = 47 in `LeanIn/Test/Control.lean`.** `grep -c '⟨fun' LeanIn/Test/Control.lean` reports `47` (for example `:1735`).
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

**Given.** The repository tree, scanned under `LC_ALL=C` over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` with the four marker commands above. The affirmative needles and the twenty-five known non-source M2 lines are part of the tree as stated.

**When.** The fixture runs the detector once over the scope, sums the four per-marker line counts, evaluates the four affirmative needles with the same detector, and then reads the totals and the ported-file arms.

**Then.** The four totals equal their pinned values (`M1 = 130`, `M2 = 134`, `M3a = 503`, `M3b = 245`); `LeanIn/Exe/AsyncFailure.lean` and `LeanIn/Exe/AsyncRelay.lean` are zero for all four markers; `LeanIn/Exe/HandlerService.lean` has `M1 = 0`, `M2 = 0`, `M3a = 7`, `M3b = 1`; and all four affirmative needles report their stated hits. On any divergence the fixture exits 1 with its own message naming the marker class (or needle) and the count it found against the count it expected — it never just prints a count. It exits 0 only when every total, arm and needle matches.

**Why.** The census claims a complete end state for the internal CPS programs that fit the compiled machine form. A pinned count makes that claim durable: an unrecorded port, a reverted program, or an edit touching a counted line diverges from the contract and names itself in the failure instead of silently changing the residue.

## Reachability

**Classification: `new surface`.**

The intended boundary — a scenario pinning the internal CPS census count — is genuinely absent at base `16f1878` under any name. Equivalent-exposure check: no existing fixture under `tests/` greps the source tree for CPS markers at base `16f1878`; a search of `tests/*.sh` for source-tree marker scans finds only linker response-file exclusions, and no census fixture exists.

**Base observation.** The detector run at base `16f1878` observed the pre-port totals `M1 = 117`, `M2 = 102`, `M3a = 445`, `M3b = 221`. At base the ported files carried `AsyncFailure.lean` M3a = 1, `AsyncRelay.lean` M3a = 1, and `HandlerService.lean` M3a = 10, M3b = 1 (other markers zero in those three files). The base totals differ from the pinned post-port values by exactly those five ported M3a markers (AsyncFailure `1 → 0`, AsyncRelay `1 → 0`, HandlerService `10 → 7`); M1, M2 and M3b are unchanged between base and the pinned end state. The same base run finds the needles' markers, which is the affirmative control that the detector counts CPS lines it can find.

No pre-fix red is reconstructed: the contract is pinned green on the final bytes.

## Count is a contract

The expected totals, ported-file arms and needle counts are contract values, not snapshots. If a later correction or port moves a file or program out of the CPS column, or an edit touches any counted line (including one of the twenty-five known non-source M2 lines), the expected values in this file and in `tests/dogfood-census-contract.sh` are updated in the same commit as the change that moved it. The fixture script itself is under the `tests/*.sh` scope and contains no line matching any of the four marker detectors.

## Running

```sh
nix develop -c bash tests/dogfood-census-contract.sh DC1
```

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every total, ported-file arm and affirmative needle matches its pinned value |
| 1 | DC1's own Then failed: a marker total, a ported-file arm or a needle count diverged from its pinned value, reported as a message naming the marker class (or needle) with the found and expected values |
| 2 | setup failure: usage other than `DC1`, a missing or empty scope glob family, or the detector itself failing to read a file |

Exit 1 is the scenario's own assertion failure; exit 2 is never a check result.

## Limits

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **As-is line rule.** The count is line-based and deliberately mechanical: the twenty-five documented non-source M2 lines (three comments, twenty-two shell string literals and heredoc text lines) stay in the count, and a line carrying several occurrences of one marker counts once.
- **Marker lines, not semantic classification.** The detector counts the four syntactic marker lines; the census disposition of a program (ported, residue or expressible-but-kept) is recorded by the per-file arms and the pins, not inferred by the scan.
- **Affirmative control.** The four needles — `cpsEcho`, `Control.lean`'s M1 count, `AwaitControl.lean`'s typed declarations and the `multi-chunk-read-contract.sh` heredoc — run in the same invocation and gate the absence arms, so an empty or broken detector cannot pass by finding nothing.

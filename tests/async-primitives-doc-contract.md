# Async primitives documentation and campaign-record contract

This contract pins the documentation, awaitability rows, benchmark harness names and campaign
records for the async and executor primitives work. It is a pure shell text/file detector: it reads
files under the selected tree root, writes only private temporary snippets for same-run controls,
builds no Lean executable, reads no live clock, opens no socket and reaches no external service.

The fixture selects the tree root from `LEANIN_ROOT` when set, otherwise from its own path. It does
not change directory.

## AP9 — documentation and campaign-record observations

**Actor.** The fixture's pure text/file detector shell script.

**Boundary.** The selected tree root's files:

- `docs/design/21-async-executor-primitives.md`
- `docs/PERFORMANCE.md`
- `bench/results/async-primitives-0a295a9c66317cc1e21aa9dcf69091522dad7075.txt`
- `bench/results/campaign-0a295a9c66317cc1e21aa9dcf69091522dad7075.md`
- `docs/interface.md`
- `AGENTS.md`
- `bench/async-primitives.sh`
- `bench/async-primitives/ExistingBench.lean`
- `bench/async-primitives/NewPrimitivesBench.lean`

The decision history file `docs/decisions.md` is read as the affirmative/negative control for the
absence of a new decision entry. All nine listed files must exist and be readable; a missing or
unreadable required file is a setup error (exit `2`).

**Given.** A tree containing the nine required files, the decision history file, and the detector's
own synthetic controls. The design page names the implemented primitives, evaluated/rejected
decisions and limits. The PERFORMANCE campaign section is located by a top-level heading matching
(case-insensitively) `^## [0-9]+\. .*async.*executor.*primitives` and runs to the next `^## `
heading. The raw campaign file contains only blank lines and `bench|protocol=1|...` records. The
interface rows name the required fully qualified symbols with an awaitability class.

**When.** Run `bash tests/async-primitives-doc-contract.sh AP9`. With `LEANIN_ROOT=<tree>` the same
fixture bytes inspect that tree instead; the fixture reports the root it used on stderr.

**Then.** Every detector group holds and the fixture prints exactly one AP9 record line:

```
record:asyncprimitivesdoc|case=AP9|files=9|designPrimitives=ok|designDecisions=ok|designLimits=ok|performanceHeading=ok|performanceProvenance=ok|performanceArms=ok|performanceLimits=ok|rawRecords=48|rawGrammar=ok|rawCommit=ok|sidecar=ok|interfaceRows=25|agents=ok|benchScript=ok|noNewDEntry=ok|affirmative=yes|nearMiss=rejected
```

The detector requires:

1. **Files.** All nine required paths exist and are readable, so `files=9`.
2. **Design primitives.** The design page contains, case-insensitive over whitespace-normalized
   text, `Slot`, `AwaitSlot`, `StreamMailbox`, `InlineStart`, `startInlineWithCancel`,
   `submitContinuation`, `spawnBlockingDirect`, `Drain.Ticket.settle`, `waitFinished`,
   `waitCarriers`, `takeFor`, `attemptPinned` and `popInject`.
3. **Design decisions.** The design page contains `PinnedConn`, `Task.Cancel`, `spawnShared`,
   `spawnBlockingE`, `ParkedLane`, `owner-lane batching`, `gettid`, `rejected`, `deferred`, `custom`
   and `unsupported`.
4. **Limits.** The design page and the PERFORMANCE campaign section each contain the literal phrases
   `no general scheduler/progress proof claim`, `no integrated serve-route claim`,
   `AwaitSlot throughput is omitted`, `bounded native idle-wait polling` and `5 ms cap`, plus
   `beginStopAndDrainRehomeDeliveries`, `per-submit`, `not wired into routes`, `idleWaitMs`,
   `drainAfterStop`, `generation-scoped`, `accepted-vs-cancel`, `not deterministically forced` and
   `owner-poll condvar`. The literal phrases are matched case-sensitively over normalized prose
   whitespace; identifier and prose tokens use the case-insensitive literal matcher.
5. **PERFORMANCE heading and provenance.** Within the campaign section are the full commit
   `0a295a9c66317cc1e21aa9dcf69091522dad7075`, a `2026-MM-DD` date token, host
   `Ryzen 9 7950X3D`, kernel `6.18.68`, pinning `0-31`, command anchors
   `bench/async-primitives.sh`, `--scenario all` and `--repeat 3` (or the documented
   `--repeats 3` alias), the raw and sidecar repo-relative paths, and a `load` provenance token.
   Numeric metric values are accepted as reported; no ratio or threshold is asserted.
6. **PERFORMANCE arms and limits.** The section names `drain-settle`, `blocking-submit`,
   `wait-finished`, `run-carriers`, `take-empty`, `slot-lifecycle`, `inline-spawn`,
   `blocking-direct`, `stream-mailbox`, `slot`, `join`, `inline`, `spawn-await`, `direct`, `spawn`,
   `mailbox` and `mpsc`, plus the noisy `take-empty` limit and the limit anchors above.
7. **Raw campaign file.** Blank lines are ignored; every nonblank line is a valid
   `bench|protocol=1|...` record. The required fields appear in exact order: `protocol`, `repeat`,
   `scenario`, `mode`, `iterations`, `wallNs`, `nsPerOp`, `processWallMs`, `processCpuUserMs`,
   `processCpuSysMs`, `processCpuMs`, `cores`, `pinning`, `commit`, `kernel`, `cpuPlatform`,
   `loadBefore` and `loadAfter`. Only optional `key=value` fields (including `arm`) follow
   `loadAfter`; keys are unique and values nonempty. Nonblank record count is 48, numeric required
   fields are decimal, and every line's commit begins with `0a295a9`. A nonblank non-record or
   malformed/reordered record is a setup error (exit `2`).
8. **Sidecar.** The campaign sidecar carries the full commit, a `2026-MM-DD` date token, host,
   kernel, pinning, script command with `--scenario all` and `--repeat 3` (or the documented alias),
   raw path, `load`, bounded arm tokens, noisy `take-empty` limit and the existing sidecar
   provenance/limits anchors (`no general scheduler/progress proof claim`,
   `no integrated serve-route claim`, `AwaitSlot throughput is omitted`,
   `beginStopAndDrainRehomeDeliveries`, `per-submit` and `not wired into routes`). The expanded
   bounded-wait and race-limit anchors in item 4 apply to the design page and PERFORMANCE campaign
   section.
9. **Interface rows.** Each of the 25 required symbols appears in `docs/interface.md` on a line
   that also names an awaitability class (`task-op`, `io`, `plumbing`, `driver`, `machine-op` or
   `pure`, case-insensitive). The distinct matched count is `25`. The required symbols are
   `LeanIn.Task.Slot.new`, `LeanIn.Task.Slot.complete`, `LeanIn.Task.Slot.value?`,
   `LeanIn.Task.Slot.reset`, `LeanIn.Task.Slot.await`, `LeanIn.Runtime.AwaitSlot.new`,
   `LeanIn.Runtime.AwaitSlot.start`, `LeanIn.Runtime.startInline`,
   `LeanIn.Runtime.startInlineWithCancel`, `LeanIn.Runtime.BlockingPool.submitContinuation`,
   `LeanIn.Runtime.spawnBlockingDirect`, `LeanIn.Runtime.StreamMailbox.new`,
   `LeanIn.Runtime.StreamMailbox.attachOwner`, `LeanIn.Runtime.StreamMailbox.trySubmit`,
   `LeanIn.Runtime.StreamMailbox.submit`, `LeanIn.Runtime.StreamMailbox.awaitOwner`,
   `LeanIn.Runtime.StreamMailbox.takeBatch`, `LeanIn.Runtime.StreamMailbox.settle`,
   `LeanIn.Runtime.StreamMailbox.sealData`, `LeanIn.Runtime.StreamMailbox.close`,
   `LeanIn.Runtime.StreamMailbox.cancel`, `LeanIn.Runtime.StreamMailbox.destroy`,
   `LeanIn.Runtime.StreamMailbox.Ticket.await`, `LeanIn.Runtime.StreamMailbox.Ticket.value?` and
   `LeanIn.Runtime.StreamMailbox.Job.complete`.
10. **AGENTS anchors.** `AGENTS.md` contains `tests/async-wait-contract.sh`,
    `tests/await-slot-contract.sh`, `tests/inline-start-contract.sh`,
    `tests/direct-blocking-contract.sh`, `tests/stream-mailbox-contract.sh`,
    `tests/async-primitives-doc-contract.sh` and `bench/async-primitives.sh`.
11. **Bench script and driver names.** `bench/async-primitives.sh` names the bounded scenario/arm
    tokens, documents the optional `arm`, and references `ExistingBench.lean` and
    `NewPrimitivesBench.lean`; both driver files exist. The design page names `ExistingBench` and
    `NewPrimitivesBench`, and the PERFORMANCE section and sidecar name the `.lean` driver paths.
    No required file contains the stale token `NewBench.lean`.
12. **Decision history.** `docs/decisions.md` contains `D40`, `D41`, `D42` and `D43`, permits
    `D41`, `D42` and `D43` as register entries, and contains no `D44` or higher entry.

**Same-run controls.** The fixture self-tests the AP9 and BASE record parsers (canonical records
accepted, missing/reordered/duplicated/empty/extra/malformed near misses rejected; a self-test
failure exits `2`). On the same checker functions it accepts synthetic affirmative snippets
containing every required anchor, a valid `bench|protocol=1|...` record with an optional `arm`,
and decision-history snippets for `D40` plus `D41` plus `D42` plus `D43` (`affirmative=yes`).
It rejects synthetic near misses missing a design primitive, limit anchor or PERFORMANCE
provenance/command anchor, an interface row or its awaitability class, a malformed or reordered raw
record, a `D40`-only decision history missing `D41`, a `D44` decision entry after `D43`, a decision
snippet missing `D40`, a sidecar or AGENTS anchor, a bench-script driver name, and a stale
`NewBench.lean` token (`nearMiss=rejected`). A control that does not hold is a setup
error (exit `2`).

**Record.** Exactly one record line is printed on stdout with the fields above in order, no trailing
`|`, and no `|`, whitespace or empty value inside any field. Diagnostics are on stderr. A missing,
extra, repeated, reordered or malformed field in the observed record is a setup error (exit `2`). A
mismatch between the well-formed observed record and the expected record is an assertion failure
(exit `1`).

**Reachability.** New surface at the nominated base `260dfda1988fcfa342b0ff178bab494389675663`; the
BASE selector records the base absence observation below, and the approved AP9 contract is pinned
green on the final bytes. No reconstructed cut or waiver is staged.

**Base observation.** On an isolated extraction of base commit
`260dfda1988fcfa342b0ff178bab494389675663`, `LEANIN_ROOT=<base-tree> bash
tests/async-primitives-doc-contract.sh BASE` prints:

```
record:asyncprimitivesdocbase|case=BASE|absentFiles=6|absentInterfaceRows=25|absentPerformanceHeading=yes|absentAgentsAnchors=7|controlFilesPresent=3|controlInterfaceRowPresent=yes|controlPerformanceHeadingPresent=yes|controlD40Present=yes
```

and exits `0`. The six new files (design page, bench script, both drivers, raw result and sidecar)
are absent; all 25 new interface symbols are absent from `docs/interface.md`; no PERFORMANCE heading
matches the async/executor primitives regex; and all seven AGENTS anchors are absent. The same-run
controls on base-existing files hold: `docs/PERFORMANCE.md`, `docs/interface.md` and `AGENTS.md` are
present; the existing row `LeanIn.Runtime.Drain.Ticket.settle` with `task-op` is present; an
existing PERFORMANCE section heading is present; and `D40` is present in `docs/decisions.md`.

Equivalent exposure: base already has PERFORMANCE sections for other campaigns and existing
interface rows for existing operations, and other bounded benchmark drivers, but no async-executor
design page, no `bench/async-primitives.sh` campaign files and none of the 25 new interface symbols
exists under another name. The intended boundary is genuinely absent, not a defect or a missing
prerequisite.

**Limits.** Static text detection cannot prove runtime behavior (covered by the behavior contracts
for AP1–AP8 and existing contracts) or numeric benchmark validity (the raw records and campaign
sidecar are reviewed as reported). Metric values, medians, ratios and load values are allowed as
reported and are not asserted or normalized beyond presence and parser validity. If the docs or
campaign are revised, the expected observation changes with them. No timing, threshold,
scheduler/progress proof claim or integrated serve-route claim is asserted.

## BASE — absence observation on the nominated base

**Actor.** The same fixture's pure text/file detector shell script.

**Boundary.** The selected tree root (`LEANIN_ROOT`) for the six new files, the 25 interface
symbols, the PERFORMANCE heading and the seven AGENTS anchors, plus the base-existing control files
`docs/PERFORMANCE.md`, `docs/interface.md`, `AGENTS.md` and `docs/decisions.md`.

**When.** Run `LEANIN_ROOT=<base-tree> bash tests/async-primitives-doc-contract.sh BASE`.

**Then.** The fixture prints the BASE record above and exits `0` when the six absence counts and
the base-existing controls hold. A well-formed observation whose absence count or heading/anchor
flags differ from the expected new-surface observation exits `1`. A missing base control file, a
missing existing control row/section/D40, a parser self-test failure or an unknown selector exits
`2`.

**Record.** Exactly one BASE record line with these fields in order: `case=BASE`, `absentFiles`,
`absentInterfaceRows`, `absentPerformanceHeading`, `absentAgentsAnchors`, `controlFilesPresent`,
`controlInterfaceRowPresent`, `controlPerformanceHeadingPresent`, `controlD40Present`.

**Paths.**

- `tests/async-primitives-doc-contract.md`
- `tests/async-primitives-doc-contract.sh`

**Command.**

```sh
bash tests/async-primitives-doc-contract.sh AP9
```

The fixture is pure shell and needs no build. To inspect another tree with the same bytes:

```sh
LEANIN_ROOT=<base-tree> bash tests/async-primitives-doc-contract.sh BASE
```

**Exit codes.**

| status | meaning |
| ------ | ------- |
| 0 | the well-formed observation matches the expected AP9 or BASE record and all same-run controls hold |
| 1 | a well-formed observation failed its assertion (AP9 record mismatch or BASE absence mismatch) |
| 2 | a setup condition before the assertion: unknown selector, absent root or required/control file, malformed raw record, failed parser self-test or detector control, or malformed observation record |

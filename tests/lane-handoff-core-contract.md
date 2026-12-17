# The lane-handoff common core — wake routing, common conventions, native slots, and compatibility

This contract pins the public promises of `LeanIn.Runtime.LaneHandoff.Core` and its native slot support in
`c/lane_handoff_common.c`. The common core provides a `WakeTarget` route abstraction for a foreign-safe owner
push with a captured shared fallback, queue-neutral offer/take/close/backpressure result conventions, and a
fixed-capacity native slot table whose borrowed and owned publication paths preserve marking, reference
ownership, refusal hand-back, take/clear, close/destroy tombstoning, and residual reference release. It also
keeps existing `ParkedLane.Home` and `Task.Sync.Channel` behavior importable and unchanged alongside the new
module and native archive.

Every scenario acts at a public boundary. C1 and C2 compile and run a temporary Lean caller importing
`LeanIn.Runtime.LaneHandoff.Core`. C3 and C4 compile the same public module together with a temporary native
probe payload class generated under the fixture's temporary directory; the probe observes only a payload's own
MT flag, reference count, tag, and finalizer count, never a `SlotTable` internal. C5 imports both
`LeanIn.Runtime.LaneHandoff.Core` and `LeanIn.Runtime.Net` and exercises public `ParkedLane.Home` and
`Task.Sync.Channel` operations. No scenario reads source text, a private field, or a native slot address, and no
scenario reaches a network service, a language model, or a live clock.

## Command

Run one scenario from the repository root through the development shell:

```bash
nix develop -c bash tests/lane-handoff-core-contract.sh C1
nix develop -c bash tests/lane-handoff-core-contract.sh C2
nix develop -c bash tests/lane-handoff-core-contract.sh C3
nix develop -c bash tests/lane-handoff-core-contract.sh C4
nix develop -c bash tests/lane-handoff-core-contract.sh C5
```

The setup step builds `LeanIn:static`, `netuv`, and `lane_handoff_common` with the build watchdog. The fixture
compiles each temporary Lean caller with `lake env lean --stdin -c` and links it with

```text
lake env leanc -o <exe> <caller.c> [probe.o] -L .lake/build/lib -lleanin_LeanIn -llane_handoff_common -lnetuv -luv
```

The temporary Lean caller, the temporary native probe source and object, and every log live under a `mktemp -d`
directory removed on exit; no tracked file is written outside the two contract files. C3 and C4 compile the
probe with `cc -c -O2 -I"$(lean --print-prefix)/include"` and link its object into the temporary caller. Each
invocation runs one caller once and does not run the wider suite.

### Base absence observation

When `LeanIn/Runtime/LaneHandoff/Core.lean` or `c/lane_handoff_common.c` is absent — for example on the base
revision in an isolated throwaway copy — the fixture runs its base absence observation instead of a scenario.
The selector `base` is accepted for this mode; any valid scenario selector also keeps the observation mode when
the candidate sources are absent. The fixture builds `LeanIn:static` and `netuv`, runs the compile and file
detectors described in each scenario's base-observation roles, prints the separate `lhc|role=...` records, and
exits `3`. A check that the candidate sources are present but report absent, or that the existing-module control
fails, is a setup failure (exit `2`), never a scenario result. In an archive copy without `.git`, set
`LHC_BASE_COMMIT` to the revision being observed; otherwise the fixture reads `git rev-parse HEAD`.

The fixture never stages a cut or manufactures a failure. An absent boundary is reported by the base absence
observation and its contract is accepted only when the same contract runs green on the final bytes.

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds |
| `1` | the selected scenario's own `Then` relation does not hold |
| `2` | a setup failure before the scenario's `Then`: the library, archive, caller, or probe did not build, compile, or link; the caller exited nonzero; a record is absent, repeated, or malformed; a staged premise or same-run positive control did not hold; or the watchdog expired |
| `3` | the base absence observation ran on a tree whose candidate sources are absent: the absence-evidence record and the detector-validity control record are printed, and no scenario assertion is reported |

Exit `2` is never a check result: the run did not reach the scenario's own `Then`. A compile, link, run,
watchdog, or positive-control failure is named as a setup failure and never reported as an assertion failure.
Exit `3` is the base absence observation, not a scenario red and not a setup failure.

## Records and parsing

Each scenario caller prints one `lhc|scenario=<id>|...|done=1` line. The shell parses the record strictly: a
missing, repeated, empty, or non-decimal field, or a field order other than the scenario's declared shape, is a
setup failure (exit `2`). Compared values are bound to their named record fields; where an outcome is relational
the shell compares the two named fields or parses a positional sequence rather than checking token presence.
Same-run positive controls are checked before the relations that depend on them, including a payload's MT flag
before and after publication, a payload finalizer count before and after a release, and the existing
`ParkedLane.Home`/`Task.Sync.Channel` smoke in C5.

## Base-observation roles

The base observation runs the same detectors in two separately named roles, plus the equivalent-exposure check:

- **Absence evidence (role 1).** The compile detector (`lake env lean --stdin -c` on a temporary caller
  containing `import LeanIn.Runtime.LaneHandoff.Core`) is refused because the module is absent; the file
  detector finds `LeanIn/Runtime/LaneHandoff/Core.lean` and `c/lane_handoff_common.c` absent; `grep` over
  `LeanIn/` and `c/` finds zero matches for `WakeTarget`, `SlotTable`, and `np_lane_slot_`; and `lakefile.lean`
  has no `lane_handoff_common` target.
- **Detector-validity control (role 2).** The same compile detector compiles a temporary caller importing
  `LeanIn.Runtime.PinnedCell` and `LeanIn.Runtime.AtomicUInt64` successfully; the same file detector finds
  `PinnedCell`/`np_pinned_cell_` and `AtomicUInt64`/`np_atomic_u64_` in the base tree. This establishes that the
  detector distinguishes an absent module and identifier set from a present one.
- **Equivalent exposure under another name.** At the base revision `Task.Ctx.ownerWake`/`Ctx.ownerWake?` provides
  a recorded-owner route table but no reusable wake-target type with a refusal-fallback convention;
  `ParkedLane.OfferResult` and `Task.Sync.RecvResult`/`SendResult` are mailbox/channel-specific rather than
  shared queue-neutral conventions, and no `ClosePhase` exists; `AtomicUInt64` is one atomic word with no
  payload; and `PinnedCell` is a two-FIFO private lane with a mutex rather than a policy-neutral fixed slot
  table. No base surface provides borrowed/owned slot publication with refusal hand-back, per-slot take/clear,
  slot-state counts, or the `WakeTarget`/`ClosePhase`/`PublishOutcome` conventions, so no equivalent exposure
  exists under another name.
- **Probe-validity control.** The fixture builds the base `pinned_cell` extern target, compiles the temporary
  probe object, links a temporary caller through the Lean runtime, and reads a probe payload's tag `777`, MT flag
  `0`, reference count `1`, and finalizer count `0` before its drop and `1` after it (`role=probe-validity-control`).
- **Existing-behavior control.** The fixture compiles, links, and runs the exact `ParkedLane.Home` and
  `Task.Sync.Channel` smoke on the base tree and requires the same `offered`/`closed` and
  `sent`/`value 5`/`empty`/`closed`/`closed` outcomes (`role=existing-behavior-control`).

### C1 — Wake target routes to the recorded owner and falls back exactly once on refusal

**Actor.** A LeanIn client holding a `Task.Ctx` with a recorded owner route for worker 5 and fake owner-push and
shared-fallback closures; no scheduler or executor is started.

**Boundary.** Public `LeanIn.Runtime.LaneHandoff.WakeTarget` (`ofCtx`, `owner`, `shared`, `deliver`, and its
public fields) and `WakeOutcome` in `LeanIn.Runtime.LaneHandoff.Core`, exercised by a temporary Lean caller.

**Given.** A `Task.Ctx` constructed with `Task.Cancel.new`, `worker := 5`, `workerKnown := true`, an `ownerWake`
table, and a `resumeShared` fallback; the fake owner-push closure records the target worker index and the item it
was given and answers `accepted` or `refused` as the case requires; the fake fallback closure records the item it
was given. Each delivered item is a `Task.Item` whose own action appends the id it captured to a caller-owned
list, so firing a routed item reports that item's identity rather than a count the harness writes on its behalf.
A `Task.Ctx.unbound` context and `WakeTarget.shared` exercise the no-owner and shared routes.

**When.** In one caller run, five independent deliveries each create their own route log, item, and observed-id
list and call `WakeTarget.deliver` once:

1. `WakeTarget.ofCtx` on the context whose recorded worker is 5, with the fake owner push answering `accepted`,
   for item id `101`.
1. `WakeTarget.ofCtx` on the same context shape with the fake owner push answering `refused`, for item id `102`.
1. `WakeTarget.ofCtx` on `Ctx.unbound` with the fallback closure, for item id `103`.
1. `WakeTarget.shared` with the fallback closure, for item id `104`.
1. `WakeTarget.owner` with an accepting fake owner push and the fallback closure, for item id `105`.

After each delivery the caller fires the item(s) recorded on the owner route and on the fallback route through
`Task.Item.fire`, reading the ids each recorded item's own action emitted.

**Then.** Each delivery binds its own outcome, route counts, recorded worker index, and the fired ids of the
items it routed:

- Accepted owner route: outcome `ownerAccepted`, owner call count `1` for worker `5`, fallback call count `0`, the
  owner-recorded item fires id `101` equal to the delivered id `101`, and the fallback route has no fired id.
- Refused owner route: outcome `fallbackPushed`, owner call count `1` for worker `5`, fallback call count `1`, and
  both the owner-recorded item and the fallback-recorded item fire id `102`, the very same delivered item id.
- No-owner context (`Ctx.unbound`): outcome `fallbackPushed`, owner call count `0`, fallback call count `1`, the
  fallback-recorded item fires id `103` equal to the delivered id, and no owner-fired id.
- `WakeTarget.shared`: outcome `fallbackPushed`, owner call count `0`, fallback call count `1`, the
  fallback-recorded item fires id `104` equal to the delivered id, and no owner-fired id.
- `WakeTarget.owner` with an accepting push: outcome `ownerAccepted`, owner call count `1` for recorded worker
  `5`, fallback call count `0`, the owner-recorded item fires id `105` equal to the delivered id, and no
  fallback-fired id.

Each owner and fallback call count is bound to its own named field, and each fired-id sequence is compared
positionally with the delivered id field. A fallback invoked zero or two times on refusal, a silent drop, or a
routed item other than the delivered item fails the `Then`.

**Why.** A wake delivery must either land on the recorded owner lane once or fall back once to the shared route
with the same item; a refusal must never silently drop the wake, and a context with no owner must use the
fallback.

**Expected record.**

```text
lhc|scenario=C1|ofCtxAcceptedOutcome=ownerAccepted|ofCtxAcceptedOwnerCount=1|ofCtxAcceptedOwnerWorker=5|ofCtxAcceptedFallbackCount=0|ofCtxAcceptedDeliveredId=101|ofCtxAcceptedOwnerFired=101|ofCtxAcceptedFallbackFired=none|ofCtxRefusedOutcome=fallbackPushed|ofCtxRefusedOwnerCount=1|ofCtxRefusedOwnerWorker=5|ofCtxRefusedFallbackCount=1|ofCtxRefusedDeliveredId=102|ofCtxRefusedOwnerFired=102|ofCtxRefusedFallbackFired=102|noOwnerOutcome=fallbackPushed|noOwnerOwnerCount=0|noOwnerFallbackCount=1|noOwnerDeliveredId=103|noOwnerOwnerFired=none|noOwnerFallbackFired=103|sharedOutcome=fallbackPushed|sharedOwnerCount=0|sharedFallbackCount=1|sharedDeliveredId=104|sharedOwnerFired=none|sharedFallbackFired=104|directOwnerOutcome=ownerAccepted|directOwnerOwnerCount=1|directOwnerFallbackCount=0|directOwnerOwnerWorker=5|directOwnerDeliveredId=105|directOwnerOwnerFired=105|directOwnerFallbackFired=none|done=1
```

**Base-observation roles.** Absence evidence (role 1) is the compile detector refusing
`import LeanIn.Runtime.LaneHandoff.Core`, the candidate sources absent, zero matches for `WakeTarget`,
`SlotTable`, and `np_lane_slot_`, and no `lane_handoff_common` target. Detector-validity control (role 2) is
the same compile detector accepting `import LeanIn.Runtime.PinnedCell` and `import LeanIn.Runtime.AtomicUInt64`
and the same file detector finding their existing identifiers. Equivalent exposure: `Ctx.ownerWake?` exists as a
recorded-owner route table but exposes no `WakeTarget`, `deliver`, or `WakeOutcome`.

### C2 — Common offer/take/close/backpressure conventions classify every value as stated

**Actor.** A compiled Lean consumer of `LeanIn.Runtime.LaneHandoff.Core`.

**Boundary.** Public `OfferOutcome`, `TakeOutcome`, `ClosePhase`, and `PublishOutcome` constructors and their
predicate helpers (`isAccepted`, `isRefused`, `isItem`, `isClosed`, `acceptsOffer`, `allowsDrain`, `isTerminal`,
`isPublished`, `keepsCallerReference`).

**Given.** No mock or external state: the caller constructs values of each public inductive and classifies them
with exhaustive `match` expressions that have no wildcard branch.

**When.** The temporary Lean caller compiles against `LeanIn.Runtime.LaneHandoff.Core` and evaluates each
constructor value through its exhaustive classifier and its predicate helpers, for every value of each
inductive: `OfferOutcome` `.accepted`, `.full`, `.closed`; `TakeOutcome Nat` `.item 7`, `.empty`, `.closed`;
`ClosePhase` `.open`, `.closing`, `.closed`; `PublishOutcome` `.published`, `.occupied`, `.closed`,
`.outOfRange`.

**Then.** Every constructor is reachable and classified as its own constructor; the predicates partition the
values exactly as declared:

- `OfferOutcome`: `isAccepted` is `1` only for `.accepted`; `isRefused` is `1` for `.full` and `.closed` and `0`
  for `.accepted`.
- `TakeOutcome`: `isItem` is `1` only for `.item 7` (whose bound value is `7`); `isClosed` is `1` only for
  `.closed`; `.empty` has both `0`.
- `ClosePhase`: `acceptsOffer` is `1` only for `.open`; `allowsDrain` is `1` for `.open` and `.closing`;
  `isTerminal` is `1` only for `.closed`.
- `PublishOutcome`: `isPublished` is `1` only for `.published`; `keepsCallerReference` is `1` exactly for
  `.occupied`, `.closed`, and `.outOfRange` and `0` for `.published`.

**Why.** Queue-neutral result and close-phase conventions are shared by both queue shapes; every constructor and
predicate must classify exactly its value so a caller's refusal, drain, or close branch cannot be misread.

**Expected record.**

```text
lhc|scenario=C2|offerAcceptedClass=accepted|offerAcceptedIsAccepted=1|offerAcceptedIsRefused=0|offerFullClass=full|offerFullIsAccepted=0|offerFullIsRefused=1|offerClosedClass=closed|offerClosedIsAccepted=0|offerClosedIsRefused=1|takeItemClass=item|takeItemIsItem=1|takeItemValue=7|takeItemIsClosed=0|takeEmptyClass=empty|takeEmptyIsItem=0|takeEmptyIsClosed=0|takeClosedClass=closed|takeClosedIsItem=0|takeClosedIsClosed=1|closeOpenClass=open|closeOpenAcceptsOffer=1|closeOpenAllowsDrain=1|closeOpenIsTerminal=0|closeClosingClass=closing|closeClosingAcceptsOffer=0|closeClosingAllowsDrain=1|closeClosingIsTerminal=0|closeClosedClass=closed|closeClosedAcceptsOffer=0|closeClosedAllowsDrain=0|closeClosedIsTerminal=1|publishPublishedClass=published|publishPublishedIsPublished=1|publishPublishedKeepsCallerReference=0|publishOccupiedClass=occupied|publishOccupiedIsPublished=0|publishOccupiedKeepsCallerReference=1|publishClosedClass=closed|publishClosedIsPublished=0|publishClosedKeepsCallerReference=1|publishOutOfRangeClass=outOfRange|publishOutOfRangeIsPublished=0|publishOutOfRangeKeepsCallerReference=1|done=1
```

**Base-observation roles.** The same absence evidence and detector-validity control as C1. Equivalent exposure:
`ParkedLane.OfferResult` and `Task.Sync.SendResult`/`RecvResult` are mailbox/channel-specific results, and at
the base revision there is no shared `ClosePhase`, `TakeOutcome`, or `PublishOutcome`.

### C3 — Native slot publication retains and marks before publication, moves on take, and hands back owned refusals

**Actor.** A LeanIn caller holding a `SlotTable` and counted probe payloads created by the temporary native
probe payload class.

**Boundary.** Public `SlotTable` (`new`, `capacity`, `tryPublish`, `tryPublishOwned`, `tryTake`, `clear`,
`readyCount`, `emptyCount`, `isClosed`, `isDestroyed`) and the probe payload's own tag, MT flag, reference count,
and finalizer count. No `SlotTable` internal state is read.

**Given.** The temporary probe class under `$tmp` registers an external class with a counted finalizer, a
non-null empty `foreach`, and readers for a payload's tag, `lean_is_mt` state, `lean_internal_get_rc` count, and
the finalizer total. Each fresh probe payload is single-threaded and has reference count `1`. A control payload
is created and dropped once to calibrate the tag, MT, reference-count, and finalizer readers in the same run.

**When.** In one caller run with `--probe` linked:

1. A fresh `SlotTable.new 3` reads `capacity`, `readyCount`, `emptyCount`, `isClosed`, and `isDestroyed`.
1. The control payload is created, its tag and MT flag are read, and it is dropped; the finalizer count is read
   before and after.
1. A borrowed payload (tag `10`) is published to slot `0` with `tryPublish`; its MT flag and reference count are
   read before and after the call, its tag is read, and the caller then drops its own reference.
1. A second borrowed payload (tag `20`) is published to occupied slot `0` with `tryPublish`; its MT flag,
   reference count, and tag are read before and after the refusal, and the caller drops it.
1. A borrowed payload (tag `30`) is published to out-of-range slot `99` with `tryPublish`; its MT flag,
   reference count, and tag are read before and after the refusal, and the caller drops it.
1. Slot `0` is taken with `tryTake`; the moved item's tag, MT flag, and reference count are read, and it is
   dropped.
1. `clear` is called on empty slot `0` and on out-of-range slot `99`.
1. A fresh payload (tag `40`) is published to free slot `1` with `tryPublishOwned`; the outcome is read, then
   slot `1` is taken with `tryTake` and the moved item's tag, MT flag, and reference count are read and it is
   dropped.
1. A borrowed payload (tag `50`) is published to slot `2` and the caller's reference is dropped so only the
   slot reference remains.
1. An owned payload (tag `60`) is published to occupied slot `2` with `tryPublishOwned`; the refusal value's
   tag, MT flag, and reference count are read, and it is dropped.
1. An owned payload (tag `70`) is published to out-of-range slot `99` with `tryPublishOwned`; the refusal
   value's tag, MT flag, and reference count are read, and it is dropped.
1. A fresh `SlotTable.new 1` is closed with `close`; an owned payload (tag `80`) is published to its slot `0`
   with `tryPublishOwned`; the refusal value's tag, MT flag, and reference count are read, and it is dropped.
1. Ready slot `2` is cleared with `clear`; the finalizer count is read before and after, then `clear` is called
   again on slot `2` and on bad index `99`.

**Then.** Parse the one record and assert (subject to the stated controls; a failed positive control is a setup
failure, exit `2`):

- The control payload reads tag `900`, is non-MT (`0`), the finalizer count starts at `0`, and dropping the
  control raises the finalizer count by exactly `1`.
- Fresh table: `capacity = 3`, `readyCount = 0`, `emptyCount = 3`, `isClosed = 0`, `isDestroyed = 0`.
- Borrowed publish to free slot `0`: outcome `published`; tag `10`; MT flag before `0` and after `1` (same
  payload, affirmative control before and after); reference count after equals the before count plus `1`; the
  caller's drop leaves the finalizer count unchanged because the slot holds a reference; `readyCount = 1`,
  `emptyCount = 2`.
- Borrowed publish to occupied slot `0`: outcome `occupied`; tag `20`; MT flag before `0` and after `0`; reference
  count after equals before (unchanged); dropping the caller's payload raises the finalizer count by exactly `1`;
  `readyCount = 1`, `emptyCount = 2`.
- Borrowed publish to out-of-range slot `99`: outcome `outOfRange`; tag `30`; MT flag before `0` and after `0`;
  reference count after equals before; dropping the payload raises the finalizer count by exactly `1`;
  `readyCount = 1`, `emptyCount = 2`.
- Take from slot `0`: outcome `item`; tag `10`; MT flag `1`; reference count `1` (the moved reference, with no
  extra retain/release pair); dropping it raises the finalizer count by exactly `1`; `readyCount = 0`,
  `emptyCount = 3`.
- Empty clear: `clear` returns `empty`; out-of-range clear returns `outOfRange`; `readyCount = 0`,
  `emptyCount = 3`.
- Owned publish to free slot `1`: outcome `published`; fresh payload MT before `0` and reference count before
  `1`; publish itself drops nothing (finalizer count unchanged); taken payload has outcome `item`, tag `40`, MT
  flag `1`, reference count `1` (no extra reference); dropping it raises the finalizer count by exactly `1`;
  `readyCount = 0`, `emptyCount = 3`.
- Borrowed payload to slot `2`: outcome `published`; the caller's drop leaves the finalizer count unchanged.
- Owned publish to occupied slot `2`: outcome `occupied`; returned refusal value has tag `60`, MT flag `0`, and
  reference count `1` equal to the before count; dropping it raises the finalizer count by exactly `1`;
  `readyCount = 1`, `emptyCount = 2`.
- Owned publish to out-of-range slot `99`: outcome `outOfRange`; returned refusal value has tag `70`, MT flag `0`,
  reference count equal to the before count `1`; dropping it raises the finalizer count by exactly `1`.
- Owned publish to the closed table's slot `0`: outcome `closed`; returned refusal value has tag `80`, MT flag `0`,
  reference count equal to the before count `1`; dropping it raises the finalizer count by exactly `1`.
- Clear ready slot `2`: outcome `cleared`; dropping the ready payload raises the finalizer count by exactly `1`;
  `readyCount = 0`, `emptyCount = 3`; clearing the now-empty slot returns `empty`; clearing index `99` returns
  `outOfRange`.

**Why.** A native slot boundary must mark and retain a borrowed payload on success before the slot becomes
visible, leave a refused borrow untouched, move an owned reference on take and on publication without extra
counting, hand an owned refusal back unmarked rather than dropping it, and give the caller a direct way to
observe and dispose of a ready slot.

**Expected record.** One `lhc|scenario=C3|...|done=1` line whose fields, in order, are `cap`, `initReady`,
`initEmpty`, `initClosed`, `initDestroyed`, `controlTag`, `controlMt`, `finalizedBeforeControl`,
`finalizedAfterControl`, `borrowOutcome`, `borrowMtBefore`, `borrowMtAfter`, `borrowRcBefore`, `borrowRcAfter`,
`borrowTag`, `finalizedBeforeBorrow`, `finalizedAfterBorrow`, `readyAfterBorrow`, `emptyAfterBorrow`,
`occupiedOutcome`, `occupiedMtBefore`, `occupiedMtAfter`, `occupiedRcBefore`, `occupiedRcAfter`, `occupiedTag`,
`finalizedBeforeOccupied`, `finalizedAfterOccupied`, `readyAfterOccupied`, `emptyAfterOccupied`,
`outOfRangeOutcome`, `outOfRangeMtBefore`, `outOfRangeMtAfter`, `outOfRangeRcBefore`, `outOfRangeRcAfter`,
`outOfRangeTag`, `finalizedBeforeOutOfRange`, `finalizedAfterOutOfRange`, `readyAfterOutOfRange`,
`emptyAfterOutOfRange`, `takeOutcome`, `takeTag`, `takeMt`, `takeRc`, `finalizedBeforeTake`, `finalizedAfterTake`,
`readyAfterTake`, `emptyAfterTake`, `clearEmptyOutcome`, `clearOutOfRangeOutcome`, `readyAfterClearEmpty`,
`emptyAfterClearEmpty`, `ownedPublishOutcome`, `ownedPublishMtBefore`, `ownedPublishRcBefore`,
`finalizedBeforeOwnedPublish`, `finalizedAfterOwnedPublish`, `ownedTakeOutcome`, `ownedTakeTag`, `ownedTakeMt`,
`ownedTakeRc`, `finalizedBeforeOwnedTake`, `finalizedAfterOwnedTake`, `readyAfterOwnedTake`, `emptyAfterOwnedTake`,
`slot2PublishOutcome`, `finalizedBeforeSlot2`, `finalizedAfterSlot2`, `readyAfterSlot2`, `emptyAfterSlot2`,
`ownedOccupiedOutcome`, `ownedOccupiedMtBefore`, `ownedOccupiedRcBefore`, `ownedOccupiedTag`, `ownedOccupiedMt`,
`ownedOccupiedRc`, `finalizedBeforeOwnedOccupied`, `finalizedAfterOwnedOccupied`, `readyAfterOwnedOccupied`,
`emptyAfterOwnedOccupied`, `ownedOutOfRangeOutcome`, `ownedOutOfRangeMtBefore`, `ownedOutOfRangeRcBefore`,
`ownedOutOfRangeTag`, `ownedOutOfRangeMt`, `ownedOutOfRangeRc`, `finalizedBeforeOwnedOutOfRange`,
`finalizedAfterOwnedOutOfRange`, `ownedClosedOutcome`, `ownedClosedMtBefore`, `ownedClosedRcBefore`,
`ownedClosedTag`, `ownedClosedMt`, `ownedClosedRc`, `finalizedBeforeOwnedClosed`, `finalizedAfterOwnedClosed`,
`clearReadyOutcome`, `finalizedBeforeClearReady`, `finalizedAfterClearReady`, `readyAfterClearReady`,
`emptyAfterClearReady`, `clearAgainOutcome`, `clearBadOutcome`, `done`.

**Base-observation roles.** Absence evidence (role 1) as in C1, including zero matches for `SlotTable`,
`np_lane_slot_`, and `WakeTarget`. Detector-validity control (role 2) is the same compile detector accepting
`LeanIn.Runtime.PinnedCell` and `LeanIn.Runtime.AtomicUInt64` and the same file detector finding
`PinnedCell`/`np_pinned_cell_` and `AtomicUInt64`/`np_atomic_u64_`; the base probe-validity control builds
`pinned_cell` and reads a probe payload's tag `777`, MT `0`, reference count `1`, and finalizer `0 → 1` through
the same probe class, and the scenario calibrates the same readers with its control drop. Equivalent exposure:
`PinnedCell` is a FIFO cell with owned-argument refusal drop and a mutex, not a per-slot table with
borrow-retain-on-success, owned refusal hand-back, per-slot take/clear, or slot-state counts.

### C4 — Close and destroy tombstones refuse publication, drain ready slots, and drop residual references once at quiescence

**Actor.** A LeanIn caller holding `SlotTable` instances and counted probe payloads from the temporary native
probe payload class.

**Boundary.** Public `SlotTable.close`, `destroy`, `tryPublish`, `tryPublishOwned`, `tryTake`, `clear`,
`isClosed`, `isDestroyed`, `readyCount`, `emptyCount`, and the shell finalizer reached by dropping the last Lean
reference to a `SlotTable`.

**Given.** The same temporary probe class and same-run control drop as C3. Each scenario table publishes its
ready payloads from helper scopes that drop the caller's references, so only the slot references remain before
the close, destroy, or finalizer path.

**When.** In one caller run with `--probe` linked:

1. A control payload (tag `901`) is created, read for tag and MT flag, and dropped; the finalizer count is read
   before and after.
1. A fresh `SlotTable.new 3` publishes two borrowed payloads (tags `110` and `111`) into slots `0` and `1` from
   helper scopes; its readiness/count/flag state is read, then `close` is called. Its flags and counts are read
   after the close.
1. A borrowed payload (tag `112`) is published to the still-free slot `2` after `close`; its MT flag, reference
   count, and tag are read before and after, and the caller drops it.
1. An owned payload (tag `113`) is published to slot `2` after `close` with `tryPublishOwned`; the returned
   refusal value's tag, MT flag, and reference count are read, and it is dropped.
1. Slots `0` and `1` are taken with `tryTake`, each moved item's tag, MT flag, and reference count are read, and
   each is dropped. A further `tryTake` on slot `0` is made, then `clear` on empty slot `0`.
1. A fresh `SlotTable.new 2` publishes two borrowed payloads (tags `120` and `121`) into slots `0` and `1` from
   helper scopes; its ready count is read, then `destroy` is called. Flags, counts, and the finalizer count are
   read; `destroy` is called a second time and the finalizer count is read again.
1. On the destroyed table, a borrowed payload (tag `122`) is published to slot `0`; its MT flag, reference count,
   and tag are read before and after, and the caller drops it. An owned payload (tag `123`) is published to slot
   `0` with `tryPublishOwned`; the returned refusal value's tag, MT flag, and reference count are read, and it is
   dropped. `tryTake` and `clear` are called on slot `0`, and the table's flags and counts are read again.
1. A helper creates a fresh `SlotTable.new 1`, publishes one borrowed payload (tag `130`) into slot `0`, and
   returns so the caller's payload reference and the table's last Lean reference are both dropped without a
   `destroy` call; the finalizer count is read before and after.

**Then.** Parse the one record and assert:

- Control payload reads tag `901`, MT flag `0`, finalizer count starts at `0`, and its drop raises the finalizer
  count by exactly `1`.
- Close table staging: both publications report `published`, `readyCount = 2`, `emptyCount = 1`,
  `isClosed = 0`, `isDestroyed = 0`; after `close`, `isClosed = 1`, `isDestroyed = 0`, `readyCount = 2`,
  `emptyCount = 1`.
- Borrowed publish after close returns `closed`, leaves the fresh payload's MT flag `0` before and after and its
  reference count equal to the before count `1`, returns tag `112`, and dropping the caller's payload raises the
  finalizer count by exactly `1`; the table's ready and empty counts are unchanged.
- Owned publish after close returns `closed` carrying a value with tag `113`, MT flag `0`, and reference count
  equal to the before count `1`; dropping the handed-back value raises the finalizer count by exactly `1`; the
  table's counts are unchanged.
- Both ready slots remain takeable: slot `0` yields `item` tag `110`, MT flag `1`, reference count `1`; slot `1`
  yields `item` tag `111`, MT flag `1`, reference count `1`; each drop raises the finalizer count by exactly `1`.
- After both takes, `tryTake` returns `closed`; `readyCount = 0`, `emptyCount = 3`, `isClosed = 1`,
  `isDestroyed = 0`; `clear` on empty slot `0` returns `empty`.
- Destroy table staging: both publications report `published`, `readyCount = 2`, `emptyCount = 0`; after the
  first `destroy`, `isDestroyed = 1`, `isClosed = 1`, `readyCount = 0`, `emptyCount = 2`, and the finalizer count
  rises by exactly `2` (both residual payloads dropped once); after the second `destroy`, the finalizer count is
  unchanged.
- Late operations on the destroyed table: borrowed publish returns `closed`, leaves the payload MT `0` before and
  after and reference count unchanged at `1`, returns tag `122`, and dropping it raises the finalizer count by
  exactly `1`; owned publish returns `closed` with tag `123`, MT flag `0`, and reference count equal to the before
  count `1`, and dropping it raises the finalizer count by exactly `1`; `tryTake` returns `closed`; `clear`
  returns `empty`; the table still reads `isClosed = 1`, `isDestroyed = 1`, `readyCount = 0`, `emptyCount = 2`.
- Shell-finalizer table: publication reports `published`, and dropping the helper's table and caller reference
  raises the finalizer count by exactly `1` (one residual payload released once without an explicit `destroy`).

**Why.** Closing admission must refuse new publication while ready slots stay takeable, destroying must tombstone
the table and release residual references exactly once, repeated destroy must be inert, and a table dropped
without destroy must release its residual references once at quiescence.

**Expected record.** One `lhc|scenario=C4|...|done=1` line whose fields, in order, are `controlTag`,
`controlMt`, `finalizedBeforeControl`, `finalizedAfterControl`, `closePublish0Outcome`, `closePublish1Outcome`,
`closeTableReady`, `closeTableEmpty`, `closeTableClosedBefore`, `closeTableDestroyedBefore`, `finalizedBeforeClose`,
`afterCloseClosed`, `afterCloseDestroyed`, `afterCloseReady`, `afterCloseEmpty`, `closeBorrowedOutcome`,
`closeBorrowedMtBefore`, `closeBorrowedMtAfter`, `closeBorrowedRcBefore`, `closeBorrowedRcAfter`,
`closeBorrowedTag`, `finalizedBeforeCloseBorrowed`, `finalizedAfterCloseBorrowed`, `readyAfterCloseBorrowed`,
`emptyAfterCloseBorrowed`, `closeOwnedOutcome`, `closeOwnedMtBefore`, `closeOwnedRcBefore`, `closeOwnedTag`,
`closeOwnedMt`, `closeOwnedRc`, `finalizedBeforeCloseOwned`, `finalizedAfterCloseOwned`, `readyAfterCloseOwned`,
`emptyAfterCloseOwned`, `closeTake0Outcome`, `closeTake0Tag`, `closeTake0Mt`, `closeTake0Rc`,
`finalizedBeforeCloseTake0`, `finalizedAfterCloseTake0`, `closeTake1Outcome`, `closeTake1Tag`, `closeTake1Mt`,
`closeTake1Rc`, `finalizedBeforeCloseTake1`, `finalizedAfterCloseTake1`, `closedTakeEmptyOutcome`,
`readyAfterCloseDrain`, `emptyAfterCloseDrain`, `closedAfterCloseDrain`, `destroyedAfterCloseDrain`,
`closedClearEmptyOutcome`, `destroyPublish0Outcome`, `destroyPublish1Outcome`, `destroyTableReady`,
`destroyTableEmpty`, `destroyAfterDestroyed`, `destroyAfterClosed`, `destroyAfterReady`, `destroyAfterEmpty`,
`finalizedBeforeDestroy`, `finalizedAfterDestroy`, `finalizedAfterSecondDestroy`, `lateBorrowOutcome`,
`lateBorrowMtBefore`, `lateBorrowMtAfter`, `lateBorrowRcBefore`, `lateBorrowRcAfter`, `lateBorrowTag`,
`finalizedBeforeLateBorrow`, `finalizedAfterLateBorrow`, `lateOwnedOutcome`, `lateOwnedMtBefore`,
`lateOwnedRcBefore`, `lateOwnedTag`, `lateOwnedMt`, `lateOwnedRc`, `finalizedBeforeLateOwned`,
`finalizedAfterLateOwned`, `lateTakeOutcome`, `lateClearOutcome`, `destroyReadyAfterLate`, `destroyEmptyAfterLate`,
`destroyClosedAfterLate`, `destroyDestroyedAfterLate`, `finalizerTableOutcome`, `finalizedBeforeTableDrop`,
`finalizedAfterTableDrop`, `done`.

**Base-observation roles.** Absence evidence (role 1) as in C3. Detector-validity control (role 2) is the same
compile detector accepting `LeanIn.Runtime.PinnedCell` and `LeanIn.Runtime.AtomicUInt64` and the same file
detector finding their identifiers; the base probe-validity control builds `pinned_cell` and reads the same
payload tag, MT, reference-count, and finalizer detectors through the probe class, and the scenario calibrates
them with its control drop. Equivalent exposure: `PinnedCell.destroy` exists at the base revision for a
different type and a mutex-backed FIFO cell, not a slot table with `close`/`destroy` tombstoning, per-slot drain,
or slot counts.

### C5 — New module and native path import and link alongside unchanged ParkedLane.Home and Task.Sync.Channel behavior

**Actor.** A compiled Lean caller importing both `LeanIn.Runtime.LaneHandoff.Core` and `LeanIn.Runtime.Net` and
executing their public operations.

**Boundary.** Module import and elaboration of `LeanIn.Runtime.LaneHandoff.Core` and `LeanIn.Runtime.Net`; public
Core `SlotTable.new` and `WakeTarget.ofCtx` (which require the linked `lane_handoff_common` archive); public
`ParkedLane.Home.new`/`tryOffer`/`close`; and public `Task.Sync.Channel.new`/`trySend`/`tryRecv`/`close`.

**Given.** A one-slot `SlotTable`, an unbound `Task.Ctx` with a no-op shared push, a `ParkedLane.Home Nat Nat`
with capacity `2`, and a `Task.Sync.Channel Nat` with capacity `1`; no threads and no live clock.

**When.** The temporary Lean caller compiles, links against the library, `lane_handoff_common`, and `netuv`
archives, and in one run:

1. Creates a `SlotTable.new 1` and reads its capacity, ready count, and empty count; creates a `WakeTarget.ofCtx`
   from a `Task.Ctx.unbound` context and calls `deliver` on an action-only `Task.Item`.
1. Creates a `ParkedLane.Home Nat Nat` with capacity `2`, calls `tryOffer` once, closes the home, and calls
   `tryOffer` again.
1. Creates a `Task.Sync.Channel Nat` with capacity `1`, calls `trySend` with value `5`, calls `tryRecv` once,
   calls `tryRecv` again while open and empty, closes the channel, calls `trySend` again, and calls `tryRecv`
   once more.

**Then.** Parse the one record and assert:

- The caller compiled and linked with both extern archives; `SlotTable.new 1` has `capacity = 1`,
  `readyCount = 0`, `emptyCount = 1`; the `WakeTarget.ofCtx` value delivered through the fallback route reports
  `fallbackPushed`.
- `ParkedLane.Home` capacity `2`: the first `tryOffer` reports `offered`, and after `close` the next `tryOffer`
  reports `closed`.
- `Task.Sync.Channel Nat` capacity `1`: `trySend 5` reports `sent`; the first `tryRecv` reports `value` with the
  delivered value equal to `5`; the open-empty `tryRecv` reports `empty`; after `close`, `trySend` reports
  `closed`; and the drained closed `tryRecv` reports `closed`.

The Home and Channel arm is the same-run regression control for existing public behavior; it must hold alongside
the new module and archive.

**Why.** Both new and existing public paths must import, link, and execute in one program: the common core and
native slot archive are additive, and `ParkedLane.Home` and `Task.Sync.Channel` remain unchanged and usable.

**Expected record.**

```text
lhc|scenario=C5|slotCapacity=1|slotReady=0|slotEmpty=1|wakeOutcome=fallbackPushed|homeOffer1=offered|homeOffer2=closed|channelSend=sent|channelRecvClass=value|channelRecvValue=5|channelRecvEmpty=empty|channelSendClosed=closed|channelRecvClosed=closed|done=1
```

**Base-observation roles.** Absence evidence (role 1) is the compile detector refusing
`import LeanIn.Runtime.LaneHandoff.Core` at the base revision; detector-validity control (role 2) is the same
compile detector accepting `LeanIn.Runtime.PinnedCell` and `LeanIn.Runtime.AtomicUInt64` and the same file
detector finding their identifiers; the existing-behavior control is the same compile/link/execution path compiling
and running a temporary caller that imports `LeanIn.Runtime.Net` and exercises the exact `ParkedLane.Home` and
`Task.Sync.Channel` smoke on the base tree. Equivalent exposure: `ParkedLane.Home` and `Task.Sync.Channel` have
their own types and operations, and no shared `LeanIn.Runtime.LaneHandoff.Core` module exists at the base
revision.

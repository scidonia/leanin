# Event-loop capability seam conformance contract

This page fixes the focused conformance checks for the concrete event-loop capability seam model in
[`LeanIn/Model/EventLoopSeam.lean`](../LeanIn/Model/EventLoopSeam.lean) and its companion design
page [`docs/design/20-event-loop-seam.md`](../docs/design/20-event-loop-seam.md), with its executable
checks in the adjacent fixture [`tests/event-loop-seam-contract.sh`](event-loop-seam-contract.sh).

The model is a pure Lean concrete state/transition system over loop state with a twelve-entry named
assumption register, a capability mapping into the shared `LeanInCore.Model.RuntimeContract.CapabilityKind` register
and a projection into `LeanInCore.Model.RuntimeContract.IoSeamState`. Every assumption is unverified and no
assumption or shared contract obligation is discharged. These checks establish source structure,
build, kernel-checked model declarations, evaluated model traces and register values, axiom
dependencies, design-page consistency and package/baseline preservation only. They make no libuv,
OS, backend, C-source, Lean/native ABI, compiler/FFI, refinement, weak-memory, linearizability,
progress, liveness or timing proof claim and observe no live runtime process.

## Actor, boundary, commands and records

**Actor.** A LeanIn maintainer or tooling check invoking the fixture from the repository root
through the pinned development shell.

**External boundary.** Tracked repository files, the compiled `LeanIn.Model.EventLoopSeam` module
through a temporary Lean checker, git object content for the baseline comparison, and the fixture's
exit status and `|`-separated records. No private runtime internals are reached and no scenario
starts a real event loop, network process or external service.

**Commands.** From the repository root:

```bash
nix develop -c bash tests/event-loop-seam-contract.sh EL1
nix develop -c bash tests/event-loop-seam-contract.sh EL2
nix develop -c bash tests/event-loop-seam-contract.sh EL3
nix develop -c bash tests/event-loop-seam-contract.sh EL4
nix develop -c bash tests/event-loop-seam-contract.sh EL5
nix develop -c bash tests/event-loop-seam-contract.sh EL6
nix develop -c bash tests/event-loop-seam-contract.sh EL7
nix develop -c bash tests/event-loop-seam-contract.sh EL8
nix develop -c bash tests/event-loop-seam-contract.sh base
nix develop -c bash tests/event-loop-seam-contract.sh base --base-root /absolute/path/to/isolated/base/archive
```

The base selector either extracts an isolated `git archive 56fa1406853bf388fa41d2b491af3c15d4578075`
into a `mktemp -d` directory outside the repository or reads the absolute directory supplied with
`--base-root`. A supplied directory must exist, lie outside the repository (resolved with
`realpath`), and be verified against a fresh isolated `git archive` extraction of the same pinned
base commit by one predicate: equal sorted relative path/type set (regular files, directories,
symlinks), byte equality (`cmp -s`) of every regular file and equal `readlink` targets for every
symlink. Any modified, added, removed or type-changed path, an inside-repository or missing
directory, or unavailable `git`/`tar` is a precondition failure (exit `2`) before any role record
is printed. Base mode requires `git` and `tar` for the pinned reference extraction even when
`--base-root` is supplied. The same predicate runs same-invocation root-verification controls: a
clean archive copy is accepted, while copies with a mutated `README.md` and with an added file are
rejected; a control behaving opposite its required result is a setup failure (exit `2`). The base
selector never mutates the repository and stages no cut.

EL1–EL5 build `LeanIn.Model.EventLoopSeam` with `lake build LeanIn.Model.EventLoopSeam` and compile
temporary Lean checkers with `lake env lean`. Builds and checker compilations run serially with no
parallel fan-out. Every `lake build` command is bounded by
`LEANIN_EVENT_LOOP_SEAM_BUILD_WATCHDOG` (default `1800` seconds), every `lake env lean` checker or
control compilation is bounded by `LEANIN_EVENT_LOOP_SEAM_WATCHDOG` (default `300` seconds), and
each EL6, EL7, EL8 and base scenario path is executed as a whole under
`timeout "$LEANIN_EVENT_LOOP_SEAM_WATCHDOG"`. A timeout exit `124` on any bounded command or whole scenario
path is a setup error (exit `2`), while a normal exit `0`/`1`/`3` is preserved when no timeout
occurred; individual text utilities inside those paths are not separately bounded. EL6 and EL7 are
pure text checks; EL8 is pure text and git; none of EL6–EL8 builds.
Scratch files live only under `mktemp -d` outside the repository with an exit trap removing them,
and the fixture rejects a temporary directory inside the repository. No tracked file is written,
and no scenario reaches a network service, language model, live clock or entropy source.

**Exit status.**

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds and all same-invocation controls behaved |
| `1` | the selected scenario's own observable outcome or relation failed on the real tracked files or real model |
| `2` | a setup, build, compile, missing/malformed/repeated record, watchdog or same-invocation detector or self-control failure |
| `3` | the base absence observation completed on the isolated base archive and the three separately named role records were printed and verified; not a scenario failure and not a setup failure |

**Records and parsing.** Each scenario prints exactly one `el<k>|...` record on stdout, a single
line of `|`-separated `key=value` members where each key appears once with a nonempty value and the
line ends `|done=1`. A missing, malformed or repeated scenario or checker record is a setup failure
(exit `2`). The base selector prints exactly three
`event-loop-seam-contract|role=...|...|done=1` records and one non-record diagnostic line
`event-loop-seam-contract: base absence observation complete (not a scenario red)`. Diagnostic
detail goes to stderr only.

Relations bind compared values to named fields or parsed structures rather than checking token
presence in concatenated text: Lean declarations and register entries are parsed from stripped
source and compared with compiled checker references and evaluated values; assumption classes and
ids are parsed from the source and page table and compared as bound mappings; anchors bind cited
paths and line ranges to the actual file slices; links resolve from the owning page directory.

**Same-invocation controls.** Every detector runs a positive control on a valid image or the real
files and one or more negative near-miss controls under `mktemp -d` in the same invocation. A
control that accepts what it must reject, or rejects a valid copy, is a setup failure (exit `2`),
never a scenario pass and never a scenario failure (exit `1`). The real files' own relation failures
remain exit `1`.

## base — Base absence observation roles

At base revision `56fa1406853bf388fa41d2b491af3c15d4578075`, the concrete event-loop seam model,
twelve-entry event-loop assumption register, standalone design page, contract page and fixture are
absent under any name. Base already carries the shared abstract capability seam (`IoSeamStep`,
`ioSeam_reachable_inv` and overlapping abstract operations, witnesses and refusals, recorded as
pre-existing and not claimed as new). The base selector verifies and prints three separately named
roles and exits `3`; it stages no cut and reports no scenario failure.

Each of the three role records is a single `|`-separated line of unique nonempty `key=value`
members ending `|done=1`, and each carries `baseRoot=<absolute resolved archive path>` followed
immediately by `baseRootVerified=1`. That field is printed only after the resolved root is the
pinned base content (internal extraction of the pinned base commit, or a supplied directory equal
to the fresh isolated reference extraction of that commit under the path/type-set, regular-file
byte and symlink-target predicate above) and the same-invocation root-verification controls (clean
archive accepted; mutated-`README.md` copy rejected; added-file copy rejected) have behaved. A
mismatched or inside-repository supplied root, or a control behaving opposite its required result,
is a precondition failure (exit `2`) before any role record is printed.

- **`role=absence-evidence`.** The file-presence detector finds all four owned paths absent
  (`modelPresent=0`, `designPresent=0`, `contractMdPresent=0`, `contractShPresent=0`). The same
  scoped heading, identifier and file-name detector over base `docs`, `LeanIn`, `c`, `tests` and
  `lakefile.lean` finds zero matches for the design title `Event-loop capability seam: mechanized
  assumptions and conformance`, `LeanIn.Model.EventLoopSeam`, `EventLoopAssumptionId`,
  `SeamAssumptionClass`, `seamAssumptionRegister`, `LoopPhase`, `LoopStep`, `LoopReachable`,
  `LoopInv`, `projectLoopState`, `opCapability?` and the three owned basenames
  `event-loop-seam-contract.md`, `event-loop-seam-contract.sh`, `20-event-loop-seam.md`.
  `ROADMAP.md` metadata names the four planned owned paths as roadmap metadata
  (`roadmapOwnedPathMatches=4`), counted separately and not treated as an exposed model, register,
  page or fixture; no identifier or heading match is allowed in that metadata.
- **`role=detector-validity-control`.** The same file-presence detector resolves base
  `LeanIn/Model/RuntimeContract.lean`, `docs/design/13-runtime-contract.md`,
  `tests/lower-layer-contract.md`, `tests/lower-layer-contract.sh`, `c/netuv.c` and
  `LeanIn/Runtime/Io.lean` (all present). The same heading/identifier detector resolves the exact
  headings `## 8. Backend-neutral event-loop/I/O capability seam` and
  `## 10. Non-goals and boundary` in `docs/design/13-runtime-contract.md` (count one each),
  `LeanIn.Model.RuntimeContract`, `CapabilitySeam`, `IoSeamState`, `referenceSeam_lawful` and
  `capabilityRegister` in `LeanIn/Model/RuntimeContract.lean` (counts greater than zero),
  `uv_async_send` and `uv_loop_t` in `c/netuv.c`, and `CarrierLoop` and `npUvEvents` in
  `LeanIn/Runtime/Io.lean`.
- **`role=equivalent-exposure`.** Base already has the shared abstract capability seam
  (`RuntimeContract.CapabilitySeam`, `IoSeamState`, `CapabilityKind`, `capabilityRegister`) and its
  shared `AssumptionId`/`assumptionRegister` with 5/4/3 classes (recorded as
  `sharedAssumptionRegisterPresent=1` and `sharedAssumptionIdRegisterPresent=1`), plus the
  libuv-backed loop in `c/netuv.c` and `LeanIn/Runtime/Io.lean`. Base also already has the
  abstract seam transition relation `IoSeamStep`, the reachability invariant `ioSeam_reachable_inv`
  and overlapping abstract operations, witnesses and refusals:
  `io_readiness_interest_witness`, `io_readiness_observation_non_consuming`,
  `io_timer_stale_generation_witness`, `io_timer_rearm_new_generation_witness`,
  `io_loop_wake_coalesced_witness`, `io_handle_reuse_generation_witness`,
  `io_reuse_invalidates_readiness`, `io_closing_refuses_submission` and
  `io_closed_pending_unreachable`. Those overlapping abstract seam operations, witnesses and
  refusals are pre-existing and recorded as such (`overlappingAbstractSeam=pre-existing`); the
  check probes `LeanIn/Model/RuntimeContract.lean` for each named symbol and requires each present
  (recorded as the eleven `ioSeam*Present=1` fields, a missing symbol being a setup failure exit
  `2`). The narrowed new surface absent at base under any name is the concrete event-loop
  iteration/phase/backend-lock/callback-record/drain transition model over
  `LoopState`/`LoopPhase`/`LoopStep`/`LoopReachable`/`LoopInv` with its concrete
  witnesses/refusals/mutants, the twelve-entry
  `EventLoopAssumptionId`/`SeamAssumptionClass`/`seamAssumptionRegister` with 2/7/2/1 classes
  (distinct from the shared `AssumptionId`/`assumptionRegister` 5/4/3), the standalone design page
  and the focused contract page/fixture. The check records
  `equivalentExposure=concrete-surface-absent`,
  `concreteSurfaceUnderAnotherName=none` and
  `newSurfaceBoundary=concrete-model-register-page-fixture` after finding zero matches for
  `concreteLoopModelMatches`, `assumptionRegisterMatches`, `designPageMatches` and
  `contractFixtureMatches` over the scoped surfaces. Same-invocation controls run the same
  concrete-surface absence predicate over scratch base copies under `mktemp -d` (not through
  `--base-root` verification and never modifying the verified root): a clean base copy is accepted
  with all four concrete-surface match counts zero, while synthetic copies carrying a concrete
  loop model marker (`LoopPhase`/`LoopStep`/`LeanIn.Model.EventLoopSeam`),
  `EventLoopAssumptionId`/`seamAssumptionRegister`, or a design-page/fixture path or title are each
  rejected; a control behaving opposite its required result is a setup failure (exit `2`) before
  any role record is printed.

A base root containing an owned path or exposing the concrete event-loop surface, or differing from
the pinned base archive in any path, type, regular-file byte or symlink target, is a precondition
failure (exit `2`) with no role record printed, never exit `1` or `3`. The same contract bytes run
green on the final files.

## EL1 — Module build, declaration inventory, forbidden-token and non-claim source audit

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** `LeanIn/Model/EventLoopSeam.lean`, `lake build LeanIn.Model.EventLoopSeam`, a
temporary compiled Lean checker and synthetic near-miss source copies under `mktemp -d`.

**Given.** The model module is present on disk and the fixture parses declarations from Lean source
with comments and string literals stripped.

**When.** The fixture runs `EL1`: it builds the module serially, parses declared names from the
stripped source, generates a temporary checker that references every required declaration in
`LeanIn.Model.EventLoopSeam` and compiles it with `lake env lean`, scans stripped code for forbidden
tokens, checks the module docstring limits, and runs same-invocation positive and negative controls.

**Then.** The build succeeds; the required declaration set (the 77 names enumerated in the fixture,
including `close_handle_closed_refused` and `handle_reuse_invalidates_readiness`) is present both in
the parsed stripped source and in the compiled checker references; the stripped source contains none
of the whole code tokens `sorry`, `admit`, `axiom`, `extern`, `unsafe`, `opaque`, `partial`, `IO`
or the attribute form `@[extern`; the module docstring binds the required limits — an abstract
concrete model under twelve named assumptions, no assumption or shared obligation marked
discharged, and no libuv, OS, C-source, native ABI, compiler/FFI, refinement, weak-memory,
linearizability, progress, liveness or timing claim — with no positive proof or discharge claim.
The record is
`el1|build=ok|declarations=77/77|source_scan=ok|proof_claim=none|controls=ok|done=1`.

**Controls.** The real source and docstring are accepted by the same scan and limit detectors; a
comment-only copy containing `sorry`, `axiom` and `IO` inside comments is accepted after comment
stripping; near-miss copies injecting `sorry`, `axiom bad : False`, `@[extern "x"]` and an `IO`
token into code are each rejected by the same scanner; a near-miss docstring claiming `proves
libuv` is rejected by the same limit detector. Any control behaving opposite its required result
exits `2`.

**Limits.** EL1 checks source structure, compilation existence and stated limits; it proves no
native/libuv/OS property and does not observe runtime behavior. Watchdogs bound hangs only.

## EL2 — Assumption register completeness, classes, unverified and no-discharge

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** `LeanIn/Model/EventLoopSeam.lean` source bytes, the built module through a temporary
Lean checker, and synthetic control lists inside that checker.

**Given.** The module declares `SeamAssumptionClass`, `EventLoopAssumptionId`,
`SeamAssumptionEntry`, `seamAssumptionRegister`, `seamAssumptionClass` and `seamAssumptionVerified`.

**When.** The fixture runs `EL2`: it parses the inductive constructors, the class mapping and the
register ids from stripped source, builds the module serially, and compiles a temporary checker that
instantiates the register theorems and evaluates the register ids, class mapping, length and
verification flags.

**Then.** The register has exactly the twelve expected ids in the expected order
(`loopOwnerSerialization`, `callbackRecordOnlyNoLeanUnderLock`, `completionIterationOrdering`,
`timerDueAndGeneration`, `readinessNonConsuming`, `wakeCoalescing`,
`closeSettlementNoSilentDrop`, `monotoneClockA7`, `carrierThreadA6`, `crossThreadWakeTransport`,
`eventLoopTransportProfile`, `libuvAdapterObservedBehavior`); source constructors, source register
ids and evaluated register ids agree as exact sets; each id maps to the expected class
(`implementationDuty` seven, `platformGuarantee` two, `adapterAssumption` two,
`empiricalAdaptationCue` one, counts `2/7/2/1`); every entry is unverified and no assumption is
discharged. The record is
`el2|register=ok|ids=12|counts=2/7/2/1|nodup=ok|complete=ok|unverified=ok|undischarged=ok|negative=rejected|done=1`.

**Controls.** In the same temporary checker, a synthetic duplicate-id register list fails the same
`Nodup` predicate and a synthetic incomplete list dropping one id fails the same membership check,
while the real register and the complete expected set pass. A control not rejected/accepted exits
`2`; a malformed or missing checker record exits `2`; real source or evaluated value mismatches exit
`1`.

**Limits.** EL2 checks the closed register structure and evaluated values; it does not prove any
assumption or discharge any obligation.

## EL3 — Evaluated reachable witnesses, refusals and mutation controls

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** The built module through a temporary Lean checker over concrete model states and
transition proofs; synthetic checker-record controls only.

**Given.** The concrete types `LoopState`, `LoopOp`, `LoopStep`, `LoopReachable`, `LoopInv`,
`loopInvB`, the witness/refusal theorems and the mutation controls are in the compiled module.

**When.** The fixture runs `EL3`: it builds the module serially and compiles a temporary checker
that unpacks and instantiates the timer, readiness, wake and strengthened close/reuse reachability
witnesses, builds concrete traces from `loopInitial` with literal `LoopState` updates and real
`LoopStep` constructors, evaluates the resulting fields, instantiates the refusal theorems and
evaluates the mutant invariant Booleans. The close/reuse trace runs handle registration, active
readiness registration, readiness cancellation, pending request submission, close to `.closing`,
iteration with callback recording, backend-lock release, drain settlement, end of iteration, close
to `.closed`, and `handleReuse` to `witnessGeneration1` and `.open`. The checker also builds a
synthetic non-reachable closed-handle state carrying active readiness with a legal `handleReuse`
step, and probes the reachable closed state with `close_handle_closed_refused`.

**Then.** The timer witness and trace bind clock `5`, timer id `witnessTimerId`, generation
`witnessGeneration2`, status `.cancelled`, arm due equals `clock + duration`, advance, fire,
strictly higher-generation rearm and cancellation; readiness registration/observation leaves the
interest list unchanged and active with `readinessObservations = 1`, and withdrawal makes all
entries inactive; two cross-thread wakes give `wakeNotifications = 2`, `wakeCoalesced = 1`,
pending `true`, and an applying-phase `wakeDrain` clears pending with `wakeDrains = 1` and exact
accounting; the strengthened close/reuse witness binds `LoopReachable`, phase `.idle`, a present
readiness entry for `witnessHandleId` at `witnessGeneration0` with `active = false`, and an open
handle at `witnessGeneration1`; the concrete close/reuse trace evaluates the pre-reuse closed phase
as `.closed` with all target handles closed, the reused handle at generation `1` and phase `.open`,
and the present readiness entry inactive after reuse, instantiating
`handle_reuse_invalidates_readiness` on the reuse step; on a synthetic non-reachable closed-handle state with active readiness and a
legal `handleReuse` step the checker evaluates active `true` before and active `false` after reuse
through `handle_reuse_invalidates_readiness` without claiming reachability or `LoopInv`; on the
reachable closed state `close_handle_closed_refused` instantiates as a no-step for
`closeHandle witnessHandleId witnessGeneration0` and the evaluated all-handles-closed guard fields
hold; stale timer fire/cancel, early fire, close with active readiness, stale-generation drain and
duplicate settlement instantiations compile as refused/no-step and their evaluated guard states
hold; `loopInvB` is `false` for `leanCallbackUnderLockMutant`, `doubleSettlementMutant`,
`silentDropCloseMutant` and `uncoalescedWakeMutant`, their `_breaks` theorems instantiate, and
`consumingReadinessMutant` differs from `consumingReadinessBefore` with before active `true`, mutant
active `false`, observations `1`, and `consumingReadinessMutant_breaks` holds. The record is
`el3|timer=ok|readiness=ok|wake=ok|close=ok|refusals=ok|mutants=rejected|done=1`.

**Controls.** Compiled positive witness applications and the real evaluated fields are accepted; a
synthetic checker record whose mutant invariant Boolean or trace field is wrongly expected,
including a flip of the reuse readiness invalidation field, is rejected by the same field validator;
a missing or malformed checker record exits `2`; a control not rejected exits `2`; a real evaluated
field, refusal or mutant mismatch exits `1`.

**Limits.** EL3 evaluates pure model transitions and controls; it observes no native loop, backend
or OS behavior and claims no refinement or runtime correspondence. The synthetic closed-handle state
with active readiness used for the reuse-invalidation transition control is not claimed reachable or
in `LoopInv`.

## EL4 — Iteration/callback record-only, settlement, mapping and projection

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** The built module through a temporary Lean checker over iteration/callback traces,
capability mapping, projection and near-miss projection; synthetic checker-record controls.

**Given.** The module exposes the iteration operations, callback record/drain steps, `capabilityKind?`,
`opCapability?`, `projectLoopState`, the projection agreements and `projectLoopStateNearMiss`.

**When.** The fixture runs `EL4`: it builds the module serially and compiles a temporary checker
that builds the iteration/callback trace, evaluates its fields, instantiates the record/drain and
refusal theorems, evaluates mapped and unmapped capability operations against
`LeanInCore.Model.RuntimeContract.capabilityRegister`, projects a non-empty concrete state and evaluates the near-miss
projection.

**Then.** Iteration moves idle→applying→polling→draining→idle with the backend-lock rules;
`recordCallback` enqueues one record under the polling lock with `iteration := s.iteration`, leaves
requests pending and keeps `callbackExecutionsInLock = 0`; `drainCallback` settles once in draining
with released lock, updates the request status to terminal, appends one terminal event, increments
`settledCount` and leaves phase draining; `endIteration` returns to idle with no callbacks; stale
generation and duplicate drains are refused and wrong-phase record/drain steps have no transition;
`loopInvB leanCallbackUnderLockMutant = false` with `leanCallbackUnderLockMutant_breaks`. The
mapped operations (`readinessRegister`, `readinessCancel`, `requestCancel`, `closeHandle`,
`timerArm`, `timerCancel`, `clockNow`, `wakeCrossThread`) map to the matching `CapabilityKind`
constructors and every mapped kind is a member of the evaluated `capabilityRegister`, while the
unmapped lifecycle/backend operations map to `none`. The projection agrees on clock, wake pending
and coalesced, handles, requests, readiness, timers and readiness observations, leaves
`reservedChildren = []` and `claimedChildren = []`, instantiates the agreement theorems and
`projection_reachable_witness`, and the near-miss wake bit disagrees with the concrete wake bit with
`projectLoopStateNearMiss_rejected`. The record is
`el4|iteration=ok|callback=ok|mapping=ok|projection=ok|mutants=rejected|done=1`.

**Controls.** Positive compiled theorem and projection checks are accepted; synthetic near-miss
expectations (an unmapped operation asserted to belong to the capability register, or the near-miss
wake bit asserted to agree) are rejected by the same field validator; a control not rejected exits
`2`; a missing or malformed checker record exits `2`; a real field relation mismatch exits `1`.

**Limits.** EL4 checks the abstract model's iteration, callback, mapping and projection relations
only; it proves no adapter, native lock or runtime behavior.

## EL5 — Kernel axiom dependency audit and no-`sorry` control

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** The built module through `#print axioms` output in a temporary checker and synthetic
Lean control modules compiled with `lake env lean` in `mktemp -d`.

**Given.** Every required theorem, witness, refusal, breaking theorem and agreement theorem in the
module has a qualified name in `LeanIn.Model.EventLoopSeam`.

**When.** The fixture runs `EL5`: it builds the module serially, compiles a temporary checker that
prints `#print axioms` for every audited theorem name, parses one record per qualified name, checks
the axiom set against the allowed set, and compiles synthetic unauthorized-axiom and `sorry`
controls audited by the same parser and allowlist.

**Then.** Each of the 46 audited theorems (all required theorem, witness, control and agreement
names, including `close_handle_closed_refused` and `handle_reuse_invalidates_readiness`) has exactly
one parseable `#print axioms` record; each parsed axiom set is a subset of
`{propext, Classical.choice, Quot.sound}` and contains no `sorryAx`. The record is
`el5|axioms=allowed_only|sorries=0|theorems=46|negative_control=rejected|done=1`.

**Controls.** A known-good real theorem is accepted by the parser and allowlist; a synthetic module
declaring `axiom unauthorizedV272Axiom : False` and deriving `unauthorizedV272Theorem` compiles and
is rejected by the same parser/allowlist as containing an unauthorized axiom; a synthetic `sorry`
theorem compiles and its record is rejected with `sorryAx`. A control not rejected/accepted exits
`2`; checker compile or parse failure exits `2`; a real audited theorem with an unauthorized axiom
or `sorryAx` exits `1`.

**Limits.** The axiom audit reports kernel dependency footprints of the named pure Lean theorems
only; it is not a native correctness, refinement or runtime proof.

## EL6 — Design-page sections, assumption-table cross-binding, links and limits

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** `docs/design/20-event-loop-seam.md` and the module source bytes, the linked tracked
files and `mktemp -d` near-miss page copies; pure text, no build.

**Given.** The design page declares the title, the nine required `##` sections in order, the
assumption table with exact column heading `| Id | Class | Statement | Status |`, section-scoped
content, relative links and explicit limits, while the module source carries the matching register
and class mapping.

**When.** The fixture runs `EL6`: a structural detector extracts the exact title, headings and
section bodies, parses the table rows and module constructors/register/class mapping, resolves every
markdown link from `docs/design/` within the repository, checks required section-scoped names and
negation phrases, requires the exact normalized bound sentences that pair the new public Lean model
surface claim with the scoped unchanged runtime-API-route claims in the scope and limits sections,
rejects positive proof or discharge claims and an unqualified blanket no-public-API claim in the scope
and limits sections, and runs positive and negative copy controls through the same detector.

**Then.** The exact title `# 20 — Event-loop capability seam: mechanized assumptions and
conformance` and all nine required headings appear once and in order; the twelve table rows have
unique ids equal as a set to the parsed `EventLoopAssumptionId` constructors and parsed register
ids, each row's class equals the parsed `seamAssumptionClass` mapping for that id, source and page
class counts are `2/7/2/1`, every row status is `unverified` and no source register entry is marked
verified; each section binds its required concrete-model, timer/readiness/wake/handle,
mapping/projection, kernel-checked theorem/witness/refusal/mutant/register names (the concrete-model
section names `projectLoopState_fields` and the four `projectLoopState_*_agree` projection agreement
theorems, while the kernel-checked section may summarize them as the projection agreement theorems),
EL1–EL8 and base commands, base revision, exit statuses, scratch and network/clock statements; every relative link
resolves to an existing file inside the repository and the six required destinations are present;
the scope section binds in one exact normalized sentence the new public Lean model surface under the
existing `LeanIn.Model` library glob with the unchanged scope claim `no runtime behavior, public
runtime API route, build target, lakefile rule, adapter implementation or shared contract file
changes here`; the limits section binds in one exact normalized sentence the unchanged route claim
`no public runtime API route, runtime behavior, executable, build target, lakefile rule or benchmark
claim is added or changed` with `the module adds public Lean model declarations
(LeanIn.Model.EventLoopSeam) under the existing library glob, not a runtime API route`, contains the
literal phrase `no libuv/OS proof claim`, and carries the no-proof, no-refinement,
no-weak-memory/no-progress/no-timing, no-discharge and performance statements; no positive proof or
discharge claim and no blanket `no public API` claim (not qualified as a route claim) appears in the
scope or limits sections. The record is
`el6|sections=ok|assumptions_match=ok|links=ok|limits=ok|near_miss=rejected|done=1`.

**Controls.** An unmodified page copy is accepted by the same detector; near-miss copies are each
rejected by the same detector: one assumption table row removed, one row class changed, one row
status changed from `unverified` to `verified`, a required relative link destination broken, a
required limit phrase removed or altered, the positive claim `libuv is proved` inserted in the scope
or limits section, a blanket `no public API` claim inserted in the limits section, a required theorem
name removed from the kernel-checked section, a concrete-model projection agreement name removed
from the concrete-model section, and token-preserving near-miss copies that break the bound
model/route relation — the scope claim `The module is a new public Lean model surface` negated to
`The module is not a new public Lean model surface`, the limits claim `the module adds public Lean
model declarations` negated to `the module does not add public Lean model declarations`, `not a
runtime API route` changed to `a runtime API route` in the limits section, and `no public runtime
API route, runtime behavior` negated to `public runtime API route, runtime behavior` in the limits
section. A control not behaving exits `2`; a real page relation failure exits `1`.

**Limits.** EL6 is a structural and wording cross-binding check over tracked bytes and synthetic
copies; it does not prove prose semantics, native properties or runtime behavior.

## EL7 — Bounded own-backend/replace decision note: recommendation, anchors, triggers and limits

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** The design page's `## Bounded own-backend/replace decision note` section bytes, the
anchored repository files `c/netuv.c`, `LeanIn/Runtime/Io.lean` and
`docs/design/13-runtime-contract.md`, and `mktemp -d` near-miss page copies; pure text, no build.

**Given.** The decision-note section cites text anchors with path and inclusive line ranges and a
chapter-13 link for §8 and §10, a five-item revisit triggers list, a bounded recommendation and
explicit limits.

**When.** The fixture runs `EL7`: it extracts the section body, binds the recommendation sentence
and operands, parses anchor citations, resolves each cited path and line range against the actual
file line count and line slice, resolves the chapter-13 link and checks §8/§10 body facts, parses
the five revisit trigger items and checks each trigger category, checks the explicit limits and runs
positive and negative copy controls through the same detector.

**Then.** The section states the recommendation sentence `retain libuv as one adapter behind the
backend-neutral capability seam; no own-backend replacement is required now` with
`ownBackendReplacement=not-required-now` and no positive replacement recommendation; each anchor
(`c/netuv.c:1-10`, `c/netuv.c:9-14`, `c/netuv.c:92-94`, `c/netuv.c:108-112`,
`LeanIn/Runtime/Io.lean:27-34`) has an existing path, `start ≤ end ≤ line_count`, and its exact line
slice carries the anchored facts (`libuv`, `epoll on Linux`, `POSIX C`, `Windows is unsupported`;
`one iteration at a time`, `libuv callback`, `lean_apply_*`, never calls; `sub_lock`,
`uv_async_send`, `np_uv_run_once`, `uv_run`; `on_close`, `UV_ECANCELED`, before close callback, one
loop iteration; `npUvEvents`, `npUvTake`, `No libuv callback`, `CarrierLoop`, carrier thread, idle
step, frees it); the chapter-13 link resolves and §8 contains `No adapter type appears in the seam`
and §10 contains `Libuv is one adapter`, `No libuv replacement`, `Epoll/io_uring/kqueue` and `No
obligation is marked discharged`; the `Revisit triggers:` list has exactly five ordered items
binding behavior outside assumptions/profile, platform/dependency/latency not met by libuv's
adapter, a capability feature libuv cannot express, an unfixable shim lifetime/security defect, and
a required backend outside supported scope such as Windows; the section carries explicit no
libuv/OS proof and no own-backend replacement limits and rejects positive proof claims. The record
is `el7|decision=retain_adapter|triggers=ok|anchors=ok|limits=ok|near_miss=rejected|done=1`.

**Controls.** An unmodified page copy is accepted by the same detector; near-miss copies are each
rejected by the same detector: recommendation replaced with `replace libuv with an own backend now`,
one revisit trigger removed, the limit sentence removed, an out-of-range or content-mismatched
anchor range (for example `c/netuv.c:92-94` changed to `c/netuv.c:1-2` or an out-of-range end), and
a positive `proves libuv` claim or removed `no libuv/OS proof` limit. A control not behaving exits
`2`; a real page relation failure exits `1`.

**Limits.** EL7 checks the bounded decision note's wording, cited anchors and trigger list only; it
implements no backend, changes no runtime behavior and claims no libuv/OS proof.

## EL8 — Package consistency, baseline preservation and owned-path boundary

**Actor.** A LeanIn maintainer/tooling check invoking the fixture from the repository root.

**Boundary.** The sixteen owned repository paths plus the pinned collector path allowlist (including exact package-boundary documentation and `sync_core` package paths added after the package documentation update, the combined release/0.30.0 P300/P303/P304 and bounded stream-job queue paths, the P308 pollable descriptor source contract paths, the S316 submitted cancel/drain lifecycle contract paths, the three issue #317 `tests/owner-lane-readiness-contract.{md,sh,lean}` paths, the P302 bounded client-Pinned internal fast-path contract paths, the P322 asynchronous filesystem bridge contract and pin paths, the P323 asynchronous filesystem namespace contract and pin paths, the P325 pinned-spawn first-step contract and pin paths, and the P329 opt-in metered task-lifecycle counters contract, documentation and protected path), the adjacent contract document's declarations,
git object content at the pinned baseline hashes (the design/13 page re-pinned after the combined 0.32.0 S316 submitted cancel/drain lifecycle, issue #317 owner-lane readiness, P302 bounded client-Pinned fast-path, issue #311 cooperative blocking cancellation token, P322 asynchronous filesystem bridge, P323 asynchronous filesystem namespace and P329 opt-in metered task-lifecycle counters documentation updates), the working tree
and `mktemp -d` control copies; pure text and git, no build.

**Given.** The event-loop seam package consists of `LeanIn/Model/EventLoopSeam.lean`,
`docs/design/20-event-loop-seam.md`, `tests/event-loop-seam-contract.md` and
`tests/event-loop-seam-contract.sh`; the owned-path boundary additionally allows `README.md`,
`AGENTS.md`, `docs/introduction.md`, `docs/design/00-glossary.md`, `docs/decisions.md`,
`docs/proof-strategy.md`, `docs/primitive-theory.md`, `docs/interface.md`,
`tests/formal-impact-contract.md`, `tests/formal-impact-contract.sh`,
`tests/dogfood-census-contract.md` and `tests/dogfood-census-contract.sh`, and the pinned
collector allowlist includes the P325 pinned-spawn first-step contract and pin paths, the P327 hidden Local propagation, ContextRoute, TraceContext and Service local-aware handler paths (`LeanIn/Async.lean`, `LeanIn/Async/Machine.lean`, `LeanIn/Async/Service.lean`, `LeanIn/Async/StdAsync.lean`, `LeanIn/Net/Process.lean`, `LeanIn/Task/Basic.lean`, `LeanIn/TraceContext.lean`, `docs/design/08-service.md`, `tests/local-propagation-contract.{lean,md,sh}`, `tests/trace-context-contract.{lean,md,sh}`, and the re-pinned `tests/machine-bracket-contract.{sh,md}`, `tests/machine-composition-contract.{sh,md}`, `tests/native-abort-contract.md`, `tests/vm-errors-contract.md`, `tests/async-diagnostics/unthreaded-param.lean` and `tests/pinned-recv/PR-bf-caller.lean` paths), the P329 opt-in metered task-lifecycle counters contract and pin paths, the P319 owner-wait and pinned-recv fast-path paths, and the v0.34.0/v0.34.1/v0.34.2 release-note paths; the baseline files
`leanin-core/LeanInCore/Model/RuntimeContract.lean` and `docs/design/13-runtime-contract.md` are tracked at the base
revision. `docs/design/13-runtime-contract.md` carries a re-pinned baseline hash after the package-boundary documentation update, the combined release/0.30.0 and stream-job queue documentation update, the P308 pollable descriptor source documentation update, the combined 0.32.0 S316 submitted cancel/drain lifecycle, issue #317 owner-lane readiness and P302 bounded client-Pinned fast-path documentation updates, the issue #311 cooperative blocking cancellation token documentation update, the P322 asynchronous filesystem bridge documentation update, the P323 asynchronous filesystem namespace documentation update and the P329 opt-in metered task-lifecycle counters documentation update (`ec9cc15ca3e13ce3c2a4a3d6df361f1e9e456ff452bba2d2e01fc2a60a4de7e8`, moved from the P329 intermediate `56ab91d150f1a8f3c5d01713b87b77ad8c3cfb15d55cd36e913c3dd1733fc275` and prior `9b78765612cfd7eb36f9df6cc24442778934393aa9b1d197032aabac2831dce5`, the P323 `7407fc87e21ee7dc6334b3e46a1a14f19b5616bcf23e6df0073ed46455ef1e23` and the P322 `2ec10ba12868f442e5b7f5a21c871a223f161e05fd4299964dddb87b21d2c0d5`, the issue #311 `1e495a3dc54306e6c1d80f7f12ee2a3518686f1841d580df258e9efcfaeed800` and the S316 `c150afad813d947fb14a0a6ab098a6095ce41e3228b10dacfec009df8b2e886c`, withdrawn `32e70705e2a078778fb06bb00821d082d57791d6910c8bf896dd052e0da91f67`, issue #317 `97ecd22dee7d3caa9387047d804496dfeb1752fdecc6253eca6f98e01e131a21` and P302 `13b31841f63381ffd232f4c6171fba7a1750600276c16867ecfc9775d06e62dc` values, each moved from `7e9f1d3933882468e993166ac38d4334cf34913e4433dd38e85f3de43d32463c`), and the package-boundary documentation, `sync_core` package paths, combined release/0.30.0 plus stream-job queue paths, the P308 pollable descriptor source contract paths, the S316 submitted cancel/drain lifecycle contract paths, the three issue #317 `tests/owner-lane-readiness-contract.{md,sh,lean}` paths, the P302 bounded client-Pinned internal fast-path contract paths, the three issue #311 `tests/blocking-cancel-contract.{md,sh,lean}` paths, the P322 asynchronous filesystem bridge paths `LeanIn/FS/Error.lean`, `LeanIn/FS/File.lean`, `LeanIn/FS/Bridge.lean`, `leanin-core/c/file_core.c`, `leanin-core/LeanInCore/Native/FileCore.lean`, `tests/filesystem-file-contract.lean`, `tests/filesystem-file-contract.md` and `tests/filesystem-file-contract.sh`, the P323 asynchronous filesystem namespace paths `LeanIn/FS/Namespace.lean`, `tests/filesystem-namespace-contract.lean`, `tests/filesystem-namespace-contract.md` and `tests/filesystem-namespace-contract.sh`, and the P329 opt-in metered task-lifecycle counters contract and protected paths `LeanIn/Task/Basic.lean`, `tests/task-lifecycle-counters-contract.lean`, `tests/task-lifecycle-counters-contract.md` and `tests/task-lifecycle-counters-contract.sh` are exact-path allowlist entries; the hash comparator controls are unchanged. The exact path `docs/releases/0.28.0.md` is in the allowlist because it exists at
the base revision `9c87618` and is absent at the EL8 `base_commit` `56fa140`, a pre-existing EL8
changed-path difference; it is an exact-path entry, not a wildcard, and the EL8 hash and path
controls are unchanged.

**When.** The fixture runs `EL8`: it checks the four event-loop seam package paths exist, parses the
contract page's scenario selector headings and the fixture's dispatch selector set for exact
equality, resolves the package links and checks the module namespace/import declaration, compares
SHA-256 hashes of the two named baseline files against their pinned baseline hashes (the `RuntimeContract` baseline hash and the re-pinned design/13 hash after the combined 0.32.0 S316 submitted cancel/drain lifecycle, issue #317 owner-lane readiness, P302 bounded client-Pinned fast-path, issue #311 cooperative blocking cancellation token, P322 asynchronous filesystem bridge, P323 asynchronous filesystem namespace and P329 opt-in metered task-lifecycle counters documentation updates), computes the
changed-path set as tracked differences from base plus non-ignored untracked paths filtered to the
sixteen owned paths, and runs hash and path-filter controls in the same invocation.

**Then.** All four event-loop seam package paths exist; the contract document declares selector
headings for EL1–EL8 and base matching the fixture's exact selector set; the contract page names the
adjacent fixture and its links to the design page and model resolve; the design page's contract link
resolves; the module declares its namespace and `public import LeanInCore.Model.RuntimeContract`; both
named baseline files are byte-identical to their pinned baseline hashes (with design/13 re-pinned after the package-boundary documentation update, the combined release/0.30.0 and stream-job queue documentation update, the P308 pollable descriptor source documentation update, the combined 0.32.0 S316 submitted cancel/drain lifecycle, issue #317 owner-lane readiness and P302 bounded client-Pinned fast-path documentation updates, and the issue #311 cooperative blocking cancellation token documentation update, the P322 asynchronous filesystem bridge documentation update, the P323 asynchronous filesystem namespace documentation update and the P329 opt-in metered task-lifecycle counters documentation update, `ec9cc15ca3e13ce3c2a4a3d6df361f1e9e456ff452bba2d2e01fc2a60a4de7e8`); and no changed path outside the
sixteen owned paths or pinned collector allowlist remains (`foreign_changes=0`). The record is
`el8|package=ok|baseline_preserved=ok|foreign_changes=0|done=1`. Baseline hashes are reported in
stderr diagnostics.

**Controls.** An unmodified baseline copy compares equal under the same hash comparator; a
`mktemp` copy of `leanin-core/LeanInCore/Model/RuntimeContract.lean` with one byte appended is rejected as changed
by that comparator; a synthetic path list containing `LeanIn/Runtime/ForeignPathControl.lean` is rejected as foreign
while all sixteen owned paths, including `README.md`, are accepted. A control not behaving exits
`2`; a real baseline byte change or foreign changed path exits `1`; unavailable git is setup exit
`2`.

**Limits.** EL8 checks package consistency, baseline bytes and path scope; it does not prove the
absence of ignored local files or of changes outside git-visible surfaces, and makes no runtime or
native claim.

## Limits

- No scenario reaches a network service, language model, live clock, entropy source or external
  filesystem outside the repository's own tracked inputs and `mktemp -d` scratch; the fixture
  rejects a temporary directory inside the repository and removes its scratch on exit.
- No scenario writes a tracked file. The base selector reads an isolated archive and stages no cut.
- Heavy EL1–EL5 checks execute serial builds and checker compilations; when driven on a bounded
  host they belong under a 16G no-swap memory scope, serially with no parallel builds.
- Watchdogs bound hangs only; they establish neither timing nor causality.
- Text, build, evaluated-model and axiom checks establish the abstract model and stated limits only;
  they are not a libuv, OS, backend, C-source, Lean/native ABI, compiler/FFI, refinement,
  weak-memory, linearizability, progress, liveness or timing proof and discharge no assumption or
  shared obligation.

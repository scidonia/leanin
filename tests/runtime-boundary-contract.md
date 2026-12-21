# The Lean runtime boundary contract — bounded model, registers, controls and base absence

This page fixes the checks on the bounded pure-Lean runtime-boundary model in
`LeanIn/Model/RuntimeBoundary.lean` (`LeanIn.Model.RuntimeBoundary`) and its standalone design page
`docs/design/19-runtime-boundary.md`. It covers the model build and compiled positive controls,
negative/refusal and mutation controls, the transitive axiom audit and source restrictions, the
assumption/limit register and documentation consistency detector, and the base absence
observation.

Every scenario acts on an external file, build or compile boundary. RB1–RB3 build the module with a
bounded serial `lake build LeanIn.Model.RuntimeBoundary` under the pinned toolchain and compile a
temporary Lean checker under `mktemp -d` outside the repository with `lake env lean`; RB4 parses
the design page and stripped model source without a build; RB5 reads an isolated archive of
`56fa1406853bf388fa41d2b491af3c15d4578075` (never the working tree) with file-presence and
stripped-source/heading detectors. No scenario reaches a network service, a language model, a live
clock or system entropy, and no scenario inspects private Lean process memory or calls a runtime or
native implementation.

All temporary copies, synthetic controls, compiled checkers, base archive and logs live under a
`mktemp -d` directory outside the repository that is removed on exit; no tracked file is written
outside this fixture and its Markdown page. One invocation runs one selected scenario.

The model is a bounded concrete/contract model. It is not a proof of any C source file or native
implementation, not a proof of the Lean runtime implementation, ABI mapping, compiler lowering or
external-call/FFI semantics, not a weak-memory, linearizability, progress/fairness or
concurrent-interleaving proof, and it discharges no refinement obligation. These limits are
explicit in the model docstring, the design page and the contract's limit register.

## Commands

From the repository root, through the development shell:

```bash
nix develop -c bash tests/runtime-boundary-contract.sh RB1
nix develop -c bash tests/runtime-boundary-contract.sh RB2
nix develop -c bash tests/runtime-boundary-contract.sh RB3
nix develop -c bash tests/runtime-boundary-contract.sh RB4
nix develop -c bash tests/runtime-boundary-contract.sh RB5
```

The fixture accepts exactly one of `RB1`, `RB2`, `RB3`, `RB4` or `RB5` as its single argument; any
extra argument, including `--base-root`, is a setup failure (exit `2`). The RB5 base selector
always creates an isolated archive with
`git archive 56fa1406853bf388fa41d2b491af3c15d4578075 | tar -x -C <mktemp -d outside repository>`.
It never mutates the repository or the archive and stages no cut.

The fixture invokes `lake build LeanIn.Model.RuntimeBoundary` and `lake env lean` with bounded
watchdogs (`LEANIN_RUNTIME_BOUNDARY_BUILD_WATCHDOG`, default 1800 seconds) inside the same serial
memory-capped execution scope as the outer command.

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation and same-run control of the selected scenario holds |
| `1` | the selected scenario's own relation failed (declaration set/count mismatch, evaluated field mismatch, record mismatch, source/register/document/base relation failure) |
| `2` | a setup failure before or beside the relation: a required path, record or capability set is missing, repeated or malformed; any extra argument including `--base-root`; a build or compile failed; a watchdog expired; a git/tar/archive failure; or a same-run detector/parser control did not hold |
| `3` | the base absence observation (RB5 only) ran on an isolated archive and printed the three separately named role records and both near-equivalent control records; no scenario red is reported |

Exit `2` is never a check result. Exit `3` is the base absence observation, not a scenario red and
not a setup failure.

## Records and parsing

The fixture prints one `rb1|...`/`rb2|...`/`rb3|...`/`rb4|...` record per relation group and per
same-run control, each ending `|done=1`, one `rb5|role=...` record per base-observation role and
one `rb5|role=equivalent-exposure-control` record per near-equivalent control. Records are
`|`-separated `key=value` fields with the scenario prefix first, `role=...` second and `done=1`
last. The parser requires exactly one nonempty occurrence of each checked field, unique keys, no
malformed token and no missing or duplicated record; malformed or duplicated records are exit `2`.

Relations bind compared values to named fields or to parsed Lean/document structures rather than
checking token presence in concatenated text: source theorem names are compared as exact sets
against the approved 56 public theorems and 4 private proof helpers; compiled checks bind the
positive state fields to the corresponding model computations; mutation fields are bound to the
named breaking-control definitions; axiom dependencies are collected per declaration; register ids,
classes, missing-dependency mappings and each §4 limit-id-to-description pair are parsed from both
the stripped Lean source and the §3/§4 markdown tables and compared as exact sets; relative links
are resolved from the owning page's
directory within the checked tree. Same-run controls feed malformed, near-miss and mutated copies
to the same detector and parser used for the real files; a control that fails to behave as required
is a setup failure (exit `2`).

## Limits

- RB1, RB2 and RB4 are deterministic build/compile/evaluation, stripped-source, document/register
  and parser checks over the tracked files and temporary copies. They establish declaration and
  relation agreement and same-run detector behavior; they cannot establish semantic coverage of the
  model or prove the prose is sufficient.
- RB3's axiom audit establishes only that every resolved theorem/helper declaration and its
  transitive axiom footprint stays within `{propext, Classical.choice, Quot.sound}` and that the
  stripped model source contains none of the forbidden tokens. It does not audit imported modules
  outside this model or prove the design page.
- RB4 checks structural cross-references, required sections and limit statements, exact register
  agreement and same-run negative controls only; it cannot establish semantic coverage, prove a
  refinement, discharge any obligation, observe runtime behavior or prove a native implementation.
- The watchdogs bound hangs only and establish neither timing nor causality.
- The base observation reads an isolated archive of `56fa1406853bf388fa41d2b491af3c15d4578075`; it
  does not build or execute base code. The archive's `ROADMAP.md` names the four planned paths as
  roadmap metadata only (`roadmapPathMatches=4`), while the documentation, Lean source, C source,
  test and lakefile surfaces contain zero occurrences of the candidate paths and registers
  (`treePathMatches=0`); both counts are reported separately. Equivalent exposure is a structural
  feature comparison over stripped model sources and documentation pages, with complete and partial
  near-equivalent controls; it cannot establish semantic equivalence of every possible adjacent
  description.

## Base-observation roles

At the nominated base revision `56fa1406853bf388fa41d2b491af3c15d4578075`, read from an isolated
archive outside the repository, the intended runtime-boundary model/contract/design boundary is
genuinely absent under any name and is recorded as `new surface`; no pre-fix assertion red is
manufactured, staged or waived, and no cut is created:

- **Absence evidence (`role=absence-evidence`).** The file-presence detector finds no
  `LeanIn/Model/RuntimeBoundary.lean`, no `tests/runtime-boundary-contract.md`, no
  `tests/runtime-boundary-contract.sh` and no `docs/design/19-runtime-boundary.md`. The
  stripped-source/heading detector finds no `namespace LeanIn.Model.RuntimeBoundary`, no
  `BoundaryAssumptionId`, `BoundaryLimitId`, `boundaryAssumptionRegister`, `boundaryLimitRegister`,
  `ShellState`, `ClassState`, `ForeachState` or `RootState`, and no `19-runtime-boundary.md` in the
  docs/Lean/C/tests/lakefile surfaces. The intended boundary — the standalone bounded
  `LeanIn.Model.RuntimeBoundary` module with its own external-class-registration/`foreach`/GC-root/
  borrowed-owned/destroy-finalizer model, named assumption/limit registers with missing
  dependencies, mutation/refusal controls and focused contract/design pair — is genuinely absent.
- **Detector-validity control (`role=detector-validity-control`).** The same file-presence detector
  on the same archive resolves `docs/design/13-runtime-contract.md`,
  `LeanIn/Model/RuntimeContract.lean`, `tests/lower-layer-contract.md` and
  `tests/lower-layer-contract.sh` as present. The same section/identifier detector resolves
  `## 2. Lean object ownership and reference counting` in `docs/design/13-runtime-contract.md`,
  `namespace LeanIn.Model.RuntimeContract`, `ObjState`, `objInitial_inv`, `AssumptionId`,
  `assumptionRegister` and `lean_mark_mt` in the base surfaces. This establishes that the detectors
  distinguish absent candidate paths and names from present adjacent model/contract surfaces.
- **Equivalent exposure (`role=equivalent-exposure`).** The archive's existing model and
  documentation content are compared by feature to the intended boundary with the same content
  detectors, not inferred only from candidate-path absence. On the stripped base
  `LeanIn/Model/RuntimeContract.lean` the model operand reports `existingModelShellState=1`
  (`ObjState` carrying `refs`, `marked`, `published`, `destroyed`, `finalized`, `drops`),
  `existingModelAssumptionRegister=1` (`AssumptionId`/`assumptionRegister`),
  `existingModelLimitRegister=0`, `existingModelExternalClassState=0`,
  `existingModelForeachRootState=0` and `existingModelRootCreditState=0`, for
  `existingModelEquivalentFeatures=2` against `requiredModelBoundaryFeatures=6`. On the base
  `docs/design/13-runtime-contract.md` the documentation operand reports
  `existingDocBoundaryScope=1`, `existingDocAssumptionRegister=1`,
  `existingDocExternalClassForeach=1`, `existingDocExplicitLimitRegister=0` and
  `existingDocStandaloneBoundaryPage=0`, for `existingDocEquivalentFeatures=3` against
  `requiredDocBoundaryFeatures=5`. An all-surface scan over every non-candidate Lean source
  (comments and strings stripped) and documentation page counts surfaces satisfying all six model
  features or all five documentation features under another name, independent of the literal
  `RuntimeBoundary`/`Boundary...` names: `equivalentSurfaces=0|equivalentBoundary=0`. Adjacent
  surfaces such as `LeanIn/Test/AxiomAudit.lean`, `LeanIn/Test/axiom-audit.sh`,
  `docs/design/09-proofs.md`, `tests/lower-layer-contract.*`, and the runtime shells mentioning
  empty/explicit `foreach` (`LeanIn/Runtime/LaneHandoff/Core.lean`,
  `LeanIn/Runtime/PinnedCell.lean`, `LeanIn/Runtime/VM.lean`) remain partial operands below the
  threshold, so no equivalent exposure exists under another name. The exact field-bound record is
  `rb5|role=equivalent-exposure|baseCommit=56fa1406853bf388fa41d2b491af3c15d4578075|runtimeContractPresent=1|contract13Present=1|lowerLayerFixturePresent=1|proofs09Present=1|runtimeShellsWithForeach=3|existingModelShellState=1|existingModelAssumptionRegister=1|existingModelLimitRegister=0|existingModelExternalClassState=0|existingModelForeachRootState=0|existingModelRootCreditState=0|existingModelEquivalentFeatures=2|requiredModelBoundaryFeatures=6|existingDocBoundaryScope=1|existingDocAssumptionRegister=1|existingDocExternalClassForeach=1|existingDocExplicitLimitRegister=0|existingDocStandaloneBoundaryPage=0|existingDocEquivalentFeatures=3|requiredDocBoundaryFeatures=5|equivalentSurfaces=0|equivalentBoundary=0|done=1`.

Same-run near-equivalent controls run on temporary copies of the isolated base archive under
`mktemp -d`. A complete alternate boundary — an alternately named Lean module with all six model
features (`AltAssumptionId`/`altAssumptionRegister`, `AltLimitId`/`altLimitRegister`/
`altMissingDependencies`, and structures carrying the required field sets) and an alternately named
documentation page with all five documentation features — must be detected as
`rb5|role=equivalent-exposure-control|case=near-equivalent-complete|equivalentSurfaces=2|equivalentBoundary=1|detected=1|done=1`.
A partial near-miss — an alternately named Lean module with five of six features (no limit register)
and an alternately named documentation page with four of five features (no standalone boundary page)
— must not be flagged and reports
`rb5|role=equivalent-exposure-control|case=partial-near-miss|equivalentSurfaces=0|equivalentBoundary=0|detected=1|done=1`.
A control that does not behave as required is a setup failure (exit `2`).

The base selector prints the three role records and both control records and exits `3`; it does
not stage a cut or assert a scenario failure. The same contract bytes run green on the final
worktree files.

## RB1 — Model build, declaration presence and compiled positive controls

**Actor.** A LeanIn maintainer or tooling check invoking `tests/runtime-boundary-contract.sh RB1`
from the repository root through the pinned development shell.

**Boundary.** The shell fixture invocation, its exit status, and `|`-separated `key=value` records.
The fixture builds `LeanIn.Model.RuntimeBoundary` under the pinned toolchain with a bounded serial
build, parses stripped source declarations, compiles a temporary Lean checker under `mktemp -d`
importing the built module, and runs it. It does not inspect private Lean process memory or call any
runtime/native implementation.

**Given.** The model file `LeanIn/Model/RuntimeBoundary.lean` is present and the pinned development
shell provides Lean and Lake.

**When.** The fixture runs `RB1`: it strips comments and strings from the model source, checks the
`module`/`public import Std`/`namespace LeanIn.Model.RuntimeBoundary` header, extracts the public
theorem set and private proof helpers, compares them to the approved declaration manifest, builds
`LeanIn.Model.RuntimeBoundary`, compiles and runs a temporary checker importing the module, and runs
the same detectors and parser on temporary near-miss copies and records.

**Then.** The source inventory record binds the stripped model source to the approved declaration
sets: `shellTheorems=22|classTheorems=9|foreachTheorems=9|rootTheorems=10|registerTheorems=6|totalTheorems=56|privateHelpers=4`
(public theorem names exact set equal to the approved 56; private helpers listed separately). The
copied header check binds `namespace LeanIn.Model.RuntimeBoundary` and `public import Std` to the
source file and rejects an extra or missing approved theorem or a wrong import. The compiled checker
binds every approved declaration and theorem constant (all 56 theorem names, 9 breaking-control
state names, and approved vocabulary/register names) through compiled `#check @...` reference
checks, and evaluates the model definitions to produce the positive model record:

`shellInitialRefs=1|shellInitialMarked=0|shellInitialInitialized=0|shellInitialPublished=0|shellInitialDestroyed=0|shellInitialFinalized=0|shellInitialResidual=1|shellInitialDrops=0|shellDestroyDrops=1|shellDestroyDestroyed=1|shellDestroyResidual=0|shellDoubleDestroyDrops=1|shellFinalizeDrops=1|shellDestroyThenFinalizeDrops=1|classInitialRegistered=0|classInitialRegistrations=0|classInitialForeachEmpty=1|foreachEmptyReported=0|foreachExplicitReported=2|rootInitialCredits=0|rootInitialDrops=0|rootInitialTotal=0`

Each field is bound to the corresponding computation of `shellInitial`, `ShellState.destroy`,
`ShellState.finalize`, `classInitial` (including `classInitial.foreachKind = .empty`),
`ForeachKind.reportedRoots` on empty and explicit `[3, 4]`, and `rootInitial`. The register
positive record binds the register definitions:

`assumptionCount=10|platformCount=5|dutyCount=5|limitCount=5|classCountMatch=1`

bound to lengths of `boundaryAssumptionRegister`, filtered classes via `boundaryAssumptionClass`,
and `boundaryLimitRegister`.

Same-run controls: a clean temporary copy of the model is accepted by the same header/inventory/
manifest detector; copies with an extra unapproved theorem, a missing renamed theorem or a wrong
import are rejected; malformed record copies (duplicate field, missing field, altered field value)
are rejected by the same parser/comparison.

**Focused command.** `nix develop -c bash tests/runtime-boundary-contract.sh RB1`.

**Exit status.** `0` all relations/controls hold; `1` scenario relation failure; `2`
setup/build/compile/watchdog/parser-control failure.

**Reachability.** `new surface` at `56fa1406853bf388fa41d2b491af3c15d4578075`; base observation roles
above. No pre-fix assertion red is used; green on the final bytes.

## RB2 — Negative, refusal and mutation controls

**Actor.** A LeanIn maintainer or tooling check invoking `tests/runtime-boundary-contract.sh RB2`.

**Boundary.** Fixture invocation, exit status and records; temporary Lean checker compiled against
the built module, evaluating breaking-control states and compiling references to all refusal and
mutation-rejection theorems; same-run negative controls on temporary copies/records under
`mktemp -d`. No runtime/native execution.

**Given.** The model module builds and contains the approved breaking-control definitions and
refusal/mutation-rejection theorems.

**When.** The fixture runs `RB2`: it parses the source theorem inventory, builds the module,
compiles a temporary checker referencing every refusal and mutation-rejection theorem and evaluating
the breaking-control fields, runs the stripped-source mutation-field detector over the real file
and temporary copies, and exercises the record parser controls.

**Then.** The compiled mutation record binds each breaking-control state's fields to its named
definition:

`shellUnmarkedPublished=1|shellUnmarkedMarked=0|shellDoubleDropDrops=2|shellEarlyFinalizeRefs=1|classDoubleRegistrations=2|classUnregisteredRegistered=0|foreachEmptyReported=1|foreachDroppedReported=1|rootDoubleCredits=2|rootAfterDestroyCredits=1`

each field bound to `shellMutUnmarkedPublish.*`, `shellMutDoubleDrop.*`,
`shellMutEarlyFinalize.*`, `classMutDoubleRegister.*`, `classMutUnregisteredCount.*`,
`foreachMutEmptyReportsPayload.*`, `foreachMutDroppedExplicitRoot.*`,
`rootMutDoubleRelease.*` and `rootMutCreditAfterDestroy.*`. The negative/refusal theorem record is
`refusalTheorems=10|mutationRejectionTheorems=9`, bound to the exact set
`unmarked_publish_refused`, `publish_after_destroy_refused`, `mark_after_destroy_refused`,
`retain_at_zero_refs_refused`, `owned_accept_zero_refs_refused`, `finalize_requires_quiescence`,
`class_conflicting_registration_refused`, `foreach_duplicate_root_refused`,
`root_double_release_refused`, `root_publish_after_destroy_refused` and the nine
`*_mutant_*_breaks` theorems; the checker references each constant and the fixture asserts the
parsed sets and counts.

Same-run mutant controls: a temporary copy of the model with `shellMutDoubleDrop` changed to
`drops := 1`, or `shellMutUnmarkedPublish` changed to `marked := true`, is rejected by the same
source mutation-field detector, which reports the mutated field mismatch; a clean temporary copy
and the real module are accepted. Record parser self-controls (duplicate field, missing field,
altered mutation value) are rejected by the same parser/comparison.

**Focused command.** `nix develop -c bash tests/runtime-boundary-contract.sh RB2`.

**Exit status.** `0` all relations/controls hold; `1` scenario relation failure; `2`
setup/build/compile/watchdog/parser-control failure.

**Reachability.** `new surface` at `56fa1406853bf388fa41d2b491af3c15d4578075`; base observation roles
above. Green on the final bytes.

## RB3 — Transitive axiom audit and source restrictions

**Actor.** A LeanIn maintainer or tooling check invoking `tests/runtime-boundary-contract.sh RB3`.

**Boundary.** Fixture invocation, exit status and records; stripped-source detector over
`LeanIn/Model/RuntimeBoundary.lean` and temporary copies; a temporary Lean checker compiled with
`lake env lean` using a local axiom audit (not editing `LeanIn/Test/AxiomAudit.lean` or
`LeanIn/Test/axiom-audit.sh`) that resolves each declaration in the source inventory in the
imported environment, collects transitive axioms and fails compilation outside
`{propext, Classical.choice, Quot.sound}`.

**Given.** The model module builds under the pinned toolchain and its stripped source contains the
approved 56 public theorems and 4 private proof helpers.

**When.** The fixture runs `RB3`: it builds the module, strips comments and strings from the model
source and scans it for forbidden tokens, compiles and runs the temporary axiom checker over all
public and private declarations, and runs same-run affirmative, clean, comment/string and near-miss
controls plus the seeded bad-axiom, sorry and nonexistent-theorem controls.

**Then.** The source restriction record is
`sorry=0|admit=0|axiom=0|externAttr=0|unsafe=0|ffi=0|io=0|libuv=0`, each field bound to the
stripped-source token detector scanning the real file (zero occurrences required). Affirmative
controls in the same run: a synthetic file containing each forbidden token is rejected by the same
detector with each count > 0; `@[extern]` in an existing tracked source and `sorry` in a synthetic
file are found by the same stripped detector as affirmative controls; a clean copy of the real
model is accepted; a comment/string-only token copy is ignored by stripping and accepted; a
near-miss copy with one injected forbidden token, and a copy with a forbidden token after a comment
and string, are rejected by the same detector. The axiom record is

`publicTheorems=56|privateHelpers=4|totalDeclarations=60|allowedAxioms=3|disallowedAxioms=0|sorryAx=0`

bound to the exact source declaration manifest (56 public theorem names plus private helpers
`shell_destroy_destroyed`, `shell_step_destroy_eq`, `shell_destroy_inv`, `shell_finalize_inv`,
resolved through the environment) and per-declaration `collectAxioms`; every declaration's
transitive axiom set is a subset of `{propext, Classical.choice, Quot.sound}`. Same-run controls: a
synthetic custom axiom plus dependent theorem is rejected and the diagnostic names both the theorem
and the offending axiom; a synthetic `sorry` reports `sorryAx` and is rejected; a nonexistent
theorem probe fails compilation; the clean module passes; records match the manifest
one-for-one with no duplicate, missing or extra names.

**Focused command.** `nix develop -c bash tests/runtime-boundary-contract.sh RB3`.

**Exit status.** `0` all relations/controls hold; `1` scenario relation failure; `2`
setup/build/compile/watchdog/parser-control failure.

**Reachability.** `new surface` at `56fa1406853bf388fa41d2b491af3c15d4578075`; base observation roles
above. Green on the final bytes.

## RB4 — Assumption/limit register and documentation consistency detector

**Actor.** A LeanIn maintainer or tooling check invoking `tests/runtime-boundary-contract.sh RB4`.

**Boundary.** Fixture invocation, exit status and records; deterministic parsing of
`docs/design/19-runtime-boundary.md`, stripped-source parsing of `LeanIn/Model/RuntimeBoundary.lean`,
and relative-link resolution from the owning page directory within the checked tree; no build or
execution is required for the document/register relations.

**Given.** Both `LeanIn/Model/RuntimeBoundary.lean` and `docs/design/19-runtime-boundary.md` are
present.

**When.** The fixture runs `RB4`: it parses the Lean inductive constructors, class mapping, register
lists and missing-dependency mapping from the stripped model source, parses the §3 assumption table
and §4 limit table from the design page, resolves the required relative links from `docs/design/`,
checks the six required sections, five required limit-term phrases, explicit no-claim statement and
contradictory-claim absence, and runs the same detector functions on temporary near-miss copies.

**Then.** The register consistency record is

`assumptionIds=10|platform=5|duty=5|limitIds=5|missingMappings=10|docAssumptionRows=10|docLimitRows=5|mappingMismatches=0|docClassMismatches=0`

bound to the exact parsed constructors and entries of `BoundaryAssumptionId`,
`boundaryAssumptionClass`, `boundaryAssumptionRegister`, `BoundaryLimitId`,
`boundaryLimitRegister` and `boundaryAssumptionMissingDependencies` versus the §3 assumption table
rows and §4 limit table rows: the five missing-dependency names (`noNativeRuntimeProof` for object
ABI/GC quiescence/mark-MT/external-class API and destroy-finalizer, `noCompilerBoundaryProof`,
`noWeakMemoryProof`, empty for registration-once/foreach-root/gc-root) must match exactly. The
limit-description record is

`limitIds=5|rowsParsed=5|idDescriptionMatches=5|mappingMismatches=0`

It binds each §4 table row's ID (first backticked cell) to its normalized description (second cell,
internal whitespace collapsed) against the required description for that exact ID:
`noCSourceProof` → "No C-source proof: the model does not prove `leanin-core/c/sync_core.c`, `c/lane_handoff_*.c`, `c/pinned_cell.c`, `c/netuv.c`, or any other C implementation.";
`noNativeRuntimeProof` → "No native implementation proof: the model does not prove a native runtime, shell, external-class, reference-count, GC or finalizer implementation.";
`noCompilerBoundaryProof` → "No Lean runtime/ABI/compiler/FFI semantics proof: the model does not prove Lean runtime ABI mapping, compiler lowering, wrapper refinement, or FFI semantics.";
`noWeakMemoryProof` → "No weak-memory, linearizability, progress/fairness or concurrent-interleaving proof; atomic once-registration and mark-before-publication are model transitions under named assumptions.";
`noObligationDischarge` → "No obligation discharge: no refinement or verification obligation is discharged by this model or its controls."
Missing, extra or duplicate rows or a swapped or mismatched description increment `mappingMismatches`
and fail the relation. The document requirements record is

`requiredSections=6|foundSections=6|requiredLimitTerms=5|foundLimitTerms=5|requiredLinkTargets=8|resolvedLinks=8|forbiddenClaims=0`

The six required `##` sections are §1 Scope and boundary; §2 Model states, transitions and table
mapping; §3 Named assumption register; §4 Explicit unverified limits; §5 Declaration map; §6
Verification pointers and shared updates. The five required limit terms are "no C-source proof",
"no native implementation proof", "no Lean runtime/compiler/FFI semantics proof", "no weak-memory
proof" and "no obligation discharge". The eight required links are the model, contract text and
fixture, adjacent `13-runtime-contract.md`, `09-proofs.md`, `../proof-strategy.md`,
`../decisions.md`, and the shared `leanin-core/LeanInCore/Model/RuntimeContract.lean` surface, each resolved from `docs/design/`
to an existing tracked path. The detector also requires the explicit no-claim statement and the
absence of contradictory proof, discharge or public-API claims in the page body.

Same-run controls: near-miss temporary copies with a required section removed/moved, a limit phrase
removed, a register row id/class/mapping altered, a contradictory "proves the C source" or
"discharges the obligation" claim injected, or a link target broken are rejected by the same
detector with the mismatching field named; a temporary copy exchanging the description cells of
the `noCSourceProof` and `noObligationDischarge` rows while keeping their IDs in place is rejected
as
`rb4|role=detector-control|case=swapped-limit-description|idDescriptionMatches=3|mappingMismatches=2|rejected=1|done=1`;
the clean real page and a clean copy are accepted with `idDescriptionMatches=5|mappingMismatches=0`;
an absent `docs/design/19-runtime-boundary.md` is a setup failure (exit `2`).

**Focused command.** `nix develop -c bash tests/runtime-boundary-contract.sh RB4`.

**Exit status.** `0` all relations/controls hold; `1` scenario relation failure; `2`
setup/parser/detector/control failure.

**Reachability.** `new surface` at `56fa1406853bf388fa41d2b491af3c15d4578075`; base observation roles
above. Green on the final bytes.

## RB5 — Base absence observation at `56fa1406853bf388fa41d2b491af3c15d4578075`

**Actor.** A LeanIn maintainer or tooling check invoking `tests/runtime-boundary-contract.sh RB5`.

**Boundary.** Fixture invocation, exit status and role/control records; an isolated base archive
outside the repository extracted with `git archive 56fa1406853bf388fa41d2b491af3c15d4578075 |
tar -x -C <mktemp -d>`, read only through file-presence and stripped-source/heading/identifier/
feature detectors. Any extra argument, including `--base-root`, is a setup failure (exit `2`). The
repository is never mutated and no cut is staged.

**Given.** The base revision `56fa1406853bf388fa41d2b491af3c15d4578075` is available to `git` and
`tar`; the fixture creates its own isolated archive under `mktemp -d` outside the repository.

**When.** The fixture runs `RB5`: it extracts the isolated base archive, runs the absence detector
for the candidate paths and registers, runs the same file/section/identifier detectors on present
adjacent files, counts runtime shells mentioning `foreach`, compares existing model and
documentation content features to the intended boundary, scans all non-candidate surfaces for a
complete equivalent boundary under another name, and runs the same scan on temporary copies for the
complete near-equivalent and partial near-miss controls.

**Then.** Three separately named role records and both near-equivalent control records are printed
and each relation holds:

- `rb5|role=absence-evidence|baseCommit=56fa1406853bf388fa41d2b491af3c15d4578075|modelPresent=0|contractMdPresent=0|contractShPresent=0|docPresent=0|namespaceMatches=0|assumptionIdMatches=0|limitIdMatches=0|shellStateMatches=0|classStateMatches=0|foreachStateMatches=0|rootStateMatches=0|sourceNameMatches=0|roadmapPathMatches=4|treePathMatches=0|done=1`
  — absence fields bound to the archive file-presence/identifier detectors; the roadmap metadata
  count is bound to the four planned paths in `ROADMAP.md`, reported separately from zero
  candidate-tree occurrences.
- `rb5|role=detector-validity-control|baseCommit=56fa1406853bf388fa41d2b491af3c15d4578075|contract13Present=1|modelPresent=1|fixtureMdPresent=1|fixtureShPresent=1|section2Matches=1|namespaceMatches=1|objStateMatches=1|objInitialInvMatches=1|assumptionIdMatches=1|assumptionRegisterMatches=1|markMtMatches=1|done=1`
  — the same detectors resolve the present adjacent files, heading and identifiers in the same
  archive.
- `rb5|role=equivalent-exposure|baseCommit=56fa1406853bf388fa41d2b491af3c15d4578075|runtimeContractPresent=1|contract13Present=1|lowerLayerFixturePresent=1|proofs09Present=1|runtimeShellsWithForeach=3|existingModelShellState=1|existingModelAssumptionRegister=1|existingModelLimitRegister=0|existingModelExternalClassState=0|existingModelForeachRootState=0|existingModelRootCreditState=0|existingModelEquivalentFeatures=2|requiredModelBoundaryFeatures=6|existingDocBoundaryScope=1|existingDocAssumptionRegister=1|existingDocExternalClassForeach=1|existingDocExplicitLimitRegister=0|existingDocStandaloneBoundaryPage=0|existingDocEquivalentFeatures=3|requiredDocBoundaryFeatures=5|equivalentSurfaces=0|equivalentBoundary=0|done=1`
  — the existing model and documentation operands report the feature comparison above and no
  complete equivalent surface exists under another name (`equivalentSurfaces=0|equivalentBoundary=0`);
  `runtimeShellsWithForeach` binds to the count of the three named shell files containing `foreach`.
- `rb5|role=equivalent-exposure-control|case=near-equivalent-complete|equivalentSurfaces=2|equivalentBoundary=1|detected=1|done=1`
  — an alternately named complete Lean module and documentation page added to a temporary copy of
  the archive are detected as two equivalent surfaces.
- `rb5|role=equivalent-exposure-control|case=partial-near-miss|equivalentSurfaces=0|equivalentBoundary=0|detected=1|done=1`
  — an alternately named partial Lean module (five of six features) and documentation page (four of
  five features) added to a temporary copy are not flagged.

The role and control records are parsed for exactly the named fields; a malformed, repeated,
missing or extra field is exit `2`. The same contract bytes are used unchanged for the base run and
the final-tree RB1–RB4 runs.

**Focused command.** `nix develop -c bash tests/runtime-boundary-contract.sh RB5`.

**Exit status.** `0` not used for RB5; `1` base absence/control/exposure relation failed; `2`
setup/git/tar/archive/watchdog/record parser failure, including any `--base-root` or other extra
argument; `3` successful base absence observation with the three role records and both
near-equivalent control records and no staged cut.

**Reachability.** `new surface` at `56fa1406853bf388fa41d2b491af3c15d4578075`, directly observing the
absence-evidence, detector-validity-control and equivalent-exposure roles. No expected failure red;
absence, not a scenario assertion red, is recorded.

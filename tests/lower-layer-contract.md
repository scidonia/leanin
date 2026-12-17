# The lower-layer runtime contract and Lean protocol model — sections, documents, capabilities, declarations and registers

This page fixes the checks on the backend-neutral lower-layer runtime contract in
`docs/design/13-runtime-contract.md` and the pure Lean protocol model and trusted-base register in
`LeanIn/Model/RuntimeContract.lean` (`LeanIn.Model.RuntimeContract`). It covers the contract's
required sections and section-scoped normative wording, the backend-neutral capability seam
(`CapabilitySeam`/`CapabilityKind`), the linked owned documents (`docs/interface.md`,
`docs/primitive-theory.md`, `docs/proof-strategy.md`, `docs/decisions.md`), the model build,
declarations, corrected protocol semantics, axiom audit and source restrictions, and the
assumption/obligation register plus non-goals.

Every scenario acts on an external file, build or compile boundary. LL1, LL2, LL3 and LL5 read
tracked documentation and Lean source files through named parsers and synthetic copies; LL4 builds
`LeanIn.Model.RuntimeContract` under the pinned Lean toolchain and compiles a temporary Lean checker
that imports the module. No scenario reaches a network service, a language model or a live clock.
All temporary copies, extracted sections, checker source and logs live under a `mktemp -d`
directory removed on exit; no tracked file is written outside this fixture and its Markdown page.
One invocation runs one selected scenario.

## Commands

From the repository root, through the development shell:

```bash
nix develop -c bash tests/lower-layer-contract.sh LL1
nix develop -c bash tests/lower-layer-contract.sh LL2
nix develop -c bash tests/lower-layer-contract.sh LL3
nix develop -c bash tests/lower-layer-contract.sh LL4
nix develop -c bash tests/lower-layer-contract.sh LL5
nix develop -c bash tests/lower-layer-contract.sh base
nix develop -c bash tests/lower-layer-contract.sh base --base-root /absolute/path/to/isolated/base/archive
```

The base selector either creates an isolated archive with
`git archive d881a86cdc12686f1e4464161604eec9bcb9d1fa | tar -x -C <mktemp -d outside repository>`
or reads the absolute directory supplied by `--base-root`. It never mutates the repository and
stages no cut.

LL4 builds `LeanIn.Model.RuntimeContract` with `lake build LeanIn.Model.RuntimeContract` under the
pinned development-shell toolchain, bounded by the build watchdog, and compiles the temporary checker
with `lake env lean` bounded by the same watchdog. The source detector strips Lean comments and
strings before searching the source bytes.

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds |
| `1` | the selected scenario's own `Then` relation failed |
| `2` | a setup failure before the `Then`: a required path, section, record or capability set is missing, repeated or malformed; a build or compile failed; a watchdog expired; or a same-run positive or negative detector control did not hold |
| `3` | the base absence observation ran on an isolated archive whose candidate contract/model/fixture paths are absent: the three separately named role records are printed and no scenario assertion is reported |

Exit `2` is never a check result. Exit `3` is the base absence observation, not a scenario red and
not a setup failure.

## Records and parsing

The fixture prints one `ll1|...`/`ll2|...`/`ll3|...`/`ll4|...`/`ll5|...` record per control or
relation group, each ending `|done=1`, and one `lower-layer-contract|role=...` line per base role.
Records are `|`-separated `key=value` fields; a field helper requires one nonempty occurrence.
Relations bind compared values to named fields or to parsed document/Lean structures rather than
checking token presence in concatenated text: sections are extracted by exact `##` heading and
searched only in their own body; capability operations are bound across the §8 table and the model's
`CapabilitySeam` field and `CapabilityKind` constructor; markdown links are resolved from the owning
page's directory; register ids are parsed from the §9 table/list and Lean constructors/register
lists and compared as exact sets; theorem axiom dependencies are parsed per theorem name.

The fixture validates every malformed record before comparing fields. A removed or moved required
fragment, a synthetic `uv_loop_t` seam, a broken relative link, a missing anchor, a nonexistent
theorem probe, a custom axiom, a `sorry` source and a discharged-marker or removed-row register copy
are same-run controls: each must be rejected by the same detector the scenario uses, while a valid
copy and the real files must be accepted. A control that fails to behave as required is a setup
failure (exit `2`).

## Limits

- LL1, LL2, LL3 and LL5 are deterministic text/structure checks over the tracked files. They show the
  required wording and bindings are present in their owning sections and the linked files agree;
  they do not prove the prose is mathematically sufficient.
- LL4 checks the pure abstract protocol model's declarations, kernel-checked theorems, the listed
  semantic evaluations and the axiom dependency sets of the required theorems/witnesses. It does not
  prove the existing C state machines, refinement to the Lean wrappers, linearizability or a
  weak-memory property; those remain the recorded refinement obligations.
- The watchdogs bound hangs only and establish neither timing nor causality.
- The base observation reads an isolated archive of `d881a86cdc12686f1e4464161604eec9bcb9d1fa`; it
  does not build or execute base code. The archive's `ROADMAP.md` names the planned
  `docs/design/13-runtime-contract.md` path as roadmap metadata, while the documentation, Lean
  source, C source, test and lakefile surfaces contain zero occurrences; the record reports both
  counts separately.

## Base-observation roles

At the nominated base revision `d881a86cdc12686f1e4464161604eec9bcb9d1fa`, read from an isolated
archive outside the repository, the lower-layer contract/model boundary is absent:

- **Absence evidence (`role=absence-evidence`).** The file-presence detector finds no
  `docs/design/13-runtime-contract.md`, no `LeanIn/Model/RuntimeContract.lean`, and no
  `tests/lower-layer-contract.md`/`.sh`. The section-heading and literal-search detector finds no
  lower-layer contract heading, no `LeanIn.Model.RuntimeContract` namespace, no `AssumptionId`,
  `assumptionRegister`, `ObligationId`, `obligationRegister` or `CapabilitySeam`, and no occurrence
  of `13-runtime-contract.md` in the docs/Lean/C/tests/lakefile surfaces. The intended boundary — a
  backend-neutral lower-layer contract document paired with a pure Lean protocol model and closed
  assumption/refinement-obligation register — is genuinely absent under any name.
- **Detector-validity control (`role=detector-validity-control`).** The same file-presence detector
  resolves `docs/design/12-machine-spec.md` and `LeanIn/Model/Ordering.lean`. The same
  section-heading/literal detector resolves `## What this chapter is` and the byte-pinned sentence
  `The machine entry is the compiler's target.` in `12-machine-spec.md`, and `module`,
  `namespace LeanIn.Model.Ordering` and the byte-pinned theorem
  `foreign_push_keeps_ticket_queued_ready_or_resolved` in `Ordering.lean`. The same heading/identifier
  detectors also resolve base `docs/decisions.md` D37, base `docs/interface.md`'s awaitability
  heading, the seven base `docs/primitive-theory.md` A1–A7 rows, and `uv_loop_t` in base
  `c/netuv.c`. This establishes that the detectors distinguish absent contract/model paths from
  present design, model and implementation surfaces.
- **Equivalent exposure (`role=equivalent-exposure`).** The base surfaces that mention adjacent
  concepts are inspected with the same detectors: `docs/design/12-machine-spec.md` is the
  executor/machine specification; `docs/primitive-theory.md` has `## Native sync core`,
  `## Lane-handoff native cores and wake adapters` and the A1–A7 rows; `docs/decisions.md` has D36
  and D37; `tests/native-sync-contract.md` and `tests/lane-handoff-core-contract.md` test current
  implementations; and `LeanIn/Runtime/Io.lean`/`c/netuv.c` are the current libuv-backed runtime.
  None is a backend-neutral lower-layer contract paired with a pure Lean protocol model and closed
  assumption/refinement-obligation register; at base there is no `CapabilitySeam`, no uniform
  contract model namespace and no contract/assumption register. No equivalent exposure exists under
  another name.

The base selector prints the three records and exits `3`; it does not stage a cut or assert a
scenario failure. The same contract bytes run green on the final worktree files.

## LL1 — Contract document required sections and section-scoped term relations

**Actor.** A LeanIn maintainer/tooling check reading the tracked contract document through the
fixture's section parser.

**Boundary.** `docs/design/13-runtime-contract.md` on disk (the tracked documentation surface; no
internal Lean or C call).

**Given.** The contract page is present; the fixture parses it into `##` sections by exact heading
and provides a section-scoped matcher over each section body between its heading and the next `##`
heading.

**When.** The fixture runs `LL1`: it extracts each required section, evaluates the expected
relations, runs a same-run positive control on the real document, and runs negative near-miss copies
under `mktemp -d` in which a required corrected fragment is moved from its section to another
section or a contradictory phrase is injected.

**Then.** The ten required sections exist exactly once and in order (§1 scope/orientation/Lean-native
boundary, §2 ownership/reference counting, §3 atomic publication/slot reuse, §4 waiter
registration/park/unpark/targeted wake, §5 bounded primitives, §6 close/drain/backpressure/refusal/
result vocabulary, §7 callback/threading/no-allocation fast paths, §8 backend-neutral event-loop/I/O
capability seam, §9 trusted-base assumptions/refinement obligations, §10 non-goals/boundary). Each
term is bound to its owning section body: §1 binds the policy that stays in Lean; §2 binds
borrowed/owned, `lean_mark_mt`, `lean_inc`/`lean_dec`, idempotent destroy/finalizer and the corrected
refusal fragment while forbidding `dropped on refusal`; §3 binds the slot lifecycle, ordering,
reuse preconditions and tombstone/close; §4 binds the waiter phases, wake-is-a-hint, no-lost-wake,
arm bit and both corrected per-route/strict-route fragments; §5 binds positive capacity,
accepted = drained + buffered and the corrected mutex/semaphore fragment while forbidding the
retired held-count/refusal identifiers; §6 binds the close lifecycle, idempotent close preserving
buffered items, sticky/recoverable refusal classes and both corrected close/drain fragments; §7
binds callback boundaries, no Lean work under a native lock and the corrected fast-path fragment;
§8 binds the capability names and no-libuv-types/libuv-as-adapter statements; §9 binds the 10
assumption ids, 8 obligation ids, undischarged obligations and issue links `#125`, `#188`, `#214`,
`#215`, `#216`; §10 binds the non-goals. The moved-fragment and contradictory-wording copies must
be rejected by the same matcher; the real document must be accepted.

**Why.** A reader must find each normative boundary in the section that owns it, and the corrected
mutex/semaphore, route/fallback, refusal, close/drain and fast-path statements must not be omitted or
contradicted by old wording.

## LL2 — Backend capability seam contains no adapter types and records libuv only as one adapter

**Actor.** A LeanIn maintainer/tooling check inspecting the contract's capability seam and the Lean
model's abstract capabilities.

**Boundary.** `docs/design/13-runtime-contract.md` §8 capability seam definitions/table and
`LeanIn/Model/RuntimeContract.lean`'s `CapabilitySeam`/`CapabilityKind` region.

**Given.** The contract §8 and model capability region are present; the fixture splits §8 at its
`What is not in the seam.` note, has an adapter-library identifier detector (`uv_*`, `libuv`) and an
adapter-note matcher.

**When.** The fixture runs `LL2`: it extracts the §8 seam definitions (before the adapter note), the
adapter note (from the note to the end of §8) and the model capability region, binds the 14
operations across both files, and runs same-run synthetic controls.

**Then.** The §8 seam definitions and the model region contain zero adapter-library identifiers and
declare the abstract parameters `Loop`, `Handle`, `Token`, `Listener`, `Stream`, `Bytes`. Each of the
14 capability operations (`readinessRegister`, `readinessCancel`, `cancel`, `closeHandle`,
`timerArm`, `timerCancel`, `clockNow`, `wakeCrossThread`, `listenerBind`, `listenerAccept`,
`streamConnect`, `streamRead`, `streamWrite`, `streamClose`) is bound to its §8 table entry and its
model `CapabilitySeam` field and `CapabilityKind` constructor. Cancellation/close ordering is present
in §8 and `IoPhase`/`IoHandleState` in the model. The adapter note sits outside the seam
definitions, states `libuv is one adapter`, references `c/netuv.c`/`LeanIn/Runtime/Io.lean`, and says
`epoll`, `io_uring` and `kqueue` remain future possibilities. A synthetic seam containing
`uv_loop_t` is rejected by the same detector; a synthetic seam with the required capability names and
a libuv-as-adapter sentence outside the seam definitions is accepted. A missing capability or
malformed section/record is a setup failure (exit `2`), not a pass.

**Why.** The issue requires an explicit backend-neutral seam that mentions no libuv types while
recording libuv only as the first adapter, and the detector must distinguish a seam that names libuv
types from one that merely names the adapter.

## LL3 — Linked owned documents agree with contract and model references and preserved anchors

**Actor.** A LeanIn maintainer/auditor reading the linked owned pages for consistency with the
contract and model.

**Boundary.** `docs/interface.md`, `docs/primitive-theory.md`, `docs/proof-strategy.md` and
`docs/decisions.md` in the worktree, plus their relative markdown link targets.

**Given.** The linked-doc updates and contract/model files are present; the fixture parses
paragraphs/sections, relative markdown link targets, headings, register names and issue references.

**When.** The fixture runs `LL3`: it extracts each owned page's relevant block, resolves relative
links from `docs/`, binds register names and ids to the model declarations, checks preserved anchors,
runs the interface no-replacement and decisions fallback-phrase relation helpers on the real
documents, and runs same-run controls on temporary copies.

**Then.**
- `docs/interface.md` has the lower-layer runtime contract paragraph linking
  `design/13-runtime-contract.md` and `../LeanIn/Model/RuntimeContract.lean`, both resolving to
  existing files; it states design documentation, not a new public API route, that scheduler policy,
  cancellation claims, typed outcomes, route selection and lifecycle stay in Lean, and that libuv is
  only one adapter with no libuv types in the seam and no libuv replacement claim; the no-replacement
  relation helper requires a negative claim (such as `no libuv replacement`) and rejects any positive
  replacement claim. Its existing
  awaitability table, refusal-message section, refusal message anchor, and public promise rows
  (`LeanIn.Task.Sync.Mutex.lock`, `LeanIn.Task.Sync.Mutex.unlock`,
  `LeanIn.Task.Sync.Semaphore.acquire`) remain present.
- `docs/primitive-theory.md` has the lower-layer contract/assumption-register section linking the
  contract, model and D38; it names the register data/theorems and all 10 assumption and 8 obligation
  ids, bound to the model's `AssumptionId`/`assumptionRegister`/`ObligationId`/`obligationRegister`
  declarations, states obligations are undischarged, and keeps the existing A1–A7 rows, native sync
  core section and lane-handoff section present.
- `docs/proof-strategy.md` has the D38 trusted-base/refinement-obligation paragraph linking the
  contract and model, names the 8 obligations and states they are not discharged by the model for
  the later cleanroom layer; its TCB heading/rows, P8 refinement row and `§4` refinement anchor
  remain present.
- `docs/decisions.md` has headings D0–D39 present once each in order with D38 after D37 and D39 after
  D38 (D37 and D38 remain historical entries); D38 links the contract and model paths, records the
  non-goals (no Sealean/zigolean, no scheduler/cancellation policy moved out of Lean, no libuv
  replacement, libuv one adapter, no libuv types in the seam), references issues `#125`, `#188`,
  `#214`, `#215`, `#216`, and contains the corrected per-route/strict-owner fallback wording; D39 is
  the last `Dxx` heading before `## Open`, and the `## Open` note names D39 as the register's last
  entry. The fallback-phrase
  helper requires the corrected phrase
  `targeted wake with per-route fallback/refusal (strict owner routes never shared fallback)` and
  rejects the retired phrase `targeted wake with shared fallback/refusal`.
- Same-run controls through the same helpers: a valid copy is accepted; a copy with a broken
  relative link is rejected; a copy with a missing awaitability heading is rejected; a synthetic
  interface paragraph making a positive replacement claim (`replaces libuv`) is rejected by the
  no-replacement helper, a synthetic paragraph carrying `no libuv replacement` is accepted, and one
  lacking the negative statement is rejected; a copy of `docs/decisions.md` carrying the retired
  fallback phrase is rejected by the fallback-phrase helper, a copy carrying the corrected phrase
  with the retired phrase absent is accepted, and a copy with the corrected phrase removed is
  rejected; a decisions copy with the D38 heading removed is rejected by the heading-order helper,
  a copy with the D39 heading removed is rejected by the heading-order and last-entry helpers, a
  copy with a later `Dxx` heading before `## Open` is rejected by the heading-order and last-entry
  helpers, and a copy whose `## Open` last-entry literal names D38 instead of D39 is rejected by the
  last-entry helper, while a valid decisions copy is accepted by both helpers. The real
  `docs/interface.md` paragraph and `docs/decisions.md` are run through the
  helpers for the positive-control check, and each control record is printed only after its helper
  result is observed.

**Why.** The owned docs must agree with the contract and model without weakening existing public
promises, axioms, TCB rows, the D0–D39 heading order or the D37/D38 historical checks; link-target
resolution and heading/register bindings establish agreement rather than token presence.

## LL4 — Model build, required declarations/behavior and built-in-only axiom audit

**Actor.** A LeanIn maintainer/checker building the repository model and compiling a temporary Lean
checker against it.

**Boundary.** The `LeanIn.Model.RuntimeContract` module built through the pinned toolchain and a
temporary Lean checker under `mktemp -d` importing the module and inspecting declarations, axioms
and pure definitions.

**Given.** The pure model module is present under the `LeanIn.Model` library glob; the fixture has a
temporary checker template, an axiom-record parser and a stripped-source detector.

**When.** The fixture runs `LL4`: `lake build LeanIn.Model.RuntimeContract` with the build watchdog,
compiles the temporary checker with `lake env lean`, evaluates the behavior records and runs the
source/axiom controls.

**Then.** The module builds with no errors or `sorry`; the stripped-source detector finds zero
`sorry`, zero `axiom` declarations, zero `@[extern]`/FFI, zero `IO` tokens and zero `libuv`/`uv_`
identifiers in `RuntimeContract.lean`, with affirmative controls finding `@[extern]` in
`LeanIn/Task/Sync.lean` and `sorry` in a synthetic file. The checker confirms all required
vocabulary and every named theorem/witness/invariant for object ownership, slots, wake routing,
bounded primitives, refusal/close, threading/fast path, capability/I/O seam and the registers,
including the borrowed/owned handoff vocabulary `HandoffOutcome`, `HandoffResult`, `HandoffStep`,
`HandoffInv` and `badBorrowedRefusalDrop`/`badOwnedAcceptDoubleStore`, and every handoff theorem
and witness: `handoff_step_inv`, `borrowed_publish_retains_once_witness`,
`borrowed_refusal_keeps_reference_witness`, `owned_publish_stores_once_witness`,
`owned_refusal_returns_reference_witness`, `handoff_unmarked_publish_refused`,
`borrowed_refusal_drop_breaks_invariant` and `owned_accept_double_store_breaks_invariant`.
Evaluated/checked behavior shows: `SemState.initial 1` then unmatched release yields available
`permits = 2` (released count 1, no refusal), two acquires yield `permits = 0` with both accepted,
and the third acquire is refused/blocked with `blocked = 1`; a closing mailbox with a buffered item
settles to `blocked` and stays `closing`; strict-route owner refusal increments
`refusedOwnerWakes` and leaves `fallbackWakes` unchanged, while generic fallback refusal increments
both; and the strict-no-fallback breaking control (`refuseOwnerWithFallback`) violates strictness
(`fallbackWakes = 1`). Same-run compiled Lean examples over `HandoffStep` prove each branch's
fields: borrowed acceptance has `retained = 1`, `stored = 1`, `dropped = 0`, `returned = false`,
`state.refs = s.refs + 1`, published and marked; owned acceptance has `retained = 0`, `stored = 1`,
`dropped = 0`, `returned = false`, `refs` unchanged, published and marked; both refusals have
`outcome = refused`, `refs`/`drops`/`published` unchanged, `retained = dropped = stored = 0` and
`returned = true`, and a borrowed refusal with `preMark = true` leaves `state.marked = true` while
`refs` is unchanged; the breaking controls are compile-checked at `badBorrowedRefusalDrop.dropped =
1` and `badOwnedAcceptDoubleStore.stored = 2`, and the parsed `ll4|role=model-behavior|case=obj-handoff|...|done=1`
record validates those named fields in the shell. The axiom audit confirms every required
theorem/witness depends only on a subset of `{propext, Classical.choice, Quot.sound}` and contains
no `sorryAx`. Same-run controls: a synthetic custom axiom is detected and rejected by the same
auditor; a synthetic `sorry` reports `sorryAx` and is rejected; a nonexistent theorem probe fails
compilation. Missing/failed declarations, build/compile failure, malformed checker records or
failed controls are setup failures (exit `2`).

**Why.** The contract's Lean model must build under the repository gate with no `sorry`, no new
axioms outside Lean built-ins, no FFI/IO side effects and corrected public semantics; the axiom audit
with a negative control establishes the boundary.

## LL5 — Assumption/obligation register completeness and non-goals

**Actor.** A LeanIn maintainer/auditor comparing the contract's trusted-base/obligation register and
non-goals with the Lean model register and issue requirements.

**Boundary.** `docs/design/13-runtime-contract.md` §9–§10 and
`LeanIn/Model/RuntimeContract.lean`'s `AssumptionId`/`assumptionRegister`/`ObligationId`/
`obligationRegister`/`obligationDischarged` declarations and model docstring non-claims.

**Given.** The contract §9 table/obligation list, §10 non-goals and Lean register declarations are
present; the fixture parses both files.

**When.** The fixture runs `LL5`: it extracts the §9 table rows and numbered obligation list, parses
the Lean constructors and register lists, checks cross-file id equality, register sizes/theorems,
undischarged facts and §10 non-goals, and runs same-run negative controls on copies.

**Then.** The 10 trusted-base ids (`c11AtomicOrdering`, `c11AtomicLifetime`, `pthreadMutex`,
`pthreadCondvar`, `pthreadThreads`, `leanRuntimeRefcount`, `leanMarkMt`, `leanExternalClass`,
`leanRuntimeAllocatorGc`, `leanRuntimeFinalizer`) are present exactly once in the §9 table and are
the exact `AssumptionId` constructors and `assumptionRegister` list (10 total, with
`assumptionRegister_nodup`/`assumptionRegister_complete`). The 8 obligations (`objectOwnership`,
`atomicPublication`, `waiterProtocol`, `boundedPrimitives`, `closeDrainVocabulary`,
`callbackBoundary`, `ioCapabilitySeam`, `leanPolicyBoundary`) are present as a numbered list in §9
and are the exact `ObligationId` constructors and `obligationRegister` list (8 total, with
`obligationRegister_nodup`/`obligationRegister_complete`). `register_sizes` states
`assumptionRegister.length = 10` and `obligationRegister.length = 8`; `obligationDischarged` returns
`false`; `no_obligation_discharged` states `obligationDischarged o = false`; §9 says obligations
remain open/not discharged and makes no weak-memory or refinement proof claim; the model docstring
non-claims state the model is not a proof of the existing C implementation, not a refinement claim
and not a weak-memory proof, with all obligations marked undischarged. §10 covers all listed
non-goals (no Sealean/zigolean implementation; no scheduler/cancellation policy moved out of Lean;
no libuv replacement and no libuv types in the seam; libuv one adapter with epoll/io_uring/kqueue
future; no runtime implementation edits; no new Lean axioms beyond Lean built-ins, no `sorry`, no
`@[extern]`, no FFI/IO; no public API/README/CLI/performance claim). §9 references issues `#125`,
`#188`, `#214`, `#215`, `#216` and the owned cross-doc pages. A temporary copy with one assumption
row removed is rejected by the same detector, and a copy with `obligationDischarged` changed to
`true` is rejected; the real files are accepted.

**Why.** The issue requires an explicit trusted-base inventory naming C11 atomics/pthreads/Lean
runtime RC/GC/allocator limits, undischarged refinement obligations and recorded non-goals, with the
contract and model register agreeing item-for-item.

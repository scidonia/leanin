# The lower-layer runtime contract and Lean protocol model — sections, documents, capabilities, declarations and registers

This page fixes the checks on the backend-neutral lower-layer runtime contract in
`docs/design/13-runtime-contract.md` and the pure Lean protocol model and trusted-base register in
`leanin-core/LeanInCore/Model/RuntimeContract.lean` (`LeanInCore.Model.RuntimeContract`), with the concrete `sync_core` model in `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` (`LeanInCoreProofs.Model.SyncCoreConcrete`). It covers the contract's
required sections and section-scoped normative wording, the backend-neutral capability seam
(`CapabilitySeam`/`CapabilityKind`), the linked owned documents (`docs/interface.md`,
`docs/primitive-theory.md`, `docs/proof-strategy.md`, `docs/decisions.md`), the model build,
declarations, corrected protocol semantics, axiom audit and source restrictions, and the
assumption/obligation register plus non-goals.

Every scenario acts on an external file, build or compile boundary. LL1, LL2, LL3, LL5 and LL6
read tracked documentation and Lean source files through named parsers and synthetic copies; LL4
builds `LeanInCore.Model.RuntimeContract` and `LeanInCoreProofs.Model.SyncCoreConcrete` under the pinned Lean toolchain and compiles a temporary
Lean checker that imports the modules. No scenario reaches a network service, a language model or a
live clock.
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
nix develop -c bash tests/lower-layer-contract.sh LL6
nix develop -c bash tests/lower-layer-contract.sh base
nix develop -c bash tests/lower-layer-contract.sh base --base-root /absolute/path/to/isolated/base/archive
```

The base selector either creates an isolated archive with
`git archive d881a86cdc12686f1e4464161604eec9bcb9d1fa | tar -x -C <mktemp -d outside repository>`
or reads the absolute directory supplied by `--base-root`. It never mutates the repository and
stages no cut.

LL4 builds `LeanInCore.Model.RuntimeContract` with `lake build LeanInCore.Model.RuntimeContract` from
`leanin-core/` and `LeanInCoreProofs.Model.SyncCoreConcrete` with
`lake build LeanInCoreProofs.Model.SyncCoreConcrete` from `leanin-core-proofs/` under the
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

The fixture prints one `ll1|...`/`ll2|...`/`ll3|...`/`ll4|...`/`ll5|...`/`ll6|...` record per
control or relation group, each ending `|done=1`, and one `lower-layer-contract|role=...` line per
base role. Records are `|`-separated `key=value` fields; a field helper requires one nonempty
occurrence.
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

LL6 extracts the formal-impact paragraph from §9 of `docs/design/13-runtime-contract.md`, the
formal-impact bullet from §10, and the formal-impact paragraph from §2 of `docs/proof-strategy.md`
within its own section body, normalizes paragraph whitespace, requires the named terms and
dispositions inside each extracted block, and resolves the relative coverage-map and model links
from the owning page's directory within the checked tree. A missing linked map file inside a
temporary tree is a scenario assertion failure (exit `1`), not a setup failure.

## Limits

- LL1, LL2, LL3, LL5 and LL6 are deterministic text/structure checks over the tracked files. They
  show the required wording, sections, links, registers, formal-impact cross-document relations
  and capability bindings are present in their owning locations and agree; they cannot establish
  semantic coverage or prove the prose is mathematically sufficient.
- LL6 binds the formal-impact paragraph in contract §9, the non-proof and non-discharge bullet in
  contract §10, and the formal-impact paragraph in `docs/proof-strategy.md` §2 to the coverage map
  and model links, the six surface areas, all three disposition tokens, `dispose --changed`, the
  test-only limits and the recorded undischarged status; it checks structural cross-references and
  same-run negative controls only and cannot establish semantic coverage, prove a refinement,
  discharge any obligation, change the TCB rows or observe runtime behavior.
- LL4 checks the pure abstract protocol model's declarations, kernel-checked theorems, compiled
  example proofs over model transitions and witnesses, evaluated values read from model definitions
  (including the computed channel terminals, ring A/B states, reachable I/O sample and history
  projections) and the axiom dependency sets of the required theorems/witnesses. It does not prove
  the existing C state machines, refinement to the Lean wrappers, linearizability or a weak-memory
  property; those remain the recorded refinement obligations.
- In the common-history model the `HistoryState.bufferFull` and `failureEvidence` fields are never
  set from `historyInitial`, so `.backpressure`, `.attemptFailed` and `.unrecoverable` refusal
  justifications are unreachable there; this is a recorded limitation, not a proved refusal path.
- The issue #241 residuals remain explicit and are not proved: specific backing-credit identity and
  storage-generation binding (weaker interchangeable-reference backing with residual-credit object
  agreement and payload object-lifetime join only), full common-history keyed cancellation (common
  `HistoryAccepted` remains non-cancellable; `ReadHistoryAccepted` is the one-request cancellable-read
  profile), H9b full ordered `DomainReplay` (H9a is minimal projection strengthening), and any
  native refinement, Lean/native ABI mapping, compiler/FFI correspondence, weak-memory proof,
  linearizability proof, progress/fairness bound or exhaustive mutation/schedule coverage. The
  issue #250 repairs add no new claim beyond these: the residual-credit root guard (`payload refs > 0`
  while residual live credits exist; last release refused while a residual credit exists) is not a
  numerical refcount correspondence, the concrete FIFO/backing checks use invocation order as an
  explicit profile restriction while `HistoryMatches.nonoverlap` remains separately enforced, and
  capability child claims and closing drain are abstract protocol facts only. The issue #253 repairs
  add no new claim beyond these: the common profile chooses immediate release
  (`HistoryState.noOutstandingRequestCredit`, `HistoryCompletionStep.completeReadCredit` as the
  releasing transition, every credited settlement having a release distinguished from an
  authorized unique reported release), the canonical `(time, rank, callId)` order with ordered
  prefixes and state witnesses, visibility timing (`ConcreteCall.visibilityTime`) with
  actual-return nonoverlap and timing checks, pending uncommitted outcome-record rejection while
  pending committed and read invocation-only prefixes remain, queue-empty `.wouldBlock` take
  refusal, listener-bind claimed/reserved exclusion with no reservation abandonment transition
  (a reservation left by a failed or cancelled accept is an explicit limit), visibility-only read
  submit-credit validation with a raw external terminal mandatory and same-length credit-ID
  substitution rejected, and the `SharedObservation`/`ImplementationRefines` applicable-domain
  gate. H9b full ordered `DomainReplay`, common-history keyed cancellation, invocation-order
  concrete FIFO/backing, specific backing-credit identity/storage generation, numerical refcount
  correspondence and native refinement/ABI/compiler/weak-memory/linearizability/progress remain
  deferred and unclaimed, and all eight obligations remain undischarged. The issue #258 repairs add
  no new claim beyond these: payload occurrence uniqueness (`TransferConsumptionUnique`,
  `concreteConsumptionUnique`, `concreteCommittedPayloads`) rejects a repeated payload after drain
  and accepts a fresh occurrence; keyed settlement visibility (`ConcreteCall.keyAuthority`,
  `concreteSettlementAuthorityOK`, `HistoryOrderedPrefixes` with `foldKeyActions`) pins
  key-authority calls to visibility and requires a prior visible successful submit in canonical
  `(time, rank, callId)` order; joined read/channel agreement from one `SharedObservation` uses
  required views (`commonRequiresRead`/`commonRequiresChannel`), `ReadCommonAgreement`,
  `ChannelTracePrefix`/`ChannelObservationAccepted`/`ChannelCommonAgreement` and keeps
  `SharedIdentityMatches` only as the metadata-summary check; `implementation_relation_falsifiable`
  carries distinct read and channel witnesses, a failed singleton for every recomputed
  `DomainIdentity` and the rejected common history. The issue #260 repairs add no new claim beyond
  these: a present channel view records `channelCut : Option Nat` as a common visibility-time
  boundary (`channelCutBoundaryOK`) whose ongoing non-closed trace matches the visible-through
  initial segment with closing buffered payload and pending credit and whose closed terminal trace
  matches the exact ordered occurrence sequence, rejecting the settled twin, close-only and
  present-empty views, missing cuts and unrelated views for every cut and recomputed summary while
  accepting pre-send cut 0 and storage-permuted controls; read submit matching is over credited
  visible submits under two-sided total read coverage with completion settlement identity
  `(key, completedAt, result)` and paired call/event deduplication; `ChannelTracePrefix` is pure
  reachability with no phase guard while `ChannelObservationAccepted` supplies the non-closed guard
  or clean terminal branch; and `implementation_relation_falsifiable` carries distinct read and
  channel witnesses. H9b full ordered `DomainReplay`, common-history keyed
  cancellation, invocation-order concrete FIFO/backing, specific backing-credit
  identity/storage generation, numerical refcount correspondence, capability reservation limit,
  read call-only restriction and native refinement/ABI/compiler/weak-memory/linearizability/
  progress remain deferred and unclaimed, and all eight obligations remain undischarged.
  The issue #264 concrete channel model adds no C-source proof, no weak-memory or linearizability
  proof, no semaphore or mutex model and no obligation discharge: its reachability, ownership,
  close/destroy, node-destroy, refinement and mutation facts are pure-Lean facts about the
  concrete model under the documented single-mutex serialization premise (atomic critical-section
  transitions, no interleaved ready-check/park slow path), with its refinement theorems restricted
  to the capacity-one slice, its ghost observation state outside native `ChanCore` storage and
  non-quiescent destroy and unlinked-node lifecycle outside the accepted abstract transition
  vocabulary. The issue #265 test-only C trace driver and temporary Lean differential harness
  (`tests/sync-core-channel-trace-contract.md`) supply empirical C-to-concrete-model conformance
  evidence on bounded scripted and deterministic generated traces under single-threaded,
  serialized `pthread_mutex_t` and pinned Lean C ABI assumptions on Linux x86_64 (no
  other-platform/ABI claim; scalar Lean Nat payloads and waiter descriptors,
  `-DNATIVE_SYNC_TEST` probe-only build); that evidence is not a C-source
  proof, not a refinement, not a weak-memory proof, not a linearizability or progress/fairness
  proof, not a concurrent-schedule proof and not semaphore or mutex model coverage. No native
  refinement, Lean/native ABI or compiler/FFI correspondence or obligation discharge is added;
  all eight obligations remain undischarged.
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
term is bound to its owning section body: §1 binds the policy that stays in Lean and the
trusted-base/refinement-obligation scope; §2 binds borrowed/owned, `lean_mark_mt`,
`lean_inc`/`lean_dec`, idempotent destroy/finalizer and the corrected refusal fragment while
forbidding `dropped on refusal`, plus the zero-reference/pin lifetime, per-argument credit ledger,
`ComposedOwnership` and residual-release repairs; §3 binds the slot lifecycle, ordering, reuse
preconditions and tombstone/close plus extracting/safe-free/generation, stale-claimant, aborted
payload, admission-irrevocable and weak-memory repairs; §4 binds the waiter phases, wake-is-a-hint,
no-lost-wake, arm bit and both corrected per-route/strict-route fragments, plus state-and-lock
notices, strict-refused outcomes, refusal-without-rollback, registration generations, detached
notice conservation, single-waiter projection, separate SPSC subscription, abstraction map and
capacity-one channel slice; §5 binds positive capacity, accepted = drained + buffered and the
corrected mutex/semaphore fragment while forbidding the retired held-count/refusal identifiers,
plus ghost item identity/ordering, commitment-versus-notification, `wakeFailed` inference,
matched-acquisition mutex exclusion and net-count/permit-width wording; §6 binds the close
lifecycle, idempotent close preserving buffered items, sticky/recoverable refusal classes and both
corrected close/drain fragments, plus mailbox empty-take/public mapping, close-phase monotonicity
and reopen mutant, sticky resource generations, post-commit failure, identity-keyed cancellation
and eventuality premises; §7 binds callback boundaries, no Lean work under a native lock and the
corrected fast-path fragment, plus short-lock ownership/effect guards, effect-derived callback
context, zero-allocation scope/implementation gap and parking-versus-mutex distinction; §8 binds
the capability names, no-libuv-types/libuv-as-adapter statements, identity-keyed histories,
`CapabilityLaw`, constant-clock/always-refusing exclusion and cancellation/close ordering; §9
binds the 12 categorized assumption ids with their three classes, 8 obligation ids, obligation
specifications, `TraceRefinementCriterion` clauses, undischarged obligations, missing-dependency
and liveness-only progress statements, A1–A7 cross-references and issue links `#125`, `#188`,
`#214`, `#215`, `#216`; §10 binds the non-goals including no obligation discharge or enumeration
as semantic evidence. The moved-fragment, §9 near-miss, retired-id and contradictory-wording copies
must be rejected by the same matcher; the real document must be accepted.

Issue #241 extends the section-scoped matches: §2 requires the interchangeable-reference backing
and residual-credit object agreement/payload object-lifetime join wording, the legal teardown
replay premise (`TeardownQuiescent` plus writer relinquishment and extraction release) and the
distinction between the total `teardownFinish` helper and legal `ComposedStep.teardownFinish`, plus
the specific backing-credit identity/storage-generation residual; §4 requires per-entry disposition
(`noticeEntriesDisposed`), cleanup-aware `resolveNotice` keeping partial notices detached,
`cancelRetireEntry`, `cancelWaiter` preserving captures and fresh receive (`registerFreshConsumer`,
`takeFreshPayload`, `FreshAccess`); §8 requires timer duration in the due equation,
`RefusalTarget`/`RefusalCauseValid`/`OutcomeAgrees`, reachable success, authoritative handle/token
arguments, fresh or reserved child (`ChildFreshOrReserved`, `reservedChildren`), one ordered
replay, cancel-win, completion-win, prefix projection, storage permutation, `ReadHistoryAccepted`
and the non-cancellable common `HistoryAccepted` relation; §9 requires per-recipient FIFO head,
refused-send exclusion, completion authority, completion transfer timing/multiplicity, close
`.closed` result/cutoff, restricted free evidence with actor match, sorted event-time prefixes,
state-justified refusal, non-cancellable common-history scope, H9b ordered-`DomainReplay` residual
and issue #241; §9–§10 require the issue #241 residual, specific-credit,
native/ABI/weak-memory/linearizability/progress limit wording and issue #241 reference alongside
#125/#188/#214/#215/#216. Same-run near-miss and contradictory copies moving or removing required
fragments/terms must be rejected while the real document is accepted.

The issue #250 repair keeps those section-scoped relations, required fragments and same-run controls unchanged and
extends the owned contract text (checked by the fixed-term lists that docs/design/13-runtime-contract.md
must continue to satisfy) with the model repairs: §2 states residual credits are not independent
roots and the last payload release is refused while any residual live credit exists; §4 states
same-generation cancellation retirement, old-generation-disposed repark authority and a closing
drain admitting a fresh consumer only with a buffered payload; §8 states the accepted child claim
and explicit claim disposal, raw terminal coverage/source, refusal validation, credit/holder
snapshot projection and canonical endpoint; §9 states completion read-credit release, the
call/completion ordered replay, commit-point binding and post-close cutoff, empty-queue closed-take
refusal, the invocation-order FIFO profile restriction and H9a scope with H9b open. The existing
moved-fragment, retired-id, contradictory-wording, issue #241 backing/disposition/read, §8 superseded
reachability and §9 FIFO-head near-miss controls remain in force.

The issue #253 repair keeps those section-scoped relations, required fragments and same-run controls
unchanged and extends the §8/§9/§10 relations with the post-review profile and scope wording. §8
requires `CapabilityLaw.listenerBind_agrees` excluding claimed and reserved child IDs
(`capability_bind_admitted_excludes_claimed`, `io_authorized_child_install_witness`,
`claimConsumingBindSeam`, `capability_claimed_child_bind_mutant_rejected`,
`capability_child_claim_bind_controls`), the reservation and no reservation-abandonment limit, the
read profile's visibility-only `readCallCreditOK` with an invocation-only pending submit accepted
with no authority before visibility (`readPendingSubmitInvocationHistory`,
`read_pending_submit_invocation_accepted`, `read_pending_submit_no_authority`), the raw external
terminal mandatory profile requirement (`readCallOnlyTerminalHistory`,
`read_call_only_terminal_rejected`), the same-length credit-ID substitution control
(`readSubstitutedCreditIdHistory`, `read_substituted_credit_id_rejected`) and the conflicting
terminal results wording. §9 requires the immediate-release profile (`noOutstandingRequestCredit`,
`completeReadCredit`, `history_credited_settlement_has_release`,
`history_transfer_free_completion_no_outstanding_credit`, `historyMissingReadRelease`,
`history_missing_read_release_rejected`, `historyCreditedCompleteCall`,
`history_credited_complete_call_rejected`), the distinct statements "a reported release is
authorized and unique" and "every credited settlement has a release", the canonical
`(time, rank, callId)` order (`canonicalAbstractEvents`, `sortEvents`,
`(time, rank, callId)`, `HistoryOrderedPrefixes`, `concreteOrderedEntries`,
`concreteEntriesForPrefix`, `history_ordered_prefix_transfer_folds`), tie controls
(`history_tie_reversed_call_id_rejected`, `history_tie_legal_accepted`,
`history_tie_legal_endpoint_empty`), commit visibility and timing (`ConcreteCall.visibilityTime`,
`actual return time`, `concreteCallTimingOK`, `history_commit_before_invocation_rejected`,
`history_commit_after_return_rejected`, `history_early_commit_late_return_accepted`,
`history_early_commit_pending_prefix_accepted`), pending-record rejection
(`concretePendingRecordOK`, `pending uncommitted`,
`history_pending_uncommitted_close_rejected`, `history_pending_uncommitted_submit_rejected`),
queue-empty `.wouldBlock` refusal (`s.queueOf rcv = []`,
`history_refused_take_behind_head_rejected`), claim/reservation exclusion and limit, read-profile
visibility and raw-terminal choices, the binding invariant and prefix witness
(`creditBindingInvariant`, `history_credit_binding_invariant`,
`history_completion_fixture_prefix_states`, `history_accepted_transfer_folds_match_replay`), the
`SharedObservation`/`SharedIdentityMatches`/`DomainIdentity` applicable-domain gate
(`implementation_refines_applicable_domains`) and `issue #253`. §10 requires the explicit profile
restrictions after issue #253, the same immediate-release, canonical-order, visibility, pending,
refusal, claim/reservation, read-profile and shared-observation terms, the preserved residuals and
`issue #253`. Same-run near-miss controls for new terms move or remove a §9 `AbstractReplay` term,
the "every credited settlement has a release" term, `noOutstandingRequestCredit`, a §8 claim/reservation
term and the raw-external-terminal requirement, appending each term to §10 where applicable, and
the matcher rejects every copy while accepting the real document; the existing controls remain.

The issue #258 repair keeps those section-scoped relations, required fragments and same-run
controls unchanged and extends the §9/§10 relations with the joined-observation and evidence
wording. §9 requires required read/channel views (`commonRequiresRead`,
`commonRequiresChannel`, `required read/channel views`), event agreement (`ReadCommonAgreement`,
`ChannelCommonAgreement`, `event agreement`) distinct from the `SharedIdentityMatches`
`metadata-summary` check, the channel acceptance split (`ChannelTracePrefix`,
`ChannelObservationAccepted`, `ChannelSliceAccepted`), the `SharedDomainsAgree` gate, and the
`historyEarlyCommitPendingPrefix` wording withholds the submit return at 5 while retaining a later
take and a literal time cut before return 5 also omits that later take, plus `issue #258`.
The issue #260 repair extends the same §9/§10 relations with the recorded-cut and coverage wording:
credited visible submits, two-sided total read coverage, `channelCut`, `channelCutBoundaryOK`,
the recorded visibility-time cut, the occurrence sequence visible through that recorded cut, the
visible-through initial segment, no call straddles the cut, buffered payload and pending credit,
the exact ordered occurrence sequence, the settled twin, completion settlement identity, distinct
read and channel witnesses, `ChannelTracePrefix` pure reachability with the non-closed guard,
ongoing non-closed traces and closed/drained traces (with closed-but-not-drained and no-take
closing-drain traces still rejected). §10
requires the Blocker A payload-occurrence terms (`TransferConsumptionUnique`,
`concreteConsumptionUnique`, `concreteCommittedPayloads`, `historyRepeatedPayloadAfterDrain`,
`history_repeated_payload_after_drain_rejected`, `historyFreshPayloadAfterDrain`,
`history_fresh_payload_after_drain_accepted`, `history_accepted_payload_occurrence_unique`), the
keyed settlement terms (`ConcreteCall.keyAuthority`, `concreteSettlementAuthorityOK`,
`foldKeyActions`, `concreteKeyEntriesForPrefix`, `historyStep_key_fold`,
`historyCompletionStep_key_fold`, `abstractReplay_key_projection`,
`history_settlement_call_no_commit_rejected`,
`history_settlement_event_no_commit_rejected`,
`history_settlement_paired_no_commit_rejected`, `historySettlementCallEarlyCommit`,
`history_settlement_call_early_commit_accepted`, `event/paired counterparts`,
`history_tied_reversed_settlement_rejected`, `history_tied_legal_settlement_accepted`), the
joined read/channel terms (`commonRequiresRead`, `commonRequiresChannel`,
`ReadCommonAgreement`, `ChannelTracePrefix`, `ChannelObservationAccepted`,
`ChannelCommonAgreement`, `ChannelSliceAccepted`, `SharedDomainsAgree`, `metadata summary`,
`metadata-summary`, `event agreement`, `read_joined_cut_1`, `read_joined_cut_2`,
`read_joined_cut_8`, `read_joined_cut_9`, `release 9`, `logical read terminal at 8`,
`storage debt until release 9`, `cut agreement at 1, 2, 8 and 9`, credited visible submits,
two-sided total read coverage, `channelCut`, `channelCutBoundaryOK`, visible through the recorded
cut, visible-through initial segment, no call straddles the cut, buffered payload and pending
credit, exact ordered occurrence sequence, settled twin, completion settlement identity,
`channelSliceCrossKindReorderedSettledOps`, `channel_cross_kind_reordered_settled_core_false`,
`channel_cross_kind_reordered_settled_not_refines`, `channelPreSendCommonHistory`,
`channel_pre_send_empty_cut_zero_accepted`, `read_common_coverage_exact_once`,
`CompletionSettlementKey`, `common_completion_paired_one_settlement`,
`read_joined_uncredited_call_agreement_false`, pure reachability, non-closed guard, mismatched
completion-event call ID, reversed tie), the refining and negative
witness names (`sharedReadJoinedGood`, `readJoinedImpl`, `read_joined_impl_refines`,
`sharedChannelJoinedGood`, `channelJoinedImpl`, `channel_joined_impl_refines`,
`sharedChannelJoinedOpenGood`, `channelJoinedOpenImpl`, `channel_joined_open_impl_refines`,
`read_joined_missing_read_not_refines`, `channel_joined_missing_channel_not_refines`,
`read_joined_early_completion_not_refines`, `read_joined_owner_renamed_not_refines`,
`read_joined_credit_renamed_not_refines`, `shared_splice_bad_not_refines`,
`channel_joined_wrong_credit_not_refines`,
`channel_joined_consumer_substituted_not_refines`,
`channel_joined_generation_substituted_not_refines`), storage permutation and globally consistent
renaming acceptance (`storage permutation`, `globally consistent renaming`,
`read_joined_permuted_impl_refines`, `read_renamed_impl_refines`), the four-conjunct
`implementation_relation_falsifiable` (`four conjuncts`, distinct read and channel witnesses,
`failed singleton for every`, `sharedSpliceBad`, `historyWrongRecipient`), the pending-prefix cut
wording and `issue #258`/`#258` plus `issue #260`/`#260`. New same-run near-miss controls remove
`ReadCommonAgreement` from a copy, move credited visible submits or the visible-through-cut term
out of §9, and change the `#258` or `#260` marker; all are rejected while the real document is
accepted and the existing controls remain. The issue #258 projection refinements stay inside the
same section-scoped joined-observation relations: cross-kind ordered agreement across
send/take/close occurrences, state-faithful close capture with parked/cancelled/substituted
controls, send-target presence encoding and the zero-target collision control, and
explicit-presence encoding for optional owner/notice/waiter fields are model and LL4 controls
within the `ChannelCommonAgreement` scope.
The corrected channel attribution matches sends by payload, credit and the eight-slot
producer/notice/target-identity argument encoding with the send receiver `none`, while takes match
the consumer owner route and waiter/generation; fresh-consumer registration does not attach a
consumer to a send, and a send consumer is derived only from an actual take transition. The
corrected read agreement matches submit occurrences by call ID, `RequestId`, credit, holder, actor
and visible/commit/return times, with full `RequestKey` event binding checked separately by the
read-side `readFullKeyBindingOK`.
The close-only required-view control is part of that scope: `commonRequiresChannel` holds for
`channelCloseCaptureCommonHistory` because a successful close requires a channel view, so the
close-only common history with no channel view (`sharedChannelCloseOnlyMissingView`) is rejected
(`channel_close_capture_requires_channel`, `channel_close_only_missing_channel_not_refines`);
the §9/§10 required fragments, near-miss controls and issue-marker controls remain unchanged.

**Why.** A reader must find each normative boundary in the section that owns it, and the corrected
mutex/semaphore, route/fallback, refusal, close/drain and fast-path statements must not be omitted or
contradicted by old wording.

## LL2 — Backend capability seam contains no adapter types and records libuv only as one adapter

**Actor.** A LeanIn maintainer/tooling check inspecting the contract's capability seam and the Lean
model's abstract capabilities.

**Boundary.** `docs/design/13-runtime-contract.md` §8 capability seam definitions/table and
`leanin-core/LeanInCore/Model/RuntimeContract.lean`'s `CapabilitySeam`/`CapabilityKind` region.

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
model `CapabilitySeam` field and `CapabilityKind` constructor; each non-clock capability field is bound
to a state-history `SeamOutcome` return and `clockNow` to the explicit `IoSeamState → Nat` clock,
and the model region carries `SeamEvent`, `SeamOutcome.WellFormed`, `IoSeamStep`, `IoSeamState`,
`IoSeamInv`, `CapabilityLaw`, `TimerKey`, `bytesLength` (the write-submission byte-length mapping)
and `capability_clock_determined`. Cancellation/close ordering is present in §8 (including
`TimerKey` for timer cancellation and `bytesLength` in write submissions) and
`IoPhase`/`IoHandleState` in the model. The adapter note sits outside the seam
definitions, states `libuv is one adapter`, references `c/netuv.c`/`LeanIn/Runtime/Io.lean`, and says
`epoll`, `io_uring` and `kqueue` remain future possibilities. A synthetic seam containing
`uv_loop_t` is rejected by the same detector; a synthetic seam with the required capability names and
a libuv-as-adapter sentence outside the seam definitions is accepted. A missing capability or
malformed section/record is a setup failure (exit `2`), not a pass.

Issue #241 extends the model capability-region binder to include `RefusalTarget`,
`RefusalCauseValid`, the `IoSeamState.reservedChildren` field declaration,
`IoSeamState.ChildFreshOrReserved`, `IoSeamStep.reserveChild`/`.childReserved`, the io-seam
handle-fresh helpers (`IoSeamState.hasDuplicateHandleId`, `IoSeamState.handlePhaseAtGen`,
`IoSeamState.handleClosedOrClosingAnyGen`), the capability-law mutants and reachable-success facts
(`capability_timer_arm_due`, `capability_refusal_state_justified`,
`capability_success_existentials_reachable`, `capability_zero_duration_timer_seam_rejected`,
`capability_always_closed_cancel_seam_rejected`, `capability_unreachable_success_seam_rejected`,
`capability_ignored_read_handle_argument_rejected`,
`capability_ignored_cancel_token_argument_rejected`,
`io_accept_completed_requires_fresh_or_reserved`,
`io_accept_completed_listener_self_refused`, `io_accept_reserved_child_witness`), and binds the
separate cancellable-read replay region to the replay declarations (`ReadHistory`,
`ReadHistoryAccepted`, `ReadReplayState`, `ReadReplayStep`, `ReadReplayTrace`, `ReadOrderOK`,
`ReadSnapshot`, `ReadPrefixAgreement`, `readCancelWinHistory`, `readCompletionWinHistory`), while
keeping the 14 operations, six abstract parameters, absence of adapter identifiers in the seam
definitions and the libuv-as-adapter note outside the seam definitions unchanged.

The issue #253 repair extends the capability binder with the strengthened listener-bind law and
claim/reservation controls (`listenerBind_agrees`, `refClaimedChildBindState`,
`claimConsumingBindSeam`, `capability_bind_admitted_excludes_claimed`,
`capability_claimed_child_bind_mutant_rejected`, `io_authorized_child_install_witness`,
`capability_child_claim_bind_controls`) and the read replay region with the new read-profile
declarations (`readCallCreditOK`, `readPendingSubmitInvocationHistory`,
`readCallOnlyTerminalHistory`, `readSubstitutedCreditIdHistory`,
`read_pending_submit_invocation_accepted`, `read_pending_submit_no_authority`,
`read_call_only_terminal_rejected`, `read_substituted_credit_id_rejected`), while preserving the
14 operations, six abstract parameters, adapter-identifier detector and synthetic seam controls.

The issue #250 repair extends the capability binder to the accepted-child claim vocabulary
(`claimedChildren : List HandleId`, `SeamEvent.childReserved`, `SeamEvent.childClaimDisposed`,
`IoSeamStep.registerClaimedChild`, `IoSeamStep.disposeChildClaim`,
`io_accept_completed_claims_child`, `io_accept_completed_claimed_child_refused`,
`io_register_claimed_child_consumes_claim`, `io_register_reserved_child_refused`,
`io_unrelated_registration_preserves_claimed_child`, `io_dispose_claim_releases_child`,
`io_two_distinct_accept_children_witness`, `io_duplicate_accept_child_rejected_witness`,
`io_reserved_child_direct_register_refused_witness` and `io_claim_disposal_witness`) and the read
replay region to the issue #250 declarations (`ReadAttempt`, `ReadTerminalObservation`,
`ReadTerminalActionCoverage`, `ReadTerminalPrefixUnique`, `ReadHistoryFullyRetired`,
`readRefusalValid`, `readCallFieldsOK`, `readTerminalActionCoverageB`,
`readTerminalPrefixUniqueB`, `readUnfinishedPrefixHistoryA`, `readUnfinishedPrefixHistoryB`,
`read_raw_terminal_coverage`, `read_terminal_prefix_unique`, `read_replay_order_general`,
`read_fully_retired_history_no_residual_debt` and
`read_unused_returnedAt_preserves_observable_replay`). The 14 capability bindings, six abstract
parameters, adapter-identifier detector and synthetic seam controls are unchanged.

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
  `design/13-runtime-contract.md` and `../leanin-core/LeanInCore/Model/RuntimeContract.lean`, both resolving to
  existing files; it states design documentation, not a new public API route, that scheduler policy,
  cancellation claims, typed outcomes, route selection and lifecycle stay in Lean, and that libuv is
  only one adapter with no libuv types in the seam and no libuv replacement claim; the no-replacement
  relation helper requires a negative claim (such as `no libuv replacement`) and rejects any positive
  replacement claim. Its existing
  awaitability table, refusal-message section, refusal message anchor, and public promise rows
  (`LeanIn.Task.Sync.Mutex.lock`, `LeanIn.Task.Sync.Mutex.unlock`,
  `LeanIn.Task.Sync.Semaphore.acquire`) remain present.
- `docs/primitive-theory.md` has the lower-layer contract/assumption-register section linking the
  contract, model and D38; it names the register data/theorems, categories and all 12 assumption and
  8 obligation ids, bound to the model's `AssumptionClass`/`assumptionClass`/
  `AssumptionId`/`assumptionRegister`/`ObligationId`/`obligationRegister`/`ObligationSpec`/
  `TraceRefinementCriterion` declarations, states obligations are undischarged and progress premises
  are liveness-only, and keeps the existing A1–A7 rows, native sync core section and lane-handoff
  section present. Issue #241 additionally binds the lower-layer section to the new model/residual
  wording (`noticeEntriesDisposed`, `cancelRetireEntry`, `takeFreshPayload`, `ReadHistoryAccepted`,
  `cancel-win`, `completion-win`, `prefix projection`, `storage permutation`, `RefusalCauseValid`,
  `RefusalTarget`, `ChildFreshOrReserved`, per-recipient FIFO head and completion authority,
  `TeardownQuiescent` legal `ComposedStep.teardownFinish` replay, interchangeable-reference backing
  and object-lifetime join, specific-credit/storage-generation residual, H9b ordered `DomainReplay`
  residual and issue #241 alongside #125/#188/#214/#215/#216).
- `docs/proof-strategy.md` has the D38 trusted-base/refinement-obligation paragraph linking the
  contract and model, names the categorized 12 assumptions and 8 obligations with specifications and
  the shared trace criterion, states they are not discharged by the model for the later cleanroom
  layer, and keeps its TCB heading/rows, P8 refinement row and `§4` refinement anchor present.
  Issue #241 additionally binds the D38 paragraph(s) to the post-review repairs, the reachable
  success-existential correction, cancel-win/completion-win/prefix-projection/storage-permutation,
  the common-history FIFO/refusal/completion/close/free-evidence/sorted-prefix/H9a fixes, the
  interchangeable backing/object-lifetime join and legal teardown replay premise, the explicit
  specificity/H9b/common-cancellation residuals, issue #241, and the undischarged native
  refinement/ABI/compiler/weak-memory limits.
- `docs/decisions.md` has headings D0–D43 present once each in order with D38 after D37, D39 after
  D38, D40 after D39, D41 after D40, D42 after D41 and D43 after D42 (D37 and D38 remain historical entries); D38 links the contract
  and model paths, records the categorized 12 assumptions/8 obligation ids/specifications and trace
  criterion, non-goals (no Sealean/zigolean, no scheduler/cancellation policy moved out of Lean,
  no libuv replacement, libuv one adapter, no libuv types in the seam), missing dependencies,
  liveness-only progress premise and enumeration-not-evidence limits, references issues `#125`,
  `#188`, `#214`, `#215`, `#216` and `#241`, contains the corrected per-route/strict-owner fallback
  wording and preserves the historical #235/#236 paragraphs while adding the issue #241 post-review
  paragraph (with the channel, capability, ordered-read-replay, common-history H9a/H9b, ownership
  and residual scope); D43 is the last `Dxx` heading before `## Open`, and the `## Open` note names
  D43 as the register's last entry. The fallback-phrase helper requires
  the corrected phrase `targeted wake with per-route fallback/refusal (strict owner routes never
  shared fallback)` and rejects the retired phrase `targeted wake with shared fallback/refusal`.
- The glossary table rows `Lower-layer runtime contract`, `Capability seam` and `History relation`
  bind the revised model and residual wording (interchangeable-reference backing/object-lifetime
  join, legal teardown replay, channel per-entry disposition and fresh receive, timer due equation,
  `RefusalTarget`/`RefusalCauseValid`, reachable successes, authoritative handle/token arguments,
  fresh/reserved child, `ReadHistoryAccepted` ordered replay and its cancel-win/completion-win/prefix
  projection/storage permutation profile, common-history FIFO/refused-send/completion authority/
  transfer/close/free-evidence/sorted-prefix/state-refusal/H9a fixes, common `HistoryAccepted`
  non-cancellable scope and H9b/specific-credit/full-cancellation residuals); a same-run negative
  control removing one new required term from a temporary copy is rejected by the same matcher.
- Same-run controls through the same helpers: a valid copy is accepted; a copy with a broken
  relative link is rejected; a copy with a missing awaitability heading is rejected; a synthetic
  interface paragraph making a positive replacement claim (`replaces libuv`) is rejected by the
  no-replacement helper, a synthetic paragraph carrying `no libuv replacement` is accepted, and one
  lacking the negative statement is rejected; a copy of `docs/decisions.md` carrying the retired
  fallback phrase is rejected by the fallback-phrase helper, a copy carrying the corrected phrase
  with the retired phrase absent is accepted, and a copy with the corrected phrase removed is
  rejected; a copy of a glossary row removing an issue #241 required term is rejected by the same
  row matcher while the real rows are accepted. A categorized-register control accepts the real decisions copy through the fixed-term
  checker and rejects a copy with the `platformGuarantee` class term removed. A decisions copy with
  the D38 heading removed is rejected by the heading-order helper, a copy with the D43 heading
  removed is rejected by the heading-order and last-entry helpers, a copy with a later `Dxx` heading
  before `## Open` is rejected by the heading-order and last-entry helpers, and a copy whose
  `## Open` last-entry literal names D40 instead of D43 is rejected by the last-entry helper,
  while a valid decisions copy is accepted by both helpers. The real `docs/interface.md` paragraph
  and `docs/decisions.md` are run through the helpers for the positive-control check, and each
  control record is printed only after its helper result is observed.

The issue #250 repair updates the linked owned pages' lower-layer/D38 text for the resolved model repairs (same-gen
cancellation/repark disposition and closing drain, read coverage/refusal/endpoint/order, completion
replay/commit cutoff/closed-take/profile restriction, capability child claims and the residual-credit
root guard) while the fixed terms, anchors, D0–D43 order, fallback wording and same-run controls stay
as stated above.

The issue #253 repair extends the deterministic fixed-term checks on `docs/primitive-theory.md`,
`docs/proof-strategy.md`, `docs/decisions.md` D38 and the three glossary rows with the post-review
model names and scope wording: immediate-release settlement (`noOutstandingRequestCredit`,
`completeReadCredit`, `history_credited_settlement_has_release`,
`history_transfer_free_completion_no_outstanding_credit`, `historyMissingReadRelease`,
`history_missing_read_release_rejected`, `historyCreditedCompleteCall`,
`history_credited_complete_call_rejected`), canonical order and prefixes (`canonicalAbstractEvents`,
`HistoryOrderedPrefixes`), tie/commit/pending/refusal controls
(`history_tie_reversed_call_id_rejected`, `history_tie_legal_accepted`,
`ConcreteCall.visibilityTime`, `concreteCallTimingOK`, `concretePendingRecordOK`,
`history_commit_before_invocation_rejected`, `history_commit_after_return_rejected`,
`history_early_commit_late_return_accepted`, `history_early_commit_pending_prefix_accepted`,
`history_pending_uncommitted_close_rejected`, `history_pending_uncommitted_submit_rejected`,
`queueOf rcv = []`, `history_refused_take_behind_head_rejected`), claim/reservation binding
(`listenerBind_agrees`, `claimed and reserved child IDs`,
`capability_bind_admitted_excludes_claimed`, `capability_claimed_child_bind_mutant_rejected`,
`capability_child_claim_bind_controls`, request reservation words and the no-abandonment limit),
read-profile visibility and raw-terminal choices (`readCallCreditOK`,
`read_pending_submit_invocation_accepted`, `read_pending_submit_no_authority`,
`raw external terminal`, `read_call_only_terminal_rejected`,
`read_substituted_credit_id_rejected`), the binding invariant and prefix witness
(`history_credit_binding_invariant`, `history_completion_fixture_prefix_states`,
`history_accepted_transfer_folds_match_replay`), the shared-observation gate
(`SharedObservation`, `SharedIdentityMatches`, `implementation_refines_applicable_domains`) and
`issue #253`, while keeping D0–D43 order, historical D38 paragraphs, fallback wording, anchors,
issue links including `#253` and all existing same-run controls. A same-run control removes a new
required term from a temporary glossary row and D38 copy and shows the same matcher rejects both
while accepting the real files.

The issue #258 repair extends the deterministic fixed-term checks on `docs/primitive-theory.md`,
`docs/proof-strategy.md`, `docs/decisions.md` D38 and the `Lower-layer runtime contract` and
`History relation` glossary rows with the payload-occurrence, keyed-settlement and joined-agreement
names and scope wording: `TransferConsumptionUnique`, `concreteConsumptionUnique`,
`concreteCommittedPayloads`, `historyRepeatedPayloadAfterDrain`,
`history_repeated_payload_after_drain_rejected`, `historyFreshPayloadAfterDrain`,
`history_fresh_payload_after_drain_accepted`, `history_accepted_payload_occurrence_unique`,
`ConcreteCall.keyAuthority`, `concreteSettlementAuthorityOK`, `foldKeyActions`,
`concreteKeyEntriesForPrefix`, `historyStep_key_fold`, `historyCompletionStep_key_fold`,
`abstractReplay_key_projection`, `commonRequiresRead`, `commonRequiresChannel`,
`ReadCommonAgreement`, `ChannelTracePrefix`, `ChannelObservationAccepted`,
`ChannelSliceAccepted`, `ChannelCommonAgreement`, `SharedDomainsAgree`, `metadata-summary` or
`metadata summary`, `event agreement`, `release 9`,
`terminal at 8`, `storage debt`, `cut agreement at 1, 2, 8 and 9`, `cuts at 1, 2, 8 and 9`,
distinct read and channel witnesses, `failed singleton`, `sharedSpliceBad`, `historyWrongRecipient`,
`historyEarlyCommitPendingPrefix`, the literal time cut before return 5 wording, and `issue #258`
plus `#258` and `issue #260` plus `#260` in the issue-reference loops. The issue #260 repair adds
the recorded-cut and coverage terms to the same deterministic checks: credited visible submits,
two-sided total read coverage, `channelCut`, `channelCutBoundaryOK`, recorded visibility-time cut,
visible-through initial segment, no call straddles the cut, buffered payload and pending credit,
exact ordered occurrence sequence, settled twin, completion settlement identity, pure reachability,
non-closed guard, mismatched completion-event call ID, reversed tie, the settled-twin/pre-send/
read-coverage fixture and theorem names, `CompletionSettlementKey`, `read_common_coverage_exact_once`,
`common_completion_paired_one_settlement`, and `read_joined_uncredited_call_agreement_false`.
D0–D43 order, historical D38 paragraphs, fallback
wording, anchors, issue links including `#258`/`#260` and all existing same-run controls remain;
new same-run controls remove `historyRepeatedPayloadAfterDrain` or `channelCut` from temporary
decisions copies and `credited visible submits` from a temporary glossary copy, confirm the same
matcher rejects them while accepting the real files, and keep the issue-reference loops at
`#258` and `#260`. The issue #258 projection controls (cross-kind ordered agreement, state-faithful
close capture with parked/cancelled/substituted controls, send-target presence encoding and the
zero-target collision control, explicit-presence encoding, and the close-only required-view
control rejecting a close-only common history with no channel view through
`channel_close_capture_requires_channel` and `channel_close_only_missing_channel_not_refines`)
remain within the shared-history settlement scope of the owned pages; they add no new public API or
replacement claim and leave the existing link, anchor, D0-D43, fallback-phrase and same-run
controls unchanged. The owned-page issue #258 wording is read with the corrected consumer
attribution: projected sends encode producer, notice and target identity with receiver `none` and
no fresh-registration consumer, takes match the consumer owner route and waiter/generation, and
only an actual take attaches a send consumer; and read/common agreement matches submit occurrences
on call ID, `RequestId`, credit, holder, actor and visible/commit/return times while full
`RequestKey` event binding remains the separate read-side `readFullKeyBindingOK` check.

**Why.** The owned docs must agree with the contract and model without weakening existing public
promises, axioms, TCB rows, the D0–D43 heading order or the D37/D38 historical checks; link-target
resolution and heading/register bindings establish agreement rather than token presence.

## LL4 — Model build, required declarations/behavior and built-in-only axiom audit

**Actor.** A LeanIn maintainer/checker building the repository model and compiling a temporary Lean
checker against it.

**Boundary.** The `LeanInCore.Model.RuntimeContract` and `LeanInCoreProofs.Model.SyncCoreConcrete`
modules built through the pinned toolchain and a
temporary Lean checker under `mktemp -d` importing the modules and inspecting declarations, axioms
and pure definitions.

**Given.** The pure model modules are present under the `LeanInCore` and `LeanInCoreProofs` library globs; the fixture has a
temporary checker template, an axiom-record parser and a stripped-source detector.

**When.** The fixture runs `LL4`: `lake build LeanInCore.Model.RuntimeContract` from `leanin-core/` and
`lake build LeanInCoreProofs.Model.SyncCoreConcrete` from `leanin-core-proofs/` with the build watchdog,
compiles the temporary checker with `lake env lean`, evaluates the behavior records and runs the
source/axiom controls.

**Then.** The module builds with no errors or `sorry`; the stripped-source detector finds zero
`sorry`, zero `axiom` declarations, zero `@[extern]`/FFI, zero `IO` tokens and zero `libuv`/`uv_`
identifiers in the abstract and concrete model files, with affirmative controls finding `@[extern]` in
`leanin-core/LeanInCore/Native/SyncCore.lean` and `sorry` in a synthetic file. The checker confirms the declarations
listed in the fixture's `vocab` and `theorems` arrays (not every theorem or definition in the
module) and the required witness/invariant names for object ownership, slots, wake routing,
bounded primitives, refusal/close, threading/fast path, capability/I/O seam and the registers,
including the borrowed/owned handoff vocabulary `HandoffOutcome`, `HandoffResult`, `HandoffStep`,
`HandoffInv` and `badBorrowedRefusalDrop`/`badOwnedAcceptDoubleStore`, and every handoff theorem
and witness: `handoff_step_inv`, `borrowed_publish_retains_once_witness`,
`borrowed_refusal_keeps_reference_witness`, `owned_publish_stores_once_witness`,
`owned_refusal_returns_reference_witness`, `handoff_unmarked_publish_refused`,
`borrowed_refusal_drop_breaks_invariant` and `owned_accept_double_store_breaks_invariant`.
The `theorems` array and axiom audit also cover the public helper theorems
`readPrefixAgreement_iff`, `natListLe_antisymm`, `natListLe_total`, `natListLe_trans`,
`queueOf_appendQueue_own`, `queueOf_setQueue_own` and `readApply?_state_ok`.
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
record validates those named fields in the shell. The checker also requires the C12 trusted-base vocabulary and facts: `AssumptionClass` with
`platformGuarantee`/`implementationDuty`/`optionalAdapter`, `assumptionClass`,
`assumptionClass_counts` (5/4/3), `SchedulerAxiomId`/`schedulerAxiomRegister`/`assumptionPremises`,
`PolicyBoundaryState`/`PolicyBoundaryOp`/`PolicyBoundaryStep`/`PolicyBoundaryInv`/
`PolicyBoundaryReachable`/`policyBoundaryTakeoverMutant`, `ResponsibleLayer`, `ObservableEvent`,
`TraceRefinementCriterion`, `traceRefinementCriterion`, `TraceRefinementCriterion.Valid`,
`badTraceRefinementCriterion`, `ObligationSpec`, `obligationProposition`, `obligationAssumptions`,
`obligationObservableEvents`, `obligationResponsibleLayer`, `obligationSpec`, and the theorems
`assumptionClass_counts`, `schedulerAxiomRegister_nodup`/`schedulerAxiomRegister_complete`,
`assumptionPremises_subset`, `policyBoundaryInitial_inv`, `policyBoundary_reachable_inv`,
`policyBoundary_takeover_mutant_breaks`, `obligationSpecs_complete`, `obligationSpecs_nonempty`,
`obligationSpecs_share_criterion`, `traceRefinementCriterion_holds` and
`badTraceRefinementCriterion_rejected`. The repaired identity,
commitment/notification, wake-protocol, arm-protocol and slot-lifecycle vocabulary and theorem
witnesses: identity newtypes `PayloadId`, `OwnerId`, `WaiterId`, `NoticeId`, `Generation`,
`RequestId`, `TokenId`; `CommitOutcome`/`NotifyOutcome`/`CommitRefusal`/`LegacyOfferTag` and the
`RingState`/`RingStep` model with `ring_precommit_refusal_retains_nothing`,
`ring_commit_notify_failure_retains_once`, `ring_offer_on_faulted_refused`,
`ring_ab_acceptance_witness`, `ring_ab_swap_rejected`,
`legacy_wake_failed_conservative_inference`, `ringABStart`/`ringABEnd`,
`ring_wake_batch_failure_requires_debt`, `ring_close_notify_failure_requires_arm`,
`ring_wrong_owner_precedes_fault`, `ring_owner_set_reachable` and
`ring_unarmed_kick_failure_refused`; the multi-waiter
`WakeProtoState`/`WakeProtoStep`/`WakeNotice` protocol with
`wake_detached_notice_conservation`, `wake_notice_resolve_once`,
`wake_commit_enabled_for_legal_parked_route`, `wake_commit_then_strict_refusal_witness`,
`wake_repark_stale_notice_refused_witness`, `wake_shared_owner_route_no_silent_bypass` and the
two-waiter/cancel/close witnesses, plus the wake/close alignment theorems
`wake_proto_register_after_close_refused`, `wake_proto_park_after_close_refused`,
`wake_proto_repark_after_close_refused`, `wake_proto_ready_blocks_close_settlement`,
`wake_proto_close_with_ready_stays_closing`, `wake_proto_resolve_entry_requires_unresolved`,
`wake_proto_retire_requires_cause`, `wake_proto_resolve_requires_allowed` and
`wake_proto_bulk_matches_entry_guards`; the separate `SpscArmState`/`ArmStep` protocol with
`arm_projection_requires_empty`, `arm_then_park_legal_witness`,
`publish_before_arm_recheck_witness`, `arm_then_publish_race_witness` and
`close_while_armed_empty_witness`; and the extended slot model with
`slot_claim_generation_fresh`, `slot_stale_claimant_refused`, `slot_take_once_exclusive`,
`slot_aborted_payload_owner_witness`, `slot_tombstone_drain_safe_free_witness` and the
identity-bearing two-cycle `slot_reuse_witness`. Regression guards checked and evaluated include
`zero_ref_retain_refused`/`zero_ref_retain_regression_witness`,
`allocate_under_lock_refused`/`resolve_wake_under_lock_refused`,
`locked_allocation_regression_witness`, `io_stale_completion_refused`,
`io_duplicate_completion_refused` and `io_duplicate_completion_regression_witness`. The repaired
ownership, I/O and callback slices additionally require the credit ledger and composed ownership
vocabulary and witnesses (`CreditId`, `Credit`, `CreditLedger`, `CreditStep`,
`CreditLedgerReachable`, `ArgumentRole`, `preMarkPolicy`, `DetachedBatch`, `ComposedOwnership`,
`ComposedReachable`, `credit_no_duplicate_owner`, `credit_teardown_disposes_all`,
`credit_consumed_no_reuse`, `credit_duplicate_object_teardown_witness`,
`composed_teardown_disposes_credits_once`, `composed_duplicate_object_teardown_witness`,
`obj_finalize_only_release_once_witness`, `handoff_credit_identity` and
`handoff_owned_accept_requires_authority`), plus `SlotCreditBound`, `BackingCredit`,
`TeardownQuiescent`, `teardownBegin`, `teardownFinish`, `slot_credit_bound_live`,
`slot_claim_requires_bound_credit`, `slot_claim_with_backing_credit_witness`,
`caller_credit_cannot_back_slot`, `credit_cannot_be_consumed_while_batch_outstanding`,
`batch_shared_credit_consumption_refused`, `batch_shared_credit_refused`,
`two_batches_distinct_credits_witness`, `shell_destroy_blocked_while_slot_holds_payload`,
`composed_teardown_finish_inv`, `composed_teardown_writer_handoff_witness`,
`composed_teardown_extraction_finish_witness`, `composed_raw_teardown_claimed_breaks_inv`,
`composed_shell_destroy_then_claim_refused`, `unpin_allowed_after_destroy`,
`pin_return_after_destroy_witness`, `zero_ref_access_refused`,
`zero_ref_unpinned_access_refused`, `consumed_target_creation_refused` and
`nonconsumed_target_creation_witness`; the effect/fast-path slice (`Effect`, `ThreadOp`,
`thread_step_records_effect`, `finalizing_drop_under_lock_refused`,
`forbidden_effect_under_lock_breaks_invariant`, `native_allocation_under_lock_witness`, the
single-field `fast_path_*_rejected` negative controls and `callback_context_checked`); the capacity-
one channel slice (`ChannelState`, `ChannelStep`, `ChannelReachable`, `ChannelInv`,
`ChannelSliceAccepted`, `ChannelTrace`, `channelRun?`, `channelRunStop`,
`channelSliceGoodOps`/`channelSliceGoodTerminal`, `channelSliceSwappedOps`/
`channelSliceSwappedTerminal`, `channelSliceStaleNoticeOps`, `channelSlicePreunlockOps`,
`channelSliceRepeatedBulkOps`, `channelSliceLiveOwnerOps`, `channelSliceStopBeforeCommitOps`,
`ChannelState.RunnableAttempt`/`channel_take_requires_runnable_attempt` and
`channel_refused_entry_never_authorizes_take` for take authority,
`channel_notice_requires_outstanding_allowed`, `channel_commit_under_lock_no_resolution`,
`channel_resolve_requires_unlock`, `channel_resolutions_require_unlock`,
`channel_refusal_preserves_commit`, `channel_take_requires_open_or_closing`,
`channel_good_ops_accepted`, the exact rejection theorems
`channel_slice_swapped_mutant_rejected`, `channel_slice_stale_notice_rejected`,
`channel_slice_preunlock_rejected`, `channel_slice_repeated_bulk_rejected`, and the witness
theorems `capacity_one_channel_two_receivers_witness`,
`channel_slice_live_owner_terminal_witness` and
`capacity_one_channel_stop_before_commit_complete`); and the identity-keyed I/O seam
(`HandleId`, `TimerId`, `RequestKey`, `TimerKey`, `IoTerminalKind`, `IoRequestStatus`,
`IoSeamState`, `SeamEvent`, `SeamOutcome`, `IoSeamStep`, `IoSeamInv`, `IoSeamReachable`,
`IoCountProjection`, `CapabilityLaw`, `referenceSeam`, `wrongRefusalAdapter`,
`capability_clock_determined`, `ioSeam_reachable_inv`, `io_count_projection_partition`,
`io_pending_terminal_disjoint`, `io_duplicate_terminal_refused`,
`io_stale_identity_completion_refused`, `io_two_token_cancel_close_witness`,
`io_readiness_interest_witness`, `io_bounded_read_eof_and_would_block_witness`,
`io_timer_stale_generation_witness`, `io_loop_wake_coalesced_witness`,
`io_logical_cancel_retire_witness`, `io_handle_reuse_generation_witness`, the extension of
`io_closing_refuses_and_settles_witness` through completion and settlement,
`ioReachableSample`/`io_reachable_positive_sample`, `referenceSeam_lawful`,
`referenceSeam_accepts_each_method`, `capability_write_submission_event`,
`capability_accept_connect_submission_event`, `capability_write_terminal_shape_locked`,
`capability_every_outcome_method_agrees`, `capability_success_existentials_reachable`,
`capability_wrong_refusal_adapter_rejected`, `capability_wrong_event_adapter_rejected`,
`io_timer_stale_cancel_refused`, `io_timer_current_cancel_witness`, the linked reference paths
`reference_listener_accept_child_path`, `reference_stream_connect_completed_path`,
`reference_write_suffix_path`, `reference_cancel_lifecycle_path`,
`reference_readiness_reuse_path`, `reference_timer_rearm_path`, `reference_wake_clock_path`,
`reference_io_linked_witness` and `referenceSeam_wake_and_clock_witness`). Evaluated
behavior records additionally cover `ring-ab` (read from the model's `ringABStart`/`ringABEnd`
states with a compiled `RingStep` chain proving `RingReachable ringABEnd`: committed A with
`kickFailed`, `kickDebt = some 1`, retained/drainable once, distinct B refused pre-publication with
`refusedB = [2]` and legacy `wakeFailed` conservative inference), `wake-protocol` (strict-refused
resolution preserving committed state, owner stop/cleanup and re-parked generation), `spsc-arm`
(projection only while empty, named obligation and fault), `slot-reuse`
(extracting/tombstoned/drain-complete/safe-free fields, idempotent destroy, aborted payload owner
and identity histories `[1, 2]`), `regression-guards` (zero-reference pin authority, locked
allocation count, request-keyed completion removal), `credit-teardown` (two distinct credits on one
object disposed once with identity-preserving teardown and a swapped-id negative control),
`effects-fastpath` (forbidden-under-lock/forbidden-on-fast-path effect values and single-field bad
fast-path controls), `channel-slice` (read from the model's computed `channelSliceGoodTerminal`
and `channelSliceSwappedTerminal`: capacity-one payload A delivered once to receiver S, waiter
phases `done`/`closed`, two waiters, retired wake and close notices, resolution route
`[strictRefused:7, accepted:8]`, holding lock false, wake resolutions 3, and the swapped terminal
phase `open` with buffer `[1]` and pending credit `[1]`), `io-seam` (read from the model's
reachable `ioReachableSample`: pending/cancel-requested/terminal count projection, closing handle,
released buffer, retired backend and physical ack flags, clock `0`, no timers, wake coalescing `0`,
one readiness observation with inactive readiness, terminal-history uniqueness and a swapped-token
identity control) and `trusted-base` (12 assumptions split 5/4/3, 8 obligation specifications with
per-obligation assumption/event lengths and responsible layers, shared criterion, criterion
validity, nonempty specs, all obligations undischarged and zero progress premises in safety
obligations). The C11 trace-level protocol
claims are checked with quantified transition properties, reachable premises and evaluated records:
`MailboxStep`/`MailboxTrace` prove close-phase rank nondecreasing on every offer/take/close/settle
edge and lifted to traces/reachable histories via `close_phase_monotone` (used positively on an
actual close edge and quantified over all edges), `mailbox_trace_phase_monotone` and
`mailbox_reachable_phase_monotone`; closed states never reopen on an edge or trace
(`mailbox_never_reopens_closed_step`, `mailbox_never_reopens_closed_trace`), the stronger
`MailboxInv.never_reopens` and `closed_iff_settled` invariants hold on reachable states, and
`MailboxState.reopenMutant` is proved to break monotonicity and the invariant. The mailbox public
mapping is pinned by `mailbox_public_take_mapping`,
`mailbox_close_empty_take_observation` and `mailbox_drain_before_settle_observation` (internal
`.empty` on closing-empty maps to public `.closed`, and repeated close is a no-op). The
identity-bearing queue generalizes `QueueReachable.init n` to every positive capacity with
`queue_create_zero_refused` (`queueCreate 0 = refused invalid`), capacity-one witness, FIFO head
identity (`queue_take_returns_head`, `queue_sequential_fifo_witness`), concurrent-order
unspecified witness, and order/identity mutations preserving totals but violating history order
rejected by `QueueInv.history_order`. Matched-rights mutex exclusion replaces the arithmetic
net-count claim: `sem_net_count_bound` is named as a net-count bound and
`sem_unmatched_release_two_acquires_witness` keeps the old counterexample, while `MutexState`
issues identified acquisition rights and proves `mutex_at_most_one_holder`/`mutex_exclusion` under
matching release rights with `mutex_matched_witness`, `mutex_unmatched_release_refused_witness`,
`mutex_second_acquire_refused_witness` and `badMutexTwoHeld_breaks_invariant`. Sticky refusal is
proved for the same resource generation across offer and take retries
(`resource_closed_sticky_across_retries`, `resource_closed_offer_take_sticky`,
`resource_permanent_failure_sticky_same_generation`), with the taxonomy separating
corrected-input, state-change, new-attempt and same-generation sticky recovery and witnesses for
each; `TakeOutcome.refusal?` classifies takes beside offers. New evaluated behavior records are
parsed and field-asserted in the shell: `mailbox-public`, `queue-identity` (ghost order `[1, 2]`
vs mutations `[2, 1]` and `[1, 1]` with equal totals and false history detector), `mutex-matched`
(net-count old counterexample versus matched refusal/exclusion), and `refusal-sticky` (closed
offer/take/retry outcomes, same-generation preservation, new-generation success and all recovery
classes). The quantified checks are compiled examples rather than self-reported `checked` marker
fields. The axiom audit confirms every theorem/witness in the `theorems` array and every private helper
theorem in the `private_theorems` array depends only on a subset of
`{propext, Classical.choice, Quot.sound}` and contains no `sorryAx`. Private helpers are resolved
through the Lean environment under their internal names
(`_private.LeanInCore.Model.RuntimeContract.0.LeanInCore.Model.RuntimeContract.<name>` or
`_private.LeanInCoreProofs.Model.SyncCoreConcrete.0.LeanInCoreProofs.Model.SyncCoreConcrete.<name>`) and their axioms
are collected per declaration; a missing private declaration fails checker compilation. Same-run controls: a
synthetic custom axiom is detected and rejected by the same auditor; a synthetic `sorry` reports
`sorryAx` and is rejected; a nonexistent theorem probe fails compilation. Missing/failed
declarations, build/compile failure, malformed checker records or failed controls are setup
failures (exit `2`).

Post-R228 evidence (issue #235) is checked by the same compiled checker without weakening those
controls. The `theorems` probe and axiom audit include the common falsifiable history relation and
its good/rejected histories (`history_relation_accepts_good`,
`history_rejects_wrong_recipient`, `history_rejects_reordered_nonoverlap`,
`history_mutants_equal_totals`, `history_relation_not_self_fulfilling`,
`implementation_relation_falsifiable`, `obligationSpecs_share_history_relation`), the concrete
history validation mutants rejected by `history_duplicate_completion_rejected`,
`history_mismatched_completion_rejected`, `history_wrong_credit_pairing_rejected`,
`history_reversed_fifo_rejected`, `history_invented_close_rejected`,
`history_submit_after_close_rejected`, `history_refusal_effectful_rejected` and
`history_projection_disagreement_rejected` (with `history_submit_requires_open` proving the
accepted abstract `HistoryStep.submit` requires `s.closed = false`, so no post-close abstract
submit transition exists alongside the concrete submit-after-close mutant), the effect-free
refusal transition witness
`history_refusal_transition_witness` (`historyRefusedSend`/`historyRefusedSendAbstract`), the
pending-commit/event-time witnesses (`historyPendingCommit`, `historyPendingCommitReordered`,
`history_pending_commit_witness`, `history_storage_order_irrelevant`), domain projection
`history_accepted_projects_domains` with call-derived waiter projection fields (checked with
`callProjection .waiterProtocol` retaining the refused result rather than a hard-coded accepted
outcome) and the call-effect evidence witness `history_effect_evidence_witness` (`HistoryEffect`
constructors `lockScope`/`allocated`/`callbackInvoked`/`policyDecided`, accepted
`ObligationOp.effect`/`HistoryStep.effect` calls, `historyEffectEvidence`/
`historyEffectEvidenceAbstract`, `historyEffectEvidenceExpected`/
`historyEffectEvidencePolicyExpected`, and `DomainProjection.effects` plus the callback and policy
tuple projections retaining all four effect kinds with actor attribution from the same accepted
execution, abstract-only);
the ownership composition and teardown quiescence theorems (`composed_teardown_finish_inv`,
`composed_teardown_writer_handoff_witness`, `composed_teardown_extraction_finish_witness`,
`composed_raw_teardown_claimed_breaks_inv`, `caller_credit_cannot_back_slot`,
`slot_claim_with_backing_credit_witness`, `credit_cannot_be_consumed_while_batch_outstanding`,
`batch_shared_credit_refused`, `shell_destroy_blocked_while_slot_holds_payload`,
`pin_return_after_destroy_witness`, `zero_ref_unpinned_access_refused` and
`consumed_target_creation_refused`); the per-entry wake-generation and mixed-batch witnesses, the
arm responsibility/fault-closure facts, the claimed-slot destroy handoff and pin/finalization
controls; the aligned capacity-one channel slice with take authority and the exact
swap/stale-notice/preunlock/repeated-bulk mutants plus live-owner and stop-before-commit
witnesses; the I/O terminal-shape/bounds, physical-ack buffer lifetime, stale-readiness/reuse,
canonical request and timer-rearm facts, the pure `referenceSeam` capability instance with
`referenceSeam_lawful`, `referenceSeam_accepts_each_method`,
`capability_write_submission_event`, `capability_accept_connect_submission_event`,
`capability_wrong_refusal_adapter_rejected`, `capability_wrong_event_adapter_rejected`, the linked
reference paths (`reference_listener_accept_child_path`, `reference_stream_connect_completed_path`,
`reference_write_suffix_path`, `reference_cancel_lifecycle_path`, `reference_readiness_reuse_path`,
`reference_timer_rearm_path`, `reference_wake_clock_path`, `reference_io_linked_witness` and
`referenceSeam_wake_and_clock_witness`) and the reachable positive sample
`ioReachableSample`/`io_reachable_positive_sample` (closing handle, physical ack before release,
inactive readiness, key1 terminal cancelled, key2 pending, clock/timer/wake values); and the
permanent-failure universal theorem
`resource_permanent_failure_no_success_same_generation`. The evaluated `post-r228-evidence` record
contains only values computed from model definitions (`goodCalls`, `badCalls`, `reorderedCalls`,
`totalsEqual`, `goodLinearization`, `channelSliceOps`, `terminalShapes`, `obligationsOpen`), with
no literal self-fulfilling `checked` or `relationShared` fields; the other behavior records remove
the same literal markers. The closed generation-0 handle with a pending request is exercised as the
negative fixture (`io_closed_generation_pending_negative`, `io_closed_pending_unreachable`), not as
reachable positive behavior. The model proves abstract protocol invariants and witness reachability
only: native refinement, the Lean/native ABI mapping, compiler/FFI correspondence and weak-memory
obligations remain explicitly undischarged, and the capacity-one channel proof-slice acceptance is
abstract only.

Issue #241 extends the same compiled checker and axiom audit without weakening controls.
Issue #250 extends the same compiled checker and axiom audit with the additional channel,
capability, read-replay, common-history and ownership vocabulary, fixtures, theorems and record
fields for the post-#241 model repairs. Required channel vocabulary and theorems include
`ChannelState.noticeEntriesDisposed`,
`ChannelState.noticeAllDisposed`, `ChannelState.resolveNoticeEntries`,
`ChannelState.resolveNoticeCleanupOk`, `ChannelState.freshAccessBool`, `ChannelState.FreshAccess`,
`channelSliceMixedBulkOps`, `channelSliceMixedCancelRetireOps`, `channelSliceFreshReceiveOps`,
`cancelRetireEntry`, `registerFreshConsumer`, `takeFreshPayload`,
`channel_notice_non_detached_disposition`, `channel_resolve_notice_partial_stays_detached`,
`channel_resolve_notice_requires_cleanup`, `channel_cancel_retire_exact_entry`,
`channel_cancel_waiter_preserves_notice_captures`,
`channel_fresh_access_requires_live_preparing`, `channel_fresh_receive_requires_access`,
`channel_stopped_cleanup_fresh_receive_refused`, `channel_slice_accepted_entries_disposed`,
`channel_slice_mixed_bulk_rejected`, `channel_slice_mixed_cancel_retire_accepted`,
`channel_fresh_receive_slice_accepted`,
`channel_fresh_receive_after_unparked_send_witness`, `ChannelState.recheckDisposedBool`,
`channelSliceStaleCancelRetireOps`, `channelSliceClosingDrainOps`,
`channelSliceClosingDrainNoTakeOps`, `channel_cancel_retire_requires_same_generation_cancelled`,
`channel_repark_requires_old_generation_disposed`,
`channel_fresh_register_closing_requires_buffer`, `channel_settle_close_requires_empty_buffer`,
`channel_settle_close_clean`, `channel_slice_stale_cancel_retire_rejected`,
`channel_closing_drain_slice_accepted`, `channel_closing_drain_witness` and
`channel_closing_drain_without_take_rejected`. The mixed-bulk rejection, mixed
cancel-retire acceptance, stale-cancel-retire rejection, closing-drain acceptance/no-take
rejection, fresh-receive acceptance and the good, live-owner and stop-before-commit schedule
acceptances are compiled Lean examples and are axiom-audited; the evaluated `channel-slice`
record reports the good terminal fields plus `entriesDisposed`, the operation-list lengths
`mixedBulkOps`, `mixedCancelRetireOps`, `freshReceiveOps`, `closingDrainOps`,
`closingDrainNoTakeOps` and `staleCancelRetireOps`, and the computed closing-drain/no-take/
stale-cancel run outcomes (`closingDrainOk`, `closingDrainNoTakeRejected`,
`staleCancelRetireRejected`). The `channelSliceMixedBulkOps` fault is not isolated to one guard:
it combines a whole-notice bulk accepted resolution over a mixed stopped/live capture, a
cancellation without explicit entry retirement and an unretired detached notice before close;
`channelSliceStaleCancelRetireOps` likewise contains both a repark whose old-generation capture is
still unresolved and a cross-generation cancel-retire request. Required
capability-law vocabulary and theorems include `SeamOutcome.externalFailure`, `RefusalTarget`,
`RefusalCauseValid`, `IoSeamState.hasDuplicateHandleId`, `IoSeamState.handlePhaseAtGen`,
`IoSeamState.handleClosedOrClosingAnyGen`, `IoSeamState.reservedChildren`,
`IoSeamState.ChildFreshOrReserved`, `IoSeamStep.reserveChild`, `zeroDurationTimerSeam`,
`alwaysClosedCancelSeam`, `unreachableSuccessSeam`, `ignoredReadHandleSeam`,
`ignoredCancelTokenSeam`, `ioSeam_handles_id_unique`, `ioSeam_no_duplicate_handle_id`,
`capability_timer_arm_due`, `capability_zero_duration_timer_seam_rejected`,
`capability_refusal_state_justified`, `capability_always_closed_cancel_seam_rejected`,
`capability_unreachable_success_seam_rejected`,
`capability_ignored_read_handle_argument_rejected`,
`capability_ignored_cancel_token_argument_rejected`,
`io_accept_completed_requires_fresh_or_reserved`,
`io_accept_completed_listener_self_refused`, `io_accept_reserved_child_witness`,
`IoSeamState.claimedChildren`, `SeamEvent.childReserved`, `SeamEvent.childClaimDisposed`,
`IoSeamStep.registerClaimedChild`, `IoSeamStep.disposeChildClaim`,
`io_accept_completed_claims_child`, `io_accept_completed_claimed_child_refused`,
`io_register_claimed_child_consumes_claim`, `io_register_reserved_child_refused`,
`io_unrelated_registration_preserves_claimed_child`, `io_dispose_claim_releases_child`,
`io_two_distinct_accept_children_witness`, `io_duplicate_accept_child_rejected_witness`,
`io_reserved_child_direct_register_refused_witness`, `io_claim_disposal_witness` and the updated
`capability_success_existentials_reachable` covering all 13 non-clock capabilities. The accepted
child is atomically claimed until exact claimed-child registration or explicit disposal; a second
accept for the same child, direct registration of a reserved child and claimed-child registration
through ordinary `registerHandle` are refused, while registration of a distinct child preserves
another child's claim. The `io-seam` record reports `reservedChildren` and `claimedChildren`
counts for the reachable sample. Required
cancellable-read replay vocabulary and theorems include `ReadOp`, `ReadTarget`, `ReadCallResult`,
`ReadCall`, `ReadExternalEvent`, `ReadHistory`, `ReadSnapshot`, `ReadReplayAction`,
`ReadReplayState`, `ReadReplayStep`, `ReadReplayTrace`, `ReadOrderOK`, `readSortedActions`,
`ReadCallsMatched`, `ReadEventsMatched`, `ReadTerminalFormsMatched`, `ReadPrefixAgreement`,
`ReadHistoryAccepted`, `readHistoryAccepted_iff_ordered_replay`, `ReadCall.resultEvent?`,
`ReadReplayState.projection`, `ReadHistory.concreteSnapshotAt`, `readCancelWinHistory`,
`readCompletionWinHistory`, `readDualTerminalHistory`, `readStoragePermuted`,
`read_order_storage_perm`, `read_cancel_win_history_accepted`,
`read_completion_win_history_accepted`, `read_dual_terminal_history_accepted`,
`read_cancel_win_storage_perm_accepted`, `read_cancel_win_requires_ack_before_release`,
`read_completion_after_cancel_supplies_ack`, `read_replay_prefix_agreement`,
`read_replay_endpoint_no_residual_debt`, `read_storage_permutation_accepted`,
`read_replay_emits_legal_io_steps`, `read_replay_credit_transition_exact`,
`ReadAttempt`, `ReadTerminalObservation`, `ReadTerminalActionCoverage`,
`ReadTerminalPrefixUnique`, `ReadHistoryFullyRetired`, `readRefusalValid`, `readCallFieldsOK`,
`readTerminalActionCoverageB`, `readTerminalPrefixUniqueB`, `read_raw_terminal_coverage`,
`read_terminal_prefix_unique`, `read_terminal_distinct_outcomes`,
`read_terminal_action_has_source`, `readApply?_emits_io_step`, `read_call_commit_return_consistent`,
`read_replay_released_no_authority`, `read_replay_order_general`,
`read_fully_retired_history_no_residual_debt`,
`read_unused_returnedAt_preserves_observable_replay`,
`read_unfinished_prefix_returnedAt_irrelevant`, `read_unfinished_prefix_need_not_fully_retired`,
`read_unfinished_prefix_history_accepted`, `read_cancel_win_history_fully_retired`,
`read_completion_win_history_fully_retired`, `read_dual_terminal_history_fully_retired`,
`read_cancel_win_history_no_debt`, `read_completion_win_history_no_debt`,
`read_dual_terminal_history_no_debt`, `readMaskedTerminalHistory`,
`readMismatchedReturnedCreditHistory`, `readMismatchedReturnedOwnerHistory`,
`readReturnOnlyDuplicateHistory`, `readUnsupportedEffectHistory`,
`readUnjustifiedRefusalHistory`, `readOverBoundTerminalHistory`, `readUnfinishedPrefixHistoryA`,
`readUnfinishedPrefixHistoryB`, `readOpenPrefixHistory`, `readPendingSubmitInvocationHistory`,
`readCallOnlyTerminalHistory`, `readSubstitutedCreditIdHistory`, and the eighteen rejection
theorems (`read_duplicate_terminal_rejected`, `read_swapped_token_rejected`,
`read_stale_generation_rejected`, `read_completion_before_submit_rejected`,
`read_wrong_terminal_kind_rejected`, `read_release_before_ack_rejected`,
`read_duplicate_credit_rejected`, `read_future_credit_rejected`,
`read_post_close_submit_rejected`, `read_masked_terminal_rejected`,
`read_mismatched_returned_credit_rejected`, `read_mismatched_returned_owner_rejected`,
`read_return_only_duplicate_rejected`, `read_unsupported_effect_rejected`,
`read_unjustified_refusal_rejected`, `read_over_bound_terminal_rejected`,
`read_call_only_terminal_rejected`, `read_substituted_credit_id_rejected`, plus the accepted
pending-submit theorem `read_pending_submit_invocation_accepted` and no-authority theorem
`read_pending_submit_no_authority`); the implemented replay
uses `ReadReplayAction.time`/`rank`/`tieNats`, the canonical `actions = readSortedActions h`
clause of `ReadOrderOK`, per-call `ReadCall.resultEvent?` legality, refusal validation through
`readRefusalValid`, transfer evidence plus released-endpoint credit clearing, raw terminal
coverage/source and prefix uniqueness, canonical endpoint credit-holder/released checks, and
step-indexed prefix projection. `readCallCreditOK` validates submit credit at visibility only:
`readPendingSubmitInvocationHistory` is an invocation-only pending submit accepted with no
authority before visibility, while `readCallOnlyTerminalHistory` is rejected because a raw
external terminal remains mandatory (call-only evidence is outside the profile) and
`readSubstitutedCreditIdHistory` rejects the same-length credit-ID substitution (returned
credit-creation `CreditId.mk 2` against committed `CreditId.mk 1`, distinct from duplicate-credit
visibility). The read negative fixtures have distinct faults rather than a
blanket single-fault claim: `readDuplicateTerminalHistory` carries conflicting terminal results
(both read terminal views with different byte counts); `readSwappedTokenHistory` gives the completion event a different token identity
than the call keys; `readStaleGenerationHistory` submits on a stale handle generation;
`readCompletionBeforeSubmitHistory` places the terminal before submission; `readWrongTerminalKindHistory`
uses a write-completion kind for a stream-read; `readReleaseBeforeAckHistory` releases before
physical acknowledgment; `readDuplicateCreditHistory` carries a duplicate credit-creation
transfer shape; `readSubstitutedCreditIdHistory` changes only the returned credit-creation transfer from
`CreditId.mk 1` to same-length `CreditId.mk 2` while the committed list keeps `CreditId.mk 1`
(rejected by `ReadCall.commitReturnConsistent`/`readCallFieldsOK`); `readCallOnlyTerminalHistory`
deletes the external terminal at time 8 from the dual-terminal fixture leaving a call-only
terminal with no raw source (`read_call_only_terminal_rejected`), consistent with the mandatory
raw external terminal profile choice; `readPendingSubmitInvocationHistory` is accepted as an
invocation-only pending submit with no authority before visibility; `readFutureCreditHistory` is the call-free missing buffer-credit creation whose fault is
detected at the submittedTyped prefix projection and at `bufferReleased`; `readPostCloseSubmitHistory`
is the single post-close submit commitment; `readMaskedTerminalHistory` pairs an unreachable
`returned = false` completeRead phantom with an external terminal alias at time 8 alongside the
cancel-win event: raw-terminal coverage still passes (each raw observation has an external action),
and rejection comes from terminal-form uniqueness (`readTerminalFormsOK`), same-key terminal prefix
uniqueness (`readTerminalPrefixUniqueB`) and the ordered replay (`ioSeamApply?` refusing the second
terminal action); `readMismatchedReturnedCreditHistory` and
`readMismatchedReturnedOwnerHistory` change returned-call credit/owner views against the committed
fields; `readReturnOnlyDuplicateHistory` moves the returned completion call's `returnedAt` past the
event time; `readUnsupportedEffectHistory` attaches a nonempty effect to a read call;
`readUnjustifiedRefusalHistory` asserts a backpressure refusal for a cancel attempt that is not
state-justified; and `readOverBoundTerminalHistory` reports a read completion beyond its bound.
`readUnfinishedPrefixHistoryA` and `B` are accepted pending-cancel prefixes with `returned = false`
and different unused `returnedAt` values, and their observable replay is equal while the prefix
need not be fully retired; `readOpenPrefixHistory` is accepted but not fully retired. Required
common-history vocabulary and theorems include
`HistoryState.queues`/`queueOf`/`setQueue`/`appendQueue`, `HistoryState.creditBindings`,
`concreteSends`/`concreteTakes`/`concreteFifoOK`/`concreteCallIdsOK`/`concreteCloseOK`/
`concreteSubmitAfterCloseOK`/`concreteRefusalEffectFree`, `TimedEntry`, `sortTimed`,
`ConcreteCall.visibleEntries`, `ConcreteCall.commitPoint`, `ConcreteCall.visibilityTime`,
`concreteCallTimingOK`, `concretePendingRecordOK`, `HistoryState.requestCredits`,
`HistoryState.unreleasedRequestCredits`, `HistoryState.noOutstandingRequestCredit`,
`concreteRequestCreditCreated`, `concreteTransferFreeCompletionNoOutstandingCredit`,
`concreteCompleteNoOutstandingCredit`, `HistoryCompletionStep`, `AbstractEvent`,
`AbstractEvent.visibleEntry`, `AbstractEvent.le`, `AbstractReplay`, `insertEvent`, `sortEvents`,
`canonicalAbstractEvents`, `concreteOrderedEntries`, `concreteEntriesForPrefix`,
`HistoryOrderedPrefixes`, `HistoryState.creditedLiveRequestKeys`,
`HistoryState.pendingCreditBindingCount`, `HistoryState.creditBindingInvariant`,
`HistoryState.pendingProjection`, `HistoryState.committedProjection`, `DomainIdentity`,
`SharedObservation`, `SharedIdentityMatches`, `Implementation`, `ImplementationRefines`,
`ConcreteHistory.domainIdentity`, `ReadHistory.domainIdentity`,
`ChannelOp.noticeIdentity?`, `ChannelOp.waiterGen?`, `channelSliceIdentities`,
`refClaimedChildBindState`, `claimConsumingBindSeam`, `readPendingSubmitInvocationHistory`,
`readCallOnlyTerminalHistory`, `readSubstitutedCreditIdHistory`,
`historyRefusalJustified`, `HistoryEffect.freeAllowed`, `HistoryEffect.actorMatches`,
`TransferBackedAt`, `TransferConsumptionUnique`, `completionProjection`, `acceptedCallTuples`,
`ioLifecycle`, `history_take_requires_fifo_head`, `history_fifo_take_skipping_head_rejected`,
`history_take_requires_committed_bound_credit`, `history_refused_send_not_backing_rejected`,
`history_terminal_forms_agree`, `history_duplicate_terminal_across_forms_rejected`,
`historyCompletionTransferAccepted`, `historyCompletionTransferAcceptedAbstract`,
`history_completion_transfer_accepted_witness`,
`history_completion_transfers_prior_and_unique`,
`history_completion_transfer_future_rejected`, `history_completion_double_consume_rejected`,
`history_transfer_free_completion_no_outstanding_credit`,
`history_credited_settlement_has_release`, `history_missing_read_release_rejected`,
`history_credited_complete_call_rejected`, `canonicalAbstractEvents_perm`,
`canonicalAbstractEvents_ordered`, `canonicalAbstractEvents_call_id_tie`,
`canonicalAbstractEvents_calls_before_completions`, `abstractReplay_take`,
`history_ordered_prefix_transfer_folds`, `history_tie_reversed_call_id_rejected`,
`history_tie_legal_accepted`, `history_tie_legal_endpoint_empty`,
`history_commit_before_invocation_rejected`, `history_commit_after_return_rejected`,
`history_early_commit_late_return_accepted`, `history_early_commit_pending_prefix_accepted`,
`history_pending_uncommitted_close_rejected`, `history_pending_uncommitted_submit_rejected`,
`history_refused_take_behind_head_rejected`, `history_credit_binding_invariant`,
`history_completion_credit_binding_invariant`, `history_replay_credit_binding_invariant`,
`history_accepted_prefix_credit_binding`, `history_accepted_transfer_folds_match_replay`,
`history_completion_no_stranded_request_credit`, `history_completion_fixture_prefix_states`,
`capability_bind_admitted_excludes_claimed`, `capability_claimed_child_bind_mutant_rejected`,
`io_authorized_child_install_witness`, `capability_child_claim_bind_controls`,
`read_pending_submit_invocation_accepted`, `read_pending_submit_no_authority`,
`read_call_only_terminal_rejected`, `read_substituted_credit_id_rejected`,
`implementation_refines_applicable_domains`,
`history_close_requires_closed_result` (the disjunction `a.result = .closed ∨ ∃ r,
a.result = .refused r`), `history_close_completed_result_rejected`,
`history_refused_close_no_cutoff_witness`, `history_submit_after_close_refused_witness`,
`history_free_effect_restricted`, `history_free_delivery_refused`,
`history_wrong_allocator_rejected`, `history_prefix_sorted_event_time`,
`history_committed_effect_swap_rejected`, `history_returned_commit_visible_at_commit`,
`history_accepted_storage_permutation`, `history_transfer_storage_order_irrelevant`,
`history_refusal_state_justified`, `history_refused_send_open_rejected`,
`history_refused_take_without_send_witness`, `history_projection_replay_excludes_refused_sends`,
`history_projection_retains_completions_and_io_lifecycle`, `history_commit_point_binds_linearization`,
`history_closed_take_refusal_requires_empty_queue`, `history_closed_take_buffered_rejected`,
`history_closed_take_empty_refusal_witness`, `history_paired_transfer_rejected`,
`history_completion_read_credit_released_once`,
`history_completion_step_releases_bound_read_credit`,
`history_completion_credit_bound_to_submit`, `history_completion_paired_transfer_free`,
`history_completion_wrong_credit_rejected`, `history_completion_creation_rejected`,
`history_submit_effect_rejected`, `history_submit_consumed_transfer_rejected`,
`history_close_commit_overlap_submit_rejected`, `history_commit_before_invocation_rejected`,
`history_commit_after_return_rejected`, `history_early_commit_late_return_accepted`,
`history_early_commit_pending_prefix_accepted`, `history_pending_uncommitted_close_rejected`,
`history_pending_uncommitted_submit_rejected`, `history_refused_take_behind_head_rejected`,
`history_missing_read_release_rejected`, `history_credited_complete_call_rejected`,
`history_tie_reversed_call_id_rejected`, `history_tie_legal_accepted`,
`history_tie_legal_endpoint_empty`, `AbstractTrace.toReplay`,
`AbstractReplay.toTrace` and the updated `history_accepted_projects_domains`; the checker models
completion authority through `AbstractLegal.completions_legal`/`completions_nodup`/
`completion_results_valid`, the ordered call/completion merge through `AbstractReplay` over
`canonicalAbstractEvents`, and `HistoryMatches.submitCompletion` (no separate structure is
claimed). Issue #253 fixtures and assertions cover `historyMissingReadRelease`,
`historyCreditedCompleteCall`, `historyTieReversedCallId`/`historyTieLegal`,
`historyCommitBeforeInvocation`/`historyCommitAfterReturn`,
`historyEarlyCommitLateReturn`/`historyEarlyCommitPendingPrefix`,
`historyPendingUncommittedClose`/`historyPendingUncommittedSubmit`,
`historyRefusedTakeBehindHead`, the capability bind controls/mutant
(`capability_child_claim_bind_controls`, `claimConsumingBindSeam`), the read-profile fixtures
(`readPendingSubmitInvocationHistory`, `readCallOnlyTerminalHistory`,
`readSubstitutedCreditIdHistory`), the binding invariant/prefix-state/transfer-fold theorems and
the `SharedObservation`/`ImplementationRefines` domain gate; the checker's `issue-253` record
reports the derived concrete acceptance/rejection, timing, pending-record, canonical-order,
visibility and domain-identity facts, while the `read-replay` record reports `negCount = 18` plus
the pending-submit, call-only and substituted-credit fields. The checker examples also cover the
new immediate-release/canonical-order/timing/binding/domain theorems and preserve all existing
positives, negatives, controls and the built-in-only axiom audit. Completion-transfer acceptance is checked by
`history_completion_transfer_accepted_witness` over `historyCompletionTransferAccepted` (the
positive `cRead` read-credit / `cQueue` payload-credit base: submit K creates `cRead`, send A with
`cQueue` queues A, completion at 4 releases `cRead` once, and take at 7 drains A with `cQueue`);
compiled examples confirm `concreteHistoryOK` holds for that positive completion history and for
the close-then-empty-queue closed-refusal positive (`historyClosedTakeEmptyRefusal`), while
`concreteHistoryOK` rejects the concrete-check negatives (future/double/wrong/creation completion
checks, submit field constraints, commit-point cutoff and paired-terminal transfer freedom) and the
relation additionally rejects `historyClosedTakeBuffered` through the abstract closed-take
empty-queue refusal justification. Fault isolation is
claimed only where a control actually isolates one relation/fault: `historyDuplicateCompletion`
is a valid submit plus two completion events for the same key (duplicate one-shot key);
`historyMismatchedCompletion` is a valid submit plus a completion result/key mismatch;
`historyWrongCredit` is two full sends A/c1, B/c2 followed by full takes A/c2 and B/c1 (reversed
credit-payload pairing); `historyReversedFifo` is two sequential disjoint sends followed by take B
then take A (reversed drain order); `historyCompletionFutureTransfer` rebuilds the cRead/cQueue
base with completion at time 2 before the submit's observed return at 4 (future backing/authority);
`historyCompletionDoubleConsume` duplicates `.creditConsumed cRead` in the completion transfer
list (multiplicity); `historyCompletionWrongCredit` consumes `cQueue` instead of the submit-bound
`cRead`; `historyCompletionCreation` carries a `creditCreated` completion transfer;
`historySubmitEffect` and `historySubmitConsumedTransfer` violate the successful-submit field
constraints; `historyCloseCommitOverlapSubmit` has close invoked at 0, committed at 1 and returned
at 5 while submit is invoked at 2 and returned at 3 with no `committedAt`, so submit's commit point
(3) follows close's commit point (1) (post-close commit-point cutoff violation); `historyClosedTakeBuffered`
sends A, closes, then refuses a closed take while A remains queued (closed-take empty-queue
requirement); `historyPairedTransfer` has a transfer-free completed call and a completion event
carrying `.creditConsumed`, rejected by paired-terminal transfer freedom and by completion
credit backing/binding (`completion_transfers_backed`/`concreteCompletionCreditBound`).
`historyRefusedSendBacking` is a
refused input-invalid send (`validInput = false`) followed by an accepted take whose credit is
created for a different payload, so the isolated relation fault is the backing/credit-binding
pairing; `historyRefusedSend` is an effect-free closed refusal from an open state (justification
fault); `historyFifoHeadSkipped` skips the FIFO head; `historyDuplicateTerminalAcrossForms` gives
a submit call, completed call and completion event for one key; `historyPendingCommitBadEffect`
swaps committed effects; `historyFreeDelivery` and `historyWrongAllocator` violate the free-effect
vocabulary/actor match; `historyCloseCompletedResult`, `historyRefusalEffectful`,
`historySubmitAfterClose` and `historyInventoryClose` each violate their named constraint. The
future-credit read history has no call but carries external handle registration, typed submission
and terminal completion events, so its request is terminal with physical acknowledgment and the
seam accepts the release. Its missing-credit fault is detected at the submittedTyped prefix
projection (the concrete snapshot has `bufferAuthority` true while the replay projection has
`bufferAuthority` false because `bufferCredit = none`) as well as at `bufferReleased`, where the
seam accepts the release while the replay stops with `bufferCredit = none`. Compiled read examples
confirm `readCallStructureOK` holds for `readFutureCreditHistory` and
`readPostCloseSubmitHistory`, and the prefix/replay checks fail; the read record's `negCount` is
16 (the 9 prior plus 7 new negatives), with `negRejected = true`, and reports per-positive
`cancelHolder`/`completionHolder`/`dualHolder` (`none`), `cancelReleased`/`completionReleased`/
`dualReleased` (`true`), `cancelCoverage`/`completionCoverage` and `cancelPrefixUnique`/
`completionPrefixUnique` (`true`), `cancelRetired`/`completionRetired` (`true`),
`unfinishedAccepted` (`true`), and `openPrefixAccepted` (`true`) with `openPrefixRetired` (`false`).
`concreteCompletionChecks` checks call authority, prior-observation transfer backing, bound
submit-credit transfers for read completions, read-only consumption, paired transfer-free forms
and cross-form consumption uniqueness. The common-history state's `bufferFull` and
`failureEvidence` fields are never set by a `HistoryStep` from `historyInitial`, so
`.backpressure`, `.attemptFailed` and `.unrecoverable` refusal justifications are unreachable
there; that limitation is recorded, not proved. The concrete FIFO/backing checks use invocation
order as an explicit profile restriction (overlapping/blocking calls whose drain order differs
from invocation order are outside the profile); `HistoryMatches.nonoverlap` remains enforced
separately. Ownership and teardown vocabulary/theorems include
`ComposedInv.residual_credit_objects_agree`,
`ComposedInv.payload_object_live_for_residual_credit`,
`ComposedInv.residual_credit_payload_refs_positive`, `ComposedStep.teardownFinish`,
`TeardownQuiescent`, `composed_backing_continuous`,
`composed_live_credit_keeps_payload_obj_live`, `composed_interchangeable_backing_witness`,
`composed_specific_credit_identity_not_bound`, `composed_teardown_finish_step_inv`,
`composed_teardown_finish_requires_quiescent`,
`composed_raw_teardown_claim_not_legal_step`,
`composed_reachable_residual_credit_refs_positive`,
`composed_last_payload_release_with_residual_credit_refused`,
`composed_credit_creation_requires_live_payload_root`,
`composed_last_release_residual_credit_refused_witness` and
`composed_residual_credit_refs_witness`; these backing, object-lifetime, residual-credit root
guard (residual live credits are not independent roots: last payload release requires
`c.payloadObj.refs > 1`, and every reachable state with a residual live credit has payload
`refs > 0`) and legal-teardown facts are compiled examples and axiom-audited, not
behavior-record fields (the `credit-teardown` record reports credit identity and teardown fields
only). Behavior records are model-derived
(`sem`, `mailbox-closing`, `wake-breaking`, `obj-handoff`, `ring-ab`, `wake-protocol`, `spsc-arm`,
`slot-reuse`, `regression-guards`, `credit-teardown`, `effects-fastpath`, `channel-slice`,
`io-seam`, `read-replay`, `mailbox-public`, `queue-identity`, `mutex-matched`, `refusal-sticky`,
`trusted-base`, `post-r228-evidence`, `issue-253`, `issue-258`) rather than self-fulfilling
literal markers; the channel,
capability/child-claim, read-replay and common-history record fields are computed from model
definitions; channel mixed-bulk/cancel-retire/stale-cancel-retire/fresh-receive/closing-drain
outcomes, capability-law refusal/due/reachable/child facts, ownership/backing/root-guard/teardown
laws and the history rejection theorems are compiled examples and axiom-audited; the axiom audit
remains `{propext, Classical.choice, Quot.sound}` with no `sorryAx`, and the existing
custom-axiom, sorry, nonexistent-theorem and source-forbidden-token controls remain. H9a
projection strengthening is not full ordered domain replay; H9b full ordered `DomainReplay`, full
common-history keyed cancellation, specific backing-credit identity/storage generation, numerical
refcount correspondence and native refinement/ABI/weak-memory/linearizability/progress are not
claimed or checked as proved.

Issue #258 extends the same compiled checker and axiom audit without weakening controls. The LL4
`vocab` and `theorems` arrays and compiled examples cover the repeated/fresh payload fixtures
(`historyRepeatedPayloadAfterDrain`, `historyFreshPayloadAfterDrain`,
`concreteCommittedPayloads`, `TransferConsumptionUnique`, `concreteConsumptionUnique`,
`history_repeated_payload_after_drain_rejected`, `history_fresh_payload_after_drain_accepted`,
`history_accepted_payload_occurrence_unique`), the keyed settlement fixtures and fold helpers
(`ConcreteCall.keyAuthority`, `KeyAction`, `TimedKeyEntry`, `ConcreteCall.keyAction?`,
`ConcreteCall.visibleKeyEntries`, `ConcreteCompletion.visibleKeyEntry`, `concreteKeyEntries`,
`abstractKeyEntries`, `foldKeyActions`, `concreteKeyEntriesForPrefix`, `settlementAuthorityWalk`,
`concreteSettlementAuthorityOK`, `historyStep_key_fold`, `historyCompletionStep_key_fold`,
`abstractReplay_key_projection`, the call/event/paired no-commit and early-commit fixtures, and
the tied reversed/legal fixtures with their acceptance and rejection theorems), the shared
read/channel observation definitions and fixtures (`commonRequiresRead`,
`commonRequiresChannel`, `ReadSubmitOccurrence`, `CommonSubmitOccurrence`, `ReadCommonAgreement`,
`ChannelWaiterIdentity`, `ChannelSendOccurrence`, `ChannelCloseOccurrence`,
`ChannelTakeOccurrence`, `ChannelProjection`, `channelProjection`, `ChannelTracePrefix`,
`ChannelObservationAccepted`, `ChannelCommonAgreement`,
`canonicalCommonCalls`, `commonChannelOccurrences`, `channelProjectionOccurrences`,
`ReadSubmitOccurrence.matchKey`, `CommonSubmitOccurrence.matchKey`, `SubmitMatchKey`,
`readFullKeyBindingOK`, `ChannelEvent`, `ChannelOccurrence`, `ChannelOccurrenceKind`,
`channelProjection`, `channelProjectionOccurrences`, `channelProjectionAttachConsumerEvents`,
`channelProjectionParkedToTaken`, `channelProjectionParkedIdentities`,
`channelProjectionSetWaiterPhase`, `channelRunClosedB`,
`SharedDomainsActivityOK`, `SharedDomainsAgree`, `readJoinedReadHistory`,
`readJoinedCommonHistory`, `sharedReadJoinedGood`, `readJoinedImpl`, the permuted and renamed
fixtures, the explicit-presence channel encoders (`encodeChannelOption`, `encodeChannelNatOption`,
`encodeChannelNotice`, `encodeChannelOwner`, `encodeChannelWaiterOption`,
`ChannelSendOccurrence.targetWaiterIdentity`), the unified cross-kind ordered agreement and
send-target/close-capture projection fixtures (`channelCloseOnlyConcreteCall`,
`channelCloseOnlyAbstractCall`, `channelCloseOnlyHistory`, `channelCloseOnlyAbstract`,
`channelSendOnlyConcreteCall`, `channelSendOnlyAbstractCall`, `channelSendOnlyHistory`,
`channelSendOnlyAbstract`, `channel_close_only_common_accepted`,
`channel_send_only_common_accepted`, `channelSliceCrossKindReorderedOps`,
`sharedChannelCrossKindReordered`, `channel_cross_kind_reordered_core_false`,
`channel_cross_kind_reordered_not_refines`, `channel_endpoint_common_occurrence_order`,
`channelSliceCloseCaptureOps`, `channelCloseCaptureCommonHistory`,
`channelCloseCaptureCommonAbstract`, `channelCloseCaptureImpl`, `sharedChannelCloseCaptureGood`,
`channelCloseCaptureSubstitutedHistory`, `sharedChannelCloseCaptureSubstituted`,
`sharedChannelCloseOnlyMissingView`, `channel_close_capture_requires_channel`,
`channel_close_only_missing_channel_not_refines`,
`channelSliceCloseNoCaptureOps`, `channelCloseNoCaptureCommonHistory`,
`channelCloseNoCaptureCommonAbstract`, `channelCloseNoCaptureImpl`,
`sharedChannelCloseNoCaptureGood`, `channelSendTargetPrefixOps`,
`channelSendTargetCommonHistory`, `channelSendTargetCommonAbstract`, `channelSendTargetImpl`,
`sharedChannelSendTargetGood`, `channelSendTargetCommonSubstitutedHistory`,
`sharedChannelSendTargetCommonSubstituted`, `channelSendTargetTraceSubstitutedOps`,
`sharedChannelSendTargetTraceSubstituted`, `channelZeroTargetPresentOps`,
`channelZeroTargetAbsentOps`, `channelZeroTargetAbsentCommonHistory`,
`channelZeroTargetAbsentCommonAbstract`, `sharedChannelZeroTargetMismatch`, `channelZeroTargetFreshConsumerRouteCommonHistory`,
`channel_closing_drain_prefix_send_consumers_none`,
`channel_closing_drain_terminal_send_consumer`,
`channel_closing_drain_terminal_take_consumer`,
`channel_zero_target_fresh_consumer_not_attached`,
`channel_zero_target_fresh_consumer_route_not_matched`) and all
missing-view/early-release/rename/splice/wrong-credit/consumer/generation negatives), and
`implementation_relation_falsifiable` with distinct read and channel witness conjuncts. Compiled
examples additionally
check cross-kind ordered agreement by rejecting reordered send/take/close traces while accepting
the common canonical order, state-faithful close capture with parked/cancelled/substituted
controls (parked close captures `[11, 0, 0, 1, 7]`, cancelled-consumer close captures only
`[11]`, and substituted capture is rejected), the close-only required-view control proving
`commonRequiresChannel channelCloseCaptureCommonHistory = true` and rejecting
`sharedChannelCloseOnlyMissingView` with no channel view, the send-target positive plus
common/trace substituted negatives, zero-target present/absent send-argument projection difference and mismatch
rejection, and explicit-presence encoding shapes (`[0, ...]` absent, `[1, ...]` present). The
corrected send schema encodes only producer, notice and target identity (eight slots, receiver
`none`), so a fresh-consumer registration never attaches a consumer to a send and the consumer is
filled only by an actual take: the prefix closing-drain send consumers are `none`
(`channel_closing_drain_prefix_send_consumers_none`), the terminal send and take consumer identity
is waiter 0 at generation 0 owned by owner 7
(`channel_closing_drain_terminal_send_consumer`,
`channel_closing_drain_terminal_take_consumer`), zero-target present/absent sends remain
unattached (`channel_zero_target_fresh_consumer_not_attached`), and the fresh-consumer-route
common history does not match either zero-target projection
(`channel_zero_target_fresh_consumer_route_not_matched`) with a compiled non-refinement example
over its `ImplementationRefines` singleton. Read/common agreement matches submit occurrences on
call ID, `RequestId`, credit, holder, actor and visible/commit/return times through
`ReadSubmitOccurrence.matchKey`/`CommonSubmitOccurrence.matchKey`/`SubmitMatchKey`; full
`RequestKey` event binding is the separate `readFullKeyBindingOK` check. The
checked examples assert positive acceptance and universal rejection for the new fixtures, the cut
values at 1/2/8/9, the refining read/channel/prefix implementations and the failed-singleton
rejection for every `DomainIdentity`; the axiom audit covers the new theorem names with only
`{propext, Classical.choice, Quot.sound}` and no `sorryAx`. The computed `issue-258` record uses
model definitions for every field (payload acceptance/rejection and commit lists, settlement
authority and concrete acceptance across call/event/paired forms, tied controls, key-prefix fold
correspondence, read cut credit/holder/status/debt and common pending counts, missing-view,
early-completion, owner/credit-rename, splice and failed-singleton rejection signals, storage
permutation and consistent-rename acceptance, channel ongoing-prefix/terminal/no-take acceptance,
prefix-against-endpoint agreement, wrong-credit/consumer/generation rejection signals,
cross-kind reorder order/core-rejection, close-capture/no-capture/substituted core signals and
computed close args, close-only required-view and missing-channel-view rejection signals
(`closeCaptureRequiresChannel`, `closeOnlyMissingViewSignal`), send-target core plus
common/trace substituted rejection signals and
computed send args (`[[5, 1, 10, 1, 0, 0, 1, 7]]`), zero-target present/absent send args
(`[[5, 1, 0, 1, 0, 0, 0, 0]]` and `[[5, 0, 0, 0, 0, 0, 0, 0]]`), projections-differ, mismatch
rejection and only-absent agreement signals, the corrected consumer-attribution fields
(`prefixSendConsumers = [none]`, `terminalSendConsumer = [0:0:some:7]`,
`terminalTakeConsumer = [0:0:some:7]`, `zeroTargetFreshNotAttached = true`,
`zeroTargetFreshRouteMismatchCoreFalse = true`), read/channel/prefix refining evidence and
nonempty shared-summary presence counts), and the shell
parses, requires one record and asserts every field; no literal self-fulfilling `checked` field is
used. The superseded fresh-registration consumer-attribution helpers and fields are absent from
the vocab/record references and replaced by the take-derived consumer controls above.
Missing/failed declarations, build/compile failure, malformed checker records or failed controls
remain setup failures (exit `2`).

Issue #260 extends the same compiled checker, record and axiom audit. The LL4 `vocab` and
`theorems` arrays and compiled examples cover the cut-bound channel and two-sided read-coverage
names: `SharedObservation.channelCut`, `channelCutBoundaryOK`, `commonChannelCalls`,
`commonChannelCallsVisibleThrough`, `commonChannelOccurrencesVisibleThrough`,
`ConcreteCall.channelOccurrence?`, `channelOccurrencePendingPayloads`,
`channelOccurrencePendingCredits`, `ChannelState.bufferedOccurrencesAgree`, `SubmitCoverageKey`,
`CompletionSettlementKey`, `commonSuccessfulSubmitCoverages`, `readSuccessfulSubmitKeys`,
`readSubmitCoverages`, `readSubmitCoverageB`, `concreteCallCompletionSettlement`,
`commonCompletionSettlements`, `readCompletionSettlements`, `readCompletionCoverageB`,
`channelSliceCrossKindReorderedSettledOps`, `channelJoinedCommonEndpointPermuted`,
`channelSliceCloseOnlyAgainstEndpointOps`, `channelPreSendCommonHistory`,
`sharedChannelPreSendEmpty`, `sharedChannelPresentEmptyEndpoint`,
`sharedChannelPresentEmptyNoCut`, `sharedChannelPresentEmptyThroughClose`,
`sharedChannelPresentEmptyWrongCredit`, `sharedChannelPresentUnrelated`,
`sharedReadUncreditedCallInvocation`, `sharedReadUncreditedEventInvocation`,
`sharedReadUncreditedPairedInvocation`, `sharedReadUncreditedCallUnrelated`,
`sharedReadPendingAgainstCredited`, `sharedReadHiddenSubmit`,
`sharedReadJoinedPresentEmpty`, `sharedReadJoinedPresentUnrelated`, and all new theorem names,
including the 53 private helper theorems audited under their environment-resolved internal names,
the universal summaries over `DomainIdentity`, exact-once and paired-settlement proofs,
and the four-conjunct `implementation_relation_falsifiable` with distinct read and channel
witnesses. Compiled examples assert the settled twin is rejected for every cut while projection
occurrences are preserved; prefix cut 3 and terminal cut 5 are accepted, wrong cuts 2 and 4 are
rejected; close-only, empty endpoint, empty wrong-credit, missing-cut and present-unrelated views
are rejected over the tested cut range; pre-send cut 0 and storage permutation are accepted;
closing prefix buffer and pending credit agree with the visible-through occurrence fold; and the
read coverage fields reject uncredited call/event/paired activity, unrelated reads, pending and
hidden read-side submits, and present-empty/present-unrelated pairings while preserving credited
cuts 1/2/8/9, paired call/event settlement deduplication and legacy storage-permutation/renaming
acceptance. The computed `issue-258` record adds computed `crossKindSettledCoreFalse`,
`crossKindSettledOrder`, `settleCloseProjectionPreserves`,
`crossKindSettledObservationAccepted`, `channelPrefixCutAccepted`,
`channelPrefixWrongCutRejected`, `channelCloseOnlyCutsRejected`,
`channelEmptyEndpointCutsRejected`, `channelEmptyWrongCreditCutsRejected`,
`channelPreSendEmptyAccepted`, `channelEmptyMissingCutSignal`, present-empty/through-close/
wrong-credit/no-cut/unrelated rejection booleans, `preSendEmptyActivityOK`,
`closingPrefixBufferMatches`, `permutedCommonOrderEq`, `permutedPrefixAccepted`,
`permutedTerminalAccepted`, `uncreditedCallAgreement`, `uncreditedEventAgreement`,
`uncreditedPairedAgreement`, `uncreditedUnrelatedAgreement`, `pendingReadAgreement`,
`hiddenReadAgreement`, `creditedReadAgreement`, `readSubmitCoverageComplete`,
`readCompletionCoverageComplete`, `pairedSettlementExactOnce`, `pairedSettlementForms`,
`falsifiableReadOnly`, `falsifiableChannelOnly` and `falsifiableDistinctWitnesses`, every one
computed from model definitions and asserted in shell with expected values; no literal
self-fulfilling field is introduced, and the existing absent/duplicate/malformed-record setup
failures and custom-axiom, synthetic-`sorryAx` and nonexistent-theorem controls remain.

Issue #264 extends the same compiled checker and axiom audit with the concrete `sync_core` channel
state machine without weakening existing declarations, checks or controls. The LL4 `vocab`,
`theorems` and `private_theorems` arrays cover the concrete model types, helpers, operations,
projection, named states and mutants (`CNodeState`, `NodeId`, `CListKind`, `CWaitDesc`, `CNode`,
`CWaiterList`, `CChanWakeKind`, `CChanGhost`, `CChanState`, `CChanInv`, `CChanReachable`,
`CChanReachNoDestroy`, `CChanOp`, `CChanStep`, `CChanObservationAgrees`,
`CChanDestroyQuiescent`, `CChanModelWellFormed`, `cMaxU64`, `cRingOccupied`, `cBufferPayloads`,
`cChainDescs`, `cFull`, `cChanCapacityOne`, `cChanInitial1`, `cChanNew`, `cChanTrySend`,
`cChanTryRecv`, `cChanClose`, `cChanDestroy`, `cChanNodeNew`, `cChanNodeDestroy`,
`cChanParkSend`, `cChanParkRecv`, `cChanAttach`, `cChanCancel`, `cChanFinishWake`,
`cChanApplyOp?`, `cChanRun?`, `cChanProject`, `cChanProject_inv`, `cChan_initial_project`,
`desc0`, `cChanGoodOps`, `cChanGoodTerminal`, `cChanGoodFullState`,
`cChanGoodParkedReceiverState`, `cChanGoodSendWakeState`, `cChanGoodCloseNoticeState`,
`cChanGoodNodeDoneState`, `cChanMutWrongWake`, `cChanMutLostClose`, `cChanMutOverwrite`,
`cChanMutPrematureCredit`, `cChanMutDoubleShellRelease`, `cChanMutStoreAfterPreparing`), the 23
public concrete theorems (`cChanNew_refuses_zero`, `cChanNew_ok`, `cChanInitial1_eq_new`,
`cChanInitial1_inv`, `cChanInitial1_capacityOne`, `cChanReachable_inv`, `cChanTrySend_ownership`,
`cChanTryRecv_ownership`, `cChanAttach_stores_only_preparing`, `cChanCancel_returns_or_marks`,
`cChanDetachFinish_releases_once`, `cChanPark_shell_reference`, `cChanNodeDestroy_preserves`,
`cChanClose_preserves_buffered`, `cChanDestroy_idempotent_drains_once`, `cChanProject_inv`,
`cChan_initial_project`, `cChan_step_refines`, `cChanDestroy_quiescent_refines`,
`cChan_reachNoDestroy_refines`, `cChanGoodTerminal_reachable`,
`cChanMutantBaseStates_reachable`, `cChanMutants_rejected`) and all appended private helper
theorems under their environment-resolved internal names. Compiled examples cover each contract
and all six mutants: creation/refusal and invariant/reachability (FC1), send retention and take
delivery/refusal (FC2), descriptor storage/drop, cancel return, detach/release, park shell
reference and node-destroy preservation (FC3), close buffered preservation and destroy
idempotence (FC4), projection invariant, initial projection equality, step refinement, quiescent
destroy stutter and no-destroy reachability refinement (FC5), and positive reachable states with
rejections of the wrong-wake, lost-close, overwrite, premature-credit, double-shell-release and
store-after-preparing mutants by the same `CChanInv`/`CChanModelWellFormed` predicate (FC6). The
computed `case=concrete-channel` behavior record reads the model definitions and asserts
`capacity=1`, `sendAccepted=true`, `sendRetained=1`, `recvValue=1`, `recvDelivered=true`,
`closeBuffered=1`, `closeSticky=true`, `destroyIdempotent=true`, `waiterStored=true`,
`waiterDropped=1`, `wrongWakeRejected=true`, `lostCloseRejected=true`, `overwriteRejected=true`,
`prematureCreditRejected=true`, `doubleShellRejected=true`, `storeAfterPreparingRejected=true` and
`refinesGood=true`, with exactly one record required. The concrete model is a pure-Lean model
under the documented single-mutex serialization assumption (operations are atomic
critical-section transitions; no interleaved ready-check/park slow path), with `CChanGhost` as the
ghost observation state projected by `cChanProject` rather than native `ChanCore` storage; its
refinement is the capacity-one accepted slice, `CChanStep .destroy` requires an empty wake chain
and is outside the accepted abstract transition vocabulary, `cChanDestroy` drains only
sender/receiver list nodes while unlinked nodes remain owned by
cancel/node-destroy/finalizer lifecycle, and node destroy matches `np_sync_node_destroy` without
sweeping unlinked nodes. The issue #265 test-only C trace driver and temporary Lean differential
harness (`tests/sync-core-channel-trace-contract.md`) now provide empirical C-to-concrete-model
conformance evidence on bounded scripted and deterministic generated traces under single-threaded,
serialized `pthread_mutex_t` and pinned Lean C ABI assumptions on Linux x86_64 (no other-platform/
ABI claim; scalar Lean Nat payloads and waiter descriptors, `-DNATIVE_SYNC_TEST` probe-only
build); that evidence is not a C-source proof,
not a refinement, not a weak-memory proof, not a linearizability or progress/fairness proof, not a
concurrent-schedule proof and not semaphore or mutex model coverage. It is not a proof of the C
implementation, adds no C-source proof, no semaphore or mutex model, no native refinement,
Lean/native ABI or compiler/FFI correspondence, no weak-memory or linearizability proof and no
obligation discharge; all eight obligations remain undischarged.

Issue #266 extends the same compiled checker and axiom audit with the concrete `sync_core`
semaphore, one-permit mutex and waiter-node state machine without weakening existing declarations,
checks, records or controls. The LL4 `vocab` array appends the public declaration names
(`CSemGhost`, `CSemState`, `cSemNode?`, `cSemNodeUpdate`, `cSemNew`, `cSemProject`, `cSemLive`,
`cSemLimbSum`, `CSemPermitRepr`, `cSemPermitLow`, `cSemPermitLimbsGo`, `cSemPermitLimbs`,
`cSemPermitRepr`, `cSemPermitToNat`, `CSemParkOutcome`, `CSemAcquireResult`, `CSemReleaseResult`,
`CSemParkResult`, `CSemAttachResult`, `CSemCancelResult`, `CSemInv`, `cSemInvPartA`,
`cSemInvPartB`, `cSemInvPartC`, `cSemInvPartD`, `CSemModelWellFormed`, `cSemTryAcquire`,
`cSemTryAcquireLocked`, `cSemDetachWaiterNode`, `cSemReleaseWakes`, `cSemRelease`, `cSemPark`,
`cSemAttach`, `cSemCancel`, `cSemNodeNew`, `cSemNodeDestroy`, `cSemDestroy`, `CSemOp`,
`cSemApplyOp`, `cSemRun`, `CSemStep`, `CSemReachable`, `cSemMutexSlice`, `cSemOutstanding`,
`cSemDesc`, `cSemGoodEmpty`, `cSemGoodAcquired`, `cSemGoodParked`, `cSemGoodServedPark`,
`cSemGoodReleasedWake`, `cSemGoodDestroyed`, `cSemGoodFullWidth`, `cSemGoodMutexIdle`,
`cSemGoodMutexHeld`, `cSemGoodMutexMatched`, `cSemGoodMutexUnmatchedRelease`,
`cSemGoodMutexUnmatchedTwoAcquires`, `cSemMutTruncatePermits`, `cSemMutAccounting`,
`cSemMutDestroyedPermits`, `cSemMutDestroyedWaiters`, `cSemMutDropWaiters`,
`cSemMutReleaseKeepsWaiters`, `cSemMutDoubleShellRelease`, `cSemMutWaiterOnDone`,
`cSemMutBothDescriptors`); the `theorems` array appends the 24 public theorem names
(`cSemInitial_inv`, `cSemReachable_inv`, `cSemReachable_wellFormed`,
`cSemTryAcquire_accounting`, `cSemTryAcquireLocked_accounting`, `cSemRelease_accounting`,
`cSemPark_accounting`, `cSemAttach_accounting`, `cSemCancel_accounting`,
`cSemNodeDestroy_preserves`, `cSemDestroy_idempotent_drains_once`,
`cSemPermitRepr_roundtrip`, `cSemFullWidth_carry_borrow_witness`, `cSem_initial_project`,
`cSemProject_inv`, `cSem_step_refines`, `cSem_reachable_refines`,
`cSemMutex_net_count_bound`, `cSemMutex_matched_witness`,
`cSemMutex_unmatched_release_witness`, `cSemMutex_unmatched_release_two_acquires_witness`,
`cSemGoodStates_reachable_and_inv`, `cSemGoodState_shapes`, `cSemMutants_rejected`); and the
`private_theorems` array appends every private helper theorem from the final appended concrete
semaphore/mutex/waiter section of `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` under its
environment-resolved internal name
(`_private.LeanInCoreProofs.Model.SyncCoreConcrete.0.LeanInCoreProofs.Model.SyncCoreConcrete.<name>`):
`cSemNode?_mem`, `cSemNode?_id`, `cSemNode?_unique`, `cSemFind?_map_update_ne`,
`cSemNodeUpdate_get_same`, `cSemNodeUpdate_get_ne`, `cSemNodeUpdate_ids`,
`cSemNodeUpdate_mem`, `cSemNodeUpdate_mem_iff`, `cWaitPush_head_eq`, `cWaitPush_tail_eq`,
`cWaitPush_len_eq`, `cWaitPush_nodup`, `cSemNew_inv`, `cSemInv_update_blocked`,
`cSemInv_after_acquire`, `cSemTryAcquire_inv`, `cSemTryAcquireLocked_inv`,
`cSemNotLinked_of_not_parked`, `cSemNotWaiters_of_preparing`, `cSemParked_props`,
`cSemNodeNew_inv`, `cSemNodeUpdate_drops_inv`, `cSemAttach_inv`, `cSemPark_inv`,
`cSemRelease_inv`, `cSemLimbSum_limbsGo`, `cSemPermitRepr_roundtrip_aux`, `cSemCancel_inv`,
`cSemNotWaiters_of_not_parked`, `cSemNodeDestroy_unchanging_waiters_inv`,
`cSemNodeDestroy_inv`, `cSemMapUpdate_same_const`, `cSemNode?_const_update`,
`cNode_update_state_own_eq`, `cSemNodeDestroy_idempotent_node`, `cSemNodeDestroy_idem`,
`cSemDestroy_inv`, `cSemWakes_map_waiter`, `cSemPark_parked_eq`, `cSemPark_served_eq`,
`cSemDestroy_always_destroyed`, `cSemStep_eq_apply`,
`cSemApplyOp_destroyed_of_ne_destroy`, `cSemStep_live_prev`, `cSemGoodEmpty_reachable`,
`cSemGoodAcquired_reachable`, `cSemGoodParked_reachable`,
`cSemGoodServedPark_reachable`, `cSemGoodReleasedWake_reachable`,
`cSemGoodDestroyed_reachable`, `cSemGoodFullWidth_reachable`,
`cSemGoodMutexIdle_reachable`, `cSemGoodMutexHeld_reachable`,
`cSemGoodMutexMatched_reachable`, `cSemGoodMutexUnmatchedRelease_reachable`,
`cSemGoodMutexUnmatchedTwoAcquires_reachable`. A non-weakening completeness check in LL4
extracts `^private theorem ([A-Za-z0-9_?']+)` names from that appended source region and fails
unless every extracted name is present in `private_theorems`; the existing lookup loop rejects
any listed name absent from the built environment and the existing `collectAxioms` loop audits
each listed private theorem. Compiled examples cover F1–F24, the concrete acquire/locked/blocked/
destroyed-no-op checks, release/park/attach/cancel/node-destroy/destroy witnesses, full-width
permits and permit representation (including `cSemPermitRepr (2^128) = { fast := 0, limbs := [0,
0, 1] }`, `cSemPermitRepr (2^64 + 1) = { fast := 1, limbs := [1] }`, and six limbs for
`2^256 - 1`), initial projection, live-state projection invariance, step and reachable
refinement (including the served park branch), one-permit mutex net-count bound, matched and
unmatched-release witnesses, positive reachable states/shapes, and all nine mutant rejections
plus the four positive invariant examples. The computed `case=concrete-semaphore` behavior
record reads the model definitions and asserts `emptyPermits=0`, `acquiredPermits=0`,
`acquiredCount=1`, `parkedWaiters=1`, `parkedShellRefs=2`, `parkedLinked=true`, `servedPermits=0`,
`servedPreparing=true`, `releasePermits=1`, `releaseWakes=1`, `releaseTaken=true`,
`destroyDestroyed=true`, `destroyWaiters=0`, `destroyDrops=1`, `destroyIdempotent=true`,
`fullWidthPermits=18446744073709551616`, `fullWidthFast=0`, `fullWidthLimbCount=1`,
`fullWidthLimb0=1`, `fullWidthBorrow=true`, `mutexUnmatchedPermits=2`,
`mutexUnmatchedOutstanding=1`, `mutexMatchedOutstanding=0`, `mutantsRejected=9`,
`projectionInitial=true`, `projectionGood=true`, `destroyedAttachStored=false`,
`destroyedAttachDrops=2`, `destroyedParkRefused=true` and `goodInvariants=true`, with exactly one
record required. The concrete semaphore/mutex/waiter model is a pure-Lean concrete model under
the explicit single-mutex serialization premise, with no projection to abstract `MutexState` and
no owner-check or matched-right exclusion claimed for the native mutex; it is not a C-source
proof, not a refinement from C semantics or Lean wrappers, not a weak-memory/atomic-ordering
proof, not a compiler/FFI/ABI correspondence claim, not a linearizability, progress or fairness
proof, not a concurrent/interleaved-schedule proof and not a universal conformance claim, and no
obligation is discharged.

**Issue #266 concrete semaphore, mutex and waiter model.** The pure Lean concrete model now
also covers the `sync_core` semaphore, one-permit mutex and waiter-node family (`CSemState`,
`CSemInv`, `CSemStep`, `CSemReachable`, `cSemProject`): a full-width permit count, `.waiters`
list and node lifecycle with invariant, live-state projection to `SemState`, one-permit
net-count bound and unmatched-release witnesses, reachable witnesses and mutation controls
under the explicit single-mutex serialization premise. The issue #266 test-only C trace driver
and temporary Lean differential harness (`tests/sync-core-semaphore-waiter-trace-contract.md`,
SWT1–SWT6) add empirical C-to-concrete-model conformance evidence only on bounded scripted and
deterministic generated traces under single-threaded, serialized `pthread_mutex_t` and pinned
Lean C ABI assumptions on Linux x86_64 (scalar Lean Nat waiter descriptors, `-DNATIVE_SYNC_TEST`
probe-only build). It is not a C-source proof, not a refinement, not a weak-memory proof, not a
global ABI or compiler/FFI correspondence claim, and not a linearizability, progress or
fairness proof; both the model and trace evidence discharge no obligation, and all eight
obligations remain undischarged.

The issue #265 channel trace evidence is channel-scoped and is not semaphore or mutex model
coverage; the issue #266 concrete semaphore/mutex/waiter model and SWT trace evidence are
separate.

**Why.** The contract's Lean model must build under the repository gate with no `sorry`, no new
axioms outside Lean built-ins, no FFI/IO side effects and corrected public semantics; the axiom audit
with a negative control establishes the boundary.

## LL5 — Assumption/obligation register completeness and non-goals

**Actor.** A LeanIn maintainer/auditor comparing the contract's trusted-base/obligation register and
non-goals with the Lean model register and issue requirements.

**Boundary.** `docs/design/13-runtime-contract.md` §9–§10 and
`leanin-core/LeanInCore/Model/RuntimeContract.lean`'s `AssumptionClass`/`assumptionClass`/`AssumptionId`/
`assumptionRegister`/`ObligationId`/`obligationRegister`/`ObligationSpec`/`obligationSpec`/
`TraceRefinementCriterion`/`obligationDischarged` declarations and model docstring non-claims.

**Given.** The contract §9 table/obligation list, §10 non-goals and Lean register declarations are
present; the fixture parses both files.

**When.** The fixture runs `LL5`: it extracts the §9 table rows and numbered obligation list, parses
the Lean constructors and register lists, checks cross-file id equality, register sizes/theorems,
undischarged facts and §10 non-goals, and runs same-run negative controls on copies.

**Then.** The 12 trusted-base ids (`c11AtomicOrdering`, `c11AtomicLifetime`, `leanRuntimeAbi`,
`leanRuntimeGc`, `compilerFfiLayout`, `markMtPublicationDuty`, `externalClassRegistrationDuty`,
`finalizerResidualDuty`, `atomicReclamationDuty`, `pthreadBackend`, `eventLoopTransportProfile`,
`progressFairnessPremise`) are present exactly once in the §9 table with a class column and are the
exact `AssumptionId` constructors and `assumptionRegister` list (12 total, with
`assumptionRegister_nodup`/`assumptionRegister_complete`). The §9 row classes bind exactly to the
model's `AssumptionClass` constructors and `assumptionClass` mapping and split 5
`platformGuarantee` / 4 `implementationDuty` / 3 `optionalAdapter` (`assumptionClass_counts`); the
contract and model class maps agree entry-for-entry. The 8 obligations (`objectOwnership`,
`atomicPublication`, `waiterProtocol`, `boundedPrimitives`, `closeDrainVocabulary`,
`callbackBoundary`, `ioCapabilitySeam`, `leanPolicyBoundary`) are present as a numbered list in §9
and are the exact `ObligationId` constructors and `obligationRegister` list (8 total, with
`obligationRegister_nodup`/`obligationRegister_complete`). The model carries the `ObligationSpec`
record fields, `ObservableEvent`/`ResponsibleLayer`/`TraceRefinementCriterion` vocabulary and the
`obligationSpecs_complete`/`obligationSpecs_nonempty`/`obligationSpecs_share_criterion`/
`traceRefinementCriterion_holds`/`badTraceRefinementCriterion_rejected` facts; `register_sizes`
states `assumptionRegister.length = 12` and `obligationRegister.length = 8`;
`obligationDischarged` returns `false`; `no_obligation_discharged` states
`obligationDischarged o = false`; §9 says obligations remain open/not discharged, records missing
dependencies and liveness-only progress, and makes no weak-memory or refinement proof claim; the
model docstring non-claims state the model is not a proof of the existing C implementation, not a
refinement claim and not a weak-memory proof, with all obligations marked undischarged. §10 covers
all listed non-goals (no Sealean/zigolean implementation; no
scheduler/cancellation policy moved out of Lean; no libuv replacement and no libuv types in the
seam; libuv one adapter with epoll/io_uring/kqueue future; no runtime implementation edits; no new
Lean axioms beyond Lean built-ins, no `sorry`, no `@[extern]`, no FFI/IO; no obligation discharge or
enumeration as semantic evidence with progress premises liveness-only; no public API/README/CLI/
performance claim). §9 references issues `#125`, `#188`, `#214`, `#215`, `#216`, the post-R228
repair issue `#235`, and the owned cross-doc pages; the register and model also carry the open
`historyRelation`/`ImplementationRefines` relation shared across all eight obligations while every
native refinement/ABI/weak-memory obligation remains undischarged. A temporary copy with one assumption row removed is rejected by the same detector,
a copy with a mismatched contract row class is rejected against the model mapping, a copy with a
mismatched model `assumptionClass` entry is rejected against the contract, and a copy with
`obligationDischarged` changed to `true` is rejected; the real files are accepted.

Issue #241 keeps the register sizes, classes, ids and undischarged facts unchanged and adds the
post-review scope/residual wording to §9/§10: no specific backing-credit identity or
storage-generation binding (interchangeable-reference backing with object-lifetime join only);
common `HistoryAccepted` explicitly non-cancellable with `ReadHistoryAccepted` as the cancellable-read
profile and full common-history keyed cancellation open; H9b full ordered `DomainReplay` open (H9a
minimal projection strengthening only); no native refinement, Lean/native ABI mapping, compiler/FFI
correspondence, weak-memory proof, linearizability proof or progress/fairness bound; all eight
obligations remain undischarged. §9 references issue #241 alongside `#125`, `#188`, `#214`, `#215`
and `#216`, keeps the missing-dependency/liveness-only/never-safety/A1–A7/D43-last wording, and the
existing removed-row, class-mismatch, model-class-mismatch and discharged-marker controls remain.

The issue #250 repair keeps the register sizes, classes, ids and undischarged facts unchanged and extends the
§9/§10 scope text, while the fixed-term checks and controls remain as stated: same-generation
cancellation retirement, old-generation-disposed repark and closing fresh-consumer drain; accepted
listener child claim and explicit claim disposal; raw read-terminal coverage/source, refusal
validation, credit/holder snapshot projection and canonical endpoint; completion read-credit
release, call/completion ordered replay, commit-point binding and post-close cutoff, closed-take
empty-queue refusal; the invocation-order FIFO profile restriction; and the residual-credit root
guard with no specific credit identity, storage-generation binding, numerical refcount
correspondence or native refinement claim. H9a projection strengthening is not full ordered
domain replay, H9b remains open, common `HistoryAccepted` remains non-cancellable and all eight
obligations remain undischarged.

The issue #253 repair keeps the register sizes (12 assumptions, 8 obligations), the 5/4/3 class
split, the ids and all eight undischarged obligations unchanged and extends the §9/§10 scope text
with the declared profile restrictions and residual list: the immediate-release profile
(`noOutstandingRequestCredit`, `completeReadCredit`, `history_credited_settlement_has_release`,
every credited settlement has a release), the canonical `(time, rank, callId)` order and
`HistoryOrderedPrefixes`, `ConcreteCall.visibilityTime` with `concreteCallTimingOK` and
`concretePendingRecordOK` pending-record rejection (including
`history_commit_before_invocation_rejected`, `history_commit_after_return_rejected`,
`history_early_commit_late_return_accepted`, `history_early_commit_pending_prefix_accepted`,
`history_pending_uncommitted_close_rejected`, `history_pending_uncommitted_submit_rejected`),
queue-empty `.wouldBlock` take refusal (`history_refused_take_behind_head_rejected`),
`listenerBind_agrees` claimed/reserved exclusion and the no-reservation-abandonment limit
(`capability_bind_admitted_excludes_claimed`, `capability_claimed_child_bind_mutant_rejected`),
the read profile's visibility-only `readCallCreditOK`, pending invocation-only submit acceptance
with no authority (`read_pending_submit_invocation_accepted`, `read_pending_submit_no_authority`),
raw external terminal mandatory and call-only evidence outside the profile
(`read_call_only_terminal_rejected`), same-length credit-ID substitution rejection
(`read_substituted_credit_id_rejected`), the binding invariant and prefix witness
(`history_credit_binding_invariant`, `history_completion_fixture_prefix_states`,
`history_accepted_transfer_folds_match_replay`), the `SharedObservation`/`SharedIdentityMatches`/
`DomainIdentity` applicable-domain gate (`implementation_refines_applicable_domains`) without
claiming full H9b ordered `DomainReplay`, and `issue #253`/`#253` alongside the earlier issues.
Every existing removed-row, class-mismatch, model-class-mismatch, discharged-marker,
missing-residual-term and missing-issue control remains, and new controls reject copies missing a
new profile-restriction term or the `#253` reference while accepting the real files.

The issue #258 repair keeps the register sizes (12 assumptions, 8 obligations), the 5/4/3 class
split, the ids and all eight undischarged obligations unchanged and extends the §9/§10 scope text
with the acceptance-boundary distinctions: payload occurrence uniqueness and the
`historyRepeatedPayloadAfterDrain`/`historyFreshPayloadAfterDrain` fixtures; keyed settlement
visibility through `ConcreteCall.keyAuthority` and `concreteSettlementAuthorityOK` with
`foldKeyActions` prefix correspondence; the joined read/channel gate through
`commonRequiresRead`/`commonRequiresChannel`, `ReadCommonAgreement`,
`ChannelTracePrefix`/`ChannelObservationAccepted`/`ChannelCommonAgreement` and
`SharedIdentityMatches` as the metadata-summary check only; the literal pending-prefix cut wording
for `historyEarlyCommitPendingPrefix`; distinct read and channel witnesses and failed-singleton
conjuncts of `implementation_relation_falsifiable`; and `issue #258`/`#258` alongside the earlier
issues. The issue #260 repair extends the same §9/§10 scope checks with the recorded-cut and
two-sided read-coverage terms (`channelCut`, `channelCutBoundaryOK`, the recorded visibility-time
cut, visible through that recorded cut, visible-through initial segment, no call straddles the
cut, buffered payload and pending credit, exact ordered occurrence sequence, settled twin,
completion settlement identity, credited visible submits, two-sided total read coverage, pure
reachability, non-closed guard, mismatched completion-event call ID, reversed tie, the settled
twin/pre-send/read-coverage fixture and theorem names, `CompletionSettlementKey`,
`read_common_coverage_exact_once`, `common_completion_paired_one_settlement`, and
`read_joined_uncredited_call_agreement_false`) plus `issue #260`/`#260`. Every existing
removed-row, class-mismatch, model-class-mismatch, discharged-marker,
missing-residual-term and missing-issue control remains, and new controls reject copies missing
the payload term, the agreement term, `channelCut`, credited visible submits, or the `#258`/`#260`
references while accepting the real files. The
issue #258 projection refinements (cross-kind ordered agreement, state-faithful close capture with
parked/cancelled/substituted controls, the close-only required-view control rejecting a close-only
common history with no channel view through `channel_close_capture_requires_channel` and
`channel_close_only_missing_channel_not_refines`, send-target presence encoding and the
zero-target collision control, and explicit-presence encoding) remain inside the same
non-cancellable common-history and undischarged-refinement scope; no register row, class split,
obligation disposition or non-goal changes. The corrected consumer attribution attaches a send
consumer only from an actual take transition, with projected send arguments limited to producer,
notice and target identity and fresh-consumer registration never attaching to sends; read/common
agreement matches on call ID, `RequestId`, credit, holder, actor and visible/commit/return times
with full `RequestKey` event binding checked separately by the read-side `readFullKeyBindingOK`.

**Why.** The issue requires an explicit categorized trusted-base inventory naming platform
guarantees, implementation duties and optional adapter choices, missing dependencies, liveness-only
progress premises, undischarged refinement obligations with propositions/events/layers and a shared
trace-refinement criterion, and recorded non-goals, with the contract and model register agreeing
item-for-item.

## LL6 — Formal-impact cross-document relations

**Actor.** A LeanIn maintainer/tooling check reading the tracked contract, proof-strategy and
formal-impact map pages through the fixture's section and paragraph parsers.

**Boundary.** `docs/design/13-runtime-contract.md` §9–§10, `docs/proof-strategy.md` §2,
`tests/formal-impact-contract.md` and `leanin-core/LeanInCore/Model/RuntimeContract.lean` on disk, plus isolated
`mktemp -d` trees holding copies of those files. No network service, model call or live clock is
reached.

**Given.** The three documentation files and the model file exist; the fixture extracts each
required section by exact `##` heading, extracts the formal-impact paragraph or bullet inside its
own section body, normalizes its whitespace, parses actual Markdown link destinations from the
extracted block, and resolves each actual destination relative to the owning page's directory
within the checked tree.

**When.** The fixture runs `LL6`: it checks the §9 Formal-impact paragraph, the §10 Formal-impact
bullet and the proof-strategy §2 Formal-impact paragraph against the required terms, links and
test-only limits; and runs same-run negative controls on temporary tree copies that remove or
change a §9 term, remove or change a §10 term, break the coverage-map link, keep the expected
coverage-map target string as plain text while changing the §9 Markdown link destination to a
missing target, remove the linked map file, replace the `do not prove the implementation`
negation with a positive proof claim, replace `do not discharge any obligation` with the
affirmative `discharge any obligation`, replace `do not change runtime behavior` with the
affirmative `change runtime behavior`, replace proof-strategy's `it adds no runtime behavior`
with `it adds runtime behavior`, and change the proof-strategy D38 reference.

**Then.** Contract §9 contains the unique heading
`## 9. Trusted-base assumptions and refinement obligations` and its Formal-impact paragraph names
the resolved coverage map link `../../tests/formal-impact-contract.md`, the six surfaces (raw
registry/withdraw, wake/waiter, owner-stop/close/drain, object ownership/refcounting, handoff,
loop/FFI), `ObligationId`, behavior contracts, the three exact dispositions
(`semantics preserved + matching controls`, `model updated`, `new seam operation`),
`dispose --changed`, an unregistered native operation or primitive, a valid disposition,
affirmative and negative controls, and the exact negative test-only claims `do not prove the
implementation`, `do not discharge any obligation` and `do not change runtime behavior`. Contract §10 contains the unique heading
`## 10. Non-goals and boundary` and its Formal-impact bullet names the resolved coverage map link,
structural checks, add no native refinement, mark no obligation discharged, add no runtime
behavior or public route, do not replace the model build or axiom audit, all eight obligations
remain undischarged, caller-driven behavior and no hook or CI configuration. Proof-strategy §2
(before §3) contains its Formal-impact paragraph naming D38, the resolved map link
`../tests/formal-impact-contract.md` and model link `../leanin-core/LeanInCore/Model/RuntimeContract.lean`, the
six surfaces, eight undischarged obligations, model declarations, behavior contracts, all three
dispositions, `dispose --changed`, rejection of an unregistered native operation/primitive or a
missing disposition, unchanged TCB rows, that it is not a proof or refinement, `adds no runtime
behavior` and a structural check. Every expected target appears as an actual Markdown link destination in
its owning block and resolves within the checked tree; a paragraph that holds the target string
only as plain text while its Markdown link points elsewhere is rejected. Each negative control is
rejected at its own assertion (exit `1`) by the same parser while the real tree and copies are
accepted; same-detector controls turn each proof, discharge and runtime claim affirmative and
wait for the matching missing-term assertion, and the fixture prints `ll6|...|done=1` records for
the positive and negative controls.

**Why.** The coverage map and disposition checker are only a structural input to the contract and
proof strategy; the documentation must keep the same surfaces, obligations, dispositions, command
and non-claim limits in their owning sections without turning the map into a proof, refinement or
obligation discharge.

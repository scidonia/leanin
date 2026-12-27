#!/usr/bin/env bash
#
# Lower-layer runtime contract checks. See tests/lower-layer-contract.md.
#
# The selected scenario reads the contract/model/documentation bytes or builds and
# compiles a temporary Lean checker against LeanInCore.Model.RuntimeContract and
# LeanInCoreProofs.Model.SyncCoreConcrete.  Every
# temporary copy, synthetic control, extracted section and log lives under `mktemp -d`;
# no tracked file is written outside this fixture and its Markdown page.  Exit 0:
# every relation of the selected scenario holds; exit 1: the selected scenario's own
# Then relation failed; exit 2: a setup failure before the Then (missing/repeated/
# malformed record, failed detector control, build/compile failure, or watchdog);
# exit 3: the base absence observation on an isolated base archive whose candidate
# paths are absent.
#
# Usage, from the repository root:
#   nix develop -c bash tests/lower-layer-contract.sh LL1
#   nix develop -c bash tests/lower-layer-contract.sh LL2
#   nix develop -c bash tests/lower-layer-contract.sh LL3
#   nix develop -c bash tests/lower-layer-contract.sh LL4
#   nix develop -c bash tests/lower-layer-contract.sh LL5
#   nix develop -c bash tests/lower-layer-contract.sh LL6
#   nix develop -c bash tests/lower-layer-contract.sh base
#   nix develop -c bash tests/lower-layer-contract.sh base --base-root /absolute/base/archive

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  {
    printf 'lower-layer-contract: SETUP ERROR: cannot locate the repository root\n' >&2
    exit 2
  }
cd "$repo_root" || {
  printf 'lower-layer-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly base_commit="d881a86cdc12686f1e4464161604eec9bcb9d1fa"
readonly watchdog="${LEANIN_LOWER_LAYER_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_LOWER_LAYER_BUILD_WATCHDOG:-1800}"

readonly contract_rel="docs/design/13-runtime-contract.md"
readonly model_rel="leanin-core/LeanInCore/Model/RuntimeContract.lean"
readonly proof_model_rel="leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean"
readonly base_model_rel="LeanIn/Model/RuntimeContract.lean"
readonly interface_rel="docs/interface.md"
readonly primitive_rel="docs/primitive-theory.md"
readonly proof_rel="docs/proof-strategy.md"
readonly decisions_rel="docs/decisions.md"
readonly glossary_rel="docs/design/00-glossary.md"

scenario="${1:-}"
shift || true
base_root=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --base-root)
    shift
    [ "$#" -gt 0 ] || {
      printf 'lower-layer-contract: SETUP ERROR: --base-root requires an archive path\n' >&2
      exit 2
    }
    base_root="$1"
    ;;
  *)
    printf 'lower-layer-contract: SETUP ERROR: unexpected argument: %s\n' "$1" >&2
    exit 2
    ;;
  esac
  shift
done

setup_error() {
  printf 'lower-layer-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'lower-layer-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
LL1 | LL2 | LL3 | LL4 | LL5 | LL6 | base) ;;
*) setup_error "usage: nix develop -c bash tests/lower-layer-contract.sh LL1|LL2|LL3|LL4|LL5|LL6|base [--base-root <absolute path>]" ;;
esac

require_file() {
  local path="$1" label="${2:-$1}"
  [ -f "$path" ] || setup_error "required file is absent: $label ($path)"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
case "$tmp" in
"$repo_root" | "$repo_root"/*) setup_error "temporary directory lies inside the repository: $tmp" ;;
esac
trap 'rm -rf "$tmp"' EXIT

# field <record> <key> — the single nonempty `key=value` member of a `|`-separated record.
field() {
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] || assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

count_fixed() {
  local file="$1" literal="$2"
  grep -F -- "$literal" "$file" 2>/dev/null | wc -l | tr -d ' '
}

section_body() {
  # section_body <file> <exact heading> <out>
  local file="$1" heading="$2" out="$3"
  awk -v h="$heading" '
    $0 == h { captured = 1; next }
    captured && /^## / { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$file" >"$out"
}

extract_paragraph() {
  # extract_paragraph <file> <leading literal> <out>
  local file="$1" lead="$2" out="$3"
  awk -v s="$lead" '
    index($0, s) == 1 { captured = 1; print; next }
    captured && /^$/ { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$file" >"$out"
}

extract_block_until_heading() {
  # extract_block_until_heading <file> <leading literal> <out>
  local file="$1" lead="$2" out="$3"
  awk -v s="$lead" '
    index($0, s) == 1 { captured = 1; print; next }
    captured && /^## / { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$file" >"$out"
}

strip_lean_comments() {
  # strip_lean_comments <in> <out>
  perl -0777 -e '
    local $/;
    my $s = <STDIN>;
    my $out = "";
    my $i = 0;
    my $n = length($s);
    my $depth = 0;
    while ($i < $n) {
      my $c = substr($s, $i, 1);
      my $c2 = substr($s, $i, 2);
      if ($depth > 0) {
        if ($c2 eq "/-") { $depth++; $i += 2; next; }
        if ($c2 eq "-/") { $depth--; $i += 2; next; }
        $i++; next;
      }
      if ($c2 eq "--") {
        while ($i < $n && substr($s, $i, 1) ne "\n") { $i++; }
        next;
      }
      if ($c2 eq "/-") { $depth++; $out .= " "; $i += 2; next; }
      if ($c eq "\"") {
        $out .= "\"";
        $i++;
        while ($i < $n) {
          my $ch = substr($s, $i, 1);
          $out .= $ch;
          $i++;
          if ($ch eq "\\") {
            if ($i < $n) { $out .= substr($s, $i, 1); $i++; }
            next;
          }
          last if $ch eq "\"";
        }
        next;
      }
      $out .= $c;
      $i++;
    }
    print $out;
  ' <"$1" >"$2"
}

# =====================================================================================================
# LL1 — contract sections and section-scoped term/fragment relations
# =====================================================================================================

readonly frag_s2="A refused borrowed publication neither retains nor drops the borrowed reference; an owned-argument refusal hands the same reference back without dropping it, and a pre-mark before admission may leave the MT bit set with the reference count unchanged."
readonly frag_s4a="Only the generic WakeTarget.deliver route falls back to its shared fallback on a refused owner push; strict owner routes (WakeRegistration.target, Mpsc.attachOwner and SpscConsumer.deliverWake) carry no shared fallback, never invoke a shared fallback for pinned work, and record a refusal instead."
readonly frag_s4b="A Task.Sync waiter with a recorded owner route whose owner push refuses enqueues no retry and does not fall back to a shared route; an ownerless waiter uses the delivering step's or captured shared route."
readonly frag_s5="A mutex/semaphore stores an available permit count only: no held count and no owner check are kept. A release increments the available permit count unconditionally while the primitive is live; a release without a matching acquire is undetected and is not refused. Mutual exclusion (at most one holder) is caller discipline, not enforced by the primitive."
readonly frag_s6a="The open → closing → closed close phase is the contract lifecycle convention; a primitive whose public surface exposes only closed admission is represented as closing while accepted buffered items remain drainable and closed only once drained, without adding a public phase accessor."
readonly frag_s6b="Drain/settlement results are settled, notSealed and blocked; accepted work still pending under closing maps to blocked, not a separate public pending result."
readonly frag_s7="The SPSC fast path must not take a mutex, allocate a Lean object, create a per-item ticket, Join, waiter or result cell, drop a reference, or invoke Lean-level code/callbacks (lean_apply_*); the required one-time lean_mark_mt/lean_inc on an accepted borrowed payload is ownership work, not an allocation."
readonly frag_s2_241="Backing uses interchangeable-reference semantics: a slot payload or unretired detached batch is continuously backed while at least one live non-caller-owned credit for the same payload exists"
readonly frag_s2_teardown='the legal replay transition `ComposedStep.teardownFinish` requires explicit `TeardownQuiescent` together with writer relinquishment (`claimant = none`) and extraction release'
readonly frag_s4_241="The per-entry disposition invariant \`ChannelState.noticeEntriesDisposed\` requires every non-detached notice"
readonly frag_s8_241a="The cancellable-read profile is \`ReadHistoryAccepted\` over \`ReadHistory\`"
readonly frag_s8_241b="distinct from the common non-cancellable \`HistoryAccepted\` relation."

ll1_match() {
  # ll1_match <doc> <workdir> <log> — 0 all relations hold; 1 some relation failed.
  local doc="$1" work="$2" log="$3"
  mkdir -p "$work" || return 2
  : >"$log"
  local failed=0
  local -a headings=(
    "## 1. Scope, orientation, and the Lean/native boundary"
    "## 2. Lean object ownership and reference counting"
    "## 3. Atomic publication and slot reuse"
    "## 4. Waiter registration, park/unpark and targeted wake"
    "## 5. Bounded primitives: queue/ring, lock/mutex, channel, semaphore"
    "## 6. Close, drain, backpressure, refusal and result vocabulary"
    "## 7. Callback and threading boundaries; no-allocation fast-path expectations"
    "## 8. Backend-neutral event-loop/I/O capability seam"
    "## 9. Trusted-base assumptions and refinement obligations"
    "## 10. Non-goals and boundary"
  )
  local heading idx=0 prev=0 n line
  for heading in "${headings[@]}"; do
    idx=$((idx + 1))
    n="$(grep -Fx -c -- "$heading" "$doc" || true)"
    if [ "$n" -ne 1 ]; then
      printf 'section %s heading count=%s expected 1: %s\n' "$idx" "$n" "$heading" >>"$log"
      failed=1
    fi
    line="$(grep -nFx -- "$heading" "$doc" | head -n 1 | cut -d: -f1)"
    [ -n "$line" ] || line=0
    if [ "$line" -le "$prev" ] || [ "$line" -eq 0 ]; then
      printf 'section %s heading out of order at line=%s (previous %s)\n' "$idx" "$line" "$prev" >>"$log"
      failed=1
    else
      prev="$line"
    fi
    if ! section_body "$doc" "$heading" "$work/sec$idx"; then
      : >"$work/sec$idx"
      printf 'section %s body is absent\n' "$idx" >>"$log"
      failed=1
    fi
    tr '\n\t' '  ' <"$work/sec$idx" | tr -s ' ' >"$work/sec$idx.norm"
  done

  need() {
    local sec="$1" lit="$2" norm
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if ! grep -Fiq -- "$norm" "$work/$sec.norm"; then
      printf '§%s missing term: %s\n' "${sec#sec}" "$lit" >>"$log"
      failed=1
    fi
  }
  need_exact() {
    local sec="$1" lit="$2" norm
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if ! grep -Fq -- "$norm" "$work/$sec.norm"; then
      printf '§%s missing exact fragment: %s\n' "${sec#sec}" "$lit" >>"$log"
      failed=1
    fi
  }
  forbid() {
    local sec="$1" lit="$2" norm
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if grep -Fiq -- "$norm" "$work/$sec.norm"; then
      printf '§%s contains forbidden wording: %s\n' "${sec#sec}" "$lit" >>"$log"
      failed=1
    fi
  }

  # §1: Lean-native boundary and the policy that stays in Lean.
  local lit
  for lit in "scheduler policy" "cancellation claims" "typed outcomes" "route selection" "lifecycle" "stay in Lean" "trusted-base assumptions" "refinement obligations"; do
    need sec1 "$lit"
  done

  # §2: ownership/refcounting, corrected refusal wording and the repaired lifetime/credit rules.
  for lit in "borrowed" "owned" "lean_mark_mt" "lean_inc" "lean_dec" "destroy" "idempotent" "finalizer" "exactly-once" "Zero-reference lifetime" "pin" "Per-argument credit ledger" "ComposedOwnership" "residual release" "interchangeable-reference semantics" "object-lifetime join" "residual_credit_objects_agree" "payload_object_live_for_residual_credit" "composed_specific_credit_identity_not_bound" "specific backing-credit identity" "storage-generation binding" "is a total helper equal to" "ComposedStep.teardownFinish" "TeardownQuiescent" "writer relinquishment" "extraction release" "composed_teardown_finish_step_inv" "composed_raw_teardown_claim_not_legal_step"; do
    need sec2 "$lit"
  done
  need_exact sec2 "$frag_s2"
  need_exact sec2 "$frag_s2_241"
  need_exact sec2 "$frag_s2_teardown"
  forbid sec2 "dropped on refusal"

  # §3: slot lifecycle, ordering, reuse, tombstone and the repaired extraction/abort rules.
  for lit in "empty" "claimed" "ready" "closed" "release" "acquire" "mark before release" "Slot reuse preconditions" "close" "tombstone" "destroy" "extracting" "safe-free" "generation" "stale claimant" "aborted payload" "drain-complete" "admission irrevocable" "Weak-memory assumptions"; do
    need sec3 "$lit"
  done

  # §4: waiter phases, wake hint, no-lost-wake, arm bit, both route fragments and the commit/notice repairs.
  for lit in "preparing" "parked" "taken" "cancelled" "done" "Wake is a hint" "No-lost-wake invariants" "arm bit" "State-and-lock protocol" "uniquely identified notice" "strictRefused" "never rolls back a committed send" "registration generation" "Detached notices are conserved by identity" "single-waiter" "separate SPSC subscription" "explicit abstraction map" "named cleanup owner" "Capacity-one channel slice" "per-entry disposition" "noticeEntriesDisposed" "resolveNotice" "resolveNoticeCleanupOk" "cleanup-aware" "channel_resolve_notice_partial_stays_detached" "cancelRetireEntry" "cancelWaiter" "channel_cancel_waiter_preserves_notice_captures" "fresh authority" "registerFreshConsumer" "takeFreshPayload" "FreshAccess" "channelSliceMixedBulkOps" "channelSliceMixedCancelRetireOps" "channelSliceFreshReceiveOps" "channel_stopped_cleanup_fresh_receive_refused"; do
    need sec4 "$lit"
  done
  need_exact sec4 "$frag_s4a"
  need_exact sec4 "$frag_s4b"
  need_exact sec4 "$frag_s4_241"

  # §5: capacity/accounting, corrected mutex/semaphore discipline and the repaired identity/ring/mutex rules.
  for lit in "positive capacity" "accepted = drained + buffered" "mutex" "semaphore" "Ghost item identity" "offeredItems" "concurrent producer arrival order" "Commitment and notification" "wakeFailed" "matched-acquisition model" "linear release rights" "net-count bound" "Permit width"; do
    need sec5 "$lit"
  done
  need_exact sec5 "$frag_s5"
  forbid sec5 "release_without_permit_refused"
  forbid sec5 "refusedReleases"
  forbid sec5 "held ≤"
  forbid sec5 "held <="

  # §6: close ordering, idempotence, refusal classes, both corrected fragments and the repaired vocabulary.
  for lit in "open" "closing" "closed" "never reopen" "idempotent and never" "sticky" "recoverable" "Mailbox empty-take observation" "publicTakeOutcome" "Close-phase monotonicity" "reopenMutant" "Sticky refusal across resource generations" "Post-commit failure and close" "Identity-keyed cancellation and close" "cancel-requested" "cancel-won" "Eventual settlement is a premise" "no backend use occurs after release"; do
    need sec6 "$lit"
  done
  need_exact sec6 "$frag_s6a"
  need_exact sec6 "$frag_s6b"
  forbid sec6 "(a closed handoff still drained)"

  # §7: callback/threading boundary, no-allocation fast path and the repaired effect/parking rules.
  for lit in "permitted boundary" "native lock" "MUST NOT" "lean_apply_*" "Short-lock ownership operations and effect guards" "non-reentrant" "Effect-derived fast-path predicate" "callbackContextSafe" "Zero-allocation scope" "implementation gap" "operationSpec" "Parking a computation through the waiter protocol is distinct"; do
    need sec7 "$lit"
  done
  need_exact sec7 "$frag_s7"

  # §8: backend-neutral capability seam names, adapter statement and identity-keyed history rules.
  for lit in "No adapter type appears in the seam" "libuv is one adapter" "epoll" "io_uring" "kqueue" "Identity-keyed submission and terminal histories" "RequestKey" "pending" "terminal" "Buffer access ends at the terminal event" "Eventual settlement is a premise" "CapabilityLaw" "constant-clock" "always-refusing" "no backend use is allowed after release" "Cancellation/close ordering" "RefusalTarget" "RefusalCauseValid" "OutcomeAgrees" "externalFailure" "state/target/input/external-failure-justified" "reachable : IoSeamState → Prop" "reachable success existentials" "accepted input in a reachable state" "capability_success_existentials_reachable" "capability_unreachable_success_seam_rejected" "authoritative handle/token arguments" "tokenOf" "capability_ignored_read_handle_argument_rejected" "capability_ignored_cancel_token_argument_rejected" "fresh or explicitly reserved child handle" "reservedChildren" "ChildFreshOrReserved" "reserveChild" "childReserved" "io_accept_completed_requires_fresh_or_reserved" "io_accept_completed_listener_self_refused" "io_accept_reserved_child_witness" "requested duration in the due equation" "capability_timer_arm_due" "capability_zero_duration_timer_seam_rejected" "capability_refusal_state_justified" "capability_always_closed_cancel_seam_rejected" "one ordered replay" "ReadHistoryAccepted" "cancel-win" "completion-win" "prefix projection" "storage permutation" "ReadPrefixAgreement" "read_order_storage_perm" "read_cancel_win_history_accepted" "read_completion_win_history_accepted" "read_storage_permutation_accepted" "read_replay_prefix_agreement" "read_replay_endpoint_no_residual_debt" "nine original read-replay rejection controls"; do
    need sec8 "$lit"
  done
  need_exact sec8 "$frag_s8_241a"
  need_exact sec8 "$frag_s8_241b"
  forbid sec8 "success existentials are abstract"
  local cap
  for cap in readinessRegister readinessCancel cancel closeHandle timerArm timerCancel clockNow wakeCrossThread listenerBind listenerAccept streamConnect streamRead streamWrite streamClose; do
    need sec8 "$cap"
  done
  for lit in "listenerBind_agrees" "claimed and reserved child IDs" "capability_bind_admitted_excludes_claimed" "io_authorized_child_install_witness" "claimConsumingBindSeam" "capability_claimed_child_bind_mutant_rejected" "capability_child_claim_bind_controls" "no direct reservation disposal" "reservation left by a failed or cancelled accept" "readCallCreditOK" "invocation-only pending submit" "readPendingSubmitInvocationHistory" "read_pending_submit_invocation_accepted" "read_pending_submit_no_authority" "raw external terminal mandatory" "readCallOnlyTerminalHistory" "read_call_only_terminal_rejected" "same-length credit-ID substitution" "readSubstitutedCreditIdHistory" "read_substituted_credit_id_rejected" "conflicting terminal results"; do
    need sec8 "$lit"
  done

  # §9: categorized trusted-base ids, obligations, specifications, trace criterion and issue links.
  local id
  for id in c11AtomicOrdering c11AtomicLifetime leanRuntimeAbi leanRuntimeGc compilerFfiLayout markMtPublicationDuty externalClassRegistrationDuty finalizerResidualDuty atomicReclamationDuty pthreadBackend eventLoopTransportProfile progressFairnessPremise; do
    need sec9 "$id"
  done
  for id in objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary callbackBoundary ioCapabilitySeam leanPolicyBoundary; do
    need sec9 "$id"
  done
  for lit in "platformGuarantee" "implementationDuty" "optionalAdapter" "AssumptionClass" "assumptionClass" "assumptionClass_counts" "5 platform guarantees" "4 implementation duties" "3 optional adapter choices" "ObligationSpec" "obligationSpec" "ObservableEvent" "ResponsibleLayer" "TraceRefinementCriterion" "traceRefinementCriterion" "internal stuttering" "real-time order for nonoverlapping" "intermediate ownership" "obligationSpecs_complete" "obligationSpecs_nonempty" "obligationSpecs_share_criterion" "traceRefinementCriterion_holds" "badTraceRefinementCriterion_rejected" "no_obligation_discharged" "transparent status marker" "enumeration-only" "not semantic evidence" "missing dependency" "liveness claims only" "never a safety" "assumptionPremises" "schedulerAxiomRegister_nodup" "A1–A7" "not discharged" "#125" "#188" "#214" "#215" "#216" "issue #241" "per-recipient FIFO head" "HistoryState.queues" "refused sends" "completion authority" "TransferBackedAt" "TransferConsumptionUnique" "cutoff only on successful close" "freeAllowed" "actorMatches" "sorted event-time prefixes" "state-justified refusal" "non-cancellable" "ReadHistoryAccepted" "H9b" "DomainReplay" "interchangeable-reference backing" "object-lifetime join" "teardown replay" "specific backing-credit identity" "storage-generation binding" "all eight obligations remain undischarged" "concreteCallIdsOK" "visibleEntries" "H9a"; do
    need sec9 "$lit"
  done
  for lit in "AbstractReplay" "immediate-release profile" "noOutstandingRequestCredit" "completeReadCredit" "history_credited_settlement_has_release" "history_transfer_free_completion_no_outstanding_credit" "historyMissingReadRelease" "history_missing_read_release_rejected" "historyCreditedCompleteCall" "history_credited_complete_call_rejected" "reported release is authorized and unique" "every credited settlement has a release" "canonicalAbstractEvents" "sortEvents" "(time, rank, callId)" "HistoryOrderedPrefixes" "concreteOrderedEntries" "concreteEntriesForPrefix" "history_ordered_prefix_transfer_folds" "history_tie_reversed_call_id_rejected" "history_tie_legal_accepted" "history_tie_legal_endpoint_empty" "ConcreteCall.visibilityTime" "actual return time" "concreteCallTimingOK" "history_commit_before_invocation_rejected" "history_commit_after_return_rejected" "history_early_commit_late_return_accepted" "history_early_commit_pending_prefix_accepted" "concretePendingRecordOK" "pending uncommitted" "history_pending_uncommitted_close_rejected" "history_pending_uncommitted_submit_rejected" "s.queueOf rcv = []" "history_refused_take_behind_head_rejected" "claimConsumingBindSeam" "capability_claimed_child_bind_mutant_rejected" "capability_child_claim_bind_controls" "io_authorized_child_install_witness" "no direct reservation disposal or abandonment transition" "readCallCreditOK" "read_pending_submit_invocation_accepted" "read_pending_submit_no_authority" "raw external terminal mandatory" "read_call_only_terminal_rejected" "read_substituted_credit_id_rejected" "creditBindingInvariant" "history_credit_binding_invariant" "history_completion_fixture_prefix_states" "history_accepted_transfer_folds_match_replay" "SharedObservation" "SharedIdentityMatches" "DomainIdentity" "implementation_refines_applicable_domains" "issue #253" "history_completion_no_stranded_request_credit" "history_completion_credit_binding_invariant" "history_replay_credit_binding_invariant" "history_accepted_prefix_credit_binding"; do
    need sec9 "$lit"
  done
  for lit in "commonRequiresRead" "commonRequiresChannel" "ReadCommonAgreement" "ChannelTracePrefix" "ChannelObservationAccepted" "ChannelCommonAgreement" "ChannelSliceAccepted" "SharedDomainsAgree" "required read/channel views" "metadata-summary" "event agreement" "credited visible submits" "two-sided total read coverage" "channelCut" "channelCutBoundaryOK" "recorded visibility-time cut" "visible through that recorded cut" "visible-through initial segment" "no call straddles the cut" "buffered payload and pending credit" "exact ordered occurrence sequence" "settled twin" "completion settlement identity" "distinct read and channel witnesses" "pure reachability" "non-closed guard" "ongoing non-closed" "closed/drained" "closed-but-not-drained" "no-take closing-drain" "historyEarlyCommitPendingPrefix" "withholds the submit return at 5 while retaining a later take" "literal time cut before return 5 also omits that later take" "issue #258" "#258" "issue #260" "#260"; do
    need sec9 "$lit"
  done
  for id in pthreadMutex pthreadCondvar pthreadThreads leanRuntimeRefcount leanMarkMt leanExternalClass leanRuntimeAllocatorGc leanRuntimeFinalizer; do
    forbid sec9 "$id"
  done
  forbid sec9 "10 entries"

  # §10: non-goals and boundary.
  for lit in \
    "No Sealean/zigolean" \
    "No scheduler or cancellation policy moved out of Lean" \
    "scheduler policy" \
    "cancellation claims" \
    "typed outcomes" \
    "route selection" \
    "lifecycle" \
    "No libuv replacement" \
    "no libuv types" \
    "Libuv is one adapter" \
    "epoll/io_uring/kqueue" \
    "No runtime implementation edits" \
    "No new Lean axioms" \
    "propext" \
    "Classical.choice" \
    "Quot.sound" \
    "sorry" \
    "@[extern]" \
    "FFI/IO" \
    "No obligation discharge or semantic evidence from enumeration" \
    "no_obligation_discharged" \
    "never safety" \
    "No public API route" \
    "README/CLI help" \
    "performance claim" \
    "weak-memory or refinement proof" \
    "Explicit residuals after issue #241" \
    "Specific backing-credit identity and storage-generation binding" \
    "interchangeable-reference backed with object-lifetime join" \
    "remains non-cancellable" \
    "ReadHistoryAccepted" \
    "one-request cancellable-read profile" \
    "H9b full ordered" \
    "DomainReplay" \
    "ordered call/completion replay" \
    "shared waiter generations" \
    "notice IDs" \
    "HistoryState" \
    "H9a projection strengthening is not full ordered domain replay" \
    "linearizability" \
    "progress/fairness bound" \
    "native refinement" \
    "Lean/native ABI mapping" \
    "compiler/FFI correspondence" \
    "weak-memory proof" \
    "all eight obligations remain undischarged" \
    "issue #241"; do
    need sec10 "$lit"
  done
  for lit in \
    "Explicit profile restrictions after issue #253" \
    "noOutstandingRequestCredit" \
    "completeReadCredit" \
    "history_credited_settlement_has_release" \
    "every credited settlement has a release" \
    "(time, rank, callId)" \
    "canonicalAbstractEvents" \
    "HistoryOrderedPrefixes" \
    "concreteCallTimingOK" \
    "invokedAt ≤ commit ≤ returnedAt" \
    "concretePendingRecordOK" \
    "history_refused_take_behind_head_rejected" \
    "listenerBind_agrees" \
    "claimed and reserved child IDs" \
    "no reservation abandonment transition" \
    "readCallCreditOK" \
    "raw external terminal mandatory" \
    "read_call_only_terminal_rejected" \
    "read_substituted_credit_id_rejected" \
    "SharedObservation" \
    "SharedIdentityMatches" \
    "implementation_refines_applicable_domains" \
    "H9b full ordered" \
    "issue #253"; do
    need sec10 "$lit"
  done
  for lit in \
    "TransferConsumptionUnique" \
    "concreteConsumptionUnique" \
    "concreteCommittedPayloads" \
    "historyRepeatedPayloadAfterDrain" \
    "history_repeated_payload_after_drain_rejected" \
    "historyFreshPayloadAfterDrain" \
    "history_fresh_payload_after_drain_accepted" \
    "history_accepted_payload_occurrence_unique" \
    "same-object reuse remains possible through a fresh occurrence" \
    "ConcreteCall.keyAuthority" \
    "concreteSettlementAuthorityOK" \
    "foldKeyActions" \
    "concreteKeyEntriesForPrefix" \
    "historyStep_key_fold" \
    "historyCompletionStep_key_fold" \
    "abstractReplay_key_projection" \
    "history_settlement_call_no_commit_rejected" \
    "history_settlement_event_no_commit_rejected" \
    "history_settlement_paired_no_commit_rejected" \
    "historySettlementCallEarlyCommit" \
    "history_settlement_call_early_commit_accepted" \
    "event/paired counterparts" \
    "history_tied_reversed_settlement_rejected" \
    "history_tied_legal_settlement_accepted" \
    "SharedDomainsAgree" \
    "commonRequiresRead" \
    "commonRequiresChannel" \
    "ReadCommonAgreement" \
    "ChannelObservationAccepted" \
    "ChannelCommonAgreement" \
    "ChannelTracePrefix" \
    "ChannelSliceAccepted" \
    "ongoing non-closed" \
    "closed/drained terminal traces" \
    "metadata summary" \
    "metadata-summary" \
    "event agreement" \
    "credited visible submits" \
    "two-sided total read coverage" \
    "channelCut" \
    "channelCutBoundaryOK" \
    "visible through the recorded cut" \
    "visible-through initial segment" \
    "no call straddles the cut" \
    "buffered payload and pending credit" \
    "exact ordered occurrence sequence" \
    "settled twin" \
    "completion settlement identity" \
    "channelSliceCrossKindReorderedSettledOps" \
    "channel_cross_kind_reordered_settled_core_false" \
    "channel_cross_kind_reordered_settled_not_refines" \
    "channelPreSendCommonHistory" \
    "channel_pre_send_empty_cut_zero_accepted" \
    "read_common_coverage_exact_once" \
    "CompletionSettlementKey" \
    "common_completion_paired_one_settlement" \
    "read_joined_uncredited_call_agreement_false" \
    "pure reachability" \
    "non-closed guard" \
    "mismatched completion-event call ID" \
    "reversed tie" \
    "read_joined_cut_1" \
    "read_joined_cut_2" \
    "read_joined_cut_8" \
    "read_joined_cut_9" \
    "release 9" \
    "logical read terminal at 8" \
    "storage debt until release 9" \
    "cut agreement at 1, 2, 8 and 9" \
    "sharedReadJoinedGood" \
    "readJoinedImpl" \
    "read_joined_impl_refines" \
    "sharedChannelJoinedGood" \
    "channelJoinedImpl" \
    "channel_joined_impl_refines" \
    "sharedChannelJoinedOpenGood" \
    "channelJoinedOpenImpl" \
    "channel_joined_open_impl_refines" \
    "read_joined_missing_read_not_refines" \
    "channel_joined_missing_channel_not_refines" \
    "read_joined_early_completion_not_refines" \
    "read_joined_owner_renamed_not_refines" \
    "read_joined_credit_renamed_not_refines" \
    "shared_splice_bad_not_refines" \
    "channel_joined_wrong_credit_not_refines" \
    "channel_joined_consumer_substituted_not_refines" \
    "channel_joined_generation_substituted_not_refines" \
    "storage permutation" \
    "globally consistent renaming" \
    "read_joined_permuted_impl_refines" \
    "read_renamed_impl_refines" \
    "implementation_relation_falsifiable" \
    "four conjuncts" \
    "distinct read and channel witnesses" \
    "failed singleton for every" \
    "sharedSpliceBad" \
    "historyWrongRecipient" \
    "historyEarlyCommitPendingPrefix" \
    "withholds the submit return at 5 while retaining a later take" \
    "literal time cut before return 5 also omits that later take" \
    "issue #258" \
    "#258" \
    "issue #260" \
    "#260"; do
    need sec10 "$lit"
  done
  return "$failed"
}

run_ll1() {
  require_file "$contract_rel" "$contract_rel"
  local work="$tmp/ll1"
  mkdir -p "$work" || setup_error "cannot create LL1 scratch directory"
  local log="$work/real.log"
  if ! ll1_match "$contract_rel" "$work/real" "$log"; then
    assertion_failed "one or more section-scoped contract relations failed" "$(cat "$log")"
  fi
  printf 'll1|role=positive-control|file=%s|scopedRelations=accepted|done=1\n' "$contract_rel"

  # Negative near-miss: move the corrected §5 fragment out of §5 into §10.  A whole-file
  # token scan accepts the copy; the section-scoped matcher must reject it.
  if ! FRAG="$frag_s5" perl -0777 -pe 's/\Q$ENV{FRAG}\E/A mutex stores a held count only./g' "$contract_rel" >"$work/miss.md"; then
    setup_error "LL1 near-miss copy could not be written"
  fi
  printf '\n%s\n' "$frag_s5" >>"$work/miss.md"
  if ll1_match "$work/miss.md" "$work/miss" "$work/miss.log"; then
    setup_error "LL1 near-miss control moved the §5 fragment out of §5 and the matcher accepted it" \
      "$(cat "$work/miss.log")"
  fi
  printf 'll1|role=detector-control|case=scoped-near-miss|rejected=1|done=1\n'

  # Negative control for contradictory wording: inject the retired phrase into §2.
  awk '
    { print }
    $0 == "## 2. Lean object ownership and reference counting" {
      print "The payload is dropped on refusal."
    }
  ' "$contract_rel" >"$work/contradiction.md"
  if ll1_match "$work/contradiction.md" "$work/contradiction" "$work/contradiction.log"; then
    setup_error "LL1 contradictory-wording control was not rejected" "$(cat "$work/contradiction.log")"
  fi
  printf 'll1|role=detector-control|case=contradictory-wording|rejected=1|done=1\n'

  # Negative near-miss: move a §9 trace-criterion term out of §9 into §10.
  local traced_frag="real-time order for nonoverlapping concrete calls"
  if ! FRAG="$traced_frag" perl -0777 -pe 's/\Q$ENV{FRAG}\E/real-time ordering./g' "$contract_rel" >"$work/move-s9.md"; then
    setup_error "LL1 §9 near-miss copy could not be written"
  fi
  printf '\n%s\n' "$traced_frag" >>"$work/move-s9.md"
  if ll1_match "$work/move-s9.md" "$work/move-s9" "$work/move-s9.log"; then
    setup_error "LL1 §9 near-miss control moved the trace-criterion term out of §9 and the matcher accepted it" \
      "$(cat "$work/move-s9.log")"
  fi
  printf 'll1|role=detector-control|case=move-s9-trace-criterion|rejected=1|done=1\n'

  # Negative control: inject a retired flat-register assumption id into §9.
  awk '
    { print }
    $0 == "## 9. Trusted-base assumptions and refinement obligations" {
      print "| `pthreadMutex` | `platformGuarantee` | retired flat-register row. |"
    }
  ' "$contract_rel" >"$work/retired-id.md"
  if ll1_match "$work/retired-id.md" "$work/retired-id" "$work/retired-id.log"; then
    setup_error "LL1 retired-assumption-id control was not rejected" "$(cat "$work/retired-id.log")"
  fi
  printf 'll1|role=detector-control|case=retired-assumption-id|rejected=1|done=1\n'

  # Negative near-miss: move the issue #241 §2 backing term out of §2 into §10.
  local moved_s2="interchangeable-reference semantics"
  if ! FRAG="$moved_s2" perl -0777 -pe 's/\Q$ENV{FRAG}\E/backing semantics./g' "$contract_rel" >"$work/move-s2-241.md"; then
    setup_error "LL1 §2 issue #241 near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s2-241.md"; then
    setup_error "LL1 §2 issue #241 control did not remove the backing term"
  fi
  printf '\n%s\n' "$moved_s2" >>"$work/move-s2-241.md"
  if ll1_match "$work/move-s2-241.md" "$work/move-s2-241" "$work/move-s2-241.log"; then
    setup_error "LL1 §2 issue #241 near-miss moved the backing term out of §2 and the matcher accepted it" \
      "$(cat "$work/move-s2-241.log")"
  fi
  printf 'll1|role=detector-control|case=move-s2-interchangeable-backing|rejected=1|done=1\n'

  # Negative near-miss: move the §4 per-entry disposition term out of §4 into §10.
  local moved_s4="per-entry disposition"
  if ! FRAG="$moved_s4" perl -0777 -pe 's/\Q$ENV{FRAG}\E/entry disposition./g' "$contract_rel" >"$work/move-s4-241.md"; then
    setup_error "LL1 §4 issue #241 near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s4-241.md"; then
    setup_error "LL1 §4 issue #241 control did not remove the per-entry disposition term"
  fi
  printf '\n%s\n' "$moved_s4" >>"$work/move-s4-241.md"
  if ll1_match "$work/move-s4-241.md" "$work/move-s4-241" "$work/move-s4-241.log"; then
    setup_error "LL1 §4 issue #241 near-miss moved the per-entry disposition term out of §4 and the matcher accepted it" \
      "$(cat "$work/move-s4-241.log")"
  fi
  printf 'll1|role=detector-control|case=move-s4-per-entry-disposition|rejected=1|done=1\n'

  # Negative near-miss: move the §8 cancellable-read term out of §8 into §10.
  local moved_s8="ReadHistoryAccepted"
  if ! FRAG="$moved_s8" perl -0777 -pe 's/\Q$ENV{FRAG}\E/ReadHistoryActivated/g' "$contract_rel" >"$work/move-s8-241.md"; then
    setup_error "LL1 §8 issue #241 near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s8-241.md"; then
    setup_error "LL1 §8 issue #241 control did not remove ReadHistoryAccepted"
  fi
  printf '\n%s\n' "$moved_s8" >>"$work/move-s8-241.md"
  if ll1_match "$work/move-s8-241.md" "$work/move-s8-241" "$work/move-s8-241.log"; then
    setup_error "LL1 §8 issue #241 near-miss moved ReadHistoryAccepted out of §8 and the matcher accepted it" \
      "$(cat "$work/move-s8-241.log")"
  fi
  printf 'll1|role=detector-control|case=move-s8-read-history-accepted|rejected=1|done=1\n'

  # Negative control: inject the superseded S236 reachability wording into §8.
  awk '
    { print }
    $0 == "## 8. Backend-neutral event-loop/I/O capability seam" {
      print "The law success existentials are abstract and require only an accepted input."
    }
  ' "$contract_rel" >"$work/superseded-s8.md"
  if ll1_match "$work/superseded-s8.md" "$work/superseded-s8" "$work/superseded-s8.log"; then
    setup_error "LL1 §8 superseded success-existentials control was not rejected" "$(cat "$work/superseded-s8.log")"
  fi
  printf 'll1|role=detector-control|case=superseded-s8-success-existentials|rejected=1|done=1\n'

  # Negative near-miss: move the new §9 FIFO-head term out of §9 into §10.
  local moved_s9="per-recipient FIFO head"
  if ! FRAG="$moved_s9" perl -0777 -pe 's/\Q$ENV{FRAG}\E/FIFO head removed/g' "$contract_rel" >"$work/move-s9-241.md"; then
    setup_error "LL1 §9 issue #241 near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-241.md"; then
    setup_error "LL1 §9 issue #241 control did not remove the FIFO-head term"
  fi
  printf '\n%s\n' "$moved_s9" >>"$work/move-s9-241.md"
  if ll1_match "$work/move-s9-241.md" "$work/move-s9-241" "$work/move-s9-241.log"; then
    setup_error "LL1 §9 issue #241 near-miss moved the FIFO-head term out of §9 and the matcher accepted it" \
      "$(cat "$work/move-s9-241.log")"
  fi
  printf 'll1|role=detector-control|case=move-s9-fifo-head|rejected=1|done=1\n'

  # Negative near-miss: move AbstractReplay out of §9 into §10.
  local moved_absreplay="AbstractReplay"
  if ! FRAG="$moved_absreplay" perl -0777 -pe 's/\Q$ENV{FRAG}\E/ReplayRemoved/gi' "$contract_rel" >"$work/move-s9-253-absreplay.md"; then
    setup_error "LL1 §9 issue #253 AbstractReplay near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-253-absreplay.md"; then
    setup_error "LL1 §9 issue #253 control did not remove AbstractReplay"
  fi
  printf '\n%s\n' "$moved_absreplay" >>"$work/move-s9-253-absreplay.md"
  if ll1_match "$work/move-s9-253-absreplay.md" "$work/move-s9-253-absreplay" "$work/move-s9-253-absreplay.log"; then
    setup_error "LL1 §9 issue #253 near-miss moved AbstractReplay out of §9 and the matcher accepted it" \
      "$(cat "$work/move-s9-253-absreplay.log")"
  fi
  printf 'll1|role=detector-control|case=move-s9-abstract-replay|rejected=1|done=1\n'

  # Negative near-miss: remove the credited-settlement release term from §9.
  local moved_release="every credited settlement has a release"
  if ! perl -0777 -pe 's/every\s+credited\s+settlement\s+has\s+a\s+release/credited settlement release term removed/g' "$contract_rel" >"$work/move-s9-253-release.md"; then
    setup_error "LL1 §9 issue #253 release-term near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-253-release.md"; then
    setup_error "LL1 §9 issue #253 control did not remove the release term"
  fi
  printf '\n%s\n' "$moved_release" >>"$work/move-s9-253-release.md"
  if ll1_match "$work/move-s9-253-release.md" "$work/move-s9-253-release" "$work/move-s9-253-release.log"; then
    setup_error "LL1 §9 issue #253 near-miss removed the release term from §9 and the matcher accepted it" \
      "$(cat "$work/move-s9-253-release.log")"
  fi
  printf 'll1|role=detector-control|case=move-s9-credited-settlement-release|rejected=1|done=1\n'

  # Negative near-miss: remove noOutstandingRequestCredit from §9.
  local moved_nooutstanding="noOutstandingRequestCredit"
  if ! FRAG="$moved_nooutstanding" perl -0777 -pe 's/\Q$ENV{FRAG}\E/NoOutstandingCreditRemoved/g' "$contract_rel" >"$work/move-s9-253-credit.md"; then
    setup_error "LL1 §9 issue #253 no-outstanding-credit near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-253-credit.md"; then
    setup_error "LL1 §9 issue #253 control did not remove noOutstandingRequestCredit"
  fi
  printf '\n%s\n' "$moved_nooutstanding" >>"$work/move-s9-253-credit.md"
  if ll1_match "$work/move-s9-253-credit.md" "$work/move-s9-253-credit" "$work/move-s9-253-credit.log"; then
    setup_error "LL1 §9 issue #253 near-miss removed noOutstandingRequestCredit from §9 and the matcher accepted it" \
      "$(cat "$work/move-s9-253-credit.log")"
  fi
  printf 'll1|role=detector-control|case=move-s9-no-outstanding-credit|rejected=1|done=1\n'

  # Negative near-miss: move the §8 claim/reservation term out of §8 into §10.
  local moved_claim="claimed and reserved child IDs"
  if ! FRAG="$moved_claim" perl -0777 -pe 's/\Q$ENV{FRAG}\E/claim exclusion wording removed/g' "$contract_rel" >"$work/move-s8-253-claim.md"; then
    setup_error "LL1 §8 issue #253 claim near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s8-253-claim.md"; then
    setup_error "LL1 §8 issue #253 control did not remove the claim/reservation term"
  fi
  printf '\n%s\n' "$moved_claim" >>"$work/move-s8-253-claim.md"
  if ll1_match "$work/move-s8-253-claim.md" "$work/move-s8-253-claim" "$work/move-s8-253-claim.log"; then
    setup_error "LL1 §8 issue #253 near-miss moved the claim term out of §8 and the matcher accepted it" \
      "$(cat "$work/move-s8-253-claim.log")"
  fi
  printf 'll1|role=detector-control|case=move-s8-claimed-reserved-child-ids|rejected=1|done=1\n'

  # Negative near-miss: remove the §8 raw-external-terminal profile requirement.
  local moved_rawterminal="raw external terminal mandatory"
  if ! FRAG="$moved_rawterminal" perl -0777 -pe 's/\Q$ENV{FRAG}\E/raw external terminal optional/g' "$contract_rel" >"$work/move-s8-253-rawterminal.md"; then
    setup_error "LL1 §8 issue #253 raw-terminal near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s8-253-rawterminal.md"; then
    setup_error "LL1 §8 issue #253 control did not remove the raw-terminal requirement"
  fi
  printf '\n%s\n' "$moved_rawterminal" >>"$work/move-s8-253-rawterminal.md"
  if ll1_match "$work/move-s8-253-rawterminal.md" "$work/move-s8-253-rawterminal" "$work/move-s8-253-rawterminal.log"; then
    setup_error "LL1 §8 issue #253 near-miss removed the raw-terminal requirement from §8 and the matcher accepted it" \
      "$(cat "$work/move-s8-253-rawterminal.log")"
  fi
  printf 'll1|role=detector-control|case=move-s8-raw-external-terminal|rejected=1|done=1\n'

  # Negative near-miss: remove the issue #258 §9 ReadCommonAgreement term from a copy.
  local moved_readagreement="ReadCommonAgreement"
  if ! FRAG="$moved_readagreement" perl -0777 -pe 's/\Q$ENV{FRAG}\E/ReadAgreementRemoved/g' "$contract_rel" >"$work/move-s9-258-readagreement.md"; then
    setup_error "LL1 §9 issue #258 ReadCommonAgreement near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-258-readagreement.md"; then
    setup_error "LL1 §9 issue #258 control did not remove ReadCommonAgreement"
  fi
  if ll1_match "$work/move-s9-258-readagreement.md" "$work/move-s9-258-readagreement" "$work/move-s9-258-readagreement.log"; then
    setup_error "LL1 §9 issue #258 near-miss removed ReadCommonAgreement and the matcher accepted it" \
      "$(cat "$work/move-s9-258-readagreement.log")"
  fi
  printf 'll1|role=detector-control|case=missing-s9-read-common-agreement|rejected=1|done=1\n'

  # Negative near-miss: change the issue #258 reference marker in a copy.
  if ! perl -0777 -pe 's/\Q#258\E/#257/g' "$contract_rel" >"$work/move-s9-258-issue.md"; then
    setup_error "LL1 §9 issue #258 reference near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-258-issue.md"; then
    setup_error "LL1 §9 issue #258 control did not change the issue reference"
  fi
  if ll1_match "$work/move-s9-258-issue.md" "$work/move-s9-258-issue" "$work/move-s9-258-issue.log"; then
    setup_error "LL1 §9 issue #258 near-miss changed #258 and the matcher accepted it" \
      "$(cat "$work/move-s9-258-issue.log")"
  fi
  printf 'll1|role=detector-control|case=missing-issue-258-marker|rejected=1|done=1\n'

  # Negative near-miss: move the credited-visible-submit term out of §9 into §10.
  local moved_credited="credited visible submits"
  if ! perl -0777 -pe 's/credited\s+visible\s+submits/credited visible submit wording/g' "$contract_rel" >"$work/move-s9-260-credited.md"; then
    setup_error "LL1 §9 issue #260 credited-visible-submits near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-260-credited.md"; then
    setup_error "LL1 §9 issue #260 control did not remove credited visible submits"
  fi
  printf '\n%s\n' "$moved_credited" >>"$work/move-s9-260-credited.md"
  if ll1_match "$work/move-s9-260-credited.md" "$work/move-s9-260-credited" "$work/move-s9-260-credited.log"; then
    setup_error "LL1 §9 issue #260 near-miss moved credited visible submits out of §9 and the matcher accepted it" \
      "$(cat "$work/move-s9-260-credited.log")"
  fi
  printf 'll1|role=detector-control|case=move-s9-credited-visible-submits|rejected=1|done=1\n'

  # Negative near-miss: move the visible-through-recorded-cut term out of §9 into §10.
  local moved_visible="visible through that recorded cut"
  if ! perl -0777 -pe 's/visible\s+through\s+that\s+recorded\s+cut/visible-through initial segment wording/g' "$contract_rel" >"$work/move-s9-260-visible.md"; then
    setup_error "LL1 §9 issue #260 visible-through-cut near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-260-visible.md"; then
    setup_error "LL1 §9 issue #260 control did not remove the visible-through-cut term"
  fi
  printf '\n%s\n' "$moved_visible" >>"$work/move-s9-260-visible.md"
  if ll1_match "$work/move-s9-260-visible.md" "$work/move-s9-260-visible" "$work/move-s9-260-visible.log"; then
    setup_error "LL1 §9 issue #260 near-miss moved the visible-through-cut term out of §9 and the matcher accepted it" \
      "$(cat "$work/move-s9-260-visible.log")"
  fi
  printf 'll1|role=detector-control|case=move-s9-visible-through-cut|rejected=1|done=1\n'

  # Negative near-miss: change the issue #260 reference marker in a copy.
  if ! perl -0777 -pe 's/\Q#260\E/#259/g' "$contract_rel" >"$work/move-s9-260-issue.md"; then
    setup_error "LL1 §9 issue #260 reference near-miss copy could not be written"
  fi
  if cmp -s "$contract_rel" "$work/move-s9-260-issue.md"; then
    setup_error "LL1 §9 issue #260 control did not change the issue reference"
  fi
  if ll1_match "$work/move-s9-260-issue.md" "$work/move-s9-260-issue" "$work/move-s9-260-issue.log"; then
    setup_error "LL1 §9 issue #260 near-miss changed #260 and the matcher accepted it" \
      "$(cat "$work/move-s9-260-issue.log")"
  fi
  printf 'll1|role=detector-control|case=missing-issue-260-marker|rejected=1|done=1\n'
  printf 'lower-layer-contract: LL1 assertions hold\n'
}

# =====================================================================================================
# LL2 — backend-neutral capability seam with no adapter types and libuv only as adapter
# =====================================================================================================

uv_identifier_count() {
  local file="$1"
  grep -Eo '(^|[^[:alnum:]_])(uv_[[:alnum:]_]+|[Ll]ibuv)' "$file" 2>/dev/null | wc -l | tr -d ' '
}

model_capability_region() {
  local model="$1" out="$2"
  awk '
    /^\/-! ## Backend-neutral event-loop and I\/O capability seam -\/$/ { captured = 1; print; next }
    captured && /^\/-! ## / { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$model" >"$out"
}

model_read_region() {
  local model="$1" out="$2"
  awk '
    /^\/-! ## One cancellable read through an ordered replay using `IoSeamStep` -\/$/ { captured = 1; print; next }
    captured && /^\/-! ## / { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$model" >"$out"
}

split_section8() {
  # split_section8 <section8-file> <seam-out> <adapter-out>
  local sec="$1" seam="$2" adapter="$3"
  local marker="**What is not in the seam.**"
  local n
  n="$(count_fixed "$sec" "$marker")"
  if [ "$n" -ne 1 ]; then
    printf 'malformed §8 adapter marker count=%s expected 1\n' "$n" >&2
    return 2
  fi
  awk -v m="$marker" 'index($0, m) == 1 { exit } { print }' "$sec" >"$seam"
  awk -v m="$marker" 'found { print } index($0, m) == 1 { found = 1; print }' "$sec" >"$adapter"
  return 0
}

ll2_adapter_note_ok() {
  local file="$1" log="$2"
  local ok=0 lit
  for lit in "libuv is one adapter" "c/netuv.c" "LeanIn/Runtime/Io.lean" "epoll" "io_uring" "kqueue" "future"; do
    if ! grep -Fq -- "$lit" "$file"; then
      printf 'adapter note missing literal: %s\n' "$lit" >>"$log"
      ok=1
    fi
  done
  return "$ok"
}

run_ll2() {
  require_file "$contract_rel" "$contract_rel"
  require_file "$model_rel" "$model_rel"
  local work="$tmp/ll2"
  mkdir -p "$work" || setup_error "cannot create LL2 scratch directory"
  local heading="## 8. Backend-neutral event-loop/I/O capability seam"
  section_body "$contract_rel" "$heading" "$work/sec8" ||
    setup_error "contract §8 could not be extracted"
  split_section8 "$work/sec8" "$work/seam" "$work/adapter" ||
    setup_error "contract §8 has no single adapter-note boundary"
  model_capability_region "$model_rel" "$work/modelcap" ||
    setup_error "the model capability seam region could not be extracted"
  model_read_region "$model_rel" "$work/modelread" ||
    setup_error "the model cancellable-read replay region could not be extracted"

  local real_log="$work/real.log"
  : >"$real_log"
  local failed=0

  local seam_uv model_uv read_uv
  seam_uv="$(uv_identifier_count "$work/seam")"
  model_uv="$(uv_identifier_count "$work/modelcap")"
  read_uv="$(uv_identifier_count "$work/modelread")"
  [ "$seam_uv" -eq 0 ] || {
    printf '§8 seam definitions contain %s adapter-library identifier(s)\n' "$seam_uv" >>"$real_log"
    failed=1
  }
  [ "$model_uv" -eq 0 ] || {
    printf 'model capability seam contains %s adapter-library identifier(s)\n' "$model_uv" >>"$real_log"
    failed=1
  }
  [ "$read_uv" -eq 0 ] || {
    printf 'model read-replay region contains %s adapter-library identifier(s)\n' "$read_uv" >>"$real_log"
    failed=1
  }

  # Abstract type parameters in the contract seam and the model structure.
  local param
  for param in Loop Handle Token Listener Stream Bytes; do
    if ! grep -Fq -- "\`$param\`" "$work/seam"; then
      printf '§8 seam missing abstract parameter %s\n' "$param" >>"$real_log"
      failed=1
    fi
  done
  local model_flat
  model_flat="$(tr '\n' ' ' <"$work/modelcap" | tr -s ' ')"
  if ! printf '%s\n' "$model_flat" | grep -Eq 'structure CapabilitySeam \(Loop Handle Token Listener Stream Bytes : Type\)'; then
    printf 'model CapabilitySeam does not declare (Loop Handle Token Listener Stream Bytes : Type)\n' >>"$real_log"
    failed=1
  fi

  # Bind the 14 capability operations across the §8 table and the model declarations.
  local -a capabilities=(
    readinessRegister readinessCancel cancel closeHandle timerArm timerCancel clockNow
    wakeCrossThread listenerBind listenerAccept streamConnect streamRead streamWrite streamClose
  )
  local cap missing=0 missing_list=""
  for cap in "${capabilities[@]}"; do
    if ! grep -Eq "^\|.*\`$cap\`" "$work/seam"; then
      missing=$((missing + 1))
      missing_list="$missing_list $cap:§8"
    fi
    if ! grep -Eq "^[[:space:]]+$cap[[:space:]]*:" "$work/modelcap"; then
      missing=$((missing + 1))
      missing_list="$missing_list $cap:CapabilitySeam"
    fi
    if ! grep -Eq "^[[:space:]]*\|[[:space:]]*$cap[[:space:]]*$" "$work/modelcap"; then
      missing=$((missing + 1))
      missing_list="$missing_list $cap:CapabilityKind"
    fi
  done
  [ "$missing" -eq 0 ] ||
    setup_error "capability record is missing required binding(s):$missing_list"

  # Bind each model capability field to a state-history result, not immediate data; clockNow
  # reads the explicit state clock rather than an unconstrained Loop.
  local field_line
  for cap in "${capabilities[@]}"; do
    field_line="$(grep -E "^[[:space:]]+$cap[[:space:]]*:" "$work/modelcap" | head -n 1 || true)"
    [ -n "$field_line" ] || continue
    if [ "$cap" = "clockNow" ]; then
      if ! printf '%s\n' "$field_line" | grep -Fq -- "IoSeamState → Nat"; then
        printf 'model clockNow field is not tied to explicit state: %s\n' "$field_line" >>"$real_log"
        failed=1
      fi
    else
      if ! printf '%s\n' "$field_line" | grep -Fq -- "SeamOutcome"; then
        printf 'model capability field is not a state transition: %s\n' "$field_line" >>"$real_log"
        failed=1
      fi
    fi
  done

  # Cancellation/close ordering in the contract, identity-keyed histories/law terms and the model
  # I/O state-history vocabulary.
  local lit
  for lit in "Cancellation/close ordering" "Close refuses new submissions" "terminal closed state" "exactly one settlement" "no post-close submission accepted" "Identity-keyed submission and terminal histories" "Buffer access ends at the terminal event" "no backend use is allowed after release" "CapabilityLaw" "TimerKey" "bytesLength" "constant-clock" "always-refusing"; do
    if ! grep -Fq -- "$lit" "$work/seam"; then
      printf '§8 cancellation/close ordering missing literal: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done
  for lit in "IoPhase" "IoHandleState" "close" "closing" "SeamEvent" "SeamOutcome" "SeamOutcome.WellFormed" "IoSeamStep" "IoSeamState" "IoSeamInv" "IoSeamReachable" "IoCountProjection" "CapabilityLaw" "TimerKey" "bytesLength" "capability_clock_determined" "ioSeam_reachable_inv" "io_count_projection_partition" "io_pending_terminal_disjoint" "io_duplicate_terminal_refused" "RefusalTarget" "RefusalCauseValid" "IoSeamState.hasDuplicateHandleId" "IoSeamState.handlePhaseAtGen" "IoSeamState.handleClosedOrClosingAnyGen" "reservedChildren : List HandleId" "claimedChildren : List HandleId" "IoSeamState.ChildFreshOrReserved" "reserveChild" "childReserved" "childClaimDisposed" "registerClaimedChild" "disposeChildClaim" "zeroDurationTimerSeam" "alwaysClosedCancelSeam" "unreachableSuccessSeam" "ignoredReadHandleSeam" "ignoredCancelTokenSeam" "capability_timer_arm_due" "capability_refusal_state_justified" "capability_success_existentials_reachable" "capability_zero_duration_timer_seam_rejected" "capability_always_closed_cancel_seam_rejected" "capability_unreachable_success_seam_rejected" "capability_ignored_read_handle_argument_rejected" "capability_ignored_cancel_token_argument_rejected" "ioSeam_handles_id_unique" "ioSeam_no_duplicate_handle_id" "io_accept_completed_requires_fresh_or_reserved" "io_accept_completed_listener_self_refused" "io_accept_reserved_child_witness" "io_accept_completed_claims_child" "io_accept_completed_claimed_child_refused" "io_register_claimed_child_consumes_claim" "io_register_reserved_child_refused" "io_unrelated_registration_preserves_claimed_child" "io_dispose_claim_releases_child" "io_two_distinct_accept_children_witness" "io_duplicate_accept_child_rejected_witness" "io_reserved_child_direct_register_refused_witness" "io_claim_disposal_witness"; do
    if ! grep -Fq -- "$lit" "$work/modelcap"; then
      printf 'model capability region missing I/O state-history vocabulary: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done
  for lit in "ReadOp" "ReadAttempt" "ReadTarget" "ReadCallResult" "ReadCall" "ReadExternalEvent" "ReadTerminalObservation" "ReadHistory" "ReadSnapshot" "ReadReplayAction" "ReadReplayState" "ReadReplayStep" "ReadReplayTrace" "ReadOrderOK" "ReadTerminalActionCoverage" "ReadTerminalPrefixUnique" "ReadHistoryFullyRetired" "ReadPrefixAgreement" "ReadHistoryAccepted" "readSortedActions" "readActions" "readActionKey" "readRefusalValid" "readCallFieldsOK" "readTerminalActionCoverageB" "readTerminalPrefixUniqueB" "ReadCallsMatched" "ReadEventsMatched" "ReadTerminalFormsMatched" "readHistoryAccepted_iff_ordered_replay" "ReadCall.resultEvent?" "ReadReplayState.projection" "ReadHistory.concreteSnapshotAt" "readCancelWinHistory" "readCompletionWinHistory" "readDualTerminalHistory" "readUnfinishedPrefixHistoryA" "readUnfinishedPrefixHistoryB" "readStoragePermuted" "read_order_storage_perm" "read_cancel_win_history_accepted" "read_completion_win_history_accepted" "read_dual_terminal_history_accepted" "read_cancel_win_requires_ack_before_release" "read_completion_after_cancel_supplies_ack" "read_replay_prefix_agreement" "read_replay_endpoint_no_residual_debt" "read_raw_terminal_coverage" "read_terminal_prefix_unique" "read_replay_order_general" "read_fully_retired_history_no_residual_debt" "read_unused_returnedAt_preserves_observable_replay" "read_storage_permutation_accepted" "read_replay_emits_legal_io_steps" "read_replay_credit_transition_exact"; do
    if ! grep -Fq -- "$lit" "$work/modelread"; then
      printf 'model read-replay region missing declaration: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done

  for lit in "listenerBind_agrees" "capability_bind_admitted_excludes_claimed" "capability_claimed_child_bind_mutant_rejected" "capability_child_claim_bind_controls" "claimConsumingBindSeam" "raw external terminal mandatory" "readCallCreditOK" "readPendingSubmitInvocationHistory" "readCallOnlyTerminalHistory" "readSubstitutedCreditIdHistory" "same-length" "credit-ID substitution" "no direct reservation" "abandonment transition"; do
    if ! grep -Fq -- "$lit" "$work/seam"; then
      printf '§8 issue #253 capability/read term missing literal: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done
  for lit in "listenerBind_agrees" "refClaimedChildBindState" "claimConsumingBindSeam" "capability_bind_admitted_excludes_claimed" "capability_claimed_child_bind_mutant_rejected" "io_authorized_child_install_witness" "capability_child_claim_bind_controls"; do
    if ! grep -Fq -- "$lit" "$work/modelcap"; then
      printf 'model capability region missing issue #253 name: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done
  for lit in "readCallCreditOK" "readPendingSubmitInvocationHistory" "readCallOnlyTerminalHistory" "readSubstitutedCreditIdHistory" "read_pending_submit_invocation_accepted" "read_pending_submit_no_authority" "read_call_only_terminal_rejected" "read_substituted_credit_id_rejected"; do
    if ! grep -Fq -- "$lit" "$work/modelread"; then
      printf 'model read-replay region missing issue #253 name: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done
  if ! ll2_adapter_note_ok "$work/adapter" "$real_log"; then
    failed=1
  fi
  if grep -Fq -- "**What is not in the seam.**" "$work/seam"; then
    printf 'adapter note leaked into the seam definitions\n' >>"$real_log"
    failed=1
  fi
  [ "$failed" -eq 0 ] || assertion_failed "capability seam relations failed" "$(cat "$real_log")"
  printf 'll2|role=positive-control|file=%s|seamAdapterIdentifiers=%s|modelAdapterIdentifiers=%s|capabilities=14|params=6|done=1\n' \
    "$contract_rel" "$seam_uv" "$model_uv"

  # Same-run positive/negative controls on synthetic copies.
  cat >"$work/synth-bad.txt" <<'EOF'
The seam is abstract over (Loop, Handle, Token, Listener, Stream, Bytes).
| Capability | Contract |
| --- | --- |
| `readinessRegister` | Register with `uv_loop_t` on the handle. |
**What is not in the seam.** libuv is one adapter (`c/netuv.c`, `LeanIn/Runtime/Io.lean`); epoll/io_uring/kqueue remain future.
EOF
  split_section8 "$work/synth-bad.txt" "$work/synth-bad-seam" "$work/synth-bad-adapter" ||
    setup_error "LL2 synthetic bad seam control could not be split"
  if [ "$(uv_identifier_count "$work/synth-bad-seam")" -eq 0 ]; then
    setup_error "LL2 adapter-identifier control failed to detect uv_loop_t in a synthetic seam"
  fi
  printf 'll2|role=detector-control|case=uv-loop-in-seam|rejected=1|done=1\n'

  cat >"$work/synth-good.txt" <<'EOF'
The seam is abstract over (Loop, Handle, Token, Listener, Stream, Bytes).
| Capability | Contract |
| --- | --- |
| `readinessRegister` | Register readiness. |
| `readinessCancel` | Cancel readiness. |
| `cancel` | Cancel a request. |
| `closeHandle` | Close a handle. |
| `timerArm` / `timerCancel` | Arm and cancel timers. |
| `clockNow` | Read a monotone clock. |
| `wakeCrossThread` | Wake a loop. |
| `listenerBind` / `listenerAccept` | Bind and accept. |
| `streamConnect` | Connect a stream. |
| `streamRead` / `streamWrite` | Read and write bytes. |
| `streamClose` | Close a stream. |
**What is not in the seam.** libuv is one adapter (`c/netuv.c`, `LeanIn/Runtime/Io.lean`); an epoll, io_uring or kqueue backend remains a future possibility.
EOF
  split_section8 "$work/synth-good.txt" "$work/synth-good-seam" "$work/synth-good-adapter" ||
    setup_error "LL2 synthetic valid seam control could not be split"
  [ "$(uv_identifier_count "$work/synth-good-seam")" -eq 0 ] ||
    setup_error "LL2 valid seam control was rejected by the adapter-identifier detector"
  : >"$work/synth-good.log"
  if ! ll2_adapter_note_ok "$work/synth-good-adapter" "$work/synth-good.log"; then
    setup_error "LL2 valid seam control's adapter note was not accepted" "$(cat "$work/synth-good.log")"
  fi
  [ "$(uv_identifier_count "$work/synth-good-adapter")" -gt 0 ] ||
    setup_error "LL2 adapter-identifier detector did not detect the adapter note's libuv mention"
  printf 'll2|role=detector-control|case=adapter-mention-outside-seam|accepted=1|done=1\n'
  printf 'lower-layer-contract: LL2 assertions hold\n'
}

# =====================================================================================================
# LL3 — linked owned documents agree with contract/model references and preserved anchors
# =====================================================================================================

markdown_targets() {
  # markdown_targets <block-file> — one link target per line.
  perl -ne 'while (/\[[^\]]*\]\(([^)]+)\)/g) { print "$1\n" }' "$1"
}

check_block_links() {
  # check_block_links <block-file> <base-dir> <log> <required target...>
  local block="$1" base_dir="$2" log="$3"
  shift 3
  local failed=0 t path missing_required
  local -a targets=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    targets+=("$line")
    case "$line" in
    http://* | https://* | mailto:* | '#'*) continue ;;
    esac
    t="${line%%#*}"
    [ -n "$t" ] || continue
    path="$base_dir/$t"
    if [ ! -e "$path" ]; then
      printf 'broken relative link target from %s: %s (resolved %s)\n' "$block" "$line" "$path" >>"$log"
      failed=1
    fi
  done < <(markdown_targets "$block")
  local req found
  for req in "$@"; do
    found=0
    for t in "${targets[@]}"; do
      if [ "$t" = "$req" ]; then found=1; break; fi
    done
    if [ "$found" -ne 1 ]; then
      printf 'required link target absent from %s: %s\n' "$block" "$req" >>"$log"
      failed=1
    fi
  done
  return "$failed"
}

check_fixed_terms() {
  # check_fixed_terms <file> <log> <term...> — whitespace-normalized, case-insensitive terms.
  local file="$1" log="$2"
  shift 2
  local failed=0 lit norm normfile
  normfile="$(mktemp "$tmp/norm.XXXXXX")" || return 2
  tr '\n\t' '  ' <"$file" | tr -s ' ' >"$normfile"
  for lit in "$@"; do
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if ! grep -Fiq -- "$norm" "$normfile"; then
      printf 'missing term %s in %s\n' "$lit" "$file" >>"$log"
      failed=1
    fi
  done
  rm -f "$normfile"
  return "$failed"
}

extract_glossary_row() {
  # extract_glossary_row <glossary> <label> <out> — one row starting `| <label> ...`.
  local file="$1" label="$2" out="$3"
  local count
  count="$(awk -v p="| $label" 'index($0, p) == 1 { n++ } END { print n + 0 }' "$file")"
  [ "$count" -eq 1 ] || return 2
  awk -v p="| $label" 'index($0, p) == 1 { print }' "$file" >"$out"
}

check_glossary_rows() {
  # check_glossary_rows <glossary> <workdir> <log> — 0 all rows bind terms; 1 rejected.
  local file="$1" work="$2" log="$3" failed=0
  mkdir -p "$work" || return 2
  extract_glossary_row "$file" "Lower-layer runtime contract" "$work/row-lower" || {
    printf 'glossary row missing or repeated: Lower-layer runtime contract\n' >>"$log"
    return 1
  }
  extract_glossary_row "$file" "Capability seam" "$work/row-cap" || {
    printf 'glossary row missing or repeated: Capability seam\n' >>"$log"
    return 1
  }
  extract_glossary_row "$file" "History relation" "$work/row-hist" || {
    printf 'glossary row missing or repeated: History relation\n' >>"$log"
    return 1
  }
  check_fixed_terms "$work/row-lower" "$log" \
    "issue #241" "interchangeable-reference backing" "object-lifetime join" \
    "legal teardown replay" "ComposedStep.teardownFinish" "TeardownQuiescent" \
    "noticeEntriesDisposed" "resolveNotice" "cancelRetireEntry" "cancelWaiter" \
    "takeFreshPayload" "FreshAccess" "RefusalTarget" "RefusalCauseValid" \
    "fresh/reserved child" "ReadHistoryAccepted" "cancellable read ordered replay" \
    "H9b" "DomainReplay" "specific backing-credit identity" \
    "full common-history keyed cancellation" "linearizability" \
    "not a proof or refinement of the existing C state machines" || failed=1
  check_fixed_terms "$work/row-cap" "$log" \
    "reachable accepted input" "capability_success_existentials_reachable" \
    "capability_unreachable_success_seam_rejected" "capability_timer_arm_due" \
    "RefusalCauseValid" "RefusalTarget" "OutcomeAgrees" "tokenOf" \
    "reservedChildren" "ChildFreshOrReserved" "reserveChild" \
    "io_accept_reserved_child_witness" || failed=1
  check_fixed_terms "$work/row-hist" "$log" \
    "per-recipient FIFO head queue" "refused-send exclusion" \
    "completion authority across call and event forms" \
    "completion-transfer timing/multiplicity" "result/cutoff" \
    "restricted free evidence with actor match" "sorted event-time prefixes" \
    "state-justified refusal" "H9a projection strengthening" \
    "history_projection_replay_excludes_refused_sends" \
    "history_projection_retains_completions_and_io_lifecycle" "ioLifecycle" \
    "H9b full ordered" "DomainReplay" "remains open and is not claimed" \
    "non-cancellable" "ReadHistoryAccepted" \
    "one-request cancellable-read ordered replay profile" \
    "full common-history keyed cancellation remains a residual" || failed=1
  check_fixed_terms "$work/row-lower" "$log" \
    "immediate-release profile" "noOutstandingRequestCredit" \
    "history_credited_settlement_has_release" "canonicalAbstractEvents" \
    "HistoryOrderedPrefixes" "visibilityTime" "concretePendingRecordOK" \
    "listenerBind_agrees" "claimed and reserved" "reservation" \
    "readCallCreditOK" "raw external terminal" \
    "read_substituted_credit_id_rejected" "creditBindingInvariant" \
    "SharedObservation" "SharedIdentityMatches" \
    "implementation_refines_applicable_domains" "issue #253" || failed=1
  check_fixed_terms "$work/row-cap" "$log" \
    "listenerBind_agrees" "claimed and reserved" \
    "capability_bind_admitted_excludes_claimed" \
    "capability_claimed_child_bind_mutant_rejected" \
    "capability_child_claim_bind_controls" "claimConsumingBindSeam" \
    "reservation" "issue #253" || failed=1
  check_fixed_terms "$work/row-hist" "$log" \
    "immediate-release guard" "noOutstandingRequestCredit" \
    "history_credited_settlement_has_release" "canonicalAbstractEvents" "sortEvents" \
    "HistoryOrderedPrefixes" "ConcreteCall.visibilityTime" "concreteCallTimingOK" \
    "concretePendingRecordOK" "history_refused_take_behind_head_rejected" \
    "readCallCreditOK" "raw external terminal mandatory" \
    "readSubstitutedCreditIdHistory" "creditBindingInvariant" \
    "history_completion_fixture_prefix_states" \
    "history_accepted_transfer_folds_match_replay" "SharedObservation" \
    "SharedIdentityMatches" "implementation_refines_applicable_domains" \
    "issue #253" || failed=1
  check_fixed_terms "$work/row-lower" "$log" \
    "TransferConsumptionUnique" "historyRepeatedPayloadAfterDrain" \
    "historyFreshPayloadAfterDrain" "keyAuthority" "concreteSettlementAuthorityOK" \
    "foldKeyActions" "commonRequiresRead" "commonRequiresChannel" \
    "ReadCommonAgreement" "ChannelTracePrefix" "ChannelObservationAccepted" \
    "ChannelCommonAgreement" "ChannelSliceAccepted" "metadata summary" \
    "event agreement" "closed/drained" "release 9" \
    "terminal at 8" "logical read terminal at 8" "storage debt" \
    "cut agreement at 1" "historyEarlyCommitPendingPrefix" \
    "withholds the submit return at 5" "literal cut before return 5" \
    "credited visible submits" "two-sided total read coverage" \
    "channelCut" "channelCutBoundaryOK" "recorded visibility-time cut" \
    "visible through the recorded cut" "visible-through initial segment" \
    "no call straddles the cut" "buffered payload and pending credit" \
    "exact ordered occurrence sequence" "settled twin" \
    "completion settlement identity" "distinct read and channel witnesses" \
    "pure reachability" "non-closed guard" "mismatched completion-event call ID" \
    "reversed tie" "read_common_coverage_exact_once" \
    "implementation_relation_falsifiable" \
    "failed singleton" "issue #258" "#258" "issue #260" "#260" || failed=1
  check_fixed_terms "$work/row-hist" "$log" \
    "keyAuthority" "concreteSettlementAuthorityOK" "foldKeyActions" \
    "commonRequiresRead" "commonRequiresChannel" "ReadCommonAgreement" \
    "ChannelTracePrefix" "ChannelObservationAccepted" "ChannelCommonAgreement" \
    "ChannelSliceAccepted" "metadata summary" "event agreement" \
    "closed/drained" "release 9" "storage debt" \
    "cut agreement at 1" "historyEarlyCommitPendingPrefix" \
    "withholds the submit return at 5" "literal cut before return 5" \
    "credited visible submits" "two-sided total read coverage" \
    "channelCut" "channelCutBoundaryOK" "recorded visibility-time cut" \
    "visible-through initial segment" "no call straddles the cut" \
    "buffered payload and pending credit" "exact ordered occurrence sequence" \
    "settled twin" "completion settlement identity" \
    "distinct read and channel witnesses" "pure reachability" "non-closed guard" \
    "mismatched completion-event call ID" "reversed tie" \
    "read_common_coverage_exact_once" "failed singleton" \
    "issue #258" "#258" "issue #260" "#260" || failed=1
  return "$failed"
}

check_interface_anchors() {
  local file="$1" log="$2"
  local failed=0 lit
  for lit in \
    "### Naming and awaitability" \
    "### Awaitability table" \
    "| \`LeanIn.Task.Sync.Mutex.lock\` |" \
    "| \`LeanIn.Task.Sync.Semaphore.acquire\` |" \
    "| \`LeanIn.Task.Sync.Mutex.unlock\` |" \
    "## 9. Refusal messages" \
    "| Row | Instance | New stable voice | Recorded old voice | Unchanged |" \
    "| MT01 | Io.connect |"; do
    if ! grep -Fq -- "$lit" "$file"; then
      printf 'interface anchor missing: %s\n' "$lit" >>"$log"
      failed=1
    fi
  done
  return "$failed"
}

check_decisions_heading_order() {
  # check_decisions_heading_order <file> <log> — D0..D43 each once, ascending, D38 after D37, D39 after D38, D40 after D39, D41 after D40, D42 after D41 and D43 after D42.
  local file="$1" log="$2"
  local nums
  nums="$(grep -E '^### D[0-9]+ ' "$file" | sed -E 's/^### D([0-9]+) .*/\1/' || true)"
  local expected idx=0 got n failed=0
  local -a arr=()
  while IFS= read -r n; do [ -n "$n" ] && arr+=("$n"); done < <(printf '%s\n' "$nums")
  if [ "${#arr[@]}" -ne 44 ]; then
    printf 'decisions D headings count=%s expected 44\n' "${#arr[@]}" >>"$log"
    failed=1
  fi
  for n in "${arr[@]}"; do
    if [ "$n" -ne "$idx" ]; then
      printf 'decisions heading order: expected D%s got D%s\n' "$idx" "$n" >>"$log"
      failed=1
      break
    fi
    idx=$((idx + 1))
  done
  local d37 d38 d39 d40 d41 d42 d43
  d37="$(grep -nE '^### D37 ' "$file" | head -n 1 | cut -d: -f1)"
  d38="$(grep -nE '^### D38 ' "$file" | head -n 1 | cut -d: -f1)"
  d39="$(grep -nE '^### D39 ' "$file" | head -n 1 | cut -d: -f1)"
  d40="$(grep -nE '^### D40 ' "$file" | head -n 1 | cut -d: -f1)"
  d41="$(grep -nE '^### D41 ' "$file" | head -n 1 | cut -d: -f1)"
  d42="$(grep -nE '^### D42 ' "$file" | head -n 1 | cut -d: -f1)"
  d43="$(grep -nE '^### D43 ' "$file" | head -n 1 | cut -d: -f1)"
  [ -n "$d37" ] && [ -n "$d38" ] && [ "$d38" -gt "$d37" ] || {
    printf 'D38 is not after D37 (d37=%s d38=%s)\n' "$d37" "$d38" >>"$log"
    failed=1
  }
  [ -n "$d38" ] && [ -n "$d39" ] && [ "$d39" -gt "$d38" ] || {
    printf 'D39 is not after D38 (d38=%s d39=%s)\n' "$d38" "$d39" >>"$log"
    failed=1
  }
  [ -n "$d39" ] && [ -n "$d40" ] && [ "$d40" -gt "$d39" ] || {
    printf 'D40 is not after D39 (d39=%s d40=%s)\n' "$d39" "$d40" >>"$log"
    failed=1
  }
  [ -n "$d40" ] && [ -n "$d41" ] && [ "$d41" -gt "$d40" ] || {
    printf 'D41 is not after D40 (d40=%s d41=%s)\n' "$d40" "$d41" >>"$log"
    failed=1
  }
  [ -n "$d41" ] && [ -n "$d42" ] && [ "$d42" -gt "$d41" ] || {
    printf 'D42 is not after D41 (d41=%s d42=%s)\n' "$d41" "$d42" >>"$log"
    failed=1
  }
  [ -n "$d42" ] && [ -n "$d43" ] && [ "$d43" -gt "$d42" ] || {
    printf 'D43 is not after D42 (d42=%s d43=%s)\n' "$d42" "$d43" >>"$log"
    failed=1
  }
  return "$failed"
}

check_interface_no_replacement() {
  # check_interface_no_replacement <paragraph-file> <log> — 0 accepted, 1 rejected.
  local file="$1" log="$2" failed=0 norm flags bad good
  norm="$(tr '\n\t' '  ' <"$file" | tr -s ' ')"
  flags="$(printf '%s\n' "$norm" | perl -ne '
    my $s = $_;
    my ($bad, $good) = (0, 0);
    while ($s =~ /replac/ig) {
      my $pos = $-[0];
      my $prefix = substr($s, 0, $pos);
      $prefix =~ s{^.*[.;:,]}{ }s;
      my $neg_end = -1;
      while ($prefix =~ /(?:^|[^A-Za-z0-9_])(?:no|not|never|without|none|neither)(?:[^A-Za-z0-9_]|$)/ig) {
        $neg_end = pos($prefix);
      }
      my $negated = 0;
      if ($neg_end >= 0) {
        my $between = substr($prefix, $neg_end);
        if (length($between) <= 40 && $between !~ /\b(?:and|but|or|yet|however)\b/i) { $negated = 1; }
      }
      my $before = substr($s, 0, $pos);
      $before =~ s{^.*[.;:,]}{ }s;
      my $after = substr($s, $pos);
      $after =~ s{[.;:,].*$}{}s;
      my $clause = $before . $after;
      if (!$negated) {
        $bad = 1;
      } elsif ($clause =~ /libuv/i) {
        $good = 1;
      }
    }
    print "$bad $good\n";
  ')"
  bad="${flags%% *}"
  good="${flags##* }"
  if [ "$good" != "1" ]; then
    printf 'interface lower-layer paragraph lacks a no-libuv-replacement claim\n' >>"$log"
    failed=1
  fi
  if [ "$bad" = "1" ]; then
    printf 'interface lower-layer paragraph makes a positive replacement claim\n' >>"$log"
    failed=1
  fi
  return "$failed"
}

decisions_last_dxx_before_open() {
  # decisions_last_dxx_before_open <file> — print the last Dxx number before `## Open`.
  local file="$1"
  awk '
    $0 == "## Open" { found = 1; exit }
    /^### D[0-9]+ / {
      num = $0
      sub(/^### D/, "", num)
      sub(/ .*/, "", num)
      last = num
    }
    END {
      if (!found) exit 2
      if (last != "") print last
    }
  ' "$file"
}

check_decisions_open_last_entry() {
  # check_decisions_open_last_entry <file> <log> — 0 accepted, 1 rejected.
  local file="$1" log="$2" failed=0 last open_block
  open_block="$(mktemp "$tmp/open.XXXXXX")" || return 2
  if ! last="$(decisions_last_dxx_before_open "$file")"; then
    printf '## Open heading is absent\n' >>"$log"
    rm -f "$open_block"
    return 1
  fi
  if [ "$last" != "43" ]; then
    printf 'D43 is not the last Dxx heading before ## Open (last=D%s)\n' "$last" >>"$log"
    failed=1
  fi
  awk '/^## Open$/ { captured = 1 } captured { print }' "$file" >"$open_block"
  if ! grep -Fq -- "D43 is this register's last entry" "$open_block"; then
    printf '## Open does not name D43 as the last entry\n' >>"$log"
    failed=1
  fi
  rm -f "$open_block"
  return "$failed"
}

decisions_fallback_phrases_ok() {
  # decisions_fallback_phrases_ok <decisions-file> <log> — 0 accepted, 1 rejected.
  local file="$1" log="$2" failed=0 norm
  norm="$(tr '\n\t' '  ' <"$file" | tr -s ' ')"
  if printf '%s\n' "$norm" | grep -Fq -- "targeted wake with shared fallback/refusal"; then
    printf 'decisions contains the retired contradictory fallback phrase\n' >>"$log"
    failed=1
  fi
  if ! printf '%s\n' "$norm" | grep -Fq -- "targeted wake with per-route fallback/refusal (strict owner routes never shared fallback)"; then
    printf 'decisions missing the corrected per-route/strict-owner fallback phrase\n' >>"$log"
    failed=1
  fi
  return "$failed"
}

run_ll3() {
  require_file "$interface_rel" "$interface_rel"
  require_file "$primitive_rel" "$primitive_rel"
  require_file "$proof_rel" "$proof_rel"
  require_file "$decisions_rel" "$decisions_rel"
  require_file "$glossary_rel" "$glossary_rel"
  require_file "$contract_rel" "$contract_rel"
  require_file "$model_rel" "$model_rel"
  local work="$tmp/ll3"
  mkdir -p "$work" || setup_error "cannot create LL3 scratch directory"
  local real_log="$work/real.log"
  : >"$real_log"
  local failed=0

  # --- docs/interface.md -------------------------------------------------------------
  extract_paragraph "$interface_rel" "**Lower-layer runtime contract.**" "$work/interface-block" ||
    { printf 'interface lower-layer paragraph is absent\n' >>"$real_log"; failed=1; }
  if [ -s "$work/interface-block" ]; then
    check_block_links "$work/interface-block" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../leanin-core/LeanInCore/Model/RuntimeContract.lean" || failed=1
    check_fixed_terms "$work/interface-block" "$real_log" \
      "design documentation" "not a new public API route" \
      "scheduler policy" "cancellation claims" "typed outcomes" "route selection" "lifecycle" \
      "stay in Lean" "no libuv types" "one adapter" "epoll/io_uring/kqueue" || failed=1
    check_interface_no_replacement "$work/interface-block" "$real_log" || failed=1
  fi
  check_interface_anchors "$interface_rel" "$real_log" || failed=1

  # --- docs/primitive-theory.md ------------------------------------------------------
  local primitive_heading="## Lower-layer runtime contract and assumption register"
  section_body "$primitive_rel" "$primitive_heading" "$work/primitive-section" ||
    { printf 'primitive-theory lower-layer section is absent\n' >>"$real_log"; failed=1; }
  if [ -s "$work/primitive-section" ]; then
    check_block_links "$work/primitive-section" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../leanin-core/LeanInCore/Model/RuntimeContract.lean" "decisions.md" || failed=1
    check_fixed_terms "$work/primitive-section" "$real_log" \
      "assumptionRegister" "obligationRegister" \
      "assumptionRegister_nodup" "assumptionRegister_complete" \
      "obligationRegister_nodup" "obligationRegister_complete" \
      "obligationDischarged" "no_obligation_discharged" "undischarged" \
      "AssumptionClass" "assumptionClass" "assumptionClass_counts" \
      "5 platform guarantees" "4 implementation duties" "3 optional adapter choices" \
      "ObligationSpec" "obligationSpec" "ObservableEvent" "ResponsibleLayer" \
      "TraceRefinementCriterion" "traceRefinementCriterion" \
      "obligationSpecs_complete" "obligationSpecs_nonempty" "obligationSpecs_share_criterion" \
      "traceRefinementCriterion_holds" "badTraceRefinementCriterion_rejected" \
      "assumptionPremises" "A1–A7" "liveness claims only" "not semantic evidence" \
      "Missing dependencies" "platformGuarantee" "implementationDuty" "optionalAdapter" \
      "issue #241" "noticeEntriesDisposed" "resolveNotice" "cancelRetireEntry" "registerFreshConsumer" \
      "takeFreshPayload" "FreshAccess" "ReadHistoryAccepted" "cancel-win" "completion-win" \
      "prefix projection" "storage permutation" "RefusalCauseValid" "RefusalTarget" \
      "ChildFreshOrReserved" "per-recipient FIFO head" "completion authority" \
      "TransferBackedAt" "TransferConsumptionUnique" "freeAllowed" "actorMatches" \
      "sorts event-time prefixes" "state-justified refusal" "TeardownQuiescent" \
      "ComposedStep.teardownFinish" "interchangeable-reference backing" "object-lifetime join" \
      "legal teardown replay" "specific backing-credit identity" "storage generation" \
      "H9a" "H9b" "DomainReplay" "non-cancellable" "no native refinement" \
      "Lean/native ABI mapping" "compiler/FFI correspondence" "weak-memory proof" \
      "linearizability proof" "progress/fairness bound" \
      "all eight obligations remain undischarged" || failed=1
    check_fixed_terms "$work/primitive-section" "$real_log" \
      "immediate-release profile" "noOutstandingRequestCredit" "completeReadCredit" \
      "history_credited_settlement_has_release" \
      "history_transfer_free_completion_no_outstanding_credit" \
      "historyMissingReadRelease" "history_missing_read_release_rejected" \
      "historyCreditedCompleteCall" "history_credited_complete_call_rejected" \
      "canonicalAbstractEvents" "HistoryOrderedPrefixes" \
      "history_tie_reversed_call_id_rejected" "history_tie_legal_accepted" \
      "ConcreteCall.visibilityTime" "concreteCallTimingOK" "concretePendingRecordOK" \
      "history_commit_before_invocation_rejected" \
      "history_commit_after_return_rejected" \
      "history_early_commit_late_return_accepted" \
      "history_early_commit_pending_prefix_accepted" \
      "history_pending_uncommitted_close_rejected" \
      "history_pending_uncommitted_submit_rejected" "queueOf rcv = []" \
      "history_refused_take_behind_head_rejected" "listenerBind_agrees" \
      "claimed and reserved child IDs" "capability_bind_admitted_excludes_claimed" \
      "capability_claimed_child_bind_mutant_rejected" \
      "capability_child_claim_bind_controls" "reservation" "readCallCreditOK" \
      "read_pending_submit_invocation_accepted" \
      "read_pending_submit_no_authority" "raw external terminal" \
      "read_call_only_terminal_rejected" "read_substituted_credit_id_rejected" \
      "history_credit_binding_invariant" "history_completion_fixture_prefix_states" \
      "history_accepted_transfer_folds_match_replay" "SharedObservation" \
      "SharedIdentityMatches" "implementation_refines_applicable_domains" \
      "issue #253" || failed=1
    local id
    for id in c11AtomicOrdering c11AtomicLifetime leanRuntimeAbi leanRuntimeGc compilerFfiLayout markMtPublicationDuty externalClassRegistrationDuty finalizerResidualDuty atomicReclamationDuty pthreadBackend eventLoopTransportProfile progressFairnessPremise; do
      grep -Fq -- "$id" "$work/primitive-section" || {
        printf 'primitive-theory section missing assumption id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
    for id in objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary callbackBoundary ioCapabilitySeam leanPolicyBoundary; do
      grep -Fq -- "$id" "$work/primitive-section" || {
        printf 'primitive-theory section missing obligation id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
    local issue
    for issue in 125 188 214 215 216 241 253 258 260; do
      if ! grep -Eq "(#|issues/)${issue}([^0-9]|$)" "$work/primitive-section"; then
        printf 'primitive-theory lower-layer section missing issue reference #%s\n' "$issue" >>"$real_log"
        failed=1
      fi
    done
  fi
  local model_flat
  model_flat="$(tr '\n' ' ' <"$model_rel" | tr -s ' ')"
  local decl
  for decl in \
    "inductive AssumptionClass where" \
    "inductive AssumptionId where" \
    "def assumptionRegister : List AssumptionId :=" \
    "def assumptionClass : AssumptionId → AssumptionClass" \
    "theorem assumptionClass_counts" \
    "inductive ObligationId where" \
    "def obligationRegister : List ObligationId :=" \
    "structure ObligationSpec where" \
    "def obligationSpec (o : ObligationId) : ObligationSpec :=" \
    "inductive ObservableEvent where" \
    "inductive ResponsibleLayer where" \
    "structure TraceRefinementCriterion where" \
    "def traceRefinementCriterion : TraceRefinementCriterion :=" \
    "def assumptionPremises : AssumptionId → List SchedulerAxiomId" \
    "theorem obligationSpecs_complete" \
    "theorem obligationSpecs_share_criterion" \
    "theorem traceRefinementCriterion_holds"; do
    if ! printf '%s\n' "$model_flat" | grep -Fq -- "$decl"; then
      printf 'model register declaration missing: %s\n' "$decl" >>"$real_log"
      failed=1
    fi
  done
  if [ -s "$work/primitive-section" ]; then
    check_fixed_terms "$work/primitive-section" "$real_log" \
      "TransferConsumptionUnique" "concreteConsumptionUnique" \
      "concreteCommittedPayloads" "historyRepeatedPayloadAfterDrain" \
      "history_repeated_payload_after_drain_rejected" \
      "historyFreshPayloadAfterDrain" "history_fresh_payload_after_drain_accepted" \
      "history_accepted_payload_occurrence_unique" "ConcreteCall.keyAuthority" \
      "concreteSettlementAuthorityOK" "foldKeyActions" "concreteKeyEntriesForPrefix" \
      "historyStep_key_fold" "historyCompletionStep_key_fold" \
      "abstractReplay_key_projection" "commonRequiresRead" "commonRequiresChannel" \
      "ReadCommonAgreement" "ChannelTracePrefix" "ChannelObservationAccepted" \
      "ChannelSliceAccepted" "ChannelCommonAgreement" "release 9" "terminal at 8" \
      "storage debt" "cuts at 1, 2, 8 and 9" "implementation_relation_falsifiable" \
      "credited visible submits" "two-sided total read coverage" \
      "channelCut" "channelCutBoundaryOK" "visible through the recorded cut" \
      "visible-through initial segment" "no call straddles the cut" \
      "buffered payload and pending credit" "exact ordered occurrence sequence" \
      "settled twin" "completion settlement identity" \
      "distinct read and channel witnesses" "pure reachability" "non-closed guard" \
      "mismatched completion-event call ID" "reversed tie" \
      "read_common_coverage_exact_once" "CompletionSettlementKey" \
      "common_completion_paired_one_settlement" \
      "read_joined_uncredited_call_agreement_false" \
      "failed singleton" "metadata-summary" "event agreement" \
      "historyEarlyCommitPendingPrefix" \
      "literal time cut before return 5 also omits that later take" \
      "issue #258" "#258" "issue #260" "#260" || failed=1
  fi
  check_fixed_terms "$primitive_rel" "$real_log" \
    "## Native sync core" "## Lane-handoff native cores and wake adapters" \
    "| A1 " "| A2 " "| A3 " "| A4 " "| A5 " "| A6 " "| A7 " || failed=1

  # --- docs/proof-strategy.md --------------------------------------------------------
  extract_block_until_heading "$proof_rel" "**The lower-layer runtime contract adds" "$work/proof-block" ||
    { printf 'proof-strategy D38 paragraph is absent\n' >>"$real_log"; failed=1; }
  if [ -s "$work/proof-block" ]; then
    check_block_links "$work/proof-block" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../leanin-core/LeanInCore/Model/RuntimeContract.lean" || failed=1
    check_fixed_terms "$work/proof-block" "$real_log" \
      "object ownership" "atomic publication" "waiter protocol" "bounded primitives" \
      "close/drain vocabulary" "callback boundary" "I/O capability seam" "Lean policy boundary" \
      "later cleanroom" "not** discharged by this model" "D38" \
      "AssumptionClass" "assumptionClass" "assumptionClass_counts" \
      "12 trusted-base assumptions in three classes" \
      "5 platform guarantees" "4 implementation duties" "3 optional adapter choices" \
      "platformGuarantee" "implementationDuty" "optionalAdapter" \
      "compilerFfiLayout" "eventLoopTransportProfile" "progressFairnessPremise" \
      "liveness premise" "never safety" "assumptionPremises" "A1–A7" \
      "ObligationSpec" "obligationSpec" "TraceRefinementCriterion" "traceRefinementCriterion" \
      "internal stuttering" "real-time order for nonoverlapping calls" "intermediate ownership" \
      "obligationSpecs_complete" "obligationSpecs_nonempty" "obligationSpecs_share_criterion" \
      "traceRefinementCriterion_holds" "badTraceRefinementCriterion_rejected" \
      "not semantic evidence" "issue #241" "is superseded" "reachable accepted input" \
      "capability_success_existentials_reachable" "RefusalCauseValid" "RefusalTarget" \
      "ChildFreshOrReserved" "cancel-win" "completion-win" "prefix projection" "storage permutation" \
      "ReadHistoryAccepted" "noticeEntriesDisposed" "cancelRetireEntry" "takeFreshPayload" \
      "per-recipient FIFO head" "completion authority" "TransferBackedAt" "TransferConsumptionUnique" \
      "result/cutoff" "HistoryEffect.freeAllowed" "sorted event-time prefixes" \
      "state-justified refusal" "H9a projection strengthening" "H9b" "DomainReplay" \
      "interchangeable-reference backing" "object-lifetime join" "teardown replay" \
      "TeardownQuiescent" "specific backing-credit identity" "storage generation" \
      "non-cancellable" "no native refinement" "Lean/native ABI mapping" \
      "compiler/FFI correspondence" "weak-memory proof" "linearizability proof" \
      "progress/fairness bound" "all eight obligations remain undischarged" || failed=1
    check_fixed_terms "$work/proof-block" "$real_log" \
      "immediate-release profile" "noOutstandingRequestCredit" "completeReadCredit" \
      "history_credited_settlement_has_release" \
      "history_transfer_free_completion_no_outstanding_credit" \
      "historyMissingReadRelease" "history_missing_read_release_rejected" \
      "historyCreditedCompleteCall" "history_credited_complete_call_rejected" \
      "canonicalAbstractEvents" "HistoryOrderedPrefixes" \
      "history_tie_reversed_call_id_rejected" "history_tie_legal_accepted" \
      "ConcreteCall.visibilityTime" "concreteCallTimingOK" "concretePendingRecordOK" \
      "history_commit_before_invocation_rejected" \
      "history_commit_after_return_rejected" \
      "history_early_commit_late_return_accepted" \
      "history_early_commit_pending_prefix_accepted" \
      "history_pending_uncommitted_close_rejected" \
      "history_pending_uncommitted_submit_rejected" "queueOf rcv = []" \
      "history_refused_take_behind_head_rejected" "listenerBind_agrees" \
      "claimed and reserved child IDs" "capability_bind_admitted_excludes_claimed" \
      "capability_claimed_child_bind_mutant_rejected" \
      "capability_child_claim_bind_controls" "reservation" "readCallCreditOK" \
      "read_pending_submit_invocation_accepted" \
      "read_pending_submit_no_authority" "raw external terminal" \
      "read_call_only_terminal_rejected" "read_substituted_credit_id_rejected" \
      "history_credit_binding_invariant" "history_completion_fixture_prefix_states" \
      "history_accepted_transfer_folds_match_replay" "SharedObservation" \
      "SharedIdentityMatches" "implementation_refines_applicable_domains" \
      "issue #253" || failed=1
    local id
    for id in c11AtomicOrdering c11AtomicLifetime leanRuntimeAbi leanRuntimeGc compilerFfiLayout markMtPublicationDuty externalClassRegistrationDuty finalizerResidualDuty atomicReclamationDuty pthreadBackend eventLoopTransportProfile progressFairnessPremise; do
      grep -Fq -- "$id" "$work/proof-block" || {
        printf 'proof-strategy D38 paragraph missing assumption id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
    for id in objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary callbackBoundary ioCapabilitySeam leanPolicyBoundary; do
      grep -Fq -- "$id" "$work/proof-block" || {
        printf 'proof-strategy D38 paragraph missing obligation id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
    local issue
    for issue in 125 188 214 215 216 241 253 258 260; do
      if ! grep -Eq "(#|issues/)${issue}([^0-9]|$)" "$work/proof-block"; then
        printf 'proof-strategy D38 block missing issue reference #%s\n' "$issue" >>"$real_log"
        failed=1
      fi
    done
  fi
  check_fixed_terms "$proof_rel" "$real_log" \
    "## 2. The TCB, stated plainly" \
    "**The native sync core adds one bounded trusted row" \
    "**The lane-handoff native cores and wake adapters add one bounded trusted row" \
    "| **The refinement from the proven model to the running Lean code**" \
    "| **P8** | Refinement" \
    "## 4. Recommended proof architecture" || failed=1

  if [ -s "$work/proof-block" ]; then
    check_fixed_terms "$work/proof-block" "$real_log" \
      "TransferConsumptionUnique" "concreteConsumptionUnique" \
      "concreteCommittedPayloads" "historyRepeatedPayloadAfterDrain" \
      "history_repeated_payload_after_drain_rejected" \
      "historyFreshPayloadAfterDrain" "history_fresh_payload_after_drain_accepted" \
      "history_accepted_payload_occurrence_unique" "ConcreteCall.keyAuthority" \
      "concreteSettlementAuthorityOK" "foldKeyActions" "concreteKeyEntriesForPrefix" \
      "historyStep_key_fold" "historyCompletionStep_key_fold" \
      "abstractReplay_key_projection" "commonRequiresRead" "commonRequiresChannel" \
      "ReadCommonAgreement" "ChannelTracePrefix" "ChannelObservationAccepted" \
      "ChannelSliceAccepted" "ChannelCommonAgreement" "release 9" "terminal at 8" \
      "storage debt" "cut agreement at 1, 2, 8 and 9" "implementation_relation_falsifiable" \
      "credited visible submits" "two-sided total read coverage" \
      "channelCut" "channelCutBoundaryOK" "visible through the recorded cut" \
      "visible-through initial segment" "no call straddles the cut" \
      "buffered payload and pending credit" "exact ordered occurrence sequence" \
      "settled twin" "completion settlement identity" \
      "distinct read and channel witnesses" "pure reachability" "non-closed guard" \
      "mismatched completion-event call ID" "reversed tie" \
      "read_common_coverage_exact_once" "CompletionSettlementKey" \
      "common_completion_paired_one_settlement" \
      "read_joined_uncredited_call_agreement_false" \
      "failed singleton" "sharedSpliceBad" \
      "historyWrongRecipient" "SharedDomainsAgree" "metadata-summary" \
      "event agreement" "historyEarlyCommitPendingPrefix" \
      "literal time cut before return 5 also omits that later take" \
      "issue #258" "#258" "issue #260" "#260" || failed=1
  fi

  # --- docs/decisions.md -------------------------------------------------------------
  check_decisions_heading_order "$decisions_rel" "$real_log" || failed=1
  local d38_heading
  d38_heading="$(grep -E '^### D38 ' "$decisions_rel" | head -n 1)"
  [ -n "$d38_heading" ] || { printf 'D38 heading is absent\n' >>"$real_log"; failed=1; }
  awk '
    /^### D38 / { captured = 1 }
    captured && /^### D[0-9]+ / && !/^### D38 / { exit }
    captured && /^## / { exit }
    captured { print }
  ' "$decisions_rel" >"$work/d38-block"
  if [ -s "$work/d38-block" ]; then
    check_block_links "$work/d38-block" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../leanin-core/LeanInCore/Model/RuntimeContract.lean" || failed=1
    check_fixed_terms "$work/d38-block" "$real_log" \
      "Sealean/zigolean" "no scheduler policy" "cancellation claims" "typed outcomes" \
      "route selection" "lifecycle" "no libuv replacement" \
      "libuv is recorded only as one adapter" "no libuv type" \
      "AssumptionClass" "assumptionClass" "assumptionClass_counts" \
      "12 trusted-base assumptions" "5 platform guarantees" "4 implementation duties" \
      "3 optional adapter choices" "platformGuarantee" "implementationDuty" "optionalAdapter" \
      "ObligationSpec" "obligationSpec" "TraceRefinementCriterion" \
      "traceRefinementCriterion" "internal stuttering" "real-time order for nonoverlapping calls" \
      "intermediate ownership" "obligationSpecs_complete" "obligationSpecs_nonempty" \
      "obligationSpecs_share_criterion" "traceRefinementCriterion_holds" \
      "badTraceRefinementCriterion_rejected" "compilerFfiLayout" "eventLoopTransportProfile" \
      "progressFairnessPremise" "liveness premise" "never safety" "assumptionPremises" "A1–A7" \
      "enumerates constructors only" "not semantic evidence" \
      "issue #241" "noticeEntriesDisposed" "resolveNoticeCleanupOk" "cancelRetireEntry" \
      "registerFreshConsumer" "takeFreshPayload" "FreshAccess" "RefusalTarget" "RefusalCauseValid" \
      "ChildFreshOrReserved" "ReadHistoryAccepted" "one ordered replay" "cancel-win" \
      "completion-win" "prefix projection" "storage permutation" "per-recipient FIFO head" \
      "refused sends" "completion authority" "TransferBackedAt" "TransferConsumptionUnique" \
      "freeAllowed" "actorMatches" "sorts event-time prefixes" "state-justified refusal" \
      "H9a" "H9b" "DomainReplay" "interchangeable-reference backing" "object-lifetime join" \
      "legal teardown replay" "TeardownQuiescent" "ComposedStep.teardownFinish" \
      "specific backing-credit identity" "storage-generation binding" "non-cancellable" \
      "no native refinement" "Lean/native ABI mapping" "compiler/FFI correspondence" \
      "weak-memory proof" "linearizability proof" "progress/fairness bound" \
      "all eight obligations remain undischarged" || failed=1
    check_fixed_terms "$work/d38-block" "$real_log" \
      "immediate-release profile" "noOutstandingRequestCredit" "completeReadCredit" \
      "history_credited_settlement_has_release" \
      "history_transfer_free_completion_no_outstanding_credit" \
      "historyMissingReadRelease" "history_missing_read_release_rejected" \
      "historyCreditedCompleteCall" "history_credited_complete_call_rejected" \
      "canonicalAbstractEvents" "HistoryOrderedPrefixes" \
      "history_tie_reversed_call_id_rejected" "history_tie_legal_accepted" \
      "ConcreteCall.visibilityTime" "concreteCallTimingOK" "concretePendingRecordOK" \
      "history_commit_before_invocation_rejected" \
      "history_commit_after_return_rejected" \
      "history_early_commit_late_return_accepted" \
      "history_early_commit_pending_prefix_accepted" \
      "history_pending_uncommitted_close_rejected" \
      "history_pending_uncommitted_submit_rejected" "queueOf rcv = []" \
      "history_refused_take_behind_head_rejected" "listenerBind_agrees" \
      "claimed and reserved child IDs" "capability_bind_admitted_excludes_claimed" \
      "capability_claimed_child_bind_mutant_rejected" \
      "capability_child_claim_bind_controls" "reservation" "readCallCreditOK" \
      "read_pending_submit_invocation_accepted" \
      "read_pending_submit_no_authority" "raw external terminal" \
      "read_call_only_terminal_rejected" "read_substituted_credit_id_rejected" \
      "history_credit_binding_invariant" "history_completion_fixture_prefix_states" \
      "history_accepted_transfer_folds_match_replay" "SharedObservation" \
      "SharedIdentityMatches" "implementation_refines_applicable_domains" \
      "issue #253" || failed=1
    decisions_fallback_phrases_ok "$work/d38-block" "$real_log" || failed=1
    local id
    for id in c11AtomicOrdering c11AtomicLifetime leanRuntimeAbi leanRuntimeGc compilerFfiLayout markMtPublicationDuty externalClassRegistrationDuty finalizerResidualDuty atomicReclamationDuty pthreadBackend eventLoopTransportProfile progressFairnessPremise; do
      grep -Fq -- "$id" "$work/d38-block" || {
        printf 'D38 block missing assumption id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
    for id in objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary callbackBoundary ioCapabilitySeam leanPolicyBoundary; do
      grep -Fq -- "$id" "$work/d38-block" || {
        printf 'D38 block missing obligation id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
    local issue
    for issue in 125 188 214 215 216 241 253 258 260; do
      if ! grep -Eq "(#|issues/)${issue}([^0-9]|$)" "$work/d38-block"; then
        printf 'D38 missing issue reference #%s\n' "$issue" >>"$real_log"
        failed=1
      fi
    done
  fi
  if [ -s "$work/d38-block" ]; then
    check_fixed_terms "$work/d38-block" "$real_log" \
      "TransferConsumptionUnique" "concreteConsumptionUnique" \
      "concreteCommittedPayloads" "historyRepeatedPayloadAfterDrain" \
      "history_repeated_payload_after_drain_rejected" \
      "historyFreshPayloadAfterDrain" "history_fresh_payload_after_drain_accepted" \
      "history_accepted_payload_occurrence_unique" "ConcreteCall.keyAuthority" \
      "concreteSettlementAuthorityOK" "foldKeyActions" "concreteKeyEntriesForPrefix" \
      "historyStep_key_fold" "historyCompletionStep_key_fold" \
      "abstractReplay_key_projection" "commonRequiresRead" "commonRequiresChannel" \
      "ReadCommonAgreement" "ChannelTracePrefix" "ChannelObservationAccepted" \
      "ChannelSliceAccepted" "ChannelCommonAgreement" "release 9" "terminal at 8" \
      "storage debt" "cut agreement at 1, 2, 8 and 9" "implementation_relation_falsifiable" \
      "four conjuncts" "credited visible submits" "two-sided total read coverage" \
      "channelCut" "channelCutBoundaryOK" "visible through the recorded cut" \
      "visible-through initial segment" "no call straddles the cut" \
      "buffered payload and pending credit" "exact ordered occurrence sequence" \
      "settled twin" "completion settlement identity" \
      "distinct read and channel witnesses" "pure reachability" "non-closed guard" \
      "mismatched completion-event call ID" "reversed tie" \
      "read_common_coverage_exact_once" "CompletionSettlementKey" \
      "common_completion_paired_one_settlement" \
      "read_joined_uncredited_call_agreement_false" \
      "failed singleton" "sharedSpliceBad" \
      "historyWrongRecipient" "SharedDomainsAgree" "metadata-summary" \
      "event agreement" "historyEarlyCommitPendingPrefix" \
      "literal time cut before return 5 also omits that later take" \
      "issue #258" "#258" "issue #260" "#260" || failed=1
  fi
  check_glossary_rows "$glossary_rel" "$work/glossary-check" "$real_log" || failed=1
  decisions_fallback_phrases_ok "$decisions_rel" "$real_log" || failed=1
  check_decisions_open_last_entry "$decisions_rel" "$real_log" || failed=1
  local last_dxx=""
  last_dxx="$(decisions_last_dxx_before_open "$decisions_rel")" || last_dxx=""

  [ "$failed" -eq 0 ] || assertion_failed "linked-document relations failed" "$(cat "$real_log")"
  printf 'll3|role=positive-control|interfaceLink=resolved|interfaceNoReplacement=accepted|primitiveLink=resolved|proofLink=resolved|decisionsD38=present|decisionsD39=present|decisionsLastDxx=D%s|decisionsFallbackPhrases=corrected|done=1\n' "$last_dxx"

  # Same-run controls: valid copy accepted; broken relative link rejected; missing heading rejected.
  cp "$interface_rel" "$work/valid-interface.md" || setup_error "cannot copy interface for control"
  : >"$work/control.log"
  extract_paragraph "$work/valid-interface.md" "**Lower-layer runtime contract.**" "$work/valid-block" ||
    setup_error "LL3 valid control paragraph extraction failed"
  if ! check_block_links "$work/valid-block" "$repo_root/docs" "$work/control.log" \
    "design/13-runtime-contract.md" "../leanin-core/LeanInCore/Model/RuntimeContract.lean"; then
    setup_error "LL3 valid link control was not accepted" "$(cat "$work/control.log")"
  fi
  printf 'll3|role=detector-control|case=valid-copy|accepted=1|done=1\n'

  cp "$work/valid-block" "$work/broken-block"
  printf '\n[broken contract](missing-runtime-contract.md)\n' >>"$work/broken-block"
  : >"$work/broken.log"
  if check_block_links "$work/broken-block" "$repo_root/docs" "$work/broken.log" >/dev/null 2>&1; then
    setup_error "LL3 broken relative-link control was not rejected"
  fi
  printf 'll3|role=detector-control|case=broken-relative-link|rejected=1|done=1\n'

  grep -v '^### Awaitability table$' "$interface_rel" >"$work/missing-heading.md" ||
    setup_error "LL3 missing-heading control copy failed"
  : >"$work/missing-heading.log"
  if check_interface_anchors "$work/missing-heading.md" "$work/missing-heading.log"; then
    setup_error "LL3 missing-heading control was not rejected"
  fi
  printf 'll3|role=detector-control|case=missing-heading|rejected=1|done=1\n'

  # Same-run controls for the interface no-replacement relation.
  cat >"$work/interface-positive.md" <<'EOF'
**Lower-layer runtime contract.** This contract makes no libuv replacement claim, and it replaces libuv with its own implementation.
EOF
  : >"$work/interface-positive.log"
  if check_interface_no_replacement "$work/interface-positive.md" "$work/interface-positive.log"; then
    setup_error "LL3 positive replacement-claim control was not rejected" "$(cat "$work/interface-positive.log")"
  fi
  printf 'll3|role=detector-control|case=positive-replacement-claim|rejected=1|done=1\n'

  cat >"$work/interface-corrected.md" <<'EOF'
**Lower-layer runtime contract.** This contract makes no libuv replacement claim and keeps libuv as one adapter with no libuv types in the seam.
EOF
  : >"$work/interface-corrected.log"
  if ! check_interface_no_replacement "$work/interface-corrected.md" "$work/interface-corrected.log"; then
    setup_error "LL3 corrected no-replacement control was not accepted" "$(cat "$work/interface-corrected.log")"
  fi
  printf 'll3|role=detector-control|case=no-replacement-claim|accepted=1|done=1\n'

  cat >"$work/interface-missing-negative.md" <<'EOF'
**Lower-layer runtime contract.** This contract describes libuv as one adapter with no libuv types in the seam.
EOF
  : >"$work/interface-missing-negative.log"
  if check_interface_no_replacement "$work/interface-missing-negative.md" "$work/interface-missing-negative.log"; then
    setup_error "LL3 missing no-replacement statement control was not rejected" "$(cat "$work/interface-missing-negative.log")"
  fi
  printf 'll3|role=detector-control|case=missing-no-replacement-claim|rejected=1|done=1\n'

  # Same-run controls for the decisions fallback-phrase relation.
  cp "$decisions_rel" "$work/old-phrase.md" || setup_error "cannot copy decisions for control"
  printf '\n%s\n' "targeted wake with shared fallback/refusal" >>"$work/old-phrase.md"
  : >"$work/old-phrase.log"
  if decisions_fallback_phrases_ok "$work/old-phrase.md" "$work/old-phrase.log"; then
    setup_error "LL3 old-fallback-phrase control was not rejected" "$(cat "$work/old-phrase.log")"
  fi
  printf 'll3|role=detector-control|case=old-fallback-phrase|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/corrected-phrase.md" || setup_error "cannot copy decisions for correction control"
  : >"$work/corrected-phrase.log"
  if ! decisions_fallback_phrases_ok "$work/corrected-phrase.md" "$work/corrected-phrase.log"; then
    setup_error "LL3 corrected-fallback-phrase control was not accepted" "$(cat "$work/corrected-phrase.log")"
  fi
  printf 'll3|role=detector-control|case=corrected-fallback-phrase|accepted=1|done=1\n'

  perl -0777 -pe 's{\Qtargeted wake with per-route fallback/refusal (strict owner routes never shared fallback)\E}{}g' "$decisions_rel" >"$work/missing-corrected-phrase.md" ||
    setup_error "cannot copy decisions for missing-corrected-phrase control"
  if cmp -s "$decisions_rel" "$work/missing-corrected-phrase.md"; then
    setup_error "LL3 missing-corrected-phrase control did not remove the corrected phrase"
  fi
  : >"$work/missing-corrected-phrase.log"
  if decisions_fallback_phrases_ok "$work/missing-corrected-phrase.md" "$work/missing-corrected-phrase.log"; then
    setup_error "LL3 missing-corrected-phrase control was not rejected" "$(cat "$work/missing-corrected-phrase.log")"
  fi
  printf 'll3|role=detector-control|case=missing-corrected-fallback-phrase|rejected=1|done=1\n'

  # Same-run control for the new categorized-register term relation: a valid copy is accepted and
  # a copy missing a new trusted-base class term is rejected by the same fixed-term checker.
  cp "$decisions_rel" "$work/valid-register.md" || setup_error "cannot copy decisions for register control"
  : >"$work/valid-register.log"
  if ! check_fixed_terms "$work/valid-register.md" "$work/valid-register.log" \
    "AssumptionClass" "assumptionClass_counts" "platformGuarantee" "implementationDuty" \
    "optionalAdapter" "ObligationSpec" "TraceRefinementCriterion" "compilerFfiLayout"; then
    setup_error "LL3 valid categorized-register control was not accepted" "$(cat "$work/valid-register.log")"
  fi
  printf 'll3|role=detector-control|case=valid-categorized-register|accepted=1|done=1\n'

  if ! perl -0777 -pe 's/platformGuarantee/platform_class_removed/g' "$decisions_rel" >"$work/missing-register-term.md"; then
    setup_error "cannot write missing-register-term control copy"
  fi
  if cmp -s "$decisions_rel" "$work/missing-register-term.md"; then
    setup_error "LL3 missing-register-term control did not change the class term"
  fi
  : >"$work/missing-register-term.log"
  if check_fixed_terms "$work/missing-register-term.md" "$work/missing-register-term.log" \
    "AssumptionClass" "platformGuarantee" "implementationDuty" "optionalAdapter"; then
    setup_error "LL3 missing-register-term control was not rejected" "$(cat "$work/missing-register-term.log")"
  fi
  printf 'll3|role=detector-control|case=missing-categorized-register-term|rejected=1|done=1\n'

  # Same-run controls for the decisions heading order and Open last-entry relation.
  cp "$decisions_rel" "$work/missing-d38-heading.md" || setup_error "cannot copy decisions for missing-d38-heading control"
  grep -v '^### D38 ' "$work/missing-d38-heading.md" >"$work/missing-d38-heading.tmp" ||
    setup_error "LL3 missing-d38-heading control copy failed"
  mv "$work/missing-d38-heading.tmp" "$work/missing-d38-heading.md" ||
    setup_error "cannot update missing-d38-heading control copy"
  if cmp -s "$decisions_rel" "$work/missing-d38-heading.md"; then
    setup_error "LL3 missing-d38-heading control did not remove the D38 heading"
  fi
  : >"$work/missing-d38-heading.log"
  if check_decisions_heading_order "$work/missing-d38-heading.md" "$work/missing-d38-heading.log"; then
    setup_error "LL3 missing-d38-heading control was not rejected" "$(cat "$work/missing-d38-heading.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d38-heading|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/missing-d43-heading.md" || setup_error "cannot copy decisions for missing-d43-heading control"
  grep -v '^### D43 ' "$work/missing-d43-heading.md" >"$work/missing-d43-heading.tmp" ||
    setup_error "LL3 missing-d43-heading control copy failed"
  mv "$work/missing-d43-heading.tmp" "$work/missing-d43-heading.md" ||
    setup_error "cannot update missing-d43-heading control copy"
  if cmp -s "$decisions_rel" "$work/missing-d43-heading.md"; then
    setup_error "LL3 missing-d43-heading control did not remove the D43 heading"
  fi
  : >"$work/missing-d43-heading.log"
  if check_decisions_heading_order "$work/missing-d43-heading.md" "$work/missing-d43-heading.log"; then
    setup_error "LL3 missing-d43-heading control was not rejected by heading order" "$(cat "$work/missing-d43-heading.log")"
  fi
  : >"$work/missing-d43-heading-open.log"
  if check_decisions_open_last_entry "$work/missing-d43-heading.md" "$work/missing-d43-heading-open.log"; then
    setup_error "LL3 missing-d43-heading control was not rejected by Open last entry" "$(cat "$work/missing-d43-heading-open.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d43-heading|rejected=1|done=1\n'

  awk '
    /^## Open$/ && !inserted { print "### D44 - Synthetic"; print ""; inserted = 1 }
    { print }
  ' "$decisions_rel" >"$work/later-dxx-before-open.md" ||
    setup_error "LL3 later-dxx-before-open control copy failed"
  if cmp -s "$decisions_rel" "$work/later-dxx-before-open.md"; then
    setup_error "LL3 later-dxx-before-open control did not insert the synthetic later heading"
  fi
  : >"$work/later-dxx-before-open.log"
  if check_decisions_heading_order "$work/later-dxx-before-open.md" "$work/later-dxx-before-open.log"; then
    setup_error "LL3 later-dxx-before-open control was not rejected by heading order" "$(cat "$work/later-dxx-before-open.log")"
  fi
  : >"$work/later-dxx-before-open-open.log"
  if check_decisions_open_last_entry "$work/later-dxx-before-open.md" "$work/later-dxx-before-open-open.log"; then
    setup_error "LL3 later-dxx-before-open control was not rejected by Open last entry" "$(cat "$work/later-dxx-before-open-open.log")"
  fi
  printf 'll3|role=detector-control|case=later-dxx-before-open|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/open-last-entry-changed.md" ||
    setup_error "cannot copy decisions for open-last-entry-changed control"
  sed "s/D43 is this register's last entry/D40 is this register's last entry/" \
    "$work/open-last-entry-changed.md" >"$work/open-last-entry-changed.tmp" ||
    setup_error "LL3 open-last-entry-changed control copy failed"
  mv "$work/open-last-entry-changed.tmp" "$work/open-last-entry-changed.md" ||
    setup_error "cannot update open-last-entry-changed control copy"
  if cmp -s "$decisions_rel" "$work/open-last-entry-changed.md"; then
    setup_error "LL3 open-last-entry-changed control did not change the Open last-entry literal"
  fi
  : >"$work/open-last-entry-changed.log"
  if check_decisions_open_last_entry "$work/open-last-entry-changed.md" "$work/open-last-entry-changed.log"; then
    setup_error "LL3 open-last-entry-changed control was not rejected" "$(cat "$work/open-last-entry-changed.log")"
  fi
  printf 'll3|role=detector-control|case=open-last-entry-changed|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/valid-decisions-copy.md" ||
    setup_error "cannot copy decisions for valid-decisions-copy control"
  if ! cmp -s "$decisions_rel" "$work/valid-decisions-copy.md"; then
    setup_error "LL3 valid-decisions-copy control does not match the decisions document"
  fi
  : >"$work/valid-decisions-copy.log"
  if ! check_decisions_heading_order "$work/valid-decisions-copy.md" "$work/valid-decisions-copy.log"; then
    setup_error "LL3 valid-decisions-copy control was not accepted by heading order" "$(cat "$work/valid-decisions-copy.log")"
  fi
  : >"$work/valid-decisions-copy-open.log"
  if ! check_decisions_open_last_entry "$work/valid-decisions-copy.md" "$work/valid-decisions-copy-open.log"; then
    setup_error "LL3 valid-decisions-copy control was not accepted by Open last entry" "$(cat "$work/valid-decisions-copy-open.log")"
  fi
  printf 'll3|role=detector-control|case=valid-decisions-copy|accepted=1|done=1\n'

  # Same-run controls for the glossary row relation: a valid copy is accepted and a copy
  # removing one issue #241 required term is rejected by the same row matcher.
  mkdir -p "$work/glossary-real" || setup_error "cannot create glossary control directory"
  : >"$work/glossary-real.log"
  if ! check_glossary_rows "$glossary_rel" "$work/glossary-real" "$work/glossary-real.log"; then
    setup_error "LL3 valid glossary-row control was not accepted" "$(cat "$work/glossary-real.log")"
  fi
  printf 'll3|role=detector-control|case=valid-glossary-rows|accepted=1|done=1\n'

  if ! perl -0777 -pe 's/\QnoticeEntriesDisposed\E/noticeEntriesRemoved/g' "$glossary_rel" >"$work/glossary-missing-term.md"; then
    setup_error "cannot write missing-glossary-term control copy"
  fi
  if cmp -s "$glossary_rel" "$work/glossary-missing-term.md"; then
    setup_error "LL3 missing-glossary-term control did not change the glossary row"
  fi
  mkdir -p "$work/glossary-neg" || setup_error "cannot create glossary negative-control directory"
  : >"$work/glossary-neg.log"
  if check_glossary_rows "$work/glossary-missing-term.md" "$work/glossary-neg" "$work/glossary-neg.log"; then
    setup_error "LL3 missing-glossary-term control was not rejected" "$(cat "$work/glossary-neg.log")"
  fi
  printf 'll3|role=detector-control|case=missing-glossary-term|rejected=1|done=1\n'

  # Negative control for a new issue #253 glossary term: removing creditBindingInvariant is rejected.
  if ! perl -0777 -pe 's/\QcreditBindingInvariant\E/creditBindingRemoved/g' "$glossary_rel" >"$work/glossary-missing-253-term.md"; then
    setup_error "cannot write missing-glossary-253-term control copy"
  fi
  if cmp -s "$glossary_rel" "$work/glossary-missing-253-term.md"; then
    setup_error "LL3 missing-glossary-253-term control did not change the glossary row"
  fi
  mkdir -p "$work/glossary-neg-253" || setup_error "cannot create glossary issue #253 negative-control directory"
  : >"$work/glossary-neg-253.log"
  if check_glossary_rows "$work/glossary-missing-253-term.md" "$work/glossary-neg-253" "$work/glossary-neg-253.log"; then
    setup_error "LL3 missing-glossary-issue-253-term control was not rejected" "$(cat "$work/glossary-neg-253.log")"
  fi
  printf 'll3|role=detector-control|case=missing-glossary-issue-253-term|rejected=1|done=1\n'

  # Same-run control for an issue #241 D38 term: a copy missing RefusalTarget is rejected.
  if ! perl -0777 -pe 's/\QRefusalTarget\E/RefusalCauseRemoved/g' "$decisions_rel" >"$work/d38-missing-term.md"; then
    setup_error "cannot write d38-missing-term control copy"
  fi
  if cmp -s "$decisions_rel" "$work/d38-missing-term.md"; then
    setup_error "LL3 d38-missing-term control did not change the D38 block"
  fi
  awk '
    /^### D38 / { captured = 1 }
    captured && /^### D[0-9]+ / && !/^### D38 / { exit }
    captured && /^## / { exit }
    captured { print }
  ' "$work/d38-missing-term.md" >"$work/d38-missing-term.block" ||
    setup_error "LL3 d38-missing-term block extraction failed"
  : >"$work/d38-missing-term.log"
  if check_fixed_terms "$work/d38-missing-term.block" "$work/d38-missing-term.log" \
    "RefusalTarget" "RefusalCauseValid" "ReadHistoryAccepted" "H9b"; then
    setup_error "LL3 d38-missing-term control was not rejected" "$(cat "$work/d38-missing-term.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d38-issue-241-term|rejected=1|done=1\n'

  # Same-run control for an issue #253 D38 term: a copy missing SharedObservation is rejected.
  if ! perl -0777 -pe 's/\QSharedObservation\E/ObservationSharedRemoved/g' "$decisions_rel" >"$work/d38-missing-253-term.md"; then
    setup_error "cannot write d38-missing-253-term control copy"
  fi
  if cmp -s "$decisions_rel" "$work/d38-missing-253-term.md"; then
    setup_error "LL3 d38-missing-253-term control did not change the D38 block"
  fi
  awk '
    /^### D38 / { captured = 1 }
    captured && /^### D[0-9]+ / && !/^### D38 / { exit }
    captured && /^## / { exit }
    captured { print }
  ' "$work/d38-missing-253-term.md" >"$work/d38-missing-253-term.block" ||
    setup_error "LL3 d38-missing-253-term block extraction failed"
  : >"$work/d38-missing-253-term.log"
  if check_fixed_terms "$work/d38-missing-253-term.block" "$work/d38-missing-253-term.log" \
    "SharedObservation" "SharedIdentityMatches" "history_credit_binding_invariant" "issue #253"; then
    setup_error "LL3 d38-missing-253-term control was not rejected" "$(cat "$work/d38-missing-253-term.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d38-issue-253-term|rejected=1|done=1\n'

  # Same-run control for an issue #258 D38 term: a copy missing historyRepeatedPayloadAfterDrain is rejected.
  if ! perl -0777 -pe 's/\QhistoryRepeatedPayloadAfterDrain\E/PayloadRepeatRemoved/g' "$decisions_rel" >"$work/d38-missing-258-term.md"; then
    setup_error "cannot write d38-missing-258-term control copy"
  fi
  if cmp -s "$decisions_rel" "$work/d38-missing-258-term.md"; then
    setup_error "LL3 d38-missing-258-term control did not change the D38 block"
  fi
  awk '
    /^### D38 / { captured = 1 }
    captured && /^### D[0-9]+ / && !/^### D38 / { exit }
    captured && /^## / { exit }
    captured { print }
  ' "$work/d38-missing-258-term.md" >"$work/d38-missing-258-term.block" ||
    setup_error "LL3 d38-missing-258-term block extraction failed"
  : >"$work/d38-missing-258-term.log"
  if check_fixed_terms "$work/d38-missing-258-term.block" "$work/d38-missing-258-term.log" \
    "historyRepeatedPayloadAfterDrain" "historyFreshPayloadAfterDrain" \
    "keyAuthority" "commonRequiresRead" "issue #258"; then
    setup_error "LL3 d38-missing-258-term control was not rejected" "$(cat "$work/d38-missing-258-term.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d38-issue-258-term|rejected=1|done=1\n'

  # Same-run control for an issue #260 glossary term: removing credited visible submits is rejected.
  if ! perl -0777 -pe 's/\Qcredited visible submits\E/credited_visible_submits_removed/g' "$glossary_rel" >"$work/glossary-missing-260-term.md"; then
    setup_error "cannot write missing-glossary-260-term control copy"
  fi
  if cmp -s "$glossary_rel" "$work/glossary-missing-260-term.md"; then
    setup_error "LL3 missing-glossary-260-term control did not change the glossary row"
  fi
  mkdir -p "$work/glossary-neg-260" || setup_error "cannot create glossary issue #260 negative-control directory"
  : >"$work/glossary-neg-260.log"
  if check_glossary_rows "$work/glossary-missing-260-term.md" "$work/glossary-neg-260" "$work/glossary-neg-260.log"; then
    setup_error "LL3 missing-glossary-issue-260-term control was not rejected" "$(cat "$work/glossary-neg-260.log")"
  fi
  printf 'll3|role=detector-control|case=missing-glossary-issue-260-term|rejected=1|done=1\n'

  # Same-run control for an issue #260 D38 term: a copy missing channelCut is rejected.
  if ! perl -0777 -pe 's/\QchannelCut\E/channelCutRemoved/g' "$decisions_rel" >"$work/d38-missing-260-term.md"; then
    setup_error "cannot write d38-missing-260-term control copy"
  fi
  if cmp -s "$decisions_rel" "$work/d38-missing-260-term.md"; then
    setup_error "LL3 d38-missing-260-term control did not change the D38 block"
  fi
  awk '
    /^### D38 / { captured = 1 }
    captured && /^### D[0-9]+ / && !/^### D38 / { exit }
    captured && /^## / { exit }
    captured { print }
  ' "$work/d38-missing-260-term.md" >"$work/d38-missing-260-term.block" ||
    setup_error "LL3 d38-missing-260-term block extraction failed"
  : >"$work/d38-missing-260-term.log"
  if check_fixed_terms "$work/d38-missing-260-term.block" "$work/d38-missing-260-term.log" \
    "channelCut" "channelCutBoundaryOK" "credited visible submits" "issue #260"; then
    setup_error "LL3 d38-missing-260-term control was not rejected" "$(cat "$work/d38-missing-260-term.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d38-issue-260-term|rejected=1|done=1\n'
  printf 'lower-layer-contract: LL3 assertions hold\n'
}

# =====================================================================================================
# LL4 — Lean model builds, required declarations and behavior hold, axiom audit is built-in only
# =====================================================================================================

audit_record() {
  # audit_record <log> <printed-name> <out-axioms> — 0 parsed, 2 absent/malformed.
  local log="$1" name="$2" out="$3"
  local matches count chunk inner
  matches="$(grep -F -- "'$name'" "$log" || true)"
  [ -n "$matches" ] || return 2
  count="$(printf '%s\n' "$matches" | grep -F -c -- "'$name'" || true)"
  [ "$count" -eq 1 ] || return 2
  chunk="$(awk -v pat="'$name'" '
    index($0, pat) { show = 1 }
    show { print }
    show && (/\]/ || /does not depend on any axioms/) { exit }
  ' "$log")"
  chunk="$(printf '%s' "$chunk" | tr '\n' ' ' | tr -s ' ')"
  if [[ "$chunk" == *"does not depend on any axioms"* ]]; then
    : >"$out"
    return 0
  fi
  if [[ "$chunk" =~ depends\ on\ axioms:\ \[([^]]*)\] ]]; then
    inner="${BASH_REMATCH[1]}"
    printf '%s' "$inner" >"$out"
    return 0
  fi
  return 2
}

audit_allowed() {
  # audit_allowed <axioms-file> <bad-out> — 0 all built-ins, 1 non-built-in present.
  local file="$1" bad="$2" content raw ax
  : >"$bad"
  content="$(cat "$file")"
  [ -n "$content" ] || return 0
  local -a axs=()
  IFS=',' read -r -a axs <<<"$content"
  for raw in "${axs[@]}"; do
    ax="$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [ -n "$ax" ] || continue
    case "$ax" in
    propext | Classical.choice | Quot.sound) ;;
    *) printf '%s\n' "$ax" >>"$bad" ;;
    esac
  done
  [ ! -s "$bad" ]
}

run_ll4() {
  require_file "$model_rel" "$model_rel"
  require_file "$proof_model_rel" "$proof_model_rel"
  local work="$tmp/ll4"
  mkdir -p "$work" || setup_error "cannot create LL4 scratch directory"

  # Focused builds of the abstract and concrete model modules under the pinned toolchain.
  local build_rc=0
  (cd leanin-core && timeout "$build_watchdog" lake build LeanInCore.Model.RuntimeContract) >"$work/build.log" 2>&1
  build_rc=$?
  if [ "$build_rc" -eq 124 ]; then
    setup_error "lake build LeanInCore.Model.RuntimeContract exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$build_rc" -eq 0 ] ||
    setup_error "lake build LeanInCore.Model.RuntimeContract failed (exit $build_rc)" "$(tail -n 40 "$work/build.log")"
  printf 'll4|role=build|target=LeanInCore.Model.RuntimeContract|exit=%s|done=1\n' "$build_rc"
  local proof_build_rc=0
  (cd leanin-core-proofs && timeout "$build_watchdog" lake build LeanInCoreProofs.Model.SyncCoreConcrete) >"$work/proof-build.log" 2>&1
  proof_build_rc=$?
  if [ "$proof_build_rc" -eq 124 ]; then
    setup_error "lake build LeanInCoreProofs.Model.SyncCoreConcrete exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$proof_build_rc" -eq 0 ] ||
    setup_error "lake build LeanInCoreProofs.Model.SyncCoreConcrete failed (exit $proof_build_rc)" "$(tail -n 40 "$work/proof-build.log")"
  printf 'll4|role=build|target=LeanInCoreProofs.Model.SyncCoreConcrete|exit=%s|done=1\n' "$proof_build_rc"

  # Source detector over stripped Lean code.
  strip_lean_comments "$model_rel" "$work/model.stripped"
  strip_lean_comments "$proof_model_rel" "$work/proof-model.stripped"
  local sorry_ax_ffi_io_libuv
  sorry_ax_ffi_io_libuv="$(grep -En '(^|[^[:alnum:]_])sorry([^[:alnum:]_]|$)|(^|[^[:alnum:]_])axiom[[:space:]]+[[:alnum:]_]|@\[extern|(^|[^[:alnum:]_])FFI([^[:alnum:]_]|$)|(^|[^[:alnum:]_])IO([^[:alnum:]_]|$)|libuv|(^|[^[:alnum:]_])uv_[[:alnum:]_]+' "$work/model.stripped" "$work/proof-model.stripped" || true)"
  if [ -n "$sorry_ax_ffi_io_libuv" ]; then
    assertion_failed "model source contains a forbidden token (sorry/axiom/@[extern]/FFI/IO/libuv/uv_)" "$sorry_ax_ffi_io_libuv"
  fi

  # Affirmative source-detector controls: @[extern] in the core native seam and sorry in a synthetic file.
  require_file "leanin-core/LeanInCore/Native/SyncCore.lean" "leanin-core/LeanInCore/Native/SyncCore.lean"
  strip_lean_comments "leanin-core/LeanInCore/Native/SyncCore.lean" "$work/sync.stripped"
  local sync_extern control_sorry
  sync_extern="$(grep -cF -- '@[extern' "$work/sync.stripped" || true)"
  [ "$sync_extern" -gt 0 ] ||
    setup_error "source detector failed to find @[extern] in leanin-core/LeanInCore/Native/SyncCore.lean"
  printf 'theorem syntheticSorry : True := by sorry\n' >"$work/synthetic-sorry.lean"
  strip_lean_comments "$work/synthetic-sorry.lean" "$work/synthetic-sorry.stripped"
  control_sorry="$(grep -Ec '(^|[^[:alnum:]_])sorry([^[:alnum:]_]|$)' "$work/synthetic-sorry.stripped" || true)"
  [ "$control_sorry" -gt 0 ] ||
    setup_error "source detector failed to find sorry in a synthetic file"
  printf 'll4|role=detector-control|case=source-forbidden-tokens|externControl=%s|sorryControl=%s|done=1\n' "$sync_extern" "$control_sorry"

  # Required vocabulary and declarations.
  local -a vocab=(
    PayloadId OwnerId WaiterId NoticeId Generation RequestId TokenId
    CommitRefusal CommitOutcome NotifyOutcome LegacyOfferTag LegacyInference
    RingState RingOp RingStep RingObservation RingReachable
    ResolutionOutcome WakeProtoWaiter DetachedWaiter NoticeStatus WakeNotice
    WakeProtoState WakeProtoOp WakeProtoStep WakeProtoInv WakeProtoReachable
    SpscArmState ArmOp ArmStep ArmReachable
    RefKind ObjState ObjOp ObjStep ObjInv ObjReachable
    HandoffOutcome HandoffResult HandoffStep HandoffInv
    badBorrowedRefusalDrop badOwnedAcceptDoubleStore
    SlotState SlotTable SlotOp SlotStep SlotInv SlotReachable
    WaiterPhase Waiter RoutePolicy WakeState WakeOp WakeStep
    WakeState.NoLostWake WakeState.StrictNoFallback WakeState.refuseOwnerWithFallback WakeInv WakeReachable
    OfferOutcome TakeOutcome QueueState QueueInv QueueReachable QueueTakeResult queueCreate queueOfCapacity
    QueueState.takeItem QueueState.mutateDrainOrder QueueState.mutateDrainIdentity
    SemState SemInv SemReachable SemState.outstanding
    AcquisitionId MutexRight MutexState MutexInv MutexReachable
    TakeOutcome.refusal? RefusalDisposition ResourceState ResourceReachable
    ResourceState.repeatOffers ResourceState.repeatTakes ResourceState.closeResource
    ClosePhase RefusalClass Outcome DrainResult MailboxState MailboxInv MailboxReachable
    MailboxOp MailboxStep MailboxTrace MailboxState.publicTakeOutcome MailboxState.takePublic
    MailboxState.reopenMutant
    Boundary OperationSpec OperationSpec.NativeLockSafe OperationSpec.FastPath
    spscOfferFast spscTakeFast mpscCoordinatorLocked badLockedLean
    ThreadingState ThreadOp ThreadStep ThreadingInv ThreadReachable
    CapabilitySeam CapabilityKind capabilityRegister
    IoPhase IoHandleState IoOp IoStep IoInv IoReachable
    AssumptionId assumptionRegister ObligationId obligationRegister obligationDischarged
    AssumptionClass AssumptionClass.platformGuarantee AssumptionClass.implementationDuty
    AssumptionClass.optionalAdapter assumptionClass SchedulerAxiomId schedulerAxiomRegister
    assumptionPremises PolicyBoundaryState PolicyBoundaryOp PolicyBoundaryStep PolicyBoundaryInv
    PolicyBoundaryReachable policyBoundaryInitial policyBoundaryTakeoverMutant
    ResponsibleLayer ObservableEvent TraceRefinementCriterion traceRefinementCriterion
    TraceRefinementCriterion.Valid badTraceRefinementCriterion ObligationSpec
    obligationProposition obligationAssumptions obligationObservableEvents
    obligationResponsibleLayer obligationSpec
    CreditId CreditAction CreditTarget Credit CreditLedger CreditLedgerInv CreditOp CreditStep
    CreditLedgerReachable ArgumentRole AdmissionResult PreMarkPolicy argumentCreditAction preMarkPolicy
    DetachedBatch ComposedOwnership ComposedOp ComposedStep ComposedReachable ComposedInv
    Effect OperationSpec.effectsAllowedWhileLocked OperationSpec.effectsAllowedOnFastPath
    OperationSpec.callbackContextSafe
    badFastInvokesLean badFastHeldLock badFastDrops badFastTakesLock badFastAllocates
    badFastControlCell badFastForeignCallback badFastDropEffect
    ChannelWaiter ChannelNoticeKind ChannelNotice ChannelState ChannelOp ChannelStep ChannelReachable
    HandleId TimerId RequestKey TimerKey IoTerminalKind IoRequestStatus IoHandleEntry IoRequestEntry
    IoReadinessEntry IoTimerEntry IoSeamState ioSeamInitial SeamEvent SeamOutcome
    SeamOutcome.WellFormed IoSeamStep IoSeamInv IoSeamReachable IoCountProjection CapabilityLaw
    writeSuffix referenceSeam wrongRefusalAdapter ioSampleHandle ioSampleGen
    ioSampleTok ioKey1 ioKey2 ioReachableSample ioS1 ioS2 ioS3 ioS4 ioS5 ioS6 ioS7 ioS8 ioS9
    ioS10 ioS11 ioS12 referenceSeam_lawful
    RefusalTarget RefusalCauseValid IoSeamState.handlePhaseAtGen
    IoSeamState.handleClosedOrClosingAnyGen IoSeamState.hasDuplicateHandleId
    IoSeamState.reservedChildren IoSeamState.ChildFreshOrReserved
    zeroDurationTimerSeam alwaysClosedCancelSeam unreachableSuccessSeam
    ignoredReadHandleSeam ignoredCancelTokenSeam
    ChannelTrace ChannelSliceAccepted ChannelInv ChannelState.RunnableAttempt channelRun? channelRunStop
    channelSliceGoodOps channelSliceSwappedOps channelSliceStaleNoticeOps
    channelSlicePreunlockOps channelSliceRepeatedBulkOps channelSliceLiveOwnerOps
    channelSliceStopBeforeCommitOps channelSliceGoodTerminal channelSliceSwappedTerminal
    channelSliceLiveTerminal channelSliceStopBeforeCommitTerminal
    ChannelState.noticeEntriesDisposed ChannelState.noticeAllDisposed
    ChannelState.resolveNoticeEntries ChannelState.resolveNoticeCleanupOk
    ChannelState.freshAccessBool ChannelState.FreshAccess
    channelSliceFreshReceiveOps channelSliceMixedBulkOps channelSliceMixedCancelRetireOps
    ringABStart ringABEnd
    historyGood historyGoodAbstract historyWrongRecipient historyReorderedNonoverlap
    historyDuplicateCompletion historyMismatchedCompletion historyWrongCredit
    historyReversedFifo historyInventoryClose historySubmitAfterClose historyRefusalEffectful
    historyRefusedSend historyRefusedSendAbstract historyRefusedSendOpen
    historyFifoHeadSkipped historyRefusedSendBacking historyDuplicateTerminalAcrossForms
    historyCompletionTransferAccepted historyCompletionTransferAcceptedAbstract
    historyCompletionFutureTransfer historyCompletionDoubleConsume historyCloseCompletedResult
    historyAgreeingTerminalForms historyAgreeingTerminalFormsAbstract
    historyRefusedCloseThenSubmit historyRefusedCloseThenSubmitAbstract
    historySubmitAfterCloseRefused historySubmitAfterCloseRefusedAbstract
    historyFreeDelivery historyWrongAllocator historyRefusedTakeEmpty
    historyRefusedTakeEmptyAbstract
    historyProjectionMismatch historyPendingCommit historyPendingCommitReordered
    historyPendingCommitAbstract historyPendingCommitBadEffect
    historyPendingCommitSendReturned historyReturnedCommitAt2
    DomainProjection HistoryProjections completionProjection acceptedCallTuples
    HistoryEffect HistoryEffect.freeAllowed HistoryEffect.actorMatches
    ObligationOp CallSignature CallResult.closed
    HistoryState HistoryState.queueOf HistoryState.appendQueue HistoryState.setQueue
    TimedEntry TimedEntry.le sortTimed concreteEntriesUpTo abstractEntriesUpTo
    entryEffects entryTransfers TransferBackedAt transferOccurrences
    TransferConsumptionUnique historyRefusalJustified
    concreteCommittedConsistentOK concreteCallIdsOK
    concreteTransferBacked concreteCompletionAuthority concreteCreditConsumptions
    concretePayloadTakens concreteConsumptionUnique
    historyEffectEvidence historyEffectEvidenceAbstract historyEffectEvidenceExpected
    historyEffectEvidencePolicyExpected
    composedInitial TeardownQuiescent SlotCreditBound BackingCredit hasResidualLiveCredit
    ComposedOp.teardownBegin ComposedOp.teardownFinish
    ComposedStep.teardownBegin ComposedStep.teardownFinish teardownBegin teardownFinish
    ReadTarget ReadOp ReadCallResult ReadCall ReadExternalEvent ReadHistory ReadSnapshot
    ReadReplayAction ReadReplayState readInitialState ReadReplayStep ReadReplayTrace
    ReadPrefixAgreement ReadHistoryAccepted ReadOrderOK readActions readSortedActions
    sortActions insertAction natListLe readActionKey readApply? ioSeamApply?
    readCancelWinHistory readCompletionWinHistory readDualTerminalHistory
    readStoragePermuted readDuplicateTerminalHistory readSwappedTokenHistory
    readStaleGenerationHistory readCompletionBeforeSubmitHistory
    readWrongTerminalKindHistory readReleaseBeforeAckHistory
    readDuplicateCreditHistory readFutureCreditHistory readPostCloseSubmitHistory
    readPrecedesB readEventOrderIndex readActionEmits? handleOpenB handlePresentB
    handleClosingB handleFreshB canonicalFreshB noClosedHandleForB terminalFreshB
    requestPendingB requestPendingOrCancelRequestedB terminalShapeOKB
    childFreshOrReservedB terminalChildOKB noActiveReadinessB
    requestTerminalAckPendingB requestReleasableB requestRetirableB
    readResidualDebt readHasUnreleased readNodupB readCallCreditOK
    ReadCallsMatched ReadEventsMatched ReadTerminalFormsMatched readHistoryAcceptedB
    readCallStructureOK readTerminalFormsOK readCreditTransfersOK readPrefixOKB
    ReadAttempt ReadTerminalObservation ReadTerminalActionCoverage ReadTerminalPrefixUnique
    ReadHistoryFullyRetired readRefusalValid readCallFieldsOK readTerminalActionCoverageB
    readTerminalPrefixUniqueB readCallEffectsEmpty readCallCommitBeforeReturn readCallTimingOK
    readCrossOrderOK readCallProfileOK readCallOpResultOK readCallMatchedEntryB
    readCallsMatchedB readEventsMatchedB countActions readTerminalKeyList readEmitted
    ReadCall.visibleTime? ReadCall.visibleTerminal? ReadExternalEvent.terminalObservation?
    ReadHistory.rawTerminalObservations ReadCall.commitReturnConsistent
    ReadCall.visibilityFieldsOK ReadCall.actionNormal ReadReplayAction.terminalObservation?
    ReadReplayAction.time ReadReplayAction.rank ReadReplayAction.keyLe
    ReadCall.effectiveTransfers ReadCall.effectiveEffects ReadCall.submitCredit?
    readUnfinishedPrefixHistoryA readUnfinishedPrefixHistoryB readMaskedTerminalHistory
    readMismatchedReturnedCreditHistory readMismatchedReturnedOwnerHistory
    readReturnOnlyDuplicateHistory readUnsupportedEffectHistory readUnjustifiedRefusalHistory
    readOverBoundTerminalHistory readOpenPrefixHistory
    channelSliceStaleCancelRetireOps channelSliceClosingDrainOps channelSliceClosingDrainNoTakeOps
    ChannelState.recheckDisposedBool
    HistoryCompletionStep AbstractEvent AbstractReplay
    AbstractEvent.visibleEntry AbstractEvent.le insertEvent sortEvents canonicalAbstractEvents
    concreteOrderedEntries concreteEntriesForPrefix HistoryOrderedPrefixes
    ConcreteCall.commitPoint ConcreteCall.visibilityTime concreteCallTimingOK
    concretePendingRecordOK HistoryState.requestCredits
    HistoryState.unreleasedRequestCredits HistoryState.noOutstandingRequestCredit
    concreteRequestCreditCreated concreteTransferFreeCompletionNoOutstandingCredit
    concreteCompleteNoOutstandingCredit
    historyMissingReadRelease historyMissingReadReleaseAbstract historyCreditedCompleteCall
    historyTieReversedCallId historyTieReversedCallIdAbstract historyTieLegal historyTieLegalAbstract
    historyCommitBeforeInvocation historyCommitAfterReturn
    historyEarlyCommitLateReturn historyEarlyCommitLateReturnAbstract
    historyEarlyCommitPendingPrefix historyEarlyCommitPendingPrefixAbstract
    historyPendingUncommittedClose historyPendingUncommittedSubmit historyRefusedTakeBehindHead
    HistoryState.creditedLiveRequestKeys HistoryState.pendingCreditBindingCount
    HistoryState.creditBindingInvariant HistoryState.pendingProjection HistoryState.committedProjection
    DomainIdentity ConcreteHistory.domainIdentity ReadHistory.domainIdentity
    ChannelOp.noticeIdentity? ChannelOp.waiterGen? channelSliceIdentities
    SharedObservation SharedIdentityMatches Implementation ImplementationRefines
    refClaimedChildBindState claimConsumingBindSeam
    readPendingSubmitInvocationHistory readCallOnlyTerminalHistory readSubstitutedCreditIdHistory
    AbstractEvent.time AbstractEvent.rank ConcreteCompletion.visibleEntry
    AbstractCompletion.visibleEntry historyClosedTakeEmptyRefusal
    historyClosedTakeEmptyRefusalAbstract historyCompletionWrongCredit historyCompletionCreation
    historySubmitEffect historySubmitConsumedTransfer historyCloseCommitOverlapSubmit
    historyClosedTakeBuffered historyPairedTransfer
    IoSeamState.claimedChildren IoSeamStep.registerClaimedChild IoSeamStep.disposeChildClaim
    SeamEvent.childReserved SeamEvent.childClaimDisposed
    ComposedInv.residual_credit_payload_refs_positive
    concreteSuccessfulFieldsOK concreteSuccessfulFieldsOKAll concreteCompletionChecks
    concreteHistoryOK concreteCompletionCreditBound concreteCompletionTransferOK
    concreteCompletionPairedFree ReadSnapshot.applySubmitCredit ReadAttempt.attemptNats
    ReadAttempt.capability ReadAttempt.target readAttemptCapability readAttemptTarget
    readCrossOrderPair
    ConcreteCall.keyAuthority KeyAction TimedKeyEntry timedKeyEntryKey TimedKeyEntry.le insertKeyEntry
    sortKeyEntries ConcreteCall.keyAction? AbstractCall.keyAction? ConcreteCompletion.keyAction? AbstractCompletion.keyAction? ConcreteCall.visibleKeyEntries
    ConcreteCompletion.visibleKeyEntry AbstractCall.keyEntry? AbstractCompletion.keyEntry? AbstractEvent.keyEntry? concreteRawKeyEntries concreteKeyEntries
    abstractKeyEntries foldKeyAction foldKeyActionsFrom foldKeyActions concreteKeyEntriesForPrefix settlementAuthorityWalk
    concreteSettlementAuthorityOK concreteCommittedPayloads historyRepeatedPayloadAfterDrain historyFreshPayloadAfterDrain historyFreshPayloadAfterDrainAbstract historySettlementCallNoCommit
    historySettlementEventNoCommit historySettlementPairedNoCommit historySettlementCallEarlyCommit historySettlementEventEarlyCommit historySettlementPairedEarlyCommit historyTiedReversedSettlement
    historyTiedReversedSettlementEvent historyTiedReversedSettlementPaired historyTiedLegalSettlement historyTiedLegalSettlementEvent historyTiedLegalSettlementPaired historySettlementCallEarlyCommitAbstract
    historySettlementEventEarlyCommitAbstract historySettlementPairedEarlyCommitAbstract historyTiedLegalSettlementAbstract historyTiedLegalSettlementEventAbstract historyTiedLegalSettlementPairedAbstract commonRequiresRead
    commonRequiresChannel memB listCount listMultisetEqB ReadSubmitOccurrence CommonSubmitOccurrence
    SubmitMatchKey ReadSubmitOccurrence.matchKey CommonSubmitOccurrence.matchKey ConcreteCall.visibleTime? ConcreteCall.effectiveTransfers concreteCallCreditCreated?
    readSubmitOccurrences commonSubmitOccurrences readReleaseEvents SeamEvent.requestKey? readFullKeyBindingOK findReadSubmitForKey
    findCommonSubmitForRead expectedCommonCompletion expectedCommonCompletions readCompletionAgreementOK pendingCreditPairsFold pendingCreditPairs
    commonPendingCreditsUpTo readSnapshotUpToTime readActionMaxTime commonHistoryMaxTime readCommonMaxTime readSnapshotCutMatches
    readCommonCutsOK readCommonAgreementB ReadCommonAgreement ChannelWaiterIdentity ChannelSendOccurrence ChannelCloseOccurrence
    ChannelTakeOccurrence ChannelProjection ChannelProjectionState channelProjectionFindWaiter channelProjectionFindPendingSend channelProjectionRemovePendingSend
    channelProjectionAttachConsumer channelProjectionTake channelProjectionStep channelProjectionWalk channelProjection
    ChannelSendMatch ChannelTakeMatch ChannelSendOccurrence.args ChannelSendOccurrence.matchKey ChannelTakeOccurrence.matchKey
    ChannelCloseOccurrence.args concreteCallVisibleOrderKey concreteCallVisibleOrderLT insertCanonicalCommonCall canonicalCommonCalls commonSendMatches
    commonTakeMatches commonCloseArgs channelSendMatches channelTakeMatches channelCloseArgs
    channelRunClosedB channelCommonAgreementCoreB ChannelTracePrefix ChannelObservationAccepted ChannelCommonAgreement SharedDomainsActivityOK
    SharedDomainsAgree readJoinedReadHistory readJoinedCommonHistory readJoinedAbstract sharedReadJoinedGood readJoinedImpl
    sharedReadJoinedMissingRead readJoinedCommonEarlyCompletion sharedReadJoinedEarlyCompletion readJoinedReadOwnerRenamed sharedReadJoinedOwnerRenamed readJoinedReadCreditRenamed
    sharedReadJoinedCreditRenamed readJoinedCommonPermuted readJoinedReadPermuted sharedReadJoinedPermuted readJoinedPermutedImpl sharedSpliceBad
    sharedSpliceBadCompletionWin renamedKey renamedOwner renamedCredit renamedCallId readRenamedJoinedReadHistory
    readRenamedJoinedCommonHistory readRenamedJoinedAbstract sharedReadRenamedGood readRenamedImpl channelSliceClosingDrainPrefixOps channelJoinedCommonOpenHistory
    channelJoinedCommonEndpointHistory channelJoinedOpenAbstract channelJoinedCommonEndpointAbstract channelSharedIdentity sharedChannelJoinedOpenGood channelJoinedOpenImpl
    sharedChannelJoinedGood channelJoinedImpl sharedChannelPrefixAgainstEndpoint channelPrefixEndpointImpl sharedChannelMissingView channelJoinedCommonEndpointWrongCreditHistory
    sharedChannelWrongCredit channelSliceClosingDrainConsumerSubstitutedOps sharedChannelConsumerSubstituted channelSliceClosingDrainGenerationSubstitutedOps sharedChannelGenerationSubstituted KeyAction.submitted
    KeyAction.completed KeyAction.closed TimedKeyEntry.time TimedKeyEntry.rank TimedKeyEntry.callId TimedKeyEntry.action
    ReadSubmitOccurrence.callId ReadSubmitOccurrence.key ReadSubmitOccurrence.credit ReadSubmitOccurrence.holder ReadSubmitOccurrence.actor ReadSubmitOccurrence.invokedAt
    ReadSubmitOccurrence.committedAt ReadSubmitOccurrence.returnedAt ReadSubmitOccurrence.returned ReadSubmitOccurrence.visibleTime CommonSubmitOccurrence.callId CommonSubmitOccurrence.requestId
    CommonSubmitOccurrence.credit CommonSubmitOccurrence.holder CommonSubmitOccurrence.actor CommonSubmitOccurrence.invokedAt CommonSubmitOccurrence.committedAt CommonSubmitOccurrence.returnedAt
    CommonSubmitOccurrence.returned CommonSubmitOccurrence.visibleTime SubmitMatchKey.callId SubmitMatchKey.requestId SubmitMatchKey.credit SubmitMatchKey.holder
    SubmitMatchKey.actor SubmitMatchKey.invokedAt SubmitMatchKey.committedAt SubmitMatchKey.returnedAt SubmitMatchKey.returned SubmitMatchKey.visibleTime
    ChannelWaiterIdentity.waiter ChannelWaiterIdentity.generation ChannelWaiterIdentity.owner ChannelSendOccurrence.payload ChannelSendOccurrence.credit ChannelSendOccurrence.producer
    ChannelSendOccurrence.notice ChannelSendOccurrence.target ChannelSendOccurrence.consumer ChannelCloseOccurrence.notice ChannelCloseOccurrence.captured ChannelTakeOccurrence.payload
    ChannelTakeOccurrence.credit ChannelTakeOccurrence.consumer ChannelTakeOccurrence.notice ChannelProjection.sends ChannelProjection.closes ChannelProjection.takes
    ChannelProjectionState.waiters ChannelProjectionState.pendingSends ChannelProjectionState.sends ChannelProjectionState.closes ChannelProjectionState.takes
    ChannelSendMatch.payload ChannelSendMatch.credit ChannelSendMatch.receiver ChannelSendMatch.args ChannelTakeMatch.payload ChannelTakeMatch.credit
    ChannelTakeMatch.receiver ChannelTakeMatch.actor ChannelTakeMatch.args SharedObservation.common SharedObservation.read SharedObservation.channel
    SharedObservation.shared Implementation.admits
    encodeChannelOwner ChannelWaiterIdentity.encodeArgs ChannelSendOccurrence.targetIdentity
    ChannelOccurrence ChannelOccurrenceKind ChannelOccurrence.kind ChannelOccurrence.send
    ChannelOccurrence.take ChannelOccurrence.close ChannelOccurrenceKind.send ChannelOccurrenceKind.take
    ChannelOccurrenceKind.close ChannelEvent ChannelEvent.key ChannelEvent.send ChannelEvent.take
    ChannelEvent.close ChannelProjection.occurrences ChannelProjectionWaiter
    ChannelProjectionWaiter.identity ChannelProjectionWaiter.phase ChannelProjectionState.events
    channelProjectionAttachConsumerEvents
    channelProjectionSetWaiterPhase channelProjectionParkedIdentities
    channelProjectionParkedToTaken channelProjectionOccurrences commonChannelOccurrences
    channelCloseOnlyHistory channelCloseOnlyAbstract channelSendOnlyHistory channelSendOnlyAbstract
    channelCloseOnlyConcreteCall channelCloseOnlyAbstractCall
    channelSendOnlyConcreteCall channelSendOnlyAbstractCall
    ChannelSendOccurrence.targetWaiterIdentity encodeChannelOption encodeChannelNatOption
    encodeChannelNotice encodeChannelWaiterOption
    channelSliceCrossKindReorderedOps channelSliceCloseCaptureOps channelSliceCloseNoCaptureOps
    sharedChannelCrossKindReordered
    channelCloseCaptureCommonHistory channelCloseCaptureCommonAbstract channelCloseCaptureImpl
    sharedChannelCloseCaptureGood channelCloseCaptureSubstitutedHistory sharedChannelCloseCaptureSubstituted
    sharedChannelCloseOnlyMissingView
    channelCloseNoCaptureCommonHistory channelCloseNoCaptureCommonAbstract channelCloseNoCaptureImpl
    sharedChannelCloseNoCaptureGood
    channelSendTargetPrefixOps channelSendTargetCommonHistory channelSendTargetCommonAbstract
    channelSendTargetImpl sharedChannelSendTargetGood
    channelSendTargetCommonSubstitutedHistory sharedChannelSendTargetCommonSubstituted
    channelSendTargetTraceSubstitutedOps sharedChannelSendTargetTraceSubstituted
    channelZeroTargetPresentOps channelZeroTargetAbsentOps channelZeroTargetAbsentCommonHistory
    channelZeroTargetAbsentCommonAbstract sharedChannelZeroTargetMismatch
    channelZeroTargetFreshConsumerRouteCommonHistory
    readCommonAgreement_decidable sharedIdentityMatches_decidable
    SharedObservation.channelCut SubmitCoverageKey CompletionSettlementKey
    SubmitCoverageKey.callId SubmitCoverageKey.requestId SubmitCoverageKey.actor
    SubmitCoverageKey.credit SubmitCoverageKey.holder SubmitCoverageKey.invokedAt
    SubmitCoverageKey.committedAt SubmitCoverageKey.returnedAt SubmitCoverageKey.returned
    SubmitCoverageKey.visibleTime CompletionSettlementKey.key CompletionSettlementKey.completedAt
    CompletionSettlementKey.result
    commonChannelCalls commonChannelCallsVisibleThrough commonChannelOccurrencesVisibleThrough
    ConcreteCall.channelOccurrence? channelCutBoundaryOK channelOccurrencePendingPayloads
    channelOccurrencePendingCredits ChannelState.bufferedOccurrencesAgree
    commonSuccessfulSubmitCoverages readSuccessfulSubmitKeys readSubmitCoverages
    readSubmitCoverageB concreteCallCompletionSettlement commonCompletionSettlements
    readCompletionSettlements readCompletionCoverageB readHiddenSubmitHistory
    sharedReadUncreditedCallInvocation sharedReadUncreditedEventInvocation
    sharedReadUncreditedPairedInvocation sharedReadUncreditedCallUnrelated
    sharedReadPendingAgainstCredited sharedReadHiddenSubmit sharedReadJoinedPresentEmpty
    sharedReadJoinedPresentUnrelated sharedChannelCrossKindReorderedSettled
    channelJoinedCommonEndpointPermuted channelSliceCloseOnlyAgainstEndpointOps
    channelSliceCrossKindReorderedSettledOps
    channelPreSendConcreteCall channelPreSendAbstractCall channelPreSendCommonHistory
    channelPreSendCommonAbstract sharedChannelPreSendEmpty
    sharedChannelPresentEmptyEndpoint sharedChannelPresentEmptyNoCut
    sharedChannelPresentEmptyThroughClose sharedChannelPresentEmptyWrongCredit
    sharedChannelPresentUnrelated
    CNodeState NodeId CListKind CWaitDesc CNode CWaiterList CChanWakeKind CChanGhost
    CChanState CChanInv CChanReachable CChanReachNoDestroy CChanOp CChanStep
    CChanObservationAgrees CChanDestroyQuiescent CChanModelWellFormed
    cMaxU64 cRingOccupied cBufferPayloads cChainDescs cFull cChanCapacityOne
    cChanInitial1 cChanNew cChanTrySend cChanTryRecv cChanClose cChanDestroy
    cChanNodeNew cChanNodeDestroy cChanParkSend cChanParkRecv cChanAttach
    cChanCancel cChanFinishWake "cChanApplyOp?" "cChanRun?" cChanProject
    cChanProject_inv cChan_initial_project desc0 cChanGoodOps cChanGoodTerminal
    cChanGoodFullState cChanGoodParkedReceiverState cChanGoodSendWakeState
    cChanGoodCloseNoticeState cChanGoodNodeDoneState cChanMutWrongWake
    cChanMutLostClose cChanMutOverwrite cChanMutPrematureCredit
    cChanMutDoubleShellRelease cChanMutStoreAfterPreparing
    CSemGhost CSemState
    "cSemNode?" cSemNodeUpdate cSemNew cSemProject cSemLive
    cSemLimbSum CSemPermitRepr cSemPermitLow cSemPermitLimbsGo cSemPermitLimbs
    cSemPermitRepr cSemPermitToNat CSemParkOutcome CSemAcquireResult CSemReleaseResult
    CSemParkResult CSemAttachResult CSemCancelResult CSemInv
    cSemInvPartA cSemInvPartB cSemInvPartC cSemInvPartD CSemModelWellFormed
    cSemTryAcquire cSemTryAcquireLocked cSemDetachWaiterNode cSemReleaseWakes
    cSemRelease cSemPark cSemAttach cSemCancel cSemNodeNew cSemNodeDestroy cSemDestroy
    CSemOp cSemApplyOp cSemRun CSemStep CSemReachable cSemMutexSlice cSemOutstanding
    cSemDesc cSemGoodEmpty cSemGoodAcquired cSemGoodParked cSemGoodServedPark
    cSemGoodReleasedWake cSemGoodDestroyed cSemGoodFullWidth cSemGoodMutexIdle
    cSemGoodMutexHeld cSemGoodMutexMatched cSemGoodMutexUnmatchedRelease
    cSemGoodMutexUnmatchedTwoAcquires cSemMutTruncatePermits cSemMutAccounting
    cSemMutDestroyedPermits cSemMutDestroyedWaiters cSemMutDropWaiters
    cSemMutReleaseKeepsWaiters cSemMutDoubleShellRelease cSemMutWaiterOnDone
    cSemMutBothDescriptors
  )
  local -a theorems=(
    destroy_idempotent finalize_idempotent publish_unmarked_refused obj_reachable_inv
    obj_residual_release_once_witness
    handoff_step_inv borrowed_publish_retains_once_witness
    borrowed_refusal_keeps_reference_witness owned_publish_stores_once_witness
    owned_refusal_returns_reference_witness handoff_unmarked_publish_refused
    borrowed_refusal_drop_breaks_invariant owned_accept_double_store_breaks_invariant
    slot_destroy_idempotent slot_claim_ready_refused slot_publish_unmarked_refused
    slot_reachable_inv slot_reuse_witness slot_closed_claim_refused
    slot_claim_generation_fresh slot_stale_claimant_refused slot_take_once_exclusive
    slot_close_idempotent slot_abort_after_publish_refused slot_abort_discharges_once
    slot_aborted_payload_owner_witness slot_tombstone_drain_safe_free_witness
    zero_ref_retain_refused zero_ref_retain_with_pin_witness
    zero_ref_retain_regression_witness
    wake_no_lost_wake wake_hint_preserves_ready wake_shared_preserves_ready
    wake_targeted_witness wake_refusal_fallback_witness wake_strict_refusal_witness
    wake_ownerless_fallback_witness park_requires_not_ready
    park_ignoring_ready_breaks_no_lost_wake strict_refusal_fallback_breaks_strict_inv
    wake_strict_ownerless_commit_witness wake_shared_refuses_owner_route
    wakeProtoInitial_inv wakeProto_reachable_inv wake_detached_notice_conservation
    wake_notice_resolve_once wake_resolve_preserves_commit
    wake_commit_enabled_for_legal_parked_route wake_stopped_owner_park_refused
    wake_shared_owner_route_no_silent_bypass wake_owner_stop_cleanup_witness
    wake_proto_strict_ownerless_commit_witness wake_commit_then_strict_refusal_witness
    wake_two_waiters_competing_take_witness wake_cancel_after_detach_witness
    wake_close_wakes_all_witness wake_repark_stale_notice_refused_witness
    wake_shared_owner_route_refused_witness
    wake_strict_ownerless_commit_regression_witness
    arm_projection_requires_empty arm_then_park_legal_witness
    publish_before_arm_recheck_witness arm_then_publish_race_witness
    close_while_armed_empty_witness arm_publish_after_close_refused
    arm_race_obligation_or_observation
    ring_precommit_refusal_retains_nothing ring_commit_notify_failure_retains_once
    ring_offer_on_faulted_refused ring_drain_exactly_once
    ring_close_notify_failure_preserves_commit ring_wake_batch_failure_preserves_commit
    ring_ab_acceptance_witness ring_ab_swap_rejected
    legacy_wake_failed_conservative_inference two_wake_failed_histories_distinct
    allocate_under_lock_refused resolve_wake_under_lock_refused
    locked_allocation_regression_witness unlocked_allocation_and_resolution_witness
    io_stale_completion_refused io_duplicate_completion_refused
    io_duplicate_completion_regression_witness
    queueOfCapacity_inv queue_reachable_inv queue_closed_refuses_offer
    queue_buffered_values_drain_after_close queue_full_refuses queue_witness
    queue_create_zero_refused queue_any_positive_capacity_witness
    queue_reachable_capacity_pos queue_take_returns_head queue_sequential_fifo_witness
    queue_concurrent_order_unspecified_witness queue_capacity_one_witness
    queue_order_mutation_rejected_preserving_totals
    queue_identity_mutation_rejected_preserving_totals
    sem_reachable_inv sem_net_count_bound sem_mutex_witness sem_unmatched_release_witness
    sem_unmatched_release_two_acquires_witness
    mutexInitial_inv mutex_reachable_inv mutex_at_most_one_holder mutex_exclusion
    mutex_release_requires_matching_right mutex_matched_witness
    mutex_unmatched_release_refused_witness mutex_second_acquire_refused_witness
    badMutexTwoHeld_breaks_invariant mutex_old_counterexample_not_matched_holding
    closed_sticky unrecoverable_sticky backpressure_recoverable wouldBlock_recoverable
    busy_recoverable invalid_recoverable attemptFailed_recoverable refusal_disposition_taxonomy
    offer_refusal_classification take_refusal_classification
    resource_closed_offer_take_sticky resource_closed_sticky_across_retries
    resource_invalid_corrected_request_witness resource_pressure_state_change_witness
    resource_attempt_failure_new_attempt_witness
    resource_permanent_failure_sticky_same_generation
    resource_closed_sticky_with_new_generation_witness
    close_phase_monotone mailbox_trace_phase_monotone mailbox_never_reopens_closed_step
    mailbox_never_reopens_closed_trace mailbox_reachable_inv mailbox_reachable_trace
    mailbox_reachable_phase_monotone mailbox_reopen_mutant_breaks_monotonicity
    mailbox_reopen_mutant_breaks_invariant mailbox_public_take_mapping
    mailbox_close_empty_take_observation mailbox_drain_before_settle_observation
    mailbox_close_refuses_offer
    mailbox_close_idempotent mailbox_drain_witness mailbox_closing_blocked_witness
    fast_paths_take_no_lock_no_alloc spsc_fast_path_ownership_work_not_allocation
    mpsc_coordinator_safe bad_locked_lean_violates no_lean_under_native_lock
    invoke_lean_under_lock_refused invokeUnderLock_breaks_invariant
    capabilityRegister_nodup capabilityRegister_complete
    io_reachable_inv io_close_idempotent io_close_refuses_submit io_cancel_close_witness
    io_closing_refuses_and_settles_witness
    obj_finalize_only_release_once_witness handoff_credit_identity
    handoff_owned_accept_requires_authority
    credit_step_inv creditLedger_reachable_inv credit_no_duplicate_owner
    credit_teardown_idempotent credit_teardown_disposes_all credit_consumed_no_reuse
    credit_duplicate_object_teardown_witness borrowed_accept_creates_one_stored_credit
    owned_accept_moves_one_credit take_moves_credit_to_caller discard_consumes_credit
    refused_owned_payload_returned_for_slot_publication
    refused_owned_waiter_descriptor_consumed_after_unlock pre_mark_refusal_classified
    composedInitial_inv composed_step_inv composed_reachable_inv
    composed_teardown_disposes_credits_once composed_duplicate_object_teardown_witness
    fast_path_invokes_lean_rejected fast_path_held_lock_rejected fast_path_drops_rejected
    fast_path_takes_lock_rejected fast_path_allocates_rejected fast_path_control_cell_rejected
    fast_path_foreign_callback_rejected fast_path_drop_effect_rejected callback_context_checked
    thread_step_records_effect thread_step_inv thread_reachable_inv
    finalizing_drop_under_lock_refused forbidden_effect_under_lock_breaks_invariant
    native_allocation_under_lock_witness effect_policy_classification
    channel_commit_under_lock_no_resolution channel_resolve_requires_unlock
    channel_resolutions_require_unlock channel_refusal_preserves_commit
    channel_take_requires_open_or_closing capacity_one_channel_two_receivers_witness
    capability_clock_determined ioSeam_reachable_inv io_count_projection_partition
    io_pending_terminal_disjoint io_duplicate_terminal_refused
    io_stale_identity_completion_refused io_closing_refuses_submission
    io_readiness_observation_non_consuming io_write_prefix_bounds io_write_suffix_ownership
    io_clock_monotone_step io_clock_advances_only_by_event io_would_block_refusal_wellformed
    io_two_token_cancel_close_witness io_readiness_interest_witness
    io_bounded_read_eof_and_would_block_witness io_timer_stale_generation_witness
    io_loop_wake_coalesced_witness io_logical_cancel_retire_witness
    io_handle_reuse_generation_witness
    wake_stale_notice_generation_substitution_refused
    wake_mixed_notice_per_entry_resolution_witness
    wake_proto_register_after_close_refused wake_proto_park_after_close_refused
    wake_proto_repark_after_close_refused wake_proto_ready_blocks_close_settlement
    wake_proto_close_with_ready_stays_closing wake_proto_resolve_entry_requires_unresolved
    wake_proto_retire_requires_cause wake_proto_resolve_requires_allowed
    wake_proto_bulk_matches_entry_guards
    ring_unarmed_kick_failure_refused ring_wake_batch_failure_requires_debt
    ring_close_notify_failure_requires_arm ring_wrong_owner_precedes_fault
    ring_owner_set_reachable
    armInitial_inv arm_kick_failure_closes_admission
    slot_destroy_claimed_handoff_witness zero_ref_pin_loophole_refused
    live_pin_blocks_finalize pin_authority_return_path_witness
    composed_caller_credit_survives_teardown
    channel_register_after_close_refused channel_resolve_entry_strict_refusal_cleanup
    channel_settle_waiter_requires_captured_pair
    channel_stale_notice_generation_substitution_refused
    channel_stopped_owner_wake_refused channel_repark_requires_empty_recheck
    channel_notice_requires_outstanding_allowed channel_settle_close_clean
    channelInitial_inv channel_step_inv channel_reachable_inv
    channelApply?_sound channelApply?_complete
    channel_generation_settles_once channel_close_does_not_discard_pending
    channel_close_notice_preserves_cancelled channel_register_requires_empty_and_live
    channel_commit_then_register_refused channel_resolve_notice_records_newly_resolved_once
    channel_retire_requires_disposition channel_take_requires_runnable_attempt
    channel_refused_entry_not_runnable_attempt channel_take_requires_buffer_and_credit
    channel_close_preserves_committed channel_good_ops_accepted
    channel_slice_swapped_mutant_rejected channel_slice_stale_notice_rejected
    channel_slice_preunlock_rejected channel_slice_repeated_bulk_rejected
    channelTrace_run channelRun_sound channel_run_none_rejects channelTrace_reachable
    channel_slice_live_owner_terminal_witness
    capacity_one_channel_stop_before_commit_complete
    channel_slice_swapped_terminal_state channel_good_trace_credit_prefix
    capacity_one_channel_stop_before_commit_witness
    channel_refused_entry_never_authorizes_take
    channel_notice_non_detached_disposition
    channel_resolve_notice_partial_stays_detached
    channel_resolve_notice_requires_cleanup
    channel_cancel_retire_exact_entry
    channel_cancel_waiter_preserves_notice_captures
    channel_fresh_access_requires_live_preparing
    channel_fresh_receive_requires_access
    channel_stopped_cleanup_fresh_receive_refused
    channel_fresh_receive_slice_accepted
    channel_fresh_receive_after_unparked_send_witness
    channel_slice_mixed_bulk_rejected
    channel_slice_mixed_cancel_retire_accepted
    channel_slice_accepted_entries_disposed
    io_terminal_shape_required io_wrong_terminal_kind_refused
    io_failed_wouldblock_terminal_refused io_accept_connect_terminal_shapes
    io_release_requires_physical_ack io_cancel_won_requires_backend_ack
    io_reuse_invalidates_readiness io_stale_readiness_unobservable_after_reuse
    io_close_requires_readiness_withdrawn io_submit_requires_canonical_fresh
    io_duplicate_canonical_request_refused io_closed_pending_unreachable
    io_timer_rearm_new_generation_witness io_closed_generation_pending_negative
    ioSeam_closed_inv_reachable capability_unrelated_readiness_adapter_rejected
    io_reachable_positive_sample referenceSeam_accepts_each_method referenceSeam_lawful
    capability_write_submission_event capability_accept_connect_submission_event
    capability_write_terminal_shape_locked capability_every_outcome_method_agrees
    capability_success_existentials_reachable capability_wrong_refusal_adapter_rejected
    capability_wrong_event_adapter_rejected
    capability_timer_arm_due capability_refusal_state_justified
    capability_zero_duration_timer_seam_rejected
    capability_always_closed_cancel_seam_rejected
    capability_unreachable_success_seam_rejected
    capability_ignored_read_handle_argument_rejected
    capability_ignored_cancel_token_argument_rejected
    ioSeam_handles_id_unique ioSeam_no_duplicate_handle_id
    io_accept_completed_requires_fresh_or_reserved
    io_accept_completed_listener_self_refused io_accept_reserved_child_witness
    io_timer_stale_cancel_refused
    io_timer_current_cancel_witness reference_listener_accept_child_path
    reference_stream_connect_completed_path reference_write_suffix_path
    reference_cancel_lifecycle_path reference_readiness_reuse_path
    reference_timer_rearm_path reference_wake_clock_path reference_io_linked_witness
    referenceSeam_wake_and_clock_witness
    slot_credit_bound_live slot_claim_requires_bound_credit
    slot_claim_with_backing_credit_witness caller_credit_cannot_back_slot
    credit_cannot_be_consumed_while_batch_outstanding
    batch_shared_credit_consumption_refused batch_shared_credit_refused
    two_batches_distinct_credits_witness shell_destroy_blocked_while_slot_holds_payload
    composed_backing_continuous composed_live_credit_keeps_payload_obj_live
    composed_interchangeable_backing_witness composed_specific_credit_identity_not_bound
    composed_teardown_finish_inv composed_teardown_finish_step_inv
    composed_teardown_finish_requires_quiescent composed_raw_teardown_claim_not_legal_step
    composed_teardown_writer_handoff_witness
    composed_teardown_extraction_finish_witness composed_raw_teardown_claimed_breaks_inv
    composed_shell_destroy_then_claim_refused unpin_allowed_after_destroy
    pin_return_after_destroy_witness zero_ref_access_refused
    zero_ref_unpinned_access_refused consumed_target_creation_refused
    nonconsumed_target_creation_witness
    resource_permanent_failure_no_success_same_generation
    history_concrete_rejected history_duplicate_completion_rejected
    history_mismatched_completion_rejected history_wrong_credit_pairing_rejected
    history_reversed_fifo_rejected history_invented_close_rejected
    history_submit_after_close_rejected history_submit_requires_open
    history_refusal_effectful_rejected
    history_refusal_transition_witness
    history_take_requires_fifo_head history_fifo_take_skipping_head_rejected
    history_take_requires_committed_bound_credit history_refused_send_not_backing_rejected
    queueOf_appendQueue_own queueOf_setQueue_own
    history_terminal_forms_agree history_duplicate_terminal_across_forms_rejected
    history_agreeing_terminal_forms_witness
    history_completion_transfer_accepted_witness
    history_completion_transfers_prior_and_unique
    history_completion_transfer_future_rejected history_completion_double_consume_rejected
    history_close_requires_closed_result history_close_completed_result_rejected
    history_refused_close_no_cutoff_witness history_submit_after_close_refused_witness
    history_free_effect_restricted history_free_delivery_refused
    history_wrong_allocator_rejected history_prefix_sorted_event_time
    history_committed_effect_swap_rejected history_returned_commit_visible_at_commit
    history_accepted_storage_permutation history_transfer_storage_order_irrelevant
    history_refusal_state_justified history_refused_send_open_rejected
    history_refused_take_without_send_witness
    history_projection_replay_excludes_refused_sends
    history_projection_retains_completions_and_io_lifecycle
    history_projection_disagreement_rejected history_pending_commit_witness
    history_storage_order_irrelevant history_accepted_projects_domains
    history_effect_evidence_witness
    history_transfer_free_completion_no_outstanding_credit
    history_credited_settlement_has_release history_missing_read_release_rejected
    history_credited_complete_call_rejected
    canonicalAbstractEvents_perm canonicalAbstractEvents_ordered
    canonicalAbstractEvents_call_id_tie canonicalAbstractEvents_calls_before_completions
    abstractReplay_take history_ordered_prefix_transfer_folds
    history_tie_reversed_call_id_rejected history_tie_legal_accepted
    history_tie_legal_endpoint_empty
    history_commit_before_invocation_rejected history_commit_after_return_rejected
    history_early_commit_late_return_accepted history_early_commit_pending_prefix_accepted
    history_pending_uncommitted_close_rejected history_pending_uncommitted_submit_rejected
    history_refused_take_behind_head_rejected
    capability_bind_admitted_excludes_claimed
    capability_claimed_child_bind_mutant_rejected
    io_authorized_child_install_witness capability_child_claim_bind_controls
    read_pending_submit_invocation_accepted read_pending_submit_no_authority
    read_call_only_terminal_rejected read_substituted_credit_id_rejected
    history_credit_binding_invariant history_completion_credit_binding_invariant
    history_replay_credit_binding_invariant history_accepted_prefix_credit_binding
    history_accepted_transfer_folds_match_replay
    history_completion_no_stranded_request_credit history_completion_fixture_prefix_states
    implementation_refines_applicable_domains
    argument_credit_disposition_consistent
    history_relation_accepts_good history_rejects_wrong_recipient
    history_rejects_reordered_nonoverlap history_mutants_equal_totals
    history_relation_not_self_fulfilling implementation_relation_falsifiable
    obligationSpecs_share_history_relation
    assumptionRegister_nodup assumptionRegister_complete assumptionClass_counts
    schedulerAxiomRegister_nodup schedulerAxiomRegister_complete assumptionPremises_subset
    policyBoundaryInitial_inv policyBoundary_reachable_inv
    policyBoundary_takeover_mutant_breaks
    obligationRegister_nodup obligationRegister_complete no_obligation_discharged register_sizes
    traceRefinementCriterion_holds badTraceRefinementCriterion_rejected
    obligationSpecs_complete obligationSpecs_nonempty obligationSpecs_share_criterion
    ioSeamApply?_sound readApply?_sound readReplayTrace_sound readApply?_state_ok
    natListLe_trans natListLe_antisymm natListLe_total readPrefixAgreement_iff
    readHistoryAccepted_iff_ordered_replay readActionKey_inj sortActions_eq_of_perm
    sortActions_perm sortActions_pairwise read_order_storage_perm
    read_replay_prefix_agreement read_replay_endpoint_no_residual_debt
    read_cancel_win_history_accepted read_completion_win_history_accepted
    read_dual_terminal_history_accepted
    read_cancel_win_requires_ack_before_release
    read_completion_after_cancel_supplies_ack
    read_storage_permutation_accepted read_cancel_win_storage_perm_accepted
    read_duplicate_terminal_rejected read_swapped_token_rejected
    read_stale_generation_rejected read_completion_before_submit_rejected
    read_wrong_terminal_kind_rejected read_release_before_ack_rejected
    read_duplicate_credit_rejected read_future_credit_rejected
    read_post_close_submit_rejected read_replay_emits_legal_io_steps
    read_replay_credit_transition_exact
    read_fully_retired_history_no_residual_debt read_replay_order_general
    read_unfinished_prefix_history_accepted read_cancel_win_history_fully_retired
    read_completion_win_history_fully_retired read_dual_terminal_history_fully_retired
    read_cancel_win_history_no_debt read_completion_win_history_no_debt
    read_dual_terminal_history_no_debt read_masked_terminal_rejected
    read_mismatched_returned_credit_rejected read_mismatched_returned_owner_rejected
    read_return_only_duplicate_rejected read_unsupported_effect_rejected
    read_unjustified_refusal_rejected read_over_bound_terminal_rejected
    read_raw_terminal_coverage read_terminal_prefix_unique read_terminal_distinct_outcomes
    read_terminal_action_has_source read_replay_released_no_authority
    read_call_commit_return_consistent readApply?_emits_io_step
    read_unused_returnedAt_preserves_observable_replay
    read_unfinished_prefix_returnedAt_irrelevant
    read_unfinished_prefix_need_not_fully_retired
    channel_repark_requires_old_generation_disposed channel_settle_close_requires_empty_buffer
    channel_cancel_retire_requires_same_generation_cancelled
    channel_fresh_register_closing_requires_buffer
    channel_slice_stale_cancel_retire_rejected channel_closing_drain_slice_accepted
    channel_closing_drain_witness channel_closing_drain_without_take_rejected
    AbstractTrace.toReplay AbstractReplay.toTrace
    history_commit_point_binds_linearization
    history_closed_take_refusal_requires_empty_queue history_closed_take_buffered_rejected
    history_closed_take_empty_refusal_witness
    history_completion_read_credit_released_once
    history_completion_step_releases_bound_read_credit
    history_completion_credit_bound_to_submit history_completion_paired_transfer_free
    history_completion_wrong_credit_rejected history_completion_creation_rejected
    history_submit_effect_rejected history_submit_consumed_transfer_rejected
    history_close_commit_overlap_submit_rejected history_paired_transfer_rejected
    io_accept_completed_claims_child io_accept_completed_claimed_child_refused
    io_register_claimed_child_consumes_claim io_register_reserved_child_refused
    io_unrelated_registration_preserves_claimed_child io_dispose_claim_releases_child
    io_two_distinct_accept_children_witness io_duplicate_accept_child_rejected_witness
    io_reserved_child_direct_register_refused_witness io_claim_disposal_witness
    composed_reachable_residual_credit_refs_positive
    composed_last_payload_release_with_residual_credit_refused
    composed_credit_creation_requires_live_payload_root
    composed_last_release_residual_credit_refused_witness
    composed_residual_credit_refs_witness
    historyStep_key_fold historyCompletionStep_key_fold abstractReplay_key_projection
    history_repeated_payload_after_drain_rejected history_fresh_payload_after_drain_accepted
    history_accepted_payload_occurrence_unique
    history_settlement_call_no_commit_concrete_rejected history_settlement_call_no_commit_rejected
    history_settlement_event_no_commit_concrete_rejected
    history_settlement_event_no_commit_rejected
    history_settlement_paired_no_commit_concrete_rejected
    history_settlement_paired_no_commit_rejected
    history_tied_reversed_settlement_rejected history_tied_reversed_settlement_event_rejected
    history_tied_reversed_settlement_paired_rejected
    history_settlement_call_early_commit_accepted history_settlement_event_early_commit_accepted
    history_settlement_paired_early_commit_accepted
    history_tied_legal_settlement_accepted history_tied_legal_settlement_event_accepted
    history_tied_legal_settlement_paired_accepted
    read_joined_read_accepted read_joined_common_history_accepted read_joined_read_agreement
    read_joined_shared_identity read_joined_shared_domains read_joined_impl_refines
    read_joined_cut_1 read_joined_cut_2 read_joined_cut_8 read_joined_cut_9
    read_joined_missing_read_not_refines read_joined_early_completion_agreement_false
    read_joined_early_completion_not_refines read_joined_owner_renamed_read_accepted
    read_joined_owner_renamed_agreement_false read_joined_owner_renamed_not_refines
    read_joined_credit_renamed_read_accepted read_joined_credit_renamed_agreement_false
    read_joined_credit_renamed_not_refines read_joined_common_calls_two
    read_joined_permuted_calls_swap read_joined_permuted_read_accepted
    read_joined_permuted_common_accepted read_joined_permuted_agreement
    read_joined_permuted_shared_domains read_joined_permuted_refines
    read_joined_permuted_impl_refines splice_read_agreement_false
    shared_splice_bad_not_refines splice_completion_win_agreement_false
    shared_splice_bad_completion_win_not_refines read_renamed_read_accepted
    read_renamed_common_history_accepted read_renamed_agreement read_renamed_shared_domains
    read_renamed_impl_refines
    channel_joined_open_legal channel_joined_open_matches channel_joined_open_common_accepted
    channel_joined_open_common_history_accepted channel_joined_endpoint_legal
    channel_joined_endpoint_matches channel_joined_endpoint_common_accepted
    channel_joined_endpoint_common_history_accepted channel_closing_drain_prefix_trace
    channel_closing_drain_prefix_observation_accepted
    channel_closing_drain_prefix_send_consumers_none
    channel_closing_drain_terminal_send_consumer
    channel_closing_drain_terminal_take_consumer
    channel_closing_drain_terminal_observation_accepted
    channel_closing_drain_no_take_not_observation_accepted
    channel_joined_open_shared_identity channel_joined_open_shared_domains
    channel_joined_open_impl_refines channel_joined_endpoint_shared_identity
    channel_joined_endpoint_shared_domains channel_joined_impl_refines
    channel_prefix_against_endpoint_agreement channel_prefix_against_endpoint_shared_identity
    channel_prefix_against_endpoint_shared_domains
    channel_prefix_against_endpoint_impl_refines channel_joined_common_requires_channel
    channel_joined_missing_channel_not_refines channel_joined_wrong_credit_core_false
    channel_joined_wrong_credit_not_refines channel_joined_consumer_substituted_core_false
    channel_joined_consumer_substituted_not_refines
    channel_joined_generation_substituted_core_false
    channel_joined_generation_substituted_not_refines
    channel_close_only_common_accepted channel_send_only_common_accepted
    channel_slice_cross_kind_reordered_trace
    channel_slice_cross_kind_reordered_observation_accepted
    channel_slice_cross_kind_reordered_projection_order
    channel_endpoint_common_occurrence_order
    channel_cross_kind_reordered_core_false
    channel_cross_kind_reordered_not_refines
    channel_close_capture_slice_accepted
    channel_close_capture_observation_accepted
    channel_close_capture_projection_captured
    channel_close_capture_common_history_accepted
    channel_close_capture_core_true
    channel_close_capture_agreement
    channel_close_capture_shared_identity
    channel_close_capture_shared_domains
    channel_close_capture_impl_refines
    channel_close_capture_requires_channel
    channel_close_only_missing_channel_not_refines
    channel_close_no_capture_slice_accepted
    channel_close_no_capture_observation_accepted
    channel_close_no_capture_projection_captured
    channel_close_no_capture_common_history_accepted
    channel_close_no_capture_core_true
    channel_close_no_capture_agreement
    channel_close_no_capture_shared_identity
    channel_close_no_capture_shared_domains
    channel_close_no_capture_impl_refines
    channel_close_capture_substituted_core_false
    channel_close_capture_substituted_not_refines
    channel_send_target_trace
    channel_send_target_observation_accepted
    channel_send_target_projection_send_args
    channel_send_target_common_history_accepted
    channel_send_target_core_true
    channel_send_target_agreement
    channel_send_target_shared_identity
    channel_send_target_shared_domains
    channel_send_target_impl_refines
    channel_send_target_common_substituted_core_false
    channel_send_target_common_substituted_not_refines
    channel_send_target_trace_substituted_core_false
    channel_send_target_trace_substituted_not_refines
    channel_zero_target_present_trace
    channel_zero_target_present_observation_accepted
    channel_zero_target_absent_trace
    channel_zero_target_absent_observation_accepted
    channel_zero_target_present_projection_send_args
    channel_zero_target_absent_projection_send_args
    channel_zero_target_fresh_consumer_not_attached
    channel_zero_target_projection_occurrences_differ
    channel_zero_target_send_matches_differ
    channel_zero_target_absent_common_history_accepted
    channel_zero_target_absent_core_true
    channel_zero_target_mismatch_core_false
    channel_zero_target_common_send_agrees_only_absent
    channel_zero_target_fresh_consumer_route_not_matched
    channel_zero_target_mismatch_not_refines
    commonChannelOccurrences_eq_calls_filterMap
    channelProjection_settleClose_occurrences
    channel_terminal_join_implies_pre_settlement_order
    channel_cross_kind_reordered_settled_observation_accepted
    channel_cross_kind_reordered_settled_core_false
    channel_cross_kind_reordered_settled_not_refines
    channel_endpoint_permuted_occurrences_eq
    channel_endpoint_permuted_accepts_cuts
    channel_closing_drain_prefix_buffer_matches
    channel_close_only_against_endpoint_core_false
    channel_empty_endpoint_core_false_all_cuts
    channel_empty_wrong_credit_core_false_all_cuts
    channel_present_empty_no_cut_activity_false
    channel_present_empty_no_cut_activity_false_all
    channel_joined_present_empty_cuts_not_refines
    channel_joined_present_empty_wrong_credit_not_refines
    channel_joined_present_empty_no_cut_not_refines
    channel_joined_present_unrelated_not_refines
    channel_pre_send_common_accepted
    channel_pre_send_empty_cut_zero_accepted
    channel_pre_send_empty_shared_domains
    read_joined_uncredited_call_agreement_false
    read_joined_uncredited_event_agreement_false
    read_joined_uncredited_paired_agreement_false
    read_joined_uncredited_unrelated_agreement_false
    read_joined_pending_read_side_agreement_false
    read_hidden_read_submit_agreement_false
    read_joined_present_empty_agreement_false
    read_joined_present_unrelated_agreement_false
    read_hidden_submit_history_accepted
    read_uncredited_call_invocation_not_refines
    read_uncredited_event_invocation_not_refines
    read_uncredited_paired_invocation_not_refines
    read_uncredited_unrelated_not_refines
    read_joined_pending_read_side_not_refines
    read_hidden_read_submit_not_refines
    read_joined_present_empty_not_refines
    read_joined_present_unrelated_not_refines
    common_completion_paired_one_settlement
    readSubmitCoverages_credit_some
    uncredited_submit_not_equal_visible_credited_read
    common_uncredited_submit_not_read_covered
    read_uncredited_submit_not_read_covered
    read_common_coverage_exact_once
    cChanNew_refuses_zero cChanNew_ok cChanInitial1_eq_new cChanInitial1_inv
    cChanInitial1_capacityOne cChanReachable_inv cChanTrySend_ownership
    cChanTryRecv_ownership cChanAttach_stores_only_preparing
    cChanCancel_returns_or_marks cChanDetachFinish_releases_once
    cChanPark_shell_reference cChanNodeDestroy_preserves
    cChanClose_preserves_buffered cChanDestroy_idempotent_drains_once
    cChanProject_inv cChan_initial_project cChan_step_refines
    cChanDestroy_quiescent_refines cChan_reachNoDestroy_refines
    cChanGoodTerminal_reachable cChanMutantBaseStates_reachable
    cChanMutants_rejected
    cSemInitial_inv cSemReachable_inv cSemReachable_wellFormed
    cSemTryAcquire_accounting cSemTryAcquireLocked_accounting cSemRelease_accounting
    cSemPark_accounting cSemAttach_accounting cSemCancel_accounting
    cSemNodeDestroy_preserves cSemDestroy_idempotent_drains_once
    cSemPermitRepr_roundtrip cSemFullWidth_carry_borrow_witness
    cSem_initial_project cSemProject_inv cSem_step_refines cSem_reachable_refines
    cSemMutex_net_count_bound cSemMutex_matched_witness
    cSemMutex_unmatched_release_witness cSemMutex_unmatched_release_two_acquires_witness
    cSemGoodStates_reachable_and_inv cSemGoodState_shapes cSemMutants_rejected
  )
  local -a private_theorems=(
    commonChannelOccurrence_filterMap_eq not_activity_channel_missing_cut
    listCount_append listCount_cons_self listCount_cons_of_ne
    listCount_eq_zero_of_not_mem listCount_pos_of_mem mem_of_listCount_pos
    listCount_eq_one_of_nodup_mem listMultisetEqB_count_eq
    nodup_map_of_forall nodup_of_map_nodup nodup_map_of_filterMap
    memB_true_iff eq_of_mem_of_length_le_one
    readCallStructure_profile readCallProfile_submit_le_one
    readHistoryAccepted_structure readHistoryAccepted_events
    readSubmitOccurrence_isSubmitRead readSubmitKeys_unique
    listCount_releasePairs filter_external_count
    readCallListActions_filter_false readCallActions_filter_false
    countActions_external_readActions countActions_eq_of_perm
    eventMatchedTerminalCall_release readEventsMatched_external_count
    listCount_filter_of_true readReleaseEvents_nodup
    nodup_map_of_inj_on filterMap_option_map_eq
    expectedCompletion_settlement_shape readCompletionCoverage_extract
    readFullKeyBinding_releases_mapped readCompletionSettlements_nodup
    readSubmitOccurrences_callId_nodup readSubmitCoverages_nodup
    readCommonAgreement_submits readCallStructure_ids_nodup
    commonSuccessfulSubmitCoverages_callId_nodup
    commonSuccessfulSubmitCoverages_nodup
    channel_endpoint_cut_cases5 channel_endpoint_visible_through_ge_five
    channel_send_only_visible_through_ge_one channelRun?_append
    channelProjectionWalk_append_settleClose channelProjection_settleClose_eq
    channel_wrong_credit_visible_through_ge_five
    channel_pre_send_transfer_unique channel_pre_send_legal
    channel_pre_send_matches
    cGhostSettled_delivered cGhostSettled_pending cGhostSettled_consumed
    cGhostSettled_closeSettled cFilterMap_congr "cGetElem?_isSome_eq"
    "cGetElem?_set_self" "cGetElem?_set_ne" cListSet_cons_zero cListSet_cons_succ
    cListSet_nil cCountP_isSome_set_none_to_some cCountP_isSome_set_some_to_none
    cModIndexInjective cNextIndex_eq_mod cModIndexStep cWaitPush_mem_self
    cWaitPush_mem_of_mem cWaitPush_mem_iff cWaitUnlink_mem_iff cWaitUnlink_not_mem
    cWaitEmpty_nodes cLength_filterMap_eq_of_all_some cSlotOption_isSome
    cBufferPayloads_nil_of_ringCap_zero cBufferPayloads_nil_of_size_zero
    cBufferPayloads_length cBufferPayloads_head cNodeFind_map_update_same
    "cNode?_update_same" "cNode?_update_self" cFilterMap_append_singleton
    "cGetElem?_eq_some_of_lt" cFilterMap_map "cRangeMapGet?"
    "cRangeFilterMap_getElem?" cRangeMapCountP_isSome cNextRingCap_props
    cBufferPayloads_eq_filterMap_slot cSlot_isSome_eq_join cTailShape cTailSlot_none
    cRingPush_fields cRingPush_len_bound cRingPush_tail_shape cRingPush_canonical
    cRingPush_occupied cRingPush_buffer cRingPop_fields cRingPop_head_lt
    cRingPop_head_slot cRingPop_canonical cRingPop_len_occupied cRingPop_tail_shape
    cRingPop_buffer cRingOccupied_replicate_none "cReplicate_getElem?_lt"
    cChanNew_inv_state cRing_head_join_some cRingPop_size cRingPop_ringCap
    cTryRecvPopState_ring cTryRecvPopState_buffer cTryRecvPopState_delivered
    cTryRecvPopState_pending cTryRecvPopState_consumed "cFind?_some_mem_id"
    "cNode?_mem" "cNode?_id" "cNode?_unique" cNodup_map_id_eq "cNode?_of_nodes_map_const"
    "cNode?_of_nodeUpdate" "cNode?_of_nodes_eq" "cNode?_of_cancel_parked"
    cHeldDescriptors_eq_sum cSum_map_congr cHeldLoad_detach_of_none
    cParkSendState_nodes cParkRecvState_nodes cParkRecvState_receivers
    cParkSendState_receivers cMap_congr_mem cParkRecvState_ring cParkSendState_ring
    "cFindNode?_map_update_other" "cNode?_of_nodes_eq_other" "cFind?_none_iff"
    "cNode?_of_nodes_eq_other_eq" cHeldLoad_detach_inlists
    cNode_not_in_lists_of_not_parked cChanInv_nodeOnly cChainDescs_map_waiter
    cLength_filterMap_eq_filter_isSome cSum_map_bool_indicator cSum_map_add
    cNodup_filter cNodup_map_filter cSplit_of_mem cNodup_append_remove
    cLength_eq_of_nodup_mem_iff "cFind?_of_mem" cBufferPayloads_congr_state
    "cNode?_of_mem" cHeldLoad_finishWake_eq cHeldDescriptors_finishWake_diff
    cIte_state_nodes cIte_state_wakeChain cIte_state_wakeKind cChanFinishWake_nodes
    cChanFinishWake_wakeChain cChanFinishWake_wakeKind cChanFinishWake_wakes
    cChanFinishWake_cleared cChanProject_eq_of cNodeGhostCancelTarget_some
    cChanStep_newNode_project cChanStep_nodeDestroyInternal_project
    cChanStep_parkSend_project cChanStep_attach_project
    cChanStep_cancelNodeInternal_project cNodeGhostCancelTarget_node
    cChanStep_trySendRefused_project cChanStep_tryRecvEmpty_project
    cChanStep_tryRecvClosed_project cChanStep_closeRefused_project
    cChanStep_nodeDestroyReceiver_refines cChanStep_parkRecvUnregistered_project
    cChanParkRecv_parked_form cChanStep_parkRecvRegistered_refines
    cChanStep_cancelNodeReceiver_refines cChanStep_finishWakeSender_project
    cChanStep_finishWakeDestroy_project cChanTrySend_noParked_state
    cChanStep_trySendNoParked_refines cChanStep_trySendWake_refines
    cBufferPayloads_ne_nil_iff cChanStep_closeOpen_refines
    cChanStep_finishWakeSend_refines cBool_eq_true_of_ne_false
    cList_eq_singleton_of_length_one cTryRecvPopState_eq cBufferPayloads_ghost_update
    cGhostSettled_preserve cSettleConditions_parts cTryRecvPopCore_fields
    cChanStep_tryRecvValue_refines cChanStep_tryRecvValueSettle_refines
    cChanFinishWake_close_form cChanProject_cFinishCloseState
    cChanProject_ghost_closeSettled_true cChanProject_ghost_settle_closed
    cChanStep_finishWakeClose_refines cNodeUpdate_capacityOne
    cParkSendState_capacityOne cParkRecvState_capacityOne cChanNodeDestroy_capacityOne
    cRingPop_capacityOne cRingPush_capacityOne cTryRecvPopState_capacityOne
    cChanClose_capacityOne cFinishCloseState_capacityOne cChanFinishWake_capacityOne
    cChanParkSend_parked_form cChanCancel_capacityOne cChanAttach_capacityOne
    cChanTrySend_success_state_capacityOne cChanTrySend_refused_state
    cChanStep_capacityOne cNodeUpdate_nodes_eq_of_nodup cChanAttach_inv
    "cFind?_append_singleton_ne" "cFind?_append_singleton_same" cNodeNew_append_same
    cNodeNew_append_ne cChanNodeNew_inv cChanInv_parkNode cGhost_waiters_self
    cChanParkSend_parked_closed cChanParkSend_inv cChanParkRecvUnregistered_inv
    cChanParkRecvRegistered_inv cChanCancel_preparing_inv cChanCancel_stutter_inv
    cChanInv_cancelParked cChanCancel_parked_inv cChanCancel_inv
    cChanTrySendRefused_inv cChanTryRecvZero_inv cChanCloseRefused_inv
    cChanTrySendNoParked_inv cCapturedDw_mem cChanCloseOpen_inv
    cChanInv_closeSettled cChanTryRecvPopCore_inv cChanTryRecvPop_inv
    cChanTrySendWake_inv cChanInv_finishWakeCore cResolveEntries_mem
    cRetireEntries_mem cNoticeAllDisposed cFinishWake_plain_inv
    cChanFinishWake_sendInv cWaitMap_id cWaitMap_gen cChanFinishWake_closeInv
    cChanFinishWake_inv cChanDestroy_inv cChanReachNoDestroy_to_reachable
    cChanReachNoDestroy_capacityOne cChanReachNoDestroy_proj_reachable
    cChanGoodFullState_reachable cChanGoodCloseNoticeState_reachable
    cChanGoodTerminal_reachable_aux cChanGoodParkedReceiverState_reachable
    cChanGoodNodeDoneState_reachable cChanGoodSendWakeState_reachable
    "cSemNode?_mem" "cSemNode?_id" "cSemNode?_unique" cSemFind?_map_update_ne
    cSemNodeUpdate_get_same cSemNodeUpdate_get_ne cSemNodeUpdate_ids
    cSemNodeUpdate_mem cSemNodeUpdate_mem_iff cWaitPush_head_eq cWaitPush_tail_eq
    cWaitPush_len_eq cWaitPush_nodup cSemNew_inv cSemInv_update_blocked
    cSemInv_after_acquire cSemTryAcquire_inv cSemTryAcquireLocked_inv
    cSemNotLinked_of_not_parked cSemNotWaiters_of_preparing cSemParked_props
    cSemNodeNew_inv cSemNodeUpdate_drops_inv cSemAttach_inv cSemPark_inv
    cSemRelease_inv cSemLimbSum_limbsGo cSemPermitRepr_roundtrip_aux cSemCancel_inv
    cSemNotWaiters_of_not_parked cSemNodeDestroy_unchanging_waiters_inv
    cSemNodeDestroy_inv cSemMapUpdate_same_const "cSemNode?_const_update"
    cNode_update_state_own_eq cSemNodeDestroy_idempotent_node cSemNodeDestroy_idem
    cSemDestroy_inv cSemWakes_map_waiter cSemPark_parked_eq cSemPark_served_eq
    cSemDestroy_always_destroyed cSemStep_eq_apply
    cSemApplyOp_destroyed_of_ne_destroy cSemStep_live_prev
    cSemGoodEmpty_reachable cSemGoodAcquired_reachable cSemGoodParked_reachable
    cSemGoodServedPark_reachable cSemGoodReleasedWake_reachable
    cSemGoodDestroyed_reachable cSemGoodFullWidth_reachable
    cSemGoodMutexIdle_reachable cSemGoodMutexHeld_reachable
    cSemGoodMutexMatched_reachable cSemGoodMutexUnmatchedRelease_reachable
    cSemGoodMutexUnmatchedTwoAcquires_reachable
  )

  # Completeness check: every private theorem in the appended concrete semaphore/mutex/waiter
  # section must be present in private_theorems so the axiom audit covers it.
  local sem_marker="Concrete semaphore, one-permit mutex and waiter-node model"
  local sem_private_names="" sem_private_name sem_private_count=0 sem_private_missing=""
  local -A sem_private_members=()
  grep -Fq -- "$sem_marker" "$proof_model_rel" ||
    setup_error "concrete semaphore section marker absent from $proof_model_rel"
  sem_private_names="$(awk -v m="$sem_marker" '
    index($0, m) { show = 1 }
    show && /^private theorem / { print }
    show && /^end LeanInCoreProofs\.Model\.SyncCoreConcrete$/ { exit }
  ' "$proof_model_rel" | grep -E "^private theorem [A-Za-z0-9_?']+" |
    sed -E "s/^private theorem ([A-Za-z0-9_?']+).*/\\1/")"
  for sem_private_name in "${private_theorems[@]}"; do
    sem_private_members["$sem_private_name"]=1
  done
  while IFS= read -r sem_private_name; do
    [ -n "$sem_private_name" ] || continue
    sem_private_count=$((sem_private_count + 1))
    if [ -z "${sem_private_members[$sem_private_name]:-}" ]; then
      sem_private_missing+="$sem_private_name "
    fi
  done <<<"$sem_private_names"
  [ "$sem_private_count" -gt 0 ] ||
    setup_error "no private theorems extracted from appended concrete semaphore section"
  [ -z "$sem_private_missing" ] ||
    setup_error "private_theorems is missing appended concrete-semaphore private theorem name(s)" "$sem_private_missing"
  printf 'll4|role=private-completeness|extracted=%s|missing=0|done=1\n' "$sem_private_count"

  {
    printf 'import Lean\nimport LeanInCore.Model.RuntimeContract\nimport LeanInCoreProofs.Model.SyncCoreConcrete\n\nopen LeanInCore.Model.RuntimeContract\nopen LeanInCoreProofs.Model.SyncCoreConcrete\n\n'
    local name
    for name in "${vocab[@]}" "${theorems[@]}"; do
      printf '#check %s\n' "$name"
    done
    cat <<'LEAN'

-- Wake route policy behavior: strict refusal records a refusal and no shared fallback;
-- generic fallback refusal records both the refusal and one shared fallback.
example {s t : WakeState} {owner : Nat}
    (h : WakeStep (.wakeOwner false) s t) (strict : s.policy = .strict)
    (parked : s.waiter = some { phase := .parked, owner := some owner }) :
    t.refusedOwnerWakes = s.refusedOwnerWakes + 1 ∧ t.fallbackWakes = s.fallbackWakes := by
  cases h with
  | wakeOwnerRefused _ pol =>
      rw [strict] at pol
      cases pol
  | wakeOwnerRefusedStrict _ _ => exact ⟨rfl, rfl⟩
  | wakeOwnerOwnerless _ _ =>
      simp [parked] at *

example {s t : WakeState} {owner : Nat}
    (h : WakeStep (.wakeOwner false) s t) (fallback : s.policy = .fallback)
    (parked : s.waiter = some { phase := .parked, owner := some owner }) :
    t.refusedOwnerWakes = s.refusedOwnerWakes + 1 ∧ t.fallbackWakes = s.fallbackWakes + 1 := by
  cases h with
  | wakeOwnerRefused _ _ => exact ⟨rfl, rfl⟩
  | wakeOwnerRefusedStrict _ pol =>
      rw [fallback] at pol
      cases pol
  | wakeOwnerOwnerless _ _ =>
      simp [parked] at *

def rcSemRecord : String :=
  let s0 := SemState.initial 1
  let s1 := s0.release
  let (s2, ok1) := s1.acquire
  let (s3, ok2) := s2.acquire
  let (s4, ok3) := s3.acquire
  s!"rc|role=model-behavior|case=sem|releasePermits={s1.permits}|releaseReleased={s1.released}|firstAccept={ok1}|secondAccept={ok2}|permits={s4.permits}|thirdAccept={ok3}|blocked={s4.blocked}"

def rcMailboxRecord : String :=
  let m0 := mailboxInitial
  let (m1, offer1) := m0.offer
  let m2 := m1.close
  let (m3, settle1) := m2.settle
  let offerTag := match offer1 with | .accepted => "accepted" | .full => "full" | .closed => "closed"
  let phaseTag := match m3.phase with | .open => "open" | .closing => "closing" | .closed => "closed"
  let settleTag := match settle1 with | .settled => "settled" | .notSealed => "notSealed" | .blocked => "blocked"
  s!"rc|role=model-behavior|case=mailbox-closing|offer={offerTag}|phase={phaseTag}|buffered={m3.buffered}|settle={settleTag}"

def rcWakeRecord : String :=
  let badState : WakeState :=
    { wakeInitial with policy := .strict, waiter := some { phase := .parked, owner := some 7 } }
  let broken := badState.refuseOwnerWithFallback
  let polTag := match broken.policy with | .strict => "strict" | .fallback => "fallback"
  s!"rc|role=model-behavior|case=wake-breaking|policy={polTag}|fallbackWakes={broken.fallbackWakes}|refusedOwnerWakes={broken.refusedOwnerWakes}|breaksStrict={broken.fallbackWakes != 0}"

-- Borrowed/owned handoff behavior: every step of each branch has the branch's accounting fields
-- and explicit credit identity/owner facts.
def rcCredit : CreditId := CreditId.mk 7
def rcOwner : OwnerId := OwnerId.mk 7

example {s : ObjState} {r : HandoffResult}
    (h : HandoffStep .borrowed true rcCredit rcOwner s r) :
    r.outcome = .accepted ∧ r.retained = 1 ∧ r.stored = 1 ∧ r.dropped = 0 ∧
      r.returned = false ∧ r.state.refs = s.refs + 1 ∧
      r.state.published = true ∧ r.state.marked = true ∧
      r.credit = rcCredit ∧ r.creditAction = .createStored ∧
      r.creditOwner = some rcOwner := by
  cases h with
  | borrowedAccepted _ _ marked _ _ =>
      exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, marked, rfl, rfl, rfl⟩

example {s : ObjState} {r : HandoffResult}
    (h : HandoffStep .owned true rcCredit rcOwner s r) :
    r.outcome = .accepted ∧ r.retained = 0 ∧ r.stored = 1 ∧ r.dropped = 0 ∧
      r.returned = false ∧ r.state.refs = s.refs ∧
      r.state.published = true ∧ r.state.marked = true ∧
      r.creditAction = .moveStored ∧ r.creditOwner = some rcOwner := by
  cases h with
  | ownedAccepted _ _ marked _ _ =>
      exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, marked, rfl, rfl⟩

example {s : ObjState} {r : HandoffResult}
    (h : HandoffStep .borrowed false rcCredit rcOwner s r) :
    r.outcome = .refused ∧ r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧
      r.returned = true ∧ r.state.refs = s.refs ∧ r.state.drops = s.drops ∧
      r.state.published = s.published ∧ r.creditAction = .returnToCaller ∧
      r.creditOwner = none := by
  cases h with
  | borrowedRefused _ =>
      exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

example {s : ObjState} {r : HandoffResult}
    (h : HandoffStep .owned false rcCredit rcOwner s r) :
    r.outcome = .refused ∧ r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧
      r.returned = true ∧ r.state.refs = s.refs ∧ r.state.drops = s.drops ∧
      r.state.published = s.published ∧ r.creditAction = .returnForSlotPublication ∧
      r.creditOwner = none := by
  cases h with
  | ownedRefused _ =>
      exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

example (live : objInitial.destroyed = false) :
    ∃ r : HandoffResult,
      HandoffStep .borrowed false rcCredit rcOwner objInitial r ∧ r.outcome = .refused ∧
        r.state.marked = true ∧ r.state.refs = objInitial.refs ∧
        r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧ r.returned = true ∧
        r.creditAction = .returnToCaller ∧ r.creditOwner = none := by
  refine ⟨{ state := { objInitial with marked := objInitial.marked || true },
            outcome := .refused, retained := 0, dropped := 0, stored := 0, returned := true,
            credit := rcCredit, creditAction := .returnToCaller, creditOwner := none },
          ?_, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  exact HandoffStep.borrowedRefused (credit := rcCredit) (owner := rcOwner)
    (s := objInitial) (preMark := true) (by intro _; exact live)

example : badBorrowedRefusalDrop.dropped = 1 := rfl
example : badOwnedAcceptDoubleStore.stored = 2 := rfl

def rcHandoffSampleState : ObjState := { objInitial with marked := true, initialized := true }

def rcHandoffBorrowedAccepted : HandoffResult :=
  { state := { rcHandoffSampleState with published := true, refs := rcHandoffSampleState.refs + 1 }
    outcome := .accepted
    retained := 1
    dropped := 0
    stored := 1
    returned := false
    credit := rcCredit
    creditAction := .createStored
    creditOwner := some rcOwner }

example : HandoffStep .borrowed true rcCredit rcOwner
    rcHandoffSampleState rcHandoffBorrowedAccepted :=
  HandoffStep.borrowedAccepted (by decide) (by decide) (by decide) (by decide) (by decide)

def rcHandoffOwnedAccepted : HandoffResult :=
  { state := { rcHandoffSampleState with published := true }
    outcome := .accepted
    retained := 0
    dropped := 0
    stored := 1
    returned := false
    credit := rcCredit
    creditAction := .moveStored
    creditOwner := some rcOwner }

example : HandoffStep .owned true rcCredit rcOwner
    rcHandoffSampleState rcHandoffOwnedAccepted :=
  HandoffStep.ownedAccepted (by decide) (by decide) (by decide) (by decide) (by decide)

def rcHandoffBorrowedRefused : HandoffResult :=
  { state := { rcHandoffSampleState with marked := rcHandoffSampleState.marked || false }
    outcome := .refused
    retained := 0
    dropped := 0
    stored := 0
    returned := true
    credit := rcCredit
    creditAction := .returnToCaller
    creditOwner := none }

example : HandoffStep .borrowed false rcCredit rcOwner
    rcHandoffSampleState rcHandoffBorrowedRefused :=
  HandoffStep.borrowedRefused (credit := rcCredit) (owner := rcOwner)
    (preMark := false) (by decide)

def rcHandoffBorrowedPreMark : HandoffResult :=
  { state := { objInitial with marked := objInitial.marked || true }
    outcome := .refused
    retained := 0
    dropped := 0
    stored := 0
    returned := true
    credit := rcCredit
    creditAction := .returnToCaller
    creditOwner := none }

example : HandoffStep .borrowed false rcCredit rcOwner
    objInitial rcHandoffBorrowedPreMark :=
  HandoffStep.borrowedRefused (credit := rcCredit) (owner := rcOwner)
    (s := objInitial) (preMark := true) (by decide)

def rcHandoffOwnedRefused : HandoffResult :=
  { state := { rcHandoffSampleState with marked := rcHandoffSampleState.marked || false }
    outcome := .refused
    retained := 0
    dropped := 0
    stored := 0
    returned := true
    credit := rcCredit
    creditAction := .returnForSlotPublication
    creditOwner := none }

example : HandoffStep .owned false rcCredit rcOwner
    rcHandoffSampleState rcHandoffOwnedRefused :=
  HandoffStep.ownedRefused (credit := rcCredit) (owner := rcOwner)
    (preMark := false) (by decide)

def rcHandoffRecord : String :=
  let outcomeTag : HandoffOutcome → String
    | .accepted => "accepted"
    | .refused => "refused"
  s!"rc|role=model-behavior|case=obj-handoff|borrowedOutcome={outcomeTag rcHandoffBorrowedAccepted.outcome}|borrowedRetained={rcHandoffBorrowedAccepted.retained}|borrowedStored={rcHandoffBorrowedAccepted.stored}|borrowedDropped={rcHandoffBorrowedAccepted.dropped}|borrowedReturned={rcHandoffBorrowedAccepted.returned}|borrowedRefsDelta={rcHandoffBorrowedAccepted.state.refs - rcHandoffSampleState.refs}|borrowedPublished={rcHandoffBorrowedAccepted.state.published}|borrowedMarked={rcHandoffBorrowedAccepted.state.marked}|ownedOutcome={outcomeTag rcHandoffOwnedAccepted.outcome}|ownedRetained={rcHandoffOwnedAccepted.retained}|ownedStored={rcHandoffOwnedAccepted.stored}|ownedDropped={rcHandoffOwnedAccepted.dropped}|ownedReturned={rcHandoffOwnedAccepted.returned}|ownedRefsDelta={rcHandoffOwnedAccepted.state.refs - rcHandoffSampleState.refs}|ownedPublished={rcHandoffOwnedAccepted.state.published}|ownedMarked={rcHandoffOwnedAccepted.state.marked}|borrowedRefusedOutcome={outcomeTag rcHandoffBorrowedRefused.outcome}|borrowedRefusedRetained={rcHandoffBorrowedRefused.retained}|borrowedRefusedDropped={rcHandoffBorrowedRefused.dropped}|borrowedRefusedStored={rcHandoffBorrowedRefused.stored}|borrowedRefusedReturned={rcHandoffBorrowedRefused.returned}|borrowedRefusedRefsDelta={rcHandoffBorrowedRefused.state.refs - rcHandoffSampleState.refs}|borrowedRefusedDropsDelta={rcHandoffBorrowedRefused.state.drops - rcHandoffSampleState.drops}|borrowedRefusedPublishedUnchanged={rcHandoffBorrowedRefused.state.published == rcHandoffSampleState.published}|borrowedPreMarkMarked={rcHandoffBorrowedPreMark.state.marked}|borrowedPreMarkRefsDelta={rcHandoffBorrowedPreMark.state.refs - objInitial.refs}|ownedRefusedOutcome={outcomeTag rcHandoffOwnedRefused.outcome}|ownedRefusedRetained={rcHandoffOwnedRefused.retained}|ownedRefusedDropped={rcHandoffOwnedRefused.dropped}|ownedRefusedStored={rcHandoffOwnedRefused.stored}|ownedRefusedReturned={rcHandoffOwnedRefused.returned}|ownedRefusedRefsDelta={rcHandoffOwnedRefused.state.refs - rcHandoffSampleState.refs}|ownedRefusedDropsDelta={rcHandoffOwnedRefused.state.drops - rcHandoffSampleState.drops}|ownedRefusedPublishedUnchanged={rcHandoffOwnedRefused.state.published == rcHandoffSampleState.published}|badBorrowedRefusalDropDropped={badBorrowedRefusalDrop.dropped}|badOwnedAcceptDoubleStoreStored={badOwnedAcceptDoubleStore.stored}"

-- Ring A/B witnesses use the model's shared states and transitions; no checker-local state is
-- invented for the committed/faulted or refused-payload observations.
example : RingReachable ringABEnd := by
  let sA : RingState := { ringABEnd with refusedPayloads := [] }
  have hArm : RingStep .arm ringInitial ringABStart
      (RingState.observe ringABStart none none) :=
    RingStep.arm (by decide) (by decide) (by decide)
  have hA : RingStep (.offer (PayloadId.mk 1) none .kickFailed) ringABStart sA
      (RingState.observe sA (some (.committed (PayloadId.mk 1))) (some .kickFailed)) :=
    RingStep.offerCommittedNotifyFailed (by decide) (by decide) (by decide)
      (by decide) (by decide) (by decide) (by decide)
  have hB : RingStep (.offer (PayloadId.mk 2) none .delivered) sA ringABEnd
      (RingState.observe ringABEnd (some (.refusedBeforeCommit .faulted)) none) :=
    RingStep.offerFaulted (by decide) (by decide)
  exact (RingReachable.step
    (RingReachable.step
      (RingReachable.step
        RingReachable.init hArm) hA) hB)
example := @ring_ab_acceptance_witness
example := @ring_ab_swap_rejected
example := @ring_owner_set_reachable
example := @ring_wrong_owner_precedes_fault
example := @ring_wake_batch_failure_requires_debt
example := @ring_close_notify_failure_requires_arm
example := @wake_proto_register_after_close_refused
example := @wake_proto_park_after_close_refused
example := @wake_proto_repark_after_close_refused
example := @wake_proto_ready_blocks_close_settlement
example := @wake_proto_close_with_ready_stays_closing
example := @wake_proto_resolve_entry_requires_unresolved
example := @wake_proto_retire_requires_cause
example := @wake_proto_resolve_requires_allowed
example := @wake_proto_bulk_matches_entry_guards

def rcRingABObsA : RingObservation :=
  RingState.observe ringABEnd (some (.committed (PayloadId.mk 1))) (some .kickFailed)
def rcRingABObsB : RingObservation :=
  RingState.observe ringABEnd (some (.refusedBeforeCommit .faulted)) none

def rcRingABRecord : String :=
  let b : PayloadId := PayloadId.mk 2
  let sB := ringABEnd
  let obsA := rcRingABObsA
  let obsB := rcRingABObsB
  let tag : LegacyOfferTag → String
    | .accepted => "accepted"
    | .full => "full"
    | .closed => "closed"
    | .wakeFailed => "wakeFailed"
  let commitTag : Option CommitOutcome → String
    | some (.committed p) => s!"committed:{p.val}"
    | some (.refusedBeforeCommit r) =>
        match r with
        | .full => "refused:full"
        | .closed => "refused:closed"
        | .faulted => "refused:faulted"
        | .wrongOwner => "refused:wrongOwner"
    | none => "none"
  let phaseTag : ClosePhase → String
    | .open => "open"
    | .closing => "closing"
    | .closed => "closed"
  let notifyTag : Option NotifyOutcome → String
    | some .kickFailed => "kickFailed"
    | some .delivered => "delivered"
    | some .batchFailed => "batchFailed"
    | some .closeBatchFailed => "closeBatchFailed"
    | some _ => "other"
    | none => "none"
  let debtTag := match sB.kickDebt with
    | some p => s!"{p.val}"
    | none => "none"
  s!"rc|role=model-behavior|case=ring-ab|commitA={commitTag obsA.commit}|notifyA={notifyTag obsA.notify}|phaseA={phaseTag sB.phase}|faultedA={sB.faulted}|kickDebt={debtTag}|retainedA={sB.retained.map PayloadId.val}|drainableA={sB.drainable.map PayloadId.val}|commitB={commitTag obsB.commit}|bRetained={decide (b ∈ sB.retained)}|bDrainable={decide (b ∈ sB.drainable)}|refusedB={sB.refusedPayloads.map PayloadId.val}|retainedB={sB.retained.map PayloadId.val}|startArmed={ringABStart.armed}|legacyA={tag obsA.legacyTag}|legacyB={tag obsB.legacyTag}|rollbackAllowed={obsA.legacyTag.inference.rollbackAllowed}|payloadMayBeRetained={obsA.legacyTag.inference.payloadMayBeRetained}"

def rcWakeProtoRecord : String :=
  let o7 : OwnerId := OwnerId.mk 7
  let o9 : OwnerId := OwnerId.mk 9
  let w0 : WaiterId := WaiterId.mk 0
  let pid : PayloadId := PayloadId.mk 1
  let committed : WakeProtoState :=
    { wakeProtoInitial with
      committed := true
      ready := true
      committedPayload := some pid
      waiters := [{ id := w0, phase := .taken, owner := some o7, policy := .strict,
                    generation := Generation.mk 0 }]
      notices := [{ noticeId := NoticeId.mk 0, payload := some pid,
                    waiters := [{ waiterId := w0, owner := some o7, policy := .strict,
                                  generation := Generation.mk 0 }],
                    status := .detached }]
      nextNoticeId := 1
      admittedOwners := [o7, o9]
      stoppedOwners := [(o7, o9)] }
  let resolved : WakeProtoState :=
    { committed with notices := committed.resolveNotice (NoticeId.mk 0) .strictRefused }
  let statusTag : NoticeStatus → String
    | .detached => "detached"
    | .delivered .accepted => "delivered:accepted"
    | .delivered .fallback => "delivered:fallback"
    | .delivered .strictRefused => "delivered:strictRefused"
    | .retired => "retired"
  let noticeStatus := match resolved.notices with
    | [n] => statusTag n.status
    | _ => "other"
  let reparked := updateWaiterRepark resolved.waiters w0 (Generation.mk 1)
  let regen := match reparked with
    | [w] => w.generation.val
    | _ => 999
  s!"rc|role=model-behavior|case=wake-protocol|committed={resolved.committed}|ready={resolved.ready}|payload={match resolved.committedPayload with | some p => p.val | none => 0}|noticeStatus={noticeStatus}|ownerAdmitted={decide (o7 ∈ resolved.admittedOwners)}|stoppedCleanup={decide ((o7, o9) ∈ resolved.stoppedOwners)}|reparkedGeneration={regen}|sharedWakes={resolved.sharedWakeWakes}|sharedRefusals={resolved.sharedWakeRefusals}"

def rcArmRecord : String :=
  let w0 : WaiterId := WaiterId.mk 0
  let pid : PayloadId := PayloadId.mk 1
  let armed : SpscArmState :=
    { spscArmInitial with subscription := true, subscriber := some w0, ready := false }
  let parked : SpscArmState := { armed with parkedWaiter := some w0 }
  let published : SpscArmState :=
    { armed with
      subscription := false
      subscriber := none
      queued := [pid]
      ready := true
      obligation := some (w0, pid) }
  let faulted : SpscArmState := { published with explicitFault := true, obligation := none }
  let queuedOnly : SpscArmState := { spscArmInitial with queued := [pid], ready := true }
  s!"rc|role=model-behavior|case=spsc-arm|armedProjection={armed.projectedWakeArmed}|parkedSubscription={parked.subscription}|parkedProjection={parked.projectedWakeArmed}|publishedSubscription={published.subscription}|publishedProjection={published.projectedWakeArmed}|obligation={match published.obligation with | some (w, p) => s!"{w.val}:{p.val}" | none => "none"}|faulted={faulted.explicitFault}|queuedProjection={queuedOnly.projectedWakeArmed}"

def rcSlotRecord : String :=
  let a : PayloadId := PayloadId.mk 1
  let b : PayloadId := PayloadId.mk 2
  let extracting : SlotTable :=
    { slotInitial with
      state := .extracting
      claimant := some (WaiterId.mk 1)
      payloadId := some a
      generation := Generation.mk 1
      published := 1
      taken := 1
      publishedPayloads := [a]
      takenPayloads := [a]
      discharged := [Generation.mk 1]
      drainComplete := true
      safeFree := false }
  let destroyed := extracting.destroy
  let released : SlotTable :=
    { destroyed with
      state := .closed
      marked := false
      initialized := false
      closed := true
      payloadId := none
      claimant := none
      safeFree := true }
  let reused : SlotTable :=
    { slotInitial with
      published := 2
      taken := 2
      publishedPayloads := [a, b]
      takenPayloads := [a, b]
      discharged := [Generation.mk 1, Generation.mk 2]
      safeFree := true }
  let aborted : SlotTable :=
    { slotInitial with
      state := .empty
      abortedPayload := some (a, OwnerId.mk 7)
      discharged := [Generation.mk 1]
      drainComplete := true
      safeFree := true }
  let slotStateTag : SlotState → String
    | .empty => "empty"
    | .claimed => "claimed"
    | .ready => "ready"
    | .extracting => "extracting"
    | .closed => "closed"
  s!"rc|role=model-behavior|case=slot-reuse|extractedState={slotStateTag extracting.state}|extractedSafeFree={extracting.safeFree}|destroyedTombstoned={destroyed.tombstoned}|destroyedDrainComplete={destroyed.drainComplete}|destroyedSafeFree={destroyed.safeFree}|destroyedState={slotStateTag destroyed.state}|destroyIdempotent={destroyed.destroy == destroyed}|releasedState={slotStateTag released.state}|releasedSafeFree={released.safeFree}|abortedOwner={match aborted.abortedPayload with | some (p, o) => s!"{p.val}:{o.val}" | none => "none"}|discharged={aborted.discharged.map Generation.val}|publishedPayloads={reused.publishedPayloads.map PayloadId.val}|takenPayloads={reused.takenPayloads.map PayloadId.val}|reuseDischarged={reused.discharged.map Generation.val}"

def rcGuardsRecord : String :=
  let zeroObj : ObjState := { objInitial with refs := 0, pins := 0 }
  let pinnedObj : ObjState := { objInitial with refs := 0, pins := 1 }
  let locked : ThreadingState := { threadingInitial with holdingNativeLock := true }
  let rid : RequestId := RequestId.mk 0
  let tok : TokenId := TokenId.mk 0
  let pending : IoHandleState :=
    { ioInitial with
      pending := 1
      submitted := 1
      pendingRequests := [(rid, tok)] }
  let afterComplete : IoHandleState :=
    { pending with
      pending := 0
      completed := 1
      pendingRequests := pending.removePending rid tok
      completedRequests := [(rid, tok)] }
  s!"rc|role=model-behavior|case=regression-guards|zeroRefs={zeroObj.refs}|zeroPins={zeroObj.pins}|pinnedPins={pinnedObj.pins}|locked={locked.holdingNativeLock}|allocations={locked.allocations}|pendingBefore={pending.pendingRequests.length}|pendingAfterComplete={afterComplete.pendingRequests.length}|completedAfterComplete={afterComplete.completedRequests.length}|pendingKnown={pending.knownRequestIds.map RequestId.val}|completedKnown={afterComplete.knownRequestIds.map RequestId.val}"

-- C9 ownership credits: same object offered through two distinct credits, teardown dispositions
-- and identity-preserving negative controls.
def rcCreditObj : PayloadId := PayloadId.mk 9
def rcCredit1 : Credit :=
  { id := CreditId.mk 1, objectId := rcCreditObj, target := .storedForPublication,
    owner := some (OwnerId.mk 1), consumed := false }
def rcCredit2 : Credit :=
  { id := CreditId.mk 2, objectId := rcCreditObj, target := .slotPublication,
    owner := some (OwnerId.mk 2), consumed := false }
def rcLedger : CreditLedger := { credits := [rcCredit1, rcCredit2] }
def rcLedgerTeardown : CreditLedger := rcLedger.teardown
def rcSwappedLedger : CreditLedger := { credits := [rcCredit2, rcCredit1] }

def rcCreditRecord : String :=
  s!"rc|role=model-behavior|case=credit-teardown|credits={rcLedger.credits.length}|sameObject={rcLedger.credits.map Credit.objectId == [rcCreditObj, rcCreditObj]}|ids={rcLedger.credits.map (fun c => c.id.val)}|teardownIds={rcLedgerTeardown.credits.map (fun c => c.id.val)}|teardownConsumed={rcLedgerTeardown.credits.map (fun c => c.consumed)}|teardownOwnersCleared={rcLedgerTeardown.credits.all (fun c => c.owner == none)}|residualLive={rcLedgerTeardown.residualLiveCount}|idempotent={rcLedgerTeardown.teardown == rcLedgerTeardown}|swappedIds={rcSwappedLedger.credits.map (fun c => c.id.val)}|swappedDiffers={decide (rcSwappedLedger.credits.map (fun c => c.id.val) ≠ rcLedger.credits.map (fun c => c.id.val))}"

example : ∀ r : HandoffResult,
    ¬ HandoffStep .owned true rcCredit (OwnerId.mk 1)
      { objInitial with refs := 0, pins := 0, marked := true, initialized := true } r := by
  intro r h
  exact handoff_owned_accept_requires_authority (credit := rcCredit)
    (owner := OwnerId.mk 1) (r := r) (s :=
      { objInitial with refs := 0, pins := 0, marked := true, initialized := true })
    (by decide) (by decide) h

example : CreditId.mk 1 ≠ CreditId.mk 2 := by decide
example : ∀ r : HandoffResult,
    ¬ HandoffStep .borrowed true (CreditId.mk 1) (OwnerId.mk 1)
      { objInitial with marked := false } r := by
  intro r h
  exact handoff_unmarked_publish_refused (credit := CreditId.mk 1) (owner := OwnerId.mk 1)
    (s := { objInitial with marked := false }) (r := r) (by decide) h

-- C10 effects and single-field fast-path negative controls.
def rcEffectRecord : String :=
  s!"rc|role=model-behavior|case=effects-fastpath|leanInvokeLocked={Effect.leanInvoke.forbiddenUnderLock}|leanAllocLocked={Effect.leanAllocate.forbiddenUnderLock}|finalDropLocked={Effect.leanFinalizingDrop.forbiddenUnderLock}|wakeResolveLocked={Effect.wakeResolve.forbiddenUnderLock}|nativeAllocLocked={Effect.nativeAllocate.forbiddenUnderLock}|nativeOwnershipLocked={Effect.nativeOwnership.forbiddenUnderLock}|ownershipFastPath={Effect.nativeOwnership.forbiddenOnFastPath}|finalDropFastPath={Effect.leanFinalizingDrop.forbiddenOnFastPath}|badInvokesLean={badFastInvokesLean.invokesLean}|badHeldLock={badFastHeldLock.runsWhileNativeLockHeld}|badDrops={badFastDrops.dropsReference}|badTakesLock={badFastTakesLock.takesNativeLock}|badAllocates={badFastAllocates.allocates}|badControlCell={badFastControlCell.createsControlCell}|badDropEffectCount={badFastDropEffect.effects.length}|offerOwnershipWork={spscOfferFast.ownershipWork}|coordLocked={mpscCoordinatorLocked.runsWhileNativeLockHeld}"

example : ¬ badFastInvokesLean.FastPath := fast_path_invokes_lean_rejected
example : ¬ badFastHeldLock.FastPath := fast_path_held_lock_rejected
example : ¬ badFastDrops.FastPath := fast_path_drops_rejected
example : ¬ badFastTakesLock.FastPath := fast_path_takes_lock_rejected
example : ¬ badFastAllocates.FastPath := fast_path_allocates_rejected
example : ¬ badFastControlCell.FastPath := fast_path_control_cell_rejected
example : ¬ badFastForeignCallback.FastPath := fast_path_foreign_callback_rejected
example : ¬ badFastDropEffect.FastPath := fast_path_drop_effect_rejected
example : ¬ (∃ t, ThreadStep .finalizingDrop
    { threadingInitial with holdingNativeLock := true } t) := by
  rintro ⟨t, ht⟩
  exact finalizing_drop_under_lock_refused _ t (by decide) ht
example : ¬ (∃ t, ThreadStep .allocate
    { threadingInitial with holdingNativeLock := true } t) := by
  rintro ⟨t, ht⟩
  exact allocate_under_lock_refused _ t (by decide) ht
example : ¬ (∃ t, ThreadStep .resolveWake
    { threadingInitial with holdingNativeLock := true } t) := by
  rintro ⟨t, ht⟩
  exact resolve_wake_under_lock_refused _ t (by decide) ht

-- C8 capacity-one channel slice: the record reads the model's computed good terminal and the
-- model's mutated/swapped terminal; compiled examples apply the acceptance and mutant theorems.
example : ChannelSliceAccepted channelSliceGoodOps := channel_good_ops_accepted
example : ¬ ChannelSliceAccepted channelSliceSwappedOps :=
  channel_slice_swapped_mutant_rejected.2.1
example : ¬ ChannelSliceAccepted channelSliceStaleNoticeOps :=
  channel_slice_stale_notice_rejected
example : ¬ ChannelSliceAccepted channelSlicePreunlockOps :=
  channel_slice_preunlock_rejected
example : ¬ ChannelSliceAccepted channelSliceRepeatedBulkOps :=
  channel_slice_repeated_bulk_rejected
example : ¬ ChannelSliceAccepted channelSliceMixedBulkOps :=
  channel_slice_mixed_bulk_rejected
example := @channel_slice_mixed_cancel_retire_accepted
example := @channel_fresh_receive_slice_accepted
example := @channel_fresh_receive_after_unparked_send_witness
example := @channel_slice_accepted_entries_disposed
example := @channel_notice_non_detached_disposition
example := @channel_resolve_notice_partial_stays_detached
example := @channel_resolve_notice_requires_cleanup
example := @channel_cancel_retire_exact_entry
example := @channel_cancel_waiter_preserves_notice_captures
example := @channel_fresh_access_requires_live_preparing
example := @channel_fresh_receive_requires_access
example := @channel_stopped_cleanup_fresh_receive_refused
example := @capacity_one_channel_two_receivers_witness
example := @capacity_one_channel_stop_before_commit_complete
example := @channel_slice_live_owner_terminal_witness
example : channelSliceGoodTerminal.phase = .closed ∧
    channelSliceGoodTerminal.closed = true ∧
    channelSliceGoodTerminal.buffer = [] ∧
    channelSliceGoodTerminal.deliveredPayloads = [(PayloadId.mk 1, WaiterId.mk 1)] ∧
    channelSliceGoodTerminal.consumedCredits = [CreditId.mk 1] ∧
    channelSliceGoodTerminal.phaseOf (WaiterId.mk 0) = some .done ∧
    channelSliceGoodTerminal.phaseOf (WaiterId.mk 1) = some .closed ∧
    channelSliceGoodTerminal.thread.wakeResolutions = 3 := by
  decide
example := @channelInitial_inv
example := @channel_step_inv
example := @channel_reachable_inv
example := @channel_take_requires_runnable_attempt
example := @channel_refused_entry_never_authorizes_take
example := @channel_notice_requires_outstanding_allowed
example := @channel_settle_close_clean
example := @channel_commit_under_lock_no_resolution
example := @channel_resolve_requires_unlock
example := @channel_resolutions_require_unlock
example := @channel_refusal_preserves_commit
example := @channel_resolve_entry_strict_refusal_cleanup
example := @channel_stale_notice_generation_substitution_refused
example : ¬ ChannelSliceAccepted channelSliceStaleCancelRetireOps :=
  channel_slice_stale_cancel_retire_rejected
example : ChannelSliceAccepted channelSliceClosingDrainOps :=
  channel_closing_drain_slice_accepted
example : ¬ ChannelSliceAccepted channelSliceClosingDrainNoTakeOps :=
  channel_closing_drain_without_take_rejected
example := @channel_closing_drain_witness
example := @channel_settle_close_requires_empty_buffer
example := @channel_settle_close_clean
example := @channel_cancel_retire_requires_same_generation_cancelled
example := @channel_repark_requires_old_generation_disposed
example := @channel_fresh_register_closing_requires_buffer

def rcChannelRecord : String :=
  let s := channelSliceGoodTerminal
  let swapped := channelSliceSwappedTerminal
  let closingRun := channelRun? channelInitial channelSliceClosingDrainOps
  let closingNoTakeRun := channelRun? channelInitial channelSliceClosingDrainNoTakeOps
  let staleCancelRun := channelRun? channelInitial channelSliceStaleCancelRetireOps
  let closingOk : Bool := match closingRun with
    | some t => t.phase == .closed && t.closed && t.buffer.isEmpty &&
        t.deliveredPayloads == [(PayloadId.mk 1, WaiterId.mk 0)]
    | none => false
  let closingNoTakeRejected := closingNoTakeRun.isNone
  let staleCancelRejected := staleCancelRun.isNone
  let phaseTag : Option WaiterPhase → String
    | some .closed => "closed"
    | some .done => "done"
    | some .cancelled => "cancelled"
    | some .taken => "taken"
    | some .parked => "parked"
    | some .preparing => "preparing"
    | none => "none"
  let noticeTag : NoticeStatus → String
    | .detached => "detached"
    | .delivered .strictRefused => "delivered:strictRefused"
    | .delivered .accepted => "delivered:accepted"
    | .delivered .fallback => "delivered:fallback"
    | .retired => "retired"
  let wakeNotice := match s.notices with
    | n :: _ => noticeTag n.status
    | [] => "none"
  let closeNotice := match s.notices with
    | _ :: n :: _ => noticeTag n.status
    | _ => "none"
  let routeTag : Option OwnerId × ResolutionOutcome → String
    | (o, .accepted) => s!"accepted:{match o with | some x => x.val | none => 0}"
    | (o, .fallback) => s!"fallback:{match o with | some x => x.val | none => 0}"
    | (o, .strictRefused) => s!"strictRefused:{match o with | some x => x.val | none => 0}"
  let swappedPhase : ClosePhase → String
    | .open => "open"
    | .closing => "closing"
    | .closed => "closed"
  s!"rc|role=model-behavior|case=channel-slice|capacity={s.capacity}|phaseClosed={s.phase == .closed}|closed={s.closed}|bufferCount={s.buffer.length}|committed={s.committedPayloads.map PayloadId.val}|delivered={s.deliveredPayloads.map (fun p => s!"{p.1.val}:{p.2.val}")}|w0={phaseTag (s.phaseOf (WaiterId.mk 0))}|w1={phaseTag (s.phaseOf (WaiterId.mk 1))}|waiterCount={s.waiters.length}|retainedCount={s.retainedCount}|pendingCredits={s.pendingCredits.map CreditId.val}|consumedCredits={s.consumedCredits.map CreditId.val}|stoppedOwners={s.stoppedOwners.map (fun p => s!"{p.1.val}:{p.2.val}")}|refusedOwnerWakes={s.refusedOwnerWakes}|noDetached={s.notices.all (fun n => decide (n.status ≠ .detached))}|entriesDisposed={s.notices.all (fun n => decide (n.status = .detached) || n.captured.all (fun dw => dw.resolution.isSome || dw.retired))}|wakeNotice={wakeNotice}|closeNotice={closeNotice}|resolutionRoute={s.resolutionRoute.map routeTag}|holdingLock={s.thread.holdingNativeLock}|wakeResolutions={s.thread.wakeResolutions}|mixedBulkOps={channelSliceMixedBulkOps.length}|mixedCancelRetireOps={channelSliceMixedCancelRetireOps.length}|freshReceiveOps={channelSliceFreshReceiveOps.length}|closingDrainOps={channelSliceClosingDrainOps.length}|closingDrainNoTakeOps={channelSliceClosingDrainNoTakeOps.length}|staleCancelRetireOps={channelSliceStaleCancelRetireOps.length}|closingDrainOk={closingOk}|closingDrainNoTakeRejected={closingNoTakeRejected}|staleCancelRetireRejected={staleCancelRejected}|swappedPhase={swappedPhase swapped.phase}|swappedBuffer={swapped.buffer.map PayloadId.val}|swappedPending={swapped.pendingCredits.map CreditId.val}|swappedDelivered={swapped.deliveredPayloads.length}"

-- C7 identity-keyed I/O histories: the record and compiled checks read the model's reachable
-- positive sample and the pure reference capability instance.
def rcIOSwappedKey : RequestKey := { ioKey1 with tokenId := TokenId.mk 99 }
def rcIOTerminalSample : IoSeamState :=
  { ioSeamInitial with
    requests := [{ key := ioKey2, bound := 4, status := .terminal .cancelled,
                   bufferReleased := false, backendRetired := false }]
    terminalEvents := [(ioKey2, .cancelled)] }
example : ¬ (∃ u, IoSeamStep (.terminal ioKey2 (.readCompleted 0 false))
    rcIOTerminalSample u) := by
  have h := io_stale_identity_completion_refused rcIOTerminalSample ioKey2
    (.readCompleted 0 false) (by decide)
  exact h.1
example := @io_reachable_positive_sample
example : ioReachableSample.requestStatusOf rcIOSwappedKey = none := by decide
example : ioKey1.requestId ≠ ioKey2.requestId := by decide
example : ioReachableSample.countProjection.submitted = 2 := by decide
example : ioReachableSample.countProjection.pending = 1 := by decide
example : ioReachableSample.countProjection.terminal = 1 := by decide
example : ioReachableSample.clock = 0 ∧ ioReachableSample.timers = [] ∧
    ioReachableSample.loopWakePending = false ∧ ioReachableSample.loopWakeCoalesced = 0 ∧
    ioReachableSample.readiness.all (fun r => r.active = false) = true ∧
    ioReachableSample.requestStatusOf ioKey1 = some (.terminal .cancelled) ∧
    ioReachableSample.requestStatusOf ioKey2 = some .pending ∧
    ioReachableSample.bufferReleasedOf ioKey1 = true ∧
    ioReachableSample.backendRetiredOf ioKey1 = true ∧
    (ioReachableSample.requests.find? (fun e => e.key = ioKey1)).map
      (fun e => e.physicalAck) = some true := by
  decide
example := io_timer_stale_cancel_refused (s := ioSeamInitial) (tid := TimerId.mk 0)
  (gen := Generation.mk 0) (tok := TokenId.mk 0) (by
    intro tm hmem
    simp [ioSeamInitial] at hmem)
example := @io_timer_current_cancel_witness
example := @referenceSeam_lawful
example := @referenceSeam_accepts_each_method
example := @capability_write_submission_event
example := @capability_accept_connect_submission_event
example := @capability_write_terminal_shape_locked
example := @capability_every_outcome_method_agrees
example := @capability_success_existentials_reachable
example := @capability_wrong_refusal_adapter_rejected
example := @capability_wrong_event_adapter_rejected
example := @capability_unrelated_readiness_adapter_rejected
example := @capability_timer_arm_due
example := @capability_refusal_state_justified
example := @capability_zero_duration_timer_seam_rejected
example := @capability_always_closed_cancel_seam_rejected
example := @capability_unreachable_success_seam_rejected
example := @capability_ignored_read_handle_argument_rejected
example := @capability_ignored_cancel_token_argument_rejected
example := @ioSeam_handles_id_unique
example := @ioSeam_no_duplicate_handle_id
example := @io_accept_completed_requires_fresh_or_reserved
example := @io_accept_completed_listener_self_refused
example := @io_accept_reserved_child_witness
example := @io_accept_completed_claims_child
example := @io_accept_completed_claimed_child_refused
example := @io_register_claimed_child_consumes_claim
example := @io_register_reserved_child_refused
example := @io_unrelated_registration_preserves_claimed_child
example := @io_dispose_claim_releases_child
example := @io_two_distinct_accept_children_witness
example := @io_duplicate_accept_child_rejected_witness
example := @io_reserved_child_direct_register_refused_witness
example := @io_claim_disposal_witness
example := @capability_bind_admitted_excludes_claimed
example := @capability_claimed_child_bind_mutant_rejected
example := @io_authorized_child_install_witness
example := @capability_child_claim_bind_controls
example := @reference_listener_accept_child_path
example := @reference_stream_connect_completed_path
example := @reference_write_suffix_path
example := @reference_cancel_lifecycle_path
example := @reference_readiness_reuse_path
example := @reference_timer_rearm_path
example := @reference_wake_clock_path
example := @reference_io_linked_witness
example := @referenceSeam_wake_and_clock_witness

def rcIoSeamRecord : String :=
  let s := ioReachableSample
  let c := s.countProjection
  let statusTag : Option IoRequestStatus → String
    | some .pending => "pending"
    | some .cancelRequested => "cancelRequested"
    | some (.terminal .cancelled) => "terminal:cancelled"
    | some (.terminal _) => "terminal:other"
    | none => "none"
  let phaseTag : Option IoPhase → String
    | some .open => "open"
    | some .closing => "closing"
    | some .closed => "closed"
    | none => "none"
  let ack := match s.requests.find? (fun e => e.key = ioKey1) with
    | some e => e.physicalAck
    | none => false
  s!"rc|role=model-behavior|case=io-seam|submitted={c.submitted}|pending={c.pending}|cancelRequested={c.cancelRequested}|terminal={c.terminal}|k1Status={statusTag (s.requestStatusOf ioKey1)}|k2Status={statusTag (s.requestStatusOf ioKey2)}|swappedStatus={statusTag (s.requestStatusOf rcIOSwappedKey)}|handlePhase={phaseTag (s.handlePhaseOf ioSampleHandle)}|bufferReleased={s.bufferReleasedOf ioKey1}|backendRetired={s.backendRetiredOf ioKey1}|physicalAck={ack}|clock={s.clock}|timeoutCount={s.timers.length}|wakePending={s.loopWakePending}|wakeCoalesced={s.loopWakeCoalesced}|readinessObs={s.readinessObservations}|readinessActive={s.readiness.any (fun r => r.active)}|terminalEvents={s.terminalEvents.length}|terminalKeysUnique={decide ((s.terminalEvents.map Prod.fst).Nodup)}|duplicateHandleId={s.hasDuplicateHandleId}|reservedChildren={s.reservedChildren.length}|claimedChildren={s.claimedChildren.length}"

-- C11 quantified transition properties with positive reachability of their premises.
example : ClosePhase.rank mailboxInitial.phase ≤ ClosePhase.rank mailboxInitial.close.phase :=
  close_phase_monotone (MailboxStep.close mailboxInitial)

example {op : MailboxOp} {m m' : MailboxState} (h : MailboxStep op m m') :
    ClosePhase.rank m.phase ≤ ClosePhase.rank m'.phase :=
  close_phase_monotone h

example : ∃ m : MailboxState, MailboxReachable m ∧ m.phase = .closing ∧ m.settled = 0 := by
  refine ⟨(mailboxInitial.offer.1).close, ?_, by decide, by decide⟩
  exact MailboxReachable.close (MailboxReachable.offer MailboxReachable.init)

example : ∃ ops : List MailboxOp,
    MailboxTrace mailboxInitial ops ((mailboxInitial.offer.1).close) := by
  exact mailbox_reachable_trace
    (MailboxReachable.close (MailboxReachable.offer MailboxReachable.init))

example (n : Nat) (pos : 0 < n) :
    ∃ q : QueueState, QueueReachable q ∧ q.capacity = n ∧ QueueInv q := by
  rcases queue_any_positive_capacity_witness n pos with ⟨q, _, hr, hcap, hinv⟩
  exact ⟨q, hr, hcap, hinv⟩

example : ∃ q : QueueState, QueueReachable q ∧ ¬ QueueInv q.mutateDrainOrder := by
  rcases queue_order_mutation_rejected_preserving_totals with ⟨q, hr, _, _, _, _, hnot⟩
  exact ⟨q, hr, hnot⟩

example : ∃ q : QueueState, QueueReachable q ∧ ¬ QueueInv q.mutateDrainIdentity := by
  rcases queue_identity_mutation_rejected_preserving_totals with ⟨q, hr, _, _, _, _, hnot⟩
  exact ⟨q, hr, hnot⟩

example : ∀ {m : MutexState}, MutexReachable m → m.held.length ≤ 1 :=
  fun h => mutex_at_most_one_holder h

example : ∃ m : MutexState, MutexReachable m ∧ m.held.length = 1 := by
  rcases mutex_matched_witness with ⟨r, m1, m2, hr1, hr2, acq, hheld, hlen, rel, h2, hrel⟩
  exact ⟨m1, hr1, hlen⟩

example : ResourceReachable resourceInitial.closeResource :=
  ResourceReachable.closeResource ResourceReachable.init

example : (resourceInitial.closeResource.repeatOffers true 3).closed = true :=
  (resource_closed_sticky_across_retries resourceInitial.closeResource (by decide) true 3).1

-- C11 mailbox public mapping and reopen mutant behavior.
def rcMailboxPublicRecord : String :=
  let m0 := mailboxInitial
  let mClosed := m0.close
  let closeTake := mClosed.take.2
  let publicCloseTake := mClosed.publicTakeOutcome closeTake
  let mBuffered := (m0.offer).1
  let mBufferedClosed := mBuffered.close
  let drainTake := mBufferedClosed.take.2
  let mDrained := mBufferedClosed.take.1
  let secondTake := mDrained.take.2
  let publicSecond := mDrained.publicTakeOutcome secondTake
  let mReopen := mBufferedClosed.reopenMutant
  let takeTag : TakeOutcome → String
    | .item => "item"
    | .empty => "empty"
    | .closed => "closed"
  let phaseTag : ClosePhase → String
    | .open => "open"
    | .closing => "closing"
    | .closed => "closed"
  s!"rc|role=model-behavior|case=mailbox-public|closePhase={phaseTag mClosed.phase}|closeTake={takeTag closeTake}|publicCloseTake={takeTag publicCloseTake}|drainTake={takeTag drainTake}|secondTake={takeTag secondTake}|publicSecondTake={takeTag publicSecond}|beforeSettlePhase={phaseTag mDrained.phase}|reopenPhase={phaseTag mReopen.phase}|reopenMonotone={decide (ClosePhase.rank mBufferedClosed.phase ≤ ClosePhase.rank mReopen.phase)}|reopenBreaksInv={decide (mReopen.closedOnce && (mReopen.phase == .open))}|repeatCloseNoop={decide (mBufferedClosed.close = mBufferedClosed)}"

-- C11 queue ghost identity, capacity and order/identity mutations.
def rcQueuePayloadA : PayloadId := PayloadId.mk 1
def rcQueuePayloadB : PayloadId := PayloadId.mk 2

def rcQueueHistoryDetector (q : QueueState) : Bool :=
  q.drainedItems ++ q.items == q.offeredItems

def rcQueueRecord : String :=
  let q0 := queueOfCapacity 4
  let qAB := ((q0.offer rcQueuePayloadA).1.offer rcQueuePayloadB).1
  let q1 := (qAB.takeItem).state
  let q2 := (q1.takeItem).state
  let qOrder := q2.mutateDrainOrder
  let qId := q2.mutateDrainIdentity
  let qCap1 := ((queueOfCapacity 1).offer rcQueuePayloadA).1
  let zeroRefused := match queueCreate 0 with
    | .refused .invalid => true
    | _ => false
  s!"rc|role=model-behavior|case=queue-identity|fifoOrder={q2.drainedItems.map PayloadId.val}|orderMutantOrder={qOrder.drainedItems.map PayloadId.val}|identityMutantOrder={qId.drainedItems.map PayloadId.val}|orderTotalsSame={decide (qOrder.length = q2.length ∧ qOrder.drained = q2.drained ∧ qOrder.accepted = q2.accepted)}|orderHistoryMatches={rcQueueHistoryDetector qOrder}|identityTotalsSame={decide (qId.length = q2.length ∧ qId.drained = q2.drained ∧ qId.accepted = q2.accepted)}|identityHistoryMatches={rcQueueHistoryDetector qId}|capacityOneFull={(qCap1.offer rcQueuePayloadB).2 == .full}|zeroCreateRefused={zeroRefused}|acceptedCount={q2.accepted}|drainedCount={q2.drained}|bufferLength={q2.length}"

-- C11 matched-rights mutex versus net-count bound.
def rcMutexRight1 : MutexRight := { id := AcquisitionId.mk 1, actor := OwnerId.mk 7 }
def rcMutexRight2 : MutexRight := { id := AcquisitionId.mk 2, actor := OwnerId.mk 9 }

def rcMutexRecord : String :=
  let s0 := SemState.initial 1
  let s1 := s0.release
  let sa := s1.acquire
  let sb := sa.1.acquire
  let m0 := mutexInitial
  let mAcq := m0.acquireRight rcMutexRight1.id rcMutexRight1.actor
  let mSecond := mAcq.1.acquireRight rcMutexRight2.id rcMutexRight2.actor
  let mRel := mAcq.1.releaseRight rcMutexRight1.id rcMutexRight1.actor
  let mUnmatched := m0.releaseRight rcMutexRight2.id rcMutexRight2.actor
  s!"rc|role=model-behavior|case=mutex-matched|oldReleasePermits={s1.permits}|oldFirstAccept={sa.2}|oldSecondAccept={sb.2}|oldAcquired={sb.1.acquired}|oldReleased={sb.1.released}|oldOutstanding={sb.1.outstanding}|oldPermits={sb.1.permits}|matchedFirstAccept={mAcq.2}|matchedHeldAfterFirst={mAcq.1.held.length}|matchedSecondAccept={mSecond.2}|matchedHeldAfterSecond={mSecond.1.held.length}|matchedReleaseAccept={mRel.2}|matchedHeldAfterRelease={mRel.1.held.length}|matchedReleasedCount={mRel.1.released.length}|unmatchedReleaseAccept={mUnmatched.2}|unmatchedHeldAfter={mUnmatched.1.held.length}|twoHeldLength={badMutexTwoHeld.held.length}"

-- C11 resource-generation sticky refusal behavior.
def rcRefusalTag : RefusalClass → String
  | .backpressure => "backpressure"
  | .closed => "closed"
  | .wouldBlock => "wouldBlock"
  | .busy => "busy"
  | .invalid => "invalid"
  | .attemptFailed => "attemptFailed"
  | .unrecoverable => "unrecoverable"

def rcOutcomeUnitTag : Outcome Unit → String
  | .ok () => "ok"
  | .refused r => rcRefusalTag r

def rcRefusalRecord : String :=
  let sClosed := resourceInitial.closeResource
  let sPressure := resourceInitial.withPressure
  let sAttempt := resourceInitial.withAttemptFailed
  let sPerm := resourceInitial.permanentFail
  let sRetry := sClosed.repeatOffers true 3
  let sRetryTake := sClosed.repeatTakes 2
  s!"rc|role=model-behavior|case=refusal-sticky|closedOffer={rcOutcomeUnitTag (sClosed.offer true).2}|closedTake={rcOutcomeUnitTag sClosed.take.2}|closedRetryOffer={rcOutcomeUnitTag (sRetry.offer true).2}|closedRetryTake={rcOutcomeUnitTag sRetryTake.take.2}|sameGeneration={decide (sRetry.generation = sClosed.generation ∧ sRetryTake.generation = sClosed.generation)}|newGenerationOffer={rcOutcomeUnitTag (sClosed.newGeneration.offer true).2}|newGenerationAdvanced={decide (sClosed.newGeneration.generation.val = sClosed.generation.val + 1)}|invalidOffer={rcOutcomeUnitTag (resourceInitial.offer false).2}|correctedOffer={rcOutcomeUnitTag (resourceInitial.offer true).2}|pressureOffer={rcOutcomeUnitTag (sPressure.offer true).2}|pressureTake={rcOutcomeUnitTag sPressure.take.2}|relievedTake={rcOutcomeUnitTag (sPressure.relievePressure.take).2}|attemptFailureOffer={rcOutcomeUnitTag (sAttempt.offer true).2}|newAttemptOffer={rcOutcomeUnitTag (sAttempt.newAttempt.offer true).2}|permanentOffer={rcOutcomeUnitTag (sPerm.offer true).2}|permanentTake={rcOutcomeUnitTag sPerm.take.2}|permanentNewGeneration={rcOutcomeUnitTag (sPerm.newGeneration.offer true).2}|closedSticky={RefusalClass.closed.isSticky}|attemptRecoverable={RefusalClass.attemptFailed.isRecoverable}|takeEmptyClass={match TakeOutcome.empty.refusal? with | some r => rcRefusalTag r | none => "none"}|takeClosedClass={match TakeOutcome.closed.refusal? with | some r => rcRefusalTag r | none => "none"}"

-- C12 trusted-base categories, obligation specifications and the shared trace-refinement criterion.
example : assumptionRegister.length = 12 := by decide
example : obligationRegister.length = 8 := by decide
example :
    (assumptionRegister.filter (fun a => assumptionClass a == .platformGuarantee)).length = 5 := by
  decide
example :
    (assumptionRegister.filter (fun a => assumptionClass a == .implementationDuty)).length = 4 := by
  decide
example :
    (assumptionRegister.filter (fun a => assumptionClass a == .optionalAdapter)).length = 3 := by
  decide
example : traceRefinementCriterion.Valid = true := traceRefinementCriterion_holds
example : badTraceRefinementCriterion.Valid = false := badTraceRefinementCriterion_rejected
example (o : ObligationId) :
    (obligationSpec o).assumptions ≠ [] ∧ (obligationSpec o).observableEvents ≠ [] :=
  obligationSpecs_nonempty o
example (o : ObligationId) :
    (obligationSpec o).criterion = traceRefinementCriterion :=
  obligationSpecs_share_criterion o
example (o : ObligationId) : o ∈ obligationRegister := obligationRegister_complete o
example : policyBoundaryTakeoverMutant.nativeDecisions = 1 := rfl
example : ¬ PolicyBoundaryInv policyBoundaryTakeoverMutant := policyBoundary_takeover_mutant_breaks

def rcAssumptionClassTag : AssumptionClass → String
  | .platformGuarantee => "platformGuarantee"
  | .implementationDuty => "implementationDuty"
  | .optionalAdapter => "optionalAdapter"

def rcResponsibleLayerTag : ResponsibleLayer → String
  | .leanModel => "leanModel"
  | .leanWrapper => "leanWrapper"
  | .nativeCore => "nativeCore"
  | .nativeShim => "nativeShim"
  | .backendAdapter => "backendAdapter"

def rcTrustedBaseRecord : String :=
  let reg := assumptionRegister
  let platform := reg.filter fun a => assumptionClass a == .platformGuarantee
  let implementation := reg.filter fun a => assumptionClass a == .implementationDuty
  let optional := reg.filter fun a => assumptionClass a == .optionalAdapter
  let specAssumptions := obligationRegister.map fun o => (obligationSpec o).assumptions.length
  let specEvents := obligationRegister.map fun o => (obligationSpec o).observableEvents.length
  let specLayers := obligationRegister.map fun o =>
    rcResponsibleLayerTag (obligationSpec o).responsibleLayer
  let sharedCriterion := obligationRegister.all fun o =>
    (obligationSpec o).criterion == traceRefinementCriterion
  let nonEmpty := obligationRegister.all fun o =>
    ((obligationSpec o).assumptions.length > 0) &&
      ((obligationSpec o).observableEvents.length > 0)
  let undischarged := obligationRegister.all fun o => obligationDischarged o == false
  let progressSafety := obligationRegister.filter fun o =>
    decide (.progressFairnessPremise ∈ (obligationSpec o).assumptions)
  s!"rc|role=model-behavior|case=trusted-base|assumptions={reg.length}|obligations={obligationRegister.length}|platform={platform.length}|implementation={implementation.length}|optional={optional.length}|specAssumptions={specAssumptions}|specEvents={specEvents}|specLayers={specLayers}|sharedCriterion={sharedCriterion}|criterionValid={traceRefinementCriterion.Valid}|nonEmpty={nonEmpty}|undischarged={undischarged}|progressInSafety={progressSafety.length}"

#eval IO.println rcSemRecord
#eval IO.println rcMailboxRecord
#eval IO.println rcWakeRecord
#eval IO.println rcHandoffRecord
#eval IO.println rcRingABRecord
#eval IO.println rcWakeProtoRecord
#eval IO.println rcArmRecord
#eval IO.println rcSlotRecord
#eval IO.println rcGuardsRecord
#eval IO.println rcCreditRecord
#eval IO.println rcEffectRecord
#eval IO.println rcChannelRecord
#eval IO.println rcIoSeamRecord
#eval IO.println rcMailboxPublicRecord
#eval IO.println rcQueueRecord
#eval IO.println rcMutexRecord
#eval IO.println rcRefusalRecord
-- Common-history rejection and pending-commit/order/projection checks.
example : ∀ abs, ¬ HistoryAccepted historyDuplicateCompletion abs :=
  history_duplicate_completion_rejected
example : ∀ abs, ¬ HistoryAccepted historyMismatchedCompletion abs :=
  history_mismatched_completion_rejected
example : ∀ abs, ¬ HistoryAccepted historyWrongCredit abs :=
  history_wrong_credit_pairing_rejected
example : ∀ abs, ¬ HistoryAccepted historyReversedFifo abs :=
  history_reversed_fifo_rejected
example : ∀ abs, ¬ HistoryAccepted historyInventoryClose abs :=
  history_invented_close_rejected
example : ∀ abs, ¬ HistoryAccepted historySubmitAfterClose abs :=
  history_submit_after_close_rejected
example {a : AbstractCall} {s t : HistoryState} {key : RequestId}
    (h : HistoryStep a s t) (hop : a.op = .submit key) (hres : a.result = .submitted key) :
    s.closed = false :=
  history_submit_requires_open h hop hres
example {a : AbstractCall} {s t : HistoryState} {key : RequestId}
    (h : HistoryStep a s t) (hop : a.op = .submit key) (hres : a.result = .submitted key)
    (closed : s.closed = true) : False := by
  have hopen := history_submit_requires_open h hop hres
  rw [closed] at hopen
  cases hopen
example :
    HistoryStep
      { id := CallId.mk 0, op := .submit (RequestId.mk 1), actor := OwnerId.mk 1,
        recipient := OwnerId.mk 1, result := .submitted (RequestId.mk 1) }
      historyInitial { historyInitial with submittedKeys := [RequestId.mk 1] } := by
  exact HistoryStep.submit (s := historyInitial) (key := RequestId.mk 1) rfl rfl
    (by decide) (by decide) rfl rfl
example : ∀ abs, ¬ HistoryAccepted historyRefusalEffectful abs :=
  history_refusal_effectful_rejected
example := @history_refusal_transition_witness
example : ∃ abs, HistoryAccepted historyClosedTakeEmptyRefusal abs :=
  history_closed_take_empty_refusal_witness
example : ∀ abs, ¬ HistoryAccepted historyClosedTakeBuffered abs :=
  history_closed_take_buffered_rejected
example : ∀ abs, ¬ HistoryAccepted historyCompletionWrongCredit abs :=
  history_completion_wrong_credit_rejected
example : ∀ abs, ¬ HistoryAccepted historyCompletionCreation abs :=
  history_completion_creation_rejected
example : ∀ abs, ¬ HistoryAccepted historySubmitEffect abs :=
  history_submit_effect_rejected
example : ∀ abs, ¬ HistoryAccepted historySubmitConsumedTransfer abs :=
  history_submit_consumed_transfer_rejected
example : ∀ abs, ¬ HistoryAccepted historyCloseCommitOverlapSubmit abs :=
  history_close_commit_overlap_submit_rejected
example : ∀ abs, ¬ HistoryAccepted historyPairedTransfer abs :=
  history_paired_transfer_rejected
example := @history_commit_point_binds_linearization
example := @history_closed_take_refusal_requires_empty_queue
example := @history_completion_read_credit_released_once
example := @history_completion_step_releases_bound_read_credit
example := @history_completion_credit_bound_to_submit
example := @history_completion_paired_transfer_free
example := @AbstractTrace.toReplay
example := @AbstractReplay.toTrace
example : concreteHistoryOK historyClosedTakeEmptyRefusal = true := by decide
example : concreteHistoryOK historyCompletionWrongCredit = false := by decide
example : concreteHistoryOK historyCompletionCreation = false := by decide
example : concreteHistoryOK historySubmitEffect = false := by decide
example : concreteHistoryOK historySubmitConsumedTransfer = false := by decide
example : concreteHistoryOK historyCloseCommitOverlapSubmit = false := by decide
example : concreteHistoryOK historyPairedTransfer = false := by decide
example : ∀ abs, ¬ HistoryAccepted historyProjectionMismatch abs :=
  history_projection_disagreement_rejected
example :
    (callProjection .waiterProtocol
      (ConcreteCall.signature
        { id := CallId.mk 0, op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1,
          result := .refused .closed })).waiters =
      [(CallId.mk 0, .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
        OwnerId.mk 1, .refused .closed)] := by decide
example : ∃ abs, HistoryAccepted historyPendingCommit abs :=
  history_pending_commit_witness
example : ∃ abs, HistoryAccepted historyPendingCommit abs ∧
    ∃ abs', HistoryAccepted historyPendingCommitReordered abs' :=
  history_storage_order_irrelevant
example {h : ConcreteHistory} {abs : AbstractExecution} (hacc : HistoryAccepted h abs) :
    HistoryProjections h abs := history_accepted_projects_domains hacc
example :
    HistoryStep
      { id := CallId.mk 4, op := .effect (.lockScope (OwnerId.mk 1)),
        actor := OwnerId.mk 1, recipient := OwnerId.mk 1,
        result := .accepted, effects := [.lockScope (OwnerId.mk 1)], transfers := [] }
      historyInitial historyInitial := by
  exact HistoryStep.effect (s := historyInitial) (e := .lockScope (OwnerId.mk 1))
    rfl rfl rfl rfl (by decide) (by decide)
example := @history_take_requires_fifo_head
example := @history_take_requires_committed_bound_credit
example : ∀ abs, ¬ HistoryAccepted historyFifoHeadSkipped abs :=
  history_fifo_take_skipping_head_rejected
example : ∀ abs, ¬ HistoryAccepted historyRefusedSendBacking abs :=
  history_refused_send_not_backing_rejected
example := @history_terminal_forms_agree
example : ∀ abs, ¬ HistoryAccepted historyDuplicateTerminalAcrossForms abs :=
  history_duplicate_terminal_across_forms_rejected
example := @history_agreeing_terminal_forms_witness
example := @history_completion_transfer_accepted_witness
example : ∃ abs, HistoryAccepted historyCompletionTransferAccepted abs :=
  history_completion_transfer_accepted_witness
example : concreteHistoryOK historyCompletionTransferAccepted = true := by decide
example : concreteHistoryOK historyCompletionFutureTransfer = false := by decide
example : concreteHistoryOK historyCompletionDoubleConsume = false := by decide
example := @history_completion_transfers_prior_and_unique
example : ∀ abs, ¬ HistoryAccepted historyCompletionFutureTransfer abs :=
  history_completion_transfer_future_rejected
example : ∀ abs, ¬ HistoryAccepted historyCompletionDoubleConsume abs :=
  history_completion_double_consume_rejected
example := @history_close_requires_closed_result
example : ∀ abs, ¬ HistoryAccepted historyCloseCompletedResult abs :=
  history_close_completed_result_rejected
example := @history_refused_close_no_cutoff_witness
example := @history_submit_after_close_refused_witness
example := @history_free_effect_restricted
example : ∀ abs, ¬ HistoryAccepted historyFreeDelivery abs :=
  history_free_delivery_refused
example : ∀ abs, ¬ HistoryAccepted historyWrongAllocator abs :=
  history_wrong_allocator_rejected
example := @history_prefix_sorted_event_time
example : ∀ abs, ¬ HistoryAccepted historyPendingCommitBadEffect abs :=
  history_committed_effect_swap_rejected
example := @history_returned_commit_visible_at_commit
example := @history_accepted_storage_permutation
example := @history_transfer_storage_order_irrelevant
example := @history_refusal_state_justified
example : ∀ abs, ¬ HistoryAccepted historyRefusedSendOpen abs :=
  history_refused_send_open_rejected
example := @history_refused_take_without_send_witness
example := @history_projection_replay_excludes_refused_sends
example := @history_projection_retains_completions_and_io_lifecycle
example :
    (callProjection .objectOwnership
      (ConcreteCall.signature
        { id := CallId.mk 0,
          op := .send (PayloadId.mk 1) (CreditId.mk 1) (OwnerId.mk 1),
          actor := OwnerId.mk 2, recipient := OwnerId.mk 1,
          result := .refused .closed })).ownership = [] := by decide
example :
    (callProjection .ioCapabilitySeam
      (ConcreteCall.signature
        { id := CallId.mk 0, op := .submit (RequestId.mk 1), actor := OwnerId.mk 1,
          recipient := OwnerId.mk 1, result := .submitted (RequestId.mk 1),
          transfers := [.creditCreated (CreditId.mk 1) (OwnerId.mk 1)] })).ioLifecycle =
      [(CallId.mk 0, RequestId.mk 1, .submitted (RequestId.mk 1),
        [.creditCreated (CreditId.mk 1) (OwnerId.mk 1)])] := by decide
example := @history_effect_evidence_witness
example : ∃ abs, HistoryAccepted historyEffectEvidence abs :=
  history_effect_evidence_witness.1
example :
    (historyEffectEvidenceAbstract.calls.flatMap
      (fun a => (callProjection .callbackBoundary a.signature).effects)) =
        historyEffectEvidenceExpected := by decide
example :
    (historyEffectEvidence.calls.flatMap
      (fun c => (callProjection .leanPolicyBoundary c.signature).policy)) =
        historyEffectEvidencePolicyExpected := by decide

-- Issue #253 common-history settlement, canonical order, timing, pending, refusal, binding and gate.
example := @history_transfer_free_completion_no_outstanding_credit
example := @history_credited_settlement_has_release
example : ∀ abs, ¬ HistoryAccepted historyMissingReadRelease abs :=
  history_missing_read_release_rejected
example : ∀ abs, ¬ HistoryAccepted historyCreditedCompleteCall abs :=
  history_credited_complete_call_rejected
example : concreteHistoryOK historyMissingReadRelease = false := by decide
example : concreteHistoryOK historyCreditedCompleteCall = false := by decide
example := @canonicalAbstractEvents_perm
example := @canonicalAbstractEvents_ordered
example := @canonicalAbstractEvents_call_id_tie
example := @canonicalAbstractEvents_calls_before_completions
example := @abstractReplay_take
example := @history_ordered_prefix_transfer_folds
example : ∀ abs, ¬ HistoryAccepted historyTieReversedCallId abs :=
  history_tie_reversed_call_id_rejected
example : ∃ abs, HistoryAccepted historyTieLegal abs := history_tie_legal_accepted
example := @history_tie_legal_endpoint_empty
example : ∀ abs, ¬ HistoryAccepted historyCommitBeforeInvocation abs :=
  history_commit_before_invocation_rejected
example : ∀ abs, ¬ HistoryAccepted historyCommitAfterReturn abs :=
  history_commit_after_return_rejected
example : ∃ abs, HistoryAccepted historyEarlyCommitLateReturn abs :=
  history_early_commit_late_return_accepted
example : ∃ abs, HistoryAccepted historyEarlyCommitPendingPrefix abs :=
  history_early_commit_pending_prefix_accepted
example : concreteHistoryOK historyCommitBeforeInvocation = false := by decide
example : concreteHistoryOK historyCommitAfterReturn = false := by decide
example : concreteHistoryOK historyEarlyCommitLateReturn = true := by decide
example : concreteHistoryOK historyEarlyCommitPendingPrefix = true := by decide
example : ∀ abs, ¬ HistoryAccepted historyPendingUncommittedClose abs :=
  history_pending_uncommitted_close_rejected
example : ∀ abs, ¬ HistoryAccepted historyPendingUncommittedSubmit abs :=
  history_pending_uncommitted_submit_rejected
example : concreteHistoryOK historyPendingUncommittedClose = false := by decide
example : concreteHistoryOK historyPendingUncommittedSubmit = false := by decide
example : ∀ abs, ¬ HistoryAccepted historyRefusedTakeBehindHead abs :=
  history_refused_take_behind_head_rejected
example := @history_credit_binding_invariant
example := @history_completion_credit_binding_invariant
example := @history_replay_credit_binding_invariant
example := @history_accepted_prefix_credit_binding
example := @history_accepted_transfer_folds_match_replay
example := @history_completion_no_stranded_request_credit
example := @history_completion_fixture_prefix_states
example := @implementation_refines_applicable_domains
example := @implementation_relation_falsifiable
example := @obligationSpecs_share_history_relation

-- Ownership, pin, credit, batch and teardown composition checks.
example := @slot_credit_bound_live
example := @slot_claim_requires_bound_credit
example := @slot_claim_with_backing_credit_witness
example := @caller_credit_cannot_back_slot
example := @credit_cannot_be_consumed_while_batch_outstanding
example := @batch_shared_credit_consumption_refused
example := @batch_shared_credit_refused
example := @two_batches_distinct_credits_witness
example := @shell_destroy_blocked_while_slot_holds_payload
example := @composed_backing_continuous
example := @composed_live_credit_keeps_payload_obj_live
example := @composed_interchangeable_backing_witness
example := @composed_specific_credit_identity_not_bound
example := @composed_reachable_residual_credit_refs_positive
example := @composed_last_payload_release_with_residual_credit_refused
example := @composed_credit_creation_requires_live_payload_root
example := @composed_last_release_residual_credit_refused_witness
example := @composed_residual_credit_refs_witness
example := @composed_teardown_finish_inv
example := @composed_teardown_finish_step_inv
example := @composed_teardown_finish_requires_quiescent
example := @composed_raw_teardown_claim_not_legal_step
example {c d : ComposedOwnership} (st : ComposedStep .teardownFinish c d)
    (hinv : ComposedInv c) : ComposedInv d :=
  composed_teardown_finish_step_inv st hinv
example {c : ComposedOwnership} (hnot : ¬ TeardownQuiescent c) :
    ¬ ∃ d : ComposedOwnership, ComposedStep .teardownFinish c d :=
  composed_raw_teardown_claim_not_legal_step hnot
example := @composed_teardown_writer_handoff_witness
example := @composed_teardown_extraction_finish_witness
example := @composed_raw_teardown_claimed_breaks_inv
example := @composed_shell_destroy_then_claim_refused
example := @unpin_allowed_after_destroy
example := @pin_return_after_destroy_witness
example := @zero_ref_access_refused
example := @zero_ref_unpinned_access_refused
example := @consumed_target_creation_refused
example := @nonconsumed_target_creation_witness
example (validInput : Bool) (n : Nat) :
    ((resourceInitial.permanentFail.repeatOffers validInput n).offer validInput).2 =
      .refused .unrecoverable := by
  have h := resource_permanent_failure_no_success_same_generation
    resourceInitial.permanentFail (by decide) (by decide) validInput n
  exact h.2.2.2.2.2.2.1

def rcNewEvidenceRecord : String :=
  let totalsEqual := decide (historyTotals historyGood = historyTotals historyWrongRecipient ∧
    historyTotals historyGood = historyTotals historyReorderedNonoverlap)
  let shapes := IoRequestKind.listenerAccept.acceptsTerminal (.acceptCompleted (HandleId.mk 2)) 4 &&
    IoRequestKind.streamConnect.acceptsTerminal .connectCompleted 4 &&
    !(IoRequestKind.streamRead.acceptsTerminal (.writeCompleted 1 999) 4) &&
    !(IoRequestKind.streamRead.acceptsTerminal (.failed .wouldBlock) 4)
  let fifoRejected := concreteHistoryOK historyFifoHeadSkipped == false
  let refusedBackingRejected := concreteHistoryOK historyRefusedSendBacking == false
  let closeResultRejected := concreteHistoryOK historyCloseCompletedResult == false
  let badEffectRejected := concreteHistoryOK historyPendingCommitBadEffect == false
  let refusedCloseOpen := concreteHistoryOK historyRefusedCloseThenSubmit == true
  let submitAfterCloseRefused := concreteHistoryOK historySubmitAfterCloseRefused == true
  let refusedTakeEmpty := concreteHistoryOK historyRefusedTakeEmpty == true
  let completionTransferAccepted := concreteHistoryOK historyCompletionTransferAccepted == true
  let completionFutureRejected := concreteHistoryOK historyCompletionFutureTransfer == false
  let completionDoubleConsumeRejected := concreteHistoryOK historyCompletionDoubleConsume == false
  let completionWrongCreditRejected := concreteHistoryOK historyCompletionWrongCredit == false
  let completionCreationRejected := concreteHistoryOK historyCompletionCreation == false
  let submitEffectRejected := concreteHistoryOK historySubmitEffect == false
  let submitConsumedTransferRejected :=
    concreteHistoryOK historySubmitConsumedTransfer == false
  let closeCommitOverlapRejected := concreteHistoryOK historyCloseCommitOverlapSubmit == false
  let closedTakeEmptyAccepted := concreteHistoryOK historyClosedTakeEmptyRefusal == true
  let pairedTransferRejected := concreteHistoryOK historyPairedTransfer == false
  s!"rc|role=model-behavior|case=post-r228-evidence|goodCalls={historyGood.calls.length}|badCalls={historyWrongRecipient.calls.length}|reorderedCalls={historyReorderedNonoverlap.calls.length}|totalsEqual={totalsEqual}|goodLinearization={historyGoodAbstract.calls.map (fun a => a.linAt)}|channelSliceOps={channelSliceGoodOps.length}|terminalShapes={shapes}|obligationsOpen={obligationRegister.all fun o => obligationDischarged o == false}|historyFifoRejected={fifoRejected}|historyRefusedBackingRejected={refusedBackingRejected}|historyCloseResultRejected={closeResultRejected}|historyBadEffectRejected={badEffectRejected}|historyRefusedCloseOpen={refusedCloseOpen}|historySubmitAfterCloseRefused={submitAfterCloseRefused}|historyRefusedTakeEmpty={refusedTakeEmpty}|completionTransferAccepted={completionTransferAccepted}|completionFutureRejected={completionFutureRejected}|completionDoubleConsumeRejected={completionDoubleConsumeRejected}|completionWrongCreditRejected={completionWrongCreditRejected}|completionCreationRejected={completionCreationRejected}|submitEffectRejected={submitEffectRejected}|submitConsumedTransferRejected={submitConsumedTransferRejected}|closeCommitOverlapRejected={closeCommitOverlapRejected}|closedTakeEmptyAccepted={closedTakeEmptyAccepted}|pairedTransferRejected={pairedTransferRejected}"

#eval IO.println rcTrustedBaseRecord
#eval IO.println rcNewEvidenceRecord

-- Read-replay slice: concrete histories, negatives, storage permutation and legal seam steps.
example : ReadHistoryAccepted readCancelWinHistory := read_cancel_win_history_accepted
example : ReadHistoryAccepted readCompletionWinHistory := read_completion_win_history_accepted
example : ReadHistoryAccepted readDualTerminalHistory := read_dual_terminal_history_accepted
example : ReadHistoryAccepted (readStoragePermuted readCancelWinHistory) :=
  read_cancel_win_storage_perm_accepted
example : ¬ ReadHistoryAccepted readDuplicateTerminalHistory := read_duplicate_terminal_rejected
example : ¬ ReadHistoryAccepted readSwappedTokenHistory := read_swapped_token_rejected
example : ¬ ReadHistoryAccepted readStaleGenerationHistory := read_stale_generation_rejected
example : ¬ ReadHistoryAccepted readCompletionBeforeSubmitHistory :=
  read_completion_before_submit_rejected
example : ¬ ReadHistoryAccepted readWrongTerminalKindHistory := read_wrong_terminal_kind_rejected
example : ¬ ReadHistoryAccepted readReleaseBeforeAckHistory := read_release_before_ack_rejected
example : ¬ ReadHistoryAccepted readDuplicateCreditHistory := read_duplicate_credit_rejected
example : ¬ ReadHistoryAccepted readFutureCreditHistory := read_future_credit_rejected
example : ¬ ReadHistoryAccepted readPostCloseSubmitHistory := read_post_close_submit_rejected
example : readCallStructureOK readFutureCreditHistory = true := by decide
example : readPrefixOKB (readSortedActions readFutureCreditHistory) readInitialState
    readFutureCreditHistory = false := by decide
example :
    (match readInitialState.runPrefix (readSortedActions readFutureCreditHistory) 2 with
     | some rs =>
         let snap := readFutureCreditHistory.concreteSnapshotAt
           (prefixKey (readSortedActions readFutureCreditHistory) 2)
         decide (rs.projection ≠ snap) &&
         decide (rs.projection.liveKey = snap.liveKey) &&
         decide (rs.projection.status = snap.status) &&
         decide (rs.projection.bufferAuthority = false) &&
         decide (snap.bufferAuthority = true) &&
         decide (rs.projection.physicalAck = snap.physicalAck) &&
         decide (rs.projection.residualDebt = snap.residualDebt) &&
         decide (rs.projection.handlePhase = snap.handlePhase)
     | none => false) = true := by
  decide
example : (readInitialState.runPrefix (readSortedActions readFutureCreditHistory) 3).isSome = true := by
  decide
example : (readInitialState.runPrefix (readSortedActions readFutureCreditHistory) 4) = none := by
  decide
example :
    (match readInitialState.runPrefix (readSortedActions readFutureCreditHistory) 3 with
     | some rs => (ioSeamApply? (.bufferReleased readKey) rs.seam).isSome
     | none => false) = true := by
  decide
example : readCallStructureOK readPostCloseSubmitHistory = true := by decide
example : readPrefixOKB (readSortedActions readPostCloseSubmitHistory) readInitialState
    readPostCloseSubmitHistory = false := by decide
example := @ioSeamApply?_sound
example := @readApply?_sound
example := @readReplayTrace_sound
example := @readHistoryAccepted_iff_ordered_replay
example := @readActionKey_inj
example := @sortActions_eq_of_perm
example := @sortActions_perm
example := @sortActions_pairwise
example := @read_order_storage_perm
example := @readPrefixAgreement_iff
example := @readApply?_state_ok
example := @natListLe_trans
example := @natListLe_antisymm
example := @natListLe_total
example := @queueOf_appendQueue_own
example := @queueOf_setQueue_own
example := @read_replay_prefix_agreement
example := @read_replay_endpoint_no_residual_debt
example := @read_storage_permutation_accepted
example := @read_cancel_win_requires_ack_before_release
example := @read_completion_after_cancel_supplies_ack
example := @read_replay_emits_legal_io_steps
example := @read_replay_credit_transition_exact
example : ReadHistoryAccepted readUnfinishedPrefixHistoryA :=
  read_unfinished_prefix_history_accepted.1
example : ReadHistoryAccepted readUnfinishedPrefixHistoryB :=
  read_unfinished_prefix_history_accepted.2
example : ReadHistoryFullyRetired readCancelWinHistory := read_cancel_win_history_fully_retired
example : ReadHistoryFullyRetired readCompletionWinHistory :=
  read_completion_win_history_fully_retired
example : ReadHistoryFullyRetired readDualTerminalHistory :=
  read_dual_terminal_history_fully_retired
example : ∀ final : ReadReplayState,
    readInitialState.run (readSortedActions readCancelWinHistory) = some final →
      final.residualDebt = 0 ∧ final.bufferCredit = none ∧ final.bufferHolder = none :=
  read_cancel_win_history_no_debt
example : ∀ final : ReadReplayState,
    readInitialState.run (readSortedActions readCompletionWinHistory) = some final →
      final.residualDebt = 0 ∧ final.bufferCredit = none ∧ final.bufferHolder = none :=
  read_completion_win_history_no_debt
example : ∀ final : ReadReplayState,
    readInitialState.run (readSortedActions readDualTerminalHistory) = some final →
      final.residualDebt = 0 ∧ final.bufferCredit = none ∧ final.bufferHolder = none :=
  read_dual_terminal_history_no_debt
example : ¬ ReadHistoryAccepted readMaskedTerminalHistory := read_masked_terminal_rejected
example : ¬ ReadHistoryAccepted readMismatchedReturnedCreditHistory :=
  read_mismatched_returned_credit_rejected
example : ¬ ReadHistoryAccepted readMismatchedReturnedOwnerHistory :=
  read_mismatched_returned_owner_rejected
example : ¬ ReadHistoryAccepted readReturnOnlyDuplicateHistory :=
  read_return_only_duplicate_rejected
example : ¬ ReadHistoryAccepted readUnsupportedEffectHistory := read_unsupported_effect_rejected
example : ¬ ReadHistoryAccepted readUnjustifiedRefusalHistory :=
  read_unjustified_refusal_rejected
example : ¬ ReadHistoryAccepted readOverBoundTerminalHistory := read_over_bound_terminal_rejected
example := @read_raw_terminal_coverage
example := @read_terminal_prefix_unique
example := @read_terminal_distinct_outcomes
example := @read_terminal_action_has_source
example := @read_replay_released_no_authority
example := @read_call_commit_return_consistent
example := @read_replay_order_general
example := @read_fully_retired_history_no_residual_debt
example := @readApply?_emits_io_step
example := @read_unused_returnedAt_preserves_observable_replay
example := @read_unfinished_prefix_returnedAt_irrelevant
example : ReadHistoryAccepted readOpenPrefixHistory ∧
    ¬ ReadHistoryFullyRetired readOpenPrefixHistory :=
  read_unfinished_prefix_need_not_fully_retired
example : ReadHistoryAccepted readPendingSubmitInvocationHistory :=
  read_pending_submit_invocation_accepted
example := @read_pending_submit_no_authority
example : ¬ ReadHistoryAccepted readCallOnlyTerminalHistory :=
  read_call_only_terminal_rejected
example : ¬ ReadHistoryAccepted readSubstitutedCreditIdHistory :=
  read_substituted_credit_id_rejected
example : readCallStructureOK readPendingSubmitInvocationHistory = true := by decide
example : readHistoryAcceptedB readPendingSubmitInvocationHistory = true := by decide
example : readHistoryAcceptedB readCallOnlyTerminalHistory = false := by decide
example : readHistoryAcceptedB readSubstitutedCreditIdHistory = false := by decide
example : readCallFieldsOK readSubstitutedCreditIdHistory = false := by decide

def rcReadReplayRecord : String :=
  let cWin := readCancelWinHistory
  let comp := readCompletionWinHistory
  let dual := readDualTerminalHistory
  let perm := readStoragePermuted cWin
  let runOf (h : ReadHistory) : Option ReadReplayState :=
    ReadReplayState.run readInitialState (readSortedActions h)
  let statusTag : Option IoRequestStatus → String
    | some .pending => "pending"
    | some .cancelRequested => "cancelRequested"
    | some (.terminal .cancelled) => "terminal:cancelled"
    | some (.terminal (.readCompleted _ _)) => "terminal:readCompleted"
    | some (.terminal _) => "terminal:other"
    | none => "none"
  let phaseTag : Option IoPhase → String
    | some .open => "open"
    | some .closing => "closing"
    | some .closed => "closed"
    | none => "none"
  let creditTag : Option CreditId → String
    | some c => s!"some:{c.val}"
    | none => "none"
  let holderTag : Option OwnerId → String
    | some o => s!"some:{o.val}"
    | none => "none"
  let holderOf (o : Option ReadReplayState) : String :=
    match o with | some rs => holderTag rs.bufferHolder | none => "run-none"
  let releasedOf (o : Option ReadReplayState) : Bool :=
    match o with | some rs => rs.released | none => false
  let retiredOf (o : Option ReadReplayState) : Bool :=
    match o with
    | some rs => rs.seam.handles.all (fun h => decide (h.phase = .closed)) &&
        rs.seam.requests.all (fun e =>
          e.status.isTerminal && e.physicalAck && e.bufferReleased && e.backendRetired)
    | none => false
  let statusOf (o : Option ReadReplayState) : String :=
    match o with | some rs => statusTag rs.projection.status | none => "run-none"
  let phaseOf (o : Option ReadReplayState) : String :=
    match o with | some rs => phaseTag rs.projection.handlePhase | none => "run-none"
  let debtOf (o : Option ReadReplayState) : Nat :=
    match o with | some rs => rs.residualDebt | none => 99
  let creditOf (o : Option ReadReplayState) : String :=
    match o with | some rs => creditTag rs.bufferCredit | none => "run-none"
  let ackOf (o : Option ReadReplayState) : Bool :=
    match o with | some rs => rs.projection.physicalAck | none => false
  let authOf (o : Option ReadReplayState) : Bool :=
    match o with | some rs => rs.projection.bufferAuthority | none => true
  let cancelRun := runOf cWin
  let compRun := runOf comp
  let dualRun := runOf dual
  let openRun := runOf readOpenPrefixHistory
  let negBools : List Bool :=
    [ readHistoryAcceptedB readDuplicateTerminalHistory,
      readHistoryAcceptedB readSwappedTokenHistory,
      readHistoryAcceptedB readStaleGenerationHistory,
      readHistoryAcceptedB readCompletionBeforeSubmitHistory,
      readHistoryAcceptedB readWrongTerminalKindHistory,
      readHistoryAcceptedB readReleaseBeforeAckHistory,
      readHistoryAcceptedB readDuplicateCreditHistory,
      readHistoryAcceptedB readFutureCreditHistory,
      readHistoryAcceptedB readPostCloseSubmitHistory,
      readHistoryAcceptedB readMaskedTerminalHistory,
      readHistoryAcceptedB readMismatchedReturnedCreditHistory,
      readHistoryAcceptedB readMismatchedReturnedOwnerHistory,
      readHistoryAcceptedB readReturnOnlyDuplicateHistory,
      readHistoryAcceptedB readUnsupportedEffectHistory,
      readHistoryAcceptedB readUnjustifiedRefusalHistory,
      readHistoryAcceptedB readOverBoundTerminalHistory,
      readHistoryAcceptedB readCallOnlyTerminalHistory,
      readHistoryAcceptedB readSubstitutedCreditIdHistory ]
  s!"rc|role=model-behavior|case=read-replay|cancelAccepted={readHistoryAcceptedB cWin}|completionAccepted={readHistoryAcceptedB comp}|dualAccepted={readHistoryAcceptedB dual}|permAccepted={readHistoryAcceptedB perm}|negRejected={negBools.all (fun b => !b)}|negCount={negBools.length}|cancelStatus={statusOf cancelRun}|cancelDebt={debtOf cancelRun}|cancelCredit={creditOf cancelRun}|cancelPhase={phaseOf cancelRun}|cancelAck={ackOf cancelRun}|cancelBufferAuthority={authOf cancelRun}|completionStatus={statusOf compRun}|completionDebt={debtOf compRun}|completionCredit={creditOf compRun}|completionPhase={phaseOf compRun}|completionAck={ackOf compRun}|completionBufferAuthority={authOf compRun}|dualStatus={statusOf dualRun}|dualDebt={debtOf dualRun}|dualCredit={creditOf dualRun}|dualPhase={phaseOf dualRun}|unfinishedAccepted={readHistoryAcceptedB readUnfinishedPrefixHistoryA && readHistoryAcceptedB readUnfinishedPrefixHistoryB}|openPrefixAccepted={readHistoryAcceptedB readOpenPrefixHistory}|openPrefixRetired={retiredOf openRun}|cancelHolder={holderOf cancelRun}|cancelReleased={releasedOf cancelRun}|cancelCoverage={readTerminalActionCoverageB cWin (readSortedActions cWin)}|cancelPrefixUnique={readTerminalPrefixUniqueB (readSortedActions cWin)}|cancelRetired={retiredOf cancelRun}|completionHolder={holderOf compRun}|completionReleased={releasedOf compRun}|completionCoverage={readTerminalActionCoverageB comp (readSortedActions comp)}|completionPrefixUnique={readTerminalPrefixUniqueB (readSortedActions comp)}|completionRetired={retiredOf compRun}|dualHolder={holderOf dualRun}|dualReleased={releasedOf dualRun}|ackBeforeRelease={readPrecedesB cWin (.backendAcknowledged readKey) (.bufferReleased readKey)}|releaseBeforeRetire={readPrecedesB cWin (.bufferReleased readKey) (.backendRetired readKey)}|cancelBeforeTerminal={readPrecedesB comp (.cancelRequested readKey) (.terminal readKey (.readCompleted 4 false))}|terminalBeforeRelease={readPrecedesB comp (.terminal readKey (.readCompleted 4 false)) (.bufferReleased readKey)}|pendingSubmitAccepted={readHistoryAcceptedB readPendingSubmitInvocationHistory}|callOnlyAccepted={readHistoryAcceptedB readCallOnlyTerminalHistory}|substitutedAccepted={readHistoryAcceptedB readSubstitutedCreditIdHistory}|substitutedFieldsOK={readCallFieldsOK readSubstitutedCreditIdHistory}"

#eval IO.println rcReadReplayRecord

def rcIssue253Record : String :=
  let missingReadReleaseRejected := concreteHistoryOK historyMissingReadRelease == false
  let creditedCompleteCallRejected := concreteHistoryOK historyCreditedCompleteCall == false
  let commitBeforeRejected := concreteHistoryOK historyCommitBeforeInvocation == false
  let commitAfterRejected := concreteHistoryOK historyCommitAfterReturn == false
  let earlyCommitLateReturnAccepted := concreteHistoryOK historyEarlyCommitLateReturn == true
  let earlyCommitPendingAccepted := concreteHistoryOK historyEarlyCommitPendingPrefix == true
  let pendingCloseRejected := concreteHistoryOK historyPendingUncommittedClose == false
  let pendingSubmitRejected := concreteHistoryOK historyPendingUncommittedSubmit == false
  let earlyCommitTimingOK := historyEarlyCommitLateReturn.calls.all concreteCallTimingOK
  let earlyCommitPendingTimingOK := historyEarlyCommitPendingPrefix.calls.all concreteCallTimingOK
  let commitBeforeTimingOK := historyCommitBeforeInvocation.calls.all concreteCallTimingOK
  let commitAfterTimingOK := historyCommitAfterReturn.calls.all concreteCallTimingOK
  let pendingCloseRecordOK := historyPendingUncommittedClose.calls.all concretePendingRecordOK
  let pendingSubmitRecordOK := historyPendingUncommittedSubmit.calls.all concretePendingRecordOK
  let tieLegalCanonicalIds :=
    (canonicalAbstractEvents historyTieLegalAbstract.calls historyTieLegalAbstract.completions).map
      (fun e => e.visibleEntry.callId)
  let tieReversedCanonicalIds :=
    (canonicalAbstractEvents historyTieReversedCallIdAbstract.calls
      historyTieReversedCallIdAbstract.completions).map (fun e => e.visibleEntry.callId)
  let earlyCommitVisibility := historyEarlyCommitLateReturn.calls.map ConcreteCall.visibilityTime
  let earlyPendingVisibility :=
    historyEarlyCommitPendingPrefix.calls.map ConcreteCall.visibilityTime
  let commonRequestCount := historyGood.domainIdentity.requestIds.length
  let commonCreditOwnerCount := historyGood.domainIdentity.creditOwners.length
  let readRequestCount := readPendingSubmitInvocationHistory.domainIdentity.requestIds.length
  let readCreditOwnerCount := readPendingSubmitInvocationHistory.domainIdentity.creditOwners.length
  let sharedNoticesNonzero := decide ((channelSliceIdentities channelSliceGoodOps).notices.length > 0)
  let sharedWaitersNonzero :=
    decide ((channelSliceIdentities channelSliceGoodOps).waiterGenerations.length > 0)
  s!"rc|role=model-behavior|case=issue-253|missingReadReleaseRejected={missingReadReleaseRejected}|creditedCompleteCallRejected={creditedCompleteCallRejected}|commitBeforeRejected={commitBeforeRejected}|commitAfterRejected={commitAfterRejected}|earlyCommitLateReturnAccepted={earlyCommitLateReturnAccepted}|earlyCommitPendingAccepted={earlyCommitPendingAccepted}|pendingCloseRejected={pendingCloseRejected}|pendingSubmitRejected={pendingSubmitRejected}|earlyCommitTimingOK={earlyCommitTimingOK}|earlyCommitPendingTimingOK={earlyCommitPendingTimingOK}|commitBeforeTimingOK={commitBeforeTimingOK}|commitAfterTimingOK={commitAfterTimingOK}|pendingCloseRecordOK={pendingCloseRecordOK}|pendingSubmitRecordOK={pendingSubmitRecordOK}|tieLegalCanonicalIds={tieLegalCanonicalIds}|tieReversedCanonicalIds={tieReversedCanonicalIds}|earlyCommitVisibility={earlyCommitVisibility}|earlyPendingVisibility={earlyPendingVisibility}|commonRequestCount={commonRequestCount}|commonCreditOwnerCount={commonCreditOwnerCount}|readRequestCount={readRequestCount}|readCreditOwnerCount={readCreditOwnerCount}|sharedNoticesNonzero={sharedNoticesNonzero}|sharedWaitersNonzero={sharedWaitersNonzero}"

#eval IO.println rcIssue253Record

def rc258PendingTag (xs : List (CreditId × OwnerId)) : String :=
  s!"[{String.intercalate "," (xs.map fun p => s!"{p.1.val}:{p.2.val}")}]"

def rc258CreditTag : Option CreditId → String
  | some c => s!"some:{c.val}"
  | none => "none"

def rc258HolderTag : Option OwnerId → String
  | some o => s!"some:{o.val}"
  | none => "none"

def rc258StatusTag : Option IoRequestStatus → String
  | some .pending => "pending"
  | some .cancelRequested => "cancelRequested"
  | some (.terminal .cancelled) => "terminal:cancelled"
  | some (.terminal (.readCompleted _ _)) => "terminal:readCompleted"
  | some (.terminal _) => "terminal:other"
  | none => "none"

def rc258ChannelSliceAcceptedB (ops : List ChannelOp) : Bool :=
  match channelRun? channelInitial ops with
  | none => false
  | some s =>
      decide (s.phase = .closed ∧ s.closed = true ∧ s.buffer = [] ∧
        s.pendingCredits = []) &&
      s.notices.all (fun n => decide (n.status ≠ .detached)) &&
      s.noticeEntriesDisposed &&
      s.waiters.all (fun w =>
        decide (w.phase = .done ∨ w.phase = .cancelled ∨ w.phase = .closed))

def rc258ChannelObservationAcceptedB (ops : List ChannelOp) : Bool :=
  (match channelRun? channelInitial ops with
   | some s => decide (s.phase ≠ .closed)
   | none => false) || rc258ChannelSliceAcceptedB ops

def rc258ChannelActivityOKB (obs : SharedObservation) : Bool :=
  match obs.channel with
  | none => true
  | some ops =>
      match obs.channelCut with
      | none => false
      | some cut =>
          rc258ChannelObservationAcceptedB ops &&
            channelCommonAgreementCoreB obs.common ops cut

def rc258SpliceSingletonSignal (s : DomainIdentity) : Bool :=
  let obs := { sharedSpliceBad with shared := s }
  match obs.read with
  | some r => readCommonAgreementB obs.common r
  | none => true

instance rc258ReadJoinedAdmits :
    Decidable (readJoinedImpl.admits sharedReadJoinedGood) := by
  unfold readJoinedImpl
  infer_instance

instance rc258ChannelJoinedAdmits :
    Decidable (channelJoinedImpl.admits sharedChannelJoinedGood) := by
  unfold channelJoinedImpl
  infer_instance

def rc258ChannelPhaseTag (o : Option ClosePhase) : String :=
  match o with
  | some .open => "open"
  | some .closing => "closing"
  | some .closed => "closed"
  | none => "none"

def rc258OccurrenceKindTag : ChannelOccurrenceKind → String
  | .send => "send"
  | .take => "take"
  | .close => "close"

def rc258OccurrenceOrder (xs : List ChannelOccurrence) : String :=
  String.intercalate "," (xs.map fun o => rc258OccurrenceKindTag (ChannelOccurrence.kind o))

def rc258ProjectedOccurrenceOrder (ops : List ChannelOp) : String :=
  match channelProjection ops with
  | none => "none"
  | some p => rc258OccurrenceOrder p.occurrences

def rc258ProjectionSendArgs (ops : List ChannelOp) : String :=
  match channelProjection ops with
  | none => "none"
  | some p => s!"{p.sends.map ChannelSendOccurrence.args}"

def rc258ProjectionCloseArgs (ops : List ChannelOp) : String :=
  match channelProjection ops with
  | none => "none"
  | some p => s!"{p.closes.map ChannelCloseOccurrence.args}"

def rc258WaiterIdentityTag (w : ChannelWaiterIdentity) : String :=
  s!"{w.waiter.val}:{w.generation.val}:{rc258HolderTag w.owner}"

def rc258ConsumerTag : Option ChannelWaiterIdentity → String
  | some w => rc258WaiterIdentityTag w
  | none => "none"

def rc258ProjectionSendConsumers (ops : List ChannelOp) : String :=
  match channelProjection ops with
  | none => "none"
  | some p =>
      s!"[{String.intercalate "," (p.sends.map (fun s => rc258ConsumerTag s.consumer))}]"

def rc258ProjectionTakeConsumers (ops : List ChannelOp) : String :=
  match channelProjection ops with
  | none => "none"
  | some p =>
      s!"[{String.intercalate "," (p.takes.map (fun t => rc258ConsumerTag (some t.consumer)))}]"

def rcIssue258BaseRecord : String :=
  let repeatedRejected := concreteHistoryOK historyRepeatedPayloadAfterDrain == false
  let repeatedUnique :=
    concreteConsumptionUnique historyRepeatedPayloadAfterDrain.calls
      historyRepeatedPayloadAfterDrain.completions == false
  let repeatedCommits :=
    (concreteCommittedPayloads historyRepeatedPayloadAfterDrain.calls
      historyRepeatedPayloadAfterDrain.completions).map PayloadId.val
  let freshAccepted := concreteHistoryOK historyFreshPayloadAfterDrain == true
  let freshUnique :=
    concreteConsumptionUnique historyFreshPayloadAfterDrain.calls
      historyFreshPayloadAfterDrain.completions == true
  let freshCommits :=
    (concreteCommittedPayloads historyFreshPayloadAfterDrain.calls
      historyFreshPayloadAfterDrain.completions).map PayloadId.val
  let noCommitCallRejected :=
    concreteHistoryOK historySettlementCallNoCommit == false &&
      concreteSettlementAuthorityOK historySettlementCallNoCommit == false
  let noCommitEventRejected :=
    concreteHistoryOK historySettlementEventNoCommit == false &&
      concreteSettlementAuthorityOK historySettlementEventNoCommit == false
  let noCommitPairedRejected :=
    concreteHistoryOK historySettlementPairedNoCommit == false &&
      concreteSettlementAuthorityOK historySettlementPairedNoCommit == false
  let earlyCommitCallAccepted :=
    concreteHistoryOK historySettlementCallEarlyCommit == true &&
      concreteSettlementAuthorityOK historySettlementCallEarlyCommit == true
  let earlyCommitEventAccepted :=
    concreteHistoryOK historySettlementEventEarlyCommit == true &&
      concreteSettlementAuthorityOK historySettlementEventEarlyCommit == true
  let earlyCommitPairedAccepted :=
    concreteHistoryOK historySettlementPairedEarlyCommit == true &&
      concreteSettlementAuthorityOK historySettlementPairedEarlyCommit == true
  let tiedReversedRejected :=
    concreteHistoryOK historyTiedReversedSettlement == false &&
      concreteHistoryOK historyTiedReversedSettlementEvent == false &&
      concreteHistoryOK historyTiedReversedSettlementPaired == false
  let tiedLegalAccepted :=
    concreteHistoryOK historyTiedLegalSettlement == true &&
      concreteHistoryOK historyTiedLegalSettlementEvent == true &&
      concreteHistoryOK historyTiedLegalSettlementPaired == true &&
      concreteSettlementAuthorityOK historyTiedLegalSettlement == true &&
      concreteSettlementAuthorityOK historyTiedLegalSettlementEvent == true &&
      concreteSettlementAuthorityOK historyTiedLegalSettlementPaired == true
  let keyHistory := historyTiedLegalSettlement
  let keyAbstract := historyTiedLegalSettlementAbstract
  let keyEvents := canonicalAbstractEvents keyAbstract.calls keyAbstract.completions
  let keyPrefixMatch :=
    (List.range (keyEvents.length + 1)).all fun i =>
      foldKeyActions (concreteKeyEntriesForPrefix keyHistory keyEvents i) ==
        foldKeyActionsFrom ([], [], false)
          ((keyEvents.take i).filterMap AbstractEvent.keyEntry?)
  let keyFold :=
    foldKeyActions (concreteKeyEntriesForPrefix keyHistory keyEvents keyEvents.length)
  let readCommonOK := concreteHistoryOK readJoinedCommonHistory
  let readAccepted := readHistoryAcceptedB readJoinedReadHistory
  let readAgreement := readCommonAgreementB readJoinedCommonHistory readJoinedReadHistory
  let readRequired := commonRequiresRead readJoinedCommonHistory
  let readSummaryRequests := sharedReadJoinedGood.shared.requestIds.length
  let readSummaryCredits := sharedReadJoinedGood.shared.creditOwners.length
  let readSummaryNotices := sharedReadJoinedGood.shared.notices.length
  let readSummaryWaiters := sharedReadJoinedGood.shared.waiterGenerations.length
  let readSummaryNonempty :=
    decide (!sharedReadJoinedGood.shared.requestIds.isEmpty ∧
      !sharedReadJoinedGood.shared.creditOwners.isEmpty)
  let snap1 := readSnapshotUpToTime readJoinedReadHistory 1
  let common1 := commonPendingCreditsUpTo readJoinedCommonHistory 1
  let snap2 := readSnapshotUpToTime readJoinedReadHistory 2
  let common2 := commonPendingCreditsUpTo readJoinedCommonHistory 2
  let snap8 := readSnapshotUpToTime readJoinedReadHistory 8
  let common8 := commonPendingCreditsUpTo readJoinedCommonHistory 8
  let snap9 := readSnapshotUpToTime readJoinedReadHistory 9
  let common9 := commonPendingCreditsUpTo readJoinedCommonHistory 9
  let missingReadSignal := readRequired && sharedReadJoinedMissingRead.read.isNone
  let earlyCompletionAgreement :=
    readCommonAgreementB readJoinedCommonEarlyCompletion readJoinedReadHistory
  let ownerRenameReadAccepted := readHistoryAcceptedB readJoinedReadOwnerRenamed
  let ownerRenameAgreement :=
    readCommonAgreementB readJoinedCommonHistory readJoinedReadOwnerRenamed
  let creditRenameReadAccepted := readHistoryAcceptedB readJoinedReadCreditRenamed
  let creditRenameAgreement :=
    readCommonAgreementB readJoinedCommonHistory readJoinedReadCreditRenamed
  let spliceReadAgreement :=
    readCommonAgreementB historyCompletionTransferAccepted readCancelWinHistory
  let spliceCompletionAgreement :=
    readCommonAgreementB historyCompletionTransferAccepted readCompletionWinHistory
  let populatedShared : DomainIdentity :=
    { requestIds := [RequestId.mk 1],
      creditOwners := [(CreditId.mk 1, OwnerId.mk 1)],
      notices := [NoticeId.mk 1],
      waiterGenerations := [(WaiterId.mk 1, Generation.mk 0)] }
  let failedSingletonEmptyRejected := !(rc258SpliceSingletonSignal {})
  let failedSingletonPopulatedRejected :=
    !(rc258SpliceSingletonSignal populatedShared)
  let storagePermReadAccepted := readHistoryAcceptedB readJoinedReadPermuted
  let storagePermCommonOK := concreteHistoryOK readJoinedCommonPermuted
  let storagePermAgreement :=
    readCommonAgreementB readJoinedCommonPermuted readJoinedReadPermuted
  let storagePermSharedIdentity := decide (SharedIdentityMatches sharedReadJoinedPermuted)
  let storagePermNonidentity :=
    decide (readJoinedReadPermuted ≠ readJoinedReadHistory) &&
      decide (readJoinedCommonPermuted.calls ≠ readJoinedCommonHistory.calls) &&
      decide (readJoinedCommonPermuted.calls = readJoinedCommonHistory.calls.reverse)
  let renamedReadAccepted := readHistoryAcceptedB readRenamedJoinedReadHistory
  let renamedCommonOK := concreteHistoryOK readRenamedJoinedCommonHistory
  let renamedAgreement :=
    readCommonAgreementB readRenamedJoinedCommonHistory readRenamedJoinedReadHistory
  let renamedSharedIdentity := decide (SharedIdentityMatches sharedReadRenamedGood)
  let renamedDistinct :=
    decide (renamedKey.requestId ≠ readReqId ∧ renamedOwner ≠ readActor ∧
      renamedCredit ≠ readCredit)
  let readImplEvidence :=
    readCommonOK && readAccepted && readAgreement &&
      decide (SharedIdentityMatches sharedReadJoinedGood) &&
      sharedReadJoinedGood.read.isSome &&
      (!commonRequiresChannel readJoinedCommonHistory ||
        sharedReadJoinedGood.channel.isSome)
  let prefixRun := channelRun? channelInitial channelSliceClosingDrainPrefixOps
  let channelPrefixTrace := prefixRun.isSome
  let channelPrefixPhase := rc258ChannelPhaseTag (prefixRun.map fun s => s.phase)
  let channelPrefixOngoing :=
    match prefixRun with
    | some s => decide (s.phase ≠ .closed)
    | none => false
  let channelPrefixObservationAccepted :=
    rc258ChannelObservationAcceptedB channelSliceClosingDrainPrefixOps
  let channelOpenCore :=
    channelCommonAgreementCoreB channelJoinedCommonOpenHistory
      channelSliceClosingDrainPrefixOps 3
  let channelOpenCommonOK := concreteHistoryOK channelJoinedCommonOpenHistory
  let channelOpenSharedIdentity := decide (SharedIdentityMatches sharedChannelJoinedOpenGood)
  let channelPrefixEndpointCore :=
    channelCommonAgreementCoreB channelJoinedCommonEndpointHistory
      channelSliceClosingDrainPrefixOps 3
  let channelPrefixEndpointSharedIdentity :=
    decide (SharedIdentityMatches sharedChannelPrefixAgainstEndpoint)
  let channelPrefixEndpointCommonOK := concreteHistoryOK channelJoinedCommonEndpointHistory
  let channelTerminalObservationAccepted :=
    rc258ChannelObservationAcceptedB channelSliceClosingDrainOps
  let channelTerminalClean := rc258ChannelSliceAcceptedB channelSliceClosingDrainOps
  let channelTerminalRunClosed := channelRunClosedB channelSliceClosingDrainOps
  let channelTerminalCore :=
    channelCommonAgreementCoreB channelJoinedCommonEndpointHistory
      channelSliceClosingDrainOps 5
  let channelEndpointCommonOK := concreteHistoryOK channelJoinedCommonEndpointHistory
  let channelEndpointSharedIdentity := decide (SharedIdentityMatches sharedChannelJoinedGood)
  let channelSummaryRequests := sharedChannelJoinedGood.shared.requestIds.length
  let channelSummaryCredits := sharedChannelJoinedGood.shared.creditOwners.length
  let channelSummaryNotices := sharedChannelJoinedGood.shared.notices.length
  let channelSummaryWaiters := sharedChannelJoinedGood.shared.waiterGenerations.length
  let channelSummaryNonempty :=
    decide (!sharedChannelJoinedGood.shared.notices.isEmpty ∧
      !sharedChannelJoinedGood.shared.waiterGenerations.isEmpty)
  let channelNoTakeObservationAccepted :=
    rc258ChannelObservationAcceptedB channelSliceClosingDrainNoTakeOps
  let channelNoTakeRejected := !channelNoTakeObservationAccepted
  let channelNoTakeRunNone :=
    (channelRun? channelInitial channelSliceClosingDrainNoTakeOps).isNone
  let channelWrongCreditCore :=
    channelCommonAgreementCoreB channelJoinedCommonEndpointWrongCreditHistory
      channelSliceClosingDrainOps 5
  let channelWrongCreditSharedIdentity :=
    decide (SharedIdentityMatches sharedChannelWrongCredit)
  let channelWrongCreditRejected := !channelWrongCreditCore
  let channelConsumerSubstitutedCore :=
    channelCommonAgreementCoreB channelJoinedCommonEndpointHistory
      channelSliceClosingDrainConsumerSubstitutedOps 5
  let channelConsumerSubstitutedObservationAccepted :=
    rc258ChannelObservationAcceptedB channelSliceClosingDrainConsumerSubstitutedOps
  let channelConsumerSubstitutedRejected :=
    channelConsumerSubstitutedObservationAccepted && !channelConsumerSubstitutedCore
  let channelGenerationSubstitutedCore :=
    channelCommonAgreementCoreB channelJoinedCommonEndpointHistory
      channelSliceClosingDrainGenerationSubstitutedOps 5
  let channelGenerationSubstitutedObservationAccepted :=
    rc258ChannelObservationAcceptedB channelSliceClosingDrainGenerationSubstitutedOps
  let channelGenerationSubstitutedRejected :=
    channelGenerationSubstitutedObservationAccepted && !channelGenerationSubstitutedCore
  let channelMissingChannelSignal :=
    commonRequiresChannel channelJoinedCommonEndpointHistory &&
      sharedChannelMissingView.channel.isNone
  let channelOpenImplEvidence :=
    channelOpenCommonOK && channelOpenSharedIdentity && channelOpenCore &&
      channelPrefixObservationAccepted && sharedChannelJoinedOpenGood.channel.isSome
  let channelImplEvidence :=
    channelEndpointCommonOK && channelEndpointSharedIdentity && channelTerminalCore &&
      channelTerminalClean && channelTerminalObservationAccepted &&
      channelSummaryNonempty && sharedChannelJoinedGood.channel.isSome
  let prefixImplEvidence :=
    channelPrefixEndpointCommonOK && channelPrefixEndpointSharedIdentity &&
      channelPrefixEndpointCore && channelPrefixOngoing &&
      sharedChannelPrefixAgainstEndpoint.channel.isSome
  let crossKindReorderedCoreFalse :=
    (List.range 6).all fun cut =>
      !(channelCommonAgreementCoreB channelJoinedCommonEndpointHistory
        channelSliceCrossKindReorderedOps cut)
  let crossKindOrder :=
    s!"projection:{rc258ProjectedOccurrenceOrder channelSliceCrossKindReorderedOps};common:{rc258OccurrenceOrder (commonChannelOccurrences channelJoinedCommonEndpointHistory)}"
  let closeCaptureCoreTrue :=
    channelCommonAgreementCoreB channelCloseCaptureCommonHistory
      channelSliceCloseCaptureOps 1
  let capturedArgs := rc258ProjectionCloseArgs channelSliceCloseCaptureOps
  let closeCaptureSubstitutedFalse :=
    channelCommonAgreementCoreB channelCloseCaptureSubstitutedHistory
      channelSliceCloseCaptureOps 1 == false
  let noCaptureCoreTrue :=
    channelCommonAgreementCoreB channelCloseNoCaptureCommonHistory
      channelSliceCloseNoCaptureOps 1
  let noCaptureArgs := rc258ProjectionCloseArgs channelSliceCloseNoCaptureOps
  let sendTargetCoreTrue :=
    channelCommonAgreementCoreB channelSendTargetCommonHistory
      channelSendTargetPrefixOps 1
  let sendTargetArgs := rc258ProjectionSendArgs channelSendTargetPrefixOps
  let sendTargetSubstitutedCoreFalse :=
    channelCommonAgreementCoreB channelSendTargetCommonSubstitutedHistory
      channelSendTargetPrefixOps 1 == false
  let sendTargetTraceSubstitutedCoreFalse :=
    channelCommonAgreementCoreB channelSendTargetCommonHistory
      channelSendTargetTraceSubstitutedOps 1 == false
  let zeroTargetPresentArgs := rc258ProjectionSendArgs channelZeroTargetPresentOps
  let zeroTargetAbsentArgs := rc258ProjectionSendArgs channelZeroTargetAbsentOps
  let zeroTargetProjectionsDiffer :=
    decide ((channelProjection channelZeroTargetPresentOps).map (fun p => p.occurrences) ≠
      (channelProjection channelZeroTargetAbsentOps).map (fun p => p.occurrences))
  let zeroTargetMismatchCoreFalse :=
    channelCommonAgreementCoreB channelZeroTargetAbsentCommonHistory
      channelZeroTargetPresentOps 1 == false
  let zeroTargetCommonAgreesOnlyAbsent :=
    channelCommonAgreementCoreB channelZeroTargetAbsentCommonHistory
        channelZeroTargetAbsentOps 1 == true &&
      zeroTargetMismatchCoreFalse
  let prefixSendConsumers := rc258ProjectionSendConsumers channelSliceClosingDrainPrefixOps
  let terminalSendConsumer := rc258ProjectionSendConsumers channelSliceClosingDrainOps
  let terminalTakeConsumer := rc258ProjectionTakeConsumers channelSliceClosingDrainOps
  let zeroTargetFreshNotAttached :=
    (channelProjection channelZeroTargetPresentOps).map
        (fun p => p.sends.all (fun s => decide (s.consumer = none))) == some true &&
      (channelProjection channelZeroTargetAbsentOps).map
        (fun p => p.sends.all (fun s => decide (s.consumer = none))) == some true
  let zeroTargetFreshRouteMismatchCoreFalse :=
    channelCommonAgreementCoreB channelZeroTargetFreshConsumerRouteCommonHistory
        channelZeroTargetAbsentOps 1 == false &&
      channelCommonAgreementCoreB channelZeroTargetFreshConsumerRouteCommonHistory
        channelZeroTargetPresentOps 1 == false
  let closeCaptureRequiresChannel :=
    commonRequiresChannel channelCloseCaptureCommonHistory
  let closeOnlyMissingViewSignal :=
    commonRequiresChannel channelCloseCaptureCommonHistory &&
      sharedChannelCloseOnlyMissingView.channel.isNone
  s!"rc|role=model-behavior|case=issue-258|repeatedPayloadRejected={repeatedRejected}|repeatedPayloadUnique={repeatedUnique}|repeatedPayloadCommits={repeatedCommits}|freshPayloadAccepted={freshAccepted}|freshPayloadUnique={freshUnique}|freshPayloadCommits={freshCommits}|noCommitCallRejected={noCommitCallRejected}|noCommitEventRejected={noCommitEventRejected}|noCommitPairedRejected={noCommitPairedRejected}|earlyCommitCallAccepted={earlyCommitCallAccepted}|earlyCommitEventAccepted={earlyCommitEventAccepted}|earlyCommitPairedAccepted={earlyCommitPairedAccepted}|tiedReversedRejected={tiedReversedRejected}|tiedLegalAccepted={tiedLegalAccepted}|keyPrefixMatch={keyPrefixMatch}|keyPrefixSubmitted={keyFold.1.map RequestId.val}|keyPrefixCompleted={keyFold.2.1.map RequestId.val}|keyPrefixClosed={keyFold.2.2}|readAgreement={readAgreement}|readAccepted={readAccepted}|readCommonOK={readCommonOK}|readRequired={readRequired}|readSummaryRequests={readSummaryRequests}|readSummaryCredits={readSummaryCredits}|readSummaryNotices={readSummaryNotices}|readSummaryWaiters={readSummaryWaiters}|readSummaryNonempty={readSummaryNonempty}|cut1Credit={rc258CreditTag snap1.bufferCredit}|cut1Holder={rc258HolderTag snap1.bufferHolder}|cut1Status={rc258StatusTag snap1.status}|cut1Debt={snap1.residualDebt}|cut1Common={rc258PendingTag common1}|cut1CommonCount={common1.length}|cut2Credit={rc258CreditTag snap2.bufferCredit}|cut2Holder={rc258HolderTag snap2.bufferHolder}|cut2Status={rc258StatusTag snap2.status}|cut2Debt={snap2.residualDebt}|cut2Common={rc258PendingTag common2}|cut2CommonCount={common2.length}|cut8Credit={rc258CreditTag snap8.bufferCredit}|cut8Holder={rc258HolderTag snap8.bufferHolder}|cut8Status={rc258StatusTag snap8.status}|cut8Debt={snap8.residualDebt}|cut8Common={rc258PendingTag common8}|cut8CommonCount={common8.length}|cut9Credit={rc258CreditTag snap9.bufferCredit}|cut9Holder={rc258HolderTag snap9.bufferHolder}|cut9Status={rc258StatusTag snap9.status}|cut9Debt={snap9.residualDebt}|cut9Common={rc258PendingTag common9}|cut9CommonCount={common9.length}|missingReadSignal={missingReadSignal}|earlyCompletionAgreement={earlyCompletionAgreement}|ownerRenameReadAccepted={ownerRenameReadAccepted}|ownerRenameAgreement={ownerRenameAgreement}|creditRenameReadAccepted={creditRenameReadAccepted}|creditRenameAgreement={creditRenameAgreement}|spliceReadAgreement={spliceReadAgreement}|spliceCompletionAgreement={spliceCompletionAgreement}|failedSingletonEmptyRejected={failedSingletonEmptyRejected}|failedSingletonPopulatedRejected={failedSingletonPopulatedRejected}|storagePermReadAccepted={storagePermReadAccepted}|storagePermCommonOK={storagePermCommonOK}|storagePermAgreement={storagePermAgreement}|storagePermSharedIdentity={storagePermSharedIdentity}|storagePermNonidentity={storagePermNonidentity}|renamedReadAccepted={renamedReadAccepted}|renamedCommonOK={renamedCommonOK}|renamedAgreement={renamedAgreement}|renamedSharedIdentity={renamedSharedIdentity}|renamedDistinct={renamedDistinct}|readImplEvidence={readImplEvidence}|channelOpenCore={channelOpenCore}|channelOpenCommonOK={channelOpenCommonOK}|channelOpenSharedIdentity={channelOpenSharedIdentity}|channelPrefixTrace={channelPrefixTrace}|channelPrefixPhase={channelPrefixPhase}|channelPrefixOngoing={channelPrefixOngoing}|channelPrefixObservationAccepted={channelPrefixObservationAccepted}|channelPrefixEndpointCore={channelPrefixEndpointCore}|channelPrefixEndpointSharedIdentity={channelPrefixEndpointSharedIdentity}|channelPrefixEndpointCommonOK={channelPrefixEndpointCommonOK}|channelTerminalObservationAccepted={channelTerminalObservationAccepted}|channelTerminalClean={channelTerminalClean}|channelTerminalRunClosed={channelTerminalRunClosed}|channelTerminalCore={channelTerminalCore}|channelEndpointCommonOK={channelEndpointCommonOK}|channelEndpointSharedIdentity={channelEndpointSharedIdentity}|channelSummaryRequests={channelSummaryRequests}|channelSummaryCredits={channelSummaryCredits}|channelSummaryNotices={channelSummaryNotices}|channelSummaryWaiters={channelSummaryWaiters}|channelSummaryNonempty={channelSummaryNonempty}|channelNoTakeObservationAccepted={channelNoTakeObservationAccepted}|channelNoTakeRejected={channelNoTakeRejected}|channelNoTakeRunNone={channelNoTakeRunNone}|channelWrongCreditCore={channelWrongCreditCore}|channelWrongCreditSharedIdentity={channelWrongCreditSharedIdentity}|channelWrongCreditRejected={channelWrongCreditRejected}|channelConsumerSubstitutedCore={channelConsumerSubstitutedCore}|channelConsumerSubstitutedObservationAccepted={channelConsumerSubstitutedObservationAccepted}|channelConsumerSubstitutedRejected={channelConsumerSubstitutedRejected}|channelGenerationSubstitutedCore={channelGenerationSubstitutedCore}|channelGenerationSubstitutedObservationAccepted={channelGenerationSubstitutedObservationAccepted}|channelGenerationSubstitutedRejected={channelGenerationSubstitutedRejected}|channelMissingChannelSignal={channelMissingChannelSignal}|channelOpenImplEvidence={channelOpenImplEvidence}|channelImplEvidence={channelImplEvidence}|prefixImplEvidence={prefixImplEvidence}|crossKindReorderedCoreFalse={crossKindReorderedCoreFalse}|crossKindOrder={crossKindOrder}|closeCaptureCoreTrue={closeCaptureCoreTrue}|capturedArgs={capturedArgs}|closeCaptureSubstitutedFalse={closeCaptureSubstitutedFalse}|noCaptureCoreTrue={noCaptureCoreTrue}|noCaptureArgs={noCaptureArgs}|sendTargetCoreTrue={sendTargetCoreTrue}|sendTargetArgs={sendTargetArgs}|sendTargetSubstitutedCoreFalse={sendTargetSubstitutedCoreFalse}|sendTargetTraceSubstitutedCoreFalse={sendTargetTraceSubstitutedCoreFalse}|zeroTargetPresentArgs={zeroTargetPresentArgs}|zeroTargetAbsentArgs={zeroTargetAbsentArgs}|zeroTargetProjectionsDiffer={zeroTargetProjectionsDiffer}|zeroTargetMismatchCoreFalse={zeroTargetMismatchCoreFalse}|zeroTargetCommonAgreesOnlyAbsent={zeroTargetCommonAgreesOnlyAbsent}|prefixSendConsumers={prefixSendConsumers}|terminalSendConsumer={terminalSendConsumer}|terminalTakeConsumer={terminalTakeConsumer}|zeroTargetFreshNotAttached={zeroTargetFreshNotAttached}|zeroTargetFreshRouteMismatchCoreFalse={zeroTargetFreshRouteMismatchCoreFalse}|closeCaptureRequiresChannel={closeCaptureRequiresChannel}|closeOnlyMissingViewSignal={closeOnlyMissingViewSignal}"

def rcIssue258Record : String :=
  let cutRange := List.range 6
  let endpointHistory := channelJoinedCommonEndpointHistory
  let visible3 := commonChannelOccurrencesVisibleThrough endpointHistory 3
  let prefixState :=
    (channelRun? channelInitial channelSliceClosingDrainPrefixOps).getD channelInitial
  let closingPrefixBufferMatches :=
    decide (prefixState.phase = .closing) &&
      decide (prefixState.buffer = channelOccurrencePendingPayloads visible3) &&
      decide (prefixState.pendingCredits = channelOccurrencePendingCredits visible3)
  let crossKindSettledCoreFalse :=
    cutRange.all fun cut =>
      !(channelCommonAgreementCoreB endpointHistory
        channelSliceCrossKindReorderedSettledOps cut)
  let crossKindSettledOrder :=
    s!"projection:{rc258ProjectedOccurrenceOrder channelSliceCrossKindReorderedSettledOps};common:{rc258OccurrenceOrder (commonChannelOccurrences endpointHistory)}"
  let settleCloseProjectionPreserves :=
    decide ((channelProjection channelSliceCrossKindReorderedSettledOps).map
        ChannelProjection.occurrences =
      (channelProjection channelSliceCrossKindReorderedOps).map
        ChannelProjection.occurrences)
  let crossKindSettledObservationAccepted :=
    rc258ChannelObservationAcceptedB channelSliceCrossKindReorderedSettledOps
  let channelPrefixCutAccepted :=
    channelCommonAgreementCoreB endpointHistory channelSliceClosingDrainPrefixOps 3 &&
      rc258ChannelObservationAcceptedB channelSliceClosingDrainPrefixOps
  let channelPrefixWrongCutRejected :=
    !(channelCommonAgreementCoreB endpointHistory channelSliceClosingDrainPrefixOps 2) &&
      !(channelCommonAgreementCoreB endpointHistory channelSliceClosingDrainPrefixOps 4)
  let channelCloseOnlyCutsRejected :=
    cutRange.all fun cut =>
      !(channelCommonAgreementCoreB endpointHistory
        channelSliceCloseOnlyAgainstEndpointOps cut)
  let channelEmptyEndpointCutsRejected :=
    cutRange.all fun cut =>
      !(channelCommonAgreementCoreB endpointHistory [] cut)
  let channelEmptyWrongCreditCutsRejected :=
    cutRange.all fun cut =>
      !(channelCommonAgreementCoreB channelJoinedCommonEndpointWrongCreditHistory [] cut)
  let channelPreSendEmptyAccepted :=
    channelCommonAgreementCoreB channelPreSendCommonHistory [] 0 &&
      rc258ChannelObservationAcceptedB []
  let channelEmptyMissingCutSignal :=
    sharedChannelPresentEmptyNoCut.channelCut.isNone &&
      sharedChannelPresentEmptyNoCut.channel.isSome
  let presentEmptyEndpointRejected :=
    !(rc258ChannelActivityOKB sharedChannelPresentEmptyEndpoint)
  let presentEmptyThroughCloseRejected :=
    !(rc258ChannelActivityOKB sharedChannelPresentEmptyThroughClose)
  let presentEmptyWrongCreditRejected :=
    !(rc258ChannelActivityOKB sharedChannelPresentEmptyWrongCredit)
  let presentEmptyNoCutRejected :=
    !(rc258ChannelActivityOKB sharedChannelPresentEmptyNoCut)
  let presentUnrelatedRejected :=
    !(rc258ChannelActivityOKB sharedChannelPresentUnrelated)
  let preSendEmptyActivityOK := rc258ChannelActivityOKB sharedChannelPreSendEmpty
  let permutedCommonOrderEq :=
    decide (commonChannelOccurrences channelJoinedCommonEndpointPermuted =
      commonChannelOccurrences endpointHistory)
  let permutedPrefixAccepted :=
    channelCommonAgreementCoreB channelJoinedCommonEndpointPermuted
      channelSliceClosingDrainPrefixOps 3
  let permutedTerminalAccepted :=
    channelCommonAgreementCoreB channelJoinedCommonEndpointPermuted
      channelSliceClosingDrainOps 5
  let uncreditedCallAgreement :=
    readCommonAgreementB historySettlementCallEarlyCommit
      readPendingSubmitInvocationHistory
  let uncreditedEventAgreement :=
    readCommonAgreementB historySettlementEventEarlyCommit
      readPendingSubmitInvocationHistory
  let uncreditedPairedAgreement :=
    readCommonAgreementB historySettlementPairedEarlyCommit
      readPendingSubmitInvocationHistory
  let uncreditedUnrelatedAgreement :=
    readCommonAgreementB historySettlementCallEarlyCommit readCompletionWinHistory
  let pendingReadAgreement :=
    readCommonAgreementB readJoinedCommonHistory readPendingSubmitInvocationHistory
  let hiddenReadAgreement :=
    readCommonAgreementB historyGood readHiddenSubmitHistory
  let creditedReadAgreement :=
    readCommonAgreementB readJoinedCommonHistory readJoinedReadHistory
  let readSubmitCoverageComplete :=
    readSubmitCoverageB readJoinedCommonHistory readJoinedReadHistory &&
      !(readSubmitCoverageB historySettlementCallEarlyCommit
        readPendingSubmitInvocationHistory) &&
      !(readSubmitCoverageB historySettlementEventEarlyCommit
        readPendingSubmitInvocationHistory) &&
      !(readSubmitCoverageB historySettlementPairedEarlyCommit
        readPendingSubmitInvocationHistory) &&
      !(readSubmitCoverageB readJoinedCommonHistory
        readPendingSubmitInvocationHistory) &&
      !(readSubmitCoverageB historyGood readHiddenSubmitHistory)
  let pairedSettlementKey : CompletionSettlementKey :=
    { key := RequestId.mk 1, completedAt := 3,
      result := .completed (RequestId.mk 1) }
  let pairedSettlements := commonCompletionSettlements historySettlementPairedEarlyCommit
  let pairedSettlementExactOnce :=
    decide (listCount pairedSettlements pairedSettlementKey = 1) &&
      decide (pairedSettlements.length = 1)
  let pairedSettlementForms :=
    (historySettlementPairedEarlyCommit.calls.filterMap
        concreteCallCompletionSettlement).contains pairedSettlementKey &&
      (historySettlementPairedEarlyCommit.completions.map fun c =>
        ({ key := c.key, completedAt := c.completedAt, result := c.result } :
          CompletionSettlementKey)).contains pairedSettlementKey
  let readCompletionCoverageComplete :=
    readCompletionCoverageB readJoinedCommonHistory readJoinedReadHistory &&
      pairedSettlementExactOnce && pairedSettlementForms &&
      decide (commonCompletionSettlements historySettlementEventEarlyCommit =
        [pairedSettlementKey]) &&
      decide (pairedSettlements = [pairedSettlementKey])
  let falsifiableReadOnly :=
    decide (readJoinedImpl.admits sharedReadJoinedGood) &&
      sharedReadJoinedGood.read.isSome && sharedReadJoinedGood.channel.isNone
  let falsifiableChannelOnly :=
    decide (channelJoinedImpl.admits sharedChannelJoinedGood) &&
      sharedChannelJoinedGood.channel.isSome && sharedChannelJoinedGood.read.isNone
  let falsifiableDistinctWitnesses :=
    decide (sharedReadJoinedGood ≠ sharedChannelJoinedGood)
  s!"{rcIssue258BaseRecord}|crossKindSettledCoreFalse={crossKindSettledCoreFalse}|crossKindSettledOrder={crossKindSettledOrder}|settleCloseProjectionPreserves={settleCloseProjectionPreserves}|crossKindSettledObservationAccepted={crossKindSettledObservationAccepted}|channelPrefixCutAccepted={channelPrefixCutAccepted}|channelPrefixWrongCutRejected={channelPrefixWrongCutRejected}|channelCloseOnlyCutsRejected={channelCloseOnlyCutsRejected}|channelEmptyEndpointCutsRejected={channelEmptyEndpointCutsRejected}|channelEmptyWrongCreditCutsRejected={channelEmptyWrongCreditCutsRejected}|channelPreSendEmptyAccepted={channelPreSendEmptyAccepted}|channelEmptyMissingCutSignal={channelEmptyMissingCutSignal}|presentEmptyEndpointRejected={presentEmptyEndpointRejected}|presentEmptyThroughCloseRejected={presentEmptyThroughCloseRejected}|presentEmptyWrongCreditRejected={presentEmptyWrongCreditRejected}|presentEmptyNoCutRejected={presentEmptyNoCutRejected}|presentUnrelatedRejected={presentUnrelatedRejected}|preSendEmptyActivityOK={preSendEmptyActivityOK}|closingPrefixBufferMatches={closingPrefixBufferMatches}|permutedCommonOrderEq={permutedCommonOrderEq}|permutedPrefixAccepted={permutedPrefixAccepted}|permutedTerminalAccepted={permutedTerminalAccepted}|uncreditedCallAgreement={uncreditedCallAgreement}|uncreditedEventAgreement={uncreditedEventAgreement}|uncreditedPairedAgreement={uncreditedPairedAgreement}|uncreditedUnrelatedAgreement={uncreditedUnrelatedAgreement}|pendingReadAgreement={pendingReadAgreement}|hiddenReadAgreement={hiddenReadAgreement}|creditedReadAgreement={creditedReadAgreement}|readSubmitCoverageComplete={readSubmitCoverageComplete}|readCompletionCoverageComplete={readCompletionCoverageComplete}|pairedSettlementExactOnce={pairedSettlementExactOnce}|pairedSettlementForms={pairedSettlementForms}|falsifiableReadOnly={falsifiableReadOnly}|falsifiableChannelOnly={falsifiableChannelOnly}|falsifiableDistinctWitnesses={falsifiableDistinctWitnesses}"

#eval IO.println rcIssue258Record

-- Issue #258: payload occurrence uniqueness, keyed settlement visibility, joined agreement.
example : ∀ abs, ¬ HistoryAccepted historyRepeatedPayloadAfterDrain abs :=
  history_repeated_payload_after_drain_rejected
example : concreteHistoryOK historyRepeatedPayloadAfterDrain = false := by decide
example : ∃ abs, HistoryAccepted historyFreshPayloadAfterDrain abs :=
  history_fresh_payload_after_drain_accepted
example : concreteHistoryOK historyFreshPayloadAfterDrain = true := by decide
example := @history_accepted_payload_occurrence_unique
example : ∀ abs, ¬ HistoryAccepted historySettlementCallNoCommit abs :=
  history_settlement_call_no_commit_rejected
example : ∀ abs, ¬ HistoryAccepted historySettlementEventNoCommit abs :=
  history_settlement_event_no_commit_rejected
example : ∀ abs, ¬ HistoryAccepted historySettlementPairedNoCommit abs :=
  history_settlement_paired_no_commit_rejected
example : concreteHistoryOK historySettlementCallNoCommit = false := by decide
example : concreteHistoryOK historySettlementEventNoCommit = false := by decide
example : concreteHistoryOK historySettlementPairedNoCommit = false := by decide
example : ∃ abs, HistoryAccepted historySettlementCallEarlyCommit abs :=
  history_settlement_call_early_commit_accepted
example : ∃ abs, HistoryAccepted historySettlementEventEarlyCommit abs :=
  history_settlement_event_early_commit_accepted
example : ∃ abs, HistoryAccepted historySettlementPairedEarlyCommit abs :=
  history_settlement_paired_early_commit_accepted
example : ∀ abs, ¬ HistoryAccepted historyTiedReversedSettlement abs :=
  history_tied_reversed_settlement_rejected
example : ∀ abs, ¬ HistoryAccepted historyTiedReversedSettlementEvent abs :=
  history_tied_reversed_settlement_event_rejected
example : ∀ abs, ¬ HistoryAccepted historyTiedReversedSettlementPaired abs :=
  history_tied_reversed_settlement_paired_rejected
example : ∃ abs, HistoryAccepted historyTiedLegalSettlement abs :=
  history_tied_legal_settlement_accepted
example : ∃ abs, HistoryAccepted historyTiedLegalSettlementEvent abs :=
  history_tied_legal_settlement_event_accepted
example : ∃ abs, HistoryAccepted historyTiedLegalSettlementPaired abs :=
  history_tied_legal_settlement_paired_accepted
example := @historyStep_key_fold
example := @historyCompletionStep_key_fold
example := @abstractReplay_key_projection

example : ReadHistoryAccepted readJoinedReadHistory := read_joined_read_accepted
example : ∃ abs, HistoryAccepted readJoinedCommonHistory abs :=
  read_joined_common_history_accepted
example : ReadCommonAgreement readJoinedCommonHistory readJoinedReadHistory :=
  read_joined_read_agreement
example : SharedIdentityMatches sharedReadJoinedGood := read_joined_shared_identity
example : SharedDomainsAgree sharedReadJoinedGood := read_joined_shared_domains
example : ImplementationRefines readJoinedImpl := read_joined_impl_refines
example := @read_joined_cut_1
example := @read_joined_cut_2
example := @read_joined_cut_8
example := @read_joined_cut_9
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadJoinedMissingRead with shared := s } } :=
  read_joined_missing_read_not_refines
example := @read_joined_early_completion_agreement_false
example := @read_joined_early_completion_not_refines
example := @read_joined_owner_renamed_read_accepted
example := @read_joined_owner_renamed_agreement_false
example := @read_joined_owner_renamed_not_refines
example := @read_joined_credit_renamed_read_accepted
example := @read_joined_credit_renamed_agreement_false
example := @read_joined_credit_renamed_not_refines
example := @read_joined_common_calls_two
example := @read_joined_permuted_calls_swap
example := @read_joined_permuted_read_accepted
example := @read_joined_permuted_common_accepted
example := @read_joined_permuted_agreement
example := @read_joined_permuted_shared_domains
example := @read_joined_permuted_refines
example := @read_joined_permuted_impl_refines
example := @splice_read_agreement_false
example := @shared_splice_bad_not_refines
example := @splice_completion_win_agreement_false
example := @shared_splice_bad_completion_win_not_refines
example := @read_renamed_read_accepted
example := @read_renamed_common_history_accepted
example := @read_renamed_agreement
example := @read_renamed_shared_domains
example := @read_renamed_impl_refines

example := @channel_joined_open_legal
example := @channel_joined_open_matches
example := @channel_joined_open_common_accepted
example := @channel_joined_open_common_history_accepted
example := @channel_joined_endpoint_legal
example := @channel_joined_endpoint_matches
example := @channel_joined_endpoint_common_accepted
example := @channel_joined_endpoint_common_history_accepted
example := @channel_closing_drain_prefix_trace
example := @channel_closing_drain_prefix_observation_accepted
example := @channel_closing_drain_prefix_send_consumers_none
example := @channel_closing_drain_terminal_send_consumer
example := @channel_closing_drain_terminal_take_consumer
example : (channelProjection channelSliceClosingDrainPrefixOps).map
    (fun p => p.sends.map (fun s => s.consumer)) = some [none] :=
  channel_closing_drain_prefix_send_consumers_none
example : (channelProjection channelSliceClosingDrainOps).map
    (fun p => p.sends.map (fun s => s.consumer)) =
      some [some { waiter := WaiterId.mk 0, generation := Generation.mk 0,
                   owner := some (OwnerId.mk 7) }] :=
  channel_closing_drain_terminal_send_consumer
example : (channelProjection channelSliceClosingDrainOps).map
    (fun p => p.takes.map (fun t => t.consumer)) =
      some [{ waiter := WaiterId.mk 0, generation := Generation.mk 0,
              owner := some (OwnerId.mk 7) }] :=
  channel_closing_drain_terminal_take_consumer
example := @channel_closing_drain_terminal_observation_accepted
example := @channel_closing_drain_no_take_not_observation_accepted
example := @channel_joined_open_shared_identity
example := @channel_joined_open_shared_domains
example := @channel_joined_open_impl_refines
example := @channel_joined_endpoint_shared_identity
example := @channel_joined_endpoint_shared_domains
example := @channel_joined_impl_refines
example := @channel_prefix_against_endpoint_agreement
example := @channel_prefix_against_endpoint_shared_identity
example := @channel_prefix_against_endpoint_shared_domains
example := @channel_prefix_against_endpoint_impl_refines
example := @channel_joined_common_requires_channel
example := @channel_joined_missing_channel_not_refines
example := @channel_joined_wrong_credit_core_false
example := @channel_joined_wrong_credit_not_refines
example := @channel_joined_consumer_substituted_core_false
example := @channel_joined_consumer_substituted_not_refines
example := @channel_joined_generation_substituted_core_false
example := @channel_joined_generation_substituted_not_refines
example (args : List Nat) :
    HistoryAccepted (channelCloseOnlyHistory args) (channelCloseOnlyAbstract args) :=
  channel_close_only_common_accepted args
example (args : List Nat) :
    HistoryAccepted (channelSendOnlyHistory args) (channelSendOnlyAbstract args) :=
  channel_send_only_common_accepted args
example : ChannelCommonAgreement channelCloseCaptureCommonHistory
    channelSliceCloseCaptureOps 1 :=
  channel_close_capture_agreement
example : ImplementationRefines channelCloseCaptureImpl :=
  channel_close_capture_impl_refines
example : commonRequiresChannel channelCloseCaptureCommonHistory = true :=
  channel_close_capture_requires_channel
example : commonRequiresChannel channelCloseCaptureCommonHistory = true := by decide
example := @channel_close_capture_requires_channel
example := @channel_close_only_missing_channel_not_refines
example : ChannelCommonAgreement channelCloseNoCaptureCommonHistory
    channelSliceCloseNoCaptureOps 1 :=
  channel_close_no_capture_agreement
example : ImplementationRefines channelCloseNoCaptureImpl :=
  channel_close_no_capture_impl_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelCloseCaptureSubstituted with shared := s } } :=
  channel_close_capture_substituted_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelCrossKindReordered with shared := s } } :=
  channel_cross_kind_reordered_not_refines
example : ChannelCommonAgreement channelSendTargetCommonHistory
    channelSendTargetPrefixOps 1 :=
  channel_send_target_agreement
example : ImplementationRefines channelSendTargetImpl :=
  channel_send_target_impl_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelSendTargetCommonSubstituted with shared := s } } :=
  channel_send_target_common_substituted_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelSendTargetTraceSubstituted with shared := s } } :=
  channel_send_target_trace_substituted_not_refines
example : ChannelObservationAccepted channelZeroTargetPresentOps :=
  channel_zero_target_present_observation_accepted
example : ChannelObservationAccepted channelZeroTargetAbsentOps :=
  channel_zero_target_absent_observation_accepted
example :
    (channelProjection channelZeroTargetPresentOps).map (fun p => p.occurrences) ≠
      (channelProjection channelZeroTargetAbsentOps).map (fun p => p.occurrences) :=
  channel_zero_target_projection_occurrences_differ
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelZeroTargetMismatch with shared := s } } :=
  channel_zero_target_mismatch_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o =>
          o = { common := channelZeroTargetFreshConsumerRouteCommonHistory,
                read := none,
                channel := some channelZeroTargetPresentOps,
                channelCut := some 1,
                shared := s } } := by
  intro s hRef
  have hdom := (hRef _ rfl).2
  rcases hdom.1 with ⟨_, _, _, hchan⟩
  rcases hchan channelZeroTargetPresentOps rfl with ⟨cut, _, _, hagree⟩
  have hcore : channelCommonAgreementCoreB
      channelZeroTargetFreshConsumerRouteCommonHistory
        channelZeroTargetPresentOps cut = true := hagree.1
  have hnot := (channel_zero_target_fresh_consumer_route_not_matched cut).2
  rw [hnot] at hcore
  cases hcore
example : encodeChannelOption (fun (n : Nat) => [n]) [0] (some 0) = [1, 0] := by decide
example : encodeChannelOption (fun (n : Nat) => [n]) [0] (none : Option Nat) = [0, 0] := by
  decide
example : encodeChannelNatOption (fun (o : OwnerId) => o.val) none = [0, 0] := by decide
example : encodeChannelOwner none = [0, 0] := by decide
example : encodeChannelOwner (some (OwnerId.mk 7)) = [1, 7] := by decide
example : encodeChannelNotice none = [0, 0] := by decide
example : encodeChannelNotice (some (NoticeId.mk 0)) = [1, 0] := by decide
example :
    encodeChannelWaiterOption none = [0, 0, 0, 0, 0] := by decide
example :
    encodeChannelWaiterOption
      (some { waiter := WaiterId.mk 0, generation := Generation.mk 0, owner := none }) =
        [1, 0, 0, 0, 0] := by decide
example := @channel_slice_cross_kind_reordered_trace
example := @channel_slice_cross_kind_reordered_observation_accepted
example := @channel_slice_cross_kind_reordered_projection_order
example := @channel_endpoint_common_occurrence_order
example := @channel_cross_kind_reordered_core_false
example := @channel_cross_kind_reordered_not_refines
example := @channel_close_capture_slice_accepted
example := @channel_close_capture_observation_accepted
example := @channel_close_capture_projection_captured
example := @channel_close_capture_common_history_accepted
example := @channel_close_capture_core_true
example := @channel_close_capture_agreement
example := @channel_close_capture_shared_identity
example := @channel_close_capture_shared_domains
example := @channel_close_capture_impl_refines
example := @channel_close_no_capture_slice_accepted
example := @channel_close_no_capture_observation_accepted
example := @channel_close_no_capture_projection_captured
example := @channel_close_no_capture_common_history_accepted
example := @channel_close_no_capture_core_true
example := @channel_close_no_capture_agreement
example := @channel_close_no_capture_shared_identity
example := @channel_close_no_capture_shared_domains
example := @channel_close_no_capture_impl_refines
example := @channel_close_capture_substituted_core_false
example := @channel_close_capture_substituted_not_refines
example := @channel_send_target_trace
example := @channel_send_target_observation_accepted
example := @channel_send_target_projection_send_args
example := @channel_send_target_common_history_accepted
example := @channel_send_target_core_true
example := @channel_send_target_agreement
example := @channel_send_target_shared_identity
example := @channel_send_target_shared_domains
example := @channel_send_target_impl_refines
example := @channel_send_target_common_substituted_core_false
example := @channel_send_target_common_substituted_not_refines
example := @channel_send_target_trace_substituted_core_false
example := @channel_send_target_trace_substituted_not_refines
example := @channel_zero_target_present_trace
example := @channel_zero_target_present_observation_accepted
example := @channel_zero_target_absent_trace
example := @channel_zero_target_absent_observation_accepted
example := @channel_zero_target_present_projection_send_args
example := @channel_zero_target_absent_projection_send_args
example := @channel_zero_target_fresh_consumer_not_attached
example : (channelProjection channelZeroTargetPresentOps).map
    (fun p => p.sends.map (fun s => s.consumer)) = some [none] ∧
      (channelProjection channelZeroTargetAbsentOps).map
        (fun p => p.sends.map (fun s => s.consumer)) = some [none] :=
  channel_zero_target_fresh_consumer_not_attached
example := @channel_zero_target_projection_occurrences_differ
example := @channel_zero_target_send_matches_differ
example := @channel_zero_target_absent_common_history_accepted
example := @channel_zero_target_absent_core_true
example := @channel_zero_target_mismatch_core_false
example := @channel_zero_target_common_send_agrees_only_absent
example := @channel_zero_target_mismatch_not_refines

-- Issue #260: recorded-cut channel coverage, settled twin, read coverage and distinct witnesses.
example : ∀ cut : Nat,
    channelCommonAgreementCoreB channelJoinedCommonEndpointHistory
      channelSliceCrossKindReorderedSettledOps cut = false :=
  channel_cross_kind_reordered_settled_core_false
example : ChannelObservationAccepted channelSliceCrossKindReorderedSettledOps :=
  channel_cross_kind_reordered_settled_observation_accepted
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelCrossKindReorderedSettled with shared := s } } :=
  channel_cross_kind_reordered_settled_not_refines
example : (channelProjection channelSliceCrossKindReorderedSettledOps).map
    ChannelProjection.occurrences =
      (channelProjection channelSliceCrossKindReorderedOps).map
        ChannelProjection.occurrences := by decide
example := @channelProjection_settleClose_occurrences
example := @channel_terminal_join_implies_pre_settlement_order
example := @channel_endpoint_permuted_occurrences_eq
example := @channel_endpoint_permuted_accepts_cuts
example := @channel_closing_drain_prefix_buffer_matches
example : ∀ cut : Nat,
    channelCommonAgreementCoreB channelJoinedCommonEndpointHistory
      channelSliceCloseOnlyAgainstEndpointOps cut = false :=
  channel_close_only_against_endpoint_core_false
example : ∀ cut : Nat,
    channelCommonAgreementCoreB channelJoinedCommonEndpointHistory [] cut = false :=
  channel_empty_endpoint_core_false_all_cuts
example : ∀ cut : Nat,
    channelCommonAgreementCoreB channelJoinedCommonEndpointWrongCreditHistory [] cut = false :=
  channel_empty_wrong_credit_core_false_all_cuts
example : channelCommonAgreementCoreB channelPreSendCommonHistory [] 0 = true :=
  channel_pre_send_empty_cut_zero_accepted
example : SharedDomainsAgree sharedChannelPreSendEmpty :=
  channel_pre_send_empty_shared_domains
example : ∃ abs : AbstractExecution, HistoryAccepted channelPreSendCommonHistory abs :=
  channel_pre_send_common_accepted
example : ∀ (s : DomainIdentity) (cut : Nat),
    ¬ ImplementationRefines
      { admits := fun o =>
          o = { sharedChannelPresentEmptyEndpoint with channelCut := some cut, shared := s } } :=
  channel_joined_present_empty_cuts_not_refines
example : ∀ (s : DomainIdentity) (cut : Nat),
    ¬ ImplementationRefines
      { admits := fun o =>
          o = { sharedChannelPresentEmptyWrongCredit with channelCut := some cut, shared := s } } :=
  channel_joined_present_empty_wrong_credit_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelPresentEmptyNoCut with shared := s } } :=
  channel_joined_present_empty_no_cut_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedChannelPresentUnrelated with shared := s } } :=
  channel_joined_present_unrelated_not_refines
example : ¬ SharedDomainsActivityOK sharedChannelPresentEmptyNoCut :=
  channel_present_empty_no_cut_activity_false
example : ∀ s : DomainIdentity,
    ¬ SharedDomainsActivityOK { sharedChannelPresentEmptyNoCut with shared := s } :=
  channel_present_empty_no_cut_activity_false_all
example := @commonChannelOccurrences_eq_calls_filterMap
example : (commonChannelCalls channelJoinedCommonEndpointHistory).length = 3 := by decide
example :
    (commonChannelCallsVisibleThrough channelJoinedCommonEndpointHistory 3).length = 2 := by
  decide
example : channelCutBoundaryOK channelJoinedCommonEndpointHistory 3 = true := by decide
example : (ConcreteCall.channelOccurrence? (channelPreSendConcreteCall [])).isSome = true := by
  decide
example :
    (let s :=
        (channelRun? channelInitial channelSliceClosingDrainPrefixOps).getD channelInitial
     s.bufferedOccurrencesAgree
       (commonChannelOccurrencesVisibleThrough channelJoinedCommonEndpointHistory 3)) = true := by
  decide
example : (commonSuccessfulSubmitCoverages readJoinedCommonHistory).length = 1 := by decide
example : (readSuccessfulSubmitKeys readJoinedReadHistory).length = 1 := by decide
example : (readSubmitCoverages readJoinedReadHistory).length = 1 := by decide
example :
    (readCompletionSettlements readJoinedCommonHistory readJoinedReadHistory).length = 1 := by
  decide
example : readSubmitCoverageB readJoinedCommonHistory readJoinedReadHistory = true := by decide
example : readCompletionCoverageB readJoinedCommonHistory readJoinedReadHistory = true := by
  decide
example : List SubmitCoverageKey := commonSuccessfulSubmitCoverages readJoinedCommonHistory
example : List CompletionSettlementKey := commonCompletionSettlements readJoinedCommonHistory
example := channelPreSendConcreteCall
example := channelPreSendAbstractCall
example := channelPreSendCommonAbstract
example : readCommonAgreementB historySettlementCallEarlyCommit
    readPendingSubmitInvocationHistory = false :=
  read_joined_uncredited_call_agreement_false
example : readCommonAgreementB historySettlementEventEarlyCommit
    readPendingSubmitInvocationHistory = false :=
  read_joined_uncredited_event_agreement_false
example : readCommonAgreementB historySettlementPairedEarlyCommit
    readPendingSubmitInvocationHistory = false :=
  read_joined_uncredited_paired_agreement_false
example : readCommonAgreementB historySettlementCallEarlyCommit
    readCompletionWinHistory = false :=
  read_joined_uncredited_unrelated_agreement_false
example : readCommonAgreementB readJoinedCommonHistory
    readPendingSubmitInvocationHistory = false :=
  read_joined_pending_read_side_agreement_false
example : readCommonAgreementB historyGood readHiddenSubmitHistory = false :=
  read_hidden_read_submit_agreement_false
example : ReadHistoryAccepted readHiddenSubmitHistory :=
  read_hidden_submit_history_accepted
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadUncreditedCallInvocation with shared := s } } :=
  read_uncredited_call_invocation_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadUncreditedEventInvocation with shared := s } } :=
  read_uncredited_event_invocation_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadUncreditedPairedInvocation with shared := s } } :=
  read_uncredited_paired_invocation_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadUncreditedCallUnrelated with shared := s } } :=
  read_uncredited_unrelated_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadPendingAgainstCredited with shared := s } } :=
  read_joined_pending_read_side_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadHiddenSubmit with shared := s } } :=
  read_hidden_read_submit_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadJoinedPresentEmpty with shared := s } } :=
  read_joined_present_empty_not_refines
example : ∀ s : DomainIdentity,
    ¬ ImplementationRefines
      { admits := fun o => o = { sharedReadJoinedPresentUnrelated with shared := s } } :=
  read_joined_present_unrelated_not_refines
example := @read_joined_present_empty_agreement_false
example := @read_joined_present_unrelated_agreement_false
example := @common_completion_paired_one_settlement
example := @readSubmitCoverages_credit_some
example := @uncredited_submit_not_equal_visible_credited_read
example := @common_uncredited_submit_not_read_covered
example := @read_uncredited_submit_not_read_covered
example := @read_common_coverage_exact_once

example :
    (∃ (impl : Implementation) (obs : SharedObservation),
      impl.admits obs ∧ ImplementationRefines impl ∧
        (∃ r : ReadHistory, obs.read = some r) ∧ obs.channel = none) ∧
    (∃ (impl : Implementation) (obs : SharedObservation),
      impl.admits obs ∧ ImplementationRefines impl ∧
        (∃ ops : List ChannelOp, obs.channel = some ops) ∧ obs.read = none) ∧
    (∃ obsBase : SharedObservation,
      ∀ s : DomainIdentity,
        ¬ ImplementationRefines { admits := fun o => o = { obsBase with shared := s } }) ∧
    (∃ h : ConcreteHistory, ∀ abs : AbstractExecution, ¬ HistoryAccepted h abs) :=
  implementation_relation_falsifiable

-- Issue #264: concrete channel state machine, refinement and mutation controls.
example : cChanNew 0 = none := cChanNew_refuses_zero
example := @cChanNew_ok
example : cChanNew 1 = some cChanInitial1 := cChanInitial1_eq_new
example : CChanInv cChanInitial1 := cChanInitial1_inv
example : cChanCapacityOne cChanInitial1 := cChanInitial1_capacityOne
example : cChanProject cChanInitial1 = channelInitial := cChan_initial_project
example : CChanReachable cChanGoodTerminal := cChanGoodTerminal_reachable.1
example : CChanInv cChanGoodTerminal := cChanGoodTerminal_reachable.2.1
example : cChanCapacityOne cChanGoodTerminal := cChanGoodTerminal_reachable.2.2.1
example : CChanModelWellFormed cChanGoodTerminal :=
  cChanReachable_inv cChanGoodTerminal_reachable.1

example : (cChanTrySend cChanInitial1 (PayloadId.mk 1) (CreditId.mk 1)
    (NoticeId.mk 1)).outcome = .sent := by decide
example : (cChanTrySend cChanInitial1 (PayloadId.mk 1) (CreditId.mk 1)
    (NoticeId.mk 1)).state.bufferPayloads = [PayloadId.mk 1] := by decide
example : (cChanTryRecv (cChanTrySend cChanInitial1 (PayloadId.mk 1) (CreditId.mk 1)
    (NoticeId.mk 1)).state (WaiterId.mk 1)).outcome = .value (PayloadId.mk 1) := by decide
example : (cChanTryRecv cChanInitial1 (WaiterId.mk 0)).outcome = .empty := by decide
example : (cChanTrySend cChanGoodFullState (PayloadId.mk 2) (CreditId.mk 2)
    (NoticeId.mk 2)).outcome = .full := by decide
example := @cChanTrySend_ownership
example := @cChanTryRecv_ownership

example : (cChanAttach cChanGoodParkedReceiverState (NodeId.mk 0) desc0).stored = false := by
  decide
example : (cNode? cChanGoodParkedReceiverState (NodeId.mk 0)).map CNode.waiter =
    some (some desc0) := by decide
example : (cChanCancel cChanGoodParkedReceiverState (NodeId.mk 0)).returned =
    some desc0 := by decide
example : CChanReachable cChanGoodParkedReceiverState :=
  cChanMutantBaseStates_reachable.2.1
example : CChanReachable cChanGoodSendWakeState :=
  cChanMutantBaseStates_reachable.2.2.1
example : CChanReachable cChanGoodNodeDoneState :=
  cChanMutantBaseStates_reachable.2.2.2.2.1
example := @cChanAttach_stores_only_preparing
example := @cChanCancel_returns_or_marks
example := @cChanDetachFinish_releases_once
example := @cChanPark_shell_reference
example := @cChanNodeDestroy_preserves

example : (cChanClose cChanGoodFullState (NoticeId.mk 2)).state.bufferPayloads =
    [PayloadId.mk 1] := by decide
example : (cChanClose cChanGoodFullState (NoticeId.mk 2)).state.closed = true := by decide
example : cChanDestroy (cChanDestroy cChanGoodFullState) =
    cChanDestroy cChanGoodFullState := by decide
example := @cChanClose_preserves_buffered
example := @cChanDestroy_idempotent_drains_once

example : (cChanProject cChanGoodTerminal).phase = .closed := by decide
example := @cChanProject_inv
example := @cChan_step_refines
example := @cChanDestroy_quiescent_refines
example := @cChan_reachNoDestroy_refines
example := @CChanReachNoDestroy.init

example : ¬ CChanInv (cChanMutWrongWake cChanGoodSendWakeState) :=
  cChanMutants_rejected.1
example : ¬ CChanInv (cChanMutLostClose cChanGoodCloseNoticeState) :=
  cChanMutants_rejected.2.1
example : ¬ CChanInv (cChanMutOverwrite cChanGoodFullState) :=
  cChanMutants_rejected.2.2.1
example : ¬ CChanInv (cChanMutPrematureCredit cChanGoodFullState) :=
  cChanMutants_rejected.2.2.2.1
example : ¬ CChanInv (cChanMutDoubleShellRelease cChanGoodParkedReceiverState) :=
  cChanMutants_rejected.2.2.2.2.1
example : ¬ CChanInv (cChanMutStoreAfterPreparing cChanGoodNodeDoneState) :=
  cChanMutants_rejected.2.2.2.2.2.1
example : CChanInv cChanGoodTerminal := cChanMutants_rejected.2.2.2.2.2.2
example := @cChanGoodTerminal_reachable
example := @cChanMutantBaseStates_reachable
example := @cChanMutants_rejected

def rcConcreteChannelRecord : String :=
  let initCap := cChanInitial1.capacity
  let pid := PayloadId.mk 1
  let cred := CreditId.mk 1
  let nid := NoticeId.mk 1
  let wid := WaiterId.mk 1
  let sendRes := cChanTrySend cChanInitial1 pid cred nid
  let sendAccepted := decide (sendRes.outcome = .sent)
  let sendRetained := cRingOccupied sendRes.state.ring
  let recvRes := cChanTryRecv sendRes.state wid
  let recvValue := match recvRes.outcome with
    | .value p => p.val
    | _ => 0
  let recvDelivered := recvRes.state.ghost.deliveredPayloads.any
    (fun pair => decide (pair.1 = pid ∧ pair.2 = wid))
  let closeRes := cChanClose cChanGoodFullState (NoticeId.mk 2)
  let closeBuffered := (closeRes.state.bufferPayloads).length
  let closeAgain := cChanClose closeRes.state (NoticeId.mk 3)
  let closeSticky := decide (closeAgain.state = closeRes.state ∧ closeAgain.wakes = [])
  let destroyOnce := cChanDestroy cChanGoodFullState
  let destroyTwice := cChanDestroy destroyOnce
  let destroyIdempotent := decide (destroyTwice = destroyOnce)
  let newNode? := cChanNodeNew cChanInitial1 (NodeId.mk 0)
  let attachFirst := match newNode? with
    | some c => some (cChanAttach c (NodeId.mk 0) desc0)
    | none => none
  let waiterStored := match attachFirst with
    | some r => r.stored
    | none => false
  let waiterDropped := match attachFirst with
    | some r1 => cNodeDrops (cChanAttach r1.state (NodeId.mk 0) desc0).state
        (NodeId.mk 0)
    | none => 0
  let wrongWakeState := cChanMutWrongWake cChanGoodSendWakeState
  let wakeNoticeMatches := match wrongWakeState.ghost.notices.find?
      (fun n => decide (n.kind = .wake ∧ n.status = .detached)) with
    | some n => decide ((cChainDescs wrongWakeState).map CWaitDesc.waiter =
        n.captured.map DetachedWaiter.waiterId)
    | none => false
  let wrongWakeRejected := !wakeNoticeMatches
  let lostCloseState := cChanMutLostClose cChanGoodCloseNoticeState
  let lostCloseRejected :=
    lostCloseState.ghost.notices.any (fun n => decide (n.kind = .close)) &&
      decide (lostCloseState.closed = false)
  let overwriteState := cChanMutOverwrite cChanGoodFullState
  let overwriteRejected := decide
    (overwriteState.size > overwriteState.ringCap ∨
      overwriteState.size ≠ cRingOccupied overwriteState.ring)
  let prematureState := cChanMutPrematureCredit cChanGoodFullState
  let prematureCreditRejected := decide
    (prematureState.ghost.pendingCredits.length +
        prematureState.ghost.consumedCredits.length ≠
      prematureState.ghost.committedPayloads.length ∨
      prematureState.ghost.pendingCredits.length ≠ prematureState.size)
  let shellState := cChanMutDoubleShellRelease cChanGoodParkedReceiverState
  let doubleShellRejected := match cNode? shellState (NodeId.mk 0) with
    | some n => decide
        (n.shellRefs ≠ 1 + (if n.linked then 1 else 0) +
          (if n.id ∈ shellState.wakeChain then 1 else 0))
    | none => false
  let storeState := cChanMutStoreAfterPreparing cChanGoodNodeDoneState
  let storeAfterPreparingRejected :=
    storeState.nodes.any (fun n => decide (n.waiter.isSome = true ∧ n.state = .done))
  let projectedTerminal := cChanProject cChanGoodTerminal
  let refinesGood :=
    decide (cChanProject cChanInitial1 = channelInitial) &&
      decide (projectedTerminal.phase = .closed) &&
      projectedTerminal.closed &&
      projectedTerminal.buffer.isEmpty &&
      decide (projectedTerminal.deliveredPayloads = [(pid, wid)])
  s!"rc|role=model-behavior|case=concrete-channel|capacity={initCap}|sendAccepted={sendAccepted}|sendRetained={sendRetained}|recvValue={recvValue}|recvDelivered={recvDelivered}|closeBuffered={closeBuffered}|closeSticky={closeSticky}|destroyIdempotent={destroyIdempotent}|waiterStored={waiterStored}|waiterDropped={waiterDropped}|wrongWakeRejected={wrongWakeRejected}|lostCloseRejected={lostCloseRejected}|overwriteRejected={overwriteRejected}|prematureCreditRejected={prematureCreditRejected}|doubleShellRejected={doubleShellRejected}|storeAfterPreparingRejected={storeAfterPreparingRejected}|refinesGood={refinesGood}|done=1"

#eval IO.println rcConcreteChannelRecord

-- Concrete semaphore, one-permit mutex and waiter-node model (issue #266).
example : CSemInv (cSemNew 0) := cSemInitial_inv 0
example : CSemInv (cSemNew (2 ^ 64)) := cSemInitial_inv (2 ^ 64)
example : CSemInv (cSemNew 2) := cSemReachable_inv (CSemReachable.init 2)
example : CSemModelWellFormed (cSemNew 2) := cSemReachable_wellFormed (CSemReachable.init 2)

example : (cSemTryAcquire (cSemNew 1)).ok = true := by decide
example : (cSemTryAcquire (cSemNew 1)).state.permits = 0 := by decide
example : (cSemTryAcquire (cSemNew 0)).ok = false := by decide
example : (cSemTryAcquire (cSemNew 0)).state.ghost.blocked = 1 := by decide
example : (cSemTryAcquire cSemGoodDestroyed).state = cSemGoodDestroyed := by decide
example : (cSemTryAcquire cSemGoodDestroyed).ok = false := by decide
example : (cSemTryAcquireLocked (cSemNew 1)).ok = true := by decide
example : (cSemTryAcquireLocked (cSemNew 1)).state.permits = 0 := by decide
example : (cSemTryAcquireLocked cSemGoodDestroyed).state = cSemGoodDestroyed := by decide
example : (cSemTryAcquireLocked cSemGoodDestroyed).ok = false := by decide
example := @cSemTryAcquire_accounting
example := @cSemTryAcquireLocked_accounting

example : (cSemRelease cSemGoodParked).wakes = [cSemDesc 0] := by decide
example : cSemGoodReleasedWake.permits = 1 := by decide
example : (cSemRelease cSemGoodDestroyed).state = cSemGoodDestroyed := by decide
example : (cSemRelease cSemGoodDestroyed).wakes = [] := by decide
example := @cSemRelease_accounting

example : (cSemPark cSemGoodParked (NodeId.mk 0)).outcome = .refused := by decide
example : (cSemPark (cSemRun (cSemNew 0) [.nodeNew (NodeId.mk 0)]) (NodeId.mk 0)).outcome =
    .parked := by decide
example : (cSemPark (cSemRun (cSemNew 1) [.nodeNew (NodeId.mk 0)]) (NodeId.mk 0)).outcome =
    .served := by decide
example := @cSemPark_accounting

example : (cSemAttach (cSemRun (cSemNew 0) [.nodeNew (NodeId.mk 0)]) (NodeId.mk 0)
    (cSemDesc 0)).stored = true := by decide
example : (cSemAttach cSemGoodDestroyed (NodeId.mk 0) (cSemDesc 1)).stored = false := by decide
example : (cSemNode? (cSemAttach cSemGoodDestroyed (NodeId.mk 0) (cSemDesc 1)).state
    (NodeId.mk 0)).map CNode.descriptorDrops = some 2 := by decide
example := @cSemAttach_accounting

example : (cSemCancel cSemGoodParked (NodeId.mk 0)).returned = some (cSemDesc 0) := by decide
example : (cSemNode? (cSemCancel cSemGoodParked (NodeId.mk 0)).state (NodeId.mk 0)).map
    (fun n => (n.state, n.waiter, n.linked)) = some (.cancelled, none, false) := by decide
example := @cSemCancel_accounting
example := @cSemNodeDestroy_preserves
example : cSemNodeDestroy (cSemNodeDestroy cSemGoodParked (NodeId.mk 0)) (NodeId.mk 0) =
    cSemNodeDestroy cSemGoodParked (NodeId.mk 0) := by decide
example : cSemDestroy (cSemDestroy cSemGoodParked) = cSemDestroy cSemGoodParked := by decide
example : cSemDestroy cSemGoodParked = cSemGoodDestroyed := by decide
example : (cSemNode? (cSemDestroy cSemGoodParked) (NodeId.mk 0)).map
    (fun n => (n.state, n.waiter, n.linked, n.shellRefs, n.descriptorDrops)) =
    some (.done, none, false, 1, 1) := by decide
example := @cSemDestroy_idempotent_drains_once

example := @cSemPermitRepr_roundtrip
example : cSemPermitToNat (cSemPermitRepr (2 ^ 128)) = 2 ^ 128 := by decide
example : cSemPermitRepr (2 ^ 64) = { fast := 0, limbs := [1] } := by decide
example : cSemPermitRepr (2 ^ 128) = { fast := 0, limbs := [0, 0, 1] } := by decide
example : cSemPermitRepr (2 ^ 64 + 1) = { fast := 1, limbs := [1] } := by decide
example : (cSemPermitRepr (2 ^ 256 - 1)).limbs.length = 6 := by decide
example := @cSemFullWidth_carry_borrow_witness

example : cSemProject (cSemNew 2) = SemState.initial 2 := cSem_initial_project 2
example : (cSemProject (cSemNew 2)).permits = 2 := by decide
example : SemInv (cSemProject cSemGoodFullWidth) :=
  cSemProject_inv
    (cSemReachable_inv cSemGoodStates_reachable_and_inv.2.2.2.2.2.2.2.2.2.2.2.2.1)
    (by decide)
example : SemInv (cSemProject (cSemRun (cSemNew 1) [.tryAcquire])) :=
  cSemProject_inv
    (cSemReachable_inv (CSemReachable.step (CSemReachable.init 1)
      (CSemStep.tryAcquire (ok := true) (by decide))))
    (by decide)
example := @cSemProject_inv
example := @cSem_step_refines
example {c c' : CSemState} (hinv : CSemInv c) (hlive : cSemLive c)
    (hstep : CSemStep (.park (NodeId.mk 0)) c c')
    (hout : (cSemPark c (NodeId.mk 0)).outcome = .served) :
    cSemProject c' = (SemState.acquire (cSemProject c)).1 ∧
      (SemState.acquire (cSemProject c)).2 = true := by
  have h := (cSem_step_refines hinv hlive
    (by decide : (.park (NodeId.mk 0) : CSemOp) ≠ .destroy) hstep).2
  simpa [hout] using h
example : SemReachable (cSemProject (cSemNew 2)) :=
  cSem_reachable_refines (CSemReachable.init 2) (by decide)
example := @cSem_reachable_refines
example := @cSemMutex_net_count_bound
example := @cSemMutex_matched_witness
example := @cSemMutex_unmatched_release_witness
example := @cSemMutex_unmatched_release_two_acquires_witness
example : cSemGoodMutexUnmatchedRelease.permits = 2 := by decide
example : cSemOutstanding cSemGoodMutexUnmatchedTwoAcquires = 1 := by decide
example : cSemOutstanding cSemGoodMutexMatched = 0 := by decide

example := @cSemGoodStates_reachable_and_inv
example : CSemReachable cSemGoodEmpty := cSemGoodStates_reachable_and_inv.1
example := @cSemGoodState_shapes
example : cSemGoodParked.waiters.nodes = [NodeId.mk 0] := by decide
example : cSemGoodFullWidth.permits = 2 ^ 64 := by decide

example := @cSemMutants_rejected
example : ¬ CSemInv (cSemMutTruncatePermits cSemGoodFullWidth) :=
  cSemMutants_rejected.1
example : ¬ CSemInv (cSemMutAccounting cSemGoodAcquired) :=
  cSemMutants_rejected.2.1
example : ¬ CSemInv (cSemMutDestroyedPermits cSemGoodDestroyed) :=
  cSemMutants_rejected.2.2.1
example : ¬ CSemInv (cSemMutDestroyedWaiters cSemGoodParked) :=
  cSemMutants_rejected.2.2.2.1
example : ¬ CSemInv (cSemMutDropWaiters cSemGoodParked) :=
  cSemMutants_rejected.2.2.2.2.1
example : ¬ CSemInv (cSemMutReleaseKeepsWaiters cSemGoodParked) :=
  cSemMutants_rejected.2.2.2.2.2.1
example : ¬ CSemInv (cSemMutDoubleShellRelease cSemGoodParked) :=
  cSemMutants_rejected.2.2.2.2.2.2.1
example : ¬ CSemInv (cSemMutWaiterOnDone cSemGoodDestroyed) :=
  cSemMutants_rejected.2.2.2.2.2.2.2.1
example : ¬ CSemInv (cSemMutBothDescriptors cSemGoodParked) :=
  cSemMutants_rejected.2.2.2.2.2.2.2.2.1
example : CSemInv cSemGoodFullWidth := cSemMutants_rejected.2.2.2.2.2.2.2.2.2.1
example : CSemInv cSemGoodAcquired := cSemMutants_rejected.2.2.2.2.2.2.2.2.2.2.1
example : CSemInv cSemGoodDestroyed := cSemMutants_rejected.2.2.2.2.2.2.2.2.2.2.2.1
example : CSemInv cSemGoodParked := cSemMutants_rejected.2.2.2.2.2.2.2.2.2.2.2.2

def rcConcreteSemaphoreRecord : String :=
  let node0Id : NodeId := NodeId.mk 0
  let node0 (c : CSemState) : CNode := (cSemNode? c node0Id).getD { id := node0Id }
  let parkedNode := node0 cSemGoodParked
  let servedNode := node0 cSemGoodServedPark
  let releasedNode := node0 cSemGoodReleasedWake
  let destroyedNode := node0 cSemGoodDestroyed
  let fullWidthRepr := cSemPermitRepr cSemGoodFullWidth.permits
  let acquireFull := cSemTryAcquire cSemGoodFullWidth
  let fullWidthBorrow :=
    decide (acquireFull.ok = true) &&
    decide (acquireFull.state.permits = 2 ^ 64 - 1) &&
    decide (cSemPermitRepr acquireFull.state.permits = { fast := 2 ^ 64 - 1, limbs := [] })
  let mutantChecks : List Bool := [
    decide (¬ CSemInv (cSemMutTruncatePermits cSemGoodFullWidth)),
    decide (¬ CSemInv (cSemMutAccounting cSemGoodAcquired)),
    decide (¬ CSemInv (cSemMutDestroyedPermits cSemGoodDestroyed)),
    decide (¬ CSemInv (cSemMutDestroyedWaiters cSemGoodParked)),
    decide (¬ CSemInv (cSemMutDropWaiters cSemGoodParked)),
    decide (¬ CSemInv (cSemMutReleaseKeepsWaiters cSemGoodParked)),
    decide (¬ CSemInv (cSemMutDoubleShellRelease cSemGoodParked)),
    decide (¬ CSemInv (cSemMutWaiterOnDone cSemGoodDestroyed)),
    decide (¬ CSemInv (cSemMutBothDescriptors cSemGoodParked))]
  let mutantsRejected := (mutantChecks.filter (fun b => b)).length
  let proj := cSemProject cSemGoodFullWidth
  let projectionGood :=
    decide (proj.permits = 2 ^ 64) &&
    decide (proj.acquired = 0) &&
    decide (proj.released = 1) &&
    decide (proj.initialPermits = 2 ^ 64 - 1)
  let destroyedAttach := cSemAttach cSemGoodDestroyed node0Id (cSemDesc 1)
  let goodInvariants :=
    decide (CSemInv cSemGoodEmpty) &&
    decide (CSemInv cSemGoodAcquired) &&
    decide (CSemInv cSemGoodParked) &&
    decide (CSemInv cSemGoodServedPark) &&
    decide (CSemInv cSemGoodReleasedWake) &&
    decide (CSemInv cSemGoodDestroyed) &&
    decide (CSemInv cSemGoodFullWidth) &&
    decide (CSemInv cSemGoodMutexIdle) &&
    decide (CSemInv cSemGoodMutexHeld) &&
    decide (CSemInv cSemGoodMutexMatched) &&
    decide (CSemInv cSemGoodMutexUnmatchedRelease) &&
    decide (CSemInv cSemGoodMutexUnmatchedTwoAcquires)
  s!"rc|role=model-behavior|case=concrete-semaphore|emptyPermits={cSemGoodEmpty.permits}|acquiredPermits={cSemGoodAcquired.permits}|acquiredCount={cSemGoodAcquired.ghost.acquired}|parkedWaiters={cSemGoodParked.waiters.nodes.length}|parkedShellRefs={parkedNode.shellRefs}|parkedLinked={parkedNode.linked}|servedPermits={cSemGoodServedPark.permits}|servedPreparing={decide (servedNode.state = .preparing)}|releasePermits={cSemGoodReleasedWake.permits}|releaseWakes={(cSemRelease cSemGoodParked).wakes.length}|releaseTaken={decide (releasedNode.state = .taken)}|destroyDestroyed={cSemGoodDestroyed.destroyed}|destroyWaiters={cSemGoodDestroyed.waiters.nodes.length}|destroyDrops={destroyedNode.descriptorDrops}|destroyIdempotent={decide (cSemDestroy (cSemDestroy cSemGoodParked) = cSemDestroy cSemGoodParked)}|fullWidthPermits={cSemGoodFullWidth.permits}|fullWidthFast={fullWidthRepr.fast}|fullWidthLimbCount={fullWidthRepr.limbs.length}|fullWidthLimb0={fullWidthRepr.limbs.getD 0 0}|fullWidthBorrow={fullWidthBorrow}|mutexUnmatchedPermits={cSemGoodMutexUnmatchedRelease.permits}|mutexUnmatchedOutstanding={cSemOutstanding cSemGoodMutexUnmatchedTwoAcquires}|mutexMatchedOutstanding={cSemOutstanding cSemGoodMutexMatched}|mutantsRejected={mutantsRejected}|projectionInitial={decide (cSemProject (cSemNew 2) = SemState.initial 2)}|projectionGood={projectionGood}|destroyedAttachStored={destroyedAttach.stored}|destroyedAttachDrops={(node0 destroyedAttach.state).descriptorDrops}|destroyedParkRefused={decide ((cSemPark cSemGoodDestroyed node0Id).outcome = .refused)}|goodInvariants={goodInvariants}|done=1"

#eval IO.println rcConcreteSemaphoreRecord

LEAN
    for name in "${theorems[@]}"; do
      printf '#print axioms %s\n' "$name"
    done
    # Private helper theorems are not addressable by source syntax outside the module;
    # look them up by their environment-resolved internal names and collect their axioms.
    printf 'open Lean in\n'
    printf '#eval show CoreM Unit from do\n'
    printf '  let env ← getEnv\n'
    printf '  let privatePrefixes : List String := [\n'
    printf '    "_private.LeanInCore.Model.RuntimeContract.0.LeanInCore.Model.RuntimeContract.",\n'
    printf '    "_private.LeanInCoreProofs.Model.SyncCoreConcrete.0.LeanInCoreProofs.Model.SyncCoreConcrete."]\n'
    printf '  let names : List String := [\n'
    for name in "${private_theorems[@]}"; do
      printf '    "%s",\n' "$name"
    done
    printf '  ]\n'
    printf '%s\n' \
      '  for short in names do' \
      '    let candidates := privatePrefixes.map (fun p => String.toName (p ++ short))' \
      '    let found := candidates.filter (fun n => env.contains n)' \
      '    match found with' \
      '    | [] => throwError "missing private declaration {short}"' \
      '    | [full] =>' \
      '      let axioms ← Lean.collectAxioms full' \
      '      let rendered := String.intercalate ", " (axioms.toList.map toString)' \
      '      if axioms.isEmpty then' \
      "        IO.println s!\"'{full}' does not depend on any axioms\"" \
      '      else' \
      "        IO.println s!\"'{full}' depends on axioms: [{rendered}]\"" \
      '    | _ => throwError "ambiguous private declaration {short}"'
  } >"$work/LL4Checker.lean"

  local checker_rc=0
  (cd leanin-core-proofs && LEAN_PATH="$repo_root/leanin-core-proofs/.lake/build/lib/lean:$repo_root/leanin-core/.lake/build/lib/lean" \
    timeout "$build_watchdog" lake env lean "$work/LL4Checker.lean") >"$work/checker.log" 2>&1
  checker_rc=$?
  if [ "$checker_rc" -eq 124 ]; then
    setup_error "the temporary LL4 checker exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$checker_rc" -eq 0 ] ||
    setup_error "the temporary LL4 checker did not compile (missing declaration or failed proof)" \
      "$(grep -n -m 40 -E 'error:|unknown identifier|type mismatch' "$work/checker.log" || true)" \
      "$(grep -n -m 1 'LL4Checker\.lean:[0-9]*:' "$work/checker.log" \
        | sed -E 's/.*LL4Checker\.lean:([0-9]+):.*/\1/' \
        | while read -r ln; do [ -n "$ln" ] && sed -n "$((ln - 4)),$((ln + 4))p" "$work/LL4Checker.lean"; done)" \
      "$(tail -n 20 "$work/checker.log")"

  # Model behavior records from #eval.
  local sem_rec mailbox_rec breaking_rec handoff_rec
  local ring_rec wake_proto_rec arm_rec slot_rec guards_rec
  local credit_rec effect_rec channel_rec concrete_channel_rec io_seam_rec
  local mailbox_public_rec queue_rec mutex_rec refusal_rec trusted_base_rec new_evidence_rec
  local read_replay_rec issue253_rec issue258_rec concrete_semaphore_rec
  sem_rec="$(grep -F 'rc|role=model-behavior|case=sem|' "$work/checker.log" || true)"
  mailbox_rec="$(grep -F 'rc|role=model-behavior|case=mailbox-closing|' "$work/checker.log" || true)"
  breaking_rec="$(grep -F 'rc|role=model-behavior|case=wake-breaking|' "$work/checker.log" || true)"
  handoff_rec="$(grep -F 'rc|role=model-behavior|case=obj-handoff|' "$work/checker.log" || true)"
  ring_rec="$(grep -F 'rc|role=model-behavior|case=ring-ab|' "$work/checker.log" || true)"
  wake_proto_rec="$(grep -F 'rc|role=model-behavior|case=wake-protocol|' "$work/checker.log" || true)"
  arm_rec="$(grep -F 'rc|role=model-behavior|case=spsc-arm|' "$work/checker.log" || true)"
  slot_rec="$(grep -F 'rc|role=model-behavior|case=slot-reuse|' "$work/checker.log" || true)"
  guards_rec="$(grep -F 'rc|role=model-behavior|case=regression-guards|' "$work/checker.log" || true)"
  credit_rec="$(grep -F 'rc|role=model-behavior|case=credit-teardown|' "$work/checker.log" || true)"
  effect_rec="$(grep -F 'rc|role=model-behavior|case=effects-fastpath|' "$work/checker.log" || true)"
  channel_rec="$(grep -F 'rc|role=model-behavior|case=channel-slice|' "$work/checker.log" || true)"
  concrete_channel_rec="$(grep -F 'rc|role=model-behavior|case=concrete-channel|' "$work/checker.log" || true)"
  concrete_semaphore_rec="$(grep -F 'rc|role=model-behavior|case=concrete-semaphore|' "$work/checker.log" || true)"
  io_seam_rec="$(grep -F 'rc|role=model-behavior|case=io-seam|' "$work/checker.log" || true)"
  read_replay_rec="$(grep -F 'rc|role=model-behavior|case=read-replay|' "$work/checker.log" || true)"
  issue253_rec="$(grep -F 'rc|role=model-behavior|case=issue-253|' "$work/checker.log" || true)"
  issue258_rec="$(grep -F 'rc|role=model-behavior|case=issue-258|' "$work/checker.log" || true)"
  mailbox_public_rec="$(grep -F 'rc|role=model-behavior|case=mailbox-public|' "$work/checker.log" || true)"
  queue_rec="$(grep -F 'rc|role=model-behavior|case=queue-identity|' "$work/checker.log" || true)"
  mutex_rec="$(grep -F 'rc|role=model-behavior|case=mutex-matched|' "$work/checker.log" || true)"
  refusal_rec="$(grep -F 'rc|role=model-behavior|case=refusal-sticky|' "$work/checker.log" || true)"
  trusted_base_rec="$(grep -F 'rc|role=model-behavior|case=trusted-base|' "$work/checker.log" || true)"
  new_evidence_rec="$(grep -F 'rc|role=model-behavior|case=post-r228-evidence|' "$work/checker.log" || true)"
  local n
  for n in "sem:$sem_rec" "mailbox:$mailbox_rec" "wake:$breaking_rec" "handoff:$handoff_rec" \
    "ring:$ring_rec" "wake-protocol:$wake_proto_rec" "spsc-arm:$arm_rec" \
    "slot:$slot_rec" "guards:$guards_rec" "credit:$credit_rec" "effect:$effect_rec" \
    "channel:$channel_rec" "concrete-channel:$concrete_channel_rec" "concrete-semaphore:$concrete_semaphore_rec" "io-seam:$io_seam_rec" "read-replay:$read_replay_rec" \
    "issue-253:$issue253_rec" \
    "issue-258:$issue258_rec" \
    "mailbox-public:$mailbox_public_rec" \
    "queue-identity:$queue_rec" "mutex-matched:$mutex_rec" "refusal-sticky:$refusal_rec" \
    "trusted-base:$trusted_base_rec" "post-r228-evidence:$new_evidence_rec"; do
    local label="${n%%:*}" rec="${n#*:}"
    if [ -z "$rec" ]; then
      setup_error "LL4 checker produced no model-behavior record for $label" "$(tail -n 30 "$work/checker.log")"
    fi
    if [ "$(printf '%s\n' "$rec" | grep -c '^' || true)" -ne 1 ]; then
      setup_error "LL4 checker produced multiple model-behavior records for $label"
    fi
  done
  assert_field "$sem_rec" releasePermits 2
  assert_field "$sem_rec" releaseReleased 1
  assert_field "$sem_rec" firstAccept true
  assert_field "$sem_rec" secondAccept true
  assert_field "$sem_rec" permits 0
  assert_field "$sem_rec" thirdAccept false
  assert_field "$sem_rec" blocked 1
  printf 'll4|role=model-behavior|case=sem|releasePermits=2|firstAccept=true|secondAccept=true|permits=0|thirdAccept=false|blocked=1|done=1\n'

  assert_field "$mailbox_rec" offer accepted
  assert_field "$mailbox_rec" phase closing
  assert_field "$mailbox_rec" buffered 1
  assert_field "$mailbox_rec" settle blocked
  printf 'll4|role=model-behavior|case=mailbox-closing|offer=accepted|phase=closing|buffered=1|settle=blocked|done=1\n'

  assert_field "$breaking_rec" policy strict
  assert_field "$breaking_rec" fallbackWakes 1
  assert_field "$breaking_rec" refusedOwnerWakes 1
  assert_field "$breaking_rec" breaksStrict true
  printf 'll4|role=model-behavior|case=wake-breaking|policy=strict|fallbackWakes=1|breaksStrict=true|done=1\n'

  assert_field "$handoff_rec" borrowedOutcome accepted
  assert_field "$handoff_rec" borrowedRetained 1
  assert_field "$handoff_rec" borrowedStored 1
  assert_field "$handoff_rec" borrowedDropped 0
  assert_field "$handoff_rec" borrowedReturned false
  assert_field "$handoff_rec" borrowedRefsDelta 1
  assert_field "$handoff_rec" borrowedPublished true
  assert_field "$handoff_rec" borrowedMarked true
  assert_field "$handoff_rec" ownedOutcome accepted
  assert_field "$handoff_rec" ownedRetained 0
  assert_field "$handoff_rec" ownedStored 1
  assert_field "$handoff_rec" ownedDropped 0
  assert_field "$handoff_rec" ownedReturned false
  assert_field "$handoff_rec" ownedRefsDelta 0
  assert_field "$handoff_rec" ownedPublished true
  assert_field "$handoff_rec" ownedMarked true
  assert_field "$handoff_rec" borrowedRefusedOutcome refused
  assert_field "$handoff_rec" borrowedRefusedRetained 0
  assert_field "$handoff_rec" borrowedRefusedDropped 0
  assert_field "$handoff_rec" borrowedRefusedStored 0
  assert_field "$handoff_rec" borrowedRefusedReturned true
  assert_field "$handoff_rec" borrowedRefusedRefsDelta 0
  assert_field "$handoff_rec" borrowedRefusedDropsDelta 0
  assert_field "$handoff_rec" borrowedRefusedPublishedUnchanged true
  assert_field "$handoff_rec" borrowedPreMarkMarked true
  assert_field "$handoff_rec" borrowedPreMarkRefsDelta 0
  assert_field "$handoff_rec" ownedRefusedOutcome refused
  assert_field "$handoff_rec" ownedRefusedRetained 0
  assert_field "$handoff_rec" ownedRefusedDropped 0
  assert_field "$handoff_rec" ownedRefusedStored 0
  assert_field "$handoff_rec" ownedRefusedReturned true
  assert_field "$handoff_rec" ownedRefusedRefsDelta 0
  assert_field "$handoff_rec" ownedRefusedDropsDelta 0
  assert_field "$handoff_rec" ownedRefusedPublishedUnchanged true
  assert_field "$handoff_rec" badBorrowedRefusalDropDropped 1
  assert_field "$handoff_rec" badOwnedAcceptDoubleStoreStored 2

  assert_field "$ring_rec" commitA committed:1
  assert_field "$ring_rec" notifyA kickFailed
  assert_field "$ring_rec" phaseA closing
  assert_field "$ring_rec" faultedA true
  assert_field "$ring_rec" kickDebt 1
  assert_field "$ring_rec" retainedA '[1]'
  assert_field "$ring_rec" drainableA '[1]'
  assert_field "$ring_rec" commitB refused:faulted
  assert_field "$ring_rec" bRetained false
  assert_field "$ring_rec" bDrainable false
  assert_field "$ring_rec" refusedB '[2]'
  assert_field "$ring_rec" retainedB '[1]'
  assert_field "$ring_rec" startArmed true
  assert_field "$ring_rec" legacyA wakeFailed
  assert_field "$ring_rec" legacyB wakeFailed
  assert_field "$ring_rec" rollbackAllowed false
  assert_field "$ring_rec" payloadMayBeRetained true
  printf 'll4|role=model-behavior|case=ring-ab|commitA=committed:1|notifyA=kickFailed|phaseA=closing|faultedA=true|kickDebt=1|retainedA=[1]|drainableA=[1]|commitB=refused:faulted|bRetained=false|bDrainable=false|refusedB=[2]|retainedB=[1]|startArmed=true|legacyA=wakeFailed|legacyB=wakeFailed|rollbackAllowed=false|done=1\n'

  assert_field "$wake_proto_rec" committed true
  assert_field "$wake_proto_rec" ready true
  assert_field "$wake_proto_rec" payload 1
  assert_field "$wake_proto_rec" noticeStatus delivered:strictRefused
  assert_field "$wake_proto_rec" ownerAdmitted true
  assert_field "$wake_proto_rec" stoppedCleanup true
  assert_field "$wake_proto_rec" reparkedGeneration 1
  assert_field "$wake_proto_rec" sharedWakes 0
  assert_field "$wake_proto_rec" sharedRefusals 0
  printf 'll4|role=model-behavior|case=wake-protocol|committed=true|ready=true|payload=1|noticeStatus=delivered:strictRefused|ownerAdmitted=true|stoppedCleanup=true|reparkedGeneration=1|done=1\n'

  assert_field "$arm_rec" armedProjection true
  assert_field "$arm_rec" parkedSubscription true
  assert_field "$arm_rec" parkedProjection true
  assert_field "$arm_rec" publishedSubscription false
  assert_field "$arm_rec" publishedProjection false
  assert_field "$arm_rec" obligation 0:1
  assert_field "$arm_rec" faulted true
  assert_field "$arm_rec" queuedProjection false
  printf 'll4|role=model-behavior|case=spsc-arm|armedProjection=true|parkedSubscription=true|parkedProjection=true|publishedSubscription=false|publishedProjection=false|obligation=0:1|faulted=true|queuedProjection=false|done=1\n'

  assert_field "$slot_rec" extractedState extracting
  assert_field "$slot_rec" extractedSafeFree false
  assert_field "$slot_rec" destroyedTombstoned true
  assert_field "$slot_rec" destroyedDrainComplete true
  assert_field "$slot_rec" destroyedSafeFree false
  assert_field "$slot_rec" destroyedState extracting
  assert_field "$slot_rec" destroyIdempotent true
  assert_field "$slot_rec" releasedState closed
  assert_field "$slot_rec" releasedSafeFree true
  assert_field "$slot_rec" abortedOwner 1:7
  assert_field "$slot_rec" discharged '[1]'
  assert_field "$slot_rec" publishedPayloads '[1, 2]'
  assert_field "$slot_rec" takenPayloads '[1, 2]'
  assert_field "$slot_rec" reuseDischarged '[1, 2]'
  printf 'll4|role=model-behavior|case=slot-reuse|extractedState=extracting|destroyedTombstoned=true|destroyedDrainComplete=true|destroyedSafeFree=false|releasedState=closed|releasedSafeFree=true|abortedOwner=1:7|publishedPayloads=[1, 2]|takenPayloads=[1, 2]|done=1\n'

  assert_field "$guards_rec" zeroRefs 0
  assert_field "$guards_rec" zeroPins 0
  assert_field "$guards_rec" pinnedPins 1
  assert_field "$guards_rec" locked true
  assert_field "$guards_rec" allocations 0
  assert_field "$guards_rec" pendingBefore 1
  assert_field "$guards_rec" pendingAfterComplete 0
  assert_field "$guards_rec" completedAfterComplete 1
  assert_field "$guards_rec" pendingKnown '[0]'
  assert_field "$guards_rec" completedKnown '[0]'
  printf 'll4|role=model-behavior|case=regression-guards|zeroRefs=0|zeroPins=0|pinnedPins=1|locked=true|allocations=0|pendingAfterComplete=0|completedAfterComplete=1|done=1\n'
  assert_field "$credit_rec" credits 2
  assert_field "$credit_rec" sameObject true
  assert_field "$credit_rec" ids '[1, 2]'
  assert_field "$credit_rec" teardownIds '[1, 2]'
  assert_field "$credit_rec" teardownConsumed '[true, true]'
  assert_field "$credit_rec" teardownOwnersCleared true
  assert_field "$credit_rec" residualLive 0
  assert_field "$credit_rec" idempotent true
  assert_field "$credit_rec" swappedIds '[2, 1]'
  assert_field "$credit_rec" swappedDiffers true
  printf 'll4|role=model-behavior|case=credit-teardown|credits=2|sameObject=true|ids=[1, 2]|teardownIds=[1, 2]|teardownConsumed=[true, true]|residualLive=0|idempotent=true|swappedDiffers=true|done=1\n'

  assert_field "$effect_rec" leanInvokeLocked true
  assert_field "$effect_rec" leanAllocLocked true
  assert_field "$effect_rec" finalDropLocked true
  assert_field "$effect_rec" wakeResolveLocked true
  assert_field "$effect_rec" nativeAllocLocked false
  assert_field "$effect_rec" nativeOwnershipLocked false
  assert_field "$effect_rec" ownershipFastPath false
  assert_field "$effect_rec" finalDropFastPath true
  assert_field "$effect_rec" badInvokesLean true
  assert_field "$effect_rec" badHeldLock true
  assert_field "$effect_rec" badDrops true
  assert_field "$effect_rec" badTakesLock true
  assert_field "$effect_rec" badAllocates true
  assert_field "$effect_rec" badControlCell true
  assert_field "$effect_rec" badDropEffectCount 1
  assert_field "$effect_rec" offerOwnershipWork true
  assert_field "$effect_rec" coordLocked true
  printf 'll4|role=model-behavior|case=effects-fastpath|leanInvokeLocked=true|leanAllocLocked=true|finalDropLocked=true|wakeResolveLocked=true|nativeAllocLocked=false|nativeOwnershipLocked=false|ownershipFastPath=false|finalDropFastPath=true|badInvokesLean=true|badHeldLock=true|badDrops=true|badTakesLock=true|badAllocates=true|badControlCell=true|done=1\n'

  assert_field "$channel_rec" capacity 1
  assert_field "$channel_rec" phaseClosed true
  assert_field "$channel_rec" closed true
  assert_field "$channel_rec" bufferCount 0
  assert_field "$channel_rec" committed '[1]'
  assert_field "$channel_rec" delivered '[1:1]'
  assert_field "$channel_rec" w0 done
  assert_field "$channel_rec" w1 closed
  assert_field "$channel_rec" waiterCount 2
  assert_field "$channel_rec" retainedCount 1
  assert_field "$channel_rec" pendingCredits '[]'
  assert_field "$channel_rec" consumedCredits '[1]'
  assert_field "$channel_rec" stoppedOwners '[7:9]'
  assert_field "$channel_rec" refusedOwnerWakes 1
  assert_field "$channel_rec" noDetached true
  assert_field "$channel_rec" entriesDisposed true
  assert_field "$channel_rec" mixedBulkOps 12
  assert_field "$channel_rec" mixedCancelRetireOps 14
  assert_field "$channel_rec" freshReceiveOps 8
  assert_field "$channel_rec" closingDrainOps 8
  assert_field "$channel_rec" closingDrainNoTakeOps 7
  assert_field "$channel_rec" staleCancelRetireOps 14
  assert_field "$channel_rec" closingDrainOk true
  assert_field "$channel_rec" closingDrainNoTakeRejected true
  assert_field "$channel_rec" staleCancelRetireRejected true
  assert_field "$channel_rec" wakeNotice retired
  assert_field "$channel_rec" closeNotice retired
  assert_field "$channel_rec" resolutionRoute '[strictRefused:7, accepted:8]'
  assert_field "$channel_rec" holdingLock false
  assert_field "$channel_rec" wakeResolutions 3
  assert_field "$channel_rec" swappedPhase open
  assert_field "$channel_rec" swappedBuffer '[1]'
  assert_field "$channel_rec" swappedPending '[1]'
  assert_field "$channel_rec" swappedDelivered 0
  printf 'll4|role=model-behavior|case=channel-slice|capacity=1|phaseClosed=true|closed=true|bufferCount=0|committed=[1]|delivered=[1:1]|w0=done|w1=closed|waiterCount=2|retainedCount=1|pendingCredits=[]|consumedCredits=[1]|stoppedOwners=[7:9]|refusedOwnerWakes=1|noDetached=true|entriesDisposed=true|mixedBulkOps=12|mixedCancelRetireOps=14|freshReceiveOps=8|closingDrainOps=8|closingDrainNoTakeOps=7|staleCancelRetireOps=14|closingDrainOk=true|closingDrainNoTakeRejected=true|staleCancelRetireRejected=true|wakeNotice=retired|closeNotice=retired|resolutionRoute=[strictRefused:7, accepted:8]|holdingLock=false|wakeResolutions=3|swappedPhase=open|swappedBuffer=[1]|swappedPending=[1]|swappedDelivered=0|done=1\n'

  assert_field "$concrete_channel_rec" capacity 1
  assert_field "$concrete_channel_rec" sendAccepted true
  assert_field "$concrete_channel_rec" sendRetained 1
  assert_field "$concrete_channel_rec" recvValue 1
  assert_field "$concrete_channel_rec" recvDelivered true
  assert_field "$concrete_channel_rec" closeBuffered 1
  assert_field "$concrete_channel_rec" closeSticky true
  assert_field "$concrete_channel_rec" destroyIdempotent true
  assert_field "$concrete_channel_rec" waiterStored true
  assert_field "$concrete_channel_rec" waiterDropped 1
  assert_field "$concrete_channel_rec" wrongWakeRejected true
  assert_field "$concrete_channel_rec" lostCloseRejected true
  assert_field "$concrete_channel_rec" overwriteRejected true
  assert_field "$concrete_channel_rec" prematureCreditRejected true
  assert_field "$concrete_channel_rec" doubleShellRejected true
  assert_field "$concrete_channel_rec" storeAfterPreparingRejected true
  assert_field "$concrete_channel_rec" refinesGood true
  assert_field "$concrete_channel_rec" done 1
  printf 'll4|role=model-behavior|case=concrete-channel|capacity=1|sendAccepted=true|sendRetained=1|recvValue=1|recvDelivered=true|closeBuffered=1|closeSticky=true|destroyIdempotent=true|waiterStored=true|waiterDropped=1|wrongWakeRejected=true|lostCloseRejected=true|overwriteRejected=true|prematureCreditRejected=true|doubleShellRejected=true|storeAfterPreparingRejected=true|refinesGood=true|done=1\n'
  assert_field "$concrete_semaphore_rec" emptyPermits 0
  assert_field "$concrete_semaphore_rec" acquiredPermits 0
  assert_field "$concrete_semaphore_rec" acquiredCount 1
  assert_field "$concrete_semaphore_rec" parkedWaiters 1
  assert_field "$concrete_semaphore_rec" parkedShellRefs 2
  assert_field "$concrete_semaphore_rec" parkedLinked true
  assert_field "$concrete_semaphore_rec" servedPermits 0
  assert_field "$concrete_semaphore_rec" servedPreparing true
  assert_field "$concrete_semaphore_rec" releasePermits 1
  assert_field "$concrete_semaphore_rec" releaseWakes 1
  assert_field "$concrete_semaphore_rec" releaseTaken true
  assert_field "$concrete_semaphore_rec" destroyDestroyed true
  assert_field "$concrete_semaphore_rec" destroyWaiters 0
  assert_field "$concrete_semaphore_rec" destroyDrops 1
  assert_field "$concrete_semaphore_rec" destroyIdempotent true
  assert_field "$concrete_semaphore_rec" fullWidthPermits 18446744073709551616
  assert_field "$concrete_semaphore_rec" fullWidthFast 0
  assert_field "$concrete_semaphore_rec" fullWidthLimbCount 1
  assert_field "$concrete_semaphore_rec" fullWidthLimb0 1
  assert_field "$concrete_semaphore_rec" fullWidthBorrow true
  assert_field "$concrete_semaphore_rec" mutexUnmatchedPermits 2
  assert_field "$concrete_semaphore_rec" mutexUnmatchedOutstanding 1
  assert_field "$concrete_semaphore_rec" mutexMatchedOutstanding 0
  assert_field "$concrete_semaphore_rec" mutantsRejected 9
  assert_field "$concrete_semaphore_rec" projectionInitial true
  assert_field "$concrete_semaphore_rec" projectionGood true
  assert_field "$concrete_semaphore_rec" destroyedAttachStored false
  assert_field "$concrete_semaphore_rec" destroyedAttachDrops 2
  assert_field "$concrete_semaphore_rec" destroyedParkRefused true
  assert_field "$concrete_semaphore_rec" goodInvariants true
  assert_field "$concrete_semaphore_rec" done 1
  printf 'll4|role=model-behavior|case=concrete-semaphore|emptyPermits=0|acquiredPermits=0|acquiredCount=1|parkedWaiters=1|parkedShellRefs=2|parkedLinked=true|servedPermits=0|servedPreparing=true|releasePermits=1|releaseWakes=1|releaseTaken=true|destroyDestroyed=true|destroyWaiters=0|destroyDrops=1|destroyIdempotent=true|fullWidthPermits=18446744073709551616|fullWidthFast=0|fullWidthLimbCount=1|fullWidthLimb0=1|fullWidthBorrow=true|mutexUnmatchedPermits=2|mutexUnmatchedOutstanding=1|mutexMatchedOutstanding=0|mutantsRejected=9|projectionInitial=true|projectionGood=true|destroyedAttachStored=false|destroyedAttachDrops=2|destroyedParkRefused=true|goodInvariants=true|done=1\n'
  assert_field "$io_seam_rec" submitted 2
  assert_field "$io_seam_rec" pending 1
  assert_field "$io_seam_rec" cancelRequested 0
  assert_field "$io_seam_rec" terminal 1
  assert_field "$io_seam_rec" k1Status terminal:cancelled
  assert_field "$io_seam_rec" k2Status pending
  assert_field "$io_seam_rec" swappedStatus none
  assert_field "$io_seam_rec" handlePhase closing
  assert_field "$io_seam_rec" bufferReleased true
  assert_field "$io_seam_rec" backendRetired true
  assert_field "$io_seam_rec" physicalAck true
  assert_field "$io_seam_rec" clock 0
  assert_field "$io_seam_rec" timeoutCount 0
  assert_field "$io_seam_rec" wakePending false
  assert_field "$io_seam_rec" wakeCoalesced 0
  assert_field "$io_seam_rec" readinessObs 1
  assert_field "$io_seam_rec" readinessActive false
  assert_field "$io_seam_rec" terminalEvents 1
  assert_field "$io_seam_rec" terminalKeysUnique true
  assert_field "$io_seam_rec" duplicateHandleId false
  assert_field "$io_seam_rec" reservedChildren 0
  assert_field "$io_seam_rec" claimedChildren 0
  assert_field "$read_replay_rec" cancelAccepted true
  assert_field "$read_replay_rec" completionAccepted true
  assert_field "$read_replay_rec" dualAccepted true
  assert_field "$read_replay_rec" permAccepted true
  assert_field "$read_replay_rec" negRejected true
  assert_field "$read_replay_rec" negCount 18
  assert_field "$read_replay_rec" cancelStatus terminal:cancelled
  assert_field "$read_replay_rec" cancelDebt 0
  assert_field "$read_replay_rec" cancelCredit none
  assert_field "$read_replay_rec" cancelPhase closed
  assert_field "$read_replay_rec" cancelAck true
  assert_field "$read_replay_rec" cancelBufferAuthority false
  assert_field "$read_replay_rec" completionStatus terminal:readCompleted
  assert_field "$read_replay_rec" completionDebt 0
  assert_field "$read_replay_rec" completionCredit none
  assert_field "$read_replay_rec" completionPhase closed
  assert_field "$read_replay_rec" completionAck true
  assert_field "$read_replay_rec" completionBufferAuthority false
  assert_field "$read_replay_rec" dualStatus terminal:readCompleted
  assert_field "$read_replay_rec" dualDebt 0
  assert_field "$read_replay_rec" dualCredit none
  assert_field "$read_replay_rec" dualPhase closed
  assert_field "$read_replay_rec" unfinishedAccepted true
  assert_field "$read_replay_rec" openPrefixAccepted true
  assert_field "$read_replay_rec" openPrefixRetired false
  assert_field "$read_replay_rec" cancelHolder none
  assert_field "$read_replay_rec" cancelReleased true
  assert_field "$read_replay_rec" cancelCoverage true
  assert_field "$read_replay_rec" cancelPrefixUnique true
  assert_field "$read_replay_rec" cancelRetired true
  assert_field "$read_replay_rec" completionHolder none
  assert_field "$read_replay_rec" completionReleased true
  assert_field "$read_replay_rec" completionCoverage true
  assert_field "$read_replay_rec" completionPrefixUnique true
  assert_field "$read_replay_rec" completionRetired true
  assert_field "$read_replay_rec" dualHolder none
  assert_field "$read_replay_rec" dualReleased true
  assert_field "$read_replay_rec" ackBeforeRelease true
  assert_field "$read_replay_rec" releaseBeforeRetire true
  assert_field "$read_replay_rec" cancelBeforeTerminal true
  assert_field "$read_replay_rec" terminalBeforeRelease true
  assert_field "$read_replay_rec" pendingSubmitAccepted true
  assert_field "$read_replay_rec" callOnlyAccepted false
  assert_field "$read_replay_rec" substitutedAccepted false
  assert_field "$read_replay_rec" substitutedFieldsOK false
  assert_field "$issue253_rec" missingReadReleaseRejected true
  assert_field "$issue253_rec" creditedCompleteCallRejected true
  assert_field "$issue253_rec" commitBeforeRejected true
  assert_field "$issue253_rec" commitAfterRejected true
  assert_field "$issue253_rec" earlyCommitLateReturnAccepted true
  assert_field "$issue253_rec" earlyCommitPendingAccepted true
  assert_field "$issue253_rec" pendingCloseRejected true
  assert_field "$issue253_rec" pendingSubmitRejected true
  assert_field "$issue253_rec" earlyCommitTimingOK true
  assert_field "$issue253_rec" earlyCommitPendingTimingOK true
  assert_field "$issue253_rec" commitBeforeTimingOK false
  assert_field "$issue253_rec" commitAfterTimingOK false
  assert_field "$issue253_rec" pendingCloseRecordOK false
  assert_field "$issue253_rec" pendingSubmitRecordOK false
  assert_field "$issue253_rec" tieLegalCanonicalIds '[0, 1]'
  assert_field "$issue253_rec" tieReversedCanonicalIds '[0, 1]'
  assert_field "$issue253_rec" earlyCommitVisibility '[1, 3, 7]'
  assert_field "$issue253_rec" earlyPendingVisibility '[1, 3, 7]'
  assert_field "$issue253_rec" commonRequestCount 0
  assert_field "$issue253_rec" commonCreditOwnerCount 1
  assert_field "$issue253_rec" readRequestCount 1
  assert_field "$issue253_rec" readCreditOwnerCount 0
  assert_field "$issue253_rec" sharedNoticesNonzero true
  assert_field "$issue253_rec" sharedWaitersNonzero true
  assert_field "$issue258_rec" repeatedPayloadRejected true
  assert_field "$issue258_rec" repeatedPayloadUnique true
  assert_field "$issue258_rec" repeatedPayloadCommits '[1, 1]'
  assert_field "$issue258_rec" freshPayloadAccepted true
  assert_field "$issue258_rec" freshPayloadUnique true
  assert_field "$issue258_rec" freshPayloadCommits '[1, 2]'
  assert_field "$issue258_rec" noCommitCallRejected true
  assert_field "$issue258_rec" noCommitEventRejected true
  assert_field "$issue258_rec" noCommitPairedRejected true
  assert_field "$issue258_rec" earlyCommitCallAccepted true
  assert_field "$issue258_rec" earlyCommitEventAccepted true
  assert_field "$issue258_rec" earlyCommitPairedAccepted true
  assert_field "$issue258_rec" tiedReversedRejected true
  assert_field "$issue258_rec" tiedLegalAccepted true
  assert_field "$issue258_rec" keyPrefixMatch true
  assert_field "$issue258_rec" keyPrefixSubmitted '[1]'
  assert_field "$issue258_rec" keyPrefixCompleted '[1]'
  assert_field "$issue258_rec" keyPrefixClosed false
  assert_field "$issue258_rec" readAgreement true
  assert_field "$issue258_rec" readAccepted true
  assert_field "$issue258_rec" readCommonOK true
  assert_field "$issue258_rec" readRequired true
  assert_field "$issue258_rec" readSummaryRequests 2
  assert_field "$issue258_rec" readSummaryCredits 2
  assert_field "$issue258_rec" readSummaryNotices 0
  assert_field "$issue258_rec" readSummaryWaiters 0
  assert_field "$issue258_rec" readSummaryNonempty true
  assert_field "$issue258_rec" cut1Credit none
  assert_field "$issue258_rec" cut1Holder none
  assert_field "$issue258_rec" cut1Status none
  assert_field "$issue258_rec" cut1Debt 0
  assert_field "$issue258_rec" cut1Common '[]'
  assert_field "$issue258_rec" cut1CommonCount 0
  assert_field "$issue258_rec" cut2Credit some:1
  assert_field "$issue258_rec" cut2Holder some:1
  assert_field "$issue258_rec" cut2Status pending
  assert_field "$issue258_rec" cut2Debt 1
  assert_field "$issue258_rec" cut2Common '[1:1]'
  assert_field "$issue258_rec" cut2CommonCount 1
  assert_field "$issue258_rec" cut8Credit some:1
  assert_field "$issue258_rec" cut8Holder some:1
  assert_field "$issue258_rec" cut8Status terminal:readCompleted
  assert_field "$issue258_rec" cut8Debt 1
  assert_field "$issue258_rec" cut8Common '[1:1]'
  assert_field "$issue258_rec" cut8CommonCount 1
  assert_field "$issue258_rec" cut9Credit none
  assert_field "$issue258_rec" cut9Holder none
  assert_field "$issue258_rec" cut9Status terminal:readCompleted
  assert_field "$issue258_rec" cut9Debt 1
  assert_field "$issue258_rec" cut9Common '[]'
  assert_field "$issue258_rec" cut9CommonCount 0
  assert_field "$issue258_rec" missingReadSignal true
  assert_field "$issue258_rec" earlyCompletionAgreement false
  assert_field "$issue258_rec" ownerRenameReadAccepted true
  assert_field "$issue258_rec" ownerRenameAgreement false
  assert_field "$issue258_rec" creditRenameReadAccepted true
  assert_field "$issue258_rec" creditRenameAgreement false
  assert_field "$issue258_rec" spliceReadAgreement false
  assert_field "$issue258_rec" spliceCompletionAgreement false
  assert_field "$issue258_rec" failedSingletonEmptyRejected true
  assert_field "$issue258_rec" failedSingletonPopulatedRejected true
  assert_field "$issue258_rec" storagePermReadAccepted true
  assert_field "$issue258_rec" storagePermCommonOK true
  assert_field "$issue258_rec" storagePermAgreement true
  assert_field "$issue258_rec" storagePermSharedIdentity true
  assert_field "$issue258_rec" storagePermNonidentity true
  assert_field "$issue258_rec" renamedReadAccepted true
  assert_field "$issue258_rec" renamedCommonOK true
  assert_field "$issue258_rec" renamedAgreement true
  assert_field "$issue258_rec" renamedSharedIdentity true
  assert_field "$issue258_rec" renamedDistinct true
  assert_field "$issue258_rec" readImplEvidence true
  assert_field "$issue258_rec" channelOpenCore true
  assert_field "$issue258_rec" channelOpenCommonOK true
  assert_field "$issue258_rec" channelOpenSharedIdentity true
  assert_field "$issue258_rec" channelPrefixTrace true
  assert_field "$issue258_rec" channelPrefixPhase closing
  assert_field "$issue258_rec" channelPrefixOngoing true
  assert_field "$issue258_rec" channelPrefixObservationAccepted true
  assert_field "$issue258_rec" channelPrefixEndpointCore true
  assert_field "$issue258_rec" channelPrefixEndpointSharedIdentity true
  assert_field "$issue258_rec" channelPrefixEndpointCommonOK true
  assert_field "$issue258_rec" channelTerminalObservationAccepted true
  assert_field "$issue258_rec" channelTerminalClean true
  assert_field "$issue258_rec" channelTerminalRunClosed true
  assert_field "$issue258_rec" channelTerminalCore true
  assert_field "$issue258_rec" channelEndpointCommonOK true
  assert_field "$issue258_rec" channelEndpointSharedIdentity true
  assert_field "$issue258_rec" channelSummaryRequests 0
  assert_field "$issue258_rec" channelSummaryCredits 1
  assert_field "$issue258_rec" channelSummaryNotices 2
  assert_field "$issue258_rec" channelSummaryWaiters 1
  assert_field "$issue258_rec" channelSummaryNonempty true
  assert_field "$issue258_rec" channelNoTakeObservationAccepted false
  assert_field "$issue258_rec" channelNoTakeRejected true
  assert_field "$issue258_rec" channelNoTakeRunNone true
  assert_field "$issue258_rec" channelWrongCreditCore false
  assert_field "$issue258_rec" channelWrongCreditSharedIdentity true
  assert_field "$issue258_rec" channelWrongCreditRejected true
  assert_field "$issue258_rec" channelConsumerSubstitutedCore false
  assert_field "$issue258_rec" channelConsumerSubstitutedObservationAccepted true
  assert_field "$issue258_rec" channelConsumerSubstitutedRejected true
  assert_field "$issue258_rec" channelGenerationSubstitutedCore false
  assert_field "$issue258_rec" channelGenerationSubstitutedObservationAccepted true
  assert_field "$issue258_rec" channelGenerationSubstitutedRejected true
  assert_field "$issue258_rec" channelMissingChannelSignal true
  assert_field "$issue258_rec" channelOpenImplEvidence true
  assert_field "$issue258_rec" channelImplEvidence true
  assert_field "$issue258_rec" prefixImplEvidence true
  assert_field "$issue258_rec" crossKindReorderedCoreFalse true
  assert_field "$issue258_rec" crossKindOrder 'projection:send,take,close;common:send,close,take'
  assert_field "$issue258_rec" closeCaptureCoreTrue true
  assert_field "$issue258_rec" capturedArgs '[[11, 0, 0, 1, 7]]'
  assert_field "$issue258_rec" closeCaptureSubstitutedFalse true
  assert_field "$issue258_rec" noCaptureCoreTrue true
  assert_field "$issue258_rec" noCaptureArgs '[[11]]'
  assert_field "$issue258_rec" sendTargetCoreTrue true
  assert_field "$issue258_rec" sendTargetArgs '[[5, 1, 10, 1, 0, 0, 1, 7]]'
  assert_field "$issue258_rec" sendTargetSubstitutedCoreFalse true
  assert_field "$issue258_rec" sendTargetTraceSubstitutedCoreFalse true
  assert_field "$issue258_rec" zeroTargetPresentArgs '[[5, 1, 0, 1, 0, 0, 0, 0]]'
  assert_field "$issue258_rec" zeroTargetAbsentArgs '[[5, 0, 0, 0, 0, 0, 0, 0]]'
  assert_field "$issue258_rec" zeroTargetProjectionsDiffer true
  assert_field "$issue258_rec" zeroTargetMismatchCoreFalse true
  assert_field "$issue258_rec" zeroTargetCommonAgreesOnlyAbsent true
  assert_field "$issue258_rec" prefixSendConsumers '[none]'
  assert_field "$issue258_rec" terminalSendConsumer '[0:0:some:7]'
  assert_field "$issue258_rec" terminalTakeConsumer '[0:0:some:7]'
  assert_field "$issue258_rec" zeroTargetFreshNotAttached true
  assert_field "$issue258_rec" zeroTargetFreshRouteMismatchCoreFalse true
  assert_field "$issue258_rec" closeCaptureRequiresChannel true
  assert_field "$issue258_rec" closeOnlyMissingViewSignal true
  assert_field "$issue258_rec" crossKindSettledCoreFalse true
  assert_field "$issue258_rec" crossKindSettledOrder 'projection:send,take,close;common:send,close,take'
  assert_field "$issue258_rec" settleCloseProjectionPreserves true
  assert_field "$issue258_rec" crossKindSettledObservationAccepted true
  assert_field "$issue258_rec" channelPrefixCutAccepted true
  assert_field "$issue258_rec" channelPrefixWrongCutRejected true
  assert_field "$issue258_rec" channelCloseOnlyCutsRejected true
  assert_field "$issue258_rec" channelEmptyEndpointCutsRejected true
  assert_field "$issue258_rec" channelEmptyWrongCreditCutsRejected true
  assert_field "$issue258_rec" channelPreSendEmptyAccepted true
  assert_field "$issue258_rec" channelEmptyMissingCutSignal true
  assert_field "$issue258_rec" presentEmptyEndpointRejected true
  assert_field "$issue258_rec" presentEmptyThroughCloseRejected true
  assert_field "$issue258_rec" presentEmptyWrongCreditRejected true
  assert_field "$issue258_rec" presentEmptyNoCutRejected true
  assert_field "$issue258_rec" presentUnrelatedRejected true
  assert_field "$issue258_rec" preSendEmptyActivityOK true
  assert_field "$issue258_rec" closingPrefixBufferMatches true
  assert_field "$issue258_rec" permutedCommonOrderEq true
  assert_field "$issue258_rec" permutedPrefixAccepted true
  assert_field "$issue258_rec" permutedTerminalAccepted true
  assert_field "$issue258_rec" uncreditedCallAgreement false
  assert_field "$issue258_rec" uncreditedEventAgreement false
  assert_field "$issue258_rec" uncreditedPairedAgreement false
  assert_field "$issue258_rec" uncreditedUnrelatedAgreement false
  assert_field "$issue258_rec" pendingReadAgreement false
  assert_field "$issue258_rec" hiddenReadAgreement false
  assert_field "$issue258_rec" creditedReadAgreement true
  assert_field "$issue258_rec" readSubmitCoverageComplete true
  assert_field "$issue258_rec" readCompletionCoverageComplete true
  assert_field "$issue258_rec" pairedSettlementExactOnce true
  assert_field "$issue258_rec" pairedSettlementForms true
  assert_field "$issue258_rec" falsifiableReadOnly true
  assert_field "$issue258_rec" falsifiableChannelOnly true
  assert_field "$issue258_rec" falsifiableDistinctWitnesses true
  printf 'll4|role=model-behavior|case=issue-258|repeatedPayloadRejected=true|repeatedPayloadUnique=true|repeatedPayloadCommits=[1, 1]|freshPayloadAccepted=true|freshPayloadUnique=true|freshPayloadCommits=[1, 2]|noCommitCallRejected=true|noCommitEventRejected=true|noCommitPairedRejected=true|earlyCommitCallAccepted=true|earlyCommitEventAccepted=true|earlyCommitPairedAccepted=true|tiedReversedRejected=true|tiedLegalAccepted=true|keyPrefixMatch=true|keyPrefixSubmitted=[1]|keyPrefixCompleted=[1]|keyPrefixClosed=false|readAgreement=true|readAccepted=true|readCommonOK=true|readRequired=true|readSummaryRequests=2|readSummaryCredits=2|readSummaryNotices=0|readSummaryWaiters=0|readSummaryNonempty=true|cut1Credit=none|cut1Holder=none|cut1Status=none|cut1Debt=0|cut1Common=[]|cut1CommonCount=0|cut2Credit=some:1|cut2Holder=some:1|cut2Status=pending|cut2Debt=1|cut2Common=[1:1]|cut2CommonCount=1|cut8Credit=some:1|cut8Holder=some:1|cut8Status=terminal:readCompleted|cut8Debt=1|cut8Common=[1:1]|cut8CommonCount=1|cut9Credit=none|cut9Holder=none|cut9Status=terminal:readCompleted|cut9Debt=1|cut9Common=[]|cut9CommonCount=0|missingReadSignal=true|earlyCompletionAgreement=false|ownerRenameReadAccepted=true|ownerRenameAgreement=false|creditRenameReadAccepted=true|creditRenameAgreement=false|spliceReadAgreement=false|spliceCompletionAgreement=false|failedSingletonEmptyRejected=true|failedSingletonPopulatedRejected=true|storagePermReadAccepted=true|storagePermCommonOK=true|storagePermAgreement=true|storagePermSharedIdentity=true|storagePermNonidentity=true|renamedReadAccepted=true|renamedCommonOK=true|renamedAgreement=true|renamedSharedIdentity=true|renamedDistinct=true|readImplEvidence=true|channelOpenCore=true|channelOpenCommonOK=true|channelOpenSharedIdentity=true|channelPrefixTrace=true|channelPrefixPhase=closing|channelPrefixOngoing=true|channelPrefixObservationAccepted=true|channelPrefixEndpointCore=true|channelPrefixEndpointSharedIdentity=true|channelPrefixEndpointCommonOK=true|channelTerminalObservationAccepted=true|channelTerminalClean=true|channelTerminalRunClosed=true|channelTerminalCore=true|channelEndpointCommonOK=true|channelEndpointSharedIdentity=true|channelSummaryRequests=0|channelSummaryCredits=1|channelSummaryNotices=2|channelSummaryWaiters=1|channelSummaryNonempty=true|channelNoTakeObservationAccepted=false|channelNoTakeRejected=true|channelNoTakeRunNone=true|channelWrongCreditCore=false|channelWrongCreditSharedIdentity=true|channelWrongCreditRejected=true|channelConsumerSubstitutedCore=false|channelConsumerSubstitutedObservationAccepted=true|channelConsumerSubstitutedRejected=true|channelGenerationSubstitutedCore=false|channelGenerationSubstitutedObservationAccepted=true|channelGenerationSubstitutedRejected=true|channelMissingChannelSignal=true|channelOpenImplEvidence=true|channelImplEvidence=true|prefixImplEvidence=true|crossKindReorderedCoreFalse=true|crossKindOrder=projection:send,take,close;common:send,close,take|closeCaptureCoreTrue=true|capturedArgs=[[11, 0, 0, 1, 7]]|closeCaptureSubstitutedFalse=true|noCaptureCoreTrue=true|noCaptureArgs=[[11]]|sendTargetCoreTrue=true|sendTargetArgs=[[5, 1, 10, 1, 0, 0, 1, 7]]|sendTargetSubstitutedCoreFalse=true|sendTargetTraceSubstitutedCoreFalse=true|zeroTargetPresentArgs=[[5, 1, 0, 1, 0, 0, 0, 0]]|zeroTargetAbsentArgs=[[5, 0, 0, 0, 0, 0, 0, 0]]|zeroTargetProjectionsDiffer=true|zeroTargetMismatchCoreFalse=true|zeroTargetCommonAgreesOnlyAbsent=true|prefixSendConsumers=[none]|terminalSendConsumer=[0:0:some:7]|terminalTakeConsumer=[0:0:some:7]|zeroTargetFreshNotAttached=true|zeroTargetFreshRouteMismatchCoreFalse=true|closeCaptureRequiresChannel=true|closeOnlyMissingViewSignal=true|done=1\n'
  assert_field "$new_evidence_rec" goodCalls 2
  assert_field "$new_evidence_rec" badCalls 2
  assert_field "$new_evidence_rec" reorderedCalls 2
  assert_field "$new_evidence_rec" totalsEqual true
  assert_field "$new_evidence_rec" goodLinearization '[1, 3]'
  assert_field "$new_evidence_rec" channelSliceOps 15
  assert_field "$new_evidence_rec" terminalShapes true
  assert_field "$new_evidence_rec" obligationsOpen true
  assert_field "$new_evidence_rec" historyFifoRejected true
  assert_field "$new_evidence_rec" historyRefusedBackingRejected true
  assert_field "$new_evidence_rec" historyCloseResultRejected true
  assert_field "$new_evidence_rec" historyBadEffectRejected true
  assert_field "$new_evidence_rec" historyRefusedCloseOpen true
  assert_field "$new_evidence_rec" historySubmitAfterCloseRefused true
  assert_field "$new_evidence_rec" historyRefusedTakeEmpty true
  assert_field "$new_evidence_rec" completionTransferAccepted true
  assert_field "$new_evidence_rec" completionFutureRejected true
  assert_field "$new_evidence_rec" completionDoubleConsumeRejected true
  assert_field "$new_evidence_rec" completionWrongCreditRejected true
  assert_field "$new_evidence_rec" completionCreationRejected true
  assert_field "$new_evidence_rec" submitEffectRejected true
  assert_field "$new_evidence_rec" submitConsumedTransferRejected true
  assert_field "$new_evidence_rec" closeCommitOverlapRejected true
  assert_field "$new_evidence_rec" closedTakeEmptyAccepted true
  assert_field "$new_evidence_rec" pairedTransferRejected true
  printf 'll4|role=model-behavior|case=read-replay|cancelAccepted=true|completionAccepted=true|dualAccepted=true|permAccepted=true|negRejected=true|negCount=18|cancelStatus=terminal:cancelled|cancelDebt=0|cancelCredit=none|cancelPhase=closed|cancelAck=true|cancelBufferAuthority=false|completionStatus=terminal:readCompleted|completionDebt=0|completionCredit=none|completionPhase=closed|completionAck=true|completionBufferAuthority=false|dualStatus=terminal:readCompleted|dualDebt=0|dualCredit=none|dualPhase=closed|unfinishedAccepted=true|openPrefixAccepted=true|openPrefixRetired=false|cancelHolder=none|cancelReleased=true|cancelCoverage=true|cancelPrefixUnique=true|cancelRetired=true|completionHolder=none|completionReleased=true|completionCoverage=true|completionPrefixUnique=true|completionRetired=true|dualHolder=none|dualReleased=true|ackBeforeRelease=true|releaseBeforeRetire=true|cancelBeforeTerminal=true|terminalBeforeRelease=true|pendingSubmitAccepted=true|callOnlyAccepted=false|substitutedAccepted=false|substitutedFieldsOK=false|done=1\n'
  printf 'll4|role=model-behavior|case=issue-253|missingReadReleaseRejected=true|creditedCompleteCallRejected=true|commitBeforeRejected=true|commitAfterRejected=true|earlyCommitLateReturnAccepted=true|earlyCommitPendingAccepted=true|pendingCloseRejected=true|pendingSubmitRejected=true|earlyCommitTimingOK=true|earlyCommitPendingTimingOK=true|commitBeforeTimingOK=false|commitAfterTimingOK=false|pendingCloseRecordOK=false|pendingSubmitRecordOK=false|tieLegalCanonicalIds=[0, 1]|tieReversedCanonicalIds=[0, 1]|earlyCommitVisibility=[1, 3, 7]|earlyPendingVisibility=[1, 3, 7]|commonRequestCount=0|commonCreditOwnerCount=1|readRequestCount=1|readCreditOwnerCount=0|sharedNoticesNonzero=true|sharedWaitersNonzero=true|done=1\n'
  printf 'll4|role=model-behavior|case=post-r228-evidence|goodCalls=2|badCalls=2|reorderedCalls=2|totalsEqual=true|goodLinearization=[1, 3]|channelSliceOps=15|terminalShapes=true|obligationsOpen=true|historyFifoRejected=true|historyRefusedBackingRejected=true|historyCloseResultRejected=true|historyBadEffectRejected=true|historyRefusedCloseOpen=true|historySubmitAfterCloseRefused=true|historyRefusedTakeEmpty=true|completionTransferAccepted=true|completionFutureRejected=true|completionDoubleConsumeRejected=true|completionWrongCreditRejected=true|completionCreationRejected=true|submitEffectRejected=true|submitConsumedTransferRejected=true|closeCommitOverlapRejected=true|closedTakeEmptyAccepted=true|pairedTransferRejected=true|done=1\n'
  printf 'll4|role=model-behavior|case=io-seam|submitted=2|pending=1|cancelRequested=0|terminal=1|k1Status=terminal:cancelled|k2Status=pending|swappedStatus=none|handlePhase=closing|bufferReleased=true|backendRetired=true|physicalAck=true|clock=0|timeoutCount=0|wakePending=false|wakeCoalesced=0|readinessObs=1|readinessActive=false|terminalEvents=1|terminalKeysUnique=true|duplicateHandleId=false|reservedChildren=0|claimedChildren=0|done=1\n'
  printf 'll4|role=model-behavior|case=obj-handoff|borrowedOutcome=accepted|borrowedRetained=1|borrowedStored=1|borrowedDropped=0|borrowedReturned=false|borrowedRefsDelta=1|borrowedPublished=true|borrowedMarked=true|ownedOutcome=accepted|ownedRetained=0|ownedStored=1|ownedDropped=0|ownedReturned=false|ownedRefsDelta=0|ownedPublished=true|ownedMarked=true|borrowedRefusedOutcome=refused|borrowedRefusedRetained=0|borrowedRefusedDropped=0|borrowedRefusedStored=0|borrowedRefusedReturned=true|borrowedRefusedRefsDelta=0|borrowedRefusedDropsDelta=0|borrowedRefusedPublishedUnchanged=true|borrowedPreMarkMarked=true|borrowedPreMarkRefsDelta=0|ownedRefusedOutcome=refused|ownedRefusedRetained=0|ownedRefusedDropped=0|ownedRefusedStored=0|ownedRefusedReturned=true|ownedRefusedRefsDelta=0|ownedRefusedDropsDelta=0|ownedRefusedPublishedUnchanged=true|badBorrowedRefusalDropDropped=1|badOwnedAcceptDoubleStoreStored=2|done=1\n'


  assert_field "$mailbox_public_rec" closePhase closing
  assert_field "$mailbox_public_rec" closeTake empty
  assert_field "$mailbox_public_rec" publicCloseTake closed
  assert_field "$mailbox_public_rec" drainTake item
  assert_field "$mailbox_public_rec" secondTake empty
  assert_field "$mailbox_public_rec" publicSecondTake closed
  assert_field "$mailbox_public_rec" beforeSettlePhase closing
  assert_field "$mailbox_public_rec" reopenPhase open
  assert_field "$mailbox_public_rec" reopenMonotone false
  assert_field "$mailbox_public_rec" reopenBreaksInv true
  assert_field "$mailbox_public_rec" repeatCloseNoop true
  printf 'll4|role=model-behavior|case=mailbox-public|closePhase=closing|closeTake=empty|publicCloseTake=closed|drainTake=item|secondTake=empty|publicSecondTake=closed|reopenPhase=open|reopenMonotone=false|reopenBreaksInv=true|done=1\n'

  assert_field "$queue_rec" fifoOrder '[1, 2]'
  assert_field "$queue_rec" orderMutantOrder '[2, 1]'
  assert_field "$queue_rec" identityMutantOrder '[1, 1]'
  assert_field "$queue_rec" orderTotalsSame true
  assert_field "$queue_rec" orderHistoryMatches false
  assert_field "$queue_rec" identityTotalsSame true
  assert_field "$queue_rec" identityHistoryMatches false
  assert_field "$queue_rec" capacityOneFull true
  assert_field "$queue_rec" zeroCreateRefused true
  assert_field "$queue_rec" acceptedCount 2
  assert_field "$queue_rec" drainedCount 2
  assert_field "$queue_rec" bufferLength 0
  printf 'll4|role=model-behavior|case=queue-identity|fifoOrder=[1, 2]|orderMutantOrder=[2, 1]|identityMutantOrder=[1, 1]|orderTotalsSame=true|orderHistoryMatches=false|identityTotalsSame=true|identityHistoryMatches=false|capacityOneFull=true|zeroCreateRefused=true|done=1\n'

  assert_field "$mutex_rec" oldReleasePermits 2
  assert_field "$mutex_rec" oldFirstAccept true
  assert_field "$mutex_rec" oldSecondAccept true
  assert_field "$mutex_rec" oldAcquired 2
  assert_field "$mutex_rec" oldReleased 1
  assert_field "$mutex_rec" oldOutstanding 1
  assert_field "$mutex_rec" oldPermits 0
  assert_field "$mutex_rec" matchedFirstAccept true
  assert_field "$mutex_rec" matchedHeldAfterFirst 1
  assert_field "$mutex_rec" matchedSecondAccept false
  assert_field "$mutex_rec" matchedHeldAfterSecond 1
  assert_field "$mutex_rec" matchedReleaseAccept true
  assert_field "$mutex_rec" matchedHeldAfterRelease 0
  assert_field "$mutex_rec" matchedReleasedCount 1
  assert_field "$mutex_rec" unmatchedReleaseAccept false
  assert_field "$mutex_rec" unmatchedHeldAfter 0
  assert_field "$mutex_rec" twoHeldLength 2

  printf 'll4|role=model-behavior|case=mutex-matched|oldSecondAccept=true|oldOutstanding=1|matchedSecondAccept=false|matchedHeldAfterSecond=1|matchedReleaseAccept=true|unmatchedReleaseAccept=false|twoHeldLength=2|done=1\n'

  assert_field "$refusal_rec" closedOffer closed
  assert_field "$refusal_rec" closedTake closed
  assert_field "$refusal_rec" closedRetryOffer closed
  assert_field "$refusal_rec" closedRetryTake closed
  assert_field "$refusal_rec" sameGeneration true
  assert_field "$refusal_rec" newGenerationOffer ok
  assert_field "$refusal_rec" newGenerationAdvanced true
  assert_field "$refusal_rec" invalidOffer invalid
  assert_field "$refusal_rec" correctedOffer ok
  assert_field "$refusal_rec" pressureOffer backpressure
  assert_field "$refusal_rec" pressureTake wouldBlock
  assert_field "$refusal_rec" relievedTake ok
  assert_field "$refusal_rec" attemptFailureOffer attemptFailed
  assert_field "$refusal_rec" newAttemptOffer ok
  assert_field "$refusal_rec" permanentOffer unrecoverable
  assert_field "$refusal_rec" permanentTake unrecoverable
  assert_field "$refusal_rec" permanentNewGeneration ok
  assert_field "$refusal_rec" closedSticky true
  assert_field "$refusal_rec" attemptRecoverable true
  assert_field "$refusal_rec" takeEmptyClass wouldBlock
  assert_field "$refusal_rec" takeClosedClass closed
  printf 'll4|role=model-behavior|case=refusal-sticky|closedOffer=closed|closedTake=closed|closedRetryOffer=closed|closedRetryTake=closed|sameGeneration=true|newGenerationOffer=ok|invalidOffer=invalid|correctedOffer=ok|pressureOffer=backpressure|attemptFailureOffer=attemptFailed|permanentOffer=unrecoverable|permanentNewGeneration=ok|done=1\n'

  assert_field "$trusted_base_rec" assumptions 12
  assert_field "$trusted_base_rec" obligations 8
  assert_field "$trusted_base_rec" platform 5
  assert_field "$trusted_base_rec" implementation 4
  assert_field "$trusted_base_rec" optional 3
  assert_field "$trusted_base_rec" specAssumptions '[5, 5, 4, 3, 3, 5, 4, 2]'
  assert_field "$trusted_base_rec" specEvents '[5, 4, 5, 4, 5, 4, 6, 4]'
  assert_field "$trusted_base_rec" specLayers '[nativeCore, nativeCore, nativeCore, nativeCore, leanWrapper, nativeCore, backendAdapter, leanModel]'
  assert_field "$trusted_base_rec" sharedCriterion true
  assert_field "$trusted_base_rec" criterionValid true
  assert_field "$trusted_base_rec" nonEmpty true
  assert_field "$trusted_base_rec" undischarged true
  assert_field "$trusted_base_rec" progressInSafety 0
  printf 'll4|role=model-behavior|case=trusted-base|assumptions=12|obligations=8|platform=5|implementation=4|optional=3|sharedCriterion=true|criterionValid=true|nonEmpty=true|undischarged=true|progressInSafety=0|done=1\n'

  # Axiom audit over every required theorem/witness, including the private helper
  # theorems under their environment-resolved internal names.
  local theorem printed_name axioms_file bad_file audit_rc killed=0
  local -a audited_names=()
  local model_ns="LeanInCore.Model.RuntimeContract"
  local proof_ns="LeanInCoreProofs.Model.SyncCoreConcrete"
  local core_prefix="_private.LeanInCore.Model.RuntimeContract.0.LeanInCore.Model.RuntimeContract."
  local proof_prefix="_private.LeanInCoreProofs.Model.SyncCoreConcrete.0.LeanInCoreProofs.Model.SyncCoreConcrete."
  local candidate_name matched
  for theorem in "${theorems[@]}"; do
    matched=""
    for candidate_name in "$model_ns.$theorem" "$proof_ns.$theorem"; do
      if grep -Fq -- "'$candidate_name'" "$work/checker.log"; then
        [ -z "$matched" ] || setup_error "axiom audit record matches multiple namespaces for $theorem"
        matched="$candidate_name"
      fi
    done
    [ -n "$matched" ] ||
      setup_error "axiom audit record absent or malformed for $theorem" "$(tail -n 20 "$work/checker.log")"
    audited_names+=("$matched")
  done
  for theorem in "${private_theorems[@]}"; do
    matched=""
    for candidate_name in "${core_prefix}${theorem}" "${proof_prefix}${theorem}"; do
      if grep -Fq -- "'$candidate_name'" "$work/checker.log"; then
        [ -z "$matched" ] || setup_error "axiom audit record matches multiple namespaces for private $theorem"
        matched="$candidate_name"
      fi
    done
    [ -n "$matched" ] ||
      setup_error "axiom audit record absent or malformed for private $theorem" "$(tail -n 20 "$work/checker.log")"
    audited_names+=("$matched")
  done
  for printed_name in "${audited_names[@]}"; do
    axioms_file="$work/ax-$printed_name"
    bad_file="$work/bad-$printed_name"
    audit_rc=0
    audit_record "$work/checker.log" "$printed_name" "$axioms_file" || audit_rc=$?
    if [ "$audit_rc" -eq 2 ]; then
      setup_error "axiom audit record absent or malformed for $printed_name" "$(tail -n 20 "$work/checker.log")"
    fi
    if ! audit_allowed "$axioms_file" "$bad_file"; then
      assertion_failed "theorem $printed_name depends on non-built-in axiom(s)" "$(cat "$bad_file")"
    fi
    grep -Fq -- 'sorryAx' "$axioms_file" && assertion_failed "theorem $printed_name depends on sorryAx"
  done
  printf 'll4|role=axiom-audit|theorems=%s|allowed=propext,Classical.choice,Quot.sound|sorryAx=absent|done=1\n' "${#audited_names[@]}"

  # Negative control: a custom axiom is detected and rejected by the same auditor.
  cat >"$work/custom-axiom.lean" <<'LEAN'
axiom customBadAxiom : False
theorem customAxiomTheorem : False := customBadAxiom
#print axioms customAxiomTheorem
LEAN
  local ctl_rc=0
  timeout "$watchdog" lake env lean "$work/custom-axiom.lean" >"$work/custom-axiom.log" 2>&1
  ctl_rc=$?
  [ "$ctl_rc" -eq 124 ] && setup_error "custom-axiom control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "custom-axiom control did not compile" "$(tail -n 20 "$work/custom-axiom.log")"
  audit_rc=0
  audit_record "$work/custom-axiom.log" "customAxiomTheorem" "$work/custom-axiom.ax" || audit_rc=$?
  [ "$audit_rc" -eq 0 ] || setup_error "custom-axiom control produced no parseable axiom record"
  if audit_allowed "$work/custom-axiom.ax" "$work/custom-axiom.bad"; then
    setup_error "the axiom auditor accepted the synthetic customBadAxiom control"
  fi
  printf 'll4|role=detector-control|case=custom-axiom|rejected=1|axiom=%s|done=1\n' "$(head -n 1 "$work/custom-axiom.bad")"

  # Negative control: a synthetic sorry is detected by the same auditor.
  cat >"$work/sorry-axiom.lean" <<'LEAN'
theorem syntheticSorryTheorem : True := by sorry
#print axioms syntheticSorryTheorem
LEAN
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/sorry-axiom.lean" >"$work/sorry-axiom.log" 2>&1
  ctl_rc=$?
  [ "$ctl_rc" -eq 124 ] && setup_error "sorry-axiom control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "sorry-axiom control did not compile" "$(tail -n 20 "$work/sorry-axiom.log")"
  audit_rc=0
  audit_record "$work/sorry-axiom.log" "syntheticSorryTheorem" "$work/sorry-axiom.ax" || audit_rc=$?
  [ "$audit_rc" -eq 0 ] || setup_error "sorry-axiom control produced no parseable axiom record"
  if audit_allowed "$work/sorry-axiom.ax" "$work/sorry-axiom.bad"; then
    setup_error "the axiom auditor accepted the synthetic sorryAx control"
  fi
  grep -Fq -- 'sorryAx' "$work/sorry-axiom.ax" ||
    setup_error "sorry-axiom control did not report sorryAx" "$(cat "$work/sorry-axiom.ax")"
  printf 'll4|role=detector-control|case=sorry-axiom|rejected=1|axiom=sorryAx|done=1\n'

  # Control: a nonexistent theorem-name probe must fail compilation.
  cat >"$work/missing-probe.lean" <<'LEAN'
import LeanInCore.Model.RuntimeContract
#check LeanInCore.Model.RuntimeContract.noSuchTheoremForLL4
LEAN
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/missing-probe.lean" >"$work/missing-probe.log" 2>&1
  ctl_rc=$?
  [ "$ctl_rc" -eq 124 ] && setup_error "nonexistent-theorem probe exceeded its watchdog"
  [ "$ctl_rc" -ne 0 ] ||
    setup_error "nonexistent-theorem probe compiled; the declaration-existence detector is ineffective"
  printf 'll4|role=detector-control|case=nonexistent-theorem|rejected=1|exit=%s|done=1\n' "$ctl_rc"
  printf 'll4|role=axiom-audit-control|case=known-good|theorem=destroy_idempotent|accepted=1|done=1\n'
  printf 'lower-layer-contract: LL4 assertions hold\n'
}

# =====================================================================================================
# LL5 — assumption/obligation register completeness and non-goals
# =====================================================================================================

extract_inductive_ctors() {
  # extract_inductive_ctors <model> <inductive-name> <out>
  local model="$1" name="$2" out="$3"
  awk -v n="$name" '
    $0 == "inductive " n " where" { captured = 1; next }
    captured && /^deriving/ { exit }
    captured && /^  \| [A-Za-z0-9_]+$/ {
      line = $0
      sub(/^  \| /, "", line)
      print line
    }
  ' "$model" >"$out"
}

extract_register_list() {
  # extract_register_list <model> <def-name> <out>
  local model="$1" name="$2" out="$3"
  awk -v n="$name" '
    index($0, "def " n " :") == 1 { captured = 1; next }
    captured && /^theorem / { exit }
    captured { print }
  ' "$model" | grep -oE '\.[A-Za-z][A-Za-z0-9_]*' | sed 's/^\.//' >"$out" || true
}

sorted_set_of_file() {
  local file="$1"
  sort "$file" | paste -sd, -
}

expected_set() {
  printf '%s\n' "$@" | sort | paste -sd, -
}

check_ll5() {
  # check_ll5 <contract> <model> <workdir> <log> — 0 all relations hold, 1 relation failed.
  local contract="$1" model="$2" work="$3" log="$4"
  mkdir -p "$work" || return 2
  : >"$log"
  local failed=0

  local sec9_heading="## 9. Trusted-base assumptions and refinement obligations"
  local sec10_heading="## 10. Non-goals and boundary"
  if ! section_body "$contract" "$sec9_heading" "$work/sec9"; then
    printf 'contract §9 is absent\n' >>"$log"
    return 1
  fi
  if ! section_body "$contract" "$sec10_heading" "$work/sec10"; then
    printf 'contract §10 is absent\n' >>"$log"
    return 1
  fi

  local -a assumptions=(
    c11AtomicOrdering c11AtomicLifetime leanRuntimeAbi leanRuntimeGc compilerFfiLayout
    markMtPublicationDuty externalClassRegistrationDuty finalizerResidualDuty
    atomicReclamationDuty pthreadBackend eventLoopTransportProfile progressFairnessPremise
  )
  local -a obligations=(
    objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary
    callbackBoundary ioCapabilitySeam leanPolicyBoundary
  )

  # Contract §9 table rows bind the 12 assumption ids with their classes; the numbered list binds
  # the 8 obligations.
  grep -E '^\| `[A-Za-z0-9_]+` \| `[A-Za-z0-9_]+` \|' "$work/sec9" \
    | sed -E 's/^\| `([^`]+)` \| `([^`]+)` \|.*/\1=\2/' >"$work/contract-assumption-rows" || true
  local row_count unique_rows
  row_count="$(wc -l <"$work/contract-assumption-rows" | tr -d ' ')"
  [ "$row_count" -eq "${#assumptions[@]}" ] || {
    printf '§9 assumption table row count=%s expected %s\n' "$row_count" "${#assumptions[@]}" >>"$log"
    failed=1
  }
  sort "$work/contract-assumption-rows" >"$work/contract-assumption-map"
  unique_rows="$(uniq "$work/contract-assumption-map" | wc -l | tr -d ' ')"
  [ "$unique_rows" -eq "$row_count" ] || {
    printf '§9 assumption table has duplicate id/class rows\n' >>"$log"
    failed=1
  }
  sed -E 's/^([^=]+)=.*/\1/' "$work/contract-assumption-map" >"$work/contract-assumptions"
  grep -E '^[0-9]+\. `[A-Za-z0-9_]+`' "$work/sec9" | sed -E 's/^[0-9]+\. `([^`]+)`.*/\1/' >"$work/contract-obligations" || true
  local got_assumptions got_obligations want_assumptions want_obligations
  got_assumptions="$(sorted_set_of_file "$work/contract-assumptions")"
  got_obligations="$(sorted_set_of_file "$work/contract-obligations")"
  want_assumptions="$(expected_set "${assumptions[@]}")"
  want_obligations="$(expected_set "${obligations[@]}")"
  [ "$got_assumptions" = "$want_assumptions" ] || {
    printf '§9 assumption rows [%s], expected [%s]\n' "$got_assumptions" "$want_assumptions" >>"$log"
    failed=1
  }
  [ "$got_obligations" = "$want_obligations" ] || {
    printf '§9 obligation list [%s], expected [%s]\n' "$got_obligations" "$want_obligations" >>"$log"
    failed=1
  }

  # Lean constructors and register lists bind the same ids item-for-item.
  extract_inductive_ctors "$model" AssumptionId "$work/model-assumption-ctors"
  extract_register_list "$model" assumptionRegister "$work/model-assumption-register"
  extract_inductive_ctors "$model" ObligationId "$work/model-obligation-ctors"
  extract_register_list "$model" obligationRegister "$work/model-obligation-register"
  extract_inductive_ctors "$model" AssumptionClass "$work/model-assumption-class-ctors"
  local want_classes got_classes
  want_classes="$(expected_set platformGuarantee implementationDuty optionalAdapter)"
  got_classes="$(sorted_set_of_file "$work/model-assumption-class-ctors")"
  [ "$got_classes" = "$want_classes" ] || {
    printf 'model AssumptionClass constructors [%s], expected [%s]\n' "$got_classes" "$want_classes" >>"$log"
    failed=1
  }
  local check_pair name got want
  for check_pair in \
    "assumption-ctors:$work/model-assumption-ctors:$want_assumptions" \
    "assumption-register:$work/model-assumption-register:$want_assumptions" \
    "obligation-ctors:$work/model-obligation-ctors:$want_obligations" \
    "obligation-register:$work/model-obligation-register:$want_obligations"; do
    name="${check_pair%%:*}"
    local rest="${check_pair#*:}"
    got="$(sorted_set_of_file "${rest%%:*}")"
    want="${rest#*:}"
    [ "$got" = "$want" ] || {
      printf 'model %s [%s], expected [%s]\n' "$name" "$got" "$want" >>"$log"
      failed=1
    }
  done

  # Assumption class split 5/4/3 binds the contract §9 rows/classes to the model's
  # AssumptionClass constructors and `assumptionClass` mapping.
  awk '
    /def assumptionClass : AssumptionId → AssumptionClass/ { captured = 1; next }
    captured && /^$/ { exit }
    captured && /^  \| \./ {
      line = $0
      sub(/^  \| \./, "", line)
      sub(/ => \./, "=", line)
      sub(/[[:space:]]+$/, "", line)
      print line
    }
  ' "$model" | sort >"$work/model-assumption-class-map"
  if ! cmp -s "$work/contract-assumption-map" "$work/model-assumption-class-map"; then
    printf '§9 assumption row classes differ from model assumptionClass mapping\n' >>"$log"
    failed=1
  fi
  local contract_platform contract_implementation contract_optional
  local model_platform model_implementation model_optional
  contract_platform="$(grep -c '=platformGuarantee$' "$work/contract-assumption-map" || true)"
  contract_implementation="$(grep -c '=implementationDuty$' "$work/contract-assumption-map" || true)"
  contract_optional="$(grep -c '=optionalAdapter$' "$work/contract-assumption-map" || true)"
  model_platform="$(grep -c '=platformGuarantee$' "$work/model-assumption-class-map" || true)"
  model_implementation="$(grep -c '=implementationDuty$' "$work/model-assumption-class-map" || true)"
  model_optional="$(grep -c '=optionalAdapter$' "$work/model-assumption-class-map" || true)"
  if [ "$contract_platform" -ne 5 ] || [ "$contract_implementation" -ne 4 ] || [ "$contract_optional" -ne 3 ]; then
    printf '§9 class split contract=%s/%s/%s expected 5/4/3\n' "$contract_platform" "$contract_implementation" "$contract_optional" >>"$log"
    failed=1
  fi
  if [ "$model_platform" -ne 5 ] || [ "$model_implementation" -ne 4 ] || [ "$model_optional" -ne 3 ]; then
    printf 'model class split=%s/%s/%s expected 5/4/3\n' "$model_platform" "$model_implementation" "$model_optional" >>"$log"
    failed=1
  fi
  [ "$(grep -c '^' "$work/model-assumption-class-map" || true)" -eq "${#assumptions[@]}" ] || {
    printf 'model assumptionClass mapping has wrong entry count\n' >>"$log"
    failed=1
  }

  # Register theorem declarations, class split, sizes, obligation specifications and undischarged facts.
  local lit
  for lit in \
    "theorem assumptionRegister_nodup" \
    "theorem assumptionRegister_complete" \
    "theorem assumptionClass_counts" \
    "theorem obligationRegister_nodup" \
    "theorem obligationRegister_complete" \
    "theorem no_obligation_discharged" \
    "theorem register_sizes" \
    "assumptionRegister.length = 12" \
    "obligationRegister.length = 8" \
    "inductive AssumptionClass where" \
    "def assumptionClass : AssumptionId → AssumptionClass" \
    ".platformGuarantee)).length = 5" \
    ".implementationDuty)).length = 4" \
    ".optionalAdapter)).length = 3" \
    "structure ObligationSpec where" \
    "def obligationSpec (o : ObligationId) : ObligationSpec" \
    "observableEvents : List ObservableEvent" \
    "responsibleLayer : ResponsibleLayer" \
    "criterion : TraceRefinementCriterion" \
    "structure TraceRefinementCriterion where" \
    "theorem obligationSpecs_complete" \
    "theorem obligationSpecs_nonempty" \
    "theorem obligationSpecs_share_criterion" \
    "theorem traceRefinementCriterion_holds" \
    "theorem badTraceRefinementCriterion_rejected"; do
    if ! grep -Fq -- "$lit" "$model"; then
      printf 'model missing register theorem/size literal: %s\n' "$lit" >>"$log"
      failed=1
    fi
  done
  if ! grep -Eq 'def obligationDischarged.*:= fun _ => false' "$model"; then
    printf 'model obligationDischarged does not return false\n' >>"$log"
    failed=1
  fi
  if ! grep -Fq -- 'obligationDischarged o = false' "$model"; then
    printf 'model no_obligation_discharged does not state obligationDischarged o = false\n' >>"$log"
    failed=1
  fi

  # Contract §9 undischarged wording, classes, specifications and non-claims; model docstring non-claims.
  check_fixed_terms "$work/sec9" "$log" \
    "not discharged" "obligationDischarged" "false" "remain open" \
    "No weak-memory proof" "refinement proof" \
    "AssumptionClass" "assumptionClass" "assumptionClass_counts" "12 entries" \
    "5 platform guarantees" "4 implementation duties" "3 optional adapter choices" \
    "platformGuarantee" "implementationDuty" "optionalAdapter" \
    "ObligationSpec" "obligationSpec" "ObservableEvent" "ResponsibleLayer" \
    "TraceRefinementCriterion" "traceRefinementCriterion" "internal stuttering" \
    "real-time order for nonoverlapping concrete calls" "intermediate ownership" \
    "obligationSpecs_complete" "obligationSpecs_nonempty" "obligationSpecs_share_criterion" \
    "traceRefinementCriterion_holds" "badTraceRefinementCriterion_rejected" \
    "compilerFfiLayout" "eventLoopTransportProfile" "progressFairnessPremise" \
    "Missing dependency recorded explicitly" "liveness claims only" "never a safety" \
    "assumptionPremises" "A1–A7" "transparent status marker" "enumeration-only" \
    "not semantic evidence" \
    "#125" "#188" "#214" "#215" "#216" "#241" "issue #241" \
    "per-recipient FIFO head" "refused sends" "completion authority" \
    "TransferBackedAt" "TransferConsumptionUnique" "cutoff only on successful close" \
    "freeAllowed" "actorMatches" "sorted event-time prefixes" "state-justified refusal" \
    "non-cancellable" "ReadHistoryAccepted" "H9b" "DomainReplay" \
    "interchangeable-reference backing" "object-lifetime join" "teardown replay" \
    "TeardownQuiescent" "ComposedStep.teardownFinish" "specific backing-credit identity" \
    "storage-generation binding" "history_close_requires_closed_result" \
    "history_take_requires_fifo_head" "noticeEntriesDisposed" "cancelRetireEntry" \
    "takeFreshPayload" "RefusalTarget" "RefusalCauseValid" "ChildFreshOrReserved" \
    "timer duration in the due equation" "reachable success" \
    "authoritative handle/token arguments" "one ordered replay" "cancel-win" "completion-win" \
    "prefix projection" "storage permutation" "all eight obligations remain undischarged" \
    "native refinement" "Lean/native ABI mapping" "compiler/FFI correspondence" \
    "linearizability proof" "progress/fairness bound" \
    "../interface.md" "../primitive-theory.md" "../proof-strategy.md" "../decisions.md" || failed=1
  check_fixed_terms "$work/sec9" "$log" \
    "immediate-release profile" "noOutstandingRequestCredit" "completeReadCredit" \
    "history_credited_settlement_has_release" \
    "history_transfer_free_completion_no_outstanding_credit" \
    "historyMissingReadRelease" "history_missing_read_release_rejected" \
    "historyCreditedCompleteCall" "history_credited_complete_call_rejected" \
    "canonicalAbstractEvents" "sortEvents" "(time, rank, callId)" "HistoryOrderedPrefixes" \
    "history_tie_reversed_call_id_rejected" "history_tie_legal_accepted" \
    "ConcreteCall.visibilityTime" "concreteCallTimingOK" "concretePendingRecordOK" \
    "history_commit_before_invocation_rejected" \
    "history_commit_after_return_rejected" \
    "history_early_commit_late_return_accepted" \
    "history_early_commit_pending_prefix_accepted" \
    "history_pending_uncommitted_close_rejected" \
    "history_pending_uncommitted_submit_rejected" "s.queueOf rcv = []" \
    "history_refused_take_behind_head_rejected" "listenerBind_agrees" \
    "claimed and reserved child IDs" "capability_bind_admitted_excludes_claimed" \
    "capability_claimed_child_bind_mutant_rejected" \
    "capability_child_claim_bind_controls" \
    "no direct reservation disposal or abandonment transition" \
    "readCallCreditOK" "read_pending_submit_invocation_accepted" \
    "read_pending_submit_no_authority" "raw external terminal mandatory" \
    "read_call_only_terminal_rejected" "read_substituted_credit_id_rejected" \
    "creditBindingInvariant" "history_credit_binding_invariant" \
    "history_completion_fixture_prefix_states" \
    "history_accepted_transfer_folds_match_replay" "SharedObservation" \
    "SharedIdentityMatches" "DomainIdentity" \
    "implementation_refines_applicable_domains" "issue #253" "#253" || failed=1
  check_fixed_terms "$model" "$log" \
    "a proof of the existing C implementation" \
    "not a refinement claim" \
    "not a weak-memory proof" \
    "all marked undischarged" \
    "5 platform guarantees" "4 implementation duties" "3 optional adapter choices" \
    "specification records" "trace-refinement criterion" || failed=1

  # §10 non-goals and boundaries.
  check_fixed_terms "$work/sec10" "$log" \
    "No Sealean/zigolean implementation" \
    "No scheduler or cancellation policy moved out of Lean" \
    "scheduler policy" "cancellation claims" "typed outcomes" "route selection" "lifecycle" \
    "No libuv replacement and no libuv types in the backend seam" \
    "Libuv is one adapter" \
    "epoll/io_uring/kqueue" \
    "No runtime implementation edits" \
    "No new Lean axioms" "propext" "Classical.choice" "Quot.sound" \
    "sorry" "@[extern]" "FFI/IO" \
    "No obligation discharge or semantic evidence from enumeration" \
    "no_obligation_discharged" "never safety" \
    "No public API route" "README/CLI help" "performance claim" \
    "Explicit residuals after issue #241" \
    "Specific backing-credit identity and storage-generation binding" \
    "interchangeable-reference backed with object-lifetime join" \
    "remains non-cancellable" "ReadHistoryAccepted" "one-request cancellable-read profile" \
    "H9b full ordered" "DomainReplay" "ordered call/completion replay" \
    "shared waiter generations" "notice IDs" \
    "H9a projection strengthening is not full ordered domain replay" \
    "linearizability" "progress/fairness bound" "native refinement" \
    "Lean/native ABI mapping" "compiler/FFI correspondence" "weak-memory proof" \
    "all eight obligations remain undischarged" "issue #241" || failed=1
  check_fixed_terms "$work/sec10" "$log" \
    "Explicit profile restrictions after issue #253" \
    "noOutstandingRequestCredit" "completeReadCredit" \
    "history_credited_settlement_has_release" \
    "every credited settlement has a release" "(time, rank, callId)" \
    "canonicalAbstractEvents" "HistoryOrderedPrefixes" "concreteCallTimingOK" \
    "invokedAt ≤ commit ≤ returnedAt" "concretePendingRecordOK" \
    "history_refused_take_behind_head_rejected" "listenerBind_agrees" \
    "claimed and reserved child IDs" "no reservation abandonment transition" \
    "readCallCreditOK" "raw external terminal mandatory" \
    "read_call_only_terminal_rejected" "read_substituted_credit_id_rejected" \
    "SharedObservation" "SharedIdentityMatches" \
    "implementation_refines_applicable_domains" "issue #253" "#253" || failed=1
  check_fixed_terms "$work/sec9" "$log" \
    "commonRequiresRead" "commonRequiresChannel" "ReadCommonAgreement" \
    "ChannelTracePrefix" "ChannelObservationAccepted" "ChannelCommonAgreement" \
    "ChannelSliceAccepted" "SharedDomainsAgree" "required read/channel views" \
    "metadata-summary" "event agreement" "ongoing non-closed" \
    "closed-but-not-drained" "no-take closing-drain" \
    "credited visible submits" "two-sided total read coverage" \
    "channelCut" "channelCutBoundaryOK" "recorded visibility-time cut" \
    "visible through that recorded cut" "visible-through initial segment" \
    "no call straddles the cut" "buffered payload and pending credit" \
    "exact ordered occurrence sequence" "settled twin" \
    "completion settlement identity" "distinct read and channel witnesses" \
    "pure reachability" "non-closed guard" \
    "historyEarlyCommitPendingPrefix" \
    "withholds the submit return at 5 while retaining a later take" \
    "literal time cut before return 5 also omits that later take" \
    "issue #258" "#258" "issue #260" "#260" || failed=1
  check_fixed_terms "$work/sec10" "$log" \
    "TransferConsumptionUnique" "concreteConsumptionUnique" \
    "concreteCommittedPayloads" "historyRepeatedPayloadAfterDrain" \
    "history_repeated_payload_after_drain_rejected" \
    "historyFreshPayloadAfterDrain" "history_fresh_payload_after_drain_accepted" \
    "history_accepted_payload_occurrence_unique" \
    "same-object reuse remains possible through a fresh occurrence" \
    "ConcreteCall.keyAuthority" "concreteSettlementAuthorityOK" \
    "foldKeyActions" "concreteKeyEntriesForPrefix" "historyStep_key_fold" \
    "historyCompletionStep_key_fold" "abstractReplay_key_projection" \
    "history_settlement_call_no_commit_rejected" \
    "history_settlement_event_no_commit_rejected" \
    "history_settlement_paired_no_commit_rejected" \
    "historySettlementCallEarlyCommit" \
    "history_settlement_call_early_commit_accepted" \
    "event/paired counterparts" \
    "history_tied_reversed_settlement_rejected" \
    "history_tied_legal_settlement_accepted" \
    "SharedDomainsAgree" "commonRequiresRead" "commonRequiresChannel" \
    "ReadCommonAgreement" "ChannelObservationAccepted" \
    "ChannelCommonAgreement" "ChannelTracePrefix" "ChannelSliceAccepted" \
    "ongoing non-closed" "closed/drained terminal traces" \
    "metadata summary" "metadata-summary" "event agreement" \
    "read_joined_cut_1" "read_joined_cut_2" "read_joined_cut_8" \
    "read_joined_cut_9" "release 9" "logical read terminal at 8" \
    "storage debt until release 9" "cut agreement at 1, 2, 8 and 9" \
    "sharedReadJoinedGood" "readJoinedImpl" "read_joined_impl_refines" \
    "sharedChannelJoinedGood" "channelJoinedImpl" "channel_joined_impl_refines" \
    "sharedChannelJoinedOpenGood" "channelJoinedOpenImpl" \
    "channel_joined_open_impl_refines" "read_joined_missing_read_not_refines" \
    "channel_joined_missing_channel_not_refines" \
    "read_joined_early_completion_not_refines" \
    "read_joined_owner_renamed_not_refines" \
    "read_joined_credit_renamed_not_refines" "shared_splice_bad_not_refines" \
    "channel_joined_wrong_credit_not_refines" \
    "channel_joined_consumer_substituted_not_refines" \
    "channel_joined_generation_substituted_not_refines" \
    "storage permutation" "globally consistent renaming" \
    "read_joined_permuted_impl_refines" "read_renamed_impl_refines" \
    "implementation_relation_falsifiable" "four conjuncts" \
    "distinct read and channel witnesses" "failed singleton for every" \
    "sharedSpliceBad" "historyWrongRecipient" \
    "credited visible submits" "two-sided total read coverage" \
    "channelCut" "channelCutBoundaryOK" "visible through the recorded cut" \
    "visible-through initial segment" "no call straddles the cut" \
    "buffered payload and pending credit" "exact ordered occurrence sequence" \
    "settled twin" "completion settlement identity" "pure reachability" \
    "non-closed guard" "mismatched completion-event call ID" "reversed tie" \
    "channelSliceCrossKindReorderedSettledOps" \
    "channel_cross_kind_reordered_settled_core_false" \
    "channel_cross_kind_reordered_settled_not_refines" \
    "channelPreSendCommonHistory" "channel_pre_send_empty_cut_zero_accepted" \
    "read_common_coverage_exact_once" "CompletionSettlementKey" \
    "common_completion_paired_one_settlement" \
    "read_joined_uncredited_call_agreement_false" \
    "historyEarlyCommitPendingPrefix" \
    "withholds the submit return at 5 while retaining a later take" \
    "literal time cut before return 5 also omits that later take" \
    "issue #258" "#258" "issue #260" "#260" || failed=1
  return "$failed"
}

run_ll5() {
  require_file "$contract_rel" "$contract_rel"
  require_file "$model_rel" "$model_rel"
  local work="$tmp/ll5"
  mkdir -p "$work" || setup_error "cannot create LL5 scratch directory"
  local log="$work/real.log"
  if ! check_ll5 "$contract_rel" "$model_rel" "$work/real" "$log"; then
    assertion_failed "assumption/obligation register or non-goal relations failed" "$(cat "$log")"
  fi
  printf 'll5|role=positive-control|contract=%s|model=%s|assumptions=12|obligations=8|platform=5|implementation=4|optional=3|obligationSpecs=8|done=1\n' "$contract_rel" "$model_rel"

  # Negative control: remove one assumption row from a temporary copy.
  grep -v -F -- '| `markMtPublicationDuty` |' "$contract_rel" >"$work/neg-assume.md" ||
    setup_error "LL5 removed-row control copy failed"
  if [ "$(count_fixed "$contract_rel" '| `markMtPublicationDuty` |')" -eq "$(count_fixed "$work/neg-assume.md" '| `markMtPublicationDuty` |')" ]; then
    setup_error "LL5 removed-row control did not remove the assumption row"
  fi
  : >"$work/neg-assume.log"
  if check_ll5 "$work/neg-assume.md" "$model_rel" "$work/neg-assume" "$work/neg-assume.log"; then
    setup_error "LL5 removed-assumption-row control was not rejected"
  fi
  printf 'll5|role=detector-control|case=removed-assumption-row|rejected=1|done=1\n'

  # Negative control: a contract row class that disagrees with the model class split is rejected.
  if ! perl -0777 -pe 's/\| `c11AtomicOrdering` \| `platformGuarantee` \|/| `c11AtomicOrdering` | `optionalAdapter` |/' "$contract_rel" >"$work/neg-class.md"; then
    setup_error "LL5 class-mismatch control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-class.md"; then
    setup_error "LL5 class-mismatch control did not change the row class"
  fi
  : >"$work/neg-class.log"
  if check_ll5 "$work/neg-class.md" "$model_rel" "$work/neg-class" "$work/neg-class.log"; then
    setup_error "LL5 class-mismatch control was not rejected"
  fi
  printf 'll5|role=detector-control|case=class-split-mismatch|rejected=1|done=1\n'

  # Negative control: a model assumptionClass mapping that disagrees with the contract is rejected.
  sed 's/| \.c11AtomicOrdering => \.platformGuarantee/| .c11AtomicOrdering => .optionalAdapter/' "$model_rel" >"$work/neg-model-class.lean" ||
    setup_error "LL5 model-class control copy failed"
  if cmp -s "$model_rel" "$work/neg-model-class.lean"; then
    setup_error "LL5 model-class control did not change assumptionClass"
  fi
  : >"$work/neg-model-class.log"
  if check_ll5 "$contract_rel" "$work/neg-model-class.lean" "$work/neg-model-class" "$work/neg-model-class.log"; then
    setup_error "LL5 model-class control was not rejected"
  fi
  printf 'll5|role=detector-control|case=model-class-mismatch|rejected=1|done=1\n'

  # Negative control: mark obligations discharged in a temporary model copy.
  sed 's/fun _ => false/fun _ => true/g' "$model_rel" >"$work/neg-discharged.lean" ||
    setup_error "LL5 discharged-marker control copy failed"
  if cmp -s "$model_rel" "$work/neg-discharged.lean"; then
    setup_error "LL5 discharged-marker control did not change obligationDischarged"
  fi
  : >"$work/neg-discharged.log"
  if check_ll5 "$contract_rel" "$work/neg-discharged.lean" "$work/neg-discharged" "$work/neg-discharged.log"; then
    setup_error "LL5 discharged-marker control was not rejected"
  fi
  printf 'll5|role=detector-control|case=discharged-marker|rejected=1|done=1\n'

  # Negative control: removing the new issue #241 residual term from §10 is rejected.
  if ! perl -0777 -pe 's/\Qinterchangeable-reference backed\E/backing_term_removed/g' "$contract_rel" >"$work/neg-residual.md"; then
    setup_error "LL5 residual-term control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-residual.md"; then
    setup_error "LL5 residual-term control did not change the contract"
  fi
  : >"$work/neg-residual.log"
  if check_ll5 "$work/neg-residual.md" "$model_rel" "$work/neg-residual" "$work/neg-residual.log"; then
    setup_error "LL5 residual-term control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-residual-term|rejected=1|done=1\n'

  # Negative control: removing the issue #241 reference from the contract is rejected.
  if ! perl -0777 -pe 's/\Q#241\E/#240/g' "$contract_rel" >"$work/neg-issue241.md"; then
    setup_error "LL5 issue-241 control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-issue241.md"; then
    setup_error "LL5 issue-241 control did not change the contract"
  fi
  : >"$work/neg-issue241.log"
  if check_ll5 "$work/neg-issue241.md" "$model_rel" "$work/neg-issue241" "$work/neg-issue241.log"; then
    setup_error "LL5 issue-241 control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-241|rejected=1|done=1\n'

  # Negative control: removing the issue #253 profile-restriction term from §10 is rejected.
  if ! perl -0777 -pe 's/\QExplicit profile restrictions after issue #253\E/profile restrictions removed/g' "$contract_rel" >"$work/neg-253-profile.md"; then
    setup_error "LL5 issue-253 profile-control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-253-profile.md"; then
    setup_error "LL5 issue-253 profile control did not change the contract"
  fi
  : >"$work/neg-253-profile.log"
  if check_ll5 "$work/neg-253-profile.md" "$model_rel" "$work/neg-253-profile" "$work/neg-253-profile.log"; then
    setup_error "LL5 issue-253 profile-term control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-253-profile-term|rejected=1|done=1\n'

  # Negative control: removing the issue #253 reference from the contract is rejected.
  if ! perl -0777 -pe 's/\Q#253\E/#252/g' "$contract_rel" >"$work/neg-issue253.md"; then
    setup_error "LL5 issue-253 control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-issue253.md"; then
    setup_error "LL5 issue-253 control did not change the contract"
  fi
  : >"$work/neg-issue253.log"
  if check_ll5 "$work/neg-issue253.md" "$model_rel" "$work/neg-issue253" "$work/neg-issue253.log"; then
    setup_error "LL5 issue-253 control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-253|rejected=1|done=1\n'

  # Negative control: removing an issue #258 §10 payload term is rejected.
  if ! perl -0777 -pe 's/\QhistoryRepeatedPayloadAfterDrain\E/PayloadRepeatRemoved/g' "$contract_rel" >"$work/neg-258-payload.md"; then
    setup_error "LL5 issue-258 payload-control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-258-payload.md"; then
    setup_error "LL5 issue-258 payload control did not change the contract"
  fi
  : >"$work/neg-258-payload.log"
  if check_ll5 "$work/neg-258-payload.md" "$model_rel" "$work/neg-258-payload" "$work/neg-258-payload.log"; then
    setup_error "LL5 issue-258 payload-term control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-258-payload-term|rejected=1|done=1\n'

  # Negative control: removing an issue #258 §9 agreement term is rejected.
  if ! perl -0777 -pe 's/\QReadCommonAgreement\E/ReadAgreementRemoved/g' "$contract_rel" >"$work/neg-258-agreement.md"; then
    setup_error "LL5 issue-258 agreement-control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-258-agreement.md"; then
    setup_error "LL5 issue-258 agreement control did not change the contract"
  fi
  : >"$work/neg-258-agreement.log"
  if check_ll5 "$work/neg-258-agreement.md" "$model_rel" "$work/neg-258-agreement" "$work/neg-258-agreement.log"; then
    setup_error "LL5 issue-258 agreement-term control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-258-agreement-term|rejected=1|done=1\n'

  # Negative control: removing the issue #258 reference from the contract is rejected.
  if ! perl -0777 -pe 's/\Q#258\E/#257/g' "$contract_rel" >"$work/neg-issue258.md"; then
    setup_error "LL5 issue-258 control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-issue258.md"; then
    setup_error "LL5 issue-258 control did not change the contract"
  fi
  : >"$work/neg-issue258.log"
  if check_ll5 "$work/neg-issue258.md" "$model_rel" "$work/neg-issue258" "$work/neg-issue258.log"; then
    setup_error "LL5 issue-258 control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-258|rejected=1|done=1\n'

  # Negative control: removing the issue #260 channel-cut term is rejected.
  if ! perl -0777 -pe 's/\QchannelCut\E/channelCutRemoved/g' "$contract_rel" >"$work/neg-260-channelcut.md"; then
    setup_error "LL5 issue-260 channel-cut control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-260-channelcut.md"; then
    setup_error "LL5 issue-260 channel-cut control did not change the contract"
  fi
  : >"$work/neg-260-channelcut.log"
  if check_ll5 "$work/neg-260-channelcut.md" "$model_rel" "$work/neg-260-channelcut" "$work/neg-260-channelcut.log"; then
    setup_error "LL5 issue-260 channel-cut control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-260-channel-cut|rejected=1|done=1\n'

  # Negative control: removing the issue #260 credited-visible-submit term is rejected.
  if ! perl -0777 -pe 's/credited\s+visible\s+submits/credited_visible_submits_removed/g' "$contract_rel" >"$work/neg-260-credited.md"; then
    setup_error "LL5 issue-260 credited-visible-submit control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-260-credited.md"; then
    setup_error "LL5 issue-260 credited-visible-submit control did not change the contract"
  fi
  : >"$work/neg-260-credited.log"
  if check_ll5 "$work/neg-260-credited.md" "$model_rel" "$work/neg-260-credited" "$work/neg-260-credited.log"; then
    setup_error "LL5 issue-260 credited-visible-submit control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-260-credited-visible-submits|rejected=1|done=1\n'

  # Negative control: changing the issue #260 reference marker is rejected.
  if ! perl -0777 -pe 's/\Q#260\E/#259/g' "$contract_rel" >"$work/neg-260-issue.md"; then
    setup_error "LL5 issue-260 reference control copy failed"
  fi
  if cmp -s "$contract_rel" "$work/neg-260-issue.md"; then
    setup_error "LL5 issue-260 reference control did not change the contract"
  fi
  : >"$work/neg-260-issue.log"
  if check_ll5 "$work/neg-260-issue.md" "$model_rel" "$work/neg-260-issue" "$work/neg-260-issue.log"; then
    setup_error "LL5 issue-260 reference control was not rejected"
  fi
  printf 'll5|role=detector-control|case=missing-issue-260|rejected=1|done=1\n'
  printf 'lower-layer-contract: LL5 assertions hold\n'
}

# =====================================================================================================
# LL6 — formal-impact cross-document relations
# =====================================================================================================

ll6_resolve_link() {
  # ll6_resolve_link <root> <source-file> <relative-target> — resolved within root and present.
  local root="$1" source="$2" target="$3"
  local pathpart="${target%%#*}"
  local dir resolved
  dir="$(dirname "$source")"
  resolved="$(cd "$dir" 2>/dev/null && realpath -m -- "$pathpart" 2>/dev/null)" || return 1
  case "$resolved" in
  "$root"/*) ;;
  *) return 1 ;;
  esac
  [ -f "$resolved" ] || return 1
  return 0
}

check_ll6() {
  # check_ll6 <tree-root> <workdir> <log> — 0 all relations hold; 1 relation failure.
  local root="$1" work="$2" log="$3"
  mkdir -p "$work" || return 2
  : >"$log"
  local failed=0
  root="$(cd "$root" 2>/dev/null && pwd -P)" || {
    printf 'tree root is absent\n' >>"$log"
    return 1
  }
  local contract="$root/docs/design/13-runtime-contract.md"
  local proof="$root/docs/proof-strategy.md"
  local map="$root/tests/formal-impact-contract.md"
  local model="$root/leanin-core/LeanInCore/Model/RuntimeContract.lean"

  local f rel
  for f in "$contract" "$proof" "$map" "$model"; do
    if [ ! -f "$f" ]; then
      rel="${f#"$root"/}"
      printf 'required file is absent: %s\n' "$rel" >>"$log"
      failed=1
    fi
  done

  ll6_need_term() {
    local label="$1" file="$2" lit="$3"
    if ! grep -Fq -- "$lit" "$file"; then
      printf '%s missing term: %s\n' "$label" "$lit" >>"$log"
      failed=1
    fi
  }
  ll6_link_destinations() {
    perl -ne 'while (/\]\(([^)]*)\)/g) { print "$1\n" }' "$1"
  }
  ll6_need_link() {
    local label="$1" file="$2" source="$3" target="$4"
    local dest="" candidate
    while IFS= read -r candidate; do
      if [ "$candidate" = "$target" ]; then
        dest="$candidate"
        break
      fi
    done < <(ll6_link_destinations "$file")
    if [ -z "$dest" ]; then
      printf '%s missing Markdown link destination: %s\n' "$label" "$target" >>"$log"
      failed=1
      return
    fi
    if ! ll6_resolve_link "$root" "$source" "$dest"; then
      printf '%s link does not resolve: %s\n' "$label" "$dest" >>"$log"
      failed=1
    fi
  }

  local sec9_heading="## 9. Trusted-base assumptions and refinement obligations"
  local sec10_heading="## 10. Non-goals and boundary"
  if [ -f "$contract" ]; then
    local n9 n10
    n9="$(grep -Fx -c -- "$sec9_heading" "$contract" || true)"
    n10="$(grep -Fx -c -- "$sec10_heading" "$contract" || true)"
    [ "$n9" -eq 1 ] || {
      printf 'contract §9 heading count=%s expected 1\n' "$n9" >>"$log"
      failed=1
    }
    [ "$n10" -eq 1 ] || {
      printf 'contract §10 heading count=%s expected 1\n' "$n10" >>"$log"
      failed=1
    }
    if [ "$n9" -eq 1 ] && section_body "$contract" "$sec9_heading" "$work/sec9"; then
      if awk -v s='**Formal-impact coverage map (issue #274).**' '
        index($0, s) == 1 { captured = 1; print; next }
        captured && (/^$/ || /^## /) { exit }
        captured { print }
        END { if (!captured) exit 2 }
      ' "$work/sec9" >"$work/sec9-block" && [ -s "$work/sec9-block" ]; then
        tr '\n\t' '  ' <"$work/sec9-block" | tr -s ' ' >"$work/sec9-block.norm"
      else
        printf '§9 missing formal-impact paragraph\n' >>"$log"
        failed=1
      fi
    else
      printf 'contract §9 body is absent\n' >>"$log"
      failed=1
    fi
    if [ "$n10" -eq 1 ] && section_body "$contract" "$sec10_heading" "$work/sec10"; then
      if awk -v s='- **The formal-impact map neither proves nor discharges.**' '
        index($0, s) == 1 { captured = 1; print; next }
        captured && (/^$/ || /^- / || /^## /) { exit }
        captured { print }
        END { if (!captured) exit 2 }
      ' "$work/sec10" >"$work/sec10-block" && [ -s "$work/sec10-block" ]; then
        tr '\n\t' '  ' <"$work/sec10-block" | tr -s ' ' >"$work/sec10-block.norm"
      else
        printf '§10 missing formal-impact bullet\n' >>"$log"
        failed=1
      fi
    else
      printf 'contract §10 body is absent\n' >>"$log"
      failed=1
    fi
  fi

  local proof_heading="## 2. The TCB, stated plainly"
  if [ -f "$proof" ]; then
    local pn
    pn="$(grep -Fx -c -- "$proof_heading" "$proof" || true)"
    [ "$pn" -eq 1 ] || {
      printf 'proof-strategy section 2 heading count=%s expected 1\n' "$pn" >>"$log"
      failed=1
    }
    if [ "$pn" -eq 1 ] && section_body "$proof" "$proof_heading" "$work/proof2"; then
      if awk -v s='**Formal-impact coverage map (issue #274).**' '
        index($0, s) == 1 { captured = 1; print; next }
        captured && (/^$/ || /^## /) { exit }
        captured { print }
        END { if (!captured) exit 2 }
      ' "$work/proof2" >"$work/proof-block" && [ -s "$work/proof-block" ]; then
        tr '\n\t' '  ' <"$work/proof-block" | tr -s ' ' >"$work/proof-block.norm"
      else
        printf 'proof-strategy section 2 missing formal-impact paragraph\n' >>"$log"
        failed=1
      fi
    else
      printf 'proof-strategy section 2 body is absent\n' >>"$log"
      failed=1
    fi
  fi

  local lit
  if [ -f "$work/sec9-block.norm" ]; then
    ll6_need_link "§9 coverage map" "$work/sec9-block.norm" "$contract" "../../tests/formal-impact-contract.md"
    for lit in \
      "raw registry/withdraw" "wake/waiter" "owner-stop/close/drain" \
      "object ownership/refcounting" "handoff" "loop/FFI" \
      "ObligationId" "behavior contracts" \
      "semantics preserved + matching controls" "model updated" "new seam operation" \
      "dispose --changed" "unregistered native operation or primitive" \
      "valid disposition" "affirmative and negative controls" \
      "do not prove the implementation" "do not discharge any obligation" \
      "do not change runtime behavior"; do
      ll6_need_term "§9" "$work/sec9-block.norm" "$lit"
    done
  fi
  if [ -f "$work/sec10-block.norm" ]; then
    ll6_need_link "§10 coverage map" "$work/sec10-block.norm" "$contract" "../../tests/formal-impact-contract.md"
    for lit in \
      "structural checks" "add no native refinement" "mark no obligation discharged" \
      "add no runtime behavior or public route" "do not replace the model build or axiom audit" \
      "all eight obligations remain undischarged" "caller-driven" \
      "no hook or CI configuration"; do
      ll6_need_term "§10" "$work/sec10-block.norm" "$lit"
    done
  fi
  if [ -f "$work/proof-block.norm" ]; then
    ll6_need_link "proof-strategy map" "$work/proof-block.norm" "$proof" "../tests/formal-impact-contract.md"
    ll6_need_link "proof-strategy model" "$work/proof-block.norm" "$proof" "../leanin-core/LeanInCore/Model/RuntimeContract.lean"
    for lit in \
      "D38" "raw registry/withdraw" "wake/waiter" "owner-stop/close/drain" \
      "object ownership/refcounting" "handoff" "loop/FFI" \
      "eight undischarged obligations" "model declarations" "behavior contracts" \
      "semantics preserved + matching controls" "model updated" "new seam operation" \
      "dispose --changed" \
      "rejects an unregistered native operation/primitive or a missing disposition" \
      "TCB rows" "remain unchanged" "not a proof or refinement" \
      "adds no runtime behavior" "structural check"; do
      ll6_need_term "proof-strategy" "$work/proof-block.norm" "$lit"
    done
  fi

  [ "$failed" -eq 0 ] && return 0 || return 1
}

run_ll6() {
  local work="$tmp/ll6"
  mkdir -p "$work" || setup_error "cannot create LL6 scratch directory"
  local log="$work/real.log"
  local rc=0
  check_ll6 "$repo_root" "$work/real" "$log" || rc=$?
  if [ "$rc" -eq 2 ]; then
    setup_error "LL6 check reported a setup failure" "$(cat "$log" 2>/dev/null || true)"
  fi
  if [ "$rc" -ne 0 ]; then
    local -a details=()
    while IFS= read -r line; do details+=("$line"); done <"$log"
    assertion_failed "formal-impact cross-document relations failed" "${details[@]}"
  fi
  printf 'll6|role=positive-control|root=%s|contract=%s|proof=%s|map=%s|model=%s|sections=2|surfaces=6|dispositions=3|done=1\n' \
    "$repo_root" "$contract_rel" "$proof_rel" "tests/formal-impact-contract.md" "$model_rel"

  build_ll6_tree() {
    local dest="$1"
    mkdir -p "$dest/docs/design" "$dest/tests" "$dest/leanin-core/LeanInCore/Model" ||
      setup_error "cannot create isolated LL6 tree"
    cp "$repo_root/$contract_rel" "$dest/$contract_rel" ||
      setup_error "cannot copy contract document into isolated LL6 tree"
    cp "$repo_root/$proof_rel" "$dest/$proof_rel" ||
      setup_error "cannot copy proof-strategy document into isolated LL6 tree"
    cp "$repo_root/tests/formal-impact-contract.md" "$dest/tests/formal-impact-contract.md" ||
      setup_error "cannot copy formal-impact map into isolated LL6 tree"
    cp "$repo_root/$model_rel" "$dest/$model_rel" ||
      setup_error "cannot copy model into isolated LL6 tree"
  }

  run_ll6_negative() {
    local name="$1" tree="$2" expect="$3"
    local w="$work/neg-$name" lg="$work/neg-$name.log" nrc=0
    check_ll6 "$tree" "$w" "$lg" || nrc=$?
    if [ "$nrc" -eq 0 ]; then
      setup_error "LL6 negative control $name was not rejected"
    fi
    if [ "$nrc" -eq 2 ]; then
      setup_error "LL6 negative control $name returned setup exit 2, expected assertion exit 1" "$(cat "$lg" 2>/dev/null || true)"
    fi
    if [ "$nrc" -ne 1 ]; then
      setup_error "LL6 negative control $name returned $nrc, expected 1" "$(cat "$lg" 2>/dev/null || true)"
    fi
    if ! grep -Fq -- "$expect" "$lg"; then
      setup_error "LL6 negative control $name did not report the expected relation: $expect" "$(cat "$lg" 2>/dev/null || true)"
    fi
    printf 'll6|role=negative-control|case=%s|rejected=1|expectedRelation=%s|done=1\n' "$name" "$expect"
  }

  local tree

  tree="$work/tree-missing-section9-term"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's/\Qdispose --changed\E/dispose-removed/g' "$tree/$contract_rel" ||
    setup_error "LL6 section 9 term control copy failed"
  cmp -s "$repo_root/$contract_rel" "$tree/$contract_rel" &&
    setup_error "LL6 section 9 term control did not change the contract"
  run_ll6_negative "missing-section9-term" "$tree" "§9 missing term: dispose --changed"

  tree="$work/tree-missing-section10-term"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's/\Qmark no obligation discharged\E/mark obligations discharged/g' "$tree/$contract_rel" ||
    setup_error "LL6 section 10 term control copy failed"
  cmp -s "$repo_root/$contract_rel" "$tree/$contract_rel" &&
    setup_error "LL6 section 10 term control did not change the contract"
  run_ll6_negative "missing-section10-term" "$tree" "§10 missing term: mark no obligation discharged"

  tree="$work/tree-broken-map-link"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's{\Q../../tests/formal-impact-contract.md\E}{../../tests/missing-formal-impact.md}g' "$tree/$contract_rel" ||
    setup_error "LL6 broken map link control copy failed"
  cmp -s "$repo_root/$contract_rel" "$tree/$contract_rel" &&
    setup_error "LL6 broken map link control did not change the contract"
  run_ll6_negative "broken-map-link" "$tree" "§9 coverage map missing Markdown link destination: ../../tests/formal-impact-contract.md"

  tree="$work/tree-removed-map-file"
  build_ll6_tree "$tree"
  rm "$tree/tests/formal-impact-contract.md" ||
    setup_error "LL6 removed map control could not remove tests/formal-impact-contract.md"
  run_ll6_negative "removed-map-file" "$tree" "§9 coverage map link does not resolve"

  tree="$work/tree-plain-text-target-wrong-link"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's{(\*\*Formal-impact coverage map \(issue #274\)\.\*\*.*?)\[`tests/formal-impact-contract\.md`\]\(\.\./\.\./tests/formal-impact-contract\.md\)}{${1}[`tests/formal-impact-contract.md`](../../tests/missing-formal-impact.md) (../../tests/formal-impact-contract.md)}s' "$tree/$contract_rel" ||
    setup_error "LL6 plain-text target control copy failed"
  cmp -s "$repo_root/$contract_rel" "$tree/$contract_rel" &&
    setup_error "LL6 plain-text target control did not change the contract"
  run_ll6_negative "plain-text-target-wrong-link" "$tree" "§9 coverage map missing Markdown link destination: ../../tests/formal-impact-contract.md"

  tree="$work/tree-positive-proof-claim"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's/\Qdo not prove the implementation\E/proves the implementation/g' "$tree/$contract_rel" ||
    setup_error "LL6 negation control copy failed"
  cmp -s "$repo_root/$contract_rel" "$tree/$contract_rel" &&
    setup_error "LL6 negation control did not change the contract"
  run_ll6_negative "positive-proof-claim" "$tree" "§9 missing term: do not prove the implementation"

  tree="$work/tree-positive-discharge-claim"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's/\Qdo not discharge any obligation\E/discharge any obligation/g' "$tree/$contract_rel" ||
    setup_error "LL6 discharge negation control copy failed"
  cmp -s "$repo_root/$contract_rel" "$tree/$contract_rel" &&
    setup_error "LL6 discharge negation control did not change the contract"
  run_ll6_negative "positive-discharge-claim" "$tree" "§9 missing term: do not discharge any obligation"

  tree="$work/tree-positive-runtime-claim"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's/\Qdo not change runtime behavior\E/change runtime behavior/g' "$tree/$contract_rel" ||
    setup_error "LL6 runtime negation control copy failed"
  cmp -s "$repo_root/$contract_rel" "$tree/$contract_rel" &&
    setup_error "LL6 runtime negation control did not change the contract"
  run_ll6_negative "positive-runtime-claim" "$tree" "§9 missing term: do not change runtime behavior"

  tree="$work/tree-positive-proof-strategy-runtime-claim"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's/\Qit adds no runtime behavior\E/it adds runtime behavior/g' "$tree/$proof_rel" ||
    setup_error "LL6 proof-strategy runtime negation control copy failed"
  cmp -s "$repo_root/$proof_rel" "$tree/$proof_rel" &&
    setup_error "LL6 proof-strategy runtime negation control did not change the document"
  run_ll6_negative "positive-proof-strategy-runtime-claim" "$tree" "proof-strategy missing term: adds no runtime behavior"

  tree="$work/tree-missing-proof-strategy-term"
  build_ll6_tree "$tree"
  perl -0777 -i -pe 's/\Qof D38\E/of D37/g' "$tree/$proof_rel" ||
    setup_error "LL6 proof-strategy term control copy failed"
  cmp -s "$repo_root/$proof_rel" "$tree/$proof_rel" &&
    setup_error "LL6 proof-strategy term control did not change the document"
  run_ll6_negative "missing-proof-strategy-term" "$tree" "proof-strategy missing term: D38"

  printf 'll6|role=summary|controls=10|status=accepted|done=1\n'
  printf 'lower-layer-contract: LL6 assertions hold\n'
}

# =====================================================================================================
# base — absence observation on an isolated base archive, with same-detector control and exposure check
# =====================================================================================================

scoped_count() {
  # scoped_count <root> <fixed literal>
  local root="$1" literal="$2"
  grep -rIF -- "$literal" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null | wc -l | tr -d ' '
}

scoped_regex_count() {
  local root="$1" regex="$2"
  grep -rIE -- "$regex" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null | wc -l | tr -d ' '
}

file_present() {
  [ -e "$1" ] && printf '1' || printf '0'
}

primitive_axiom_rows() {
  # The A1-A7 register rows in §3 "The axioms" of primitive-theory.md.
  awk '
    /^## 3\. The axioms$/ { in_section = 1; next }
    in_section && /^## / { exit }
    in_section && /^\| A[1-7] / { n++ }
    END { print n + 0 }
  ' "$1"
}

run_base() {
  local root="$base_root"
  if [ -z "$root" ]; then
    command -v git >/dev/null 2>&1 || setup_error "git is unavailable and no --base-root was supplied"
    command -v tar >/dev/null 2>&1 || setup_error "tar is unavailable and no --base-root was supplied"
    root="$tmp/base-archive"
    mkdir -p "$root" || setup_error "cannot create the isolated base archive directory"
    if ! git archive "$base_commit" 2>"$tmp/base-archive.err" | tar -x -C "$root"; then
      setup_error "could not extract the isolated base archive for $base_commit" "$(cat "$tmp/base-archive.err")"
    fi
  else
    case "$root" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $root" ;;
    esac
    [ -d "$root" ] || setup_error "base archive directory is missing: $root"
  fi
  [ -d "$root/docs" ] || setup_error "base archive has no docs directory: $root"
  [ -d "$root/LeanIn" ] || setup_error "base archive has no LeanIn directory: $root"

  local contract_present model_present fixture_md fixture_sh
  contract_present="$(file_present "$root/$contract_rel")"
  model_present="$(file_present "$root/$base_model_rel")"
  fixture_md="$(file_present "$root/tests/lower-layer-contract.md")"
  fixture_sh="$(file_present "$root/tests/lower-layer-contract.sh")"
  [ "$contract_present" -eq 0 ] || setup_error "base archive contains $contract_rel; it is not the absent base"
  [ "$model_present" -eq 0 ] || setup_error "base archive contains $base_model_rel; it is not the absent base"
  [ "$fixture_md" -eq 0 ] || setup_error "base archive contains tests/lower-layer-contract.md; it is not the absent base"
  [ "$fixture_sh" -eq 0 ] || setup_error "base archive contains tests/lower-layer-contract.sh; it is not the absent base"

  # Role 1: absence evidence on the same file/section/literal/search detectors.
  local heading_matches namespace_matches assumption_id_matches assumption_register_matches
  local obligation_id_matches obligation_register_matches capability_seam_matches
  local source_name_matches roadmap_name_matches tree_name_matches
  heading_matches="$(scoped_regex_count "$root" '^# 13([^0-9]|$)|^#+ .*[Ll]ower-layer runtime contract')"
  namespace_matches="$(scoped_count "$root" 'LeanIn.Model.RuntimeContract')"
  assumption_id_matches="$(scoped_count "$root" 'AssumptionId')"
  assumption_register_matches="$(scoped_count "$root" 'assumptionRegister')"
  obligation_id_matches="$(scoped_count "$root" 'ObligationId')"
  obligation_register_matches="$(scoped_count "$root" 'obligationRegister')"
  capability_seam_matches="$(scoped_count "$root" 'CapabilitySeam')"
  source_name_matches="$(scoped_count "$root" '13-runtime-contract.md')"
  roadmap_name_matches="$(grep -rIF -- '13-runtime-contract.md' "$root/ROADMAP.md" 2>/dev/null | wc -l | tr -d ' ' || true)"
  tree_name_matches="$(grep -rIF -- '13-runtime-contract.md' "$root" 2>/dev/null | wc -l | tr -d ' ' || true)"
  local -a absence_pairs=(
    "sectionHeadingMatches=$heading_matches"
    "namespaceMatches=$namespace_matches"
    "assumptionIdMatches=$assumption_id_matches"
    "assumptionRegisterMatches=$assumption_register_matches"
    "obligationIdMatches=$obligation_id_matches"
    "obligationRegisterMatches=$obligation_register_matches"
    "capabilitySeamMatches=$capability_seam_matches"
    "sourceContractNameMatches=$source_name_matches"
  )
  local pair
  for pair in "${absence_pairs[@]}"; do
    if [ "${pair#*=}" -ne 0 ]; then
      setup_error "base absence detector did not find zero: ${pair} ($root)"
    fi
  done
  printf 'lower-layer-contract|role=absence-evidence|baseRoot=%s|baseCommit=%s|contractDocPresent=%s|modelPresent=%s|fixtureMdPresent=%s|fixtureShPresent=%s|sectionHeadingMatches=%s|namespaceMatches=%s|assumptionIdMatches=%s|assumptionRegisterMatches=%s|obligationIdMatches=%s|obligationRegisterMatches=%s|capabilitySeamMatches=%s|sourceContractNameMatches=%s|roadmapContractNameMatches=%s|treeContractNameMatches=%s|done=1\n' \
    "$root" "$base_commit" "$contract_present" "$model_present" "$fixture_md" "$fixture_sh" \
    "$heading_matches" "$namespace_matches" "$assumption_id_matches" "$assumption_register_matches" \
    "$obligation_id_matches" "$obligation_register_matches" "$capability_seam_matches" \
    "$source_name_matches" "$roadmap_name_matches" "$tree_name_matches"

  # Role 2: detector-validity control on the same file/section/literal/identifier detectors.
  [ -f "$root/docs/design/12-machine-spec.md" ] ||
    setup_error "base detector-validity control lacks docs/design/12-machine-spec.md"
  [ -f "$root/$base_model_rel" ] && setup_error "base model path unexpectedly present"
  [ -f "$root/LeanIn/Model/Ordering.lean" ] ||
    setup_error "base detector-validity control lacks LeanIn/Model/Ordering.lean"
  local machine_present ordering_present machine_heading machine_literal
  local ordering_module ordering_namespace ordering_theorem
  machine_present="$(file_present "$root/docs/design/12-machine-spec.md")"
  ordering_present="$(file_present "$root/LeanIn/Model/Ordering.lean")"
  machine_heading="$(grep -Fc -- '## What this chapter is' "$root/docs/design/12-machine-spec.md" || true)"
  machine_literal="$(grep -Fc -- "The machine entry is the compiler's target." "$root/docs/design/12-machine-spec.md" || true)"
  ordering_module="$(grep -Ec '^module$' "$root/LeanIn/Model/Ordering.lean" || true)"
  ordering_namespace="$(grep -Fc -- 'namespace LeanIn.Model.Ordering' "$root/LeanIn/Model/Ordering.lean" || true)"
  ordering_theorem="$(grep -Fc -- 'theorem foreign_push_keeps_ticket_queued_ready_or_resolved' "$root/LeanIn/Model/Ordering.lean" || true)"
  local d37_present interface_headings primitive_a_rows netuv_present netuv_loop_matches
  d37_present="$(grep -Ec '^### D37 ' "$root/$decisions_rel" || true)"
  interface_headings="$(grep -Fc -- '### Awaitability table' "$root/$interface_rel" || true)"
  primitive_a_rows="$(primitive_axiom_rows "$root/$primitive_rel")"
  netuv_present="$(file_present "$root/c/netuv.c")"
  netuv_loop_matches="$(grep -Fc -- 'uv_loop_t' "$root/c/netuv.c" || true)"
  [ "$machine_present" -eq 1 ] && [ "$ordering_present" -eq 1 ] || setup_error "file-presence control did not resolve existing base files"
  [ "$machine_heading" -gt 0 ] && [ "$machine_literal" -gt 0 ] || setup_error "section/literal control did not resolve 12-machine-spec.md"
  [ "$ordering_module" -gt 0 ] && [ "$ordering_namespace" -gt 0 ] && [ "$ordering_theorem" -gt 0 ] || setup_error "module/namespace/theorem control did not resolve Ordering.lean"
  [ "$d37_present" -gt 0 ] || setup_error "heading control did not resolve base decisions D37"
  [ "$interface_headings" -gt 0 ] || setup_error "heading control did not resolve base interface awaitability table"
  [ "$primitive_a_rows" -eq 7 ] || setup_error "base primitive-theory A1-A7 rows count=$primitive_a_rows expected 7"
  [ "$netuv_present" -eq 1 ] && [ "$netuv_loop_matches" -gt 0 ] || setup_error "identifier control did not resolve uv_loop_t in base c/netuv.c"
  printf 'lower-layer-contract|role=detector-validity-control|baseRoot=%s|fileDetectorMachineSpec=%s|fileDetectorOrdering=%s|machineSpecHeadingMatches=%s|machineSpecLiteralMatches=%s|orderingModuleMatches=%s|orderingNamespaceMatches=%s|orderingTheoremMatches=%s|decisionsD37HeadingMatches=%s|interfaceAwaitabilityHeadingMatches=%s|primitiveA1A7Rows=%s|netuvPresent=%s|netuvUvLoopTMatches=%s|done=1\n' \
    "$root" "$machine_present" "$ordering_present" "$machine_heading" "$machine_literal" \
    "$ordering_module" "$ordering_namespace" "$ordering_theorem" "$d37_present" "$interface_headings" \
    "$primitive_a_rows" "$netuv_present" "$netuv_loop_matches"

  # Role 3: equivalent exposure under another name.
  local primitive_native primitive_lane primitive_lower primitive_a_total
  local decisions_d36 decisions_d37 decisions_d38
  local native_test lane_test io_lean io_uv_matches
  primitive_native="$(grep -Fc -- '## Native sync core' "$root/$primitive_rel" || true)"
  primitive_lane="$(grep -Fc -- '## Lane-handoff native cores and wake adapters' "$root/$primitive_rel" || true)"
  primitive_lower="$(grep -Ec '^## Lower-layer runtime contract' "$root/$primitive_rel" || true)"
  primitive_a_total="$(primitive_axiom_rows "$root/$primitive_rel")"
  decisions_d36="$(grep -Ec '^### D36 ' "$root/$decisions_rel" || true)"
  decisions_d37="$(grep -Ec '^### D37 ' "$root/$decisions_rel" || true)"
  decisions_d38="$(grep -Ec '^### D38 ' "$root/$decisions_rel" || true)"
  native_test="$(file_present "$root/tests/native-sync-contract.md")"
  lane_test="$(file_present "$root/tests/lane-handoff-core-contract.md")"
  io_lean="$(file_present "$root/LeanIn/Runtime/Io.lean")"
  io_uv_matches="$(grep -Ec 'uv_|libuv' "$root/LeanIn/Runtime/Io.lean" || true)"
  [ "$primitive_native" -gt 0 ] && [ "$primitive_lane" -gt 0 ] && [ "$primitive_a_total" -eq 7 ] ||
    setup_error "equivalent-exposure check did not resolve base primitive-theory native sections/A1-A7 rows"
  [ "$decisions_d36" -gt 0 ] && [ "$decisions_d37" -gt 0 ] || setup_error "equivalent-exposure check did not resolve base D36/D37"
  [ "$native_test" -eq 1 ] && [ "$lane_test" -eq 1 ] || setup_error "equivalent-exposure check did not resolve base implementation tests"
  [ "$io_lean" -eq 1 ] && [ "$io_uv_matches" -gt 0 ] || setup_error "equivalent-exposure check did not resolve libuv-backed base Io.lean"
  [ "$primitive_lower" -eq 0 ] && [ "$decisions_d38" -eq 0 ] && [ "$capability_seam_matches" -eq 0 ] && [ "$model_present" -eq 0 ] ||
    setup_error "base archive exposes an equivalent lower-layer contract/model under another name"
  printf 'lower-layer-contract|role=equivalent-exposure|baseRoot=%s|machineSpecHeadingMatches=%s|primitiveNativeCoreHeadingMatches=%s|primitiveLaneHandoffHeadingMatches=%s|primitiveLowerLayerHeadingMatches=%s|primitiveA1A7Rows=%s|decisionsD36Matches=%s|decisionsD37Matches=%s|decisionsD38Matches=%s|nativeSyncContractPresent=%s|laneHandoffContractPresent=%s|lowerLayerFixturePresent=%s|ioLeanPresent=%s|ioLeanUvMatches=%s|netuvUvLoopTMatches=%s|capabilitySeamMatches=%s|runtimeContractModelPresent=%s|equivalentExposure=absent|equivalentUnderAnotherName=none|done=1\n' \
    "$root" "$machine_heading" "$primitive_native" "$primitive_lane" "$primitive_lower" \
    "$primitive_a_total" "$decisions_d36" "$decisions_d37" "$decisions_d38" "$native_test" \
    "$lane_test" "$fixture_md" "$io_lean" "$io_uv_matches" "$netuv_loop_matches" \
    "$capability_seam_matches" "$model_present"
  printf 'lower-layer-contract: base absence observation complete (not a scenario red)\n'
  exit 3
}

case "$scenario" in
LL1) run_ll1 ;;
LL2) run_ll2 ;;
LL3) run_ll3 ;;
LL4) run_ll4 ;;
LL5) run_ll5 ;;
LL6) run_ll6 ;;
base) run_base ;;
esac

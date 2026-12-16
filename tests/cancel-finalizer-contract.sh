#!/usr/bin/env bash
#
# Cancellation-finalizer contract: a cancelled task stops its body, runs its registered finalizers once on
# the owner route under their own token, settles after counted cleanup with the caller's typed cancellation
# error, and keeps cleanup failure on a separate channel. See tests/cancel-finalizer-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/cancel-finalizer-contract.sh CF1
#   nix develop -c bash tests/cancel-finalizer-contract.sh CF2
#   ...
#   nix develop -c bash tests/cancel-finalizer-contract.sh CF-drain
#   CF_ERROR_MODE=base nix develop -c bash tests/cancel-finalizer-contract.sh CF1
#
# No argument selects CF1. The shell drives `lake exe controls --cancel-finalizer <scenario>`, which runs
# the public pinned route and its public task operations; it adds no test-only seam.
#
# CF_ERROR_MODE selects the CF1/CF2 exact-error mode. `full` (the default, and the only mode for fixed/WIP
# runs) requires the tagged `outcomeError` field and asserts its exact value. `base` is only for the exact
# revision-43b observation, whose record predates that field: it omits only `outcomeError` and its
# exact-value Then, leaving every count, category, ordering and owner-route assertion unchanged. The mode
# does not change CF9f or any other scenario. Any other value is setup (exit 2).
#
# Exit status: 0 the selected scenario and its controls hold; 1 the selected scenario's own Then does not
# hold; 2 a setup condition before the assertion — a missing public operation the scenario needs, a control
# that did not run, an invocation that exceeded its watchdog, or an unknown selector.
#
# The narrowed scenarios whose named observation needs a public suspension or registration seam the
# supported surface does not provide report exit 2 with the missing operation. They are not assertion
# reds. Sixteen selectors run a behavioral case at this base: CF1, CF2, CF3, CF4, CF5, CF6b, CF6c, CF7a,
# CF7b, CF9a, CF9b, CF9c, CF9f, CF-drain, CF11 and CF12. The remaining blocked selectors are the narrowed
# CF6a, CF9d, CF9e and CF9g, CF8 for its unsupported control mode and foreign-route witness (#89) despite
# same-executor cancelShared, and CF10 for the missing pre-enqueue refusal trigger; a blocked selector is
# never behavioral evidence.
# No scenario reaches a network service, a language model or a live clock.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

cf_error_mode="${CF_ERROR_MODE:-full}"
case "$cf_error_mode" in
  base | full) ;;
  *)
    setup_error "unknown CF_ERROR_MODE value '${cf_error_mode}'; select base or full"
    ;;
esac

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  return 1
}

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

record_fields() {
  printf '%s' "$1" | awk -F'|' '{
    for (i = 1; i <= NF; i++) { split($i, a, "="); printf "%s%s", (i > 1 ? " " : ""), a[1] }
    printf "\n"
  }'
}

out=""

run_case() {
  local scenario="$1" status=0
  out="$(timeout "${CF_WATCHDOG:-1800}" lake exe controls --cancel-finalizer "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the control did not finish within ${CF_WATCHDOG:-1800}s" "$out"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: controls exited $status before the scenario's assertion" "$out"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<<"$out"; then
    setup_error "$scenario: the controls executable did not print its baseline header" "$out"
  fi
}

record_of() {
  local scenario="$1" n
  n="$(grep -c "^cf|case=${scenario}|" <<<"$out" || true)"
  if [ "$n" -ne 1 ]; then
    fail "${scenario} Then: expected exactly one cf|case=${scenario}| record, saw ${n}" \
      "output=[$out]"
    return 1
  fi
  grep "^cf|case=${scenario}|" <<<"$out" | head -n 1
}

require_fields() {
  local scenario="$1" rec="$2" expected="$3" actual
  actual="$(record_fields "${rec#cf|}")"
  if [ "$actual" != "$expected" ]; then
    fail "${scenario} Then: the record's fields are [${actual}], not [${expected}]" \
      "record=[$rec]"
    return 1
  fi
}

check_cf1() {
  local rec count steps outcome oerr btid ftid same
  rec="$(record_of CF1)" || return 1
  if [ "$cf_error_mode" = "base" ]; then
    require_fields CF1 "$rec" \
      "case finalizerCount bodySteps outcome bodyTid finalizerTid sameThread" || return 1
    oerr=""
  else
    require_fields CF1 "$rec" \
      "case finalizerCount bodySteps outcome outcomeError bodyTid finalizerTid sameThread" || return 1
    oerr="$(field "$rec" outcomeError)"
  fi
  count="$(field "$rec" finalizerCount)"
  steps="$(field "$rec" bodySteps)"
  outcome="$(field "$rec" outcome)"
  btid="$(field "$rec" bodyTid)"
  ftid="$(field "$rec" finalizerTid)"
  same="$(field "$rec" sameThread)"
  if [ "$count" != "1" ]; then
    fail "CF1 Then: the cancelled child ran its finalizer ${count} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  if [ "$steps" != "1" ]; then
    fail "CF1 Then: the child body ran ${steps} step(s), expected exactly one before the cancellation" \
      "record=[$rec]"
    return 1
  fi
  if [ "$outcome" != "userError" ]; then
    fail "CF1 Then: the cancelled handle settled with ${outcome}, not the caller's userError" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cf_error_mode" = "full" ] && [ "$oerr" != "userError:cf: CF1 child cancelled" ]; then
    fail "CF1 Then: the settled error payload is [${oerr}], not [userError:cf: CF1 child cancelled]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$same" != "yes" ] || [ -z "$btid" ] || [ "$btid" = "0" ] || [ "$btid" != "$ftid" ]; then
    fail "CF1 Then: the finalizer did not run on the body's owner thread" \
      "bodyTid=[$btid] finalizerTid=[$ftid] sameThread=[$same]" "record=[$rec]"
    return 1
  fi
  printf 'CF1 Then holds — finalizerCount=%s bodySteps=%s sameThread=%s\n' "$count" "$steps" "$same"
}

check_cf2() {
  local rec count observed outcome oerr
  rec="$(record_of CF2)" || return 1
  if [ "$cf_error_mode" = "base" ]; then
    require_fields CF2 "$rec" "case finalizerCount cleanupBeforeSettle outcome" || return 1
    oerr=""
  else
    require_fields CF2 "$rec" "case finalizerCount cleanupBeforeSettle outcome outcomeError" || return 1
    oerr="$(field "$rec" outcomeError)"
  fi
  count="$(field "$rec" finalizerCount)"
  observed="$(field "$rec" cleanupBeforeSettle)"
  outcome="$(field "$rec" outcome)"
  if [ "$observed" != "yes" ]; then
    fail "CF2 Then: the handle settled before its counted cleanup completed (cleanupBeforeSettle=${observed})" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF2 Then: the gated finalizer ran ${count} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  if [ "$outcome" != "userError" ]; then
    fail "CF2 Then: the settled value is ${outcome}, not the caller's typed cancellation error" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cf_error_mode" = "full" ] && [ "$oerr" != "userError:cf: CF2 child cancelled" ]; then
    fail "CF2 Then: the settled error payload is [${oerr}], not [userError:cf: CF2 child cancelled]" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF2 Then holds — cleanupBeforeSettle=%s finalizerCount=%s\n' "$observed" "$count"
}

check_cf3() {
  local rec before after
  rec="$(record_of CF3)" || return 1
  require_fields CF3 "$rec" "case before afterCancel" || return 1
  before="$(field "$rec" before)"
  after="$(field "$rec" afterCancel)"
  if [ "$before" != "7" ] || [ "$after" != "value:7" ]; then
    fail "CF3 Then: a late cancellation changed the completed value (before=${before}, afterCancel=${after})" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF3 Then holds — before=%s afterCancel=%s\n' "$before" "$after"
}

check_cf9a() {
  local rec before after count
  rec="$(record_of CF9a)" || return 1
  require_fields CF9a "$rec" "case before afterCancel finalizerCount" || return 1
  before="$(field "$rec" before)"
  after="$(field "$rec" afterCancel)"
  count="$(field "$rec" finalizerCount)"
  if [ "$before" != "5" ] || [ "$after" != "value:5" ]; then
    fail "CF9a Then: the ordinary completion's value was not preserved (before=${before}, afterCancel=${after})" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF9a Then: the ordinary finalizer ran ${count} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF9a Then holds — before=%s afterCancel=%s finalizerCount=%s\n' "$before" "$after" "$count"
}

check_cf9f() {
  local rec count outcome oerr after acerr cleanup
  rec="$(record_of CF9f)" || return 1
  require_fields CF9f "$rec" \
    "case finalizerCount outcome outcomeError afterCancel afterCancelError cleanupOutcome" || return 1
  count="$(field "$rec" finalizerCount)"
  outcome="$(field "$rec" outcome)"
  oerr="$(field "$rec" outcomeError)"
  after="$(field "$rec" afterCancel)"
  acerr="$(field "$rec" afterCancelError)"
  cleanup="$(field "$rec" cleanupOutcome)"
  if [ "$cleanup" != "ok" ]; then
    fail "CF9f Then: the cleanup channel carries ${cleanup}, not ok; no cancellation batch was published" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF9f Then: the failing success finalizer ran ${count} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  if [ "$outcome" != "userError" ]; then
    fail "CF9f Then: the task cell carries ${outcome}, not the ordinary finalizer's userError" \
      "record=[$rec]"
    return 1
  fi
  if [ "$oerr" != "userError:cf: CF9f finalizer failed" ]; then
    fail "CF9f Then: the task cell's error payload is [${oerr}], not [userError:cf: CF9f finalizer failed]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$after" != "userError" ]; then
    fail "CF9f Then: the late cancellation changed the completed failure to ${after}" \
      "record=[$rec]"
    return 1
  fi
  if [ "$acerr" != "userError:cf: CF9f finalizer failed" ]; then
    fail "CF9f Then: the post-cancel error payload is [${acerr}], not [userError:cf: CF9f finalizer failed]" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF9f Then holds — finalizerCount=%s outcome=%s afterCancel=%s cleanupOutcome=%s\n' \
    "$count" "$outcome" "$after" "$cleanup"
}

# A selector whose record mode is not in this tree's control prints a placeholder `unknown=1` record:
# the mode is absent, which is setup, never the scenario's own assertion.
require_mode() {
  local scenario="$1" rec="$2"
  if [ "$(field "$rec" unknown)" = "1" ]; then
    setup_error "$scenario: the control has no ${scenario} record mode on this tree"
  fi
}

check_cf5() {
  local rec index value race sel entry afterValue count
  rec="$(record_of CF5)" || return 1
  require_mode CF5 "$rec"
  require_fields CF5 "$rec" \
    "case winnerIndex winnerValue raceValue selectIndex finEntry loserValueAfterGate loserFinalizerCount" || return 1
  index="$(field "$rec" winnerIndex)"
  value="$(field "$rec" winnerValue)"
  race="$(field "$rec" raceValue)"
  sel="$(field "$rec" selectIndex)"
  entry="$(field "$rec" finEntry)"
  afterValue="$(field "$rec" loserValueAfterGate)"
  count="$(field "$rec" loserFinalizerCount)"
  if [ "$sel" != "1" ]; then
    fail "CF5 Then: Task.select returned index ${sel} before the finalizer was entered, expected the entry observer (1) while the loser was still unsettled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$entry" != "yes" ]; then
    fail "CF5 Then: the finalizer entry is ${entry}, expected yes while the loser is unsettled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$index" != "0" ] || [ "$value" != "17" ]; then
    fail "CF5 Then: the race returned index ${index} with value ${value}, expected the ready first task (0, 17) before the gate release" \
      "record=[$rec]"
    return 1
  fi
  if [ "$race" != "29" ]; then
    fail "CF5 Then: the record carries raceValue=${race}, not the cancellation argument 29 the scenario passed" \
      "record=[$rec]"
    return 1
  fi
  if [ "$afterValue" != "$race" ]; then
    fail "CF5 Then: the losing handle yielded ${afterValue}, not the race argument raceValue=${race}" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF5 Then: the losing task's finalizer ran ${count} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF5 Then holds — winnerIndex=%s winnerValue=%s raceValue=%s selectIndex=%s finEntry=%s loserValueAfterGate=%s loserFinalizerCount=%s\n' \
    "$index" "$value" "$race" "$sel" "$entry" "$afterValue" "$count"
}

check_cfdrain() {
  local rec index entry count blocked outcome oerr
  rec="$(record_of CF-drain)" || return 1
  require_mode CF-drain "$rec"
  require_fields CF-drain "$rec" \
    "case selectIndex finEntry finalizerCount carrierBlocked outcome outcomeError" || return 1
  index="$(field "$rec" selectIndex)"
  entry="$(field "$rec" finEntry)"
  count="$(field "$rec" finalizerCount)"
  blocked="$(field "$rec" carrierBlocked)"
  outcome="$(field "$rec" outcome)"
  oerr="$(field "$rec" outcomeError)"
  # Carrier progress is a preservation control, validated before any behavioral assertion: a bad heartbeat
  # can never be reported as the cut's expected red.
  if [ "$blocked" != "no" ]; then
    setup_error "CF-drain control: the same-executor heartbeat signal did not arrive before the probe (carrierBlocked=${blocked})" \
      "record=[$rec]"
  fi
  if [ "$index" != "1" ]; then
    fail "CF-drain Then: Task.select returned index ${index} before the finalizer was entered, expected the entry observer (1) after the drain started and while it was still unsettled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$entry" != "yes" ]; then
    fail "CF-drain Then: the finalizer entry is ${entry}, expected yes while the drain is unsettled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF-drain Then: the finalizer ran ${count} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  if [ "$outcome" != "userError" ] || [ "$oerr" != "userError:cf: CF-drain child cancelled" ]; then
    fail "CF-drain Then: the cancelled handle settled with ${outcome}/${oerr}, expected the caller's cancellation userError:cf: CF-drain child cancelled" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF-drain Then holds — selectIndex=%s finEntry=%s finalizerCount=%s carrierBlocked=%s outcome=%s\n' \
    "$index" "$entry" "$count" "$blocked" "$outcome"
}

check_cf7a() {
  local rec n actual f
  n="$(grep -c '^cf|case=CF7a|' <<<"$out" || true)"
  if [ "$n" -ne 1 ]; then
    setup_error "CF7a: expected exactly one cf|case=CF7a| record, saw ${n}" \
      "output=[$out]"
  fi
  rec="$(grep '^cf|case=CF7a|' <<<"$out" | head -n 1)"
  if [ "$(field "$rec" unknown)" = "1" ]; then
    setup_error "CF7a: the control has no CF7a record mode on this tree" "record=[$rec]"
  fi
  actual="$(record_fields "${rec#cf|}")"
  if [ "$actual" != "case accepted finalizerCount ownerRoute freshTokenEffect cellBeforeRelease cleanupBeforeRelease cellSettled cleanupSettled cellOutcome cleanupOutcome postSettlementAccepted secondCleanupCount baseFinalizerCount" ]; then
    setup_error "CF7a: the record's fields are [${actual}], not [case accepted finalizerCount ownerRoute freshTokenEffect cellBeforeRelease cleanupBeforeRelease cellSettled cleanupSettled cellOutcome cleanupOutcome postSettlementAccepted secondCleanupCount baseFinalizerCount]" \
      "record=[$rec]"
  fi
  for f in case accepted finalizerCount ownerRoute freshTokenEffect cellBeforeRelease cleanupBeforeRelease cellSettled cleanupSettled cellOutcome cleanupOutcome postSettlementAccepted secondCleanupCount baseFinalizerCount; do
    if [ -z "$(field "$rec" "$f")" ]; then
      setup_error "CF7a: the record's field ${f} is empty" "record=[$rec]"
    fi
  done
  local accepted count base_count route fresh before_cell before_cleanup cell_settled cleanup_settled cell_outcome cleanup_outcome post_accepted second_count
  accepted="$(field "$rec" accepted)"
  count="$(field "$rec" finalizerCount)"
  base_count="$(field "$rec" baseFinalizerCount)"
  route="$(field "$rec" ownerRoute)"
  fresh="$(field "$rec" freshTokenEffect)"
  before_cell="$(field "$rec" cellBeforeRelease)"
  before_cleanup="$(field "$rec" cleanupBeforeRelease)"
  cell_settled="$(field "$rec" cellSettled)"
  cleanup_settled="$(field "$rec" cleanupSettled)"
  cell_outcome="$(field "$rec" cellOutcome)"
  cleanup_outcome="$(field "$rec" cleanupOutcome)"
  post_accepted="$(field "$rec" postSettlementAccepted)"
  second_count="$(field "$rec" secondCleanupCount)"
  if [ "$accepted" != "yes" ]; then
    fail "CF7a Then: accepted=${accepted}, expected yes for a registration after the cancellation batch take" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF7a Then: the Task.onCancel cleanup completed ${count} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  if [ "$base_count" != "1" ]; then
    fail "CF7a Then: the pre-body Async.finally finalizer ran ${base_count} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  if [ "$route" != "yes" ]; then
    fail "CF7a Then: ownerRoute=${route}, expected the cleanup on the registering step's recorded owner route and not the cancelling thread" \
      "record=[$rec]"
    return 1
  fi
  if [ "$fresh" != "yes" ]; then
    fail "CF7a Then: freshTokenEffect=${fresh}, expected the cleanup to execute under a fresh token after the body token was set" \
      "record=[$rec]"
    return 1
  fi
  if [ "$before_cell" != "pending" ]; then
    fail "CF7a Then: cellBeforeRelease=${before_cell}, expected pending while the cleanup continuation was parked" \
      "record=[$rec]"
    return 1
  fi
  if [ "$before_cleanup" != "pending" ]; then
    fail "CF7a Then: cleanupBeforeRelease=${before_cleanup}, expected pending while the cleanup continuation was parked" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cell_settled" != "yes" ]; then
    fail "CF7a Then: cellSettled=${cell_settled}, expected the cell settled after both gates were released" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_settled" != "yes" ]; then
    fail "CF7a Then: cleanupSettled=${cleanup_settled}, expected the cleanup channel to publish after release" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cell_outcome" != "userError" ]; then
    fail "CF7a Then: cellOutcome=${cell_outcome}, expected the caller's typed cancellation error" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_outcome" != "ok" ]; then
    fail "CF7a Then: cleanupOutcome=${cleanup_outcome}, expected the successful batch aggregate ok" \
      "record=[$rec]"
    return 1
  fi
  if [ "$post_accepted" != "no" ]; then
    fail "CF7a Then: postSettlementAccepted=${post_accepted}, expected the post-settlement registration to be refused" \
      "record=[$rec]"
    return 1
  fi
  if [ "$second_count" != "0" ]; then
    fail "CF7a Then: secondCleanupCount=${second_count}, expected the refused registration to run no cleanup" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF7a Then holds — accepted=%s finalizerCount=%s baseFinalizerCount=%s ownerRoute=%s freshTokenEffect=%s cellBeforeRelease=%s cleanupBeforeRelease=%s cellSettled=%s cleanupSettled=%s cellOutcome=%s cleanupOutcome=%s postSettlementAccepted=%s secondCleanupCount=%s\n' \
    "$accepted" "$count" "$base_count" "$route" "$fresh" "$before_cell" "$before_cleanup" \
    "$cell_settled" "$cleanup_settled" "$cell_outcome" "$cleanup_outcome" "$post_accepted" "$second_count"
}

check_cf7b() {
  local rec index entry ready count outcome oerr
  rec="$(record_of CF7b)" || return 1
  require_mode CF7b "$rec"
  require_fields CF7b "$rec" \
    "case selectIndex finEntry handleBeforeRelease finalizerCount outcome outcomeError" || return 1
  index="$(field "$rec" selectIndex)"
  entry="$(field "$rec" finEntry)"
  ready="$(field "$rec" handleBeforeRelease)"
  count="$(field "$rec" finalizerCount)"
  outcome="$(field "$rec" outcome)"
  oerr="$(field "$rec" outcomeError)"
  if [ "$index" != "1" ]; then
    fail "CF7b Then: Task.select returned index ${index} before the finalizer was entered, expected the fin-entry observer (1)" \
      "record=[$rec]"
    return 1
  fi
  if [ "$entry" != "yes" ]; then
    fail "CF7b Then: the finalizer entry is ${entry}, expected yes while the handle is unsettled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$ready" != "pending" ]; then
    fail "CF7b Then: the handle was ${ready} before the gate release, expected pending until cleanup completed" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF7b Then: the finalizer ran ${count} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  if [ "$outcome" != "userError" ]; then
    fail "CF7b Then: the handle settled with ${outcome}, not the caller's userError" "record=[$rec]"
    return 1
  fi
  if [ "$oerr" != "userError:cf: CF7b child cancelled" ]; then
    fail "CF7b Then: the settled error payload is [${oerr}], not [userError:cf: CF7b child cancelled]" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF7b Then holds — selectIndex=%s finEntry=%s finalizerCount=%s outcome=%s\n' \
    "$index" "$entry" "$count" "$outcome"
}

check_cf11() {
  local rec index selected count value
  rec="$(record_of CF11)" || return 1
  require_mode CF11 "$rec"
  require_fields CF11 "$rec" "case selectIndex selectedValue finalizerCount handleValue" || return 1
  index="$(field "$rec" selectIndex)"
  selected="$(field "$rec" selectedValue)"
  count="$(field "$rec" finalizerCount)"
  value="$(field "$rec" handleValue)"
  if [ "$index" != "1" ]; then
    fail "CF11 Then: Task.select returned index ${index} while the handle was unsettled, expected the entry observer (1)" \
      "record=[$rec]"
    return 1
  fi
  if [ "$selected" != "9" ]; then
    fail "CF11 Then: the selected entry value is ${selected}, expected the fixed sentinel 9" "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF11 Then: the finalizer ran ${count} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  if [ "$value" != "7" ]; then
    fail "CF11 Then: the handle returned ${value} after the gate release, expected the body value 7" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF11 Then holds — selectIndex=%s selectedValue=%s finalizerCount=%s handleValue=%s\n' \
    "$index" "$selected" "$count" "$value"
}

check_cf12() {
  local rec sel aout aerr cout cout_err
  rec="$(record_of CF12)" || return 1
  require_mode CF12 "$rec"
  require_fields CF12 "$rec" \
    "case drainSelectIndex awaitOutcome awaitError cleanupOutcome cleanupError" || return 1
  sel="$(field "$rec" drainSelectIndex)"
  aout="$(field "$rec" awaitOutcome)"
  aerr="$(field "$rec" awaitError)"
  cout="$(field "$rec" cleanupOutcome)"
  cout_err="$(field "$rec" cleanupError)"
  if [ "$sel" != "1" ]; then
    fail "CF12 Then: drainSelectIndex is ${sel}, expected the entry observer (1) while the drain was still unsettled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$aout" != "userError" ] || [ "$aerr" != "userError:cf: CF12 child cancelled" ]; then
    fail "CF12 Then: the explicit await observed ${aout}/${aerr}, expected the caller's cancellation userError:cf: CF12 child cancelled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cout" != "userError" ] || [ "$cout_err" != "userError:cf: CF12 finalizer failed" ]; then
    fail "CF12 Then: the caller-side cleanup observation is ${cout}/${cout_err}, expected the finalizer's userError:cf: CF12 finalizer failed" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF12 Then holds — drainSelectIndex=%s awaitOutcome=%s cleanupOutcome=%s\n' \
    "$sel" "$aout" "$cout"
}

check_cf4() {
  local rec count cell_outcome cell_err cleanup_outcome cleanup_err deliveries
  rec="$(record_of CF4)" || return 1
  require_mode CF4 "$rec"
  require_fields CF4 "$rec" \
    "case finalizerCount cellOutcome cellError cleanupOutcome cleanupError deliveries" || return 1
  count="$(field "$rec" finalizerCount)"
  cell_outcome="$(field "$rec" cellOutcome)"
  cell_err="$(field "$rec" cellError)"
  cleanup_outcome="$(field "$rec" cleanupOutcome)"
  cleanup_err="$(field "$rec" cleanupError)"
  deliveries="$(field "$rec" deliveries)"
  if [ "$count" != "1" ]; then
    fail "CF4 Then: the finalizer ran ${count} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  if [ "$cell_outcome" != "userError" ]; then
    fail "CF4 Then: the child's cell carries ${cell_outcome}, not the caller's cancellation userError" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cell_err" != "userError:cf: CF4 child cancelled" ]; then
    fail "CF4 Then: the cell's error payload is [${cell_err}], not [userError:cf: CF4 child cancelled]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_outcome" != "userError" ]; then
    fail "CF4 Then: the cleanup channel carries ${cleanup_outcome}, not the finalizer's userError" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_err" != "userError:cf: CF4 finalizer failed" ]; then
    fail "CF4 Then: the cleanup error payload is [${cleanup_err}], not [userError:cf: CF4 finalizer failed]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_err" = "$cell_err" ]; then
    fail "CF4 Then: the cleanup error [${cleanup_err}] is not distinct from the cell error [${cell_err}]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$deliveries" != "1" ]; then
    fail "CF4 Then: the accessor delivered ${deliveries} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  printf 'CF4 Then holds — finalizerCount=%s cellOutcome=%s cleanupOutcome=%s deliveries=%s\n' \
    "$count" "$cell_outcome" "$cleanup_outcome" "$deliveries"
}

check_cf6b() {
  local rec fin_entered cout cout_err deliveries caller resumed
  rec="$(record_of CF6b)" || return 1
  require_mode CF6b "$rec"
  require_fields CF6b "$rec" \
    "case finEntered cleanupOutcome cleanupError deliveries callerWorker resumedWorker" || return 1
  fin_entered="$(field "$rec" finEntered)"
  cout="$(field "$rec" cleanupOutcome)"
  cout_err="$(field "$rec" cleanupError)"
  deliveries="$(field "$rec" deliveries)"
  caller="$(field "$rec" callerWorker)"
  resumed="$(field "$rec" resumedWorker)"
  if [ "$fin_entered" != "yes" ]; then
    fail "CF6b Then: the finalizer entry is ${fin_entered}, expected yes before the accessor was polled" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cout" != "userError" ]; then
    fail "CF6b Then: the terminal cleanup aggregate is ${cout}, expected the finalizer's userError" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cout_err" != "userError:cf: CF6b finalizer failed" ]; then
    fail "CF6b Then: the terminal cleanup error is [${cout_err}], not [userError:cf: CF6b finalizer failed]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$deliveries" != "1" ]; then
    fail "CF6b Then: the parked accessor received the result ${deliveries} time(s), expected exactly one" \
      "record=[$rec]"
    return 1
  fi
  if [ -z "$caller" ] || [ -z "$resumed" ]; then
    fail "CF6b Then: the recorded worker indices are missing (callerWorker=[${caller}] resumedWorker=[${resumed}])" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF6b Then holds — finEntered=%s cleanupOutcome=%s deliveries=%s callerWorker=%s resumedWorker=%s\n' \
    "$fin_entered" "$cout" "$deliveries" "$caller" "$resumed"
}

check_cf6c() {
  local rec live count task deliveries
  rec="$(record_of CF6c)" || return 1
  require_mode CF6c "$rec"
  require_fields CF6c "$rec" "case liveCleanup finalizerCount taskOutcome deliveries" || return 1
  live="$(field "$rec" liveCleanup)"
  count="$(field "$rec" finalizerCount)"
  task="$(field "$rec" taskOutcome)"
  deliveries="$(field "$rec" deliveries)"
  if [ "$live" != "ok" ]; then
    fail "CF6c Then: the cleanup channel reports ${live}, expected ok while no cancellation claim exists" \
      "record=[$rec]"
    return 1
  fi
  if [ "$count" != "1" ]; then
    fail "CF6c Then: the ordinary finalizer ran ${count} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  if [ "$task" != "ok" ]; then
    fail "CF6c Then: the child's task outcome is ${task}, expected the ordinary finalizer's ok" \
      "record=[$rec]"
    return 1
  fi
  if [ "$deliveries" != "1" ]; then
    fail "CF6c Then: the accessor delivered ${deliveries} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  printf 'CF6c Then holds — liveCleanup=%s finalizerCount=%s taskOutcome=%s deliveries=%s\n' \
    "$live" "$count" "$task" "$deliveries"
}

check_cf9b() {
  local rec count cell_outcome cell_err cleanup_outcome cleanup_err
  rec="$(record_of CF9b)" || return 1
  require_mode CF9b "$rec"
  require_fields CF9b "$rec" \
    "case finalizerCount cellOutcome cellError cleanupOutcome cleanupError" || return 1
  count="$(field "$rec" finalizerCount)"
  cell_outcome="$(field "$rec" cellOutcome)"
  cell_err="$(field "$rec" cellError)"
  cleanup_outcome="$(field "$rec" cleanupOutcome)"
  cleanup_err="$(field "$rec" cleanupError)"
  if [ "$count" != "1" ]; then
    fail "CF9b Then: the counted finalizer ran ${count} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  if [ "$cell_outcome" != "userError" ]; then
    fail "CF9b Then: the task cell carries ${cell_outcome}, not the cancellation userError" "record=[$rec]"
    return 1
  fi
  if [ "$cell_err" != "userError:cf: CF9b child cancelled" ]; then
    fail "CF9b Then: the cell error payload is [${cell_err}], not [userError:cf: CF9b child cancelled]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_outcome" != "userError" ]; then
    fail "CF9b Then: the published cleanup aggregate is ${cleanup_outcome}, not the finalizer's userError" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_err" != "userError:cf: CF9b finalizer failed" ]; then
    fail "CF9b Then: the cleanup error payload is [${cleanup_err}], not [userError:cf: CF9b finalizer failed]" \
      "record=[$rec]"
    return 1
  fi
  printf 'CF9b Then holds — finalizerCount=%s cellOutcome=%s cleanupOutcome=%s\n' \
    "$count" "$cell_outcome" "$cleanup_outcome"
}

check_cf9c() {
  local rec count cell_outcome cell_err cleanup_outcome cleanup_err
  rec="$(record_of CF9c)" || return 1
  require_mode CF9c "$rec"
  require_fields CF9c "$rec" \
    "case finalizerCount cellOutcome cellError cleanupOutcome cleanupError" || return 1
  count="$(field "$rec" finalizerCount)"
  cell_outcome="$(field "$rec" cellOutcome)"
  cell_err="$(field "$rec" cellError)"
  cleanup_outcome="$(field "$rec" cleanupOutcome)"
  cleanup_err="$(field "$rec" cleanupError)"
  if [ "$count" != "1" ]; then
    fail "CF9c Then: the counted finalizer ran ${count} time(s), expected exactly one" "record=[$rec]"
    return 1
  fi
  if [ "$cell_outcome" != "userError" ]; then
    fail "CF9c Then: the task cell carries ${cell_outcome}, not the cancellation userError" "record=[$rec]"
    return 1
  fi
  if [ "$cell_err" != "userError:cf: CF9c child cancelled" ]; then
    fail "CF9c Then: the cell error payload is [${cell_err}], not [userError:cf: CF9c child cancelled]" \
      "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_outcome" != "ok" ]; then
    fail "CF9c Then: the published cleanup aggregate is ${cleanup_outcome}, expected ok" "record=[$rec]"
    return 1
  fi
  if [ "$cleanup_err" != "-" ]; then
    fail "CF9c Then: the cleanup error marker is [${cleanup_err}], expected [-]" "record=[$rec]"
    return 1
  fi
  printf 'CF9c Then holds — finalizerCount=%s cellOutcome=%s cleanupOutcome=%s\n' \
    "$count" "$cell_outcome" "$cleanup_outcome"
}

blocked() {
  printf '%s: prerequisite-blocked — %s\n' "$1" "$2" >&2
  exit 2
}

scenario="${1:-CF1}"

case "$scenario" in
  CF1)
    run_case CF1
    check_cf1 || exit 1
    ;;
  CF2)
    run_case CF2
    check_cf2 || exit 1
    ;;
  CF3)
    run_case CF3
    check_cf3 || exit 1
    ;;
  CF4)
    run_case CF4
    check_cf4 || exit 1
    ;;
  CF5)
    run_case CF5
    check_cf5 || exit 1
    ;;
  CF6a)
    blocked CF6a "narrowed: Task.cancelCore runs the claim, pre-settlement and takeCleanups synchronously in one call, the pinned pre-settlement phase never parks, and takeCleanups publishes an empty batch in the same chain (LeanIn/Task/Basic.lean:1592-1603, :927-940, :914-925; LeanIn/Runtime/Leaf.lean:377-390), so no public suspension point exists between claim and publication and an off-owner poll there is a race. The parked-batch observation is covered by CF6b"
    ;;
  CF6b)
    run_case CF6b
    check_cf6b || exit 1
    ;;
  CF6c)
    run_case CF6c
    check_cf6c || exit 1
    ;;
  CF7a)
    run_case CF7a
    check_cf7a || exit 1
    ;;
  CF7b)
    run_case CF7b
    check_cf7b || exit 1
    ;;
  CF8)
    blocked CF8 "the scenario needs its CF8 control mode and foreign-route witness, which remain unsupported (#89); the same-executor non-owner Pinned.cancelShared exists, but Pinned.cancel still refuses a foreign step. The cleanup accessor is public on the fixed tree and absent at revision 43b, a setup prerequisite only"
    ;;
  CF9a)
    run_case CF9a
    check_cf9a || exit 1
    ;;
  CF9b)
    run_case CF9b
    check_cf9b || exit 1
    ;;
  CF9c)
    run_case CF9c
    check_cf9c || exit 1
    ;;
  CF9d | CF9e | CF9g)
    blocked "$scenario" "narrowed: adoption needs an unowned receipt recorded before the claim with the ordinary consumption gated; receipts are recorded at an ordinary slot's completion and adopted synchronously at claim with no public gate over that window (LeanIn/Task/Basic.lean:628-633, :1834-1840, :741-745), so cross-task staging is a race. CF9g's nested adoption needs that same window plus an outer finalizer concurrently owning a later contribution"
    ;;
  CF9f)
    run_case CF9f
    check_cf9f || exit 1
    ;;
  CF10)
    blocked CF10 "no public pre-enqueue dispatch-refusal trigger exists; the shared accounted-dispatch helper and both callers are source-review evidence"
    ;;
  CF-drain)
    run_case CF-drain
    check_cfdrain || exit 1
    ;;
  CF11)
    run_case CF11
    check_cf11 || exit 1
    ;;
  CF12)
    run_case CF12
    check_cf12 || exit 1
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select CF1, CF2, CF3, CF4, CF5, CF6a, CF6b, CF6c, CF7a, CF7b, CF8, CF9a, CF9b, CF9c, CF9d, CF9e, CF9f, CF9g, CF10, CF-drain, CF11 or CF12"
    ;;
esac

exit 0

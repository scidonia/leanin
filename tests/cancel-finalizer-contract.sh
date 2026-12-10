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
# The scenarios that need a public registration surface the API does not yet expose, or a harness
# control mode the control surface does not provide, report exit 2 with the missing operation. They
# are not assertion reds. Only CF1, CF2, CF3, CF9a and CF9f run a behavioral case at this base; every
# other selector exits 2 before any assertion, and a blocked selector is never behavioral evidence.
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
    blocked CF4 "the non-owner cleanup-error control mode this scenario drives is not yet reachable through the supported control surface (tracked in #89). Task.awaitCleanup and PinnedTask.awaitCleanup are public on the fixed/WIP tree and absent at exact revision 43b, so that absence is a setup prerequisite, not a behavior red"
    ;;
  CF5)
    blocked CF5 "the scenario needs a caller-facing finalizer registration on a plain raced Task handle; only pinned registration exists (public-route gap #86). The cleanup accessors are public on the fixed tree and absent at revision 43b, which is a setup prerequisite, not a behavior red"
    ;;
  CF6a)
    blocked CF6a "the scenario needs the terminal cleanup publication through its supported Control mode, which is not provided (unsupported harness mode #89). Task.awaitCleanup is public on the fixed tree and absent at revision 43b, which is a setup prerequisite, not a behavior red"
    ;;
  CF6b)
    blocked CF6b "the scenario needs the published cancellation batch through its supported Control mode, which is not provided (unsupported harness mode #89). The cleanup-result accessor is public on the fixed tree and absent at revision 43b, which is a setup prerequisite, not a behavior red"
    ;;
  CF6c)
    blocked CF6c "the scenario needs the no-cancellation control path through its supported Control mode, which is not provided (unsupported harness mode #89). Task.awaitCleanup is public on the fixed tree and absent at revision 43b, which is a setup prerequisite, not a behavior red"
    ;;
  CF7a)
    blocked CF7a "the scenario needs its registration/take control path through the supported Control mode, which is not provided (unsupported harness mode #89); Pinned.finally registers inline with its body. The cleanup accessor is public on the fixed tree and absent at revision 43b, a setup prerequisite only"
    ;;
  CF7b)
    blocked CF7b "the scenario needs its registration/unregistration control path through the supported Control mode, which is not provided (unsupported harness mode #89). The cleanup accessor is public on the fixed tree and absent at revision 43b, a setup prerequisite only"
    ;;
  CF8)
    blocked CF8 "the scenario needs a public foreign cancellation route for a pinned child (public-route gap #88; Pinned.cancel refuses a foreign step). The cleanup accessor is public on the fixed tree and absent at revision 43b, a setup prerequisite only"
    ;;
  CF9a)
    run_case CF9a
    check_cf9a || exit 1
    ;;
  CF9b | CF9c | CF9d | CF9e | CF9g)
    blocked "$scenario" "the scenario needs its receipt/batch control path through the supported Control mode, which is not provided (unsupported harness mode #89). The cleanup accessor is public on the fixed tree and absent at revision 43b, a setup prerequisite only"
    ;;
  CF9f)
    run_case CF9f
    check_cf9f || exit 1
    ;;
  CF10)
    blocked CF10 "no public pre-enqueue dispatch-refusal trigger exists; the shared accounted-dispatch helper and both callers are source-review evidence"
    ;;
  CF-drain)
    blocked CF-drain "the scenario needs a public finalizer registration on a handle that can be added to a Registry (public-route gap #87) and the CF-drain Control mode, which is not provided (unsupported harness mode #89). The cleanup accessor is public on the fixed tree and absent at revision 43b, a setup prerequisite only"
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select CF1, CF2, CF3, CF4, CF5, CF6a-CF6c, CF7a, CF7b, CF8, CF9a-CF9g, CF10 or CF-drain"
    ;;
esac

exit 0

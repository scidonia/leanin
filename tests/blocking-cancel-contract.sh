#!/usr/bin/env bash
#
# Cooperative blocking cancellation contract. See tests/blocking-cancel-contract.md.
#
#   nix develop -c bash tests/blocking-cancel-contract.sh PARSER
#   nix develop -c bash tests/blocking-cancel-contract.sh BC1
#   ...
#   nix develop -c bash tests/blocking-cancel-contract.sh BC9
#   nix develop -c bash tests/blocking-cancel-contract.sh BASE
#
# BC1..BC8 build the LeanIn static library, the native archives and the core static export, compile the
# standalone driver in tests/blocking-cancel-contract.lean from stdin with `lake env lean --stdin -c` into a
# temporary directory, link it there with `lake env leanc`, and run the selected scenario under a watchdog.
# BC9 is a pure-text documentation and pin detector over the tree selected by LEANIN_ROOT (defaulting to the
# repository root containing this fixture) and needs no Lean build. PARSER runs the record-grammar self-tests.
# BASE observes the intended public surface on the tree selected by LEANIN_ROOT with a compile probe, an exact
# word-bounded declaration search, a documentation probe, and same-run controls on all three detectors.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds, BASE's absence and controls hold, or PARSER
#      controls hold
#   1  the selected scenario's own Then failed from the record's named fields, or BASE observed the intended
#      surface present
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing record
#      or field, malformed record or field value, failed parser or detector control, setup failure, or watchdog

set -uo pipefail
export LC_ALL=C

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || {
  printf 'blocking-cancel-contract: SETUP ERROR: cannot locate the fixture directory\n' >&2
  exit 2
}
repo_root="$(cd "$script_dir/.." && pwd)" || {
  printf 'blocking-cancel-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}

readonly scenario="${1:-}"
readonly run_watchdog="${LEANIN_BLOCKING_CANCEL_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_BLOCKING_CANCEL_BUILD_WATCHDOG:-1800}"

case "$scenario" in
BC1 | BC2 | BC3 | BC4 | BC5 | BC6 | BC7 | BC8 | BC9 | PARSER | BASE) ;;
*)
  printf 'blocking-cancel-contract: SETUP ERROR: usage: %s BC1|BC2|BC3|BC4|BC5|BC6|BC7|BC8|BC9|PARSER|BASE\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

root_input="${LEANIN_ROOT:-$repo_root}"
[ -d "$root_input" ] || setup_error "the root directory is absent: $root_input"
cd "$root_input" || setup_error "cannot enter the root directory: $root_input"
readonly root_dir="$(pwd)"

tmp="$(mktemp -d)" || {
  printf 'blocking-cancel-contract: SETUP ERROR: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

# --- record grammar and parsers ---------------------------------------------------------------------

readonly -a bc1_fields=(interruptResult requestThread watchThread wakeCount actStarted actCompleted
  checkpointObserved jobOutcome deliveryCount isInterruptedAfterSettle secondRequest)
readonly -a bc2_fields=(interruptOkOutcome interruptErrOutcome secondRequestBeforeSettle
  completionWinsOutcome completionWinsRequest completionWinsInterrupted errorWinsOutcome
  errorWinsRequest)
readonly -a bc3_fields=(firstOutcome queuedRequest queuedActRuns queuedOutcome queuedDeliveryCount
  controlOutcome)
readonly -a bc4_fields=(watchBeforeId watchRunsOnce watchThreadIsCaller watchSeesInterrupted
  repeatRequest watchRunsAfterRepeat watchAfterInterruptResult watchAfterInterruptRuns unwatchedRuns
  unwatchIdempotentDelta watchSettledResult watchSettledRuns watchSettledInterruptedResult
  watchSettledInterruptedRuns)
readonly -a bc5_fields=(eSuccessOutcome eThrowOutcome eInterruptedOutcome hooksPeak hooksAfter
  successDeliveryCount actionOffCarrier continuationOnCarrier continuationWorker refusalMessage
  refusalActionRuns refusalPendingAfter panickingSuccess)
readonly -a bc6_fields=(preCancelWatch requestBeforeRelease isInterruptedAfterCancel
  handleSettledBeforeRelease actionReleased actionCompleted requestAfterRelease shutdownReturned
  continuationSkipped normalCompletionInterrupted normalCompletionRequest)
readonly -a bc7_fields=(hooksPendingBefore spawnBlockingEOutcome spawnBlockingOutcome
  hooksExistingPeak submitOutcome submitThrowOutcome submitRefusalMessage fifoOrder drainOnStopRan
  directOutcome directContinuationCount directCancelSkipContinuationCount directHooksPending
  tokenCoexistOutcome hooksPendingAfter)
readonly -a bc8_fields=(shutdownDoesNotInterrupt shutdownThenRequest queuedDuringShutdownActRuns
  queuedDuringShutdownOutcome runningOutcomeAfterRelease shutdownReturned tokenAfterSettleRequest
  tokenAfterSettleIsInterrupted watchAfterSettle watchAfterSettleRuns)
readonly -a bc9_fields=(interfaceRows interfacePresent guideLifecycle guideOwnership guideSettlement
  guideLimits guideFuse design06 design13 decisionsD13Note d42Last readme agents censusMatch
  cig4Match dm6Match md7Match el8Match processFree localPathFree affirmative nearMiss)
readonly -a base_fields=(compileAbsent sourceAbsent docAbsent controlCompile controlSource controlDoc)

readonly expected_bc1='record:blockingcancel|case=BC1|interruptResult=accepted|requestThread=caller|watchThread=caller|wakeCount=1|actStarted=1|actCompleted=1|checkpointObserved=yes|jobOutcome=error:interrupted|deliveryCount=1|isInterruptedAfterSettle=yes|secondRequest=settled'
readonly expected_bc2='record:blockingcancel|case=BC2|interruptOkOutcome=error:interrupted|interruptErrOutcome=error:interrupted|secondRequestBeforeSettle=alreadyRequested|completionWinsOutcome=ok:9|completionWinsRequest=settled|completionWinsInterrupted=no|errorWinsOutcome=error:io:blocking-cancel-action-error|errorWinsRequest=settled'
readonly expected_bc3='record:blockingcancel|case=BC3|firstOutcome=ok:1|queuedRequest=accepted|queuedActRuns=0|queuedOutcome=error:interrupted|queuedDeliveryCount=1|controlOutcome=ok:2'
readonly expected_bc4='record:blockingcancel|case=BC4|watchBeforeId=some|watchRunsOnce=1|watchThreadIsCaller=yes|watchSeesInterrupted=yes|repeatRequest=alreadyRequested|watchRunsAfterRepeat=1|watchAfterInterruptResult=none|watchAfterInterruptRuns=1|unwatchedRuns=0|unwatchIdempotentDelta=0|watchSettledResult=none|watchSettledRuns=0|watchSettledInterruptedResult=none|watchSettledInterruptedRuns=0'
readonly expected_bc5='record:blockingcancel|case=BC5|eSuccessOutcome=ok:11|eThrowOutcome=error:io:blocking-cancel-action-error|eInterruptedOutcome=error:interrupted|hooksPeak=1|hooksAfter=0|successDeliveryCount=1|actionOffCarrier=yes|continuationOnCarrier=yes|continuationWorker=0|refusalMessage=BlockingPool.submit:_the_pool_is_shutting_down|refusalActionRuns=0|refusalPendingAfter=0|panickingSuccess=12'
readonly expected_bc6='record:blockingcancel|case=BC6|preCancelWatch=1|requestBeforeRelease=alreadyRequested|isInterruptedAfterCancel=yes|handleSettledBeforeRelease=yes|actionReleased=yes|actionCompleted=1|requestAfterRelease=settled|shutdownReturned=yes|continuationSkipped=yes|normalCompletionInterrupted=no|normalCompletionRequest=settled'
readonly expected_bc7='record:blockingcancel|case=BC7|hooksPendingBefore=0|spawnBlockingEOutcome=ok:41|spawnBlockingOutcome=ok:42|hooksExistingPeak=1|submitOutcome=ok:7|submitThrowOutcome=error:blocking-direct-action-error|submitRefusalMessage=BlockingPool.submitContinuation:_the_pool_is_shutting_down|fifoOrder=abc|drainOnStopRan=yes|directOutcome=ok:31|directContinuationCount=1|directCancelSkipContinuationCount=0|directHooksPending=0|tokenCoexistOutcome=ok:5|hooksPendingAfter=0'
readonly expected_bc8='record:blockingcancel|case=BC8|shutdownDoesNotInterrupt=no|shutdownThenRequest=accepted|queuedDuringShutdownActRuns=0|queuedDuringShutdownOutcome=error:interrupted|runningOutcomeAfterRelease=error:interrupted|shutdownReturned=yes|tokenAfterSettleRequest=settled|tokenAfterSettleIsInterrupted=yes|watchAfterSettle=none|watchAfterSettleRuns=0'
readonly expected_bc9='record:blockingcancel|case=BC9|interfaceRows=7|interfacePresent=ok|guideLifecycle=ok|guideOwnership=ok|guideSettlement=ok|guideLimits=ok|guideFuse=ok|design06=ok|design13=ok|decisionsD13Note=ok|d42Last=ok|readme=ok|agents=ok|censusMatch=ok|cig4Match=ok|dm6Match=ok|md7Match=ok|el8Match=ok|processFree=ok|localPathFree=ok|affirmative=ok|nearMiss=rejected'
readonly expected_base='record:blockingcancelbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|docAbsent=yes|controlCompile=resolved|controlSource=present|controlDoc=present'

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

prefix_matches() {
  local line="$1" prefix="$2"
  case "$line" in
  "$prefix"?*) return 0 ;;
  *) return 1 ;;
  esac
}

is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

is_safe() {
  case "$1" in
  '' | *[[:space:]]*) return 1 ;;
  esac
  case "$1" in
  *'|'*) return 1 ;;
  esac
  return 0
}

blocking_outcome_valid() {
  local val="$1" msg
  case "$val" in
  ok:*)
    is_nat "${val#ok:}"
    return $?
    ;;
  error:interrupted) return 0 ;;
  error:io:*)
    msg="${val#error:io:}"
    [ -n "$msg" ] && is_safe "$msg"
    return $?
    ;;
  *) return 1 ;;
  esac
}

io_outcome_valid() {
  local val="$1" msg
  case "$val" in
  ok:*)
    is_nat "${val#ok:}"
    return $?
    ;;
  error:*)
    msg="${val#error:}"
    [ -n "$msg" ] && is_safe "$msg"
    return $?
    ;;
  *) return 1 ;;
  esac
}

validate_value() {
  local key="$1" val="$2"
  is_safe "$val" || return 1
  case "$key" in
  checkpointObserved | isInterruptedAfterSettle | completionWinsInterrupted | watchThreadIsCaller | \
    watchSeesInterrupted | actionOffCarrier | continuationOnCarrier | handleSettledBeforeRelease | \
    actionReleased | shutdownReturned | continuationSkipped | normalCompletionInterrupted | \
    isInterruptedAfterCancel | drainOnStopRan | shutdownDoesNotInterrupt | \
    tokenAfterSettleIsInterrupted | compileAbsent | sourceAbsent | docAbsent)
    case "$val" in yes | no) return 0 ;; *) return 1 ;; esac
    ;;
  requestThread | watchThread)
    case "$val" in caller | other) return 0 ;; *) return 1 ;; esac
    ;;
  interruptResult | secondRequest | repeatRequest | secondRequestBeforeSettle | \
    completionWinsRequest | errorWinsRequest | queuedRequest | requestBeforeRelease | \
    requestAfterRelease | shutdownThenRequest | tokenAfterSettleRequest | normalCompletionRequest)
    case "$val" in accepted | alreadyRequested | settled) return 0 ;; *) return 1 ;; esac
    ;;
  watchBeforeId | watchAfterInterruptResult | watchSettledResult | \
    watchSettledInterruptedResult | watchAfterSettle)
    case "$val" in some | none) return 0 ;; *) return 1 ;; esac
    ;;
  jobOutcome | interruptOkOutcome | interruptErrOutcome | completionWinsOutcome | errorWinsOutcome | \
    queuedOutcome | controlOutcome | firstOutcome | eSuccessOutcome | eThrowOutcome | \
    eInterruptedOutcome | runningOutcomeAfterRelease | queuedDuringShutdownOutcome | \
    tokenCoexistOutcome | spawnBlockingOutcome)
    blocking_outcome_valid "$val"
    return $?
    ;;
  spawnBlockingEOutcome | submitOutcome | submitThrowOutcome | directOutcome)
    io_outcome_valid "$val"
    return $?
    ;;
  controlCompile)
    case "$val" in resolved | refused) return 0 ;; *) return 1 ;; esac
    ;;
  controlSource | controlDoc)
    case "$val" in present | absent) return 0 ;; *) return 1 ;; esac
    ;;
  refusalMessage | submitRefusalMessage | fifoOrder)
    return 0
    ;;
  interfacePresent | guideLifecycle | guideOwnership | guideSettlement | guideLimits | guideFuse | \
    design06 | design13 | decisionsD13Note | d42Last | readme | agents | censusMatch | cig4Match | \
    dm6Match | md7Match | el8Match | processFree | localPathFree | affirmative)
    case "$val" in ok | no | missing) return 0 ;; *) return 1 ;; esac
    ;;
  nearMiss)
    case "$val" in rejected | accepted) return 0 ;; *) return 1 ;; esac
    ;;
  *)
    is_nat "$val"
    return $?
    ;;
  esac
}

validate_record_body() {
  local rec="$1" tok key val
  while IFS= read -r tok; do
    key="${tok%%=*}"
    val="${tok#*=}"
    validate_value "$key" "$val" || return 1
  done < <(tokens "$rec")
}

reject_near_misses() {
  local line="$1" rec="$2" prefix="$3"
  shift 3
  local -a keys=("$@")
  local -a toks=()
  mapfile -t toks < <(tokens "$rec")
  local n="${#toks[@]}" i bad rejected=0
  [ "$n" -ge 2 ] || setup_error "parser control: record has fewer than two fields" "record=[$rec]"
  # 1 repeated field
  bad="$rec|${toks[0]}"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a repeated field" "record=[$bad]"
  fi
  rejected=$((rejected + 1))
  # 2 reordered
  bad="${toks[1]}|${toks[0]}"
  for ((i = 2; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a reordered record" "record=[$bad]"
  fi
  rejected=$((rejected + 1))
  # 3 missing field
  bad="${toks[0]}"
  for ((i = 1; i < n - 1; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a missing field" "record=[$bad]"
  fi
  rejected=$((rejected + 1))
  # 4 empty value
  local first_key="${toks[0]%%=*}"
  bad="${first_key}="
  for ((i = 1; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an empty field value" "record=[$bad]"
  fi
  rejected=$((rejected + 1))
  # 5 extra field
  bad="$rec|extra=1"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an extra field" "record=[$bad]"
  fi
  rejected=$((rejected + 1))
  # 6 trailing pipe
  bad="$rec|"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a trailing pipe" "record=[$bad]"
  fi
  rejected=$((rejected + 1))
  # 7 whitespace or pipe in value
  if validate_record_body "jobOutcome=ok:1 bad" 2>/dev/null ||
    is_safe "ok:1 bad" || is_safe "ok:1|bad"; then
    setup_error "parser control: accepted a value containing whitespace or a pipe"
  fi
  rejected=$((rejected + 1))
  # 8 malformed error: value
  if validate_value jobOutcome "error:" 2>/dev/null || validate_value jobOutcome "error:io:" 2>/dev/null ||
    validate_value jobOutcome "error:" 2>/dev/null || validate_value jobOutcome "bogus"; then
    setup_error "parser control: accepted a malformed error: value"
  fi
  rejected=$((rejected + 1))
  # 9 missing record: prefix
  local bare="${line#record:}"
  if prefix_matches "$bare" "$prefix"; then
    setup_error "parser control: accepted a record line with the record: prefix missing" "line=[$bare]"
  fi
  rejected=$((rejected + 1))
  [ "$rejected" -eq 9 ] ||
    setup_error "parser control: expected 9 near-miss controls, ran $rejected"
  printf '%s' "$rejected"
}

record_values_match() {
  local rec="$1" expected="$2" tok key want got
  while IFS= read -r tok; do
    key="${tok%%=*}"
    want="${tok#*=}"
    got="$(field "$key" "$rec")" || return 1
    [ "$got" = "$want" ] || return 1
  done < <(tokens "$expected")
  return 0
}

near_miss_total=0

self_test_parser() {
  local canonical="$1" prefix="$2"
  shift 2
  local -a keys=("$@")
  prefix_matches "$canonical" "$prefix" ||
    setup_error "parser self-test: canonical record does not carry its prefix" "record=[$canonical]"
  local body="${canonical#"$prefix"}"
  record_is "$body" "${keys[@]}" ||
    setup_error "parser self-test: canonical record was rejected" "record=[$canonical]"
  validate_record_body "$body" ||
    setup_error "parser self-test: canonical record has a malformed value" "record=[$canonical]"
  record_values_match "$body" "$body" ||
    setup_error "parser self-test: the value comparator rejected the canonical record"
  local mutated="$body|sentinel=1"
  if record_values_match "$body" "$mutated"; then
    setup_error "parser self-test: the value comparator accepted an extra expected field"
  fi
  local first_tok="${body%%|*}"
  local rest="${body#*|}"
  local first_key="${keys[0]}"
  mutated="${first_key}=sentinel"
  [ "$rest" = "$body" ] || mutated="$mutated|$rest"
  if record_values_match "$mutated" "$body"; then
    setup_error "parser self-test: the value comparator accepted a changed field value"
  fi
  if [ "${first_tok%%=*}" != "$first_key" ]; then
    setup_error "parser self-test: first field does not match the declared key list"
  fi
  if validate_record_body "unknownField=bad_value" 2>/dev/null; then
    setup_error "parser self-test: the value validator accepted an unknown field"
  fi
  if ! is_nat 12 || is_nat 12x || is_nat ""; then
    setup_error "parser self-test: the decimal predicate failed its positive or negative control"
  fi
  if ! validate_value checkpointObserved yes || ! validate_value checkpointObserved no ||
    validate_value checkpointObserved maybe; then
    setup_error "parser self-test: the boolean validator failed its positive or negative control"
  fi
  if ! validate_value interruptResult accepted || ! validate_value interruptResult alreadyRequested ||
    ! validate_value interruptResult settled || validate_value interruptResult pending; then
    setup_error "parser self-test: the interrupt-result validator failed its positive or negative control"
  fi
  if ! validate_value watchBeforeId some || ! validate_value watchBeforeId none ||
    validate_value watchBeforeId present; then
    setup_error "parser self-test: the option validator failed its positive or negative control"
  fi
  if ! validate_value jobOutcome error:interrupted ||
    ! validate_value jobOutcome error:io:blocking-cancel-action-error ||
    validate_value jobOutcome error: || validate_value jobOutcome error:io: ||
    validate_value jobOutcome error:bad_value; then
    setup_error "parser self-test: the blocking-outcome validator failed its positive or negative control"
  fi
  if ! validate_value submitOutcome error:blocking-direct-action-error ||
    validate_value submitOutcome error:; then
    setup_error "parser self-test: the io-outcome validator failed its positive or negative control"
  fi
  local rejected=0
  rejected="$(reject_near_misses "$canonical" "$body" "$prefix" "${keys[@]}")" ||
    setup_error "parser self-test: near-miss control function failed"
  near_miss_total="$rejected"
}

self_test_all() {
  self_test_parser "$expected_bc1" 'record:blockingcancel|case=BC1|' "${bc1_fields[@]}"
  self_test_parser "$expected_bc2" 'record:blockingcancel|case=BC2|' "${bc2_fields[@]}"
  self_test_parser "$expected_bc3" 'record:blockingcancel|case=BC3|' "${bc3_fields[@]}"
  self_test_parser "$expected_bc4" 'record:blockingcancel|case=BC4|' "${bc4_fields[@]}"
  self_test_parser "$expected_bc5" 'record:blockingcancel|case=BC5|' "${bc5_fields[@]}"
  self_test_parser "$expected_bc6" 'record:blockingcancel|case=BC6|' "${bc6_fields[@]}"
  self_test_parser "$expected_bc7" 'record:blockingcancel|case=BC7|' "${bc7_fields[@]}"
  self_test_parser "$expected_bc8" 'record:blockingcancel|case=BC8|' "${bc8_fields[@]}"
  self_test_parser "$expected_bc9" 'record:blockingcancel|case=BC9|' "${bc9_fields[@]}"
  self_test_parser "$expected_base" 'record:blockingcancelbase|case=BASE|' "${base_fields[@]}"
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$key" "$rec")" ||
    setup_error "${scenario}: field ${key} is missing or repeated after shape validation" "record=[$rec]"
  [ "$got" = "$want" ] ||
    then_failed "${key}=${got}, expected ${want}" "record=[$rec]"
}

assert_expected() {
  local rec="$1" expected="$2" tok key want
  while IFS= read -r tok; do
    key="${tok%%=*}"
    want="${tok#*=}"
    assert_field "$rec" "$key" "$want"
  done < <(tokens "$expected")
}

if [ "$scenario" = PARSER ]; then
  self_test_all
  printf 'record:blockingcancelparser|case=PARSER|canonicalAccepted=yes|nearMissesRejected=%s|controls=ok\n' \
    "$near_miss_total"
  exit 0
fi

# --- driver build (BC1..BC8) ------------------------------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc
    sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f tests/blocking-cancel-contract.lean ] ||
    setup_error "tests/blocking-cancel-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/blockingCancelContract.c" \
    <tests/blocking-cancel-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the blocking-cancel contract driver did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/blockingCancelContract.c" ] ||
    setup_error "the blocking-cancel contract driver produced no C output"
  local -a archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    .lake/build/lib/liblane_handoff_spsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${archives[@]}"; do
    [ -f "$archive" ] ||
      setup_error "missing link archive: $archive" "run: lake build ${targets[*]}"
  done
  bounded_build lake env leanc -o "$tmp/blockingCancelContract" "$tmp/blockingCancelContract.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the blocking-cancel contract driver did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/blockingCancelContract" ] ||
    setup_error "the blocking-cancel contract driver executable was not produced"
  driver_built=1
}

run_bc_scenario() {
  local fields_var="$1" expected_var="$2"
  local -n fields="$fields_var" expected="$expected_var"
  local prefix="record:blockingcancel|case=${scenario}|"
  self_test_parser "$expected" "$prefix" "${fields[@]}"
  build_driver
  local out="$tmp/${scenario}.out" err="$tmp/${scenario}.err" status=0
  timeout "$run_watchdog" "$tmp/blockingCancelContract" "$scenario" >"$out" 2>"$err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${scenario}: the driver did not finish within ${run_watchdog}s; a bounded wait is not an assertion" \
      "stdout: $(tail -n 5 "$out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$err" | tr '\n' ' ')"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${scenario}: the driver exited $status before its record" \
      "stderr: $(tail -n 10 "$err" | tr '\n' ' ')" "stdout: $(tail -n 5 "$out" | tr '\n' ' ')"
  fi
  local -a lines=()
  mapfile -t lines <"$out"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "${scenario}: expected exactly one record line on stdout, saw ${#lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$out")"
  local line="${lines[0]}"
  prefix_matches "$line" "$prefix" ||
    setup_error "${scenario}: record line does not carry exact prefix ${prefix}" "line=[$line]"
  local body="${line#"$prefix"}"
  record_is "$body" "${fields[@]}" ||
    setup_error "${scenario}: record fields are absent, repeated, extra, reordered, or empty" "record=[$body]"
  validate_record_body "$body" ||
    setup_error "${scenario}: a record field value is malformed" "record=[$body]"
  reject_near_misses "$line" "$body" "$prefix" "${fields[@]}" >/dev/null ||
    setup_error "${scenario}: near-miss record controls failed"
  printf '%s\n' "$line"
  assert_expected "$body" "${expected#"$prefix"}"
  printf '%s: fields and controls hold\n' "$scenario" >&2
}

# --- BASE: compile probe, declaration search, documentation probe, detector-validity controls -------

readonly -a absent_names=(
  LeanIn.Runtime.BlockingToken
  LeanIn.Runtime.BlockingToken.new
  LeanIn.Runtime.BlockingToken.isInterrupted
  LeanIn.Runtime.BlockingToken.requestInterrupt
  LeanIn.Runtime.BlockingToken.watchInterrupt
  LeanIn.Runtime.BlockingToken.unwatchInterrupt
  LeanIn.Runtime.InterruptResult
  LeanIn.Runtime.BlockingError
  LeanIn.Runtime.spawnBlockingEWithToken
  LeanIn.Runtime.spawnBlockingWithToken
)

readonly -a absent_literals=(
  'def BlockingToken'
  'opaque BlockingToken'
  'inductive InterruptResult'
  'inductive BlockingError'
  'def spawnBlockingEWithToken'
  'def spawnBlockingWithToken'
  'def requestInterrupt'
  'def watchInterrupt'
  'def unwatchInterrupt'
  'def isInterrupted'
)

readonly -a control_literals=(
  'def submitContinuation'
  'def spawnBlockingE'
  'def spawnBlocking'
  'def spawnBlockingDirect'
  'def shutdownAndWait'
  'def watch'
  'def isSet'
)

readonly -a interface_new_rows=(
  LeanIn.Runtime.BlockingToken.new
  LeanIn.Runtime.BlockingToken.isInterrupted
  LeanIn.Runtime.BlockingToken.requestInterrupt
  LeanIn.Runtime.BlockingToken.watchInterrupt
  LeanIn.Runtime.BlockingToken.unwatchInterrupt
  LeanIn.Runtime.spawnBlockingEWithToken
  LeanIn.Runtime.spawnBlockingWithToken
)

readonly -a interface_new_classes=(
  task-op
  task-op
  task-op
  task-op
  task-op
  machine-op
  machine-op
)

count_literal() {
  local literal="$1" errfile="$2"
  { grep -rnFw --include='*.lean' -- "$literal" LeanIn 2>>"$errfile" || true; } | wc -l | tr -d ' '
}

doc_row_present() {
  local file="$1" name="$2"
  [ -r "$file" ] && grep -Fq -- "| \`$name\` |" "$file"
}

guide_section_present() {
  local file="$1"
  [ -r "$file" ] &&
    grep -Eqi '^#{1,6} .*(cooperative blocking|BlockingToken|blocking cancellation|blocking interrupt)' "$file"
}

run_base() {
  command -v grep >/dev/null 2>&1 || setup_error "grep is absent"
  [ -d LeanIn ] || setup_error "LeanIn source directory is absent"
  [ -f lakefile.lean ] || setup_error "lakefile.lean is absent"
  local interface="docs/interface.md" guide="docs/async-guide.md"
  [ -f "$interface" ] || setup_error "required documentation control file is absent: $interface"
  [ -f "$guide" ] || setup_error "required documentation control file is absent: $guide"
  bounded_build lake build LeanIn LeanIn.Runtime.AtomicUInt64:c.o.export netuv \
    >"$tmp/base-build.log" 2>&1 ||
    setup_error "the base LeanIn library or probe loader dependencies did not build" \
      "$(tail -n 40 "$tmp/base-build.log")"
  local atomic_obj="$root_dir/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$root_dir/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib"
  command -v "${CC:-cc}" >/dev/null 2>&1 || setup_error "C compiler is absent"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$tmp/base-loader.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/base-cc.log" 2>&1 ||
    setup_error "the probe interpreter library did not build" "$(tail -n 20 "$tmp/base-cc.log")"

  cat >"$tmp/base-absent.lean" <<'LEAN'
import LeanIn
#check LeanIn.Runtime.BlockingToken
#check LeanIn.Runtime.BlockingToken.new
#check LeanIn.Runtime.BlockingToken.isInterrupted
#check LeanIn.Runtime.BlockingToken.requestInterrupt
#check LeanIn.Runtime.BlockingToken.watchInterrupt
#check LeanIn.Runtime.BlockingToken.unwatchInterrupt
#check LeanIn.Runtime.InterruptResult
#check LeanIn.Runtime.BlockingError
#check LeanIn.Runtime.spawnBlockingEWithToken
#check LeanIn.Runtime.spawnBlockingWithToken
LEAN

  cat >"$tmp/base-control.lean" <<'LEAN'
import LeanIn
#check LeanIn.Runtime.BlockingPool.new
#check LeanIn.Runtime.BlockingPool.submit
#check LeanIn.Runtime.BlockingPool.submitContinuation
#check LeanIn.Runtime.BlockingPool.shutdown
#check LeanIn.Runtime.BlockingPool.shutdownAndWait
#check LeanIn.Runtime.spawnBlockingE
#check LeanIn.Runtime.spawnBlocking
#check LeanIn.Runtime.spawnBlockingDirect
#check LeanIn.Task.Cancel.new
#check LeanIn.Task.Cancel.watch
#check LeanIn.Task.Cancel.unwatch
#check LeanIn.Task.Cancel.set
#check LeanIn.Task.Cancel.isSet
LEAN

  local absent_status=0 control_status=0
  bounded_build lake env lean --load-dynlib="$tmp/base-loader.so" --stdin -c "$tmp/base-absent.c" \
    <"$tmp/base-absent.lean" >"$tmp/base-absent.log" 2>&1 || absent_status=$?
  [ "$absent_status" -ne 124 ] ||
    setup_error "the absence compile probe did not finish within ${build_watchdog}s"
  bounded_build lake env lean --load-dynlib="$tmp/base-loader.so" --stdin -c "$tmp/base-control.c" \
    <"$tmp/base-control.lean" >"$tmp/base-control.log" 2>&1 || control_status=$?
  [ "$control_status" -ne 124 ] ||
    setup_error "the control compile probe did not finish within ${build_watchdog}s"
  [ "$control_status" -eq 0 ] ||
    setup_error "the compile detector did not resolve existing declarations" \
      "$(tail -n 20 "$tmp/base-control.log")"

  local compile_absent=no all_unknown=yes name
  if [ "$absent_status" -eq 0 ]; then
    compile_absent=no
  else
    if ! grep -Eqi 'unknown identifier|unknown constant' "$tmp/base-absent.log"; then
      setup_error "the absence compile probe failed for a non-absence reason" \
        "$(tail -n 20 "$tmp/base-absent.log")"
    fi
    for name in "${absent_names[@]}"; do
      if ! grep -Ei 'unknown identifier|unknown constant' "$tmp/base-absent.log" |
        grep -Fq -- "\`$name\`"; then
        all_unknown=no
        break
      fi
    done
    [ "$all_unknown" = yes ] && compile_absent=yes
  fi

  : >"$tmp/absent-search.err"
  local absent_hits=0 hits literal
  for literal in "${absent_literals[@]}"; do
    hits="$(count_literal "$literal" "$tmp/absent-search.err")"
    absent_hits=$((absent_hits + hits))
  done
  [ -s "$tmp/absent-search.err" ] &&
    setup_error "the declaration search detector failed" "$(head -n 5 "$tmp/absent-search.err" | tr '\n' ' ')"
  local source_absent=no
  [ "$absent_hits" -eq 0 ] && source_absent=yes

  : >"$tmp/control-search.err"
  local control_hits hits_total=0
  for literal in "${control_literals[@]}"; do
    control_hits="$(count_literal "$literal" "$tmp/control-search.err")"
    hits_total=$((hits_total + control_hits))
    [ "$control_hits" -gt 0 ] ||
      setup_error "the declaration search control found no hits for ${literal}"
  done
  [ -s "$tmp/control-search.err" ] &&
    setup_error "the control declaration search detector failed" "$(head -n 5 "$tmp/control-search.err" | tr '\n' ' ')"

  local doc_rows_present=0 i
  for i in "${!interface_new_rows[@]}"; do
    if doc_row_present "$interface" "${interface_new_rows[$i]}"; then
      doc_rows_present=$((doc_rows_present + 1))
    fi
  done
  local guide_section_absent=yes
  if guide_section_present "$guide"; then guide_section_absent=no; fi
  local doc_absent=no
  if [ "$doc_rows_present" -eq 0 ] && [ "$guide_section_absent" = yes ]; then
    doc_absent=yes
  fi

  local control_rows_ok=yes
  doc_row_present "$interface" LeanIn.Runtime.BlockingPool.submitContinuation ||
    control_rows_ok=no
  doc_row_present "$interface" LeanIn.Runtime.spawnBlockingDirect ||
    control_rows_ok=no
  local guide_heading_ok=no
  if [ -r "$guide" ] && grep -Eq '^#{1,6} ' "$guide"; then guide_heading_ok=yes; fi
  [ "$control_rows_ok" = yes ] && [ "$guide_heading_ok" = yes ] ||
    setup_error "the documentation probe control did not find the existing rows or guide heading" \
      "interface_rows=$control_rows_ok" "guide_heading=$guide_heading_ok"

  local exposure_hits=0 exposure_ok=yes
  for literal in 'BlockingPool' 'spawnBlockingE' 'spawnBlockingDirect' 'Task.Cancel' 'IO.Promise'; do
    hits="$(count_literal "$literal" "$tmp/absent-search.err")"
    [ "$hits" -gt 0 ] || exposure_ok=no
    exposure_hits=$((exposure_hits + hits))
  done
  [ -s "$tmp/absent-search.err" ] &&
    setup_error "the equivalent-exposure search detector failed" "$(head -n 5 "$tmp/absent-search.err" | tr '\n' ' ')"
  [ "$exposure_ok" = yes ] ||
    setup_error "the equivalent-exposure check found a base alternative missing"

  printf 'role=absence-evidence-compile|compileRefused=%s|unknownNames=%s\n' \
    "$([ "$absent_status" -ne 0 ] && printf yes || printf no)" "$all_unknown" >&2
  printf 'role=absence-evidence-search|absentHits=%s|sourceAbsent=%s\n' \
    "$absent_hits" "$source_absent" >&2
  printf 'role=absence-evidence-doc|missingRows=%s|guideSectionAbsent=%s|docAbsent=%s\n' \
    "$doc_rows_present" "$guide_section_absent" "$doc_absent" >&2
  printf 'role=detector-validity-control-compile|compileAccepted=%s\n' \
    "$([ "$control_status" -eq 0 ] && printf yes || printf no)" >&2
  printf 'role=detector-validity-control-search|controlHits=%s\n' "$hits_total" >&2
  printf 'role=detector-validity-control-doc|submitContinuationRow=yes|spawnBlockingDirectRow=yes|guideHeading=%s\n' \
    "$guide_heading_ok" >&2
  printf 'role=equivalent-exposure-check|alternativeHits=%s|exposureOk=%s\n' \
    "$exposure_hits" "$exposure_ok" >&2

  printf 'record:blockingcancelbase|case=BASE|compileAbsent=%s|sourceAbsent=%s|docAbsent=%s|controlCompile=resolved|controlSource=present|controlDoc=present\n' \
    "$compile_absent" "$source_absent" "$doc_absent"
  if [ "$compile_absent" = yes ] && [ "$source_absent" = yes ] && [ "$doc_absent" = yes ]; then
    exit 0
  fi
  exit 1
}

if [ "$scenario" = BASE ]; then
  run_base
fi

# --- BC9: documentation and pin source of truth (pure text, no Lean build) ---------------------------

bc9_has_phrase() { # <file> <extended-regex>
  local file="$1" pattern="$2"
  [ -r "$file" ] && grep -Eqi -- "$pattern" "$file"
}

# Extract the bounded subject region of a file: a heading section whose heading matches the lower-case anchor
# pattern (from that heading to the next heading of the same or higher level), or failing that, the paragraphs
# that carry the anchor. With prose-tables=1 (the default 0 leaves them in), table rows are excluded so generic
# tokens in a table cannot satisfy a prose-note check.
bc9_subject_region() { # <file> <out> <lower-ere-anchor> [prose-tables:0|1]
  local file="$1" out="$2" pat="$3" ft="${4:-0}"
  [ -r "$file" ] || { : >"$out"; return 1; }
  : >"$out"
  awk -v pat="$pat" -v ft="$ft" '
    function lvl(s, m) { m = match(s, /^#+/); return m ? RLENGTH : 0 }
    BEGIN { insec = 0; tgt = 0; base = 0 }
    {
      low = tolower($0)
      istab = ($0 ~ /^[[:space:]]*\|/)
      if (low ~ /^#+ /) {
        if (insec) {
          cur = lvl($0)
          if (cur <= base) { insec = 0; tgt = 0 }
        }
        if (!insec && low ~ pat) { insec = 1; tgt = 1; base = lvl($0) }
      }
      if (insec && tgt) {
        if (!(ft && istab)) print
      }
    }' "$file" >"$out"
  if [ -s "$out" ]; then return 0; fi
  awk -v pat="$pat" -v ft="$ft" '
    BEGIN { RS = ""; ORS = "\n\n" }
    {
      has = 0; out = ""
      n = split($0, lines, "\n")
      for (i = 1; i <= n; i++) {
        istab = (lines[i] ~ /^[[:space:]]*\|/)
        if (ft && istab) continue
        if (tolower(lines[i]) ~ pat) has = 1
        out = out (out == "" ? "" : "\n") lines[i]
      }
      if (has) print out
    }' "$file" >"$out"
  [ -s "$out" ]
}

# The interface note must live in the subject block carrying both BlockingToken and cooperative blocking, and
# that block itself must carry every required claim.
bc9_interface_note_ok() { # <file> <out>
  local file="$1" out="$2"
  bc9_subject_region "$file" "$out" 'blockingtoken|cooperative blocking' 1 || return 1
  grep -Eqi 'BlockingToken' "$out" || return 1
  grep -Eqi 'cooperative[[:space:]]+blocking|cooperative.*blocking' "$out" || return 1
  grep -Eqi 'ownership|owned by the caller|caller-owned|owner' "$out" || return 1
  grep -Eqi 'lifetime|lifecycle' "$out" || return 1
  grep -Eqi 'first-wins' "$out" || return 1
  grep -Eqi 'settlement|settle' "$out" || return 1
  grep -Eqi 'persist' "$out" || return 1
  grep -Eqi 'watch' "$out" || return 1
  grep -Eqi 'unwatch' "$out" || return 1
  grep -Eqi 'advisory' "$out" || return 1
  grep -Eqi 'task' "$out" || return 1
  grep -Eqi 'cancellation|cancel' "$out" || return 1
  grep -Eqi 'FUSE' "$out" || return 1
  grep -Eqi 'INTERRUPT' "$out" || return 1
  grep -Eqi 'EAGAIN' "$out" || return 1
  grep -Eqi 'lineariz' "$out" || return 1
  grep -Eqi 'single-reply|single reply' "$out" || return 1
  grep -Eqi 'preempt' "$out" || return 1
  grep -Eqi 'checkpoint' "$out" || return 1
  grep -Eqi 'shutdownAndWait' "$out" || return 1
  grep -Eqi 'unbounded' "$out" || return 1
}

# README/AGENTS: the ownership/limits phrase must sit on a subject-bearing line or in a bounded subject block
# that also carries the subject, never anywhere else in the file.
bc9_subject_entry_ok() { # <file> <out>
  local file="$1" region="$2"
  local anchor='blockingtoken|blocking-cancel-contract|blocking[[:space:]-]+cancellation|cooperative[[:space:]]+blocking'
  if grep -Ein -- "$anchor" "$file" | grep -Eqi 'ownership|owned|limit'; then
    return 0
  fi
  bc9_subject_region "$file" "$region" "$anchor" 1 || return 1
  grep -Eqi 'ownership|owned|limit' "$region"
}

run_bc9() {
  self_test_parser "$expected_bc9" 'record:blockingcancel|case=BC9|' "${bc9_fields[@]}"
  local interface="docs/interface.md" guide="docs/async-guide.md"
  local design06="docs/design/06-io-and-timers.md"
  local design13="docs/design/13-runtime-contract.md"
  local decisions="docs/decisions.md" readme="README.md" agents="AGENTS.md"
  local census="tests/dogfood-census-contract.sh"
  local cig4="tests/compiled-item-guard-contract.sh"
  local dm6="tests/direct-machine-fast-path-contract.sh"
  local md7="tests/machine-direct-connection-contract.sh"
  local el8="tests/event-loop-seam-contract.sh"
  local file
  for file in "$interface" "$guide" "$design06" "$design13" "$decisions" "$readme" "$agents" \
    "$census" "$cig4" "$dm6" "$md7" "$el8"; do
    [ -f "$file" ] || setup_error "BC9 required repository file is absent: $file"
  done

  # docs/interface.md: 7 new awaitability rows with classes and the interface note anchors.
  local interface_rows=0 i name expected_class row
  local rows_ok=yes
  for i in "${!interface_new_rows[@]}"; do
    name="${interface_new_rows[$i]}"
    expected_class="${interface_new_classes[$i]}"
    if doc_row_present "$interface" "$name"; then
      interface_rows=$((interface_rows + 1))
      row="$(awk -v n="$name" 'index($0, "| `" n "` |") == 1 {print; exit}' "$interface" || true)"
      printf '%s\n' "$row" | grep -Fq -- "| $expected_class |" || rows_ok=no
    else
      rows_ok=no
    fi
  done
  local interface_present="missing"
  local note_ok=no
  if bc9_interface_note_ok "$interface" "$tmp/bc9-interface-note.region"; then note_ok=yes; fi
  if [ "$interface_rows" -eq 7 ] && [ "$rows_ok" = yes ] && [ "$note_ok" = yes ]; then
    interface_present="ok"
  fi

  # docs/async-guide.md section and anchors, scoped to its BlockingToken/cooperative-blocking subject region.
  local guide_region="$tmp/bc9-guide.region"
  local guide_section=no
  if bc9_subject_region "$guide" "$guide_region" 'blockingtoken|cooperative blocking' 1 &&
    grep -Eqi 'BlockingToken|cooperative blocking' "$guide_region"; then
    guide_section=yes
  fi
  local guide_lifecycle="missing"
  if [ "$guide_section" = yes ] && grep -Eqi 'lifetime|lifecycle' "$guide_region"; then
    guide_lifecycle="ok"
  fi
  local guide_ownership="missing"
  if [ "$guide_section" = yes ] && grep -Eqi 'ownership|owned by|owner' "$guide_region"; then
    guide_ownership="ok"
  fi
  local guide_settlement="missing"
  if [ "$guide_section" = yes ] && grep -Eqi 'settled|settlement|first-wins' "$guide_region"; then
    guide_settlement="ok"
  fi
  local guide_fuse="missing"
  if [ "$guide_section" = yes ] && grep -Eqi 'FUSE' "$guide_region" &&
    grep -Eqi 'INTERRUPT' "$guide_region" && grep -Eqi 'EAGAIN' "$guide_region"; then
    guide_fuse="ok"
  fi
  local guide_limits="missing"
  if [ "$guide_section" = yes ] && grep -Eqi 'limit' "$guide_region" &&
    grep -Eqi 'shutdownAndWait' "$guide_region"; then
    guide_limits="ok"
  fi

  local design06_v="missing"
  if bc9_has_phrase "$design06" 'BlockingToken|cooperative blocking' &&
    bc9_has_phrase "$design06" 'shutdownAndWait' && bc9_has_phrase "$design06" 'unbounded|limit'; then
    design06_v="ok"
  fi

  local design13_v="missing"
  if bc9_has_phrase "$design13" 'BlockingToken' &&
    bc9_has_phrase "$design13" 'task-layer|task layer|Task' &&
    bc9_has_phrase "$design13" 'no new native|native seam|no-new-native'; then
    design13_v="ok"
  fi

  local decisions_note="missing"
  if grep -Fq -- '#311' "$decisions" && bc9_has_phrase "$decisions" 'BlockingToken|cooperative.*(cancel|interrupt)'; then
    decisions_note="ok"
  fi
  local d42_last="missing"
  if grep -Fq -- "D42 is this register's last entry" "$decisions" &&
    ! grep -Eq '^### D4[3-9]|^### D[5-9][0-9]' "$decisions"; then
    d42_last="ok"
  fi

  local readme_v="missing"
  if grep -Fq -- 'tests/blocking-cancel-contract' "$readme" &&
    grep -Fq -- 'nix develop -c bash tests/blocking-cancel-contract.sh' "$readme" &&
    bc9_subject_entry_ok "$readme" "$tmp/bc9-readme.subject"; then
    readme_v="ok"
  fi
  local agents_v="missing"
  if grep -Fq -- 'tests/blocking-cancel-contract' "$agents" &&
    grep -Fq -- 'nix develop -c bash tests/blocking-cancel-contract.sh' "$agents" &&
    bc9_subject_entry_ok "$agents" "$tmp/bc9-agents.subject"; then
    agents_v="ok"
  fi

  # DC1 census: compute actual marker totals over the same scope and compare with the pinned totals.
  local m1_pat m2_pat m3a_pat m3b_pat
  m1_pat="$(printf '\342\237\250')fun"
  m2_pat="$(printf '\\.')step "
  m3a_pat=': (LeanIn\.)?Task\.EAsync'
  m3b_pat=': (LeanIn\.)?Task\.Async'
  local total_m1=0 total_m2=0 total_m3a=0 total_m3b=0 c1 c2 c3 c4 f
  shopt -s nullglob
  local -a scope=(LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh)
  shopt -u nullglob
  for f in "${scope[@]}"; do
    c1="$(grep -c -e "$m1_pat" -- "$f" || true)"
    c2="$(grep -cE -e "$m2_pat" -- "$f" || true)"
    c3="$(grep -cE -e "$m3a_pat" -- "$f" || true)"
    c4="$(grep -cE -e "$m3b_pat" -- "$f" || true)"
    total_m1=$((total_m1 + c1))
    total_m2=$((total_m2 + c2))
    total_m3a=$((total_m3a + c3))
    total_m3b=$((total_m3b + c4))
  done
  local pin_m1 pin_m2 pin_m3a pin_m3b
  pin_m1="$(awk -F'"' '/check_equal "total M1"/ {print $NF}' "$census" | tr -cd '0-9')"
  pin_m2="$(awk -F'"' '/check_equal "total M2"/ {print $NF}' "$census" | tr -cd '0-9')"
  pin_m3a="$(awk -F'"' '/check_equal "total M3a"/ {print $NF}' "$census" | tr -cd '0-9')"
  pin_m3b="$(awk -F'"' '/check_equal "total M3b"/ {print $NF}' "$census" | tr -cd '0-9')"
  [ -n "$pin_m1" ] && [ -n "$pin_m2" ] && [ -n "$pin_m3a" ] && [ -n "$pin_m3b" ] ||
    setup_error "BC9 could not extract the DC1 pinned totals from $census"
  local census_match="no"
  if [ "$pin_m1" = "$total_m1" ] && [ "$pin_m2" = "$total_m2" ] &&
    [ "$pin_m3a" = "$total_m3a" ] && [ "$pin_m3b" = "$total_m3b" ]; then
    census_match="ok"
  fi

  # Interface awaitability table region and the CIG4/DM6/MD7 pins.
  awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
    "$interface" >"$tmp/bc9-interface.region" ||
    setup_error "BC9 could not extract the awaitability table region"
  local actual_rows actual_sha
  actual_rows="$(grep -c '^| ' "$tmp/bc9-interface.region" || true)"
  actual_sha="$(sha256sum "$tmp/bc9-interface.region" | awk '{print $1}')" ||
    setup_error "BC9 could not hash the awaitability table region"
  local cig4_rows cig4_sha dm6_rows dm6_sha md7_rows md7_sha
  cig4_rows="$(grep -E 'if_rows"? -ne ' "$cig4" | grep -oE '[0-9]+' | head -n 1)"
  cig4_sha="$(grep -E 'if_sha" != "' "$cig4" | grep -oE '[0-9a-f]{64}' | head -n 1)"
  dm6_rows="$(grep -E '\[ "\$if_rows" -eq ' "$dm6" | grep -oE '[0-9]+' | head -n 1)"
  dm6_sha="$(grep -E 'if_sha" = ' "$dm6" | grep -oE '[0-9a-f]{64}' | head -n 1)"
  md7_rows="$(grep -E '\[ "\$if_rows" -eq ' "$md7" | grep -oE '[0-9]+' | head -n 1)"
  md7_sha="$(grep -E 'if_sha" = ' "$md7" | grep -oE '[0-9a-f]{64}' | head -n 1)"
  for value in "$cig4_rows" "$cig4_sha" "$dm6_rows" "$dm6_sha" "$md7_rows" "$md7_sha"; do
    [ -n "$value" ] || setup_error "BC9 could not extract a CIG4/DM6/MD7 table pin"
  done
  local cig4_match="no" dm6_match="no" md7_match="no"
  if [ "$cig4_rows" = "$actual_rows" ] && [ "$cig4_sha" = "$actual_sha" ]; then cig4_match="ok"; fi
  if [ "$dm6_rows" = "$actual_rows" ] && [ "$dm6_sha" = "$actual_sha" ]; then dm6_match="ok"; fi
  if [ "$md7_rows" = "$actual_rows" ] && [ "$md7_sha" = "$actual_sha" ]; then md7_match="ok"; fi

  # EL8 design-13 hash and owned-path list.
  local el8_d13 el8_actual_d13 el8_paths=yes
  el8_d13="$(grep -E '^[[:space:]]*d13_base="[0-9a-f]{64}"' "$el8" | grep -oE '[0-9a-f]{64}' | head -n 1)"
  [ -n "$el8_d13" ] || setup_error "BC9 could not extract the EL8 design-13 hash pin"
  el8_actual_d13="$(sha256sum "$design13" | awk '{print $1}')" ||
    setup_error "BC9 could not hash $design13"
  for file in tests/blocking-cancel-contract.md tests/blocking-cancel-contract.sh \
    tests/blocking-cancel-contract.lean; do
    grep -Fq -- "$file" "$el8" || el8_paths=no
  done
  local el8_match="no"
  if [ "$el8_d13" = "$el8_actual_d13" ] && [ "$el8_paths" = yes ]; then el8_match="ok"; fi

  # Prose checks: the contract files and owned doc lines touching the subject. The detector patterns are
  # assembled from split literals so this fixture's own bytes carry none of them.
  local p_home="/ho""me/" p_tmp="/tm""p/"
  local forbidden_paths="$p_home|$p_tmp"
  local forbidden_process="plann""er|cod""er|revi""ewer|condu""ctor|plann""er-owned|plann""er-authored|contract rec""ord|criteria ledg""er|journal ent""ry|run pa""th|decision rec""ord|contract run""ner|subag""ent|feature-lea""d|retrospect""ion"
  local -a prose_files=(tests/blocking-cancel-contract.md tests/blocking-cancel-contract.sh
    tests/blocking-cancel-contract.lean)
  local process_free="ok" local_path_free="ok"
  for f in "$interface" "$guide" "$design06" "$design13" "$decisions" "$readme" "$agents"; do
    if grep -Ein -- "$forbidden_paths" "$f" | grep -Eqi 'BlockingToken|blocking-cancel|#311'; then
      local_path_free="no"
    fi
  done
  for f in "${prose_files[@]}"; do
    if [ -r "$f" ] && grep -Eq -- "$forbidden_paths" "$f"; then local_path_free="no"; fi
  done
  for f in "${prose_files[@]}" "$interface" "$guide" "$design06" "$design13" "$decisions" "$readme" "$agents"; do
    [ -r "$f" ] || continue
    if grep -Eqi -- "$forbidden_process" "$f"; then
      if [ "$f" = "$interface" ] || [ "$f" = "$guide" ] || [ "$f" = "$design06" ] ||
        [ "$f" = "$design13" ] || [ "$f" = "$decisions" ] || [ "$f" = "$readme" ] || [ "$f" = "$agents" ]; then
        # Only the subject-touching lines in owned docs are in scope.
        if grep -Ein -- "$forbidden_process" "$f" | grep -Eqi 'BlockingToken|blocking-cancel|#311'; then
          process_free="no"
        fi
      else
        process_free="no"
      fi
    fi
  done
  [ "$process_free" = ok ] || process_free="no"
  [ "$local_path_free" = ok ] || local_path_free="no"
  local process_free_field="$process_free" local_path_free_field="$local_path_free"

  # Detector self-controls: affirmative and near-miss on the row detector and the subject-block note detector.
  printf '| `LeanIn.Runtime.BlockingToken.new` | task-op | synthetic row |\n' >"$tmp/bc9-row.valid"
  cat >"$tmp/bc9-note-subject" <<'NOTE'
BlockingToken is a cooperative blocking cancellation token. Ownership and lifetime are the caller's.
Settlement is first-wins and persisted. watch and unwatch are one-shot. Advisory task cancellation requests
the interrupt. FUSE INTERRUPT/EAGAIN single-reply linearization. No preemption; checkpoints; unbounded
shutdownAndWait.
NOTE
  cat >"$tmp/bc9-note-generic" <<'NOTE'
Ownership and lifetime are the caller's. Settlement is first-wins and persisted. watch and unwatch are
one-shot. Advisory task cancellation requests the interrupt. FUSE INTERRUPT/EAGAIN single-reply linearization.
No preemption; checkpoints; unbounded shutdownAndWait.
NOTE
  local affirmative_v="no" near_miss_v="accepted"
  if doc_row_present "$tmp/bc9-row.valid" LeanIn.Runtime.BlockingToken.new &&
    bc9_interface_note_ok "$tmp/bc9-note-subject" "$tmp/bc9-note-subject.region"; then
    affirmative_v="ok"
  fi
  if ! doc_row_present "$tmp/bc9-row.valid" LeanIn.Runtime.BlockingToken.absent &&
    ! bc9_interface_note_ok "$tmp/bc9-note-generic" "$tmp/bc9-note-generic.region"; then
    near_miss_v="rejected"
  fi

  local line="record:blockingcancel|case=BC9|interfaceRows=${interface_rows}|interfacePresent=${interface_present}|guideLifecycle=${guide_lifecycle}|guideOwnership=${guide_ownership}|guideSettlement=${guide_settlement}|guideLimits=${guide_limits}|guideFuse=${guide_fuse}|design06=${design06_v}|design13=${design13_v}|decisionsD13Note=${decisions_note}|d42Last=${d42_last}|readme=${readme_v}|agents=${agents_v}|censusMatch=${census_match}|cig4Match=${cig4_match}|dm6Match=${dm6_match}|md7Match=${md7_match}|el8Match=${el8_match}|processFree=${process_free_field}|localPathFree=${local_path_free_field}|affirmative=${affirmative_v}|nearMiss=${near_miss_v}"
  local prefix="record:blockingcancel|case=BC9|"
  prefix_matches "$line" "$prefix" || setup_error "BC9 record does not carry its prefix"
  local body="${line#"$prefix"}"
  record_is "$body" "${bc9_fields[@]}" ||
    setup_error "BC9 record fields are absent, repeated, extra, reordered, or empty" "record=[$body]"
  validate_record_body "$body" || setup_error "BC9 record value is malformed" "record=[$body]"
  reject_near_misses "$line" "$body" "$prefix" "${bc9_fields[@]}" >/dev/null ||
    setup_error "BC9 near-miss record controls failed"
  printf '%s\n' "$line"
  assert_expected "$body" "${expected_bc9#"$prefix"}"
  printf 'BC9: documentation and pin controls hold\n' >&2
}

if [ "$scenario" = BC9 ]; then
  run_bc9
fi

if [ "$scenario" = BC1 ]; then
  run_bc_scenario bc1_fields expected_bc1
elif [ "$scenario" = BC2 ]; then
  run_bc_scenario bc2_fields expected_bc2
elif [ "$scenario" = BC3 ]; then
  run_bc_scenario bc3_fields expected_bc3
elif [ "$scenario" = BC4 ]; then
  run_bc_scenario bc4_fields expected_bc4
elif [ "$scenario" = BC5 ]; then
  run_bc_scenario bc5_fields expected_bc5
elif [ "$scenario" = BC6 ]; then
  run_bc_scenario bc6_fields expected_bc6
elif [ "$scenario" = BC7 ]; then
  run_bc_scenario bc7_fields expected_bc7
elif [ "$scenario" = BC8 ]; then
  run_bc_scenario bc8_fields expected_bc8
fi

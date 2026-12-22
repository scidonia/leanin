#!/usr/bin/env bash
#
# Bounded stream-job queue contract. See tests/stream-job-queue-contract.md.
#
#   nix develop -c bash tests/stream-job-queue-contract.sh PARSER
#   nix develop -c bash tests/stream-job-queue-contract.sh SJ1
#   nix develop -c bash tests/stream-job-queue-contract.sh SJ2
#   nix develop -c bash tests/stream-job-queue-contract.sh SJ3
#   nix develop -c bash tests/stream-job-queue-contract.sh SJ4
#   nix develop -c bash tests/stream-job-queue-contract.sh SJ5
#   nix develop -c bash tests/stream-job-queue-contract.sh SJ6
#   nix develop -c bash tests/stream-job-queue-contract.sh SJ7
#   nix develop -c bash tests/stream-job-queue-contract.sh BASE
#   nix develop -c bash tests/stream-job-queue-contract.sh MEASURE
#
# SJ1..SJ7 build the LeanIn static library, the native archives (including libstream_job.a before
# liblane_handoff_common.a) and the core static export, compile the standalone driver in
# tests/stream-job-queue-contract.lean from stdin with `lake env lean --stdin -c` into a temporary directory,
# link it there with `lake env leanc` against the explicit archive list plus temporary test-only probe and
# measurement wrapper objects, and run the selected scenario under a watchdog. SJ7 runs its no-stop owner
# park/wake arm and its same-run public Task.Join/Task.Cancel positive-control arm in fresh processes under
# callgrind and asserts the deterministic function-call counts beside the public record. BASE observes the intended public
# surface on the tree selected by LEANIN_ROOT (defaulting to the repository root containing this fixture) with a
# compile probe, an exact word-bounded declaration search, and same-run controls on both detectors; it does not
# use the driver. MEASURE prints paired observation records only; it asserts no threshold or ratio.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds, BASE's absence and controls hold, MEASURE printed
#      every paired record, or PARSER self-tests passed
#   1  the selected scenario's own Then failed from the record's named fields, or BASE observed the intended
#      surface present
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing record
#      or field, malformed record or field value, failed parser or detector control, missing measurement tool,
#      setup failure, or watchdog

set -uo pipefail
export LC_ALL=C

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || {
  printf 'stream-job-contract: SETUP ERROR: cannot locate the fixture directory\n' >&2
  exit 2
}
repo_root="$(cd "$script_dir/.." && pwd)" || {
  printf 'stream-job-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}

readonly scenario="${1:-}"
readonly run_watchdog="${LEANIN_STREAM_JOB_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_STREAM_JOB_BUILD_WATCHDOG:-1800}"

case "$scenario" in
SJ1 | SJ2 | SJ3 | SJ4 | SJ5 | SJ6 | SJ7 | BASE | PARSER | MEASURE) ;;
*)
  printf 'stream-job-contract: SETUP ERROR: usage: %s SJ1|SJ2|SJ3|SJ4|SJ5|SJ6|SJ7|BASE|PARSER|MEASURE\n' "$0" >&2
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
  printf 'stream-job-contract: SETUP ERROR: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

# --- record grammar and parsers ---------------------------------------------------------------------

readonly -a sj1_fields=(capacityAcceptedA capacityAcceptedB fullRefusedC refusedPayloadReadable
  takeFirstOrder takeFirstCount takeFirstMaxRespected fullWhileInFlight parkedBeforeSettle
  settleOneRemaining producerOutcome producerContinuationCount takeRestOrder takeRestCount
  settleTwoRemaining emptyAfterDrain postCloseTake postCloseTryPush settleClampRemaining)

readonly -a sj2_fields=(attachMissingRefused attachDuplicateRefused ownerAttach ownerWakeParked
  secondWaiterOutcome secondWaiterContinuationCount producerOutcome ownerWakePushes ownerWakeReady
  ownerContinuationCount noWaiterPushOutcome noWaiterWakeDelta drainedOrder freshAwaitParked
  ownerLanePushOutcome freshAwaitReady freshAwaitContinuationCount refusedRouteWakeAttempts
  refusedRouteFallbackCalls refusedRouteContinuations foreignNoWaiterOutcome foreignNoWaiterWakePushes)

readonly -a sj3_fields=(closePostTryPush closeParkedProducerOutcome closeParkedProducerContinuationCount
  closeOwnerWhileQueued closeTakeOrder closeTakeCount closeOwnerAfterDrain closeIdempotentTake
  closeParkedOwnerOutcome closeParkedOwnerContinuationCount closedThenCancelOwnerBefore
  closedThenCancelTake closedThenCancelOwner closedThenCancelProducerContinuationCount
  closedThenCancelCloseIdempotentTake closedThenCancelSettleRemaining cancelProducerOutcome
  cancelProducerContinuationCount cancelOwnerOutcome cancelOwnerContinuationCount
  cancelInflightReadable cancelInflightSettleRemaining cancelTakeClosed cancelRepeatProducerDelta
  cancelRepeatOwnerDelta cancelRepeatRouteItems cancelRepeatOwnerSinkItems closeAfterCancelNoop
  postCancelTryPush postCancelPush postCancelPushContinuationCount postCancelAwait
  postCancelAwaitContinuationCount)

readonly -a sj4_fields=(canceledParkedBefore canceledProducerDeliveries canceledProducerContinuationCount
  canceledTakeOrder canceledSettleRemaining ownerTokenAwait ownerTokenContinuationCount
  ownerTokenWakePushes ownerTokenPostPush producerTokenOutcome producerTokenContinuationCount
  producerTokenTakeOrder settleBeforeParkOutcome settleBeforeParkContinuationCount
  settleBeforeParkOrder parkThenSettleProducerOutcome parkThenSettleContinuationCount
  parkThenSettleWakeItems pushWinsOutcome pushWinsOrder pushWinsAfterClose closeWinsTryPush
  closeWinsPush closeWinsPushContinuationCount closeWinsTake repeatedCloseOutcome
  repeatedCloseOwnerContinuationCount repeatedCloseExtraRouteItems repeatedCancelOwnerContinuationCount
  repeatedCancelExtraWakeItems ownerStopParked ownerStopOutcome ownerStopContinuationCount)

readonly -a sj5_fields=(capacityZeroTypedRefusal capacityOverflowTypedRefusal busyPushOutcome
  busyPushContinuationCount busyNoDeliveryItems firstProducerOutcome firstProducerContinuationCount
  busyTakeOrder missingOwnerRefused duplicateOwnerRefused mailboxSubmit mailboxFull mailboxTakeOrder
  mailboxPostCancel channelSend channelRecv channelClosedSend channelClosedRecv poolRan mpscOfferA
  mpscOfferB mpscTakeOrder)

readonly -a sj6_fields=(borrowedAcceptedOutcome borrowedRcBefore borrowedRcAfter finalizedAfterAccepted
  borrowedRefusedOutcome refusedRcBefore refusedRcAfter finalizedAfterRefused borrowedTakeTags
  finalizedAfterTake stressCount stressFifoExactOnce stressMaxOutstanding stressCapRespected
  stressInflightFinal stressFinalized foreignParked foreignProducerOutcome
  foreignProducerContinuationCount foreignFirstOrder foreignSecondOrder foreignFinalized
  cancelBeforeDrop cancelAfterCancel cancelRepeatDelta cancelFinalizerDelta destroyBeforeDrop
  destroyAfterDestroy destroyFinalizerDelta)

readonly -a sj7_public_fields=(ownerAttach ownerPushOutcome ownerWakeParked ownerWakePushes
  ownerWakeReady ownerContinuationCount fallbackCalls noWaiterPushOutcome noWaiterWakeDelta)

readonly -a sj7_fields=(ownerAttach ownerPushOutcome ownerWakeParked ownerWakePushes
  ownerWakeReady ownerContinuationCount fallbackCalls noWaiterPushOutcome noWaiterWakeDelta
  joinNew joinOnReady joinResolveFirst cancelWatch
  controlJoinNew controlJoinOnReady controlJoinResolveFirst controlCancelWatch)

readonly -a measure_driver_fields=(arm iterations items producerWakeRetries ownerWakePushes
  fallbackCalls allocs pthreadLocks done)

readonly -a measure_final_fields=(arm iterations items instructions allocs syscalls pthreadLocks
  producerWakeRetries ownerWakePushes fallbackCalls commit dirty command host load levels limits)

readonly -a base_fields=(compileAbsent sourceAbsent controlCompile controlSource)

readonly expected_sj1='record:streamjob|case=SJ1|capacityAcceptedA=pushed|capacityAcceptedB=pushed|fullRefusedC=full|refusedPayloadReadable=yes|takeFirstOrder=a|takeFirstCount=1|takeFirstMaxRespected=yes|fullWhileInFlight=full|parkedBeforeSettle=yes|settleOneRemaining=0|producerOutcome=pushed|producerContinuationCount=1|takeRestOrder=b,c|takeRestCount=2|settleTwoRemaining=0|emptyAfterDrain=empty|postCloseTake=closed|postCloseTryPush=closed|settleClampRemaining=0'

readonly expected_sj2='record:streamjob|case=SJ2|attachMissingRefused=yes|attachDuplicateRefused=yes|ownerAttach=yes|ownerWakeParked=yes|secondWaiterOutcome=busy|secondWaiterContinuationCount=1|producerOutcome=pushed|ownerWakePushes=1|ownerWakeReady=work|ownerContinuationCount=1|noWaiterPushOutcome=pushed|noWaiterWakeDelta=0|drainedOrder=p,p2|freshAwaitParked=yes|ownerLanePushOutcome=pushed|freshAwaitReady=work|freshAwaitContinuationCount=1|refusedRouteWakeAttempts=1|refusedRouteFallbackCalls=0|refusedRouteContinuations=0|foreignNoWaiterOutcome=pushed|foreignNoWaiterWakePushes=0'

readonly expected_sj3='record:streamjob|case=SJ3|closePostTryPush=closed|closeParkedProducerOutcome=closed|closeParkedProducerContinuationCount=1|closeOwnerWhileQueued=work|closeTakeOrder=a,b|closeTakeCount=2|closeOwnerAfterDrain=sealed|closeIdempotentTake=closed|closeParkedOwnerOutcome=sealed|closeParkedOwnerContinuationCount=1|closedThenCancelOwnerBefore=work|closedThenCancelTake=closed|closedThenCancelOwner=closed|closedThenCancelProducerContinuationCount=1|closedThenCancelCloseIdempotentTake=closed|closedThenCancelSettleRemaining=0|cancelProducerOutcome=closed|cancelProducerContinuationCount=1|cancelOwnerOutcome=closed|cancelOwnerContinuationCount=1|cancelInflightReadable=yes|cancelInflightSettleRemaining=0|cancelTakeClosed=closed|cancelRepeatProducerDelta=0|cancelRepeatOwnerDelta=0|cancelRepeatRouteItems=0|cancelRepeatOwnerSinkItems=0|closeAfterCancelNoop=yes|postCancelTryPush=closed|postCancelPush=closed|postCancelPushContinuationCount=1|postCancelAwait=closed|postCancelAwaitContinuationCount=1'

readonly expected_sj4='record:streamjob|case=SJ4|canceledParkedBefore=yes|canceledProducerDeliveries=0|canceledProducerContinuationCount=0|canceledTakeOrder=a|canceledSettleRemaining=0|ownerTokenAwait=closed|ownerTokenContinuationCount=1|ownerTokenWakePushes=0|ownerTokenPostPush=pushed|producerTokenOutcome=closed|producerTokenContinuationCount=1|producerTokenTakeOrder=a|settleBeforeParkOutcome=pushed|settleBeforeParkContinuationCount=1|settleBeforeParkOrder=b|parkThenSettleProducerOutcome=pushed|parkThenSettleContinuationCount=1|parkThenSettleWakeItems=1|pushWinsOutcome=pushed|pushWinsOrder=x|pushWinsAfterClose=closed|closeWinsTryPush=closed|closeWinsPush=closed|closeWinsPushContinuationCount=1|closeWinsTake=closed|repeatedCloseOutcome=sealed|repeatedCloseOwnerContinuationCount=1|repeatedCloseExtraRouteItems=0|repeatedCancelOwnerContinuationCount=1|repeatedCancelExtraWakeItems=0|ownerStopParked=yes|ownerStopOutcome=closed|ownerStopContinuationCount=1'

readonly expected_sj5='record:streamjob|case=SJ5|capacityZeroTypedRefusal=yes|capacityOverflowTypedRefusal=yes|busyPushOutcome=busy|busyPushContinuationCount=1|busyNoDeliveryItems=0|firstProducerOutcome=pushed|firstProducerContinuationCount=1|busyTakeOrder=b|missingOwnerRefused=yes|duplicateOwnerRefused=yes|mailboxSubmit=submitted|mailboxFull=full|mailboxTakeOrder=a|mailboxPostCancel=closed|channelSend=sent|channelRecv=a|channelClosedSend=closed|channelClosedRecv=closed|poolRan=yes|mpscOfferA=accepted|mpscOfferB=full|mpscTakeOrder=a'

readonly expected_sj6='record:streamjob|case=SJ6|borrowedAcceptedOutcome=pushed|borrowedRcBefore=1|borrowedRcAfter=2|finalizedAfterAccepted=0|borrowedRefusedOutcome=full|refusedRcBefore=1|refusedRcAfter=1|finalizedAfterRefused=1|borrowedTakeTags=0|finalizedAfterTake=2|stressCount=32|stressFifoExactOnce=yes|stressMaxOutstanding=4|stressCapRespected=yes|stressInflightFinal=0|stressFinalized=32|foreignParked=yes|foreignProducerOutcome=pushed|foreignProducerContinuationCount=1|foreignFirstOrder=0,1,2,3|foreignSecondOrder=4|foreignFinalized=5|cancelBeforeDrop=0|cancelAfterCancel=4|cancelRepeatDelta=0|cancelFinalizerDelta=0|destroyBeforeDrop=0|destroyAfterDestroy=2|destroyFinalizerDelta=0'

readonly expected_sj7='record:streamjob|case=SJ7|ownerAttach=yes|ownerPushOutcome=pushed|ownerWakeParked=yes|ownerWakePushes=1|ownerWakeReady=work|ownerContinuationCount=1|fallbackCalls=0|noWaiterPushOutcome=pushed|noWaiterWakeDelta=0|joinNew=0|joinOnReady=0|joinResolveFirst=0|cancelWatch=1'

readonly sj7_canonical='record:streamjob|case=SJ7|ownerAttach=yes|ownerPushOutcome=pushed|ownerWakeParked=yes|ownerWakePushes=1|ownerWakeReady=work|ownerContinuationCount=1|fallbackCalls=0|noWaiterPushOutcome=pushed|noWaiterWakeDelta=0|joinNew=0|joinOnReady=0|joinResolveFirst=0|cancelWatch=1|controlJoinNew=1|controlJoinOnReady=1|controlJoinResolveFirst=1|controlCancelWatch=2'

readonly measure_canonical='record:streamjobmeasure|arm=streamjob-nopark|iterations=64|items=64|instructions=100000|allocs=40|syscalls=12|pthreadLocks=8|producerWakeRetries=0|ownerWakePushes=0|fallbackCalls=0|commit=edc92e5d20eb927b45a1247c6b07ac4ce715be4e|dirty=no|command=nix_develop_-c_bash_tests/stream-job-queue-contract.sh_MEASURE|host=testhost|load=0.00,0.01,0.05|levels=Ir=callgrind;allocs=wrap;syscalls=strace;locks=wrap|limits=no_threshold_no_ratio;process_lifetime_includes_harness'

readonly measure_driver_canonical='record:streamjobmeasure|arm=streamjob-nopark|iterations=64|items=64|producerWakeRetries=0|ownerWakePushes=0|fallbackCalls=0|allocs=40|pthreadLocks=8|done=1'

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

validate_value() {
  local key="$1" val="$2"
  is_safe "$val" || return 1
  case "$key" in
  attachMissingRefused | attachDuplicateRefused | ownerAttach | ownerWakeParked | \
    refusedPayloadReadable | takeFirstMaxRespected | parkedBeforeSettle | freshAwaitParked | \
    closeAfterCancelNoop | cancelInflightReadable | canceledParkedBefore | ownerStopParked | \
    capacityZeroTypedRefusal | capacityOverflowTypedRefusal | missingOwnerRefused | \
    duplicateOwnerRefused | poolRan | stressFifoExactOnce | stressCapRespected | foreignParked | \
    compileAbsent | sourceAbsent)
    case "$val" in yes | no) return 0 ;; *) return 1 ;; esac
    ;;
  capacityAcceptedA | capacityAcceptedB | fullRefusedC | fullWhileInFlight | producerOutcome | \
    ownerPushOutcome | postCloseTryPush | closePostTryPush | closeParkedProducerOutcome | \
    noWaiterPushOutcome | \
    ownerLanePushOutcome | cancelProducerOutcome | postCancelTryPush | postCancelPush | \
    busyPushOutcome | firstProducerOutcome | closeWinsTryPush | closeWinsPush | \
    ownerTokenPostPush | producerTokenOutcome | settleBeforeParkOutcome | \
    parkThenSettleProducerOutcome | pushWinsOutcome | pushWinsAfterClose | foreignProducerOutcome | \
    foreignNoWaiterOutcome | borrowedAcceptedOutcome | borrowedRefusedOutcome)
    case "$val" in pushed | full | closed | busy) return 0 ;; *) return 1 ;; esac
    ;;
  ownerWakeReady | secondWaiterOutcome | freshAwaitReady | closeOwnerWhileQueued | \
    closeOwnerAfterDrain | closeParkedOwnerOutcome | closedThenCancelOwnerBefore | \
    closedThenCancelOwner | cancelOwnerOutcome | closeOwnerWhileQueued | postCancelAwait | \
    ownerTokenAwait | ownerStopOutcome | repeatedCloseOutcome)
    case "$val" in work | sealed | closed | busy) return 0 ;; *) return 1 ;; esac
    ;;
  emptyAfterDrain | postCloseTake | closeIdempotentTake | closedThenCancelTake | \
    closedThenCancelCloseIdempotentTake | cancelTakeClosed | closeWinsTake)
    case "$val" in batch | empty | closed) return 0 ;; *) return 1 ;; esac
    ;;
  mailboxSubmit | mailboxFull | mailboxPostCancel)
    case "$val" in submitted | full | closed) return 0 ;; *) return 1 ;; esac
    ;;
  channelSend | channelClosedSend)
    case "$val" in sent | full | closed) return 0 ;; *) return 1 ;; esac
    ;;
  mpscOfferA | mpscOfferB)
    case "$val" in accepted | full | closed) return 0 ;; *) return 1 ;; esac
    ;;
  controlCompile)
    case "$val" in resolved | refused) return 0 ;; *) return 1 ;; esac
    ;;
  controlSource)
    case "$val" in present | absent) return 0 ;; *) return 1 ;; esac
    ;;
  dirty)
    case "$val" in yes | no) return 0 ;; *) return 1 ;; esac
    ;;
  channelRecv | channelClosedRecv | borrowedTakeTags | takeFirstOrder | takeRestOrder | \
    drainedOrder | closeTakeOrder | canceledTakeOrder | producerTokenTakeOrder | \
    settleBeforeParkOrder | pushWinsOrder | busyTakeOrder | mailboxTakeOrder | mpscTakeOrder | \
    foreignFirstOrder | foreignSecondOrder | arm | commit | command | host | load | levels | limits)
    return 0
    ;;
  takeFirstCount | settleOneRemaining | producerContinuationCount | takeRestCount | \
    settleTwoRemaining | settleClampRemaining | secondWaiterContinuationCount | ownerWakePushes | \
    ownerContinuationCount | noWaiterWakeDelta | freshAwaitContinuationCount | \
    refusedRouteWakeAttempts | refusedRouteFallbackCalls | refusedRouteContinuations | \
    foreignNoWaiterWakePushes | closeParkedProducerContinuationCount | closeTakeCount | \
    closeParkedOwnerContinuationCount | closedThenCancelProducerContinuationCount | \
    closedThenCancelSettleRemaining | cancelProducerContinuationCount | cancelOwnerContinuationCount | \
    cancelInflightSettleRemaining | cancelRepeatProducerDelta | cancelRepeatOwnerDelta | \
    cancelRepeatRouteItems | cancelRepeatOwnerSinkItems | postCancelPushContinuationCount | \
    postCancelAwaitContinuationCount | canceledProducerDeliveries | canceledProducerContinuationCount | \
    canceledSettleRemaining | ownerTokenContinuationCount | ownerTokenWakePushes | \
    producerTokenContinuationCount | settleBeforeParkContinuationCount | \
    parkThenSettleContinuationCount | parkThenSettleWakeItems | closeWinsPushContinuationCount | \
    repeatedCloseOwnerContinuationCount | repeatedCloseExtraRouteItems | \
    repeatedCancelOwnerContinuationCount | repeatedCancelExtraWakeItems | \
    ownerStopContinuationCount | busyPushContinuationCount | busyNoDeliveryItems | \
    firstProducerContinuationCount | borrowedRcBefore | borrowedRcAfter | finalizedAfterAccepted | \
    refusedRcBefore | refusedRcAfter | finalizedAfterRefused | finalizedAfterTake | stressCount | \
    stressMaxOutstanding | stressInflightFinal | stressFinalized | foreignProducerContinuationCount | \
    foreignFinalized | cancelBeforeDrop | cancelAfterCancel | cancelRepeatDelta | \
    cancelFinalizerDelta | destroyBeforeDrop | destroyAfterDestroy | destroyFinalizerDelta | \
    joinNew | joinOnReady | joinResolveFirst | cancelWatch | controlJoinNew | \
    controlJoinOnReady | controlJoinResolveFirst | controlCancelWatch | \
    iterations | items | instructions | allocs | syscalls | pthreadLocks | producerWakeRetries | \
    fallbackCalls | done)
    is_nat "$val"
    return $?
    ;;
  *) return 1 ;;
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
  local rec="$1"
  shift
  local -a keys=("$@")
  local -a toks=()
  mapfile -t toks < <(tokens "$rec")
  local n="${#toks[@]}" i bad
  [ "$n" -ge 2 ] || setup_error "parser control: record has fewer than two fields" "record=[$rec]"
  bad="${toks[1]}|${toks[0]}"
  for ((i = 2; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a reordered record" "record=[$bad]"
  fi
  bad="$rec|${toks[0]}"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a repeated field" "record=[$bad]"
  fi
  bad="${toks[0]}"
  for ((i = 1; i < n - 1; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a missing field" "record=[$bad]"
  fi
  local first_key="${toks[0]%%=*}"
  bad="${first_key}="
  for ((i = 1; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an empty field value" "record=[$bad]"
  fi
  bad="$rec|extra=1"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an extra field" "record=[$bad]"
  fi
  bad="$rec|"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a trailing pipe" "record=[$bad]"
  fi
  if field a "a=1|a=2" >/dev/null 2>&1; then
    setup_error "parser control: field accepted a repeated key"
  fi
  if field a "a=" >/dev/null 2>&1; then
    setup_error "parser control: field accepted an empty value"
  fi
  if field b "a=1" >/dev/null 2>&1; then
    setup_error "parser control: field accepted an absent key"
  fi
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

self_test_parser() {
  local canonical="$1" prefix="$2"
  shift 2
  local -a keys=("$@")
  case "$canonical" in
  "$prefix"?*) ;;
  *) setup_error "parser self-test: canonical record does not carry its prefix" "record=[$canonical]" ;;
  esac
  local body="${canonical#"$prefix"}"
  record_is "$body" "${keys[@]}" ||
    setup_error "parser self-test: canonical record was rejected" "record=[$canonical]"
  validate_record_body "$body" || setup_error "parser self-test: canonical record has a malformed value" "record=[$canonical]"
  record_values_match "$body" "$body" ||
    setup_error "parser self-test: the value comparator rejected the canonical record"
  reject_near_misses "$body" "${keys[@]}"
  local first_key="${keys[0]}" mutated
  mutated="$body|sentinel=1"
  if record_values_match "$body" "$mutated"; then
    setup_error "parser self-test: the value comparator accepted an extra expected field"
  fi
  local first_tok="${body%%|*}"
  local rest="${body#*|}"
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
  if ! validate_value ownerWakeParked yes || ! validate_value ownerWakeParked no ||
    validate_value ownerWakeParked maybe; then
    setup_error "parser self-test: the boolean validator failed its positive or negative control"
  fi
  if ! validate_value producerOutcome pushed || ! validate_value producerOutcome busy ||
    validate_value producerOutcome pending; then
    setup_error "parser self-test: the push-outcome validator failed its positive or negative control"
  fi
  if ! validate_value ownerWakeReady work || ! validate_value ownerWakeReady sealed ||
    validate_value ownerWakeReady open; then
    setup_error "parser self-test: the owner-ready validator failed its positive or negative control"
  fi
  if ! validate_value closeWinsTake closed || ! validate_value closeWinsTake batch ||
    validate_value closeWinsTake pending; then
    setup_error "parser self-test: the batch-tag validator failed its positive or negative control"
  fi
  if ! validate_value takeFirstCount 0 || validate_value takeFirstCount x ||
    validate_value takeFirstCount -1; then
    setup_error "parser self-test: the decimal validator failed its positive or negative control"
  fi
  if ! validate_value levels 'a=1;b=2' || validate_value levels 'a 1' ||
    validate_value levels 'a|b'; then
    setup_error "parser self-test: the free-value validator failed its positive or negative control"
  fi
}

self_test_all() {
  self_test_parser "$expected_sj1" 'record:streamjob|case=SJ1|' "${sj1_fields[@]}"
  self_test_parser "$expected_sj2" 'record:streamjob|case=SJ2|' "${sj2_fields[@]}"
  self_test_parser "$expected_sj3" 'record:streamjob|case=SJ3|' "${sj3_fields[@]}"
  self_test_parser "$expected_sj4" 'record:streamjob|case=SJ4|' "${sj4_fields[@]}"
  self_test_parser "$expected_sj5" 'record:streamjob|case=SJ5|' "${sj5_fields[@]}"
  self_test_parser "$expected_sj6" 'record:streamjob|case=SJ6|' "${sj6_fields[@]}"
  self_test_parser "$sj7_canonical" 'record:streamjob|case=SJ7|' "${sj7_fields[@]}"
  self_test_parser "$measure_canonical" 'record:streamjobmeasure|' "${measure_final_fields[@]}"
  self_test_parser "$measure_driver_canonical" 'record:streamjobmeasure|' "${measure_driver_fields[@]}"
  self_test_parser 'record:streamjobbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|controlCompile=resolved|controlSource=present' \
    'record:streamjobbase|case=BASE|' "${base_fields[@]}"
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

assert_at_least() {
  local rec="$1" key="$2" min="$3" got
  got="$(field "$key" "$rec")" ||
    setup_error "${scenario}: field ${key} is missing or repeated after shape validation" "record=[$rec]"
  is_nat "$got" ||
    setup_error "${scenario}: field ${key} is not a decimal count" "record=[$rec]"
  [ "$got" -ge "$min" ] ||
    then_failed "${key}=${got}, expected >= ${min}" "record=[$rec]"
}

if [ "$scenario" = PARSER ]; then
  self_test_all
  printf '%s: PARSER canonical records accepted and near misses rejected\n' "$scenario" >&2
  exit 0
fi

# --- temporary native probe and measurement wrapper -----------------------------------------------

readonly probe_c="$tmp/StreamJobProbe.c"
readonly measure_c="$tmp/StreamJobMeasure.c"

cat >"$probe_c" <<'PROBE'
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct { uint64_t tag; } sj_probe_t;

static _Atomic(uint64_t) g_sj_probe_finalizers;
static lean_external_class *g_sj_probe_class;
static pthread_once_t g_sj_probe_once = PTHREAD_ONCE_INIT;

static void sj_probe_finalize(void *data) {
  atomic_fetch_add_explicit(&g_sj_probe_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void sj_probe_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_sj_probe_class(void) {
  g_sj_probe_class = lean_register_external_class(sj_probe_finalize, sj_probe_foreach);
}

LEAN_EXPORT lean_object *sj_probe_new(uint64_t tag) {
  pthread_once(&g_sj_probe_once, init_sj_probe_class);
  sj_probe_t *payload = (sj_probe_t *)malloc(sizeof(sj_probe_t));
  if (payload == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "stream-job-contract: the probe payload could not be allocated")));
  payload->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_sj_probe_class, payload));
}

LEAN_EXPORT uint64_t sj_probe_tag(b_lean_obj_arg payload) {
  return ((sj_probe_t *)lean_get_external_data(payload))->tag;
}

LEAN_EXPORT uint64_t sj_probe_rc(b_lean_obj_arg payload) {
  int rc = lean_internal_get_rc(payload);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

LEAN_EXPORT uint64_t sj_probe_finalized(void) {
  return atomic_load_explicit(&g_sj_probe_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *sj_probe_reset(void) {
  atomic_store_explicit(&g_sj_probe_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}
PROBE

cat >"$measure_c" <<'MEASURE'
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

static _Atomic(uint64_t) g_sjmeasure_allocs;
static _Atomic(uint64_t) g_sjmeasure_locks;

void *__real_malloc(size_t size);
void *__wrap_malloc(size_t size) {
  atomic_fetch_add_explicit(&g_sjmeasure_allocs, 1, memory_order_relaxed);
  return __real_malloc(size);
}

void *__real_calloc(size_t count, size_t size);
void *__wrap_calloc(size_t count, size_t size) {
  atomic_fetch_add_explicit(&g_sjmeasure_allocs, 1, memory_order_relaxed);
  return __real_calloc(count, size);
}

void *__real_realloc(void *ptr, size_t size);
void *__wrap_realloc(void *ptr, size_t size) {
  atomic_fetch_add_explicit(&g_sjmeasure_allocs, 1, memory_order_relaxed);
  return __real_realloc(ptr, size);
}

int __real_pthread_mutex_lock(pthread_mutex_t *mutex);
int __wrap_pthread_mutex_lock(pthread_mutex_t *mutex) {
  atomic_fetch_add_explicit(&g_sjmeasure_locks, 1, memory_order_relaxed);
  return __real_pthread_mutex_lock(mutex);
}

LEAN_EXPORT lean_object *sjmeasure_reset(void) {
  atomic_store_explicit(&g_sjmeasure_allocs, 0, memory_order_relaxed);
  atomic_store_explicit(&g_sjmeasure_locks, 0, memory_order_relaxed);
  return lean_box(0);
}

LEAN_EXPORT uint64_t sjmeasure_allocs(void) {
  return atomic_load_explicit(&g_sjmeasure_allocs, memory_order_relaxed);
}

LEAN_EXPORT uint64_t sjmeasure_locks(void) {
  return atomic_load_explicit(&g_sjmeasure_locks, memory_order_relaxed);
}
MEASURE

# --- driver build ----------------------------------------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc
    lane_handoff_spsc stream_job sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f tests/stream-job-queue-contract.lean ] ||
    setup_error "tests/stream-job-queue-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/streamJobContract.c" \
    <tests/stream-job-queue-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the stream-job contract driver did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/streamJobContract.c" ] ||
    setup_error "the stream-job contract driver produced no C output"
  command -v "${CC:-cc}" >/dev/null 2>&1 || setup_error "C compiler is absent"
  local lean_include
  lean_include="$(lean --print-prefix)/include"
  bounded_build "${CC:-cc}" -c -O2 -I"$lean_include" -o "$tmp/streamJobProbe.o" "$probe_c" \
    >"$tmp/probe-build.log" 2>&1 ||
    setup_error "the temporary native probe object did not compile" "$(tail -n 30 "$tmp/probe-build.log")"
  bounded_build "${CC:-cc}" -c -O2 -I"$lean_include" -o "$tmp/streamJobMeasure.o" "$measure_c" \
    >"$tmp/measure-build.log" 2>&1 ||
    setup_error "the temporary measurement wrapper object did not compile" "$(tail -n 30 "$tmp/measure-build.log")"
  [ -s "$tmp/streamJobProbe.o" ] || setup_error "the temporary native probe produced no object"
  [ -s "$tmp/streamJobMeasure.o" ] || setup_error "the temporary measurement wrapper produced no object"
  local -a archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    .lake/build/lib/liblane_handoff_spsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    .lake/build/lib/libstream_job.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${archives[@]}"; do
    [ -f "$archive" ] ||
      setup_error "missing link archive: $archive" "run: lake build ${targets[*]}"
  done
  bounded_build lake env leanc -o "$tmp/streamJobContract" "$tmp/streamJobContract.c" \
    "$tmp/streamJobProbe.o" "$tmp/streamJobMeasure.o" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    -Wl,--wrap=malloc -Wl,--wrap=calloc -Wl,--wrap=realloc -Wl,--wrap=pthread_mutex_lock \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the stream-job contract driver did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/streamJobContract" ] ||
    setup_error "the stream-job contract driver executable was not produced"
  driver_built=1
}

run_sj_scenario() {
  local fields_var="$1" expected_var="$2"
  local -n fields="$fields_var" expected="$expected_var"
  local prefix="record:streamjob|case=${scenario}|"
  self_test_all
  build_driver
  local out="$tmp/${scenario}.out" err="$tmp/${scenario}.err" status=0
  timeout "$run_watchdog" "$tmp/streamJobContract" "$scenario" >"$out" 2>"$err" || status=$?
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
  case "$line" in
  "$prefix"?*) ;;
  *) setup_error "${scenario}: record line does not carry exact prefix ${prefix}" "line=[$line]" ;;
  esac
  local body="${line#"$prefix"}"
  record_is "$body" "${fields[@]}" ||
    setup_error "${scenario}: record fields are absent, repeated, extra, reordered, or empty" "record=[$body]"
  validate_record_body "$body" ||
    setup_error "${scenario}: a record field value is malformed" "record=[$body]"
  reject_near_misses "$body" "${fields[@]}"
  printf '%s\n' "$line"
  assert_expected "$body" "${expected#"$prefix"}"
  printf '%s: fields and controls hold\n' "$scenario" >&2
}

# --- BASE: compile probe, declaration search, detector-validity controls ----------------------------

readonly -a absent_names=(
  LeanIn.Runtime.StreamJob
  LeanIn.Runtime.StreamJob.new
  LeanIn.Runtime.StreamJob.attachOwner
  LeanIn.Runtime.StreamJob.tryPush
  LeanIn.Runtime.StreamJob.push
  LeanIn.Runtime.StreamJob.awaitOwner
  LeanIn.Runtime.StreamJob.takeBatch
  LeanIn.Runtime.StreamJob.settle
  LeanIn.Runtime.StreamJob.close
  LeanIn.Runtime.StreamJob.cancel
  LeanIn.Runtime.StreamJob.destroy
  LeanIn.Runtime.StreamJob.PushOutcome
  LeanIn.Runtime.StreamJob.OwnerReady
)

readonly -a absent_literals=(
  'LeanIn.Runtime.StreamJob'
  'StreamJob.tryPush'
  'StreamJob.awaitOwner'
  'StreamJob.takeBatch'
  'StreamJob.settle'
  'np_stream_job_'
)

readonly -a control_names=(
  LeanIn.Runtime.StreamMailbox
  LeanIn.Runtime.StreamMailbox.trySubmit
  LeanIn.Runtime.LaneHandoff.Mpsc.new
  LeanIn.Runtime.LaneHandoff.SpscRing.new
  LeanIn.Runtime.ParkedLane.Home.new
  LeanIn.Task.Sync.Channel.new
)

readonly -a control_literals=(
  'def trySubmit'
  'def tryOffer'
  'def awaitOwner'
  'def takeDataBatch'
  'namespace ParkedLane'
)

count_literal() {
  local literal="$1" errfile="$2"
  { grep -rnFw --include='*.lean' --include='*.c' -- "$literal" LeanIn c 2>>"$errfile" || true; } | wc -l | tr -d ' '
}

run_base() {
  command -v grep >/dev/null 2>&1 || setup_error "grep is absent"
  [ -d LeanIn ] || setup_error "LeanIn source directory is absent"
  [ -d c ] || setup_error "c source directory is absent"
  [ -f lakefile.lean ] || setup_error "lakefile.lean is absent"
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
#check LeanIn.Runtime.StreamJob
#check LeanIn.Runtime.StreamJob.new
#check LeanIn.Runtime.StreamJob.attachOwner
#check LeanIn.Runtime.StreamJob.tryPush
#check LeanIn.Runtime.StreamJob.push
#check LeanIn.Runtime.StreamJob.awaitOwner
#check LeanIn.Runtime.StreamJob.takeBatch
#check LeanIn.Runtime.StreamJob.settle
#check LeanIn.Runtime.StreamJob.close
#check LeanIn.Runtime.StreamJob.cancel
#check LeanIn.Runtime.StreamJob.destroy
#check LeanIn.Runtime.StreamJob.PushOutcome
#check LeanIn.Runtime.StreamJob.OwnerReady
LEAN

  cat >"$tmp/base-control.lean" <<'LEAN'
import LeanIn
#check LeanIn.Runtime.StreamMailbox
#check LeanIn.Runtime.StreamMailbox.trySubmit
#check LeanIn.Runtime.LaneHandoff.Mpsc.new
#check LeanIn.Runtime.LaneHandoff.SpscRing.new
#check LeanIn.Runtime.ParkedLane.Home.new
#check LeanIn.Task.Sync.Channel.new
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
  local control_hits which hits_total=0
  for literal in "${control_literals[@]}"; do
    control_hits="$(count_literal "$literal" "$tmp/control-search.err")"
    hits_total=$((hits_total + control_hits))
    [ "$control_hits" -gt 0 ] ||
      setup_error "the declaration search control found no hits for ${literal}"
  done
  [ -s "$tmp/control-search.err" ] &&
    setup_error "the control declaration search detector failed" "$(head -n 5 "$tmp/control-search.err" | tr '\n' ' ')"

  : >"$tmp/exposure-search.err"
  local exposure_ok=yes streamjob_like_hits=0
  for literal in 'StreamMailbox' 'LaneHandoff.Mpsc' 'ParkedLane' 'BlockingPool' 'Task.Sync.Channel'; do
    hits="$(count_literal "$literal" "$tmp/exposure-search.err")"
    [ "$hits" -gt 0 ] || exposure_ok=no
    streamjob_like_hits=$((streamjob_like_hits + hits))
  done
  [ -s "$tmp/exposure-search.err" ] &&
    setup_error "the equivalent-exposure search detector failed" "$(head -n 5 "$tmp/exposure-search.err" | tr '\n' ' ')"
  [ "$exposure_ok" = yes ] ||
    setup_error "the equivalent-exposure check found a base alternative missing"

  printf 'role=absence-evidence-compile|compileRefused=%s|unknownNames=%s\n' \
    "$([ "$absent_status" -ne 0 ] && printf yes || printf no)" "$all_unknown" >&2
  printf 'role=absence-evidence-search|absentHits=%s|sourceAbsent=%s\n' \
    "$absent_hits" "$source_absent" >&2
  printf 'role=detector-validity-control-compile|compileAccepted=%s\n' \
    "$([ "$control_status" -eq 0 ] && printf yes || printf no)" >&2
  printf 'role=detector-validity-control-search|controlHits=%s\n' "$hits_total" >&2
  printf 'role=equivalent-exposure-check|alternativeHits=%s|exposureOk=%s\n' \
    "$streamjob_like_hits" "$exposure_ok" >&2

  printf 'record:streamjobbase|case=BASE|compileAbsent=%s|sourceAbsent=%s|controlCompile=resolved|controlSource=present\n' \
    "$compile_absent" "$source_absent"
  if [ "$compile_absent" = yes ] && [ "$source_absent" = yes ]; then
    exit 0
  fi
  exit 1
}

if [ "$scenario" = BASE ]; then
  run_base
fi

# --- MEASURE: paired observation records, no threshold or ratio ------------------------------------

run_measure() {
  command -v valgrind >/dev/null 2>&1 || setup_error "valgrind is absent; MEASURE cannot observe instructions"
  command -v strace >/dev/null 2>&1 || setup_error "strace is absent; MEASURE cannot observe syscalls"
  command -v git >/dev/null 2>&1 || setup_error "git is absent; MEASURE cannot record the commit"
  self_test_all
  build_driver
  local commit dirty
  commit="$(git rev-parse HEAD 2>/dev/null)" || setup_error "cannot read the current commit"
  if [ -n "$(git status --porcelain 2>/dev/null)" ]; then dirty=yes; else dirty=no; fi
  local host load
  host="$(hostname 2>/dev/null | tr -d ' \n')"
  [ -n "$host" ] || host="unknown"
  load="$(awk '{print $1","$2","$3}' /proc/loadavg 2>/dev/null | tr -d ' \n')"
  [ -n "$load" ] || load="unknown"
  readonly measure_command='nix_develop_-c_bash_tests/stream-job-queue-contract.sh_MEASURE'
  readonly measure_levels='Ir=callgrind;allocs=wrap_malloc_calloc_realloc;syscalls=strace_c;locks=wrap_pthread_mutex_lock;wake=public_retry_continuation'
  readonly measure_limits='no_threshold_no_ratio;callgrind_total_includes_harness_setup_cleanup;locks_counts_process_wide_pthread_mutex_lock_calls;ownerWakePushes_zero_because_arms_do_not_park_owner;producerWakeRetries_are_public_retry_continuations'
  local -a measure_arms=(streamjob-nopark streamjob-park streammailbox-nopark streammailbox-park mpsc-nopark mpsc-park)
  local arm out err status line body prefix driver_line
  for arm in "${measure_arms[@]}"; do
    out="$tmp/m-$arm.out" err="$tmp/m-$arm.err" status=0
    timeout "$run_watchdog" "$tmp/streamJobContract" MEASURE "$arm" >"$out" 2>"$err" || status=$?
    [ "$status" -ne 124 ] ||
      setup_error "MEASURE ${arm}: the driver did not finish within ${run_watchdog}s"
    [ "$status" -eq 0 ] || setup_error "MEASURE ${arm}: driver exited $status" "$(tail -n 6 "$err" | tr '\n' ' ')"
    mapfile -t mlines <"$out"
    [ "${#mlines[@]}" -eq 1 ] || setup_error "MEASURE ${arm}: expected one driver record line"
    driver_line="${mlines[0]}"
    prefix="record:streamjobmeasure|"
    case "$driver_line" in "$prefix"*) ;; *) setup_error "MEASURE ${arm}: driver record carries no prefix" ;; esac
    body="${driver_line#"$prefix"}"
    record_is "$body" "${measure_driver_fields[@]}" ||
      setup_error "MEASURE ${arm}: driver record fields are malformed" "record=[$body]"
    validate_record_body "$body" || setup_error "MEASURE ${arm}: driver record value malformed" "record=[$body]"
    reject_near_misses "$body" "${measure_driver_fields[@]}"
    [ "$(field arm "$body")" = "$arm" ] || setup_error "MEASURE ${arm}: driver named another arm"

    # callgrind instruction count.
    local cg_out="$tmp/cg-$arm.out" cg_log="$tmp/cg-$arm.log" cg_status=0
    timeout "$run_watchdog" valgrind --quiet --tool=callgrind --callgrind-out-file="$cg_out" \
      "$tmp/streamJobContract" MEASURE "$arm" >"$cg_log" 2>&1 || cg_status=$?
    [ "$cg_status" -ne 124 ] || setup_error "MEASURE ${arm}: callgrind did not finish within ${run_watchdog}s"
    [ "$cg_status" -eq 0 ] || setup_error "MEASURE ${arm}: callgrind run exited $cg_status" "$(tail -n 6 "$cg_log" | tr '\n' ' ')"
    [ -s "$cg_out" ] || setup_error "MEASURE ${arm}: callgrind produced no output file"
    local instructions
    instructions="$(awk '/^summary:/{print $2; exit}' "$cg_out")"
    is_nat "$instructions" || setup_error "MEASURE ${arm}: callgrind summary instruction count is absent"

    # strace syscall call count.
    local sc_out="$tmp/strace-$arm.txt" sc_status=0
    timeout "$run_watchdog" strace -f -c -o "$sc_out" \
      "$tmp/streamJobContract" MEASURE "$arm" >/dev/null 2>"$tmp/strace-$arm.err" || sc_status=$?
    [ "$sc_status" -ne 124 ] || setup_error "MEASURE ${arm}: strace did not finish within ${run_watchdog}s"
    [ "$sc_status" -eq 0 ] || setup_error "MEASURE ${arm}: strace run exited $sc_status" "$(tail -n 6 "$tmp/strace-$arm.err" | tr '\n' ' ')"
    [ -s "$sc_out" ] || setup_error "MEASURE ${arm}: strace produced no output file"
    local syscalls
    syscalls="$(awk '$NF=="total"{print $4; exit}' "$sc_out")"
    is_nat "$syscalls" || setup_error "MEASURE ${arm}: strace total syscall count is absent"

    local record
    record="record:streamjobmeasure|arm=${arm}|iterations=$(field iterations "$body")|items=$(field items "$body")|instructions=${instructions}|allocs=$(field allocs "$body")|syscalls=${syscalls}|pthreadLocks=$(field pthreadLocks "$body")|producerWakeRetries=$(field producerWakeRetries "$body")|ownerWakePushes=$(field ownerWakePushes "$body")|fallbackCalls=$(field fallbackCalls "$body")|commit=${commit}|dirty=${dirty}|command=${measure_command}|host=${host}|load=${load}|levels=${measure_levels}|limits=${measure_limits}"
    local rec_body="${record#record:streamjobmeasure|}"
    record_is "$rec_body" "${measure_final_fields[@]}" ||
      setup_error "MEASURE ${arm}: composed record fields are malformed" "record=[$record]"
    validate_record_body "$rec_body" ||
      setup_error "MEASURE ${arm}: composed record value malformed" "record=[$record]"
    reject_near_misses "$rec_body" "${measure_final_fields[@]}"
    printf '%s\n' "$record"
  done
  printf 'MEASURE: paired observation records printed; no threshold or ratio asserted\n' >&2
}

if [ "$scenario" = MEASURE ]; then
  run_measure
fi

# --- SJ7: public owner-wake behavior plus fresh-process callgrind call counts ----------------------

readonly -a sj7_join_new_syms=(
  lp_leanin_LeanIn_Task_Join_new___redArg
  lp_leanin_LeanIn_Task_Join_new
)

readonly -a sj7_join_on_ready_syms=(
  lp_leanin_LeanIn_Task_Join_onReady___redArg
  lp_leanin_LeanIn_Task_Join_onReady
)

readonly -a sj7_join_resolve_first_syms=(
  lp_leanin_LeanIn_Task_Join_resolveFirst_x3f___redArg
  lp_leanin_LeanIn_Task_Join_resolveFirst_x3f
)

readonly -a sj7_cancel_watch_syms=(
  lp_leanin_LeanIn_Task_Cancel_watch
  lp_leanin_LeanIn_Task_Cancel_watch___redArg
)

callgrind_count() {
  local cg="$1"
  shift
  local wanted
  wanted="$(IFS=,; printf '%s' "$*")"
  awk -v wanted="$wanted" '
    function remember(rest,   id, name) {
      if (rest ~ /^\([0-9]+\) /) {
        id = rest
        sub(/^\(/, "", id)
        sub(/\).*/, "", id)
        name = rest
        sub(/^\([0-9]+\) /, "", name)
        names[id] = name
        return name
      }
      if (rest ~ /^\([0-9]+\)$/) {
        id = rest
        sub(/^\(/, "", id)
        sub(/\)$/, "", id)
        return names[id]
      }
      return rest
    }
    BEGIN {
      n = split(wanted, w, ",")
      for (i = 1; i <= n; i++) match_sym[w[i]] = 1
      cur = ""
    }
    /^fn=/ {
      dummy = remember(substr($0, 4))
      cur = ""
      next
    }
    /^cfn=/ {
      cur = remember(substr($0, 5))
      next
    }
    /^calls=/ {
      if (cur != "" && (cur in match_sym)) {
        c = $0
        sub(/^calls=/, "", c)
        sub(/[ \t].*/, "", c)
        total += c + 0
      }
      next
    }
    END { print total + 0 }
  ' "$cg"
}

run_sj7() {
  command -v valgrind >/dev/null 2>&1 ||
    setup_error "valgrind is absent; SJ7 cannot observe function-call counts"
  self_test_all
  build_driver
  local ns_cg="$tmp/SJ7-nostop.cg" ns_out="$tmp/SJ7-nostop.out"
  local ns_err="$tmp/SJ7-nostop.err" ns_status=0
  timeout "$run_watchdog" valgrind --quiet --tool=callgrind \
    --callgrind-out-file="$ns_cg" "$tmp/streamJobContract" SJ7 \
    >"$ns_out" 2>"$ns_err" || ns_status=$?
  if [ "$ns_status" -eq 124 ]; then
    setup_error "SJ7: the no-stop arm did not finish within ${run_watchdog}s; a bounded wait is not an assertion" \
      "stdout: $(tail -n 5 "$ns_out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$ns_err" | tr '\n' ' ')"
  fi
  if [ "$ns_status" -ne 0 ]; then
    setup_error "SJ7: the no-stop driver exited $ns_status before its record" \
      "stderr: $(tail -n 10 "$ns_err" | tr '\n' ' ')" "stdout: $(tail -n 5 "$ns_out" | tr '\n' ' ')"
  fi
  [ -s "$ns_cg" ] || setup_error "SJ7: callgrind produced no output file for the no-stop arm"
  local ns_prefix="record:streamjob|case=SJ7|"
  local -a ns_lines=()
  mapfile -t ns_lines <"$ns_out"
  [ "${#ns_lines[@]}" -eq 1 ] ||
    setup_error "SJ7: expected exactly one record line on stdout for the no-stop arm, saw ${#ns_lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$ns_out")"
  local ns_line="${ns_lines[0]}"
  case "$ns_line" in
  "$ns_prefix"?*) ;;
  *) setup_error "SJ7: no-stop record line does not carry exact prefix ${ns_prefix}" "line=[$ns_line]" ;;
  esac
  local ns_body="${ns_line#"$ns_prefix"}"
  record_is "$ns_body" "${sj7_public_fields[@]}" ||
    setup_error "SJ7: no-stop record fields are absent, repeated, extra, reordered, or empty" "record=[$ns_body]"
  validate_record_body "$ns_body" ||
    setup_error "SJ7: a no-stop record field value is malformed" "record=[$ns_body]"
  reject_near_misses "$ns_body" "${sj7_public_fields[@]}"

  local ctl_cg="$tmp/SJ7-control.cg" ctl_out="$tmp/SJ7-control.out"
  local ctl_err="$tmp/SJ7-control.err" ctl_status=0
  timeout "$run_watchdog" valgrind --quiet --tool=callgrind \
    --callgrind-out-file="$ctl_cg" "$tmp/streamJobContract" SJ7CONTROL \
    >"$ctl_out" 2>"$ctl_err" || ctl_status=$?
  if [ "$ctl_status" -eq 124 ]; then
    setup_error "SJ7: the positive-control arm did not finish within ${run_watchdog}s; a bounded wait is not an assertion" \
      "stdout: $(tail -n 5 "$ctl_out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$ctl_err" | tr '\n' ' ')"
  fi
  if [ "$ctl_status" -ne 0 ]; then
    setup_error "SJ7: the positive-control driver exited $ctl_status before its record" \
      "stderr: $(tail -n 10 "$ctl_err" | tr '\n' ' ')" "stdout: $(tail -n 5 "$ctl_out" | tr '\n' ' ')"
  fi
  [ -s "$ctl_cg" ] || setup_error "SJ7: callgrind produced no output file for the positive-control arm"
  local -a ctl_lines=()
  mapfile -t ctl_lines <"$ctl_out"
  [ "${#ctl_lines[@]}" -eq 1 ] ||
    setup_error "SJ7: expected exactly one control record line on stdout, saw ${#ctl_lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$ctl_out")"
  [ "${ctl_lines[0]}" = 'record:streamjobcontrol|case=SJ7CONTROL|done=1' ] ||
    setup_error "SJ7: positive-control record line is malformed" "line=[${ctl_lines[0]}]"

  local joinNew joinOnReady joinResolveFirst cancelWatch
  joinNew="$(callgrind_count "$ns_cg" "${sj7_join_new_syms[@]}")"
  joinOnReady="$(callgrind_count "$ns_cg" "${sj7_join_on_ready_syms[@]}")"
  joinResolveFirst="$(callgrind_count "$ns_cg" "${sj7_join_resolve_first_syms[@]}")"
  cancelWatch="$(callgrind_count "$ns_cg" "${sj7_cancel_watch_syms[@]}")"
  local controlJoinNew controlJoinOnReady controlJoinResolveFirst controlCancelWatch
  controlJoinNew="$(callgrind_count "$ctl_cg" "${sj7_join_new_syms[@]}")"
  controlJoinOnReady="$(callgrind_count "$ctl_cg" "${sj7_join_on_ready_syms[@]}")"
  controlJoinResolveFirst="$(callgrind_count "$ctl_cg" "${sj7_join_resolve_first_syms[@]}")"
  controlCancelWatch="$(callgrind_count "$ctl_cg" "${sj7_cancel_watch_syms[@]}")"
  local count
  for count in "$joinNew" "$joinOnReady" "$joinResolveFirst" "$cancelWatch" \
    "$controlJoinNew" "$controlJoinOnReady" "$controlJoinResolveFirst" "$controlCancelWatch"; do
    is_nat "$count" || setup_error "SJ7: callgrind function-call count is not a decimal number" "count=[$count]"
  done

  local full_line
  full_line="record:streamjob|case=SJ7|${ns_body}|joinNew=${joinNew}|joinOnReady=${joinOnReady}|joinResolveFirst=${joinResolveFirst}|cancelWatch=${cancelWatch}|controlJoinNew=${controlJoinNew}|controlJoinOnReady=${controlJoinOnReady}|controlJoinResolveFirst=${controlJoinResolveFirst}|controlCancelWatch=${controlCancelWatch}"
  local full_body="${full_line#"$ns_prefix"}"
  record_is "$full_body" "${sj7_fields[@]}" ||
    setup_error "SJ7: composed record fields are absent, repeated, extra, reordered, or empty" "record=[$full_line]"
  validate_record_body "$full_body" ||
    setup_error "SJ7: a composed record field value is malformed" "record=[$full_line]"
  reject_near_misses "$full_body" "${sj7_fields[@]}"
  printf '%s\n' "$full_line"
  assert_expected "$full_body" "${expected_sj7#"$ns_prefix"}"
  assert_at_least "$full_body" controlJoinNew 1
  assert_at_least "$full_body" controlJoinOnReady 1
  assert_at_least "$full_body" controlJoinResolveFirst 1
  assert_at_least "$full_body" controlCancelWatch 1
  printf 'SJ7: fields and deterministic call-count controls hold\n' >&2
}

if [ "$scenario" = SJ1 ]; then
  run_sj_scenario sj1_fields expected_sj1
elif [ "$scenario" = SJ2 ]; then
  run_sj_scenario sj2_fields expected_sj2
elif [ "$scenario" = SJ3 ]; then
  run_sj_scenario sj3_fields expected_sj3
elif [ "$scenario" = SJ4 ]; then
  run_sj_scenario sj4_fields expected_sj4
elif [ "$scenario" = SJ5 ]; then
  run_sj_scenario sj5_fields expected_sj5
elif [ "$scenario" = SJ6 ]; then
  run_sj_scenario sj6_fields expected_sj6
elif [ "$scenario" = SJ7 ]; then
  run_sj7
fi

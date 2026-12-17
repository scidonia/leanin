#!/usr/bin/env bash
#
# Public-wake behavior contract fixture: typed channel outcomes, cancellation settlement, P217 owner-lane
# routing, no-lost-wake, close/drain, stop drain, hot-path equivalence cycles and wake-adapter attach/close
# behavior. See tests/public-wake-contract.md.
#
# Select one case, from the repository root:
#   nix develop -c bash tests/public-wake-contract.sh PARSER
#   nix develop -c bash tests/public-wake-contract.sh PWC1
#   ...
#   nix develop -c bash tests/public-wake-contract.sh PWC8
#   nix develop -c bash tests/public-wake-contract.sh all
#
# The shell drives `lake exe controls --public-wake <case>` for PWC1-PWC8. Each invocation first runs the
# shell parser self-test: it accepts the eight canonical PWC records in tests/public-wake/canonical-records.txt
# and rejects structural near misses, validates the existing public `--join-set JS1` record with the same record
# detector and rejects a one-field mutated copy of it. PARSER runs that self-test alone. The shell checks each
# record's exact field set/order, case ID and every relational assertion below; the control prints the record.
#
# Exit status: 0 the scenario's Then and all same-run controls hold; 1 the selected scenario's own Then does
# not hold (including an absent, repeated, malformed, misordered, duplicate or wrong-valued record/field, or a
# relation mismatch); 2 a setup condition before the assertion - a failed or missing control, a failed parser
# or JS1 detector control, or a watchdog expiration. A timeout is a setup condition, never the Then.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'public-wake-contract: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${PW_WATCHDOG:-300}"
readonly fixture_dir="$repo_root/tests/public-wake"
readonly canonical_file="$fixture_dir/canonical-records.txt"
readonly js1_fields="case members before first second third rest emptyTry emptyJoin emptyAll nonEmptyAll emptyShutdown emptyAbort trySettled tryAfterSettled"

setup_error() {
  printf 'public-wake-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'public-wake-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
  PARSER | PWC1 | PWC2 | PWC3 | PWC4 | PWC5 | PWC6 | PWC7 | PWC8 | all) ;;
  *)
    setup_error "usage: $0 PARSER|PWC1|PWC2|PWC3|PWC4|PWC5|PWC6|PWC7|PWC8|all" \
      "got '${scenario}'"
    ;;
esac

declare -A REC=()
declare -a REC_KEYS=()
declare -A CANON=()
PARSE_ERROR=""
CHECK_ERROR=""
REC_SET_COUNT=""

expected_fields_for() {
  case "$1" in
    PWC1) printf '%s' "case trySent tryFull tryEmpty bufferedValue closedSend closedTrySend closedRecv closedTryRecv drainCount drainValues drainThenRecv capacityZero capacityZeroNamesCapacity" ;;
    PWC2) printf '%s' "case channelSettled channelValueAfterCancel senderSettled senderValueAfterCancel senderAfterRecv semSettled semPermitRetained mutexSettled mutexPermitRetained finalizerChannelRecv finalizerChannelSend finalizerSem finalizerMutex finalizerTotal handleOutcome" ;;
    PWC3) printf '%s' "case ownerCommit ownerTook ownerWakeDelta foreignFallbackCommit foreignTook foreignWakeDelta cancelRetiredCommit stopPlaced stopWakeDelta unregisteredRegisterAfterStop oldCommitAfterStop admittedAfterStopRegister admittedAfterStopCommit admittedAfterStopTook unadmittedAfterStopRegister unadmittedAfterStopCommit sameCapability wrongWorker" ;;
    PWC4) printf '%s' "case sharedParkReturned sharedItem localParkReturned localItem pinnedParkReturned pinnedItem pinnedBroadcastDelta waitForWorkWoken" ;;
    PWC5) printf '%s' "case closeFirst closeSecond sendAfterClose trySendAfterClose bufferedFirst thenClosed drainedCount drainedSet drainThenRecv parkedSender senderBufferedValue parkedReceiver" ;;
    PWC6) printf '%s' "case stopping preStopAccepted unadmittedAfterStop admittedAfterStop pinnedAfterStop takenCount takenSet drainEmpty stopSecond closedSharedRecognizer" ;;
    PWC7) printf '%s' "case cycles semParkedCancel semGrant mutexParkedCancel mutexGrant channelParkedCancel channelGrant finalizers errors" ;;
    PWC8) printf '%s' "case sharedKind sharedWorker sharedOwnerMatch sharedWrongOwner firstAttach secondAttach closedBefore closedAfter pushAfterClose reattach staleClosePreservesLive stoppedAttach invalidWorker" ;;
    *) return 1 ;;
  esac
}

# parse_record_line <line> <prefix> <case-id> <expected-fields>
# Strict record detector: exact prefix, `|` delimiters with no empty/repeated token, exactly one `key=value`
# per token, `key`/`value` nonempty, no `=` in value, keys unique, exact key order and exact case ID.
parse_record_line() {
  local line="$1" prefix="$2" case_id="$3" expected_fields="$4"
  REC=()
  REC_KEYS=()
  PARSE_ERROR=""
  case "$line" in
    *$'\n'* | *$'\r'*) PARSE_ERROR="newline"; return 1 ;;
  esac
  case "$line" in
    "$prefix"\|*) ;;
    *) PARSE_ERROR="prefix"; return 1 ;;
  esac
  local -a parts=()
  IFS='|' read -r -a parts <<< "$line"
  local rejoined="" i
  for ((i = 0; i < ${#parts[@]}; i++)); do
    if [ "$i" -eq 0 ]; then rejoined="${parts[0]}"; else rejoined="${rejoined}|${parts[$i]}"; fi
  done
  if [ "$line" != "$rejoined" ]; then PARSE_ERROR="delimiter"; return 1; fi
  if [ "${#parts[@]}" -lt 2 ]; then PARSE_ERROR="fields"; return 1; fi
  if [ "${parts[0]}" != "$prefix" ]; then PARSE_ERROR="prefix"; return 1; fi
  local tok key val
  for ((i = 1; i < ${#parts[@]}; i++)); do
    tok="${parts[$i]}"
    case "$tok" in
      *=*) ;;
      *) PARSE_ERROR="token:$tok"; return 1 ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    if [ -z "$key" ] || [ -z "$val" ]; then PARSE_ERROR="empty:$tok"; return 1; fi
    case "$val" in
      *'='*) PARSE_ERROR="extra-eq:$tok"; return 1 ;;
      *[[:space:]]*) PARSE_ERROR="whitespace:$tok"; return 1 ;;
    esac
    if ! [[ "$key" =~ ^[a-z][A-Za-z0-9]*$ ]]; then PARSE_ERROR="key:$key"; return 1; fi
    if [ -n "${REC[$key]+x}" ]; then PARSE_ERROR="duplicate:$key"; return 1; fi
    REC[$key]="$val"
    REC_KEYS+=("$key")
  done
  local actual="${REC_KEYS[*]}"
  if [ "$actual" != "$expected_fields" ]; then
    PARSE_ERROR="fields:[$actual]"
    return 1
  fi
  if [ "${REC[case]}" != "$case_id" ]; then
    PARSE_ERROR="case:${REC[case]}"
    return 1
  fi
  return 0
}

expect_field() {
  local key="$1" want="$2" got="${REC[$1]-}"
  if [ "$got" != "$want" ]; then
    CHECK_ERROR="$key=$got, expected $want"
    return 1
  fi
  return 0
}

numeric_field() {
  local key="$1" got="${REC[$1]-}"
  case "$got" in
    '' | *[!0-9]*) CHECK_ERROR="$key=$got is not a decimal"; return 1 ;;
  esac
  return 0
}

expect_pairs() {
  local pair key want
  for pair in "$@"; do
    key="${pair%%=*}"
    want="${pair#*=}"
    expect_field "$key" "$want" || return 1
  done
  return 0
}

# expect_sorted_nat_set <key> <comma-separated-sorted-unique-nats>
expect_sorted_nat_set() {
  local key="$1" want="$2" got="${REC[$1]-}" i n
  local -a xs=()
  IFS=',' read -r -a xs <<< "$got"
  n="${#xs[@]}"
  if [ "$n" -eq 0 ]; then CHECK_ERROR="$key has no entries"; return 1; fi
  for ((i = 0; i < n; i++)); do
    case "${xs[$i]}" in
      '' | *[!0-9]*) CHECK_ERROR="$key entry '${xs[$i]}' is not decimal"; return 1 ;;
    esac
  done
  for ((i = 1; i < n; i++)); do
    if [ "$((10#${xs[$i - 1]}))" -ge "$((10#${xs[$i]}))" ]; then
      CHECK_ERROR="$key is not a strictly sorted set: $got"
      return 1
    fi
  done
  local sorted
  sorted="$(printf '%s\n' "${xs[@]}" | sort -n | paste -sd, -)"
  if [ "$sorted" != "$want" ]; then
    CHECK_ERROR="$key is {$sorted}, expected {$want}"
    return 1
  fi
  REC_SET_COUNT="$n"
  return 0
}

check_case_relations() {
  local case_id="$1"
  CHECK_ERROR=""
  case "$case_id" in
    PWC1)
      expect_pairs \
        trySent=sent tryFull=full tryEmpty=empty bufferedValue=7 \
        closedSend=closed closedTrySend=closed closedRecv=closed closedTryRecv=closed \
        drainThenRecv=closed capacityZero=error capacityZeroNamesCapacity=1 || return 1
      expect_sorted_nat_set drainValues "5,6" || return 1
      expect_field drainCount "$REC_SET_COUNT" || return 1
      expect_field drainCount 2 || return 1
      ;;
    PWC2)
      expect_pairs \
        channelSettled=cancelled channelValueAfterCancel=7 \
        senderSettled=cancelled senderValueAfterCancel=7 senderAfterRecv=empty \
        semSettled=cancelled semPermitRetained=1 \
        mutexSettled=cancelled mutexPermitRetained=1 \
        finalizerChannelRecv=1 finalizerChannelSend=1 finalizerSem=1 finalizerMutex=1 \
        finalizerTotal=4 handleOutcome=cancelled || return 1
      local k sum=0
      for k in finalizerChannelRecv finalizerChannelSend finalizerSem finalizerMutex finalizerTotal; do
        numeric_field "$k" || return 1
      done
      sum=$((10#${REC[finalizerChannelRecv]} + 10#${REC[finalizerChannelSend]} + 10#${REC[finalizerSem]} + 10#${REC[finalizerMutex]}))
      if [ "$sum" -ne "$((10#${REC[finalizerTotal]}))" ]; then
        CHECK_ERROR="finalizer fields sum to $sum, but finalizerTotal=${REC[finalizerTotal]}"
        return 1
      fi
      ;;
    PWC3)
      expect_pairs \
        ownerCommit=accepted ownerTook=1 ownerWakeDelta=0 \
        foreignFallbackCommit=accepted foreignTook=1 foreignWakeDelta=1 \
        cancelRetiredCommit=refused stopPlaced=2 stopWakeDelta=1 \
        unregisteredRegisterAfterStop=none oldCommitAfterStop=refused \
        admittedAfterStopRegister=some admittedAfterStopCommit=accepted admittedAfterStopTook=1 \
        unadmittedAfterStopRegister=none unadmittedAfterStopCommit=refused \
        sameCapability=1 wrongWorker=0 || return 1
      ;;
    PWC4)
      expect_pairs \
        sharedParkReturned=1 sharedItem=11 \
        localParkReturned=1 localItem=33 \
        pinnedParkReturned=1 pinnedItem=22 \
        pinnedBroadcastDelta=1 waitForWorkWoken=1 || return 1
      ;;
    PWC5)
      expect_pairs \
        closeFirst=ok closeSecond=ok sendAfterClose=closed trySendAfterClose=closed \
        bufferedFirst=7 thenClosed=closed drainThenRecv=closed \
        parkedSender=closed senderBufferedValue=1 parkedReceiver=closed || return 1
      expect_sorted_nat_set drainedSet "5,6" || return 1
      expect_field drainedCount "$REC_SET_COUNT" || return 1
      expect_field drainedCount 2 || return 1
      ;;
    PWC6)
      expect_pairs \
        stopping=1 preStopAccepted=accepted unadmittedAfterStop=refused \
        admittedAfterStop=accepted pinnedAfterStop=refused \
        drainEmpty=1 stopSecond=ok closedSharedRecognizer=1 || return 1
      expect_sorted_nat_set takenSet "10,20" || return 1
      expect_field takenCount "$REC_SET_COUNT" || return 1
      expect_field takenCount 2 || return 1
      ;;
    PWC7)
      expect_field cycles 4 || return 1
      local k cycles sum
      numeric_field cycles || return 1
      cycles="$((10#${REC[cycles]}))"
      for k in semParkedCancel semGrant mutexParkedCancel mutexGrant channelParkedCancel channelGrant finalizers errors; do
        numeric_field "$k" || return 1
      done
      local field
      for field in semParkedCancel semGrant mutexParkedCancel mutexGrant channelParkedCancel channelGrant; do
        if [ "$((10#${REC[$field]}))" -ne "$cycles" ]; then
          CHECK_ERROR="$field=${REC[$field]}, expected cycles=$cycles"
          return 1
        fi
      done
      sum="$((10#${REC[semParkedCancel]} + 10#${REC[mutexParkedCancel]} + 10#${REC[channelParkedCancel]}))"
      if [ "$sum" -ne "$((10#${REC[finalizers]}))" ]; then
        CHECK_ERROR="parked-cancel counts sum to $sum, finalizers=${REC[finalizers]}"
        return 1
      fi
      if [ "$((10#${REC[finalizers]}))" -ne "$((cycles * 3))" ]; then
        CHECK_ERROR="finalizers=${REC[finalizers]}, expected $((cycles * 3))"
        return 1
      fi
      if [ "$((10#${REC[errors]}))" -ne 0 ]; then
        CHECK_ERROR="errors=${REC[errors]}, expected 0"
        return 1
      fi
      ;;
    PWC8)
      expect_pairs \
        sharedKind=shared sharedWorker=0 sharedOwnerMatch=1 sharedWrongOwner=0 \
        firstAttach=attached secondAttach=alreadyAttached \
        closedBefore=0 closedAfter=1 pushAfterClose=refused \
        reattach=attached staleClosePreservesLive=1 \
        stoppedAttach=stopped invalidWorker=error || return 1
      ;;
    *)
      CHECK_ERROR="unknown case $case_id"
      return 1
      ;;
  esac
  return 0
}

# check_record <case> <line>: strict public-wake record detector plus the case's parsed relations.
check_record() {
  local case_id="$1" line="$2" expected key val
  expected="$(expected_fields_for "$case_id")" || { CHECK_ERROR="unknown case $case_id"; return 1; }
  if ! parse_record_line "$line" "record:publicwake" "$case_id" "$expected"; then
    CHECK_ERROR="record shape: $PARSE_ERROR"
    return 1
  fi
  for key in "${REC_KEYS[@]}"; do
    val="${REC[$key]}"
    if ! [[ "$val" =~ ^[A-Za-z0-9]+(,[A-Za-z0-9]+)*$ ]]; then
      CHECK_ERROR="value syntax at $key=[$val]"
      return 1
    fi
  done
  check_case_relations "$case_id"
}

# run_js1_detector_control: the same record detector on the existing public --join-set JS1 mode.
run_js1_detector_control() {
  local out="" status=0 n rec mutated
  out="$(timeout "$watchdog" lake exe controls --join-set JS1 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "PARSER: join-set JS1 control did not finish within ${watchdog}s" "$out"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "PARSER: join-set JS1 control exited $status" "$out"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<< "$out"; then
    setup_error "PARSER: join-set JS1 control did not print its baseline header" "$out"
  fi
  n="$(printf '%s\n' "$out" | grep -c '^record:joinset|case=JS1|' || true)"
  if [ "$n" -ne 1 ]; then
    setup_error "PARSER: expected exactly one record:joinset|case=JS1| line, saw $n" "$out"
  fi
  rec="$(printf '%s\n' "$out" | grep '^record:joinset|case=JS1|' | head -n 1)"
  if ! parse_record_line "$rec" "record:joinset" "JS1" "$js1_fields"; then
    setup_error "PARSER: JS1 record rejected by the record detector: $PARSE_ERROR" "record=[$rec]"
  fi
  mutated="$(printf '%s' "$rec" | sed 's/|members=[^|]*//')"
  if [ "$mutated" = "$rec" ]; then
    setup_error "PARSER: could not construct the one-field JS1 mutation" "record=[$rec]"
  fi
  if parse_record_line "$mutated" "record:joinset" "JS1" "$js1_fields"; then
    setup_error "PARSER: the same record detector accepted a one-field mutated JS1 copy" "record=[$mutated]"
  fi
}

# run_parser_selftest: accept every canonical PWC record, reject the parser near misses, and run the JS1
# detector-validity control on the same record detector.
run_parser_selftest() {
  [ -f "$canonical_file" ] || setup_error "PARSER: canonical fixture missing: $canonical_file"
  local line case_field case_id expected count=0
  CANON=()
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case_field="$(printf '%s' "$line" | cut -d'|' -f2)"
    case "$case_field" in
      case=*) case_id="${case_field#case=}" ;;
      *) setup_error "PARSER: canonical fixture line has no case field" "line=[$line]" ;;
    esac
    expected="$(expected_fields_for "$case_id")" || setup_error "PARSER: canonical fixture has unknown case $case_id" "line=[$line]"
    if ! check_record "$case_id" "$line"; then
      setup_error "PARSER: canonical $case_id record rejected: $CHECK_ERROR" "line=[$line]"
    fi
    CANON[$case_id]="$line"
    count=$((count + 1))
  done < "$canonical_file"
  if [ "$count" -ne 8 ]; then
    setup_error "PARSER: expected 8 canonical PWC records, saw $count"
  fi
  local c expected_case mut
  for c in PWC1 PWC2 PWC3 PWC4 PWC5 PWC6 PWC7 PWC8; do
    [ -n "${CANON[$c]+x}" ] || setup_error "PARSER: canonical fixture is missing $c"
  done

  local pwc1="${CANON[PWC1]}" pwc3="${CANON[PWC3]}"
  local rejected=0
  expect_reject() {
    local name="$1" case_id="$2" candidate="$3"
    if check_record "$case_id" "$candidate"; then
      setup_error "PARSER: near-miss '$name' accepted by the record detector" "line=[$candidate]"
    fi
    rejected=$((rejected + 1))
  }

  mut="${pwc1/|bufferedValue=7/}"
  [ "$mut" != "$pwc1" ] || setup_error "PARSER: could not build missing-field mutation"
  expect_reject "missing-field" PWC1 "$mut"
  expect_reject "extra-field" PWC1 "$pwc1|extra=1"
  expect_reject "duplicate-field" PWC1 "$pwc1|trySent=sent"
  mut="${pwc1/|tryFull=full|tryEmpty=empty/|tryEmpty=empty|tryFull=full}"
  [ "$mut" != "$pwc1" ] || setup_error "PARSER: could not build reordered-field mutation"
  expect_reject "reordered-fields" PWC1 "$mut"
  mut="${pwc1/case=PWC1/case=PWC2}"
  [ "$mut" != "$pwc1" ] || setup_error "PARSER: could not build wrong-case mutation"
  expect_reject "wrong-case-id" PWC1 "$mut"
  mut="${pwc1/|case=/case=}"
  [ "$mut" != "$pwc1" ] || setup_error "PARSER: could not build missing-delimiter mutation"
  expect_reject "malformed-delimiter" PWC1 "$mut"
  expect_reject "trailing-delimiter" PWC1 "$pwc1|"
  mut="${pwc1/bufferedValue=7/bufferedValue=8}"
  [ "$mut" != "$pwc1" ] || setup_error "PARSER: could not build wrong-value PWC1 mutation"
  expect_reject "wrong-value-pwc1" PWC1 "$mut"
  mut="${pwc3/foreignWakeDelta=1/foreignWakeDelta=0}"
  [ "$mut" != "$pwc3" ] || setup_error "PARSER: could not build wrong-value PWC3 mutation"
  expect_reject "wrong-value-pwc3" PWC3 "$mut"

  run_js1_detector_control
  printf 'public-wake-contract: PARSER ok: accepted 8 canonical records; rejected %d near-misses; JS1 detector accepted and mutated copy rejected\n' "$rejected"
}

run_parser_selftest

if [ "$scenario" = "PARSER" ]; then
  exit 0
fi

run_one_case() {
  local case_id="$1" out="" status=0 n rec
  out="$(timeout "$watchdog" lake exe controls --public-wake "$case_id" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$case_id: the control did not finish within ${watchdog}s (watchdog)" "$out"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$case_id: controls exited $status before the scenario's assertion" "$out"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<< "$out"; then
    setup_error "$case_id: the control did not print its baseline header" "$out"
  fi
  n="$(printf '%s\n' "$out" | grep -c "^record:publicwake|case=${case_id}|" || true)"
  if [ "$n" -ne 1 ]; then
    assertion_failed "$case_id Then: expected exactly one record:publicwake|case=${case_id}| line, saw $n" \
      "output=[$out]"
  fi
  rec="$(printf '%s\n' "$out" | grep "^record:publicwake|case=${case_id}|" | head -n 1)"
  if ! check_record "$case_id" "$rec"; then
    assertion_failed "$case_id Then: $CHECK_ERROR" "record=[$rec]"
  fi
  printf '%s: Then holds — %s\n' "$case_id" "$rec"
}

if [ "$scenario" = "all" ]; then
  for c in PWC1 PWC2 PWC3 PWC4 PWC5 PWC6 PWC7 PWC8; do
    run_one_case "$c"
  done
  exit 0
fi

run_one_case "$scenario"
exit 0

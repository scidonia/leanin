#!/usr/bin/env bash
#
# Lock/executor hot-path behavior contract fixture. See tests/lock-executor-hotpath-contract.md.
#
# Select one case, from the repository root through the development shell:
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh PARSER
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh LH1
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh LH2
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh LH3
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh LH4
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh all
#
# The shell builds `controls` once, runs the strict record-detector self-test (accepting the four canonical
# LH records and the PWC4 record shape, rejecting structural and relational near-misses), then invokes
# `lake exe controls --lock-hotpath <case>` under an external watchdog. Each live record must print exactly one
# line after the controls baseline header, in the exact field order below, and satisfy the case's relations.
#
# Exit status: 0 the scenario's Then and all same-run controls hold; 1 the selected scenario's Then fails on its
# record fields or relations; 2 setup before the Then - build/executable failure, watchdog, unknown selector,
# absent/repeated/malformed record or field, or a failed detector control. A timeout is setup, never the Then.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'lock-executor-hotpath-contract: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_LOCK_HOTPATH_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_LOCK_HOTPATH_BUILD_WATCHDOG:-1800}"
readonly prefix="record:lockhotpath"
readonly pwc4_prefix="record:publicwake"
readonly pwc4_case="PWC4"
readonly pwc4_fields="case sharedParkReturned sharedItem localParkReturned localItem pinnedParkReturned pinnedItem pinnedBroadcastDelta waitForWorkWoken"
CONTROLS_BUILT=0

setup_error() {
  printf 'lock-executor-hotpath-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'lock-executor-hotpath-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
  PARSER | LH1 | LH2 | LH3 | LH4 | all) ;;
  *)
    setup_error "usage: $0 PARSER|LH1|LH2|LH3|LH4|all" \
      "got '${scenario}'"
    ;;
esac

declare -A REC=()
declare -a REC_KEYS=()
PARSE_ERROR=""
CHECK_ERROR=""

expected_fields_for() {
  case "$1" in
    LH1) printf '%s' "case ownerCycles completed valuesMatch channelRounds channelValuesMatch twoCarrierCompleted heldAfter parkedAfter stopping" ;;
    LH2) printf '%s' "case localParkedBeforePush localValue sharedParkedBeforePush sharedValue cycles heldAfter parkedAfter" ;;
    LH3) printf '%s' "case parkedBeforeClose receiverResult closeWokeReceiver preStopAdmission admittedAfterStopRan postStopAdmission heldAfter stopping" ;;
    LH4) printf '%s' "case nestedOwnerDrive foreignStartedBeforeRelease foreignDrive sessionReleased postReleaseDrive errors" ;;
    *) return 1 ;;
  esac
}

canonical_record_for() {
  case "$1" in
    LH1) printf '%s' "record:lockhotpath|case=LH1|ownerCycles=32|completed=96|valuesMatch=yes|channelRounds=32|channelValuesMatch=yes|twoCarrierCompleted=16|heldAfter=0|parkedAfter=0|stopping=no" ;;
    LH2) printf '%s' "record:lockhotpath|case=LH2|localParkedBeforePush=yes|localValue=41|sharedParkedBeforePush=yes|sharedValue=42|cycles=2|heldAfter=0|parkedAfter=0" ;;
    LH3) printf '%s' "record:lockhotpath|case=LH3|parkedBeforeClose=yes|receiverResult=closed|closeWokeReceiver=yes|preStopAdmission=accepted|admittedAfterStopRan=yes|postStopAdmission=refused|heldAfter=0|stopping=yes" ;;
    LH4) printf '%s' "record:lockhotpath|case=LH4|nestedOwnerDrive=ok|foreignStartedBeforeRelease=yes|foreignDrive=ok|sessionReleased=yes|postReleaseDrive=ok|errors=none" ;;
    *) return 1 ;;
  esac
}

# parse_record_line <line> <prefix> <case-id> <expected-fields>
# Strict record detector: exact prefix, `|` delimiters with no empty/repeated token, exactly one `key=value`
# per token, nonempty `key`/`value`, no extra `=` or whitespace in a value, unique keys, exact key order and
# exact case ID.
parse_record_line() {
  local line="$1" prefix_arg="$2" case_id="$3" expected_fields="$4"
  REC=()
  REC_KEYS=()
  PARSE_ERROR=""
  case "$line" in
    *$'\n'* | *$'\r'*) PARSE_ERROR="newline"; return 1 ;;
  esac
  case "$line" in
    "$prefix_arg"\|*) ;;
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
  if [ "${parts[0]}" != "$prefix_arg" ]; then PARSE_ERROR="prefix"; return 1; fi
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

# check_record_structural <case> <line>: record shape and value syntax. Failure is a setup condition.
check_record_structural() {
  local case_id="$1" line="$2" expected key val
  expected="$(expected_fields_for "$case_id")" || { CHECK_ERROR="unknown case $case_id"; return 1; }
  if ! parse_record_line "$line" "$prefix" "$case_id" "$expected"; then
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
  return 0
}

numeric_field() {
  local key="$1" got="${REC[$1]-}"
  case "$got" in
    '' | *[!0-9]*) CHECK_ERROR="$key=$got is not a decimal"; return 1 ;;
  esac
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

expect_pairs() {
  local pair key want
  for pair in "$@"; do
    key="${pair%%=*}"
    want="${pair#*=}"
    expect_field "$key" "$want" || return 1
  done
  return 0
}

check_case_relations() {
  local case_id="$1"
  CHECK_ERROR=""
  case "$case_id" in
    LH1)
      local k
      for k in ownerCycles completed channelRounds twoCarrierCompleted heldAfter parkedAfter; do
        numeric_field "$k" || return 1
      done
      local cycles=$((10#${REC[ownerCycles]}))
      local completed=$((10#${REC[completed]}))
      local rounds=$((10#${REC[channelRounds]}))
      local two=$((10#${REC[twoCarrierCompleted]}))
      if [ "$cycles" -ne 32 ]; then
        CHECK_ERROR="ownerCycles=$cycles, expected requested 32"; return 1
      fi
      if [ "$completed" -ne $((cycles * 3)) ]; then
        CHECK_ERROR="completed=$completed, expected 3 * ownerCycles=$((cycles * 3))"; return 1
      fi
      if [ "$rounds" -ne "$cycles" ]; then
        CHECK_ERROR="channelRounds=$rounds, expected ownerCycles=$cycles"; return 1
      fi
      if [ "$two" -ne 16 ]; then
        CHECK_ERROR="twoCarrierCompleted=$two, expected requested 16"; return 1
      fi
      expect_pairs valuesMatch=yes channelValuesMatch=yes heldAfter=0 parkedAfter=0 stopping=no || return 1
      ;;
    LH2)
      local k
      for k in localValue sharedValue cycles heldAfter parkedAfter; do
        numeric_field "$k" || return 1
      done
      expect_pairs localParkedBeforePush=yes localValue=41 \
        sharedParkedBeforePush=yes sharedValue=42 heldAfter=0 parkedAfter=0 || return 1
      if [ "$((10#${REC[cycles]}))" -ne 2 ]; then
        CHECK_ERROR="cycles=${REC[cycles]}, expected 2 completed park/push phases"; return 1
      fi
      ;;
    LH3)
      numeric_field heldAfter || return 1
      expect_pairs parkedBeforeClose=yes receiverResult=closed closeWokeReceiver=yes \
        preStopAdmission=accepted admittedAfterStopRan=yes postStopAdmission=refused \
        heldAfter=0 stopping=yes || return 1
      ;;
    LH4)
      expect_pairs nestedOwnerDrive=ok foreignStartedBeforeRelease=yes foreignDrive=ok \
        sessionReleased=yes postReleaseDrive=ok errors=none || return 1
      ;;
    *)
      CHECK_ERROR="unknown case $case_id"
      return 1
      ;;
  esac
  return 0
}

# check_record <case> <line>: structural shape then the case's parsed relations. Returns 0/1 with CHECK_ERROR.
check_record() {
  local case_id="$1" line="$2"
  check_record_structural "$case_id" "$line" || return 1
  check_case_relations "$case_id"
}

run_parser_selftest() {
  local c line expected rejected=0
  for c in LH1 LH2 LH3 LH4; do
    line="$(canonical_record_for "$c")"
    expected="$(expected_fields_for "$c")"
    if ! check_record_structural "$c" "$line"; then
      setup_error "PARSER: canonical $c record rejected structurally: $CHECK_ERROR" "line=[$line]"
    fi
    if ! check_case_relations "$c"; then
      setup_error "PARSER: canonical $c record rejected by relations: $CHECK_ERROR" "line=[$line]"
    fi
  done

  local pwc4="record:publicwake|case=PWC4|sharedParkReturned=1|sharedItem=11|localParkReturned=1|localItem=33|pinnedParkReturned=1|pinnedItem=22|pinnedBroadcastDelta=1|waitForWorkWoken=1"
  if ! parse_record_line "$pwc4" "$pwc4_prefix" "$pwc4_case" "$pwc4_fields"; then
    setup_error "PARSER: existing PWC4 record shape rejected by the same reader: $PARSE_ERROR" "line=[$pwc4]"
  fi
  local pair key want
  for pair in sharedParkReturned=1 sharedItem=11 localParkReturned=1 localItem=33 \
      pinnedParkReturned=1 pinnedItem=22 pinnedBroadcastDelta=1 waitForWorkWoken=1; do
    key="${pair%%=*}"
    want="${pair#*=}"
    if [ "${REC[$key]-}" != "$want" ]; then
      setup_error "PARSER: PWC4 detector control bound $key=${REC[$key]-}, expected $want" "line=[$pwc4]"
    fi
  done

  local lh1 lh2 lh3 lh4
  lh1="$(canonical_record_for LH1)"
  lh2="$(canonical_record_for LH2)"
  lh3="$(canonical_record_for LH3)"
  lh4="$(canonical_record_for LH4)"

  expect_reject_structural() {
    local name="$1" case_id="$2" candidate="$3" fields
    fields="$(expected_fields_for "$case_id")"
    if parse_record_line "$candidate" "$prefix" "$case_id" "$fields"; then
      setup_error "PARSER: near-miss '$name' accepted by the record detector" "line=[$candidate]"
    fi
    rejected=$((rejected + 1))
  }

  expect_reject_relation() {
    local name="$1" case_id="$2" candidate="$3" fields
    fields="$(expected_fields_for "$case_id")"
    if ! parse_record_line "$candidate" "$prefix" "$case_id" "$fields"; then
      setup_error "PARSER: relation near-miss '$name' did not parse structurally: $PARSE_ERROR" "line=[$candidate]"
    fi
    if check_case_relations "$case_id"; then
      setup_error "PARSER: relation near-miss '$name' accepted by the relation checker" "line=[$candidate]"
    fi
    rejected=$((rejected + 1))
  }

  local mut
  mut="${lh1/|ownerCycles=32/}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build missing-field mutation"
  expect_reject_structural "missing-field" LH1 "$mut"
  expect_reject_structural "extra-field" LH1 "$lh1|extra=1"
  expect_reject_structural "duplicate-field" LH1 "$lh1|ownerCycles=32"
  mut="${lh1/|ownerCycles=32|completed=96/|completed=96|ownerCycles=32}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build reordered-field mutation"
  expect_reject_structural "reordered-fields" LH1 "$mut"
  mut="${lh1/case=LH1/case=LH2}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build wrong-case mutation"
  expect_reject_structural "wrong-case-id" LH1 "$mut"
  mut="${lh1/|case=/case=}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build malformed-delimiter mutation"
  expect_reject_structural "malformed-delimiter" LH1 "$mut"
  expect_reject_structural "trailing-delimiter" LH1 "$lh1|"
  mut="${lh1/ownerCycles=32/ownerCycles=}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build empty-value mutation"
  expect_reject_structural "empty-value" LH1 "$mut"
  mut="${lh1/ownerCycles=32/ownerCycles=3=2}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build extra-eq mutation"
  expect_reject_structural "extra-eq" LH1 "$mut"
  mut="${lh1/ownerCycles=32/ownerCycles=3 2}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build whitespace mutation"
  expect_reject_structural "whitespace-value" LH1 "$mut"
  mut="${lh1/ownerCycles=32/ownerCycles=31}"
  [ "$mut" != "$lh1" ] || setup_error "PARSER: could not build wrong-ownerCycles mutation"
  expect_reject_relation "wrong-ownerCycles" LH1 "$mut"
  mut="${lh2/heldAfter=0/heldAfter=1}"
  [ "$mut" != "$lh2" ] || setup_error "PARSER: could not build wrong-heldAfter mutation"
  expect_reject_relation "wrong-heldAfter" LH2 "$mut"
  mut="${lh4/errors=none/errors=none,oops}"
  if [ "$mut" != "$lh4" ]; then
    # comma is syntax-valid; this relation still rejects because errors must be none
    expect_reject_relation "wrong-errors" LH4 "$mut"
  fi

  printf 'lock-executor-hotpath-contract: PARSER ok: accepted 4 canonical records and the PWC4 record shape; rejected %d near-misses\n' "$rejected"
}

ensure_controls_built() {
  if [ "$CONTROLS_BUILT" -eq 1 ]; then return 0; fi
  local out="" status=0
  out="$(timeout "$build_watchdog" lake build controls 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "lake build controls did not finish within ${build_watchdog}s (build watchdog)" "$out"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "lake build controls exited $status" "$out"
  fi
  CONTROLS_BUILT=1
}

run_one_case() {
  local case_id="$1" out="" status=0 n rec expected mutated
  ensure_controls_built
  out="$(timeout "$watchdog" lake exe controls --lock-hotpath "$case_id" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$case_id: controls did not finish within ${watchdog}s (watchdog)" "$out"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$case_id: controls exited $status before the record (setup/control failure)" "$out"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<< "$out"; then
    setup_error "$case_id: the control did not print its baseline header" "$out"
  fi
  n="$(printf '%s\n' "$out" | grep -c "^record:lockhotpath|case=${case_id}|" || true)"
  if [ "$n" -eq 0 ]; then
    setup_error "$case_id: missing record:lockhotpath|case=${case_id}| line" "$out"
  fi
  if [ "$n" -gt 1 ]; then
    setup_error "$case_id: expected exactly one record:lockhotpath|case=${case_id}| line, saw $n" "$out"
  fi
  rec="$(printf '%s\n' "$out" | grep "^record:lockhotpath|case=${case_id}|" | head -n 1)"
  if ! check_record_structural "$case_id" "$rec"; then
    setup_error "$case_id: malformed record: $CHECK_ERROR" "record=[$rec]"
  fi
  if ! check_case_relations "$case_id"; then
    assertion_failed "$case_id Then: $CHECK_ERROR" "record=[$rec]"
  fi
  expected="$(expected_fields_for "$case_id")"
  mutated="$(printf '%s' "$rec" | sed 's/|[^|]*$//')"
  if [ "$mutated" = "$rec" ]; then
    setup_error "$case_id: detector control could not remove the final field" "record=[$rec]"
  fi
  if parse_record_line "$mutated" "$prefix" "$case_id" "$expected"; then
    setup_error "$case_id: detector control accepted a final-field-removed copy of the live record" "record=[$mutated]"
  fi
  printf '%s: Then holds — %s\n' "$case_id" "$rec"
}

if [ "$scenario" = "PARSER" ]; then
  run_parser_selftest
  exit 0
fi

run_parser_selftest

if [ "$scenario" = "all" ]; then
  for c in LH1 LH2 LH3 LH4; do
    run_one_case "$c"
  done
  exit 0
fi

run_one_case "$scenario"
exit 0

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
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh LH5
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh LH6
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh EVIDENCE
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh SCOPE
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh all
#
# The shell builds `controls` once, runs the strict record-detector self-test (accepting the six canonical
# LH records and the PWC4 record shape, rejecting structural and relational near-misses), then invokes
# `lake exe controls --lock-hotpath <case>` under an external watchdog. Each live record must print exactly one
# line after the controls baseline header, in the exact field order below, and satisfy the case's relations.
#
# `EVIDENCE` reads the committed bench/results records, docs/PERFORMANCE.md §19 and the parameterized harness
# instead of building or running `controls`; it checks the documented measurement/evidence claims and historical
# §1-§17 boundary without git or a live clock. `SCOPE` pins the protected-file hashes, the unchanged submission
# wake count, absence of the removed default-driver hooks, and - when `.git` metadata is present - the changed
# path allowlist against the base commit (the exact 115-entry union of the 11 original L256 paths plus
# LeanIn/Runtime/Basic.lean, the 16 merged release/0.26.0 and authorized integration paths, the 4
# stop-drain-owned paths, the 55 baseline branch paths already changed at base eece636, the 14 E276
# evidence paths and the 14 P280 evidence paths); without `.git`
# metadata it runs the file
# and symbol checks only.
#
# Exit status: 0 the scenario's Then and all same-run controls hold (for EVIDENCE, every evidence assertion holds);
# 1 the selected scenario's Then fails on its record fields, relations or evidence content; 2 setup before the
# Then - build/executable failure, watchdog, unknown selector, absent/repeated/malformed record, field, file or
# section, or a failed detector control. A timeout is setup, never the Then.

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
readonly evidence_base_full="c4373a601aeeeda8db413209c01520cfdc202e79"
readonly evidence_final_full="14a0ea4db97f4f99762118013ded8914520e82e8"
readonly evidence_raw="bench/results/lock-hotpath-14a0ea4.txt"
readonly evidence_sidecar="bench/results/campaign-lock-hotpath-14a0ea4.md"
readonly evidence_harness="bench/results/lock-hotpath-harness-14a0ea4.sh"
readonly evidence_docs="docs/PERFORMANCE.md"
readonly evidence_docs_prefix_sha256="ee5d72c559d0c335544de58b9df69bae8ebd0ce5ef1656f9c23f79615106ebdd"
readonly scope_base_full="c4373a601aeeeda8db413209c01520cfdc202e79"
readonly scope_netuv="c/netuv.c"
readonly scope_io="LeanIn/Runtime/Io.lean"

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
  PARSER | LH1 | LH2 | LH3 | LH4 | LH5 | LH6 | EVIDENCE | SCOPE | all) ;;
  *)
    setup_error "usage: $0 PARSER|LH1|LH2|LH3|LH4|LH5|LH6|EVIDENCE|SCOPE|all" \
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
    LH5) printf '%s' "case offLaneParked offLaneValue offLaneDelivered onLanePushAccepted onLaneDelivered onLaneValue stoppedAdmission stoppedDelivered heldAfter parkedAfter stopping" ;;
    LH6) printf '%s' "case multiCarrierWorkers sharedRounds sharedDispatchDelivered sharedDispatchValue sharedDispatchValuesMatch parkedBeforeShared wakeSentinel wakeDelivered ownerLaneParked ownerLaneAdmission ownerLaneValue ownerLaneDelivered ownerLaneBroadcastDelta stopPreAdmission stopPreDelivered stopPostAdmission stopPostDelivered stopPostRegister stopHookDrained stopHookValue canceledHookDrained channelParkedBeforeClose channelCloseValue channelCloseResult heldAfter parkedAfter stopping" ;;
    *) return 1 ;;
  esac
}

canonical_record_for() {
  case "$1" in
    LH1) printf '%s' "record:lockhotpath|case=LH1|ownerCycles=32|completed=96|valuesMatch=yes|channelRounds=32|channelValuesMatch=yes|twoCarrierCompleted=16|heldAfter=0|parkedAfter=0|stopping=no" ;;
    LH2) printf '%s' "record:lockhotpath|case=LH2|localParkedBeforePush=yes|localValue=41|sharedParkedBeforePush=yes|sharedValue=42|cycles=2|heldAfter=0|parkedAfter=0" ;;
    LH3) printf '%s' "record:lockhotpath|case=LH3|parkedBeforeClose=yes|receiverResult=closed|closeWokeReceiver=yes|preStopAdmission=accepted|admittedAfterStopRan=yes|postStopAdmission=refused|heldAfter=0|stopping=yes" ;;
    LH4) printf '%s' "record:lockhotpath|case=LH4|nestedOwnerDrive=ok|foreignStartedBeforeRelease=yes|foreignDrive=ok|sessionReleased=yes|postReleaseDrive=ok|errors=none" ;;
    LH5) printf '%s' "record:lockhotpath|case=LH5|offLaneParked=yes|offLaneValue=71|offLaneDelivered=1|onLanePushAccepted=yes|onLaneDelivered=1|onLaneValue=72|stoppedAdmission=refused|stoppedDelivered=0|heldAfter=0|parkedAfter=0|stopping=yes" ;;
    LH6) printf '%s' "record:lockhotpath|case=LH6|multiCarrierWorkers=4|sharedRounds=8|sharedDispatchDelivered=8|sharedDispatchValue=102|sharedDispatchValuesMatch=yes|parkedBeforeShared=yes|wakeSentinel=101|wakeDelivered=1|ownerLaneParked=yes|ownerLaneAdmission=accepted|ownerLaneValue=103|ownerLaneDelivered=1|ownerLaneBroadcastDelta=1|stopPreAdmission=accepted|stopPreDelivered=1|stopPostAdmission=refused|stopPostDelivered=0|stopPostRegister=none|stopHookDrained=1|stopHookValue=104|canceledHookDrained=0|channelParkedBeforeClose=yes|channelCloseValue=105|channelCloseResult=closed|heldAfter=0|parkedAfter=0|stopping=yes" ;;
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
    LH5)
      local k
      for k in offLaneValue offLaneDelivered onLaneDelivered onLaneValue stoppedDelivered heldAfter parkedAfter; do
        numeric_field "$k" || return 1
      done
      local off_value=$((10#${REC[offLaneValue]}))
      local on_value=$((10#${REC[onLaneValue]}))
      if [ "$off_value" -eq "$on_value" ]; then
        CHECK_ERROR="offLaneValue=$off_value equals onLaneValue=$on_value, expected distinct sentinels"; return 1
      fi
      expect_pairs offLaneParked=yes offLaneValue=71 offLaneDelivered=1 \
        onLanePushAccepted=yes onLaneDelivered=1 onLaneValue=72 \
        stoppedAdmission=refused stoppedDelivered=0 heldAfter=0 parkedAfter=0 stopping=yes || return 1
      ;;
    LH6)
      local k
      for k in multiCarrierWorkers sharedRounds sharedDispatchDelivered sharedDispatchValue \
          wakeSentinel wakeDelivered ownerLaneValue ownerLaneDelivered ownerLaneBroadcastDelta \
          stopPreDelivered stopPostDelivered stopHookDrained stopHookValue canceledHookDrained \
          channelCloseValue heldAfter parkedAfter; do
        numeric_field "$k" || return 1
      done
      local workers_v=$((10#${REC[multiCarrierWorkers]}))
      local rounds_v=$((10#${REC[sharedRounds]}))
      local delivered_v=$((10#${REC[sharedDispatchDelivered]}))
      if [ "$workers_v" -ne 4 ]; then
        CHECK_ERROR="multiCarrierWorkers=$workers_v, expected requested 4"; return 1
      fi
      if [ "$rounds_v" -ne 8 ]; then
        CHECK_ERROR="sharedRounds=$rounds_v, expected requested 8"; return 1
      fi
      if [ "$delivered_v" -ne "$rounds_v" ]; then
        CHECK_ERROR="sharedDispatchDelivered=$delivered_v, expected sharedRounds=$rounds_v"; return 1
      fi
      local wake_v=$((10#${REC[wakeSentinel]}))
      local shared_v=$((10#${REC[sharedDispatchValue]}))
      local owner_v=$((10#${REC[ownerLaneValue]}))
      local hook_v=$((10#${REC[stopHookValue]}))
      local channel_v=$((10#${REC[channelCloseValue]}))
      if [ "$wake_v" -ne 101 ]; then
        CHECK_ERROR="wakeSentinel=$wake_v, expected 101"; return 1
      fi
      if [ "$shared_v" -ne 102 ]; then
        CHECK_ERROR="sharedDispatchValue=$shared_v, expected 102"; return 1
      fi
      if [ "$owner_v" -ne 103 ]; then
        CHECK_ERROR="ownerLaneValue=$owner_v, expected 103"; return 1
      fi
      if [ "$hook_v" -ne 104 ]; then
        CHECK_ERROR="stopHookValue=$hook_v, expected 104"; return 1
      fi
      if [ "$channel_v" -ne 105 ]; then
        CHECK_ERROR="channelCloseValue=$channel_v, expected 105"; return 1
      fi
      if [ "$wake_v" -eq "$shared_v" ] || [ "$wake_v" -eq "$owner_v" ] || \
         [ "$wake_v" -eq "$hook_v" ] || [ "$wake_v" -eq "$channel_v" ] || \
         [ "$shared_v" -eq "$owner_v" ] || [ "$shared_v" -eq "$hook_v" ] || \
         [ "$shared_v" -eq "$channel_v" ] || [ "$owner_v" -eq "$hook_v" ] || \
         [ "$owner_v" -eq "$channel_v" ] || [ "$hook_v" -eq "$channel_v" ]; then
        CHECK_ERROR="phase sentinels are not distinct"; return 1
      fi
      if [ "$((10#${REC[wakeDelivered]}))" -ne 1 ]; then
        CHECK_ERROR="wakeDelivered=${REC[wakeDelivered]}, expected 1"; return 1
      fi
      if [ "$((10#${REC[ownerLaneDelivered]}))" -ne 1 ]; then
        CHECK_ERROR="ownerLaneDelivered=${REC[ownerLaneDelivered]}, expected 1"; return 1
      fi
      if [ "$((10#${REC[ownerLaneBroadcastDelta]}))" -ne 1 ]; then
        CHECK_ERROR="ownerLaneBroadcastDelta=${REC[ownerLaneBroadcastDelta]}, expected 1"; return 1
      fi
      if [ "$((10#${REC[stopPreDelivered]}))" -ne 1 ]; then
        CHECK_ERROR="stopPreDelivered=${REC[stopPreDelivered]}, expected 1"; return 1
      fi
      if [ "$((10#${REC[stopPostDelivered]}))" -ne 0 ]; then
        CHECK_ERROR="stopPostDelivered=${REC[stopPostDelivered]}, expected 0"; return 1
      fi
      if [ "$((10#${REC[stopHookDrained]}))" -ne 1 ]; then
        CHECK_ERROR="stopHookDrained=${REC[stopHookDrained]}, expected 1"; return 1
      fi
      if [ "$((10#${REC[canceledHookDrained]}))" -ne 0 ]; then
        CHECK_ERROR="canceledHookDrained=${REC[canceledHookDrained]}, expected 0"; return 1
      fi
      if [ "${REC[stopPreAdmission]}" = "${REC[stopPostAdmission]}" ]; then
        CHECK_ERROR="stopPreAdmission and stopPostAdmission are both ${REC[stopPreAdmission]}, expected accepted/refused"
        return 1
      fi
      expect_pairs sharedDispatchValuesMatch=yes parkedBeforeShared=yes ownerLaneParked=yes \
        ownerLaneAdmission=accepted stopPreAdmission=accepted stopPostAdmission=refused \
        stopPostRegister=none channelParkedBeforeClose=yes channelCloseResult=closed \
        heldAfter=0 parkedAfter=0 stopping=yes || return 1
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
  for c in LH1 LH2 LH3 LH4 LH5 LH6; do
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

  local lh1 lh2 lh3 lh4 lh5 lh6
  lh1="$(canonical_record_for LH1)"
  lh2="$(canonical_record_for LH2)"
  lh3="$(canonical_record_for LH3)"
  lh4="$(canonical_record_for LH4)"
  lh5="$(canonical_record_for LH5)"
  lh6="$(canonical_record_for LH6)"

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
  mut="${lh5/|offLaneDelivered=1/}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 missing-field mutation"
  expect_reject_structural "LH5-missing-field" LH5 "$mut"
  expect_reject_structural "LH5-extra-field" LH5 "$lh5|extra=1"
  mut="${lh5/|offLaneValue=71|offLaneDelivered=1/|offLaneDelivered=1|offLaneValue=71}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 reordered-field mutation"
  expect_reject_structural "LH5-reordered-fields" LH5 "$mut"
  mut="${lh5/offLaneParked=yes/offLaneParked=no}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong offLaneParked mutation"
  expect_reject_relation "LH5-wrong-offLaneParked" LH5 "$mut"
  mut="${lh5/offLaneValue=71/offLaneValue=70}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong offLaneValue mutation"
  expect_reject_relation "LH5-wrong-offLaneValue" LH5 "$mut"
  mut="${lh5/offLaneValue=71/offLaneValue=72}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 duplicate-sentinel mutation"
  expect_reject_relation "LH5-duplicate-sentinel" LH5 "$mut"
  mut="${lh5/offLaneDelivered=1/offLaneDelivered=0}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong offLaneDelivered mutation"
  expect_reject_relation "LH5-wrong-offLaneDelivered" LH5 "$mut"
  mut="${lh5/onLanePushAccepted=yes/onLanePushAccepted=no}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong onLanePushAccepted mutation"
  expect_reject_relation "LH5-wrong-onLanePushAccepted" LH5 "$mut"
  mut="${lh5/onLaneDelivered=1/onLaneDelivered=2}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong onLaneDelivered mutation"
  expect_reject_relation "LH5-wrong-onLaneDelivered" LH5 "$mut"
  mut="${lh5/onLaneValue=72/onLaneValue=71}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong onLaneValue mutation"
  expect_reject_relation "LH5-wrong-onLaneValue" LH5 "$mut"
  mut="${lh5/stoppedAdmission=refused/stoppedAdmission=accepted}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong stoppedAdmission mutation"
  expect_reject_relation "LH5-wrong-stoppedAdmission" LH5 "$mut"
  mut="${lh5/stoppedDelivered=0/stoppedDelivered=1}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong stoppedDelivered mutation"
  expect_reject_relation "LH5-wrong-stoppedDelivered" LH5 "$mut"
  mut="${lh5/heldAfter=0/heldAfter=1}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong heldAfter mutation"
  expect_reject_relation "LH5-wrong-heldAfter" LH5 "$mut"
  mut="${lh5/parkedAfter=0/parkedAfter=1}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong parkedAfter mutation"
  expect_reject_relation "LH5-wrong-parkedAfter" LH5 "$mut"
  mut="${lh5/stopping=yes/stopping=no}"
  [ "$mut" != "$lh5" ] || setup_error "PARSER: could not build LH5 wrong stopping mutation"
  expect_reject_relation "LH5-wrong-stopping" LH5 "$mut"
  mut="${lh6/|ownerLaneDelivered=1/}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 missing-field mutation"
  expect_reject_structural "LH6-missing-field" LH6 "$mut"
  expect_reject_structural "LH6-extra-field" LH6 "$lh6|extra=1"
  mut="${lh6/|ownerLaneValue=103|ownerLaneDelivered=1/|ownerLaneDelivered=1|ownerLaneValue=103}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 reordered-field mutation"
  expect_reject_structural "LH6-reordered-fields" LH6 "$mut"
  mut="${lh6/multiCarrierWorkers=4/multiCarrierWorkers=3}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong workers mutation"
  expect_reject_relation "LH6-wrong-workers" LH6 "$mut"
  mut="${lh6/sharedRounds=8/sharedRounds=7}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong rounds mutation"
  expect_reject_relation "LH6-wrong-rounds" LH6 "$mut"
  mut="${lh6/sharedDispatchDelivered=8/sharedDispatchDelivered=7}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong shared delivered mutation"
  expect_reject_relation "LH6-wrong-shared-delivered" LH6 "$mut"
  mut="${lh6/sharedDispatchValuesMatch=yes/sharedDispatchValuesMatch=no}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong shared match mutation"
  expect_reject_relation "LH6-wrong-shared-match" LH6 "$mut"
  mut="${lh6/sharedDispatchValue=102/sharedDispatchValue=101}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong shared sentinel mutation"
  expect_reject_relation "LH6-wrong-shared-sentinel" LH6 "$mut"
  mut="${lh6/wakeSentinel=101/wakeSentinel=102}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 duplicate wake sentinel mutation"
  expect_reject_relation "LH6-duplicate-wake-sentinel" LH6 "$mut"
  mut="${lh6/wakeDelivered=1/wakeDelivered=2}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong wake delivered mutation"
  expect_reject_relation "LH6-wrong-wake-delivered" LH6 "$mut"
  mut="${lh6/parkedBeforeShared=yes/parkedBeforeShared=no}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong parked mutation"
  expect_reject_relation "LH6-wrong-parkedBeforeShared" LH6 "$mut"
  mut="${lh6/ownerLaneParked=yes/ownerLaneParked=no}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong owner lane parked mutation"
  expect_reject_relation "LH6-wrong-ownerLaneParked" LH6 "$mut"
  mut="${lh6/ownerLaneAdmission=accepted/ownerLaneAdmission=refused}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong owner lane admission mutation"
  expect_reject_relation "LH6-wrong-ownerLaneAdmission" LH6 "$mut"
  mut="${lh6/ownerLaneValue=103/ownerLaneValue=104}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 duplicate owner lane sentinel mutation"
  expect_reject_relation "LH6-duplicate-owner-lane-sentinel" LH6 "$mut"
  mut="${lh6/ownerLaneDelivered=1/ownerLaneDelivered=2}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong owner lane delivered mutation"
  expect_reject_relation "LH6-wrong-ownerLaneDelivered" LH6 "$mut"
  mut="${lh6/ownerLaneBroadcastDelta=1/ownerLaneBroadcastDelta=0}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong broadcast delta mutation"
  expect_reject_relation "LH6-wrong-broadcast-delta" LH6 "$mut"
  mut="${lh6/stopPreAdmission=accepted/stopPreAdmission=refused}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong pre-stop admission mutation"
  expect_reject_relation "LH6-wrong-stopPreAdmission" LH6 "$mut"
  mut="${lh6/stopPreDelivered=1/stopPreDelivered=0}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong pre-stop delivered mutation"
  expect_reject_relation "LH6-wrong-stopPreDelivered" LH6 "$mut"
  mut="${lh6/stopPostAdmission=refused/stopPostAdmission=accepted}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong post-stop admission mutation"
  expect_reject_relation "LH6-wrong-stopPostAdmission" LH6 "$mut"
  mut="${lh6/stopPostDelivered=0/stopPostDelivered=1}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong post-stop delivered mutation"
  expect_reject_relation "LH6-wrong-stopPostDelivered" LH6 "$mut"
  mut="${lh6/stopPostRegister=none/stopPostRegister=some}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong post-stop register mutation"
  expect_reject_relation "LH6-wrong-stopPostRegister" LH6 "$mut"
  mut="${lh6/stopHookDrained=1/stopHookDrained=0}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong stop hook drained mutation"
  expect_reject_relation "LH6-wrong-stopHookDrained" LH6 "$mut"
  mut="${lh6/stopHookValue=104/stopHookValue=103}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 duplicate stop hook sentinel mutation"
  expect_reject_relation "LH6-duplicate-stop-hook-sentinel" LH6 "$mut"
  mut="${lh6/canceledHookDrained=0/canceledHookDrained=1}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong canceled hook mutation"
  expect_reject_relation "LH6-wrong-canceledHookDrained" LH6 "$mut"
  mut="${lh6/channelParkedBeforeClose=yes/channelParkedBeforeClose=no}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong channel parked mutation"
  expect_reject_relation "LH6-wrong-channelParkedBeforeClose" LH6 "$mut"
  mut="${lh6/channelCloseValue=105/channelCloseValue=104}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 duplicate channel sentinel mutation"
  expect_reject_relation "LH6-duplicate-channel-sentinel" LH6 "$mut"
  mut="${lh6/channelCloseResult=closed/channelCloseResult=value}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong channel result mutation"
  expect_reject_relation "LH6-wrong-channelCloseResult" LH6 "$mut"
  mut="${lh6/heldAfter=0/heldAfter=1}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong heldAfter mutation"
  expect_reject_relation "LH6-wrong-heldAfter" LH6 "$mut"
  mut="${lh6/parkedAfter=0/parkedAfter=1}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong parkedAfter mutation"
  expect_reject_relation "LH6-wrong-parkedAfter" LH6 "$mut"
  mut="${lh6/stopping=yes/stopping=no}"
  [ "$mut" != "$lh6" ] || setup_error "PARSER: could not build LH6 wrong stopping mutation"
  expect_reject_relation "LH6-wrong-stopping" LH6 "$mut"

  printf 'lock-executor-hotpath-contract: PARSER ok: accepted 6 canonical records and the PWC4 record shape; rejected %d near-misses\n' "$rejected"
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
  if [ "$case_id" = "LH5" ]; then
    printf '%s: focused-alternative check holds — %s\n' "$case_id" "$rec"
  else
    printf '%s: Then holds — %s\n' "$case_id" "$rec"
  fi
}

evidence_require_file() {
  local path="$1"
  if [ ! -f "$path" ]; then
    setup_error "EVIDENCE: required file is missing: $path"
  fi
  if [ ! -r "$path" ]; then
    setup_error "EVIDENCE: required file is unreadable: $path"
  fi
  if [ ! -s "$path" ]; then
    setup_error "EVIDENCE: required file is empty: $path"
  fi
}

evidence_expect_literal() {
  local name="$1" haystack="$2" needle="$3"
  if ! grep -Fq -- "$needle" <<< "$haystack"; then
    assertion_failed "$name does not contain required literal [$needle]"
  fi
}

evidence_expect_absent() {
  local name="$1" haystack="$2" needle="$3"
  if grep -Fq -- "$needle" <<< "$haystack"; then
    assertion_failed "$name contains forbidden literal [$needle]"
  fi
}

evidence_expect_regex() {
  local name="$1" haystack="$2" pattern="$3"
  if ! grep -Eq -- "$pattern" <<< "$haystack"; then
    assertion_failed "$name does not match required pattern [$pattern]"
  fi
}

evidence_expect_regex_i() {
  local name="$1" haystack="$2" pattern="$3"
  if ! grep -Eiq -- "$pattern" <<< "$haystack"; then
    assertion_failed "$name does not match required pattern (case-insensitive) [$pattern]"
  fi
}

evidence_expect_absent_regex_i() {
  local name="$1" haystack="$2" pattern="$3"
  local hits
  hits="$(grep -Ein -- "$pattern" <<< "$haystack" || true)"
  if [ -n "$hits" ]; then
    assertion_failed "$name matches forbidden pattern (case-insensitive) [$pattern]" "$hits"
  fi
}

evidence_expect_min_matching_lines() {
  local name="$1" haystack="$2" needle="$3" min="$4" count
  count="$(grep -Fc -- "$needle" <<< "$haystack" || true)"
  if [ "$count" -lt "$min" ]; then
    assertion_failed "$name contains [$needle] on $count line(s), expected at least $min"
  fi
}

evidence_check_symbol_calls() {
  local name="$1" block="$2" symbol="$3" want="$4"
  local lines count
  lines="$(grep -E "^SELF_CALLS ${symbol} sym=${symbol} selfIr=[0-9]+ calls=" <<< "$block" || true)"
  count="$(printf '%s\n' "$lines" | grep -c . || true)"
  if [ "$count" -ne 1 ]; then
    setup_error "EVIDENCE: malformed raw record: $name has $count SELF_CALLS $symbol line(s), expected exactly 1"
  fi
  if ! grep -Eq "^SELF_CALLS ${symbol} sym=${symbol} selfIr=[0-9]+ calls=${want}([[:space:]]|$)" <<< "$lines"; then
    assertion_failed "raw record $name $symbol call count is not $want" "line=[$lines]"
  fi
}

evidence_commas() {
  awk -v n="$1" 'BEGIN {
    s = n; out = "";
    while (length(s) > 3) {
      out = "," substr(s, length(s) - 2) out;
      s = substr(s, 1, length(s) - 3);
    }
    print s out;
  }'
}

evidence_commas_decimal() {
  local value="$1" int_part frac_part
  int_part="${value%%.*}"
  if [ "$int_part" = "$value" ]; then
    evidence_commas "$int_part"
    return
  fi
  frac_part="${value#*.}"
  printf '%s.%s\n' "$(evidence_commas "$int_part")" "$frac_part"
}

evidence_raw_perf_block() {
  local section="$1" label="$2"
  EVIDENCE_BLOCK="$(awk -v h="#### $label" 'found && /^#### /{exit} $0==h{found=1;next} found{print}' <<< "$section")"
  if [ -z "$EVIDENCE_BLOCK" ]; then
    setup_error "EVIDENCE: malformed raw record: missing perf report block #### $label"
  fi
}

evidence_raw_perf_samples() {
  local block="$1" label="$2" line
  line="$(grep -E '^\[ perf record: .*\([0-9][0-9]* samples\) \]$' <<< "$block" | head -n 1 || true)"
  if [ -z "$line" ]; then
    setup_error "EVIDENCE: malformed raw record: $label has no perf sample-count row"
  fi
  EVIDENCE_VALUE="$(sed -n 's/.*(\([0-9][0-9]*\) samples).*/\1/p' <<< "$line")"
  if [ -z "$EVIDENCE_VALUE" ]; then
    setup_error "EVIDENCE: malformed raw record: $label sample-count row is unparsable"
  fi
}

evidence_raw_perf_rps() {
  local section="$1" label="$2" line
  line="$(grep -E "^label=${label} " <<< "$section" | head -n 1 || true)"
  if [ -z "$line" ]; then
    setup_error "EVIDENCE: malformed raw record: no §2.1 metadata line label=$label"
  fi
  EVIDENCE_VALUE="$(sed -n 's/.*|rps=\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' <<< "$line")"
  if [ -z "$EVIDENCE_VALUE" ]; then
    setup_error "EVIDENCE: malformed raw record: $label metadata has no rps value"
  fi
}

evidence_raw_perf_pct() {
  local block="$1" symbol="$2" label="$3" line
  line="$(grep -E "^[[:space:]]+[0-9][0-9.]*% .* \[\.\] ${symbol}(@@[^ ]*)?$" <<< "$block" | head -n 1 || true)"
  if [ -z "$line" ]; then
    setup_error "EVIDENCE: malformed raw record: $label has no perf row for $symbol"
  fi
  EVIDENCE_VALUE="$(sed -n 's/^[[:space:]]*\([0-9][0-9.]*\)%.*/\1/p' <<< "$line")"
  if [ -z "$EVIDENCE_VALUE" ]; then
    setup_error "EVIDENCE: malformed raw record: $label $symbol row has no percentage"
  fi
}

evidence_number_word() {
  case "$1" in
    0) printf zero ;;
    1) printf one ;;
    2) printf two ;;
    3) printf three ;;
    4) printf four ;;
    5) printf five ;;
    6) printf six ;;
    7) printf seven ;;
    8) printf eight ;;
    9) printf nine ;;
    10) printf ten ;;
    *) printf '%s' "$1" ;;
  esac
}

evidence_raw_shape_block() {
  local section="$1" shape="$2"
  EVIDENCE_BLOCK="$(awk -v h="#### $shape" 'found && /^#### /{exit} $0==h{found=1;next} found{print}' <<< "$section")"
  if [ -z "$EVIDENCE_BLOCK" ]; then
    setup_error "EVIDENCE: malformed raw record: missing per-shape block #### $shape"
  fi
}

evidence_raw_total_ir() {
  local block="$1" name="$2" line
  line="$(grep -E '^TOTAL_IR=[0-9]+$' <<< "$block" | head -n 1 || true)"
  if [ -z "$line" ]; then
    setup_error "EVIDENCE: malformed raw record: $name has no TOTAL_IR row"
  fi
  EVIDENCE_VALUE="${line#TOTAL_IR=}"
}

evidence_raw_inclusive_ir() {
  local block="$1" row_prefix="$2" name="$3" line
  line="$(grep -E "^INCLUSIVE ${row_prefix} " <<< "$block" | head -n 1 || true)"
  if [ -z "$line" ]; then
    setup_error "EVIDENCE: malformed raw record: $name has no INCLUSIVE $row_prefix row"
  fi
  EVIDENCE_VALUE="$(sed -n 's/.* Ir=\([0-9][0-9]*\).*/\1/p' <<< "$line")"
  if [ -z "$EVIDENCE_VALUE" ]; then
    setup_error "EVIDENCE: malformed raw record: $name INCLUSIVE $row_prefix row has no Ir"
  fi
}

evidence_raw_self_calls_prefix() {
  local block="$1" row_prefix="$2" name="$3" line
  line="$(grep -E "^SELF_CALLS ${row_prefix} " <<< "$block" | head -n 1 || true)"
  if [ -z "$line" ]; then
    setup_error "EVIDENCE: malformed raw record: $name has no SELF_CALLS $row_prefix row"
  fi
  EVIDENCE_VALUE="$(sed -n 's/^SELF_CALLS [^ ]* sym=[^ ]* selfIr=[0-9][0-9]* calls=\([0-9][0-9]*\).*/\1/p' <<< "$line")"
  if [ -z "$EVIDENCE_VALUE" ]; then
    setup_error "EVIDENCE: malformed raw record: $name SELF_CALLS $row_prefix row has no calls"
  fi
}

evidence_require_row() {
  local name="$1" source="$2" label="$3" row
  row="$(grep -F -- "$label" <<< "$source" | head -n 1 || true)"
  if [ -z "$row" ]; then
    assertion_failed "$name table row is absent for label [$label]"
  fi
  EVIDENCE_ROW="$row"
}

evidence_pair_metrics() {
  local workers="$1" rounds="$2"
  local name="workers=$workers rounds=$rounds"
  local lines line_count v joined stats median min max
  lines="$(grep -E "^paircycle\|mode=async\|workers=${workers}\|conns=8\|rounds=${rounds}\|" "$evidence_raw" || true)"
  line_count="$(printf '%s\n' "$lines" | grep -c . || true)"
  if [ "$line_count" -ne 6 ]; then
    setup_error "EVIDENCE: malformed raw record: expected 6 paircycle rows for $name, saw $line_count"
  fi
  local -a vals=()
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    vals+=("$v")
  done < <(sed -n 's/.*headOverBase=\([0-9][0-9.]*\).*/\1/p' <<< "$lines")
  if [ "${#vals[@]}" -ne 6 ]; then
    setup_error "EVIDENCE: malformed raw record: expected 6 headOverBase values for $name, saw ${#vals[@]}"
  fi
  joined=""
  for v in "${vals[@]}"; do
    if [ -z "$joined" ]; then joined="$v"; else joined="$joined, $v"; fi
  done
  stats="$(printf '%s\n' "${vals[@]}" | LC_ALL=C sort -n | LC_ALL=C awk '{a[NR]=$1} END {printf "%.3f %.3f %.3f", (a[3]+a[4])/2, a[1], a[NR]}')"
  read -r median min max <<< "$stats"
  if [ -z "$median" ] || [ -z "$min" ] || [ -z "$max" ]; then
    setup_error "EVIDENCE: malformed raw record: could not compute paired statistics for $name"
  fi
  EVIDENCE_PAIR_RATIOS="$joined"
  EVIDENCE_PAIR_MEDIAN="$median"
  EVIDENCE_PAIR_RANGE="${min}–${max}"
}

evidence_expect_absent_with_control() {
  local name="$1" haystack="$2" present="$3" forbidden="$4"
  if ! grep -Fq -- "$present" <<< "$haystack"; then
    assertion_failed "$name absence-detector positive control [$present] is absent"
  fi
  if grep -Fq -- "$forbidden" <<< "$haystack"; then
    assertion_failed "$name contains forbidden literal [$forbidden] despite positive control [$present]"
  fi
}

evidence_expect_absent_regex_i_with_control() {
  local name="$1" haystack="$2" present_pattern="$3" forbidden_pattern="$4"
  if ! grep -Eiq -- "$present_pattern" <<< "$haystack"; then
    assertion_failed "$name absence-detector positive-control pattern [$present_pattern] is absent"
  fi
  local hits
  hits="$(grep -Ein -- "$forbidden_pattern" <<< "$haystack" || true)"
  if [ -n "$hits" ]; then
    assertion_failed "$name matches forbidden pattern (case-insensitive) [$forbidden_pattern]" "$hits"
  fi
}

scope_expect_lineset() {
  local file="$1" token="$2" want_count="$3" want_sha="$4" name="$5"
  if [ ! -f "$file" ]; then
    setup_error "SCOPE: required file is missing: $file"
  fi
  local count digest
  count="$(grep -Fc -- "$token" "$file" || true)"
  if ! [[ "$count" =~ ^[0-9]+$ ]]; then
    setup_error "SCOPE: could not count [$token] in $file"
  fi
  if [ "$count" -ne "$want_count" ]; then
    assertion_failed "SCOPE: $name count mismatch for [$token] in $file: got $count, expected $want_count"
  fi
  digest="$(grep -F -- "$token" "$file" | LC_ALL=C sort | sha256sum | cut -d' ' -f1)"
  if [ -z "$digest" ]; then
    setup_error "SCOPE: could not hash sorted lines for [$token] in $file"
  fi
  if [ "$digest" != "$want_sha" ]; then
    assertion_failed "SCOPE: $name sorted-line hash mismatch for [$token] in $file" \
      "expected=$want_sha" "observed=$digest"
  fi
}

scope_expect_zero_with_control() {
  local file="$1" token="$2" present="$3" name="$4" count
  if [ ! -f "$file" ]; then
    setup_error "SCOPE: required file is missing: $file"
  fi
  if ! grep -Fq -- "$present" "$file"; then
    assertion_failed "SCOPE: $name absence-detector positive control [$present] is absent from $file"
  fi
  count="$(grep -Fc -- "$token" "$file" || true)"
  if ! [[ "$count" =~ ^[0-9]+$ ]]; then
    setup_error "SCOPE: could not count [$token] in $file"
  fi
  if [ "$count" -ne 0 ]; then
    assertion_failed "SCOPE: $name expected [$token] absent from $file, saw $count matching line(s)"
  fi
}

scope_function_block() {
  local file="$1" which="$2"
  case "$which" in
    push_submit)
      SCOPE_BLOCK="$(awk '
/^static int push_submit\(/ { sig=$0; next }
sig != "" {
  if ($0 ~ /;$/) { sig=""; next }
  if ($0 ~ /\{/) {
    print sig; print;
    depth = gsub(/\{/, "{"); depth -= gsub(/\}/, "}");
    sig=""; infn=1; next
  }
  sig = sig ORS $0; next
}
infn { print; depth += gsub(/\{/, "{"); depth -= gsub(/\}/, "}");
       if (depth <= 0) exit }
' "$file")"
      ;;
    np_uv_ctx_writev_t)
      SCOPE_BLOCK="$(awk '
/^LEAN_EXPORT lean_object \*np_uv_ctx_writev_t\(/ {
  infn=1; print; depth = gsub(/\{/, "{"); depth -= gsub(/\}/, "}");
  next
}
infn { print; depth += gsub(/\{/, "{"); depth -= gsub(/\}/, "}");
       if (depth <= 0) exit }
' "$file")"
      ;;
    *)
      setup_error "SCOPE: unknown function block selector $which"
      ;;
  esac
  if [ -z "$SCOPE_BLOCK" ]; then
    setup_error "SCOPE: malformed source: $which function block not found in $file"
  fi
}

scope_lean_block() {
  local file="$1" fn="$2"
  SCOPE_BLOCK="$(awk -v fn="$fn" '
BEGIN {
  fnre = fn
  gsub(/\./, "\\.", fnre)
  pat = "^(private |protected |noncomputable )*(def|structure|inductive|opaque|abbrev) " fnre "([ (:{]|$)"
  started=0; n=0; last=0
}
!started {
  testline = $0
  sub(/^@\[[^]]*\][[:space:]]+/, "", testline)
  if (testline ~ pat) { started=1; n=1; a[1]=$0; last=1 }
  next
}
started {
  if ($0 !~ /^[[:space:]]*$/ && $0 !~ /^[[:space:]]/) exit
  n++; a[n]=$0; if ($0 !~ /^[[:space:]]*$/) last=n
}
END { if (!started) exit 1; for (i=1; i<=last; i++) print a[i] }
' "$file")"
  if [ -z "$SCOPE_BLOCK" ]; then
    setup_error "SCOPE: malformed source: Lean block not found for $fn in $file"
  fi
}

scope_c_block() {
  local file="$1" fn="$2"
  SCOPE_BLOCK="$(awk -v fn="$fn" '
function brace_delta(s,   a,b,t) {
  t=s; a=gsub(/\{/, "{", t)
  t=s; b=gsub(/\}/, "}", t)
  return a-b
}
function emit(   i) { for (i=1; i<=n; i++) print buf[i]; exit }
BEGIN { collecting=0; body=0; n=0; depth=0 }
{
  if (!collecting && !body) {
    if ($0 ~ /^(static|LEAN_EXPORT)[[:space:]]/ && index($0, fn "(") > 0) {
      collecting=1; n=1; buf[1]=$0
      if ($0 ~ /;$/ && index($0, "{") == 0) { collecting=0; n=0; next }
      if (index($0, "{") > 0) {
        body=1; collecting=0; depth=0
        for (i=1; i<=n; i++) depth += brace_delta(buf[i])
        if (depth <= 0) emit()
      }
      next
    }
    next
  }
  if (collecting) {
    n++; buf[n]=$0
    if (body == 0 && $0 ~ /;$/ && index($0, "{") == 0) { collecting=0; n=0; next }
    if (body == 0 && index($0, "{") > 0) {
      body=1; collecting=0; depth=0
      for (i=1; i<=n; i++) depth += brace_delta(buf[i])
      if (depth <= 0) emit()
      next
    }
    if (body == 1) {
      depth += brace_delta($0)
      if (depth <= 0) emit()
    }
    next
  }
  if (body == 1) {
    n++; buf[n]=$0
    depth += brace_delta($0)
    if (depth <= 0) emit()
    next
  }
}
' "$file")"
  if [ -z "$SCOPE_BLOCK" ]; then
    setup_error "SCOPE: malformed source: C block not found for $fn in $file"
  fi
}

run_scope_pin() {
  local i file expected digest
  local netuv_text io_text token async_count base_async_count
  local base_netuv diff_paths cached_paths head_paths other_paths changed_paths path git_checked
  local push_submit_sha writev_sha fn want_sha actual_sha
  local -a protected_files=(
    "LeanIn/Runtime/Basic.lean"
    "LeanIn/Task/Sync.lean"
    "LeanIn/Sched/OwnerCell.lean"
    "LeanIn/Sched/Pool.lean"
    "LeanIn/Runtime/Driver.lean"
    "LeanIn/Async.lean"
    "LeanIn/Task/Basic.lean"
    "LeanIn/Exe/DefuncEcho.lean"
    "c/pinned_cell.c"
    "c/sync_core.c"
  )
  local -a protected_hashes=(
    "3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede"
    "bbbb3da413e83de33fc592c9e45df52247353a6d1d4847e60747771e41449d3e"
    "cf6ba54c06989156281fc7af6792963ab1270e3ae40a780b013e28b0d12243c5"
    "739ce151f20483a361629eeb85be7d05a01bb0d5a05aeef7ea344b968fae4804"
    "b8bfb3239f91ae4e166eb3214c48f9b630b2be3f6465bfd61f2efbe471b1a3bc"
    "8640699e954b510c76f81248d15c5b302cebb2a2da1cb5869d8f2f022f4293c7"
    "b1c0b9f6e9780bd0785539ad3eecdd0bec81c9b91873cb24e42e77fd049dc388"
    "d4dc1d19cb2c2b0c5b35a5660bdfa32449f9e93dbac3fc129dcbf3eda831b1bc"
    "3e26dd2b34e1e2cfceed2d3cb544b78820ea98f93c4e297c3692164ae5466d2f"
    "1a41f7e415047c57e2257c0917dc1f13cf2d7a4bd83c7181cc99f8cce8d7036a"
  )
  local -a scope_forbidden=(
    "np_uv_default_driver"
    "np_uv_default_driver_enter"
    "np_uv_default_driver_leave"
  )
  if ! command -v sha256sum >/dev/null 2>&1; then
    setup_error "SCOPE: sha256sum is required for protected-file hash checks"
  fi
  for ((i = 0; i < ${#protected_files[@]}; i++)); do
    file="${protected_files[$i]}"
    expected="${protected_hashes[$i]}"
    if [ ! -f "$file" ]; then
      setup_error "SCOPE: protected file is missing: $file"
    fi
    if [ ! -r "$file" ]; then
      setup_error "SCOPE: protected file is unreadable: $file"
    fi
    digest="$(sha256sum -- "$file" | cut -d' ' -f1)"
    if [ -z "$digest" ]; then
      setup_error "SCOPE: could not hash protected file: $file"
    fi
    if [ "$digest" != "$expected" ]; then
      assertion_failed "SCOPE: protected file hash changed: $file" \
        "expected=$expected" "observed=$digest"
    fi
  done
  if [ ! -f "$scope_netuv" ]; then
    setup_error "SCOPE: required source file is missing: $scope_netuv"
  fi
  if [ ! -f "$scope_io" ]; then
    setup_error "SCOPE: required source file is missing: $scope_io"
  fi
  netuv_text="$(<"$scope_netuv")"
  io_text="$(<"$scope_io")"
  async_count="$(grep -c -- 'uv_async_send' "$scope_netuv" || true)"
  if ! [[ "$async_count" =~ ^[0-9]+$ ]]; then
    setup_error "SCOPE: could not count uv_async_send in $scope_netuv"
  fi
  if [ "$async_count" -ne 23 ]; then
    assertion_failed "SCOPE: $scope_netuv uv_async_send line count is $async_count, expected 23"
  fi
  if ! grep -Fq -- 'uv_async_send' <<< "$netuv_text"; then
    assertion_failed "SCOPE: absence-detector positive control uv_async_send is absent from $scope_netuv"
  fi
  if ! grep -Fq -- 'withDefaultLease' <<< "$io_text"; then
    assertion_failed "SCOPE: absence-detector positive control withDefaultLease is absent from $scope_io"
  fi
  for token in "${scope_forbidden[@]}"; do
    if grep -Fq -- "$token" <<< "$netuv_text"; then
      assertion_failed "SCOPE: $scope_netuv contains forbidden removed-driver token [$token]"
    fi
    if grep -Fq -- "$token" <<< "$io_text"; then
      assertion_failed "SCOPE: $scope_io contains forbidden removed-driver token [$token]"
    fi
  done
  scope_expect_lineset "$scope_netuv" "uv_async_send" 23 \
    "1c410eb6c0a10622c96f2975340b2957aeb671efa5e8aebd129a056bbd0b42b8" "submission wake uv_async_send"
  scope_expect_lineset "$scope_netuv" "direct" 236 \
    "4fff32526942face3d642c4d142517c3040641840876b8c8bd2cc09a27d36b2f" "D254 direct token"
  scope_expect_lineset "$scope_io" "direct" 212 \
    "9635e425ae4e45172841f16a3be07e71456ddb01c2e68d85119cfff9781e0019" "D254 direct token"
  scope_expect_lineset "$scope_io" "setDelivery" 15 \
    "bebf742704045d98b3a024b24e24b1f28a3521c56b374819f6185e042dae4bed" "D254 setDelivery token"
  scope_expect_lineset "$scope_netuv" "direct_entry_t" 12 \
    "a914c2d8a9fdb95430f66d17828603b73d7b3a50bdcf30abf18064a226166e44" "D254 direct_entry_t token"
  scope_expect_lineset "$scope_io" "npCtxDirectPoll" 2 \
    "b8f57fbce1ba70dee6891e23af7f2741b5896db16ae51de4cdadd1569edf4340" "D254 npCtxDirectPoll token"
  scope_expect_zero_with_control "$scope_io" "uv_async_send" "withDefaultLease" \
    "submission wake uv_async_send absence"
  scope_expect_zero_with_control "$scope_netuv" "setDelivery" "uv_async_send" \
    "D254 setDelivery absence"
  scope_function_block "$scope_netuv" push_submit
  push_submit_sha="$(printf '%s\n' "$SCOPE_BLOCK" | sha256sum | cut -d' ' -f1)"
  if [ "$push_submit_sha" != "72e7eb8f3e8d876985fd34f49a4b17f76cf4bcf79676d783b66849f1baca0739" ]; then
    assertion_failed "SCOPE: push_submit function block hash changed" \
      "expected=72e7eb8f3e8d876985fd34f49a4b17f76cf4bcf79676d783b66849f1baca0739" \
      "observed=$push_submit_sha"
  fi
  scope_function_block "$scope_netuv" np_uv_ctx_writev_t
  writev_sha="$(printf '%s\n' "$SCOPE_BLOCK" | sha256sum | cut -d' ' -f1)"
  if [ "$writev_sha" != "39c32dcc9f41cf1f9e883b0f5fd264ae844c74439e959972f31ae9f9b08cbe40" ]; then
    assertion_failed "SCOPE: np_uv_ctx_writev_t function block hash changed" \
      "expected=39c32dcc9f41cf1f9e883b0f5fd264ae844c74439e959972f31ae9f9b08cbe40" \
      "observed=$writev_sha"
  fi
  while IFS='|' read -r fn want_sha; do
    [ -n "$fn" ] || continue
    scope_lean_block "$scope_io" "$fn"
    actual_sha="$(printf '%s\n' "$SCOPE_BLOCK" | sha256sum | cut -d' ' -f1)"
    if [ "$actual_sha" != "$want_sha" ]; then
      assertion_failed "SCOPE: Lean D254 direct-route block hash changed: $fn" \
        "expected=$want_sha" "observed=$actual_sha"
    fi
  done <<'IODIRECT'
directStampMask|e35d9b676e8fe643e43fcf75999dacf8923802d3646e3e52c76209e48f11bde8
directNoDeadline|78d1cb5a694fb47005452336c9e310d0845b61f4b5ef7012e83b1573a222ca2b
isDirectTicket|b1daa6c7bb045b138282365a19bb88fb1a63fbc8f128aa066ff665e3158ad096
directOpRead|077cea64e3c87c192d9e82f9c1d1c20f0b9290bf983cb57bf5797df329d5d9ed
directOpWrite|20676807d4ae2c64a59645a6bc39ce917e34c62961aaca14c39017fe12bb4471
DirectPoll|624117db4803b1341ecc9cbea94d5e916cbc0ad383dc75f1377a0eab9b9fa964
drainDirectOn|ff4c2b2a72f124c7003073fc1100984cdb4573bf54201e2515537125c99b2e8e
connDirectView|c487beb6a54e96cb2a6d415a4b22836226bbe795c9c12b9d896f60fe61ac1e8c
Conn.setDelivery|e2558487669dd9fd3abc32ada30f21800ee4c7b5054616a0bac1196e94fdcbe8
CarrierLoop.directOpCounts|0d1b06000d42bb3833552f8ed610cc7fd1914559f3904452b44783a269bff9a4
DirectViewPlan|97008e4e4681029dd99ee31937898934c28da53cc232aee0980a3c79c99fbad0
directViewPlan|3d7ccb7ac8e30f6def433dfbb9796d15428e09734e58e64493fe0bd2f599670b
directReadDone|d8aaa223fd8daa1f4560c7d3e76c77d22c2c1a05d96a9ff55934b5754a8cdcbf
directWriteDone|1b9970bd8a9a8f670c638b44ce2eaa1916a006227abe6fd80df44ce572049646
DirectAttempt|f9d4c5a97a8d9a05e5e7e6817ab0d50ed1dfc3f5d3557f2e2e7002fe91197575
directOwnerOk|5f741edff2e67a8c18761572544fb509d3f6b07be1db64d2454711c87fb63240
armDirect|9ea0c129a3edea22e2d1ec535e80416ee55819143bb3bcb8e5482adc307d2ad5
noteDirectFallback|1efe13d07c7f32a4ece5b7c5c0c2701bb31253f862611d02fc242bfd797427dc
wakeDirectLoop|f9ef77d43e45bf14c777f3aa289871f7d365845d66569882a14a1573fe876a1e
guardDirectCallback|27b4a5854bdfa3b5e6a3bd40fca54125715e34dcfced83238558ec4b812fd63d
DirectReadAdmit|faae2906dcb6e792241c9ef970a08d45ffad867ac4632799bae55e3c7aa0aa0a
CarrierLoop.admitDirectRead|43e6bf79ec4e221aedcff47704e4475d78f0fc561527e8b65efd4487dd90de35
directReadAttempt|0e6e2578ca70e44f754b1eabd8ab09c6d5ab0c427d1d30ac8ff55b1b735126de
directWriteAttempt|624dfe5ec88778edd3b01884e8d10b58d8d131d6ab300cbb99d8e4a3543931a1
IODIRECT
  while IFS='|' read -r fn want_sha; do
    [ -n "$fn" ] || continue
    scope_c_block "$scope_netuv" "$fn"
    actual_sha="$(printf '%s\n' "$SCOPE_BLOCK" | sha256sum | cut -d' ' -f1)"
    if [ "$actual_sha" != "$want_sha" ]; then
      assertion_failed "SCOPE: C D254 direct-route block hash changed: $fn" \
        "expected=$want_sha" "observed=$actual_sha"
    fi
  done <<'NETUVDIRECT'
direct_index|f1efe4eac0015beebe54d8b3140b5360ce1b35615da39e784d05dc4b20ab5b78
direct_ensure|335c86f60f342f76426d5f631ebb5af8785ed85fd4fc25b882be5dba4657beee
direct_deadline_remove|ef2bb1d51a9b5225e3e398f53da6df2d8ebe16dff4fbe20431a626436eecdc48
direct_validate|25e66ad83de3fb7c0d0824b0aed7d5dc716494789d138a15666552f2d7b5460b
direct_slot_check|5cd0ca576fa8984d3540beb09026ce61486377ad09aa9dcbee6eaf7db69d3293
direct_mint_stamp|a99c424d08faa8bc02e0235a35085acab0c90ca639bb7f540a8b306b8bd482ca
direct_insert_checked_locked|eff38c9d9da5f683b21d04c59168f411af09e56f0013aed2f9f9d1c4258f08b5
direct_remove_slot_dec|48f6987020f262eb222cc95db360ec731b3bbca1ac5dc1fb8e1ec7b0b63adfe2
direct_drain|2c488c614a243f77521410f3caba1df352bb70783ffa7591306440d2ab803bcd
np_ctx_direct_stamp|7c2623271d62fdde1e1b6160e428a52ed509def5cf0142c82c04cbe1542e0627
np_ctx_direct_register|bc0c9815fd7c6e5970195433bc68488b4347201c1d7d505754230c3fd93f894c
np_ctx_direct_take|4cb8e3a6a75950b6c51e1b6c2cbcef566b305c1883c06a0cf5f30aa1375a7a7a
np_ctx_direct_clear|fb432c190db05d681468f9e633219424bffa2906b5f2298e5e0fd89723c9f315
np_ctx_direct_take_all|e474da592a313749f1e16b4454d170875c95157c9895bd6afcd78bcd20d75913
np_ctx_direct_live|45869aad9fcfb645ded072d1227af3641d34833c6de480dbf1b766c6db210988
np_ctx_direct_next_deadline|ab30c5d8e292c9075b244a5cb3d52115ed9fc6192d61a5f37d55d7ad98d9daea
np_ctx_direct_sweep|45459df624c77fc586abe69a5ca9443bebb60dde67019703e3fe81ac5bd3b468
direct_counts_result|13fc8173da5c9319bb75dfa6ee3720225d4b634b6215e1b66981dd1703e798de
np_ctx_direct_counts|5c51a9060bcaf43d08691bd81b99c56e77c798e0bf05be2b7fe5b92d71893fb3
np_ctx_direct_note_fallback|36fcf0b009c5ce4c1fa4ad40d38b9e207889b7aedf1aac15d2d250d2ba32f41f
direct_admit_ctx|d5a85f7b7a68b1c6a6dd473a135887c7dde1ff7c3fadc9c0f5525d4d072eba46
np_ctx_direct_read|3c900d8aa6203e92fae8a09ce6d81222db5d16b93ad3fe8d02144822677c2e12
direct_copy_bytes|5cf05c397d372592178e039d9ee3b6b475f21576d0d933c3e02acbbfd884e120
direct_copy_chunks|812fe9f006c531cdb55d7f47f8591722e25387449b8ebac284b63c82c70c8361
direct_push_writev|eeb1b3acdb6a2811c3252e7eeeb444d4e66a38fd44fc0d3848a2ea2d16435fd1
np_ctx_direct_write|5bccabacba09aeccd2d101ddb1c448f0d695c7fdf27bf091095a78c0eff68f88
np_ctx_direct_writev|2bff866e293527e8a62cc0f688de8405f7bfd5d7cdd607c351849d840a05e346
direct_poll_result|208581dc3ff9a7263b836f5cdec65ce3afd6489eee4dd38ef5d2cf7d1ad2abcc
np_ctx_direct_poll|3ea704c8a40bdabcaf6fe2fc3e8d596563fcaa1cb696b73c0c14fdb03278ac51
NETUVDIRECT
  while IFS='|' read -r fn want_sha; do
    [ -n "$fn" ] || continue
    scope_lean_block "$scope_io" "$fn"
    actual_sha="$(printf '%s\n' "$SCOPE_BLOCK" | sha256sum | cut -d' ' -f1)"
    if [ "$actual_sha" != "$want_sha" ]; then
      assertion_failed "SCOPE: Lean D254 caller/dispatch/completion block hash changed: $fn" \
        "expected=$want_sha" "observed=$actual_sha"
    fi
  done <<'IODIRECTCALLERS'
npCtxDirectPoll|0cb57f1e6da7da3d054ab938423d8cebcd4e014f5799fe0d7bb4a6968aa568da
rawRegistrySelfTest|0b287ba7d5f23bd7ce6509d4c8ccf2e2ba6566f6b78e6514d778f15f597c2de4
readDone|c35a6ad99f4ca3a07d1ee4986cdd20d77a555c665a7dc5a1027d6ea3ef15456a
opDone|f830fbc74bf20799bd1014d4739af1e84243991906ea702562479aa157725e68
CarrierLoop.driveOnce|d5865763a550b00337db3b8abf770139f0e1e8d106a9bd23ddf292d06f1a0889
connectPipePinnedAttempt|3b7195beaefb264f96c3a0a185e4f1a4ccd0ad6f509381edaf5f6b41a711fb82
connectPinnedAttempt|0c68acbb99888f094eb268bbd43081634989e7a0dad58be5674b75c72aa98978
recvRaw|276da1f7949cd7d447b5da16262f6f03dffaa525cf9240370636af7f6fb00960
recvStallRaw|1175cb798bbc66a0f19c319438765354357f59bd1dda5fbf66b56cf37c8d9695
sendRaw|374b454ac76544528f25349ab5073dc9c448f818dcc7e3d7d320b29327260586
sendAllRaw|7546cd2e06892ed9093cce2acded12788544d3beeb13dc9a7eb07e6b99042629
processSpawnPinned|190c6a002fce4297eb6df800b7f220dce5d3702cdaf1ac24dcaaadef8c2b954c
IODIRECTCALLERS
  git_checked="no"
  if [ -e "$repo_root/.git" ]; then
    if ! command -v git >/dev/null 2>&1; then
      setup_error "SCOPE: .git metadata exists but git is unavailable"
    fi
    if ! git -C "$repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      setup_error "SCOPE: .git metadata exists but the repository is not usable"
    fi
    if ! git -C "$repo_root" cat-file -e "$scope_base_full^{commit}" 2>/dev/null; then
      setup_error "SCOPE: base commit $scope_base_full is not available in this repository"
    fi
    if ! base_netuv="$(git -C "$repo_root" show "$scope_base_full:$scope_netuv")"; then
      setup_error "SCOPE: could not read $scope_netuv at $scope_base_full"
    fi
    base_async_count="$(printf '%s\n' "$base_netuv" | grep -c -- 'uv_async_send' || true)"
    if [ "$base_async_count" -ne 23 ]; then
      assertion_failed "SCOPE: base $scope_netuv uv_async_send line count is $base_async_count, expected 23"
    fi
    if ! diff_paths="$(git -C "$repo_root" diff --name-only "$scope_base_full" --)"; then
      setup_error "SCOPE: git diff against $scope_base_full failed"
    fi
    if ! cached_paths="$(git -C "$repo_root" diff --cached --name-only "$scope_base_full" --)"; then
      setup_error "SCOPE: git diff --cached against $scope_base_full failed"
    fi
    if ! head_paths="$(git -C "$repo_root" diff --name-only "$scope_base_full" HEAD --)"; then
      setup_error "SCOPE: git diff $scope_base_full..HEAD failed"
    fi
    if ! other_paths="$(git -C "$repo_root" ls-files --others --exclude-standard)"; then
      setup_error "SCOPE: git ls-files --others failed"
    fi
    changed_paths="$(printf '%s\n%s\n%s\n%s\n' "$diff_paths" "$cached_paths" "$head_paths" "$other_paths" | sed '/^$/d' | LC_ALL=C sort -u)"
    local -A scope_allow=()
    scope_allow[LeanIn/Exe/Controls.lean]=1
    scope_allow[LeanIn/Runtime/Basic.lean]=1
    scope_allow[LeanIn/Runtime/Io.lean]=1
    scope_allow[LeanIn/Sched/Executor.lean]=1
    scope_allow[LeanIn/Test/Control.lean]=1
    scope_allow[c/netuv.c]=1
    scope_allow[docs/PERFORMANCE.md]=1
    scope_allow[tests/lock-executor-hotpath-contract.md]=1
    scope_allow[tests/lock-executor-hotpath-contract.sh]=1
    scope_allow[bench/results/campaign-lock-hotpath-14a0ea4.md]=1
    scope_allow[bench/results/lock-hotpath-14a0ea4.txt]=1
    scope_allow[bench/results/lock-hotpath-harness-14a0ea4.sh]=1
    # E276 evidence paths.
    scope_allow[bench/results/callgrind-e276-eece6363.txt]=1
    scope_allow[bench/results/profile-e276-base-async-w1.txt]=1
    scope_allow[bench/results/profile-e276-base-async-w2.txt]=1
    scope_allow[bench/results/profile-e276-base-async-w4.txt]=1
    scope_allow[bench/results/profile-e276-base-async-w8.txt]=1
    scope_allow[bench/results/profile-e276-head-async-w1.txt]=1
    scope_allow[bench/results/profile-e276-head-async-w2.txt]=1
    scope_allow[bench/results/profile-e276-head-async-w4.txt]=1
    scope_allow[bench/results/profile-e276-head-async-w8.txt]=1
    scope_allow[bench/results/cpu-e276-eece6363.txt]=1
    scope_allow[bench/results/echo-e276-paired.txt]=1
    scope_allow[bench/results/campaign-e276-eece6363.md]=1
    scope_allow[bench/results/e276-formal-impact.md]=1
    scope_allow[bench/results/e276-clean-verify.txt]=1
    # P280 shared-executor optimization evidence paths.
    scope_allow[bench/results/callgrind-p280-f6d09da.txt]=1
    scope_allow[bench/results/profile-p280-base-async-w1.txt]=1
    scope_allow[bench/results/profile-p280-base-async-w2.txt]=1
    scope_allow[bench/results/profile-p280-base-async-w4.txt]=1
    scope_allow[bench/results/profile-p280-base-async-w8.txt]=1
    scope_allow[bench/results/profile-p280-head-async-w1.txt]=1
    scope_allow[bench/results/profile-p280-head-async-w2.txt]=1
    scope_allow[bench/results/profile-p280-head-async-w4.txt]=1
    scope_allow[bench/results/profile-p280-head-async-w8.txt]=1
    scope_allow[bench/results/cpu-p280-f6d09da.txt]=1
    scope_allow[bench/results/echo-p280-paired.txt]=1
    scope_allow[bench/results/campaign-p280-f6d09da.md]=1
    scope_allow[bench/results/p280-formal-impact.md]=1
    scope_allow[bench/results/p280-clean-verify.txt]=1
    # Integration with merged release/0.26.0 (D254/A255) and the newly authorized integration paths.
    scope_allow[LeanIn/Async.lean]=1
    scope_allow[LeanIn/Runtime/Net.lean]=1
    scope_allow[ROADMAP.md]=1
    scope_allow[docs/async-guide.md]=1
    scope_allow[docs/design/07-compiled-machines.md]=1
    scope_allow[docs/design/12-machine-spec.md]=1
    scope_allow[docs/interface.md]=1
    scope_allow[docs/design/02-sharing.md]=1
    scope_allow[tests/direct-machine-fast-path-contract.md]=1
    scope_allow[tests/direct-machine-fast-path-contract.sh]=1
    scope_allow[tests/dogfood-census-contract.md]=1
    scope_allow[tests/dogfood-census-contract.sh]=1
    scope_allow[tests/echo-allocation-contract.md]=1
    scope_allow[tests/echo-allocation-contract.sh]=1
    scope_allow[tests/machine-direct-connection-contract.md]=1
    scope_allow[tests/machine-direct-connection-contract.sh]=1
    scope_allow[tests/stop-drain-contract.md]=1
    scope_allow[tests/stop-drain-contract.sh]=1
    scope_allow[docs/design/05-cancellation.md]=1
    scope_allow[docs/design/06-io-and-timers.md]=1
    # Baseline branch paths already present at base eece636 (changed since c4373a6 by commits before this change).
    scope_allow[LeanIn/Model/RuntimeContract.lean]=1
    scope_allow[README.md]=1
    scope_allow[bench/results/c275-buckets.py]=1
    scope_allow[bench/results/c275-cpu-probe.py]=1
    scope_allow[bench/results/c275-profile-harness-3bd6967.sh]=1
    scope_allow[bench/results/callgrind-c275-3bd6967.txt]=1
    scope_allow[bench/results/campaign-c275-3bd6967.md]=1
    scope_allow[bench/results/cpu-c275-3bd6967.txt]=1
    scope_allow[bench/results/echo-c275-3bd6967-w1.txt]=1
    scope_allow[bench/results/echo-c275-3bd6967-w2.txt]=1
    scope_allow[bench/results/echo-c275-3bd6967-w4.txt]=1
    scope_allow[bench/results/echo-c275-3bd6967-w8.txt]=1
    scope_allow[bench/results/profile-c275-async-w1.txt]=1
    scope_allow[bench/results/profile-c275-async-w2.txt]=1
    scope_allow[bench/results/profile-c275-async-w4.txt]=1
    scope_allow[bench/results/profile-c275-async-w8.txt]=1
    scope_allow[bench/results/profile-c275-ceiling-server.txt]=1
    scope_allow[bench/results/profile-c275-client-async-w8.txt]=1
    scope_allow[bench/results/profile-c275-client-ceiling.txt]=1
    scope_allow[bench/results/profile-c275-cps-w1.txt]=1
    scope_allow[bench/results/profile-c275-cps-w8.txt]=1
    scope_allow[bench/results/profile-c275-vm-w1.txt]=1
    scope_allow[docs/decisions.md]=1
    scope_allow[docs/design/00-glossary.md]=1
    scope_allow[docs/design/04-pinning.md]=1
    scope_allow[docs/design/13-runtime-contract.md]=1
    scope_allow[docs/design/15-native-verification-spike.md]=1
    scope_allow[docs/design/16-machine-entry-spike.md]=1
    scope_allow[docs/design/09-proofs.md]=1
    scope_allow[docs/introduction.md]=1
    scope_allow[docs/releases/0.27.0.md]=1
    scope_allow[AGENTS.md]=1
    scope_allow[c/sync_core.c]=1
    scope_allow[docs/design/03-synchronization.md]=1
    scope_allow[tests/sync-core-channel-trace-contract.md]=1
    scope_allow[tests/sync-core-channel-trace-contract.sh]=1
    scope_allow[tests/sync-core-channel-trace-driver.c]=1
    scope_allow[docs/notes/LeanIn_RawRegistry_Theory.md]=1
    scope_allow[docs/pinned-conn.md]=1
    scope_allow[docs/primitive-theory.md]=1
    scope_allow[docs/proof-strategy.md]=1
    scope_allow[docs/releases/0.26.0.md]=1
    scope_allow[docs/releases/0.26.1.md]=1
    scope_allow[lakefile.lean]=1
    scope_allow[tests/compiled-item-guard-contract.md]=1
    scope_allow[tests/compiled-item-guard-contract.sh]=1
    scope_allow[tests/formal-impact-contract.md]=1
    scope_allow[tests/formal-impact-contract.sh]=1
    scope_allow[tests/lower-layer-contract.md]=1
    scope_allow[tests/lower-layer-contract.sh]=1
    scope_allow[tests/native-registration-contract.md]=1
    scope_allow[tests/native-registration-contract.sh]=1
    scope_allow[tests/native-registration-driver.c]=1
    scope_allow[tests/pinned-caller-owned-serve-contract.md]=1
    scope_allow[tests/pinned-caller-owned-serve-contract.sh]=1
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      if [ -z "${scope_allow[$path]+x}" ]; then
        assertion_failed "SCOPE: changed path is outside the C12 allowlist: $path"
      fi
    done <<< "$changed_paths"
    git_checked="yes"
  fi
  if [ "$git_checked" = "yes" ]; then
    printf 'SCOPE: Then holds — protected file hashes, c/netuv.c uv_async_send count 23, removed-driver-hook absence and changed-path allowlist verified\n'
  else
    printf 'SCOPE: Then holds — protected file hashes, c/netuv.c uv_async_send count 23 and removed-driver-hook absence verified (no .git metadata: changed-path allowlist check skipped)\n'
  fi
}

run_evidence_pin() {
  local raw_text sidecar_text harness_text
  local first_line workflow_regex wake_counts_regex token
  local n18 n19 prefix_digest heading19 flat19 section19 section19_5 section19_7
  local section19_2 section19_3 section19_4 section19_4_flat
  local docs_tp_header sidecar_tp_header base_line final_line
  local sidecar_flat sidecar_cmds sidecar_index docs_committed_list
  local raw_s1 raw_s2 raw_s3 raw_s4 raw_section12 raw_s42
  local shape block push_expected uv_expected script
  local b_block h_block b_total h_total b_pir h_pir b_pcalls h_pcalls
  local b_uir h_uir b_ucalls h_ucalls b_scalls h_scalls
  local b_total_fmt h_total_fmt b_pir_fmt h_pir_fmt b_pcalls_fmt h_pcalls_fmt
  local b_uir_fmt h_uir_fmt b_ucalls_fmt h_ucalls_fmt b_scalls_fmt h_scalls_fmt
  local docs_label sidecar_label b_ctx_acq h_ctx_acq b_ctx_admit h_ctx_admit
  local base_ctx_total final_ctx_total base_ctx_total_fmt final_ctx_total_fmt
  local workers rounds docs_tp_label sidecar_tp_label side docs_wake_range
  local v stats min max gt130 upper_mid word setup_line
  local base_perf_label head_perf_label docs_perf_label perf_symbol perf_chain base_pct head_pct
  local sidecar_base_chain sidecar_head_chain sidecar_perf_chain
  local b_samples h_samples b_rps h_rps b_samples_fmt h_samples_fmt b_rps_fmt h_rps_fmt
  local -a scratch_scripts=(profile-callgrind.sh profile-perf.sh run-paired.sh run-wake-sanity.sh run-wake3.sh)
  local -a wvals=()

  evidence_require_file "$evidence_raw"
  evidence_require_file "$evidence_sidecar"
  evidence_require_file "$evidence_harness"
  evidence_require_file "$evidence_docs"

  raw_text="$(<"$evidence_raw")"
  sidecar_text="$(<"$evidence_sidecar")"
  harness_text="$(<"$evidence_harness")"

  first_line="$(head -n 1 "$evidence_harness")"
  if ! grep -Eq '^#!.*(bash|sh)([[:space:]]|$)' <<< "$first_line"; then
    setup_error "EVIDENCE: malformed harness script: first line is not a bash/sh shebang" "line=[$first_line]"
  fi
  if ! tail -n +2 "$evidence_harness" | grep -qvE '^[[:space:]]*(#|$)' >/dev/null; then
    setup_error "EVIDENCE: malformed harness script: no substantive command line" "path=$evidence_harness"
  fi
  for token in valgrind callgrind perf paired wake echo-client; do
    evidence_expect_literal "harness script" "$harness_text" "$token"
  done

  for script in "${scratch_scripts[@]}"; do
    evidence_expect_absent_with_control "raw record" "$raw_text" "$evidence_harness" "$script"
    evidence_expect_absent_with_control "campaign sidecar" "$sidecar_text" "$evidence_harness" "$script"
    evidence_expect_absent_with_control "harness script" "$harness_text" "valgrind" "$script"
  done

  n18="$(grep -n '^## 18\.' "$evidence_docs" | head -n 1 | cut -d: -f1 || true)"
  if [ -z "$n18" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: no §18 heading"
  fi
  if ! awk '/^## 18\./{exit} NF{last2=last1; last1=$0} END{exit !(last1 == "```" && last2 == "/tmp/f246-measure/vm-head-scoped.annotate.txt")}' "$evidence_docs"; then
    assertion_failed "docs §§1-17 boundary: the last two nonblank lines before §18 (D254) are not the vm-head-scoped annotate marker and closing fence"
  fi
  if ! command -v sha256sum >/dev/null 2>&1; then
    setup_error "EVIDENCE: sha256sum is required for the docs §§1-17 prefix digest"
  fi
  prefix_digest="$(awk '/^## 18\./{exit} {print}' "$evidence_docs" | sha256sum | cut -d' ' -f1)"
  if [ "$prefix_digest" != "$evidence_docs_prefix_sha256" ]; then
    assertion_failed "docs §§1-17 prefix digest changed" \
      "expected=$evidence_docs_prefix_sha256" "observed=$prefix_digest"
  fi

  n19="$(grep -n '^## 19\.' "$evidence_docs" | head -n 1 | cut -d: -f1 || true)"
  if [ -z "$n19" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: no §19 heading"
  fi
  if [ "$n19" -le "$n18" ]; then
    assertion_failed "docs section order: §19 must follow the D254 §19 section" "n18=$n18" "n19=$n19"
  fi
  section19="$(awk '/^## 19\./{p=1; print; next} /^## /{if(p) exit} p' "$evidence_docs")"
  if [ -z "$section19" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: §19 region is empty"
  fi
  heading19="$(printf '%s\n' "$section19" | head -n 1)"
  flat19="$(printf '%s\n' "$section19" | tr '\n' ' ' | tr -s ' ')"
  section19_5="$(awk '/^### 19\.5 /{p=1; print; next} /^###? /{if(p) exit} p' <<< "$section19")"
  if [ -z "$section19_5" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: §19.5 heading absent"
  fi
  section19_7="$(awk '/^### 19\.7 /{p=1; print; next} /^###? /{if(p) exit} p' <<< "$section19")"
  if [ -z "$section19_7" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: §19.7 heading absent"
  fi
  section19_2="$(awk '/^### 19\.2 /{p=1; print; next} /^###? /{if(p) exit} p' <<< "$section19")"
  if [ -z "$section19_2" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: §19.2 heading absent"
  fi
  section19_3="$(awk '/^### 19\.3 /{p=1; print; next} /^###? /{if(p) exit} p' <<< "$section19")"
  if [ -z "$section19_3" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: §19.3 heading absent"
  fi
  section19_4="$(awk '/^### 19\.4 /{p=1; print; next} /^###? /{if(p) exit} p' <<< "$section19")"
  if [ -z "$section19_4" ]; then
    setup_error "EVIDENCE: malformed docs/PERFORMANCE.md: §19.4 heading absent"
  fi
  section19_4_flat="$(printf '%s\n' "$section19_4" | tr '\n' ' ' | tr -s ' ')"
  for setup_line in \
    'scratch=<scratch>' \
    'repo_root="$(pwd)"' \
    'mkdir -p "$scratch/base-src" "$scratch/cg" "$scratch/perf"' \
    "git archive ${evidence_base_full} | tar -x -C \"\$scratch/base-src\"" \
    '(cd "$scratch/base-src" && nix develop -c lake build defuncEcho controls)' \
    'cp "$scratch/base-src/.lake/build/bin/defuncEcho" "$scratch/base-defuncEcho"' \
    '(cd "$repo_root" && nix develop -c lake build defuncEcho controls)' \
    'cp "$repo_root/.lake/build/bin/defuncEcho" "$scratch/head-defuncEcho"' \
    'rustc -O "$repo_root/bench/echo-client.rs" -o "$scratch/echo-client"' \
    'perf_bin="$(nix build nixpkgs#linuxPackages.perf --no-link --print-out-paths)/bin/perf"'; do
    evidence_expect_literal "docs §19.7 setup" "$section19_7" "$setup_line"
  done
  evidence_expect_min_matching_lines "docs §19.7" "$section19_7" '"$scratch/base-defuncEcho"' 1
  evidence_expect_min_matching_lines "docs §19.7" "$section19_7" '"$scratch/head-defuncEcho"' 1
  evidence_expect_min_matching_lines "docs §19.7" "$section19_7" '"$scratch/echo-client"' 1
  evidence_expect_min_matching_lines "docs §19.7" "$section19_7" '"$scratch/cg/' 1
  evidence_expect_min_matching_lines "docs §19.7" "$section19_7" '"$scratch/perf"' 1
  evidence_expect_min_matching_lines "docs §19.7" "$section19_7" '"$perf_bin"' 1

  evidence_expect_regex "docs §19 heading" "$heading19" '^## 19\..*measured on .{0,3}14a0ea4'
  evidence_expect_literal "docs §19" "$section19" "$evidence_base_full"
  evidence_expect_literal "docs §19" "$section19" "$evidence_final_full"
  evidence_expect_regex "docs §19 provenance" "$flat19" "reference tree is base commit .{0,10}${evidence_base_full}"
  evidence_expect_regex "docs §19 provenance" "$flat19" "final tree is .{0,10}${evidence_final_full}"
  evidence_expect_literal "docs §19" "$section19" "$evidence_raw"
  evidence_expect_literal "docs §19" "$section19" "$evidence_sidecar"
  evidence_expect_min_matching_lines "docs §19" "$section19" "$evidence_harness" 2
  evidence_expect_literal "docs §19.7" "$section19_7" "$evidence_harness"
  docs_committed_list="$(awk 'f{print} /committed with this section/{f=1}' <<< "$section19")"
  evidence_expect_literal "docs §19 committed-file list" "$docs_committed_list" "$evidence_raw"
  evidence_expect_literal "docs §19 committed-file list" "$docs_committed_list" "$evidence_sidecar"
  evidence_expect_literal "docs §19 committed-file list" "$docs_committed_list" "$evidence_harness"
  for script in "${scratch_scripts[@]}"; do
    evidence_expect_absent_with_control "docs §19" "$section19" "$evidence_harness" "$script"
  done
  evidence_expect_literal "docs §19" "$section19" "OwnerToken_mint"
  evidence_expect_literal "docs §19" "$section19" "ProcessWaits"
  evidence_expect_literal "docs §19" "$section19" "ICF"
  evidence_expect_regex_i "docs §19" "$section19" 'folded generic'
  evidence_expect_regex_i "docs §19" "$section19" 'no[[:space:]]+throughput[[:space:]]+claim'
  evidence_expect_regex_i "docs §19" "$section19" 'no[^.]*timing[[:space:]]+threshold|timing[[:space:]]+threshold[[:space:]]+is[[:space:]]+not[[:space:]]+asserted'
  docs_tp_header="$(grep -E '^\|[[:space:]]*invocation[[:space:]]*\|[[:space:]]*cycles[[:space:]]*\|' <<< "$section19_5" | head -n 1 || true)"
  if [ -z "$docs_tp_header" ]; then
    assertion_failed "docs §19.5 paired-throughput header row is absent"
  fi
  evidence_expect_literal "docs §19.5 paired-throughput header" "$docs_tp_header" "head/base RPS multipliers per paired cycle"
  wake_counts_regex='push_submit.{1,40}1,002/1,002.{1,80}1,016/1,016.{1,40}uv_async_send.{1,40}2,003/2,003.{1,40}6,006/6,006.{1,40}6,048/6,048.{1,40}2,024/2,024'
  evidence_expect_regex "docs §19 submission wake counts" "$flat19" "$wake_counts_regex"

  sidecar_flat="$(printf '%s\n' "$sidecar_text" | tr '\n' ' ' | tr -s ' ')"
  evidence_expect_regex "campaign sidecar" "$sidecar_text" '^## Provenance'
  evidence_expect_regex "campaign sidecar" "$sidecar_text" '^## Commands and method'
  evidence_expect_regex "campaign sidecar" "$sidecar_text" '^## Limits and residual findings'
  evidence_expect_regex "campaign sidecar" "$sidecar_text" '^## File index'
  evidence_expect_literal "campaign sidecar" "$sidecar_text" "guanyin"
  evidence_expect_literal "campaign sidecar" "$sidecar_text" "AMD Ryzen 9 7950X3D"
  evidence_expect_literal "campaign sidecar" "$sidecar_text" "Load averages"
  base_line="$(grep -m 1 -E '^- \*\*Base commit:\*\*' <<< "$sidecar_text" || true)"
  if [ -z "$base_line" ]; then
    assertion_failed "campaign sidecar Base commit line is absent"
  fi
  evidence_expect_literal "campaign sidecar Base commit line" "$base_line" "$evidence_base_full"
  final_line="$(grep -m 1 -E '^- \*\*Measured final commit:\*\*' <<< "$sidecar_text" || true)"
  if [ -z "$final_line" ]; then
    assertion_failed "campaign sidecar Measured final commit line is absent"
  fi
  evidence_expect_literal "campaign sidecar Measured final commit line" "$final_line" "$evidence_final_full"
  sidecar_cmds="$(awk '/^## Commands and method/{p=1; print; next} /^## /{if(p) exit} p' <<< "$sidecar_text")"
  if [ -z "$sidecar_cmds" ]; then
    setup_error "EVIDENCE: malformed campaign sidecar: Commands and method section absent"
  fi
  evidence_expect_literal "campaign sidecar Commands and method" "$sidecar_cmds" "$evidence_harness"
  sidecar_index="$(awk '/^## File index/{p=1; print; next} /^## /{if(p) exit} p' <<< "$sidecar_text")"
  if [ -z "$sidecar_index" ]; then
    setup_error "EVIDENCE: malformed campaign sidecar: File index section absent"
  fi
  evidence_expect_literal "campaign sidecar File index" "$sidecar_index" "$evidence_harness"
  evidence_expect_literal "campaign sidecar" "$sidecar_text" "$evidence_raw"
  sidecar_tp_header="$(grep -E '^\|[[:space:]]*invocation[[:space:]]*\|[[:space:]]*cycles[[:space:]]*\|' <<< "$sidecar_text" | head -n 1 || true)"
  if [ -z "$sidecar_tp_header" ]; then
    assertion_failed "campaign sidecar paired-throughput header row is absent"
  fi
  evidence_expect_literal "campaign sidecar paired-throughput header" "$sidecar_tp_header" "head/base RPS multipliers per paired cycle"
  evidence_expect_regex "campaign sidecar submission wake counts" "$sidecar_flat" "$wake_counts_regex"
  workflow_regex='(^|[^[:alnum:]_])(build-first|planner|coder|reviewer|conductor|workflow|plan-review|gate)([^[:alnum:]_]|$)|profile[[:space:]]+Standard'
  evidence_expect_absent_regex_i_with_control "campaign sidecar" "$sidecar_text" 'guanyin|AMD Ryzen 9 7950X3D' "$workflow_regex"

  evidence_expect_literal "raw record base header" "$raw_text" "# base=$evidence_base_full"
  evidence_expect_literal "raw record head header" "$raw_text" "# head=$evidence_final_full"
  evidence_expect_regex "raw record" "$raw_text" '^## 1\. Callgrind '
  evidence_expect_regex "raw record" "$raw_text" '^## 2\. CPU-time profiles'
  evidence_expect_regex "raw record" "$raw_text" '^## 3\. Paired interleaved throughput'
  evidence_expect_regex "raw record" "$raw_text" '^## 4\. Wake-elision regression sanity'
  evidence_expect_regex "raw record" "$raw_text" '^## 5\. Focused checks'
  raw_s1="$(awk '/^## 1\./{p=1} /^## 2\./{if(p) exit} p' "$evidence_raw")"
  raw_s2="$(awk '/^## 2\./{p=1} /^## 3\./{if(p) exit} p' "$evidence_raw")"
  raw_s3="$(awk '/^## 3\./{p=1} /^## 4\./{if(p) exit} p' "$evidence_raw")"
  raw_s4="$(awk '/^## 4\./{p=1} /^## 5\./{if(p) exit} p' "$evidence_raw")"
  evidence_expect_literal "raw record §1" "$raw_s1" "$evidence_harness"
  evidence_expect_literal "raw record §2" "$raw_s2" "$evidence_harness"
  evidence_expect_literal "raw record §3" "$raw_s3" "$evidence_harness"
  evidence_expect_literal "raw record §4" "$raw_s4" "$evidence_harness"
  raw_section12="$(awk '/^### 1\.2 /{p=1; next} /^### 1\.3 /{if(p) exit} p' "$evidence_raw")"
  if [ -z "$raw_section12" ]; then
    setup_error "EVIDENCE: malformed raw record: §1.2 per-shape section absent"
  fi
  while read -r shape push_expected uv_expected; do
    [ -n "$shape" ] || continue
    block="$(awk -v h="#### $shape" 'found && /^#### /{exit} $0==h{found=1;next} found{print}' <<< "$raw_section12")"
    if [ -z "$block" ]; then
      setup_error "EVIDENCE: malformed raw record: missing per-shape block #### $shape"
    fi
    evidence_check_symbol_calls "$shape" "$block" push_submit "$push_expected"
    evidence_check_symbol_calls "$shape" "$block" uv_async_send "$uv_expected"
  done <<'SHAPES'
base-async1w1 1002 2003
head-async1w1 1002 2003
base-async1w2 1002 6006
head-async1w2 1002 6006
base-async8w2 1016 6048
head-async8w2 1016 6048
base-async8w1 1016 2024
head-async8w1 1016 2024
SHAPES

  # Callgrind documented rows and prose bound to raw §1.2 TOTAL_IR/INCLUSIVE/SELF_CALLS rows.
  while IFS='|' read -r shape docs_label sidecar_label; do
    [ -n "$shape" ] || continue
    evidence_raw_shape_block "$raw_section12" "base-$shape"; b_block="$EVIDENCE_BLOCK"
    evidence_raw_shape_block "$raw_section12" "head-$shape"; h_block="$EVIDENCE_BLOCK"
    evidence_raw_total_ir "$b_block" "base-$shape"; b_total="$EVIDENCE_VALUE"
    evidence_raw_total_ir "$h_block" "head-$shape"; h_total="$EVIDENCE_VALUE"
    evidence_raw_inclusive_ir "$b_block" pthread_mutex_lock "base-$shape"; b_pir="$EVIDENCE_VALUE"
    evidence_raw_inclusive_ir "$h_block" pthread_mutex_lock "head-$shape"; h_pir="$EVIDENCE_VALUE"
    evidence_raw_self_calls_prefix "$b_block" pthread_mutex_lock "base-$shape"; b_pcalls="$EVIDENCE_VALUE"
    evidence_raw_self_calls_prefix "$h_block" pthread_mutex_lock "head-$shape"; h_pcalls="$EVIDENCE_VALUE"
    evidence_raw_inclusive_ir "$b_block" uv_mutex_lock "base-$shape"; b_uir="$EVIDENCE_VALUE"
    evidence_raw_inclusive_ir "$h_block" uv_mutex_lock "head-$shape"; h_uir="$EVIDENCE_VALUE"
    evidence_raw_self_calls_prefix "$b_block" uv_mutex_lock "base-$shape"; b_ucalls="$EVIDENCE_VALUE"
    evidence_raw_self_calls_prefix "$h_block" uv_mutex_lock "head-$shape"; h_ucalls="$EVIDENCE_VALUE"
    evidence_raw_self_calls_prefix "$b_block" std_mutex_lock "base-$shape"; b_scalls="$EVIDENCE_VALUE"
    evidence_raw_self_calls_prefix "$h_block" std_mutex_lock "head-$shape"; h_scalls="$EVIDENCE_VALUE"
    b_total_fmt="$(evidence_commas "$b_total")"; h_total_fmt="$(evidence_commas "$h_total")"
    b_pir_fmt="$(evidence_commas "$b_pir")"; h_pir_fmt="$(evidence_commas "$h_pir")"
    b_pcalls_fmt="$(evidence_commas "$b_pcalls")"; h_pcalls_fmt="$(evidence_commas "$h_pcalls")"
    b_uir_fmt="$(evidence_commas "$b_uir")"; h_uir_fmt="$(evidence_commas "$h_uir")"
    b_ucalls_fmt="$(evidence_commas "$b_ucalls")"; h_ucalls_fmt="$(evidence_commas "$h_ucalls")"
    b_scalls_fmt="$(evidence_commas "$b_scalls")"; h_scalls_fmt="$(evidence_commas "$h_scalls")"
    evidence_require_row "docs §19.2" "$section19_2" "$docs_label"
    evidence_expect_literal "docs §19.2 row $shape total Ir" "$EVIDENCE_ROW" "| ${b_total_fmt} | ${h_total_fmt} ("
    evidence_expect_literal "docs §19.2 row $shape pthread call count" "$EVIDENCE_ROW" "| ${b_pcalls_fmt} | ${h_pcalls_fmt} ("
    evidence_expect_literal "docs §19.2 row $shape uv call count" "$EVIDENCE_ROW" "| ${b_ucalls_fmt} | ${h_ucalls_fmt} ("
    evidence_expect_literal "docs §19.2 std_mutex_lock calls $shape" "$section19_2" "${b_scalls_fmt} → ${h_scalls_fmt}"
    case "$shape" in
      async1w1 | async1w2 | async8w2)
        evidence_expect_literal "docs §19.2 pthread inclusive Ir $shape" "$section19_2" "${b_pir_fmt} → ${h_pir_fmt}"
        ;;
    esac
    evidence_require_row "campaign sidecar Callgrind" "$sidecar_text" "$sidecar_label"
    evidence_expect_literal "campaign sidecar Callgrind row $shape total Ir" "$EVIDENCE_ROW" "${b_total_fmt} → ${h_total_fmt}"
    evidence_expect_literal "campaign sidecar Callgrind row $shape pthread inclusive/calls" "$EVIDENCE_ROW" \
      "${b_pir_fmt} (${b_pcalls_fmt} calls) → ${h_pir_fmt} (${h_pcalls_fmt} calls)"
    evidence_expect_literal "campaign sidecar Callgrind row $shape uv inclusive/calls" "$EVIDENCE_ROW" \
      "${b_uir_fmt} (${b_ucalls_fmt}) → ${h_uir_fmt} (${h_ucalls_fmt})"
  done <<'CGSHAPES'
async1w1|`async`, 1c × 1000, workers 1|`async` 1c × 1000, workers 1
async1w2|`async`, 1c × 1000, workers 2|`async` 1c × 1000, workers 2
async8w2|`async`, 8c × 125, workers 2|`async` 8c × 125, workers 2
async8w1|`async`, 8c × 125, workers 1|`async` 8c × 125, workers 1
CGSHAPES

  # ctx_acquire + ctx_admit_affine on final async8w2: derive the documented 915,914 total from raw.
  evidence_raw_shape_block "$raw_section12" "base-async8w2"; b_block="$EVIDENCE_BLOCK"
  evidence_raw_shape_block "$raw_section12" "head-async8w2"; h_block="$EVIDENCE_BLOCK"
  evidence_raw_inclusive_ir "$b_block" ctx_acquire "base-async8w2"; b_ctx_acq="$EVIDENCE_VALUE"
  evidence_raw_inclusive_ir "$h_block" ctx_acquire "head-async8w2"; h_ctx_acq="$EVIDENCE_VALUE"
  evidence_raw_inclusive_ir "$b_block" ctx_admit_affine "base-async8w2"; b_ctx_admit="$EVIDENCE_VALUE"
  evidence_raw_inclusive_ir "$h_block" ctx_admit_affine "head-async8w2"; h_ctx_admit="$EVIDENCE_VALUE"
  base_ctx_total=$((b_ctx_acq + b_ctx_admit))
  final_ctx_total=$((h_ctx_acq + h_ctx_admit))
  base_ctx_total_fmt="$(evidence_commas "$base_ctx_total")"
  final_ctx_total_fmt="$(evidence_commas "$final_ctx_total")"
  evidence_expect_literal "docs §19.3 ctx base-to-final relation" "$section19_3" \
    "$(evidence_commas "$b_ctx_acq") + $(evidence_commas "$b_ctx_admit") → $(evidence_commas "$h_ctx_acq") + $(evidence_commas "$h_ctx_admit")"
  evidence_expect_literal "docs §19.3 base ctx total" "$section19_3" "$base_ctx_total_fmt"
  evidence_expect_literal "docs §19.3 computed final ctx total" "$section19_3" "$final_ctx_total_fmt"
  evidence_expect_literal "docs §19 computed ctx total positive control" "$section19" "$final_ctx_total_fmt"
  evidence_expect_absent "docs §19" "$section19" "916,004"

  # Paired-throughput rows bound to raw paircycle headOverBase sequences and computed median/range.
  while IFS='|' read -r workers rounds docs_tp_label sidecar_tp_label; do
    [ -n "$workers" ] || continue
    evidence_pair_metrics "$workers" "$rounds"
    evidence_require_row "docs §19.5 paired throughput" "$section19_5" "$docs_tp_label"
    evidence_expect_literal "docs §19.5 row workers=$workers rounds=$rounds" "$EVIDENCE_ROW" \
      "| 6 | ${EVIDENCE_PAIR_RATIOS} | ${EVIDENCE_PAIR_MEDIAN} | ${EVIDENCE_PAIR_RANGE} |"
    evidence_require_row "campaign sidecar paired throughput" "$sidecar_text" "$sidecar_tp_label"
    evidence_expect_literal "campaign sidecar paired-throughput row workers=$workers rounds=$rounds" "$EVIDENCE_ROW" \
      "| 6 | ${EVIDENCE_PAIR_RATIOS} | ${EVIDENCE_PAIR_MEDIAN} | ${EVIDENCE_PAIR_RANGE} |"
  done <<'PAIREDROWS'
2|5000|8c × 5,000 × 1024, workers 2|8 conns × 5,000, workers 2
2|10000|8c × 10,000 × 1024, workers 2|8 conns × 10,000, workers 2
1|5000|8c × 5,000 × 1024, workers 1|8 conns × 5,000, workers 1
PAIREDROWS

  # Wake sanity §4.1 ranges: computed from raw wake lines and bound to docs/sidecar.
  while read -r workers side; do
    [ -n "$workers" ] || continue
    wvals=()
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      wvals+=("$v")
    done < <(grep -E "^wake\|workers=${workers}\|side=${side}\|" "$evidence_raw" | sed -n 's/.*|elapsedUs=\([0-9][0-9]*\)|.*/\1/p')
    if [ "${#wvals[@]}" -ne 3 ]; then
      setup_error "EVIDENCE: malformed raw record: expected 3 wake rep elapsedUs values for workers=$workers side=$side, saw ${#wvals[@]}"
    fi
    stats="$(printf '%s\n' "${wvals[@]}" | LC_ALL=C sort -n | LC_ALL=C awk '{a[NR]=$1} END {printf "%d %d", a[1], a[NR]}')"
    read -r min max <<< "$stats"
    docs_wake_range="$(evidence_commas "$min")–$(evidence_commas "$max") µs"
    evidence_expect_literal "docs §19.5 wake range workers=$workers side=$side" "$section19_5" "$docs_wake_range"
    evidence_expect_literal "campaign sidecar wake range workers=$workers side=$side" "$sidecar_text" "$docs_wake_range"
  done <<'WAKEROWS'
1 base
1 head
2 base
2 head
WAKEROWS

  # Wake sanity §4.2 16-rep summary: recorded median is the upper-middle (9th sorted) sample;
  # range and >130 ms counts are computed from the raw elapsedUs lines.
  raw_s42="$(awk '/^### 4\.2 /{p=1; next} /^## /{if(p) exit} p' "$evidence_raw")"
  if [ -z "$raw_s42" ]; then
    setup_error "EVIDENCE: malformed raw record: §4.2 wake sample absent"
  fi
  for side in base head; do
    wvals=()
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      wvals+=("$v")
    done < <(grep -E "^${side} [0-9]+ [0-9]+ client\|" <<< "$raw_s42" | sed -n 's/.*elapsedUs=\([0-9][0-9]*\)|.*/\1/p')
    if [ "${#wvals[@]}" -ne 16 ]; then
      setup_error "EVIDENCE: malformed raw record: expected 16 §4.2 wake elapsedUs values for $side, saw ${#wvals[@]}"
    fi
    stats="$(printf '%s\n' "${wvals[@]}" | LC_ALL=C sort -n | LC_ALL=C awk '{a[NR]=$1} END {c=0; for(i=1;i<=NR;i++) if(a[i]>130000) c++; printf "%d %d %d %d", a[1], a[NR], c, a[9]}')"
    read -r min max gt130 upper_mid <<< "$stats"
    word="$(evidence_number_word "$gt130")"
    docs_wake_range="$(evidence_commas "$min")–$(evidence_commas "$max") µs"
    evidence_expect_literal "docs §19.5 16-rep $side median" "$section19_5" "$(evidence_commas "$upper_mid") µs"
    evidence_expect_literal "campaign sidecar 16-rep $side median" "$sidecar_text" "$(evidence_commas "$upper_mid") µs"
    evidence_expect_literal "docs §19.5 16-rep $side range" "$section19_5" "$docs_wake_range"
    evidence_expect_literal "campaign sidecar 16-rep $side range" "$sidecar_text" "$docs_wake_range"
    evidence_expect_literal "docs §19.5 16-rep $side >130 ms count" "$section19_5" "${word} >130 ms samples"
    evidence_expect_literal "campaign sidecar 16-rep $side >130 ms count" "$sidecar_text" "${word} >130 ms samples"
  done

  # §19.4 CPU-time profile delta bound to raw §2.1 metadata and §2.2 reports.
  evidence_expect_regex "docs §19.4 heading" "$section19_4" '^### 19\.4 CPU-time profile delta'
  while IFS='|' read -r base_perf_label head_perf_label docs_perf_label; do
    [ -n "$base_perf_label" ] || continue
    evidence_raw_perf_block "$raw_s2" "$base_perf_label"; b_block="$EVIDENCE_BLOCK"
    evidence_raw_perf_samples "$b_block" "$base_perf_label"; b_samples="$EVIDENCE_VALUE"
    evidence_raw_perf_block "$raw_s2" "$head_perf_label"; h_block="$EVIDENCE_BLOCK"
    evidence_raw_perf_samples "$h_block" "$head_perf_label"; h_samples="$EVIDENCE_VALUE"
    evidence_raw_perf_rps "$raw_s2" "$base_perf_label"; b_rps="$EVIDENCE_VALUE"
    evidence_raw_perf_rps "$raw_s2" "$head_perf_label"; h_rps="$EVIDENCE_VALUE"
    b_samples_fmt="$(evidence_commas "$b_samples")"
    h_samples_fmt="$(evidence_commas "$h_samples")"
    b_rps_fmt="$(evidence_commas_decimal "$b_rps")"
    h_rps_fmt="$(evidence_commas_decimal "$h_rps")"
    evidence_require_row "docs §19.4" "$section19_4" "$docs_perf_label"
    evidence_expect_literal "docs §19.4 row $docs_perf_label samples/rps" "$EVIDENCE_ROW" \
      "| ${b_samples_fmt} / ${b_rps_fmt} | ${h_samples_fmt} / ${h_rps_fmt} |"
    evidence_expect_literal "campaign sidecar $docs_perf_label base samples" "$sidecar_text" "${b_samples_fmt} samples"
    evidence_expect_literal "campaign sidecar $docs_perf_label head samples" "$sidecar_text" "${h_samples_fmt} samples"
    evidence_expect_literal "campaign sidecar $docs_perf_label base rps" "$sidecar_text" "${b_rps_fmt}"
    evidence_expect_literal "campaign sidecar $docs_perf_label head rps" "$sidecar_text" "${h_rps_fmt}"
  done <<'PERFROWS'
base-perf-async8w1|head-perf-async8w1|8c × 40,000 × 1024 B, workers 1
base-perf-async8w2|head-perf-async8w2|8c × 40,000 × 1024 B, workers 2
PERFROWS

  perf_chain=""
  sidecar_base_chain=""
  sidecar_head_chain=""
  while read -r perf_symbol; do
    [ -n "$perf_symbol" ] || continue
    evidence_raw_perf_block "$raw_s2" "base-perf-async8w1"; b_block="$EVIDENCE_BLOCK"
    evidence_raw_perf_block "$raw_s2" "head-perf-async8w1"; h_block="$EVIDENCE_BLOCK"
    evidence_raw_perf_pct "$b_block" "$perf_symbol" "base-perf-async8w1"; base_pct="$EVIDENCE_VALUE"
    evidence_raw_perf_pct "$h_block" "$perf_symbol" "head-perf-async8w1"; head_pct="$EVIDENCE_VALUE"
    if [ -z "$perf_chain" ]; then
      perf_chain="\`${perf_symbol}\` ${base_pct}% → ${head_pct}%"
      sidecar_base_chain="\`${perf_symbol}\` ${base_pct}%"
      sidecar_head_chain="${head_pct}%"
    else
      perf_chain="${perf_chain}; \`${perf_symbol}\` ${base_pct}% → ${head_pct}%"
      sidecar_base_chain="${sidecar_base_chain} / \`${perf_symbol}\` ${base_pct}%"
      sidecar_head_chain="${sidecar_head_chain} / ${head_pct}%"
    fi
  done <<'PERFSYMS'
__syscall_cancel_arch_end
syscall
mi_free
pthread_mutex_lock
uv__io_poll
PERFSYMS
  sidecar_perf_chain="${sidecar_base_chain} to ${sidecar_head_chain}"
  evidence_require_row "docs §19.4" "$section19_4" "8c × 40,000 × 1024 B, workers 1"
  evidence_expect_literal "docs §19.4 workers-1 top self-time rows" "$EVIDENCE_ROW" "$perf_chain"
  evidence_expect_literal "campaign sidecar workers-1 top self-time rows" "$sidecar_flat" "$sidecar_perf_chain"
  evidence_expect_literal "docs §19.4 workers-2 raw §2 reference" "$section19_4" \
    'selected rows and top-12 extracts in `lock-hotpath-14a0ea4.txt` §2'
  evidence_expect_regex_i "docs §19.4" "$section19_4_flat" 'no profile threshold or paired speedup is claimed'

  printf 'EVIDENCE: Then holds — evidence pin checked %s, %s, %s and %s\n' \
    "$evidence_raw" "$evidence_sidecar" "$evidence_harness" "$evidence_docs"
}

if [ "$scenario" = "EVIDENCE" ]; then
  run_evidence_pin
  exit 0
fi

if [ "$scenario" = "SCOPE" ]; then
  run_scope_pin
  exit 0
fi

if [ "$scenario" = "PARSER" ]; then
  run_parser_selftest
  exit 0
fi

run_parser_selftest

if [ "$scenario" = "all" ]; then
  for c in LH1 LH2 LH3 LH4 LH5 LH6; do
    run_one_case "$c"
  done
  exit 0
fi

run_one_case "$scenario"
exit 0

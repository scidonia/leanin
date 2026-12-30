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
#   nix develop -c bash tests/lock-executor-hotpath-contract.sh INJECT-EVIDENCE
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
# §1-§17 boundary without git or a live clock. `INJECT-EVIDENCE` also reads repository files directly without
# building or running `controls`; it checks the committed `docs/PERFORMANCE.md` P280 section and the P280
# raw/sidecar/formal-impact records and derives its expected values from the raw records. `SCOPE` pins the
# protected-file hashes, the unchanged submission
# wake count, absence of the removed default-driver hooks, and - when `.git` metadata is present - the changed
# path allowlist against the base commit (the exact COUNT-entry union of the 11 original L256 paths plus
# LeanIn/Runtime/Basic.lean, the 8 L293 placement/rehome paths, the 32 A294 async/executor-primitives
# paths, the 16 merged release/0.26.0 and authorized integration paths, the 4 stop-drain-owned paths,
# the 2 raw-vm multi-carrier contract paths, the 55 baseline branch paths already changed at base
# eece636, the 14 E276 evidence paths, the 14 P280 evidence paths, the 2 machine-await documentation
# paths, the 4 owner-origin commit and targeted-wake path entries, the 3 owner-origin paired evidence
# paths, the 11 wake-handshake contract and formal-impact paths, the 4 wake-handshake benchmark,
# harness and campaign-record paths, the leanin-core/leanin-core-proofs package split, the
# 25 new P292 pinned owner-lane/owner-cell contract and measurement paths (LeanIn.lean is shared
# with the A294 paths), the 8 v0.29.0 base-diff paths already changed between SCOPE's `c4373a6`
# base and the item base `494592a` (independent of P295), the 3 new P295 owner-lane eager-send
# caller and measurement fixture paths (OWN9-caller.lean, OWN9-measure.lean and OWN10-caller.lean),
# the v0.29.1 release-note path, the P297 owner-lane eager-read caller path (OWN12-caller.lean), the
# v0.29.2 release-note path already changed at the item base f9f2456, the v0.29.3 release-note path,
# the P300 owner-lane
# eager-receive contract caller, compiled-lowering probe and paired campaign record paths
# (OWN13-caller.lean, OWN13-compiled-probe.lean, bench/results/callgrind-p300-df0a20b.txt,
# bench/results/campaign-p300-df0a20b.md), the P300 pinned-receive documentation contract
# paths (tests/pinned-recv-contract.md, tests/pinned-recv-contract.sh), the 3 P303 proxy owner
# readiness contract paths (tests/proxy-owner-readiness-contract.md, .sh and .lean), and the P304
# pinned client streaming contract paths (tests/pinned-client-streaming-contract.lean/.md/.sh
# and docs/transport.md), the 3 P319 pinned receive fast-path contract paths
# (tests/pinned-recv-fastpath-contract.lean/.md/.sh), the 3 P325 pinned-spawn first-step
# contract paths (tests/pinned-spawn-first-step-contract.lean/.md/.sh), and the v0.34.0/v0.34.1
# release-note paths (docs/releases/0.34.0.md, docs/releases/0.34.1.md));
# without `.git`
# metadata it runs the file
# and symbol checks only.
#
# Exit status: 0 the scenario's Then and all same-run controls hold (for EVIDENCE or INJECT-EVIDENCE, every
# evidence assertion holds);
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
readonly evidence_docs_prefix_sha256="b1ed540400d5c1df744c27cf87eb0e3dda9dd77142f56688f7c72ce0b19be7d6"
readonly inject_docs="docs/PERFORMANCE.md"
readonly inject_callgrind="bench/results/callgrind-p280-f6d09da.txt"
readonly inject_cpu="bench/results/cpu-p280-f6d09da.txt"
readonly inject_echo="bench/results/echo-p280-paired.txt"
readonly inject_campaign="bench/results/campaign-p280-f6d09da.md"
readonly inject_formal="bench/results/p280-formal-impact.md"
readonly inject_base_full="f6d09dae536d347972850f9231f586212bb702a4"
readonly inject_base_short="f6d09da"
readonly inject_head_full="de2c552881bf11df27de983cfa6626356fb74a2c"
readonly inject_head_short="de2c552"
readonly inject_e276_heading='## E276: shared-executor and multi-carrier wake optimization (measured on `eece6363` and `425a9b5`)'
readonly inject_a255_heading='## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)'
readonly inject_a294_heading='## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)'
readonly inject_s22_heading='## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)'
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
  PARSER | LH1 | LH2 | LH3 | LH4 | LH5 | LH6 | EVIDENCE | INJECT-EVIDENCE | SCOPE | all) ;;
  *)
    setup_error "usage: $0 PARSER|LH1|LH2|LH3|LH4|LH5|LH6|EVIDENCE|INJECT-EVIDENCE|SCOPE|all" \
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
    "leanin-core/c/sync_core.c"
  )
  local -a protected_hashes=(
    "24c0103361262e94abaea5f60d09b68e67da8a0be967dbfc274f25c257c74c7d"
    "3c150ffbbda97650224a65242cf1094545336f22040075a7af65f57a3f9717db"
    "cf6ba54c06989156281fc7af6792963ab1270e3ae40a780b013e28b0d12243c5"
    "739ce151f20483a361629eeb85be7d05a01bb0d5a05aeef7ea344b968fae4804"
    "37047948913661e4d2189b2ab06d395ab8268fd4cec11485db4378c252001c7e"
    "814072198123dfee7ed197742bd074a2c19d176d3761455d3b8ca56c74ba24a9"
    "97c27f73f626c07aa110d95f72eb1abdc767ffa9d6498ff7b88abc7482403418"
    "d4dc1d19cb2c2b0c5b35a5660bdfa32449f9e93dbac3fc129dcbf3eda831b1bc"
    "a0a263903231f6e056ae0bf3962a7322dafa645b06725dcf9ab32d3c27565259"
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
  if [ "$async_count" -ne 3 ]; then
    assertion_failed "SCOPE: $scope_netuv uv_async_send line count is $async_count, expected 3"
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
  scope_expect_lineset "$scope_netuv" "uv_async_send" 3 \
    "f8087620f352933ba7e62cd343418b15e3e4e4a56212bd6d7e6d12cfa662b748" "submission wake uv_async_send"
  scope_expect_lineset "$scope_netuv" "direct" 313 \
    "0bfb0fa802f684246a6880572826ecea644bbd96cd83c284411684992b0aac14" "D254 direct token"
  scope_expect_lineset "$scope_io" "direct" 230 \
    "afeb29bb7059423b31095d3ca01a07b1be597387468477d3f74a7068aa012a20" "D254 direct token"
  scope_expect_lineset "$scope_io" "setDelivery" 16 \
    "2c8d2f0c584ee5e04361d0a79dae5b8fe2808c6f39f1d2e15c34e801cf2fd443" "D254 setDelivery token"
  scope_expect_lineset "$scope_netuv" "direct_entry_t" 12 \
    "a914c2d8a9fdb95430f66d17828603b73d7b3a50bdcf30abf18064a226166e44" "D254 direct_entry_t token"
  scope_expect_lineset "$scope_io" "npCtxDirectPoll" 2 \
    "38cebff6e530c1d10505dca8dd4d72b927ee98ea089862d04577db1126bb5b57" "D254 npCtxDirectPoll token"
  scope_expect_zero_with_control "$scope_io" "uv_async_send" "withDefaultLease" \
    "submission wake uv_async_send absence"
  scope_expect_zero_with_control "$scope_netuv" "setDelivery" "uv_async_send" \
    "D254 setDelivery absence"
  scope_function_block "$scope_netuv" push_submit
  push_submit_sha="$(printf '%s\n' "$SCOPE_BLOCK" | sha256sum | cut -d' ' -f1)"
  if [ "$push_submit_sha" != "952664fe787a564730ec4e3233c9ac488b19839a943284e1ede104ec64e10715" ]; then
    assertion_failed "SCOPE: push_submit function block hash changed" \
      "expected=952664fe787a564730ec4e3233c9ac488b19839a943284e1ede104ec64e10715" \
      "observed=$push_submit_sha"
  fi
  scope_function_block "$scope_netuv" np_uv_ctx_writev_t
  writev_sha="$(printf '%s\n' "$SCOPE_BLOCK" | sha256sum | cut -d' ' -f1)"
  if [ "$writev_sha" != "816873dc63ca94f07e85fabb3afc6be9b8ff2c79932645e91a7e35de7857882f" ]; then
    assertion_failed "SCOPE: np_uv_ctx_writev_t function block hash changed" \
      "expected=816873dc63ca94f07e85fabb3afc6be9b8ff2c79932645e91a7e35de7857882f" \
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
drainDirectOn|185bba4a0b4b6c039218ca0830904326299258a2cd5efe24662ef049f647a8a7
connDirectView|c487beb6a54e96cb2a6d415a4b22836226bbe795c9c12b9d896f60fe61ac1e8c
Conn.setDelivery|c46b3206cd3abd83a076beedf0cebb09d4ca3660898777cab137bb98d3f7881f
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
direct_drain|a5bfc5945d90556378f13185ee7a6b11e503fc1ddf22d77ef1d3931533e19330
np_ctx_direct_stamp|7aa4f00383bc9ed503374f23c47c6e68c588b471033ae4f6a14b6438a8499a31
np_ctx_direct_register|124abc04b94e3eba71f2c7c9b74db69cac7b05c6ba8d11b07578e023ddb0e198
np_ctx_direct_take|9821800754e4b155e9d9941eabe08ba0ba334c5a0d2d460c7f05376f9fd59f13
np_ctx_direct_clear|0319bdbc998d6f222ae8fba9ea74626996b5ab2d85dba46ec19479c612ab3217
np_ctx_direct_take_all|bf4927ee2e8781ef06806c07a7b5c13b38be1f64d75524803d4c1c3f52213bfc
np_ctx_direct_live|16402575f97769a929b6cb73cdd35bdc5d8ed60e9c9dea1a959063b4b96b5084
np_ctx_direct_next_deadline|64b28f0bab9bb092a94e8b876593a80233af911ba47a2d7d1ae7fd91803e3598
np_ctx_direct_sweep|23030a23b869ce5db231ceb45e584b720a17a0edf748f0d81f8cdf89af5170a1
direct_counts_result|13fc8173da5c9319bb75dfa6ee3720225d4b634b6215e1b66981dd1703e798de
np_ctx_direct_counts|5c51a9060bcaf43d08691bd81b99c56e77c798e0bf05be2b7fe5b92d71893fb3
np_ctx_direct_note_fallback|36fcf0b009c5ce4c1fa4ad40d38b9e207889b7aedf1aac15d2d250d2ba32f41f
direct_gate_enter|f621e960106256e5d57fdda818f023578f100b18b56ef474f50707ff40132b1b
direct_gate_leave|8f3fc846aaf6b437b79c342880f969883d3bd0d911a5874d4ba4a480b310ac3a
direct_gate_reset|4d099aad23ef3a246e63b7a98f10681843fa70daf216e2767bcf7ee15fe8c850
direct_admit_ctx|ee4fd509605cf35a61a2752c1590f93ae18d3e751cc6a82dd81fa29039fa1fdf
direct_admit_release|fb529500b459bb6d6f2fe3000904b96075a9717b7088754f73a0e0d7df8842b0
np_ctx_direct_read|4cd1b3c064263bdc87cb76a1eebe711b531b417356390befe6b6f4a5a4f86fc3
direct_copy_bytes|5cf05c397d372592178e039d9ee3b6b475f21576d0d933c3e02acbbfd884e120
direct_copy_chunks|812fe9f006c531cdb55d7f47f8591722e25387449b8ebac284b63c82c70c8361
direct_push_writev|bfdb85a0ae2df9a03dd3cd9dc00b3e2c10bae02dfce15234b06451c1e52fbd80
np_ctx_direct_write|b93498aecab677eb130250ca8df51d698b5010a4af28c357c71fb266d2b8a936
np_ctx_direct_writev|2aa193fb979c68bc7c0e265f19d1bb81830e64b89d7d8ade6f6af328094f1cc2
direct_poll_result|208581dc3ff9a7263b836f5cdec65ce3afd6489eee4dd38ef5d2cf7d1ad2abcc
np_ctx_direct_poll|fee7cc9e308492dad0ecd5b6c4808f2d2f0e41d051250979e36e1407add9dbfb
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
readDone|6fe9b0f80860bfa3a331ce7d13569f98e7855bf41289415fd4dc845de327d49e
opDone|ea25f33ba26c1c9a20f81d1a3e141058f685a03de1b2ed27f2e28bf5c59c7c3d
CarrierLoop.driveOnce|67f4d0f3d9904d5ebe5d13a0fe14f44376072be34ddea915b25e3cb6859c4c54
connectPipePinnedAttempt|3b7195beaefb264f96c3a0a185e4f1a4ccd0ad6f509381edaf5f6b41a711fb82
connectPinnedAttempt|0c68acbb99888f094eb268bbd43081634989e7a0dad58be5674b75c72aa98978
recvRaw|8655044db8a747461b6106e4d393c1f84aa2b3af4f89cb98ba95ebcb21b5e728
recvStallRaw|1175cb798bbc66a0f19c319438765354357f59bd1dda5fbf66b56cf37c8d9695
sendRaw|374b454ac76544528f25349ab5073dc9c448f818dcc7e3d7d320b29327260586
sendAllRaw|7546cd2e06892ed9093cce2acded12788544d3beeb13dc9a7eb07e6b99042629
processSpawnPinned|58771f5f4b79d9e997cef96132b52790826e749356f263d666ed692544804a1a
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
scope_allow[docs/releases/0.31.0.md]=1
scope_allow[docs/releases/0.32.0.md]=1
scope_allow[docs/releases/0.32.1.md]=1
scope_allow[tests/pinned-placement-entry-contract.md]=1
scope_allow[tests/pinned-conn-contract.sh]=1
scope_allow[tests/pinned-conn-contract.md]=1
scope_allow[docs/releases/0.30.0.md]=1
    scope_allow[docs/design/10-using.md]=1
    scope_allow[docs/releases/0.27.1.md]=1
    scope_allow[tests/interpreter-loader-contract.md]=1
    scope_allow[tests/interpreter-loader-contract.sh]=1
    scope_allow[LeanIn/Model/EventLoopSeam.lean]=1
    scope_allow[docs/design/20-event-loop-seam.md]=1
    scope_allow[tests/event-loop-seam-contract.md]=1
    scope_allow[tests/event-loop-seam-contract.sh]=1
    scope_allow[tests/sync-core-semaphore-waiter-trace-contract.md]=1
    scope_allow[tests/sync-core-semaphore-waiter-trace-contract.sh]=1
    scope_allow[tests/sync-core-semaphore-waiter-trace-driver.c]=1
    scope_allow[LeanIn/Net/BufReader.lean]=1
    scope_allow[LeanIn/Net/BufWriter.lean]=1
    scope_allow[LeanIn/Net/Pipe.lean]=1
    scope_allow[LeanIn/Net/SelfStdio.lean]=1
    scope_allow[LeanIn/Net/Tcp.lean]=1
    scope_allow[LeanIn/Net/Transport.lean]=1
    scope_allow[docs/transport.md]=1
    scope_allow[tests/connected-stream-finish-contract.lean]=1
    scope_allow[tests/connected-stream-finish-contract.md]=1
    scope_allow[tests/connected-stream-finish-contract.sh]=1
    scope_allow[tests/stream-contract.md]=1
    scope_allow[docs/releases/0.29.2.md]=1
    scope_allow[docs/releases/0.29.3.md]=1
    scope_allow[docs/releases/0.28.1.md]=1
    scope_allow[docs/releases/0.28.0.md]=1
    scope_allow[LeanIn/Runtime/VM.lean]=1
    scope_allow[docs/design/14-direct-machine-fast-path.md]=1
    scope_allow[tests/owner-lane-arms-contract.lean]=1
    scope_allow[tests/owner-lane-arms-contract.md]=1
    scope_allow[tests/owner-lane-arms-contract.sh]=1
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
    scope_allow[tests/pinned-client-streaming-contract.lean]=1
    scope_allow[tests/pinned-client-streaming-contract.md]=1
    scope_allow[tests/pinned-client-streaming-contract.sh]=1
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
    scope_allow[tests/raw-vm-multi-carrier-contract.md]=1
    scope_allow[tests/raw-vm-multi-carrier-contract.sh]=1
    scope_allow[tests/pinned-caller-owned-serve-contract.md]=1
    scope_allow[tests/pinned-caller-owned-serve-contract.sh]=1
    scope_allow[LeanIn/Model/PinnedCellCore.lean]=1
    scope_allow[LeanIn/Model/RuntimeBoundary.lean]=1
    scope_allow[c/pinned_cell.c]=1
    scope_allow[docs/design/18-pinned-cell-refinement.md]=1
    scope_allow[docs/design/19-runtime-boundary.md]=1
    scope_allow[tests/pinned-cell-core-refinement-contract.md]=1
    scope_allow[tests/pinned-cell-core-refinement-contract.sh]=1
    scope_allow[tests/pinned-cell-core-refinement-driver.c]=1
    scope_allow[tests/runtime-boundary-contract.md]=1
    scope_allow[tests/runtime-boundary-contract.sh]=1
    scope_allow[LeanIn/Model/LaneHandoffSpsc.lean]=1
    scope_allow[c/lane_handoff_spsc.c]=1
    scope_allow[docs/design/17-spsc-refinement.md]=1
    scope_allow[tests/spsc-core-refinement-contract.md]=1
    scope_allow[tests/spsc-core-refinement-contract.sh]=1
    scope_allow[tests/spsc-core-refinement-driver.c]=1
    scope_allow[lake-manifest.json]=1
    scope_allow[leanin-core/LeanInCore.lean]=1
    scope_allow[leanin-core/LeanInCore/Model/RuntimeContract.lean]=1
    scope_allow[leanin-core/lake-manifest.json]=1
    scope_allow[leanin-core/lakefile.lean]=1
    scope_allow[leanin-core/lean-toolchain]=1
    scope_allow[leanin-core-proofs/LeanInCoreProofs.lean]=1
    scope_allow[leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean]=1
    scope_allow[leanin-core-proofs/C/sync-core-channel-trace-driver.c]=1
    scope_allow[leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c]=1
    scope_allow[leanin-core-proofs/lake-manifest.json]=1
    scope_allow[leanin-core-proofs/lakefile.lean]=1
    scope_allow[leanin-core-proofs/lean-toolchain]=1
    scope_allow[LeanIn/Task/Sync.lean]=1
    scope_allow[bench/PROTOCOL.md]=1
    scope_allow[bench/dispatch.sh]=1
    scope_allow[docs/channels.md]=1
    scope_allow[leanin-core/LeanInCore/Native/SyncCore.lean]=1
    scope_allow[leanin-core/LeanInCore/Sync/Ops.lean]=1
    scope_allow[leanin-core/c/sync_core.c]=1
    scope_allow[tests/core-package-contract.md]=1
    scope_allow[tests/core-package-contract.sh]=1
    scope_allow[tests/effect-naming-contract.sh]=1
    scope_allow[tests/lane-benchmark-contract.md]=1
    scope_allow[tests/lane-benchmark-contract.sh]=1
    scope_allow[tests/lane-integration-contract.md]=1
    scope_allow[tests/lane-integration-contract.sh]=1
    scope_allow[tests/mpsc-handoff-contract.sh]=1
    scope_allow[tests/mpsc-handoff-contract.md]=1
    scope_allow[tests/mpsc-control-contract.sh]=1
    scope_allow[tests/mpsc-handoff/bench.sh]=1
    scope_allow[tests/native-sync-contract.md]=1
    scope_allow[tests/native-sync-contract.sh]=1
    scope_allow[tests/native-sync/fixture.lean]=1
    scope_allow[tests/vm-errors-contract.sh]=1
    scope_allow[tests/channel-mailbox-contract.sh]=1
    scope_allow[tests/channel-mailbox-contract.md]=1
    scope_allow[tests/channel-owner-route-contract.sh]=1
    scope_allow[tests/channel-owner-route-contract.md]=1
    # Machine-await documentation paths updated for the D43 last-entry pin.
    scope_allow[tests/machine-await-contract.sh]=1
    scope_allow[tests/machine-await-contract.md]=1
    # P292 pinned owner-lane and owner-cell contract and measurement paths.
    scope_allow[LeanIn.lean]=1
    scope_allow[LeanIn/Runtime/OwnerLaneCell.lean]=1
    scope_allow[tests/pinned-owner-cell-contract.md]=1
    scope_allow[tests/pinned-owner-cell-contract.sh]=1
    scope_allow[tests/pinned-owner-cell/OC-base-control.lean]=1
    scope_allow[tests/pinned-owner-cell/OC-base-module-probe.lean]=1
    scope_allow[tests/pinned-owner-cell/OC-base-probe.lean]=1
    scope_allow[tests/pinned-owner-cell/OC-caller.lean]=1
    scope_allow[tests/pinned-owner-cell/OC-driver.c]=1
    scope_allow[tests/pinned-owner-cell/OC-measure.lean]=1
    scope_allow[tests/pinned-owner-lane-contract.md]=1
    scope_allow[tests/pinned-owner-lane-contract.sh]=1
    scope_allow[tests/pinned-owner-lane/OWN1-base-control.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN1-base-probe.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN1-caller.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN1-measure.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN1-peer.c]=1
    scope_allow[tests/pinned-owner-lane/OWN2-base-control.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN2-base-probe.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN2-caller.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN2-measure.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN5-base-control.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN5-base-probe.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN5-caller.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN5-measure.lean]=1
    scope_allow[tests/pinned-private-lane.sh]=1
    # P295 owner-lane eager-send caller and measurement fixture paths.
    scope_allow[tests/pinned-owner-lane/OWN9-caller.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN9-measure.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN10-caller.lean]=1
    # P297 owner-lane eager-read caller path and the v0.29.1 release note already changed at the item base.
    scope_allow[tests/pinned-owner-lane/OWN12-caller.lean]=1
    scope_allow[docs/releases/0.29.1.md]=1
    # P300 owner-lane eager-receive contract caller and compiled-lowering probe paths.
    scope_allow[tests/pinned-owner-lane/OWN13-caller.lean]=1
    scope_allow[tests/pinned-owner-lane/OWN13-compiled-probe.lean]=1
    # P300 paired callgrind measurement record and campaign sidecar paths.
    scope_allow[bench/results/callgrind-p300-df0a20b.txt]=1
    scope_allow[bench/results/campaign-p300-df0a20b.md]=1
    # P300 pinned-receive documentation contract paths.
    scope_allow[tests/pinned-recv-contract.md]=1
    scope_allow[tests/pinned-recv-contract.sh]=1
    # v0.29.0 base-diff paths already changed between the c4373a6 SCOPE base and item base 494592a.
    scope_allow[docs/releases/0.29.0.md]=1
    scope_allow[examples/handler-package/lake-manifest.json]=1
    scope_allow[examples/handler-package/lakefile.lean]=1
    scope_allow[tests/async-diagnostics.sh]=1
    scope_allow[tests/handler-package.sh]=1
    scope_allow[tests/native-abort-contract.sh]=1
    scope_allow[tests/pinned-api-contract.sh]=1
    scope_allow[tests/visibility-modifier-contract.sh]=1
    # W291 wake-handshake contract and formal-impact paths.
    scope_allow[tests/wake-handshake-contract.md]=1
    scope_allow[tests/wake-handshake-contract.sh]=1
    scope_allow[tests/wake-handshake-driver.c]=1
    scope_allow[tests/wake-handshake-lean-contract.lean]=1
    scope_allow[tests/wake-handshake-lean-contract.md]=1
    scope_allow[tests/wake-handshake-lean-contract.sh]=1
    scope_allow[tests/wake-handshake-lean-observer.c]=1
    scope_allow[tests/wake-handshake-write-contract.md]=1
    scope_allow[tests/wake-handshake-write-contract.sh]=1
    scope_allow[tests/wake-handshake-write-driver.c]=1
    scope_allow[bench/results/w291-formal-impact.md]=1
    scope_allow[bench/wake-handshake.c]=1
    scope_allow[bench/wake-handshake.sh]=1
    scope_allow[bench/results/wake-handshake-02b4c9c.txt]=1
    scope_allow[bench/results/campaign-wake-handshake-02b4c9c.md]=1
    # L293 chosen-worker placement, rehomed serve and placement measurement paths.
    scope_allow[tests/chosen-worker-placement-contract.md]=1
    scope_allow[tests/chosen-worker-placement-contract.sh]=1
    scope_allow[tests/rehomed-serve-contract.md]=1
    scope_allow[tests/rehomed-serve-contract.sh]=1
    scope_allow[bench/placement.sh]=1
    scope_allow[bench/placement.lean]=1
    scope_allow[bench/results/placement-b8d9251.txt]=1
    scope_allow[bench/results/campaign-placement-b8d9251.md]=1
    # A294 async/executor-primitives paths.
    scope_allow[LeanIn/Runtime/AwaitSlot.lean]=1
    scope_allow[LeanIn/Runtime/Blocking.lean]=1
    scope_allow[LeanIn/Runtime/Driver.lean]=1
    scope_allow[LeanIn/Runtime/InlineStart.lean]=1
    scope_allow[LeanIn/Runtime/Scope.lean]=1
    scope_allow[LeanIn/Runtime/StreamMailbox.lean]=1
    scope_allow[LeanIn/Sched/LaneProvenance.lean]=1
    scope_allow[LeanIn/Sched/PoolStep.lean]=1
    scope_allow[LeanIn/Task/Slot.lean]=1
    scope_allow[bench/async-primitives.sh]=1
    scope_allow[bench/async-primitives/ExistingBench.lean]=1
    scope_allow[bench/async-primitives/NewPrimitivesBench.lean]=1
    scope_allow[bench/results/async-primitives-0a295a9c66317cc1e21aa9dcf69091522dad7075.txt]=1
    scope_allow[bench/results/campaign-0a295a9c66317cc1e21aa9dcf69091522dad7075.md]=1
    scope_allow[docs/design/21-async-executor-primitives.md]=1
    scope_allow[tests/async-primitives-doc-contract.md]=1
    scope_allow[tests/async-primitives-doc-contract.sh]=1
    scope_allow[tests/async-wait-contract.md]=1
    scope_allow[tests/async-wait-contract.sh]=1
    scope_allow[tests/await-slot-contract.lean]=1
    scope_allow[tests/await-slot-contract.md]=1
    scope_allow[tests/await-slot-contract.sh]=1
    scope_allow[tests/direct-blocking-contract.lean]=1
    scope_allow[tests/direct-blocking-contract.md]=1
    scope_allow[tests/direct-blocking-contract.sh]=1
    scope_allow[tests/inline-start-contract.lean]=1
    scope_allow[tests/inline-start-contract.md]=1
    scope_allow[tests/inline-start-contract.sh]=1
    scope_allow[tests/stream-mailbox-contract.lean]=1
    scope_allow[tests/stream-mailbox-contract.md]=1
    scope_allow[tests/stream-mailbox-contract.sh]=1
    # P305 per-worker ownership binding and chosen-worker stream-job contract paths.
    scope_allow[tests/stream-job-ownership-contract.lean]=1
    scope_allow[tests/stream-job-ownership-contract.md]=1
    scope_allow[tests/stream-job-ownership-contract.sh]=1
    # Owner-origin commit contract, owner-fast-path, targeted-wake and paired evidence paths.
    scope_allow[tests/owner-origin-commit-contract.md]=1
    scope_allow[tests/owner-origin-commit-contract.sh]=1
    scope_allow[bench/results/owner-origin-paired-harness.sh]=1
    scope_allow[bench/results/owner-origin-paired-d86e73c.txt]=1
    scope_allow[bench/results/campaign-owner-origin-d86e73c.md]=1
    # Bounded native stream-job queue coordinator and contract paths.
    scope_allow[LeanIn/Runtime/StreamJob.lean]=1
    scope_allow[LeanIn/Runtime/LaneHandoff/Mpsc.lean]=1
    scope_allow[c/stream_job.c]=1
    scope_allow[tests/stream-job-queue-contract.md]=1
    scope_allow[tests/stream-job-queue-contract.sh]=1
    scope_allow[tests/stream-job-queue-contract.lean]=1
    # P303 proxy owner readiness contract paths.
    scope_allow[tests/proxy-owner-readiness-contract.md]=1
    scope_allow[tests/proxy-owner-readiness-contract.sh]=1
    scope_allow[tests/proxy-owner-readiness-contract.lean]=1
    # P302 bounded client-Pinned internal fast-path contract paths.
    scope_allow[tests/pinned-client-fastpath-contract.md]=1
    scope_allow[tests/pinned-client-fastpath-contract.sh]=1
    scope_allow[tests/pinned-client-fastpath-contract.lean]=1
    # Issue #317 owner-lane readiness contract paths.
    scope_allow[tests/owner-lane-readiness-contract.md]=1
    scope_allow[tests/owner-lane-readiness-contract.sh]=1
    scope_allow[tests/owner-lane-readiness-contract.lean]=1
    # P308 pollable descriptor source contract, documentation and pin-fixture paths.
    scope_allow[tests/pollable-fd-contract.lean]=1
    scope_allow[tests/pollable-fd-contract.md]=1
    scope_allow[tests/pollable-fd-contract.sh]=1
    # P332 cross-carrier IoSource wake contract paths.
    scope_allow[tests/iowake-multicarrier-contract.lean]=1
    scope_allow[tests/iowake-multicarrier-contract.md]=1
    scope_allow[tests/iowake-multicarrier-contract.sh]=1
    scope_allow[docs/design/00-glossary.md]=1
    scope_allow[docs/design/06-io-and-timers.md]=1
    scope_allow[docs/design/13-runtime-contract.md]=1
    scope_allow[docs/transport.md]=1
    scope_allow[docs/decisions.md]=1
    scope_allow[AGENTS.md]=1
    scope_allow[README.md]=1
    scope_allow[docs/interface.md]=1
    scope_allow[docs/async-guide.md]=1
    scope_allow[tests/compiled-item-guard-contract.md]=1
    scope_allow[tests/compiled-item-guard-contract.sh]=1
    scope_allow[tests/direct-machine-fast-path-contract.md]=1
    scope_allow[tests/direct-machine-fast-path-contract.sh]=1
    scope_allow[tests/machine-direct-connection-contract.md]=1
    scope_allow[tests/machine-direct-connection-contract.sh]=1
    scope_allow[tests/chosen-worker-placement-contract.md]=1
    scope_allow[tests/chosen-worker-placement-contract.sh]=1
    scope_allow[tests/rehomed-serve-contract.md]=1
    scope_allow[tests/rehomed-serve-contract.sh]=1
    scope_allow[tests/lock-executor-hotpath-contract.md]=1
    scope_allow[tests/lock-executor-hotpath-contract.sh]=1
scope_allow[docs/releases/0.31.0.md]=1
scope_allow[docs/releases/0.32.0.md]=1
scope_allow[docs/releases/0.32.1.md]=1
scope_allow[tests/pinned-placement-entry-contract.md]=1
scope_allow[tests/pinned-conn-contract.sh]=1
scope_allow[tests/pinned-conn-contract.md]=1
    scope_allow[tests/event-loop-seam-contract.md]=1
    scope_allow[tests/event-loop-seam-contract.sh]=1
    scope_allow[tests/dogfood-census-contract.md]=1
    scope_allow[tests/dogfood-census-contract.sh]=1
    # S316 submitted cancel/drain lifecycle contract paths.
    scope_allow[tests/submitted-cancel-contract.lean]=1
    scope_allow[tests/submitted-cancel-contract.md]=1
    scope_allow[tests/submitted-cancel-contract.sh]=1
    # P319 pinned receive fast-path contract paths.
    scope_allow[tests/pinned-recv-fastpath-contract.lean]=1
    scope_allow[tests/pinned-recv-fastpath-contract.md]=1
    scope_allow[tests/pinned-recv-fastpath-contract.sh]=1
    scope_allow[tests/pinned-owner-lane/OWN15-slot-probe.c]=1
    scope_allow[LeanIn/Runtime/PinnedCell.lean]=1
    # P311 cooperative blocking cancellation token contract paths.
    scope_allow[tests/blocking-cancel-contract.lean]=1
    scope_allow[tests/blocking-cancel-contract.md]=1
    scope_allow[tests/blocking-cancel-contract.sh]=1
    scope_allow[docs/tokio-workplan.md]=1
    # P322 asynchronous filesystem bridge and pin-update paths.
    scope_allow[LeanIn/FS/Error.lean]=1
    scope_allow[LeanIn/FS/File.lean]=1
    scope_allow[LeanIn/FS/Bridge.lean]=1
    scope_allow[leanin-core/c/file_core.c]=1
    scope_allow[leanin-core/LeanInCore/Native/FileCore.lean]=1
    scope_allow[tests/filesystem-file-contract.md]=1
    scope_allow[tests/filesystem-file-contract.sh]=1
    scope_allow[tests/filesystem-file-contract.lean]=1
    # P323 asynchronous filesystem namespace contract and pin-update paths.
    scope_allow[LeanIn/FS/Namespace.lean]=1
    scope_allow[tests/filesystem-namespace-contract.md]=1
    scope_allow[tests/filesystem-namespace-contract.sh]=1
    scope_allow[tests/filesystem-namespace-contract.lean]=1
    # P325 pinned-spawn first-step contract and pin-update paths.
    scope_allow[tests/pinned-spawn-first-step-contract.md]=1
    scope_allow[tests/pinned-spawn-first-step-contract.sh]=1
    scope_allow[tests/pinned-spawn-first-step-contract.lean]=1
    # P329 opt-in metered task-lifecycle counters contract and protected path.
    scope_allow[LeanIn/Task/Basic.lean]=1
    scope_allow[tests/task-lifecycle-counters-contract.lean]=1
    scope_allow[tests/task-lifecycle-counters-contract.md]=1
    scope_allow[tests/task-lifecycle-counters-contract.sh]=1
    # P322 base-diff documentation paths already present at the item base dcc0bdc (absent at c4373a6).
    scope_allow[docs/notes/LeanIn_AsyncFilesystem_Design.md]=1
    scope_allow[docs/notes/LeanIn_OwnerWait_Lockfree_Design.md]=1
    scope_allow[docs/releases/0.33.0.md]=1
    # v0.34.0/v0.34.1/v0.34.2 release-note paths.
    scope_allow[docs/releases/0.34.0.md]=1
    scope_allow[docs/releases/0.34.1.md]=1
    scope_allow[docs/releases/0.34.2.md]=1
    scope_allow[docs/releases/0.35.0.md]=1
    scope_allow[docs/releases/0.36.0.md]=1
    scope_allow[docs/releases/0.37.0.md]=1
    # P327 hidden Local, ContextRoute, TraceContext and Service contract/doc paths.
    scope_allow[LeanIn/Async/Machine.lean]=1
    scope_allow[LeanIn/Async/Service.lean]=1
    scope_allow[LeanIn/Async/StdAsync.lean]=1
    scope_allow[LeanIn/Net/Process.lean]=1
    scope_allow[LeanIn/Task/Basic.lean]=1
    scope_allow[LeanIn/TraceContext.lean]=1
    scope_allow[docs/design/08-service.md]=1
    scope_allow[tests/local-propagation-contract.lean]=1
    scope_allow[tests/local-propagation-contract.md]=1
    scope_allow[tests/local-propagation-contract.sh]=1
    scope_allow[tests/machine-bracket-contract.sh]=1
    scope_allow[tests/machine-bracket-contract.md]=1
    scope_allow[tests/machine-composition-contract.sh]=1
    scope_allow[tests/machine-composition-contract.md]=1
    scope_allow[tests/native-abort-contract.md]=1
    scope_allow[tests/vm-errors-contract.md]=1
    scope_allow[tests/async-diagnostics/unthreaded-param.lean]=1
    scope_allow[tests/pinned-recv/PR-bf-caller.lean]=1
    scope_allow[tests/trace-context-contract.lean]=1
    scope_allow[tests/trace-context-contract.md]=1
    scope_allow[tests/trace-context-contract.sh]=1
    # Unix socket peer credentials, long-lived serve, connection decision and PipeTest paths (#337-#340).
    scope_allow[LeanIn/Exe/PipeTest.lean]=1
    scope_allow[LeanIn/Net/Unix.lean]=1
    scope_allow[docs/notes/LeanIn_Unix_Connection_Abstraction.md]=1
    scope_allow[tests/unix-long-lived-serve-contract.lean]=1
    scope_allow[tests/unix-long-lived-serve-contract.md]=1
    scope_allow[tests/unix-long-lived-serve-contract.sh]=1
    scope_allow[tests/unix-peer-credentials-contract.lean]=1
    scope_allow[tests/unix-peer-credentials-contract.md]=1
    scope_allow[tests/unix-peer-credentials-contract.sh]=1
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      if [ -z "${scope_allow[$path]+x}" ]; then
        assertion_failed "SCOPE: changed path is outside the C12 allowlist: $path"
      fi
    done <<< "$changed_paths"
    git_checked="yes"
  fi
  if [ "$git_checked" = "yes" ]; then
    printf 'SCOPE: Then holds — protected file hashes, c/netuv.c uv_async_send count 3, removed-driver-hook absence and changed-path allowlist verified\n'
  else
    printf 'SCOPE: Then holds — protected file hashes, c/netuv.c uv_async_send count 3 and removed-driver-hook absence verified (no .git metadata: changed-path allowlist check skipped)\n'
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

declare -A INJECT_ATTR_STATUS=()
declare -A INJECT_ATTR_SELF=()
declare -A INJECT_ATTR_INCL=()
declare -A INJECT_ATTR_CALLS=()

inject_require_file() {
  local path="$1"
  if [ ! -f "$path" ]; then
    setup_error "INJECT-EVIDENCE: required file is missing: $path"
  fi
  if [ ! -r "$path" ]; then
    setup_error "INJECT-EVIDENCE: required file is unreadable: $path"
  fi
  if [ ! -s "$path" ]; then
    setup_error "INJECT-EVIDENCE: required file is empty: $path"
  fi
}

inject_expect_literal() {
  local name="$1" haystack="$2" needle="$3"
  if ! grep -Fq -- "$needle" <<< "$haystack"; then
    assertion_failed "$name does not contain required literal [$needle]"
  fi
}

inject_contains() {
  grep -Fq -- "$2" <<< "$1"
}

inject_expect_regex() {
  local name="$1" haystack="$2" pattern="$3"
  if ! grep -Eq -- "$pattern" <<< "$haystack"; then
    assertion_failed "$name does not match required pattern [$pattern]"
  fi
}

inject_expect_regex_i() {
  local name="$1" haystack="$2" pattern="$3"
  if ! grep -Eiq -- "$pattern" <<< "$haystack"; then
    assertion_failed "$name does not match required pattern (case-insensitive) [$pattern]"
  fi
}

inject_flat() {
  printf '%s\n' "$1" | tr '\n' ' ' | tr -s ' '
}

inject_bt() {
  printf '`%s`' "$1"
}

inject_commas() {
  evidence_commas "$1"
}

inject_commas_decimal() {
  evidence_commas_decimal "$1"
}

inject_join() {
  local sep="$1"; shift
  local out="" v
  for v in "$@"; do
    if [ -z "$out" ]; then out="$v"; else out="${out}${sep}${v}"; fi
  done
  printf '%s' "$out"
}

inject_kv() {
  local line="$1" key="$2" which="${3:-last}" all out
  all="$(printf '%s\n' "$line" | tr '|' '\n' | sed -n "s/^${key}=//p")"
  if [ "$which" = first ]; then
    out="$(printf '%s\n' "$all" | head -n1)"
  else
    out="$(printf '%s\n' "$all" | tail -n1)"
  fi
  printf '%s' "$out"
}

inject_pct_change() {
  local b="$1" h="$2"
  awk -v b="$b" -v h="$h" 'BEGIN { printf "%.2f", (h - b) / b * 100 }'
}

inject_pct_share() {
  local part="$1" total="$2"
  awk -v p="$part" -v t="$total" 'BEGIN { printf "%.2f", p / t * 100 }'
}

inject_lane_helper_totals() {
  local lam="$1" boxed="$2" mutex="$3" entry="$4"
  local total with_entry
  total=$((lam + boxed + mutex))
  with_entry=$((total + entry))
  printf '%s %s' "$total" "$with_entry"
}

inject_lane_helper_phrase() {
  local total with_entry
  read -r total with_entry <<< "$(inject_lane_helper_totals "$1" "$2" "$3" "$4")"
  printf 'its lambda/boxed/mutex helper symbols total %s self Ir, %s including the entry symbol' \
    "$(inject_commas "$total")" "$(inject_commas "$with_entry")"
}

inject_ir_per_req() {
  local total="$1"
  awk -v t="$total" 'BEGIN { printf "%.1f", t / 2048 }'
}

inject_stats5() {
  local decimals="$1"
  LC_ALL=C sort -n | LC_ALL=C awk -v d="$decimals" '{
    a[NR] = $1
  }
  END {
    if (NR != 5) exit 3
    if (d == 4) printf "%.4f %.4f %.4f", a[3], a[1], a[NR]
    else printf "%.1f %.1f %.1f", a[3], a[1], a[NR]
  }'
}

inject_find_row() {
  local name="$1" text="$2" c2="$3" v2="$4" c3="$5" v3="$6" c4="${7:-0}" v4="${8:-0}"
  local row
  row="$(printf '%s\n' "$text" | awk -F'|' -v c2="$c2" -v v2="$v2" -v c3="$c3" -v v3="$v3" -v c4="$c4" -v v4="$v4" '
    function trim(s){gsub(/^[[:space:]]+|[[:space:]]+$/,"",s); return s}
    /^\|/ {
      if (trim($c2) != v2) next
      if (c3 > 0 && trim($c3) != v3) next
      if (c4 > 0 && trim($c4) != v4) next
      print $0; exit
    }')"
  if [ -z "$row" ]; then
    assertion_failed "$name table row is absent for column $c2=[$v2] column $c3=[$v3]${c4:+ column $c4=[$v4]}"
  fi
  INJECT_ROW="$row"
}

inject_expect_cell() {
  local name="$1" row="$2" idx="$3" want="$4" got
  got="$(printf '%s\n' "$row" | awk -F'|' -v i="$idx" 'function trim(s){gsub(/^[[:space:]]+|[[:space:]]+$/,"",s); return s} { print trim($i) }')"
  if [ "$got" != "$want" ]; then
    assertion_failed "$name cell $idx mismatch: got [$got], expected [$want]" "row=[$row]"
  fi
}

inject_raw_section() {
  local text="$1" marker="$2" block
  block="$(awk -v m="$marker" 'found && (/^== / || /^## /){exit} $0==m{found=1;next} found{print}' <<< "$text")"
  if [ -z "$block" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: missing block [$marker]"
  fi
  INJECT_BLOCK="$block"
}

inject_callgrind_label_total() {
  local label="$1" block total_lines unac_lines comp_lines total unac comp
  inject_raw_section "$callgrind_text" "## $label"
  block="$INJECT_BLOCK"
  total_lines="$(grep -c -E '^TOTAL_IR=[0-9]+$' <<< "$block" || true)"
  if [ "$total_lines" -ne 1 ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label has $total_lines TOTAL_IR row(s), expected 1"
  fi
  total="$(sed -n 's/^TOTAL_IR=//p' <<< "$block" | head -n1)"
  unac_lines="$(grep -c -E '^UNACCOUNTED_IR=' <<< "$block" || true)"
  if [ "$unac_lines" -ne 1 ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label has $unac_lines UNACCOUNTED_IR row(s), expected 1"
  fi
  unac="$(grep -E '^UNACCOUNTED_IR=' <<< "$block" | head -n1)"
  if [ "$unac" != "UNACCOUNTED_IR=0" ]; then
    assertion_failed "raw label $label UNACCOUNTED_IR is not 0" "line=[$unac]"
  fi
  comp_lines="$(grep -c -E '^COMPLETENESS=' <<< "$block" || true)"
  if [ "$comp_lines" -ne 1 ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label has $comp_lines COMPLETENESS row(s), expected 1"
  fi
  comp="$(grep -E '^COMPLETENESS=' <<< "$block" | head -n1)"
  if [ "$comp" != "COMPLETENESS=ok" ]; then
    assertion_failed "raw label $label COMPLETENESS is not ok" "line=[$comp]"
  fi
  INJECT_TOTAL="$total"
}

inject_callgrind_bucket() {
  local label="$1" bucket="$2" block line
  inject_raw_section "$callgrind_text" "## $label"
  block="$INJECT_BLOCK"
  line="$(grep -F "BUCKET|${bucket}|" <<< "$block" | head -n1 || true)"
  if [ -z "$line" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label has no BUCKET row for $bucket"
  fi
  INJECT_BUCKET_SELF="$(sed -n 's/.*|self_ir=\([0-9][0-9]*\)|.*/\1/p' <<< "$line")"
  INJECT_BUCKET_SHARE="$(sed -n 's/.*|share=\([0-9.]*%\).*/\1/p' <<< "$line")"
  if [ -z "$INJECT_BUCKET_SELF" ] || [ -z "$INJECT_BUCKET_SHARE" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label BUCKET row is unparsable" "line=[$line]"
  fi
}

inject_callgrind_top_self_section() {
  local label="$1" block top
  inject_raw_section "$callgrind_text" "## $label"
  block="$INJECT_BLOCK"
  top="$(awk '/^--- TOP_SELF ---$/{p=1;next} /^--- /{if(p) exit} p' <<< "$block")"
  if [ -z "$top" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label has no TOP_SELF section"
  fi
  INJECT_BLOCK="$top"
}

inject_callgrind_top_self_exact() {
  local label="$1" symbol="$2" top line
  inject_callgrind_top_self_section "$label"
  top="$INJECT_BLOCK"
  line="$(grep -F "SYMBOL|${symbol}|" <<< "$top" | head -n1 || true)"
  if [ -z "$line" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label TOP_SELF has no $symbol row"
  fi
  INJECT_TOP_SELF="$(sed -n 's/.*|self_ir=\([0-9][0-9]*\)|.*/\1/p' <<< "$line")"
  INJECT_TOP_SHARE="$(sed -n 's/.*|share=\([0-9.]*%\).*/\1/p' <<< "$line")"
  if [ -z "$INJECT_TOP_SELF" ] || [ -z "$INJECT_TOP_SHARE" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label TOP_SELF $symbol row is unparsable" "line=[$line]"
  fi
}

inject_callgrind_top_self_substring() {
  local label="$1" needle="$2" top line
  inject_callgrind_top_self_section "$label"
  top="$INJECT_BLOCK"
  line="$(grep -F "SYMBOL|" <<< "$top" | grep -F -- "$needle" | head -n1 || true)"
  if [ -z "$line" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label TOP_SELF has no symbol containing [$needle]"
  fi
  INJECT_TOP_SELF="$(sed -n 's/.*|self_ir=\([0-9][0-9]*\)|.*/\1/p' <<< "$line")"
  INJECT_TOP_SHARE="$(sed -n 's/.*|share=\([0-9.]*%\).*/\1/p' <<< "$line")"
  if [ -z "$INJECT_TOP_SELF" ] || [ -z "$INJECT_TOP_SHARE" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label TOP_SELF symbol containing [$needle] is unparsable" "line=[$line]"
  fi
}

inject_callgrind_bucket_symbol_exact() {
  local label="$1" bucket="$2" symbol="$3" block sec line
  inject_raw_section "$callgrind_text" "## $label"
  block="$INJECT_BLOCK"
  sec="$(awk -v b="$bucket" '
    /^--- TOP_BY_BUCKET ---$/{p=1; next}
    p && /^--- /{exit}
    p && $0 == ("=== " b){f=1; next}
    p && f && /^=== /{exit}
    f{print}' <<< "$block")"
  if [ -z "$sec" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label has no TOP_BY_BUCKET section for $bucket"
  fi
  line="$(grep -F "SYMBOL|${symbol}|" <<< "$sec" | head -n1 || true)"
  if [ -z "$line" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label TOP_BY_BUCKET $bucket has no $symbol row"
  fi
  INJECT_BUCKET_SYMBOL_SELF="$(sed -n 's/.*|self_ir=\([0-9][0-9]*\)|.*/\1/p' <<< "$line")"
  if [ -z "$INJECT_BUCKET_SYMBOL_SELF" ]; then
    setup_error "INJECT-EVIDENCE: malformed raw record: label $label TOP_BY_BUCKET $bucket $symbol row is unparsable" "line=[$line]"
  fi
}

inject_attr_load() {
  local label="$1"; shift
  local symbol line rest key
  inject_raw_section "$callgrind_text" "== $label"
  INJECT_ATTR_BLOCK="$INJECT_BLOCK"
  for symbol in "$@"; do
    line="$(grep -F "  ${symbol}: " <<< "$INJECT_ATTR_BLOCK" | head -n1 || true)"
    if [ -z "$line" ]; then
      setup_error "INJECT-EVIDENCE: malformed raw record: missing attribution line for [$symbol] in $label"
    fi
    rest="${line#"  ${symbol}: "}"
    key="$label|$symbol"
    if [ "$rest" = "absent" ]; then
      INJECT_ATTR_STATUS["$key"]="absent"
      INJECT_ATTR_SELF["$key"]=""
      INJECT_ATTR_INCL["$key"]=""
      INJECT_ATTR_CALLS["$key"]=""
    elif [[ "$rest" =~ ^self=([0-9]+)\ incl=([0-9]+)\ calls=([0-9]+)$ ]]; then
      INJECT_ATTR_STATUS["$key"]="present"
      INJECT_ATTR_SELF["$key"]="${BASH_REMATCH[1]}"
      INJECT_ATTR_INCL["$key"]="${BASH_REMATCH[2]}"
      INJECT_ATTR_CALLS["$key"]="${BASH_REMATCH[3]}"
    else
      setup_error "INJECT-EVIDENCE: malformed raw record: attribution line for [$symbol] in $label is unparsable" "line=[$line]"
    fi
  done
}

inject_attr_get() {
  local label="$1" symbol="$2" key
  key="$label|$symbol"
  if [ "${INJECT_ATTR_STATUS[$key]-}" != "present" ]; then
    assertion_failed "raw attribution $label $symbol is not present" "status=[${INJECT_ATTR_STATUS[$key]-}]"
  fi
  INJECT_ATTR_SELF="${INJECT_ATTR_SELF[$key]}"
  INJECT_ATTR_INCL="${INJECT_ATTR_INCL[$key]}"
  INJECT_ATTR_CALLS="${INJECT_ATTR_CALLS[$key]}"
}

inject_perf_top_symbol_pct() {
  local text="$1" symbol="$2" line pct
  line="$(awk -F'|' -v s="$symbol" '/^#   SYMBOL\|/ { if ($4 == s) { print $0; exit } }' <<< "$text")"
  if [ -z "$line" ]; then
    setup_error "INJECT-EVIDENCE: malformed perf profile: top bucket row missing for symbol [$symbol]"
  fi
  pct="$(printf '%s\n' "$line" | awk -F'|' '{ print $3 }')"
  if [ -z "$pct" ]; then
    setup_error "INJECT-EVIDENCE: malformed perf profile: top bucket percentage missing for symbol [$symbol]" "line=[$line]"
  fi
  INJECT_TOP_PCT="$pct"
}

inject_p280_between_e276_a255() {
  local text="$1" e276="${2-}" a255="${3-}"
  local n276 nP nA
  if [ -n "$e276" ] && [ -n "$a255" ]; then
    n276="$(grep -n -Fx -- "$e276" <<< "$text" | head -n1 | cut -d: -f1)"
    nA="$(grep -n -Fx -- "$a255" <<< "$text" | head -n1 | cut -d: -f1)"
  else
    n276="$(grep -n '^## E276:' <<< "$text" | head -n1 | cut -d: -f1)"
    nA="$(grep -n '^## A255:' <<< "$text" | head -n1 | cut -d: -f1)"
  fi
  nP="$(grep -n '^## P280:' <<< "$text" | head -n1 | cut -d: -f1)"
  if [ -z "$n276" ] || [ -z "$nP" ] || [ -z "$nA" ]; then return 1; fi
  [ "$n276" -lt "$nP" ] && [ "$nP" -lt "$nA" ]
}

inject_s22_follows_sec21_and_is_last() {
  local text="$1" a255="$2" sec21="$3" sec22="$4"
  local nA n21 n22 a_count s21_count s22_count last_h2 prev_h2 prev21_h2
  [ -n "$a255" ] && [ -n "$sec21" ] && [ -n "$sec22" ] || return 1
  a_count="$(grep -Fxc -- "$a255" <<< "$text" || true)"
  s21_count="$(grep -Fxc -- "$sec21" <<< "$text" || true)"
  s22_count="$(grep -Fxc -- "$sec22" <<< "$text" || true)"
  [ "$a_count" -eq 1 ] && [ "$s21_count" -eq 1 ] && [ "$s22_count" -eq 1 ] || return 1
  nA="$(grep -n -Fx -- "$a255" <<< "$text" | head -n1 | cut -d: -f1)"
  n21="$(grep -n -Fx -- "$sec21" <<< "$text" | head -n1 | cut -d: -f1)"
  n22="$(grep -n -Fx -- "$sec22" <<< "$text" | head -n1 | cut -d: -f1)"
  [ -n "$nA" ] && [ -n "$n21" ] && [ -n "$n22" ] && [ "$nA" -lt "$n21" ] && [ "$n21" -lt "$n22" ] || return 1
  last_h2="$(grep -n '^## ' <<< "$text" | tail -n1)"
  [ -n "$last_h2" ] || return 1
  [ "${last_h2%%:*}" = "$n22" ] && [ "${last_h2#*:}" = "$sec22" ] || return 1
  prev_h2="$(grep -n '^## ' <<< "$text" | awk -F: -v n="$n22" '$1 < n { prev=$0 } END { print prev }')"
  [ -n "$prev_h2" ] || return 1
  [ "${prev_h2%%:*}" = "$n21" ] && [ "${prev_h2#*:}" = "$sec21" ] || return 1
  prev21_h2="$(grep -n '^## ' <<< "$text" | awk -F: -v n="$n21" '$1 < n { prev=$0 } END { print prev }')"
  [ -n "$prev21_h2" ] || return 1
  [ "${prev21_h2%%:*}" = "$nA" ] && [ "${prev21_h2#*:}" = "$a255" ]
}

inject_forbidden_claim_pattern='(throughput|rps)[[:space:]]+(speedup|gain|improvement)[[:space:]]+of[[:space:]]+[0-9]|[0-9.]+%[[:space:]]+(faster|higher[[:space:]]+throughput)|(wall-clock)[[:space:]]+(speedup|improvement)[[:space:]]+of[[:space:]]+[0-9]|timing[[:space:]]+threshold[[:space:]]+(of|at)[[:space:]]+[0-9]'

inject_has_forbidden_claim() {
  grep -Eiq -- "$inject_forbidden_claim_pattern" <<< "$1"
}

inject_self_test() {
  if ! inject_contains "record ## P280: f6d09da" "## P280:"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: literal detector missed present text"
  fi
  if inject_contains "record ## P28O: f6d09da" "## P280:"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: literal detector accepted a near-miss heading"
  fi
  if inject_p280_between_e276_a255 $'## E276: x\n## A255: y\n## P280: z'; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: heading-order check accepted P280 after A255"
  fi
  if ! inject_p280_between_e276_a255 $'## E276: x\n## P280: z\n## A255: y'; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: heading-order check rejected canonical order"
  fi
  if ! inject_s22_follows_sec21_and_is_last $'## E276: x\n## P280: z\n## A255: y\n## 21. z\n## 22. w' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check rejected canonical order"
  fi
  if inject_s22_follows_sec21_and_is_last $'## 21. z\n## A255: y\n## 22. w' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check accepted section 21 before A255"
  fi
  if inject_s22_follows_sec21_and_is_last $'## A255: y\n## other\n## 21. z\n## 22. w' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check accepted a heading between A255 and section 21"
  fi
  if inject_s22_follows_sec21_and_is_last $'## A255: y\n## 22. w\n## 21. z' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check accepted section 22 before section 21"
  fi
  if inject_s22_follows_sec21_and_is_last $'## A255: y\n## 21. z\n## other\n## 22. w' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check accepted a heading between section 21 and section 22"
  fi
  if inject_s22_follows_sec21_and_is_last $'## A255: y\n## 21. z\n## 22. w\n## Later: x' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check accepted a later top-level heading"
  fi
  if inject_s22_follows_sec21_and_is_last $'## A255: y\n## 21. z\n## 22. w\n## 22. w' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check accepted a duplicate section 22 heading"
  fi
  if inject_s22_follows_sec21_and_is_last $'## A255: y\n## 21. z\n## 22. w\n## 21. z' "## A255: y" "## 21. z" "## 22. w"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: section-21/section-22 placement check accepted a duplicate section 21 heading"
  fi
  if ! inject_contains "| 21,916,799 | 10,701.6 |" "| 21,916,799 | 10,701.6 |"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: cell-literal control missed present text"
  fi
  if inject_contains "| 21,916,798 | 10,701.6 |" "| 21,916,799 | 10,701.6 |"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: cell-literal control accepted a near-miss value"
  fi
  if ! inject_has_forbidden_claim "measured throughput speedup of 2x"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: forbidden-claim detector missed an affirmative claim"
  fi
  if inject_has_forbidden_claim "no throughput speedup is claimed"; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: forbidden-claim detector flagged negated wording"
  fi
  if [ "$(inject_lane_helper_phrase 481422 122467 194258 118244)" != \
    "its lambda/boxed/mutex helper symbols total 798,147 self Ir, 916,391 including the entry symbol" ]; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: lane helper-sum relation rejected canonical inputs"
  fi
  if [ "$(inject_lane_helper_phrase 481422 122467 194259 118244)" = \
    "its lambda/boxed/mutex helper symbols total 798,147 self Ir, 916,391 including the entry symbol" ]; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: lane helper-sum relation accepted a near-miss mutex value"
  fi
  if [ "$(inject_lane_helper_phrase 481422 122467 194258 118243)" = \
    "its lambda/boxed/mutex helper symbols total 798,147 self Ir, 916,391 including the entry symbol" ]; then
    setup_error "INJECT-EVIDENCE: detector self-test failed: lane helper-sum relation accepted a near-miss entry value"
  fi
}

run_inject_evidence_pin() {
  local docs_text callgrind_text cpu_text echo_text campaign_text campaign_flat formal_text
  local section_p280 section_p280_1 section_p280_2 section_p280_3 section_p280_4 section_p280_5 section_p280_6
  local flat_p280 flat_p280_1 flat_p280_2 flat_p280_3 flat_p280_4 flat_p280_5 flat_p280_6
  local n276 nA nP s21_count n21 s22_count n22 e276_count a255_count p_count last_h2 last_line_no last_line_text
  local cg_base_full cg_head_full
  local profile_path ptext first_line label c_full c_short cap_lines samples report_print samples_cell
  local bucket bline bcount pct perf_symbol
  local cpu_lines line count label workers_v mode_v conns_v payload_v rounds_all rounds_param rounds_total
  local wall_v server_v client_v rps_v wall_fmt server_fmt client_fmt us_fmt rps_fmt rawin expected_raw_derived want_us
  local w side run total label fmt total_fmt irreq_fmt irreq main_pct rep_pct
  local bm br hm hr bm_total br_total hm_total hr_total bm_fmt br_fmt hm_fmt hr_fmt bm_irreq br_irreq hm_irreq hr_irreq
  local heap_share locks_share sched_share loop_share other_share
  local block cycle_lines pair_lines cline bline_pair b_rps h_rps hob ratio bp_rps hp_rps
  local bmed_raw bmin_raw bmax_raw hmed_raw hmin_raw hmax_raw bmed bmin bmax hmed hmin hmax
  local cycles_list med min max range raw_range base_cell head_cell expected_raw_cycles expected_raw_rps
  local base_w8_total head_w8_total b_lane_incl h_lane_incl b_lane_pct h_lane_pct
  local b_dec_self h_dec_self b_mark_self h_mark_self b_mi_self h_mi_self b_alloc_self h_alloc_self
  local b_pthread_attr_self b_pthread_self b_pthread_share b_pop_lam_self b_pop_lam_top b_pop_lam_share
  local b_try_lam_self h_try_lam_self b_try_lam_top b_try_lam_share b_pop_redarg_incl h_pop_redarg_incl
  local b_try_redarg_incl h_try_redarg_incl b_refswap_incl h_refswap_incl b_refget_self h_refget_self
  local b_push_self h_push_self b_pop_self h_pop_self b_steal_self h_steal_self
  local h_lock_self h_lock_incl h_lock_calls h_once_self h_once_calls h_both_self h_both_calls
  local b_pushitems_self b_ownertoken_self h_alloc_obj_self b_ctx_acq_self h_ctx_acq_self h_ctx_acq_incl h_ctx_acq_calls
  local b_ctx_owner_self h_ctx_owner_self h_ctx_owner_incl b_ctx_rel_self h_ctx_rel_self h_ctx_rel_incl
  local b_wheel_self h_wheel_self h_wheel_incl h_drive_self h_drive_incl h_carrier_self
  local b_dec_bucket_self b_dec_diff b_mark_top b_mi_top b_alloc_top
  local b_heap_self h_heap_self b_locks_self h_locks_self b_sched_self h_sched_self b_loop_self h_loop_self b_other_self h_other_self
  local h_mark_pct h_dec_pct h_mi_pct h_alloc_pct
  local h_lane_self h_lane_incl h_lane_calls h_lane_lam_self b_lane_self b_lane_calls
  local h_lane_lam_helper_self h_lane_boxed_helper_self h_lane_mutex_helper_self h_lane_entry_self h_lane_helpers_phrase
  local seg surface want_prefix
  local -a vals=() base_rps_vals=() head_rps_vals=()
  local -A perf_pct=()
  local -A cpu_us_base=() cpu_us_head=()
  local -A echo_med_expected=([1]="0.8355" [2]="1.1947" [4]="1.0620" [8]="1.0271")

  inject_self_test

  inject_require_file "$inject_docs"
  inject_require_file "$inject_callgrind"
  inject_require_file "$inject_cpu"
  inject_require_file "$inject_echo"
  inject_require_file "$inject_campaign"
  inject_require_file "$inject_formal"

  docs_text="$(<"$inject_docs")"
  callgrind_text="$(<"$inject_callgrind")"
  cpu_text="$(<"$inject_cpu")"
  echo_text="$(<"$inject_echo")"
  campaign_text="$(<"$inject_campaign")"
  campaign_flat="$(inject_flat "$campaign_text")"
  formal_text="$(<"$inject_formal")"

  # Heading placement and numbered sections.
  e276_count="$(grep -Fxc -- "$inject_e276_heading" "$inject_docs" || true)"
  if [ "$e276_count" -ne 1 ]; then
    setup_error "INJECT-EVIDENCE: malformed docs/PERFORMANCE.md: expected exactly one unchanged E276 heading, saw $e276_count"
  fi
  a255_count="$(grep -Fxc -- "$inject_a255_heading" "$inject_docs" || true)"
  if [ "$a255_count" -ne 1 ]; then
    setup_error "INJECT-EVIDENCE: malformed docs/PERFORMANCE.md: expected exactly one unchanged A255 heading, saw $a255_count"
  fi
  a294_count="$(grep -Fxc -- "$inject_a294_heading" "$inject_docs" || true)"
  if [ "$a294_count" -ne 1 ]; then
    setup_error "INJECT-EVIDENCE: malformed docs/PERFORMANCE.md: expected exactly one unchanged §21 A294 heading, saw $a294_count"
  fi
  p_count="$(grep -c '^## P280:' "$inject_docs" || true)"
  if [ "$p_count" -eq 0 ]; then
    setup_error "INJECT-EVIDENCE: malformed docs/PERFORMANCE.md: no ## P280: heading"
  fi
  if [ "$p_count" -ne 1 ]; then
    assertion_failed "docs/PERFORMANCE.md has $p_count ## P280: headings, expected exactly 1"
  fi
  n276="$(grep -n -Fx -- "$inject_e276_heading" "$inject_docs" | head -n1 | cut -d: -f1)"
  nA="$(grep -n -Fx -- "$inject_a255_heading" "$inject_docs" | head -n1 | cut -d: -f1)"
  nP="$(grep -n '^## P280:' "$inject_docs" | head -n1 | cut -d: -f1)"
  n21="$(grep -n -Fx -- "$inject_a294_heading" "$inject_docs" | head -n1 | cut -d: -f1)"
  if [ "$n276" -ge "$nP" ] || [ "$nP" -ge "$nA" ]; then
    assertion_failed "docs P280 heading is not placed after E276 and before A255" "e276=$n276 p280=$nP a255=$nA"
  fi
  if [ "$n21" -le "$nA" ]; then
    assertion_failed "docs §21 A294 heading is not placed after A255" "a255=$nA sec21=$n21"
  fi
  s22_count="$(grep -Fxc -- "$inject_s22_heading" "$inject_docs" || true)"
  n22="$(grep -n -Fx -- "$inject_s22_heading" "$inject_docs" | head -n1 | cut -d: -f1)"
  last_h2="$(grep -n '^## ' "$inject_docs" | tail -n1)"
  last_line_no="${last_h2%%:*}"
  last_line_text="${last_h2#*:}"
  if [ "$s22_count" -ne 1 ]; then
    assertion_failed "docs/PERFORMANCE.md has $s22_count exact section 22 heading, expected exactly 1" "expected=[$inject_s22_heading]"
  fi
  if [ "$n21" -ge "$n22" ]; then
    assertion_failed "docs §21 A294 heading is not placed before section 22" "sec21=$n21 sec22=$n22"
  fi
  if [ "$last_line_no" != "$n22" ] || [ "$last_line_text" != "$inject_s22_heading" ]; then
    assertion_failed "docs section 22 heading is not the last top-level ## heading" "last=[$last_h2] sec22=$n22"
  fi
  if ! inject_s22_follows_sec21_and_is_last "$docs_text" "$inject_a255_heading" "$inject_a294_heading" "$inject_s22_heading"; then
    assertion_failed "docs section 22 heading is not exactly once immediately after §21 A294 and the last top-level ## heading" \
      "a255=$nA sec21=$n21 sec22=$n22 last=[$last_h2]"
  fi
  mapfile -t num_heads < <(grep -E '^## [0-9]+\. ' "$inject_docs" | sed -E 's/^## ([0-9]+)\..*/\1/')
  if [ "${#num_heads[@]}" -ne 22 ]; then
    assertion_failed "docs numbered section count is ${#num_heads[@]}, expected 22"
  fi
  for i in {1..22}; do
    if [ "${num_heads[$((i - 1))]}" != "$i" ]; then
      assertion_failed "docs numbered sections are not 1..22 in order at position $i" "got=${num_heads[$((i - 1))]}"
    fi
  done

  section_p280="$(awk '/^## P280:/{p=1; print; next} p && /^## /{exit} p{print}' "$inject_docs")"
  if [ -z "$section_p280" ]; then
    setup_error "INJECT-EVIDENCE: malformed docs/PERFORMANCE.md: P280 section region is empty"
  fi
  for num in 1 2 3 4 5 6; do
    sub="$(awk -v p="### P280.${num} " 'index($0,p)==1{found=1; print; next} found && /^###? /{exit} found{print}' "$inject_docs")"
    if [ -z "$sub" ]; then
      setup_error "INJECT-EVIDENCE: malformed docs/PERFORMANCE.md: P280.${num} subsection is absent"
    fi
    printf -v "section_p280_${num}" '%s' "$sub"
  done
  flat_p280="$(inject_flat "$section_p280")"
  flat_p280_1="$(inject_flat "$section_p280_1")"
  flat_p280_2="$(inject_flat "$section_p280_2")"
  flat_p280_3="$(inject_flat "$section_p280_3")"
  flat_p280_4="$(inject_flat "$section_p280_4")"
  flat_p280_5="$(inject_flat "$section_p280_5")"
  flat_p280_6="$(inject_flat "$section_p280_6")"

  # Base/head commits from raw headers and docs provenance.
  cg_base_full="$(sed -n 's/^# base_commit=//p' "$inject_callgrind" | head -n1)"
  cg_head_full="$(sed -n 's/^# head_commit=//p' "$inject_callgrind" | head -n1)"
  if [ "$cg_base_full" != "$inject_base_full" ]; then
    assertion_failed "raw callgrind base_commit header mismatch" "got=[$cg_base_full]"
  fi
  if [ "$cg_head_full" != "$inject_head_full" ]; then
    assertion_failed "raw callgrind head_commit header mismatch" "got=[$cg_head_full]"
  fi
  inject_expect_literal "raw callgrind" "$callgrind_text" "# measured base: $inject_base_full"
  inject_expect_literal "raw callgrind" "$callgrind_text" "# measured head: $inject_head_full"
  inject_expect_literal "raw cpu" "$cpu_text" "# measured base: $inject_base_full ($inject_base_short)"
  inject_expect_literal "raw cpu" "$cpu_text" "# measured head: $inject_head_full ($inject_head_short)"
  inject_expect_literal "raw echo" "$echo_text" "# measured base: $inject_base_full ($inject_base_short)"
  inject_expect_literal "raw echo" "$echo_text" "# measured head: $inject_head_full ($inject_head_short)"
  seg="The measured base is commit $(inject_bt "$inject_base_full") ($(inject_bt "$inject_base_short")); the measured head is commit $(inject_bt "$inject_head_full") ($(inject_bt "$inject_head_short")"
  inject_expect_literal "docs P280.1 provenance commits" "$flat_p280_1" "$seg"
  inject_expect_literal "docs P280.1 date" "$flat_p280_1" "2026-12-20 UTC"
  inject_expect_literal "docs P280.1 shared host" "$flat_p280_1" "shared host $(inject_bt guanyin)"
  inject_expect_literal "docs P280.1 kernel" "$flat_p280_1" "kernel $(inject_bt 6.18.68)"
  inject_expect_literal "docs P280.1 CPU" "$flat_p280_1" "AMD Ryzen 9 7950X3D 16-Core Processor"
  inject_expect_literal "docs P280.1 CPU count" "$flat_p280_1" "32 online logical CPUs"
  inject_expect_literal "docs P280.1 RAM" "$flat_p280_1" "124.9 GiB RAM"
  inject_expect_literal "docs P280.1 loopback" "$flat_p280_1" "loopback $(inject_bt 127.0.0.1)"
  inject_expect_literal "docs P280.1 pinning" "$flat_p280_1" "no CPU pinning"
  inject_expect_literal "docs P280.1 clean archive" "$flat_p280_1" \
    "Both sides are clean archives with no $(inject_bt .git) and no $(inject_bt .lake) before build"
  inject_expect_literal "docs P280.1 callgrind count" "$flat_p280_1" "2,048 requests per label"
  inject_expect_literal "docs P280.1 perf count" "$flat_p280_1" "512,000 requests per label"
  inject_expect_literal "docs P280.1 cpu count" "$flat_p280_1" "128,000 requests per row"
  inject_expect_literal "docs P280.1 paired count" "$flat_p280_1" "128,000 requests per arm"
  for harness in \
    "bench/results/c275-profile-harness-3bd6967.sh cg" \
    "bench/results/c275-profile-harness-3bd6967.sh perf" \
    "bench/results/c275-buckets.py cg" \
    "bench/results/c275-cpu-probe.py" \
    "bench/results/lock-hotpath-harness-14a0ea4.sh paired"; do
    inject_expect_literal "docs P280.1 harness [$harness]" "$flat_p280_1" "$harness"
  done

  # Callgrind 16-label totals, Ir/request, deltas and base bucket-share table.
  for w in 1 2 4 8; do
    bm="base-cg-async-w${w}"
    br="base-rep-cg-async-w${w}"
    hm="head-cg-async-w${w}"
    hr="head-rep-cg-async-w${w}"
    inject_callgrind_label_total "$bm"; bm_total="$INJECT_TOTAL"
    inject_callgrind_label_total "$br"; br_total="$INJECT_TOTAL"
    inject_callgrind_label_total "$hm"; hm_total="$INJECT_TOTAL"
    inject_callgrind_label_total "$hr"; hr_total="$INJECT_TOTAL"
    bm_fmt="$(inject_commas "$bm_total")"
    br_fmt="$(inject_commas "$br_total")"
    hm_fmt="$(inject_commas "$hm_total")"
    hr_fmt="$(inject_commas "$hr_total")"
    bm_irreq="$(inject_commas_decimal "$(inject_ir_per_req "$bm_total")")"
    br_irreq="$(inject_commas_decimal "$(inject_ir_per_req "$br_total")")"
    hm_irreq="$(inject_commas_decimal "$(inject_ir_per_req "$hm_total")")"
    hr_irreq="$(inject_commas_decimal "$(inject_ir_per_req "$hr_total")")"
    main_pct="$(inject_pct_change "$bm_total" "$hm_total")%"
    rep_pct="$(inject_pct_change "$br_total" "$hr_total")%"
    case "$w" in
      1) if [ "$main_pct" != "-0.07%" ] || [ "$rep_pct" != "-0.02%" ]; then assertion_failed "raw callgrind w1 delta mismatch" "main=$main_pct repeat=$rep_pct"; fi ;;
      2) if [ "$main_pct" != "-1.57%" ] || [ "$rep_pct" != "-1.26%" ]; then assertion_failed "raw callgrind w2 delta mismatch" "main=$main_pct repeat=$rep_pct"; fi ;;
      4) if [ "$main_pct" != "-1.44%" ] || [ "$rep_pct" != "-4.55%" ]; then assertion_failed "raw callgrind w4 delta mismatch" "main=$main_pct repeat=$rep_pct"; fi ;;
      8) if [ "$main_pct" != "-1.71%" ] || [ "$rep_pct" != "-0.97%" ]; then assertion_failed "raw callgrind w8 delta mismatch" "main=$main_pct repeat=$rep_pct"; fi ;;
    esac
    inject_find_row "docs P280.2 before/after" "$section_p280_2" 2 "w${w}" 3 "$bm_fmt"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 4 "$bm_irreq"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 5 "$br_fmt"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 6 "$br_irreq"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 7 "$hm_fmt"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 8 "$hm_irreq"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 9 "$hr_fmt"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 10 "$hr_irreq"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 11 "$main_pct"
    inject_expect_cell "docs P280.2 before/after w${w}" "$INJECT_ROW" 12 "$rep_pct"
    for run in main repeat; do
      if [ "$run" = main ]; then label="$bm"; else label="$br"; fi
      inject_callgrind_label_total "$label"; total="$INJECT_TOTAL"
      total_fmt="$(inject_commas "$total")"
      irreq_fmt="$(inject_commas_decimal "$(inject_ir_per_req "$total")")"
      inject_callgrind_bucket "$label" "heap/refcount/GC"; heap_share="$INJECT_BUCKET_SHARE"
      inject_callgrind_bucket "$label" "locks/syscalls"; locks_share="$INJECT_BUCKET_SHARE"
      inject_callgrind_bucket "$label" "scheduler/executor"; sched_share="$INJECT_BUCKET_SHARE"
      inject_callgrind_bucket "$label" "loop/libuv/FFI"; loop_share="$INJECT_BUCKET_SHARE"
      inject_callgrind_bucket "$label" "other"; other_share="$INJECT_BUCKET_SHARE"
      inject_find_row "docs P280.2 base profile" "$section_p280_2" 2 "w${w}" 3 "$run"
      inject_expect_cell "docs P280.2 base profile w${w} $run" "$INJECT_ROW" 4 "$total_fmt"
      inject_expect_cell "docs P280.2 base profile w${w} $run" "$INJECT_ROW" 5 "$irreq_fmt"
      inject_expect_cell "docs P280.2 base profile w${w} $run" "$INJECT_ROW" 6 "$heap_share"
      inject_expect_cell "docs P280.2 base profile w${w} $run" "$INJECT_ROW" 7 "$locks_share"
      inject_expect_cell "docs P280.2 base profile w${w} $run" "$INJECT_ROW" 8 "$sched_share"
      inject_expect_cell "docs P280.2 base profile w${w} $run" "$INJECT_ROW" 9 "$loop_share"
      inject_expect_cell "docs P280.2 base profile w${w} $run" "$INJECT_ROW" 10 "$other_share"
    done
  done
  inject_callgrind_label_total "base-cg-async-w8"; base_w8_total="$INJECT_TOTAL"
  inject_callgrind_label_total "head-cg-async-w8"; head_w8_total="$INJECT_TOTAL"

  # Key w8 main attribution values bound to raw attribution and TOP_SELF lines.
  inject_attr_load base-cg-async-w8 \
    sharedPush.redArg sharedPush.boxed tryPushInjectRaw.redArg tryPushInjectRaw.lam tryPushInjectRaw.lam.boxed \
    popInject.redArg popInject.lam popInject.lam.boxed InjectCell.withLock InjectCell.atomicallyOnceHot \
    InjectCell.atomicallyBoth Deque.push Deque.pop stealInto lean_st_ref_get lean_st_ref_swap lean_mark_mt \
    lean_dec_ref_cold lean_alloc_small_object_core lean_alloc_object mi_free lean_free_object \
    'LaneProvenance.currentLane?' 'LaneProvenance.currentLane?.lam' ctx_acquire ctx_owner_check ctx_release \
    np_uv_ctx_wheel_wake CarrierLoop.driveOnce CarrierLoop.drainAcceptRegs carrierShift Item.fireWith \
    attemptPinned takeOrdinary loadPoolBits park.lam2 pthread_mutex_lock
  inject_attr_load head-cg-async-w8 \
    sharedPush.redArg sharedPush.boxed tryPushInjectRaw.redArg tryPushInjectRaw.lam tryPushInjectRaw.lam.boxed \
    popInject.redArg popInject.lam popInject.lam.boxed InjectCell.withLock InjectCell.atomicallyOnceHot \
    InjectCell.atomicallyBoth Deque.push Deque.pop stealInto lean_st_ref_get lean_st_ref_swap lean_mark_mt \
    lean_dec_ref_cold lean_alloc_small_object_core lean_alloc_object mi_free lean_free_object \
    'LaneProvenance.currentLane?' 'LaneProvenance.currentLane?.lam' ctx_acquire ctx_owner_check ctx_release \
    np_uv_ctx_wheel_wake CarrierLoop.driveOnce CarrierLoop.drainAcceptRegs carrierShift Item.fireWith \
    attemptPinned takeOrdinary loadPoolBits park.lam2 pthread_mutex_lock

  inject_attr_get base-cg-async-w8 lean_dec_ref_cold; b_dec_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 lean_mark_mt; b_mark_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 mi_free; b_mi_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 lean_alloc_small_object_core; b_alloc_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 pthread_mutex_lock; b_pthread_attr_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 popInject.lam; b_pop_lam_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 tryPushInjectRaw.lam; b_try_lam_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 tryPushInjectRaw.redArg; b_try_redarg_incl="$INJECT_ATTR_INCL"
  inject_attr_get base-cg-async-w8 popInject.redArg; b_pop_redarg_incl="$INJECT_ATTR_INCL"
  inject_attr_get base-cg-async-w8 lean_st_ref_swap; b_refswap_incl="$INJECT_ATTR_INCL"
  inject_attr_get base-cg-async-w8 'LaneProvenance.currentLane?'; b_lane_incl="$INJECT_ATTR_INCL"
  b_lane_self="$INJECT_ATTR_SELF"; b_lane_calls="$INJECT_ATTR_CALLS"
  inject_attr_get base-cg-async-w8 ctx_acquire; b_ctx_acq_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 ctx_owner_check; b_ctx_owner_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 ctx_release; b_ctx_rel_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 np_uv_ctx_wheel_wake; b_wheel_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 lean_st_ref_get; b_refget_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 Deque.push; b_push_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 Deque.pop; b_pop_self="$INJECT_ATTR_SELF"
  inject_attr_get base-cg-async-w8 stealInto; b_steal_self="$INJECT_ATTR_SELF"

  inject_callgrind_top_self_exact base-cg-async-w8 lean_dec_ref_cold
  b_dec_bucket_self="$INJECT_TOP_SELF"
  b_dec_share="$INJECT_TOP_SHARE"
  b_dec_diff=$((b_dec_bucket_self - b_dec_self))
  inject_callgrind_top_self_exact base-cg-async-w8 lean_mark_mt
  b_mark_top="$INJECT_TOP_SELF"; b_mark_share="$INJECT_TOP_SHARE"
  if [ "$b_mark_top" != "$b_mark_self" ]; then assertion_failed "raw base w8 lean_mark_mt attribution and TOP_SELF self differ" "attr=$b_mark_self top=$b_mark_top"; fi
  inject_callgrind_top_self_exact base-cg-async-w8 mi_free
  b_mi_top="$INJECT_TOP_SELF"; b_mi_share="$INJECT_TOP_SHARE"
  if [ "$b_mi_top" != "$b_mi_self" ]; then assertion_failed "raw base w8 mi_free attribution and TOP_SELF self differ" "attr=$b_mi_self top=$b_mi_top"; fi
  inject_callgrind_top_self_exact base-cg-async-w8 lean_alloc_small_object_core
  b_alloc_top="$INJECT_TOP_SELF"; b_alloc_share="$INJECT_TOP_SHARE"
  if [ "$b_alloc_top" != "$b_alloc_self" ]; then assertion_failed "raw base w8 lean_alloc_small_object_core attribution and TOP_SELF self differ" "attr=$b_alloc_self top=$b_alloc_top"; fi
  inject_callgrind_top_self_exact base-cg-async-w8 'pthread_mutex_lock@@GLIBC_2.2.5'
  b_pthread_self="$INJECT_TOP_SELF"; b_pthread_share="$INJECT_TOP_SHARE"
  if [ "$b_pthread_self" != "$b_pthread_attr_self" ]; then assertion_failed "raw base w8 pthread_mutex_lock attribution and TOP_SELF self differ" "attr=$b_pthread_attr_self top=$b_pthread_self"; fi
  inject_callgrind_top_self_exact base-cg-async-w8 'lp_leanin_LeanIn_Sched_Executor_popInject___redArg___lam__0'
  b_pop_lam_top="$INJECT_TOP_SELF"; b_pop_lam_share="$INJECT_TOP_SHARE"
  if [ "$b_pop_lam_top" != "$b_pop_lam_self" ]; then assertion_failed "raw base w8 popInject lambda attribution and TOP_SELF self differ" "attr=$b_pop_lam_self top=$b_pop_lam_top"; fi
  inject_callgrind_top_self_exact base-cg-async-w8 'lp_leanin_LeanIn_Sched_Executor_tryPushInjectRaw___redArg___lam__0'
  b_try_lam_top="$INJECT_TOP_SELF"; b_try_lam_share="$INJECT_TOP_SHARE"
  if [ "$b_try_lam_top" != "$b_try_lam_self" ]; then assertion_failed "raw base w8 tryPushInjectRaw lambda attribution and TOP_SELF self differ" "attr=$b_try_lam_self top=$b_try_lam_top"; fi
  inject_callgrind_top_self_substring base-cg-async-w8 'pushItems_spec__1___redArg'
  b_pushitems_self="$INJECT_TOP_SELF"
  inject_callgrind_top_self_substring base-cg-async-w8 'OwnerToken_mint_spec__0___redArg'
  b_ownertoken_self="$INJECT_TOP_SELF"

  inject_attr_get head-cg-async-w8 lean_dec_ref_cold; h_dec_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 lean_mark_mt; h_mark_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 mi_free; h_mi_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 lean_alloc_small_object_core; h_alloc_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 tryPushInjectRaw.lam; h_try_lam_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 popInject.lam; h_pop_lam_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 tryPushInjectRaw.redArg; h_try_redarg_incl="$INJECT_ATTR_INCL"
  inject_attr_get head-cg-async-w8 popInject.redArg; h_pop_redarg_incl="$INJECT_ATTR_INCL"
  inject_attr_get head-cg-async-w8 lean_st_ref_swap; h_refswap_incl="$INJECT_ATTR_INCL"
  inject_attr_get head-cg-async-w8 lean_st_ref_get; h_refget_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 Deque.push; h_push_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 Deque.pop; h_pop_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 stealInto; h_steal_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 InjectCell.withLock
  h_lock_self="$INJECT_ATTR_SELF"; h_lock_incl="$INJECT_ATTR_INCL"; h_lock_calls="$INJECT_ATTR_CALLS"
  inject_attr_get head-cg-async-w8 InjectCell.atomicallyOnceHot
  h_once_self="$INJECT_ATTR_SELF"; h_once_calls="$INJECT_ATTR_CALLS"
  inject_attr_get head-cg-async-w8 InjectCell.atomicallyBoth
  h_both_self="$INJECT_ATTR_SELF"; h_both_calls="$INJECT_ATTR_CALLS"
  inject_attr_get head-cg-async-w8 'LaneProvenance.currentLane?'
  h_lane_self="$INJECT_ATTR_SELF"; h_lane_incl="$INJECT_ATTR_INCL"; h_lane_calls="$INJECT_ATTR_CALLS"
  inject_attr_get head-cg-async-w8 'LaneProvenance.currentLane?.lam'
  h_lane_lam_self="$INJECT_ATTR_SELF"
  inject_callgrind_top_self_exact head-cg-async-w8 'lp_leanin_LeanIn_Sched_LaneProvenance_currentLane_x3f___lam__0'
  h_lane_lam_helper_self="$INJECT_TOP_SELF"
  inject_callgrind_bucket_symbol_exact head-cg-async-w8 scheduler/executor 'lp_leanin_LeanIn_Sched_LaneProvenance_currentLane_x3f___lam__0___boxed'
  h_lane_boxed_helper_self="$INJECT_BUCKET_SYMBOL_SELF"
  inject_callgrind_top_self_exact head-cg-async-w8 'lp_leanin_Std_Mutex_atomically___at___00LeanIn_Sched_LaneProvenance_currentLane_x3f_spec__1___redArg'
  h_lane_mutex_helper_self="$INJECT_TOP_SELF"
  inject_callgrind_bucket_symbol_exact head-cg-async-w8 scheduler/executor 'lp_leanin_LeanIn_Sched_LaneProvenance_currentLane_x3f'
  h_lane_entry_self="$INJECT_BUCKET_SYMBOL_SELF"
  if [ "$h_lane_lam_helper_self" != "$h_lane_lam_self" ]; then
    assertion_failed "raw head w8 LaneProvenance lambda TOP_SELF self differs from attribution" "top=$h_lane_lam_helper_self attr=$h_lane_lam_self"
  fi
  if [ "$h_lane_entry_self" != "$h_lane_self" ]; then
    assertion_failed "raw head w8 LaneProvenance entry TOP_BY_BUCKET self differs from attribution" "bucket=$h_lane_entry_self attr=$h_lane_self"
  fi
  h_lane_helpers_phrase="$(inject_lane_helper_phrase "$h_lane_lam_helper_self" "$h_lane_boxed_helper_self" "$h_lane_mutex_helper_self" "$h_lane_entry_self")"
  inject_attr_get head-cg-async-w8 lean_alloc_object; h_alloc_obj_self="$INJECT_ATTR_SELF"
  inject_attr_get head-cg-async-w8 ctx_acquire
  h_ctx_acq_self="$INJECT_ATTR_SELF"; h_ctx_acq_incl="$INJECT_ATTR_INCL"; h_ctx_acq_calls="$INJECT_ATTR_CALLS"
  inject_attr_get head-cg-async-w8 ctx_owner_check
  h_ctx_owner_self="$INJECT_ATTR_SELF"; h_ctx_owner_incl="$INJECT_ATTR_INCL"
  inject_attr_get head-cg-async-w8 ctx_release
  h_ctx_rel_self="$INJECT_ATTR_SELF"; h_ctx_rel_incl="$INJECT_ATTR_INCL"
  inject_attr_get head-cg-async-w8 np_uv_ctx_wheel_wake
  h_wheel_self="$INJECT_ATTR_SELF"; h_wheel_incl="$INJECT_ATTR_INCL"
  inject_attr_get head-cg-async-w8 CarrierLoop.driveOnce
  h_drive_self="$INJECT_ATTR_SELF"; h_drive_incl="$INJECT_ATTR_INCL"
  inject_attr_get head-cg-async-w8 carrierShift; h_carrier_self="$INJECT_ATTR_SELF"

  inject_callgrind_bucket base-cg-async-w8 "heap/refcount/GC"; b_heap_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket head-cg-async-w8 "heap/refcount/GC"; h_heap_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket base-cg-async-w8 "locks/syscalls"; b_locks_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket head-cg-async-w8 "locks/syscalls"; h_locks_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket base-cg-async-w8 "scheduler/executor"; b_sched_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket head-cg-async-w8 "scheduler/executor"; h_sched_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket base-cg-async-w8 "loop/libuv/FFI"; b_loop_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket head-cg-async-w8 "loop/libuv/FFI"; h_loop_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket base-cg-async-w8 "other"; b_other_self="$INJECT_BUCKET_SELF"
  inject_callgrind_bucket head-cg-async-w8 "other"; h_other_self="$INJECT_BUCKET_SELF"

  b_lane_pct="$(inject_pct_share "$b_lane_incl" "$base_w8_total")"
  h_lane_pct="$(inject_pct_share "$h_lane_incl" "$head_w8_total")"
  h_mark_pct="$(inject_pct_share "$h_mark_self" "$head_w8_total")"
  h_dec_pct="$(inject_pct_share "$h_dec_self" "$head_w8_total")"
  h_mi_pct="$(inject_pct_share "$h_mi_self" "$head_w8_total")"
  h_alloc_pct="$(inject_pct_share "$h_alloc_self" "$head_w8_total")"

  seg="$(inject_bt lean_dec_ref_cold) $(inject_commas "$b_dec_self") raw exact self (bucket row $(inject_commas "$b_dec_bucket_self") = $(inject_commas "$b_dec_self") plus $(inject_commas "$b_dec_diff") $(inject_bt "lean_dec_ref_cold'2"); ${b_dec_share} bucket share)"
  inject_expect_literal "docs P280.2 base w8 lean_dec_ref_cold attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt lean_mark_mt) $(inject_commas "$b_mark_self") ($b_mark_share)"
  inject_expect_literal "docs P280.2 base w8 lean_mark_mt attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt mi_free) $(inject_commas "$b_mi_self") ($b_mi_share)"
  inject_expect_literal "docs P280.2 base w8 mi_free attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt lean_alloc_small_object_core) $(inject_commas "$b_alloc_self") ($b_alloc_share)"
  inject_expect_literal "docs P280.2 base w8 lean_alloc_small_object_core attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt 'pthread_mutex_lock@@GLIBC_2.2.5') $(inject_commas "$b_pthread_self") ($b_pthread_share)"
  inject_expect_literal "docs P280.2 base w8 pthread attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt popInject) lambda $(inject_commas "$b_pop_lam_self") ($b_pop_lam_share)"
  inject_expect_literal "docs P280.2 base w8 popInject lambda attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt tryPushInjectRaw) lambda $(inject_commas "$b_try_lam_self") ($b_try_lam_share)"
  inject_expect_literal "docs P280.2 base w8 tryPushInjectRaw lambda attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt tryPushInjectRaw) redArg inclusive $(inject_commas "$b_try_redarg_incl") and $(inject_bt popInject) redArg inclusive $(inject_commas "$b_pop_redarg_incl")"
  inject_expect_literal "docs P280.2 base w8 redArg inclusive attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt lean_st_ref_swap) inclusive $(inject_commas "$b_refswap_incl")"
  inject_expect_literal "docs P280.2 base w8 lean_st_ref_swap attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt 'LaneProvenance.currentLane?') inclusive $(inject_commas "$b_lane_incl") (${b_lane_pct}% of base total)"
  inject_expect_literal "docs P280.2 base w8 LaneProvenance attribution" "$flat_p280_2" "$seg"
  seg="$(inject_bt ctx_acquire) self $(inject_commas "$b_ctx_acq_self"), $(inject_bt ctx_owner_check) $(inject_commas "$b_ctx_owner_self"), $(inject_bt ctx_release) $(inject_commas "$b_ctx_rel_self") and $(inject_bt np_uv_ctx_wheel_wake) $(inject_commas "$b_wheel_self")"
  inject_expect_literal "docs P280.2 base w8 ctx attribution" "$flat_p280_2" "$seg"
  inject_expect_literal "docs P280.2 unaccounted/completeness wording" "$flat_p280_2" \
    "$(inject_bt 'UNACCOUNTED_IR=0') and $(inject_bt 'COMPLETENESS=ok') hold on every label; bucket shares are instruction shares, not wall timing."

  seg="$(inject_bt lean_mark_mt) self $(inject_commas "$b_mark_self") -> $(inject_commas "$h_mark_self") ($(inject_pct_change "$b_mark_self" "$h_mark_self")%)"
  inject_expect_literal "docs P280.2 le_mark_mt change" "$flat_p280_2" "$seg"
  seg="$(inject_bt lean_dec_ref_cold) self $(inject_commas "$b_dec_self") -> $(inject_commas "$h_dec_self") ($(inject_pct_change "$b_dec_self" "$h_dec_self")%)"
  inject_expect_literal "docs P280.2 lean_dec_ref_cold change" "$flat_p280_2" "$seg"
  seg="$(inject_bt tryPushInjectRaw) lambda self $(inject_commas "$b_try_lam_self") -> $(inject_commas "$h_try_lam_self") ($(inject_pct_change "$b_try_lam_self" "$h_try_lam_self")%)"
  inject_expect_literal "docs P280.2 tryPushInjectRaw lambda change" "$flat_p280_2" "$seg"
  seg="$(inject_bt popInject) lambda self $(inject_commas "$b_pop_lam_self") -> $(inject_commas "$h_pop_lam_self") ($(inject_pct_change "$b_pop_lam_self" "$h_pop_lam_self")%)"
  inject_expect_literal "docs P280.2 popInject lambda change" "$flat_p280_2" "$seg"
  seg="$(inject_bt tryPushInjectRaw) redArg inclusive $(inject_commas "$b_try_redarg_incl") -> $(inject_commas "$h_try_redarg_incl")"
  inject_expect_literal "docs P280.2 tryPushInjectRaw redArg change" "$flat_p280_2" "$seg"
  seg="$(inject_bt popInject) redArg inclusive $(inject_commas "$b_pop_redarg_incl") -> $(inject_commas "$h_pop_redarg_incl")"
  inject_expect_literal "docs P280.2 popInject redArg change" "$flat_p280_2" "$seg"
  seg="$(inject_bt lean_st_ref_swap) inclusive $(inject_commas "$b_refswap_incl") -> $(inject_commas "$h_refswap_incl") ($(inject_pct_change "$b_refswap_incl" "$h_refswap_incl")%)"
  inject_expect_literal "docs P280.2 lean_st_ref_swap change" "$flat_p280_2" "$seg"
  seg="$(inject_bt lean_st_ref_get) self $(inject_commas "$b_refget_self") -> $(inject_commas "$h_refget_self")"
  inject_expect_literal "docs P280.2 lean_st_ref_get change" "$flat_p280_2" "$seg"
  seg="$(inject_bt Deque.push) $(inject_commas "$b_push_self") -> $(inject_commas "$h_push_self"), $(inject_bt Deque.pop) $(inject_commas "$b_pop_self") -> $(inject_commas "$h_pop_self"), $(inject_bt stealInto) $(inject_commas "$b_steal_self") -> $(inject_commas "$h_steal_self")"
  inject_expect_literal "docs P280.2 Deque/stealInto change" "$flat_p280_2" "$seg"
  seg="$(inject_bt InjectCell.withLock) self $(inject_commas "$h_lock_self") (inclusive $(inject_commas "$h_lock_incl"), $(inject_commas "$h_lock_calls") calls), $(inject_bt InjectCell.atomicallyOnceHot) self $(inject_commas "$h_once_self") ($(inject_commas "$h_once_calls") calls) and $(inject_bt InjectCell.atomicallyBoth) self $(inject_commas "$h_both_self") ($(inject_commas "$h_both_calls") calls)"
  inject_expect_literal "docs P280.2 InjectCell helper values" "$flat_p280_2" "$seg"
  seg="$(inject_bt Std_Mutex_atomically) $(inject_bt pushItems) ($(inject_commas "$b_pushitems_self") self) and $(inject_bt OwnerToken_mint) ($(inject_commas "$b_ownertoken_self") self)"
  inject_expect_literal "docs P280.2 base wrapper values" "$flat_p280_2" "$seg"
  seg="Bucket totals at w8 main move from heap/refcount/GC $(inject_commas "$b_heap_self") -> $(inject_commas "$h_heap_self"), locks/syscalls $(inject_commas "$b_locks_self") -> $(inject_commas "$h_locks_self"), scheduler/executor $(inject_commas "$b_sched_self") -> $(inject_commas "$h_sched_self"), loop/libuv/FFI $(inject_commas "$b_loop_self") -> $(inject_commas "$h_loop_self") and other $(inject_commas "$b_other_self") -> $(inject_commas "$h_other_self")"
  inject_expect_literal "docs P280.2 w8 bucket totals" "$flat_p280_2" "$seg"
  seg="$(inject_bt 'LaneProvenance.currentLane?') remains inclusive $(inject_commas "$b_lane_incl") -> $(inject_commas "$h_lane_incl") at w8 main (${h_lane_pct}% of head total; self $(inject_commas "$h_lane_self"), $(inject_commas "$h_lane_calls") calls)"
  inject_expect_literal "docs P280.2 LaneProvenance remaining values" "$flat_p280_2" "$seg"
  seg="$(inject_bt ctx_acquire)/$(inject_bt ctx_owner_check)/$(inject_bt ctx_release) are $(inject_commas "$b_ctx_acq_self") -> $(inject_commas "$h_ctx_acq_self"), $(inject_commas "$b_ctx_owner_self") -> $(inject_commas "$h_ctx_owner_self") and $(inject_commas "$b_ctx_rel_self") -> $(inject_commas "$h_ctx_rel_self") self"
  inject_expect_literal "docs P280.2 ctx remaining values" "$flat_p280_2" "$seg"

  # Perf profile files, labels, bucket lines and docs P280.3 perf table.
  for w in 1 2 4 8; do
    for side in base head; do
      profile_path="bench/results/profile-p280-${side}-async-w${w}.txt"
      inject_require_file "$profile_path"
      ptext="$(<"$profile_path")"
      label="${side}-perf-async-w${w}"
      first_line="$(head -n1 "$profile_path")"
      if [ "$first_line" != "# label: $label" ]; then
        assertion_failed "perf profile $profile_path label line mismatch" "got=[$first_line] expected=[# label: $label]"
      fi
      if [ "$side" = base ]; then c_full="$inject_base_full"; c_short="$inject_base_short"; else c_full="$inject_head_full"; c_short="$inject_head_short"; fi
      inject_expect_literal "perf profile $label commit line" "$ptext" "# measured on: ${side} commit ${c_full} (${c_short})"
      inject_expect_literal "perf profile $label harness command" "$ptext" "bench/results/c275-profile-harness-3bd6967.sh perf ${label}"
      inject_expect_literal "perf profile $label perf record command" "$ptext" "record -e cpu-clock -F 999"
      inject_expect_literal "perf profile $label client record" "$ptext" "client|rounds=512000|"
      cap_lines="$(grep -E '^\[ perf record: Captured and wrote .*\([0-9]+ samples\) \]$' <<< "$ptext" || true)"
      if [ "$(printf '%s\n' "$cap_lines" | grep -c . || true)" -ne 1 ]; then
        setup_error "INJECT-EVIDENCE: malformed perf profile $label: expected one captured samples line"
      fi
      samples="$(sed -n 's/.*(\([0-9][0-9]*\) samples).*/\1/p' <<< "$cap_lines")"
      report_print="$(sed -n 's/^#   SAMPLES=# Samples: \([^ ]*\).*/\1/p' <<< "$ptext" | head -n1)"
      if [ -z "$samples" ] || [ -z "$report_print" ]; then
        setup_error "INJECT-EVIDENCE: malformed perf profile $label: missing sample count"
      fi
      if [ "$samples" = "$report_print" ]; then samples_cell="$samples"; else samples_cell="${samples} (${report_print})"; fi
      for bucket in "heap/refcount/GC" "locks/syscalls" "scheduler/executor" "loop/libuv/FFI" "other"; do
        bline="$(grep -F "#   BUCKET|${bucket}|" <<< "$ptext" | head -n1 || true)"
        if [ -z "$bline" ]; then
          setup_error "INJECT-EVIDENCE: malformed perf profile $label: missing BUCKET row for $bucket"
        fi
        bcount="$(grep -Fc "#   BUCKET|${bucket}|" <<< "$ptext" || true)"
        if [ "$bcount" -ne 1 ]; then
          setup_error "INJECT-EVIDENCE: malformed perf profile $label: repeated BUCKET row for $bucket"
        fi
        pct="$(sed -n 's/.*|pct=\([0-9][0-9.]*%\)|.*/\1/p' <<< "$bline")"
        if [ -z "$pct" ]; then
          setup_error "INJECT-EVIDENCE: malformed perf profile $label: BUCKET row unparsable for $bucket" "line=[$bline]"
        fi
        perf_pct["$bucket"]="$pct"
      done
      inject_find_row "docs P280.3 perf" "$section_p280_3" 2 "w${w}" 3 "$side" 4 "$samples_cell"
      inject_expect_cell "docs P280.3 perf w${w} $side" "$INJECT_ROW" 4 "$samples_cell"
      inject_expect_cell "docs P280.3 perf w${w} $side" "$INJECT_ROW" 5 "${perf_pct[heap/refcount/GC]}"
      inject_expect_cell "docs P280.3 perf w${w} $side" "$INJECT_ROW" 6 "${perf_pct[locks/syscalls]}"
      inject_expect_cell "docs P280.3 perf w${w} $side" "$INJECT_ROW" 7 "${perf_pct[scheduler/executor]}"
      inject_expect_cell "docs P280.3 perf w${w} $side" "$INJECT_ROW" 8 "${perf_pct[loop/libuv/FFI]}"
      inject_expect_cell "docs P280.3 perf w${w} $side" "$INJECT_ROW" 9 "${perf_pct[other]}"
    done
  done

  # Docs P280.3 w8 top self-time rows bound to raw perf top-bucket lines.
  local base_w8_perf head_w8_perf
  base_w8_perf="$(<"bench/results/profile-p280-base-async-w8.txt")"
  head_w8_perf="$(<"bench/results/profile-p280-head-async-w8.txt")"
  inject_perf_top_symbol_pct "$base_w8_perf" lean_dec_ref_cold; local b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" lean_dec_ref_cold; local h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol lean_dec_ref_cold" "$flat_p280_3" "$(inject_bt lean_dec_ref_cold) ${b_p} base -> ${h_p} head"
  inject_perf_top_symbol_pct "$base_w8_perf" '__GI___lll_lock_wake'; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" '__GI___lll_lock_wake'; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol lll_lock_wake" "$flat_p280_3" "$(inject_bt '__GI___lll_lock_wake') ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" syscall; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" syscall; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol syscall" "$flat_p280_3" "$(inject_bt syscall) ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" lean_st_ref_get; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" lean_st_ref_get; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol lean_st_ref_get" "$flat_p280_3" "$(inject_bt lean_st_ref_get) ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" mi_free; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" mi_free; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol mi_free" "$flat_p280_3" "$(inject_bt mi_free) ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" 'pthread_mutex_lock@@GLIBC_2.2.5'; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" 'pthread_mutex_lock@@GLIBC_2.2.5'; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol pthread" "$flat_p280_3" "$(inject_bt 'pthread_mutex_lock@@GLIBC_2.2.5') ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" 'lp_leanin___private_Init_While_0__repeatM_erased___at___00LeanIn_Runtime_Driver_carrierShift_spec__0___redArg'; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" 'lp_leanin___private_Init_While_0__repeatM_erased___at___00LeanIn_Runtime_Driver_carrierShift_spec__0___redArg'; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol carrierShift" "$flat_p280_3" "the $(inject_bt carrierShift) repeat loop ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" 'lp_leanin_LeanIn_Sched_Executor_popInject___redArg'; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" 'lp_leanin_LeanIn_Sched_Executor_popInject___redArg'; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol popInject" "$flat_p280_3" "$(inject_bt popInject) redArg ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" lean_alloc_small_object_core; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" lean_alloc_small_object_core; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol lean_alloc_small_object_core" "$flat_p280_3" "$(inject_bt lean_alloc_small_object_core) ${b_p} -> ${h_p}"
  inject_perf_top_symbol_pct "$base_w8_perf" '__GI___lll_lock_wait'; b_p="$INJECT_TOP_PCT"
  inject_perf_top_symbol_pct "$head_w8_perf" '__GI___lll_lock_wait'; h_p="$INJECT_TOP_PCT"
  inject_expect_literal "docs P280.3 w8 top symbol lll_lock_wait" "$flat_p280_3" "$(inject_bt '__GI___lll_lock_wait') ${b_p} -> ${h_p}"

  # CPU-time probe raw rows and derived server us/request.
  cpu_lines="$(grep -E '^CPU\|' "$inject_cpu" || true)"
  if [ "$(printf '%s\n' "$cpu_lines" | grep -c . || true)" -ne 8 ]; then
    setup_error "INJECT-EVIDENCE: malformed raw CPU record: expected 8 CPU| rows"
  fi
  for w in 1 2 4 8; do
    for side in base head; do
      label="${side}-cpu-async-w${w}"
      line="$(grep -F "CPU|label=${label}|" <<< "$cpu_lines" | head -n1 || true)"
      count="$(grep -F "CPU|label=${label}|" <<< "$cpu_lines" | grep -c . || true)"
      if [ "$count" -ne 1 ]; then
        setup_error "INJECT-EVIDENCE: malformed raw CPU record: label $label seen $count times"
      fi
      workers_v="$(inject_kv "$line" workers)"
      mode_v="$(inject_kv "$line" mode)"
      conns_v="$(inject_kv "$line" conns)"
      payload_v="$(inject_kv "$line" payload)"
      rounds_all="$(printf '%s\n' "$line" | tr '|' '\n' | sed -n 's/^rounds=//p')"
      rounds_param="$(printf '%s\n' "$rounds_all" | head -n1)"
      rounds_total="$(printf '%s\n' "$rounds_all" | tail -n1)"
      wall_v="$(inject_kv "$line" wall_s)"
      server_v="$(inject_kv "$line" server_cpu_s)"
      client_v="$(inject_kv "$line" client_cpu_s)"
      rps_v="$(inject_kv "$line" rps)"
      if [ "$workers_v" != "$w" ] || [ "$mode_v" != "async" ] || [ "$conns_v" != "64" ] || [ "$payload_v" != "1024" ] || [ "$rounds_param" != "2000" ] || [ "$rounds_total" != "128000" ]; then
        assertion_failed "raw CPU row $label shape mismatch" "line=[$line]"
      fi
      if [ -z "$wall_v" ] || [ -z "$server_v" ] || [ -z "$client_v" ] || [ -z "$rps_v" ]; then
        setup_error "INJECT-EVIDENCE: malformed raw CPU row $label: missing timing/rps field"
      fi
      wall_fmt="$(awk -v v="$wall_v" 'BEGIN{printf "%.3f", v}')"
      server_fmt="$(awk -v v="$server_v" 'BEGIN{printf "%.3f", v}')"
      client_fmt="$(awk -v v="$client_v" 'BEGIN{printf "%.3f", v}')"
      us_fmt="$(awk -v s="$server_v" -v r="$rounds_total" 'BEGIN{printf "%.2f", s*1000000/r}')"
      rps_fmt="$(evidence_commas_decimal "$(awk -v v="$rps_v" 'BEGIN{printf "%.1f", v}')")"
      case "${side}-${w}" in
        base-1) want_us="4.45" ;;
        base-2) want_us="11.48" ;;
        base-4) want_us="20.08" ;;
        base-8) want_us="37.34" ;;
        head-1) want_us="4.22" ;;
        head-2) want_us="10.31" ;;
        head-4) want_us="18.67" ;;
        head-8) want_us="40.31" ;;
      esac
      if [ "$us_fmt" != "$want_us" ]; then
        assertion_failed "raw CPU derived server us/request for w${w} ${side} is $us_fmt, expected $want_us"
      fi
      if [ "$side" = base ]; then cpu_us_base["$w"]="$us_fmt"; else cpu_us_head["$w"]="$us_fmt"; fi
      inject_find_row "docs P280.3 CPU" "$section_p280_3" 2 "w${w}" 3 "$side" 4 "$wall_fmt"
      inject_expect_cell "docs P280.3 CPU w${w} $side" "$INJECT_ROW" 4 "$wall_fmt"
      inject_expect_cell "docs P280.3 CPU w${w} $side" "$INJECT_ROW" 5 "$server_fmt"
      inject_expect_cell "docs P280.3 CPU w${w} $side" "$INJECT_ROW" 6 "$us_fmt"
      inject_expect_cell "docs P280.3 CPU w${w} $side" "$INJECT_ROW" 7 "$client_fmt"
      inject_expect_cell "docs P280.3 CPU w${w} $side" "$INJECT_ROW" 8 "$rps_fmt"
    done
    rawin="$(grep -F "#   w${w}:" "$inject_cpu" | head -n1 || true)"
    expected_raw_derived="#   w${w}: base ${cpu_us_base[$w]}, head ${cpu_us_head[$w]}"
    if [ "$rawin" != "$expected_raw_derived" ]; then
      assertion_failed "raw CPU derived summary for w${w} mismatch" "got=[$rawin] expected=[$expected_raw_derived]"
    fi
  done
  inject_expect_literal "docs P280.3 w8 CPU prose" "$flat_p280_3" \
    "The head w8 CPU probe row is above base on that single session (${cpu_us_head[8]} vs ${cpu_us_base[8]} µs/request)"

  # Paired interleaved echo raw paircycle/pair lines and docs P280.4 table.
  for w in 1 2 4 8; do
    inject_raw_section "$echo_text" "== paired-w${w} =="
    block="$INJECT_BLOCK"
    cycle_lines="$(grep -E '^paircycle\|' <<< "$block" || true)"
    pair_lines="$(grep -E '^pair\|' <<< "$block" || true)"
    if [ "$(printf '%s\n' "$cycle_lines" | grep -c . || true)" -ne 5 ]; then
      setup_error "INJECT-EVIDENCE: malformed raw echo record: w${w} expected 5 paircycle rows"
    fi
    if [ "$(printf '%s\n' "$pair_lines" | grep -c . || true)" -ne 10 ]; then
      setup_error "INJECT-EVIDENCE: malformed raw echo record: w${w} expected 10 pair rows"
    fi
    vals=()
    base_rps_vals=()
    head_rps_vals=()
    for i in 1 2 3 4 5; do
      cline="$(grep -F "|i=${i}|" <<< "$cycle_lines" | head -n1 || true)"
      if [ -z "$cline" ]; then
        setup_error "INJECT-EVIDENCE: malformed raw echo record: w${w} missing paircycle i=$i"
      fi
      workers_v="$(inject_kv "$cline" workers)"
      rounds_v="$(inject_kv "$cline" rounds)"
      b_rps="$(inject_kv "$cline" baseRps)"
      h_rps="$(inject_kv "$cline" headRps)"
      hob="$(inject_kv "$cline" headOverBase)"
      if [ "$workers_v" != "$w" ] || [ "$rounds_v" != "2000" ] || [ -z "$b_rps" ] || [ -z "$h_rps" ] || [ -z "$hob" ]; then
        assertion_failed "raw echo paircycle w${w} i=$i shape mismatch" "line=[$cline]"
      fi
      ratio="$(awk -v h="$h_rps" -v b="$b_rps" 'BEGIN{printf "%.4f", h/b}')"
      if [ "$ratio" != "$hob" ]; then
        assertion_failed "raw echo w${w} cycle $i headOverBase mismatch" "headRps/baseRps=$ratio headOverBase=$hob"
      fi
      vals+=("$hob")
      bline_pair="$(grep -F "|i=${i}|" <<< "$pair_lines" | grep -F "|side=base|" | head -n1 || true)"
      if [ -z "$bline_pair" ]; then
        setup_error "INJECT-EVIDENCE: malformed raw echo record: w${w} missing base pair row i=$i"
      fi
      hp_line_pair="$(grep -F "|i=${i}|" <<< "$pair_lines" | grep -F "|side=head|" | head -n1 || true)"
      if [ -z "$hp_line_pair" ]; then
        setup_error "INJECT-EVIDENCE: malformed raw echo record: w${w} missing head pair row i=$i"
      fi
      bp_rps="$(inject_kv "$bline_pair" rps)"
      hp_rps="$(inject_kv "$hp_line_pair" rps)"
      if [ -z "$bp_rps" ] || [ -z "$hp_rps" ]; then
        setup_error "INJECT-EVIDENCE: malformed raw echo pair row: missing rps"
      fi
      if [ "$bp_rps" != "$b_rps" ] || [ "$hp_rps" != "$h_rps" ]; then
        assertion_failed "raw echo w${w} cycle $i paircycle and pair rps disagree" "paircycle=($b_rps,$h_rps) pair=($bp_rps,$hp_rps)"
      fi
      base_rps_vals+=("$bp_rps")
      head_rps_vals+=("$hp_rps")
    done
    cycles_list="$(inject_join ', ' "${vals[@]}")"
    read -r med min max <<< "$(printf '%s\n' "${vals[@]}" | inject_stats5 4)"
    if [ "$med" != "${echo_med_expected[$w]}" ]; then
      assertion_failed "raw echo w${w} headOverBase median is $med, expected ${echo_med_expected[$w]}"
    fi
    range="${min}–${max}"
    raw_range="${min}-${max}"
    expected_raw_cycles="#   w${w} cycles [${cycles_list}] median ${med} range ${raw_range} (unit: ×; construction: headRps/baseRps per paircycle)"
    if [ "$(grep -Fxc -- "$expected_raw_cycles" "$inject_echo" || true)" -ne 1 ]; then
      assertion_failed "raw echo summary cycles line mismatch for w${w}" "expected=[$expected_raw_cycles]"
    fi
    read -r bmed_raw bmin_raw bmax_raw <<< "$(printf '%s\n' "${base_rps_vals[@]}" | inject_stats5 1)"
    read -r hmed_raw hmin_raw hmax_raw <<< "$(printf '%s\n' "${head_rps_vals[@]}" | inject_stats5 1)"
    bmed="$(evidence_commas_decimal "$bmed_raw")"
    bmin="$(evidence_commas_decimal "$bmin_raw")"
    bmax="$(evidence_commas_decimal "$bmax_raw")"
    hmed="$(evidence_commas_decimal "$hmed_raw")"
    hmin="$(evidence_commas_decimal "$hmin_raw")"
    hmax="$(evidence_commas_decimal "$hmax_raw")"
    expected_raw_rps="#   w${w} base median ${bmed_raw} [${bmin_raw}-${bmax_raw}] requests/s; head median ${hmed_raw} [${hmin_raw}-${hmax_raw}] requests/s"
    if [ "$(grep -Fxc -- "$expected_raw_rps" "$inject_echo" || true)" -ne 1 ]; then
      assertion_failed "raw echo summary rps line mismatch for w${w}" "expected=[$expected_raw_rps]"
    fi
    base_cell="${bmed} [${bmin}–${bmax}]"
    head_cell="${hmed} [${hmin}–${hmax}]"
    inject_find_row "docs P280.4 echo" "$section_p280_4" 2 "w${w}" 3 "$cycles_list"
    inject_expect_cell "docs P280.4 echo w${w}" "$INJECT_ROW" 4 "$med"
    inject_expect_cell "docs P280.4 echo w${w}" "$INJECT_ROW" 5 "$range"
    inject_expect_cell "docs P280.4 echo w${w}" "$INJECT_ROW" 6 "$base_cell"
    inject_expect_cell "docs P280.4 echo w${w}" "$INJECT_ROW" 7 "$head_cell"
  done
  inject_expect_literal "docs P280.4 paired limits wording" "$flat_p280_4" \
    "Every range crosses 1 on the shared host; the paired sweep is not a timing threshold and no throughput or wall-clock speedup is claimed from it."

  # Campaign sidecar sections, provenance and links.
  for want_prefix in \
    "## Provenance" \
    "## Host shape and toolchain" \
    "## Build state" \
    "## Measurement windows" \
    "## Load ranges" \
    "## Setup — replay recipe and preflight" \
    "## Exact commands" \
    "## Coverage and file index" \
    "## Observed results" \
    "## Decision" \
    "## Next-bottleneck decision note" \
    "## Limits and residual findings"; do
    if [ "$(grep -Fxc -- "$want_prefix" "$inject_campaign" || true)" -ne 1 ]; then
      assertion_failed "campaign sidecar heading missing or repeated: [$want_prefix]"
    fi
  done
  local cbase_line chead_line
  cbase_line="$(grep -m1 '^- \*\*Measured base commit:' "$inject_campaign" || true)"
  chead_line="$(grep -m1 '^- \*\*Measured head commit:' "$inject_campaign" || true)"
  inject_expect_literal "campaign sidecar base commit line" "$cbase_line" "$inject_base_full"
  inject_expect_literal "campaign sidecar base commit short" "$cbase_line" "$inject_base_short"
  inject_expect_literal "campaign sidecar head commit line" "$chead_line" "$inject_head_full"
  inject_expect_literal "campaign sidecar head commit short" "$chead_line" "$inject_head_short"
  inject_expect_literal "campaign sidecar host" "$campaign_flat" "shared host $(inject_bt guanyin)"
  inject_expect_literal "campaign sidecar device" "$campaign_flat" "AMD Ryzen 9 7950X3D 16-Core Processor"
  inject_expect_literal "campaign sidecar systemd-run scope" "$campaign_flat" "systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0"
  inject_expect_literal "campaign sidecar no cloud" "$campaign_flat" "no cloud worker"
  for seg in \
    "bench/results/c275-profile-harness-3bd6967.sh" \
    "bench/results/c275-cpu-probe.py" \
    "bench/results/c275-buckets.py" \
    "bench/results/lock-hotpath-harness-14a0ea4.sh" \
    "bench/results/callgrind-p280-f6d09da.txt" \
    "bench/results/cpu-p280-f6d09da.txt" \
    "bench/results/echo-p280-paired.txt" \
    "bench/results/campaign-p280-f6d09da.md" \
    "bench/results/p280-formal-impact.md" \
    "bench/results/profile-p280-base-async-w{1,2,4,8}.txt" \
    "bench/results/profile-p280-head-async-w{1,2,4,8}.txt"; do
    inject_expect_literal "campaign sidecar reference [$seg]" "$campaign_flat" "$seg"
  done
  inject_expect_literal "campaign sidecar decision keep" "$campaign_flat" "**Keep.**"
  inject_expect_literal "campaign sidecar chosen next target" "$campaign_flat" "Chosen next target:"
  inject_expect_literal "campaign sidecar remeasurement trigger" "$campaign_flat" "Remeasurement trigger:"
  inject_expect_regex_i "campaign sidecar no claim wording" "$campaign_flat" \
    'no[^.]{0,100}throughput[^.]{0,120}timing[[:space:]]+threshold'

  # Formal-impact disposition rows and docs P280.5 reference.
  local fcount
  fcount="$(grep -F "| $(inject_bt LeanIn/Sched/Executor.lean) |" <<< "$formal_text" | grep -c . || true)"
  if [ "$fcount" -ne 3 ]; then
    assertion_failed "formal-impact disposition has $fcount rows for LeanIn/Sched/Executor.lean, expected 3"
  fi
  for surface in wake-waiter owner-stop-close-drain handoff; do
    want_prefix="| $(inject_bt LeanIn/Sched/Executor.lean) | $(inject_bt "$surface") | $(inject_bt 'semantics preserved + matching controls') |"
    if ! grep -Fq -- "$want_prefix" <<< "$formal_text"; then
      assertion_failed "formal-impact disposition missing required row [$want_prefix]"
    fi
  done
  inject_expect_literal "docs P280.5 formal-impact path" "$flat_p280_5" "bench/results/p280-formal-impact.md"
  seg="three $(inject_bt 'semantics preserved + matching controls') rows for $(inject_bt LeanIn/Sched/Executor.lean) on $(inject_bt wake-waiter), $(inject_bt owner-stop-close-drain) and $(inject_bt handoff)"
  inject_expect_literal "docs P280.5 formal-impact summary" "$flat_p280_5" "$seg"

  # P280.6 required prior-evidence citations, decision note, trigger, limits and no-claim wording.
  inject_expect_regex "docs P280.6 C275 citation" "$flat_p280_6" \
    'C275.{0,120}3bd6967.{0,220}5\.31→44\.30 µs/request.{0,120}10,698→33,862'
  inject_expect_literal "docs P280.6 C275 CPU range" "$flat_p280_6" "5.31→44.30 µs/request"
  inject_expect_literal "docs P280.6 C275 Ir range" "$flat_p280_6" "10,698→33,862"
  inject_expect_regex "docs P280.6 E276 citation" "$flat_p280_6" \
    'E276.{0,120}eece6363.{0,120}425a9b5.{0,220}−21\.08%.{0,80}−19\.55%.{0,140}−8\.38%.{0,80}−9\.14%.{0,120}no wall-clock claim'
  inject_expect_literal "docs P280.6 E276 w8 main" "$flat_p280_6" "−21.08%"
  inject_expect_literal "docs P280.6 E276 w4 main" "$flat_p280_6" "−8.38%"
  inject_expect_regex "docs P280.6 sc-http-lean citation" "$flat_p280_6" \
    'sc-http-lean.{0,80}h2-shared-n.{0,180}23\.3k.{0,80}n=1.{0,80}29\.4k.{0,80}n=2.{0,80}28\.7k.{0,80}n=4.{0,100}13\.4k.{0,80}n=8'
  inject_expect_literal "docs P280.6 sc-http-lean external context" "$flat_p280_6" "external downstream context only"
  inject_expect_literal "docs P280.6 sc-http-lean provenance limit" "$flat_p280_6" "not available in this repository"
  inject_expect_literal "docs P280.6 sc-http-lean not locally measured" "$flat_p280_6" "not locally re-measured here"
  inject_expect_literal "docs P280.6 sc-http-lean no local commit" "$flat_p280_6" "no local commit attribution"
  inject_expect_literal "docs P280.6 decision note heading" "$flat_p280_6" "Next-bottleneck decision note"
  seg="$(inject_bt 'LaneProvenance.currentLane?') global $(inject_bt 'Std.Mutex (List LaneEntry)') lookup (inclusive $(inject_commas "$h_lane_incl") Ir / ${h_lane_pct}% of $(inject_commas "$head_w8_total"); self $(inject_commas "$h_lane_self"), $(inject_commas "$h_lane_calls") calls; ${h_lane_helpers_phrase})"
  inject_expect_literal "docs P280.6 lane lookup and helper self Ir" "$flat_p280_6" "$seg"
  seg="residual shared-inject work ($(inject_bt tryPushInjectRaw) redArg inclusive $(inject_commas "$h_try_redarg_incl"); $(inject_bt popInject) redArg inclusive $(inject_commas "$h_pop_redarg_incl"); lambda self $(inject_commas "$h_try_lam_self") and $(inject_commas "$h_pop_lam_self"))"
  inject_expect_literal "docs P280.6 residual shared-inject values" "$flat_p280_6" "$seg"
  seg="per-item refcount/marking/allocation ($(inject_bt lean_mark_mt) self $(inject_commas "$h_mark_self") / ${h_mark_pct}%, $(inject_bt lean_dec_ref_cold) self $(inject_commas "$h_dec_self") / ${h_dec_pct}%, $(inject_bt mi_free) $(inject_commas "$h_mi_self") / ${h_mi_pct}%, $(inject_bt lean_alloc_small_object_core) $(inject_commas "$h_alloc_self") / ${h_alloc_pct}%, $(inject_bt lean_alloc_object) $(inject_commas "$h_alloc_obj_self"), $(inject_bt Deque.push) $(inject_commas "$h_push_self"), $(inject_bt Deque.pop) $(inject_commas "$h_pop_self"), $(inject_bt stealInto) $(inject_commas "$h_steal_self"))"
  inject_expect_literal "docs P280.6 per-item refcount/marking/allocation values" "$flat_p280_6" "$seg"
  seg="cross-carrier loop-context handoff residual ($(inject_bt ctx_acquire) self $(inject_commas "$h_ctx_acq_self") / inclusive $(inject_commas "$h_ctx_acq_incl"), $(inject_commas "$h_ctx_acq_calls") calls; $(inject_bt ctx_owner_check) $(inject_commas "$h_ctx_owner_self") / $(inject_commas "$h_ctx_owner_incl"); $(inject_bt ctx_release) $(inject_commas "$h_ctx_rel_self") / $(inject_commas "$h_ctx_rel_incl"); $(inject_bt np_uv_ctx_wheel_wake) $(inject_commas "$h_wheel_self") / $(inject_commas "$h_wheel_incl"); $(inject_bt CarrierLoop.driveOnce) self $(inject_commas "$h_drive_self") / inclusive $(inject_commas "$h_drive_incl"); $(inject_bt carrierShift) $(inject_commas "$h_carrier_self"))"
  inject_expect_literal "docs P280.6 cross-carrier loop-context handoff values" "$flat_p280_6" "$seg"
  inject_expect_regex "docs P280.6 chosen next target" "$flat_p280_6" \
    'Chosen next target:.{0,220}LaneProvenance\.currentLane\?'
  inject_expect_literal "docs P280.6 prior #261" "$flat_p280_6" "#261"
  inject_expect_literal "docs P280.6 prior #188" "$flat_p280_6" "#188"
  inject_expect_regex "docs P280.6 remeasurement trigger" "$flat_p280_6" \
    'Remeasurement trigger:.{0,160}re-measure these P280 rows on a fresh clean base/head archive pair whenever'
  inject_expect_literal "docs P280.6 remeasurement harnesses" "$flat_p280_6" "committed harnesses change"
  inject_expect_regex_i "docs P280 limits instruction not wall timing" "$flat_p280" 'instruction (shares|counts) are not wall timing'
  inject_expect_regex_i "docs P280 limits perf user-space" "$flat_p280" 'perf cpu-clock samples are user-space self-time symbols only'
  inject_expect_literal "docs P280 limits not paired ratios" "$flat_p280" "not paired ratios"
  inject_expect_regex_i "docs P280 limits single-session" "$flat_p280" 'single-session'
  inject_expect_regex_i "docs P280 limits ranges cross 1" "$flat_p280" 'ranges cross 1'
  inject_expect_regex_i "docs P280 limits no node/tokio" "$flat_p280" 'no node/tokio'
  inject_expect_regex_i "docs P280 limits shared host" "$flat_p280" 'shared host'
  inject_expect_regex_i "docs P280 limits timing threshold negated" "$flat_p280" 'no[[:space:]]+timing[[:space:]]+threshold[[:space:]]+is[[:space:]]+asserted'
  inject_expect_regex_i "docs P280 no throughput/timing claim" "$flat_p280" 'no[^.]{0,100}throughput[^.]{0,100}timing[[:space:]]+threshold'
  inject_expect_literal "docs P280.6 limits wording" "$flat_p280" \
    "no throughput speedup, wall-clock claim or timing threshold is made"
  if inject_has_forbidden_claim "$flat_p280"; then
    assertion_failed "docs P280 contains an affirmative speedup or timing-threshold claim" \
      "$(grep -Ein -- "$inject_forbidden_claim_pattern" <<< "$flat_p280" | head -n1)"
  fi
  if inject_has_forbidden_claim "$campaign_flat"; then
    assertion_failed "campaign sidecar contains an affirmative speedup or timing-threshold claim" \
      "$(grep -Ein -- "$inject_forbidden_claim_pattern" <<< "$campaign_flat" | head -n1)"
  fi

  printf 'INJECT-EVIDENCE: Then holds — P280 record, raw callgrind/perf/CPU/paired records, campaign sidecar, formal-impact rows and required citations verified\n'
}

if [ "$scenario" = "EVIDENCE" ]; then
  run_evidence_pin
  exit 0
fi

if [ "$scenario" = "INJECT-EVIDENCE" ]; then
  run_inject_evidence_pin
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

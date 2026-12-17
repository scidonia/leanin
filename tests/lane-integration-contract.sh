#!/usr/bin/env bash

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'li: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_LANE_INTEGRATION_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_LANE_INTEGRATION_BUILD_WATCHDOG:-1800}"
readonly base_commit="${LI_BASE_COMMIT:-aacef84ce29578fe7bccf4a8ce2aa40e96882f10}"

setup_error() {
  printf 'lane-integration-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'lane-integration-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
  LI1 | LI2 | LI3 | base) ;;
  *)
    printf 'li: setup error: usage: %s LI1|LI2|LI3|base\n' "$0" >&2
    exit 2
    ;;
esac

bounded_build() {
  timeout "$build_watchdog" "$@"
}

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

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

require_fields_from() {
  local rec="$1" prefix="$2" expected="$3" fields
  fields="$(printf '%s' "${rec#"$prefix"}" | tr '|' '\n' | cut -d= -f1 | paste -sd' ' -)"
  [ "$fields" = "$expected" ] ||
    setup_error "$scenario record fields are [$fields], not the staged order" \
      "expected: [$expected]" "record: [$rec]"
}

require_numeric_fields_except() {
  local rec="$1"; shift
  local tok key val e skip
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    key="${tok%%=*}"
    val="${tok#*=}"
    [ -n "$val" ] || setup_error "$scenario record field '$key' is empty" "record: [$rec]"
    skip=0
    for e in "$@"; do
      if [ "$key" = "$e" ]; then skip=1; break; fi
    done
    if [ "$skip" -eq 0 ]; then
      is_nat "$val" || setup_error "$scenario record field '$key' is not decimal: '$val'" "record: [$rec]"
    fi
  done < <(printf '%s\n' "${rec#li|}" | tr '|' '\n')
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] ||
    assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

assert_eq_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right")" || setup_error "$scenario record has no single nonempty $right field" "record: [$rec]"
  [ "$l" = "$r" ] ||
    assertion_failed "$what: $left=$l differs from $right=$r" "record: [$rec]"
}

assert_ne_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right")" || setup_error "$scenario record has no single nonempty $right field" "record: [$rec]"
  [ "$l" != "$r" ] ||
    assertion_failed "$what: $left=$l equals $right=$r" "record: [$rec]"
}

assert_gt_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right" 2>/dev/null || true)"
  if [ -z "$r" ]; then r="$right"; fi
  is_nat "$l" && is_nat "$r" || setup_error "$what: $left/$right are not decimal" "record: [$rec]"
  [ $((10#$l)) -gt $((10#$r)) ] ||
    assertion_failed "$what: $left=$l is not greater than $right=$r" "record: [$rec]"
}

assert_ge_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right" 2>/dev/null || true)"
  if [ -z "$r" ]; then r="$right"; fi
  is_nat "$l" && is_nat "$r" || setup_error "$what: $left/$right are not decimal" "record: [$rec]"
  [ $((10#$l)) -ge $((10#$r)) ] ||
    assertion_failed "$what: $left=$l is not at least $right=$r" "record: [$rec]"
}

assert_diff_fields() {
  local rec="$1" after="$2" before="$3" delta="$4" what="$5" a b d
  a="$(field "$rec" "$after")" || setup_error "$scenario record has no single nonempty $after field" "record: [$rec]"
  b="$(field "$rec" "$before")" || setup_error "$scenario record has no single nonempty $before field" "record: [$rec]"
  d="$(field "$rec" "$delta")" || setup_error "$scenario record has no single nonempty $delta field" "record: [$rec]"
  is_nat "$a" && is_nat "$b" && is_nat "$d" || setup_error "$what: $after/$before/$delta are not decimal" "record: [$rec]"
  [ $((10#$a - 10#$b)) -eq $((10#$d)) ] ||
    assertion_failed "$what: $after-$before=$((10#$a - 10#$b)) differs from $delta=$d" "record: [$rec]"
}

assert_min_diff_fields() {
  local rec="$1" after="$2" before="$3" min="$4" what="$5" a b
  a="$(field "$rec" "$after")" || setup_error "$scenario record has no single nonempty $after field" "record: [$rec]"
  b="$(field "$rec" "$before")" || setup_error "$scenario record has no single nonempty $before field" "record: [$rec]"
  is_nat "$a" && is_nat "$b" && is_nat "$min" || setup_error "$what: $after/$before/$min are not decimal" "record: [$rec]"
  [ $((10#$a - 10#$b)) -ge $((10#$min)) ] ||
    assertion_failed "$what: $after-$before=$((10#$a - 10#$b)) is less than $min" "record: [$rec]"
}

seq_is() {
  local rec="$1" key="$2" expected="$3" raw token i
  raw="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  if [ "$raw" = "none" ]; then
    [ -z "$expected" ] || assertion_failed "$key is none, expected [$expected]" "record: [$rec]"
    return 0
  fi
  local -a got=()
  IFS=',' read -r -a got <<<"$raw"
  for token in "${got[@]}"; do
    case "$token" in
      accepted | full | closed | wrongOwner | wakeFailed) ;;
      *) setup_error "$key has malformed member '$token'" "record: [$rec]" ;;
    esac
  done
  local -a want=()
  if [ -n "$expected" ]; then read -r -a want <<<"$expected"; fi
  [ "${#got[@]}" -eq "${#want[@]}" ] ||
    assertion_failed "$key has ${#got[@]} member(s) [$raw], expected ${#want[@]} member(s) [$expected]" "record: [$rec]"
  for ((i = 0; i < ${#got[@]}; i++)); do
    [ "${got[$i]}" = "${want[$i]}" ] ||
      assertion_failed "$key position $i is ${got[$i]}, expected ${want[$i]}" "record: [$rec]"
  done
}

nat_seq_is() {
  local rec="$1" key="$2" expected="$3" raw token i
  raw="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  if [ "$raw" = "none" ]; then
    [ -z "$expected" ] || assertion_failed "$key is none, expected [$expected]" "record: [$rec]"
    return 0
  fi
  local -a got=()
  IFS=',' read -r -a got <<<"$raw"
  for token in "${got[@]}"; do
    is_nat "$token" || setup_error "$key has non-decimal member '$token'" "record: [$rec]"
  done
  local -a want=()
  if [ -n "$expected" ]; then read -r -a want <<<"$expected"; fi
  [ "${#got[@]}" -eq "${#want[@]}" ] ||
    assertion_failed "$key has ${#got[@]} member(s) [$raw], expected ${#want[@]} member(s) [$expected]" "record: [$rec]"
  for ((i = 0; i < ${#got[@]}; i++)); do
    [ $((10#${got[$i]})) -eq $((10#${want[$i]})) ] ||
      assertion_failed "$key position $i is ${got[$i]}, expected ${want[$i]}" "record: [$rec]"
  done
}

tmp="$(mktemp -d)" || {
  printf 'li: setup error: cannot create a temporary directory\n' >&2
  exit 2
}
driver_pid=""
client_pids=()
trap 'for p in "${client_pids[@]}"; do kill "$p" 2>/dev/null || true; done; if [ -n "$driver_pid" ] && kill -0 "$driver_pid" 2>/dev/null; then kill "$driver_pid" 2>/dev/null || true; wait "$driver_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

driver=""
library_built=""
build_library() {
  [ -n "$library_built" ] && return 0
  bounded_build lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core \
    >"$tmp/library-build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" \
      "$(tail -n 40 "$tmp/library-build.log")"
  library_built=1
}

build_driver() {
  build_library
  [ -f tests/lane-integration/LaneIntegration.lean ] ||
    setup_error "tests/lane-integration/LaneIntegration.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/LaneIntegration.c" \
    <tests/lane-integration/LaneIntegration.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the lane-integration caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/LaneIntegration.c" ] || setup_error "the lane-integration caller produced no C output"
  bounded_build lake env leanc -o "$tmp/laneIntegration" "$tmp/LaneIntegration.c" \
    -L .lake/build/lib -lleanin_LeanIn -llane_handoff_mpsc -llane_handoff_spsc -lsync_core \
    -llane_handoff_common -lpinned_cell -lnetuv -luv >"$tmp/link.log" 2>&1 ||
    setup_error "the lane-integration caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/laneIntegration" ] || setup_error "the lane-integration caller executable was not produced"
  driver="$tmp/laneIntegration"
}

wait_for_line() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 2000); do
    if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

client_hold() {
  local port="$1" out="$2"
  timeout "$watchdog" python3 - "$port" >"$out" 2>&1 <<'PY' &
import socket
import sys
port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            break
    print("client|eof=1")
finally:
    sock.close()
PY
  client_pids+=("$!")
}

check_li1() {
  local line="$1"
  require_fields_from "$line" "li|" \
    "scenario ownAttach wrongOwnerRefusal duplicateAttach routeKind ownerWorker? matchE0W0 matchE0W1 matchE1W0 isClosedBefore isClosedAfter postClosePush postCloseItemDelta fallbackItemDelta reattach reattachRoute reattachOwner reattachMatch reg2ClosedBefore staleAttach reg2Push preOwnerTid preResumedTid preArmedBefore preAwait drainedPre preSettleCount preInFlightAfter preDataAfter preWakeRefused preOffer armArmedObserved armPreTid armPostTid armAwait drainedArm armSettleCount armInFlightAfter armWakeRefused armArmedAfter armOffer1 armOffer2 producerTid ownerTid refArmedObserved refusedBeforeClose refOffer refusedCount refResumedBeforeStop refPreTid refPostTid refAwait reg2ClosedAfterClose stopAttach stopPush stopPushItemDelta stopPushWakeDelta groupA groupB done"
  require_numeric_fields_except "$line" \
    scenario ownAttach wrongOwnerRefusal duplicateAttach routeKind "ownerWorker?" matchE0W0 matchE0W1 matchE1W0 isClosedBefore isClosedAfter postClosePush reattach reattachRoute reattachOwner reattachMatch reg2ClosedBefore staleAttach reg2Push preAwait drainedPre preOffer armAwait drainedArm armOffer1 armOffer2 refOffer refAwait reg2ClosedAfterClose stopAttach stopPush groupA groupB
  assert_field "$line" scenario LI1
  assert_field "$line" ownAttach attached
  assert_field "$line" wrongOwnerRefusal wrongOwner
  assert_field "$line" duplicateAttach alreadyAttached
  assert_field "$line" routeKind pinned
  assert_field "$line" "ownerWorker?" "some 0"
  assert_field "$line" matchE0W0 true
  assert_field "$line" matchE0W1 false
  assert_field "$line" matchE1W0 false
  assert_field "$line" isClosedBefore false
  assert_field "$line" isClosedAfter true
  assert_field "$line" postClosePush refused
  assert_field "$line" postCloseItemDelta 0
  assert_field "$line" fallbackItemDelta 0
  assert_field "$line" reattach attached
  assert_field "$line" reattachRoute pinned
  assert_field "$line" reattachOwner "some 0"
  assert_field "$line" reattachMatch true
  assert_field "$line" reg2ClosedBefore false
  assert_field "$line" staleAttach alreadyAttached
  assert_field "$line" reg2Push accepted
  assert_field "$line" preOffer accepted
  assert_field "$line" preArmedBefore 0
  assert_field "$line" preAwait work
  nat_seq_is "$line" drainedPre "101"
  assert_field "$line" preSettleCount 1
  assert_field "$line" preInFlightAfter 0
  assert_field "$line" preDataAfter 0
  assert_field "$line" preWakeRefused 0
  assert_field "$line" armArmedObserved 1
  assert_eq_fields "$line" preOwnerTid preResumedTid "pre owner/resume tid"
  assert_eq_fields "$line" preOwnerTid armPreTid "pre owner tid / arm pre tid"
  assert_eq_fields "$line" armPreTid armPostTid "arm pre/post tid"
  assert_eq_fields "$line" preOwnerTid ownerTid "owner tid / worker-0 carrier tid"
  assert_eq_fields "$line" refPreTid refPostTid "ref pre/post tid"
  assert_eq_fields "$line" preOwnerTid refPreTid "owner tid / ref pre tid"
  assert_ne_fields "$line" ownerTid producerTid "owner tid / producer tid"
  assert_field "$line" armAwait work
  nat_seq_is "$line" drainedArm "201 202"
  assert_field "$line" armSettleCount 2
  assert_field "$line" armInFlightAfter 0
  assert_field "$line" armWakeRefused 0
  assert_field "$line" armArmedAfter 0
  assert_field "$line" armOffer1 accepted
  assert_field "$line" armOffer2 accepted
  assert_field "$line" refArmedObserved 1
  assert_field "$line" refusedBeforeClose 0
  assert_field "$line" refOffer accepted
  assert_field "$line" refusedCount 1
  assert_field "$line" refResumedBeforeStop 0
  assert_field "$line" refAwait closed
  assert_field "$line" reg2ClosedAfterClose true
  assert_field "$line" stopAttach stopped
  assert_field "$line" stopPush refused
  assert_field "$line" stopPushItemDelta 0
  assert_field "$line" stopPushWakeDelta 0
  assert_field "$line" groupA ok
  assert_field "$line" groupB ok
  assert_field "$line" done 1
  printf 'lane-integration-contract|LI1|ok|ownerTid=%s|producerTid=%s|routeKind=%s|refAwait=%s|stopAttach=%s|done=1\n' \
    "$(field "$line" ownerTid)" "$(field "$line" producerTid)" \
    "$(field "$line" routeKind)" "$(field "$line" refAwait)" "$(field "$line" stopAttach)"
}

run_li1() {
  build_driver
  local log="$tmp/li1.log" portA portB
  : >"$log"
  timeout "$watchdog" "$driver" LI1 >"$log" 2>&1 &
  driver_pid=$!
  wait_for_line "$log" '^li\|readyA=127\.0\.0\.1:[0-9]+$' "$driver_pid"
  local wrcA=$?
  [ "$wrcA" -eq 0 ] || setup_error "LI1 did not publish readyA" "$(tail -n 30 "$log")"
  wait_for_line "$log" '^li\|readyB=127\.0\.0\.1:[0-9]+$' "$driver_pid"
  local wrcB=$?
  [ "$wrcB" -eq 0 ] || setup_error "LI1 did not publish readyB" "$(tail -n 30 "$log")"
  portA="$(sed -n 's/^li|readyA=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  portB="$(sed -n 's/^li|readyB=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  client_hold "$portA" "$tmp/clientA.log"
  client_hold "$portB" "$tmp/clientB.log"
  wait "$driver_pid"
  local rc=$?
  driver_pid=""
  for p in "${client_pids[@]}"; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
  client_pids=()
  [ "$rc" -ne 124 ] || setup_error "LI1 did not finish before the watchdog" "$(tail -n 40 "$log")"
  [ "$rc" -eq 0 ] || setup_error "LI1 caller exited $rc" "$(tail -n 40 "$log")"
  local count line
  count="$(grep -c '^li|scenario=LI1|' "$log" || true)"
  [ "$count" -eq 1 ] || setup_error "LI1 produced $count record(s), expected 1" "$(tail -n 40 "$log")"
  line="$(grep '^li|scenario=LI1|' "$log" | head -1)"
  check_li1 "$line"
}

check_li2_record() {
  local line="$1" want_mode="$2"
  require_fields_from "$line" "li|" \
    "scenario mode handleWorker invalidWorkerError ownAttach routeKind ownerWorker? matchE0W0 matchE0W1 matchEDecoyW0 duplicateAttach reg1Closed reg2Closed staleAttach reattach ownerTid worker1Tid decoyTid decoyTaskTid sigPollBefore sigPollAfter sigParked sigParkCount sigReadyTid preOffer preArmedBefore prePreTid prePostTid preAwait drainedPre preSettleCount preInFlightAfter preDataAfter preWakeRefused armArmedObserved armOffer1 armOffer2 producerTid armPreTid armPostTid armAwait drainedArm armSettleCount armInFlightAfter armDataAfter armWakeRefused armArmedAfter parkedBefore parkedAfter parkCountBefore parkCountAfter unparkCountBefore unparkCountAfter parkDelta unparkDelta pollCountBefore pollCountAfter pollDelta wakeCallsBefore wakeCallsAfter wakeCallsDelta closePush closePushItemDelta closePushWakeDelta fallbackItemDelta reattachRoute reattachOwner reattachMatch reattachStale drainOffer drainAwait drainPostTid drainDrained drainInFlightAfter stopAttach stopPush stopPushItemDelta stopPushWakeDelta stopPushRegClosed done"
  require_numeric_fields_except "$line" \
    scenario mode invalidWorkerError ownAttach routeKind "ownerWorker?" matchE0W0 matchE0W1 matchEDecoyW0 duplicateAttach reg1Closed reg2Closed staleAttach reattach worker1Tid preOffer preArmedBefore preAwait drainedPre armOffer1 armOffer2 armAwait drainedArm closePush reattachRoute reattachOwner reattachMatch reattachStale drainOffer drainAwait drainDrained stopAttach stopPush stopPushRegClosed
  assert_field "$line" scenario LI2
  assert_field "$line" mode "$want_mode"
  assert_field "$line" handleWorker 0
  assert_field "$line" invalidWorkerError userError
  assert_field "$line" ownAttach attached
  assert_field "$line" routeKind shared
  assert_field "$line" "ownerWorker?" "some 0"
  assert_field "$line" matchE0W0 true
  assert_field "$line" matchE0W1 false
  assert_field "$line" matchEDecoyW0 false
  assert_field "$line" duplicateAttach alreadyAttached
  assert_field "$line" reg1Closed true
  assert_field "$line" reg2Closed false
  assert_field "$line" staleAttach alreadyAttached
  assert_field "$line" reattach attached
  assert_eq_fields "$line" decoyTid decoyTaskTid "decoy carrier / decoy task tid"
  assert_ne_fields "$line" ownerTid decoyTid "target owner tid / decoy tid"
  assert_ne_fields "$line" ownerTid producerTid "target owner tid / producer tid"
  assert_ne_fields "$line" decoyTid producerTid "decoy tid / producer tid"
  assert_field "$line" preOffer accepted
  assert_field "$line" preArmedBefore 0
  assert_eq_fields "$line" prePreTid prePostTid "pre pre/post tid"
  assert_eq_fields "$line" prePreTid ownerTid "pre tid / owner tid"
  assert_field "$line" preAwait work
  nat_seq_is "$line" drainedPre "101"
  assert_field "$line" preSettleCount 1
  assert_field "$line" preInFlightAfter 0
  assert_field "$line" preDataAfter 0
  assert_field "$line" preWakeRefused 0
  assert_field "$line" armArmedObserved 1
  assert_field "$line" armOffer1 accepted
  assert_field "$line" armOffer2 accepted
  assert_eq_fields "$line" armPreTid armPostTid "arm pre/post tid"
  assert_eq_fields "$line" armPreTid ownerTid "arm tid / owner tid"
  assert_field "$line" armAwait work
  nat_seq_is "$line" drainedArm "201 202"
  assert_field "$line" armSettleCount 2
  assert_field "$line" armInFlightAfter 0
  assert_field "$line" armDataAfter 0
  assert_field "$line" armWakeRefused 0
  assert_field "$line" armArmedAfter 0
  assert_diff_fields "$line" wakeCallsAfter wakeCallsBefore wakeCallsDelta "accepted push wake calls"
  assert_gt_fields "$line" wakeCallsAfter wakeCallsBefore "accepted push wake callback delta"
  assert_field "$line" closePush refused
  assert_field "$line" closePushItemDelta 0
  assert_field "$line" closePushWakeDelta 0
  assert_field "$line" fallbackItemDelta 0
  assert_field "$line" reattachRoute shared
  assert_field "$line" reattachOwner "some 0"
  assert_field "$line" reattachMatch true
  assert_field "$line" reattachStale alreadyAttached
  assert_field "$line" drainOffer accepted
  assert_field "$line" drainAwait work
  assert_eq_fields "$line" drainPostTid ownerTid "drain resume tid / owner tid"
  nat_seq_is "$line" drainDrained "501"
  assert_field "$line" drainInFlightAfter 0
  assert_field "$line" stopAttach stopped
  assert_field "$line" stopPush refused
  assert_field "$line" stopPushItemDelta 0
  assert_field "$line" stopPushWakeDelta 0
  assert_field "$line" stopPushRegClosed false
  if [ "$want_mode" = scheduler ]; then
    is_nat "$(field "$line" worker1Tid)" ||
      setup_error "LI2 scheduler worker1Tid is not decimal" "record: [$line]"
    assert_ne_fields "$line" ownerTid worker1Tid "owner tid / worker1 tid"
    assert_ne_fields "$line" worker1Tid decoyTid "worker1 tid / decoy tid"
    assert_gt_fields "$line" parkedBefore 0 "scheduler parked boundary"
    assert_gt_fields "$line" parkCountAfter parkCountBefore "scheduler parkCount delta"
    assert_gt_fields "$line" unparkCountAfter unparkCountBefore "scheduler unparkCount delta"
    assert_gt_fields "$line" parkDelta 0 "scheduler park delta"
    assert_gt_fields "$line" unparkDelta 0 "scheduler unpark delta"
    assert_diff_fields "$line" parkCountAfter parkCountBefore parkDelta "scheduler park delta"
    assert_diff_fields "$line" unparkCountAfter unparkCountBefore unparkDelta "scheduler unpark delta"
    assert_field "$line" parkedAfter 2
    assert_field "$line" pollDelta 0
  else
    assert_field "$line" worker1Tid none
    assert_field "$line" sigParked 0
    assert_field "$line" sigParkCount 0
    assert_min_diff_fields "$line" sigPollAfter sigPollBefore 2 "native-poll observed boundary poll count"
    assert_gt_fields "$line" sigPollAfter sigPollBefore "native-poll observed boundary poll delta"
    assert_eq_fields "$line" sigReadyTid ownerTid "signal readiness tid / owner tid"
    assert_field "$line" parkedBefore 0
    assert_field "$line" parkedAfter 0
    assert_field "$line" parkCountBefore 0
    assert_field "$line" parkCountAfter 0
    assert_field "$line" parkDelta 0
    assert_field "$line" unparkDelta 0
    assert_gt_fields "$line" pollCountAfter pollCountBefore "native-poll push poll delta"
    assert_ge_fields "$line" pollDelta 1 "native-poll push poll delta"
  fi
  assert_field "$line" done 1
  printf 'lane-integration-contract|LI2|mode=%s|ok|ownerTid=%s|decoyTid=%s|wakeCallsDelta=%s|parkDelta=%s|unparkDelta=%s|pollDelta=%s|done=1\n' \
    "$want_mode" "$(field "$line" ownerTid)" "$(field "$line" decoyTid)" \
    "$(field "$line" wakeCallsDelta)" "$(field "$line" parkDelta)" \
    "$(field "$line" unparkDelta)" "$(field "$line" pollDelta)"
}

run_li2() {
  build_driver
  local log="$tmp/li2.log"
  : >"$log"
  timeout "$watchdog" "$driver" LI2 >"$log" 2>&1 &
  driver_pid=$!
  wait "$driver_pid"
  local rc=$?
  driver_pid=""
  [ "$rc" -ne 124 ] || setup_error "LI2 did not finish before the watchdog" "$(tail -n 60 "$log")"
  [ "$rc" -eq 0 ] || setup_error "LI2 caller exited $rc" "$(tail -n 60 "$log")"
  local count
  count="$(grep -c '^li|scenario=LI2|' "$log" || true)"
  [ "$count" -eq 2 ] || setup_error "LI2 produced $count record(s), expected 2" "$(tail -n 60 "$log")"
  local line_s line_n
  line_s="$(grep '^li|scenario=LI2|mode=scheduler|' "$log" | head -1)"
  line_n="$(grep '^li|scenario=LI2|mode=native|' "$log" | head -1)"
  [ -n "$line_s" ] || setup_error "LI2 produced no scheduler record" "$(tail -n 60 "$log")"
  [ -n "$line_n" ] || setup_error "LI2 produced no native record" "$(tail -n 60 "$log")"
  check_li2_record "$line_s" scheduler
  check_li2_record "$line_n" native
}

check_li3() {
  local line="$1"
  require_fields_from "$line" "li|" \
    "scenario mainTid probeTid probe2Tid extTid extTid2 routeKind ownerWorker? matchDecoyW0 matchDecoyW1 duplicateAttach reg1Closed staleAttach regMainClosed fallbackItemDelta preOffer preArmedBefore prePreTid prePostTid preAwait drainedPre preSettleCount preInFlightAfter preDataAfter preWakeRefused armArmedBefore armOffers armProducerTid armPreTid armPostTid armAwait drainedArm armSettleCount armInFlightAfter armDataAfter armWakeRefused armOwnerArmedAfter spscArm1 spscOffer1 spscDeliver1 spscProducerTid spscDelivererTid spscPumpTid spscPumpTaken spscQueuedAfter regMainClosedAfter spscArm2 spscOffer2 spscDeliver2 spscPump2ItemDelta refOffer refWakeRefusedBefore refArmedBefore refWakeRefusedCount refOwnerResumed refOwnerPending refPostStopSpawn refPostStopAttach drainPhaseOpen drainPhaseClosing drainExtTid drainAEntryTid drainAResumeTid drainBTid drainADone drainBDone drainPostStopSpawn drainPostStopAttach drainStalePush drainStalePushItemDelta drainStaleRegClosed cancelWorkerTid cancelPreTid cancelCancellerTid cancelObserverPreTid cancelObserverTid cancelValue cancelOwnerResumed cancelOffer cancelArmedBefore cancelArmedAfter cancelWakeRefused done"
  require_numeric_fields_except "$line" \
    scenario routeKind ownerWorker? matchDecoyW0 matchDecoyW1 duplicateAttach reg1Closed staleAttach regMainClosed preOffer preArmedBefore preAwait drainedPre armArmedBefore armOffers armAwait drainedArm spscArm1 spscOffer1 spscDeliver1 spscPumpTaken regMainClosedAfter spscArm2 spscOffer2 spscDeliver2 refOffer refPostStopSpawn refPostStopAttach drainPhaseOpen drainPhaseClosing drainDrained drainPostStopSpawn drainPostStopAttach drainStalePush drainStaleRegClosed cancelValue cancelOffer cancelArmedBefore cancelArmedAfter
  assert_field "$line" scenario LI3
  assert_ne_fields "$line" extTid mainTid "external tid / main tid"
  assert_eq_fields "$line" probeTid extTid "probe tid / external tid"
  assert_eq_fields "$line" probe2Tid extTid "second spawn tid / external tid"
  assert_eq_fields "$line" extTid2 extTid "extTid2 / external tid"
  assert_field "$line" routeKind external
  assert_field "$line" "ownerWorker?" none
  assert_field "$line" matchDecoyW0 false
  assert_field "$line" matchDecoyW1 false
  assert_field "$line" duplicateAttach alreadyAttached
  assert_field "$line" reg1Closed true
  assert_field "$line" staleAttach alreadyAttached
  assert_field "$line" regMainClosed false
  assert_field "$line" fallbackItemDelta 0
  assert_field "$line" preOffer accepted
  assert_field "$line" preArmedBefore 0
  assert_eq_fields "$line" prePreTid prePostTid "pre pre/post tid"
  assert_eq_fields "$line" prePreTid extTid "pre tid / external tid"
  assert_field "$line" preAwait work
  nat_seq_is "$line" drainedPre "101"
  assert_field "$line" preSettleCount 1
  assert_field "$line" preInFlightAfter 0
  assert_field "$line" preDataAfter 0
  assert_field "$line" preWakeRefused 0
  assert_field "$line" armArmedBefore 1
  assert_field "$line" armOffers "accepted,accepted,accepted,accepted"
  assert_ne_fields "$line" armProducerTid extTid "arm producer tid / external tid"
  assert_eq_fields "$line" armPreTid armPostTid "arm pre/post tid"
  assert_eq_fields "$line" armPreTid extTid "arm tid / external tid"
  assert_field "$line" armAwait work
  nat_seq_is "$line" drainedArm "201 202 203 204"
  assert_field "$line" armSettleCount 4
  assert_field "$line" armInFlightAfter 0
  assert_field "$line" armDataAfter 0
  assert_field "$line" armWakeRefused 0
  assert_field "$line" armOwnerArmedAfter 0
  assert_field "$line" spscArm1 armed
  assert_field "$line" spscOffer1 accepted
  assert_field "$line" spscDeliver1 ownerAccepted
  assert_ne_fields "$line" spscProducerTid extTid "SPSC producer tid / external tid"
  assert_ne_fields "$line" spscPumpTid spscDelivererTid "SPSC pump tid / deliverer tid"
  assert_eq_fields "$line" spscPumpTid extTid "SPSC pump tid / external tid"
  assert_eq_fields "$line" spscDelivererTid mainTid "SPSC deliverer tid / main tid"
  nat_seq_is "$line" spscPumpTaken "301"
  assert_field "$line" spscQueuedAfter 0
  assert_field "$line" regMainClosedAfter true
  assert_field "$line" spscArm2 armed
  assert_field "$line" spscOffer2 accepted
  assert_field "$line" spscDeliver2 ownerRefused
  assert_field "$line" spscPump2ItemDelta 0
  assert_field "$line" refOffer accepted
  assert_field "$line" refWakeRefusedBefore 0
  assert_field "$line" refArmedBefore 1
  assert_field "$line" refWakeRefusedCount 1
  assert_field "$line" refOwnerResumed 0
  assert_field "$line" refOwnerPending 1
  assert_field "$line" refPostStopSpawn userError
  assert_field "$line" refPostStopAttach stopped
  assert_field "$line" drainPhaseOpen alreadyAttached
  assert_field "$line" drainPhaseClosing stopped
  assert_eq_fields "$line" drainExtTid drainAEntryTid "drain ext tid / A entry tid"
  assert_eq_fields "$line" drainExtTid drainAResumeTid "drain ext tid / A resume tid"
  assert_eq_fields "$line" drainExtTid drainBTid "drain ext tid / B tid"
  assert_field "$line" drainADone 1
  assert_field "$line" drainBDone 1
  assert_field "$line" drainPostStopSpawn userError
  assert_field "$line" drainPostStopAttach stopped
  assert_field "$line" drainStalePush refused
  assert_field "$line" drainStalePushItemDelta 0
  assert_field "$line" drainStaleRegClosed false
  assert_eq_fields "$line" cancelPreTid cancelWorkerTid "cancel pre tid / worker tid"
  assert_eq_fields "$line" cancelCancellerTid cancelWorkerTid "cancel canceller tid / worker tid"
  assert_eq_fields "$line" cancelObserverPreTid cancelWorkerTid "observer pre tid / worker tid"
  assert_eq_fields "$line" cancelObserverTid cancelWorkerTid "observer resumed tid / worker tid"
  assert_field "$line" cancelValue cancelled-on-ext
  assert_field "$line" cancelOwnerResumed 0
  assert_field "$line" cancelOffer accepted
  assert_field "$line" cancelArmedBefore 1
  assert_field "$line" cancelArmedAfter 0
  assert_field "$line" cancelWakeRefused 0
  assert_field "$line" done 1
  printf 'lane-integration-contract|LI3|ok|extTid=%s|mainTid=%s|spscDeliver1=%s|drainPhaseClosing=%s|cancelValue=%s|done=1\n' \
    "$(field "$line" extTid)" "$(field "$line" mainTid)" \
    "$(field "$line" spscDeliver1)" "$(field "$line" drainPhaseClosing)" \
    "$(field "$line" cancelValue)"
}

run_li3() {
  build_driver
  local log="$tmp/li3.log"
  : >"$log"
  timeout "$watchdog" "$driver" LI3 >"$log" 2>&1 &
  driver_pid=$!
  wait "$driver_pid"
  local rc=$?
  driver_pid=""
  [ "$rc" -ne 124 ] || setup_error "LI3 did not finish before the watchdog" "$(tail -n 60 "$log")"
  [ "$rc" -eq 0 ] || setup_error "LI3 caller exited $rc" "$(tail -n 60 "$log")"
  local count line
  count="$(grep -c '^li|scenario=LI3|' "$log" || true)"
  [ "$count" -eq 1 ] || setup_error "LI3 produced $count record(s), expected 1" "$(tail -n 60 "$log")"
  line="$(grep '^li|scenario=LI3|' "$log" | head -1)"
  check_li3 "$line"
}

count_base_matches() {
  local tree="$1" name="$2"
  { grep -rF -- "$name" "$tree/LeanIn" 2>/dev/null || true; } | wc -l | tr -d ' '
}

count_base_file() {
  local tree="$1" file="$2" name="$3"
  { grep -F -- "$name" "$tree/$file" 2>/dev/null || true; } | wc -l | tr -d ' '
}

run_base() {
  git -C "$repo_root" cat-file -e "${base_commit}^{commit}" 2>/dev/null ||
    setup_error "base commit $base_commit is not available in this checkout"
  local base_tree="$tmp/base-tree"
  mkdir -p "$base_tree" || setup_error "cannot create the isolated base tree"
  git -C "$repo_root" archive "$base_commit" | tar -x -C "$base_tree" ||
    setup_error "could not extract the isolated base tree at $base_commit"
  mkdir -p "$base_tree/tests/lane-integration"
  if [ -f "$repo_root/tests/lane-integration-contract.sh" ]; then
    cp "$repo_root/tests/lane-integration-contract.sh" "$base_tree/tests/lane-integration-contract.sh"
  fi
  if [ -f "$repo_root/tests/lane-integration-contract.md" ]; then
    cp "$repo_root/tests/lane-integration-contract.md" "$base_tree/tests/lane-integration-contract.md"
  fi
  if [ -d "$repo_root/tests/lane-integration" ]; then
    cp -a "$repo_root/tests/lane-integration/." "$base_tree/tests/lane-integration/"
  fi
  if [ -d "$repo_root/.lake/build" ]; then
    mkdir -p "$base_tree/.lake"
    cp -a "$repo_root/.lake/build" "$base_tree/.lake/build" ||
      setup_error "could not seed the isolated base build cache"
  fi
  (cd "$base_tree" && bounded_build lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core) \
    >"$tmp/base-build.log" 2>&1 ||
    setup_error "the base library did not build in the isolated tree" "$(tail -n 40 "$tmp/base-build.log")"

  # Role 1 — absence evidence (same compile detector, grep detector and file/import detector).
  cat >"$tmp/absence.lean" <<'LEAN'
module

import LeanIn.Runtime.Net

#check LeanIn.Runtime.WakeRouteKind
#check LeanIn.Runtime.WakeRefusal
#check LeanIn.Runtime.WakeAttachResult
#check LeanIn.Runtime.WakeRegistration
#check LeanIn.Runtime.WakeRegistration.routeKind
#check LeanIn.Runtime.WakeRegistration.ownerWorker?
#check LeanIn.Runtime.WakeRegistration.matchesOwner
#check LeanIn.Runtime.WakeRegistration.target
#check LeanIn.Runtime.WakeRegistration.isClosed
#check LeanIn.Runtime.WakeRegistration.close
#check LeanIn.Runtime.PinnedConn.attachWake
#check LeanIn.Runtime.SharedWake
#check LeanIn.Runtime.SharedWake.new
#check LeanIn.Runtime.SharedWake.attach
#check LeanIn.Runtime.SharedWake.ownerWorker?
#check LeanIn.Runtime.SharedWake.close
#check LeanIn.Runtime.ExternalWorker
#check LeanIn.Runtime.ExternalWorker.new
#check LeanIn.Runtime.ExternalWorker.spawn
#check LeanIn.Runtime.ExternalWorker.attachWake
#check LeanIn.Runtime.ExternalWorker.shutdownAndWait
LEAN
  local absence_rc=0
  (cd "$base_tree" && bounded_build lake env lean --stdin -c "$tmp/absence.c" <"$tmp/absence.lean" >"$tmp/absence.log" 2>&1) ||
    absence_rc=$?
  [ "$absence_rc" -ne 124 ] ||
    setup_error "the absence compile detector did not finish before the build watchdog"
  [ "$absence_rc" -ne 0 ] ||
    setup_error "the compile detector accepted the new adapter names at base; the base absence observation cannot be made"
  grep -Eq 'Unknown identifier|unknown constant|unknown identifier' "$tmp/absence.log" ||
    setup_error "the absence compile detector refused without an unknown-identifier diagnostic" "$(tail -n 30 "$tmp/absence.log")"
  ! grep -Eq 'unknown module|module not found|object file .* does not exist' "$tmp/absence.log" ||
    setup_error "the absence compile detector failed on a missing module rather than the absent names" "$(tail -n 30 "$tmp/absence.log")"
  local m_wake_route m_wake_refusal m_wake_attach m_wake_reg m_attach_wake m_shared_wake m_external_worker
  m_wake_route="$(count_base_matches "$base_tree" WakeRouteKind)"
  m_wake_refusal="$(count_base_matches "$base_tree" WakeRefusal)"
  m_wake_attach="$(count_base_matches "$base_tree" WakeAttachResult)"
  m_wake_reg="$(count_base_matches "$base_tree" WakeRegistration)"
  m_attach_wake="$(count_base_matches "$base_tree" attachWake)"
  m_shared_wake="$(count_base_matches "$base_tree" SharedWake)"
  m_external_worker="$(count_base_matches "$base_tree" ExternalWorker)"
  [ "$m_wake_route" -eq 0 ] || setup_error "the absence grep detector found WakeRouteKind matches ($m_wake_route) at base"
  [ "$m_wake_refusal" -eq 0 ] || setup_error "the absence grep detector found WakeRefusal matches ($m_wake_refusal) at base"
  [ "$m_wake_attach" -eq 0 ] || setup_error "the absence grep detector found WakeAttachResult matches ($m_wake_attach) at base"
  [ "$m_wake_reg" -eq 0 ] || setup_error "the absence grep detector found WakeRegistration matches ($m_wake_reg) at base"
  [ "$m_attach_wake" -eq 0 ] || setup_error "the absence grep detector found attachWake matches ($m_attach_wake) at base"
  [ "$m_shared_wake" -eq 0 ] || setup_error "the absence grep detector found SharedWake matches ($m_shared_wake) at base"
  [ "$m_external_worker" -eq 0 ] || setup_error "the absence grep detector found ExternalWorker matches ($m_external_worker) at base"
  local net_lane_imports net_basic_imports net_adapter_decls ofconn_present awaitleaf_present route_present route_accessor_present group_present
  local n_lane n_basic n_ofconn n_awaitleaf n_route n_routeacc n_group
  n_lane="$(count_base_file "$base_tree" LeanIn/Runtime/Net.lean "public import LeanIn.Runtime.LaneHandoff")"
  n_basic="$(count_base_file "$base_tree" LeanIn/Runtime/Net.lean "public import LeanIn.Runtime.Basic")"
  n_ofconn="$(count_base_file "$base_tree" LeanIn/Runtime/Net.lean "private def ofConn")"
  n_awaitleaf="$(count_base_file "$base_tree" LeanIn/Runtime/Net.lean "def awaitLeaf")"
  n_route="$(count_base_file "$base_tree" LeanIn/Runtime/Net.lean "structure PinnedConnRoute")"
  n_routeacc="$(count_base_file "$base_tree" LeanIn/Runtime/Net.lean "def route (pc : PinnedConn)")"
  n_group="$(count_base_file "$base_tree" LeanIn/Runtime/Net.lean "def serveGroupCarriers ")"
  net_lane_imports="$n_lane"
  net_basic_imports="$n_basic"
  net_adapter_decls="$(count_base_matches "$base_tree" attachWake)"
  ofconn_present=0; awaitleaf_present=0; route_present=0; route_accessor_present=0; group_present=0
  [ "$n_ofconn" -gt 0 ] && ofconn_present=1
  [ "$n_awaitleaf" -gt 0 ] && awaitleaf_present=1
  [ "$n_route" -gt 0 ] && route_present=1
  [ "$n_routeacc" -gt 0 ] && route_accessor_present=1
  [ "$n_group" -gt 0 ] && group_present=1
  [ "$net_lane_imports" -eq 0 ] || setup_error "base Net.lean unexpectedly publicly imports LaneHandoff ($net_lane_imports)"
  [ "$net_basic_imports" -eq 0 ] || setup_error "base Net.lean unexpectedly publicly imports Runtime.Basic ($net_basic_imports)"
  [ "$net_adapter_decls" -eq 0 ] || setup_error "base Net.lean unexpectedly declares adapters ($net_adapter_decls)"
  [ "$ofconn_present" -eq 1 ] || setup_error "base Net.lean lacks the ofConn anchor"
  [ "$awaitleaf_present" -eq 1 ] || setup_error "base Net.lean lacks the awaitLeaf anchor"
  [ "$route_present" -eq 1 ] || setup_error "base Net.lean lacks the PinnedConnRoute anchor"
  [ "$route_accessor_present" -eq 1 ] || setup_error "base Net.lean lacks the PinnedConn.route accessor anchor"
  [ "$group_present" -eq 1 ] || setup_error "base Net.lean lacks the serveGroupCarriers anchor"
  printf 'li|role=absence-evidence|baseCommit=%s|compileRefused=1|absenceDiagnosticUnknown=1|wakeRouteKindMatches=%s|wakeRefusalMatches=%s|wakeAttachResultMatches=%s|wakeRegistrationMatches=%s|attachWakeMatches=%s|sharedWakeMatches=%s|externalWorkerMatches=%s|baseNetPublicLaneHandoffImports=%s|baseNetPublicBasicImport=%s|baseNetAdapterDeclarations=%s|baseNetOfConnPresent=%s|baseNetAwaitLeafPresent=%s|baseNetPinnedConnRoutePresent=%s|baseNetPinnedConnRouteAccessorPresent=%s|baseNetServeGroupCarriersPresent=%s|done=1\n' \
    "$base_commit" "$m_wake_route" "$m_wake_refusal" "$m_wake_attach" "$m_wake_reg" \
    "$m_attach_wake" "$m_shared_wake" "$m_external_worker" "$net_lane_imports" \
    "$net_basic_imports" "$net_adapter_decls" "$ofconn_present" "$awaitleaf_present" \
    "$route_present" "$route_accessor_present" "$group_present"

  # Role 2 — detector-validity control on the same compile and grep/file detectors.
  cat >"$tmp/control.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.LaneHandoff.Core
import LeanIn.Runtime.LaneHandoff.Spsc
import LeanIn.Runtime.LaneHandoff.Mpsc

#check LeanIn.Runtime.PinnedConn.route
#check LeanIn.Runtime.PinnedConnRoute
#check LeanIn.Runtime.PinnedConn.awaitLeaf
#check LeanIn.Runtime.serveGroupCarriers
#check LeanIn.Runtime.LaneHandoff.WakeTarget
#check LeanIn.Runtime.LaneHandoff.WakeTarget.owner
#check LeanIn.Runtime.LaneHandoff.WakeTarget.deliver
#check LeanIn.Runtime.LaneHandoff.Mpsc.attachOwner
#check LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner
#check LeanIn.Runtime.LaneHandoff.Mpsc.ownerArmed
#check LeanIn.Runtime.LaneHandoff.Mpsc.ownerWakeRefusedCount
#check LeanIn.Runtime.LaneHandoff.SpscConsumer.arm
#check LeanIn.Runtime.LaneHandoff.SpscConsumer.deliverWake
#check LeanIn.Sched.Executor.tryPushPinnedRaw
#check LeanIn.Sched.Executor.setCarrierWake
#check LeanIn.Sched.Executor.ownerToken
#check LeanIn.Runtime.startCarriers
#check LeanIn.Runtime.Carriers.loopObservations
#check LeanIn.Task.Ctx.ownerWake?
LEAN
  local control_rc=0
  (cd "$base_tree" && bounded_build lake env lean --stdin -c "$tmp/control.c" <"$tmp/control.lean" >"$tmp/control.log" 2>&1) ||
    control_rc=$?
  [ "$control_rc" -ne 124 ] ||
    setup_error "the detector-validity compile control did not finish before the build watchdog"
  [ "$control_rc" -eq 0 ] ||
    setup_error "the compile detector refused the existing base surface" "$(tail -n 30 "$tmp/control.log")"
  [ -s "$tmp/control.c" ] || setup_error "the detector-validity compile control produced no C output"
  local p_wake_target p_route p_owner_wake p_try_push p_set_wake p_shared_push p_blocking_pool p_deliver_wake
  p_wake_target="$(count_base_matches "$base_tree" WakeTarget)"
  p_route="$(count_base_matches "$base_tree" PinnedConnRoute)"
  p_owner_wake="$(count_base_matches "$base_tree" 'ownerWake?')"
  p_try_push="$(count_base_matches "$base_tree" tryPushPinnedRaw)"
  p_set_wake="$(count_base_matches "$base_tree" setCarrierWake)"
  p_shared_push="$(count_base_matches "$base_tree" sharedPush)"
  p_blocking_pool="$(count_base_matches "$base_tree" BlockingPool)"
  p_deliver_wake="$(count_base_matches "$base_tree" deliverWake)"
  local core_ok=0 spsc_ok=0 mpsc_ok=0
  [ -f "$base_tree/LeanIn/Runtime/LaneHandoff/Core.lean" ] && core_ok=1
  [ -f "$base_tree/LeanIn/Runtime/LaneHandoff/Spsc.lean" ] && spsc_ok=1
  [ -f "$base_tree/LeanIn/Runtime/LaneHandoff/Mpsc.lean" ] && mpsc_ok=1
  [ "$core_ok" -eq 1 ] || setup_error "base lacks LaneHandoff/Core.lean"
  [ "$spsc_ok" -eq 1 ] || setup_error "base lacks LaneHandoff/Spsc.lean"
  [ "$mpsc_ok" -eq 1 ] || setup_error "base lacks LaneHandoff/Mpsc.lean"
  [ "$p_wake_target" -gt 0 ] || setup_error "the grep detector found no WakeTarget at base"
  [ "$p_route" -gt 0 ] || setup_error "the grep detector found no PinnedConnRoute at base"
  [ "$p_owner_wake" -gt 0 ] || setup_error "the grep detector found no ownerWake? at base"
  [ "$p_try_push" -gt 0 ] || setup_error "the grep detector found no tryPushPinnedRaw at base"
  [ "$p_set_wake" -gt 0 ] || setup_error "the grep detector found no setCarrierWake at base"
  [ "$p_deliver_wake" -gt 0 ] || setup_error "the grep detector found no deliverWake at base"
  printf 'li|role=detector-validity-control|baseCommit=%s|compileAccepted=1|corePresent=%s|spscPresent=%s|mpscPresent=%s|wakeTargetMatches=%s|pinnedConnRouteMatches=%s|ownerWakeMatches=%s|tryPushPinnedRawMatches=%s|setCarrierWakeMatches=%s|sharedPushMatches=%s|blockingPoolMatches=%s|deliverWakeMatches=%s|newNameMatches=%s|done=1\n' \
    "$base_commit" "$core_ok" "$spsc_ok" "$mpsc_ok" "$p_wake_target" "$p_route" \
    "$p_owner_wake" "$p_try_push" "$p_set_wake" "$p_shared_push" "$p_blocking_pool" \
    "$p_deliver_wake" "$((m_wake_route + m_wake_refusal + m_wake_attach + m_wake_reg + m_attach_wake + m_shared_wake + m_external_worker))"

  # Role 3 — equivalent exposure under another name.
  local eq_new_total=$((m_wake_route + m_wake_refusal + m_wake_attach + m_wake_reg + m_attach_wake + m_shared_wake + m_external_worker))
  local eq_files=0
  for f in LeanIn/Runtime/LaneHandoff/Core.lean LeanIn/Runtime/Net.lean LeanIn/Runtime/Basic.lean \
    LeanIn/Runtime/Blocking.lean LeanIn/Sched/Executor.lean LeanIn/Task/Basic.lean; do
    [ -f "$base_tree/$f" ] && eq_files=$((eq_files + 1))
  done
  [ "$eq_files" -eq 6 ] || setup_error "the equivalent-exposure check found $eq_files of 6 base files"
  [ "$eq_new_total" -eq 0 ] || setup_error "the equivalent-exposure check found new-name matches ($eq_new_total) at base"
  [ "$p_wake_target" -gt 0 ] && [ "$p_owner_wake" -gt 0 ] && [ "$p_route" -gt 0 ] && \
    [ "$p_try_push" -gt 0 ] && [ "$p_set_wake" -gt 0 ] && [ "$p_shared_push" -gt 0 ] && \
    [ "$p_blocking_pool" -gt 0 ] ||
    setup_error "the equivalent-exposure check found a missing existing surface at base" \
      "WakeTarget=$p_wake_target ownerWake?=$p_owner_wake PinnedConnRoute=$p_route tryPushPinnedRaw=$p_try_push setCarrierWake=$p_set_wake sharedPush=$p_shared_push BlockingPool=$p_blocking_pool"
  printf 'li|role=equivalent-exposure-check|baseCommit=%s|wakeTargetMatches=%s|ownerWakeMatches=%s|pinnedConnRouteMatches=%s|tryPushPinnedRawMatches=%s|setCarrierWakeMatches=%s|sharedPushMatches=%s|blockingPoolMatches=%s|newNameMatches=%s|done=1\n' \
    "$base_commit" "$p_wake_target" "$p_owner_wake" "$p_route" "$p_try_push" \
    "$p_set_wake" "$p_shared_push" "$p_blocking_pool" "$eq_new_total"
  exit 3
}

case "$scenario" in
  LI1) run_li1 ;;
  LI2) run_li2 ;;
  LI3) run_li3 ;;
  base) run_base ;;
esac

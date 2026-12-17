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
  LI1 | LI2 | LI3 | LI4 | LI5 | base) ;;
  *)
    printf 'li: setup error: usage: %s LI1|LI2|LI3|LI4|LI5|base\n' "$0" >&2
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

readonly -a lane_cases=(
  spsc-ownership
  spsc-fifo-backpressure
  spsc-arm-wake
  spsc-close-cancel
  mpsc-attach-owner
  mpsc-fifo-backpressure
  mpsc-producer-park-cancel
  mpsc-control-priority
  mpsc-seal-finish-drain
  adapter-pinned
  adapter-external
  adapter-shared-scheduler
  adapter-shared-native-poll
)

controls_built=""

build_controls() {
  [ -n "$controls_built" ] && return 0
  bounded_build lake build controls >"$tmp/controls-build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 60 "$tmp/controls-build.log")"
  controls_built=1
}

invoke_controls() {
  local out="$1" err="$2"
  shift 2
  timeout "$watchdog" lake exe controls "$@" >"$out" 2>"$err"
}

require_controls_header() {
  local out="$1" what="$2" first
  [ -s "$out" ] || setup_error "$what produced no stdout"
  first="$(head -n 1 "$out")"
  [ "$first" = "controls for the bridge axioms" ] ||
    setup_error "$what did not print the baseline header first" \
      "first stdout line: [$first]" "$(tail -n 10 "$out")"
}

schema_fields() {
  local schema="$1" tok out=""
  for tok in $schema; do
    out="${out:+$out }${tok%%:*}"
  done
  printf '%s' "$out"
}

validate_field_type() {
  local key="$1" val="$2" type="$3" rec="$4"
  case "$type" in
    nat)
      is_nat "$val" ||
        setup_error "$scenario record field '$key' is not a decimal natural: '$val'" "record: [$rec]"
      ;;
    bool)
      case "$val" in
        true | false) ;;
        *) setup_error "$scenario record field '$key' is not true/false: '$val'" "record: [$rec]" ;;
      esac
      ;;
    yesno)
      case "$val" in
        yes | no) ;;
        *) setup_error "$scenario record field '$key' is not yes/no: '$val'" "record: [$rec]" ;;
      esac
      ;;
    tok)
      [[ "$val" =~ ^[A-Za-z0-9_.:-]+$ ]] ||
        setup_error "$scenario record field '$key' is not a token: '$val'" "record: [$rec]"
      ;;
    errkind)
      [[ "$val" =~ ^(ok|userError|other)$ ]] ||
        setup_error "$scenario record field '$key' is not an error kind: '$val'" "record: [$rec]"
      ;;
    attach)
      [[ "$val" =~ ^(attached|refused:(wrongOwner|alreadyAttached|stopped|invalidWorker|closed))$ ]] ||
        setup_error "$scenario record field '$key' is not an attach result: '$val'" "record: [$rec]"
      ;;
    spscattach)
      [[ "$val" =~ ^(attached|alreadyAttached|closed)$ ]] ||
        setup_error "$scenario record field '$key' is not an SPSC attach result: '$val'" "record: [$rec]"
      ;;
    offer)
      [[ "$val" =~ ^(accepted|full|closed|wrongOwner|wakeFailed)$ ]] ||
        setup_error "$scenario record field '$key' is not an offer outcome: '$val'" "record: [$rec]"
      ;;
    offerlist)
      [[ "$val" =~ ^(accepted|full|closed|wrongOwner|wakeFailed)(,(accepted|full|closed|wrongOwner|wakeFailed))*$ ]] ||
        setup_error "$scenario record field '$key' is not an offer sequence: '$val'" "record: [$rec]"
      ;;
    cut)
      [[ "$val" =~ ^(cut|alreadyCut|wrongOwner|wakeFailed)$ ]] ||
        setup_error "$scenario record field '$key' is not a cut outcome: '$val'" "record: [$rec]"
      ;;
    spsctake)
      [[ "$val" =~ ^(item:[0-9]+|empty|closed|wrongOwner)$ ]] ||
        setup_error "$scenario record field '$key' is not an SPSC take outcome: '$val'" "record: [$rec]"
      ;;
    take)
      [[ "$val" =~ ^(item:[0-9]+|empty|closed|wrongOwner)$ ]] ||
        setup_error "$scenario record field '$key' is not a take outcome: '$val'" "record: [$rec]"
      ;;
    takelist)
      [[ "$val" =~ ^(item:[0-9]+|empty|closed|wrongOwner)(,(item:[0-9]+|empty|closed|wrongOwner))*$ ]] ||
        setup_error "$scenario record field '$key' is not a take sequence: '$val'" "record: [$rec]"
      ;;
    spscarm)
      [[ "$val" =~ ^(armed|drain|closed|wrongOwner|wakeFailed)$ ]] ||
        setup_error "$scenario record field '$key' is not an SPSC arm result: '$val'" "record: [$rec]"
      ;;
    wakedrain)
      [[ "$val" =~ ^(noWake|woke|wrongOwner|wakeFailed)$ ]] ||
        setup_error "$scenario record field '$key' is not a wake-drain result: '$val'" "record: [$rec]"
      ;;
    dispatch)
      [[ "$val" =~ ^(noWake|ownerAccepted|ownerRefused|noOwnerRoute|wrongOwner|wakeFailed)$ ]] ||
        setup_error "$scenario record field '$key' is not a wake dispatch result: '$val'" "record: [$rec]"
      ;;
    spscdrain)
      [[ "$val" =~ ^(wrongOwner|drained:(none|[0-9]+(,[0-9]+)*))$ ]] ||
        setup_error "$scenario record field '$key' is not an SPSC drain result: '$val'" "record: [$rec]"
      ;;
    batch)
      [[ "$val" =~ ^(empty|closed|batch:(none|[0-9]+(,[0-9]+)*))$ ]] ||
        setup_error "$scenario record field '$key' is not a batch outcome: '$val'" "record: [$rec]"
      ;;
    phase)
      [[ "$val" =~ ^(open|closing|closed)$ ]] ||
        setup_error "$scenario record field '$key' is not a phase: '$val'" "record: [$rec]"
      ;;
    ownerready)
      [[ "$val" =~ ^(work|sealed|closed)$ ]] ||
        setup_error "$scenario record field '$key' is not an owner-ready result: '$val'" "record: [$rec]"
      ;;
    finish)
      [[ "$val" =~ ^(settled|notSealed|blocked)$ ]] ||
        setup_error "$scenario record field '$key' is not a finish outcome: '$val'" "record: [$rec]"
      ;;
    route)
      [[ "$val" =~ ^(pinned|shared|external)$ ]] ||
        setup_error "$scenario record field '$key' is not a wake route: '$val'" "record: [$rec]"
      ;;
    produceroutcome)
      [[ "$val" =~ ^(accepted|full|closed|wrongOwner|wakeFailed|cancelled)$ ]] ||
        setup_error "$scenario record field '$key' is not a producer outcome: '$val'" "record: [$rec]"
      ;;
    runoutcome)
      [[ "$val" =~ ^(ok|innerError|error)$ ]] ||
        setup_error "$scenario record field '$key' is not a run outcome: '$val'" "record: [$rec]"
      ;;
    admission)
      [[ "$val" =~ ^(accepted|refused)$ ]] ||
        setup_error "$scenario record field '$key' is not an admission result: '$val'" "record: [$rec]"
      ;;
    natlist)
      [[ "$val" =~ ^(none|[0-9]+(,[0-9]+)*)$ ]] ||
        setup_error "$scenario record field '$key' is not a natural sequence: '$val'" "record: [$rec]"
      ;;
    optnat)
      [[ "$val" =~ ^(none|some [0-9]+)$ ]] ||
        setup_error "$scenario record field '$key' is not none or some <nat>: '$val'" "record: [$rec]"
      ;;
    exitval)
      [[ "$val" =~ ^(done:[0-9]+|closed)$ ]] ||
        setup_error "$scenario record field '$key' is not an exit value: '$val'" "record: [$rec]"
      ;;
    mode)
      [[ "$val" =~ ^(scheduler|native)$ ]] ||
        setup_error "$scenario record field '$key' is not a shared mode: '$val'" "record: [$rec]"
      ;;
    *)
      setup_error "unknown schema type '$type' for field '$key'"
      ;;
  esac
}

validate_schema() {
  local rec="$1" prefix="$2" expected="$3" schema="$4" tok key type val
  require_fields_from "$rec" "$prefix" "$expected"
  for tok in $schema; do
    key="${tok%%:*}"
    type="${tok#*:}"
    val="$(field "$rec" "$key")" ||
      setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
    validate_field_type "$key" "$val" "$type" "$rec"
  done
}

assert_pairs() {
  local rec="$1" what="$2" pairs="$3" pair key want
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    key="${pair%%=*}"
    want="${pair#*=}"
    assert_field "$rec" "$key" "$want"
  done <<<"$pairs"
}

assert_yesno_bool() {
  local rec="$1" key="$2" want="$3" raw parsed
  raw="$(field "$rec" "$key")" ||
    setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  case "$raw" in
    yes) parsed=true ;;
    no) parsed=false ;;
    *) setup_error "$scenario field '$key' is not yes/no: '$raw'" "record: [$rec]" ;;
  esac
  [ "$parsed" = "$want" ] ||
    assertion_failed "$key=$raw parses to $parsed, expected $want" "record: [$rec]"
}

assert_some_nat_ne_field() {
  local rec="$1" optkey="$2" natkey="$3" what="$4" raw w n
  raw="$(field "$rec" "$optkey")" ||
    setup_error "$scenario record has no single nonempty $optkey field" "record: [$rec]"
  case "$raw" in
    "some "*) w="${raw#some }" ;;
    *) assertion_failed "$what: $optkey=$raw is not some <nat>" "record: [$rec]" ;;
  esac
  is_nat "$w" || setup_error "$scenario field '$optkey' is not some <nat>: '$raw'" "record: [$rec]"
  n="$(field "$rec" "$natkey")" ||
    setup_error "$scenario record has no single nonempty $natkey field" "record: [$rec]"
  is_nat "$n" || setup_error "$scenario field '$natkey' is not decimal: '$n'" "record: [$rec]"
  [ $((10#$w)) -ne $((10#$n)) ] ||
    assertion_failed "$what: $optkey=$raw equals $natkey=$n" "record: [$rec]"
}

check_case_list_text() {
  local raw="$1" what="$2" token i
  local -a got=()
  IFS=',' read -r -a got <<<"$raw"
  [ "${#got[@]}" -eq "${#lane_cases[@]}" ] ||
    assertion_failed "$what lists ${#got[@]} case(s), expected ${#lane_cases[@]}" "$raw"
  for ((i = 0; i < ${#lane_cases[@]}; i++)); do
    token="${got[$i]}"
    token="${token#"${token%%[![:space:]]*}"}"
    token="${token%"${token##*[![:space:]]}"}"
    [ "$token" = "${lane_cases[$i]}" ] ||
      assertion_failed "$what position $i is '$token', expected '${lane_cases[$i]}'" "$raw"
  done
}

check_controls_listing() {
  build_controls
  local variant out err rc listing_line i line
  for variant in noarg list; do
    out="$tmp/lh-list-${variant}.out"
    err="$tmp/lh-list-${variant}.err"
    rc=0
    if [ "$variant" = noarg ]; then
      invoke_controls "$out" "$err" --lane-handoff || rc=$?
    else
      invoke_controls "$out" "$err" --lane-handoff list || rc=$?
    fi
    [ "$rc" -ne 124 ] ||
      setup_error "the lane-handoff listing ($variant) did not finish before the watchdog" "$(tail -n 20 "$err")"
    require_controls_header "$out" "controls --lane-handoff ($variant)"
    [ "$rc" -eq 0 ] ||
      assertion_failed "listing ($variant) exited $rc, expected 0" "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
    local -a lines=()
    mapfile -t lines <"$out"
    local n_cases=0
    listing_line=""
    for ((i = 1; i < ${#lines[@]}; i++)); do
      line="${lines[$i]}"
      [ -n "$line" ] || continue
      if [[ "$line" == "lane-handoff cases: "* ]]; then
        n_cases=$((n_cases + 1))
        listing_line="$line"
      else
        setup_error "listing ($variant) printed an unexpected stdout line" "$line"
      fi
    done
    [ "$n_cases" -eq 1 ] ||
      assertion_failed "listing ($variant) printed $n_cases case-list line(s), expected 1" "$(cat "$out")"
    check_case_list_text "${listing_line#lane-handoff cases: }" "listing ($variant)"
  done
  printf 'lane-integration-contract|controls|listing|variants=2|ok|done=1\n'
}

check_controls_unknown() {
  build_controls
  local unknown="not-a-case" out="$tmp/lh-unknown.out" err="$tmp/lh-unknown.err" rc=0 line listed
  invoke_controls "$out" "$err" --lane-handoff "$unknown" || rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "the unknown-case control did not finish before the watchdog" "$(tail -n 20 "$err")"
  require_controls_header "$out" "controls --lane-handoff $unknown"
  [ "$rc" -eq 2 ] ||
    assertion_failed "unknown case '$unknown' exited $rc, expected 2" \
      "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
  if grep -Eq '^record:lanehandoff\||^lanehandoff\|case=' "$out"; then
    assertion_failed "unknown case '$unknown' emitted a lane-handoff record or stage line" \
      "$(grep -E '^record:lanehandoff\||^lanehandoff\|case=' "$out" | head -3)"
  fi
  line="$(grep -F "unknown case '$unknown'" "$err" | tail -1 || true)"
  [ -n "$line" ] ||
    assertion_failed "unknown case '$unknown' was not named on stderr" "$(tail -n 20 "$err")"
  case "$line" in
    *"; cases: "*) ;;
    *) assertion_failed "unknown-case stderr did not list the cases" "$line" ;;
  esac
  listed="${line#*"; cases: "}"
  check_case_list_text "$listed" "unknown-case stderr case list"
  printf 'lane-integration-contract|controls|unknown-case|exit=2|ok|done=1\n'
}

readonly pk1_schema="case:tok capacity:nat cycles:nat zeroCapacityRefused:yesno zeroCapacityNamesCapacity:yesno doubleAttachRefused:yesno doubleAttachKind:tok doubleAttachNamesAttach:yesno maxConcurrentSteps:nat stepInputs:natlist stepValues:natlist stepTids:natlist ownerTid:nat allStepTidsOwner:yesno offerTid:nat offerOffLane:yesno tryFull:tok parkedOffer:tok parkedOfferResumedAfterRoom:yesno ticketValues:natlist ticketsMatch:yesno ticketRepeat:nat ticketRepeatSame:yesno exit:exitval exitAgain:exitval exitSame:yesno"

check_pk1_record() {
  local rec="$1"
  validate_schema "$rec" "record:parkedlane|" "$(schema_fields "$pk1_schema")" "$pk1_schema"
  assert_field "$rec" case PK1
  assert_field "$rec" capacity 2
  assert_field "$rec" cycles 4
  assert_yesno_bool "$rec" zeroCapacityRefused true
  assert_yesno_bool "$rec" zeroCapacityNamesCapacity true
  assert_yesno_bool "$rec" doubleAttachRefused true
  assert_yesno_bool "$rec" doubleAttachNamesAttach true
  assert_field "$rec" maxConcurrentSteps 1
  assert_yesno_bool "$rec" allStepTidsOwner true
  assert_yesno_bool "$rec" offerOffLane true
  assert_yesno_bool "$rec" parkedOfferResumedAfterRoom true
  assert_yesno_bool "$rec" ticketsMatch true
  assert_yesno_bool "$rec" ticketRepeatSame true
  assert_yesno_bool "$rec" exitSame true
  printf 'lane-integration-contract|PK1|ok|capacity=%s|cycles=%s|maxConcurrentSteps=%s|exitSame=%s|done=1\n' \
    "$(field "$rec" capacity)" "$(field "$rec" cycles)" \
    "$(field "$rec" maxConcurrentSteps)" "$(field "$rec" exitSame)"
}

check_controls_pk1() {
  build_controls
  local out="$tmp/lh-pk1.out" err="$tmp/lh-pk1.err" rc=0 record_count=0 record_line="" record_idx=-1 i line
  invoke_controls "$out" "$err" --parked-lane PK1 || rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "controls --parked-lane PK1 did not finish before the watchdog" "$(tail -n 20 "$err")"
  require_controls_header "$out" "controls --parked-lane PK1"
  [ "$rc" -eq 0 ] ||
    assertion_failed "controls --parked-lane PK1 exited $rc, expected 0" \
      "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
  if grep -q '^record:lanehandoff|' "$out"; then
    assertion_failed "controls --parked-lane PK1 emitted a lane-handoff record" \
      "$(grep '^record:lanehandoff|' "$out" | head -1)"
  fi
  local -a lines=()
  mapfile -t lines <"$out"
  for ((i = 1; i < ${#lines[@]}; i++)); do
    line="${lines[$i]}"
    [ -n "$line" ] || continue
    if [[ "$line" == "parkedlane|case=PK1|stage="* ]]; then
      local rest="${line#"parkedlane|case=PK1|stage="}"
      [ -n "$rest" ] && [ "${rest//[^|]/}" = "" ] ||
        setup_error "malformed parked-lane stage marker" "$line"
      continue
    fi
    if [[ "$line" == "record:parkedlane|"* ]]; then
      record_count=$((record_count + 1))
      record_line="$line"
      record_idx=$i
      continue
    fi
    setup_error "controls --parked-lane PK1 printed an unexpected stdout line" "$line"
  done
  [ "$record_count" -eq 1 ] ||
    setup_error "controls --parked-lane PK1 printed $record_count record:parkedlane line(s), expected 1" "$(cat "$out")"
  [ "$record_idx" -eq $((${#lines[@]} - 1)) ] ||
    setup_error "controls --parked-lane PK1 record is not the final stdout line" "$(cat "$out")"
  check_pk1_record "$record_line"
}

fetch_lane_case() {
  local case_name="$1" schema="$2" out err rc=0
  build_controls
  out="$tmp/lh-case-$case_name.out"
  err="$tmp/lh-case-$case_name.err"
  invoke_controls "$out" "$err" --lane-handoff "$case_name" || rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "$case_name controls did not finish before the watchdog" "$(tail -n 20 "$err")"
  require_controls_header "$out" "controls --lane-handoff $case_name"
  if [ "$rc" -eq 2 ]; then
    setup_error "controls --lane-handoff $case_name reported a setup error (exit 2)" \
      "$(grep -E 'setupError=|unknown case' "$out" "$err" | tail -4 || true)" \
      "$(tail -n 10 "$err")"
  fi
  if [ "$rc" -eq 1 ]; then
    local fail_lines
    fail_lines="$(grep -E "^lanehandoff\|case=$case_name\|assertionFailed=" "$out" "$err" | head -4 || true)"
    assertion_failed "controls --lane-handoff $case_name reported an assertion failure (exit 1)" \
      "$fail_lines" "$(tail -n 10 "$err")"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "controls --lane-handoff $case_name exited $rc" "$(tail -n 10 "$out")" "$(tail -n 10 "$err")"
  local -a lines=()
  mapfile -t lines <"$out"
  local prefix="lanehandoff|case=${case_name}|stage="
  local stage_count=0 record_count=0 record_line="" record_idx=-1 i line rest
  for ((i = 1; i < ${#lines[@]}; i++)); do
    line="${lines[$i]}"
    [ -n "$line" ] || continue
    if [[ "$line" == "$prefix"* ]]; then
      rest="${line#"$prefix"}"
      [ -n "$rest" ] && [ "${rest//[^|]/}" = "" ] ||
        setup_error "malformed stage marker in $case_name" "$line"
      stage_count=$((stage_count + 1))
      continue
    fi
    if [[ "$line" == "record:lanehandoff|"* ]]; then
      record_count=$((record_count + 1))
      record_line="$line"
      record_idx=$i
      continue
    fi
    setup_error "controls --lane-handoff $case_name printed an unexpected stdout line" "$line"
  done
  [ "$record_count" -eq 1 ] ||
    setup_error "$case_name printed $record_count record:lanehandoff line(s), expected 1" "$(cat "$out")"
  [ "$record_idx" -eq $((${#lines[@]} - 1)) ] ||
    setup_error "$case_name record is not the final stdout line" "$(cat "$out")"
  validate_schema "$record_line" "record:lanehandoff|" "case $(schema_fields "$schema") done" "$schema"
  assert_field "$record_line" case "$case_name"
  assert_field "$record_line" done 1
  [ "$stage_count" -ge 1 ] ||
    assertion_failed "$case_name printed no stage marker" "$(cat "$out")"
  lane_rec="$record_line"
}

readonly spsc_ownership_schema="zeroCapacityError:errkind nonPow2CapacityError:errkind ownAttach:spscattach duplicateProducer:spscattach consumerAttach:spscattach duplicateConsumer:spscattach wrongOffer:offer queuedAfterWrongOffer:nat goodOffer:offer wrongClose:cut phaseAfterWrongClose:phase wrongCancel:cut cancelledAfterWrongCancel:bool wrongTake:spsctake goodTake:take queuedAfterGoodTake:nat wrongArm:spscarm wrongDrainWake:wakedrain wrongDeliver:dispatch wrongDrain:spscdrain wakeFailedRing:bool closedRingClose:cut closedAttach:spscattach wakeFailedClosedRing:bool"
readonly spsc_fifo_schema="offers:offerlist fullOffer:offer queuedFull:nat take1:take offerAfterTake:offer takeRest:takelist takeEmpty:take queuedAfter:nat cap1FullOffer:offer cap1Take1:take cap1OfferAfterTake:offer cap1Take2:take cap1TakeEmpty:take drainOpen:spscdrain drainOpenSecond:spscdrain drainPhase:phase"
readonly spsc_arm_schema="armEmpty1:spscarm armEmpty2:spscarm drainEmpty:wakedrain offerArm:offer armWithWork:spscarm disp1:dispatch disp1OwnerCount:nat disp1FallbackCount:nat disp1Fired:nat drainAfter1:wakedrain take1:take arm2:spscarm offer2:offer drain2:wakedrain drain2again:wakedrain take2:take arm3:spscarm offer3:offer dispRefused:dispatch refusedOwnerCount:nat refusedFallbackCount:nat take3:take arm4:spscarm offer4:offer dispNoOwner:dispatch noOwnerOwnerCount:nat noOwnerFallbackCount:nat take4:take arm5:spscarm offer5:offer dispWrongOwner:dispatch dispRightAfterWrong:dispatch wrongOwnerCount:nat wrongFallbackCount:nat wrongFired:nat take5:take offer6:offer armVisible:spscarm take6:take queuedAfter:nat wakeFailed:bool"
readonly spsc_close_schema="wrongClose:cut close1:cut close2:cut phaseClosing:phase offerClosed:offer queuedBeforeDrain:nat drainClosed:spscdrain phaseAfterDrain:phase takeAfterDrain:spsctake armAfterDrain:spscarm wakeFailedClose:bool wrongCancel:cut cancel1:cut cancelledFlag:bool cancel2:cut offerAfterCancel:offer phaseCancelClosing:phase drainCancelled:spscdrain phaseCancelAfterDrain:phase takeAfterCancel:spsctake cancelledAfter:bool wakeFailedCancel:bool closedAttach:spscattach arm4:spscarm closeArmed:cut wakeAfterArmedClose:wakedrain armAfterArmedClose:spscarm takeAfterArmedClose:spsctake wakeFailedArmed:bool"
readonly mpsc_attach_schema="invalidDataCapacity:errkind invalidControlCapacity:errkind invalidHugeCapacity:errkind sharedTargetAttach:errkind sharedNamesOwnerRoute:bool sharedNamesNoFallback:bool validAttach:errkind duplicateAttach:errkind duplicateNamesDuplicate:bool duplicateNamesAlreadyAttached:bool offerAfterAttach:offer dataCountAfterOffer:nat ownerArmed:bool ownerWakeRefused:nat"
readonly mpsc_fifo_schema="dataOffers:offerlist controlOffers:offerlist dataCountFull:nat controlCountFull:nat firstBatch:batch inFlightAfterTake:nat settleAfterTake:nat offerAfterTake:offer restBatch:batch emptyBatch:batch zeroBatch:batch zeroDataCount:nat zeroThenBatch:batch zeroInFlightAfter:nat controlTake1:take controlTake2:take controlTake3:take dataCountAfter:nat controlCountAfter:nat inFlightAfter:nat dataWaiters:nat controlWaiters:nat multiProducerOffersA:offerlist multiProducerOffersB:offerlist multiProducerA:natlist multiProducerB:natlist multiProducerCount:nat"
readonly mpsc_park_schema="cancelParked:nat cancelOutcome:produceroutcome cancelWaitersAfter:nat cancelDataCount:nat cancelDrained:natlist cancelInFlightAfter:nat wakeParked:nat wakeFirstBatch:batch wakeOutcome:produceroutcome wakeWaitersAfter:nat wakeDrained:natlist wakeInFlightAfter:nat controlCancelParked:nat controlCancelOutcome:produceroutcome controlCancelWaitersAfter:nat controlCancelTake1:take controlCancelTake2:take controlCancelDataAccepted:offer controlCancelDataFull:offer controlCancelDataDrained:batch controlWakeParked:nat controlWakeTake1:take controlWakeOutcome:produceroutcome controlWakeWaitersAfter:nat controlWakeTake2:take destroyParked:nat destroyOutcome:produceroutcome destroyWaitersAfter:nat destroyLateOffer:offer destroyDataCount:nat destroyInFlight:nat destroySecondDataCount:nat destroySecondInFlight:nat destroyBatch:batch"
readonly mpsc_priority_schema="dueEqual:bool dueBefore:bool capDataFull:offer capControlAccept1:offer capControlAccept2:offer capControlFull:offer capDataCount:nat capControlCount:nat turn1Control:natlist turn1Data:natlist turn1Keepalive:bool turn1Phase:phase turn1RemainingControl:nat turn1RemainingData:nat turn2Control:natlist turn2Data:natlist turn2Keepalive:bool turn2RemainingControl:nat turn2RemainingData:nat flood1Control:natlist flood1Data:natlist flood1RemainingControl:nat flood1RemainingData:nat flood2Control:natlist flood2Data:natlist flood2RemainingControl:nat flood2RemainingData:nat keepaliveFullKeepalive:bool keepaliveFullControl:natlist keepaliveFullData:natlist keepaliveFullCountAfter:nat keepaliveFullOffer:offer keepaliveDrainControl:natlist keepaliveDrainKeepalive:bool inFlightFinal:nat"
readonly mpsc_seal_schema="phase0:phase settled0:bool finish0:finish dataOffer1:offer controlOffer1:offer dataOfferSealed:offer controlOfferOpen:offer phaseAfterSealData:phase finishBeforeControlSeal:finish settledBeforeControlSeal:bool dataBatch:batch inflightData:nat settledAfterData:bool controlOfferSealed:offer phaseAfterSealControl:phase controlCountBeforeDrain:nat settledBeforeDrain:bool finishBlocked:finish controlTake1:take inflightControl1:nat controlTake2:take inflightControl2:nat settledFinal:bool finishFinal:finish phaseFinal:phase finishAgain:finish takeDataClosed:take takeControlClosed:take dataCountFinal:nat controlCountFinal:nat inflightFinal:nat destroyPhase:phase destroyDataCount:nat destroyControlCount:nat destroyDataOffer:offer destroyControlOffer:offer destroyTakeData:take destroyTakeControl:take destroySecondDataCount:nat destroySecondControlCount:nat"
readonly adapter_pinned_schema="ownAttach:attach wrongOwnerRefusal:attach duplicateAttach:attach routeKind:route ownerWorker?:optnat matchOwn:bool matchOtherWorker:bool matchOtherExecutor:bool isClosedBefore:bool isClosedAfter:bool postClosePush:admission postCloseItemDelta:nat fallbackItemDelta:nat reattach:attach reattachRoute:route reattachOwner:optnat reattachMatch:bool reg2ClosedBefore:bool staleAttach:attach reg2Push:admission reg2PushItemDelta:nat preOffer:offer preArmedBefore:bool prePreTid:nat prePostTid:nat producerTid:nat preAwait:ownerready drainedPre:natlist preSettleCount:nat preInFlightAfter:nat preDataAfter:nat preWakeRefused:nat preRun:runoutcome armArmedObserved:bool armArmedObserved2:bool armOffer1:offer armOffer2:offer armPreTid:nat armPostTid:nat armAwait:ownerready drainedArm:natlist armSettleCount:nat armInFlightAfter:nat armDataAfter:nat armWakeRefused:nat armArmedAfter:bool arm2PreTid:nat arm2PostTid:nat arm2Await:ownerready drainedArm2:natlist arm2SettleCount:nat arm2InFlightAfter:nat arm2DataAfter:nat arm2WakeRefused:nat arm2ArmedAfter:bool armRun:runoutcome refArmedObserved:bool refOffer:offer refusedBefore:nat refusedCount:nat refPreTid:nat refPostTid:nat refAwait:ownerready stopAttach:attach stopPush:admission stopPushItemDelta:nat reg2ClosedAfterClose:bool routeA:runoutcome routeB:runoutcome reg2PushSeen:bool reg2PushItemFinal:nat postCloseItemFinal:nat fallbackItemFinal:nat stopPushItemFinal:nat"
readonly adapter_shared_schema="mode:mode handleWorker:nat invalidWorkerError:errkind ownAttach:attach routeKind:route ownerWorker?:optnat matchOwn:bool matchOtherWorker:bool matchDecoy:bool duplicateAttach:attach reg1Closed:bool reattach:attach reg2ClosedBefore:bool staleAttach:attach ownerTid:nat worker1Tid:optnat decoyTid:nat sigPollBefore:nat sigPollAfter:nat sigParked:nat sigParkCount:nat sigReadyTid:nat preOffer:offer preArmedBefore:bool prePreTid:nat prePostTid:nat preAwait:ownerready drainedPre:natlist preSettleCount:nat preInFlightAfter:nat preDataAfter:nat preWakeRefused:nat producerTid:nat armArmedObserved:bool armArmedObserved2:bool armOffer1:offer armOffer2:offer armPreTid:nat armPostTid:nat armAwait:ownerready drainedArm:natlist armSettleCount:nat armInFlightAfter:nat armDataAfter:nat armWakeRefused:nat armArmedAfter:bool arm2PreTid:nat arm2PostTid:nat arm2Await:ownerready drainedArm2:natlist arm2SettleCount:nat arm2InFlightAfter:nat arm2DataAfter:nat arm2WakeRefused:nat arm2ArmedAfter:bool parkedBefore:nat parkedAfter:nat parkCountBefore:nat parkCountAfter:nat unparkCountBefore:nat unparkCountAfter:nat parkDelta:nat unparkDelta:nat pollCountBefore:nat pollCountAfter:nat pollDelta:nat wakeCallsBefore:nat wakeCallsAfter:nat wakeCallsDelta:nat closePush:admission closePushItemDelta:nat closePushWakeDelta:nat fallbackItemDelta:nat reattachRoute:route reattachOwner:optnat reattachMatch:bool reattachStale:attach drainOffer:offer drainAwait:ownerready drainPostTid:nat drainDrained:natlist drainInFlightAfter:nat stopAttach:attach stopPush:admission stopPushItemDelta:nat stopPushWakeDelta:nat stopRegClosed:bool"
readonly adapter_external_schema="mainTid:nat extTid:nat extTid2:nat extThreadDistinct:bool probeSameThread:bool attach1:attach routeKind:route ownerWorker?:optnat matchDecoy0:bool matchDecoy1:bool duplicateAttach:attach reg1Closed:bool staleAttach:attach regMainClosedBefore:bool preOffer:offer preArmedBefore:bool prePreTid:nat prePostTid:nat preAwait:ownerready drainedPre:natlist preSettleCount:nat preInFlightAfter:nat preDataAfter:nat preWakeRefused:nat armArmedBefore:bool armArmedBefore2:bool armOffer1:offer armOffer2:offer producerTid:nat armPreTid:nat armPostTid:nat armAwait:ownerready drainedArm:natlist armSettleCount:nat armInFlightAfter:nat armDataAfter:nat armWakeRefused:nat armOwnerArmedAfter:bool arm2PreTid:nat arm2PostTid:nat arm2Await:ownerready drainedArm2:natlist arm2SettleCount:nat arm2InFlightAfter:nat arm2DataAfter:nat arm2WakeRefused:nat arm2ArmedAfter:bool spscArm1:spscarm spscOffer1:offer spscDeliver1:dispatch spscPumpRan:bool spscPumpTid:nat spscDelivererTid:nat spscPumpTaken:optnat spscQueuedAfter:nat regMainClosedAfter:bool spscArm2:spscarm spscOffer2:offer spscDeliver2:dispatch spscPump2ItemDelta:nat refOffer:offer refWakeRefusedBefore:nat refWakeRefusedCount:nat refOwnerResumed:nat refOwnerPending:nat postStopSpawn:errkind postStopAttach:attach stopPush:admission stopPushItemDelta:nat stopRegClosed:bool"

check_case_spsc_ownership() {
  fetch_lane_case spsc-ownership "$spsc_ownership_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "spsc-ownership" 'zeroCapacityError=userError
nonPow2CapacityError=userError
ownAttach=attached
duplicateProducer=alreadyAttached
consumerAttach=attached
duplicateConsumer=alreadyAttached
wrongOffer=wrongOwner
queuedAfterWrongOffer=0
goodOffer=accepted
wrongClose=wrongOwner
phaseAfterWrongClose=open
wrongCancel=wrongOwner
cancelledAfterWrongCancel=false
wrongTake=wrongOwner
goodTake=item:1
queuedAfterGoodTake=0
wrongArm=wrongOwner
wrongDrainWake=wrongOwner
wrongDeliver=wrongOwner
wrongDrain=wrongOwner
wakeFailedRing=false
closedRingClose=cut
closedAttach=closed
wakeFailedClosedRing=false'
  printf 'lane-integration-contract|LI4|case=spsc-ownership|ok|done=1\n'
}

check_case_spsc_fifo() {
  fetch_lane_case spsc-fifo-backpressure "$spsc_fifo_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "spsc-fifo-backpressure" 'offers=accepted,accepted,accepted,accepted
fullOffer=full
queuedFull=4
take1=item:1
offerAfterTake=accepted
takeRest=item:2,item:3,item:4,item:5
takeEmpty=empty
queuedAfter=0
cap1FullOffer=full
cap1Take1=item:10
cap1OfferAfterTake=accepted
cap1Take2=item:11
cap1TakeEmpty=empty
drainOpen=drained:7,8,9
drainOpenSecond=drained:none
drainPhase=open'
  printf 'lane-integration-contract|LI4|case=spsc-fifo-backpressure|ok|done=1\n'
}

check_case_spsc_arm_wake() {
  fetch_lane_case spsc-arm-wake "$spsc_arm_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "spsc-arm-wake" 'armEmpty1=armed
armEmpty2=armed
drainEmpty=noWake
offerArm=accepted
armWithWork=drain
disp1=ownerAccepted
disp1OwnerCount=1
disp1FallbackCount=0
disp1Fired=101
drainAfter1=noWake
take1=item:31
arm2=armed
offer2=accepted
drain2=woke
drain2again=noWake
take2=item:32
arm3=armed
offer3=accepted
dispRefused=ownerRefused
refusedOwnerCount=1
refusedFallbackCount=0
take3=item:33
arm4=armed
offer4=accepted
dispNoOwner=noOwnerRoute
noOwnerOwnerCount=0
noOwnerFallbackCount=0
take4=item:34
arm5=armed
offer5=accepted
dispWrongOwner=wrongOwner
dispRightAfterWrong=ownerAccepted
wrongOwnerCount=1
wrongFallbackCount=0
wrongFired=502
take5=item:35
offer6=accepted
armVisible=drain
take6=item:36
queuedAfter=0
wakeFailed=false'
  printf 'lane-integration-contract|LI4|case=spsc-arm-wake|ok|done=1\n'
}

check_case_spsc_close_cancel() {
  fetch_lane_case spsc-close-cancel "$spsc_close_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "spsc-close-cancel" 'wrongClose=wrongOwner
close1=cut
close2=alreadyCut
phaseClosing=closing
offerClosed=closed
queuedBeforeDrain=2
drainClosed=drained:1,2
phaseAfterDrain=closed
takeAfterDrain=closed
armAfterDrain=closed
wakeFailedClose=false
wrongCancel=wrongOwner
cancel1=cut
cancelledFlag=true
cancel2=alreadyCut
offerAfterCancel=closed
phaseCancelClosing=closing
drainCancelled=drained:10,20
phaseCancelAfterDrain=closed
takeAfterCancel=closed
cancelledAfter=true
wakeFailedCancel=false
closedAttach=closed
arm4=armed
closeArmed=cut
wakeAfterArmedClose=woke
armAfterArmedClose=closed
takeAfterArmedClose=closed
wakeFailedArmed=false'
  printf 'lane-integration-contract|LI4|case=spsc-close-cancel|ok|done=1\n'
}

check_adapter_external_li4() {
  fetch_lane_case adapter-external "$adapter_external_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "adapter-external SPSC" 'spscArm1=armed
spscOffer1=accepted
spscDeliver1=ownerAccepted
spscPumpRan=true
spscPumpTaken=some 301
spscQueuedAfter=0
spscArm2=armed
spscOffer2=accepted
spscDeliver2=ownerRefused
spscPump2ItemDelta=0
regMainClosedAfter=true
extThreadDistinct=true
probeSameThread=true'
  assert_eq_fields "$rec" extTid extTid2 "external tid across spawns"
  assert_eq_fields "$rec" spscPumpTid extTid "pump tid / external tid"
  assert_eq_fields "$rec" spscDelivererTid mainTid "deliverer tid / main tid"
  assert_ne_fields "$rec" spscPumpTid spscDelivererTid "pump tid / deliverer tid"
  assert_ne_fields "$rec" mainTid extTid "main tid / external tid"
  printf 'lane-integration-contract|LI4|case=adapter-external|section=spsc|ok|mainTid=%s|extTid=%s|spscDeliver1=%s|spscDeliver2=%s|done=1\n' \
    "$(field "$rec" mainTid)" "$(field "$rec" extTid)" \
    "$(field "$rec" spscDeliver1)" "$(field "$rec" spscDeliver2)"
}

check_case_mpsc_attach_owner() {
  fetch_lane_case mpsc-attach-owner "$mpsc_attach_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "mpsc-attach-owner" 'invalidDataCapacity=userError
invalidControlCapacity=userError
invalidHugeCapacity=userError
sharedTargetAttach=userError
sharedNamesOwnerRoute=true
sharedNamesNoFallback=true
validAttach=ok
duplicateAttach=userError
duplicateNamesDuplicate=true
duplicateNamesAlreadyAttached=true
offerAfterAttach=accepted
dataCountAfterOffer=1
ownerArmed=false
ownerWakeRefused=0'
  printf 'lane-integration-contract|LI5|case=mpsc-attach-owner|ok|done=1\n'
}

check_case_mpsc_fifo() {
  fetch_lane_case mpsc-fifo-backpressure "$mpsc_fifo_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "mpsc-fifo-backpressure" 'dataOffers=accepted,accepted,full
controlOffers=accepted,accepted,full
dataCountFull=2
controlCountFull=2
firstBatch=batch:10
inFlightAfterTake=1
settleAfterTake=0
offerAfterTake=accepted
restBatch=batch:11,12
emptyBatch=empty
zeroBatch=empty
zeroDataCount=1
zeroThenBatch=batch:77
zeroInFlightAfter=0
controlTake1=item:100
controlTake2=item:101
controlTake3=empty
dataCountAfter=0
controlCountAfter=0
inFlightAfter=0
dataWaiters=0
controlWaiters=0
multiProducerOffersA=accepted,accepted,accepted
multiProducerOffersB=accepted,accepted,accepted
multiProducerA=101,102,103
multiProducerB=201,202,203
multiProducerCount=6'
  printf 'lane-integration-contract|LI5|case=mpsc-fifo-backpressure|ok|done=1\n'
}

check_case_mpsc_park_cancel() {
  fetch_lane_case mpsc-producer-park-cancel "$mpsc_park_schema"
  local rec="$lane_rec"
  assert_gt_fields "$rec" cancelParked 0 "cancel-parked premise"
  assert_gt_fields "$rec" wakeParked 0 "wake-parked premise"
  assert_gt_fields "$rec" controlCancelParked 0 "control-cancel-parked premise"
  assert_gt_fields "$rec" controlWakeParked 0 "control-wake-parked premise"
  assert_gt_fields "$rec" destroyParked 0 "destroy-parked premise"
  assert_pairs "$rec" "mpsc-producer-park-cancel" 'cancelOutcome=cancelled
cancelWaitersAfter=0
cancelDataCount=2
cancelDrained=10,20
cancelInFlightAfter=0
wakeFirstBatch=batch:40
wakeOutcome=accepted
wakeWaitersAfter=0
wakeDrained=50,60
wakeInFlightAfter=0
controlCancelOutcome=cancelled
controlCancelWaitersAfter=0
controlCancelTake1=item:100
controlCancelTake2=empty
controlCancelDataAccepted=accepted
controlCancelDataFull=full
controlCancelDataDrained=batch:10
controlWakeTake1=item:300
controlWakeOutcome=accepted
controlWakeWaitersAfter=0
controlWakeTake2=item:400
destroyOutcome=closed
destroyWaitersAfter=0
destroyLateOffer=closed
destroyDataCount=0
destroyInFlight=0
destroySecondDataCount=0
destroySecondInFlight=0
destroyBatch=closed'
  printf 'lane-integration-contract|LI5|case=mpsc-producer-park-cancel|ok|cancelParked=%s|wakeParked=%s|controlCancelParked=%s|controlWakeParked=%s|destroyParked=%s|done=1\n' \
    "$(field "$rec" cancelParked)" "$(field "$rec" wakeParked)" \
    "$(field "$rec" controlCancelParked)" "$(field "$rec" controlWakeParked)" \
    "$(field "$rec" destroyParked)"
}

check_case_mpsc_control_priority() {
  fetch_lane_case mpsc-control-priority "$mpsc_priority_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "mpsc-control-priority" 'dueEqual=true
dueBefore=false
capDataFull=full
capControlAccept1=accepted
capControlAccept2=accepted
capControlFull=full
capDataCount=2
capControlCount=2
turn1Control=100,101
turn1Data=10,11
turn1Keepalive=true
turn1Phase=open
turn1RemainingControl=2
turn1RemainingData=2
turn2Control=102,103
turn2Data=12,13
turn2Keepalive=false
turn2RemainingControl=0
turn2RemainingData=0
flood1Control=201,202
flood1Data=21,22
flood1RemainingControl=2
flood1RemainingData=2
flood2Control=203,204
flood2Data=23,24
flood2RemainingControl=0
flood2RemainingData=0
keepaliveFullKeepalive=true
keepaliveFullControl=none
keepaliveFullData=none
keepaliveFullCountAfter=2
keepaliveFullOffer=full
keepaliveDrainControl=301,302
keepaliveDrainKeepalive=false
inFlightFinal=0'
  printf 'lane-integration-contract|LI5|case=mpsc-control-priority|ok|done=1\n'
}

check_case_mpsc_seal_finish_drain() {
  fetch_lane_case mpsc-seal-finish-drain "$mpsc_seal_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "mpsc-seal-finish-drain" 'phase0=open
settled0=false
finish0=notSealed
dataOffer1=accepted
controlOffer1=accepted
dataOfferSealed=closed
controlOfferOpen=accepted
phaseAfterSealData=closing
finishBeforeControlSeal=notSealed
settledBeforeControlSeal=false
dataBatch=batch:10
inflightData=1
settledAfterData=false
controlOfferSealed=closed
phaseAfterSealControl=closing
controlCountBeforeDrain=2
settledBeforeDrain=false
finishBlocked=blocked
controlTake1=item:100
inflightControl1=1
controlTake2=item:101
inflightControl2=1
settledFinal=true
finishFinal=settled
phaseFinal=closed
finishAgain=settled
takeDataClosed=closed
takeControlClosed=closed
dataCountFinal=0
controlCountFinal=0
inflightFinal=0
destroyPhase=closed
destroyDataCount=0
destroyControlCount=0
destroyDataOffer=closed
destroyControlOffer=closed
destroyTakeData=closed
destroyTakeControl=closed
destroySecondDataCount=0
destroySecondControlCount=0'
  printf 'lane-integration-contract|LI5|case=mpsc-seal-finish-drain|ok|done=1\n'
}

check_case_adapter_pinned() {
  fetch_lane_case adapter-pinned "$adapter_pinned_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "adapter-pinned" 'ownAttach=attached
wrongOwnerRefusal=refused:wrongOwner
duplicateAttach=refused:alreadyAttached
routeKind=pinned
ownerWorker?=some 0
matchOwn=true
matchOtherWorker=false
matchOtherExecutor=false
isClosedBefore=false
isClosedAfter=true
postClosePush=refused
postCloseItemDelta=0
fallbackItemDelta=0
reattach=attached
reattachRoute=pinned
reattachOwner=some 0
reattachMatch=true
reg2ClosedBefore=false
staleAttach=refused:alreadyAttached
reg2Push=accepted
reg2PushItemDelta=0
preOffer=accepted
preArmedBefore=false
preAwait=work
drainedPre=101
preSettleCount=1
preInFlightAfter=0
preDataAfter=0
preWakeRefused=0
preRun=ok
armArmedObserved=true
armArmedObserved2=true
armOffer1=accepted
armOffer2=accepted
armAwait=work
drainedArm=201
armSettleCount=1
armInFlightAfter=0
armDataAfter=0
armWakeRefused=0
armArmedAfter=false
arm2Await=work
drainedArm2=202
arm2SettleCount=1
arm2InFlightAfter=0
arm2DataAfter=0
arm2WakeRefused=0
arm2ArmedAfter=false
armRun=ok
refArmedObserved=true
refOffer=accepted
refusedBefore=0
refusedCount=1
refAwait=closed
stopAttach=refused:stopped
stopPush=refused
stopPushItemDelta=0
reg2ClosedAfterClose=true
routeA=ok
routeB=ok
reg2PushSeen=true
reg2PushItemFinal=1
postCloseItemFinal=0
fallbackItemFinal=0
stopPushItemFinal=0'
  assert_eq_fields "$rec" prePreTid prePostTid "pre pre/post tid"
  assert_eq_fields "$rec" armPreTid armPostTid "arm pre/post tid"
  assert_eq_fields "$rec" armPreTid prePreTid "arm pre tid / pre pre tid"
  assert_eq_fields "$rec" arm2PreTid arm2PostTid "arm2 pre/post tid"
  assert_eq_fields "$rec" arm2PreTid prePreTid "arm2 pre tid / pre pre tid"
  assert_eq_fields "$rec" refPreTid refPostTid "ref pre/post tid"
  assert_eq_fields "$rec" refPreTid prePreTid "ref pre tid / pre pre tid"
  assert_ne_fields "$rec" producerTid prePreTid "producer tid / owner pre tid"
  printf 'lane-integration-contract|LI5|case=adapter-pinned|ok|prePreTid=%s|producerTid=%s|refusedCount=%s|done=1\n' \
    "$(field "$rec" prePreTid)" "$(field "$rec" producerTid)" "$(field "$rec" refusedCount)"
}

check_case_adapter_shared() {
  local case_name="$1" mode="$2"
  fetch_lane_case "$case_name" "$adapter_shared_schema"
  local rec="$lane_rec"
  assert_field "$rec" mode "$mode"
  assert_pairs "$rec" "$case_name common" 'handleWorker=0
invalidWorkerError=userError
ownAttach=attached
routeKind=shared
ownerWorker?=some 0
matchOwn=true
matchOtherWorker=false
matchDecoy=false
duplicateAttach=refused:alreadyAttached
reg1Closed=true
reattach=attached
reg2ClosedBefore=false
staleAttach=refused:alreadyAttached
preOffer=accepted
preArmedBefore=false
preAwait=work
drainedPre=101
preSettleCount=1
preInFlightAfter=0
preDataAfter=0
preWakeRefused=0
armArmedObserved=true
armArmedObserved2=true
armOffer1=accepted
armOffer2=accepted
armAwait=work
drainedArm=201
armSettleCount=1
armInFlightAfter=0
armDataAfter=0
armWakeRefused=0
armArmedAfter=false
arm2Await=work
drainedArm2=202
arm2SettleCount=1
arm2InFlightAfter=0
arm2DataAfter=0
arm2WakeRefused=0
arm2ArmedAfter=false
closePush=refused
closePushItemDelta=0
closePushWakeDelta=0
fallbackItemDelta=0
reattachRoute=shared
reattachOwner=some 0
reattachMatch=true
reattachStale=refused:alreadyAttached
drainOffer=accepted
drainAwait=work
drainDrained=501
drainInFlightAfter=0
stopAttach=refused:stopped
stopPush=refused
stopPushItemDelta=0
stopPushWakeDelta=0
stopRegClosed=false'
  assert_eq_fields "$rec" prePreTid ownerTid "pre pre tid / owner tid"
  assert_eq_fields "$rec" prePostTid ownerTid "pre post tid / owner tid"
  assert_eq_fields "$rec" prePostTid prePreTid "pre post tid / pre pre tid"
  assert_eq_fields "$rec" armPreTid ownerTid "arm pre tid / owner tid"
  assert_eq_fields "$rec" armPostTid ownerTid "arm post tid / owner tid"
  assert_eq_fields "$rec" armPreTid armPostTid "arm pre/post tid"
  assert_eq_fields "$rec" arm2PreTid ownerTid "arm2 pre tid / owner tid"
  assert_eq_fields "$rec" arm2PostTid ownerTid "arm2 post tid / owner tid"
  assert_eq_fields "$rec" arm2PreTid arm2PostTid "arm2 pre/post tid"
  assert_ne_fields "$rec" producerTid ownerTid "producer tid / owner tid"
  assert_eq_fields "$rec" drainPostTid ownerTid "drain resume tid / owner tid"
  assert_diff_fields "$rec" wakeCallsAfter wakeCallsBefore wakeCallsDelta "accepted push wake calls"
  assert_gt_fields "$rec" wakeCallsAfter wakeCallsBefore "accepted push wake callback delta"
  assert_gt_fields "$rec" wakeCallsDelta 0 "accepted push wake delta"
  if [ "$mode" = scheduler ]; then
    assert_some_nat_ne_field "$rec" worker1Tid ownerTid "scheduler worker1Tid / owner tid"
    assert_some_nat_ne_field "$rec" worker1Tid decoyTid "scheduler worker1Tid / decoy tid"
    assert_ne_fields "$rec" ownerTid decoyTid "scheduler owner tid / decoy tid"
    assert_gt_fields "$rec" parkedBefore 0 "scheduler parked boundary"
    assert_ge_fields "$rec" parkedAfter 1 "scheduler idle-after-wake observation"
    assert_gt_fields "$rec" parkDelta 0 "scheduler park delta"
    assert_gt_fields "$rec" unparkDelta 0 "scheduler unpark delta"
    assert_diff_fields "$rec" parkCountAfter parkCountBefore parkDelta "scheduler park delta"
    assert_diff_fields "$rec" unparkCountAfter unparkCountBefore unparkDelta "scheduler unpark delta"
    assert_diff_fields "$rec" pollCountAfter pollCountBefore pollDelta "scheduler poll delta"
    assert_field "$rec" pollDelta 0
  else
    assert_field "$rec" worker1Tid none
    assert_field "$rec" sigParked 0
    assert_field "$rec" sigParkCount 0
    assert_eq_fields "$rec" sigReadyTid ownerTid "native signal ready tid / owner tid"
    assert_min_diff_fields "$rec" sigPollAfter sigPollBefore 2 "native signal observed poll delta"
    assert_field "$rec" parkedBefore 0
    assert_field "$rec" parkedAfter 0
    assert_field "$rec" parkDelta 0
    assert_field "$rec" unparkDelta 0
    assert_diff_fields "$rec" parkCountAfter parkCountBefore parkDelta "native park delta"
    assert_diff_fields "$rec" unparkCountAfter unparkCountBefore unparkDelta "native unpark delta"
    assert_gt_fields "$rec" pollCountAfter pollCountBefore "native push poll delta"
    assert_diff_fields "$rec" pollCountAfter pollCountBefore pollDelta "native poll delta"
    assert_gt_fields "$rec" pollDelta 0 "native poll delta positive"
  fi
  printf 'lane-integration-contract|LI5|case=%s|mode=%s|ok|ownerTid=%s|worker1Tid=%s|wakeCallsDelta=%s|parkDelta=%s|unparkDelta=%s|pollDelta=%s|done=1\n' \
    "$case_name" "$mode" "$(field "$rec" ownerTid)" "$(field "$rec" worker1Tid)" \
    "$(field "$rec" wakeCallsDelta)" "$(field "$rec" parkDelta)" \
    "$(field "$rec" unparkDelta)" "$(field "$rec" pollDelta)"
}

check_adapter_external_li5() {
  fetch_lane_case adapter-external "$adapter_external_schema"
  local rec="$lane_rec"
  assert_pairs "$rec" "adapter-external MPSC" 'routeKind=external
ownerWorker?=none
matchDecoy0=false
matchDecoy1=false
attach1=attached
duplicateAttach=refused:alreadyAttached
reg1Closed=true
staleAttach=refused:alreadyAttached
regMainClosedBefore=false
extThreadDistinct=true
probeSameThread=true
preOffer=accepted
preArmedBefore=false
preAwait=work
drainedPre=101
preSettleCount=1
preInFlightAfter=0
preDataAfter=0
preWakeRefused=0
armArmedBefore=true
armArmedBefore2=true
armOffer1=accepted
armOffer2=accepted
armAwait=work
drainedArm=201
armSettleCount=1
armInFlightAfter=0
armDataAfter=0
armWakeRefused=0
armOwnerArmedAfter=false
arm2Await=work
drainedArm2=202
arm2SettleCount=1
arm2InFlightAfter=0
arm2DataAfter=0
arm2WakeRefused=0
arm2ArmedAfter=false
refOffer=accepted
refWakeRefusedBefore=0
refWakeRefusedCount=1
refOwnerResumed=0
refOwnerPending=1
postStopSpawn=userError
postStopAttach=refused:stopped
stopPush=refused
stopPushItemDelta=0
stopRegClosed=false'
  assert_eq_fields "$rec" extTid extTid2 "external tid across spawns"
  assert_ne_fields "$rec" mainTid extTid "main tid / external tid"
  assert_eq_fields "$rec" prePreTid extTid "pre pre tid / external tid"
  assert_eq_fields "$rec" prePostTid extTid "pre post tid / external tid"
  assert_ne_fields "$rec" producerTid extTid "producer tid / external tid"
  assert_eq_fields "$rec" armPreTid extTid "arm pre tid / external tid"
  assert_eq_fields "$rec" armPostTid extTid "arm post tid / external tid"
  assert_eq_fields "$rec" armPreTid armPostTid "arm pre/post tid"
  assert_eq_fields "$rec" arm2PreTid extTid "arm2 pre tid / external tid"
  assert_eq_fields "$rec" arm2PostTid extTid "arm2 post tid / external tid"
  assert_eq_fields "$rec" arm2PreTid arm2PostTid "arm2 pre/post tid"
  printf 'lane-integration-contract|LI5|case=adapter-external|section=mpsc|ok|mainTid=%s|extTid=%s|refWakeRefusedCount=%s|postStopAttach=%s|done=1\n' \
    "$(field "$rec" mainTid)" "$(field "$rec" extTid)" \
    "$(field "$rec" refWakeRefusedCount)" "$(field "$rec" postStopAttach)"
}

run_li4() {
  build_controls
  check_controls_listing
  check_controls_unknown
  check_controls_pk1
  check_case_spsc_ownership
  check_case_spsc_fifo
  check_case_spsc_arm_wake
  check_case_spsc_close_cancel
  check_adapter_external_li4
  printf 'lane-integration-contract|LI4|ok|cases=5|listing=ok|unknown=ok|pk1=ok|done=1\n'
}

run_li5() {
  build_controls
  check_controls_listing
  check_controls_unknown
  check_controls_pk1
  check_case_mpsc_attach_owner
  check_case_mpsc_fifo
  check_case_mpsc_park_cancel
  check_case_mpsc_control_priority
  check_case_mpsc_seal_finish_drain
  check_case_adapter_pinned
  check_case_adapter_shared adapter-shared-scheduler scheduler
  check_case_adapter_shared adapter-shared-native-poll native
  check_adapter_external_li5
  printf 'lane-integration-contract|LI5|ok|cases=9|listing=ok|unknown=ok|pk1=ok|done=1\n'
}

count_base_git_matches() {
  local name="$1"
  shift
  { git -C "$repo_root" grep -F -e "$name" "$base_commit" -- "$@" 2>/dev/null || true; } | wc -l | tr -d ' '
}

base_cli_rc=""
base_cli_header=0
base_cli_line_count=0
base_cli_cases_lines=0
base_cli_stage_lines=0
base_cli_record_lines=0

detect_base_lane_cli() {
  local exe="$1" out="$2" err="$3" rc=0 first
  shift 3
  timeout "$watchdog" "$exe" "$@" >"$out" 2>"$err" || rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "the base controls CLI detector did not finish before the watchdog" \
      "args: $*" "$(tail -n 20 "$out")"
  base_cli_rc="$rc"
  first="$(head -n 1 "$out")"
  [ "$first" = "controls for the bridge axioms" ] ||
    setup_error "the base controls executable did not print the baseline header for: $*" \
      "first line: [$first]" "$(head -n 10 "$out")"
  base_cli_header=1
  base_cli_line_count="$(wc -l <"$out" | tr -d ' ')"
  base_cli_cases_lines="$(grep -c '^lane-handoff cases:' "$out" || true)"
  base_cli_stage_lines="$(grep -c '^lanehandoff|case=' "$out" || true)"
  base_cli_record_lines="$(grep -c '^record:lanehandoff|' "$out" || true)"
  [ "$base_cli_cases_lines" -eq 0 ] && [ "$base_cli_stage_lines" -eq 0 ] && [ "$base_cli_record_lines" -eq 0 ] ||
    setup_error "the base controls exposed a lane-handoff marker for: $*" \
      "cases=$base_cli_cases_lines stage=$base_cli_stage_lines record=$base_cli_record_lines" \
      "$(head -n 20 "$out")"
}

count_base_matches() {
  local tree="$1" name="$2"
  { grep -rF -- "$name" "$tree/LeanIn" 2>/dev/null || true; } | wc -l | tr -d ' '
}

count_base_file() {
  local tree="$1" file="$2" name="$3"
  { grep -F -- "$name" "$tree/$file" 2>/dev/null || true; } | wc -l | tr -d ' '
}

count_base_controls() {
  local tree="$1" name="$2"
  echo $(( $(count_base_file "$tree" LeanIn/Test/Control.lean "$name") + $(count_base_file "$tree" LeanIn/Exe/Controls.lean "$name") ))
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

  # S2 lane-handoff base observation roles: absence evidence, detector-validity control and
  # equivalent-exposure check on the same detectors.
  (cd "$base_tree" && bounded_build lake build controls) >"$tmp/base-controls-build.log" 2>&1 ||
    setup_error "the base controls executable did not build in the isolated tree" \
      "$(tail -n 60 "$tmp/base-controls-build.log")"
  local s2_base_controls="$base_tree/.lake/build/bin/controls"
  [ -x "$s2_base_controls" ] || setup_error "the base controls executable was not produced in the isolated tree"

  local s2_record_matches s2_case_marker_matches s2_flag_matches s2_mode_matches s2_lh_with_case_matches
  local s2_literal_leanin s2_literal_controls s2_literal_core
  s2_record_matches="$(count_base_controls "$base_tree" 'record:lanehandoff')"
  s2_case_marker_matches="$(count_base_controls "$base_tree" 'lanehandoff|case=')"
  s2_flag_matches="$(count_base_controls "$base_tree" '--lane-handoff')"
  s2_mode_matches="$(count_base_controls "$base_tree" 'laneHandoffMode')"
  s2_lh_with_case_matches="$(count_base_controls "$base_tree" 'lhWithCase')"
  s2_literal_leanin="$(count_base_matches "$base_tree" 'lane-handoff')"
  s2_literal_controls="$(count_base_controls "$base_tree" 'lane-handoff')"
  s2_literal_core="$(count_base_file "$base_tree" LeanIn/Runtime/LaneHandoff/Core.lean 'lane-handoff')"
  local s2_case_matches=0 s2_case_checked=0 s2_case_name s2_case_count
  for s2_case_name in "${lane_cases[@]}"; do
    s2_case_checked=$((s2_case_checked + 1))
    s2_case_count="$(count_base_controls "$base_tree" "$s2_case_name")"
    s2_case_matches=$((s2_case_matches + s2_case_count))
  done
  [ "$s2_record_matches" -eq 0 ] || setup_error "the absence grep detector found record:lanehandoff matches ($s2_record_matches) in the base controls surface"
  [ "$s2_case_marker_matches" -eq 0 ] || setup_error "the absence grep detector found lanehandoff|case= matches ($s2_case_marker_matches) in the base controls surface"
  [ "$s2_flag_matches" -eq 0 ] || setup_error "the absence grep detector found --lane-handoff matches ($s2_flag_matches) in the base controls surface"
  [ "$s2_mode_matches" -eq 0 ] || setup_error "the absence grep detector found laneHandoffMode matches ($s2_mode_matches) in the base controls surface"
  [ "$s2_lh_with_case_matches" -eq 0 ] || setup_error "the absence grep detector found lhWithCase matches ($s2_lh_with_case_matches) in the base controls surface"
  [ "$s2_literal_controls" -eq 0 ] || setup_error "the base controls sources contain a lane-handoff literal ($s2_literal_controls)"
  [ "$s2_case_matches" -eq 0 ] || setup_error "the absence grep detector found case-name matches ($s2_case_matches) in the base controls surface"

  local s2_ctl_parked_branch s2_ctl_lane_branch s2_ctl_lane_section s2_exe_lane_literal s2_exe_default_route
  s2_ctl_parked_branch="$(count_base_file "$base_tree" LeanIn/Test/Control.lean '| "--parked-lane" :: rest =>')"
  s2_ctl_lane_branch="$(count_base_file "$base_tree" LeanIn/Test/Control.lean '| "--lane-handoff" :: rest =>')"
  s2_ctl_lane_section=$(( $(count_base_file "$base_tree" LeanIn/Test/Control.lean 'LaneHandoffControls') + $(count_base_file "$base_tree" LeanIn/Test/Control.lean 'laneHandoffSpscOwnership') ))
  s2_exe_lane_literal="$(count_base_file "$base_tree" LeanIn/Exe/Controls.lean 'lane-handoff')"
  s2_exe_default_route="$(count_base_file "$base_tree" LeanIn/Exe/Controls.lean '_ => LeanIn.Test.main args')"
  [ "$s2_ctl_parked_branch" -gt 0 ] || setup_error "base runMode lacks the --parked-lane branch anchor"
  [ "$s2_ctl_lane_branch" -eq 0 ] || setup_error "base runMode unexpectedly has a --lane-handoff branch ($s2_ctl_lane_branch)"
  [ "$s2_ctl_lane_section" -eq 0 ] || setup_error "base Control.lean unexpectedly has a lane-handoff control section ($s2_ctl_lane_section)"
  [ "$s2_exe_lane_literal" -eq 0 ] || setup_error "base Exe/Controls.lean unexpectedly has a lane-handoff literal ($s2_exe_lane_literal)"
  [ "$s2_exe_default_route" -gt 0 ] || setup_error "base Exe/Controls.lean lacks the default LeanIn.Test.main route"

  local s2_dir_files s2_dir_count s2_dir_extras
  s2_dir_files="$(find "$base_tree/LeanIn/Runtime/LaneHandoff" -maxdepth 1 -type f -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ *$//')"
  s2_dir_count="$(find "$base_tree/LeanIn/Runtime/LaneHandoff" -maxdepth 1 -type f | wc -l | tr -d ' ')"
  [ "$s2_dir_files" = "Core.lean Mpsc.lean MpscControl.lean Spsc.lean" ] ||
    setup_error "the base LaneHandoff directory has unexpected files" "found: [$s2_dir_files]"
  s2_dir_extras=$((s2_dir_count - 4))
  [ "$s2_dir_extras" -eq 0 ] || setup_error "the base LaneHandoff directory has $s2_dir_extras unexpected file(s)"

  local s2_list_exit s2_list_lines s2_list_cases s2_list_stage s2_list_record
  local s2_own_exit s2_own_lines s2_own_cases s2_own_stage s2_own_record
  local s2_ext_exit s2_ext_lines s2_ext_cases s2_ext_stage s2_ext_record
  detect_base_lane_cli "$s2_base_controls" "$tmp/base-lh-list.out" "$tmp/base-lh-list.err" --lane-handoff list
  s2_list_exit="$base_cli_rc"; s2_list_lines="$base_cli_line_count"
  s2_list_cases="$base_cli_cases_lines"; s2_list_stage="$base_cli_stage_lines"; s2_list_record="$base_cli_record_lines"
  detect_base_lane_cli "$s2_base_controls" "$tmp/base-lh-own.out" "$tmp/base-lh-own.err" --lane-handoff spsc-ownership
  s2_own_exit="$base_cli_rc"; s2_own_lines="$base_cli_line_count"
  s2_own_cases="$base_cli_cases_lines"; s2_own_stage="$base_cli_stage_lines"; s2_own_record="$base_cli_record_lines"
  detect_base_lane_cli "$s2_base_controls" "$tmp/base-lh-ext.out" "$tmp/base-lh-ext.err" --lane-handoff adapter-external
  s2_ext_exit="$base_cli_rc"; s2_ext_lines="$base_cli_line_count"
  s2_ext_cases="$base_cli_cases_lines"; s2_ext_stage="$base_cli_stage_lines"; s2_ext_record="$base_cli_record_lines"
  printf 'li|role=absence-evidence|surface=lane-handoff|baseCommit=%s|recordLaneHandoffMatches=%s|laneHandoffCaseMarkerMatches=%s|laneHandoffFlagMatches=%s|laneHandoffModeMatches=%s|lhWithCaseMatches=%s|laneHandoffLiteralControlsMatches=%s|laneHandoffLiteralLeanInMatches=%s|laneHandoffLiteralCoreMatches=%s|caseNameMatches=%s|caseNamesChecked=%s|baseControlParkedBranch=%s|baseControlLaneHandoffBranch=%s|baseControlsExeLaneHandoffLiteral=%s|baseControlsExeDefaultRoute=%s|baseControlLaneHandoffSection=%s|baseHandoffDirEntries=%s|baseHandoffDirExtras=%s|baseCliListExit=%s|baseCliListHeader=%s|baseCliListLines=%s|baseCliListCasesLine=%s|baseCliListStageLine=%s|baseCliListRecordLine=%s|baseCliOwnershipExit=%s|baseCliOwnershipHeader=%s|baseCliOwnershipLines=%s|baseCliOwnershipCasesLine=%s|baseCliOwnershipStageLine=%s|baseCliOwnershipRecordLine=%s|baseCliExternalExit=%s|baseCliExternalHeader=%s|baseCliExternalLines=%s|baseCliExternalCasesLine=%s|baseCliExternalStageLine=%s|baseCliExternalRecordLine=%s|done=1\n' \
    "$base_commit" "$s2_record_matches" "$s2_case_marker_matches" "$s2_flag_matches" "$s2_mode_matches" "$s2_lh_with_case_matches" \
    "$s2_literal_controls" "$s2_literal_leanin" "$s2_literal_core" \
    "$s2_case_matches" "$s2_case_checked" \
    "$((s2_ctl_parked_branch > 0 ? 1 : 0))" "$s2_ctl_lane_branch" \
    "$s2_exe_lane_literal" "$((s2_exe_default_route > 0 ? 1 : 0))" "$s2_ctl_lane_section" \
    "$s2_dir_count" "$s2_dir_extras" \
    "$s2_list_exit" "$base_cli_header" "$s2_list_lines" "$s2_list_cases" "$s2_list_stage" "$s2_list_record" \
    "$s2_own_exit" "$base_cli_header" "$s2_own_lines" "$s2_own_cases" "$s2_own_stage" "$s2_own_record" \
    "$s2_ext_exit" "$base_cli_header" "$s2_ext_lines" "$s2_ext_cases" "$s2_ext_stage" "$s2_ext_record"

  # Role 2 — detector-validity control on the same CLI, grep/file and compile detectors.
  local s2_pk1_out="$tmp/base-pk1.out" s2_pk1_err="$tmp/base-pk1.err" s2_pk1_rc=0 s2_pk1_record_count s2_pk1_line
  timeout "$watchdog" "$s2_base_controls" --parked-lane PK1 >"$s2_pk1_out" 2>"$s2_pk1_err" || s2_pk1_rc=$?
  [ "$s2_pk1_rc" -ne 124 ] ||
    setup_error "the base PK1 preservation control did not finish before the watchdog" "$(tail -n 20 "$s2_pk1_err")"
  [ "$s2_pk1_rc" -eq 0 ] ||
    setup_error "the base PK1 preservation control exited $s2_pk1_rc" "$(tail -n 20 "$s2_pk1_out")"
  [ "$(head -n 1 "$s2_pk1_out")" = "controls for the bridge axioms" ] ||
    setup_error "the base PK1 control did not print the baseline header first"
  if grep -q '^record:lanehandoff|' "$s2_pk1_out"; then
    setup_error "the base PK1 control unexpectedly emitted a lane-handoff record"
  fi
  s2_pk1_record_count="$(grep -c '^record:parkedlane|' "$s2_pk1_out" || true)"
  [ "$s2_pk1_record_count" -eq 1 ] ||
    setup_error "the base PK1 control produced $s2_pk1_record_count parkedlane record(s), expected 1"
  s2_pk1_line="$(grep '^record:parkedlane|' "$s2_pk1_out" | head -1)"
  ( check_pk1_record "$s2_pk1_line" >"$tmp/base-pk1-check.log" 2>&1 ) ||
    setup_error "the base PK1 record failed the preservation relations" "$(cat "$tmp/base-pk1-check.log")"
  local s2_ctl_parked_flag s2_ctl_parked_pk1 s2_ctl_record_parkedlane s2_ctl_new_names
  s2_ctl_parked_flag="$(count_base_file "$base_tree" LeanIn/Test/Control.lean '--parked-lane')"
  s2_ctl_parked_pk1="$(count_base_file "$base_tree" LeanIn/Test/Control.lean 'parkedLanePK1')"
  s2_ctl_record_parkedlane="$(count_base_file "$base_tree" LeanIn/Test/Control.lean 'record:parkedlane')"
  s2_ctl_new_names=$(( $(count_base_file "$base_tree" LeanIn/Test/Control.lean 'record:lanehandoff') + $(count_base_file "$base_tree" LeanIn/Test/Control.lean 'lanehandoff|case=') + $(count_base_file "$base_tree" LeanIn/Test/Control.lean '--lane-handoff') + $(count_base_file "$base_tree" LeanIn/Test/Control.lean 'laneHandoffMode') + $(count_base_file "$base_tree" LeanIn/Test/Control.lean 'lhWithCase') + s2_case_matches ))
  [ "$s2_ctl_parked_flag" -gt 0 ] || setup_error "the grep detector found no --parked-lane in base Control.lean"
  [ "$s2_ctl_parked_pk1" -gt 0 ] || setup_error "the grep detector found no parkedLanePK1 in base Control.lean"
  [ "$s2_ctl_record_parkedlane" -gt 0 ] || setup_error "the grep detector found no record:parkedlane in base Control.lean"
  [ "$s2_ctl_new_names" -eq 0 ] || setup_error "the grep detector found new lane-handoff names ($s2_ctl_new_names) in base Control.lean"

  cat >"$tmp/base-lane-controls.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Spsc
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl

#check LeanIn.Runtime.LaneHandoff.SpscRing.new
#check LeanIn.Runtime.LaneHandoff.SpscRing.attachProducer
#check LeanIn.Runtime.LaneHandoff.SpscRing.attachConsumer
#check LeanIn.Runtime.LaneHandoff.SpscRing.closePhase
#check LeanIn.Runtime.LaneHandoff.SpscRing.queuedCount
#check LeanIn.Runtime.LaneHandoff.SpscRing.isCancelled
#check LeanIn.Runtime.LaneHandoff.SpscRing.wakeFailed
#check LeanIn.Runtime.LaneHandoff.SpscProducer.tryOffer
#check LeanIn.Runtime.LaneHandoff.SpscProducer.close
#check LeanIn.Runtime.LaneHandoff.SpscProducer.cancel
#check LeanIn.Runtime.LaneHandoff.SpscConsumer.tryTake
#check LeanIn.Runtime.LaneHandoff.SpscConsumer.arm
#check LeanIn.Runtime.LaneHandoff.SpscConsumer.tryDrainWake
#check LeanIn.Runtime.LaneHandoff.SpscConsumer.drain
#check LeanIn.Runtime.LaneHandoff.SpscConsumer.deliverWake
#check LeanIn.Runtime.LaneHandoff.Mpsc.new
#check LeanIn.Runtime.LaneHandoff.Mpsc.attachOwner
#check LeanIn.Runtime.LaneHandoff.Mpsc.tryOffer
#check LeanIn.Runtime.LaneHandoff.Mpsc.tryOfferControl
#check LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner
#check LeanIn.Runtime.LaneHandoff.Mpsc.takeDataBatch
#check LeanIn.Runtime.LaneHandoff.Mpsc.takeControl
#check LeanIn.Runtime.LaneHandoff.Mpsc.settleInFlight
#check LeanIn.Runtime.LaneHandoff.Mpsc.destroy
#check LeanIn.Runtime.LaneHandoff.Mpsc.sealData
#check LeanIn.Runtime.LaneHandoff.Mpsc.sealControl
#check LeanIn.Runtime.LaneHandoff.Mpsc.finish
#check LeanIn.Runtime.LaneHandoff.Mpsc.drainSettled
#check LeanIn.Runtime.LaneHandoff.Mpsc.phase
#check LeanIn.Runtime.LaneHandoff.Mpsc.dataCount
#check LeanIn.Runtime.LaneHandoff.Mpsc.controlCount
#check LeanIn.Runtime.LaneHandoff.Mpsc.inFlight
#check LeanIn.Runtime.LaneHandoff.Mpsc.ownerArmed
#check LeanIn.Runtime.LaneHandoff.Mpsc.ownerWakeRefusedCount
#check LeanIn.Runtime.LaneHandoff.Mpsc.dataWaiterCount
#check LeanIn.Runtime.LaneHandoff.Mpsc.controlWaiterCount
#check LeanIn.Runtime.LaneHandoff.MpscControl.keepaliveDue
#check LeanIn.Runtime.LaneHandoff.MpscControl.turn
LEAN
  local s2_compile_rc=0
  (cd "$base_tree" && bounded_build lake env lean --stdin -c "$tmp/base-lane-controls.c" <"$tmp/base-lane-controls.lean" >"$tmp/base-lane-controls.log" 2>&1) ||
    s2_compile_rc=$?
  [ "$s2_compile_rc" -ne 124 ] ||
    setup_error "the base lane-handoff compile control did not finish before the build watchdog"
  [ "$s2_compile_rc" -eq 0 ] ||
    setup_error "the base lane-handoff compile control failed" "$(tail -n 30 "$tmp/base-lane-controls.log")"
  [ -s "$tmp/base-lane-controls.c" ] || setup_error "the base lane-handoff compile control produced no C output"
  local s2_pk1_preservation=1
  printf 'li|role=detector-validity-control|surface=lane-handoff|baseCommit=%s|baseCliPk1Exit=%s|baseCliPk1Header=1|baseCliPk1Record=%s|baseCliPk1Preservation=%s|baseControlParkedLaneMatches=%s|baseControlParkedLanePK1Matches=%s|baseControlRecordParkedLaneMatches=%s|baseControlNewNameMatches=%s|baseLaneCompileAccepted=1|baseLaneCompileAnchors=38|done=1\n' \
    "$base_commit" "$s2_pk1_rc" "$s2_pk1_record_count" "$s2_pk1_preservation" \
    "$s2_ctl_parked_flag" "$s2_ctl_parked_pk1" "$s2_ctl_record_parkedlane" "$s2_ctl_new_names"

  # Role 3 — equivalent exposure under another name.
  local s2_existing_files=0 s2_existing_nonempty=0 s2_existing_path
  for s2_existing_path in \
    tests/spsc-handoff-contract.sh tests/spsc-handoff-contract.md \
    tests/mpsc-handoff-contract.sh tests/mpsc-handoff-contract.md \
    tests/mpsc-control-contract.sh tests/mpsc-control-contract.md \
    tests/parked-lane-contract.sh tests/parked-lane-contract.md; do
    [ -f "$base_tree/$s2_existing_path" ] && s2_existing_files=$((s2_existing_files + 1))
    [ -s "$base_tree/$s2_existing_path" ] && s2_existing_nonempty=$((s2_existing_nonempty + 1))
  done
  [ "$s2_existing_files" -eq 8 ] && [ "$s2_existing_nonempty" -eq 8 ] ||
    setup_error "the equivalent-exposure check found $s2_existing_files ($s2_existing_nonempty nonempty) of 8 existing contract files"
  local s2_existing_parked_refs s2_existing_handoff_refs
  s2_existing_parked_refs="$(count_base_git_matches '--parked-lane' tests/parked-lane-contract.sh tests/parked-lane-contract.md)"
  s2_existing_handoff_refs=$(( $(count_base_git_matches 'Spsc' tests/spsc-handoff-contract.sh tests/spsc-handoff-contract.md) + $(count_base_git_matches 'Mpsc' tests/mpsc-handoff-contract.sh tests/mpsc-handoff-contract.md tests/mpsc-control-contract.sh tests/mpsc-control-contract.md) ))
  [ "$s2_existing_parked_refs" -gt 0 ] || setup_error "the equivalent-exposure check found no --parked-lane references in the existing contract files"
  [ "$s2_existing_handoff_refs" -gt 0 ] || setup_error "the equivalent-exposure check found no handoff-module references in the existing contract files"
  local s2_tests_new_controls=0 s2_tests_new_cases=0 s2_leanin_new_controls=0 s2_leanin_new_cases=0 s2_new_name
  for s2_new_name in 'record:lanehandoff' 'lanehandoff|case=' '--lane-handoff' 'lane-handoff cases:' 'laneHandoffMode' 'lhWithCase'; do
    s2_tests_new_controls=$((s2_tests_new_controls + $(count_base_git_matches "$s2_new_name" tests)))
    s2_leanin_new_controls=$((s2_leanin_new_controls + $(count_base_git_matches "$s2_new_name" LeanIn)))
  done
  for s2_new_name in "${lane_cases[@]}"; do
    s2_tests_new_cases=$((s2_tests_new_cases + $(count_base_git_matches "$s2_new_name" tests)))
    s2_leanin_new_cases=$((s2_leanin_new_cases + $(count_base_git_matches "$s2_new_name" LeanIn)))
  done
  [ "$s2_tests_new_controls" -eq 0 ] && [ "$s2_tests_new_cases" -eq 0 ] &&
    [ "$s2_leanin_new_controls" -eq 0 ] && [ "$s2_leanin_new_cases" -eq 0 ] ||
    setup_error "the equivalent-exposure check found new lane-handoff controls names in the tracked base tree" \
      "testsControls=$s2_tests_new_controls testsCases=$s2_tests_new_cases LeanInControls=$s2_leanin_new_controls LeanInCases=$s2_leanin_new_cases"
  printf 'li|role=equivalent-exposure-check|surface=lane-handoff|baseCommit=%s|existingContractFiles=%s|existingContractNonempty=%s|existingParkedLaneReferences=%s|existingHandoffModuleReferences=%s|newControlsNamesInTrackedTests=%s|newCaseNamesInTrackedTests=%s|newControlsNamesInTrackedLeanIn=%s|newCaseNamesInTrackedLeanIn=%s|done=1\n' \
    "$base_commit" "$s2_existing_files" "$s2_existing_nonempty" \
    "$s2_existing_parked_refs" "$s2_existing_handoff_refs" \
    "$s2_tests_new_controls" "$s2_tests_new_cases" \
    "$s2_leanin_new_controls" "$s2_leanin_new_cases"
  exit 3
}

case "$scenario" in
  LI1) run_li1 ;;
  LI2) run_li2 ;;
  LI3) run_li3 ;;
  LI4) run_li4 ;;
  LI5) run_li5 ;;
  base) run_base ;;
esac

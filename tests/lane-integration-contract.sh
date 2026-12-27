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
  LI1 | LI2 | LI3 | LI4 | LI5 | LI8 | base) ;;
  *)
    printf 'li: setup error: usage: %s LI1|LI2|LI3|LI4|LI5|LI8|base\n' "$0" >&2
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
  local -a build_targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    build_targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${build_targets[@]}" \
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
    -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export \
    .lake/build/lib/liblane_handoff_mpsc.a .lake/build/lib/liblane_handoff_spsc.a leanin-core/.lake/build/lib/libsync_core.a \
    .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv >"$tmp/link.log" 2>&1 ||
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

# --- documentation-surface helpers ---

li8_new_row_specs=(
  'machine-op|LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner|await via Machine.awaitOp push; monadic via Task.Async.await.'
  'machine-op|LeanIn.Runtime.LaneHandoff.Mpsc.offer|await via Machine.awaitOp push; monadic via Task.Async.await.'
  'machine-op|LeanIn.Runtime.LaneHandoff.Mpsc.offerControl|await via Machine.awaitOp push; monadic via Task.Async.await.'
  'io|LeanIn.Runtime.ExternalWorker.attachWake|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.Mpsc.attachOwner|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.Mpsc.destroy|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.Mpsc.new|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.Mpsc.sealControl|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.Mpsc.sealData|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.Mpsc.takeControl|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.Mpsc.takeDataBatch|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.LaneHandoff.MpscControl.turn|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.SharedWake.attach|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.SharedWake.close|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.SharedWake.new|synchronous IO action; not machine-awaitable.'
  'io|LeanIn.Runtime.WakeRegistration.close|synchronous IO action; not machine-awaitable.'
  'pinned|LeanIn.Runtime.PinnedConn.attachWake|Pinned monad; not machine-awaitable (no Awaitable instance).'
  'task-op|LeanIn.Runtime.ExternalWorker.spawn|task-layer IO/BaseIO operation; not machine-awaitable.'
  'task-op|LeanIn.Runtime.LaneHandoff.WakeTarget.deliver|task-layer IO/BaseIO operation; not machine-awaitable.'
  'driver|LeanIn.Runtime.ExternalWorker.new|runtime/executor driver or lifecycle entry; not machine-awaitable.'
  'driver|LeanIn.Runtime.ExternalWorker.shutdownAndWait|runtime/executor driver or lifecycle entry; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.controlCount|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.controlWaiterCount|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.dataCount|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.dataWaiterCount|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.drainSettled|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.finish|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.inFlight|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.ownerArmed|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.ownerWakeRefusedCount|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.phase|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.settleInFlight|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.tryOffer|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.Mpsc.tryOfferControl|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.SpscConsumer.deliverWake|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.LaneHandoff.SpscConsumer.drain|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.SharedWake.ownerWorker?|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.WakeRegistration.isClosed|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.WakeRegistration.matchesOwner|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.WakeRegistration.ownerWorker?|runtime plumbing/registry substrate; not machine-awaitable.'
  'plumbing|LeanIn.Runtime.WakeRegistration.routeKind|runtime plumbing/registry substrate; not machine-awaitable.'
)

li8_glossary_terms=(
  'Lane handoff'
  'Wake target'
  'Wake registration'
  'Slot table'
  'SPSC ring'
  'MPSC queue and control priority'
  'Shared wake'
  'External worker'
)

li8_doc_paths=(
  'docs/interface.md'
  'docs/async-guide.md'
  'docs/design/12-machine-spec.md'
  'docs/design/00-glossary.md'
  'docs/decisions.md'
  'docs/primitive-theory.md'
  'docs/proof-strategy.md'
)

li8_require_doc() {
  local root="$1" rel="$2"
  [ -r "$root/$rel" ] ||
    setup_error "docs-surface: required document $rel is missing or unreadable under $root"
}

li8_find_heading() {
  local file="$1" level="$2" text="$3"
  LVL="$level" TEXT="$text" awk '
    function trimend(s){ sub(/[ \t\r]+$/, "", s); return s }
    BEGIN { lvl=ENVIRON["LVL"]+0; want=ENVIRON["TEXT"]; n=0; ln=0; fence=0 }
    {
      line=$0
      if (fence) { if (line ~ /^[ \t]*(```|~~~)/) fence=0; next }
      if (line ~ /^[ \t]*(```|~~~)/) { fence=1; next }
      if (line ~ /^#+[ \t]+/) {
        match(line, /^#+/); l=RLENGTH
        rest=substr(line, l+1); sub(/^[ \t]+/, "", rest); rest=trimend(rest)
        if (l == lvl && rest == want) { n++; ln=NR }
      }
    }
    END { if (n==1) { print ln; exit 0 } else if (n==0) exit 3; else exit 4 }
  ' "$file"
}

li8_section() {
  local file="$1" level="$2" text="$3" out="$4" ctx="$5" ln rc=0
  ln="$(li8_find_heading "$file" "$level" "$text")" || rc=$?
  case "$rc" in
    0) ;;
    3) assertion_failed "$ctx: missing required heading level $level [$text]" ;;
    4) assertion_failed "$ctx: duplicate required heading level $level [$text]" ;;
    *) setup_error "$ctx: could not scan headings in $file" ;;
  esac
  START="$ln" LVL="$level" awk '
    BEGIN { start=ENVIRON["START"]+0; lvl=ENVIRON["LVL"]+0; fence=0 }
    {
      if (NR <= start) next
      line=$0
      if (fence) { if (line ~ /^[ \t]*(```|~~~)/) fence=0; print; next }
      if (line ~ /^[ \t]*(```|~~~)/) { fence=1; print; next }
      if (line ~ /^#+[ \t]+/) {
        match(line, /^#+/); l=RLENGTH
        if (l <= lvl) exit
      }
      print
    }
  ' "$file" >"$out" || setup_error "$ctx: could not extract section [$text]"
}

li8_locate_block() {
  local file="$1" lead="$2" out="$3" ctx="$4" rc=0
  LEAD="$lead" awk '
    function trimline(s){ sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function flush() { if (inblock) { if (matchblock) { n++; if (n==1) printf "%s", buf }; inblock=0; buf=""; matchblock=0 } }
    BEGIN { lead=ENVIRON["LEAD"]; n=0; inblock=0; matchblock=0; fence=0; buf="" }
    {
      line=$0
      if (fence) { if (line ~ /^[ \t]*(```|~~~)/) { fence=0; flush() } next }
      if (line ~ /^[ \t]*(```|~~~)/) { flush(); fence=1; next }
      t=trimline(line)
      if (t == "" || line ~ /^#+[ \t]+/) { flush(); next }
      if (line ~ /^- /) {
        flush(); inblock=1; buf=line "\n"
        if (substr(t,1,length(lead)) == lead) matchblock=1
        next
      }
      if (!inblock) {
        inblock=1; buf=line "\n"
        if (substr(t,1,length(lead)) == lead) matchblock=1
      } else {
        buf=buf line "\n"
      }
    }
    END { flush(); if (n==1) exit 0; else if (n==0) exit 3; else exit 4 }
  ' "$file" >"$out" || rc=$?
  case "$rc" in
    0) ;;
    3) assertion_failed "$ctx: missing required paragraph or bullet lead [$lead]" ;;
    4) assertion_failed "$ctx: duplicate paragraph or bullet lead [$lead]" ;;
    *) setup_error "$ctx: could not parse paragraphs in $file" ;;
  esac
}

li8_count_block_leads() {
  local file="$1" lead="$2"
  LEAD="$lead" awk '
    function trimline(s){ sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function flush() { if (inblock) { if (matchblock) n++; inblock=0; matchblock=0 } }
    BEGIN { lead=ENVIRON["LEAD"]; n=0; inblock=0; matchblock=0; fence=0 }
    {
      line=$0
      if (fence) { if (line ~ /^[ \t]*(```|~~~)/) { fence=0; flush() } next }
      if (line ~ /^[ \t]*(```|~~~)/) { flush(); fence=1; next }
      t=trimline(line)
      if (t == "" || line ~ /^#+[ \t]+/) { flush(); next }
      if (line ~ /^- /) {
        flush(); inblock=1
        if (substr(t,1,length(lead)) == lead) matchblock=1
        next
      }
      if (!inblock) {
        inblock=1
        if (substr(t,1,length(lead)) == lead) matchblock=1
      }
    }
    END { flush(); print n+0 }
  ' "$file"
}

li8_expect_literals() {
  local ctx="$1" file="$2" lit
  while IFS= read -r lit; do
    [ -n "$lit" ] || continue
    grep -Fq -- "$lit" "$file" ||
      assertion_failed "$ctx: missing required relation [$lit]" "source: $file"
  done
}

li8_expect_paragraph() {
  local file="$1" lead="$2" ctx="$3" out="$tmp/li8-block.txt"
  li8_locate_block "$file" "$lead" "$out" "$ctx"
  li8_expect_literals "$ctx [$lead]" "$out"
}

li8_heading_slug_exists() {
  local file="$1" slug="$2"
  SLUG="$slug" awk '
    function trimend(s){ sub(/[ \t\r]+$/, "", s); return s }
    BEGIN { slug=ENVIRON["SLUG"]; found=0; fence=0 }
    {
      line=$0
      if (fence) { if (line ~ /^[ \t]*(```|~~~)/) fence=0; next }
      if (line ~ /^[ \t]*(```|~~~)/) { fence=1; next }
      if (line ~ /^#+[ \t]+/) {
        rest=line; sub(/^#+[ \t]+/, "", rest); rest=trimend(rest)
        s=tolower(rest)
        gsub(/[^a-z0-9 _-]/, "", s)
        gsub(/ /, "-", s)
        if (s == slug) found=1
      }
    }
    END { exit found ? 0 : 3 }
  ' "$file"
}

li8_decl_token_for() {
  local base="$1" line="$2"
  case "$base:$line" in
    Net.lean:8) printf '%s' 'public import LeanIn.Runtime.LaneHandoff' ;;
    Net.lean:639) printf '%s' 'inductive WakeRouteKind' ;;
    Net.lean:650) printf '%s' 'inductive WakeRefusal' ;;
    Net.lean:700) printf '%s' 'def WakeRegistration' ;;
    Net.lean:742) printf '%s' 'def target' ;;
    Net.lean:771) printf '%s' 'inductive WakeAttachResult' ;;
    Net.lean:851) printf '%s' 'def SharedWake' ;;
    Net.lean:863) printf '%s' 'def new {cap : Nat} (e : Executor cap)' ;;
    Net.lean:882) printf '%s' 'def attach (w : @& SharedWake)' ;;
    Net.lean:958) printf '%s' 'deliverWake' ;;
    Net.lean:965) printf '%s' 'def ExternalWorker' ;;
    Net.lean:1073) printf '%s' 'def new : IO ExternalWorker' ;;
    Net.lean:1101) printf '%s' 'def spawn {α : Type} (w : @& ExternalWorker)' ;;
    Net.lean:1131) printf '%s' 'def attachWake (w : @& ExternalWorker)' ;;
    Net.lean:1161) printf '%s' 'def shutdownAndWait' ;;
    Net.lean:1814) printf '%s' 'def attachWake (pc : PinnedConn)' ;;
    Core.lean:84) printf '%s' 'structure WakeTarget' ;;
    Core.lean:116) printf '%s' 'def deliver (t : WakeTarget)' ;;
    Core.lean:131) printf '%s' 'inductive OfferOutcome' ;;
    Core.lean:275) printf '%s' 'opaque SlotTable' ;;
    Spsc.lean:103) printf '%s' 'opaque SpscRing' ;;
    Spsc.lean:300) printf '%s' 'def drain' ;;
    Mpsc.lean:210) printf '%s' 'def Mpsc' ;;
    Mpsc.lean:877) printf '%s' 'def attachOwner' ;;
    Mpsc.lean:942) printf '%s' 'def awaitOwner' ;;
    MpscControl.lean:25) printf '%s' 'structure TurnResult' ;;
    MpscControl.lean:34) printf '%s' 'def keepaliveDue' ;;
    MpscControl.lean:67) printf '%s' 'def turn' ;;
    *) return 1 ;;
  esac
}

li8_check_links() {
  local doc="$1" text="$2" ctx="$3"
  local doc_dir label target path frag resolved base start end lc token lo hi n=0
  doc_dir="$(dirname "$doc")"
  awk '
    {
      s=$0
      while (match(s, /\[[^]]*\]\([^)]*\)/)) {
        m=substr(s,RSTART,RLENGTH)
        s=substr(s,RSTART+RLENGTH)
        p=index(m, "](")
        label=substr(m, 2, p-2)
        target=substr(m, p+2, length(m)-p-2)
        gsub(/\t/, " ", label); gsub(/\t/, " ", target)
        print label "\t" target
      }
    }
  ' "$text" >"$tmp/li8-links.tsv" || setup_error "$ctx: could not extract links from $text"
  while IFS=$'\t' read -r label target; do
    [ -n "$target" ] || continue
    case "$target" in
      http://* | https://* | mailto:*) continue ;;
    esac
    n=$((n + 1))
    path="$target"; frag=""
    case "$target" in
      *'#'*) path="${target%%#*}"; frag="${target#*#}" ;;
    esac
    if [ -n "$path" ]; then
      resolved="$(realpath -m -- "$doc_dir/$path" 2>/dev/null)" ||
        assertion_failed "$ctx: link [$label] target [$target] cannot be resolved"
      [ -f "$resolved" ] ||
        assertion_failed "$ctx: link [$label] points to missing file [$target]" "resolved: $resolved"
    else
      resolved="$doc"
    fi
    if [ -n "$frag" ]; then
      case "$frag" in
        L[0-9]*)
          if [[ "$frag" =~ ^L([0-9]+)-L([0-9]+)$ ]]; then
            start="${BASH_REMATCH[1]}"; end="${BASH_REMATCH[2]}"
          elif [[ "$frag" =~ ^L([0-9]+)$ ]]; then
            start="${BASH_REMATCH[1]}"; end="$start"
          else
            assertion_failed "$ctx: link [$label] has malformed line fragment [#$frag]"
          fi
          lc="$(awk 'END { print NR+0 }' "$resolved")"
          if [ "$start" -lt 1 ] || [ "$end" -lt 1 ] || [ "$start" -gt "$lc" ] || [ "$end" -gt "$lc" ] || [ "$start" -gt "$end" ]; then
            assertion_failed "$ctx: link [$label] line range L$start-L$end is outside target file line count $lc" "target: $target"
          fi
          base="$(basename "$resolved")"
          if token="$(li8_decl_token_for "$base" "$start")"; then
            if [ "$start" = "$end" ]; then lo=$((start - 20)); hi=$((start + 20)); else lo="$start"; hi="$end"; fi
            [ "$lo" -ge 1 ] || lo=1
            [ "$hi" -le "$lc" ] || hi="$lc"
            awk -v lo="$lo" -v hi="$hi" -v tok="$token" '
              NR >= lo && NR <= hi && index($0, tok) > 0 { found=1 }
              END { exit found ? 0 : 3 }
            ' "$resolved" ||
              assertion_failed "$ctx: link [$label] target [$target] declaration token [$token] not found near line $start" "window: $lo-$hi"
          fi
          ;;
        *)
          li8_heading_slug_exists "$resolved" "$frag" ||
            assertion_failed "$ctx: link [$label] heading anchor [#$frag] does not match any heading in $resolved"
          ;;
      esac
    fi
  done <"$tmp/li8-links.tsv"
  li8_link_count="$n"
}

li8_parse_awaitability() {
  local file="$1" out="$2" err="$3"
  awk '
    function trim(s){ sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function stripbt(s){ s=trim(s); if (length(s)>=2 && substr(s,1,1)=="`" && substr(s,length(s),1)=="`") s=substr(s,2,length(s)-2); return s }
    BEGIN { cls=""; seen_header=0; fence=0; bad=0 }
    {
      line=$0
      if (line ~ /^[ \t]*(```|~~~)/) { fence=!fence; next }
      if (fence) next
      if (line ~ /^####[ \t]+/) { rest=line; sub(/^####[ \t]+/, "", rest); cls=trim(rest); seen_header=0; next }
      if (line ~ /^###?[ \t]+/) { cls=""; next }
      if (line ~ /^\|/) {
        s=line; sub(/^[ \t]*\|/, "", s); sub(/\|[ \t\r]*$/, "", s)
        n=split(s, a, "|")
        if (n != 3) { printf "malformed awaitability row: expected 3 cells, got %d: %s\n", n, line > "/dev/stderr"; bad=1; exit 1 }
        for (i=1; i<=3; i++) a[i]=trim(a[i])
        k=stripbt(a[1])
        if (k == "Name" && a[2] == "Class" && a[3] == "Route") { seen_header=1; next }
        sep=1
        for (i=1; i<=3; i++) if (a[i] !~ /^:?-+:?$/) sep=0
        if (sep) next
        if (cls == "") { printf "awaitability row outside a class subsection: %s\n", line > "/dev/stderr"; bad=1; exit 1 }
        if (!seen_header) { printf "awaitability table header missing under class %s: %s\n", cls, line > "/dev/stderr"; bad=1; exit 1 }
        if (k in seen) { printf "duplicate awaitability row key %s at line %d\n", k, NR > "/dev/stderr"; bad=1; exit 1 }
        seen[k]=1
        print cls "\t" k "\t" a[2] "\t" a[3]
      }
    }
    END { if (bad) exit 1 }
  ' "$file" >"$out" 2>"$err"
}

li8_parse_glossary() {
  local file="$1" out="$2" err="$3"
  awk '
    function trim(s){ sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    BEGIN { header=0; fence=0; bad=0 }
    {
      line=$0
      if (line ~ /^[ \t]*(```|~~~)/) { fence=!fence; next }
      if (fence) next
      if (line ~ /^\|/) {
        s=line; sub(/^[ \t]*\|/, "", s); sub(/\|[ \t\r]*$/, "", s)
        n=split(s, a, "|")
        if (n != 4) { printf "malformed glossary row: expected 4 cells, got %d: %s\n", n, line > "/dev/stderr"; bad=1; exit 1 }
        for (i=1; i<=4; i++) a[i]=trim(a[i])
        if (a[1] == "Concept" && a[2] == "LeanIn term" && a[3] == "systems analogue" && a[4] == "why") { header=1; next }
        sep=1
        for (i=1; i<=4; i++) if (a[i] !~ /^:?-+:?$/) sep=0
        if (sep) next
        if (!header) { printf "glossary table header missing before row: %s\n", line > "/dev/stderr"; bad=1; exit 1 }
        if (a[1] in seen) { printf "duplicate glossary row key %s at line %d\n", a[1], NR > "/dev/stderr"; bad=1; exit 1 }
        seen[a[1]]=1
        print a[1] "\t" a[2] "\t" a[3] "\t" a[4]
      }
    }
    END { if (bad) exit 1 }
  ' "$file" >"$out" 2>"$err"
}

li8_parse_trusted_table() {
  local file="$1" out="$2" err="$3"
  awk '
    function trim(s){ sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    BEGIN { header=0; fence=0; bad=0 }
    {
      line=$0
      if (line ~ /^[ \t]*(```|~~~)/) { fence=!fence; next }
      if (fence) next
      if (line ~ /^\|/) {
        s=line; sub(/^[ \t]*\|/, "", s); sub(/\|[ \t\r]*$/, "", s)
        n=split(s, a, "|")
        if (n != 3) { printf "malformed trusted-table row: expected 3 cells, got %d: %s\n", n, line > "/dev/stderr"; bad=1; exit 1 }
        for (i=1; i<=3; i++) a[i]=trim(a[i])
        if (a[1] == "Trusted" && a[2] == "Why" && a[3] == "Can it shrink?") { header=1; next }
        sep=1
        for (i=1; i<=3; i++) if (a[i] !~ /^:?-+:?$/) sep=0
        if (sep) next
        if (!header) { printf "trusted-table header missing before row: %s\n", line > "/dev/stderr"; bad=1; exit 1 }
        key=a[1]
        if (match(key, /\*\*[^*]+\*\*/)) key=substr(key, RSTART, RLENGTH)
        if (key in seen) { printf "duplicate trusted-table row key %s at line %d\n", key, NR > "/dev/stderr"; bad=1; exit 1 }
        seen[key]=1
        print key "\t" a[1] "\t" a[2] "\t" a[3]
      }
    }
    END { if (bad) exit 1 }
  ' "$file" >"$out" 2>"$err"
}

li8_count_measured_numbers() {
  awk '
    BEGIN { n=0 }
    {
      line=$0
      tmp=line
      while (match(tmp, /(p50|p90|p95|p99|p999)[ \t]*[=:]?[ \t]*[0-9]+(\.[0-9]+)?/)) {
        n++; tmp=substr(tmp, RSTART+RLENGTH)
      }
      tmp=line
      while (match(tmp, /[0-9]+(\.[0-9]+)?[ \t]*(ns|µs|μs|us|ms|ops\/s|Mops\/s)([^A-Za-z0-9_]|$)/)) {
        n++; tmp=substr(tmp, RSTART+RLENGTH)
      }
      tmp=line
      while (match(tmp, /[0-9]+(\.[0-9]+)?[ \t]*[xX×][ \t]*(speedup|faster)|speedup[ \t]+(of[ \t]+)?[0-9]+(\.[0-9]+)?[ \t]*[xX×]?/)) {
        n++; tmp=substr(tmp, RSTART+RLENGTH)
      }
    }
    END { print n+0 }
  ' "$1"
}

li8_check_interface_rows() {
  local root="$1"
  local doc="$root/docs/interface.md"
  local sec="$tmp/li8-await.md" rows="$tmp/li8-rows.tsv" err="$tmp/li8-rows.err"
  local base_doc="$tmp/li8-base-interface.md" base_sec="$tmp/li8-base-await.md"
  local base_rows="$tmp/li8-base-rows.tsv" spec cls name route got
  li8_section "$doc" 3 "Awaitability table" "$sec" "interface awaitability table"
  if ! li8_parse_awaitability "$sec" "$rows" "$err"; then
    setup_error "docs-surface: malformed awaitability table" "$(cat "$err")"
  fi
  git -C "$repo_root" show "$base_commit:docs/interface.md" >"$base_doc" 2>"$tmp/li8-git.err" ||
    setup_error "docs-surface: could not read base docs/interface.md at $base_commit" "$(cat "$tmp/li8-git.err")"
  li8_section "$base_doc" 3 "Awaitability table" "$base_sec" "base interface awaitability table"
  if ! li8_parse_awaitability "$base_sec" "$base_rows" "$err"; then
    setup_error "docs-surface: malformed base awaitability table" "$(cat "$err")"
  fi
  for spec in "${li8_new_row_specs[@]}"; do
    cls="${spec%%|*}"; spec="${spec#*|}"; name="${spec%%|*}"; route="${spec#*|}"
    got="$(awk -F'\t' -v k="$name" -v c="$cls" -v r="$route" '
      $2 == k { n++; sc=$1; scell=$3; rr=$4 }
      END {
        if (n != 1) { printf "count=%d", n+0; exit 3 }
        if (sc != c || scell != c || rr != r) { printf "subsection=%s class=%s route=[%s]", sc, scell, rr; exit 3 }
        exit 0
      }
    ' "$rows")" || assertion_failed "docs-surface: awaitability row [$name] expected class [$cls] route [$route]: $got"
  done
  got="$(awk -F'\t' '
    NR == FNR { curcls[$2]=$3; curcnt[$2]++; next }
    {
      name=$2; bcls=$3
      if (!(name in curcls)) { printf "dropped base row %s\n", name; bad=1 }
      else if (curcnt[name] != 1) { printf "base row %s appears %d times\n", name, curcnt[name]; bad=1 }
      else if (curcls[name] != bcls) { printf "base row %s class changed from %s to %s\n", name, bcls, curcls[name]; bad=1 }
    }
    END { exit bad ? 3 : 0 }
  ' "$rows" "$base_rows")" || assertion_failed "docs-surface: base awaitability preservation failed" "$got"
  awk -F'\t' '$1 == "machine-direct" { print $2 }' "$rows" >"$tmp/li8-md-cur.txt"
  awk -F'\t' '$1 == "machine-direct" { print $2 }' "$base_rows" >"$tmp/li8-md-base.txt"
  cmp -s "$tmp/li8-md-cur.txt" "$tmp/li8-md-base.txt" ||
    assertion_failed "docs-surface: machine-direct row set changed vs base" \
      "$(diff -u "$tmp/li8-md-base.txt" "$tmp/li8-md-cur.txt" | head -n 20)"
  for spec in "${li8_new_row_specs[@]}"; do
    spec="${spec#*|}"; name="${spec%%|*}"
    if grep -Fxq -- "$name" "$tmp/li8-md-cur.txt"; then
      assertion_failed "docs-surface: new row [$name] appears in #### machine-direct"
    fi
  done
  printf '%s\n' "${li8_new_row_specs[@]}" | awk -F'|' '{ print $2 }' >"$tmp/li8-new-keys.txt"
  awk -F'\t' 'NR == FNR { k[$1]=1; next } ($2 in k) { print }' "$tmp/li8-new-keys.txt" "$rows" >>"$tmp/li8-added-passages.txt"
  cat "$sec" >>"$tmp/li8-added-passages.txt"
}

li8_check_interface_section() {
  local root="$1"
  local doc="$root/docs/interface.md"
  local sec="$tmp/li8-iface-section.md"
  local task_line sec_line end_line
  li8_section "$doc" 3 "Lane handoffs and wake adapters" "$sec" "interface lane-handoff section"
  sec_line="$(li8_find_heading "$doc" 3 "Lane handoffs and wake adapters")"
  task_line="$(li8_find_heading "$doc" 2 "4. Task layer")" ||
    assertion_failed "docs-surface: interface missing heading [4. Task layer]"
  end_line="$(awk -v start="$task_line" '
    NR <= start { next }
    /^## / { print NR; exit }
    END { if (!printed) print 0 }
  ' "$doc" | head -n 1)"
  if [ "$sec_line" -le "$task_line" ] || { [ "$end_line" -gt 0 ] && [ "$sec_line" -ge "$end_line" ]; }; then
    assertion_failed "docs-surface: interface lane-handoff heading is not under [## 4. Task layer]"
  fi
  li8_expect_paragraph "$sec" '`LeanIn.Runtime.LaneHandoff` is a family' "interface lane-handoff introduction" <<'EOF'
`LeanIn.Runtime.LaneHandoff` is a family of specialised one-way handoffs re-exported publicly by `LeanIn/Runtime/Net.lean`
common core
single-producer/single-consumer ring
bounded multi-producer/single-consumer queue
bounded control-priority owner turn
It adds no monad and no `machine-direct` compiler form
`Machine.awaitOp`/`awaitOp` or `Task.Async.await`
`ParkedLane.Home` and `Task.Sync.Channel` are unchanged; neither handoff replaces them
EOF
  li8_expect_paragraph "$sec" '**Common core.**' "interface common core paragraph" <<'EOF'
`WakeTarget` pairs an optional foreign-safe owner push with a shared fallback
`WakeTarget.deliver` reports `.ownerAccepted`
`.fallbackPushed`
invoking the fallback once on refusal
strict handoff paths never invoke the fallback
`Mpsc` stores only `ownerPush`
`SpscConsumer.deliverWake` calls only `ownerPush`
no-op refusal sink
`OfferOutcome`, `TakeOutcome` and the monotone `ClosePhase`
`SlotTable` is an opaque fixed-capacity native slot array
`tryPublish` marks a non-scalar payload multi-threaded, retains it once and publishes it on success while leaving the caller's borrow untouched on every refusal
`tryPublishOwned` consumes its owned argument on every branch
`tryTake` moves the owned reference out
idempotent `destroy` tombstone
finalizer release residual ready payloads exactly once
EOF
  li8_expect_paragraph "$sec" '**SPSC.**' "interface SPSC paragraph" <<'EOF'
`SpscRing`, `SpscProducer` and `SpscConsumer` are opaque
power-of-two capacity `C` with `1 ≤ C < 2^62`
typed `IO.Error.userError` naming the requirement
fixed owner id
`.alreadyAttached`
`.closed`
`.wrongOwner`
wait-free and mutex-free
per-item ticket, `Join`, waiter or result cell
packed 63-bit counters and the armed bit
nonblocking, close-on-exec eventfd
`EAGAIN` means a kick is already pending
`EINTR` is retried within the fixed three-attempt bound
sticky `wakeFailed` fault
the ring owns that reference and the phase becomes `closing`
later offers report `.wakeFailed` before publication with the caller's borrow untouched
later cuts and `arm` report `.wakeFailed`
drains accepted items to `.closed`
no producer-parking primitive and no `wasFull` flag
`close` and `cancel` are producer-serialized first admission cuts reporting `.cut` then `.alreadyCut`
the `cancel` cut also sets `cancelled`
accepted items remain drainable in FIFO order
`drain` is a nonblocking FIFO slow path
`deliverWake` drains the doorbell and delivers the pump item through `ownerPush` only
reporting `.ownerRefused` or `.noOwnerRoute` and never invoking the shared fallback
no per-item ticket
EOF
  li8_expect_paragraph "$sec" '**MPSC and its control turn.**' "interface MPSC paragraph" <<'EOF'
`Mpsc` is an opaque bounded data FIFO plus an independent bounded control FIFO over two `SlotTable`s
one short coordinator mutex
`new dataCapacity controlCapacity` requires both capacities in `1..UInt64.max`
typed `IO.Error.userError` naming the capacity
no eager allocation proportional to capacity
each producer's accepted items stay FIFO
borrowed offer pre-marks a non-scalar payload multi-threaded before admission, retains once on acceptance and neither retains nor drops on refusal
`tryOffer`/`tryOfferControl` are borrowed nonblocking offers
`offer`/`offerControl` are `Task.Async` blocking offers
park the producer computation, never a carrier
cancellation before admission enqueues nothing
an accepted value is never retracted
sealing or destroying the queue wakes a parked producer with `.closed` while enqueuing nothing
`takeDataBatch max` (FIFO, `max = 0` empty)
`takeControl`
charged to `inFlight`
`settleInFlight` accounts processing, which never drops a payload
`sealData` and `sealControl` are independent idempotent admission cuts
`finish` returns `.settled`/`.notSealed`/`.blocked`
moves the phase to `closed` only when both cuts are sealed and data, control and in-flight counts are zero
`drainSettled` is that predicate without closing
`destroy` is the idempotent tombstone
wakes parked producers with `.closed`
Read-only observations are `dataCount`, `controlCount`, `inFlight`, `ownerArmed`, `ownerWakeRefusedCount`, `dataWaiterCount` and `controlWaiterCount`
EOF
  li8_expect_paragraph "$sec" 'The owner wake target is strict.' "interface owner wake strict paragraph" <<'EOF'
`attachOwner q target` accepts only a `WakeTarget` with `ownerPush = some push`
typed `IO.Error.userError` naming the missing owner route and stating that a shared fallback is never stored or invoked
duplicate attach throws a typed `userError` naming the duplicate attach
target's fallback is never stored or called
`awaitOwner q` first requires an attached route
arms the native wake bit only when the queue is visibly empty and open
parks the owner computation until a publication or destroy consumes that arm and pushes one wake item through the stored strict owner route
refused owner push increments `ownerWakeRefusedCount` and never falls back to a shared route
owner-stop capability pre-registers a `.closed` settlement
capability-less context that carries an executor token refuses `.closed` before parking
`offer`/`offerControl` follow the same owner-stop/refusal contract on `.closed`
control ring's capacity, admission cut and waiter list are independent of the data ring
EOF
  li8_expect_paragraph "$sec" '`MpscControl.turn q maxControl maxData keepaliveDue`' "interface control turn paragraph" <<'EOF'
snapshots `controlCount` at entry
takes at most `min maxControl snapshot` control items in FIFO order and then at most `maxData` data items
reports the close phase in a `TurnResult`
Control items arriving after the snapshot wait for the next turn
`keepaliveDue` is an owner-local `Bool` echoed from the caller and never enqueued or counted against control capacity
`MpscControl.keepaliveDue now deadline` is the pure comparison `deadline ≤ now`
EOF
  li8_expect_paragraph "$sec" '**Wake adapters and their registration.**' "interface wake adapters paragraph" <<'EOF'
`WakeRouteKind` (`.pinned`, `.shared`, `.external`)
`WakeRefusal` (`.wrongOwner`, `.alreadyAttached`, `.stopped`, `.invalidWorker`, `.closed`)
`WakeAttachResult` (`.attached registration` or `.refused reason`)
opaque `WakeRegistration`
registration is retained for one attachment
`routeKind`, `ownerWorker?` (`some w` for pinned/shared, `none` for external)
`matchesOwner token worker` (compares `OwnerToken.same` and the normalized worker, never the writable `Ctx.worker`; external always `false`)
`isClosed` and `close` observe and detach it
`target` produces the strict `WakeTarget` used by `Mpsc.attachOwner`/`SpscConsumer.deliverWake` with a closed-bit-gated `ownerPush` and a no-op refusal-sink fallback
`close` is idempotent, clears only the live slot matching this registration's id
stale close cannot disturb a newer attachment
does not change handoff queue state
no `needsWake` flag and no public kick
close or stop never frees a descriptor or pointer while a producer can still push
EOF
  li8_expect_paragraph "$sec" '- **Pinned connection (`PinnedConn.attachWake`).**' "interface pinned adapter bullet" <<'EOF'
Called inside a `Pinned` step on the connection's owner lane
validates the calling step's opaque firing-lane identity against the connection's `PinnedEnv` token and normalized worker
returning `.refused .wrongOwner` rather than throwing on mismatch
refuses `.stopped` when the owner's route is no longer live and `.alreadyAttached` when a live registration exists
route kind `.pinned`, owner worker `some env.owner` and the connection's executor token
strict owner push is the connection's foreign-safe `env.admissionPush`
`.refused` with no shared fallback
`PinnedConn.ofConn` runs as `IO PinnedConn`
private attachment cell
`close` clears the matching id so a fresh attach after detach succeeds and a stale registration's prompt is refused
EOF
  li8_expect_paragraph "$sec" '- **Shared executor (`SharedWake`).**' "interface shared adapter bullet" <<'EOF'
`SharedWake.new e worker` creates a setup handle for one fixed, normalized worker
index outside `[0, workerCount)` is refused loudly with a typed `IO.Error.userError` naming the worker and the executor's worker count
setup may run on any thread
`attach` refuses `.stopped` when the executor stopped admitting work and `.alreadyAttached` while a registration is live
returns a `.shared` registration whose strict push is `Sched.Executor.tryPushPinnedRaw e worker`
scheduler-parked owner and runs the installed carrier wake for a native-poll-parked owner
publish-before-arm and arm-before-wait cross scheduler-parked and native-poll idle states on the same worker
stale kick after detach or stop is refused or accepted-and-served, never silently lost
`SharedWake.ownerWorker?` reports the fixed normalized worker
`SharedWake.close` closes the live registration and frees the slot for a fresh attach while the stale registration stays closed
EOF
  li8_expect_paragraph "$sec" '- **External OS-thread worker (`ExternalWorker`).**' "interface external adapter bullet" <<'EOF'
`ExternalWorker.new` starts one dedicated OS thread (`IO.asTask` at `Task.Priority.dedicated`)
target-local `Std.Mutex`/`Std.Condvar`
FIFO `Task.Item` queue and `open`/`closing`/`stopped` admission state
`spawn` admits only while `open`, creates the task's join cell and cancellation token, enqueues its root item and returns an ordinary `Task.Task`
closing or stopped worker throws a typed `IO.Error.userError` ("ExternalWorker.spawn: the worker is closing or stopped, so the task was not enqueued") and enqueues nothing
private context makes `resume`, `routeAt` and `resumeShared` all enqueue back onto the same worker queue
`ownerWake`, `ownerStop` and `executorToken` absent, `workerKnown` false and empty `local`
every queued item runs on that thread at index 0
`Task.Async.await` and `Task.cancel` therefore cross threads through ordinary task handles
`attachWake` refuses `.alreadyAttached` while an open worker has a live registration and `.refused .stopped` while closing/stopped
returns a `.external` registration with `ownerWorker? = none` whose `matchesOwner` is always false
strict push enqueues under the same target-local lock that checks the `open` phase and the live registration id
`shutdownAndWait` idempotently moves an `open` worker to `closing`, wakes the thread, lets it drain queued items and internal continuations accepted while it lives, waits until `stopped`, and rethrows a recorded uncaught step failure
no forced interrupt
accepted work that never quiesces makes the wait unbounded until cancelled or settled
blocked task handles are not guaranteed to settle after stop
EOF
  li8_expect_paragraph "$sec" 'The external worker is a target-local Lean queue' "interface external worker limit paragraph" <<'EOF'
The external worker is a target-local Lean queue, not a nonblocking lock-free adapter
producers take its short `Std.Mutex` to enqueue or admit, so a producer may briefly block on the worker lock
internal `Std.Condvar` parks the dedicated thread
direct consumer target for `Mpsc.attachOwner` (durable arm/wake)
target for an explicit `SpscConsumer.deliverWake` pump driven by an owner lane or caller
pump item is enqueued on the dedicated thread and runs there
It is not a blocking SPSC consumer
SPSC exposes no Lean-visible eventfd descriptor or blocking wait
`arm`/`tryDrainWake`/`deliverWake`/`drain` remain nonblocking polling/drain operations
autonomous blocking SPSC wait on the external thread is unsupported without a new C/eventfd API
`ParkedLane.Home` and `Task.Sync.Channel` are unchanged and remain separate primitives
EOF
  li8_expect_paragraph "$sec" '**Refusals and voices.**' "interface refusals paragraph" <<'EOF'
Adapter attaches and handoff mutations report typed constructors (`.refused reason`, `.wrongOwner`, `.alreadyAttached`, `.full`, `.closed`, `.ownerRefused`, `.noOwnerRoute`, `.wakeFailed`, `.blocked`, `.notSealed`, `.drain`, `.armed` and the rest of the result inductives above) rather than string-matching errors
Setup and misuse failures throw typed `IO.Error.userError` values naming the operation and the violated condition
`SharedWake.new`'s out-of-range worker
`ExternalWorker.spawn`'s closing/stopped worker
`Mpsc.new`'s invalid capacity
`Mpsc.attachOwner`'s missing owner route or duplicate attach
`Mpsc.awaitOwner`'s missing attached route
not rows of the D35 stable refusal-message table in §9
no MT row is claimed for them here
EOF
  li8_check_links "$doc" "$sec" "interface lane-handoff section"
  cat "$sec" >>"$tmp/li8-added-passages.txt"
}

li8_check_async_section() {
  local root="$1"
  local doc="$root/docs/async-guide.md"
  local sec="$tmp/li8-async-section.md" code="$tmp/li8-async-code.txt"
  li8_section "$doc" 3 "Lane handoffs and wake adapters" "$sec" "async-guide lane-handoff section"
  li8_expect_paragraph "$sec" '`LeanIn.Runtime.LaneHandoff` exposes three specialised handoff shapes' "async-guide introduction" <<'EOF'
`LeanIn.Runtime.LaneHandoff` exposes three specialised handoff shapes beside `Task.Sync.Channel` and `ParkedLane.Home`
all reachable from a compiled `async def` without a new compiler form
the SPSC ring (`Spsc`)
bounded MPSC queue with its independent control ring (`Mpsc`) and the bounded `MpscControl.turn` policy
common `SlotTable`/`WakeTarget` core
Every effect verb has a row in the [interface awaitability table](interface.md#awaitability-table)
Nothing in the family is a classifier-recognized `machine-direct` name and no new `Awaitable` instance is added
three `Task.Async` MPSC operations (`Mpsc.offer`, `Mpsc.offerControl`, `Mpsc.awaitOwner`) are ordinary task-layer computations awaited through the existing op route
EOF
  awk '
    BEGIN { inside=0 }
    /^[ \t]*```lean[ \t]*$/ { inside=1; next }
    /^[ \t]*```[ \t]*$/ { if (inside) { inside=0; next } }
    inside { print }
  ' "$sec" >"$code" || setup_error "docs-surface: could not extract async-guide code block"
  li8_expect_literals "async-guide code block" "$code" <<'EOF'
LeanIn.Async.awaitOp push
LeanIn.Runtime.LaneHandoff.Mpsc.offer q item
EOF
  li8_expect_paragraph "$sec" 'or `await (LeanIn.Async.Machine.awaitOp push' "async-guide op-route paragraph" <<'EOF'
LeanIn.Async.Machine.awaitOp push
`Task.Async.await` from monadic code
SPSC nonblocking verbs
`Mpsc.tryOffer`/`tryOfferControl`/`takeDataBatch`/`takeControl`/`sealData`/`sealControl`/`finish`/`destroy` and `MpscControl.turn` are `IO`/`BaseIO` calls (class `io`/`plumbing`)
not awaited as effects
EOF
  li8_expect_paragraph "$sec" '**Layout that fits the operations.**' "async-guide layout paragraph" <<'EOF'
`SpscRing.new` (power-of-two capacity, both sides attach one producer and one consumer with fixed owner ids)
`Mpsc.new dataCapacity controlCapacity` (both capacities at least 1
Producers use `tryOffer`/`tryOfferControl` for a nonblocking refusal (`.full`/`.closed` with the borrow untouched)
`offer`/`offerControl` to park the producer computation until space frees, a seal or a destroy returns `.closed`
`Mpsc.awaitOwner` waits for work while armed
`takeDataBatch max` and `takeControl` move items and charge them to `inFlight`
`settleInFlight` retires the accounted work
`MpscControl.turn q maxControl maxData keepaliveDue`
bounded control prefix first, then bounded data batch
sole consumer polls `tryTake`/`drain` and registers the wake edge with `arm`
pump loop drains the durable doorbell with `deliverWake` and enqueues the pump item through the target
`SpscProducer.close`/`cancel` or `Mpsc.sealData`/`sealControl` stop new offers
for MPSC `finish` reports `.settled` once both cuts are sealed and all counts are zero
EOF
  li8_expect_paragraph "$sec" '**Owner wake routes and adapter crossings.**' "async-guide owner-wake paragraph" <<'EOF'
Do not invent a shared fallback for pinned or owner-bound work
`Mpsc.attachOwner` accepts only a `WakeTarget` with `ownerPush = some push` and never stores or calls `fallback`
`Mpsc` publications, seals and destroy push one wake item through that strict route when an arm is owed
refused push is recorded rather than rerouted, and `awaitOwner` consumes that wake while parked
Obtain that target from a `WakeRegistration`
`PinnedConn.attachWake` inside a `Pinned` body on the connection owner lane
`SharedWake.new e worker` plus `attach` for one fixed shared executor worker (both scheduler-parked and native-poll idle modes)
`ExternalWorker.new` plus `attachWake` for one dedicated OS thread
`reg.target` for `Mpsc.attachOwner` and `SpscConsumer.deliverWake`
`reg.close` to detach (idempotently; a fresh attach gets a fresh registration)
`ExternalWorker.spawn` runs a computation on the dedicated thread and returns an ordinary `Task.Task`; await or cancel it through the task layer
adapters report `WakeAttachResult` (`.attached`/`.refused` with `WakeRefusal`) rather than throwing on refusal
setup errors (`SharedWake.new` out of range, `ExternalWorker.spawn` after closing, invalid MPSC capacity, duplicate or owner-less `attachOwner`, `awaitOwner` before attach) throw typed `IO.Error.userError` naming the operation
EOF
  li8_expect_paragraph "$sec" '**Limits, stated.**' "async-guide limits paragraph" <<'EOF'
No new `Awaitable` instance or classifier `machine-direct` form is added; only the rows in the interface table describe the new verbs.
`ExternalWorker` is a target-local Lean `Std.Mutex`/`Std.Condvar` queue on one dedicated OS thread: producers briefly take its lock to enqueue, an uncaught step error is rethrown by `shutdownAndWait`, and there is no forced interrupt, so accepted work that never quiesces makes shutdown wait unbounded.
SPSC has no blocking external consumer because its eventfd descriptor is not exposed to Lean and its operations are nonblocking; external-worker SPSC use is the explicit `deliverWake` pump, not an autonomous blocking wait.
MPSC producers park the computation, not a carrier
SPSC hot-path refusal has no producer parking, ticket or `wasFull` flag
sticky `wakeFailed` is a reserved fault branch and not a recoverable state
These adapters make no claimed sub-microsecond dispatch or latency guarantee; no timing claim is made here.
EOF
  li8_check_links "$doc" "$sec" "async-guide lane-handoff section"
  cat "$sec" >>"$tmp/li8-added-passages.txt"
}

li8_check_design12() {
  local root="$1"
  local doc="$root/docs/design/12-machine-spec.md"
  local sec="$tmp/li8-design12-section.md" block="$tmp/li8-design12-block.txt"
  li8_section "$doc" 2 "The await story: context-independence and delivery" "$sec" "design/12 delivery section"
  li8_locate_block "$sec" '**Lane handoffs and wake adapters add no compiler form.**' "$block" "design/12 no-compiler-form paragraph"
  li8_expect_literals "design/12 no-compiler-form paragraph" "$block" <<'EOF'
`LeanIn.Runtime.LaneHandoff` modules
`PinnedConn.attachWake`/`SharedWake`/`ExternalWorker` adapters introduce no classifier-recognized name, no new `Awaitable` instance and no new awaitability class
Their `Task.Async` verbs (`Mpsc.offer`, `offerControl`, `awaitOwner`) are machine-op task-layer computations awaited through the existing `awaitOp`/`Machine.awaitOp` route (or `Task.Async.await` in monadic code), not compiler forms
`PinnedConn.attachWake` is a `Pinned` operation run from a pinned body, not an await form
Wake delivery follows the operation/handoff target
`Mpsc` and `SpscConsumer.deliverWake` push wake items only through the registration's strict `ownerPush`
pinned connection's owner lane, a fixed shared executor worker, or the external worker's target-local queue
never through a shared fallback
refused push is reported through the handoff result or refusal count
classification side stays context-independent
classifier-recognized machine-direct groups in `LeanIn/Async.lean` are unchanged
no `async def` source shape or emitted declaration changes
EOF
  li8_check_links "$doc" "$block" "design/12 no-compiler-form paragraph"
  cat "$block" >>"$tmp/li8-added-passages.txt"
}

li8_check_glossary() {
  local root="$1"
  local doc="$root/docs/design/00-glossary.md"
  local rows="$tmp/li8-glossary.tsv" err="$tmp/li8-glossary.err"
  local symf="$tmp/li8-gloss-sym.txt" sumf="$tmp/li8-gloss-sum.txt" rowtext="$tmp/li8-gloss-rows.md"
  local term count sym norm expected
  if ! li8_parse_glossary "$doc" "$rows" "$err"; then
    setup_error "docs-surface: malformed glossary table" "$(cat "$err")"
  fi
  : >"$rowtext"
  for term in "${li8_glossary_terms[@]}"; do
    count="$(awk -F'\t' -v k="$term" '$1 == k { n++ } END { print n+0 }' "$rows")"
    [ "$count" -eq 1 ] ||
      assertion_failed "docs-surface: glossary row [$term] appears $count time(s), expected 1"
    : >"$symf"; : >"$sumf"
    awk -F'\t' -v k="$term" -v symf="$symf" -v sumf="$sumf" '
      $1 == k { print $2 > symf; print $4 > sumf }
    ' "$rows"
    sym="$(cat "$symf")"
    norm="$(printf '%s' "$sym" | sed 's/`//g; s/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]][[:space:]]*/ /g')"
    cat "$sumf" >>"$rowtext"
    printf '\n' >>"$rowtext"
    case "$term" in
      'Lane handoff')
        expected='LeanIn.Runtime.LaneHandoff'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
The common core (`WakeTarget`, result inductives, `SlotTable`)
the SPSC ring
bounded MPSC queue with its `MpscControl` turn
re-exported publicly from `Net.lean` and independent of `ParkedLane.Home`/`Task.Sync.Channel`
EOF
        ;;
      'Wake target')
        expected='LaneHandoff.WakeTarget'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
optional foreign-safe `ownerPush` beside a shared `fallback`
`deliver` reports `.ownerAccepted` or falls back once on refusal
strict handoff paths and adapter registrations never invoke the fallback
EOF
        ;;
      'Wake registration')
        expected='LeanIn.Runtime.WakeRegistration'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
opaque one-attachment registration from `PinnedConn.attachWake`, `SharedWake.attach` or `ExternalWorker.attachWake`
route kind, optional owner worker, `matchesOwner`, `isClosed`, idempotent `close`, and a strict `target`
EOF
        ;;
      'Slot table')
        expected='LaneHandoff.SlotTable'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
opaque native slot array with borrowed and owned publication
mark-before-release ordering, move-out take, close and an idempotent destroy tombstone
residual ready payloads are dropped once by destroy or the finalizer
EOF
        ;;
      'SPSC ring')
        expected='LaneHandoff.SpscRing / SpscProducer / SpscConsumer'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
bounded power-of-two ring with exclusive owner ids
wait-free mutex-free `tryOffer`/`tryTake` hot path
packed tail-and-armed publication
coalesced eventfd doorbell with sticky `wakeFailed`
explicit full/close/cancel/drain boundaries
EOF
        ;;
      'MPSC queue and control priority')
        expected='LaneHandoff.Mpsc / MpscControl.turn'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
opaque bounded data FIFO beside an independent bounded control FIFO over `SlotTable`s
per-producer FIFO
task-level producer parking
strict attached owner wake route
seal/finish/drain settlement
bounded control-prefix-then-data owner turn with owner-local keepalive
EOF
        ;;
      'Shared wake')
        expected='LeanIn.Runtime.SharedWake'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
setup handle for one normalized worker of a shared executor
`attach` returns a `.shared` `WakeRegistration` whose strict push is `tryPushPinnedRaw`
crossing scheduler-parked and native-poll idle modes on that worker
`close` frees the slot for a fresh attach
EOF
        ;;
      'External worker')
        expected='LeanIn.Runtime.ExternalWorker'
        [ "$norm" = "$expected" ] || assertion_failed "docs-surface: glossary [$term] symbol is [$norm], expected [$expected]"
        li8_expect_literals "glossary row [$term]" "$sumf" <<'EOF'
One dedicated OS thread with a target-local `Std.Mutex`/`Std.Condvar` FIFO queue and `open`/`closing`/`stopped` admission
`spawn` returns an ordinary `Task.Task`
`attachWake` gives an `.external` registration
`shutdownAndWait` drains accepted work and rethrows a recorded failure
EOF
        ;;
    esac
  done
  li8_check_links "$doc" "$rowtext" "glossary added rows"
  cat "$rowtext" >>"$tmp/li8-added-passages.txt"
}

li8_check_decisions() {
  local root="$1"
  local doc="$root/docs/decisions.md"
  local title='D37 — Lane-handoff cores are native trusted state machines behind private externs, with public adapters and controls exposing SPSC/MPSC without changing ParkedLane or Channel.'
  local settled_line open_line d37_line d36_line d39_line d40_line d41_line last_dxx rc=0
  local sec="$tmp/li8-d37-section.md" open_sec="$tmp/li8-open-section.md" open_block="$tmp/li8-open-block.txt"
  settled_line="$(li8_find_heading "$doc" 2 "Settled")" ||
    assertion_failed "docs-surface: decisions missing heading [## Settled]"
  open_line="$(li8_find_heading "$doc" 2 "Open")" ||
    assertion_failed "docs-surface: decisions missing heading [## Open]"
  d37_line="$(li8_find_heading "$doc" 3 "$title")" || {
    rc=$?
    if [ "$rc" -eq 4 ]; then assertion_failed "docs-surface: decisions duplicate D37 heading"; fi
    assertion_failed "docs-surface: decisions missing D37 heading [$title]"
  }
  d36_line="$(awk '/^### D36 / { print NR; exit }' "$doc")"
  [ -n "$d36_line" ] || assertion_failed "docs-surface: decisions missing D36 heading"
  d38_line="$(awk '/^### D38 / { print NR; exit }' "$doc")"
  [ -n "$d38_line" ] || assertion_failed "docs-surface: decisions missing D38 heading"
  d39_line="$(awk '/^### D39 / { print NR; exit }' "$doc")"
  [ -n "$d39_line" ] || assertion_failed "docs-surface: decisions missing D39 heading"
  d40_line="$(awk '/^### D40 / { print NR; exit }' "$doc")"
  [ -n "$d40_line" ] || assertion_failed "docs-surface: decisions missing D40 heading"
  d41_line="$(awk '/^### D41 / { print NR; exit }' "$doc")"
  [ -n "$d41_line" ] || assertion_failed "docs-surface: decisions missing D41 heading"
  d42_line="$(awk '/^### D42 / { print NR; exit }' "$doc")"
  [ -n "$d42_line" ] || assertion_failed "docs-surface: decisions missing D42 heading"
  d43_line="$(awk '/^### D43 / { print NR; exit }' "$doc")"
  [ -n "$d43_line" ] || assertion_failed "docs-surface: decisions missing D43 heading"
  [ "$settled_line" -lt "$d36_line" ] && [ "$d36_line" -lt "$d37_line" ] && [ "$d37_line" -lt "$d38_line" ] && [ "$d38_line" -lt "$d39_line" ] && [ "$d39_line" -lt "$d40_line" ] && [ "$d40_line" -lt "$d41_line" ] && [ "$d41_line" -lt "$d42_line" ] && [ "$d42_line" -lt "$d43_line" ] && [ "$d43_line" -lt "$open_line" ] ||
    assertion_failed "docs-surface: D37/D38/D39/D40/D41/D42/D43 headings are not structurally in order before Open under Settled" \
      "settled=$settled_line d36=$d36_line d37=$d37_line d38=$d38_line d39=$d39_line d40=$d40_line d41=$d41_line d42=$d42_line d43=$d43_line open=$open_line"
  last_dxx="$(awk -v open="$open_line" '/^### D[0-9]+ / { if (NR < open) last=NR } END { print last+0 }' "$doc")"
  [ "$last_dxx" -eq "$d43_line" ] ||
    assertion_failed "docs-surface: D43 is not the last Dxx heading before Open" "last=$last_dxx d43=$d43_line"
  li8_section "$doc" 3 "$title" "$sec" "decisions D37 section"
  li8_expect_paragraph "$sec" '**What it decides.**' "decisions D37 What it decides" <<'EOF'
`LeanIn/Runtime/LaneHandoff` keeps the queue-neutral vocabulary in `Core.lean`
`c/lane_handoff_common.c`
bounded SPSC ring in `Spsc.lean` over `c/lane_handoff_spsc.c`
bounded MPSC queue plus control turn in `Mpsc.lean`/`MpscControl.lean` over `c/lane_handoff_mpsc.c`
`extern_lib lane_handoff_common`, `lane_handoff_mpsc` and `lane_handoff_spsc`
`lakefile.lean:46-70`
`ParkedLane.Home` and `Task.Sync.Channel` are unchanged and remain separate primitives
`PinnedConn.attachWake`, `SharedWake`, `ExternalWorker`, `WakeRegistration`
pinned connection's owner lane, one fixed shared-executor worker, or one dedicated OS thread
`LeanIn/Runtime/Net.lean` publicly imports the four handoff modules
`nix develop -c lake exe controls --lane-handoff`, 13 cases
over only the public API
EOF
  li8_expect_paragraph "$sec" '**HCORE common core (C1–C5).**' "decisions D37 HCORE" <<'EOF'
`SlotTable` (`Core.lean:275`, `c/lane_handoff_common.c:42-56`) is a fixed-capacity native slot array with no queue policy
empty -> claimed -> ready
`tryPublish` is borrowed
refusal (`occupied`/`closed`/`outOfRange`) leaves the caller's reference untouched
`tryPublishOwned` consumes its owned argument on every branch and hands the same reference back on refusal
`close` closes admission while ready slots stay takeable/clearable
`destroy` is the idempotent tombstone
shell finalizer drops residual ready payloads once at quiescence
`WakeTarget` holds an optional foreign-safe `ownerPush` beside a shared `fallback`
`deliver` reports `.ownerAccepted` or invokes the fallback once on refusal
strict handoff calls use only `ownerPush`
EOF
  li8_expect_paragraph "$sec" '**SPSC lock-free hot path and explicit slow paths (H1–H11).**' "decisions D37 SPSC" <<'EOF'
`SpscRing`/`SpscProducer`/`SpscConsumer` (`Spsc.lean:103`) are opaque
power-of-two capacity `1 <= C < 2^62`
each side attaches once with a fixed owner id and every operation checks it (`.wrongOwner` on mismatch, `.alreadyAttached`/`.closed` on duplicate/post-cut attach)
wait-free and mutex-free
packed `tail_armed` word (63-bit tail + high armed bit)
separate 63-bit head
occupancy is a modular 63-bit difference
no per-item ticket, `Join`, waiter or result cell
CAS `(head, unarmed) -> (head, armed)`
nonblocking close-on-exec eventfd doorbell
`EAGAIN` meaning a kick is already pending
`EINTR` retried within at most three attempts (`SPSC_DOORBELL_ATTEMPTS = 3`, `c/lane_handoff_spsc.c:96-97`)
sticky `wake_failed` fault and moves phase to `closing`
publication or first cut that caused the failure is still applied
the ring owns the published reference and the caller must not retry it as refused
later offers report `.wakeFailed` before publication with the borrow untouched
later cuts/`arm` report `.wakeFailed`
sole consumer still drains to `.closed`
`.full` leaves the borrow untouched and issues no wake
no producer parking or `wasFull` flag
`close`/`cancel` are producer-serialized first admission cuts reporting `.cut`/`.alreadyCut`
cancel sets `cancelled`
claim the armed bit to kick even when empty
accepted items drainable FIFO
`drain` is a nonblocking FIFO loop
`deliverWake` drains the doorbell and calls `ownerPush` only, reporting `.ownerRefused`/`.noOwnerRoute`, never the shared fallback
EOF
  li8_expect_paragraph "$sec" '**MPSC bounded queue, independent control, strict owner target and control turn (MH1–MH6/MHB1, MH7/MC1–MC5).**' "decisions D37 MPSC" <<'EOF'
`Mpsc` (`Mpsc.lean:210`) is opaque
bounded data and control FIFOs over two `SlotTable`s
one short coordinator `pthread_mutex_t`
owner wake arm bit and lifecycle (`c/lane_handoff_mpsc.c:37-61`)
Both capacities are validated in Lean in `1..UInt64.max` (`new`, `Mpsc.lean:859`)
no critical section allocates a Lean object, drops a reference, invokes `lean_apply_*` or calls HCORE take/destroy
`destroy`/finalizer drop residual ready payloads once outside the mutex
Borrowed offers pre-mark non-scalar payloads MT before admission, retain once on acceptance and leave refcount unchanged on refusal
take moves the owned reference into the FIFO batch without extra counting
`settleInFlight` only accounts and never drops
fresh `Join` and cancellation watch beside the waiter-list mutex
coordinator transition then takes the waiter list so a wake cannot overtake a park decision
cancellation before admission enqueues nothing and an accepted value is never retracted
`sealData`/`sealControl` are independent admission cuts
`finish` yields `.settled`/`.notSealed`/`.blocked`
moves the phase to `closed` only when both cuts are sealed and data/control/in-flight counts are zero
`drainSettled` is that predicate without closing
`destroy` is the idempotent tombstone and wakes parked producers with `.closed`
`attachOwner` accepts only a `WakeTarget` with `ownerPush = some push`
duplicate or missing owner route throws typed `IO.Error.userError`
fallback never stored/invoked
`awaitOwner` requires an attached route
checks the durable pending bit and arms only when empty and open
publication/destroy consuming the arm pushes exactly one wake item through the strict route
refused push increments `ownerWakeRefusedCount` and never falls back
owner-stop capability settles `.closed`
capability-less context carrying an executor token refuses before parking
`MpscControl.turn` snapshots `controlCount`
`min maxControl snapshot` control items FIFO then at most `maxData` data items
owner-local `keepaliveDue` `Bool`
`keepaliveDue now deadline := deadline <= now` is pure
reports the phase; arrivals during the turn wait for the next
EOF
  li8_expect_paragraph "$sec" '**Public adapters and controls (LI1–LI5).**' "decisions D37 public adapters" <<'EOF'
`Net.lean` publicly imports the handoff modules (lines 8-11)
`WakeRouteKind`/`WakeRefusal`/`WakeAttachResult`/`WakeRegistration` (`Net.lean:639-771`)
`PinnedConn.attachWake` (`Net.lean:1814`) runs in `Pinned`
refuses `.wrongOwner`/`.stopped`/`.alreadyAttached`
`env.admissionPush`
`PinnedConn.ofConn` is `IO PinnedConn` with a private attachment cell
`SharedWake.new` (`Net.lean:863`) accepts a normalized worker below `workerCount`
out-of-range throws a typed `userError` naming worker and count
setup on any thread
`attach` (`Net.lean:882`) returns a `.shared` registration whose strict push is `Sched.Executor.tryPushPinnedRaw e worker`
crossing scheduler-parked and native-poll modes with no lost wakeup
`close` frees the slot for a fresh attach
`ExternalWorker` (`Net.lean:965`) runs one dedicated OS thread via `IO.asTask` + `Task.Priority.dedicated`
target-local `Std.Mutex`/`Std.Condvar` FIFO queue
`spawn` (`Net.lean:1101`) admits only while open
closing/stopped throws typed userError and enqueues nothing
creates a private `Task.Ctx` routing `resume`/`routeAt`/`resumeShared` back to the same worker with no owner/token/local
returns an ordinary `Task.Task`
`attachWake` (`Net.lean:1131`) gives `.external`/`ownerWorker?=none`/`matchesOwner=false`
`shutdownAndWait` (`Net.lean:1161`) moves open→closing, drains queued and internal continuations accepted while live, waits for stopped, and rethrows a recorded failure
`WakeRegistration` (`Net.lean:700`) observes route kind, optional owner worker
`matchesOwner` (token equality plus normalized worker; writable `Ctx.worker` never read), closed state
`target` provides strict owner push with a no-op refusal-sink fallback
idempotent `close` clears only matching live id
stale close/reattach semantics hold
The `controls --lane-handoff` mode exposes 13 cases through public APIs (4 SPSC, 5 MPSC/MpscControl, 4 adapter; records `record:lanehandoff|case=...|done=1`, setup exit 2, assertion exit 1)
contracts are `tests/lane-handoff-core-contract.md` C1–C5, `tests/spsc-handoff-contract.md` H1–H11, `tests/mpsc-handoff-contract.md` MH1–MH6/MHB1, `tests/mpsc-control-contract.md` MH7/MC1–MC5, and `tests/lane-integration-contract.md` LI1–LI5
Preservation controls C5, H7, MH6 and the existing ParkedLane/Channel contracts keep `ParkedLane.Home` and `Task.Sync.Channel` unchanged
EOF
  li8_expect_paragraph "$sec" '**Trusted native rows (C11 atomics, eventfd, pthread mutex, external class/refcount/mark_mt).**' "decisions D37 trusted rows" <<'EOF'
The native cores add trusted statements, not Lean axioms or theorems
C11 `_Atomic` slot-state and packed `tail_armed`/`head` publication and arm ordering
nonblocking close-on-exec `eventfd` doorbell semantics and the fixed retry bound
one `pthread_mutex_t` coordinator in MPSC
Lean target-local `Std.Mutex`/`Std.Condvar` in `ExternalWorker`
Lean external classes registered with `pthread_once`
empty `foreach` for slot/SPSC shells
child-reporting `foreach` for the MPSC shell
payload `lean_mark_mt` before publication
last-shell finalizer cleanup
GC quiescence
[`primitive-theory.md`](primitive-theory.md) ("Lane-handoff native cores and wake adapters")
[`proof-strategy.md`](proof-strategy.md) §2/§6
tested evidence at the public/native boundary, not a proof or refinement
no weak-memory, scheduler-semantic or performance proof is claimed
no Lean axiom, theorem, `IO.Promise`, scheduler primitive or classifier entry is added (`#print axioms` unchanged)
EOF
  li8_expect_paragraph "$sec" '**Limits.**' "decisions D37 limits" <<'EOF'
No weak-memory or refinement proof is claimed for any native state machine or adapter
pthread mutex/condvar order and fairness are unspecified
no latency, fairness, throughput or sub-microsecond end-to-end dispatch claim is made (measurements belong to the benchmark records, not this decision)
No per-item ticket, `Join`, waiter or result cell exists on the SPSC hot path or in either handoff
SPSC has no producer parking or `wasFull` flag
sticky `wakeFailed` is a one-way fault branch
No external blocking SPSC consumer exists: the eventfd is private to C and the consumer API is nonblocking, so external-worker SPSC support is the explicit `SpscConsumer.deliverWake` pump only; a blocking SPSC wait would need a new C/eventfd API.
`ExternalWorker` is not lock-free: producers briefly take its target-local `Std.Mutex` to enqueue/admit, an uncaught step failure is recorded and rethrown by `shutdownAndWait`, and there is no forced interrupt, so accepted work that never quiesces makes shutdown wait unbounded and blocked handles are not guaranteed to settle after stop.
`WakeRefusal.invalidWorker` is part of the public refusal vocabulary but no attach path currently returns it
adapter refusals are typed constructors and setup errors are typed `IO.userError` messages, not new rows of the D35 stable refusal-message table
Finalizer quiescence is GC-driven and not prompt
there is no public native destroy for SPSC, and `SlotTable`/`Mpsc` destroy is the idempotent tombstone only
`ParkedLane.Home` and `Task.Sync.Channel` are unchanged
the handoffs add no shared fallback route for pinned/owner work
EOF
  li8_check_links "$doc" "$sec" "decisions D37 section"
  li8_section "$doc" 2 "Open" "$open_sec" "decisions Open section"
  li8_locate_block "$open_sec" 'The register has no open design decision' "$open_block" "decisions Open paragraph"
  li8_expect_literals "decisions Open paragraph" "$open_block" <<'EOF'
D43 is this register's last entry
D37's limits remain recorded in D37 above
native lane-handoff and adapter state machines are trusted, tested evidence rather than proved or refined
SPSC has no blocking external consumer (explicit `deliverWake` pump only)
sticky `wakeFailed` branch is one-way
`ExternalWorker` producers may briefly block on its target-local lock
its shutdown waits without a forced interrupt
`ParkedLane.Home`/`Task.Sync.Channel` are unchanged
D30's composition is not an open design decision
proof of it is a tracked follow-up
D36's native sync core limits
EOF
  li8_check_links "$doc" "$open_block" "decisions Open paragraph"
  cat "$sec" >>"$tmp/li8-added-passages.txt"
  cat "$open_block" >>"$tmp/li8-added-passages.txt"
}

li8_check_primitive() {
  local root="$1"
  local doc="$root/docs/primitive-theory.md"
  local sec6="$tmp/li8-prim-six.md" atom="$tmp/li8-prim-atom.txt"
  local sec="$tmp/li8-prim-section.md" final="$tmp/li8-prim-final.txt"
  li8_section "$doc" 2 '6. What is deliberately *not* in the theory' "$sec6" "primitive-theory section 6"
  li8_locate_block "$sec6" '- **Atomics.**' "$atom" "primitive-theory atomics bullet"
  li8_expect_literals "primitive-theory atomics bullet" "$atom" <<'EOF'
**Current exceptions (D36, D37):**
native sync core's trusted C state machine (`D36`) uses C11 `_Atomic` words beside its `pthread_mutex_t`
lane-handoff native cores (`D37`) use C11 `_Atomic` slot states and a packed `tail_armed`/`head` ring word beside their `pthread_mutex_t` coordinator and `eventfd` doorbell
The sync core's generic bindings live in `LeanInCore.Native.SyncCore`; the lane-handoff bindings remain private to their Lean adapters; neither is part of the public `Task.Sync` API
recorded under "Native sync core" and "Lane-handoff native cores and wake adapters"
no Lean atomics primitive or axiom is added
EOF
  li8_section "$doc" 2 "Lane-handoff native cores and wake adapters" "$sec" "primitive-theory lane-handoff section"
  li8_expect_paragraph "$sec" '`LeanIn.Runtime.LaneHandoff.Core`/`Spsc`/`Mpsc`/`MpscControl` stand on three native static libraries' "primitive-theory lane-handoff introduction" <<'EOF'
`LeanIn.Runtime.LaneHandoff.Core`/`Spsc`/`Mpsc`/`MpscControl` stand on three native static libraries
`extern_lib lane_handoff_common`, `lane_handoff_mpsc` and `lane_handoff_spsc` (`lakefile.lean:46-70`)
`c/lane_handoff_common.c` (the `SlotTable` slot array)
`c/lane_handoff_spsc.c` (the bounded SPSC ring and its eventfd doorbell)
`c/lane_handoff_mpsc.c` (the bounded MPSC coordinator over two child `SlotTable`s) (D37)
The public `Net.lean` wake adapters add no native code
`ExternalWorker` uses a target-local Lean `Std.Mutex`/`Std.Condvar` and one dedicated OS thread (`IO.asTask` + `Task.Priority.dedicated`)
`PinnedConn.attachWake` and `SharedWake` capture existing runtime push routes
EOF
  li8_expect_paragraph "$sec" '**Trusted external primitives and assumptions.**' "primitive-theory trusted primitives introduction" <<'EOF'
These are the native facts a proof would need and that this tree assumes without proof
EOF
  li8_expect_paragraph "$sec" '- **C11 atomics and publication/arm ordering.**' "primitive-theory C11 atomics bullet" <<'EOF'
`SlotTable` slots have an `_Atomic(uint64_t) state` in `{EMPTY 0, CLAIMED 1, READY 2}` beside `_Atomic` `closed`/`destroyed` words
`c/lane_handoff_common.c:42-56`
publisher claims empty→claimed with acquire
rechecks admission, marks a non-scalar payload MT, writes the pointer and release-publishes ready
taker/clearer claims ready with acquire, moves the pointer and release-stores empty
`destroy` claims one destruction with an acq_rel exchange
packs a 63-bit tail and bit-63 armed bit in one `_Atomic(uint64_t) tail_armed`, with a separate `_Atomic(uint64_t) head` and atomic `phase`/`cancelled`/`wake_failed`/`attached`/`refs` words
release-exchanges `tail_armed` to advance the tail and clear the armed bit together
consumer arm CASes `(head, unarmed) -> (head, armed)`
take acquire-loads `tail_armed`, clears the slot and release-stores head
trusted by construction; there is no weak-memory proof and no model of them
SPSC doorbell kick protocol is trusted rather than proved
EOF
  li8_expect_paragraph "$sec" '- **Nonblocking coalesced eventfd doorbell.**' "primitive-theory eventfd bullet" <<'EOF'
one `eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC)` (`c/lane_handoff_spsc.c:231-257`) and never exposes the descriptor to Lean
Only the publication or admission cut that claims the armed bit writes one binary kick
`EAGAIN` means a kick is already pending and is accepted
`EINTR` is retried within `SPSC_DOORBELL_ATTEMPTS = 3` (`:96-97`, `:181-217`)
persistent `EINTR` or other write/read failure sets the sticky `wake_failed` fault and moves phase to closing
drain is a nonblocking read consumed as `.woke` or `.noWake`
eventfd semantics, wake coalescing and fixed retry bound are assumed from Linux/POSIX; no latency or fairness claim follows
EOF
  li8_expect_paragraph "$sec" '- **`pthread_mutex_t` coordinator and waiter-list mutex.**' "primitive-theory pthread bullet" <<'EOF'
one `pthread_mutex_t lock` (`c/lane_handoff_mpsc.c:37-61`) serializing both rings' head/tail, admission seals, armed bit, `in_flight`, closed/destroyed and take-reservation state
producer admission/publication and the owner take transitions run under it
No critical section allocates a Lean object, drops a reference, invokes `lean_apply_*` or calls HCORE take/destroy
destroy/finalizer drop residual ready payloads after releasing the mutex
producer waiter lists and owner waiters are guarded by their own Lean `Std.Mutex` cells
coordinator-transition-before-waiter-list order that keeps a wake from overtaking a park decision
Mutex order and fairness are unspecified
`ExternalWorker` uses a target-local Lean `Std.Mutex`/`Std.Condvar` and a dedicated thread
producers may briefly block on that lock and no lock-free or nonblocking adapter claim is made (`Net.lean:965-1161`)
EOF
  li8_expect_paragraph "$sec" '- **Lean external classes, reference counting and `lean_mark_mt`.**' "primitive-theory external classes bullet" <<'EOF'
Each C core registers its external class once with `pthread_once`
`SlotTable` and SPSC shell classes register a non-null empty `foreach` and mark shells multi-threaded at creation
MPSC shell's `foreach` reports both child `SlotTable`s and its shell is MT-marked at creation
Stored payloads are marked multi-threaded before publication (`lane_payload_mark_mt`, `lane_mpsc_mark_mt`)
no payload is reachable through a shell's empty `foreach` before marking
Borrowed publication retains once only on success and leaves the caller's borrow unmarked/unretained/unreleased on refusal
owned publication stores the same reference without an extra increment or returns it on refusal
take moves the owned reference out without an extra count; `settleInFlight` never drops
Shell arguments are borrowed for synchronous calls and no raw shell pointer is held across calls
Result inductives cross as unboxed tags (nullary) or boxed constructors in declaration order, and no operation returns a NULL Lean object
Lean-ABI and reference-count rules are trusted, not modelled
EOF
  li8_expect_paragraph "$sec" '- **Capacity, FIFO and ownership protocol.**' "primitive-theory capacity bullet" <<'EOF'
SPSC capacity must be a positive power of two below `2^62`, checked in C with a typed user error before allocation
occupancy is `(tail - head) mod 2^63`, full and empty are modular/equality checks
one producer and one consumer attach once with fixed owner ids and every operation checks its owner before touching a slot
MPSC capacities are validated in Lean in `1..UInt64.max` (`Mpsc.lean:859`) before the two `SlotTable`s and coordinator are allocated
data and control rings have independent capacities, head/tail, seals and waiter lists
sole owner reservation per ring keeps `head` fixed until the reserved range is moved out
Producer parking is task-level: a fresh `Join` and cancellation watch are registered beside the waiter-list mutex
one final admission check under that mutex precedes insertion
take/seal/destroy completes its coordinator transition before taking the waiter list, so a wake cannot overtake a park decision
cancellation before admission enqueues nothing and an accepted value is never retracted
owner arm/wake bit is a durable coalesced flag under the coordinator mutex
strict owner route is captured in Lean and never falls back
EOF
  li8_expect_paragraph "$sec" '- **FD, slot and finalizer cleanup limits.**' "primitive-theory cleanup bullet" <<'EOF'
SPSC shells share an atomic reference count on the ring
last shell finalizer at GC quiescence drops residual queued payloads once, closes the eventfd descriptor, frees the slots and ring
`SlotTable` finalizer drops residual ready payloads once then frees the slot array and table
idempotent with `destroy`
MPSC finalizer tombstones both rings, drains residual ready payloads once outside the mutex, releases its two stored child `SlotTable` references, destroys the mutex and frees the coordinator
There is no public destroy for SPSC and no public native fd
`SlotTable`/`Mpsc` destroy is the idempotent tombstone, and finalizer quiescence is GC-driven and not prompt
Allocation failures are typed `IO.Error` in `new`; later failure branches remain source-level
`ExternalWorker` drops its thread handle and observes `stopped` through `shutdownAndWait`
no forced interrupt exists, so accepted work that never quiesces makes shutdown wait unbounded
EOF
  li8_expect_paragraph "$sec" '**Controls, and what they do not show.**' "primitive-theory controls paragraph" <<'EOF'
tested evidence, not proof or refinement
`tests/lane-handoff-core-contract.md` C1–C5 cover the slot API single-threaded
`tests/spsc-handoff-contract.md` H1–H11 cover the SPSC ring, doorbell/fault, close/cancel/drain and no-shared-fallback deliverWake (H7 preserves `ParkedLane.Home`)
`tests/mpsc-handoff-contract.md` MH1–MH6/MHB1 and `tests/mpsc-control-contract.md` MH7/MC1–MC5 cover MPSC offer/take/waiter park/close/seal/finish/destroy, strict owner wake, read-only counts, control priority/keepalive and `Task.Sync.Channel` preservation (MH6)
`tests/lane-integration-contract.md` LI1–LI5 cover the public pinned/shared/external adapters and controls
None proves the C state machines, the eventfd/pthread semantics, the adapter Lean code, or any weak-memory, liveness, fairness or performance property
no native fd, memory-layout or timing guarantee is claimed
EOF
  li8_locate_block "$sec" 'No new Lean axiom or theorem is added: the handoff cores and adapters' "$final" "primitive-theory closing paragraph"
  li8_expect_literals "primitive-theory closing paragraph" "$final" <<'EOF'
No new Lean axiom or theorem is added: the handoff cores and adapters add no `IO.Promise`, no scheduler primitive, no Bridge axiom or import edge, and `#print axioms` is unchanged
D7's register and the existing TCB history are retained
trusted native row is recorded in [`proof-strategy.md`](proof-strategy.md) §2/§6 and D37
`ParkedLane.Home` and `Task.Sync.Channel` are unchanged
EOF
  li8_check_links "$doc" "$final" "primitive-theory closing paragraph"
  cat "$atom" >>"$tmp/li8-added-passages.txt"
  cat "$sec" >>"$tmp/li8-added-passages.txt"
}

li8_check_proof_strategy() {
  local root="$1"
  local doc="$root/docs/proof-strategy.md"
  local sec2="$tmp/li8-proof-sec2.md" sec6="$tmp/li8-proof-sec6.md"
  local trusted="$tmp/li8-trusted.tsv" err="$tmp/li8-trusted.err"
  local rowf="$tmp/li8-proof-row.txt" para="$tmp/li8-proof-d37para.txt" bullet="$tmp/li8-proof-d37bullet.txt"
  local count
  local base_doc="$tmp/li8-base-proof.md"
  li8_section "$doc" 2 '2. The TCB, stated plainly' "$sec2" "proof-strategy section 2"
  if ! li8_parse_trusted_table "$sec2" "$trusted" "$err"; then
    setup_error "docs-surface: malformed trusted-base table" "$(cat "$err")"
  fi
  count="$(awk -F'\t' '$2 ~ /^\*\*The lane-handoff native cores and wake adapters\*\*/ { n++ } END { print n+0 }' "$trusted")"
  [ "$count" -eq 1 ] ||
    assertion_failed "docs-surface: trusted-base table has $count lane-handoff row(s), expected 1"
  : >"$rowf"
  ROWF="$rowf" awk -F'\t' '
    $2 ~ /^\*\*The lane-handoff native cores and wake adapters\*\*/ {
      print $2 > outfile; print $3 > outfile; print $4 > outfile
    }
    BEGIN { outfile=ENVIRON["ROWF"] }
  ' "$trusted"
  li8_expect_literals "trusted-base lane-handoff row" "$rowf" <<'EOF'
**The lane-handoff native cores and wake adapters**
C11 `_Atomic` slot states and packed `tail_armed`/`head` publication/arm ordering
nonblocking coalesced `eventfd` doorbell
MPSC `pthread_mutex_t` coordinator
Lean external-class/finalizer/ref-count/`lean_mark_mt` rules
`np_lane_slot_*`/`np_spsc_*`/`np_lane_mpsc_*` families
`c/lane_handoff_{common,spsc,mpsc}.c`
`extern_lib` blocks at `lakefile.lean:46-70`
`ExternalWorker`'s dedicated OS thread with target-local Lean `Std.Mutex`/`Std.Condvar` (D37)
the concurrency and storage are not modelled
atomic publication/arm ordering, doorbell coalescing and the pthread coordinator are assumed
`Net.lean` adapters are trusted Lean routing/queue code
C1–C5, H1–H11, MH1–MH6/MHB1, MH7/MC1–MC5 and LI1–LI5
exercise the public/native boundary
no weak-memory or refinement proof
no API/axiom addition
EOF
  li8_locate_block "$sec2" '**The lane-handoff native cores and wake adapters add one bounded trusted row (D37).**' "$para" "proof-strategy D37 paragraph"
  li8_expect_literals "proof-strategy D37 paragraph" "$para" <<'EOF'
`LeanIn.Runtime.LaneHandoff.Core`/`Spsc`/`Mpsc`/`MpscControl` hold their slot array, SPSC ring and MPSC coordinator in `c/lane_handoff_{common,spsc,mpsc}.c` behind private `@[extern]` families
`extern_lib lane_handoff_{common,mpsc,spsc}` (`lakefile.lean:46-70`)
`PinnedConn.attachWake`, `SharedWake`, `ExternalWorker`, `WakeRegistration`
add Lean routing code and one dedicated OS thread with a target-local `Std.Mutex`/`Std.Condvar` queue
trusted row is the foreign state machine plus those adapter primitives
C11 `_Atomic` slot states and packed `tail_armed`/`head` publication and arm ordering
nonblocking coalesced `eventfd` doorbell with its fixed retry bound
MPSC `pthread_mutex_t` coordinator
Lean target-local mutex/condvar for `ExternalWorker`
Lean external-class registration, reference counting, `lean_mark_mt`, and last-shell finalizer cleanup
No new Lean axiom or theorem is added
`IO.Promise`, no new scheduler primitive, no Bridge axiom or import edge, and no classifier change; `#print axioms` is unchanged
C1–C5, H1–H11, MH1–MH6/MHB1, MH7/MC1–MC5 and LI1–LI5 are tested evidence at the public/native boundary, not a proof or refinement
no weak-memory, liveness, fairness or performance proof is claimed
SPSC has no blocking external consumer (explicit `SpscConsumer.deliverWake` pump only)
sticky `wakeFailed` branch is one-way
`ExternalWorker` producers may briefly block on its target-local lock
`shutdownAndWait` has no forced interrupt, so accepted work that never quiesces waits unbounded
neither handoff carries a per-item ticket or a shared fallback
`ParkedLane.Home`/`Task.Sync.Channel` are unchanged
[`primitive-theory.md`](primitive-theory.md) ("Lane-handoff native cores and wake adapters")
EOF
  li8_check_links "$doc" "$para" "proof-strategy D37 paragraph"
  li8_section "$doc" 2 '6. What we will *not* prove' "$sec6" "proof-strategy section 6"
  li8_locate_block "$sec6" '- **Not** the native lane-handoff C state machines or wake adapters:' "$bullet" "proof-strategy D37 not-proved bullet"
  li8_expect_literals "proof-strategy D37 not-proved bullet" "$bullet" <<'EOF'
C11 `_Atomic` slot states and packed `tail_armed`/`head` publication/arm ordering
nonblocking coalesced `eventfd` doorbell and its retry bound
MPSC `pthread_mutex_t` coordinator
external-class reference counting/`lean_mark_mt` and finalizer cleanup
`ExternalWorker`'s dedicated OS thread with target-local `Std.Mutex`/`Std.Condvar`
trusted substrate exercised by C1–C5, H1–H11, MH1–MH6/MHB1, MH7/MC1–MC5 and LI1–LI5 controls, not proved or refined (D37)
No weak-memory, refinement, fairness or bounded-liveness claim is made
SPSC supports no blocking external consumer (explicit `deliverWake` pump only)
its sticky `wakeFailed` branch is one-way
`ExternalWorker` producers may briefly block on the target-local lock while its shutdown waits without a forced interrupt
EOF
  git -C "$repo_root" show "$base_commit:docs/proof-strategy.md" >"$base_doc" 2>"$tmp/li8-git.err" ||
    setup_error "docs-surface: could not read base docs/proof-strategy.md at $base_commit" "$(cat "$tmp/li8-git.err")"
  local cur_d36="$tmp/li8-cur-d36.txt" base_d36="$tmp/li8-base-d36.txt"
  li8_locate_block "$doc" '**The native sync core adds one bounded trusted row (D36).**' "$cur_d36" "proof-strategy D36 paragraph"
  li8_locate_block "$base_doc" '**The native sync core adds one bounded trusted row (D36).**' "$base_d36" "base proof-strategy D36 paragraph"
  li8_expect_literals "proof-strategy D36 trusted paragraph" "$cur_d36" <<'EOF'
**The native sync core adds one bounded trusted row (D36).**
one `pthread_mutex_t` per `ChanCore`/`SemCore` serializes every state transition
C11 `_Atomic` node phase and `closed`/`destroyed`/`owner_lock` words publish with release stores and are observed with acquire loads
the slow path's only lock order is native state lock → acquire load of the monotone atomic cancellation flag via `Cancel.isSet` (no second lock)
NS1, NS2, NS3, NS4 and `stress`
EOF
  local cur_d36b="$tmp/li8-cur-d36b.txt" base_d36b="$tmp/li8-base-d36b.txt"
  li8_locate_block "$doc" "- **Not** the native sync core's C state machine:" "$cur_d36b" "proof-strategy D36 not-proved bullet"
  li8_locate_block "$base_doc" "- **Not** the native sync core's C state machine:" "$base_d36b" "base proof-strategy D36 not-proved bullet"
  cmp -s "$cur_d36b" "$base_d36b" ||
    assertion_failed "docs-surface: existing D36 not-proved bullet changed vs base"
  cat "$rowf" >>"$tmp/li8-added-passages.txt"
  cat "$para" >>"$tmp/li8-added-passages.txt"
  cat "$bullet" >>"$tmp/li8-added-passages.txt"
}

li8_owner_lane_ops=(
  '`recv`'
  '`recvOnRegistered`'
  '`send`'
  '`sendAllWithRefusal`'
  '`shutdown`'
  '`closeWaitWithRefusal`'
)

li8_locate_single_line() {
  local file="$1" needle="$2" out="$3" ctx="$4" n
  n="$(grep -F -c -- "$needle" "$file" || true)"
  [ "$n" -eq 1 ] ||
    assertion_failed "$ctx: found $n lines matching [$needle], expected 1"
  grep -F -- "$needle" "$file" >"$out" ||
    setup_error "$ctx: could not extract line matching [$needle]"
}

li8_expect_owner_lane_ops() {
  local ctx="$1" file="$2" op
  for op in "${li8_owner_lane_ops[@]}"; do
    grep -Fq -- "$op" "$file" ||
      assertion_failed "$ctx: missing pinned awaited connection operation [$op]" "source: $file"
  done
}

li8_check_owner_lane_relation() {
  local root="$1"
  local iface="$root/docs/interface.md"
  local glossary="$root/docs/design/00-glossary.md"
  local design12="$root/docs/design/12-machine-spec.md"
  local decisions="$root/docs/decisions.md"
  local block="$tmp/li8-owner-lane-block.txt"
  local rowfile="$tmp/li8-owner-lane-row.txt"
  local rows="$tmp/li8-owner-lane-gloss.tsv" err="$tmp/li8-owner-lane-gloss.err"
  local term count

  li8_locate_single_line "$iface" '| `pushShared x`' "$block" "interface pushShared row"
  li8_expect_literals "interface pushShared row" "$block" <<'EOF'
gated born-pinned connection
published route cell carrying a stop capability
settlement target absent or naming the same lane
connection route
owner-pinned `ownerPush`
`Channel` waiter route, `Pinned.awaitShared`, an admitted `Pinned.await`'s deferred continuation, and a `Pinned.sleep` timer fire
takes that route instead
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"

  li8_locate_block "$iface" '**The chain rule, and who may take the local route.**' "$block" "interface chain-rule paragraph"
  li8_expect_owner_lane_ops "interface chain-rule paragraph" "$block"
  li8_expect_literals "interface chain-rule paragraph" "$block" <<'EOF'
Six deliveries are the owner-route exceptions
`Channel` waiter
`Pinned.awaitShared`
`Pinned.await`
`Pinned.sleep` timer fire
gated born-pinned connection
connection's owner lane
owner-pinned `ownerPush`
instead of `ctx.routeAt`
published route cell carries a stop capability
settlement target is absent or names the same lane
non-pinned
keep `ctx.routeAt`
pushShared
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"

  li8_locate_block "$iface" 'Each operation that *delivers* a waiter takes the route it delivers on' "$block" "interface recorded-owner paragraph"
  li8_expect_owner_lane_ops "interface recorded-owner paragraph" "$block"
  li8_expect_literals "interface recorded-owner paragraph" "$block" <<'EOF'
six recorded-owner exceptions
`Channel` waiter
`Pinned.awaitShared`
`Pinned.await`
`Pinned.sleep` timer fire
gated born-pinned connection
`Pinned.awaitTask`
connection's owner lane
owner-pinned `ownerPush`
rather than `ctx.routeAt`
published route cell carries a stop capability
settlement target is absent or names the same lane
non-pinned
`PinnedConn.recv?` and `Pinned.sleep`
keep `ctx.routeAt`
narrows `pushShared`
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"

  li8_locate_block "$iface" '**A pinned connection exposes its owner-lane route for a pinned body.**' "$block" "interface pinned route paragraph"
  li8_expect_owner_lane_ops "interface pinned route paragraph" "$block"
  li8_expect_literals "interface pinned route paragraph" "$block" <<'EOF'
gated born-pinned connection
published route cell carries a stop capability
step's settlement target is absent or names the same lane
connection's owner lane
owner-pinned `ownerPush`
instead of `ctx.routeAt`
Every non-pinned connection, default-context connection, connection route without a stop capability and other-lane step target keeps `ctx.routeAt`
`PinnedConn.recv?` and `Pinned.sleep` still use `ctx.routeAt`
`tests/pinned-await-owner-contract.md` PA1–PA4
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"

  if ! li8_parse_glossary "$glossary" "$rows" "$err"; then
    setup_error "docs-surface: malformed glossary table during owner-lane relation check" "$(cat "$err")"
  fi
  for term in 'Route' 'Shared route' 'Pinned connection'; do
    count="$(awk -F'\t' -v k="$term" '$1 == k { n++ } END { print n+0 }' "$rows")"
    [ "$count" -eq 1 ] ||
      assertion_failed "docs-surface: glossary row [$term] appears $count time(s), expected 1"
  done
  awk -F'\t' -v k='Route' '$1 == k { print $2; print $4 }' "$rows" >"$rowfile"
  li8_expect_literals "glossary Route row" "$rowfile" <<'EOF'
Ctx.resume
Ctx.routeAt
read from the worker that fires the step, not captured at spawn
gated born-pinned connection
non-default-context
published route cell carries a stop capability
step's settlement target is absent or names the same lane
connection's owner lane
connection route's owner-pinned `ownerPush`
instead of `ctx.routeAt`
non-pinned, default-context, stop-capability-less and other-lane routes keep `ctx.routeAt`
`PinnedConn.recv?` and `Pinned.sleep` still use `ctx.routeAt`
EOF
  li8_expect_owner_lane_ops "glossary Route row" "$rowfile"
  awk -F'\t' -v k='Shared route' '$1 == k { print $2; print $4 }' "$rows" >"$rowfile"
  li8_expect_literals "glossary Shared route row" "$rowfile" <<'EOF'
Ctx.resumeShared
sharedPush
inject route for a delivery that records no owner
recorded owner takes that owner's lane instead
names the six exceptions
`Channel` waiter registered by a runtime step
`Pinned.awaitShared`
admitted `Pinned.await`
`Pinned.sleep` timer fire
gated born-pinned connection's awaited connection completion
`Pinned.awaitTask`
published route cell carries a stop capability
step's settlement target is absent or names the same lane
connection's owner lane
connection route's owner-pinned `ownerPush`
instead of `ctx.routeAt`
non-pinned, default-context, stop-capability-less and other-lane routes keep `ctx.routeAt`
`PinnedConn.recv?` and `Pinned.sleep` still use `ctx.routeAt`
EOF
  li8_expect_owner_lane_ops "glossary Shared route row" "$rowfile"
  awk -F'\t' -v k='Pinned connection' '$1 == k { print $2; print $4 }' "$rows" >"$rowfile"
  li8_expect_literals "glossary Pinned connection row" "$rowfile" <<'EOF'
Runtime.PinnedConn
opaque token for an accepted connection with owner-only operations
`Pinned.awaitShared` can resume its continuation on the connection's current owner
gated born-pinned connection
non-default-context
published route cell carries a stop capability
step's settlement target is absent or names the same lane
connection's owner lane
connection route's owner-pinned `ownerPush`
instead of `ctx.routeAt`
non-pinned, default-context, stop-capability-less and other-lane routes keep `ctx.routeAt`
`PinnedConn.recv?` and `Pinned.sleep` still use `ctx.routeAt`
EOF
  li8_expect_owner_lane_ops "glossary Pinned connection row" "$rowfile"
  cat "$rowfile" >>"$tmp/li8-added-passages.txt"

  li8_locate_block "$glossary" '**Route, Shared route and Pinned connection exception for gated pinned awaited completions.**' "$block" "glossary owner-lane exception paragraph"
  li8_expect_owner_lane_ops "glossary owner-lane exception paragraph" "$block"
  li8_expect_literals "glossary owner-lane exception paragraph" "$block" <<'EOF'
recorded-owner exception
gated born-pinned connection
published route cell carries a stop capability
step's settlement target is absent or names the same lane
owner-pinned `ownerPush`
instead of `ctx.routeAt`
connection's owner lane
Non-pinned
`PinnedConn.recv?` and `Pinned.sleep` still use `ctx.routeAt`
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"

  li8_locate_block "$design12" 'For pinned bodies the classification side is already context-independent' "$block" "design/12 await-story delivery paragraph"
  li8_expect_owner_lane_ops "design/12 await-story delivery paragraph" "$block"
  li8_expect_literals "design/12 await-story delivery paragraph" "$block" <<'EOF'
Sub-completions of an awaited machine form follow their own operations' delivery routes
gated born-pinned connection
non-default-context connection
published route cell carries a stop capability
step's settlement target absent or naming the same lane
connection's owner lane
owner-pinned `ownerPush`
rather than `ctx.routeAt`
Non-pinned
keep `ctx.routeAt`
`PinnedConn.recv?` and `Pinned.sleep` still use `ctx.routeAt`
`tests/pinned-await-owner-contract.md` PA1–PA4
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"

  li8_locate_block "$design12" 'Context-independent await and the entry-point boundary table' "$block" "design/12 M4 paragraph"
  li8_expect_owner_lane_ops "design/12 M4 paragraph" "$block"
  li8_expect_literals "design/12 M4 paragraph" "$block" <<'EOF'
gated born-pinned connection
non-default-context born-pinned connection
published route cell carries a stop capability
step's settlement target is absent or names the same lane
connection route's owner-pinned `ownerPush`
instead of `ctx.routeAt`
owner lane
non-pinned, default-context, stop-capability-less and other-lane routes keep `ctx.routeAt`
`PinnedConn.recv?`/`Pinned.sleep` still use it
`tests/pinned-await-owner-contract.md` PA1–PA4
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"

  li8_locate_block "$decisions" '**The route is read at fire time, never captured.**' "$block" "decisions D22 route paragraph"
  li8_expect_owner_lane_ops "decisions D22 route paragraph" "$block"
  li8_expect_literals "decisions D22 route paragraph" "$block" <<'EOF'
no continuation holds a route that was resolved before it ran
**shared** route (`Ctx.resumeShared`)
`Task.Item.ofDeferred`
One gated exception qualifies that second half for awaited connection operations
born-pinned non-default-context connection
published route cell carries a stop capability
step's settlement target is absent or names the same lane
connection's owner lane
owner-pinned `ownerPush`
instead of `ctx.routeAt`
non-pinned connections
default-context connections
stop-capability-less routes
other-lane step targets
`PinnedConn.recv?` and `Pinned.sleep` keep `ctx.routeAt`
`tests/pinned-await-owner-contract.md` PA1–PA4
EOF
  cat "$block" >>"$tmp/li8-added-passages.txt"
}

li8_verify_docs() {
  local root="$1" rel
  for rel in "${li8_doc_paths[@]}"; do
    li8_require_doc "$root" "$rel"
  done
  : >"$tmp/li8-added-passages.txt"
  li8_check_interface_rows "$root"
  li8_check_interface_section "$root"
  li8_check_async_section "$root"
  li8_check_design12 "$root"
  li8_check_glossary "$root"
  li8_check_decisions "$root"
  li8_check_primitive "$root"
  li8_check_proof_strategy "$root"
  li8_check_owner_lane_relation "$root"
  printf 'p99=250ns\n' >"$tmp/li8-positive-control.txt"
  local pos hits
  pos="$(li8_count_measured_numbers "$tmp/li8-positive-control.txt")"
  [ "$pos" -gt 0 ] ||
    assertion_failed "docs-surface: measured-number detector did not match positive control [p99=250ns]"
  hits="$(li8_count_measured_numbers "$tmp/li8-added-passages.txt")"
  [ "$hits" -eq 0 ] ||
    assertion_failed "docs-surface: found $hits measured performance number(s) in added lane-handoff passages"
}

li8_replace_literal() {
  local file="$1" old="$2" new="$3"
  OLD="$old" NEW="$new" awk '
    BEGIN { old=ENVIRON["OLD"]; new=ENVIRON["NEW"] }
    {
      p=$0; out=""
      while ((i=index(p, old)) > 0) {
        out = out substr(p, 1, i-1) new
        p = substr(p, i+length(old))
      }
      print out p
    }
  ' "$file" >"$file.tmp" || setup_error "docs-surface: could not mutate temporary copy of $file"
  mv "$file.tmp" "$file" || setup_error "docs-surface: could not replace temporary copy of $file"
}

li8_replace_in_line_matching() {
  local file="$1" matching="$2" old="$3" new="$4"
  MATCHING="$matching" OLD="$old" NEW="$new" awk '
    BEGIN { ms=ENVIRON["MATCHING"]; old=ENVIRON["OLD"]; new=ENVIRON["NEW"] }
    {
      if (index($0, ms) > 0) {
        p=$0; out=""
        while ((i=index(p, old)) > 0) {
          out = out substr(p, 1, i-1) new
          p = substr(p, i+length(old))
        }
        print out p
      } else print
    }
  ' "$file" >"$file.tmp" || setup_error "docs-surface: could not mutate temporary copy of $file"
  mv "$file.tmp" "$file" || setup_error "docs-surface: could not replace temporary copy of $file"
}

li8_delete_lines_matching() {
  local file="$1" matching="$2"
  MATCHING="$matching" awk '
    BEGIN { ms=ENVIRON["MATCHING"] }
    index($0, ms) == 0 { print }
  ' "$file" >"$file.tmp" || setup_error "docs-surface: could not mutate temporary copy of $file"
  mv "$file.tmp" "$file" || setup_error "docs-surface: could not replace temporary copy of $file"
}

li8_move_row_to_machine_direct() {
  local file="$1" rowname="$2"
  ROWNAME="$rowname" awk '
    BEGIN { rn=ENVIRON["ROWNAME"] }
    { lines[NR]=$0 }
    END {
      n=NR; rowidx=0; sepidx=0; insec=0; header=0
      for (i=1; i<=n; i++) {
        line=lines[i]
        if (rowidx == 0 && index(line, "| `" rn "` |") > 0) rowidx=i
        if (line ~ /^#### machine-direct[ \t]*$/) {
          insec=1
        } else {
          if (insec && line ~ /^####/) insec=0
          if (insec && line ~ /^\| Name \| Class \| Route \|/) header=1
          if (insec && header && line ~ /^\| --- \| --- \| --- \|/) { sepidx=i; insec=0 }
        }
      }
      if (rowidx == 0 || sepidx == 0) exit 9
      for (i=1; i<=n; i++) {
        if (i == rowidx) continue
        print lines[i]
        if (i == sepidx) print lines[rowidx]
      }
    }
  ' "$file" >"$file.tmp" || setup_error "docs-surface: could not move row in temporary copy"
  mv "$file.tmp" "$file" || setup_error "docs-surface: could not replace temporary copy"
}

li8_neg_prepare() {
  local dest="$1"
  rm -rf "$dest" || setup_error "docs-surface: could not clear $dest"
  mkdir -p "$dest" || setup_error "docs-surface: could not create $dest"
  cp -a "$repo_root/docs" "$dest/docs" || setup_error "docs-surface: could not copy docs to $dest"
  ln -s "$repo_root/LeanIn" "$dest/LeanIn" || setup_error "docs-surface: could not link LeanIn in $dest"
}

li8_neg_check() {
  local name="$1" dest="$2" rc=0 log="$tmp/li8-neg.log"
  ( li8_verify_docs "$dest" ) >"$log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    assertion_failed "docs-surface: near-miss control [$name] was not rejected"
  fi
  if [ "$rc" -ne 1 ]; then
    setup_error "docs-surface: near-miss control [$name] ended with exit $rc instead of assertion 1" "$(tail -n 10 "$log")"
  fi
}

li8_run_negatives() {
  local base="$tmp/li8-neg" dest
  li8_neg_count=0

  dest="$base/n01"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/interface.md" '| `LeanIn.Runtime.ExternalWorker.spawn` |'
  li8_neg_check "delete ExternalWorker.spawn awaitability row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n02"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/interface.md" '| `LeanIn.Runtime.LaneHandoff.Mpsc.offer` |' '| machine-op |' '| io |'
  li8_neg_check "change Mpsc.offer class to io" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n03"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/interface.md" '| `LeanIn.Runtime.LaneHandoff.Mpsc.offer` |' 'await via Machine.awaitOp push; monadic via Task.Async.await.' 'await directly as an effect.'
  li8_neg_check "change required route note" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n04"; li8_neg_prepare "$dest"
  li8_move_row_to_machine_direct "$dest/docs/interface.md" 'LeanIn.Runtime.PinnedConn.attachWake'
  li8_neg_check "move pinned attachWake row into machine-direct" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n05"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/interface.md" '| `LeanIn.Runtime.Io.recv` |' '| machine-op |' '| io |'
  li8_neg_check "change a base awaitability row class" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n06"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/interface.md" '### Lane handoffs and wake adapters'
  li8_neg_check "remove interface lane-handoff heading" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n07"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/interface.md" 'It is not a blocking SPSC consumer' 'It is a blocking SPSC consumer'
  li8_neg_check "change external-worker SPSC refusal limit literal" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n08"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/interface.md" '../LeanIn/Runtime/Net.lean#L8-L11' '../LeanIn/Runtime/Net.lean#L99999-L99999'
  li8_neg_check "replace interface relative link with out-of-bounds line range" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n09"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/interface.md" '**Refusals and voices.**' 'Refusals and voices.'
  li8_neg_check "remove interface refusals paragraph lead" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n10"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/async-guide.md" '### Lane handoffs and wake adapters'
  li8_neg_check "remove async-guide lane-handoff heading" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n11"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/async-guide.md" 'SPSC has no blocking external consumer because its eventfd descriptor is not exposed to Lean and its operations are nonblocking; external-worker SPSC use is the explicit `deliverWake` pump, not an autonomous blocking wait.' ''
  li8_neg_check "remove async-guide SPSC no-blocking-consumer limit" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n12"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/async-guide.md" '**Limits, stated.**' 'target-local Lean `Std.Mutex`/`Std.Condvar` queue' 'target-local Lean `Mutex`/`Condvar` queue'
  li8_neg_check "remove async-guide ExternalWorker Mutex/Condvar limit relation" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n13"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/async-guide.md" 'These adapters make no claimed sub-microsecond dispatch or latency guarantee; no timing claim is made here.' ''
  li8_neg_check "remove async-guide final no-timing-claim sentence" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n14"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/async-guide.md" '**Limits, stated.**' '**Limits, stated.**' '**Limits, stated.** p99=300ns'
  li8_neg_check "insert measured number into async-guide limits paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n15"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/design/12-machine-spec.md" '](../../LeanIn/Runtime/Net.lean#L639)' '](../LeanIn/Runtime/Net.lean#L639)'
  li8_neg_check "revert design/12 Net link to left-relative path" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n16"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/design/12-machine-spec.md" 'add no compiler form' 'change the compiler'
  li8_neg_check "remove design/12 no-compiler-form title" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n17"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/design/12-machine-spec.md" 'never through a shared fallback' 'sometimes through a shared fallback'
  li8_neg_check "change design/12 shared-fallback relation" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n18"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/design/00-glossary.md" '| External worker'
  li8_neg_check "remove External worker glossary row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n19"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" '| Wake registration' '`LeanIn.Runtime.WakeRegistration`' '`LeanIn.Runtime.Registration`'
  li8_neg_check "change Wake registration glossary symbol cell" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n20"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" '| External worker' 'target-local `Std.Mutex`/`Std.Condvar` FIFO queue' 'FIFO queue'
  li8_neg_check "delete External worker glossary summary relation" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n21"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" '| Wake registration' '../../LeanIn/Runtime/Net.lean#L700' '../../LeanIn/Runtime/Net.lean#L99999'
  li8_neg_check "break Wake registration glossary row link" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n22"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/decisions.md" '### D37 —'
  li8_neg_check "remove decisions D37 heading" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n23"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/decisions.md" 'D43 is this register' 'D36 is this register'
  li8_neg_check "change Open last-entry reference from D43 to D36" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n24"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/decisions.md" 'no latency, fairness, throughput or sub-microsecond end-to-end dispatch claim is made (measurements belong to the benchmark records, not this decision)' 'a throughput claim is made'
  li8_neg_check "delete decisions no-benchmark-claim sentence" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n25"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/decisions.md" 'No external blocking SPSC consumer exists' 'An external blocking SPSC consumer exists'
  li8_neg_check "delete decisions no-external-blocking-SPSC-consumer sentence" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n26"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/decisions.md" 'makes shutdown wait unbounded and blocked handles are not guaranteed to settle after stop' 'makes shutdown wait promptly'
  li8_neg_check "remove decisions unbounded-shutdown relation" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n27"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/decisions.md" '**Limits.** No weak-memory or refinement proof is claimed' '**Limits.**' '**Limits.** p99=250ns'
  li8_neg_check "insert measured number into decisions limits paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n28"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/primitive-theory.md" '**Current exceptions (D36, D37):**' '**Current exceptions (D36):**'
  li8_neg_check "remove D37 from primitive-theory atomics exceptions" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n29"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/primitive-theory.md" '## Lane-handoff native cores and wake adapters'
  li8_neg_check "remove primitive-theory lane-handoff section heading" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n30"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/primitive-theory.md" 'SPSC_DOORBELL_ATTEMPTS = 3' 'SPSC_DOORBELL_ATTEMPTS = 4'
  li8_neg_check "change primitive-theory doorbell retry bound" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n31"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/primitive-theory.md" 'no forced interrupt exists, so accepted work that never quiesces makes shutdown wait unbounded' 'shutdown is prompt'
  li8_neg_check "remove primitive-theory ExternalWorker producer-block/shutdown limit" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n32"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/primitive-theory.md" 'tested evidence, not proof or refinement' 'tested evidence and proof'
  li8_neg_check "remove primitive-theory not-proof-or-refinement relation" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n33"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/proof-strategy.md" '| **The lane-handoff native cores and wake adapters**'
  li8_neg_check "remove proof-strategy trusted-base lane-handoff row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n34"; li8_neg_prepare "$dest"
  li8_replace_literal "$dest/docs/proof-strategy.md" '**The lane-handoff native cores and wake adapters add one bounded trusted row (D37).**' '**The lane-handoff native cores and wake adapters add one bounded trusted row (D36).**'
  li8_neg_check "change proof-strategy D37 paragraph lead to D36" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n35"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/proof-strategy.md" '- **Not** the native lane-handoff C state machines or wake adapters:' 'not proved or refined (D37)' 'proved and refined (D37)'
  li8_neg_check "replace proof-strategy not-proved bullet wording" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n36"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/interface.md" '| `LeanIn.Runtime.Io.recv` |'
  li8_neg_check "remove a base awaitability row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n37"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/interface.md" '| `pushShared x`' 'owner-pinned `ownerPush`' 'shared route `pushShared`'
  li8_neg_check "route pushShared owner-lane completion through the shared route" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n38"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/interface.md" 'Each operation that *delivers* a waiter' '`closeWaitWithRefusal`, and `recvStall`' '`recvStall`'
  li8_neg_check "drop closeWaitWithRefusal from interface recorded-owner list" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n39"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/12-machine-spec.md" 'For pinned bodies the classification side' 'whose published route cell carries a stop capability, with the step'"'"'s settlement target absent or naming the same lane' 'whose route is usable'
  li8_neg_check "drop stop-capability and same-lane condition from design/12 delivery paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n40"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/decisions.md" 'The route is read at fire time' '`PinnedConn.recv?` and `Pinned.sleep` keep `ctx.routeAt`' '`PinnedConn.recv?` and `Pinned.sleep` use `ownerPush`'
  li8_neg_check "claim PinnedConn.recv? and Pinned.sleep use ownerPush in D22" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n41"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/interface.md" '**A pinned connection exposes its owner-lane route for a pinned body.**' 'Every non-pinned connection, default-context connection, connection route without a stop capability and other-lane step target keeps `ctx.routeAt`' 'Every connection now takes the same route'
  li8_neg_check "drop non-pinned unchanged relation from interface pinned paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n42"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/design/00-glossary.md" '**Route, Shared route and Pinned connection exception for gated pinned awaited completions.**'
  li8_neg_check "remove glossary owner-lane exception paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n43"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" 'Route, Shared route and Pinned connection exception' 'owner-pinned `ownerPush`' 'shared route `pushShared`'
  li8_neg_check "route glossary owner-lane exception through the shared route" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n44"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/12-machine-spec.md" 'Context-independent await and the entry-point boundary table' '`sendAllWithRefusal`, `shutdown` and `closeWaitWithRefusal`' '`sendAllWithRefusal` and `shutdown`'
  li8_neg_check "drop closeWaitWithRefusal from design/12 M4 paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n45"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/12-machine-spec.md" 'Context-independent await and the entry-point boundary table' 'PA1–PA4' 'PA1–PA3'
  li8_neg_check "change pinned-await owner contract citation in design/12 M4 paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n46"; li8_neg_prepare "$dest"
  li8_delete_lines_matching "$dest/docs/decisions.md" '**The route is read at fire time, never captured.**'
  li8_neg_check "remove decisions D22 route paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n47"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" '| Shared route' 'names the six exceptions' 'names the five exceptions'
  li8_neg_check "change six exceptions to five in glossary Shared route row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n48"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" '| Shared route' '`Pinned.awaitShared`, an admitted `Pinned.await`, ' 'an admitted `Pinned.await`, '
  li8_neg_check "drop Pinned.awaitShared exception from glossary Shared route row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n49"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" '| Route' 'whose published route cell carries a stop capability and whose step'"'"'s settlement target is absent or names the same lane' 'whose route is usable'
  li8_neg_check "drop stop-capability and same-lane condition from glossary Route row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n50"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/00-glossary.md" '| Pinned connection' '`sendAllWithRefusal`, `shutdown`, `closeWaitWithRefusal`' '`sendAllWithRefusal`, `shutdown`'
  li8_neg_check "drop closeWaitWithRefusal from glossary Pinned connection row" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n51"; li8_neg_prepare "$dest"
  li8_replace_in_line_matching "$dest/docs/design/12-machine-spec.md" 'Context-independent await and the entry-point boundary table' 'whose published route cell carries a stop capability and whose step'"'"'s settlement target is absent or names the same lane' 'whose route is usable'
  li8_neg_check "drop stop-capability and same-lane condition from design/12 M4 paragraph" "$dest"; li8_neg_count=$((li8_neg_count + 1))

  dest="$base/n52"; li8_neg_prepare "$dest"
  awk '
    $0 == "## Open" && !done {
      print "### D44 — Synthetic"
      print ""
      done=1
    }
    { print }
  ' "$dest/docs/decisions.md" >"$dest/docs/decisions.md.tmp" || setup_error "docs-surface: could not insert synthetic D44 heading"
  mv "$dest/docs/decisions.md.tmp" "$dest/docs/decisions.md" || setup_error "docs-surface: could not replace decisions copy"
  li8_neg_check "insert later D44 heading before Open" "$dest"; li8_neg_count=$((li8_neg_count + 1))
}

run_li8() {
  li8_verify_docs "$repo_root"
  li8_run_negatives
  is_nat "$li8_neg_count" || setup_error "docs-surface: near-miss control count is not numeric: [$li8_neg_count]"
  printf 'lane-integration-contract|LI8|ok|docs=7|rows=41|glossary_rows=8|negative_controls=%s|done=1\n' "$li8_neg_count"
}

li8_base_roles() {
  local base_tree="$1"
  local docs="$base_tree/docs"
  local term c_interface_section c_async_section c_design12_lead c_glossary_new c_prim_head c_proof_row c_proof_para c_proof_bullet
  local new_rows new_md c_d37 c_doc_new_total
  local m_terms c_async_heading c_async_terms c_async_limits c_design12_terms
  local base_d36_line base_open_line last_dxx

  for rel in "${li8_doc_paths[@]}"; do
    [ -r "$base_tree/$rel" ] || setup_error "base docs-surface role: base document $rel is missing or unreadable"
  done

  c_d37="$(grep -c '^### D37\b' "$docs/decisions.md" || true)"
  base_d36_line="$(awk '/^### D36 / { print NR; exit }' "$docs/decisions.md")"
  base_open_line="$(li8_find_heading "$docs/decisions.md" 2 "Open" 2>/dev/null || true)"
  [ -n "$base_d36_line" ] && [ -n "$base_open_line" ] ||
    setup_error "base docs-surface role: base decisions.md lacks D36 or Open anchors"
  last_dxx="$(awk -v open="$base_open_line" '/^### D[0-9]+ / { if (NR < open) last=NR } END { print last+0 }' "$docs/decisions.md")"
  [ "$last_dxx" -eq "$base_d36_line" ] ||
    setup_error "base docs-surface role: base decisions.md last settled Dxx before Open is line $last_dxx, not D36 at $base_d36_line"

  local -a term_names=('D37' 'LaneHandoff' 'WakeRegistration' 'attachWake' 'SharedWake' 'ExternalWorker' 'deliverWake' 'MpscControl' 'WakeTarget' 'LaneHandoff.Spsc' 'LaneHandoff.Mpsc')
  c_doc_new_total=0
  for term in "${term_names[@]}"; do
    m_terms="$(grep -rF -o -- "$term" "$docs" 2>/dev/null | wc -l | tr -d ' ')"
    c_doc_new_total=$((c_doc_new_total + m_terms))
  done
  [ "$c_doc_new_total" -eq 0 ] ||
    setup_error "base docs-surface absence role found new-name matches ($c_doc_new_total) in base docs"

  c_interface_section="$(grep -c '^### Lane handoffs and wake adapters' "$docs/interface.md" || true)"
  [ "$c_interface_section" -eq 0 ] ||
    setup_error "base docs-surface absence role found interface lane-handoff heading ($c_interface_section)"
  local base_int_rows="$tmp/li8-base-role-int.tsv" base_int_sec="$tmp/li8-base-role-int.md"
  li8_section "$docs/interface.md" 3 "Awaitability table" "$base_int_sec" "base interface awaitability table" >/dev/null 2>&1 ||
    setup_error "base docs-surface role: base interface awaitability table could not be parsed"
  li8_parse_awaitability "$base_int_sec" "$base_int_rows" "$tmp/li8-base-role-int.err" 2>"$tmp/li8-base-role-int.err" ||
    setup_error "base docs-surface role: base interface awaitability table is malformed" "$(cat "$tmp/li8-base-role-int.err")"
  new_rows=0
  for spec in "${li8_new_row_specs[@]}"; do
    spec="${spec#*|}"; local name="${spec%%|*}"
    new_rows=$((new_rows + $(awk -F'\t' -v k="$name" '$2 == k { n++ } END { print n+0 }' "$base_int_rows")))
  done
  [ "$new_rows" -eq 0 ] ||
    setup_error "base docs-surface absence role found $new_rows new awaitability rows at base"
  new_md="$(awk -F'\t' '$1 == "machine-direct" { print $2 }' "$base_int_rows" | grep -E 'LaneHandoff|ExternalWorker|WakeRegistration|SharedWake|WakeTarget|PinnedConn\.attachWake' | wc -l | tr -d ' ' || true)"
  [ "$new_md" -eq 0 ] ||
    setup_error "base docs-surface absence role found new adapter/handoff names in machine-direct ($new_md)"

  c_async_heading="$(grep -c '^### Lane handoffs and wake adapters' "$docs/async-guide.md" || true)"
  c_async_terms=0
  for term in 'LaneHandoff' 'ExternalWorker' 'WakeRegistration' 'SharedWake' 'PinnedConn.attachWake' 'deliverWake' 'MpscControl' 'WakeTarget'; do
    c_async_terms=$((c_async_terms + $(grep -F -o -- "$term" "$docs/async-guide.md" 2>/dev/null | wc -l | tr -d ' ')))
  done
  c_async_limits="$(grep -c 'These adapters make no claimed sub-microsecond dispatch or latency guarantee; no timing claim is made here\.' "$docs/async-guide.md" || true)"
  [ "$c_async_heading" -eq 0 ] && [ "$c_async_terms" -eq 0 ] && [ "$c_async_limits" -eq 0 ] ||
    setup_error "base docs-surface absence role found async-guide new section/terms/limits" \
      "heading=$c_async_heading terms=$c_async_terms limits=$c_async_limits"

  c_design12_lead="$(grep -c '^\*\*Lane handoffs and wake adapters add no compiler form\.\*\*' "$docs/design/12-machine-spec.md" || true)"
  c_design12_terms="$(grep -E -o 'LaneHandoff|PinnedConn\.attachWake|SharedWake|ExternalWorker|WakeRegistration' "$docs/design/12-machine-spec.md" | wc -l | tr -d ' ' || true)"
  [ "$c_design12_lead" -eq 0 ] && [ "$c_design12_terms" -eq 0 ] ||
    setup_error "base docs-surface absence role found design/12 new paragraph/terms" "lead=$c_design12_lead terms=$c_design12_terms"

  local base_gloss="$tmp/li8-base-role-gloss.tsv" base_gloss_err="$tmp/li8-base-role-gloss.err"
  li8_parse_glossary "$docs/design/00-glossary.md" "$base_gloss" "$base_gloss_err" 2>"$base_gloss_err" ||
    setup_error "base docs-surface role: base glossary table is malformed" "$(cat "$base_gloss_err")"
  c_glossary_new=0
  for term in "${li8_glossary_terms[@]}"; do
    c_glossary_new=$((c_glossary_new + $(awk -F'\t' -v k="$term" '$1 == k { n++ } END { print n+0 }' "$base_gloss")))
  done
  [ "$c_glossary_new" -eq 0 ] ||
    setup_error "base docs-surface absence role found $c_glossary_new new glossary rows at base"

  c_prim_head="$(grep -c '^## Lane-handoff native cores and wake adapters' "$docs/primitive-theory.md" || true)"
  local base_prim_six="$tmp/li8-base-role-prim6.md" base_prim_atom="$tmp/li8-base-role-atom.txt"
  li8_section "$docs/primitive-theory.md" 2 '6. What is deliberately *not* in the theory' "$base_prim_six" "base primitive section 6" >/dev/null 2>&1 ||
    setup_error "base docs-surface role: base primitive-theory section 6 missing"
  li8_locate_block "$base_prim_six" '- **Atomics.**' "$base_prim_atom" "base primitive atomics bullet" >/dev/null 2>&1 ||
    setup_error "base docs-surface role: base primitive-theory atomics bullet missing"
  grep -Fq '**Current exception (D36):**' "$base_prim_atom" ||
    setup_error "base docs-surface absence role: base atomics bullet lacks Current exception (D36)"
  if grep -Fq 'D37' "$base_prim_atom"; then
    setup_error "base docs-surface absence role: base atomics bullet mentions D37"
  fi
  [ "$c_prim_head" -eq 0 ] ||
    setup_error "base docs-surface absence role found primitive-theory lane-handoff heading ($c_prim_head)"

  local base_proof_sec2="$tmp/li8-base-role-proof2.md" base_proof_sec6="$tmp/li8-base-role-proof6.md" base_proof_trusted="$tmp/li8-base-role-trusted.tsv"
  li8_section "$docs/proof-strategy.md" 2 '2. The TCB, stated plainly' "$base_proof_sec2" "base proof section 2" >/dev/null 2>&1 ||
    setup_error "base docs-surface role: base proof-strategy section 2 missing"
  li8_parse_trusted_table "$base_proof_sec2" "$base_proof_trusted" "$tmp/li8-base-role-trusted.err" 2>"$tmp/li8-base-role-trusted.err" ||
    setup_error "base docs-surface role: base trusted table malformed" "$(cat "$tmp/li8-base-role-trusted.err")"
  c_proof_row="$(awk -F'\t' '$2 ~ /^\*\*The lane-handoff native cores and wake adapters\*\*/ { n++ } END { print n+0 }' "$base_proof_trusted")"
  c_proof_para="$(li8_count_block_leads "$base_proof_sec2" '**The lane-handoff native cores and wake adapters add one bounded trusted row (D37).**')"
  li8_section "$docs/proof-strategy.md" 2 '6. What we will *not* prove' "$base_proof_sec6" "base proof section 6" >/dev/null 2>&1 ||
    setup_error "base docs-surface role: base proof-strategy section 6 missing"
  c_proof_bullet="$(li8_count_block_leads "$base_proof_sec6" '- **Not** the native lane-handoff C state machines or wake adapters:')"
  [ "$c_proof_row" -eq 0 ] && [ "$c_proof_para" -eq 0 ] && [ "$c_proof_bullet" -eq 0 ] ||
    setup_error "base docs-surface absence role found proof-strategy D37 surface" \
      "row=$c_proof_row para=$c_proof_para bullet=$c_proof_bullet"

  printf 'li|role=absence-evidence|surface=docs|baseCommit=%s|d37_headings=%s|baseLastSettledD36=%s|baseOpen=%s|new_rows=%s|new_machine_direct_names=%s|interface_section_headings=%s|async_section_headings=%s|async_new_terms=%s|async_limit_phrases=%s|design12_new_paragraphs=%s|design12_new_terms=%s|new_glossary_rows=%s|primitive_new_section_headings=%s|primitive_atomics_d36_exception=%s|proof_new_trusted_rows=%s|proof_new_paragraphs=%s|proof_new_bullets=%s|docs_mentions_D37=0|docs_mentions_LaneHandoff=0|docs_mentions_WakeRegistration=0|docs_mentions_attachWake=0|docs_mentions_SharedWake=0|docs_mentions_ExternalWorker=0|docs_mentions_deliverWake=0|docs_mentions_MpscControl=0|docs_mentions_WakeTarget=0|docs_mentions_LaneHandoff.Spsc=0|docs_mentions_LaneHandoff.Mpsc=0|done=1\n' \
    "$base_commit" "$c_d37" "$((base_d36_line > 0 ? 1 : 0))" "$((base_open_line > 0 ? 1 : 0))" \
    "$new_rows" "$new_md" "$c_interface_section" "$c_async_heading" "$c_async_terms" "$c_async_limits" \
    "$c_design12_lead" "$c_design12_terms" "$c_glossary_new" "$c_prim_head" 1 \
    "$c_proof_row" "$c_proof_para" "$c_proof_bullet"

  local r2_d36 r2_open r2_await r2_naming r2_classes r2_io_recv r2_md_count
  r2_d36="$(grep -c '^### D36 — The Task.Sync hot state and waiter storage are a native C core behind private externs; public operations stay in Lean\.$' "$docs/decisions.md" || true)"
  r2_open="$(grep -c '^## Open$' "$docs/decisions.md" || true)"
  r2_await="$(grep -c '^### Awaitability table$' "$docs/interface.md" || true)"
  r2_naming="$(grep -c '^### Naming and awaitability$' "$docs/interface.md" || true)"
  r2_classes="$(grep -cE '^#### (machine-op|machine-direct|cps-only|io|pinned|shared|vmof|task-op|driver|plumbing)$' "$docs/interface.md" || true)"
  r2_io_recv="$(awk -F'\t' '$2 == "LeanIn.Runtime.Io.recv" && $3 == "machine-op" { n++ } END { print n+0 }' "$base_int_rows")"
  awk -F'\t' '$1 == "machine-direct" { print $2 }' "$base_int_rows" >"$tmp/li8-base-role-md.txt"
  r2_md_count="$(wc -l <"$tmp/li8-base-role-md.txt" | tr -d ' ')"
  [ "$r2_d36" -gt 0 ] && [ "$r2_open" -gt 0 ] && [ "$r2_await" -gt 0 ] && [ "$r2_naming" -gt 0 ] &&
    [ "$r2_classes" -eq 10 ] && [ "$r2_io_recv" -eq 1 ] && [ "$r2_md_count" -gt 0 ] ||
    setup_error "base docs-surface detector-validity control failed on interface/decisions anchors" \
      "d36=$r2_d36 open=$r2_open await=$r2_await naming=$r2_naming classes=$r2_classes ioRecv=$r2_io_recv machineDirect=$r2_md_count"

  local r2_gloss_count=0 gterm
  for gterm in 'Shared computation' 'Channel' 'Cancellation token' 'Settle'; do
    r2_gloss_count=$((r2_gloss_count + $(awk -F'\t' -v k="$gterm" '$1 == k { n++ } END { print n+0 }' "$base_gloss")))
  done
  [ "$r2_gloss_count" -eq 4 ] ||
    setup_error "base docs-surface detector-validity control failed on glossary rows ($r2_gloss_count of 4)"

  local r2_trusted_rows
  r2_trusted_rows="$(awk -F'\t' 'END { print NR+0 }' "$base_proof_trusted")"
  [ "$r2_trusted_rows" -gt 0 ] ||
    setup_error "base docs-surface detector-validity control found no trusted-table rows"
  local r2_d36_para r2_d36_bullet
  r2_d36_para="$(li8_count_block_leads "$base_proof_sec2" '**The native sync core adds one bounded trusted row (D36).**')"
  r2_d36_bullet="$(li8_count_block_leads "$base_proof_sec6" "- **Not** the native sync core's C state machine:")"
  [ "$r2_d36_para" -eq 1 ] && [ "$r2_d36_bullet" -eq 1 ] ||
    setup_error "base docs-surface detector-validity control failed on proof-strategy D36 paragraph/bullet" \
      "para=$r2_d36_para bullet=$r2_d36_bullet"

  local r2_prim_native r2_prim_atom_d36
  r2_prim_native="$(grep -c '^## Native sync core$' "$docs/primitive-theory.md" || true)"
  r2_prim_atom_d36="$(grep -F -c 'Current exception (D36)' "$base_prim_atom" || true)"
  [ "$r2_prim_native" -gt 0 ] && [ "$r2_prim_atom_d36" -gt 0 ] ||
    setup_error "base docs-surface detector-validity control failed on primitive-theory anchors" \
      "nativeSyncCore=$r2_prim_native atomicsD36=$r2_prim_atom_d36"

  local r2_async_headings r2_async_limits r2_design12_bold
  r2_async_headings="$(grep -c '^### ' "$docs/async-guide.md" || true)"
  r2_async_limits="$(grep -c '^\*\*Limits\.\*\*' "$docs/async-guide.md" || true)"
  r2_design12_bold="$(grep -c '^\*\*' "$docs/design/12-machine-spec.md" || true)"
  [ "$r2_async_headings" -gt 0 ] && [ "$r2_async_limits" -gt 0 ] && [ "$r2_design12_bold" -gt 0 ] ||
    setup_error "base docs-surface detector-validity control failed on async-guide/design12 anchors" \
      "asyncHeadings=$r2_async_headings asyncLimits=$r2_async_limits design12Bold=$r2_design12_bold"

  local r2_slug_ok=0 r2_rel_links=0 path resolved target
  if li8_heading_slug_exists "$docs/interface.md" 'awaitability-table'; then r2_slug_ok=1; fi
  awk '
    {
      s=$0
      while (match(s, /\[[^]]*\]\([^)]*\)/)) {
        m=substr(s,RSTART,RLENGTH); s=substr(s,RSTART+RLENGTH)
        p=index(m, "]("); t=substr(m, p+2, length(m)-p-2)
        if (t !~ /^(https?:|mailto:|#)/) print t
      }
    }
  ' "$docs/interface.md" >"$tmp/li8-base-links.txt"
  while IFS= read -r target; do
    path="${target%%#*}"
    [ -n "$path" ] || continue
    resolved="$(realpath -m -- "$docs/$path" 2>/dev/null)" || continue
    [ -f "$resolved" ] && r2_rel_links=$((r2_rel_links + 1))
  done <"$tmp/li8-base-links.txt"
  [ "$r2_slug_ok" -eq 1 ] && [ "$r2_rel_links" -gt 0 ] ||
    setup_error "base docs-surface detector-validity control failed on link/anchor detector" \
      "slug=$r2_slug_ok resolvedRelativeLinks=$r2_rel_links"

  printf 'p99=250ns\n' >"$tmp/li8-base-role-positive.txt"
  local r2_pos r2_added_absent
  r2_pos="$(li8_count_measured_numbers "$tmp/li8-base-role-positive.txt")"
  r2_added_absent=$((c_interface_section + c_async_heading + c_design12_lead + c_prim_head + c_proof_row + c_proof_para + c_proof_bullet))
  [ "$r2_pos" -gt 0 ] && [ "$r2_added_absent" -eq 0 ] ||
    setup_error "base docs-surface detector-validity control failed on measured-number detector" \
      "positiveControl=$r2_pos addedPassages=$r2_added_absent"

  printf 'li|role=detector-validity-control|surface=docs|baseCommit=%s|d36_heading=%s|open_heading=%s|awaitability_heading=%s|naming_heading=%s|class_headings=%s|io_recv_machine_op=%s|machine_direct_rows=%s|existing_glossary_rows=%s|existing_trusted_rows=%s|d36_paragraph=%s|d36_bullet=%s|native_sync_core_heading=%s|atomics_d36_exception=%s|async_headings=%s|async_limits=%s|design12_bold_paragraphs=%s|anchor_slug_resolved=%s|relative_links_resolved=%s|measured_number_positive_control=%s|base_added_passages_present=%s|done=1\n' \
    "$base_commit" "$((r2_d36 > 0 ? 1 : 0))" "$((r2_open > 0 ? 1 : 0))" "$((r2_await > 0 ? 1 : 0))" \
    "$((r2_naming > 0 ? 1 : 0))" "$r2_classes" "$r2_io_recv" "$r2_md_count" "$r2_gloss_count" \
    "$r2_trusted_rows" "$r2_d36_para" "$r2_d36_bullet" "$((r2_prim_native > 0 ? 1 : 0))" \
    "$((r2_prim_atom_d36 > 0 ? 1 : 0))" "$r2_async_headings" "$r2_async_limits" "$r2_design12_bold" \
    "$r2_slug_ok" "$r2_rel_links" "$((r2_pos > 0 ? 1 : 0))" "$r2_added_absent"

  local r3_parked r3_task_sync r3_machine_op_rows r3_channels r3_pinned r3_prim_d36 r3_proof_d36
  local r3_std_condvar r3_eventfd r3_machinedirect r3_parkedlane r3_channel r3_pinnedconn
  local r3_lanehandoff_docs r3_new_total=0 r3_handoff_sources=0
  r3_parked="$(grep -c 'ParkedLane' "$docs/interface.md" || true)"
  r3_task_sync="$(grep -F -c 'Task.Sync' "$docs/interface.md" || true)"
  r3_machine_op_rows="$(awk -F'\t' '$1 == "machine-op" { n++ } END { print n+0 }' "$base_int_rows")"
  r3_channels="$(git -C "$repo_root" cat-file -e "$base_commit:docs/channels.md" 2>/dev/null && echo 1 || echo 0)"
  r3_pinned="$(git -C "$repo_root" cat-file -e "$base_commit:docs/pinned-conn.md" 2>/dev/null && echo 1 || echo 0)"
  r3_prim_d36="$(grep -c 'D36' "$docs/primitive-theory.md" || true)"
  r3_proof_d36="$(grep -c 'D36' "$docs/proof-strategy.md" || true)"
  r3_std_condvar="$(grep -rF -o 'Std.Condvar' "$docs" 2>/dev/null | wc -l | tr -d ' ')"
  r3_eventfd="$(grep -rF -o 'eventfd' "$docs" 2>/dev/null | wc -l | tr -d ' ')"
  r3_machinedirect="$(grep -rF -o 'machine-direct' "$docs" 2>/dev/null | wc -l | tr -d ' ')"
  r3_parkedlane="$(grep -rF -o 'ParkedLane' "$docs" 2>/dev/null | wc -l | tr -d ' ')"
  r3_channel="$(grep -rF -o 'Channel' "$docs" 2>/dev/null | wc -l | tr -d ' ')"
  r3_pinnedconn="$(grep -rF -o 'PinnedConn' "$docs" 2>/dev/null | wc -l | tr -d ' ')"
  r3_lanehandoff_docs="$(grep -rF -o 'LaneHandoff' "$docs" 2>/dev/null | wc -l | tr -d ' ')"
  r3_new_total=$c_doc_new_total
  for term in 'LaneHandoff' 'WakeRegistration' 'attachWake' 'SharedWake' 'ExternalWorker' 'deliverWake' 'MpscControl' 'WakeTarget' 'D37'; do
    r3_new_total=$((r3_new_total + $(grep -rF -o -- "$term" "$docs" 2>/dev/null | wc -l | tr -d ' ')))
  done
  for term in LeanIn/Runtime/LaneHandoff/Core.lean LeanIn/Runtime/LaneHandoff/Spsc.lean LeanIn/Runtime/LaneHandoff/Mpsc.lean LeanIn/Runtime/LaneHandoff/MpscControl.lean; do
    [ -f "$base_tree/$term" ] && r3_handoff_sources=$((r3_handoff_sources + 1))
  done
  [ "$r3_parked" -gt 0 ] && [ "$r3_task_sync" -gt 0 ] && [ "$r3_machine_op_rows" -gt 0 ] &&
    [ "$r3_channels" -eq 1 ] && [ "$r3_pinned" -eq 1 ] && [ "$r3_prim_d36" -gt 0 ] && [ "$r3_proof_d36" -gt 0 ] &&
    [ "$r3_std_condvar" -gt 0 ] && [ "$r3_eventfd" -gt 0 ] && [ "$r3_machinedirect" -gt 0 ] &&
    [ "$r3_parkedlane" -gt 0 ] && [ "$r3_channel" -gt 0 ] && [ "$r3_pinnedconn" -gt 0 ] &&
    [ "$r3_handoff_sources" -eq 4 ] ||
    setup_error "base docs-surface equivalent-exposure role found a missing existing base surface" \
      "parked=$r3_parked taskSync=$r3_task_sync machineOpRows=$r3_machine_op_rows channels=$r3_channels pinned=$r3_pinned primD36=$r3_prim_d36 proofD36=$r3_proof_d36 stdCondvar=$r3_std_condvar eventfd=$r3_eventfd machineDirect=$r3_machinedirect parkedLane=$r3_parkedlane channel=$r3_channel pinnedConn=$r3_pinnedconn handoffSources=$r3_handoff_sources"
  [ "$r3_lanehandoff_docs" -eq 0 ] && [ "$r3_new_total" -eq 0 ] ||
    setup_error "base docs-surface equivalent-exposure role found new-name docs exposure" \
      "laneHandoffDocs=$r3_lanehandoff_docs newDocsMatches=$r3_new_total"
  printf 'li|role=equivalent-exposure-check|surface=docs|baseCommit=%s|interfaceParkedLaneMentions=%s|interfaceTaskSyncMentions=%s|interfaceMachineOpRows=%s|channelsPage=%s|pinnedConnPage=%s|primitiveTheoryD36Mentions=%s|proofStrategyD36Mentions=%s|docsStdCondvarMentions=%s|docsEventfdMentions=%s|docsMachineDirectMentions=%s|docsParkedLaneMentions=%s|docsChannelMentions=%s|docsPinnedConnMentions=%s|docsLaneHandoffMentions=%s|newDocsNameMatches=%s|baseHandoffSourceFiles=%s|done=1\n' \
    "$base_commit" "$r3_parked" "$r3_task_sync" "$r3_machine_op_rows" "$r3_channels" "$r3_pinned" \
    "$r3_prim_d36" "$r3_proof_d36" "$r3_std_condvar" "$r3_eventfd" "$r3_machinedirect" \
    "$r3_parkedlane" "$r3_channel" "$r3_pinnedconn" "$r3_lanehandoff_docs" "$r3_new_total" \
    "$r3_handoff_sources"
}

li8_count_literal_in() {
  local lit="$1" file="$2"
  { grep -F -o -- "$lit" "$file" 2>/dev/null || true; } | wc -l | tr -d ' '
}

li8_base_locate_present() {
  local file="$1" lead="$2" out="$3" label="$4"
  if ! ( li8_locate_block "$file" "$lead" "$out" "$label" ) >/dev/null 2>&1; then
    setup_error "base docs-surface owner-lane component: affected block missing [$label]"
  fi
  [ -s "$out" ] ||
    setup_error "base docs-surface owner-lane component: affected block empty [$label]"
}

li8_base_owner_lane_component() {
  local base_tree="$1"
  local docs="$base_tree/docs"
  local blocks="$tmp/li8-base-owner-lane-blocks.txt"
  local block="$tmp/li8-base-owner-lane-block.txt"
  local rows="$tmp/li8-base-owner-lane-gloss.tsv" err="$tmp/li8-base-owner-lane-gloss.err"
  local control="$tmp/li8-base-owner-lane-control.txt"
  local count total_present=0
  local iface_push=0 iface_chain=0 iface_route=0 iface_owner=0 iface_pinned=0
  local gloss_route=0 gloss_shared=0 gloss_pinned=0 gloss_note=0
  local design_delivery=0 design_m4=0 decisions_d22=0
  local term owner_push stop_cap settlement pinned_assoc ops_total=0 op
  local control_ok=1

  : >"$blocks"

  count="$(grep -F -c -- '| `pushShared x`' "$docs/interface.md" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "base docs-surface owner-lane component: interface pushShared row count is $count"
  grep -F -- '| `pushShared x`' "$docs/interface.md" >>"$blocks"
  iface_push=1; total_present=$((total_present + 1))

  li8_base_locate_present "$docs/interface.md" '**The chain rule, and who may take the local route.**' "$block" "interface chain-rule paragraph"
  cat "$block" >>"$blocks"
  iface_chain=1; total_present=$((total_present + 1))

  li8_base_locate_present "$docs/interface.md" '**The route rule, and the surface it is stated on.**' "$block" "interface route-rule paragraph"
  cat "$block" >>"$blocks"
  iface_route=1; total_present=$((total_present + 1))

  li8_base_locate_present "$docs/interface.md" 'Each operation that *delivers* a waiter takes the route it delivers on' "$block" "interface recorded-owner paragraph"
  cat "$block" >>"$blocks"
  iface_owner=1; total_present=$((total_present + 1))

  li8_base_locate_present "$docs/interface.md" '**A pinned connection exposes its owner-lane route for a pinned body.**' "$block" "interface pinned route paragraph"
  cat "$block" >>"$blocks"
  iface_pinned=1; total_present=$((total_present + 1))

  if ! li8_parse_glossary "$docs/design/00-glossary.md" "$rows" "$err"; then
    setup_error "base docs-surface owner-lane component: glossary table is malformed" "$(cat "$err")"
  fi
  for term in 'Route' 'Shared route' 'Pinned connection'; do
    count="$(awk -F'\t' -v k="$term" '$1 == k { n++ } END { print n+0 }' "$rows")"
    [ "$count" -eq 1 ] ||
      setup_error "base docs-surface owner-lane component: glossary row [$term] count is $count"
    case "$term" in
      'Route') gloss_route=1 ;;
      'Shared route') gloss_shared=1 ;;
      'Pinned connection') gloss_pinned=1 ;;
    esac
    total_present=$((total_present + 1))
    awk -F'\t' -v k="$term" '$1 == k { print $2; print $4 }' "$rows" >>"$blocks"
  done

  gloss_note="$(grep -F -c -- '**Route, Shared route and Pinned connection exception for gated pinned awaited completions.**' "$docs/design/00-glossary.md" || true)"

  li8_base_locate_present "$docs/design/12-machine-spec.md" 'For pinned bodies the classification side is already context-independent' "$block" "design/12 await-story delivery paragraph"
  cat "$block" >>"$blocks"
  design_delivery=1; total_present=$((total_present + 1))

  li8_base_locate_present "$docs/design/12-machine-spec.md" 'Context-independent await and the entry-point boundary table' "$block" "design/12 M4 paragraph"
  cat "$block" >>"$blocks"
  design_m4=1; total_present=$((total_present + 1))

  li8_base_locate_present "$docs/decisions.md" '**The route is read at fire time, never captured.**' "$block" "decisions D22 route paragraph"
  cat "$block" >>"$blocks"
  decisions_d22=1; total_present=$((total_present + 1))

  owner_push="$(li8_count_literal_in 'owner-pinned `ownerPush`' "$blocks")"
  stop_cap="$(li8_count_literal_in 'published route cell carries a stop capability' "$blocks")"
  settlement="$(li8_count_literal_in 'settlement target' "$blocks")"
  pinned_assoc="$(li8_count_literal_in '`PinnedConn.recv?` and `Pinned.sleep`' "$blocks")"
  for op in "${li8_owner_lane_ops[@]}"; do
    ops_total=$((ops_total + $(li8_count_literal_in "$op" "$blocks")))
  done

  cat >"$control" <<'EOF'
owner-pinned `ownerPush`
published route cell carries a stop capability
step's settlement target is absent or names the same lane
`PinnedConn.recv?` and `Pinned.sleep` keep `ctx.routeAt`
`recv` `recvOnRegistered` `send` `sendAllWithRefusal` `shutdown` `closeWaitWithRefusal`
EOF
  for term in 'owner-pinned `ownerPush`' 'published route cell carries a stop capability' 'settlement target' '`PinnedConn.recv?` and `Pinned.sleep`'; do
    count="$(li8_count_literal_in "$term" "$control")"
    [ "$count" -gt 0 ] || control_ok=0
  done
  for op in "${li8_owner_lane_ops[@]}"; do
    count="$(li8_count_literal_in "$op" "$control")"
    [ "$count" -gt 0 ] || control_ok=0
  done
  [ "$control_ok" -eq 1 ] ||
    setup_error "base docs-surface owner-lane component: relation detector positive control failed"

  [ "$total_present" -eq 11 ] ||
    setup_error "base docs-surface owner-lane component: affected blocks present $total_present, expected 11"
  [ "$gloss_note" -eq 0 ] && [ "$owner_push" -eq 0 ] && [ "$stop_cap" -eq 0 ] &&
    [ "$settlement" -eq 0 ] && [ "$pinned_assoc" -eq 0 ] && [ "$ops_total" -eq 0 ] ||
    setup_error "base docs-surface owner-lane component: base docs unexpectedly carry the awaited owner-lane relation" \
      "glossaryNote=$gloss_note ownerPush=$owner_push stopCapability=$stop_cap settlementTarget=$settlement pinnedAssoc=$pinned_assoc sixOpNames=$ops_total"

  printf 'li|role=owner-lane-awaited-completion|surface=docs|component=changed-existing-docs|baseCommit=%s|interfacePushSharedRow=%s|interfaceChainRule=%s|interfaceRouteRule=%s|interfaceRecordedOwner=%s|interfacePinnedRoute=%s|glossaryRouteRow=%s|glossarySharedRouteRow=%s|glossaryPinnedConnectionRow=%s|glossaryRelationNote=%s|design12Delivery=%s|design12M4=%s|decisionsD22Route=%s|affectedBlocksPresent=%s|ownerPushRelation=%s|stopCapabilityRelation=%s|settlementTargetRelation=%s|pinnedConnRouteAtAssoc=%s|sixOpNamesPresent=%s|relationDetectorPositiveControl=%s|baseObservation=existing-blocks-relation-absent|baseRelationAbsent=1|done=1\n' \
    "$base_commit" "$iface_push" "$iface_chain" "$iface_route" "$iface_owner" "$iface_pinned" \
    "$gloss_route" "$gloss_shared" "$gloss_pinned" "$gloss_note" \
    "$design_delivery" "$design_m4" "$decisions_d22" "$total_present" \
    "$owner_push" "$stop_cap" "$settlement" "$pinned_assoc" "$ops_total" "$control_ok"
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
  local exe="$1" out="$2" err="$3" lib_dir="$4" rc=0 first
  shift 4
  timeout "$watchdog" env LD_LIBRARY_PATH="$lib_dir" "$exe" "$@" >"$out" 2>"$err" || rc=$?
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
  detect_base_lane_cli "$s2_base_controls" "$tmp/base-lh-list.out" "$tmp/base-lh-list.err" "$base_tree/.lake/build/lib" --lane-handoff list
  s2_list_exit="$base_cli_rc"; s2_list_lines="$base_cli_line_count"
  s2_list_cases="$base_cli_cases_lines"; s2_list_stage="$base_cli_stage_lines"; s2_list_record="$base_cli_record_lines"
  detect_base_lane_cli "$s2_base_controls" "$tmp/base-lh-own.out" "$tmp/base-lh-own.err" "$base_tree/.lake/build/lib" --lane-handoff spsc-ownership
  s2_own_exit="$base_cli_rc"; s2_own_lines="$base_cli_line_count"
  s2_own_cases="$base_cli_cases_lines"; s2_own_stage="$base_cli_stage_lines"; s2_own_record="$base_cli_record_lines"
  detect_base_lane_cli "$s2_base_controls" "$tmp/base-lh-ext.out" "$tmp/base-lh-ext.err" "$base_tree/.lake/build/lib" --lane-handoff adapter-external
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
  timeout "$watchdog" env LD_LIBRARY_PATH="$base_tree/.lake/build/lib" "$s2_base_controls" --parked-lane PK1 >"$s2_pk1_out" 2>"$s2_pk1_err" || s2_pk1_rc=$?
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
  li8_base_roles "$base_tree"
  li8_base_owner_lane_component "$base_tree"
  exit 3
}

case "$scenario" in
  LI1) run_li1 ;;
  LI2) run_li2 ;;
  LI3) run_li3 ;;
  LI4) run_li4 ;;
  LI5) run_li5 ;;
  LI8) run_li8 ;;
  base) run_base ;;
esac

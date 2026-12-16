#!/usr/bin/env bash
#
# Cancellation-handler contract: a handler parked on each task-layer suspension form settles through
# cancellation once, runs its counted cleanup once before settlement, and withdraws its registration so a
# later natural release delivers no retry item to the caller route. See tests/cancel-handler-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/cancel-handler-contract.sh CH1
#   nix develop -c bash tests/cancel-handler-contract.sh CH2
#   nix develop -c bash tests/cancel-handler-contract.sh CH3
#
# No argument selects CH1. The shell drives `lake exe controls --cancel-handler <scenario>`, which runs the
# public task/route operations and prints raw `record:cancelhandler|case=<scenario>|...` lines; the shell owns
# the assertions. It adds no test-only seam.
#
# Exit status: 0 the selected scenario and its own assertions hold; 1 the selected scenario's own Then does
# not hold; 2 a setup condition before the assertion — a build or control failure, a missing, repeated,
# extra or malformed record or field, an absent control record, an invocation that exceeded its watchdog, or
# an unknown selector. A malformed record or field is never an assertion result.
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
  out="$(timeout "${CH_WATCHDOG:-1800}" lake exe controls --cancel-handler "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the control did not finish within ${CH_WATCHDOG:-1800}s" "$out"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: controls exited $status before the scenario's assertion" "$out"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<<"$out"; then
    setup_error "$scenario: the controls executable did not print its baseline header" "$out"
  fi
}

ch1_form_fields() {
  local form="$1"
  local base="case form stage cellOutcome cleanupCount cleanupOutcome postSteps deliveries cleanupBeforeSettlement controlDeliveries controlPostSteps controlOutcome controlCleanupCount controlStage"
  case "$form" in
    await | select)
      printf '%s\n' "$base"
      ;;
    channel-recv)
      printf '%s valueAfterCancel\n' "$base"
      ;;
    channel-send)
      printf '%s queueAfterCancel\n' "$base"
      ;;
    mutex | semaphore)
      printf '%s permitAfterCancel\n' "$base"
      ;;
    waitgroup)
      printf '%s pendingAfterCancel\n' "$base"
      ;;
    control)
      printf 'case form delivered deliveries steps\n'
      ;;
    *)
      return 1
      ;;
  esac
}

records=()

load_ch1_records() {
  local scenario="$1"
  local total
  total="$(printf '%s\n' "$out" | grep -c '^record:cancelhandler' || true)"
  mapfile -t records < <(printf '%s\n' "$out" | grep '^record:cancelhandler|' || true)
  if [ "$total" -ne 8 ] || [ "${#records[@]}" -ne 8 ]; then
    setup_error "$scenario: expected exactly 8 well-formed record:cancelhandler records, saw ${total} marker lines and ${#records[@]} pipe-delimited records" \
      "output=[$out]"
  fi
  local expected=(await select channel-recv channel-send mutex semaphore waitgroup control)
  local i rec prefix form fields expected_fields f
  for i in 0 1 2 3 4 5 6 7; do
    rec="${records[$i]}"
    prefix="${rec%%|*}"
    if [ "$prefix" != "record:cancelhandler" ]; then
      setup_error "$scenario: record $((i + 1)) does not begin with record:cancelhandler" "record=[$rec]"
    fi
    if [ "$(field "$rec" case)" != "$scenario" ]; then
      setup_error "$scenario: record $((i + 1)) does not carry case=${scenario}" "record=[$rec]"
    fi
    form="$(field "$rec" form)"
    if [ "$form" != "${expected[$i]}" ]; then
      setup_error "$scenario: record $((i + 1)) names form [${form}], expected [${expected[$i]}] in order" \
        "record=[$rec]"
    fi
    fields="$(record_fields "${rec#record:cancelhandler|}")"
    expected_fields="$(ch1_form_fields "$form")"
    if [ "$fields" != "$expected_fields" ]; then
      setup_error "$scenario: the ${form} record's fields are [${fields}], not [${expected_fields}]" \
        "record=[$rec]"
    fi
    for f in $expected_fields; do
      if [ -z "$(field "$rec" "$f")" ]; then
        setup_error "$scenario: the ${form} record's field ${f} is empty" "record=[$rec]"
      fi
    done
  done
}

expect_field() {
  local scenario="$1" form="$2" rec="$3" name="$4" expected="$5" actual
  actual="$(field "$rec" "$name")"
  if [ "$actual" != "$expected" ]; then
    fail "${scenario} Then: ${form} ${name}=${actual}, expected ${expected}" "record=[$rec]"
    return 1
  fi
}

check_ch1() {
  local forms=(await select channel-recv channel-send mutex semaphore waitgroup)
  local i form rec extra_name extra_value
  for i in 0 1 2 3 4 5 6; do
    form="${forms[$i]}"
    rec="${records[$i]}"
    expect_field CH1 "$form" "$rec" stage yes || return 1
    expect_field CH1 "$form" "$rec" cellOutcome userError || return 1
    expect_field CH1 "$form" "$rec" cleanupCount 1 || return 1
    expect_field CH1 "$form" "$rec" cleanupOutcome ok || return 1
    expect_field CH1 "$form" "$rec" postSteps 0 || return 1
    expect_field CH1 "$form" "$rec" deliveries 0 || return 1
    expect_field CH1 "$form" "$rec" cleanupBeforeSettlement yes || return 1
    expect_field CH1 "$form" "$rec" controlDeliveries 1 || return 1
    expect_field CH1 "$form" "$rec" controlPostSteps 1 || return 1
    expect_field CH1 "$form" "$rec" controlOutcome ok || return 1
    expect_field CH1 "$form" "$rec" controlCleanupCount 1 || return 1
    expect_field CH1 "$form" "$rec" controlStage yes || return 1
    case "$form" in
      channel-recv)
        expect_field CH1 "$form" "$rec" valueAfterCancel 42 || return 1
        ;;
      channel-send)
        expect_field CH1 "$form" "$rec" queueAfterCancel empty || return 1
        ;;
      mutex | semaphore)
        expect_field CH1 "$form" "$rec" permitAfterCancel yes || return 1
        ;;
      waitgroup)
        expect_field CH1 "$form" "$rec" pendingAfterCancel 0 || return 1
        ;;
      await | select)
        ;;
    esac
  done
  rec="${records[7]}"
  expect_field CH1 control "$rec" delivered yes || return 1
  expect_field CH1 control "$rec" deliveries 1 || return 1
  expect_field CH1 control "$rec" steps 1 || return 1
  printf 'CH1 Then holds — forms=%s control=delivered:1 deliveries:1 steps:1\n' \
    "await,select,channel-recv,channel-send,mutex,semaphore,waitgroup"
}

expect_field_contains() {
  local scenario="$1" label="$2" rec="$3" name="$4" needle="$5" actual
  actual="$(field "$rec" "$name")"
  case "$actual" in
    *"$needle"*) return 0 ;;
  esac
  fail "${scenario} Then: ${label} ${name}=${actual}, expected to contain ${needle}" "record=[$rec]"
  return 1
}

expect_field_prefix() {
  local scenario="$1" label="$2" rec="$3" name="$4" prefix="$5" actual
  actual="$(field "$rec" "$name")"
  case "$actual" in
    "$prefix"*) return 0 ;;
  esac
  fail "${scenario} Then: ${label} ${name}=${actual}, expected to start with ${prefix}" "record=[$rec]"
  return 1
}

ch2_expected_fields() {
  local variant="$1" base="case form"
  if [ -n "$variant" ]; then
    base="$base variant"
  fi
  printf '%s stage outcomeAtStage outcomeBefore reasonBefore settledAtCancel outcomeAfter sameOutcome resolutionsAtCancel resolutionsAfter postSteps exitCount exitAfterRepeat pendingTimersBefore pendingTimersAfter timerRetires timerFiresLate cleanupClose lateRelease lateIgnored leafWithdraw leafWithdrawCount\n' "$base"
}

load_ch2_records() {
  local scenario="$1"
  local total
  total="$(printf '%s\n' "$out" | grep -c '^record:cancelhandler' || true)"
  mapfile -t records < <(printf '%s\n' "$out" | grep '^record:cancelhandler|' || true)
  if [ "$total" -ne 7 ] || [ "${#records[@]}" -ne 7 ]; then
    setup_error "$scenario: expected exactly 7 well-formed record:cancelhandler records, saw ${total} marker lines and ${#records[@]} pipe-delimited records" \
      "output=[$out]"
  fi
  local expected_forms=(recvE recvTimeoutE sendE sendAllE sleepE ioLeaf ioLeaf)
  local expected_variants=("" "" "" "" "" "no-withdraw" "with-withdraw")
  local i rec prefix form variant fields expected_fields f
  for i in 0 1 2 3 4 5 6; do
    rec="${records[$i]}"
    prefix="${rec%%|*}"
    if [ "$prefix" != "record:cancelhandler" ]; then
      setup_error "$scenario: record $((i + 1)) does not begin with record:cancelhandler" "record=[$rec]"
    fi
    if [ "$(field "$rec" case)" != "$scenario" ]; then
      setup_error "$scenario: record $((i + 1)) does not carry case=${scenario}" "record=[$rec]"
    fi
    form="$(field "$rec" form)"
    if [ "$form" != "${expected_forms[$i]}" ]; then
      setup_error "$scenario: record $((i + 1)) names form [${form}], expected [${expected_forms[$i]}] in order" \
        "record=[$rec]"
    fi
    variant="$(field "$rec" variant)"
    if [ "$variant" != "${expected_variants[$i]}" ]; then
      setup_error "$scenario: record $((i + 1)) names variant [${variant}], expected [${expected_variants[$i]}] in order" \
        "record=[$rec]"
    fi
    fields="$(record_fields "${rec#record:cancelhandler|}")"
    expected_fields="$(ch2_expected_fields "${expected_variants[$i]}")"
    if [ "$fields" != "$expected_fields" ]; then
      setup_error "$scenario: the ${form}${variant:+ (${variant})} record's fields are [${fields}], not [${expected_fields}]" \
        "record=[$rec]"
    fi
    for f in $expected_fields; do
      if [ -z "$(field "$rec" "$f")" ]; then
        setup_error "$scenario: the ${form}${variant:+ (${variant})} record's field ${f} is empty" "record=[$rec]"
      fi
    done
  done
}

check_ch2() {
  local forms=(recvE recvTimeoutE sendE sendAllE sleepE ioLeaf ioLeaf)
  local variants=("" "" "" "" "" "no-withdraw" "with-withdraw")
  local i form variant label rec reason
  for i in 0 1 2 3 4 5 6; do
    form="${forms[$i]}"
    variant="${variants[$i]}"
    label="$form"
    if [ -n "$variant" ]; then label="${form}/${variant}"; fi
    rec="${records[$i]}"
    expect_field CH2 "$label" "$rec" stage yes || return 1
    expect_field CH2 "$label" "$rec" outcomeAtStage pending || return 1
    expect_field CH2 "$label" "$rec" outcomeBefore aborted || return 1
    if [ "$form" = sleepE ]; then
      reason="userError:VM: the sleep was cancelled by its scope"
    else
      reason="userError:VM: the scope was cancelled"
    fi
    expect_field CH2 "$label" "$rec" reasonBefore "$reason" || return 1
    expect_field CH2 "$label" "$rec" settledAtCancel yes || return 1
    expect_field CH2 "$label" "$rec" outcomeAfter aborted || return 1
    expect_field CH2 "$label" "$rec" sameOutcome yes || return 1
    expect_field CH2 "$label" "$rec" resolutionsAtCancel 1 || return 1
    expect_field CH2 "$label" "$rec" resolutionsAfter 1 || return 1
    expect_field CH2 "$label" "$rec" postSteps 0 || return 1
    expect_field CH2 "$label" "$rec" exitCount 1 || return 1
    expect_field CH2 "$label" "$rec" exitAfterRepeat 1 || return 1
    if [ "$form" = recvTimeoutE ] || [ "$form" = sleepE ]; then
      expect_field CH2 "$label" "$rec" pendingTimersBefore 1 || return 1
      expect_field CH2 "$label" "$rec" pendingTimersAfter 0 || return 1
      expect_field CH2 "$label" "$rec" timerRetires 1 || return 1
    else
      expect_field CH2 "$label" "$rec" pendingTimersBefore 0 || return 1
      expect_field CH2 "$label" "$rec" pendingTimersAfter 0 || return 1
      expect_field CH2 "$label" "$rec" timerRetires 0 || return 1
    fi
    expect_field CH2 "$label" "$rec" timerFiresLate 0 || return 1
    expect_field CH2 "$label" "$rec" cleanupClose yes || return 1
    case "$form" in
      recvE)
        expect_field CH2 "$label" "$rec" lateRelease sent || return 1
        ;;
      recvTimeoutE)
        expect_field CH2 "$label" "$rec" lateRelease "clockFires=0,peer=sent" || return 1
        ;;
      sleepE)
        expect_field CH2 "$label" "$rec" lateRelease "clockFires=0" || return 1
        ;;
      ioLeaf)
        expect_field CH2 "$label" "$rec" lateRelease callback || return 1
        ;;
      sendE | sendAllE)
        expect_field_contains CH2 "$label" "$rec" lateRelease "close=yes" || return 1
        ;;
    esac
    expect_field CH2 "$label" "$rec" lateIgnored yes || return 1
    if [ "$form" = ioLeaf ] && [ "$variant" = with-withdraw ]; then
      expect_field CH2 "$label" "$rec" leafWithdraw yes || return 1
      expect_field CH2 "$label" "$rec" leafWithdrawCount 1 || return 1
    else
      expect_field CH2 "$label" "$rec" leafWithdraw no || return 1
      expect_field CH2 "$label" "$rec" leafWithdrawCount 0 || return 1
    fi
  done
  printf 'CH2 Then holds — forms=%s control=sleepE\n' \
    "recvE,recvTimeoutE,sendE,sendAllE,sleepE,ioLeaf/no-withdraw,ioLeaf/with-withdraw"
}

ch3_phase_fields() {
  local phase="$1"
  case "$phase" in
    a-completion-first | a-cancellation-first)
      printf 'case phase stage outcomeAtStage outcomeBeforeCancel outcomeAfterCancel outcomeAfterRelease sameOutcome deliveredBytes postSteps resolutions exitCount lateRelease\n'
      ;;
    b)
      printf 'case phase registered pendingTimersBefore pendingTimersAfter timerRetires lateClockFires lateCallbacks callbackAfterWithdraw lateRelease withdrawCalls\n'
      ;;
    c-finalizer-ok)
      printf 'case phase cellBeforeRelease cleanupBeforeRelease cleanupCount cleanupOutcome cleanupError handleOutcome handleError lateCleanupCount\n'
      ;;
    c-oncancel-fail)
      printf 'case phase accepted cellBeforeRelease cleanupBeforeRelease cleanupCount cleanupOutcome cleanupError handleOutcome handleError separation lateCleanupCount\n'
      ;;
    d)
      printf 'case phase cleanupEntered cleanupsBeforeRelease exitPendingBeforeRelease ticketBeforeRelease ticketKind exit exitHasReason exitAgain exitSame ticketRepeatSame cleanupCount\n'
      ;;
    *)
      return 1
      ;;
  esac
}

load_ch3_records() {
  local scenario="$1"
  local total
  total="$(printf '%s\n' "$out" | grep -c '^record:cancelhandler' || true)"
  mapfile -t records < <(printf '%s\n' "$out" | grep '^record:cancelhandler|' || true)
  if [ "$total" -ne 6 ] || [ "${#records[@]}" -ne 6 ]; then
    setup_error "$scenario: expected exactly 6 well-formed record:cancelhandler records, saw ${total} marker lines and ${#records[@]} pipe-delimited records" \
      "output=[$out]"
  fi
  local expected_phases=(a-completion-first a-cancellation-first b c-finalizer-ok c-oncancel-fail d)
  local i rec prefix phase fields expected_fields f
  for i in 0 1 2 3 4 5; do
    rec="${records[$i]}"
    prefix="${rec%%|*}"
    if [ "$prefix" != "record:cancelhandler" ]; then
      setup_error "$scenario: record $((i + 1)) does not begin with record:cancelhandler" "record=[$rec]"
    fi
    if [ "$(field "$rec" case)" != "$scenario" ]; then
      setup_error "$scenario: record $((i + 1)) does not carry case=${scenario}" "record=[$rec]"
    fi
    phase="$(field "$rec" phase)"
    if [ "$phase" != "${expected_phases[$i]}" ]; then
      setup_error "$scenario: record $((i + 1)) names phase [${phase}], expected [${expected_phases[$i]}] in order" \
        "record=[$rec]"
    fi
    fields="$(record_fields "${rec#record:cancelhandler|}")"
    expected_fields="$(ch3_phase_fields "$phase")"
    if [ "$fields" != "$expected_fields" ]; then
      setup_error "$scenario: the ${phase} record's fields are [${fields}], not [${expected_fields}]" \
        "record=[$rec]"
    fi
    for f in $expected_fields; do
      if [ -z "$(field "$rec" "$f")" ]; then
        setup_error "$scenario: the ${phase} record's field ${f} is empty" "record=[$rec]"
      fi
    done
  done
}

check_ch3() {
  local rec exit_text exit_again
  rec="${records[0]}"
  expect_field CH3 a-completion-first "$rec" stage yes || return 1
  expect_field CH3 a-completion-first "$rec" outcomeAtStage pending || return 1
  expect_field CH3 a-completion-first "$rec" outcomeBeforeCancel ok || return 1
  expect_field CH3 a-completion-first "$rec" outcomeAfterCancel ok || return 1
  expect_field CH3 a-completion-first "$rec" outcomeAfterRelease ok || return 1
  expect_field CH3 a-completion-first "$rec" sameOutcome yes || return 1
  expect_field CH3 a-completion-first "$rec" deliveredBytes 4 || return 1
  expect_field CH3 a-completion-first "$rec" postSteps 1 || return 1
  expect_field CH3 a-completion-first "$rec" resolutions 1 || return 1
  expect_field CH3 a-completion-first "$rec" exitCount 1 || return 1
  expect_field CH3 a-completion-first "$rec" lateRelease sent || return 1

  rec="${records[1]}"
  expect_field CH3 a-cancellation-first "$rec" stage yes || return 1
  expect_field CH3 a-cancellation-first "$rec" outcomeAtStage pending || return 1
  expect_field CH3 a-cancellation-first "$rec" outcomeBeforeCancel aborted || return 1
  expect_field CH3 a-cancellation-first "$rec" outcomeAfterCancel aborted || return 1
  expect_field CH3 a-cancellation-first "$rec" outcomeAfterRelease aborted || return 1
  expect_field CH3 a-cancellation-first "$rec" sameOutcome yes || return 1
  expect_field CH3 a-cancellation-first "$rec" deliveredBytes 0 || return 1
  expect_field CH3 a-cancellation-first "$rec" postSteps 0 || return 1
  expect_field CH3 a-cancellation-first "$rec" resolutions 1 || return 1
  expect_field CH3 a-cancellation-first "$rec" exitCount 1 || return 1
  expect_field CH3 a-cancellation-first "$rec" lateRelease late-sent || return 1

  rec="${records[2]}"
  expect_field CH3 b "$rec" registered yes || return 1
  expect_field CH3 b "$rec" pendingTimersBefore 1 || return 1
  expect_field CH3 b "$rec" pendingTimersAfter 0 || return 1
  expect_field CH3 b "$rec" timerRetires 1 || return 1
  expect_field CH3 b "$rec" lateClockFires 0 || return 1
  expect_field CH3 b "$rec" lateCallbacks 0 || return 1
  expect_field CH3 b "$rec" callbackAfterWithdraw - || return 1
  expect_field CH3 b "$rec" lateRelease sent || return 1
  expect_field CH3 b "$rec" withdrawCalls 2 || return 1

  rec="${records[3]}"
  expect_field CH3 c-finalizer-ok "$rec" cellBeforeRelease pending || return 1
  expect_field CH3 c-finalizer-ok "$rec" cleanupBeforeRelease pending || return 1
  expect_field CH3 c-finalizer-ok "$rec" cleanupCount 1 || return 1
  expect_field CH3 c-finalizer-ok "$rec" cleanupOutcome ok || return 1
  expect_field CH3 c-finalizer-ok "$rec" cleanupError - || return 1
  expect_field CH3 c-finalizer-ok "$rec" handleOutcome userError || return 1
  expect_field CH3 c-finalizer-ok "$rec" handleError "userError:ch3: c-finalizer cancelled" || return 1
  expect_field CH3 c-finalizer-ok "$rec" lateCleanupCount 1 || return 1

  rec="${records[4]}"
  expect_field CH3 c-oncancel-fail "$rec" accepted yes || return 1
  expect_field CH3 c-oncancel-fail "$rec" cellBeforeRelease pending || return 1
  expect_field CH3 c-oncancel-fail "$rec" cleanupBeforeRelease pending || return 1
  expect_field CH3 c-oncancel-fail "$rec" cleanupCount 1 || return 1
  expect_field CH3 c-oncancel-fail "$rec" cleanupOutcome userError || return 1
  expect_field CH3 c-oncancel-fail "$rec" cleanupError "userError:ch3: cleanup failed" || return 1
  expect_field CH3 c-oncancel-fail "$rec" handleOutcome userError || return 1
  expect_field CH3 c-oncancel-fail "$rec" handleError "userError:ch3: c-oncancel cancelled" || return 1
  expect_field CH3 c-oncancel-fail "$rec" separation yes || return 1
  expect_field CH3 c-oncancel-fail "$rec" lateCleanupCount 1 || return 1

  rec="${records[5]}"
  expect_field CH3 d "$rec" cleanupEntered yes || return 1
  expect_field CH3 d "$rec" cleanupsBeforeRelease 0 || return 1
  expect_field CH3 d "$rec" exitPendingBeforeRelease yes || return 1
  expect_field CH3 d "$rec" ticketKind userError || return 1
  expect_field_prefix CH3 d "$rec" ticketBeforeRelease "error:" || return 1
  expect_field_contains CH3 d "$rec" ticketBeforeRelease "ch3-cancel-reason" || return 1
  expect_field_contains CH3 d "$rec" exit "cancelled:" || return 1
  expect_field_contains CH3 d "$rec" exit "ch3-cancel-reason" || return 1
  expect_field CH3 d "$rec" exitHasReason yes || return 1
  exit_text="$(field "$rec" exit)"
  exit_again="$(field "$rec" exitAgain)"
  if [ "$exit_again" != "$exit_text" ]; then
    fail "CH3 Then: d exitAgain=${exit_again}, expected ${exit_text}" "record=[$rec]"
    return 1
  fi
  expect_field CH3 d "$rec" exitSame yes || return 1
  expect_field CH3 d "$rec" ticketRepeatSame yes || return 1
  expect_field CH3 d "$rec" cleanupCount 1 || return 1

  printf 'CH3 Then holds — phases=%s\n' \
    "a-completion-first,a-cancellation-first,b,c-finalizer-ok,c-oncancel-fail,d"
}

scenario="${1:-CH1}"

case "$scenario" in
  CH1)
    run_case CH1
    load_ch1_records CH1
    check_ch1 || exit 1
    ;;
  CH2)
    run_case CH2
    load_ch2_records CH2
    check_ch2 || exit 1
    ;;
  CH3)
    run_case CH3
    load_ch3_records CH3
    check_ch3 || exit 1
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select CH1, CH2 or CH3"
    ;;
esac

exit 0

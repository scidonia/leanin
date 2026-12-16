#!/usr/bin/env bash
#
# Cancellation-handler contract: a handler parked on each task-layer suspension form settles through
# cancellation once, runs its counted cleanup once before settlement, and withdraws its registration so a
# later natural release delivers no retry item to the caller route. See tests/cancel-handler-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/cancel-handler-contract.sh CH1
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

scenario="${1:-CH1}"

case "$scenario" in
  CH1)
    run_case CH1
    load_ch1_records CH1
    check_ch1 || exit 1
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select CH1"
    ;;
esac

exit 0

#!/usr/bin/env bash
#
# Drain combinator contract: public LeanIn.Runtime.Drain admission/refusal, exactly-once counted settlement,
# close policies and reports, public ParkedLane composition and Service drain integration (DR1–DR8). See
# tests/drain-combinator-contract.md.
#
# Select one scenario, from the repository root, after building the controls executable once:
#
#   nix develop -c lake build controls
#   nix develop -c bash tests/drain-combinator-contract.sh DR1
#   nix develop -c bash tests/drain-combinator-contract.sh DR2
#   nix develop -c bash tests/drain-combinator-contract.sh DR3
#   nix develop -c bash tests/drain-combinator-contract.sh DR4
#   nix develop -c bash tests/drain-combinator-contract.sh DR5
#   nix develop -c bash tests/drain-combinator-contract.sh DR6
#   nix develop -c bash tests/drain-combinator-contract.sh DR7
#   nix develop -c bash tests/drain-combinator-contract.sh DR8
#
# The shell drives `lake exe controls --drain-combinator <scenario>`, which uses public operations, local
# executors, IO.Promise/channel gates and HarnessClock only, and prints the baseline header and one raw
# `record:draincombinator|case=<scenario>|...` line; the shell owns every assertion about the record's fields.
#
# Exit status: 0 the selected scenario and its own assertions hold; 1 the selected scenario's own Then does not
# hold; 2 a setup condition before the assertion — a build or control failure, a missing baseline header, a
# missing, repeated, extra or malformed record or field, a setupError marker, an unknown selector, or the
# external watchdog. A malformed record or field is never an assertion result.
# No scenario reaches a network service, a language model, a live clock or an external filesystem.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'setup error: cannot resolve the repository root\n' >&2
  exit 2
}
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

then_failed() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

scenario="${1:-}"
case "$scenario" in
  DR1 | DR2 | DR3 | DR4 | DR5 | DR6 | DR7 | DR8) ;;
  *)
    setup_error "usage: $0 DR1|DR2|DR3|DR4|DR5|DR6|DR7|DR8"
    ;;
esac

watchdog_seconds="${DRAIN_COMBINATOR_WATCHDOG:-1800}"

# field <record> <key> — the record's single `key=` value, empty when absent. Callers validate the exact field
# list first, so an absent, repeated or malformed field is reported as setup rather than bound as a value.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

require_field() {
  local case_name="$1" rec="$2" key="$3" n
  n="$(printf '%s\n' "$rec" | tr '|' '\n' | grep -c "^${key}=" || true)"
  if [ "$n" -ne 1 ]; then
    setup_error "${case_name}: the record carries ${key}= ${n} time(s), expected exactly one" \
      "record=[$rec]"
  fi
}

record_fields() {
  printf '%s' "$1" | awk -F'|' '{
    for (i = 1; i <= NF; i++) { split($i, a, "="); printf "%s%s", (i > 1 ? " " : ""), a[1] }
    printf "\n"
  }'
}

require_count() {
  local case_name="$1" rec="$2" key="$3" value
  value="$(field "$rec" "$key")"
  case "$value" in
    '' | *[!0-9]*)
      setup_error "${case_name}: ${key}=${value} is not a decimal count" "record=[$rec]"
      ;;
  esac
}

require_nat_field() {
  local case_name="$1" rec="$2" key="$3" value
  value="$(field "$rec" "$key")"
  case "$value" in
    '' | *[!0-9]*)
      setup_error "${case_name}: ${key}=${value} is not a decimal Nat" "record=[$rec]"
      ;;
  esac
}

require_nat_list() {
  local case_name="$1" rec="$2" key="$3" value
  require_field "$case_name" "$rec" "$key"
  value="$(field "$rec" "$key")"
  if [ -n "$value" ]; then
    case "$value" in
      ,* | *, | *,,* | *[!0-9,]*)
        setup_error "${case_name}: ${key}=${value} is not a comma-separated Nat list" "record=[$rec]"
        ;;
    esac
  fi
}

load_list() {
  local name="$1" raw="$2"
  local -n dest="$name"
  dest=()
  if [ -n "$raw" ]; then
    IFS=',' read -r -a dest <<<"$raw"
  fi
}

sorted_csv() {
  local name="$1"
  local -n src="$name"
  if [ "${#src[@]}" -eq 0 ]; then
    printf ''
    return
  fi
  printf '%s\n' "${src[@]}" | sort -n | paste -sd, -
}

find_input_index() {
  local target="$1"
  shift
  local i=0 v
  for v in "$@"; do
    if [ "$v" = "$target" ]; then
      printf '%d' "$i"
      return 0
    fi
    i=$((i + 1))
  done
  printf '%d' -1
}

expect_field() {
  local case_name="$1" rec="$2" key="$3" expected="$4" got
  got="$(field "$rec" "$key")"
  if [ "$got" != "$expected" ]; then
    then_failed "${case_name} Then: ${key}=${got}, expected ${expected}" "record=[$rec]"
  fi
}

expected_fields() {
  case "$1" in
    DR1)
      printf '%s\n' 'case stopped refused acceptedAfterRefusal settle1First settle1Again closeBeforeLastSettle settle2First settle3First closeAgainSame lateSettle cancelCalls kind accepted settled cancelRequested cancelFailures'
      ;;
    DR2)
      printf '%s\n' 'case timerArmed timerPendingBefore timerPendingAfter advanced clockNow settle1 settle2 cancelCalls kind accepted settled cancelRequested cancelFailures'
      ;;
    DR3)
      printf '%s\n' 'case timerArmed settle1Before advanced clockNow timerPendingAfter cancelCalls cancelSettle settleRepeat kind accepted settled cancelRequested cancelFailures'
      ;;
    DR4)
      printf '%s\n' 'case stopped refused acceptedAfterRefusal cancelCalls cancelSettle1 cancelSettle2 settleAgain1 settleAgain2 closeAgainSame kind accepted settled cancelRequested cancelFailures'
      ;;
    DR5)
      printf '%s\n' 'case stopped refused acceptedAfterRefusal itemInputs itemValues ticketValues valuesMatchInputs drainSettleFirst drainSettleAgain ownerTid stepTids allStepTidsOwner cancelCalls exit exitAgain exitSame kind accepted settled cancelRequested cancelFailures'
      ;;
    DR6)
      printf '%s\n' 'case timerArmed advanced inFlightTicket queuedTicket ticketsHaveReason drainSettleFirst drainSettleAgain stepInputs stepValues cancelCalls exit exitAgain exitSame reasonPresent kind accepted settled cancelRequested cancelFailures'
      ;;
    DR7)
      printf '%s\n' 'case timerArmed advanced clockNow heldPostSteps heldRetired published outstanding faults kind accepted settled cancelRequested cancelFailures'
      ;;
    DR8)
      printf '%s\n' 'case timerArmed advanced clockNow handlerCompleted pubStarted closeBeforeRelease entryCancelResult publishedBeforeRelease published outstanding faults kind accepted settled cancelRequested cancelFailures'
      ;;
    *)
      setup_error "unknown scenario: $1"
      ;;
  esac
}

out=""

run_case() {
  local case_name="$1" status=0 marker
  out="$(timeout "$watchdog_seconds" lake exe controls --drain-combinator "$case_name" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${case_name}: the control did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$out]"
  fi
  marker="$(printf '%s\n' "$out" | grep "^draincombinator|case=${case_name}|setupError=" | tail -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "${case_name}: the control reported a setup failure before producing its record" \
      "marker: $marker" "output=[$out]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${case_name}: controls exited $status before the scenario's assertion" "output=[$out]"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<<"$out"; then
    setup_error "${case_name}: the controls executable did not print its baseline header" "output=[$out]"
  fi
}

record_of() {
  local case_name="$1" total
  local -a records=()
  total="$(printf '%s\n' "$out" | grep -c '^record:draincombinator' || true)"
  mapfile -t records < <(printf '%s\n' "$out" | grep '^record:draincombinator|' || true)
  if [ "$total" -ne 1 ] || [ "${#records[@]}" -ne 1 ]; then
    setup_error "${case_name}: expected exactly one well-formed record:draincombinator| record, saw ${total} marker lines and ${#records[@]} pipe-delimited records" \
      "output=[$out]"
  fi
  local rec="${records[0]}"
  if [ "${rec%%|*}" != "record:draincombinator" ]; then
    setup_error "${case_name}: the record does not begin record:draincombinator|" "record=[$rec]"
  fi
  if [ "$(field "$rec" case)" != "$case_name" ]; then
    setup_error "${case_name}: the record does not carry case=${case_name}" "record=[$rec]"
  fi
  local actual expected f
  actual="$(record_fields "${rec#record:draincombinator|}")"
  expected="$(expected_fields "$case_name")"
  if [ "$actual" != "$expected" ]; then
    setup_error "${case_name}: the record's fields are [${actual}], not [${expected}]" "record=[$rec]"
  fi
  for f in $expected; do
    case "$f" in
      case | itemInputs | itemValues | stepInputs | stepValues | stepTids) ;;
      *)
        if [ -z "$(field "$rec" "$f")" ]; then
          setup_error "${case_name}: the record's field ${f} is empty" "record=[$rec]"
        fi
        ;;
    esac
  done
  printf '%s\n' "$rec"
}

check_DR1() {
  local rec="$1" f
  for f in acceptedAfterRefusal cancelCalls accepted settled cancelRequested cancelFailures; do
    require_count DR1 "$rec" "$f"
  done
  expect_field DR1 "$rec" stopped yes
  expect_field DR1 "$rec" refused yes
  expect_field DR1 "$rec" acceptedAfterRefusal 3
  expect_field DR1 "$rec" settle1First yes
  expect_field DR1 "$rec" settle1Again no
  expect_field DR1 "$rec" closeBeforeLastSettle yes
  expect_field DR1 "$rec" settle2First yes
  expect_field DR1 "$rec" settle3First yes
  expect_field DR1 "$rec" closeAgainSame yes
  expect_field DR1 "$rec" lateSettle no
  expect_field DR1 "$rec" cancelCalls 0
  expect_field DR1 "$rec" kind closed
  expect_field DR1 "$rec" accepted 3
  expect_field DR1 "$rec" settled 3
  expect_field DR1 "$rec" cancelRequested 0
  expect_field DR1 "$rec" cancelFailures 0
  printf 'DR1 Then holds — stopped=%s refused=%s accepted=%s settled=%s kind=%s closeBeforeLastSettle=%s closeAgainSame=%s lateSettle=%s cancelCalls=%s\n' \
    "$(field "$rec" stopped)" "$(field "$rec" refused)" "$(field "$rec" accepted)" \
    "$(field "$rec" settled)" "$(field "$rec" kind)" "$(field "$rec" closeBeforeLastSettle)" \
    "$(field "$rec" closeAgainSame)" "$(field "$rec" lateSettle)" "$(field "$rec" cancelCalls)"
}

check_DR2() {
  local rec="$1" f
  for f in timerPendingBefore timerPendingAfter clockNow cancelCalls accepted settled cancelRequested cancelFailures; do
    require_count DR2 "$rec" "$f"
  done
  expect_field DR2 "$rec" timerArmed yes
  expect_field DR2 "$rec" timerPendingBefore 1
  expect_field DR2 "$rec" timerPendingAfter 0
  expect_field DR2 "$rec" advanced no
  expect_field DR2 "$rec" clockNow 0
  expect_field DR2 "$rec" settle1 yes
  expect_field DR2 "$rec" settle2 yes
  expect_field DR2 "$rec" cancelCalls 0
  expect_field DR2 "$rec" kind closed
  expect_field DR2 "$rec" accepted 2
  expect_field DR2 "$rec" settled 2
  expect_field DR2 "$rec" cancelRequested 0
  expect_field DR2 "$rec" cancelFailures 0
  printf 'DR2 Then holds — timerArmed=%s timerPendingBefore=%s timerPendingAfter=%s advanced=%s clockNow=%s kind=%s cancelCalls=%s\n' \
    "$(field "$rec" timerArmed)" "$(field "$rec" timerPendingBefore)" \
    "$(field "$rec" timerPendingAfter)" "$(field "$rec" advanced)" \
    "$(field "$rec" clockNow)" "$(field "$rec" kind)" "$(field "$rec" cancelCalls)"
}

check_DR3() {
  local rec="$1" f
  for f in clockNow timerPendingAfter cancelCalls accepted settled cancelRequested cancelFailures; do
    require_count DR3 "$rec" "$f"
  done
  expect_field DR3 "$rec" timerArmed yes
  expect_field DR3 "$rec" settle1Before yes
  expect_field DR3 "$rec" advanced yes
  expect_field DR3 "$rec" clockNow 10000000
  expect_field DR3 "$rec" timerPendingAfter 0
  expect_field DR3 "$rec" cancelCalls 1
  expect_field DR3 "$rec" cancelSettle yes
  expect_field DR3 "$rec" settleRepeat no
  expect_field DR3 "$rec" kind timedOut
  expect_field DR3 "$rec" accepted 2
  expect_field DR3 "$rec" settled 2
  expect_field DR3 "$rec" cancelRequested 1
  expect_field DR3 "$rec" cancelFailures 0
  printf 'DR3 Then holds — timerArmed=%s advanced=%s clockNow=%s timerPendingAfter=%s cancelCalls=%s cancelSettle=%s settleRepeat=%s kind=%s cancelRequested=%s\n' \
    "$(field "$rec" timerArmed)" "$(field "$rec" advanced)" "$(field "$rec" clockNow)" \
    "$(field "$rec" timerPendingAfter)" "$(field "$rec" cancelCalls)" \
    "$(field "$rec" cancelSettle)" "$(field "$rec" settleRepeat)" \
    "$(field "$rec" kind)" "$(field "$rec" cancelRequested)"
}

check_DR4() {
  local rec="$1" f
  for f in acceptedAfterRefusal cancelCalls accepted settled cancelRequested cancelFailures; do
    require_count DR4 "$rec" "$f"
  done
  expect_field DR4 "$rec" stopped yes
  expect_field DR4 "$rec" refused yes
  expect_field DR4 "$rec" acceptedAfterRefusal 2
  expect_field DR4 "$rec" cancelCalls 2
  expect_field DR4 "$rec" cancelSettle1 yes
  expect_field DR4 "$rec" cancelSettle2 yes
  expect_field DR4 "$rec" settleAgain1 no
  expect_field DR4 "$rec" settleAgain2 no
  expect_field DR4 "$rec" closeAgainSame yes
  expect_field DR4 "$rec" kind aborted
  expect_field DR4 "$rec" accepted 2
  expect_field DR4 "$rec" settled 2
  expect_field DR4 "$rec" cancelRequested 2
  expect_field DR4 "$rec" cancelFailures 1
  printf 'DR4 Then holds — stopped=%s refused=%s accepted=%s settled=%s kind=%s cancelCalls=%s cancelSettle1=%s cancelSettle2=%s closeAgainSame=%s cancelFailures=%s\n' \
    "$(field "$rec" stopped)" "$(field "$rec" refused)" "$(field "$rec" accepted)" \
    "$(field "$rec" settled)" "$(field "$rec" kind)" "$(field "$rec" cancelCalls)" \
    "$(field "$rec" cancelSettle1)" "$(field "$rec" cancelSettle2)" \
    "$(field "$rec" closeAgainSame)" "$(field "$rec" cancelFailures)"
}

check_DR5() {
  local rec="$1" f
  for f in acceptedAfterRefusal cancelCalls accepted settled cancelRequested cancelFailures; do
    require_count DR5 "$rec" "$f"
  done
  require_nat_field DR5 "$rec" ownerTid
  require_nat_list DR5 "$rec" itemInputs
  require_nat_list DR5 "$rec" itemValues
  require_nat_list DR5 "$rec" stepTids

  expect_field DR5 "$rec" stopped yes
  expect_field DR5 "$rec" refused yes
  expect_field DR5 "$rec" acceptedAfterRefusal 2
  expect_field DR5 "$rec" valuesMatchInputs yes
  expect_field DR5 "$rec" drainSettleFirst yes,yes
  expect_field DR5 "$rec" drainSettleAgain no,no
  expect_field DR5 "$rec" allStepTidsOwner yes
  expect_field DR5 "$rec" cancelCalls 0
  expect_field DR5 "$rec" exit closed
  expect_field DR5 "$rec" exitAgain closed
  expect_field DR5 "$rec" exitSame yes
  expect_field DR5 "$rec" kind closed
  expect_field DR5 "$rec" accepted 2
  expect_field DR5 "$rec" settled 2
  expect_field DR5 "$rec" cancelRequested 0
  expect_field DR5 "$rec" cancelFailures 0

  local -a inputs=() values=() tids=() tickets=()
  load_list inputs "$(field "$rec" itemInputs)"
  load_list values "$(field "$rec" itemValues)"
  load_list tids "$(field "$rec" stepTids)"
  load_list tickets "$(field "$rec" ticketValues)"

  if [ "${#inputs[@]}" -ne 2 ]; then
    then_failed "DR5 Then: itemInputs has length ${#inputs[@]}, expected 2" \
      "itemInputs=$(field "$rec" itemInputs)" "record=[$rec]"
  fi
  if [ "${#values[@]}" -ne 2 ]; then
    then_failed "DR5 Then: itemValues has length ${#values[@]}, expected 2" \
      "itemValues=$(field "$rec" itemValues)" "record=[$rec]"
  fi
  if [ "${#tids[@]}" -ne 2 ]; then
    then_failed "DR5 Then: stepTids has length ${#tids[@]}, expected 2" \
      "stepTids=$(field "$rec" stepTids)" "record=[$rec]"
  fi
  if [ "${#tickets[@]}" -ne 2 ]; then
    then_failed "DR5 Then: ticketValues has ${#tickets[@]} entries, expected 2" \
      "ticketValues=$(field "$rec" ticketValues)" "record=[$rec]"
  fi

  local inputSet
  inputSet="$(sorted_csv inputs)"
  if [ "$inputSet" != "10,20" ]; then
    then_failed "DR5 Then: parsed item input set is [${inputSet}], expected exactly {10,20} with no duplicate" \
      "itemInputs=$(field "$rec" itemInputs)" "record=[$rec]"
  fi

  local i inp val expectedVal tid ownerTid offered ticketToken ticketNum idxInLog
  for i in 0 1; do
    inp="${inputs[$i]}"
    val="${values[$i]}"
    expectedVal="$((10#$inp * 10 + 1))"
    if [ "$((10#$val))" -ne "$expectedVal" ]; then
      then_failed "DR5 Then: itemValues[${i}]=${val} for input ${inp}, expected ${expectedVal} (input * 10 + 1)" \
        "itemInputs=$(field "$rec" itemInputs)" "itemValues=$(field "$rec" itemValues)" "record=[$rec]"
    fi
  done

  for i in 0 1; do
    if [ "$i" -eq 0 ]; then offered=10; else offered=20; fi
    ticketToken="${tickets[$i]}"
    case "$ticketToken" in
      ok:*) ;;
      *)
        then_failed "DR5 Then: ticketValues[${i}]=${ticketToken}, expected ok:<value> for offered input ${offered}" \
          "ticketValues=$(field "$rec" ticketValues)" "record=[$rec]"
        ;;
    esac
    ticketNum="${ticketToken#ok:}"
    case "$ticketNum" in
      '' | *[!0-9]*)
        then_failed "DR5 Then: ticketValues[${i}]=${ticketToken} is not ok:<decimal Nat>" \
          "ticketValues=$(field "$rec" ticketValues)" "record=[$rec]"
        ;;
    esac
    expectedVal="$((offered * 10 + 1))"
    if [ "$((10#$ticketNum))" -ne "$expectedVal" ]; then
      then_failed "DR5 Then: ticketValues[${i}]=${ticketToken} for offered input ${offered}, expected ok:${expectedVal}" \
        "ticketValues=$(field "$rec" ticketValues)" "record=[$rec]"
    fi
    idxInLog="$(find_input_index "$offered" "${inputs[@]}")"
    if [ "$idxInLog" -lt 0 ]; then
      then_failed "DR5 Then: offered input ${offered} is absent from the parsed step log" \
        "itemInputs=$(field "$rec" itemInputs)" "record=[$rec]"
    fi
    if [ "$((10#${values[$idxInLog]}))" -ne "$((10#$ticketNum))" ]; then
      then_failed "DR5 Then: the ticket value for offered input ${offered} is ${ticketNum}, but the step value recorded for that input is ${values[$idxInLog]}" \
        "ticketValues=$(field "$rec" ticketValues)" "itemValues=$(field "$rec" itemValues)" "record=[$rec]"
    fi
  done

  ownerTid="$(field "$rec" ownerTid)"
  for i in 0 1; do
    tid="${tids[$i]}"
    if [ "$tid" != "$ownerTid" ]; then
      then_failed "DR5 Then: stepTids[${i}]=${tid} is not ownerTid=${ownerTid}; every step must run on the captured owner lane" \
        "stepTids=$(field "$rec" stepTids)" "record=[$rec]"
    fi
  done

  printf 'DR5 Then holds — accepted=%s settled=%s itemInputs=%s itemValues=%s ticketValues=%s ownerTid=%s stepTids=%s exit=%s exitAgain=%s\n' \
    "$(field "$rec" accepted)" "$(field "$rec" settled)" "$(field "$rec" itemInputs)" \
    "$(field "$rec" itemValues)" "$(field "$rec" ticketValues)" "$ownerTid" \
    "$(field "$rec" stepTids)" "$(field "$rec" exit)" "$(field "$rec" exitAgain)"
}

check_DR6() {
  local rec="$1" f
  for f in cancelCalls accepted settled cancelRequested cancelFailures; do
    require_count DR6 "$rec" "$f"
  done
  require_nat_list DR6 "$rec" stepInputs
  require_nat_list DR6 "$rec" stepValues

  expect_field DR6 "$rec" timerArmed yes
  expect_field DR6 "$rec" advanced yes
  expect_field DR6 "$rec" ticketsHaveReason yes
  expect_field DR6 "$rec" drainSettleFirst yes,yes
  expect_field DR6 "$rec" drainSettleAgain no,no
  expect_field DR6 "$rec" cancelCalls 2
  expect_field DR6 "$rec" exitSame yes
  expect_field DR6 "$rec" reasonPresent yes
  expect_field DR6 "$rec" kind timedOut
  expect_field DR6 "$rec" accepted 2
  expect_field DR6 "$rec" settled 2
  expect_field DR6 "$rec" cancelRequested 2
  expect_field DR6 "$rec" cancelFailures 0

  local key ticketValue
  for key in inFlightTicket queuedTicket; do
    ticketValue="$(field "$rec" "$key")"
    case "$ticketValue" in
      error:*) ;;
      *)
        then_failed "DR6 Then: ${key}=${ticketValue}, expected an error:<reason> settlement" \
          "record=[$rec]"
        ;;
    esac
    case "$ticketValue" in
      *dr6-cancel-reason*) ;;
      *)
        then_failed "DR6 Then: ${key}=${ticketValue} does not carry the supplied cancellation reason dr6-cancel-reason" \
          "record=[$rec]"
        ;;
    esac
  done

  local exitValue exitAgainValue
  exitValue="$(field "$rec" exit)"
  exitAgainValue="$(field "$rec" exitAgain)"
  case "$exitValue" in
    cancelled:*) ;;
    *)
      then_failed "DR6 Then: exit=${exitValue}, expected cancelled:<reason>" "record=[$rec]"
      ;;
  esac
  case "$exitValue" in
    *dr6-cancel-reason*) ;;
    *)
      then_failed "DR6 Then: exit=${exitValue} does not carry the supplied cancellation reason dr6-cancel-reason" \
        "record=[$rec]"
      ;;
  esac
  if [ "$exitAgainValue" != "$exitValue" ]; then
    then_failed "DR6 Then: exitAgain=${exitAgainValue}, expected the repeated exit ${exitValue}" \
      "record=[$rec]"
  fi

  local -a inputs=() values=()
  load_list inputs "$(field "$rec" stepInputs)"
  load_list values "$(field "$rec" stepValues)"
  if [ "${#inputs[@]}" -ne 1 ]; then
    then_failed "DR6 Then: stepInputs has length ${#inputs[@]}, expected 1 (only the in-flight item entered the step)" \
      "stepInputs=$(field "$rec" stepInputs)" "record=[$rec]"
  fi
  if [ "${#values[@]}" -ne 1 ]; then
    then_failed "DR6 Then: stepValues has length ${#values[@]}, expected 1" \
      "stepValues=$(field "$rec" stepValues)" "record=[$rec]"
  fi
  if [ "$((10#${inputs[0]}))" -ne 10 ]; then
    then_failed "DR6 Then: stepInputs[0]=${inputs[0]}, expected 10" \
      "stepInputs=$(field "$rec" stepInputs)" "record=[$rec]"
  fi
  if [ "$((10#${values[0]}))" -ne 101 ]; then
    then_failed "DR6 Then: stepValues[0]=${values[0]}, expected 101 for input 10" \
      "stepValues=$(field "$rec" stepValues)" "record=[$rec]"
  fi

  printf 'DR6 Then holds — accepted=%s settled=%s kind=%s cancelCalls=%s cancelRequested=%s stepInputs=%s stepValues=%s exit=%s exitSame=%s\n' \
    "$(field "$rec" accepted)" "$(field "$rec" settled)" "$(field "$rec" kind)" \
    "$(field "$rec" cancelCalls)" "$(field "$rec" cancelRequested)" \
    "$(field "$rec" stepInputs)" "$(field "$rec" stepValues)" \
    "$(field "$rec" exit)" "$(field "$rec" exitSame)"
}

check_DR7() {
  local rec="$1" f
  for f in clockNow heldPostSteps outstanding faults accepted settled cancelRequested cancelFailures; do
    require_count DR7 "$rec" "$f"
  done
  expect_field DR7 "$rec" timerArmed yes
  expect_field DR7 "$rec" advanced yes
  expect_field DR7 "$rec" clockNow 10000000
  expect_field DR7 "$rec" heldPostSteps 1
  expect_field DR7 "$rec" heldRetired yes
  expect_field DR7 "$rec" published '[101]'
  expect_field DR7 "$rec" outstanding 0
  expect_field DR7 "$rec" faults 0
  expect_field DR7 "$rec" kind timedOut
  expect_field DR7 "$rec" accepted 2
  expect_field DR7 "$rec" settled 2
  expect_field DR7 "$rec" cancelRequested 1
  expect_field DR7 "$rec" cancelFailures 0
  printf 'DR7 Then holds — timerArmed=%s advanced=%s clockNow=%s heldPostSteps=%s heldRetired=%s published=%s outstanding=%s faults=%s kind=%s accepted=%s settled=%s cancelRequested=%s cancelFailures=%s\n' \
    "$(field "$rec" timerArmed)" "$(field "$rec" advanced)" "$(field "$rec" clockNow)" \
    "$(field "$rec" heldPostSteps)" "$(field "$rec" heldRetired)" "$(field "$rec" published)" \
    "$(field "$rec" outstanding)" "$(field "$rec" faults)" "$(field "$rec" kind)" \
    "$(field "$rec" accepted)" "$(field "$rec" settled)" "$(field "$rec" cancelRequested)" \
    "$(field "$rec" cancelFailures)"
}

check_DR8() {
  local rec="$1" f
  for f in clockNow outstanding faults accepted settled cancelRequested cancelFailures; do
    require_count DR8 "$rec" "$f"
  done
  expect_field DR8 "$rec" timerArmed yes
  expect_field DR8 "$rec" advanced yes
  expect_field DR8 "$rec" clockNow 10000000
  expect_field DR8 "$rec" handlerCompleted yes
  expect_field DR8 "$rec" pubStarted yes
  expect_field DR8 "$rec" closeBeforeRelease yes
  expect_field DR8 "$rec" entryCancelResult no
  expect_field DR8 "$rec" publishedBeforeRelease '[]'
  expect_field DR8 "$rec" published '[808]'
  expect_field DR8 "$rec" outstanding 0
  expect_field DR8 "$rec" faults 0
  expect_field DR8 "$rec" kind timedOut
  expect_field DR8 "$rec" accepted 1
  expect_field DR8 "$rec" settled 1
  expect_field DR8 "$rec" cancelRequested 1
  expect_field DR8 "$rec" cancelFailures 0
  printf 'DR8 Then holds — timerArmed=%s advanced=%s clockNow=%s handlerCompleted=%s pubStarted=%s closeBeforeRelease=%s entryCancelResult=%s publishedBeforeRelease=%s published=%s outstanding=%s faults=%s kind=%s accepted=%s settled=%s cancelRequested=%s cancelFailures=%s\n' \
    "$(field "$rec" timerArmed)" "$(field "$rec" advanced)" "$(field "$rec" clockNow)" \
    "$(field "$rec" handlerCompleted)" "$(field "$rec" pubStarted)" \
    "$(field "$rec" closeBeforeRelease)" "$(field "$rec" entryCancelResult)" \
    "$(field "$rec" publishedBeforeRelease)" "$(field "$rec" published)" \
    "$(field "$rec" outstanding)" "$(field "$rec" faults)" "$(field "$rec" kind)" \
    "$(field "$rec" accepted)" "$(field "$rec" settled)" \
    "$(field "$rec" cancelRequested)" "$(field "$rec" cancelFailures)"
}

run_case "$scenario"
rec="$(record_of "$scenario")"
case "$scenario" in
  DR1) check_DR1 "$rec" ;;
  DR2) check_DR2 "$rec" ;;
  DR3) check_DR3 "$rec" ;;
  DR4) check_DR4 "$rec" ;;
  DR5) check_DR5 "$rec" ;;
  DR6) check_DR6 "$rec" ;;
  DR7) check_DR7 "$rec" ;;
  DR8) check_DR8 "$rec" ;;
esac
exit 0

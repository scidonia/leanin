#!/usr/bin/env bash
#
# The public parked-lane attach contract: repeated park, execute, return, re-arm and typed exit on one lane
# (PK1), one-read-at-a-time and captured-route owner checks through the attach loop with a Pinned-body
# `Pinned.attachLane` owner attach (PK2), close drain, cancellation typed exit and exactly-once ticket
# settlement (PK3), and uncaught step failure typed exit and queued-ticket settlement (PK4). See
# tests/parked-lane-contract.md.
#
# Select one scenario, from the repository root, after building the controls executable once:
#
#   nix develop -c lake build controls
#   nix develop -c bash tests/parked-lane-contract.sh PK1
#   nix develop -c bash tests/parked-lane-contract.sh PK2
#   nix develop -c bash tests/parked-lane-contract.sh PK3
#   nix develop -c bash tests/parked-lane-contract.sh PK4
#
# The fixture drives the public `controls --parked-lane <scenario>` record mode. The control prints stage
# markers while it runs and one `record:parkedlane|case=<scenario>|...` line last; the shell owns every
# assertion about the record's named fields. Exit 0 the selected scenario's Then holds; 1 the selected
# scenario's own Then fails; 2 a setup condition before the assertion — missing or repeated record, missing
# or repeated field, malformed record,
# missing baseline header, a failed build or run, an unknown selector, or the external watchdog.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_PARKED_LANE_WATCHDOG:-300}"
readonly cancel_reason="pk3-cancel-reason"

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
  exit 1
}

# field <record> <key> — the value of the record's `key=` field, empty when absent. Callers require the key
# separately, so an absent field is reported as setup rather than bound as an empty value.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# require_field <scenario> <record> <key> — the record carries exactly one `key=` field. Absent or repeated
# is a setup condition, not an assertion about the scenario.
require_field() {
  local scenario="$1" rec="$2" key="$3" n
  n="$(printf '%s\n' "$rec" | tr '|' '\n' | grep -c "^${key}=" || true)"
  if [ "$n" -ne 1 ]; then
    setup_error "${scenario}: the record carries ${key}= ${n} time(s), expected exactly one" \
      "record=[$rec]"
  fi
}

# expect_field <scenario> <record> <key> <expected> — the record's named field equals the expected value.
expect_field() {
  local scenario="$1" rec="$2" key="$3" expected="$4" got
  got="$(field "$rec" "$key")"
  if [ "$got" != "$expected" ]; then
    fail "${scenario} Then: ${key}=${got}, expected ${expected}" "record=[$rec]"
  fi
}

# require_count <scenario> <record> <key> — the named field is a decimal count, so a numeric comparison can
# never silently succeed on a non-number. A non-number is a malformed record: setup, not the Then.
require_count() {
  local scenario="$1" rec="$2" key="$3" value
  value="$(field "$rec" "$key")"
  case "$value" in
    '' | *[!0-9]*)
      setup_error "${scenario}: ${key}=${value} is not a decimal count" "record=[$rec]"
      ;;
  esac
}

# require_nat_field <scenario> <record> <key> — the named field is a decimal Nat (a thread id or value).
require_nat_field() {
  local scenario="$1" rec="$2" key="$3" value
  value="$(field "$rec" "$key")"
  case "$value" in
    '' | *[!0-9]*)
      setup_error "${scenario}: ${key}=${value} is not a decimal Nat" "record=[$rec]"
      ;;
  esac
}

# require_nat_list <scenario> <record> <key> — the named field is a comma-separated decimal Nat list (possibly
# empty, when the list field is present with an empty value). Any other shape is a malformed record: setup.
require_nat_list() {
  local scenario="$1" rec="$2" key="$3" value
  require_field "$scenario" "$rec" "$key"
  value="$(field "$rec" "$key")"
  if [ -n "$value" ]; then
    case "$value" in
      ,* | *, | *,,* | *[!0-9,]*)
        setup_error "${scenario}: ${key}=${value} is not a comma-separated Nat list" "record=[$rec]"
        ;;
    esac
  fi
}

# load_list <array-name> <raw> — split a validated comma-separated Nat list into the named array variable.
load_list() {
  local name="$1" raw="$2"
  local -n dest="$name"
  dest=()
  if [ -n "$raw" ]; then
    IFS=',' read -r -a dest <<<"$raw"
  fi
}

out=""

# last_stage <captured-output> — the last stage marker the control flushed for the scenario, or `(none
# flushed)`. A process stopped by the external watchdog cannot print a final record, so only its last marker
# is available, and it asserts nothing.
last_stage() {
  local stage
  stage="$(printf '%s\n' "$1" \
    | sed -n 's/^parkedlane|case=[A-Za-z0-9][A-Za-z0-9]*|stage=\([A-Za-z][A-Za-z0-9-]*\)$/\1/p' \
    | tail -n 1)"
  if [ -z "$stage" ]; then
    printf '(none flushed)'
  else
    printf '%s' "$stage"
  fi
}

timeout_setup() {
  local scenario="$1" output="$2" marker
  marker="$(last_stage "$output")"
  printf 'setup timeout, last stage: %s\n' "$marker" >&2
  printf '  %s: the control did not finish within %ss — a bounded wait, neither a red nor a pass\n' \
    "$scenario" "$watchdog_seconds" >&2
  exit 2
}

marker_of() {
  local case_name="$1"
  printf '%s\n' "$out" \
    | grep "^parkedlane|case=${case_name}|" \
    | grep -e '|stage=' -e '|setupError=' \
    | tail -n 1 || true
}

# run_case <scenario> — run the public control for the scenario and keep its output. A nonzero exit, a setup
# marker, a missing baseline header or a watchdog expiry is setup: the record the Then asserts on was never
# produced.
run_case() {
  local scenario="$1" status=0 marker
  out="$(timeout "$watchdog_seconds" lake exe controls --parked-lane "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    timeout_setup "$scenario" "$out"
  fi
  marker="$(marker_of "$scenario")"
  case "$marker" in
    *'|setupError='*)
      setup_error "$scenario: the control reported a setup failure before completing its record" \
        "marker: $marker" "output=[$out]"
      ;;
  esac
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: controls exited $status before the scenario's assertion" \
      "last marker: ${marker:-<none>}" "output=[$out]"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<<"$out"; then
    setup_error "$scenario: the controls executable did not print its baseline header" "output=[$out]"
  fi
}

record_lines() {
  local case_name="$1"
  grep "^record:parkedlane|case=${case_name}|" <<<"$out" \
    | grep -v -e '|stage=' -e '|setupError='
}

record_of() {
  local case_name="$1" n
  n="$(record_lines "$case_name" | wc -l | tr -d '[:space:]')"
  if [ "$n" -ne 1 ]; then
    setup_error "${case_name}: expected exactly one record:parkedlane|case=${case_name}| line, saw ${n}" \
      "output=[$out]"
  fi
  record_lines "$case_name" | head -n 1
}

# sorted_csv <array-name> — the ascending comma-separated values of a numeric array, for set comparison.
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

check_pk1() {
  local rec
  rec="$(record_of PK1)"
  local key
  for key in capacity cycles zeroCapacityRefused zeroCapacityNamesCapacity \
    doubleAttachRefused doubleAttachKind doubleAttachNamesAttach maxConcurrentSteps \
    stepInputs stepValues stepTids ownerTid allStepTidsOwner offerTid offerOffLane \
    tryFull parkedOffer parkedOfferResumedAfterRoom ticketValues ticketsMatch \
    ticketRepeat ticketRepeatSame exit exitAgain exitSame; do
    require_field PK1 "$rec" "$key"
  done
  require_count PK1 "$rec" capacity
  require_count PK1 "$rec" cycles
  require_count PK1 "$rec" maxConcurrentSteps
  require_nat_field PK1 "$rec" ownerTid
  require_nat_field PK1 "$rec" offerTid
  require_nat_field PK1 "$rec" ticketRepeat
  require_nat_list PK1 "$rec" stepInputs
  require_nat_list PK1 "$rec" stepValues
  require_nat_list PK1 "$rec" stepTids
  require_nat_list PK1 "$rec" ticketValues

  expect_field PK1 "$rec" capacity 2
  expect_field PK1 "$rec" cycles 4
  expect_field PK1 "$rec" zeroCapacityRefused yes
  expect_field PK1 "$rec" zeroCapacityNamesCapacity yes
  expect_field PK1 "$rec" doubleAttachRefused yes
  expect_field PK1 "$rec" doubleAttachKind userError
  expect_field PK1 "$rec" doubleAttachNamesAttach yes
  expect_field PK1 "$rec" maxConcurrentSteps 1
  expect_field PK1 "$rec" tryFull full
  expect_field PK1 "$rec" parkedOffer offered
  expect_field PK1 "$rec" parkedOfferResumedAfterRoom yes
  expect_field PK1 "$rec" offerOffLane yes
  expect_field PK1 "$rec" ticketsMatch yes
  expect_field PK1 "$rec" ticketRepeatSame yes
  expect_field PK1 "$rec" exit done:900
  expect_field PK1 "$rec" exitAgain done:900
  expect_field PK1 "$rec" exitSame yes

  local ownerTid offerTid
  ownerTid="$(field "$rec" ownerTid)"
  offerTid="$(field "$rec" offerTid)"
  if [ "$offerTid" = "$ownerTid" ]; then
    fail "PK1 Then: offerTid=${offerTid} equals ownerTid=${ownerTid}; the parked offer must be off the owner lane" \
      "record=[$rec]"
  fi

  local -a inputs=() values=() tids=() tickets=()
  load_list inputs "$(field "$rec" stepInputs)"
  load_list values "$(field "$rec" stepValues)"
  load_list tids "$(field "$rec" stepTids)"
  load_list tickets "$(field "$rec" ticketValues)"

  if [ "${#inputs[@]}" -ne 4 ]; then
    fail "PK1 Then: stepInputs has length ${#inputs[@]}, expected 4" "stepInputs=$(field "$rec" stepInputs)" \
      "record=[$rec]"
  fi
  if [ "${#values[@]}" -ne 4 ]; then
    fail "PK1 Then: stepValues has length ${#values[@]}, expected 4" "stepValues=$(field "$rec" stepValues)" \
      "record=[$rec]"
  fi
  if [ "${#tids[@]}" -ne 4 ]; then
    fail "PK1 Then: stepTids has length ${#tids[@]}, expected 4" "stepTids=$(field "$rec" stepTids)" \
      "record=[$rec]"
  fi
  if [ "${#tickets[@]}" -ne 4 ]; then
    fail "PK1 Then: ticketValues has length ${#tickets[@]}, expected 4" "ticketValues=$(field "$rec" ticketValues)" \
      "record=[$rec]"
  fi

  local inputSet
  inputSet="$(sorted_csv inputs)"
  if [ "$inputSet" != "1,2,3,4" ]; then
    fail "PK1 Then: parsed step input set is [${inputSet}], expected exactly {1,2,3,4} with no duplicate" \
      "stepInputs=$(field "$rec" stepInputs)" "record=[$rec]"
  fi

  local i inp val tid expectedVal
  for i in 0 1 2 3; do
    inp="${inputs[$i]}"
    val="${values[$i]}"
    tid="${tids[$i]}"
    expectedVal="$((10#$inp * 10 + 1))"
    if [ "$((10#$val))" -ne "$expectedVal" ]; then
      fail "PK1 Then: stepValues[${i}]=${val} for input ${inp}, expected ${expectedVal} (input * 10 + 1)" \
        "stepInputs=$(field "$rec" stepInputs)" "stepValues=$(field "$rec" stepValues)" "record=[$rec]"
    fi
    if [ "$tid" != "$ownerTid" ]; then
      fail "PK1 Then: stepTids[${i}]=${tid} is not ownerTid=${ownerTid}; every cycle must run on the owner lane" \
        "stepTids=$(field "$rec" stepTids)" "record=[$rec]"
    fi
  done

  # Bind each ticket value to the step value recorded for the same offer input, through the input->output map.
  local a idx ticketField valueField
  for a in 1 2 3 4; do
    idx="$(find_input_index "$a" "${inputs[@]}")"
    if [ "$idx" -lt 0 ]; then
      fail "PK1 Then: input ${a} is absent from the parsed step log" "record=[$rec]"
    fi
    ticketField="${tickets[$((a - 1))]}"
    valueField="${values[$idx]}"
    if [ "$((10#$ticketField))" -ne "$((10#$valueField))" ]; then
      fail "PK1 Then: the ticket field for offer ${a} is ${ticketField}, but the step value recorded for input ${a} is ${valueField}" \
        "ticketValues=$(field "$rec" ticketValues)" "stepValues=$(field "$rec" stepValues)" "record=[$rec]"
    fi
  done

  local repeat
  repeat="$(field "$rec" ticketRepeat)"
  if [ "$((10#$repeat))" -ne "$((10#${tickets[1]}))" ]; then
    fail "PK1 Then: ticketRepeat=${repeat}, expected the offer-2 ticket value ${tickets[1]}" \
      "ticketValues=$(field "$rec" ticketValues)" "record=[$rec]"
  fi

  printf 'PK1 Then holds — capacity=%s cycles=%s maxConcurrentSteps=%s ownerTid=%s offerTid=%s stepInputs=%s stepValues=%s ticketValues=%s ticketRepeat=%s exit=%s\n' \
    "$(field "$rec" capacity)" "$(field "$rec" cycles)" "$(field "$rec" maxConcurrentSteps)" \
    "$ownerTid" "$offerTid" "$(field "$rec" stepInputs)" "$(field "$rec" stepValues)" \
    "$(field "$rec" ticketValues)" "$repeat" "$(field "$rec" exit)"
}

check_error_ticket() {
  local scenario="$1" rec="$2" label="$3" value="$4" kind_key="$5"
  local again_key="$6" same_key="$7"
  case "$value" in
    error:*) ;;
    *)
      fail "${scenario} Then: ${label}=${value}, expected an error:<text> settlement" "record=[$rec]"
      ;;
  esac
  case "$value" in
    *"${cancel_reason}"*) ;;
    *)
      fail "${scenario} Then: ${label}=${value} does not carry the supplied cancellation reason '${cancel_reason}'" \
        "record=[$rec]"
      ;;
  esac
  expect_field "$scenario" "$rec" "$kind_key" userError
  if [ -n "$again_key" ]; then
    local again
    again="$(field "$rec" "$again_key")"
    if [ "$again" != "$value" ]; then
      fail "${scenario} Then: ${again_key}=${again}, expected ${value} (repeat await of the same ticket)" \
        "record=[$rec]"
    fi
    expect_field "$scenario" "$rec" "$same_key" yes
  fi
}

check_cancelled_exit() {
  local scenario="$1" rec="$2" key="$3" value="$4"
  case "$value" in
    cancelled:*) ;;
    *)
      fail "${scenario} Then: ${key}=${value}, expected cancelled:<reason>" "record=[$rec]"
      ;;
  esac
  case "$value" in
    *"${cancel_reason}"*) ;;
    *)
      fail "${scenario} Then: ${key}=${value} does not carry the supplied cancellation reason '${cancel_reason}'" \
        "record=[$rec]"
      ;;
  esac
}

check_pk3() {
  local rec
  rec="$(record_of PK3)"
  local key
  for key in closeCapacity ownerTid closeTryFull closeParkedOffer closeParkedResumedAfterClose \
    closeNewOffer closeStepInputs closeStepValues closeStepTids closeOfferTid closeTicketValues \
    closeTicketsMatch closeTicketRepeat closeTicketRepeatSame closeExit closeExitAgain closeExitSame \
    cancelCapacity cancelTryFull cancelParkedOffer cancelParkedResumedAfterCancel cancelNewOffer \
    cancelStopObserved cancelStepInputs cancelStepValues cancelStepTids cancelOfferTid \
    cancelInFlightTicket cancelInFlightTicketKind cancelInFlightTicketAgain cancelInFlightTicketSame \
    cancelPendingTicket cancelPendingTicketKind cancelPendingTicketAgain cancelPendingTicketSame \
    cancelSecondPendingTicket cancelSecondPendingTicketKind cancelCleanupCount \
    cancelExit cancelExitAgain cancelExitSame; do
    require_field PK3 "$rec" "$key"
  done

  require_count PK3 "$rec" closeCapacity
  require_count PK3 "$rec" cancelCapacity
  require_count PK3 "$rec" cancelCleanupCount
  require_nat_field PK3 "$rec" ownerTid
  require_nat_field PK3 "$rec" closeOfferTid
  require_nat_field PK3 "$rec" cancelOfferTid
  require_nat_field PK3 "$rec" closeTicketRepeat
  require_nat_list PK3 "$rec" closeStepInputs
  require_nat_list PK3 "$rec" closeStepValues
  require_nat_list PK3 "$rec" closeStepTids
  require_nat_list PK3 "$rec" closeTicketValues
  require_nat_list PK3 "$rec" cancelStepInputs
  require_nat_list PK3 "$rec" cancelStepValues
  require_nat_list PK3 "$rec" cancelStepTids

  # phase 1: close drain
  expect_field PK3 "$rec" closeCapacity 2
  expect_field PK3 "$rec" closeTryFull full
  expect_field PK3 "$rec" closeParkedOffer closed
  expect_field PK3 "$rec" closeParkedResumedAfterClose yes
  expect_field PK3 "$rec" closeNewOffer closed
  expect_field PK3 "$rec" closeExit closed
  expect_field PK3 "$rec" closeExitAgain closed
  expect_field PK3 "$rec" closeExitSame yes

  local ownerTid closeOfferTid cancelOfferTid
  ownerTid="$(field "$rec" ownerTid)"
  closeOfferTid="$(field "$rec" closeOfferTid)"
  cancelOfferTid="$(field "$rec" cancelOfferTid)"
  if [ "$closeOfferTid" = "$ownerTid" ]; then
    fail "PK3 Then: closeOfferTid=${closeOfferTid} equals ownerTid=${ownerTid}; the parked close offerer must be off the owner lane" \
      "record=[$rec]"
  fi
  if [ "$cancelOfferTid" = "$ownerTid" ]; then
    fail "PK3 Then: cancelOfferTid=${cancelOfferTid} equals ownerTid=${ownerTid}; the parked cancel offerer must be off the owner lane" \
      "record=[$rec]"
  fi

  local -a closeInputs=() closeValues=() closeTids=() closeTickets=()
  load_list closeInputs "$(field "$rec" closeStepInputs)"
  load_list closeValues "$(field "$rec" closeStepValues)"
  load_list closeTids "$(field "$rec" closeStepTids)"
  load_list closeTickets "$(field "$rec" closeTicketValues)"

  if [ "${#closeInputs[@]}" -ne 3 ]; then
    fail "PK3 Then: closeStepInputs has length ${#closeInputs[@]}, expected 3" \
      "closeStepInputs=$(field "$rec" closeStepInputs)" "record=[$rec]"
  fi
  if [ "${#closeValues[@]}" -ne 3 ]; then
    fail "PK3 Then: closeStepValues has length ${#closeValues[@]}, expected 3" \
      "closeStepValues=$(field "$rec" closeStepValues)" "record=[$rec]"
  fi
  if [ "${#closeTids[@]}" -ne 3 ]; then
    fail "PK3 Then: closeStepTids has length ${#closeTids[@]}, expected 3" \
      "closeStepTids=$(field "$rec" closeStepTids)" "record=[$rec]"
  fi
  if [ "${#closeTickets[@]}" -ne 3 ]; then
    fail "PK3 Then: closeTicketValues has length ${#closeTickets[@]}, expected 3" \
      "closeTicketValues=$(field "$rec" closeTicketValues)" "record=[$rec]"
  fi

  local closeInputSet
  closeInputSet="$(sorted_csv closeInputs)"
  if [ "$closeInputSet" != "1,2,3" ]; then
    fail "PK3 Then: parsed close step input set is [${closeInputSet}], expected exactly {1,2,3} with no duplicate" \
      "closeStepInputs=$(field "$rec" closeStepInputs)" "record=[$rec]"
  fi

  local i inp val tid expectedVal
  for i in 0 1 2; do
    inp="${closeInputs[$i]}"
    val="${closeValues[$i]}"
    tid="${closeTids[$i]}"
    expectedVal="$((10#$inp * 100 + 1))"
    if [ "$((10#$val))" -ne "$expectedVal" ]; then
      fail "PK3 Then: closeStepValues[${i}]=${val} for input ${inp}, expected ${expectedVal} (input * 100 + 1)" \
        "closeStepInputs=$(field "$rec" closeStepInputs)" "closeStepValues=$(field "$rec" closeStepValues)" \
        "record=[$rec]"
    fi
    if [ "$tid" != "$ownerTid" ]; then
      fail "PK3 Then: closeStepTids[${i}]=${tid} is not ownerTid=${ownerTid}; accepted items must drain in the attach owner lane" \
        "closeStepTids=$(field "$rec" closeStepTids)" "record=[$rec]"
    fi
  done

  local a idx ticketField valueField repeat
  for a in 1 2 3; do
    idx="$(find_input_index "$a" "${closeInputs[@]}")"
    if [ "$idx" -lt 0 ]; then
      fail "PK3 Then: input ${a} is absent from the parsed close step log" "record=[$rec]"
    fi
    ticketField="${closeTickets[$((a - 1))]}"
    valueField="${closeValues[$idx]}"
    if [ "$((10#$ticketField))" -ne "$((10#$valueField))" ]; then
      fail "PK3 Then: the close ticket field for offer ${a} is ${ticketField}, but the step value recorded for input ${a} is ${valueField}" \
        "closeTicketValues=$(field "$rec" closeTicketValues)" "closeStepValues=$(field "$rec" closeStepValues)" \
        "record=[$rec]"
    fi
  done
  expect_field PK3 "$rec" closeTicketsMatch yes
  repeat="$(field "$rec" closeTicketRepeat)"
  if [ "$((10#$repeat))" -ne "$((10#${closeTickets[1]}))" ]; then
    fail "PK3 Then: closeTicketRepeat=${repeat}, expected the offer-2 close ticket value ${closeTickets[1]}" \
      "closeTicketValues=$(field "$rec" closeTicketValues)" "record=[$rec]"
  fi
  expect_field PK3 "$rec" closeTicketRepeatSame yes

  # phase 2: cancellation
  expect_field PK3 "$rec" cancelCapacity 2
  expect_field PK3 "$rec" cancelTryFull full
  expect_field PK3 "$rec" cancelParkedOffer closed
  expect_field PK3 "$rec" cancelParkedResumedAfterCancel yes
  expect_field PK3 "$rec" cancelNewOffer closed
  expect_field PK3 "$rec" cancelStopObserved yes
  expect_field PK3 "$rec" cancelCleanupCount 1

  local -a cancelInputs=() cancelValues=() cancelTids=()
  load_list cancelInputs "$(field "$rec" cancelStepInputs)"
  load_list cancelValues "$(field "$rec" cancelStepValues)"
  load_list cancelTids "$(field "$rec" cancelStepTids)"

  if [ "${#cancelInputs[@]}" -ne 1 ]; then
    fail "PK3 Then: cancelStepInputs has length ${#cancelInputs[@]}, expected exactly one input (10)" \
      "cancelStepInputs=$(field "$rec" cancelStepInputs)" "record=[$rec]"
  fi
  if [ "$((10#${cancelInputs[0]}))" -ne 10 ]; then
    fail "PK3 Then: cancelStepInputs=[$(field "$rec" cancelStepInputs)], expected exactly input 10" \
      "record=[$rec]"
  fi
  if [ "${#cancelValues[@]}" -ne 1 ]; then
    fail "PK3 Then: cancelStepValues has length ${#cancelValues[@]}, expected exactly one value for input 10" \
      "cancelStepValues=$(field "$rec" cancelStepValues)" "record=[$rec]"
  fi
  if [ "$((10#${cancelValues[0]}))" -ne "$((10#${cancelInputs[0]} * 100 + 1))" ]; then
    fail "PK3 Then: cancelStepValues[0]=${cancelValues[0]} for input ${cancelInputs[0]}, expected $((10#${cancelInputs[0]} * 100 + 1))" \
      "record=[$rec]"
  fi
  if [ "${#cancelTids[@]}" -ne 1 ]; then
    fail "PK3 Then: cancelStepTids has length ${#cancelTids[@]}, expected exactly one tid" \
      "cancelStepTids=$(field "$rec" cancelStepTids)" "record=[$rec]"
  fi
  if [ "${cancelTids[0]}" != "$ownerTid" ]; then
    fail "PK3 Then: cancelStepTids[0]=${cancelTids[0]} is not ownerTid=${ownerTid}" \
      "cancelStepTids=$(field "$rec" cancelStepTids)" "record=[$rec]"
  fi

  check_error_ticket PK3 "$rec" cancelInFlightTicket "$(field "$rec" cancelInFlightTicket)" \
    cancelInFlightTicketKind cancelInFlightTicketAgain cancelInFlightTicketSame
  check_error_ticket PK3 "$rec" cancelPendingTicket "$(field "$rec" cancelPendingTicket)" \
    cancelPendingTicketKind cancelPendingTicketAgain cancelPendingTicketSame
  check_error_ticket PK3 "$rec" cancelSecondPendingTicket "$(field "$rec" cancelSecondPendingTicket)" \
    cancelSecondPendingTicketKind '' ''

  local exitText exitAgain
  exitText="$(field "$rec" cancelExit)"
  exitAgain="$(field "$rec" cancelExitAgain)"
  check_cancelled_exit PK3 "$rec" cancelExit "$exitText"
  if [ "$exitAgain" != "$exitText" ]; then
    fail "PK3 Then: cancelExitAgain=${exitAgain}, expected ${exitText} (same exit observed twice)" \
      "record=[$rec]"
  fi
  expect_field PK3 "$rec" cancelExitSame yes

  printf 'PK3 Then holds — ownerTid=%s closeOfferTid=%s cancelOfferTid=%s closeStepInputs=%s closeStepValues=%s closeTicketValues=%s closeExit=%s cancelStepInputs=%s cancelStepValues=%s cancelStopObserved=%s cancelCleanupCount=%s cancelInFlightTicket=%s cancelExit=%s\n' \
    "$ownerTid" "$closeOfferTid" "$cancelOfferTid" \
    "$(field "$rec" closeStepInputs)" "$(field "$rec" closeStepValues)" "$(field "$rec" closeTicketValues)" \
    "$(field "$rec" closeExit)" "$(field "$rec" cancelStepInputs)" "$(field "$rec" cancelStepValues)" \
    "$(field "$rec" cancelStopObserved)" "$(field "$rec" cancelCleanupCount)" \
    "$(field "$rec" cancelInFlightTicket)" "$exitText"
}

check_pk2() {
  local rec
  rec="$(record_of PK2)"
  local key
  for key in capacity ownerTid worker1CarrierTid foreignExecCarrierTid stepCount \
    maxConcurrentSteps stepInputs stepValues stepKinds stepTids stepTexts \
    ticket1 ticket2 ticketsMatch read1Kind read1Len read1Tid read1Text read1Match \
    read2Kind read2Len read2Tid read2Text read2Match \
    secondReadKind secondReadDetail secondReadTid secondReadIsBusy secondReadOwnerTid \
    foreignWorkerKind foreignWorkerDetail foreignWorkerTid foreignWorkerOwnerRefusal \
    foreignWorkerCarrierMatch foreignExecKind foreignExecDetail foreignExecTid \
    foreignExecOwnerRefusal foreignExecCarrierMatch \
    unboundAttachKind unboundAttachNamesAttach forgedAttachKind forgedAttachNamesAttach \
    foreignAttachKind foreignAttachNamesAttach doubleAttachKind doubleAttachNamesAttach \
    pinnedAttachLane pinnedStepInputs pinnedStepValues pinnedStepTids \
    pinnedResumeTid pinnedTicket1 pinnedTicket2 pinnedAttachExit exit; do
    require_field PK2 "$rec" "$key"
  done

  require_count PK2 "$rec" capacity
  require_count PK2 "$rec" stepCount
  require_count PK2 "$rec" maxConcurrentSteps
  require_nat_field PK2 "$rec" ownerTid
  require_nat_field PK2 "$rec" worker1CarrierTid
  require_nat_field PK2 "$rec" foreignExecCarrierTid
  require_nat_field PK2 "$rec" ticket1
  require_nat_field PK2 "$rec" ticket2
  require_nat_field PK2 "$rec" read1Len
  require_nat_field PK2 "$rec" read2Len
  require_nat_field PK2 "$rec" read1Tid
  require_nat_field PK2 "$rec" read2Tid
  require_nat_field PK2 "$rec" secondReadTid
  require_nat_field PK2 "$rec" foreignWorkerTid
  require_nat_field PK2 "$rec" foreignExecTid
  require_nat_field PK2 "$rec" pinnedResumeTid
  require_nat_field PK2 "$rec" pinnedTicket1
  require_nat_field PK2 "$rec" pinnedTicket2
  require_nat_list PK2 "$rec" stepInputs
  require_nat_list PK2 "$rec" stepValues
  require_nat_list PK2 "$rec" stepTids
  require_nat_list PK2 "$rec" pinnedStepInputs
  require_nat_list PK2 "$rec" pinnedStepValues
  require_nat_list PK2 "$rec" pinnedStepTids

  # Owner-lane loop and tickets.
  expect_field PK2 "$rec" capacity 2
  expect_field PK2 "$rec" stepCount 2
  expect_field PK2 "$rec" maxConcurrentSteps 1
  expect_field PK2 "$rec" stepKinds data,data
  expect_field PK2 "$rec" stepTexts pk2-first-read,pk2-next-read
  expect_field PK2 "$rec" ticketsMatch yes
  expect_field PK2 "$rec" read1Kind data
  expect_field PK2 "$rec" read1Len 14
  expect_field PK2 "$rec" read1Text pk2-first-read
  expect_field PK2 "$rec" read1Match yes
  expect_field PK2 "$rec" read2Kind data
  expect_field PK2 "$rec" read2Len 13
  expect_field PK2 "$rec" read2Text pk2-next-read
  expect_field PK2 "$rec" read2Match yes
  expect_field PK2 "$rec" exit closed

  local ownerTid worker1CarrierTid foreignExecCarrierTid
  ownerTid="$(field "$rec" ownerTid)"
  worker1CarrierTid="$(field "$rec" worker1CarrierTid)"
  foreignExecCarrierTid="$(field "$rec" foreignExecCarrierTid)"

  local -a inputs=() values=() tids=() texts=()
  load_list inputs "$(field "$rec" stepInputs)"
  load_list values "$(field "$rec" stepValues)"
  load_list tids "$(field "$rec" stepTids)"
  local rawTexts
  rawTexts="$(field "$rec" stepTexts)"
  if [ -n "$rawTexts" ]; then
    IFS=',' read -r -a texts <<<"$rawTexts"
  fi

  if [ "${#inputs[@]}" -ne 2 ]; then
    fail "PK2 Then: stepInputs has length ${#inputs[@]}, expected 2" "stepInputs=$(field "$rec" stepInputs)" \
      "record=[$rec]"
  fi
  if [ "${#values[@]}" -ne 2 ]; then
    fail "PK2 Then: stepValues has length ${#values[@]}, expected 2" "stepValues=$(field "$rec" stepValues)" \
      "record=[$rec]"
  fi
  if [ "${#tids[@]}" -ne 2 ]; then
    fail "PK2 Then: stepTids has length ${#tids[@]}, expected 2" "stepTids=$(field "$rec" stepTids)" \
      "record=[$rec]"
  fi
  if [ "${#texts[@]}" -ne 2 ]; then
    fail "PK2 Then: stepTexts has length ${#texts[@]}, expected 2" "stepTexts=$(field "$rec" stepTexts)" \
      "record=[$rec]"
  fi

  local i inp val tid text textLen
  for i in 0 1; do
    inp="${inputs[$i]}"
    val="${values[$i]}"
    tid="${tids[$i]}"
    text="${texts[$i]}"
    if [ "$((10#$inp))" -ne "$((i + 1))" ]; then
      fail "PK2 Then: stepInputs[${i}]=${inp}, expected $((i + 1))" \
        "stepInputs=$(field "$rec" stepInputs)" "record=[$rec]"
    fi
    if [ "$tid" != "$ownerTid" ]; then
      fail "PK2 Then: stepTids[${i}]=${tid} is not ownerTid=${ownerTid}; the loop step must run on the owner lane" \
        "stepTids=$(field "$rec" stepTids)" "record=[$rec]"
    fi
    textLen="${#text}"
    if [ "$((10#$val))" -ne "$textLen" ]; then
      fail "PK2 Then: stepValues[${i}]=${val} does not equal the byte length ${textLen} of stepTexts[${i}]=${text}" \
        "stepValues=$(field "$rec" stepValues)" "stepTexts=$(field "$rec" stepTexts)" "record=[$rec]"
    fi
  done

  local expectedValue
  if [ "${values[0]}" != "14" ] || [ "${values[1]}" != "13" ]; then
    fail "PK2 Then: parsed stepValues is ${values[0]},${values[1]}, expected 14,13" \
      "stepValues=$(field "$rec" stepValues)" "record=[$rec]"
  fi
  if [ "${texts[0]}" != "pk2-first-read" ] || [ "${texts[1]}" != "pk2-next-read" ]; then
    fail "PK2 Then: parsed stepTexts is ${texts[0]},${texts[1]}, expected pk2-first-read,pk2-next-read" \
      "stepTexts=$(field "$rec" stepTexts)" "record=[$rec]"
  fi

  local ticket1 ticket2 read1Len read2Len
  ticket1="$(field "$rec" ticket1)"
  ticket2="$(field "$rec" ticket2)"
  read1Len="$(field "$rec" read1Len)"
  read2Len="$(field "$rec" read2Len)"
  if [ "$ticket1" != "$read1Len" ]; then
    fail "PK2 Then: ticket1=${ticket1} does not equal read1Len=${read1Len}" "record=[$rec]"
  fi
  if [ "$ticket2" != "$read2Len" ]; then
    fail "PK2 Then: ticket2=${ticket2} does not equal read2Len=${read2Len}" "record=[$rec]"
  fi
  if [ "$(field "$rec" read1Tid)" != "$ownerTid" ]; then
    fail "PK2 Then: read1Tid=$(field "$rec" read1Tid) is not ownerTid=${ownerTid}" "record=[$rec]"
  fi
  if [ "$(field "$rec" read2Tid)" != "$ownerTid" ]; then
    fail "PK2 Then: read2Tid=$(field "$rec" read2Tid) is not ownerTid=${ownerTid}" "record=[$rec]"
  fi

  # One read at a time on the owning lane.
  expect_field PK2 "$rec" secondReadKind busy
  expect_field PK2 "$rec" secondReadDetail busy
  expect_field PK2 "$rec" secondReadIsBusy yes
  expect_field PK2 "$rec" secondReadOwnerTid yes
  if [ "$(field "$rec" secondReadTid)" != "$ownerTid" ]; then
    fail "PK2 Then: secondReadTid=$(field "$rec" secondReadTid) is not ownerTid=${ownerTid}; the concurrent read must fire on the owner lane" \
      "record=[$rec]"
  fi

  # Captured-route owner checks on PinnedClient.
  local owner_refusal="PinnedClient.recv?: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane"
  expect_field PK2 "$rec" foreignWorkerKind io
  expect_field PK2 "$rec" foreignWorkerDetail "$owner_refusal"
  expect_field PK2 "$rec" foreignWorkerOwnerRefusal yes
  expect_field PK2 "$rec" foreignWorkerCarrierMatch yes
  if [ "$(field "$rec" foreignWorkerTid)" != "$worker1CarrierTid" ]; then
    fail "PK2 Then: foreignWorkerTid=$(field "$rec" foreignWorkerTid) is not worker1CarrierTid=${worker1CarrierTid}" \
      "record=[$rec]"
  fi
  if [ "$worker1CarrierTid" = "$ownerTid" ]; then
    fail "PK2 Then: worker1CarrierTid=${worker1CarrierTid} equals ownerTid=${ownerTid}; the foreign worker actor must be on worker 1" \
      "record=[$rec]"
  fi
  expect_field PK2 "$rec" foreignExecKind io
  expect_field PK2 "$rec" foreignExecDetail "$owner_refusal"
  expect_field PK2 "$rec" foreignExecOwnerRefusal yes
  expect_field PK2 "$rec" foreignExecCarrierMatch yes
  if [ "$(field "$rec" foreignExecTid)" != "$foreignExecCarrierTid" ]; then
    fail "PK2 Then: foreignExecTid=$(field "$rec" foreignExecTid) is not foreignExecCarrierTid=${foreignExecCarrierTid}" \
      "record=[$rec]"
  fi

  # Task-entry ParkedLane.attach refusals.
  expect_field PK2 "$rec" unboundAttachKind userError
  expect_field PK2 "$rec" unboundAttachNamesAttach yes
  expect_field PK2 "$rec" forgedAttachKind userError
  expect_field PK2 "$rec" forgedAttachNamesAttach yes
  expect_field PK2 "$rec" foreignAttachKind userError
  expect_field PK2 "$rec" foreignAttachNamesAttach yes
  expect_field PK2 "$rec" doubleAttachKind userError
  expect_field PK2 "$rec" doubleAttachNamesAttach yes

  # Pinned.attachLane owner-success and off-lane-sub-completion return phase.
  expect_field PK2 "$rec" pinnedAttachLane ok
  expect_field PK2 "$rec" pinnedAttachExit done:77

  local -a pinnedInputs=() pinnedValues=() pinnedTids=()
  load_list pinnedInputs "$(field "$rec" pinnedStepInputs)"
  load_list pinnedValues "$(field "$rec" pinnedStepValues)"
  load_list pinnedTids "$(field "$rec" pinnedStepTids)"
  if [ "${#pinnedInputs[@]}" -ne 2 ]; then
    fail "PK2 Then: pinnedStepInputs has length ${#pinnedInputs[@]}, expected 2" \
      "pinnedStepInputs=$(field "$rec" pinnedStepInputs)" "record=[$rec]"
  fi
  if [ "${#pinnedValues[@]}" -ne 2 ]; then
    fail "PK2 Then: pinnedStepValues has length ${#pinnedValues[@]}, expected 2" \
      "pinnedStepValues=$(field "$rec" pinnedStepValues)" "record=[$rec]"
  fi
  if [ "${#pinnedTids[@]}" -ne 2 ]; then
    fail "PK2 Then: pinnedStepTids has length ${#pinnedTids[@]}, expected 2" \
      "pinnedStepTids=$(field "$rec" pinnedStepTids)" "record=[$rec]"
  fi

  local pi expectedPinnedValue
  for pi in 0 1; do
    if [ "$((10#${pinnedInputs[$pi]}))" -ne "$((pi + 1))" ]; then
      fail "PK2 Then: pinnedStepInputs[${pi}]=${pinnedInputs[$pi]}, expected $((pi + 1))" \
        "pinnedStepInputs=$(field "$rec" pinnedStepInputs)" "record=[$rec]"
    fi
    expectedPinnedValue="$((10#${pinnedInputs[$pi]} * 10 + 1))"
    if [ "$((10#${pinnedValues[$pi]}))" -ne "$expectedPinnedValue" ]; then
      fail "PK2 Then: pinnedStepValues[${pi}]=${pinnedValues[$pi]} for input ${pinnedInputs[$pi]}, expected ${expectedPinnedValue} (input * 10 + 1)" \
        "pinnedStepInputs=$(field "$rec" pinnedStepInputs)" \
        "pinnedStepValues=$(field "$rec" pinnedStepValues)" "record=[$rec]"
    fi
    if [ "${pinnedTids[$pi]}" != "$ownerTid" ]; then
      fail "PK2 Then: pinnedStepTids[${pi}]=${pinnedTids[$pi]} is not ownerTid=${ownerTid}; both pinned step entries must run on the connection owner lane" \
        "pinnedStepTids=$(field "$rec" pinnedStepTids)" "record=[$rec]"
    fi
  done
  if [ "$((10#${pinnedValues[0]}))" -ne 11 ] || [ "$((10#${pinnedValues[1]}))" -ne 21 ]; then
    fail "PK2 Then: parsed pinnedStepValues is ${pinnedValues[0]},${pinnedValues[1]}, expected 11,21" \
      "pinnedStepValues=$(field "$rec" pinnedStepValues)" "record=[$rec]"
  fi

  local pinnedResumeTid pinnedTicket1 pinnedTicket2
  pinnedResumeTid="$(field "$rec" pinnedResumeTid)"
  pinnedTicket1="$(field "$rec" pinnedTicket1)"
  pinnedTicket2="$(field "$rec" pinnedTicket2)"
  if [ "$pinnedResumeTid" != "$worker1CarrierTid" ]; then
    fail "PK2 Then: pinnedResumeTid=${pinnedResumeTid} is not worker1CarrierTid=${worker1CarrierTid}; the first step's post-await continuation must run on the resolver worker's lane" \
      "record=[$rec]"
  fi
  if [ "$pinnedResumeTid" = "$ownerTid" ]; then
    fail "PK2 Then: pinnedResumeTid=${pinnedResumeTid} equals ownerTid=${ownerTid}; the post-await resume must be distinct from the owner lane" \
      "record=[$rec]"
  fi
  if [ "$pinnedTicket1" != "11" ]; then
    fail "PK2 Then: pinnedTicket1=${pinnedTicket1}, expected 11" "record=[$rec]"
  fi
  if [ "$pinnedTicket2" != "21" ]; then
    fail "PK2 Then: pinnedTicket2=${pinnedTicket2}, expected 21" "record=[$rec]"
  fi
  if [ "$pinnedTicket1" != "${pinnedValues[0]}" ]; then
    fail "PK2 Then: pinnedTicket1=${pinnedTicket1} does not equal the pinned step value for input 1 (${pinnedValues[0]})" \
      "pinnedStepValues=$(field "$rec" pinnedStepValues)" "record=[$rec]"
  fi
  if [ "$pinnedTicket2" != "${pinnedValues[1]}" ]; then
    fail "PK2 Then: pinnedTicket2=${pinnedTicket2} does not equal the pinned step value for input 2 (${pinnedValues[1]})" \
      "pinnedStepValues=$(field "$rec" pinnedStepValues)" "record=[$rec]"
  fi

  printf 'PK2 Then holds — ownerTid=%s worker1CarrierTid=%s foreignExecCarrierTid=%s stepInputs=%s stepValues=%s stepTexts=%s ticket1=%s ticket2=%s secondReadKind=%s foreignWorkerKind=%s foreignExecKind=%s pinnedAttachLane=%s pinnedStepInputs=%s pinnedStepValues=%s pinnedStepTids=%s pinnedResumeTid=%s pinnedTicket1=%s pinnedTicket2=%s pinnedAttachExit=%s exit=%s\n' \
    "$ownerTid" "$worker1CarrierTid" "$foreignExecCarrierTid" \
    "$(field "$rec" stepInputs)" "$(field "$rec" stepValues)" "$(field "$rec" stepTexts)" \
    "$ticket1" "$ticket2" "$(field "$rec" secondReadKind)" "$(field "$rec" foreignWorkerKind)" \
    "$(field "$rec" foreignExecKind)" "$(field "$rec" pinnedAttachLane)" \
    "$(field "$rec" pinnedStepInputs)" "$(field "$rec" pinnedStepValues)" \
    "$(field "$rec" pinnedStepTids)" "$pinnedResumeTid" "$pinnedTicket1" "$pinnedTicket2" \
    "$(field "$rec" pinnedAttachExit)" "$(field "$rec" exit)"
}

check_pk4() {
  local rec
  rec="$(record_of PK4)"
  local key
  for key in capacity ownerTid stepCount stepInputs stepTids \
    ticket1 ticket1Kind ticket1Again ticket1Same \
    ticket2 ticket2Kind ticket2Again ticket2Same \
    ticket3 ticket3Kind ticket3Again ticket3Same \
    postFailureOffer exit exitAgain exitSame; do
    require_field PK4 "$rec" "$key"
  done

  require_count PK4 "$rec" capacity
  require_count PK4 "$rec" stepCount
  require_nat_field PK4 "$rec" ownerTid
  require_nat_list PK4 "$rec" stepInputs
  require_nat_list PK4 "$rec" stepTids

  expect_field PK4 "$rec" capacity 2
  expect_field PK4 "$rec" stepCount 1
  expect_field PK4 "$rec" postFailureOffer closed
  expect_field PK4 "$rec" exitSame yes

  local ownerTid
  ownerTid="$(field "$rec" ownerTid)"
  local -a inputs=() tids=()
  load_list inputs "$(field "$rec" stepInputs)"
  load_list tids "$(field "$rec" stepTids)"
  if [ "${#inputs[@]}" -ne 1 ]; then
    fail "PK4 Then: stepInputs has length ${#inputs[@]}, expected exactly 1" \
      "stepInputs=$(field "$rec" stepInputs)" "record=[$rec]"
  fi
  if [ "$((10#${inputs[0]}))" -ne 1 ]; then
    fail "PK4 Then: stepInputs=[$(field "$rec" stepInputs)], expected exactly input 1" "record=[$rec]"
  fi
  if [ "${#tids[@]}" -ne 1 ]; then
    fail "PK4 Then: stepTids has length ${#tids[@]}, expected exactly 1" \
      "stepTids=$(field "$rec" stepTids)" "record=[$rec]"
  fi
  if [ "${tids[0]}" != "$ownerTid" ]; then
    fail "PK4 Then: stepTids[0]=${tids[0]} is not ownerTid=${ownerTid}; only the failing item ran, on the owner lane" \
      "stepTids=$(field "$rec" stepTids)" "record=[$rec]"
  fi

  local reason='pk4-step-failure'
  local t1 t1a t2 t2a t3 t3a
  t1="$(field "$rec" ticket1)"
  t1a="$(field "$rec" ticket1Again)"
  t2="$(field "$rec" ticket2)"
  t2a="$(field "$rec" ticket2Again)"
  t3="$(field "$rec" ticket3)"
  t3a="$(field "$rec" ticket3Again)"

  # Failing item's ticket returns the step's own error, once.
  expect_field PK4 "$rec" ticket1 "error:${reason}"
  expect_field PK4 "$rec" ticket1Kind userError
  if [ "$t1a" != "$t1" ]; then
    fail "PK4 Then: ticket1Again=${t1a}, expected ${t1} (repeat await of the failing ticket)" "record=[$rec]"
  fi
  expect_field PK4 "$rec" ticket1Same yes

  # Queued accepted tickets settle once with a typed failed-before-item error.
  local label value again kind_key same_key
  for label in ticket2 ticket3; do
    if [ "$label" = ticket2 ]; then
      value="$t2"
      again="$t2a"
    else
      value="$t3"
      again="$t3a"
    fi
    case "$value" in
      error:*) ;;
      *)
        fail "PK4 Then: ${label}=${value}, expected an error:<text> settlement" "record=[$rec]"
        ;;
    esac
    case "$value" in
      *"${reason}"*) ;;
      *)
        fail "PK4 Then: ${label}=${value} does not carry the step failure cause '${reason}'" "record=[$rec]"
        ;;
    esac
    kind_key="${label}Kind"
    same_key="${label}Same"
    expect_field PK4 "$rec" "$kind_key" userError
    if [ "$again" != "$value" ]; then
      fail "PK4 Then: ${label}Again=${again}, expected ${value} (repeat await of the queued ticket)" \
        "record=[$rec]"
    fi
    expect_field PK4 "$rec" "$same_key" yes
  done

  # Typed lane exit.
  local exitText exitAgain
  exitText="$(field "$rec" exit)"
  exitAgain="$(field "$rec" exitAgain)"
  expect_field PK4 "$rec" exit "failed:${reason}"
  if [ "$exitAgain" != "$exitText" ]; then
    fail "PK4 Then: exitAgain=${exitAgain}, expected ${exitText} (same failed exit observed twice)" \
      "record=[$rec]"
  fi

  printf 'PK4 Then holds — ownerTid=%s stepCount=%s stepInputs=%s stepTids=%s ticket1=%s ticket1Kind=%s ticket2=%s ticket3=%s postFailureOffer=%s exit=%s\n' \
    "$ownerTid" "$(field "$rec" stepCount)" "$(field "$rec" stepInputs)" "$(field "$rec" stepTids)" \
    "$t1" "$(field "$rec" ticket1Kind)" "$t2" "$t3" "$(field "$rec" postFailureOffer)" "$exitText"
}

if [ "$#" -ne 1 ]; then
  setup_error "usage: bash tests/parked-lane-contract.sh PK1|PK2|PK3|PK4 (exactly one scenario selector)"
fi

scenario="$1"
case "$scenario" in
  PK1)
    run_case PK1
    check_pk1
    ;;
  PK2)
    run_case PK2
    check_pk2
    ;;
  PK3)
    run_case PK3
    check_pk3
    ;;
  PK4)
    run_case PK4
    check_pk4
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select PK1, PK2, PK3 or PK4"
    ;;
esac

exit 0

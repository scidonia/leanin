#!/usr/bin/env bash
#
# The public parked-lane attach contract: repeated park, execute, return, re-arm and typed exit on one lane
# (PK1), and close drain, cancellation typed exit and exactly-once ticket settlement (PK3). See
# tests/parked-lane-contract.md.
#
# Select one scenario, from the repository root, after building the controls executable once:
#
#   nix develop -c lake build controls
#   nix develop -c bash tests/parked-lane-contract.sh PK1
#   nix develop -c bash tests/parked-lane-contract.sh PK3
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

if [ "$#" -ne 1 ]; then
  setup_error "usage: bash tests/parked-lane-contract.sh PK1|PK3 (exactly one scenario selector)"
fi

scenario="$1"
case "$scenario" in
  PK1)
    run_case PK1
    check_pk1
    ;;
  PK3)
    run_case PK3
    check_pk3
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select PK1 or PK3"
    ;;
esac

exit 0

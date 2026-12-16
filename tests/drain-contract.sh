#!/usr/bin/env bash
#
# Group-route drain contract: public report-returning pinned and shared group routes drain every accepted
# connection through its actual body terminal (including counted cleanup) and explicitly refuse later
# connections before the route returns (DC1-DC4). See tests/drain-contract.md.
#
# Select one scenario, from the repository root, after building the controls executable once:
#
#   nix develop -c lake build controls
#   nix develop -c bash tests/drain-contract.sh DC1
#   nix develop -c bash tests/drain-contract.sh DC2
#   nix develop -c bash tests/drain-contract.sh DC3
#   nix develop -c bash tests/drain-contract.sh DC4
#
# The shell drives `lake exe controls --drain-contract <scenario>`, which uses public group routes,
# deterministic in-process loopback and promise gates only, and prints the baseline header and one raw
# `record:draincontract|case=<scenario>|...` line; the shell owns every assertion about the record's fields.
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
  DC1 | DC2 | DC3 | DC4) ;;
  *)
    setup_error "usage: $0 DC1|DC2|DC3|DC4"
    ;;
esac

watchdog_seconds="${DRAIN_CONTRACT_WATCHDOG:-1800}"

# field <record> <key> — the record's single `key=` value, empty when absent. Callers validate the exact field
# list first, so an absent, repeated or malformed field is reported as setup rather than bound as a value.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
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

expect_field() {
  local case_name="$1" rec="$2" key="$3" expected="$4" got
  got="$(field "$rec" "$key")"
  if [ "$got" != "$expected" ]; then
    then_failed "${case_name} Then: ${key}=${got}, expected ${expected}" "record=[$rec]"
  fi
}

expect_allowed() {
  local case_name="$1" rec="$2" key="$3" first="$4" second="$5" got
  got="$(field "$rec" "$key")"
  if [ "$got" != "$first" ] && [ "$got" != "$second" ]; then
    then_failed "${case_name} Then: ${key}=${got}, expected ${first} or ${second}" "record=[$rec]"
  fi
}

expect_count_equal() {
  local case_name="$1" rec="$2" lhs="$3" rhs="$4" lv rv
  lv="$(field "$rec" "$lhs")"
  rv="$(field "$rec" "$rhs")"
  if [ "$((10#$lv))" -ne "$((10#$rv))" ]; then
    then_failed "${case_name} Then: ${lhs}=${lv} does not equal ${rhs}=${rv}" "record=[$rec]"
  fi
}

expected_fields() {
  case "$1" in
    DC1 | DC2)
      printf '%s\n' 'case bodyEntries bodyTerminals cleanupEntries cleanupCompletions entriesAfterRefused cleanupEntriesWhileBlocked cleanupCompletionsWhileBlocked routePendingBeforeCleanupRelease routeReturned servedClients client1Outcome client1Bytes client1Reply client2Outcome client2Bytes client2Reply refusedClients client3Outcome client3Bytes client4Outcome client4Bytes carriers outer outerText inner innerText kind accepted settled cancelRequested cancelFailures'
      ;;
    DC3 | DC4)
      printf '%s\n' 'case aEntries aTerminals aCleanupEntries aCleanupCompletions bEntries unexpectedEntries routePendingWhileParked routeReturned bClosedBeforeC clientAOutcome clientABytes clientAReply clientBOutcome clientBBytes clientCOutcome clientCBytes refusedClients carriers outer outerText inner innerText kind accepted settled cancelRequested cancelFailures'
      ;;
    *)
      setup_error "unknown scenario: $1"
      ;;
  esac
}

out=""

run_case() {
  local case_name="$1" status=0 marker
  out="$(timeout "$watchdog_seconds" lake exe controls --drain-contract "$case_name" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${case_name}: the control did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$out]"
  fi
  marker="$(printf '%s\n' "$out" | grep "^draincontract|case=${case_name}|setupError=" | tail -n 1 || true)"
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
  total="$(printf '%s\n' "$out" | grep -c '^record:draincontract' || true)"
  mapfile -t records < <(printf '%s\n' "$out" | grep '^record:draincontract|' || true)
  if [ "$total" -ne 1 ] || [ "${#records[@]}" -ne 1 ]; then
    setup_error "${case_name}: expected exactly one well-formed record:draincontract| record, saw ${total} marker lines and ${#records[@]} pipe-delimited records" \
      "output=[$out]"
  fi
  local rec="${records[0]}"
  if [ "${rec%%|*}" != "record:draincontract" ]; then
    setup_error "${case_name}: the record does not begin record:draincontract|" "record=[$rec]"
  fi
  if [ "$(field "$rec" case)" != "$case_name" ]; then
    setup_error "${case_name}: the record does not carry case=${case_name}" "record=[$rec]"
  fi
  local actual expected f
  actual="$(record_fields "${rec#record:draincontract|}")"
  expected="$(expected_fields "$case_name")"
  if [ "$actual" != "$expected" ]; then
    setup_error "${case_name}: the record's fields are [${actual}], not [${expected}]" "record=[$rec]"
  fi
  for f in $expected; do
    if [ -z "$(field "$rec" "$f")" ]; then
      setup_error "${case_name}: the record's field ${f} is empty" "record=[$rec]"
    fi
  done
  printf '%s\n' "$rec"
}

check_finite() {
  local case_name="$1" req1="$2" req2="$3" rec="$4" f
  for f in bodyEntries bodyTerminals cleanupEntries cleanupCompletions entriesAfterRefused \
    cleanupEntriesWhileBlocked cleanupCompletionsWhileBlocked servedClients client1Bytes client2Bytes \
    refusedClients client3Bytes client4Bytes carriers accepted settled cancelRequested cancelFailures; do
    require_count "$case_name" "$rec" "$f"
  done

  expect_field "$case_name" "$rec" bodyEntries 2
  expect_field "$case_name" "$rec" bodyTerminals 2
  expect_field "$case_name" "$rec" cleanupEntries 2
  expect_field "$case_name" "$rec" cleanupCompletions 2
  expect_field "$case_name" "$rec" entriesAfterRefused 2
  expect_field "$case_name" "$rec" cleanupEntriesWhileBlocked 2
  expect_field "$case_name" "$rec" cleanupCompletionsWhileBlocked 0
  expect_field "$case_name" "$rec" routePendingBeforeCleanupRelease yes
  expect_field "$case_name" "$rec" routeReturned yes
  expect_field "$case_name" "$rec" servedClients 2
  expect_field "$case_name" "$rec" client1Outcome reply
  expect_field "$case_name" "$rec" client1Reply "dc-reply:${req1}"
  expect_field "$case_name" "$rec" client2Outcome reply
  expect_field "$case_name" "$rec" client2Reply "dc-reply:${req2}"
  expect_field "$case_name" "$rec" refusedClients 2
  expect_allowed "$case_name" "$rec" client3Outcome connectRefused closedZero
  expect_field "$case_name" "$rec" client3Bytes 0
  expect_allowed "$case_name" "$rec" client4Outcome connectRefused closedZero
  expect_field "$case_name" "$rec" client4Bytes 0
  expect_field "$case_name" "$rec" carriers 2
  expect_field "$case_name" "$rec" outer returned
  expect_field "$case_name" "$rec" inner ok
  expect_field "$case_name" "$rec" kind closed
  expect_field "$case_name" "$rec" accepted 2
  expect_field "$case_name" "$rec" settled 2
  expect_field "$case_name" "$rec" cancelRequested 0
  expect_field "$case_name" "$rec" cancelFailures 0

  # Relational bindings between named counts: refused clients started no body, the four clients partition
  # into served plus refused, and the report counts the accepted bodies and their one-each settlements.
  expect_count_equal "$case_name" "$rec" entriesAfterRefused bodyEntries
  expect_count_equal "$case_name" "$rec" bodyTerminals bodyEntries
  expect_count_equal "$case_name" "$rec" cleanupEntries cleanupEntriesWhileBlocked
  expect_count_equal "$case_name" "$rec" cleanupCompletions cleanupEntries
  expect_count_equal "$case_name" "$rec" accepted bodyEntries
  expect_count_equal "$case_name" "$rec" settled accepted

  local partition
  partition="$((10#$(field "$rec" servedClients) + 10#$(field "$rec" refusedClients)))"
  if [ "$partition" -ne 4 ]; then
    then_failed "${case_name} Then: servedClients+refusedClients=${partition}, expected the four-client partition of 4" \
      "record=[$rec]"
  fi

  printf '%s Then holds — bodyEntries=%s bodyTerminals=%s cleanupEntries=%s cleanupCompletions=%s refusedClients=%s client3Outcome=%s client4Outcome=%s routePendingBeforeCleanupRelease=%s routeReturned=%s kind=%s accepted=%s settled=%s cancelRequested=%s cancelFailures=%s\n' \
    "$case_name" "$(field "$rec" bodyEntries)" "$(field "$rec" bodyTerminals)" \
    "$(field "$rec" cleanupEntries)" "$(field "$rec" cleanupCompletions)" \
    "$(field "$rec" refusedClients)" "$(field "$rec" client3Outcome)" \
    "$(field "$rec" client4Outcome)" "$(field "$rec" routePendingBeforeCleanupRelease)" \
    "$(field "$rec" routeReturned)" "$(field "$rec" kind)" \
    "$(field "$rec" accepted)" "$(field "$rec" settled)" \
    "$(field "$rec" cancelRequested)" "$(field "$rec" cancelFailures)"
}

check_DC1() {
  check_finite DC1 dc1-request-one dc1-request-two "$1"
}

check_DC2() {
  check_finite DC2 dc2-request-one dc2-request-two "$1"
}

check_unbounded() {
  local case_name="$1" reqA="$2" rec="$3" f
  for f in aEntries aTerminals aCleanupEntries aCleanupCompletions bEntries unexpectedEntries \
    clientABytes clientBBytes clientCBytes refusedClients carriers accepted settled cancelRequested cancelFailures; do
    require_count "$case_name" "$rec" "$f"
  done

  expect_field "$case_name" "$rec" aEntries 1
  expect_field "$case_name" "$rec" aTerminals 1
  expect_field "$case_name" "$rec" aCleanupEntries 1
  expect_field "$case_name" "$rec" aCleanupCompletions 1
  expect_field "$case_name" "$rec" bEntries 1
  expect_field "$case_name" "$rec" unexpectedEntries 0
  expect_field "$case_name" "$rec" routePendingWhileParked yes
  expect_field "$case_name" "$rec" routeReturned yes
  expect_field "$case_name" "$rec" bClosedBeforeC yes
  expect_field "$case_name" "$rec" clientAOutcome reply
  expect_field "$case_name" "$rec" clientAReply "dc-reply:${reqA}"
  expect_field "$case_name" "$rec" clientBOutcome closedZero
  expect_field "$case_name" "$rec" clientBBytes 0
  expect_allowed "$case_name" "$rec" clientCOutcome connectRefused closedZero
  expect_field "$case_name" "$rec" clientCBytes 0
  expect_field "$case_name" "$rec" refusedClients 1
  expect_field "$case_name" "$rec" carriers 2
  expect_field "$case_name" "$rec" outer returned
  expect_field "$case_name" "$rec" inner error
  expect_field "$case_name" "$rec" innerText drain-fail
  expect_field "$case_name" "$rec" kind closed
  expect_field "$case_name" "$rec" accepted 2
  expect_field "$case_name" "$rec" settled 2
  expect_field "$case_name" "$rec" cancelRequested 0
  expect_field "$case_name" "$rec" cancelFailures 0

  # Relational bindings between named counts: A's body terminal, cleanup and cleanup completion are one each;
  # the three clients partition into A's body, B's body and one explicitly refused connection with no body;
  # the report counts the accepted bodies and their one-each settlements.
  expect_count_equal "$case_name" "$rec" aTerminals aEntries
  expect_count_equal "$case_name" "$rec" aCleanupEntries aEntries
  expect_count_equal "$case_name" "$rec" aCleanupCompletions aCleanupEntries
  expect_count_equal "$case_name" "$rec" settled accepted

  local acceptedBodies partition
  acceptedBodies="$((10#$(field "$rec" aEntries) + 10#$(field "$rec" bEntries)))"
  if [ "$((10#$(field "$rec" accepted)))" -ne "$acceptedBodies" ]; then
    then_failed "${case_name} Then: accepted=$(field "$rec" accepted) does not equal aEntries+bEntries=${acceptedBodies}" \
      "record=[$rec]"
  fi
  partition="$((acceptedBodies + 10#$(field "$rec" unexpectedEntries) + 10#$(field "$rec" refusedClients)))"
  if [ "$partition" -ne 3 ]; then
    then_failed "${case_name} Then: aEntries+bEntries+unexpectedEntries+refusedClients=${partition}, expected the three-client partition of 3" \
      "record=[$rec]"
  fi

  printf '%s Then holds — aEntries=%s aTerminals=%s aCleanupEntries=%s aCleanupCompletions=%s bEntries=%s unexpectedEntries=%s refusedClients=%s routePendingWhileParked=%s routeReturned=%s kind=%s accepted=%s settled=%s cancelRequested=%s cancelFailures=%s\n' \
    "$case_name" "$(field "$rec" aEntries)" "$(field "$rec" aTerminals)" \
    "$(field "$rec" aCleanupEntries)" "$(field "$rec" aCleanupCompletions)" \
    "$(field "$rec" bEntries)" "$(field "$rec" unexpectedEntries)" \
    "$(field "$rec" refusedClients)" "$(field "$rec" routePendingWhileParked)" \
    "$(field "$rec" routeReturned)" "$(field "$rec" kind)" \
    "$(field "$rec" accepted)" "$(field "$rec" settled)" \
    "$(field "$rec" cancelRequested)" "$(field "$rec" cancelFailures)"
}

check_DC3() {
  check_unbounded DC3 dc3-request-a "$1"
}

check_DC4() {
  check_unbounded DC4 dc4-request-a "$1"
}

run_case "$scenario"
rec="$(record_of "$scenario")"
case "$scenario" in
  DC1) check_DC1 "$rec" ;;
  DC2) check_DC2 "$rec" ;;
  DC3) check_DC3 "$rec" ;;
  DC4) check_DC4 "$rec" ;;
esac
exit 0

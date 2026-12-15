#!/usr/bin/env bash
#
# Registry membership cancellation contract: the public `Registry.cancelAll` arm cancels every unsettled
# member of its snapshot exactly once, counts an already completed member as completed without requesting its
# cancellation, classifies a completion that races the arm however first-wins decides, composes inside a served
# pinned body with the route read at the calling step, returns clean empty counts, and follows membership at its
# locked linearization point without recursing into children registered after it. See
# tests/registry-cancel-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/registry-cancel-contract.sh RC1
#   nix develop -c bash tests/registry-cancel-contract.sh RC2
#   nix develop -c bash tests/registry-cancel-contract.sh RC3
#   nix develop -c bash tests/registry-cancel-contract.sh RC4
#   nix develop -c bash tests/registry-cancel-contract.sh RC5
#   nix develop -c bash tests/registry-cancel-contract.sh RC6
#
# The cleanup-count reader has its own self-test, which runs no control:
#   nix develop -c bash tests/registry-cancel-contract.sh PARSER
# It requires `cleanups=1,1,` for two members to be a setup condition — the trailing comma is a third, empty
# entry — and `1,1` to pass as one reading per member.
#
# No argument selects RC1. The shell drives `lake exe controls --registry-cancel <scenario>`, which runs the
# public Registry operations on the public task layer; it adds no test-only seam. Each scenario's observation
# is one `record:registrycancel|case=<scenario>|<key>=<value>|...` line printed last; the driver selects only
# lines with that exact prefix. A marker line — `registrycancel|case=<scenario>|stage=<name>`,
# `|failed=<text>` or `|setupError=<text>` — is progress or a setup failure, never a record; the `stage=`,
# `failed=` and `setupError=` filters are defence in depth. Each assertion is bound to a named field of the
# record, and a record, header, invocation or field that is absent or repeated is a setup condition (exit 2),
# never the scenario's own assertion.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold;
# 2 a setup condition before the assertion — the executable did not run or print its baseline header, a
# required record or field is absent or repeated, the invocation exceeded its external watchdog, or the
# selector is unknown. A watchdog expiry is reported as `setup timeout, last stage: <name>`: the control flushes
# a stage marker as it reaches each stage, and a process killed mid-await cannot print a partial final record,
# so only the last marker it flushed is available. A bounded wait is never a red and never a pass.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

# Seconds each invocation is allowed before it is bounded. Generous: it bounds a hang, it does not budget a
# run.
watchdog_seconds="${RC_WATCHDOG:-300}"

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

# field <key> <record> — the value of the record's `key=` field, empty when absent. Callers require the key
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

out=""

# last_stage <captured-output> — the name of the last stage marker the control flushed, from the exact
# `registrycancel|case=<scenario>|stage=<name>` line. A process stopped by the external watchdog cannot print
# a final record, so this marker is all that says how far it reached, and it asserts nothing.
last_stage() {
  local stage
  stage="$(printf '%s\n' "$1" \
    | sed -n 's/^registrycancel|case=[A-Za-z0-9][A-Za-z0-9]*|stage=\([A-Za-z][A-Za-z0-9]*\)$/\1/p' \
    | tail -n 1)"
  if [ -z "$stage" ]; then
    printf '(none flushed)'
  else
    printf '%s' "$stage"
  fi
}

# timeout_setup <scenario> <captured-output> — the external watchdog bounded the invocation. It is a setup
# condition, never the scenario's own assertion: no record was completed, so nothing about the scenario was
# observed. The last flushed stage marker is reported because no partial final record can exist.
timeout_setup() {
  local scenario="$1" output="$2" marker
  marker="$(last_stage "$output")"
  printf 'setup timeout, last stage: %s\n' "$marker" >&2
  printf '  %s: the control did not finish within %ss — a bounded wait, neither a red nor a pass\n' \
    "$scenario" "$watchdog_seconds" >&2
  exit 2
}

# marker_of <scenario> — the last progress or failure marker the control printed for the scenario. A
# `failed=` or `setupError=` marker means no record was completed, so the driver reports setup rather than
# asserting on an absent record; a `stage=` marker is only the report of how far the control reached.
marker_of() {
  local case_name="$1"
  printf '%s\n' "$out" \
    | grep "^registrycancel|case=${case_name}|" \
    | grep -e '|stage=' -e '|failed=' -e '|setupError=' \
    | tail -n 1 || true
}

# run_case <scenario> — run the public control for the scenario and keep its output. A nonzero exit, a
# failure marker, a missing baseline header or a watchdog expiry is setup: the record the Then asserts on was
# never produced. A bounded wait is never counted as a red or a pass.
run_case() {
  local scenario="$1" status=0 marker
  out="$(timeout "$watchdog_seconds" lake exe controls --registry-cancel "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    timeout_setup "$scenario" "$out"
  fi
  marker="$(marker_of "$scenario")"
  case "$marker" in
    *'|failed='* | *'|setupError='*)
      setup_error "$scenario: the control reported a failure marker before completing its record" \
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

# record_lines <case> — the scenario's observation record: the line whose exact prefix is
# `record:registrycancel|case=<case>|`. The flushed `stage=`, `failed=` and `setupError=` markers share the
# `registrycancel|case=` shape but are not records, so the marker fields are filtered as defence in depth: a
# marker line can never be bound as the scenario's record even if it carried the record prefix.
record_lines() {
  local case_name="$1"
  grep "^record:registrycancel|case=${case_name}|" <<<"$out" \
    | grep -v -e '|stage=' -e '|failed=' -e '|setupError='
}

# record_of <case> — the scenario's single record. More than one is a malformed record; none is a control
# that does not expose the scenario. Both are setup, never an assertion result.
record_of() {
  local case_name="$1" n
  n="$(record_lines "$case_name" | wc -l | tr -d '[:space:]')"
  if [ "$n" -ne 1 ]; then
    setup_error "${case_name}: expected exactly one record:registrycancel|case=${case_name}| line, saw ${n}" \
      "output=[$out]"
  fi
  record_lines "$case_name" | head -n 1
}

# split_list <value> — the comma-separated entries of a list field on their own lines, so an empty entry or
# a wrong count is visible to the caller instead of being silently dropped.
split_list() {
  printf '%s\n' "$1" | tr ',' '\n'
}

# expect_entries <scenario> <record> <key> <expected> <count> — the named field carries exactly <count>
# comma-separated entries, each equal to <expected>. A missing or extra entry is a malformed record (setup);
# a different entry is the scenario's own Then. The split is made by hand so a trailing empty entry is kept.
expect_entries() {
  local scenario="$1" rec="$2" key="$3" expected="$4" count="$5" value rest entry index
  local -a entries=()
  value="$(field "$rec" "$key")"
  if [ -n "$value" ]; then
    rest="$value"
    while :; do
      entries+=("${rest%%,*}")
      case "$rest" in
        *,*) rest="${rest#*,}" ;;
        *) break ;;
      esac
    done
  fi
  if [ "${#entries[@]}" != "$count" ]; then
    setup_error "${scenario}: ${key}=${value} carries ${#entries[@]} entries for ${count} members" \
      "record=[$rec]"
  fi
  for index in "${!entries[@]}"; do
    entry="${entries[index]}"
    if [ "$entry" != "$expected" ]; then
      fail "${scenario} Then: ${key}=${value} — entry ${index} is ${entry}, expected ${expected}" \
        "record=[$rec]"
    fi
  done
}

# expect_cleanup_once <scenario> <record> <key> <members> — the named field carries one cleanup counter per
# member, in spawn order: exactly `<members>` comma-separated entries, each a decimal count equal to 1. A
# missing or repeated entry is a malformed record (setup); an entry that is not a decimal count is malformed
# too; an entry other than 1 is the scenario's own Then failing. A total that happened to equal the member
# count therefore cannot pass, because it cannot hide a member whose cleanup ran twice while a sibling's ran
# not at all, and the failure names the observed list.
#
# The split is made by hand rather than with `read -ra` or `mapfile`: both drop the empty field that follows a
# trailing delimiter, so `1,1,` would read as two entries and a two-member record with a stray trailing comma
# would pass. Every field the value names is kept, and an empty value is zero entries.
expect_cleanup_once() {
  local scenario="$1" rec="$2" key="$3" members="$4" value rest entry index
  local -a entries=()
  value="$(field "$rec" "$key")"
  if [ -n "$value" ]; then
    rest="$value"
    while :; do
      entries+=("${rest%%,*}")
      case "$rest" in
        *,*) rest="${rest#*,}" ;;
        *) break ;;
      esac
    done
  fi
  if [ "${#entries[@]}" != "$members" ]; then
    setup_error "${scenario}: ${key}=${value} carries ${#entries[@]} cleanup counts for ${members} members" \
      "record=[$rec]"
  fi
  for index in "${!entries[@]}"; do
    entry="${entries[index]}"
    case "$entry" in
      '' | *[!0-9]*)
        setup_error "${scenario}: ${key}=${value} entry ${index} is not a decimal cleanup count" \
          "record=[$rec]"
        ;;
    esac
    if [ "$entry" != "1" ]; then
      fail "${scenario} Then: ${key}=${value} — member ${index} ran its counted cleanup ${entry} time(s), expected exactly once" \
        "record=[$rec]"
    fi
  done
}

check_rc1() {
  local rec cancelled completed failure tokens outcomes cleanups sizeAfter drained
  rec="$(record_of RC1)"
  for key in cancelled completed failure tokens outcomes cleanups sizeAfter drained; do
    require_field RC1 "$rec" "$key"
  done
  cancelled="$(field "$rec" cancelled)"
  completed="$(field "$rec" completed)"
  failure="$(field "$rec" failure)"
  tokens="$(field "$rec" tokens)"
  outcomes="$(field "$rec" outcomes)"
  cleanups="$(field "$rec" cleanups)"
  sizeAfter="$(field "$rec" sizeAfter)"
  drained="$(field "$rec" drained)"
  require_count RC1 "$rec" cancelled
  require_count RC1 "$rec" completed
  require_count RC1 "$rec" sizeAfter
  expect_field RC1 "$rec" cancelled 3
  expect_field RC1 "$rec" completed 0
  expect_field RC1 "$rec" failure none
  expect_entries RC1 "$rec" tokens true 3
  expect_entries RC1 "$rec" outcomes v 3
  expect_cleanup_once RC1 "$rec" cleanups 3
  expect_field RC1 "$rec" sizeAfter 3
  expect_field RC1 "$rec" drained yes
  printf 'RC1 Then holds — cancelled=%s completed=%s failure=%s tokens=%s outcomes=%s cleanups=%s sizeAfter=%s drained=%s\n' \
    "$cancelled" "$completed" "$failure" "$tokens" "$outcomes" "$cleanups" "$sizeAfter" "$drained"
}

check_rc2() {
  local rec cancelled completed failure completedToken completedValue tokens outcomes cleanups
  rec="$(record_of RC2)"
  for key in cancelled completed failure completedToken completedValue tokens outcomes cleanups; do
    require_field RC2 "$rec" "$key"
  done
  cancelled="$(field "$rec" cancelled)"
  completed="$(field "$rec" completed)"
  failure="$(field "$rec" failure)"
  completedToken="$(field "$rec" completedToken)"
  completedValue="$(field "$rec" completedValue)"
  tokens="$(field "$rec" tokens)"
  outcomes="$(field "$rec" outcomes)"
  cleanups="$(field "$rec" cleanups)"
  require_count RC2 "$rec" cancelled
  require_count RC2 "$rec" completed
  require_count RC2 "$rec" completedValue
  expect_field RC2 "$rec" completed 1
  expect_field RC2 "$rec" cancelled 2
  # The completed member's token/kept value are the affirmative control's negative side: the same detector
  # below reports the two parked members' tokens as true and their outcomes as the cancellation value.
  expect_field RC2 "$rec" completedToken false
  expect_field RC2 "$rec" completedValue 30
  expect_entries RC2 "$rec" tokens true 2
  expect_entries RC2 "$rec" outcomes v 2
  printf 'RC2 Then holds — completed=%s cancelled=%s completedToken=%s completedValue=%s tokens=%s outcomes=%s failure=%s cleanups=%s\n' \
    "$completed" "$cancelled" "$completedToken" "$completedValue" "$tokens" "$outcomes" "$failure" "$cleanups"
}

check_rc3() {
  local rec bodySettled cleanups failure cancelled completed total
  rec="$(record_of RC3)"
  for key in bodySettled cleanups failure cancelled completed; do
    require_field RC3 "$rec" "$key"
  done
  bodySettled="$(field "$rec" bodySettled)"
  cleanups="$(field "$rec" cleanups)"
  failure="$(field "$rec" failure)"
  cancelled="$(field "$rec" cancelled)"
  completed="$(field "$rec" completed)"
  require_count RC3 "$rec" bodySettled
  require_count RC3 "$rec" cancelled
  require_count RC3 "$rec" completed
  expect_field RC3 "$rec" bodySettled 20
  expect_cleanup_once RC3 "$rec" cleanups 20
  expect_field RC3 "$rec" failure none
  # The individual classification fields are recorded for diagnosis only and never asserted: which side of
  # the probe-to-request window a member completes in is scheduling-dependent. Their sum is race-invariant:
  # every member of the twenty-member snapshot is counted exactly once.
  total=$((cancelled + completed))
  if [ "$total" -ne 20 ]; then
    fail "RC3 Then: cancelled + completed = ${cancelled} + ${completed} = ${total}, expected the 20-member snapshot membership" \
      "record=[$rec]"
  fi
  printf 'RC3 Then holds — bodySettled=%s cleanups=%s failure=%s cancelled=%s completed=%s (cancelled+completed=%s)\n' \
    "$bodySettled" "$cleanups" "$failure" "$cancelled" "$completed" "$total"
}

check_rc4() {
  local rec pinnedBodyCaller routeJoined cancelled completed failure outcomes
  rec="$(record_of RC4)"
  for key in pinnedBodyCaller routeJoined cancelled completed failure outcomes; do
    require_field RC4 "$rec" "$key"
  done
  pinnedBodyCaller="$(field "$rec" pinnedBodyCaller)"
  routeJoined="$(field "$rec" routeJoined)"
  cancelled="$(field "$rec" cancelled)"
  completed="$(field "$rec" completed)"
  failure="$(field "$rec" failure)"
  outcomes="$(field "$rec" outcomes)"
  require_count RC4 "$rec" cancelled
  require_count RC4 "$rec" completed
  expect_field RC4 "$rec" pinnedBodyCaller yes
  expect_field RC4 "$rec" routeJoined ok
  expect_field RC4 "$rec" cancelled 2
  expect_field RC4 "$rec" completed 0
  expect_field RC4 "$rec" failure none
  expect_entries RC4 "$rec" outcomes v 2
  printf 'RC4 Then holds — pinnedBodyCaller=%s routeJoined=%s cancelled=%s completed=%s failure=%s outcomes=%s\n' \
    "$pinnedBodyCaller" "$routeJoined" "$cancelled" "$completed" "$failure" "$outcomes"
}

check_rc5() {
  local rec cancelled completed failure sizeAfter drained controlCancelled
  rec="$(record_of RC5)"
  for key in cancelled completed failure sizeAfter drained controlCancelled; do
    require_field RC5 "$rec" "$key"
  done
  cancelled="$(field "$rec" cancelled)"
  completed="$(field "$rec" completed)"
  failure="$(field "$rec" failure)"
  sizeAfter="$(field "$rec" sizeAfter)"
  drained="$(field "$rec" drained)"
  controlCancelled="$(field "$rec" controlCancelled)"
  require_count RC5 "$rec" cancelled
  require_count RC5 "$rec" completed
  require_count RC5 "$rec" sizeAfter
  require_count RC5 "$rec" controlCancelled
  # The affirmative control runs before the absence it supports: the non-empty control registry reports its
  # own cancellation through the same arm and record path, so a zero is the empty registry's answer.
  expect_field RC5 "$rec" controlCancelled 1
  expect_field RC5 "$rec" cancelled 0
  expect_field RC5 "$rec" completed 0
  expect_field RC5 "$rec" failure none
  expect_field RC5 "$rec" sizeAfter 0
  expect_field RC5 "$rec" drained yes
  printf 'RC5 Then holds — cancelled=%s completed=%s failure=%s sizeAfter=%s drained=%s controlCancelled=%s\n' \
    "$cancelled" "$completed" "$failure" "$sizeAfter" "$drained" "$controlCancelled"
}

check_rc6() {
  local rec cancelled completed failure nestedBeforeToken nestedBeforeValue
  local nestedAfterToken nestedAfterValue otherRegistryToken otherRegistryOwnToken m3Cleanup
  rec="$(record_of RC6)"
  for key in cancelled completed failure nestedBeforeToken nestedBeforeValue nestedAfterToken \
    nestedAfterValue otherRegistryToken otherRegistryOwnToken m3Cleanup; do
    require_field RC6 "$rec" "$key"
  done
  cancelled="$(field "$rec" cancelled)"
  completed="$(field "$rec" completed)"
  failure="$(field "$rec" failure)"
  nestedBeforeToken="$(field "$rec" nestedBeforeToken)"
  nestedBeforeValue="$(field "$rec" nestedBeforeValue)"
  nestedAfterToken="$(field "$rec" nestedAfterToken)"
  nestedAfterValue="$(field "$rec" nestedAfterValue)"
  otherRegistryToken="$(field "$rec" otherRegistryToken)"
  otherRegistryOwnToken="$(field "$rec" otherRegistryOwnToken)"
  m3Cleanup="$(field "$rec" m3Cleanup)"
  require_count RC6 "$rec" cancelled
  require_count RC6 "$rec" completed
  require_count RC6 "$rec" m3Cleanup
  expect_field RC6 "$rec" cancelled 3
  expect_field RC6 "$rec" completed 0
  expect_field RC6 "$rec" failure none
  expect_field RC6 "$rec" nestedBeforeToken true
  expect_field RC6 "$rec" nestedBeforeValue v
  expect_field RC6 "$rec" nestedAfterToken false
  expect_field RC6 "$rec" nestedAfterValue own
  expect_field RC6 "$rec" otherRegistryToken false
  expect_field RC6 "$rec" otherRegistryOwnToken false
  printf 'RC6 Then holds — cancelled=%s completed=%s failure=%s nestedBeforeToken=%s nestedBeforeValue=%s nestedAfterToken=%s nestedAfterValue=%s otherRegistryToken=%s otherRegistryOwnToken=%s m3Cleanup=%s\n' \
    "$cancelled" "$completed" "$failure" "$nestedBeforeToken" "$nestedBeforeValue" \
    "$nestedAfterToken" "$nestedAfterValue" "$otherRegistryToken" "$otherRegistryOwnToken" "$m3Cleanup"
}

# parser_selftest — the cleanup-count reader's own regression, run without any control. A trailing comma is a
# third, empty entry, so `cleanups=1,1,` for two members must be a setup condition (2), not a two-member
# reading; `1,1` is the positive that passes. Each reading runs in a subshell because the helper reports by
# exiting.
parser_selftest() {
  local status
  (
    expect_cleanup_once PARSER 'record:registrycancel|case=PARSER|cleanups=1,1,' cleanups 2
  ) >/dev/null 2>&1
  status=$?
  if [ "$status" -ne 2 ]; then
    fail "PARSER Then: cleanups=1,1, for two members returned ${status}, expected the setup status 2 — the trailing empty entry was not counted" \
      "a trailing comma names a third, empty entry and cannot be a two-member reading"
  fi
  (
    expect_cleanup_once PARSER 'record:registrycancel|case=PARSER|cleanups=1,1' cleanups 2
  ) >/dev/null 2>&1
  status=$?
  if [ "$status" -ne 0 ]; then
    fail "PARSER Then: cleanups=1,1 for two members returned ${status}, expected 0 — the positive reading was rejected" \
      "one entry per member, each exactly 1"
  fi
  printf 'PARSER self-test holds — a trailing empty entry is setup, 1,1 is one reading per member\n'
}

scenario="${1:-RC1}"

case "$scenario" in
  RC1)
    run_case RC1
    check_rc1
    ;;
  RC2)
    run_case RC2
    check_rc2
    ;;
  RC3)
    run_case RC3
    check_rc3
    ;;
  RC4)
    run_case RC4
    check_rc4
    ;;
  RC5)
    run_case RC5
    check_rc5
    ;;
  RC6)
    run_case RC6
    check_rc6
    ;;
  PARSER)
    parser_selftest
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select RC1, RC2, RC3, RC4, RC5, RC6 or PARSER"
    ;;
esac

exit 0

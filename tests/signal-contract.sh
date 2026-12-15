#!/usr/bin/env bash
#
# Per-delivery signal watcher contract: the public `Runtime.Io.armSignalWatcher` / `SignalWatcher.await`
# pair resolves a parked watcher exactly once with the delivered signum, a signal delivered while no
# watcher is armed is not retroactively delivered to a later arm, N watchers armed for one signal on
# one carrier loop all observe the same delivery, the stop path retires a still-armed per-delivery
# watcher under drain-settlement ordering after a delivery resolves its own watcher and triggers the
# stop, the bounded-channel wrapper drops overflow with an observable counter while losing re-arm-gap
# raises uncounted, a foreign stopper processes a delivery raised before it begins before retiring the
# remaining armed watchers while retiring a never-raised watcher exactly once, and a watcher armed on
# the default-context fallback is delivered by the bounded default driver. See tests/signal-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/signal-contract.sh SG1
#   nix develop -c bash tests/signal-contract.sh SG2
#   nix develop -c bash tests/signal-contract.sh SG3
#   nix develop -c bash tests/signal-contract.sh SG4
#   nix develop -c bash tests/signal-contract.sh SG5
#   nix develop -c bash tests/signal-contract.sh SG6
#   nix develop -c bash tests/signal-contract.sh SG7
#
# No argument selects SG1. The shell drives `lake exe controls --signal <scenario>`, which arms and
# awaits the public per-delivery watcher on a carrier loop and has a dedicated in-process raiser thread
# send the signal through the public `npUvRaise` path; it adds no test-only seam. Each scenario's
# observation is one `record:signal|case=<scenario>|<key>=<value>|...` line printed last; the driver
# selects only lines with that exact prefix. A marker line — `signal|case=<scenario>|stage=<name>`,
# `|failed=<text>` or `|setupError=<text>` — is progress or a setup failure, never a record; the
# `stage=`, `failed=` and `setupError=` filters are defence in depth. Each assertion is bound to a named
# field of the record, and a record, header, invocation or field that is absent or repeated is a setup
# condition (exit 2), never the scenario's own assertion.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold;
# 2 a setup condition before the assertion — the executable did not run or print its baseline header, a
# required record or field is absent or repeated, the invocation exceeded its external watchdog, or the
# selector is unknown. A watchdog expiry is reported as `setup timeout, last stage: <name>`: the control
# flushes a stage marker as it reaches each stage, and a process killed mid-await cannot print a partial
# final record, so only the last marker it flushed is available. A bounded wait is never a red and never
# a pass.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

# Seconds each invocation is allowed before it is bounded. Generous: it bounds a hang, it does not budget
# a run.
watchdog_seconds="${SIG_WATCHDOG:-300}"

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
# `signal|case=<scenario>|stage=<name>` line. A process stopped by the external watchdog cannot print a
# final record, so this marker is all that says how far it reached, and it asserts nothing.
last_stage() {
  local stage
  stage="$(printf '%s\n' "$1" \
    | sed -n 's/^signal|case=[A-Za-z0-9][A-Za-z0-9]*|stage=\([A-Za-z][A-Za-z0-9]*\)$/\1/p' \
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
    | grep "^signal|case=${case_name}|" \
    | grep -e '|stage=' -e '|failed=' -e '|setupError=' \
    | tail -n 1 || true
}

# run_case <scenario> — run the public control for the scenario and keep its output. A nonzero exit, a
# failure marker, a missing baseline header or a watchdog expiry is setup: the record the Then asserts on was
# never produced. A bounded wait is never counted as a red or a pass.
run_case() {
  local scenario="$1" status=0 marker
  out="$(timeout "$watchdog_seconds" lake exe controls --signal "$scenario" 2>&1)" || status=$?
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
# `record:signal|case=<case>|`. The flushed `stage=`, `failed=` and `setupError=` markers share the
# `signal|case=` shape but are not records, so the marker fields are filtered as defence in depth: a
# marker line can never be bound as the scenario's record even if it carried the record prefix.
record_lines() {
  local case_name="$1"
  grep "^record:signal|case=${case_name}|" <<<"$out" \
    | grep -v -e '|stage=' -e '|failed=' -e '|setupError='
}

# record_of <case> — the scenario's single record. More than one is a malformed record; none is a control
# that does not expose the scenario. Both are setup, never an assertion result.
record_of() {
  local case_name="$1" n
  n="$(record_lines "$case_name" | wc -l | tr -d '[:space:]')"
  if [ "$n" -ne 1 ]; then
    setup_error "${case_name}: expected exactly one record:signal|case=${case_name}| line, saw ${n}" \
      "output=[$out]"
  fi
  record_lines "$case_name" | head -n 1
}

check_sg1() {
  local rec resolve resolutions parkedBefore
  rec="$(record_of SG1)"
  for key in resolve resolutions parkedBefore; do
    require_field SG1 "$rec" "$key"
  done
  resolve="$(field "$rec" resolve)"
  resolutions="$(field "$rec" resolutions)"
  parkedBefore="$(field "$rec" parkedBefore)"
  require_count SG1 "$rec" resolutions
  require_count SG1 "$rec" parkedBefore
  expect_field SG1 "$rec" resolve ok:28
  expect_field SG1 "$rec" resolutions 1
  expect_field SG1 "$rec" parkedBefore 1
  printf 'SG1 Then holds — resolve=%s resolutions=%s parkedBefore=%s\n' \
    "$resolve" "$resolutions" "$parkedBefore"
}

check_sg2() {
  local rec controlResolve gapResolutions finalResolve finalResolutions
  rec="$(record_of SG2)"
  for key in controlResolve gapResolutions finalResolve finalResolutions; do
    require_field SG2 "$rec" "$key"
  done
  controlResolve="$(field "$rec" controlResolve)"
  gapResolutions="$(field "$rec" gapResolutions)"
  finalResolve="$(field "$rec" finalResolve)"
  finalResolutions="$(field "$rec" finalResolutions)"
  require_count SG2 "$rec" gapResolutions
  require_count SG2 "$rec" finalResolutions
  # The affirmative control comes first in the record: the same arm/raise/await detector resolves W1
  # with ok:28 before the unarmed gap raise and the rearmed watcher's zero-resolution window are read.
  expect_field SG2 "$rec" controlResolve ok:28
  expect_field SG2 "$rec" gapResolutions 0
  expect_field SG2 "$rec" finalResolve ok:28
  expect_field SG2 "$rec" finalResolutions 1
  printf 'SG2 Then holds — controlResolve=%s gapResolutions=%s finalResolve=%s finalResolutions=%s\n' \
    "$controlResolve" "$gapResolutions" "$finalResolve" "$finalResolutions"
}

check_sg3() {
  local rec watcherA watcherB count
  rec="$(record_of SG3)"
  for key in watcherA watcherB count; do
    require_field SG3 "$rec" "$key"
  done
  watcherA="$(field "$rec" watcherA)"
  watcherB="$(field "$rec" watcherB)"
  count="$(field "$rec" count)"
  require_count SG3 "$rec" count
  expect_field SG3 "$rec" watcherA ok:28
  expect_field SG3 "$rec" watcherB ok:28
  # Each watcher's own settled value is bound, and the total resolution count is their sum: both values
  # present force at least one settlement each, so count=2 forces exactly one per watcher.
  expect_field SG3 "$rec" count 2
  printf 'SG3 Then holds — watcherA=%s watcherB=%s count=%s\n' \
    "$watcherA" "$watcherB" "$count"
}

check_sg4() {
  local rec deliverResolve deliverResolutions deliverBeforeRetire scopeCancelled
  local scopeAfterResolve retireArmed retireResolve retireResolutions stopReturned
  rec="$(record_of SG4)"
  for key in deliverResolve deliverResolutions deliverBeforeRetire scopeCancelled \
    scopeAfterResolve retireArmed retireResolve retireResolutions stopReturned; do
    require_field SG4 "$rec" "$key"
  done
  deliverResolve="$(field "$rec" deliverResolve)"
  deliverResolutions="$(field "$rec" deliverResolutions)"
  deliverBeforeRetire="$(field "$rec" deliverBeforeRetire)"
  scopeCancelled="$(field "$rec" scopeCancelled)"
  scopeAfterResolve="$(field "$rec" scopeAfterResolve)"
  retireArmed="$(field "$rec" retireArmed)"
  retireResolve="$(field "$rec" retireResolve)"
  retireResolutions="$(field "$rec" retireResolutions)"
  stopReturned="$(field "$rec" stopReturned)"
  require_count SG4 "$rec" deliverResolutions
  require_count SG4 "$rec" retireResolutions
  expect_field SG4 "$rec" deliverResolve ok:15
  expect_field SG4 "$rec" deliverResolutions 1
  expect_field SG4 "$rec" deliverBeforeRetire yes
  expect_field SG4 "$rec" scopeCancelled yes
  expect_field SG4 "$rec" scopeAfterResolve yes
  expect_field SG4 "$rec" retireArmed yes
  expect_field SG4 "$rec" retireResolve ok:0
  expect_field SG4 "$rec" retireResolutions 1
  expect_field SG4 "$rec" stopReturned yes
  printf 'SG4 Then holds — deliverResolve=%s deliverResolutions=%s deliverBeforeRetire=%s scopeCancelled=%s scopeAfterResolve=%s retireArmed=%s retireResolve=%s retireResolutions=%s stopReturned=%s\n' \
    "$deliverResolve" "$deliverResolutions" "$deliverBeforeRetire" "$scopeCancelled" \
    "$scopeAfterResolve" "$retireArmed" "$retireResolve" "$retireResolutions" "$stopReturned"
}

check_sg5() {
  local rec cap overflowCap overflowRaises overflowReceived overflowDrops overflowDelivered
  local overflowValues total
  rec="$(record_of SG5)"
  for key in overflowCap overflowRaises overflowReceived overflowDrops overflowDelivered overflowValues; do
    require_field SG5 "$rec" "$key"
  done
  for cap in 1 4; do
    for key in Cap First GapRaiseRc WindowReceived WindowDrops WindowConsumed Second FinalReceived FinalDrops; do
      require_field SG5 "$rec" "gap${cap}${key}"
    done
  done
  overflowCap="$(field "$rec" overflowCap)"
  overflowRaises="$(field "$rec" overflowRaises)"
  overflowReceived="$(field "$rec" overflowReceived)"
  overflowDrops="$(field "$rec" overflowDrops)"
  overflowDelivered="$(field "$rec" overflowDelivered)"
  overflowValues="$(field "$rec" overflowValues)"
  require_count SG5 "$rec" overflowCap
  require_count SG5 "$rec" overflowRaises
  require_count SG5 "$rec" overflowReceived
  require_count SG5 "$rec" overflowDrops
  require_count SG5 "$rec" overflowDelivered
  require_count SG5 "$rec" overflowValues
  expect_field SG5 "$rec" overflowCap 1
  expect_field SG5 "$rec" overflowRaises 4
  expect_field SG5 "$rec" overflowReceived 4
  expect_field SG5 "$rec" overflowDrops 3
  expect_field SG5 "$rec" overflowDelivered 1
  expect_field SG5 "$rec" overflowValues 28
  # The honest accounting of the wrapper's overflow policy: delivered + wrapper-drops equals the raises
  # that landed while armed (and the loop's own observed count), never a subset of them.
  total=$((overflowDelivered + overflowDrops))
  if [ "$total" -ne "$overflowRaises" ] || [ "$total" -ne "$overflowReceived" ]; then
    fail "SG5 Then: overflowDelivered + overflowDrops = ${overflowDelivered} + ${overflowDrops} = ${total}, expected overflowRaises=${overflowRaises} and overflowReceived=${overflowReceived}" \
      "record=[$rec]"
  fi
  for cap in 1 4; do
    require_count SG5 "$rec" "gap${cap}Cap"
    require_count SG5 "$rec" "gap${cap}First"
    require_count SG5 "$rec" "gap${cap}GapRaiseRc"
    require_count SG5 "$rec" "gap${cap}WindowReceived"
    require_count SG5 "$rec" "gap${cap}WindowDrops"
    require_count SG5 "$rec" "gap${cap}WindowConsumed"
    require_count SG5 "$rec" "gap${cap}Second"
    require_count SG5 "$rec" "gap${cap}FinalReceived"
    require_count SG5 "$rec" "gap${cap}FinalDrops"
    expect_field SG5 "$rec" "gap${cap}Cap" "$cap"
    expect_field SG5 "$rec" "gap${cap}First" 28
    expect_field SG5 "$rec" "gap${cap}GapRaiseRc" 0
    expect_field SG5 "$rec" "gap${cap}WindowReceived" 1
    expect_field SG5 "$rec" "gap${cap}WindowDrops" 0
    expect_field SG5 "$rec" "gap${cap}WindowConsumed" 1
    expect_field SG5 "$rec" "gap${cap}Second" 28
    expect_field SG5 "$rec" "gap${cap}FinalReceived" 2
    expect_field SG5 "$rec" "gap${cap}FinalDrops" 0
  done
  printf 'SG5 Then holds — overflowRaises=%s overflowReceived=%s overflowDrops=%s overflowDelivered=%s overflowValues=%s | gap1: gapRaiseRc=%s windowReceived=%s windowDrops=%s windowConsumed=%s second=%s finalReceived=%s finalDrops=%s | gap4: gapRaiseRc=%s windowReceived=%s windowDrops=%s windowConsumed=%s second=%s finalReceived=%s finalDrops=%s\n' \
    "$overflowRaises" "$overflowReceived" "$overflowDrops" "$overflowDelivered" "$overflowValues" \
    "$(field "$rec" gap1GapRaiseRc)" "$(field "$rec" gap1WindowReceived)" "$(field "$rec" gap1WindowDrops)" \
    "$(field "$rec" gap1WindowConsumed)" "$(field "$rec" gap1Second)" "$(field "$rec" gap1FinalReceived)" \
    "$(field "$rec" gap1FinalDrops)" \
    "$(field "$rec" gap4GapRaiseRc)" "$(field "$rec" gap4WindowReceived)" "$(field "$rec" gap4WindowDrops)" \
    "$(field "$rec" gap4WindowConsumed)" "$(field "$rec" gap4Second)" "$(field "$rec" gap4FinalReceived)" \
    "$(field "$rec" gap4FinalDrops)"
}

check_sg6() {
  local rec deliverResolve deliverResolutions deliverBeforeStop retireResolve retireResolutions stopReturned
  rec="$(record_of SG6)"
  for key in deliverResolve deliverResolutions deliverBeforeStop retireResolve retireResolutions stopReturned; do
    require_field SG6 "$rec" "$key"
  done
  deliverResolve="$(field "$rec" deliverResolve)"
  deliverResolutions="$(field "$rec" deliverResolutions)"
  deliverBeforeStop="$(field "$rec" deliverBeforeStop)"
  retireResolve="$(field "$rec" retireResolve)"
  retireResolutions="$(field "$rec" retireResolutions)"
  stopReturned="$(field "$rec" stopReturned)"
  require_count SG6 "$rec" deliverResolutions
  require_count SG6 "$rec" retireResolutions
  expect_field SG6 "$rec" deliverResolve ok:28
  expect_field SG6 "$rec" deliverResolutions 1
  expect_field SG6 "$rec" deliverBeforeStop yes
  expect_field SG6 "$rec" retireResolve ok:0
  expect_field SG6 "$rec" retireResolutions 1
  expect_field SG6 "$rec" stopReturned yes
  printf 'SG6 Then holds — deliverResolve=%s deliverResolutions=%s deliverBeforeStop=%s retireResolve=%s retireResolutions=%s stopReturned=%s\n' \
    "$deliverResolve" "$deliverResolutions" "$deliverBeforeStop" \
    "$retireResolve" "$retireResolutions" "$stopReturned"
}

check_sg7() {
  local rec defaultResolve defaultResolutions driveReturned
  rec="$(record_of SG7)"
  for key in defaultResolve defaultResolutions driveReturned; do
    require_field SG7 "$rec" "$key"
  done
  defaultResolve="$(field "$rec" defaultResolve)"
  defaultResolutions="$(field "$rec" defaultResolutions)"
  driveReturned="$(field "$rec" driveReturned)"
  require_count SG7 "$rec" defaultResolutions
  expect_field SG7 "$rec" defaultResolve ok:28
  expect_field SG7 "$rec" defaultResolutions 1
  expect_field SG7 "$rec" driveReturned yes
  printf 'SG7 Then holds — defaultResolve=%s defaultResolutions=%s driveReturned=%s\n' \
    "$defaultResolve" "$defaultResolutions" "$driveReturned"
}

scenario="${1:-SG1}"

case "$scenario" in
  SG1)
    run_case SG1
    check_sg1
    ;;
  SG2)
    run_case SG2
    check_sg2
    ;;
  SG3)
    run_case SG3
    check_sg3
    ;;
  SG4)
    run_case SG4
    check_sg4
    ;;
  SG5)
    run_case SG5
    check_sg5
    ;;
  SG6)
    run_case SG6
    check_sg6
    ;;
  SG7)
    run_case SG7
    check_sg7
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select SG1, SG2, SG3, SG4, SG5, SG6 or SG7"
    ;;
esac

exit 0

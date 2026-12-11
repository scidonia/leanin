#!/usr/bin/env bash
#
# JoinSet contract: a set's empty state reports nothing, each gated member is joined exactly once with its own
# outcome, a scope-exit cancellation is a request that `shutdown` drains without removing a member before it
# is joined, `shutdown` returns only after cleanup, `joinAll` reports spawn order, the fail-fast and
# completion-cleanup compositions are the caller's, and a set that `shutdown` closed refuses new members
# while its remaining operations report the closed state. See tests/join-set-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/join-set-contract.sh JS1
#   nix develop -c bash tests/join-set-contract.sh JS2
#   nix develop -c bash tests/join-set-contract.sh JS3
#   nix develop -c bash tests/join-set-contract.sh JS4
#   nix develop -c bash tests/join-set-contract.sh JS5
#   nix develop -c bash tests/join-set-contract.sh JS6
#
# The cleanup-count reader has its own self-test, which runs no control:
#   nix develop -c bash tests/join-set-contract.sh PARSER
# It requires `cleanupCounts=1,1,` for two members to be a setup condition — the trailing comma is a third,
# empty entry — and `1,1` to pass as one reading per member.
#
# No argument selects JS1. The shell drives `lake exe controls --join-set <scenario>`, which runs the public
# JoinSet operations on the public task layer; it adds no test-only seam. Each scenario's observation is one
# `record:joinset|case=<scenario>|<key>=<value>|...` line printed last; the driver selects only lines with
# that exact prefix. A marker line — `joinset|case=<scenario>|stage=<name>`, `|failed=<text>` or
# `|setupError=<text>` — is progress or a setup failure, never a record; the `stage=`, `failed=` and
# `setupError=` filters are defence in depth. Each assertion is bound to a named field of the record, and a
# record, header, invocation or field that is absent or repeated is a setup condition (exit 2), never the
# scenario's own assertion.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold;
# 2 a setup condition before the assertion — the executable did not run or print its baseline header, a
# required record or field is absent or repeated, the invocation exceeded its external watchdog, or the
# selector is unknown. A watchdog expiry is reported as `setup timeout, last stage: <name>`: the control
# flushes a stage marker as it reaches each stage, and a process killed mid-await cannot print a partial final
# record, so only the last marker it flushed is available. A bounded wait is never a red and never a pass.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

# Seconds each invocation is allowed before it is bounded. Generous: it bounds a hang, it does not budget a
# run.
watchdog_seconds="${JS_WATCHDOG:-300}"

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
# `joinset|case=<scenario>|stage=<name>` line. A process stopped by the external watchdog cannot print a
# final record, so this marker is all that says how far it reached, and it asserts nothing.
last_stage() {
  local stage
  stage="$(printf '%s\n' "$1" \
    | sed -n 's/^joinset|case=[A-Za-z0-9][A-Za-z0-9]*|stage=\([A-Za-z][A-Za-z0-9]*\)$/\1/p' \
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
    | grep "^joinset|case=${case_name}|" \
    | grep -e '|stage=' -e '|failed=' -e '|setupError=' \
    | tail -n 1 || true
}

# run_case <scenario> — run the public control for the scenario and keep its output. A nonzero exit, a
# failure marker, a missing baseline header or a watchdog expiry is setup: the record the Then asserts on was
# never produced. A bounded wait is never counted as a red or a pass.
run_case() {
  local scenario="$1" status=0 marker
  out="$(timeout "$watchdog_seconds" lake exe controls --join-set "$scenario" 2>&1)" || status=$?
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
# `record:joinset|case=<case>|`. The flushed `stage=`, `failed=` and `setupError=` markers share the
# `joinset|case=` shape but are not records, so the marker fields are filtered as defence in depth: a marker
# line can never be bound as the scenario's record even if it carried the record prefix.
record_lines() {
  local case_name="$1"
  grep "^record:joinset|case=${case_name}|" <<<"$out" \
    | grep -v -e '|stage=' -e '|failed=' -e '|setupError='
}

# record_of <case> — the scenario's single record. More than one is a malformed record; none is a control
# that does not expose the scenario. Both are setup, never an assertion result.
record_of() {
  local case_name="$1" n
  n="$(record_lines "$case_name" | wc -l | tr -d '[:space:]')"
  if [ "$n" -ne 1 ]; then
    setup_error "${case_name}: expected exactly one record:joinset|case=${case_name}| line, saw ${n}" \
      "output=[$out]"
  fi
  record_lines "$case_name" | head -n 1
}

# split_list <value> — the comma-separated entries of a list field on their own lines, so an empty entry or
# a wrong count is visible to the caller instead of being silently dropped.
split_list() {
  printf '%s\n' "$1" | tr ',' '\n'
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

check_js1() {
  local rec members before first second third rest trySettled tryAfterSettled nonEmptyAll
  local missing key n
  rec="$(record_of JS1)"

  # The gated-member observations are asserted first, so the empty-set gap below cannot hide them.
  for key in members before first second third rest; do require_field JS1 "$rec" "$key"; done
  members="$(field "$rec" members)"
  before="$(field "$rec" before)"
  first="$(field "$rec" first)"
  second="$(field "$rec" second)"
  third="$(field "$rec" third)"
  rest="$(field "$rec" rest)"

  if [ "$members" != "3" ]; then
    fail "JS1 Then: the record covers ${members} members, expected three" "record=[$rec]"
  fi
  if [ "$before" != "none" ]; then
    fail "JS1 Then: the poll before any gate release returned ${before}, expected none — a parked member was joined" \
      "record=[$rec]"
  fi
  if [ "$first" != "ok:10" ]; then
    fail "JS1 Then: the first released member's result is ${first}, expected ok:10" "record=[$rec]"
  fi
  if [ "$second" != "err:member-1" ]; then
    fail "JS1 Then: the second released member's result is ${second}, expected err:member-1 — the failing member's own IO.Error" \
      "record=[$rec]"
  fi
  if [ "$third" != "ok:30" ]; then
    fail "JS1 Then: the third released member's result is ${third}, expected ok:30 — the sibling after the failure returned its own success" \
      "record=[$rec]"
  fi
  if [ "$rest" != "none" ]; then
    fail "JS1 Then: a join on the emptied set returned ${rest}, expected none — a member appeared more than once" \
      "record=[$rec]"
  fi
  printf 'JS1 gated Then holds — members=%s before=%s first=%s second=%s third=%s rest=%s\n' \
    "$members" "$before" "$first" "$second" "$third" "$rest"

  # The settled-member clause: one member settles before the first poll, so the first poll offers it and the
  # second reports nothing because that poll consumed it.
  for key in trySettled tryAfterSettled; do require_field JS1 "$rec" "$key"; done
  trySettled="$(field "$rec" trySettled)"
  tryAfterSettled="$(field "$rec" tryAfterSettled)"
  if [ "$trySettled" != "some:ok:40" ]; then
    fail "JS1 Then: tryJoinNext on the settled one-member set returned ${trySettled}, expected some:ok:40 — the settled member's own success" \
      "record=[$rec]"
  fi
  if [ "$tryAfterSettled" != "none" ]; then
    fail "JS1 Then: the second tryJoinNext on the one-member set returned ${tryAfterSettled}, expected none — the settled member was consumed" \
      "record=[$rec]"
  fi
  printf 'JS1 settled-member Then holds — trySettled=%s tryAfterSettled=%s\n' \
    "$trySettled" "$tryAfterSettled"

  # The empty-set clause and its same-run control: polling, waiting and listing report nothing on the empty
  # set, while a separate settled one-member set reports its member through `joinAll`.
  missing=""
  for key in emptyTry emptyJoin emptyAll emptyShutdown emptyAbort nonEmptyAll; do
    n="$(printf '%s\n' "$rec" | tr '|' '\n' | grep -c "^${key}=" || true)"
    if [ "$n" -ne 1 ]; then missing="$missing $key"; fi
  done
  if [ -n "$missing" ]; then
    setup_error "JS1: the record does not carry the empty-set and control observations; missing or repeated:${missing}" \
      "the gated-member assertions held; the empty-set and control Then is not observable through this record" \
      "record=[$rec]"
  fi
  expect_field JS1 "$rec" emptyTry none
  expect_field JS1 "$rec" emptyJoin none
  # The affirmative control runs before the absence it supports: the separate one-member set is settled in
  # this same run and reports its member through `joinAll`, so the empty set's `[]` is a result about the empty
  # set rather than something `joinAll` can only ever return.
  nonEmptyAll="$(field "$rec" nonEmptyAll)"
  if [ "$nonEmptyAll" != "ok:41" ]; then
    fail "JS1 Then: joinAll on the settled one-member control set returned ${nonEmptyAll}, expected ok:41 — the same-run non-empty control for emptyAll=[] did not report a member" \
      "record=[$rec]"
  fi
  expect_field JS1 "$rec" emptyAll '[]'
  expect_field JS1 "$rec" emptyShutdown yes
  expect_field JS1 "$rec" emptyAbort ok
  printf 'JS1 Then holds — nonEmptyAll=%s, the empty set reports the empty state, and every gated member was joined exactly once\n' \
    "$nonEmptyAll"
}

check_js2() {
  local rec members handleIds cancelled joinNext joinNextValue results cleanupCounts shutdown
  local entry n flags=0
  rec="$(record_of JS2)"
  for key in members handleIds cancelled joinNext joinNextValue results cleanupCounts shutdown; do
    require_field JS2 "$rec" "$key"
  done
  members="$(field "$rec" members)"
  handleIds="$(field "$rec" handleIds)"
  cancelled="$(field "$rec" cancelled)"
  joinNext="$(field "$rec" joinNext)"
  joinNextValue="$(field "$rec" joinNextValue)"
  results="$(field "$rec" results)"
  cleanupCounts="$(field "$rec" cleanupCounts)"
  shutdown="$(field "$rec" shutdown)"

  require_count JS2 "$rec" members
  if [ "$members" != "2" ]; then
    fail "JS2 Then: the record covers ${members} members, expected two" "record=[$rec]"
  fi
  # The token ids are recorded per saved handle, in spawn order, as diagnostics; the shell binds their count
  # but never an identity, because which parked member `joinNext` returns is scheduling-dependent.
  if [ "$(split_list "$handleIds" | wc -l | tr -d '[:space:]')" != "$members" ]; then
    setup_error "JS2: the record carries handleIds=${handleIds} for ${members} saved handles" \
      "record=[$rec]"
  fi
  # The flags come from the two saved public task tokens, in spawn order, read after the scope exit and
  # before any gate release. A wrong count is a malformed record, not a Then.
  flags="$(split_list "$cancelled" | wc -l | tr -d '[:space:]')"
  if [ "$flags" != "$members" ]; then
    setup_error "JS2: the record carries ${flags} cancellation flags for ${members} saved handles" \
      "record=[$rec]"
  fi

  # Membership retained and the cancellation outcome are separate claims, asserted before the token
  # readings: a cancellation request that never reached the parked members still leaves them joinable, but
  # it reports their own success rather than its own error.
  if [ "$joinNext" = "none" ]; then
    fail "JS2 Then: the join after the release returned none — abortAll removed the member instead of only requesting its cancellation" \
      "record=[$rec]"
  fi
  if [ "$joinNext" != "error" ]; then
    fail "JS2 Then: the retained member's joined value is ${joinNext}, expected error — the cancellation request did not decide the member's value" \
      "record=[$rec]"
  fi
  case "$joinNextValue" in
    error:*) ;;
    *)
      fail "JS2 Then: the retained member's joined value is recorded as ${joinNextValue}, expected a cancellation error" \
        "record=[$rec]"
      ;;
  esac

  # Each saved public token reports that the exit action requested its cancellation.
  entry=0
  while IFS= read -r n; do
    if [ "$n" != "true" ]; then
      fail "JS2 Then: the cancellation token of saved handle ${entry} reads ${n} after Scope.exit ran the registered abortAll, expected true" \
        "record=[$rec]"
    fi
    entry=$((entry + 1))
  done <<<"$(split_list "$cancelled")"

  if [ "$(split_list "$results" | wc -l | tr -d '[:space:]')" != "$members" ]; then
    setup_error "JS2: the record carries results for a different number of members than ${members}" \
      "record=[$rec]"
  fi
  while IFS= read -r n; do
    if [ "$n" != "error" ]; then
      fail "JS2 Then: a saved handle settled with ${n}, expected error after abortAll and shutdown" \
        "record=[$rec]"
    fi
  done <<<"$(split_list "$results")"

  # Each saved handle's own counter, in spawn order: exactly one entry per member, each equal to 1, so a total
  # that happened to equal the member count cannot pass a member that cleaned up twice while another did not
  # clean up at all.
  expect_cleanup_once JS2 "$rec" cleanupCounts "$members"
  if [ "$shutdown" != "yes" ]; then
    fail "JS2 Then: the record reports shutdown=${shutdown}, expected yes — the observations were not made after shutdown returned" \
      "record=[$rec]"
  fi
  printf 'JS2 Then holds — members=%s handleIds=%s cancelled=%s joinNext=%s joinNextValue=%s results=%s cleanupCounts=%s shutdown=%s\n' \
    "$members" "$handleIds" "$cancelled" "$joinNext" "$joinNextValue" "$results" "$cleanupCounts" "$shutdown"
}

check_js3() {
  local rec members cleanupCounts results shutdown
  rec="$(record_of JS3)"
  for key in members cleanupCounts results shutdown; do require_field JS3 "$rec" "$key"; done
  members="$(field "$rec" members)"
  cleanupCounts="$(field "$rec" cleanupCounts)"
  results="$(field "$rec" results)"
  shutdown="$(field "$rec" shutdown)"

  require_count JS3 "$rec" members
  # Each member's own counter in spawn order, read only after `shutdown` returned: one entry per member, each
  # exactly 1. A member that had not finished its counted cleanup would still read 0 here, whatever the total.
  expect_cleanup_once JS3 "$rec" cleanupCounts "$members"
  if [ "$(split_list "$results" | wc -l | tr -d '[:space:]')" != "$members" ]; then
    setup_error "JS3: the record carries results for a different number of members than ${members}" \
      "record=[$rec]"
  fi
  while IFS= read -r n; do
    if [ "$n" != "error" ]; then
      fail "JS3 Then: a saved handle settled with ${n}, expected error after shutdown's cancellation" \
        "record=[$rec]"
    fi
  done <<<"$(split_list "$results")"
  if [ "$shutdown" != "yes" ]; then
    fail "JS3 Then: the record reports shutdown=${shutdown}, expected yes" "record=[$rec]"
  fi
  printf 'JS3 Then holds — members=%s cleanupCounts=%s results=%s shutdown=%s\n' \
    "$members" "$cleanupCounts" "$results" "$shutdown"
}

check_js4() {
  local rec members results remaining count tryControl
  local -a entries=()
  rec="$(record_of JS4)"
  for key in members results remaining tryControl; do require_field JS4 "$rec" "$key"; done
  members="$(field "$rec" members)"
  results="$(field "$rec" results)"
  remaining="$(field "$rec" remaining)"
  tryControl="$(field "$rec" tryControl)"

  require_count JS4 "$rec" members
  # The affirmative control: the same run's settled one-member set reports a member through the poll, so the
  # trailing `remaining=none` below is diagnostic of the consumed set rather than of a poll that never fires.
  if [ "$tryControl" != "some:ok:41" ]; then
    fail "JS4 Then: tryJoinNext on the settled one-member control set returned ${tryControl}, expected some:ok:41 — the same-run positive for remaining=none did not report a member" \
      "record=[$rec]"
  fi
  # Bind each position to its own member: spawn order is the claim, so a permuted list must fail.
  mapfile -t entries < <(split_list "$results")
  count="${#entries[@]}"
  if [ "$count" -ne 3 ] || [ "$members" != "3" ]; then
    fail "JS4 Then: joinAll returned ${count} result(s) for ${members} members, expected three" \
      "record=[$rec]"
  fi
  if [ "${entries[0]}" != "ok:10" ]; then
    fail "JS4 Then: result 0 is ${entries[0]}, expected ok:10 — the first-spawned member's own success in spawn order" \
      "record=[$rec]"
  fi
  if [ "${entries[1]}" != "err:member-1" ]; then
    fail "JS4 Then: result 1 is ${entries[1]}, expected err:member-1 — the failing member's own IO.Error, not a sibling's" \
      "record=[$rec]"
  fi
  if [ "${entries[2]}" != "ok:30" ]; then
    fail "JS4 Then: result 2 is ${entries[2]}, expected ok:30 — the third-spawned member's own success, so the failure cancelled no sibling" \
      "record=[$rec]"
  fi
  if [ "$remaining" != "none" ]; then
    fail "JS4 Then: the poll after joinAll returned ${remaining}, expected none — joinAll did not consume every member" \
      "record=[$rec]"
  fi
  printf 'JS4 Then holds — tryControl=%s members=%s results=%s remaining=%s\n' \
    "$tryControl" "$members" "$results" "$remaining"
}

check_js5() {
  local rec recipeMembers recipeFirst recipeFailFast recipeResults recipeCleanupCounts
  local finallyMembers finallyBodyPending finallyResults finallyCleanupCounts n

  rec="$(record_of JS5)"

  # --- JS5a: the caller's fail-fast loop ------------------------------------------------------------
  local key
  for key in recipeMembers recipeFirst recipeFailFast recipeResults recipeCleanupCounts; do
    require_field JS5 "$rec" "$key"
  done
  recipeMembers="$(field "$rec" recipeMembers)"
  recipeFirst="$(field "$rec" recipeFirst)"
  recipeFailFast="$(field "$rec" recipeFailFast)"
  recipeResults="$(field "$rec" recipeResults)"
  recipeCleanupCounts="$(field "$rec" recipeCleanupCounts)"

  require_count JS5 "$rec" recipeMembers
  if [ "$recipeMembers" != "3" ]; then
    fail "JS5a Then: the recipe covers ${recipeMembers} members, expected three" "record=[$rec]"
  fi
  if [ "$recipeFirst" != "error" ]; then
    fail "JS5a Then: the loop's first failure result is ${recipeFirst}, expected error — the loop had no failure to act on" \
      "record=[$rec]"
  fi
  if [ "$recipeFailFast" != "abortAll+shutdown" ]; then
    fail "JS5a Then: the recipe taken on the first error is ${recipeFailFast}, expected abortAll+shutdown" \
      "record=[$rec]"
  fi
  if [ "$(split_list "$recipeResults" | wc -l | tr -d '[:space:]')" != "$recipeMembers" ]; then
    setup_error "JS5a: the record carries recipeResults=${recipeResults} for ${recipeMembers} members" \
      "record=[$rec]"
  fi
  while IFS= read -r n; do
    if [ "$n" != "error" ]; then
      fail "JS5a Then: a saved recipe handle settled with ${n}, expected error after the explicit abortAll and shutdown" \
        "record=[$rec]"
    fi
  done <<<"$(split_list "$recipeResults")"
  # Each recipe member's own counter in spawn order, read after the recipe returned: one entry per member,
  # each exactly 1, so the failing member and both cancelled siblings each cleaned up exactly once.
  expect_cleanup_once JS5a "$rec" recipeCleanupCounts "$recipeMembers"
  printf 'JS5a Then holds — recipeMembers=%s recipeFirst=%s recipeFailFast=%s recipeResults=%s recipeCleanupCounts=%s\n' \
    "$recipeMembers" "$recipeFirst" "$recipeFailFast" "$recipeResults" "$recipeCleanupCounts"

  # --- JS5b: the outer Async.finally is the only drain of a fresh pending group ----------------------
  for key in finallyMembers finallyBodyPending finallyResults finallyCleanupCounts; do
    require_field JS5 "$rec" "$key"
  done
  finallyMembers="$(field "$rec" finallyMembers)"
  finallyBodyPending="$(field "$rec" finallyBodyPending)"
  finallyResults="$(field "$rec" finallyResults)"
  finallyCleanupCounts="$(field "$rec" finallyCleanupCounts)"

  require_count JS5 "$rec" finallyMembers
  if [ "$finallyMembers" != "2" ]; then
    fail "JS5b Then: the record covers ${finallyMembers} finally-group members, expected two" "record=[$rec]"
  fi
  # The body must return with the members still pending and their cleanup untouched; a body that drained the
  # group itself would leave the outer finalizer with nothing to guarantee.
  if [ "$finallyBodyPending" != "true" ]; then
    fail "JS5b Then: the body reported finallyBodyPending=${finallyBodyPending}, expected true — the body drained a group the outer finalizer must own" \
      "record=[$rec]"
  fi
  if [ "$(split_list "$finallyResults" | wc -l | tr -d '[:space:]')" != "$finallyMembers" ]; then
    setup_error "JS5b: the record carries finallyResults=${finallyResults} for ${finallyMembers} members" \
      "record=[$rec]"
  fi
  while IFS= read -r n; do
    if [ "$n" != "error" ]; then
      fail "JS5b Then: a saved finally-group handle settled with ${n}, expected error after the outer finalizer's shutdown" \
        "record=[$rec]"
    fi
  done <<<"$(split_list "$finallyResults")"
  # Each finally-group member's own counter in spawn order, read after the wrapper returned: one entry per
  # member, each exactly 1, so the outer `shutdown` had completed every member's counted cleanup.
  expect_cleanup_once JS5b "$rec" finallyCleanupCounts "$finallyMembers"
  printf 'JS5b Then holds — finallyMembers=%s finallyBodyPending=%s finallyResults=%s finallyCleanupCounts=%s\n' \
    "$finallyMembers" "$finallyBodyPending" "$finallyResults" "$finallyCleanupCounts"
}

check_js6() {
  local rec members cleanupAtShutdown shutdown result spawnAfterClose openBodyRan closedBodyRan
  local tryNext joinNext joinAll secondShutdown key
  local tryControl joinControl allControl
  local closed_tag spawnError
  rec="$(record_of JS6)"
  for key in members cleanupAtShutdown shutdown result spawnAfterClose openBodyRan closedBodyRan tryJoinNext joinNext \
    joinAll secondShutdown tryControl joinControl allControl; do
    require_field JS6 "$rec" "$key"
  done
  members="$(field "$rec" members)"
  cleanupAtShutdown="$(field "$rec" cleanupAtShutdown)"
  shutdown="$(field "$rec" shutdown)"
  result="$(field "$rec" result)"
  spawnAfterClose="$(field "$rec" spawnAfterClose)"
  openBodyRan="$(field "$rec" openBodyRan)"
  closedBodyRan="$(field "$rec" closedBodyRan)"
  tryNext="$(field "$rec" tryJoinNext)"
  joinNext="$(field "$rec" joinNext)"
  joinAll="$(field "$rec" joinAll)"
  secondShutdown="$(field "$rec" secondShutdown)"
  tryControl="$(field "$rec" tryControl)"
  joinControl="$(field "$rec" joinControl)"
  allControl="$(field "$rec" allControl)"

  require_count JS6 "$rec" members
  require_count JS6 "$rec" cleanupAtShutdown
  if [ "$members" != "1" ]; then
    fail "JS6 Then: the record covers ${members} members, expected one" "record=[$rec]"
  fi
  if [ "$cleanupAtShutdown" != "$members" ]; then
    fail "JS6 Then: at the first shutdown's return the counted cleanup is ${cleanupAtShutdown}, expected ${members} — the close-and-take did not drain the membership it took" \
      "record=[$rec]"
  fi
  if [ "$shutdown" != "yes" ]; then
    fail "JS6 Then: the first shutdown is recorded as ${shutdown}, expected yes — the post-close observations were not made after it returned" \
      "record=[$rec]"
  fi
  if [ "$result" != "error" ]; then
    fail "JS6 Then: the saved member's handle settled as ${result}, expected error after the first shutdown cancelled it" \
      "record=[$rec]"
  fi
  # The refusal is the spawn's typed `.error` result in its EAsync IO.Error channel, not a member handle. The
  # field's grammar is `spawnAfterClose=<tag>[:<diagnostic>]`: the contract binds the tag before the first
  # colon alone (`error`), and the suffix is diagnostic — printed for a reader, never compared here.
  closed_tag="${spawnAfterClose%%:*}"
  if [ "$closed_tag" != "error" ]; then
    fail "JS6 Then: spawn on the closed set reports ${spawnAfterClose}, expected a typed error result in its EAsync IO.Error channel rather than a member handle" \
      "record=[$rec]"
  fi
  case "$spawnAfterClose" in
    error:*) spawnError="${spawnAfterClose#error:}" ;;
    *) spawnError="" ;;
  esac
  # The affirmative control for the marker itself: a probe set's member body that does run sets the same ref,
  # and the control reads it back as `true` before resetting it. So the `false` below follows a marker shown to
  # report `true` when a known-to-run body executes in this same run.
  if [ "$openBodyRan" != "true" ]; then
    fail "JS6 Then: openBodyRan=${openBodyRan}, expected true — the probe member whose body sets the marker did not run, so closedBodyRan=false would not show the refusal happened before the body" \
      "record=[$rec]"
  fi
  # The refused spawn's body sets the same marker if it runs; the typed error tag alone cannot show that no
  # user body started, so the marker being false is what says the refusal happened before the body.
  if [ "$closedBodyRan" != "false" ]; then
    fail "JS6 Then: openBodyRan=${openBodyRan} closedBodyRan=${closedBodyRan}, expected openBodyRan=true and closedBodyRan=false — the closed set's refused spawn ran its user body" \
      "record=[$rec]"
  fi
  # The affirmative controls: independent one-member sets, settled and read before the close, report their
  # members through all three operations in this same run. The closed-set answers below are therefore
  # diagnostic of the closed state rather than of detectors that only ever report absence.
  if [ "$tryControl" != "some:ok:41" ]; then
    fail "JS6 Then: tryJoinNext on the pre-close settled one-member control set returned ${tryControl}, expected some:ok:41 — the same-run positive for the closed set's none is missing" \
      "record=[$rec]"
  fi
  if [ "$joinControl" != "some:ok:42" ]; then
    fail "JS6 Then: joinNext on the pre-close settled one-member control set returned ${joinControl}, expected some:ok:42 — the same-run positive for the closed set's none is missing" \
      "record=[$rec]"
  fi
  if [ "$allControl" != "ok:43" ]; then
    fail "JS6 Then: joinAll on the pre-close settled one-member control set returned ${allControl}, expected ok:43 — the same-run non-empty control for the closed set's [] is missing" \
      "record=[$rec]"
  fi
  if [ "$tryNext" != "none" ]; then
    fail "JS6 Then: tryJoinNext on the closed set reports ${tryNext}, expected none" "record=[$rec]"
  fi
  if [ "$joinNext" != "none" ]; then
    fail "JS6 Then: joinNext on the closed set reports ${joinNext}, expected none" "record=[$rec]"
  fi
  if [ "$joinAll" != "[]" ]; then
    fail "JS6 Then: joinAll on the closed set reports ${joinAll}, expected []" "record=[$rec]"
  fi
  if [ "$secondShutdown" != "yes" ]; then
    fail "JS6 Then: the second shutdown reports ${secondShutdown}, expected yes — a second shutdown must return normally" \
      "record=[$rec]"
  fi
  printf 'JS6 Then holds — tryControl=%s joinControl=%s allControl=%s members=%s cleanupAtShutdown=%s shutdown=%s result=%s spawnAfterClose=%s spawnError=%s openBodyRan=%s closedBodyRan=%s tryJoinNext=%s joinNext=%s joinAll=%s secondShutdown=%s\n' \
    "$tryControl" "$joinControl" "$allControl" "$members" "$cleanupAtShutdown" "$shutdown" "$result" \
    "$spawnAfterClose" "$spawnError" "$openBodyRan" "$closedBodyRan" "$tryNext" "$joinNext" "$joinAll" "$secondShutdown"
}

# parser_selftest — the cleanup-count reader's own regression, run without any control. A trailing comma is a
# third, empty entry, so `cleanupCounts=1,1,` for two members must be a setup condition (2), not a two-member
# reading; `1,1` is the positive that passes. Each reading runs in a subshell because the helper reports by
# exiting.
parser_selftest() {
  local status
  (
    expect_cleanup_once PARSER 'record:joinset|case=PARSER|cleanupCounts=1,1,' cleanupCounts 2
  ) >/dev/null 2>&1
  status=$?
  if [ "$status" -ne 2 ]; then
    fail "PARSER Then: cleanupCounts=1,1, for two members returned ${status}, expected the setup status 2 — the trailing empty entry was not counted" \
      "a trailing comma names a third, empty entry and cannot be a two-member reading"
  fi
  (
    expect_cleanup_once PARSER 'record:joinset|case=PARSER|cleanupCounts=1,1' cleanupCounts 2
  ) >/dev/null 2>&1
  status=$?
  if [ "$status" -ne 0 ]; then
    fail "PARSER Then: cleanupCounts=1,1 for two members returned ${status}, expected 0 — the positive reading was rejected" \
      "one entry per member, each exactly 1"
  fi
  printf 'PARSER self-test holds — a trailing empty entry is setup, 1,1 is one reading per member\n'
}

scenario="${1:-JS1}"

case "$scenario" in
  JS1)
    run_case JS1
    check_js1
    ;;
  JS2)
    run_case JS2
    check_js2
    ;;
  JS3)
    run_case JS3
    check_js3
    ;;
  JS4)
    run_case JS4
    check_js4
    ;;
  JS5)
    run_case JS5
    check_js5
    ;;
  JS6)
    run_case JS6
    check_js6
    ;;
  PARSER)
    parser_selftest
    ;;
  *)
    setup_error "unknown scenario '${scenario}'; select JS1, JS2, JS3, JS4, JS5, JS6 or PARSER"
    ;;
esac

exit 0

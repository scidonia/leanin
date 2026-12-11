#!/usr/bin/env bash
#
# Carrier start hook contract. See tests/carrier-start-hook-contract.md.
#
# Both scenarios drive the public boundary — the `controls` executable — and read the structured records it
# prints. Nothing here calls a private runtime function: the boundary is that executable's stdout and exit
# status. The Lean mode records one `event` line per hook or work observation and one `tids` line; CSH2 also
# records what `Carriers.join` raised.
#
# Select the scenario, from the repository root:
#   nix develop -c bash tests/carrier-start-hook-contract.sh CSH1
#   nix develop -c bash tests/carrier-start-hook-contract.sh CSH2
#
# Exit status: 0 the scenario's Then holds; 1 a relation the scenario names does not hold; 2 a setup condition
# before the assertion — the executable did not build or run, the baseline header or a record is absent or
# malformed, or the invocation was bounded. The watchdog only bounds a hang; a bounded wait is never the
# scenario's result.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
CSH1 | CSH2) ;;
*)
  printf 'setup error: usage: %s CSH1|CSH2\n' "$0" >&2
  exit 2
  ;;
esac

# The one error string CSH2's hook throws. The Lean mode records the render of the same error it throws; the
# shell requires that render to be this string and the error out of `Carriers.join` to be that render.
readonly sentinel="CSH2_HOOK_SENTINEL"

watchdog_seconds="${LEANIN_WATCHDOG:-300}"
build_watchdog="${LEANIN_BUILD_WATCHDOG:-1800}"

fail() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

# bounded <command...> — run the invocation under the scenario watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# bounded_build <command...> — the build step gets its own, wider bound: it is setup, not the invocation whose
# wait the scenario watchdog bounds.
bounded_build() {
  timeout "$build_watchdog" "$@"
}

# check_status <status> <command...> — a nonzero status is a defect of the invocation, never an assertion. 124
# is the watchdog bounding it: no record was read, so nothing is asserted either way.
check_status() {
  local status="$1"
  shift
  [ "$status" -eq 0 ] && return 0
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
      "invocation: $*" \
      "no record was read, so nothing is asserted either way"
  fi
  setup_error "$scenario: invocation exited $status" "invocation: $*"
}

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field or from a repeat of the key.
field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected,
# so a near miss that keeps the expected tokens cannot pass.
record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# parse_event <event-record> — print "kind worker tid" when the record is exactly the mode's event shape:
# three fields in that order, `kind` one of hook/work, and both ids numeric.
parse_event() {
  local rec="$1" kind worker tid
  record_is "$rec" kind worker tid || return 1
  kind="$(field kind "$rec")" || return 1
  worker="$(field worker "$rec")" || return 1
  tid="$(field tid "$rec")" || return 1
  case "$kind" in
  hook | work) ;;
  *) return 1 ;;
  esac
  is_nat "$worker" || return 1
  is_nat "$tid" || return 1
  printf '%s %s %s' "$kind" "$worker" "$tid"
}

# --- one invocation of the public executable ————————————————————————————————————————————————————————————————
build_status=0
build_out="$(bounded_build lake build controls 2>&1)" || build_status=$?
if [ "$build_status" -eq 124 ]; then
  setup_error "$scenario: lake build controls did not finish within ${build_watchdog}s" \
    "a build bounded by the watchdog, not a scenario result"
fi
[ "$build_status" -eq 0 ] ||
  setup_error "$scenario: lake build controls failed (status $build_status)" "$(tail -n 20 <<<"$build_out")"

status=0
out="$(bounded lake exe controls --carrier-start-hook "$scenario" 2>&1)" || status=$?
check_status "$status" "lake exe controls --carrier-start-hook $scenario"

grep -qx 'controls for the bridge axioms' <<<"$out" ||
  setup_error "$scenario: the control executable did not print its baseline header" \
    "stdout began: $(printf '%s' "$out" | head -c 200)"

# Every record the mode produced for this scenario, in the order it printed them.
mapfile -t recs < <(grep "^carrierStartHook|scenario=$scenario|" <<<"$out" || true)
[ "${#recs[@]}" -gt 0 ] ||
  setup_error "$scenario: the control produced no carrierStartHook record" \
    "the invocation reached no observation, so nothing is asserted either way"

events=()
tids_rec=""
join_rec=""
for line in "${recs[@]}"; do
  body="${line#"carrierStartHook|scenario=$scenario|"}"
  case "$body" in
  event\|*) events+=("${body#event|}") ;;
  tids\|*) [ -z "$tids_rec" ] || setup_error "$scenario: more than one tids record"
    tids_rec="${body#tids|}" ;;
  join\|*) [ -z "$join_rec" ] || setup_error "$scenario: more than one join record"
    join_rec="${body#join|}" ;;
  *) setup_error "$scenario: malformed record" "record: [$line]" ;;
  esac
done

record_is "$tids_rec" tids ||
  setup_error "$scenario: the tids record is absent or not the mode's shape" \
    "record: [$tids_rec]"
tids_list="$(field tids "$tids_rec")" ||
  setup_error "$scenario: the tids record has no single nonempty tids field" \
    "record: [$tids_rec]"
declare -a tids_arr=()
IFS=',' read -r -a tids_arr <<<"$tids_list"
for tid in "${tids_arr[@]}"; do
  is_nat "$tid" ||
    setup_error "$scenario: Carriers.tids is not a list of decimal thread ids" "tids: [$tids_list]"
done

# The parsed event sequence, in the order the mode printed it. Positions are indices into this sequence and
# nothing else: an ordering claim below is made for one worker's own pair, never across workers.
declare -a ev_kinds=() ev_workers=() ev_tids=()
for ev in "${events[@]}"; do
  parsed="$(parse_event "$ev")" ||
    setup_error "$scenario: malformed event record" "record: [$ev]"
  read -r kind worker tid <<<"$parsed"
  ev_kinds+=("$kind")
  ev_workers+=("$worker")
  ev_tids+=("$tid")
done

# in_tids <tid> — true when the hook id is a member of the Carriers.tids record this run printed.
in_tids() {
  local want="$1" t
  for t in "${tids_arr[@]}"; do
    [ "$t" = "$want" ] && return 0
  done
  return 1
}

check_csh1() {
  declare -A hook_tid=() hook_pos=() work_tid=() work_pos=()
  local i w k t

  for ((i = 0; i < ${#ev_kinds[@]}; i++)); do
    k="${ev_kinds[i]}"
    w="${ev_workers[i]}"
    t="${ev_tids[i]}"
    case "$w" in
    2 | 3 | 4) ;;
    *) fail "an event names worker $w, outside the three started carrier lanes" \
      "record: kind=$k worker=$w tid=$t" ;;
    esac
    case "$k" in
    hook)
      [ -z "${hook_tid[$w]:-}" ] ||
        fail "more than one hook record exists for worker $w"
      hook_tid[$w]="$t"
      hook_pos[$w]="$i"
      ;;
    work)
      [ -z "${work_tid[$w]:-}" ] ||
        fail "more than one work record exists for worker $w"
      work_tid[$w]="$t"
      work_pos[$w]="$i"
      ;;
    esac
  done

  for w in 2 3 4; do
    [ -n "${hook_tid[$w]:-}" ] ||
      fail "worker $w has no start-hook record"
    [ -n "${work_tid[$w]:-}" ] ||
      fail "worker $w has no work record"
    [ "${hook_tid[$w]}" = "${work_tid[$w]}" ] ||
      fail "worker $w's hook and work records name different threads" \
        "hook tid=${hook_tid[$w]} work tid=${work_tid[$w]}"
    [ "${hook_pos[$w]}" -lt "${work_pos[$w]}" ] ||
      fail "worker $w's work record precedes its own start-hook record" \
        "hook position=${hook_pos[$w]} work position=${work_pos[$w]}"
  done

  [ "${hook_tid[2]}" != "${hook_tid[3]}" ] &&
    [ "${hook_tid[2]}" != "${hook_tid[4]}" ] &&
    [ "${hook_tid[3]}" != "${hook_tid[4]}" ] ||
    fail "the three hook records do not name three distinct threads" \
      "hook tids: ${hook_tid[2]}, ${hook_tid[3]}, ${hook_tid[4]}"

  for w in 2 3 4; do
    in_tids "${hook_tid[$w]}" ||
      fail "worker $w's hook thread is absent from Carriers.tids" \
        "hook tid=${hook_tid[$w]} tids=[${tids_list}]"
  done

  printf 'CSH1 ok: workers 2,3,4 each recorded one hook and one work event on one thread, every hook preceded its own work, the three hook threads were distinct and all are in Carriers.tids\n'
}

check_csh2() {
  declare -A hook_tid=() work_tid=()
  local i w k t

  record_is "$join_rec" error expected ||
    setup_error "$scenario: the join record is absent or not the mode's shape" \
      "record: [$join_rec]"
  local joined_error expected_error
  joined_error="$(field error "$join_rec")" ||
    setup_error "$scenario: the join record has no single nonempty error field" \
      "record: [$join_rec]"
  expected_error="$(field expected "$join_rec")" ||
    setup_error "$scenario: the join record has no single nonempty expected field" \
      "record: [$join_rec]"

  # The expected field is the render of the error the fixture's hook throws. It is the scenario's stated
  # sentinel, so the fixture itself was not mis-stated.
  [ "$expected_error" = "$sentinel" ] ||
    setup_error "$scenario: the expected join error is not the hook's own sentinel" \
      "expected=[$expected_error] sentinel=[$sentinel]"

  for ((i = 0; i < ${#ev_kinds[@]}; i++)); do
    k="${ev_kinds[i]}"
    w="${ev_workers[i]}"
    t="${ev_tids[i]}"
    case "$w" in
    0 | 1 | 2) ;;
    *) fail "an event names worker $w, outside the three started carrier lanes" \
      "record: kind=$k worker=$w tid=$t" ;;
    esac
    case "$k" in
    hook)
      [ -z "${hook_tid[$w]:-}" ] ||
        fail "more than one hook record exists for worker $w"
      hook_tid[$w]="$t"
      ;;
    work)
      [ -z "${work_tid[$w]:-}" ] ||
        fail "more than one work record exists for worker $w"
      work_tid[$w]="$t"
      ;;
    esac
  done

  for w in 0 1 2; do
    [ -n "${hook_tid[$w]:-}" ] ||
      fail "worker $w has no start-hook record"
  done

  # The throwing worker's carrier must not enter its shift, so its staged work never runs.
  [ -z "${work_tid[1]:-}" ] ||
    fail "worker 1 ran pinned work although its start hook threw" \
      "work tid=${work_tid[1]}"

  for w in 0 2; do
    [ -n "${work_tid[$w]:-}" ] ||
      fail "sibling worker $w has no work record"
    [ "${hook_tid[$w]}" = "${work_tid[$w]}" ] ||
      fail "sibling worker $w's hook and work records name different threads" \
        "hook tid=${hook_tid[$w]} work tid=${work_tid[$w]}"
  done

  [ "$joined_error" = "$expected_error" ] ||
    fail "Carriers.join did not raise the start hook's own error" \
      "join error=[$joined_error]" \
      "hook error=[$expected_error]" \
      "a teardown or sibling failure is not the hook's error"

  for w in 0 1 2; do
    in_tids "${hook_tid[$w]}" ||
      fail "worker $w's hook thread is absent from Carriers.tids" \
        "hook tid=${hook_tid[$w]} tids=[${tids_list}]"
  done

  printf 'CSH2 ok: workers 0,1,2 each recorded one hook; worker 1 threw %s and ran no work; siblings 0 and 2 each ran their own pinned work on their hook thread; join raised exactly [%s]; all three hook threads are in Carriers.tids\n' \
    "$sentinel" "$joined_error"
}

case "$scenario" in
CSH1) check_csh1 ;;
CSH2) check_csh2 ;;
esac

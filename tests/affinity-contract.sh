#!/usr/bin/env bash
#
# Per-carrier CPU affinity contract. See tests/affinity-contract.md.
#
# All three scenarios drive the public boundary — the `controls` executable — and read the structured records it
# prints. Nothing here calls a private runtime function: the boundary is that executable's stdout and exit
# status. The Lean mode records one `pin`, `refuse` or `spawn` line per observation, a `tids` line read from
# Carriers.tids, and a `skip` line when the host's allowed CPU set has fewer than two CPUs.
#
# Select the scenario, from the repository root:
#   nix develop -c bash tests/affinity-contract.sh AA1
#   nix develop -c bash tests/affinity-contract.sh AA2
#   nix develop -c bash tests/affinity-contract.sh AA3
#
# Exit status: 0 the scenario's Then holds; 1 a relation the scenario names does not hold; 2 a setup condition
# before the assertion — the executable did not build or run, the baseline header or a record is absent or
# malformed, the host exposed fewer than two CPUs and the mode printed a skip line, or the invocation was
# bounded. The watchdog only bounds a hang; a bounded wait is never the scenario's result.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
AA1 | AA2 | AA3) ;;
*)
  printf 'setup error: usage: %s AA1|AA2|AA3\n' "$0" >&2
  exit 2
  ;;
esac

# The stable refusal messages the Lean side reports, copied verbatim here. AA2 requires the caught refusal's
# render and the mode's `expected` field to equal the no-carrier message; the unavailable constant is carried
# so a platform-refusal render is never mistaken for the typed no-carrier voice.
readonly no_carrier_message="Io: the calling thread owns no carrier loop"
readonly unavailable_message="Io: CPU affinity is unavailable on this platform"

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

# parse_cpus_field <cpus> — validate a comma-separated decimal CPU-index list and print it unchanged. A
# nonempty list of decimal indices is the mode's shape; an empty, trailing-comma or non-numeric list is not.
parse_cpus_field() {
  local val="$1" cpu
  local -a arr=()
  [ -n "$val" ] || return 1
  case "$val" in
  ,* | *, | *,,*) return 1 ;;
  esac
  IFS=',' read -r -a arr <<<"$val"
  [ "${#arr[@]}" -gt 0 ] || return 1
  for cpu in "${arr[@]}"; do
    is_nat "$cpu" || return 1
  done
  printf '%s' "$val"
}

# cpus_is_single_zero <cpus> — true when the validated CPU-index list parses to exactly the one-element list 0.
cpus_is_single_zero() {
  local val="$1" cpu
  local -a arr=()
  IFS=',' read -r -a arr <<<"$val"
  [ "${#arr[@]}" -eq 1 ] || return 1
  cpu="${arr[0]}"
  is_nat "$cpu" || return 1
  [ "$cpu" = "0" ]
}

# parse_tids_record <record> — validate the tids record shape and print its comma-separated decimal thread ids.
parse_tids_record() {
  local rec="$1" list tid
  record_is "$rec" tids || return 1
  list="$(field tids "$rec")" || return 1
  case "$list" in
  ,* | *, | *,,*) return 1 ;;
  esac
  local -a arr=()
  IFS=',' read -r -a arr <<<"$list"
  [ "${#arr[@]}" -gt 0 ] || return 1
  for tid in "${arr[@]}"; do
    is_nat "$tid" || return 1
  done
  printf '%s' "$list"
}

# parse_tid_cpus_record <record> — print "tid cpus" when the record is exactly the pin/spawn shape:
# `tid=<decimal>|cpus=<comma-separated decimal indices>`, in that order.
parse_tid_cpus_record() {
  local rec="$1" tid cpus
  record_is "$rec" tid cpus || return 1
  tid="$(field tid "$rec")" || return 1
  cpus="$(field cpus "$rec")" || return 1
  is_nat "$tid" || return 1
  parse_cpus_field "$cpus" >/dev/null || return 1
  printf '%s %s' "$tid" "$cpus"
}

# in_tids <tid> — true when the thread id is a member of the tids record this run printed.
declare -a tids_arr=()
in_tids() {
  local want="$1" t
  for t in "${tids_arr[@]}"; do
    [ "$t" = "$want" ] && return 0
  done
  return 1
}

# load_tids <record> — parse the run's tids record into tids_arr, or exit 2 as a setup condition.
load_tids() {
  local rec="$1" list
  [ -n "$rec" ] ||
    setup_error "$scenario: the tids record is absent" "the invocation reached no Carriers.tids observation"
  list="$(parse_tids_record "$rec")" ||
    setup_error "$scenario: the tids record is absent or not the mode's shape" "record: [$rec]"
  tids_arr=()
  IFS=',' read -r -a tids_arr <<<"$list"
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
out="$(bounded lake exe controls --carrier-affinity "$scenario" 2>&1)" || status=$?
check_status "$status" "lake exe controls --carrier-affinity $scenario"

grep -qx 'controls for the bridge axioms' <<<"$out" ||
  setup_error "$scenario: the control executable did not print its baseline header" \
    "stdout began: $(printf '%s' "$out" | head -c 200)"

# Every record the mode produced for this scenario, in the order it printed them.
mapfile -t recs < <(grep "^carrierAffinity|scenario=$scenario|" <<<"$out" || true)
[ "${#recs[@]}" -gt 0 ] ||
  setup_error "$scenario: the control produced no carrierAffinity record" \
    "the invocation reached no observation, so nothing is asserted either way"

pins=()
spawns=()
refuses=()
skips=()
tids_rec=""
tids_seen=0
for line in "${recs[@]}"; do
  body="${line#"carrierAffinity|scenario=$scenario|"}"
  case "$body" in
  pin\|*) pins+=("${body#pin|}") ;;
  spawn\|*) spawns+=("${body#spawn|}") ;;
  refuse\|*) refuses+=("${body#refuse|}") ;;
  skip\|*) skips+=("${body#skip|}") ;;
  tids\|*)
    tids_seen=$((tids_seen + 1))
    tids_rec="${body#tids|}"
    ;;
  *) setup_error "$scenario: malformed record" "record: [$line]" ;;
  esac
done
[ "$tids_seen" -le 1 ] || setup_error "$scenario: more than one tids record"

# A host whose allowed CPU set has fewer than two CPUs makes the mode print a skip line naming the scenario and
# the reason. That is a setup condition, never a silent pass and never a scenario result.
if [ "${#skips[@]}" -gt 0 ]; then
  [ "${#skips[@]}" -eq 1 ] || setup_error "$scenario: more than one skip record"
  skip_body="${skips[0]}"
  record_is "$skip_body" cpus reason ||
    setup_error "$scenario: the skip record is not the mode's shape" "record: [$skip_body]"
  skip_cpus="$(field cpus "$skip_body")" ||
    setup_error "$scenario: the skip record has no single nonempty cpus field" "record: [$skip_body]"
  skip_reason="$(field reason "$skip_body")" ||
    setup_error "$scenario: the skip record has no single nonempty reason field" "record: [$skip_body]"
  is_nat "$skip_cpus" ||
    setup_error "$scenario: the skip record's cpus field is not a count" "record: [$skip_body]"
  setup_error "$scenario: skipped — $skip_reason" \
    "allowed CPUs: $skip_cpus (the host exposes fewer than 2 CPUs)"
fi

# parse_refuse_record <record> — print "matched message expected" when the record is exactly the refuse shape:
# `matched=<bool>|message=<render>|expected=<stable constant>`, in that order.
parse_refuse_record() {
  local rec="$1" matched message expected
  record_is "$rec" matched message expected || return 1
  matched="$(field matched "$rec")" || return 1
  message="$(field message "$rec")" || return 1
  expected="$(field expected "$rec")" || return 1
  case "$matched" in
  true | false) ;;
  *) return 1 ;;
  esac
  printf '%s\t%s\t%s' "$matched" "$message" "$expected"
}

check_aa1() {
  local pin_rec tid cpus parsed
  local matched message expected

  load_tids "$tids_rec"

  [ "${#pins[@]}" -eq 1 ] ||
    fail "expected exactly one pin record, found ${#pins[@]}" \
      "each run records the pin on the one carrier thread it started"

  pin_rec="${pins[0]}"
  parsed="$(parse_tid_cpus_record "$pin_rec")" ||
    setup_error "$scenario: malformed pin record" "record: pin|$pin_rec"
  read -r tid cpus <<<"$parsed"

  in_tids "$tid" ||
    fail "the pin record's thread is absent from Carriers.tids" \
      "pin tid=$tid tids=[$(IFS=','; printf '%s' "${tids_arr[*]}")]"

  cpus_is_single_zero "$cpus" ||
    fail "the pin record's cpus field is not exactly the list 0" \
      "pin cpus=[$cpus]"

  printf 'AA1 ok: thread %s pinned to [0] and read back [%s] on the same carrier thread, present in Carriers.tids\n' \
    "$tid" "$cpus"
}

check_aa2() {
  local refuse_rec parsed matched message expected

  [ "${#refuses[@]}" -eq 1 ] ||
    fail "expected exactly one refuse record, found ${#refuses[@]}" \
      "the off-carrier call must report its refusal once"

  refuse_rec="${refuses[0]}"
  parsed="$(parse_refuse_record "$refuse_rec")" ||
    setup_error "$scenario: malformed refuse record" "record: refuse|$refuse_rec"
  IFS=$'\t' read -r matched message expected <<<"$parsed"

  # The expected field is the mode's copy of the stable no-carrier message. It must be the same string the
  # fixture carries, so the fixture itself was not mis-stated.
  [ "$expected" = "$no_carrier_message" ] ||
    setup_error "$scenario: the expected refusal message is not the stable no-carrier message" \
      "expected=[$expected] fixture=[$no_carrier_message]"

  [ "$matched" = "true" ] ||
    fail "the off-carrier refusal did not satisfy isAffinityNoCarrier" \
      "matched=[$matched]"

  [ "$message" = "$expected" ] ||
    fail "the off-carrier refusal did not render the stable no-carrier message" \
      "message=[$message]" \
      "expected=[$expected]" \
      "a generic userError or a swallowed call is not the typed refusal"

  printf 'AA2 ok: the off-carrier verb refused with isAffinityNoCarrier=true and the stable message [%s]\n' \
    "$message"
}

check_aa3() {
  local spawn_rec parsed tid cpus
  local i
  declare -A seen=()

  load_tids "$tids_rec"

  [ "${#spawns[@]}" -eq 3 ] ||
    fail "expected exactly three spawn records, found ${#spawns[@]}" \
      "three carriers were started through the pinned start hook"

  for ((i = 0; i < ${#spawns[@]}; i++)); do
    spawn_rec="${spawns[i]}"
    parsed="$(parse_tid_cpus_record "$spawn_rec")" ||
      setup_error "$scenario: malformed spawn record" "record: spawn|$spawn_rec"
    read -r tid cpus <<<"$parsed"

    cpus_is_single_zero "$cpus" ||
      fail "a spawn record's cpus field is not exactly the list 0" \
        "spawn tid=$tid cpus=[$cpus]"

    [ -z "${seen[$tid]:-}" ] ||
      fail "two spawn records name the same carrier thread $tid" \
        "each spawned carrier reads back on its own thread"
    seen[$tid]=1

    in_tids "$tid" ||
      fail "a spawn record's thread is absent from Carriers.tids" \
        "spawn tid=$tid tids=[$(IFS=','; printf '%s' "${tids_arr[*]}")]"
  done

  printf 'AA3 ok: three started carriers each recorded one spawn read-back of [0] on its own distinct thread, all in Carriers.tids\n'
}

case "$scenario" in
AA1) check_aa1 ;;
AA2) check_aa2 ;;
AA3) check_aa3 ;;
esac

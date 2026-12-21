#!/usr/bin/env bash
#
# Paired same-session benchmark harness for the owner-origin settlement,
# owner-lane fast-path and targeted-wake change.
#
# Parameterized; prints every record to stdout and creates no files in the
# repository. Per-invocation scratch files live in a temporary directory
# outside the repository and are removed on exit.
#
# Usage:
#   bash bench/results/owner-origin-paired-harness.sh perfbench \
#     <scenario> <mode> <level> <iterations> <repeat> <cycles> \
#     <base-bin> <base-commit> <head-bin> <head-commit> \
#     [watchdog-seconds] [retries]
#   bash bench/results/owner-origin-paired-harness.sh workload \
#     <scenario> <mode> <level> <iterations> <repeat> <cycles> \
#     <base-bin> <base-commit> <head-bin> <head-commit> \
#     [watchdog-seconds] [retries]
#
# The first kind invokes perfBench with:
#   --scenario wake-owner-lane --mode cps --carriers <level> --waiters 1 \
#   --stage full --iterations <iterations> --repeat <repeat> --commit <arm>
# The second kind invokes perfWorkloads with:
#   --scenario pinned-serve --mode cps --serve-workers <level> \
#   --serve-connections 2 --serve-refused 1 --iterations <iterations> \
#   --repeat <repeat> --commit <arm>
#
# Cycles alternate base-head (odd cycles) and head-base (even cycles), one
# invocation per arm per cycle. Every invocation is bounded by `timeout
# <watchdog-seconds>`; an arm failure is reported on a pairfail line, retried
# only when the bounded retry count allows it (each failed attempt and retry is
# recorded), and never replaced by synthetic data. Derived paircycle lines
# carry the observed nsPerOp values; no timing relation, threshold or ratio is
# asserted or bounded. Exit status: 0 all arms recorded a valid record; 1 an
# invocation failed or produced a malformed record; 2 bad arguments/setup.

set -u

usage() {
  printf 'usage: %s perfbench|workload <scenario> <mode> <level> <iterations> <repeat> <cycles> <base-bin> <base-commit> <head-bin> <head-commit> [watchdog-seconds] [retries]\n' "${0##*/}" >&2
  exit 2
}

setup_error() {
  printf '%s: setup error: %s\n' "${0##*/}" "$1" >&2
  exit 2
}

sanitize() {
  printf '%s' "$1" | tr '\r\n|' '  /'
}

loadavg_triple() {
  awk '{ printf "%s/%s/%s", $1, $2, $3 }' /proc/loadavg 2>/dev/null || printf 'unknown'
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_positive_uint() {
  is_uint "$1" && [ "$1" -gt 0 ]
}

is_commit() {
  case "$1" in
    '' | *[!0123456789abcdef]*) return 1 ;;
  esac
  [ "${#1}" -ge 7 ] && [ "${#1}" -le 40 ]
}

[ "$#" -ge 11 ] || usage
kind="$1"; shift
scenario="$1"; mode="$2"; level="$3"; iterations="$4"; repeat="$5"; cycles="$6"
base_bin="$7"; base_commit="$8"; head_bin="$9"; head_commit="${10}"
watchdog_s="${11:-120}"
retries="${12:-0}"

case "$kind" in
  perfbench)
    [ "$scenario" = "wake-owner-lane" ] ||
      setup_error "perfbench harness supports only wake-owner-lane (got '$scenario')"
    ;;
  workload)
    [ "$scenario" = "pinned-serve" ] ||
      setup_error "workload harness supports only pinned-serve (got '$scenario')"
    ;;
  *) setup_error "unknown kind '$kind' (expected perfbench or workload)" ;;
esac
[ "$mode" = "cps" ] || setup_error "mode must be cps (got '$mode')"
is_positive_uint "$level" || setup_error "level must be a positive integer (got '$level')"
is_positive_uint "$iterations" || setup_error "iterations must be a positive integer (got '$iterations')"
is_positive_uint "$repeat" || setup_error "repeat must be a positive integer (got '$repeat')"
is_positive_uint "$cycles" || setup_error "cycles must be a positive integer (got '$cycles')"
is_positive_uint "$watchdog_s" || setup_error "watchdog seconds must be a positive integer (got '$watchdog_s')"
is_uint "$retries" || setup_error "retries must be a nonnegative integer (got '$retries')"
[ -f "$base_bin" ] && [ -x "$base_bin" ] || setup_error "base binary not executable: $base_bin"
[ -f "$head_bin" ] && [ -x "$head_bin" ] || setup_error "head binary not executable: $head_bin"
is_commit "$base_commit" || setup_error "base commit must be 7-40 lowercase hex characters (got '$base_commit')"
is_commit "$head_commit" || setup_error "head commit must be 7-40 lowercase hex characters (got '$head_commit')"
base_abs="$(cd "$(dirname "$base_bin")" && pwd)/$(basename "$base_bin")"
head_abs="$(cd "$(dirname "$head_bin")" && pwd)/$(basename "$head_bin")"

tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/owner-origin-paired.XXXXXX")" || setup_error "cannot create temporary directory"
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT

bin_lib_dir() {
  local bin="$1" dir
  dir="$(cd "$(dirname "$bin")" && pwd)/../lib"
  if [ -d "$dir" ]; then
    (cd "$dir" && pwd)
  fi
}

field_of_record() {
  local rec="$1" key="$2" rest tok n=0 val=""
  rest="$rec"
  while :; do
    tok="${rest%%|*}"
    case "$tok" in
      "$key="*) n=$((n + 1)); val="${tok#"$key="}" ;;
    esac
    [ "$tok" = "$rest" ] && break
    rest="${rest#*|}"
  done
  [ "$n" -eq 1 ] && printf '%s' "$val"
}

run_arm() {
  local cycle="$1" order="$2" side="$3" attempt="$4"
  local bin commit lib_dir
  if [ "$side" = "base" ]; then bin="$base_abs"; commit="$base_commit"; else bin="$head_abs"; commit="$head_commit"; fi
  lib_dir="$(bin_lib_dir "$bin")"
  local child_lib="${lib_dir:+$lib_dir}"
  if [ -n "${LD_LIBRARY_PATH:-}" ]; then
    child_lib="${child_lib:+$child_lib:}$LD_LIBRARY_PATH"
  fi
  local -a args=(--scenario "$scenario" --mode "$mode")
  if [ "$kind" = "perfbench" ]; then
    args+=(--carriers "$level" --waiters 1 --stage full)
  else
    args+=(--serve-workers "$level" --serve-connections 2 --serve-refused 1)
  fi
  args+=(--iterations "$iterations" --repeat "$repeat" --commit "$commit")
  local cmd_display="LD_LIBRARY_PATH=${child_lib:-<unset>} timeout ${watchdog_s}s $bin ${args[*]}"
  cmd_display="$(sanitize "$cmd_display")"
  local out_file="$tmpdir/out.$cycle.$side.$attempt" err_file="$tmpdir/err.$cycle.$side.$attempt"
  : >"$out_file"; : >"$err_file"
  local load_before load_after rc
  load_before="$(loadavg_triple)"
  if [ -n "$child_lib" ]; then
    LD_LIBRARY_PATH="$child_lib" timeout "${watchdog_s}s" "$bin" "${args[@]}" >"$out_file" 2>"$err_file"
  else
    env -u LD_LIBRARY_PATH timeout "${watchdog_s}s" "$bin" "${args[@]}" >"$out_file" 2>"$err_file"
  fi
  rc=$?
  load_after="$(loadavg_triple)"
  local line_count=0 raw_line="" ns=""
  mapfile -t lines <"$out_file"
  line_count="${#lines[@]}"
  if [ "$line_count" -eq 1 ]; then raw_line="${lines[0]}"; fi
  local fail_reason=""
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then fail_reason="timeout"; else fail_reason="exit-status"; fi
  elif [ "$line_count" -ne 1 ]; then
    fail_reason="record-count"
  elif [[ "$raw_line" != bench\|* ]]; then
    fail_reason="record-prefix"
  else
    local rec_commit rec_scenario rec_mode rec_iters rec_repeat rec_ns
    rec_commit="$(field_of_record "$raw_line" commit || true)"
    rec_scenario="$(field_of_record "$raw_line" scenario || true)"
    rec_mode="$(field_of_record "$raw_line" mode || true)"
    rec_iters="$(field_of_record "$raw_line" iterations || true)"
    rec_repeat="$(field_of_record "$raw_line" repeat || true)"
    rec_ns="$(field_of_record "$raw_line" nsPerOp || true)"
    [ -n "$rec_commit" ] || fail_reason="record-missing-commit"
    if [ -z "$fail_reason" ] && [ "$rec_commit" != "$commit" ]; then fail_reason="commit-mismatch"; fi
    if [ -z "$fail_reason" ] && [ "$rec_scenario" != "$scenario" ]; then fail_reason="scenario-mismatch"; fi
    if [ -z "$fail_reason" ] && [ "$rec_mode" != "$mode" ]; then fail_reason="mode-mismatch"; fi
    if [ -z "$fail_reason" ] && [ "$rec_iters" != "$iterations" ]; then fail_reason="iterations-mismatch"; fi
    if [ -z "$fail_reason" ] && [ "$rec_repeat" != "$repeat" ]; then fail_reason="repeat-mismatch"; fi
    if [ -z "$fail_reason" ] && ! is_uint "$rec_ns"; then fail_reason="record-missing-nsPerOp"; fi
    if [ -z "$fail_reason" ]; then ns="$rec_ns"; fi
  fi
  local printable_cmd="$cmd_display"
  if [ -z "$fail_reason" ]; then
    printf 'pairrun|scenario=%s|level=%s|mode=%s|iterations=%s|repeat=%s|cycle=%s|order=%s|arm=%s|attempt=%s|binary=%s|commit=%s|load_before=%s|load_after=%s|exit=%s|command=%s|nsPerOp=%s\n' \
      "$scenario" "$level" "$mode" "$iterations" "$repeat" "$cycle" "$order" "$side" "$attempt" \
      "$(sanitize "$bin")" "$commit" "$(sanitize "$load_before")" "$(sanitize "$load_after")" "$rc" "$printable_cmd" "$ns"
    printf '%s\n' "$raw_line"
    RUN_NS="$ns"
    return 0
  fi
  local err_text
  err_text="$(tail -n 3 "$err_file" 2>/dev/null | tr '\r\n' '  ')";
  err_text="$(sanitize "$err_text")"
  printf 'pairfail|scenario=%s|level=%s|mode=%s|iterations=%s|repeat=%s|cycle=%s|order=%s|arm=%s|attempt=%s|binary=%s|commit=%s|load_before=%s|load_after=%s|exit=%s|reason=%s|command=%s|stderr=%s\n' \
    "$scenario" "$level" "$mode" "$iterations" "$repeat" "$cycle" "$order" "$side" "$attempt" \
    "$(sanitize "$bin")" "$commit" "$(sanitize "$load_before")" "$(sanitize "$load_after")" "$rc" "$fail_reason" "$printable_cmd" "$err_text"
  return 1
}

printf 'pairhead|scenario=%s|level=%s|mode=%s|iterations=%s|repeat=%s|cycles=%s|watchdog_s=%s|retries=%s|base_commit=%s|head_commit=%s|base_binary=%s|head_binary=%s\n' \
  "$scenario" "$level" "$mode" "$iterations" "$repeat" "$cycles" "$watchdog_s" "$retries" \
  "$base_commit" "$head_commit" "$(sanitize "$base_abs")" "$(sanitize "$head_abs")"

failed_arms=0
completed_cycles=0
for ((cycle = 1; cycle <= cycles; cycle++)); do
  if ((cycle % 2 == 1)); then order="base-head"; sides=(base head); else order="head-base"; sides=(head base); fi
  unset cycle_ns
  declare -A cycle_ns=()
  cycle_ok=1
  for side in "${sides[@]}"; do
    attempt=0
    while :; do
      attempt=$((attempt + 1))
      RUN_NS=""
      if run_arm "$cycle" "$order" "$side" "$attempt"; then
        cycle_ns[$side]="$RUN_NS"
        break
      fi
      if ((attempt <= retries)); then
        printf 'pairretry|scenario=%s|level=%s|cycle=%s|order=%s|arm=%s|failed_attempt=%s|next_attempt=%s|retry_budget=%s\n' \
          "$scenario" "$level" "$cycle" "$order" "$side" "$attempt" "$((attempt + 1))" "$retries"
        continue
      fi
      failed_arms=$((failed_arms + 1))
      cycle_ok=0
      printf 'pairincomplete|scenario=%s|level=%s|cycle=%s|order=%s|arm=%s|attempts=%s\n' \
        "$scenario" "$level" "$cycle" "$order" "$side" "$attempt"
      break
    done
  done
  if [ "$cycle_ok" -eq 1 ]; then
    completed_cycles=$((completed_cycles + 1))
    printf 'paircycle|scenario=%s|level=%s|cycle=%s|order=%s|baseNsPerOp=%s|headNsPerOp=%s\n' \
      "$scenario" "$level" "$cycle" "$order" "${cycle_ns[base]}" "${cycle_ns[head]}"
  fi
done
printf 'pairdone|scenario=%s|level=%s|cycles=%s|completed_cycles=%s|failed_arms=%s\n' \
  "$scenario" "$level" "$cycles" "$completed_cycles" "$failed_arms"
if [ "$failed_arms" -eq 0 ]; then exit 0; else exit 1; fi

#!/usr/bin/env bash
#
# Behaviour checks for the lane benchmark contract: perfDispatch handoff-dispatch,
# handoff-matrix and native-sync scenarios, bench/dispatch.sh options/validation and the
# native-sync C-direct helper. See tests/lane-benchmark-contract.md for the scenario contract.
#
# The boundary is external: the built perfDispatch executable, bench/dispatch.sh and the helper
# built from tests/lane-benchmark/native-sync-direct.lean are invoked and their stdout, stderr
# and exit status are observed. No check calls an internal Lean entry point, reaches a network
# service or model, or uses a live clock as evidence. Timing fields are parsed for form and
# ordering only and are never bounded or compared across rows.
#
# Usage, from the repository root:
#   nix develop -c bash tests/lane-benchmark-contract.sh LB1      (also LB2-LB8)
#   nix develop -c bash tests/lane-benchmark-contract.sh base-LB1 (also base-LB2-base-LB8)
#
# base-LB1..base-LB6 run in an isolated checkout of c893760 with this fixture copied in; base-LB7
# runs in an isolated checkout of 2e95c3a; base-LB8 runs in an isolated checkout of 93e6b96. Each
# base selector emits three role records (absence-evidence, detector-validity-control,
# equivalent-exposure-check) and exits 3 when all three hold.
#
# Exit status: 0 the selected scenario holds; 1 the scenario's own Then assertion fails;
# 2 setup failure (build, missing executable/helper, scratch or watchdog timeout);
# 3 base observation established with all three roles holding.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'setup error: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

selector="${1:-}"
case "$selector" in
  LB1 | LB2 | LB3 | LB4 | LB5 | LB6 | LB7 | LB8 | base-LB1 | base-LB2 | base-LB3 | base-LB4 | base-LB5 | base-LB6 | base-LB7 | base-LB8) ;;
  *)
    printf 'usage: %s LB1|LB2|LB3|LB4|LB5|LB6|LB7|LB8|base-LB1|base-LB2|base-LB3|base-LB4|base-LB5|base-LB6|base-LB7|base-LB8\n' "$0" >&2
    exit 2
    ;;
esac

# Clear inherited driver environment knobs so each invocation runs with its explicit arguments.
while IFS='=' read -r v _; do
  case "$v" in
    BENCH_DISPATCH_*) unset "$v" ;;
  esac
done < <(env)

watchdog_seconds="${LB_WATCHDOG:-120}"
build_watchdog_seconds="${LB_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/lane-benchmark-contract.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory\n' >&2
  exit 2
}
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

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

lib_path="$repo_root/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
perf_bin="$repo_root/.lake/build/bin/perfDispatch"
base_commit="c893760"
campaign_commit_short="2e95c3a"
campaign_commit_full="2e95c3a8859c3ba7c62f70b6897ef8422eeb8346"

REQ_KEYS=(protocol repeat scenario mode iterations wallNs nsPerOp processWallMs processCpuUserMs processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore loadAfter)
HD_KEYS=(workers streams capacity burst arm path wakeMode tail dispatched completed samples p50Ns p99Ns p999Ns)
HM_KEYS=(workers streams capacity burst route handoff contention tail dispatched completed samples p50Ns p99Ns p999Ns)
NS_KEYS=(family path case waiters completed samples p50Ns p99Ns p999Ns)
MF_KEYS=(operator completed samples p50Ns p99Ns p999Ns)
DISPATCH_KEYS=(workers streams variant outcomeCell dispatched completed samples p50Ns p99Ns p999Ns)
LIFECYCLE_KEYS=(workers streams completed samples p50Ns p99Ns p999Ns)

CHECK_ERR=""
LAST_STATUS=0
LAST_OUT=""
LAST_ERR=""
LAST_LINE=""
LINES=()
run_seq=0
HELPER_BIN=""

# --- record parser and binding ---------------------------------------------------------------

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

field() {
  local rec="$1" key="$2" rest tok n=0 val=""
  rest="$rec"
  while :; do
    tok="${rest%%|*}"
    case "$tok" in
      "$key="*)
        n=$((n + 1))
        val="${tok#"$key="}"
        ;;
    esac
    if [ "$tok" = "$rest" ]; then break; fi
    rest="${rest#*|}"
  done
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    if [ "$n" -eq 0 ]; then
      [ "$k" = "bench" ] && [ "$tok" = "bench" ] || return 1
    else
      [ "$k" = "${tok%%=*}" ] || return 1
      case "$tok" in
        "$k="?*) : ;;
        *) return 1 ;;
      esac
    fi
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

_err() {
  CHECK_ERR="$*"
  return 1
}

bind_field() {
  local rec="$1" key="$2" exp="$3" got
  got="$(field "$rec" "$key")" || { _err "missing, duplicate or empty field $key"; return 1; }
  [ "$got" = "$exp" ] || { _err "$key=$got, expected $exp"; return 1; }
  return 0
}

NUM_VALUE=""

check_numeric_field() {
  local rec="$1" key="$2" got
  got="$(field "$rec" "$key")" || { _err "missing, duplicate or empty field $key"; return 1; }
  [[ "$got" =~ ^[0-9]+$ ]] || { _err "non-numeric value for $key: $got"; return 1; }
  NUM_VALUE="$got"
  return 0
}

check_common() {
  local rec="$1" scenario="$2" mode="$3" iters="$4" repeat="$5" got k p50 p99 p999
  for k in protocol repeat iterations wallNs nsPerOp processWallMs processCpuUserMs processCpuSysMs processCpuMs cores; do
    check_numeric_field "$rec" "$k" || return 1
  done
  bind_field "$rec" protocol "1" || return 1
  bind_field "$rec" scenario "$scenario" || return 1
  bind_field "$rec" mode "$mode" || return 1
  bind_field "$rec" iterations "$iters" || return 1
  bind_field "$rec" repeat "$repeat" || return 1
  for k in pinning commit kernel cpuPlatform loadBefore loadAfter; do
    got="$(field "$rec" "$k")" || { _err "missing, duplicate or empty field $k"; return 1; }
  done
  for k in p50Ns p99Ns p999Ns; do
    check_numeric_field "$rec" "$k" || return 1
  done
  p50="$(field "$rec" p50Ns)" || { _err "missing field p50Ns"; return 1; }
  p99="$(field "$rec" p99Ns)" || { _err "missing field p99Ns"; return 1; }
  p999="$(field "$rec" p999Ns)" || { _err "missing field p999Ns"; return 1; }
  if [ "$((10#$p50))" -gt "$((10#$p99))" ]; then
    _err "percentile order violated: p50Ns=$p50 > p99Ns=$p99"
    return 1
  fi
  if [ "$((10#$p99))" -gt "$((10#$p999))" ]; then
    _err "percentile order violated: p99Ns=$p99 > p999Ns=$p999"
    return 1
  fi
  return 0
}

check_record_shape() {
  local rec="$1" scenario="$2" mode="$3" iters="$4" repeat="$5"
  shift 5
  local -a extra=("$@")
  record_is "$rec" bench "${REQ_KEYS[@]}" "${extra[@]}" || {
    _err "record is not bench + required fields + optional fields (${extra[*]}) in exact order"
    return 1
  }
  check_common "$rec" "$scenario" "$mode" "$iters" "$repeat"
}

expect_hd() {
  local rec="$1" w="$2" s="$3" cap="$4" burst="$5" arm="$6" path="$7" wake="$8" tail="$9"
  local iters="${10}" repeat="${11:-1}" commit="${12:-}" k
  check_record_shape "$rec" handoff-dispatch cps "$iters" "$repeat" "${HD_KEYS[@]}" || return 1
  for k in workers streams capacity burst dispatched completed samples; do
    check_numeric_field "$rec" "$k" || return 1
  done
  bind_field "$rec" workers "$w" || return 1
  bind_field "$rec" streams "$s" || return 1
  bind_field "$rec" capacity "$cap" || return 1
  bind_field "$rec" burst "$burst" || return 1
  bind_field "$rec" arm "$arm" || return 1
  bind_field "$rec" path "$path" || return 1
  bind_field "$rec" wakeMode "$wake" || return 1
  bind_field "$rec" tail "$tail" || return 1
  bind_field "$rec" dispatched "$((iters * burst))" || return 1
  bind_field "$rec" completed "$((iters * burst))" || return 1
  bind_field "$rec" samples "$iters" || return 1
  if [ "$path" = "ffi" ]; then
    bind_field "$rec" workers 1 || return 1
    bind_field "$rec" streams 1 || return 1
    bind_field "$rec" wakeMode none || return 1
  else
    case "$wake" in
      scheduler | native-poll | external) ;;
      *) _err "public row wake mode must be scheduler|native-poll|external, got $wake"; return 1 ;;
    esac
    bind_field "$rec" wakeMode "$wake" || return 1
  fi
  if [ -n "$commit" ]; then
    bind_field "$rec" commit "$commit" || return 1
  fi
  return 0
}

expect_hm() {
  local rec="$1" w="$2" s="$3" cap="$4" burst="$5" route="$6" handoff="$7" cont="$8" tail="$9"
  local iters="${10}" repeat="${11:-1}" k gotw
  check_record_shape "$rec" handoff-matrix cps "$iters" "$repeat" "${HM_KEYS[@]}" || return 1
  for k in workers streams capacity burst contention dispatched completed samples; do
    check_numeric_field "$rec" "$k" || return 1
  done
  bind_field "$rec" workers "$w" || return 1
  bind_field "$rec" streams "$s" || return 1
  bind_field "$rec" capacity "$cap" || return 1
  bind_field "$rec" burst "$burst" || return 1
  bind_field "$rec" route "$route" || return 1
  bind_field "$rec" handoff "$handoff" || return 1
  bind_field "$rec" contention "$cont" || return 1
  bind_field "$rec" tail "$tail" || return 1
  bind_field "$rec" dispatched "$((iters * burst))" || return 1
  bind_field "$rec" completed "$((iters * burst))" || return 1
  bind_field "$rec" samples "$iters" || return 1
  gotw="$(field "$rec" workers)" || return 1
  if [ "$((10#$gotw))" -lt 2 ]; then
    _err "handoff-matrix workers must be >= 2, got $gotw"
    return 1
  fi
  case "$cont" in
    0 | 1) ;;
    *) _err "handoff-matrix contention must be 0 or 1, got $cont"; return 1 ;;
  esac
  return 0
}

expect_ns() {
  local rec="$1" fam="$2" path="$3" casev="$4" waiters="$5" iters="$6" mode="$7" repeat="${8:-1}" k gotw
  check_record_shape "$rec" native-sync "$mode" "$iters" "$repeat" "${NS_KEYS[@]}" || return 1
  case "$mode" in
    async | cps) ;;
    *) _err "native-sync mode must be async or cps, got $mode"; return 1 ;;
  esac
  for k in waiters completed samples; do
    check_numeric_field "$rec" "$k" || return 1
  done
  bind_field "$rec" family "$fam" || return 1
  bind_field "$rec" path "$path" || return 1
  bind_field "$rec" case "$casev" || return 1
  bind_field "$rec" waiters "$waiters" || return 1
  bind_field "$rec" completed "$iters" || return 1
  bind_field "$rec" samples "$iters" || return 1
  gotw="$(field "$rec" waiters)" || return 1
  if [ "$((10#$gotw))" -lt 1 ]; then
    _err "native-sync waiters must be positive, got $gotw"
    return 1
  fi
  return 0
}

expect_mf() {
  local rec="$1" op="$2" iters="$3" mode="$4" repeat="${5:-1}" k
  check_record_shape "$rec" machine-fastpath "$mode" "$iters" "$repeat" "${MF_KEYS[@]}" || return 1
  case "$mode" in
    async | cps | direct) ;;
    *) _err "machine-fastpath mode must be async, cps or direct, got $mode"; return 1 ;;
  esac
  case "$op" in
    spawn | select | channel | timer) ;;
    *) _err "machine-fastpath operator must be spawn, select, channel or timer, got $op"; return 1 ;;
  esac
  for k in completed samples; do
    check_numeric_field "$rec" "$k" || return 1
  done
  bind_field "$rec" operator "$op" || return 1
  bind_field "$rec" completed "$iters" || return 1
  bind_field "$rec" samples "$iters" || return 1
  return 0
}

expect_dispatch() {
  local rec="$1" w="$2" s="$3" variant="$4" outcome="$5" iters="$6" repeat="${7:-1}" k
  check_record_shape "$rec" dispatch cps "$iters" "$repeat" "${DISPATCH_KEYS[@]}" || return 1
  for k in workers streams dispatched completed samples; do
    check_numeric_field "$rec" "$k" || return 1
  done
  bind_field "$rec" workers "$w" || return 1
  bind_field "$rec" streams "$s" || return 1
  bind_field "$rec" variant "$variant" || return 1
  bind_field "$rec" outcomeCell "$outcome" || return 1
  bind_field "$rec" dispatched "$iters" || return 1
  bind_field "$rec" completed "$iters" || return 1
  bind_field "$rec" samples "$iters" || return 1
  return 0
}

expect_lifecycle() {
  local rec="$1" scenario="$2" w="$3" s="$4" iters="$5" repeat="${6:-1}" k
  check_record_shape "$rec" "$scenario" cps "$iters" "$repeat" "${LIFECYCLE_KEYS[@]}" || return 1
  for k in workers streams completed samples; do
    check_numeric_field "$rec" "$k" || return 1
  done
  bind_field "$rec" workers "$w" || return 1
  bind_field "$rec" streams "$s" || return 1
  bind_field "$rec" completed "$iters" || return 1
  bind_field "$rec" samples "$iters" || return 1
  return 0
}

# --- invocation and output checks -------------------------------------------------------------

run_with_limit() {
  local limit="$1"
  shift
  run_seq=$((run_seq + 1))
  LAST_OUT="$tmp/run.$run_seq.out"
  LAST_ERR="$tmp/run.$run_seq.err"
  : >"$LAST_OUT"
  : >"$LAST_ERR"
  LAST_STATUS=0
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=5 "$limit" "$@" >"$LAST_OUT" 2>"$LAST_ERR" </dev/null || LAST_STATUS=$?
  else
    "$@" >"$LAST_OUT" 2>"$LAST_ERR" </dev/null || LAST_STATUS=$?
  fi
  if [ "$LAST_STATUS" -eq 124 ] || [ "$LAST_STATUS" -eq 137 ]; then
    setup_error "watchdog: command did not finish within ${limit}s: $*"
  fi
}

run_bounded() {
  run_with_limit "$watchdog_seconds" "$@"
}

build_perf_dispatch() {
  command -v lake >/dev/null 2>&1 || setup_error "lake is not on PATH; run through nix develop -c bash tests/lane-benchmark-contract.sh <selector>"
  run_with_limit "$build_watchdog_seconds" lake build perfDispatch
  if [ "$LAST_STATUS" -ne 0 ]; then
    setup_error "lake build perfDispatch failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  fi
  [ -x "$perf_bin" ] || setup_error "perfDispatch executable missing at $perf_bin"
}

run_exec() {
  run_bounded env LD_LIBRARY_PATH="$lib_path" "$perf_bin" "$@"
}

run_driver_sel() {
  run_bounded bash bench/dispatch.sh "$@" --pin-cpus none --binary "$perf_bin"
}

require_exit() {
  local ctx="$1" exp="$2"
  if [ "$LAST_STATUS" -ne "$exp" ]; then
    then_failed "$ctx Then: expected exit $exp, got $LAST_STATUS" \
      "stdout=[$(head -n 5 "$LAST_OUT")]" "stderr=[$(tail -n 5 "$LAST_ERR")]"
  fi
}

assert_empty_stdout() {
  local ctx="$1"
  if [ -s "$LAST_OUT" ]; then
    then_failed "$ctx Then: refusal must print no bytes on stdout" "stdout=[$(head -n 5 "$LAST_OUT")]"
  fi
}

assert_stderr_re() {
  local ctx="$1" re="$2"
  if [ ! -s "$LAST_ERR" ]; then
    then_failed "$ctx Then: refusal must print a diagnostic on stderr" "stderr is empty"
  fi
  if ! grep -Eiq -- "$re" "$LAST_ERR"; then
    then_failed "$ctx Then: stderr does not name the rejected option, pair or value" \
      "expected_regex=$re" "stderr=[$(head -n 5 "$LAST_ERR")]"
  fi
}

assert_stderr_contains() {
  local ctx="$1" text="$2"
  if ! grep -Fq -- "$text" "$LAST_ERR"; then
    then_failed "$ctx Then: stderr is missing expected diagnostic text" \
      "expected_text=$text" "stderr=[$(head -n 8 "$LAST_ERR")]"
  fi
}

require_one_record() {
  local ctx="$1" n
  n=$(wc -l <"$LAST_OUT" | tr -d ' ')
  if [ "$n" -ne 1 ]; then
    then_failed "$ctx Then: expected exactly one record line on stdout" \
      "stdout_lines=$n" "stdout=[$(head -n 5 "$LAST_OUT")]" "stderr=[$(tail -n 5 "$LAST_ERR")]"
  fi
  LAST_LINE="$(sed -n '1p' "$LAST_OUT")"
  case "$LAST_LINE" in
    bench\|*) ;;
    *) then_failed "$ctx Then: stdout line is not a bench record" "line=[$LAST_LINE]" ;;
  esac
}

require_records() {
  local ctx="$1" exp="$2" n i
  n=$(wc -l <"$LAST_OUT" | tr -d ' ')
  if [ "$n" -ne "$exp" ]; then
    then_failed "$ctx Then: expected $exp record lines on stdout" \
      "stdout_lines=$n" "stdout=[$(head -n 8 "$LAST_OUT")]" "stderr=[$(tail -n 8 "$LAST_ERR")]"
  fi
  mapfile -t LINES <"$LAST_OUT"
  i=0
  while [ "$i" -lt "${#LINES[@]}" ]; do
    case "${LINES[$i]}" in
      bench\|*) ;;
      *) then_failed "$ctx Then: stdout line $((i + 1)) is not a bench record" "line=[${LINES[$i]}]" ;;
    esac
    i=$((i + 1))
  done
}

assert_hd_line() {
  local idx="$1" ctx="$2"
  shift 2
  expect_hd "${LINES[$idx]}" "$@" || then_failed "$ctx Then: record $idx contract violated" "$CHECK_ERR" "record=[${LINES[$idx]}]"
}

assert_hm_line() {
  local idx="$1" ctx="$2"
  shift 2
  expect_hm "${LINES[$idx]}" "$@" || then_failed "$ctx Then: record $idx contract violated" "$CHECK_ERR" "record=[${LINES[$idx]}]"
}

assert_ns_line() {
  local idx="$1" ctx="$2"
  shift 2
  expect_ns "${LINES[$idx]}" "$@" || then_failed "$ctx Then: record $idx contract violated" "$CHECK_ERR" "record=[${LINES[$idx]}]"
}

assert_mf_line() {
  local idx="$1" ctx="$2"
  shift 2
  expect_mf "${LINES[$idx]}" "$@" || then_failed "$ctx Then: record $idx contract violated" "$CHECK_ERR" "record=[${LINES[$idx]}]"
}

assert_dispatch_line() {
  local idx="$1" ctx="$2"
  shift 2
  expect_dispatch "${LINES[$idx]}" "$@" || then_failed "$ctx Then: record $idx contract violated" "$CHECK_ERR" "record=[${LINES[$idx]}]"
}

assert_lifecycle_line() {
  local idx="$1" ctx="$2"
  shift 2
  expect_lifecycle "${LINES[$idx]}" "$@" || then_failed "$ctx Then: record $idx contract violated" "$CHECK_ERR" "record=[${LINES[$idx]}]"
}

expect_exec_refusal() {
  local ctx="$1" re="$2"
  shift 2
  run_exec "$@"
  require_exit "$ctx" 2
  assert_empty_stdout "$ctx"
  assert_stderr_re "$ctx" "$re"
}

expect_driver_refusal() {
  local ctx="$1" re="$2"
  shift 2
  run_driver_sel "$@"
  require_exit "$ctx" 2
  assert_empty_stdout "$ctx"
  assert_stderr_re "$ctx" "$re"
}

hd_direct_row() {
  local ctx="$1" w="$2" s="$3" cap="$4" burst="$5" arm="$6" path="$7" wake="$8" tail="$9" iters="${10}"
  local -a args=(--scenario handoff-dispatch --mode cps --iterations "$iters" --workers "$w" --streams "$s" --capacity "$cap" --burst "$burst" --arm "$arm" --path "$path" --tail "$tail")
  if [ "$path" = "public" ]; then args+=(--wake "$wake"); fi
  run_exec "${args[@]}"
  require_exit "$ctx" 0
  require_one_record "$ctx"
  expect_hd "$LAST_LINE" "$w" "$s" "$cap" "$burst" "$arm" "$path" "$wake" "$tail" "$iters" ||
    then_failed "$ctx Then: record contract violated" "$CHECK_ERR" "record=[$LAST_LINE]"
}

hm_direct_row() {
  local ctx="$1" w="$2" s="$3" cap="$4" burst="$5" route="$6" handoff="$7" cont="$8" tail="$9" iters="${10}"
  run_exec --scenario handoff-matrix --mode cps --iterations "$iters" --workers "$w" --streams "$s" \
    --capacity "$cap" --burst "$burst" --route "$route" --handoff "$handoff" --contention "$cont" --tail "$tail"
  require_exit "$ctx" 0
  require_one_record "$ctx"
  expect_hm "$LAST_LINE" "$w" "$s" "$cap" "$burst" "$route" "$handoff" "$cont" "$tail" "$iters" ||
    then_failed "$ctx Then: record contract violated" "$CHECK_ERR" "record=[$LAST_LINE]"
}

ns_direct_row() {
  local ctx="$1" fam="$2" casev="$3" waiters="$4" iters="$5" mode="$6"
  run_exec --scenario native-sync --mode "$mode" --iterations "$iters" --family "$fam" --case "$casev" --waiters "$waiters"
  require_exit "$ctx" 0
  require_one_record "$ctx"
  expect_ns "$LAST_LINE" "$fam" public "$casev" "$waiters" "$iters" "$mode" ||
    then_failed "$ctx Then: record contract violated" "$CHECK_ERR" "record=[$LAST_LINE]"
}

# --- LB1 — handoff-dispatch grammar, axes and values -----------------------------------------

run_LB1() {
  build_perf_dispatch
  local iters=4

  hd_direct_row "LB1 public scheduler spsc cap1 b1 w1 s1 none" 1 1 1 1 spsc public scheduler none "$iters"
  hd_direct_row "LB1 public scheduler spsc cap8 b8 w2 s2 close" 2 2 8 8 spsc public scheduler close "$iters"
  hd_direct_row "LB1 public scheduler spsc cap64 b1 w1 s1 drain" 1 1 64 1 spsc public scheduler drain "$iters"
  hd_direct_row "LB1 public scheduler spsc cap256 b1 w1 s1 cancel" 1 1 256 1 spsc public scheduler cancel "$iters"
  hd_direct_row "LB1 public scheduler mpsc cap1 b1 w1 s1 none" 1 1 1 1 mpsc public scheduler none "$iters"
  hd_direct_row "LB1 public scheduler mpsc cap8 b8 w2 s2 close" 2 2 8 8 mpsc public scheduler close "$iters"
  hd_direct_row "LB1 public scheduler mpsc cap64 b1 w1 s1 drain" 1 1 64 1 mpsc public scheduler drain "$iters"
  hd_direct_row "LB1 public scheduler channel cap1 b1 w1 s1 none" 1 1 1 1 channel public scheduler none "$iters"
  hd_direct_row "LB1 public scheduler channel cap8 b8 w2 s2 close" 2 2 8 8 channel public scheduler close "$iters"
  hd_direct_row "LB1 public scheduler channel cap64 b1 w1 s1 drain" 1 1 64 1 channel public scheduler drain "$iters"
  hd_direct_row "LB1 public scheduler home cap1 b1 w1 s1 none" 1 1 1 1 home public scheduler none "$iters"
  hd_direct_row "LB1 public scheduler home cap8 b8 w2 s2 close" 2 2 8 8 home public scheduler close "$iters"

  hd_direct_row "LB1 public native-poll spsc cap8 b1 w1 s1 none" 1 1 8 1 spsc public native-poll none "$iters"
  hd_direct_row "LB1 public native-poll spsc cap8 b8 w1 s1 close" 1 1 8 8 spsc public native-poll close "$iters"
  hd_direct_row "LB1 public native-poll spsc cap64 b1 w1 s1 drain" 1 1 64 1 spsc public native-poll drain "$iters"
  hd_direct_row "LB1 public native-poll spsc cap1 b1 w1 s1 cancel" 1 1 1 1 spsc public native-poll cancel "$iters"
  hd_direct_row "LB1 public native-poll mpsc cap8 b1 w1 s1 none" 1 1 8 1 mpsc public native-poll none "$iters"
  hd_direct_row "LB1 public native-poll mpsc cap8 b8 w1 s1 close" 1 1 8 8 mpsc public native-poll close "$iters"
  hd_direct_row "LB1 public native-poll mpsc cap64 b1 w1 s1 drain" 1 1 64 1 mpsc public native-poll drain "$iters"
  hd_direct_row "LB1 public native-poll channel cap8 b1 w1 s1 none" 1 1 8 1 channel public native-poll none "$iters"
  hd_direct_row "LB1 public native-poll channel cap8 b8 w1 s1 close" 1 1 8 8 channel public native-poll close "$iters"
  hd_direct_row "LB1 public native-poll channel cap64 b1 w1 s1 drain" 1 1 64 1 channel public native-poll drain "$iters"

  hd_direct_row "LB1 public external spsc cap8 b1 w1 s1 none" 1 1 8 1 spsc public external none "$iters"
  hd_direct_row "LB1 public external spsc cap8 b8 w2 s2 close" 2 2 8 8 spsc public external close "$iters"
  hd_direct_row "LB1 public external spsc cap64 b1 w1 s1 drain" 1 1 64 1 spsc public external drain "$iters"
  hd_direct_row "LB1 public external spsc cap256 b1 w1 s1 cancel" 1 1 256 1 spsc public external cancel "$iters"
  hd_direct_row "LB1 public external mpsc cap8 b1 w1 s1 none" 1 1 8 1 mpsc public external none "$iters"
  hd_direct_row "LB1 public external mpsc cap8 b8 w2 s2 close" 2 2 8 8 mpsc public external close "$iters"
  hd_direct_row "LB1 public external mpsc cap64 b1 w1 s1 drain" 1 1 64 1 mpsc public external drain "$iters"
  hd_direct_row "LB1 public external channel cap8 b1 w1 s1 none" 1 1 8 1 channel public external none "$iters"
  hd_direct_row "LB1 public external channel cap8 b8 w2 s2 close" 2 2 8 8 channel public external close "$iters"
  hd_direct_row "LB1 public external channel cap64 b1 w1 s1 drain" 1 1 64 1 channel public external drain "$iters"

  hd_direct_row "LB1 ffi spsc cap1 b1 none" 1 1 1 1 spsc ffi none none "$iters"
  hd_direct_row "LB1 ffi spsc cap8 b8 close" 1 1 8 8 spsc ffi none close "$iters"
  hd_direct_row "LB1 ffi spsc cap64 b1 drain" 1 1 64 1 spsc ffi none drain "$iters"
  hd_direct_row "LB1 ffi spsc cap256 b1 cancel" 1 1 256 1 spsc ffi none cancel "$iters"
  hd_direct_row "LB1 ffi mpsc cap1 b1 none" 1 1 1 1 mpsc ffi none none "$iters"
  hd_direct_row "LB1 ffi mpsc cap8 b8 close" 1 1 8 8 mpsc ffi none close "$iters"
  hd_direct_row "LB1 ffi mpsc cap64 b1 drain" 1 1 64 1 mpsc ffi none drain "$iters"
  hd_direct_row "LB1 ffi channel cap1 b1 none" 1 1 1 1 channel ffi none none "$iters"
  hd_direct_row "LB1 ffi channel cap8 b8 close" 1 1 8 8 channel ffi none close "$iters"
  hd_direct_row "LB1 ffi channel cap64 b1 drain" 1 1 64 1 channel ffi none drain "$iters"

  expect_exec_refusal "LB1 refusal spsc capacity 3" 'power of two' --scenario handoff-dispatch --mode cps --iterations "$iters" --arm spsc --capacity 3
  expect_exec_refusal "LB1 refusal ffi home" 'FFI.*arm home' --scenario handoff-dispatch --mode cps --iterations "$iters" --path ffi --arm home
  expect_exec_refusal "LB1 refusal ffi workers 2" 'workers 1' --scenario handoff-dispatch --mode cps --iterations "$iters" --path ffi --workers 2
  expect_exec_refusal "LB1 refusal ffi streams 2" 'streams 1' --scenario handoff-dispatch --mode cps --iterations "$iters" --path ffi --streams 2
  expect_exec_refusal "LB1 refusal ffi wake" '--wake.*ffi' --scenario handoff-dispatch --mode cps --iterations "$iters" --path ffi --wake scheduler
  expect_exec_refusal "LB1 refusal native-poll home" 'arm home.*native-poll' --scenario handoff-dispatch --mode cps --iterations "$iters" --wake native-poll --arm home
  expect_exec_refusal "LB1 refusal external home" 'arm home.*external' --scenario handoff-dispatch --mode cps --iterations "$iters" --wake external --arm home
  expect_exec_refusal "LB1 refusal drain home" "tail 'drain'.*arm 'home'" --scenario handoff-dispatch --mode cps --iterations "$iters" --tail drain --arm home
  expect_exec_refusal "LB1 refusal cancel mpsc" "tail 'cancel'.*arm 'mpsc'" --scenario handoff-dispatch --mode cps --iterations "$iters" --tail cancel --arm mpsc
  expect_exec_refusal "LB1 refusal cancel channel" "tail 'cancel'.*arm 'channel'" --scenario handoff-dispatch --mode cps --iterations "$iters" --tail cancel --arm channel
  expect_exec_refusal "LB1 refusal ffi external wake" '--wake.*ffi' --scenario handoff-dispatch --mode cps --iterations "$iters" --path ffi --wake external

  run_driver_sel --scenario handoff-dispatch --lane-path public --arm spsc --wake scheduler,external --capacity 8 --burst 1 --tail none --iterations "$iters"
  require_exit "LB1 driver wake order" 0
  require_records "LB1 driver wake order" 2
  assert_hd_line 0 "LB1 driver wake order" 1 1 8 1 spsc public scheduler none "$iters"
  assert_hd_line 1 "LB1 driver wake order" 1 1 8 1 spsc public external none "$iters"

  run_driver_sel --scenario handoff-dispatch --lane-path public --arm spsc --wake scheduler --tail none,close,drain,cancel --capacity 8 --burst 1 --iterations "$iters"
  require_exit "LB1 driver spsc tail sequence" 0
  require_records "LB1 driver spsc tail sequence" 4
  assert_hd_line 0 "LB1 driver spsc tail sequence" 1 1 8 1 spsc public scheduler none "$iters"
  assert_hd_line 1 "LB1 driver spsc tail sequence" 1 1 8 1 spsc public scheduler close "$iters"
  assert_hd_line 2 "LB1 driver spsc tail sequence" 1 1 8 1 spsc public scheduler drain "$iters"
  assert_hd_line 3 "LB1 driver spsc tail sequence" 1 1 8 1 spsc public scheduler cancel "$iters"

  run_driver_sel --scenario handoff-dispatch --lane-path public --arm mpsc --wake scheduler --tail none,close,drain --capacity 8 --burst 1 --iterations "$iters"
  require_exit "LB1 driver mpsc tails" 0
  require_records "LB1 driver mpsc tails" 3
  assert_hd_line 0 "LB1 driver mpsc tails" 1 1 8 1 mpsc public scheduler none "$iters"
  assert_hd_line 1 "LB1 driver mpsc tails" 1 1 8 1 mpsc public scheduler close "$iters"
  assert_hd_line 2 "LB1 driver mpsc tails" 1 1 8 1 mpsc public scheduler drain "$iters"

  run_driver_sel --scenario handoff-dispatch --lane-path public --arm home --wake scheduler --tail none,close --capacity 8 --burst 1 --iterations "$iters"
  require_exit "LB1 driver home tails" 0
  require_records "LB1 driver home tails" 2
  assert_hd_line 0 "LB1 driver home tails" 1 1 8 1 home public scheduler none "$iters"
  assert_hd_line 1 "LB1 driver home tails" 1 1 8 1 home public scheduler close "$iters"

  run_driver_sel --scenario handoff-dispatch --lane-path public --arm channel --wake all --tail none --capacity 8 --burst 1 --iterations "$iters"
  require_exit "LB1 driver wake all" 0
  require_records "LB1 driver wake all" 3
  assert_hd_line 0 "LB1 driver wake all" 1 1 8 1 channel public scheduler none "$iters"
  assert_hd_line 1 "LB1 driver wake all" 1 1 8 1 channel public native-poll none "$iters"
  assert_hd_line 2 "LB1 driver wake all" 1 1 8 1 channel public external none "$iters"

  run_driver_sel --scenario handoff-dispatch --lane-path all --arm spsc --wake scheduler --capacity 8 --burst 1 --tail none --iterations "$iters"
  require_exit "LB1 driver lane-path all" 0
  require_records "LB1 driver lane-path all" 2
  assert_hd_line 0 "LB1 driver lane-path all" 1 1 8 1 spsc public scheduler none "$iters"
  assert_hd_line 1 "LB1 driver lane-path all" 1 1 8 1 spsc ffi none none "$iters"

  run_driver_sel --scenario handoff-dispatch --lane-path ffi --arm spsc,mpsc --capacity 8 --burst 1 --tail none --iterations "$iters"
  require_exit "LB1 driver ffi arms" 0
  require_records "LB1 driver ffi arms" 2
  assert_hd_line 0 "LB1 driver ffi arms" 1 1 8 1 spsc ffi none none "$iters"
  assert_hd_line 1 "LB1 driver ffi arms" 1 1 8 1 mpsc ffi none none "$iters"

  run_driver_sel --scenario handoff-dispatch --lane-path public --arm spsc --wake scheduler --capacity 1,8 --burst 1,8 --tail none --iterations "$iters"
  require_exit "LB1 driver capacity burst order" 0
  require_records "LB1 driver capacity burst order" 4
  assert_hd_line 0 "LB1 driver capacity burst order" 1 1 1 1 spsc public scheduler none "$iters"
  assert_hd_line 1 "LB1 driver capacity burst order" 1 1 1 8 spsc public scheduler none "$iters"
  assert_hd_line 2 "LB1 driver capacity burst order" 1 1 8 1 spsc public scheduler none "$iters"
  assert_hd_line 3 "LB1 driver capacity burst order" 1 1 8 8 spsc public scheduler none "$iters"

  run_driver_sel --scenario handoff-dispatch --arm home --wake all --tail none --capacity 8 --burst 1 --iterations "$iters"
  require_exit "LB1 driver wake-all filter" 0
  require_records "LB1 driver wake-all filter" 1
  assert_hd_line 0 "LB1 driver wake-all filter" 1 1 8 1 home public scheduler none "$iters"
  assert_stderr_contains "LB1 driver wake-all filter" 'skipping handoff-dispatch arm=home wake=native-poll'
  assert_stderr_contains "LB1 driver wake-all filter" 'skipping handoff-dispatch arm=home wake=external'

  local csha=b218contract01
  run_driver_sel --scenario handoff-dispatch --lane-path public --arm channel --wake scheduler,external --tail none --capacity 8 --burst 1 --iterations "$iters" --commit "$csha"
  require_exit "LB1 driver commit binding" 0
  require_records "LB1 driver commit binding" 2
  assert_hd_line 0 "LB1 driver commit binding" 1 1 8 1 channel public scheduler none "$iters" 1 "$csha"
  assert_hd_line 1 "LB1 driver commit binding" 1 1 8 1 channel public external none "$iters" 1 "$csha"

  expect_driver_refusal "LB1 driver refusal ffi home" 'FFI.*arm home' --scenario handoff-dispatch --arm home --lane-path ffi --iterations "$iters"
  expect_driver_refusal "LB1 driver refusal external home" 'arm home.*external' --scenario handoff-dispatch --arm home --wake external --iterations "$iters"
  expect_driver_refusal "LB1 driver refusal cancel channel" "tail 'cancel'.*arm 'channel'" --scenario handoff-dispatch --arm channel --tail cancel --iterations "$iters"
  expect_driver_refusal "LB1 driver refusal spsc capacity 3" 'power of two' --scenario handoff-dispatch --arm spsc --capacity 3 --iterations "$iters"
}

# --- LB2 — handoff-matrix grammar, routes, handoffs, contention and tails ----------------------

run_LB2() {
  build_perf_dispatch
  local iters=4

  hm_direct_row "LB2 pinned-to-shared inline cap1 b1 w2 s1 c0 none" 2 1 1 1 pinned-to-shared inline 0 none "$iters"
  hm_direct_row "LB2 pinned-to-shared inline cap8 b8 w4 s2 c1 none" 4 2 8 8 pinned-to-shared inline 1 none "$iters"
  hm_direct_row "LB2 pinned-to-shared inline cap64 b1 w2 s1 c0 none" 2 1 64 1 pinned-to-shared inline 0 none "$iters"
  hm_direct_row "LB2 pinned-to-shared inline cap256 b1 w2 s1 c1 none" 2 1 256 1 pinned-to-shared inline 1 none "$iters"
  hm_direct_row "LB2 pinned-to-shared shared cap8 b1 w2 s1 c0 none" 2 1 8 1 pinned-to-shared shared 0 none "$iters"
  hm_direct_row "LB2 pinned-to-shared shared cap8 b8 w4 s2 c1 none" 4 2 8 8 pinned-to-shared shared 1 none "$iters"
  hm_direct_row "LB2 pinned-to-shared shared cap64 b1 w2 s1 c1 none" 2 1 64 1 pinned-to-shared shared 1 none "$iters"
  hm_direct_row "LB2 pinned-to-shared shared cap256 b1 w2 s2 c0 none" 2 2 256 1 pinned-to-shared shared 0 none "$iters"

  hm_direct_row "LB2 shared-to-pinned mailbox cap1 b1 w2 s1 c0 none" 2 1 1 1 shared-to-pinned mailbox 0 none "$iters"
  hm_direct_row "LB2 shared-to-pinned mailbox cap8 b8 w4 s2 c1 close" 4 2 8 8 shared-to-pinned mailbox 1 close "$iters"
  hm_direct_row "LB2 shared-to-pinned mailbox cap64 b1 w2 s1 c0 none" 2 1 64 1 shared-to-pinned mailbox 0 none "$iters"
  hm_direct_row "LB2 shared-to-pinned mailbox cap8 b1 w2 s1 c1 close" 2 1 8 1 shared-to-pinned mailbox 1 close "$iters"
  hm_direct_row "LB2 shared-to-pinned spsc cap1 b1 w2 s1 c0 none" 2 1 1 1 shared-to-pinned spsc 0 none "$iters"
  hm_direct_row "LB2 shared-to-pinned spsc cap8 b8 w4 s2 c1 close" 4 2 8 8 shared-to-pinned spsc 1 close "$iters"
  hm_direct_row "LB2 shared-to-pinned spsc cap64 b1 w2 s1 c0 drain" 2 1 64 1 shared-to-pinned spsc 0 drain "$iters"
  hm_direct_row "LB2 shared-to-pinned spsc cap256 b1 w2 s1 c1 cancel" 2 1 256 1 shared-to-pinned spsc 1 cancel "$iters"
  hm_direct_row "LB2 shared-to-pinned spsc cap8 b1 w2 s1 c0 none" 2 1 8 1 shared-to-pinned spsc 0 none "$iters"
  hm_direct_row "LB2 shared-to-pinned mpsc cap1 b1 w2 s1 c0 none" 2 1 1 1 shared-to-pinned mpsc 0 none "$iters"
  hm_direct_row "LB2 shared-to-pinned mpsc cap8 b8 w4 s2 c1 close" 4 2 8 8 shared-to-pinned mpsc 1 close "$iters"
  hm_direct_row "LB2 shared-to-pinned mpsc cap64 b1 w2 s1 c0 drain" 2 1 64 1 shared-to-pinned mpsc 0 drain "$iters"
  hm_direct_row "LB2 shared-to-pinned mpsc cap8 b1 w2 s1 c1 none" 2 1 8 1 shared-to-pinned mpsc 1 none "$iters"

  hm_direct_row "LB2 external inline cap8 b1 w2 s1 c0 none" 2 1 8 1 external inline 0 none "$iters"
  hm_direct_row "LB2 external inline cap8 b8 w4 s2 c1 none" 4 2 8 8 external inline 1 none "$iters"
  hm_direct_row "LB2 external inline cap64 b1 w2 s1 c1 none" 2 1 64 1 external inline 1 none "$iters"
  hm_direct_row "LB2 external spsc cap1 b1 w2 s1 c0 none" 2 1 1 1 external spsc 0 none "$iters"
  hm_direct_row "LB2 external spsc cap8 b8 w4 s2 c1 close" 4 2 8 8 external spsc 1 close "$iters"
  hm_direct_row "LB2 external spsc cap64 b1 w2 s1 c0 drain" 2 1 64 1 external spsc 0 drain "$iters"
  hm_direct_row "LB2 external spsc cap256 b1 w2 s1 c1 cancel" 2 1 256 1 external spsc 1 cancel "$iters"
  hm_direct_row "LB2 external spsc cap8 b1 w2 s1 c0 none" 2 1 8 1 external spsc 0 none "$iters"
  hm_direct_row "LB2 external mpsc cap1 b1 w2 s1 c0 none" 2 1 1 1 external mpsc 0 none "$iters"
  hm_direct_row "LB2 external mpsc cap8 b8 w4 s2 c1 close" 4 2 8 8 external mpsc 1 close "$iters"
  hm_direct_row "LB2 external mpsc cap64 b1 w2 s1 c0 drain" 2 1 64 1 external mpsc 0 drain "$iters"
  hm_direct_row "LB2 external mpsc cap8 b1 w2 s1 c1 none" 2 1 8 1 external mpsc 1 none "$iters"

  expect_exec_refusal "LB2 refusal p2s spsc" "handoff 'spsc'.*pinned-to-shared" --scenario handoff-matrix --mode cps --iterations "$iters" --route pinned-to-shared --handoff spsc
  expect_exec_refusal "LB2 refusal s2p inline" "handoff 'inline'.*shared-to-pinned" --scenario handoff-matrix --mode cps --iterations "$iters" --route shared-to-pinned --handoff inline
  expect_exec_refusal "LB2 refusal s2p shared" "handoff 'shared'.*shared-to-pinned" --scenario handoff-matrix --mode cps --iterations "$iters" --route shared-to-pinned --handoff shared
  expect_exec_refusal "LB2 refusal external mailbox" "handoff 'mailbox'.*external" --scenario handoff-matrix --mode cps --iterations "$iters" --route external --handoff mailbox
  expect_exec_refusal "LB2 refusal external shared" "handoff 'shared'.*external" --scenario handoff-matrix --mode cps --iterations "$iters" --route external --handoff shared
  expect_exec_refusal "LB2 refusal workers 1" 'workers >= 2' --scenario handoff-matrix --mode cps --iterations "$iters" --workers 1
  expect_exec_refusal "LB2 refusal inline close" "tail 'close'.*handoff 'inline'" --scenario handoff-matrix --mode cps --iterations "$iters" --route pinned-to-shared --handoff inline --tail close
  expect_exec_refusal "LB2 refusal shared drain" "tail 'drain'.*handoff 'shared'" --scenario handoff-matrix --mode cps --iterations "$iters" --route pinned-to-shared --handoff shared --tail drain
  expect_exec_refusal "LB2 refusal mailbox drain" "tail 'drain'.*handoff 'mailbox'" --scenario handoff-matrix --mode cps --iterations "$iters" --route shared-to-pinned --handoff mailbox --tail drain
  expect_exec_refusal "LB2 refusal mailbox cancel" "tail 'cancel'.*handoff 'mailbox'" --scenario handoff-matrix --mode cps --iterations "$iters" --route shared-to-pinned --handoff mailbox --tail cancel
  expect_exec_refusal "LB2 refusal mpsc cancel" "tail 'cancel'.*handoff 'mpsc'" --scenario handoff-matrix --mode cps --iterations "$iters" --route shared-to-pinned --handoff mpsc --tail cancel
  expect_exec_refusal "LB2 refusal unknown tail" '--tail must be' --scenario handoff-matrix --mode cps --iterations "$iters" --route shared-to-pinned --handoff spsc --tail bogus
  expect_exec_refusal "LB2 refusal unknown route" '--route must be' --scenario handoff-matrix --mode cps --iterations "$iters" --route bogus
  expect_exec_refusal "LB2 refusal unknown handoff" '--handoff must be' --scenario handoff-matrix --mode cps --iterations "$iters" --handoff bogus
  expect_exec_refusal "LB2 refusal bad contention" '--contention must be' --scenario handoff-matrix --mode cps --iterations "$iters" --contention 2
  expect_exec_refusal "LB2 refusal spsc capacity 3" 'power of two' --scenario handoff-matrix --mode cps --iterations "$iters" --route external --handoff spsc --capacity 3

  run_driver_sel --scenario handoff-matrix --route pinned-to-shared --handoff inline,shared --capacity 8 --burst 1 --contention off,on --tail none --iterations "$iters"
  require_exit "LB2 driver contention order" 0
  require_records "LB2 driver contention order" 4
  assert_hm_line 0 "LB2 driver contention order" 2 1 8 1 pinned-to-shared inline 0 none "$iters"
  assert_hm_line 1 "LB2 driver contention order" 2 1 8 1 pinned-to-shared inline 1 none "$iters"
  assert_hm_line 2 "LB2 driver contention order" 2 1 8 1 pinned-to-shared shared 0 none "$iters"
  assert_hm_line 3 "LB2 driver contention order" 2 1 8 1 pinned-to-shared shared 1 none "$iters"

  run_driver_sel --scenario handoff-matrix --route all --handoff all --capacity 8 --burst 1 --contention off --tail none --iterations "$iters"
  require_exit "LB2 driver route all" 0
  require_records "LB2 driver route all" 8
  local -a rr=(pinned-to-shared pinned-to-shared shared-to-pinned shared-to-pinned shared-to-pinned external external external)
  local -a rh=(inline shared mailbox spsc mpsc inline spsc mpsc)
  local i
  for i in 0 1 2 3 4 5 6 7; do
    assert_hm_line "$i" "LB2 driver route all" 2 1 8 1 "${rr[$i]}" "${rh[$i]}" 0 none "$iters"
  done
  assert_stderr_contains "LB2 driver route all" 'skipping handoff-matrix route=pinned-to-shared handoff=mailbox'
  assert_stderr_contains "LB2 driver route all" 'skipping handoff-matrix route=external handoff=shared'

  run_driver_sel --scenario handoff-matrix --route shared-to-pinned --handoff all --tail none,close,drain,cancel --capacity 8 --burst 1 --contention off --iterations "$iters"
  require_exit "LB2 driver tail filtering" 0
  require_records "LB2 driver tail filtering" 9
  local -a th=(mailbox mailbox spsc spsc spsc spsc mpsc mpsc mpsc)
  local -a tt=(none close none close drain cancel none close drain)
  for i in 0 1 2 3 4 5 6 7 8; do
    assert_hm_line "$i" "LB2 driver tail filtering" 2 1 8 1 shared-to-pinned "${th[$i]}" 0 "${tt[$i]}" "$iters"
  done
  assert_stderr_contains "LB2 driver tail filtering" 'skipping handoff-matrix route=shared-to-pinned handoff=inline'
  assert_stderr_contains "LB2 driver tail filtering" 'skipping handoff-matrix handoff=mailbox tail=drain'
  assert_stderr_contains "LB2 driver tail filtering" 'skipping handoff-matrix handoff=mpsc tail=cancel'

  expect_driver_refusal "LB2 driver refusal external mailbox" "handoff 'mailbox' is not valid for route external" --scenario handoff-matrix --route external --handoff mailbox --iterations "$iters"
  expect_driver_refusal "LB2 driver refusal p2s spsc" "handoff 'spsc' is not valid for route pinned-to-shared" --scenario handoff-matrix --route pinned-to-shared --handoff spsc --iterations "$iters"
  expect_driver_refusal "LB2 driver refusal s2p inline" "handoff 'inline' is not valid for route shared-to-pinned" --scenario handoff-matrix --route shared-to-pinned --handoff inline --iterations "$iters"
  expect_driver_refusal "LB2 driver refusal inline close" "tail 'close' is not supported for handoff 'inline'" --scenario handoff-matrix --route pinned-to-shared --handoff inline --tail close --iterations "$iters"
  expect_driver_refusal "LB2 driver refusal mailbox drain" "tail 'drain' is not supported for handoff 'mailbox'" --scenario handoff-matrix --route shared-to-pinned --handoff mailbox --tail drain --iterations "$iters"
  expect_driver_refusal "LB2 driver refusal mpsc cancel" "tail 'cancel' is not supported for handoff 'mpsc'" --scenario handoff-matrix --route shared-to-pinned --handoff mpsc --tail cancel --iterations "$iters"
  expect_driver_refusal "LB2 driver refusal workers 1" 'workers >= 2' --scenario handoff-matrix --workers 1 --route external --handoff inline --iterations "$iters"
  expect_driver_refusal "LB2 driver refusal spsc capacity 3" 'power of two' --scenario handoff-matrix --route external --handoff spsc --capacity 3 --iterations "$iters"
}

# --- LB3 — native-sync public grammar, cases, waiters and modes --------------------------------

run_LB3() {
  build_perf_dispatch
  local iters=8 mode fam casev waiters

  while read -r mode fam casev waiters; do
    [ -n "${mode:-}" ] || continue
    ns_direct_row "LB3 direct mode=$mode family=$fam case=$casev waiters=$waiters" "$fam" "$casev" "$waiters" "$iters" "$mode"
  done <<'EOF'
async channel contention 1
async channel contention 8
async channel parked 1
async channel parked 2
async channel parked 8
async channel cancel 1
async channel cancel 2
async channel cancel 8
async channel close 1
async channel close 2
async channel close 8
async mutex contention 1
async mutex contention 2
async mutex contention 8
async mutex parked 1
async mutex parked 2
async mutex parked 8
async mutex cancel 1
async mutex cancel 2
async mutex cancel 8
async semaphore contention 1
async semaphore contention 2
async semaphore contention 8
async semaphore parked 1
async semaphore parked 2
async semaphore parked 8
async semaphore cancel 1
async semaphore cancel 2
async semaphore cancel 8
cps channel contention 1
cps channel contention 8
cps channel parked 1
cps channel parked 2
cps channel parked 8
cps channel cancel 1
cps channel cancel 8
cps channel close 1
cps channel close 2
cps channel close 8
cps mutex contention 1
cps mutex contention 8
cps mutex parked 1
cps mutex parked 2
cps mutex parked 8
cps mutex cancel 1
cps mutex cancel 8
cps semaphore contention 1
cps semaphore contention 8
cps semaphore parked 1
cps semaphore parked 2
cps semaphore parked 8
cps semaphore cancel 1
cps semaphore cancel 8
EOF

  expect_exec_refusal "LB3 refusal mutex close" 'case close.*channel' --scenario native-sync --mode cps --iterations "$iters" --family mutex --case close
  expect_exec_refusal "LB3 refusal semaphore close" 'case close.*channel' --scenario native-sync --mode cps --iterations "$iters" --family semaphore --case close
  expect_exec_refusal "LB3 refusal native workers" '--workers and --streams' --scenario native-sync --mode cps --iterations "$iters" --workers 1
  expect_exec_refusal "LB3 refusal native streams" '--workers and --streams' --scenario native-sync --mode cps --iterations "$iters" --streams 1
  expect_exec_refusal "LB3 refusal mode vm" "mode 'vm'" --scenario native-sync --mode vm --iterations "$iters"
  expect_exec_refusal "LB3 refusal mode bogus" "mode 'bogus'" --scenario native-sync --mode bogus --iterations "$iters"
  expect_exec_refusal "LB3 refusal unknown flag" 'unknown or incomplete argument' --scenario native-sync --mode cps --iterations "$iters" --bogus
  expect_exec_refusal "LB3 refusal async dispatch" "mode 'async'.*not supported" --scenario dispatch --mode async --iterations "$iters"
  expect_exec_refusal "LB3 refusal async handoff" "mode 'async'.*not supported" --scenario handoff-dispatch --mode async --iterations "$iters"

  run_driver_sel --scenario native-sync --mode async --family channel --case parked --waiters 1 --iterations "$iters"
  require_exit "LB3 driver async single" 0
  require_records "LB3 driver async single" 1
  assert_ns_line 0 "LB3 driver async single" channel public parked 1 "$iters" async

  run_driver_sel --scenario native-sync --mode cps --family channel,mutex --case parked --waiters 1,2 --iterations "$iters"
  require_exit "LB3 driver family waiter order" 0
  require_records "LB3 driver family waiter order" 4
  assert_ns_line 0 "LB3 driver family waiter order" channel public parked 1 "$iters" cps
  assert_ns_line 1 "LB3 driver family waiter order" channel public parked 2 "$iters" cps
  assert_ns_line 2 "LB3 driver family waiter order" mutex public parked 1 "$iters" cps
  assert_ns_line 3 "LB3 driver family waiter order" mutex public parked 2 "$iters" cps

  expect_driver_refusal "LB3 driver refusal mutex close" 'case close is only supported for family channel' --scenario native-sync --family mutex --case close --iterations "$iters"
  expect_driver_refusal "LB3 driver refusal semaphore close" 'case close is only supported for family channel' --scenario native-sync --family semaphore --case close --iterations "$iters"
  expect_driver_refusal "LB3 driver refusal async dispatch" '--mode async applies to native-sync and machine-fastpath only' --scenario dispatch --mode async --iterations "$iters"
  expect_driver_refusal "LB3 driver refusal async all" '--mode async applies to native-sync and machine-fastpath only' --scenario all --mode async --iterations "$iters"

  run_driver_sel --scenario native-sync --mode cps --family all --case all --waiters 1 --iterations "$iters"
  require_exit "LB3 driver all filter" 0
  require_records "LB3 driver all filter" 10
  local -a ff=(channel channel channel channel mutex mutex mutex semaphore semaphore semaphore)
  local -a cc=(contention parked cancel close contention parked cancel contention parked cancel)
  local i
  for i in 0 1 2 3 4 5 6 7 8 9; do
    assert_ns_line "$i" "LB3 driver all filter" "${ff[$i]}" public "${cc[$i]}" 1 "$iters" cps
  done
  assert_stderr_contains "LB3 driver all filter" 'skipping native-sync family=mutex case=close'
  assert_stderr_contains "LB3 driver all filter" 'skipping native-sync family=semaphore case=close'

  run_driver_sel --scenario native-sync --family mutex,semaphore --case close --waiters 1 --iterations "$iters"
  require_exit "LB3 driver no applicable" 2
  assert_empty_stdout "LB3 driver no applicable"
  assert_stderr_re "LB3 driver no applicable" 'no applicable native-sync selections'
  assert_stderr_contains "LB3 driver no applicable" 'skipping native-sync family=mutex case=close'
  assert_stderr_contains "LB3 driver no applicable" 'skipping native-sync family=semaphore case=close'
}

# --- LB4 — existing scenarios, option scoping and adapter applicability ------------------------

run_LB4() {
  build_perf_dispatch
  local iters=10 i s

  run_driver_sel --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations "$iters"
  require_exit "LB4 dispatch single" 0
  require_records "LB4 dispatch single" 1
  assert_dispatch_line 0 "LB4 dispatch single" 1 1 inline join "$iters"

  run_driver_sel --scenario dispatch --variant all --outcome-cell all --workers 1 --streams 1 --iterations "$iters"
  require_exit "LB4 dispatch all" 0
  require_records "LB4 dispatch all" 6
  local -a dv=(inline inline shared shared mailbox mailbox)
  local -a do_=(join cell join cell join cell)
  for i in 0 1 2 3 4 5; do
    assert_dispatch_line "$i" "LB4 dispatch all" 1 1 "${dv[$i]}" "${do_[$i]}" "$iters"
  done

  run_driver_sel --scenario dispatch --iterations "$iters"
  require_exit "LB4 dispatch defaults" 0
  require_records "LB4 dispatch defaults" 6
  for i in 0 1 2 3 4 5; do
    assert_dispatch_line "$i" "LB4 dispatch defaults" 1 1 "${dv[$i]}" "${do_[$i]}" "$iters"
  done

  local -a life=(lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel)
  for s in "${life[@]}"; do
    run_driver_sel --scenario "$s" --workers 1 --streams 2 --iterations "$iters"
    require_exit "LB4 $s row" 0
    require_records "LB4 $s row" 1
    assert_lifecycle_line 0 "LB4 $s row" "$s" 1 2 "$iters"
  done

  run_driver_sel --scenario lifecycle-join --iterations "$iters"
  require_exit "LB4 lifecycle default" 0
  require_records "LB4 lifecycle default" 1
  assert_lifecycle_line 0 "LB4 lifecycle default" lifecycle-join 1 1 "$iters"

  run_driver_sel --scenario all --iterations 4
  require_exit "LB4 scenario all" 0
  require_records "LB4 scenario all" 27
  local idx=0
  for i in 0 1 2 3 4 5; do
    assert_dispatch_line "$idx" "LB4 scenario all" 1 1 "${dv[$i]}" "${do_[$i]}" 4
    idx=$((idx + 1))
  done
  for s in "${life[@]}"; do
    assert_lifecycle_line "$idx" "LB4 scenario all" "$s" 1 1 4
    idx=$((idx + 1))
  done
  local -a ha=(spsc mpsc channel home)
  for s in "${ha[@]}"; do
    assert_hd_line "$idx" "LB4 scenario all" 1 1 8 1 "$s" public scheduler none 4
    idx=$((idx + 1))
  done
  local -a mr=(pinned-to-shared pinned-to-shared shared-to-pinned shared-to-pinned shared-to-pinned external external external)
  local -a mh=(inline shared mailbox spsc mpsc inline spsc mpsc)
  for i in 0 1 2 3 4 5 6 7; do
    assert_hm_line "$idx" "LB4 scenario all" 2 1 8 1 "${mr[$i]}" "${mh[$i]}" 0 none 4
    idx=$((idx + 1))
  done
  assert_ns_line "$idx" "LB4 scenario all" channel public parked 1 4 cps
  idx=$((idx + 1))
  local -a mfo=(spawn select channel timer)
  for s in "${mfo[@]}"; do
    assert_mf_line "$idx" "LB4 scenario all" "$s" 4 cps
    idx=$((idx + 1))
  done

  expect_driver_refusal "LB4 lifecycle variant refusal" 'variant/--outcome-cell' --scenario lifecycle-join --variant inline --iterations "$iters"
  expect_driver_refusal "LB4 lifecycle outcome refusal" 'variant/--outcome-cell' --scenario lifecycle-join --outcome-cell join --iterations "$iters"

  expect_driver_refusal "LB4 scope capacity dispatch" '--capacity and --burst' --scenario dispatch --capacity 8 --iterations 4
  expect_driver_refusal "LB4 scope burst dispatch" '--capacity and --burst' --scenario dispatch --burst 1 --iterations 4
  expect_driver_refusal "LB4 scope capacity native" '--capacity and --burst' --scenario native-sync --capacity 8 --iterations 4
  expect_driver_refusal "LB4 scope arm dispatch" '--arm, --lane-path and --wake' --scenario dispatch --arm spsc --iterations 4
  expect_driver_refusal "LB4 scope lane-path dispatch" '--arm, --lane-path and --wake' --scenario dispatch --lane-path public --iterations 4
  expect_driver_refusal "LB4 scope wake dispatch" '--arm, --lane-path and --wake' --scenario dispatch --wake scheduler --iterations 4
  expect_driver_refusal "LB4 scope arm matrix" '--arm, --lane-path and --wake' --scenario handoff-matrix --arm spsc --iterations 4
  expect_driver_refusal "LB4 scope lane-path matrix" '--arm, --lane-path and --wake' --scenario handoff-matrix --lane-path public --iterations 4
  expect_driver_refusal "LB4 scope wake matrix" '--arm, --lane-path and --wake' --scenario handoff-matrix --wake scheduler --iterations 4
  expect_driver_refusal "LB4 scope route hd" '--route, --handoff and --contention' --scenario handoff-dispatch --route pinned-to-shared --iterations 4
  expect_driver_refusal "LB4 scope handoff hd" '--route, --handoff and --contention' --scenario handoff-dispatch --handoff inline --iterations 4
  expect_driver_refusal "LB4 scope contention hd" '--route, --handoff and --contention' --scenario handoff-dispatch --contention off --iterations 4
  expect_driver_refusal "LB4 scope route native" '--route, --handoff and --contention' --scenario native-sync --route external --iterations 4
  expect_driver_refusal "LB4 scope handoff native" '--route, --handoff and --contention' --scenario native-sync --handoff inline --iterations 4
  expect_driver_refusal "LB4 scope contention native" '--route, --handoff and --contention' --scenario native-sync --contention off --iterations 4
  expect_driver_refusal "LB4 scope tail dispatch" '--tail is valid' --scenario dispatch --tail none --iterations 4
  expect_driver_refusal "LB4 scope tail native" '--tail is valid' --scenario native-sync --tail none --iterations 4
  expect_driver_refusal "LB4 scope family dispatch" '--family, --case, --waiters and --native-path' --scenario dispatch --family channel --iterations 4
  expect_driver_refusal "LB4 scope case dispatch" '--family, --case, --waiters and --native-path' --scenario dispatch --case parked --iterations 4
  expect_driver_refusal "LB4 scope waiters dispatch" '--family, --case, --waiters and --native-path' --scenario dispatch --waiters 1 --iterations 4
  expect_driver_refusal "LB4 scope native-path dispatch" '--family, --case, --waiters and --native-path' --scenario dispatch --native-path public --iterations 4
  expect_driver_refusal "LB4 scope workers native" '--workers and --streams' --scenario native-sync --workers 1 --iterations 4
  expect_driver_refusal "LB4 scope streams native" '--workers and --streams' --scenario native-sync --streams 1 --iterations 4
  expect_driver_refusal "LB4 scope operator dispatch" '--operator is valid for scenario machine-fastpath only' --scenario dispatch --operator spawn --iterations 4
  expect_driver_refusal "LB4 scope workers machine-fastpath" '--workers and --streams are not supported for scenario machine-fastpath' --scenario machine-fastpath --workers 1 --iterations 4
  expect_driver_refusal "LB4 scope streams machine-fastpath" '--workers and --streams are not supported for scenario machine-fastpath' --scenario machine-fastpath --streams 1 --iterations 4
  expect_driver_refusal "LB4 scope operator bogus machine-fastpath" '--operator/BENCH_DISPATCH_OPERATOR' --scenario machine-fastpath --operator bogus --iterations 4
  expect_driver_refusal "LB4 scope direct native" '--mode direct applies to machine-fastpath only' --scenario native-sync --mode direct --iterations 4
  expect_driver_refusal "LB4 scope direct dispatch" '--mode direct applies to machine-fastpath only' --scenario dispatch --mode direct --iterations 4
  expect_driver_refusal "LB4 scope direct all" '--mode direct applies to machine-fastpath only' --scenario all --mode direct --iterations 4
  expect_driver_refusal "LB4 scope mode bogus machine-fastpath" 'must be async, cps or direct' --scenario machine-fastpath --mode bogus --iterations 4
  expect_driver_refusal "LB4 scope path dispatch unknown" 'unknown or incomplete argument' --scenario dispatch --path public --iterations 4
  expect_driver_refusal "LB4 scope path hd unknown" 'unknown or incomplete argument' --scenario handoff-dispatch --path public --iterations 4
  expect_driver_refusal "LB4 scope async dispatch" '--mode async applies to native-sync and machine-fastpath only' --scenario dispatch --mode async --iterations 4
  expect_driver_refusal "LB4 scope async all" '--mode async applies to native-sync and machine-fastpath only' --scenario all --mode async --iterations 4
  expect_exec_refusal "LB4 exec scope workers machine-fastpath" '--workers and --streams are not supported for scenario machine-fastpath' --scenario machine-fastpath --mode cps --workers 1 --iterations 4
  expect_exec_refusal "LB4 exec scope operator dispatch" '--operator is valid for scenario machine-fastpath only' --scenario dispatch --mode cps --operator spawn --iterations 4
  expect_exec_refusal "LB4 exec scope operator bogus" '--operator must be spawn, select, channel or timer' --scenario machine-fastpath --mode cps --operator bogus --iterations 4
  expect_exec_refusal "LB4 exec scope direct native" "mode 'direct'.*not supported" --scenario native-sync --mode direct --iterations 4
  expect_driver_refusal "LB4 scope ffi wake" '--wake is not valid with --lane-path ffi' --scenario handoff-dispatch --lane-path ffi --wake scheduler --iterations 4
  expect_driver_refusal "LB4 scope ffi workers" '--lane-path ffi requires --workers 1' --scenario handoff-dispatch --lane-path ffi --workers 2 --iterations 4
  expect_driver_refusal "LB4 scope ffi streams" '--lane-path ffi requires --streams 1' --scenario handoff-dispatch --lane-path ffi --streams 2 --iterations 4

  expect_exec_refusal "LB4 exec scope capacity" '--capacity is valid' --scenario dispatch --mode cps --capacity 8 --iterations 4
  expect_exec_refusal "LB4 exec scope arm" '--arm is valid' --scenario handoff-matrix --mode cps --arm spsc --iterations 4
  expect_exec_refusal "LB4 exec scope workers" '--workers and --streams' --scenario native-sync --mode cps --workers 1 --iterations 4
  expect_exec_refusal "LB4 exec scope family" '--family, --case and --waiters' --scenario dispatch --mode cps --family channel --iterations 4
  expect_exec_refusal "LB4 exec scope route" '--route, --handoff and --contention' --scenario handoff-dispatch --mode cps --route external --iterations 4
  expect_exec_refusal "LB4 exec scope variant" '--variant and --outcome-cell' --scenario handoff-dispatch --mode cps --variant inline --iterations 4
  expect_exec_refusal "LB4 exec scope path" '--path is valid' --scenario native-sync --mode cps --path public --iterations 4

  run_driver_sel --scenario handoff-dispatch --lane-path public --arm spsc,mpsc,channel --wake external --capacity 8 --burst 1 --tail none --iterations 4
  require_exit "LB4 external wake rows" 0
  require_records "LB4 external wake rows" 3
  assert_hd_line 0 "LB4 external wake rows" 1 1 8 1 spsc public external none 4
  assert_hd_line 1 "LB4 external wake rows" 1 1 8 1 mpsc public external none 4
  assert_hd_line 2 "LB4 external wake rows" 1 1 8 1 channel public external none 4

  run_driver_sel --scenario handoff-matrix --route external --handoff inline,spsc,mpsc --capacity 8 --burst 1 --contention off --tail none --iterations 4
  require_exit "LB4 external route rows" 0
  require_records "LB4 external route rows" 3
  assert_hm_line 0 "LB4 external route rows" 2 1 8 1 external inline 0 none 4
  assert_hm_line 1 "LB4 external route rows" 2 1 8 1 external spsc 0 none 4
  assert_hm_line 2 "LB4 external route rows" 2 1 8 1 external mpsc 0 none 4

  expect_driver_refusal "LB4 adapters native-poll home" 'arm home.*native-poll' --scenario handoff-dispatch --wake native-poll --arm home --iterations 4
  expect_driver_refusal "LB4 adapters external home" 'arm home.*external' --scenario handoff-dispatch --wake external --arm home --iterations 4
  expect_driver_refusal "LB4 adapters external mailbox" "handoff 'mailbox' is not valid for route external" --scenario handoff-matrix --route external --handoff mailbox --iterations 4
  expect_driver_refusal "LB4 adapters external shared" "handoff 'shared' is not valid for route external" --scenario handoff-matrix --route external --handoff shared --iterations 4
  expect_driver_refusal "LB4 adapters p2s spsc" "handoff 'spsc' is not valid for route pinned-to-shared" --scenario handoff-matrix --route pinned-to-shared --handoff spsc --iterations 4
  expect_driver_refusal "LB4 adapters s2p inline" "handoff 'inline' is not valid for route shared-to-pinned" --scenario handoff-matrix --route shared-to-pinned --handoff inline --iterations 4

  run_driver_sel --scenario handoff-dispatch --arm all --wake all --tail none --capacity 8 --burst 1 --iterations 4
  require_exit "LB4 wake all rows" 0
  require_records "LB4 wake all rows" 10
  local -a wa=(spsc spsc spsc mpsc mpsc mpsc channel channel channel home)
  local -a ww=(scheduler native-poll external scheduler native-poll external scheduler native-poll external scheduler)
  for i in 0 1 2 3 4 5 6 7 8 9; do
    assert_hd_line "$i" "LB4 wake all rows" 1 1 8 1 "${wa[$i]}" public "${ww[$i]}" none 4
  done
  assert_stderr_contains "LB4 wake all rows" 'skipping handoff-dispatch arm=home wake=native-poll'
  assert_stderr_contains "LB4 wake all rows" 'skipping handoff-dispatch arm=home wake=external'

  run_driver_sel --scenario handoff-matrix --route all --handoff all --tail none --capacity 8 --burst 1 --contention off --iterations 4
  require_exit "LB4 route all rows" 0
  require_records "LB4 route all rows" 8
  for i in 0 1 2 3 4 5 6 7; do
    assert_hm_line "$i" "LB4 route all rows" 2 1 8 1 "${mr[$i]}" "${mh[$i]}" 0 none 4
  done
  assert_stderr_contains "LB4 route all rows" 'skipping handoff-matrix route=pinned-to-shared handoff=mailbox'

  run_driver_sel --scenario machine-fastpath --mode direct --operator spawn,select --iterations 4
  require_exit "LB4 driver machine-fastpath direct order" 0
  require_records "LB4 driver machine-fastpath direct order" 2
  assert_mf_line 0 "LB4 driver machine-fastpath direct order" spawn 4 direct
  assert_mf_line 1 "LB4 driver machine-fastpath direct order" select 4 direct

  run_driver_sel --scenario machine-fastpath --mode async --operator timer --iterations 4
  require_exit "LB4 driver machine-fastpath async single" 0
  require_records "LB4 driver machine-fastpath async single" 1
  assert_mf_line 0 "LB4 driver machine-fastpath async single" timer 4 async

  run_driver_sel --scenario machine-fastpath --operator channel,timer --iterations 4
  require_exit "LB4 driver machine-fastpath cps order" 0
  require_records "LB4 driver machine-fastpath cps order" 2
  assert_mf_line 0 "LB4 driver machine-fastpath cps order" channel 4 cps
  assert_mf_line 1 "LB4 driver machine-fastpath cps order" timer 4 cps

  run_exec --list-scenarios
  require_exit "LB4 executable list" 0
  cp "$LAST_OUT" "$tmp/lb4-exe-list.txt"
  run_bounded bash bench/dispatch.sh --list
  require_exit "LB4 driver list" 0
  cp "$LAST_OUT" "$tmp/lb4-drv-list.txt"
  if ! cmp -s "$tmp/lb4-exe-list.txt" "$tmp/lb4-drv-list.txt"; then
    then_failed "LB4 list agreement Then: executable and driver list outputs differ" \
      "exe=[$(cat "$tmp/lb4-exe-list.txt")]" "driver=[$(cat "$tmp/lb4-drv-list.txt")]"
  fi
  mapfile -t LINES <"$tmp/lb4-exe-list.txt"
  if [ "${#LINES[@]}" -ne 9 ]; then
    then_failed "LB4 list agreement Then: expected nine canonical scenario lines" "lines=${#LINES[@]}" "output=[$(cat "$tmp/lb4-exe-list.txt")]"
  fi
  local -a ln=(dispatch lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel handoff-dispatch handoff-matrix native-sync machine-fastpath)
  local -a lm=(cps cps cps cps cps cps cps async,cps async,cps,direct)
  local -a ltoks=()
  local line t1 t2 t3 t4
  for i in 0 1 2 3 4 5 6 7 8; do
    line="${LINES[$i]}"
    mapfile -t ltoks < <(tokens "$line")
    if [ "${#ltoks[@]}" -ne 4 ]; then
      then_failed "LB4 list agreement Then: line $((i + 1)) does not have four fields" "line=[$line]"
    fi
    t1="${ltoks[0]}" t2="${ltoks[1]}" t3="${ltoks[2]}" t4="${ltoks[3]}"
    [ "$t1" = scenario ] || then_failed "LB4 list agreement Then: line $((i + 1)) is not a scenario line" "line=[$line]"
    [ "$t2" = "${ln[$i]}" ] || then_failed "LB4 list agreement Then: scenario order/value mismatch at line $((i + 1))" "got=$t2 expected=${ln[$i]}"
    [ "$t3" = "modes=${lm[$i]}" ] || then_failed "LB4 list agreement Then: modes mismatch for $t2" "got=$t3 expected=modes=${lm[$i]}"
    case "$t4" in description=?*) : ;; *) then_failed "LB4 list agreement Then: missing description for $t2" "line=[$line]" ;; esac
  done
}

# --- LB5 — driver verification-branch failure classes (stub binary) ---------------------------

make_stub() {
  local stub="$1"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
if [ -n "${STUB_MARKER:-}" ]; then printf 'invoked\n' >>"$STUB_MARKER"; fi
if [ "${STUB_STATUS:-0}" -ne 0 ]; then
  printf 'stub failure\n' >&2
  exit "${STUB_STATUS}"
fi
if [ "${STUB_PRINT:-1}" = 1 ]; then
  printf '%s\n' "${STUB_RECORD:-}"
fi
exit 0
STUB
  chmod +x "$stub"
}

build_record() {
  local scenario="$1" mode="$2" iters="$3" commit="$4" opt="$5"
  local base="bench|protocol=1|repeat=1|scenario=$scenario|mode=$mode|iterations=$iters|wallNs=1000|nsPerOp=1000|processWallMs=1|processCpuUserMs=0|processCpuSysMs=0|processCpuMs=0|cores=4|pinning=0-3|commit=$commit|kernel=test|cpuPlatform=testcpu|loadBefore=0/0/0|loadAfter=0/0/0"
  if [ -n "$opt" ]; then printf '%s|%s' "$base" "$opt"; else printf '%s' "$base"; fi
}

SEL_DISP=(--scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 4)
SEL_HD=(--scenario handoff-dispatch --arm channel --lane-path public --wake external --capacity 8 --burst 2 --tail close --workers 1 --streams 1 --iterations 4)
SEL_HM=(--scenario handoff-matrix --route external --handoff spsc --capacity 8 --burst 2 --contention on --tail close --workers 2 --streams 1 --iterations 4)
SEL_NS=(--scenario native-sync --mode async --family channel --case parked --waiters 2 --iterations 4)
SEL_COMMIT=(--scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 4 --commit deadbeef)
STUB_BIN=""
STUB_MARKER=""

stub_run_selected() {
  local name="$1" rec="$2" status="$3" print="$4"
  rm -f "$STUB_MARKER"
  local -a sel=()
  case "$name" in
    disp) sel=("${SEL_DISP[@]}") ;;
    hd) sel=("${SEL_HD[@]}") ;;
    hm) sel=("${SEL_HM[@]}") ;;
    ns) sel=("${SEL_NS[@]}") ;;
    commit) sel=("${SEL_COMMIT[@]}") ;;
    *) setup_error "unknown stub selection $name" ;;
  esac
  run_bounded env STUB_RECORD="$rec" STUB_STATUS="$status" STUB_PRINT="$print" STUB_MARKER="$STUB_MARKER" \
    bash bench/dispatch.sh "${sel[@]}" --binary "$STUB_BIN" --pin-cpus none
}

expect_stub_rejected() {
  local ctx="$1" sel="$2" scenario="$3" re="$4" rec="$5"
  stub_run_selected "$sel" "$rec" 0 1
  require_exit "$ctx" 1
  assert_empty_stdout "$ctx"
  assert_stderr_re "$ctx" "$re"
  if ! grep -Fq -- "scenario=$scenario" "$LAST_ERR"; then
    then_failed "$ctx Then: stderr does not name scenario $scenario" "stderr=[$(head -n 5 "$LAST_ERR")]"
  fi
  if [ ! -e "$STUB_MARKER" ]; then
    setup_error "$ctx: stub binary was not invoked"
  fi
}

expect_stub_accepted() {
  local ctx="$1" sel="$2" rec="$3" scenario="$4" mode="$5"
  shift 5
  stub_run_selected "$sel" "$rec" 0 1
  require_exit "$ctx" 0
  require_one_record "$ctx"
  if [ "$LAST_LINE" != "$rec" ]; then
    then_failed "$ctx Then: driver did not forward the stub record byte-exactly" "expected=[$rec]" "got=[$LAST_LINE]"
  fi
  if [ ! -e "$STUB_MARKER" ]; then
    setup_error "$ctx: stub binary was not invoked"
  fi
  case "$sel" in
    disp)
      expect_dispatch "$LAST_LINE" "$@" 1 || then_failed "$ctx Then: driver rejected or bound a valid record wrongly" "$CHECK_ERR"
      ;;
    hd)
      expect_hd "$LAST_LINE" "$@" 1 || then_failed "$ctx Then: driver rejected or bound a valid record wrongly" "$CHECK_ERR"
      ;;
    hm)
      expect_hm "$LAST_LINE" "$@" 1 || then_failed "$ctx Then: driver rejected or bound a valid record wrongly" "$CHECK_ERR"
      ;;
    ns)
      expect_ns "$LAST_LINE" "$@" 1 || then_failed "$ctx Then: driver rejected or bound a valid record wrongly" "$CHECK_ERR"
      ;;
  esac
}

run_LB5() {
  STUB_BIN="$tmp/stub"
  STUB_MARKER="$tmp/stub-marker"
  make_stub "$STUB_BIN"

  local disp_opt="workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30"
  local hd_opt="workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30"
  local hm_opt="workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30"
  local ns_opt="family=channel|path=public|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30"

  local rec_disp rec_hd rec_hm rec_ns
  rec_disp="$(build_record dispatch cps 4 abc123 "$disp_opt")"
  rec_hd="$(build_record handoff-dispatch cps 4 abc123 "$hd_opt")"
  rec_hm="$(build_record handoff-matrix cps 4 abc123 "$hm_opt")"
  rec_ns="$(build_record native-sync async 4 abc123 "$ns_opt")"

  expect_stub_accepted "LB5 positive dispatch" disp "$rec_disp" dispatch cps 1 1 inline join 4
  expect_stub_accepted "LB5 positive handoff-dispatch" hd "$rec_hd" handoff-dispatch cps 1 1 8 2 channel public external close 4
  expect_stub_accepted "LB5 positive handoff-matrix" hm "$rec_hm" handoff-matrix cps 2 1 8 2 external spsc 1 close 4
  expect_stub_accepted "LB5 positive native-sync" ns "$rec_ns" native-sync async channel public parked 2 4 async

  local rec_commit="${rec_disp/commit=abc123/commit=deadbeef}"
  expect_stub_accepted "LB5 positive commit" commit "$rec_commit" dispatch cps 1 1 inline join 4
  local rec_bad_commit="${rec_disp/commit=abc123/commit=other}"
  expect_stub_rejected "LB5 commit mismatch" commit dispatch 'commit mismatch' "$rec_bad_commit"

  # Existing dispatch optional-chain mutations.
  expect_stub_rejected "LB5 dispatch missing optional key" disp dispatch 'expected 29 fields, got 28' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch extra field" disp dispatch 'expected 29 fields, got 30' \
    "$(build_record dispatch cps 4 abc123 "$disp_opt|extra=1")"
  expect_stub_rejected "LB5 dispatch swapped optional keys" disp dispatch 'expected workers' \
    "$(build_record dispatch cps 4 abc123 'streams=1|workers=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch duplicate key" disp dispatch 'duplicate key workers' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|workers=1|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch empty value" disp dispatch 'empty value for key outcomeCell' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch non-numeric required" disp dispatch 'non-numeric value for wallNs' \
    "${rec_disp/wallNs=1000/wallNs=oops}"
  expect_stub_rejected "LB5 dispatch non-numeric optional" disp dispatch 'non-numeric optional value for p99Ns' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=fast|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch invalid variant" disp dispatch 'invalid variant value bogus' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=bogus|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch invalid outcomeCell" disp dispatch 'invalid outcomeCell value bogus' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=bogus|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch workers mismatch" disp dispatch 'optional field workers is 2, expected 1' \
    "$(build_record dispatch cps 4 abc123 'workers=2|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch streams mismatch" disp dispatch 'optional field streams is 2, expected 1' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=2|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch dispatched mismatch" disp dispatch 'optional field dispatched is 3, expected 4' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=3|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch completed mismatch" disp dispatch 'optional field completed is 3, expected 4' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=3|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch samples mismatch" disp dispatch 'optional field samples is 3, expected 4' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=3|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 dispatch p50 gt p99" disp dispatch 'p50Ns exceeds p99Ns' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=30|p99Ns=20|p999Ns=40')"
  expect_stub_rejected "LB5 dispatch p99 gt p999" disp dispatch 'p99Ns exceeds p999Ns' \
    "$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=40|p999Ns=30')"

  # Handoff-dispatch mutations.
  expect_stub_rejected "LB5 hd missing optional key" hd handoff-dispatch 'expected 33 fields, got 32' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd extra field" hd handoff-dispatch 'expected 33 fields, got 34' \
    "$(build_record handoff-dispatch cps 4 abc123 "$hd_opt|extra=1")"
  expect_stub_rejected "LB5 hd swapped optional keys" hd handoff-dispatch 'expected workers' \
    "$(build_record handoff-dispatch cps 4 abc123 'streams=1|workers=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd duplicate key" hd handoff-dispatch 'duplicate key workers' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|workers=1|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd empty value" hd handoff-dispatch 'empty value for key tail' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd non-numeric optional" hd handoff-dispatch 'non-numeric optional value for p99Ns' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=fast|p999Ns=30')"
  expect_stub_rejected "LB5 hd invalid arm" hd handoff-dispatch 'invalid arm value bogus' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=bogus|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd invalid path" hd handoff-dispatch 'invalid path value bogus' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=bogus|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd invalid wakeMode" hd handoff-dispatch 'invalid wakeMode value bogus' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=bogus|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd invalid tail" hd handoff-dispatch 'invalid tail value bogus' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=bogus|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd workers mismatch" hd handoff-dispatch 'optional field workers is 2, expected 1' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd streams mismatch" hd handoff-dispatch 'optional field streams is 2, expected 1' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=2|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd capacity mismatch" hd handoff-dispatch 'optional field capacity is 64, expected 8' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=64|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd burst mismatch" hd handoff-dispatch 'optional field burst is 1, expected 2' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=1|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd dispatched mismatch" hd handoff-dispatch 'optional field dispatched is 7, expected 8' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=7|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd dispatched not iterations times burst" hd handoff-dispatch 'optional field dispatched is 4, expected 8' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=4|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd completed mismatch" hd handoff-dispatch 'optional field completed is 7, expected 8' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=7|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd samples mismatch" hd handoff-dispatch 'optional field samples is 5, expected 4' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=5|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hd p50 gt p99" hd handoff-dispatch 'p50Ns exceeds p99Ns' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=30|p99Ns=20|p999Ns=40')"
  expect_stub_rejected "LB5 hd p99 gt p999" hd handoff-dispatch 'p99Ns exceeds p999Ns' \
    "$(build_record handoff-dispatch cps 4 abc123 'workers=1|streams=1|capacity=8|burst=2|arm=channel|path=public|wakeMode=external|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=40|p999Ns=30')"

  # Handoff-matrix mutations.
  expect_stub_rejected "LB5 hm missing optional key" hm handoff-matrix 'expected 33 fields, got 32' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm extra field" hm handoff-matrix 'expected 33 fields, got 34' \
    "$(build_record handoff-matrix cps 4 abc123 "$hm_opt|extra=1")"
  expect_stub_rejected "LB5 hm swapped optional keys" hm handoff-matrix 'expected workers' \
    "$(build_record handoff-matrix cps 4 abc123 'streams=1|workers=2|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm duplicate key" hm handoff-matrix 'duplicate key workers' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|workers=2|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm empty value" hm handoff-matrix 'empty value for key contention' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm non-numeric optional" hm handoff-matrix 'non-numeric optional value for p99Ns' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=fast|p999Ns=30')"
  expect_stub_rejected "LB5 hm invalid route" hm handoff-matrix 'invalid route value bogus' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=bogus|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm invalid handoff" hm handoff-matrix 'invalid handoff value bogus' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=bogus|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm invalid tail" hm handoff-matrix 'invalid tail value bogus' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=bogus|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm invalid contention" hm handoff-matrix 'invalid contention value 2' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=2|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm workers mismatch" hm handoff-matrix 'optional field workers is 3, expected 2' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=3|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm streams mismatch" hm handoff-matrix 'optional field streams is 2, expected 1' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=2|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm capacity mismatch" hm handoff-matrix 'optional field capacity is 64, expected 8' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=64|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm burst mismatch" hm handoff-matrix 'optional field burst is 1, expected 2' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=1|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm contention mismatch" hm handoff-matrix 'optional field contention is 0, expected 1' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=0|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm dispatched mismatch" hm handoff-matrix 'optional field dispatched is 7, expected 8' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=7|completed=8|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm completed mismatch" hm handoff-matrix 'optional field completed is 7, expected 8' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=7|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm samples mismatch" hm handoff-matrix 'optional field samples is 5, expected 4' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=5|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 hm p50 gt p99" hm handoff-matrix 'p50Ns exceeds p99Ns' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=30|p99Ns=20|p999Ns=40')"
  expect_stub_rejected "LB5 hm p99 gt p999" hm handoff-matrix 'p99Ns exceeds p999Ns' \
    "$(build_record handoff-matrix cps 4 abc123 'workers=2|streams=1|capacity=8|burst=2|route=external|handoff=spsc|contention=1|tail=close|dispatched=8|completed=8|samples=4|p50Ns=10|p99Ns=40|p999Ns=30')"

  # Native-sync mutations.
  expect_stub_rejected "LB5 ns missing optional key" ns native-sync 'expected 28 fields, got 27' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=2|completed=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns extra field" ns native-sync 'expected 28 fields, got 29' \
    "$(build_record native-sync async 4 abc123 "$ns_opt|extra=1")"
  expect_stub_rejected "LB5 ns swapped optional keys" ns native-sync 'expected family' \
    "$(build_record native-sync async 4 abc123 'path=public|family=channel|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns duplicate key" ns native-sync 'duplicate key family' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|family=channel|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns empty value" ns native-sync 'empty value for key waiters' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns non-numeric optional" ns native-sync 'non-numeric optional value for p99Ns' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=fast|p999Ns=30')"
  expect_stub_rejected "LB5 ns invalid family" ns native-sync 'invalid family value bogus' \
    "$(build_record native-sync async 4 abc123 'family=bogus|path=public|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns invalid case" ns native-sync 'invalid case value bogus' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=bogus|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns invalid path token" ns native-sync 'invalid path value internal' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=internal|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns family mismatch" ns native-sync 'optional field family is mutex, expected channel' \
    "$(build_record native-sync async 4 abc123 'family=mutex|path=public|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns path mismatch" ns native-sync 'optional field path is c-direct, expected public' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=c-direct|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns case mismatch" ns native-sync 'optional field case is contention, expected parked' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=contention|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns waiters mismatch" ns native-sync 'optional field waiters is 3, expected 2' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=3|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns completed mismatch" ns native-sync 'optional field completed is 3, expected 4' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=2|completed=3|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns samples mismatch" ns native-sync 'optional field samples is 5, expected 4' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=2|completed=4|samples=5|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "LB5 ns p50 gt p99" ns native-sync 'p50Ns exceeds p99Ns' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=2|completed=4|samples=4|p50Ns=30|p99Ns=20|p999Ns=40')"
  expect_stub_rejected "LB5 ns p99 gt p999" ns native-sync 'p99Ns exceeds p999Ns' \
    "$(build_record native-sync async 4 abc123 'family=channel|path=public|case=parked|waiters=2|completed=4|samples=4|p50Ns=10|p99Ns=40|p999Ns=30')"

  # Output-shape and executable-failure classes.
  stub_run_selected disp "${rec_disp}"$'\n'"${rec_disp}" 0 1
  require_exit "LB5 two stdout lines" 1
  assert_empty_stdout "LB5 two stdout lines"
  assert_stderr_re "LB5 two stdout lines" 'expected 1 line, got 2'

  stub_run_selected disp "$rec_disp" 0 0
  require_exit "LB5 zero stdout lines" 1
  assert_empty_stdout "LB5 zero stdout lines"
  assert_stderr_re "LB5 zero stdout lines" 'expected 1 line, got 0'

  stub_run_selected disp "$rec_disp" 1 1
  require_exit "LB5 stub nonzero" 1
  assert_empty_stdout "LB5 stub nonzero"
  assert_stderr_re "LB5 stub nonzero" 'executable failed: scenario=dispatch'
  if [ ! -e "$STUB_MARKER" ]; then
    setup_error "LB5 stub nonzero: stub binary was not invoked"
  fi

  # Driver argument/setup failures exit 2 without invoking the stub.
  rm -f "$STUB_MARKER"
  run_bounded env STUB_RECORD="$rec_disp" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$STUB_MARKER" \
    bash bench/dispatch.sh --scenario dispatch --capacity 8 --iterations 4 --binary "$STUB_BIN" --pin-cpus none
  require_exit "LB5 argument scoping before stub" 2
  assert_empty_stdout "LB5 argument scoping before stub"
  assert_stderr_re "LB5 argument scoping before stub" '--capacity and --burst'
  if [ -e "$STUB_MARKER" ]; then
    then_failed "LB5 argument scoping before stub Then: the stub was invoked before argument rejection"
  fi

  rm -f "$STUB_MARKER"
  run_bounded env STUB_RECORD="$rec_disp" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$STUB_MARKER" \
    bash bench/dispatch.sh --scenario bogus --iterations 4 --binary "$STUB_BIN" --pin-cpus none
  require_exit "LB5 unknown scenario before stub" 2
  assert_empty_stdout "LB5 unknown scenario before stub"
  assert_stderr_re "LB5 unknown scenario before stub" "unknown scenario 'bogus'"
  if [ -e "$STUB_MARKER" ]; then
    then_failed "LB5 unknown scenario before stub Then: the stub was invoked before scenario rejection"
  fi
}

# --- LB6 — native-sync C-direct helper, attribution pairing and refusals ----------------------

build_native_sync_direct() {
  command -v lake >/dev/null 2>&1 || setup_error "LB6 setup: lake is not on PATH"
  run_with_limit "$build_watchdog_seconds" lake build LeanIn:static netuv sync_core @leanin-core/LeanInCore:static.export
  if [ "$LAST_STATUS" -ne 0 ]; then
    setup_error "LB6 setup: lake build LeanIn:static netuv sync_core @leanin-core/LeanInCore:static.export failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  fi
  local csrc="$tmp/native-sync-direct.c"
  HELPER_BIN="$tmp/native-sync-direct"
  run_with_limit "$build_watchdog_seconds" bash -c 'lake env lean --stdin -c "$1" < "$2"' _ "$csrc" "$repo_root/tests/lane-benchmark/native-sync-direct.lean"
  if [ "$LAST_STATUS" -ne 0 ]; then
    setup_error "LB6 setup: helper compile failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  fi
  [ -s "$csrc" ] || setup_error "LB6 setup: helper compile produced no C output"
  run_with_limit "$build_watchdog_seconds" lake env leanc -o "$HELPER_BIN" "$csrc" -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export leanin-core/.lake/build/lib/libsync_core.a .lake/build/lib/libnetuv.a -luv -pthread
  if [ "$LAST_STATUS" -ne 0 ]; then
    setup_error "LB6 setup: helper link failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  fi
  [ -x "$HELPER_BIN" ] || setup_error "LB6 setup: helper executable was not produced"
}

run_helper() {
  run_bounded env LD_LIBRARY_PATH="$lib_path" "$HELPER_BIN" "$@"
}

cd_direct_row() {
  local ctx="$1" fam="$2" casev="$3" waiters="$4" iters="$5" mode="$6"
  run_helper --mode "$mode" --family "$fam" --case "$casev" --waiters "$waiters" --iterations "$iters"
  require_exit "$ctx" 0
  require_one_record "$ctx"
  expect_ns "$LAST_LINE" "$fam" c-direct "$casev" "$waiters" "$iters" "$mode" ||
    then_failed "$ctx Then: record contract violated" "$CHECK_ERR" "record=[$LAST_LINE]"
}

expect_helper_refusal() {
  local ctx="$1" re="$2"
  shift 2
  run_helper "$@"
  require_exit "$ctx" 2
  assert_empty_stdout "$ctx"
  assert_stderr_re "$ctx" "$re"
}

run_LB6() {
  build_perf_dispatch
  build_native_sync_direct
  local iters=4 mode fam casev waiters

  while read -r mode fam casev waiters; do
    [ -n "${mode:-}" ] || continue
    cd_direct_row "LB6 helper mode=$mode family=$fam case=$casev waiters=$waiters" "$fam" "$casev" "$waiters" "$iters" "$mode"
  done <<'EOF'
async channel contention 1
async channel contention 8
async channel parked 1
async channel parked 2
async channel parked 8
async channel cancel 1
async channel cancel 2
async channel cancel 8
async channel close 1
async channel close 2
async channel close 8
async mutex contention 1
async mutex contention 8
async mutex parked 1
async mutex parked 2
async mutex parked 8
async mutex cancel 1
async mutex cancel 8
async semaphore contention 1
async semaphore contention 8
async semaphore parked 1
async semaphore parked 2
async semaphore parked 8
async semaphore cancel 1
async semaphore cancel 8
cps channel contention 1
cps channel contention 8
cps channel parked 1
cps channel parked 2
cps channel parked 8
cps channel cancel 1
cps channel cancel 8
cps channel close 1
cps channel close 2
cps channel close 8
cps mutex contention 1
cps mutex contention 8
cps mutex parked 1
cps mutex parked 2
cps mutex parked 8
cps mutex cancel 1
cps mutex cancel 8
cps semaphore contention 1
cps semaphore contention 8
cps semaphore parked 1
cps semaphore parked 2
cps semaphore parked 8
cps semaphore cancel 1
cps semaphore cancel 8
EOF

  expect_helper_refusal "LB6 helper refusal mutex close" 'case close.*channel' --mode cps --family mutex --case close --iterations "$iters"
  expect_helper_refusal "LB6 helper refusal semaphore close" 'case close.*channel' --mode cps --family semaphore --case close --iterations "$iters"
  expect_helper_refusal "LB6 helper refusal unknown flag" 'unknown or incomplete argument' --mode cps --bogus --iterations "$iters"
  expect_helper_refusal "LB6 helper refusal family bogus" '--family must be' --mode cps --family bogus --iterations "$iters"
  expect_helper_refusal "LB6 helper refusal case bogus" '--case must be' --mode cps --case bogus --iterations "$iters"
  expect_helper_refusal "LB6 helper refusal mode bogus" '--mode must be async or cps' --mode vm --iterations "$iters"
  expect_helper_refusal "LB6 helper refusal zero iterations" '--iterations must be a positive integer' --mode cps --iterations 0
  expect_helper_refusal "LB6 helper refusal missing family value" '--family needs a value' --mode cps --family
  expect_helper_refusal "LB6 helper refusal waiters zero" '--waiters must be a positive integer' --mode cps --waiters 0 --iterations "$iters"

  run_helper --help
  require_exit "LB6 helper help" 0
  if ! grep -q 'Usage: native-sync-direct' "$LAST_OUT"; then
    then_failed "LB6 helper help Then: usage text was not printed" "stdout=[$(head -n 5 "$LAST_OUT")]"
  fi
  if grep -q '^bench|' "$LAST_OUT"; then
    then_failed "LB6 helper help Then: --help printed a bench record" "stdout=[$(cat "$LAST_OUT")]"
  fi

  # Same-detector near-miss control for c-direct records.
  local cd_opt="family=channel|path=c-direct|case=parked|waiters=1|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30"
  local cd_rec
  cd_rec="$(build_record native-sync cps 4 abc123 "$cd_opt")"
  expect_ns "$cd_rec" channel c-direct parked 1 4 cps || setup_error "LB6 setup: detector rejected the valid c-direct control record: $CHECK_ERR"
  if expect_ns "$(build_record native-sync cps 4 abc123 'family=channel|path=public|case=parked|waiters=1|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')" channel c-direct parked 1 4 cps; then
    setup_error "LB6 setup: detector accepted a c-direct control record with path=public"
  fi
  if expect_ns "$(build_record native-sync cps 4 abc123 'family=channel|path=c-direct|case=parked|waiters=1|completed=3|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')" channel c-direct parked 1 4 cps; then
    setup_error "LB6 setup: detector accepted a c-direct control record with completed mismatch"
  fi
  if expect_ns "$(build_record native-sync cps 4 abc123 'family=channel|path=c-direct|case=parked|waiters=1|completed=4|samples=4|p50Ns=30|p99Ns=20|p999Ns=40')" channel c-direct parked 1 4 cps; then
    setup_error "LB6 setup: detector accepted a c-direct control record with unordered percentiles"
  fi
  if expect_ns "$(build_record native-sync cps 4 abc123 'path=c-direct|family=channel|case=parked|waiters=1|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')" channel c-direct parked 1 4 cps; then
    setup_error "LB6 setup: detector accepted a c-direct control record with swapped optional keys"
  fi

  local drv_cd=(--scenario native-sync --mode cps --family channel --case parked --waiters 1 --iterations "$iters" --pin-cpus none --binary "$perf_bin")
  run_bounded bash bench/dispatch.sh --scenario native-sync --native-path c-direct --mode cps --family channel --case parked --waiters 1 --iterations "$iters" --pin-cpus none --binary "$perf_bin"
  require_exit "LB6 driver c-direct single" 0
  require_records "LB6 driver c-direct single" 1
  assert_ns_line 0 "LB6 driver c-direct single" channel c-direct parked 1 "$iters" cps

  run_bounded bash bench/dispatch.sh --scenario native-sync --native-path both --mode cps --family channel,mutex --case parked --waiters 1 --iterations "$iters" --pin-cpus none --binary "$perf_bin"
  require_exit "LB6 driver both pairing" 0
  require_records "LB6 driver both pairing" 4
  assert_ns_line 0 "LB6 driver both pairing" channel public parked 1 "$iters" cps
  assert_ns_line 1 "LB6 driver both pairing" channel c-direct parked 1 "$iters" cps
  assert_ns_line 2 "LB6 driver both pairing" mutex public parked 1 "$iters" cps
  assert_ns_line 3 "LB6 driver both pairing" mutex c-direct parked 1 "$iters" cps

  run_bounded bash bench/dispatch.sh --scenario native-sync --native-path public,c-direct --mode async --family semaphore --case cancel --waiters 2 --iterations "$iters" --pin-cpus none --binary "$perf_bin"
  require_exit "LB6 driver comma path pairing" 0
  require_records "LB6 driver comma path pairing" 2
  assert_ns_line 0 "LB6 driver comma path pairing" semaphore public cancel 2 "$iters" async
  assert_ns_line 1 "LB6 driver comma path pairing" semaphore c-direct cancel 2 "$iters" async

  run_driver_sel --scenario native-sync --family mutex --case close --iterations "$iters"
  require_exit "LB6 driver refusal mutex close" 2
  assert_empty_stdout "LB6 driver refusal mutex close"
  assert_stderr_re "LB6 driver refusal mutex close" 'case close is only supported for family channel'

  run_driver_sel --scenario native-sync --family semaphore --case close --iterations "$iters"
  require_exit "LB6 driver refusal semaphore close" 2
  assert_empty_stdout "LB6 driver refusal semaphore close"
  assert_stderr_re "LB6 driver refusal semaphore close" 'case close is only supported for family channel'

  run_driver_sel --scenario native-sync --family channel,mutex --case close --waiters 1 --iterations "$iters"
  require_exit "LB6 driver close filter" 0
  require_records "LB6 driver close filter" 1
  assert_ns_line 0 "LB6 driver close filter" channel public close 1 "$iters" cps
  assert_stderr_contains "LB6 driver close filter" 'skipping native-sync family=mutex case=close'

  expect_driver_refusal "LB6 driver refusal unknown native-path" '--native-path/BENCH_DISPATCH_NATIVE_PATH' --scenario native-sync --native-path bogus --iterations "$iters"
}

# --- shared campaign artifact helpers (LB7 and base-LB7) -------------------------------------

FIELD_VALUE=""
fetch_field() {
  local rec="$1" key="$2" rest tok n=0 val=""
  rest="$rec"
  while :; do
    tok="${rest%%|*}"
    case "$tok" in
      "$key="*)
        n=$((n + 1))
        val="${tok#"$key="}"
        ;;
    esac
    if [ "$tok" = "$rest" ]; then break; fi
    rest="${rest#*|}"
  done
  if [ "$n" -ne 1 ] || [ -z "$val" ]; then
    _err "missing, duplicate or empty field $key"
    return 1
  fi
  FIELD_VALUE="$val"
  return 0
}

is_power_two_num() {
  local n=$((10#$1))
  [ "$n" -gt 0 ] && [ $((n & (n - 1))) -eq 0 ]
}

check_int_range() {
  local v="$1" lo="$2" hi="$3" label="$4" n
  [[ "$v" =~ ^[0-9]+$ ]] || { _err "$label is not a nonnegative integer: $v"; return 1; }
  n=$((10#$v))
  if [ "$n" -lt "$lo" ] || [ "$n" -gt "$hi" ]; then
    _err "$label=$v out of range $lo..$hi"
    return 1
  fi
  return 0
}

load_nonblank() {
  local file="$1" line
  local -n _out="$2"
  _out=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *[![:space:]]*) _out+=("$line") ;;
    esac
  done <"$file"
}

validate_campaign_line() {
  local rec="$1" expected="$2" scenario mode iters repeat commit k
  local w s cap burst disp comp samples arm path wake tail
  local route handoff contention waiters family casev
  scenario="$(field "$rec" scenario)" || { _err "missing, duplicate or empty field scenario"; return 1; }
  [ "$scenario" = "$expected" ] || { _err "scenario=$scenario, expected $expected"; return 1; }
  mode="$(field "$rec" mode)" || { _err "missing, duplicate or empty field mode"; return 1; }
  iters="$(field "$rec" iterations)" || { _err "missing, duplicate or empty field iterations"; return 1; }
  repeat="$(field "$rec" repeat)" || { _err "missing, duplicate or empty field repeat"; return 1; }
  check_int_range "$iters" 1 1000000000 iterations || return 1
  check_int_range "$repeat" 1 1000000000 repeat || return 1
  case "$scenario" in
    handoff-dispatch)
      [ "$mode" = "cps" ] || { _err "handoff-dispatch mode=$mode, expected cps"; return 1; }
      record_is "$rec" bench "${REQ_KEYS[@]}" "${HD_KEYS[@]}" || {
        _err "handoff-dispatch line is not bench + required fields + handoff-dispatch optional chain in exact order"
        return 1
      }
      ;;
    handoff-matrix)
      [ "$mode" = "cps" ] || { _err "handoff-matrix mode=$mode, expected cps"; return 1; }
      record_is "$rec" bench "${REQ_KEYS[@]}" "${HM_KEYS[@]}" || {
        _err "handoff-matrix line is not bench + required fields + handoff-matrix optional chain in exact order"
        return 1
      }
      ;;
    native-sync)
      case "$mode" in
        async | cps) ;;
        *) _err "native-sync mode=$mode, expected async or cps"; return 1 ;;
      esac
      record_is "$rec" bench "${REQ_KEYS[@]}" "${NS_KEYS[@]}" || {
        _err "native-sync line is not bench + required fields + native-sync optional chain in exact order"
        return 1
      }
      ;;
    *)
      _err "unexpected campaign scenario '$scenario'"
      return 1
      ;;
  esac
  check_common "$rec" "$scenario" "$mode" "$iters" "$repeat" || return 1
  commit="$(field "$rec" commit)" || { _err "missing, duplicate or empty field commit"; return 1; }
  [ "$commit" = "$campaign_commit_full" ] || { _err "commit=$commit, expected $campaign_commit_full"; return 1; }

  local iters_n=$((10#$iters))
  case "$scenario" in
    handoff-dispatch)
      for k in workers streams capacity burst dispatched completed samples; do
        check_numeric_field "$rec" "$k" || return 1
      done
      fetch_field "$rec" workers || return 1; w="$FIELD_VALUE"
      fetch_field "$rec" streams || return 1; s="$FIELD_VALUE"
      fetch_field "$rec" capacity || return 1; cap="$FIELD_VALUE"
      fetch_field "$rec" burst || return 1; burst="$FIELD_VALUE"
      fetch_field "$rec" dispatched || return 1; disp="$FIELD_VALUE"
      fetch_field "$rec" completed || return 1; comp="$FIELD_VALUE"
      fetch_field "$rec" samples || return 1; samples="$FIELD_VALUE"
      fetch_field "$rec" arm || return 1; arm="$FIELD_VALUE"
      fetch_field "$rec" path || return 1; path="$FIELD_VALUE"
      fetch_field "$rec" wakeMode || return 1; wake="$FIELD_VALUE"
      fetch_field "$rec" tail || return 1; tail="$FIELD_VALUE"
      check_int_range "$w" 1 64 workers || return 1
      check_int_range "$s" 1 "$iters_n" streams || return 1
      check_int_range "$cap" 1 65536 capacity || return 1
      check_int_range "$burst" 1 64 burst || return 1
      local expected_items=$((iters_n * (10#$burst)))
      [ "$((10#$disp))" -eq "$expected_items" ] || { _err "dispatched=$disp, expected iterations*burst=$expected_items"; return 1; }
      [ "$((10#$comp))" -eq "$expected_items" ] || { _err "completed=$comp, expected iterations*burst=$expected_items"; return 1; }
      [ "$((10#$samples))" -eq "$iters_n" ] || { _err "samples=$samples, expected iterations=$iters_n"; return 1; }
      case "$arm" in spsc | mpsc | channel | home) ;; *) _err "invalid arm $arm"; return 1 ;; esac
      case "$path" in public | ffi) ;; *) _err "invalid path $path"; return 1 ;; esac
      case "$wake" in scheduler | native-poll | external | none) ;; *) _err "invalid wakeMode $wake"; return 1 ;; esac
      case "$tail" in none | close | drain | cancel) ;; *) _err "invalid tail $tail"; return 1 ;; esac
      case "$path" in
        ffi)
          if [ "$w" != 1 ] || [ "$s" != 1 ] || [ "$wake" != none ]; then
            _err "ffi row must have workers=1, streams=1, wakeMode=none (got $w/$s/$wake)"
            return 1
          fi
          [ "$arm" != home ] || { _err "ffi row arm home is unsupported"; return 1; }
          ;;
        public)
          case "$wake" in scheduler | native-poll | external) ;; *) _err "public row wakeMode=$wake is unsupported"; return 1 ;; esac
          ;;
      esac
      if [ "$arm" = "home" ]; then
        [ "$wake" = "scheduler" ] || { _err "home arm requires scheduler wake, got $wake"; return 1; }
        case "$tail" in none | close) ;; *) _err "home arm tail $tail is unsupported"; return 1 ;; esac
      elif [ "$arm" = "spsc" ]; then
        is_power_two_num "$cap" || { _err "spsc capacity $cap is not a power of two"; return 1; }
      elif [ "$arm" = "mpsc" ] || [ "$arm" = "channel" ]; then
        case "$tail" in none | close | drain) ;; *) _err "$arm arm tail $tail is unsupported"; return 1 ;; esac
      fi
      ;;
    handoff-matrix)
      for k in workers streams capacity burst contention dispatched completed samples; do
        check_numeric_field "$rec" "$k" || return 1
      done
      fetch_field "$rec" workers || return 1; w="$FIELD_VALUE"
      fetch_field "$rec" streams || return 1; s="$FIELD_VALUE"
      fetch_field "$rec" capacity || return 1; cap="$FIELD_VALUE"
      fetch_field "$rec" burst || return 1; burst="$FIELD_VALUE"
      fetch_field "$rec" route || return 1; route="$FIELD_VALUE"
      fetch_field "$rec" handoff || return 1; handoff="$FIELD_VALUE"
      fetch_field "$rec" contention || return 1; contention="$FIELD_VALUE"
      fetch_field "$rec" tail || return 1; tail="$FIELD_VALUE"
      fetch_field "$rec" dispatched || return 1; disp="$FIELD_VALUE"
      fetch_field "$rec" completed || return 1; comp="$FIELD_VALUE"
      fetch_field "$rec" samples || return 1; samples="$FIELD_VALUE"
      check_int_range "$w" 2 64 workers || return 1
      check_int_range "$s" 1 "$iters_n" streams || return 1
      check_int_range "$cap" 1 65536 capacity || return 1
      check_int_range "$burst" 1 64 burst || return 1
      case "$contention" in 0 | 1) ;; *) _err "invalid contention $contention"; return 1 ;; esac
      case "$route" in pinned-to-shared | shared-to-pinned | external) ;; *) _err "invalid route $route"; return 1 ;; esac
      case "$handoff" in inline | shared | mailbox | spsc | mpsc) ;; *) _err "invalid handoff $handoff"; return 1 ;; esac
      case "$tail" in none | close | drain | cancel) ;; *) _err "invalid tail $tail"; return 1 ;; esac
      case "$route:$handoff" in
        pinned-to-shared:inline | pinned-to-shared:shared | shared-to-pinned:mailbox | shared-to-pinned:spsc | shared-to-pinned:mpsc | external:inline | external:spsc | external:mpsc) ;;
        *) _err "invalid route/handoff pair $route/$handoff"; return 1 ;;
      esac
      case "$handoff:$tail" in
        inline:none | shared:none | mailbox:none | mailbox:close | spsc:none | spsc:close | spsc:drain | spsc:cancel | mpsc:none | mpsc:close | mpsc:drain) ;;
        *) _err "invalid handoff/tail pair $handoff/$tail"; return 1 ;;
      esac
      if [ "$handoff" = "spsc" ]; then
        is_power_two_num "$cap" || { _err "spsc capacity $cap is not a power of two"; return 1; }
      fi
      local hm_items=$((iters_n * (10#$burst)))
      [ "$((10#$disp))" -eq "$hm_items" ] || { _err "dispatched=$disp, expected iterations*burst=$hm_items"; return 1; }
      [ "$((10#$comp))" -eq "$hm_items" ] || { _err "completed=$comp, expected iterations*burst=$hm_items"; return 1; }
      [ "$((10#$samples))" -eq "$iters_n" ] || { _err "samples=$samples, expected iterations=$iters_n"; return 1; }
      ;;
    native-sync)
      for k in waiters completed samples; do
        check_numeric_field "$rec" "$k" || return 1
      done
      fetch_field "$rec" family || return 1; family="$FIELD_VALUE"
      fetch_field "$rec" path || return 1; path="$FIELD_VALUE"
      fetch_field "$rec" case || return 1; casev="$FIELD_VALUE"
      fetch_field "$rec" waiters || return 1; waiters="$FIELD_VALUE"
      fetch_field "$rec" completed || return 1; comp="$FIELD_VALUE"
      fetch_field "$rec" samples || return 1; samples="$FIELD_VALUE"
      check_int_range "$waiters" 1 256 waiters || return 1
      case "$family" in channel | mutex | semaphore) ;; *) _err "invalid family $family"; return 1 ;; esac
      case "$path" in public | c-direct) ;; *) _err "invalid path $path"; return 1 ;; esac
      case "$casev" in contention | parked | cancel | close) ;; *) _err "invalid case $casev"; return 1 ;; esac
      if [ "$casev" = "close" ] && [ "$family" != "channel" ]; then
        _err "unsupported close case for family $family"
        return 1
      fi
      [ "$((10#$comp))" -eq "$iters_n" ] || { _err "completed=$comp, expected iterations=$iters_n"; return 1; }
      [ "$((10#$samples))" -eq "$iters_n" ] || { _err "samples=$samples, expected iterations=$iters_n"; return 1; }
      ;;
  esac
  return 0
}

sidecar_common_sections_ok() {
  local file="$1"
  [ -f "$file" ] || { _err "sidecar missing: $file"; return 1; }
  grep -q -E '^- \*\*Measured commit:\*\*' "$file" || { _err "sidecar missing Measured commit field"; return 1; }
  grep -q -E '^## Commands$' "$file" || { _err "sidecar missing Commands section"; return 1; }
  grep -q -E '^## Load ranges' "$file" || { _err "sidecar missing Load ranges section"; return 1; }
  grep -q -E '^## File index$' "$file" || { _err "sidecar missing File index section"; return 1; }
  return 0
}

extract_sidecar_section() {
  local file="$1" heading_re="$2" out="$3"
  awk -v h="$heading_re" '
    $0 ~ h { insec = 1; next }
    insec && /^## / { exit }
    insec { print }
  ' "$file" >"$out"
  [ -s "$out" ]
}

assert_file_contains() {
  local ctx="$1" file="$2" text="$3"
  grep -Fq -- "$text" "$file" || then_failed "$ctx Then: required text is missing from artifact" "file=$file" "text=$text"
}

assert_file_matches() {
  local ctx="$1" file="$2" re="$3"
  grep -Eq -- "$re" "$file" || then_failed "$ctx Then: artifact does not match the required pattern" "file=$file" "pattern=$re"
}

load_minmax() {
  local idx="$1" mode="$2"
  shift 2
  awk -v idx="$idx" -v mode="$mode" '
    BEGIN { have = 0; mn = 0; mx = 0 }
    {
      n = split($0, parts, "|")
      for (i = 1; i <= n; i++) {
        if (parts[i] ~ /^loadBefore=/ || parts[i] ~ /^loadAfter=/) {
          v = parts[i]
          sub(/^[^=]*=/, "", v)
          m = split(v, a, "/")
          if (m >= 3) {
            x = a[idx] + 0
            if (!have) { mn = x; mx = x; have = 1 }
            else { if (x < mn) mn = x; if (x > mx) mx = x }
          }
        }
      }
    }
    END {
      if (!have) exit 1
      if (mode == "min") printf "%.2f", mn
      else printf "%.2f", mx
    }
  ' "$@"
}

LOAD_MIN=""
LOAD_MAX=""
load_range_into() {
  local idx="$1"
  shift
  LOAD_MIN="$(load_minmax "$idx" min "$@")" || return 1
  LOAD_MAX="$(load_minmax "$idx" max "$@")" || return 1
  return 0
}

sidecar_range_match() {
  local ctx="$1" line="$2" label="$3" mn="$4" mx="$5"
  local mn_esc="${mn//./\\.}" mx_esc="${mx//./\\.}"
  local re="${label} ${mn_esc}[^0-9]+${mx_esc}"
  if ! printf '%s\n' "$line" | grep -Eq -- "$re"; then
    then_failed "$ctx Then: sidecar range does not match the raw records" \
      "expected=$label $mn..$mx" "line=[$line]" "pattern=$re"
  fi
}

trim_cell() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

attr_cell_ok() {
  local cell="$1" i v
  local -a parts=() nums=()
  IFS='/' read -r -a parts <<<"$cell"
  [ "${#parts[@]}" -eq 4 ] || { _err "attribution cell is not four slash-separated numbers: [$cell]"; return 1; }
  for i in 0 1 2 3; do
    v="$(trim_cell "${parts[$i]}")"
    [[ "$v" =~ ^[0-9]+$ ]] || { _err "attribution cell has a non-numeric value: [$cell]"; return 1; }
    nums[$i]="$v"
  done
  if [ "$((10#${nums[1]}))" -gt "$((10#${nums[2]}))" ] || [ "$((10#${nums[2]}))" -gt "$((10#${nums[3]}))" ]; then
    _err "attribution cell percentile order violated: [$cell]"
    return 1
  fi
  return 0
}

require_seen() {
  local ctx="$1" desc="$2" arr_name="$3"
  shift 3
  local -n _seen="$arr_name"
  local v
  for v in "$@"; do
    [ -n "${_seen[$v]:-}" ] || then_failed "$ctx Then: coverage is missing $desc=$v"
  done
}

# --- LB7 — campaign raw records and metadata sidecar ------------------------------------------

run_LB7() {
  local hd_file="bench/results/handoff-dispatch-2e95c3a.txt"
  local hm_file="bench/results/handoff-matrix-2e95c3a.txt"
  local ns_file="bench/results/native-sync-2e95c3a.txt"
  local sidecar="bench/results/campaign-2e95c3a.md"
  local f
  for f in "$hd_file" "$hm_file" "$ns_file" "$sidecar"; do
    [ -f "$f" ] || then_failed "LB7 Then: campaign artifact is missing" "path=$f"
  done

  local -a hd_lines=() hm_lines=() ns_lines=()
  load_nonblank "$hd_file" hd_lines
  load_nonblank "$hm_file" hm_lines
  load_nonblank "$ns_file" ns_lines
  [ "${#hd_lines[@]}" -eq 144 ] || then_failed "LB7 Then: handoff-dispatch raw line count mismatch" "got=${#hd_lines[@]}" "expected=144"
  [ "${#hm_lines[@]}" -eq 275 ] || then_failed "LB7 Then: handoff-matrix raw line count mismatch" "got=${#hm_lines[@]}" "expected=275"
  [ "${#ns_lines[@]}" -eq 120 ] || then_failed "LB7 Then: native-sync raw line count mismatch" "got=${#ns_lines[@]}" "expected=120"

  local -A hd_arms=() hd_paths=() hd_wakes=() hd_caps=() hd_bursts=() hd_workers=() hd_streams=() hd_tails=()
  local i line arm path wake cap burst workers streams tail
  for i in "${!hd_lines[@]}"; do
    line="${hd_lines[$i]}"
    validate_campaign_line "$line" handoff-dispatch ||
      then_failed "LB7 handoff-dispatch line $((i + 1)) Then: record contract violated" "$CHECK_ERR" "line=[$line]"
    fetch_field "$line" arm || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing arm" "$CHECK_ERR"
    arm="$FIELD_VALUE"
    fetch_field "$line" path || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing path" "$CHECK_ERR"; path="$FIELD_VALUE"
    fetch_field "$line" wakeMode || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing wakeMode" "$CHECK_ERR"; wake="$FIELD_VALUE"
    fetch_field "$line" capacity || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing capacity" "$CHECK_ERR"; cap="$FIELD_VALUE"
    fetch_field "$line" burst || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing burst" "$CHECK_ERR"; burst="$FIELD_VALUE"
    fetch_field "$line" workers || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing workers" "$CHECK_ERR"; workers="$FIELD_VALUE"
    fetch_field "$line" streams || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing streams" "$CHECK_ERR"; streams="$FIELD_VALUE"
    fetch_field "$line" tail || then_failed "LB7 handoff-dispatch line $((i + 1)) Then: missing tail" "$CHECK_ERR"; tail="$FIELD_VALUE"
    hd_arms["$arm"]=1
    hd_paths["$path"]=1
    hd_wakes["$wake"]=1
    hd_caps["$cap"]=1
    hd_bursts["$burst"]=1
    hd_workers["$workers"]=1
    hd_streams["$streams"]=1
    hd_tails["$tail"]=1
  done
  require_seen "LB7 handoff-dispatch" "arm" hd_arms spsc mpsc channel home
  require_seen "LB7 handoff-dispatch" "path" hd_paths public ffi
  require_seen "LB7 handoff-dispatch" "wakeMode" hd_wakes scheduler native-poll external none
  require_seen "LB7 handoff-dispatch" "capacity" hd_caps 1 8 64 256
  require_seen "LB7 handoff-dispatch" "burst" hd_bursts 1 8
  require_seen "LB7 handoff-dispatch" "workers" hd_workers 1 2 4
  require_seen "LB7 handoff-dispatch" "streams" hd_streams 1 4 16
  require_seen "LB7 handoff-dispatch" "tail" hd_tails none close drain cancel

  local -A hm_routes=() hm_handoffs=() hm_contention=() hm_caps=() hm_bursts=() hm_workers=() hm_streams=() hm_tails=()
  local route handoff contention
  for i in "${!hm_lines[@]}"; do
    line="${hm_lines[$i]}"
    validate_campaign_line "$line" handoff-matrix ||
      then_failed "LB7 handoff-matrix line $((i + 1)) Then: record contract violated" "$CHECK_ERR" "line=[$line]"
    fetch_field "$line" route || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing route" "$CHECK_ERR"; route="$FIELD_VALUE"
    fetch_field "$line" handoff || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing handoff" "$CHECK_ERR"; handoff="$FIELD_VALUE"
    fetch_field "$line" contention || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing contention" "$CHECK_ERR"; contention="$FIELD_VALUE"
    fetch_field "$line" capacity || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing capacity" "$CHECK_ERR"; cap="$FIELD_VALUE"
    fetch_field "$line" burst || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing burst" "$CHECK_ERR"; burst="$FIELD_VALUE"
    fetch_field "$line" workers || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing workers" "$CHECK_ERR"; workers="$FIELD_VALUE"
    fetch_field "$line" streams || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing streams" "$CHECK_ERR"; streams="$FIELD_VALUE"
    fetch_field "$line" tail || then_failed "LB7 handoff-matrix line $((i + 1)) Then: missing tail" "$CHECK_ERR"; tail="$FIELD_VALUE"
    hm_routes["$route"]=1
    hm_handoffs["$handoff"]=1
    hm_contention["$contention"]=1
    hm_caps["$cap"]=1
    hm_bursts["$burst"]=1
    hm_workers["$workers"]=1
    hm_streams["$streams"]=1
    hm_tails["$tail"]=1
  done
  require_seen "LB7 handoff-matrix" "route" hm_routes pinned-to-shared shared-to-pinned external
  require_seen "LB7 handoff-matrix" "handoff" hm_handoffs inline shared mailbox spsc mpsc
  require_seen "LB7 handoff-matrix" "contention" hm_contention 0 1
  require_seen "LB7 handoff-matrix" "capacity" hm_caps 8 64
  require_seen "LB7 handoff-matrix" "burst" hm_bursts 1 8
  require_seen "LB7 handoff-matrix" "workers" hm_workers 2 4
  require_seen "LB7 handoff-matrix" "streams" hm_streams 1 4
  require_seen "LB7 handoff-matrix" "tail" hm_tails none close drain cancel

  local -A ns_modes=() ns_families=() ns_cases=() ns_waiters=() ns_paths=()
  local mode family casev waiters
  for i in "${!ns_lines[@]}"; do
    line="${ns_lines[$i]}"
    validate_campaign_line "$line" native-sync ||
      then_failed "LB7 native-sync line $((i + 1)) Then: record contract violated" "$CHECK_ERR" "line=[$line]"
    fetch_field "$line" mode || then_failed "LB7 native-sync line $((i + 1)) Then: missing mode" "$CHECK_ERR"; mode="$FIELD_VALUE"
    fetch_field "$line" family || then_failed "LB7 native-sync line $((i + 1)) Then: missing family" "$CHECK_ERR"; family="$FIELD_VALUE"
    fetch_field "$line" case || then_failed "LB7 native-sync line $((i + 1)) Then: missing case" "$CHECK_ERR"; casev="$FIELD_VALUE"
    fetch_field "$line" waiters || then_failed "LB7 native-sync line $((i + 1)) Then: missing waiters" "$CHECK_ERR"; waiters="$FIELD_VALUE"
    fetch_field "$line" path || then_failed "LB7 native-sync line $((i + 1)) Then: missing path" "$CHECK_ERR"; path="$FIELD_VALUE"
    ns_modes["$mode"]=1
    ns_families["$family"]=1
    ns_cases["$casev"]=1
    ns_waiters["$waiters"]=1
    ns_paths["$path"]=1
  done
  require_seen "LB7 native-sync" "mode" ns_modes async cps
  require_seen "LB7 native-sync" "family" ns_families channel mutex semaphore
  require_seen "LB7 native-sync" "case" ns_cases contention parked cancel close
  require_seen "LB7 native-sync" "waiters" ns_waiters 1 2 8
  require_seen "LB7 native-sync" "path" ns_paths public c-direct

  [ $(((${#ns_lines[@]}) % 2)) -eq 0 ] || then_failed "LB7 native-sync pairing Then: odd record count" "count=${#ns_lines[@]}"
  local pub_line cd_line pub_path cd_path k pv cv
  for ((i = 0; i < ${#ns_lines[@]}; i += 2)); do
    pub_line="${ns_lines[$i]}"
    cd_line="${ns_lines[$((i + 1))]}"
    fetch_field "$pub_line" path || then_failed "LB7 native-sync pairing line $((i + 1)) Then: missing path" "$CHECK_ERR"; pub_path="$FIELD_VALUE"
    fetch_field "$cd_line" path || then_failed "LB7 native-sync pairing line $((i + 2)) Then: missing path" "$CHECK_ERR"; cd_path="$FIELD_VALUE"
    [ "$pub_path" = "public" ] || then_failed "LB7 native-sync pairing Then: even line is not public" "line=$((i + 1))" "path=$pub_path"
    [ "$cd_path" = "c-direct" ] || then_failed "LB7 native-sync pairing Then: following line is not c-direct" "line=$((i + 2))" "path=$cd_path"
    for k in family case waiters mode iterations; do
      fetch_field "$pub_line" "$k" || then_failed "LB7 native-sync pairing Then: missing $k on public line" "$CHECK_ERR"
      pv="$FIELD_VALUE"
      fetch_field "$cd_line" "$k" || then_failed "LB7 native-sync pairing Then: missing $k on c-direct line" "$CHECK_ERR"
      cv="$FIELD_VALUE"
      [ "$pv" = "$cv" ] || then_failed "LB7 native-sync pairing Then: public and c-direct $k differ" "line=$((i + 1))" "public=$pv" "c-direct=$cv"
    done
  done

  sidecar_common_sections_ok "$sidecar" || then_failed "LB7 sidecar Then: common sidecar fields missing" "$CHECK_ERR"
  assert_file_contains "LB7 sidecar" "$sidecar" "$campaign_commit_full"
  assert_file_matches "LB7 sidecar" "$sidecar" '`2e95c3a`'
  assert_file_contains "LB7 sidecar" "$sidecar" 'bec0b2a'
  assert_file_contains "LB7 sidecar" "$sidecar" 'c893760'
  assert_file_contains "LB7 sidecar" "$sidecar" 'guanyin'
  assert_file_contains "LB7 sidecar" "$sidecar" 'AMD Ryzen 9 7950X3D 16-Core Processor'
  assert_file_contains "LB7 sidecar" "$sidecar" '6.18.67'
  assert_file_contains "LB7 sidecar" "$sidecar" 'NixOS 27.05'
  assert_file_contains "LB7 sidecar" "$sidecar" 'pinning=0-31'
  assert_file_matches "LB7 sidecar" "$sidecar" '32 online logical CPUs|cores=32'

  local om1 ox1 om5 ox5 om15 ox15
  load_range_into 1 "$hd_file" "$hm_file" "$ns_file" || then_failed "LB7 sidecar load ranges Then: cannot compute 1-minute overall range from raw records"
  om1="$LOAD_MIN" ox1="$LOAD_MAX"
  load_range_into 2 "$hd_file" "$hm_file" "$ns_file" || then_failed "LB7 sidecar load ranges Then: cannot compute 5-minute overall range from raw records"
  om5="$LOAD_MIN" ox5="$LOAD_MAX"
  load_range_into 3 "$hd_file" "$hm_file" "$ns_file" || then_failed "LB7 sidecar load ranges Then: cannot compute 15-minute overall range from raw records"
  om15="$LOAD_MIN" ox15="$LOAD_MAX"
  [ "$om1" = "1.19" ] && [ "$ox1" = "4.38" ] && [ "$om5" = "2.47" ] && [ "$ox5" = "3.23" ] && [ "$om15" = "2.78" ] && [ "$ox15" = "3.03" ] ||
    then_failed "LB7 sidecar load ranges Then: computed overall ranges differ from the recorded campaign ranges" \
      "computed=$om1-$ox1/$om5-$ox5/$om15-$ox15" "expected=1.19-4.38/2.47-3.23/2.78-3.03"
  local overall_line
  overall_line="$(grep -m1 -F -- '- **Campaign overall:**' "$sidecar" || true)"
  [ -n "$overall_line" ] || then_failed "LB7 sidecar load ranges Then: missing Campaign overall line"
  sidecar_range_match "LB7 sidecar load ranges" "$overall_line" "1-minute" "$om1" "$ox1"
  sidecar_range_match "LB7 sidecar load ranges" "$overall_line" "5-minute" "$om5" "$ox5"
  sidecar_range_match "LB7 sidecar load ranges" "$overall_line" "15-minute" "$om15" "$ox15"

  local fp label label_file fm1 fx1 fm5 fx5 fm15 fx15 label_line
  for fp in "handoff-dispatch:$hd_file" "handoff-matrix:$hm_file" "native-sync:$ns_file"; do
    label="${fp%%:*}"
    label_file="${fp#*:}"
    load_range_into 1 "$label_file" || then_failed "LB7 sidecar load ranges Then: cannot compute $label 1-minute range"
    fm1="$LOAD_MIN" fx1="$LOAD_MAX"
    load_range_into 2 "$label_file" || then_failed "LB7 sidecar load ranges Then: cannot compute $label 5-minute range"
    fm5="$LOAD_MIN" fx5="$LOAD_MAX"
    load_range_into 3 "$label_file" || then_failed "LB7 sidecar load ranges Then: cannot compute $label 15-minute range"
    fm15="$LOAD_MIN" fx15="$LOAD_MAX"
    label_line="$(grep -m1 -E "^- \\*\\*${label}:\\*\\*" "$sidecar" || true)"
    [ -n "$label_line" ] || then_failed "LB7 sidecar load ranges Then: missing per-file load range line" "label=$label"
    sidecar_range_match "LB7 sidecar load ranges $label" "$label_line" "1-minute" "$fm1" "$fx1"
    sidecar_range_match "LB7 sidecar load ranges $label" "$label_line" "5-minute" "$fm5" "$fx5"
    sidecar_range_match "LB7 sidecar load ranges $label" "$label_line" "15-minute" "$fm15" "$fx15"
  done

  local cmd_file="$tmp/lb7-commands.txt"
  extract_sidecar_section "$sidecar" '^## Commands$' "$cmd_file" || then_failed "LB7 sidecar Then: Commands section is missing or empty"
  local text
  for text in \
    'bash bench/dispatch.sh --scenario handoff-dispatch' \
    'bash bench/dispatch.sh --scenario handoff-matrix' \
    'bash bench/dispatch.sh --scenario native-sync' \
    '--commit' '--arm' '--lane-path' '--wake' '--capacity' '--burst' '--workers' '--streams' \
    '--tail' '--route' '--handoff' '--contention' '--family' '--case' '--waiters' \
    '--native-path' '--iterations' '--repeats' '--pin-cpus'; do
    assert_file_contains "LB7 sidecar commands" "$cmd_file" "$text"
  done

  local coverage_file="$tmp/lb7-coverage.txt"
  extract_sidecar_section "$sidecar" '^## Coverage$' "$coverage_file" || then_failed "LB7 sidecar Then: Coverage section is missing or empty"
  for text in handoff-dispatch handoff-matrix native-sync arms paths 'wake modes' capacities bursts workers streams tails routes handoffs contention families cases waiters; do
    assert_file_contains "LB7 sidecar coverage" "$coverage_file" "$text"
  done

  local limits_file="$tmp/lb7-limits.txt"
  extract_sidecar_section "$sidecar" '^## Limits$' "$limits_file" || then_failed "LB7 sidecar Then: Limits section is missing or empty"
  for text in 'Local host, not fixed-worker' 'Single repeat' 'iterations=200' 'No perfstat' '--perf-stat' \
    SharedWake scheduler native-poll ExternalWorker external '**Tails.**' C-direct synchronous \
    'bare native waiter nodes' 'attribution scopes' 'Compiled async cancel' 'FFI baselines' \
    'Timing rows are printed evidence'; do
    assert_file_contains "LB7 sidecar limits" "$limits_file" "$text"
  done

  local attr_file="$tmp/lb7-attribution.txt"
  extract_sidecar_section "$sidecar" '^### native-sync: public versus C-direct attribution$' "$attr_file" ||
    then_failed "LB7 sidecar Then: native-sync attribution section is missing or empty"
  assert_file_contains "LB7 sidecar attribution" "$attr_file" '| mode | family | case | waiters | public | c-direct |'
  local -A at_modes=() at_families=() at_cases=() at_waiters=()
  local row row_mode row_family row_case row_waiters public_cell cd_cell attr_rows=0
  while IFS= read -r row; do
    case "$row" in
      \|*) ;;
      *) continue ;;
    esac
    local -a cells=()
    IFS='|' read -r -a cells <<<"$row"
    [ "${#cells[@]}" -eq 7 ] || continue
    row_mode="$(trim_cell "${cells[1]}")"
    case "$row_mode" in
      mode | '' ) continue ;;
    esac
    if [[ "$row_mode" =~ ^-+$ ]]; then continue; fi
    if ! [[ "$row_mode" =~ ^(async|cps)$ ]]; then
      continue
    fi
    row_family="$(trim_cell "${cells[2]}")"
    row_case="$(trim_cell "${cells[3]}")"
    row_waiters="$(trim_cell "${cells[4]}")"
    public_cell="$(trim_cell "${cells[5]}")"
    cd_cell="$(trim_cell "${cells[6]}")"
    case "$row_family" in channel | mutex | semaphore) ;; *) then_failed "LB7 sidecar attribution Then: invalid family in row" "row=$row" ;; esac
    case "$row_case" in contention | parked | cancel | close) ;; *) then_failed "LB7 sidecar attribution Then: invalid case in row" "row=$row" ;; esac
    case "$row_waiters" in 1 | 2 | 8) ;; *) then_failed "LB7 sidecar attribution Then: invalid waiters in row" "row=$row" ;; esac
    attr_cell_ok "$public_cell" || then_failed "LB7 sidecar attribution Then: invalid public cell" "$CHECK_ERR" "row=$row"
    attr_cell_ok "$cd_cell" || then_failed "LB7 sidecar attribution Then: invalid c-direct cell" "$CHECK_ERR" "row=$row"
    at_modes["$row_mode"]=1
    at_families["$row_family"]=1
    at_cases["$row_case"]=1
    at_waiters["$row_waiters"]=1
    attr_rows=$((attr_rows + 1))
  done <"$attr_file"
  [ "$attr_rows" -eq 60 ] || then_failed "LB7 sidecar attribution Then: expected 60 paired attribution rows" "got=$attr_rows"
  require_seen "LB7 sidecar attribution" "mode" at_modes async cps
  require_seen "LB7 sidecar attribution" "family" at_families channel mutex semaphore
  require_seen "LB7 sidecar attribution" "case" at_cases contention parked cancel close
  require_seen "LB7 sidecar attribution" "waiters" at_waiters 1 2 8

  local index_file="$tmp/lb7-fileindex.txt"
  extract_sidecar_section "$sidecar" '^## File index$' "$index_file" || then_failed "LB7 sidecar Then: File index section is missing or empty"
  for text in handoff-dispatch-2e95c3a.txt handoff-matrix-2e95c3a.txt native-sync-2e95c3a.txt campaign-2e95c3a.md; do
    assert_file_contains "LB7 sidecar file index" "$index_file" "$text"
  done
  local hd_index hm_index ns_index
  hd_index="$(grep -m1 -F -- 'handoff-dispatch-2e95c3a.txt' "$index_file" || true)"
  hm_index="$(grep -m1 -F -- 'handoff-matrix-2e95c3a.txt' "$index_file" || true)"
  ns_index="$(grep -m1 -F -- 'native-sync-2e95c3a.txt' "$index_file" || true)"
  printf '%s\n' "$hd_index" | grep -Fq '144' || then_failed "LB7 sidecar file index Then: handoff-dispatch row does not bind count 144" "line=[$hd_index]"
  printf '%s\n' "$hm_index" | grep -Fq '275' || then_failed "LB7 sidecar file index Then: handoff-matrix row does not bind count 275" "line=[$hm_index]"
  printf '%s\n' "$ns_index" | grep -Fq '120' || then_failed "LB7 sidecar file index Then: native-sync row does not bind count 120" "line=[$ns_index]"

  return 0
}

# --- shared documentation contract helpers (LB8 and base-LB8) ---------------------------------

four_number_cell_ok() {
  local cell="$1" i v
  local -a parts=() nums=()
  IFS='/' read -r -a parts <<<"$cell"
  [ "${#parts[@]}" -eq 4 ] || { _err "cell is not four slash-separated numbers: [$cell]"; return 1; }
  for i in 0 1 2 3; do
    v="$(trim_cell "${parts[$i]}")"
    [[ "$v" =~ ^[0-9]+$ ]] || { _err "cell has a non-numeric value: [$cell]"; return 1; }
    nums[$i]="$v"
  done
  if [ "$((10#${nums[1]}))" -gt "$((10#${nums[2]}))" ] || [ "$((10#${nums[2]}))" -gt "$((10#${nums[3]}))" ]; then
    _err "cell percentile order violated: [$cell]"
    return 1
  fi
  return 0
}

percentile_cells_ok() {
  local p50="$1" p99="$2" p999="$3"
  [[ "$p50" =~ ^[0-9]+$ && "$p99" =~ ^[0-9]+$ && "$p999" =~ ^[0-9]+$ ]] ||
    { _err "percentile cells are not nonnegative integers: $p50/$p99/$p999"; return 1; }
  if [ "$((10#$p50))" -gt "$((10#$p99))" ] || [ "$((10#$p99))" -gt "$((10#$p999))" ]; then
    _err "percentile cells out of order: $p50/$p99/$p999"
    return 1
  fi
  return 0
}

doc_table_rows() {
  local file="$1" header="$2"
  awk -v hdr="$header" '
    found {
      if ($0 ~ /^\|/) {
        line = $0
        gsub(/[| -]/, "", line)
        if (line == "") next
        print
      } else exit
    }
    $0 == hdr { found = 1 }
  ' "$file"
}

ROW_CELLS=()
parse_table_row() {
  local row="$1"
  ROW_CELLS=()
  IFS='|' read -r -a ROW_CELLS <<<"$row"
}

doc_heading_lines() {
  local file="$1"
  grep -E '^## [0-9]+\.' "$file" || true
}

# --- LB8 — docs/PERFORMANCE.md measured commit and attribution limits -------------------------

run_LB8() {
  local doc="docs/PERFORMANCE.md"
  [ -f "$doc" ] || then_failed "LB8 Then: required documentation file is missing" "path=$doc"

  local intro="$tmp/lb8-intro.txt"
  awk '/^## / { exit } { print }' "$doc" >"$intro"
  [ -s "$intro" ] || then_failed "LB8 intro Then: intro paragraphs are missing or empty"
  assert_file_contains "LB8 intro" "$intro" '§14 records the indicative handoff and native-sync instrumentation campaign on `2e95c3a`'
  assert_file_contains "LB8 intro" "$intro" '../bench/results/'
  assert_file_contains "LB8 intro" "$intro" '../bench/results/campaign-2e95c3a.md'
  assert_file_contains "LB8 intro" "$intro" '§12'
  assert_file_contains "LB8 intro" "$intro" '88d4b13'
  assert_file_contains "LB8 intro" "$intro" '§13'
  assert_file_contains "LB8 intro" "$intro" 'b4c4a0a'
  assert_file_contains "LB8 intro" "$intro" '2780314'
  assert_file_contains "LB8 intro" "$intro" '§10'
  assert_file_contains "LB8 intro" "$intro" '§11'

  local -a numbered=()
  mapfile -t numbered < <(doc_heading_lines "$doc")
  [ "${#numbered[@]}" -ge 14 ] || then_failed "LB8 headings Then: expected numbered sections 1 through 14" "count=${#numbered[@]}"
  local i
  for i in $(seq 1 13); do
    case "${numbered[$((i - 1))]}" in
      "## $i. "*) ;;
      *) then_failed "LB8 headings Then: section $i heading is missing or out of order" "got=${numbered[$((i - 1))]}" ;;
    esac
  done
  local h14="## 14. Indicative handoff and native-sync instrumentation campaign (measured on 2e95c3a)"
  [ "${numbered[13]}" = "$h14" ] || then_failed "LB8 headings Then: section 14 heading does not match" "got=${numbered[13]}" "expected=$h14"
  assert_file_contains "LB8 headings" "$doc" '## 12. The v0.20.0 cloud-isolated baseline (measured on 88d4b13)'
  assert_file_contains "LB8 headings" "$doc" '## 13. The 0.21.0 benchmark coverage expansion (fixed-worker campaign on b4c4a0a and local smoke on 2780314)'
  assert_file_contains "LB8 headings" "$doc" '88d4b13'
  assert_file_contains "LB8 headings" "$doc" 'b4c4a0a'
  assert_file_contains "LB8 headings" "$doc" '2780314'

  local s14="$tmp/lb8-s14.txt"
  extract_sidecar_section "$doc" '^## 14[.] ' "$s14" || then_failed "LB8 Then: section 14 is missing or empty"
  assert_file_contains "LB8 section 14" "$s14" "$campaign_commit_full"
  assert_file_matches "LB8 section 14" "$s14" '`2e95c3a`'
  assert_file_contains "LB8 section 14" "$s14" 'bec0b2a'
  assert_file_contains "LB8 section 14" "$s14" 'c893760'
  assert_file_contains "LB8 section 14" "$s14" '2026-12-17'
  assert_file_contains "LB8 section 14" "$s14" 'guanyin'
  assert_file_contains "LB8 section 14" "$s14" 'AMD Ryzen 9 7950X3D 16-Core Processor'
  assert_file_contains "LB8 section 14" "$s14" '32 online logical CPUs'
  assert_file_contains "LB8 section 14" "$s14" '6.18.67'
  assert_file_contains "LB8 section 14" "$s14" 'NixOS 27.05'
  assert_file_contains "LB8 section 14" "$s14" 'cores=32'
  assert_file_contains "LB8 section 14" "$s14" 'pinning=0-31'
  assert_file_contains "LB8 section 14" "$s14" '1.19-4.38 / 2.47-3.23 / 2.78-3.03'
  assert_file_contains "LB8 section 14" "$s14" '1.19-3.02 / 2.47-2.80 / 2.78-2.89'
  assert_file_contains "LB8 section 14" "$s14" '2.86-4.38 / 2.77-3.16 / 2.88-3.00'
  assert_file_contains "LB8 section 14" "$s14" '3.70-4.28 / 3.08-3.23 / 2.98-3.03'

  local rel
  for rel in handoff-dispatch-2e95c3a.txt handoff-matrix-2e95c3a.txt native-sync-2e95c3a.txt campaign-2e95c3a.md; do
    assert_file_contains "LB8 links" "$s14" "../bench/results/$rel"
    [ -f "bench/results/$rel" ] || then_failed "LB8 links Then: linked artifact target is missing in the tree" "path=bench/results/$rel"
  done

  local text
  for text in \
    'bash bench/dispatch.sh --scenario handoff-dispatch' \
    'bash bench/dispatch.sh --scenario handoff-matrix' \
    'bash bench/dispatch.sh --scenario native-sync' \
    '--commit "$M"' \
    '--arm' '--lane-path' '--wake' '--capacity' '--burst' '--workers' '--streams' '--tail' \
    '--route' '--handoff' '--contention' '--family' '--case' '--waiters' '--native-path'; do
    assert_file_contains "LB8 commands" "$s14" "$text"
  done

  local cov_line
  cov_line="$(grep -m1 '^- `handoff-dispatch-2e95c3a.txt`: ' "$s14" || true)"
  printf '%s\n' "$cov_line" | grep -Fq '144' || then_failed "LB8 coverage Then: handoff-dispatch coverage line does not bind 144" "line=[$cov_line]"
  cov_line="$(grep -m1 '^- `handoff-matrix-2e95c3a.txt`: ' "$s14" || true)"
  printf '%s\n' "$cov_line" | grep -Fq '275' || then_failed "LB8 coverage Then: handoff-matrix coverage line does not bind 275" "line=[$cov_line]"
  cov_line="$(grep -m1 '^- `native-sync-2e95c3a.txt`: ' "$s14" || true)"
  printf '%s\n' "$cov_line" | grep -Fq '120' || then_failed "LB8 coverage Then: native-sync coverage line does not bind 120" "line=[$cov_line]"
  for text in 144 275 120 arms paths 'wake modes' capacities bursts workers streams tails routes handoffs contention families cases waiters public c-direct; do
    assert_file_contains "LB8 coverage" "$s14" "$text"
  done

  # handoff-dispatch minimum table
  local header="| path / wakeMode / arm | settings | nsPerOp / p50Ns / p99Ns / p999Ns | measured on |"
  local -a rows=()
  mapfile -t rows < <(doc_table_rows "$s14" "$header")
  [ "${#rows[@]}" -gt 0 ] || then_failed "LB8 handoff-dispatch table Then: minimum per path/wake/arm table is missing or has no rows"
  local row measured timing
  for row in "${rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 5 ] || then_failed "LB8 handoff-dispatch table Then: row does not have four columns" "row=$row"
    measured="$(trim_cell "${ROW_CELLS[4]}")"
    [ "$measured" = '`2e95c3a`' ] || then_failed "LB8 handoff-dispatch table Then: row is not named as measured on 2e95c3a" "row=$row"
    timing="$(trim_cell "${ROW_CELLS[3]}")"
    four_number_cell_ok "$timing" || then_failed "LB8 handoff-dispatch table Then: timing cell is malformed" "$CHECK_ERR" "row=$row"
  done

  # handoff-dispatch capacity sweep table
  header="| capacity | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |"
  mapfile -t rows < <(doc_table_rows "$s14" "$header")
  [ "${#rows[@]}" -gt 0 ] || then_failed "LB8 handoff-dispatch capacity table Then: capacity sweep table is missing or has no rows"
  local -A hd_caps_seen=()
  local cap
  for row in "${rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 7 ] || then_failed "LB8 handoff-dispatch capacity table Then: row does not have six columns" "row=$row"
    cap="$(trim_cell "${ROW_CELLS[1]}")"
    hd_caps_seen["$cap"]=1
    measured="$(trim_cell "${ROW_CELLS[6]}")"
    [ "$measured" = '`2e95c3a`' ] || then_failed "LB8 handoff-dispatch capacity table Then: row is not named as measured on 2e95c3a" "row=$row"
    percentile_cells_ok "$(trim_cell "${ROW_CELLS[3]}")" "$(trim_cell "${ROW_CELLS[4]}")" "$(trim_cell "${ROW_CELLS[5]}")" ||
      then_failed "LB8 handoff-dispatch capacity table Then: percentile cells malformed or unordered" "$CHECK_ERR" "row=$row"
    [[ "$(trim_cell "${ROW_CELLS[2]}")" =~ ^[0-9]+$ ]] || then_failed "LB8 handoff-dispatch capacity table Then: nsPerOp cell is not numeric" "row=$row"
  done
  require_seen "LB8 handoff-dispatch capacity table" "capacity" hd_caps_seen 1 8 64 256

  # handoff-dispatch external wake tails table
  header="| arm | tail | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |"
  mapfile -t rows < <(doc_table_rows "$s14" "$header")
  [ "${#rows[@]}" -gt 0 ] || then_failed "LB8 handoff-dispatch tails table Then: external wake tails table is missing or has no rows"
  local -A hd_tail_arms=() hd_tail_tails=()
  local arm tail
  for row in "${rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 8 ] || then_failed "LB8 handoff-dispatch tails table Then: row does not have seven columns" "row=$row"
    arm="$(trim_cell "${ROW_CELLS[1]}")"
    tail="$(trim_cell "${ROW_CELLS[2]}")"
    hd_tail_arms["$arm"]=1
    hd_tail_tails["$tail"]=1
    measured="$(trim_cell "${ROW_CELLS[7]}")"
    [ "$measured" = '`2e95c3a`' ] || then_failed "LB8 handoff-dispatch tails table Then: row is not named as measured on 2e95c3a" "row=$row"
    percentile_cells_ok "$(trim_cell "${ROW_CELLS[4]}")" "$(trim_cell "${ROW_CELLS[5]}")" "$(trim_cell "${ROW_CELLS[6]}")" ||
      then_failed "LB8 handoff-dispatch tails table Then: percentile cells malformed or unordered" "$CHECK_ERR" "row=$row"
    [[ "$(trim_cell "${ROW_CELLS[3]}")" =~ ^[0-9]+$ ]] || then_failed "LB8 handoff-dispatch tails table Then: nsPerOp cell is not numeric" "row=$row"
  done
  require_seen "LB8 handoff-dispatch tails table" "arm" hd_tail_arms channel mpsc spsc
  require_seen "LB8 handoff-dispatch tails table" "tail" hd_tail_tails none close drain cancel

  # handoff-matrix route/handoff table
  header="| route / handoff | settings | nsPerOp / p50Ns / p99Ns / p999Ns | measured on |"
  mapfile -t rows < <(doc_table_rows "$s14" "$header")
  [ "${#rows[@]}" -gt 0 ] || then_failed "LB8 handoff-matrix table Then: route/handoff table is missing or has no rows"
  local -A hm_pairs_seen=()
  local pair_label
  for row in "${rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 5 ] || then_failed "LB8 handoff-matrix table Then: route/handoff row does not have four columns" "row=$row"
    pair_label="$(trim_cell "${ROW_CELLS[1]}")"
    hm_pairs_seen["$pair_label"]=1
    measured="$(trim_cell "${ROW_CELLS[4]}")"
    [ "$measured" = '`2e95c3a`' ] || then_failed "LB8 handoff-matrix table Then: row is not named as measured on 2e95c3a" "row=$row"
    four_number_cell_ok "$(trim_cell "${ROW_CELLS[3]}")" || then_failed "LB8 handoff-matrix table Then: timing cell is malformed" "$CHECK_ERR" "row=$row"
  done
  require_seen "LB8 handoff-matrix table" "route/handoff" hm_pairs_seen \
    'external / inline' 'external / mpsc' 'external / spsc' \
    'pinned-to-shared / inline' 'pinned-to-shared / shared' \
    'shared-to-pinned / mailbox' 'shared-to-pinned / mpsc' 'shared-to-pinned / spsc'

  # handoff-matrix contention table
  header="| route | handoff | contention | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |"
  mapfile -t rows < <(doc_table_rows "$s14" "$header")
  [ "${#rows[@]}" -gt 0 ] || then_failed "LB8 handoff-matrix contention table Then: contention table is missing or has no rows"
  local -A hm_cont_routes=() hm_cont_handoffs=() hm_cont_values=()
  local route handoff contention
  for row in "${rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 9 ] || then_failed "LB8 handoff-matrix contention table Then: row does not have eight columns" "row=$row"
    route="$(trim_cell "${ROW_CELLS[1]}")"
    handoff="$(trim_cell "${ROW_CELLS[2]}")"
    contention="$(trim_cell "${ROW_CELLS[3]}")"
    hm_cont_routes["$route"]=1
    hm_cont_handoffs["$handoff"]=1
    hm_cont_values["$contention"]=1
    measured="$(trim_cell "${ROW_CELLS[8]}")"
    [ "$measured" = '`2e95c3a`' ] || then_failed "LB8 handoff-matrix contention table Then: row is not named as measured on 2e95c3a" "row=$row"
    percentile_cells_ok "$(trim_cell "${ROW_CELLS[5]}")" "$(trim_cell "${ROW_CELLS[6]}")" "$(trim_cell "${ROW_CELLS[7]}")" ||
      then_failed "LB8 handoff-matrix contention table Then: percentile cells malformed or unordered" "$CHECK_ERR" "row=$row"
    [[ "$(trim_cell "${ROW_CELLS[4]}")" =~ ^[0-9]+$ ]] || then_failed "LB8 handoff-matrix contention table Then: nsPerOp cell is not numeric" "row=$row"
  done
  require_seen "LB8 handoff-matrix contention table" "route" hm_cont_routes external pinned-to-shared shared-to-pinned
  require_seen "LB8 handoff-matrix contention table" "handoff" hm_cont_handoffs inline shared spsc
  require_seen "LB8 handoff-matrix contention table" "contention" hm_cont_values 0 1

  # handoff-matrix tails table
  header="| route | handoff | tail | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |"
  mapfile -t rows < <(doc_table_rows "$s14" "$header")
  [ "${#rows[@]}" -gt 0 ] || then_failed "LB8 handoff-matrix tails table Then: tails table is missing or has no rows"
  local -A hm_tail_routes=() hm_tail_handoffs=() hm_tail_values=()
  for row in "${rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 9 ] || then_failed "LB8 handoff-matrix tails table Then: row does not have eight columns" "row=$row"
    route="$(trim_cell "${ROW_CELLS[1]}")"
    handoff="$(trim_cell "${ROW_CELLS[2]}")"
    tail="$(trim_cell "${ROW_CELLS[3]}")"
    hm_tail_routes["$route"]=1
    hm_tail_handoffs["$handoff"]=1
    hm_tail_values["$tail"]=1
    measured="$(trim_cell "${ROW_CELLS[8]}")"
    [ "$measured" = '`2e95c3a`' ] || then_failed "LB8 handoff-matrix tails table Then: row is not named as measured on 2e95c3a" "row=$row"
    percentile_cells_ok "$(trim_cell "${ROW_CELLS[5]}")" "$(trim_cell "${ROW_CELLS[6]}")" "$(trim_cell "${ROW_CELLS[7]}")" ||
      then_failed "LB8 handoff-matrix tails table Then: percentile cells malformed or unordered" "$CHECK_ERR" "row=$row"
    [[ "$(trim_cell "${ROW_CELLS[4]}")" =~ ^[0-9]+$ ]] || then_failed "LB8 handoff-matrix tails table Then: nsPerOp cell is not numeric" "row=$row"
  done
  require_seen "LB8 handoff-matrix tails table" "route" hm_tail_routes external shared-to-pinned
  require_seen "LB8 handoff-matrix tails table" "handoff" hm_tail_handoffs mailbox mpsc spsc
  require_seen "LB8 handoff-matrix tails table" "tail" hm_tail_values close drain cancel

  # native-sync public-versus-c-direct attribution table
  header="| mode | family | case | waiters | public | c-direct | measured on |"
  mapfile -t rows < <(doc_table_rows "$s14" "$header")
  [ "${#rows[@]}" -eq 60 ] || then_failed "LB8 native-sync attribution table Then: expected 60 attribution rows" "got=${#rows[@]}"
  local -A at_modes=() at_families=() at_cases=() at_waiters=()
  local mode family casev waiters public_cell cd_cell
  for row in "${rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 8 ] || then_failed "LB8 native-sync attribution table Then: row does not have seven columns" "row=$row"
    mode="$(trim_cell "${ROW_CELLS[1]}")"
    family="$(trim_cell "${ROW_CELLS[2]}")"
    casev="$(trim_cell "${ROW_CELLS[3]}")"
    waiters="$(trim_cell "${ROW_CELLS[4]}")"
    public_cell="$(trim_cell "${ROW_CELLS[5]}")"
    cd_cell="$(trim_cell "${ROW_CELLS[6]}")"
    measured="$(trim_cell "${ROW_CELLS[7]}")"
    case "$mode" in async | cps) ;; *) then_failed "LB8 native-sync attribution table Then: invalid mode" "row=$row" ;; esac
    case "$family" in channel | mutex | semaphore) ;; *) then_failed "LB8 native-sync attribution table Then: invalid family" "row=$row" ;; esac
    case "$casev" in contention | parked | cancel | close) ;; *) then_failed "LB8 native-sync attribution table Then: invalid case" "row=$row" ;; esac
    case "$waiters" in 1 | 2 | 8) ;; *) then_failed "LB8 native-sync attribution table Then: invalid waiters" "row=$row" ;; esac
    [ "$measured" = '`2e95c3a`' ] || then_failed "LB8 native-sync attribution table Then: row is not named as measured on 2e95c3a" "row=$row"
    four_number_cell_ok "$public_cell" || then_failed "LB8 native-sync attribution table Then: public cell is malformed" "$CHECK_ERR" "row=$row"
    four_number_cell_ok "$cd_cell" || then_failed "LB8 native-sync attribution table Then: c-direct cell is malformed" "$CHECK_ERR" "row=$row"
    at_modes["$mode"]=1
    at_families["$family"]=1
    at_cases["$casev"]=1
    at_waiters["$waiters"]=1
  done
  require_seen "LB8 native-sync attribution table" "mode" at_modes async cps
  require_seen "LB8 native-sync attribution table" "family" at_families channel mutex semaphore
  require_seen "LB8 native-sync attribution table" "case" at_cases contention parked cancel close
  require_seen "LB8 native-sync attribution table" "waiters" at_waiters 1 2 8

  local limits="$tmp/lb8-limits.txt"
  extract_sidecar_section "$s14" '^### 14[.]5 Attribution limits of this campaign$' "$limits" ||
    then_failed "LB8 limits Then: attribution limits subsection is missing or empty"
  local limits_flat="$tmp/lb8-limits-flat.txt"
  tr '\n' ' ' <"$limits" | tr -s ' ' >"$limits_flat"
  limits="$limits_flat"
  for text in \
    'Local host, not fixed-worker' 'local workstation' guanyin \
    'Single repeat, 200 iterations (FFI 1000)' 'repeats=1' 'iterations=200' 'iterations=1000' 'speedup' \
    'No perfstat counters or profiles' '--perf-stat' \
    SharedWake scheduler native-poll ExternalWorker 'Mpsc.attachOwner' 'SpscConsumer.deliverWake' \
    'not an autonomous blocking SPSC' 'ExternalWorker.spawn' 'target-local mutex' shutdownAndWait \
    mailbox 'not supported on' \
    '**Tails.**' 'fresh handoff' 'outside the timed span' 'seals data and control' 'Mpsc.finish' \
    'no `cancel` tail' \
    'Public rows measure' 'Lean wrapper' 'C-direct rows measure' 'np_sync_*' 'synchronous at the C layer' \
    'bare native waiter nodes' 'attribution scopes' 'rather than equivalent' \
    'Compiled async cancel' 'fresh primitive' 'without a timing threshold' \
    'FFI baselines' 'single-thread' 'wakeMode=none' \
    'Timing rows are printed evidence' 'No contract or driver assertion compares elapsed durations' \
    'percentile ordering and refusal classes only'; do
    assert_file_contains "LB8 limits" "$limits" "$text"
  done

  return 0
}

# --- base observation selectors (c893760) -----------------------------------------------------

base_emit() {
  local role="$1" scenario="$2"
  shift 2
  local line="lb|role=$role|scenario=$scenario|baseCommit=$base_commit"
  local tok
  for tok in "$@"; do
    line="$line|$tok"
  done
  printf '%s\n' "$line"
}

surface_grep_count() {
  local pat="$1"
  shift
  grep -R -F -n --exclude='lane-benchmark-contract.sh' --exclude='lane-benchmark-contract.md' -- "$pat" "$@" 2>/dev/null | wc -l | tr -d ' '
}

surface_grep_files() {
  local pat="$1"
  shift
  grep -R -F -l --exclude='lane-benchmark-contract.sh' --exclude='lane-benchmark-contract.md' -- "$pat" "$@" 2>/dev/null | sort -u
}

list_scenario_names() {
  local file="$1" line
  local -a toks=()
  while IFS= read -r line; do
    mapfile -t toks < <(tokens "$line")
    if [ "${#toks[@]}" -ge 2 ] && [ "${toks[0]}" = "scenario" ]; then
      printf '%s\n' "${toks[1]}"
    fi
  done <"$file"
}

list_line_for() {
  local file="$1" name="$2" line
  local -a toks=()
  while IFS= read -r line; do
    mapfile -t toks < <(tokens "$line")
    if [ "${#toks[@]}" -ge 3 ] && [ "${toks[0]}" = "scenario" ] && [ "${toks[1]}" = "$name" ]; then
      printf '%s\n' "$line"
      return 0
    fi
  done <"$file"
  return 1
}

adapter_presence_count() {
  local n
  n="$(grep -c -E '^def (SharedWake|ExternalWorker|WakeRegistration) :' LeanIn/Runtime/Net.lean 2>/dev/null || true)"
  printf '%s' "${n:-0}"
}

base_absence_count() {
  # base_absence_count <ctx> <regex> args...
  local ctx="$1" re="$2"
  shift 2
  run_exec "$@"
  require_exit "$ctx" 2
  assert_empty_stdout "$ctx"
  assert_stderr_re "$ctx" "$re"
}

run_base_LB1() {
  build_perf_dispatch
  run_exec --scenario dispatch --mode cps --iterations 20 --commit base >/dev/null 2>&1 || true

  # absence evidence
  base_absence_count "base-LB1 absence exe scenario" "unknown scenario 'handoff-dispatch'" --scenario handoff-dispatch --mode cps --iterations 20
  local exe_c=(--arm spsc --path ffi --capacity 8 --burst 1 --wake external --tail close)
  local exe_v=(spsc ffi 8 1 external close)
  local i n=0
  for i in 0 1 2 3 4 5; do
    run_exec --scenario dispatch --mode cps --iterations 20 "${exe_c[$i]}" "${exe_v[$i]}"
    require_exit "base-LB1 absence exe flag ${exe_c[$i]}" 2
    assert_empty_stdout "base-LB1 absence exe flag ${exe_c[$i]}"
    assert_stderr_re "base-LB1 absence exe flag ${exe_c[$i]}" 'unknown or incomplete argument'
    n=$((n + 1))
  done
  local exe_flag_refusals=$n

  run_exec --list-scenarios
  require_exit "base-LB1 absence exe list" 0
  cp "$LAST_OUT" "$tmp/base-lb1-exe-list.txt"
  local list_count
  list_count=$(wc -l <"$tmp/base-lb1-exe-list.txt" | tr -d ' ')
  [ "$list_count" -eq 5 ] || then_failed "base-LB1 absence Then: base executable list should have five scenarios" "count=$list_count"
  local new_list_names=0
  for i in handoff-dispatch handoff-matrix native-sync; do
    if list_line_for "$tmp/base-lb1-exe-list.txt" "$i" >/dev/null; then new_list_names=$((new_list_names + 1)); fi
  done
  [ "$new_list_names" -eq 0 ] || then_failed "base-LB1 absence Then: base executable list exposes a new scenario name" "count=$new_list_names"

  run_driver_sel --scenario handoff-dispatch --iterations 20
  require_exit "base-LB1 absence driver scenario" 2
  assert_empty_stdout "base-LB1 absence driver scenario"
  assert_stderr_re "base-LB1 absence driver scenario" "unknown scenario 'handoff-dispatch'"

  local drv_c=(--arm spsc --lane-path ffi --wake external --capacity 1 --burst 1 --tail close)
  local drv_v=(spsc ffi external 1 1 close)
  n=0
  for i in 0 1 2 3 4 5; do
    run_driver_sel --scenario dispatch --iterations 20 "${drv_c[$i]}" "${drv_v[$i]}"
    require_exit "base-LB1 absence driver flag ${drv_c[$i]}" 2
    assert_empty_stdout "base-LB1 absence driver flag ${drv_c[$i]}"
    assert_stderr_re "base-LB1 absence driver flag ${drv_c[$i]}" 'unknown or incomplete argument'
    n=$((n + 1))
  done
  local driver_flag_refusals=$n

  base_emit absence-evidence LB1 \
    "exeScenarioStatus=2" "exeScenarioStdoutLines=0" "exeScenarioStderr=unknown-scenario" \
    "exeFlagRefusals=$exe_flag_refusals" "exeListScenarioCount=$list_count" "exeListNewNames=$new_list_names" \
    "driverScenarioStatus=2" "driverScenarioStdoutLines=0" "driverFlagRefusals=$driver_flag_refusals"

  # detector validity control
  run_exec --scenario dispatch --mode cps --iterations 20 --commit base
  require_exit "base-LB1 control exe dispatch" 0
  require_one_record "base-LB1 control exe dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 20 1 || then_failed "base-LB1 control exe dispatch Then: record failed the shared parser" "$CHECK_ERR" "record=[$LAST_LINE]"
  bind_field "$LAST_LINE" commit base || then_failed "base-LB1 control exe dispatch Then: commit override did not bind" "$CHECK_ERR"

  run_driver_sel --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 20
  require_exit "base-LB1 control driver dispatch" 0
  require_one_record "base-LB1 control driver dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 20 1 || then_failed "base-LB1 control driver dispatch Then: record failed the shared parser" "$CHECK_ERR" "record=[$LAST_LINE]"

  run_bounded bash bench/dispatch.sh --list
  require_exit "base-LB1 control driver list" 0
  cp "$LAST_OUT" "$tmp/base-lb1-drv-list.txt"
  if ! list_line_for "$tmp/base-lb1-exe-list.txt" dispatch | grep -q '^scenario|dispatch|modes=cps|description=.'; then
    then_failed "base-LB1 control Then: executable list detector did not find dispatch"
  fi
  if ! list_line_for "$tmp/base-lb1-drv-list.txt" dispatch | grep -q '^scenario|dispatch|modes=cps|description=.'; then
    then_failed "base-LB1 control Then: driver list detector did not find dispatch"
  fi
  local adapters
  adapters="$(adapter_presence_count)"
  [ "$adapters" -eq 3 ] || then_failed "base-LB1 control Then: merged adapters not all present in LeanIn/Runtime/Net.lean" "found=$adapters expected=3"

  base_emit detector-validity-control LB1 \
    "exeDispatchStatus=0" "exeDispatchRecord=parsed" "exeDispatchScenario=dispatch" "exeDispatchCommit=base" \
    "driverDispatchStatus=0" "driverDispatchRecord=parsed" \
    "exeListDispatch=present" "driverListDispatch=present" "adaptersPresent=$adapters"

  # equivalent exposure check
  local impl=0 n1 docs=0 d1 doc_waiters tests_new=0 t1 tests_ns t_files
  for i in handoff-dispatch handoff-matrix native-sync; do
    n1="$(surface_grep_count "$i" LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh)"
    impl=$((impl + n1))
  done
  for i in --arm --lane-path --native-path --family --case --waiters; do
    n1="$(surface_grep_count "$i" LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh)"
    impl=$((impl + n1))
  done
  [ "$impl" -eq 0 ] || then_failed "base-LB1 equivalent Then: new names or options occurred in base implementation" "count=$impl"

  for i in handoff-dispatch handoff-matrix native-sync; do
    n1="$(surface_grep_count "$i" bench/PROTOCOL.md docs/PERFORMANCE.md)"
    docs=$((docs + n1))
  done
  for i in --arm --lane-path --native-path --family --case; do
    n1="$(surface_grep_count "$i" bench/PROTOCOL.md docs/PERFORMANCE.md)"
    docs=$((docs + n1))
  done
  doc_waiters="$(surface_grep_count --waiters bench/PROTOCOL.md docs/PERFORMANCE.md)"
  [ "$docs" -eq 0 ] || then_failed "base-LB1 equivalent Then: new scenario names or options occurred in base documentation" "count=$docs"
  [ "$doc_waiters" -gt 0 ] || then_failed "base-LB1 equivalent Then: expected pre-existing perfBench --waiters documentation not found" "count=$doc_waiters"

  for i in handoff-dispatch handoff-matrix --arm --lane-path --native-path --family --case --waiters; do
    n1="$(surface_grep_count "$i" tests/)"
    tests_new=$((tests_new + n1))
  done
  [ "$tests_new" -eq 0 ] || then_failed "base-LB1 equivalent Then: new scenario names or options occurred in base tests" "count=$tests_new"
  tests_ns="$(surface_grep_count native-sync tests/)"
  [ "$tests_ns" -gt 0 ] || then_failed "base-LB1 equivalent Then: expected pre-existing tests/native-sync occurrence not found" "count=$tests_ns"
  t_files="$(surface_grep_files native-sync tests/)"
  while IFS= read -r i; do
    [ -n "$i" ] || continue
    case "$i" in
      tests/native-sync*) ;;
      *) then_failed "base-LB1 equivalent Then: native-sync occurrence outside pre-existing tests/native-sync fixture" "file=$i" ;;
    esac
  done <<<"$t_files"

  [ -f tests/spsc-handoff/SpscBench.lean ] || then_failed "base-LB1 equivalent Then: pre-existing spsc fixture missing" "path=tests/spsc-handoff/SpscBench.lean"
  [ -f tests/mpsc-handoff/bench.sh ] || then_failed "base-LB1 equivalent Then: pre-existing mpsc fixture missing" "path=tests/mpsc-handoff/bench.sh"
  local spsc_proto mpsc_marker
  spsc_proto="$(grep -c -F -- 'spsc-bench|' tests/spsc-handoff/SpscBench.lean 2>/dev/null || true)"
  mpsc_marker="$(grep -c -F -- 'mpsc-hot' tests/mpsc-handoff/bench.sh 2>/dev/null || true)"
  [ "${spsc_proto:-0}" -gt 0 ] || then_failed "base-LB1 equivalent Then: spsc fixture protocol marker missing"
  [ "${mpsc_marker:-0}" -gt 0 ] || then_failed "base-LB1 equivalent Then: mpsc fixture marker missing"

  base_emit equivalent-exposure-check LB1 \
    "implementationNewOccurrences=$impl" "docsNewOccurrences=$docs" "testsNewOccurrences=$tests_new" \
    "docWaitersPreExisting=$doc_waiters" "testsNativeSyncPreExisting=$tests_ns" \
    "nonEquivalentFixtures=2" "existingScenarioCount=$list_count" "equivalentExposure=none"

  exit 3
}

run_base_LB2() {
  build_perf_dispatch

  base_absence_count "base-LB2 absence exe scenario" "unknown scenario 'handoff-matrix'" --scenario handoff-matrix --mode cps --iterations 20
  local exe_c=(--route pinned-to-shared --handoff inline --contention 0)
  local exe_v=(pinned-to-shared inline 0)
  local i n=0
  for i in 0 1 2; do
    run_exec --scenario dispatch --mode cps --iterations 20 "${exe_c[$i]}" "${exe_v[$i]}"
    require_exit "base-LB2 absence exe flag ${exe_c[$i]}" 2
    assert_empty_stdout "base-LB2 absence exe flag ${exe_c[$i]}"
    assert_stderr_re "base-LB2 absence exe flag ${exe_c[$i]}" 'unknown or incomplete argument'
    n=$((n + 1))
  done
  local exe_flag_refusals=$n

  run_exec --list-scenarios
  require_exit "base-LB2 absence exe list" 0
  cp "$LAST_OUT" "$tmp/base-lb2-exe-list.txt"
  if list_line_for "$tmp/base-lb2-exe-list.txt" handoff-matrix >/dev/null; then
    then_failed "base-LB2 absence Then: base executable list exposes handoff-matrix"
  fi

  run_driver_sel --scenario handoff-matrix --iterations 20
  require_exit "base-LB2 absence driver scenario" 2
  assert_empty_stdout "base-LB2 absence driver scenario"
  assert_stderr_re "base-LB2 absence driver scenario" "unknown scenario 'handoff-matrix'"

  local drv_c=(--route pinned-to-shared --handoff inline --contention off)
  local drv_v=(pinned-to-shared inline off)
  n=0
  for i in 0 1 2; do
    run_driver_sel --scenario dispatch --iterations 20 "${drv_c[$i]}" "${drv_v[$i]}"
    require_exit "base-LB2 absence driver flag ${drv_c[$i]}" 2
    assert_empty_stdout "base-LB2 absence driver flag ${drv_c[$i]}"
    assert_stderr_re "base-LB2 absence driver flag ${drv_c[$i]}" 'unknown or incomplete argument'
    n=$((n + 1))
  done
  local driver_flag_refusals=$n

  base_emit absence-evidence LB2 \
    "exeScenarioStatus=2" "exeScenarioStdoutLines=0" "exeScenarioStderr=unknown-scenario" \
    "exeFlagRefusals=$exe_flag_refusals" "exeListHasHandoffMatrix=no" \
    "driverScenarioStatus=2" "driverScenarioStdoutLines=0" "driverFlagRefusals=$driver_flag_refusals"

  run_exec --scenario dispatch --mode cps --iterations 20 --commit base
  require_exit "base-LB2 control exe dispatch" 0
  require_one_record "base-LB2 control exe dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 20 1 || then_failed "base-LB2 control exe dispatch Then: record failed the shared parser" "$CHECK_ERR"

  run_driver_sel --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 20
  require_exit "base-LB2 control driver dispatch" 0
  require_one_record "base-LB2 control driver dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 20 1 || then_failed "base-LB2 control driver dispatch Then: record failed the shared parser" "$CHECK_ERR"

  run_bounded bash bench/dispatch.sh --list
  require_exit "base-LB2 control driver list" 0
  cp "$LAST_OUT" "$tmp/base-lb2-drv-list.txt"
  list_line_for "$tmp/base-lb2-exe-list.txt" dispatch | grep -q '^scenario|dispatch|modes=cps|description=.' ||
    then_failed "base-LB2 control Then: executable list detector did not find dispatch"
  list_line_for "$tmp/base-lb2-drv-list.txt" dispatch | grep -q '^scenario|dispatch|modes=cps|description=.' ||
    then_failed "base-LB2 control Then: driver list detector did not find dispatch"
  local adapters
  adapters="$(adapter_presence_count)"
  [ "$adapters" -eq 3 ] || then_failed "base-LB2 control Then: merged adapters not all present" "found=$adapters expected=3"
  base_emit detector-validity-control LB2 \
    "exeDispatchStatus=0" "exeDispatchRecord=parsed" "driverDispatchStatus=0" "driverDispatchRecord=parsed" \
    "exeListDispatch=present" "driverListDispatch=present" "adaptersPresent=$adapters"

  local eq=0 n1
  for i in handoff-matrix --route --handoff --contention --lane-path; do
    n1="$(surface_grep_count "$i" LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh bench/PROTOCOL.md docs/PERFORMANCE.md tests/)"
    eq=$((eq + n1))
  done
  [ "$eq" -eq 0 ] || then_failed "base-LB2 equivalent Then: new route surface occurred in base surfaces" "count=$eq"
  base_emit equivalent-exposure-check LB2 \
    "surfaceOccurrences=$eq" "existingVariants=3" "routeAxis=absent" "contentionSpin=absent" "tails=absent" "externalRoute=absent" "equivalentExposure=none"

  exit 3
}

run_base_LB3() {
  build_perf_dispatch

  base_absence_count "base-LB3 absence exe scenario" "unknown scenario 'native-sync'" --scenario native-sync --mode cps --iterations 20
  local exe_c=(--family channel --case parked --waiters 1)
  local exe_v=(channel parked 1)
  local i n=0
  for i in 0 1 2; do
    run_exec --scenario dispatch --mode cps --iterations 20 "${exe_c[$i]}" "${exe_v[$i]}"
    require_exit "base-LB3 absence exe flag ${exe_c[$i]}" 2
    assert_empty_stdout "base-LB3 absence exe flag ${exe_c[$i]}"
    assert_stderr_re "base-LB3 absence exe flag ${exe_c[$i]}" 'unknown or incomplete argument'
    n=$((n + 1))
  done
  local exe_flag_refusals=$n

  run_exec --list-scenarios
  require_exit "base-LB3 absence exe list" 0
  cp "$LAST_OUT" "$tmp/base-lb3-exe-list.txt"
  if list_line_for "$tmp/base-lb3-exe-list.txt" native-sync >/dev/null; then
    then_failed "base-LB3 absence Then: base executable list exposes native-sync"
  fi

  run_driver_sel --scenario native-sync --iterations 20
  require_exit "base-LB3 absence driver scenario" 2
  assert_empty_stdout "base-LB3 absence driver scenario"
  assert_stderr_re "base-LB3 absence driver scenario" "unknown scenario 'native-sync'"

  local drv_c=(--family channel --case parked --waiters 1 --native-path public)
  local drv_v=(channel parked 1 public)
  n=0
  for i in 0 1 2 3; do
    run_driver_sel --scenario dispatch --iterations 20 "${drv_c[$i]}" "${drv_v[$i]}"
    require_exit "base-LB3 absence driver flag ${drv_c[$i]}" 2
    assert_empty_stdout "base-LB3 absence driver flag ${drv_c[$i]}"
    assert_stderr_re "base-LB3 absence driver flag ${drv_c[$i]}" 'unknown or incomplete argument'
    n=$((n + 1))
  done
  local driver_flag_refusals=$n

  run_driver_sel --scenario dispatch --mode async --iterations 20
  require_exit "base-LB3 absence driver async mode" 2
  assert_empty_stdout "base-LB3 absence driver async mode"
  assert_stderr_re "base-LB3 absence driver async mode" 'must be cps'

  base_emit absence-evidence LB3 \
    "exeScenarioStatus=2" "exeScenarioStdoutLines=0" "exeScenarioStderr=unknown-scenario" \
    "exeFlagRefusals=$exe_flag_refusals" "exeListHasNativeSync=no" \
    "driverScenarioStatus=2" "driverScenarioStdoutLines=0" "driverFlagRefusals=$driver_flag_refusals" \
    "driverAsyncModeStatus=2" "driverAsyncModeStderr=must-be-cps"

  run_exec --scenario dispatch --mode cps --iterations 20 --commit base
  require_exit "base-LB3 control exe dispatch" 0
  require_one_record "base-LB3 control exe dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 20 1 || then_failed "base-LB3 control exe dispatch Then: record failed the shared parser" "$CHECK_ERR"

  run_driver_sel --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 20
  require_exit "base-LB3 control driver dispatch" 0
  require_one_record "base-LB3 control driver dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 20 1 || then_failed "base-LB3 control driver dispatch Then: record failed the shared parser" "$CHECK_ERR"

  local task_externs
  task_externs="$(grep -c -F -- '@[extern "np_sync_chan_try_send"] private opaque' LeanIn/Task/Sync.lean 2>/dev/null || true)"
  [ "${task_externs:-0}" -ge 1 ] || then_failed "base-LB3 control Then: Task.Sync native core extern not found" "found=${task_externs:-0}"
  local adapters
  adapters="$(adapter_presence_count)"
  [ "$adapters" -eq 3 ] || then_failed "base-LB3 control Then: merged adapters not all present" "found=$adapters expected=3"

  base_emit detector-validity-control LB3 \
    "exeDispatchStatus=0" "exeDispatchRecord=parsed" "driverDispatchStatus=0" "driverDispatchRecord=parsed" \
    "driverKnownOptions=accepted" "taskSyncNativeExtern=present" "adaptersPresent=$adapters"

  local impl=0 n1 docs=0 doc_waiters tests_new=0 tests_ns t_files
  for i in native-sync --family --case --waiters --native-path; do
    n1="$(surface_grep_count "$i" LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh)"
    impl=$((impl + n1))
  done
  [ "$impl" -eq 0 ] || then_failed "base-LB3 equivalent Then: new native-sync surface occurred in base implementation" "count=$impl"
  for i in native-sync --family --case --native-path; do
    n1="$(surface_grep_count "$i" bench/PROTOCOL.md docs/PERFORMANCE.md)"
    docs=$((docs + n1))
  done
  doc_waiters="$(surface_grep_count --waiters bench/PROTOCOL.md docs/PERFORMANCE.md)"
  [ "$docs" -eq 0 ] || then_failed "base-LB3 equivalent Then: new native-sync surface occurred in base documentation" "count=$docs"
  [ "$doc_waiters" -gt 0 ] || then_failed "base-LB3 equivalent Then: expected pre-existing perfBench --waiters documentation not found"
  for i in --family --case --waiters --native-path; do
    n1="$(surface_grep_count "$i" tests/)"
    tests_new=$((tests_new + n1))
  done
  [ "$tests_new" -eq 0 ] || then_failed "base-LB3 equivalent Then: new native options occurred in base tests" "count=$tests_new"
  tests_ns="$(surface_grep_count native-sync tests/)"
  [ "$tests_ns" -gt 0 ] || then_failed "base-LB3 equivalent Then: expected pre-existing tests/native-sync occurrence not found"
  t_files="$(surface_grep_files native-sync tests/)"
  while IFS= read -r i; do
    [ -n "$i" ] || continue
    case "$i" in
      tests/native-sync*) ;;
      *) then_failed "base-LB3 equivalent Then: native-sync occurrence outside pre-existing tests/native-sync fixture" "file=$i" ;;
    esac
  done <<<"$t_files"
  local perfbench_native=0
  for i in 'scenario|channel|' 'scenario|mutex|' 'scenario|semaphore|'; do
    n1="$(grep -c -F -- "$i" bench/runtime.sh 2>/dev/null || true)"
    perfbench_native=$((perfbench_native + n1))
  done
  [ "$perfbench_native" -eq 3 ] || then_failed "base-LB3 equivalent Then: expected three pre-existing perfBench native scenarios" "count=$perfbench_native"

  base_emit equivalent-exposure-check LB3 \
    "implementationNewOccurrences=$impl" "docsNewOccurrences=$docs" "testsNewOccurrences=$tests_new" \
    "docWaitersPreExisting=$doc_waiters" "testsNativeSyncPreExisting=$tests_ns" \
    "perfBenchNativeScenarios=$perfbench_native" "perfBenchNativeSyncAttribution=0" \
    "nonEquivalentFixtures=2" "equivalentExposure=none"

  exit 3
}

run_base_LB4() {
  build_perf_dispatch

  run_exec --list-scenarios
  require_exit "base-LB4 absence exe list" 0
  cp "$LAST_OUT" "$tmp/base-lb4-exe-list.txt"
  run_bounded bash bench/dispatch.sh --list
  require_exit "base-LB4 absence driver list" 0
  cp "$LAST_OUT" "$tmp/base-lb4-drv-list.txt"
  local list_count
  list_count=$(wc -l <"$tmp/base-lb4-exe-list.txt" | tr -d ' ')
  [ "$list_count" -eq 5 ] || then_failed "base-LB4 absence Then: base lists should have five scenarios" "count=$list_count"
  local i n
  for i in handoff-dispatch handoff-matrix native-sync; do
    if list_line_for "$tmp/base-lb4-exe-list.txt" "$i" >/dev/null; then
      then_failed "base-LB4 absence Then: base executable list exposes $i"
    fi
    if list_line_for "$tmp/base-lb4-drv-list.txt" "$i" >/dev/null; then
      then_failed "base-LB4 absence Then: base driver list exposes $i"
    fi
  done

  run_exec --scenario dispatch --mode cps --iterations 20 --wake external
  require_exit "base-LB4 absence exe wake external" 2
  assert_empty_stdout "base-LB4 absence exe wake external"
  assert_stderr_re "base-LB4 absence exe wake external" 'unknown or incomplete argument'
  run_exec --scenario dispatch --mode cps --iterations 20 --route external
  require_exit "base-LB4 absence exe route external" 2
  assert_empty_stdout "base-LB4 absence exe route external"
  assert_stderr_re "base-LB4 absence exe route external" 'unknown or incomplete argument'
  run_driver_sel --scenario dispatch --iterations 20 --wake external
  require_exit "base-LB4 absence driver wake external" 2
  assert_empty_stdout "base-LB4 absence driver wake external"
  assert_stderr_re "base-LB4 absence driver wake external" 'unknown or incomplete argument'
  run_driver_sel --scenario dispatch --iterations 20 --route external
  require_exit "base-LB4 absence driver route external" 2
  assert_empty_stdout "base-LB4 absence driver route external"
  assert_stderr_re "base-LB4 absence driver route external" 'unknown or incomplete argument'

  base_emit absence-evidence LB4 \
    "exeListScenarioCount=$list_count" "driverListScenarioCount=$list_count" \
    "newScenarioNamesInLists=0" "exeWakeExternalStatus=2" "exeRouteExternalStatus=2" \
    "driverWakeExternalStatus=2" "driverRouteExternalStatus=2" \
    "libraryAdaptersOnly=yes" "externalRowBoundary=absent"

  run_exec --scenario dispatch --mode cps --iterations 10 --commit base
  require_exit "base-LB4 control exe dispatch" 0
  require_one_record "base-LB4 control exe dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 10 1 || then_failed "base-LB4 control exe dispatch Then: record failed parser" "$CHECK_ERR" "record=[$LAST_LINE]"

  run_driver_sel --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 10
  require_exit "base-LB4 control driver dispatch" 0
  require_one_record "base-LB4 control driver dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 10 1 || then_failed "base-LB4 control driver dispatch Then: record failed parser" "$CHECK_ERR" "record=[$LAST_LINE]"

  run_driver_sel --scenario lifecycle-join --workers 1 --streams 1 --iterations 10
  require_exit "base-LB4 control driver lifecycle" 0
  require_one_record "base-LB4 control driver lifecycle"
  expect_lifecycle "$LAST_LINE" lifecycle-join 1 1 10 1 || then_failed "base-LB4 control driver lifecycle Then: record failed parser" "$CHECK_ERR" "record=[$LAST_LINE]"

  run_driver_sel --scenario lifecycle-join --variant inline --iterations 10
  require_exit "base-LB4 control lifecycle variant refusal" 2
  assert_empty_stdout "base-LB4 control lifecycle variant refusal"
  assert_stderr_re "base-LB4 control lifecycle variant refusal" 'variant/--outcome-cell'

  if ! cmp -s "$tmp/base-lb4-exe-list.txt" "$tmp/base-lb4-drv-list.txt"; then
    then_failed "base-LB4 control Then: base executable and driver list outputs differ"
  fi
  local adapters
  adapters="$(adapter_presence_count)"
  [ "$adapters" -eq 3 ] || then_failed "base-LB4 control Then: merged adapters not all present" "found=$adapters expected=3"

  base_emit detector-validity-control LB4 \
    "exeDispatchStatus=0" "exeDispatchRecord=parsed" "exeDispatchCommit=base" \
    "driverDispatchStatus=0" "driverDispatchRecord=parsed" "driverLifecycleStatus=0" "driverLifecycleRecord=parsed" \
    "lifecycleVariantRefusalStatus=2" "listAgreement=yes" "existingScenarioCount=$list_count" "adaptersPresent=$adapters"

  local impl=0 docs=0 doc_waiters tests_new=0 tests_ns t_files
  for i in handoff-dispatch handoff-matrix native-sync --arm --lane-path --native-path --family --case --waiters --wake --route; do
    if [ "$i" = "--wake" ] || [ "$i" = "--route" ]; then
      n="$(surface_grep_count "$i" LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh)"
    else
      n="$(surface_grep_count "$i" LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh)"
    fi
    impl=$((impl + n))
  done
  [ "$impl" -eq 0 ] || then_failed "base-LB4 equivalent Then: new surface occurred in base implementation" "count=$impl"
  for i in handoff-dispatch handoff-matrix native-sync --arm --lane-path --native-path --family --case --wake --route; do
    n="$(surface_grep_count "$i" bench/PROTOCOL.md docs/PERFORMANCE.md)"
    docs=$((docs + n))
  done
  doc_waiters="$(surface_grep_count --waiters bench/PROTOCOL.md docs/PERFORMANCE.md)"
  [ "$docs" -eq 0 ] || then_failed "base-LB4 equivalent Then: new surface occurred in base documentation" "count=$docs"
  [ "$doc_waiters" -gt 0 ] || then_failed "base-LB4 equivalent Then: expected pre-existing perfBench --waiters documentation not found"
  for i in handoff-dispatch handoff-matrix --arm --lane-path --native-path --family --case --waiters --wake --route; do
    n="$(surface_grep_count "$i" tests/)"
    tests_new=$((tests_new + n))
  done
  [ "$tests_new" -eq 0 ] || then_failed "base-LB4 equivalent Then: new surface occurred in base tests" "count=$tests_new"
  tests_ns="$(surface_grep_count native-sync tests/)"
  [ "$tests_ns" -gt 0 ] || then_failed "base-LB4 equivalent Then: expected pre-existing tests/native-sync occurrence not found"
  t_files="$(surface_grep_files native-sync tests/)"
  while IFS= read -r i; do
    [ -n "$i" ] || continue
    case "$i" in
      tests/native-sync*) ;;
      *) then_failed "base-LB4 equivalent Then: native-sync occurrence outside pre-existing fixture" "file=$i" ;;
    esac
  done <<<"$t_files"
  [ -d tests/lane-benchmark ] && then_failed "base-LB4 equivalent Then: tests/lane-benchmark directory exists at base"

  base_emit equivalent-exposure-check LB4 \
    "implementationNewOccurrences=$impl" "docsNewOccurrences=$docs" "testsNewOccurrences=$tests_new" \
    "docWaitersPreExisting=$doc_waiters" "testsNativeSyncPreExisting=$tests_ns" \
    "existingScenarioCount=$list_count" "listAgreement=yes" "variantLifecycleRefusal=2" "modeRefusal=2" \
    "externalWakeOption=absent" "equivalentExposure=none"

  exit 3
}

run_base_LB5() {
  build_perf_dispatch
  local stub="$tmp/base-stub" marker="$tmp/base-stub-marker"
  make_stub "$stub"

  local disp_opt="workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30"
  local rec_disp rec_missing rec_dup
  rec_disp="$(build_record dispatch cps 4 abc123 "$disp_opt")"
  rec_missing="$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|dispatched=4|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  rec_dup="$(build_record dispatch cps 4 abc123 'workers=1|streams=1|variant=inline|outcomeCell=join|dispatched=4|completed=4|workers=1|p50Ns=10|p99Ns=20|p999Ns=30')"

  local i n=0
  for i in handoff-dispatch handoff-matrix native-sync; do
    rm -f "$marker"
    run_bounded env STUB_RECORD="$rec_disp" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$marker" \
      bash bench/dispatch.sh --scenario "$i" --iterations 4 --binary "$stub" --pin-cpus none
    require_exit "base-LB5 absence unknown scenario $i" 2
    assert_empty_stdout "base-LB5 absence unknown scenario $i"
    assert_stderr_re "base-LB5 absence unknown scenario $i" "unknown scenario '$i'"
    [ ! -e "$marker" ] || then_failed "base-LB5 absence Then: stub was invoked for unknown scenario $i"
    n=$((n + 1))
  done
  local unknown_scenarios=$n

  local flags=(--capacity --burst --arm --lane-path --wake --route --handoff --contention --tail --family --case --waiters --native-path --commit)
  local vals=(8 1 spsc public external external inline off none channel parked 1 public abc)
  n=0
  for i in "${!flags[@]}"; do
    rm -f "$marker"
    run_bounded env STUB_RECORD="$rec_disp" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$marker" \
      bash bench/dispatch.sh --scenario dispatch --iterations 4 --binary "$stub" --pin-cpus none "${flags[$i]}" "${vals[$i]}"
    require_exit "base-LB5 absence new flag ${flags[$i]}" 2
    assert_empty_stdout "base-LB5 absence new flag ${flags[$i]}"
    assert_stderr_re "base-LB5 absence new flag ${flags[$i]}" 'unknown or incomplete argument'
    [ ! -e "$marker" ] || then_failed "base-LB5 absence Then: stub was invoked for unknown flag ${flags[$i]}"
    n=$((n + 1))
  done
  local new_flag_refusals=$n

  local new_enum_checks=0 new_scenario_expect=0 nv
  nv="$(grep -c -E 'invalid (arm|wakeMode|tail|route|handoff|family|case|contention) value' bench/dispatch.sh 2>/dev/null || true)"
  new_enum_checks=$((new_enum_checks + nv))
  nv="$(grep -c -E 'handoff-dispatch|handoff-matrix|native-sync' bench/dispatch.sh 2>/dev/null || true)"
  new_scenario_expect=$((new_scenario_expect + nv))
  [ "$new_enum_checks" -eq 0 ] || then_failed "base-LB5 absence Then: base driver has new enum checks" "count=$new_enum_checks"
  [ "$new_scenario_expect" -eq 0 ] || then_failed "base-LB5 absence Then: base driver names new scenarios" "count=$new_scenario_expect"

  base_emit absence-evidence LB5 \
    "unknownScenarioRefusals=$unknown_scenarios" "unknownScenarioStderr=unknown-scenario" \
    "newFlagRefusals=$new_flag_refusals" "stubNotInvoked=yes" \
    "validatorNewEnumChecks=$new_enum_checks" "validatorNewScenarioExpectations=$new_scenario_expect" \
    "existingScenarioCount=5"

  # detector validity control: stub harness on existing dispatch
  rm -f "$marker"
  run_bounded env STUB_RECORD="$rec_disp" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$marker" \
    bash bench/dispatch.sh --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 4 --binary "$stub" --pin-cpus none
  require_exit "base-LB5 control valid dispatch" 0
  require_one_record "base-LB5 control valid dispatch"
  [ "$LAST_LINE" = "$rec_disp" ] || then_failed "base-LB5 control valid dispatch Then: driver did not forward the record byte-exactly" "expected=[$rec_disp]" "got=[$LAST_LINE]"
  [ -e "$marker" ] || setup_error "base-LB5 control: stub was not invoked for valid dispatch"

  rm -f "$marker"
  run_bounded env STUB_RECORD="$rec_missing" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$marker" \
    bash bench/dispatch.sh --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 4 --binary "$stub" --pin-cpus none
  require_exit "base-LB5 control missing outcomeCell" 1
  assert_empty_stdout "base-LB5 control missing outcomeCell"
  assert_stderr_re "base-LB5 control missing outcomeCell" 'malformed record for scenario=dispatch'
  assert_stderr_re "base-LB5 control missing outcomeCell" 'expected 29 fields, got 28'

  rm -f "$marker"
  run_bounded env STUB_RECORD="$rec_dup" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$marker" \
    bash bench/dispatch.sh --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 4 --binary "$stub" --pin-cpus none
  require_exit "base-LB5 control duplicate key" 1
  assert_empty_stdout "base-LB5 control duplicate key"
  assert_stderr_re "base-LB5 control duplicate key" 'malformed record for scenario=dispatch'
  assert_stderr_re "base-LB5 control duplicate key" 'duplicate key workers'

  rm -f "$marker"
  run_bounded env STUB_RECORD="$rec_disp" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$marker" \
    bash bench/dispatch.sh --scenario dispatch --workers 0 --iterations 4 --binary "$stub" --pin-cpus none
  require_exit "base-LB5 control workers 0" 2
  assert_empty_stdout "base-LB5 control workers 0"
  assert_stderr_re "base-LB5 control workers 0" 'workers/BENCH_DISPATCH_WORKERS'
  [ ! -e "$marker" ] || then_failed "base-LB5 control Then: stub invoked for argument error"

  base_emit detector-validity-control LB5 \
    "validDispatchStatus=0" "validDispatchForwarded=byte-exact" "stubInvoked=yes" \
    "missingOutcomeCellStatus=1" "missingOutcomeCellStdoutLines=0" \
    "duplicateKeyStatus=1" "duplicateKeyStdoutLines=0" \
    "workersZeroStatus=2" "workersZeroStubInvoked=no"

  local existing_orders new_checks fixture_dir_present
  existing_orders="$(grep -c -F -- 'optkeys="workers,streams,variant,outcomeCell,dispatched,completed,samples,p50Ns,p99Ns,p999Ns"' bench/dispatch.sh 2>/dev/null || true)"
  existing_orders=$((existing_orders + $(grep -c -F -- 'optkeys="workers,streams,completed,samples,p50Ns,p99Ns,p999Ns"' bench/dispatch.sh 2>/dev/null || true)))
  new_checks="$(grep -c -E 'invalid (arm|wakeMode|tail|route|handoff|family|case|contention) value' bench/dispatch.sh 2>/dev/null || true)"
  fixture_dir_present=0
  [ -d tests/lane-benchmark ] && fixture_dir_present=1
  [ "$existing_orders" -eq 2 ] || then_failed "base-LB5 equivalent Then: expected two existing optional-order strings in base validator" "found=$existing_orders"
  [ "$new_checks" -eq 0 ] || then_failed "base-LB5 equivalent Then: base validator has new enum checks" "found=$new_checks"
  [ "$fixture_dir_present" -eq 0 ] || then_failed "base-LB5 equivalent Then: tests/lane-benchmark directory present at base"

  base_emit equivalent-exposure-check LB5 \
    "existingOptionalOrders=$existing_orders" "validatorNewChecks=$new_checks" "fixtureDirectoryPresent=$fixture_dir_present" \
    "validatorScope=existing-scenarios-only" "equivalentExposure=none"

  exit 3
}

run_base_LB6() {
  build_perf_dispatch

  local helper_absent=0 helper_dir_absent=0
  if [ ! -e tests/lane-benchmark/native-sync-direct.lean ]; then helper_absent=1; fi
  if [ ! -d tests/lane-benchmark ]; then helper_dir_absent=1; fi
  [ "$helper_absent" -eq 1 ] || then_failed "base-LB6 absence Then: helper source exists at base"
  [ "$helper_dir_absent" -eq 1 ] || then_failed "base-LB6 absence Then: tests/lane-benchmark directory exists at base"

  run_driver_sel --scenario dispatch --native-path public --iterations 20
  require_exit "base-LB6 absence driver native-path" 2
  assert_empty_stdout "base-LB6 absence driver native-path"
  assert_stderr_re "base-LB6 absence driver native-path" 'unknown or incomplete argument'

  base_absence_count "base-LB6 absence exe native-sync" "unknown scenario 'native-sync'" --scenario native-sync --mode cps --iterations 20

  local cdirect_grep
  cdirect_grep="$(surface_grep_count 'path=c-direct' LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh)"
  [ "$cdirect_grep" -eq 0 ] || then_failed "base-LB6 absence Then: path=c-direct occurs in base executable/driver" "count=$cdirect_grep"

  base_emit absence-evidence LB6 \
    "helperFilePresent=no" "helperDirPresent=no" "driverNativePathStatus=2" \
    "driverNativePathStderr=unknown-argument" "exeNativeSyncStatus=2" "exeNativeSyncStdoutLines=0" \
    "pathCDirectOccurrences=$cdirect_grep" "helperBuildPath=absent"

  # detector validity control: file presence, compile/link family, driver record/option detectors
  local existing_fixture="no"
  if [ -f tests/spsc-handoff/SpscBench.lean ]; then existing_fixture="yes"; fi
  [ "$existing_fixture" = "yes" ] || then_failed "base-LB6 control Then: existing fixture source not found by file-presence detector"

  run_with_limit "$build_watchdog_seconds" lake build LeanIn:static netuv sync_core
  [ "$LAST_STATUS" -eq 0 ] || setup_error "base-LB6 setup: lake build LeanIn:static netuv sync_core failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  local probe_src="$tmp/base-probe.lean" probe_c="$tmp/base-probe.c" probe_bin="$tmp/base-probe"
  printf '%s\n' 'public def main : IO UInt32 := do IO.println "probe-ok"; pure 0' >"$probe_src"
  run_with_limit "$build_watchdog_seconds" bash -c 'lake env lean --stdin -c "$1" < "$2"' _ "$probe_c" "$probe_src"
  [ "$LAST_STATUS" -eq 0 ] || setup_error "base-LB6 setup: Lean control compile failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  run_with_limit "$build_watchdog_seconds" lake env leanc -o "$probe_bin" "$probe_c" -L .lake/build/lib -lleanin_LeanIn -lsync_core -lnetuv -luv -pthread
  [ "$LAST_STATUS" -eq 0 ] || setup_error "base-LB6 setup: Lean control link failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  run_bounded env LD_LIBRARY_PATH="$lib_path" "$probe_bin"
  require_exit "base-LB6 control compile-link run" 0
  grep -q 'probe-ok' "$LAST_OUT" || then_failed "base-LB6 control Then: compiled Lean control did not print probe-ok" "stdout=[$(cat "$LAST_OUT")]"

  run_driver_sel --scenario dispatch --variant inline --outcome-cell join --workers 1 --streams 1 --iterations 4
  require_exit "base-LB6 control driver dispatch" 0
  require_one_record "base-LB6 control driver dispatch"
  expect_dispatch "$LAST_LINE" 1 1 inline join 4 1 || then_failed "base-LB6 control driver dispatch Then: record failed parser" "$CHECK_ERR" "record=[$LAST_LINE]"

  base_emit detector-validity-control LB6 \
    "existingFixturePresent=$existing_fixture" "existingFixture=tests/spsc-handoff/SpscBench.lean" \
    "compileLinkControl=lean-leanc-ok" "compileLinkOutput=probe-ok" \
    "driverRecordControl=parsed" "optionControl=accepted"

  local ns_direct=0 path_cd=0 np_bench=0 np_files np_tests task_private spsc_proto mpsc_marker
  ns_direct="$(surface_grep_count 'native-sync-direct' LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh bench/PROTOCOL.md docs/PERFORMANCE.md tests/)"
  path_cd="$(surface_grep_count 'path=c-direct' LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh bench/PROTOCOL.md docs/PERFORMANCE.md tests/)"
  np_bench="$(surface_grep_count 'np_sync_chan_try_send' LeanIn/Exe/PerfDispatch.lean bench/dispatch.sh bench/PROTOCOL.md docs/PERFORMANCE.md)"
  np_tests="$(surface_grep_count 'np_sync_chan_try_send' tests/)"
  [ "$ns_direct" -eq 0 ] || then_failed "base-LB6 equivalent Then: native-sync-direct occurs in base surfaces" "count=$ns_direct"
  [ "$path_cd" -eq 0 ] || then_failed "base-LB6 equivalent Then: path=c-direct occurs in base surfaces" "count=$path_cd"
  [ "$np_bench" -eq 0 ] || then_failed "base-LB6 equivalent Then: np_sync_chan_try_send occurs in base benchmark surfaces" "count=$np_bench"
  [ "$np_tests" -gt 0 ] || then_failed "base-LB6 equivalent Then: expected pre-existing native core fixture occurrence not found"
  np_files="$(surface_grep_files 'np_sync_chan_try_send' tests/)"
  while IFS= read -r i; do
    [ -n "$i" ] || continue
    case "$i" in
      tests/native-sync*) ;;
      *) then_failed "base-LB6 equivalent Then: np_sync_chan_try_send occurrence outside pre-existing tests/native-sync fixture" "file=$i" ;;
    esac
  done <<<"$np_files"

  task_private="$(grep -c -F -- '@[extern "np_sync_chan_try_send"] private opaque' LeanIn/Task/Sync.lean 2>/dev/null || true)"
  [ "${task_private:-0}" -ge 1 ] || then_failed "base-LB6 equivalent Then: Task.Sync native extern not private/declared" "found=${task_private:-0}"
  spsc_proto="$(grep -c -F -- 'spsc-bench|' tests/spsc-handoff/SpscBench.lean 2>/dev/null || true)"
  mpsc_marker="$(grep -c -F -- 'mpsc-hot' tests/mpsc-handoff/bench.sh 2>/dev/null || true)"
  [ "${spsc_proto:-0}" -gt 0 ] || then_failed "base-LB6 equivalent Then: spsc fixture protocol marker missing"
  [ "${mpsc_marker:-0}" -gt 0 ] || then_failed "base-LB6 equivalent Then: mpsc fixture marker missing"

  base_emit equivalent-exposure-check LB6 \
    "nativeSyncDirectOccurrences=$ns_direct" "pathCDirectOccurrences=$path_cd" \
    "npSyncTrySendBenchmarkSurface=$np_bench" "npSyncTrySendTestsPreExisting=$np_tests" \
    "npSyncTrySendFixture=tests/native-sync" "taskSyncExternPrivate=yes" \
    "spscFixtureProtocol=spsc-bench" "mpscFixture=present" "nonEquivalentFixtures=2" "equivalentExposure=none"

  exit 3
}

run_base_LB7() {
  base_commit="$campaign_commit_short"

  # absence evidence: campaign artifacts absent at measured code commit 2e95c3a
  local candidate
  local -a candidates=(
    bench/results/handoff-dispatch-2e95c3a.txt
    bench/results/handoff-matrix-2e95c3a.txt
    bench/results/native-sync-2e95c3a.txt
    bench/results/campaign-2e95c3a.md
  )
  local absent_count=0
  for candidate in "${candidates[@]}"; do
    [ ! -e "$candidate" ] || then_failed "base-LB7 absence Then: candidate campaign artifact exists at commit 2e95c3a" "path=$candidate"
    absent_count=$((absent_count + 1))
  done

  local name_occ=0 c
  for candidate in handoff-dispatch-2e95c3a handoff-matrix-2e95c3a native-sync-2e95c3a campaign-2e95c3a; do
    c="$(surface_grep_count "$candidate" bench/results)"
    name_occ=$((name_occ + c))
  done
  [ "$name_occ" -eq 0 ] || then_failed "base-LB7 absence Then: candidate campaign filename occurs in base bench/results" "count=$name_occ"

  local full_occ short_occ commit_rows
  full_occ="$(surface_grep_count "$campaign_commit_full" bench/results)"
  short_occ="$(surface_grep_count "$campaign_commit_short" bench/results)"
  commit_rows="$(surface_grep_count "commit=$campaign_commit_short" bench/results)"
  [ "$full_occ" -eq 0 ] || then_failed "base-LB7 absence Then: measured full commit occurs in base bench/results" "count=$full_occ"
  [ "$short_occ" -eq 0 ] || then_failed "base-LB7 absence Then: measured short commit occurs in base bench/results" "count=$short_occ"
  [ "$commit_rows" -eq 0 ] || then_failed "base-LB7 absence Then: raw record names measured commit at base" "count=$commit_rows"

  base_emit absence-evidence LB7 \
    "baseCommitFull=$campaign_commit_full" \
    "candidateFilesAbsent=$absent_count" "candidateFilenameOccurrences=$name_occ" \
    "measuredCommitFullOccurrences=$full_occ" "measuredCommitShortOccurrences=$short_occ" \
    "commitRowOccurrences=$commit_rows" "artifactBoundary=absent"

  # detector validity control: same file-presence, record-parser/count and sidecar-section detectors
  local -a existing=(
    bench/results/runtime-b4c4a0a.txt
    bench/results/dispatch-b4c4a0a.txt
    bench/results/campaign-b4c4a0a.md
  )
  local existing_count=0
  for candidate in "${existing[@]}"; do
    [ -f "$candidate" ] || then_failed "base-LB7 control Then: existing base artifact missing" "path=$candidate"
    existing_count=$((existing_count + 1))
  done

  local existing_line existing_scenario existing_commit ew es ev eo ei er
  existing_line="$(grep -m1 '^bench|' bench/results/dispatch-b4c4a0a.txt || true)"
  [ -n "$existing_line" ] || then_failed "base-LB7 control Then: no BENCH-RECORD line found in existing dispatch campaign file"
  existing_scenario="$(field "$existing_line" scenario)" || then_failed "base-LB7 control Then: cannot read scenario from existing dispatch record" "$CHECK_ERR"
  ew="$(field "$existing_line" workers)" || then_failed "base-LB7 control Then: cannot read workers from existing dispatch record"
  es="$(field "$existing_line" streams)" || then_failed "base-LB7 control Then: cannot read streams from existing dispatch record"
  ei="$(field "$existing_line" iterations)" || then_failed "base-LB7 control Then: cannot read iterations from existing dispatch record"
  er="$(field "$existing_line" repeat)" || then_failed "base-LB7 control Then: cannot read repeat from existing dispatch record"
  existing_commit="$(field "$existing_line" commit)" || then_failed "base-LB7 control Then: cannot read commit from existing dispatch record"
  case "$existing_scenario" in
    dispatch)
      ev="$(field "$existing_line" variant)" || then_failed "base-LB7 control Then: cannot read variant from existing dispatch record"
      eo="$(field "$existing_line" outcomeCell)" || then_failed "base-LB7 control Then: cannot read outcomeCell from existing dispatch record"
      expect_dispatch "$existing_line" "$ew" "$es" "$ev" "$eo" "$ei" "$er" ||
        then_failed "base-LB7 control Then: existing dispatch record failed the shared parser" "$CHECK_ERR" "line=[$existing_line]"
      ;;
    lifecycle-join | lifecycle-rawcell | lifecycle-outcome | lifecycle-spawn-cancel)
      expect_lifecycle "$existing_line" "$existing_scenario" "$ew" "$es" "$ei" "$er" ||
        then_failed "base-LB7 control Then: existing lifecycle record failed the shared parser" "$CHECK_ERR" "line=[$existing_line]"
      ;;
    *)
      then_failed "base-LB7 control Then: unexpected scenario in existing dispatch campaign file" "scenario=$existing_scenario"
      ;;
  esac
  case "$existing_commit" in
    b4c4a0a*) ;;
    *) then_failed "base-LB7 control Then: existing dispatch record commit does not bind b4c4a0a" "commit=$existing_commit" ;;
  esac

  local -a existing_dispatch_lines=()
  load_nonblank bench/results/dispatch-b4c4a0a.txt existing_dispatch_lines
  local existing_dispatch_count=${#existing_dispatch_lines[@]}
  [ "$existing_dispatch_count" -gt 0 ] || then_failed "base-LB7 control Then: count detector found no nonblank lines in existing dispatch campaign file"

  sidecar_common_sections_ok bench/results/campaign-b4c4a0a.md ||
    then_failed "base-LB7 control Then: existing sidecar failed the common section detector" "$CHECK_ERR"
  grep -Fq -- 'b4c4a0a' bench/results/campaign-b4c4a0a.md ||
    then_failed "base-LB7 control Then: existing sidecar lacks the b4c4a0a commit reference"

  base_emit detector-validity-control LB7 \
    "baseCommitFull=$campaign_commit_full" \
    "existingArtifactsPresent=$existing_count" \
    "existingDispatchScenario=$existing_scenario" "existingDispatchRecord=parsed" "existingDispatchCommit=b4c4a0a" \
    "existingDispatchNonblankLines=$existing_dispatch_count" \
    "sidecarSections=present" "sidecarCommitRef=b4c4a0a"

  # equivalent exposure: prior campaigns present, different commits and pre-B218 scenarios; no 2e95c3a artifacts
  local -a prior_campaigns=(
    bench/results/campaign-88d4b13.md:88d4b13
    bench/results/campaign-smoke-2780314.md:2780314
    bench/results/campaign-b4c4a0a.md:b4c4a0a
  )
  local pair cf ck prior_campaign_count=0
  for pair in "${prior_campaigns[@]}"; do
    cf="${pair%%:*}"
    ck="${pair#*:}"
    [ -f "$cf" ] || then_failed "base-LB7 equivalent Then: prior campaign sidecar missing" "path=$cf"
    grep -Fq -- "$ck" "$cf" || then_failed "base-LB7 equivalent Then: prior campaign sidecar does not name its measured commit" "path=$cf" "commit=$ck"
    if grep -Fq -- "$campaign_commit_short" "$cf"; then
      then_failed "base-LB7 equivalent Then: prior campaign sidecar unexpectedly names 2e95c3a" "path=$cf"
    fi
    prior_campaign_count=$((prior_campaign_count + 1))
  done

  local -a prior_raw=(
    bench/results/runtime-88d4b13.txt
    bench/results/dispatch-b4c4a0a.txt
    bench/results/echo-b4c4a0a.txt
    bench/results/runtime-b4c4a0a.txt
    bench/results/perfstat-b4c4a0a.txt
    bench/results/smoke-runtime-2780314.txt
  )
  local prior_raw_count=0
  for candidate in "${prior_raw[@]}"; do
    [ -f "$candidate" ] || then_failed "base-LB7 equivalent Then: prior raw artifact missing" "path=$candidate"
    prior_raw_count=$((prior_raw_count + 1))
  done

  local results_name_occ=0
  for candidate in handoff-dispatch-2e95c3a handoff-matrix-2e95c3a native-sync-2e95c3a campaign-2e95c3a; do
    c="$(surface_grep_count "$candidate" bench/results)"
    results_name_occ=$((results_name_occ + c))
  done
  [ "$results_name_occ" -eq 0 ] || then_failed "base-LB7 equivalent Then: candidate campaign filename occurs in base bench/results" "count=$results_name_occ"

  local results_commit_occ new_scenario_occ nsv
  results_commit_occ="$(surface_grep_count "$campaign_commit_short" bench/results)"
  [ "$results_commit_occ" -eq 0 ] || then_failed "base-LB7 equivalent Then: 2e95c3a commit rows occur in base bench/results" "count=$results_commit_occ"
  new_scenario_occ=0
  for nsv in handoff-dispatch handoff-matrix native-sync; do
    c="$(surface_grep_count "$nsv" bench/results)"
    new_scenario_occ=$((new_scenario_occ + c))
  done
  [ "$new_scenario_occ" -eq 0 ] || then_failed "base-LB7 equivalent Then: B218 scenario names occur in base bench/results" "count=$new_scenario_occ"

  grep -Fq -- 'handoff-dispatch' LeanIn/Exe/PerfDispatch.lean ||
    then_failed "base-LB7 equivalent Then: slice-1 instrumentation missing from base PerfDispatch source"
  grep -Fq -- 'handoff-dispatch' bench/dispatch.sh ||
    then_failed "base-LB7 equivalent Then: slice-1 driver support missing from base dispatch.sh"
  [ -f tests/lane-benchmark/native-sync-direct.lean ] ||
    then_failed "base-LB7 equivalent Then: slice-1 native-sync helper source missing at base commit"

  base_emit equivalent-exposure-check LB7 \
    "baseCommitFull=$campaign_commit_full" \
    "priorCampaignSidecars=$prior_campaign_count" "priorRawArtifacts=$prior_raw_count" \
    "priorCommitRefs=$prior_campaign_count" "candidateFilenameOccurrences=$results_name_occ" \
    "commitRowOccurrences=$results_commit_occ" "newScenarioResultsOccurrences=$new_scenario_occ" \
    "slice1CodePresent=yes" "equivalentExposure=none"

  exit 3
}

run_base_LB8() {
  base_commit="93e6b96"
  local doc="docs/PERFORMANCE.md"
  [ -f "$doc" ] || then_failed "base-LB8 absence Then: documentation file missing at base" "path=$doc"

  local p c total_occ=0 checked=0
  local -a absent_tokens=(
    '## 14.'
    'Indicative handoff and native-sync instrumentation campaign'
    '§14 records'
    'campaign-2e95c3a.md'
    'handoff-dispatch-2e95c3a.txt'
    'handoff-matrix-2e95c3a.txt'
    'native-sync-2e95c3a.txt'
    '2e95c3a'
  )
  for p in "${absent_tokens[@]}"; do
    c="$(grep -c -F -- "$p" "$doc" 2>/dev/null || true)"
    c="${c:-0}"
    total_occ=$((total_occ + c))
    checked=$((checked + 1))
  done
  [ "$total_occ" -eq 0 ] || then_failed "base-LB8 absence Then: section 14 token occurs in base docs/PERFORMANCE.md" "occurrences=$total_occ"

  local intro="$tmp/base-lb8-intro.txt"
  awk '/^## / { exit } { print }' "$doc" >"$intro"
  [ -s "$intro" ] || then_failed "base-LB8 absence Then: base intro paragraph is missing"
  for p in '§12' '88d4b13' '§13' 'b4c4a0a' '2780314' '§10' '§11'; do
    grep -Fq -- "$p" "$intro" || then_failed "base-LB8 absence Then: base intro lost an existing pointer" "missing=$p"
  done
  local intro13=1 intro14=0 intro_campaign=0
  if grep -Fq -- '§14' "$intro"; then intro14=1; fi
  if grep -Fq -- 'campaign-2e95c3a.md' "$intro"; then intro_campaign=1; fi
  [ "$intro14" -eq 0 ] || then_failed "base-LB8 absence Then: base intro unexpectedly contains a §14 pointer"
  [ "$intro_campaign" -eq 0 ] || then_failed "base-LB8 absence Then: base intro unexpectedly links campaign-2e95c3a.md"

  local -a base_headings=()
  mapfile -t base_headings < <(doc_heading_lines "$doc")
  [ "${#base_headings[@]}" -eq 13 ] || then_failed "base-LB8 absence Then: expected thirteen numbered sections at base docs" "count=${#base_headings[@]}"
  local i
  for i in $(seq 1 13); do
    case "${base_headings[$((i - 1))]}" in
      "## $i. "*) ;;
      *) then_failed "base-LB8 absence Then: base section heading sequence broken" "section=$i" "got=${base_headings[$((i - 1))]}" ;;
    esac
  done
  if printf '%s\n' "${base_headings[@]}" | grep -Fq -- '## 14.'; then
    then_failed "base-LB8 absence Then: base docs unexpectedly contains a section 14 heading"
  fi

  base_emit absence-evidence LB8 \
    "checkedSection14Tokens=$checked" "section14TokenOccurrences=$total_occ" \
    "section14Heading=absent" "introSection14Pointer=no" "introPriorPointers=present" \
    "numberedHeadingCount=${#base_headings[@]}" "artifactBoundary=absent"

  # detector validity control: same heading, link, p50/p99/p999 table-row and measured-on detectors
  grep -Fq -- '## 12. The v0.20.0 cloud-isolated baseline (measured on 88d4b13)' "$doc" ||
    then_failed "base-LB8 control Then: heading detector did not find section 12"
  grep -Fq -- '## 13. The 0.21.0 benchmark coverage expansion (fixed-worker campaign on b4c4a0a and local smoke on 2780314)' "$doc" ||
    then_failed "base-LB8 control Then: heading detector did not find section 13"
  for p in 88d4b13 b4c4a0a 2780314; do
    grep -Fq -- "$p" "$doc" || then_failed "base-LB8 control Then: prior measured-commit reference missing at base" "ref=$p"
  done

  local existing_sidecar_links=0 existing_raw_links=0 target
  for target in campaign-88d4b13.md campaign-b4c4a0a.md; do
    grep -Fq -- "../bench/results/$target" "$doc" || then_failed "base-LB8 control Then: existing sidecar link missing at base" "target=$target"
    [ -f "bench/results/$target" ] || then_failed "base-LB8 control Then: existing sidecar link target missing in tree" "path=bench/results/$target"
    existing_sidecar_links=$((existing_sidecar_links + 1))
  done
  for target in runtime-b4c4a0a.txt dispatch-b4c4a0a.txt; do
    grep -Fq -- "../bench/results/$target" "$doc" || then_failed "base-LB8 control Then: existing raw link missing at base" "target=$target"
    [ -f "bench/results/$target" ] || then_failed "base-LB8 control Then: existing raw link target missing in tree" "path=bench/results/$target"
    existing_raw_links=$((existing_raw_links + 1))
  done

  local base_table_hdr="| scenario / settings | min nsPerOp | range | min p50/p99/p999 ns | load (1/5/15) | measured on | device |"
  local -a base_rows=()
  mapfile -t base_rows < <(doc_table_rows "$doc" "$base_table_hdr")
  [ "${#base_rows[@]}" -gt 0 ] || then_failed "base-LB8 control Then: p50/p99/p999 table-row detector found no existing result table rows"
  local row measured pct i2
  local -a pct_parts=()
  for row in "${base_rows[@]}"; do
    parse_table_row "$row"
    [ "${#ROW_CELLS[@]}" -eq 8 ] || then_failed "base-LB8 control Then: existing result table row has unexpected column count" "row=$row"
    measured="$(trim_cell "${ROW_CELLS[6]}")"
    [ "$measured" = '`b4c4a0a`' ] || then_failed "base-LB8 control Then: measured-on detector did not find b4c4a0a on existing row" "row=$row"
    pct="$(trim_cell "${ROW_CELLS[4]}")"
    IFS='/' read -r -a pct_parts <<<"$pct"
    [ "${#pct_parts[@]}" -eq 3 ] || then_failed "base-LB8 control Then: existing p50/p99/p999 cell malformed" "cell=$pct"
    for i2 in 0 1 2; do
      [[ "$(trim_cell "${pct_parts[$i2]}")" =~ ^[0-9]+$ ]] || then_failed "base-LB8 control Then: existing percentile value is not numeric" "cell=$pct"
    done
  done

  local artifact target_count=0
  for artifact in bench/results/campaign-2e95c3a.md bench/results/handoff-dispatch-2e95c3a.txt bench/results/handoff-matrix-2e95c3a.txt bench/results/native-sync-2e95c3a.txt; do
    [ -f "$artifact" ] || then_failed "base-LB8 control Then: slice-2 campaign artifact missing at base commit" "path=$artifact"
    target_count=$((target_count + 1))
  done

  base_emit detector-validity-control LB8 \
    "headingSection12=present" "headingSection13=present" "priorCommitRefs=3" \
    "existingSidecarLinks=$existing_sidecar_links" "existingRawLinks=$existing_raw_links" \
    "p50P99P999TableDetector=present" "measuredOnDetector=present" \
    "linkTargetsPresent=$target_count"

  # equivalent exposure: prior historical docs sections and links, no B218 campaign documentation
  local prior_sections=0 prior_refs=0
  for i in 10 11 12 13; do
    if printf '%s\n' "${base_headings[@]}" | grep -Eq "^## $i\. "; then prior_sections=$((prior_sections + 1)); fi
  done
  for p in 88d4b13 b4c4a0a 2780314; do
    grep -Fq -- "$p" "$doc" && prior_refs=$((prior_refs + 1))
  done
  [ "$prior_sections" -eq 4 ] || then_failed "base-LB8 equivalent Then: expected sections 10 through 13 at base" "found=$prior_sections"
  [ "$prior_refs" -eq 3 ] || then_failed "base-LB8 equivalent Then: expected prior measured commits at base" "found=$prior_refs"

  local prior_links=0
  for target in campaign-88d4b13.md campaign-b4c4a0a.md campaign-smoke-2780314.md; do
    if grep -Fq -- "../bench/results/$target" "$doc"; then prior_links=$((prior_links + 1)); fi
  done
  [ "$prior_links" -eq 3 ] || then_failed "base-LB8 equivalent Then: expected three prior campaign sidecar links at base" "found=$prior_links"

  local new_doc_occ=0
  for p in handoff-dispatch handoff-matrix native-sync c-direct 2e95c3a '§14'; do
    c="$(grep -c -F -- "$p" "$doc" 2>/dev/null || true)"
    c="${c:-0}"
    new_doc_occ=$((new_doc_occ + c))
  done
  [ "$new_doc_occ" -eq 0 ] || then_failed "base-LB8 equivalent Then: B218 campaign wording occurs in base docs" "occurrences=$new_doc_occ"

  base_emit equivalent-exposure-check LB8 \
    "priorSections=$prior_sections" "priorCommitRefs=$prior_refs" "priorSidecarLinks=$prior_links" \
    "newCampaignDocOccurrences=$new_doc_occ" "artifactsInResults=$target_count" \
    "artifactsDocumented=no" "section14Pointer=absent" "equivalentExposure=none"

  exit 3
}

case "$selector" in
  LB1) run_LB1; exit 0 ;;
  LB2) run_LB2; exit 0 ;;
  LB3) run_LB3; exit 0 ;;
  LB4) run_LB4; exit 0 ;;
  LB5) run_LB5; exit 0 ;;
  LB6) run_LB6; exit 0 ;;
  LB7) run_LB7; exit 0 ;;
  LB8) run_LB8; exit 0 ;;
  base-LB1) run_base_LB1 ;;
  base-LB2) run_base_LB2 ;;
  base-LB3) run_base_LB3 ;;
  base-LB4) run_base_LB4 ;;
  base-LB5) run_base_LB5 ;;
  base-LB6) run_base_LB6 ;;
  base-LB7) run_base_LB7 ;;
  base-LB8) run_base_LB8 ;;
esac

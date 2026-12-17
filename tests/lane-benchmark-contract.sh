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
#   nix develop -c bash tests/lane-benchmark-contract.sh LB1      (also LB2-LB6)
#   nix develop -c bash tests/lane-benchmark-contract.sh base-LB1 (also base-LB2-base-LB6)
#
# base-LB1..base-LB6 run in an isolated checkout of c893760 with this fixture copied in; each
# emits three role records (absence-evidence, detector-validity-control, equivalent-exposure-check)
# and exits 3 when all three hold.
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
  LB1 | LB2 | LB3 | LB4 | LB5 | LB6 | base-LB1 | base-LB2 | base-LB3 | base-LB4 | base-LB5 | base-LB6) ;;
  *)
    printf 'usage: %s LB1|LB2|LB3|LB4|LB5|LB6|base-LB1|base-LB2|base-LB3|base-LB4|base-LB5|base-LB6\n' "$0" >&2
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

REQ_KEYS=(protocol repeat scenario mode iterations wallNs nsPerOp processWallMs processCpuUserMs processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore loadAfter)
HD_KEYS=(workers streams capacity burst arm path wakeMode tail dispatched completed samples p50Ns p99Ns p999Ns)
HM_KEYS=(workers streams capacity burst route handoff contention tail dispatched completed samples p50Ns p99Ns p999Ns)
NS_KEYS=(family path case waiters completed samples p50Ns p99Ns p999Ns)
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
  local rec="$1" key="$2" tok n=0 val=""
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
  expect_driver_refusal "LB3 driver refusal async dispatch" '--mode async applies to native-sync only' --scenario dispatch --mode async --iterations "$iters"
  expect_driver_refusal "LB3 driver refusal async all" '--mode async applies to native-sync only' --scenario all --mode async --iterations "$iters"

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
  require_records "LB4 scenario all" 23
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
  expect_driver_refusal "LB4 scope path dispatch unknown" 'unknown or incomplete argument' --scenario dispatch --path public --iterations 4
  expect_driver_refusal "LB4 scope path hd unknown" 'unknown or incomplete argument' --scenario handoff-dispatch --path public --iterations 4
  expect_driver_refusal "LB4 scope async dispatch" '--mode async applies to native-sync only' --scenario dispatch --mode async --iterations 4
  expect_driver_refusal "LB4 scope async all" '--mode async applies to native-sync only' --scenario all --mode async --iterations 4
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
  if [ "${#LINES[@]}" -ne 8 ]; then
    then_failed "LB4 list agreement Then: expected eight canonical scenario lines" "lines=${#LINES[@]}" "output=[$(cat "$tmp/lb4-exe-list.txt")]"
  fi
  local -a ln=(dispatch lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel handoff-dispatch handoff-matrix native-sync)
  local -a lm=(cps cps cps cps cps cps cps async,cps)
  local -a ltoks=()
  local line t1 t2 t3 t4
  for i in 0 1 2 3 4 5 6 7; do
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
  run_with_limit "$build_watchdog_seconds" lake build LeanIn:static netuv sync_core
  if [ "$LAST_STATUS" -ne 0 ]; then
    setup_error "LB6 setup: lake build LeanIn:static netuv sync_core failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  fi
  local csrc="$tmp/native-sync-direct.c"
  HELPER_BIN="$tmp/native-sync-direct"
  run_with_limit "$build_watchdog_seconds" bash -c 'lake env lean --stdin -c "$1" < "$2"' _ "$csrc" "$repo_root/tests/lane-benchmark/native-sync-direct.lean"
  if [ "$LAST_STATUS" -ne 0 ]; then
    setup_error "LB6 setup: helper compile failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  fi
  [ -s "$csrc" ] || setup_error "LB6 setup: helper compile produced no C output"
  run_with_limit "$build_watchdog_seconds" lake env leanc -o "$HELPER_BIN" "$csrc" -L .lake/build/lib -lleanin_LeanIn -lsync_core -lnetuv -luv -pthread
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

case "$selector" in
  LB1) run_LB1; exit 0 ;;
  LB2) run_LB2; exit 0 ;;
  LB3) run_LB3; exit 0 ;;
  LB4) run_LB4; exit 0 ;;
  LB5) run_LB5; exit 0 ;;
  LB6) run_LB6; exit 0 ;;
  base-LB1) run_base_LB1 ;;
  base-LB2) run_base_LB2 ;;
  base-LB3) run_base_LB3 ;;
  base-LB4) run_base_LB4 ;;
  base-LB5) run_base_LB5 ;;
  base-LB6) run_base_LB6 ;;
esac

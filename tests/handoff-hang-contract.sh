#!/usr/bin/env bash
#
# Behaviour checks for the handoff-matrix SPSC handoff hang contract: bounded handoff-matrix
# selections run through the built perfDispatch executable. See tests/handoff-hang-contract.md
# for the scenario contract.
#
# The boundary is external: the built perfDispatch executable is invoked from the repository
# root and its stdout, stderr and exit status are observed. No check calls an internal Lean entry
# point, reaches a network service or model, or uses a live clock as evidence. Timing fields are
# parsed for form and percentile ordering only, and are never bounded or compared across rows.
#
# Usage, from the repository root:
#   nix develop -c bash tests/handoff-hang-contract.sh HH1
#   nix develop -c bash tests/handoff-hang-contract.sh HH2
#   nix develop -c bash tests/handoff-hang-contract.sh HH3
#
# Environment: HH_WATCHDOG bounds each perfDispatch invocation in positive integer seconds
# (default 30); HH_BUILD_WATCHDOG bounds the perfDispatch build in positive integer seconds
# (default 1800); invalid or nonpositive values and a missing GNU timeout are setup errors
# (exit 2). A watchdog bounds a
# hang only; its expiry exits 2 as a setup/observation failure naming the invocation row and bound,
# and is never a scenario pass or an assertion red.
#
# Exit status: 0 the selected scenario holds; 1 the scenario's own Then assertion fails;
# 2 setup or observation failure (build, missing executable, scratch, perfDispatch setup exit 2,
# or watchdog expiry).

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
  HH1 | HH2 | HH3) ;;
  *)
    printf 'usage: %s HH1|HH2|HH3\n' "$0" >&2
    exit 2
    ;;
esac

# Clear inherited bench environment knobs so each invocation runs with its explicit arguments.
while IFS='=' read -r v _; do
  case "$v" in
    BENCH_DISPATCH_*) unset "$v" ;;
  esac
done < <(env)

watchdog_seconds="${HH_WATCHDOG:-30}"
build_watchdog_seconds="${HH_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/handoff-hang-contract.XXXXXX")" || {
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

require_positive_seconds() {
  local name="$1" value="$2"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] ||
    setup_error "invalid $name: expected positive integer seconds, got '$value'" "variable=$name" "value=$value"
}

require_positive_seconds HH_WATCHDOG "$watchdog_seconds"
require_positive_seconds HH_BUILD_WATCHDOG "$build_watchdog_seconds"

command -v timeout >/dev/null 2>&1 ||
  setup_error "GNU timeout is not on PATH; required to bound perfDispatch and build invocations"

then_failed() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

lib_path="$repo_root/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
perf_bin="$repo_root/.lake/build/bin/perfDispatch"
expected_commit="4dd72814632a7da5ac50fe2e0bf93ab411ca4091"

REQ_KEYS=(protocol repeat scenario mode iterations wallNs nsPerOp processWallMs processCpuUserMs processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore loadAfter)
HM_KEYS=(workers streams capacity burst route handoff contention tail dispatched completed samples p50Ns p99Ns p999Ns)

CHECK_ERR=""
LAST_STATUS=0
LAST_OUT=""
LAST_ERR=""
LAST_LINE=""
run_seq=0
TREE_SNAPSHOT=""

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
  local rec="$1" scenario="$2" mode="$3" iters="$4" repeat="$5" got k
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
  bind_field "$rec" commit "$expected_commit" || return 1
  return 0
}

expect_hm() {
  local rec="$1" w="$2" s="$3" cap="$4" burst="$5" route="$6" handoff="$7" cont="$8" tail="$9"
  local iters="${10}" repeat="${11}" k gotw p50 p99 p999
  record_is "$rec" bench "${REQ_KEYS[@]}" "${HM_KEYS[@]}" || {
    _err "record is not bench + required 19-key prefix + handoff-matrix fields in exact order"
    return 1
  }
  check_common "$rec" handoff-matrix cps "$iters" "$repeat" || return 1
  for k in workers streams capacity burst contention dispatched completed samples p50Ns p99Ns p999Ns; do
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
  gotw="$(field "$rec" workers)" || { _err "missing field workers"; return 1; }
  if [ "$((10#$gotw))" -lt 2 ]; then
    _err "handoff-matrix workers must be >= 2, got $gotw"
    return 1
  fi
  case "$cont" in
    0 | 1) ;;
    *) _err "handoff-matrix contention must be 0 or 1, got $cont"; return 1 ;;
  esac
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

# --- invocation, output and cleanliness checks -----------------------------------------------

snapshot_tree() {
  TREE_SNAPSHOT=""
  command -v git >/dev/null 2>&1 || return 0
  git -C "$repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  TREE_SNAPSHOT="$(git -C "$repo_root" status --porcelain 2>/dev/null)" ||
    setup_error "cannot read git status while snapshotting the working tree"
}

check_tree_unchanged() {
  [ -n "$TREE_SNAPSHOT" ] || return 0
  local now
  now="$(git -C "$repo_root" status --porcelain 2>/dev/null)" ||
    setup_error "cannot read git status while checking working-tree cleanliness"
  [ "$now" = "$TREE_SNAPSHOT" ] ||
    setup_error "tracked working-tree state changed during the invocation" "$now"
}

run_with_limit() {
  local limit="$1" ctx="$2"
  shift 2
  run_seq=$((run_seq + 1))
  LAST_OUT="$tmp/run.$run_seq.out"
  LAST_ERR="$tmp/run.$run_seq.err"
  : >"$LAST_OUT"
  : >"$LAST_ERR"
  LAST_STATUS=0
  timeout --kill-after=5 "$limit" "$@" >"$LAST_OUT" 2>"$LAST_ERR" </dev/null || LAST_STATUS=$?
  if [ "$LAST_STATUS" -eq 124 ] || [ "$LAST_STATUS" -eq 137 ]; then
    setup_error "$ctx: watchdog bound ${limit}s expired (GNU timeout status $LAST_STATUS); bounded hang observation, not an assertion red" \
      "invocation=[$*]" "stdout=[$(head -n 5 "$LAST_OUT")]" "stderr=[$(tail -n 5 "$LAST_ERR")]"
  fi
}

build_perf_dispatch() {
  command -v lake >/dev/null 2>&1 || setup_error "lake is not on PATH; run through nix develop -c bash tests/handoff-hang-contract.sh <selector>"
  run_with_limit "$build_watchdog_seconds" "build perfDispatch" lake build perfDispatch
  if [ "$LAST_STATUS" -ne 0 ]; then
    setup_error "lake build perfDispatch failed (exit $LAST_STATUS)" "$(tail -n 20 "$LAST_ERR")"
  fi
  [ -x "$perf_bin" ] || setup_error "perfDispatch executable missing at $perf_bin"
}

run_exec() {
  local ctx="$1"
  shift
  run_with_limit "$watchdog_seconds" "$ctx" env LD_LIBRARY_PATH="$lib_path" "$perf_bin" "$@"
  check_tree_unchanged
}

require_zero_exit() {
  local ctx="$1"
  if [ "$LAST_STATUS" -eq 2 ]; then
    setup_error "$ctx: perfDispatch exited 2 (setup or argument failure)" \
      "stdout=[$(head -n 5 "$LAST_OUT")]" "stderr=[$(tail -n 5 "$LAST_ERR")]"
  fi
  if [ "$LAST_STATUS" -ne 0 ]; then
    then_failed "$ctx Then: expected exit 0, got $LAST_STATUS" \
      "stdout=[$(head -n 5 "$LAST_OUT")]" "stderr=[$(tail -n 5 "$LAST_ERR")]"
  fi
}

require_empty_stderr() {
  local ctx="$1"
  if [ -s "$LAST_ERR" ]; then
    then_failed "$ctx Then: stderr must be empty on success" "stderr=[$(head -n 5 "$LAST_ERR")]"
  fi
}

require_one_record() {
  local ctx="$1" n last_byte
  n=$(wc -l <"$LAST_OUT" | tr -d ' ')
  if [ "$n" -ne 1 ]; then
    then_failed "$ctx Then: expected exactly one record line on stdout" \
      "stdout_lines=$n" "stdout=[$(head -n 5 "$LAST_OUT")]" "stderr=[$(tail -n 5 "$LAST_ERR")]"
  fi
  last_byte="$(tail -c 1 "$LAST_OUT" | od -An -tu1 | tr -d ' \n')"
  if [ "$last_byte" != "10" ]; then
    then_failed "$ctx Then: stdout record must end with one trailing newline" \
      "last_byte=$last_byte" "stdout=[$(head -n 5 "$LAST_OUT")]"
  fi
  LAST_LINE="$(sed -n '1p' "$LAST_OUT")"
  case "$LAST_LINE" in
    bench\|*) ;;
    *) then_failed "$ctx Then: stdout line is not a bench record" "line=[$LAST_LINE]" ;;
  esac
}

run_hm_row() {
  local ctx="$1" w="$2" s="$3" cap="$4" burst="$5" route="$6" handoff="$7" cont="$8" tail="$9"
  local iters="${10}" repeat="${11}"
  run_exec "$ctx" --scenario handoff-matrix --mode cps --iterations "$iters" --repeat "$repeat" \
    --workers "$w" --streams "$s" --capacity "$cap" --burst "$burst" --route "$route" \
    --handoff "$handoff" --contention "$cont" --tail "$tail" --commit "$expected_commit"
  require_zero_exit "$ctx"
  require_empty_stderr "$ctx"
  require_one_record "$ctx"
  expect_hm "$LAST_LINE" "$w" "$s" "$cap" "$burst" "$route" "$handoff" "$cont" "$tail" "$iters" "$repeat" ||
    then_failed "$ctx Then: record contract violated" "$CHECK_ERR" "record=[$LAST_LINE]"
}

# --- HH1 — exact selection completes and emits one strict record ------------------------------

run_HH1() {
  build_perf_dispatch
  snapshot_tree
  run_hm_row "HH1 iterations=200 repeat=1 workers=4 streams=4 capacity=64 burst=8 route=shared-to-pinned handoff=spsc contention=0 tail=none" \
    4 4 64 8 shared-to-pinned spsc 0 none 200 1
}

# --- HH2 — bounded stress of the HH1 selection repeated eight times ---------------------------

run_HH2() {
  build_perf_dispatch
  snapshot_tree
  local k
  for k in 1 2 3 4 5 6 7 8; do
    run_hm_row "HH2 k=$k iterations=2000 repeat=$k workers=4 streams=4 capacity=64 burst=8 route=shared-to-pinned handoff=spsc contention=0 tail=none" \
      4 4 64 8 shared-to-pinned spsc 0 none 2000 "$k"
  done
}

# --- HH3 — capacity-8 backpressure and drain-tail bounded rows --------------------------------

run_HH3() {
  build_perf_dispatch
  snapshot_tree
  local base="HH3 capacity=8 iterations=200 repeat=1 workers=4 streams=4 route=shared-to-pinned handoff=spsc contention=0"
  run_hm_row "$base row=1 burst=8 tail=none" 4 4 8 8 shared-to-pinned spsc 0 none 200 1
  run_hm_row "$base row=2 burst=8 tail=drain" 4 4 8 8 shared-to-pinned spsc 0 drain 200 1
  run_hm_row "$base row=3 burst=64 tail=none" 4 4 8 64 shared-to-pinned spsc 0 none 200 1
  run_hm_row "$base row=4 burst=64 tail=drain" 4 4 8 64 shared-to-pinned spsc 0 drain 200 1
}

case "$selector" in
  HH1) run_HH1; exit 0 ;;
  HH2) run_HH2; exit 0 ;;
  HH3) run_HH3; exit 0 ;;
esac

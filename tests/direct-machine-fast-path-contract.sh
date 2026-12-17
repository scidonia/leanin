#!/usr/bin/env bash
#
# Behaviour checks for the machine-fastpath benchmark scenario and its driver surface.
# See tests/direct-machine-fast-path-contract.md for the scenario contract.
#
# The boundary is external: the built perfDispatch executable and bench/dispatch.sh are invoked
# and their stdout, stderr and exit status are observed. No check calls an internal Lean entry
# point, reaches a network service or model, or reads a live clock as evidence. Timing fields are
# parsed for form and ordering only and are never bounded or compared across rows.
#
# Usage, from the repository root:
#   nix develop -c bash tests/direct-machine-fast-path-contract.sh DM1
#   nix develop -c bash tests/direct-machine-fast-path-contract.sh DM2
#   nix develop -c bash tests/direct-machine-fast-path-contract.sh DM3
#
# DM1 drives the built perfDispatch executable and bench/dispatch.sh. DM2 reads the benchmark record,
# design chapter, PERFORMANCE section and campaign sidecar only; it builds nothing. DM3 elaborates a
# fixture-local probe module, inspects the generated step declarations and runs a fixture-local caller
# over public runtime operations.
#
# Exit status: 0 the selected scenario holds; 1 the scenario's own Then assertion fails;
# 2 setup failure (build, missing executable, scratch or watchdog timeout).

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
  DM1 | DM2 | DM3) ;;
  *)
    printf 'usage: %s DM1|DM2|DM3\n' "$0" >&2
    exit 2
    ;;
esac

# Clear inherited driver environment knobs so each invocation runs with its explicit arguments.
while IFS='=' read -r v _; do
  case "$v" in
    BENCH_DISPATCH_*) unset "$v" ;;
  esac
done < <(env)

watchdog_seconds="${DM_WATCHDOG:-120}"
build_watchdog_seconds="${DM_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/direct-machine-fast-path-contract.XXXXXX")" || {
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

REQ_KEYS=(protocol repeat scenario mode iterations wallNs nsPerOp processWallMs processCpuUserMs processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore loadAfter)
MF_KEYS=(operator completed samples p50Ns p99Ns p999Ns)

CHECK_ERR=""
LAST_STATUS=0
LAST_OUT=""
LAST_ERR=""
LAST_LINE=""
LINES=()
run_seq=0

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
  command -v lake >/dev/null 2>&1 || setup_error "lake is not on PATH; run through nix develop -c bash tests/direct-machine-fast-path-contract.sh DM1"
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

assert_empty_stderr() {
  local ctx="$1"
  if [ -s "$LAST_ERR" ]; then
    then_failed "$ctx Then: successful invocation must print no bytes on stderr" "stderr=[$(head -n 5 "$LAST_ERR")]"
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

assert_mf_line() {
  local idx="$1" ctx="$2"
  shift 2
  expect_mf "${LINES[$idx]}" "$@" || then_failed "$ctx Then: record $idx contract violated" "$CHECK_ERR" "record=[${LINES[$idx]}]"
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

# --- stub binary for driver record validation -----------------------------------------------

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

STUB_BIN=""
STUB_MARKER=""

stub_run_mf() {
  local rec="$1" status="${2:-0}" print="${3:-1}" mode="${4:-cps}" op="${5:-spawn}"
  rm -f "$STUB_MARKER"
  run_bounded env STUB_RECORD="$rec" STUB_STATUS="$status" STUB_PRINT="$print" STUB_MARKER="$STUB_MARKER" \
    bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" --iterations 4 \
      --binary "$STUB_BIN" --pin-cpus none
}

expect_stub_accepted() {
  local ctx="$1" rec="$2" mode="$3" op="$4"
  stub_run_mf "$rec" 0 1 "$mode" "$op"
  require_exit "$ctx" 0
  require_one_record "$ctx"
  if [ "$LAST_LINE" != "$rec" ]; then
    then_failed "$ctx Then: driver did not forward the stub record byte-exactly" "expected=[$rec]" "got=[$LAST_LINE]"
  fi
  assert_empty_stderr "$ctx"
  if [ ! -e "$STUB_MARKER" ]; then
    setup_error "$ctx: stub binary was not invoked"
  fi
  expect_mf "$LAST_LINE" "$op" 4 "$mode" || then_failed "$ctx Then: driver rejected or bound a valid record wrongly" "$CHECK_ERR"
}

expect_stub_rejected() {
  local ctx="$1" re="$2" rec="$3" mode="${4:-cps}" op="${5:-spawn}"
  stub_run_mf "$rec" 0 1 "$mode" "$op"
  require_exit "$ctx" 1
  assert_empty_stdout "$ctx"
  assert_stderr_re "$ctx" "$re"
  if ! grep -Fq -- "scenario=machine-fastpath" "$LAST_ERR"; then
    then_failed "$ctx Then: stderr does not name scenario machine-fastpath" "stderr=[$(head -n 5 "$LAST_ERR")]"
  fi
  if [ ! -e "$STUB_MARKER" ]; then
    setup_error "$ctx: stub binary was not invoked"
  fi
}

# --- DM1 — machine-fastpath grammar, value binding, modes and driver surface ------------------

run_DM1() {
  build_perf_dispatch
  local iters=4 mode op

  # Positive rows across all 3 modes x 4 operators.
  for mode in async cps direct; do
    for op in spawn select channel timer; do
      run_exec --scenario machine-fastpath --mode "$mode" --operator "$op" --iterations "$iters" --commit dm1commit
      require_exit "DM1 direct mode=$mode operator=$op" 0
      require_one_record "DM1 direct mode=$mode operator=$op"
      assert_empty_stderr "DM1 direct mode=$mode operator=$op"
      expect_mf "$LAST_LINE" "$op" "$iters" "$mode" ||
        then_failed "DM1 direct mode=$mode operator=$op Then: record contract violated" "$CHECK_ERR" "record=[$LAST_LINE]"
      bind_field "$LAST_LINE" commit dm1commit || then_failed "DM1 direct mode=$mode operator=$op Then: commit binding violated" "$CHECK_ERR"
    done
  done

  # Driver default operator order (canonical spawn, select, channel, timer) in the default cps mode.
  run_driver_sel --scenario machine-fastpath --iterations "$iters"
  require_exit "DM1 driver default operators" 0
  assert_empty_stderr "DM1 driver default operators"
  require_records "DM1 driver default operators" 4
  local -a mfo=(spawn select channel timer)
  local i
  for i in 0 1 2 3; do
    assert_mf_line "$i" "DM1 driver default operators" "${mfo[$i]}" "$iters" cps
  done

  # Driver explicit operator subsets and direct/async modes, including repeats.
  run_driver_sel --scenario machine-fastpath --mode direct --operator select,timer --iterations "$iters"
  require_exit "DM1 driver direct operator order" 0
  assert_empty_stderr "DM1 driver direct operator order"
  require_records "DM1 driver direct operator order" 2
  assert_mf_line 0 "DM1 driver direct operator order" select "$iters" direct
  assert_mf_line 1 "DM1 driver direct operator order" timer "$iters" direct

  run_driver_sel --scenario machine-fastpath --mode async --operator channel --iterations "$iters" --repeats 2
  require_exit "DM1 driver async repeat order" 0
  assert_empty_stderr "DM1 driver async repeat order"
  require_records "DM1 driver async repeat order" 2
  assert_mf_line 0 "DM1 driver async repeat order" channel "$iters" async 1
  assert_mf_line 1 "DM1 driver async repeat order" channel "$iters" async 2

  # --scenario all keeps machine-fastpath last with four cps operator rows after native-sync.
  run_driver_sel --scenario all --iterations 4
  require_exit "DM1 driver scenario all count" 0
  require_records "DM1 driver scenario all count" 27
  local total="${#LINES[@]}"
  [ "$total" -eq 27 ] || then_failed "DM1 driver scenario all count Then: expected 27 records" "got=$total"
  if ! printf '%s\n' "${LINES[22]}" | grep -Fq 'scenario=native-sync|'; then
    then_failed "DM1 driver scenario all count Then: expected native-sync at record 23 before machine-fastpath" "line=[${LINES[22]}]"
  fi
  assert_mf_line 23 "DM1 driver scenario all count" spawn 4 cps
  assert_mf_line 24 "DM1 driver scenario all count" select 4 cps
  assert_mf_line 25 "DM1 driver scenario all count" channel 4 cps
  assert_mf_line 26 "DM1 driver scenario all count" timer 4 cps

  # Executable refusal classes.
  expect_exec_refusal "DM1 exec refusal unknown operator" '--operator must be spawn, select, channel or timer' --scenario machine-fastpath --mode cps --operator bogus --iterations "$iters"
  expect_exec_refusal "DM1 exec refusal missing operator value" '--operator needs a value' --scenario machine-fastpath --mode cps --operator
  expect_exec_refusal "DM1 exec refusal operator on dispatch" '--operator is valid for scenario machine-fastpath only' --scenario dispatch --mode cps --operator spawn --iterations "$iters"
  expect_exec_refusal "DM1 exec refusal direct native" "mode 'direct'.*not supported" --scenario native-sync --mode direct --iterations "$iters"
  expect_exec_refusal "DM1 exec refusal direct dispatch" "mode 'direct'.*not supported" --scenario dispatch --mode direct --iterations "$iters"
  expect_exec_refusal "DM1 exec refusal async dispatch" "mode 'async'.*not supported" --scenario dispatch --mode async --iterations "$iters"
  expect_exec_refusal "DM1 exec refusal workers machine-fastpath" '--workers and --streams are not supported for scenario machine-fastpath' --scenario machine-fastpath --mode cps --workers 1 --iterations "$iters"
  expect_exec_refusal "DM1 exec refusal streams machine-fastpath" '--workers and --streams are not supported for scenario machine-fastpath' --scenario machine-fastpath --mode cps --streams 1 --iterations "$iters"
  expect_exec_refusal "DM1 exec refusal unknown mode machine-fastpath" "mode 'bogus'.*not supported" --scenario machine-fastpath --mode bogus --iterations "$iters"

  # Driver refusal classes.
  expect_driver_refusal "DM1 driver refusal unknown operator" '--operator/BENCH_DISPATCH_OPERATOR' --scenario machine-fastpath --operator bogus --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal operator on dispatch" '--operator is valid for scenario machine-fastpath only' --scenario dispatch --operator spawn --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal direct native" '--mode direct applies to machine-fastpath only' --scenario native-sync --mode direct --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal direct dispatch" '--mode direct applies to machine-fastpath only' --scenario dispatch --mode direct --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal direct all" '--mode direct applies to machine-fastpath only' --scenario all --mode direct --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal async dispatch" '--mode async applies to native-sync and machine-fastpath only' --scenario dispatch --mode async --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal async all" '--mode async applies to native-sync and machine-fastpath only' --scenario all --mode async --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal workers machine-fastpath" '--workers and --streams are not supported for scenario machine-fastpath' --scenario machine-fastpath --workers 1 --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal streams machine-fastpath" '--workers and --streams are not supported for scenario machine-fastpath' --scenario machine-fastpath --streams 1 --iterations "$iters"
  expect_driver_refusal "DM1 driver refusal unknown mode" 'must be async, cps or direct' --scenario machine-fastpath --mode bogus --iterations "$iters"

  # Driver record validation: field order, enums, counts and percentile ordering through a stub.
  STUB_BIN="$tmp/stub"
  STUB_MARKER="$tmp/stub-marker"
  make_stub "$STUB_BIN"
  local mf_opt="operator=spawn|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30"
  local rec_mf rec_mf_direct rec_mf_async
  rec_mf="$(build_record machine-fastpath cps 4 dm1 "$mf_opt")"
  rec_mf_direct="$(build_record machine-fastpath direct 4 dm1 "$mf_opt")"
  rec_mf_async="$(build_record machine-fastpath async 4 dm1 "$mf_opt")"
  expect_stub_accepted "DM1 stub positive cps" "$rec_mf" cps spawn
  expect_stub_accepted "DM1 stub positive direct" "$rec_mf_direct" direct spawn
  expect_stub_accepted "DM1 stub positive async" "$rec_mf_async" async spawn

  expect_stub_rejected "DM1 stub missing optional key" 'expected 25 fields, got 24' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=spawn|completed=4|samples=4|p50Ns=10|p99Ns=20')"
  expect_stub_rejected "DM1 stub extra field" 'expected 25 fields, got 26' \
    "$(build_record machine-fastpath cps 4 dm1 "$mf_opt|extra=1")"
  expect_stub_rejected "DM1 stub swapped optional keys" 'expected operator' \
    "$(build_record machine-fastpath cps 4 dm1 'completed=4|operator=spawn|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "DM1 stub duplicate key" 'duplicate key operator' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=spawn|completed=4|samples=4|p50Ns=10|operator=spawn|p999Ns=30')"
  expect_stub_rejected "DM1 stub empty value" 'empty value for key operator' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "DM1 stub invalid operator enum" 'invalid operator value bogus' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=bogus|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "DM1 stub operator knob mismatch" 'optional field operator is select, expected spawn' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=select|completed=4|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "DM1 stub invalid mode enum" 'invalid machine-fastpath mode bogus' \
    "$(build_record machine-fastpath bogus 4 dm1 "$mf_opt")" cps spawn
  expect_stub_rejected "DM1 stub mode mismatch" 'mode mismatch' \
    "$(build_record machine-fastpath async 4 dm1 "$mf_opt")" cps spawn
  expect_stub_rejected "DM1 stub completed mismatch" 'optional field completed is 3, expected 4' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=spawn|completed=3|samples=4|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "DM1 stub samples mismatch" 'optional field samples is 5, expected 4' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=spawn|completed=4|samples=5|p50Ns=10|p99Ns=20|p999Ns=30')"
  expect_stub_rejected "DM1 stub non-numeric percentile" 'non-numeric optional value for p99Ns' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=spawn|completed=4|samples=4|p50Ns=10|p99Ns=fast|p999Ns=30')"
  expect_stub_rejected "DM1 stub p50 gt p99" 'p50Ns exceeds p99Ns' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=spawn|completed=4|samples=4|p50Ns=30|p99Ns=20|p999Ns=40')"
  expect_stub_rejected "DM1 stub p99 gt p999" 'p99Ns exceeds p999Ns' \
    "$(build_record machine-fastpath cps 4 dm1 'operator=spawn|completed=4|samples=4|p50Ns=10|p99Ns=40|p999Ns=30')"

  # Stub output-shape failure classes and refusal-before-invocation separation.
  stub_run_mf "${rec_mf}"$'\n'"${rec_mf}" 0 1 cps spawn
  require_exit "DM1 stub two stdout lines" 1
  assert_empty_stdout "DM1 stub two stdout lines"
  assert_stderr_re "DM1 stub two stdout lines" 'expected 1 line, got 2'

  stub_run_mf "$rec_mf" 0 0 cps spawn
  require_exit "DM1 stub zero stdout lines" 1
  assert_empty_stdout "DM1 stub zero stdout lines"
  assert_stderr_re "DM1 stub zero stdout lines" 'expected 1 line, got 0'

  stub_run_mf "$rec_mf" 1 1 cps spawn
  require_exit "DM1 stub nonzero" 1
  assert_empty_stdout "DM1 stub nonzero"
  assert_stderr_re "DM1 stub nonzero" 'executable failed: scenario=machine-fastpath'

  rm -f "$STUB_MARKER"
  run_bounded env STUB_RECORD="$rec_mf" STUB_STATUS=0 STUB_PRINT=1 STUB_MARKER="$STUB_MARKER" \
    bash bench/dispatch.sh --scenario machine-fastpath --operator spawn --workers 1 --iterations 4 \
      --binary "$STUB_BIN" --pin-cpus none
  require_exit "DM1 argument refusal before stub" 2
  assert_empty_stdout "DM1 argument refusal before stub"
  assert_stderr_re "DM1 argument refusal before stub" '--workers and --streams are not supported for scenario machine-fastpath'
  if [ -e "$STUB_MARKER" ]; then
    then_failed "DM1 argument refusal before stub Then: the stub was invoked before argument rejection"
  fi
}

# --- DM2 — documentation and benchmark record pin --------------------------------------------

run_DM2() {
  local raw="bench/results/machine-fastpath-d4669d0.txt"
  local design="docs/design/14-direct-machine-fast-path.md"
  local perf="docs/PERFORMANCE.md"
  local sidecar="bench/results/campaign-d4669d0.md"
  local raw_commit="d4669d05275809efdb96e38eef7d73c814df4b8f"

  # Raw record: 60 nonempty machine-fastpath records in exact 25-token field order.
  [ -f "$raw" ] || then_failed "DM2 raw record Then: raw record file is missing" "path=$raw"
  local total nonempty line mode op key
  total=$(wc -l <"$raw" | tr -d ' ')
  mapfile -t LINES <"$raw"
  nonempty=0
  local i=0
  while [ "$i" -lt "${#LINES[@]}" ]; do
    [ -n "${LINES[$i]}" ] && nonempty=$((nonempty + 1))
    i=$((i + 1))
  done
  [ "$total" -eq 60 ] && [ "$nonempty" -eq 60 ] && [ "${#LINES[@]}" -eq 60 ] ||
    then_failed "DM2 raw record Then: expected 60 nonempty lines" "total_lines=$total" "nonempty_lines=$nonempty" "lines=${#LINES[@]}"

  local -A pair_count=()
  i=0
  while [ "$i" -lt "${#LINES[@]}" ]; do
    line="${LINES[$i]}"
    case "$line" in
      bench\|*) ;;
      *) then_failed "DM2 raw record Then: line $((i + 1)) is not a bench record" "line=[$line]" ;;
    esac
    mode="$(field "$line" mode)" || then_failed "DM2 raw record Then: line $((i + 1)) has no unique mode field" "line=[$line]"
    op="$(field "$line" operator)" || then_failed "DM2 raw record Then: line $((i + 1)) has no unique operator field" "line=[$line]"
    expect_mf "$line" "$op" 1000 "$mode" 1 ||
      then_failed "DM2 raw record Then: line $((i + 1)) violates the machine-fastpath record contract" "$CHECK_ERR" "line=[$line]"
    bind_field "$line" commit "$raw_commit" ||
      then_failed "DM2 raw record Then: line $((i + 1)) does not bind the measured commit" "$CHECK_ERR" "line=[$line]"
    key="$op|$mode"
    pair_count["$key"]=$(( ${pair_count["$key"]:-0} + 1 ))
    i=$((i + 1))
  done

  local o m count
  for o in spawn select channel timer; do
    for m in async cps direct; do
      key="$o|$m"
      count="${pair_count["$key"]:-0}"
      [ "$count" -eq 5 ] ||
        then_failed "DM2 raw record Then: operator $o mode $m must appear 5 times" "got=$count"
    done
  done

  # Design chapter: required sections and anchor phrases.
  [ -f "$design" ] || then_failed "DM2 design doc Then: design chapter is missing" "path=$design"
  local needle
  for needle in \
    'Direct-machine fast-path' \
    '## Candidate direct lowering' \
    '### Cancellation' \
    '### Loser settlement' \
    '### Owner lane' \
    '#185' \
    '#188' \
    'GO for a narrowed #185 follow-up' \
    'NO-GO for standalone timer-only lowering' \
    'spawnAwait'; do
    grep -Fq -- "$needle" "$design" ||
      then_failed "DM2 design doc Then: required design phrase or section is absent" "phrase=[$needle]" "path=$design"
  done

  # PERFORMANCE section 14.8: provenance, links, command, decision and limits.
  [ -f "$perf" ] || then_failed "DM2 PERFORMANCE Then: docs/PERFORMANCE.md is missing" "path=$perf"
  local sec="$tmp/dm2-perf-148.txt"
  awk '/^### 14\.8 /{f=1; print; next} f && /^#{2,3} /{exit} f{print}' "$perf" >"$sec"
  [ -s "$sec" ] ||
    then_failed "DM2 PERFORMANCE Then: section 14.8 is missing or empty" "path=$perf"
  for needle in \
    'd4669d0' \
    '../bench/results/machine-fastpath-d4669d0.txt' \
    '../bench/results/campaign-d4669d0.md' \
    '../design/14-direct-machine-fast-path.md' \
    '--scenario machine-fastpath' \
    'NO-GO' \
    '#185' \
    '#188' \
    'Limits'; do
    grep -Fq -- "$needle" "$sec" ||
      then_failed "DM2 PERFORMANCE Then: section 14.8 is missing a required element" "phrase=[$needle]"
  done
  if ! grep -Eiq 'go/no-go' "$sec"; then
    then_failed "DM2 PERFORMANCE Then: section 14.8 does not state the go/no-go decision" "phrase=[go/no-go]"
  fi

  # Campaign sidecar: commit, date, host, commands, coverage, limits and file index.
  [ -f "$sidecar" ] || then_failed "DM2 sidecar Then: campaign sidecar is missing" "path=$sidecar"
  for needle in \
    "$raw_commit" \
    'd4669d0' \
    '2026-12-17' \
    'guanyin' \
    '## Commands' \
    '--scenario machine-fastpath' \
    '60 records' \
    '## Limits' \
    '## File index' \
    'machine-fastpath-d4669d0.txt' \
    'campaign-d4669d0.md'; do
    grep -Fq -- "$needle" "$sidecar" ||
      then_failed "DM2 sidecar Then: campaign sidecar is missing a required element" "phrase=[$needle]" "path=$sidecar"
  done
}

# --- DM3 — ready channel/mutex/semaphore direct lowering with wrapped fallback ------------------

dm3_extract_classifier_group() {
  local file="$1" prefix="$2"
  grep -E "^[[:space:]]*\|[[:space:]]*\`\\(LeanIn\\.${prefix}\\." "$file" |
    sed -E "s/.*\`\\((LeanIn\\.${prefix}\\.[A-Za-z0-9_.?!]+).*/\\1/" |
    sort -u
}

dm3_struct_line() {
  local probe="$1" n
  n=$(grep -Ec "^dm3struct\|probe=${probe}\|" "$tmp/lean.out" || true)
  [ "$n" -eq 1 ] || return 1
  grep -E "^dm3struct\|probe=${probe}\|" "$tmp/lean.out" | head -n 1
}

dm3_struct_require() {
  local probe="$1" key="$2" exp="$3" line val
  line="$(dm3_struct_line "$probe")" ||
    then_failed "DM3 structural Then: expected one structural record for $probe" "file=$tmp/lean.out"
  val="$(field "$line" "$key")" ||
    then_failed "DM3 $probe Then: structural record has no unique field $key" "record=[$line]"
  [ "$val" = "$exp" ] ||
    then_failed "DM3 $probe Then: structural $key=$val, expected $exp" "record=[$line]"
}

dm3_check_probe() {
  local probe="$1" tryName="$2" wrapName="$3" via="$4" deadline="$5" line tryCount fallbackCount leak deadlineCount
  line="$(dm3_struct_line "$probe")" ||
    then_failed "DM3 $probe Then: expected one structural record for the probe" "file=$tmp/lean.out"
  tryCount="$(field "$line" tryCount)" ||
    then_failed "DM3 $probe Then: structural record has no unique tryCount" "record=[$line]"
  [ "$tryCount" = "1" ] ||
    then_failed "DM3 $probe Then: generated step lacks its direct ready call $tryName" \
      "tryCount=$tryCount, expected 1" "record=[$line]"
  dm3_struct_require "$probe" try "$tryName"
  dm3_struct_require "$probe" wrapper "$wrapName"
  dm3_struct_require "$probe" fallbackVia "$via"
  fallbackCount="$(field "$line" fallbackCount)" ||
    then_failed "DM3 $probe Then: structural record has no unique fallbackCount" "record=[$line]"
  [ "$fallbackCount" = "1" ] ||
    then_failed "DM3 $probe Then: generated step does not carry exactly one $wrapName fallback through the wrapper" \
      "fallbackCount=$fallbackCount, via=$via" "record=[$line]"
  deadlineCount="$(field "$line" deadlineCell)" ||
    then_failed "DM3 $probe Then: structural record has no unique deadlineCell" "record=[$line]"
  [ "$deadlineCount" = "$deadline" ] ||
    then_failed "DM3 $probe Then: deadlineCell count=$deadlineCount, expected $deadline" "record=[$line]"
  leak="$(field "$line" readyLeak)" ||
    then_failed "DM3 $probe Then: structural record has no unique readyLeak" "record=[$line]"
  [ "$leak" = "0" ] ||
    then_failed "DM3 $probe Then: the ready arm outside the fallback carries suspension/registration constants" \
      "readyLeak=$leak, expected 0" "record=[$line]"
}

dm3_unique() {
  local file="$1" caseId="$2" n
  n=$(grep -Ec "^dm3\|case=${caseId}\|" "$file" || true)
  [ "$n" -eq 1 ] || return 1
  grep -E "^dm3\|case=${caseId}\|" "$file" | head -n 1
}

dm3_val() {
  local file="$1" caseId="$2" key="$3" line
  line="$(dm3_unique "$file" "$caseId")" || return 1
  field "$line" "$key"
}

dm3_need() {
  local file="$1" caseId="$2" key="$3" exp="$4" line val
  line="$(dm3_unique "$file" "$caseId")" ||
    then_failed "DM3 $caseId Then: expected exactly one named record" "file=$file"
  val="$(field "$line" "$key")" ||
    then_failed "DM3 $caseId Then: missing or duplicate field $key" "line=[$line]"
  [ "$val" = "$exp" ] ||
    then_failed "DM3 $caseId Then: $key=$val, expected $exp" "line=[$line]"
}

dm3_nat_field() {
  local file="$1" caseId="$2" key="$3" val
  val="$(dm3_val "$file" "$caseId" "$key")" ||
    then_failed "DM3 $caseId Then: missing field $key" "file=$file"
  case "$val" in
    '' | *[!0-9]*)
      then_failed "DM3 $caseId Then: $key is not a decimal thread id" "value=[$val]"
      ;;
  esac
  printf '%s' "$val"
}

dm3_run_pinned() {
  local sel="$1" out="$tmp/$1.out" err="$tmp/$1.err" pid ready addr port i rc
  : >"$out"
  : >"$err"
  timeout --kill-after=5 "$watchdog_seconds" env LD_LIBRARY_PATH="$lib_path" \
    "$tmp/dm3caller" "$sel" >"$out" 2>"$err" &
  pid=$!
  ready=0
  i=0
  while [ "$i" -lt 600 ]; do
    if grep -Eq '^dm3\|ready=127\.0\.0\.1:[0-9]+$' "$out" 2>/dev/null; then
      ready=1
      break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.02
    i=$((i + 1))
  done
  if [ "$ready" -ne 1 ]; then
    if grep -q '^dm3|case=fatal|' "$out" 2>/dev/null; then
      wait "$pid" || true
      then_failed "DM3 $sel Then: the pinned probe did not start" \
        "stdout=[$(tail -n 5 "$out")]" "stderr=[$(tail -n 5 "$err")]"
    fi
    wait "$pid" || true
    setup_error "DM3 $sel: the pinned probe did not publish its ready address" \
      "stdout=[$(tail -n 5 "$out")]" "stderr=[$(tail -n 5 "$err")]"
  fi
  addr="$(sed -n 's/^dm3|ready=//p' "$out" | head -n 1)"
  port="${addr##*:}"
  if ! timeout --kill-after=5 "$watchdog_seconds" python3 "$tmp/client.py" "$port" \
      >"$tmp/$sel-client.log" 2>&1; then
    wait "$pid" || true
    setup_error "DM3 $sel: the loopback peer did not run" "$(tail -n 10 "$tmp/$sel-client.log")"
  fi
  wait "$pid"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "watchdog: DM3 $sel did not finish within ${watchdog_seconds}s"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "DM3 $sel: the caller exited $rc" \
      "stdout=[$(tail -n 10 "$out")]" "stderr=[$(tail -n 10 "$err")]"
}

run_DM3() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp" link="$tmp/link.rsp" obj name rc
  local probe_out="$tmp/lean.out" runtime_out="$tmp/runtime.out" runtime_err="$tmp/runtime.err"

  command -v lake >/dev/null 2>&1 ||
    setup_error "lake is not on PATH; run through nix develop -c bash tests/direct-machine-fast-path-contract.sh DM3"
  run_with_limit "$build_watchdog_seconds" lake build controls
  [ "$LAST_STATUS" -eq 0 ] ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$LAST_ERR")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done

  cat >"$tmp/DM3.lean" <<'LEAN'
module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Clock
public import LeanIn.Runtime.Net
public import LeanIn.Runtime.Scope
public import LeanIn.Sched.Executor
public import LeanIn.Async
public import LeanIn.Async.Op

open LeanIn

namespace DM3

public structure Event where
  state : Std.Mutex Bool
  cv : Std.Condvar

public def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

public def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

public def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

public structure Gate where
  state : Std.Mutex (Option String)
  cv : Std.Condvar

public def Gate.new : IO Gate := do
  return { state := ← Std.Mutex.new (none : Option String), cv := ← Std.Condvar.new }

public def Gate.signal (g : Gate) (tag : String) : IO Unit := do
  g.state.atomically do
    if (← get).isNone then set (some tag)
    g.cv.notifyAll

public def Gate.wait (g : Gate) : IO String := do
  g.state.atomicallyOnce g.cv (pred := do return (← get).isSome) (k := pure ())
  g.state.atomically do return ((← get).getD "none")

private def bump (c : Std.Mutex Nat) : IO Unit :=
  c.atomically do modify (fun n => n + 1)

private def pushTid (tids : Std.Mutex (List Nat)) : IO Unit := do
  let t ← IO.getTID
  tids.atomically do modify (fun xs => t.toNat :: xs)

private def markNat (tag : String) (n : Nat) : Nat :=
  dbg_trace s!"dm3mark|tag={tag}"
  n

private def markChan (tag : String) (ch : LeanIn.Task.Sync.Channel Nat) : LeanIn.Task.Sync.Channel Nat :=
  dbg_trace s!"dm3mark|tag={tag}"
  ch

private structure PushBox where
  n : Nat
  push : LeanIn.Task.Item → BaseIO Unit

private def markPushBox (tag : String) (p : LeanIn.Task.Item → BaseIO Unit) : PushBox :=
  let n := markNat s!"{tag}" 0
  { n := n,
    push := if n == 0 then p else fun _ => pure () }

private def markMutex (tag : String) (m : LeanIn.Task.Sync.Mutex) : LeanIn.Task.Sync.Mutex :=
  dbg_trace s!"dm3mark|tag={tag}"
  m

private def markSem (tag : String) (s : LeanIn.Task.Sync.Semaphore) : LeanIn.Task.Sync.Semaphore :=
  dbg_trace s!"dm3mark|tag={tag}"
  s

private def offset (ms : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ms

public async def dmSend (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat) (armed : Event)
    (after : Std.Mutex Nat) : LeanIn.Task.Sync.SendResult := do
  (do Event.signal armed)
  let r : LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch v))
  bump after
  return r

public async def dmRecv (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (armed : Event)
    (after : Std.Mutex Nat) : LeanIn.Task.Sync.RecvResult Nat := do
  (do Event.signal armed)
  let r : LeanIn.Task.Sync.RecvResult Nat :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Sync.Channel.recv ch))
  bump after
  return r

public async def dmMutex (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (m : LeanIn.Task.Sync.Mutex) (armed : Event)
    (after : Std.Mutex Nat) : Unit := do
  (do Event.signal armed)
  let r : Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Mutex.lock m))
  bump after
  return r

public async def dmSem (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (s : LeanIn.Task.Sync.Semaphore) (armed : Event)
    (after : Std.Mutex Nat) : Unit := do
  (do Event.signal armed)
  let r : Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Semaphore.acquire s))
  bump after
  return r

public async def dmSendPinned (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat) (armed : Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    LeanIn.Task.Sync.SendResult := do
  (do Event.signal armed)
  let r : LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch v))
  bump after
  pushTid tids
  return r

public async def dmRecvPinned (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (armed : Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    LeanIn.Task.Sync.RecvResult Nat := do
  (do Event.signal armed)
  let r : LeanIn.Task.Sync.RecvResult Nat :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv ch))
  bump after
  pushTid tids
  return r

public async def dmMutexPinned (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (m : LeanIn.Task.Sync.Mutex) (armed : Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Unit := do
  (do Event.signal armed)
  let r : Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Mutex.lock m))
  bump after
  pushTid tids
  return r

public async def dmSemPinned (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (s : LeanIn.Task.Sync.Semaphore) (armed : Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Unit := do
  (do Event.signal armed)
  let r : Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Semaphore.acquire s))
  bump after
  pushTid tids
  return r

public async def dmTimeoutSend (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat)
    (pending : Std.Mutex Nat) (after : Std.Mutex Nat) :
    Option LeanIn.Task.Sync.SendResult := do
  let r : Option LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset 1000)
      (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch v)))
  (do
    let p ← LeanIn.Runtime.HarnessClock.pending hc
    pending.atomically do set p)
  bump after
  return r

public async def dmTimeoutRecv (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (ch : LeanIn.Task.Sync.Channel Nat)
    (pending : Std.Mutex Nat) (after : Std.Mutex Nat) :
    Option (LeanIn.Task.Sync.RecvResult Nat) := do
  let r : Option (LeanIn.Task.Sync.RecvResult Nat) :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset 1000)
      (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv ch)))
  (do
    let p ← LeanIn.Runtime.HarnessClock.pending hc
    pending.atomically do set p)
  bump after
  return r

public async def dmTimeoutMutex (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (m : LeanIn.Task.Sync.Mutex)
    (pending : Std.Mutex Nat) (after : Std.Mutex Nat) : Option Unit := do
  let r : Option Unit :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset 1000)
      (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Mutex.lock m)))
  (do
    let p ← LeanIn.Runtime.HarnessClock.pending hc
    pending.atomically do set p)
  bump after
  return r

public async def dmTimeoutSem (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (s : LeanIn.Task.Sync.Semaphore)
    (pending : Std.Mutex Nat) (after : Std.Mutex Nat) : Option Unit := do
  let r : Option Unit :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset 1000)
      (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Semaphore.acquire s)))
  (do
    let p ← LeanIn.Runtime.HarnessClock.pending hc
    pending.atomically do set p)
  bump after
  return r

public async def dmSendMarked (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat) (armed : Event)
    (tag : String) (after : Std.Mutex Nat) : LeanIn.Task.Sync.SendResult := do
  (do Event.signal armed)
  let r : LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Async.awaitOp ((markPushBox s!"{tag}:push" push).push)
      (LeanIn.Task.Sync.Channel.send (markChan s!"{tag}:chan" ch)
        (markNat s!"{tag}:value" v)))
  bump after
  return r

public async def dmRecvMarked (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (armed : Event)
    (tag : String) (after : Std.Mutex Nat) : LeanIn.Task.Sync.RecvResult Nat := do
  (do Event.signal armed)
  let r : LeanIn.Task.Sync.RecvResult Nat :=
    await (LeanIn.Async.awaitOp ((markPushBox s!"{tag}:push" push).push)
      (LeanIn.Task.Sync.Channel.recv (markChan s!"{tag}:chan" ch)))
  bump after
  return r

public async def dmMutexMarked (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (m : LeanIn.Task.Sync.Mutex) (armed : Event)
    (tag : String) (after : Std.Mutex Nat) : Unit := do
  (do Event.signal armed)
  let r : Unit :=
    await (LeanIn.Async.awaitOp ((markPushBox s!"{tag}:push" push).push)
      (LeanIn.Task.Sync.Mutex.lock (markMutex s!"{tag}:mutex" m)))
  bump after
  return r

public async def dmSemMarked (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (s : LeanIn.Task.Sync.Semaphore) (armed : Event)
    (tag : String) (after : Std.Mutex Nat) : Unit := do
  (do Event.signal armed)
  let r : Unit :=
    await (LeanIn.Async.awaitOp ((markPushBox s!"{tag}:push" push).push)
      (LeanIn.Task.Sync.Semaphore.acquire (markSem s!"{tag}:sem" s)))
  bump after
  return r

public async def dmFinSend (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat) (fail : Bool)
    (fin : Std.Mutex Nat) (after : Std.Mutex Nat) :
    LeanIn.Task.Sync.SendResult := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  let r : LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch v))
  bump after
  if fail then
    throw (IO.userError "dm3-typed-fail")
  return r

public async def dmFinPinnedParked (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat) (armed : Event)
    (fin : Std.Mutex Nat) (after : Std.Mutex Nat) : Unit := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  (do Event.signal armed)
  let _r : LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch v))
  bump after
  return ()

private def esend : LeanIn.Task.Sync.SendResult → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def erecv : LeanIn.Task.Sync.RecvResult Nat → String
  | .value v => s!"value:{v}"
  | .empty => "empty"
  | .closed => "closed"

public async def dmRoundTrip (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat) : String := do
  let s : LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch v))
  let r : LeanIn.Task.Sync.RecvResult Nat :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv ch))
  return s!"{esend s},{erecv r}"

end DM3
namespace DM3Report

open Lean

meta partial def constCounts (e : Expr) (acc : NameMap Nat) : NameMap Nat :=
  match e with
  | .const c _ => acc.insert c ((acc.find? c).getD 0 + 1)
  | .app f a => constCounts a (constCounts f acc)
  | .lam _ t b _ => constCounts b (constCounts t acc)
  | .forallE _ t b _ => constCounts b (constCounts t acc)
  | .letE _ t v b _ => constCounts b (constCounts v (constCounts t acc))
  | .mdata _ b => constCounts b acc
  | .proj _ _ b => constCounts b acc
  | _ => acc

meta def argHead? (a : Expr) : Option Name :=
  match a.getAppFn with
  | .const c _ => some c
  | _ => none

meta partial def fallbackScan (e : Expr) (wrapper : Name) (acc : Nat × Nat) : Nat × Nat :=
  match e with
  | .app .. =>
    let fn := e.getAppFn
    let args := e.getAppArgs
    let acc :=
      match fn with
      | .const c _ =>
        if c == `LeanIn.Async.Machine.awaitOp then
          if args.any (fun a => argHead? a == some wrapper) then (acc.1 + 1, acc.2) else acc
        else if c == `LeanIn.Runtime.PinnedConnRoute.awaitOp then
          let hasWrapper := args.any (fun a => argHead? a == some wrapper)
          let hasRoute := args.any (fun a => argHead? a == some `LeanIn.Runtime.PinnedConn.route)
          if hasWrapper && hasRoute then (acc.1, acc.2 + 1) else acc
        else acc
      | _ => acc
    let acc :=
      match fn with
      | .const c _ =>
        if c == `LeanIn.Async.Machine.awaitOp || c == `LeanIn.Runtime.PinnedConnRoute.awaitOp then acc
        else fallbackScan fn wrapper acc
      | _ => fallbackScan fn wrapper acc
    args.toList.foldl (fun a x => fallbackScan x wrapper a) acc
  | .lam _ t b _ => fallbackScan b wrapper (fallbackScan t wrapper acc)
  | .forallE _ t b _ => fallbackScan b wrapper (fallbackScan t wrapper acc)
  | .letE _ t v b _ => fallbackScan b wrapper (fallbackScan v wrapper (fallbackScan t wrapper acc))
  | .mdata _ b => fallbackScan b wrapper acc
  | .proj _ _ b => fallbackScan b wrapper acc
  | _ => acc

meta partial def leakCount (e : Expr) (forbidden : List Name) : Nat :=
  match e with
  | .const c _ => if forbidden.contains c then 1 else 0
  | .app .. =>
    let fn := e.getAppFn
    let args := e.getAppArgs
    match fn with
    | .const c _ =>
      if c == `LeanIn.Async.Machine.awaitOp || c == `LeanIn.Runtime.PinnedConnRoute.awaitOp then
        0
      else
        let headLeak := if forbidden.contains c then 1 else 0
        headLeak + (args.toList.map (fun a => leakCount a forbidden)).foldl (· + ·) 0
    | _ =>
      leakCount fn forbidden + (args.toList.map (fun a => leakCount a forbidden)).foldl (· + ·) 0
  | .lam _ t b _ => leakCount t forbidden + leakCount b forbidden
  | .forallE _ t b _ => leakCount t forbidden + leakCount b forbidden
  | .letE _ t v b _ => leakCount t forbidden + leakCount v forbidden + leakCount b forbidden
  | .mdata _ b => leakCount b forbidden
  | .proj _ _ b => leakCount b forbidden
  | _ => 0

end DM3Report

open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← getEnv
  let specs : List (String × Name × Name × Name) := [
    ("dmSend", `DM3.dmSend.step, `LeanIn.Task.Sync.Channel.trySend, `LeanIn.Task.Sync.Channel.send),
    ("dmRecv", `DM3.dmRecv.step, `LeanIn.Task.Sync.Channel.tryRecv, `LeanIn.Task.Sync.Channel.recv),
    ("dmMutex", `DM3.dmMutex.step, `LeanIn.Task.Sync.Mutex.tryLock, `LeanIn.Task.Sync.Mutex.lock),
    ("dmSem", `DM3.dmSem.step, `LeanIn.Task.Sync.Semaphore.tryAcquire, `LeanIn.Task.Sync.Semaphore.acquire),
    ("dmSendPinned", `DM3.dmSendPinned.step, `LeanIn.Task.Sync.Channel.trySend, `LeanIn.Task.Sync.Channel.send),
    ("dmRecvPinned", `DM3.dmRecvPinned.step, `LeanIn.Task.Sync.Channel.tryRecv, `LeanIn.Task.Sync.Channel.recv),
    ("dmMutexPinned", `DM3.dmMutexPinned.step, `LeanIn.Task.Sync.Mutex.tryLock, `LeanIn.Task.Sync.Mutex.lock),
    ("dmSemPinned", `DM3.dmSemPinned.step, `LeanIn.Task.Sync.Semaphore.tryAcquire, `LeanIn.Task.Sync.Semaphore.acquire),
    ("dmTimeoutSend", `DM3.dmTimeoutSend.step, `LeanIn.Task.Sync.Channel.trySend, `LeanIn.Task.Sync.Channel.send),
    ("dmTimeoutRecv", `DM3.dmTimeoutRecv.step, `LeanIn.Task.Sync.Channel.tryRecv, `LeanIn.Task.Sync.Channel.recv),
    ("dmTimeoutMutex", `DM3.dmTimeoutMutex.step, `LeanIn.Task.Sync.Mutex.tryLock, `LeanIn.Task.Sync.Mutex.lock),
    ("dmTimeoutSem", `DM3.dmTimeoutSem.step, `LeanIn.Task.Sync.Semaphore.tryAcquire, `LeanIn.Task.Sync.Semaphore.acquire),
    ("dmSendMarked", `DM3.dmSendMarked.step, `LeanIn.Task.Sync.Channel.trySend, `LeanIn.Task.Sync.Channel.send),
    ("dmRecvMarked", `DM3.dmRecvMarked.step, `LeanIn.Task.Sync.Channel.tryRecv, `LeanIn.Task.Sync.Channel.recv),
    ("dmMutexMarked", `DM3.dmMutexMarked.step, `LeanIn.Task.Sync.Mutex.tryLock, `LeanIn.Task.Sync.Mutex.lock),
    ("dmSemMarked", `DM3.dmSemMarked.step, `LeanIn.Task.Sync.Semaphore.tryAcquire, `LeanIn.Task.Sync.Semaphore.acquire),
    ("dmFinSend", `DM3.dmFinSend.step, `LeanIn.Task.Sync.Channel.trySend, `LeanIn.Task.Sync.Channel.send),
    ("dmFinPinnedParked", `DM3.dmFinPinnedParked.step, `LeanIn.Task.Sync.Channel.trySend, `LeanIn.Task.Sync.Channel.send)
  ]
  let forbidden : List Name := [
    `LeanIn.Task.Cancel.new,
    `LeanIn.Runtime.PinnedConn.route,
    `LeanIn.Runtime.PinnedConnRoute.awaitOp,
    `LeanIn.Runtime.PinnedConnRoute.newOpCtx,
    `LeanIn.Runtime.PinnedConnRoute.opCtx,
    `LeanIn.Runtime.PinnedConnRoute.onStopItem,
    `LeanIn.Runtime.PinnedConnRoute.commitStop,
    `LeanIn.Runtime.PinnedConnRoute.commitStopOwner,
    `LeanIn.Runtime.PinnedConnRoute.cancelStop,
    `LeanIn.Runtime.PinnedConnRoute.admissionPush,
    `LeanIn.Async.Machine.awaitOp,
    `LeanIn.Async.awaitOp,
    `LeanIn.Task.Ctx
  ]
  for (probe, stepName, tryName, wrapName) in specs do
    let some ci := env.constants.find? stepName
      | throwError "missing probe step {stepName}"
    let val ← match ci with
      | .defnInfo v => pure v.value
      | _ => throwError "not defn {stepName}"
    let counts := DM3Report.constCounts val {}
    let tryCount := (counts.find? tryName).getD 0
    let deadlineCount := (counts.find? `LeanIn.Runtime.deadlineCell).getD 0
    let (machineFb, pinnedFb) := DM3Report.fallbackScan val wrapName (0, 0)
    let via :=
      if machineFb > 0 && pinnedFb > 0 then "both"
      else if machineFb > 0 then "machine"
      else if pinnedFb > 0 then "pinned"
      else "none"
    let fbCount := machineFb + pinnedFb
    let leak := DM3Report.leakCount val forbidden
    logInfo m!"dm3struct|probe={probe}|try={tryName}|tryCount={tryCount}|wrapper={wrapName}|fallbackVia={via}|fallbackCount={fbCount}|deadlineCell={deadlineCount}|readyLeak={leak}"
  let machineEntries : List (String × Name) := [
    ("dmSend", `DM3.dmSend), ("dmRecv", `DM3.dmRecv),
    ("dmMutex", `DM3.dmMutex), ("dmSem", `DM3.dmSem),
    ("dmSendPinned", `DM3.dmSendPinned), ("dmRecvPinned", `DM3.dmRecvPinned),
    ("dmMutexPinned", `DM3.dmMutexPinned), ("dmSemPinned", `DM3.dmSemPinned),
    ("dmTimeoutSend", `DM3.dmTimeoutSend), ("dmTimeoutRecv", `DM3.dmTimeoutRecv),
    ("dmTimeoutMutex", `DM3.dmTimeoutMutex), ("dmTimeoutSem", `DM3.dmTimeoutSem),
    ("dmSendMarked", `DM3.dmSendMarked), ("dmRecvMarked", `DM3.dmRecvMarked),
    ("dmMutexMarked", `DM3.dmMutexMarked), ("dmSemMarked", `DM3.dmSemMarked),
    ("dmFinSend", `DM3.dmFinSend), ("dmFinPinnedParked", `DM3.dmFinPinnedParked),
    ("dmRoundTrip", `DM3.dmRoundTrip)
  ]
  for (probe, entry) in machineEntries do
    let pre := entry.toString
    let mut names : List String := []
    for (cn, _) in env.constants.toList do
      let s := cn.toString
      if !s.startsWith "_private" && (s == pre || s.startsWith (pre ++ ".")) then
        if s != pre ++ ".St" && !s.startsWith (pre ++ ".St.") &&
           s != pre ++ ".finally.St" && !s.startsWith (pre ++ ".finally.St.") then
          let rel := if s == pre then "entry" else (s.drop (pre.length + 1)).toString
          names := rel :: names
    let sorted := names.mergeSort (· < ·)
    logInfo m!"dm3decls|probe={probe}|names={String.intercalate "," sorted}"
  match env.getModuleIdx? `LeanIn.Async with
  | none => throwError "LeanIn.Async module missing"
  | some idx =>
    let mut modNames : List String := []
    for (cn, _) in env.constants.toList do
      if env.getModuleIdxFor? cn == some idx then
        let s := cn.toString
        if !s.startsWith "_private" then modNames := s :: modNames
    let sorted := modNames.mergeSort (· < ·)
    logInfo m!"dm3asyncdecls|names={String.intercalate "," sorted}"
namespace DM3

public structure Rec where
  m : Std.Mutex (List (String × String))

public def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

public def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

public def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none => throw (IO.userError s!"missing observation: {k}")

public def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _ => toString e

private def readNat (c : Std.Mutex Nat) : IO Nat := c.atomically do pure (← get)

private def readTids (c : Std.Mutex (List Nat)) : IO (List Nat) := c.atomically do pure (← get)

private def sendText : LeanIn.Task.Sync.SendResult → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def recvText : LeanIn.Task.Sync.RecvResult Nat → String
  | .value v => s!"value:{v}"
  | .empty => "empty"
  | .closed => "closed"

private def optSendText : Option LeanIn.Task.Sync.SendResult → String
  | none => "none"
  | some s => s!"some:{sendText s}"

private def optRecvText : Option (LeanIn.Task.Sync.RecvResult Nat) → String
  | none => "none"
  | some r => s!"some:{recvText r}"

private def optUnitText : Option Unit → String
  | none => "none"
  | some () => "some:unit"

private def placeResultText {α : Type} (f : α → String) (r : Except IO.Error α) : String :=
  match r with
  | .ok v => s!"ok:{f v}"
  | .error e => s!"error:{errorKind e}"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private def ownerTry {α : Type} (pc : Runtime.PinnedConn) (act : IO α) :
    Runtime.Pinned (Option α) :=
  Runtime.Pinned.handle
    (do
      let v ← ownerIO pc act
      pure (some v))
    (fun _ => pure none)

private def attemptPlace {α : Type} (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

private def runOnRoute {α : Type} (pc : Runtime.PinnedConn)
    (body : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error α) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle
    (do
      let r ← (Runtime.PinnedConn.route pc).run body
      pure (.ok r))
    (fun err => pure (.error err))

private def recordPlace {α : Type} (rec : Rec) (label : String) (fmt : α → String)
    (res : Except IO.Error (Except IO.Error α)) : IO Unit := do
  match res with
  | .error err =>
      rec.put s!"{label}Channel" "thrown"
      rec.put s!"{label}Error" (errorKind err)
  | .ok (.ok v) =>
      rec.put s!"{label}Channel" "ok"
      rec.put s!"{label}Outcome" (fmt v)
  | .ok (.error err) =>
      rec.put s!"{label}Channel" "exceptValue"
      rec.put s!"{label}Error" (errorKind err)

private def startPinnedRoute (e : Sched.Executor LeanIn.Task.Item 256) (carriers : Nat)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO (Task (Except IO.Error Unit)) := do
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_ , outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) (some 1) true announce body
      match outcome with
      | .ok () => pure ()
      | .error err => say s!"dm3|case=routeError|errorKind={errorKind err}") _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "dm3: route published no address")
  say s!"dm3|ready={addr}"
  pure server

private def runFallbackSend : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let push := Runtime.sharedPush e
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let _ ← LeanIn.Task.Sync.Channel.trySend ch 0 push
  let armed ← Event.new
  let fence ← Gate.new
  let after ← Std.Mutex.new 0
  let coord ← IO.asTask (do
      Event.wait armed
      push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
      let _ ← Gate.wait fence
      LeanIn.Task.Sync.Channel.tryRecv ch push) _root_.Task.Priority.dedicated
  let out ← Runtime.run e (dmSend () push ch 7 armed after)
  let released ← IO.wait coord
  let a ← readNat after
  let got ← LeanIn.Task.Sync.Channel.tryRecv ch push
  match out, released with
  | .ok r, .ok rel =>
      say s!"dm3|case=fallbackSend|channel=ok|outcome={sendText r}|after={a}|release={recvText rel}|received={recvText got}"
  | .error err, _ => say s!"dm3|case=fallbackSend|channel=error|errorKind={errorKind err}"
  | _, .error err => say s!"dm3|case=fallbackSend|channel=ok|releaseError={errorKind err}"

private def runFallbackRecv : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let push := Runtime.sharedPush e
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let armed ← Event.new
  let fence ← Gate.new
  let after ← Std.Mutex.new 0
  let coord ← IO.asTask (do
      Event.wait armed
      push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
      let _ ← Gate.wait fence
      LeanIn.Task.Sync.Channel.trySend ch 99 push) _root_.Task.Priority.dedicated
  let out ← Runtime.run e (dmRecv () push ch armed after)
  let released ← IO.wait coord
  let a ← readNat after
  let remaining ← LeanIn.Task.Sync.Channel.tryRecv ch push
  match out, released with
  | .ok r, .ok rel =>
      say s!"dm3|case=fallbackRecv|channel=ok|outcome={recvText r}|after={a}|release={sendText rel}|remaining={recvText remaining}"
  | .error err, _ => say s!"dm3|case=fallbackRecv|channel=error|errorKind={errorKind err}"
  | _, .error err => say s!"dm3|case=fallbackRecv|channel=ok|releaseError={errorKind err}"

private def runFallbackMutex : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let push := Runtime.sharedPush e
  let m ← LeanIn.Task.Sync.Mutex.new
  let held ← LeanIn.Task.Sync.Mutex.tryLock m
  let armed ← Event.new
  let fence ← Gate.new
  let after ← Std.Mutex.new 0
  let coord ← IO.asTask (do
      Event.wait armed
      push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
      let _ ← Gate.wait fence
      LeanIn.Task.Sync.Mutex.unlock m push
      pure ()) _root_.Task.Priority.dedicated
  let out ← Runtime.run e (dmMutex () push m armed after)
  let released ← IO.wait coord
  let a ← readNat after
  let free ← LeanIn.Task.Sync.Mutex.tryLock m
  let locked := if free then "no" else "yes"
  match out, released with
  | .ok r, .ok () =>
      say s!"dm3|case=fallbackMutex|channel=ok|outcome=unit|after={a}|held={held}|locked={locked}"
  | .error err, _ => say s!"dm3|case=fallbackMutex|channel=error|errorKind={errorKind err}"
  | _, .error err => say s!"dm3|case=fallbackMutex|channel=ok|releaseError={errorKind err}"

private def runFallbackSem : IO Unit := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let push := Runtime.sharedPush e
  let s ← LeanIn.Task.Sync.Semaphore.new 0
  let armed ← Event.new
  let fence ← Gate.new
  let after ← Std.Mutex.new 0
  let coord ← IO.asTask (do
      Event.wait armed
      push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
      let _ ← Gate.wait fence
      LeanIn.Task.Sync.Semaphore.release s push
      pure ()) _root_.Task.Priority.dedicated
  let out ← Runtime.run e (dmSem () push s armed after)
  let released ← IO.wait coord
  let a ← readNat after
  let extra ← LeanIn.Task.Sync.Semaphore.tryAcquire s
  let consumed := if extra then "no" else "yes"
  match out, released with
  | .ok r, .ok () =>
      say s!"dm3|case=fallbackSem|channel=ok|outcome=unit|after={a}|consumed={consumed}"
  | .error err, _ => say s!"dm3|case=fallbackSem|channel=error|errorKind={errorKind err}"
  | _, .error err => say s!"dm3|case=fallbackSem|channel=ok|releaseError={errorKind err}"

private def runMarked : IO Unit := do
  -- ready send marked
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmSendMarked () push ch 7 armed "msend-ready" after)
    let a ← readNat after
    match out with
    | .ok r => say s!"dm3|case=markedSendReady|channel=ok|outcome={sendText r}|after={a}"
    | .error err => say s!"dm3|case=markedSendReady|channel=error|errorKind={errorKind err}"
  -- marked send fallback
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let _ ← LeanIn.Task.Sync.Channel.trySend ch 0 push
    let armed ← Event.new
    let fence ← Gate.new
    let after ← Std.Mutex.new 0
    let coord ← IO.asTask (do
        Event.wait armed
        push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
        let _ ← Gate.wait fence
        LeanIn.Task.Sync.Channel.tryRecv ch push) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmSendMarked () push ch 8 armed "msend-fb" after)
    let released ← IO.wait coord
    let a ← readNat after
    let got ← LeanIn.Task.Sync.Channel.tryRecv ch push
    match out, released with
    | .ok r, .ok _ => say s!"dm3|case=markedSendFallback|channel=ok|outcome={sendText r}|after={a}|received={recvText got}"
    | .error err, _ => say s!"dm3|case=markedSendFallback|channel=error|errorKind={errorKind err}"
    | _, .error err => say s!"dm3|case=markedSendFallback|channel=ok|releaseError={errorKind err}"
  -- ready recv marked
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let _ ← LeanIn.Task.Sync.Channel.trySend ch 31 push
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmRecvMarked () push ch armed "mrecv-ready" after)
    let a ← readNat after
    match out with
    | .ok r => say s!"dm3|case=markedRecvReady|channel=ok|outcome={recvText r}|after={a}"
    | .error err => say s!"dm3|case=markedRecvReady|channel=error|errorKind={errorKind err}"
  -- marked recv fallback
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let armed ← Event.new
    let fence ← Gate.new
    let after ← Std.Mutex.new 0
    let coord ← IO.asTask (do
        Event.wait armed
        push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
        let _ ← Gate.wait fence
        LeanIn.Task.Sync.Channel.trySend ch 32 push) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmRecvMarked () push ch armed "mrecv-fb" after)
    let released ← IO.wait coord
    let a ← readNat after
    let remaining ← LeanIn.Task.Sync.Channel.tryRecv ch push
    match out, released with
    | .ok r, .ok _ => say s!"dm3|case=markedRecvFallback|channel=ok|outcome={recvText r}|after={a}|remaining={recvText remaining}"
    | .error err, _ => say s!"dm3|case=markedRecvFallback|channel=error|errorKind={errorKind err}"
    | _, .error err => say s!"dm3|case=markedRecvFallback|channel=ok|releaseError={errorKind err}"
  -- ready mutex marked
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let m ← LeanIn.Task.Sync.Mutex.new
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmMutexMarked () push m armed "mmutex-ready" after)
    let a ← readNat after
    match out with
    | .ok () => say s!"dm3|case=markedMutexReady|channel=ok|outcome=unit|after={a}"
    | .error err => say s!"dm3|case=markedMutexReady|channel=error|errorKind={errorKind err}"
  -- marked mutex fallback
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let m ← LeanIn.Task.Sync.Mutex.new
    let _ ← LeanIn.Task.Sync.Mutex.tryLock m
    let armed ← Event.new
    let fence ← Gate.new
    let after ← Std.Mutex.new 0
    let coord ← IO.asTask (do
        Event.wait armed
        push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
        let _ ← Gate.wait fence
        LeanIn.Task.Sync.Mutex.unlock m push
        pure ()) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmMutexMarked () push m armed "mmutex-fb" after)
    let released ← IO.wait coord
    let a ← readNat after
    match out, released with
    | .ok (), .ok () => say s!"dm3|case=markedMutexFallback|channel=ok|outcome=unit|after={a}"
    | .error err, _ => say s!"dm3|case=markedMutexFallback|channel=error|errorKind={errorKind err}"
    | _, .error err => say s!"dm3|case=markedMutexFallback|channel=ok|releaseError={errorKind err}"
  -- ready sem marked
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let s ← LeanIn.Task.Sync.Semaphore.new 1
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmSemMarked () push s armed "msem-ready" after)
    let a ← readNat after
    match out with
    | .ok () => say s!"dm3|case=markedSemReady|channel=ok|outcome=unit|after={a}"
    | .error err => say s!"dm3|case=markedSemReady|channel=error|errorKind={errorKind err}"
  -- marked sem fallback
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let s ← LeanIn.Task.Sync.Semaphore.new 0
    let armed ← Event.new
    let fence ← Gate.new
    let after ← Std.Mutex.new 0
    let coord ← IO.asTask (do
        Event.wait armed
        push (LeanIn.Task.Item.ofAction (Gate.signal fence "fence"))
        let _ ← Gate.wait fence
        LeanIn.Task.Sync.Semaphore.release s push
        pure ()) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmSemMarked () push s armed "msem-fb" after)
    let released ← IO.wait coord
    let a ← readNat after
    match out, released with
    | .ok (), .ok () => say s!"dm3|case=markedSemFallback|channel=ok|outcome=unit|after={a}"
    | .error err, _ => say s!"dm3|case=markedSemFallback|channel=error|errorKind={errorKind err}"
    | _, .error err => say s!"dm3|case=markedSemFallback|channel=ok|releaseError={errorKind err}"
private def runBasicReady : IO Unit := do
  -- ready send
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 2
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmSend () push ch 7 armed after)
    let a ← readNat after
    let consumed ← LeanIn.Task.Sync.Channel.tryRecv ch push
    let second ← LeanIn.Task.Sync.Channel.tryRecv ch push
    match out with
    | .ok r => say s!"dm3|case=readySend|channel=ok|outcome={sendText r}|after={a}|consumed={recvText consumed}|second={recvText second}"
    | .error err => say s!"dm3|case=readySend|channel=error|errorKind={errorKind err}"
  -- ready recv
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let _ ← LeanIn.Task.Sync.Channel.trySend ch 41 push
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmRecv () push ch armed after)
    let a ← readNat after
    let remaining ← LeanIn.Task.Sync.Channel.tryRecv ch push
    match out with
    | .ok r => say s!"dm3|case=readyRecv|channel=ok|outcome={recvText r}|after={a}|remaining={recvText remaining}"
    | .error err => say s!"dm3|case=readyRecv|channel=error|errorKind={errorKind err}"
  -- ready mutex
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let m ← LeanIn.Task.Sync.Mutex.new
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmMutex () push m armed after)
    let a ← readNat after
    let free ← LeanIn.Task.Sync.Mutex.tryLock m
    let locked := if free then "no" else "yes"
    match out with
    | .ok () => say s!"dm3|case=readyMutex|channel=ok|outcome=unit|after={a}|locked={locked}"
    | .error err => say s!"dm3|case=readyMutex|channel=error|errorKind={errorKind err}"
  -- ready sem
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let s ← LeanIn.Task.Sync.Semaphore.new 1
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmSem () push s armed after)
    let a ← readNat after
    let extra ← LeanIn.Task.Sync.Semaphore.tryAcquire s
    let consumed := if extra then "no" else "yes"
    match out with
    | .ok () => say s!"dm3|case=readySem|channel=ok|outcome=unit|after={a}|consumed={consumed}"
    | .error err => say s!"dm3|case=readySem|channel=error|errorKind={errorKind err}"
  -- closed send
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    LeanIn.Task.Sync.Channel.close ch
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmSend () push ch 7 armed after)
    let a ← readNat after
    match out with
    | .ok r => say s!"dm3|case=closedSend|channel=ok|outcome={sendText r}|after={a}"
    | .error err => say s!"dm3|case=closedSend|channel=error|errorKind={errorKind err}"
  -- closed recv
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    LeanIn.Task.Sync.Channel.close ch
    let armed ← Event.new
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmRecv () push ch armed after)
    let a ← readNat after
    match out with
    | .ok r => say s!"dm3|case=closedRecv|channel=ok|outcome={recvText r}|after={a}"
    | .error err => say s!"dm3|case=closedRecv|channel=error|errorKind={errorKind err}"

private def runTimeout : IO Unit := do
  -- timeout ready send
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let pending ← Std.Mutex.new 0
    let after ← Std.Mutex.new 0
    let out ← Runtime.runVirtual hc e (dmTimeoutSend () push hc clock ch 7 pending after)
    let p ← readNat pending
    let a ← readNat after
    let queued ← LeanIn.Task.Sync.Channel.tryRecv ch push
    match out with
    | .ok r => say s!"dm3|case=timeoutSendReady|channel=ok|outcome={optSendText r}|after={a}|pending={p}|queued={recvText queued}"
    | .error err => say s!"dm3|case=timeoutSendReady|channel=error|errorKind={errorKind err}"
  -- timeout ready mutex
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let push := Runtime.sharedPush e
    let m ← LeanIn.Task.Sync.Mutex.new
    let pending ← Std.Mutex.new 0
    let after ← Std.Mutex.new 0
    let out ← Runtime.runVirtual hc e (dmTimeoutMutex () push hc clock m pending after)
    let p ← readNat pending
    let a ← readNat after
    let free ← LeanIn.Task.Sync.Mutex.tryLock m
    let locked := if free then "no" else "yes"
    match out with
    | .ok r => say s!"dm3|case=timeoutMutexReady|channel=ok|outcome={optUnitText r}|after={a}|pending={p}|locked={locked}"
    | .error err => say s!"dm3|case=timeoutMutexReady|channel=error|errorKind={errorKind err}"
  -- timeout recv deadline wins
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let pending ← Std.Mutex.new 0
    let after ← Std.Mutex.new 0
    let out ← Runtime.runVirtual hc e (dmTimeoutRecv () push hc clock ch pending after)
    let p ← readNat pending
    let a ← readNat after
    match out with
    | .ok r => say s!"dm3|case=timeoutRecvDeadline|channel=ok|outcome={optRecvText r}|after={a}|pending={p}"
    | .error err => say s!"dm3|case=timeoutRecvDeadline|channel=error|errorKind={errorKind err}"
  -- timeout sem deadline wins
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let push := Runtime.sharedPush e
    let s ← LeanIn.Task.Sync.Semaphore.new 0
    let pending ← Std.Mutex.new 0
    let after ← Std.Mutex.new 0
    let out ← Runtime.runVirtual hc e (dmTimeoutSem () push hc clock s pending after)
    let p ← readNat pending
    let a ← readNat after
    match out with
    | .ok r => say s!"dm3|case=timeoutSemDeadline|channel=ok|outcome={optUnitText r}|after={a}|pending={p}"
    | .error err => say s!"dm3|case=timeoutSemDeadline|channel=error|errorKind={errorKind err}"

private def runFin : IO Unit := do
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let fin ← Std.Mutex.new 0
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmFinSend () push ch 5 false fin after)
    let f ← readNat fin
    let a ← readNat after
    match out with
    | .ok r => say s!"dm3|case=finReady|channel=ok|outcome={sendText r}|fin={f}|after={a}"
    | .error err => say s!"dm3|case=finReady|channel=error|errorKind={errorKind err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let fin ← Std.Mutex.new 0
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (dmFinSend () push ch 6 true fin after)
    let f ← readNat fin
    let a ← readNat after
    match out with
    | .error err => say s!"dm3|case=finTypedFail|channel=typedError|kind={errorKind err}|fin={f}|after={a}"
    | .ok r => say s!"dm3|case=finTypedFail|channel=ok|outcome={sendText r}|fin={f}|after={a}"

private def refRoundTrip (ch : LeanIn.Task.Sync.Channel Nat) (v : Nat) :
    LeanIn.Task.Async String := do
  let s ← LeanIn.Task.Sync.Channel.send ch v
  let r ← LeanIn.Task.Sync.Channel.recv ch
  return s!"{sendText s},{recvText r}"

private def runParity : IO Unit := do
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let out ← Runtime.run e (dmRoundTrip () push ch 5)
    match out with
    | .ok r => say s!"dm3|case=parityCompiled|channel=ok|outcome={r}"
    | .error err => say s!"dm3|case=parityCompiled|channel=error|errorKind={errorKind err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let out ← Runtime.run e (refRoundTrip ch 5)
    say s!"dm3|case=parityReference|channel=ok|outcome={out}"

private def formatTids (tids : List Nat) : String :=
  match tids.reverse with
  | [] => "none"
  | xs => String.intercalate "," (xs.map toString)

private def firstTid (tids : List Nat) : String :=
  match tids.reverse with
  | [] => "none"
  | x :: _ => toString x

private def runPinnedReady : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let push := Runtime.sharedPush e
  let chSend ← LeanIn.Task.Sync.Channel.new Nat 2
  let chRecv ← LeanIn.Task.Sync.Channel.new Nat 2
  let _ ← LeanIn.Task.Sync.Channel.trySend chRecv 21 push
  let m ← LeanIn.Task.Sync.Mutex.new
  let s ← LeanIn.Task.Sync.Semaphore.new 1
  let armed ← Event.new
  let after ← Std.Mutex.new 0
  let tids ← Std.Mutex.new ([] : List Nat)
  let rec ← Rec.new [
    ("handlerTid", "none"), ("sendChannel", "none"), ("sendOutcome", "none"),
    ("sendError", "none"), ("recvChannel", "none"), ("recvOutcome", "none"),
    ("recvError", "none"), ("mutexChannel", "none"), ("mutexOutcome", "none"),
    ("mutexError", "none"), ("semChannel", "none"), ("semOutcome", "none"),
    ("semError", "none"), ("locked", "none"), ("consumed", "none"),
    ("after", "0"), ("resumeCount", "0"), ("resumeTid", "none"), ("resumeTids", "none")]
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "handlerTid" (toString (← tidNow)))
    let r1 ← runOnRoute pc (fun pc' => dmSendPinned pc' push chSend 7 armed after tids)
    let _ ← ownerTry pc (recordPlace rec "send" sendText r1)
    let r2 ← runOnRoute pc (fun pc' => dmRecvPinned pc' push chRecv armed after tids)
    let _ ← ownerTry pc (recordPlace rec "recv" recvText r2)
    let r3 ← runOnRoute pc (fun pc' => dmMutexPinned pc' push m armed after tids)
    let _ ← ownerTry pc (recordPlace rec "mutex" (fun (_ : Unit) => "unit") r3)
    let r4 ← runOnRoute pc (fun pc' => dmSemPinned pc' push s armed after tids)
    let _ ← ownerTry pc (recordPlace rec "sem" (fun (_ : Unit) => "unit") r4)
    let _ ← ownerTry pc (do
      let free ← LeanIn.Task.Sync.Mutex.tryLock m
      rec.put "locked" (if free then "no" else "yes")
      let extra ← LeanIn.Task.Sync.Semaphore.tryAcquire s
      rec.put "consumed" (if extra then "no" else "yes"))
    pure ()
  let server ← startPinnedRoute e 2 handler
  let _ ← IO.wait server
  let a ← readNat after
  let ts ← readTids tids
  rec.put "after" (toString a)
  rec.put "resumeCount" (toString ts.length)
  rec.put "resumeTid" (firstTid ts)
  rec.put "resumeTids" (formatTids ts)
  let line ← Rec.line rec "dm3|case=pinnedReady" [
    "handlerTid", "sendChannel", "sendOutcome", "sendError",
    "recvChannel", "recvOutcome", "recvError", "mutexChannel", "mutexOutcome",
    "mutexError", "semChannel", "semOutcome", "semError", "locked", "consumed",
    "after", "resumeCount", "resumeTid", "resumeTids"]
  say line
  return 0

private def runPinnedFallback : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let push := Runtime.sharedPush e
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let _ ← LeanIn.Task.Sync.Channel.trySend ch 6 push
  let armed ← Event.new
  let fence ← Gate.new
  let after ← Std.Mutex.new 0
  let tids ← Std.Mutex.new ([] : List Nat)
  let rec ← Rec.new [
    ("handlerTid", "none"), ("releaseTid", "none"), ("release", "none"),
    ("sendChannel", "none"), ("sendOutcome", "none"), ("sendError", "none"),
    ("received", "none"), ("after", "0"), ("resumeCount", "0"),
    ("resumeTid", "none"), ("resumeTids", "none")]
  let coord ← IO.asTask (do
      Event.wait armed
      let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal fence "fence")
      let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable item).val
      let _ ← Gate.wait fence
      rec.put "releaseTid" (toString (← tidNow))
      let rel ← LeanIn.Task.Sync.Channel.tryRecv ch push
      rec.put "release" (recvText rel)) _root_.Task.Priority.dedicated
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "handlerTid" (toString (← tidNow)))
    let res ← runOnRoute pc (fun pc' => dmSendPinned pc' push ch 7 armed after tids)
    let _ ← ownerTry pc (recordPlace rec "send" sendText res)
    pure ()
  let server ← startPinnedRoute e 2 handler
  let _ ← IO.wait server
  let _ ← IO.wait coord
  let a ← readNat after
  let ts ← readTids tids
  let got ← LeanIn.Task.Sync.Channel.tryRecv ch push
  rec.put "received" (recvText got)
  rec.put "after" (toString a)
  rec.put "resumeCount" (toString ts.length)
  rec.put "resumeTid" (firstTid ts)
  rec.put "resumeTids" (formatTids ts)
  let line ← Rec.line rec "dm3|case=pinnedFallback" [
    "handlerTid", "releaseTid", "release", "sendChannel", "sendOutcome",
    "sendError", "received", "after", "resumeCount", "resumeTid", "resumeTids"]
  say line
  return 0

private def runPinnedStop : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let push := Runtime.sharedPush e
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let _ ← LeanIn.Task.Sync.Channel.trySend ch 6 push
  let armed ← Event.new
  let fence ← Gate.new
  let fin ← Std.Mutex.new 0
  let after ← Std.Mutex.new 0
  let aborts ← Std.Mutex.new 0
  let dones ← Std.Mutex.new 0
  let fails ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("handlerTid", "none"), ("stopTid", "none"), ("abortKind", "none"),
    ("fin", "0"), ("after", "0"), ("aborts", "0"), ("dones", "0"),
    ("fails", "0"), ("placeChannel", "none"), ("placeOutcome", "none"), ("placeError", "none")]
  let coord ← IO.asTask (do
      Event.wait armed
      let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (Gate.signal fence "fence")
      let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable item).val
      let _ ← Gate.wait fence
      rec.put "stopTid" (toString (← tidNow))
      Sched.Executor.stop e) _root_.Task.Priority.dedicated
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do rec.put "handlerTid" (toString (← tidNow)))
    let body : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error Unit := fun pc' =>
      ⟨fun k ctx =>
        dmFinPinnedParked.runWithAbort pc' push ch 7 armed fin after
          ({ done := fun (_ : Unit) =>
               (do
                 dones.atomically do modify (fun n => n + 1)
                 k (.ok ()) ctx),
             fail := fun err =>
               (do
                 fails.atomically do modify (fun n => n + 1)
                 rec.put "failKind" (errorKind err)
                 k (.error err) ctx) } : LeanIn.Async.CompletionOf IO.Error Unit)
          (fun reason => do
            aborts.atomically do modify (fun n => n + 1)
            rec.put "abortKind" (errorKind reason)
            k (.ok ()) ctx)⟩
    let res ← runOnRoute pc body
    let _ ← ownerTry pc (recordPlace rec "place" (fun (_ : Unit) => "unit") res)
    pure ()
  let server ← startPinnedRoute e 2 handler
  let _ ← IO.wait server
  let _ ← IO.wait coord
  let f ← readNat fin
  let a ← readNat after
  let ab ← readNat aborts
  let dn ← readNat dones
  let fl ← readNat fails
  rec.put "fin" (toString f)
  rec.put "after" (toString a)
  rec.put "aborts" (toString ab)
  rec.put "dones" (toString dn)
  rec.put "fails" (toString fl)
  let line ← Rec.line rec "dm3|case=pinnedStop" [
    "handlerTid", "stopTid", "abortKind", "fin", "after", "aborts",
    "dones", "fails", "placeChannel", "placeOutcome", "placeError"]
  say line
  return 0

private def runAllRuntime : IO UInt32 := do
  runBasicReady
  runFallbackSend
  runFallbackRecv
  runFallbackMutex
  runFallbackSem
  runMarked
  runTimeout
  runFin
  runParity
  return 0

end DM3

public def main (args : List String) : IO UInt32 :=
  try
    match args with
    | ["runtime"] => DM3.runAllRuntime
    | ["pinned-ready"] => DM3.runPinnedReady
    | ["pinned-fallback"] => DM3.runPinnedFallback
    | ["pinned-stop"] => DM3.runPinnedStop
    | _ =>
        IO.println "dm3|usage=runtime|pinned-ready|pinned-fallback|pinned-stop"
        return 2
  catch err =>
    IO.println s!"dm3|case=fatal|error={toString err}"
    return 0
LEAN

  cat >"$tmp/client.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    sock.settimeout(None)
    while sock.recv(4096):
        pass
finally:
    sock.close()
PY

  timeout --kill-after=5 "$build_watchdog_seconds" lake env lean --stdin -c "$tmp/DM3.c" \
    <"$tmp/DM3.lean" >"$probe_out" 2>"$tmp/lean.err"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "watchdog: the DM3 probe module did not elaborate within ${build_watchdog_seconds}s"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "the DM3 probe module did not elaborate" \
      "$(tail -n 30 "$tmp/lean.err")" "$(tail -n 10 "$probe_out")"

  timeout --kill-after=5 "$build_watchdog_seconds" lake env leanc -o "$tmp/dm3caller" \
    "$tmp/DM3.c" "@$link" >"$tmp/link.out" 2>&1
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "watchdog: the DM3 caller did not link within ${build_watchdog_seconds}s"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "the DM3 caller did not link" "$(tail -n 30 "$tmp/link.out")"
  [ -x "$tmp/dm3caller" ] || setup_error "the DM3 caller was not produced"

  # Structural no-new-surface controls: classifier groups, public declaration set, probe declaration sets.
  cat >"$tmp/dm3-runtime.expected" <<'EOF'
LeanIn.Runtime.Io.acceptRaw
LeanIn.Runtime.Io.closeRaw
LeanIn.Runtime.Io.recvRaw
LeanIn.Runtime.Io.recvStallRaw
LeanIn.Runtime.Io.recvTimeoutRaw
LeanIn.Runtime.Io.sendAllRaw
LeanIn.Runtime.Io.sendRaw
LeanIn.Runtime.Io.sleepRaw
LeanIn.Runtime.RawCell.await
LeanIn.Runtime.RawCell.new
LeanIn.Runtime.RawCell.resolve
LeanIn.Runtime.VM.runAsync
LeanIn.Runtime.selectRaw
LeanIn.Runtime.timeoutRaw
LeanIn.Runtime.timerRaw
EOF
  cat >"$tmp/dm3-async.expected" <<'EOF'
LeanIn.Async.Machine.awaitOp
LeanIn.Async.Op.close
LeanIn.Async.Op.read
LeanIn.Async.Op.send
LeanIn.Async.Op.sendAll
LeanIn.Async.awaitOp
EOF
  dm3_extract_classifier_group LeanIn/Async.lean Runtime >"$tmp/dm3-runtime.txt"
  dm3_extract_classifier_group LeanIn/Async.lean Async >"$tmp/dm3-async.txt"
  local diff_out runtime_lines async_lines
  runtime_lines=$(grep -Ec '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Runtime\.' LeanIn/Async.lean || true)
  async_lines=$(grep -Ec '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Async\.' LeanIn/Async.lean || true)
  [ "$runtime_lines" -eq 17 ] ||
    then_failed "DM3 structural no-new-surface Then: classifier Runtime pattern lines=$runtime_lines, expected 17 (the existing fifteen unique names)"
  [ "$async_lines" -eq 6 ] ||
    then_failed "DM3 structural no-new-surface Then: classifier Async pattern lines=$async_lines, expected 6"
  if grep -nE '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Runtime\.' LeanIn/Async.lean |
      grep -vE 'LeanIn\.Runtime\.(Io\.(acceptRaw|closeRaw|recvRaw|recvStallRaw|recvTimeoutRaw|sendAllRaw|sendRaw|sleepRaw)|RawCell\.(await|new|resolve)|VM\.runAsync|selectRaw|timeoutRaw|timerRaw)' >/dev/null; then
    then_failed "DM3 structural no-new-surface Then: a classifier Runtime pattern names an unpinned Runtime constant"
  fi
  if ! diff_out="$(diff -u "$tmp/dm3-runtime.expected" "$tmp/dm3-runtime.txt")"; then
    then_failed "DM3 structural no-new-surface Then: classifier Runtime group differs from the pinned fifteen names" "$diff_out"
  fi
  if ! diff_out="$(diff -u "$tmp/dm3-async.expected" "$tmp/dm3-async.txt")"; then
    then_failed "DM3 structural no-new-surface Then: classifier Async group differs from the pinned six names" "$diff_out"
  fi
  grep -Fxq 'LeanIn.Runtime.Io.sleepRaw' "$tmp/dm3-runtime.txt" ||
    setup_error "DM3 classifier detector affirmative control: existing Runtime pattern was not extracted"
  grep -Fxq 'LeanIn.Async.awaitOp' "$tmp/dm3-async.txt" ||
    setup_error "DM3 classifier detector affirmative control: existing Async pattern was not extracted"
  cp LeanIn/Async.lean "$tmp/dm3-async-mutant.lean"
  printf '  | `(LeanIn.Runtime.Dm3Bogus.op) => pure (.unknown)\n' >>"$tmp/dm3-async-mutant.lean"
  dm3_extract_classifier_group "$tmp/dm3-async-mutant.lean" Runtime >"$tmp/dm3-runtime-mutant.txt"
  if diff -q "$tmp/dm3-runtime.expected" "$tmp/dm3-runtime-mutant.txt" >/dev/null 2>&1; then
    setup_error "DM3 classifier detector near-miss control did not reject an added Runtime pattern"
  fi
  grep -Fxq 'LeanIn.Runtime.Dm3Bogus.op' "$tmp/dm3-runtime-mutant.txt" ||
    setup_error "DM3 classifier detector near-miss control did not extract the added Runtime pattern"

  cat >"$tmp/dm3-asyncdecls.expected" <<'EOF'
LeanIn.Async.Op.leanIn
LeanIn.Async.asyncCallbackDecl
LeanIn.Async.asyncCallbackInvoke
LeanIn.Async.asyncFinallyDecl
LeanIn.Async.awaitOp
LeanIn.Async.computedInlining
LeanIn.Async.elabMachineRunResultType
LeanIn.Async.elabSpawnAwaitResultType
LeanIn.Async.elabSpawnResultType
LeanIn.Async.finallyDirect
LeanIn.Async.finallyEntry
LeanIn.Async.finallyEntryPinned
LeanIn.Async.instAwaitableForallItemBaseIOUnitAsync
LeanIn.Async.instInhabitedCallbackSig.default
LeanIn.Async.instInhabitedFreeInfo.default
LeanIn.Async.instInhabitedItem.default
LeanIn.Async.machineRunResultType
LeanIn.Async.mergeBound
LeanIn.Async.pruneDeadCaptures
LeanIn.Async.reportInlining
LeanIn.Async.spawnAwaitResultType
LeanIn.Async.spawnResultType
LeanIn.Async.«_aux_LeanIn_Async___elabRules_LeanIn_Async_command__AsyncDef_(_:_)_:_Raises_:=__1»
LeanIn.Async.«command__AsyncDef_(_:_)_:_Raises_:=_»
EOF
  local asyncdecls_count
  asyncdecls_count=$(grep -c '^dm3asyncdecls|names=' "$probe_out" || true)
  [ "$asyncdecls_count" -eq 1 ] ||
    then_failed "DM3 structural no-new-surface Then: expected one LeanIn.Async declaration record" \
      "found=$asyncdecls_count"
  grep '^dm3asyncdecls|names=' "$probe_out" | sed 's/^dm3asyncdecls|names=//' | tr ',' '\n' >"$tmp/dm3-asyncdecls.actual"
  grep -Fxq 'LeanIn.Async.awaitOp' "$tmp/dm3-asyncdecls.actual" ||
    setup_error "DM3 declaration detector affirmative control: existing LeanIn.Async.awaitOp missing"
  grep -Fxq 'LeanIn.Async.finallyDirect' "$tmp/dm3-asyncdecls.actual" ||
    setup_error "DM3 declaration detector affirmative control: existing LeanIn.Async.finallyDirect missing"
  cp "$tmp/dm3-asyncdecls.actual" "$tmp/dm3-asyncdecls.mutant"
  printf 'LeanIn.Async.dm3BogusReady\n' >>"$tmp/dm3-asyncdecls.mutant"
  sort -u -o "$tmp/dm3-asyncdecls.mutant" "$tmp/dm3-asyncdecls.mutant"
  if diff -q "$tmp/dm3-asyncdecls.expected" "$tmp/dm3-asyncdecls.mutant" >/dev/null 2>&1; then
    setup_error "DM3 declaration detector near-miss control did not reject an added LeanIn.Async declaration"
  fi
  if ! diff_out="$(diff -u "$tmp/dm3-asyncdecls.expected" "$tmp/dm3-asyncdecls.actual")"; then
    then_failed "DM3 structural no-new-surface Then: LeanIn/Async.lean public declaration set changed" "$diff_out"
  fi

  local probe_decls_expected="$tmp/dm3-probe-decls.txt"
  cat >"$probe_decls_expected" <<'EOF'
dmSend|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmRecv|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmMutex|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmSem|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmSendPinned|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmRecvPinned|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmMutexPinned|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmSemPinned|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmTimeoutSend|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmTimeoutRecv|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmTimeoutMutex|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmTimeoutSem|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmSendMarked|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmRecvMarked|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmMutexMarked|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmSemMarked|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmFinSend|entry,finally.run,finally.step,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmFinPinnedParked|entry,finally.run,finally.step,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step
dmRoundTrip|entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step,step._unsafe_rec
EOF
  local decls_count probe expected got
  decls_count=$(grep -c '^dm3decls|' "$probe_out" || true)
  [ "$decls_count" -eq 19 ] ||
    then_failed "DM3 structural no-new-surface Then: expected one generated-declaration record per probe" \
      "found=$decls_count, expected=19"
  local dmSendDecls
  dmSendDecls="$(grep '^dm3decls|probe=dmSend|' "$probe_out" | sed 's/^dm3decls|probe=dmSend|names=//')"
  case "$dmSendDecls" in
    *entry*step*) : ;;
    *) setup_error "DM3 declaration-set detector affirmative control: dmSend family names missing entry/step" ;;
  esac
  dm3_decl_set_eq() { [ "$1" = "$2" ]; }
  if dm3_decl_set_eq "$dmSendDecls" "${dmSendDecls},readyHelper"; then
    setup_error "DM3 declaration-set detector near-miss control accepted an added generated name"
  fi
  while IFS='|' read -r probe expected; do
    got="$(grep -E "^dm3decls\|probe=${probe}\|" "$probe_out" | sed -n "s/^dm3decls|probe=${probe}|names=//p")"
    dm3_decl_set_eq "$got" "$expected" ||
      then_failed "DM3 structural no-new-surface Then: generated declaration-name set for $probe differs" \
        "got=[$got]" "expected=[$expected]"
  done <"$probe_decls_expected"

  # Runtime control probes on public gates, events, executors, HarnessClock and loopback handlers.
  timeout --kill-after=5 "$watchdog_seconds" env LD_LIBRARY_PATH="$lib_path" \
    "$tmp/dm3caller" runtime >"$runtime_out" 2>"$runtime_err"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "watchdog: the DM3 runtime caller did not finish within ${watchdog_seconds}s"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "the DM3 runtime caller exited $rc" \
      "stdout=[$(tail -n 10 "$runtime_out")]" "stderr=[$(tail -n 10 "$runtime_err")]"
  if grep -q '^dm3|case=fatal|' "$runtime_out"; then
    then_failed "DM3 runtime Then: the caller reported a fatal observation" \
      "record=[$(grep '^dm3|case=fatal|' "$runtime_out" | head -n 1)]"
  fi
  local expected_cases=(readySend readyRecv readyMutex readySem closedSend closedRecv \
    fallbackSend fallbackRecv fallbackMutex fallbackSem \
    markedSendReady markedSendFallback markedRecvReady markedRecvFallback \
    markedMutexReady markedMutexFallback markedSemReady markedSemFallback \
    timeoutSendReady timeoutMutexReady timeoutRecvDeadline timeoutSemDeadline \
    finReady finTypedFail parityCompiled parityReference)
  local runtime_lines_count
  runtime_lines_count=$(wc -l <"$runtime_out" | tr -d ' ')
  [ "$runtime_lines_count" -eq "${#expected_cases[@]}" ] ||
    then_failed "DM3 runtime Then: expected ${#expected_cases[@]} named records, got $runtime_lines_count" \
      "stdout=[$(head -n 30 "$runtime_out")]"
  local caseId
  for caseId in "${expected_cases[@]}"; do
    dm3_unique "$runtime_out" "$caseId" >/dev/null ||
      then_failed "DM3 runtime Then: expected exactly one required case record" "case=$caseId"
  done

  dm3_need "$runtime_out" readySend channel ok
  dm3_need "$runtime_out" readySend outcome sent
  dm3_need "$runtime_out" readySend after 1
  dm3_need "$runtime_out" readySend consumed value:7
  dm3_need "$runtime_out" readySend second empty
  dm3_need "$runtime_out" readyRecv channel ok
  dm3_need "$runtime_out" readyRecv outcome value:41
  dm3_need "$runtime_out" readyRecv after 1
  dm3_need "$runtime_out" readyRecv remaining empty
  dm3_need "$runtime_out" readyMutex channel ok
  dm3_need "$runtime_out" readyMutex outcome unit
  dm3_need "$runtime_out" readyMutex after 1
  dm3_need "$runtime_out" readyMutex locked yes
  dm3_need "$runtime_out" readySem channel ok
  dm3_need "$runtime_out" readySem outcome unit
  dm3_need "$runtime_out" readySem after 1
  dm3_need "$runtime_out" readySem consumed yes
  dm3_need "$runtime_out" closedSend channel ok
  dm3_need "$runtime_out" closedSend outcome closed
  dm3_need "$runtime_out" closedSend after 1
  dm3_need "$runtime_out" closedRecv channel ok
  dm3_need "$runtime_out" closedRecv outcome closed
  dm3_need "$runtime_out" closedRecv after 1
  dm3_need "$runtime_out" fallbackSend channel ok
  dm3_need "$runtime_out" fallbackSend outcome sent
  dm3_need "$runtime_out" fallbackSend after 1
  dm3_need "$runtime_out" fallbackSend release value:0
  dm3_need "$runtime_out" fallbackSend received value:7
  dm3_need "$runtime_out" fallbackRecv channel ok
  dm3_need "$runtime_out" fallbackRecv outcome value:99
  dm3_need "$runtime_out" fallbackRecv after 1
  dm3_need "$runtime_out" fallbackRecv release sent
  dm3_need "$runtime_out" fallbackRecv remaining empty
  dm3_need "$runtime_out" fallbackMutex channel ok
  dm3_need "$runtime_out" fallbackMutex outcome unit
  dm3_need "$runtime_out" fallbackMutex after 1
  dm3_need "$runtime_out" fallbackMutex held true
  dm3_need "$runtime_out" fallbackMutex locked yes
  dm3_need "$runtime_out" fallbackSem channel ok
  dm3_need "$runtime_out" fallbackSem outcome unit
  dm3_need "$runtime_out" fallbackSem after 1
  dm3_need "$runtime_out" fallbackSem consumed yes
  dm3_need "$runtime_out" markedSendReady channel ok
  dm3_need "$runtime_out" markedSendReady outcome sent
  dm3_need "$runtime_out" markedSendReady after 1
  dm3_need "$runtime_out" markedSendFallback channel ok
  dm3_need "$runtime_out" markedSendFallback outcome sent
  dm3_need "$runtime_out" markedSendFallback after 1
  dm3_need "$runtime_out" markedSendFallback received value:8
  dm3_need "$runtime_out" markedRecvReady channel ok
  dm3_need "$runtime_out" markedRecvReady outcome value:31
  dm3_need "$runtime_out" markedRecvReady after 1
  dm3_need "$runtime_out" markedRecvFallback channel ok
  dm3_need "$runtime_out" markedRecvFallback outcome value:32
  dm3_need "$runtime_out" markedRecvFallback after 1
  dm3_need "$runtime_out" markedRecvFallback remaining empty
  dm3_need "$runtime_out" markedMutexReady channel ok
  dm3_need "$runtime_out" markedMutexReady outcome unit
  dm3_need "$runtime_out" markedMutexReady after 1
  dm3_need "$runtime_out" markedMutexFallback channel ok
  dm3_need "$runtime_out" markedMutexFallback outcome unit
  dm3_need "$runtime_out" markedMutexFallback after 1
  dm3_need "$runtime_out" markedSemReady channel ok
  dm3_need "$runtime_out" markedSemReady outcome unit
  dm3_need "$runtime_out" markedSemReady after 1
  dm3_need "$runtime_out" markedSemFallback channel ok
  dm3_need "$runtime_out" markedSemFallback outcome unit
  dm3_need "$runtime_out" markedSemFallback after 1
  dm3_need "$runtime_out" timeoutSendReady channel ok
  dm3_need "$runtime_out" timeoutSendReady outcome some:sent
  dm3_need "$runtime_out" timeoutSendReady after 1
  dm3_need "$runtime_out" timeoutSendReady pending 0
  dm3_need "$runtime_out" timeoutSendReady queued value:7
  dm3_need "$runtime_out" timeoutMutexReady channel ok
  dm3_need "$runtime_out" timeoutMutexReady outcome some:unit
  dm3_need "$runtime_out" timeoutMutexReady after 1
  dm3_need "$runtime_out" timeoutMutexReady pending 0
  dm3_need "$runtime_out" timeoutMutexReady locked yes
  dm3_need "$runtime_out" timeoutRecvDeadline channel ok
  dm3_need "$runtime_out" timeoutRecvDeadline outcome none
  dm3_need "$runtime_out" timeoutRecvDeadline after 1
  dm3_need "$runtime_out" timeoutRecvDeadline pending 0
  dm3_need "$runtime_out" timeoutSemDeadline channel ok
  dm3_need "$runtime_out" timeoutSemDeadline outcome none
  dm3_need "$runtime_out" timeoutSemDeadline after 1
  dm3_need "$runtime_out" timeoutSemDeadline pending 0
  dm3_need "$runtime_out" finReady channel ok
  dm3_need "$runtime_out" finReady outcome sent
  dm3_need "$runtime_out" finReady fin 1
  dm3_need "$runtime_out" finReady after 1
  dm3_need "$runtime_out" finTypedFail channel typedError
  dm3_need "$runtime_out" finTypedFail kind userError
  dm3_need "$runtime_out" finTypedFail fin 1
  dm3_need "$runtime_out" finTypedFail after 1
  dm3_need "$runtime_out" parityCompiled channel ok
  dm3_need "$runtime_out" parityCompiled outcome sent,value:5
  dm3_need "$runtime_out" parityReference channel ok
  dm3_need "$runtime_out" parityReference outcome sent,value:5
  local parity_compiled parity_reference
  parity_compiled="$(dm3_val "$runtime_out" parityCompiled outcome)"
  parity_reference="$(dm3_val "$runtime_out" parityReference outcome)"
  [ "$parity_compiled" = "$parity_reference" ] ||
    then_failed "DM3 parity Then: compiled and reference round-trip outcomes differ" \
      "compiled=[$parity_compiled]" "reference=[$parity_reference]"

  # Operand-evaluated-once markers: every push/channel/mutex/semaphore/value operand exactly once per path.
  local marker_tags=(msend-ready:push msend-ready:chan msend-ready:value \
    msend-fb:push msend-fb:chan msend-fb:value \
    mrecv-ready:push mrecv-ready:chan mrecv-fb:push mrecv-fb:chan \
    mmutex-ready:push mmutex-ready:mutex mmutex-fb:push mmutex-fb:mutex \
    msem-ready:push msem-ready:sem msem-fb:push msem-fb:sem)
  local marker_count marker_line_count tag count
  marker_line_count=$(wc -l <"$runtime_err" | tr -d ' ')
  [ "$marker_line_count" -eq "${#marker_tags[@]}" ] ||
    then_failed "DM3 operand-once Then: expected ${#marker_tags[@]} operand marker lines, got $marker_line_count" \
      "stderr=[$(head -n 30 "$runtime_err")]"
  for tag in "${marker_tags[@]}"; do
    count=$(grep -Fxc "dm3mark|tag=$tag" "$runtime_err" || true)
    [ "$count" -eq 1 ] ||
      then_failed "DM3 operand-once Then: operand marker tag=$tag occurred $count times, expected 1" \
        "stderr=[$(head -n 30 "$runtime_err")]"
  done
  if grep -Ev '^dm3mark\|tag=' "$runtime_err" >/dev/null 2>&1; then
    then_failed "DM3 operand-once Then: unexpected non-marker stderr output" \
      "stderr=[$(head -n 10 "$runtime_err")]"
  fi

  # Pinned-body ready, fallback and stop probes on the same-host loopback handler.
  dm3_run_pinned pinned-ready
  dm3_run_pinned pinned-fallback
  dm3_run_pinned pinned-stop
  local out
  out="$tmp/pinned-ready.out"
  if grep -Eq '^dm3\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM3 pinned-ready Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm3\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  local h tid rc_count
  h="$(dm3_nat_field "$out" pinnedReady handlerTid)"
  tid="$(dm3_val "$out" pinnedReady resumeTid)"
  [ "$tid" = "$h" ] ||
    then_failed "DM3 pinnedReady Then: the ready continuation did not run on the owner-lane thread" \
      "resumeTid=$tid, handlerTid=$h"
  dm3_need "$out" pinnedReady resumeCount 4
  dm3_need "$out" pinnedReady after 4
  dm3_need "$out" pinnedReady sendChannel ok
  dm3_need "$out" pinnedReady sendOutcome sent
  dm3_need "$out" pinnedReady sendError none
  dm3_need "$out" pinnedReady recvChannel ok
  dm3_need "$out" pinnedReady recvOutcome value:21
  dm3_need "$out" pinnedReady recvError none
  dm3_need "$out" pinnedReady mutexChannel ok
  dm3_need "$out" pinnedReady mutexOutcome unit
  dm3_need "$out" pinnedReady mutexError none
  dm3_need "$out" pinnedReady semChannel ok
  dm3_need "$out" pinnedReady semOutcome unit
  dm3_need "$out" pinnedReady semError none
  dm3_need "$out" pinnedReady locked yes
  dm3_need "$out" pinnedReady consumed yes
  local tids_list t_tid
  tids_list="$(dm3_val "$out" pinnedReady resumeTids)"
  IFS=',' read -r -a tids_list <<<"$tids_list"
  [ "${#tids_list[@]}" -eq 4 ] ||
    then_failed "DM3 pinnedReady Then: expected four continuation thread ids, got ${#tids_list[@]}"
  for t_tid in "${tids_list[@]}"; do
    [ "$t_tid" = "$h" ] ||
      then_failed "DM3 pinnedReady Then: a ready continuation did not run on the owner-lane thread" \
        "resumeTid=$t_tid, handlerTid=$h"
  done

  out="$tmp/pinned-fallback.out"
  if grep -Eq '^dm3\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM3 pinned-fallback Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm3\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  h="$(dm3_nat_field "$out" pinnedFallback handlerTid)"
  local rel_tid res_tid
  rel_tid="$(dm3_nat_field "$out" pinnedFallback releaseTid)"
  res_tid="$(dm3_val "$out" pinnedFallback resumeTid)"
  [ "$res_tid" = "$h" ] ||
    then_failed "DM3 pinned-fallback Then: the fallback continuation did not resume on the owner-lane thread" \
      "resumeTid=$res_tid, handlerTid=$h"
  [ "$rel_tid" != "$h" ] ||
    then_failed "DM3 pinned-fallback Then: the releasing carrier thread was the owner lane" \
      "releaseTid=$rel_tid, handlerTid=$h"
  dm3_need "$out" pinnedFallback resumeCount 1
  dm3_need "$out" pinnedFallback after 1
  dm3_need "$out" pinnedFallback release value:6
  dm3_need "$out" pinnedFallback sendChannel ok
  dm3_need "$out" pinnedFallback sendOutcome sent
  dm3_need "$out" pinnedFallback sendError none
  dm3_need "$out" pinnedFallback received value:7

  out="$tmp/pinned-stop.out"
  if grep -Eq '^dm3\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM3 pinned-stop Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm3\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  dm3_nat_field "$out" pinnedStop handlerTid >/dev/null
  dm3_nat_field "$out" pinnedStop stopTid >/dev/null
  dm3_need "$out" pinnedStop abortKind userError
  dm3_need "$out" pinnedStop fin 1
  dm3_need "$out" pinnedStop after 0
  dm3_need "$out" pinnedStop aborts 1
  dm3_need "$out" pinnedStop dones 0
  dm3_need "$out" pinnedStop fails 0

  # Structural direct-lowering assertions (the red at the pre-fast-path lowering).
  local struct_lines
  struct_lines=$(grep -c '^dm3struct|' "$probe_out" || true)
  [ "$struct_lines" -eq 18 ] ||
    then_failed "DM3 structural Then: expected 18 probe structural records, got $struct_lines"
  dm3_check_probe dmSend LeanIn.Task.Sync.Channel.trySend LeanIn.Task.Sync.Channel.send machine 0
  dm3_check_probe dmRecv LeanIn.Task.Sync.Channel.tryRecv LeanIn.Task.Sync.Channel.recv machine 0
  dm3_check_probe dmMutex LeanIn.Task.Sync.Mutex.tryLock LeanIn.Task.Sync.Mutex.lock machine 0
  dm3_check_probe dmSem LeanIn.Task.Sync.Semaphore.tryAcquire LeanIn.Task.Sync.Semaphore.acquire machine 0
  dm3_check_probe dmSendPinned LeanIn.Task.Sync.Channel.trySend LeanIn.Task.Sync.Channel.send pinned 0
  dm3_check_probe dmRecvPinned LeanIn.Task.Sync.Channel.tryRecv LeanIn.Task.Sync.Channel.recv pinned 0
  dm3_check_probe dmMutexPinned LeanIn.Task.Sync.Mutex.tryLock LeanIn.Task.Sync.Mutex.lock pinned 0
  dm3_check_probe dmSemPinned LeanIn.Task.Sync.Semaphore.tryAcquire LeanIn.Task.Sync.Semaphore.acquire pinned 0
  dm3_check_probe dmTimeoutSend LeanIn.Task.Sync.Channel.trySend LeanIn.Task.Sync.Channel.send machine 1
  dm3_check_probe dmTimeoutRecv LeanIn.Task.Sync.Channel.tryRecv LeanIn.Task.Sync.Channel.recv machine 1
  dm3_check_probe dmTimeoutMutex LeanIn.Task.Sync.Mutex.tryLock LeanIn.Task.Sync.Mutex.lock machine 1
  dm3_check_probe dmTimeoutSem LeanIn.Task.Sync.Semaphore.tryAcquire LeanIn.Task.Sync.Semaphore.acquire machine 1
  dm3_check_probe dmSendMarked LeanIn.Task.Sync.Channel.trySend LeanIn.Task.Sync.Channel.send machine 0
  dm3_check_probe dmRecvMarked LeanIn.Task.Sync.Channel.tryRecv LeanIn.Task.Sync.Channel.recv machine 0
  dm3_check_probe dmMutexMarked LeanIn.Task.Sync.Mutex.tryLock LeanIn.Task.Sync.Mutex.lock machine 0
  dm3_check_probe dmSemMarked LeanIn.Task.Sync.Semaphore.tryAcquire LeanIn.Task.Sync.Semaphore.acquire machine 0
  dm3_check_probe dmFinSend LeanIn.Task.Sync.Channel.trySend LeanIn.Task.Sync.Channel.send machine 0
  dm3_check_probe dmFinPinnedParked LeanIn.Task.Sync.Channel.trySend LeanIn.Task.Sync.Channel.send pinned 0
}

case "$selector" in
  DM1) run_DM1; exit 0 ;;
  DM2) run_DM2; exit 0 ;;
  DM3) run_DM3; exit 0 ;;
esac

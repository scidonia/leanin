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
#
# DM1 drives the built perfDispatch executable and bench/dispatch.sh. DM2 reads the benchmark record,
# design chapter, PERFORMANCE section and campaign sidecar only; it builds nothing.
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
  DM1 | DM2) ;;
  *)
    printf 'usage: %s DM1|DM2\n' "$0" >&2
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

case "$selector" in
  DM1) run_DM1; exit 0 ;;
  DM2) run_DM2; exit 0 ;;
esac

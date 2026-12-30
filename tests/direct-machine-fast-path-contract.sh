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
#   nix develop -c bash tests/direct-machine-fast-path-contract.sh DM4
#   nix develop -c bash tests/direct-machine-fast-path-contract.sh DM5
#   nix develop -c bash tests/direct-machine-fast-path-contract.sh DM6
#
# DM1 drives the built perfDispatch executable and bench/dispatch.sh. DM2 reads the benchmark record,
# design chapter, PERFORMANCE section and campaign sidecar only; it builds nothing. DM3 elaborates a
# fixture-local probe module, inspects the generated step declarations and runs a fixture-local caller
# over public runtime operations. DM4 elaborates select probe machines, inspects the generated ready
# scan and wrapped fallback, and drives the temporary caller over public select, cell, timer and
# loopback-handler operations. DM5 elaborates spawn+join probe machines, inspects the collapsed direct
# lowering and its non-collapsed controls, checks ascription elaboration, and drives the temporary
# caller over public child, cell, gate, abort and loopback-handler operations. DM6 reads the design
# chapters, async guide, interface page, decision register, module docstring, contract notes and census
# pin as files only; it builds and runs nothing.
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
  DM1 | DM2 | DM3 | DM4 | DM5 | DM6) ;;
  *)
    printf 'usage: %s DM1|DM2|DM3|DM4|DM5|DM6\n' "$0" >&2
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

dm_struct_line() {
  local recprefix="$1" probe="$2" n
  n=$(grep -Ec "^${recprefix}\|probe=${probe}\|" "$tmp/lean.out" || true)
  [ "$n" -eq 1 ] || return 1
  grep -E "^${recprefix}\|probe=${probe}\|" "$tmp/lean.out" | head -n 1
}

dm3_struct_line() { dm_struct_line dm3struct "$1"; }

dm_struct_require() {
  local label="$1" recprefix="$2" probe="$3" key="$4" exp="$5" line val
  line="$(dm_struct_line "$recprefix" "$probe")" ||
    then_failed "$label structural Then: expected one structural record for $probe" "file=$tmp/lean.out"
  val="$(field "$line" "$key")" ||
    then_failed "$label $probe Then: structural record has no unique field $key" "record=[$line]"
  [ "$val" = "$exp" ] ||
    then_failed "$label $probe Then: structural $key=$val, expected $exp" "record=[$line]"
}

dm3_struct_require() { dm_struct_require DM3 dm3struct "$1" "$2" "$3"; }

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

dm_unique_prefix() {
  local file="$1" prefix="$2" caseId="$3" n
  n=$(grep -Ec "^${prefix}\|case=${caseId}\|" "$file" || true)
  [ "$n" -eq 1 ] || return 1
  grep -E "^${prefix}\|case=${caseId}\|" "$file" | head -n 1
}

dm_val_prefix() {
  local file="$1" prefix="$2" caseId="$3" key="$4" line
  line="$(dm_unique_prefix "$file" "$prefix" "$caseId")" || return 1
  field "$line" "$key"
}

dm_need_prefix() {
  local label="$1" file="$2" prefix="$3" caseId="$4" key="$5" exp="$6" line val
  line="$(dm_unique_prefix "$file" "$prefix" "$caseId")" ||
    then_failed "$label $caseId Then: expected exactly one named record" "file=$file"
  val="$(field "$line" "$key")" ||
    then_failed "$label $caseId Then: missing or duplicate field $key" "line=[$line]"
  [ "$val" = "$exp" ] ||
    then_failed "$label $caseId Then: $key=$val, expected $exp" "line=[$line]"
}

dm_nat_field_prefix() {
  local label="$1" file="$2" prefix="$3" caseId="$4" key="$5" val
  val="$(dm_val_prefix "$file" "$prefix" "$caseId" "$key")" ||
    then_failed "$label $caseId Then: missing field $key" "file=$file"
  case "$val" in
    '' | *[!0-9]*)
      then_failed "$label $caseId Then: $key is not a decimal thread id" "value=[$val]"
      ;;
  esac
  printf '%s' "$val"
}

dm3_unique() { dm_unique_prefix "$1" dm3 "$2"; }
dm3_val() { dm_val_prefix "$1" dm3 "$2" "$3"; }
dm3_need() { dm_need_prefix DM3 "$1" dm3 "$2" "$3" "$4"; }
dm3_nat_field() { dm_nat_field_prefix DM3 "$1" dm3 "$2" "$3"; }
dm4_unique() { dm_unique_prefix "$1" dm4 "$2"; }
dm4_val() { dm_val_prefix "$1" dm4 "$2" "$3"; }
dm4_need() { dm_need_prefix DM4 "$1" dm4 "$2" "$3" "$4"; }
dm4_nat_field() { dm_nat_field_prefix DM4 "$1" dm4 "$2" "$3"; }
dm5_unique() { dm_unique_prefix "$1" dm5 "$2"; }
dm5_val() { dm_val_prefix "$1" dm5 "$2" "$3"; }
dm5_need() { dm_need_prefix DM5 "$1" dm5 "$2" "$3" "$4"; }
dm5_nat_field() { dm_nat_field_prefix DM5 "$1" dm5 "$2" "$3"; }

dm_run_pinned_generic() {
  local label="$1" caller="$2" prefix="$3" sel="$4"
  local out="$tmp/$sel.out" err="$tmp/$sel.err" pid ready addr port i rc
  : >"$out"
  : >"$err"
  timeout --kill-after=5 "$watchdog_seconds" env LD_LIBRARY_PATH="$lib_path" \
    "$caller" "$sel" >"$out" 2>"$err" &
  pid=$!
  ready=0
  i=0
  while [ "$i" -lt 600 ]; do
    if grep -Eq "^${prefix}\|ready=127\.0\.0\.1:[0-9]+$" "$out" 2>/dev/null; then
      ready=1
      break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.02
    i=$((i + 1))
  done
  if [ "$ready" -ne 1 ]; then
    if grep -q "^${prefix}|case=fatal|" "$out" 2>/dev/null; then
      wait "$pid" || true
      then_failed "$label $sel Then: the pinned probe did not start" \
        "stdout=[$(tail -n 5 "$out")]" "stderr=[$(tail -n 5 "$err")]"
    fi
    wait "$pid" || true
    setup_error "$label $sel: the pinned probe did not publish its ready address" \
      "stdout=[$(tail -n 5 "$out")]" "stderr=[$(tail -n 5 "$err")]"
  fi
  addr="$(sed -n "s/^${prefix}|ready=//p" "$out" | head -n 1)"
  port="${addr##*:}"
  if ! timeout --kill-after=5 "$watchdog_seconds" python3 "$tmp/client.py" "$port" \
      >"$tmp/$sel-client.log" 2>&1; then
    wait "$pid" || true
    setup_error "$label $sel: the loopback peer did not run" "$(tail -n 10 "$tmp/$sel-client.log")"
  fi
  wait "$pid"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "watchdog: $label $sel did not finish within ${watchdog_seconds}s"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "$label $sel: the caller exited $rc" \
      "stdout=[$(tail -n 10 "$out")]" "stderr=[$(tail -n 10 "$err")]"
}

dm3_run_pinned() { dm_run_pinned_generic DM3 "$tmp/dm3caller" dm3 "$1"; }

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

namespace DM4

def offset4 (ms : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ms

private def bump4 (c : Std.Mutex Nat) : IO Unit :=
  c.atomically do modify (fun n => n + 1)

private def pushTid4 (tids : Std.Mutex (List Nat)) : IO Unit := do
  let t ← IO.getTID
  tids.atomically do modify (fun xs => t.toNat :: xs)

private def markNat4 (tag : String) (n : Nat) : Nat :=
  dbg_trace s!"dm4mark|tag={tag}"
  n

private structure PushBox4 where
  n : Nat
  push : LeanIn.Task.Item → BaseIO Unit

private def markPushBox4 (tag : String) (p : LeanIn.Task.Item → BaseIO Unit) : PushBox4 :=
  let n := markNat4 s!"{tag}" 0
  { n := n,
    push := if n == 0 then p else fun _ => pure () }

private def markArm4 (tag : String) (a : LeanIn.Runtime.SelectArm Nat) :
    LeanIn.Runtime.SelectArm Nat :=
  dbg_trace s!"dm4mark|tag={tag}"
  a

private def markArms4 (tag : String) (xs : List (LeanIn.Runtime.SelectArm Nat)) :
    List (LeanIn.Runtime.SelectArm Nat) :=
  dbg_trace s!"dm4mark|tag={tag}"
  xs

public async def dmSelList (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (c1 : LeanIn.Task.Join Nat) (c2 : LeanIn.Task.Join Nat) (c3 : LeanIn.Task.Join Nat)
    (armed : DM3.Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.awaitOp push
      (LeanIn.Runtime.select
        (LeanIn.Runtime.SelectArm.cell c1 (fun n => n * 10))
        [ LeanIn.Runtime.SelectArm.cell c2 (fun n => n * 100),
          LeanIn.Runtime.SelectArm.cell c3 (fun n => n * 1000) ]))
  bump4 after
  pushTid4 tids
  return r

public async def dmSelListRev (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (c1 : LeanIn.Task.Join Nat) (c2 : LeanIn.Task.Join Nat) (c3 : LeanIn.Task.Join Nat)
    (armed : DM3.Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.awaitOp push
      (LeanIn.Runtime.select
        (LeanIn.Runtime.SelectArm.cell c3 (fun n => n * 1000))
        [ LeanIn.Runtime.SelectArm.cell c2 (fun n => n * 100),
          LeanIn.Runtime.SelectArm.cell c1 (fun n => n * 10) ]))
  bump4 after
  pushTid4 tids
  return r

public async def dmSelTimerFirst (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (c1 : LeanIn.Task.Join Nat) (armed : DM3.Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.Machine.awaitOp push
      (LeanIn.Runtime.select
        (LeanIn.Runtime.SelectArm.timer clock (offset4 100000) 900)
        [ LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 1) ]))
  bump4 after
  pushTid4 tids
  return r

public async def dmSelPendingFirst (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (c1 : LeanIn.Task.Join Nat) (c2 : LeanIn.Task.Join Nat) (armed : DM3.Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.awaitOp push
      (LeanIn.Runtime.select
        (LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 10))
        [ LeanIn.Runtime.SelectArm.cell c2 (fun n => n + 20) ]))
  bump4 after
  pushTid4 tids
  return r

public async def dmSelNoReady (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (c1 : LeanIn.Task.Join Nat) (armed : DM3.Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.awaitOp push
      (LeanIn.Runtime.select
        (LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 10))
        [ LeanIn.Runtime.SelectArm.timer clock (offset4 5) 99 ]))
  bump4 after
  pushTid4 tids
  return r

public async def dmSelParam (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (arm : LeanIn.Runtime.SelectArm Nat) (arms : List (LeanIn.Runtime.SelectArm Nat))
    (armed : DM3.Event) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Runtime.select arm arms))
  bump4 after
  pushTid4 tids
  return r

public async def dmSelRaw (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (h0 : LeanIn.Runtime.RawCell Nat) (h1 : LeanIn.Runtime.RawCell Nat) : Nat × Nat := do
  let pair : Nat × Nat := await (LeanIn.Runtime.selectRaw h0 h1)
  return pair

public async def dmSelTimeout (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (hc : LeanIn.Runtime.HarnessClock) (clock : LeanIn.Runtime.Clock)
    (gate : LeanIn.Task.Join Unit)
    (arm : LeanIn.Runtime.SelectArm Nat) (arms : List (LeanIn.Runtime.SelectArm Nat))
    (pending : Std.Mutex Nat) (after : Std.Mutex Nat) : Option Nat := do
  (do
    let _ ← LeanIn.Task.Join.resolveFirst gate push ()
    pure ())
  let r : Option Nat :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset4 1000)
      (LeanIn.Async.awaitOp push (LeanIn.Runtime.select arm arms)))
  (do
    let p ← LeanIn.Runtime.HarnessClock.pending hc
    pending.atomically do set p)
  bump4 after
  return r

public async def dmSelMarked (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (arm : LeanIn.Runtime.SelectArm Nat) (arms : List (LeanIn.Runtime.SelectArm Nat))
    (armed : DM3.Event) (tag : String) (after : Std.Mutex Nat)
    (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.awaitOp ((markPushBox4 s!"{tag}:push" push).push)
      (LeanIn.Runtime.select (markArm4 s!"{tag}:arm" arm) (markArms4 s!"{tag}:arms" arms)))
  bump4 after
  pushTid4 tids
  return r

public async def dmSelPinned (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock)
    (c1 : LeanIn.Task.Join Nat) (c2 : LeanIn.Task.Join Nat) (armed : DM3.Event)
    (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  (do DM3.Event.signal armed)
  let r : Nat :=
    await (LeanIn.Async.awaitOp push
      (LeanIn.Runtime.select
        (LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 10))
        [ LeanIn.Runtime.SelectArm.cell c2 (fun n => n + 20),
          LeanIn.Runtime.SelectArm.timer clock (offset4 100000) 99 ]))
  bump4 after
  pushTid4 tids
  return r

end DM4

namespace DM5

private def bump5 (c : Std.Mutex Nat) : IO Unit :=
  c.atomically do modify (fun n => n + 1)

private def pushTid5 (tids : Std.Mutex (List Nat)) : IO Unit := do
  let t ← IO.getTID
  tids.atomically do modify (fun xs => t.toNat :: xs)

private def nextSeq5 (seq : Std.Mutex Nat) : IO Nat :=
  seq.atomically do
    let n ← get
    set (n + 1)
    return (n + 1)

private def errorText5 : IO.Error → String
  | .userError msg => msg
  | e => toString e

public async def dm5ValueChild (u : Unit) (x : Nat) (ran : Std.Mutex Nat)
    (ctids : Std.Mutex (List Nat)) : Nat := do
  bump5 ran
  pushTid5 ctids
  return x

public async def dm5FailChild (u : Unit) (msg : String) (ran : Std.Mutex Nat)
    (ctids : Std.Mutex (List Nat)) : Nat := do
  bump5 ran
  pushTid5 ctids
  throw (IO.userError msg)

public async def dm5SendChild (c : LeanIn.Async.Op.Interface) (x : Nat)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) : Nat := do
  bump5 ran
  pushTid5 ctids
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c "dm5-child".toUTF8)
  match r with
  | .ok () => return x
  | .error e => throw e

public async def dm5SendFailChild (c : LeanIn.Async.Op.Interface) (msg : String)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) : Nat := do
  bump5 ran
  pushTid5 ctids
  let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c "dm5-child".toUTF8)
  match r with
  | .ok () => throw (IO.userError msg)
  | .error e => throw e

public async def dm5GateChild (u : Unit) (x : Nat) (gate : DM3.Gate)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) : Nat := do
  bump5 ran
  pushTid5 ctids
  (do
    let _ ← DM3.Gate.wait gate
    pure ())
  pushTid5 ctids
  return x

public async def dm5Plain (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    Except IO.Error Nat := do
  pushTid5 tids
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  pushTid5 tids
  return r

public async def dm5Ascribed (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    Except IO.Error Nat := do
  pushTid5 tids
  let cell : LeanIn.Runtime.RawCell (Except IO.Error Nat) :=
    await (dm5ValueChild.spawn push () x ran ctids)
  let r : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  pushTid5 tids
  return r

public async def dm5Discard (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) : Nat := do
  pushTid5 tids
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  pushTid5 tids
  return 5

private async def dm5CallbackHost (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (x : Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    Except IO.Error Nat := do
  pushTid5 tids
  callback work : Except IO.Error Nat := do
    let cell := await (dm5ValueChild.spawn push () x ran ctids)
    let r := await (LeanIn.Runtime.RawCell.await cell)
    return r
  let r : Except IO.Error Nat := await (callback work)
  bump5 after
  pushTid5 tids
  return r

public async def dm5Final (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (fin : Std.Mutex Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    Except IO.Error Nat := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  pushTid5 tids
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  pushTid5 tids
  return r

public async def dm5ChildErr (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (msg : String) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Except IO.Error Nat := do
  let cell := await (dm5FailChild.spawn push () msg ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  return r

public async def dm5TryChildErr (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (msg : String) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (handlers : Std.Mutex Nat) :
    Except IO.Error Nat := do
  try
    let cell := await (dm5FailChild.spawn push () msg ran ctids)
    let r := await (LeanIn.Runtime.RawCell.await cell)
    bump5 after
    return r
  catch e =>
    bump5 handlers
    return .error e

public async def dm5RethrowChildErr (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (msg : String) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (handlers : Std.Mutex Nat)
    (caught : Std.Mutex (List String)) : Nat := do
  try
    let cell := await (dm5FailChild.spawn push () msg ran ctids)
    let r : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
    match r with
    | .ok v => return v
    | .error e => throw e
  catch e =>
    bump5 handlers
    caught.atomically do modify (fun xs => errorText5 e :: xs)
    return 42

public async def dm5OpFailParent (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (iface : LeanIn.Async.Op.Interface) (msg : String)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Except IO.Error Nat := do
  let cell := await (dm5SendFailChild.spawn push iface msg ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  return r

public async def dm5AbortParent (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (iface : LeanIn.Async.Op.Interface) (x : Nat)
    (fin : Std.Mutex Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Except IO.Error Nat := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  let cell := await (dm5SendChild.spawn push iface x ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  return r

public async def dm5FinalChildErr (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (msg : String) (fin : Std.Mutex Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Except IO.Error Nat := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  let cell := await (dm5FailChild.spawn push () msg ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  return r

public async def dm5FinalParentFail (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (x : Nat) (fin : Std.Mutex Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Except IO.Error Nat := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  match r with
  | .ok _ => throw (IO.userError "dm5-parent-fail")
  | .error e => throw e

public async def dm5Escape (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) :
    Nat × LeanIn.Runtime.RawCell (Except IO.Error Nat) := do
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  let r : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  match r with
  | .ok v => return (v, cell)
  | .error e => throw e

public async def dm5TwoJoins (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) :
    Except IO.Error Nat × Except IO.Error Nat := do
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  let a : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  let b : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  return (a, b)

public async def dm5NonAdjacent (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (iface : LeanIn.Async.Op.Interface) (x : Nat) (nearJoin : DM3.Event)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Except IO.Error Nat := do
  let cell := await (dm5SendChild.spawn push iface x ran ctids)
  (do DM3.Event.signal nearJoin)
  (do IO.eprintln "dm5mark|tag=nonadj")
  let r : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  return r

public async def dm5Unbound (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Nat := do
  await (dm5ValueChild.spawn push () x ran ctids)
  bump5 after
  return 7

public async def dm5MentionAscent (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (x : Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) : Except IO.Error Nat := do
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  let r : (let cell := Nat; Except IO.Error Nat) :=
    await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  return r

public async def dm5PassedCell (u : Unit)
    (h : LeanIn.Runtime.RawCell (Except IO.Error Nat))
    (after : Std.Mutex Nat) : Except IO.Error Nat := do
  let r : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await h)
  bump5 after
  return r

public async def dm5ExplicitAwait (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (x : Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) : Nat := do
  let v : Nat := await (dm5ValueChild.spawnAwait push () x ran ctids)
  return v

public async def dm5Pinned (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (fin : Std.Mutex Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    Except IO.Error Nat := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  pushTid5 tids
  let cell := await (dm5ValueChild.spawn push () x ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  pushTid5 tids
  return r

public async def dm5PinnedFail (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (msg : String)
    (fin : Std.Mutex Nat) (ran : Std.Mutex Nat) (ctids : Std.Mutex (List Nat)) (after : Std.Mutex Nat) (tids : Std.Mutex (List Nat)) :
    Except IO.Error Nat := do
  finally do
    (do fin.atomically do modify (fun n => n + 1))
    return ()
  pushTid5 tids
  let cell := await (dm5FailChild.spawn push () msg ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  bump5 after
  pushTid5 tids
  return r

public async def dm5PinnedStop (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (x : Nat)
    (childGate : DM3.Gate) (nearCollapsed : DM3.Event)
    (scope : LeanIn.Runtime.Scope) (lateFlag : Std.Mutex Bool)
    (ran : Std.Mutex Nat) (after : Std.Mutex Nat) (cleanupRun : Std.Mutex Nat) (lateCall : Std.Mutex Nat)
    (ctids : Std.Mutex (List Nat)) (tids : Std.Mutex (List Nat)) (cleanupTids : Std.Mutex (List Nat))
    (seq : Std.Mutex Nat) (cleanupSeq : Std.Mutex Nat) : Except IO.Error Nat := do
  (do
    LeanIn.Runtime.Scope.onExit scope (do
      pushTid5 cleanupTids
      bump5 cleanupRun
      let s ← nextSeq5 seq
      cleanupSeq.atomically do set s)
    DM3.Event.signal nearCollapsed)
  let cell := await (dm5GateChild.spawn push () x childGate ran ctids)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  (do
    let late ← lateFlag.atomically do pure (← get)
    if late then bump5 lateCall
    bump5 after
    pushTid5 tids)
  return r

end DM5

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

namespace DM4Report

open Lean

meta partial def findDeadlineStart (e : Expr) : Option Expr :=
  match e with
  | .app .. =>
    let fn := e.getAppFn
    let args := e.getAppArgs
    match fn with
    | .const c _ =>
      if c == `LeanIn.Runtime.deadlineCell then
        args.toList.getLast?
      else
        match args.toList.findSome? (fun a => findDeadlineStart a) with
        | some r => some r
        | none => findDeadlineStart fn
    | _ =>
      match args.toList.findSome? (fun a => findDeadlineStart a) with
      | some r => some r
      | none => findDeadlineStart fn
  | .lam _ t b _ =>
    match findDeadlineStart t with
    | some r => some r
    | none => findDeadlineStart b
  | .forallE _ t b _ =>
    match findDeadlineStart t with
    | some r => some r
    | none => findDeadlineStart b
  | .letE _ t v b _ =>
    match findDeadlineStart t with
    | some r => some r
    | none =>
      match findDeadlineStart v with
      | some r => some r
      | none => findDeadlineStart b
  | .mdata _ b => findDeadlineStart b
  | .proj _ _ b => findDeadlineStart b
  | _ => none

meta partial def leakCount (e : Expr) (forbidden : List Name) : Nat :=
  match e with
  | .const c _ => if forbidden.contains c then 1 else 0
  | .app .. =>
    let fn := e.getAppFn
    let args := e.getAppArgs
    let recurseArgs := (args.toList.map (fun a => leakCount a forbidden)).foldl (· + ·) 0
    match fn with
    | .const c _ =>
      if c == `LeanIn.Async.Machine.awaitOp then
        if args.any (fun a => DM3Report.argHead? a == some `LeanIn.Runtime.select) then
          0
        else
          1 + recurseArgs
      else if c == `LeanIn.Runtime.PinnedConnRoute.awaitOp then
        let hasWrapper := args.any (fun a => DM3Report.argHead? a == some `LeanIn.Runtime.select)
        let hasRoute := args.any (fun a => DM3Report.argHead? a == some `LeanIn.Runtime.PinnedConn.route)
        if hasWrapper && hasRoute then
          0
        else
          1 + recurseArgs
      else
        (if forbidden.contains c then 1 else 0) + recurseArgs
    | _ => leakCount fn forbidden + recurseArgs
  | .lam _ t b _ => leakCount t forbidden + leakCount b forbidden
  | .forallE _ t b _ => leakCount t forbidden + leakCount b forbidden
  | .letE _ t v b _ => leakCount t forbidden + leakCount v forbidden + leakCount b forbidden
  | .mdata _ b => leakCount b forbidden
  | .proj _ _ b => leakCount b forbidden
  | _ => 0

end DM4Report

open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← getEnv
  let specs : List (String × Name) := [
    ("dmSelList", `DM4.dmSelList.step),
    ("dmSelListRev", `DM4.dmSelListRev.step),
    ("dmSelTimerFirst", `DM4.dmSelTimerFirst.step),
    ("dmSelPendingFirst", `DM4.dmSelPendingFirst.step),
    ("dmSelNoReady", `DM4.dmSelNoReady.step),
    ("dmSelParam", `DM4.dmSelParam.step),
    ("dmSelRaw", `DM4.dmSelRaw.step),
    ("dmSelTimeout", `DM4.dmSelTimeout.step),
    ("dmSelMarked", `DM4.dmSelMarked.step),
    ("dmSelPinned", `DM4.dmSelPinned.step)
  ]
  let forbidden : List Name := [
    `LeanIn.Task.Cancel.new,
    `LeanIn.Task.Join.onReady,
    `LeanIn.Task.Join.resolve,
    `LeanIn.Task.Join.resolveFirst?,
    `LeanIn.Runtime.RawCell.new,
    `LeanIn.Task.Ctx,
    `LeanIn.Runtime.PinnedConn.route,
    `LeanIn.Runtime.PinnedConnRoute.onStopItem,
    `LeanIn.Runtime.PinnedConnRoute.commitStop,
    `LeanIn.Runtime.PinnedConnRoute.commitStopOwner,
    `LeanIn.Runtime.PinnedConnRoute.cancelStop,
    `LeanIn.Runtime.PinnedConnRoute.admissionPush,
    `LeanIn.Runtime.PinnedConnRoute.pinnedPush,
    `LeanIn.Runtime.PinnedConnRoute.newOpCtx,
    `LeanIn.Runtime.PinnedConnRoute.opCtx,
    `LeanIn.Runtime.PinnedConnRoute.awaitOp,
    `LeanIn.Runtime.PinnedConnRoute.commitStart,
    `LeanIn.Runtime.PinnedConnRoute.commitStart2,
    `LeanIn.Async.Machine.awaitOp,
    `LeanIn.Async.awaitOp,
    `LeanIn.Runtime.timerRaw,
    `LeanIn.Runtime.Clock.schedule,
    `LeanIn.Runtime.Clock.scheduleCancel,
    `LeanIn.Runtime.Clock.scheduleId,
    `LeanIn.Runtime.Clock.scheduleWheel,
    `LeanIn.Runtime.Clock.now
  ]
  for (probe, stepName) in specs do
    let some ci := env.constants.find? stepName
      | throwError "missing DM4 probe step {stepName}"
    let val ← match ci with
      | .defnInfo v => pure v.value
      | _ => throwError "not defn {stepName}"
    let counts := DM3Report.constCounts val {}
    let joinCount := (counts.find? `LeanIn.Task.Join.value?).getD 0
    let wrapperCount := (counts.find? `LeanIn.Runtime.select).getD 0
    let selectRawCount := (counts.find? `LeanIn.Runtime.selectRaw).getD 0
    let cellCtors := (counts.find? `LeanIn.Runtime.SelectArm.cell).getD 0
    let timerCtors := (counts.find? `LeanIn.Runtime.SelectArm.timer).getD 0
    let deadlineCount := (counts.find? `LeanIn.Runtime.deadlineCell).getD 0
    let (machineFb, pinnedFb) := DM3Report.fallbackScan val `LeanIn.Runtime.select (0, 0)
    let via :=
      if machineFb > 0 && pinnedFb > 0 then "both"
      else if machineFb > 0 then "machine"
      else if pinnedFb > 0 then "pinned"
      else "none"
    let fbCount := machineFb + pinnedFb
    let leak := DM4Report.leakCount val forbidden
    let start? := DM4Report.findDeadlineStart val
    let (startJoin, startVia, startFb) :=
      match start? with
      | none => (0, "none", 0)
      | some s =>
        let sc := DM3Report.constCounts s {}
        let sj := (sc.find? `LeanIn.Task.Join.value?).getD 0
        let (sm, sp) := DM3Report.fallbackScan s `LeanIn.Runtime.select (0, 0)
        let sv :=
          if sm > 0 && sp > 0 then "both"
          else if sm > 0 then "machine"
          else if sp > 0 then "pinned"
          else "none"
        (sj, sv, sm + sp)
    logInfo m!"dm4struct|probe={probe}|joinValueCount={joinCount}|wrapperCount={wrapperCount}|wrapper=LeanIn.Runtime.select|fallbackVia={via}|fallbackCount={fbCount}|deadlineCell={deadlineCount}|readyLeak={leak}|selectRawCount={selectRawCount}|cellCtors={cellCtors}|timerCtors={timerCtors}|startScanCount={startJoin}|startFallbackVia={startVia}|startFallbackCount={startFb}"
  let machineEntries : List (String × Name) := [
    ("dmSelList", `DM4.dmSelList),
    ("dmSelListRev", `DM4.dmSelListRev),
    ("dmSelTimerFirst", `DM4.dmSelTimerFirst),
    ("dmSelPendingFirst", `DM4.dmSelPendingFirst),
    ("dmSelNoReady", `DM4.dmSelNoReady),
    ("dmSelParam", `DM4.dmSelParam),
    ("dmSelRaw", `DM4.dmSelRaw),
    ("dmSelTimeout", `DM4.dmSelTimeout),
    ("dmSelMarked", `DM4.dmSelMarked),
    ("dmSelPinned", `DM4.dmSelPinned)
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
    logInfo m!"dm4decls|probe={probe}|names={String.intercalate "," sorted}"

namespace DM5Report

open Lean

meta def stripPrivateName (s : String) : String :=
  match s.splitOn "." with
  | "_private" :: _mod :: _idx :: rest => String.intercalate "." rest
  | _ => s

meta def findConstantNamed (env : Environment) (full : String) : Option ConstantInfo :=
  env.constants.toList.findSome? fun (cn, ci) =>
    if stripPrivateName cn.toString == full then some ci else none

meta def declNames (env : Environment) (probeFull : String) : List String :=
  let names := env.constants.toList.foldl (fun acc (cn, _) =>
    let s := stripPrivateName cn.toString
    if s == probeFull || s.startsWith (probeFull ++ ".") then
      let rel := if s == probeFull then "entry" else (s.drop (probeFull.length + 1)).toString
      let parts := rel.splitOn "."
      let aux := parts.any fun p => p.startsWith "match_" || p.startsWith "_proof_"
      if rel != "St" && !rel.startsWith "St." &&
         rel != "finally.St" && !rel.startsWith "finally.St." && !aux then
        rel :: acc
      else acc
    else acc) []
  names.mergeSort (· < ·)

meta partial def listGet? {α : Type} (xs : List α) (i : Nat) : Option α :=
  match xs, i with
  | [], _ => none
  | x :: _, 0 => some x
  | _ :: rest, n + 1 => listGet? rest n

meta partial def suffixCount (e : Expr) (suffix : String) : Nat :=
  match e with
  | .const c _ => if c.toString.endsWith suffix then 1 else 0
  | .app f a => suffixCount f suffix + suffixCount a suffix
  | .lam _ t b _ => suffixCount t suffix + suffixCount b suffix
  | .forallE _ t b _ => suffixCount t suffix + suffixCount b suffix
  | .letE _ t v b _ => suffixCount t suffix + suffixCount v suffix + suffixCount b suffix
  | .mdata _ b => suffixCount b suffix
  | .proj _ _ b => suffixCount b suffix
  | _ => 0

meta partial def collectCalls (stack : List Name) (e : Expr) :
    List (Name × List Expr × List Name) :=
  match e with
  | .app .. =>
    let fn := e.getAppFn
    let args := e.getAppArgs.toList
    let here := match fn with
      | .const c _ =>
        let s := c.toString
        if s.endsWith ".spawnAwaitWithAbort" || s.endsWith ".spawnWithAbort" ||
           c == `LeanIn.Runtime.PinnedConnRoute.commitStart2 then
          [(c, args, stack)]
        else []
      | _ => []
    let children := args.flatMap (fun a => collectCalls stack a) ++ collectCalls stack fn
    here ++ children
  | .lam n t b _ => collectCalls stack t ++ collectCalls (n :: stack) b
  | .forallE n t b _ => collectCalls stack t ++ collectCalls (n :: stack) b
  | .letE n t v b _ =>
    collectCalls stack t ++ collectCalls stack v ++ collectCalls (n :: stack) b
  | .mdata _ b => collectCalls stack b
  | .proj _ _ b => collectCalls stack b
  | _ => []

meta def argBinderName? (stack : List Name) (a : Expr) : Option Name :=
  match a with
  | .bvar i => listGet? stack i
  | _ => none

meta def hasConstHead (n : Name) (a : Expr) : Bool :=
  match a.getAppFn with
  | .const c _ => c == n
  | _ => false

meta def completionArg? (args : List Expr) : Option Expr :=
  args.find? fun a => hasConstHead `LeanIn.Async.CompletionOf.mk a

meta def exactCount (e : Expr) (n : Name) : Nat :=
  ((DM3Report.constCounts e {}).find? n).getD 0

meta def stepValue? (env : Environment) (full : String) : Option Expr :=
  let valueOf (ci : ConstantInfo) : Option Expr :=
    match ci with
    | .defnInfo d => some d.value
    | _ => none
  match findConstantNamed env (full ++ ".step._unsafe_rec") with
  | some ci => valueOf ci
  | none =>
    match findConstantNamed env (full ++ ".step") with
    | some ci => valueOf ci
    | none => none

end DM5Report

open Lean Elab Command in
#eval show CommandElabM Unit from do
  let env ← getEnv
  let probes : List String := [
    "dm5ValueChild", "dm5FailChild", "dm5SendChild", "dm5SendFailChild", "dm5GateChild",
    "dm5Plain", "dm5Ascribed", "dm5Discard", "dm5CallbackHost", "dm5Final",
    "dm5ChildErr", "dm5TryChildErr", "dm5RethrowChildErr", "dm5OpFailParent",
    "dm5AbortParent", "dm5FinalChildErr", "dm5FinalParentFail", "dm5Escape",
    "dm5TwoJoins", "dm5NonAdjacent", "dm5Unbound", "dm5MentionAscent",
    "dm5PassedCell", "dm5ExplicitAwait", "dm5Pinned", "dm5PinnedFail", "dm5PinnedStop"
  ]
  for probe in probes do
    let full := "DM5." ++ probe
    let some val := DM5Report.stepValue? env full
      | throwError "missing DM5 probe step for {full}"
    let counts := DM3Report.constCounts val {}
    let exact := fun (n : Name) => (counts.find? n).getD 0
    let sa := DM5Report.suffixCount val ".spawnAwaitWithAbort"
    let sw := DM5Report.suffixCount val ".spawnWithAbort"
    let rawAwait := exact `LeanIn.Runtime.RawCell.await
    let rawResolve := exact `LeanIn.Runtime.RawCell.resolve
    let rawType := exact `LeanIn.Runtime.RawCell
    let commitStart2 := exact `LeanIn.Runtime.PinnedConnRoute.commitStart2
    let route := exact `LeanIn.Runtime.PinnedConn.route
    let unscoped := exact `LeanIn.Async.AbortDestination.unscoped
    let calls := DM5Report.collectCalls [] val
    let saCalls := calls.filter fun (fn, _, _) => fn.toString.endsWith ".spawnAwaitWithAbort"
    let swCalls := calls.filter fun (fn, _, _) => fn.toString.endsWith ".spawnWithAbort"
    let rawNewInSpawn := swCalls.foldl (fun (acc : Nat) (fn, _, _) =>
      match env.constants.find? fn with
      | some (.defnInfo d) => acc + DM5Report.exactCount d.value `LeanIn.Runtime.RawCell.new
      | _ => acc) (0 : Nat)
    let rawNew := exact `LeanIn.Runtime.RawCell.new + rawNewInSpawn
    let csCalls := calls.filter fun (fn, _, _) =>
      fn == `LeanIn.Runtime.PinnedConnRoute.commitStart2
    let saAbortOk := (saCalls.filter fun (_, args, stack) =>
      match args.getLast? with
      | some a => DM5Report.argBinderName? stack a == some `__asyncAbort
      | none => false).length
    let swAbortOk := (swCalls.filter fun (_, args, stack) =>
      match args.getLast? with
      | some a => DM5Report.argBinderName? stack a == some `__asyncAbort
      | none => false).length
    let mapOk : Nat := saCalls.foldl (fun (acc : Nat) (_, args, _) =>
      match DM5Report.completionArg? args with
      | some comp => acc + DM5Report.exactCount comp `Except.ok
      | none => acc) (0 : Nat)
    let mapErr : Nat := saCalls.foldl (fun (acc : Nat) (_, args, _) =>
      match DM5Report.completionArg? args with
      | some comp => acc + DM5Report.exactCount comp `Except.error
      | none => acc) (0 : Nat)
    let commitRouteStart := (csCalls.filter fun (_, args, _) =>
      let hasRoute := args.any fun a => DM5Report.hasConstHead `LeanIn.Runtime.PinnedConn.route a
      let hasStart := args.any fun a =>
        match a with
        | .lam _ _ b _ => DM5Report.suffixCount b ".spawnAwaitWithAbort" > 0
        | _ => false
      hasRoute && hasStart).length
    let stRaw : Nat := env.constants.toList.foldl (fun (acc : Nat) (cn, ci) =>
      let s := DM5Report.stripPrivateName cn.toString
      if s.startsWith (full ++ ".St.") then
        match ci with
        | .ctorInfo c => acc + DM5Report.exactCount c.type `LeanIn.Runtime.RawCell
        | _ => acc
      else acc) (0 : Nat)
    logInfo m!"dm5struct|probe={probe}|spawnAwait={sa}|spawnWithAbort={sw}|rawNew={rawNew}|rawAwait={rawAwait}|rawResolve={rawResolve}|rawType={rawType}|stRawCell={stRaw}|commitStart2={commitStart2}|route={route}|commitRouteStart={commitRouteStart}|unscoped={unscoped}|abortOk={saAbortOk}|spawnAbortOk={swAbortOk}|mapOk={mapOk}|mapErr={mapErr}"
  for probe in probes do
    let names := DM5Report.declNames env ("DM5." ++ probe)
    logInfo m!"dm5decls|probe={probe}|names={String.intercalate "," names}"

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

public def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

public def tidNow : IO Nat := do return (← IO.getTID).toNat

public def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _ => toString e

public def readNat (c : Std.Mutex Nat) : IO Nat := c.atomically do pure (← get)

public def readTids (c : Std.Mutex (List Nat)) : IO (List Nat) := c.atomically do pure (← get)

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

public def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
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

public def ownerTry {α : Type} (pc : Runtime.PinnedConn) (act : IO α) :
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

public def runOnRoute {α : Type} (pc : Runtime.PinnedConn)
    (body : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error α) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle
    (do
      let r ← (Runtime.PinnedConn.route pc).run body
      pure (.ok r))
    (fun err => pure (.error err))

public def recordPlace {α : Type} (rec : Rec) (label : String) (fmt : α → String)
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

public def startPinnedRoute (e : Sched.Executor LeanIn.Task.Item 256) (carriers : Nat)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) (routePrefix : String) :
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
      | .error err => say s!"{routePrefix}|case=routeError|errorKind={errorKind err}") _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError s!"{routePrefix}: route published no address")
  say s!"{routePrefix}|ready={addr}"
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
  let server ← startPinnedRoute e 2 handler "dm3"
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
  let server ← startPinnedRoute e 2 handler "dm3"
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
  let server ← startPinnedRoute e 2 handler "dm3"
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

namespace DM4

private def say4 (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tid4 : IO Nat := do return (← IO.getTID).toNat

private def readNat4 (c : Std.Mutex Nat) : IO Nat := c.atomically do pure (← get)

private def readTids4 (c : Std.Mutex (List Nat)) : IO (List Nat) := c.atomically do pure (← get)

private def firstTid4 (tids : List Nat) : String :=
  match tids.reverse with
  | [] => "none"
  | x :: _ => toString x

private def formatTids4 (tids : List Nat) : String :=
  match tids.reverse with
  | [] => "none"
  | xs => String.intercalate "," (xs.map toString)

private def optNat4 : Option Nat → String
  | some n => s!"some:{n}"
  | none => "none"

private def boolText4 (b : Bool) : String := if b then "yes" else "no"

private def errorKind4 : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def awaitJoin4 {α : Type} (cell : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
    match ← LeanIn.Task.Join.value? cell with
    | some v => k v ctx
    | none => LeanIn.Task.Join.onReady cell ctx k⟩


private def runReady4 : IO Unit := do
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let c1 ← LeanIn.Task.Join.resolved (α := Nat) 1
    let c2 ← LeanIn.Task.Join.resolved (α := Nat) 2
    let c3 ← LeanIn.Task.Join.resolved (α := Nat) 3
    let armed ← DM3.Event.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let invoke ← tid4
    let out ← Runtime.run e (dmSelList () push c1 c2 c3 armed after tids)
    match out with
    | .ok r =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let w2 ← LeanIn.Task.Join.waiterCount c2
      let w3 ← LeanIn.Task.Join.waiterCount c3
      let v1 ← LeanIn.Task.Join.value? c1
      let v2 ← LeanIn.Task.Join.value? c2
      let v3 ← LeanIn.Task.Join.value? c3
      let tm := boolText4 (firstTid4 ts == toString invoke)
      say4 s!"dm4|case=selListOrder|channel=ok|outcome={r}|after={a}|count={ts.length}|tidMatch={tm}|waiter1={w1}|waiter2={w2}|waiter3={w3}|value1={optNat4 v1}|value2={optNat4 v2}|value3={optNat4 v3}"
    | .error err => say4 s!"dm4|case=selListOrder|channel=error|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let c1 ← LeanIn.Task.Join.resolved (α := Nat) 1
    let c2 ← LeanIn.Task.Join.resolved (α := Nat) 2
    let c3 ← LeanIn.Task.Join.resolved (α := Nat) 3
    let armed ← DM3.Event.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let invoke ← tid4
    let out ← Runtime.run e (dmSelListRev () push c1 c2 c3 armed after tids)
    match out with
    | .ok r =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let w2 ← LeanIn.Task.Join.waiterCount c2
      let w3 ← LeanIn.Task.Join.waiterCount c3
      let v1 ← LeanIn.Task.Join.value? c1
      let v2 ← LeanIn.Task.Join.value? c2
      let v3 ← LeanIn.Task.Join.value? c3
      let tm := boolText4 (firstTid4 ts == toString invoke)
      say4 s!"dm4|case=selListRevOrder|channel=ok|outcome={r}|after={a}|count={ts.length}|tidMatch={tm}|waiter1={w1}|waiter2={w2}|waiter3={w3}|value1={optNat4 v1}|value2={optNat4 v2}|value3={optNat4 v3}"
    | .error err => say4 s!"dm4|case=selListRevOrder|channel=error|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let c1 ← LeanIn.Task.Join.resolved (α := Nat) 5
    let armed ← DM3.Event.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let invoke ← tid4
    let out ← Runtime.run e (dmSelTimerFirst () push clock c1 armed after tids)
    let p ← Runtime.HarnessClock.pending hc
    match out with
    | .ok r =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let v1 ← LeanIn.Task.Join.value? c1
      let tm := boolText4 (firstTid4 ts == toString invoke)
      say4 s!"dm4|case=selTimerBeforeReady|channel=ok|outcome={r}|after={a}|pending={p}|count={ts.length}|tidMatch={tm}|waiter1={w1}|value1={optNat4 v1}"
    | .error err => say4 s!"dm4|case=selTimerBeforeReady|channel=error|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let c1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let c2 ← LeanIn.Task.Join.resolved (α := Nat) 4
    let armed ← DM3.Event.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let invoke ← tid4
    let out ← Runtime.run e (dmSelPendingFirst () push c1 c2 armed after tids)
    match out with
    | .ok r =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let w2 ← LeanIn.Task.Join.waiterCount c2
      let v1 ← LeanIn.Task.Join.value? c1
      let v2 ← LeanIn.Task.Join.value? c2
      LeanIn.Task.Join.resolve c1 push 7
      let laterVal ← LeanIn.Task.Join.value? c1
      let tm := boolText4 (firstTid4 ts == toString invoke)
      say4 s!"dm4|case=selPendingBeforeReady|channel=ok|outcome={r}|after={a}|count={ts.length}|tidMatch={tm}|waiter1={w1}|waiter2={w2}|value1={optNat4 v1}|value2={optNat4 v2}|laterValue1={optNat4 laterVal}"
    | .error err => say4 s!"dm4|case=selPendingBeforeReady|channel=error|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let c1 ← LeanIn.Task.Join.resolved (α := Nat) 2
    let armed ← DM3.Event.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let invoke ← tid4
    let arm := LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 100)
    let arms : List (LeanIn.Runtime.SelectArm Nat) :=
      [ LeanIn.Runtime.SelectArm.timer clock (DM4.offset4 100000) 900 ]
    let out ← Runtime.run e (dmSelParam () push arm arms armed after tids)
    let p ← Runtime.HarnessClock.pending hc
    match out with
    | .ok r =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let v1 ← LeanIn.Task.Join.value? c1
      let tm := boolText4 (firstTid4 ts == toString invoke)
      say4 s!"dm4|case=selParamReady|channel=ok|outcome={r}|after={a}|pending={p}|count={ts.length}|tidMatch={tm}|waiter1={w1}|value1={optNat4 v1}"
    | .error err => say4 s!"dm4|case=selParamReady|channel=error|errorKind={errorKind4 err}"

private def runFallback4 : IO Unit := do
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let c1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let c2 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let c3 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let armed ← DM3.Event.new
    let fence ← DM3.Gate.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let coord ← IO.asTask (do
        DM3.Event.wait armed
        push (LeanIn.Task.Item.ofAction (DM3.Gate.signal fence "fence"))
        let _ ← DM3.Gate.wait fence
        let p1 ← LeanIn.Task.Join.waiterCount c1
        let p2 ← LeanIn.Task.Join.waiterCount c2
        let p3 ← LeanIn.Task.Join.waiterCount c3
        LeanIn.Task.Join.resolve c2 push 4
        pure (p1, p2, p3)) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmSelList () push c1 c2 c3 armed after tids)
    let released ← IO.wait coord
    match out, released with
    | .ok r, .ok (p1, p2, p3) =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let w2 ← LeanIn.Task.Join.waiterCount c2
      let w3 ← LeanIn.Task.Join.waiterCount c3
      let v1 ← LeanIn.Task.Join.value? c1
      let v2 ← LeanIn.Task.Join.value? c2
      let v3 ← LeanIn.Task.Join.value? c3
      LeanIn.Task.Join.resolve c3 push 9
      let v3Later ← LeanIn.Task.Join.value? c3
      let eLater ← Sched.Executor.new LeanIn.Task.Item 256 1
      let laterAwait ← Runtime.run eLater (awaitJoin4 c3)
      let eProd ← Sched.Executor.new LeanIn.Task.Item 256 1
      let prodAwait ← Runtime.run eProd (awaitJoin4 c2)
      say4 s!"dm4|case=selFallbackCell|channel=ok|outcome={r}|after={a}|count={ts.length}|pre1={p1}|pre2={p2}|pre3={p3}|post1={w1}|post2={w2}|post3={w3}|v1={optNat4 v1}|v2={optNat4 v2}|v3={optNat4 v3}|laterValue3={optNat4 v3Later}|laterAwait={laterAwait}|producerValue={optNat4 v2}|producerAwait={prodAwait}"
    | .error err, _ => say4 s!"dm4|case=selFallbackCell|channel=error|errorKind={errorKind4 err}"
    | _, .error err => say4 s!"dm4|case=selFallbackCell|channel=coordError|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let c1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let armed ← DM3.Event.new
    let fence ← DM3.Gate.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let coord ← IO.asTask (do
        DM3.Event.wait armed
        push (LeanIn.Task.Item.ofAction (DM3.Gate.signal fence "fence"))
        let _ ← DM3.Gate.wait fence
        let pw ← LeanIn.Task.Join.waiterCount c1
        let pp ← Runtime.HarnessClock.pending hc
        LeanIn.Task.Join.resolve c1 push 5
        pure (pw, pp)) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmSelNoReady () push clock c1 armed after tids)
    let released ← IO.wait coord
    match out, released with
    | .ok r, .ok (pw, pp) =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let postW ← LeanIn.Task.Join.waiterCount c1
      let postP ← Runtime.HarnessClock.pending hc
      let v1 ← LeanIn.Task.Join.value? c1
      let _ ← Runtime.HarnessClock.advance hc
      let latePending ← Runtime.HarnessClock.pending hc
      let lateAfter ← readNat4 after
      say4 s!"dm4|case=selFallbackTimerCell|channel=ok|outcome={r}|after={a}|count={ts.length}|preW={pw}|preP={pp}|postW={postW}|postP={postP}|v1={optNat4 v1}|latePending={latePending}|lateAfter={lateAfter}"
    | .error err, _ => say4 s!"dm4|case=selFallbackTimerCell|channel=error|errorKind={errorKind4 err}"
    | _, .error err => say4 s!"dm4|case=selFallbackTimerCell|channel=coordError|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let c1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let armed ← DM3.Event.new
    let fence ← DM3.Gate.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let coord ← IO.asTask (do
        DM3.Event.wait armed
        push (LeanIn.Task.Item.ofAction (DM3.Gate.signal fence "fence"))
        let _ ← DM3.Gate.wait fence
        let pw ← LeanIn.Task.Join.waiterCount c1
        let pp ← Runtime.HarnessClock.pending hc
        let adv ← Runtime.HarnessClock.advance hc
        pure (pw, pp, adv)) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmSelNoReady () push clock c1 armed after tids)
    let released ← IO.wait coord
    match out, released with
    | .ok r, .ok (pw, pp, adv) =>
      let a ← readNat4 after
      let ts ← readTids4 tids
      let postW ← LeanIn.Task.Join.waiterCount c1
      let postP ← Runtime.HarnessClock.pending hc
      let v1 ← LeanIn.Task.Join.value? c1
      LeanIn.Task.Join.resolve c1 push 7
      let v1Later ← LeanIn.Task.Join.value? c1
      let eLater ← Sched.Executor.new LeanIn.Task.Item 256 1
      let laterAwait ← Runtime.run eLater (awaitJoin4 c1)
      let _ ← Runtime.HarnessClock.advance hc
      let latePending ← Runtime.HarnessClock.pending hc
      let lateAfter ← readNat4 after
      say4 s!"dm4|case=selFallbackTimerFire|channel=ok|outcome={r}|after={a}|count={ts.length}|preW={pw}|preP={pp}|advance={boolText4 adv}|postW={postW}|postP={postP}|v1={optNat4 v1}|laterValue1={optNat4 v1Later}|laterAwait={laterAwait}|latePending={latePending}|lateAfter={lateAfter}"
    | .error err, _ => say4 s!"dm4|case=selFallbackTimerFire|channel=error|errorKind={errorKind4 err}"
    | _, .error err => say4 s!"dm4|case=selFallbackTimerFire|channel=coordError|errorKind={errorKind4 err}"
  do
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let program : LeanIn.Task.Async String := do
      let c1 ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
      let c2 ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
      let gate ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      let cont ← monadLift (Std.Mutex.new (0 : Nat))
      let child ← LeanIn.Task.Async.spawn (show LeanIn.Task.Async Unit from do
        let childPush ← LeanIn.Task.Async.push
        monadLift (LeanIn.Task.Join.resolveFirst gate childPush ())
        let _ ← LeanIn.Runtime.select
          (LeanIn.Runtime.SelectArm.cell c1 (fun (_ : Nat) => ()))
          [ LeanIn.Runtime.SelectArm.cell c2 (fun (_ : Nat) => ()),
            LeanIn.Runtime.SelectArm.timer clock (DM4.offset4 5) () ]
        monadLift (show IO Unit from cont.atomically do set ((← get) + 1))
        pure ())
      let _ ← awaitJoin4 gate
      let pre1 ← monadLift (LeanIn.Task.Join.waiterCount c1)
      let pre2 ← monadLift (LeanIn.Task.Join.waiterCount c2)
      let preP ← monadLift (Runtime.HarnessClock.pending hc)
      let push ← LeanIn.Task.Async.push
      monadLift (LeanIn.Task.Task.cancel child push ())
      let _ ← LeanIn.Task.Async.await child
      let post1 ← monadLift (LeanIn.Task.Join.waiterCount c1)
      let post2 ← monadLift (LeanIn.Task.Join.waiterCount c2)
      let postP ← monadLift (Runtime.HarnessClock.pending hc)
      let preValue1 ← monadLift (LeanIn.Task.Join.value? c1)
      let preValue2 ← monadLift (LeanIn.Task.Join.value? c2)
      let adv ← monadLift (Runtime.HarnessClock.advance hc)
      let cNow ← monadLift (show IO Nat from cont.atomically do get)
      monadLift (LeanIn.Task.Join.resolve c1 push 11)
      monadLift (LeanIn.Task.Join.resolve c2 push 22)
      let v1 ← monadLift (LeanIn.Task.Join.value? c1)
      let v2 ← monadLift (LeanIn.Task.Join.value? c2)
      let cAfter ← monadLift (show IO Nat from cont.atomically do get)
      return s!"dm4|case=selCancel|channel=ok|pre1={pre1}|pre2={pre2}|preP={preP}|post1={post1}|post2={post2}|postP={postP}|preValue1={optNat4 preValue1}|preValue2={optNat4 preValue2}|advance={boolText4 adv}|cont={cNow}|laterValue1={optNat4 v1}|laterValue2={optNat4 v2}|laterCont={cAfter}"
    let line ← Runtime.run e program
    say4 line

private def runMarked4 : IO Unit := do
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let c1 ← LeanIn.Task.Join.resolved (α := Nat) 3
    let armed ← DM3.Event.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let arm := LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 10)
    let arms : List (LeanIn.Runtime.SelectArm Nat) := []
    let out ← Runtime.run e (dmSelMarked () push arm arms armed "mready" after tids)
    match out with
    | .ok r =>
      let a ← readNat4 after
      say4 s!"dm4|case=markedSelReady|channel=ok|outcome={r}|after={a}"
    | .error err => say4 s!"dm4|case=markedSelReady|channel=error|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let c1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let armed ← DM3.Event.new
    let fence ← DM3.Gate.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let arm := LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 10)
    let arms : List (LeanIn.Runtime.SelectArm Nat) := []
    let coord ← IO.asTask (do
        DM3.Event.wait armed
        push (LeanIn.Task.Item.ofAction (DM3.Gate.signal fence "fence"))
        let _ ← DM3.Gate.wait fence
        let p1 ← LeanIn.Task.Join.waiterCount c1
        LeanIn.Task.Join.resolve c1 push 5
        pure p1) _root_.Task.Priority.dedicated
    let out ← Runtime.run e (dmSelMarked () push arm arms armed "mfb" after tids)
    let released ← IO.wait coord
    match out, released with
    | .ok r, .ok p1 =>
      let a ← readNat4 after
      let post ← LeanIn.Task.Join.waiterCount c1
      say4 s!"dm4|case=markedSelFallback|channel=ok|outcome={r}|after={a}|preW={p1}|postW={post}"
    | .error err, _ => say4 s!"dm4|case=markedSelFallback|channel=error|errorKind={errorKind4 err}"
    | _, .error err => say4 s!"dm4|case=markedSelFallback|channel=coordError|errorKind={errorKind4 err}"

private def runParity4 : IO Unit := do
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let producer ← LeanIn.Task.Join.resolved (α := Nat) 4
    let loser ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let armed ← DM3.Event.new
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let arm := LeanIn.Runtime.SelectArm.cell producer (fun n => n * 10)
    let arms : List (LeanIn.Runtime.SelectArm Nat) :=
      [ LeanIn.Runtime.SelectArm.timer clock (DM4.offset4 100000) 999,
        LeanIn.Runtime.SelectArm.cell loser (fun n => n + 5) ]
    let out ← Runtime.run e (dmSelParam () push arm arms armed after tids)
    let lv ← LeanIn.Task.Join.value? loser
    let lw ← LeanIn.Task.Join.waiterCount loser
    let pv ← LeanIn.Task.Join.value? producer
    let pw ← LeanIn.Task.Join.waiterCount producer
    let pp ← Runtime.HarnessClock.pending hc
    let a ← readNat4 after
    match out with
    | .ok r => say4 s!"dm4|case=parityCompiled|channel=ok|outcome={r}|loserValue={optNat4 lv}|loserWaiters={lw}|producerValue={optNat4 pv}|producerWaiters={pw}|pending={pp}|after={a}"
    | .error err => say4 s!"dm4|case=parityCompiled|channel=error|errorKind={errorKind4 err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let producer ← LeanIn.Task.Join.resolved (α := Nat) 4
    let loser ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
    let program : LeanIn.Task.Async String := do
      let arm := LeanIn.Runtime.SelectArm.cell producer (fun n => n * 10)
      let arms : List (LeanIn.Runtime.SelectArm Nat) :=
        [ LeanIn.Runtime.SelectArm.timer clock (DM4.offset4 100000) 999,
          LeanIn.Runtime.SelectArm.cell loser (fun n => n + 5) ]
      let r ← LeanIn.Runtime.select arm arms
      let lv ← monadLift (LeanIn.Task.Join.value? loser)
      let lw ← monadLift (LeanIn.Task.Join.waiterCount loser)
      let pv ← monadLift (LeanIn.Task.Join.value? producer)
      let pw ← monadLift (LeanIn.Task.Join.waiterCount producer)
      let pp ← monadLift (Runtime.HarnessClock.pending hc)
      return s!"dm4|case=parityReference|channel=ok|outcome={r}|loserValue={optNat4 lv}|loserWaiters={lw}|producerValue={optNat4 pv}|producerWaiters={pw}|pending={pp}|after=1"
    let line ← Runtime.run e program
    say4 line

private def runTimeout4 : IO Unit := do
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let c1 ← LeanIn.Task.Join.resolved (α := Nat) 9
    let pending ← Std.Mutex.new 0
    let after ← Std.Mutex.new 0
    let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    let arm := LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 10)
    let arms : List (LeanIn.Runtime.SelectArm Nat) := []
    let out ← Runtime.run e (dmSelTimeout () push hc clock gate arm arms pending after)
    let p ← readNat4 pending
    match out with
    | .ok r =>
      let a ← readNat4 after
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let v1 ← LeanIn.Task.Join.value? c1
      say4 s!"dm4|case=timeoutSelectReady|channel=ok|outcome={optNat4 r}|after={a}|pending={p}|waiter1={w1}|value1={optNat4 v1}"
    | .error err => say4 s!"dm4|case=timeoutSelectReady|channel=error|errorKind={errorKind4 err}"
  do
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let program : LeanIn.Task.Async String := do
      let c1 ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
      let c2 ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
      let gate← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      let pending ← monadLift (Std.Mutex.new 0)
      let after ← monadLift (Std.Mutex.new 0)
      let arm := LeanIn.Runtime.SelectArm.cell c1 (fun n => n + 10)
      let arms : List (LeanIn.Runtime.SelectArm Nat) :=
        [ LeanIn.Runtime.SelectArm.cell c2 (fun n => n + 20) ]
      let push ← LeanIn.Task.Async.push
      let child ← LeanIn.Task.Async.spawn
        (dmSelTimeout () push hc clock gate arm arms pending after)
      let _ ← awaitJoin4 gate
      let pre1 ← monadLift (LeanIn.Task.Join.waiterCount c1)
      let pre2 ← monadLift (LeanIn.Task.Join.waiterCount c2)
      let preP ← monadLift (Runtime.HarnessClock.pending hc)
      let adv ← monadLift (Runtime.HarnessClock.advance hc)
      let res ← LeanIn.Task.Async.await child
      let a ← monadLift (readNat4 after)
      let p ← monadLift (readNat4 pending)
      let post1 ← monadLift (LeanIn.Task.Join.waiterCount c1)
      let post2 ← monadLift (LeanIn.Task.Join.waiterCount c2)
      let postHc ← monadLift (Runtime.HarnessClock.pending hc)
      monadLift (LeanIn.Task.Join.resolve c1 push 11)
      let v1 ← monadLift (LeanIn.Task.Join.value? c1)
      let lateAfter ← monadLift (readNat4 after)
      match res with
      | .ok r =>
        return s!"dm4|case=timeoutSelectDeadline|channel=ok|outcome={optNat4 r}|after={a}|pending={p}|preW1={pre1}|preW2={pre2}|preP={preP}|advance={boolText4 adv}|postW1={post1}|postW2={post2}|postHc={postHc}|laterValue1={optNat4 v1}|lateAfter={lateAfter}"
      | .error err =>
        return s!"dm4|case=timeoutSelectDeadline|channel=error|errorKind={errorKind4 err}"
    let line ← Runtime.runVirtual hc e program
    say4 line

private def runAllRuntime4 : IO UInt32 := do
  runReady4
  runFallback4
  runMarked4
  runParity4
  runTimeout4
  return 0

private def runPinnedReady4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let push := Runtime.sharedPush e
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let c1 ← LeanIn.Task.Join.resolved (α := Nat) 5
  let c2 ← LeanIn.Task.Join.resolved (α := Nat) 7
  let armed ← DM3.Event.new
  let after ← Std.Mutex.new 0
  let tids ← Std.Mutex.new ([] : List Nat)
  let rec ← DM3.Rec.new [
    ("handlerTid", "none"), ("selChannel", "none"), ("selOutcome", "none"),
    ("selError", "none"), ("waiter1", "none"), ("waiter2", "none"),
    ("value1", "none"), ("value2", "none"), ("pending", "none"),
    ("after", "0"), ("resumeCount", "0"), ("resumeTid", "none"), ("resumeTids", "none")]
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← DM3.ownerTry pc (do rec.put "handlerTid" (toString (← DM3.tidNow)))
    let res ← DM3.runOnRoute pc (fun pc' => dmSelPinned pc' push clock c1 c2 armed after tids)
    let _ ← DM3.ownerTry pc (DM3.recordPlace rec "sel" (fun n => toString n) res)
    let _ ← DM3.ownerTry pc (do
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let w2 ← LeanIn.Task.Join.waiterCount c2
      let v1 ← LeanIn.Task.Join.value? c1
      let v2 ← LeanIn.Task.Join.value? c2
      let p ← Runtime.HarnessClock.pending hc
      rec.put "waiter1" (toString w1)
      rec.put "waiter2" (toString w2)
      rec.put "value1" (optNat4 v1)
      rec.put "value2" (optNat4 v2)
      rec.put "pending" (toString p))
    pure ()
  let server ← DM3.startPinnedRoute e 2 handler "dm4"
  let _ ← IO.wait server
  let a ← readNat4 after
  let ts ← readTids4 tids
  rec.put "after" (toString a)
  rec.put "resumeCount" (toString ts.length)
  rec.put "resumeTid" (firstTid4 ts)
  rec.put "resumeTids" (formatTids4 ts)
  let line ← DM3.Rec.line rec "dm4|case=pinnedReady" [
    "handlerTid", "selChannel", "selOutcome", "selError", "waiter1", "waiter2",
    "value1", "value2", "pending", "after", "resumeCount", "resumeTid", "resumeTids"]
  say4 line
  return 0

private def runPinnedFallback4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let push := Runtime.sharedPush e
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let c1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
  let c2 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
  let armed ← DM3.Event.new
  let fence ← DM3.Gate.new
  let after ← Std.Mutex.new 0
  let tids ← Std.Mutex.new ([] : List Nat)
  let rec ← DM3.Rec.new [
    ("handlerTid", "none"), ("releaseTid", "none"), ("preW1", "none"),
    ("preW2", "none"), ("prePending", "none"), ("selChannel", "none"),
    ("selOutcome", "none"), ("selError", "none"), ("postW1", "none"),
    ("postW2", "none"), ("postPending", "none"), ("value1", "none"),
    ("value2", "none"), ("after", "0"), ("resumeCount", "0"),
    ("resumeTid", "none"), ("resumeTids", "none")]
  let coord ← IO.asTask (do
      DM3.Event.wait armed
      let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (DM3.Gate.signal fence "fence")
      let _ ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable item).val
      let _ ← DM3.Gate.wait fence
      rec.put "releaseTid" (toString (← DM3.tidNow))
      let p1 ← LeanIn.Task.Join.waiterCount c1
      let p2 ← LeanIn.Task.Join.waiterCount c2
      let pp ← Runtime.HarnessClock.pending hc
      rec.put "preW1" (toString p1)
      rec.put "preW2" (toString p2)
      rec.put "prePending" (toString pp)
      LeanIn.Task.Join.resolve c2 push 7) _root_.Task.Priority.dedicated
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← DM3.ownerTry pc (do rec.put "handlerTid" (toString (← DM3.tidNow)))
    let res ← DM3.runOnRoute pc (fun pc' => dmSelPinned pc' push clock c1 c2 armed after tids)
    let _ ← DM3.ownerTry pc (DM3.recordPlace rec "sel" (fun n => toString n) res)
    let _ ← DM3.ownerTry pc (do
      let w1 ← LeanIn.Task.Join.waiterCount c1
      let w2 ← LeanIn.Task.Join.waiterCount c2
      let v1 ← LeanIn.Task.Join.value? c1
      let v2 ← LeanIn.Task.Join.value? c2
      let p ← Runtime.HarnessClock.pending hc
      rec.put "postW1" (toString w1)
      rec.put "postW2" (toString w2)
      rec.put "postPending" (toString p)
      rec.put "value1" (optNat4 v1)
      rec.put "value2" (optNat4 v2))
    pure ()
  let server ← DM3.startPinnedRoute e 2 handler "dm4"
  let _ ← IO.wait server
  let _ ← IO.wait coord
  let a ← readNat4 after
  let ts ← readTids4 tids
  rec.put "after" (toString a)
  rec.put "resumeCount" (toString ts.length)
  rec.put "resumeTid" (firstTid4 ts)
  rec.put "resumeTids" (formatTids4 ts)
  let line ← DM3.Rec.line rec "dm4|case=pinnedFallback" [
    "handlerTid", "releaseTid", "preW1", "preW2", "prePending",
    "selChannel", "selOutcome", "selError", "postW1", "postW2",
    "postPending", "value1", "value2", "after", "resumeCount",
    "resumeTid", "resumeTids"]
  say4 line
  return 0

end DM4

namespace DM5Caller

private def say5 (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tid5 : IO Nat := do return (← IO.getTID).toNat

private def readNat5 (c : Std.Mutex Nat) : IO Nat := c.atomically do pure (← get)

private def readTids5 (c : Std.Mutex (List Nat)) : IO (List Nat) :=
  c.atomically do pure (← get)

private def readStrs5 (c : Std.Mutex (List String)) : IO (List String) :=
  c.atomically do pure (← get)

private def bumpM5 (c : Std.Mutex Nat) : IO Unit :=
  c.atomically do modify (fun n => n + 1)

private def errorText5 : IO.Error → String
  | .userError msg => msg
  | e => toString e

private def exceptNatText5 (r : Except IO.Error Nat) : String :=
  match r with
  | .ok v => s!"ok:{v}"
  | .error e => s!"error:{DM3.errorKind e}:{errorText5 e}"

private def exceptNatErrText5 (r : Except IO.Error Nat) : String :=
  match r with
  | .ok _ => "none"
  | .error e => errorText5 e

private def boolText5 (b : Bool) : String := if b then "yes" else "no"

private def tidsAllSame5 (ts : List Nat) : Bool :=
  match ts with
  | [] => false
  | x :: xs => xs.all (fun y => y == x)

private def firstTid5 (tids : List Nat) : String :=
  match tids.reverse with
  | [] => "none"
  | x :: _ => toString x

private def formatStrs5 (xs : List String) : String :=
  match xs.reverse with
  | [] => "none"
  | ys => String.intercalate "," ys

private def awaitJoin5 {α : Type} (cell : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
    match ← LeanIn.Task.Join.value? cell with
    | some v => k v ctx
    | none => LeanIn.Task.Join.onReady cell ctx k⟩

private structure OpState where
  mode : String
  payload : String
  slot : Std.Mutex (Option (Except IO.Error Unit → IO Unit))
  gate : DM3.Gate

private def makeOps5 (mode payload : String) (gate : DM3.Gate) :
    IO (LeanIn.Async.Op.Interface × OpState) := do
  let slot ← Std.Mutex.new (none : Option (Except IO.Error Unit → IO Unit))
  let st : OpState := { mode := mode, payload := payload, slot := slot, gate := gate }
  let ops : LeanIn.Async.Op.Interface :=
    { readFn := fun _ _ resume => resume none
      sendFn := fun _ resume => do
        match st.mode with
        | "ready-ok" => resume (.ok ())
        | "ready-error" => resume (.error (IO.userError st.payload))
        | "parked" => do
            st.slot.atomically do set (some resume)
            DM3.Gate.signal st.gate "parked"
        | _ => resume (.error (IO.userError "dm5-bad-op-mode"))
      sendAllFn := fun _ resume => resume (.error (IO.userError "dm5-unused-send-all"))
      closeFn := fun _ => pure () }
  return (ops, st)

private def releaseParked5 (st : OpState) (r : Except IO.Error Unit) : IO Unit := do
  let stored? ← st.slot.atomically do
    let v ← get
    set (none : Option (Except IO.Error Unit → IO Unit))
    pure v
  match stored? with
  | some resume => resume r
  | none => throw (IO.userError "dm5: parked operation had no stored resume")

private structure CustomObs where
  doneCount : Nat
  failCount : Nat
  abortCount : Nat
  fin : Nat
  finAtSettle : Nat
  doneText : String
  failText : String
  abortKind : String
  abortText : String

private def runCustom5 (e : Sched.Executor LeanIn.Task.Item 256) (fin : Std.Mutex Nat)
    (start : LeanIn.Async.CompletionOf IO.Error (Except IO.Error Nat) →
      LeanIn.Async.AbortDestination → IO Unit) : IO CustomObs := do
  let doneC ← Std.Mutex.new 0
  let failC ← Std.Mutex.new 0
  let abortC ← Std.Mutex.new 0
  let doneT ← Std.Mutex.new "none"
  let failT ← Std.Mutex.new "none"
  let abortK ← Std.Mutex.new "none"
  let abortT ← Std.Mutex.new "none"
  let finSettle ← Std.Mutex.new 0
  let settled ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let push := Runtime.sharedPush e
  let recordSettle : IO Unit := do
    let f ← readNat5 fin
    finSettle.atomically do set f
  let comp : LeanIn.Async.CompletionOf IO.Error (Except IO.Error Nat) :=
    { done := fun v => do
        recordSettle
        doneC.atomically do modify (fun n => n + 1)
        doneT.atomically do set (exceptNatText5 v)
        LeanIn.Task.Join.resolve settled push ()
      fail := fun err => do
        recordSettle
        failC.atomically do modify (fun n => n + 1)
        failT.atomically do set s!"{DM3.errorKind err}:{errorText5 err}"
        LeanIn.Task.Join.resolve settled push () }
  let abortCb : LeanIn.Async.AbortDestination := fun reason => do
    recordSettle
    abortC.atomically do modify (fun n => n + 1)
    abortK.atomically do set (DM3.errorKind reason)
    abortT.atomically do set (errorText5 reason)
    LeanIn.Task.Join.resolve settled push ()
  let program : LeanIn.Task.Async Unit := do
    monadLift (start comp abortCb)
    let _ ← awaitJoin5 settled
    pure ()
  let _ ← Runtime.run e program
  let dc ← readNat5 doneC
  let fc ← readNat5 failC
  let ac ← readNat5 abortC
  let f ← readNat5 fin
  let fs ← readNat5 finSettle
  let dt ← doneT.atomically do pure (← get)
  let ft ← failT.atomically do pure (← get)
  let ak ← abortK.atomically do pure (← get)
  let abt ← abortT.atomically do pure (← get)
  return { doneCount := dc, failCount := fc, abortCount := ac,
           fin := f, finAtSettle := fs, doneText := dt, failText := ft,
           abortKind := ak, abortText := abt }

private def attemptPlace5 {α : Type} (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle
    (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

private def recordPlaceResult5 {α : Type} (rec : DM3.Rec) (fmt : α → String)
    (res : Except IO.Error (Except IO.Error α)) : IO Unit := do
  match res with
  | .error err =>
      rec.put "error" (DM3.errorKind err)
      rec.put "resultChannel" "thrown"
      rec.put "errorMessage" (errorText5 err)
  | .ok (.ok v) =>
      rec.put "error" "none"
      rec.put "resultChannel" "ok"
      rec.put "resultValue" (fmt v)
  | .ok (.error err) =>
      rec.put "error" "none"
      rec.put "resultChannel" "exceptValue"
      rec.put "closed" "yes"
      rec.put "errorMessage" (errorText5 err)

private def runAllRuntime5 : IO UInt32 := do
  -- plain
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let out ← Runtime.run e (DM5.dm5Plain () push 17 ran ctids after tids)
    let rn ← readNat5 ran
    let a ← readNat5 after
    let ts ← readTids5 tids
    match out with
    | .ok r =>
        say5 s!"dm5|case=plain|channel=ok|result={exceptNatText5 r}|ran={rn}|after={a}|tidCount={ts.length}|tidMatch={boolText5 (tidsAllSame5 ts)}"
    | .error err => say5 s!"dm5|case=plain|channel=error|errorKind={DM3.errorKind err}"
  -- ascribed
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let out ← Runtime.run e (DM5.dm5Ascribed () push 18 ran ctids after tids)
    let rn ← readNat5 ran
    let a ← readNat5 after
    let ts ← readTids5 tids
    match out with
    | .ok r =>
        say5 s!"dm5|case=ascribed|channel=ok|result={exceptNatText5 r}|ran={rn}|after={a}|tidCount={ts.length}|tidMatch={boolText5 (tidsAllSame5 ts)}"
    | .error err => say5 s!"dm5|case=ascribed|channel=error|errorKind={DM3.errorKind err}"
  -- discard
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let out ← Runtime.run e (DM5.dm5Discard () push 19 ran ctids after tids)
    let rn ← readNat5 ran
    let a ← readNat5 after
    let ts ← readTids5 tids
    match out with
    | .ok r =>
        say5 s!"dm5|case=discard|channel=ok|result={r}|ran={rn}|after={a}|tidCount={ts.length}|tidMatch={boolText5 (tidsAllSame5 ts)}"
    | .error err => say5 s!"dm5|case=discard|channel=error|errorKind={DM3.errorKind err}"
  -- callback host
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let out ← Runtime.run e (DM5.dm5CallbackHost () push 20 ran ctids after tids)
    let rn ← readNat5 ran
    let a ← readNat5 after
    let ts ← readTids5 tids
    match out with
    | .ok r =>
        say5 s!"dm5|case=callback|channel=ok|result={exceptNatText5 r}|ran={rn}|after={a}|tidCount={ts.length}|tidMatch={boolText5 (tidsAllSame5 ts)}"
    | .error err => say5 s!"dm5|case=callback|channel=error|errorKind={DM3.errorKind err}"
  -- child typed failure as .error value
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (DM5.dm5ChildErr () push "dm5-child-error" ran ctids after)
    let rn ← readNat5 ran
    let a ← readNat5 after
    match out with
    | .ok r =>
        say5 s!"dm5|case=childErr|channel=ok|result={exceptNatText5 r}|errText={exceptNatErrText5 r}|ran={rn}|after={a}"
    | .error err => say5 s!"dm5|case=childErr|channel=error|errorKind={DM3.errorKind err}"
  -- parent try/catch around collapsed pair
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let handlers ← Std.Mutex.new 0
    let out ← Runtime.run e
      (DM5.dm5TryChildErr () push "dm5-try-child-error" ran ctids after handlers)
    let rn ← readNat5 ran
    let a ← readNat5 after
    let h ← readNat5 handlers
    match out with
    | .ok r =>
        say5 s!"dm5|case=tryChildErr|channel=ok|result={exceptNatText5 r}|errText={exceptNatErrText5 r}|ran={rn}|after={a}|handlers={h}"
    | .error err => say5 s!"dm5|case=tryChildErr|channel=error|errorKind={DM3.errorKind err}"
  -- parent match .error and rethrow inside try
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let handlers ← Std.Mutex.new 0
    let caught ← Std.Mutex.new ([] : List String)
    let out ← Runtime.run e
      (DM5.dm5RethrowChildErr () push "dm5-rethrow-child-error" ran ctids handlers caught)
    let rn ← readNat5 ran
    let h ← readNat5 handlers
    let cs ← readStrs5 caught
    match out with
    | .ok r =>
        say5 s!"dm5|case=rethrowChildErr|channel=ok|result={r}|ran={rn}|handlers={h}|caught={formatStrs5 cs}"
    | .error err => say5 s!"dm5|case=rethrowChildErr|channel=error|errorKind={DM3.errorKind err}"
  -- child Op.send ready ok then typed failure
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let gate ← DM3.Gate.new
    let (ops, _) ← makeOps5 "ready-ok" "" gate
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e
      (DM5.dm5OpFailParent () push ops "dm5-op-child-fail" ran ctids after)
    let rn ← readNat5 ran
    let a ← readNat5 after
    match out with
    | .ok r =>
        say5 s!"dm5|case=opSendChildFail|channel=ok|result={exceptNatText5 r}|errText={exceptNatErrText5 r}|ran={rn}|after={a}"
    | .error err => say5 s!"dm5|case=opSendChildFail|channel=error|errorKind={DM3.errorKind err}"
  -- abort ready
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let gate ← DM3.Gate.new
    let (ops, _) ← makeOps5 "ready-error" "dm5-abort-ready" gate
    let fin ← Std.Mutex.new 0
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let obs ← runCustom5 e fin (fun comp abort =>
      DM5.dm5AbortParent.runWithAbort () push ops 9 fin ran ctids after comp abort)
    let rn ← readNat5 ran
    let a ← readNat5 after
    say5 s!"dm5|case=abortReady|abortCount={obs.abortCount}|abortKind={obs.abortKind}|abortText={obs.abortText}|doneCount={obs.doneCount}|failCount={obs.failCount}|after={a}|ran={rn}|fin={obs.fin}|finAtSettle={obs.finAtSettle}"
  -- abort parked
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let gate ← DM3.Gate.new
    let (ops, st) ← makeOps5 "parked" "dm5-abort-parked" gate
    let fin ← Std.Mutex.new 0
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let released ← Std.Mutex.new (false : Bool)
    let coord ← IO.asTask (do
      let _ ← DM3.Gate.wait gate
      releaseParked5 st (.error (IO.userError "dm5-abort-parked"))
      released.atomically do set true) _root_.Task.Priority.dedicated
    let obs ← runCustom5 e fin (fun comp abort =>
      DM5.dm5AbortParent.runWithAbort () push ops 9 fin ran ctids after comp abort)
    let _ ← IO.wait coord
    let rn ← readNat5 ran
    let a ← readNat5 after
    let rel ← released.atomically do pure (← get)
    say5 s!"dm5|case=abortParked|abortCount={obs.abortCount}|abortKind={obs.abortKind}|abortText={obs.abortText}|doneCount={obs.doneCount}|failCount={obs.failCount}|after={a}|ran={rn}|fin={obs.fin}|finAtSettle={obs.finAtSettle}|released={boolText5 rel}"
  -- finalizer: child success
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let fin ← Std.Mutex.new 0
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let obs ← runCustom5 e fin (fun comp abort =>
      DM5.dm5Final.runWithAbort () push 29 fin ran ctids after tids comp abort)
    let rn ← readNat5 ran
    let a ← readNat5 after
    let ts ← readTids5 tids
    say5 s!"dm5|case=finSuccess|doneText={obs.doneText}|doneCount={obs.doneCount}|failCount={obs.failCount}|abortCount={obs.abortCount}|fin={obs.fin}|finAtSettle={obs.finAtSettle}|ran={rn}|after={a}|tidCount={ts.length}|tidMatch={boolText5 (tidsAllSame5 ts)}"
  -- finalizer: child typed failure as .error value
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let fin ← Std.Mutex.new 0
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let obs ← runCustom5 e fin (fun comp abort =>
      DM5.dm5FinalChildErr.runWithAbort () push "dm5-final-child-error" fin ran ctids after comp abort)
    let rn ← readNat5 ran
    let a ← readNat5 after
    say5 s!"dm5|case=finChildErr|doneText={obs.doneText}|doneCount={obs.doneCount}|failCount={obs.failCount}|abortCount={obs.abortCount}|fin={obs.fin}|finAtSettle={obs.finAtSettle}|ran={rn}|after={a}"
  -- finalizer: parent typed failure after join
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let fin ← Std.Mutex.new 0
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let obs ← runCustom5 e fin (fun comp abort =>
      DM5.dm5FinalParentFail.runWithAbort () push 31 fin ran ctids after comp abort)
    let rn ← readNat5 ran
    let a ← readNat5 after
    say5 s!"dm5|case=finParentFail|failText={obs.failText}|doneCount={obs.doneCount}|failCount={obs.failCount}|abortCount={obs.abortCount}|fin={obs.fin}|finAtSettle={obs.finAtSettle}|ran={rn}|after={a}"
  -- non-adjacent cell path with intervening marker and parked child
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let gate ← DM3.Gate.new
    let (ops, st) ← makeOps5 "parked" "" gate
    let nearJoin ← DM3.Event.new
    let fence ← DM3.Gate.new
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let coord ← IO.asTask (do
      DM3.Event.wait nearJoin
      push (LeanIn.Task.Item.ofAction (DM3.Gate.signal fence "fence"))
      let _ ← DM3.Gate.wait fence
      let _ ← DM3.Gate.wait gate
      releaseParked5 st (.ok ())) _root_.Task.Priority.dedicated
    let out ← Runtime.run e
      (DM5.dm5NonAdjacent () push ops 31 nearJoin ran ctids after)
    let _ ← IO.wait coord
    let rn ← readNat5 ran
    let a ← readNat5 after
    match out with
    | .ok r =>
        say5 s!"dm5|case=nonadj|channel=ok|result={exceptNatText5 r}|ran={rn}|after={a}"
    | .error err => say5 s!"dm5|case=nonadj|channel=error|errorKind={DM3.errorKind err}"
  -- multi-use cell
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (DM5.dm5TwoJoins () push 37 ran ctids after)
    let rn ← readNat5 ran
    let a ← readNat5 after
    match out with
    | .ok (r1, r2) =>
        say5 s!"dm5|case=multiUse|channel=ok|left={exceptNatText5 r1}|right={exceptNatText5 r2}|ran={rn}|after={a}"
    | .error err => say5 s!"dm5|case=multiUse|channel=error|errorKind={DM3.errorKind err}"
  -- escaping handle
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (DM5.dm5Escape () push 41 ran ctids after)
    let rn ← readNat5 ran
    let a ← readNat5 after
    match out with
    | .ok (v, cell) =>
        let later ← Std.Mutex.new (none : Option (Except IO.Error Nat))
        LeanIn.Runtime.RawCell.await cell (fun r => later.atomically do set (some r))
        let got? ← later.atomically do pure (← get)
        let laterText := match got? with
          | some r => exceptNatText5 r
          | none => "none"
        say5 s!"dm5|case=escape|channel=ok|value={v}|later={laterText}|ran={rn}|after={a}"
    | .error err => say5 s!"dm5|case=escape|channel=error|errorKind={DM3.errorKind err}"
  -- join-ascription mentions cell
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (DM5.dm5MentionAscent () push 43 ran ctids after)
    let rn ← readNat5 ran
    let a ← readNat5 after
    match out with
    | .ok r =>
        say5 s!"dm5|case=mention|channel=ok|result={exceptNatText5 r}|ran={rn}|after={a}"
    | .error err => say5 s!"dm5|case=mention|channel=error|errorKind={DM3.errorKind err}"
  -- passed-cell RawCell.await control
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let cell ← LeanIn.Runtime.RawCell.new
    LeanIn.Runtime.RawCell.resolve cell (.ok 47)
    let after ← Std.Mutex.new 0
    let out ← Runtime.run e (DM5.dm5PassedCell () cell after)
    let a ← readNat5 after
    match out with
    | .ok r =>
        say5 s!"dm5|case=passedCell|channel=ok|result={exceptNatText5 r}|after={a}"
    | .error err => say5 s!"dm5|case=passedCell|channel=error|errorKind={DM3.errorKind err}"
  -- explicit spawnAwait control
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let out ← Runtime.run e (DM5.dm5ExplicitAwait () push 53 ran ctids)
    let rn ← readNat5 ran
    match out with
    | .ok v => say5 s!"dm5|case=explicitAwait|channel=ok|result={v}|ran={rn}"
    | .error err => say5 s!"dm5|case=explicitAwait|channel=error|errorKind={DM3.errorKind err}"
  -- parity: collapsed value shape versus public spawn/join/await reference
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let tids ← Std.Mutex.new ([] : List Nat)
    let out ← Runtime.run e (DM5.dm5Plain () push 17 ran ctids after tids)
    match out with
    | .ok r => say5 s!"dm5|case=parityValueCompiled|channel=ok|outcome={exceptNatText5 r}"
    | .error err => say5 s!"dm5|case=parityValueCompiled|channel=error|errorKind={DM3.errorKind err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let program : LeanIn.Task.Async (Except IO.Error Nat) := do
      let child ← LeanIn.Task.Async.spawn
        (do return (Except.ok (17 : Nat) : Except IO.Error Nat))
      let r ← LeanIn.Task.Async.await child
      return r
    let out ← Runtime.run e program
    say5 s!"dm5|case=parityValueReference|channel=ok|outcome={exceptNatText5 out}"
  -- parity: collapsed child typed-failure value shape versus public spawn/join/await reference
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let push := Runtime.sharedPush e
    let ran ← Std.Mutex.new 0
    let ctids ← Std.Mutex.new ([] : List Nat)
    let after ← Std.Mutex.new 0
    let handlers ← Std.Mutex.new 0
    let out ← Runtime.run e
      (DM5.dm5TryChildErr () push "dm5-parity-error" ran ctids after handlers)
    let h ← readNat5 handlers
    match out with
    | .ok r =>
        say5 s!"dm5|case=parityErrCompiled|channel=ok|outcome={exceptNatText5 r}|handlers={h}"
    | .error err => say5 s!"dm5|case=parityErrCompiled|channel=error|errorKind={DM3.errorKind err}"
  do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let program : LeanIn.Task.Async (Except IO.Error Nat × Nat) := do
      let child ← LeanIn.Task.Async.spawn
        (do
          let r : Except IO.Error Nat :=
            Except.error (IO.userError "dm5-parity-error")
          return r)
      let r ← LeanIn.Task.Async.await child
      let handlers := 0
      return (r, handlers)
    let out ← Runtime.run e program
    say5 s!"dm5|case=parityErrReference|channel=ok|outcome={exceptNatText5 out.1}|handlers={out.2}"
  return 0

private def runPinnedArm5 (caseName : String) (isFail : Bool) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let fin ← Std.Mutex.new 0
  let ran ← Std.Mutex.new 0
  let ctids ← Std.Mutex.new ([] : List Nat)
  let after ← Std.Mutex.new 0
  let tids ← Std.Mutex.new ([] : List Nat)
  let doneC ← Std.Mutex.new 0
  let failC ← Std.Mutex.new 0
  let abortC ← Std.Mutex.new 0
  let rec ← DM3.Rec.new [
    ("handlerTid", "none"), ("valChannel", "none"), ("valOutcome", "none"),
    ("valError", "none"), ("finAtSettle", "0"), ("fin", "0"),
    ("doneCount", "0"), ("failCount", "0"), ("abortCount", "0"),
    ("joinTid", "none"), ("joinCount", "0"), ("tidCount", "0"),
    ("tidMatch", "none"), ("childTid", "none"), ("childCount", "0")]
  let childPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let _ ← e.tryPushPinnedRaw 1 (LeanIn.Task.Item.sendable it).val
    pure ()
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← DM3.ownerTry pc (do rec.put "handlerTid" (toString (← tid5)))
    let body : LeanIn.Task.EAsync IO.Error (Except IO.Error Nat) :=
      ⟨fun k ctx =>
        let comp : LeanIn.Async.CompletionOf IO.Error (Except IO.Error Nat) :=
          { done := fun v => do
              let f ← readNat5 fin
              rec.put "finAtSettle" (toString f)
              bumpM5 doneC
              k (.ok v) ctx,
            fail := fun err => do
              let f ← readNat5 fin
              rec.put "finAtSettle" (toString f)
              bumpM5 failC
              rec.put "failKind" (DM3.errorKind err)
              k (.error err) ctx }
        let abortDest : LeanIn.Async.AbortDestination := fun reason => do
          let f ← readNat5 fin
          rec.put "finAtSettle" (toString f)
          bumpM5 abortC
          rec.put "abortKind" (DM3.errorKind reason)
          k (.error reason) ctx
        if isFail then
          DM5.dm5PinnedFail.runWithAbort pc childPush "dm5-pinned-error"
            fin ran ctids after tids comp abortDest
        else
          DM5.dm5Pinned.runWithAbort pc childPush 23
            fin ran ctids after tids comp abortDest⟩
    let res ← DM3.runOnRoute pc (fun _ => body)
    let _ ← DM3.ownerTry pc (DM3.recordPlace rec "val" exceptNatText5 res)
    pure ()
  let server ← DM3.startPinnedRoute e 2 handler "dm5"
  let _ ← IO.wait server
  let ts ← readTids5 tids
  let cts ← readTids5 ctids
  let rn ← readNat5 ran
  let a ← readNat5 after
  let f ← readNat5 fin
  let dc ← readNat5 doneC
  let fc ← readNat5 failC
  let ac ← readNat5 abortC
  rec.put "childTid" (firstTid5 cts)
  rec.put "childCount" (toString rn)
  rec.put "joinTid" (firstTid5 ts)
  rec.put "joinCount" (toString a)
  rec.put "tidCount" (toString ts.length)
  rec.put "tidMatch" (boolText5 (tidsAllSame5 ts))
  rec.put "fin" (toString f)
  rec.put "doneCount" (toString dc)
  rec.put "failCount" (toString fc)
  rec.put "abortCount" (toString ac)
  let line ← DM3.Rec.line rec s!"dm5|case={caseName}" [
    "handlerTid", "childTid", "childCount", "valChannel", "valOutcome",
    "valError", "finAtSettle", "fin", "doneCount", "failCount", "abortCount",
    "joinTid", "joinCount", "tidCount", "tidMatch"]
  say5 line
  return 0

private def runPinnedValue5 : IO UInt32 := runPinnedArm5 "pinnedValue" false
private def runPinnedFail5 : IO UInt32 := runPinnedArm5 "pinnedFail" true

private def runPinnedStop5 : IO UInt32 := do
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let c2 ← Runtime.startCarriers e2 1
  let rec ← DM3.Rec.new [
    ("handlerTid", "none"), ("abortTid", "none"), ("abortReasonKind", "none"),
    ("abortReason", ""), ("abortCount", "0"), ("abortCountAfterChild", "0"),
    ("cleanupRunCount", "0"), ("cleanupRunCountAfterChild", "0"),
    ("cleanupTid", "none"), ("cleanupSeq", "0"), ("abortSettleSeq", "0"),
    ("childTid", "none"), ("childTidCount", "0"), ("childTidMatch", "none"),
    ("childCount", "0"), ("handlerClosedCount", "0"), ("handlerClosedKind", "none"),
    ("routeSettledCount", "0"), ("callerActionCount", "0"),
    ("lateCallerActionCount", "0"), ("joinTid", "none"), ("lateChildCompletionCount", "0"),
    ("resultChannel", "none"), ("resultValue", "none"), ("closed", "none"),
    ("error", "none"), ("errorMessage", "")]
  let nearCollapsed ← DM3.Event.new
  let parkedFence ← DM3.Gate.new
  let childGate ← DM3.Gate.new
  let childDone ← DM3.Event.new
  let lateFlag ← Std.Mutex.new (false : Bool)
  let scope ← LeanIn.Runtime.Scope.new
  let seq ← Std.Mutex.new 0
  let cleanupSeqBox ← Std.Mutex.new 0
  let cleanupRun ← Std.Mutex.new 0
  let cleanupTids ← Std.Mutex.new ([] : List Nat)
  let ran ← Std.Mutex.new 0
  let after ← Std.Mutex.new 0
  let lateCall ← Std.Mutex.new 0
  let ctids ← Std.Mutex.new ([] : List Nat)
  let tids ← Std.Mutex.new ([] : List Nat)
  let abortCount ← Std.Mutex.new 0
  let handlerClosedC ← Std.Mutex.new 0
  let routeSettledC ← Std.Mutex.new 0
  let lateChildC ← Std.Mutex.new 0
  let childPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    e2.pushPinnedRaw 0 (LeanIn.Task.Item.sendable it).val
  let abortCb : LeanIn.Async.AbortDestination := fun reason => do
    rec.put "abortTid" (toString (← tid5))
    rec.put "abortReasonKind" (DM3.errorKind reason)
    rec.put "abortReason" (errorText5 reason)
    LeanIn.Runtime.Scope.exit scope
    let s ← seq.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1)
    rec.put "abortSettleSeq" (toString s)
    bumpM5 abortCount
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← DM3.ownerTry pc (do rec.put "handlerTid" (toString (← tid5)))
    let res ← attemptPlace5
      (Runtime.Pinned.placeOn 0 .strict
        (⟨fun k ctx =>
            DM5.dm5PinnedStop.runWithAbort pc childPush 59 childGate nearCollapsed scope
              lateFlag ran after cleanupRun lateCall ctids tids cleanupTids seq cleanupSeqBox
              ({ done := fun v => k (.ok v) ctx,
                 fail := fun err => k (.error err) ctx } :
                LeanIn.Async.CompletionOf IO.Error (Except IO.Error Nat))
              abortCb⟩ : LeanIn.Task.EAsync IO.Error (Except IO.Error Nat)))
    let _ ← DM3.ownerTry pc (do
      recordPlaceResult5 rec exceptNatText5 res
      match res with
      | .ok (.error err) =>
          rec.put "handlerClosedKind" (DM3.errorKind err)
          bumpM5 handlerClosedC
      | _ => pure ())
    pure ()
  let server ← DM3.startPinnedRoute e1 2 handler "dm5"
  let _ ← DM3.Event.wait nearCollapsed
  let fence : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (DM3.Gate.signal parkedFence "fence")
  let _ ← e1.tryPushPinnedRaw 0 (LeanIn.Task.Item.sendable fence).val
  let _ ← DM3.Gate.wait parkedFence
  let _ ← LeanIn.Runtime.Scope.addWait scope (Sched.Executor.stop e1)
  LeanIn.Runtime.Scope.cancelNow scope
  let _ ← IO.wait server
  bumpM5 routeSettledC
  let ac0 ← readNat5 abortCount
  let cc0 ← readNat5 cleanupRun
  rec.put "abortCount" (toString ac0)
  rec.put "cleanupRunCount" (toString cc0)
  lateFlag.atomically do set true
  DM3.Gate.signal childGate "release"
  let marker : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (DM3.Event.signal childDone)
  e2.pushPinnedRaw 0 (LeanIn.Task.Item.sendable marker).val
  let _ ← DM3.Event.wait childDone
  bumpM5 lateChildC
  Runtime.Carriers.stop c2
  Runtime.Carriers.join c2
  let ac1 ← readNat5 abortCount
  let cc1 ← readNat5 cleanupRun
  let rn ← readNat5 ran
  let a ← readNat5 after
  let lc ← readNat5 lateCall
  let cts ← readTids5 ctids
  let ts ← readTids5 tids
  let clTids ← readTids5 cleanupTids
  let hc ← readNat5 handlerClosedC
  let rsc ← readNat5 routeSettledC
  let lcc ← readNat5 lateChildC
  let cs ← cleanupSeqBox.atomically do pure (← get)
  rec.put "abortCountAfterChild" (toString ac1)
  rec.put "cleanupRunCountAfterChild" (toString cc1)
  rec.put "cleanupTid" (firstTid5 clTids)
  rec.put "cleanupSeq" (toString cs)
  rec.put "childTid" (firstTid5 cts)
  rec.put "childTidCount" (toString cts.length)
  rec.put "childTidMatch" (boolText5 (tidsAllSame5 cts))
  rec.put "childCount" (toString rn)
  rec.put "handlerClosedCount" (toString hc)
  rec.put "routeSettledCount" (toString rsc)
  rec.put "callerActionCount" (toString a)
  rec.put "lateCallerActionCount" (toString lc)
  rec.put "joinTid" (firstTid5 ts)
  rec.put "lateChildCompletionCount" (toString lcc)
  let line ← DM3.Rec.line rec "dm5|case=pinnedStop" [
    "handlerTid", "abortTid", "abortReasonKind", "abortReason", "abortCount",
    "abortCountAfterChild", "cleanupRunCount", "cleanupRunCountAfterChild",
    "cleanupTid", "cleanupSeq", "abortSettleSeq", "childTid", "childTidCount",
    "childTidMatch", "childCount", "handlerClosedCount", "handlerClosedKind",
    "routeSettledCount", "callerActionCount", "lateCallerActionCount",
    "joinTid", "lateChildCompletionCount", "resultChannel", "resultValue",
    "closed", "error", "errorMessage"]
  say5 line
  return 0

end DM5Caller

public def main (args : List String) : IO UInt32 :=
  try
    match args with
    | ["runtime"] => DM3.runAllRuntime
    | ["pinned-ready"] => DM3.runPinnedReady
    | ["pinned-fallback"] => DM3.runPinnedFallback
    | ["pinned-stop"] => DM3.runPinnedStop
    | ["dm4-runtime"] => DM4.runAllRuntime4
    | ["dm4-pinned-ready"] => DM4.runPinnedReady4
    | ["dm4-pinned-fallback"] => DM4.runPinnedFallback4
    | ["dm5-runtime"] => DM5Caller.runAllRuntime5
    | ["dm5-pinned-value"] => DM5Caller.runPinnedValue5
    | ["dm5-pinned-fail"] => DM5Caller.runPinnedFail5
    | ["dm5-pinned-stop"] => DM5Caller.runPinnedStop5
    | _ =>
        IO.println "dm3|usage=runtime|pinned-ready|pinned-fallback|pinned-stop"
        return 2
  catch err =>
    let pref := match args with
      | ["dm4-runtime"] | ["dm4-pinned-ready"] | ["dm4-pinned-fallback"] => "dm4"
      | ["dm5-runtime"] | ["dm5-pinned-value"] | ["dm5-pinned-fail"] | ["dm5-pinned-stop"] => "dm5"
      | _ => "dm3"
    IO.println s!"{pref}|case=fatal|error={toString err}"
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
  [ "${DM_PROBE_ONLY:-0}" = 1 ] && return 0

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

# --- DM4 — ready-first select lowering with wrapped fallback -------------------------------

dm4_struct_require() { dm_struct_require DM4 dm4struct "$1" "$2" "$3"; }

dm4_check_probe() {
  local probe="$1" via="$2" deadline="$3" cell="$4" timer="$5" scan="$6"
  local line joinCount wrapperCount fallbackCount deadlineCount leak selectRawCount
  local cellCtors timerCtors startScan startVia startCount
  line="$(dm_struct_line dm4struct "$probe")" ||
    then_failed "DM4 $probe Then: expected one structural record for the probe" "file=$tmp/lean.out"
  joinCount="$(field "$line" joinValueCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique joinValueCount" "record=[$line]"
  [ "$joinCount" = 1 ] ||
    then_failed "DM4 $probe Then: generated step lacks its direct LeanIn.Task.Join.value? readiness scan" \
      "joinValueCount=$joinCount, expected 1" "record=[$line]"
  wrapperCount="$(field "$line" wrapperCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique wrapperCount" "record=[$line]"
  [ "$wrapperCount" = 1 ] ||
    then_failed "DM4 $probe Then: generated step does not carry exactly one LeanIn.Runtime.select wrapper" \
      "wrapperCount=$wrapperCount, expected 1" "record=[$line]"
  dm4_struct_require "$probe" wrapper LeanIn.Runtime.select
  dm4_struct_require "$probe" fallbackVia "$via"
  fallbackCount="$(field "$line" fallbackCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique fallbackCount" "record=[$line]"
  [ "$fallbackCount" = 1 ] ||
    then_failed "DM4 $probe Then: the Runtime.select wrapper is not the op operand of exactly one await wrapper" \
      "fallbackCount=$fallbackCount, via=$via" "record=[$line]"
  deadlineCount="$(field "$line" deadlineCell)" ||
    then_failed "DM4 $probe Then: structural record has no unique deadlineCell" "record=[$line]"
  [ "$deadlineCount" = "$deadline" ] ||
    then_failed "DM4 $probe Then: deadlineCell count=$deadlineCount, expected $deadline" "record=[$line]"
  leak="$(field "$line" readyLeak)" ||
    then_failed "DM4 $probe Then: structural record has no unique readyLeak" "record=[$line]"
  [ "$leak" = 0 ] ||
    then_failed "DM4 $probe Then: the ready branch outside the fallback carries suspension/registration/readiness constants" \
      "readyLeak=$leak, expected 0" "record=[$line]"
  selectRawCount="$(field "$line" selectRawCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique selectRawCount" "record=[$line]"
  [ "$selectRawCount" = 0 ] ||
    then_failed "DM4 $probe Then: generated step carries an unexpected selectRaw lowering" \
      "selectRawCount=$selectRawCount, expected 0" "record=[$line]"
  cellCtors="$(field "$line" cellCtors)" ||
    then_failed "DM4 $probe Then: structural record has no unique cellCtors" "record=[$line]"
  [ "$cellCtors" = "$cell" ] ||
    then_failed "DM4 $probe Then: SelectArm.cell constructor count=$cellCtors, expected $cell" "record=[$line]"
  timerCtors="$(field "$line" timerCtors)" ||
    then_failed "DM4 $probe Then: structural record has no unique timerCtors" "record=[$line]"
  [ "$timerCtors" = "$timer" ] ||
    then_failed "DM4 $probe Then: SelectArm.timer constructor count=$timerCtors, expected $timer" "record=[$line]"
  startScan="$(field "$line" startScanCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique startScanCount" "record=[$line]"
  startVia="$(field "$line" startFallbackVia)" ||
    then_failed "DM4 $probe Then: structural record has no unique startFallbackVia" "record=[$line]"
  startCount="$(field "$line" startFallbackCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique startFallbackCount" "record=[$line]"
  if [ "$scan" = 1 ]; then
    [ "$startScan" = 1 ] ||
      then_failed "DM4 $probe Then: timeout start closure lacks its direct Task.Join.value? scan" \
        "startScanCount=$startScan, expected 1" "record=[$line]"
    dm4_struct_require "$probe" startFallbackVia "$via"
    [ "$startCount" = 1 ] ||
      then_failed "DM4 $probe Then: timeout start closure does not carry exactly one Runtime.select fallback" \
        "startFallbackCount=$startCount, expected 1" "record=[$line]"
  else
    [ "$startScan" = 0 ] ||
      then_failed "DM4 $probe Then: non-timeout probe carries an unexpected deadline start scan" \
        "startScanCount=$startScan, expected 0" "record=[$line]"
    [ "$startVia" = none ] && [ "$startCount" = 0 ] ||
      then_failed "DM4 $probe Then: non-timeout probe carries an unexpected deadline start fallback" \
        "startFallbackVia=$startVia, startFallbackCount=$startCount" "record=[$line]"
  fi
}

dm4_check_raw_probe() {
  local probe="$1"
  local line joinCount wrapperCount fallbackCount deadlineCount leak selectRawCount
  local cellCtors timerCtors startScan startVia startCount
  line="$(dm_struct_line dm4struct "$probe")" ||
    then_failed "DM4 $probe Then: expected one structural record for the selectRaw control" "file=$tmp/lean.out"
  joinCount="$(field "$line" joinValueCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique joinValueCount" "record=[$line]"
  wrapperCount="$(field "$line" wrapperCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique wrapperCount" "record=[$line]"
  fallbackCount="$(field "$line" fallbackCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique fallbackCount" "record=[$line]"
  selectRawCount="$(field "$line" selectRawCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique selectRawCount" "record=[$line]"
  [ "$selectRawCount" = 1 ] && [ "$joinCount" = 0 ] && [ "$wrapperCount" = 0 ] && [ "$fallbackCount" = 0 ] ||
    then_failed "DM4 $probe Then: selectRaw preservation control changed lowering" \
      "selectRawCount=$selectRawCount, joinValueCount=$joinCount, wrapperCount=$wrapperCount, fallbackCount=$fallbackCount" \
      "record=[$line]"
  dm4_struct_require "$probe" fallbackVia none
  deadlineCount="$(field "$line" deadlineCell)" ||
    then_failed "DM4 $probe Then: structural record has no unique deadlineCell" "record=[$line]"
  [ "$deadlineCount" = 0 ] ||
    then_failed "DM4 $probe Then: selectRaw preservation control has deadlineCell=$deadlineCount" "record=[$line]"
  leak="$(field "$line" readyLeak)" ||
    then_failed "DM4 $probe Then: structural record has no unique readyLeak" "record=[$line]"
  cellCtors="$(field "$line" cellCtors)" ||
    then_failed "DM4 $probe Then: structural record has no unique cellCtors" "record=[$line]"
  timerCtors="$(field "$line" timerCtors)" ||
    then_failed "DM4 $probe Then: structural record has no unique timerCtors" "record=[$line]"
  startScan="$(field "$line" startScanCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique startScanCount" "record=[$line]"
  startVia="$(field "$line" startFallbackVia)" ||
    then_failed "DM4 $probe Then: structural record has no unique startFallbackVia" "record=[$line]"
  startCount="$(field "$line" startFallbackCount)" ||
    then_failed "DM4 $probe Then: structural record has no unique startFallbackCount" "record=[$line]"
  [ "$leak" = 0 ] && [ "$cellCtors" = 0 ] && [ "$timerCtors" = 0 ] &&
    [ "$startScan" = 0 ] && [ "$startVia" = none ] && [ "$startCount" = 0 ] ||
    then_failed "DM4 $probe Then: selectRaw preservation control carries extra scan/arm constants" "record=[$line]"
}

run_DM4() {
  DM_PROBE_ONLY=1 run_DM3
  local probe_out="$tmp/lean.out" runtime_out="$tmp/dm4-runtime.out" runtime_err="$tmp/dm4-runtime.err"
  local diff_out runtime_lines async_lines asyncdecls_count decls_count

  # Shared structural no-new-surface controls: classifier groups, public declaration set, probe declaration sets.
  cat >"$tmp/dm4-runtime.expected" <<'EOF'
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
  cat >"$tmp/dm4-async.expected" <<'EOF'
LeanIn.Async.Machine.awaitOp
LeanIn.Async.Op.close
LeanIn.Async.Op.read
LeanIn.Async.Op.send
LeanIn.Async.Op.sendAll
LeanIn.Async.awaitOp
EOF
  dm3_extract_classifier_group LeanIn/Async.lean Runtime >"$tmp/dm4-runtime.txt"
  dm3_extract_classifier_group LeanIn/Async.lean Async >"$tmp/dm4-async.txt"
  runtime_lines=$(grep -Ec '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Runtime\.' LeanIn/Async.lean || true)
  async_lines=$(grep -Ec '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Async\.' LeanIn/Async.lean || true)
  [ "$runtime_lines" -eq 17 ] ||
    then_failed "DM4 structural no-new-surface Then: classifier Runtime pattern lines=$runtime_lines, expected 17"
  [ "$async_lines" -eq 6 ] ||
    then_failed "DM4 structural no-new-surface Then: classifier Async pattern lines=$async_lines, expected 6"
  if grep -nE '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Runtime\.' LeanIn/Async.lean |
      grep -vE 'LeanIn\.Runtime\.(Io\.(acceptRaw|closeRaw|recvRaw|recvStallRaw|recvTimeoutRaw|sendAllRaw|sendRaw|sleepRaw)|RawCell\.(await|new|resolve)|VM\.runAsync|selectRaw|timeoutRaw|timerRaw)' >/dev/null; then
    then_failed "DM4 structural no-new-surface Then: a classifier Runtime pattern names an unpinned Runtime constant"
  fi
  if ! diff_out="$(diff -u "$tmp/dm4-runtime.expected" "$tmp/dm4-runtime.txt")"; then
    then_failed "DM4 structural no-new-surface Then: classifier Runtime group differs from the pinned fifteen names" "$diff_out"
  fi
  if ! diff_out="$(diff -u "$tmp/dm4-async.expected" "$tmp/dm4-async.txt")"; then
    then_failed "DM4 structural no-new-surface Then: classifier Async group differs from the pinned six names" "$diff_out"
  fi
  grep -Fxq 'LeanIn.Runtime.Io.sleepRaw' "$tmp/dm4-runtime.txt" ||
    setup_error "DM4 classifier detector affirmative control: existing Runtime pattern was not extracted"
  grep -Fxq 'LeanIn.Async.awaitOp' "$tmp/dm4-async.txt" ||
    setup_error "DM4 classifier detector affirmative control: existing Async pattern was not extracted"
  cp LeanIn/Async.lean "$tmp/dm4-async-mutant.lean"
  printf '  | `(LeanIn.Runtime.Dm4Bogus.op) => pure (.unknown)\n' >>"$tmp/dm4-async-mutant.lean"
  dm3_extract_classifier_group "$tmp/dm4-async-mutant.lean" Runtime >"$tmp/dm4-runtime-mutant.txt"
  if diff -q "$tmp/dm4-runtime.expected" "$tmp/dm4-runtime-mutant.txt" >/dev/null 2>&1; then
    setup_error "DM4 classifier detector near-miss control did not reject an added Runtime pattern"
  fi
  grep -Fxq 'LeanIn.Runtime.Dm4Bogus.op' "$tmp/dm4-runtime-mutant.txt" ||
    setup_error "DM4 classifier detector near-miss control did not extract the added Runtime pattern"

  cat >"$tmp/dm4-asyncdecls.expected" <<'EOF'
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
  asyncdecls_count=$(grep -c '^dm3asyncdecls|names=' "$probe_out" || true)
  [ "$asyncdecls_count" -eq 1 ] ||
    then_failed "DM4 structural no-new-surface Then: expected one LeanIn.Async declaration record" \
      "found=$asyncdecls_count"
  grep '^dm3asyncdecls|names=' "$probe_out" | sed 's/^dm3asyncdecls|names=//' | tr ',' '\n' >"$tmp/dm4-asyncdecls.actual"
  grep -Fxq 'LeanIn.Async.awaitOp' "$tmp/dm4-asyncdecls.actual" ||
    setup_error "DM4 declaration detector affirmative control: existing LeanIn.Async.awaitOp missing"
  grep -Fxq 'LeanIn.Async.finallyDirect' "$tmp/dm4-asyncdecls.actual" ||
    setup_error "DM4 declaration detector affirmative control: existing LeanIn.Async.finallyDirect missing"
  cp "$tmp/dm4-asyncdecls.actual" "$tmp/dm4-asyncdecls.mutant"
  printf 'LeanIn.Async.dm4BogusReady\n' >>"$tmp/dm4-asyncdecls.mutant"
  sort -u -o "$tmp/dm4-asyncdecls.mutant" "$tmp/dm4-asyncdecls.mutant"
  if diff -q "$tmp/dm4-asyncdecls.expected" "$tmp/dm4-asyncdecls.mutant" >/dev/null 2>&1; then
    setup_error "DM4 declaration detector near-miss control did not reject an added LeanIn.Async declaration"
  fi
  if ! diff_out="$(diff -u "$tmp/dm4-asyncdecls.expected" "$tmp/dm4-asyncdecls.actual")"; then
    then_failed "DM4 structural no-new-surface Then: LeanIn/Async.lean public declaration set changed" "$diff_out"
  fi

  local dm4_probes=(dmSelList dmSelListRev dmSelTimerFirst dmSelPendingFirst dmSelNoReady \
    dmSelParam dmSelRaw dmSelTimeout dmSelMarked dmSelPinned)
  local dm4_expected_family="entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step"
  decls_count=$(grep -c '^dm4decls|' "$probe_out" || true)
  [ "$decls_count" -eq "${#dm4_probes[@]}" ] ||
    then_failed "DM4 structural no-new-surface Then: expected one generated-declaration record per DM4 probe" \
      "found=$decls_count, expected=${#dm4_probes[@]}"
  dm4_decl_names() { # <record-file> <probe>
    grep -E "^dm4decls\|probe=$2\|" "$1" | sed -n "s/^dm4decls|probe=$2|names=//p"
  }
  dm4_decl_set_eq() { [ "$1" = "$2" ]; }
  local dmSelListDecls
  dmSelListDecls="$(dm4_decl_names "$probe_out" dmSelList)"
  case "$dmSelListDecls" in
    *entry*step*) : ;;
    *) setup_error "DM4 declaration-set detector affirmative control: dmSelList family names missing entry/step" ;;
  esac
  printf 'dm4decls|probe=dmSelList|names=%s,readyHelper\n' "$dmSelListDecls" >"$tmp/dm4-decls-mutant.out"
  local dmSelListMutant
  dmSelListMutant="$(dm4_decl_names "$tmp/dm4-decls-mutant.out" dmSelList)"
  if dm4_decl_set_eq "$dmSelListDecls" "$dmSelListMutant"; then
    setup_error "DM4 declaration-set detector near-miss control accepted an added generated name"
  fi
  case "$dmSelListMutant" in
    *,readyHelper) : ;;
    *) setup_error "DM4 declaration-set detector near-miss control did not extract the added generated name" ;;
  esac
  local probe expected got
  for probe in "${dm4_probes[@]}"; do
    expected="$dm4_expected_family"
    got="$(dm4_decl_names "$probe_out" "$probe")"
    dm4_decl_set_eq "$got" "$expected" ||
      then_failed "DM4 structural no-new-surface Then: generated declaration-name set for $probe differs" \
        "got=[$got]" "expected=[$expected]"
  done

  # Runtime select outcomes on public cells, arms, executors, HarnessClock and loopback handlers.
  timeout --kill-after=5 "$watchdog_seconds" env LD_LIBRARY_PATH="$lib_path" \
    "$tmp/dm3caller" dm4-runtime >"$runtime_out" 2>"$runtime_err"
  local rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "watchdog: the DM4 runtime caller did not finish within ${watchdog_seconds}s"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "the DM4 runtime caller exited $rc" \
      "stdout=[$(tail -n 10 "$runtime_out")]" "stderr=[$(tail -n 10 "$runtime_err")]"
  if grep -q '^dm4|case=fatal|' "$runtime_out"; then
    then_failed "DM4 runtime Then: the caller reported a fatal observation" \
      "record=[$(grep '^dm4|case=fatal|' "$runtime_out" | head -n 1)]"
  fi
  local expected_cases=(selListOrder selListRevOrder selTimerBeforeReady selPendingBeforeReady \
    selParamReady selFallbackCell selFallbackTimerCell selFallbackTimerFire selCancel \
    markedSelReady markedSelFallback parityCompiled parityReference \
    timeoutSelectReady timeoutSelectDeadline)
  local runtime_lines_count
  runtime_lines_count=$(wc -l <"$runtime_out" | tr -d ' ')
  [ "$runtime_lines_count" -eq "${#expected_cases[@]}" ] ||
    then_failed "DM4 runtime Then: expected ${#expected_cases[@]} named records, got $runtime_lines_count" \
      "stdout=[$(head -n 30 "$runtime_out")]"
  local caseId
  for caseId in "${expected_cases[@]}"; do
    dm4_unique "$runtime_out" "$caseId" >/dev/null ||
      then_failed "DM4 runtime Then: expected exactly one required case record" "case=$caseId"
  done

  dm4_need "$runtime_out" selListOrder channel ok
  dm4_need "$runtime_out" selListOrder outcome 10
  dm4_need "$runtime_out" selListOrder after 1
  dm4_need "$runtime_out" selListOrder count 1
  dm4_need "$runtime_out" selListOrder tidMatch yes
  dm4_need "$runtime_out" selListOrder waiter1 0
  dm4_need "$runtime_out" selListOrder waiter2 0
  dm4_need "$runtime_out" selListOrder waiter3 0
  dm4_need "$runtime_out" selListOrder value1 some:1
  dm4_need "$runtime_out" selListOrder value2 some:2
  dm4_need "$runtime_out" selListOrder value3 some:3
  dm4_need "$runtime_out" selListRevOrder channel ok
  dm4_need "$runtime_out" selListRevOrder outcome 3000
  dm4_need "$runtime_out" selListRevOrder after 1
  dm4_need "$runtime_out" selListRevOrder count 1
  dm4_need "$runtime_out" selListRevOrder tidMatch yes
  dm4_need "$runtime_out" selListRevOrder waiter1 0
  dm4_need "$runtime_out" selListRevOrder waiter2 0
  dm4_need "$runtime_out" selListRevOrder waiter3 0
  dm4_need "$runtime_out" selListRevOrder value1 some:1
  dm4_need "$runtime_out" selListRevOrder value2 some:2
  dm4_need "$runtime_out" selListRevOrder value3 some:3
  dm4_need "$runtime_out" selTimerBeforeReady channel ok
  dm4_need "$runtime_out" selTimerBeforeReady outcome 6
  dm4_need "$runtime_out" selTimerBeforeReady after 1
  dm4_need "$runtime_out" selTimerBeforeReady pending 0
  dm4_need "$runtime_out" selTimerBeforeReady count 1
  dm4_need "$runtime_out" selTimerBeforeReady tidMatch yes
  dm4_need "$runtime_out" selTimerBeforeReady waiter1 0
  dm4_need "$runtime_out" selTimerBeforeReady value1 some:5
  dm4_need "$runtime_out" selPendingBeforeReady channel ok
  dm4_need "$runtime_out" selPendingBeforeReady outcome 24
  dm4_need "$runtime_out" selPendingBeforeReady after 1
  dm4_need "$runtime_out" selPendingBeforeReady count 1
  dm4_need "$runtime_out" selPendingBeforeReady tidMatch yes
  dm4_need "$runtime_out" selPendingBeforeReady waiter1 0
  dm4_need "$runtime_out" selPendingBeforeReady waiter2 0
  dm4_need "$runtime_out" selPendingBeforeReady value1 none
  dm4_need "$runtime_out" selPendingBeforeReady value2 some:4
  dm4_need "$runtime_out" selPendingBeforeReady laterValue1 some:7
  dm4_need "$runtime_out" selParamReady channel ok
  dm4_need "$runtime_out" selParamReady outcome 102
  dm4_need "$runtime_out" selParamReady after 1
  dm4_need "$runtime_out" selParamReady pending 0
  dm4_need "$runtime_out" selParamReady count 1
  dm4_need "$runtime_out" selParamReady tidMatch yes
  dm4_need "$runtime_out" selParamReady waiter1 0
  dm4_need "$runtime_out" selParamReady value1 some:2
  dm4_need "$runtime_out" selFallbackCell channel ok
  dm4_need "$runtime_out" selFallbackCell outcome 400
  dm4_need "$runtime_out" selFallbackCell after 1
  dm4_need "$runtime_out" selFallbackCell count 1
  dm4_need "$runtime_out" selFallbackCell pre1 1
  dm4_need "$runtime_out" selFallbackCell pre2 1
  dm4_need "$runtime_out" selFallbackCell pre3 1
  dm4_need "$runtime_out" selFallbackCell post1 0
  dm4_need "$runtime_out" selFallbackCell post2 0
  dm4_need "$runtime_out" selFallbackCell post3 0
  dm4_need "$runtime_out" selFallbackCell v1 none
  dm4_need "$runtime_out" selFallbackCell v2 some:4
  dm4_need "$runtime_out" selFallbackCell v3 none
  dm4_need "$runtime_out" selFallbackCell laterValue3 some:9
  dm4_need "$runtime_out" selFallbackCell laterAwait 9
  dm4_need "$runtime_out" selFallbackCell producerValue some:4
  dm4_need "$runtime_out" selFallbackCell producerAwait 4
  dm4_need "$runtime_out" selFallbackTimerCell channel ok
  dm4_need "$runtime_out" selFallbackTimerCell outcome 15
  dm4_need "$runtime_out" selFallbackTimerCell after 1
  dm4_need "$runtime_out" selFallbackTimerCell count 1
  dm4_need "$runtime_out" selFallbackTimerCell preW 1
  dm4_need "$runtime_out" selFallbackTimerCell preP 1
  dm4_need "$runtime_out" selFallbackTimerCell postW 0
  dm4_need "$runtime_out" selFallbackTimerCell postP 0
  dm4_need "$runtime_out" selFallbackTimerCell v1 some:5
  dm4_need "$runtime_out" selFallbackTimerCell latePending 0
  dm4_need "$runtime_out" selFallbackTimerCell lateAfter 1
  dm4_need "$runtime_out" selFallbackTimerFire channel ok
  dm4_need "$runtime_out" selFallbackTimerFire outcome 99
  dm4_need "$runtime_out" selFallbackTimerFire after 1
  dm4_need "$runtime_out" selFallbackTimerFire count 1
  dm4_need "$runtime_out" selFallbackTimerFire preW 1
  dm4_need "$runtime_out" selFallbackTimerFire preP 1
  dm4_need "$runtime_out" selFallbackTimerFire advance yes
  dm4_need "$runtime_out" selFallbackTimerFire postW 0
  dm4_need "$runtime_out" selFallbackTimerFire postP 0
  dm4_need "$runtime_out" selFallbackTimerFire v1 none
  dm4_need "$runtime_out" selFallbackTimerFire laterValue1 some:7
  dm4_need "$runtime_out" selFallbackTimerFire laterAwait 7
  dm4_need "$runtime_out" selFallbackTimerFire latePending 0
  dm4_need "$runtime_out" selFallbackTimerFire lateAfter 1
  dm4_need "$runtime_out" selCancel channel ok
  dm4_need "$runtime_out" selCancel pre1 1
  dm4_need "$runtime_out" selCancel pre2 1
  dm4_need "$runtime_out" selCancel preP 1
  dm4_need "$runtime_out" selCancel post1 0
  dm4_need "$runtime_out" selCancel post2 0
  dm4_need "$runtime_out" selCancel postP 0
  dm4_need "$runtime_out" selCancel preValue1 none
  dm4_need "$runtime_out" selCancel preValue2 none
  dm4_need "$runtime_out" selCancel cont 0
  dm4_need "$runtime_out" selCancel laterValue1 some:11
  dm4_need "$runtime_out" selCancel laterValue2 some:22
  dm4_need "$runtime_out" selCancel laterCont 0
  dm4_need "$runtime_out" markedSelReady channel ok
  dm4_need "$runtime_out" markedSelReady outcome 13
  dm4_need "$runtime_out" markedSelReady after 1
  dm4_need "$runtime_out" markedSelFallback channel ok
  dm4_need "$runtime_out" markedSelFallback outcome 15
  dm4_need "$runtime_out" markedSelFallback after 1
  dm4_need "$runtime_out" markedSelFallback preW 1
  dm4_need "$runtime_out" markedSelFallback postW 0
  dm4_need "$runtime_out" parityCompiled channel ok
  dm4_need "$runtime_out" parityCompiled outcome 40
  dm4_need "$runtime_out" parityCompiled loserValue none
  dm4_need "$runtime_out" parityCompiled loserWaiters 0
  dm4_need "$runtime_out" parityCompiled producerValue some:4
  dm4_need "$runtime_out" parityCompiled producerWaiters 0
  dm4_need "$runtime_out" parityCompiled pending 0
  dm4_need "$runtime_out" parityCompiled after 1
  dm4_need "$runtime_out" parityReference channel ok
  dm4_need "$runtime_out" parityReference outcome 40
  dm4_need "$runtime_out" parityReference loserValue none
  dm4_need "$runtime_out" parityReference loserWaiters 0
  dm4_need "$runtime_out" parityReference producerValue some:4
  dm4_need "$runtime_out" parityReference producerWaiters 0
  dm4_need "$runtime_out" parityReference pending 0
  dm4_need "$runtime_out" parityReference after 1
  local pfield pval cval
  for pfield in outcome loserValue loserWaiters producerValue producerWaiters pending after; do
    cval="$(dm4_val "$runtime_out" parityCompiled "$pfield")"
    pval="$(dm4_val "$runtime_out" parityReference "$pfield")"
    [ "$cval" = "$pval" ] ||
      then_failed "DM4 parity Then: compiled and reference select observations differ on $pfield" \
        "compiled=[$cval]" "reference=[$pval]"
  done
  dm4_need "$runtime_out" timeoutSelectReady channel ok
  dm4_need "$runtime_out" timeoutSelectReady outcome some:19
  dm4_need "$runtime_out" timeoutSelectReady after 1
  dm4_need "$runtime_out" timeoutSelectReady pending 0
  dm4_need "$runtime_out" timeoutSelectReady waiter1 0
  dm4_need "$runtime_out" timeoutSelectReady value1 some:9
  dm4_need "$runtime_out" timeoutSelectDeadline channel ok
  dm4_need "$runtime_out" timeoutSelectDeadline outcome none
  dm4_need "$runtime_out" timeoutSelectDeadline after 1
  dm4_need "$runtime_out" timeoutSelectDeadline pending 0
  dm4_need "$runtime_out" timeoutSelectDeadline preW1 1
  dm4_need "$runtime_out" timeoutSelectDeadline preW2 1
  dm4_need "$runtime_out" timeoutSelectDeadline preP 1
  dm4_need "$runtime_out" timeoutSelectDeadline advance yes
  dm4_need "$runtime_out" timeoutSelectDeadline postW1 1
  dm4_need "$runtime_out" timeoutSelectDeadline postW2 1
  dm4_need "$runtime_out" timeoutSelectDeadline postHc 0
  dm4_need "$runtime_out" timeoutSelectDeadline laterValue1 some:11
  dm4_need "$runtime_out" timeoutSelectDeadline lateAfter 1

  local marker_tags=(mready:push mready:arm mready:arms mfb:push mfb:arm mfb:arms)
  local marker_line_count tag count
  marker_line_count=$(wc -l <"$runtime_err" | tr -d ' ')
  [ "$marker_line_count" -eq "${#marker_tags[@]}" ] ||
    then_failed "DM4 operand-once Then: expected ${#marker_tags[@]} operand marker lines, got $marker_line_count" \
      "stderr=[$(head -n 30 "$runtime_err")]"
  for tag in "${marker_tags[@]}"; do
    count=$(grep -Fxc "dm4mark|tag=$tag" "$runtime_err" || true)
    [ "$count" -eq 1 ] ||
      then_failed "DM4 operand-once Then: operand marker tag=$tag occurred $count times, expected 1" \
        "stderr=[$(head -n 30 "$runtime_err")]"
  done
  if grep -Ev '^dm4mark\|tag=' "$runtime_err" >/dev/null 2>&1; then
    then_failed "DM4 operand-once Then: unexpected non-marker stderr output" \
      "stderr=[$(head -n 10 "$runtime_err")]"
  fi

  dm_run_pinned_generic DM4 "$tmp/dm3caller" dm4 dm4-pinned-ready
  dm_run_pinned_generic DM4 "$tmp/dm3caller" dm4 dm4-pinned-fallback
  local out h tid rel res tids_list t_tid
  out="$tmp/dm4-pinned-ready.out"
  if grep -Eq '^dm4\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM4 pinned-ready Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm4\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  h="$(dm4_nat_field "$out" pinnedReady handlerTid)"
  tid="$(dm4_val "$out" pinnedReady resumeTid)"
  [ "$tid" = "$h" ] ||
    then_failed "DM4 pinnedReady Then: the ready continuation did not run on the owner-lane thread" \
      "resumeTid=$tid, handlerTid=$h"
  dm4_need "$out" pinnedReady selChannel ok
  dm4_need "$out" pinnedReady selOutcome 15
  dm4_need "$out" pinnedReady selError none
  dm4_need "$out" pinnedReady waiter1 0
  dm4_need "$out" pinnedReady waiter2 0
  dm4_need "$out" pinnedReady value1 some:5
  dm4_need "$out" pinnedReady value2 some:7
  dm4_need "$out" pinnedReady pending 0
  dm4_need "$out" pinnedReady after 1
  dm4_need "$out" pinnedReady resumeCount 1
  tids_list="$(dm4_val "$out" pinnedReady resumeTids)"
  [ "$tids_list" = "$h" ] ||
    then_failed "DM4 pinnedReady Then: ready continuation thread list differs from the owner-lane thread" \
      "resumeTids=$tids_list, handlerTid=$h"

  out="$tmp/dm4-pinned-fallback.out"
  if grep -Eq '^dm4\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM4 pinned-fallback Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm4\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  h="$(dm4_nat_field "$out" pinnedFallback handlerTid)"
  rel="$(dm4_nat_field "$out" pinnedFallback releaseTid)"
  res="$(dm4_val "$out" pinnedFallback resumeTid)"
  [ "$res" = "$h" ] ||
    then_failed "DM4 pinned-fallback Then: the fallback continuation did not resume on the owner-lane thread" \
      "resumeTid=$res, handlerTid=$h"
  [ "$rel" != "$h" ] ||
    then_failed "DM4 pinned-fallback Then: the releasing carrier thread was the owner lane" \
      "releaseTid=$rel, handlerTid=$h"
  dm4_need "$out" pinnedFallback preW1 1
  dm4_need "$out" pinnedFallback preW2 1
  dm4_need "$out" pinnedFallback prePending 1
  dm4_need "$out" pinnedFallback selChannel ok
  dm4_need "$out" pinnedFallback selOutcome 27
  dm4_need "$out" pinnedFallback selError none
  dm4_need "$out" pinnedFallback postW1 0
  dm4_need "$out" pinnedFallback postW2 0
  dm4_need "$out" pinnedFallback postPending 0
  dm4_need "$out" pinnedFallback value1 none
  dm4_need "$out" pinnedFallback value2 some:7
  dm4_need "$out" pinnedFallback after 1
  dm4_need "$out" pinnedFallback resumeCount 1
  tids_list="$(dm4_val "$out" pinnedFallback resumeTids)"
  [ "$tids_list" = "$h" ] ||
    then_failed "DM4 pinnedFallback Then: fallback continuation thread list differs from the owner-lane thread" \
      "resumeTids=$tids_list, handlerTid=$h"

  # Structural direct-lowering assertions (the red at the pre-item revision).
  local struct_lines
  struct_lines=$(grep -c '^dm4struct|' "$probe_out" || true)
  [ "$struct_lines" -eq 10 ] ||
    then_failed "DM4 structural Then: expected 10 probe structural records, got $struct_lines"
  dm4_check_probe dmSelList machine 0 3 0 0
  dm4_check_probe dmSelListRev machine 0 3 0 0
  dm4_check_probe dmSelTimerFirst machine 0 1 1 0
  dm4_check_probe dmSelPendingFirst machine 0 2 0 0
  dm4_check_probe dmSelNoReady machine 0 1 1 0
  dm4_check_probe dmSelParam machine 0 0 0 0
  dm4_check_raw_probe dmSelRaw
  dm4_check_probe dmSelTimeout machine 1 0 0 1
  dm4_check_probe dmSelMarked machine 0 0 0 0
  dm4_check_probe dmSelPinned pinned 0 2 1 0
}

# --- DM5 — single-use immediate spawn+join collapse with non-collapsed controls ---------------

DM5_FAMILY="entry,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step"
DM5_FAMILY_FIN="entry,finally.run,finally.step,run,runWithAbort,spawn,spawnAwait,spawnAwaitWithAbort,spawnWithAbort,step"

dm5_expect_field() {
  local probe="$1" line="$2" key="$3" exp="$4" msg="$5" val
  val="$(field "$line" "$key")" ||
    then_failed "DM5 $probe Then: structural record has no unique $key" "record=[$line]"
  [ "$val" = "$exp" ] ||
    then_failed "DM5 $probe Then: $msg" "$key=$val, expected $exp" "record=[$line]"
}

dm5_names_base() {
  printf '%s\n' "$1" | tr ',' '\n' | grep -v '^step\._unsafe_rec$' | paste -sd, -
}

dm5_check_collapsed() {
  local probe="$1" pinned="$2" line
  line="$(dm_struct_line dm5struct "$probe")" ||
    then_failed "DM5 $probe Then: expected one structural record for the probe" "file=$tmp/lean.out"
  dm5_expect_field "$probe" "$line" spawnAwait 1 \
    "generated step lacks its collapsed spawnAwaitWithAbort call"
  dm5_expect_field "$probe" "$line" spawnWithAbort 0 \
    "collapsed step still emits spawnWithAbort"
  dm5_expect_field "$probe" "$line" rawNew 0 \
    "collapsed pair still allocates RawCell.new"
  dm5_expect_field "$probe" "$line" rawAwait 0 \
    "collapsed pair still emits RawCell.await"
  dm5_expect_field "$probe" "$line" rawResolve 0 \
    "collapsed pair still emits RawCell.resolve"
  dm5_expect_field "$probe" "$line" stRawCell 0 \
    "collapsed probe state carries a RawCell completion-cell field"
  dm5_expect_field "$probe" "$line" unscoped 0 \
    "collapsed step carries an unscoped abort destination"
  dm5_expect_field "$probe" "$line" abortOk 1 \
    "collapsed spawnAwaitWithAbort does not carry the caller __asyncAbort"
  dm5_expect_field "$probe" "$line" mapOk 1 \
    "collapsed completion does not map child done to Except.ok"
  dm5_expect_field "$probe" "$line" mapErr 1 \
    "collapsed completion does not map child fail to Except.error"
  if [ "$pinned" = pinned ]; then
    dm5_expect_field "$probe" "$line" commitStart2 1 \
      "pinned collapsed step does not carry exactly one commitStart2"
    dm5_expect_field "$probe" "$line" route 1 \
      "pinned collapsed step does not carry PinnedConn.route"
    dm5_expect_field "$probe" "$line" commitRouteStart 1 \
      "pinned commitStart2 receiver/start lambda does not route the collapsed spawnAwaitWithAbort"
  else
    dm5_expect_field "$probe" "$line" commitStart2 0 \
      "non-pinned collapsed step carries commitStart2"
    dm5_expect_field "$probe" "$line" route 0 \
      "non-pinned collapsed step carries PinnedConn.route"
    dm5_expect_field "$probe" "$line" commitRouteStart 0 \
      "non-pinned collapsed step carries a pinned route commit"
  fi
}

dm5_check_control() {
  local probe="$1" sw="$2" sa="$3" rawn="$4" rawaw="$5" rawres="$6" line
  line="$(dm_struct_line dm5struct "$probe")" ||
    then_failed "DM5 $probe Then: expected one structural record for the control" "file=$tmp/lean.out"
  dm5_expect_field "$probe" "$line" spawnWithAbort "$sw" \
    "non-collapsed control spawnWithAbort count changed"
  dm5_expect_field "$probe" "$line" spawnAwait "$sa" \
    "non-collapsed control spawnAwaitWithAbort count changed"
  dm5_expect_field "$probe" "$line" rawNew "$rawn" \
    "non-collapsed control RawCell.new allocation count changed"
  dm5_expect_field "$probe" "$line" rawAwait "$rawaw" \
    "non-collapsed control RawCell.await count changed"
  dm5_expect_field "$probe" "$line" rawResolve "$rawres" \
    "non-collapsed control RawCell.resolve count changed"
  if [ "$sw" = 1 ]; then
    dm5_expect_field "$probe" "$line" spawnAbortOk 1 \
      "non-collapsed spawnWithAbort does not carry the caller __asyncAbort"
  else
    dm5_expect_field "$probe" "$line" spawnAbortOk 0 \
      "non-spawn control carries a spawnWithAbort abort argument"
  fi
  dm5_expect_field "$probe" "$line" abortOk "$sa" \
    "non-collapsed control spawnAwaitWithAbort abort relation changed"
  dm5_expect_field "$probe" "$line" mapOk 0 \
    "non-collapsed control carries a collapsed done mapping"
  dm5_expect_field "$probe" "$line" mapErr 0 \
    "non-collapsed control carries a collapsed fail mapping"
}

dm5_check_explicit() {
  local probe="$1" line
  line="$(dm_struct_line dm5struct "$probe")" ||
    then_failed "DM5 $probe Then: expected one structural record for the explicit spawnAwait control" \
      "file=$tmp/lean.out"
  dm5_expect_field "$probe" "$line" spawnAwait 1 \
    "explicit spawnAwait control does not emit spawnAwaitWithAbort"
  dm5_expect_field "$probe" "$line" spawnWithAbort 0 \
    "explicit spawnAwait control emits spawnWithAbort"
  dm5_expect_field "$probe" "$line" rawNew 0 \
    "explicit spawnAwait control allocates RawCell.new"
  dm5_expect_field "$probe" "$line" rawAwait 0 \
    "explicit spawnAwait control emits RawCell.await"
  dm5_expect_field "$probe" "$line" rawResolve 0 \
    "explicit spawnAwait control emits RawCell.resolve"
  dm5_expect_field "$probe" "$line" stRawCell 0 \
    "explicit spawnAwait control carries a RawCell state field"
  dm5_expect_field "$probe" "$line" commitStart2 0 \
    "explicit spawnAwait control carries commitStart2"
  dm5_expect_field "$probe" "$line" route 0 \
    "explicit spawnAwait control carries PinnedConn.route"
  dm5_expect_field "$probe" "$line" unscoped 0 \
    "explicit spawnAwait control carries an unscoped abort destination"
  dm5_expect_field "$probe" "$line" abortOk 1 \
    "explicit spawnAwait control does not carry the caller __asyncAbort"
  dm5_expect_field "$probe" "$line" mapOk 0 \
    "explicit spawnAwait value shape changed to a collapsed ok mapping"
  dm5_expect_field "$probe" "$line" mapErr 0 \
    "explicit spawnAwait value shape changed to a collapsed fail mapping"
}

run_DM5() {
  DM_PROBE_ONLY=1 run_DM3
  local probe_out="$tmp/lean.out" runtime_out="$tmp/dm5-runtime.out" runtime_err="$tmp/dm5-runtime.err"
  local diff_out runtime_lines async_lines asyncdecls_count decls_count

  # Shared structural no-new-surface controls: classifier groups, public declaration set, probe declaration sets.
  cat >"$tmp/dm5-runtime.expected" <<'EOF'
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
  cat >"$tmp/dm5-async.expected" <<'EOF'
LeanIn.Async.Machine.awaitOp
LeanIn.Async.Op.close
LeanIn.Async.Op.read
LeanIn.Async.Op.send
LeanIn.Async.Op.sendAll
LeanIn.Async.awaitOp
EOF
  dm3_extract_classifier_group LeanIn/Async.lean Runtime >"$tmp/dm5-runtime.txt"
  dm3_extract_classifier_group LeanIn/Async.lean Async >"$tmp/dm5-async.txt"
  runtime_lines=$(grep -Ec '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Runtime\.' LeanIn/Async.lean || true)
  async_lines=$(grep -Ec '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Async\.' LeanIn/Async.lean || true)
  [ "$runtime_lines" -eq 17 ] ||
    then_failed "DM5 structural no-new-surface Then: classifier Runtime pattern lines=$runtime_lines, expected 17"
  [ "$async_lines" -eq 6 ] ||
    then_failed "DM5 structural no-new-surface Then: classifier Async pattern lines=$async_lines, expected 6"
  if grep -nE '^[[:space:]]*\|[[:space:]]*`\(LeanIn\.Runtime\.' LeanIn/Async.lean |
      grep -vE 'LeanIn\.Runtime\.(Io\.(acceptRaw|closeRaw|recvRaw|recvStallRaw|recvTimeoutRaw|sendAllRaw|sendRaw|sleepRaw)|RawCell\.(await|new|resolve)|VM\.runAsync|selectRaw|timeoutRaw|timerRaw)' >/dev/null; then
    then_failed "DM5 structural no-new-surface Then: a classifier Runtime pattern names an unpinned Runtime constant"
  fi
  if ! diff_out="$(diff -u "$tmp/dm5-runtime.expected" "$tmp/dm5-runtime.txt")"; then
    then_failed "DM5 structural no-new-surface Then: classifier Runtime group differs from the pinned fifteen names" "$diff_out"
  fi
  if ! diff_out="$(diff -u "$tmp/dm5-async.expected" "$tmp/dm5-async.txt")"; then
    then_failed "DM5 structural no-new-surface Then: classifier Async group differs from the pinned six names" "$diff_out"
  fi
  grep -Fxq 'LeanIn.Runtime.Io.sleepRaw' "$tmp/dm5-runtime.txt" ||
    setup_error "DM5 classifier detector affirmative control: existing Runtime pattern was not extracted"
  grep -Fxq 'LeanIn.Async.awaitOp' "$tmp/dm5-async.txt" ||
    setup_error "DM5 classifier detector affirmative control: existing Async pattern was not extracted"
  cp LeanIn/Async.lean "$tmp/dm5-async-mutant.lean"
  printf '  | `(LeanIn.Runtime.Dm5Bogus.op) => pure (.unknown)\n' >>"$tmp/dm5-async-mutant.lean"
  dm3_extract_classifier_group "$tmp/dm5-async-mutant.lean" Runtime >"$tmp/dm5-runtime-mutant.txt"
  if diff -q "$tmp/dm5-runtime.expected" "$tmp/dm5-runtime-mutant.txt" >/dev/null 2>&1; then
    setup_error "DM5 classifier detector near-miss control did not reject an added Runtime pattern"
  fi
  grep -Fxq 'LeanIn.Runtime.Dm5Bogus.op' "$tmp/dm5-runtime-mutant.txt" ||
    setup_error "DM5 classifier detector near-miss control did not extract the added Runtime pattern"

  cat >"$tmp/dm5-asyncdecls.expected" <<'EOF'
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
  asyncdecls_count=$(grep -c '^dm3asyncdecls|names=' "$probe_out" || true)
  [ "$asyncdecls_count" -eq 1 ] ||
    then_failed "DM5 structural no-new-surface Then: expected one LeanIn.Async declaration record" \
      "found=$asyncdecls_count"
  grep '^dm3asyncdecls|names=' "$probe_out" | sed 's/^dm3asyncdecls|names=//' | tr ',' '\n' >"$tmp/dm5-asyncdecls.actual"
  grep -Fxq 'LeanIn.Async.awaitOp' "$tmp/dm5-asyncdecls.actual" ||
    setup_error "DM5 declaration detector affirmative control: existing LeanIn.Async.awaitOp missing"
  grep -Fxq 'LeanIn.Async.finallyDirect' "$tmp/dm5-asyncdecls.actual" ||
    setup_error "DM5 declaration detector affirmative control: existing LeanIn.Async.finallyDirect missing"
  cp "$tmp/dm5-asyncdecls.actual" "$tmp/dm5-asyncdecls.mutant"
  printf 'LeanIn.Async.dm5BogusReady\n' >>"$tmp/dm5-asyncdecls.mutant"
  sort -u -o "$tmp/dm5-asyncdecls.mutant" "$tmp/dm5-asyncdecls.mutant"
  if diff -q "$tmp/dm5-asyncdecls.expected" "$tmp/dm5-asyncdecls.mutant" >/dev/null 2>&1; then
    setup_error "DM5 declaration detector near-miss control did not reject an added LeanIn.Async declaration"
  fi
  if ! diff_out="$(diff -u "$tmp/dm5-asyncdecls.expected" "$tmp/dm5-asyncdecls.actual")"; then
    then_failed "DM5 structural no-new-surface Then: LeanIn/Async.lean public declaration set changed" "$diff_out"
  fi

  cat >"$tmp/dm5-decls.expected" <<EOF
dm5ValueChild|$DM5_FAMILY
dm5FailChild|$DM5_FAMILY
dm5SendChild|$DM5_FAMILY
dm5SendFailChild|$DM5_FAMILY
dm5GateChild|$DM5_FAMILY
dm5Plain|$DM5_FAMILY
dm5Ascribed|$DM5_FAMILY
dm5Discard|$DM5_FAMILY
dm5CallbackHost|$DM5_FAMILY
dm5Final|$DM5_FAMILY_FIN
dm5ChildErr|$DM5_FAMILY
dm5TryChildErr|$DM5_FAMILY
dm5RethrowChildErr|$DM5_FAMILY
dm5OpFailParent|$DM5_FAMILY
dm5AbortParent|$DM5_FAMILY_FIN
dm5FinalChildErr|$DM5_FAMILY_FIN
dm5FinalParentFail|$DM5_FAMILY_FIN
dm5Escape|$DM5_FAMILY
dm5TwoJoins|$DM5_FAMILY
dm5NonAdjacent|$DM5_FAMILY
dm5Unbound|$DM5_FAMILY
dm5MentionAscent|$DM5_FAMILY
dm5PassedCell|$DM5_FAMILY
dm5ExplicitAwait|$DM5_FAMILY
dm5Pinned|$DM5_FAMILY_FIN
dm5PinnedFail|$DM5_FAMILY_FIN
dm5PinnedStop|$DM5_FAMILY
EOF
  decls_count=$(grep -c '^dm5decls|' "$probe_out" || true)
  [ "$decls_count" -eq 27 ] ||
    then_failed "DM5 structural no-new-surface Then: expected one generated-declaration record per DM5 probe" \
      "found=$decls_count, expected=27"
  local dm5PlainDecls dm5PlainExpected dm5PlainMutant dm5PlainBase dm5PlainExpectedBase
  dm5PlainDecls="$(grep '^dm5decls|probe=dm5Plain|' "$probe_out" | sed 's/^dm5decls|probe=dm5Plain|names=//')"
  dm5PlainExpected="$(sed -n 's/^dm5Plain|//p' "$tmp/dm5-decls.expected")"
  case "$dm5PlainDecls" in
    *entry*step*) : ;;
    *) setup_error "DM5 declaration-set detector affirmative control: dm5Plain family names missing entry/step" ;;
  esac
  dm5PlainBase="$(dm5_names_base "$dm5PlainDecls")"
  dm5PlainExpectedBase="$(dm5_names_base "$dm5PlainExpected")"
  [ "$dm5PlainBase" = "$dm5PlainExpectedBase" ] ||
    setup_error "DM5 declaration-set detector affirmative control: unmutated dm5Plain names do not match expected family" \
      "got=[$dm5PlainBase]" "expected=[$dm5PlainExpectedBase]"
  dm5PlainMutant="$dm5PlainDecls,dm5BogusReady"
  if [ "$(dm5_names_base "$dm5PlainMutant")" = "$dm5PlainExpectedBase" ]; then
    setup_error "DM5 declaration-set detector near-miss control accepted an added generated name"
  fi
  local probe expected got got_base expected_base
  while IFS='|' read -r probe expected; do
    got="$(grep -E "^dm5decls\|probe=${probe}\|" "$probe_out" | sed -n "s/^dm5decls|probe=${probe}|names=//p")"
    got_base="$(dm5_names_base "$got")"
    expected_base="$(dm5_names_base "$expected")"
    [ "$got_base" = "$expected_base" ] ||
      then_failed "DM5 structural no-new-surface Then: generated declaration-name set for $probe differs" \
        "got=[$got]" "expected=[$expected]"
  done <"$tmp/dm5-decls.expected"

  # Wrong-cell-ascription negative control: separate scratch module must fail elaboration at the ascription check.
  cat >"$tmp/DM5Wrong.lean" <<'LEAN'
module

public import LeanIn.Async
public import LeanIn.Async.Op

open LeanIn

namespace DM5Wrong

public async def wrongChild (u : Unit) : Nat := do
  return 1

public async def wrongParent (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let cell : Nat := await (wrongChild.spawn push ())
  let _r := await (LeanIn.Runtime.RawCell.await cell)
  return ()

end DM5Wrong
LEAN
  local wrong_out wrong_status=0
  wrong_out="$(timeout --kill-after=5 "$build_watchdog_seconds" lake env lean "$tmp/DM5Wrong.lean" 2>&1)" || wrong_status=$?
  if [ "$wrong_status" -eq 124 ] || [ "$wrong_status" -eq 137 ]; then
    setup_error "watchdog: the DM5 wrong-ascription probe did not elaborate within ${build_watchdog_seconds}s"
  fi
  [ "$wrong_status" -ne 0 ] ||
    then_failed "DM5 wrong-ascription Then: the mismatched spawn-cell ascription elaborated instead of failing at the ascription check"
  if grep -Eq 'unknown identifier|unknown constant|unknown namespace|no such file|No directory' <<<"$wrong_out"; then
    setup_error "DM5 wrong-ascription probe failed for a missing-declaration or setup cause, not its ascription check" \
      "$(tail -n 20 <<<"$wrong_out")"
  fi
  grep -Eq 'Type mismatch|rfl|definitionally equal|expected to have type' <<<"$wrong_out" ||
    then_failed "DM5 wrong-ascription Then: elaboration failed without a type/rfl mismatch diagnostic" \
      "$(tail -n 20 <<<"$wrong_out")"

  # Runtime outcomes on public executors, gates, scripted Op.Interface and RawCell operations.
  timeout --kill-after=5 "$watchdog_seconds" env LD_LIBRARY_PATH="$lib_path" \
    "$tmp/dm3caller" dm5-runtime >"$runtime_out" 2>"$runtime_err"
  local rc
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "watchdog: the DM5 runtime caller did not finish within ${watchdog_seconds}s"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "the DM5 runtime caller exited $rc" \
      "stdout=[$(tail -n 10 "$runtime_out")]" "stderr=[$(tail -n 10 "$runtime_err")]"
  if grep -q '^dm5|case=fatal|' "$runtime_out"; then
    then_failed "DM5 runtime Then: the caller reported a fatal observation" \
      "record=[$(grep '^dm5|case=fatal|' "$runtime_out" | head -n 1)]"
  fi
  local expected_cases=(plain ascribed discard callback childErr tryChildErr rethrowChildErr \
    opSendChildFail abortReady abortParked finSuccess finChildErr finParentFail \
    nonadj multiUse escape mention passedCell explicitAwait \
    parityValueCompiled parityValueReference parityErrCompiled parityErrReference)
  local runtime_lines_count
  runtime_lines_count=$(wc -l <"$runtime_out" | tr -d ' ')
  [ "$runtime_lines_count" -eq "${#expected_cases[@]}" ] ||
    then_failed "DM5 runtime Then: expected ${#expected_cases[@]} named records, got $runtime_lines_count" \
      "stdout=[$(head -n 30 "$runtime_out")]"
  local caseId
  for caseId in "${expected_cases[@]}"; do
    dm5_unique "$runtime_out" "$caseId" >/dev/null ||
      then_failed "DM5 runtime Then: expected exactly one required case record" "case=$caseId"
  done

  dm5_need "$runtime_out" plain channel ok
  dm5_need "$runtime_out" plain result ok:17
  dm5_need "$runtime_out" plain ran 1
  dm5_need "$runtime_out" plain after 1
  dm5_need "$runtime_out" plain tidCount 2
  dm5_need "$runtime_out" plain tidMatch yes
  dm5_need "$runtime_out" ascribed channel ok
  dm5_need "$runtime_out" ascribed result ok:18
  dm5_need "$runtime_out" ascribed ran 1
  dm5_need "$runtime_out" ascribed after 1
  dm5_need "$runtime_out" ascribed tidCount 2
  dm5_need "$runtime_out" ascribed tidMatch yes
  dm5_need "$runtime_out" discard channel ok
  dm5_need "$runtime_out" discard result 5
  dm5_need "$runtime_out" discard ran 1
  dm5_need "$runtime_out" discard after 1
  dm5_need "$runtime_out" discard tidCount 2
  dm5_need "$runtime_out" discard tidMatch yes
  dm5_need "$runtime_out" callback channel ok
  dm5_need "$runtime_out" callback result ok:20
  dm5_need "$runtime_out" callback ran 1
  dm5_need "$runtime_out" callback after 1
  dm5_need "$runtime_out" callback tidCount 2
  dm5_need "$runtime_out" callback tidMatch yes
  dm5_need "$runtime_out" childErr channel ok
  dm5_need "$runtime_out" childErr result error:userError:dm5-child-error
  dm5_need "$runtime_out" childErr errText dm5-child-error
  dm5_need "$runtime_out" childErr ran 1
  dm5_need "$runtime_out" childErr after 1
  dm5_need "$runtime_out" tryChildErr channel ok
  dm5_need "$runtime_out" tryChildErr result error:userError:dm5-try-child-error
  dm5_need "$runtime_out" tryChildErr errText dm5-try-child-error
  dm5_need "$runtime_out" tryChildErr ran 1
  dm5_need "$runtime_out" tryChildErr after 1
  dm5_need "$runtime_out" tryChildErr handlers 0
  dm5_need "$runtime_out" rethrowChildErr channel ok
  dm5_need "$runtime_out" rethrowChildErr result 42
  dm5_need "$runtime_out" rethrowChildErr ran 1
  dm5_need "$runtime_out" rethrowChildErr handlers 1
  dm5_need "$runtime_out" rethrowChildErr caught dm5-rethrow-child-error
  dm5_need "$runtime_out" opSendChildFail channel ok
  dm5_need "$runtime_out" opSendChildFail result error:userError:dm5-op-child-fail
  dm5_need "$runtime_out" opSendChildFail errText dm5-op-child-fail
  dm5_need "$runtime_out" opSendChildFail ran 1
  dm5_need "$runtime_out" opSendChildFail after 1
  dm5_need "$runtime_out" abortReady abortCount 1
  dm5_need "$runtime_out" abortReady abortKind userError
  dm5_need "$runtime_out" abortReady abortText dm5-abort-ready
  dm5_need "$runtime_out" abortReady doneCount 0
  dm5_need "$runtime_out" abortReady failCount 0
  dm5_need "$runtime_out" abortReady after 0
  dm5_need "$runtime_out" abortReady ran 1
  dm5_need "$runtime_out" abortReady fin 1
  dm5_need "$runtime_out" abortReady finAtSettle 1
  dm5_need "$runtime_out" abortParked abortCount 1
  dm5_need "$runtime_out" abortParked abortKind userError
  dm5_need "$runtime_out" abortParked abortText dm5-abort-parked
  dm5_need "$runtime_out" abortParked doneCount 0
  dm5_need "$runtime_out" abortParked failCount 0
  dm5_need "$runtime_out" abortParked after 0
  dm5_need "$runtime_out" abortParked ran 1
  dm5_need "$runtime_out" abortParked fin 1
  dm5_need "$runtime_out" abortParked finAtSettle 1
  dm5_need "$runtime_out" abortParked released yes
  dm5_need "$runtime_out" finSuccess doneText ok:29
  dm5_need "$runtime_out" finSuccess doneCount 1
  dm5_need "$runtime_out" finSuccess failCount 0
  dm5_need "$runtime_out" finSuccess abortCount 0
  dm5_need "$runtime_out" finSuccess fin 1
  dm5_need "$runtime_out" finSuccess finAtSettle 1
  dm5_need "$runtime_out" finSuccess ran 1
  dm5_need "$runtime_out" finSuccess after 1
  dm5_need "$runtime_out" finSuccess tidCount 2
  dm5_need "$runtime_out" finSuccess tidMatch yes
  dm5_need "$runtime_out" finChildErr doneText error:userError:dm5-final-child-error
  dm5_need "$runtime_out" finChildErr doneCount 1
  dm5_need "$runtime_out" finChildErr failCount 0
  dm5_need "$runtime_out" finChildErr abortCount 0
  dm5_need "$runtime_out" finChildErr fin 1
  dm5_need "$runtime_out" finChildErr finAtSettle 1
  dm5_need "$runtime_out" finChildErr ran 1
  dm5_need "$runtime_out" finChildErr after 1
  dm5_need "$runtime_out" finParentFail failText userError:dm5-parent-fail
  dm5_need "$runtime_out" finParentFail doneCount 0
  dm5_need "$runtime_out" finParentFail failCount 1
  dm5_need "$runtime_out" finParentFail abortCount 0
  dm5_need "$runtime_out" finParentFail fin 1
  dm5_need "$runtime_out" finParentFail finAtSettle 1
  dm5_need "$runtime_out" finParentFail ran 1
  dm5_need "$runtime_out" finParentFail after 1
  dm5_need "$runtime_out" nonadj channel ok
  dm5_need "$runtime_out" nonadj result ok:31
  dm5_need "$runtime_out" nonadj ran 1
  dm5_need "$runtime_out" nonadj after 1
  dm5_need "$runtime_out" multiUse channel ok
  dm5_need "$runtime_out" multiUse left ok:37
  dm5_need "$runtime_out" multiUse right ok:37
  dm5_need "$runtime_out" multiUse ran 1
  dm5_need "$runtime_out" multiUse after 2
  dm5_need "$runtime_out" escape channel ok
  dm5_need "$runtime_out" escape value 41
  dm5_need "$runtime_out" escape later ok:41
  dm5_need "$runtime_out" escape ran 1
  dm5_need "$runtime_out" escape after 1
  dm5_need "$runtime_out" mention channel ok
  dm5_need "$runtime_out" mention result ok:43
  dm5_need "$runtime_out" mention ran 1
  dm5_need "$runtime_out" mention after 1
  dm5_need "$runtime_out" passedCell channel ok
  dm5_need "$runtime_out" passedCell result ok:47
  dm5_need "$runtime_out" passedCell after 1
  dm5_need "$runtime_out" explicitAwait channel ok
  dm5_need "$runtime_out" explicitAwait result 53
  dm5_need "$runtime_out" explicitAwait ran 1
  dm5_need "$runtime_out" parityValueCompiled channel ok
  dm5_need "$runtime_out" parityValueCompiled outcome ok:17
  dm5_need "$runtime_out" parityValueReference channel ok
  dm5_need "$runtime_out" parityValueReference outcome ok:17
  local parity_compiled parity_reference
  parity_compiled="$(dm5_val "$runtime_out" parityValueCompiled outcome)"
  parity_reference="$(dm5_val "$runtime_out" parityValueReference outcome)"
  [ "$parity_compiled" = "$parity_reference" ] ||
    then_failed "DM5 parity Then: compiled and reference value outcomes differ" \
      "compiled=[$parity_compiled]" "reference=[$parity_reference]"
  dm5_need "$runtime_out" parityErrCompiled channel ok
  dm5_need "$runtime_out" parityErrCompiled outcome error:userError:dm5-parity-error
  dm5_need "$runtime_out" parityErrCompiled handlers 0
  dm5_need "$runtime_out" parityErrReference channel ok
  dm5_need "$runtime_out" parityErrReference outcome error:userError:dm5-parity-error
  dm5_need "$runtime_out" parityErrReference handlers 0
  parity_compiled="$(dm5_val "$runtime_out" parityErrCompiled outcome)"
  parity_reference="$(dm5_val "$runtime_out" parityErrReference outcome)"
  [ "$parity_compiled" = "$parity_reference" ] ||
    then_failed "DM5 parity Then: compiled and reference typed-failure outcomes differ" \
      "compiled=[$parity_compiled]" "reference=[$parity_reference]"

  local marker_line_count count
  marker_line_count=$(wc -l <"$runtime_err" | tr -d ' ')
  [ "$marker_line_count" -eq 1 ] ||
    then_failed "DM5 non-adjacent Then: expected exactly one intervening marker line, got $marker_line_count" \
      "stderr=[$(head -n 20 "$runtime_err")]"
  count=$(grep -Fxc 'dm5mark|tag=nonadj' "$runtime_err" || true)
  [ "$count" -eq 1 ] ||
    then_failed "DM5 non-adjacent Then: intervening marker occurred $count times, expected 1" \
      "stderr=[$(head -n 20 "$runtime_err")]"
  if grep -Ev '^dm5mark\|tag=nonadj$' "$runtime_err" >/dev/null 2>&1; then
    then_failed "DM5 non-adjacent Then: unexpected non-marker stderr output" \
      "stderr=[$(head -n 10 "$runtime_err")]"
  fi

  # Pinned-body collapsed arms and stopped-owner arm through the same-host loopback handler.
  dm_run_pinned_generic DM5 "$tmp/dm3caller" dm5 dm5-pinned-value
  dm_run_pinned_generic DM5 "$tmp/dm3caller" dm5 dm5-pinned-fail
  dm_run_pinned_generic DM5 "$tmp/dm3caller" dm5 dm5-pinned-stop
  local out h c jt cs aseq cr ts
  out="$tmp/dm5-pinned-value.out"
  if grep -Eq '^dm5\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM5 pinnedValue Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm5\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  h="$(dm5_nat_field "$out" pinnedValue handlerTid)"
  c="$(dm5_nat_field "$out" pinnedValue childTid)"
  jt="$(dm5_val "$out" pinnedValue joinTid)"
  [ "$jt" = "$h" ] ||
    then_failed "DM5 pinnedValue Then: the join continuation did not run on the owner-lane handler thread" \
      "joinTid=$jt, handlerTid=$h"
  [ "$c" != "$h" ] ||
    then_failed "DM5 pinnedValue Then: the child did not run on a distinct carrier" \
      "childTid=$c, handlerTid=$h"
  dm5_need "$out" pinnedValue childCount 1
  dm5_need "$out" pinnedValue joinCount 1
  dm5_need "$out" pinnedValue tidCount 2
  dm5_need "$out" pinnedValue tidMatch yes
  dm5_need "$out" pinnedValue valChannel ok
  dm5_need "$out" pinnedValue valOutcome ok:23
  dm5_need "$out" pinnedValue valError none
  dm5_need "$out" pinnedValue finAtSettle 1
  dm5_need "$out" pinnedValue fin 1
  dm5_need "$out" pinnedValue doneCount 1
  dm5_need "$out" pinnedValue failCount 0
  dm5_need "$out" pinnedValue abortCount 0

  out="$tmp/dm5-pinned-fail.out"
  if grep -Eq '^dm5\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM5 pinnedFail Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm5\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  h="$(dm5_nat_field "$out" pinnedFail handlerTid)"
  c="$(dm5_nat_field "$out" pinnedFail childTid)"
  jt="$(dm5_val "$out" pinnedFail joinTid)"
  [ "$jt" = "$h" ] ||
    then_failed "DM5 pinnedFail Then: the join continuation did not run on the owner-lane handler thread" \
      "joinTid=$jt, handlerTid=$h"
  [ "$c" != "$h" ] ||
    then_failed "DM5 pinnedFail Then: the child did not run on a distinct carrier" \
      "childTid=$c, handlerTid=$h"
  dm5_need "$out" pinnedFail childCount 1
  dm5_need "$out" pinnedFail joinCount 1
  dm5_need "$out" pinnedFail tidCount 2
  dm5_need "$out" pinnedFail tidMatch yes
  dm5_need "$out" pinnedFail valChannel ok
  dm5_need "$out" pinnedFail valOutcome error:userError:dm5-pinned-error
  dm5_need "$out" pinnedFail valError none
  dm5_need "$out" pinnedFail finAtSettle 1
  dm5_need "$out" pinnedFail fin 1
  dm5_need "$out" pinnedFail doneCount 1
  dm5_need "$out" pinnedFail failCount 0
  dm5_need "$out" pinnedFail abortCount 0

  out="$tmp/dm5-pinned-stop.out"
  if grep -Eq '^dm5\|case=(fatal|routeError)\|' "$out"; then
    then_failed "DM5 pinnedStop Then: the route reported a fatal observation" \
      "record=[$(grep -E '^dm5\|case=(fatal|routeError)\|' "$out" | head -n 1)]"
  fi
  h="$(dm5_nat_field "$out" pinnedStop handlerTid)"
  local at
  at="$(dm5_nat_field "$out" pinnedStop abortTid)"
  [ "$at" = "$h" ] ||
    then_failed "DM5 pinnedStop Then: the parent abort destination did not run on the owner-lane thread" \
      "abortTid=$at, handlerTid=$h"
  c="$(dm5_nat_field "$out" pinnedStop childTid)"
  [ "$c" != "$h" ] ||
    then_failed "DM5 pinnedStop Then: the gated child did not run on the second executor's distinct carrier" \
      "childTid=$c, handlerTid=$h"
  local cleanup_tid
  cleanup_tid="$(dm5_val "$out" pinnedStop cleanupTid)"
  [ "$cleanup_tid" = "$h" ] ||
    then_failed "DM5 pinnedStop Then: cleanup did not run on the owner-lane thread" \
      "cleanupTid=$cleanup_tid, handlerTid=$h"
  cs="$(dm5_nat_field "$out" pinnedStop cleanupSeq)"
  aseq="$(dm5_nat_field "$out" pinnedStop abortSettleSeq)"
  [ "$cs" -lt "$aseq" ] ||
    then_failed "DM5 pinnedStop Then: cleanup did not run before abort settlement" \
      "cleanupSeq=$cs, abortSettleSeq=$aseq"
  [ -n "$(dm5_val "$out" pinnedStop abortReason)" ] ||
    then_failed "DM5 pinnedStop Then: the abort reason was empty"
  dm5_need "$out" pinnedStop abortReasonKind userError
  dm5_need "$out" pinnedStop abortCount 1
  dm5_need "$out" pinnedStop abortCountAfterChild 1
  dm5_need "$out" pinnedStop cleanupRunCount 1
  dm5_need "$out" pinnedStop cleanupRunCountAfterChild 1
  dm5_need "$out" pinnedStop childTidCount 2
  dm5_need "$out" pinnedStop childTidMatch yes
  dm5_need "$out" pinnedStop childCount 1
  dm5_need "$out" pinnedStop handlerClosedCount 1
  dm5_need "$out" pinnedStop handlerClosedKind userError
  dm5_need "$out" pinnedStop routeSettledCount 1
  dm5_need "$out" pinnedStop callerActionCount 0
  dm5_need "$out" pinnedStop lateCallerActionCount 0
  dm5_need "$out" pinnedStop joinTid none
  dm5_need "$out" pinnedStop lateChildCompletionCount 1
  dm5_need "$out" pinnedStop resultChannel exceptValue
  dm5_need "$out" pinnedStop closed yes
  dm5_need "$out" pinnedStop error none

  # Structural direct-lowering assertions (the red at the pre-item revision).
  local struct_lines
  struct_lines=$(grep -c '^dm5struct|' "$probe_out" || true)
  [ "$struct_lines" -eq 27 ] ||
    then_failed "DM5 structural Then: expected 27 probe structural records, got $struct_lines"
  local probe
  for probe in dm5Plain dm5Ascribed dm5Discard dm5CallbackHost dm5Final \
    dm5ChildErr dm5TryChildErr dm5RethrowChildErr dm5OpFailParent \
    dm5AbortParent dm5FinalChildErr dm5FinalParentFail; do
    dm5_check_collapsed "$probe" plain
  done
  for probe in dm5Pinned dm5PinnedFail dm5PinnedStop; do
    dm5_check_collapsed "$probe" pinned
  done
  dm5_check_control dm5Escape 1 0 1 1 0
  dm5_check_control dm5TwoJoins 1 0 1 2 0
  dm5_check_control dm5NonAdjacent 1 0 1 1 0
  dm5_check_control dm5Unbound 1 0 1 0 0
  dm5_check_control dm5MentionAscent 1 0 1 1 0
  dm5_check_control dm5PassedCell 0 0 0 1 0
  dm5_check_explicit dm5ExplicitAwait
}

# --- DM6 — documentation, measurement-record and census pin -----------------------------------

dm6_require_file() {
  local label="$1" file="$2"
  [ -f "$file" ] || then_failed "$label Then: required file is missing" "path=[$file]"
}

dm6_norm() {
  local in="$1" out="$2"
  tr '\n\r\t' '   ' <"$in" | sed 's/  */ /g' >"$out"
}

dm6_has_phrase() {
  local file="$1" phrase="$2"
  [ -f "$file" ] || return 1
  grep -Fq -- "$phrase" "$file"
}

dm6_need_phrase() {
  local label="$1" file="$2" phrase="$3" path="${4:-$2}"
  dm6_has_phrase "$file" "$phrase" ||
    then_failed "$label Then: required documentation phrase is absent" \
      "phrase=[$phrase]" "path=[$path]"
}

dm6_section() { # <file> <exact heading> <stop-regex> <out>
  local file="$1" heading="$2" stop="$3" out="$4"
  [ -r "$file" ] || return 2
  awk -v h="$heading" -v stop="$stop" '
    BEGIN { on = 0; found = 0 }
    $0 == h { on = 1; found = 1; print; next }
    on && $0 ~ stop { exit }
    on { print }
    END { if (!found) exit 3 }
  ' "$file" >"$out"
}

dm6_section_or_fail() {
  local label="$1" file="$2" heading="$3" stop="$4" out="$5" rc
  dm6_section "$file" "$heading" "$stop" "$out"
  rc=$?
  [ "$rc" -eq 0 ] ||
    then_failed "$label Then: required section is absent" \
      "section=[$heading]" "path=[$file]" "rc=$rc"
  [ -s "$out" ] ||
    then_failed "$label Then: required section is empty" \
      "section=[$heading]" "path=[$file]"
}

dm6_paragraph() { # <file> <start-prefix> <out>
  local file="$1" start="$2" out="$3"
  [ -r "$file" ] || return 2
  awk -v start="$start" '
    BEGIN { on = 0; found = 0 }
    !on && index($0, start) == 1 { on = 1; found = 1 }
    on { print; if ($0 == "") exit }
    END { if (!found) exit 3 }
  ' "$file" >"$out"
}

dm6_paragraph_or_fail() {
  local label="$1" file="$2" start="$3" out="$4" rc
  dm6_paragraph "$file" "$start" "$out"
  rc=$?
  [ "$rc" -eq 0 ] ||
    then_failed "$label Then: required paragraph is absent" \
      "paragraph=[$start]" "path=[$file]" "rc=$rc"
  [ -s "$out" ] ||
    then_failed "$label Then: required paragraph is empty" \
      "paragraph=[$start]" "path=[$file]"
}

dm6_fence_bash() { # <file> <out>
  local file="$1" out="$2"
  awk '
    BEGIN { on = 0; count = 0; closed = 0 }
    /^```bash$/ { count++; if (count > 1) exit 4; on = 1; next }
    on && /^```$/ { on = 0; closed = 1; next }
    on { print }
    END { if (count != 1 || closed != 1) exit 3 }
  ' "$file" >"$out"
}

DM6_ERR=""

dm6_check_command_block() { # <block file>; sets DM6_ERR
  local block="$1" out_line out_val for_count done_count
  [ -s "$block" ] || { DM6_ERR="command block is empty"; return 1; }
  grep -Fxq 'M=44d778b720a867b1a10cb6bed5bcd92420621fe7' "$block" || {
    DM6_ERR="missing M=44d778b720a867b1a10cb6bed5bcd92420621fe7 assignment"
    return 1
  }
  out_line="$(grep -E '^out=' "$block" || true)"
  [ -n "$out_line" ] || { DM6_ERR="missing out= assignment"; return 1; }
  [ "$(printf '%s\n' "$out_line" | grep -c '^out=' || true)" -eq 1 ] || {
    DM6_ERR="duplicate out= assignment"
    return 1
  }
  out_val="${out_line#out=}"
  [ -n "$out_val" ] || { DM6_ERR="empty out= assignment"; return 1; }
  case "$out_val" in
    *...* | *…*) DM6_ERR="out= assignment contains an ellipsis placeholder: $out_line"; return 1 ;;
  esac
  case "$out_val" in
    *bench/results/*) DM6_ERR="out= assignment is under bench/results/: $out_line"; return 1 ;;
  esac
  grep -Eq '^[[:space:]]*for op in spawn select channel timer; do$' "$block" || {
    DM6_ERR="missing operator loop over spawn select channel timer"
    return 1
  }
  grep -Eq '^[[:space:]]*for cycle in 1 2 3 4 5; do$' "$block" || {
    DM6_ERR="missing cycle loop over 1 2 3 4 5"
    return 1
  }
  grep -Fq 'if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi' "$block" || {
    DM6_ERR="missing alternating odd/even mode branches"
    return 1
  }
  grep -Fq 'for mode in "${modes[@]}"; do' "$block" || {
    DM6_ERR="missing mode loop over the alternating mode list"
    return 1
  }
  grep -Fq 'bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch --commit "$M" >> "$out"' "$block" || {
    DM6_ERR="missing the exact dispatch command with measured flags"
    return 1
  }
  for_count="$(grep -Ec '^[[:space:]]*for .*; do$' "$block" || true)"
  done_count="$(grep -Ec '^[[:space:]]*done$' "$block" || true)"
  [ "$for_count" -eq 3 ] || { DM6_ERR="expected 3 loop headers, found $for_count"; return 1; }
  [ "$done_count" -eq 3 ] || { DM6_ERR="expected 3 loop terminators, found $done_count"; return 1; }
  return 0
}

dm6_table_parse() { # <table file> <out>
  local file="$1" out="$2"
  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    BEGIN { in_table = 0; rows = 0 }
    !in_table && index($0, "| operator | mode |") == 1 { in_table = 1; next }
    in_table && index($0, "| ---") == 1 { next }
    in_table && substr($0, 1, 1) == "|" {
      line = $0
      sub(/^[ \t]*\|/, "", line)
      sub(/[ \t]*\|[ \t]*$/, "", line)
      n = split(line, f, "|")
      if (n != 7) { printf "BAD|%d|%s\n", n, $0; next }
      for (i = 1; i <= 7; i++) { f[i] = trim(f[i]); gsub(/`/, "", f[i]); f[i] = trim(f[i]) }
      printf "%s|%s|%s|%s|%s|%s|%s\n", f[1], f[2], f[3], f[4], f[5], f[6], f[7]
      rows++
      next
    }
    in_table && substr($0, 1, 1) != "|" { in_table = 0 }
    END { if (rows == 0) exit 3 }
  ' "$file" >"$out"
}

dm6_table_matches() { # <raw table> <expected> <parsed out> <actual-sorted> <expected-sorted>
  local actual="$1" expected="$2" parsed="$3" act_sorted="$4" exp_sorted="$5"
  local diff_out dups
  dm6_table_parse "$actual" "$parsed" || {
    DM6_ERR="table header or rows are absent"
    return 1
  }
  if grep -q '^BAD|' "$parsed"; then
    DM6_ERR="malformed table row: $(grep -m1 '^BAD|' "$parsed")"
    return 1
  fi
  dups="$(cut -d'|' -f1,2 "$parsed" | sort | uniq -d || true)"
  [ -z "$dups" ] || {
    DM6_ERR="duplicate operator/mode rows: $(printf '%s' "$dups" | paste -sd, -)"
    return 1
  }
  sort "$parsed" >"$act_sorted"
  sort "$expected" >"$exp_sorted"
  if ! diff_out="$(diff -u "$exp_sorted" "$act_sorted")"; then
    DM6_ERR="parsed rows differ: $(printf '%s' "$diff_out" | tr '\n' ' ')"
    return 1
  fi
  [ "$(wc -l <"$parsed" | tr -d ' ')" -eq "$(wc -l <"$expected" | tr -d ' ')" ] || {
    DM6_ERR="parsed row count differs"
    return 1
  }
  return 0
}

dm6_sorted_diff() { # <label> <actual> <expected>
  local label="$1" actual="$2" expected="$3"
  local tmpa="$tmp/dm6.sort.actual" tmpe="$tmp/dm6.sort.expected" diff_out
  sort "$actual" >"$tmpa"
  sort "$expected" >"$tmpe"
  if ! diff_out="$(diff -u "$tmpe" "$tmpa")"; then
    DM6_ERR="$label differs: $(printf '%s' "$diff_out" | tr '\n' ' ')"
    return 1
  fi
  return 0
}

dm6_machine_direct_rows() { # <file> <out>; emits name|class
  local file="$1" out="$2"
  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    BEGIN { on = 0; found = 0 }
    $0 == "#### machine-direct" { on = 1; found = 1; next }
    on && /^#### / { exit }
    on && substr($0, 1, 1) == "|" {
      line = $0
      sub(/^[ \t]*\|/, "", line)
      n = split(line, f, "|")
      if (n >= 3) {
        name = trim(f[1]); gsub(/`/, "", name); name = trim(name)
        cls = trim(f[2])
        if (name != "" && name != "Name" && name !~ /^-+$/) print name "|" cls
      }
    }
    END { if (!found) exit 3 }
  ' "$file" >"$out"
}

dm6_async_guide_forms() { # <file> <out>; emits first table column
  local file="$1" out="$2"
  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    /^## The effect set$/ { f = 1; next }
    f && /^## / { exit }
    f && substr($0, 1, 1) == "|" {
      line = $0
      sub(/^[ \t]*\|/, "", line)
      sub(/[ \t]*\|.*$/, "", line)
      line = trim(line)
      if (line == "" || line == "form") next
      if (line ~ /^-+$/) next
      print line
    }
  ' "$file" >"$out"
}

dm6_process_pattern='(^|[^A-Za-z0-9_])(planner|coder|reviewer|contract-runner|conductor|planner-owned|planner-authored|criteria ledger|plan-review|journal|slice|session|workflow|agent://|run-[0-9a-f]{6,})([^A-Za-z0-9_]|$)'

dm6_check_process_free() { # <label> <file>
  local label="$1" file="$2" hits
  hits="$(grep -niE -- "$dm6_process_pattern" "$file" || true)"
  if [ -n "$hits" ]; then
    then_failed "DM6 process-free prose Then: workflow or process vocabulary is present in $label" \
      "path=[$file]" "hits=[$(printf '%s' "$hits" | head -n 3)]"
  fi
}

run_DM6() {
  local design14="docs/design/14-direct-machine-fast-path.md"
  local design12="docs/design/12-machine-spec.md"
  local design07="docs/design/07-compiled-machines.md"
  local guide="docs/async-guide.md"
  local interface="docs/interface.md"
  local decisions="docs/decisions.md"
  local asyncfile="LeanIn/Async.lean"
  local awaitmd="tests/machine-await-contract.md"
  local inlinemd="tests/machine-inlining-contract.md"
  local census_sh="tests/dogfood-census-contract.sh"
  local census_md="tests/dogfood-census-contract.md"
  local d6="$tmp/dm6"
  mkdir -p "$d6" || setup_error "cannot create DM6 scratch directory"

  # --- Detector self-controls (synthetic, no repository content) ---------------------------
  printf 'DM6 valid phrase anchor\n' >"$d6/phrase.valid"
  printf 'DM6 mutated anchor\n' >"$d6/phrase.mutant"
  dm6_has_phrase "$d6/phrase.valid" 'valid phrase anchor' ||
    setup_error "DM6 phrase detector affirmative control failed: a present phrase was not detected"
  if dm6_has_phrase "$d6/phrase.mutant" 'valid phrase anchor'; then
    setup_error "DM6 phrase detector near-miss control failed: an absent phrase was accepted"
  fi
  printf 'dm6|control=phrase-detector|affirmative=hit|absent=detected|near-miss=rejected\n'

  cat >"$d6/table.valid" <<'EOF'
| operator | mode | nsPerOp (ns) | p50 (ns) | p99 (ns) | p999 (ns) | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| spawn | async | 2317 | 1102 | 1933 | 8516 | `44d778b` |
EOF
  printf 'spawn|async|2317|1102|1933|8516|44d778b\n' >"$d6/table.valid.expected"
  dm6_table_matches "$d6/table.valid" "$d6/table.valid.expected" \
    "$d6/table.valid.parsed" "$d6/table.valid.sorted" "$d6/table.expected.sorted" ||
    setup_error "DM6 table-row detector affirmative control failed" "$DM6_ERR"
  sed 's/| 2317 |/| 2318 |/' "$d6/table.valid" >"$d6/table.mutant.value"
  if dm6_table_matches "$d6/table.mutant.value" "$d6/table.valid.expected" \
    "$d6/table.mutant.value.parsed" "$d6/table.mutant.value.sorted" "$d6/table.expected.sorted"; then
    setup_error "DM6 table-row detector near-miss control accepted a mutated value"
  fi
  sed 's/`44d778b`/`d4669d0`/' "$d6/table.valid" >"$d6/table.mutant.commit"
  if dm6_table_matches "$d6/table.mutant.commit" "$d6/table.valid.expected" \
    "$d6/table.mutant.commit.parsed" "$d6/table.mutant.commit.sorted" "$d6/table.expected.sorted"; then
    setup_error "DM6 table-row detector near-miss control accepted a wrong measured-on commit"
  fi
  printf 'dm6|control=table-row-detector|affirmative=accepted|value-near-miss=rejected|commit-near-miss=rejected\n'

  cat >"$d6/block.valid" <<'EOF'
M=44d778b720a867b1a10cb6bed5bcd92420621fe7
out="/tmp/dm6-synthetic.txt"
for op in spawn select channel timer; do
  for cycle in 1 2 3 4 5; do
    if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi
    for mode in "${modes[@]}"; do
      bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch --commit "$M" >> "$out"
    done
  done
done
EOF
  dm6_check_command_block "$d6/block.valid" ||
    setup_error "DM6 command-block detector affirmative control failed" "$DM6_ERR"
  sed 's#out="/tmp/dm6-synthetic.txt"#out=...#' "$d6/block.valid" >"$d6/block.mutant.ellipsis"
  if dm6_check_command_block "$d6/block.mutant.ellipsis"; then
    setup_error "DM6 command-block detector near-miss control accepted out=..."
  fi
  sed 's#out="/tmp/dm6-synthetic.txt"#out=bench/results/machine-fastpath-44d778b.txt#' "$d6/block.valid" >"$d6/block.mutant.path"
  if dm6_check_command_block "$d6/block.mutant.path"; then
    setup_error "DM6 command-block detector near-miss control accepted an out= path under bench/results/"
  fi
  printf 'dm6|control=command-block-detector|affirmative=accepted|ellipsis-near-miss=rejected|bench-results-near-miss=rejected\n'

  cat >"$d6/md.valid" <<'EOF'
#### machine-direct

| Name | Class | Route |
| --- | --- | --- |
| `LeanIn.Async.awaitOp` | machine-direct | recognized by the async classifier. |
EOF
  dm6_machine_direct_rows "$d6/md.valid" "$d6/md.valid.rows"
  printf 'LeanIn.Async.awaitOp|machine-direct\n' >"$d6/md.valid.expected"
  dm6_sorted_diff "machine-direct synthetic valid rows" "$d6/md.valid.rows" "$d6/md.valid.expected" ||
    setup_error "DM6 machine-direct detector affirmative control failed" "$DM6_ERR"
  cp "$d6/md.valid" "$d6/md.mutant"
  printf '| `LeanIn.Runtime.select` | machine-direct | await via Machine.awaitOp push. |\n' >>"$d6/md.mutant"
  dm6_machine_direct_rows "$d6/md.mutant" "$d6/md.mutant.rows"
  if dm6_sorted_diff "machine-direct synthetic mutant rows" "$d6/md.mutant.rows" "$d6/md.valid.expected"; then
    setup_error "DM6 machine-direct detector near-miss control accepted an added Runtime.select row"
  fi
  printf 'dm6|control=machine-direct-row-detector|affirmative=accepted|select-row-near-miss=rejected\n'

  printf '%s\n' 'row-one|class' >"$d6/fp.one"
  printf '%s\n' 'row-one|class' 'row-two|class' >"$d6/fp.two"
  [ "$(sha256sum "$d6/fp.one" | awk '{print $1}')" != "$(sha256sum "$d6/fp.two" | awk '{print $1}')" ] ||
    setup_error "DM6 table-fingerprint detector near-miss control did not distinguish an added row"
  printf 'dm6|control=table-fingerprint-detector|affirmative=stable|near-miss=changed\n'

  # --- Existing evaluation, anchors and historical controls (present before and after) -------
  dm6_require_file "DM6 legacy design chapter 14 anchor" "$design14"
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
    dm6_need_phrase "DM6 legacy design chapter 14 anchor" "$design14" "$needle" "$design14"
  done
  dm6_need_phrase "DM6 legacy design chapter 14 link" "$design14" \
    'bench/results/machine-fastpath-d4669d0.txt' "$design14"
  dm6_need_phrase "DM6 legacy design chapter 14 link" "$design14" \
    'bench/results/campaign-d4669d0.md' "$design14"

  dm6_section_or_fail "DM6 legacy benchmark evaluation" "$design14" \
    '## Benchmark evaluation' '^## ' "$d6/eval.sec"
  dm6_section_or_fail "DM6 legacy benchmark evaluation" "$d6/eval.sec" \
    '### Median-of-5 results' '^### |^## ' "$d6/eval.table"
  cat >"$d6/d4669d0.expected" <<'EOF'
spawn|async|2769|1393|2134|14418|d4669d0
spawn|cps|5150|3606|8406|27983|d4669d0
spawn|direct|2266|1102|1834|6813|d4669d0
select|async|1798|1092|4248|10109|d4669d0
select|cps|2033|962|3266|6171|d4669d0
select|direct|517|40|130|221|d4669d0
channel|async|1470|511|3947|6773|d4669d0
channel|cps|1385|231|2254|3807|d4669d0
channel|direct|557|80|151|531|d4669d0
timer|async|2591|1823|2876|16582|d4669d0
timer|cps|2645|1994|3056|7364|d4669d0
timer|direct|2166|1654|2585|6071|d4669d0
EOF
  dm6_table_matches "$d6/eval.table" "$d6/d4669d0.expected" \
    "$d6/eval.parsed" "$d6/eval.actual.sorted" "$d6/eval.expected.sorted" ||
    then_failed "DM6 legacy benchmark evaluation Then: historical d4669d0 table rows differ" "$DM6_ERR"
  printf 'dm6|control=design14-anchors|status=ok\n'
  printf 'dm6|control=historical-d4669d0-rows|rows=12|status=ok\n'

  dm6_require_file "DM6 historical decision register" "$decisions"
  local h33 h36 h38
  h33='### D33 — Effect naming is awaitability-visible: plain verbs, machine-direct `_Raw` leaves, and CPS-only `WithCompletion` forms.'
  h36='### D36 — The Task.Sync hot state and waiter storage are a native C core behind private externs; public operations stay in Lean.'
  h38='### D38 — A backend-neutral lower-layer runtime contract and pure Lean protocol model define the seams a later cleanroom native layer must satisfy.'
  grep -Fxq -- "$h33" "$decisions" ||
    then_failed "DM6 historical decisions Then: D33 heading is missing or changed"
  grep -Fxq -- "$h36" "$decisions" ||
    then_failed "DM6 historical decisions Then: D36 heading is missing or changed"
  grep -Fxq -- "$h38" "$decisions" ||
    then_failed "DM6 historical decisions Then: D38 heading is missing or changed"
  dm6_need_phrase "DM6 historical decisions" "$decisions" \
    '**Convention.** The public effect surface is named by how a form can be awaited.' "$decisions"
  dm6_need_phrase "DM6 historical decisions" "$decisions" 'leanin-core/c/sync_core.c' "$decisions"
  dm6_need_phrase "DM6 historical decisions" "$decisions" \
    'docs/design/13-runtime-contract.md' "$decisions"
  printf 'dm6|control=decisions-historical-register|d33=present|d36=present|d38=present\n'

  dm6_require_file "DM6 interface page" "$interface"
  dm6_need_phrase "DM6 interface page" "$interface" '82 concrete rows over MT01–MT48' "$interface"
  awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
    "$interface" >"$d6/interface.table"
  local if_sha if_headings if_rows
  if_sha="$(sha256sum "$d6/interface.table" | awk '{print $1}')"
  if_headings="$(grep -c '^#### ' "$d6/interface.table" || true)"
  if_rows="$(grep -c '^| ' "$d6/interface.table" || true)"
  [ "$if_sha" = '2754ca43138afae9c2a2b74b1cc068535663e1f64e97c4144dee2ae18b16be4f' ] ||
    then_failed "DM6 interface awaitability table Then: class/row region changed" \
      "sha256=$if_sha" "expected_sha256=2754ca43138afae9c2a2b74b1cc068535663e1f64e97c4144dee2ae18b16be4f"
  [ "$if_headings" -eq 10 ] ||
    then_failed "DM6 interface awaitability table Then: expected 10 class headings, got $if_headings"
  [ "$if_rows" -eq 701 ] ||
    then_failed "DM6 interface awaitability table Then: expected 701 table lines, got $if_rows"
  for needle in '#### machine-op' '#### machine-direct' '#### cps-only' '#### io'; do
    grep -Fxq -- "$needle" "$d6/interface.table" ||
      then_failed "DM6 interface awaitability table Then: required class heading is absent" "heading=[$needle]"
  done
  dm6_machine_direct_rows "$interface" "$d6/interface.machine-direct"
  cat >"$d6/interface.machine-direct.expected" <<'EOF'
LeanIn.Async.Machine.awaitOp|machine-direct
LeanIn.Async.Op.close|machine-direct
LeanIn.Async.Op.read|machine-direct
LeanIn.Async.Op.send|machine-direct
LeanIn.Async.Op.sendAll|machine-direct
LeanIn.Async.awaitOp|machine-direct
LeanIn.Runtime.Io.acceptRaw|machine-direct
LeanIn.Runtime.Io.closeRaw|machine-direct
LeanIn.Runtime.Io.recvRaw|machine-direct
LeanIn.Runtime.Io.recvStallRaw|machine-direct
LeanIn.Runtime.Io.recvTimeoutRaw|machine-direct
LeanIn.Runtime.Io.sendAllRaw|machine-direct
LeanIn.Runtime.Io.sendRaw|machine-direct
LeanIn.Runtime.Io.sleepRaw|machine-direct
LeanIn.Runtime.RawCell.await|machine-direct
LeanIn.Runtime.RawCell.new|machine-direct
LeanIn.Runtime.RawCell.resolve|machine-direct
LeanIn.Runtime.VM.runAsync|machine-direct
LeanIn.Runtime.selectRaw|machine-direct
LeanIn.Runtime.timeoutRaw|machine-direct
LeanIn.Runtime.timerRaw|machine-direct
EOF
  dm6_sorted_diff "machine-direct row set" "$d6/interface.machine-direct" \
    "$d6/interface.machine-direct.expected" ||
    then_failed "DM6 interface awaitability table Then: machine-direct row set differs from the 21 existing rows" "$DM6_ERR"
  awk '/^## 9\. Refusal messages/{f=1} f && /^\| MT/{print}' "$interface" >"$d6/interface.mt"
  local mt_rows mt_sha
  mt_rows="$(wc -l <"$d6/interface.mt" | tr -d ' ')"
  mt_sha="$(sha256sum "$d6/interface.mt" | awk '{print $1}')"
  [ "$mt_rows" -eq 82 ] ||
    then_failed "DM6 interface refusal table Then: expected 82 MT rows, got $mt_rows"
  [ "$mt_sha" = '1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719' ] ||
    then_failed "DM6 interface refusal table Then: MT refusal rows changed" \
      "sha256=$mt_sha" "expected_sha256=1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719"
  printf 'dm6|control=interface-awaitability-table|rows=%s|classes=%s|sha256=%s|status=ok\n' \
    "$if_rows" "$if_headings" "$if_sha"
  printf 'dm6|control=interface-machine-direct|rows=21|status=ok\n'
  printf 'dm6|control=interface-refusal-table|rows=%s|sha256=%s|status=ok\n' "$mt_rows" "$mt_sha"

  # --- 1. Design chapter 14 — implemented status and closed scope ----------------------------
  dm6_section_or_fail "DM6 design chapter 14 implemented status" "$design14" \
    '## Implemented lowering (M227)' '^## ' "$d6/impl.sec"
  dm6_section_or_fail "DM6 design chapter 14 measurement section" "$design14" \
    '## M227 measurement on 44d778b' '^## ' "$d6/m227.sec"
  dm6_section_or_fail "DM6 design chapter 14 contract scope" "$design14" \
    '## What is contract and what is not' '^## ' "$d6/contract.sec"
  dm6_norm "$design14" "$d6/d14.norm"
  dm6_norm "$d6/impl.sec" "$d6/impl.norm"
  dm6_norm "$d6/contract.sec" "$d6/contract.norm"
  for needle in \
    'no authoring syntax' \
    'no public API' \
    'effect verb' \
    'awaitability table row' \
    'classifier-recognized top-level name' \
    'generated declaration name' \
    'CPS (`EAsync`/`Task`)/reference semantics are unchanged' \
    'VM interpreter' \
    'LeanIn/Runtime/VM.lean' \
    'LeanIn/Task/Sync.lean' \
    'native sync core' \
    'parked native waiter' \
    'standalone timer lowering' \
    'unimplemented and deferred'; do
    dm6_need_phrase "DM6 design chapter 14 implemented status" "$d6/d14.norm" "$needle" "$design14"
  done
  dm6_need_phrase "DM6 design chapter 14 implementation scope" "$d6/impl.norm" \
    'adds no public declaration, public type, attribute, effect verb, awaitability table row, classifier-recognized top-level name or generated declaration name' "$design14"
  dm6_need_phrase "DM6 design chapter 14 contract scope" "$d6/contract.norm" \
    'implemented by M227' "$design14"
  dm6_need_phrase "DM6 design chapter 14 contract scope" "$d6/contract.norm" \
    'parked native waiter descriptor' "$design14"
  dm6_need_phrase "DM6 design chapter 14 contract scope" "$d6/contract.norm" \
    'standalone timer lowering remain unimplemented and deferred' "$design14"
  dm6_need_phrase "DM6 design chapter 14 contract scope" "$d6/contract.norm" \
    '`selectRaw` keeps its existing lowering' "$design14"
  dm6_need_phrase "DM6 design chapter 14 contract scope" "$d6/contract.norm" \
    'CPS/reference semantics are unchanged' "$design14"
  dm6_need_phrase "DM6 design chapter 14 contract scope" "$d6/contract.norm" \
    'not a threshold contract' "$design14"
  dm6_need_phrase "DM6 design chapter 14 contract scope" "$d6/contract.norm" \
    'apply to every number in' "$design14"
  printf 'dm6|design14|implemented=present|measurement=present|scope=closed\n'

  # --- 2. Design chapter 14 — M227 measurement provenance and command ------------------------
  dm6_section_or_fail "DM6 design chapter 14 measurement provenance" "$d6/m227.sec" \
    '### Provenance and command' '^### |^## ' "$d6/prov.sec"
  dm6_norm "$d6/prov.sec" "$d6/prov.norm"
  for needle in \
    '44d778b720a867b1a10cb6bed5bcd92420621fe7' \
    '44d778b' \
    '2026-12-17' \
    'guanyin' \
    '6.18.67' \
    'Ryzen 9 7950X3D' \
    '32' \
    '--pin-cpus none' \
    '5.04-5.24 / 7.28-7.39 / 6.57-6.59' \
    '--scenario machine-fastpath' \
    '--iterations 1000' \
    '--repeats 1' \
    '--binary .lake/build/bin/perfDispatch' \
    '--commit 44d778b720a867b1a10cb6bed5bcd92420621fe7' \
    '60 raw records' \
    '5 interleaved cycles' \
    '`async cps direct` on odd cycles, `direct cps async` on even cycles' \
    'raw 60-line stream' \
    'not committed under `bench/results/`'; do
    dm6_need_phrase "DM6 design chapter 14 measurement provenance" "$d6/prov.norm" "$needle" "$design14"
  done
  dm6_fence_bash "$d6/prov.sec" "$d6/loop.block" ||
    then_failed "DM6 design chapter 14 measurement command Then: spoken 5-cycle loop block is absent or not uniquely fenced" \
      "path=[$design14]"
  dm6_check_command_block "$d6/loop.block" ||
    then_failed "DM6 design chapter 14 measurement command Then: displayed loop command is not reproducible as required" \
      "$DM6_ERR"
  if compgen -G "bench/results/*44d778b*" >/dev/null 2>&1; then
    then_failed "DM6 design chapter 14 measurement command Then: the M227 raw stream was added under bench/results/" \
      "matches=[$(compgen -G 'bench/results/*44d778b*' | tr '\n' ' ')]"
  fi
  local out_assignment
  out_assignment="$(grep -E '^out=' "$d6/loop.block" | head -n 1)"
  printf 'dm6|measurement-command|commit=44d778b720a867b1a10cb6bed5bcd92420621fe7|cycles=5|out=%s|placeholder=absent|status=ok\n' \
    "$out_assignment"

  # --- 3. Design chapter 14 — all 12 measured rows bound to the commit -----------------------
  dm6_section_or_fail "DM6 design chapter 14 measured rows" "$d6/m227.sec" \
    '### Median-of-5 results' '^### |^## ' "$d6/m227.table"
  cat >"$d6/m227.expected" <<'EOF'
spawn|async|2317|1102|1933|8516|44d778b
spawn|cps|4880|3517|5460|21031|44d778b
spawn|direct|2265|1142|1934|14808|44d778b
select|async|473|90|160|310|44d778b
select|cps|2079|942|3457|10580|44d778b
select|direct|498|50|121|160|44d778b
channel|async|558|101|330|511|44d778b
channel|cps|1278|221|2495|4539|44d778b
channel|direct|473|70|140|521|44d778b
timer|async|2437|1833|3176|7304|44d778b
timer|cps|2775|1944|3357|13867|44d778b
timer|direct|2271|1654|3326|7704|44d778b
EOF
  dm6_table_matches "$d6/m227.table" "$d6/m227.expected" \
    "$d6/m227.parsed" "$d6/m227.actual.sorted" "$d6/m227.expected.sorted" ||
    then_failed "DM6 design chapter 14 measured rows Then: the 12 operator x mode rows do not match the recorded values and commit" \
      "$DM6_ERR"
  [ "$(wc -l <"$d6/m227.parsed" | tr -d ' ')" -eq 12 ] ||
    then_failed "DM6 design chapter 14 measured rows Then: expected exactly 12 rows"
  local row op mode ns p50 p99 p999 measured
  while IFS='|' read -r op mode ns p50 p99 p999 measured; do
    printf 'dm6|row=operator:%s|mode=%s|nsPerOp=%s|p50=%s|p99=%s|p999=%s|measured_on=%s\n' \
      "$op" "$mode" "$ns" "$p50" "$p99" "$p999" "$measured"
  done <"$d6/m227.actual.sorted"

  # --- 4. Design chapter 14 — observations and measurement limits ----------------------------
  dm6_section_or_fail "DM6 design chapter 14 observations and limits" "$d6/m227.sec" \
    '### Observations and limits' '^### |^## ' "$d6/obs.sec"
  dm6_norm "$d6/obs.sec" "$d6/obs.norm"
  for needle in \
    'async spawn p50 `1102` vs direct `1142`' \
    'async channel p50 `101` vs direct `70`' \
    'async select p50 `90` vs direct `50`' \
    'async timer p50 `1833` vs direct `1654`' \
    'not thresholds' \
    'no ratio, percentage, speedup target or fixed-worker claim is asserted' \
    'one local host, one carrier and one commit' \
    '2.92-3.00 / 3.93-3.98 / 4.62-4.64' \
    'illustrative rather than paired over time' \
    'does not measure parked, cancellation or closed paths' \
    'select/cell registration overhead' \
    'HarnessClock' \
    'runVirtual' \
    'perfstat' \
    'callgrind' \
    'raw stream is not committed in this repository' \
    'spawn is collapsed to the existing' \
    'spawnAwait' \
    'direct continuation' \
    'channel uses the ready' \
    'trySend' \
    'tryRecv' \
    'select uses the ready-first' \
    'Task.Join.value?' \
    'Timer is unchanged because no standalone timer lowering is implemented'; do
    dm6_need_phrase "DM6 design chapter 14 observations and limits" "$d6/obs.norm" "$needle" "$design14"
  done
  printf 'dm6|observations|spawn=1102/1142|channel=101/70|select=90/50|timer=1833/1654|limits=ok|compiled-arm=ok\n'

  # --- 5. Design chapter 14 — implementation limits ------------------------------------------
  for needle in \
    'existing generic op-operand resolution' \
    'bound to fresh locals once' \
    'Channel.trySend' \
    'Channel.tryRecv' \
    'Mutex.tryLock' \
    'Semaphore.tryAcquire' \
    'SendResult' \
    'RecvResult α' \
    'Unit' \
    '.full' \
    '.empty' \
    '`false`' \
    'Machine.awaitOp' \
    'PinnedConn.route' \
    'awaitOp' \
    'timeoutRaw' \
    'body-element type infers `Unit` for mutex/semaphore' \
    'Push, `arm` and `arms` are bound once' \
    'arm :: arms' \
    'Task.Join.value?' \
    '.cell' \
    '.timer' \
    'skipped' \
    'executor-delivered fire' \
    'Runtime.select' \
    'registers, withdraws and claims nothing' \
    'selectRaw' \
    'Standalone timer lowering is not implemented' \
    'timer arms are not synchronously ready-scanned' \
    'simple non-anonymous cell binder' \
    'same item list and `try` extent' \
    'single-use and non-escaping' \
    'spawnAwaitWithAbort' \
    'No completion cell is created' \
    'RawCell.new' \
    'RawCell.await' \
    'RawCell.resolve' \
    'spawnWithAbort' \
    '.ok v' \
    '.error e' \
    'Except ε R' \
    'stays an `.error` **value**' \
    '__asyncAbort' \
    'commitStart2' \
    'rfl' \
    'RawCell (Except ε R)' \
    'Explicit `Foo.spawnAwait` lowering is unchanged' \
    'Escaping or stored handles' \
    'two joins' \
    'multi-use' \
    'unbound or anonymous' \
    'non-adjacent' \
    'MA5/MA10' \
    'join ascription mentioning the cell' \
    'current owner-lane step' \
    'no public declaration' \
    'generated declaration name'; do
    dm6_need_phrase "DM6 design chapter 14 implementation limits" "$d6/impl.norm" "$needle" "$design14"
  done
  printf 'dm6|implemented-limits|ready-channel-sync=ok|select-limits=ok|collapse-shapes=ok|pinned=ok|no-new-surface=ok\n'

  # --- 6. Design chapter 12 — select classifier and spawn+join collapse ----------------------
  dm6_require_file "DM6 design chapter 12" "$design12"
  dm6_norm "$design12" "$d6/d12.norm"
  for needle in \
    'is not a top-level compiler form and is not added to the classifier-recognized top-level name set' \
    '15 `Runtime` names and 6 `Async` names' \
    'recognized internally by the existing generic op-operand resolution' \
    'scans `arm :: arms` in list order in-step with the public `Task.Join.value?` over the `.cell` arms' \
    'skips `.timer` arms because a timer becomes ready only through its executor-delivered fire, so an earlier timer does not beat an already-resolved later cell' \
    'falls back to the existing `Runtime.select` wrapper on the same bound operands through `Machine.awaitOp` (non-pinned) or `(LeanIn.Runtime.PinnedConn.route c).awaitOp` (pinned body)' \
    'the ready scan registers, withdraws and claims nothing' \
    '`selectRaw` is unchanged' \
    'standalone timer lowering is not implemented' \
    'timer arms are not synchronously ready-scanned' \
    'When an awaited `Foo.spawn push c …` bound to a simple non-anonymous cell binder is immediately followed in the same item list and `try` extent by an awaited `RawCell.await` of that same cell' \
    'single-use and non-escaping' \
    '`spawnAwaitWithAbort`' \
    'no completion cell' \
    '`RawCell.new`/`await`/`resolve`' \
    '`spawnWithAbort` call or cell state field' \
    'maps `v` to `.ok v`' \
    'maps `e` to `.error e`' \
    'typed `Except ε R`' \
    'child typed failure remains an `.error` value' \
    '`try`/`catch` is not entered unless the parent rethrows or delivers it' \
    'inherits the caller' \
    '__asyncAbort' \
    'child transport abort reaches that destination directly and is never mapped into `.error`' \
    '`rfl` equality against `RawCell (Except ε R)`' \
    'through `(LeanIn.Runtime.PinnedConn.route c).commitStart2`' \
    'refused commit, stop or late child runs no caller code' \
    'Explicit `Foo.spawnAwait` lowering is unchanged' \
    'escaping or stored handles' \
    'two joins' \
    'multi-use' \
    'unbound or anonymous spawns' \
    'non-adjacent spawn+join with an intervening action (for example MA5/MA10)' \
    'non-spawn `RawCell.await`' \
    'join ascription mentioning the cell keep the existing `spawnWithAbort` + `RawCell` cell path' \
    '`timerRaw` and `deadlineCell` remain unchanged' \
    'runs inline on its current owner-lane step' \
    'its fallback suspends through the pinned `awaitOp` route' \
    'a collapsed spawn+join uses `commitStart2`'; do
    dm6_need_phrase "DM6 design chapter 12" "$d6/d12.norm" "$needle" "$design12"
  done
  printf 'dm6|design12|select-classifier=ok|ready-scan=ok|fallback=ok|collapse=ok|pinned=ok|limits=ok\n'

  # --- 7. Design chapter 7 and async guide — ready paths, fallback and closed form set -------
  dm6_require_file "DM6 design chapter 7" "$design07"
  dm6_norm "$design07" "$d6/d07.norm"
  for needle in \
    '**Ready paths inside `awaitOp` operands add no new form or row.**' \
    '15 `Runtime` and 6 `Async` names' \
    'no awaitability row, effect verb, public helper or generated declaration is added' \
    'Channel.trySend`/`tryRecv`' \
    'Mutex.tryLock' \
    'Semaphore.tryAcquire' \
    '.full`/`.empty`/`false`' \
    'Machine.awaitOp' \
    'PinnedConn.route c).awaitOp`' \
    'Tier-1 `timeoutRaw`' \
    'Unit` body element' \
    'Runtime.select` binds `push`, `arm` and `arms` once' \
    'arm :: arms` in list order in-step with public `Task.Join.value?`' \
    '.timer` arms' \
    'executor-delivered fire' \
    'Runtime.select` wrapper' \
    'ready scan registers, withdraws and claims nothing' \
    'selectRaw` is unchanged' \
    'standalone timer lowering is not implemented' \
    'timer arms are not synchronously ready-scanned' \
    'pinned body' \
    'runs inline on its current owner-lane step' \
    'Immediate single-use spawn+join collapse' \
    'simple non-anonymous cell binder' \
    'same item list and `try` extent' \
    'no other occurrence anywhere in the body' \
    '`spawnAwaitWithAbort`' \
    'no `RawCell` allocation' \
    '`.ok v`' \
    '`.error e`' \
    '`Except ε R`' \
    '`__asyncAbort`' \
    'commitStart2' \
    '`rfl` against `RawCell (Except ε R)`' \
    'Explicit `spawnAwait` is unchanged' \
    'escaping or stored handles' \
    'two joins' \
    'multi-use' \
    'unbound or anonymous spawns' \
    'non-adjacent spawn+join with an intervening action (MA5/MA10)' \
    'non-spawn `RawCell.await`' \
    'join ascription mentioning the cell keep the existing `spawnWithAbort` + `RawCell` cell path'; do
    dm6_need_phrase "DM6 design chapter 7" "$d6/d07.norm" "$needle" "$design07"
  done

  dm6_require_file "DM6 async guide" "$guide"
  dm6_norm "$guide" "$d6/guide.norm"
  for needle in \
    '**Ready direct paths inside `awaitOp` operands add no new form or row.**' \
    'effect-set table is unchanged' \
    'no new classifier top-level name, awaitability row, effect verb or public helper' \
    '15 `Runtime` names / 6 `Async` names' \
    'trySend`/`tryRecv`/`tryLock`/`tryAcquire`' \
    'SendResult`/`RecvResult α`/`Unit`' \
    '.full`/`.empty`/`false`' \
    'Machine.awaitOp` or the pinned `PinnedConn.route.awaitOp`' \
    'scans its `.cell` arms in list order in-step with public `Task.Join.value?`' \
    'skips `.timer` arms' \
    'executor-delivered fire' \
    'earlier timer does not beat an already-resolved later cell' \
    'existing `Runtime.select` wrapper' \
    'ready scan registers, withdraws and claims nothing' \
    'selectRaw` is unchanged' \
    'standalone timer lowering is not implemented' \
    'timer arms are not synchronously ready-scanned' \
    'pinned body' \
    'ready continuation runs inline on the current owner-lane step' \
    'immediately adjacent single-use bound `Foo.spawn push …` + `RawCell.await` pair' \
    'simple non-anonymous non-escaping cell' \
    '`spawnAwaitWithAbort` direct continuation with no completion cell' \
    '`.ok v` and `.error e`' \
    '`Except ε R`' \
    'inherits the caller' \
    '`__asyncAbort`' \
    'commitStart2' \
    '`rfl` against `RawCell (Except ε R)`' \
    'Explicit `spawnAwait` is unchanged' \
    'escaping, multi-use, unbound, anonymous, non-adjacent or control-flow-separated pairs keep the existing `spawnWithAbort` + `RawCell` cell path'; do
    dm6_need_phrase "DM6 async guide" "$d6/guide.norm" "$needle" "$guide"
  done
  dm6_async_guide_forms "$guide" "$d6/guide.forms"
  cat >"$d6/guide.forms.expected" <<'EOF'
`Io.recvRaw c size` / `Io.recvRaw c`
`Io.recvTimeoutRaw c clock.schedule d size`
`Io.sendAllRaw c chunks` / `Io.sendRaw c bs`
`Io.closeRaw c`
`Io.sleepRaw sched d`
`Io.acceptRaw l push`
`Foo.run c …`
`Foo.spawn push c …`
`Foo.spawnAwait push c …`
`callback <name>` (declared in the same body)
`RawCell.await h`
`RawCell.new` / `RawCell.resolve cell v`
`VM.selectRaw h0 h1`
`LeanIn.Runtime.timerRaw push clock d cancel cell v`
`LeanIn.Runtime.timeoutRaw push clock d body`
`VM.runAsync m`
`LeanIn.Async.Machine.awaitOp` / `LeanIn.Async.awaitOp`
EOF
  dm6_sorted_diff "async guide form table rows" "$d6/guide.forms" "$d6/guide.forms.expected" ||
    then_failed "DM6 async guide Then: the compiled-form table rows changed or gained a row" "$DM6_ERR"
  if grep -Eq 'Runtime\.select|Channel\.|Mutex\.|Semaphore\.|collapse' "$d6/guide.forms"; then
    then_failed "DM6 async guide Then: the compiled-form table contains a ready-path or collapse row" \
      "rows=[$(grep -E 'Runtime\.select|Channel\.|Mutex\.|Semaphore\.|collapse' "$d6/guide.forms" | tr '\n' ' ')]"
  fi

  dm6_require_file "DM6 machine-await contract note" "$awaitmd"
  dm6_norm "$awaitmd" "$d6/ma.norm"
  for needle in \
    'The spawn+join lowering used by MA5 and MA10 is non-adjacent' \
    'immediate-only single-use spawn+join collapse rule' \
    'stays on the existing cell+`RawCell.await` path'; do
    dm6_need_phrase "DM6 machine-await note" "$d6/ma.norm" "$needle" "$awaitmd"
  done
  dm6_require_file "DM6 machine-inlining contract" "$inlinemd"
  for needle in '## Scenarios' '### MI1' '### MI2' '### MI3' '### MI4' '### MI5' '### MI6'; do
    dm6_need_phrase "DM6 machine-inlining contract" "$inlinemd" "$needle" "$inlinemd"
  done
  printf 'dm6|design07-async-guide|ready-paths=ok|fallback=ok|collapse=ok|form-table=unchanged|machine-await-note=ok|machine-inlining=ok\n'

  # --- 8. Interface page — unchanged table and updated compiled-lowering paragraphs ----------
  dm6_paragraph_or_fail "DM6 interface select paragraph" "$interface" \
    '**`Runtime.select` is the native heterogeneous select over cells and timer arms.**' "$d6/if.select.txt"
  dm6_paragraph_or_fail "DM6 interface channel paragraph" "$interface" \
    '**A channel receive or send awaited through `awaitOp` binds its result type and attempts the ready path in-step.**' "$d6/if.channel.txt"
  dm6_paragraph_or_fail "DM6 interface collapse paragraph" "$interface" \
    '**Immediate single-use spawn+join collapse.**' "$d6/if.collapse.txt"
  for pair in "select:$d6/if.select.txt" "channel:$d6/if.channel.txt" "collapse:$d6/if.collapse.txt"; do
    dm6_norm "${pair#*:}" "$d6/if.${pair%%:*}.norm"
  done
  for needle in \
    'Runtime.select` is the native heterogeneous select over cells and timer arms.' \
    'task-op' \
    'not a top-level classifier-recognized name' \
    '15 `Runtime` and 6 `Async` names' \
    'recognized in the existing generic op-operand resolution' \
    'push, arm and arms are bound once' \
    'Task.Join.value?' \
    '.cell` arms' \
    '.timer` arms are skipped' \
    'executor-delivered fire' \
    'earlier timer does not beat an already-resolved later cell' \
    'Runtime.select` wrapper' \
    'Machine.awaitOp' \
    '(PinnedConn.route c).awaitOp' \
    'ready scan registers, withdraws and claims nothing' \
    'selectRaw`, `timerRaw` and `deadlineCell` remain unchanged' \
    'standalone timer lowering is not implemented' \
    'timer arms are not synchronously ready-scanned'; do
    dm6_need_phrase "DM6 interface select paragraph" "$d6/if.select.norm" "$needle" "$interface"
  done
  for needle in \
    'Channel.trySend`/`Channel.tryRecv`' \
    '.sent`' \
    '.value x`' \
    '.closed`' \
    'SendResult`/`RecvResult α`' \
    '.full`/`.empty`' \
    'Machine.awaitOp' \
    'PinnedConn.route.awaitOp' \
    'Mutex.lock`/`Semaphore.acquire`' \
    'Mutex.tryLock`/`Semaphore.tryAcquire`' \
    '`Unit` result' \
    'Tier-1 `timeoutRaw` body' \
    'mutex/semaphore infer a `Unit` body element' \
    'ready channel/sync/select continuation runs inline on the current owner-lane step' \
    'no registration' \
    'fallback lowers through `PinnedConnRoute.awaitOp`'; do
    dm6_need_phrase "DM6 interface channel paragraph" "$d6/if.channel.norm" "$needle" "$interface"
  done
  for needle in \
    'Immediate single-use spawn+join collapse.' \
    'simple non-anonymous cell binder' \
    'same item list and `try` extent' \
    'single-use and non-escaping' \
    'spawnAwaitWithAbort` direct continuation with no completion cell' \
    'RawCell.new`/`await`/`resolve`' \
    'spawnWithAbort` call and cell state field' \
    '.ok v`' \
    '.error e`' \
    '`Except ε R`' \
    'child typed failure remains an `.error` value' \
    'parent typed `try`/`catch` is not entered unless the parent rethrows or delivers it' \
    'inherits the caller' \
    '`__asyncAbort`' \
    'commitStart2' \
    '`rfl` against `RawCell (Except ε R)`' \
    'Explicit `spawnAwait` is unchanged' \
    'escaping or stored handles' \
    'two joins' \
    'multi-use' \
    'unbound or anonymous spawns' \
    'non-adjacent spawn+join with an intervening action' \
    'non-spawn `RawCell.await`' \
    'join ascriptions mentioning the cell keep the existing `spawnWithAbort` + `RawCell` cell path' \
    'adds no public declaration, type, attribute, effect verb, awaitability table row, classifier top-level name or generated declaration name' \
    'moves no scheduler, cancellation or route policy into native code' \
    'CPS/reference semantics, the VM interpreter, the native sync core and the awaitability table remain unchanged'; do
    dm6_need_phrase "DM6 interface collapse paragraph" "$d6/if.collapse.norm" "$needle" "$interface"
  done
  printf 'dm6|interface|machine-direct=21|classes=%s|rows=%s|table-sha=%s|mt-rows=%s|mt-sha=%s|compiled-paragraphs=ok\n' \
    "$if_headings" "$if_rows" "$if_sha" "$mt_rows" "$mt_sha"

  # --- 9. Decisions register — D39 and historical preservation -------------------------------
  dm6_require_file "DM6 decisions register" "$decisions"
  dm6_section_or_fail "DM6 decisions register" "$decisions" \
    '### D39 — Compiled machines gain a narrowed direct fast path: ready channel/mutex/semaphore, ready-first select cell scan, and immediate single-use spawn+join collapse.' \
    '^### |^## ' "$d6/d39.sec"
  dm6_norm "$d6/d39.sec" "$d6/d39.norm"
  for needle in \
    '### D39' \
    'Ready channel/mutex/semaphore.' \
    'Channel.send`/`Channel.recv`' \
    'Mutex.lock`' \
    'Semaphore.acquire`' \
    'trySend`/`tryRecv`/`tryLock`/`tryAcquire`' \
    'SendResult`/`RecvResult α`/`Unit`' \
    '.full`/`.empty`/`false`' \
    'Machine.awaitOp' \
    'PinnedConn.route.awaitOp' \
    'Ready-first select.' \
    'Runtime.select arm arms' \
    'Task.Join.value?' \
    '.cell` arms' \
    'skips `.timer` arms' \
    'executor-delivered fire' \
    'earlier timer does not beat an already-resolved later cell' \
    'Runtime.select` wrapper' \
    'ready scan registers, withdraws and claims nothing' \
    'Immediate single-use spawn+join collapse.' \
    'simple non-anonymous cell binder' \
    'same item list and `try` extent' \
    'single-use and non-escaping' \
    'spawnAwaitWithAbort' \
    'no completion cell' \
    'RawCell.new`/`await`/`resolve`' \
    'spawnWithAbort` call and cell state field' \
    '.ok v`' \
    '.error e`' \
    'Except ε R`' \
    'child failure remains an `.error` value' \
    'parent typed `try`/`catch` is not entered unless the parent rethrows or delivers it' \
    '__asyncAbort`' \
    'commitStart2' \
    'rfl` against `RawCell (Except ε R)`' \
    'Explicit `spawnAwait`' \
    'escaping, stored, two-join, multi-use, unbound, anonymous, non-adjacent (for example MA5/MA10), non-spawn `RawCell.await` and join-ascription-mentioning-cell sites keep the existing `spawnWithAbort` + `RawCell` cell path' \
    'Unchanged surfaces and limits.' \
    'No new public declaration, type, attribute, effect verb, awaitability table row, classifier-recognized top-level name, generated declaration name or public helper is added' \
    'parked operation integration through a native waiter descriptor remains deferred' \
    'selectRaw` is unchanged' \
    'standalone timer lowering is not implemented' \
    'timer arms are not synchronously ready-scanned' \
    'Evidence.' \
    'DM1–DM5' \
    'EN1/EN2' \
    'MA1–MA11' \
    'LI1–LI8' \
    'MI1–MI6' \
    'DC1–DC5' \
    'NA1' \
    'SL1–SL5' \
    '44d778b720a867b1a10cb6bed5bcd92420621fe7' \
    '44d778b' \
    'guanyin' \
    '32 logical CPUs' \
    '--pin-cpus none' \
    '5.04-5.24 / 7.28-7.39 / 6.57-6.59' \
    '60 records' \
    '5 interleaved cycles' \
    '--iterations 1000' \
    '--repeats 1' \
    'without asserting thresholds, ratios or a fixed-worker claim' \
    'raw stream is not committed under `bench/results/`' \
    'D33, D36 and D38 remain unchanged'; do
    dm6_need_phrase "DM6 decisions register D39" "$d6/d39.norm" "$needle" "$decisions"
  done
  for needle in "$h33" "$h36" "$h38"; do
    grep -Fxq -- "$needle" "$decisions" ||
      then_failed "DM6 decisions historical preservation Then: historical heading is missing or changed" \
        "heading=[$needle]"
  done
  grep -Fq "and D43 is this register's last entry" "$decisions" ||
    then_failed "DM6 decisions register Then: the last-entry sentence does not name D43"
  printf 'dm6|decisions|d39=present|d33-d36-d38=preserved|last-entry=D43|status=ok\n'

  # --- 10. Census pin consistency, module docstring and process-free prose --------------------
  dm6_require_file "DM6 census fixture" "$census_sh"
  dm6_require_file "DM6 census page" "$census_md"
  grep -Fxq 'check_equal "total M1" "$total_m1" 303' "$census_sh" ||
    then_failed "DM6 census pin Then: census script does not pin M1=303"
  grep -Fxq 'check_equal "total M2" "$total_m2" 331' "$census_sh" ||
    then_failed "DM6 census pin Then: census script does not pin M2=331"
  grep -Fxq 'check_equal "total M3a" "$total_m3a" 896' "$census_sh" ||
    then_failed "DM6 census pin Then: census script does not pin M3a=896"
  grep -Fxq 'check_equal "total M3b" "$total_m3b" 697' "$census_sh" ||
    then_failed "DM6 census pin Then: census script does not pin M3b=697"
  for needle in \
    '| M1 | 303 |' \
    '| M2 | 331 |' \
    '| M3a | 896 |' \
    '| M3b | 697 |' \
    'Sum of the four marker-line counts: 2227.' \
    'M1=303 M2=331 M3a=896 M3b=697' \
    'M1 = 303`, `M2 = 331`, `M3a = 896`, `M3b = 697`' \
    '303/331/896/695` -> `303/331/896/697' \
    '2225 -> 2227' \
    '260 -> 262' \
    '262 scope files' \
    'tests/unix-long-lived-serve-contract.lean' \
    'tests/unix-long-lived-serve-contract.sh' \
    'tests/unix-peer-credentials-contract.lean' \
    'tests/unix-peer-credentials-contract.sh' \
    '2/2/15/0' \
    '301/329/881/695` -> `303/331/896/695' \
    '2206 -> 2225' \
    '258 -> 260' \
    '260 scope files' \
    'tests/task-lifecycle-counters-contract.lean' \
    'tests/task-lifecycle-counters-contract.sh' \
    '1/0/0/12' \
    '0/0/0/1' \
    'tests/iowake-multicarrier-contract.lean' \
    'tests/iowake-multicarrier-contract.sh' \
    '0/0/4/0' \
    '1/0/4/12' \
    'tests/pinned-recv-fastpath-contract.lean' \
    'tests/pinned-recv-fastpath-contract.sh' \
    'tests/local-propagation-contract.lean' \
    'tests/local-propagation-contract.sh' \
    'tests/trace-context-contract.lean' \
    'tests/trace-context-contract.sh' \
    '3/4/2/27' \
    '1/1/0/2' \
    '0/1/0/0' \
    '4/8/2/29' \
    '6/8/6/55' \
    '295/321/875/640' \
    '301/329/881/695' \
    '2131 -> 2206' \
    '250 -> 258' \
    '258 scope files' \
    '296/321/875/653' \
    '296/321/879/652' \
    '295/321/875/641' \
    '297/329/875/648' \
    '2131 -> 2149' \
    '2145' \
    '2148' \
    '2132' \
    '2149' \
    'tests/filesystem-namespace-contract.lean' \
    'tests/filesystem-namespace-contract.sh' \
    '4/5/1/19' \
    '246 -> 248' \
    '248 scope files' \
    '291/316/874/621' \
    '295/321/875/640' \
    '2102 -> 2131' \
    'M1=291 M2=316 M3a=874 M3b=621' \
    'M1 = 291`, `M2 = 316`, `M3a = 874`, `M3b = 621`' \
    'tests/filesystem-file-contract.lean' \
    'tests/filesystem-file-contract.sh' \
    '4/4/1/22' \
    '244 -> 246' \
    '246 scope files' \
    '287/312/873/599' \
    'tests/owner-lane-readiness-contract.lean' \
    'tests/owner-lane-readiness-contract.sh' \
    '12/8/30/14' \
    '236 -> 238' \
    '238 scope files' \
    'tests/pinned-client-fastpath-contract.lean' \
    'tests/pinned-client-fastpath-contract.sh' \
    '1/1/1/8' \
    '0/0/1/0' \
    '238 -> 240' \
    '240 scope files' \
    '242 scope files' \
    '234 scope files' \
    '236 scope files' \
    'tests/submitted-cancel-contract.lean' \
    '10/6/12/21' \
    'tests/submitted-cancel-contract.sh' \
    '0/0/0/0' \
    '260/292/809/547' \
    '270/302/821/568' \
    '1908 -> 1961' \
    '234 -> 236' \
    '232 scope files' \
    'tests/pollable-fd-contract.lean' \
    '2/1/9/0' \
    'tests/pollable-fd-contract.sh' \
    '230 scope files' \
    '226 scope files' \
    '228 scope files' \
    'tests/stream-job-ownership-contract.lean' \
    '1/8/0/23' \
    'tests/stream-job-queue-contract.lean' \
    '2/34/5/3' \
    'tests/proxy-owner-readiness-contract.lean' \
    '8/6/24/11' \
    'tests/proxy-owner-readiness-contract.sh' \
    'tests/pinned-client-streaming-contract.lean' \
    '1/1/0/1' \
    '254 -> 255' \
    '218 scope files' \
    'tests/chosen-worker-placement-contract.sh' \
    '1/0/0/25' \
    'tests/rehomed-serve-contract.sh' \
    '0/0/0/1' \
    'tests/owner-origin-commit-contract.sh' \
    '9/0/7/4' \
    'tests/await-slot-contract.lean' \
    'tests/direct-blocking-contract.lean' \
    'tests/inline-start-contract.lean' \
    'tests/stream-mailbox-contract.lean' \
    'tests/owner-lane-arms-contract.lean' \
    '4/4/20/20' \
    'tests/owner-lane-arms-contract.sh' \
    '194 scope files' \
    'tests/direct-machine-fast-path-contract.sh' \
    'base `0/0/0/0` → current `1/0/0/0`' \
    'slice 1 `1/0/0/0` → current `2/0/0/4`' \
    'slice 2 `2/0/0/4` → current `5/0/2/8`' \
    'tests/machine-direct-connection-contract.sh' \
    'to `0/0/0/8`' \
    'M3b `402 → 410`' \
    '`tests/stop-drain-contract.sh`' \
    '`tests/sync-core-channel-trace-contract.sh`' \
    '`LeanIn/Test/Control.lean` adds M3b +2' \
    '`208/190/672/423` -> `209/199/675/426`' \
    'sum `1493` -> `1509`'; do
    dm6_need_phrase "DM6 census pin consistency" "$census_md" "$needle" "$census_md"
  done
  printf 'dm6|census|m1=303|m2=331|m3a=896|m3b=697|sum=2227|script-page=agree|provenance=retained|status=ok\n'

  dm6_require_file "DM6 module docstring" "$asyncfile"
  awk 'BEGIN { on = 0 } /^\/-!$/ { on = 1 } on { print } on && /^-\/$/ { exit }' \
    "$asyncfile" >"$d6/async-doc.txt"
  [ -s "$d6/async-doc.txt" ] ||
    then_failed "DM6 module docstring Then: the module docstring is absent" "path=[$asyncfile]"
  dm6_norm "$d6/async-doc.txt" "$d6/async-doc.norm"
  for needle in \
    'Channel.trySend`/`tryRecv`' \
    'Mutex.tryLock' \
    'Semaphore.tryAcquire' \
    'SendResult' \
    'RecvResult α' \
    '`Unit`' \
    '`full`/`empty`/`false`' \
    'Machine.awaitOp`' \
    '(LeanIn.Runtime.PinnedConn.route c).awaitOp`' \
    'LeanIn.Runtime.select' \
    'Task.Join.value?' \
    '.cell` arms' \
    '.timer` arms' \
    'becomes ready only through its executor-delivered fire' \
    'earlier timer therefore does not beat an already-resolved later cell' \
    'Runtime.select` wrapper' \
    'registers, withdraws and claims nothing' \
    'selectRaw` is unchanged' \
    'standalone timer lowering is not implemented' \
    'timer arms are not synchronously ready-scanned' \
    'Tier-1 body' \
    'timeoutRaw' \
    'mutex lock or a semaphore acquire' \
    'Tier-1 timeout body over a channel send/receive, mutex lock, semaphore acquire or `Runtime.select` uses the same ready/fallback lowering' \
    'immediately followed in the same item list and try extent' \
    'simple non-anonymous cell binder' \
    'single-use and non-escaping' \
    'spawnAwaitWithAbort` directly' \
    'no completion cell is allocated' \
    'RawCell.new`/`await`/`resolve`' \
    'spawnWithAbort`' \
    '.ok v`' \
    '.error e`' \
    '`Except ε R`' \
    'child typed failure stays an `.error` value' \
    'inherits the caller' \
    '`__asyncAbort`' \
    'rfl` against `RawCell (Except ε R)`' \
    'commitStart2' \
    'Explicit `Foo.spawnAwait` is unchanged' \
    'escaping, stored, multi-use, unbound, anonymous, non-adjacent, control-flow-separated or cross-branch spawn+join, non-spawn `RawCell.await`, and a join ascription mentioning the cell keep the existing cell, `spawnWithAbort` and `RawCell.await` lowering' \
    'no public declaration, awaitability row, effect verb or generated declaration name'; do
    dm6_need_phrase "DM6 module docstring" "$d6/async-doc.norm" "$needle" "$asyncfile"
  done
  printf 'dm6|module-docstring|ready-sync-select=ok|timeout-rule=ok|collapse=ok|limits=ok\n'

  # Synthetic process-free controls: a workflow word is flagged, domain words are not.
  printf 'the planner asked for this change\n' >"$d6/process.mutant"
  printf 'the Process.spawn worker and carrier loop are domain terms\n' >"$d6/process.benign"
  if grep -qiE -- "$dm6_process_pattern" "$d6/process.mutant"; then :; else
    setup_error "DM6 process-free detector affirmative control missed a workflow term"
  fi
  if grep -qiE -- "$dm6_process_pattern" "$d6/process.benign"; then
    setup_error "DM6 process-free detector near-miss control flagged a domain term"
  fi
  printf 'dm6|control=process-free-detector|affirmative=hit|domain-near-miss=clean\n'

  dm6_check_process_free "design chapter 14" "$design14"
  dm6_paragraph_or_fail "DM6 process-free design chapter 12" "$design12" \
    'When an awaited `Foo.spawn push c …` bound to a simple non-anonymous cell binder' "$d6/p12a.txt"
  dm6_paragraph_or_fail "DM6 process-free design chapter 12" "$design12" \
    '`LeanIn.Runtime.select` is not a top-level compiler form' "$d6/p12b.txt"
  dm6_paragraph_or_fail "DM6 process-free design chapter 12" "$design12" \
    'An awaited `Channel.send`/`Channel.recv`, `Mutex.lock`, `Semaphore.acquire` or `Runtime.select` operand' "$d6/p12c.txt"
  cat "$d6/p12a.txt" "$d6/p12b.txt" "$d6/p12c.txt" >"$d6/p12.combined"
  dm6_check_process_free "design chapter 12 additions" "$d6/p12.combined"
  dm6_check_process_free "design chapter 7" "$design07"
  # The filesystem section heading names its documented domain term "slice writes"; strip only that
  # exact heading line before the workflow-vocabulary detector so the domain term is not flagged.
  grep -vFx '### Asynchronous files and positional slice writes' "$guide" >"$d6/guide.process.txt" ||
    setup_error "cannot prepare the async-guide process-free check input"
  dm6_check_process_free "async guide" "$d6/guide.process.txt"
  cat "$d6/if.select.txt" "$d6/if.channel.txt" "$d6/if.collapse.txt" >"$d6/pif.combined"
  dm6_check_process_free "interface additions" "$d6/pif.combined"
  dm6_check_process_free "D39" "$d6/d39.sec"
  dm6_check_process_free "module docstring" "$d6/async-doc.txt"
  printf 'dm6|process-free|design14=ok|design12=ok|design07=ok|async-guide=ok|interface=ok|d39=ok|docstring=ok\n'
}

case "$selector" in
  DM1) run_DM1; exit 0 ;;
  DM2) run_DM2; exit 0 ;;
  DM3) run_DM3; exit 0 ;;
  DM4) run_DM4; exit 0 ;;
  DM5) run_DM5; exit 0 ;;
  DM6) run_DM6; exit 0 ;;
esac

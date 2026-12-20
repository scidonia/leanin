#!/usr/bin/env bash
#
# Driver for the LeanIn per-stream dispatch and lifecycle benchmark protocol (BENCH-RECORD).
#
# Usage, from the repository root:
#   nix develop -c bash bench/dispatch.sh [options]
#   bash bench/dispatch.sh [options]
#
# Each perfDispatch invocation runs one scenario (and one dispatch variant/outcome pair) in one process
# and prints one `bench|...` record line. This driver builds on demand, pins CPUs, validates every
# record, and prints only record lines to stdout. Build output and diagnostics go to stderr.
#
# Exit 0: every expected record was produced and validated.
# Exit 1: an executable invocation failed, or a record was missing or malformed.
# Exit 2: bad argument, invalid knob, build failure, or pinning setup failure.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'dispatch.sh: setup error: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'dispatch.sh: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

SCENARIOS=(dispatch lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel handoff-dispatch handoff-matrix native-sync machine-fastpath)
ALL_OPERATORS=(spawn select channel timer)
ALL_VARIANTS=(inline shared mailbox)
ALL_OUTCOMES=(join cell)
ALL_ARMS=(spsc mpsc channel home)
ALL_WAKES=(scheduler native-poll external)
ALL_ROUTES=(pinned-to-shared shared-to-pinned external)
ALL_HANDOFFS=(inline shared mailbox spsc mpsc)
ALL_FAMILIES=(channel mutex semaphore)
ALL_CASES=(contention parked cancel close)

# Options with environment defaults (CLI overrides the environment).
scenario_arg="${BENCH_DISPATCH_SCENARIO:-all}"
mode_arg="${BENCH_DISPATCH_MODE:-cps}"
iterations_arg="${BENCH_DISPATCH_ITERATIONS:-1000}"
repeats_arg="${BENCH_DISPATCH_REPEATS:-1}"
pin_arg="${BENCH_DISPATCH_PIN_CPUS:-first}"
binary_arg="${BENCH_DISPATCH_BINARY:-.lake/build/bin/perfDispatch}"
build_force="${BENCH_DISPATCH_BUILD:-0}"
workers_arg="${BENCH_DISPATCH_WORKERS:-default}"
streams_arg="${BENCH_DISPATCH_STREAMS:-default}"
variant_arg="${BENCH_DISPATCH_VARIANT:-all}"
outcome_arg="${BENCH_DISPATCH_OUTCOME_CELL:-all}"
perf_stat_arg="${BENCH_DISPATCH_PERF_STAT:-0}"
perf_stat_out_arg="${BENCH_DISPATCH_PERF_STAT_OUT:-}"
perf_stat_mode_arg="${BENCH_DISPATCH_PERF_STAT_MODE:-auto}"
commit_arg="${BENCH_DISPATCH_COMMIT:-}"
capacity_arg="${BENCH_DISPATCH_CAPACITY:-default}"
burst_arg="${BENCH_DISPATCH_BURST:-default}"
arm_arg="${BENCH_DISPATCH_ARM:-all}"
lane_path_arg="${BENCH_DISPATCH_LANE_PATH:-public}"
wake_arg="${BENCH_DISPATCH_WAKE:-scheduler}"
route_arg="${BENCH_DISPATCH_ROUTE:-all}"
handoff_arg="${BENCH_DISPATCH_HANDOFF:-all}"
contention_arg="${BENCH_DISPATCH_CONTENTION:-off}"
tail_arg="${BENCH_DISPATCH_TAIL:-default}"
family_arg="${BENCH_DISPATCH_FAMILY:-channel}"
case_arg="${BENCH_DISPATCH_CASE:-parked}"
waiters_arg="${BENCH_DISPATCH_WAITERS:-1}"
native_path_arg="${BENCH_DISPATCH_NATIVE_PATH:-public}"
operator_arg="${BENCH_DISPATCH_OPERATOR:-all}"
list_flag=0
help_flag=0
perf_stat_mode_given=0

workers_given=0
streams_given=0
capacity_given=0
burst_given=0
arm_given=0
lane_path_given=0
wake_given=0
route_given=0
handoff_given=0
contention_given=0
tail_given=0
family_given=0
case_given=0
waiters_given=0
native_path_given=0
operator_given=0
[[ -n "${BENCH_DISPATCH_WORKERS:-}" ]] && workers_given=1
[[ -n "${BENCH_DISPATCH_STREAMS:-}" ]] && streams_given=1
[[ -n "${BENCH_DISPATCH_CAPACITY:-}" ]] && capacity_given=1
[[ -n "${BENCH_DISPATCH_BURST:-}" ]] && burst_given=1
[[ -n "${BENCH_DISPATCH_ARM:-}" ]] && arm_given=1
[[ -n "${BENCH_DISPATCH_LANE_PATH:-}" ]] && lane_path_given=1
[[ -n "${BENCH_DISPATCH_WAKE:-}" ]] && wake_given=1
[[ -n "${BENCH_DISPATCH_ROUTE:-}" ]] && route_given=1
[[ -n "${BENCH_DISPATCH_HANDOFF:-}" ]] && handoff_given=1
[[ -n "${BENCH_DISPATCH_CONTENTION:-}" ]] && contention_given=1
[[ -n "${BENCH_DISPATCH_TAIL:-}" ]] && tail_given=1
[[ -n "${BENCH_DISPATCH_FAMILY:-}" ]] && family_given=1
[[ -n "${BENCH_DISPATCH_CASE:-}" ]] && case_given=1
[[ -n "${BENCH_DISPATCH_WAITERS:-}" ]] && waiters_given=1
[[ -n "${BENCH_DISPATCH_NATIVE_PATH:-}" ]] && native_path_given=1
[[ -n "${BENCH_DISPATCH_OPERATOR:-}" ]] && operator_given=1

case "$build_force" in
  0 | 1) ;;
  '')
    build_force=0
    ;;
  *)
    printf 'dispatch.sh: bad value for BENCH_DISPATCH_BUILD: %s (expected 0 or 1)\n' "$build_force" >&2
    exit 2
    ;;
esac

case "$perf_stat_arg" in
  0 | 1) ;;
  '')
    perf_stat_arg=0
    ;;
  *)
    printf 'dispatch.sh: bad value for BENCH_DISPATCH_PERF_STAT: %s (expected 0 or 1)\n' "$perf_stat_arg" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'dispatch.sh: setup error: %s\n' "$1" >&2
  exit 2
}

bad_arg() {
  printf 'dispatch.sh: %s\n' "$1" >&2
  exit 2
}

while (($# > 0)); do
  case "$1" in
    --scenario)
      (($# >= 2)) || bad_arg "--scenario needs a value"
      scenario_arg="$2"
      shift 2
      ;;
    --mode)
      (($# >= 2)) || bad_arg "--mode needs a value"
      [[ -n "$2" ]] || bad_arg "--mode needs a nonempty value"
      mode_arg="$2"
      shift 2
      ;;
    --iterations)
      (($# >= 2)) || bad_arg "--iterations needs a value"
      iterations_arg="$2"
      shift 2
      ;;
    --repeats)
      (($# >= 2)) || bad_arg "--repeats needs a value"
      repeats_arg="$2"
      shift 2
      ;;
    --pin-cpus)
      (($# >= 2)) || bad_arg "--pin-cpus needs a value"
      pin_arg="$2"
      shift 2
      ;;
    --binary)
      (($# >= 2)) || bad_arg "--binary needs a value"
      binary_arg="$2"
      shift 2
      ;;
    --build)
      build_force=1
      shift
      ;;
    --workers)
      (($# >= 2)) || bad_arg "--workers needs a value"
      workers_arg="$2"
      workers_given=1
      shift 2
      ;;
    --streams)
      (($# >= 2)) || bad_arg "--streams needs a value"
      streams_arg="$2"
      streams_given=1
      shift 2
      ;;
    --commit)
      (($# >= 2)) || bad_arg "--commit needs a value"
      [[ -n "$2" ]] || bad_arg "--commit needs a nonempty value"
      commit_arg="$2"
      shift 2
      ;;
    --capacity)
      (($# >= 2)) || bad_arg "--capacity needs a value"
      capacity_arg="$2"
      capacity_given=1
      shift 2
      ;;
    --burst)
      (($# >= 2)) || bad_arg "--burst needs a value"
      burst_arg="$2"
      burst_given=1
      shift 2
      ;;
    --arm)
      (($# >= 2)) || bad_arg "--arm needs a value"
      arm_arg="$2"
      arm_given=1
      shift 2
      ;;
    --lane-path)
      (($# >= 2)) || bad_arg "--lane-path needs a value"
      lane_path_arg="$2"
      lane_path_given=1
      shift 2
      ;;
    --wake)
      (($# >= 2)) || bad_arg "--wake needs a value"
      wake_arg="$2"
      wake_given=1
      shift 2
      ;;
    --route)
      (($# >= 2)) || bad_arg "--route needs a value"
      route_arg="$2"
      route_given=1
      shift 2
      ;;
    --handoff)
      (($# >= 2)) || bad_arg "--handoff needs a value"
      handoff_arg="$2"
      handoff_given=1
      shift 2
      ;;
    --contention)
      (($# >= 2)) || bad_arg "--contention needs a value"
      contention_arg="$2"
      contention_given=1
      shift 2
      ;;
    --tail)
      (($# >= 2)) || bad_arg "--tail needs a value"
      tail_arg="$2"
      tail_given=1
      shift 2
      ;;
    --family)
      (($# >= 2)) || bad_arg "--family needs a value"
      family_arg="$2"
      family_given=1
      shift 2
      ;;
    --case)
      (($# >= 2)) || bad_arg "--case needs a value"
      case_arg="$2"
      case_given=1
      shift 2
      ;;
    --waiters)
      (($# >= 2)) || bad_arg "--waiters needs a value"
      waiters_arg="$2"
      waiters_given=1
      shift 2
      ;;
    --native-path)
      (($# >= 2)) || bad_arg "--native-path needs a value"
      native_path_arg="$2"
      native_path_given=1
      shift 2
      ;;
    --operator)
      (($# >= 2)) || bad_arg "--operator needs a value"
      [[ -n "$2" ]] || bad_arg "--operator needs a nonempty value"
      operator_arg="$2"
      operator_given=1
      shift 2
      ;;
    --variant)
      (($# >= 2)) || bad_arg "--variant needs a value"
      variant_arg="$2"
      shift 2
      ;;
    --outcome-cell)
      (($# >= 2)) || bad_arg "--outcome-cell needs a value"
      outcome_arg="$2"
      shift 2
      ;;
    --perf-stat)
      perf_stat_arg=1
      shift
      ;;
    --perf-stat-mode)
      (($# >= 2)) || bad_arg "--perf-stat-mode needs a value"
      perf_stat_mode_arg="$2"
      perf_stat_mode_given=1
      shift 2
      ;;
    --perf-stat-out)
      (($# >= 2)) || bad_arg "--perf-stat-out needs a value"
      [[ -n "$2" ]] || bad_arg "--perf-stat-out needs a nonempty path"
      perf_stat_out_arg="$2"
      shift 2
      ;;
    --list)
      list_flag=1
      shift
      ;;
    --help)
      help_flag=1
      shift
      ;;
    *)
      bad_arg "unknown or incomplete argument '$1'"
      ;;
  esac
done

print_help() {
  cat <<'EOF'
Usage: bench/dispatch.sh [options]

Runs the perfDispatch executable (and the native-sync-direct helper for c-direct rows) for each
selected scenario in canonical order (dispatch, lifecycle-join, lifecycle-rawcell, lifecycle-outcome,
lifecycle-spawn-cancel, handoff-dispatch, handoff-matrix, native-sync, machine-fastpath) and repeat,
validates every record and prints only the `bench|...` record lines to stdout. Build output and
diagnostics go to stderr.

Options:
  --scenario <name|all>             scenario to run (default all; env BENCH_DISPATCH_SCENARIO)
  --mode <async|cps|direct>         mode passed to the executable (default cps; async applies to
                                    native-sync and machine-fastpath; direct applies to
                                    machine-fastpath only; env BENCH_DISPATCH_MODE)
  --iterations <N>                  iterations per invocation (default 1000;
                                    env BENCH_DISPATCH_ITERATIONS)
  --repeats <N>                     repeated invocations per selection, repeat=1..N (default 1;
                                    env BENCH_DISPATCH_REPEATS)
  --pin-cpus <csv|first|none>       CPU pinning for each invocation (default first;
                                    env BENCH_DISPATCH_PIN_CPUS)
  --binary <path>                   perfDispatch executable (default .lake/build/bin/perfDispatch;
                                    env BENCH_DISPATCH_BINARY)
  --build                           force `nix develop -c lake build perfDispatch`
                                    (env BENCH_DISPATCH_BUILD=1)
  --workers <csv|default>           worker/carrier counts, each 1..64 (default default=1; not
                                    valid for native-sync or machine-fastpath;
                                    env BENCH_DISPATCH_WORKERS)
  --streams <csv|default>           stream counts, positive and <= --iterations (default default=1;
                                    not valid for native-sync or machine-fastpath;
                                    env BENCH_DISPATCH_STREAMS)
  --variant <inline|shared|mailbox|all>
                                    dispatch variant selection (default all; dispatch only;
                                    env BENCH_DISPATCH_VARIANT)
  --outcome-cell <join|cell|all>    dispatch outcome-cell selection (default all; dispatch only;
                                    env BENCH_DISPATCH_OUTCOME_CELL)
  --commit <sha>                    pass --commit to the executable/helper and require every record
                                    commit to match the sanitized value (env BENCH_DISPATCH_COMMIT)
  --capacity <csv|default>          handoff-dispatch/handoff-matrix capacities, 1..65536 (default 8;
                                    env BENCH_DISPATCH_CAPACITY)
  --burst <csv|default>             handoff-dispatch/handoff-matrix bursts, 1..64 (default 1;
                                    env BENCH_DISPATCH_BURST)
  --arm <csv|all>                   handoff-dispatch arms: spsc,mpsc,channel,home (default all;
                                    env BENCH_DISPATCH_ARM)
  --lane-path <public|ffi|all>      handoff-dispatch lane path (default public;
                                    env BENCH_DISPATCH_LANE_PATH); ffi requires workers=1, streams=1
                                    and wake none
  --wake <csv|all>                  handoff-dispatch wake modes: scheduler,native-poll,external
                                    (default scheduler; env BENCH_DISPATCH_WAKE)
  --route <csv|all>                 handoff-matrix routes: pinned-to-shared,shared-to-pinned,external
                                    (default all; env BENCH_DISPATCH_ROUTE)
  --handoff <csv|all>               handoff-matrix handoffs: inline,shared,mailbox,spsc,mpsc
                                    (default all; env BENCH_DISPATCH_HANDOFF)
  --contention <csv>                handoff-matrix contention values off/on (default off;
                                    env BENCH_DISPATCH_CONTENTION)
  --tail <csv|default>              handoff-dispatch/handoff-matrix tails: none,close,drain,cancel
                                    (default default=none; env BENCH_DISPATCH_TAIL)
  --family <csv|all>                native-sync families: channel,mutex,semaphore (default channel;
                                    env BENCH_DISPATCH_FAMILY)
  --case <csv|all>                  native-sync cases: contention,parked,cancel,close (default
                                    parked; env BENCH_DISPATCH_CASE)
  --waiters <csv>                   native-sync waiters 1..256 (default 1;
                                    env BENCH_DISPATCH_WAITERS)
  --native-path <public|c-direct|both>
                                    native-sync rows: public executable, c-direct helper, or both
                                    (comma list public,c-direct accepted; default public;
                                    env BENCH_DISPATCH_NATIVE_PATH)
  --operator <csv|all>              machine-fastpath operators: spawn,select,channel,timer
                                    (default all; env BENCH_DISPATCH_OPERATOR)
  --perf-stat                       wrap each invocation in perf stat and emit perfstat| sidecar lines
                                    (env BENCH_DISPATCH_PERF_STAT=1)
  --perf-stat-mode <auto|hardware|software>
                                    perf counter mode: auto prefers hardware counters and falls back
                                    to software counters only on a non-permission failure; requires
                                    --perf-stat (default auto; env BENCH_DISPATCH_PERF_STAT_MODE)
  --perf-stat-out <path>            append perfstat| sidecar lines to PATH instead of stderr
                                    (env BENCH_DISPATCH_PERF_STAT_OUT)
  --list                            print the scenario list (same lines as perfDispatch
                                    --list-scenarios) and exit 0
  --help                            print this help and exit 0

Selection order: scenarios in canonical order; for dispatch, variants (inline, shared, mailbox),
outcome cells (join, cell), worker counts, stream counts, then repeats 1..N inside; for lifecycle
scenarios, worker counts, stream counts, then repeats 1..N inside; for handoff-dispatch, arms, lane
paths (public then ffi at 1/1/none), capacities, bursts, wake modes, tails, workers, streams, repeats;
for handoff-matrix, routes, handoffs, capacities, bursts, contention, tails, workers, streams,
repeats; for native-sync, families, cases, waiters, repeats with public then c-direct per selection;
for machine-fastpath, operators (spawn, select, channel, timer), then repeats.

Optional BENCH-RECORD fields appended after loadAfter, in documented order:
  dispatch: workers, streams, variant, outcomeCell, dispatched, completed, samples, p50Ns, p99Ns, p999Ns
    The driver validates the exact keys/order, selected knob values, dispatched == completed ==
    iterations, samples == iterations, and p50Ns <= p99Ns <= p999Ns.
  lifecycle-join, lifecycle-rawcell, lifecycle-outcome, lifecycle-spawn-cancel:
    workers, streams, completed, samples, p50Ns, p99Ns, p999Ns
    The driver validates the exact keys/order, selected knob values, completed == iterations,
    samples == iterations, and p50Ns <= p99Ns <= p999Ns.
  handoff-dispatch: workers, streams, capacity, burst, arm, path, wakeMode, tail, dispatched,
    completed, samples, p50Ns, p99Ns, p999Ns
    dispatched == completed == iterations * burst; samples == iterations.
  handoff-matrix: workers, streams, capacity, burst, route, handoff, contention, tail, dispatched,
    completed, samples, p50Ns, p99Ns, p999Ns
    dispatched == completed == iterations * burst; samples == iterations.
  native-sync: family, path, case, waiters, completed, samples, p50Ns, p99Ns, p999Ns
    path is public from perfDispatch and c-direct from the helper; completed == samples == iterations.
  machine-fastpath: operator, completed, samples, p50Ns, p99Ns, p999Ns
    operator is spawn|select|channel|timer; mode is async|cps|direct; completed == samples == iterations.
  Every new scenario validates enum tokens, numeric values, knob binding, count identities and
  p50Ns <= p99Ns <= p999Ns; no duration magnitude is checked.

Relative --binary paths resolve from the repository root. The driver prepends
<repo-root>/.lake/build/lib to LD_LIBRARY_PATH for every child and builds on demand when the binary
is absent or not executable or --build is set (build output on stderr). With --perf-stat, each child
is wrapped in `perf stat -e cycles,instructions,context-switches,page-faults -x, -o <tmp> --` on the
hardware path or `perf stat -e task-clock,context-switches,page-faults -x, -o <tmp> --` on the
software path, chosen by --perf-stat-mode and the bounded preflight probes. Otherwise it runs
unwrapped and the sidecar records status=unavailable|reason=perf-not-found|perf-refused|perf-failed
while the normal BENCH-RECORD is still printed. rssKb is a best-effort /usr/bin/time -f __RSS__%M
reading when present, else na.
Sidecar lines go to --perf-stat-out PATH if given, else stderr; stdout stays records-only.

Exit codes: 0 every expected record was produced and validated; 1 an executable invocation failed or
a record was missing, extra or malformed; 2 bad argument, invalid knob, build failure, helper build
failure, or pinning setup failure.
EOF
}

print_list() {
  cat <<'EOF'
scenario|dispatch|modes=cps|description=N request/reply exchanges across streams with inline, shared or mailbox dispatch and join or outcome-cell completion
scenario|lifecycle-join|modes=cps|description=N Task.Join new, resolve through the shared push, await and value check cycles across streams
scenario|lifecycle-rawcell|modes=cps|description=N Runtime.RawCell new, resolve, await and value check cycles across streams
scenario|lifecycle-outcome|modes=cps|description=N local single-assignment outcome cell new, publish, await and value check cycles across streams
scenario|lifecycle-spawn-cancel|modes=cps|description=N spawn plus cancel cycles with a child parked on never, settlement checked and finalizer count exactly one
scenario|handoff-dispatch|modes=cps|description=N burst handoff dispatch operations across streams, arms and wake paths with optional tails and single-thread FFI baselines
scenario|handoff-matrix|modes=cps|description=N burst origin-to-destination handoff operations across route, handoff, contention and tail axes
scenario|native-sync|modes=async,cps|description=N native sync contention, parked, cancel or close rounds across families, waiters and public async/cps modes
scenario|machine-fastpath|modes=async,cps,direct|description=N compiled machine, EAsync or direct candidate machine-op cycles across spawn, select, channel and timer
EOF
}

if ((help_flag)); then
  print_help
  exit 0
fi

if ((list_flag)); then
  print_list
  exit 0
fi

# --- validate values -------------------------------------------------------------------------

is_nat() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

is_positive_nat() {
  is_nat "$1" && ((10#$1 > 0))
}

is_positive_nat "$iterations_arg" || bad_arg "--iterations/BENCH_DISPATCH_ITERATIONS must be a positive integer, got '$iterations_arg'"
is_positive_nat "$repeats_arg" || bad_arg "--repeats/BENCH_DISPATCH_REPEATS must be a positive integer, got '$repeats_arg'"
iterations=$((10#$iterations_arg))
repeats=$((10#$repeats_arg))

scenario_known() {
  local s
  for s in "${SCENARIOS[@]}"; do
    [[ "$s" == "$1" ]] && return 0
  done
  return 1
}

if [[ "$scenario_arg" != "all" ]] && ! scenario_known "$scenario_arg"; then
  bad_arg "unknown scenario '$scenario_arg'"
fi

case "$mode_arg" in
  cps) ;;
  async)
    if [[ "$scenario_arg" != "native-sync" && "$scenario_arg" != "machine-fastpath" ]]; then
      bad_arg "--mode async applies to native-sync and machine-fastpath only"
    fi
    ;;
  direct)
    if [[ "$scenario_arg" != "machine-fastpath" ]]; then
      bad_arg "--mode direct applies to machine-fastpath only"
    fi
    ;;
  *)
    bad_arg "--mode/BENCH_DISPATCH_MODE must be async, cps or direct, got '$mode_arg'"
    ;;
esac

case "$perf_stat_mode_arg" in
  auto | hardware | software) perf_stat_mode="$perf_stat_mode_arg" ;;
  *) bad_arg "--perf-stat-mode/BENCH_DISPATCH_PERF_STAT_MODE must be auto, hardware or software, got '$perf_stat_mode_arg'" ;;
esac
if ((perf_stat_mode_given)) && ((perf_stat_arg != 1)); then
  bad_arg "--perf-stat-mode requires --perf-stat"
fi

is_power_of_two() {
  local n=$((10#$1))
  (( n > 0 )) && (( (n & (n - 1)) == 0 ))
}

sanitize_text() {
  printf '%s' "$1" | tr '\r\n' '  ' | sed 's/|/\//g'
}

trim_text() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

parse_count_list() {
  local name="$1" raw="$2" max="$3" out_name="$4" default_value="${5:-1}"
  local -a tokens=()
  local -n out="$out_name"
  out=()
  if [[ "$raw" == "default" ]]; then
    out=("$default_value")
    return 0
  fi
  if [[ ! "$raw" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
    bad_arg "$name must be 'default' or a comma-separated list of positive integers, got '$raw'"
  fi
  IFS=',' read -r -a tokens <<<"$raw"
  local tok n
  for tok in "${tokens[@]}"; do
    is_nat "$tok" || bad_arg "$name must be a comma-separated list of positive integers, got '$raw'"
    n=$((10#$tok))
    if ((n < 1)) || { ((max > 0)) && ((n > max)); }; then
      if ((max > 0)); then
        bad_arg "$name values must be between 1 and $max, got '$raw'"
      else
        bad_arg "$name values must be positive integers, got '$raw'"
      fi
    fi
    out+=("$n")
  done
  ((${#out[@]} > 0)) || bad_arg "$name must select at least one value"
}

commit_set=0
commit_expect=""
if [[ -n "$commit_arg" ]]; then
  commit_trimmed="$(trim_text "$commit_arg")"
  [[ -n "$commit_trimmed" ]] || bad_arg "--commit/BENCH_DISPATCH_COMMIT must be nonempty"
  commit_set=1
  commit_expect="$(sanitize_text "$commit_trimmed")"
fi

workers_default=0
[[ "$workers_arg" == "default" ]] && workers_default=1
parse_count_list "--workers/BENCH_DISPATCH_WORKERS" "$workers_arg" 64 workers_list
parse_count_list "--streams/BENCH_DISPATCH_STREAMS" "$streams_arg" 0 streams_list
parse_count_list "--capacity/BENCH_DISPATCH_CAPACITY" "$capacity_arg" 65536 capacity_list 8
parse_count_list "--burst/BENCH_DISPATCH_BURST" "$burst_arg" 64 burst_list 1
if [[ "$waiters_arg" == "default" ]]; then
  bad_arg "--waiters/BENCH_DISPATCH_WAITERS must be a comma-separated list of integers in 1..256, got 'default'"
fi
parse_count_list "--waiters/BENCH_DISPATCH_WAITERS" "$waiters_arg" 256 waiters_list 1

parse_enum_list() {
  local name="$1" raw="$2" all_csv="$3" out_name="$4"
  local -a all_vals=() tokens=()
  local -n out="$out_name"
  out=()
  IFS=',' read -r -a all_vals <<<"$all_csv"
  if [[ "$raw" == "all" ]]; then
    out=("${all_vals[@]}")
    return 0
  fi
  if [[ -z "$raw" || ! "$raw" =~ ^[a-z-]+(,[a-z-]+)*$ ]]; then
    bad_arg "$name must be 'all' or a comma-separated list from $all_csv, got '$raw'"
  fi
  IFS=',' read -r -a tokens <<<"$raw"
  local tok v
  for tok in "${tokens[@]}"; do
    local ok=0
    for v in "${all_vals[@]}"; do
      [[ "$tok" == "$v" ]] && ok=1 && break
    done
    ((ok)) || bad_arg "$name must select values from $all_csv, got '$tok'"
    out+=("$tok")
  done
  ((${#out[@]} > 0)) || bad_arg "$name must select at least one value"
}

parse_tail_list() {
  SELECTED_TAILS=()
  if [[ "$tail_arg" == "default" ]]; then
    SELECTED_TAILS=(none)
    return 0
  fi
  if [[ "$tail_arg" == "all" || -z "$tail_arg" || ! "$tail_arg" =~ ^(none|close|drain|cancel)(,(none|close|drain|cancel))*$ ]]; then
    bad_arg "--tail/BENCH_DISPATCH_TAIL must be 'default' or a comma-separated list of none, close, drain, cancel, got '$tail_arg'"
  fi
  local IFS=','
  local -a toks=()
  read -r -a toks <<<"$tail_arg"
  local tok
  for tok in "${toks[@]}"; do
    SELECTED_TAILS+=("$tok")
  done
}

parse_enum_list "--arm/BENCH_DISPATCH_ARM" "$arm_arg" "spsc,mpsc,channel,home" selected_arms_list
parse_enum_list "--wake/BENCH_DISPATCH_WAKE" "$wake_arg" "scheduler,native-poll,external" selected_wakes_list
parse_enum_list "--route/BENCH_DISPATCH_ROUTE" "$route_arg" "pinned-to-shared,shared-to-pinned,external" selected_routes_list
parse_enum_list "--handoff/BENCH_DISPATCH_HANDOFF" "$handoff_arg" "inline,shared,mailbox,spsc,mpsc" selected_handoffs_list
parse_enum_list "--family/BENCH_DISPATCH_FAMILY" "$family_arg" "channel,mutex,semaphore" selected_families_list
parse_enum_list "--case/BENCH_DISPATCH_CASE" "$case_arg" "contention,parked,cancel,close" selected_cases_list
parse_enum_list "--operator/BENCH_DISPATCH_OPERATOR" "$operator_arg" "spawn,select,channel,timer" selected_operators_list
parse_tail_list

case "$lane_path_arg" in
  public | ffi | all) selected_lane_paths=()
    if [[ "$lane_path_arg" == "all" ]]; then selected_lane_paths=(public ffi)
    else selected_lane_paths=("$lane_path_arg"); fi
    ;;
  *)
    bad_arg "--lane-path/BENCH_DISPATCH_LANE_PATH must be public, ffi or all, got '$lane_path_arg'"
    ;;
esac

selected_contention_list=()
if [[ -z "$contention_arg" || ! "$contention_arg" =~ ^(off|on)(,(off|on))*$ ]]; then
  bad_arg "--contention/BENCH_DISPATCH_CONTENTION must be off, on or a comma-separated list of off,on, got '$contention_arg'"
fi
IFS=',' read -r -a _cont_toks <<<"$contention_arg"
for _cont in "${_cont_toks[@]}"; do
  if [[ "$_cont" == "off" ]]; then selected_contention_list+=(0); else selected_contention_list+=(1); fi
done

selected_native_paths=()
native_public=0
native_cdirect=0
case "$native_path_arg" in
  both) native_public=1; native_cdirect=1 ;;
  public) native_public=1 ;;
  c-direct) native_cdirect=1 ;;
  *)
    if [[ -z "$native_path_arg" || ! "$native_path_arg" =~ ^(public|c-direct)(,(public|c-direct))*$ ]]; then
      bad_arg "--native-path/BENCH_DISPATCH_NATIVE_PATH must be public, c-direct, both or a comma list of public,c-direct, got '$native_path_arg'"
    fi
    IFS=',' read -r -a _np_toks <<<"$native_path_arg"
    for _np in "${_np_toks[@]}"; do
      [[ "$_np" == "public" ]] && native_public=1
      [[ "$_np" == "c-direct" ]] && native_cdirect=1
    done
    ;;
esac
((native_public)) && selected_native_paths+=(public)
((native_cdirect)) && selected_native_paths+=(c-direct)
((${#selected_native_paths[@]} > 0)) || bad_arg "--native-path must select at least one path"

for st in "${streams_list[@]}"; do
  if ((iterations < st)); then
    bad_arg "--iterations ($iterations) must be at least --streams ($st)"
  fi
done

case "$variant_arg" in
  all)
    selected_variants=("${ALL_VARIANTS[@]}")
    ;;
  inline | shared | mailbox)
    selected_variants=("$variant_arg")
    ;;
  *)
    bad_arg "--variant/BENCH_DISPATCH_VARIANT must be inline, shared, mailbox or all, got '$variant_arg'"
    ;;
esac

case "$outcome_arg" in
  all)
    selected_outcomes=("${ALL_OUTCOMES[@]}")
    ;;
  join | cell)
    selected_outcomes=("$outcome_arg")
    ;;
  *)
    bad_arg "--outcome-cell/BENCH_DISPATCH_OUTCOME_CELL must be join, cell or all, got '$outcome_arg'"
    ;;
esac

selected_scenarios=()
if [[ "$scenario_arg" == "all" ]]; then
  selected_scenarios=("${SCENARIOS[@]}")
else
  selected_scenarios=("$scenario_arg")
fi

has_scenario() {
  local want="$1" s
  for s in "${selected_scenarios[@]}"; do
    [[ "$s" == "$want" ]] && return 0
  done
  return 1
}

has_dispatch=0
for s in "${selected_scenarios[@]}"; do
  [[ "$s" == "dispatch" ]] && has_dispatch=1
done
if ((has_dispatch == 0)) && [[ "$variant_arg" != "all" || "$outcome_arg" != "all" ]]; then
  bad_arg "--variant/--outcome-cell select dispatch variants and cannot be set when only lifecycle scenarios are selected"
fi

has_handoff_dispatch=0; has_scenario handoff-dispatch && has_handoff_dispatch=1
has_handoff_matrix=0; has_scenario handoff-matrix && has_handoff_matrix=1
has_native_sync=0; has_scenario native-sync && has_native_sync=1
has_machine_fastpath=0; has_scenario machine-fastpath && has_machine_fastpath=1

if ((capacity_given || burst_given)) && ((has_handoff_dispatch == 0 && has_handoff_matrix == 0)); then
  bad_arg "--capacity and --burst are valid for scenarios handoff-dispatch and handoff-matrix only"
fi
if ((arm_given || lane_path_given || wake_given)) && ((has_handoff_dispatch == 0)); then
  bad_arg "--arm, --lane-path and --wake are valid for scenario handoff-dispatch only"
fi
if ((route_given || handoff_given || contention_given)) && ((has_handoff_matrix == 0)); then
  bad_arg "--route, --handoff and --contention are valid for scenario handoff-matrix only"
fi
if ((tail_given)) && ((has_handoff_dispatch == 0 && has_handoff_matrix == 0)); then
  bad_arg "--tail is valid for scenarios handoff-dispatch and handoff-matrix only"
fi
if ((family_given || case_given || waiters_given || native_path_given)) && ((has_native_sync == 0)); then
  bad_arg "--family, --case, --waiters and --native-path are valid for scenario native-sync only"
fi
if ((operator_given)) && ((has_machine_fastpath == 0)); then
  bad_arg "--operator is valid for scenario machine-fastpath only"
fi
if [[ "$scenario_arg" == "native-sync" ]] && ((workers_given || streams_given)); then
  bad_arg "--workers and --streams are not supported for scenario native-sync"
fi
if [[ "$scenario_arg" == "machine-fastpath" ]] && ((workers_given || streams_given)); then
  bad_arg "--workers and --streams are not supported for scenario machine-fastpath"
fi

if [[ "$lane_path_arg" == "ffi" ]] && ((has_handoff_dispatch)); then
  if ((wake_given)); then
    bad_arg "--wake is not valid with --lane-path ffi (wakeMode is fixed none)"
  fi
  for w in "${workers_list[@]}"; do
    ((w == 1)) || bad_arg "--lane-path ffi requires --workers 1, got $w"
  done
  for st in "${streams_list[@]}"; do
    ((st == 1)) || bad_arg "--lane-path ffi requires --streams 1, got $st"
  done
fi

matrix_workers=()
if ((workers_default)); then
  matrix_workers=(2)
else
  for w in "${workers_list[@]}"; do
    if ((w >= 2)); then
      matrix_workers+=("$w")
    else
      if [[ "$scenario_arg" == "handoff-matrix" ]]; then
        bad_arg "handoff-matrix requires --workers >= 2, got $w"
      fi
    fi
  done
  if ((has_handoff_matrix)) && [[ "$scenario_arg" == "all" ]] && ((${#matrix_workers[@]} == 0)); then
    printf 'dispatch.sh: skipping handoff-matrix: no selected --workers value is >= 2\n' >&2
  fi
fi

# --- pinning ---------------------------------------------------------------------------------

pin_cpus=""
case "$pin_arg" in
  none)
    pin_cpus=""
    ;;
  first)
    allowed="$(awk '/^Cpus_allowed_list:/{print $2; exit}' /proc/self/status 2>/dev/null || true)"
    [[ -n "$allowed" ]] || setup_error "cannot read Cpus_allowed_list from /proc/self/status"
    first="${allowed%%,*}"
    first="${first%%-*}"
    [[ "$first" =~ ^[0-9]+$ ]] || setup_error "cannot parse the first allowed CPU from '$allowed'"
    pin_cpus="$first"
    ;;
  *)
    if [[ ! "$pin_arg" =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]]; then
      setup_error "bad --pin-cpus value '$pin_arg' (expected a CPU csv/ranges, first, or none)"
    fi
    pin_cpus="$pin_arg"
    ;;
esac

if [[ -n "$pin_cpus" ]]; then
  command -v taskset >/dev/null 2>&1 || setup_error "--pin-cpus '$pin_arg' needs taskset, which is not on PATH"
  if ! taskset -c "$pin_cpus" true >/dev/null 2>&1; then
    setup_error "taskset refused CPU pinning with '$pin_cpus'"
  fi
fi

# --- build -----------------------------------------------------------------------------------

if [[ ! -x "$binary_arg" ]]; then
  if ((build_force == 0)); then
    printf 'dispatch.sh: executable %s is missing; building perfDispatch\n' "$binary_arg" >&2
  fi
  build_force=1
fi

if ((build_force)); then
  printf 'dispatch.sh: building perfDispatch via nix develop -c lake build perfDispatch\n' >&2
  if ! nix develop -c lake build perfDispatch >&2; then
    setup_error "nix develop -c lake build perfDispatch failed"
  fi
fi

[[ -f "$binary_arg" && -x "$binary_arg" ]] || setup_error "perfDispatch executable not found or not executable at $binary_arg"

# --- temporary files, perf-stat preflight ----------------------------------------------------

tmpdir="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() {
  rm -rf "$tmpdir"
}
trap cleanup EXIT

out_file="$tmpdir/record.out"
perf_file="$tmpdir/perf-stat.out"
rss_file="$tmpdir/rss.out"

helper_binary=""
if ((has_native_sync)) && ((native_cdirect)); then
  helper_binary="$tmpdir/native-sync-direct"
  helper_src="$tmpdir/native-sync-direct.c"
  printf 'dispatch.sh: building native-sync-direct helper\n' >&2
  if ! nix develop -c bash -c 'lake build LeanIn:static netuv sync_core @leanin-core/LeanInCore:static.export' >&2; then
    setup_error "native-sync-direct helper library build failed"
  fi
  if ! nix develop -c bash -c "lake env lean --stdin -c '$helper_src' < '$repo_root/tests/lane-benchmark/native-sync-direct.lean'" >&2; then
    setup_error "native-sync-direct helper compile failed"
  fi
  [[ -s "$helper_src" ]] || setup_error "native-sync-direct helper produced no C output"
  if ! nix develop -c bash -c "lake env leanc -o '$helper_binary' '$helper_src' -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export leanin-core/.lake/build/lib/libsync_core.a .lake/build/lib/libnetuv.a -luv -pthread" >&2; then
    setup_error "native-sync-direct helper link failed"
  fi
  [[ -x "$helper_binary" ]] || setup_error "native-sync-direct helper executable was not produced"
fi

run_perf_probe() {
  local events="$1" err_path="$2"
  local st=0
  if command -v timeout >/dev/null 2>&1; then
    timeout 10 perf stat -e "$events" -x, -- true >/dev/null 2>"$err_path" || st=$?
  else
    perf stat -e "$events" -x, -- true >/dev/null 2>"$err_path" || st=$?
  fi
  return "$st"
}

classify_perf_probe_failure() {
  local err_path="$1"
  if grep -qiE 'permission|not permitted|paranoid|not allowed|operation not allowed|access denied|denied' "$err_path" 2>/dev/null; then
    printf 'perf-refused'
  else
    printf 'perf-failed'
  fi
}

perf_enabled=0
if ((perf_stat_arg)); then
  perf_enabled=1
fi
perf_available=0
perf_reason=""
perf_mode_resolved=""
rss_available=0

if ((perf_enabled)); then
  if [[ -n "$perf_stat_out_arg" ]]; then
    if ! : >>"$perf_stat_out_arg" 2>/dev/null; then
      setup_error "cannot write perf-stat output path $perf_stat_out_arg"
    fi
  fi
  if ! command -v perf >/dev/null 2>&1; then
    perf_reason="perf-not-found"
  else
    perf_probe_err="$tmpdir/perf-probe.err"
    if [[ "$perf_stat_mode" == "hardware" ]]; then
      if run_perf_probe "cycles" "$perf_probe_err"; then
        perf_mode_resolved="hardware"
      else
        perf_reason="$(classify_perf_probe_failure "$perf_probe_err")"
      fi
    elif [[ "$perf_stat_mode" == "software" ]]; then
      if run_perf_probe "task-clock,context-switches,page-faults" "$perf_probe_err"; then
        perf_mode_resolved="software"
      else
        perf_reason="$(classify_perf_probe_failure "$perf_probe_err")"
      fi
    else
      if run_perf_probe "cycles" "$perf_probe_err"; then
        perf_mode_resolved="hardware"
      else
        hw_reason="$(classify_perf_probe_failure "$perf_probe_err")"
        if [[ "$hw_reason" == "perf-refused" ]]; then
          perf_reason="perf-refused"
        elif run_perf_probe "task-clock,context-switches,page-faults" "$perf_probe_err"; then
          perf_mode_resolved="software"
        else
          perf_reason="$(classify_perf_probe_failure "$perf_probe_err")"
        fi
      fi
    fi
    if [[ -n "$perf_mode_resolved" ]]; then
      perf_available=1
    fi
  fi
  if ((perf_available)); then
    if [[ -x /usr/bin/time ]]; then
      rss_probe="$tmpdir/rss-probe.txt"
      rss_probe_status=0
      if command -v timeout >/dev/null 2>&1; then
        timeout 5 /usr/bin/time -f '__RSS__%M' -o "$rss_probe" true >/dev/null 2>&1 || rss_probe_status=$?
      else
        /usr/bin/time -f '__RSS__%M' -o "$rss_probe" true >/dev/null 2>&1 || rss_probe_status=$?
      fi
      if ((rss_probe_status == 0)) && grep -q '^__RSS__[0-9][0-9]*$' "$rss_probe" 2>/dev/null; then
        rss_available=1
      fi
    fi
  fi
fi

# --- record validation and invocation --------------------------------------------------------

validate_record() {
  local scenario="$1" mode="$2" repeat="$3" optkeys="$4" optvals="$5" record="$6"
  printf '%s\n' "$record" | awk \
    -v es="$scenario" -v em="$mode" -v er="$repeat" -v en="$iterations" \
    -v optkeys="$optkeys" -v optvals="$optvals" -v ecommit="$commit_expect" '
    BEGIN {
      required[1]="protocol"; required[2]="repeat"; required[3]="scenario"; required[4]="mode"
      required[5]="iterations"; required[6]="wallNs"; required[7]="nsPerOp"; required[8]="processWallMs"
      required[9]="processCpuUserMs"; required[10]="processCpuSysMs"; required[11]="processCpuMs"
      required[12]="cores"; required[13]="pinning"; required[14]="commit"; required[15]="kernel"
      required[16]="cpuPlatform"; required[17]="loadBefore"; required[18]="loadAfter"
      optN = (optkeys == "" ? 0 : split(optkeys, optKeyArr, ","))
      optValsN = (optvals == "" ? 0 : split(optvals, optValArr, ","))
      if (optN != optValsN) { bad = "internal optional expectation mismatch"; exit }
      bad = ""
    }
    {
      n = split($0, parts, "|")
      if (n != 19 + optN) {
        bad = "expected " (19 + optN) " fields, got " n
        exit
      }
      if (parts[1] != "bench") { bad = "missing bench prefix"; exit }
      seen["bench"] = 1
      parseBad = ""
      for (i = 2; i <= n; i++) {
        tok = parts[i]
        p = index(tok, "=")
        if (p <= 1) { parseBad = "token " i " is not key=value"; break }
        key = substr(tok, 1, p - 1)
        val = substr(tok, p + 1)
        if (val == "") { parseBad = "empty value for key " key; break }
        if (seen[key]++) { parseBad = "duplicate key " key; break }
        t = i - 1
        if (t <= 18) {
          if (key != required[t]) { parseBad = "key " i " is " key ", expected " required[t]; break }
        } else {
          oi = t - 18
          if (oi > optN) { parseBad = "unexpected field " key; break }
          if (key != optKeyArr[oi]) {
            parseBad = "optional key " i " is " key ", expected " optKeyArr[oi]; break
          }
        }
        vals[key] = val
      }
      if (parseBad != "") { bad = parseBad; exit }
      for (i = 1; i <= 18; i++) {
        if (!(required[i] in vals)) { bad = "missing key " required[i]; exit }
      }
      if (vals["protocol"] != "1") { bad = "protocol is not 1"; exit }
      if (vals["scenario"] != es) { bad = "scenario mismatch"; exit }
      if (es == "machine-fastpath" && vals["mode"] !~ /^(async|cps|direct)$/) {
        bad = "invalid machine-fastpath mode " vals["mode"]; exit
      }
      if (vals["mode"] != em) { bad = "mode mismatch"; exit }
      if (vals["repeat"] != er) { bad = "repeat mismatch"; exit }
      if (vals["iterations"] != en) { bad = "iterations mismatch"; exit }
      if (ecommit != "" && vals["commit"] != ecommit) {
        bad = "commit mismatch: got " vals["commit"] ", expected " ecommit; exit
      }
      if (vals["commit"] == "") { bad = "empty commit value"; exit }
      numeric[1]="protocol"; numeric[2]="repeat"; numeric[3]="iterations"; numeric[4]="wallNs"
      numeric[5]="nsPerOp"; numeric[6]="processWallMs"; numeric[7]="processCpuUserMs"
      numeric[8]="processCpuSysMs"; numeric[9]="processCpuMs"; numeric[10]="cores"
      for (i = 1; i <= 10; i++) {
        k = numeric[i]
        if (vals[k] !~ /^[0-9]+$/) { bad = "non-numeric value for " k; exit }
      }
      enumKey["variant"]=1; enumKey["outcomeCell"]=1; enumKey["arm"]=1; enumKey["path"]=1
      enumKey["wakeMode"]=1; enumKey["tail"]=1; enumKey["route"]=1; enumKey["handoff"]=1
      enumKey["family"]=1; enumKey["case"]=1; enumKey["operator"]=1
      for (i = 1; i <= optN; i++) {
        k = optKeyArr[i]
        expected = optValArr[i]
        if (!(k in vals)) { bad = "missing optional key " k; exit }
        if (k == "variant" && vals[k] !~ /^(inline|shared|mailbox)$/) {
          bad = "invalid variant value " vals[k]; exit
        }
        if (k == "outcomeCell" && vals[k] !~ /^(join|cell)$/) {
          bad = "invalid outcomeCell value " vals[k]; exit
        }
        if (k == "arm" && vals[k] !~ /^(spsc|mpsc|channel|home)$/) {
          bad = "invalid arm value " vals[k]; exit
        }
        if (k == "path" && vals[k] !~ /^(public|ffi|c-direct)$/) {
          bad = "invalid path value " vals[k]; exit
        }
        if (k == "wakeMode" && vals[k] !~ /^(scheduler|native-poll|external|none)$/) {
          bad = "invalid wakeMode value " vals[k]; exit
        }
        if (k == "tail" && vals[k] !~ /^(none|close|drain|cancel)$/) {
          bad = "invalid tail value " vals[k]; exit
        }
        if (k == "route" && vals[k] !~ /^(pinned-to-shared|shared-to-pinned|external)$/) {
          bad = "invalid route value " vals[k]; exit
        }
        if (k == "handoff" && vals[k] !~ /^(inline|shared|mailbox|spsc|mpsc)$/) {
          bad = "invalid handoff value " vals[k]; exit
        }
        if (k == "family" && vals[k] !~ /^(channel|mutex|semaphore)$/) {
          bad = "invalid family value " vals[k]; exit
        }
        if (k == "case" && vals[k] !~ /^(contention|parked|cancel|close)$/) {
          bad = "invalid case value " vals[k]; exit
        }
        if (k == "operator" && vals[k] !~ /^(spawn|select|channel|timer)$/) {
          bad = "invalid operator value " vals[k]; exit
        }
        if (k == "contention" && vals[k] !~ /^(0|1)$/) {
          bad = "invalid contention value " vals[k]; exit
        }
        if (expected != "*" && vals[k] != expected) {
          bad = "optional field " k " is " vals[k] ", expected " expected; exit
        }
        if (!(k in enumKey) && vals[k] !~ /^[0-9]+$/) {
          bad = "non-numeric optional value for " k; exit
        }
      }
      if (es == "machine-fastpath") {
        if (vals["completed"] !~ /^[0-9]+$/ || (vals["completed"] + 0) != (vals["iterations"] + 0)) {
          bad = "completed " vals["completed"] " does not equal iterations " vals["iterations"]; exit
        }
        if (vals["samples"] !~ /^[0-9]+$/ || (vals["samples"] + 0) != (vals["iterations"] + 0)) {
          bad = "samples " vals["samples"] " does not equal iterations " vals["iterations"]; exit
        }
      }
      if (("p50Ns" in vals) && ("p99Ns" in vals) && ("p999Ns" in vals)) {
        if (vals["p50Ns"] + 0 > vals["p99Ns"] + 0) { bad = "p50Ns exceeds p99Ns"; exit }
        if (vals["p99Ns"] + 0 > vals["p999Ns"] + 0) { bad = "p99Ns exceeds p999Ns"; exit }
      }
    }
    END {
      if (bad != "") {
        printf "dispatch.sh: malformed record for scenario=%s mode=%s repeat=%s: %s\n", es, em, er, bad > "/dev/stderr"
        exit 1
      }
      if (NR != 1) {
        printf "dispatch.sh: malformed record for scenario=%s mode=%s repeat=%s: expected exactly one line\n", es, em, er > "/dev/stderr"
        exit 1
      }
    }
  '
}

perf_event_value() {
  local ev="$1" file="$2" kind="${3:-int}"
  awk -F, -v ev="$ev" -v kind="$kind" '
    /^#/ { next }
    {
      for (i = 2; i <= NF; i++) {
        f = $i
        gsub(/^[ \t]+|[ \t]+$/, "", f)
        if (f == ev || index(f, ev ":") == 1) {
          v = $1
          gsub(/^[ \t]+|[ \t]+$/, "", v)
          if (kind == "decimal") {
            if (v ~ /^[0-9]+(\.[0-9]+)?$/) { print v; exit }
          } else if (v ~ /^[0-9]+$/) { print v; exit }
        }
      }
    }
  ' "$file" 2>/dev/null
}

emit_sidecar() {
  local scenario="$1" mode="$2" repeat="$3" cmd="$4"
  ((perf_enabled)) || return 0
  local line="" reason="" cycles="" instructions="" ctx="" pf="" rss="na" parsed=""
  if ((perf_available)); then
    if ((rss_available)); then
      parsed="$(sed -n 's/^__RSS__\([0-9][0-9]*\)$/\1/p' "$rss_file" 2>/dev/null | head -n1 || true)"
      if [[ -n "$parsed" ]]; then
        rss="$parsed"
      fi
    fi
    if [[ "$perf_mode_resolved" == "software" ]]; then
      local task_clock=""
      task_clock="$(perf_event_value task-clock "$perf_file" decimal)"
      ctx="$(perf_event_value context-switches "$perf_file")"
      pf="$(perf_event_value page-faults "$perf_file")"
      if [[ -n "$task_clock" && -n "$ctx" && -n "$pf" ]]; then
        line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=software|cycles=na|instructions=na|taskClockMs=$task_clock|contextSwitches=$ctx|pageFaults=$pf|rssKb=$rss|command=$cmd"
      else
        line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=unavailable|reason=perf-failed|cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na|command=$cmd"
      fi
    else
      cycles="$(perf_event_value cycles "$perf_file")"
      instructions="$(perf_event_value instructions "$perf_file")"
      ctx="$(perf_event_value context-switches "$perf_file")"
      pf="$(perf_event_value page-faults "$perf_file")"
      if [[ -n "$cycles" && -n "$instructions" && -n "$ctx" && -n "$pf" ]]; then
        line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=ok|cycles=$cycles|instructions=$instructions|contextSwitches=$ctx|pageFaults=$pf|rssKb=$rss|command=$cmd"
      else
        line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=unavailable|reason=perf-failed|cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na|command=$cmd"
      fi
    fi
  else
    line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=unavailable|reason=$perf_reason|cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na|command=$cmd"
  fi
  if [[ -n "$perf_stat_out_arg" ]]; then
    if ! printf '%s\n' "$line" >>"$perf_stat_out_arg"; then
      setup_error "cannot append to perf-stat output path $perf_stat_out_arg"
    fi
  else
    printf '%s\n' "$line" >&2
  fi
}

emit_invocation() {
  local scenario="$1" variant="$2" outcome="$3" workers="$4" streams="$5" repeat="$6"
  local args=(--scenario "$scenario" --mode "$mode_arg" --iterations "$iterations" --repeat "$repeat" \
    --workers "$workers" --streams "$streams")
  if ((commit_set)); then
    args+=(--commit "$commit_arg")
  fi
  local optkeys="" optvals=""
  if [[ "$scenario" == "dispatch" ]]; then
    args+=(--variant "$variant" --outcome-cell "$outcome")
    optkeys="workers,streams,variant,outcomeCell,dispatched,completed,samples,p50Ns,p99Ns,p999Ns"
    optvals="$workers,$streams,$variant,$outcome,$iterations,$iterations,$iterations,*,*,*"
  else
    optkeys="workers,streams,completed,samples,p50Ns,p99Ns,p999Ns"
    optvals="$workers,$streams,$iterations,$iterations,*,*,*"
  fi

  local status=0
  local existing_lib_path="${LD_LIBRARY_PATH:-}"
  local child_lib_path="$repo_root/.lake/build/lib"
  if [[ -n "$existing_lib_path" ]]; then
    child_lib_path="$child_lib_path:$existing_lib_path"
  fi

  local cmd=()
  if [[ -n "$pin_cpus" ]]; then
    cmd+=(taskset -c "$pin_cpus")
  fi
  if ((perf_enabled && perf_available)); then
    rm -f "$perf_file" "$rss_file"
    local perf_events="cycles,instructions,context-switches,page-faults"
    if [[ "$perf_mode_resolved" == "software" ]]; then
      perf_events="task-clock,context-switches,page-faults"
    fi
    cmd+=(perf stat -e "$perf_events" -x, -o "$perf_file" --)
    if ((rss_available)); then
      cmd+=(/usr/bin/time -f '__RSS__%M' -o "$rss_file")
    fi
  fi
  cmd+=("$binary_arg" "${args[@]}")

  : >"$out_file"
  LD_LIBRARY_PATH="$child_lib_path" "${cmd[@]}" >"$out_file" || status=$?
  if ((status != 0)); then
    printf 'dispatch.sh: executable failed: scenario=%s variant=%s outcomeCell=%s workers=%s streams=%s repeat=%s status=%d\n' \
      "$scenario" "${variant:-none}" "${outcome:-none}" "$workers" "$streams" "$repeat" "$status" >&2
    exit 1
  fi
  mapfile -t rec_lines <"$out_file"
  if ((${#rec_lines[@]} != 1)); then
    printf 'dispatch.sh: malformed record for scenario=%s mode=%s repeat=%s: expected 1 line, got %d\n' \
      "$scenario" "$mode_arg" "$repeat" "${#rec_lines[@]}" >&2
    exit 1
  fi
  local record="${rec_lines[0]}"
  validate_record "$scenario" "$mode_arg" "$repeat" "$optkeys" "$optvals" "$record" || exit 1
  printf '%s\n' "$record"

  local raw_command="$binary_arg ${args[*]}"
  local sanitized_command
  sanitized_command="$(printf '%s' "$raw_command" | tr '\r\n' '  ' | sed 's/|/\//g')"
  emit_sidecar "$scenario" "$mode_arg" "$repeat" "$sanitized_command"
}

emit_generic() {
  local scenario="$1" mode="$2" repeat="$3" binary="$4" optkeys="$5" optvals="$6"
  shift 6
  local -a args=("$@")
  local status=0
  local existing_lib_path="${LD_LIBRARY_PATH:-}"
  local child_lib_path="$repo_root/.lake/build/lib"
  if [[ -n "$existing_lib_path" ]]; then
    child_lib_path="$child_lib_path:$existing_lib_path"
  fi

  local cmd=()
  if [[ -n "$pin_cpus" ]]; then
    cmd+=(taskset -c "$pin_cpus")
  fi
  if ((perf_enabled && perf_available)); then
    rm -f "$perf_file" "$rss_file"
    local perf_events="cycles,instructions,context-switches,page-faults"
    if [[ "$perf_mode_resolved" == "software" ]]; then
      perf_events="task-clock,context-switches,page-faults"
    fi
    cmd+=(perf stat -e "$perf_events" -x, -o "$perf_file" --)
    if ((rss_available)); then
      cmd+=(/usr/bin/time -f '__RSS__%M' -o "$rss_file")
    fi
  fi
  cmd+=("$binary" "${args[@]}")

  : >"$out_file"
  LD_LIBRARY_PATH="$child_lib_path" "${cmd[@]}" >"$out_file" || status=$?
  if ((status != 0)); then
    printf 'dispatch.sh: executable failed: scenario=%s mode=%s repeat=%s binary=%s status=%d\n' \
      "$scenario" "$mode" "$repeat" "$binary" "$status" >&2
    exit 1
  fi
  mapfile -t rec_lines <"$out_file"
  if ((${#rec_lines[@]} != 1)); then
    printf 'dispatch.sh: malformed record for scenario=%s mode=%s repeat=%s: expected 1 line, got %d\n' \
      "$scenario" "$mode" "$repeat" "${#rec_lines[@]}" >&2
    exit 1
  fi
  local record="${rec_lines[0]}"
  validate_record "$scenario" "$mode" "$repeat" "$optkeys" "$optvals" "$record" || exit 1
  printf '%s\n' "$record"

  local raw_command="$binary ${args[*]}"
  local sanitized_command
  sanitized_command="$(printf '%s' "$raw_command" | tr '\r\n' '  ' | sed 's/|/\//g')"
  emit_sidecar "$scenario" "$mode" "$repeat" "$sanitized_command"
}

hd_emitted=0
m_emitted=0
ns_emitted=0
mf_emitted=0

for s in "${selected_scenarios[@]}"; do
  case "$s" in
    dispatch)
      for v in "${selected_variants[@]}"; do
        for o in "${selected_outcomes[@]}"; do
          for w in "${workers_list[@]}"; do
            for st in "${streams_list[@]}"; do
              for ((r = 1; r <= repeats; r++)); do
                emit_invocation dispatch "$v" "$o" "$w" "$st" "$r"
              done
            done
          done
        done
      done
      ;;
    lifecycle-join | lifecycle-rawcell | lifecycle-outcome | lifecycle-spawn-cancel)
      for w in "${workers_list[@]}"; do
        for st in "${streams_list[@]}"; do
          for ((r = 1; r <= repeats; r++)); do
            emit_invocation "$s" "" "" "$w" "$st" "$r"
          done
        done
      done
      ;;
    handoff-dispatch)
      for arm in "${selected_arms_list[@]}"; do
        for path in "${selected_lane_paths[@]}"; do
          if [[ "$path" == "ffi" && "$arm" == "home" ]]; then
            if [[ "$scenario_arg" != "all" ]] && ((${#selected_arms_list[@]} == 1)); then
              bad_arg "single-thread FFI baseline is not defined for arm home"
            fi
            printf 'dispatch.sh: skipping handoff-dispatch arm=home path=ffi (not supported)\n' >&2
            continue
          fi
          if [[ "$path" == "ffi" ]]; then
            wakes_for_path=(none)
            workers_for_path=(1)
            streams_for_path=(1)
          else
            wakes_for_path=()
            for wk in "${selected_wakes_list[@]}"; do
              if [[ "$arm" == "home" && ( "$wk" == "native-poll" || "$wk" == "external" ) ]]; then
                if [[ "$scenario_arg" != "all" ]] && ((${#selected_arms_list[@]} == 1 && ${#selected_wakes_list[@]} == 1)); then
                  bad_arg "arm home is not supported for wake mode '$wk'"
                fi
                printf 'dispatch.sh: skipping handoff-dispatch arm=home wake=%s (not supported)\n' "$wk" >&2
                continue
              fi
              wakes_for_path+=("$wk")
            done
            ((${#wakes_for_path[@]} > 0)) || continue
            workers_for_path=("${workers_list[@]}")
            streams_for_path=("${streams_list[@]}")
          fi
          for cap in "${capacity_list[@]}"; do
            if [[ "$arm" == "spsc" ]] && ! is_power_of_two "$cap"; then
              if [[ "$scenario_arg" != "all" ]] && ((${#selected_arms_list[@]} == 1 && ${#capacity_list[@]} == 1)); then
                bad_arg "spsc capacity must be a power of two, got $cap"
              fi
              printf 'dispatch.sh: skipping handoff-dispatch arm=spsc capacity=%s (not a power of two)\n' "$cap" >&2
              continue
            fi
            for burst in "${burst_list[@]}"; do
              for wk in "${wakes_for_path[@]}"; do
                wake_mode="none"
                if [[ "$path" == "public" ]]; then wake_mode="$wk"; fi
                for tail in "${SELECTED_TAILS[@]}"; do
                  tail_ok=0
                  case "$arm:$tail" in
                    spsc:none | spsc:close | spsc:drain | spsc:cancel) tail_ok=1 ;;
                    mpsc:none | mpsc:close | mpsc:drain) tail_ok=1 ;;
                    channel:none | channel:close | channel:drain) tail_ok=1 ;;
                    home:none | home:close) tail_ok=1 ;;
                  esac
                  if ((tail_ok == 0)); then
                    if [[ "$scenario_arg" != "all" ]] && ((${#selected_arms_list[@]} == 1 && ${#SELECTED_TAILS[@]} == 1)); then
                      bad_arg "tail '$tail' is not supported for arm '$arm'"
                    fi
                    printf 'dispatch.sh: skipping handoff-dispatch arm=%s tail=%s (not supported)\n' "$arm" "$tail" >&2
                    continue
                  fi
                  for w in "${workers_for_path[@]}"; do
                    for st in "${streams_for_path[@]}"; do
                      for ((r = 1; r <= repeats; r++)); do
                        hd_args=(--scenario handoff-dispatch --mode cps --iterations "$iterations" --repeat "$r" --workers "$w" --streams "$st" --capacity "$cap" --burst "$burst" --arm "$arm" --path "$path" --tail "$tail")
                        if [[ "$path" == "public" ]]; then hd_args+=(--wake "$wk"); fi
                        if ((commit_set)); then hd_args+=(--commit "$commit_arg"); fi
                        hd_keys="workers,streams,capacity,burst,arm,path,wakeMode,tail,dispatched,completed,samples,p50Ns,p99Ns,p999Ns"
                        hd_vals="$w,$st,$cap,$burst,$arm,$path,$wake_mode,$tail,$((iterations * burst)),$((iterations * burst)),$iterations,*,*,*"
                        emit_generic handoff-dispatch cps "$r" "$binary_arg" "$hd_keys" "$hd_vals" "${hd_args[@]}"
                        hd_emitted=$((hd_emitted + 1))
                      done
                    done
                  done
                done
              done
            done
          done
        done
      done
      ;;
    handoff-matrix)
      if ((${#matrix_workers[@]} == 0)); then
        printf 'dispatch.sh: skipping handoff-matrix: no applicable --workers value >= 2\n' >&2
        continue
      fi
      for route in "${selected_routes_list[@]}"; do
        for handoff in "${selected_handoffs_list[@]}"; do
          pair_ok=0
          case "$route:$handoff" in
            pinned-to-shared:inline | pinned-to-shared:shared) pair_ok=1 ;;
            shared-to-pinned:mailbox | shared-to-pinned:spsc | shared-to-pinned:mpsc) pair_ok=1 ;;
            external:inline | external:spsc | external:mpsc) pair_ok=1 ;;
          esac
          if ((pair_ok == 0)); then
            if [[ "$scenario_arg" != "all" ]] && ((${#selected_routes_list[@]} == 1 && ${#selected_handoffs_list[@]} == 1)); then
              bad_arg "handoff '$handoff' is not valid for route $route"
            fi
            printf 'dispatch.sh: skipping handoff-matrix route=%s handoff=%s (not supported)\n' "$route" "$handoff" >&2
            continue
          fi
          for cap in "${capacity_list[@]}"; do
            if [[ "$handoff" == "spsc" ]] && ! is_power_of_two "$cap"; then
              if [[ "$scenario_arg" != "all" ]] && ((${#selected_handoffs_list[@]} == 1 && ${#capacity_list[@]} == 1)); then
                bad_arg "spsc capacity must be a power of two, got $cap"
              fi
              printf 'dispatch.sh: skipping handoff-matrix handoff=spsc capacity=%s (not a power of two)\n' "$cap" >&2
              continue
            fi
            for burst in "${burst_list[@]}"; do
              for cont in "${selected_contention_list[@]}"; do
                for tail in "${SELECTED_TAILS[@]}"; do
                  tail_ok=0
                  case "$handoff:$tail" in
                    inline:none | shared:none) tail_ok=1 ;;
                    mailbox:none | mailbox:close) tail_ok=1 ;;
                    spsc:none | spsc:close | spsc:drain | spsc:cancel) tail_ok=1 ;;
                    mpsc:none | mpsc:close | mpsc:drain) tail_ok=1 ;;
                  esac
                  if ((tail_ok == 0)); then
                    if [[ "$scenario_arg" != "all" ]] && ((${#selected_handoffs_list[@]} == 1 && ${#SELECTED_TAILS[@]} == 1)); then
                      bad_arg "tail '$tail' is not supported for handoff '$handoff'"
                    fi
                    printf 'dispatch.sh: skipping handoff-matrix handoff=%s tail=%s (not supported)\n' "$handoff" "$tail" >&2
                    continue
                  fi
                  for w in "${matrix_workers[@]}"; do
                    for st in "${streams_list[@]}"; do
                      for ((r = 1; r <= repeats; r++)); do
                        hm_args=(--scenario handoff-matrix --mode cps --iterations "$iterations" --repeat "$r" --workers "$w" --streams "$st" --capacity "$cap" --burst "$burst" --route "$route" --handoff "$handoff" --contention "$cont" --tail "$tail")
                        if ((commit_set)); then hm_args+=(--commit "$commit_arg"); fi
                        hm_keys="workers,streams,capacity,burst,route,handoff,contention,tail,dispatched,completed,samples,p50Ns,p99Ns,p999Ns"
                        hm_vals="$w,$st,$cap,$burst,$route,$handoff,$cont,$tail,$((iterations * burst)),$((iterations * burst)),$iterations,*,*,*"
                        emit_generic handoff-matrix cps "$r" "$binary_arg" "$hm_keys" "$hm_vals" "${hm_args[@]}"
                        m_emitted=$((m_emitted + 1))
                      done
                    done
                  done
                done
              done
            done
          done
        done
      done
      ;;
    native-sync)
      for fam in "${selected_families_list[@]}"; do
        for casev in "${selected_cases_list[@]}"; do
          if [[ "$casev" == "close" && "$fam" != "channel" ]]; then
            if [[ "$scenario_arg" != "all" ]] && ((${#selected_families_list[@]} == 1 && ${#selected_cases_list[@]} == 1)); then
              bad_arg "case close is only supported for family channel"
            fi
            printf 'dispatch.sh: skipping native-sync family=%s case=close (not supported)\n' "$fam" >&2
            continue
          fi
          for wait in "${waiters_list[@]}"; do
            for ((r = 1; r <= repeats; r++)); do
              for npath in "${selected_native_paths[@]}"; do
                if [[ "$npath" == "public" ]]; then
                  ns_args=(--scenario native-sync --mode "$mode_arg" --iterations "$iterations" --repeat "$r" --family "$fam" --case "$casev" --waiters "$wait")
                  if ((commit_set)); then ns_args+=(--commit "$commit_arg"); fi
                  ns_keys="family,path,case,waiters,completed,samples,p50Ns,p99Ns,p999Ns"
                  ns_vals="$fam,public,$casev,$wait,$iterations,$iterations,*,*,*"
                  emit_generic native-sync "$mode_arg" "$r" "$binary_arg" "$ns_keys" "$ns_vals" "${ns_args[@]}"
                  ns_emitted=$((ns_emitted + 1))
                else
                  [[ -x "$helper_binary" ]] || setup_error "native-sync-direct helper was not built"
                  cd_args=(--mode "$mode_arg" --iterations "$iterations" --repeat "$r" --family "$fam" --case "$casev" --waiters "$wait")
                  if ((commit_set)); then cd_args+=(--commit "$commit_arg"); fi
                  cd_keys="family,path,case,waiters,completed,samples,p50Ns,p99Ns,p999Ns"
                  cd_vals="$fam,c-direct,$casev,$wait,$iterations,$iterations,*,*,*"
                  emit_generic native-sync "$mode_arg" "$r" "$helper_binary" "$cd_keys" "$cd_vals" "${cd_args[@]}"
                  ns_emitted=$((ns_emitted + 1))
                fi
              done
            done
          done
        done
      done
      ;;
    machine-fastpath)
      for op in "${selected_operators_list[@]}"; do
        for ((r = 1; r <= repeats; r++)); do
          mf_args=(--scenario machine-fastpath --mode "$mode_arg" --iterations "$iterations" --repeat "$r" --operator "$op")
          if ((commit_set)); then mf_args+=(--commit "$commit_arg"); fi
          mf_keys="operator,completed,samples,p50Ns,p99Ns,p999Ns"
          mf_vals="$op,$iterations,$iterations,*,*,*"
          emit_generic machine-fastpath "$mode_arg" "$r" "$binary_arg" "$mf_keys" "$mf_vals" "${mf_args[@]}"
          mf_emitted=$((mf_emitted + 1))
        done
      done
      ;;
  esac
done

if [[ "$scenario_arg" != "all" ]]; then
  case "$scenario_arg" in
    handoff-dispatch) ((hd_emitted > 0)) || bad_arg "no applicable handoff-dispatch selections" ;;
    handoff-matrix) ((m_emitted > 0)) || bad_arg "no applicable handoff-matrix selections" ;;
    native-sync) ((ns_emitted > 0)) || bad_arg "no applicable native-sync selections" ;;
    machine-fastpath) ((mf_emitted > 0)) || bad_arg "no applicable machine-fastpath selections" ;;
  esac
fi

exit 0

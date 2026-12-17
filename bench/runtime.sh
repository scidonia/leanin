#!/usr/bin/env bash
#
# Driver for the LeanIn runtime benchmark protocol (BENCH-RECORD).
#
# Usage, from the repository root:
#   nix develop -c bash bench/runtime.sh [options]
#   bash bench/runtime.sh [options]
#
# The executable runs exactly one scenario/mode in one process and prints one `bench|...` record
# line. This driver emits the calibration control records first for each selected mode, then every
# selected applicable scenario/mode pair for each selected axis value and repeat. Only `bench|...`
# records and --list/--help text go to stdout; diagnostics, build output and unavailable sidecar
# lines not redirected by --perf-stat-out go to stderr.
#
# Exit 0: every expected record was produced.
# Exit 1: an executable invocation failed, or a record was missing or malformed.
# Exit 2: bad argument, unsupported explicit selection, build failure, or pinning setup failure.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'runtime.sh: setup error: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'runtime.sh: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

SCENARIOS=(calibration spawn-join cross-worker-wake channel mailbox mutex semaphore timer pinned-lane owner-lane cancellation-cleanup carrier-scaling worker0-contention wake-same-carrier wake-cross-worker wake-owner-lane wake-timer)
ALL_MODES=(async cps vm)

# Options with environment defaults (CLI overrides the environment).
scenario_arg="${BENCH_SCENARIO:-all}"
mode_arg="${BENCH_MODE:-}"
modes_arg="${BENCH_MODES:-}"
iterations_arg="${BENCH_ITERATIONS:-1000}"
repeats_arg="${BENCH_REPEATS:-1}"
pin_arg="${BENCH_PIN_CPUS:-first}"
binary_arg="${BENCH_BINARY:-.lake/build/bin/perfBench}"
build_force="${BENCH_BUILD:-0}"
carriers_arg="${BENCH_CARRIERS:-default}"
waiters_arg="${BENCH_WAITERS:-1}"
stage_arg="${BENCH_WAKE_STAGE:-full}"
saturator_arg="${BENCH_SATURATOR:-off}"
saturator_spins_arg="${BENCH_SATURATOR_SPINS:-10000}"
latency_env="${BENCH_LATENCY:-0}"
perf_stat_env="${BENCH_PERF_STAT:-0}"
perf_stat_out="${BENCH_PERF_STAT_OUT:-}"
perf_stat_mode_arg="${BENCH_PERF_STAT_MODE:-auto}"
commit_arg="${BENCH_COMMIT:-}"
list_flag=0
help_flag=0
perf_stat_mode_given=0

carriers_given=0
waiters_given=0
stage_given=0
saturator_given=0
saturator_spins_given=0
[[ -n "${BENCH_CARRIERS:-}" ]] && carriers_given=1
[[ -n "${BENCH_WAITERS:-}" ]] && waiters_given=1
[[ -n "${BENCH_WAKE_STAGE:-}" ]] && stage_given=1
[[ -n "${BENCH_SATURATOR:-}" ]] && saturator_given=1
[[ -n "${BENCH_SATURATOR_SPINS:-}" ]] && saturator_spins_given=1

case "$build_force" in
  0 | 1) ;;
  '') build_force=0 ;;
  *)
    printf 'runtime.sh: bad value for BENCH_BUILD: %s (expected 0 or 1)\n' "$build_force" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'runtime.sh: setup error: %s\n' "$1" >&2
  exit 2
}

bad_arg() {
  printf 'runtime.sh: %s\n' "$1" >&2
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
    --modes)
      (($# >= 2)) || bad_arg "--modes needs a value"
      [[ -n "$2" ]] || bad_arg "--modes needs a nonempty value"
      modes_arg="$2"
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
    --carriers)
      (($# >= 2)) || bad_arg "--carriers needs a value"
      carriers_arg="$2"
      carriers_given=1
      shift 2
      ;;
    --waiters)
      (($# >= 2)) || bad_arg "--waiters needs a value"
      waiters_arg="$2"
      waiters_given=1
      shift 2
      ;;
    --stage)
      (($# >= 2)) || bad_arg "--stage needs a value"
      stage_arg="$2"
      stage_given=1
      shift 2
      ;;
    --saturator)
      (($# >= 2)) || bad_arg "--saturator needs a value"
      saturator_arg="$2"
      saturator_given=1
      shift 2
      ;;
    --saturator-spins)
      (($# >= 2)) || bad_arg "--saturator-spins needs a value"
      saturator_spins_arg="$2"
      saturator_spins_given=1
      shift 2
      ;;
    --latency)
      latency_env=1
      shift
      ;;
    --perf-stat)
      perf_stat_env=1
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
      [[ -n "$2" ]] || bad_arg "--perf-stat-out needs a nonempty value"
      perf_stat_out="$2"
      shift 2
      ;;
    --commit)
      (($# >= 2)) || bad_arg "--commit needs a value"
      [[ -n "$2" ]] || bad_arg "--commit needs a nonempty value"
      commit_arg="$2"
      shift 2
      ;;
    --build)
      build_force=1
      shift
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
Usage: bench/runtime.sh [options]

Runs the perfBench executable for each selected applicable scenario/mode pair and repeat,
emitting the calibration control records first for each selected mode.

Options:
  --scenario <name|all>       scenario to run (default all; env BENCH_SCENARIO)
  --mode <async|cps|vm|all>   one mode or all modes (default all; env BENCH_MODE)
  --modes <csv>               comma-separated modes, e.g. async,cps (env BENCH_MODES)
  --iterations <N>            iterations per invocation (default 1000; env BENCH_ITERATIONS)
  --repeats <N>               repeated invocations per pair, repeat=1..N (default 1; env BENCH_REPEATS)
  --pin-cpus <csv|first|none> CPU pinning for each invocation (default first; env BENCH_PIN_CPUS)
  --binary <path>             perfBench executable (default .lake/build/bin/perfBench; env BENCH_BINARY)
  --carriers <csv|default>    carrier counts (default default; env BENCH_CARRIERS)
  --waiters <csv>             waiter counts for carrier-scaling and wake-* (default 1; env BENCH_WAITERS)
  --stage <csv>               stages for wake-* (full, park, placement, wake; default full; env BENCH_WAKE_STAGE)
  --saturator <off|on>        saturator arm for worker0-contention (default off; env BENCH_SATURATOR)
  --saturator-spins <N>       spin count for worker0-contention (default 10000; env BENCH_SATURATOR_SPINS)
  --latency                   collect per-operation latency percentiles (env BENCH_LATENCY=1)
  --perf-stat                 emit a perfstat| sidecar line per invocation (env BENCH_PERF_STAT=1)
  --perf-stat-mode <auto|hardware|software>
                              perf counter mode: auto prefers hardware counters and falls back to
                              software counters only on a non-permission failure (default auto;
                              env BENCH_PERF_STAT_MODE; requires --perf-stat)
  --perf-stat-out <path>      append perfstat| lines to path instead of stderr (env BENCH_PERF_STAT_OUT)
  --commit <sha>              pass --commit to perfBench and require every record commit to match
                              the sanitized value (default unset; env BENCH_COMMIT)
  --build                     force `nix develop -c lake build perfBench` (env BENCH_BUILD=1)
  --list                      print the scenario/mode list and exit
  --help                      print this help and exit

Set at most one of --mode/--modes (or BENCH_MODE/BENCH_MODES). Relative --binary paths resolve from
the repository root. Unsupported scenario/mode pairs are skipped with a stderr note when the
selection also contains applicable pairs; a specific scenario with no applicable selected mode is
an error (exit 2). Selection order: calibration records first for each selected mode and repeat;
then selected scenarios in canonical order, selected modes, carrier values, waiter values, stage
values, saturator value and repeat 1..R.
EOF
}

print_list() {
  cat <<'EOF'
scenario|calibration|modes=async,cps,vm|description=stock IO.asTask spawn+join host control; mode is a label only
scenario|spawn-join|modes=async,cps|description=N task spawn and join cycles
scenario|cross-worker-wake|modes=async,cps|description=N Join wake deliveries from a second carrier to a waiter parked on another
scenario|channel|modes=async,cps|description=N bounded Channel send and receive round trips
scenario|mailbox|modes=cps|description=N ParkedLane.Home offer and Ticket completion cycles on an attached lane
scenario|mutex|modes=async,cps|description=N uncontended Mutex lock and unlock pairs
scenario|semaphore|modes=async,cps|description=N uncontended Semaphore acquire and release pairs
scenario|timer|modes=async,cps,vm|description=N sequential timer waits on a virtual HarnessClock
scenario|pinned-lane|modes=async,cps,vm|description=N pinned-lane push and take deliveries; mode is a label only
scenario|owner-lane|modes=cps|description=N channel-owner-lane wake deliveries with the retry on the recorded owner
scenario|cancellation-cleanup|modes=async,cps,vm|description=N cancellations with finalizer or scope cleanup observed exactly once
scenario|carrier-scaling|modes=cps|description=N cross-carrier Join-wake deliveries across carriers and waiters
scenario|worker0-contention|modes=cps|description=N cross-worker Join-wake deliveries with an optional worker-0 pinned-lane CPU saturator
scenario|wake-same-carrier|modes=cps|description=N same-carrier Channel wake deliveries with stage decomposition
scenario|wake-cross-worker|modes=cps|description=N worker-0 Join wakes from worker 1 with stage decomposition
scenario|wake-owner-lane|modes=cps|description=N owner-lane Channel.recv wake deliveries with stage decomposition
scenario|wake-timer|modes=cps|description=N virtual HarnessClock timer wakes with stage decomposition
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

is_positive_nat() {
  [[ "$1" =~ ^[0-9]+$ ]] && ((10#$1 > 0))
}

parse_csv_nats() {
  local label="$1" csv="$2" min="$3" max="$4" out_name="$5"
  local -n out_arr="$out_name"
  out_arr=()
  [[ -n "$csv" ]] || bad_arg "$label must not be empty"
  local IFS=','
  local -a raw_tokens=()
  read -r -a raw_tokens <<<"$csv"
  local tok n
  for tok in "${raw_tokens[@]}"; do
    if [[ ! "$tok" =~ ^[0-9]+$ ]]; then
      bad_arg "$label must be a comma-separated list of integers in $min..$max, got '$tok'"
    fi
    n=$((10#$tok))
    if ((n < min || n > max)); then
      bad_arg "$label value $n is outside $min..$max"
    fi
    out_arr+=("$n")
  done
  ((${#out_arr[@]} > 0)) || bad_arg "$label must select at least one value"
}

parse_stages() {
  local csv="$1"
  SELECTED_STAGES=()
  [[ -n "$csv" ]] || bad_arg "--stage/BENCH_WAKE_STAGE must not be empty"
  local IFS=','
  local -a raw_tokens=()
  read -r -a raw_tokens <<<"$csv"
  local tok
  for tok in "${raw_tokens[@]}"; do
    case "$tok" in
      full | park | placement | wake) SELECTED_STAGES+=("$tok") ;;
      *)
        bad_arg "--stage/BENCH_WAKE_STAGE must be a comma-separated list of full, park, placement, wake, got '$tok'"
        ;;
    esac
  done
  ((${#SELECTED_STAGES[@]} > 0)) || bad_arg "--stage/BENCH_WAKE_STAGE must select at least one stage"
}

is_positive_nat "$iterations_arg" || bad_arg "--iterations/BENCH_ITERATIONS must be a positive integer, got '$iterations_arg'"
is_positive_nat "$repeats_arg" || bad_arg "--repeats/BENCH_REPEATS must be a positive integer, got '$repeats_arg'"
is_positive_nat "$saturator_spins_arg" || bad_arg "--saturator-spins/BENCH_SATURATOR_SPINS must be a positive integer, got '$saturator_spins_arg'"
iterations=$((10#$iterations_arg))
repeats=$((10#$repeats_arg))
saturator_spins=$((10#$saturator_spins_arg))

commit_set=0
commit_expect=""
if [[ -n "$commit_arg" ]]; then
  commit_trim="$commit_arg"
  commit_trim="${commit_trim#"${commit_trim%%[![:space:]]*}"}"
  commit_trim="${commit_trim%"${commit_trim##*[![:space:]]}"}"
  [[ -n "$commit_trim" ]] || bad_arg "--commit/BENCH_COMMIT must be nonempty"
  commit_set=1
  commit_expect="$(printf '%s' "$commit_trim" | tr '\r\n' '  ' | sed 's/|/\//g')"
fi

case "$latency_env" in
  0 | '') latency_flag=0 ;;
  1) latency_flag=1 ;;
  *) bad_arg "BENCH_LATENCY must be 0 or 1, got '$latency_env'" ;;
esac
case "$perf_stat_env" in
  0 | '') perf_stat_flag=0 ;;
  1) perf_stat_flag=1 ;;
  *) bad_arg "BENCH_PERF_STAT must be 0 or 1, got '$perf_stat_env'" ;;
esac
case "$perf_stat_mode_arg" in
  auto | hardware | software) perf_stat_mode="$perf_stat_mode_arg" ;;
  *) bad_arg "--perf-stat-mode/BENCH_PERF_STAT_MODE must be auto, hardware or software, got '$perf_stat_mode_arg'" ;;
esac
if ((perf_stat_mode_given)) && ((perf_stat_flag == 0)); then
  bad_arg "--perf-stat-mode requires --perf-stat"
fi

case "$saturator_arg" in
  off) saturator_on=0 ;;
  on) saturator_on=1 ;;
  *) bad_arg "--saturator/BENCH_SATURATOR must be off or on, got '$saturator_arg'" ;;
esac

if [[ "$carriers_arg" == "default" ]]; then
  carriers_default=1
  SELECTED_CARRIERS=()
else
  carriers_default=0
  parse_csv_nats "--carriers/BENCH_CARRIERS" "$carriers_arg" 1 64 SELECTED_CARRIERS
fi
parse_csv_nats "--waiters/BENCH_WAITERS" "$waiters_arg" 1 256 SELECTED_WAITERS
parse_stages "$stage_arg"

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

if [[ -n "$mode_arg" && -n "$modes_arg" ]]; then
  bad_arg "set only one of --mode/BENCH_MODE and --modes/BENCH_MODES"
fi

modes_selector="$modes_arg"
mode_from_flag=0
if [[ -n "$mode_arg" ]]; then
  modes_selector="$mode_arg"
  mode_from_flag=1
fi

selected_modes=()
if [[ -z "$modes_selector" || "$modes_selector" == "all" ]]; then
  selected_modes=("${ALL_MODES[@]}")
else
  requested=()
  IFS=',' read -r -a raw_modes <<<"$modes_selector"
  for tok in "${raw_modes[@]}"; do
    case "$tok" in
      async | cps | vm) ;;
      *)
        if ((mode_from_flag)); then
          bad_arg "--mode/BENCH_MODE must be async, cps, vm or all, got '$tok'"
        else
          bad_arg "--modes/BENCH_MODES must be a comma-separated list of async, cps, vm, got '$tok'"
        fi
        ;;
    esac
    requested+=("$tok")
  done
  for m in "${ALL_MODES[@]}"; do
    for r in "${requested[@]}"; do
      if [[ "$r" == "$m" ]]; then
        selected_modes+=("$m")
        break
      fi
    done
  done
  ((${#selected_modes[@]} > 0)) || bad_arg "no modes selected"
fi

# Scenario/mode applicability matrix: keep in sync with LeanIn/Exe/PerfBench.lean.
scenario_modes() {
  case "$1" in
    calibration | timer | pinned-lane | cancellation-cleanup) printf '%s\n' "async cps vm" ;;
    spawn-join | cross-worker-wake | channel | mutex | semaphore) printf '%s\n' "async cps" ;;
    mailbox | owner-lane) printf '%s\n' "cps" ;;
    carrier-scaling | worker0-contention | wake-same-carrier | wake-cross-worker | wake-owner-lane | wake-timer) printf '%s\n' "cps" ;;
    *) return 1 ;;
  esac
}

scenario_supports_mode() {
  local s="$1" m="$2" sm
  while read -r sm; do
    [[ "$sm" == "$m" ]] && return 0
  done < <(scenario_modes "$s" | tr ' ' '\n')
  return 1
}

scenario_supports_waiters() {
  case "$1" in
    carrier-scaling | wake-same-carrier | wake-cross-worker | wake-owner-lane | wake-timer) return 0 ;;
    *) return 1 ;;
  esac
}

scenario_supports_stage() {
  case "$1" in
    wake-same-carrier | wake-cross-worker | wake-owner-lane | wake-timer) return 0 ;;
    *) return 1 ;;
  esac
}

scenario_requires_two_carriers() {
  case "$1" in
    cross-worker-wake | owner-lane | worker0-contention | wake-cross-worker) return 0 ;;
    *) return 1 ;;
  esac
}

scenario_is_new() {
  case "$1" in
    carrier-scaling | worker0-contention | wake-same-carrier | wake-cross-worker | wake-owner-lane | wake-timer) return 0 ;;
    *) return 1 ;;
  esac
}

# Explicit scenario with unsupported axis is an argument error.
if [[ "$scenario_arg" != "all" ]]; then
  if [[ "$scenario_arg" == "calibration" ]] && ((carriers_given)) && [[ "$carriers_arg" != "default" ]]; then
    bad_arg "--carriers is not supported for calibration"
  fi
  if ((waiters_given)) && ! scenario_supports_waiters "$scenario_arg"; then
    bad_arg "--waiters is not supported for scenario '$scenario_arg'"
  fi
  if ((stage_given)) && ! scenario_supports_stage "$scenario_arg"; then
    bad_arg "--stage is not supported for scenario '$scenario_arg'"
  fi
  if ((saturator_given || saturator_spins_given)) && [[ "$scenario_arg" != "worker0-contention" ]]; then
    bad_arg "--saturator/--saturator-spins are only supported for worker0-contention"
  fi
  if [[ "$scenario_arg" != "calibration" ]] && scenario_requires_two_carriers "$scenario_arg" && ((carriers_default == 0)); then
    for c in "${SELECTED_CARRIERS[@]}"; do
      if ((c < 2)); then
        bad_arg "scenario '$scenario_arg' requires carrier counts >= 2, got $c"
      fi
    done
  fi
fi

# A specific scenario with no applicable selected mode is an argument/selection error.
if [[ "$scenario_arg" != "all" ]]; then
  applicable_count=0
  while read -r sm; do
    [[ -z "$sm" ]] && continue
    for m in "${selected_modes[@]}"; do
      [[ "$sm" == "$m" ]] && applicable_count=$((applicable_count + 1))
    done
  done < <(scenario_modes "$scenario_arg" | tr ' ' '\n')
  if ((applicable_count == 0)); then
    supported="$(scenario_modes "$scenario_arg" | tr ' ' ',')"
    bad_arg "scenario '$scenario_arg' supports modes $supported, none selected"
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
    printf 'runtime.sh: executable %s is missing; building perfBench\n' "$binary_arg" >&2
  fi
  build_force=1
fi

if ((build_force)); then
  printf 'runtime.sh: building perfBench via nix develop -c lake build perfBench\n' >&2
  if ! nix develop -c lake build perfBench >&2; then
    setup_error "nix develop -c lake build perfBench failed"
  fi
fi

[[ -f "$binary_arg" && -x "$binary_arg" ]] || setup_error "perfBench executable not found or not executable at $binary_arg"

# --- temporary space, perf-stat preflight ----------------------------------------------------

tmpdir="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() {
  rm -rf "$tmpdir"
}
trap cleanup EXIT

if [[ -n "$perf_stat_out" ]]; then
  if ! ( : >>"$perf_stat_out" ) 2>/dev/null; then
    setup_error "cannot open --perf-stat-out path '$perf_stat_out' for append"
  fi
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

perf_available=0
perf_reason=""
perf_mode_resolved=""
if ((perf_stat_flag)); then
  if ! command -v perf >/dev/null 2>&1; then
    perf_reason="perf-not-found"
  else
    probe_err="$tmpdir/perf-probe.err"
    if [[ "$perf_stat_mode" == "hardware" ]]; then
      if run_perf_probe "cycles" "$probe_err"; then
        perf_mode_resolved="hardware"
      else
        perf_reason="$(classify_perf_probe_failure "$probe_err")"
      fi
    elif [[ "$perf_stat_mode" == "software" ]]; then
      if run_perf_probe "task-clock,context-switches,page-faults" "$probe_err"; then
        perf_mode_resolved="software"
      else
        perf_reason="$(classify_perf_probe_failure "$probe_err")"
      fi
    else
      if run_perf_probe "cycles" "$probe_err"; then
        perf_mode_resolved="hardware"
      else
        hw_reason="$(classify_perf_probe_failure "$probe_err")"
        if [[ "$hw_reason" == "perf-refused" ]]; then
          perf_reason="perf-refused"
        elif run_perf_probe "task-clock,context-switches,page-faults" "$probe_err"; then
          perf_mode_resolved="software"
        else
          perf_reason="$(classify_perf_probe_failure "$probe_err")"
        fi
      fi
    fi
    rm -f "$probe_err"
    if [[ -n "$perf_mode_resolved" ]]; then
      perf_available=1
    fi
  fi
fi

# --- records ---------------------------------------------------------------------------------

out_file="$tmpdir/record.out"

sanitize_value() {
  local s="$1"
  s="${s//|//}"
  s="${s//$'\n'/ }"
  s="${s//$'\r'/ }"
  printf '%s' "$s"
}

parse_perf_counts() {
  local path="$1"
  awk '
    BEGIN { cyc = ""; ins = ""; ctx = ""; pf = "" }
    /^#/ { next }
    {
      n = split($0, f, ",")
      for (i = 1; i <= n; i++) { gsub(/^[ \t]+|[ \t]+$/, "", f[i]) }
      event = ""; idx = 0
      for (i = 1; i <= n; i++) {
        if (f[i] == "cycles" || index(f[i], "cycles:") == 1) {
          event = "cycles"; idx = i; break
        }
        if (f[i] == "instructions" || index(f[i], "instructions:") == 1) {
          event = "instructions"; idx = i; break
        }
        if (f[i] == "context-switches" || index(f[i], "context-switches:") == 1) {
          event = "context-switches"; idx = i; break
        }
        if (f[i] == "page-faults" || index(f[i], "page-faults:") == 1) {
          event = "page-faults"; idx = i; break
        }
      }
      if (event == "") next
      val = ""
      for (j = 1; j < idx; j++) if (f[j] ~ /^[0-9]+$/) { val = f[j]; break }
      if (val == "") for (j = idx + 1; j <= n; j++) if (f[j] ~ /^[0-9]+$/) { val = f[j]; break }
      if (val == "") next
      if (event == "cycles") cyc = val
      else if (event == "instructions") ins = val
      else if (event == "context-switches") ctx = val
      else if (event == "page-faults") pf = val
    }
    END {
      if (cyc == "" || ins == "" || ctx == "" || pf == "") exit 1
      printf "%s %s %s %s\n", cyc, ins, ctx, pf
    }
  ' "$path"
}

parse_perf_software_counts() {
  local path="$1"
  awk -F, '
    BEGIN { tc = ""; ctx = ""; pf = "" }
    /^#/ { next }
    {
      event = ""
      for (i = 2; i <= NF; i++) {
        f = $i
        gsub(/^[ \t]+|[ \t]+$/, "", f)
        if (f == "task-clock" || index(f, "task-clock:") == 1) { event = "task-clock"; break }
        if (f == "context-switches" || index(f, "context-switches:") == 1) { event = "context-switches"; break }
        if (f == "page-faults" || index(f, "page-faults:") == 1) { event = "page-faults"; break }
      }
      if (event == "") next
      v = $1
      gsub(/^[ \t]+|[ \t]+$/, "", v)
      if (event == "task-clock") {
        if (v !~ /^[0-9]+(\.[0-9]+)?$/) next
        tc = v
      } else if (event == "context-switches") {
        if (v !~ /^[0-9]+$/) next
        ctx = v
      } else if (event == "page-faults") {
        if (v !~ /^[0-9]+$/) next
        pf = v
      }
    }
    END {
      if (tc == "" || ctx == "" || pf == "") exit 1
      printf "%s %s %s\n", tc, ctx, pf
    }
  ' "$path"
}

emit_perfstat() {
  local scenario="$1" mode="$2" repeat="$3" status="$4" reason="$5"
  local cycles="$6" instructions="$7" ctx="$8" pf="$9" rss="${10}" cmd="${11}"
  local task_clock="${12:-}"
  local line
  if [[ "$status" == "ok" ]]; then
    line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=ok|cycles=$cycles|instructions=$instructions|contextSwitches=$ctx|pageFaults=$pf|rssKb=$rss|command=$cmd"
  elif [[ "$status" == "software" ]]; then
    line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=software|cycles=na|instructions=na|taskClockMs=$task_clock|contextSwitches=$ctx|pageFaults=$pf|rssKb=$rss|command=$cmd"
  else
    line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=unavailable|reason=$reason|cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na|command=$cmd"
  fi
  if [[ -n "$perf_stat_out" ]]; then
    printf '%s\n' "$line" >>"$perf_stat_out"
  else
    printf '%s\n' "$line" >&2
  fi
}

validate_record() {
  local scenario="$1" mode="$2" repeat="$3" record="$4" opt_keys="$5"
  local exp_carriers="$6" exp_waiters="$7" exp_stage="$8" exp_sat="$9" exp_spins="${10}"
  printf '%s\n' "$record" | awk \
    -v es="$scenario" -v em="$mode" -v er="$repeat" -v en="$iterations" \
    -v optkeys="$opt_keys" -v ecommit="$commit_expect" \
    -v ecarriers="$exp_carriers" -v ewaiters="$exp_waiters" -v estage="$exp_stage" \
    -v esat="$exp_sat" -v espins="$exp_spins" '
    BEGIN {
      required[1]="protocol"; required[2]="repeat"; required[3]="scenario"; required[4]="mode"
      required[5]="iterations"; required[6]="wallNs"; required[7]="nsPerOp"; required[8]="processWallMs"
      required[9]="processCpuUserMs"; required[10]="processCpuSysMs"; required[11]="processCpuMs"
      required[12]="cores"; required[13]="pinning"; required[14]="commit"; required[15]="kernel"
      required[16]="cpuPlatform"; required[17]="loadBefore"; required[18]="loadAfter"
      bad = ""
      nopt = 0
      if (optkeys != "") nopt = split(optkeys, optarr, ",")
    }
    {
      n = split($0, parts, "|")
      if (n < 19) { bad = "too few fields"; exit }
      if (parts[1] != "bench") { bad = "missing bench prefix"; exit }
      seen["bench"] = 1
      for (i = 2; i <= n; i++) {
        tok = parts[i]
        p = index(tok, "=")
        if (p <= 1) { bad = "token " i " is not key=value"; exit }
        key = substr(tok, 1, p - 1)
        val = substr(tok, p + 1)
        if (val == "") { bad = "empty value for key " key; exit }
        if (seen[key]++) { bad = "duplicate key " key; exit }
        if (i - 1 <= 18 && key != required[i - 1]) {
          bad = "key " i " is " key ", expected " required[i - 1]; exit
        }
        vals[key] = val
      }
      for (i = 1; i <= 18; i++) {
        if (!(required[i] in vals)) { bad = "missing key " required[i]; exit }
      }
      if (vals["protocol"] != "1") { bad = "protocol is not 1"; exit }
      if (vals["scenario"] != es) { bad = "scenario mismatch"; exit }
      if (vals["mode"] != em) { bad = "mode mismatch"; exit }
      if (vals["repeat"] != er) { bad = "repeat mismatch"; exit }
      if (vals["iterations"] != en) { bad = "iterations mismatch"; exit }
      if (ecommit != "" && vals["commit"] != ecommit) {
        bad = "commit mismatch: got " vals["commit"] ", expected " ecommit; exit
      }
      numeric[1]="protocol"; numeric[2]="repeat"; numeric[3]="iterations"; numeric[4]="wallNs"
      numeric[5]="nsPerOp"; numeric[6]="processWallMs"; numeric[7]="processCpuUserMs"
      numeric[8]="processCpuSysMs"; numeric[9]="processCpuMs"; numeric[10]="cores"
      for (i = 1; i <= 10; i++) {
        k = numeric[i]
        if (vals[k] !~ /^[0-9]+$/) { bad = "non-numeric value for " k; exit }
      }
      actual_opt = n - 19
      if (actual_opt != nopt) {
        bad = "expected " nopt " optional field(s), got " actual_opt; exit
      }
      for (j = 1; j <= nopt; j++) {
        i = 19 + j
        tok = parts[i]
        p = index(tok, "=")
        key = substr(tok, 1, p - 1)
        val = substr(tok, p + 1)
        if (key != optarr[j]) {
          bad = "optional field " j " is " key ", expected " optarr[j]; exit
        }
        ovals[key] = val
      }
      if ("carriers" in ovals) {
        if (ovals["carriers"] !~ /^[0-9]+$/) { bad = "non-numeric carriers"; exit }
        if (ovals["carriers"] != ecarriers) { bad = "carriers mismatch"; exit }
      }
      if ("waiters" in ovals) {
        if (ovals["waiters"] !~ /^[0-9]+$/) { bad = "non-numeric waiters"; exit }
        if (ovals["waiters"] != ewaiters) { bad = "waiters mismatch"; exit }
      }
      if ("stage" in ovals) {
        if (ovals["stage"] != estage) { bad = "stage mismatch"; exit }
      }
      if ("saturator" in ovals) {
        if (ovals["saturator"] !~ /^[0-9]+$/) { bad = "non-numeric saturator"; exit }
        if (ovals["saturator"] != esat) { bad = "saturator mismatch"; exit }
      }
      if ("saturatorSpins" in ovals) {
        if (ovals["saturatorSpins"] !~ /^[0-9]+$/) { bad = "non-numeric saturatorSpins"; exit }
        if (ovals["saturatorSpins"] != espins) { bad = "saturatorSpins mismatch"; exit }
      }
      if ("samples" in ovals) {
        if (ovals["samples"] !~ /^[0-9]+$/) { bad = "non-numeric samples"; exit }
        if (ovals["samples"] != en) {
          bad = "samples mismatch: got " ovals["samples"] ", expected " en; exit
        }
        pkeys[1]="p50Ns"; pkeys[2]="p99Ns"; pkeys[3]="p999Ns"
        for (j = 1; j <= 3; j++) {
          k = pkeys[j]
          if (!(k in ovals) || ovals[k] !~ /^[0-9]+$/) {
            bad = "missing or non-numeric " k; exit
          }
        }
        if (ovals["p50Ns"] + 0 > ovals["p99Ns"] + 0 ||
            ovals["p99Ns"] + 0 > ovals["p999Ns"] + 0) {
          bad = "percentiles not ordered"; exit
        }
      }
    }
    END {
      if (bad != "") {
        printf "runtime.sh: malformed record for scenario=%s mode=%s repeat=%s: %s\n", es, em, er, bad > "/dev/stderr"
        exit 1
      }
      if (NR != 1) {
        printf "runtime.sh: malformed record for scenario=%s mode=%s repeat=%s: expected exactly one line\n", es, em, er > "/dev/stderr"
        exit 1
      }
    }
  '
}

expected_opt_keys() {
  local s="$1" lat="$2"
  case "$s" in
    carrier-scaling) printf 'carriers,waiters,samples,p50Ns,p99Ns,p999Ns' ;;
    worker0-contention) printf 'carriers,saturator,saturatorSpins,samples,p50Ns,p99Ns,p999Ns' ;;
    wake-same-carrier | wake-cross-worker | wake-owner-lane | wake-timer)
      printf 'carriers,waiters,stage,samples,p50Ns,p99Ns,p999Ns' ;;
    *)
      if ((lat)); then printf 'carriers,samples,p50Ns,p99Ns,p999Ns'
      else printf 'carriers'; fi
      ;;
  esac
}

emit_invocation() {
  local scenario="$1" mode="$2" repeat="$3" opt_keys="$4"
  local exp_carriers="$5" exp_waiters="$6" exp_stage="$7" exp_sat="$8" exp_spins="$9"
  shift 9
  local extra_args=("$@")
  local args=(--scenario "$scenario" --mode "$mode" --iterations "$iterations" --repeat "$repeat")
  if ((commit_set)); then
    args+=(--commit "$commit_arg")
  fi
  args+=("${extra_args[@]}")
  local existing_lib_path="${LD_LIBRARY_PATH:-}"
  local child_lib_path="$repo_root/.lake/build/lib"
  if [[ -n "$existing_lib_path" ]]; then
    child_lib_path="$child_lib_path:$existing_lib_path"
  fi
  local cmd_display="$binary_arg ${args[*]}"
  if [[ -n "$pin_cpus" ]]; then
    cmd_display="taskset -c $pin_cpus $cmd_display"
  fi
  cmd_display="$(sanitize_value "$cmd_display")"
  : >"$out_file"
  local status=0
  local perf_metrics_tmp="" perf_rss_tmp=""
  if ((perf_stat_flag)) && ((perf_available)); then
    perf_metrics_tmp="$tmpdir/perf-metrics.out"
    perf_rss_tmp="$tmpdir/perf-rss.out"
    : >"$perf_metrics_tmp"
    : >"$perf_rss_tmp"
    local -a wrapped=()
    if [[ -x /usr/bin/time ]]; then
      wrapped+=(/usr/bin/time -o "$perf_rss_tmp" -f '__RSS__%M')
    fi
    if [[ -n "$pin_cpus" ]]; then
      wrapped+=(taskset -c "$pin_cpus")
    fi
    wrapped+=("$binary_arg" "${args[@]}")
    local perf_events="cycles,instructions,context-switches,page-faults"
    if [[ "$perf_mode_resolved" == "software" ]]; then
      perf_events="task-clock,context-switches,page-faults"
    fi
    LD_LIBRARY_PATH="$child_lib_path" perf stat \
      -e "$perf_events" -x, -o "$perf_metrics_tmp" \
      -- "${wrapped[@]}" >"$out_file"
    status=$?
  else
    if [[ -n "$pin_cpus" ]]; then
      LD_LIBRARY_PATH="$child_lib_path" taskset -c "$pin_cpus" "$binary_arg" "${args[@]}" >"$out_file"
      status=$?
    else
      LD_LIBRARY_PATH="$child_lib_path" "$binary_arg" "${args[@]}" >"$out_file"
      status=$?
    fi
  fi
  if ((status != 0)); then
    printf 'runtime.sh: executable failed: scenario=%s mode=%s repeat=%s status=%d\n' \
      "$scenario" "$mode" "$repeat" "$status" >&2
    exit 1
  fi
  mapfile -t rec_lines <"$out_file"
  if ((${#rec_lines[@]} != 1)); then
    printf 'runtime.sh: malformed record for scenario=%s mode=%s repeat=%s: expected 1 line, got %d\n' \
      "$scenario" "$mode" "$repeat" "${#rec_lines[@]}" >&2
    exit 1
  fi
  local record="${rec_lines[0]}"
  validate_record "$scenario" "$mode" "$repeat" "$record" "$opt_keys" \
    "$exp_carriers" "$exp_waiters" "$exp_stage" "$exp_sat" "$exp_spins" || exit 1
  printf '%s\n' "$record"
  if ((perf_stat_flag)); then
    if ((perf_available)); then
      local rss="na" raw=""
      if [[ -s "$perf_rss_tmp" ]]; then
        raw="$(tr -d '\r\n' <"$perf_rss_tmp")"
        if [[ "$raw" =~ ^__RSS__([0-9]+)$ ]]; then
          rss="${BASH_REMATCH[1]}"
        fi
      fi
      if [[ "$perf_mode_resolved" == "software" ]]; then
        local scounts=""
        if scounts="$(parse_perf_software_counts "$perf_metrics_tmp")"; then
          local perf_tc="" perf_ctx="" perf_pf=""
          read -r perf_tc perf_ctx perf_pf <<<"$scounts"
          if [[ "$perf_tc" =~ ^[0-9]+(\.[0-9]+)?$ && "$perf_ctx" =~ ^[0-9]+$ &&
                "$perf_pf" =~ ^[0-9]+$ ]]; then
            emit_perfstat "$scenario" "$mode" "$repeat" "software" "" \
              "" "" "$perf_ctx" "$perf_pf" "$rss" "$cmd_display" "$perf_tc"
          else
            emit_perfstat "$scenario" "$mode" "$repeat" "unavailable" "perf-failed" \
              "" "" "" "" "na" "$cmd_display"
          fi
        else
          emit_perfstat "$scenario" "$mode" "$repeat" "unavailable" "perf-failed" \
            "" "" "" "" "na" "$cmd_display"
        fi
      else
        local counts=""
        if counts="$(parse_perf_counts "$perf_metrics_tmp")"; then
          local perf_cycles="" perf_instr="" perf_ctx="" perf_pf=""
          read -r perf_cycles perf_instr perf_ctx perf_pf <<<"$counts"
          if [[ "$perf_cycles" =~ ^[0-9]+$ && "$perf_instr" =~ ^[0-9]+$ &&
                "$perf_ctx" =~ ^[0-9]+$ && "$perf_pf" =~ ^[0-9]+$ ]]; then
            emit_perfstat "$scenario" "$mode" "$repeat" "ok" "" \
              "$perf_cycles" "$perf_instr" "$perf_ctx" "$perf_pf" "$rss" "$cmd_display"
          else
            emit_perfstat "$scenario" "$mode" "$repeat" "unavailable" "perf-failed" \
              "" "" "" "" "na" "$cmd_display"
          fi
        else
          emit_perfstat "$scenario" "$mode" "$repeat" "unavailable" "perf-failed" \
            "" "" "" "" "na" "$cmd_display"
        fi
      fi
      rm -f "$perf_metrics_tmp" "$perf_rss_tmp"
    else
      emit_perfstat "$scenario" "$mode" "$repeat" "unavailable" "$perf_reason" \
        "" "" "" "" "na" "$cmd_display"
    fi
  fi
}

# --- selection order -------------------------------------------------------------------------

if [[ "$scenario_arg" == "all" ]]; then
  if ((carriers_default == 0)); then
    printf 'runtime.sh: skipping carriers axis for scenario=calibration\n' >&2
  fi
  if ((waiters_given)); then
    printf 'runtime.sh: skipping waiters axis for scenario=calibration\n' >&2
  fi
  if ((stage_given)); then
    printf 'runtime.sh: skipping stage axis for scenario=calibration\n' >&2
  fi
  if ((saturator_given || saturator_spins_given)); then
    printf 'runtime.sh: skipping saturator axis for scenario=calibration\n' >&2
  fi
fi

# Phase 1: calibration control records first for each selected mode, repeat=1..N.
calib_extra=()
calib_keys=""
if ((latency_flag)); then
  calib_extra+=(--latency)
  calib_keys="samples,p50Ns,p99Ns,p999Ns"
fi
for m in "${selected_modes[@]}"; do
  for ((r = 1; r <= repeats; r++)); do
    emit_invocation calibration "$m" "$r" "$calib_keys" "" "" "" "" "" "${calib_extra[@]}"
  done
done

# Phase 2: selected scenarios in canonical order, each applicable selected mode, carrier values,
# waiter values, stage values, saturator value, repeat=1..N.
if [[ "$scenario_arg" != "calibration" ]]; then
  selected_scenarios=()
  if [[ "$scenario_arg" == "all" ]]; then
    for s in "${SCENARIOS[@]}"; do
      [[ "$s" == "calibration" ]] && continue
      selected_scenarios+=("$s")
    done
  else
    selected_scenarios=("$scenario_arg")
  fi
  for s in "${selected_scenarios[@]}"; do
    if ((carriers_default)); then
      if scenario_requires_two_carriers "$s"; then
        carrier_values=(2)
      else
        carrier_values=(1)
      fi
    else
      carrier_values=()
      for c in "${SELECTED_CARRIERS[@]}"; do
        if scenario_requires_two_carriers "$s" && ((c < 2)); then
          printf 'runtime.sh: skipping carriers=%s for scenario=%s (requires carriers >= 2)\n' "$c" "$s" >&2
        else
          carrier_values+=("$c")
        fi
      done
      if ((${#carrier_values[@]} == 0)); then
        printf 'runtime.sh: skipping scenario=%s: no selected carrier count satisfies its minimum\n' "$s" >&2
        continue
      fi
    fi
    if scenario_supports_waiters "$s"; then
      waiter_values=("${SELECTED_WAITERS[@]}")
    else
      if ((waiters_given)); then
        printf 'runtime.sh: skipping waiters axis for scenario=%s\n' "$s" >&2
      fi
      waiter_values=(1)
    fi
    if scenario_supports_stage "$s"; then
      stage_values=("${SELECTED_STAGES[@]}")
    else
      if ((stage_given)); then
        printf 'runtime.sh: skipping stage axis for scenario=%s\n' "$s" >&2
      fi
      stage_values=("full")
    fi
    if [[ "$s" == "worker0-contention" ]]; then
      sat_values=("$saturator_on")
    else
      if ((saturator_given || saturator_spins_given)); then
        printf 'runtime.sh: skipping saturator axis for scenario=%s\n' "$s" >&2
      fi
      sat_values=(0)
    fi
    for m in "${selected_modes[@]}"; do
      if ! scenario_supports_mode "$s" "$m"; then
        printf 'runtime.sh: skipping unsupported pair scenario=%s mode=%s\n' "$s" "$m" >&2
        continue
      fi
      for c in "${carrier_values[@]}"; do
        for w in "${waiter_values[@]}"; do
          for st in "${stage_values[@]}"; do
            for sat in "${sat_values[@]}"; do
              expected_latency=0
              if scenario_is_new "$s"; then
                expected_latency=1
              elif ((latency_flag)); then
                expected_latency=1
              fi
              opt_keys="$(expected_opt_keys "$s" "$expected_latency")"
              for ((r = 1; r <= repeats; r++)); do
                extra_args=()
                if ((latency_flag)); then extra_args+=(--latency); fi
                extra_args+=(--carriers "$c")
                exp_waiters=""
                exp_stage=""
                exp_sat=""
                exp_spins=""
                if scenario_supports_waiters "$s"; then
                  extra_args+=(--waiters "$w")
                  exp_waiters="$w"
                fi
                if scenario_supports_stage "$s"; then
                  extra_args+=(--stage "$st")
                  exp_stage="$st"
                fi
                if [[ "$s" == "worker0-contention" ]]; then
                  if ((sat == 1)); then
                    extra_args+=(--saturator 1)
                  fi
                  extra_args+=(--saturator-spins "$saturator_spins")
                  exp_sat="$sat"
                  exp_spins="$saturator_spins"
                fi
                emit_invocation "$s" "$m" "$r" "$opt_keys" "$c" \
                  "$exp_waiters" "$exp_stage" "$exp_sat" "$exp_spins" "${extra_args[@]}"
              done
            done
          done
        done
      done
    done
  done
fi

exit 0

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
# selected applicable scenario/mode pair for each repeat. Only `bench|...` records and --list/--help
# text go to stdout; diagnostics and build output go to stderr.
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

SCENARIOS=(calibration spawn-join cross-worker-wake channel mailbox mutex semaphore timer pinned-lane owner-lane cancellation-cleanup)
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
list_flag=0
help_flag=0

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
  --build                     force `nix develop -c lake build perfBench` (env BENCH_BUILD=1)
  --list                      print the scenario/mode list and exit
  --help                      print this help and exit

Set at most one of --mode/--modes (or BENCH_MODE/BENCH_MODES). Relative --binary paths resolve from
the repository root. Unsupported scenario/mode pairs are skipped with a stderr note when the
selection also contains applicable pairs; a specific scenario with no applicable selected mode is
an error (exit 2).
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

is_positive_nat "$iterations_arg" || bad_arg "--iterations/BENCH_ITERATIONS must be a positive integer, got '$iterations_arg'"
is_positive_nat "$repeats_arg" || bad_arg "--repeats/BENCH_REPEATS must be a positive integer, got '$repeats_arg'"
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

# --- records ---------------------------------------------------------------------------------

tmpdir="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() {
  rm -rf "$tmpdir"
}
trap cleanup EXIT

out_file="$tmpdir/record.out"

validate_record() {
  local scenario="$1" mode="$2" repeat="$3" record="$4"
  printf '%s\n' "$record" | awk -v es="$scenario" -v em="$mode" -v er="$repeat" -v en="$iterations" '
    BEGIN {
      required[1]="protocol"; required[2]="repeat"; required[3]="scenario"; required[4]="mode"
      required[5]="iterations"; required[6]="wallNs"; required[7]="nsPerOp"; required[8]="processWallMs"
      required[9]="processCpuUserMs"; required[10]="processCpuSysMs"; required[11]="processCpuMs"
      required[12]="cores"; required[13]="pinning"; required[14]="commit"; required[15]="kernel"
      required[16]="cpuPlatform"; required[17]="loadBefore"; required[18]="loadAfter"
      bad = ""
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
      numeric[1]="protocol"; numeric[2]="repeat"; numeric[3]="iterations"; numeric[4]="wallNs"
      numeric[5]="nsPerOp"; numeric[6]="processWallMs"; numeric[7]="processCpuUserMs"
      numeric[8]="processCpuSysMs"; numeric[9]="processCpuMs"; numeric[10]="cores"
      for (i = 1; i <= 10; i++) {
        k = numeric[i]
        if (vals[k] !~ /^[0-9]+$/) { bad = "non-numeric value for " k; exit }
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

emit_invocation() {
  local scenario="$1" mode="$2" repeat="$3"
  local args=(--scenario "$scenario" --mode "$mode" --iterations "$iterations" --repeat "$repeat")
  local status=0
  local existing_lib_path="${LD_LIBRARY_PATH:-}"
  local child_lib_path="$repo_root/.lake/build/lib"
  if [[ -n "$existing_lib_path" ]]; then
    child_lib_path="$child_lib_path:$existing_lib_path"
  fi
  : >"$out_file"
  if [[ -n "$pin_cpus" ]]; then
    LD_LIBRARY_PATH="$child_lib_path" taskset -c "$pin_cpus" "$binary_arg" "${args[@]}" >"$out_file"
    status=$?
  else
    LD_LIBRARY_PATH="$child_lib_path" "$binary_arg" "${args[@]}" >"$out_file"
    status=$?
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
  validate_record "$scenario" "$mode" "$repeat" "$record" || exit 1
  printf '%s\n' "$record"
}

# --- selection order -------------------------------------------------------------------------

# Phase 1: calibration control records first for each selected mode, repeat=1..N.
for m in "${selected_modes[@]}"; do
  for ((r = 1; r <= repeats; r++)); do
    emit_invocation calibration "$m" "$r"
  done
done

# Phase 2: selected scenarios in canonical order, each applicable selected mode, repeat=1..N.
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
    for m in "${selected_modes[@]}"; do
      if ! scenario_supports_mode "$s" "$m"; then
        printf 'runtime.sh: skipping unsupported pair scenario=%s mode=%s\n' "$s" "$m" >&2
        continue
      fi
      for ((r = 1; r <= repeats; r++)); do
        emit_invocation "$s" "$m" "$r"
      done
    done
  done
fi

exit 0

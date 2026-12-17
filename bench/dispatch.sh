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

SCENARIOS=(dispatch lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel)
ALL_VARIANTS=(inline shared mailbox)
ALL_OUTCOMES=(join cell)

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
list_flag=0
help_flag=0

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
      shift 2
      ;;
    --streams)
      (($# >= 2)) || bad_arg "--streams needs a value"
      streams_arg="$2"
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

Runs the perfDispatch executable for each selected scenario in canonical order (dispatch,
lifecycle-join, lifecycle-rawcell, lifecycle-outcome, lifecycle-spawn-cancel) and repeat, validates
every record and prints only the `bench|...` record lines to stdout. Build output and diagnostics go
to stderr.

Options:
  --scenario <name|all>             scenario to run (default all; env BENCH_DISPATCH_SCENARIO)
  --mode cps                        mode passed to the executable (default cps; only cps is supported;
                                    env BENCH_DISPATCH_MODE)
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
  --workers <csv|default>           worker/carrier counts, each 1..64 (default default=1;
                                    env BENCH_DISPATCH_WORKERS)
  --streams <csv|default>           stream counts, positive and <= --iterations (default default=1;
                                    env BENCH_DISPATCH_STREAMS)
  --variant <inline|shared|mailbox|all>
                                    dispatch variant selection (default all; dispatch only;
                                    env BENCH_DISPATCH_VARIANT)
  --outcome-cell <join|cell|all>    dispatch outcome-cell selection (default all; dispatch only;
                                    env BENCH_DISPATCH_OUTCOME_CELL)
  --perf-stat                       wrap each invocation in perf stat and emit perfstat| sidecar lines
                                    (env BENCH_DISPATCH_PERF_STAT=1)
  --perf-stat-out <path>            append perfstat| sidecar lines to PATH instead of stderr
                                    (env BENCH_DISPATCH_PERF_STAT_OUT)
  --list                            print the scenario list (same lines as perfDispatch
                                    --list-scenarios) and exit 0
  --help                            print this help and exit 0

Selection order: scenarios in canonical order; for dispatch, variants (inline, shared, mailbox),
outcome cells (join, cell), worker counts, stream counts, then repeats 1..N inside; for lifecycle
scenarios, worker counts, stream counts, then repeats 1..N inside.

Optional BENCH-RECORD fields appended after loadAfter, in documented order:
  dispatch: workers, streams, variant, outcomeCell, dispatched, completed, samples, p50Ns, p99Ns, p999Ns
    The driver validates the exact keys/order, selected knob values, dispatched == completed ==
    iterations, samples == iterations, and p50Ns <= p99Ns <= p999Ns.
  lifecycle-join, lifecycle-rawcell, lifecycle-outcome, lifecycle-spawn-cancel:
    workers, streams, completed, samples, p50Ns, p99Ns, p999Ns
    The driver validates the exact keys/order, selected knob values, completed == iterations,
    samples == iterations, and p50Ns <= p99Ns <= p999Ns.

Relative --binary paths resolve from the repository root. The driver prepends
<repo-root>/.lake/build/lib to LD_LIBRARY_PATH for every child and builds on demand when the binary
is absent or not executable or --build is set (build output on stderr). With --perf-stat, each child
is wrapped in `perf stat -e cycles,instructions,context-switches,page-faults -x, -o <tmp> --` when a
bounded preflight succeeds; otherwise it runs unwrapped and the sidecar records
status=unavailable|reason=perf-not-found|perf-refused|perf-failed while the normal BENCH-RECORD is
still printed. rssKb is a best-effort /usr/bin/time -f __RSS__%M reading when present, else na.
Sidecar lines go to --perf-stat-out PATH if given, else stderr; stdout stays records-only.

Exit codes: 0 every expected record was produced and validated; 1 an executable invocation failed or
a record was missing, extra or malformed; 2 bad argument, invalid knob, build failure, or pinning
setup failure.
EOF
}

print_list() {
  cat <<'EOF'
scenario|dispatch|modes=cps|description=N request/reply exchanges across streams with inline, shared or mailbox dispatch and join or outcome-cell completion
scenario|lifecycle-join|modes=cps|description=N Task.Join new, resolve through the shared push, await and value check cycles across streams
scenario|lifecycle-rawcell|modes=cps|description=N Runtime.RawCell new, resolve, await and value check cycles across streams
scenario|lifecycle-outcome|modes=cps|description=N local single-assignment outcome cell new, publish, await and value check cycles across streams
scenario|lifecycle-spawn-cancel|modes=cps|description=N spawn plus cancel cycles with a child parked on never, settlement checked and finalizer count exactly one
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

if [[ "$mode_arg" != "cps" ]]; then
  bad_arg "--mode/BENCH_DISPATCH_MODE must be cps, got '$mode_arg'"
fi

parse_count_list() {
  local name="$1" raw="$2" max="$3" out_name="$4"
  local -a tokens=()
  local -n out="$out_name"
  out=()
  if [[ "$raw" == "default" ]]; then
    out=(1)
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

parse_count_list "--workers/BENCH_DISPATCH_WORKERS" "$workers_arg" 64 workers_list
parse_count_list "--streams/BENCH_DISPATCH_STREAMS" "$streams_arg" 0 streams_list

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

has_dispatch=0
for s in "${selected_scenarios[@]}"; do
  [[ "$s" == "dispatch" ]] && has_dispatch=1
done
if ((has_dispatch == 0)) && [[ "$variant_arg" != "all" || "$outcome_arg" != "all" ]]; then
  bad_arg "--variant/--outcome-cell select dispatch variants and cannot be set when only lifecycle scenarios are selected"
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

perf_enabled=0
if ((perf_stat_arg)); then
  perf_enabled=1
fi
perf_available=0
perf_reason=""
rss_available=0

if ((perf_enabled)); then
  if [[ -n "$perf_stat_out_arg" ]]; then
    if ! : >>"$perf_stat_out_arg" 2>/dev/null; then
      setup_error "cannot write perf-stat output path $perf_stat_out_arg"
    fi
  fi
  if ! command -v perf >/dev/null 2>&1; then
    perf_available=0
    perf_reason="perf-not-found"
  else
    perf_probe_out="$tmpdir/perf-probe.out"
    perf_probe_err="$tmpdir/perf-probe.err"
    probe_status=0
    if command -v timeout >/dev/null 2>&1; then
      timeout 10 perf stat -e cycles -x, -- true >"$perf_probe_out" 2>"$perf_probe_err" || probe_status=$?
    else
      perf stat -e cycles -x, -- true >"$perf_probe_out" 2>"$perf_probe_err" || probe_status=$?
    fi
    if ((probe_status == 0)); then
      perf_available=1
    else
      if grep -qiE 'permission|not permitted|paranoid|operation not allowed|access denied' "$perf_probe_err" 2>/dev/null; then
        perf_reason="perf-refused"
      else
        perf_reason="perf-failed"
      fi
      perf_available=0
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
    -v optkeys="$optkeys" -v optvals="$optvals" '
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
      for (i = 1; i <= optN; i++) {
        k = optKeyArr[i]
        expected = optValArr[i]
        if (!(k in vals)) { bad = "missing optional key " k; exit }
        if (expected != "*" && vals[k] != expected) {
          bad = "optional field " k " is " vals[k] ", expected " expected; exit
        }
        if (k != "variant" && k != "outcomeCell" && vals[k] !~ /^[0-9]+$/) {
          bad = "non-numeric optional value for " k; exit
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
  local ev="$1" file="$2"
  awk -F, -v ev="$ev" '
    {
      for (i = 2; i <= NF; i++) {
        f = $i
        gsub(/^[ \t]+|[ \t]+$/, "", f)
        if (f == ev || index(f, ev ":") == 1) {
          v = $1
          gsub(/[ \t]/, "", v)
          if (v ~ /^[0-9]+$/) { print v; exit }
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
    cycles="$(perf_event_value cycles "$perf_file")"
    instructions="$(perf_event_value instructions "$perf_file")"
    ctx="$(perf_event_value context-switches "$perf_file")"
    pf="$(perf_event_value page-faults "$perf_file")"
    if ((rss_available)); then
      parsed="$(sed -n 's/^__RSS__\([0-9][0-9]*\)$/\1/p' "$rss_file" 2>/dev/null | head -n1 || true)"
      if [[ -n "$parsed" ]]; then
        rss="$parsed"
      fi
    fi
    if [[ -n "$cycles" && -n "$instructions" && -n "$ctx" && -n "$pf" ]]; then
      line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=ok|cycles=$cycles|instructions=$instructions|contextSwitches=$ctx|pageFaults=$pf|rssKb=$rss|command=$cmd"
    else
      line="perfstat|protocol=1|repeat=$repeat|scenario=$scenario|mode=$mode|status=unavailable|reason=perf-failed|cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na|command=$cmd"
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
    cmd+=(perf stat -e cycles,instructions,context-switches,page-faults -x, -o "$perf_file" --)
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

if [[ "$scenario_arg" == "all" ]]; then
  selected_scenarios=("${SCENARIOS[@]}")
else
  selected_scenarios=("$scenario_arg")
fi

for s in "${selected_scenarios[@]}"; do
  if [[ "$s" == "dispatch" ]]; then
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
  else
    for w in "${workers_list[@]}"; do
      for st in "${streams_list[@]}"; do
        for ((r = 1; r <= repeats; r++)); do
          emit_invocation "$s" "" "" "$w" "$st" "$r"
        done
      done
    done
  fi
done

exit 0

#!/usr/bin/env bash
#
# Driver for the LeanIn dependent-shaped workload benchmark protocol (BENCH-RECORD).
#
# Usage, from the repository root:
#   nix develop -c bash bench/workloads.sh [options]
#   bash bench/workloads.sh [options]
#
# Each executable invocation runs one workload shape in one process and prints one `bench|...` record line.
# This driver runs the selected shapes in canonical order (`pinned-serve`, `mailbox-loop`,
# `tcp-framed`), for repeat labels 1..N, validates every record grammar and value, and prints only
# record lines to stdout. Build output and diagnostics go to stderr.
#
# Exit 0: every expected record was produced and validated.
# Exit 1: an executable invocation failed, or a record was missing or malformed.
# Exit 2: bad argument, invalid knob, build failure, or pinning setup failure.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'workloads.sh: setup error: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'workloads.sh: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

SCENARIOS=(pinned-serve mailbox-loop tcp-framed)

# Options with environment defaults (CLI overrides the environment).
scenario_arg="${BENCH_WORKLOAD_SCENARIO:-all}"
mode_arg="${BENCH_WORKLOAD_MODE:-cps}"
iterations_arg="${BENCH_WORKLOAD_ITERATIONS:-1000}"
repeats_arg="${BENCH_WORKLOAD_REPEATS:-1}"
pin_arg="${BENCH_WORKLOAD_PIN_CPUS:-first}"
binary_arg="${BENCH_WORKLOAD_BINARY:-.lake/build/bin/perfWorkloads}"
build_force="${BENCH_WORKLOAD_BUILD:-0}"
serve_workers_arg="${BENCH_SERVE_WORKERS:-2}"
serve_connections_arg="${BENCH_SERVE_CONNECTIONS:-2}"
serve_refused_arg="${BENCH_SERVE_REFUSED:-1}"
mailbox_capacity_arg="${BENCH_MAILBOX_CAPACITY:-1}"
tcp_connections_arg="${BENCH_TCP_CONNECTIONS:-1}"
tcp_frame_bytes_arg="${BENCH_TCP_FRAME_BYTES:-64}"
list_flag=0
help_flag=0

case "$build_force" in
  0 | 1) ;;
  '')
    build_force=0
    ;;
  *)
    printf 'workloads.sh: bad value for BENCH_WORKLOAD_BUILD: %s (expected 0 or 1)\n' "$build_force" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'workloads.sh: setup error: %s\n' "$1" >&2
  exit 2
}

bad_arg() {
  printf 'workloads.sh: %s\n' "$1" >&2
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
    --serve-workers)
      (($# >= 2)) || bad_arg "--serve-workers needs a value"
      serve_workers_arg="$2"
      shift 2
      ;;
    --serve-connections)
      (($# >= 2)) || bad_arg "--serve-connections needs a value"
      serve_connections_arg="$2"
      shift 2
      ;;
    --serve-refused)
      (($# >= 2)) || bad_arg "--serve-refused needs a value"
      serve_refused_arg="$2"
      shift 2
      ;;
    --mailbox-capacity)
      (($# >= 2)) || bad_arg "--mailbox-capacity needs a value"
      mailbox_capacity_arg="$2"
      shift 2
      ;;
    --tcp-connections)
      (($# >= 2)) || bad_arg "--tcp-connections needs a value"
      tcp_connections_arg="$2"
      shift 2
      ;;
    --tcp-frame-bytes)
      (($# >= 2)) || bad_arg "--tcp-frame-bytes needs a value"
      tcp_frame_bytes_arg="$2"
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
Usage: bench/workloads.sh [options]

Runs the perfWorkloads executable for each selected dependent workload shape in canonical order
(pinned-serve, mailbox-loop, tcp-framed) and repeat, validates every record and prints only the
`bench|...` record lines to stdout. Build output and diagnostics go to stderr.

Options:
  --scenario <pinned-serve|mailbox-loop|tcp-framed|all>
                              scenario to run (default all; env BENCH_WORKLOAD_SCENARIO)
  --mode <cps>                mode passed to the executable (default cps; only cps is supported;
                              env BENCH_WORKLOAD_MODE)
  --iterations <N>            iterations per invocation (default 1000; env BENCH_WORKLOAD_ITERATIONS)
  --repeats <N>               repeated invocations per scenario, repeat=1..N (default 1;
                              env BENCH_WORKLOAD_REPEATS)
  --pin-cpus <csv|first|none> CPU pinning for each invocation (default first; env BENCH_WORKLOAD_PIN_CPUS)
  --binary <path>             perfWorkloads executable (default .lake/build/bin/perfWorkloads;
                              env BENCH_WORKLOAD_BINARY)
  --build                     force `nix develop -c lake build perfWorkloads` (env BENCH_WORKLOAD_BUILD=1)
  --list                      print the scenario list (same lines as perfWorkloads --list-scenarios)
                              and exit 0
  --help                      print this help and exit 0

Shape knobs:
  --serve-workers <P>         pinned-serve carrier/executor workers, 1..256 (default 2; env BENCH_SERVE_WORKERS)
  --serve-connections <C>     pinned-serve client connections, N >= C (default 2; env BENCH_SERVE_CONNECTIONS)
  --serve-refused <R>         pinned-serve post-close refused connect probes, >= 0 (default 1;
                              env BENCH_SERVE_REFUSED)
  --mailbox-capacity <K>      mailbox-loop ParkedLane.Home capacity/batch depth, >= 1 (default 1;
                              env BENCH_MAILBOX_CAPACITY)
  --tcp-connections <C>       tcp-framed connections, N >= C (default 1; env BENCH_TCP_CONNECTIONS)
  --tcp-frame-bytes <B>       tcp-framed frame payload bytes, 1..4294967295 (default 64;
                              env BENCH_TCP_FRAME_BYTES)

Optional BENCH-RECORD fields appended after loadAfter, in this documented order:
  pinned-serve: serveWorkers, serveConnections, serveRefused, accepted, served, refused, settled,
                cancelRequested, cancelFailures, drainKind
    serveWorkers/serveConnections/serveRefused are the selected scaling inputs; accepted is the
    group drain report's accepted count, served is the completed handler body count, refused is
    the failed post-close connect probe count, settled/cancelRequested/cancelFailures and
    drainKind are the Policy.settle drain report (drainKind=closed).
  mailbox-loop: mailboxCapacity (the selected ParkedLane.Home capacity; offers are batched up to
                this many in flight, awaiting each batch's tickets before the next)
  tcp-framed: connections, frameBytes (the selected connection and frame payload byte counts)
  Every optional value is decimal except drainKind=closed. The driver validates the exact optional
  keys and order, the selected knob values, and pinned-serve count consistency
  (accepted == served == settled == serveConnections, refused == serveRefused,
  cancelRequested == cancelFailures == 0, drainKind == closed).

Relative --binary paths resolve from the repository root. The driver prepends
<repo-root>/.lake/build/lib to LD_LIBRARY_PATH for every child, builds on demand when the binary
is absent or not executable or --build is set (build output on stderr), and exits 0 when every
expected record was produced and validated, 1 when an invocation failed or a record is missing,
extra or malformed, and 2 on its own argument, knob, build or pinning setup error.
EOF
}

print_list() {
  cat <<'EOF'
scenario|pinned-serve|modes=cps|description=N request-reply exchanges over a pinned-group serve loop draining under Policy.settle
scenario|mailbox-loop|modes=cps|description=N ParkedLane.Home offer and Ticket cycles on an attached lane with a capacity knob
scenario|tcp-framed|modes=cps|description=N length-prefixed framed echo exchanges over public TCP listener and client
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

is_positive_nat "$iterations_arg" || bad_arg "--iterations/BENCH_WORKLOAD_ITERATIONS must be a positive integer, got '$iterations_arg'"
is_positive_nat "$repeats_arg" || bad_arg "--repeats/BENCH_WORKLOAD_REPEATS must be a positive integer, got '$repeats_arg'"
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
  bad_arg "--mode/BENCH_WORKLOAD_MODE must be cps, got '$mode_arg'"
fi

if ! is_nat "$serve_workers_arg" || ((10#$serve_workers_arg < 1 || 10#$serve_workers_arg > 256)); then
  bad_arg "--serve-workers/BENCH_SERVE_WORKERS must be an integer in 1..256, got '$serve_workers_arg'"
fi
serve_workers=$((10#$serve_workers_arg))

is_positive_nat "$serve_connections_arg" || bad_arg "--serve-connections/BENCH_SERVE_CONNECTIONS must be a positive integer, got '$serve_connections_arg'"
serve_connections=$((10#$serve_connections_arg))

is_nat "$serve_refused_arg" || bad_arg "--serve-refused/BENCH_SERVE_REFUSED must be a nonnegative integer, got '$serve_refused_arg'"
serve_refused=$((10#$serve_refused_arg))

is_positive_nat "$mailbox_capacity_arg" || bad_arg "--mailbox-capacity/BENCH_MAILBOX_CAPACITY must be a positive integer, got '$mailbox_capacity_arg'"
mailbox_capacity=$((10#$mailbox_capacity_arg))

is_positive_nat "$tcp_connections_arg" || bad_arg "--tcp-connections/BENCH_TCP_CONNECTIONS must be a positive integer, got '$tcp_connections_arg'"
tcp_connections=$((10#$tcp_connections_arg))

if ! is_nat "$tcp_frame_bytes_arg" || ((10#$tcp_frame_bytes_arg < 1 || 10#$tcp_frame_bytes_arg > 4294967295)); then
  bad_arg "--tcp-frame-bytes/BENCH_TCP_FRAME_BYTES must be an integer in 1..4294967295, got '$tcp_frame_bytes_arg'"
fi
tcp_frame_bytes=$((10#$tcp_frame_bytes_arg))

if [[ "$scenario_arg" == "all" || "$scenario_arg" == "pinned-serve" ]]; then
  if ((iterations < serve_connections)); then
    bad_arg "--iterations ($iterations) must be at least --serve-connections ($serve_connections) for pinned-serve"
  fi
fi
if [[ "$scenario_arg" == "all" || "$scenario_arg" == "tcp-framed" ]]; then
  if ((iterations < tcp_connections)); then
    bad_arg "--iterations ($iterations) must be at least --tcp-connections ($tcp_connections) for tcp-framed"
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
    printf 'workloads.sh: executable %s is missing; building perfWorkloads\n' "$binary_arg" >&2
  fi
  build_force=1
fi

if ((build_force)); then
  printf 'workloads.sh: building perfWorkloads via nix develop -c lake build perfWorkloads\n' >&2
  if ! nix develop -c lake build perfWorkloads >&2; then
    setup_error "nix develop -c lake build perfWorkloads failed"
  fi
fi

[[ -f "$binary_arg" && -x "$binary_arg" ]] || setup_error "perfWorkloads executable not found or not executable at $binary_arg"

# --- records ---------------------------------------------------------------------------------

tmpdir="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() {
  rm -rf "$tmpdir"
}
trap cleanup EXIT

out_file="$tmpdir/record.out"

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
        v = optValArr[i]
        if (!(k in vals)) { bad = "missing optional key " k; exit }
        if (vals[k] != v) {
          bad = "optional field " k " is " vals[k] ", expected " v; exit
        }
        if (k != "drainKind" && vals[k] !~ /^[0-9]+$/) {
          bad = "non-numeric optional value for " k; exit
        }
      }
    }
    END {
      if (bad != "") {
        printf "workloads.sh: malformed record for scenario=%s mode=%s repeat=%s: %s\n", es, em, er, bad > "/dev/stderr"
        exit 1
      }
      if (NR != 1) {
        printf "workloads.sh: malformed record for scenario=%s mode=%s repeat=%s: expected exactly one line\n", es, em, er > "/dev/stderr"
        exit 1
      }
    }
  '
}

emit_invocation() {
  local scenario="$1" mode="$2" repeat="$3"
  local args=(--scenario "$scenario" --mode "$mode" --iterations "$iterations" --repeat "$repeat")
  local optkeys="" optvals=""
  case "$scenario" in
    pinned-serve)
      args+=(--serve-workers "$serve_workers" --serve-connections "$serve_connections" --serve-refused "$serve_refused")
      optkeys="serveWorkers,serveConnections,serveRefused,accepted,served,refused,settled,cancelRequested,cancelFailures,drainKind"
      optvals="$serve_workers,$serve_connections,$serve_refused,$serve_connections,$serve_connections,$serve_refused,$serve_connections,0,0,closed"
      ;;
    mailbox-loop)
      args+=(--mailbox-capacity "$mailbox_capacity")
      optkeys="mailboxCapacity"
      optvals="$mailbox_capacity"
      ;;
    tcp-framed)
      args+=(--tcp-connections "$tcp_connections" --tcp-frame-bytes "$tcp_frame_bytes")
      optkeys="connections,frameBytes"
      optvals="$tcp_connections,$tcp_frame_bytes"
      ;;
    *)
      setup_error "internal: unexpected scenario '$scenario'"
      ;;
  esac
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
    printf 'workloads.sh: executable failed: scenario=%s mode=%s repeat=%s status=%d\n' \
      "$scenario" "$mode" "$repeat" "$status" >&2
    exit 1
  fi
  mapfile -t rec_lines <"$out_file"
  if ((${#rec_lines[@]} != 1)); then
    printf 'workloads.sh: malformed record for scenario=%s mode=%s repeat=%s: expected 1 line, got %d\n' \
      "$scenario" "$mode" "$repeat" "${#rec_lines[@]}" >&2
    exit 1
  fi
  local record="${rec_lines[0]}"
  validate_record "$scenario" "$mode" "$repeat" "$optkeys" "$optvals" "$record" || exit 1
  printf '%s\n' "$record"
}

# --- selection order -------------------------------------------------------------------------

selected_scenarios=()
if [[ "$scenario_arg" == "all" ]]; then
  selected_scenarios=("${SCENARIOS[@]}")
else
  selected_scenarios=("$scenario_arg")
fi

for s in "${selected_scenarios[@]}"; do
  for ((r = 1; r <= repeats; r++)); do
    emit_invocation "$s" "cps" "$r"
  done
done

exit 0

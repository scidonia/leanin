#!/usr/bin/env bash
#
# Bounded paired measurement harness for A294 async/executor primitives.
#
# Usage, from the repository root (inside the dev shell):
#   nix develop -c bash bench/async-primitives.sh --help
#   nix develop -c bash bench/async-primitives.sh --scenario existing
#   nix develop -c bash bench/async-primitives.sh --scenario new
#   nix develop -c bash bench/async-primitives.sh --scenario new --arm slot-lifecycle \
#     --iterations 16 --repeat 1
#
# Global lock requirement: this script does NOT acquire a lock itself. Every heavy build/link/benchmark
# series must be wrapped once at the outermost invocation under the machine-wide heavy lock, for example:
#   flock /tmp/maren-heavy-build.lock bash -c \
#     'cd <repository> && nix develop -c bash bench/async-primitives.sh --scenario existing'
# It also expects the Lean toolchain from `nix develop` (run under `nix develop -c ...`).
#
# What it does: compiles the standalone driver(s) with `lake env lean --stdin -c` and links them in a
# temporary directory with `lake env leanc` against the tree's built static libraries and native archives
# (direct archive arguments, no response-file rewrite), then runs each selected scenario/arm and validates
# every printed BENCH-RECORD line against bench/PROTOCOL.md before writing raw lines to --out and stdout.
#
# Scenarios:
#   existing (bench/async-primitives/ExistingBench.lean, compiled from the same source against base and
#             candidate trees):
#     drain-settle      N tickets admitted outside span, settled inside span (base List scan vs map)
#     blocking-submit   width-1 BlockingPool blocked by gated first job, N submits inside span
#     wait-finished     N pre-created executors/gates/wakers, N runCarriers calls inside span
#     take-empty        N Executor.takeFor 0 calls on an empty executor (noisy microbenchmark)
#   new (bench/async-primitives/NewPrimitivesBench.lean, candidate tree only, record gains |arm=<token>):
#     slot-lifecycle    arm=slot | arm=join
#     inline-spawn      arm=inline | arm=spawn-await
#     blocking-direct   arm=direct (CPS recursion, no per-op Join) | arm=spawn (Task spawn/await)
#     stream-mailbox    arm=mailbox (wrapper) | arm=mpsc (raw Mpsc lower-bound baseline)
#
# Alternating/interleaved order (documented for reading raw records):
#   Existing scenarios run in canonical order; within each scenario, for repeat r=1..R the base driver and
#   candidate driver run in base-then-candidate order on odd repeats and candidate-then-base on even repeats.
#   New scenarios run in canonical order; within each scenario, for repeat r=1..R the arms run in listed
#   order on odd repeats and reversed order on even repeats. Each line is one invocation sample.
#
# Base tree handling: --base-root <dir> uses that existing directory; otherwise the default /tmp/a294-base
# is used when present, else base commit 260dfda1988fcfa342b0ff178bab494389675663 is extracted with
# `git archive` into a fresh temporary directory. The same ExistingBench.lean source is compiled against
# each tree. Unless --commit is passed, each driver detects commit from its invocation working directory.
#
# Limits: synthetic scenarios only; the script/driver does not pin CPUs (`pinning` reports the actual
# Cpus_allowed_list; pin externally if desired); one record is one sample and no cross-invocation ratio is
# implied; NewBench arms are candidate-only and run one arm per invocation; `take-empty` is a noisy
# allocation/poll microbenchmark; `wait-finished` pre-creates N fresh executors, per-run Join/start gates,
# root programs and off-thread wakers outside the timed span and times only N sequential runCarriers calls
# (executor/gate/waker setup excluded identically for base and candidate); `blocking-direct` arm=direct
# uses CPS recursion with no per-operation Task.Join while arm=spawn uses Task.Async.spawn + await (full
# Task/Join/Hooks path); `stream-mailbox` arm=mailbox is the wrapper over raw arm=mpsc (a lower-bound
# baseline for the ring alone); await-slot throughput is omitted from this harness. No general
# scheduler/progress proof claim and no integrated serve-route claim is made by these records.
#
# Exit status:
#   0  every selected driver run succeeded and every BENCH-RECORD line validated
#   1  a driver reported a verification failure, or record validation failed
#   2  bad argument, setup/build/link/run setup failure, or watchdog timeout

set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'async-primitives.sh: setup error: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'async-primitives.sh: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly base_commit="260dfda1988fcfa342b0ff178bab494389675663"
readonly default_base_root="/tmp/a294-base"
readonly build_watchdog="${ASYNC_PRIMITIVES_BUILD_WATCHDOG:-1800}"
readonly run_watchdog="${ASYNC_PRIMITIVES_RUN_WATCHDOG:-600}"

setup_error() {
  printf 'async-primitives.sh: setup error: %s\n' "$1" >&2
  shift || true
  local detail
  for detail in "$@"; do
    [ -n "$detail" ] && printf '  %s\n' "$detail" >&2
  done
  exit 2
}

record_error() {
  printf 'async-primitives.sh: record error: %s\n' "$1" >&2
  shift || true
  local detail
  for detail in "$@"; do
    [ -n "$detail" ] && printf '  %s\n' "$detail" >&2
  done
  exit 1
}

bad_arg() {
  printf 'async-primitives.sh: %s\n' "$1" >&2
  exit 2
}

usage() {
  sed -n '3,61p' "$0" | sed 's/^# \{0,1\}//'
}

readonly -a existing_scenarios=(drain-settle blocking-submit wait-finished take-empty)
readonly -a new_scenarios=(slot-lifecycle inline-spawn blocking-direct stream-mailbox)

scenario_arms() {
  case "$1" in
  slot-lifecycle) printf '%s\n' slot join ;;
  inline-spawn) printf '%s\n' inline spawn-await ;;
  blocking-direct) printf '%s\n' direct spawn ;;
  stream-mailbox) printf '%s\n' mailbox mpsc ;;
  *) return 1 ;;
  esac
}

default_iterations() {
  case "$1" in
  drain-settle) printf '%s\n' 4096 ;;
  blocking-submit) printf '%s\n' 4096 ;;
  wait-finished) printf '%s\n' 50 ;;
  take-empty) printf '%s\n' 500000 ;;
  slot-lifecycle) printf '%s\n' 100000 ;;
  inline-spawn) printf '%s\n' 10000 ;;
  blocking-direct) printf '%s\n' 1000 ;;
  stream-mailbox) printf '%s\n' 20000 ;;
  *) return 1 ;;
  esac
}

is_existing_scenario() {
  local s
  for s in "${existing_scenarios[@]}"; do
    [ "$s" = "$1" ] && return 0
  done
  return 1
}

is_new_scenario() {
  local s
  for s in "${new_scenarios[@]}"; do
    [ "$s" = "$1" ] && return 0
  done
  return 1
}

arm_belongs_to() {
  local scenario="$1" arm="$2" a
  while IFS= read -r a; do
    [ "$a" = "$arm" ] && return 0
  done < <(scenario_arms "$scenario")
  return 1
}

arm_scenario() {
  local arm="$1" s a
  for s in "${new_scenarios[@]}"; do
    while IFS= read -r a; do
      if [ "$a" = "$arm" ]; then
        printf '%s\n' "$s"
        return 0
      fi
    done < <(scenario_arms "$s")
  done
  return 1
}

# --- arguments --------------------------------------------------------------------------------------

scenario_sel="all"
arm_sel=""
iterations_arg=""
repeats_arg=1
commit_arg=""
base_root_arg=""
out_arg=""
help_flag=0

while (($# > 0)); do
  case "$1" in
  --scenario)
    (($# >= 2)) || bad_arg "--scenario needs a value"
    [ -n "$2" ] || bad_arg "--scenario needs a nonempty value"
    scenario_sel="$2"
    shift 2
    ;;
  --arm)
    (($# >= 2)) || bad_arg "--arm needs a value"
    [ -n "$2" ] || bad_arg "--arm needs a nonempty value"
    arm_sel="$2"
    shift 2
    ;;
  --iterations)
    (($# >= 2)) || bad_arg "--iterations needs a value"
    iterations_arg="$2"
    shift 2
    ;;
  --repeat | --repeats)
    (($# >= 2)) || bad_arg "$1 needs a value"
    repeats_arg="$2"
    shift 2
    ;;
  --commit)
    (($# >= 2)) || bad_arg "--commit needs a value"
    [ -n "$2" ] || bad_arg "--commit needs a nonempty value"
    commit_arg="$2"
    shift 2
    ;;
  --base-root)
    (($# >= 2)) || bad_arg "--base-root needs a value"
    [ -n "$2" ] || bad_arg "--base-root needs a nonempty value"
    base_root_arg="$2"
    shift 2
    ;;
  --out)
    (($# >= 2)) || bad_arg "--out needs a value"
    [ -n "$2" ] || bad_arg "--out needs a nonempty value"
    out_arg="$2"
    shift 2
    ;;
  --help | -h)
    help_flag=1
    shift
    ;;
  *)
    bad_arg "unknown argument '$1' (use --help)"
    ;;
  esac
done

if [ "$help_flag" -eq 1 ]; then
  usage
  exit 0
fi

case "$scenario_sel" in
all | existing | new) ;;
*)
  if ! is_existing_scenario "$scenario_sel" && ! is_new_scenario "$scenario_sel"; then
    bad_arg "unknown --scenario '$scenario_sel' (expected existing, new, all, or a scenario name)"
  fi
  ;;
esac

is_positive_int() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

if [ -n "$iterations_arg" ]; then
  is_positive_int "$iterations_arg" ||
    bad_arg "--iterations must be a positive integer, got '$iterations_arg'"
fi
is_positive_int "$repeats_arg" ||
  bad_arg "--repeat must be a positive integer, got '$repeats_arg'"

# Selected existing scenarios and selected new scenario/arm pairs.
declare -a selected_existing=()
declare -a selected_new=()

case "$scenario_sel" in
existing)
  selected_existing=("${existing_scenarios[@]}")
  ;;
new)
  for s in "${new_scenarios[@]}"; do
    while IFS= read -r a; do
      selected_new+=("$s:$a")
    done < <(scenario_arms "$s")
  done
  ;;
all)
  selected_existing=("${existing_scenarios[@]}")
  for s in "${new_scenarios[@]}"; do
    while IFS= read -r a; do
      selected_new+=("$s:$a")
    done < <(scenario_arms "$s")
  done
  ;;
*)
  if is_existing_scenario "$scenario_sel"; then
    selected_existing=("$scenario_sel")
  else
    while IFS= read -r a; do
      selected_new+=("$scenario_sel:$a")
    done < <(scenario_arms "$scenario_sel")
  fi
  ;;
esac

# Apply --arm: an arm token, a new scenario name, or "all". Existing scenarios have no arm field, so an
# arm selector restricts the run to new scenarios and rejects an explicit existing selection.
if [ -n "$arm_sel" ] && [ "$arm_sel" != "all" ]; then
  if [ "${#selected_existing[@]}" -gt 0 ] &&
    { [ "$scenario_sel" = "existing" ] || is_existing_scenario "$scenario_sel"; }; then
    bad_arg "--arm is only valid for new-primitive scenarios (no arm field exists for existing scenarios)"
  fi
  declare -a filtered_new=()
  if is_new_scenario "$arm_sel"; then
    if [ "$scenario_sel" != "all" ] && [ "$scenario_sel" != "new" ] && [ "$scenario_sel" != "$arm_sel" ]; then
      bad_arg "--arm scenario '$arm_sel' conflicts with --scenario '$scenario_sel'"
    fi
    for entry in "${selected_new[@]}"; do
      [ "${entry%%:*}" = "$arm_sel" ] && filtered_new+=("$entry")
    done
  else
    matched_scenario="$(arm_scenario "$arm_sel" || true)"
    if [ -z "$matched_scenario" ]; then
      bad_arg "--arm '$arm_sel' is not a known new arm or new scenario"
    fi
    if [ "$scenario_sel" != "all" ] && [ "$scenario_sel" != "new" ] &&
      [ "$scenario_sel" != "$matched_scenario" ]; then
      bad_arg "--arm '$arm_sel' belongs to scenario '$matched_scenario', not '$scenario_sel'"
    fi
    for entry in "${selected_new[@]}"; do
      [ "$entry" = "$matched_scenario:$arm_sel" ] && filtered_new+=("$entry")
    done
  fi
  selected_new=("${filtered_new[@]}")
  # An arm selector targets new scenarios only; drop the implicit existing selection from `all`.
  selected_existing=()
fi

if [ "${#selected_existing[@]}" -eq 0 ] && [ "${#selected_new[@]}" -eq 0 ]; then
  bad_arg "selection matched no scenario/arm"
fi

# --- output path ------------------------------------------------------------------------------------

commit_for_name="${commit_arg:-}"
if [ -z "$commit_for_name" ]; then
  commit_for_name="$(git rev-parse HEAD 2>/dev/null || true)"
fi
[ -n "$commit_for_name" ] || commit_for_name="unknown"
commit_for_name="$(printf '%s' "$commit_for_name" | tr -c 'A-Za-z0-9._-' '_')"
out_file="${out_arg:-bench/results/async-primitives-${commit_for_name}.txt}"

# --- temporary directory and build helpers ----------------------------------------------------------

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

command -v lake >/dev/null 2>&1 ||
  setup_error "lake is not on PATH; run the script inside the repository dev shell (nix develop -c bash ...)"

bounded_build() {
  timeout "$build_watchdog" "$@"
}

readonly -a driver_archives=(
  .lake/build/lib/libleanin_LeanIn.a
  leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
  .lake/build/lib/liblane_handoff_mpsc.a
  .lake/build/lib/liblane_handoff_spsc.a
  leanin-core/.lake/build/lib/libsync_core.a
  .lake/build/lib/liblane_handoff_common.a
  .lake/build/lib/libpinned_cell.a
  .lake/build/lib/libnetuv.a
)

build_libs() {
  local root="$1" label="$2" log="$tmp/build-$2.log"
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc
    lane_handoff_spsc sync_core)
  if [ -f "$root/leanin-core/lakefile.lean" ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  (cd "$root" && bounded_build lake build "${targets[@]}") >"$log" 2>&1 ||
    setup_error "LeanIn static library or native archives did not build in $label ($root)" \
      "$(tail -n 60 "$log")"
}

last_driver=""
build_driver() {
  local root="$1" source="$2" stem="$3" label="$4"
  local outdir="$tmp/$stem"
  mkdir -p "$outdir" || setup_error "cannot create driver build directory $outdir"
  local cfile="$outdir/$stem.c"
  local exe="$outdir/$stem"
  local lean_log="$outdir/lean.log"
  local link_log="$outdir/link.log"
  [ -f "$source" ] || setup_error "driver source is absent: $source"
  (cd "$root" && bounded_build lake env lean --stdin -c "$cfile") <"$source" >"$lean_log" 2>&1 ||
    setup_error "benchmark driver $stem did not compile against $label ($root)" \
      "$(tail -n 60 "$lean_log")"
  [ -s "$cfile" ] || setup_error "benchmark driver $stem produced no C output against $label"
  local archive
  for archive in "${driver_archives[@]}"; do
    [ -f "$root/$archive" ] ||
      setup_error "missing link archive for $label: $root/$archive" \
        "run inside $root: lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core"
  done
  (cd "$root" && bounded_build lake env leanc -o "$exe" "$cfile" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${driver_archives[@]}" -luv) \
    >"$link_log" 2>&1 ||
    setup_error "benchmark driver $stem did not link against $label ($root)" \
      "$(tail -n 60 "$link_log")"
  [ -x "$exe" ] || setup_error "benchmark driver $stem executable was not produced for $label"
  last_driver="$exe"
}

readonly existing_source="$repo_root/bench/async-primitives/ExistingBench.lean"
readonly new_source="$repo_root/bench/async-primitives/NewPrimitivesBench.lean"

candidate_libs_built=0
base_libs_built=0
candidate_existing_driver=""
base_existing_driver=""
candidate_new_driver=""

if [ "${#selected_existing[@]}" -gt 0 ]; then
  build_libs "$repo_root" candidate
  candidate_libs_built=1
  build_driver "$repo_root" "$existing_source" candidate-existing "candidate"
  candidate_existing_driver="$last_driver"

  if [ -n "$base_root_arg" ]; then
    [ -d "$base_root_arg" ] || setup_error "--base-root directory does not exist: $base_root_arg"
    [ -d "$base_root_arg/LeanIn" ] || setup_error "--base-root has no LeanIn tree: $base_root_arg"
    base_root="$(cd "$base_root_arg" && pwd)"
  elif [ -d "$default_base_root/LeanIn" ]; then
    base_root="$(cd "$default_base_root" && pwd)"
  else
    command -v git >/dev/null 2>&1 || setup_error "git is unavailable and base archive is absent"
    command -v tar >/dev/null 2>&1 || setup_error "tar is unavailable and base archive is absent"
    base_root="$tmp/base-src"
    mkdir -p "$base_root" || setup_error "cannot create temporary base source directory"
    git archive "$base_commit" 2>"$tmp/base-archive.err" | tar -x -C "$base_root" ||
      setup_error "cannot extract base commit $base_commit from git archive" \
        "$(tail -n 20 "$tmp/base-archive.err")"
  fi
  [ -f "$base_root/leanin-core/lakefile.lean" ] ||
    setup_error "base tree has no leanin-core package: $base_root"
  build_libs "$base_root" base
  base_libs_built=1
  build_driver "$base_root" "$existing_source" base-existing "base ($base_root)"
  base_existing_driver="$last_driver"
fi

if [ "${#selected_new[@]}" -gt 0 ]; then
  if [ "$candidate_libs_built" -eq 0 ]; then
    build_libs "$repo_root" candidate
    candidate_libs_built=1
  fi
  build_driver "$repo_root" "$new_source" candidate-new "candidate"
  candidate_new_driver="$last_driver"
fi

# --- BENCH-RECORD validation ------------------------------------------------------------------------

readonly -a base_keys=(protocol repeat scenario mode iterations wallNs nsPerOp processWallMs
  processCpuUserMs processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore
  loadAfter)

is_nat() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

validate_row() {
  local row="$1" exp_scenario="$2" exp_arm="$3" exp_repeat="$4" exp_iters="$5"
  local -a keys=("${base_keys[@]}")
  if [ -n "$exp_arm" ]; then
    keys+=(arm)
  fi
  case "$row" in
  bench\|*) ;;
  *) record_error "record does not begin with bench|" "row: [$row]" ;;
  esac
  case "$row" in
  *\|) record_error "record ends with a trailing pipe" "row: [$row]" ;;
  *\|\|*) record_error "record has an empty field" "row: [$row]" ;;
  esac
  local -a toks=()
  IFS='|' read -r -a toks <<<"$row"
  [ "${#toks[@]}" -eq $((${#keys[@]} + 1)) ] ||
    record_error "record has ${#toks[@]} fields, expected $((${#keys[@]} + 1))" "row: [$row]"
  local -A vals=()
  local i key tok val
  for ((i = 0; i < ${#keys[@]}; i++)); do
    tok="${toks[$((i + 1))]}"
    case "$tok" in
    *=*) ;;
    *) record_error "field $((i + 1)) has no '=' value" "row: [$row]" ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    [ "$key" = "${keys[$i]}" ] ||
      record_error "field $((i + 1)) is '$key', expected '${keys[$i]}'" "row: [$row]"
    [ -n "$val" ] || record_error "field '$key' is empty" "row: [$row]"
    vals["$key"]="$val"
  done

  local name
  for name in protocol repeat iterations wallNs nsPerOp processWallMs processCpuUserMs \
    processCpuSysMs processCpuMs cores; do
    is_nat "${vals[$name]}" ||
      record_error "field '$name' is not an unpadded decimal integer: '${vals[$name]}'" "row: [$row]"
  done

  [ "${vals[protocol]}" = "1" ] ||
    record_error "protocol is '${vals[protocol]}', expected 1" "row: [$row]"
  [ "${vals[mode]}" = "cps" ] ||
    record_error "mode is '${vals[mode]}', expected cps" "row: [$row]"
  [ "${vals[scenario]}" = "$exp_scenario" ] ||
    record_error "scenario is '${vals[scenario]}', expected '$exp_scenario'" "row: [$row]"
  [ "${vals[repeat]}" = "$exp_repeat" ] ||
    record_error "repeat is '${vals[repeat]}', expected $exp_repeat" "row: [$row]"
  [ "${vals[iterations]}" = "$exp_iters" ] ||
    record_error "iterations is '${vals[iterations]}', expected $exp_iters" "row: [$row]"
  if [ -n "$exp_arm" ]; then
    [ "${vals[arm]}" = "$exp_arm" ] ||
      record_error "arm is '${vals[arm]}', expected '$exp_arm'" "row: [$row]"
    arm_belongs_to "$exp_scenario" "${vals[arm]}" ||
      record_error "scenario/arm pair '${vals[scenario]}/${vals[arm]}' is not allowed" "row: [$row]"
  else
    if is_new_scenario "$exp_scenario"; then
      record_error "new scenario '$exp_scenario' record is missing arm" "row: [$row]"
    fi
  fi

  [[ "${vals[pinning]}" =~ ^[0-9]+([,-][0-9]+)*$ ]] ||
    record_error "pinning is not a Linux CPU list: '${vals[pinning]}'" "row: [$row]"
  [[ "${vals[loadBefore]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] ||
    record_error "loadBefore is malformed: '${vals[loadBefore]}'" "row: [$row]"
  [[ "${vals[loadAfter]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] ||
    record_error "loadAfter is malformed: '${vals[loadAfter]}'" "row: [$row]"

  local wall_ns=$((10#${vals[wallNs]}))
  local iterations=$((10#${vals[iterations]}))
  local ns_per_op=$((10#${vals[nsPerOp]}))
  local expect_ns_per_op=$((wall_ns / iterations))
  [ "$ns_per_op" -eq "$expect_ns_per_op" ] ||
    record_error "nsPerOp=${vals[nsPerOp]}, expected floor(wallNs/iterations)=$expect_ns_per_op" \
      "row: [$row]"
  local cpu_user=$((10#${vals[processCpuUserMs]}))
  local cpu_sys=$((10#${vals[processCpuSysMs]}))
  [ $((10#${vals[processCpuMs]})) -eq $((cpu_user + cpu_sys)) ] ||
    record_error "processCpuMs=${vals[processCpuMs]}, expected $((cpu_user + cpu_sys))" "row: [$row]"
  [ $((10#${vals[cores]})) -ge 1 ] ||
    record_error "cores=${vals[cores]}, expected at least 1" "row: [$row]"
}

# --- driver invocation and record collection --------------------------------------------------------

: >"$tmp/records.txt"

run_one_driver() {
  local exe="$1" label="$2" scenario="$3" arm="$4" iters="$5" repeat="$6"
  local -a args=(--scenario "$scenario" --iterations "$iters" --repeat "$repeat")
  if [ -n "$arm" ]; then
    args+=(--arm "$arm")
  fi
  if [ -n "$commit_arg" ]; then
    args+=(--commit "$commit_arg")
  fi
  local out="$tmp/run-$label.out"
  local err="$tmp/run-$label.err"
  local rc=0
  timeout "$run_watchdog" "$exe" "${args[@]}" >"$out" 2>"$err" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "$label $scenario${arm:+/$arm} repeat $repeat did not finish within ${run_watchdog}s" \
      "$(tail -n 20 "$err")"
  elif [ "$rc" -eq 2 ]; then
    setup_error "$label $scenario${arm:+/$arm} repeat $repeat reported a setup failure" \
      "$(tail -n 20 "$err")"
  elif [ "$rc" -eq 1 ]; then
    record_error "$label $scenario${arm:+/$arm} repeat $repeat reported a verification failure" \
      "$(tail -n 20 "$err")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "$label $scenario${arm:+/$arm} repeat $repeat exited $rc" "$(tail -n 20 "$err")"
  fi
  local -a lines=()
  mapfile -t lines <"$out"
  [ "${#lines[@]}" -eq 1 ] ||
    record_error "$label $scenario${arm:+/$arm} repeat $repeat produced ${#lines[@]} stdout line(s), expected 1" \
      "stdout: [$(cat "$out")]" "stderr: $(tail -n 20 "$err")"
  validate_row "${lines[0]}" "$scenario" "$arm" "$repeat" "$iters"
  printf '%s\n' "${lines[0]}" >>"$tmp/records.txt"
}

# ExistingBench: per scenario, per repeat, alternate base/candidate order.
for scenario in "${existing_scenarios[@]}"; do
  found=0
  for sel in "${selected_existing[@]}"; do
    [ "$sel" = "$scenario" ] && found=1
  done
  [ "$found" -eq 1 ] || continue
  iters="${iterations_arg:-$(default_iterations "$scenario")}"
  for ((rep = 1; rep <= repeats_arg; rep++)); do
    if ((rep % 2 == 1)); then
      run_one_driver "$base_existing_driver" base "$scenario" "" "$iters" "$rep"
      run_one_driver "$candidate_existing_driver" candidate "$scenario" "" "$iters" "$rep"
    else
      run_one_driver "$candidate_existing_driver" candidate "$scenario" "" "$iters" "$rep"
      run_one_driver "$base_existing_driver" base "$scenario" "" "$iters" "$rep"
    fi
  done
done

# NewPrimitivesBench: per scenario, per repeat, alternate listed/reversed arm order.
for scenario in "${new_scenarios[@]}"; do
  declare -a arms=()
  for entry in "${selected_new[@]}"; do
    if [ "${entry%%:*}" = "$scenario" ]; then
      arms+=("${entry#*:}")
    fi
  done
  [ "${#arms[@]}" -gt 0 ] || continue
  iters="${iterations_arg:-$(default_iterations "$scenario")}"
  for ((rep = 1; rep <= repeats_arg; rep++)); do
    if ((rep % 2 == 1)); then
      for arm in "${arms[@]}"; do
        run_one_driver "$candidate_new_driver" candidate "$scenario" "$arm" "$iters" "$rep"
      done
    else
      for ((idx = ${#arms[@]} - 1; idx >= 0; idx--)); do
        run_one_driver "$candidate_new_driver" candidate "$scenario" "${arms[$idx]}" "$iters" "$rep"
      done
    fi
  done
done

out_dir="$(dirname "$out_file")"
mkdir -p "$out_dir" || setup_error "cannot create output directory: $out_dir"
cat "$tmp/records.txt" >"$out_file" || setup_error "cannot write output file: $out_file"
cat "$out_file"
exit 0

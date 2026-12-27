#!/usr/bin/env bash
#
# The opt-in metered task lifecycle counters contract. See tests/task-lifecycle-counters-contract.md.
#
# The fixture builds the static LeanIn and native link archives itself in `.lake`, then compiles and links the
# standalone caller from tests/task-lifecycle-counters-contract.lean into mktemp scratch. Run one scenario:
#
#   nix develop -c bash tests/task-lifecycle-counters-contract.sh TLC1
#
# TLC1: on a metered one-worker executor, the initial lifecycle counters are some 0/0/0; a Runtime.run root
# spawns one Task.Async.spawn child that parks on a Task.Join gate, and while the child is live the counters are
# 1/1/0; releasing the child and awaiting its handle makes them 1/1/1; the root adds nothing; the existing
# Metrics.carriers rows stay some with their prior fields; and Handle.metrics/Executor.lifecycleCounters agree.
#
# TLC2: Task.Async.spawnRoot with a resultReady barrier gives 1/1/0 while resultReady parks and 1/1/1 after the
# value is released and the handle awaited. A child whose Async.finally finalizer parks on a gate is cancelled;
# while the finalizer is pending the counters stay 2/2/1, and after the finalizer is released and the child
# settles they advance once to 2/2/2.
#
# TLC3: a child cancelled before its first firing leaves spawn=1, firstFire=0, settle=1, and draining the queued
# item leaves 1/0/1 with the body never run; a second child that completes gives 2/1/2; post-completion cancel
# and a duplicate Task.settleCompleted leave settle at 2 for that task, not 3.
#
# TLC4: accepted Handle.spawn, Runtime.spawnShared, Runtime.Spawn.spawn, Runtime.Spawn.spawnOn and
# Runtime.Pinned.start each add one spawn, one firstFire and one settle; refused routes on a stopped executor
# (spawnOn, Handle.spawn, spawnShared, Pinned.start) and spawnOn with an invalid worker leave counters unchanged;
# the Pinned source routes carry the counted spawn/firstFire sites, Pinned.placeOn's body is uncounted while
# keeping the context lifecycle for nested children, and no observer/callback/hook is added.
#
# TLC5: plain and metered one-worker executors run the same nested-child program with the same result; plain
# reports isMetered=false, Metrics.lifecycle=none, Executor.lifecycleCounters=none and Metrics.carriers=none;
# metered reports some 1/1/1 and carriers=some; spawning under Task.Ctx.unbound does not count on metered; and
# source checks hold for the plain item hot paths (no lifecycle mutation/new clock), TaskLifecycle.note* atomic
# adds without lock/clock, the lifecycle read without lock/clock, and the pure Cancel helpers, with affirmative
# controls on TaskLifecycle.noteSpawn's fetch-add and Executor.fireMetered's clock.
#
# TLC6: pure text and pin detector (no Lean build): docs/interface.md, docs/async-guide.md,
# docs/design/13-runtime-contract.md, docs/decisions.md, README.md and AGENTS.md contain the pinned aggregate,
# event-definition, snapshot-order, no-clock, wrap, root-exclusion, route-scope, no-observer and Phase-2-deferred
# literals with the existing "No consistent counter snapshot" phrase as same-run control; the awaitability
# table row count/hash pins agree with measured values; the lock-executor-hotpath protected hashes match the
# measured files; and the dogfood census DC1 check holds.
#
# Exit: 0 when the selected scenario's records and controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, malformed record, missing/malformed run output, or
# a detector control that did not hold).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_TASK_LIFECYCLE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_TASK_LIFECYCLE_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  TLC1 | TLC2 | TLC3 | TLC4 | TLC5 | TLC6) ;;
  *)
    printf 'setup error: usage: %s TLC1|TLC2|TLC3|TLC4|TLC5|TLC6\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'task-lifecycle-counters-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'task-lifecycle-counters-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Sched/Executor.lean ]] || setup_error "LeanIn/Sched/Executor.lean is absent"
[[ -f docs/interface.md ]] || setup_error "docs/interface.md is absent"
[[ -f tests/task-lifecycle-counters-contract.lean ]] ||
  setup_error "tests/task-lifecycle-counters-contract.lean is absent"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver=""
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# field_exact <record> <key> — sets FVAL to the value of the record's single exact `key=value` member.
# Returns 0 when exactly one member exists, 1 when absent, 2 when duplicated.
FVAL=""
field_exact() {
  local line="$1" key="$2" tok val="" count=0
  while IFS= read -r tok; do
    case "$tok" in
      "$key="*) count=$((count + 1)); val="${tok#"$key="}" ;;
    esac
  done < <(printf '%s\n' "$line" | tr '|' '\n')
  FVAL="$val"
  if [ "$count" -eq 0 ]; then return 1; fi
  if [ "$count" -gt 1 ]; then return 2; fi
  return 0
}

# nat_field <record> <what> <key> — sets NVAL to the record's decimal field or exits (missing is exit 1,
# duplicate or non-decimal is setup exit 2).
NVAL=""
nat_field() {
  local line="$1" what="$2" key="$3" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  if [ "$rc" -ne 0 ]; then assertion_failed "$what: missing key '$key'" "record: $line"; fi
  if ! is_nat "$FVAL"; then
    setup_error "$what: field '$key' is '$FVAL', not a decimal observation" "record: $line"
  fi
  NVAL="$FVAL"
}

# check_nat <record> <what> <key>...
check_nat() {
  local line="$1" what="$2" key
  shift 2
  for key in "$@"; do nat_field "$line" "$what" "$key"; done
}

# check_eq <record> <what> <key> <expected>
check_eq() {
  local line="$1" what="$2" key="$3" expected="$4" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  if [ "$rc" -ne 0 ]; then assertion_failed "$what: missing key '$key'" "record: $line"; fi
  [ "$FVAL" = "$expected" ] ||
    assertion_failed "$what: $key is '$FVAL', expected '$expected'" "record: $line"
}

# check_no_key <record> <what> <key>
check_no_key() {
  local line="$1" what="$2" key="$3" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  [ "$rc" -eq 1 ] ||
    assertion_failed "$what: record carries forbidden key '$key'" "record: $line"
}

# check_same_fields <record A> <record B> <what> <key>...
check_same_fields() {
  local line_a="$1" line_b="$2" what="$3" key rc va
  shift 3
  for key in "$@"; do
    field_exact "$line_a" "$key"
    rc=$?
    if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key' in first record" "record: $line_a"; fi
    if [ "$rc" -ne 0 ]; then assertion_failed "$what: first record missing key '$key'" "record: $line_a"; fi
    va="$FVAL"
    field_exact "$line_b" "$key"
    rc=$?
    if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key' in second record" "record: $line_b"; fi
    if [ "$rc" -ne 0 ]; then assertion_failed "$what: second record missing key '$key'" "record: $line_b"; fi
    [ "$va" = "$FVAL" ] ||
      assertion_failed "$what: $key differs between the two reads ('$va' vs '$FVAL')" \
        "first: $line_a" "second: $line_b"
  done
}

# control_one <record> <what> <key> — an affirmative control must be 1; anything else is setup exit 2.
control_one() {
  local line="$1" what="$2" key="$3" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  if [ "$rc" -ne 0 ]; then setup_error "$what: missing key '$key'" "record: $line"; fi
  [ "$FVAL" = "1" ] ||
    setup_error "$what: affirmative control did not hold ($key=$FVAL)" "record: $line"
}

# select_row <regex> <exact-token>... — sets ROW to the single matching record; a missing or repeated
# record is a Then failure, as the contract states.
ROW=""
select_row() {
  local pattern="$1"
  shift
  local line tok want ok found count=0 first=""
  while IFS= read -r line; do
    ok=1
    for want in "$@"; do
      found=0
      while IFS= read -r tok; do
        [ "$tok" = "$want" ] && found=1
      done < <(printf '%s\n' "$line" | tr '|' '\n')
      [ "$found" -eq 1 ] || ok=0
    done
    if [ "$ok" -eq 1 ]; then
      count=$((count + 1))
      [ "$count" -eq 1 ] && first="$line"
    fi
  done < <(grep -E "$pattern" "$out" || true)
  if [ "$count" -eq 0 ]; then
    assertion_failed "missing record matching '$pattern' with [$*]" \
      "output: $(tail -n 30 "$out" | tr '\n' ' ')"
  fi
  if [ "$count" -gt 1 ]; then
    assertion_failed "repeated record matching '$pattern' with [$*] (found $count)" "first: $first"
  fi
  ROW="$first"
}

ROW_COUNT=0
count_rows() {
  local pattern="$1"
  ROW_COUNT="$(grep -Ec "$pattern" "$out" || true)"
}

# select_line <regex> <what> — sets ROW to the single matching line.
select_line() {
  local pattern="$1" what="$2" line count=0 first=""
  while IFS= read -r line; do
    count=$((count + 1))
    [ "$count" -eq 1 ] && first="$line"
  done < <(grep -E "$pattern" "$out" || true)
  if [ "$count" -eq 0 ]; then
    assertion_failed "missing $what (pattern '$pattern')" "output: $(tail -n 20 "$out" | tr '\n' ' ')"
  fi
  if [ "$count" -gt 1 ]; then
    assertion_failed "repeated $what (found $count)" "first: $first"
  fi
  ROW="$first"
}

# validate_records <regex> — every matching record has at least a first and second kind token and each
# remaining token is `key=value`; a malformed record is setup exit 2.
validate_records() {
  local pattern="$1" line tok idx
  while IFS= read -r line; do
    idx=0
    while IFS= read -r tok; do
      idx=$((idx + 1))
      if [ "$idx" -le 2 ]; then
        [ -n "$tok" ] || setup_error "$scenario: malformed record (empty kind token)" "record: $line"
      else
        case "$tok" in
          ?*=*) ;;
          *) setup_error "$scenario: malformed record token '$tok' (expected key=value)" "record: $line" ;;
        esac
      fi
    done < <(printf '%s\n' "$line" | tr '|' '\n')
    [ "$idx" -ge 2 ] || setup_error "$scenario: malformed record (too few tokens)" "record: $line"
  done < <(grep -E "$pattern" "$out" || true)
}

# check_counters <case> <phase> <source> <present> <spawn> <firstFire> <settle>
check_counters() {
  local case_id="$1" phase="$2" source="$3" present="$4" sp="$5" ff="$6" st="$7"
  select_row "^${case_id}\\|counters\\|" phase="$phase" source="$source"
  local row="$ROW" what="$case_id $phase $source counters"
  check_eq "$row" "$what" present "$present"
  check_eq "$row" "$what" spawn "$sp"
  check_eq "$row" "$what" firstFire "$ff"
  check_eq "$row" "$what" settle "$st"
  LAST_COUNTERS="$row"
}

check_monotonic_counters() {
  local case_id="$1" prev_phase="$2" prev_source="$3" next_phase="$4" next_source="$5"
  select_row "^${case_id}\\|counters\\|" phase="$prev_phase" source="$prev_source"
  local a="$ROW"
  select_row "^${case_id}\\|counters\\|" phase="$next_phase" source="$next_source"
  local b="$ROW"
  local key
  for key in spawn firstFire settle; do
    nat_field "$a" "$case_id $prev_phase->$next_phase" "$key"
    local va="$NVAL"
    nat_field "$b" "$case_id $prev_phase->$next_phase" "$key"
    local vb="$NVAL"
    [ "$vb" -ge "$va" ] ||
      assertion_failed "$case_id: counter $key went backwards from $prev_phase ($va) to $next_phase ($vb)" \
        "before: $a" "after: $b"
  done
}

write_caller_source() {
  # The driver is the checked-in tests/task-lifecycle-counters-contract.lean; nothing is retyped here.
  [ -f "$repo_root/tests/task-lifecycle-counters-contract.lean" ] ||
    setup_error "tests/task-lifecycle-counters-contract.lean is absent"
}

build_driver() {
  local st
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc
    lane_handoff_spsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  timeout "$build_watchdog" lake build "${targets[@]}" >"$tmp/build.log" 2>&1
  st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "the LeanIn library or native link archives did not build within ${build_watchdog}s"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "the LeanIn library or native link archives did not build" \
      "$(tail -n 30 "$tmp/build.log" | tr '\n' ' ')"
  fi
  write_caller_source
  timeout "$build_watchdog" lake env lean --stdin -c \
    "$tmp/TaskLifecycleCountersContract.c" \
    <"$repo_root/tests/task-lifecycle-counters-contract.lean" >"$tmp/lean.log" 2>&1
  st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "the scenario caller did not compile within ${build_watchdog}s"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log" | tr '\n' ' ')"
  fi
  [ -s "$tmp/TaskLifecycleCountersContract.c" ] || setup_error "the scenario caller produced no C output"
  local -a archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    .lake/build/lib/liblane_handoff_spsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${archives[@]}"; do
    [ -f "$repo_root/$archive" ] ||
      setup_error "missing link archive: $archive" "run: lake build ${targets[*]}"
  done
  timeout "$build_watchdog" lake env leanc -o "$tmp/taskLifecycleDriver" \
    "$tmp/TaskLifecycleCountersContract.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    >"$tmp/link.log" 2>&1
  st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "the scenario caller did not link within ${build_watchdog}s"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log" | tr '\n' ' ')"
  fi
  [ -x "$tmp/taskLifecycleDriver" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/taskLifecycleDriver"
}

run_caller() {
  timeout "$watchdog" "$driver" "$scenario" >"$tmp/caller.out" 2>"$tmp/caller.err"
  local st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "$scenario: the caller did not finish within ${watchdog}s; a bounded wait is not the assertion" \
      "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
      "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "$scenario: the caller exited $st" \
      "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
      "caller stderr: $(tail -n 20 "$tmp/caller.err" | tr '\n' ' ')"
  fi
}

# --- source scanners ————————————————————————————————————————————————————————————————————————————————

# fn_body_match <file> <extended-regex> — the matching definition line and its indented body.
fn_body_match() {
  local file="$1" re="$2"
  awk -v re="$re" '
    $0 ~ re { on = 1; print; next }
    on && $0 ~ /^[^[:space:]]/ { exit }
    on { print }
  ' "$file"
}

fn_body_exec() {
  fn_body_match "$repo_root/LeanIn/Sched/Executor.lean" "^(private )?def Executor[.]"$1"([ (:]|$)"
}

fn_body_tasklc() {
  fn_body_match "$repo_root/LeanIn/Sched/Executor.lean" "^def TaskLifecycle[.]"$1"([ (:]|$)"
}

# count_occ <pattern> — occurrences of an extended regex in stdin, one decimal.
count_occ() {
  local pat="$1" hits
  hits="$(grep -oE "$pat" || true)"
  if [ -z "$hits" ]; then
    printf '0'
  else
    printf '%s\n' "$hits" | wc -l | tr -d ' '
  fi
}

# line_no <extended-regex> <text> — first 1-based line number matching the regex, or 0.
line_no() {
  local re="$1" text="$2" n
  n="$(printf '%s\n' "$text" | grep -nE -- "$re" | head -1 | cut -d: -f1 || true)"
  if [ -n "$n" ]; then printf '%s\n' "$n"; else printf '0'; fi
}

# branch_order_ok <accepted-re> <refused-re|-> <spawn-re> <text> — the spawn site lies after the accepted
# branch marker and, when a refused-re is given, before the refused branch marker.
branch_order_ok() {
  local accepted_re="$1" refused_re="$2" spawn_re="$3" text="$4" al rl sl
  al="$(line_no "$accepted_re" "$text")"
  sl="$(line_no "$spawn_re" "$text")"
  [ "$al" -gt 0 ] && [ "$sl" -gt "$al" ] || return 1
  if [ "$refused_re" != "-" ]; then
    rl="$(line_no "$refused_re" "$text")"
    [ "$rl" -gt "$sl" ] || return 1
  fi
  return 0
}

# after_line_ok <before-re> <spawn-re> <text> — the spawn site lies after the named call line.
after_line_ok() {
  local before_re="$1" spawn_re="$2" text="$3" bl sl
  bl="$(line_no "$before_re" "$text")"
  sl="$(line_no "$spawn_re" "$text")"
  [ "$bl" -gt 0 ] && [ "$sl" -gt "$bl" ]
}

run_tlc4_source() {
  local net="$repo_root/LeanIn/Runtime/Net.lean"
  local exec_src="$repo_root/LeanIn/Sched/Executor.lean"
  local ps_b so_b gp_b gs_b sl_b pl_b
  ps_b="$(fn_body_match "$net" '^def spawn .*[(]a : Pinned α[)]')"
  so_b="$(fn_body_match "$net" '^private def startOnCore ')"
  gp_b="$(fn_body_match "$net" '^private def spawnGroupPinned ')"
  gs_b="$(fn_body_match "$net" '^private def spawnGroupShared ')"
  sl_b="$(fn_body_match "$net" '^private def servePinnedLaunch ')"
  pl_b="$(fn_body_match "$net" '^def placeOn ')"

  local pinned_routes=1 c
  [ -n "$ps_b" ] || pinned_routes=0
  c="$(printf '%s\n' "$ps_b" | count_occ 'noteSpawn')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$ps_b" | count_occ 'noteFirstFire')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$ps_b" | count_occ 'withLifecycle.*env\.lifecycle|env\.lifecycle.*withLifecycle')"; [ "$c" -ge 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$ps_b" | count_occ 'withLifecycle')"; [ "$c" -eq 1 ] || pinned_routes=0

  [ -n "$so_b" ] || pinned_routes=0
  c="$(printf '%s\n' "$so_b" | count_occ 'noteSpawn')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$so_b" | count_occ 'noteFirstFire')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$so_b" | count_occ 'withLifecycle.*e\.taskLifecycle\?')"; [ "$c" -eq 1 ] || pinned_routes=0

  [ -n "$gp_b" ] || pinned_routes=0
  c="$(printf '%s\n' "$gp_b" | count_occ 'noteSpawn')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$gp_b" | count_occ 'noteFirstFire')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$gp_b" | count_occ 'withLifecycle')"; [ "$c" -eq 1 ] || pinned_routes=0

  [ -n "$gs_b" ] || pinned_routes=0
  c="$(printf '%s\n' "$gs_b" | count_occ 'noteSpawn')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$gs_b" | count_occ 'withLifecycle')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$gs_b" | count_occ 'fired cancel e a')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$gs_b" | count_occ 'noteFirstFire')"; [ "$c" -eq 0 ] || pinned_routes=0

  [ -n "$sl_b" ] || pinned_routes=0
  c="$(printf '%s\n' "$sl_b" | count_occ 'noteSpawn')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$sl_b" | count_occ 'noteFirstFire')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$sl_b" | count_occ 'withLifecycle.*e\.taskLifecycle\?')"; [ "$c" -eq 1 ] || pinned_routes=0
  c="$(printf '%s\n' "$sl_b" | count_occ 'lifecycle := e\.taskLifecycle\?')"; [ "$c" -ge 1 ] || pinned_routes=0

  local control_place=0
  if [ -n "$pl_b" ] && printf '%s\n' "$pl_b" | grep -q 'lifecycle := env\.lifecycle'; then
    control_place=1
  fi
  c="$(printf '%s\n' "$pl_b" | count_occ 'noteSpawn|noteFirstFire')"
  local place_uncounted=0
  if [ -n "$pl_b" ] && [ "$c" -eq 0 ]; then place_uncounted=1; fi

  local lc_slice tc_b lcc_b
  lc_slice="$(awk '
    /^structure TaskLifecycleCounters where/ { on = 1 }
    on { print }
    /^namespace Executor/ { exit }
  ' "$exec_src")"
  tc_b="$(fn_body_exec 'taskLifecycle[?]')"
  lcc_b="$(fn_body_exec lifecycleCounters)"
  lc_slice="$lc_slice
$tc_b
$lcc_b"
  local no_observer=1
  [ -n "$lc_slice" ] || no_observer=0
  [ -n "$tc_b" ] || no_observer=0
  [ -n "$lcc_b" ] || no_observer=0
  c="$(printf '%s\n' "$lc_slice" | count_occ 'Observer|observer|[Cc]allback|[Hh]ook')"
  [ "$c" -eq 0 ] || no_observer=0

  local acc_re='[|][[:space:]]*[.]accepted[[:space:]]*=>'
  local ref_re='[|][[:space:]]*[.]refused'
  branch_order_ok "$acc_re" "$ref_re" 'noteSpawn' "$ps_b" || pinned_routes=0
  branch_order_ok "$acc_re" "$ref_re" 'noteSpawn' "$gs_b" || pinned_routes=0
  branch_order_ok "$acc_re" "-" 'noteSpawn' "$so_b" || pinned_routes=0
  after_line_ok 'pinnedOwnerPush' 'noteSpawn' "$gp_b" || pinned_routes=0
  after_line_ok 'pinnedOwnerPush' 'noteSpawn' "$sl_b" || pinned_routes=0

  local control_order=1
  local good_admission=$'  | .accepted =>\n      lc.noteSpawn\n  | .refused => pure ()'
  local bad_admission=$'  | .accepted => pure ()\n  | .refused => pure ()\n  lc.noteSpawn'
  local bad_before=$'  lc.noteSpawn\n  | .accepted =>\n  | .refused => pure ()'
  local good_issue=$'  pinnedOwnerPush e w it\n  lc.noteSpawn'
  local bad_issue=$'  lc.noteSpawn\n  pinnedOwnerPush e w it'
  branch_order_ok "$acc_re" "$ref_re" 'noteSpawn' "$good_admission" || control_order=0
  if branch_order_ok "$acc_re" "$ref_re" 'noteSpawn' "$bad_admission"; then control_order=0; fi
  if branch_order_ok "$acc_re" "$ref_re" 'noteSpawn' "$bad_before"; then control_order=0; fi
  after_line_ok 'pinnedOwnerPush' 'noteSpawn' "$good_issue" || control_order=0
  if after_line_ok 'pinnedOwnerPush' 'noteSpawn' "$bad_issue"; then control_order=0; fi

  local control_note=0 control_serve_pinned=0
  if printf '%s\n' "$ps_b" | grep -q 'noteSpawn'; then control_note=1; fi
  if printf '%s\n' "$sl_b" | grep -q 'noteSpawn'; then control_serve_pinned=1; fi

  local control_no_observer=0
  c="$(printf '%s\n' 'TaskObserver callback hook' | count_occ 'Observer|observer|[Cc]allback|[Hh]ook')"
  if [ "$c" -gt 0 ]; then control_no_observer=1; fi

  local basic="$repo_root/LeanIn/Runtime/Basic.lean"
  local submit_b subawait_b carriers_b hm_b delegations=1 control_delegation=1
  submit_b="$(fn_body_match "$basic" '^def Handle[.]submit ')"
  subawait_b="$(fn_body_match "$basic" '^private def submitAwait ')"
  carriers_b="$(fn_body_match "$basic" '^def Carriers[.]metrics ')"
  hm_b="$(fn_body_match "$basic" '^def Handle[.]metrics ')"
  [ -n "$submit_b" ] && printf '%s\n' "$submit_b" | grep -q 'submitAwait' || delegations=0
  [ -n "$subawait_b" ] && printf '%s\n' "$subawait_b" | grep -qE 'h[.]spawn' || delegations=0
  [ -n "$carriers_b" ] && printf '%s\n' "$carriers_b" | grep -qE '[(]handle c[.]e[)][.]metrics' || delegations=0
  [ -n "$hm_b" ] && printf '%s\n' "$hm_b" | grep -qE 'h[.]e[.]lifecycleCounters' || delegations=0
  printf '%s\n' 'let child ← h.spawn .normal a' | grep -qE 'h[.]spawn' || control_delegation=0
  if printf '%s\n' 'let child ← other.spawn .normal a' | grep -qE 'h[.]spawn'; then
    control_delegation=0
  fi

  printf 'tlc4|source|pinnedRoutes=%s\n' "$pinned_routes"
  printf 'tlc4|source|placeOnUncounted=%s\n' "$place_uncounted"
  printf 'tlc4|source|noObserver=%s\n' "$no_observer"
  printf 'tlc4|source|delegations=%s\n' "$delegations"
  printf 'tlc4|source|controlPlaceOn=%s\n' "$control_place"
  printf 'tlc4|source|controlNoteSpawn=%s\n' "$control_note"
  printf 'tlc4|source|controlServePinned=%s\n' "$control_serve_pinned"
  printf 'tlc4|source|controlOrder=%s\n' "$control_order"
  printf 'tlc4|source|controlNoObserver=%s\n' "$control_no_observer"
  printf 'tlc4|source|controlDelegations=%s\n' "$control_delegation"
}

run_tlc5_source() {
  local exec_src="$repo_root/LeanIn/Sched/Executor.lean"
  local task_src="$repo_root/LeanIn/Task/Basic.lean"
  local hot_pat='lifecycle|Lifecycle|noteSpawn|noteFirstFire|noteSettle|taskLifecycle\?'
  local clock_pat='monoNanosNow|IO\.sleep'
  local hot_clean=1 c b fn fire_b else_line clk_total clk_after
  for fn in takeFor submitLocalRaw spawnLocalRaw pushInjectRaw pushItems tryPushPinnedRaw; do
    b="$(fn_body_exec "$fn")"
    [ -n "$b" ] || hot_clean=0
    c="$(printf '%s\n' "$b" | count_occ "$hot_pat")"
    [ "$c" -eq 0 ] || hot_clean=0
    c="$(printf '%s\n' "$b" | count_occ "$clock_pat")"
    [ "$c" -eq 0 ] || hot_clean=0
  done
  fire_b="$(fn_body_exec fireMetered)"
  [ -n "$fire_b" ] || hot_clean=0
  c="$(printf '%s\n' "$fire_b" | count_occ "$hot_pat")"
  [ "$c" -eq 0 ] || hot_clean=0
  clk_total="$(printf '%s\n' "$fire_b" | count_occ 'monoNanosNow')"
  else_line="$(printf '%s\n' "$fire_b" | grep -nE '^[[:space:]]*else fire i x' | head -1 | cut -d: -f1 || true)"
  clk_after=0
  if [ -n "$else_line" ]; then
    clk_after="$(printf '%s\n' "$fire_b" | tail -n +"$((else_line + 1))" | count_occ 'monoNanosNow')"
  fi
  if [ "$clk_total" -ne 2 ] || [ -z "$else_line" ] || [ "$clk_after" -ne 0 ]; then hot_clean=0; fi

  local note_atomic=1
  for fn in noteSpawn noteFirstFire noteSettle; do
    b="$(fn_body_tasklc "$fn")"
    [ -n "$b" ] || note_atomic=0
    c="$(printf '%s\n' "$b" | count_occ 'fetchAddRelaxed')"
    [ "$c" -eq 1 ] || note_atomic=0
    c="$(printf '%s\n' "$b" | count_occ 'Mutex|monoNanosNow|IO\.sleep|loadAcquire|storeRelease')"
    [ "$c" -eq 0 ] || note_atomic=0
  done
  local new_b read_b
  new_b="$(fn_body_tasklc new)"
  [ -n "$new_b" ] || note_atomic=0
  c="$(printf '%s\n' "$new_b" | count_occ 'AtomicUInt64\.new')"
  [ "$c" -eq 3 ] || note_atomic=0
  read_b="$(fn_body_tasklc read)"
  local read_atomic=1
  [ -n "$read_b" ] || read_atomic=0
  c="$(printf '%s\n' "$read_b" | count_occ 'loadAcquire')"
  [ "$c" -eq 3 ] || read_atomic=0
  c="$(printf '%s\n' "$read_b" | count_occ 'Mutex|monoNanosNow|IO\.sleep|fetchAddRelaxed|storeRelease')"
  [ "$c" -eq 0 ] || read_atomic=0
  local lc_b
  lc_b="$(fn_body_exec lifecycleCounters)"
  local read_clean=1
  [ -n "$lc_b" ] || read_clean=0
  c="$(printf '%s\n' "$lc_b" | count_occ 'Mutex|monoNanosNow|IO\.sleep|fetchAddRelaxed|noteSpawn|noteFirstFire|noteSettle')"
  [ "$c" -eq 0 ] || read_clean=0

  local with_b lc_q_b helpers_pure=1 control_helper=0
  with_b="$(fn_body_match "$task_src" '^def withLifecycle ')"
  lc_q_b="$(fn_body_match "$task_src" '^def lifecycle[?] ')"
  [ -n "$with_b" ] || helpers_pure=0
  [ -n "$lc_q_b" ] || helpers_pure=0
  if printf '%s\n' "$with_b" | grep -q 'Cancel.ofImpl'; then control_helper=1; fi
  if ! printf '%s\n' "$with_b" | grep -Eq '\|[[:space:]]*none[[:space:]]*=>[[:space:]]*c[[:space:]]*$'; then
    helpers_pure=0
  fi
  c="$(printf '%s\n' "$with_b" | count_occ 'Cancel\.ofImpl')"
  [ "$c" -eq 1 ] || helpers_pure=0
  c="$(printf '%s\n' "$with_b" | count_occ 'match lifecycle with')"
  [ "$c" -eq 1 ] || helpers_pure=0
  c="$(printf '%s\n' "$with_b$lc_q_b" | count_occ 'IO\.|Mutex|monoNanosNow|IO\.sleep|fetchAdd|storeRelease|loadAcquire')"
  [ "$c" -eq 0 ] || helpers_pure=0

  local control_fetch=0 control_clock=0 control_hot_regex=0 control_clock_regex=0
  b="$(fn_body_tasklc noteSpawn)"
  if printf '%s\n' "$b" | grep -q 'fetchAddRelaxed'; then control_fetch=1; fi
  if printf '%s\n' "$fire_b" | grep -q 'monoNanosNow'; then control_clock=1; fi
  if [ "$(printf '%s\n' 'x.noteSpawn y.lifecycle z.taskLifecycle?' | count_occ "$hot_pat")" -gt 0 ]; then
    control_hot_regex=1
  fi
  if [ "$(printf '%s\n' 'IO.monoNanosNow IO.sleep 1' | count_occ "$clock_pat")" -gt 0 ]; then
    control_clock_regex=1
  fi

  printf 'tlc5|source|hotPathsClean=%s\n' "$hot_clean"
  printf 'tlc5|source|noteAtomic=%s\n' "$note_atomic"
  printf 'tlc5|source|readAtomic=%s\n' "$read_atomic"
  printf 'tlc5|source|lifecycleReadClean=%s\n' "$read_clean"
  printf 'tlc5|source|helpersPure=%s\n' "$helpers_pure"
  printf 'tlc5|source|controlFetchAdd=%s\n' "$control_fetch"
  printf 'tlc5|source|controlClock=%s\n' "$control_clock"
  printf 'tlc5|source|controlHelper=%s\n' "$control_helper"
  printf 'tlc5|source|controlHotRegex=%s\n' "$control_hot_regex"
  printf 'tlc5|source|controlClockRegex=%s\n' "$control_clock_regex"
}

# --- TLC6 documentation and pin detector ——————————————————————————————————————————————————————————————

doc_needle() {
  local id="$1" rel="$2" literal="$3" v=0
  if grep -qF -- "$literal" "$repo_root/$rel"; then v=1; fi
  printf 'tlc6|doc|%s=%s\n' "$id" "$v" >>"$out"
}

run_tlc6() {
  : >"$out"
  doc_needle aggregate docs/interface.md \
    'The lifecycle counters are aggregate evidence, not span IDs or exact task durations.'
  doc_needle api docs/interface.md \
    '`Metrics.lifecycle : Option Sched.TaskLifecycleCounters`'
  doc_needle events docs/interface.md \
    '`spawn` counts each counted spawn handle admission or launch, `firstFire` counts first entry into a spawned task'"'"'s root step body, and `settle` counts the first-wins terminal settlement (`.completed` or `.cancelled`).'
  doc_needle snapshot docs/interface.md \
    'A lifecycle read is not a globally atomic snapshot: the three fields are independent acquire loads'
  doc_needle quiescent docs/interface.md \
    'On a quiescent executor `firstFire ≤ spawn` and `settle ≤ spawn` hold, and `settle` can exceed `firstFire` when a task is cancelled before first fire.'
  doc_needle noClock docs/interface.md \
    'No clock is read for lifecycle counters'
  doc_needle wrap docs/interface.md \
    'Lifecycle counters are native 64-bit counters that wrap modulo `2^64`'
  doc_needle root docs/interface.md \
    'Root computations run by `Runtime.run`/`runFresh`/`runWith`/`runOn`/`runCarriers` are not counted'
  doc_needle routes docs/interface.md \
    'Counted Phase 1 spawn routes are `Task.Async.spawn`, `Task.Async.spawnRoot`, `Runtime.Spawn.spawn`, `Runtime.Spawn.spawnCallerLaneOn`/`spawnCallerLane`, `Runtime.Spawn.spawnOn`, `Runtime.Handle.spawn`, `Runtime.spawnShared`, `Pinned.spawn`, `Pinned.start`/`startOn`, and `spawnGroupPinned`/`spawnGroupShared`; `Pinned.placeOn` bodies are intentionally uncounted'
  doc_needle noObserver docs/interface.md \
    'No observer type, hook callback registration or span ID is added'
  doc_needle phase2 docs/interface.md \
    'A general optional executor observer/hook seam is deferred to Phase 2'
  doc_needle plain docs/interface.md \
    'On a plain executor `Metrics.lifecycle` and `Executor.lifecycleCounters` are `none`; `Task.Cancel.withLifecycle` returns the token unchanged for `none`, and the plain spawn/settle paths add no lifecycle clock read, lock, atomic write or token copy, carrying only the optional lifecycle field and option checks.'
  doc_needle helpers docs/interface.md \
    '`Task.Cancel.withLifecycle` and `Task.Cancel.lifecycle?` are pure helpers'
  doc_needle guide docs/async-guide.md \
    '`TaskLifecycleCounters`'
  doc_needle guideUsage docs/async-guide.md \
    '`Executor.lifecycleCounters`'
  doc_needle design docs/design/13-runtime-contract.md \
    'Task-lifecycle counters are additive aggregate evidence on metered executors'
  doc_needle decisions docs/decisions.md \
    'aggregate task-lifecycle counters'
  doc_needle readme README.md \
    'tests/task-lifecycle-counters-contract.sh TLC1'
  doc_needle agents AGENTS.md \
    'tests/task-lifecycle-counters-contract.sh TLC1'

  local control=0
  if grep -qF -- 'No consistent counter snapshot' "$repo_root/docs/interface.md"; then control=1; fi
  printf 'tlc6|doc|control=%s\n' "$control" >>"$out"

  awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
    "$repo_root/docs/interface.md" >"$tmp/iface.table"
  local rows headings sha
  rows="$(grep -c '^| ' "$tmp/iface.table" || true)"
  headings="$(grep -c '^#### ' "$tmp/iface.table" || true)"
  sha="$(sha256sum "$tmp/iface.table" | awk '{print $1}')"
  printf 'tlc6|table|rows=%s|headings=%s|sha=%s\n' "$rows" "$headings" "$sha" >>"$out"
  awk -F'|' '
    /^\|/ {
      name=$2; cls=$3
      gsub(/^[ \t]+|[ \t]+$/, "", name); gsub(/`/, "", name)
      gsub(/^[ \t]+|[ \t]+$/, "", cls)
      if (name ~ /^LeanIn\./) print name "\t" cls
    }' "$tmp/iface.table" >"$tmp/iface.rows.tsv"
  local row_control=1
  awk -F'\t' '$1 == "LeanIn.Task.Cancel.new" && $2 == "task-op" { c++ } END { exit c == 1 ? 0 : 1 }' \
    "$tmp/iface.rows.tsv" || row_control=0
  awk -F'\t' '$1 == "LeanIn.Runtime.Spawn.spawnOn" && $2 == "task-op" { c++ } END { exit c == 1 ? 0 : 1 }' \
    "$tmp/iface.rows.tsv" || row_control=0
  printf 'tlc6|row|control=%s\n' "$row_control" >>"$out"

  local await_pins=1 pinfile
  for pinfile in chosen-worker-placement-contract.sh rehomed-serve-contract.sh \
    compiled-item-guard-contract.sh direct-machine-fast-path-contract.sh machine-direct-connection-contract.sh; do
    grep -Eq "(^|[^0-9])${rows}([^0-9]|$)" "$repo_root/tests/$pinfile" || await_pins=0
  done
  for pinfile in compiled-item-guard-contract.sh direct-machine-fast-path-contract.sh \
    machine-direct-connection-contract.sh; do
    grep -Fq "$sha" "$repo_root/tests/$pinfile" || await_pins=0
  done
  printf 'tlc6|pin|awaitability=%s\n' "$await_pins" >>"$out"

  local scope_script="$repo_root/tests/lock-executor-hotpath-contract.sh"
  local lock_ok=1
  awk '/local -a protected_files=\(/{f=1;next} f && /\)/{exit} f {print}' "$scope_script" |
    tr -d '" ' >"$tmp/protected.files"
  awk '/local -a protected_hashes=\(/{f=1;next} f && /\)/{exit} f {print}' "$scope_script" |
    tr -d '" ' >"$tmp/protected.hashes"
  if [ "$(wc -l <"$tmp/protected.files")" -ne "$(wc -l <"$tmp/protected.hashes")" ] ||
    [ ! -s "$tmp/protected.files" ]; then
    setup_error "TLC6: could not read the lock-executor-hotpath protected file/hash arrays"
  fi
  local file expected digest ok
  paste -d' ' "$tmp/protected.files" "$tmp/protected.hashes" | while read -r file expected; do
    [ -n "$file" ] || continue
    if [ -f "$repo_root/$file" ]; then
      digest="$(sha256sum -- "$repo_root/$file" | cut -d' ' -f1)"
      if [ "$digest" = "$expected" ]; then ok=1; else ok=0; fi
    else
      ok=0
    fi
    printf '%s:%s\n' "$ok" "$file" >>"$tmp/lockhash.rows"
  done
  while IFS= read -r line; do
    ok="${line%%:*}"
    file="${line#*:}"
    printf 'tlc6|lockhash|path=%s|ok=%s\n' "$file" "$ok" >>"$out"
    [ "$ok" = "1" ] || lock_ok=0
  done <"$tmp/lockhash.rows"
  printf 'tlc6|pin|lockHotpath=%s\n' "$lock_ok" >>"$out"

  local dogfood=1 st
  timeout 180 bash "$repo_root/tests/dogfood-census-contract.sh" DC1 \
    >"$tmp/dogfood.log" 2>&1
  st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "TLC6: the dogfood census scan did not finish within 180s"
  fi
  if [ "$st" -ne 0 ]; then dogfood=0; fi
  printf 'tlc6|pin|dogfood=%s\n' "$dogfood" >>"$out"
  if [ "$dogfood" = "0" ]; then
    printf 'tlc6|dogfood|status=%s|tail=%s\n' "$st" "$(tail -n 3 "$tmp/dogfood.log" | tr '\n' ' ' | sed 's/|/\\|/g')" >>"$out"
  fi

  local failures=()
  local id
  for id in aggregate api events snapshot quiescent noClock wrap root routes noObserver phase2 plain helpers \
    guide guideUsage design decisions readme agents; do
    if ! grep -Fq "tlc6|doc|${id}=1" "$out"; then
      failures+=("missing doc needle: $id")
    fi
  done
  select_line '^tlc6\|doc\|control=' "the TLC6 doc detector control"
  control_one "$ROW" "TLC6 doc detector" control
  select_line '^tlc6\|row\|control=' "the TLC6 row detector control"
  control_one "$ROW" "TLC6 row detector" control
  select_line '^tlc6\|table\|' "the TLC6 awaitability table measurement"
  local table_row="$ROW"
  nat_field "$table_row" "TLC6 awaitability table" rows
  local tbl_rows="$NVAL"
  nat_field "$table_row" "TLC6 awaitability table" headings
  local tbl_headings="$NVAL"
  field_exact "$table_row" sha
  if [ $? -ne 0 ] || ! printf '%s' "$FVAL" | grep -Eq '^[0-9a-f]{64}$'; then
    setup_error "TLC6: awaitability table sha is malformed" "record: $table_row"
  fi
  if [ "$tbl_headings" -ne 10 ]; then
    failures+=("awaitability class headings are $tbl_headings, expected 10 (rows=$tbl_rows sha=$FVAL)")
  fi
  select_line '^tlc6\|pin\|awaitability=' "the TLC6 awaitability pin record"
  if [ "$ROW" != "tlc6|pin|awaitability=1" ]; then
    failures+=("awaitability row-count/hash pins disagree with measured rows=$tbl_rows sha=$FVAL")
  fi
  select_line '^tlc6\|pin\|lockHotpath=' "the TLC6 lock hotpath pin record"
  if [ "$ROW" != "tlc6|pin|lockHotpath=1" ]; then
    local bad
    bad="$(grep -F '|ok=0' "$out" | tr '\n' ' ')"
    failures+=("lock-executor-hotpath protected hashes disagree with measured files: $bad")
  fi
  select_line '^tlc6\|pin\|dogfood=' "the TLC6 dogfood census pin record"
  if [ "$ROW" != "tlc6|pin|dogfood=1" ]; then
    local dtail
    dtail="$(grep '^tlc6|dogfood|' "$out" | head -1)"
    failures+=("dogfood census DC1 does not match its pinned totals: $dtail")
  fi
  if [ "${#failures[@]}" -gt 0 ]; then
    assertion_failed "static documentation and pin check failed" "${failures[@]}"
  fi
}

# --- scenario assertions ———————————————————————————————————————————————————————————————————————————————

check_tlc1() {
  validate_records '^tlc1\|'
  check_counters tlc1 initial executor some 0 0 0
  check_counters tlc1 initial handle some 0 0 0
  select_row '^tlc1\|metrics\|' phase=initial source=handle
  local init_h="$ROW"
  check_eq "$init_h" "TLC1 initial handle metrics" carriers some
  check_eq "$init_h" "TLC1 initial handle metrics" len 1
  check_nat "$init_h" "TLC1 initial handle metrics" tid
  check_eq "$init_h" "TLC1 initial handle metrics" fired 0
  check_eq "$init_h" "TLC1 initial handle metrics" busyNanos 0
  check_eq "$init_h" "TLC1 initial handle metrics" lifecycle some:0:0:0
  select_row '^tlc1\|metrics\|' phase=initial source=executor
  local init_e="$ROW"
  check_eq "$init_e" "TLC1 initial executor metrics" carriers some
  check_eq "$init_e" "TLC1 initial executor metrics" len 1
  check_nat "$init_e" "TLC1 initial executor metrics" tid
  check_eq "$init_e" "TLC1 initial executor metrics" fired 0
  check_eq "$init_e" "TLC1 initial executor metrics" busyNanos 0

  check_counters tlc1 mid executor some 1 1 0
  check_counters tlc1 mid handle some 1 1 0
  select_row '^tlc1\|metrics\|' phase=mid source=handle
  check_eq "$ROW" "TLC1 mid handle metrics" lifecycle some:1:1:0

  check_counters tlc1 postChild executor some 1 1 1
  check_counters tlc1 postChild handle some 1 1 1
  select_row '^tlc1\|metrics\|' phase=postChild source=handle
  local post_h="$ROW"
  check_eq "$post_h" "TLC1 postChild handle metrics" lifecycle some:1:1:1
  check_eq "$post_h" "TLC1 postChild handle metrics" carriers some
  check_eq "$post_h" "TLC1 postChild handle metrics" len 1
  check_nat "$post_h" "TLC1 postChild handle metrics" tid fired busyNanos
  nat_field "$post_h" "TLC1 postChild handle metrics" fired
  [ "$NVAL" -gt 0 ] ||
    assertion_failed "TLC1 postChild handle metrics: fired is $NVAL, expected > 0" "record: $post_h"
  select_row '^tlc1\|metrics\|' phase=postChild source=executor
  local post_e="$ROW"
  check_eq "$post_e" "TLC1 postChild executor metrics" carriers some
  check_eq "$post_e" "TLC1 postChild executor metrics" len 1
  check_nat "$post_e" "TLC1 postChild executor metrics" tid fired busyNanos
  nat_field "$post_e" "TLC1 postChild executor metrics" fired
  [ "$NVAL" -gt 0 ] ||
    assertion_failed "TLC1 postChild executor metrics: fired is $NVAL, expected > 0" "record: $post_e"

  check_counters tlc1 after executor some 1 1 1
  check_counters tlc1 after handle some 1 1 1
  check_monotonic_counters tlc1 initial executor mid executor
  check_monotonic_counters tlc1 mid executor postChild executor
  check_monotonic_counters tlc1 postChild executor after executor
}

check_tlc2() {
  validate_records '^tlc2\|'
  check_counters tlc2 initial executor some 0 0 0
  check_counters tlc2 spawnRootMid executor some 1 1 0
  check_counters tlc2 afterSpawnRoot executor some 1 1 1
  check_counters tlc2 afterSpawnRoot handle some 1 1 1
  select_row '^tlc2\|value\|' phase=spawnRoot
  check_eq "$ROW" "TLC2 spawnRoot value" value 7
  check_counters tlc2 beforeCancel executor some 2 2 1
  check_counters tlc2 cleanupPending executor some 2 2 1
  check_counters tlc2 afterCancel executor some 2 2 2
  check_counters tlc2 afterCancel handle some 2 2 2
  select_row '^tlc2\|metrics\|' phase=afterCancel source=handle
  check_eq "$ROW" "TLC2 afterCancel handle metrics" lifecycle some:2:2:2
  select_row '^tlc2\|metrics\|' phase=afterSpawnRoot source=handle
  check_eq "$ROW" "TLC2 afterSpawnRoot handle metrics" lifecycle some:1:1:1
  select_row '^tlc2\|deferred\|' phase=cleanup
  local deferred_cleanup="$ROW"
  check_eq "$deferred_cleanup" "TLC2 deferred cleanup" registered true
  check_eq "$deferred_cleanup" "TLC2 deferred cleanup" begun true
  select_row '^tlc2\|deferred\|' phase=reserveCompleted
  local deferred_reserve="$ROW"
  check_eq "$deferred_reserve" "TLC2 deferred reserveCompleted" won true
  check_eq "$deferred_reserve" "TLC2 deferred reserveCompleted" afterFailure false
  check_eq "$deferred_reserve" "TLC2 deferred reserveCompleted" deferredFailure false
  select_row '^tlc2\|deferred\|' phase=complete
  check_eq "$ROW" "TLC2 deferred complete" present true
  check_counters tlc2 deferredStarted executor some 3 3 2
  check_counters tlc2 deferredPrepared executor some 3 3 2
  check_counters tlc2 deferredBodyDone executor some 3 3 2
  check_counters tlc2 deferredSettled executor some 3 3 3
  check_counters tlc2 deferredSettled handle some 3 3 3
  select_row '^tlc2\|metrics\|' phase=deferredSettled source=handle
  check_eq "$ROW" "TLC2 deferredSettled handle metrics" lifecycle some:3:3:3
  check_counters tlc2 after executor some 3 3 3
  check_monotonic_counters tlc2 initial executor spawnRootMid executor
  check_monotonic_counters tlc2 spawnRootMid executor afterSpawnRoot executor
  check_monotonic_counters tlc2 afterSpawnRoot executor beforeCancel executor
  check_monotonic_counters tlc2 beforeCancel executor cleanupPending executor
  check_monotonic_counters tlc2 cleanupPending executor afterCancel executor
  check_monotonic_counters tlc2 afterCancel executor deferredStarted executor
  check_monotonic_counters tlc2 deferredStarted executor deferredPrepared executor
  check_monotonic_counters tlc2 deferredPrepared executor deferredBodyDone executor
  check_monotonic_counters tlc2 deferredBodyDone executor deferredSettled executor
  check_monotonic_counters tlc2 deferredSettled executor after executor
}

check_tlc3() {
  validate_records '^tlc3\|'
  check_counters tlc3 initial executor some 0 0 0
  check_counters tlc3 afterCancel executor some 1 0 1
  check_counters tlc3 afterCancel handle some 1 0 1
  check_counters tlc3 afterDrain executor some 1 0 1
  select_row '^tlc3\|body\|' phase=child1
  check_eq "$ROW" "TLC3 child1 body" ran false
  check_counters tlc3 afterSecond executor some 2 1 2
  select_row '^tlc3\|value\|' phase=child2
  check_eq "$ROW" "TLC3 child2 value" value 7
  check_counters tlc3 afterPostCancel executor some 2 1 2
  check_counters tlc3 afterDuplicateComplete executor some 2 1 2
  check_counters tlc3 after executor some 2 1 2
  check_monotonic_counters tlc3 initial executor afterCancel executor
  check_monotonic_counters tlc3 afterCancel executor afterDrain executor
  check_monotonic_counters tlc3 afterDrain executor afterSecond executor
  check_monotonic_counters tlc3 afterSecond executor afterPostCancel executor
  check_monotonic_counters tlc3 afterPostCancel executor afterDuplicateComplete executor
  check_monotonic_counters tlc3 afterDuplicateComplete executor after executor
}

check_tlc4() {
  validate_records '^tlc4\|'
  check_counters tlc4 initial executor some 0 0 0
  check_counters tlc4 handleSpawn executor some 1 1 1
  select_row '^tlc4\|route\|' name=handleSpawn
  check_eq "$ROW" "TLC4 handleSpawn result" result 1
  check_counters tlc4 spawnShared executor some 2 2 2
  select_row '^tlc4\|route\|' name=spawnShared
  check_eq "$ROW" "TLC4 spawnShared result" result 2
  check_counters tlc4 spawn executor some 3 3 3
  select_row '^tlc4\|route\|' name=spawn
  check_eq "$ROW" "TLC4 spawn result" result 3
  check_counters tlc4 spawnOn executor some 4 4 4
  select_row '^tlc4\|route\|' name=spawnOn
  check_eq "$ROW" "TLC4 spawnOn result" result 4
  check_counters tlc4 spawnCallerLaneOn executor some 5 5 5
  select_row '^tlc4\|route\|' name=spawnCallerLaneOn
  check_eq "$ROW" "TLC4 spawnCallerLaneOn result" result 5
  check_counters tlc4 spawnCallerLane executor some 6 6 6
  select_row '^tlc4\|route\|' name=spawnCallerLane
  check_eq "$ROW" "TLC4 spawnCallerLane result" result 6
  check_counters tlc4 pinnedStart executor some 7 7 7
  select_row '^tlc4\|route\|' name=pinnedStart
  check_eq "$ROW" "TLC4 pinnedStart result" result completed
  check_counters tlc4 acceptedAfter executor some 7 7 7

  check_counters tlc4 refusalInitial executor some 0 0 0
  check_counters tlc4 refusalFinal executor some 0 0 0
  check_counters tlc4 refusalAfter executor some 0 0 0
  select_row '^tlc4\|refusal\|' route=spawnOnStopped
  check_eq "$ROW" "TLC4 spawnOnStopped" outcome error:stoppedLane
  select_row '^tlc4\|refusal\|' route=spawnOnInvalid
  check_eq "$ROW" "TLC4 spawnOnInvalid" outcome error:invalidWorker
  select_row '^tlc4\|refusal\|' route=pinnedStartStopped
  check_eq "$ROW" "TLC4 pinnedStartStopped" outcome error:stoppedLane
  select_row '^tlc4\|error\|' kind=handleSpawnStopped
  check_eq "$ROW" "TLC4 handleSpawnStopped" outcome refused
  select_row '^tlc4\|error\|' kind=spawnSharedStopped
  check_eq "$ROW" "TLC4 spawnSharedStopped" outcome refused
  select_row '^tlc4\|error\|' kind=spawnCallerLaneOnStopped
  check_eq "$ROW" "TLC4 spawnCallerLaneOnStopped" outcome refused
  select_row '^tlc4\|error\|' kind=spawnCallerLaneStopped
  check_eq "$ROW" "TLC4 spawnCallerLaneStopped" outcome refused

  local check
  for check in pinnedRoutes placeOnUncounted noObserver delegations; do
    select_line "^tlc4\\|source\\|$check=" "the TLC4 source record for $check"
    check_eq "$ROW" "TLC4 source $check" "$check" 1
  done
  for check in controlPlaceOn controlNoteSpawn controlServePinned controlOrder controlNoObserver \
    controlDelegations; do
    select_line "^tlc4\\|source\\|$check=" "the TLC4 source control for $check"
    control_one "$ROW" "TLC4 source control" "$check"
  done
}

check_tlc5() {
  validate_records '^tlc5\|'
  select_row '^tlc5\|exec\|' kind=plain
  local plain_row="$ROW"
  check_eq "$plain_row" "TLC5 plain exec" isMetered false
  check_eq "$plain_row" "TLC5 plain exec" result 7
  check_counters tlc5 plain executor none none none none
  check_counters tlc5 plain handle none none none none
  select_row '^tlc5\|metrics\|' phase=plain source=handle
  local plain_h="$ROW"
  check_eq "$plain_h" "TLC5 plain handle metrics" carriers none
  check_eq "$plain_h" "TLC5 plain handle metrics" len 0
  check_eq "$plain_h" "TLC5 plain handle metrics" lifecycle none
  select_row '^tlc5\|metrics\|' phase=plain source=executor
  local plain_e="$ROW"
  check_eq "$plain_e" "TLC5 plain executor metrics" carriers none
  check_eq "$plain_e" "TLC5 plain executor metrics" len 0
  check_no_key "$plain_e" "TLC5 plain executor metrics" lifecycle

  select_row '^tlc5\|exec\|' kind=metered
  local metered_row="$ROW"
  check_eq "$metered_row" "TLC5 metered exec" isMetered true
  check_eq "$metered_row" "TLC5 metered exec" result 7
  check_counters tlc5 metered executor some 1 1 1
  check_counters tlc5 metered handle some 1 1 1
  select_row '^tlc5\|metrics\|' phase=metered source=handle
  local metered_h="$ROW"
  check_eq "$metered_h" "TLC5 metered handle metrics" carriers some
  check_eq "$metered_h" "TLC5 metered handle metrics" len 1
  check_eq "$metered_h" "TLC5 metered handle metrics" lifecycle some:1:1:1
  check_nat "$metered_h" "TLC5 metered handle metrics" tid fired busyNanos
  select_row '^tlc5\|metrics\|' phase=metered source=executor
  local metered_e="$ROW"
  check_eq "$metered_e" "TLC5 metered executor metrics" carriers some
  check_eq "$metered_e" "TLC5 metered executor metrics" len 1
  check_nat "$metered_e" "TLC5 metered executor metrics" tid fired busyNanos

  check_counters tlc5 unboundBefore executor some 0 0 0
  check_counters tlc5 unboundAfter executor some 0 0 0
  select_line '^tlc5\|unbound\|' "the TLC5 unbound record"
  check_eq "$ROW" "TLC5 unbound spawn" fired true

  local check
  for check in hotPathsClean noteAtomic readAtomic lifecycleReadClean helpersPure; do
    select_line "^tlc5\\|source\\|$check=" "the TLC5 source record for $check"
    check_eq "$ROW" "TLC5 source $check" "$check" 1
  done
  for check in controlFetchAdd controlClock controlHelper controlHotRegex controlClockRegex; do
    select_line "^tlc5\\|source\\|$check=" "the TLC5 source control for $check"
    control_one "$ROW" "TLC5 source control" "$check"
  done
}

if [ "$scenario" = "TLC6" ]; then
  out="$tmp/records.out"
  run_tlc6
  printf 'task-lifecycle-counters-contract|%s|ok\n' "$scenario"
  exit 0
fi

build_driver
run_caller

out="$tmp/records.out"
cp "$tmp/caller.out" "$out" || setup_error "$scenario: caller output is absent"

case "$scenario" in
  TLC1) check_tlc1 ;;
  TLC2) check_tlc2 ;;
  TLC3) check_tlc3 ;;
  TLC4)
    run_tlc4_source >>"$out"
    check_tlc4
    ;;
  TLC5)
    run_tlc5_source >>"$out"
    check_tlc5
    ;;
esac

printf 'task-lifecycle-counters-contract|%s|ok\n' "$scenario"

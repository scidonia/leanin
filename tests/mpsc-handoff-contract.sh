#!/usr/bin/env bash
#
# MPSC handoff contract. See tests/mpsc-handoff-contract.md.
#
# MH1 drives the post-I1 public Mpsc data surface: multi-producer per-producer FIFO, bounded batches,
# in-flight accounting, full refusal, and empty observation.
# MH5 drives public Mpsc data ownership with a temporary native probe payload class: MT marking, retained
# reference, refusal hand-back, take move, destroy tombstone, in-flight survival, and shell finalizer.
#
# Every temporary caller, probe source/object and log lives under `mktemp -d`; no tracked file is written
# outside this fixture and its Markdown page. Exit 0: selected scenario's relations hold; exit 1: the selected
# scenario's own Then failed; exit 2: a setup failure before the Then (build/compile/link/run/watchdog,
# absent/repeated/malformed record, or a failed staged premise/positive control); exit 3: base absence
# observation on a tree whose Mpsc candidate sources are absent (separate absence-evidence and
# detector-validity-control records).
#
# Usage, from the repository root:
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH1
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH5
#   nix develop -c bash tests/mpsc-handoff-contract.sh base

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'mh: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_MPSC_HANDOFF_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_MPSC_HANDOFF_BUILD_WATCHDOG:-1800}"
readonly base_commit="${MH_BASE_COMMIT:-$(git rev-parse HEAD 2>/dev/null || printf 'unspecified')}"

setup_error() {
  printf 'mpsc-handoff-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'mpsc-handoff-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
MH1 | MH5 | base) ;;
*)
  printf 'mh: setup error: usage: %s MH1|MH5|base\n' "$0" >&2
  exit 2
  ;;
esac

bounded_build() {
  timeout "$build_watchdog" "$@"
}

field() {
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

require_fields_from() {
  local rec="$1" prefix="$2" expected="$3" fields
  fields="$(printf '%s' "${rec#"$prefix"}" | tr '|' '\n' | cut -d= -f1 | paste -sd' ' -)"
  [ "$fields" = "$expected" ] ||
    setup_error "$scenario record fields are [$fields], not the staged order" "expected: [$expected]" "record: [$rec]"
}

require_mh_fields() {
  require_fields_from "$1" "mh|" "$2"
}

require_numeric_fields_except() {
  local rec="$1"; shift
  local tok key val e skip
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    key="${tok%%=*}"
    val="${tok#*=}"
    [ -n "$val" ] || setup_error "$scenario record field '$key' is empty" "record: [$rec]"
    skip=0
    for e in "$@"; do
      if [ "$key" = "$e" ]; then skip=1; break; fi
    done
    if [ "$skip" -eq 0 ]; then
      is_nat "$val" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
    fi
  done < <(printf '%s\n' "${rec#mh|}" | tr '|' '\n')
}

require_value() {
  local rec="$1" key="$2" v allowed
  shift 2
  v="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  for allowed in "$@"; do
    [ "$v" = "$allowed" ] && return 0
  done
  setup_error "$scenario record field '$key' holds '$v', not one of: $*" "record: [$rec]"
}

require_one_of() {
  local rec="$1" key="$2" allowed="$3"
  # shellcheck disable=SC2086
  require_value "$rec" "$key" $allowed
}

premise_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] ||
    setup_error "$scenario staged premise $key=$got, expected $want" "record: [$rec]"
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] ||
    assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

assert_eq_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right")" || setup_error "$scenario record has no single nonempty $right field" "record: [$rec]"
  [ "$l" = "$r" ] ||
    assertion_failed "$what: $left=$l differs from $right=$r" "record: [$rec]"
}

# assert_add <record> <afterKey> <beforeKey> <delta> <what>
assert_add() {
  local rec="$1" afterKey="$2" beforeKey="$3" delta="$4" what="$5" before after
  before="$(field "$rec" "$beforeKey")" || setup_error "$scenario record has no single nonempty $beforeKey field" "record: [$rec]"
  after="$(field "$rec" "$afterKey")" || setup_error "$scenario record has no single nonempty $afterKey field" "record: [$rec]"
  is_nat "$before" || setup_error "$scenario record field '$beforeKey' is not decimal" "record: [$rec]"
  is_nat "$after" || setup_error "$scenario record field '$afterKey' is not decimal" "record: [$rec]"
  [ $((10#$after)) -eq $((10#$before + delta)) ] ||
    assertion_failed "$what: $afterKey=$after, expected $beforeKey=$before + $delta" "record: [$rec]"
}

premise_add() {
  local rec="$1" afterKey="$2" beforeKey="$3" delta="$4" what="$5" before after
  before="$(field "$rec" "$beforeKey")" || setup_error "$scenario record has no single nonempty $beforeKey field" "record: [$rec]"
  after="$(field "$rec" "$afterKey")" || setup_error "$scenario record has no single nonempty $afterKey field" "record: [$rec]"
  is_nat "$before" || setup_error "$scenario record field '$beforeKey' is not decimal" "record: [$rec]"
  is_nat "$after" || setup_error "$scenario record field '$afterKey' is not decimal" "record: [$rec]"
  [ $((10#$after)) -eq $((10#$before + delta)) ] ||
    setup_error "$what: $afterKey=$after, expected $beforeKey=$before + $delta" "record: [$rec]"
}

# seq_is <record> <key> <expected sequence as space separated members, or empty for none>
seq_is() {
  local rec="$1" key="$2" expected="$3" raw token i
  raw="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  if [ "$raw" = "none" ]; then
    [ -z "$expected" ] || assertion_failed "$key is none, expected [$expected]" "record: [$rec]"
    return 0
  fi
  local -a got=()
  IFS=',' read -r -a got <<< "$raw"
  for token in "${got[@]}"; do
    is_nat "$token" || setup_error "$key has non-decimal member '$token'" "record: [$rec]"
  done
  local -a want=()
  if [ -n "$expected" ]; then read -r -a want <<< "$expected"; fi
  [ "${#got[@]}" -eq "${#want[@]}" ] ||
    assertion_failed "$key has ${#got[@]} member(s) [$raw], expected ${#want[@]} member(s) [$expected]" "record: [$rec]"
  for ((i = 0; i < ${#got[@]}; i++)); do
    [ "${got[$i]}" = "${want[$i]}" ] ||
      assertion_failed "$key position $i is ${got[$i]}, expected ${want[$i]}" "record: [$rec]"
  done
}

# assert_seq_eq_fields <record> <leftKey> <rightKey> <what>: positional equality of two sequence fields.
assert_seq_eq_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r token i
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right")" || setup_error "$scenario record has no single nonempty $right field" "record: [$rec]"
  if [ "$l" = "none" ] || [ "$r" = "none" ]; then
    [ "$l" = "$r" ] || assertion_failed "$what: $left=$l differs from $right=$r" "record: [$rec]"
    return 0
  fi
  local -a la=() ra=()
  IFS=',' read -r -a la <<< "$l"
  IFS=',' read -r -a ra <<< "$r"
  for token in "${la[@]}"; do is_nat "$token" || setup_error "$left has non-decimal member '$token'" "record: [$rec]"; done
  for token in "${ra[@]}"; do is_nat "$token" || setup_error "$right has non-decimal member '$token'" "record: [$rec]"; done
  [ "${#la[@]}" -eq "${#ra[@]}" ] ||
    assertion_failed "$what: $left has ${#la[@]} member(s) [$l], $right has ${#ra[@]} [$r]" "record: [$rec]"
  for ((i = 0; i < ${#la[@]}; i++)); do
    [ $((10#${la[$i]})) -eq $((10#${ra[$i]})) ] ||
      assertion_failed "$what: $left position $i is ${la[$i]}, $right is ${ra[$i]}" "record: [$rec]"
  done
}

check_fields() {
  local rec="$1" mode="$2"; shift 2
  local pair k v
  for pair in "$@"; do
    k="${pair%%=*}"
    v="${pair#*=}"
    if [ "$mode" = premise ]; then
      premise_field "$rec" "$k" "$v"
    else
      assert_field "$rec" "$k" "$v"
    fi
  done
}

tmp="$(mktemp -d)" || {
  printf 'mh: setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
trap 'if [ -n "$caller_pid" ] && kill -0 "$caller_pid" 2>/dev/null; then kill "$caller_pid" 2>/dev/null || true; wait "$caller_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

library_built=""
candidate_present=""
if [ -f "$repo_root/LeanIn/Runtime/LaneHandoff/Mpsc.lean" ] &&
   [ -f "$repo_root/c/lane_handoff_mpsc.c" ]; then
  candidate_present=1
fi

build_library() {
  [ -n "$library_built" ] && return 0
  local targets=(LeanIn:static netuv pinned_cell lane_handoff_common)
  if [ -n "$candidate_present" ]; then
    targets+=(lane_handoff_mpsc)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/library-build.log" 2>&1 ||
    setup_error "the library's static artifact, socket shim, pinned cell, or lane-handoff archive did not build" \
      "$(tail -n 40 "$tmp/library-build.log")"
  library_built=1
}

count_matches() {
  { grep -rF -- "$1" LeanIn c 2>/dev/null || true; } | wc -l | tr -d ' '
}

count_in_file() {
  { grep -F -- "$1" "$2" 2>/dev/null || true; } | wc -l | tr -d ' '
}

compile_detector() {
  # <source.lean> <output.c> <log>
  bounded_build lake env lean --stdin -c "$2" <"$1" >"$3" 2>&1
}

run_base_observation() {
  build_library

  # --- role 1: absence evidence (compile detector + file detector + grep + lakefile) ---
  cat >"$tmp/absence.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl
LEAN
  local absence_rc=0
  if compile_detector "$tmp/absence.lean" "$tmp/absence.c" "$tmp/absence.log"; then
    absence_rc=0
  else
    absence_rc=$?
  fi
  [ "$absence_rc" -ne 124 ] ||
    setup_error "the absence compile detector did not finish before the build watchdog"
  [ "$absence_rc" -ne 0 ] ||
    setup_error "the compile detector accepted import LeanIn.Runtime.LaneHandoff.Mpsc; the base absence observation cannot be made"
  [ -s "$tmp/absence.log" ] ||
    setup_error "the absence compile detector refused the modules but produced no diagnostic"

  local mpsc_present=0 mpsc_control_present=0 mpsc_native_present=0
  [ -f LeanIn/Runtime/LaneHandoff/Mpsc.lean ] && mpsc_present=1
  [ -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] && mpsc_control_present=1
  [ -f c/lane_handoff_mpsc.c ] && mpsc_native_present=1
  local lane_handoff_mpsc_matches mpsc_control_matches np_lane_mpsc_matches mpsc_lake_target_matches
  lane_handoff_mpsc_matches="$(count_matches 'LaneHandoff.Mpsc')"
  mpsc_control_matches="$(count_matches 'MpscControl')"
  np_lane_mpsc_matches="$(count_matches 'np_lane_mpsc_')"
  mpsc_lake_target_matches="$(count_in_file 'lane_handoff_mpsc' lakefile.lean)"

  [ "$mpsc_present" -eq 0 ] || setup_error "LeanIn/Runtime/LaneHandoff/Mpsc.lean is present, so the base absence evidence is inconsistent"
  [ "$mpsc_control_present" -eq 0 ] || setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so the base absence evidence is inconsistent"
  [ "$mpsc_native_present" -eq 0 ] || setup_error "c/lane_handoff_mpsc.c is present, so the base absence evidence is inconsistent"
  [ "$lane_handoff_mpsc_matches" -eq 0 ] || setup_error "the absence file detector found LaneHandoff.Mpsc occurrences ($lane_handoff_mpsc_matches)"
  [ "$mpsc_control_matches" -eq 0 ] || setup_error "the absence file detector found MpscControl occurrences ($mpsc_control_matches)"
  [ "$np_lane_mpsc_matches" -eq 0 ] || setup_error "the absence file detector found np_lane_mpsc_ occurrences ($np_lane_mpsc_matches)"
  [ "$mpsc_lake_target_matches" -eq 0 ] || setup_error "lakefile.lean has a lane_handoff_mpsc target at base ($mpsc_lake_target_matches)"

  # --- role 2: detector-validity control, same compile and file/grep detectors ---
  cat >"$tmp/control.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Core
import LeanIn.Runtime.PinnedCell
import LeanIn.Runtime.Net
LEAN
  local control_rc=0
  if compile_detector "$tmp/control.lean" "$tmp/control.c" "$tmp/control.log"; then
    control_rc=0
  else
    control_rc=$?
  fi
  [ "$control_rc" -ne 124 ] ||
    setup_error "the detector-validity compile control did not finish before the build watchdog"
  [ "$control_rc" -eq 0 ] ||
    setup_error "the compile detector did not accept import LeanIn.Runtime.LaneHandoff.Core, PinnedCell and Net" \
      "$(tail -n 30 "$tmp/control.log")"
  [ -s "$tmp/control.c" ] ||
    setup_error "the detector-validity compile control produced no C output"

  local core_present=0 common_present=0 pinned_present=0
  [ -f LeanIn/Runtime/LaneHandoff/Core.lean ] && core_present=1
  [ -f c/lane_handoff_common.c ] && common_present=1
  [ -f LeanIn/Runtime/PinnedCell.lean ] && pinned_present=1
  local wake_target_matches np_lane_slot_matches pinned_cell_matches np_pinned_cell_matches common_lake_target_matches
  wake_target_matches="$(count_matches 'WakeTarget')"
  np_lane_slot_matches="$(count_matches 'np_lane_slot_')"
  pinned_cell_matches="$(count_matches 'PinnedCell')"
  np_pinned_cell_matches="$(count_matches 'np_pinned_cell_')"
  common_lake_target_matches="$(count_in_file 'lane_handoff_common' lakefile.lean)"

  [ "$core_present" -eq 1 ] || setup_error "LeanIn/Runtime/LaneHandoff/Core.lean is absent at base"
  [ "$common_present" -eq 1 ] || setup_error "c/lane_handoff_common.c is absent at base"
  [ "$pinned_present" -eq 1 ] || setup_error "LeanIn/Runtime/PinnedCell.lean is absent at base"
  [ "$wake_target_matches" -gt 0 ] || setup_error "the file detector found no WakeTarget occurrence at base"
  [ "$np_lane_slot_matches" -gt 0 ] || setup_error "the file detector found no np_lane_slot_ occurrence at base"
  [ "$pinned_cell_matches" -gt 0 ] || setup_error "the file detector found no PinnedCell occurrence at base"
  [ "$np_pinned_cell_matches" -gt 0 ] || setup_error "the file detector found no np_pinned_cell_ occurrence at base"
  [ "$common_lake_target_matches" -gt 0 ] || setup_error "lakefile.lean has no lane_handoff_common target at base"

  # --- equivalent exposure check under another name ---
  local parked_home_matches ticket_matches channel_matches owner_wake_matches
  parked_home_matches="$(count_matches 'ParkedLane.Home')"
  ticket_matches="$(count_matches 'Ticket')"
  channel_matches="$(count_matches 'Task.Sync.Channel')"
  owner_wake_matches="$(count_matches 'ownerWake?')"

  [ "$parked_home_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ParkedLane.Home surface at base"
  [ "$ticket_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no Ticket surface at base"
  [ "$channel_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no Task.Sync.Channel surface at base"
  [ "$owner_wake_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ownerWake? surface at base"

  printf 'mh|role=absence-evidence|baseCommit=%s|compileRefused=1|mpscSourcePresent=%s|mpscControlSourcePresent=%s|mpscNativeSourcePresent=%s|laneHandoffMpscMatches=%s|mpscControlMatches=%s|npLaneMpscMatches=%s|mpscLakeTargetMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_present" "$mpsc_control_present" "$mpsc_native_present" \
    "$lane_handoff_mpsc_matches" "$mpsc_control_matches" "$np_lane_mpsc_matches" "$mpsc_lake_target_matches"
  printf 'mh|role=detector-validity-control|baseCommit=%s|compileAccepted=1|coreSourcePresent=%s|commonNativeSourcePresent=%s|pinnedCellSourcePresent=%s|wakeTargetMatches=%s|npLaneSlotMatches=%s|pinnedCellMatches=%s|npPinnedCellMatches=%s|commonLakeTargetMatches=%s|done=1\n' \
    "$base_commit" "$core_present" "$common_present" "$pinned_present" \
    "$wake_target_matches" "$np_lane_slot_matches" "$pinned_cell_matches" "$np_pinned_cell_matches" "$common_lake_target_matches"
  printf 'mh|role=equivalent-exposure-check|baseCommit=%s|parkedLaneHomeMatches=%s|ticketMatches=%s|taskSyncChannelMatches=%s|pinnedCellMatches=%s|wakeTargetMatches=%s|ownerWakeMatches=%s|laneHandoffMpscMatches=%s|mpscControlMatches=%s|npLaneMpscMatches=%s|done=1\n' \
    "$base_commit" "$parked_home_matches" "$ticket_matches" "$channel_matches" \
    "$pinned_cell_matches" "$wake_target_matches" "$owner_wake_matches" \
    "$lane_handoff_mpsc_matches" "$mpsc_control_matches" "$np_lane_mpsc_matches"
}

if [ -z "$candidate_present" ]; then
  run_base_observation
  exit 3
fi

if [ "$scenario" = base ]; then
  setup_error "base absence observation requested, but LeanIn/Runtime/LaneHandoff/Mpsc.lean and c/lane_handoff_mpsc.c are present"
fi

probe_lean_decls() {
  cat <<'LEAN'
opaque Probe : Type

@[extern "mh_probe_new"] opaque probeNew (tag : UInt64) : IO Probe
@[extern "mh_probe_tag"] opaque probeTag (p : @& Probe) : BaseIO UInt64
@[extern "mh_probe_mt"] opaque probeMt (p : @& Probe) : BaseIO UInt64
@[extern "mh_probe_rc"] opaque probeRc (p : @& Probe) : BaseIO UInt64
@[extern "mh_probe_finalized"] opaque probeFinalized : BaseIO UInt64
@[extern "mh_probe_reset"] opaque probeReset : BaseIO Unit
LEAN
}

probe_built=""
probe_source() {
  cat >"$tmp/MpscHandoffProbe.c" <<'PROBE'
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct { uint64_t tag; } mh_probe_t;

static _Atomic(uint64_t) g_mh_probe_finalizers;
static lean_external_class *g_mh_probe_class;
static pthread_once_t g_mh_probe_once = PTHREAD_ONCE_INIT;

static void mh_probe_finalize(void *data) {
  atomic_fetch_add_explicit(&g_mh_probe_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void mh_probe_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_mh_probe_class(void) {
  g_mh_probe_class = lean_register_external_class(mh_probe_finalize, mh_probe_foreach);
}

LEAN_EXPORT lean_object *mh_probe_new(uint64_t tag) {
  pthread_once(&g_mh_probe_once, init_mh_probe_class);
  mh_probe_t *payload = (mh_probe_t *)malloc(sizeof(mh_probe_t));
  if (payload == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "mpsc-handoff-contract: the probe payload could not be allocated")));
  payload->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_mh_probe_class, payload));
}

LEAN_EXPORT uint64_t mh_probe_tag(b_lean_obj_arg payload) {
  return ((mh_probe_t *)lean_get_external_data(payload))->tag;
}

LEAN_EXPORT uint64_t mh_probe_mt(b_lean_obj_arg payload) {
  return lean_is_mt(payload) ? 1 : 0;
}

LEAN_EXPORT uint64_t mh_probe_rc(b_lean_obj_arg payload) {
  int rc = lean_internal_get_rc(payload);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

LEAN_EXPORT uint64_t mh_probe_finalized(void) {
  return atomic_load_explicit(&g_mh_probe_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *mh_probe_reset(void) {
  atomic_store_explicit(&g_mh_probe_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}
PROBE
}

build_probe() {
  [ -n "$probe_built" ] && return 0
  probe_source
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/mpscHandoffProbe.o" "$tmp/MpscHandoffProbe.c" \
    >"$tmp/probe-build.log" 2>&1 ||
    setup_error "the temporary native probe object did not compile" "$(tail -n 40 "$tmp/probe-build.log")"
  [ -s "$tmp/mpscHandoffProbe.o" ] || setup_error "the temporary native probe produced no object"
  probe_built=1
}

build_caller() {
  local module="$1" exe="$2" use_probe="$3" c
  c="$tmp/$module.c"
  build_library
  bounded_build lake env lean --stdin -c "$c" <"$tmp/$module.lean" >"$tmp/$module.lean.log" 2>&1 ||
    setup_error "the $module caller did not compile" "$(tail -n 40 "$tmp/$module.lean.log")"
  [ -s "$c" ] || setup_error "the $module caller produced no C output"
  if [ "$use_probe" = yes ]; then
    build_probe
    bounded_build lake env leanc -o "$exe" "$c" "$tmp/mpscHandoffProbe.o" \
      -L .lake/build/lib -lleanin_LeanIn -llane_handoff_mpsc -llane_handoff_common -lpinned_cell -lnetuv -luv \
      >"$tmp/$module.link.log" 2>&1 ||
      setup_error "the $module caller did not link" "$(tail -n 30 "$tmp/$module.link.log")"
  else
    bounded_build lake env leanc -o "$exe" "$c" \
      -L .lake/build/lib -lleanin_LeanIn -llane_handoff_mpsc -llane_handoff_common -lpinned_cell -lnetuv -luv \
      >"$tmp/$module.link.log" 2>&1 ||
      setup_error "the $module caller did not link" "$(tail -n 30 "$tmp/$module.link.log")"
  fi
  [ -x "$exe" ] || setup_error "the $module caller executable was not produced"
}

run_caller() {
  local exe="$1" sel="$2" log rc count total
  log="$tmp/$sel.log"
  : >"$log"
  timeout "$watchdog" "$exe" >"$log" 2>&1 &
  caller_pid=$!
  wait "$caller_pid"
  rc=$?
  caller_pid=""
  [ "$rc" -ne 124 ] || setup_error "$sel did not finish before the host watchdog" "log: $(tail -n 40 "$log")"
  [ "$rc" -eq 0 ] || setup_error "$sel exited $rc" "$(tail -n 40 "$log")"
  count="$(grep -c "^mh|scenario=$sel|" "$log" || true)"
  [ "$count" -eq 1 ] || setup_error "$sel produced no single record" "found $count record(s)" "log: $(tail -n 40 "$log")"
  total="$(grep -c '^mh|' "$log" || true)"
  [ "$total" -eq 1 ] || setup_error "$sel produced an extra mh record" "found $total mh record(s)" "log: $(tail -n 40 "$log")"
  grep "^mh|scenario=$sel|" "$log" | head -1
}

# =====================================================================================================
# MH1 — Multi-producer per-producer FIFO and ticketless hot path
# =====================================================================================================

mh1_source() {
  cat >"$tmp/MpscHandoffMH1.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

namespace MpscHandoffMH1

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def seqText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def batchText {α : Type} : BatchOutcome α → String
  | .batch _ => "batch"
  | .empty => "empty"
  | .closed => "closed"

private def acceptedOne (o : OfferOutcome) : Nat :=
  match o with
  | .accepted => 1
  | .full => 0
  | .closed => 0

private def takeBatch (q : @& Mpsc) (max : Nat) : IO (String × List Nat) := do
  match (← Mpsc.takeDataBatch (α := Nat) q max) with
  | .batch items => pure ("batch", items)
  | .empty => pure ("empty", [])
  | .closed => pure ("closed", [])

private def producerOf (v : Nat) : Nat := v / 1000

def runMH1 : IO UInt32 := do
  let q ← Mpsc.new 16 2
  let controlBefore ← Mpsc.controlCount q
  let rounds : List (Nat × Nat × Nat × Nat) :=
    [ (5, 1001, 2002, 3010)
    , (1, 1002, 2004, 3020)
    , (4, 1003, 2001, 3030)
    , (7, 1004, 2003, 3040) ]
  let mut submitted0 : List Nat := []
  let mut submitted1 : List Nat := []
  let mut submitted2 : List Nat := []
  let mut submitted3 : List Nat := []
  let mut acceptedCount : Nat := 0
  for (v0, v1, v2, v3) in rounds do
    let o0 : OfferOutcome ← Mpsc.tryOffer q v0
    submitted0 := submitted0 ++ [v0]
    acceptedCount := acceptedCount + acceptedOne o0
    let o1 : OfferOutcome ← Mpsc.tryOffer q v1
    submitted1 := submitted1 ++ [v1]
    acceptedCount := acceptedCount + acceptedOne o1
    let o2 : OfferOutcome ← Mpsc.tryOffer q v2
    submitted2 := submitted2 ++ [v2]
    acceptedCount := acceptedCount + acceptedOne o2
    let o3 : OfferOutcome ← Mpsc.tryOffer q v3
    submitted3 := submitted3 ++ [v3]
    acceptedCount := acceptedCount + acceptedOne o3

  let (batch1Outcome, batch1) ← takeBatch q 8
  let inFlightAfterBatch1 ← Mpsc.inFlight q
  let inFlightAfterSettle1 ← Mpsc.settleInFlight q 8
  let (batch2Outcome, batch2) ← takeBatch q 8
  let inFlightAfterBatch2 ← Mpsc.inFlight q
  let inFlightAfterSettle2 ← Mpsc.settleInFlight q 8
  let (emptyOutcome, _) ← takeBatch q 8
  let dataCountAfterDrain ← Mpsc.dataCount q
  let controlAfter ← Mpsc.controlCount q
  let controlCount := controlBefore + controlAfter

  let drainedAll := batch1 ++ batch2
  let drainedTotal := drainedAll.length
  let drained0 := drainedAll.filter (fun v => producerOf v == 0)
  let drained1 := drainedAll.filter (fun v => producerOf v == 1)
  let drained2 := drainedAll.filter (fun v => producerOf v == 2)
  let drained3 := drainedAll.filter (fun v => producerOf v == 3)
  let batchSizes := s!"{batch1.length},{batch2.length}"

  let q4 ← Mpsc.new 4 2
  let mut fillAcceptedCount : Nat := 0
  for v in [1, 2, 3, 4] do
    let o : OfferOutcome ← Mpsc.tryOffer q4 v
    fillAcceptedCount := fillAcceptedCount + acceptedOne o
  let fullOutcome ← Mpsc.tryOffer q4 5
  let dataCountAfterFullAttempt ← Mpsc.dataCount q4
  let (fillBatchOutcome, fillItems) ← takeBatch q4 8
  let fillBatchCount := fillItems.length
  let (emptyAfterFillOutcome, _) ← takeBatch q4 8

  say (s!"mh|scenario=MH1" ++
    s!"|submittedP0={seqText submitted0}|drainedP0={seqText drained0}" ++
    s!"|submittedP1={seqText submitted1}|drainedP1={seqText drained1}" ++
    s!"|submittedP2={seqText submitted2}|drainedP2={seqText drained2}" ++
    s!"|submittedP3={seqText submitted3}|drainedP3={seqText drained3}" ++
    s!"|acceptedCount={acceptedCount}|drainedTotal={drainedTotal}" ++
    s!"|dataCountAfterDrain={u dataCountAfterDrain}|controlCount={u controlCount}" ++
    s!"|batchSizes={batchSizes}" ++
    s!"|inFlightAfterBatch1={u inFlightAfterBatch1}|inFlightAfterSettle1={u inFlightAfterSettle1}" ++
    s!"|inFlightAfterBatch2={u inFlightAfterBatch2}|inFlightAfterSettle2={u inFlightAfterSettle2}" ++
    s!"|emptyAfterDrain={emptyOutcome}" ++
    s!"|fillAcceptedCount={fillAcceptedCount}|fullAdmission={offerText fullOutcome}" ++
    s!"|dataCountAfterFullAttempt={u dataCountAfterFullAttempt}|fillBatchCount={fillBatchCount}" ++
    s!"|emptyAfterFillDrain={emptyAfterFillOutcome}|done=1")
  return 0

end MpscHandoffMH1

public def main (_args : List String) : IO UInt32 := MpscHandoffMH1.runMH1
LEAN
}

check_mh1() {
  local rec="$1"
  require_mh_fields "$rec" \
    "scenario submittedP0 drainedP0 submittedP1 drainedP1 submittedP2 drainedP2 submittedP3 drainedP3 acceptedCount drainedTotal dataCountAfterDrain controlCount batchSizes inFlightAfterBatch1 inFlightAfterSettle1 inFlightAfterBatch2 inFlightAfterSettle2 emptyAfterDrain fillAcceptedCount fullAdmission dataCountAfterFullAttempt fillBatchCount emptyAfterFillDrain done"
  require_numeric_fields_except "$rec" \
    scenario done \
    submittedP0 drainedP0 submittedP1 drainedP1 submittedP2 drainedP2 submittedP3 drainedP3 \
    batchSizes emptyAfterDrain fullAdmission emptyAfterFillDrain

  require_one_of "$rec" emptyAfterDrain "batch empty closed"
  require_one_of "$rec" fullAdmission "accepted full closed"
  require_one_of "$rec" emptyAfterFillDrain "batch empty closed"

  check_fields "$rec" premise \
    submittedP0=5,1,4,7 \
    submittedP1=1001,1002,1003,1004 \
    submittedP2=2002,2004,2001,2003 \
    submittedP3=3010,3020,3030,3040

  check_fields "$rec" assert \
    scenario=MH1 \
    acceptedCount=16 drainedTotal=16 \
    dataCountAfterDrain=0 controlCount=0 \
    inFlightAfterBatch1=8 inFlightAfterSettle1=0 \
    inFlightAfterBatch2=8 inFlightAfterSettle2=0 \
    emptyAfterDrain=empty \
    fillAcceptedCount=4 fullAdmission=full \
    dataCountAfterFullAttempt=4 fillBatchCount=4 \
    emptyAfterFillDrain=empty \
    done=1

  assert_seq_eq_fields "$rec" drainedP0 submittedP0 "per-producer FIFO P0"
  assert_seq_eq_fields "$rec" drainedP1 submittedP1 "per-producer FIFO P1"
  assert_seq_eq_fields "$rec" drainedP2 submittedP2 "per-producer FIFO P2"
  assert_seq_eq_fields "$rec" drainedP3 submittedP3 "per-producer FIFO P3"
  seq_is "$rec" batchSizes "8 8"

  printf 'mpsc-handoff-contract|MH1|accepted=16|drained=16|fifo=per-producer|done=1\n'
}

# =====================================================================================================
# MH5 — Native ownership, MT marking, refusal, take, tombstone, and finalizer
# =====================================================================================================

mh5_source() {
  cat >"$tmp/MpscHandoffMH5.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

namespace MpscHandoffMH5

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def batchText {α : Type} : BatchOutcome α → String
  | .batch _ => "batch"
  | .empty => "empty"
  | .closed => "closed"
LEAN
  probe_lean_decls >>"$tmp/MpscHandoffMH5.lean"
  cat >>"$tmp/MpscHandoffMH5.lean" <<'LEAN'

private def controlDrop : IO (UInt64 × UInt64) := do
  let p ← probeNew 900
  let tag ← probeTag p
  let mt ← probeMt p
  pure (tag, mt)

private def acceptedObserveDrop (q : @& Mpsc) (tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let mtBefore ← probeMt p
  let rcBefore ← probeRc p
  let out ← Mpsc.tryOffer q p
  let mtAfter ← probeMt p
  let rcAfter ← probeRc p
  pure (offerText out, mtBefore, mtAfter, rcBefore, rcAfter)

private def offerDropCaller (q : @& Mpsc) (tag : UInt64) : IO String := do
  let p ← probeNew tag
  let out ← Mpsc.tryOffer q p
  pure (offerText out)

private def lateObserveDrop (q : @& Mpsc) (tag : UInt64) : IO (String × UInt64 × UInt64) := do
  let p ← probeNew tag
  let rcBefore ← probeRc p
  let out ← Mpsc.tryOffer q p
  let rcAfter ← probeRc p
  pure (offerText out, rcBefore, rcAfter)

private def fullObserveDrop (q : @& Mpsc) (tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let rcBefore ← probeRc p
  let out ← Mpsc.tryOffer q p
  let mtAfter ← probeMt p
  let rcAfter ← probeRc p
  pure (offerText out, mtAfter, rcBefore, rcAfter)

private def takeObserveDrop (q : @& Mpsc) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  match (← Mpsc.takeDataBatch (α := Probe) q 8) with
  | .batch items =>
    let beforeDrop ← probeFinalized
    let count : UInt64 := items.length.toUInt64
    match items with
    | item :: _ =>
      let tag ← probeTag item
      let mt ← probeMt item
      let rc ← probeRc item
      pure ("batch", count, tag, mt, rc, beforeDrop)
    | [] => pure ("batch", 0, 0, 0, 0, beforeDrop)
  | .empty =>
    let beforeDrop ← probeFinalized
    pure ("empty", 0, 0, 0, 0, beforeDrop)
  | .closed =>
    let beforeDrop ← probeFinalized
    pure ("closed", 0, 0, 0, 0, beforeDrop)

private def takeOutcomeOnly (q : @& Mpsc) (max : Nat) : IO String := do
  match (← Mpsc.takeDataBatch (α := Probe) q max) with
  | .batch _ => pure "batch"
  | .empty => pure "empty"
  | .closed => pure "closed"

private def batchCount (b : @& BatchOutcome Probe) : UInt64 :=
  match b with
  | .batch items => items.length.toUInt64
  | .empty => 0
  | .closed => 0

@[noinline] private def consumeBatch (b : BatchOutcome Probe) : IO Unit := do
  match b with
  | .batch items =>
    if items.isEmpty then pure () else pure ()
  | .empty => pure ()
  | .closed => pure ()

private structure DestroyResult where
  destroyDataCountBefore : UInt64
  finalizedBeforeDestroy : UInt64
  finalizedAfterDestroy : UInt64
  finalizedAfterSecondDestroy : UInt64
  lateOutcome : String
  lateRcBefore : UInt64
  lateRcAfter : UInt64
  lateDataCount : UInt64
  lateTakeOutcome : String
  finalizedBeforeLateDrop : UInt64
  finalizedAfterLateDrop : UInt64
  finalizedBeforeQueueDrop : UInt64

private def runDestroyStep : IO DestroyResult := do
  let q ← Mpsc.new 2 2
  let _ ← offerDropCaller q 40
  let _ ← offerDropCaller q 41
  let destroyDataCountBefore ← Mpsc.dataCount q
  let finalizedBeforeDestroy ← probeFinalized
  Mpsc.destroy q
  let finalizedAfterDestroy ← probeFinalized
  Mpsc.destroy q
  let finalizedAfterSecondDestroy ← probeFinalized
  let finalizedBeforeLateDrop ← probeFinalized
  let (lateOutcome, lateRcBefore, lateRcAfter) ← lateObserveDrop q 42
  let lateDataCount ← Mpsc.dataCount q
  let lateTakeOutcome ← takeOutcomeOnly q 8
  let finalizedAfterLateDrop ← probeFinalized
  let finalizedBeforeQueueDrop ← probeFinalized
  pure
    { destroyDataCountBefore := destroyDataCountBefore
      finalizedBeforeDestroy := finalizedBeforeDestroy
      finalizedAfterDestroy := finalizedAfterDestroy
      finalizedAfterSecondDestroy := finalizedAfterSecondDestroy
      lateOutcome := lateOutcome
      lateRcBefore := lateRcBefore
      lateRcAfter := lateRcAfter
      lateDataCount := lateDataCount
      lateTakeOutcome := lateTakeOutcome
      finalizedBeforeLateDrop := finalizedBeforeLateDrop
      finalizedAfterLateDrop := finalizedAfterLateDrop
      finalizedBeforeQueueDrop := finalizedBeforeQueueDrop }

private structure InflightResult where
  inflightBatchCount : UInt64
  inFlightAfterBatch : UInt64
  dataCountAfterBatch : UInt64
  finalizedBeforeBatchDestroy : UInt64
  finalizedAfterBatchDestroy : UInt64
  inFlightAfterBatchSettle : UInt64
  finalizedBeforeBatchDrop2 : UInt64
  finalizedAfterBatchDrop2 : UInt64
  finalizedBeforeQueueDrop : UInt64

private def runInflightStep : IO InflightResult := do
  let q ← Mpsc.new 2 2
  let _ ← offerDropCaller q 50
  let _ ← offerDropCaller q 51
  let batch ← Mpsc.takeDataBatch (α := Probe) q 8
  let inflightBatchCount := batchCount batch
  let inFlightAfterBatch ← Mpsc.inFlight q
  let dataCountAfterBatch ← Mpsc.dataCount q
  let finalizedBeforeBatchDestroy ← probeFinalized
  Mpsc.destroy q
  let finalizedAfterBatchDestroy ← probeFinalized
  let inFlightAfterBatchSettle ← Mpsc.settleInFlight q 2
  let finalizedBeforeBatchDrop2 ← probeFinalized
  consumeBatch batch
  let finalizedAfterBatchDrop2 ← probeFinalized
  let finalizedBeforeQueueDrop ← probeFinalized
  pure
    { inflightBatchCount := inflightBatchCount
      inFlightAfterBatch := inFlightAfterBatch
      dataCountAfterBatch := dataCountAfterBatch
      finalizedBeforeBatchDestroy := finalizedBeforeBatchDestroy
      finalizedAfterBatchDestroy := finalizedAfterBatchDestroy
      inFlightAfterBatchSettle := inFlightAfterBatchSettle
      finalizedBeforeBatchDrop2 := finalizedBeforeBatchDrop2
      finalizedAfterBatchDrop2 := finalizedAfterBatchDrop2
      finalizedBeforeQueueDrop := finalizedBeforeQueueDrop }

private def runFinalizerStep : IO Unit := do
  let q ← Mpsc.new 1 2
  let _ ← offerDropCaller q 60
  pure ()

private def runEmptyQueueStep : IO Unit := do
  let q ← Mpsc.new 1 2
  let _ ← Mpsc.dataCount q
  pure ()

def runMH5 : IO UInt32 := do
  let _ ← probeReset
  let finalizedBeforeControl ← probeFinalized
  let (controlTag, controlMt) ← controlDrop
  let finalizedAfterControl ← probeFinalized

  let q ← Mpsc.new 2 2
  let initDataCount ← Mpsc.dataCount q
  let initControlCount ← Mpsc.controlCount q
  let initInFlight ← Mpsc.inFlight q

  let finalizedBeforeCallerDrop ← probeFinalized
  let (acceptOutcome, acceptMtBefore, acceptMtAfter, acceptRcBefore, acceptRcAfter) ←
    acceptedObserveDrop q 10
  let finalizedAfterCallerDrop ← probeFinalized
  let dataCountAfterOffer ← Mpsc.dataCount q

  let (takeOutcome, takeCount, takeTag, takeMt, takeRc, finalizedBeforeBatchDrop) ←
    takeObserveDrop q
  let finalizedAfterBatchDrop ← probeFinalized
  let dataCountAfterTake ← Mpsc.dataCount q
  let inFlightAfterTake ← Mpsc.inFlight q
  let inFlightAfterSettle ← Mpsc.settleInFlight q 1

  let qf ← Mpsc.new 1 2
  let _ ← offerDropCaller qf 20
  let finalizedBeforeFullDrop ← probeFinalized
  let (fullOutcome, fullMtAfter, fullRcBefore, fullRcAfter) ← fullObserveDrop qf 30
  let finalizedAfterFullDrop ← probeFinalized
  let fullDataCount ← Mpsc.dataCount qf

  let dr ← runDestroyStep
  let finalizedAfterDestroyQueueDrop ← probeFinalized

  let ir ← runInflightStep
  let finalizedAfterBatchQueueDrop ← probeFinalized

  let finalizedBeforeFinalizerQueue ← probeFinalized
  runFinalizerStep
  runEmptyQueueStep
  let finalizedAfterFinalizerQueue ← probeFinalized

  say (s!"mh|scenario=MH5" ++
    s!"|controlTag={u controlTag}|controlMt={u controlMt}" ++
    s!"|finalizedBeforeControl={u finalizedBeforeControl}|finalizedAfterControl={u finalizedAfterControl}" ++
    s!"|initDataCount={u initDataCount}|initControlCount={u initControlCount}|initInFlight={u initInFlight}" ++
    s!"|acceptOutcome={acceptOutcome}|acceptMtBefore={u acceptMtBefore}|acceptMtAfter={u acceptMtAfter}" ++
    s!"|acceptRcBefore={u acceptRcBefore}|acceptRcAfter={u acceptRcAfter}" ++
    s!"|finalizedBeforeCallerDrop={u finalizedBeforeCallerDrop}|finalizedAfterCallerDrop={u finalizedAfterCallerDrop}" ++
    s!"|dataCountAfterOffer={u dataCountAfterOffer}" ++
    s!"|takeOutcome={takeOutcome}|takeCount={u takeCount}|takeTag={u takeTag}|takeMt={u takeMt}|takeRc={u takeRc}" ++
    s!"|dataCountAfterTake={u dataCountAfterTake}|inFlightAfterTake={u inFlightAfterTake}" ++
    s!"|finalizedBeforeBatchDrop={u finalizedBeforeBatchDrop}|finalizedAfterBatchDrop={u finalizedAfterBatchDrop}" ++
    s!"|inFlightAfterSettle={u inFlightAfterSettle}" ++
    s!"|fullOutcome={fullOutcome}|fullMtAfter={u fullMtAfter}" ++
    s!"|fullRcBefore={u fullRcBefore}|fullRcAfter={u fullRcAfter}|fullDataCount={u fullDataCount}" ++
    s!"|finalizedBeforeFullDrop={u finalizedBeforeFullDrop}|finalizedAfterFullDrop={u finalizedAfterFullDrop}" ++
    s!"|destroyDataCountBefore={u dr.destroyDataCountBefore}" ++
    s!"|finalizedBeforeDestroy={u dr.finalizedBeforeDestroy}" ++
    s!"|finalizedAfterDestroy={u dr.finalizedAfterDestroy}" ++
    s!"|finalizedAfterSecondDestroy={u dr.finalizedAfterSecondDestroy}" ++
    s!"|lateOutcome={dr.lateOutcome}|lateRcBefore={u dr.lateRcBefore}|lateRcAfter={u dr.lateRcAfter}" ++
    s!"|lateDataCount={u dr.lateDataCount}|lateTakeOutcome={dr.lateTakeOutcome}" ++
    s!"|finalizedBeforeLateDrop={u dr.finalizedBeforeLateDrop}|finalizedAfterLateDrop={u dr.finalizedAfterLateDrop}" ++
    s!"|finalizedAfterDestroyQueueDrop={u finalizedAfterDestroyQueueDrop}" ++
    s!"|inflightBatchCount={u ir.inflightBatchCount}|inFlightAfterBatch={u ir.inFlightAfterBatch}" ++
    s!"|dataCountAfterBatch={u ir.dataCountAfterBatch}" ++
    s!"|finalizedBeforeBatchDestroy={u ir.finalizedBeforeBatchDestroy}" ++
    s!"|finalizedAfterBatchDestroy={u ir.finalizedAfterBatchDestroy}" ++
    s!"|inFlightAfterBatchSettle={u ir.inFlightAfterBatchSettle}" ++
    s!"|finalizedBeforeBatchDrop2={u ir.finalizedBeforeBatchDrop2}" ++
    s!"|finalizedAfterBatchDrop2={u ir.finalizedAfterBatchDrop2}" ++
    s!"|finalizedAfterBatchQueueDrop={u finalizedAfterBatchQueueDrop}" ++
    s!"|finalizedBeforeFinalizerQueue={u finalizedBeforeFinalizerQueue}" ++
    s!"|finalizedAfterFinalizerQueue={u finalizedAfterFinalizerQueue}|done=1")
  return 0

end MpscHandoffMH5

public def main (_args : List String) : IO UInt32 := MpscHandoffMH5.runMH5
LEAN
}

check_mh5() {
  local rec="$1"
  require_mh_fields "$rec" \
    "scenario controlTag controlMt finalizedBeforeControl finalizedAfterControl initDataCount initControlCount initInFlight acceptOutcome acceptMtBefore acceptMtAfter acceptRcBefore acceptRcAfter finalizedBeforeCallerDrop finalizedAfterCallerDrop dataCountAfterOffer takeOutcome takeCount takeTag takeMt takeRc dataCountAfterTake inFlightAfterTake finalizedBeforeBatchDrop finalizedAfterBatchDrop inFlightAfterSettle fullOutcome fullMtAfter fullRcBefore fullRcAfter fullDataCount finalizedBeforeFullDrop finalizedAfterFullDrop destroyDataCountBefore finalizedBeforeDestroy finalizedAfterDestroy finalizedAfterSecondDestroy lateOutcome lateRcBefore lateRcAfter lateDataCount lateTakeOutcome finalizedBeforeLateDrop finalizedAfterLateDrop finalizedAfterDestroyQueueDrop inflightBatchCount inFlightAfterBatch dataCountAfterBatch finalizedBeforeBatchDestroy finalizedAfterBatchDestroy inFlightAfterBatchSettle finalizedBeforeBatchDrop2 finalizedAfterBatchDrop2 finalizedAfterBatchQueueDrop finalizedBeforeFinalizerQueue finalizedAfterFinalizerQueue done"
  require_numeric_fields_except "$rec" \
    scenario done \
    acceptOutcome takeOutcome fullOutcome lateOutcome lateTakeOutcome

  require_one_of "$rec" acceptOutcome "accepted full closed"
  require_one_of "$rec" takeOutcome "batch empty closed"
  require_one_of "$rec" fullOutcome "accepted full closed"
  require_one_of "$rec" fullMtAfter "0 1"
  require_one_of "$rec" lateOutcome "accepted full closed"
  require_one_of "$rec" lateTakeOutcome "batch empty closed"

  # Same-run positive controls for the probe readers and staged payload state.
  check_fields "$rec" premise \
    controlTag=900 controlMt=0 finalizedBeforeControl=0 \
    acceptMtBefore=0 acceptRcBefore=1 \
    fullRcBefore=1 lateRcBefore=1
  premise_add "$rec" finalizedAfterControl finalizedBeforeControl 1 \
    "the finalizer reader did not count the control payload's drop"

  check_fields "$rec" assert \
    scenario=MH5 \
    initDataCount=0 initControlCount=0 initInFlight=0 \
    acceptOutcome=accepted acceptMtAfter=1 acceptRcAfter=2 \
    dataCountAfterOffer=1 \
    takeOutcome=batch takeCount=1 takeTag=10 takeMt=1 takeRc=1 \
    dataCountAfterTake=0 inFlightAfterTake=1 inFlightAfterSettle=0 \
    fullOutcome=full fullRcAfter=1 fullDataCount=1 \
    destroyDataCountBefore=2 \
    lateOutcome=closed lateRcAfter=1 lateDataCount=0 lateTakeOutcome=closed \
    inflightBatchCount=2 inFlightAfterBatch=2 dataCountAfterBatch=0 \
    inFlightAfterBatchSettle=0 \
    done=1

  assert_add "$rec" acceptRcAfter acceptRcBefore 1 "borrowed acceptance did not retain exactly one reference"
  assert_add "$rec" finalizedAfterCallerDrop finalizedBeforeCallerDrop 0 \
    "dropping the caller's reference released a queued payload"
  assert_add "$rec" finalizedAfterBatchDrop finalizedBeforeBatchDrop 1 \
    "dropping the taken batch did not release its payload exactly once"
  assert_add "$rec" fullRcAfter fullRcBefore 0 "full refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterFullDrop finalizedBeforeFullDrop 1 \
    "full-refused payload was not released once when the caller dropped it"
  assert_add "$rec" finalizedAfterDestroy finalizedBeforeDestroy 2 \
    "destroy did not release both residual payloads exactly once"
  assert_add "$rec" finalizedAfterSecondDestroy finalizedAfterDestroy 0 \
    "a second destroy released a residual payload again"
  assert_add "$rec" lateRcAfter lateRcBefore 0 "closed refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterLateDrop finalizedBeforeLateDrop 1 \
    "closed-refused payload was not released once when the caller dropped it"
  assert_add "$rec" finalizedAfterDestroyQueueDrop finalizedAfterLateDrop 0 \
    "dropping a destroyed queue released a payload again"
  assert_add "$rec" finalizedAfterBatchDestroy finalizedBeforeBatchDestroy 0 \
    "destroy released an in-flight batch's payload"
  assert_add "$rec" finalizedAfterBatchDrop2 finalizedBeforeBatchDrop2 2 \
    "dropping the in-flight batch did not release both payloads exactly once"
  assert_add "$rec" finalizedAfterBatchQueueDrop finalizedAfterBatchDrop2 0 \
    "dropping the queue after an in-flight batch released a payload again"
  assert_add "$rec" finalizedAfterFinalizerQueue finalizedBeforeFinalizerQueue 1 \
    "the shell finalizer did not release its one residual payload exactly once"

  printf 'mpsc-handoff-contract|MH5|ownership=exact|destroy=1|finalizer=1|done=1\n'
}

# =====================================================================================================
# Dispatch
# =====================================================================================================

case "$scenario" in
MH1)
  mh1_source
  build_caller MpscHandoffMH1 "$tmp/mpscHandoffMH1" no
  rec="$(run_caller "$tmp/mpscHandoffMH1" MH1)"
  check_mh1 "$rec"
  ;;
MH5)
  mh5_source
  build_caller MpscHandoffMH5 "$tmp/mpscHandoffMH5" yes
  rec="$(run_caller "$tmp/mpscHandoffMH5" MH5)"
  check_mh5 "$rec"
  ;;
esac

exit 0

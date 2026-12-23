#!/usr/bin/env bash
#
# MPSC handoff contract. See tests/mpsc-handoff-contract.md.
#
# MH1 drives the post-I1 public Mpsc data surface: multi-producer per-producer FIFO, bounded batches,
# in-flight accounting, full refusal, and empty observation.
# MH2 drives blocking producer park and cancellation on a full data queue: cancel before admission,
# wake on space, sole-wakee cancellation, and destroy release of parked producers.
# MH3 drives the shared-to-pinned owner wake capability through HCORE WakeTarget: publication before arm,
# arm before publication with coalescing, destroy wake, refused owner route with no shared fallback, and
# attach refusals.
# MH4 drives typed close, drain-before-exit, and accepted-item settlement on the I3 data and control surface:
# independent seals, parked producer release, bounded draining with in-flight accounting, finish/phase/
# drain-settled observations, and destroy release of parked control producers.
# MH5 drives public Mpsc data ownership with a temporary native probe payload class: MT marking, retained
# reference, refusal hand-back, take move, destroy tombstone, in-flight survival, and shell finalizer.
# MH6 is the preservation control importing only LeanIn.Runtime.Net and LeanIn.Task.Sync: public
# ParkedLane.Home and Task.Sync.Channel keep their unchanged outcomes; it also runs on a tree with no
# candidate Mpsc sources.
# MH8 drives two owner waiters on a capacity-1 queue through the strict owner route: one accepted offer
# consumes the arm with one wake push, both parked continuations run .work, a later offer adds no route push,
# a refusing route records refusal with zero fallback and zero continuation, and fresh-process callgrind
# counts assert no Join wake machinery beside the cancellation watch, with a public Task.Join positive control.
# MHB1 drives tests/mpsc-handoff/bench.sh, validates and forwards the paired MPSC/Channel/Home BENCH-RECORD
# rows for the six canonical arms and repeats, and prints the benchmark summary.
#
# Every temporary caller, probe source/object and log lives under `mktemp -d`; no tracked file is written
# outside this fixture and its Markdown page. Exit 0: selected scenario's relations hold; exit 1: the selected
# scenario's own Then failed; exit 2: a setup failure before the Then (build/compile/link/run/watchdog,
# absent/repeated/malformed record, or a failed staged premise/positive control); exit 3: base absence
# observation (the full-absence mode for a tree with the candidate sources absent, or the post-I1 `base-i2`
# / post-I2 `base-i3` modes).
#
# Usage, from the repository root:
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH1
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH2
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH3
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH4
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH5
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH6
#   nix develop -c bash tests/mpsc-handoff-contract.sh MH8
#   nix develop -c bash tests/mpsc-handoff-contract.sh MHB1
#   nix develop -c bash tests/mpsc-handoff-contract.sh base
#   nix develop -c bash tests/mpsc-handoff-contract.sh base-i2
#   nix develop -c bash tests/mpsc-handoff-contract.sh base-i3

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
MH1 | MH2 | MH3 | MH4 | MH5 | MH6 | MH8 | MHB1 | base | base-i2 | base-i3) ;;
*)
  printf 'mh: setup error: usage: %s MH1|MH2|MH3|MH4|MH5|MH6|MH8|MHB1|base|base-i2|base-i3\n' "$0" >&2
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
sync_core_present=""
if [ -f "$repo_root/LeanIn/Runtime/LaneHandoff/Mpsc.lean" ] &&
   [ -f "$repo_root/c/lane_handoff_mpsc.c" ]; then
  candidate_present=1
fi
if [ -f "$repo_root/leanin-core/c/sync_core.c" ] || [ -f "$repo_root/c/sync_core.c" ]; then
  sync_core_present=1
fi

build_library() {
  [ -n "$library_built" ] && return 0
  local targets=(LeanIn:static netuv pinned_cell lane_handoff_common)
  if [ -n "$sync_core_present" ]; then
    targets+=(sync_core)
  fi
  if [ -n "$candidate_present" ]; then
    targets+=(lane_handoff_mpsc)
  fi
  if [ -f "$repo_root/leanin-core/lakefile.lean" ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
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
  local bench_sh_present=0 bench_md_present=0
  [ -f tests/mpsc-handoff/bench.sh ] && bench_sh_present=1
  [ -f tests/mpsc-handoff/bench.md ] && bench_md_present=1
  local lane_handoff_mpsc_matches mpsc_control_matches np_lane_mpsc_matches mpsc_lake_target_matches
  lane_handoff_mpsc_matches="$(count_matches 'LaneHandoff.Mpsc')"
  mpsc_control_matches="$(count_matches 'MpscControl')"
  np_lane_mpsc_matches="$(count_matches 'np_lane_mpsc_')"
  mpsc_lake_target_matches="$(count_in_file 'lane_handoff_mpsc' lakefile.lean)"

  [ "$mpsc_present" -eq 0 ] || setup_error "LeanIn/Runtime/LaneHandoff/Mpsc.lean is present, so the base absence evidence is inconsistent"
  [ "$mpsc_control_present" -eq 0 ] || setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so the base absence evidence is inconsistent"
  [ "$mpsc_native_present" -eq 0 ] || setup_error "c/lane_handoff_mpsc.c is present, so the base absence evidence is inconsistent"
  [ "$bench_sh_present" -eq 0 ] || setup_error "tests/mpsc-handoff/bench.sh is present, so the base absence evidence is inconsistent"
  [ "$bench_md_present" -eq 0 ] || setup_error "tests/mpsc-handoff/bench.md is present, so the base absence evidence is inconsistent"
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

  printf 'mh|role=absence-evidence|baseCommit=%s|compileRefused=1|mpscSourcePresent=%s|mpscControlSourcePresent=%s|mpscNativeSourcePresent=%s|benchShPresent=%s|benchMdPresent=%s|laneHandoffMpscMatches=%s|mpscControlMatches=%s|npLaneMpscMatches=%s|mpscLakeTargetMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_present" "$mpsc_control_present" "$mpsc_native_present" \
    "$bench_sh_present" "$bench_md_present" \
    "$lane_handoff_mpsc_matches" "$mpsc_control_matches" "$np_lane_mpsc_matches" "$mpsc_lake_target_matches"
  printf 'mh|role=detector-validity-control|baseCommit=%s|compileAccepted=1|coreSourcePresent=%s|commonNativeSourcePresent=%s|pinnedCellSourcePresent=%s|wakeTargetMatches=%s|npLaneSlotMatches=%s|pinnedCellMatches=%s|npPinnedCellMatches=%s|commonLakeTargetMatches=%s|done=1\n' \
    "$base_commit" "$core_present" "$common_present" "$pinned_present" \
    "$wake_target_matches" "$np_lane_slot_matches" "$pinned_cell_matches" "$np_pinned_cell_matches" "$common_lake_target_matches"
  printf 'mh|role=equivalent-exposure-check|baseCommit=%s|parkedLaneHomeMatches=%s|ticketMatches=%s|taskSyncChannelMatches=%s|pinnedCellMatches=%s|wakeTargetMatches=%s|ownerWakeMatches=%s|laneHandoffMpscMatches=%s|mpscControlMatches=%s|npLaneMpscMatches=%s|done=1\n' \
    "$base_commit" "$parked_home_matches" "$ticket_matches" "$channel_matches" \
    "$pinned_cell_matches" "$wake_target_matches" "$owner_wake_matches" \
    "$lane_handoff_mpsc_matches" "$mpsc_control_matches" "$np_lane_mpsc_matches"
}

run_post_i1_base_observation() {
  build_library

  # --- role 1: absence evidence for the I2 additions on the post-I1 surface ---
  cat >"$tmp/absence-mh2.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probeMH2 (q : Mpsc) : IO Unit := do
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offer q (1 : Nat)
  let _ : BaseIO UInt64 := Mpsc.dataWaiterCount q
  pure ()
LEAN
  local mh2_absence_rc=0
  if compile_detector "$tmp/absence-mh2.lean" "$tmp/absence-mh2.c" "$tmp/absence-mh2.log"; then
    mh2_absence_rc=0
  else
    mh2_absence_rc=$?
  fi
  [ "$mh2_absence_rc" -ne 124 ] ||
    setup_error "the MH2 post-I1 absence compile detector did not finish before the build watchdog"
  [ "$mh2_absence_rc" -ne 0 ] ||
    setup_error "the compile detector accepted Mpsc.offer and Mpsc.dataWaiterCount at the post-I1 base"
  [ -s "$tmp/absence-mh2.log" ] ||
    setup_error "the MH2 post-I1 absence compile detector refused the symbols but produced no diagnostic"

  cat >"$tmp/absence-mh3.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probeMH3 (q : Mpsc) : IO Unit := do
  let _ : BaseIO Bool := Mpsc.ownerArmed q
  let _ : BaseIO UInt64 := Mpsc.ownerWakeRefusedCount q
  let _ : IO Unit := Mpsc.attachOwner q (WakeTarget.shared (fun _ => pure ()))
  let _ : LeanIn.Task.Async OwnerReady := Mpsc.awaitOwner q
  pure ()
LEAN
  local mh3_absence_rc=0
  if compile_detector "$tmp/absence-mh3.lean" "$tmp/absence-mh3.c" "$tmp/absence-mh3.log"; then
    mh3_absence_rc=0
  else
    mh3_absence_rc=$?
  fi
  [ "$mh3_absence_rc" -ne 124 ] ||
    setup_error "the MH3 post-I1 absence compile detector did not finish before the build watchdog"
  [ "$mh3_absence_rc" -ne 0 ] ||
    setup_error "the compile detector accepted Mpsc.attachOwner, Mpsc.awaitOwner, ownerArmed, or ownerWakeRefusedCount at the post-I1 base"
  [ -s "$tmp/absence-mh3.log" ] ||
    setup_error "the MH3 post-I1 absence compile detector refused the symbols but produced no diagnostic"

  local mpsc_present=0 mpsc_control_present=0 mpsc_native_present=0
  [ -f LeanIn/Runtime/LaneHandoff/Mpsc.lean ] && mpsc_present=1
  [ -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] && mpsc_control_present=1
  [ -f c/lane_handoff_mpsc.c ] && mpsc_native_present=1

  local mpsc_offer_matches data_waiter_matches mpsc_attach_matches mpsc_await_matches
  local owner_refused_matches mpsc_armed_matches wake_target_in_mpsc_matches
  mpsc_offer_matches="$(count_matches 'Mpsc.offer')"
  data_waiter_matches="$(count_matches 'dataWaiterCount')"
  mpsc_attach_matches="$(count_matches 'Mpsc.attachOwner')"
  mpsc_await_matches="$(count_matches 'Mpsc.awaitOwner')"
  owner_refused_matches="$(count_matches 'ownerWakeRefusedCount')"
  mpsc_armed_matches="$(count_matches 'Mpsc.ownerArmed')"
  wake_target_in_mpsc_matches="$(count_in_file 'WakeTarget' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"

  [ "$mpsc_present" -eq 1 ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/Mpsc.lean is absent, so base-i2 is not the post-I1 observation"
  [ "$mpsc_control_present" -eq 0 ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so base-i2 is not the post-I1/pre-I2 observation"
  [ "$mpsc_native_present" -eq 1 ] ||
    setup_error "c/lane_handoff_mpsc.c is absent, so base-i2 is not the post-I1 observation"
  [ "$mpsc_offer_matches" -eq 0 ] ||
    setup_error "the post-I1 absence file detector found Mpsc.offer occurrences ($mpsc_offer_matches)"
  [ "$data_waiter_matches" -eq 0 ] ||
    setup_error "the post-I1 absence file detector found dataWaiterCount occurrences ($data_waiter_matches)"
  [ "$mpsc_attach_matches" -eq 0 ] ||
    setup_error "the post-I1 absence file detector found Mpsc.attachOwner occurrences ($mpsc_attach_matches)"
  [ "$mpsc_await_matches" -eq 0 ] ||
    setup_error "the post-I1 absence file detector found Mpsc.awaitOwner occurrences ($mpsc_await_matches)"
  [ "$owner_refused_matches" -eq 0 ] ||
    setup_error "the post-I1 absence file detector found ownerWakeRefusedCount occurrences ($owner_refused_matches)"
  [ "$mpsc_armed_matches" -eq 0 ] ||
    setup_error "the post-I1 absence file detector found Mpsc.ownerArmed occurrences ($mpsc_armed_matches)"
  [ "$wake_target_in_mpsc_matches" -eq 0 ] ||
    setup_error "the post-I1 absence file detector found WakeTarget occurrences in Mpsc.lean ($wake_target_in_mpsc_matches)"

  # --- role 2: same compile and file/grep detectors accept the post-I1 surface ---
  cat >"$tmp/i1-surface.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probeI1 : IO Unit := do
  let q ← Mpsc.new 2 2
  let _ ← Mpsc.tryOffer q (1 : Nat)
  let _ ← Mpsc.takeDataBatch (α := Nat) q 1
  let _ ← Mpsc.settleInFlight q 1
  let _ ← Mpsc.dataCount q
  let _ ← Mpsc.controlCount q
  let _ ← Mpsc.inFlight q
  Mpsc.destroy q
  pure ()
LEAN
  local i1_control_rc=0
  if compile_detector "$tmp/i1-surface.lean" "$tmp/i1-surface.c" "$tmp/i1-surface.log"; then
    i1_control_rc=0
  else
    i1_control_rc=$?
  fi
  [ "$i1_control_rc" -ne 124 ] ||
    setup_error "the post-I1 detector-validity compile control did not finish before the build watchdog"
  [ "$i1_control_rc" -eq 0 ] ||
    setup_error "the compile detector did not accept the post-I1 Mpsc surface" \
      "$(tail -n 30 "$tmp/i1-surface.log")"
  [ -s "$tmp/i1-surface.c" ] ||
    setup_error "the post-I1 detector-validity compile control produced no C output"

  local i1_new_matches i1_try_offer_matches i1_take_batch_matches i1_settle_matches
  local i1_data_count_matches i1_control_count_matches i1_in_flight_matches i1_destroy_matches
  local np_lane_mpsc_matches mpsc_lake_target_matches
  i1_new_matches="$(count_in_file 'def new ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i1_try_offer_matches="$(count_in_file 'def tryOffer' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i1_take_batch_matches="$(count_in_file 'def takeDataBatch' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i1_settle_matches="$(count_in_file 'def settleInFlight' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i1_data_count_matches="$(count_in_file 'def dataCount' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i1_control_count_matches="$(count_in_file 'def controlCount' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i1_in_flight_matches="$(count_in_file 'def inFlight' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i1_destroy_matches="$(count_in_file 'def destroy' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  np_lane_mpsc_matches="$(count_matches 'np_lane_mpsc_')"
  mpsc_lake_target_matches="$(count_in_file 'lane_handoff_mpsc' lakefile.lean)"

  [ "$i1_new_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.new definition"
  [ "$i1_try_offer_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.tryOffer definition"
  [ "$i1_take_batch_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.takeDataBatch definition"
  [ "$i1_settle_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.settleInFlight definition"
  [ "$i1_data_count_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.dataCount definition"
  [ "$i1_control_count_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.controlCount definition"
  [ "$i1_in_flight_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.inFlight definition"
  [ "$i1_destroy_matches" -gt 0 ] || setup_error "the file detector found no post-I1 Mpsc.destroy definition"
  [ "$np_lane_mpsc_matches" -gt 0 ] || setup_error "the file detector found no np_lane_mpsc_ native symbol"
  [ "$mpsc_lake_target_matches" -gt 0 ] || setup_error "lakefile.lean has no lane_handoff_mpsc target"

  # --- equivalent exposure check under another name ---
  local channel_matches parked_home_matches ticket_matches pinned_cell_matches wake_target_matches owner_wake_matches
  channel_matches="$(count_matches 'Task.Sync.Channel')"
  parked_home_matches="$(count_matches 'ParkedLane.Home')"
  ticket_matches="$(count_matches 'Ticket')"
  pinned_cell_matches="$(count_matches 'PinnedCell')"
  wake_target_matches="$(count_matches 'WakeTarget')"
  owner_wake_matches="$(count_matches 'ownerWake?')"

  [ "$channel_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no Task.Sync.Channel surface"
  [ "$parked_home_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ParkedLane.Home surface"
  [ "$ticket_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no Ticket surface"
  [ "$pinned_cell_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no PinnedCell surface"
  [ "$wake_target_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no WakeTarget surface"
  [ "$owner_wake_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ownerWake? surface"

  printf 'mh|role=absence-evidence-post-i1|stage=post-i1|baseCommit=%s|mh2CompileRefused=1|mh3CompileRefused=1|mpscSourcePresent=%s|mpscControlSourcePresent=%s|mpscNativeSourcePresent=%s|mpscOfferMatches=%s|dataWaiterCountMatches=%s|mpscAttachOwnerMatches=%s|mpscAwaitOwnerMatches=%s|ownerWakeRefusedCountMatches=%s|mpscOwnerArmedMatches=%s|wakeTargetInMpscMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_present" "$mpsc_control_present" "$mpsc_native_present" \
    "$mpsc_offer_matches" "$data_waiter_matches" "$mpsc_attach_matches" "$mpsc_await_matches" \
    "$owner_refused_matches" "$mpsc_armed_matches" "$wake_target_in_mpsc_matches"
  printf 'mh|role=detector-validity-control-post-i1|stage=post-i1|baseCommit=%s|i1CompileAccepted=1|mpscSourcePresent=%s|mpscNativeSourcePresent=%s|laneHandoffMpscTargetMatches=%s|newDefMatches=%s|tryOfferDefMatches=%s|takeDataBatchDefMatches=%s|settleInFlightDefMatches=%s|dataCountDefMatches=%s|controlCountDefMatches=%s|inFlightDefMatches=%s|destroyDefMatches=%s|npLaneMpscMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_present" "$mpsc_native_present" "$mpsc_lake_target_matches" \
    "$i1_new_matches" "$i1_try_offer_matches" "$i1_take_batch_matches" "$i1_settle_matches" \
    "$i1_data_count_matches" "$i1_control_count_matches" "$i1_in_flight_matches" "$i1_destroy_matches" \
    "$np_lane_mpsc_matches"
  printf 'mh|role=equivalent-exposure-check-post-i1|stage=post-i1|baseCommit=%s|taskSyncChannelMatches=%s|parkedLaneHomeMatches=%s|ticketMatches=%s|pinnedCellMatches=%s|wakeTargetMatches=%s|ownerWakeMatches=%s|mpscOfferMatches=%s|dataWaiterCountMatches=%s|mpscAttachOwnerMatches=%s|mpscAwaitOwnerMatches=%s|ownerWakeRefusedCountMatches=%s|mpscOwnerArmedMatches=%s|done=1\n' \
    "$base_commit" "$channel_matches" "$parked_home_matches" "$ticket_matches" \
    "$pinned_cell_matches" "$wake_target_matches" "$owner_wake_matches" \
    "$mpsc_offer_matches" "$data_waiter_matches" "$mpsc_attach_matches" "$mpsc_await_matches" \
    "$owner_refused_matches" "$mpsc_armed_matches"
}

run_post_i2_base_observation() {
  build_library

  # --- role 1: absence evidence for the I3 additions on the post-I2 surface ---
  cat >"$tmp/absence-i3.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probeI3 (q : @& Mpsc) : IO Unit := do
  let _ : IO Unit := Mpsc.sealData q
  let _ : IO Unit := Mpsc.sealControl q
  let _ : BaseIO FinishOutcome := Mpsc.finish q
  let _ : BaseIO Bool := Mpsc.drainSettled q
  let _ : BaseIO ClosePhase := Mpsc.phase q
  let _ : BaseIO OfferOutcome := Mpsc.tryOfferControl q (1 : Nat)
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offerControl q (1 : Nat)
  let _ : IO (TakeOutcome Nat) := Mpsc.takeControl (γ := Nat) q
  let _ : BaseIO UInt64 := Mpsc.controlWaiterCount q
  pure ()
LEAN
  local i3_absence_rc=0
  if compile_detector "$tmp/absence-i3.lean" "$tmp/absence-i3.c" "$tmp/absence-i3.log"; then
    i3_absence_rc=0
  else
    i3_absence_rc=$?
  fi
  [ "$i3_absence_rc" -ne 124 ] ||
    setup_error "the I3 post-I2 absence compile detector did not finish before the build watchdog"
  [ "$i3_absence_rc" -ne 0 ] ||
    setup_error "the compile detector accepted the I3 Mpsc symbols at the post-I2 base"
  [ -s "$tmp/absence-i3.log" ] ||
    setup_error "the I3 post-I2 absence compile detector refused the symbols but produced no diagnostic"

  local mpsc_present=0 mpsc_control_present=0 mpsc_native_present=0
  [ -f LeanIn/Runtime/LaneHandoff/Mpsc.lean ] && mpsc_present=1
  [ -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] && mpsc_control_present=1
  [ -f c/lane_handoff_mpsc.c ] && mpsc_native_present=1

  local seal_data_matches seal_control_matches finish_matches drain_settled_matches
  local phase_matches try_offer_control_matches offer_control_matches take_control_matches
  local control_waiter_matches mpsc_control_matches
  seal_data_matches="$(count_matches 'Mpsc.sealData')"
  seal_control_matches="$(count_matches 'Mpsc.sealControl')"
  finish_matches="$(count_matches 'Mpsc.finish')"
  drain_settled_matches="$(count_matches 'Mpsc.drainSettled')"
  phase_matches="$(count_matches 'Mpsc.phase')"
  try_offer_control_matches="$(count_matches 'Mpsc.tryOfferControl')"
  offer_control_matches="$(count_matches 'Mpsc.offerControl')"
  take_control_matches="$(count_matches 'Mpsc.takeControl')"
  control_waiter_matches="$(count_matches 'controlWaiterCount')"
  mpsc_control_matches="$(count_matches 'MpscControl')"

  [ "$mpsc_present" -eq 1 ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/Mpsc.lean is absent, so base-i3 is not the post-I2 observation"
  [ "$mpsc_control_present" -eq 0 ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so base-i3 is not the post-I2/pre-I4 observation"
  [ "$mpsc_native_present" -eq 1 ] ||
    setup_error "c/lane_handoff_mpsc.c is absent, so base-i3 is not the post-I2 observation"
  [ "$seal_data_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.sealData occurrences ($seal_data_matches)"
  [ "$seal_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.sealControl occurrences ($seal_control_matches)"
  [ "$finish_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.finish occurrences ($finish_matches)"
  [ "$drain_settled_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.drainSettled occurrences ($drain_settled_matches)"
  [ "$phase_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.phase occurrences ($phase_matches)"
  [ "$try_offer_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.tryOfferControl occurrences ($try_offer_control_matches)"
  [ "$offer_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.offerControl occurrences ($offer_control_matches)"
  [ "$take_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.takeControl occurrences ($take_control_matches)"
  [ "$control_waiter_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found controlWaiterCount occurrences ($control_waiter_matches)"
  [ "$mpsc_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found MpscControl occurrences ($mpsc_control_matches)"

  # --- role 2: same compile and file/grep detectors accept the post-I2 surface ---
  cat >"$tmp/i2-surface.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probePostI2 : IO Unit := do
  let q ← Mpsc.new 2 2
  let _ : BaseIO OfferOutcome := Mpsc.tryOffer q (1 : Nat)
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offer q (1 : Nat)
  Mpsc.attachOwner q (WakeTarget.shared (fun _ => pure ()))
  let _ : LeanIn.Task.Async OwnerReady := Mpsc.awaitOwner q
  let _ : BaseIO Bool := Mpsc.ownerArmed q
  let _ : BaseIO UInt64 := Mpsc.ownerWakeRefusedCount q
  let _ : BaseIO UInt64 := Mpsc.dataWaiterCount q
  let _ : IO (BatchOutcome Nat) := Mpsc.takeDataBatch (α := Nat) q 1
  let _ : BaseIO UInt64 := Mpsc.settleInFlight q 1
  let _ : BaseIO UInt64 := Mpsc.dataCount q
  let _ : BaseIO UInt64 := Mpsc.controlCount q
  let _ : BaseIO UInt64 := Mpsc.inFlight q
  let _ : IO Unit := Mpsc.destroy q
  pure ()
LEAN
  local i2_control_rc=0
  if compile_detector "$tmp/i2-surface.lean" "$tmp/i2-surface.c" "$tmp/i2-surface.log"; then
    i2_control_rc=0
  else
    i2_control_rc=$?
  fi
  [ "$i2_control_rc" -ne 124 ] ||
    setup_error "the post-I2 detector-validity compile control did not finish before the build watchdog"
  [ "$i2_control_rc" -eq 0 ] ||
    setup_error "the compile detector did not accept the post-I2 Mpsc surface" \
      "$(tail -n 30 "$tmp/i2-surface.log")"
  [ -s "$tmp/i2-surface.c" ] ||
    setup_error "the post-I2 detector-validity compile control produced no C output"

  local i2_new_matches i2_try_offer_matches i2_offer_matches i2_attach_matches i2_await_matches
  local i2_take_batch_matches i2_settle_matches i2_destroy_matches i2_data_count_matches
  local i2_control_count_matches i2_in_flight_matches i2_owner_armed_matches
  local i2_owner_refused_matches i2_data_waiter_matches np_lane_mpsc_matches mpsc_lake_target_matches
  i2_new_matches="$(count_in_file 'def new ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_try_offer_matches="$(count_in_file 'def tryOffer ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_offer_matches="$(count_in_file 'def offer ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_attach_matches="$(count_in_file 'def attachOwner ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_await_matches="$(count_in_file 'def awaitOwner ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_take_batch_matches="$(count_in_file 'def takeDataBatch ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_settle_matches="$(count_in_file 'def settleInFlight ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_destroy_matches="$(count_in_file 'def destroy ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_data_count_matches="$(count_in_file 'def dataCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_control_count_matches="$(count_in_file 'def controlCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_in_flight_matches="$(count_in_file 'def inFlight ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_owner_armed_matches="$(count_in_file 'def ownerArmed ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_owner_refused_matches="$(count_in_file 'def ownerWakeRefusedCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i2_data_waiter_matches="$(count_in_file 'def dataWaiterCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  np_lane_mpsc_matches="$(count_matches 'np_lane_mpsc_')"
  mpsc_lake_target_matches="$(count_in_file 'lane_handoff_mpsc' lakefile.lean)"

  [ "$i2_new_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.new definition"
  [ "$i2_try_offer_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.tryOffer definition"
  [ "$i2_offer_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.offer definition"
  [ "$i2_attach_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.attachOwner definition"
  [ "$i2_await_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.awaitOwner definition"
  [ "$i2_take_batch_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.takeDataBatch definition"
  [ "$i2_settle_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.settleInFlight definition"
  [ "$i2_destroy_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.destroy definition"
  [ "$i2_data_count_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.dataCount definition"
  [ "$i2_control_count_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.controlCount definition"
  [ "$i2_in_flight_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.inFlight definition"
  [ "$i2_owner_armed_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.ownerArmed definition"
  [ "$i2_owner_refused_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.ownerWakeRefusedCount definition"
  [ "$i2_data_waiter_matches" -gt 0 ] || setup_error "the file detector found no post-I2 Mpsc.dataWaiterCount definition"
  [ "$np_lane_mpsc_matches" -gt 0 ] || setup_error "the file detector found no np_lane_mpsc_ native symbol"
  [ "$mpsc_lake_target_matches" -gt 0 ] || setup_error "lakefile.lean has no lane_handoff_mpsc target"

  # --- equivalent exposure check under another name ---
  local channel_matches parked_home_matches ticket_matches pinned_cell_matches wake_target_matches owner_wake_matches
  channel_matches="$(count_matches 'Task.Sync.Channel')"
  parked_home_matches="$(count_matches 'ParkedLane.Home')"
  ticket_matches="$(count_matches 'Ticket')"
  pinned_cell_matches="$(count_matches 'PinnedCell')"
  wake_target_matches="$(count_matches 'WakeTarget')"
  owner_wake_matches="$(count_matches 'ownerWake?')"

  [ "$channel_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no Task.Sync.Channel surface"
  [ "$parked_home_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ParkedLane.Home surface"
  [ "$ticket_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no Ticket surface"
  [ "$pinned_cell_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no PinnedCell surface"
  [ "$wake_target_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no WakeTarget surface"
  [ "$owner_wake_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ownerWake? surface"

  printf 'mh|role=absence-evidence-post-i2|stage=post-i2|baseCommit=%s|i3CompileRefused=1|mpscSourcePresent=%s|mpscControlSourcePresent=%s|mpscNativeSourcePresent=%s|mpscSealDataMatches=%s|mpscSealControlMatches=%s|mpscFinishMatches=%s|mpscDrainSettledMatches=%s|mpscPhaseMatches=%s|mpscTryOfferControlMatches=%s|mpscOfferControlMatches=%s|mpscTakeControlMatches=%s|controlWaiterCountMatches=%s|mpscControlMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_present" "$mpsc_control_present" "$mpsc_native_present" \
    "$seal_data_matches" "$seal_control_matches" "$finish_matches" "$drain_settled_matches" \
    "$phase_matches" "$try_offer_control_matches" "$offer_control_matches" "$take_control_matches" \
    "$control_waiter_matches" "$mpsc_control_matches"
  printf 'mh|role=detector-validity-control-post-i2|stage=post-i2|baseCommit=%s|i2CompileAccepted=1|mpscSourcePresent=%s|mpscNativeSourcePresent=%s|laneHandoffMpscTargetMatches=%s|newDefMatches=%s|tryOfferDefMatches=%s|offerDefMatches=%s|attachOwnerDefMatches=%s|awaitOwnerDefMatches=%s|takeDataBatchDefMatches=%s|settleInFlightDefMatches=%s|destroyDefMatches=%s|dataCountDefMatches=%s|controlCountDefMatches=%s|inFlightDefMatches=%s|ownerArmedDefMatches=%s|ownerWakeRefusedCountDefMatches=%s|dataWaiterCountDefMatches=%s|npLaneMpscMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_present" "$mpsc_native_present" "$mpsc_lake_target_matches" \
    "$i2_new_matches" "$i2_try_offer_matches" "$i2_offer_matches" "$i2_attach_matches" \
    "$i2_await_matches" "$i2_take_batch_matches" "$i2_settle_matches" "$i2_destroy_matches" \
    "$i2_data_count_matches" "$i2_control_count_matches" "$i2_in_flight_matches" \
    "$i2_owner_armed_matches" "$i2_owner_refused_matches" "$i2_data_waiter_matches" \
    "$np_lane_mpsc_matches"
  printf 'mh|role=equivalent-exposure-check-post-i2|stage=post-i2|baseCommit=%s|taskSyncChannelMatches=%s|parkedLaneHomeMatches=%s|ticketMatches=%s|pinnedCellMatches=%s|wakeTargetMatches=%s|ownerWakeMatches=%s|mpscSealDataMatches=%s|mpscSealControlMatches=%s|mpscFinishMatches=%s|mpscDrainSettledMatches=%s|mpscPhaseMatches=%s|mpscTryOfferControlMatches=%s|mpscOfferControlMatches=%s|mpscTakeControlMatches=%s|controlWaiterCountMatches=%s|mpscControlMatches=%s|done=1\n' \
    "$base_commit" "$channel_matches" "$parked_home_matches" "$ticket_matches" \
    "$pinned_cell_matches" "$wake_target_matches" "$owner_wake_matches" \
    "$seal_data_matches" "$seal_control_matches" "$finish_matches" "$drain_settled_matches" \
    "$phase_matches" "$try_offer_control_matches" "$offer_control_matches" "$take_control_matches" \
    "$control_waiter_matches" "$mpsc_control_matches"
}

if [ "$scenario" = base-i2 ]; then
  if [ -z "$candidate_present" ]; then
    setup_error "base-i2 requires the post-I1 Mpsc sources to be present; use base for a tree with no Mpsc candidate sources"
  fi
  run_post_i1_base_observation
  exit 3
fi

if [ "$scenario" = base-i3 ]; then
  if [ -z "$candidate_present" ]; then
    setup_error "base-i3 requires the post-I2 Mpsc sources to be present; use base for a tree with no Mpsc candidate sources"
  fi
  run_post_i2_base_observation
  exit 3
fi

if [ -z "$candidate_present" ]; then
  case "$scenario" in
  MH6) ;;
  MH1 | MH5 | MHB1 | base) ;;
  *)
    setup_error "the full-absence base observation is for MH1/MH5/MHB1/base (MH6 runs its preservation caller on the base tree); MH2/MH3/MH4/MH8 require a tree with the candidate Mpsc sources present"
    ;;
  esac
  if [ "$scenario" != "MH6" ]; then
    run_base_observation
    exit 3
  fi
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
  local -a mpsc_link=()
  if [ -n "$candidate_present" ]; then
    mpsc_link=(.lake/build/lib/liblane_handoff_mpsc.a)
  fi
  local -a sync_link=()
  if [ -n "$sync_core_present" ]; then
    if [ -f "$repo_root/leanin-core/c/sync_core.c" ]; then
      sync_link=(leanin-core/.lake/build/lib/libsync_core.a)
    else
      sync_link=(.lake/build/lib/libsync_core.a)
    fi
  fi
  local -a core_link=()
  if [ -f "leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export" ]; then
    core_link=(leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export)
  fi
  if [ "$use_probe" = yes ]; then
    build_probe
    bounded_build lake env leanc -o "$exe" "$c" "$tmp/mpscHandoffProbe.o" \
      -L .lake/build/lib .lake/build/lib/libleanin_LeanIn.a "${core_link[@]}" "${mpsc_link[@]}" "${sync_link[@]}" .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv \
      >"$tmp/$module.link.log" 2>&1 ||
      setup_error "the $module caller did not link" "$(tail -n 30 "$tmp/$module.link.log")"
  else
    bounded_build lake env leanc -o "$exe" "$c" \
      -L .lake/build/lib .lake/build/lib/libleanin_LeanIn.a "${core_link[@]}" "${mpsc_link[@]}" "${sync_link[@]}" .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv \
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
# MH2 — Blocking producer park and cancellation on full
# =====================================================================================================

mh2_source() {
  cat >"$tmp/MpscHandoffMH2.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff

namespace MpscHandoffMH2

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

private inductive ProducerResult where
  | offer (o : OfferOutcome)
  | cancelled

private def producerText : ProducerResult → String
  | .offer o => offerText o
  | .cancelled => "cancelled"

private partial def waitTaskResult {α : Type} (t : LeanIn.Task.Task α) (fuel : Nat) : IO α := do
  match ← LeanIn.Task.Join.value? t.cell with
  | some v => pure v
  | none =>
    if fuel == 0 then
      throw (IO.userError "mh2: a producer task did not settle within the bound")
    else
      IO.sleep 1
      waitTaskResult t (fuel - 1)

private partial def waitWaiterAtLeast (q : @& Mpsc) (want : UInt64) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.dataWaiterCount q
  if n >= want then pure n
  else if fuel == 0 then
    throw (IO.userError s!"mh2: dataWaiterCount did not reach {want} within the bound (last {n})")
  else
    IO.sleep 1
    waitWaiterAtLeast q want (fuel - 1)

private partial def waitWaiterZero (q : @& Mpsc) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.dataWaiterCount q
  if n == 0 then pure 0
  else if fuel == 0 then pure n
  else
    IO.sleep 1
    waitWaiterZero q (fuel - 1)

private def offerBlocking (q : @& Mpsc) (v : Nat) : LeanIn.Task.Async ProducerResult := do
  let o ← Mpsc.offer q v
  return .offer o

private def takeBatch (q : @& Mpsc) (max : Nat) : IO (String × List Nat) := do
  match ← Mpsc.takeDataBatch (α := Nat) q max with
  | .batch items => pure ("batch", items)
  | .empty => pure ("empty", [])
  | .closed => pure ("closed", [])

private def ownerBody (e : Runtime.Executor 256) : IO String := do
  let q1 ← Mpsc.new 2 2
  let _ ← Mpsc.tryOffer q1 (10 : Nat)
  let _ ← Mpsc.tryOffer q1 (20 : Nat)
  let h1 ← Runtime.spawnShared e (offerBlocking q1 30)
  let cancelParkedCount ← waitWaiterAtLeast q1 1 60000
  LeanIn.Task.Task.cancel h1 (Runtime.sharedPush e) .cancelled
  let cancelRes ← waitTaskResult h1 60000
  let _ ← waitWaiterZero q1 60000
  let cancelDataCount ← Mpsc.dataCount q1
  let (_, cancelDrained) ← takeBatch q1 8
  let _ ← Mpsc.settleInFlight q1 2

  let q2 ← Mpsc.new 2 2
  let _ ← Mpsc.tryOffer q2 (40 : Nat)
  let _ ← Mpsc.tryOffer q2 (50 : Nat)
  let h2 ← Runtime.spawnShared e (offerBlocking q2 60)
  let wakeParkedCount ← waitWaiterAtLeast q2 1 60000
  let (_, _firstTake) ← takeBatch q2 1
  let _ ← Mpsc.settleInFlight q2 1
  let wakeRes ← waitTaskResult h2 60000
  let wakeWaiterAfter ← Mpsc.dataWaiterCount q2
  let (_, wakeDrained) ← takeBatch q2 8
  let _ ← Mpsc.settleInFlight q2 wakeDrained.length

  let q3 ← Mpsc.new 1 2
  let _ ← Mpsc.tryOffer q3 (70 : Nat)
  let h3 ← Runtime.spawnShared e (offerBlocking q3 80)
  let soleParkedCount ← waitWaiterAtLeast q3 1 60000
  LeanIn.Task.Task.cancel h3 (Runtime.sharedPush e) .cancelled
  let soleCancelRes ← waitTaskResult h3 60000
  let _ ← waitWaiterZero q3 60000
  let (soleTakeOutcome, soleTakeItems) ← takeBatch q3 8
  let _ ← Mpsc.settleInFlight q3 1
  let soleNewOutcome ← Mpsc.tryOffer q3 (90 : Nat)
  let (_, soleDrained) ← takeBatch q3 8
  let _ ← Mpsc.settleInFlight q3 soleDrained.length
  let soleCanceledSeen := ((soleTakeItems ++ soleDrained).filter (fun v => v == 80)).length

  let q4 ← Mpsc.new 1 2
  let _ ← Mpsc.tryOffer q4 (100 : Nat)
  let h4 ← Runtime.spawnShared e (offerBlocking q4 110)
  let destroyParkedCount ← waitWaiterAtLeast q4 1 60000
  Mpsc.destroy q4
  let destroyRes ← waitTaskResult h4 60000
  let destroyWaiterAfter ← waitWaiterZero q4 60000
  let destroyLateOutcome ← Mpsc.tryOffer q4 (120 : Nat)
  let countsBefore ← do
    let dc ← Mpsc.dataCount q4
    let inf ← Mpsc.inFlight q4
    pure (dc, inf)
  let destroySecond ←
    try
      Mpsc.destroy q4
      let countsAfter ← do
        let dc ← Mpsc.dataCount q4
        let inf ← Mpsc.inFlight q4
        pure (dc, inf)
      pure (if countsBefore == countsAfter then "ok" else "bad")
    catch _ => pure "bad"

  return (s!"mh|scenario=MH2" ++
    s!"|cancelParkedCount={u cancelParkedCount}|cancelOutcome={producerText cancelRes}" ++
    s!"|cancelDataCount={u cancelDataCount}|cancelDrained={seqText cancelDrained}" ++
    s!"|wakeParkedCount={u wakeParkedCount}|wakeOutcome={producerText wakeRes}" ++
    s!"|wakeDrained={seqText wakeDrained}|wakeWaiterAfter={u wakeWaiterAfter}" ++
    s!"|soleParkedCount={u soleParkedCount}|soleCancelOutcome={producerText soleCancelRes}" ++
    s!"|soleTakeOutcome={soleTakeOutcome}|soleNewOutcome={offerText soleNewOutcome}" ++
    s!"|soleDrained={seqText soleDrained}|soleCanceledSeen={toString soleCanceledSeen}" ++
    s!"|destroyParkedCount={u destroyParkedCount}|destroyOutcome={producerText destroyRes}" ++
    s!"|destroyWaiterAfter={u destroyWaiterAfter}|destroyLateOutcome={offerText destroyLateOutcome}" ++
    s!"|destroySecond={destroySecond}|done=1")

end MpscHandoffMH2

public def main (_args : List String) : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let record ← Runtime.runFresh e (LeanIn.Task.Async.ofIO (MpscHandoffMH2.ownerBody e))
  IO.println record
  (← IO.getStdout).flush
  carriers.stop
  carriers.join
  return 0
LEAN
}

check_mh2() {
  local rec="$1" key n
  require_mh_fields "$rec" \
    "scenario cancelParkedCount cancelOutcome cancelDataCount cancelDrained wakeParkedCount wakeOutcome wakeDrained wakeWaiterAfter soleParkedCount soleCancelOutcome soleTakeOutcome soleNewOutcome soleDrained soleCanceledSeen destroyParkedCount destroyOutcome destroyWaiterAfter destroyLateOutcome destroySecond done"
  require_numeric_fields_except "$rec" \
    scenario cancelOutcome wakeOutcome soleCancelOutcome soleTakeOutcome soleNewOutcome destroyOutcome destroyLateOutcome destroySecond \
    cancelDrained wakeDrained soleDrained

  require_one_of "$rec" cancelOutcome "accepted full closed cancelled"
  require_one_of "$rec" wakeOutcome "accepted full closed"
  require_one_of "$rec" soleCancelOutcome "accepted full closed cancelled"
  require_one_of "$rec" soleTakeOutcome "batch empty closed"
  require_one_of "$rec" soleNewOutcome "accepted full closed"
  require_one_of "$rec" destroyOutcome "accepted full closed"
  require_one_of "$rec" destroyLateOutcome "accepted full closed"
  require_one_of "$rec" destroySecond "ok bad"

  for key in cancelParkedCount wakeParkedCount soleParkedCount destroyParkedCount; do
    n="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
    is_nat "$n" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
    [ $((10#$n)) -ge 1 ] || setup_error "$scenario staged premise $key=$n, expected at least 1" "record: [$rec]"
  done

  check_fields "$rec" assert \
    scenario=MH2 \
    cancelOutcome=cancelled cancelDataCount=2 \
    wakeOutcome=accepted wakeWaiterAfter=0 \
    soleCancelOutcome=cancelled soleTakeOutcome=batch soleNewOutcome=accepted \
    soleCanceledSeen=0 \
    destroyOutcome=closed destroyWaiterAfter=0 destroyLateOutcome=closed destroySecond=ok \
    done=1
  seq_is "$rec" cancelDrained "10 20"
  seq_is "$rec" wakeDrained "50 60"
  seq_is "$rec" soleDrained "90"

  printf 'mpsc-handoff-contract|MH2|parked=4|cancel=1|wake=accepted|sole=90|destroy=closed|done=1\n'
}

# =====================================================================================================
# MH3 — Shared-to-pinned owner wake through WakeTarget, coalescing, and no lost wakeup
# =====================================================================================================

mh3_source() {
  cat >"$tmp/MpscHandoffMH3.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff

namespace MpscHandoffMH3

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def seqText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

private def ownerReadyText : OwnerReady → String
  | .work => "work"
  | .sealed => "sealed"
  | .closed => "closed"

private inductive ProducerResult where
  | offer (o : OfferOutcome)
  | cancelled

private structure RouteLog where
  pushCount : Std.Mutex Nat
  fallbackCount : Std.Mutex Nat
  items : Std.Mutex (List LeanIn.Task.Item)

private def newRouteLog : IO RouteLog := do
  let pushCount ← Std.Mutex.new (0 : Nat)
  let fallbackCount ← Std.Mutex.new (0 : Nat)
  let items ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  pure { pushCount := pushCount, fallbackCount := fallbackCount, items := items }

private def logPush (log : RouteLog) (item : LeanIn.Task.Item) : BaseIO Unit := do
  log.pushCount.atomically do modify (fun n => n + 1)
  log.items.atomically do modify (fun xs => xs ++ [item])

private def logFallback (log : RouteLog) (item : LeanIn.Task.Item) : BaseIO Unit := do
  let _ := item
  log.fallbackCount.atomically do modify (fun n => n + 1)

private def countingForwardPush (log : RouteLog)
    (real : LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission) :
    LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
  fun item => do
    logPush log item
    real item

private def delayingPush (log : RouteLog) :
    LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
  fun item => do
    logPush log item
    pure .accepted

private def refusingPush (log : RouteLog) :
    LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
  fun item => do
    logPush log item
    pure .refused

private def fallbackOf (log : RouteLog) : LeanIn.Task.Item → BaseIO Unit :=
  fun item => logFallback log item

private def pushCountOf (log : RouteLog) : IO Nat :=
  log.pushCount.atomically do pure (← get)

private def fallbackCountOf (log : RouteLog) : IO Nat :=
  log.fallbackCount.atomically do pure (← get)

private def recordedItems (log : RouteLog) : IO (List LeanIn.Task.Item) :=
  log.items.atomically do pure (← get)

private def readNatCell (cell : Std.Mutex Nat) : IO Nat :=
  cell.atomically do pure (← get)

private def setNatCell (cell : Std.Mutex Nat) (v : Nat) : IO Unit :=
  cell.atomically do set v

private partial def waitTaskResult {α : Type} (t : LeanIn.Task.Task α) (fuel : Nat) : IO α := do
  match ← LeanIn.Task.Join.value? t.cell with
  | some v => pure v
  | none =>
    if fuel == 0 then
      throw (IO.userError "mh3: a producer task did not settle within the bound")
    else
      IO.sleep 1
      waitTaskResult t (fuel - 1)

private partial def waitArmedLoop (q : @& Mpsc) (fuel : Nat) : IO Bool := do
  let a ← Mpsc.ownerArmed q
  if a then pure true
  else if fuel == 0 then pure false
  else
    IO.sleep 1
    waitArmedLoop q (fuel - 1)

private def ownerArmedNatIO (q : @& Mpsc) : IO Nat := do
  let a ← Mpsc.ownerArmed q
  pure (if a then 1 else 0)

private def ownerWakeRefusedNatIO (q : @& Mpsc) : IO Nat := do
  let n ← Mpsc.ownerWakeRefusedCount q
  pure n.toNat

private def tryOfferA {α : Type} (q : @& Mpsc) (item : α) : LeanIn.Task.Async OfferOutcome :=
  ⟨fun k ctx => do
      let o ← Mpsc.tryOffer q item
      k o ctx⟩

private def waitArmedA (q : @& Mpsc) (fuel : Nat) : LeanIn.Task.Async Bool :=
  ⟨fun k ctx => do
      let a ← waitArmedLoop q fuel
      k a ctx⟩

private def setCellA (cell : Std.Mutex Nat) (v : Nat) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
      setNatCell cell v
      k () ctx⟩

private def getLogItemsA (log : RouteLog) : LeanIn.Task.Async (List LeanIn.Task.Item) :=
  ⟨fun k ctx => do
      let xs ← recordedItems log
      k xs ctx⟩

private def pushRealA (real : LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission)
    (item : LeanIn.Task.Item) : LeanIn.Task.Async LeanIn.Sched.Executor.PinnedAdmission :=
  ⟨fun k ctx => do
      let r ← real item
      k r ctx⟩

private def destroyA (q : @& Mpsc) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
      Mpsc.destroy q
      k () ctx⟩

private def stopA (e : Runtime.Executor 256) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
      LeanIn.Sched.Executor.stop e
      k () ctx⟩

private def ioA {α : Type} (act : IO α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
      let v ← act
      k v ctx⟩

private def captureCtx : LeanIn.Task.Async LeanIn.Task.Ctx :=
  ⟨fun k ctx => k ctx ctx⟩

private def takeBatch (q : @& Mpsc) (max : Nat) : IO (String × List Nat) := do
  match ← Mpsc.takeDataBatch (α := Nat) q max with
  | .batch items => pure ("batch", items)
  | .empty => pure ("empty", [])
  | .closed => pure ("closed", [])

private def settleIO (q : @& Mpsc) (n : Nat) : IO Unit := do
  let _ ← Mpsc.settleInFlight q n
  pure ()

private def attemptSharedAttach (q : @& Mpsc) (log : RouteLog) : IO (Nat × Nat) := do
  try
    Mpsc.attachOwner q (WakeTarget.shared (fallbackOf log))
    pure (0, 0)
  catch err =>
    let msg := toString err
    let names :=
      if msg.contains "owner route" && msg.contains "fallback" && msg.contains "never stored" then 1 else 0
    pure (1, names)

private def attemptDuplicateAttach (q : @& Mpsc) (log1 log2 : RouteLog) : IO (Nat × Nat) := do
  Mpsc.attachOwner q (WakeTarget.owner (delayingPush log1) (fallbackOf log1))
  try
    Mpsc.attachOwner q (WakeTarget.owner (delayingPush log2) (fallbackOf log2))
    pure (0, 0)
  catch err =>
    let msg := toString err
    let names := if msg.contains "duplicate" && msg.contains "already attached" then 1 else 0
    pure (1, names)

private def preProducer (q : @& Mpsc) : LeanIn.Task.Async ProducerResult := do
  let o ← Mpsc.offer q 101
  return .offer o

private def armProducer (q : @& Mpsc) (log : RouteLog) (armedObs : Std.Mutex Nat)
    (real : LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission) :
    LeanIn.Task.Async (List OfferOutcome) := do
  let armed ← waitArmedA q 60000
  if armed then
    let _ ← setCellA armedObs 1
    let o1 ← tryOfferA q 201
    let o2 ← tryOfferA q 202
    let o3 ← tryOfferA q 203
    let o4 ← tryOfferA q 204
    let items ← getLogItemsA log
    match items with
    | item :: _ =>
        let _ ← pushRealA real item
        pure ()
    | [] => pure ()
    return [o1, o2, o3, o4]
  else
    return []

private def destroyProducer (q : @& Mpsc) : LeanIn.Task.Async Unit := do
  let armed ← waitArmedA q 60000
  if armed then
    let _ ← destroyA q
    pure ()
  else
    pure ()

private def refuseProducer (e : Runtime.Executor 256) (q : @& Mpsc) :
    LeanIn.Task.Async Unit := do
  let armed ← waitArmedA q 60000
  if armed then
    let _ ← Mpsc.offer q 301
    let _ ← stopA e
    pure ()
  else
    let _ ← stopA e
    pure ()

private def ownerProgram (e : Runtime.Executor 256) : LeanIn.Task.Async String := do
  let ctx0 ← captureCtx
  let target := WakeTarget.ofCtx ctx0
  let attachRoute := if target.ownerPush.isSome then "ownerPush" else "absent"
  let ownerWorker := match ctx0.worker? with
    | some n => n
    | none => 9999
  let ownerToken := match ctx0.executorToken with
    | some tok =>
        if LeanIn.Sched.Executor.OwnerToken.same tok (LeanIn.Sched.Executor.ownerToken e) then
          "matched"
        else
          "mismatch"
    | none => "mismatch"
  let realPush ← ioA
    (match target.ownerPush with
      | some push => pure push
      | none => throw (IO.userError "mh3 setup: the owner context has no ownerPush"))

  let logShared ← ioA newRouteLog
  let qAttachShared ← ioA (Mpsc.new 2 2)
  let (attachSharedRefused, attachSharedNamesRoute) ←
    ioA (attemptSharedAttach qAttachShared logShared)
  let logDup1 ← ioA newRouteLog
  let logDup2 ← ioA newRouteLog
  let qDup ← ioA (Mpsc.new 2 2)
  let (attachDuplicateRefused, attachDuplicateNamesDuplicate) ←
    ioA (attemptDuplicateAttach qDup logDup1 logDup2)

  let qPre ← ioA (Mpsc.new 2 2)
  let logPre ← ioA newRouteLog
  let _ ← ioA (Mpsc.attachOwner qPre
    (WakeTarget.owner (countingForwardPush logPre realPush) (fallbackOf logPre)))
  let preArmArmedBefore ← ioA (ownerArmedNatIO qPre)
  let hPre ← ioA (Runtime.spawnShared e (preProducer qPre))
  let preRes ← ioA (waitTaskResult hPre 60000)
  let preAccepted := match preRes with
    | .offer .accepted => true
    | _ => false
  let preArmResult ← if preAccepted then
      let r ← Mpsc.awaitOwner qPre
      pure (ownerReadyText r)
    else
      pure "closed"
  let preArmDrained ← if preAccepted then
      let (_, items) ← ioA (takeBatch qPre 8)
      let _ ← ioA (settleIO qPre items.length)
      pure items
    else
      pure ([] : List Nat)
  let preArmWakeCalls ← ioA (pushCountOf logPre)

  let qArm ← ioA (Mpsc.new 4 2)
  let logArm ← ioA newRouteLog
  let armedObs ← ioA (Std.Mutex.new (0 : Nat))
  let _ ← ioA (Mpsc.attachOwner qArm
    (WakeTarget.owner (delayingPush logArm) (fallbackOf logArm)))
  let _hArm ← ioA (Runtime.spawnShared e (armProducer qArm logArm armedObs realPush))
  let _ ← Mpsc.awaitOwner qArm
  let ctxAfter ← captureCtx
  let armOwnerWorker := match ctxAfter.worker? with
    | some n => n
    | none => 9999
  let armOwnerToken := match ctxAfter.executorToken, ctx0.executorToken with
    | some a, some b =>
        if LeanIn.Sched.Executor.OwnerToken.same a b then "matched" else "mismatch"
    | _, _ => "mismatch"
  let _ ← ioA (waitTaskResult _hArm 60000)
  let armArmedBefore ← ioA (readNatCell armedObs)
  let armPushCalls ← ioA (pushCountOf logArm)
  let (_, armDrained) ← ioA (takeBatch qArm 8)
  let _ ← ioA (settleIO qArm armDrained.length)

  let qD ← ioA (Mpsc.new 2 2)
  let logD ← ioA newRouteLog
  let _ ← ioA (Mpsc.attachOwner qD
    (WakeTarget.owner (countingForwardPush logD realPush) (fallbackOf logD)))
  let hD ← ioA (Runtime.spawnShared e (destroyProducer qD))
  let destroyOwner ← Mpsc.awaitOwner qD
  let destroyOwnerResult := ownerReadyText destroyOwner
  let _ ← ioA (waitTaskResult hD 60000)
  let destroyWakeCalls ← ioA (pushCountOf logD)

  let qR ← ioA (Mpsc.new 2 2)
  let logR ← ioA newRouteLog
  let _ ← ioA (Mpsc.attachOwner qR
    (WakeTarget.owner (refusingPush logR) (fallbackOf logR)))
  let _hR ← ioA (Runtime.spawnShared e (refuseProducer e qR))
  let refusedOwner ← Mpsc.awaitOwner qR
  let refusedOwnerResult := ownerReadyText refusedOwner
  let refusedWakeCalls ← ioA (pushCountOf logR)
  let refusedFallbackCalls ← ioA (fallbackCountOf logR)
  let refusedCount ← ioA (ownerWakeRefusedNatIO qR)

  return s!"mh|scenario=MH3" ++
    s!"|ownerWorker={ownerWorker}|ownerToken={ownerToken}|attachRoute={attachRoute}" ++
    s!"|preArmArmedBefore={preArmArmedBefore}|preArmWakeCalls={preArmWakeCalls}" ++
    s!"|preArmResult={preArmResult}|preArmDrained={seqText preArmDrained}" ++
    s!"|armArmedBefore={armArmedBefore}|armPushCalls={armPushCalls}" ++
    s!"|armDrained={seqText armDrained}|armOwnerWorker={armOwnerWorker}|armOwnerToken={armOwnerToken}" ++
    s!"|destroyWakeCalls={destroyWakeCalls}|destroyOwnerResult={destroyOwnerResult}" ++
    s!"|refusedWakeCalls={refusedWakeCalls}|refusedFallbackCalls={refusedFallbackCalls}" ++
    s!"|refusedCount={refusedCount}|refusedOwnerResult={refusedOwnerResult}" ++
    s!"|attachSharedRefused={attachSharedRefused}|attachSharedNamesRoute={attachSharedNamesRoute}" ++
    s!"|attachDuplicateRefused={attachDuplicateRefused}|attachDuplicateNamesDuplicate={attachDuplicateNamesDuplicate}" ++
    s!"|done=1"

end MpscHandoffMH3

public def main (_args : List String) : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let record ← Runtime.runFresh e (MpscHandoffMH3.ownerProgram e)
  IO.println record
  (← IO.getStdout).flush
  carriers.stop
  carriers.join
  return 0
LEAN
}

check_mh3() {
  local rec="$1"
  require_mh_fields "$rec" \
    "scenario ownerWorker ownerToken attachRoute preArmArmedBefore preArmWakeCalls preArmResult preArmDrained armArmedBefore armPushCalls armDrained armOwnerWorker armOwnerToken destroyWakeCalls destroyOwnerResult refusedWakeCalls refusedFallbackCalls refusedCount refusedOwnerResult attachSharedRefused attachSharedNamesRoute attachDuplicateRefused attachDuplicateNamesDuplicate done"
  require_numeric_fields_except "$rec" \
    scenario ownerWorker preArmArmedBefore preArmWakeCalls armArmedBefore armPushCalls armOwnerWorker destroyWakeCalls refusedWakeCalls refusedFallbackCalls refusedCount attachSharedRefused attachSharedNamesRoute attachDuplicateRefused attachDuplicateNamesDuplicate done \
    ownerToken attachRoute preArmResult preArmDrained armDrained armOwnerToken destroyOwnerResult refusedOwnerResult

  require_one_of "$rec" ownerToken "matched mismatch"
  require_one_of "$rec" attachRoute "ownerPush absent"
  require_one_of "$rec" preArmResult "work sealed closed"
  require_one_of "$rec" armOwnerToken "matched mismatch"
  require_one_of "$rec" destroyOwnerResult "work sealed closed"
  require_one_of "$rec" refusedOwnerResult "work sealed closed"
  require_one_of "$rec" attachSharedRefused "0 1"
  require_one_of "$rec" attachSharedNamesRoute "0 1"
  require_one_of "$rec" attachDuplicateRefused "0 1"
  require_one_of "$rec" attachDuplicateNamesDuplicate "0 1"

  check_fields "$rec" premise \
    ownerWorker=0 ownerToken=matched attachRoute=ownerPush \
    preArmArmedBefore=0 armArmedBefore=1

  check_fields "$rec" assert \
    scenario=MH3 \
    preArmWakeCalls=0 preArmResult=work \
    armPushCalls=1 armOwnerWorker=0 armOwnerToken=matched \
    destroyWakeCalls=1 destroyOwnerResult=closed \
    refusedWakeCalls=1 refusedFallbackCalls=0 refusedCount=1 refusedOwnerResult=closed \
    attachSharedRefused=1 attachSharedNamesRoute=1 \
    attachDuplicateRefused=1 attachDuplicateNamesDuplicate=1 \
    done=1
  seq_is "$rec" preArmDrained "101"
  seq_is "$rec" armDrained "201 202 203 204"

  printf 'mpsc-handoff-contract|MH3|wake=coalesced|owner=worker0|noFallback=1|done=1\n'
}

# =====================================================================================================
# MH4 — Typed close, drain-before-exit, and accepted-item settlement
# =====================================================================================================

mh4_source() {
  cat >"$tmp/MpscHandoffMH4.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff

namespace MpscHandoffMH4

private def u (x : UInt64) : String := toString x.toNat

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def phaseText : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def finishText : FinishOutcome → String
  | .settled => "settled"
  | .notSealed => "notSealed"
  | .blocked => "blocked"

private def ownerReadyText : OwnerReady → String
  | .work => "work"
  | .sealed => "sealed"
  | .closed => "closed"

private def boolText (b : Bool) : String :=
  if b then "true" else "false"

private inductive ProducerResult where
  | offer (o : OfferOutcome)
  | cancelled

private def producerText : ProducerResult → String
  | .offer o => offerText o
  | .cancelled => "cancelled"

private partial def waitTaskResult {α : Type} (t : LeanIn.Task.Task α) (fuel : Nat) : IO α := do
  match ← LeanIn.Task.Join.value? t.cell with
  | some v => pure v
  | none =>
    if fuel == 0 then
      throw (IO.userError "mh4: a producer task did not settle within the bound")
    else
      IO.sleep 1
      waitTaskResult t (fuel - 1)

private partial def waitDataWaiterAtLeast (q : @& Mpsc) (want : UInt64) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.dataWaiterCount q
  if n >= want then pure n
  else if fuel == 0 then
    throw (IO.userError s!"mh4: dataWaiterCount did not reach {want} within the bound (last {n})")
  else
    IO.sleep 1
    waitDataWaiterAtLeast q want (fuel - 1)

private partial def waitControlWaiterAtLeast (q : @& Mpsc) (want : UInt64) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.controlWaiterCount q
  if n >= want then pure n
  else if fuel == 0 then
    throw (IO.userError s!"mh4: controlWaiterCount did not reach {want} within the bound (last {n})")
  else
    IO.sleep 1
    waitControlWaiterAtLeast q want (fuel - 1)

private def offerDataProducer (q : @& Mpsc) (v : Nat) : LeanIn.Task.Async ProducerResult := do
  let o ← Mpsc.offer q v
  return .offer o

private def offerControlProducer (q : @& Mpsc) (v : Nat) : LeanIn.Task.Async ProducerResult := do
  let o ← Mpsc.offerControl q v
  return .offer o

private def ioA {α : Type} (act : IO α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
      let v ← act
      k v ctx⟩

private def dummyOwnerPush (_ : LeanIn.Task.Item) : BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
  pure .accepted

private def dummyFallback (_ : LeanIn.Task.Item) : BaseIO Unit :=
  pure ()

private def phaseIO (q : @& Mpsc) : IO String := do
  let p ← Mpsc.phase q
  pure (phaseText p)

private def finishIO (q : @& Mpsc) : IO String := do
  let f ← Mpsc.finish q
  pure (finishText f)

private def drainSettledIO (q : @& Mpsc) : IO Bool := do
  let b ← Mpsc.drainSettled q
  pure b

private def dataCountIO (q : @& Mpsc) : IO UInt64 := do
  pure (← Mpsc.dataCount q)

private def controlCountIO (q : @& Mpsc) : IO UInt64 := do
  pure (← Mpsc.controlCount q)

private def dataWaiterCountIO (q : @& Mpsc) : IO UInt64 := do
  pure (← Mpsc.dataWaiterCount q)

private def controlWaiterCountIO (q : @& Mpsc) : IO UInt64 := do
  pure (← Mpsc.controlWaiterCount q)

private def offerIO (q : @& Mpsc) (v : Nat) : IO String := do
  let o ← Mpsc.tryOffer q v
  pure (offerText o)

private def offerControlIO (q : @& Mpsc) (v : Nat) : IO String := do
  let o ← Mpsc.tryOfferControl q v
  pure (offerText o)

private def sealDataIO (q : @& Mpsc) : IO Unit := Mpsc.sealData q

private def sealControlIO (q : @& Mpsc) : IO Unit := Mpsc.sealControl q

private def destroyIO (q : @& Mpsc) : IO Unit := Mpsc.destroy q

private def destroySecondIO (q : @& Mpsc) : IO String := do
  try
    Mpsc.destroy q
    pure "ok"
  catch _ =>
    pure "bad"

private def takeDataOne (q : @& Mpsc) (max : Nat) : IO String := do
  match ← Mpsc.takeDataBatch (α := Nat) q max with
  | .batch items =>
      if items.isEmpty then pure "none"
      else pure (String.intercalate "," (items.map toString))
  | .empty => pure "empty"
  | .closed => pure "closed"

private def takeControlOne (q : @& Mpsc) : IO String := do
  match ← Mpsc.takeControl (γ := Nat) q with
  | .item v => pure (toString v)
  | .empty => pure "empty"
  | .closed => pure "closed"

private def settleIO (q : @& Mpsc) (n : Nat) : IO Unit := do
  let _ ← Mpsc.settleInFlight q n
  pure ()

private def inFlightIO (q : @& Mpsc) : IO UInt64 := do
  pure (← Mpsc.inFlight q)

private def settleInFlightIO (q : @& Mpsc) (n : Nat) : IO UInt64 := do
  let remaining ← Mpsc.settleInFlight q n
  pure remaining

private def premiseEq (what got want : String) : IO Unit := do
  if got != want then
    throw (IO.userError s!"mh4: staged premise {what}={got}, expected {want}")
  pure ()

private def ownerProgram (e : Runtime.Executor 256) : LeanIn.Task.Async String := do
  let q ← ioA (Mpsc.new 2 2)
  ioA (Mpsc.attachOwner q (WakeTarget.owner dummyOwnerPush dummyFallback))

  let initPhase ← ioA (phaseIO q)
  let _ ← ioA (offerIO q 10)
  let _ ← ioA (offerIO q 20)
  let _ ← ioA (offerControlIO q 100)
  let _ ← ioA (offerControlIO q 200)
  let dataCountInitial ← ioA (dataCountIO q)
  let controlCountInitial ← ioA (controlCountIO q)
  let dataFullOutcome ← ioA (offerIO q 30)
  let controlFullOutcome ← ioA (offerControlIO q 300)

  let hData ← ioA (Runtime.spawnShared e (offerDataProducer q 30))
  let hControl ← ioA (Runtime.spawnShared e (offerControlProducer q 300))
  let dataParkedCount ← ioA (waitDataWaiterAtLeast q 1 60000)
  let controlParkedCount ← ioA (waitControlWaiterAtLeast q 1 60000)

  ioA (sealDataIO q)
  let sealDataPhase ← ioA (phaseIO q)
  let dataRes ← ioA (waitTaskResult hData 60000)
  let dataWaiterAfterSeal ← ioA (dataWaiterCountIO q)
  let controlWaiterAfterDataSeal ← ioA (controlWaiterCountIO q)
  let dataAfterSealOutcome ← ioA (offerIO q 30)
  let finishAfterDataSeal ← ioA (finishIO q)
  let awaitAfterDataSealR ← Mpsc.awaitOwner q
  let awaitAfterDataSeal := ownerReadyText awaitAfterDataSealR

  ioA (sealControlIO q)
  let sealControlPhase ← ioA (phaseIO q)
  let controlRes ← ioA (waitTaskResult hControl 60000)
  let controlWaiterAfterSeal ← ioA (controlWaiterCountIO q)
  let controlAfterSealOutcome ← ioA (offerControlIO q 400)
  let drainSettledAfterBothSealB ← ioA (drainSettledIO q)
  let drainSettledAfterBothSeal := boolText drainSettledAfterBothSealB
  let finishAfterBothSeal ← ioA (finishIO q)

  let firstDataBatch ← ioA (takeDataOne q 1)
  ioA (settleIO q 1)
  let secondDataBatch ← ioA (takeDataOne q 1)
  ioA (settleIO q 1)
  let firstControlItem ← ioA (takeControlOne q)
  ioA (settleIO q 1)
  let secondControlItem ← ioA (takeControlOne q)
  let drainSettledWithInFlightB ← ioA (drainSettledIO q)
  let drainSettledWithInFlight := boolText drainSettledWithInFlightB
  let finishWithInFlight ← ioA (finishIO q)
  ioA (settleIO q 1)
  let drainSettledFinalB ← ioA (drainSettledIO q)
  let drainSettledFinal := boolText drainSettledFinalB

  let awaitBeforeFinishR ← Mpsc.awaitOwner q
  let awaitBeforeFinish := ownerReadyText awaitBeforeFinishR
  let finishFinal ← ioA (finishIO q)
  let phaseFinal ← ioA (phaseIO q)
  let finishRepeat ← ioA (finishIO q)
  let awaitAfterFinishR ← Mpsc.awaitOwner q
  let awaitAfterFinish := ownerReadyText awaitAfterFinishR
  let lateDataOutcome ← ioA (offerIO q 50)
  let lateControlOutcome ← ioA (offerControlIO q 500)

  let qD ← ioA (Mpsc.new 1 1)
  let _ ← ioA (offerControlIO qD 700)
  let hDestroyControl ← ioA (Runtime.spawnShared e (offerControlProducer qD 800))
  let destroyControlParkedCount ← ioA (waitControlWaiterAtLeast qD 1 60000)
  ioA (destroyIO qD)
  let destroyControlRes ← ioA (waitTaskResult hDestroyControl 60000)
  let controlWaiterAfterDestroy ← ioA (controlWaiterCountIO qD)
  let destroyPhase ← ioA (phaseIO qD)
  let destroyLateOutcome ← ioA (offerControlIO qD 900)
  let destroySecond ← ioA (destroySecondIO qD)

  let qI ← ioA (Mpsc.new 2 2)
  let _ ← ioA (offerIO qI 10)
  let _ ← ioA (offerIO qI 20)
  let destroyInflightBatch ← ioA (takeDataOne qI 2)
  let inflightAfterTake ← ioA (inFlightIO qI)
  let dataCountAfterTake ← ioA (dataCountIO qI)
  ioA (premiseEq "destroyInflightBatch" destroyInflightBatch "10,20")
  ioA (premiseEq "inflightAfterTake" (u inflightAfterTake) "2")
  ioA (premiseEq "dataCountAfterTake" (u dataCountAfterTake) "0")
  ioA (destroyIO qI)
  let destroyInflightPhase ← ioA (phaseIO qI)
  let drainSettledAfterDestroyInFlightB ← ioA (drainSettledIO qI)
  let drainSettledAfterDestroyInFlight := boolText drainSettledAfterDestroyInFlightB
  let finishAfterDestroyInFlight ← ioA (finishIO qI)
  let inflightAfterDestroySettle ← ioA (settleInFlightIO qI 2)
  ioA (premiseEq "inflightAfterDestroySettle" (u inflightAfterDestroySettle) "0")
  let drainSettledAfterDestroySettledB ← ioA (drainSettledIO qI)
  let drainSettledAfterDestroySettled := boolText drainSettledAfterDestroySettledB
  let finishAfterDestroySettled ← ioA (finishIO qI)
  let finishAfterDestroyRepeat ← ioA (finishIO qI)
  let phaseAfterDestroySettled ← ioA (phaseIO qI)
  ioA (premiseEq "phaseAfterDestroySettled" phaseAfterDestroySettled "closed")

  return s!"mh|scenario=MH4" ++
    s!"|initPhase={initPhase}" ++
    s!"|dataCountInitial={u dataCountInitial}|controlCountInitial={u controlCountInitial}" ++
    s!"|dataFullOutcome={dataFullOutcome}|controlFullOutcome={controlFullOutcome}" ++
    s!"|dataParkedCount={u dataParkedCount}|controlParkedCount={u controlParkedCount}" ++
    s!"|sealDataPhase={sealDataPhase}|dataSealParkedOutcome={producerText dataRes}" ++
    s!"|dataWaiterAfterSeal={u dataWaiterAfterSeal}" ++
    s!"|controlWaiterAfterDataSeal={u controlWaiterAfterDataSeal}" ++
    s!"|dataAfterSealOutcome={dataAfterSealOutcome}" ++
    s!"|finishAfterDataSeal={finishAfterDataSeal}|awaitAfterDataSeal={awaitAfterDataSeal}" ++
    s!"|sealControlPhase={sealControlPhase}|controlSealParkedOutcome={producerText controlRes}" ++
    s!"|controlWaiterAfterSeal={u controlWaiterAfterSeal}" ++
    s!"|controlAfterSealOutcome={controlAfterSealOutcome}" ++
    s!"|drainSettledAfterBothSeal={drainSettledAfterBothSeal}" ++
    s!"|finishAfterBothSeal={finishAfterBothSeal}" ++
    s!"|firstDataBatch={firstDataBatch}|secondDataBatch={secondDataBatch}" ++
    s!"|firstControlItem={firstControlItem}|secondControlItem={secondControlItem}" ++
    s!"|drainSettledWithInFlight={drainSettledWithInFlight}" ++
    s!"|finishWithInFlight={finishWithInFlight}|drainSettledFinal={drainSettledFinal}" ++
    s!"|awaitBeforeFinish={awaitBeforeFinish}|finishFinal={finishFinal}" ++
    s!"|phaseFinal={phaseFinal}|finishRepeat={finishRepeat}" ++
    s!"|awaitAfterFinish={awaitAfterFinish}" ++
    s!"|lateDataOutcome={lateDataOutcome}|lateControlOutcome={lateControlOutcome}" ++
    s!"|destroyControlParkedCount={u destroyControlParkedCount}" ++
    s!"|destroyControlOutcome={producerText destroyControlRes}" ++
    s!"|controlWaiterAfterDestroy={u controlWaiterAfterDestroy}" ++
    s!"|destroyPhase={destroyPhase}|destroyLateOutcome={destroyLateOutcome}" ++
    s!"|destroySecond={destroySecond}" ++
    s!"|destroyInflightPhase={destroyInflightPhase}" ++
    s!"|drainSettledAfterDestroyInFlight={drainSettledAfterDestroyInFlight}" ++
    s!"|finishAfterDestroyInFlight={finishAfterDestroyInFlight}" ++
    s!"|drainSettledAfterDestroySettled={drainSettledAfterDestroySettled}" ++
    s!"|finishAfterDestroySettled={finishAfterDestroySettled}" ++
    s!"|finishAfterDestroyRepeat={finishAfterDestroyRepeat}" ++
    s!"|done=1"

end MpscHandoffMH4

public def main (_args : List String) : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let record ← Runtime.runFresh e (MpscHandoffMH4.ownerProgram e)
  IO.println record
  (← IO.getStdout).flush
  carriers.stop
  carriers.join
  return 0
LEAN
}

check_mh4() {
  local rec="$1" key n
  require_mh_fields "$rec" \
    "scenario initPhase dataCountInitial controlCountInitial dataFullOutcome controlFullOutcome dataParkedCount controlParkedCount sealDataPhase dataSealParkedOutcome dataWaiterAfterSeal controlWaiterAfterDataSeal dataAfterSealOutcome finishAfterDataSeal awaitAfterDataSeal sealControlPhase controlSealParkedOutcome controlWaiterAfterSeal controlAfterSealOutcome drainSettledAfterBothSeal finishAfterBothSeal firstDataBatch secondDataBatch firstControlItem secondControlItem drainSettledWithInFlight finishWithInFlight drainSettledFinal awaitBeforeFinish finishFinal phaseFinal finishRepeat awaitAfterFinish lateDataOutcome lateControlOutcome destroyControlParkedCount destroyControlOutcome controlWaiterAfterDestroy destroyPhase destroyLateOutcome destroySecond destroyInflightPhase drainSettledAfterDestroyInFlight finishAfterDestroyInFlight drainSettledAfterDestroySettled finishAfterDestroySettled finishAfterDestroyRepeat done"
  require_numeric_fields_except "$rec" \
    scenario done \
    initPhase sealDataPhase sealControlPhase phaseFinal destroyPhase \
    dataFullOutcome controlFullOutcome \
    dataSealParkedOutcome controlSealParkedOutcome destroyControlOutcome \
    dataAfterSealOutcome controlAfterSealOutcome lateDataOutcome lateControlOutcome destroyLateOutcome \
    finishAfterDataSeal finishAfterBothSeal finishWithInFlight finishFinal finishRepeat \
    awaitAfterDataSeal awaitBeforeFinish awaitAfterFinish \
    drainSettledAfterBothSeal drainSettledWithInFlight drainSettledFinal \
    firstDataBatch secondDataBatch firstControlItem secondControlItem destroySecond \
    destroyInflightPhase drainSettledAfterDestroyInFlight finishAfterDestroyInFlight \
    drainSettledAfterDestroySettled finishAfterDestroySettled finishAfterDestroyRepeat

  require_one_of "$rec" initPhase "open closing closed"
  require_one_of "$rec" sealDataPhase "open closing closed"
  require_one_of "$rec" sealControlPhase "open closing closed"
  require_one_of "$rec" phaseFinal "open closing closed"
  require_one_of "$rec" destroyPhase "open closing closed"
  require_one_of "$rec" dataFullOutcome "accepted full closed"
  require_one_of "$rec" controlFullOutcome "accepted full closed"
  require_one_of "$rec" dataAfterSealOutcome "accepted full closed"
  require_one_of "$rec" controlAfterSealOutcome "accepted full closed"
  require_one_of "$rec" lateDataOutcome "accepted full closed"
  require_one_of "$rec" lateControlOutcome "accepted full closed"
  require_one_of "$rec" destroyLateOutcome "accepted full closed"
  require_one_of "$rec" dataSealParkedOutcome "accepted full closed cancelled"
  require_one_of "$rec" controlSealParkedOutcome "accepted full closed cancelled"
  require_one_of "$rec" destroyControlOutcome "accepted full closed cancelled"
  require_one_of "$rec" finishAfterDataSeal "settled notSealed blocked"
  require_one_of "$rec" finishAfterBothSeal "settled notSealed blocked"
  require_one_of "$rec" finishWithInFlight "settled notSealed blocked"
  require_one_of "$rec" finishFinal "settled notSealed blocked"
  require_one_of "$rec" finishRepeat "settled notSealed blocked"
  require_one_of "$rec" awaitAfterDataSeal "work sealed closed"
  require_one_of "$rec" awaitBeforeFinish "work sealed closed"
  require_one_of "$rec" awaitAfterFinish "work sealed closed"
  require_one_of "$rec" drainSettledAfterBothSeal "true false"
  require_one_of "$rec" drainSettledWithInFlight "true false"
  require_one_of "$rec" drainSettledFinal "true false"
  require_one_of "$rec" destroySecond "ok bad"
  require_one_of "$rec" destroyInflightPhase "open closing closed"
  require_one_of "$rec" drainSettledAfterDestroyInFlight "true false"
  require_one_of "$rec" finishAfterDestroyInFlight "settled notSealed blocked"
  require_one_of "$rec" drainSettledAfterDestroySettled "true false"
  require_one_of "$rec" finishAfterDestroySettled "settled notSealed blocked"
  require_one_of "$rec" finishAfterDestroyRepeat "settled notSealed blocked"

  for key in dataParkedCount controlParkedCount destroyControlParkedCount; do
    n="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
    is_nat "$n" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
    [ $((10#$n)) -ge 1 ] || setup_error "$scenario staged premise $key=$n, expected at least 1" "record: [$rec]"
  done

  check_fields "$rec" assert \
    scenario=MH4 \
    initPhase=open dataCountInitial=2 controlCountInitial=2 \
    dataFullOutcome=full controlFullOutcome=full \
    sealDataPhase=closing dataSealParkedOutcome=closed dataWaiterAfterSeal=0 \
    controlWaiterAfterDataSeal=1 dataAfterSealOutcome=closed \
    finishAfterDataSeal=notSealed awaitAfterDataSeal=work \
    sealControlPhase=closing controlSealParkedOutcome=closed controlWaiterAfterSeal=0 \
    controlAfterSealOutcome=closed drainSettledAfterBothSeal=false finishAfterBothSeal=blocked \
    firstDataBatch=10 secondDataBatch=20 firstControlItem=100 secondControlItem=200 \
    drainSettledWithInFlight=false finishWithInFlight=blocked drainSettledFinal=true \
    awaitBeforeFinish=sealed finishFinal=settled phaseFinal=closed finishRepeat=settled \
    awaitAfterFinish=closed lateDataOutcome=closed lateControlOutcome=closed \
    destroyControlOutcome=closed controlWaiterAfterDestroy=0 destroyPhase=closed \
    destroyLateOutcome=closed destroySecond=ok \
    destroyInflightPhase=closed drainSettledAfterDestroyInFlight=false \
    finishAfterDestroyInFlight=blocked drainSettledAfterDestroySettled=true \
    finishAfterDestroySettled=settled finishAfterDestroyRepeat=settled done=1

  printf 'mpsc-handoff-contract|MH4|close=drained|settled=1|destroy=closed|done=1\n'
}

# =====================================================================================================
# MH6 — ParkedLane.Home and Task.Sync.Channel unchanged
# =====================================================================================================

mh6_source() {
  cat >"$tmp/MpscHandoffMH6.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Task.Sync

namespace MpscHandoffMH6

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def offerText {β : Type} : LeanIn.Runtime.ParkedLane.OfferResult β → String
  | .offered _ => "offered"
  | .full => "full"
  | .closed => "closed"

private def sendText : LeanIn.Task.Sync.SendResult → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def recvText {α : Type} : LeanIn.Task.Sync.RecvResult α → String
  | .value _ => "value"
  | .empty => "empty"
  | .closed => "closed"

private def noPush : LeanIn.Task.Item → BaseIO Unit :=
  fun _ => pure ()

def runMH6 : IO UInt32 := do
  let home : LeanIn.Runtime.ParkedLane.Home Nat Nat ← LeanIn.Runtime.ParkedLane.Home.new 2
  let homeOffer1 ← home.tryOffer 5
  let _ ← home.close
  let homeOffer2 ← home.tryOffer 6

  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let send1 ← LeanIn.Task.Sync.Channel.trySend ch 5 noPush
  let recv1 ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  let recvValue := match recv1 with
    | .value v => v
    | _ => 0
  let recvEmpty ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  let _ ← LeanIn.Task.Sync.Channel.close ch
  let sendClosed ← LeanIn.Task.Sync.Channel.trySend ch 6 noPush
  let recvClosed ← LeanIn.Task.Sync.Channel.tryRecv ch noPush

  say (s!"mh|scenario=MH6|homeOffer1={offerText homeOffer1}|homeOffer2={offerText homeOffer2}" ++
    s!"|channelSend={sendText send1}|channelRecvClass={recvText recv1}" ++
    s!"|channelRecvValue={recvValue}|channelRecvEmpty={recvText recvEmpty}" ++
    s!"|channelSendClosed={sendText sendClosed}|channelRecvClosed={recvText recvClosed}|done=1")
  return 0

end MpscHandoffMH6

public def main (_args : List String) : IO UInt32 := MpscHandoffMH6.runMH6
LEAN
}

check_mh6() {
  local rec="$1"
  require_mh_fields "$rec" \
    "scenario homeOffer1 homeOffer2 channelSend channelRecvClass channelRecvValue channelRecvEmpty channelSendClosed channelRecvClosed done"
  require_numeric_fields_except "$rec" \
    scenario done homeOffer1 homeOffer2 channelSend channelRecvClass channelRecvEmpty channelSendClosed channelRecvClosed

  require_one_of "$rec" homeOffer1 "offered full closed"
  require_one_of "$rec" homeOffer2 "offered full closed"
  require_one_of "$rec" channelSend "sent full closed"
  require_one_of "$rec" channelRecvClass "value empty closed"
  require_one_of "$rec" channelRecvEmpty "value empty closed"
  require_one_of "$rec" channelSendClosed "sent full closed"
  require_one_of "$rec" channelRecvClosed "value empty closed"

  check_fields "$rec" assert \
    scenario=MH6 \
    homeOffer1=offered homeOffer2=closed \
    channelSend=sent channelRecvClass=value channelRecvValue=5 \
    channelRecvEmpty=empty channelSendClosed=closed channelRecvClosed=closed \
    done=1

  printf 'mpsc-handoff-contract|MH6|home=ok|channel=ok|done=1\n'
}

# =====================================================================================================
# MH8 — Two owner waiters, strict route wake, refusal, and Join-free deterministic counts
# =====================================================================================================

mh8_source() {
  cat >"$tmp/MpscHandoffMH8.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff

namespace MpscHandoffMH8

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def natText (n : Nat) : String := toString n

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def ownerReadyText : OwnerReady → String
  | .work => "work"
  | .sealed => "sealed"
  | .closed => "closed"

private structure Sink where
  items : Std.Mutex (List LeanIn.Task.Item)

private def newSink : IO Sink := do
  let items ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  pure { items := items }

private def sinkPush (s : Sink) (it : LeanIn.Task.Item) : BaseIO Unit :=
  s.items.atomically do set (it :: (← get))

private def takeSink (s : Sink) : IO (List LeanIn.Task.Item) :=
  s.items.atomically do
    let xs ← get
    set ([] : List LeanIn.Task.Item)
    return xs

private def fireItems (xs : List LeanIn.Task.Item) : IO Unit := do
  for it in xs.reverse do
    LeanIn.Task.Item.fireWith it 0

private structure RouteLog where
  pushes : Std.Mutex Nat
  fallbacks : Std.Mutex Nat

private def newRouteLog : IO RouteLog := do
  let pushes ← Std.Mutex.new (0 : Nat)
  let fallbacks ← Std.Mutex.new (0 : Nat)
  pure { pushes := pushes, fallbacks := fallbacks }

private def recordPush (log : RouteLog) : BaseIO Unit :=
  log.pushes.atomically do modify (fun n => n + 1)

private def recordFallback (log : RouteLog) : BaseIO Unit :=
  log.fallbacks.atomically do modify (fun n => n + 1)

private def pushCountOf (log : RouteLog) : IO Nat :=
  log.pushes.atomically do pure (← get)

private def fallbackCountOf (log : RouteLog) : IO Nat :=
  log.fallbacks.atomically do pure (← get)

private def readNatCell (cell : Std.Mutex Nat) : IO Nat :=
  cell.atomically do pure (← get)

private def readTextCell (cell : Std.Mutex String) : IO String :=
  cell.atomically do pure (← get)

private def runMH8 : IO UInt32 := do
  let q ← Mpsc.new 1 1
  let log ← newRouteLog
  let routeItems ← newSink
  let fallback : LeanIn.Task.Item → BaseIO Unit := fun _ => recordFallback log
  Mpsc.attachOwner q (WakeTarget.owner
    (fun it => do
      recordPush log
      sinkPush routeItems it
      pure .accepted)
    fallback)
  let sink0 ← newSink
  let sink1 ← newSink
  let token0 ← LeanIn.Task.Cancel.new
  let token1 ← LeanIn.Task.Cancel.new
  let ctx0 := LeanIn.Task.Ctx.unbound token0 (sinkPush sink0)
  let ctx1 := LeanIn.Task.Ctx.unbound token1 (sinkPush sink1)
  let ownerStopText :=
    if ctx0.ownerStop.isNone && ctx1.ownerStop.isNone then "none" else "present"
  let cont0 ← Std.Mutex.new (0 : Nat)
  let cont1 ← Std.Mutex.new (0 : Nat)
  let ready0 ← Std.Mutex.new "none"
  let ready1 ← Std.Mutex.new "none"
  let k0 : OwnerReady → LeanIn.Task.Ctx → IO Unit := fun r _ => do
    cont0.atomically do modify (fun n => n + 1)
    ready0.atomically do set (ownerReadyText r)
  let k1 : OwnerReady → LeanIn.Task.Ctx → IO Unit := fun r _ => do
    cont1.atomically do modify (fun n => n + 1)
    ready1.atomically do set (ownerReadyText r)
  (Mpsc.awaitOwner q).step k0 ctx0
  (Mpsc.awaitOwner q).step k1 ctx1
  let parkedCount := (← readNatCell cont0) + (← readNatCell cont1)
  let parkedText := boolText (parkedCount == 0)
  let ownerOffer ← Mpsc.tryOffer q (7 : Nat)
  let wakePushes ← pushCountOf log
  let fallbackCalls ← fallbackCountOf log
  fireItems (← takeSink routeItems)
  fireItems (← takeSink sink0)
  fireItems (← takeSink sink1)
  let c0 ← readNatCell cont0
  let c1 ← readNatCell cont1
  let r0 ← readTextCell ready0
  let r1 ← readTextCell ready1
  let continuationCount := c0 + c1
  let beforeNoWaiter ← pushCountOf log
  let _ ← Mpsc.takeDataBatch (α := Nat) q 1
  let _ ← Mpsc.settleInFlight q 1
  let noWaiterOffer ← Mpsc.tryOffer q (8 : Nat)
  let afterNoWaiter ← pushCountOf log
  let noWaiterDelta := afterNoWaiter - beforeNoWaiter
  Mpsc.destroy q
  say (s!"mh|scenario=MH8" ++
    s!"|ownerAttach=yes|syntheticOwnerStop={ownerStopText}" ++
    s!"|twoOwnerWaitersParked={parkedText}" ++
    s!"|ownerOfferOutcome={offerText ownerOffer}" ++
    s!"|ownerWakePushes={natText wakePushes}" ++
    s!"|ownerWakeReady0={r0}|ownerWakeReady1={r1}" ++
    s!"|ownerContinuationCount={natText continuationCount}" ++
    s!"|fallbackCalls={natText fallbackCalls}" ++
    s!"|noWaiterOfferOutcome={offerText noWaiterOffer}" ++
    s!"|noWaiterWakeDelta={natText noWaiterDelta}|done=1")
  return 0

private def runMH8Refuse : IO UInt32 := do
  let q ← Mpsc.new 1 1
  let log ← newRouteLog
  let fallback : LeanIn.Task.Item → BaseIO Unit := fun _ => recordFallback log
  Mpsc.attachOwner q (WakeTarget.owner
    (fun _ => do
      recordPush log
      pure .refused)
    fallback)
  let sink ← newSink
  let token ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound token (sinkPush sink)
  let cont ← Std.Mutex.new (0 : Nat)
  let k : OwnerReady → LeanIn.Task.Ctx → IO Unit := fun _ _ =>
    cont.atomically do modify (fun n => n + 1)
  (Mpsc.awaitOwner q).step k ctx
  let parkedCount ← readNatCell cont
  let waiterParked := boolText (parkedCount == 0)
  let offerOutcome ← Mpsc.tryOffer q (9 : Nat)
  let routePushes ← pushCountOf log
  let refusedCount ← Mpsc.ownerWakeRefusedCount q
  let fallbackCalls ← fallbackCountOf log
  let continuationCount ← readNatCell cont
  LeanIn.Task.Cancel.cancel token
  Mpsc.destroy q
  say (s!"mh|scenario=MH8REFUSE|ownerAttach=yes|waiterParked={waiterParked}" ++
    s!"|offerOutcome={offerText offerOutcome}|routePushes={natText routePushes}" ++
    s!"|refusedCount={u refusedCount}|fallbackCalls={natText fallbackCalls}" ++
    s!"|continuationCount={natText continuationCount}|done=1")
  return 0

private def runMH8Control : IO UInt32 := do
  let token ← LeanIn.Task.Cancel.new
  let sink ← newSink
  let ctx := LeanIn.Task.Ctx.unbound token (sinkPush sink)
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let cont ← Std.Mutex.new (0 : Nat)
  let k : Unit → LeanIn.Task.Ctx → IO Unit := fun _ _ =>
    cont.atomically do modify (fun n => n + 1)
  LeanIn.Task.Join.onReady cell ctx k
  let _ ← LeanIn.Task.Cancel.watch token (pure ())
  LeanIn.Task.Join.resolveFirst cell (sinkPush sink) ()
  fireItems (← takeSink sink)
  let c ← readNatCell cont
  unless c == 1 do
    throw (IO.userError s!"mpsc-handoff-contract: MH8 positive control ran {c} continuations, expected 1")
  say "mh|scenario=MH8CONTROL|done=1"
  return 0

end MpscHandoffMH8

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["MH8"] => MpscHandoffMH8.runMH8
  | ["MH8REFUSE"] => MpscHandoffMH8.runMH8Refuse
  | ["MH8CONTROL"] => MpscHandoffMH8.runMH8Control
  | _ =>
      IO.eprintln "usage: mpscHandoffMH8 <MH8|MH8REFUSE|MH8CONTROL>"
      return 2
LEAN
}

readonly -a mh8_join_new_syms=(
  lp_leanin_LeanIn_Task_Join_new___redArg
  lp_leanin_LeanIn_Task_Join_new
)

readonly -a mh8_join_on_ready_syms=(
  lp_leanin_LeanIn_Task_Join_onReady___redArg
  lp_leanin_LeanIn_Task_Join_onReady
)

readonly -a mh8_join_resolve_first_syms=(
  lp_leanin_LeanIn_Task_Join_resolveFirst_x3f___redArg
  lp_leanin_LeanIn_Task_Join_resolveFirst_x3f
)

readonly -a mh8_cancel_watch_syms=(
  lp_leanin_LeanIn_Task_Cancel_watch
  lp_leanin_LeanIn_Task_Cancel_watch___redArg
)

mh8_callgrind_count() {
  local cg="$1"
  shift
  local wanted
  wanted="$(IFS=,; printf '%s' "$*")"
  awk -v wanted="$wanted" '
    function remember(rest,   id, name) {
      if (rest ~ /^\([0-9]+\) /) {
        id = rest
        sub(/^\(/, "", id)
        sub(/\).*/, "", id)
        name = rest
        sub(/^\([0-9]+\) /, "", name)
        names[id] = name
        return name
      }
      if (rest ~ /^\([0-9]+\)$/) {
        id = rest
        sub(/^\(/, "", id)
        sub(/\)$/, "", id)
        return names[id]
      }
      return rest
    }
    BEGIN {
      n = split(wanted, w, ",")
      for (i = 1; i <= n; i++) match_sym[w[i]] = 1
      cur = ""
    }
    /^fn=/ {
      dummy = remember(substr($0, 4))
      cur = ""
      next
    }
    /^cfn=/ {
      cur = remember(substr($0, 5))
      next
    }
    /^calls=/ {
      if (cur != "" && (cur in match_sym)) {
        c = $0
        sub(/^calls=/, "", c)
        sub(/[ \t].*/, "", c)
        total += c + 0
      }
      next
    }
    END { print total + 0 }
  ' "$cg"
}

assert_count_at_least() {
  local rec="$1" key="$2" min="$3" got
  got="$(field "$rec" "$key")" || setup_error "MH8 record has no single nonempty $key field" "record: [$rec]"
  is_nat "$got" || setup_error "MH8 record field '$key' is not decimal" "record: [$rec]"
  [ $((10#$got)) -ge "$min" ] ||
    assertion_failed "$key=$got, expected at least $min" "record: [$rec]"
}

readonly -a mh8_public_fields=(scenario ownerAttach syntheticOwnerStop twoOwnerWaitersParked
  ownerOfferOutcome ownerWakePushes ownerWakeReady0 ownerWakeReady1 ownerContinuationCount
  fallbackCalls noWaiterOfferOutcome noWaiterWakeDelta done)

readonly -a mh8_refuse_fields=(scenario ownerAttach waiterParked offerOutcome routePushes
  refusedCount fallbackCalls continuationCount done)

readonly -a mh8_fields=(scenario ownerAttach syntheticOwnerStop twoOwnerWaitersParked
  ownerOfferOutcome ownerWakePushes ownerWakeReady0 ownerWakeReady1 ownerContinuationCount
  fallbackCalls noWaiterOfferOutcome noWaiterWakeDelta joinNew joinOnReady joinResolveFirst
  cancelWatch controlJoinNew controlJoinOnReady controlJoinResolveFirst controlCancelWatch done)

run_mh8() {
  command -v valgrind >/dev/null 2>&1 ||
    setup_error "valgrind is absent; MH8 cannot observe function-call counts"
  mh8_source
  build_caller MpscHandoffMH8 "$tmp/mpscHandoffMH8" no

  local ref_out="$tmp/MH8-refuse.out" ref_err="$tmp/MH8-refuse.err" ref_status=0
  timeout "$watchdog" "$tmp/mpscHandoffMH8" MH8REFUSE >"$ref_out" 2>"$ref_err" || ref_status=$?
  [ "$ref_status" -ne 124 ] ||
    setup_error "MH8: the refusing-route arm did not finish within ${watchdog}s" \
      "stderr: $(tail -n 5 "$ref_err" | tr '\n' ' ')"
  [ "$ref_status" -eq 0 ] ||
    setup_error "MH8: the refusing-route driver exited $ref_status before its record" \
      "stderr: $(tail -n 10 "$ref_err" | tr '\n' ' ')"
  local -a ref_lines=()
  mapfile -t ref_lines <"$ref_out"
  [ "${#ref_lines[@]}" -eq 1 ] ||
    setup_error "MH8: expected exactly one refusing-route record line on stdout, saw ${#ref_lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$ref_out")"
  local ref_line="${ref_lines[0]}" ref_prefix="mh|scenario=MH8REFUSE|"
  case "$ref_line" in
  "$ref_prefix"?*) ;;
  *) setup_error "MH8: refusing-route record line does not carry exact prefix ${ref_prefix}" "line=[$ref_line]" ;;
  esac
  require_mh_fields "$ref_line" "${mh8_refuse_fields[*]}"
  require_numeric_fields_except "$ref_line" scenario ownerAttach waiterParked offerOutcome done
  require_value "$ref_line" ownerAttach yes
  require_value "$ref_line" waiterParked yes
  require_value "$ref_line" offerOutcome accepted
  check_fields "$ref_line" assert \
    scenario=MH8REFUSE ownerAttach=yes waiterParked=yes offerOutcome=accepted \
    routePushes=1 refusedCount=1 fallbackCalls=0 continuationCount=0 done=1

  local ns_cg="$tmp/MH8-nostop.cg" ns_out="$tmp/MH8-nostop.out"
  local ns_err="$tmp/MH8-nostop.err" ns_status=0
  timeout "$watchdog" valgrind --quiet --tool=callgrind \
    --callgrind-out-file="$ns_cg" "$tmp/mpscHandoffMH8" MH8 \
    >"$ns_out" 2>"$ns_err" || ns_status=$?
  [ "$ns_status" -ne 124 ] ||
    setup_error "MH8: the two-waiter no-stop arm did not finish within ${watchdog}s" \
      "stdout: $(tail -n 5 "$ns_out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$ns_err" | tr '\n' ' ')"
  [ "$ns_status" -eq 0 ] ||
    setup_error "MH8: the two-waiter no-stop driver exited $ns_status before its record" \
      "stderr: $(tail -n 10 "$ns_err" | tr '\n' ' ')" "stdout: $(tail -n 5 "$ns_out" | tr '\n' ' ')"
  [ -s "$ns_cg" ] || setup_error "MH8: callgrind produced no output file for the two-waiter no-stop arm"
  local pub_prefix="mh|scenario=MH8|"
  local -a ns_lines=()
  mapfile -t ns_lines <"$ns_out"
  [ "${#ns_lines[@]}" -eq 1 ] ||
    setup_error "MH8: expected exactly one record line on stdout for the two-waiter no-stop arm, saw ${#ns_lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$ns_out")"
  local pub_line="${ns_lines[0]}"
  case "$pub_line" in
  "$pub_prefix"?*) ;;
  *) setup_error "MH8: two-waiter no-stop record line does not carry exact prefix ${pub_prefix}" "line=[$pub_line]" ;;
  esac
  local pub_body="${pub_line#"$pub_prefix"}"
  local pub_full="mh|scenario=MH8|${pub_body}"
  require_mh_fields "$pub_full" "${mh8_public_fields[*]}"
  require_numeric_fields_except "$pub_full" \
    scenario ownerAttach syntheticOwnerStop twoOwnerWaitersParked ownerOfferOutcome \
    ownerWakeReady0 ownerWakeReady1 noWaiterOfferOutcome done

  local ctl_cg="$tmp/MH8-control.cg" ctl_out="$tmp/MH8-control.out"
  local ctl_err="$tmp/MH8-control.err" ctl_status=0
  timeout "$watchdog" valgrind --quiet --tool=callgrind \
    --callgrind-out-file="$ctl_cg" "$tmp/mpscHandoffMH8" MH8CONTROL \
    >"$ctl_out" 2>"$ctl_err" || ctl_status=$?
  [ "$ctl_status" -ne 124 ] ||
    setup_error "MH8: the positive-control arm did not finish within ${watchdog}s" \
      "stdout: $(tail -n 5 "$ctl_out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$ctl_err" | tr '\n' ' ')"
  [ "$ctl_status" -eq 0 ] ||
    setup_error "MH8: the positive-control driver exited $ctl_status before its record" \
      "stderr: $(tail -n 10 "$ctl_err" | tr '\n' ' ')" "stdout: $(tail -n 5 "$ctl_out" | tr '\n' ' ')"
  [ -s "$ctl_cg" ] || setup_error "MH8: callgrind produced no output file for the positive-control arm"
  local -a ctl_lines=()
  mapfile -t ctl_lines <"$ctl_out"
  [ "${#ctl_lines[@]}" -eq 1 ] ||
    setup_error "MH8: expected exactly one control record line on stdout, saw ${#ctl_lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$ctl_out")"
  [ "${ctl_lines[0]}" = 'mh|scenario=MH8CONTROL|done=1' ] ||
    setup_error "MH8: positive-control record line is malformed" "line=[${ctl_lines[0]}]"

  local joinNew joinOnReady joinResolveFirst cancelWatch
  joinNew="$(mh8_callgrind_count "$ns_cg" "${mh8_join_new_syms[@]}")"
  joinOnReady="$(mh8_callgrind_count "$ns_cg" "${mh8_join_on_ready_syms[@]}")"
  joinResolveFirst="$(mh8_callgrind_count "$ns_cg" "${mh8_join_resolve_first_syms[@]}")"
  cancelWatch="$(mh8_callgrind_count "$ns_cg" "${mh8_cancel_watch_syms[@]}")"
  local controlJoinNew controlJoinOnReady controlJoinResolveFirst controlCancelWatch
  controlJoinNew="$(mh8_callgrind_count "$ctl_cg" "${mh8_join_new_syms[@]}")"
  controlJoinOnReady="$(mh8_callgrind_count "$ctl_cg" "${mh8_join_on_ready_syms[@]}")"
  controlJoinResolveFirst="$(mh8_callgrind_count "$ctl_cg" "${mh8_join_resolve_first_syms[@]}")"
  controlCancelWatch="$(mh8_callgrind_count "$ctl_cg" "${mh8_cancel_watch_syms[@]}")"
  local count
  for count in "$joinNew" "$joinOnReady" "$joinResolveFirst" "$cancelWatch" \
    "$controlJoinNew" "$controlJoinOnReady" "$controlJoinResolveFirst" "$controlCancelWatch"; do
    is_nat "$count" || setup_error "MH8: callgrind function-call count is not a decimal number" "count=[$count]"
  done

  [ "${pub_body%|done=1}" != "$pub_body" ] ||
    setup_error "MH8: two-waiter no-stop record line is not terminated by done=1" "line=[$pub_line]"
  local pub_body_no_done="${pub_body%|done=1}"
  local full_line
  full_line="mh|scenario=MH8|${pub_body_no_done}|joinNew=${joinNew}|joinOnReady=${joinOnReady}|joinResolveFirst=${joinResolveFirst}|cancelWatch=${cancelWatch}|controlJoinNew=${controlJoinNew}|controlJoinOnReady=${controlJoinOnReady}|controlJoinResolveFirst=${controlJoinResolveFirst}|controlCancelWatch=${controlCancelWatch}|done=1"
  require_mh_fields "$full_line" "${mh8_fields[*]}"
  require_numeric_fields_except "$full_line" \
    scenario ownerAttach syntheticOwnerStop twoOwnerWaitersParked ownerOfferOutcome \
    ownerWakeReady0 ownerWakeReady1 noWaiterOfferOutcome done
  printf '%s\n' "$full_line"
  check_fields "$full_line" assert \
    scenario=MH8 ownerAttach=yes syntheticOwnerStop=none \
    twoOwnerWaitersParked=yes ownerOfferOutcome=accepted ownerWakePushes=1 \
    ownerWakeReady0=work ownerWakeReady1=work ownerContinuationCount=2 \
    fallbackCalls=0 noWaiterOfferOutcome=accepted noWaiterWakeDelta=0 done=1
  assert_count_at_least "$full_line" controlJoinNew 1
  assert_count_at_least "$full_line" controlJoinOnReady 1
  assert_count_at_least "$full_line" controlJoinResolveFirst 1
  assert_count_at_least "$full_line" controlCancelWatch 1
  assert_field "$full_line" joinNew 0
  assert_field "$full_line" joinOnReady 0
  assert_field "$full_line" joinResolveFirst 0
  assert_field "$full_line" cancelWatch 2
  printf 'MH8: fields, refusal, and deterministic call-count controls hold\n' >&2
}

# =====================================================================================================
# MHB1 — MPSC dispatch benchmark
# =====================================================================================================

valid_bench_nat() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

validate_mhb1_row() {
  local row="$1" exp_arm="$2" exp_repeat="$3" exp_producers="$4" exp_items="$5"
  local exp_total="$6" exp_capacity="$7"
  local -a toks=()
  local line="$row"
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 35 ] ||
    setup_error "MHB1 row has ${#toks[@]} fields, expected 35" "row: [$row]"
  [ "${toks[0]}" = "bench" ] ||
    setup_error "MHB1 row does not begin with bench" "row: [$row]"

  local -a keys=(protocol repeat scenario mode iterations wallNs nsPerOp processWallMs
    processCpuUserMs processCpuSysMs processCpuMs cores pinning commit kernel cpuPlatform loadBefore
    loadAfter arm workers producers itemsPerProducer capacity dispatched completed verified fifo
    slowPathEntries wakePushes wakeRefusals samples p50Ns p99Ns p999Ns)
  local -A vals=()
  local i tok key val
  for ((i = 0; i < ${#keys[@]}; i++)); do
    tok="${toks[$((i + 1))]}"
    key="${tok%%=*}"
    val="${tok#*=}"
    [ "$key" = "${keys[$i]}" ] ||
      setup_error "MHB1 row field $((i + 1)) is '$key', expected '${keys[$i]}'" "row: [$row]"
    [ -n "$val" ] || setup_error "MHB1 row field '$key' is empty" "row: [$row]"
    vals["$key"]="$val"
  done

  local name
  local -a numeric_fields=(protocol repeat iterations wallNs nsPerOp processWallMs processCpuUserMs
    processCpuSysMs processCpuMs cores workers producers itemsPerProducer capacity dispatched completed
    verified slowPathEntries wakePushes wakeRefusals samples p50Ns p99Ns p999Ns)
  for name in "${numeric_fields[@]}"; do
    valid_bench_nat "${vals[$name]}" ||
      setup_error "MHB1 row field '$name' is not a canonical decimal: '${vals[$name]}'" "row: [$row]"
  done

  [ "${vals[protocol]}" = "1" ] ||
    setup_error "MHB1 row protocol is '${vals[protocol]}', expected 1" "row: [$row]"
  [ "${vals[scenario]}" = "mpsc-dispatch" ] ||
    setup_error "MHB1 row scenario is '${vals[scenario]}', expected mpsc-dispatch" "row: [$row]"
  [ "${vals[mode]}" = "cps" ] ||
    setup_error "MHB1 row mode is '${vals[mode]}', expected cps" "row: [$row]"
  case "${vals[arm]}" in
  mpsc-hot | channel-hot | home-hot | mpsc-park | channel-park | home-park) ;;
  *) setup_error "MHB1 row arm is unknown: '${vals[arm]}'" "row: [$row]" ;;
  esac
  [[ "${vals[pinning]}" =~ ^[0-9]+([,-][0-9]+)*$ ]] ||
    setup_error "MHB1 row pinning is not a Linux CPU list: '${vals[pinning]}'" "row: [$row]"
  [[ "${vals[loadBefore]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] ||
    setup_error "MHB1 row loadBefore is malformed: '${vals[loadBefore]}'" "row: [$row]"
  [[ "${vals[loadAfter]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] ||
    setup_error "MHB1 row loadAfter is malformed: '${vals[loadAfter]}'" "row: [$row]"

  [ "${vals[arm]}" = "$exp_arm" ] ||
    assertion_failed "MHB1 arm=${vals[arm]}, expected $exp_arm" "row: [$row]"
  [ "${vals[repeat]}" = "$exp_repeat" ] ||
    assertion_failed "MHB1 repeat=${vals[repeat]}, expected $exp_repeat" "row: [$row]"
  [ "${vals[iterations]}" = "$exp_total" ] ||
    assertion_failed "MHB1 iterations=${vals[iterations]}, expected $exp_total" "row: [$row]"
  [ "${vals[workers]}" = "2" ] ||
    assertion_failed "MHB1 workers=${vals[workers]}, expected 2" "row: [$row]"
  [ "${vals[producers]}" = "$exp_producers" ] ||
    assertion_failed "MHB1 producers=${vals[producers]}, expected $exp_producers" "row: [$row]"
  [ "${vals[itemsPerProducer]}" = "$exp_items" ] ||
    assertion_failed "MHB1 itemsPerProducer=${vals[itemsPerProducer]}, expected $exp_items" "row: [$row]"
  [ "${vals[capacity]}" = "$exp_capacity" ] ||
    assertion_failed "MHB1 capacity=${vals[capacity]}, expected $exp_capacity" "row: [$row]"
  [ "${vals[dispatched]}" = "$exp_total" ] ||
    assertion_failed "MHB1 dispatched=${vals[dispatched]}, expected $exp_total" "row: [$row]"
  [ "${vals[completed]}" = "$exp_total" ] ||
    assertion_failed "MHB1 completed=${vals[completed]}, expected $exp_total" "row: [$row]"
  [ "${vals[verified]}" = "1" ] ||
    assertion_failed "MHB1 verified=${vals[verified]}, expected 1" "row: [$row]"
  [ "${vals[fifo]}" = "per-producer" ] ||
    assertion_failed "MHB1 fifo=${vals[fifo]}, expected per-producer" "row: [$row]"
  [ "${vals[wakeRefusals]}" = "0" ] ||
    assertion_failed "MHB1 wakeRefusals=${vals[wakeRefusals]}, expected 0" "row: [$row]"
  [ "${vals[samples]}" = "$exp_total" ] ||
    assertion_failed "MHB1 samples=${vals[samples]}, expected $exp_total" "row: [$row]"
  [ "${vals[samples]}" = "${vals[iterations]}" ] ||
    assertion_failed "MHB1 samples=${vals[samples]} differs from iterations=${vals[iterations]}" "row: [$row]"

  local wall_ns=$((10#${vals[wallNs]}))
  local iterations=$((10#${vals[iterations]}))
  local expected_ns_per_op=$((wall_ns / iterations))
  [ "${vals[nsPerOp]}" = "$expected_ns_per_op" ] ||
    assertion_failed "MHB1 nsPerOp=${vals[nsPerOp]}, expected floor(wallNs/iterations)=$expected_ns_per_op" "row: [$row]"
  local expected_cpu=$((10#${vals[processCpuUserMs]} + 10#${vals[processCpuSysMs]}))
  [ "${vals[processCpuMs]}" = "$expected_cpu" ] ||
    assertion_failed "MHB1 processCpuMs=${vals[processCpuMs]}, expected $expected_cpu" "row: [$row]"
  [ $((10#${vals[cores]})) -ge 1 ] ||
    assertion_failed "MHB1 cores=${vals[cores]}, expected at least 1" "row: [$row]"
  local p50=$((10#${vals[p50Ns]}))
  local p99=$((10#${vals[p99Ns]}))
  local p999=$((10#${vals[p999Ns]}))
  if [ "$p50" -gt "$p99" ] || [ "$p99" -gt "$p999" ]; then
    assertion_failed "MHB1 percentiles are not ordered p50Ns=$p50 p99Ns=$p99 p999Ns=$p999" "row: [$row]"
  fi
  case "$exp_arm" in
  *-hot)
    [ "${vals[slowPathEntries]}" = "0" ] ||
      assertion_failed "MHB1 hot arm $exp_arm slowPathEntries=${vals[slowPathEntries]}, expected 0" "row: [$row]"
    ;;
  esac
  if [ "$exp_arm" = "mpsc-hot" ]; then
    [ "${vals[wakePushes]}" = "0" ] ||
      assertion_failed "MHB1 mpsc-hot wakePushes=${vals[wakePushes]}, expected 0" "row: [$row]"
  fi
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
MH2)
  mh2_source
  build_caller MpscHandoffMH2 "$tmp/mpscHandoffMH2" no
  rec="$(run_caller "$tmp/mpscHandoffMH2" MH2)"
  check_mh2 "$rec"
  ;;
MH3)
  mh3_source
  build_caller MpscHandoffMH3 "$tmp/mpscHandoffMH3" no
  rec="$(run_caller "$tmp/mpscHandoffMH3" MH3)"
  check_mh3 "$rec"
  ;;
MH4)
  mh4_source
  build_caller MpscHandoffMH4 "$tmp/mpscHandoffMH4" no
  rec="$(run_caller "$tmp/mpscHandoffMH4" MH4)"
  check_mh4 "$rec"
  ;;
MH5)
  mh5_source
  build_caller MpscHandoffMH5 "$tmp/mpscHandoffMH5" yes
  rec="$(run_caller "$tmp/mpscHandoffMH5" MH5)"
  check_mh5 "$rec"
  ;;
MH6)
  mh6_source
  build_caller MpscHandoffMH6 "$tmp/mpscHandoffMH6" no
  rec="$(run_caller "$tmp/mpscHandoffMH6" MH6)"
  check_mh6 "$rec"
  ;;
MH8)
  run_mh8
  ;;
MHB1)
  [ -f tests/mpsc-handoff/bench.sh ] ||
    setup_error "MHB1 requires tests/mpsc-handoff/bench.sh"
  [ -f tests/mpsc-handoff/bench.md ] ||
    setup_error "MHB1 requires tests/mpsc-handoff/bench.md"
  mhb_out="$tmp/MHB1.out"
  mhb_err="$tmp/MHB1.err"
  : >"$mhb_out"
  : >"$mhb_err"
  mhb_rc=0
  timeout "$((watchdog + 60))" env \
    MHB_PRODUCERS=4 MHB_ITEMS=1000 MHB_REPEATS=3 MHB_CAPACITY_PARK=4 \
    bash tests/mpsc-handoff/bench.sh >"$mhb_out" 2>"$mhb_err" || mhb_rc=$?
  if [ "$mhb_rc" -eq 124 ]; then
    setup_error "MHB1 benchmark did not finish before the host watchdog" "$(tail -n 40 "$mhb_err")"
  elif [ "$mhb_rc" -eq 1 ]; then
    assertion_failed "MHB1 bench.sh reported a verification failure" "$(tail -n 40 "$mhb_err")"
  elif [ "$mhb_rc" -ne 0 ]; then
    setup_error "MHB1 bench.sh exited $mhb_rc" "$(tail -n 40 "$mhb_err")"
  fi
  mapfile -t mhb_rows < "$mhb_out"
  [ "${#mhb_rows[@]}" -eq 18 ] ||
    setup_error "MHB1 produced ${#mhb_rows[@]} benchmark row(s), expected 18" \
      "$(tail -n 20 "$mhb_out")"
  mhb_arms=(mpsc-hot channel-hot home-hot mpsc-park channel-park home-park)
  mhb_idx=0
  for mhb_rep in 1 2 3; do
    for mhb_arm in "${mhb_arms[@]}"; do
      case "$mhb_arm" in
      *-hot) mhb_capacity=4000 ;;
      *) mhb_capacity=4 ;;
      esac
      validate_mhb1_row "${mhb_rows[$mhb_idx]}" "$mhb_arm" "$mhb_rep" 4 1000 4000 "$mhb_capacity"
      mhb_idx=$((mhb_idx + 1))
    done
  done
  cat "$mhb_out"
  printf 'mpsc-handoff-contract|MHB1|arms=6|repeats=3|verified=1|done=1\n'
  ;;
esac

exit 0

#!/usr/bin/env bash
#
# Lane-handoff common core contract. See tests/lane-handoff-core-contract.md.
#
# C1 drives public WakeTarget routing with fake owner/fallback closures.
# C2 checks the public OfferOutcome/TakeOutcome/ClosePhase/PublishOutcome conventions.
# C3 drives public SlotTable borrowed/owned publication, take, clear, and counts with a temporary native probe.
# C4 drives public SlotTable close/destroy tombstoning, drain, and shell-finalizer residual release.
# C5 imports Core and Runtime.Net, links the new native archive, and runs ParkedLane.Home and Task.Sync.Channel smoke.
#
# Every temporary caller, probe source/object and log lives under `mktemp -d`; no tracked file is written outside
# this fixture and its Markdown page. Exit 0: selected scenario's relations hold; exit 1: the selected scenario's
# own Then failed; exit 2: a setup failure before the Then (build/compile/link/run/watchdog, absent/repeated/
# malformed record, or a failed staged premise/positive control); exit 3: base absence observation on a tree whose
# candidate sources are absent (separate absence-evidence and detector-validity-control records).
#
# Usage, from the repository root:
#   nix develop -c bash tests/lane-handoff-core-contract.sh C1
#   nix develop -c bash tests/lane-handoff-core-contract.sh C2
#   nix develop -c bash tests/lane-handoff-core-contract.sh C3
#   nix develop -c bash tests/lane-handoff-core-contract.sh C4
#   nix develop -c bash tests/lane-handoff-core-contract.sh C5
#   nix develop -c bash tests/lane-handoff-core-contract.sh base

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'lhc: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_LANE_HANDOFF_CORE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_LANE_HANDOFF_CORE_BUILD_WATCHDOG:-1800}"
readonly base_commit="${LHC_BASE_COMMIT:-$(git rev-parse HEAD 2>/dev/null || printf 'unspecified')}"

setup_error() {
  printf 'lane-handoff-core-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'lane-handoff-core-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
C1 | C2 | C3 | C4 | C5 | base) ;;
*)
  printf 'lhc: setup error: usage: %s C1|C2|C3|C4|C5|base\n' "$0" >&2
  exit 2
  ;;
esac

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the single nonempty `key=value` member of a `|`-separated record.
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

# require_fields_from <record> <prefix> <expected field names in order, space separated>
require_fields_from() {
  local rec="$1" prefix="$2" expected="$3" fields
  fields="$(printf '%s' "${rec#"$prefix"}" | tr '|' '\n' | cut -d= -f1 | paste -sd' ' -)"
  [ "$fields" = "$expected" ] ||
    setup_error "$scenario record fields are [$fields], not the staged order" "expected: [$expected]" "record: [$rec]"
}

require_lhc_fields() {
  require_fields_from "$1" "lhc|" "$2"
}

# Validate every field value is present; fields not listed as enum keys must be decimal.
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
  done < <(printf '%s\n' "${rec#lhc|}" | tr '|' '\n')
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

# premise_add <record> <afterKey> <beforeKey> <delta> <what> — a positive control that must pass.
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

# check_fields <record> <assert|premise> key=value ...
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
  printf 'lhc: setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
trap 'if [ -n "$caller_pid" ] && kill -0 "$caller_pid" 2>/dev/null; then kill "$caller_pid" 2>/dev/null || true; wait "$caller_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

library_built=""
candidate_present=""
if [ -f "$repo_root/LeanIn/Runtime/LaneHandoff/Core.lean" ] && [ -f "$repo_root/c/lane_handoff_common.c" ]; then
  candidate_present=1
fi

build_library() {
  [ -n "$library_built" ] && return 0
  local targets=(LeanIn:static netuv)
  targets+=(pinned_cell)
  if [ -n "$candidate_present" ]; then
    targets+=(lane_handoff_common)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/library-build.log" 2>&1 ||
    setup_error "the library's static artifact, socket shim or lane-handoff common archive did not build" \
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

  # --- role 1: absence evidence (compile detector + file detector) ---
  cat >"$tmp/absence.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Core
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
    setup_error "the compile detector accepted import LeanIn.Runtime.LaneHandoff.Core; the base absence observation cannot be made"
  [ -s "$tmp/absence.log" ] ||
    setup_error "the absence compile detector refused the module but produced no diagnostic"

  local core_present=0 native_present=0 lake_target_matches
  [ -f LeanIn/Runtime/LaneHandoff/Core.lean ] && core_present=1
  [ -f c/lane_handoff_common.c ] && native_present=1
  local wake_target_matches slot_table_matches np_lane_slot_matches
  wake_target_matches="$(count_matches 'WakeTarget')"
  slot_table_matches="$(count_matches 'SlotTable')"
  np_lane_slot_matches="$(count_matches 'np_lane_slot_')"
  lake_target_matches="$(count_in_file 'lane_handoff_common' lakefile.lean)"

  [ "$core_present" -eq 0 ] || setup_error "LeanIn/Runtime/LaneHandoff/Core.lean is present, so the base absence evidence is inconsistent"
  [ "$native_present" -eq 0 ] || setup_error "c/lane_handoff_common.c is present, so the base absence evidence is inconsistent"
  [ "$wake_target_matches" -eq 0 ] || setup_error "the absence file detector found WakeTarget occurrences ($wake_target_matches)"
  [ "$slot_table_matches" -eq 0 ] || setup_error "the absence file detector found SlotTable occurrences ($slot_table_matches)"
  [ "$np_lane_slot_matches" -eq 0 ] || setup_error "the absence file detector found np_lane_slot_ occurrences ($np_lane_slot_matches)"
  [ "$lake_target_matches" -eq 0 ] || setup_error "lakefile.lean has a lane_handoff_common target at base ($lake_target_matches)"

  # --- role 2: detector-validity control, same compile and file detectors ---
  cat >"$tmp/control.lean" <<'LEAN'
module

import LeanIn.Runtime.PinnedCell
import LeanIn.Runtime.AtomicUInt64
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
    setup_error "the compile detector did not accept import LeanIn.Runtime.PinnedCell and import LeanIn.Runtime.AtomicUInt64" \
      "$(tail -n 30 "$tmp/control.log")"
  [ -s "$tmp/control.c" ] ||
    setup_error "the detector-validity compile control produced no C output"

  local pinned_lean_present=0 atomic_lean_present=0
  [ -f LeanIn/Runtime/PinnedCell.lean ] && pinned_lean_present=1
  [ -f LeanIn/Runtime/AtomicUInt64.lean ] && atomic_lean_present=1
  local pinned_cell_matches np_pinned_cell_matches atomic_u64_matches np_atomic_u64_matches
  pinned_cell_matches="$(count_matches 'PinnedCell')"
  np_pinned_cell_matches="$(count_matches 'np_pinned_cell_')"
  atomic_u64_matches="$(count_matches 'AtomicUInt64')"
  np_atomic_u64_matches="$(count_matches 'np_atomic_u64_')"

  [ "$pinned_lean_present" -eq 1 ] || setup_error "LeanIn/Runtime/PinnedCell.lean is absent at base"
  [ "$atomic_lean_present" -eq 1 ] || setup_error "LeanIn/Runtime/AtomicUInt64.lean is absent at base"
  [ "$pinned_cell_matches" -gt 0 ] || setup_error "the file detector found no PinnedCell occurrence at base"
  [ "$np_pinned_cell_matches" -gt 0 ] || setup_error "the file detector found no np_pinned_cell_ occurrence at base"
  [ "$atomic_u64_matches" -gt 0 ] || setup_error "the file detector found no AtomicUInt64 occurrence at base"
  [ "$np_atomic_u64_matches" -gt 0 ] || setup_error "the file detector found no np_atomic_u64_ occurrence at base"

  # --- equivalent exposure check under another name ---
  local owner_wake_matches offer_result_matches recv_result_matches send_result_matches
  local close_phase_matches take_outcome_matches publish_outcome_matches
  owner_wake_matches="$(count_matches 'ownerWake')"
  offer_result_matches="$(count_matches 'OfferResult')"
  recv_result_matches="$(count_matches 'RecvResult')"
  send_result_matches="$(count_matches 'SendResult')"
  close_phase_matches="$(count_matches 'ClosePhase')"
  take_outcome_matches="$(count_matches 'TakeOutcome')"
  publish_outcome_matches="$(count_matches 'PublishOutcome')"

  [ "$owner_wake_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ownerWake surface at base"
  [ "$offer_result_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no OfferResult surface at base"
  [ "$recv_result_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no RecvResult surface at base"
  [ "$send_result_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no SendResult surface at base"
  [ "$close_phase_matches" -eq 0 ] || setup_error "the equivalent-exposure check found ClosePhase at base ($close_phase_matches)"
  [ "$take_outcome_matches" -eq 0 ] || setup_error "the equivalent-exposure check found TakeOutcome at base ($take_outcome_matches)"
  [ "$publish_outcome_matches" -eq 0 ] || setup_error "the equivalent-exposure check found PublishOutcome at base ($publish_outcome_matches)"

  # --- probe-validity control: the temporary probe class reads a payload's properties at base ---
  bounded_build lake build pinned_cell >"$tmp/pinned-cell-build.log" 2>&1 ||
    setup_error "the pinned_cell extern target did not build at base" "$(tail -n 30 "$tmp/pinned-cell-build.log")"
  probe_source
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/laneHandoffProbe.o" "$tmp/LaneHandoffProbe.c" \
    >"$tmp/probe-build.log" 2>&1 ||
    setup_error "the temporary native probe object did not compile at base" "$(tail -n 30 "$tmp/probe-build.log")"
  cat >"$tmp/BaseProbeControl.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.PinnedCell

open LeanIn.Runtime
LEAN
  probe_lean_decls >>"$tmp/BaseProbeControl.lean"
  cat >>"$tmp/BaseProbeControl.lean" <<'LEAN'

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def controlDrop : IO (UInt64 × UInt64 × UInt64) := do
  let p ← probeNew 777
  let tag ← probeTag p
  let mt ← probeMt p
  let rc ← probeRc p
  pure (tag, mt, rc)

public def main (args : List String) : IO UInt32 := do
  let commit := match args with
    | c :: _ => c
    | [] => "unspecified"
  let _ ← probeReset
  let before ← probeFinalized
  let (tag, mt, rc) ← controlDrop
  let after ← probeFinalized
  say (s!"lhc|role=probe-validity-control|baseCommit={commit}|pinnedCellTargetBuilt=1" ++
    s!"|probeTag={u tag}|probeMt={u mt}|probeRc={u rc}" ++
    s!"|finalizedBefore={u before}|finalizedAfter={u after}|done=1")
  return 0
LEAN
  bounded_build lake env lean --stdin -c "$tmp/BaseProbeControl.c" <"$tmp/BaseProbeControl.lean" \
    >"$tmp/BaseProbeControl.lean.log" 2>&1 ||
    setup_error "the base probe-validity caller did not compile" "$(tail -n 30 "$tmp/BaseProbeControl.lean.log")"
  bounded_build lake env leanc -o "$tmp/baseProbeControl" "$tmp/BaseProbeControl.c" "$tmp/laneHandoffProbe.o" \
    -L .lake/build/lib -lleanin_LeanIn -lpinned_cell -lnetuv -luv >"$tmp/BaseProbeControl.link.log" 2>&1 ||
    setup_error "the base probe-validity caller did not link" "$(tail -n 30 "$tmp/BaseProbeControl.link.log")"
  : >"$tmp/base-probe-control.log"
  timeout "$watchdog" "$tmp/baseProbeControl" "$base_commit" >"$tmp/base-probe-control.log" 2>&1
  local probe_rc=$?
  [ "$probe_rc" -ne 124 ] || setup_error "the base probe-validity control did not finish before the host watchdog"
  [ "$probe_rc" -eq 0 ] || setup_error "the base probe-validity control exited $probe_rc" "$(tail -n 30 "$tmp/base-probe-control.log")"
  local probe_rec
  probe_rec="$(grep '^lhc|role=probe-validity-control|' "$tmp/base-probe-control.log" | head -1)"
  [ -n "$probe_rec" ] || setup_error "the base probe-validity control produced no role record"
  premise_field "$probe_rec" pinnedCellTargetBuilt 1
  premise_field "$probe_rec" probeTag 777
  premise_field "$probe_rec" probeMt 0
  premise_field "$probe_rec" probeRc 1
  premise_field "$probe_rec" finalizedBefore 0
  premise_field "$probe_rec" finalizedAfter 1
  premise_field "$probe_rec" done 1

  # --- existing-behavior control: the exact Home/Channel smoke runs at base ---
  cat >"$tmp/BaseExisting.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net
import LeanIn.Task.Sync

open LeanIn

namespace BaseExisting

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def offerResultText {β : Type} : LeanIn.Runtime.ParkedLane.OfferResult β → String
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

def runBase (commit : String) : IO UInt32 := do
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
  say (s!"lhc|role=existing-behavior-control|baseCommit={commit}" ++
    s!"|homeOffer1={offerResultText homeOffer1}|homeOffer2={offerResultText homeOffer2}" ++
    s!"|channelSend={sendText send1}|channelRecvClass={recvText recv1}|channelRecvValue={recvValue}" ++
    s!"|channelRecvEmpty={recvText recvEmpty}|channelSendClosed={sendText sendClosed}" ++
    s!"|channelRecvClosed={recvText recvClosed}|done=1")
  return 0

end BaseExisting

public def main (args : List String) : IO UInt32 :=
  match args with
  | commit :: _ => BaseExisting.runBase commit
  | [] => BaseExisting.runBase "unspecified"
LEAN
  bounded_build lake env lean --stdin -c "$tmp/BaseExisting.c" <"$tmp/BaseExisting.lean" \
    >"$tmp/BaseExisting.lean.log" 2>&1 ||
    setup_error "the base existing-behavior caller did not compile" "$(tail -n 30 "$tmp/BaseExisting.lean.log")"
  bounded_build lake env leanc -o "$tmp/baseExisting" "$tmp/BaseExisting.c" \
    -L .lake/build/lib -lleanin_LeanIn -lpinned_cell -lnetuv -luv >"$tmp/BaseExisting.link.log" 2>&1 ||
    setup_error "the base existing-behavior caller did not link" "$(tail -n 30 "$tmp/BaseExisting.link.log")"
  : >"$tmp/base-existing.log"
  timeout "$watchdog" "$tmp/baseExisting" "$base_commit" >"$tmp/base-existing.log" 2>&1
  local existing_rc=$?
  [ "$existing_rc" -ne 124 ] || setup_error "the base existing-behavior control did not finish before the host watchdog"
  [ "$existing_rc" -eq 0 ] || setup_error "the base existing-behavior control exited $existing_rc" "$(tail -n 30 "$tmp/base-existing.log")"
  local existing_rec
  existing_rec="$(grep '^lhc|role=existing-behavior-control|' "$tmp/base-existing.log" | head -1)"
  [ -n "$existing_rec" ] || setup_error "the base existing-behavior control produced no role record"
  premise_field "$existing_rec" homeOffer1 offered
  premise_field "$existing_rec" homeOffer2 closed
  premise_field "$existing_rec" channelSend sent
  premise_field "$existing_rec" channelRecvClass value
  premise_field "$existing_rec" channelRecvValue 5
  premise_field "$existing_rec" channelRecvEmpty empty
  premise_field "$existing_rec" channelSendClosed closed
  premise_field "$existing_rec" channelRecvClosed closed
  premise_field "$existing_rec" done 1

  printf 'lhc|role=absence-evidence|baseCommit=%s|compileRefused=1|coreSourcePresent=%s|nativeSourcePresent=%s|wakeTargetMatches=%s|slotTableMatches=%s|npLaneSlotMatches=%s|lakeTargetMatches=%s|done=1\n' \
    "$base_commit" "$core_present" "$native_present" "$wake_target_matches" "$slot_table_matches" "$np_lane_slot_matches" "$lake_target_matches"
  printf 'lhc|role=detector-validity-control|baseCommit=%s|compileAccepted=1|pinnedCellSourcePresent=%s|atomicSourcePresent=%s|pinnedCellLeanMatches=%s|npPinnedCellMatches=%s|atomicUInt64Matches=%s|npAtomicU64Matches=%s|done=1\n' \
    "$base_commit" "$pinned_lean_present" "$atomic_lean_present" "$pinned_cell_matches" "$np_pinned_cell_matches" "$atomic_u64_matches" "$np_atomic_u64_matches"
  printf 'lhc|role=equivalent-exposure-check|baseCommit=%s|ownerWakeMatches=%s|offerResultMatches=%s|recvResultMatches=%s|sendResultMatches=%s|pinnedCellMatches=%s|atomicUInt64Matches=%s|wakeTargetMatches=%s|slotTableMatches=%s|closePhaseMatches=%s|takeOutcomeMatches=%s|publishOutcomeMatches=%s|npLaneSlotMatches=%s|done=1\n' \
    "$base_commit" "$owner_wake_matches" "$offer_result_matches" "$recv_result_matches" "$send_result_matches" \
    "$pinned_cell_matches" "$atomic_u64_matches" "$wake_target_matches" "$slot_table_matches" \
    "$close_phase_matches" "$take_outcome_matches" "$publish_outcome_matches" "$np_lane_slot_matches"
  printf '%s\n' "$probe_rec"
  printf '%s\n' "$existing_rec"
}

probe_built=""
build_probe() {
  [ -n "$probe_built" ] && return 0
  probe_source
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/laneHandoffProbe.o" "$tmp/LaneHandoffProbe.c" \
    >"$tmp/probe-build.log" 2>&1 ||
    setup_error "the temporary native probe object did not compile" "$(tail -n 40 "$tmp/probe-build.log")"
  [ -s "$tmp/laneHandoffProbe.o" ] || setup_error "the temporary native probe produced no object"
  probe_built=1
}

probe_source() {
  cat >"$tmp/LaneHandoffProbe.c" <<'PROBE'
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct { uint64_t tag; } lhc_probe_t;

static _Atomic(uint64_t) g_lhc_probe_finalizers;
static lean_external_class *g_lhc_probe_class;
static pthread_once_t g_lhc_probe_once = PTHREAD_ONCE_INIT;

static void lhc_probe_finalize(void *data) {
  atomic_fetch_add_explicit(&g_lhc_probe_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void lhc_probe_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_lhc_probe_class(void) {
  g_lhc_probe_class = lean_register_external_class(lhc_probe_finalize, lhc_probe_foreach);
}

LEAN_EXPORT lean_object *lhc_probe_new(uint64_t tag) {
  pthread_once(&g_lhc_probe_once, init_lhc_probe_class);
  lhc_probe_t *payload = (lhc_probe_t *)malloc(sizeof(lhc_probe_t));
  if (payload == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "lane-handoff-core-contract: the probe payload could not be allocated")));
  payload->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_lhc_probe_class, payload));
}

LEAN_EXPORT uint64_t lhc_probe_tag(b_lean_obj_arg payload) {
  return ((lhc_probe_t *)lean_get_external_data(payload))->tag;
}

LEAN_EXPORT uint64_t lhc_probe_mt(b_lean_obj_arg payload) {
  return lean_is_mt(payload) ? 1 : 0;
}

LEAN_EXPORT uint64_t lhc_probe_rc(b_lean_obj_arg payload) {
  int rc = lean_internal_get_rc(payload);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

LEAN_EXPORT uint64_t lhc_probe_finalized(void) {
  return atomic_load_explicit(&g_lhc_probe_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *lhc_probe_reset(void) {
  atomic_store_explicit(&g_lhc_probe_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}
PROBE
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
    bounded_build lake env leanc -o "$exe" "$c" "$tmp/laneHandoffProbe.o" \
      -L .lake/build/lib -lleanin_LeanIn -llane_handoff_common -lpinned_cell -lnetuv -luv \
      >"$tmp/$module.link.log" 2>&1 ||
      setup_error "the $module caller did not link" "$(tail -n 30 "$tmp/$module.link.log")"
  else
    bounded_build lake env leanc -o "$exe" "$c" \
      -L .lake/build/lib -lleanin_LeanIn -llane_handoff_common -lpinned_cell -lnetuv -luv \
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
  count="$(grep -c "^lhc|scenario=$sel|" "$log" || true)"
  [ "$count" -eq 1 ] || setup_error "$sel produced no single record" "found $count record(s)" "log: $(tail -n 40 "$log")"
  total="$(grep -c '^lhc|' "$log" || true)"
  [ "$total" -eq 1 ] || setup_error "$sel produced an extra lhc record" "found $total lhc record(s)" "log: $(tail -n 40 "$log")"
  grep "^lhc|scenario=$sel|" "$log" | head -1
}

# =====================================================================================================
# C1 — WakeTarget routing and refusal fallback
# =====================================================================================================

c1_source() {
  cat >"$tmp/LaneHandoffC1.lean" <<'LEAN'
module

import Std
import LeanIn.Task.Basic
import LeanIn.Sched.Executor
import LeanIn.Runtime.LaneHandoff.Core

open LeanIn
open LeanIn.Runtime.LaneHandoff

namespace LaneHandoffC1

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def outcomeText : WakeOutcome → String
  | .ownerAccepted => "ownerAccepted"
  | .fallbackPushed => "fallbackPushed"

private def seqText (ids : List Nat) : String :=
  if ids.isEmpty then "none" else String.intercalate "," (ids.map toString)

private structure RouteLog where
  ownerCalls : Std.Mutex (List (Nat × LeanIn.Task.Item))
  fallbackCalls : Std.Mutex (List LeanIn.Task.Item)

private def newRouteLog : IO RouteLog := do
  let ownerCalls ← Std.Mutex.new ([] : List (Nat × LeanIn.Task.Item))
  let fallbackCalls ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  pure { ownerCalls := ownerCalls, fallbackCalls := fallbackCalls }

private def recordOwner (log : RouteLog) (worker : Nat) (item : LeanIn.Task.Item) : BaseIO Unit :=
  log.ownerCalls.atomically do modify (fun xs => xs ++ [(worker, item)])

private def recordFallback (log : RouteLog) (item : LeanIn.Task.Item) : BaseIO Unit :=
  log.fallbackCalls.atomically do modify (fun xs => xs ++ [item])

private def ownerPushWith (log : RouteLog) (worker : Nat)
    (admission : Sched.Executor.PinnedAdmission) :
    LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
  fun item => do
    recordOwner log worker item
    pure admission

private def fallbackWith (log : RouteLog) : LeanIn.Task.Item → BaseIO Unit :=
  fun item => recordFallback log item

private def ctxWith (cancel : LeanIn.Task.Cancel) (log : RouteLog)
    (admission : Sched.Executor.PinnedAdmission) : LeanIn.Task.Ctx :=
  { cancel := cancel
    resume := fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit)
    routeAt := fun (_ : Nat) (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit)
    resumeShared := fallbackWith log
    ownerWake := some (fun (i : Nat) (item : LeanIn.Task.Item) => ownerPushWith log i admission item)
    executorToken := none
    worker := 5
    workerKnown := true
    «local» := {} }

private def markedItem (observed : Std.Mutex (List Nat)) (id : Nat) : LeanIn.Task.Item :=
  LeanIn.Task.Item.ofAction (do
    observed.atomically do modify (fun xs => xs ++ [id]))

private def ownerItems (log : RouteLog) : IO (List (Nat × LeanIn.Task.Item)) :=
  log.ownerCalls.atomically do pure (← get)

private def fallbackItems (log : RouteLog) : IO (List LeanIn.Task.Item) :=
  log.fallbackCalls.atomically do pure (← get)

private def fireAndRead (items : List LeanIn.Task.Item) (observed : Std.Mutex (List Nat)) : IO (List Nat) := do
  observed.atomically do set ([] : List Nat)
  for it in items do
    LeanIn.Task.Item.fire it
  observed.atomically do pure (← get)

private structure CaseResult where
  outcome : String
  deliveredId : Nat
  ownerIds : List Nat
  fallbackIds : List Nat
  ownerCount : Nat
  fallbackCount : Nat
  ownerWorker : Nat

private def observeCase (log : RouteLog) (observed : Std.Mutex (List Nat))
    (outcome : WakeOutcome) (deliveredId : Nat) : IO CaseResult := do
  let owners ← ownerItems log
  let fallbacks ← fallbackItems log
  let ownerIds ← fireAndRead (owners.map Prod.snd) observed
  let fallbackIds ← fireAndRead fallbacks observed
  let worker := match owners with
    | (w, _) :: _ => w
    | [] => 0
  pure { outcome := outcomeText outcome
         deliveredId := deliveredId
         ownerIds := ownerIds
         fallbackIds := fallbackIds
         ownerCount := owners.length
         fallbackCount := fallbacks.length
         ownerWorker := worker }

def runC1 : IO UInt32 := do
  let cancel ← LeanIn.Task.Cancel.new

  let logA ← newRouteLog
  let obsA ← Std.Mutex.new ([] : List Nat)
  let targetA := WakeTarget.ofCtx (ctxWith cancel logA .accepted)
  let itemA := markedItem obsA 101
  let outA ← targetA.deliver itemA
  let a ← observeCase logA obsA outA 101

  let logR ← newRouteLog
  let obsR ← Std.Mutex.new ([] : List Nat)
  let targetR := WakeTarget.ofCtx (ctxWith cancel logR .refused)
  let itemR := markedItem obsR 102
  let outR ← targetR.deliver itemR
  let r ← observeCase logR obsR outR 102

  let logN ← newRouteLog
  let obsN ← Std.Mutex.new ([] : List Nat)
  let targetN := WakeTarget.ofCtx (LeanIn.Task.Ctx.unbound cancel (fallbackWith logN))
  let itemN := markedItem obsN 103
  let outN ← targetN.deliver itemN
  let n ← observeCase logN obsN outN 103

  let logS ← newRouteLog
  let obsS ← Std.Mutex.new ([] : List Nat)
  let targetS := WakeTarget.shared (fallbackWith logS)
  let itemS := markedItem obsS 104
  let outS ← targetS.deliver itemS
  let s ← observeCase logS obsS outS 104

  let logD ← newRouteLog
  let obsD ← Std.Mutex.new ([] : List Nat)
  let targetD := WakeTarget.owner (ownerPushWith logD 5 .accepted) (fallbackWith logD)
  let itemD := markedItem obsD 105
  let outD ← targetD.deliver itemD
  let d ← observeCase logD obsD outD 105

  say (s!"lhc|scenario=C1" ++
    s!"|ofCtxAcceptedOutcome={a.outcome}|ofCtxAcceptedOwnerCount={a.ownerCount}|ofCtxAcceptedOwnerWorker={a.ownerWorker}" ++
    s!"|ofCtxAcceptedFallbackCount={a.fallbackCount}|ofCtxAcceptedDeliveredId={a.deliveredId}" ++
    s!"|ofCtxAcceptedOwnerFired={seqText a.ownerIds}|ofCtxAcceptedFallbackFired={seqText a.fallbackIds}" ++
    s!"|ofCtxRefusedOutcome={r.outcome}|ofCtxRefusedOwnerCount={r.ownerCount}|ofCtxRefusedOwnerWorker={r.ownerWorker}" ++
    s!"|ofCtxRefusedFallbackCount={r.fallbackCount}|ofCtxRefusedDeliveredId={r.deliveredId}" ++
    s!"|ofCtxRefusedOwnerFired={seqText r.ownerIds}|ofCtxRefusedFallbackFired={seqText r.fallbackIds}" ++
    s!"|noOwnerOutcome={n.outcome}|noOwnerOwnerCount={n.ownerCount}|noOwnerFallbackCount={n.fallbackCount}" ++
    s!"|noOwnerDeliveredId={n.deliveredId}|noOwnerOwnerFired={seqText n.ownerIds}" ++
    s!"|noOwnerFallbackFired={seqText n.fallbackIds}" ++
    s!"|sharedOutcome={s.outcome}|sharedOwnerCount={s.ownerCount}|sharedFallbackCount={s.fallbackCount}" ++
    s!"|sharedDeliveredId={s.deliveredId}|sharedOwnerFired={seqText s.ownerIds}" ++
    s!"|sharedFallbackFired={seqText s.fallbackIds}" ++
    s!"|directOwnerOutcome={d.outcome}|directOwnerOwnerCount={d.ownerCount}" ++
    s!"|directOwnerFallbackCount={d.fallbackCount}|directOwnerOwnerWorker={d.ownerWorker}" ++
    s!"|directOwnerDeliveredId={d.deliveredId}|directOwnerOwnerFired={seqText d.ownerIds}" ++
    s!"|directOwnerFallbackFired={seqText d.fallbackIds}|done=1")
  return 0

end LaneHandoffC1

public def main (_args : List String) : IO UInt32 := LaneHandoffC1.runC1
LEAN
}

check_c1() {
  local rec="$1"
  require_lhc_fields "$rec" \
    "scenario ofCtxAcceptedOutcome ofCtxAcceptedOwnerCount ofCtxAcceptedOwnerWorker ofCtxAcceptedFallbackCount ofCtxAcceptedDeliveredId ofCtxAcceptedOwnerFired ofCtxAcceptedFallbackFired ofCtxRefusedOutcome ofCtxRefusedOwnerCount ofCtxRefusedOwnerWorker ofCtxRefusedFallbackCount ofCtxRefusedDeliveredId ofCtxRefusedOwnerFired ofCtxRefusedFallbackFired noOwnerOutcome noOwnerOwnerCount noOwnerFallbackCount noOwnerDeliveredId noOwnerOwnerFired noOwnerFallbackFired sharedOutcome sharedOwnerCount sharedFallbackCount sharedDeliveredId sharedOwnerFired sharedFallbackFired directOwnerOutcome directOwnerOwnerCount directOwnerFallbackCount directOwnerOwnerWorker directOwnerDeliveredId directOwnerOwnerFired directOwnerFallbackFired done"
  require_numeric_fields_except "$rec" \
    scenario done \
    ofCtxAcceptedOutcome ofCtxAcceptedOwnerFired ofCtxAcceptedFallbackFired \
    ofCtxRefusedOutcome ofCtxRefusedOwnerFired ofCtxRefusedFallbackFired \
    noOwnerOutcome noOwnerOwnerFired noOwnerFallbackFired \
    sharedOutcome sharedOwnerFired sharedFallbackFired \
    directOwnerOutcome directOwnerOwnerFired directOwnerFallbackFired

  local key
  for key in ofCtxAcceptedOutcome ofCtxRefusedOutcome noOwnerOutcome sharedOutcome directOwnerOutcome; do
    require_one_of "$rec" "$key" "ownerAccepted fallbackPushed"
  done

  check_fields "$rec" assert \
    scenario=C1 \
    ofCtxAcceptedOutcome=ownerAccepted ofCtxAcceptedOwnerCount=1 ofCtxAcceptedOwnerWorker=5 \
    ofCtxAcceptedFallbackCount=0 ofCtxAcceptedDeliveredId=101 \
    ofCtxRefusedOutcome=fallbackPushed ofCtxRefusedOwnerCount=1 ofCtxRefusedOwnerWorker=5 \
    ofCtxRefusedFallbackCount=1 ofCtxRefusedDeliveredId=102 \
    noOwnerOutcome=fallbackPushed noOwnerOwnerCount=0 noOwnerFallbackCount=1 noOwnerDeliveredId=103 \
    sharedOutcome=fallbackPushed sharedOwnerCount=0 sharedFallbackCount=1 sharedDeliveredId=104 \
    directOwnerOutcome=ownerAccepted directOwnerOwnerCount=1 directOwnerFallbackCount=0 \
    directOwnerOwnerWorker=5 directOwnerDeliveredId=105 \
    done=1

  local delivered
  delivered="$(field "$rec" ofCtxAcceptedDeliveredId)"
  seq_is "$rec" ofCtxAcceptedOwnerFired "$delivered"
  seq_is "$rec" ofCtxAcceptedFallbackFired ""

  delivered="$(field "$rec" ofCtxRefusedDeliveredId)"
  seq_is "$rec" ofCtxRefusedOwnerFired "$delivered"
  seq_is "$rec" ofCtxRefusedFallbackFired "$delivered"

  delivered="$(field "$rec" noOwnerDeliveredId)"
  seq_is "$rec" noOwnerOwnerFired ""
  seq_is "$rec" noOwnerFallbackFired "$delivered"

  delivered="$(field "$rec" sharedDeliveredId)"
  seq_is "$rec" sharedOwnerFired ""
  seq_is "$rec" sharedFallbackFired "$delivered"

  delivered="$(field "$rec" directOwnerDeliveredId)"
  seq_is "$rec" directOwnerOwnerFired "$delivered"
  seq_is "$rec" directOwnerFallbackFired ""

  printf 'lane-handoff-core-contract|C1|deliveredIds=101,102,103,104,105|done=1\n'
}

# =====================================================================================================
# C2 — Offer/take/close/publication conventions
# =====================================================================================================

c2_source() {
  cat >"$tmp/LaneHandoffC2.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Core

open LeanIn.Runtime.LaneHandoff

namespace LaneHandoffC2

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def boolText (b : Bool) : String := if b then "1" else "0"

private def offerClass : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def takeClass {α : Type} : TakeOutcome α → String
  | .item _ => "item"
  | .empty => "empty"
  | .closed => "closed"

private def closeClass : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def publishClass : PublishOutcome → String
  | .published => "published"
  | .occupied => "occupied"
  | .closed => "closed"
  | .outOfRange => "outOfRange"

def runC2 : IO UInt32 := do
  let oAcc : OfferOutcome := .accepted
  let oFull : OfferOutcome := .full
  let oClosed : OfferOutcome := .closed
  let tItem : TakeOutcome Nat := .item 7
  let tEmpty : TakeOutcome Nat := .empty
  let tClosed : TakeOutcome Nat := .closed
  let cOpen : ClosePhase := .open
  let cClosing : ClosePhase := .closing
  let cClosed : ClosePhase := .closed
  let pPublished : PublishOutcome := .published
  let pOccupied : PublishOutcome := .occupied
  let pClosed : PublishOutcome := .closed
  let pOut : PublishOutcome := .outOfRange

  let takeValue := match tItem with
    | .item v => v
    | _ => 0

  say (s!"lhc|scenario=C2" ++
    s!"|offerAcceptedClass={offerClass oAcc}|offerAcceptedIsAccepted={boolText oAcc.isAccepted}|offerAcceptedIsRefused={boolText oAcc.isRefused}" ++
    s!"|offerFullClass={offerClass oFull}|offerFullIsAccepted={boolText oFull.isAccepted}|offerFullIsRefused={boolText oFull.isRefused}" ++
    s!"|offerClosedClass={offerClass oClosed}|offerClosedIsAccepted={boolText oClosed.isAccepted}|offerClosedIsRefused={boolText oClosed.isRefused}" ++
    s!"|takeItemClass={takeClass tItem}|takeItemIsItem={boolText tItem.isItem}|takeItemValue={takeValue}|takeItemIsClosed={boolText tItem.isClosed}" ++
    s!"|takeEmptyClass={takeClass tEmpty}|takeEmptyIsItem={boolText tEmpty.isItem}|takeEmptyIsClosed={boolText tEmpty.isClosed}" ++
    s!"|takeClosedClass={takeClass tClosed}|takeClosedIsItem={boolText tClosed.isItem}|takeClosedIsClosed={boolText tClosed.isClosed}" ++
    s!"|closeOpenClass={closeClass cOpen}|closeOpenAcceptsOffer={boolText cOpen.acceptsOffer}|closeOpenAllowsDrain={boolText cOpen.allowsDrain}|closeOpenIsTerminal={boolText cOpen.isTerminal}" ++
    s!"|closeClosingClass={closeClass cClosing}|closeClosingAcceptsOffer={boolText cClosing.acceptsOffer}|closeClosingAllowsDrain={boolText cClosing.allowsDrain}|closeClosingIsTerminal={boolText cClosing.isTerminal}" ++
    s!"|closeClosedClass={closeClass cClosed}|closeClosedAcceptsOffer={boolText cClosed.acceptsOffer}|closeClosedAllowsDrain={boolText cClosed.allowsDrain}|closeClosedIsTerminal={boolText cClosed.isTerminal}" ++
    s!"|publishPublishedClass={publishClass pPublished}|publishPublishedIsPublished={boolText pPublished.isPublished}|publishPublishedKeepsCallerReference={boolText pPublished.keepsCallerReference}" ++
    s!"|publishOccupiedClass={publishClass pOccupied}|publishOccupiedIsPublished={boolText pOccupied.isPublished}|publishOccupiedKeepsCallerReference={boolText pOccupied.keepsCallerReference}" ++
    s!"|publishClosedClass={publishClass pClosed}|publishClosedIsPublished={boolText pClosed.isPublished}|publishClosedKeepsCallerReference={boolText pClosed.keepsCallerReference}" ++
    s!"|publishOutOfRangeClass={publishClass pOut}|publishOutOfRangeIsPublished={boolText pOut.isPublished}|publishOutOfRangeKeepsCallerReference={boolText pOut.keepsCallerReference}" ++
    s!"|done=1")
  return 0

end LaneHandoffC2

public def main (_args : List String) : IO UInt32 := LaneHandoffC2.runC2
LEAN
}

check_c2() {
  local rec="$1"
  require_lhc_fields "$rec" \
    "scenario offerAcceptedClass offerAcceptedIsAccepted offerAcceptedIsRefused offerFullClass offerFullIsAccepted offerFullIsRefused offerClosedClass offerClosedIsAccepted offerClosedIsRefused takeItemClass takeItemIsItem takeItemValue takeItemIsClosed takeEmptyClass takeEmptyIsItem takeEmptyIsClosed takeClosedClass takeClosedIsItem takeClosedIsClosed closeOpenClass closeOpenAcceptsOffer closeOpenAllowsDrain closeOpenIsTerminal closeClosingClass closeClosingAcceptsOffer closeClosingAllowsDrain closeClosingIsTerminal closeClosedClass closeClosedAcceptsOffer closeClosedAllowsDrain closeClosedIsTerminal publishPublishedClass publishPublishedIsPublished publishPublishedKeepsCallerReference publishOccupiedClass publishOccupiedIsPublished publishOccupiedKeepsCallerReference publishClosedClass publishClosedIsPublished publishClosedKeepsCallerReference publishOutOfRangeClass publishOutOfRangeIsPublished publishOutOfRangeKeepsCallerReference done"
  require_numeric_fields_except "$rec" \
    scenario done \
    offerAcceptedClass offerFullClass offerClosedClass \
    takeItemClass takeEmptyClass takeClosedClass \
    closeOpenClass closeClosingClass closeClosedClass \
    publishPublishedClass publishOccupiedClass publishClosedClass publishOutOfRangeClass

  require_one_of "$rec" offerAcceptedClass "accepted full closed"
  require_one_of "$rec" offerFullClass "accepted full closed"
  require_one_of "$rec" offerClosedClass "accepted full closed"
  require_one_of "$rec" takeItemClass "item empty closed"
  require_one_of "$rec" takeEmptyClass "item empty closed"
  require_one_of "$rec" takeClosedClass "item empty closed"
  require_one_of "$rec" closeOpenClass "open closing closed"
  require_one_of "$rec" closeClosingClass "open closing closed"
  require_one_of "$rec" closeClosedClass "open closing closed"
  require_one_of "$rec" publishPublishedClass "published occupied closed outOfRange"
  require_one_of "$rec" publishOccupiedClass "published occupied closed outOfRange"
  require_one_of "$rec" publishClosedClass "published occupied closed outOfRange"
  require_one_of "$rec" publishOutOfRangeClass "published occupied closed outOfRange"

  check_fields "$rec" assert \
    scenario=C2 \
    offerAcceptedClass=accepted offerAcceptedIsAccepted=1 offerAcceptedIsRefused=0 \
    offerFullClass=full offerFullIsAccepted=0 offerFullIsRefused=1 \
    offerClosedClass=closed offerClosedIsAccepted=0 offerClosedIsRefused=1 \
    takeItemClass=item takeItemIsItem=1 takeItemValue=7 takeItemIsClosed=0 \
    takeEmptyClass=empty takeEmptyIsItem=0 takeEmptyIsClosed=0 \
    takeClosedClass=closed takeClosedIsItem=0 takeClosedIsClosed=1 \
    closeOpenClass=open closeOpenAcceptsOffer=1 closeOpenAllowsDrain=1 closeOpenIsTerminal=0 \
    closeClosingClass=closing closeClosingAcceptsOffer=0 closeClosingAllowsDrain=1 closeClosingIsTerminal=0 \
    closeClosedClass=closed closeClosedAcceptsOffer=0 closeClosedAllowsDrain=0 closeClosedIsTerminal=1 \
    publishPublishedClass=published publishPublishedIsPublished=1 publishPublishedKeepsCallerReference=0 \
    publishOccupiedClass=occupied publishOccupiedIsPublished=0 publishOccupiedKeepsCallerReference=1 \
    publishClosedClass=closed publishClosedIsPublished=0 publishClosedKeepsCallerReference=1 \
    publishOutOfRangeClass=outOfRange publishOutOfRangeIsPublished=0 publishOutOfRangeKeepsCallerReference=1 \
    done=1

  printf 'lane-handoff-core-contract|C2|conventions=exhaustive|done=1\n'
}

# =====================================================================================================
# C3 and C4 — native slot support and probe payload
# =====================================================================================================

probe_lean_decls() {
  cat <<'LEAN'
opaque Probe : Type

@[extern "lhc_probe_new"] opaque probeNew (tag : UInt64) : IO Probe
@[extern "lhc_probe_tag"] opaque probeTag (p : @& Probe) : BaseIO UInt64
@[extern "lhc_probe_mt"] opaque probeMt (p : @& Probe) : BaseIO UInt64
@[extern "lhc_probe_rc"] opaque probeRc (p : @& Probe) : BaseIO UInt64
@[extern "lhc_probe_finalized"] opaque probeFinalized : BaseIO UInt64
@[extern "lhc_probe_reset"] opaque probeReset : BaseIO Unit
LEAN
}

if [ -z "$candidate_present" ]; then
  run_base_observation
  exit 3
fi

if [ "$scenario" = base ]; then
  setup_error "base absence observation requested, but LeanIn/Runtime/LaneHandoff/Core.lean and c/lane_handoff_common.c are present"
fi

c3_source() {
  cat >"$tmp/LaneHandoffC3.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Core

open LeanIn.Runtime.LaneHandoff

namespace LaneHandoffC3

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def publishText : PublishOutcome → String
  | .published => "published"
  | .occupied => "occupied"
  | .closed => "closed"
  | .outOfRange => "outOfRange"

private def clearText : ClearOutcome → String
  | .cleared => "cleared"
  | .empty => "empty"
  | .outOfRange => "outOfRange"
LEAN
  probe_lean_decls >>"$tmp/LaneHandoffC3.lean"
  cat >>"$tmp/LaneHandoffC3.lean" <<'LEAN'

private def controlDrop : IO (UInt64 × UInt64) := do
  let p ← probeNew 900
  let tag ← probeTag p
  let mt ← probeMt p
  pure (tag, mt)

private def borrowedPublish (t : SlotTable) (idx tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let mtBefore ← probeMt p
  let rcBefore ← probeRc p
  let out ← t.tryPublish idx p
  let mtAfter ← probeMt p
  let rcAfter ← probeRc p
  let tagOut ← probeTag p
  pure (publishText out, mtBefore, mtAfter, rcBefore, rcAfter, tagOut)

private def publishBorrowedDropCaller (t : SlotTable) (idx tag : UInt64) : IO String := do
  let p ← probeNew tag
  let out ← t.tryPublish idx p
  pure (publishText out)

private def ownedPublishSuccess (t : SlotTable) (idx tag : UInt64) :
    IO (String × UInt64 × UInt64) := do
  let p ← probeNew tag
  let mtBefore ← probeMt p
  let rcBefore ← probeRc p
  let out ← t.tryPublishOwned idx p
  pure (publishText out.outcome, mtBefore, rcBefore)

private def ownedPublishRefusal (t : SlotTable) (idx tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let mtBefore ← probeMt p
  let rcBefore ← probeRc p
  match (← t.tryPublishOwned idx p) with
  | .published =>
    pure ("published", mtBefore, rcBefore, tag, 0, 0)
  | .occupied v =>
    let tagOut ← probeTag v
    let mtOut ← probeMt v
    let rcOut ← probeRc v
    pure ("occupied", mtBefore, rcBefore, tagOut, mtOut, rcOut)
  | .closed v =>
    let tagOut ← probeTag v
    let mtOut ← probeMt v
    let rcOut ← probeRc v
    pure ("closed", mtBefore, rcBefore, tagOut, mtOut, rcOut)
  | .outOfRange v =>
    let tagOut ← probeTag v
    let mtOut ← probeMt v
    let rcOut ← probeRc v
    pure ("outOfRange", mtBefore, rcBefore, tagOut, mtOut, rcOut)

private def takeAndDrop (t : SlotTable) (idx : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64) := do
  match (← SlotTable.tryTake (α := Probe) t idx) with
  | .item v =>
    let tag ← probeTag v
    let mt ← probeMt v
    let rc ← probeRc v
    pure ("item", tag, mt, rc)
  | .empty => pure ("empty", 0, 0, 0)
  | .closed => pure ("closed", 0, 0, 0)
  | .outOfRange => pure ("outOfRange", 0, 0, 0)

def runC3 : IO UInt32 := do
  let _ ← probeReset
  let t ← SlotTable.new 3
  let cap ← t.capacity
  let initReady ← t.readyCount
  let initEmpty ← t.emptyCount
  let initClosed ← t.isClosed
  let initDestroyed ← t.isDestroyed

  let finalizedBeforeControl ← probeFinalized
  let (controlTag, controlMt) ← controlDrop
  let finalizedAfterControl ← probeFinalized

  let finalizedBeforeBorrow ← probeFinalized
  let (borrowOutcome, borrowMtBefore, borrowMtAfter, borrowRcBefore, borrowRcAfter, borrowTag) ←
    borrowedPublish t 0 10
  let finalizedAfterBorrow ← probeFinalized
  let readyAfterBorrow ← t.readyCount
  let emptyAfterBorrow ← t.emptyCount

  let finalizedBeforeOccupied ← probeFinalized
  let (occupiedOutcome, occupiedMtBefore, occupiedMtAfter, occupiedRcBefore, occupiedRcAfter, occupiedTag) ←
    borrowedPublish t 0 20
  let finalizedAfterOccupied ← probeFinalized
  let readyAfterOccupied ← t.readyCount
  let emptyAfterOccupied ← t.emptyCount

  let finalizedBeforeOutOfRange ← probeFinalized
  let (outOfRangeOutcome, outOfRangeMtBefore, outOfRangeMtAfter,
      outOfRangeRcBefore, outOfRangeRcAfter, outOfRangeTag) ←
    borrowedPublish t 99 30
  let finalizedAfterOutOfRange ← probeFinalized
  let readyAfterOutOfRange ← t.readyCount
  let emptyAfterOutOfRange ← t.emptyCount

  let finalizedBeforeTake ← probeFinalized
  let (takeOutcome, takeTag, takeMt, takeRc) ← takeAndDrop t 0
  let finalizedAfterTake ← probeFinalized
  let readyAfterTake ← t.readyCount
  let emptyAfterTake ← t.emptyCount

  let clearEmptyOutcome ← t.clear 0
  let clearOutOfRangeOutcome ← t.clear 99
  let readyAfterClearEmpty ← t.readyCount
  let emptyAfterClearEmpty ← t.emptyCount

  let finalizedBeforeOwnedPublish ← probeFinalized
  let (ownedPublishOutcome, ownedPublishMtBefore, ownedPublishRcBefore) ←
    ownedPublishSuccess t 1 40
  let finalizedAfterOwnedPublish ← probeFinalized
  let finalizedBeforeOwnedTake ← probeFinalized
  let (ownedTakeOutcome, ownedTakeTag, ownedTakeMt, ownedTakeRc) ← takeAndDrop t 1
  let finalizedAfterOwnedTake ← probeFinalized
  let readyAfterOwnedTake ← t.readyCount
  let emptyAfterOwnedTake ← t.emptyCount

  let finalizedBeforeSlot2 ← probeFinalized
  let slot2PublishOutcome ← publishBorrowedDropCaller t 2 50
  let finalizedAfterSlot2 ← probeFinalized
  let readyAfterSlot2 ← t.readyCount
  let emptyAfterSlot2 ← t.emptyCount

  let finalizedBeforeOwnedOccupied ← probeFinalized
  let (ownedOccupiedOutcome, ownedOccupiedMtBefore, ownedOccupiedRcBefore,
      ownedOccupiedTag, ownedOccupiedMt, ownedOccupiedRc) ←
    ownedPublishRefusal t 2 60
  let finalizedAfterOwnedOccupied ← probeFinalized
  let readyAfterOwnedOccupied ← t.readyCount
  let emptyAfterOwnedOccupied ← t.emptyCount

  let finalizedBeforeOwnedOutOfRange ← probeFinalized
  let (ownedOutOfRangeOutcome, ownedOutOfRangeMtBefore, ownedOutOfRangeRcBefore,
      ownedOutOfRangeTag, ownedOutOfRangeMt, ownedOutOfRangeRc) ←
    ownedPublishRefusal t 99 70
  let finalizedAfterOwnedOutOfRange ← probeFinalized

  let tc ← SlotTable.new 1
  let _ ← tc.close
  let finalizedBeforeOwnedClosed ← probeFinalized
  let (ownedClosedOutcome, ownedClosedMtBefore, ownedClosedRcBefore,
      ownedClosedTag, ownedClosedMt, ownedClosedRc) ←
    ownedPublishRefusal tc 0 80
  let finalizedAfterOwnedClosed ← probeFinalized

  let finalizedBeforeClearReady ← probeFinalized
  let clearReadyOutcome ← t.clear 2
  let finalizedAfterClearReady ← probeFinalized
  let readyAfterClearReady ← t.readyCount
  let emptyAfterClearReady ← t.emptyCount
  let clearAgainOutcome ← t.clear 2
  let clearBadOutcome ← t.clear 99

  say (s!"lhc|scenario=C3|cap={u cap}|initReady={u initReady}|initEmpty={u initEmpty}" ++
    s!"|initClosed={u initClosed}|initDestroyed={u initDestroyed}" ++
    s!"|controlTag={u controlTag}|controlMt={u controlMt}" ++
    s!"|finalizedBeforeControl={u finalizedBeforeControl}|finalizedAfterControl={u finalizedAfterControl}" ++
    s!"|borrowOutcome={borrowOutcome}|borrowMtBefore={u borrowMtBefore}|borrowMtAfter={u borrowMtAfter}" ++
    s!"|borrowRcBefore={u borrowRcBefore}|borrowRcAfter={u borrowRcAfter}|borrowTag={u borrowTag}" ++
    s!"|finalizedBeforeBorrow={u finalizedBeforeBorrow}|finalizedAfterBorrow={u finalizedAfterBorrow}" ++
    s!"|readyAfterBorrow={u readyAfterBorrow}|emptyAfterBorrow={u emptyAfterBorrow}" ++
    s!"|occupiedOutcome={occupiedOutcome}|occupiedMtBefore={u occupiedMtBefore}|occupiedMtAfter={u occupiedMtAfter}" ++
    s!"|occupiedRcBefore={u occupiedRcBefore}|occupiedRcAfter={u occupiedRcAfter}|occupiedTag={u occupiedTag}" ++
    s!"|finalizedBeforeOccupied={u finalizedBeforeOccupied}|finalizedAfterOccupied={u finalizedAfterOccupied}" ++
    s!"|readyAfterOccupied={u readyAfterOccupied}|emptyAfterOccupied={u emptyAfterOccupied}" ++
    s!"|outOfRangeOutcome={outOfRangeOutcome}|outOfRangeMtBefore={u outOfRangeMtBefore}|outOfRangeMtAfter={u outOfRangeMtAfter}" ++
    s!"|outOfRangeRcBefore={u outOfRangeRcBefore}|outOfRangeRcAfter={u outOfRangeRcAfter}|outOfRangeTag={u outOfRangeTag}" ++
    s!"|finalizedBeforeOutOfRange={u finalizedBeforeOutOfRange}|finalizedAfterOutOfRange={u finalizedAfterOutOfRange}" ++
    s!"|readyAfterOutOfRange={u readyAfterOutOfRange}|emptyAfterOutOfRange={u emptyAfterOutOfRange}" ++
    s!"|takeOutcome={takeOutcome}|takeTag={u takeTag}|takeMt={u takeMt}|takeRc={u takeRc}" ++
    s!"|finalizedBeforeTake={u finalizedBeforeTake}|finalizedAfterTake={u finalizedAfterTake}" ++
    s!"|readyAfterTake={u readyAfterTake}|emptyAfterTake={u emptyAfterTake}" ++
    s!"|clearEmptyOutcome={clearText clearEmptyOutcome}|clearOutOfRangeOutcome={clearText clearOutOfRangeOutcome}" ++
    s!"|readyAfterClearEmpty={u readyAfterClearEmpty}|emptyAfterClearEmpty={u emptyAfterClearEmpty}" ++
    s!"|ownedPublishOutcome={ownedPublishOutcome}|ownedPublishMtBefore={u ownedPublishMtBefore}|ownedPublishRcBefore={u ownedPublishRcBefore}" ++
    s!"|finalizedBeforeOwnedPublish={u finalizedBeforeOwnedPublish}|finalizedAfterOwnedPublish={u finalizedAfterOwnedPublish}" ++
    s!"|ownedTakeOutcome={ownedTakeOutcome}|ownedTakeTag={u ownedTakeTag}|ownedTakeMt={u ownedTakeMt}|ownedTakeRc={u ownedTakeRc}" ++
    s!"|finalizedBeforeOwnedTake={u finalizedBeforeOwnedTake}|finalizedAfterOwnedTake={u finalizedAfterOwnedTake}" ++
    s!"|readyAfterOwnedTake={u readyAfterOwnedTake}|emptyAfterOwnedTake={u emptyAfterOwnedTake}" ++
    s!"|slot2PublishOutcome={slot2PublishOutcome}|finalizedBeforeSlot2={u finalizedBeforeSlot2}|finalizedAfterSlot2={u finalizedAfterSlot2}" ++
    s!"|readyAfterSlot2={u readyAfterSlot2}|emptyAfterSlot2={u emptyAfterSlot2}" ++
    s!"|ownedOccupiedOutcome={ownedOccupiedOutcome}|ownedOccupiedMtBefore={u ownedOccupiedMtBefore}|ownedOccupiedRcBefore={u ownedOccupiedRcBefore}" ++
    s!"|ownedOccupiedTag={u ownedOccupiedTag}|ownedOccupiedMt={u ownedOccupiedMt}|ownedOccupiedRc={u ownedOccupiedRc}" ++
    s!"|finalizedBeforeOwnedOccupied={u finalizedBeforeOwnedOccupied}|finalizedAfterOwnedOccupied={u finalizedAfterOwnedOccupied}" ++
    s!"|readyAfterOwnedOccupied={u readyAfterOwnedOccupied}|emptyAfterOwnedOccupied={u emptyAfterOwnedOccupied}" ++
    s!"|ownedOutOfRangeOutcome={ownedOutOfRangeOutcome}|ownedOutOfRangeMtBefore={u ownedOutOfRangeMtBefore}|ownedOutOfRangeRcBefore={u ownedOutOfRangeRcBefore}" ++
    s!"|ownedOutOfRangeTag={u ownedOutOfRangeTag}|ownedOutOfRangeMt={u ownedOutOfRangeMt}|ownedOutOfRangeRc={u ownedOutOfRangeRc}" ++
    s!"|finalizedBeforeOwnedOutOfRange={u finalizedBeforeOwnedOutOfRange}|finalizedAfterOwnedOutOfRange={u finalizedAfterOwnedOutOfRange}" ++
    s!"|ownedClosedOutcome={ownedClosedOutcome}|ownedClosedMtBefore={u ownedClosedMtBefore}|ownedClosedRcBefore={u ownedClosedRcBefore}" ++
    s!"|ownedClosedTag={u ownedClosedTag}|ownedClosedMt={u ownedClosedMt}|ownedClosedRc={u ownedClosedRc}" ++
    s!"|finalizedBeforeOwnedClosed={u finalizedBeforeOwnedClosed}|finalizedAfterOwnedClosed={u finalizedAfterOwnedClosed}" ++
    s!"|clearReadyOutcome={clearText clearReadyOutcome}|finalizedBeforeClearReady={u finalizedBeforeClearReady}|finalizedAfterClearReady={u finalizedAfterClearReady}" ++
    s!"|readyAfterClearReady={u readyAfterClearReady}|emptyAfterClearReady={u emptyAfterClearReady}" ++
    s!"|clearAgainOutcome={clearText clearAgainOutcome}|clearBadOutcome={clearText clearBadOutcome}|done=1")
  return 0

end LaneHandoffC3

public def main (_args : List String) : IO UInt32 := LaneHandoffC3.runC3
LEAN
}

check_c3() {
  local rec="$1"
  require_lhc_fields "$rec" \
    "scenario cap initReady initEmpty initClosed initDestroyed controlTag controlMt finalizedBeforeControl finalizedAfterControl borrowOutcome borrowMtBefore borrowMtAfter borrowRcBefore borrowRcAfter borrowTag finalizedBeforeBorrow finalizedAfterBorrow readyAfterBorrow emptyAfterBorrow occupiedOutcome occupiedMtBefore occupiedMtAfter occupiedRcBefore occupiedRcAfter occupiedTag finalizedBeforeOccupied finalizedAfterOccupied readyAfterOccupied emptyAfterOccupied outOfRangeOutcome outOfRangeMtBefore outOfRangeMtAfter outOfRangeRcBefore outOfRangeRcAfter outOfRangeTag finalizedBeforeOutOfRange finalizedAfterOutOfRange readyAfterOutOfRange emptyAfterOutOfRange takeOutcome takeTag takeMt takeRc finalizedBeforeTake finalizedAfterTake readyAfterTake emptyAfterTake clearEmptyOutcome clearOutOfRangeOutcome readyAfterClearEmpty emptyAfterClearEmpty ownedPublishOutcome ownedPublishMtBefore ownedPublishRcBefore finalizedBeforeOwnedPublish finalizedAfterOwnedPublish ownedTakeOutcome ownedTakeTag ownedTakeMt ownedTakeRc finalizedBeforeOwnedTake finalizedAfterOwnedTake readyAfterOwnedTake emptyAfterOwnedTake slot2PublishOutcome finalizedBeforeSlot2 finalizedAfterSlot2 readyAfterSlot2 emptyAfterSlot2 ownedOccupiedOutcome ownedOccupiedMtBefore ownedOccupiedRcBefore ownedOccupiedTag ownedOccupiedMt ownedOccupiedRc finalizedBeforeOwnedOccupied finalizedAfterOwnedOccupied readyAfterOwnedOccupied emptyAfterOwnedOccupied ownedOutOfRangeOutcome ownedOutOfRangeMtBefore ownedOutOfRangeRcBefore ownedOutOfRangeTag ownedOutOfRangeMt ownedOutOfRangeRc finalizedBeforeOwnedOutOfRange finalizedAfterOwnedOutOfRange ownedClosedOutcome ownedClosedMtBefore ownedClosedRcBefore ownedClosedTag ownedClosedMt ownedClosedRc finalizedBeforeOwnedClosed finalizedAfterOwnedClosed clearReadyOutcome finalizedBeforeClearReady finalizedAfterClearReady readyAfterClearReady emptyAfterClearReady clearAgainOutcome clearBadOutcome done"
  require_numeric_fields_except "$rec" \
    scenario done \
    borrowOutcome occupiedOutcome outOfRangeOutcome takeOutcome clearEmptyOutcome clearOutOfRangeOutcome \
    ownedPublishOutcome ownedTakeOutcome slot2PublishOutcome ownedOccupiedOutcome ownedOutOfRangeOutcome \
    ownedClosedOutcome clearReadyOutcome clearAgainOutcome clearBadOutcome

  local key
  for key in borrowOutcome occupiedOutcome outOfRangeOutcome ownedPublishOutcome slot2PublishOutcome \
    ownedOccupiedOutcome ownedOutOfRangeOutcome ownedClosedOutcome; do
    require_one_of "$rec" "$key" "published occupied closed outOfRange"
  done
  for key in takeOutcome ownedTakeOutcome; do
    require_one_of "$rec" "$key" "item empty closed outOfRange"
  done
  for key in clearEmptyOutcome clearOutOfRangeOutcome clearAgainOutcome clearBadOutcome clearReadyOutcome; do
    require_one_of "$rec" "$key" "cleared empty outOfRange"
  done

  # Same-run positive controls for the probe readers and the fixture's staging.
  check_fields "$rec" premise \
    controlTag=900 controlMt=0 finalizedBeforeControl=0
  premise_add "$rec" finalizedAfterControl finalizedBeforeControl 1 \
    "the finalizer reader did not count the control payload's drop"

  check_fields "$rec" premise \
    borrowMtBefore=0 borrowRcBefore=1 \
    occupiedMtBefore=0 occupiedRcBefore=1 \
    outOfRangeMtBefore=0 outOfRangeRcBefore=1 \
    ownedPublishMtBefore=0 ownedPublishRcBefore=1 \
    ownedOccupiedMtBefore=0 ownedOccupiedRcBefore=1 \
    ownedOutOfRangeMtBefore=0 ownedOutOfRangeRcBefore=1 \
    ownedClosedMtBefore=0 ownedClosedRcBefore=1

  check_fields "$rec" assert \
    scenario=C3 cap=3 initReady=0 initEmpty=3 initClosed=0 initDestroyed=0 \
    borrowOutcome=published borrowMtAfter=1 borrowTag=10 \
    readyAfterBorrow=1 emptyAfterBorrow=2 \
    occupiedOutcome=occupied occupiedMtAfter=0 occupiedTag=20 \
    readyAfterOccupied=1 emptyAfterOccupied=2 \
    outOfRangeOutcome=outOfRange outOfRangeMtAfter=0 outOfRangeTag=30 \
    readyAfterOutOfRange=1 emptyAfterOutOfRange=2 \
    takeOutcome=item takeTag=10 takeMt=1 takeRc=1 \
    readyAfterTake=0 emptyAfterTake=3 \
    clearEmptyOutcome=empty clearOutOfRangeOutcome=outOfRange \
    readyAfterClearEmpty=0 emptyAfterClearEmpty=3 \
    ownedPublishOutcome=published \
    ownedTakeOutcome=item ownedTakeTag=40 ownedTakeMt=1 ownedTakeRc=1 \
    readyAfterOwnedTake=0 emptyAfterOwnedTake=3 \
    slot2PublishOutcome=published readyAfterSlot2=1 emptyAfterSlot2=2 \
    ownedOccupiedOutcome=occupied ownedOccupiedTag=60 ownedOccupiedMt=0 ownedOccupiedRc=1 \
    readyAfterOwnedOccupied=1 emptyAfterOwnedOccupied=2 \
    ownedOutOfRangeOutcome=outOfRange ownedOutOfRangeTag=70 ownedOutOfRangeMt=0 ownedOutOfRangeRc=1 \
    ownedClosedOutcome=closed ownedClosedTag=80 ownedClosedMt=0 ownedClosedRc=1 \
    clearReadyOutcome=cleared readyAfterClearReady=0 emptyAfterClearReady=3 \
    clearAgainOutcome=empty clearBadOutcome=outOfRange \
    done=1

  assert_add "$rec" borrowRcAfter borrowRcBefore 1 "borrowed publish did not retain exactly one reference"
  assert_add "$rec" finalizedAfterBorrow finalizedBeforeBorrow 0 \
    "dropping the caller's reference released the borrowed payload while the slot held it"
  assert_add "$rec" occupiedRcAfter occupiedRcBefore 0 "occupied refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterOccupied finalizedBeforeOccupied 1 \
    "occupied refused payload was not freed once when the caller dropped it"
  assert_add "$rec" outOfRangeRcAfter outOfRangeRcBefore 0 "out-of-range refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterOutOfRange finalizedBeforeOutOfRange 1 \
    "out-of-range refused payload was not freed once when the caller dropped it"
  assert_add "$rec" finalizedAfterTake finalizedBeforeTake 1 \
    "taken payload was not freed once when the caller dropped it"
  assert_add "$rec" finalizedAfterOwnedPublish finalizedBeforeOwnedPublish 0 \
    "owned publish to a free slot dropped the payload before the slot held it"
  assert_add "$rec" finalizedAfterOwnedTake finalizedBeforeOwnedTake 1 \
    "owned-published payload was not freed once when the caller dropped it after take"
  assert_add "$rec" finalizedAfterSlot2 finalizedBeforeSlot2 0 \
    "dropping the caller's borrowed reference finalized the payload while slot 2 held it"
  assert_add "$rec" ownedOccupiedRc ownedOccupiedRcBefore 0 \
    "owned occupied refusal did not hand back the same unmarked reference"
  assert_add "$rec" finalizedAfterOwnedOccupied finalizedBeforeOwnedOccupied 1 \
    "owned occupied refusal value was not freed once when dropped"
  assert_add "$rec" ownedOutOfRangeRc ownedOutOfRangeRcBefore 0 \
    "owned out-of-range refusal did not hand back the same unmarked reference"
  assert_add "$rec" finalizedAfterOwnedOutOfRange finalizedBeforeOwnedOutOfRange 1 \
    "owned out-of-range refusal value was not freed once when dropped"
  assert_add "$rec" ownedClosedRc ownedClosedRcBefore 0 \
    "owned closed refusal did not hand back the same unmarked reference"
  assert_add "$rec" finalizedAfterOwnedClosed finalizedBeforeOwnedClosed 1 \
    "owned closed refusal value was not freed once when dropped"
  assert_add "$rec" finalizedAfterClearReady finalizedBeforeClearReady 1 \
    "clear on a ready slot did not drop its reference exactly once"

  printf 'lane-handoff-core-contract|C3|slots=3|done=1\n'
}

c4_source() {
  cat >"$tmp/LaneHandoffC4.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Core

open LeanIn.Runtime.LaneHandoff

namespace LaneHandoffC4

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def publishText : PublishOutcome → String
  | .published => "published"
  | .occupied => "occupied"
  | .closed => "closed"
  | .outOfRange => "outOfRange"

private def clearText : ClearOutcome → String
  | .cleared => "cleared"
  | .empty => "empty"
  | .outOfRange => "outOfRange"
LEAN
  probe_lean_decls >>"$tmp/LaneHandoffC4.lean"
  cat >>"$tmp/LaneHandoffC4.lean" <<'LEAN'

private def controlDrop : IO (UInt64 × UInt64) := do
  let p ← probeNew 901
  let tag ← probeTag p
  let mt ← probeMt p
  pure (tag, mt)

private def borrowedPublish (t : SlotTable) (idx tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let mtBefore ← probeMt p
  let rcBefore ← probeRc p
  let out ← t.tryPublish idx p
  let mtAfter ← probeMt p
  let rcAfter ← probeRc p
  let tagOut ← probeTag p
  pure (publishText out, mtBefore, mtAfter, rcBefore, rcAfter, tagOut)

private def publishBorrowedDropCaller (t : SlotTable) (idx tag : UInt64) : IO String := do
  let p ← probeNew tag
  let out ← t.tryPublish idx p
  pure (publishText out)

private def ownedPublishRefusal (t : SlotTable) (idx tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let mtBefore ← probeMt p
  let rcBefore ← probeRc p
  match (← t.tryPublishOwned idx p) with
  | .published =>
    pure ("published", mtBefore, rcBefore, tag, 0, 0)
  | .occupied v =>
    let tagOut ← probeTag v
    let mtOut ← probeMt v
    let rcOut ← probeRc v
    pure ("occupied", mtBefore, rcBefore, tagOut, mtOut, rcOut)
  | .closed v =>
    let tagOut ← probeTag v
    let mtOut ← probeMt v
    let rcOut ← probeRc v
    pure ("closed", mtBefore, rcBefore, tagOut, mtOut, rcOut)
  | .outOfRange v =>
    let tagOut ← probeTag v
    let mtOut ← probeMt v
    let rcOut ← probeRc v
    pure ("outOfRange", mtBefore, rcBefore, tagOut, mtOut, rcOut)

private def takeAndDrop (t : SlotTable) (idx : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64) := do
  match (← SlotTable.tryTake (α := Probe) t idx) with
  | .item v =>
    let tag ← probeTag v
    let mt ← probeMt v
    let rc ← probeRc v
    pure ("item", tag, mt, rc)
  | .empty => pure ("empty", 0, 0, 0)
  | .closed => pure ("closed", 0, 0, 0)
  | .outOfRange => pure ("outOfRange", 0, 0, 0)

private def publishAndDropTable (tag : UInt64) : IO String := do
  let t ← SlotTable.new 1
  let p ← probeNew tag
  let out ← t.tryPublish 0 p
  pure (publishText out)

def runC4 : IO UInt32 := do
  let _ ← probeReset
  let finalizedBeforeControl ← probeFinalized
  let (controlTag, controlMt) ← controlDrop
  let finalizedAfterControl ← probeFinalized

  let t ← SlotTable.new 3
  let closePublish0Outcome ← publishBorrowedDropCaller t 0 110
  let closePublish1Outcome ← publishBorrowedDropCaller t 1 111
  let closeTableReady ← t.readyCount
  let closeTableEmpty ← t.emptyCount
  let closeTableClosedBefore ← t.isClosed
  let closeTableDestroyedBefore ← t.isDestroyed
  let finalizedBeforeClose ← probeFinalized
  let _ ← t.close
  let afterCloseClosed ← t.isClosed
  let afterCloseDestroyed ← t.isDestroyed
  let afterCloseReady ← t.readyCount
  let afterCloseEmpty ← t.emptyCount

  let finalizedBeforeCloseBorrowed ← probeFinalized
  let (closeBorrowedOutcome, closeBorrowedMtBefore, closeBorrowedMtAfter,
      closeBorrowedRcBefore, closeBorrowedRcAfter, closeBorrowedTag) ←
    borrowedPublish t 2 112
  let finalizedAfterCloseBorrowed ← probeFinalized
  let readyAfterCloseBorrowed ← t.readyCount
  let emptyAfterCloseBorrowed ← t.emptyCount

  let finalizedBeforeCloseOwned ← probeFinalized
  let (closeOwnedOutcome, closeOwnedMtBefore, closeOwnedRcBefore,
      closeOwnedTag, closeOwnedMt, closeOwnedRc) ←
    ownedPublishRefusal t 2 113
  let finalizedAfterCloseOwned ← probeFinalized
  let readyAfterCloseOwned ← t.readyCount
  let emptyAfterCloseOwned ← t.emptyCount

  let finalizedBeforeCloseTake0 ← probeFinalized
  let (closeTake0Outcome, closeTake0Tag, closeTake0Mt, closeTake0Rc) ← takeAndDrop t 0
  let finalizedAfterCloseTake0 ← probeFinalized
  let finalizedBeforeCloseTake1 ← probeFinalized
  let (closeTake1Outcome, closeTake1Tag, closeTake1Mt, closeTake1Rc) ← takeAndDrop t 1
  let finalizedAfterCloseTake1 ← probeFinalized
  let (closedTakeEmptyOutcome, _, _, _) ← takeAndDrop t 0
  let readyAfterCloseDrain ← t.readyCount
  let emptyAfterCloseDrain ← t.emptyCount
  let closedAfterCloseDrain ← t.isClosed
  let destroyedAfterCloseDrain ← t.isDestroyed
  let closedClearEmptyOutcome ← t.clear 0

  let d ← SlotTable.new 2
  let destroyPublish0Outcome ← publishBorrowedDropCaller d 0 120
  let destroyPublish1Outcome ← publishBorrowedDropCaller d 1 121
  let destroyTableReady ← d.readyCount
  let destroyTableEmpty ← d.emptyCount
  let finalizedBeforeDestroy ← probeFinalized
  let _ ← d.destroy
  let destroyAfterDestroyed ← d.isDestroyed
  let destroyAfterClosed ← d.isClosed
  let destroyAfterReady ← d.readyCount
  let destroyAfterEmpty ← d.emptyCount
  let finalizedAfterDestroy ← probeFinalized
  let _ ← d.destroy
  let finalizedAfterSecondDestroy ← probeFinalized

  let finalizedBeforeLateBorrow ← probeFinalized
  let (lateBorrowOutcome, lateBorrowMtBefore, lateBorrowMtAfter,
      lateBorrowRcBefore, lateBorrowRcAfter, lateBorrowTag) ←
    borrowedPublish d 0 122
  let finalizedAfterLateBorrow ← probeFinalized
  let finalizedBeforeLateOwned ← probeFinalized
  let (lateOwnedOutcome, lateOwnedMtBefore, lateOwnedRcBefore,
      lateOwnedTag, lateOwnedMt, lateOwnedRc) ←
    ownedPublishRefusal d 0 123
  let finalizedAfterLateOwned ← probeFinalized
  let (lateTakeOutcome, _, _, _) ← takeAndDrop d 0
  let lateClearOutcome ← d.clear 0
  let destroyReadyAfterLate ← d.readyCount
  let destroyEmptyAfterLate ← d.emptyCount
  let destroyClosedAfterLate ← d.isClosed
  let destroyDestroyedAfterLate ← d.isDestroyed

  let finalizedBeforeTableDrop ← probeFinalized
  let finalizerTableOutcome ← publishAndDropTable 130
  let finalizedAfterTableDrop ← probeFinalized

  say (s!"lhc|scenario=C4|controlTag={u controlTag}|controlMt={u controlMt}" ++
    s!"|finalizedBeforeControl={u finalizedBeforeControl}|finalizedAfterControl={u finalizedAfterControl}" ++
    s!"|closePublish0Outcome={closePublish0Outcome}|closePublish1Outcome={closePublish1Outcome}" ++
    s!"|closeTableReady={u closeTableReady}|closeTableEmpty={u closeTableEmpty}" ++
    s!"|closeTableClosedBefore={u closeTableClosedBefore}|closeTableDestroyedBefore={u closeTableDestroyedBefore}" ++
    s!"|finalizedBeforeClose={u finalizedBeforeClose}" ++
    s!"|afterCloseClosed={u afterCloseClosed}|afterCloseDestroyed={u afterCloseDestroyed}" ++
    s!"|afterCloseReady={u afterCloseReady}|afterCloseEmpty={u afterCloseEmpty}" ++
    s!"|closeBorrowedOutcome={closeBorrowedOutcome}|closeBorrowedMtBefore={u closeBorrowedMtBefore}|closeBorrowedMtAfter={u closeBorrowedMtAfter}" ++
    s!"|closeBorrowedRcBefore={u closeBorrowedRcBefore}|closeBorrowedRcAfter={u closeBorrowedRcAfter}|closeBorrowedTag={u closeBorrowedTag}" ++
    s!"|finalizedBeforeCloseBorrowed={u finalizedBeforeCloseBorrowed}|finalizedAfterCloseBorrowed={u finalizedAfterCloseBorrowed}" ++
    s!"|readyAfterCloseBorrowed={u readyAfterCloseBorrowed}|emptyAfterCloseBorrowed={u emptyAfterCloseBorrowed}" ++
    s!"|closeOwnedOutcome={closeOwnedOutcome}|closeOwnedMtBefore={u closeOwnedMtBefore}|closeOwnedRcBefore={u closeOwnedRcBefore}" ++
    s!"|closeOwnedTag={u closeOwnedTag}|closeOwnedMt={u closeOwnedMt}|closeOwnedRc={u closeOwnedRc}" ++
    s!"|finalizedBeforeCloseOwned={u finalizedBeforeCloseOwned}|finalizedAfterCloseOwned={u finalizedAfterCloseOwned}" ++
    s!"|readyAfterCloseOwned={u readyAfterCloseOwned}|emptyAfterCloseOwned={u emptyAfterCloseOwned}" ++
    s!"|closeTake0Outcome={closeTake0Outcome}|closeTake0Tag={u closeTake0Tag}|closeTake0Mt={u closeTake0Mt}|closeTake0Rc={u closeTake0Rc}" ++
    s!"|finalizedBeforeCloseTake0={u finalizedBeforeCloseTake0}|finalizedAfterCloseTake0={u finalizedAfterCloseTake0}" ++
    s!"|closeTake1Outcome={closeTake1Outcome}|closeTake1Tag={u closeTake1Tag}|closeTake1Mt={u closeTake1Mt}|closeTake1Rc={u closeTake1Rc}" ++
    s!"|finalizedBeforeCloseTake1={u finalizedBeforeCloseTake1}|finalizedAfterCloseTake1={u finalizedAfterCloseTake1}" ++
    s!"|closedTakeEmptyOutcome={closedTakeEmptyOutcome}|readyAfterCloseDrain={u readyAfterCloseDrain}" ++
    s!"|emptyAfterCloseDrain={u emptyAfterCloseDrain}|closedAfterCloseDrain={u closedAfterCloseDrain}" ++
    s!"|destroyedAfterCloseDrain={u destroyedAfterCloseDrain}" ++
    s!"|closedClearEmptyOutcome={clearText closedClearEmptyOutcome}" ++
    s!"|destroyPublish0Outcome={destroyPublish0Outcome}|destroyPublish1Outcome={destroyPublish1Outcome}" ++
    s!"|destroyTableReady={u destroyTableReady}|destroyTableEmpty={u destroyTableEmpty}" ++
    s!"|destroyAfterDestroyed={u destroyAfterDestroyed}|destroyAfterClosed={u destroyAfterClosed}" ++
    s!"|destroyAfterReady={u destroyAfterReady}|destroyAfterEmpty={u destroyAfterEmpty}" ++
    s!"|finalizedBeforeDestroy={u finalizedBeforeDestroy}|finalizedAfterDestroy={u finalizedAfterDestroy}" ++
    s!"|finalizedAfterSecondDestroy={u finalizedAfterSecondDestroy}" ++
    s!"|lateBorrowOutcome={lateBorrowOutcome}|lateBorrowMtBefore={u lateBorrowMtBefore}|lateBorrowMtAfter={u lateBorrowMtAfter}" ++
    s!"|lateBorrowRcBefore={u lateBorrowRcBefore}|lateBorrowRcAfter={u lateBorrowRcAfter}|lateBorrowTag={u lateBorrowTag}" ++
    s!"|finalizedBeforeLateBorrow={u finalizedBeforeLateBorrow}|finalizedAfterLateBorrow={u finalizedAfterLateBorrow}" ++
    s!"|lateOwnedOutcome={lateOwnedOutcome}|lateOwnedMtBefore={u lateOwnedMtBefore}|lateOwnedRcBefore={u lateOwnedRcBefore}" ++
    s!"|lateOwnedTag={u lateOwnedTag}|lateOwnedMt={u lateOwnedMt}|lateOwnedRc={u lateOwnedRc}" ++
    s!"|finalizedBeforeLateOwned={u finalizedBeforeLateOwned}|finalizedAfterLateOwned={u finalizedAfterLateOwned}" ++
    s!"|lateTakeOutcome={lateTakeOutcome}|lateClearOutcome={clearText lateClearOutcome}" ++
    s!"|destroyReadyAfterLate={u destroyReadyAfterLate}|destroyEmptyAfterLate={u destroyEmptyAfterLate}" ++
    s!"|destroyClosedAfterLate={u destroyClosedAfterLate}|destroyDestroyedAfterLate={u destroyDestroyedAfterLate}" ++
    s!"|finalizerTableOutcome={finalizerTableOutcome}" ++
    s!"|finalizedBeforeTableDrop={u finalizedBeforeTableDrop}|finalizedAfterTableDrop={u finalizedAfterTableDrop}|done=1")
  return 0

end LaneHandoffC4

public def main (_args : List String) : IO UInt32 := LaneHandoffC4.runC4
LEAN
}

check_c4() {
  local rec="$1"
  require_lhc_fields "$rec" \
    "scenario controlTag controlMt finalizedBeforeControl finalizedAfterControl closePublish0Outcome closePublish1Outcome closeTableReady closeTableEmpty closeTableClosedBefore closeTableDestroyedBefore finalizedBeforeClose afterCloseClosed afterCloseDestroyed afterCloseReady afterCloseEmpty closeBorrowedOutcome closeBorrowedMtBefore closeBorrowedMtAfter closeBorrowedRcBefore closeBorrowedRcAfter closeBorrowedTag finalizedBeforeCloseBorrowed finalizedAfterCloseBorrowed readyAfterCloseBorrowed emptyAfterCloseBorrowed closeOwnedOutcome closeOwnedMtBefore closeOwnedRcBefore closeOwnedTag closeOwnedMt closeOwnedRc finalizedBeforeCloseOwned finalizedAfterCloseOwned readyAfterCloseOwned emptyAfterCloseOwned closeTake0Outcome closeTake0Tag closeTake0Mt closeTake0Rc finalizedBeforeCloseTake0 finalizedAfterCloseTake0 closeTake1Outcome closeTake1Tag closeTake1Mt closeTake1Rc finalizedBeforeCloseTake1 finalizedAfterCloseTake1 closedTakeEmptyOutcome readyAfterCloseDrain emptyAfterCloseDrain closedAfterCloseDrain destroyedAfterCloseDrain closedClearEmptyOutcome destroyPublish0Outcome destroyPublish1Outcome destroyTableReady destroyTableEmpty destroyAfterDestroyed destroyAfterClosed destroyAfterReady destroyAfterEmpty finalizedBeforeDestroy finalizedAfterDestroy finalizedAfterSecondDestroy lateBorrowOutcome lateBorrowMtBefore lateBorrowMtAfter lateBorrowRcBefore lateBorrowRcAfter lateBorrowTag finalizedBeforeLateBorrow finalizedAfterLateBorrow lateOwnedOutcome lateOwnedMtBefore lateOwnedRcBefore lateOwnedTag lateOwnedMt lateOwnedRc finalizedBeforeLateOwned finalizedAfterLateOwned lateTakeOutcome lateClearOutcome destroyReadyAfterLate destroyEmptyAfterLate destroyClosedAfterLate destroyDestroyedAfterLate finalizerTableOutcome finalizedBeforeTableDrop finalizedAfterTableDrop done"
  require_numeric_fields_except "$rec" \
    scenario done \
    closePublish0Outcome closePublish1Outcome closeBorrowedOutcome closeOwnedOutcome \
    closeTake0Outcome closeTake1Outcome closedTakeEmptyOutcome closedClearEmptyOutcome \
    destroyPublish0Outcome destroyPublish1Outcome lateBorrowOutcome lateOwnedOutcome \
    lateTakeOutcome lateClearOutcome finalizerTableOutcome

  local key
  for key in closePublish0Outcome closePublish1Outcome closeBorrowedOutcome closeOwnedOutcome \
    destroyPublish0Outcome destroyPublish1Outcome lateBorrowOutcome lateOwnedOutcome finalizerTableOutcome; do
    require_one_of "$rec" "$key" "published occupied closed outOfRange"
  done
  for key in closeTake0Outcome closeTake1Outcome closedTakeEmptyOutcome lateTakeOutcome; do
    require_one_of "$rec" "$key" "item empty closed outOfRange"
  done
  for key in closedClearEmptyOutcome lateClearOutcome; do
    require_one_of "$rec" "$key" "cleared empty outOfRange"
  done

  # Positive control for the probe readers and finalizer count.
  check_fields "$rec" premise controlTag=901 controlMt=0 finalizedBeforeControl=0
  premise_add "$rec" finalizedAfterControl finalizedBeforeControl 1 \
    "the finalizer reader did not count the control payload's drop"

  # Staged premises: two ready payloads before close and before destroy.
  check_fields "$rec" premise \
    closePublish0Outcome=published closePublish1Outcome=published \
    closeTableReady=2 closeTableEmpty=1 closeTableClosedBefore=0 closeTableDestroyedBefore=0 \
    closeBorrowedMtBefore=0 closeBorrowedRcBefore=1 \
    closeOwnedMtBefore=0 closeOwnedRcBefore=1 \
    destroyPublish0Outcome=published destroyPublish1Outcome=published \
    destroyTableReady=2 destroyTableEmpty=0 \
    lateBorrowMtBefore=0 lateBorrowRcBefore=1 \
    lateOwnedMtBefore=0 lateOwnedRcBefore=1

  check_fields "$rec" assert \
    scenario=C4 \
    afterCloseClosed=1 afterCloseDestroyed=0 afterCloseReady=2 afterCloseEmpty=1 \
    closeBorrowedOutcome=closed closeBorrowedMtAfter=0 closeBorrowedTag=112 \
    readyAfterCloseBorrowed=2 emptyAfterCloseBorrowed=1 \
    closeOwnedOutcome=closed closeOwnedTag=113 closeOwnedMt=0 closeOwnedRc=1 \
    readyAfterCloseOwned=2 emptyAfterCloseOwned=1 \
    closeTake0Outcome=item closeTake0Tag=110 closeTake0Mt=1 closeTake0Rc=1 \
    closeTake1Outcome=item closeTake1Tag=111 closeTake1Mt=1 closeTake1Rc=1 \
    closedTakeEmptyOutcome=closed \
    readyAfterCloseDrain=0 emptyAfterCloseDrain=3 closedAfterCloseDrain=1 destroyedAfterCloseDrain=0 \
    closedClearEmptyOutcome=empty \
    destroyAfterDestroyed=1 destroyAfterClosed=1 destroyAfterReady=0 destroyAfterEmpty=2 \
    lateBorrowOutcome=closed lateBorrowMtAfter=0 lateBorrowTag=122 \
    lateOwnedOutcome=closed lateOwnedTag=123 lateOwnedMt=0 lateOwnedRc=1 \
    lateTakeOutcome=closed lateClearOutcome=empty \
    destroyReadyAfterLate=0 destroyEmptyAfterLate=2 destroyClosedAfterLate=1 destroyDestroyedAfterLate=1 \
    finalizerTableOutcome=published \
    done=1

  assert_add "$rec" closeBorrowedRcAfter closeBorrowedRcBefore 0 \
    "borrowed close refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterCloseBorrowed finalizedBeforeCloseBorrowed 1 \
    "borrowed close refusal payload was not freed once when the caller dropped it"
  assert_add "$rec" closeOwnedRc closeOwnedRcBefore 0 \
    "owned close refusal did not hand back the same unmarked reference"
  assert_add "$rec" finalizedAfterCloseOwned finalizedBeforeCloseOwned 1 \
    "owned close refusal value was not freed once when dropped"
  assert_add "$rec" finalizedAfterCloseTake0 finalizedBeforeCloseTake0 1 \
    "first ready slot of the closed table was not freed once when taken and dropped"
  assert_add "$rec" finalizedAfterCloseTake1 finalizedBeforeCloseTake1 1 \
    "second ready slot of the closed table was not freed once when taken and dropped"
  assert_add "$rec" finalizedAfterDestroy finalizedBeforeDestroy 2 \
    "destroy did not release both residual payloads exactly once"
  assert_add "$rec" finalizedAfterSecondDestroy finalizedAfterDestroy 0 \
    "a second destroy released a residual payload again"
  assert_add "$rec" lateBorrowRcAfter lateBorrowRcBefore 0 \
    "late borrowed refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterLateBorrow finalizedBeforeLateBorrow 1 \
    "late borrowed refusal payload was not freed once when the caller dropped it"
  assert_add "$rec" lateOwnedRc lateOwnedRcBefore 0 \
    "late owned refusal did not hand back the same unmarked reference"
  assert_add "$rec" finalizedAfterLateOwned finalizedBeforeLateOwned 1 \
    "late owned refusal value was not freed once when dropped"
  assert_add "$rec" finalizedAfterTableDrop finalizedBeforeTableDrop 1 \
    "the table finalizer did not release its one residual payload exactly once"

  # The close table's ready payloads were still held at close time: no payload finalizer ran before destroy/take.
  assert_eq_fields "$rec" finalizedBeforeClose finalizedAfterControl \
    "publishing the close table's two ready payloads released a payload early"

  printf 'lane-handoff-core-contract|C4|close=1|destroy=1|finalizer=1|done=1\n'
}

# =====================================================================================================
# C5 — import/link alongside ParkedLane.Home and Task.Sync.Channel
# =====================================================================================================

c5_source() {
  cat >"$tmp/LaneHandoffC5.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Core
import LeanIn.Runtime.Net
import LeanIn.Task.Sync

open LeanIn
open LeanIn.Runtime.LaneHandoff

namespace LaneHandoffC5

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def offerResultText {β : Type} : LeanIn.Runtime.ParkedLane.OfferResult β → String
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

def runC5 : IO UInt32 := do
  let slot ← SlotTable.new 1
  let slotCapacity ← slot.capacity
  let slotReady ← slot.readyCount
  let slotEmpty ← slot.emptyCount

  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel noPush
  let target := WakeTarget.ofCtx ctx
  let wakeOutcome ← target.deliver (LeanIn.Task.Item.ofAction (pure ()))
  let wakeText := match wakeOutcome with
    | .ownerAccepted => "ownerAccepted"
    | .fallbackPushed => "fallbackPushed"

  let home : LeanIn.Runtime.ParkedLane.Home Nat Nat ←
    LeanIn.Runtime.ParkedLane.Home.new 2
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

  say (s!"lhc|scenario=C5|slotCapacity={u slotCapacity}|slotReady={u slotReady}|slotEmpty={u slotEmpty}" ++
    s!"|wakeOutcome={wakeText}|homeOffer1={offerResultText homeOffer1}|homeOffer2={offerResultText homeOffer2}" ++
    s!"|channelSend={sendText send1}|channelRecvClass={recvText recv1}|channelRecvValue={recvValue}" ++
    s!"|channelRecvEmpty={recvText recvEmpty}|channelSendClosed={sendText sendClosed}" ++
    s!"|channelRecvClosed={recvText recvClosed}|done=1")
  return 0

end LaneHandoffC5

public def main (_args : List String) : IO UInt32 := LaneHandoffC5.runC5
LEAN
}

check_c5() {
  local rec="$1"
  require_lhc_fields "$rec" \
    "scenario slotCapacity slotReady slotEmpty wakeOutcome homeOffer1 homeOffer2 channelSend channelRecvClass channelRecvValue channelRecvEmpty channelSendClosed channelRecvClosed done"
  require_numeric_fields_except "$rec" \
    scenario done wakeOutcome homeOffer1 homeOffer2 channelSend channelRecvClass channelRecvEmpty channelSendClosed channelRecvClosed

  require_one_of "$rec" wakeOutcome "ownerAccepted fallbackPushed"
  require_one_of "$rec" homeOffer1 "offered full closed"
  require_one_of "$rec" homeOffer2 "offered full closed"
  require_one_of "$rec" channelSend "sent full closed"
  require_one_of "$rec" channelRecvClass "value empty closed"
  require_one_of "$rec" channelRecvEmpty "value empty closed"
  require_one_of "$rec" channelSendClosed "sent full closed"
  require_one_of "$rec" channelRecvClosed "value empty closed"

  check_fields "$rec" assert \
    scenario=C5 \
    slotCapacity=1 slotReady=0 slotEmpty=1 \
    wakeOutcome=fallbackPushed \
    homeOffer1=offered homeOffer2=closed \
    channelSend=sent channelRecvClass=value channelRecvValue=5 \
    channelRecvEmpty=empty channelSendClosed=closed channelRecvClosed=closed \
    done=1

  printf 'lane-handoff-core-contract|C5|import=link|home=ok|channel=ok|done=1\n'
}

# =====================================================================================================
# Dispatch
# =====================================================================================================

case "$scenario" in
C1)
  c1_source
  build_caller LaneHandoffC1 "$tmp/laneHandoffC1" no
  rec="$(run_caller "$tmp/laneHandoffC1" C1)"
  check_c1 "$rec"
  ;;
C2)
  c2_source
  build_caller LaneHandoffC2 "$tmp/laneHandoffC2" no
  rec="$(run_caller "$tmp/laneHandoffC2" C2)"
  check_c2 "$rec"
  ;;
C3)
  c3_source
  build_caller LaneHandoffC3 "$tmp/laneHandoffC3" yes
  rec="$(run_caller "$tmp/laneHandoffC3" C3)"
  check_c3 "$rec"
  ;;
C4)
  c4_source
  build_caller LaneHandoffC4 "$tmp/laneHandoffC4" yes
  rec="$(run_caller "$tmp/laneHandoffC4" C4)"
  check_c4 "$rec"
  ;;
C5)
  c5_source
  build_caller LaneHandoffC5 "$tmp/laneHandoffC5" no
  rec="$(run_caller "$tmp/laneHandoffC5" C5)"
  check_c5 "$rec"
  ;;
esac

exit 0

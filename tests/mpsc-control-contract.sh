#!/usr/bin/env bash
#
# MPSC control-priority contract. See tests/mpsc-control-contract.md.
#
# MH7 drives the public module and type boundary: exhaustive matches over the public result inductives,
# TurnResult field projections, keepaliveDue, a typed IO turn on an empty open queue, and capacity refusal.
# MC1 drives independent capacities and bounded control-before-data turns, including a control flood.
# MC2 drives keepalive as an owner-local flag that consumes no control capacity.
# MC3 drives the drain-settled predicate and control-priority shutdown arbitration.
# MC4 drives control producer park, cancellation, wake, and seal release on the Mpsc control queue.
# MC5 drives control-slot ownership with a temporary native probe class: marking, retained reference, refusal,
# take move, destroy tombstone, in-flight survival, and shell finalizer.
#
# Every temporary caller, probe source/object and log lives under `mktemp -d`; no tracked file is written
# outside this fixture and its Markdown page. Exit 0: selected scenario's relations hold; exit 1: the selected
# scenario's own Then failed; exit 2: a setup failure before the Then (build/compile/link/run/watchdog,
# absent/repeated/malformed record, failed compile-time probe control, or a failed staged premise); exit 3:
# base absence observation (`base-i3` at the post-I2 revision, or `base-i4` at the post-I3 revision).
#
# Usage, from the repository root:
#   nix develop -c bash tests/mpsc-control-contract.sh MH7
#   nix develop -c bash tests/mpsc-control-contract.sh MC1
#   nix develop -c bash tests/mpsc-control-contract.sh MC2
#   nix develop -c bash tests/mpsc-control-contract.sh MC3
#   nix develop -c bash tests/mpsc-control-contract.sh MC4
#   nix develop -c bash tests/mpsc-control-contract.sh MC5
#   nix develop -c bash tests/mpsc-control-contract.sh base-i3
#   nix develop -c bash tests/mpsc-control-contract.sh base-i4

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'mc: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_MPSC_CONTROL_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_MPSC_CONTROL_BUILD_WATCHDOG:-1800}"
readonly base_commit="${MC_BASE_COMMIT:-$(git rev-parse HEAD 2>/dev/null || printf 'unspecified')}"

setup_error() {
  printf 'mpsc-control-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'mpsc-control-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
MH7 | MC1 | MC2 | MC3 | MC4 | MC5 | base-i3 | base-i4) ;;
*)
  printf 'mc: setup error: usage: %s MH7|MC1|MC2|MC3|MC4|MC5|base-i3|base-i4\n' "$0" >&2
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

require_mc_fields() {
  require_fields_from "$1" "mc|" "$2"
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
  done < <(printf '%s\n' "${rec#mc|}" | tr '|' '\n')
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
  printf 'mc: setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
trap 'if [ -n "$caller_pid" ] && kill -0 "$caller_pid" 2>/dev/null; then kill "$caller_pid" 2>/dev/null || true; wait "$caller_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

library_built=""
build_library() {
  [ -n "$library_built" ] && return 0
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" \
    >"$tmp/library-build.log" 2>&1 ||
    setup_error "the library's static artifact, socket shim, pinned cell, lane-handoff or sync-core archive did not build" \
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
  bounded_build lake env lean --stdin -c "$2" <"$1" >"$3" 2>&1
}

# =====================================================================================================
# Base absence observations
# =====================================================================================================

run_base_i3_observation() {
  [ -f LeanIn/Runtime/LaneHandoff/Mpsc.lean ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/Mpsc.lean is absent, so base-i3 is not the post-I2 observation"
  [ -f c/lane_handoff_mpsc.c ] ||
    setup_error "c/lane_handoff_mpsc.c is absent, so base-i3 is not the post-I2 observation"
  [ ! -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so base-i3 is not the post-I2 observation"
  build_library

  cat >"$tmp/absence-i3.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probeI3Control (q : @& Mpsc) : IO Unit := do
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offerControl q (1 : Nat)
  let _ : BaseIO OfferOutcome := Mpsc.tryOfferControl q (1 : Nat)
  let _ : IO (TakeOutcome Nat) := Mpsc.takeControl (γ := Nat) q
  let _ : BaseIO UInt64 := Mpsc.controlWaiterCount q
  let _ : IO Unit := Mpsc.sealControl q
  pure ()
LEAN
  local absence_rc=0
  if compile_detector "$tmp/absence-i3.lean" "$tmp/absence-i3.c" "$tmp/absence-i3.log"; then
    absence_rc=0
  else
    absence_rc=$?
  fi
  [ "$absence_rc" -ne 124 ] ||
    setup_error "the I3 post-I2 absence compile detector did not finish before the build watchdog"
  [ "$absence_rc" -ne 0 ] ||
    setup_error "the compile detector accepted the I3 control Mpsc symbols at the post-I2 base"
  [ -s "$tmp/absence-i3.log" ] ||
    setup_error "the I3 post-I2 absence compile detector refused the symbols but produced no diagnostic"

  local mpsc_control_present=0
  [ -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] && mpsc_control_present=1
  local offer_control_matches try_offer_control_matches take_control_matches
  local control_waiter_matches seal_control_matches mpsc_control_matches
  local offer_control_native_matches take_control_native_matches
  local control_offer_probe_native_matches seal_control_native_matches
  offer_control_matches="$(count_matches 'Mpsc.offerControl')"
  try_offer_control_matches="$(count_matches 'Mpsc.tryOfferControl')"
  take_control_matches="$(count_matches 'Mpsc.takeControl')"
  control_waiter_matches="$(count_matches 'controlWaiterCount')"
  seal_control_matches="$(count_matches 'Mpsc.sealControl')"
  mpsc_control_matches="$(count_matches 'MpscControl')"
  offer_control_native_matches="$(count_matches 'np_lane_mpsc_offer_control')"
  take_control_native_matches="$(count_matches 'np_lane_mpsc_take_control')"
  control_offer_probe_native_matches="$(count_matches 'np_lane_mpsc_control_offer_probe')"
  seal_control_native_matches="$(count_matches 'np_lane_mpsc_seal_control')"

  [ "$mpsc_control_present" -eq 0 ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so base-i3 is not the post-I2 observation"
  [ "$offer_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.offerControl occurrences ($offer_control_matches)"
  [ "$try_offer_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.tryOfferControl occurrences ($try_offer_control_matches)"
  [ "$take_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.takeControl occurrences ($take_control_matches)"
  [ "$control_waiter_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found controlWaiterCount occurrences ($control_waiter_matches)"
  [ "$seal_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found Mpsc.sealControl occurrences ($seal_control_matches)"
  [ "$mpsc_control_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found MpscControl occurrences ($mpsc_control_matches)"
  [ "$offer_control_native_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found np_lane_mpsc_offer_control occurrences ($offer_control_native_matches)"
  [ "$take_control_native_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found np_lane_mpsc_take_control occurrences ($take_control_native_matches)"
  [ "$control_offer_probe_native_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found np_lane_mpsc_control_offer_probe occurrences ($control_offer_probe_native_matches)"
  [ "$seal_control_native_matches" -eq 0 ] ||
    setup_error "the post-I2 absence file detector found np_lane_mpsc_seal_control occurrences ($seal_control_native_matches)"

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

  printf 'mc|role=absence-evidence-post-i2|stage=post-i2|baseCommit=%s|i3ControlCompileRefused=1|mpscSourcePresent=1|mpscControlSourcePresent=%s|mpscNativeSourcePresent=1|offerControlMatches=%s|tryOfferControlMatches=%s|takeControlMatches=%s|controlWaiterCountMatches=%s|sealControlMatches=%s|offerControlNativeMatches=%s|takeControlNativeMatches=%s|controlOfferProbeNativeMatches=%s|sealControlNativeMatches=%s|mpscControlMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_control_present" "$offer_control_matches" "$try_offer_control_matches" \
    "$take_control_matches" "$control_waiter_matches" "$seal_control_matches" \
    "$offer_control_native_matches" "$take_control_native_matches" "$control_offer_probe_native_matches" \
    "$seal_control_native_matches" "$mpsc_control_matches"
  printf 'mc|role=detector-validity-control-post-i2|stage=post-i2|baseCommit=%s|i2CompileAccepted=1|mpscSourcePresent=1|mpscNativeSourcePresent=1|laneHandoffMpscTargetMatches=%s|newDefMatches=%s|tryOfferDefMatches=%s|offerDefMatches=%s|attachOwnerDefMatches=%s|awaitOwnerDefMatches=%s|takeDataBatchDefMatches=%s|settleInFlightDefMatches=%s|destroyDefMatches=%s|dataCountDefMatches=%s|controlCountDefMatches=%s|inFlightDefMatches=%s|ownerArmedDefMatches=%s|ownerWakeRefusedCountDefMatches=%s|dataWaiterCountDefMatches=%s|npLaneMpscMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_lake_target_matches" "$i2_new_matches" "$i2_try_offer_matches" \
    "$i2_offer_matches" "$i2_attach_matches" "$i2_await_matches" "$i2_take_batch_matches" \
    "$i2_settle_matches" "$i2_destroy_matches" "$i2_data_count_matches" "$i2_control_count_matches" \
    "$i2_in_flight_matches" "$i2_owner_armed_matches" "$i2_owner_refused_matches" \
    "$i2_data_waiter_matches" "$np_lane_mpsc_matches"
  printf 'mc|role=equivalent-exposure-check-post-i2|stage=post-i2|baseCommit=%s|taskSyncChannelMatches=%s|parkedLaneHomeMatches=%s|ticketMatches=%s|pinnedCellMatches=%s|wakeTargetMatches=%s|ownerWakeMatches=%s|offerControlMatches=%s|tryOfferControlMatches=%s|takeControlMatches=%s|controlWaiterCountMatches=%s|sealControlMatches=%s|mpscControlMatches=%s|done=1\n' \
    "$base_commit" "$channel_matches" "$parked_home_matches" "$ticket_matches" \
    "$pinned_cell_matches" "$wake_target_matches" "$owner_wake_matches" \
    "$offer_control_matches" "$try_offer_control_matches" "$take_control_matches" \
    "$control_waiter_matches" "$seal_control_matches" "$mpsc_control_matches"
}

run_base_i4_observation() {
  [ -f LeanIn/Runtime/LaneHandoff/Mpsc.lean ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/Mpsc.lean is absent, so base-i4 is not the post-I3 observation"
  [ -f c/lane_handoff_mpsc.c ] ||
    setup_error "c/lane_handoff_mpsc.c is absent, so base-i4 is not the post-I3 observation"
  [ ! -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so base-i4 is not the post-I3 observation"
  build_library

  cat >"$tmp/absence-i4-import.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.MpscControl
LEAN
  local import_rc=0
  if compile_detector "$tmp/absence-i4-import.lean" "$tmp/absence-i4-import.c" "$tmp/absence-i4-import.log"; then
    import_rc=0
  else
    import_rc=$?
  fi
  [ "$import_rc" -ne 124 ] ||
    setup_error "the MpscControl import absence detector did not finish before the build watchdog"
  [ "$import_rc" -ne 0 ] ||
    setup_error "the compile detector accepted import LeanIn.Runtime.LaneHandoff.MpscControl at the post-I3 base"
  [ -s "$tmp/absence-i4-import.log" ] ||
    setup_error "the MpscControl import absence detector refused the import but produced no diagnostic"

  cat >"$tmp/absence-i4-symbols.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probeMpscControl (q : @& Mpsc) : IO Unit := do
  let _ : IO (LeanIn.Runtime.LaneHandoff.MpscControl.TurnResult Nat Nat) :=
    LeanIn.Runtime.LaneHandoff.MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false
  let _ : Bool := LeanIn.Runtime.LaneHandoff.MpscControl.keepaliveDue 10 10
  pure ()
LEAN
  local symbols_rc=0
  if compile_detector "$tmp/absence-i4-symbols.lean" "$tmp/absence-i4-symbols.c" "$tmp/absence-i4-symbols.log"; then
    symbols_rc=0
  else
    symbols_rc=$?
  fi
  [ "$symbols_rc" -ne 124 ] ||
    setup_error "the MpscControl symbol absence detector did not finish before the build watchdog"
  [ "$symbols_rc" -ne 0 ] ||
    setup_error "the compile detector accepted MpscControl.turn/keepaliveDue/TurnResult at the post-I3 base"
  [ -s "$tmp/absence-i4-symbols.log" ] ||
    setup_error "the MpscControl symbol absence detector refused the symbols but produced no diagnostic"

  local mpsc_control_present=0
  [ -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] && mpsc_control_present=1
  local mpsc_control_matches turn_result_matches keepalive_due_matches
  mpsc_control_matches="$(count_matches 'MpscControl')"
  turn_result_matches="$(count_matches 'TurnResult')"
  keepalive_due_matches="$(count_matches 'keepaliveDue')"
  [ "$mpsc_control_present" -eq 0 ] ||
    setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is present, so base-i4 is not the post-I3 observation"
  [ "$mpsc_control_matches" -eq 0 ] ||
    setup_error "the post-I3 absence file detector found MpscControl occurrences ($mpsc_control_matches)"
  [ "$turn_result_matches" -eq 0 ] ||
    setup_error "the post-I3 absence file detector found TurnResult occurrences ($turn_result_matches)"
  [ "$keepalive_due_matches" -eq 0 ] ||
    setup_error "the post-I3 absence file detector found keepaliveDue occurrences ($keepalive_due_matches)"

  cat >"$tmp/i3-surface.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

def probePostI3 : IO Unit := do
  let q ← Mpsc.new 2 2
  let _ : BaseIO OfferOutcome := Mpsc.tryOffer q (1 : Nat)
  let _ : BaseIO OfferOutcome := Mpsc.tryOfferControl q (1 : Nat)
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offer q (1 : Nat)
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offerControl q (1 : Nat)
  Mpsc.attachOwner q (WakeTarget.shared (fun _ => pure ()))
  let _ : LeanIn.Task.Async OwnerReady := Mpsc.awaitOwner q
  let _ : IO (BatchOutcome Nat) := Mpsc.takeDataBatch (α := Nat) q 1
  let _ : IO (TakeOutcome Nat) := Mpsc.takeControl (γ := Nat) q
  let _ : BaseIO UInt64 := Mpsc.settleInFlight q 1
  let _ : IO Unit := Mpsc.sealData q
  let _ : IO Unit := Mpsc.sealControl q
  let _ : BaseIO FinishOutcome := Mpsc.finish q
  let _ : BaseIO Bool := Mpsc.drainSettled q
  let _ : BaseIO ClosePhase := Mpsc.phase q
  let _ : IO Unit := Mpsc.destroy q
  let _ : BaseIO UInt64 := Mpsc.dataCount q
  let _ : BaseIO UInt64 := Mpsc.controlCount q
  let _ : BaseIO UInt64 := Mpsc.inFlight q
  let _ : BaseIO Bool := Mpsc.ownerArmed q
  let _ : BaseIO UInt64 := Mpsc.ownerWakeRefusedCount q
  let _ : BaseIO UInt64 := Mpsc.dataWaiterCount q
  let _ : BaseIO UInt64 := Mpsc.controlWaiterCount q
  pure ()
LEAN
  local i3_control_rc=0
  if compile_detector "$tmp/i3-surface.lean" "$tmp/i3-surface.c" "$tmp/i3-surface.log"; then
    i3_control_rc=0
  else
    i3_control_rc=$?
  fi
  [ "$i3_control_rc" -ne 124 ] ||
    setup_error "the post-I3 detector-validity compile control did not finish before the build watchdog"
  [ "$i3_control_rc" -eq 0 ] ||
    setup_error "the compile detector did not accept the post-I3 Mpsc surface" \
      "$(tail -n 30 "$tmp/i3-surface.log")"
  [ -s "$tmp/i3-surface.c" ] ||
    setup_error "the post-I3 detector-validity compile control produced no C output"

  local i3_new_matches i3_try_offer_matches i3_try_offer_control_matches i3_offer_matches
  local i3_offer_control_matches i3_attach_matches i3_await_matches i3_take_batch_matches
  local i3_take_control_matches i3_settle_matches i3_destroy_matches i3_seal_data_matches
  local i3_seal_control_matches i3_finish_matches i3_drain_settled_matches i3_phase_matches
  local i3_data_count_matches i3_control_count_matches i3_in_flight_matches i3_owner_armed_matches
  local i3_owner_refused_matches i3_data_waiter_matches i3_control_waiter_matches
  local np_lane_mpsc_matches mpsc_lake_target_matches
  i3_new_matches="$(count_in_file 'def new ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_try_offer_matches="$(count_in_file 'def tryOffer ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_try_offer_control_matches="$(count_in_file 'def tryOfferControl ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_offer_matches="$(count_in_file 'def offer ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_offer_control_matches="$(count_in_file 'def offerControl ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_attach_matches="$(count_in_file 'def attachOwner ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_await_matches="$(count_in_file 'def awaitOwner ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_take_batch_matches="$(count_in_file 'def takeDataBatch ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_take_control_matches="$(count_in_file 'def takeControl ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_settle_matches="$(count_in_file 'def settleInFlight ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_destroy_matches="$(count_in_file 'def destroy ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_seal_data_matches="$(count_in_file 'def sealData ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_seal_control_matches="$(count_in_file 'def sealControl ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_finish_matches="$(count_in_file 'def finish ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_drain_settled_matches="$(count_in_file 'def drainSettled ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_phase_matches="$(count_in_file 'def phase ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_data_count_matches="$(count_in_file 'def dataCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_control_count_matches="$(count_in_file 'def controlCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_in_flight_matches="$(count_in_file 'def inFlight ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_owner_armed_matches="$(count_in_file 'def ownerArmed ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_owner_refused_matches="$(count_in_file 'def ownerWakeRefusedCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_data_waiter_matches="$(count_in_file 'def dataWaiterCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  i3_control_waiter_matches="$(count_in_file 'def controlWaiterCount ' LeanIn/Runtime/LaneHandoff/Mpsc.lean)"
  np_lane_mpsc_matches="$(count_matches 'np_lane_mpsc_')"
  mpsc_lake_target_matches="$(count_in_file 'lane_handoff_mpsc' lakefile.lean)"

  [ "$i3_new_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.new definition"
  [ "$i3_try_offer_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.tryOffer definition"
  [ "$i3_try_offer_control_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.tryOfferControl definition"
  [ "$i3_offer_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.offer definition"
  [ "$i3_offer_control_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.offerControl definition"
  [ "$i3_attach_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.attachOwner definition"
  [ "$i3_await_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.awaitOwner definition"
  [ "$i3_take_batch_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.takeDataBatch definition"
  [ "$i3_take_control_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.takeControl definition"
  [ "$i3_settle_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.settleInFlight definition"
  [ "$i3_destroy_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.destroy definition"
  [ "$i3_seal_data_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.sealData definition"
  [ "$i3_seal_control_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.sealControl definition"
  [ "$i3_finish_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.finish definition"
  [ "$i3_drain_settled_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.drainSettled definition"
  [ "$i3_phase_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.phase definition"
  [ "$i3_data_count_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.dataCount definition"
  [ "$i3_control_count_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.controlCount definition"
  [ "$i3_in_flight_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.inFlight definition"
  [ "$i3_owner_armed_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.ownerArmed definition"
  [ "$i3_owner_refused_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.ownerWakeRefusedCount definition"
  [ "$i3_data_waiter_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.dataWaiterCount definition"
  [ "$i3_control_waiter_matches" -gt 0 ] || setup_error "the file detector found no post-I3 Mpsc.controlWaiterCount definition"
  [ "$np_lane_mpsc_matches" -gt 0 ] || setup_error "the file detector found no np_lane_mpsc_ native symbol"
  [ "$mpsc_lake_target_matches" -gt 0 ] || setup_error "lakefile.lean has no lane_handoff_mpsc target"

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

  printf 'mc|role=absence-evidence-post-i3|stage=post-i3|baseCommit=%s|mpscControlImportRefused=1|mpscControlSymbolsRefused=1|mpscSourcePresent=1|mpscControlSourcePresent=%s|mpscNativeSourcePresent=1|mpscControlMatches=%s|turnResultMatches=%s|keepaliveDueMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_control_present" "$mpsc_control_matches" "$turn_result_matches" "$keepalive_due_matches"
  printf 'mc|role=detector-validity-control-post-i3|stage=post-i3|baseCommit=%s|i3CompileAccepted=1|mpscSourcePresent=1|mpscNativeSourcePresent=1|laneHandoffMpscTargetMatches=%s|newDefMatches=%s|tryOfferDefMatches=%s|tryOfferControlDefMatches=%s|offerDefMatches=%s|offerControlDefMatches=%s|attachOwnerDefMatches=%s|awaitOwnerDefMatches=%s|takeDataBatchDefMatches=%s|takeControlDefMatches=%s|settleInFlightDefMatches=%s|destroyDefMatches=%s|sealDataDefMatches=%s|sealControlDefMatches=%s|finishDefMatches=%s|drainSettledDefMatches=%s|phaseDefMatches=%s|dataCountDefMatches=%s|controlCountDefMatches=%s|inFlightDefMatches=%s|ownerArmedDefMatches=%s|ownerWakeRefusedCountDefMatches=%s|dataWaiterCountDefMatches=%s|controlWaiterCountDefMatches=%s|npLaneMpscMatches=%s|done=1\n' \
    "$base_commit" "$mpsc_lake_target_matches" "$i3_new_matches" "$i3_try_offer_matches" \
    "$i3_try_offer_control_matches" "$i3_offer_matches" "$i3_offer_control_matches" \
    "$i3_attach_matches" "$i3_await_matches" "$i3_take_batch_matches" "$i3_take_control_matches" \
    "$i3_settle_matches" "$i3_destroy_matches" "$i3_seal_data_matches" "$i3_seal_control_matches" \
    "$i3_finish_matches" "$i3_drain_settled_matches" "$i3_phase_matches" "$i3_data_count_matches" \
    "$i3_control_count_matches" "$i3_in_flight_matches" "$i3_owner_armed_matches" \
    "$i3_owner_refused_matches" "$i3_data_waiter_matches" "$i3_control_waiter_matches" \
    "$np_lane_mpsc_matches"
  printf 'mc|role=equivalent-exposure-check-post-i3|stage=post-i3|baseCommit=%s|taskSyncChannelMatches=%s|parkedLaneHomeMatches=%s|ticketMatches=%s|pinnedCellMatches=%s|wakeTargetMatches=%s|ownerWakeMatches=%s|mpscControlMatches=%s|turnResultMatches=%s|keepaliveDueMatches=%s|done=1\n' \
    "$base_commit" "$channel_matches" "$parked_home_matches" "$ticket_matches" \
    "$pinned_cell_matches" "$wake_target_matches" "$owner_wake_matches" \
    "$mpsc_control_matches" "$turn_result_matches" "$keepalive_due_matches"
}

if [ "$scenario" = base-i3 ]; then
  run_base_i3_observation
  exit 3
fi

if [ "$scenario" = base-i4 ]; then
  run_base_i4_observation
  exit 3
fi

[ -f LeanIn/Runtime/LaneHandoff/Mpsc.lean ] ||
  setup_error "LeanIn/Runtime/LaneHandoff/Mpsc.lean is absent; run base-i3 or base-i4 on the matching isolated archive"
[ -f LeanIn/Runtime/LaneHandoff/MpscControl.lean ] ||
  setup_error "LeanIn/Runtime/LaneHandoff/MpscControl.lean is absent; run base-i4 for the post-I3 base observation"
[ -f c/lane_handoff_mpsc.c ] ||
  setup_error "c/lane_handoff_mpsc.c is absent"

probe_built=""
probe_source() {
  cat >"$tmp/MpscControlProbe.c" <<'PROBE'
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct { uint64_t tag; } mc_probe_t;

static _Atomic(uint64_t) g_mc_probe_finalizers;
static lean_external_class *g_mc_probe_class;
static pthread_once_t g_mc_probe_once = PTHREAD_ONCE_INIT;

static void mc_probe_finalize(void *data) {
  atomic_fetch_add_explicit(&g_mc_probe_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void mc_probe_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_mc_probe_class(void) {
  g_mc_probe_class = lean_register_external_class(mc_probe_finalize, mc_probe_foreach);
}

LEAN_EXPORT lean_object *mc_probe_new(uint64_t tag) {
  pthread_once(&g_mc_probe_once, init_mc_probe_class);
  mc_probe_t *payload = (mc_probe_t *)malloc(sizeof(mc_probe_t));
  if (payload == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "mpsc-control-contract: the probe payload could not be allocated")));
  payload->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_mc_probe_class, payload));
}

LEAN_EXPORT uint64_t mc_probe_tag(b_lean_obj_arg payload) {
  return ((mc_probe_t *)lean_get_external_data(payload))->tag;
}

LEAN_EXPORT uint64_t mc_probe_mt(b_lean_obj_arg payload) {
  return lean_is_mt(payload) ? 1 : 0;
}

LEAN_EXPORT uint64_t mc_probe_rc(b_lean_obj_arg payload) {
  int rc = lean_internal_get_rc(payload);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

LEAN_EXPORT uint64_t mc_probe_finalized(void) {
  return atomic_load_explicit(&g_mc_probe_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *mc_probe_reset(void) {
  atomic_store_explicit(&g_mc_probe_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}
PROBE
}

build_probe() {
  [ -n "$probe_built" ] && return 0
  probe_source
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/mpscControlProbe.o" "$tmp/MpscControlProbe.c" \
    >"$tmp/probe-build.log" 2>&1 ||
    setup_error "the temporary native probe object did not compile" "$(tail -n 40 "$tmp/probe-build.log")"
  [ -s "$tmp/mpscControlProbe.o" ] || setup_error "the temporary native probe produced no object"
  probe_built=1
}

build_caller() {
  local module="$1" exe="$2" use_probe="$3" c
  c="$tmp/$module.c"
  build_library
  local -a link_archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${link_archives[@]}"; do
    [ -f "$archive" ] ||
      setup_error "missing link archive: $archive" \
        "run: lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc sync_core"
  done
  bounded_build lake env lean --stdin -c "$c" <"$tmp/$module.lean" >"$tmp/$module.lean.log" 2>&1 ||
    setup_error "the $module caller did not compile" "$(tail -n 40 "$tmp/$module.lean.log")"
  [ -s "$c" ] || setup_error "the $module caller produced no C output"
  if [ "$use_probe" = yes ]; then
    build_probe
    bounded_build lake env leanc -o "$exe" "$c" "$tmp/mpscControlProbe.o" \
      -L .lake/build/lib -L leanin-core/.lake/build/lib "${link_archives[@]}" -luv \
      >"$tmp/$module.link.log" 2>&1 ||
      setup_error "the $module caller did not link" "$(tail -n 30 "$tmp/$module.link.log")"
  else
    bounded_build lake env leanc -o "$exe" "$c" \
      -L .lake/build/lib -L leanin-core/.lake/build/lib "${link_archives[@]}" -luv \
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
  count="$(grep -c "^mc|scenario=$sel|" "$log" || true)"
  [ "$count" -eq 1 ] || setup_error "$sel produced no single record" "found $count record(s)" "log: $(tail -n 40 "$log")"
  total="$(grep -c '^mc|' "$log" || true)"
  [ "$total" -eq 1 ] || setup_error "$sel produced an extra mc record" "found $total mc record(s)" "log: $(tail -n 40 "$log")"
  grep "^mc|scenario=$sel|" "$log" | head -1
}

# =====================================================================================================
# MH7 — Public module and type boundary compiles against HCORE
# =====================================================================================================

mh7_compile_controls() {
  cat >"$tmp/mh7-positive.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl

def mh7Offer (o : OfferOutcome) : Nat :=
  match o with
  | .accepted => 0
  | .full => 1
  | .closed => 2

def mh7Take (o : TakeOutcome Nat) : Nat :=
  match o with
  | .item v => v
  | .empty => 0
  | .closed => 1

def mh7Close (p : ClosePhase) : Nat :=
  match p with
  | .open => 0
  | .closing => 1
  | .closed => 2

def mh7Owner (o : OwnerReady) : Nat :=
  match o with
  | .work => 0
  | .sealed => 1
  | .closed => 2

def mh7Batch (b : BatchOutcome Nat) : Nat :=
  match b with
  | .batch xs => xs.length
  | .empty => 0
  | .closed => 1

def mh7Finish (f : FinishOutcome) : Nat :=
  match f with
  | .settled => 0
  | .notSealed => 1
  | .blocked => 2

def mh7TurnFields (r : TurnResult Nat Nat) : List Nat × List Nat × Bool × ClosePhase :=
  (r.control, r.data, r.keepaliveDue, r.phase)

def mh7TurnRepr (r : TurnResult Nat Nat) : String := reprStr r

def mh7TurnInhabited : TurnResult Nat Nat := default

def mh7Keepalive : Nat → Nat → Bool := MpscControl.keepaliveDue

def mh7Turn (q : @& Mpsc) : IO (TurnResult Nat Nat) :=
  MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false

def mh7Attach (q : @& Mpsc) : IO Unit :=
  Mpsc.attachOwner q (WakeTarget.shared (fun _ => pure ()))

def mh7New : IO Mpsc := Mpsc.new 2 2

def mh7MpscOps (q : @& Mpsc) : IO Unit := do
  let _ : BaseIO OfferOutcome := Mpsc.tryOffer q (1 : Nat)
  let _ : BaseIO OfferOutcome := Mpsc.tryOfferControl q (1 : Nat)
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offer q (1 : Nat)
  let _ : LeanIn.Task.Async OfferOutcome := Mpsc.offerControl q (1 : Nat)
  let _ : LeanIn.Task.Async OwnerReady := Mpsc.awaitOwner q
  let _ : IO (BatchOutcome Nat) := Mpsc.takeDataBatch (α := Nat) q 1
  let _ : IO (TakeOutcome Nat) := Mpsc.takeControl (γ := Nat) q
  let _ : BaseIO UInt64 := Mpsc.settleInFlight q 1
  let _ : IO Unit := Mpsc.sealData q
  let _ : IO Unit := Mpsc.sealControl q
  let _ : BaseIO FinishOutcome := Mpsc.finish q
  let _ : BaseIO Bool := Mpsc.drainSettled q
  let _ : BaseIO ClosePhase := Mpsc.phase q
  let _ : IO Unit := Mpsc.destroy q
  let _ : BaseIO UInt64 := Mpsc.dataCount q
  let _ : BaseIO UInt64 := Mpsc.controlCount q
  let _ : BaseIO UInt64 := Mpsc.inFlight q
  let _ : BaseIO Bool := Mpsc.ownerArmed q
  let _ : BaseIO UInt64 := Mpsc.ownerWakeRefusedCount q
  let _ : BaseIO UInt64 := Mpsc.dataWaiterCount q
  let _ : BaseIO UInt64 := Mpsc.controlWaiterCount q
  pure ()
LEAN
  local rc=0
  if compile_detector "$tmp/mh7-positive.lean" "$tmp/mh7-positive.c" "$tmp/mh7-positive.log"; then
    rc=0
  else
    rc=$?
  fi
  [ "$rc" -ne 124 ] || setup_error "the MH7 positive probe did not finish before the build watchdog"
  [ "$rc" -eq 0 ] || setup_error "the MH7 positive public-boundary probe did not compile" "$(tail -n 30 "$tmp/mh7-positive.log")"
  [ -s "$tmp/mh7-positive.c" ] || setup_error "the MH7 positive public-boundary probe produced no C output"

  cat >"$tmp/mh7-negative-mpsc.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn.Runtime.LaneHandoff

def badMpscCtor : Mpsc := Mpsc.mk
LEAN
  local neg=0
  if compile_detector "$tmp/mh7-negative-mpsc.lean" "$tmp/mh7-negative-mpsc.c" "$tmp/mh7-negative-mpsc.log"; then
    neg=0
  else
    neg=$?
  fi
  [ "$neg" -ne 124 ] || setup_error "the MH7 Mpsc constructor negative probe did not finish before the build watchdog"
  [ "$neg" -ne 0 ] || setup_error "the MH7 negative probe accepted an Mpsc constructor; Mpsc is not opaque"
  [ -s "$tmp/mh7-negative-mpsc.log" ] || setup_error "the MH7 Mpsc constructor negative probe failed without a diagnostic"

  cat >"$tmp/mh7-negative-field.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn.Runtime.LaneHandoff.MpscControl

def badTurnField (r : TurnResult Nat Nat) : List String := r.control
LEAN
  neg=0
  if compile_detector "$tmp/mh7-negative-field.lean" "$tmp/mh7-negative-field.c" "$tmp/mh7-negative-field.log"; then
    neg=0
  else
    neg=$?
  fi
  [ "$neg" -ne 124 ] || setup_error "the MH7 TurnResult field negative probe did not finish before the build watchdog"
  [ "$neg" -ne 0 ] || setup_error "the MH7 negative probe accepted a mis-typed TurnResult field"
  [ -s "$tmp/mh7-negative-field.log" ] || setup_error "the MH7 TurnResult field negative probe failed without a diagnostic"

  cat >"$tmp/mh7-negative-turn.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl

def badTurnType (q : @& Mpsc) : BaseIO (TurnResult Nat Nat) :=
  MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false
LEAN
  neg=0
  if compile_detector "$tmp/mh7-negative-turn.lean" "$tmp/mh7-negative-turn.c" "$tmp/mh7-negative-turn.log"; then
    neg=0
  else
    neg=$?
  fi
  [ "$neg" -ne 124 ] || setup_error "the MH7 turn-type negative probe did not finish before the build watchdog"
  [ "$neg" -ne 0 ] || setup_error "the MH7 negative probe accepted turn as a BaseIO action"
  [ -s "$tmp/mh7-negative-turn.log" ] || setup_error "the MH7 turn-type negative probe failed without a diagnostic"
}

mh7_source() {
  cat >"$tmp/MpscControlMH7.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl

namespace MpscControlMH7

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def seqText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

private def boolText (b : Bool) : String := if b then "true" else "false"

private def phaseText : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def badNew (dc cc : Nat) (wantName : String) :
    IO (UInt64 × UInt64) := do
  try
    let _ ← Mpsc.new dc cc
    pure (0, 0)
  catch e =>
    match e with
    | .userError msg =>
      let refused : UInt64 := if msg.contains "capacity" then 1 else 0
      let named : UInt64 := if msg.contains wantName then 1 else 0
      pure (refused, named)
    | _ => pure (0, 0)

def runMH7 : IO UInt32 := do
  let (validQueue, qOpt) ←
    try
      let q ← Mpsc.new 2 2
      pure ("ok", some q)
    catch _ =>
      pure ("err", none)

  let (zeroDataRefused, zeroDataNamesCapacity) ← badNew 0 1 "data capacity"
  let (zeroControlRefused, zeroControlNamesCapacity) ← badNew 1 0 "control capacity"
  let (hugeDataRefused, _) ← badNew 18446744073709551616 1 "data capacity"
  let (hugeControlRefused, _) ← badNew 1 18446744073709551616 "control capacity"

  let dueEqual := MpscControl.keepaliveDue 10 10
  let dueBefore := MpscControl.keepaliveDue 9 10

  let (turnControl, turnData, turnKeepalive, turnPhase) ←
    match qOpt with
    | some q =>
      let tr ← MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false
      Mpsc.destroy q
      pure (seqText tr.control, seqText tr.data, boolText tr.keepaliveDue, phaseText tr.phase)
    | none =>
      pure ("none", "none", "false", "open")

  say (s!"mc|scenario=MH7" ++
    s!"|validQueue={validQueue}|zeroDataRefused={zeroDataRefused}" ++
    s!"|zeroControlRefused={zeroControlRefused}|hugeDataRefused={hugeDataRefused}" ++
    s!"|hugeControlRefused={hugeControlRefused}" ++
    s!"|zeroDataNamesCapacity={zeroDataNamesCapacity}" ++
    s!"|zeroControlNamesCapacity={zeroControlNamesCapacity}" ++
    s!"|dueEqual={boolText dueEqual}|dueBefore={boolText dueBefore}" ++
    s!"|turnType=io|turnControl={turnControl}|turnData={turnData}" ++
    s!"|turnKeepalive={turnKeepalive}|turnPhase={turnPhase}|done=1")
  return 0

end MpscControlMH7

public def main (_args : List String) : IO UInt32 := MpscControlMH7.runMH7
LEAN
}

check_mh7() {
  local rec="$1"
  require_mc_fields "$rec" \
    "scenario validQueue zeroDataRefused zeroControlRefused hugeDataRefused hugeControlRefused zeroDataNamesCapacity zeroControlNamesCapacity dueEqual dueBefore turnType turnControl turnData turnKeepalive turnPhase done"
  require_numeric_fields_except "$rec" \
    scenario done validQueue dueEqual dueBefore turnType turnControl turnData turnKeepalive turnPhase
  require_one_of "$rec" validQueue "ok err"
  require_one_of "$rec" dueEqual "true false"
  require_one_of "$rec" dueBefore "true false"
  require_one_of "$rec" turnType "io"
  require_one_of "$rec" turnKeepalive "true false"
  require_one_of "$rec" turnPhase "open closing closed"
  seq_is "$rec" turnControl ""
  seq_is "$rec" turnData ""

  check_fields "$rec" assert \
    scenario=MH7 \
    validQueue=ok \
    zeroDataRefused=1 zeroControlRefused=1 \
    hugeDataRefused=1 hugeControlRefused=1 \
    zeroDataNamesCapacity=1 zeroControlNamesCapacity=1 \
    dueEqual=true dueBefore=false \
    turnType=io turnKeepalive=false turnPhase=open \
    done=1

  printf 'mpsc-control-contract|MH7|boundary=compiled|turn=io|done=1\n'
}

# =====================================================================================================
# MC1 — Independent capacities, bounded control prefix before data, FIFO, and flood resistance
# =====================================================================================================

mc1_source() {
  cat >"$tmp/MpscControlMC1.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl

namespace MpscControlMC1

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

private def phaseText : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def boolText (b : Bool) : String := if b then "true" else "false"

private def expectAccepted (what : String) (o : OfferOutcome) : IO Unit := do
  match o with
  | .accepted => pure ()
  | _ => throw (IO.userError s!"mc1: staged premise {what} was {offerText o}, expected accepted")

def runMC1 : IO UInt32 := do
  let qCap ← Mpsc.new 2 2
  let d10 ← Mpsc.tryOffer qCap (10 : Nat)
  expectAccepted "capData10" d10
  let d20 ← Mpsc.tryOffer qCap (20 : Nat)
  expectAccepted "capData20" d20
  let capDataFull ← Mpsc.tryOffer qCap (30 : Nat)
  let c100 ← Mpsc.tryOfferControl qCap (100 : Nat)
  let c101 ← Mpsc.tryOfferControl qCap (101 : Nat)
  let c102 ← Mpsc.tryOfferControl qCap (102 : Nat)
  let capDataCountAfterControl ← Mpsc.dataCount qCap
  let capControlCount ← Mpsc.controlCount qCap

  let qTurn ← Mpsc.new 4 4
  for v in [100, 101, 102, 103] do
    let o ← Mpsc.tryOfferControl qTurn v
    expectAccepted s!"turnControl{v}" o
  for v in [10, 11, 12, 13] do
    let o ← Mpsc.tryOffer qTurn v
    expectAccepted s!"turnData{v}" o

  let tr1 ← MpscControl.turn (γ := Nat) (α := Nat) qTurn 2 2 false
  let remainingControl1 ← Mpsc.controlCount qTurn
  let remainingData1 ← Mpsc.dataCount qTurn
  let _ ← Mpsc.settleInFlight qTurn 4
  let tr2 ← MpscControl.turn (γ := Nat) (α := Nat) qTurn 2 2 false
  let remainingControl2 ← Mpsc.controlCount qTurn
  let remainingData2 ← Mpsc.dataCount qTurn
  let _ ← Mpsc.settleInFlight qTurn 4

  for v in [201, 202, 203, 204] do
    let o ← Mpsc.tryOfferControl qTurn v
    expectAccepted s!"floodControl{v}" o
  for v in [21, 22, 23, 24] do
    let o ← Mpsc.tryOffer qTurn v
    expectAccepted s!"floodData{v}" o
  let f1 ← MpscControl.turn (γ := Nat) (α := Nat) qTurn 2 2 false
  let flood1RemainingControl ← Mpsc.controlCount qTurn
  let flood1RemainingData ← Mpsc.dataCount qTurn
  let _ ← Mpsc.settleInFlight qTurn 4
  let f2 ← MpscControl.turn (γ := Nat) (α := Nat) qTurn 2 2 false
  let flood2RemainingControl ← Mpsc.controlCount qTurn
  let flood2RemainingData ← Mpsc.dataCount qTurn
  let _ ← Mpsc.settleInFlight qTurn 4
  let inFlightAfterSettles ← Mpsc.inFlight qTurn

  say (s!"mc|scenario=MC1" ++
    s!"|capDataFull={offerText capDataFull}" ++
    s!"|capControlAccept1={offerText c100}|capControlAccept2={offerText c101}" ++
    s!"|capControlFull={offerText c102}" ++
    s!"|capDataCountAfterControl={u capDataCountAfterControl}|capControlCount={u capControlCount}" ++
    s!"|turn1Control={seqText tr1.control}|turn1Data={seqText tr1.data}" ++
    s!"|turn1Keepalive={boolText tr1.keepaliveDue}|turn1Phase={phaseText tr1.phase}" ++
    s!"|remainingControl1={u remainingControl1}|remainingData1={u remainingData1}" ++
    s!"|turn2Control={seqText tr2.control}|turn2Data={seqText tr2.data}" ++
    s!"|remainingControl2={u remainingControl2}|remainingData2={u remainingData2}" ++
    s!"|flood1Control={seqText f1.control}|flood1Data={seqText f1.data}" ++
    s!"|flood1RemainingControl={u flood1RemainingControl}|flood1RemainingData={u flood1RemainingData}" ++
    s!"|flood2Control={seqText f2.control}|flood2Data={seqText f2.data}" ++
    s!"|flood2RemainingControl={u flood2RemainingControl}|flood2RemainingData={u flood2RemainingData}" ++
    s!"|inFlightAfterSettles={u inFlightAfterSettles}|done=1")
  return 0

end MpscControlMC1

public def main (_args : List String) : IO UInt32 := MpscControlMC1.runMC1
LEAN
}

check_mc1() {
  local rec="$1"
  require_mc_fields "$rec" \
    "scenario capDataFull capControlAccept1 capControlAccept2 capControlFull capDataCountAfterControl capControlCount turn1Control turn1Data turn1Keepalive turn1Phase remainingControl1 remainingData1 turn2Control turn2Data remainingControl2 remainingData2 flood1Control flood1Data flood1RemainingControl flood1RemainingData flood2Control flood2Data flood2RemainingControl flood2RemainingData inFlightAfterSettles done"
  require_numeric_fields_except "$rec" \
    scenario done capDataFull capControlAccept1 capControlAccept2 capControlFull \
    turn1Control turn1Data turn1Keepalive turn1Phase turn2Control turn2Data \
    flood1Control flood1Data flood2Control flood2Data
  require_one_of "$rec" capDataFull "accepted full closed"
  require_one_of "$rec" capControlAccept1 "accepted full closed"
  require_one_of "$rec" capControlAccept2 "accepted full closed"
  require_one_of "$rec" capControlFull "accepted full closed"
  require_one_of "$rec" turn1Keepalive "true false"
  require_one_of "$rec" turn1Phase "open closing closed"

  check_fields "$rec" assert \
    scenario=MC1 \
    capDataFull=full capControlAccept1=accepted capControlAccept2=accepted capControlFull=full \
    capDataCountAfterControl=2 capControlCount=2 \
    turn1Keepalive=false turn1Phase=open remainingControl1=2 remainingData1=2 \
    remainingControl2=0 remainingData2=0 \
    flood1RemainingControl=2 flood1RemainingData=2 \
    flood2RemainingControl=0 flood2RemainingData=0 \
    inFlightAfterSettles=0 done=1

  seq_is "$rec" turn1Control "100 101"
  seq_is "$rec" turn1Data "10 11"
  seq_is "$rec" turn2Control "102 103"
  seq_is "$rec" turn2Data "12 13"
  seq_is "$rec" flood1Control "201 202"
  seq_is "$rec" flood1Data "21 22"
  seq_is "$rec" flood2Control "203 204"
  seq_is "$rec" flood2Data "23 24"

  printf 'mpsc-control-contract|MC1|control=2|data=2|flood=bounded|done=1\n'
}

# =====================================================================================================
# MC2 — Keepalive is owner-internal, not a control item
# =====================================================================================================

mc2_source() {
  cat >"$tmp/MpscControlMC2.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl

namespace MpscControlMC2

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

private def phaseText : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def boolText (b : Bool) : String := if b then "true" else "false"

private def expectAccepted (what : String) (o : OfferOutcome) : IO Unit := do
  match o with
  | .accepted => pure ()
  | _ => throw (IO.userError s!"mc2: staged premise {what} was {offerText o}, expected accepted")

def runMC2 : IO UInt32 := do
  let q ← Mpsc.new 2 2
  let dueEqual : Bool := MpscControl.keepaliveDue 10 10
  let dueBefore : Bool := MpscControl.keepaliveDue 9 10

  let c100 ← Mpsc.tryOfferControl q (100 : Nat)
  expectAccepted "control100" c100
  let d10 ← Mpsc.tryOffer q (10 : Nat)
  expectAccepted "data10" d10
  let tr1 ← MpscControl.turn (γ := Nat) (α := Nat) q 2 2 true
  let turn1ControlRemaining ← Mpsc.controlCount q
  let turn1DataRemaining ← Mpsc.dataCount q
  let _ ← Mpsc.settleInFlight q 2

  let c101 ← Mpsc.tryOfferControl q (101 : Nat)
  expectAccepted "control101" c101
  let d11 ← Mpsc.tryOffer q (11 : Nat)
  expectAccepted "data11" d11
  let tr2 ← MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false
  let turn2ControlRemaining ← Mpsc.controlCount q
  let turn2DataRemaining ← Mpsc.dataCount q
  let _ ← Mpsc.settleInFlight q 2

  let c201 ← Mpsc.tryOfferControl q (201 : Nat)
  expectAccepted "control201" c201
  let c202 ← Mpsc.tryOfferControl q (202 : Nat)
  expectAccepted "control202" c202
  let fullTurn ← MpscControl.turn (γ := Nat) (α := Nat) q 0 0 true
  let fullControlCountAfter ← Mpsc.controlCount q
  let fullOfferOutcome ← Mpsc.tryOfferControl q (203 : Nat)
  let fullTurn2 ← MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false
  let _ ← Mpsc.settleInFlight q 2

  say (s!"mc|scenario=MC2" ++
    s!"|dueEqual={boolText dueEqual}|dueBefore={boolText dueBefore}" ++
    s!"|turn1Control={seqText tr1.control}|turn1Data={seqText tr1.data}" ++
    s!"|turn1Keepalive={boolText tr1.keepaliveDue}|turn1Phase={phaseText tr1.phase}" ++
    s!"|turn1ControlRemaining={u turn1ControlRemaining}|turn1DataRemaining={u turn1DataRemaining}" ++
    s!"|turn2Control={seqText tr2.control}|turn2Data={seqText tr2.data}" ++
    s!"|turn2Keepalive={boolText tr2.keepaliveDue}" ++
    s!"|turn2ControlRemaining={u turn2ControlRemaining}|turn2DataRemaining={u turn2DataRemaining}" ++
    s!"|fullKeepalive={boolText fullTurn.keepaliveDue}" ++
    s!"|fullControlCountAfter={u fullControlCountAfter}" ++
    s!"|fullOfferOutcome={offerText fullOfferOutcome}" ++
    s!"|fullTurnKeepalive={boolText fullTurn2.keepaliveDue}" ++
    s!"|fullTurnControl={seqText fullTurn2.control}|fullTurnData={seqText fullTurn2.data}|done=1")
  return 0

end MpscControlMC2

public def main (_args : List String) : IO UInt32 := MpscControlMC2.runMC2
LEAN
}

check_mc2() {
  local rec="$1"
  require_mc_fields "$rec" \
    "scenario dueEqual dueBefore turn1Control turn1Data turn1Keepalive turn1Phase turn1ControlRemaining turn1DataRemaining turn2Control turn2Data turn2Keepalive turn2ControlRemaining turn2DataRemaining fullKeepalive fullControlCountAfter fullOfferOutcome fullTurnKeepalive fullTurnControl fullTurnData done"
  require_numeric_fields_except "$rec" \
    scenario done dueEqual dueBefore turn1Control turn1Data turn1Keepalive turn1Phase \
    turn2Control turn2Data turn2Keepalive fullKeepalive fullOfferOutcome fullTurnKeepalive \
    fullTurnControl fullTurnData
  require_one_of "$rec" dueEqual "true false"
  require_one_of "$rec" dueBefore "true false"
  require_one_of "$rec" turn1Keepalive "true false"
  require_one_of "$rec" turn1Phase "open closing closed"
  require_one_of "$rec" turn2Keepalive "true false"
  require_one_of "$rec" fullKeepalive "true false"
  require_one_of "$rec" fullOfferOutcome "accepted full closed"
  require_one_of "$rec" fullTurnKeepalive "true false"

  check_fields "$rec" assert \
    scenario=MC2 \
    dueEqual=true dueBefore=false \
    turn1Keepalive=true turn1Phase=open \
    turn1ControlRemaining=0 turn1DataRemaining=0 \
    turn2Keepalive=false turn2ControlRemaining=0 turn2DataRemaining=0 \
    fullKeepalive=true fullControlCountAfter=2 fullOfferOutcome=full \
    fullTurnKeepalive=false done=1

  seq_is "$rec" turn1Control "100"
  seq_is "$rec" turn1Data "10"
  seq_is "$rec" turn2Control "101"
  seq_is "$rec" turn2Data "11"
  seq_is "$rec" fullTurnControl "201 202"
  seq_is "$rec" fullTurnData ""

  printf 'mpsc-control-contract|MC2|keepalive=local|capacity=2|done=1\n'
}

# =====================================================================================================
# MC3 — Drain-settled predicate and control-priority shutdown arbitration
# =====================================================================================================

mc3_source() {
  cat >"$tmp/MpscControlMC3.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Runtime.LaneHandoff.MpscControl

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl

namespace MpscControlMC3

private def u (x : UInt64) : String := toString x.toNat

private def seqText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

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

private def boolText (b : Bool) : String := if b then "true" else "false"

private def parseBool (b : Bool) : String := if b then "true" else "false"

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
      throw (IO.userError "mc3: a producer task did not settle within the bound")
    else
      IO.sleep 1
      waitTaskResult t (fuel - 1)

private partial def waitDataWaiterAtLeast (q : @& Mpsc) (want : UInt64) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.dataWaiterCount q
  if n >= want then pure n
  else if fuel == 0 then
    throw (IO.userError s!"mc3: dataWaiterCount did not reach {want} within the bound (last {n})")
  else
    IO.sleep 1
    waitDataWaiterAtLeast q want (fuel - 1)

private partial def waitControlWaiterAtLeast (q : @& Mpsc) (want : UInt64) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.controlWaiterCount q
  if n >= want then pure n
  else if fuel == 0 then
    throw (IO.userError s!"mc3: controlWaiterCount did not reach {want} within the bound (last {n})")
  else
    IO.sleep 1
    waitControlWaiterAtLeast q want (fuel - 1)

private partial def waitControlWaiterZero (q : @& Mpsc) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.controlWaiterCount q
  if n == 0 then pure 0
  else if fuel == 0 then pure n
  else
    IO.sleep 1
    waitControlWaiterZero q (fuel - 1)

private partial def waitDataWaiterZero (q : @& Mpsc) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.dataWaiterCount q
  if n == 0 then pure 0
  else if fuel == 0 then pure n
  else
    IO.sleep 1
    waitDataWaiterZero q (fuel - 1)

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

private def phaseIO (q : @& Mpsc) : IO String := do
  pure (phaseText (← Mpsc.phase q))

private def finishIO (q : @& Mpsc) : IO String := do
  pure (finishText (← Mpsc.finish q))

private def drainSettledIO (q : @& Mpsc) : IO Bool := do
  pure (← Mpsc.drainSettled q)

private def expectAccepted (what : String) (o : OfferOutcome) : IO Unit := do
  match o with
  | .accepted => pure ()
  | _ => throw (IO.userError s!"mc3: staged premise {what} was {offerText o}, expected accepted")

private def expectPremise (what got want : String) : IO Unit := do
  if got != want then
    throw (IO.userError s!"mc3: staged premise {what}={got}, expected {want}")
  pure ()

private def ownerProgram (e : Runtime.Executor 256) : LeanIn.Task.Async String := do
  let q ← ioA (Mpsc.new 2 2)
  let _ ← ioA (expectAccepted "data10" (← Mpsc.tryOffer q (10 : Nat)))
  let _ ← ioA (expectAccepted "data20" (← Mpsc.tryOffer q (20 : Nat)))
  let _ ← ioA (expectAccepted "control100" (← Mpsc.tryOfferControl q (100 : Nat)))
  let _ ← ioA (expectAccepted "control200" (← Mpsc.tryOfferControl q (200 : Nat)))

  let hData ← ioA (Runtime.spawnShared e (offerDataProducer q 30))
  let hControl ← ioA (Runtime.spawnShared e (offerControlProducer q 300))
  let dataParkedCount ← ioA (waitDataWaiterAtLeast q 1 60000)
  let controlParkedCount ← ioA (waitControlWaiterAtLeast q 1 60000)

  let fullControlOutcome ← ioA (do pure (offerText (← Mpsc.tryOfferControl q (400 : Nat))))
  let sealDataAfterFullControl ← ioA (do
    try
      Mpsc.sealData q
      pure "ok"
    catch _ => pure "bad")
  let phaseAfterSealData ← ioA (phaseIO q)
  let dataSealOutcome ← ioA (do pure (producerText (← waitTaskResult hData 60000)))
  let dataWaiterAfterSeal ← ioA (waitDataWaiterZero q 60000)
  let controlWaiterAfterDataSeal ← ioA (do
    let n ← Mpsc.controlWaiterCount q
    pure n)
  let drainSettledAfterDataSeal ← ioA (do pure (boolText (← drainSettledIO q)))
  let finishAfterDataSeal ← ioA (finishIO q)

  let sealControlAfterFull ← ioA (do
    try
      Mpsc.sealControl q
      pure "ok"
    catch _ => pure "bad")
  let phaseAfterSealControl ← ioA (phaseIO q)
  let controlSealOutcome ← ioA (do pure (producerText (← waitTaskResult hControl 60000)))
  let controlWaiterAfterSeal ← ioA (waitControlWaiterZero q 60000)
  let _ ← ioA (do
    let dc ← Mpsc.dataCount q
    let cc ← Mpsc.controlCount q
    expectPremise "dataCountAfterBothSeal" (u dc) "2"
    expectPremise "controlCountAfterBothSeal" (u cc) "2")
  let drainSettledAfterBothSeal ← ioA (do pure (boolText (← drainSettledIO q)))
  let finishAfterBothSeal ← ioA (finishIO q)

  let tr ← ioA (MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false)
  let inFlightAfterTurn ← ioA (do pure (← Mpsc.inFlight q))
  let drainSettledWithInFlight ← ioA (do pure (parseBool (← Mpsc.drainSettled q)))
  let finishWithInFlight ← ioA (finishIO q)
  let inFlightAfterSettle ← ioA (Mpsc.settleInFlight q 4)
  let _ ← ioA (do
    let dc ← Mpsc.dataCount q
    let cc ← Mpsc.controlCount q
    expectPremise "dataCountAfterSettle" (u dc) "0"
    expectPremise "controlCountAfterSettle" (u cc) "0")
  let drainSettledFinal ← ioA (do pure (parseBool (← Mpsc.drainSettled q)))
  let finishFinal ← ioA (finishIO q)
  let phaseFinal ← ioA (phaseIO q)
  let finishRepeat ← ioA (finishIO q)

  return s!"mc|scenario=MC3" ++
    s!"|dataParkedCount={u dataParkedCount}|controlParkedCount={u controlParkedCount}" ++
    s!"|fullControlOutcome={fullControlOutcome}" ++
    s!"|sealDataAfterFullControl={sealDataAfterFullControl}" ++
    s!"|phaseAfterSealData={phaseAfterSealData}" ++
    s!"|dataSealOutcome={dataSealOutcome}" ++
    s!"|dataWaiterAfterSeal={u dataWaiterAfterSeal}" ++
    s!"|controlWaiterAfterDataSeal={u controlWaiterAfterDataSeal}" ++
    s!"|drainSettledAfterDataSeal={drainSettledAfterDataSeal}" ++
    s!"|finishAfterDataSeal={finishAfterDataSeal}" ++
    s!"|sealControlAfterFull={sealControlAfterFull}" ++
    s!"|phaseAfterSealControl={phaseAfterSealControl}" ++
    s!"|controlSealOutcome={controlSealOutcome}" ++
    s!"|controlWaiterAfterSeal={u controlWaiterAfterSeal}" ++
    s!"|drainSettledAfterBothSeal={drainSettledAfterBothSeal}" ++
    s!"|finishAfterBothSeal={finishAfterBothSeal}" ++
    s!"|turnControl={seqText tr.control}|turnData={seqText tr.data}" ++
    s!"|turnPhase={phaseText tr.phase}" ++
    s!"|inFlightAfterTurn={u inFlightAfterTurn}" ++
    s!"|drainSettledWithInFlight={drainSettledWithInFlight}" ++
    s!"|finishWithInFlight={finishWithInFlight}" ++
    s!"|inFlightAfterSettle={u inFlightAfterSettle}" ++
    s!"|drainSettledFinal={drainSettledFinal}" ++
    s!"|finishFinal={finishFinal}|phaseFinal={phaseFinal}" ++
    s!"|finishRepeat={finishRepeat}|done=1"

end MpscControlMC3

public def main (_args : List String) : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let record ← Runtime.runFresh e (MpscControlMC3.ownerProgram e)
  IO.println record
  (← IO.getStdout).flush
  carriers.stop
  carriers.join
  return 0
LEAN
}

check_mc3() {
  local rec="$1" key n
  require_mc_fields "$rec" \
    "scenario dataParkedCount controlParkedCount fullControlOutcome sealDataAfterFullControl phaseAfterSealData dataSealOutcome dataWaiterAfterSeal controlWaiterAfterDataSeal drainSettledAfterDataSeal finishAfterDataSeal sealControlAfterFull phaseAfterSealControl controlSealOutcome controlWaiterAfterSeal drainSettledAfterBothSeal finishAfterBothSeal turnControl turnData turnPhase inFlightAfterTurn drainSettledWithInFlight finishWithInFlight inFlightAfterSettle drainSettledFinal finishFinal phaseFinal finishRepeat done"
  require_numeric_fields_except "$rec" \
    scenario done \
    fullControlOutcome sealDataAfterFullControl phaseAfterSealData dataSealOutcome \
    drainSettledAfterDataSeal finishAfterDataSeal sealControlAfterFull phaseAfterSealControl \
    controlSealOutcome drainSettledAfterBothSeal finishAfterBothSeal turnControl turnData turnPhase \
    drainSettledWithInFlight finishWithInFlight drainSettledFinal finishFinal phaseFinal finishRepeat

  require_one_of "$rec" fullControlOutcome "accepted full closed"
  require_one_of "$rec" sealDataAfterFullControl "ok bad"
  require_one_of "$rec" phaseAfterSealData "open closing closed"
  require_one_of "$rec" dataSealOutcome "accepted full closed cancelled"
  require_one_of "$rec" drainSettledAfterDataSeal "true false"
  require_one_of "$rec" finishAfterDataSeal "settled notSealed blocked"
  require_one_of "$rec" sealControlAfterFull "ok bad"
  require_one_of "$rec" phaseAfterSealControl "open closing closed"
  require_one_of "$rec" controlSealOutcome "accepted full closed cancelled"
  require_one_of "$rec" drainSettledAfterBothSeal "true false"
  require_one_of "$rec" finishAfterBothSeal "settled notSealed blocked"
  require_one_of "$rec" turnPhase "open closing closed"
  require_one_of "$rec" drainSettledWithInFlight "true false"
  require_one_of "$rec" finishWithInFlight "settled notSealed blocked"
  require_one_of "$rec" drainSettledFinal "true false"
  require_one_of "$rec" finishFinal "settled notSealed blocked"
  require_one_of "$rec" phaseFinal "open closing closed"
  require_one_of "$rec" finishRepeat "settled notSealed blocked"

  for key in dataParkedCount controlParkedCount; do
    n="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
    is_nat "$n" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
    [ $((10#$n)) -ge 1 ] || setup_error "$scenario staged premise $key=$n, expected at least 1" "record: [$rec]"
  done

  check_fields "$rec" assert \
    scenario=MC3 \
    fullControlOutcome=full \
    sealDataAfterFullControl=ok phaseAfterSealData=closing dataSealOutcome=closed \
    dataWaiterAfterSeal=0 controlWaiterAfterDataSeal=1 \
    drainSettledAfterDataSeal=false finishAfterDataSeal=notSealed \
    sealControlAfterFull=ok phaseAfterSealControl=closing controlSealOutcome=closed \
    controlWaiterAfterSeal=0 drainSettledAfterBothSeal=false finishAfterBothSeal=blocked \
    turnPhase=closing inFlightAfterTurn=4 \
    drainSettledWithInFlight=false finishWithInFlight=blocked \
    inFlightAfterSettle=0 drainSettledFinal=true finishFinal=settled \
    phaseFinal=closed finishRepeat=settled done=1

  seq_is "$rec" turnControl "100 200"
  seq_is "$rec" turnData "10 20"

  printf 'mpsc-control-contract|MC3|sealed=2|turn=4|settled=1|done=1\n'
}

# =====================================================================================================
# MC4 — Control producer park/cancel and seal release
# =====================================================================================================

mc4_source() {
  cat >"$tmp/MpscControlMC4.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff

namespace MpscControlMC4

private def u (x : UInt64) : String := toString x.toNat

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
      throw (IO.userError "mc4: a producer task did not settle within the bound")
    else
      IO.sleep 1
      waitTaskResult t (fuel - 1)

private partial def waitControlWaiterAtLeast (q : @& Mpsc) (want : UInt64) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.controlWaiterCount q
  if n >= want then pure n
  else if fuel == 0 then
    throw (IO.userError s!"mc4: controlWaiterCount did not reach {want} within the bound (last {n})")
  else
    IO.sleep 1
    waitControlWaiterAtLeast q want (fuel - 1)

private partial def waitControlWaiterZero (q : @& Mpsc) (fuel : Nat) : IO UInt64 := do
  let n ← Mpsc.controlWaiterCount q
  if n == 0 then pure 0
  else if fuel == 0 then pure n
  else
    IO.sleep 1
    waitControlWaiterZero q (fuel - 1)

private def offerControlProducer (q : @& Mpsc) (v : Nat) : LeanIn.Task.Async ProducerResult := do
  let o ← Mpsc.offerControl q v
  return .offer o

private def ioA {α : Type} (act : IO α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
      let v ← act
      k v ctx⟩

private def takeControlItem (q : @& Mpsc) : IO (String × Nat) := do
  match ← Mpsc.takeControl (γ := Nat) q with
  | .item v => pure ("item", v)
  | .empty => pure ("empty", 0)
  | .closed => pure ("closed", 0)

private def takeDataBatchItem (q : @& Mpsc) (max : Nat) : IO (String × Nat) := do
  match ← Mpsc.takeDataBatch (α := Nat) q max with
  | .batch items =>
    match items with
    | v :: _ => pure ("batch", v)
    | [] => pure ("batch", 0)
  | .empty => pure ("empty", 0)
  | .closed => pure ("closed", 0)

private def expectAccepted (what : String) (o : OfferOutcome) : IO Unit := do
  match o with
  | .accepted => pure ()
  | _ => throw (IO.userError s!"mc4: staged premise {what} was {offerText o}, expected accepted")

private def ownerProgram (e : Runtime.Executor 256) : LeanIn.Task.Async String := do
  let q1 ← ioA (Mpsc.new 1 1)
  let _ ← ioA (expectAccepted "control100" (← Mpsc.tryOfferControl q1 (100 : Nat)))
  let cancelDataIndependent ← ioA (do pure (offerText (← Mpsc.tryOffer q1 (10 : Nat))))
  let hCancel ← ioA (Runtime.spawnShared e (offerControlProducer q1 200))
  let cancelParkedCount ← ioA (waitControlWaiterAtLeast q1 1 60000)
  ioA (LeanIn.Task.Task.cancel hCancel (Runtime.sharedPush e) .cancelled)
  let cancelOutcome ← ioA (do pure (producerText (← waitTaskResult hCancel 60000)))
  let cancelWaiterAfter ← ioA (waitControlWaiterZero q1 60000)
  let (take100Outcome, cancelDrainedVal) ← ioA (takeControlItem q1)
  let _ ← ioA (do
    if take100Outcome != "item" then
      throw (IO.userError s!"mc4: staged premise cancel take outcome was {take100Outcome}, expected item")
    pure ())
  let _ ← ioA (do let _ ← Mpsc.settleInFlight q1 1; pure ())
  let (cancelTakeAfter, cancelLateVal) ← ioA (takeControlItem q1)
  let canceledSeen : Nat := if cancelDrainedVal == 200 || cancelLateVal == 200 then 1 else 0

  let _ ← ioA (expectAccepted "control300" (← Mpsc.tryOfferControl q1 (300 : Nat)))
  let hWake ← ioA (Runtime.spawnShared e (offerControlProducer q1 400))
  let wakeParkedCount ← ioA (waitControlWaiterAtLeast q1 1 60000)
  let (wakeFirstOutcome, wakeFirstTake) ← ioA (takeControlItem q1)
  let _ ← ioA (do
    if wakeFirstOutcome != "item" then
      throw (IO.userError s!"mc4: staged premise wake first take was {wakeFirstOutcome}, expected item")
    pure ())
  let _ ← ioA (do let _ ← Mpsc.settleInFlight q1 1; pure ())
  let wakeOutcome ← ioA (do pure (producerText (← waitTaskResult hWake 60000)))
  let (wakeSecondOutcome, wakeSecondTake) ← ioA (takeControlItem q1)
  let _ ← ioA (do
    if wakeSecondOutcome != "item" then
      throw (IO.userError s!"mc4: staged premise wake second take was {wakeSecondOutcome}, expected item")
    pure ())
  let _ ← ioA (do let _ ← Mpsc.settleInFlight q1 1; pure ())
  let wakeWaiterAfter ← ioA (waitControlWaiterZero q1 60000)

  let q2 ← ioA (Mpsc.new 1 1)
  let _ ← ioA (expectAccepted "sealData20" (← Mpsc.tryOffer q2 (20 : Nat)))
  let sealDataBefore ← ioA (do pure (offerText (← Mpsc.tryOfferControl q2 (500 : Nat))))
  let hSeal ← ioA (Runtime.spawnShared e (offerControlProducer q2 600))
  let sealParkedCount ← ioA (waitControlWaiterAtLeast q2 1 60000)
  ioA (Mpsc.sealControl q2)
  let sealParkedOutcome ← ioA (do pure (producerText (← waitTaskResult hSeal 60000)))
  let sealWaiterAfter ← ioA (waitControlWaiterZero q2 60000)
  let sealDataCountAfter ← ioA (do pure (← Mpsc.dataCount q2))
  let (sealControlOutcome, sealControlDrainedVal) ← ioA (takeControlItem q2)
  let _ ← ioA (do
    if sealControlOutcome != "item" then
      throw (IO.userError s!"mc4: staged premise sealed control take was {sealControlOutcome}, expected item")
    pure ())
  let _ ← ioA (do let _ ← Mpsc.settleInFlight q2 1; pure ())
  let (sealControlNext, _) ← ioA (takeControlItem q2)
  let sealLateControl ← ioA (do pure (offerText (← Mpsc.tryOfferControl q2 (700 : Nat))))
  let (sealDataOutcome, sealDataDrainedVal) ← ioA (takeDataBatchItem q2 8)
  let _ ← ioA (do
    if sealDataOutcome != "batch" then
      throw (IO.userError s!"mc4: staged premise sealed data take was {sealDataOutcome}, expected batch")
    pure ())
  let _ ← ioA (do let _ ← Mpsc.settleInFlight q2 1; pure ())

  return s!"mc|scenario=MC4" ++
    s!"|cancelParkedCount={u cancelParkedCount}" ++
    s!"|cancelDataIndependent={cancelDataIndependent}" ++
    s!"|cancelOutcome={cancelOutcome}|cancelWaiterAfter={u cancelWaiterAfter}" ++
    s!"|cancelDrained={cancelDrainedVal}|cancelTakeAfter={cancelTakeAfter}" ++
    s!"|canceledSeen={canceledSeen}" ++
    s!"|wakeParkedCount={u wakeParkedCount}|wakeFirstTake={wakeFirstTake}" ++
    s!"|wakeOutcome={wakeOutcome}|wakeSecondTake={wakeSecondTake}" ++
    s!"|wakeWaiterAfter={u wakeWaiterAfter}" ++
    s!"|sealParkedCount={u sealParkedCount}|sealDataBefore={sealDataBefore}" ++
    s!"|sealParkedOutcome={sealParkedOutcome}|sealWaiterAfter={u sealWaiterAfter}" ++
    s!"|sealControlDrained={sealControlDrainedVal}|sealControlNext={sealControlNext}" ++
    s!"|sealDataCountAfter={u sealDataCountAfter}|sealDataDrained={sealDataDrainedVal}" ++
    s!"|sealLateControl={sealLateControl}|done=1"

end MpscControlMC4

public def main (_args : List String) : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let record ← Runtime.runFresh e (MpscControlMC4.ownerProgram e)
  IO.println record
  (← IO.getStdout).flush
  carriers.stop
  carriers.join
  return 0
LEAN
}

check_mc4() {
  local rec="$1" key n
  require_mc_fields "$rec" \
    "scenario cancelParkedCount cancelDataIndependent cancelOutcome cancelWaiterAfter cancelDrained cancelTakeAfter canceledSeen wakeParkedCount wakeFirstTake wakeOutcome wakeSecondTake wakeWaiterAfter sealParkedCount sealDataBefore sealParkedOutcome sealWaiterAfter sealControlDrained sealControlNext sealDataCountAfter sealDataDrained sealLateControl done"
  require_numeric_fields_except "$rec" \
    scenario done cancelDataIndependent cancelOutcome cancelTakeAfter \
    wakeOutcome sealDataBefore sealParkedOutcome sealControlNext sealLateControl

  require_one_of "$rec" cancelDataIndependent "accepted full closed"
  require_one_of "$rec" cancelOutcome "accepted full closed cancelled"
  require_one_of "$rec" cancelTakeAfter "item empty closed"
  require_one_of "$rec" wakeOutcome "accepted full closed"
  require_one_of "$rec" sealDataBefore "accepted full closed"
  require_one_of "$rec" sealParkedOutcome "accepted full closed cancelled"
  require_one_of "$rec" sealControlNext "item empty closed"
  require_one_of "$rec" sealLateControl "accepted full closed"

  for key in cancelParkedCount wakeParkedCount sealParkedCount; do
    n="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
    is_nat "$n" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
    [ $((10#$n)) -ge 1 ] || setup_error "$scenario staged premise $key=$n, expected at least 1" "record: [$rec]"
  done

  check_fields "$rec" assert \
    scenario=MC4 \
    cancelDataIndependent=accepted cancelOutcome=cancelled \
    cancelWaiterAfter=0 cancelDrained=100 cancelTakeAfter=empty canceledSeen=0 \
    wakeFirstTake=300 wakeOutcome=accepted wakeSecondTake=400 wakeWaiterAfter=0 \
    sealDataBefore=accepted sealParkedOutcome=closed sealWaiterAfter=0 \
    sealControlDrained=500 sealControlNext=closed \
    sealDataCountAfter=1 sealDataDrained=20 sealLateControl=closed done=1

  printf 'mpsc-control-contract|MC4|parked=3|cancel=1|seal=closed|done=1\n'
}

# =====================================================================================================
# MC5 — Control slot ownership, marking, tombstone, and finalizer
# =====================================================================================================

mc5_source() {
  cat >"$tmp/MpscControlMC5.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Mpsc

open LeanIn.Runtime.LaneHandoff

namespace MpscControlMC5

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

opaque Probe : Type

@[extern "mc_probe_new"] opaque probeNew (tag : UInt64) : IO Probe
@[extern "mc_probe_tag"] opaque probeTag (p : @& Probe) : BaseIO UInt64
@[extern "mc_probe_mt"] opaque probeMt (p : @& Probe) : BaseIO UInt64
@[extern "mc_probe_rc"] opaque probeRc (p : @& Probe) : BaseIO UInt64
@[extern "mc_probe_finalized"] opaque probeFinalized : BaseIO UInt64
@[extern "mc_probe_reset"] opaque probeReset : BaseIO Unit

@[noinline] private def consumeProbe (p : Probe) : IO Unit := do
  let _ ← probeTag p
  pure ()

private def controlCalibration : IO (UInt64 × UInt64) := do
  let p ← probeNew 900
  let tag ← probeTag p
  let mt ← probeMt p
  pure (tag, mt)

private def acceptedControlObserveDrop (q : @& Mpsc) (tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let mtBefore ← probeMt p
  let rcBefore ← probeRc p
  let out ← Mpsc.tryOfferControl (γ := Probe) q p
  let mtAfter ← probeMt p
  let rcAfter ← probeRc p
  pure (offerText out, mtBefore, mtAfter, rcBefore, rcAfter)

private def offerControlDropCaller (q : @& Mpsc) (tag : UInt64) : IO String := do
  let p ← probeNew tag
  let out ← Mpsc.tryOfferControl (γ := Probe) q p
  pure (offerText out)

private def offerDataDropCaller (q : @& Mpsc) (tag : UInt64) : IO String := do
  let p ← probeNew tag
  let out ← Mpsc.tryOffer q p
  pure (offerText out)

private def lateControlObserveDrop (q : @& Mpsc) (tag : UInt64) :
    IO (String × UInt64 × UInt64) := do
  let p ← probeNew tag
  let rcBefore ← probeRc p
  let out ← Mpsc.tryOfferControl (γ := Probe) q p
  let rcAfter ← probeRc p
  pure (offerText out, rcBefore, rcAfter)

private def fullControlObserveDrop (q : @& Mpsc) (tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64) := do
  let p ← probeNew tag
  let rcBefore ← probeRc p
  let out ← Mpsc.tryOfferControl (γ := Probe) q p
  let mtAfter ← probeMt p
  let rcAfter ← probeRc p
  pure (offerText out, mtAfter, rcBefore, rcAfter)

private def takeControlObserveDrop (q : @& Mpsc) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64) := do
  match ← Mpsc.takeControl (γ := Probe) q with
  | .item item =>
    let beforeDrop ← probeFinalized
    let tag ← probeTag item
    let mt ← probeMt item
    let rc ← probeRc item
    pure ("item", tag, mt, rc, beforeDrop)
  | .empty =>
    let beforeDrop ← probeFinalized
    pure ("empty", 0, 0, 0, beforeDrop)
  | .closed =>
    let beforeDrop ← probeFinalized
    pure ("closed", 0, 0, 0, beforeDrop)

private def takeControlOutcomeOnly (q : @& Mpsc) : IO String := do
  match ← Mpsc.takeControl (γ := Probe) q with
  | .item _ => pure "item"
  | .empty => pure "empty"
  | .closed => pure "closed"

@[noinline] private def consumeTake (o : TakeOutcome Probe) : IO Unit := do
  match o with
  | .item _ => pure ()
  | .empty => pure ()
  | .closed => pure ()

private structure DestroyResult where
  destroyResidualCountBefore : UInt64
  finalizedBeforeDestroy : UInt64
  finalizedAfterDestroy : UInt64
  finalizedAfterSecondDestroy : UInt64
  lateOutcome : String
  lateRcBefore : UInt64
  lateRcAfter : UInt64
  lateTakeOutcome : String
  finalizedBeforeLateDrop : UInt64
  finalizedAfterLateDrop : UInt64

private def runDestroyStep : IO DestroyResult := do
  let q ← Mpsc.new 2 2
  let _ ← offerControlDropCaller q 40
  let _ ← offerControlDropCaller q 41
  let _ ← offerDataDropCaller q 50
  let _ ← offerDataDropCaller q 51
  let cc ← Mpsc.controlCount q
  let dc ← Mpsc.dataCount q
  let destroyResidualCountBefore := cc + dc
  let finalizedBeforeDestroy ← probeFinalized
  Mpsc.destroy q
  let finalizedAfterDestroy ← probeFinalized
  Mpsc.destroy q
  let finalizedAfterSecondDestroy ← probeFinalized
  let finalizedBeforeLateDrop ← probeFinalized
  let (lateOutcome, lateRcBefore, lateRcAfter) ← lateControlObserveDrop q 42
  let finalizedAfterLateDrop ← probeFinalized
  let lateTakeOutcome ← takeControlOutcomeOnly q
  pure
    { destroyResidualCountBefore := destroyResidualCountBefore
      finalizedBeforeDestroy := finalizedBeforeDestroy
      finalizedAfterDestroy := finalizedAfterDestroy
      finalizedAfterSecondDestroy := finalizedAfterSecondDestroy
      lateOutcome := lateOutcome
      lateRcBefore := lateRcBefore
      lateRcAfter := lateRcAfter
      lateTakeOutcome := lateTakeOutcome
      finalizedBeforeLateDrop := finalizedBeforeLateDrop
      finalizedAfterLateDrop := finalizedAfterLateDrop }

private structure InflightResult where
  inflightTakeOutcome : String
  inflightTag : UInt64
  inflightRc : UInt64
  inFlightAfterInflightTake : UInt64
  finalizedBeforeInflightDestroy : UInt64
  finalizedAfterInflightDestroy : UInt64
  inFlightAfterInflightSettle : UInt64
  finalizedBeforeInflightDrop : UInt64
  finalizedAfterInflightDrop : UInt64

private def runInflightItem (q : @& Mpsc) : IO InflightResult := do
  match ← Mpsc.takeControl (γ := Probe) q with
  | .item item =>
    let inflightTag ← probeTag item
    let inflightRc ← probeRc item
    let inFlightAfterInflightTake ← Mpsc.inFlight q
    let finalizedBeforeInflightDestroy ← probeFinalized
    Mpsc.destroy q
    let finalizedAfterInflightDestroy ← probeFinalized
    let inFlightAfterInflightSettle ← Mpsc.settleInFlight q 1
    let finalizedBeforeInflightDrop ← probeFinalized
    consumeProbe item
    let finalizedAfterInflightDrop ← probeFinalized
    pure
      { inflightTakeOutcome := "item"
        inflightTag := inflightTag
        inflightRc := inflightRc
        inFlightAfterInflightTake := inFlightAfterInflightTake
        finalizedBeforeInflightDestroy := finalizedBeforeInflightDestroy
        finalizedAfterInflightDestroy := finalizedAfterInflightDestroy
        inFlightAfterInflightSettle := inFlightAfterInflightSettle
        finalizedBeforeInflightDrop := finalizedBeforeInflightDrop
        finalizedAfterInflightDrop := finalizedAfterInflightDrop }
  | .empty =>
    let inFlightAfterInflightTake ← Mpsc.inFlight q
    let finalizedBeforeInflightDestroy ← probeFinalized
    Mpsc.destroy q
    let finalizedAfterInflightDestroy ← probeFinalized
    let inFlightAfterInflightSettle ← Mpsc.settleInFlight q 1
    let finalizedBeforeInflightDrop ← probeFinalized
    let finalizedAfterInflightDrop ← probeFinalized
    pure
      { inflightTakeOutcome := "empty"
        inflightTag := 0
        inflightRc := 0
        inFlightAfterInflightTake := inFlightAfterInflightTake
        finalizedBeforeInflightDestroy := finalizedBeforeInflightDestroy
        finalizedAfterInflightDestroy := finalizedAfterInflightDestroy
        inFlightAfterInflightSettle := inFlightAfterInflightSettle
        finalizedBeforeInflightDrop := finalizedBeforeInflightDrop
        finalizedAfterInflightDrop := finalizedAfterInflightDrop }
  | .closed =>
    let inFlightAfterInflightTake ← Mpsc.inFlight q
    let finalizedBeforeInflightDestroy ← probeFinalized
    Mpsc.destroy q
    let finalizedAfterInflightDestroy ← probeFinalized
    let inFlightAfterInflightSettle ← Mpsc.settleInFlight q 1
    let finalizedBeforeInflightDrop ← probeFinalized
    let finalizedAfterInflightDrop ← probeFinalized
    pure
      { inflightTakeOutcome := "closed"
        inflightTag := 0
        inflightRc := 0
        inFlightAfterInflightTake := inFlightAfterInflightTake
        finalizedBeforeInflightDestroy := finalizedBeforeInflightDestroy
        finalizedAfterInflightDestroy := finalizedAfterInflightDestroy
        inFlightAfterInflightSettle := inFlightAfterInflightSettle
        finalizedBeforeInflightDrop := finalizedBeforeInflightDrop
        finalizedAfterInflightDrop := finalizedAfterInflightDrop }

private def runInflightStep : IO InflightResult := do
  let q ← Mpsc.new 1 1
  let _ ← offerControlDropCaller q 60
  runInflightItem q

private def runFinalizerStep : IO Unit := do
  let q ← Mpsc.new 1 1
  let _ ← offerControlDropCaller q 70
  pure ()

def runMC5 : IO UInt32 := do
  let _ ← probeReset
  let finalizedBeforeControl ← probeFinalized
  let (controlTag, controlMt) ← controlCalibration
  let finalizedAfterControl ← probeFinalized

  let q ← Mpsc.new 2 2
  let initControlCount ← Mpsc.controlCount q

  let finalizedBeforeCallerDrop ← probeFinalized
  let (acceptOutcome, acceptMtBefore, acceptMtAfter, acceptRcBefore, acceptRcAfter) ←
    acceptedControlObserveDrop q 10
  let finalizedAfterCallerDrop ← probeFinalized
  let controlCountAfterOffer ← Mpsc.controlCount q

  let (takeOutcome, takeTag, takeMt, takeRc, finalizedBeforeItemDrop) ← takeControlObserveDrop q
  let finalizedAfterItemDrop ← probeFinalized
  let controlCountAfterTake ← Mpsc.controlCount q
  let inFlightAfterTake ← Mpsc.inFlight q
  let inFlightAfterSettle ← Mpsc.settleInFlight q 1

  let qf ← Mpsc.new 2 1
  let _ ← offerControlDropCaller qf 20
  let finalizedBeforeFullDrop ← probeFinalized
  let (fullOutcome, fullMtAfter, fullRcBefore, fullRcAfter) ← fullControlObserveDrop qf 30
  let finalizedAfterFullDrop ← probeFinalized
  let fullControlCount ← Mpsc.controlCount qf

  let dr ← runDestroyStep
  let finalizedAfterDestroyQueueDrop ← probeFinalized

  let ir ← runInflightStep
  let finalizedAfterInflightQueueDrop ← probeFinalized

  let finalizedBeforeFinalizerQueue ← probeFinalized
  runFinalizerStep
  let finalizedAfterFinalizerQueue ← probeFinalized

  say (s!"mc|scenario=MC5" ++
    s!"|controlTag={u controlTag}|controlMt={u controlMt}" ++
    s!"|finalizedBeforeControl={u finalizedBeforeControl}|finalizedAfterControl={u finalizedAfterControl}" ++
    s!"|initControlCount={u initControlCount}" ++
    s!"|acceptOutcome={acceptOutcome}|acceptMtBefore={u acceptMtBefore}|acceptMtAfter={u acceptMtAfter}" ++
    s!"|acceptRcBefore={u acceptRcBefore}|acceptRcAfter={u acceptRcAfter}" ++
    s!"|finalizedBeforeCallerDrop={u finalizedBeforeCallerDrop}|finalizedAfterCallerDrop={u finalizedAfterCallerDrop}" ++
    s!"|controlCountAfterOffer={u controlCountAfterOffer}" ++
    s!"|takeOutcome={takeOutcome}|takeTag={u takeTag}|takeMt={u takeMt}|takeRc={u takeRc}" ++
    s!"|controlCountAfterTake={u controlCountAfterTake}|inFlightAfterTake={u inFlightAfterTake}" ++
    s!"|finalizedBeforeItemDrop={u finalizedBeforeItemDrop}|finalizedAfterItemDrop={u finalizedAfterItemDrop}" ++
    s!"|inFlightAfterSettle={u inFlightAfterSettle}" ++
    s!"|fullOutcome={fullOutcome}|fullMtAfter={u fullMtAfter}" ++
    s!"|fullRcBefore={u fullRcBefore}|fullRcAfter={u fullRcAfter}|fullControlCount={u fullControlCount}" ++
    s!"|finalizedBeforeFullDrop={u finalizedBeforeFullDrop}|finalizedAfterFullDrop={u finalizedAfterFullDrop}" ++
    s!"|destroyResidualCountBefore={u dr.destroyResidualCountBefore}" ++
    s!"|finalizedBeforeDestroy={u dr.finalizedBeforeDestroy}" ++
    s!"|finalizedAfterDestroy={u dr.finalizedAfterDestroy}" ++
    s!"|finalizedAfterSecondDestroy={u dr.finalizedAfterSecondDestroy}" ++
    s!"|lateOutcome={dr.lateOutcome}|lateRcBefore={u dr.lateRcBefore}|lateRcAfter={u dr.lateRcAfter}" ++
    s!"|lateTakeOutcome={dr.lateTakeOutcome}" ++
    s!"|finalizedBeforeLateDrop={u dr.finalizedBeforeLateDrop}|finalizedAfterLateDrop={u dr.finalizedAfterLateDrop}" ++
    s!"|finalizedAfterDestroyQueueDrop={u finalizedAfterDestroyQueueDrop}" ++
    s!"|inflightTakeOutcome={ir.inflightTakeOutcome}|inflightTag={u ir.inflightTag}" ++
    s!"|inflightRc={u ir.inflightRc}|inFlightAfterInflightTake={u ir.inFlightAfterInflightTake}" ++
    s!"|finalizedBeforeInflightDestroy={u ir.finalizedBeforeInflightDestroy}" ++
    s!"|finalizedAfterInflightDestroy={u ir.finalizedAfterInflightDestroy}" ++
    s!"|inFlightAfterInflightSettle={u ir.inFlightAfterInflightSettle}" ++
    s!"|finalizedBeforeInflightDrop={u ir.finalizedBeforeInflightDrop}" ++
    s!"|finalizedAfterInflightDrop={u ir.finalizedAfterInflightDrop}" ++
    s!"|finalizedAfterInflightQueueDrop={u finalizedAfterInflightQueueDrop}" ++
    s!"|finalizedBeforeFinalizerQueue={u finalizedBeforeFinalizerQueue}" ++
    s!"|finalizedAfterFinalizerQueue={u finalizedAfterFinalizerQueue}|done=1")
  return 0

end MpscControlMC5

public def main (_args : List String) : IO UInt32 := MpscControlMC5.runMC5
LEAN
}

check_mc5() {
  local rec="$1"
  require_mc_fields "$rec" \
    "scenario controlTag controlMt finalizedBeforeControl finalizedAfterControl initControlCount acceptOutcome acceptMtBefore acceptMtAfter acceptRcBefore acceptRcAfter finalizedBeforeCallerDrop finalizedAfterCallerDrop controlCountAfterOffer takeOutcome takeTag takeMt takeRc controlCountAfterTake inFlightAfterTake finalizedBeforeItemDrop finalizedAfterItemDrop inFlightAfterSettle fullOutcome fullMtAfter fullRcBefore fullRcAfter fullControlCount finalizedBeforeFullDrop finalizedAfterFullDrop destroyResidualCountBefore finalizedBeforeDestroy finalizedAfterDestroy finalizedAfterSecondDestroy lateOutcome lateRcBefore lateRcAfter lateTakeOutcome finalizedBeforeLateDrop finalizedAfterLateDrop finalizedAfterDestroyQueueDrop inflightTakeOutcome inflightTag inflightRc inFlightAfterInflightTake finalizedBeforeInflightDestroy finalizedAfterInflightDestroy inFlightAfterInflightSettle finalizedBeforeInflightDrop finalizedAfterInflightDrop finalizedAfterInflightQueueDrop finalizedBeforeFinalizerQueue finalizedAfterFinalizerQueue done"
  require_numeric_fields_except "$rec" \
    scenario done acceptOutcome takeOutcome fullOutcome lateOutcome lateTakeOutcome inflightTakeOutcome

  require_one_of "$rec" acceptOutcome "accepted full closed"
  require_one_of "$rec" takeOutcome "item empty closed"
  require_one_of "$rec" fullOutcome "accepted full closed"
  require_one_of "$rec" fullMtAfter "0 1"
  require_one_of "$rec" lateOutcome "accepted full closed"
  require_one_of "$rec" lateTakeOutcome "item empty closed"
  require_one_of "$rec" inflightTakeOutcome "item empty closed"

  check_fields "$rec" premise \
    controlTag=900 controlMt=0 finalizedBeforeControl=0 \
    acceptMtBefore=0 acceptRcBefore=1 \
    fullRcBefore=1 lateRcBefore=1
  premise_add "$rec" finalizedAfterControl finalizedBeforeControl 1 \
    "the finalizer reader did not count the control payload's drop"

  check_fields "$rec" assert \
    scenario=MC5 \
    initControlCount=0 \
    acceptOutcome=accepted acceptMtAfter=1 acceptRcAfter=2 \
    controlCountAfterOffer=1 \
    takeOutcome=item takeTag=10 takeMt=1 takeRc=1 \
    controlCountAfterTake=0 inFlightAfterTake=1 inFlightAfterSettle=0 \
    fullOutcome=full fullRcAfter=1 fullControlCount=1 \
    destroyResidualCountBefore=4 \
    lateOutcome=closed lateRcAfter=1 lateTakeOutcome=closed \
    inflightTakeOutcome=item inflightTag=60 inflightRc=1 \
    inFlightAfterInflightTake=1 inFlightAfterInflightSettle=0 \
    done=1

  assert_add "$rec" acceptRcAfter acceptRcBefore 1 "borrowed control acceptance did not retain exactly one reference"
  assert_add "$rec" finalizedAfterCallerDrop finalizedBeforeCallerDrop 0 \
    "dropping the caller's reference released a queued control payload"
  assert_add "$rec" finalizedAfterItemDrop finalizedBeforeItemDrop 1 \
    "dropping the taken control item did not release its payload exactly once"
  assert_add "$rec" fullRcAfter fullRcBefore 0 "full control refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterFullDrop finalizedBeforeFullDrop 1 \
    "full-refused control payload was not released once when the caller dropped it"
  assert_add "$rec" finalizedAfterDestroy finalizedBeforeDestroy 4 \
    "control destroy did not release all four residual payloads exactly once"
  assert_add "$rec" finalizedAfterSecondDestroy finalizedAfterDestroy 0 \
    "a second control destroy released a residual payload again"
  assert_add "$rec" lateRcAfter lateRcBefore 0 "closed control refusal changed the caller's reference count"
  assert_add "$rec" finalizedAfterLateDrop finalizedBeforeLateDrop 1 \
    "closed-refused control payload was not released once when the caller dropped it"
  assert_add "$rec" finalizedAfterDestroyQueueDrop finalizedAfterLateDrop 0 \
    "dropping a destroyed control queue released a payload again"
  assert_add "$rec" finalizedAfterInflightDestroy finalizedBeforeInflightDestroy 0 \
    "destroy released an in-flight control item's payload"
  assert_add "$rec" finalizedAfterInflightDrop finalizedBeforeInflightDrop 1 \
    "dropping the in-flight control item did not release its payload exactly once"
  assert_add "$rec" finalizedAfterInflightQueueDrop finalizedAfterInflightDrop 0 \
    "dropping the control queue after an in-flight item released a payload again"
  assert_add "$rec" finalizedAfterFinalizerQueue finalizedBeforeFinalizerQueue 1 \
    "the control shell finalizer did not release its residual payload exactly once"

  printf 'mpsc-control-contract|MC5|ownership=exact|destroy=1|finalizer=1|done=1\n'
}

# =====================================================================================================
# Dispatch
# =====================================================================================================

case "$scenario" in
MH7)
  build_library
  mh7_compile_controls
  mh7_source
  build_caller MpscControlMH7 "$tmp/mpscControlMH7" no
  rec="$(run_caller "$tmp/mpscControlMH7" MH7)"
  check_mh7 "$rec"
  ;;
MC1)
  mc1_source
  build_caller MpscControlMC1 "$tmp/mpscControlMC1" no
  rec="$(run_caller "$tmp/mpscControlMC1" MC1)"
  check_mc1 "$rec"
  ;;
MC2)
  mc2_source
  build_caller MpscControlMC2 "$tmp/mpscControlMC2" no
  rec="$(run_caller "$tmp/mpscControlMC2" MC2)"
  check_mc2 "$rec"
  ;;
MC3)
  mc3_source
  build_caller MpscControlMC3 "$tmp/mpscControlMC3" no
  rec="$(run_caller "$tmp/mpscControlMC3" MC3)"
  check_mc3 "$rec"
  ;;
MC4)
  mc4_source
  build_caller MpscControlMC4 "$tmp/mpscControlMC4" no
  rec="$(run_caller "$tmp/mpscControlMC4" MC4)"
  check_mc4 "$rec"
  ;;
MC5)
  mc5_source
  build_caller MpscControlMC5 "$tmp/mpscControlMC5" yes
  rec="$(run_caller "$tmp/mpscControlMC5" MC5)"
  check_mc5 "$rec"
  ;;
esac

exit 0

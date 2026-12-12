#!/usr/bin/env bash
#
# Capacity sweep for the owner ring: does an ordinary owner operation's cost rise with the ring's capacity?
#
# The retained `LeanIn.Ring` is the Array-backed baseline. On a cell another thread has already reached — the
# state a running carrier's pool is in — a marked array is never exclusive, so every push and take copies the
# store and the per-operation cost is expected to rise with capacity. `LeanIn.OwnerRing` keeps its elements in
# the two-list `Deque`, so an ordinary push is O(1) and an ordinary take is amortised O(1), with a possible
# linear reversal when the read side is refilled from the write side.
#
# Both arms run from the candidate binary. The legacy `LeanIn.Ring` source is unchanged from revision
# 71bc2fd36d5f45c8d635957464074ea5f172324a, which is the comparison baseline; the candidate revision is identified
# by the record's `candidate_commit` field. The record also names the machine that produced the readings — its
# host name and, where the kernel reports it, its processor — so a reading is tied to the host it was taken on.
#
# The boundary is this invocation: it builds the library's static artifact, compiles and links the standalone
# driver below, and reads its records. The driver fills and drains both rings without overflow through one
# `Std.Mutex` cell each, with the cell marked by a second thread first, at capacities 64, 256, 1024 and 4096.
# Each timed mutation performs the same three writes in both arms — read the cell, store the placeholder,
# store the computed value — so the transaction shape is fixed and the representation is the only difference.
# This is the ordinary no-overflow push-and-take path; the full-ring overflow is the SC5 contract's, not this
# probe's.
# Every reading starts from an empty cell, pushed exactly `cap` times and then taken exactly `cap` times. Push
# and take are timed as separate phases.
#
# **The readings are paired.** Each round reads both arms at every capacity, one immediately after the other,
# so a pair record holds the retained ring's and the owner ring's push and take for one `(capacity, round)`.
# The arm order alternates with the round's parity, so neither arm is always read first. The capacities are read
# in ascending order — 64, 256, 1024, 4096 — on every round; only the arm order alternates.
#
# **The predeclared statistic is the median of the round spreads.** Within one round, one arm and one phase,
# the four capacities give four ns-per-operation terms and that round's spread is their largest over their
# smallest; the decision statistic for that arm and phase is the median of the three round spreads. Every
# decision input compares capacities inside a single round, against the host state that round saw, and no
# ratio divides a single raw reading. The paired owner/legacy rows — one per (round, capacity, phase), both
# arms' ns/op taken from the same pair reading and divided owner over legacy — are diagnostics only and never
# enter the decision.
#
# The predeclared rule, fixed before the measurement, applies to the push and the take phase alike:
#   * the retained Array ring's median round spread must reach at least 5x in both phases; if either phase
#     does not, the detector is blind and the run is a setup failure rather than a pass;
#   * the owner ring's median round spread must stay below 2x in both phases.
# Every spread record states its unit as a multiplier and names the ns-per-operation terms it divides, so
# each number on the row is bound to its numerator, denominator and capacities rather than to a rule label.
# Finite readings can falsify scaling; they cannot prove asymptotic independence. The claim is limited to the
# measured workload and range, and the owner ring's reversal is amortised, not a worst-case bound.
#
# Exit 2 is a setup failure (the build, a failed or malformed run-context field, or the control arm not
# exercising the detector). Exit 1 is a sweep that does not meet the rule. Exit 0 is a sweep that does.
#
# Usage, from the repository root:
#   nix develop -c bash tests/ring-capacity.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-300}"
build_watchdog_seconds="${LEANIN_BUILD_WATCHDOG:-1800}"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

bounded() { timeout "$watchdog_seconds" "$@"; }
bounded_build() { timeout "$build_watchdog_seconds" "$@"; }

# The driver links the library's own objects, so the static artifact and the socket shim are build inputs of
# this fixture. The shim is an extern library of the Lakefile, not of the dev shell, so it is built here.
bounded_build lake build LeanIn:static netuv >"$tmp/library-build.log" 2>&1 ||
  setup_error "the library's static artifact did not build" "$(tail -n 20 "$tmp/library-build.log")"

# The driver is compiled and linked rather than interpreted, following the native fixtures' pattern.
cat >"$tmp/RingCapacity.lean" <<'LEAN'
import LeanIn

/-! A capacity sweep for the owner ring, driven in one process.

The retained `LeanIn.Ring` and the new `LeanIn.OwnerRing` see the same fill-and-drain mix through equivalent
`Std.Mutex` cells, each already marked by a second thread. Every reading is a fresh cell: exactly `cap` pushes
from empty, then exactly `cap` takes, with the fill and the drain timed separately and reported in ns/op.
Each timed mutation reads the cell, writes the placeholder and writes the computed value, in both arms, so
the transaction shape is fixed and the representation is the only variable. The sweep is the ordinary
no-overflow path; the full-ring overflow is the SC5 contract's, not this probe's. Both arms are read at
every capacity in the same round, one immediately after the other, and the round's parity swaps the arm
order, so the two arms share each round's host state. The capacities are read in ascending order on every
round; only the arm order alternates. A round spread is that round's largest ns/op over its smallest across
the four capacities for one arm and phase; the decision statistic is the median of the three round spreads.
The paired owner/legacy ratio taken within one pair reading is a diagnostic, not a decision input. The
reversal a drain pays is amortised over its takes, which is the claim this probe measures; one reversing take
alone is linear, not a worst-case bound. -/

open LeanIn

abbrev It := LeanIn.Task.Item

def item : It := LeanIn.Task.Item.ofAction (pure ())

/-- The capacities the sweep compares, smallest first. -/
def caps : List Nat := [64, 256, 1024, 4096]

/-- Three paired readings per arm and capacity; the decision statistic is the median of the three round
spreads. -/
def rounds : Nat := 3

/-- The revision whose unchanged `LeanIn.Ring` is the comparison baseline. -/
def baseline : String := "71bc2fd36d5f45c8d635957464074ea5f172324a"

def limitOld : Float := 5.0
def limitOwner : Float := 2.0

/-- Mark the cell's contents: another thread reaches the value, as a running carrier does. -/
def share (touch : IO Unit) : IO Unit := do
  let task ← IO.asTask touch _root_.Task.Priority.dedicated
  let _ ← IO.wait task

/-- One reading: the fill's nanoseconds and the drain's, timed apart. -/
structure PhaseNs where
  pushNs : Nat
  takeNs : Nat

/-- ns per operation within one phase: each phase performs `cap` operations. -/
def nsPerOp (ns : Nat) (cap : Nat) : Float :=
  ns.toFloat / cap.toFloat

/-- Fill and take the retained Array-backed ring through one shared mutex cell. The cell starts empty, the
fill stops exactly at the capacity, and the two phases are timed apart. -/
def benchRing (cap : Nat) : IO PhaseNs := do
  let cell ← Std.Mutex.new (emptyRing It cap)
  let placeholder : Ring It cap := emptyRing It cap
  share (cell.atomically (pure ()))
  let p0 ← IO.monoNanosNow
  for _ in [0:cap] do
    cell.atomically do
      let r ← get
      set placeholder
      set (r.push item)
  let p1 ← IO.monoNanosNow
  for _ in [0:cap] do
    cell.atomically do
      let r ← get
      set placeholder
      set r.pop.2
  let t1 ← IO.monoNanosNow
  return { pushNs := p1 - p0, takeNs := t1 - p1 }

/-- The same occupancy and action mix against the owner ring, with the phases timed apart. -/
def benchOwnerRing (cap : Nat) : IO PhaseNs := do
  let cell ← Std.Mutex.new (OwnerRing.empty It cap)
  let placeholder : OwnerRing It cap := OwnerRing.empty It cap
  share (cell.atomically (pure ()))
  let p0 ← IO.monoNanosNow
  for _ in [0:cap] do
    cell.atomically do
      let r ← get
      set placeholder
      set (r.push item)
  let p1 ← IO.monoNanosNow
  for _ in [0:cap] do
    cell.atomically do
      let r ← get
      set placeholder
      set r.pop.2
  let t1 ← IO.monoNanosNow
  return { pushNs := p1 - p0, takeNs := t1 - p1 }

/-- **One matched pair**: both arms read in one round at one capacity, in that round's arm order. -/
structure RoundPair where
  round : Nat
  cap : Nat
  oldPush : Nat
  oldTake : Nat
  ownerPush : Nat
  ownerTake : Nat
deriving Inhabited

/-- The widest and narrowest ns-per-operation among one round's capacities, with the capacities at which
they occurred. Every round records one pair per capacity, so the set is nonempty. -/
def extremes (ps : Array RoundPair) (f : RoundPair → Float) : (Nat × Float) × (Nat × Float) :=
  let init : Nat × Float := ((ps[0]!).cap, f (ps[0]!))
  let step : ((Nat × Float) × (Nat × Float)) → RoundPair → (Nat × Float) × (Nat × Float) :=
    fun acc q =>
      let v := f q
      let hi : Nat × Float := acc.1
      let lo : Nat × Float := acc.2
      ((if v > hi.2 then (q.cap, v) else hi), (if v < lo.2 then (q.cap, v) else lo))
  ps.toList.foldl step (init, init)

/-- Insert one spread into an ascending list. -/
def insertAscFloat (x : Float) : List Float → List Float
  | [] => [x]
  | y :: ys => if x < y then x :: y :: ys else y :: insertAscFloat x ys

/-- The predeclared decision statistic: the median of the round spreads. -/
def medianFloat (readings : Array Float) : Float :=
  let sorted :=
    (readings.toList.foldl (fun (acc : List Float) x => insertAscFloat x acc) ([] : List Float)).toArray
  sorted[sorted.size / 2]!

def main (_args : List String) : IO UInt32 := do
  IO.println s!"ringCapacity|baseline_commit={baseline}|legacy=LeanIn.Ring|candidate=LeanIn.OwnerRing"
  IO.println "ringCapacity|arms=both from the candidate binary; the legacy LeanIn.Ring is unchanged from the baseline revision"
  IO.println s!"ringCapacity|workload=push=cap,take=cap,no_overflow=true|scope=ordinary push and take below capacity; the full-ring overflow is the SC5 contract|phases=push,take timed separately|transactionShape=read+placeholderWrite+computedWrite in both arms|capacities={String.intercalate "," (caps.map toString)}|rounds={rounds}"
  let mut pairs : Array RoundPair := #[]
  for round in [0:rounds] do
    let oldFirst := round % 2 == 0
    let armOrder := if oldFirst then "oldFirst" else "ownerFirst"
    for cap in caps do
      let (old, owner) ←
        if oldFirst then do
          let old ← benchRing cap
          let owner ← benchOwnerRing cap
          pure (old, owner)
        else do
          let owner ← benchOwnerRing cap
          let old ← benchRing cap
          pure (old, owner)
      pairs := pairs.push
        { round := round, cap := cap, oldPush := old.pushNs, oldTake := old.takeNs,
          ownerPush := owner.pushNs, ownerTake := owner.takeNs }
      let oldPushOp := nsPerOp old.pushNs cap
      let oldTakeOp := nsPerOp old.takeNs cap
      let ownerPushOp := nsPerOp owner.pushNs cap
      let ownerTakeOp := nsPerOp owner.takeNs cap
      IO.println s!"ringCapacity|pair|round={round}|capacity={cap}|armOrder={armOrder}|oldPushNs={old.pushNs}|oldTakeNs={old.takeNs}|ownerPushNs={owner.pushNs}|ownerTakeNs={owner.takeNs}"
      IO.println s!"ringCapacity|pairRatio|round={round}|capacity={cap}|phase=push|numeratorArm=owner|numeratorNsPerOp={ownerPushOp}|denominatorArm=old|denominatorNsPerOp={oldPushOp}|ratio={ownerPushOp / oldPushOp}|unit=multiplier|decision=no|basis=ownerNsPerOpOverLegacyNsPerOpWithinTheSameRoundAndCapacity"
      IO.println s!"ringCapacity|pairRatio|round={round}|capacity={cap}|phase=take|numeratorArm=owner|numeratorNsPerOp={ownerTakeOp}|denominatorArm=old|denominatorNsPerOp={oldTakeOp}|ratio={ownerTakeOp / oldTakeOp}|unit=multiplier|decision=no|basis=ownerNsPerOpOverLegacyNsPerOpWithinTheSameRoundAndCapacity"
  let mut oldPushRoundSpreads : Array Float := #[]
  let mut oldTakeRoundSpreads : Array Float := #[]
  let mut ownerPushRoundSpreads : Array Float := #[]
  let mut ownerTakeRoundSpreads : Array Float := #[]
  for round in [0:rounds] do
    let ps := pairs.filter (fun q => q.round == round)
    let (oldPushHi, oldPushLo) := extremes ps (fun q => nsPerOp q.oldPush q.cap)
    let (oldTakeHi, oldTakeLo) := extremes ps (fun q => nsPerOp q.oldTake q.cap)
    let (ownerPushHi, ownerPushLo) := extremes ps (fun q => nsPerOp q.ownerPush q.cap)
    let (ownerTakeHi, ownerTakeLo) := extremes ps (fun q => nsPerOp q.ownerTake q.cap)
    let oldPushRoundSpread := oldPushHi.2 / oldPushLo.2
    let oldTakeRoundSpread := oldTakeHi.2 / oldTakeLo.2
    let ownerPushRoundSpread := ownerPushHi.2 / ownerPushLo.2
    let ownerTakeRoundSpread := ownerTakeHi.2 / ownerTakeLo.2
    IO.println s!"ringCapacity|roundSpread|arm=old|phase=push|round={round}|numeratorNsPerOp={oldPushHi.2}|numeratorCapacity={oldPushHi.1}|denominatorNsPerOp={oldPushLo.2}|denominatorCapacity={oldPushLo.1}|spread={oldPushRoundSpread}|unit=multiplier|basis=thisRoundLargestNsPerOpOverThisRoundSmallestNsPerOpAcrossCapacities"
    IO.println s!"ringCapacity|roundSpread|arm=old|phase=take|round={round}|numeratorNsPerOp={oldTakeHi.2}|numeratorCapacity={oldTakeHi.1}|denominatorNsPerOp={oldTakeLo.2}|denominatorCapacity={oldTakeLo.1}|spread={oldTakeRoundSpread}|unit=multiplier|basis=thisRoundLargestNsPerOpOverThisRoundSmallestNsPerOpAcrossCapacities"
    IO.println s!"ringCapacity|roundSpread|arm=owner|phase=push|round={round}|numeratorNsPerOp={ownerPushHi.2}|numeratorCapacity={ownerPushHi.1}|denominatorNsPerOp={ownerPushLo.2}|denominatorCapacity={ownerPushLo.1}|spread={ownerPushRoundSpread}|unit=multiplier|basis=thisRoundLargestNsPerOpOverThisRoundSmallestNsPerOpAcrossCapacities"
    IO.println s!"ringCapacity|roundSpread|arm=owner|phase=take|round={round}|numeratorNsPerOp={ownerTakeHi.2}|numeratorCapacity={ownerTakeHi.1}|denominatorNsPerOp={ownerTakeLo.2}|denominatorCapacity={ownerTakeLo.1}|spread={ownerTakeRoundSpread}|unit=multiplier|basis=thisRoundLargestNsPerOpOverThisRoundSmallestNsPerOpAcrossCapacities"
    oldPushRoundSpreads := oldPushRoundSpreads.push oldPushRoundSpread
    oldTakeRoundSpreads := oldTakeRoundSpreads.push oldTakeRoundSpread
    ownerPushRoundSpreads := ownerPushRoundSpreads.push ownerPushRoundSpread
    ownerTakeRoundSpreads := ownerTakeRoundSpreads.push ownerTakeRoundSpread
  let oldPushSpread := medianFloat oldPushRoundSpreads
  let oldTakeSpread := medianFloat oldTakeRoundSpreads
  let ownerPushSpread := medianFloat ownerPushRoundSpreads
  let ownerTakeSpread := medianFloat ownerTakeRoundSpreads
  IO.println s!"ringCapacity|spread|arm=old|phase=push|statistic=median|sampleCount={rounds}|roundSpreads={String.intercalate "," (oldPushRoundSpreads.toList.map toString)}|medianSpread={oldPushSpread}|unit=multiplier|decision=yes|basis=medianOfRoundMaxOverMinNsPerOpSpreadsPerArmPhase|capacities=64,256,1024,4096"
  IO.println s!"ringCapacity|spread|arm=old|phase=take|statistic=median|sampleCount={rounds}|roundSpreads={String.intercalate "," (oldTakeRoundSpreads.toList.map toString)}|medianSpread={oldTakeSpread}|unit=multiplier|decision=yes|basis=medianOfRoundMaxOverMinNsPerOpSpreadsPerArmPhase|capacities=64,256,1024,4096"
  IO.println s!"ringCapacity|spread|arm=owner|phase=push|statistic=median|sampleCount={rounds}|roundSpreads={String.intercalate "," (ownerPushRoundSpreads.toList.map toString)}|medianSpread={ownerPushSpread}|unit=multiplier|decision=yes|basis=medianOfRoundMaxOverMinNsPerOpSpreadsPerArmPhase|capacities=64,256,1024,4096"
  IO.println s!"ringCapacity|spread|arm=owner|phase=take|statistic=median|sampleCount={rounds}|roundSpreads={String.intercalate "," (ownerTakeRoundSpreads.toList.map toString)}|medianSpread={ownerTakeSpread}|unit=multiplier|decision=yes|basis=medianOfRoundMaxOverMinNsPerOpSpreadsPerArmPhase|capacities=64,256,1024,4096"
  let oldRaises := decide (oldPushSpread >= limitOld ∧ oldTakeSpread >= limitOld)
  let ownerFlat := decide (ownerPushSpread < limitOwner ∧ ownerTakeSpread < limitOwner)
  IO.println s!"ringCapacity|verdict|rule=medianOverRoundsOfRoundMaxOverMinNsPerOpAcrossCapacities|oldPushSpread={oldPushSpread}|oldTakeSpread={oldTakeSpread}|ownerPushSpread={ownerPushSpread}|ownerTakeSpread={ownerTakeSpread}|limitOld={limitOld}|limitOwner={limitOwner}|oldRaises={oldRaises}|ownerFlat={ownerFlat}|unit=multiplier|thresholdUnit=multiplier|sampleCount={rounds}|basis=eachArmPhaseDecisionIsTheMedianOfItsRoundSpreadsAcrossCapacities|capacities=64,256,1024,4096"
  if !oldRaises then
    IO.println "ringCapacity|note=the retained Array ring did not reach 5x in both phases on the median round spread: the detector is blind, so the run is inconclusive rather than a pass"
    return 2
  else if ownerFlat then
    return 0
  else
    IO.println "ringCapacity|note=the owner ring reached 2x in at least one phase on the median round spread: the capacity limit is not met, so the run is a reject"
    return 1
LEAN

bounded_build lake env lean --stdin -c "$tmp/RingCapacity.c" <"$tmp/RingCapacity.lean" \
  >"$tmp/driver-build.log" 2>&1 ||
  setup_error "the capacity driver did not compile" "$(tail -n 30 "$tmp/driver-build.log")"
[ -s "$tmp/RingCapacity.c" ] || setup_error "the capacity driver produced no C output"

bounded_build lake env leanc -o "$tmp/ring-capacity" "$tmp/RingCapacity.c" \
  -L .lake/build/lib -lleanin_LeanIn -lnetuv -luv >"$tmp/driver-link.log" 2>&1 ||
  setup_error "the capacity driver did not link" "$(tail -n 30 "$tmp/driver-link.log")"
[ -x "$tmp/ring-capacity" ] || setup_error "the capacity driver was not produced"

# The record's context. A dirty tree makes the run exploratory: the final sweep belongs to the clean commit.
# The tree, the candidate commit, the UTC timestamp, the host load and the host name are all read and validated
# before any record is printed; the processor is recorded as the kernel reports it and may be empty. A failed or
# malformed read of a validated field is a setup failure: a value that did not measure anything says nothing
# about the run, so it is never recorded as a clean tree, an unknown candidate, an empty stamp, an unknown load
# or an unnamed host, and the driver is not run.
tree_state="$(git status --porcelain)" ||
  setup_error "the working tree could not be inspected" \
    "git status --porcelain failed in $repo_root: the record cannot say whether the tree is clean"
candidate_commit="$(git rev-parse HEAD)" ||
  setup_error "the candidate commit could not be resolved" \
    "git rev-parse HEAD failed in $repo_root: the record cannot identify the revision this run belongs to"
if [ -n "$tree_state" ]; then
  tree=dirty
else
  tree=clean
fi
utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)" ||
  setup_error "the UTC timestamp could not be read" \
    "date -u +%Y-%m-%dT%H:%M:%SZ failed: utc is a required measurement field, so no record is emitted and the driver is not run"
[[ "$utc" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
  setup_error "the UTC timestamp is malformed" \
    "date -u printed '$utc', which is not YYYY-MM-DDTHH:MM:SSZ: utc is a required measurement field, so no record is emitted and the driver is not run"
load="$(cut -d' ' -f1-3 /proc/loadavg)" ||
  setup_error "the load average could not be read" \
    "cut -d' ' -f1-3 /proc/loadavg failed: load is a required measurement field, so no record is emitted and the driver is not run"
[[ "$load" =~ ^[0-9]+(\.[0-9]+)?[[:space:]][0-9]+(\.[0-9]+)?[[:space:]][0-9]+(\.[0-9]+)?$ ]] ||
  setup_error "the load average is malformed" \
    "/proc/loadavg gave '$load', which is not exactly three numeric fields: load is a required measurement field, so no record is emitted and the driver is not run"
host="$(uname -n)" ||
  setup_error "the host name could not be read" \
    "uname -n failed: host is a required measurement field, so no record is emitted and the driver is not run"
[ -n "$host" ] ||
  setup_error "the host name is empty" \
    "uname -n printed nothing: host is a required measurement field, so no record is emitted and the driver is not run"
# The processor is the CPU model the kernel names, or the machine's architecture where /proc/cpuinfo does not
# name one. An empty value is recorded as read: it identifies nothing, but it does not fail the run.
cpu="$(sed -n 's/^model name[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | head -n 1)"
if [ -z "$cpu" ]; then
  cpu="$(uname -m)"
fi

printf 'ringCapacity|command=%s\n' "nix develop -c bash tests/ring-capacity.sh"
printf 'ringCapacity|candidate_commit=%s|tree=%s|utc=%s|load=%s|host=%s|cpu=%s\n' \
  "$candidate_commit" "$tree" "$utc" "$load" "$host" "$cpu"
if [ "$tree" != clean ]; then
  printf 'ringCapacity|note=uncommitted tree: this run is exploratory, not final evidence; rerun on the clean committed tree\n'
fi

out="$(bounded "$tmp/ring-capacity" 2>&1)"
status=$?
printf '%s\n' "$out"

case "$status" in
  0) ;;
  1) printf 'ring-capacity: the predeclared rule was not met (see the verdict record)\n' >&2; exit 1 ;;
  2) printf 'ring-capacity: setup failure (the control arm did not exercise the detector)\n' >&2; exit 2 ;;
  *) printf 'ring-capacity: setup failure (driver status %s)\n' "$status" >&2; exit 2 ;;
esac

grep -q '^ringCapacity|verdict|' <<<"$out" ||
  setup_error "the driver produced no verdict record" "output: $(printf '%s' "$out" | head -c 400)"
echo "ring-capacity: ok"

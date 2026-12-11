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
# by the record's `candidate_commit` field.
#
# The boundary is this invocation: it builds the library's static artifact, compiles and links the standalone
# driver below, and reads its records. The driver fills and drains both rings without overflow through one
# `Std.Mutex` cell each, with the cell marked by a second thread first, at capacities 64, 256, 1024 and 4096.
# Every reading starts from an empty cell, pushed exactly `cap` times and then taken exactly `cap` times. Push
# and take are timed as separate phases, and three interleaved rounds per arm and capacity alternate the arm
# order. Within a phase the best (smallest) reading of its three rounds is kept; the push and the take bests
# are selected separately, so they need not come from the same round.
#
# The predeclared rule, fixed before the measurement, applies to the push and the take phase alike. For each
# arm and phase the four capacities give four ns-per-operation points, each point being that capacity's best
# elapsed time divided by the capacity; a raw elapsed time is never compared across capacities:
#   * the retained Array ring's largest/smallest ns per operation across the four points must rise at least
#     5x; if either phase does not, the detector is blind and the run is a setup failure rather than a pass;
#   * the owner ring's largest/smallest ns per operation across the four points must stay below 2x in both
#     phases.
# The per-capacity ratio-to-64 rows are diagnostics only; the decision uses the max/min spread. Every ratio
# record states its unit as a multiplier and names the ns-per-operation terms it divides, so each number on
# the row is bound to its numerator and denominator rather than to a rule label.
# Finite readings can falsify scaling; they cannot prove asymptotic independence. The claim is limited to the
# measured workload and range, and the owner ring's reversal is amortised, not a worst-case bound.
#
# Exit 2 is a setup failure (the build, the repository inspection, or the control arm not exercising the
# detector). Exit 1 is a sweep that does not meet the rule. Exit 0 is a sweep that does.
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
from empty, then exactly `cap` takes, with the fill and the drain timed separately and reported in ns/op. The
arm order alternates across the interleaved rounds, so both arms see the same host state in turn. Within a
phase the best of `rounds` readings is kept, and the push and take bests are selected separately: they need
not come from the same round, so a reported push and take never form a paired sample. The decision compares
each phase's per-operation times across capacities by largest/smallest. The reversal a drain pays is
amortised over its takes, which is the claim this probe measures; one reversing take alone is linear, not a
worst-case bound. -/

open LeanIn

abbrev It := LeanIn.Task.Item

def item : It := LeanIn.Task.Item.ofAction (pure ())

/-- The capacities the sweep compares, smallest first. -/
def caps : List Nat := [64, 256, 1024, 4096]

/-- Three readings per arm and capacity; each phase keeps its own best reading. -/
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

/-- The best (smallest) of one phase's round readings. -/
def best (readings : Array Nat) : Nat :=
  readings.foldl (fun acc x => if acc == 0 then x else min acc x) 0

/-- The largest of a nonempty array of per-operation times. -/
def largestOf (xs : Array Float) : Float :=
  xs.foldl (fun acc x => if x > acc then x else acc) xs[0]!

/-- The smallest of a nonempty array of per-operation times. -/
def smallestOf (xs : Array Float) : Float :=
  xs.foldl (fun acc x => if x < acc then x else acc) xs[0]!

def main (_args : List String) : IO UInt32 := do
  let capsArr := caps.toArray
  IO.println s!"ringCapacity|baseline_commit={baseline}|legacy=LeanIn.Ring|candidate=LeanIn.OwnerRing"
  IO.println "ringCapacity|arms=both from the candidate binary; the legacy LeanIn.Ring is unchanged from the baseline revision"
  IO.println s!"ringCapacity|workload=push=cap,take=cap,no_overflow=true|phases=push,take timed separately|capacities={String.intercalate "," (caps.map toString)}|rounds={rounds}"
  let mut oldPushBests : Array Nat := #[]
  let mut oldTakeBests : Array Nat := #[]
  let mut ownerPushBests : Array Nat := #[]
  let mut ownerTakeBests : Array Nat := #[]
  let mut oldPushPerOp : Array Float := #[]
  let mut oldTakePerOp : Array Float := #[]
  let mut ownerPushPerOp : Array Float := #[]
  let mut ownerTakePerOp : Array Float := #[]
  for cap in caps do
    let mut oldPushReadings : Array Nat := #[]
    let mut oldTakeReadings : Array Nat := #[]
    let mut ownerPushReadings : Array Nat := #[]
    let mut ownerTakeReadings : Array Nat := #[]
    for round in [0:rounds] do
      let (old, owner) ←
        if round % 2 == 0 then do
          let old ← benchRing cap
          let owner ← benchOwnerRing cap
          pure (old, owner)
        else do
          let owner ← benchOwnerRing cap
          let old ← benchRing cap
          pure (old, owner)
      oldPushReadings := oldPushReadings.push old.pushNs
      oldTakeReadings := oldTakeReadings.push old.takeNs
      ownerPushReadings := ownerPushReadings.push owner.pushNs
      ownerTakeReadings := ownerTakeReadings.push owner.takeNs
      IO.println s!"ringCapacity|arm=old|capacity={cap}|round={round}|pushNs={old.pushNs}|takeNs={old.takeNs}"
      IO.println s!"ringCapacity|arm=owner|capacity={cap}|round={round}|pushNs={owner.pushNs}|takeNs={owner.takeNs}"
    let oldPushBest := best oldPushReadings
    let oldTakeBest := best oldTakeReadings
    let ownerPushBest := best ownerPushReadings
    let ownerTakeBest := best ownerTakeReadings
    oldPushBests := oldPushBests.push oldPushBest
    oldTakeBests := oldTakeBests.push oldTakeBest
    ownerPushBests := ownerPushBests.push ownerPushBest
    ownerTakeBests := ownerTakeBests.push ownerTakeBest
    oldPushPerOp := oldPushPerOp.push (nsPerOp oldPushBest cap)
    oldTakePerOp := oldTakePerOp.push (nsPerOp oldTakeBest cap)
    ownerPushPerOp := ownerPushPerOp.push (nsPerOp ownerPushBest cap)
    ownerTakePerOp := ownerTakePerOp.push (nsPerOp ownerTakeBest cap)
    IO.println s!"ringCapacity|arm=old|capacity={cap}|phase=push|bestNs={oldPushBest}|nsPerOp={nsPerOp oldPushBest cap}"
    IO.println s!"ringCapacity|arm=old|capacity={cap}|phase=take|bestNs={oldTakeBest}|nsPerOp={nsPerOp oldTakeBest cap}"
    IO.println s!"ringCapacity|arm=owner|capacity={cap}|phase=push|bestNs={ownerPushBest}|nsPerOp={nsPerOp ownerPushBest cap}"
    IO.println s!"ringCapacity|arm=owner|capacity={cap}|phase=take|bestNs={ownerTakeBest}|nsPerOp={nsPerOp ownerTakeBest cap}"
  let oldPushBase := oldPushPerOp[0]!
  let oldTakeBase := oldTakePerOp[0]!
  let ownerPushBase := ownerPushPerOp[0]!
  let ownerTakeBase := ownerTakePerOp[0]!
  let mut idx := 0
  while idx < capsArr.size do
    let cap := capsArr[idx]!
    IO.println s!"ringCapacity|ratioTo64|arm=old|capacity={cap}|phase=push|ratio={oldPushPerOp[idx]! / oldPushBase}|unit=multiplier|numeratorNsPerOp={oldPushPerOp[idx]!}|numeratorCapacity={cap}|denominatorNsPerOp={oldPushBase}|denominatorCapacity=64|basis=thisCapacityNsPerOp/capacity64NsPerOp"
    IO.println s!"ringCapacity|ratioTo64|arm=old|capacity={cap}|phase=take|ratio={oldTakePerOp[idx]! / oldTakeBase}|unit=multiplier|numeratorNsPerOp={oldTakePerOp[idx]!}|numeratorCapacity={cap}|denominatorNsPerOp={oldTakeBase}|denominatorCapacity=64|basis=thisCapacityNsPerOp/capacity64NsPerOp"
    IO.println s!"ringCapacity|ratioTo64|arm=owner|capacity={cap}|phase=push|ratio={ownerPushPerOp[idx]! / ownerPushBase}|unit=multiplier|numeratorNsPerOp={ownerPushPerOp[idx]!}|numeratorCapacity={cap}|denominatorNsPerOp={ownerPushBase}|denominatorCapacity=64|basis=thisCapacityNsPerOp/capacity64NsPerOp"
    IO.println s!"ringCapacity|ratioTo64|arm=owner|capacity={cap}|phase=take|ratio={ownerTakePerOp[idx]! / ownerTakeBase}|unit=multiplier|numeratorNsPerOp={ownerTakePerOp[idx]!}|numeratorCapacity={cap}|denominatorNsPerOp={ownerTakeBase}|denominatorCapacity=64|basis=thisCapacityNsPerOp/capacity64NsPerOp"
    idx := idx + 1
  let oldPushMax := largestOf oldPushPerOp
  let oldPushMin := smallestOf oldPushPerOp
  let oldTakeMax := largestOf oldTakePerOp
  let oldTakeMin := smallestOf oldTakePerOp
  let ownerPushMax := largestOf ownerPushPerOp
  let ownerPushMin := smallestOf ownerPushPerOp
  let ownerTakeMax := largestOf ownerTakePerOp
  let ownerTakeMin := smallestOf ownerTakePerOp
  let oldPushSpread := oldPushMax / oldPushMin
  let oldTakeSpread := oldTakeMax / oldTakeMin
  let ownerPushSpread := ownerPushMax / ownerPushMin
  let ownerTakeSpread := ownerTakeMax / ownerTakeMin
  IO.println s!"ringCapacity|spread|arm=old|phase=push|maxNsPerOp={oldPushMax}|minNsPerOp={oldPushMin}|spread={oldPushSpread}|unit=multiplier|numeratorNsPerOp={oldPushMax}|denominatorNsPerOp={oldPushMin}|basis=largestNsPerOpOverSmallestNsPerOp|capacities=64,256,1024,4096"
  IO.println s!"ringCapacity|spread|arm=old|phase=take|maxNsPerOp={oldTakeMax}|minNsPerOp={oldTakeMin}|spread={oldTakeSpread}|unit=multiplier|numeratorNsPerOp={oldTakeMax}|denominatorNsPerOp={oldTakeMin}|basis=largestNsPerOpOverSmallestNsPerOp|capacities=64,256,1024,4096"
  IO.println s!"ringCapacity|spread|arm=owner|phase=push|maxNsPerOp={ownerPushMax}|minNsPerOp={ownerPushMin}|spread={ownerPushSpread}|unit=multiplier|numeratorNsPerOp={ownerPushMax}|denominatorNsPerOp={ownerPushMin}|basis=largestNsPerOpOverSmallestNsPerOp|capacities=64,256,1024,4096"
  IO.println s!"ringCapacity|spread|arm=owner|phase=take|maxNsPerOp={ownerTakeMax}|minNsPerOp={ownerTakeMin}|spread={ownerTakeSpread}|unit=multiplier|numeratorNsPerOp={ownerTakeMax}|denominatorNsPerOp={ownerTakeMin}|basis=largestNsPerOpOverSmallestNsPerOp|capacities=64,256,1024,4096"
  let oldRaises := decide (oldPushSpread >= limitOld ∧ oldTakeSpread >= limitOld)
  let ownerFlat := decide (ownerPushSpread < limitOwner ∧ ownerTakeSpread < limitOwner)
  IO.println s!"ringCapacity|verdict|rule=maxOverMinNsPerOpAcrossCapacities|oldPushSpread={oldPushSpread}|oldTakeSpread={oldTakeSpread}|ownerPushSpread={ownerPushSpread}|ownerTakeSpread={ownerTakeSpread}|limitOld={limitOld}|limitOwner={limitOwner}|oldRaises={oldRaises}|ownerFlat={ownerFlat}|unit=multiplier|thresholdUnit=multiplier|oldPushSpreadMaxNsPerOp={oldPushMax}|oldPushSpreadMinNsPerOp={oldPushMin}|oldTakeSpreadMaxNsPerOp={oldTakeMax}|oldTakeSpreadMinNsPerOp={oldTakeMin}|ownerPushSpreadMaxNsPerOp={ownerPushMax}|ownerPushSpreadMinNsPerOp={ownerPushMin}|ownerTakeSpreadMaxNsPerOp={ownerTakeMax}|ownerTakeSpreadMinNsPerOp={ownerTakeMin}|basis=eachSpreadIsLargestNsPerOpOverSmallestNsPerOpForItsArmAndPhase|capacities=64,256,1024,4096"
  if !oldRaises then
    IO.println "ringCapacity|note=the retained Array ring did not rise 5x in both phases: the detector is blind, so the run is inconclusive rather than a pass"
    return 2
  else if ownerFlat then
    return 0
  else
    IO.println "ringCapacity|note=the owner ring reached 2x in at least one phase: the capacity limit is not met, so the run is a reject"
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
# The tree, the candidate commit, the UTC timestamp and the host load are all read and validated before any
# record is printed. A failed or malformed read is a setup failure: a value that did not measure anything says
# nothing about the run, so it is never recorded as a clean tree, an unknown candidate, an empty stamp or an
# unknown load, and the driver is not run.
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

printf 'ringCapacity|command=%s\n' "nix develop -c bash tests/ring-capacity.sh"
printf 'ringCapacity|candidate_commit=%s|tree=%s|utc=%s|load=%s\n' "$candidate_commit" "$tree" "$utc" "$load"
if [ "$tree" != clean ]; then
  printf 'ringCapacity|note=uncommitted tree: this run is exploratory, not final evidence; rerun on the clean committed tree\n'
fi

out="$(bounded "$tmp/ring-capacity" 2>&1)"
status=$?
printf '%s\n' "$out"

case "$status" in
  0) ;;
  1) printf 'ring-capacity: the predeclared rule was not met (see the verdict record)\n' >&2; exit 1 ;;
  2) printf 'ring-capacity: setup failure: the control arm did not exercise the detector\n' >&2; exit 2 ;;
  *) printf 'ring-capacity: setup failure (driver status %s)\n' "$status" >&2; exit 2 ;;
esac

grep -q '^ringCapacity|verdict|' <<<"$out" ||
  setup_error "the driver produced no verdict record" "output: $(printf '%s' "$out" | head -c 400)"
echo "ring-capacity: ok"

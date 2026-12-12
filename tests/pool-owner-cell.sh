#!/usr/bin/env bash
# Paired mechanism measurement for the ordinary pool's owner submit/take cell.
# Also pins the public cell boundary: a client action that returns the raw reference must not typecheck,
# while a value transition and a read-only inspection do.
# Run as: nix develop -c bash tests/pool-owner-cell.sh
set -euo pipefail
cd "$(dirname "$0")/.."

root=$(pwd)
if ! lake build controls >/dev/null; then
  echo "pool-owner-cell: setup: controls build failed" >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$root/lean-toolchain" "$tmp/lean-toolchain"
cat >"$tmp/lakefile.lean" <<'LAKE'
import Lake
open System Lake DSL

package poolOwnerCell where
  version := v!"0.1.0"

require leanin from "@ROOT@"

lean_exe poolOwnerCell where
  root := `PoolOwnerCell
  moreLinkArgs := #["-L", "@ROOT@/.lake/build/lib", "-lnetuv", "-luv"]
LAKE
sed "s|@ROOT@|$root|g" "$tmp/lakefile.lean" >"$tmp/lakefile.tmp"
mv "$tmp/lakefile.tmp" "$tmp/lakefile.lean"
cat >"$tmp/PoolOwnerCell.lean" <<'LEAN'
import LeanIn.Sched.Executor
import LeanIn.Sched.Pool
import Std.Sync.Mutex

open LeanIn.Sched

def benchPool : Pool Nat 256 := emptyPool Nat 256

def mutexSubmit (cell : Std.Mutex (Pool Nat 256)) (x : Nat) : BaseIO (List Nat) :=
  cell.atomically do
    let p ← get
    let r := p.submit x
    set r.2
    pure r.1

def ownerSubmit (cell : OwnerCell (Pool Nat 256)) (x : Nat) : BaseIO (List Nat) := do
  cell.lockOwner
  let p ← cell.getOwner
  let r := p.submit x
  cell.setOwner r.2
  cell.unlockOwner
  pure r.1

def mutexTake (cell : Std.Mutex (Pool Nat 256)) : BaseIO (TakeReport Nat 256) :=
  cell.atomically do
    let p ← get
    let rep := p.takeReport
    set rep.pool
    pure rep

def ownerTake (cell : OwnerCell (Pool Nat 256)) : BaseIO (TakeReport Nat 256) := do
  cell.lockOwner
  let p ← cell.getOwner
  let rep := p.takeReport
  cell.setOwner rep.pool
  cell.unlockOwner
  pure rep

def runMutexCycles (cell : Std.Mutex (Pool Nat 256)) (rounds : Nat) : IO Unit := do
  for x in List.range rounds do
    let overflow ← mutexSubmit cell x
    if !overflow.isEmpty then throw (IO.userError "unexpected mutex-path overflow")
    let rep ← mutexTake cell
    if rep.item != some x || !rep.flushed.isEmpty then
      throw (IO.userError "unexpected mutex-path take")

def runOwnerCycles (cell : OwnerCell (Pool Nat 256)) (rounds : Nat) : IO Unit := do
  for x in List.range rounds do
    let overflow ← ownerSubmit cell x
    if !overflow.isEmpty then throw (IO.userError "unexpected owner-path overflow")
    let rep ← ownerTake cell
    if rep.item != some x || !rep.flushed.isEmpty then
      throw (IO.userError "unexpected owner-path take")

def timedMutex (cell : Std.Mutex (Pool Nat 256)) (rounds : Nat) : IO Nat := do
  let start ← IO.monoNanosNow
  runMutexCycles cell rounds
  let stop ← IO.monoNanosNow
  return stop - start

def timedOwner (cell : OwnerCell (Pool Nat 256)) (rounds : Nat) : IO Nat := do
  let start ← IO.monoNanosNow
  runOwnerCycles cell rounds
  let stop ← IO.monoNanosNow
  return stop - start

def ownerThiefReceipt (marker : Nat) : IO Bool := do
  let e ← Executor.new Nat 256 2
  Executor.submitLocalRaw e 0 marker
  let first ← Executor.stealInto e 1 0
  let repeated ← Executor.stealInto e 1 0
  let ownerTake ← Executor.takeFor e 0
  let snapshot ← Executor.snapshot e
  return first == some marker && repeated == none && ownerTake == none &&
    snapshot.held == 0 && snapshot.taken == 1

def main : IO Unit := do
  -- The same detector first sees a known successful receipt, then checks the target receipt.
  unless (← ownerThiefReceipt 701) do
    throw (IO.userError "positive control did not recognize an exact-once thief receipt")
  unless (← ownerThiefReceipt 702) do
    throw (IO.userError "owner-submit/thief receipt was lost, duplicated, or left in the pool")
  IO.println "owner-thief|positive_control=pass|exact_once=pass|held_after=0"
  let pairs := 9
  let rounds := 120000
  for pair in List.range pairs do
    let mutexCell ← Std.Mutex.new benchPool
    let ownerCell ← OwnerCell.new benchPool
    runMutexCycles mutexCell 4000
    runOwnerCycles ownerCell 4000
    let (mutexNs, ownerNs, order) ← if pair % 2 == 0 then do
      let m ← timedMutex mutexCell rounds
      let o ← timedOwner ownerCell rounds
      pure (m, o, "mutex-owner")
    else do
      let o ← timedOwner ownerCell rounds
      let m ← timedMutex mutexCell rounds
      pure (m, o, "owner-mutex")
    IO.println s!"pair={pair}|order={order}|mutex_ns={mutexNs}|owner_ns={ownerNs}"
LEAN

cat >"$tmp/OwnerCellBoundary.lean" <<'LEAN'
import LeanIn.Sched.Executor
import Std.Sync.Mutex

open LeanIn.Sched

/-- Positive control: `fun ref => pure ref` really is a reference-returning action, and
`Std.Mutex.atomically` hands its callback the raw reference, so it compiles. -/
def controlCapture (cell : Std.Mutex Nat) : BaseIO (IO.Ref Nat) :=
  cell.atomically (m := BaseIO) (fun (ref : IO.Ref Nat) => pure ref)

#check controlCapture

/- The public cell must not hand a client the raw reference: the identical action above has to be
rejected here. -/
#check_failure
  (fun (cell : OwnerCell Nat) =>
    OwnerCell.atomically (m := BaseIO) cell (fun (ref : IO.Ref Nat) => pure ref))
LEAN

cat >"$tmp/OwnerCellValueClient.lean" <<'LEAN'
import LeanIn.Sched.Executor

open LeanIn.Sched

/- Clients that work with state values are supported: a value transition and a read-only inspection. -/
#check (fun (cell : OwnerCell Nat) =>
  OwnerCell.atomically (m := BaseIO) cell (fun (state : Nat) => pure (state, state + 1)))
#check (fun (cell : OwnerCell Nat) =>
  OwnerCell.inspect (m := BaseIO) cell (fun (state : Nat) => pure (state + 1)))
LEAN

cd "$tmp"
if ! lake env lean OwnerCellBoundary.lean >"$tmp/boundary.log" 2>&1; then
  cat "$tmp/boundary.log" >&2
  if grep -q 'controlCapture (cell : Std.Mutex Nat) : BaseIO (IO.Ref Nat)' "$tmp/boundary.log" &&
      grep -q 'unexpected success' "$tmp/boundary.log"; then
    echo "pool-owner-cell: boundary: OwnerCell.atomically accepted a raw IO.Ref capture" >&2
    exit 1
  fi
  echo "pool-owner-cell: setup: boundary client did not elaborate" >&2
  exit 2
fi
if ! lake env lean OwnerCellValueClient.lean >"$tmp/value-client.log" 2>&1; then
  cat "$tmp/value-client.log" >&2
  echo "pool-owner-cell: boundary: value transition or read-only inspect was rejected" >&2
  exit 1
fi
if ! lake build poolOwnerCell; then
  echo "pool-owner-cell: setup: temporary native harness build failed" >&2
  exit 2
fi
load_start=$(awk '{print $1 "," $2 "," $3}' /proc/loadavg)
if ! "$tmp/.lake/build/bin/poolOwnerCell" >"$tmp/results"; then
  cat "$tmp/results" >&2
  echo "pool-owner-cell: owner receipt or benchmark failed" >&2
  exit 1
fi
load_end=$(awk '{print $1 "," $2 "," $3}' /proc/loadavg)
cd "$root"

pairs=9
pair_count=$(grep -c '^pair=' "$tmp/results" || true)
if [[ "$pair_count" -ne "$pairs" ]]; then
  cat "$tmp/results" >&2
  echo "pool-owner-cell: setup: expected $pairs paired measurements, got $pair_count" >&2
  exit 2
fi
commit=$(git rev-parse HEAD)
worktree_state=clean
if [[ -n "$(git status --porcelain --untracked-files=all)" ]]; then
  worktree_state=dirty
fi
date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
command='nix develop -c bash tests/pool-owner-cell.sh'
workload='pairs=9;cycles_per_arm=120000;warmup_cycles=4000;ring_cap=256;submit+take;no-overflow/no-flush'
printf 'measurement|commit=%s|worktree=%s|date_utc=%s|command=%s|workload=%s|host_load_start=%s|host_load_end=%s\n' \
  "$commit" "$worktree_state" "$date_utc" "$command" "$workload" "$load_start" "$load_end"
cat "$tmp/results"
mutex_median=$(awk -F'[|=]' '/^pair=/ {print $6}' "$tmp/results" | sort -n | sed -n '5p')
owner_median=$(awk -F'[|=]' '/^pair=/ {print $8}' "$tmp/results" | sort -n | sed -n '5p')
paired_ratio=$(awk -F'[|=]' '/^pair=/ { if ($8 > 0) printf "%.6f\n", $6 / $8 }' "$tmp/results" | sort -n | sed -n '5p')
paired_gain=$(awk -F'[|=]' '/^pair=/ { if ($6 > 0) printf "%.3f\n", (1 - $8 / $6) * 100 }' "$tmp/results" | sort -n | sed -n '5p')
printf 'paired_summary|pairs=%s|mutex_median_ns=%s|owner_median_ns=%s|median_mutex_to_owner_ratio=%s|median_gain_percent=%s\n' \
  "$pairs" "$mutex_median" "$owner_median" "$paired_ratio" "$paired_gain"
printf 'pool-owner-cell: ok (mechanism attribution; no-overflow/no-flush workload)\n'

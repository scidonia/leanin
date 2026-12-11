#!/usr/bin/env bash
# Std.Async driver acceptance fixture. See tests/std-async-contract.md.
#
# Two temporary modules are written under .lake/: a driver-only consumer whose only import is
# `LeanIn.Async.StdAsync` and which drives a hand-written `MachineEntry` through
# `LeanIn.Async.StdAsync.drive`, and a generated-machine source whose one `async def` awaits a
# `LeanIn.Async.Op.read` and then `LeanIn.Async.Machine.awaitOp ()` on a task-backed
# `Std.Async.Async Nat`. The machine's returned structure is compared field by field.
#
# Exit 2 is a setup failure: the library did not build, a module did not compile, the driver-only
# consumer did not complete, the machine delivered no structure, or an invocation timed out. Exit 1 is
# the machine's own parsed-field assertion. Nothing here reaches a network service or a live clock.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'std-async-contract: setup failure — cannot enter %s\n' "$repo_root" >&2
  exit 2
}

scenario="${1:-}"
case "$scenario" in
  STD1) ;;
  '')
    printf 'std-async-contract: setup failure — missing scenario selector; select STD1\n' >&2
    exit 2
    ;;
  *)
    printf 'std-async-contract: setup failure — unknown scenario selector [%s]; select STD1\n' "$scenario" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'std-async-contract: setup failure — %s\n' "$1" >&2
  shift
  local line
  for line in "$@"; do
    printf '%s\n' "$line" | sed 's/^/  /' >&2
  done
  exit 2
}

if ! lake build LeanIn.Async.StdAsync LeanIn.Async >/dev/null 2>&1; then
  setup_error "LeanIn.Async.StdAsync LeanIn.Async did not build"
fi

tmp="$(mktemp -d "$repo_root/.lake/std-async-contract.XXXXXX")" ||
  setup_error "cannot create a scratch directory under .lake"
trap 'rm -rf "$tmp"' EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the interpreted consumer and machine runs.
a4_loader_so="$tmp/lp-atomic.so"
a4_atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
a4_netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$a4_atomic_obj" ] ||
  setup_error "missing interpreter object: $a4_atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
[ -f "$a4_netuv_lib" ] ||
  setup_error "missing socket shim archive: $a4_netuv_lib" "run: lake build netuv"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$a4_atomic_obj" "$a4_netuv_lib" -luv \
    >"$tmp/a4-loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/a4-loader.log")"
fi

readonly WATCHDOG="${STD1_WATCHDOG:-120}"

# --- The driver-only consumer: one import, one hand-written MachineEntry, one drive -------------------
cat >"$tmp/consumer.lean" <<'LEAN'
import LeanIn.Async.StdAsync

/-!
# A driver-only consumer of the stock backend

This module's only import is `LeanIn.Async.StdAsync`. It names the neutral `MachineEntry` and the public
`drive`, and drives a hand-written entry whose only effect is one `LeanIn.Async.Op.read` submitted through
the interface the driver supplies. Nothing here imports `LeanIn.Async`, so the driver boundary does not
lean on the declaration/compiler module.
-/

namespace Std1Consumer

open LeanIn.Async

/-- A hand-written neutral entry — `Op.Interface → Completion Nat → IO Unit` — whose one read decides
the completion. -/
def entry : MachineEntry Nat := fun c done =>
  LeanIn.Async.Op.read c (5 : Std.Time.Millisecond.Offset) (4 : UInt64) (fun
    | some (.ok (some bytes)) => done.done bytes.size
    | _ => done.fail (IO.userError "std1 consumer: the read did not deliver bytes"))

/-- The four operations as stock computations; the entry submits only `read`. -/
def ops : LeanIn.Async.StdAsync.Ops where
  read := fun _ _ => pure (some (.ok (some "op".toUTF8)))
  send := fun _ => pure ()
  sendAll := fun _ => pure ()
  close := pure ()

end Std1Consumer

open Std1Consumer

/-- Drive the entry and report the completion. -/
def main : IO UInt32 := do
  try
    let n ← Std.Async.Async.block (LeanIn.Async.StdAsync.drive ops entry)
    if n == 2 then
      IO.println "STD1 driver-only: MachineEntry read op bytes through drive"
      return 0
    else
      IO.eprintln s!"STD1 driver-only: FAIL: the entry completed with {n}, expected 2"
      return 1
  catch e =>
    IO.eprintln s!"STD1 driver-only: FAIL: drive reported {IO.Error.toString e}"
    return 1
LEAN

consumer_status=0
consumer_out="$(timeout "$WATCHDOG" lake env lean --load-dynlib="$a4_loader_so" --run "$tmp/consumer.lean" 2>&1)" || consumer_status=$?
if [ "$consumer_status" -eq 124 ]; then
  setup_error "the driver-only consumer did not finish within ${WATCHDOG}s" "$consumer_out"
fi
if [ "$consumer_status" -ne 0 ]; then
  setup_error "the driver-only consumer did not compile and run" "$consumer_out"
fi
if ! grep -qF 'STD1 driver-only: MachineEntry read op bytes through drive' <<<"$consumer_out"; then
  setup_error "the driver-only consumer ran without reporting its MachineEntry result" "$consumer_out"
fi

# --- STD1: the generated machine through the public driver -------------------------------------------
cat >"$tmp/machine.lean" <<'LEAN'
import LeanIn.Async
import LeanIn.Async.Machine
import LeanIn.Async.StdAsync

/-!
# The generated machine and its stock driver

One `async def` awaits a `LeanIn.Async.Op.read` and then a pending stock computation through
`LeanIn.Async.Machine.awaitOp ()`. The pending computation is a task-backed `Std.Async.Async Nat`: it
resolves `awaitStarted` and then awaits `release` through `Std.Async.MonadAwait.await`, so the neutral
route's stock instance delivers a genuinely pending computation rather than a pure value.
-/

namespace Std1Machine

open LeanIn.Async

/-- The machine's result. The two operations' results are separate named fields, so a swapped or
missing field cannot pass as the other. -/
structure Observation where
  read : LeanIn.Async.Op.ReadResult
  awaited : Except IO.Error Nat

/-- The pending computation: signal that the await has begun, then wait for the release value. -/
def pending (awaitStarted : IO.Promise Unit) (release : IO.Promise Nat) : Std.Async.Async Nat := do
  IO.Promise.resolve () awaitStarted
  Std.Async.MonadAwait.await release

/-- The downstream machine: one interface read, then the neutral awaiting form. -/
async def probe (c : LeanIn.Async.Op.Interface) (pending : Std.Async.Async Nat) : Observation := do
  let read : LeanIn.Async.Op.ReadResult :=
    await (LeanIn.Async.Op.read c (5 : Std.Time.Millisecond.Offset) (4 : UInt64))
  let awaited : Except IO.Error Nat := await (LeanIn.Async.Machine.awaitOp () pending)
  return { read := read, awaited := awaited }

/-- The fake's operations: `read` releases `readDone` and answers the fixed bytes `op`; the others are
pure successes the machine never submits. -/
def ops (readDone : IO.Promise Unit) : LeanIn.Async.StdAsync.Ops where
  read := fun _ _ => do
    IO.Promise.resolve () readDone
    pure (some (.ok (some "op".toUTF8)))
  send := fun _ => pure ()
  sendAll := fun _ => pure ()
  close := pure ()

/-- The machine's public entry with its own parameter applied. -/
def entry (pending : Std.Async.Async Nat) : LeanIn.Async.MachineEntry Observation :=
  fun c done => probe.run c pending done

/-- Release `readDone`, then wait for the machine to start the await, then release 37. -/
def resolver (readDone awaitStarted : IO.Promise Unit) (release : IO.Promise Nat) : IO Unit := do
  let _ ← IO.wait (IO.Promise.result? readDone)
  let _ ← IO.wait (IO.Promise.result? awaitStarted)
  IO.Promise.resolve 37 release

/-- Resolve every gate and join the resolver, on both the completed and the failed path. -/
def releaseGates (readDone awaitStarted : IO.Promise Unit) (release : IO.Promise Nat)
    (resolverTask : _root_.Task (Except IO.Error Unit)) : IO Unit := do
  IO.Promise.resolve () readDone
  IO.Promise.resolve () awaitStarted
  IO.Promise.resolve 37 release
  let _ ← IO.wait resolverTask
  pure ()

end Std1Machine

open Std1Machine

/-- Describe an observation for the failure text, without asserting on a rendering. -/
def describe (o : Observation) : String :=
  let readText :=
    match o.read with
    | some (.ok (some bytes)) => s!"ok {bytes.size} bytes"
    | some (.ok none) => "end-of-stream"
    | some (.error e) => s!"error {IO.Error.toString e}"
    | none => "stall"
  let awaitText :=
    match o.awaited with
    | .ok n => s!"ok {n}"
    | .error e => s!"error {IO.Error.toString e}"
  s!"read={readText} awaited={awaitText}"

/-- Run the machine through the public driver; a driver that delivers no structure is reported. -/
def runMachine (ops : LeanIn.Async.StdAsync.Ops) (entry : LeanIn.Async.MachineEntry Observation) :
    IO (Option Observation) := do
  try
    let o ← Std.Async.Async.block (LeanIn.Async.StdAsync.drive ops entry)
    return some o
  catch e =>
    IO.eprintln s!"STD1: the driver did not deliver a machine result: {IO.Error.toString e}"
    return none

def main : IO UInt32 := do
  let readDone ← IO.Promise.new (α := Unit)
  let awaitStarted ← IO.Promise.new (α := Unit)
  let release ← IO.Promise.new (α := Nat)
  let resolverTask ← IO.asTask (resolver readDone awaitStarted release) _root_.Task.Priority.dedicated
  let outcome ←
    try
      runMachine (ops readDone) (entry (pending awaitStarted release))
    finally
      releaseGates readDone awaitStarted release resolverTask
  match outcome with
  | none => return 1
  | some o =>
    match o.read, o.awaited with
    | some (.ok (some bytes)), .ok 37 =>
      if bytes == "op".toUTF8 then
        IO.println "STD1: awaited .ok 37 from pending and read op bytes from Op.read"
        return 0
      else
        IO.eprintln s!"STD1: FAIL: {describe o}; expected read to be the bytes `op` and awaited to be .ok 37"
        return 1
    | _, _ =>
      IO.eprintln s!"STD1: FAIL: {describe o}; expected read to be the bytes `op` and awaited to be .ok 37"
      return 1
LEAN

machine_status=0
machine_out="$(timeout "$WATCHDOG" lake env lean --load-dynlib="$a4_loader_so" --run "$tmp/machine.lean" 2>&1)" || machine_status=$?
if [ "$machine_status" -eq 124 ]; then
  setup_error "the generated machine did not finish within ${WATCHDOG}s" "$machine_out"
fi
if [ "$machine_status" -eq 0 ] &&
  grep -qF 'STD1: awaited .ok 37 from pending and read op bytes from Op.read' <<<"$machine_out"; then
  echo "std-async-contract: STD1 ok"
  exit 0
fi
if [ "$machine_status" -eq 1 ] && grep -qF 'STD1: FAIL: ' <<<"$machine_out"; then
  printf 'std-async-contract: STD1 FAIL — the machine did not deliver .ok 37 and the read bytes `op`\n' >&2
  printf '%s\n' "$machine_out" | sed 's/^/  /' >&2
  exit 1
fi
setup_error "the generated machine did not reach the scenario's parsed assertion" "$machine_out"

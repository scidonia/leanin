#!/usr/bin/env bash
#
# Owner-origin pinned settlement commit contract. See tests/owner-origin-commit-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then select one scenario:
#
#   nix develop -c bash tests/owner-origin-commit-contract.sh OO1
#   nix develop -c bash tests/owner-origin-commit-contract.sh OO2
#
# OO1: a compiled public-API Lean caller serves one same-host loopback connection through
# `Runtime.serveGroupCarriers` on a fresh two-worker, one-carrier executor with a counting carrier wake
# installed in `announce`. The handler runs an owner-lane `PinnedConn.awaitLeaf` settlement (resumed twice)
# followed by a foreign-thread `awaitLeaf` settlement (resumed twice from a dedicated IO thread whose thread
# identity stays live until the owner continuation runs). The record binds the owner wake delta to zero, the
# foreign wake delta to one, the single resumed values, and the continuation thread identity to the owner.
#
# OO2: eighteen arms on fresh executors, routes, connections and loopback peers cover the audited public
# settlement sites: owner `awaitLeaf` first-wins, owner and foreign `PinnedConnRoute.awaitOp`, owner
# `commitStart`/`commitStart2`, `Pinned.placeOn` on the owner lane and on sibling worker 1, owner and foreign
# `Pinned.sleep` on a manual clock, `Pinned.spawn`/`Pinned.await` of a child, `recv?`, `recvWith?` with an
# armed manual deadline (owner read win and foreign timer win), `recvAsync`, foreign cancellation of
# `recvAsync` with late peer bytes, `sendAsync`, a same-run differential for the `Pinned.start` watcher, and
# an owner stop followed by an admitted-lane post-close `awaitLeaf`, with unregistered post-close
# `OwnerStop.register`/`commitOwner` controls. Each arm reads its wake delta from the same fixture counter
# around the exact commit window and prints one strict `oz2` record.
#
# Exit: 0 when the selected scenario's record satisfies every stated relation; 1 when the scenario's own
# relation fails; 2 on a setup error (build, compile, link, caller, peer, watchdog, or absent/repeated/
# malformed record).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_OWNER_ORIGIN_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_OWNER_ORIGIN_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  OO1 | OO2) ;;
  *)
    printf 'setup error: usage: %s OO1|OO2\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'owner-origin-commit-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'owner-origin-commit-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"
[[ -d .lake/packages ]] || mkdir -p .lake/packages ||
  setup_error "cannot create .lake/packages" \
    "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/owner-origin-contract.XXXXXX")" || setup_error "cannot create a temporary directory"
driver=""
driver_pid=""
peer_pid=""

cleanup() {
  if [ -n "$peer_pid" ] && kill -0 "$peer_pid" 2>/dev/null; then
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
  fi
  if [ -n "$driver_pid" ] && kill -0 "$driver_pid" 2>/dev/null; then
    kill "$driver_pid" 2>/dev/null || true
    wait "$driver_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

helper_source() {
  cat >"$tmp/OwnerOriginContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Net.Error

open LeanIn

private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def lockNew {α : Type} (v : α) : IO (Std.Mutex α) := Std.Mutex.new v

private def lockSet {α : Type} (m : Std.Mutex α) (v : α) : IO Unit :=
  m.atomically do set v

private def lockGet {α : Type} (m : Std.Mutex α) : IO α :=
  m.atomically do pure (← get)

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def netErrorWord : LeanIn.Net.Error → String
  | .cancelled => "cancelled"
  | .deadline  => "deadline"
  | .closed    => "error"
  | .busy      => "error"
  | .connect _ => "error"
  | .dns _     => "error"
  | .io _      => "error"

private def queryOutcome (r : Option (Option ByteArray)) : String × Nat × String :=
  match r with
  | some (some d) => ("data", d.size, hexBytes d)
  | some none     => ("eof", 0, "")
  | none          => ("error", 0, "")

private def recvWithOutcome (r : Except LeanIn.Net.Error (Option (Option ByteArray))) :
    String × Nat × String :=
  match r with
  | .ok (some (some d)) => ("data", d.size, hexBytes d)
  | .ok (some none)     => ("eof", 0, "")
  | .ok none            => ("deadline", 0, "")
  | .error e            => (netErrorWord e, 0, "")

private def recvAsyncOutcome (r : Except LeanIn.Net.Error (Option ByteArray)) :
    String × Nat × String :=
  match r with
  | .ok (some d) => ("data", d.size, hexBytes d)
  | .ok none     => ("eof", 0, "")
  | .error e     => (netErrorWord e, 0, "")

private def sendAsyncWord (r : Except LeanIn.Net.Error Unit) : String :=
  match r with
  | .ok ()     => "ok"
  | .error e   => netErrorWord e

private def placeWord (r : Except IO.Error Nat) : String :=
  match r with
  | .ok _    => "ok"
  | .error _ => "error"

private def sleepWord (r : Except IO.Error Unit) : String :=
  match r with
  | .ok ()    => "ok"
  | .error _  => "error"

private def optNatDefault (m : Std.Mutex (Option Nat)) : IO Nat := do
  match ← lockGet m with
  | some n => pure n
  | none   => pure 0

private def optStrDefault (m : Std.Mutex (Option String)) (d : String) : IO String := do
  match ← lockGet m with
  | some s => pure s
  | none   => pure d

private structure ServingRoute where
  port : UInt16
  task : _root_.Task (Except IO.Error Unit)

private def startServing (e : Sched.Executor LeanIn.Task.Item 256) (p : Nat)
    (counter : IO.Ref Nat) (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO ServingRoute := do
  let addrCell ← lockNew (none : Option UInt16)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    e.setCarrierWake (do counter.modify (· + 1); Runtime.wakeOwnerLoops)
    match addr with
    | .v4 a =>
        lockSet addrCell (some a.port)
        Event.signal addrEv
    | .v6 _ =>
        throw (IO.userError "owner-origin-commit-contract: the route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, _outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) p
        (Runtime.loopback 0) (some 1) true announce body
      pure ()) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some port ← lockGet addrCell
    | throw (IO.userError "owner-origin-commit-contract: the route published no port")
  pure { port := port, task := task }

private def mockSleepUnit : LeanIn.Task.Async Unit :=
  (default : LeanIn.Task.Async Unit)

private def runOO1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let ownerContTidCell ← lockNew (none : Option Nat)
  let ownerWakeDeltaCell ← lockNew (none : Option Nat)
  let ownerBroadcastDeltaCell ← lockNew (none : Option Nat)
  let ownerResumeCountCell ← lockNew (none : Option Nat)
  let ownerValueCell ← lockNew (none : Option Nat)
  let foreignTidCell ← lockNew (none : Option Nat)
  let foreignContTidCell ← lockNew (none : Option Nat)
  let foreignWakeDeltaCell ← lockNew (none : Option Nat)
  let foreignBroadcastDeltaCell ← lockNew (none : Option Nat)
  let foreignResumeCountCell ← lockNew (none : Option Nat)
  let foreignValueCell ← lockNew (none : Option Nat)
  let foreignGate ← Event.new
  let foreignDone ← Event.new
  let foreignFinished ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let ownerFirst ← Runtime.PinnedConn.awaitLeaf (α := Nat) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      let before ← counter.get
      let snapBefore ← e.snapshot
      resume (.value (25 : Nat))
      resume (.value (99 : Nat))
      let after ← counter.get
      let snapAfter ← e.snapshot
      lockSet ownerWakeDeltaCell (some (after - before))
      lockSet ownerBroadcastDeltaCell
        (some (snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts)))
    match ownerFirst with
    | .value v =>
        let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
          let tid ← tidNow
          lockSet ownerContTidCell (some tid)
          lockSet ownerValueCell (some v)
          let c ← optNatDefault ownerResumeCountCell
          lockSet ownerResumeCountCell (some (c + 1))
          resume (.value ()))
        let foreignRes ← Runtime.PinnedConn.awaitLeaf (α := Nat) pc (fun resume => do
          let _ ← IO.asTask (do
              Event.wait foreignGate
              let ftid ← tidNow
              lockSet foreignTidCell (some ftid)
              let before ← counter.get
              let snapBefore ← e.snapshot
              resume (.value (26 : Nat))
              resume (.value (99 : Nat))
              let after ← counter.get
              let snapAfter ← e.snapshot
              lockSet foreignWakeDeltaCell (some (after - before))
              lockSet foreignBroadcastDeltaCell
                (some (snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts))
              Event.wait foreignDone
              Event.signal foreignFinished) _root_.Task.Priority.dedicated
          Event.signal foreignGate)
        match foreignRes with
        | .value fv =>
            let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
              let tid ← tidNow
              lockSet foreignContTidCell (some tid)
              lockSet foreignValueCell (some fv)
              let c ← optNatDefault foreignResumeCountCell
              lockSet foreignResumeCountCell (some (c + 1))
              Event.signal foreignDone
              resume (.value ()))
            pure ()
        | .error err => throw err
        | .abort err => throw err
    | .error err => throw err
    | .abort err => throw err
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  match ← lockGet foreignTidCell with
  | some _ => Event.wait foreignFinished
  | none   => pure ()
  let ownerTid ← optNatDefault ownerTidCell
  let ownerContTid ← optNatDefault ownerContTidCell
  let ownerWakeDelta ← optNatDefault ownerWakeDeltaCell
  let ownerBroadcastDelta ← optNatDefault ownerBroadcastDeltaCell
  let ownerResumeCount ← optNatDefault ownerResumeCountCell
  let ownerValue ← optNatDefault ownerValueCell
  let foreignTid ← optNatDefault foreignTidCell
  let foreignContTid ← optNatDefault foreignContTidCell
  let foreignWakeDelta ← optNatDefault foreignWakeDeltaCell
  let foreignBroadcastDelta ← optNatDefault foreignBroadcastDeltaCell
  let foreignResumeCount ← optNatDefault foreignResumeCountCell
  let foreignValue ← optNatDefault foreignValueCell
  say (s!"oz1|case=OO1|ownerTid={ownerTid}|ownerContTid={ownerContTid}" ++
    s!"|ownerWakeDelta={ownerWakeDelta}|ownerBroadcastDelta={ownerBroadcastDelta}" ++
    s!"|ownerResumeCount={ownerResumeCount}|ownerValue={ownerValue}" ++
    s!"|foreignTid={foreignTid}|foreignContTid={foreignContTid}" ++
    s!"|foreignWakeDelta={foreignWakeDelta}|foreignBroadcastDelta={foreignBroadcastDelta}" ++
    s!"|foreignResumeCount={foreignResumeCount}|foreignValue={foreignValue}|done=1")
  return 0

private def runAwaitLeafFirstWins : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let broadcastDeltaCell ← lockNew (none : Option Nat)
  let resumeCountCell ← lockNew (none : Option Nat)
  let valueCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let first ← Runtime.PinnedConn.awaitLeaf (α := Nat) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      let before ← counter.get
      let snapBefore ← e.snapshot
      resume (.value (25 : Nat))
      resume (.value (99 : Nat))
      let after ← counter.get
      let snapAfter ← e.snapshot
      lockSet wakeDeltaCell (some (after - before))
      lockSet broadcastDeltaCell
        (some (snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts)))
    match first with
    | .value v =>
        let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
          let tid ← tidNow
          lockSet contTidCell (some tid)
          lockSet valueCell (some v)
          let c ← optNatDefault resumeCountCell
          lockSet resumeCountCell (some (c + 1))
          resume (.value ()))
        pure ()
    | .error err => throw err
    | .abort err => throw err
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let broadcastDelta ← optNatDefault broadcastDeltaCell
  let resumeCount ← optNatDefault resumeCountCell
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm=awaitLeafFirstWins|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}" ++
    s!"|resumeCount={resumeCount}|value={value}|done=1")
  return 0

private def runAwaitOpOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let broadcastDeltaCell ← lockNew (none : Option Nat)
  let resumeCountCell ← lockNew (none : Option Nat)
  let valueCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      let before ← counter.get
      let snapBefore ← e.snapshot
      let route := Runtime.PinnedConn.route pc
      let op : LeanIn.Task.Async Nat := ⟨fun cont ctx => cont (7 : Nat) ctx⟩
      route.awaitOp (Runtime.sharedPush e) op
        (fun v => do
          let after ← counter.get
          let snapAfter ← e.snapshot
          let tid ← tidNow
          lockSet wakeDeltaCell (some (after - before))
          lockSet broadcastDeltaCell
            (some (snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts))
          lockSet contTidCell (some tid)
          lockSet valueCell (some v)
          let c ← optNatDefault resumeCountCell
          lockSet resumeCountCell (some (c + 1))
          resume (.value ()))
        (fun _ => pure ())
        (fun _ => pure ())
      pure ())
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let broadcastDelta ← optNatDefault broadcastDeltaCell
  let resumeCount ← optNatDefault resumeCountCell
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm=awaitOpOwner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}" ++
    s!"|resumeCount={resumeCount}|value={value}|done=1")
  return 0

private def runAwaitOpForeign : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let foreignTidCell ← lockNew (none : Option Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resumeCountCell ← lockNew (none : Option Nat)
  let valueCell ← lockNew (none : Option Nat)
  let foreignDone ← Event.new
  let foreignFinished ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      let before ← counter.get
      let gate ← Event.new
      let route := Runtime.PinnedConn.route pc
      let op : LeanIn.Task.Async Nat := ⟨fun cont ctx => do
          let _ ← IO.asTask (do
              Event.wait gate
              let ftid ← tidNow
              lockSet foreignTidCell (some ftid)
              cont (7 : Nat) ctx
              Event.wait foreignDone
              Event.signal foreignFinished) _root_.Task.Priority.dedicated
          pure ()⟩
      route.awaitOp (Runtime.sharedPush e) op
        (fun v => do
          let after ← counter.get
          let tid ← tidNow
          lockSet wakeDeltaCell (some (after - before))
          lockSet contTidCell (some tid)
          lockSet valueCell (some v)
          let c ← optNatDefault resumeCountCell
          lockSet resumeCountCell (some (c + 1))
          resume (.value ())
          Event.signal foreignDone)
        (fun _ => pure ())
        (fun _ => pure ())
      Event.signal gate
      pure ())
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  match ← lockGet foreignTidCell with
  | some _ => Event.wait foreignFinished
  | none   => pure ()
  let foreignTid ← optNatDefault foreignTidCell
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let resumeCount ← optNatDefault resumeCountCell
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm=awaitOpForeign|foreignTid={foreignTid}|ownerTid={ownerTid}" ++
    s!"|contTid={contTid}|wakeDelta={wakeDelta}|resumeCount={resumeCount}" ++
    s!"|value={value}|done=1")
  return 0

private def runCommitStartOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let broadcastDeltaCell ← lockNew (none : Option Nat)
  let resumeCountCell ← lockNew (none : Option Nat)
  let valueCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      let before ← counter.get
      let snapBefore ← e.snapshot
      let route := Runtime.PinnedConn.route pc
      route.commitStart
        (fun _ => pure ())
        (fun cont => cont (9 : Nat))
        (fun v => do
          let after ← counter.get
          let snapAfter ← e.snapshot
          let tid ← tidNow
          lockSet wakeDeltaCell (some (after - before))
          lockSet broadcastDeltaCell
            (some (snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts))
          lockSet contTidCell (some tid)
          lockSet valueCell (some v)
          let c ← optNatDefault resumeCountCell
          lockSet resumeCountCell (some (c + 1))
          resume (.value ()))
      pure ())
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let broadcastDelta ← optNatDefault broadcastDeltaCell
  let resumeCount ← optNatDefault resumeCountCell
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm=commitStartOwner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}" ++
    s!"|resumeCount={resumeCount}|value={value}|done=1")
  return 0

private def runCommitStart2Owner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let broadcastDeltaCell ← lockNew (none : Option Nat)
  let resumeCountCell ← lockNew (none : Option Nat)
  let valueCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      let before ← counter.get
      let snapBefore ← e.snapshot
      let route := Runtime.PinnedConn.route pc
      route.commitStart2
        (fun _ => pure ())
        (fun done (_ : IO.Error → IO Unit) => done (10 : Nat))
        (fun v => do
          let after ← counter.get
          let snapAfter ← e.snapshot
          let tid ← tidNow
          lockSet wakeDeltaCell (some (after - before))
          lockSet broadcastDeltaCell
            (some (snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts))
          lockSet contTidCell (some tid)
          lockSet valueCell (some v)
          let c ← optNatDefault resumeCountCell
          lockSet resumeCountCell (some (c + 1))
          resume (.value ()))
        (fun (_ : IO.Error) => pure ())
      pure ())
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let broadcastDelta ← optNatDefault broadcastDeltaCell
  let resumeCount ← optNatDefault resumeCountCell
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm=commitStart2Owner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}" ++
    s!"|resumeCount={resumeCount}|value={value}|done=1")
  return 0

private def runPlaceOnArm (armName : String) (worker : Nat) (carriers : Nat)
    (bodyValue : Nat) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let bodyTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let valueCell ← lockNew (none : Option Nat)
  let handlerRelease ← Event.new
  let bodyAsync : LeanIn.Task.EAsync IO.Error Nat :=
    ⟨fun k ctx => do
      let before ← counter.get
      let btid ← tidNow
      k (.ok bodyValue) ctx
      let after ← counter.get
      lockSet bodyTidCell (some btid)
      lockSet wakeDeltaCell (some (after - before))
      Event.signal handlerRelease⟩
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      resume (.value ()))
    let res ← Runtime.Pinned.placeOn worker .strict bodyAsync
    match res with
    | .ok v =>
        let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
          let tid ← tidNow
          lockSet contTidCell (some tid)
          lockSet resultCell (some "ok")
          lockSet valueCell (some v)
          Event.wait handlerRelease
          resume (.value ()))
        pure ()
    | .error _ =>
        let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
          let tid ← tidNow
          lockSet contTidCell (some tid)
          lockSet resultCell (some "error")
          lockSet valueCell (some 0)
          Event.wait handlerRelease
          resume (.value ()))
        pure ()
  let route ← startServing e carriers counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let bodyTid ← optNatDefault bodyTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm={armName}|ownerTid={ownerTid}|bodyTid={bodyTid}" ++
    s!"|contTid={contTid}|wakeDelta={wakeDelta}|result={result}|value={value}|done=1")
  return 0

private def runSleepOwnerClock : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let broadcastDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let wakeBeforeCell ← lockNew (none : Option Nat)
  let broadcastsBeforeCell ← lockNew (none : Option Nat)
  let clock : Runtime.Clock :=
    { now := pure 0
    , sleep := fun _ => mockSleepUnit
    , schedule := fun _ _ _ => pure ()
    , scheduleCancel := fun _ _ fire _ => do
        fire
        pure (pure ())
    , swept := false }
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      resume (.value ())
      let before ← counter.get
      let snapBefore ← e.snapshot
      lockSet wakeBeforeCell (some before)
      lockSet broadcastsBeforeCell (some snapBefore.pinnedBroadcasts))
    let res ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.sleep clock (Std.Time.Millisecond.Offset.ofNat 1000)
        pure (.ok () : Except IO.Error Unit))
      (fun err => pure (.error err : Except IO.Error Unit))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let after ← counter.get
      let snapAfter ← e.snapshot
      let tid ← tidNow
      lockSet contTidCell (some tid)
      let before ← optNatDefault wakeBeforeCell
      let beforeB ← optNatDefault broadcastsBeforeCell
      lockSet wakeDeltaCell (some (after - before))
      lockSet broadcastDeltaCell (some (snapAfter.pinnedBroadcasts - beforeB))
      lockSet resultCell (some (sleepWord res))
      resume (.value ()))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let broadcastDelta ← optNatDefault broadcastDeltaCell
  let result ← optStrDefault resultCell "error"
  say (s!"oz2|case=OO2|arm=sleepOwnerClock|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}|result={result}|done=1")
  return 0

private def runSleepForeignClock : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let fireTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let fireCell ← lockNew (none : Option (IO Unit))
  let armedEv ← Event.new
  let handlerReleaseEv ← Event.new
  let clock : Runtime.Clock :=
    { now := pure 0
    , sleep := fun _ => mockSleepUnit
    , schedule := fun _ _ _ => pure ()
    , scheduleCancel := fun _ _ fire _ => do
        lockSet fireCell (some fire)
        Event.signal armedEv
        pure (pure ())
    , swept := false }
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      resume (.value ()))
    let res ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.sleep clock (Std.Time.Millisecond.Offset.ofNat 1000)
        pure (.ok () : Except IO.Error Unit))
      (fun err => pure (.error err : Except IO.Error Unit))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet contTidCell (some tid)
      lockSet resultCell (some (sleepWord res))
      Event.wait handlerReleaseEv
      resume (.value ()))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  Event.wait armedEv
  let before ← counter.get
  let some fire ← lockGet fireCell
    | throw (IO.userError "owner-origin-commit-contract: the sleep clock stored no fire closure")
  let ftid ← tidNow
  fire
  let after ← counter.get
  lockSet fireTidCell (some ftid)
  lockSet wakeDeltaCell (some (after - before))
  Event.signal handlerReleaseEv
  let _ ← IO.wait route.task
  let fireTid ← optNatDefault fireTidCell
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  say (s!"oz2|case=OO2|arm=sleepForeignClock|fireTid={fireTid}|ownerTid={ownerTid}" ++
    s!"|contTid={contTid}|wakeDelta={wakeDelta}|result={result}|done=1")
  return 0

private def runAwaitChildOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let broadcastDeltaCell ← lockNew (none : Option Nat)
  let valueCell ← lockNew (none : Option Nat)
  let wakeBeforeCell ← lockNew (none : Option Nat)
  let broadcastsBeforeCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      resume (.value ())
      let before ← counter.get
      let snapBefore ← e.snapshot
      lockSet wakeBeforeCell (some before)
      lockSet broadcastsBeforeCell (some snapBefore.pinnedBroadcasts))
    let child ← Runtime.Pinned.spawn (Runtime.Pinned.ret (15 : Nat))
    let v ← Runtime.Pinned.await child
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let after ← counter.get
      let snapAfter ← e.snapshot
      let tid ← tidNow
      lockSet contTidCell (some tid)
      lockSet valueCell (some v)
      let before ← optNatDefault wakeBeforeCell
      let beforeB ← optNatDefault broadcastsBeforeCell
      lockSet wakeDeltaCell (some (after - before))
      lockSet broadcastDeltaCell (some (snapAfter.pinnedBroadcasts - beforeB))
      resume (.value ()))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let broadcastDelta ← optNatDefault broadcastDeltaCell
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm=awaitChildOwner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}|value={value}|done=1")
  return 0

private def runRecvQueryOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let bytesLenCell ← lockNew (none : Option Nat)
  let bytesHexCell ← lockNew (none : Option String)
  let wakeBeforeCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let tid ← tidNow
      lockSet ownerTidCell (some tid)
      resume (.value ())
      let before ← counter.get
      lockSet wakeBeforeCell (some before))
    let r ← Runtime.PinnedConn.recv? pc
    let (word, len, hex) := queryOutcome r
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let after ← counter.get
      let tid ← tidNow
      let before ← optNatDefault wakeBeforeCell
      lockSet contTidCell (some tid)
      lockSet wakeDeltaCell (some (after - before))
      lockSet resultCell (some word)
      lockSet bytesLenCell (some len)
      lockSet bytesHexCell (some hex)
      resume (.value ()))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  let bytesLen ← optNatDefault bytesLenCell
  let bytesHex ← optStrDefault bytesHexCell ""
  say (s!"oz2|case=OO2|arm=recvQueryOwner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|result={result}|bytesLen={bytesLen}|bytesHex={bytesHex}|done=1")
  return 0

private def runRecvWithOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let bytesLenCell ← lockNew (none : Option Nat)
  let bytesHexCell ← lockNew (none : Option String)
  let clock : Runtime.Clock :=
    { now := pure 0
    , sleep := fun _ => mockSleepUnit
    , schedule := fun _ _ _ => pure ()
    , scheduleCancel := fun _ _ _ _ => pure (pure ())
    , swept := false }
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
          let tid ← tidNow
          lockSet ownerTidCell (some tid)
          let before ← counter.get
          let controls : Runtime.PinnedRecvControls :=
            { deadline := some (Std.Time.Millisecond.Offset.ofNat 1000) }
          (Runtime.PinnedConn.recvWith? pc' clock controls).step
            (fun r cctx => do
              let after ← counter.get
              let tid ← tidNow
              let (word, len, hex) := recvWithOutcome r
              lockSet wakeDeltaCell (some (after - before))
              lockSet contTidCell (some tid)
              lockSet resultCell (some word)
              lockSet bytesLenCell (some len)
              lockSet bytesHexCell (some hex)
              k (.ok () : Except IO.Error Unit) cctx)
            ctx⟩ : LeanIn.Task.EAsync IO.Error Unit))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  let bytesLen ← optNatDefault bytesLenCell
  let bytesHex ← optStrDefault bytesHexCell ""
  say (s!"oz2|case=OO2|arm=recvWithOwner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|result={result}|bytesLen={bytesLen}|bytesHex={bytesHex}|done=1")
  return 0

private def runRecvWithForeignTimer : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let fireTidCell ← lockNew (none : Option Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let fireCell ← lockNew (none : Option (IO Unit))
  let armedEv ← Event.new
  let armReleaseEv ← Event.new
  let clock : Runtime.Clock :=
    { now := pure 0
    , sleep := fun _ => mockSleepUnit
    , schedule := fun _ _ _ => pure ()
    , scheduleCancel := fun _ _ fire _ => do
        lockSet fireCell (some fire)
        Event.signal armedEv
        Event.wait armReleaseEv
        pure (pure ())
    , swept := false }
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
          let tid ← tidNow
          lockSet ownerTidCell (some tid)
          let controls : Runtime.PinnedRecvControls :=
            { deadline := some (Std.Time.Millisecond.Offset.ofNat 1000) }
          (Runtime.PinnedConn.recvWith? pc' clock controls).step
            (fun r cctx => do
              let tid ← tidNow
              let (word, _, _) := recvWithOutcome r
              lockSet contTidCell (some tid)
              lockSet resultCell (some word)
              k (.ok () : Except IO.Error Unit) cctx)
            ctx⟩ : LeanIn.Task.EAsync IO.Error Unit))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  Event.wait armedEv
  let before ← counter.get
  let some fire ← lockGet fireCell
    | throw (IO.userError "owner-origin-commit-contract: the recvWith clock stored no fire closure")
  let ftid ← tidNow
  fire
  let after ← counter.get
  lockSet fireTidCell (some ftid)
  lockSet wakeDeltaCell (some (after - before))
  Event.signal armReleaseEv
  let _ ← IO.wait route.task
  let fireTid ← optNatDefault fireTidCell
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  say (s!"oz2|case=OO2|arm=recvWithForeignTimer|fireTid={fireTid}|ownerTid={ownerTid}" ++
    s!"|contTid={contTid}|wakeDelta={wakeDelta}|result={result}|done=1")
  return 0

private def runRecvAsyncOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let bytesLenCell ← lockNew (none : Option Nat)
  let bytesHexCell ← lockNew (none : Option String)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
          let tid ← tidNow
          lockSet ownerTidCell (some tid)
          let before ← counter.get
          (Runtime.PinnedConn.recvAsync pc' (64 : UInt64)).step
            (fun r cctx => do
              let after ← counter.get
              let tid ← tidNow
              let (word, len, hex) := recvAsyncOutcome r
              lockSet wakeDeltaCell (some (after - before))
              lockSet contTidCell (some tid)
              lockSet resultCell (some word)
              lockSet bytesLenCell (some len)
              lockSet bytesHexCell (some hex)
              k (.ok () : Except IO.Error Unit) cctx)
            ctx⟩ : LeanIn.Task.EAsync IO.Error Unit))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  let bytesLen ← optNatDefault bytesLenCell
  let bytesHex ← optStrDefault bytesHexCell ""
  say (s!"oz2|case=OO2|arm=recvAsyncOwner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|result={result}|bytesLen={bytesLen}|bytesHex={bytesHex}|done=1")
  return 0

private def runRecvAsyncCancelForeign (flagPath ackPath : String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let cancelTidCell ← lockNew (none : Option Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let countCell ← lockNew (none : Option Nat)
  let cancelCell ← lockNew (none : Option LeanIn.Task.Cancel)
  let armedEv ← Event.new
  let callbackReleaseEv ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
          let tid ← tidNow
          lockSet ownerTidCell (some tid)
          lockSet cancelCell (some ctx.cancel)
          (Runtime.PinnedConn.recvAsync pc' (64 : UInt64)).step
            (fun r cctx => do
              let tid ← tidNow
              let (word, _, _) := recvAsyncOutcome r
              let c ← optNatDefault countCell
              lockSet countCell (some (c + 1))
              lockSet contTidCell (some tid)
              lockSet resultCell (some word)
              Event.wait callbackReleaseEv
              k (.ok () : Except IO.Error Unit) cctx)
            ctx
          Event.signal armedEv⟩ : LeanIn.Task.EAsync IO.Error Unit))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  Event.wait armedEv
  let before ← counter.get
  let some cancel ← lockGet cancelCell
    | throw (IO.userError "owner-origin-commit-contract: the handler captured no cancellation token")
  let taskCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let task : LeanIn.Task.Task Unit := ⟨taskCell, cancel⟩
  LeanIn.Task.Task.cancel task (Runtime.sharedPush e) ()
  let after ← counter.get
  let ctid ← tidNow
  lockSet cancelTidCell (some ctid)
  lockSet wakeDeltaCell (some (after - before))
  IO.FS.writeFile ⟨flagPath⟩ "go\n"
  let _ ← IO.FS.readFile ⟨ackPath⟩
  Event.signal callbackReleaseEv
  let _ ← IO.wait route.task
  let cancelTid ← optNatDefault cancelTidCell
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  let count ← optNatDefault countCell
  say (s!"oz2|case=OO2|arm=recvAsyncCancelForeign|cancelTid={cancelTid}|ownerTid={ownerTid}" ++
    s!"|contTid={contTid}|wakeDelta={wakeDelta}|result={result}|count={count}|done=1")
  return 0

private def runSendAsyncOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let payload : ByteArray := "oz-tx".toUTF8
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
          let tid ← tidNow
          lockSet ownerTidCell (some tid)
          let before ← counter.get
          (Runtime.PinnedConn.sendAsync pc' payload).step
            (fun r cctx => do
              let after ← counter.get
              let tid ← tidNow
              lockSet wakeDeltaCell (some (after - before))
              lockSet contTidCell (some tid)
              lockSet resultCell (some (sendAsyncWord r))
              k (.ok () : Except IO.Error Unit) cctx)
            ctx⟩ : LeanIn.Task.EAsync IO.Error Unit))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  say (s!"oz2|case=OO2|arm=sendAsyncOwner|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|result={result}|done=1")
  return 0

private def runStartWatcherDifferential : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let controlDeltaCell ← lockNew (none : Option Nat)
  let totalDeltaCell ← lockNew (none : Option Nat)
  let watcherDeltaCell ← lockNew (none : Option Nat)
  let settlementCell ← lockNew (none : Option String)
  let valueCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun _pc' =>
      (⟨fun k ctx => do
          let ownerTid ← tidNow
          lockSet ownerTidCell (some ownerTid)
          let c0 ← counter.get
          let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (pure ())
          let _ ← e.tryPushPinnedRaw 0 item
          let _ ← e.takePinned 0
          let c1 ← counter.get
          let controlDelta := c1 - c0
          let baseline ← counter.get
          (Runtime.Pinned.start e (Runtime.Pinned.ret (14 : Nat))).step
            (fun startRes ctx1 => do
              match startRes with
              | .ok h =>
                  (Runtime.PinnedEntry.await h).step
                    (fun settlement ctx2 => do
                      let total ← counter.get
                      let tid ← tidNow
                      let totalDelta := total - baseline
                      let watcherDelta := totalDelta - controlDelta
                      let (sw, val) := match settlement with
                        | .completed v => ("completed", v)
                        | .failed _ => ("failed", 0)
                        | .cancelled _ => ("cancelled", 0)
                        | .laneStopped => ("failed", 0)
                      lockSet contTidCell (some tid)
                      lockSet controlDeltaCell (some controlDelta)
                      lockSet totalDeltaCell (some totalDelta)
                      lockSet watcherDeltaCell (some watcherDelta)
                      lockSet settlementCell (some sw)
                      lockSet valueCell (some val)
                      k (.ok () : Except IO.Error Unit) ctx2) ctx1
              | .error _ =>
                  let total ← counter.get
                  let tid ← tidNow
                  let totalDelta := total - baseline
                  let watcherDelta := totalDelta - controlDelta
                  lockSet contTidCell (some tid)
                  lockSet controlDeltaCell (some controlDelta)
                  lockSet totalDeltaCell (some totalDelta)
                  lockSet watcherDeltaCell (some watcherDelta)
                  lockSet settlementCell (some "failed")
                  lockSet valueCell (some 0)
                  k (.ok () : Except IO.Error Unit) ctx1) ctx⟩ : LeanIn.Task.EAsync IO.Error Unit))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let controlDelta ← optNatDefault controlDeltaCell
  let totalDelta ← optNatDefault totalDeltaCell
  let watcherDelta ← optNatDefault watcherDeltaCell
  let settlement ← optStrDefault settlementCell "failed"
  let value ← optNatDefault valueCell
  say (s!"oz2|case=OO2|arm=startWatcherDifferential|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|controlDelta={controlDelta}|totalDelta={totalDelta}|watcherDelta={watcherDelta}" ++
    s!"|settlement={settlement}|value={value}|done=1")
  return 0

private def runPostCloseAdmittedOwner : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let oldResumeWakeCell ← lockNew (none : Option Nat)
  let closedSeenCell ← lockNew (none : Option Nat)
  let secondTidCell ← lockNew (none : Option Nat)
  let secondWakeDeltaCell ← lockNew (none : Option Nat)
  let secondValueCell ← lockNew (none : Option Nat)
  let secondCountCell ← lockNew (none : Option Nat)
  let foreignRegCell ← lockNew (none : Option String)
  let foreignCommitCell ← lockNew (none : Option String)
  let foreignWakeDeltaCell ← lockNew (none : Option Nat)
  let stopDoneEv ← Event.new
  let closedSeenEv ← Event.new
  let resume1DoneEv ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let first : Runtime.Pinned (Runtime.PinnedConn.LeafResult Nat) :=
      Runtime.PinnedConn.awaitLeaf (α := Nat) pc (fun resume => do
        let tid ← tidNow
        lockSet ownerTidCell (some tid)
        let _ ← IO.asTask (do
            e.stop
            Event.signal stopDoneEv
            Event.wait closedSeenEv
            let before ← counter.get
            resume (.value (21 : Nat))
            let after ← counter.get
            lockSet oldResumeWakeCell (some (after - before))
            Event.signal resume1DoneEv) _root_.Task.Priority.dedicated
        Event.wait stopDoneEv)
    let outcome ← Runtime.Pinned.handle
      (do
        let r ← first
        pure (.ok r : Except IO.Error (Runtime.PinnedConn.LeafResult Nat)))
      (fun _ =>
        do
          let r ← Runtime.PinnedConn.awaitLeaf (α := Nat) pc (fun resume => do
            let tid ← tidNow
            lockSet secondTidCell (some tid)
            lockSet closedSeenCell (some 1)
            Event.signal closedSeenEv
            Event.wait resume1DoneEv
            let before ← counter.get
            resume (.value (22 : Nat))
            let after ← counter.get
            lockSet secondWakeDeltaCell (some (after - before)))
          pure (.ok r : Except IO.Error (Runtime.PinnedConn.LeafResult Nat)))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let v : Nat := match outcome with
        | .ok (.value n) => n
        | _ => 0
      lockSet secondValueCell (some v)
      let c ← optNatDefault secondCountCell
      lockSet secondCountCell (some (c + 1))
      resume (.value ()))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  let _ ← IO.wait route.task
  let os := Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)
  let reg? ← os.register (LeanIn.Task.Item.ofAction (pure ()))
  let regWord := match reg? with | none => "none" | some _ => "some"
  let beforeF ← counter.get
  let adm ← os.commitOwner 0 (LeanIn.Task.Item.ofAction (pure ()))
  let afterF ← counter.get
  let commitWord := match adm with | .accepted => "accepted" | .refused => "refused"
  lockSet foreignRegCell (some regWord)
  lockSet foreignCommitCell (some commitWord)
  lockSet foreignWakeDeltaCell (some (afterF - beforeF))
  let ownerTid ← optNatDefault ownerTidCell
  let oldResumeWake ← optNatDefault oldResumeWakeCell
  let closedSeen ← optNatDefault closedSeenCell
  let secondTid ← optNatDefault secondTidCell
  let secondWakeDelta ← optNatDefault secondWakeDeltaCell
  let secondValue ← optNatDefault secondValueCell
  let secondCount ← optNatDefault secondCountCell
  let foreignReg ← optStrDefault foreignRegCell "some"
  let foreignCommit ← optStrDefault foreignCommitCell "accepted"
  let foreignWakeDelta ← optNatDefault foreignWakeDeltaCell
  say (s!"oz2|case=OO2|arm=postCloseAdmittedOwner|ownerTid={ownerTid}" ++
    s!"|oldResumeWake={oldResumeWake}|closedSeen={closedSeen}|secondTid={secondTid}" ++
    s!"|secondWakeDelta={secondWakeDelta}|secondValue={secondValue}" ++
    s!"|secondCount={secondCount}|foreignReg={foreignReg}|foreignCommit={foreignCommit}" ++
    s!"|foreignWakeDelta={foreignWakeDelta}|done=1")
  return 0

private def runOO2Arm (arm : String) : IO UInt32 := do
  match arm with
  | "awaitLeafFirstWins" => runAwaitLeafFirstWins
  | "awaitOpOwner" => runAwaitOpOwner
  | "awaitOpForeign" => runAwaitOpForeign
  | "commitStartOwner" => runCommitStartOwner
  | "commitStart2Owner" => runCommitStart2Owner
  | "placeOnOwner" => runPlaceOnArm "placeOnOwner" 0 1 11
  | "placeOnSibling" => runPlaceOnArm "placeOnSibling" 1 2 12
  | "sleepOwnerClock" => runSleepOwnerClock
  | "sleepForeignClock" => runSleepForeignClock
  | "awaitChildOwner" => runAwaitChildOwner
  | "recvQueryOwner" => runRecvQueryOwner
  | "recvWithOwner" => runRecvWithOwner
  | "recvWithForeignTimer" => runRecvWithForeignTimer
  | "recvAsyncOwner" => runRecvAsyncOwner
  | "recvAsyncCancelForeign" =>
      throw (IO.userError "owner-origin-commit-contract: recvAsyncCancelForeign needs its flag and ack paths")
  | "sendAsyncOwner" => runSendAsyncOwner
  | "startWatcherDifferential" => runStartWatcherDifferential
  | "postCloseAdmittedOwner" => runPostCloseAdmittedOwner
  | _ => throw (IO.userError s!"owner-origin-commit-contract: unknown arm {arm}")

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OO1"] => runOO1
  | "OO2" :: "recvAsyncCancelForeign" :: flag :: ack :: _ =>
      runRecvAsyncCancelForeign flag ack
  | "OO2" :: arm :: _ => runOO2Arm arm
  | _ =>
      say "ooo|usage=OO1|OO2"
      return 2
LEAN
}

peer_source() {
  cat >"$tmp/peer.py" <<'PY'
import os
import socket
import sys
import time

port = int(sys.argv[1])
mode_arg = sys.argv[2]
flag_path = sys.argv[3] if len(sys.argv) > 3 else ""
ack_path = sys.argv[4] if len(sys.argv) > 4 else ""

if ":" in mode_arg:
    mode, arg = mode_arg.split(":", 1)
else:
    mode, arg = mode_arg, ""

sock = socket.create_connection(("127.0.0.1", port), timeout=60)
sock.settimeout(60)
sent = b""
try:
    if mode == "hold":
        pass
    elif mode == "send":
        sent = bytes.fromhex(arg)
        sock.sendall(sent)
    elif mode == "read":
        pass
    elif mode == "late":
        sent = bytes.fromhex(arg)
        deadline = time.time() + 60.0
        while not os.path.exists(flag_path):
            if time.time() > deadline:
                raise RuntimeError("late peer timed out waiting for the fixture flag")
            time.sleep(0.01)
        sock.sendall(sent)
        with open(ack_path, "wb", buffering=0) as f:
            f.write(b"1\n")
    else:
        raise RuntimeError("unknown peer mode: %s" % mode)
    recv = b""
    eof = 0
    while True:
        try:
            chunk = sock.recv(4096)
        except ConnectionResetError:
            # A late send that the server's withdrawn read never consumed can be reset when the
            # server closes the connection; the peer's own byte report is unchanged.
            eof = 1
            break
        if not chunk:
            eof = 1
            break
        recv += chunk
    print("peer|mode=%s|sentHex=%s|sentLen=%d|recvHex=%s|recvLen=%d|eof=%d"
          % (mode, sent.hex(), len(sent), recv.hex(), len(recv), eof))
finally:
    sock.close()
PY
}

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  helper_source
  peer_source
  bounded_build lake env lean --stdin -c "$tmp/OwnerOriginContract.c" \
    <"$tmp/OwnerOriginContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/OwnerOriginContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/ownerOrigin" "$tmp/OwnerOriginContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/ownerOrigin" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/ownerOrigin"
}

wait_for_line() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 15000); do
    if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

# strict_record <line> <spec>...
# Each spec is either `=literal` (an exact `|`-separated member) or `key:type` where type is `nat`,
# `hex` (possibly empty lower-case even-length hex), or `word:<alt>|<alt>...`.
strict_record() {
  local line="$1"
  shift
  local -a specs=("$@")
  local -a parts
  [ -n "$line" ] || setup_error "record is empty"
  if [[ "$line" =~ [[:space:]] ]]; then
    setup_error "record contains whitespace" "record: [$line]"
  fi
  IFS='|' read -r -a parts <<<"$line"
  [ "${#parts[@]}" -eq "${#specs[@]}" ] ||
    setup_error "record has ${#parts[@]} members, expected ${#specs[@]}" "record: [$line]"
  local i spec tok key typ alts val
  for ((i = 0; i < ${#specs[@]}; i++)); do
    spec="${specs[$i]}"
    tok="${parts[$i]}"
    case "$spec" in
      =*)
        [ "$tok" = "${spec#=}" ] ||
          setup_error "record member $((i + 1)) is [$tok], expected [${spec#=}]" "record: [$line]"
        ;;
      *:*)
        key="${spec%%:*}"
        typ="${spec#*:}"
        case "$tok" in
          "$key="*) val="${tok#"$key="}" ;;
          *) setup_error "record member $((i + 1)) is not a $key field" "record: [$line]" ;;
        esac
        case "$typ" in
          hex) ;;
          *)
            [ -n "$val" ] || setup_error "record field $key is empty" "record: [$line]"
            ;;
        esac
        case "$val" in
          *=* | *'|'*) setup_error "record field $key carries a forbidden value [$val]" "record: [$line]" ;;
        esac
        case "$typ" in
          nat)
            [[ "$val" =~ ^[0-9]+$ ]] ||
              setup_error "record field $key is not decimal: [$val]" "record: [$line]"
            ;;
          hex)
            [[ "$val" =~ ^([0-9a-f][0-9a-f])*$ ]] ||
              setup_error "record field $key is not lower-case even-length hex: [$val]" "record: [$line]"
            ;;
          word:*)
            alts="${typ#word:}"
            [[ "$val" =~ ^($alts)$ ]] ||
              setup_error "record field $key is [$val], not one of [$alts]" "record: [$line]"
            ;;
          *) setup_error "internal parser type [$typ]" ;;
        esac
        ;;
      *) setup_error "internal parser spec [$spec]" ;;
    esac
  done
}

capture_driver() {
  local tag="$1" prefix="$2" mode="$3" flag="$4" ack="$5"
  shift 5
  local log="$tmp/$tag.log" err="$tmp/$tag.err"
  local pout="$tmp/$tag.peer" perr="$tmp/$tag.peer.err"
  : >"$log"
  : >"$err"
  : >"$pout"
  : >"$perr"
  timeout -k 5 "$watchdog" env \
    LD_LIBRARY_PATH="$repo_root/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$driver" "$@" >"$log" 2>"$err" &
  driver_pid=$!
  local wrc port
  wait_for_line "$log" '^ooo\|ready=127\.0\.0\.1:[0-9]+$' "$driver_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    kill "$driver_pid" 2>/dev/null || true
    wait "$driver_pid" 2>/dev/null || true
    driver_pid=""
    setup_error "$tag: the caller did not publish a ready address" \
      "output: $(head -n 8 "$log" | tr '\n' ' ')" \
      "stderr: $(tail -n 10 "$err" | tr '\n' ' ')"
  fi
  port="$(sed -n 's/^ooo|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -n 1)"
  [ -n "$port" ] || setup_error "$tag: the ready address could not be read" \
    "output: $(head -n 8 "$log" | tr '\n' ' ')"
  timeout -k 5 180 python3 "$tmp/peer.py" "$port" "$mode" "$flag" "$ack" \
    >"$pout" 2>"$perr" &
  peer_pid=$!
  local drc=0 prc=0
  wait "$driver_pid"
  drc=$?
  driver_pid=""
  [ "$drc" -ne 124 ] ||
    setup_error "$tag: the caller did not finish within ${watchdog}s" \
      "output: $(head -n 8 "$log" | tr '\n' ' ')" "stderr: $(tail -n 10 "$err" | tr '\n' ' ')"
  [ "$drc" -eq 0 ] ||
    setup_error "$tag: the caller exited $drc" \
      "output: $(tail -n 10 "$log" | tr '\n' ' ')" "stderr: $(tail -n 10 "$err" | tr '\n' ' ')"
  wait "$peer_pid"
  prc=$?
  peer_pid=""
  [ "$prc" -ne 124 ] ||
    setup_error "$tag: the loopback peer did not finish within 180s" \
      "stderr: $(tail -n 10 "$perr" | tr '\n' ' ')"
  [ "$prc" -eq 0 ] ||
    setup_error "$tag: the loopback peer exited $prc" \
      "stderr: $(tail -n 10 "$perr" | tr '\n' ' ')"
  [ ! -s "$err" ] ||
    setup_error "$tag: the caller wrote to stderr" "$(tail -n 10 "$err" | tr '\n' ' ')"
  local -a records=()
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
      ooo\|ready=127.0.0.1:*) ;;
      *)
        if printf '%s\n' "$line" | grep -Eq "$prefix"; then
          records+=("$line")
        else
          setup_error "$tag: unrecognized caller output line" "line: [$line]"
        fi
        ;;
    esac
  done <"$log"
  [ "${#records[@]}" -eq 1 ] ||
    setup_error "$tag: expected exactly one record, found ${#records[@]}" \
      "output: $(tail -n 8 "$log" | tr '\n' ' ')"
  arm_record="${records[0]}"
  local peer_count
  peer_count="$(grep -c '^peer|' "$pout" || true)"
  [ "$peer_count" -eq 1 ] ||
    setup_error "$tag: the loopback peer produced $peer_count report lines, expected 1" \
      "peer output: $(tr '\n' ' ' <"$pout")"
  peer_report="$(grep '^peer|' "$pout" | head -n 1)"
  strict_record "$peer_report" "=peer" "mode:word:hold|send|read|late" \
    "sentHex:hex" "sentLen:nat" "recvHex:hex" "recvLen:nat" "eof:word:0|1"
  local base_mode="${mode%%:*}"
  [ "$(field "$peer_report" mode)" = "$base_mode" ] ||
    setup_error "$tag: the peer reported mode [$(field "$peer_report" mode)], expected [$base_mode]" \
      "peer report: [$peer_report]"
}

assert_eq() {
  local arm="$1" rec="$2" key="$3" want="$4" what="$5" got
  got="$(field "$rec" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$arm: $what (field $key=$got, want $want)" "record: $rec"
}

assert_ne() {
  local arm="$1" rec="$2" key="$3" other_key="$4" what="$5" got other
  got="$(field "$rec" "$key")"
  other="$(field "$rec" "$other_key")"
  [ "$got" != "$other" ] ||
    assertion_failed "$arm: $what (field $key=$got, field $other_key=$other)" "record: $rec"
}

assert_field_eq_field() {
  local arm="$1" rec="$2" key="$3" other_key="$4" what="$5" got other
  got="$(field "$rec" "$key")"
  other="$(field "$rec" "$other_key")"
  [ "$got" = "$other" ] ||
    assertion_failed "$arm: $what (field $key=$got, field $other_key=$other)" "record: $rec"
}

run_oo1() {
  capture_driver oo1 '^oz1\|case=OO1\|' hold '' '' OO1
  strict_record "$arm_record" "=oz1" "=case=OO1" \
    "ownerTid:nat" "ownerContTid:nat" "ownerWakeDelta:nat" "ownerBroadcastDelta:nat" \
    "ownerResumeCount:nat" "ownerValue:nat" "foreignTid:nat" "foreignContTid:nat" \
    "foreignWakeDelta:nat" "foreignBroadcastDelta:nat" "foreignResumeCount:nat" \
    "foreignValue:nat" "=done=1"
  local rec="$arm_record" arm="OO1"
  assert_eq "$arm" "$rec" ownerWakeDelta 0 "the owner-lane leaf settlement ran the installed carrier wake"
  assert_eq "$arm" "$rec" ownerBroadcastDelta 0 "the owner-lane leaf settlement counted a broadcast"
  assert_eq "$arm" "$rec" ownerResumeCount 1 "the owner leaf continuation did not run exactly once"
  assert_eq "$arm" "$rec" ownerValue 25 "the owner leaf resumed value was not the first 25"
  assert_field_eq_field "$arm" "$rec" ownerContTid ownerTid \
    "the owner leaf continuation did not run on the owner lane"
  assert_eq "$arm" "$rec" foreignWakeDelta 1 "the foreign leaf fallback did not run the installed wake once"
  assert_eq "$arm" "$rec" foreignResumeCount 1 "the foreign leaf continuation did not run exactly once"
  assert_eq "$arm" "$rec" foreignValue 26 "the foreign leaf resumed value was not the first 26"
  assert_field_eq_field "$arm" "$rec" foreignContTid ownerTid \
    "the foreign leaf continuation did not run on the owner lane"
  assert_ne "$arm" "$rec" foreignTid ownerTid \
    "the foreign leaf settlement did not run on a distinct thread"
  printf 'owner-origin-commit-contract|OO1|ownerWakeDelta=0|foreignWakeDelta=1|ok=1\n'
}

arm_peer_mode() {
  case "$1" in
    recvQueryOwner) printf 'send:6f7a3031' ;;
    recvWithOwner) printf 'send:6f7a3032' ;;
    recvAsyncOwner) printf 'send:6f7a3034' ;;
    sendAsyncOwner) printf 'read:6f7a2d7478' ;;
    recvAsyncCancelForeign) printf 'late:6f7a3035' ;;
    *) printf 'hold' ;;
  esac
}

check_arm() {
  local arm="$1" rec="$2" peer="$3"
  local -a specs=("=oz2" "=case=OO2" "=arm=$arm")
  case "$arm" in
    awaitLeafFirstWins | awaitOpOwner | commitStartOwner | commitStart2Owner)
      specs+=("ownerTid:nat" "contTid:nat" "wakeDelta:nat" "broadcastDelta:nat" \
        "resumeCount:nat" "value:nat")
      ;;
    awaitOpForeign)
      specs+=("foreignTid:nat" "ownerTid:nat" "contTid:nat" "wakeDelta:nat" \
        "resumeCount:nat" "value:nat")
      ;;
    placeOnOwner | placeOnSibling)
      specs+=("ownerTid:nat" "bodyTid:nat" "contTid:nat" "wakeDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error" "value:nat")
      ;;
    sleepOwnerClock)
      specs+=("ownerTid:nat" "contTid:nat" "wakeDelta:nat" "broadcastDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error")
      ;;
    sleepForeignClock | recvWithForeignTimer)
      specs+=("fireTid:nat" "ownerTid:nat" "contTid:nat" "wakeDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error")
      ;;
    awaitChildOwner)
      specs+=("ownerTid:nat" "contTid:nat" "wakeDelta:nat" "broadcastDelta:nat" "value:nat")
      ;;
    recvQueryOwner | recvWithOwner | recvAsyncOwner)
      specs+=("ownerTid:nat" "contTid:nat" "wakeDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error" "bytesLen:nat" "bytesHex:hex")
      ;;
    recvAsyncCancelForeign)
      specs+=("cancelTid:nat" "ownerTid:nat" "contTid:nat" "wakeDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error" "count:nat")
      ;;
    sendAsyncOwner)
      specs+=("ownerTid:nat" "contTid:nat" "wakeDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error")
      ;;
    startWatcherDifferential)
      specs+=("ownerTid:nat" "contTid:nat" "controlDelta:nat" "totalDelta:nat" \
        "watcherDelta:nat" "settlement:word:completed|failed|cancelled" "value:nat")
      ;;
    postCloseAdmittedOwner)
      specs+=("ownerTid:nat" "oldResumeWake:nat" "closedSeen:nat" "secondTid:nat" \
        "secondWakeDelta:nat" "secondValue:nat" "secondCount:nat" \
        "foreignReg:word:none|some" "foreignCommit:word:accepted|refused" \
        "foreignWakeDelta:nat")
      ;;
  esac
  specs+=("=done=1")
  strict_record "$rec" "${specs[@]}"

  case "$arm" in
    awaitLeafFirstWins)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner awaitLeaf settlement ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the owner awaitLeaf settlement counted a broadcast"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the awaitLeaf continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" resumeCount 1 "the awaitLeaf continuation did not run exactly once"
      assert_eq "$arm" "$rec" value 25 "the awaitLeaf first-wins value was not 25"
      ;;
    awaitOpOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner awaitOp commit ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the owner awaitOp commit counted a broadcast"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the awaitOp continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" resumeCount 1 "the awaitOp continuation did not run exactly once"
      assert_eq "$arm" "$rec" value 7 "the awaitOp value was not 7"
      ;;
    awaitOpForeign)
      assert_eq "$arm" "$rec" wakeDelta 1 "the foreign awaitOp fallback did not run the installed wake once"
      assert_ne "$arm" "$rec" foreignTid ownerTid \
        "the foreign awaitOp completion did not run on a distinct thread"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the foreign awaitOp continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" resumeCount 1 "the foreign awaitOp continuation did not run exactly once"
      assert_eq "$arm" "$rec" value 7 "the foreign awaitOp value was not 7"
      ;;
    commitStartOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner commitStart commit ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the owner commitStart commit counted a broadcast"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the commitStart continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" resumeCount 1 "the commitStart continuation did not run exactly once"
      assert_eq "$arm" "$rec" value 9 "the commitStart value was not 9"
      ;;
    commitStart2Owner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner commitStart2 commit ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the owner commitStart2 commit counted a broadcast"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the commitStart2 continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" resumeCount 1 "the commitStart2 continuation did not run exactly once"
      assert_eq "$arm" "$rec" value 10 "the commitStart2 value was not 10"
      ;;
    placeOnOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner placeOn outcome commit ran the installed wake"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the placeOn continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result ok "the placeOn body did not complete ok"
      assert_eq "$arm" "$rec" value 11 "the placeOn body value was not 11"
      ;;
    placeOnSibling)
      assert_eq "$arm" "$rec" wakeDelta 1 "the sibling placeOn foreign fallback did not wake once"
      assert_ne "$arm" "$rec" bodyTid ownerTid "the sibling placeOn body did not run on another thread"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the sibling placeOn continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result ok "the sibling placeOn body did not complete ok"
      assert_eq "$arm" "$rec" value 12 "the sibling placeOn body value was not 12"
      ;;
    sleepOwnerClock)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner clock fire commit ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the owner clock fire commit counted a broadcast"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the owner sleep continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result ok "the owner sleep did not complete ok"
      ;;
    sleepForeignClock)
      assert_eq "$arm" "$rec" wakeDelta 1 "the foreign clock fire did not wake once"
      assert_ne "$arm" "$rec" fireTid ownerTid "the foreign clock fire did not run on another thread"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the foreign sleep continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result ok "the foreign sleep did not complete ok"
      ;;
    awaitChildOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner child await commit ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the owner child await commit counted a broadcast"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the child await continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" value 15 "the awaited child value was not 15"
      ;;
    recvQueryOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner recv? settlement ran the installed wake"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the recv? continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result data "the recv? result was not data"
      assert_eq "$arm" "$rec" bytesLen 4 "the recv? byte length was not 4"
      assert_eq "$arm" "$rec" bytesHex 6f7a3031 "the recv? bytes did not match the peer send"
      assert_eq "$arm" "$peer" sentHex 6f7a3031 "the peer did not send the fixed recv? request"
      assert_eq "$arm" "$peer" sentLen 4 "the peer send length was not 4"
      ;;
    recvWithOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner recvWith? settlement ran the installed wake"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the recvWith? continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result data "the recvWith? result was not data"
      assert_eq "$arm" "$rec" bytesLen 4 "the recvWith? byte length was not 4"
      assert_eq "$arm" "$rec" bytesHex 6f7a3032 "the recvWith? bytes did not match the peer send"
      assert_eq "$arm" "$peer" sentHex 6f7a3032 "the peer did not send the fixed recvWith? request"
      assert_eq "$arm" "$peer" sentLen 4 "the peer send length was not 4"
      ;;
    recvWithForeignTimer)
      assert_eq "$arm" "$rec" wakeDelta 1 "the foreign recvWith? timer fire did not wake once"
      assert_ne "$arm" "$rec" fireTid ownerTid "the foreign recvWith? timer fire did not run on another thread"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the recvWith? timer continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result deadline "the recvWith? timer outcome was not deadline"
      ;;
    recvAsyncOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner recvAsync settlement ran the installed wake"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the recvAsync continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result data "the recvAsync result was not data"
      assert_eq "$arm" "$rec" bytesLen 4 "the recvAsync byte length was not 4"
      assert_eq "$arm" "$rec" bytesHex 6f7a3034 "the recvAsync bytes did not match the peer send"
      assert_eq "$arm" "$peer" sentHex 6f7a3034 "the peer did not send the fixed recvAsync request"
      assert_eq "$arm" "$peer" sentLen 4 "the peer send length was not 4"
      ;;
    recvAsyncCancelForeign)
      assert_eq "$arm" "$rec" wakeDelta 1 "the foreign recvAsync cancellation did not wake once"
      assert_ne "$arm" "$rec" cancelTid ownerTid \
        "the recvAsync cancellation did not run on another thread"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the recvAsync cancellation continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result cancelled "the recvAsync cancellation outcome was not cancelled"
      assert_eq "$arm" "$rec" count 1 "the recvAsync cancellation settled more than once"
      ;;
    sendAsyncOwner)
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner sendAsync settlement ran the installed wake"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the sendAsync continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" result ok "the sendAsync result was not ok"
      assert_eq "$arm" "$peer" recvHex 6f7a2d7478 "the peer did not receive the fixed sendAsync payload"
      assert_eq "$arm" "$peer" recvLen 5 "the peer received length was not 5"
      ;;
    startWatcherDifferential)
      assert_eq "$arm" "$rec" watcherDelta 0 "the watcher settlement commit ran the installed wake"
      local control total watcher
      control="$(field "$rec" controlDelta)"
      total="$(field "$rec" totalDelta)"
      watcher="$(field "$rec" watcherDelta)"
      [ "$watcher" -eq "$((total - control))" ] ||
        assertion_failed "$arm: watcherDelta does not equal totalDelta - controlDelta" \
          "controlDelta=$control" "totalDelta=$total" "watcherDelta=$watcher" "record: $rec"
      assert_eq "$arm" "$rec" settlement completed "the started entry did not complete"
      assert_eq "$arm" "$rec" value 14 "the started entry value was not 14"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the started entry continuation did not run on the owner lane"
      ;;
    postCloseAdmittedOwner)
      assert_eq "$arm" "$rec" oldResumeWake 0 "the stale post-stop resume ran the installed wake"
      assert_eq "$arm" "$rec" closedSeen 1 "the stop's closed item did not deliver the closed error"
      assert_eq "$arm" "$rec" secondWakeDelta 0 \
        "the admitted post-close owner commit ran the installed wake"
      assert_eq "$arm" "$rec" secondValue 22 "the admitted post-close value was not 22"
      assert_eq "$arm" "$rec" secondCount 1 "the post-close continuation did not run exactly once"
      assert_field_eq_field "$arm" "$rec" secondTid ownerTid \
        "the admitted post-close registration did not run on the owner lane"
      assert_eq "$arm" "$rec" foreignReg none "the unregistered post-close register did not answer none"
      assert_eq "$arm" "$rec" foreignCommit refused \
        "the unregistered post-close stale commit did not answer refused"
      assert_eq "$arm" "$rec" foreignWakeDelta 0 \
        "the unregistered post-close controls ran the installed wake"
      ;;
  esac
}

run_oo2() {
  local -a arms=(
    awaitLeafFirstWins awaitOpOwner awaitOpForeign commitStartOwner commitStart2Owner
    placeOnOwner placeOnSibling sleepOwnerClock sleepForeignClock awaitChildOwner
    recvQueryOwner recvWithOwner recvWithForeignTimer recvAsyncOwner
    recvAsyncCancelForeign sendAsyncOwner startWatcherDifferential postCloseAdmittedOwner
  )
  local arm mode flag ack
  for arm in "${arms[@]}"; do
    mode="$(arm_peer_mode "$arm")"
    flag=""
    ack=""
    if [ "$arm" = "recvAsyncCancelForeign" ]; then
      flag="$tmp/$arm.flag"
      ack="$tmp/$arm.ack"
      rm -f "$flag" "$ack"
      command -v mkfifo >/dev/null 2>&1 ||
        setup_error "$arm: mkfifo is unavailable for the late-peer handshake"
      mkfifo "$ack" || setup_error "$arm: cannot create the late-peer handshake fifo" "$ack"
      capture_driver "$arm" "^oz2\|case=OO2\|arm=$arm\|" "$mode" "$flag" "$ack" \
        OO2 "$arm" "$flag" "$ack"
    else
      capture_driver "$arm" "^oz2\|case=OO2\|arm=$arm\|" "$mode" "" "" OO2 "$arm"
    fi
    check_arm "$arm" "$arm_record" "$peer_report"
  done
  printf 'owner-origin-commit-contract|OO2|arms=18|ok=1\n'
}

build_driver

case "$scenario" in
  OO1) run_oo1 ;;
  OO2) run_oo2 ;;
esac

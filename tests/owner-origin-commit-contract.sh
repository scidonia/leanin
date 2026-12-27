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
#   nix develop -c bash tests/owner-origin-commit-contract.sh OO3
#   nix develop -c bash tests/owner-origin-commit-contract.sh OO4
#   nix develop -c bash tests/owner-origin-commit-contract.sh OO4-base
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
# OO3: seven arms extend the contract to the owner-lane push fast path and raw delivery. Five bare-executor
# arms install a counting carrier wake and exercise a foreign push, a worker-1 push from lane 0, owner and
# foreign post-stop pushes, and an owner-lane push (the owner-lane push arm expects no wake). Two connection
# arms serve a loopback peer through the group route and exercise `PinnedConn.recvOnDeliverRoute` on the owner
# lane and `PinnedConn.recvTimeoutAfterSubmit` fired from the unregistered main thread; each prints one strict
# `oz3` record.
#
# OO4: nine arms drive bare two-worker executors through the additive per-worker wake seam
# (`Executor.setWorkerWake`, `Executor.wakeOwnerLanes`), the preserved public `Executor.setCarrierWake`
# fallback, foreign and owner-origin pushes and commits, owner-poll offers, and stop; each prints one strict
# `oz4` record. The OO4 caller is compiled only for OO4 so the OO1-OO3 caller keeps compiling on revisions
# without the seam.
#
# OO4-base: extracts the isolated base revision into a temporary tree, copies both contract files into it,
# builds `controls`, prints the absence-evidence, detector-validity-control and equivalent-exposure-check
# role records, and exits 3.
#
# Exit: 0 when the selected scenario's record satisfies every stated relation; 1 when the scenario's own
# relation fails; 2 on a setup error (build, compile, link, caller, peer, watchdog, or absent/repeated/
# malformed record), including the OO4 caller compile on a tree without the additive seam; 3 only for the
# OO4-base base-observation role records.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_OWNER_ORIGIN_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_OWNER_ORIGIN_BUILD_WATCHDOG:-1800}"
readonly base_commit="260dfda1988fcfa342b0ff178bab494389675663"

case "$scenario" in
  OO1 | OO2 | OO3 | OO4 | OO4-base) ;;
  *)
    printf 'setup error: usage: %s OO1|OO2|OO3|OO4|OO4-base\n' "$0" >&2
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
import LeanIn.Sched.LaneProvenance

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

private def pinnedIO {α : Type} (act : IO α) : Runtime.Pinned α :=
  Runtime.Pinned.awaitShared
    (Runtime.Shared.ofEAsync
      (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)))

private def admissionWord : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

private def someWord {α : Type} : Option α → String
  | some _ => "some"
  | none   => "none"

private def takenFields {α : Type} [Inhabited α] (o : Option α) : String × α :=
  match o with
  | some v => ("some", v)
  | none   => ("none", Inhabited.default)

private def rawOutcome (r : Except IO.Error (Option ByteArray)) : String × Nat × String :=
  match r with
  | .ok (some d) => ("data", d.size, hexBytes d)
  | .ok none     => ("eof", 0, "")
  | .error _     => ("error", 0, "")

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
      route.awaitOp ({} : LeanIn.Task.Local) (Runtime.sharedPush e) op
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
      route.awaitOp ({} : LeanIn.Task.Local) (Runtime.sharedPush e) op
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

private def runOO3ForeignPush : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 1
  let counter ← IO.mkRef (0 : Nat)
  let tid ← tidNow
  e.setCarrierWake (do counter.modify (· + 1))
  let before ← counter.get
  let snapBefore ← e.snapshot
  let adm ← e.tryPushPinnedRaw 0 (32 : Nat)
  let after ← counter.get
  let snapAfter ← e.snapshot
  let (taken, takenValue) := takenFields (← e.takePinned 0)
  let takenAgain := someWord (← e.takePinned 0)
  say (s!"oz3|case=OO3|arm=foreignPush|tid={tid}|admission={admissionWord adm}" ++
    s!"|wakeDelta={after - before}|broadcastDelta={snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts}" ++
    s!"|taken={taken}|takenValue={takenValue}|takenAgain={takenAgain}|done=1")
  return 0

private def runOO3OwnerSibling : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let counter ← IO.mkRef (0 : Nat)
  e.setCarrierWake (do counter.modify (· + 1))
  let (tid, adm, wakeDelta, broadcastDelta) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let tid ← tidNow
      let before ← counter.get
      let snapBefore ← e.snapshot
      let adm ← e.tryPushPinnedRaw 1 (35 : Nat)
      let after ← counter.get
      let snapAfter ← e.snapshot
      pure (tid, adm, after - before,
        snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts)
  let (taken, takenValue) := takenFields (← e.takePinned 1)
  let takenAgain := someWord (← e.takePinned 1)
  let lane0Taken := someWord (← e.takePinned 0)
  say (s!"oz3|case=OO3|arm=ownerSibling|tid={tid}|admission={admissionWord adm}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}|taken={taken}" ++
    s!"|takenValue={takenValue}|takenAgain={takenAgain}|lane0Taken={lane0Taken}|done=1")
  return 0

private def runOO3PostStop (armName : String) (ownerBound : Bool) : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 1
  e.stop
  let counter ← IO.mkRef (0 : Nat)
  e.setCarrierWake (do counter.modify (· + 1))
  let push : IO (Nat × Sched.Executor.PinnedAdmission × Nat × Nat) := do
    let tid ← tidNow
    let before ← counter.get
    let snapBefore ← e.snapshot
    let adm ← e.tryPushPinnedRaw 0 (33 : Nat)
    let after ← counter.get
    let snapAfter ← e.snapshot
    pure (tid, adm, after - before,
      snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts)
  let (tid, adm, wakeDelta, broadcastDelta) ←
    if ownerBound then
      LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 push
    else push
  let (taken, takenValue) := takenFields (← e.takePinned 0)
  let takenAgain := someWord (← e.takePinned 0)
  say (s!"oz3|case=OO3|arm={armName}|tid={tid}|admission={admissionWord adm}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}|taken={taken}" ++
    s!"|takenValue={takenValue}|takenAgain={takenAgain}|done=1")
  return 0

private def runOO3OwnerPush : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 1
  let counter ← IO.mkRef (0 : Nat)
  e.setCarrierWake (do counter.modify (· + 1))
  let (tid, adm, wakeDelta, broadcastDelta) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let tid ← tidNow
      let before ← counter.get
      let snapBefore ← e.snapshot
      let adm ← e.tryPushPinnedRaw 0 (31 : Nat)
      let after ← counter.get
      let snapAfter ← e.snapshot
      pure (tid, adm, after - before,
        snapAfter.pinnedBroadcasts - snapBefore.pinnedBroadcasts)
  let (taken, takenValue) := takenFields (← e.takePinned 0)
  let takenAgain := someWord (← e.takePinned 0)
  say (s!"oz3|case=OO3|arm=ownerPush|tid={tid}|admission={admissionWord adm}" ++
    s!"|wakeDelta={wakeDelta}|broadcastDelta={broadcastDelta}|taken={taken}" ++
    s!"|takenValue={takenValue}|takenAgain={takenAgain}|done=1")
  return 0

private def runOO3OwnerRawRead : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let beforeCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let bytesLenCell ← lockNew (none : Option Nat)
  let bytesHexCell ← lockNew (none : Option String)
  let countCell ← lockNew (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      resume (.value ())
      let ownerTid ← tidNow
      let before ← counter.get
      lockSet ownerTidCell (some ownerTid)
      lockSet beforeCell (some before))
    let res ← Runtime.Pinned.handle
      (do
        let d ← Runtime.PinnedConn.recvOnDeliverRoute pc (4096 : UInt64)
        pure (.ok d : Except IO.Error (Option ByteArray)))
      (fun err => pure (.error err : Except IO.Error (Option ByteArray)))
    let after ← pinnedIO counter.get
    let contTid ← pinnedIO tidNow
    let (word, len, hex) := rawOutcome res
    pinnedIO do
      let before ← optNatDefault beforeCell
      lockSet wakeDeltaCell (some (after - before))
      lockSet contTidCell (some contTid)
      lockSet resultCell (some word)
      lockSet bytesLenCell (some len)
      lockSet bytesHexCell (some hex)
      let c ← optNatDefault countCell
      lockSet countCell (some (c + 1))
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
  let count ← optNatDefault countCell
  say (s!"oz3|case=OO3|arm=ownerRawRead|ownerTid={ownerTid}|contTid={contTid}" ++
    s!"|wakeDelta={wakeDelta}|result={result}|bytesLen={bytesLen}|bytesHex={bytesHex}" ++
    s!"|count={count}|done=1")
  return 0

private def runOO3ForeignRawTimer : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let counter ← IO.mkRef (0 : Nat)
  let fireTidCell ← lockNew (none : Option Nat)
  let ownerTidCell ← lockNew (none : Option Nat)
  let contTidCell ← lockNew (none : Option Nat)
  let wakeDeltaCell ← lockNew (none : Option Nat)
  let resultCell ← lockNew (none : Option String)
  let countCell ← lockNew (none : Option Nat)
  let fireCell ← lockNew (none : Option (IO Unit))
  let armedEv ← Event.new
  let releaseEv ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let ownerTid ← pinnedIO tidNow
    pinnedIO (lockSet ownerTidCell (some ownerTid))
    let schedule : Std.Time.Millisecond.Offset → LeanIn.Task.Cancel → IO Unit → IO Unit :=
      fun _ _ fire => do
        lockSet fireCell (some fire)
        Event.signal armedEv
    let res ← Runtime.Pinned.handle
      (do
        let r ← Runtime.PinnedConn.recvTimeoutAfterSubmit pc schedule
          (Std.Time.Millisecond.Offset.ofNat 1000) (4096 : UInt64)
        pure (.ok r : Except IO.Error (Option (Option ByteArray))))
      (fun err => pure (.error err : Except IO.Error (Option (Option ByteArray))))
    let _ ← pinnedIO (Event.wait releaseEv)
    let contTid ← pinnedIO tidNow
    let word := match res with
      | .ok none => "deadline"
      | .ok (some none) => "eof"
      | .ok (some (some _)) => "data"
      | .error _ => "error"
    pinnedIO do
      lockSet contTidCell (some contTid)
      lockSet resultCell (some word)
      let c ← optNatDefault countCell
      lockSet countCell (some (c + 1))
    pure ()
  let route ← startServing e 1 counter body
  say s!"ooo|ready=127.0.0.1:{route.port}"
  Event.wait armedEv
  let before ← counter.get
  let some fire ← lockGet fireCell
    | throw (IO.userError "owner-origin-commit-contract: the OO3 timer clock stored no fire closure")
  let ftid ← tidNow
  fire
  let after ← counter.get
  lockSet fireTidCell (some ftid)
  lockSet wakeDeltaCell (some (after - before))
  Event.signal releaseEv
  let _ ← IO.wait route.task
  let fireTid ← optNatDefault fireTidCell
  let ownerTid ← optNatDefault ownerTidCell
  let contTid ← optNatDefault contTidCell
  let wakeDelta ← optNatDefault wakeDeltaCell
  let result ← optStrDefault resultCell "error"
  let count ← optNatDefault countCell
  say (s!"oz3|case=OO3|arm=foreignRawTimer|fireTid={fireTid}|ownerTid={ownerTid}" ++
    s!"|contTid={contTid}|wakeDelta={wakeDelta}|result={result}|count={count}|done=1")
  return 0

private def runOO3Arm (arm : String) : IO UInt32 := do
  match arm with
  | "foreignPush" => runOO3ForeignPush
  | "ownerSibling" => runOO3OwnerSibling
  | "ownerPostStop" => runOO3PostStop "ownerPostStop" true
  | "foreignPostStop" => runOO3PostStop "foreignPostStop" false
  | "ownerRawRead" => runOO3OwnerRawRead
  | "foreignRawTimer" => runOO3ForeignRawTimer
  | "ownerPush" => runOO3OwnerPush
  | _ => throw (IO.userError s!"owner-origin-commit-contract: unknown arm {arm}")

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
  | "OO3" :: arm :: _ => runOO3Arm arm
  | _ =>
      say "ooo|usage=OO1|OO2|OO3"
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

oo4_helper_source() {
  cat >"$tmp/OO4Contract.lean" <<'LEAN'
module

import LeanIn.Sched.Executor
import LeanIn.Sched.LaneProvenance

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def wakeOf (r : IO.Ref Nat) : BaseIO Unit := do
  r.modify (· + 1)

private def admissionWord : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

private def optWord {α : Type} : Option α → String
  | some _ => "some"
  | none   => "none"

private def read2 (r0 r1 : IO.Ref Nat) : IO (Nat × Nat) := do
  pure (← r0.get, ← r1.get)

private def read3 (r0 r1 r2 : IO.Ref Nat) : IO (Nat × Nat × Nat) := do
  pure (← r0.get, ← r1.get, ← r2.get)

private def runOO4WorkerPush : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let w0 ← IO.mkRef (0 : Nat)
  let w1 ← IO.mkRef (0 : Nat)
  let prev0 ← e.setWorkerWake 0 (some (wakeOf w0))
  let prev1 ← e.setWorkerWake 1 (some (wakeOf w1))
  let (b0, b1) ← read2 w0 w1
  let pushAdm ← e.tryPushPinnedRaw 0 (41 : Nat)
  let (a0, a1) ← read2 w0 w1
  let pushTaken := optWord (← e.takePinned 0)
  let (ownerAdm, ownerW0, ownerW1) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let (ob0, ob1) ← read2 w0 w1
      let adm ← e.tryPushPinnedRaw 0 (42 : Nat)
      let (oa0, oa1) ← read2 w0 w1
      pure (adm, oa0 - ob0, oa1 - ob1)
  let ownerTaken := optWord (← e.takePinned 0)
  say (s!"oz4|case=OO4|arm=workerPush|prev0={optWord prev0}|prev1={optWord prev1}" ++
    s!"|pushAdmission={admissionWord pushAdm}|pushW0={a0 - b0}|pushW1={a1 - b1}" ++
    s!"|pushTaken={pushTaken}|ownerAdmission={admissionWord ownerAdm}" ++
    s!"|ownerW0={ownerW0}|ownerW1={ownerW1}|ownerTaken={ownerTaken}|done=1")
  return 0

private def runOO4WorkerCommit : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let w0 ← IO.mkRef (0 : Nat)
  let w1 ← IO.mkRef (0 : Nat)
  let _ ← e.setWorkerWake 0 (some (wakeOf w0))
  let _ ← e.setWorkerWake 1 (some (wakeOf w1))
  let os0 := e.ownerStop (e.workerId 0)
  let reg1? ← os0.register (43 : Nat)
  let id1 ← match reg1? with
    | some id => pure id
    | none => throw (IO.userError "OO4 workerCommit: foreign register returned none")
  let (b0, b1) ← read2 w0 w1
  let commitAdm ← os0.commitOwner id1 (43 : Nat)
  let (a0, a1) ← read2 w0 w1
  let commitTaken := optWord (← e.takePinned 0)
  let (ownerAdm, ownerW0, ownerW1) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let reg2? ← os0.register (44 : Nat)
      let id2 ← match reg2? with
        | some id => pure id
        | none => throw (IO.userError "OO4 workerCommit: owner register returned none")
      let (ob0, ob1) ← read2 w0 w1
      let adm ← os0.commitOwner id2 (44 : Nat)
      let (oa0, oa1) ← read2 w0 w1
      pure (adm, oa0 - ob0, oa1 - ob1)
  let ownerTaken := optWord (← e.takePinned 0)
  say (s!"oz4|case=OO4|arm=workerCommit|commitAdmission={admissionWord commitAdm}" ++
    s!"|commitW0={a0 - b0}|commitW1={a1 - b1}|commitTaken={commitTaken}" ++
    s!"|ownerAdmission={admissionWord ownerAdm}|ownerW0={ownerW0}|ownerW1={ownerW1}" ++
    s!"|ownerTaken={ownerTaken}|done=1")
  return 0

private def runOO4WorkerSibling : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let w0 ← IO.mkRef (0 : Nat)
  let w1 ← IO.mkRef (0 : Nat)
  let _ ← e.setWorkerWake 0 (some (wakeOf w0))
  let _ ← e.setWorkerWake 1 (some (wakeOf w1))
  let (pushAdm, pushW0, pushW1) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let (b0, b1) ← read2 w0 w1
      let adm ← e.tryPushPinnedRaw 1 (46 : Nat)
      let (a0, a1) ← read2 w0 w1
      pure (adm, a0 - b0, a1 - b1)
  let pushTaken := optWord (← e.takePinned 1)
  let (commitAdm, commitW0, commitW1) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let os1 := e.ownerStop (e.workerId 1)
      let reg? ← os1.register (47 : Nat)
      let id ← match reg? with
        | some id => pure id
        | none => throw (IO.userError "OO4 workerSibling: register returned none")
      let (b0, b1) ← read2 w0 w1
      let adm ← os1.commitOwner id (47 : Nat)
      let (a0, a1) ← read2 w0 w1
      pure (adm, a0 - b0, a1 - b1)
  let commitTaken := optWord (← e.takePinned 1)
  say (s!"oz4|case=OO4|arm=workerSibling|pushAdmission={admissionWord pushAdm}" ++
    s!"|pushW0={pushW0}|pushW1={pushW1}|pushTaken={pushTaken}" ++
    s!"|commitAdmission={admissionWord commitAdm}|commitW0={commitW0}|commitW1={commitW1}" ++
    s!"|commitTaken={commitTaken}|done=1")
  return 0

private def runOO4PollOffer : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let w0 ← IO.mkRef (0 : Nat)
  let w1 ← IO.mkRef (0 : Nat)
  let _ ← e.setWorkerWake 0 (some (wakeOf w0))
  let _ ← e.setWorkerWake 1 (some (wakeOf w1))
  let key ← e.beginOwnerPoll
  let (b0, b1) ← read2 w0 w1
  e.offerOwnerItem key (51 : Nat)
  let (a0, a1) ← read2 w0 w1
  let items ← e.endOwnerPoll key
  let itemsCount := items.length
  let itemsValue := match items with
    | x :: _ => x
    | [] => 0
  let (sb0, sb1) ← read2 w0 w1
  e.offerOwnerItem key (52 : Nat)
  let (sa0, sa1) ← read2 w0 w1
  let staleCount := (← e.snapshot).ownerPoll.length
  say (s!"oz4|case=OO4|arm=pollOffer|offerW0={a0 - b0}|offerW1={a1 - b1}" ++
    s!"|itemsCount={itemsCount}|itemsValue={itemsValue}" ++
    s!"|staleW0={sa0 - sb0}|staleW1={sa1 - sb1}|staleCount={staleCount}|done=1")
  return 0

private def runOO4WorkerStop : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let w0 ← IO.mkRef (0 : Nat)
  let w1 ← IO.mkRef (0 : Nat)
  let _ ← e.setWorkerWake 0 (some (wakeOf w0))
  let _ ← e.setWorkerWake 1 (some (wakeOf w1))
  let (b0, b1) ← read2 w0 w1
  e.stop
  let (a0, a1) ← read2 w0 w1
  say (s!"oz4|case=OO4|arm=workerStop|stopW0={a0 - b0}|stopW1={a1 - b1}|done=1")
  return 0

private def runOO4BothInstalled : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let w0 ← IO.mkRef (0 : Nat)
  let w1 ← IO.mkRef (0 : Nat)
  let c ← IO.mkRef (0 : Nat)
  let _ ← e.setWorkerWake 0 (some (wakeOf w0))
  let _ ← e.setWorkerWake 1 (some (wakeOf w1))
  e.setCarrierWake (wakeOf c)
  let (pb0, pb1, pb2) ← read3 w0 w1 c
  let pushAdm ← e.tryPushPinnedRaw 0 (61 : Nat)
  let (pa0, pa1, pa2) ← read3 w0 w1 c
  let pushTaken := optWord (← e.takePinned 0)
  let os0 := e.ownerStop (e.workerId 0)
  let reg1? ← os0.register (62 : Nat)
  let id1 ← match reg1? with
    | some id => pure id
    | none => throw (IO.userError "OO4 bothInstalled: foreign register returned none")
  let (cb0, cb1, cb2) ← read3 w0 w1 c
  let commitAdm ← os0.commitOwner id1 (62 : Nat)
  let (ca0, ca1, ca2) ← read3 w0 w1 c
  let commitTaken := optWord (← e.takePinned 0)
  let key ← e.beginOwnerPoll
  let (qb0, qb1, qb2) ← read3 w0 w1 c
  e.offerOwnerItem key (63 : Nat)
  let (qa0, qa1, qa2) ← read3 w0 w1 c
  let pollItems := (← e.endOwnerPoll key).length
  let (opAdm, opW0, opW1, opC) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let (r0, r1, r2) ← read3 w0 w1 c
      let adm ← e.tryPushPinnedRaw 0 (64 : Nat)
      let (s0, s1, s2) ← read3 w0 w1 c
      pure (adm, s0 - r0, s1 - r1, s2 - r2)
  let ownerPushTaken := optWord (← e.takePinned 0)
  let (ocAdm, ocW0, ocW1, ocC) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let reg2? ← os0.register (65 : Nat)
      let id2 ← match reg2? with
        | some id => pure id
        | none => throw (IO.userError "OO4 bothInstalled: owner register returned none")
      let (r0, r1, r2) ← read3 w0 w1 c
      let adm ← os0.commitOwner id2 (65 : Nat)
      let (s0, s1, s2) ← read3 w0 w1 c
      pure (adm, s0 - r0, s1 - r1, s2 - r2)
  let ownerCommitTaken := optWord (← e.takePinned 0)
  let (sb0, sb1, sb2) ← read3 w0 w1 c
  e.stop
  let (sa0, sa1, sa2) ← read3 w0 w1 c
  say (s!"oz4|case=OO4|arm=bothInstalled|pushW0={pa0 - pb0}|pushW1={pa1 - pb1}" ++
    s!"|pushC={pa2 - pb2}|pushAdmission={admissionWord pushAdm}|pushTaken={pushTaken}" ++
    s!"|commitW0={ca0 - cb0}|commitW1={ca1 - cb1}|commitC={ca2 - cb2}" ++
    s!"|commitAdmission={admissionWord commitAdm}|commitTaken={commitTaken}" ++
    s!"|pollW0={qa0 - qb0}|pollW1={qa1 - qb1}|pollC={qa2 - qb2}|pollItems={pollItems}" ++
    s!"|ownerPushW0={opW0}|ownerPushW1={opW1}|ownerPushC={opC}" ++
    s!"|ownerPushAdmission={admissionWord opAdm}|ownerPushTaken={ownerPushTaken}" ++
    s!"|ownerCommitW0={ocW0}|ownerCommitW1={ocW1}|ownerCommitC={ocC}" ++
    s!"|ownerCommitAdmission={admissionWord ocAdm}|ownerCommitTaken={ownerCommitTaken}" ++
    s!"|stopW0={sa0 - sb0}|stopW1={sa1 - sb1}|stopC={sa2 - sb2}|done=1")
  return 0

private def runOO4FallbackOnly : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let c ← IO.mkRef (0 : Nat)
  e.setCarrierWake (wakeOf c)
  let pb ← c.get
  let pushAdm ← e.tryPushPinnedRaw 0 (71 : Nat)
  let pa ← c.get
  let pushTaken := optWord (← e.takePinned 0)
  let os0 := e.ownerStop (e.workerId 0)
  let reg1? ← os0.register (72 : Nat)
  let id1 ← match reg1? with
    | some id => pure id
    | none => throw (IO.userError "OO4 fallbackOnly: foreign register returned none")
  let cb ← c.get
  let commitAdm ← os0.commitOwner id1 (72 : Nat)
  let ca ← c.get
  let commitTaken := optWord (← e.takePinned 0)
  let key ← e.beginOwnerPoll
  let qb ← c.get
  e.offerOwnerItem key (73 : Nat)
  let qa ← c.get
  let pollItems := (← e.endOwnerPoll key).length
  let (opAdm, opC) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let rb ← c.get
      let adm ← e.tryPushPinnedRaw 0 (74 : Nat)
      let ra ← c.get
      pure (adm, ra - rb)
  let ownerPushTaken := optWord (← e.takePinned 0)
  let (ocAdm, ocC) ←
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
      let reg2? ← os0.register (75 : Nat)
      let id2 ← match reg2? with
        | some id => pure id
        | none => throw (IO.userError "OO4 fallbackOnly: owner register returned none")
      let rb ← c.get
      let adm ← os0.commitOwner id2 (75 : Nat)
      let ra ← c.get
      pure (adm, ra - rb)
  let ownerCommitTaken := optWord (← e.takePinned 0)
  let sb ← c.get
  e.stop
  let sa ← c.get
  say (s!"oz4|case=OO4|arm=fallbackOnly|pushC={pa - pb}" ++
    s!"|pushAdmission={admissionWord pushAdm}|pushTaken={pushTaken}" ++
    s!"|commitC={ca - cb}|commitAdmission={admissionWord commitAdm}" ++
    s!"|commitTaken={commitTaken}|pollC={qa - qb}|pollItems={pollItems}" ++
    s!"|ownerPushC={opC}|ownerPushAdmission={admissionWord opAdm}" ++
    s!"|ownerPushTaken={ownerPushTaken}|ownerCommitC={ocC}" ++
    s!"|ownerCommitAdmission={admissionWord ocAdm}|ownerCommitTaken={ownerCommitTaken}" ++
    s!"|stopC={sa - sb}|done=1")
  return 0

private def runOO4SeamSetReturn : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let a ← IO.mkRef (0 : Nat)
  let b ← IO.mkRef (0 : Nat)
  let prev0 ← e.setWorkerWake 0 (some (wakeOf a))
  let prev2 ← e.setWorkerWake 2 (some (wakeOf b))
  let (ab0, bb0) ← read2 a b
  match prev2 with
  | some wake => wake
  | none => pure ()
  let (ab1, bb1) ← read2 a b
  let aAfterPrev2 := ab1 - ab0
  let bAfterPrev2 := bb1 - bb0
  let (pb0, pbb0) ← read2 a b
  let pushAdm ← e.tryPushPinnedRaw 0 (44 : Nat)
  let (pb1, pbb1) ← read2 a b
  let pushA := pb1 - pb0
  let pushB := pbb1 - pbb0
  let pushTaken := optWord (← e.takePinned 0)
  let prevClear ← e.setWorkerWake 0 none
  let (cb0, cbb0) ← read2 a b
  match prevClear with
  | some wake => wake
  | none => pure ()
  let (cb1, cbb1) ← read2 a b
  let clearB := cbb1 - cbb0
  let (qb0, qbb0) ← read2 a b
  let push2Adm ← e.tryPushPinnedRaw 0 (45 : Nat)
  let (qb1, qbb1) ← read2 a b
  let push2A := qb1 - qb0
  let push2B := qbb1 - qbb0
  let push2Taken := optWord (← e.takePinned 0)
  say (s!"oz4|case=OO4|arm=seamSetReturn|prev0={optWord prev0}|prev2={optWord prev2}" ++
    s!"|prevClear={optWord prevClear}|aAfterPrev2={aAfterPrev2}" ++
    s!"|bAfterPrev2={bAfterPrev2}|pushA={pushA}|pushB={pushB}" ++
    s!"|pushAdmission={admissionWord pushAdm}|pushTaken={pushTaken}" ++
    s!"|clearB={clearB}|push2A={push2A}|push2B={push2B}" ++
    s!"|push2Admission={admissionWord push2Adm}|push2Taken={push2Taken}|done=1")
  return 0

private def runOO4WakeLanesDirect : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let w0 ← IO.mkRef (0 : Nat)
  let w1 ← IO.mkRef (0 : Nat)
  let prev0 ← e.setWorkerWake 0 (some (wakeOf w0))
  let prev1 ← e.setWorkerWake 1 (some (wakeOf w1))
  let (f0b, f1b) ← read2 w0 w1
  e.wakeOwnerLanes
  let (f0a, f1a) ← read2 w0 w1
  let firstW0 := f0a - f0b
  let firstW1 := f1a - f1b
  let prev1Clear ← e.setWorkerWake 1 none
  let (s0b, s1b) ← read2 w0 w1
  e.wakeOwnerLanes
  let (s0a, s1a) ← read2 w0 w1
  let secondW0 := s0a - s0b
  let secondW1 := s1a - s1b
  let (pb0, pb1) ← read2 w0 w1
  match prev1Clear with
  | some wake => wake
  | none => pure ()
  let (pa0, pa1) ← read2 w0 w1
  let prevW1 := pa1 - pb1
  let prev0Clear ← e.setWorkerWake 0 none
  let (t0b, t1b) ← read2 w0 w1
  e.wakeOwnerLanes
  let (t0a, t1a) ← read2 w0 w1
  let thirdW0 := t0a - t0b
  let thirdW1 := t1a - t1b
  say (s!"oz4|case=OO4|arm=wakeLanesDirect|prev0={optWord prev0}" ++
    s!"|prev1={optWord prev1}|prev1Clear={optWord prev1Clear}" ++
    s!"|firstW0={firstW0}|firstW1={firstW1}|secondW0={secondW0}|secondW1={secondW1}" ++
    s!"|prevW1={prevW1}|thirdW0={thirdW0}|thirdW1={thirdW1}" ++
    s!"|prev0Clear={optWord prev0Clear}|done=1")
  return 0

private def runOO4Arm (arm : String) : IO UInt32 := do
  match arm with
  | "workerPush" => runOO4WorkerPush
  | "workerCommit" => runOO4WorkerCommit
  | "workerSibling" => runOO4WorkerSibling
  | "pollOffer" => runOO4PollOffer
  | "workerStop" => runOO4WorkerStop
  | "bothInstalled" => runOO4BothInstalled
  | "fallbackOnly" => runOO4FallbackOnly
  | "seamSetReturn" => runOO4SeamSetReturn
  | "wakeLanesDirect" => runOO4WakeLanesDirect
  | _ => throw (IO.userError s!"owner-origin-commit-contract: unknown OO4 arm {arm}")

public def main (args : List String) : IO UInt32 := do
  match args with
  | "OO4" :: arm :: _ => runOO4Arm arm
  | _ =>
      say "ooo|usage=OO4"
      return 2
LEAN
}

prepare_link_rsp() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor Sched/LaneProvenance; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
}

build_driver() {
  prepare_link_rsp
  helper_source
  peer_source
  bounded_build lake env lean --stdin -c "$tmp/OwnerOriginContract.c" \
    <"$tmp/OwnerOriginContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/OwnerOriginContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/ownerOrigin" "$tmp/OwnerOriginContract.c" "@$tmp/link.rsp" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/ownerOrigin" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/ownerOrigin"
}

build_oo4_driver() {
  prepare_link_rsp
  oo4_helper_source
  if ! bounded_build lake env lean --stdin -c "$tmp/OO4Contract.c" \
      <"$tmp/OO4Contract.lean" >"$tmp/oo4-lean.log" 2>&1; then
    if grep -Eq 'setWorkerWake|wakeOwnerLanes|wakeOwnerLanesMatches' "$tmp/oo4-lean.log"; then
      setup_error "the OO4 caller did not compile: the additive per-worker wake seam (Executor.setWorkerWake / Executor.wakeOwnerLanes) is absent from this tree; use OO4-base for the base observation" \
        "$(tail -n 40 "$tmp/oo4-lean.log")"
    else
      setup_error "the OO4 caller did not compile (run OO4-base for a tree without the additive per-worker wake seam)" \
        "$(tail -n 60 "$tmp/oo4-lean.log")"
    fi
  fi
  [ -s "$tmp/OO4Contract.c" ] || setup_error "the OO4 caller produced no C output"
  bounded_build lake env leanc -o "$tmp/ownerOriginOO4" "$tmp/OO4Contract.c" "@$tmp/link.rsp" \
    >"$tmp/oo4-link.log" 2>&1 ||
    setup_error "the OO4 caller did not link" "$(tail -n 40 "$tmp/oo4-link.log")"
  [ -x "$tmp/ownerOriginOO4" ] || setup_error "the OO4 caller was not produced"
  driver="$tmp/ownerOriginOO4"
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

capture_bare_driver() {
  local tag="$1" prefix="$2"
  shift 2
  local log="$tmp/$tag.log" err="$tmp/$tag.err"
  : >"$log"
  : >"$err"
  timeout -k 5 "$watchdog" env \
    LD_LIBRARY_PATH="$repo_root/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$driver" "$@" >"$log" 2>"$err" &
  driver_pid=$!
  local drc=0
  wait "$driver_pid"
  drc=$?
  driver_pid=""
  [ "$drc" -ne 124 ] ||
    setup_error "$tag: the caller did not finish within ${watchdog}s" \
      "output: $(head -n 8 "$log" | tr '\n' ' ')" "stderr: $(tail -n 10 "$err" | tr '\n' ' ')"
  [ "$drc" -eq 0 ] ||
    setup_error "$tag: the caller exited $drc" \
      "output: $(tail -n 10 "$log" | tr '\n' ' ')" "stderr: $(tail -n 10 "$err" | tr '\n' ' ')"
  [ ! -s "$err" ] ||
    setup_error "$tag: the caller wrote to stderr" "$(tail -n 10 "$err" | tr '\n' ' ')"
  local -a records=()
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    if printf '%s\n' "$line" | grep -Eq "$prefix"; then
      records+=("$line")
    else
      setup_error "$tag: unrecognized caller output line" "line: [$line]"
    fi
  done <"$log"
  [ "${#records[@]}" -eq 1 ] ||
    setup_error "$tag: expected exactly one record, found ${#records[@]}" \
      "output: $(tail -n 8 "$log" | tr '\n' ' ')"
  arm_record="${records[0]}"
  peer_report=""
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

check_oo3_arm() {
  local arm="$1" rec="$2" peer="$3"
  local -a specs=("=oz3" "=case=OO3" "=arm=$arm")
  case "$arm" in
    foreignPush | ownerPostStop | foreignPostStop | ownerPush)
      specs+=("tid:nat" "admission:word:accepted|refused" "wakeDelta:nat" \
        "broadcastDelta:nat" "taken:word:some|none" "takenValue:nat" \
        "takenAgain:word:some|none")
      ;;
    ownerSibling)
      specs+=("tid:nat" "admission:word:accepted|refused" "wakeDelta:nat" \
        "broadcastDelta:nat" "taken:word:some|none" "takenValue:nat" \
        "takenAgain:word:some|none" "lane0Taken:word:some|none")
      ;;
    ownerRawRead)
      specs+=("ownerTid:nat" "contTid:nat" "wakeDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error" \
        "bytesLen:nat" "bytesHex:hex" "count:nat")
      ;;
    foreignRawTimer)
      specs+=("fireTid:nat" "ownerTid:nat" "contTid:nat" "wakeDelta:nat" \
        "result:word:ok|data|deadline|cancelled|eof|error" "count:nat")
      ;;
  esac
  specs+=("=done=1")
  strict_record "$rec" "${specs[@]}"

  case "$arm" in
    foreignPush)
      assert_eq "$arm" "$rec" admission accepted "the foreign push was not accepted"
      assert_eq "$arm" "$rec" wakeDelta 1 "the foreign push did not run the installed wake once"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the foreign push counted a broadcast with no parked waiter"
      assert_eq "$arm" "$rec" taken some "the foreign push did not place the item on the lane"
      assert_eq "$arm" "$rec" takenValue 32 "the foreign push item was not 32"
      assert_eq "$arm" "$rec" takenAgain none "the foreign push placed a second item"
      ;;
    ownerSibling)
      assert_eq "$arm" "$rec" admission accepted "the sibling push was not accepted"
      assert_eq "$arm" "$rec" wakeDelta 1 "the sibling push did not run the installed wake once"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the sibling push counted a broadcast with no parked waiter"
      assert_eq "$arm" "$rec" taken some "the sibling push did not place the item on worker 1's lane"
      assert_eq "$arm" "$rec" takenValue 35 "the sibling push item was not 35"
      assert_eq "$arm" "$rec" takenAgain none "the sibling push placed a second item on worker 1's lane"
      assert_eq "$arm" "$rec" lane0Taken none "the sibling push placed an item on worker 0's lane"
      ;;
    ownerPostStop | foreignPostStop)
      assert_eq "$arm" "$rec" admission refused "the post-stop push was not refused"
      assert_eq "$arm" "$rec" wakeDelta 0 "the refused post-stop push ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the refused post-stop push counted a broadcast"
      assert_eq "$arm" "$rec" taken none "the refused post-stop push appended an item"
      assert_eq "$arm" "$rec" takenValue 0 "the refused post-stop push reported a taken value"
      assert_eq "$arm" "$rec" takenAgain none "the refused post-stop push appended a second item"
      ;;
    ownerRawRead)
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the raw receive continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner raw receive ran the installed carrier wake"
      assert_eq "$arm" "$rec" result data "the owner raw receive result was not data"
      assert_eq "$arm" "$rec" bytesLen 4 "the owner raw receive byte length was not 4"
      assert_eq "$arm" "$rec" bytesHex 6f7a3231 "the owner raw receive bytes did not match the peer send"
      assert_eq "$arm" "$rec" count 1 "the owner raw receive settled more than once"
      assert_eq "$arm" "$peer" sentHex 6f7a3231 "the peer did not send the fixed owner raw read bytes"
      assert_eq "$arm" "$peer" sentLen 4 "the peer send length was not 4"
      ;;
    foreignRawTimer)
      assert_ne "$arm" "$rec" fireTid ownerTid "the timer fire did not run on an unregistered thread"
      assert_field_eq_field "$arm" "$rec" contTid ownerTid \
        "the timer continuation did not run on the owner lane"
      assert_eq "$arm" "$rec" wakeDelta 1 "the foreign timer completion did not run the installed wake once"
      assert_eq "$arm" "$rec" result deadline "the timer outcome was not deadline"
      assert_eq "$arm" "$rec" count 1 "the timer continuation did not run exactly once"
      ;;
    ownerPush)
      assert_eq "$arm" "$rec" admission accepted "the owner-lane push was not accepted"
      assert_eq "$arm" "$rec" wakeDelta 0 "the owner-lane push ran the installed wake"
      assert_eq "$arm" "$rec" broadcastDelta 0 "the owner-lane push counted a broadcast with no parked waiter"
      assert_eq "$arm" "$rec" taken some "the owner-lane push did not place the item on the lane"
      assert_eq "$arm" "$rec" takenValue 31 "the owner-lane push item was not 31"
      assert_eq "$arm" "$rec" takenAgain none "the owner-lane push placed a second item"
      ;;
  esac
}

run_oo3() {
  local -a arms=(
    foreignPush ownerSibling ownerPostStop foreignPostStop ownerRawRead foreignRawTimer ownerPush
  )
  local arm
  for arm in "${arms[@]}"; do
    case "$arm" in
      ownerRawRead)
        capture_driver "$arm" "^oz3\|case=OO3\|arm=$arm\|" "send:6f7a3231" "" "" OO3 "$arm"
        check_oo3_arm "$arm" "$arm_record" "$peer_report"
        ;;
      foreignRawTimer)
        capture_driver "$arm" "^oz3\|case=OO3\|arm=$arm\|" "hold" "" "" OO3 "$arm"
        check_oo3_arm "$arm" "$arm_record" "$peer_report"
        ;;
      *)
        capture_bare_driver "$arm" "^oz3\|case=OO3\|arm=$arm\|" OO3 "$arm"
        check_oo3_arm "$arm" "$arm_record" ""
        ;;
    esac
  done
  printf 'owner-origin-commit-contract|OO3|arms=7|ok=1\n'
}

check_oo4_arm() {
  local arm="$1" rec="$2"
  local -a specs=("=oz4" "=case=OO4" "=arm=$arm")
  local wprev="word:none|some"
  local wadm="word:accepted|refused"
  local wtaken="word:some|none"
  case "$arm" in
    workerPush)
      specs+=("prev0:$wprev" "prev1:$wprev" "pushAdmission:$wadm" "pushW0:nat" \
        "pushW1:nat" "pushTaken:$wtaken" "ownerAdmission:$wadm" "ownerW0:nat" \
        "ownerW1:nat" "ownerTaken:$wtaken")
      ;;
    workerCommit)
      specs+=("commitAdmission:$wadm" "commitW0:nat" "commitW1:nat" \
        "commitTaken:$wtaken" "ownerAdmission:$wadm" "ownerW0:nat" \
        "ownerW1:nat" "ownerTaken:$wtaken")
      ;;
    workerSibling)
      specs+=("pushAdmission:$wadm" "pushW0:nat" "pushW1:nat" "pushTaken:$wtaken" \
        "commitAdmission:$wadm" "commitW0:nat" "commitW1:nat" "commitTaken:$wtaken")
      ;;
    pollOffer)
      specs+=("offerW0:nat" "offerW1:nat" "itemsCount:nat" "itemsValue:nat" \
        "staleW0:nat" "staleW1:nat" "staleCount:nat")
      ;;
    workerStop)
      specs+=("stopW0:nat" "stopW1:nat")
      ;;
    bothInstalled)
      specs+=("pushW0:nat" "pushW1:nat" "pushC:nat" "pushAdmission:$wadm" \
        "pushTaken:$wtaken" "commitW0:nat" "commitW1:nat" "commitC:nat" \
        "commitAdmission:$wadm" "commitTaken:$wtaken" "pollW0:nat" "pollW1:nat" \
        "pollC:nat" "pollItems:nat" "ownerPushW0:nat" "ownerPushW1:nat" \
        "ownerPushC:nat" "ownerPushAdmission:$wadm" "ownerPushTaken:$wtaken" \
        "ownerCommitW0:nat" "ownerCommitW1:nat" "ownerCommitC:nat" \
        "ownerCommitAdmission:$wadm" "ownerCommitTaken:$wtaken" "stopW0:nat" \
        "stopW1:nat" "stopC:nat")
      ;;
    fallbackOnly)
      specs+=("pushC:nat" "pushAdmission:$wadm" "pushTaken:$wtaken" "commitC:nat" \
        "commitAdmission:$wadm" "commitTaken:$wtaken" "pollC:nat" "pollItems:nat" \
        "ownerPushC:nat" "ownerPushAdmission:$wadm" "ownerPushTaken:$wtaken" \
        "ownerCommitC:nat" "ownerCommitAdmission:$wadm" "ownerCommitTaken:$wtaken" \
        "stopC:nat")
      ;;
    seamSetReturn)
      specs+=("prev0:$wprev" "prev2:$wprev" "prevClear:$wprev" "aAfterPrev2:nat" \
        "bAfterPrev2:nat" "pushA:nat" "pushB:nat" "pushAdmission:$wadm" \
        "pushTaken:$wtaken" "clearB:nat" "push2A:nat" "push2B:nat" \
        "push2Admission:$wadm" "push2Taken:$wtaken")
      ;;
    wakeLanesDirect)
      specs+=("prev0:$wprev" "prev1:$wprev" "prev1Clear:$wprev" "firstW0:nat" \
        "firstW1:nat" "secondW0:nat" "secondW1:nat" "prevW1:nat" \
        "thirdW0:nat" "thirdW1:nat" "prev0Clear:$wprev")
      ;;
  esac
  specs+=("=done=1")
  strict_record "$rec" "${specs[@]}"

  case "$arm" in
    workerPush)
      assert_eq "$arm" "$rec" prev0 none "the first worker wake slot was not initially empty"
      assert_eq "$arm" "$rec" prev1 none "the second worker wake slot was not initially empty"
      assert_eq "$arm" "$rec" pushAdmission accepted "the foreign worker-0 push was not accepted"
      assert_eq "$arm" "$rec" pushW0 1 "the foreign worker-0 push did not run worker 0's wake once"
      assert_eq "$arm" "$rec" pushW1 0 "the foreign worker-0 push ran worker 1's wake"
      assert_eq "$arm" "$rec" pushTaken some "the foreign worker-0 push did not enqueue the item"
      assert_eq "$arm" "$rec" ownerAdmission accepted "the owner worker-0 push was not accepted"
      assert_eq "$arm" "$rec" ownerW0 0 "the owner worker-0 push ran worker 0's wake"
      assert_eq "$arm" "$rec" ownerW1 0 "the owner worker-0 push ran worker 1's wake"
      assert_eq "$arm" "$rec" ownerTaken some "the owner worker-0 push did not enqueue the item"
      ;;
    workerCommit)
      assert_eq "$arm" "$rec" commitAdmission accepted "the foreign worker-0 commit was not accepted"
      assert_eq "$arm" "$rec" commitW0 1 "the foreign worker-0 commit did not run worker 0's wake once"
      assert_eq "$arm" "$rec" commitW1 0 "the foreign worker-0 commit ran worker 1's wake"
      assert_eq "$arm" "$rec" commitTaken some "the foreign worker-0 commit did not enqueue the item"
      assert_eq "$arm" "$rec" ownerAdmission accepted "the owner worker-0 commit was not accepted"
      assert_eq "$arm" "$rec" ownerW0 0 "the owner worker-0 commit ran worker 0's wake"
      assert_eq "$arm" "$rec" ownerW1 0 "the owner worker-0 commit ran worker 1's wake"
      assert_eq "$arm" "$rec" ownerTaken some "the owner worker-0 commit did not enqueue the item"
      ;;
    workerSibling)
      assert_eq "$arm" "$rec" pushAdmission accepted "the lane-0 push to worker 1 was not accepted"
      assert_eq "$arm" "$rec" pushW0 0 "the lane-0 push to worker 1 ran worker 0's wake"
      assert_eq "$arm" "$rec" pushW1 1 "the lane-0 push to worker 1 did not run worker 1's wake once"
      assert_eq "$arm" "$rec" pushTaken some "the lane-0 push to worker 1 did not enqueue the item"
      assert_eq "$arm" "$rec" commitAdmission accepted "the lane-0 commit to worker 1 was not accepted"
      assert_eq "$arm" "$rec" commitW0 0 "the lane-0 commit to worker 1 ran worker 0's wake"
      assert_eq "$arm" "$rec" commitW1 1 "the lane-0 commit to worker 1 did not run worker 1's wake once"
      assert_eq "$arm" "$rec" commitTaken some "the lane-0 commit to worker 1 did not enqueue the item"
      ;;
    pollOffer)
      assert_eq "$arm" "$rec" offerW0 1 "the live owner-poll offer did not run worker 0's wake once"
      assert_eq "$arm" "$rec" offerW1 0 "the live owner-poll offer ran worker 1's wake"
      assert_eq "$arm" "$rec" itemsCount 1 "the live owner-poll session returned the wrong item count"
      assert_eq "$arm" "$rec" itemsValue 51 "the live owner-poll session returned the wrong item"
      assert_eq "$arm" "$rec" staleW0 0 "the stale owner-poll offer ran worker 0's wake"
      assert_eq "$arm" "$rec" staleW1 0 "the stale owner-poll offer ran worker 1's wake"
      assert_eq "$arm" "$rec" staleCount 0 "the stale owner-poll offer left a pending item"
      ;;
    workerStop)
      assert_eq "$arm" "$rec" stopW0 1 "stop did not run worker 0's wake once"
      assert_eq "$arm" "$rec" stopW1 1 "stop did not run worker 1's wake once"
      ;;
    bothInstalled)
      assert_eq "$arm" "$rec" pushW0 1 "the foreign push did not run worker 0's wake once"
      assert_eq "$arm" "$rec" pushW1 0 "the foreign push ran worker 1's wake"
      assert_eq "$arm" "$rec" pushC 1 "the foreign push did not run the carrier wake once"
      assert_eq "$arm" "$rec" pushAdmission accepted "the foreign push was not accepted"
      assert_eq "$arm" "$rec" pushTaken some "the foreign push did not enqueue the item"
      assert_eq "$arm" "$rec" commitW0 1 "the foreign commit did not run worker 0's wake once"
      assert_eq "$arm" "$rec" commitW1 0 "the foreign commit ran worker 1's wake"
      assert_eq "$arm" "$rec" commitC 1 "the foreign commit did not run the carrier wake once"
      assert_eq "$arm" "$rec" commitAdmission accepted "the foreign commit was not accepted"
      assert_eq "$arm" "$rec" commitTaken some "the foreign commit did not enqueue the item"
      assert_eq "$arm" "$rec" pollW0 1 "the owner-poll offer did not run worker 0's wake once"
      assert_eq "$arm" "$rec" pollW1 0 "the owner-poll offer ran worker 1's wake"
      assert_eq "$arm" "$rec" pollC 1 "the owner-poll offer did not run the carrier wake once"
      assert_eq "$arm" "$rec" pollItems 1 "the owner-poll session did not return its item"
      assert_eq "$arm" "$rec" ownerPushW0 0 "the owner push ran worker 0's wake"
      assert_eq "$arm" "$rec" ownerPushW1 0 "the owner push ran worker 1's wake"
      assert_eq "$arm" "$rec" ownerPushC 0 "the owner push ran the carrier wake"
      assert_eq "$arm" "$rec" ownerPushAdmission accepted "the owner push was not accepted"
      assert_eq "$arm" "$rec" ownerPushTaken some "the owner push did not enqueue the item"
      assert_eq "$arm" "$rec" ownerCommitW0 0 "the owner commit ran worker 0's wake"
      assert_eq "$arm" "$rec" ownerCommitW1 0 "the owner commit ran worker 1's wake"
      assert_eq "$arm" "$rec" ownerCommitC 0 "the owner commit ran the carrier wake"
      assert_eq "$arm" "$rec" ownerCommitAdmission accepted "the owner commit was not accepted"
      assert_eq "$arm" "$rec" ownerCommitTaken some "the owner commit did not enqueue the item"
      assert_eq "$arm" "$rec" stopW0 1 "stop did not run worker 0's wake once"
      assert_eq "$arm" "$rec" stopW1 1 "stop did not run worker 1's wake once"
      assert_eq "$arm" "$rec" stopC 1 "stop did not run the carrier wake once"
      ;;
    fallbackOnly)
      assert_eq "$arm" "$rec" pushC 1 "the foreign push did not run the carrier wake once"
      assert_eq "$arm" "$rec" pushAdmission accepted "the foreign push was not accepted"
      assert_eq "$arm" "$rec" pushTaken some "the foreign push did not enqueue the item"
      assert_eq "$arm" "$rec" commitC 1 "the foreign commit did not run the carrier wake once"
      assert_eq "$arm" "$rec" commitAdmission accepted "the foreign commit was not accepted"
      assert_eq "$arm" "$rec" commitTaken some "the foreign commit did not enqueue the item"
      assert_eq "$arm" "$rec" pollC 1 "the owner-poll offer did not run the carrier wake once"
      assert_eq "$arm" "$rec" pollItems 1 "the owner-poll session did not return its item"
      assert_eq "$arm" "$rec" ownerPushC 0 "the owner push ran the carrier wake"
      assert_eq "$arm" "$rec" ownerPushAdmission accepted "the owner push was not accepted"
      assert_eq "$arm" "$rec" ownerPushTaken some "the owner push did not enqueue the item"
      assert_eq "$arm" "$rec" ownerCommitC 0 "the owner commit ran the carrier wake"
      assert_eq "$arm" "$rec" ownerCommitAdmission accepted "the owner commit was not accepted"
      assert_eq "$arm" "$rec" ownerCommitTaken some "the owner commit did not enqueue the item"
      assert_eq "$arm" "$rec" stopC 1 "stop did not run the carrier wake once"
      ;;
    seamSetReturn)
      assert_eq "$arm" "$rec" prev0 none "the first setWorkerWake returned a previous wake"
      assert_eq "$arm" "$rec" prev2 some "the index-2 setWorkerWake did not return the aliased slot wake"
      assert_eq "$arm" "$rec" prevClear some "the clearing setWorkerWake did not return the previous wake"
      assert_eq "$arm" "$rec" aAfterPrev2 1 "invoking the returned wake did not run wake a once"
      assert_eq "$arm" "$rec" bAfterPrev2 0 "invoking the returned wake ran wake b"
      assert_eq "$arm" "$rec" pushA 0 "the foreign push ran the replaced wake a"
      assert_eq "$arm" "$rec" pushB 1 "the foreign push did not run the aliased wake b once"
      assert_eq "$arm" "$rec" pushAdmission accepted "the foreign push was not accepted"
      assert_eq "$arm" "$rec" pushTaken some "the foreign push did not enqueue the item"
      assert_eq "$arm" "$rec" clearB 1 "invoking the cleared wake did not run wake b once"
      assert_eq "$arm" "$rec" push2A 0 "the cleared-slot push ran wake a"
      assert_eq "$arm" "$rec" push2B 0 "the cleared-slot push ran wake b"
      assert_eq "$arm" "$rec" push2Admission accepted "the cleared-slot push was not accepted"
      assert_eq "$arm" "$rec" push2Taken some "the cleared-slot push did not enqueue the item"
      ;;
    wakeLanesDirect)
      assert_eq "$arm" "$rec" prev0 none "the first worker wake slot was not initially empty"
      assert_eq "$arm" "$rec" prev1 none "the second worker wake slot was not initially empty"
      assert_eq "$arm" "$rec" prev1Clear some "clearing worker 1's wake did not return the previous wake"
      assert_eq "$arm" "$rec" firstW0 1 "wakeOwnerLanes did not run worker 0's wake once"
      assert_eq "$arm" "$rec" firstW1 1 "wakeOwnerLanes did not run worker 1's wake once"
      assert_eq "$arm" "$rec" secondW0 1 "wakeOwnerLanes did not run worker 0's wake once after clearing worker 1"
      assert_eq "$arm" "$rec" secondW1 0 "wakeOwnerLanes ran the cleared worker 1 wake"
      assert_eq "$arm" "$rec" prevW1 1 "invoking the returned worker 1 wake did not run it once"
      assert_eq "$arm" "$rec" thirdW0 0 "wakeOwnerLanes ran the cleared worker 0 wake"
      assert_eq "$arm" "$rec" thirdW1 0 "wakeOwnerLanes ran the cleared worker 1 wake"
      assert_eq "$arm" "$rec" prev0Clear some "clearing worker 0's wake did not return the previous wake"
      ;;
  esac
}

run_oo4() {
  local -a arms=(
    workerPush workerCommit workerSibling pollOffer workerStop
    bothInstalled fallbackOnly seamSetReturn wakeLanesDirect
  )
  local arm
  for arm in "${arms[@]}"; do
    capture_bare_driver "$arm" "^oz4\|case=OO4\|arm=$arm\|" OO4 "$arm"
    check_oo4_arm "$arm" "$arm_record"
  done
  printf 'owner-origin-commit-contract|OO4|arms=9|ok=1\n'
}

count_leanin_matches() {
  local tree="$1" pattern="$2"
  grep -rE --include='*.lean' "\\b${pattern}\\b" "$tree/LeanIn" 2>/dev/null | wc -l | tr -d ' '
}

run_oo4_base() {
  git -C "$repo_root" cat-file -e "${base_commit}^{commit}" 2>/dev/null ||
    setup_error "base commit $base_commit is not available in this checkout"
  local base_tree="$tmp/base-tree"
  mkdir -p "$base_tree/tests" &&
    git -C "$repo_root" archive "$base_commit" | tar -x -C "$base_tree" ||
    setup_error "could not extract the isolated base tree at $base_commit"
  cp "$repo_root/tests/owner-origin-commit-contract.sh" \
    "$base_tree/tests/owner-origin-commit-contract.sh" ||
    setup_error "could not copy the contract script into the isolated base tree"
  cp "$repo_root/tests/owner-origin-commit-contract.md" \
    "$base_tree/tests/owner-origin-commit-contract.md" ||
    setup_error "could not copy the contract page into the isolated base tree"
  mkdir -p "$base_tree/.lake/packages" ||
    setup_error "cannot create the isolated base package directory"
  (cd "$base_tree" && bounded_build lake build controls) \
    >"$tmp/oo4-base-build.log" 2>&1 ||
    setup_error "the controls executable did not build in the isolated base tree" \
      "$(tail -n 40 "$tmp/oo4-base-build.log")"

  local absence_rc=0
  cat >"$tmp/oo4-base-absence.lean" <<'LEAN'
module

import LeanIn.Sched.Executor

#check LeanIn.Sched.Executor.setWorkerWake
#check LeanIn.Sched.Executor.wakeOwnerLanes
LEAN
  (cd "$base_tree" && bounded_build lake env lean --stdin -c "$tmp/oo4-base-absence.c" \
    <"$tmp/oo4-base-absence.lean" >"$tmp/oo4-base-absence.log" 2>&1) || absence_rc=$?
  [ "$absence_rc" -ne 124 ] ||
    setup_error "the absence compile probe did not finish before the build watchdog"
  [ "$absence_rc" -ne 0 ] ||
    setup_error "the absence compile probe accepted the new seam names at base"
  grep -Eiq 'unknown (identifier|constant)' "$tmp/oo4-base-absence.log" ||
    setup_error "the absence compile probe refused without an unknown-identifier diagnostic" \
      "$(tail -n 30 "$tmp/oo4-base-absence.log")"
  ! grep -Eiq 'unknown module|module not found|object file .* does not exist' "$tmp/oo4-base-absence.log" ||
    setup_error "the absence compile probe failed on a missing module rather than the absent names" \
      "$(tail -n 30 "$tmp/oo4-base-absence.log")"
  local m_setworkerwake m_wakeownerlanes m_workerwakes m_workerwakeslot m_runworkerwake
  m_setworkerwake="$(count_leanin_matches "$base_tree" setWorkerWake)"
  m_wakeownerlanes="$(count_leanin_matches "$base_tree" wakeOwnerLanes)"
  m_workerwakes="$(count_leanin_matches "$base_tree" workerWakes)"
  m_workerwakeslot="$(count_leanin_matches "$base_tree" workerWakeSlot)"
  m_runworkerwake="$(count_leanin_matches "$base_tree" runWorkerWake)"
  [ "$m_setworkerwake" -eq 0 ] || setup_error "the absence grep detector found setWorkerWake ($m_setworkerwake) at base"
  [ "$m_wakeownerlanes" -eq 0 ] || setup_error "the absence grep detector found wakeOwnerLanes ($m_wakeownerlanes) at base"
  [ "$m_workerwakes" -eq 0 ] || setup_error "the absence grep detector found workerWakes ($m_workerwakes) at base"
  [ "$m_workerwakeslot" -eq 0 ] || setup_error "the absence grep detector found workerWakeSlot ($m_workerwakeslot) at base"
  [ "$m_runworkerwake" -eq 0 ] || setup_error "the absence grep detector found runWorkerWake ($m_runworkerwake) at base"
  printf 'oz4|role=absence-evidence|baseCommit=%s|compileRefused=1|absenceDiagnosticUnknown=1|setWorkerWakeMatches=0|wakeOwnerLanesMatches=0|workerWakesMatches=0|workerWakeSlotMatches=0|runWorkerWakeMatches=0|done=1\n' \
    "$base_commit"

  cat >"$tmp/oo4-base-control.lean" <<'LEAN'
module

import LeanIn.Sched.Executor
import LeanIn.Sched.LaneProvenance
import LeanIn.Runtime.Basic

#check LeanIn.Sched.Executor.setCarrierWake
#check LeanIn.Sched.Executor.tryPushPinnedRaw
#check LeanIn.Sched.Executor.stop
#check LeanIn.Sched.Executor.takePinned
#check LeanIn.Sched.Executor.ownerStop
#check LeanIn.Sched.LaneProvenance.withLane
#check LeanIn.Runtime.wakeOwnerLoops
LEAN
  local control_rc=0
  (cd "$base_tree" && bounded_build lake env lean --stdin -c "$tmp/oo4-base-control.c" \
    <"$tmp/oo4-base-control.lean" >"$tmp/oo4-base-control.log" 2>&1) || control_rc=$?
  [ "$control_rc" -ne 124 ] ||
    setup_error "the detector-validity compile control did not finish before the build watchdog"
  [ "$control_rc" -eq 0 ] ||
    setup_error "the detector-validity compile control failed at base" \
      "$(tail -n 30 "$tmp/oo4-base-control.log")"
  local m_setcarrierwake m_trypushpinnedraw m_stop m_takepinned m_ownerstop m_withlane m_wakeownerloops
  m_setcarrierwake="$(count_leanin_matches "$base_tree" setCarrierWake)"
  m_trypushpinnedraw="$(count_leanin_matches "$base_tree" tryPushPinnedRaw)"
  m_stop="$(count_leanin_matches "$base_tree" stop)"
  m_takepinned="$(count_leanin_matches "$base_tree" takePinned)"
  m_ownerstop="$(count_leanin_matches "$base_tree" ownerStop)"
  m_withlane="$(count_leanin_matches "$base_tree" withLane)"
  m_wakeownerloops="$(count_leanin_matches "$base_tree" wakeOwnerLoops)"
  [ "$m_setcarrierwake" -gt 0 ] || setup_error "the detector-validity grep found no setCarrierWake at base"
  [ "$m_trypushpinnedraw" -gt 0 ] || setup_error "the detector-validity grep found no tryPushPinnedRaw at base"
  [ "$m_stop" -gt 0 ] || setup_error "the detector-validity grep found no stop at base"
  [ "$m_takepinned" -gt 0 ] || setup_error "the detector-validity grep found no takePinned at base"
  [ "$m_ownerstop" -gt 0 ] || setup_error "the detector-validity grep found no ownerStop at base"
  [ "$m_withlane" -gt 0 ] || setup_error "the detector-validity grep found no withLane at base"
  [ "$m_wakeownerloops" -gt 0 ] || setup_error "the detector-validity grep found no wakeOwnerLoops at base"
  printf 'oz4|role=detector-validity-control|baseCommit=%s|compileAccepted=1|setCarrierWakeMatches=%s|tryPushPinnedRawMatches=%s|stopMatches=%s|takePinnedMatches=%s|ownerStopMatches=%s|withLaneMatches=%s|wakeOwnerLoopsMatches=%s|done=1\n' \
    "$base_commit" "$m_setcarrierwake" "$m_trypushpinnedraw" "$m_stop" "$m_takepinned" "$m_ownerstop" \
    "$m_withlane" "$m_wakeownerloops"

  local m_carrierwake m_wakecarrierloops m_installownerwake m_new
  m_carrierwake="$(count_leanin_matches "$base_tree" carrierWake)"
  m_wakecarrierloops="$(count_leanin_matches "$base_tree" wakeCarrierLoops)"
  m_installownerwake="$(count_leanin_matches "$base_tree" installOwnerWake)"
  m_new=$((m_setworkerwake + m_wakeownerlanes + m_workerwakes + m_workerwakeslot + m_runworkerwake))
  [ "$m_carrierwake" -gt 0 ] || setup_error "the equivalent-exposure check found no carrierWake at base"
  [ "$m_wakecarrierloops" -gt 0 ] || setup_error "the equivalent-exposure check found no wakeCarrierLoops at base"
  [ "$m_installownerwake" -gt 0 ] || setup_error "the equivalent-exposure check found no installOwnerWake at base"
  [ "$m_new" -eq 0 ] ||
    setup_error "the equivalent-exposure check found $m_new per-worker wake seam names at base"
  printf 'oz4|role=equivalent-exposure-check|baseCommit=%s|carrierWakeMatches=%s|setCarrierWakeMatches=%s|wakeOwnerLoopsMatches=%s|wakeCarrierLoopsMatches=%s|installOwnerWakeMatches=%s|newNameMatches=0|done=1\n' \
    "$base_commit" "$m_carrierwake" "$m_setcarrierwake" "$m_wakeownerloops" "$m_wakecarrierloops" \
    "$m_installownerwake"
  return 3
}

case "$scenario" in
  OO1)
    build_driver
    run_oo1
    ;;
  OO2)
    build_driver
    run_oo2
    ;;
  OO3)
    build_driver
    run_oo3
    ;;
  OO4)
    build_oo4_driver
    run_oo4
    ;;
  OO4-base)
    run_oo4_base
    ;;
esac

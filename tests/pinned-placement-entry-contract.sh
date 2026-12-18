#!/usr/bin/env bash
#
# The public pinned-lane placement entry contract. See tests/pinned-placement-entry-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-placement-entry-contract.sh PE1
#
# PE1-PE13: the public entry to start a supplied `Runtime.Pinned` computation on a worker's pinned lane from an
# unpinned Task/EAsync or Shared step. The fixture builds `controls`, copies its link response, appends the
# runtime/task/executor objects a caller may need, compiles one temporary public-API caller against the tree it
# sits in with the established interpreter loader, and links it with the socket shim. Only PE3 uses one
# same-host raw loopback peer for the public shared serving route; PE13 runs with no listener, peer or socket.
#
# Exit: 0 when the selected scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup error
# (build, compile, link, run, watchdog, connection, missing/repeated/malformed record, or a control the fixture
# could not stage).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_PLACEMENT_ENTRY_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_PLACEMENT_ENTRY_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PE1 | PE2 | PE3 | PE4 | PE5 | PE6 | PE7 | PE8 | PE9 | PE10 | PE11 | PE12 | PE13) ;;
  *)
    printf 'setup error: usage: %s PE1|PE2|PE3|PE4|PE5|PE6|PE7|PE8|PE9|PE10|PE11|PE12|PE13\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-placement-entry-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-placement-entry-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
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
if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver=""
helper_pid=""
out=""

cleanup_helper() {
  if [ -n "$helper_pid" ] && kill -0 "$helper_pid" 2>/dev/null; then
    kill "$helper_pid" 2>/dev/null || true
    wait "$helper_pid" 2>/dev/null || true
  fi
  helper_pid=""
}
trap 'cleanup_helper; rm -rf "$tmp"' EXIT

caller_source() {
  cat >"$tmp/PinnedPlacementEntryContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

namespace PinnedPlacementEntryContract

/-- A one-shot event: a flag under a lock and a condition variable to park on. -/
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

/-- A first-wins tagged event: either of two progress tags wakes a waiting fixture. -/
private structure Gate where
  state : Std.Mutex (Option String)
  cv    : Std.Condvar

private def Gate.new : IO Gate := do
  return { state := ← Std.Mutex.new (none : Option String), cv := ← Std.Condvar.new }

private def Gate.signal (g : Gate) (tag : String) : IO Unit := do
  g.state.atomically do
    if (← get).isNone then set (some tag)
    g.cv.notifyAll

private def Gate.wait (g : Gate) : IO String := do
  g.state.atomicallyOnce g.cv (pred := do return (← get).isSome) (k := pure ())
  g.state.atomically do return ((← get).getD "none")

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def tidAt (tids : List Nat) (i : Nat) : String :=
  match listAt? tids i with
  | some t => toString t
  | none   => "none"

private def boolBit (b : Bool) : String := if b then "1" else "0"

private def carrierTids {cap : Nat} (c : Runtime.Carriers cap) : IO (List Nat) := do
  return ((← c.tids).map (fun t => t.toNat))

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

/-- The observed fields of one scenario, keyed by field name. Values are flattened so a record stays one line. -/
private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := (v.replace "|" "/").replace "\n" " "
  r.m.atomically do
    set ((k, clean) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def emitRecord (head : String) (r : Rec) (keys : List String) : IO Unit := do
  let mut line := head
  for k in keys do
    line := line ++ "|" ++ k ++ "=" ++ (← r.finding k)
  say line

private def refreshWorkerTid {cap : Nat} (r : Rec) (c : Runtime.Carriers cap)
    (key : String) (index : Nat) : IO Unit := do
  let tids ← carrierTids c
  r.put key (tidAt tids index)

/-- A public pinned-body IO observation: one IO action crossed through public `Shared.ofEAsync` and
`Pinned.awaitShared`, running on the owner lane. -/
private def pinnedIO {α : Type} (act : IO α) : Runtime.Pinned α :=
  Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)))

/-- A public body-side EAsync IO action. -/
private def eio {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

/-- The body step's public current-owner-lane observation. -/
private def pinnedLane? : Runtime.Pinned (Option (Sched.Executor.OwnerToken × Nat)) :=
  Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.currentOwnerLane?))

/-- A raw-throwing Async step used to exercise a raw body step throw (not a returned `.error`). -/
private def rawThrowAsync (msg : String) : LeanIn.Task.Async Unit :=
  ⟨fun _ _ => throw (IO.userError msg)⟩

/-- A public `Task.Join` await as an `Async` computation. -/
private def awaitJoinAsync {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

/-- A public `Task.Join` await inside a pinned body. -/
private def awaitJoinPinned {α : Type} (j : LeanIn.Task.Join α) : Runtime.Pinned α :=
  Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (LeanIn.Task.EAsync.ofAsync (awaitJoinAsync j)))

/-- Run one public synthetic-context Async step synchronously on the calling thread and capture its value. -/
private def runStepCapture {α : Type} (a : LeanIn.Task.Async α) (ctx : LeanIn.Task.Ctx) :
    IO (Option α) := do
  let cell ← Std.Mutex.new (none : Option α)
  a.step (fun v _ => cell.atomically do set (some v)) ctx
  cell.atomically do pure (← get)

/-- A Shared computation lifting one IO action, keeping its failure as the `Except` value. -/
private def sharedIO {α : Type} (act : IO α) : Runtime.Shared (Except IO.Error α) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act))

/-- A total Shared IO observation for fixture-owned safe IO actions. -/
private def sharedIOOr {α : Type} (act : IO α) (fallback : α) : Runtime.Shared α := do
  let r ← sharedIO act
  match r with
  | .ok v => pure v
  | .error _ => pure fallback

private def refusalName : Runtime.PinnedEntryRefusal → String
  | .noIdentity        => "noIdentity"
  | .wrongExecutor     => "wrongExecutor"
  | .unregisteredThread => "unregisteredThread"
  | .stoppedLane       => "stoppedLane"

private def cancelName : Runtime.PinnedEntryCancel → String
  | .requested   => "requested"
  | .alreadyDone => "alreadyDone"
  | .stopped     => "stopped"

private def settleTag {α : Type} : Runtime.PinnedEntrySettlement α → String
  | .completed _ => "completed"
  | .failed _    => "failed"
  | .cancelled _ => "cancelled"
  | .laneStopped => "laneStopped"

private def settleErr {α : Type} : Runtime.PinnedEntrySettlement α → String
  | .failed e    => errorText e
  | .cancelled e => errorText e
  | _            => "none"

private def finishCarriers {cap : Nat} (c : Runtime.Carriers cap) : IO Unit := do
  try
    Runtime.Carriers.stop c
  finally
    Runtime.Carriers.join c

/-- Start a pinned entry on the current lane and await its settlement, keeping start refusal aside. -/
private def startAwait {α : Type} (e : Sched.Executor LeanIn.Task.Item 256)
    (body : Runtime.Pinned α) :
    LeanIn.Task.Async (Except Runtime.PinnedEntryRefusal (Runtime.PinnedEntrySettlement α)) := do
  let r ← Runtime.Pinned.start e body
  match r with
  | .error ref => pure (.error ref)
  | .ok h =>
      let s ← Runtime.PinnedEntry.await h
      pure (.ok s)

private def advanceUntilFired (hc : Runtime.HarnessClock) : IO Bool :=
  let rec loop (n : Nat) : IO Bool :=
    match n with
    | 0 => pure false
    | n + 1 => do
        let fired ← Runtime.HarnessClock.advance hc
        if fired then pure true else loop n
  loop 1000000

private def waitClockPending (hc : Runtime.HarnessClock) : IO Bool :=
  let rec loop (n : Nat) : IO Bool :=
    match n with
    | 0 => pure false
    | n + 1 => do
        let p ← Runtime.HarnessClock.pending hc
        if p > 0 then pure true else loop n
  loop 1000000

/-- PE1: current-lane Task.EAsync start and await on worker 0's carrier. -/
private def runPE1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let bodyRuns ← Std.Mutex.new 0
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("callerTid", "none"), ("bodyTid", "none"), ("worker0Tid", worker0Tid),
    ("bodyRuns", "0"), ("bodyValue", "none"), ("value", "none"),
    ("settlement", "none"), ("error", "none")]
  let body : Runtime.Pinned String := do
    let tid ← pinnedIO tidNow
    let n ← pinnedIO (bodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let v := s!"pe1-body-{n}-{tid}"
    pinnedIO (do
      rec.put "bodyTid" (toString tid)
      rec.put "bodyValue" v)
    pure v
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (rec.put "callerTid" (toString ctid))
    let started ← Runtime.Pinned.start e body
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("refused:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "settlement" "completed"
              rec.put "value" v
          | .failed err =>
              rec.put "settlement" "failed"
              rec.put "error" ("failed:" ++ errorKind err ++ ":" ++ errorText err)
          | .cancelled err =>
              rec.put "settlement" "cancelled"
              rec.put "error" ("cancelled:" ++ errorText err)
          | .laneStopped =>
              rec.put "settlement" "laneStopped"
              rec.put "error" "laneStopped"
          let n ← bodyRuns.atomically do pure (← get)
          rec.put "bodyRuns" (toString n)
          Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe1" rec
    ["callerTid", "bodyTid", "worker0Tid", "bodyRuns", "bodyValue", "value", "settlement", "error"]
  return 0

/-- PE2: explicit-worker start and await from another worker (runFresh caller on worker 0, worker 1 carrier). -/
private def runPE2 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let tids ← carrierTids carriers
  let worker1Tid := tidAt tids 0
  let bodyRuns ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("callerTid", "none"), ("worker1Tid", worker1Tid), ("bodyTid", "none"),
    ("bodyRuns", "0"), ("bodyValue", "none"), ("value", "none"),
    ("settlement", "none"), ("error", "none")]
  let body : Runtime.Pinned String := do
    let _ ← pinnedIO (bodyRuns.atomically do modify (fun n => n + 1))
    let child ← Runtime.Pinned.spawn (pinnedIO (pure ()))
    let _ ← Runtime.Pinned.await child
    let tid ← pinnedIO tidNow
    let v := s!"pe2-body-{tid}"
    pinnedIO (do
      rec.put "bodyTid" (toString tid)
      rec.put "bodyValue" v)
    pure v
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (rec.put "callerTid" (toString ctid))
    let started ← Runtime.Pinned.startOn e 1 body
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO (rec.put "error" ("refused:" ++ refusalName ref))
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "settlement" "completed"
              rec.put "value" v
          | .failed err =>
              rec.put "settlement" "failed"
              rec.put "error" ("failed:" ++ errorKind err ++ ":" ++ errorText err)
          | .cancelled err =>
              rec.put "settlement" "cancelled"
              rec.put "error" ("cancelled:" ++ errorText err)
          | .laneStopped =>
              rec.put "settlement" "laneStopped"
              rec.put "error" "laneStopped"
          let n ← bodyRuns.atomically do pure (← get)
          rec.put "bodyRuns" (toString n)
  Runtime.runFresh e caller
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker1Tid" 0
  emitRecord "pe2" rec
    ["callerTid", "worker1Tid", "bodyTid", "bodyRuns", "bodyValue", "value", "settlement", "error"]
  return 0

/-- PE3: real Shared-step start/await/cancel with typed refusal as `Except`, over the shared serving route
and one same-host raw loopback peer. -/
private def runPE3 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let eOther ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hc ← Runtime.HarnessClock.new
  let acceptedBodyRuns ← Std.Mutex.new 0
  let refusedBodyRuns ← Std.Mutex.new 0
  let finalizerCount ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("handlerTid", "none"), ("worker1Tid", "none"), ("bodyTid", "none"),
    ("explicitBodyTid", "none"), ("bodyValue", "none"), ("value", "none"),
    ("explicitValue", "none"), ("explicitValueObserved", "none"),
    ("cancelResult", "none"), ("cancelSettlement", "none"), ("cancelReasonText", ""),
    ("cancelFinalizerCount", "0"), ("refusal", "none"), ("refusedBodyRuns", "0"),
    ("acceptedBodyRuns", "0"), ("error", "none")]
  let body1 : Runtime.Pinned String := do
    let tid ← pinnedIO tidNow
    let _ ← pinnedIO (acceptedBodyRuns.atomically do modify (fun n => n + 1))
    let v := s!"pe3-body-{tid}"
    pinnedIO (do
      rec.put "bodyTid" (toString tid)
      rec.put "bodyValue" v)
    pure v
  let body2 : Runtime.Pinned String := do
    let tid ← pinnedIO tidNow
    let v := s!"pe3-explicit-{tid}"
    pinnedIO (do
      rec.put "explicitBodyTid" (toString tid)
      rec.put "explicitValue" v)
    pure v
  let body3 : Runtime.Pinned Unit := do
    pinnedIO (refusedBodyRuns.atomically do modify (fun n => n + 1))
  let cancelBody : Runtime.Pinned Unit :=
    Runtime.Pinned.finally
      (Runtime.Pinned.sleep (Runtime.HarnessClock.clock hc) 1000)
      (pinnedIO (finalizerCount.atomically do modify (fun n => n + 1)))
  let handlerProg : Runtime.Shared (Except IO.Error Unit) := do
    let htid ← sharedIOOr tidNow 0
    let _ ← sharedIOOr (rec.put "handlerTid" (toString htid)) ()
    let r1 ← Runtime.Pinned.startShared e body1
    match r1 with
    | .error ref =>
        let _ ← sharedIOOr (rec.put "error" ("startShared:" ++ refusalName ref)) ()
        pure (.ok ())
    | .ok h1 =>
        let s1 ← Runtime.PinnedEntry.awaitShared h1
        let _ ← sharedIOOr (do
          match s1 with
          | .completed v => rec.put "value" v
          | .failed err => rec.put "error" ("body1-failed:" ++ errorText err)
          | .cancelled err => rec.put "error" ("body1-cancelled:" ++ errorText err)
          | .laneStopped => rec.put "error" "body1-laneStopped") ()
        let r2 ← Runtime.Pinned.startOnShared e 1 body2
        match r2 with
        | .error ref =>
            let _ ← sharedIOOr (rec.put "error" ("startOnShared:" ++ refusalName ref)) ()
            pure (.ok ())
        | .ok h2 =>
            let s2 ← Runtime.PinnedEntry.awaitShared h2
            let _ ← sharedIOOr (do
              match s2 with
              | .completed v => rec.put "explicitValueObserved" v
              | other => rec.put "error" ("body2:" ++ settleTag other)) ()
            let r3 ← Runtime.Pinned.startShared eOther body3
            let _ ← sharedIOOr (do
              match r3 with
              | .error ref => rec.put "refusal" (refusalName ref)
              | .ok _ => rec.put "refusal" "accepted") ()
            let refusedRuns ← sharedIOOr (refusedBodyRuns.atomically do pure (← get)) 0
            let _ ← sharedIOOr (rec.put "refusedBodyRuns" (toString refusedRuns)) ()
            let rc ← Runtime.Pinned.startShared e cancelBody
            match rc with
            | .error ref =>
                let _ ← sharedIOOr (rec.put "error" ("cancel-start:" ++ refusalName ref)) ()
                pure (.ok ())
            | .ok hc =>
                let cres ← Runtime.PinnedEntry.cancelShared hc (IO.userError "pe3-cancel-reason")
                let _ ← sharedIOOr (rec.put "cancelResult" (cancelName cres)) ()
                let cset ← Runtime.PinnedEntry.awaitShared hc
                let _ ← sharedIOOr (do
                  match cset with
                  | .cancelled err =>
                      rec.put "cancelSettlement" "cancelled"
                      rec.put "cancelReasonText" (errorText err)
                  | other =>
                      rec.put "cancelSettlement" (settleTag other)
                      rec.put "cancelReasonText" (settleErr other)) ()
                let fc ← sharedIOOr (finalizerCount.atomically do pure (← get)) 0
                let _ ← sharedIOOr (rec.put "cancelFinalizerCount" (toString fc)) ()
                let accN ← sharedIOOr (acceptedBodyRuns.atomically do pure (← get)) 0
                let _ ← sharedIOOr (rec.put "acceptedBodyRuns" (toString accN)) ()
                pure (.ok ())
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (carriers, outcome) ← Runtime.serveGroupCarriersShared e (← Runtime.Hooks.new) 2
        (Runtime.loopback 0) (some 1) true announce (fun _ => handlerProg)
      match outcome with
      | .ok () => pure ()
      | .error err =>
          -- Record the route failure only if the handler did not already record one.
          let cur? ← rec.m.atomically do return (← get).find? (fun kv => kv.1 == "error")
          match cur? with
          | some (_, v) =>
              if v == "none" then rec.put "error" ("route:" ++ errorText err) else pure ()
          | none => rec.put "error" ("route:" ++ errorText err)
      pure carriers) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "pe3: the shared route published no address")
  say s!"pe|ready={addr}"
  let carrierRes ← IO.wait server
  let carriers ← match carrierRes with
    | .ok c => pure c
    | .error err => throw (IO.userError ("pe3: the shared route failed: " ++ errorText err))
  -- The shared route accepted exactly one peer and completed.
  refreshWorkerTid rec carriers "worker1Tid" 1
  emitRecord "pe3" rec
    ["handlerTid", "worker1Tid", "bodyTid", "explicitBodyTid", "bodyValue", "value",
     "explicitValue", "explicitValueObserved", "cancelResult", "cancelSettlement",
     "cancelReasonText", "cancelFinalizerCount", "refusal", "refusedBodyRuns",
     "acceptedBodyRuns", "error"]
  return 0

/-- PE4: absent-identity refusal with registered-lane accepted control. -/
private def runPE4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let bodyRuns ← Std.Mutex.new 0
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("refusal", "none"), ("refusedBodyRuns", "0"), ("controlSettlement", "none"),
    ("controlBodyRuns", "0"), ("controlBodyTid", "none"), ("controlValue", "none"),
    ("controlBodyValue", "none"), ("worker0Tid", worker0Tid), ("error", "none")]
  let body : Runtime.Pinned String := do
    let n ← pinnedIO (bodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let tid ← pinnedIO tidNow
    let v := s!"pe4-control-body-{n}-{tid}"
    pinnedIO (do
      rec.put "controlBodyTid" (toString tid)
      rec.put "controlBodyValue" v)
    pure v
  let cancel ← LeanIn.Task.Cancel.new
  let unbound := LeanIn.Task.Ctx.unbound cancel (Runtime.sharedPush e)
  let res? ← runStepCapture (Runtime.Pinned.start e body) unbound
  let refusal := match res? with
    | some (.error ref) => refusalName ref
    | some (.ok _) => "accepted"
    | none => "none"
  rec.put "refusal" refusal
  let runs0 ← bodyRuns.atomically do pure (← get)
  rec.put "refusedBodyRuns" (toString runs0)
  let caller : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e body
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("control-refused:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "controlSettlement" "completed"
              rec.put "controlValue" v
          | other => rec.put "controlSettlement" (settleTag other)
          let n ← bodyRuns.atomically do pure (← get)
          rec.put "controlBodyRuns" (toString n)
          Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe4" rec
    ["refusal", "refusedBodyRuns", "controlSettlement", "controlBodyRuns", "controlBodyTid",
     "controlValue", "controlBodyValue", "worker0Tid", "error"]
  return 0

/-- PE5: wrong-executor refusal with correct-executor accepted control. -/
private def runPE5 : IO UInt32 := do
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e1 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let refusedBodyRuns ← Std.Mutex.new 0
  let controlBodyRuns ← Std.Mutex.new 0
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("refusal", "none"), ("refusedBodyRuns", "0"), ("controlSettlement", "none"),
    ("controlBodyRuns", "0"), ("controlBodyTid", "none"), ("controlValue", "none"),
    ("controlBodyValue", "none"), ("worker0Tid", worker0Tid), ("error", "none")]
  let bodyRefused : Runtime.Pinned String := do
    pinnedIO (refusedBodyRuns.atomically do modify (fun n => n + 1))
    pure "pe5-refused-should-not-run"
  let bodyControl : Runtime.Pinned String := do
    let n ← pinnedIO (controlBodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let tid ← pinnedIO tidNow
    let v := s!"pe5-control-body-{n}-{tid}"
    pinnedIO (do
      rec.put "controlBodyTid" (toString tid)
      rec.put "controlBodyValue" v)
    pure v
  let caller : LeanIn.Task.Async Unit := do
    let wrong ← Runtime.Pinned.start e2 bodyRefused
    LeanIn.Task.Async.ofIO do
      match wrong with
      | .error ref => rec.put "refusal" (refusalName ref)
      | .ok _ => rec.put "refusal" "accepted"
      let n0 ← refusedBodyRuns.atomically do pure (← get)
      rec.put "refusedBodyRuns" (toString n0)
    let control ← Runtime.Pinned.start e1 bodyControl
    match control with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("control-refused:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "controlSettlement" "completed"
              rec.put "controlValue" v
          | other => rec.put "controlSettlement" (settleTag other)
          let n ← controlBodyRuns.atomically do pure (← get)
          rec.put "controlBodyRuns" (toString n)
          Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e1 .normal caller
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe5" rec
    ["refusal", "refusedBodyRuns", "controlSettlement", "controlBodyRuns", "controlBodyTid",
     "controlValue", "controlBodyValue", "worker0Tid", "error"]
  return 0

/-- PE6: unregistered-thread refusal with registered-lane accepted control. -/
private def runPE6 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let refusedBodyRuns ← Std.Mutex.new 0
  let controlBodyRuns ← Std.Mutex.new 0
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("refusal", "none"), ("refusedBodyRuns", "0"), ("controlSettlement", "none"),
    ("controlBodyRuns", "0"), ("controlBodyTid", "none"), ("controlValue", "none"),
    ("controlBodyValue", "none"), ("worker0Tid", worker0Tid), ("error", "none")]
  let bodyRefused : Runtime.Pinned String := do
    pinnedIO (refusedBodyRuns.atomically do modify (fun n => n + 1))
    pure "pe6-refused-should-not-run"
  let bodyControl : Runtime.Pinned String := do
    let n ← pinnedIO (controlBodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let tid ← pinnedIO tidNow
    let v := s!"pe6-control-body-{n}-{tid}"
    pinnedIO (do
      rec.put "controlBodyTid" (toString tid)
      rec.put "controlBodyValue" v)
    pure v
  let cancel ← LeanIn.Task.Cancel.new
  let shared := Runtime.sharedPush e
  let synth := LeanIn.Task.Ctx.at cancel
    (fun _ it => shared it)
    shared
    (fun n it => Sched.Executor.tryPushPinnedRaw e n (LeanIn.Task.Item.sendable it).val)
    (Sched.Executor.ownerToken e) {} 0
    (ownerIdentities := Runtime.ownerIdentities e)
  let res? ← runStepCapture (Runtime.Pinned.start e bodyRefused) synth
  let refusal := match res? with
    | some (.error ref) => refusalName ref
    | some (.ok _) => "accepted"
    | none => "none"
  rec.put "refusal" refusal
  let n0 ← refusedBodyRuns.atomically do pure (← get)
  rec.put "refusedBodyRuns" (toString n0)
  let caller : LeanIn.Task.Async Unit := do
    let control ← Runtime.Pinned.start e bodyControl
    match control with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("control-refused:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "controlSettlement" "completed"
              rec.put "controlValue" v
          | other => rec.put "controlSettlement" (settleTag other)
          let n ← controlBodyRuns.atomically do pure (← get)
          rec.put "controlBodyRuns" (toString n)
          Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe6" rec
    ["refusal", "refusedBodyRuns", "controlSettlement", "controlBodyRuns", "controlBodyTid",
     "controlValue", "controlBodyValue", "worker0Tid", "error"]
  return 0

/-- PE7: stopped-lane refusal with pre-stop accepted control and body-unrun control. -/
private def runPE7 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let preBodyRuns ← Std.Mutex.new 0
  let refusedBodyRuns ← Std.Mutex.new 0
  let heldEv ← Event.new
  let releaseEv ← Event.new
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("callerTid", "none"), ("worker0Tid", worker0Tid), ("preStopSettlement", "none"),
    ("preStopBodyRuns", "0"), ("preStopBodyTid", "none"), ("refusal", "none"),
    ("refusedBodyRuns", "0"), ("handleReturned", "no"), ("postRefusalTid", "none"),
    ("error", "none")]
  let preBody : Runtime.Pinned String := do
    let n ← pinnedIO (preBodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let tid ← pinnedIO tidNow
    let v := s!"pe7-pre-{n}-{tid}"
    pinnedIO (rec.put "preStopBodyTid" (toString tid))
    pure v
  let refusedBody : Runtime.Pinned Unit := do
    pinnedIO (refusedBodyRuns.atomically do modify (fun n => n + 1))
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (rec.put "callerTid" (toString ctid))
    let started ← Runtime.Pinned.start e preBody
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("pre-refused:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed _ => rec.put "preStopSettlement" "completed"
          | other => rec.put "preStopSettlement" (settleTag other)
          let n ← preBodyRuns.atomically do pure (← get)
          rec.put "preStopBodyRuns" (toString n)
        LeanIn.Task.Async.ofIO (Event.signal heldEv)
        LeanIn.Task.Async.ofIO (Event.wait releaseEv)
        let after1 ← Runtime.Pinned.start e refusedBody
        let after2 ← Runtime.Pinned.startOn e 0 refusedBody
        LeanIn.Task.Async.ofIO do
          match after1 with
          | .error ref => rec.put "refusal" (refusalName ref)
          | .ok _ => rec.put "refusal" "accepted"
          match after2 with
          | .error ref =>
              match after1 with
              | .error firstRef =>
                  if refusalName ref != refusalName firstRef then
                    rec.put "error" ("startOn-refusal:" ++ refusalName ref)
              | .ok _ => pure ()
          | .ok _ => rec.put "error" "startOn-accepted"
          match after1 with
          | .ok _ => rec.put "handleReturned" "yes"
          | .error _ => rec.put "handleReturned" "no"
          let nruns ← refusedBodyRuns.atomically do pure (← get)
          rec.put "refusedBodyRuns" (toString nruns)
          let ptid ← tidNow
          rec.put "postRefusalTid" (toString ptid)
          Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait heldEv
  e.stop
  Event.signal releaseEv
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe7" rec
    ["callerTid", "worker0Tid", "preStopSettlement", "preStopBodyRuns", "preStopBodyTid",
     "refusal", "refusedBodyRuns", "handleReturned", "postRefusalTid", "error"]
  return 0

/-- PE8: owner-lane body invariants and caller custom routes cannot steer the body. -/
private def runPE8 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 2
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let worker1Tid := tidAt tids 1
  let hc ← Runtime.HarnessClock.new
  let finallyCount ← Std.Mutex.new 0
  let customRouteCalls ← Std.Mutex.new 0
  let gate ← Gate.new
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("callerTid", "none"), ("ownerTid", "none"), ("ownerWorker", "none"),
    ("worker0Tid", worker0Tid), ("worker1Tid", worker1Tid),
    ("bodyFirstTid", "none"), ("childTid", "none"), ("postAwaitTid", "none"),
    ("placeOnBodyTid", "none"), ("placeOnResumeTid", "none"), ("sleepResumeTid", "none"),
    ("finallyTid", "none"), ("finallyCount", "0"),
    ("awaitSharedActionTid", "none"), ("awaitSharedResumeTid", "none"),
    ("customRouteCalls", "0"), ("settlement", "none"), ("bodyValue", "none"),
    ("value", "none"), ("error", "none")]
  let inner : Runtime.Pinned String := do
    let lane ← pinnedLane?
    let wtext := match lane with
      | some (_, w) => toString w
      | none => "none"
    let tid ← pinnedIO tidNow
    pinnedIO (do
      rec.put "ownerTid" (toString tid)
      rec.put "ownerWorker" wtext
      rec.put "bodyFirstTid" (toString tid))
    let child ← Runtime.Pinned.spawn (do
      let ctid ← pinnedIO tidNow
      pinnedIO (rec.put "childTid" (toString ctid))
      pure (42 : Nat))
    let cv ← Runtime.Pinned.await child
    let postTid ← pinnedIO tidNow
    pinnedIO (rec.put "postAwaitTid" (toString postTid))
    let placed : LeanIn.Task.EAsync IO.Error String := do
      let ptid ← eio tidNow
      eio (rec.put "placeOnBodyTid" (toString ptid))
      pure s!"placed-{cv}"
    let placeRes ← Runtime.Pinned.placeOn 0 Runtime.Pinned.PlacementPolicy.strict placed
    let placedVal ← match placeRes with
      | .ok v => pure v
      | .error err => throw err
    let placeResumeTid ← pinnedIO tidNow
    pinnedIO (rec.put "placeOnResumeTid" (toString placeResumeTid))
    pinnedIO (Gate.signal gate "sleep")
    Runtime.Pinned.sleep (Runtime.HarnessClock.clock hc) 1000
    let sleepTid ← pinnedIO tidNow
    pinnedIO (rec.put "sleepResumeTid" (toString sleepTid))
    let sv ← Runtime.Pinned.awaitShared (sharedIO (do
      let atid ← tidNow
      rec.put "awaitSharedActionTid" (toString atid)
      pure "shared-value"))
    let sharedTid ← pinnedIO tidNow
    let v := s!"{placedVal}-{sv}-{cv}-{tid}"
    pinnedIO (do
      rec.put "awaitSharedResumeTid" (toString sharedTid)
      rec.put "bodyValue" v)
    pure v
  let fin : Runtime.Pinned Unit := do
    let ftid ← pinnedIO tidNow
    let n ← pinnedIO (finallyCount.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    pinnedIO (do
      rec.put "finallyTid" (toString ftid)
      rec.put "finallyCount" (toString n))
  let wholeBody := Runtime.Pinned.finally inner fin
  let synthCancel ← LeanIn.Task.Cancel.new
  let realShared := Runtime.sharedPush e
  let bump : BaseIO Unit := do
    let _ ← EIO.toBaseIO (show IO Unit from
      customRouteCalls.atomically do modify (fun n => n + 1))
    pure ()
  let customTable : Nat → LeanIn.Task.Item → BaseIO Unit := fun _ it => do
    bump
    realShared it
  let customShared : LeanIn.Task.Item → BaseIO Unit := fun it => do
    bump
    realShared it
  let customOwnerWake : Nat → LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
    fun n it => do
      bump
      Sched.Executor.tryPushPinnedRaw e n (LeanIn.Task.Item.sendable it).val
  let synthCtx := LeanIn.Task.Ctx.at synthCancel customTable customShared customOwnerWake
    (Sched.Executor.ownerToken e) {} 0
    (ownerIdentities := Runtime.ownerIdentities e)
  let customBody : Runtime.Pinned Nat := do
    let child ← Runtime.Pinned.spawn (Runtime.Pinned.ret (7 : Nat))
    Runtime.Pinned.await child
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (rec.put "callerTid" (toString ctid))
    let customStart? ← LeanIn.Task.Async.ofIO
      (runStepCapture (Runtime.Pinned.startOn e 1 customBody) synthCtx)
    match customStart? with
    | none =>
        LeanIn.Task.Async.ofIO (rec.put "error" "custom-start-pending")
    | some (.error ref) =>
        LeanIn.Task.Async.ofIO (rec.put "error" ("custom-start-refused:" ++ refusalName ref))
    | some (.ok ch) =>
        let cs ← Runtime.PinnedEntry.await ch
        LeanIn.Task.Async.ofIO do
          match cs with
          | .completed _ => pure ()
          | other => rec.put "error" ("custom-body:" ++ settleTag other)
    let started ← Runtime.Pinned.startOn e 1 wholeBody
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("start-refused:" ++ refusalName ref)
          Event.signal doneEv
          Gate.signal gate "done"
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "settlement" "completed"
              rec.put "value" v
          | .failed err =>
              rec.put "settlement" "failed"
              rec.put "error" ("failed:" ++ errorText err)
          | .cancelled err =>
              rec.put "settlement" "cancelled"
              rec.put "error" ("cancelled:" ++ errorText err)
          | .laneStopped =>
              rec.put "settlement" "laneStopped"
              rec.put "error" "laneStopped"
          let crc ← customRouteCalls.atomically do pure (← get)
          rec.put "customRouteCalls" (toString crc)
          Event.signal doneEv
          Gate.signal gate "done"
  let _ ← Runtime.Spawn.spawn e .high caller
  let tag ← Gate.wait gate
  if tag == "sleep" then
    let _ ← advanceUntilFired hc
    pure ()
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  refreshWorkerTid rec carriers "worker1Tid" 1
  let crc ← customRouteCalls.atomically do pure (← get)
  rec.put "customRouteCalls" (toString crc)
  emitRecord "pe8" rec
    ["callerTid", "ownerTid", "ownerWorker", "worker0Tid", "worker1Tid", "bodyFirstTid",
     "childTid", "postAwaitTid", "placeOnBodyTid", "placeOnResumeTid", "sleepResumeTid",
     "finallyTid", "finallyCount", "awaitSharedActionTid", "awaitSharedResumeTid",
     "customRouteCalls", "settlement", "bodyValue", "value", "error"]
  return 0

/-- PE9: body failure arms — `.failed` for returned body error and raw body step throw — with completed control. -/
private def runPE9 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let controlBodyRuns ← Std.Mutex.new 0
  let errorBodyRuns ← Std.Mutex.new 0
  let rawBodyRuns ← Std.Mutex.new 0
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("controlSettlement", "none"), ("controlBodyRuns", "0"), ("controlBodyTid", "none"),
    ("controlValue", "none"), ("controlBodyValue", "none"),
    ("errorSettlement", "none"), ("errorKind", "none"), ("errorText", ""),
    ("errorBodyRuns", "0"), ("errorBodyTid", "none"),
    ("rawSettlement", "none"), ("rawKind", "none"), ("rawText", ""),
    ("rawBodyRuns", "0"), ("rawBodyTid", "none"),
    ("worker0Tid", worker0Tid), ("error", "none")]
  let controlBody : Runtime.Pinned String := do
    let n ← pinnedIO (controlBodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let tid ← pinnedIO tidNow
    let v := s!"pe9-control-body-{n}-{tid}"
    pinnedIO (do
      rec.put "controlBodyTid" (toString tid)
      rec.put "controlBodyValue" v)
    pure v
  let errorBody : Runtime.Pinned String := do
    let n ← pinnedIO (errorBodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let tid ← pinnedIO tidNow
    pinnedIO (do
      rec.put "errorBodyTid" (toString tid)
      rec.put "errorBodyRuns" (toString n))
    Runtime.Pinned.fail (IO.userError "pe9-body-error")
  let rawBody : Runtime.Pinned String := do
    let n ← pinnedIO (rawBodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let tid ← pinnedIO tidNow
    pinnedIO (do
      rec.put "rawBodyTid" (toString tid)
      rec.put "rawBodyRuns" (toString n))
    let _ ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
      (LeanIn.Task.EAsync.ofAsync (rawThrowAsync "pe9-raw-throw")))
    pure "unreachable"
  let caller : LeanIn.Task.Async Unit := do
    let r1 ← startAwait e controlBody
    LeanIn.Task.Async.ofIO do
      match r1 with
      | .error ref => rec.put "error" ("control-start:" ++ refusalName ref)
      | .ok (.completed v) =>
          rec.put "controlSettlement" "completed"
          rec.put "controlValue" v
      | .ok other => rec.put "controlSettlement" (settleTag other)
    let r2 ← startAwait e errorBody
    LeanIn.Task.Async.ofIO do
      match r2 with
      | .error ref => rec.put "error" ("error-start:" ++ refusalName ref)
      | .ok (.failed err) =>
          rec.put "errorSettlement" "failed"
          rec.put "errorKind" (errorKind err)
          rec.put "errorText" (errorText err)
      | .ok other => rec.put "errorSettlement" (settleTag other)
    let r3 ← startAwait e rawBody
    LeanIn.Task.Async.ofIO do
      match r3 with
      | .error ref => rec.put "error" ("raw-start:" ++ refusalName ref)
      | .ok (.failed err) =>
          rec.put "rawSettlement" "failed"
          rec.put "rawKind" (errorKind err)
          rec.put "rawText" (errorText err)
      | .ok other => rec.put "rawSettlement" (settleTag other)
    LeanIn.Task.Async.ofIO do
      let c1 ← controlBodyRuns.atomically do pure (← get)
      let c2 ← errorBodyRuns.atomically do pure (← get)
      let c3 ← rawBodyRuns.atomically do pure (← get)
      rec.put "controlBodyRuns" (toString c1)
      rec.put "errorBodyRuns" (toString c2)
      rec.put "rawBodyRuns" (toString c3)
      Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe9" rec
    ["controlSettlement", "controlBodyRuns", "controlBodyTid", "controlValue", "controlBodyValue",
     "errorSettlement", "errorKind", "errorText", "errorBodyRuns", "errorBodyTid",
     "rawSettlement", "rawKind", "rawText", "rawBodyRuns", "rawBodyTid", "worker0Tid", "error"]
  return 0

/-- PE10: admitted ahead-cancel with cleanup, cancel result arms, and losing cancel. -/
private def runPE10 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let hc ← Runtime.HarnessClock.new
  let finalizerCount ← Std.Mutex.new 0
  let stage ← Std.Mutex.new 0
  let postCancelStepRuns ← Std.Mutex.new 0
  let losingBodyRuns ← Std.Mutex.new 0
  let bodyStartCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("cancelResult", "none"), ("settlement", "none"), ("cancelReasonText", ""),
    ("finalizerCount", "0"), ("finalizerTid", "none"), ("stageSeenAtAwait", "none"),
    ("postCancelStepRuns", "0"), ("secondCancel", "none"),
    ("losingBodySettlement", "none"), ("losingCancel", "none"), ("losingBodyRuns", "0"),
    ("worker0Tid", worker0Tid), ("error", "none")]
  let cancelCore : Runtime.Pinned Unit := do
    let _ ← pinnedIO do
      stage.atomically do set 1
      LeanIn.Task.Join.resolve bodyStartCell (Runtime.sharedPush e) ()
    Runtime.Pinned.sleep (Runtime.HarnessClock.clock hc) 1000
    pinnedIO (postCancelStepRuns.atomically do modify (fun n => n + 1))
  let cancelFin : Runtime.Pinned Unit := pinnedIO do
    let ftid ← tidNow
    let c ← finalizerCount.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1)
    stage.atomically do set 100
    rec.put "finalizerTid" (toString ftid)
    rec.put "finalizerCount" (toString c)
  let cancelBody := Runtime.Pinned.finally cancelCore cancelFin
  let losingBody : Runtime.Pinned String := do
    pinnedIO (losingBodyRuns.atomically do modify (fun n => n + 1))
    pure "pe10-losing"
  let caller : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e cancelBody
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("cancel-start:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        let _ ← awaitJoinAsync bodyStartCell
        let reason := IO.userError "pe10-cancel-reason"
        let c1 ← LeanIn.Task.Async.ofIO (Runtime.PinnedEntry.cancel h reason)
        LeanIn.Task.Async.ofIO (rec.put "cancelResult" (cancelName c1))
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .cancelled err =>
              rec.put "settlement" "cancelled"
              rec.put "cancelReasonText" (errorText err)
          | other =>
              rec.put "settlement" (settleTag other)
              rec.put "cancelReasonText" (settleErr other)
          let fc ← finalizerCount.atomically do pure (← get)
          rec.put "finalizerCount" (toString fc)
          let stg ← stage.atomically do pure (← get)
          rec.put "stageSeenAtAwait" (if stg == 100 then "finalizer-complete" else toString stg)
          let pcs ← postCancelStepRuns.atomically do pure (← get)
          rec.put "postCancelStepRuns" (toString pcs)
        let c2 ← LeanIn.Task.Async.ofIO (Runtime.PinnedEntry.cancel h reason)
        LeanIn.Task.Async.ofIO (rec.put "secondCancel" (cancelName c2))
        let losingStart ← Runtime.Pinned.start e losingBody
        match losingStart with
        | .error ref =>
            LeanIn.Task.Async.ofIO (rec.put "error" ("losing-start:" ++ refusalName ref))
        | .ok hl =>
            let sl ← Runtime.PinnedEntry.await hl
            LeanIn.Task.Async.ofIO do
              match sl with
              | .completed _ => rec.put "losingBodySettlement" "completed"
              | other => rec.put "losingBodySettlement" (settleTag other)
            let cl ← LeanIn.Task.Async.ofIO (Runtime.PinnedEntry.cancel hl reason)
            LeanIn.Task.Async.ofIO (rec.put "losingCancel" (cancelName cl))
            let sl2 ← Runtime.PinnedEntry.await hl
            LeanIn.Task.Async.ofIO do
              let lb ← losingBodyRuns.atomically do pure (← get)
              rec.put "losingBodyRuns" (toString lb)
              match sl2 with
              | .completed _ => pure ()
              | other => rec.put "error" ("losing-second-await:" ++ settleTag other)
        LeanIn.Task.Async.ofIO (Event.signal doneEv)
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe10" rec
    ["cancelResult", "settlement", "cancelReasonText", "finalizerCount", "finalizerTid",
     "stageSeenAtAwait", "postCancelStepRuns", "secondCancel", "losingBodySettlement",
     "losingCancel", "losingBodyRuns", "worker0Tid", "error"]
  return 0

/-- PE11: target-lane stop close race yields `.laneStopped` once, late body completion loses, cancel is
`.stopped`. -/
private def runPE11 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let hc ← Runtime.HarnessClock.new
  let bodyRuns ← Std.Mutex.new 0
  let postSleepStepRuns ← Std.Mutex.new 0
  let bodyStartedEv ← Event.new
  let doneEv ← Event.new
  let handleMutex ← Std.Mutex.new (none : Option (Runtime.PinnedEntry String))
  let rec ← Rec.new [
    ("bodyStarted", "0"), ("settlement", "none"), ("settlementCount", "0"),
    ("secondAwaitResult", "none"), ("lateReleaseRan", "0"), ("lateSettlement", "none"),
    ("cancelAfterStop", "none"), ("bodyRuns", "0"), ("bodyTid", "none"),
    ("postSleepStepRuns", "0"), ("worker0Tid", worker0Tid), ("error", "none")]
  let body : Runtime.Pinned String := do
    let tid ← pinnedIO do
      let tid ← tidNow
      let n ← bodyRuns.atomically do
        let n ← get
        set (n + 1)
        pure (n + 1)
      rec.put "bodyTid" (toString tid)
      rec.put "bodyStarted" "1"
      rec.put "bodyRuns" (toString n)
      Event.signal bodyStartedEv
      pure tid
    Runtime.Pinned.sleep (Runtime.HarnessClock.clock hc) 1000
    pinnedIO (postSleepStepRuns.atomically do modify (fun n => n + 1))
    pure s!"pe11-body-{tid}"
  let caller : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e body
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("start-refused:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        LeanIn.Task.Async.ofIO (handleMutex.atomically do set (some h))
        let s1 ← Runtime.PinnedEntry.await h
        let tag1 := settleTag s1
        let s2 ← Runtime.PinnedEntry.await h
        let tag2 := settleTag s2
        let cstop ← LeanIn.Task.Async.ofIO
          (Runtime.PinnedEntry.cancel h (IO.userError "pe11-after-stop"))
        LeanIn.Task.Async.ofIO do
          rec.put "settlement" tag1
          rec.put "secondAwaitResult" tag2
          rec.put "settlementCount" (if tag1 == tag2 then "1" else "2")
          rec.put "cancelAfterStop" (cancelName cstop)
          Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait bodyStartedEv
  let pending? ← waitClockPending hc
  if pending? then pure () else throw (IO.userError "pe11: the body did not arm its parked sleep")
  e.stop
  let fired ← Runtime.HarnessClock.advance hc
  rec.put "lateReleaseRan" (boolBit fired)
  Event.wait doneEv
  finishCarriers carriers
  -- The stop drain ran the body's closed sleep, completing the body late; the entry remains the stop's
  -- one-shot .laneStopped. Observe it again from an unbound synthetic context after the drain.
  let hopt ← handleMutex.atomically do pure (← get)
  match hopt with
  | none => rec.put "error" "no-entry-handle"
  | some h =>
      let cancel ← LeanIn.Task.Cancel.new
      let lateCtx := LeanIn.Task.Ctx.unbound cancel (Runtime.sharedPush e)
      let s? ← runStepCapture (Runtime.PinnedEntry.await h) lateCtx
      let tag := match s? with
        | some (.completed _) => "completed"
        | some s => settleTag s
        | none => "none"
      rec.put "lateSettlement" tag
  let pssr ← postSleepStepRuns.atomically do pure (← get)
  rec.put "postSleepStepRuns" (toString pssr)
  refreshWorkerTid rec carriers "worker0Tid" 0
  emitRecord "pe11" rec
    ["bodyStarted", "settlement", "settlementCount", "secondAwaitResult", "lateReleaseRan",
     "lateSettlement", "cancelAfterStop", "bodyRuns", "bodyTid", "postSleepStepRuns",
     "worker0Tid", "error"]
  return 0

/-- A public await on a `PinnedEntry` that signals after its wait registration ran. -/
private def awaitEntryAndCount {α : Type} (h : Runtime.PinnedEntry α)
    (counter : Std.Mutex Nat) (onRegistered : IO Unit) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
      (Runtime.PinnedEntry.await h).step (fun _ ctx' => do
        counter.atomically do modify (fun n => n + 1)
        k () ctx') ctx
      onRegistered⟩

/-- PE12: caller await-cancel and handle-drop neutrality. -/
private def runPE12 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let awaitContinuationRuns ← Std.Mutex.new 0
  let bodyRuns ← Std.Mutex.new 0
  let droppedBodyRan ← Std.Mutex.new 0
  let droppedBodies ← Std.Mutex.new 0
  let entryMutex ← Std.Mutex.new (none : Option (Runtime.PinnedEntry String))
  let callerTaskMutex ← Std.Mutex.new (none : Option (LeanIn.Task.Task Unit))
  let bodyStartedEv ← Event.new
  let childRegisteredEv ← Event.new
  let observerDoneEv ← Event.new
  let droppedDoneEv ← Event.new
  let bodyAfterGate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let droppedBodyGate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let rec ← Rec.new [
    ("awaitContinuationRuns", "0"), ("bodyRanBeforeCancel", "0"),
    ("bodyAfterSettlement", "none"), ("bodyAfterValue", "none"),
    ("bodyValue", "none"), ("bodyAfterTid", "none"), ("bodyRuns", "0"),
    ("droppedBodyRan", "0"), ("droppedBodyTid", "none"), ("droppedBodies", "0"),
    ("worker0Tid", worker0Tid), ("error", "none")]
  let bodyAfter : Runtime.Pinned String := do
    let tid ← pinnedIO do
      let tid ← tidNow
      let _ ← bodyRuns.atomically do modify (fun n => n + 1)
      rec.put "bodyRanBeforeCancel" "1"
      rec.put "bodyAfterTid" (toString tid)
      Event.signal bodyStartedEv
      pure tid
    let _ ← awaitJoinPinned bodyAfterGate
    let v := s!"pe12-body-after-{tid}"
    pinnedIO (rec.put "bodyValue" v)
    pure v
  let root1 : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e bodyAfter
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO (rec.put "error" ("bodyAfter-start:" ++ refusalName ref))
    | .ok h =>
        LeanIn.Task.Async.ofIO (entryMutex.atomically do set (some h))
        let childProg := awaitEntryAndCount h awaitContinuationRuns
          (Event.signal childRegisteredEv)
        let childTask ← LeanIn.Task.Async.spawn childProg
        LeanIn.Task.Async.ofIO (callerTaskMutex.atomically do set (some childTask))
  let _ ← Runtime.Spawn.spawn e .normal root1
  Event.wait bodyStartedEv
  Event.wait childRegisteredEv
  let childOpt ← callerTaskMutex.atomically do pure (← get)
  match childOpt with
  | none => throw (IO.userError "pe12: the caller task handle was not published")
  | some childTask =>
      LeanIn.Task.Task.cancel childTask (Runtime.sharedPush e) ()
  let observer : LeanIn.Task.Async Unit := do
    let h? ← LeanIn.Task.Async.ofIO (entryMutex.atomically do pure (← get))
    match h? with
    | none =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" "no-entry-handle"
          Event.signal observerDoneEv
    | some h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "bodyAfterSettlement" "completed"
              rec.put "bodyAfterValue" v
          | other =>
              rec.put "bodyAfterSettlement" (settleTag other)
              rec.put "bodyAfterValue" (settleTag other)
          Event.signal observerDoneEv
  let _ ← Runtime.Spawn.spawn e .normal observer
  LeanIn.Task.Join.resolve bodyAfterGate (Runtime.sharedPush e) ()
  Event.wait observerDoneEv
  let droppedBody : Runtime.Pinned Unit :=
    Runtime.Pinned.finally
      (pinnedIO do
        let tid ← tidNow
        let n ← droppedBodyRan.atomically do
          let n ← get
          set (n + 1)
          pure (n + 1)
        let k ← droppedBodies.atomically do
          let k ← get
          set (k + 1)
          pure (k + 1)
        rec.put "droppedBodyTid" (toString tid)
        rec.put "droppedBodyRan" (toString n)
        rec.put "droppedBodies" (toString k))
      (pinnedIO (LeanIn.Task.Join.resolve droppedBodyGate (Runtime.sharedPush e) ()))
  let droppedRoot : LeanIn.Task.Async Unit := do
    let r ← Runtime.Pinned.start e droppedBody
    match r with
    | .error ref =>
        LeanIn.Task.Async.ofIO (rec.put "error" ("dropped-start:" ++ refusalName ref))
    | .ok _ =>
        let _ ← awaitJoinAsync droppedBodyGate
        LeanIn.Task.Async.ofIO (Event.signal droppedDoneEv)
  let _ ← Runtime.Spawn.spawn e .normal droppedRoot
  Event.wait droppedDoneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  let br ← bodyRuns.atomically do pure (← get)
  rec.put "bodyRuns" (toString br)
  emitRecord "pe12" rec
    ["awaitContinuationRuns", "bodyRanBeforeCancel", "bodyAfterSettlement", "bodyAfterValue",
     "bodyValue", "bodyAfterTid", "bodyRuns", "droppedBodyRan", "droppedBodyTid",
     "droppedBodies", "worker0Tid", "error"]
  return 0

/-- PE13: no extra connection required or opened (no listener, peer or socket). -/
private def runPE13 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers e 1
  let tids ← carrierTids carriers
  let worker0Tid := tidAt tids 0
  let listenerBefore ← Runtime.Io.hasListener
  let bodyRuns ← Std.Mutex.new 0
  let doneEv ← Event.new
  let rec ← Rec.new [
    ("listenerBefore", "none"), ("listenerAfter", "none"), ("settlement", "none"),
    ("bodyRuns", "0"), ("bodyTid", "none"), ("worker0Tid", worker0Tid),
    ("bodyValue", "none"), ("value", "none"), ("error", "none")]
  let body : Runtime.Pinned String := do
    let tid ← pinnedIO tidNow
    let n ← pinnedIO (bodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    let v := s!"pe13-body-{n}-{tid}"
    pinnedIO (do
      rec.put "bodyTid" (toString tid)
      rec.put "bodyRuns" (toString n)
      rec.put "bodyValue" v)
    pure v
  let caller : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e body
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO do
          rec.put "error" ("refused:" ++ refusalName ref)
          Event.signal doneEv
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO do
          match s with
          | .completed v =>
              rec.put "settlement" "completed"
              rec.put "value" v
          | other => rec.put "settlement" (settleTag other)
          Event.signal doneEv
  let _ ← Runtime.Spawn.spawn e .normal caller
  Event.wait doneEv
  finishCarriers carriers
  refreshWorkerTid rec carriers "worker0Tid" 0
  let listenerAfter ← Runtime.Io.hasListener
  rec.put "listenerBefore" (boolBit listenerBefore)
  rec.put "listenerAfter" (boolBit listenerAfter)
  emitRecord "pe13" rec
    ["listenerBefore", "listenerAfter", "settlement", "bodyRuns", "bodyTid", "worker0Tid",
     "bodyValue", "value", "error"]
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "PE1" :: _ => runPE1
  | "PE2" :: _ => runPE2
  | "PE3" :: _ => runPE3
  | "PE4" :: _ => runPE4
  | "PE5" :: _ => runPE5
  | "PE6" :: _ => runPE6
  | "PE7" :: _ => runPE7
  | "PE8" :: _ => runPE8
  | "PE9" :: _ => runPE9
  | "PE10" :: _ => runPE10
  | "PE11" :: _ => runPE11
  | "PE12" :: _ => runPE12
  | "PE13" :: _ => runPE13
  | _ =>
      say "pe|usage=PE1|PE2|PE3|PE4|PE5|PE6|PE7|PE8|PE9|PE10|PE11|PE12|PE13"
      return 2

end PinnedPlacementEntryContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedPlacementEntryContract.main args
  catch err =>
    IO.eprintln s!"pinned-placement-entry-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
}

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name atomic_obj netuv_lib loader
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Net Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf \
    Runtime/Clock Runtime/Time Runtime/AtomicUInt64 Task/Basic Task/Send Task/Error \
    Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  # Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
  # and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
  # of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step.
  atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  loader="$tmp/lp-atomic.so"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
  caller_source
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c \
    "$tmp/PinnedPlacementEntryContract.c" \
    <"$tmp/PinnedPlacementEntryContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/PinnedPlacementEntryContract.c" ] ||
    setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/pinnedPlacementEntry" \
    "$tmp/PinnedPlacementEntryContract.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/pinnedPlacementEntry" ] ||
    setup_error "the scenario caller was not produced"
  driver="$tmp/pinnedPlacementEntry"
}

wait_for_line() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 1200); do
    if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

run_plain() {
  local log="$tmp/$scenario.log" rc
  out="$log"
  : >"$log"
  timeout "$watchdog" "$driver" "$scenario" >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
}

one_row() {
  local pattern="$1" what="$2" count line
  count="$(grep -Ec "$pattern" "$out" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$what: expected exactly one record (found $count)" "output: $(tail -n 30 "$out")"
  line="$(grep -E "$pattern" "$out" | head -1)"
  printf '%s' "$line"
}

require_nat() {
  local line="$1" name="$2"
  shift 2
  local key
  for key in "$@"; do
    is_nat "$(field "$line" "$key")" ||
      setup_error "$name: field '$key' is not a decimal observation" "record: $line"
  done
}

require_eq() {
  local line="$1" key="$2" want="$3" what="$4"
  [ "$(field "$line" "$key")" = "$want" ] ||
    assertion_failed "$what: $key=$(field "$line" "$key"), expected $want" "record: $line"
}

require_same() {
  local line="$1" k1="$2" k2="$3" what="$4"
  [ "$(field "$line" "$k1")" = "$(field "$line" "$k2")" ] ||
    assertion_failed "$what: $k1=$(field "$line" "$k1") != $k2=$(field "$line" "$k2")" \
      "record: $line"
}

require_diff() {
  local line="$1" k1="$2" k2="$3" what="$4"
  [ "$(field "$line" "$k1")" != "$(field "$line" "$k2")" ] ||
    assertion_failed "$what: $k1=$(field "$line" "$k1") equals $k2=$(field "$line" "$k2")" \
      "record: $line"
}

require_not_none() {
  local line="$1" key="$2" what="$3" v
  v="$(field "$line" "$key")"
  [ "$v" != "none" ] && [ -n "$v" ] ||
    assertion_failed "$what: $key did not record a value" "record: $line"
}

check_pe1() {
  local line
  line="$(one_row '^pe1\|' "PE1's record")"
  require_nat "$line" "PE1's record" callerTid bodyTid worker0Tid bodyRuns
  require_same "$line" bodyTid callerTid "the body did not run on the caller step's worker-0 thread"
  require_same "$line" bodyTid worker0Tid "the body did not run on worker 0's carrier thread"
  require_eq "$line" bodyRuns 1 "the body did not run exactly once"
  require_eq "$line" settlement completed "the entry did not settle completed"
  require_not_none "$line" bodyValue "PE1"
  require_same "$line" value bodyValue "the body's value did not cross unchanged"
  require_eq "$line" error none "PE1 recorded an error"
  printf 'pinned-placement-entry-contract|PE1|callerTid=%s|bodyTid=%s|worker0Tid=%s|value=%s|bodyRuns=%s|settlement=%s\n' \
    "$(field "$line" callerTid)" "$(field "$line" bodyTid)" "$(field "$line" worker0Tid)" \
    "$(field "$line" value)" "$(field "$line" bodyRuns)" "$(field "$line" settlement)"
}

check_pe2() {
  local line
  line="$(one_row '^pe2\|' "PE2's record")"
  require_nat "$line" "PE2's record" callerTid worker1Tid bodyTid bodyRuns
  require_same "$line" bodyTid worker1Tid "the body did not run on worker 1's carrier thread"
  require_diff "$line" bodyTid callerTid "the body ran on the calling thread instead of worker 1"
  require_eq "$line" bodyRuns 1 "the body did not run exactly once"
  require_eq "$line" settlement completed "the entry did not settle completed"
  require_not_none "$line" bodyValue "PE2"
  require_same "$line" value bodyValue "the body's value did not cross unchanged"
  require_eq "$line" error none "PE2 recorded an error"
  printf 'pinned-placement-entry-contract|PE2|callerTid=%s|worker1Tid=%s|bodyTid=%s|value=%s|bodyRuns=%s|settlement=%s\n' \
    "$(field "$line" callerTid)" "$(field "$line" worker1Tid)" "$(field "$line" bodyTid)" \
    "$(field "$line" value)" "$(field "$line" bodyRuns)" "$(field "$line" settlement)"
}

check_pe3() {
  local line
  line="$(one_row '^pe3\|' "PE3's record")"
  require_nat "$line" "PE3's record" handlerTid worker1Tid bodyTid explicitBodyTid \
    cancelFinalizerCount refusedBodyRuns acceptedBodyRuns
  require_same "$line" bodyTid handlerTid "the accepted Shared body did not run on the handler's worker"
  require_eq "$line" acceptedBodyRuns 1 "the accepted Shared body did not run exactly once"
  require_not_none "$line" bodyValue "PE3 accepted body"
  require_same "$line" value bodyValue "the accepted Shared body's value did not cross unchanged"
  require_same "$line" explicitBodyTid worker1Tid \
    "the explicit Shared start did not run on worker 1's carrier thread"
  require_not_none "$line" explicitValue "PE3 explicit body"
  require_same "$line" explicitValueObserved explicitValue \
    "the explicit Shared body's value did not cross unchanged"
  require_eq "$line" refusal wrongExecutor "the wrong-executor Shared start did not refuse .wrongExecutor"
  require_eq "$line" refusedBodyRuns 0 "the refused Shared start ran its body"
  require_eq "$line" cancelResult requested "cancelShared did not answer .requested"
  require_eq "$line" cancelSettlement cancelled "the cancelled Shared entry did not settle .cancelled"
  require_eq "$line" cancelReasonText pe3-cancel-reason "the cancellation reason did not match"
  require_eq "$line" cancelFinalizerCount 1 "the cancelled body's finalizer did not run exactly once"
  require_eq "$line" error none "PE3 recorded an error"
  printf 'pinned-placement-entry-contract|PE3|handlerTid=%s|worker1Tid=%s|bodyTid=%s|explicitBodyTid=%s|refusal=%s|refusedBodyRuns=%s|acceptedBodyRuns=%s|cancelResult=%s|cancelSettlement=%s|cancelFinalizerCount=%s\n' \
    "$(field "$line" handlerTid)" "$(field "$line" worker1Tid)" "$(field "$line" bodyTid)" \
    "$(field "$line" explicitBodyTid)" "$(field "$line" refusal)" "$(field "$line" refusedBodyRuns)" \
    "$(field "$line" acceptedBodyRuns)" "$(field "$line" cancelResult)" \
    "$(field "$line" cancelSettlement)" "$(field "$line" cancelFinalizerCount)"
}

check_pe4() {
  local line
  line="$(one_row '^pe4\|' "PE4's record")"
  require_nat "$line" "PE4's record" refusedBodyRuns controlBodyRuns controlBodyTid worker0Tid
  require_eq "$line" refusal noIdentity "the unbound start did not refuse .noIdentity"
  require_eq "$line" refusedBodyRuns 0 "the refused unbound start ran its body"
  require_eq "$line" controlSettlement completed "the registered-lane control did not settle completed"
  require_eq "$line" controlBodyRuns 1 "the registered-lane control body did not run exactly once"
  require_same "$line" controlBodyTid worker0Tid \
    "the registered-lane control body did not run on worker 0's carrier thread"
  require_same "$line" controlValue controlBodyValue \
    "the registered-lane control body's value did not cross unchanged"
  require_eq "$line" error none "PE4 recorded an error"
  printf 'pinned-placement-entry-contract|PE4|refusal=%s|refusedBodyRuns=%s|controlSettlement=%s|controlBodyRuns=%s|controlBodyTid=%s|worker0Tid=%s\n' \
    "$(field "$line" refusal)" "$(field "$line" refusedBodyRuns)" "$(field "$line" controlSettlement)" \
    "$(field "$line" controlBodyRuns)" "$(field "$line" controlBodyTid)" "$(field "$line" worker0Tid)"
}

check_pe5() {
  local line
  line="$(one_row '^pe5\|' "PE5's record")"
  require_nat "$line" "PE5's record" refusedBodyRuns controlBodyRuns controlBodyTid worker0Tid
  require_eq "$line" refusal wrongExecutor "the wrong-executor start did not refuse .wrongExecutor"
  require_eq "$line" refusedBodyRuns 0 "the refused wrong-executor start ran its body"
  require_eq "$line" controlSettlement completed "the correct-executor control did not settle completed"
  require_eq "$line" controlBodyRuns 1 "the correct-executor control body did not run exactly once"
  require_same "$line" controlBodyTid worker0Tid \
    "the correct-executor control body did not run on worker 0's carrier thread"
  require_same "$line" controlValue controlBodyValue \
    "the correct-executor control body's value did not cross unchanged"
  require_eq "$line" error none "PE5 recorded an error"
  printf 'pinned-placement-entry-contract|PE5|refusal=%s|refusedBodyRuns=%s|controlSettlement=%s|controlBodyRuns=%s|controlBodyTid=%s|worker0Tid=%s\n' \
    "$(field "$line" refusal)" "$(field "$line" refusedBodyRuns)" "$(field "$line" controlSettlement)" \
    "$(field "$line" controlBodyRuns)" "$(field "$line" controlBodyTid)" "$(field "$line" worker0Tid)"
}

check_pe6() {
  local line
  line="$(one_row '^pe6\|' "PE6's record")"
  require_nat "$line" "PE6's record" refusedBodyRuns controlBodyRuns controlBodyTid worker0Tid
  require_eq "$line" refusal unregisteredThread \
    "the synthetic-context start on an unregistered thread did not refuse .unregisteredThread"
  require_eq "$line" refusedBodyRuns 0 "the refused unregistered-thread start ran its body"
  require_eq "$line" controlSettlement completed "the registered-lane control did not settle completed"
  require_eq "$line" controlBodyRuns 1 "the registered-lane control body did not run exactly once"
  require_same "$line" controlBodyTid worker0Tid \
    "the registered-lane control body did not run on worker 0's carrier thread"
  require_same "$line" controlValue controlBodyValue \
    "the registered-lane control body's value did not cross unchanged"
  require_eq "$line" error none "PE6 recorded an error"
  printf 'pinned-placement-entry-contract|PE6|refusal=%s|refusedBodyRuns=%s|controlSettlement=%s|controlBodyRuns=%s|controlBodyTid=%s|worker0Tid=%s\n' \
    "$(field "$line" refusal)" "$(field "$line" refusedBodyRuns)" "$(field "$line" controlSettlement)" \
    "$(field "$line" controlBodyRuns)" "$(field "$line" controlBodyTid)" "$(field "$line" worker0Tid)"
}

check_pe7() {
  local line
  line="$(one_row '^pe7\|' "PE7's record")"
  require_nat "$line" "PE7's record" callerTid worker0Tid preStopBodyRuns preStopBodyTid \
    refusedBodyRuns postRefusalTid
  require_same "$line" callerTid worker0Tid "the caller step did not run on worker 0's carrier thread"
  require_eq "$line" preStopSettlement completed "the pre-stop start did not settle completed"
  require_eq "$line" preStopBodyRuns 1 "the pre-stop body did not run exactly once"
  require_same "$line" preStopBodyTid worker0Tid \
    "the pre-stop body did not run on worker 0's carrier thread"
  require_eq "$line" refusal stoppedLane "the post-stop start did not refuse .stoppedLane"
  require_eq "$line" refusedBodyRuns 0 "the refused post-stop start ran its body"
  require_eq "$line" handleReturned no "the refused post-stop start returned a handle"
  require_same "$line" postRefusalTid worker0Tid \
    "the caller did not continue on worker 0's carrier thread after the refusal"
  require_eq "$line" error none "PE7 recorded an error"
  printf 'pinned-placement-entry-contract|PE7|callerTid=%s|worker0Tid=%s|preStopSettlement=%s|preStopBodyTid=%s|refusal=%s|refusedBodyRuns=%s|handleReturned=%s|postRefusalTid=%s\n' \
    "$(field "$line" callerTid)" "$(field "$line" worker0Tid)" "$(field "$line" preStopSettlement)" \
    "$(field "$line" preStopBodyTid)" "$(field "$line" refusal)" "$(field "$line" refusedBodyRuns)" \
    "$(field "$line" handleReturned)" "$(field "$line" postRefusalTid)"
}

check_pe8() {
  local line
  line="$(one_row '^pe8\|' "PE8's record")"
  require_nat "$line" "PE8's record" callerTid ownerTid ownerWorker worker0Tid worker1Tid \
    bodyFirstTid childTid postAwaitTid placeOnBodyTid placeOnResumeTid sleepResumeTid \
    finallyTid finallyCount awaitSharedActionTid awaitSharedResumeTid customRouteCalls
  require_same "$line" callerTid worker0Tid "the caller step did not run on worker 0's carrier thread"
  require_same "$line" ownerTid worker1Tid "the body owner-lane tid is not worker 1's carrier thread"
  require_eq "$line" ownerWorker 1 "the body owner-lane worker is not 1"
  require_same "$line" bodyFirstTid worker1Tid "the body's first step did not run on worker 1's carrier thread"
  require_diff "$line" bodyFirstTid worker0Tid "the body's first step ran on worker 0"
  require_same "$line" childTid worker1Tid "the body's spawned child did not run on worker 1's carrier thread"
  require_same "$line" postAwaitTid worker1Tid \
    "the body's post-await continuation did not run on worker 1's carrier thread"
  require_same "$line" placeOnResumeTid worker1Tid \
    "the placeOn resumption did not run on worker 1's carrier thread"
  require_same "$line" placeOnBodyTid worker0Tid \
    "the placed body did not run on worker 0's carrier thread"
  require_same "$line" sleepResumeTid worker1Tid \
    "the sleep resume did not run on worker 1's carrier thread"
  require_same "$line" finallyTid worker1Tid "the finalizer did not run on worker 1's carrier thread"
  require_eq "$line" finallyCount 1 "the finalizer did not run exactly once"
  require_same "$line" awaitSharedActionTid worker1Tid \
    "the awaitShared action did not run on worker 1's carrier thread"
  require_same "$line" awaitSharedResumeTid worker1Tid \
    "the awaitShared owner-resume did not run on worker 1's carrier thread"
  require_eq "$line" customRouteCalls 0 "the body used the caller's custom routes"
  require_eq "$line" settlement completed "the body did not settle completed"
  require_not_none "$line" bodyValue "PE8"
  require_same "$line" value bodyValue "the body's value did not cross unchanged"
  require_eq "$line" error none "PE8 recorded an error"
  printf 'pinned-placement-entry-contract|PE8|callerTid=%s|worker0Tid=%s|worker1Tid=%s|bodyFirstTid=%s|childTid=%s|postAwaitTid=%s|placeOnBodyTid=%s|placeOnResumeTid=%s|sleepResumeTid=%s|finallyTid=%s|awaitSharedResumeTid=%s|customRouteCalls=%s\n' \
    "$(field "$line" callerTid)" "$(field "$line" worker0Tid)" "$(field "$line" worker1Tid)" \
    "$(field "$line" bodyFirstTid)" "$(field "$line" childTid)" "$(field "$line" postAwaitTid)" \
    "$(field "$line" placeOnBodyTid)" "$(field "$line" placeOnResumeTid)" \
    "$(field "$line" sleepResumeTid)" "$(field "$line" finallyTid)" \
    "$(field "$line" awaitSharedResumeTid)" "$(field "$line" customRouteCalls)"
}

check_pe9() {
  local line
  line="$(one_row '^pe9\|' "PE9's record")"
  require_nat "$line" "PE9's record" controlBodyRuns controlBodyTid \
    errorBodyRuns errorBodyTid rawBodyRuns rawBodyTid worker0Tid
  require_eq "$line" controlSettlement completed "the control body did not settle completed"
  require_eq "$line" controlBodyRuns 1 "the control body did not run exactly once"
  require_same "$line" controlValue controlBodyValue "the control body's value did not cross unchanged"
  require_eq "$line" errorSettlement failed "the body error did not settle .failed"
  require_eq "$line" errorKind userError "the body error cause was not a userError"
  require_eq "$line" errorText pe9-body-error "the body error payload did not cross unchanged"
  require_eq "$line" errorBodyRuns 1 "the error body did not run exactly once"
  require_eq "$line" rawSettlement failed "the raw body step throw did not settle .failed"
  require_eq "$line" rawKind userError "the raw throw cause was not a userError"
  require_eq "$line" rawText pe9-raw-throw "the raw throw payload did not cross unchanged"
  require_eq "$line" rawBodyRuns 1 "the raw-throw body did not run exactly once"
  require_same "$line" controlBodyTid errorBodyTid "the error body ran on a different thread than the control"
  require_same "$line" errorBodyTid rawBodyTid "the raw-throw body ran on a different thread than the error body"
  require_same "$line" controlBodyTid worker0Tid "the control body did not run on worker 0's carrier thread"
  require_eq "$line" error none "PE9 recorded an error"
  printf 'pinned-placement-entry-contract|PE9|controlSettlement=%s|controlBodyTid=%s|errorSettlement=%s|errorText=%s|rawSettlement=%s|rawText=%s|worker0Tid=%s\n' \
    "$(field "$line" controlSettlement)" "$(field "$line" controlBodyTid)" \
    "$(field "$line" errorSettlement)" "$(field "$line" errorText)" \
    "$(field "$line" rawSettlement)" "$(field "$line" rawText)" "$(field "$line" worker0Tid)"
}

check_pe10() {
  local line
  line="$(one_row '^pe10\|' "PE10's record")"
  require_nat "$line" "PE10's record" finalizerCount finalizerTid postCancelStepRuns losingBodyRuns \
    worker0Tid
  require_eq "$line" cancelResult requested "the ahead-cancel did not answer .requested"
  require_eq "$line" settlement cancelled "the cancelled entry did not settle .cancelled"
  require_eq "$line" cancelReasonText pe10-cancel-reason "the cancellation reason did not match"
  require_eq "$line" finalizerCount 1 "the finalizer did not run exactly once"
  require_same "$line" finalizerTid worker0Tid \
    "the finalizer did not run on worker 0's carrier thread"
  require_eq "$line" stageSeenAtAwait finalizer-complete \
    "the settlement was published before the finalizer completed"
  require_eq "$line" postCancelStepRuns 0 "a post-cancel body step ran"
  require_eq "$line" secondCancel alreadyDone "the post-settlement cancel did not answer .alreadyDone"
  require_eq "$line" losingBodySettlement completed "the losing-cancel body did not settle completed"
  require_eq "$line" losingCancel alreadyDone "the cancel after a completed body did not answer .alreadyDone"
  require_eq "$line" losingBodyRuns 1 "the losing-cancel body did not run exactly once"
  require_eq "$line" error none "PE10 recorded an error"
  printf 'pinned-placement-entry-contract|PE10|cancelResult=%s|settlement=%s|finalizerCount=%s|finalizerTid=%s|stageSeenAtAwait=%s|postCancelStepRuns=%s|secondCancel=%s|losingBodySettlement=%s|losingCancel=%s\n' \
    "$(field "$line" cancelResult)" "$(field "$line" settlement)" "$(field "$line" finalizerCount)" \
    "$(field "$line" finalizerTid)" "$(field "$line" stageSeenAtAwait)" \
    "$(field "$line" postCancelStepRuns)" "$(field "$line" secondCancel)" \
    "$(field "$line" losingBodySettlement)" "$(field "$line" losingCancel)"
}

check_pe11() {
  local line
  line="$(one_row '^pe11\|' "PE11's record")"
  require_nat "$line" "PE11's record" bodyStarted settlementCount bodyRuns bodyTid worker0Tid \
    lateReleaseRan postSleepStepRuns
  require_eq "$line" bodyStarted 1 "the body did not record its start"
  require_eq "$line" settlement laneStopped "the stop race did not settle .laneStopped"
  require_eq "$line" settlementCount 1 "more than one settlement value was observed"
  require_eq "$line" secondAwaitResult laneStopped "the second await did not return .laneStopped"
  require_eq "$line" lateReleaseRan 1 "the harness-clock gate release did not fire"
  require_eq "$line" lateSettlement laneStopped "the late body completion changed the settlement"
  require_eq "$line" cancelAfterStop stopped "cancel after stop did not answer .stopped"
  require_eq "$line" bodyRuns 1 "the body did not record its start exactly once"
  require_eq "$line" postSleepStepRuns 0 "the post-sleep body step ran"
  require_same "$line" bodyTid worker0Tid "the body did not run on worker 0's carrier thread"
  require_eq "$line" error none "PE11 recorded an error"
  printf 'pinned-placement-entry-contract|PE11|bodyStarted=%s|settlement=%s|settlementCount=%s|secondAwaitResult=%s|lateReleaseRan=%s|lateSettlement=%s|cancelAfterStop=%s|bodyRuns=%s|postSleepStepRuns=%s|worker0Tid=%s\n' \
    "$(field "$line" bodyStarted)" "$(field "$line" settlement)" \
    "$(field "$line" settlementCount)" "$(field "$line" secondAwaitResult)" \
    "$(field "$line" lateReleaseRan)" "$(field "$line" lateSettlement)" \
    "$(field "$line" cancelAfterStop)" "$(field "$line" bodyRuns)" \
    "$(field "$line" postSleepStepRuns)" "$(field "$line" worker0Tid)"
}

check_pe12() {
  local line
  line="$(one_row '^pe12\|' "PE12's record")"
  require_nat "$line" "PE12's record" awaitContinuationRuns bodyRanBeforeCancel bodyAfterTid \
    bodyRuns droppedBodyRan droppedBodyTid droppedBodies worker0Tid
  require_eq "$line" awaitContinuationRuns 0 "the cancelled caller await continuation ran"
  require_eq "$line" bodyRanBeforeCancel 1 "the body did not run before the caller cancel"
  require_eq "$line" bodyAfterSettlement completed "the observer did not see the body settle completed"
  require_same "$line" bodyAfterValue bodyValue "the body's value did not cross unchanged"
  require_same "$line" bodyAfterTid worker0Tid "the body did not run on worker 0's carrier thread"
  require_eq "$line" bodyRuns 1 "the body did not run exactly once"
  require_eq "$line" droppedBodyRan 1 "the dropped handle's body did not run exactly once"
  require_same "$line" droppedBodyTid worker0Tid \
    "the dropped handle's body did not run on worker 0's carrier thread"
  require_eq "$line" droppedBodies 1 "the dropped handle's body count was not one"
  require_eq "$line" error none "PE12 recorded an error"
  printf 'pinned-placement-entry-contract|PE12|awaitContinuationRuns=%s|bodyRanBeforeCancel=%s|bodyAfterSettlement=%s|bodyAfterTid=%s|bodyRuns=%s|droppedBodyRan=%s|droppedBodyTid=%s|worker0Tid=%s\n' \
    "$(field "$line" awaitContinuationRuns)" "$(field "$line" bodyRanBeforeCancel)" \
    "$(field "$line" bodyAfterSettlement)" "$(field "$line" bodyAfterTid)" \
    "$(field "$line" bodyRuns)" "$(field "$line" droppedBodyRan)" \
    "$(field "$line" droppedBodyTid)" "$(field "$line" worker0Tid)"
}

check_pe13() {
  local line
  line="$(one_row '^pe13\|' "PE13's record")"
  require_nat "$line" "PE13's record" listenerBefore listenerAfter bodyRuns bodyTid worker0Tid
  require_eq "$line" listenerBefore 0 "a listener was already bound before the scenario"
  require_eq "$line" listenerAfter 0 "a listener was bound during or after the scenario"
  require_eq "$line" settlement completed "the connectionless entry did not settle completed"
  require_eq "$line" bodyRuns 1 "the body did not run exactly once"
  require_same "$line" bodyTid worker0Tid "the body did not run on worker 0's carrier thread"
  require_not_none "$line" bodyValue "PE13"
  require_same "$line" value bodyValue "the body's value did not cross unchanged"
  require_eq "$line" error none "PE13 recorded an error"
  printf 'pinned-placement-entry-contract|PE13|listenerBefore=%s|listenerAfter=%s|settlement=%s|bodyRuns=%s|bodyTid=%s|worker0Tid=%s\n' \
    "$(field "$line" listenerBefore)" "$(field "$line" listenerAfter)" \
    "$(field "$line" settlement)" "$(field "$line" bodyRuns)" \
    "$(field "$line" bodyTid)" "$(field "$line" worker0Tid)"
}

run_pe3() {
  local log="$tmp/pe3.log" port wrc rc crc
  out="$log"
  : >"$log"
  timeout "$watchdog" "$driver" PE3 >"$log" 2>&1 &
  helper_pid=$!
  wait_for_line "$log" '^pe\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^pe|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  timeout "$((watchdog + 60))" python3 - "$port" >"$tmp/pe3-client.log" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    sock.settimeout(None)
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            break
    print("client|mode=hold|eof=1")
finally:
    sock.close()
PY
  crc=$?
  if [ "$crc" -ne 0 ]; then
    cleanup_helper
    setup_error "the loopback client did not run" "$(tail -n 20 "$tmp/pe3-client.log")"
  fi
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  check_pe3
}

build_driver

case "$scenario" in
  PE1) run_plain; check_pe1 ;;
  PE2) run_plain; check_pe2 ;;
  PE3) run_pe3 ;;
  PE4) run_plain; check_pe4 ;;
  PE5) run_plain; check_pe5 ;;
  PE6) run_plain; check_pe6 ;;
  PE7) run_plain; check_pe7 ;;
  PE8) run_plain; check_pe8 ;;
  PE9) run_plain; check_pe9 ;;
  PE10) run_plain; check_pe10 ;;
  PE11) run_plain; check_pe11 ;;
  PE12) run_plain; check_pe12 ;;
  PE13) run_plain; check_pe13 ;;
esac

#!/usr/bin/env bash
#
# The public placement verb contract. See tests/placement-verb-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/placement-verb-contract.sh PV1
#
# PV1: a served pinned handler calls the public `Pinned.placeOn` with the default strict policy on worker 1
# with a multi-step body: the first step records its thread, spawns a child through the public
# `Task.MonadAsync.spawn`, and awaits it; the child records its thread and completes; the post-await
# continuation records its thread and returns the value. The handler's continuation resumes on the connection
# owner (worker 0) with the body's own recorded value; the body's first step, its child, and its post-await
# continuation all run on worker 1's carrier (the firing worker's route).
#
# PV2: a served pinned handler runs three phases under one run and one route. Phase 1 is a default strict
# placement that succeeds (cumulative bodyRuns=1). Phase 2 is a strict placement whose body fails; the body's
# failure arrives as the `Except IO.Error` value the verb returns (channel=exceptValue, bodyRuns=2). Phase 3
# holds mid-step at a gate while the off-carrier caller calls `Sched.Executor.stop`; after the gate releases,
# a strict placement is refused through the pinned error channel (channel=thrown, bodyRuns stays 2), and the
# handler continues on its owner thread. Every handler owner-only IO observation is wrapped in
# `Pinned.handle`, so a wrong-carrier continuation leaves the record's sentinel field intact and the Then
# fails as exit 1 without aborting the route.
#
# PV3: a served pinned handler holds mid-step at a gate while the caller calls `Sched.Executor.stop`; after
# the gate releases, the handler calls the public `Pinned.placeOn` with the explicit `.rerouteShared` policy.
# The lane placement is refused and the body runs once through the shared route (bodyRuns=1), the caller
# resumes once on its owner thread (resumeRuns=1), and the route join plus the fixture's completion fence
# complete without a strand. The arriving settlement is asserted against the stated set: the body's own
# recorded value or the typed closed error (`error:userError`); any other shape fails the Then. The body's
# carrier is recorded, not asserted.
#
# PV4: a served pinned handler places a succeeding body on worker 1; the body's first step records its thread
# and parks awaiting a caller-owned `Task.Join` cell. The caller waits for the body-started record, calls
# `Sched.Executor.stop` (whose inject section takes the verb's settlement registration and places the closed
# item on the owner's lane), and then releases the cell; the body completes and its publication loses. The
# handler settles exactly once with the typed closed error as the returned `Except IO.Error` value
# (channel=exceptValue, kind=userError), not thrown and not the body's value.
#
# Exit: 0 when the selected scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup
# error (build, compile, link, run, watchdog, connection, missing/repeated/malformed record, or a control
# the fixture could not stage).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PLACEMENT_VERB_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PLACEMENT_VERB_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PV1 | PV2 | PV3 | PV4) ;;
  *)
    printf 'setup error: usage: %s PV1|PV2|PV3|PV4\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'placement-verb-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'placement-verb-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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

cleanup_helper() {
  if [ -n "$helper_pid" ] && kill -0 "$helper_pid" 2>/dev/null; then
    kill "$helper_pid" 2>/dev/null || true
    wait "$helper_pid" 2>/dev/null || true
  fi
  helper_pid=""
}
trap 'cleanup_helper; rm -rf "$tmp"' EXIT

helper_source() {
  cat >"$tmp/PlacementVerbContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

namespace PlacementVerbContract

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the flag and
wakes every waiter under the lock the waiter re-checks it under, so no signal is lost. -/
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

/-- A first-wins tagged event: the handler side and the route's completion both signal it, so a caller
waiting for a step that cannot run off-carrier still wakes on the route's completion instead of hanging. -/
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

/-- The payload of an error the caller caught, read from its own constructor rather than through `toString`.
Recorded as a diagnostic and never asserted. -/
private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

/-- Position `i` of a list, or `none`. Written out because a bare `List` in this toolchain has no `get?`
projection. -/
private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

/-- The worker-ordered carrier thread ids of the metered executor; index `i` is worker `i`'s recorded tid. -/
private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

/-- The observed fields of one scenario, keyed by field name. Each key is written by the step that observed
it, and the caller prints the scenario's row only once every field it needs is present (or keeps its initial
`none`/`0` when the step it names never happened). -/
private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def readNat (cell : Std.Mutex Nat) : IO Nat := do
  cell.atomically do pure (← get)

/-- The public owner escape: run one arbitrary IO action on the connection's owner through
`PinnedConn.awaitLeaf`, which is the only caller-facing way to do IO inside a pinned step. -/
private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- Run one handler owner-only IO observation, catching a pinned refusal (the calling step resumed off its
connection owner) as `none`. The scenario record initialises every observed field to its sentinel (`none` or
`0`), so a wrong-carrier continuation leaves the record intact and the shell's own Then fails as exit 1
rather than the route aborting as a setup error. -/
private def ownerTry {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned (Option α) :=
  Runtime.Pinned.handle
    (do
      let v ← ownerIO pc act
      pure (some v))
    (fun _ => pure none)

/-- Start the public group route for `carriers` acceptors on an ephemeral loopback port, publish the port,
and leave the route running on its own task. The route prints its own `pv|group=...` outcome when it
returns. -/
private def startRoute (carriers : Nat) (e : Sched.Executor LeanIn.Task.Item 256)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) (doneGates : List Gate) :
    IO (Task (Except IO.Error Unit)) := do
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) (some 1) true announce body
      for g in doneGates do Gate.signal g "done"
      match outcome with
      | .ok () => say "pv|group=ok"
      | .error err =>
          say s!"pv|group=error|errorKind={errorKind err}|errorText={errorText err}") _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "placement-verb-contract: the route published no address")
  say s!"pv|ready={addr}"
  pure server

/-- A body `Task.EAsync IO.Error α` whose one IO action runs as the body's first step. -/
private def ioBody {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

/-- Await one public `Task.Join` handle as a step of a failing computation. -/
private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) :
    LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k (.ok v) ctx')⟩

/-- The push that fires a deferred join waiter inline with worker index 1 on the resolving thread, so PV4's
release does not depend on post-close executor admission. -/
private def inlineFirePush (worker : Nat) : LeanIn.Task.Item → BaseIO Unit :=
  fun it => do
    let _ ← EIO.toBaseIO (it.fireWith worker)
    pure ()

/-- Call the verb and keep the two arrival shapes structurally apart: a thrown pinned error is the outer
`.error`, a returned body outcome is the outer `.ok` (whose inner `.error` is the body's own failure value).
No message text is matched. -/
private def attemptPlaceOn {α : Type}
    (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

/-- Print the actors row naming the two worker-ordered carrier threads and the off-carrier caller thread. -/
private def printActors (e : Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let tids ← metricTids e
  let w0 := match listAt? tids 0 with
    | some t => toString t
    | none   => "none"
  let w1 := match listAt? tids 1 with
    | some t => toString t
    | none   => "none"
  let caller ← tidNow
  say s!"pv|actors|worker0Tid={w0}|worker1Tid={w1}|callerTid={caller}"

/-- PV1: default strict placement on worker 1 runs the multi-step body on worker 1's carrier: its first
step records its thread, spawns a child through `Task.MonadAsync.spawn`, and awaits it; the child records its
thread and completes; the post-await continuation records its thread and returns the value. The handler
resumes on the connection owner (worker 0) with the body's own recorded value. -/
private def runPV1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let bodyRuns ← Std.Mutex.new 0
  let resumeRuns ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("bodyTid", "none"), ("childTid", "none"), ("bodyLaterTid", "none"),
    ("bodyValue", "none"), ("value", "none"),
    ("error", "none"), ("errorMessage", ""), ("resumeTid", "none")]
  let body : LeanIn.Task.EAsync IO.Error String := do
    let tid ← ioBody tidNow
    let n ← ioBody (bodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1))
    ioBody (rec.put "bodyTid" (toString tid))
    let child : LeanIn.Task.EAsync IO.Error Unit := ioBody do
      let ctid ← tidNow
      rec.put "childTid" (toString ctid)
    let childHandle ← LeanIn.Task.MonadAsync.spawn child
    let _ ← (LeanIn.Task.MonadAwait.await childHandle : LeanIn.Task.EAsync IO.Error Unit)
    let laterTid ← ioBody tidNow
    let v := s!"pv1-body-value-{n}-{laterTid}"
    ioBody (do
      rec.put "bodyLaterTid" (toString laterTid)
      rec.put "bodyValue" v)
    pure v
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let res ← attemptPlaceOn (Runtime.Pinned.placeOn 1 (body := body))
    let resumeTid? ← ownerTry pc tidNow
    let _ ← ownerTry pc (resumeRuns.atomically do modify (fun n => n + 1))
    let rcount? ← ownerTry pc (readNat resumeRuns)
    let _ ← ownerTry pc (do
      match resumeTid? with
      | some tid => rec.put "resumeTid" (toString tid)
      | none => pure ()
      match rcount? with
      | some rcount => rec.put "resumeRuns" (toString rcount)
      | none => pure ()
      match res with
      | .error err =>
          rec.put "error" s!"thrown:{errorKind err}"
          rec.put "errorMessage" (errorText err)
      | .ok (.ok v) =>
          rec.put "value" v
      | .ok (.error err) =>
          rec.put "error" s!"exceptValue:{errorKind err}"
          rec.put "errorMessage" (errorText err))
    pure ()
  let server ← startRoute 2 e handler []
  let _ ← IO.wait server
  printActors e
  let bodyTid ← rec.finding "bodyTid"
  let childTid ← rec.finding "childTid"
  let bodyLaterTid ← rec.finding "bodyLaterTid"
  let bodyValue ← rec.finding "bodyValue"
  let value ← rec.finding "value"
  let error ← rec.finding "error"
  let errorMessage ← rec.finding "errorMessage"
  let resumeTid ← rec.finding "resumeTid"
  let bodyRunCount ← readNat bodyRuns
  let resumeRunCount ← readNat resumeRuns
  say (s!"pv1|bodyTid={bodyTid}|childTid={childTid}|bodyLaterTid={bodyLaterTid}" ++
    s!"|resumeTid={resumeTid}|bodyValue={bodyValue}|value={value}" ++
    s!"|bodyRuns={bodyRunCount}|resumeRuns={resumeRunCount}" ++
    s!"|error={error}|errorMessage={errorMessage}")
  return 0

/-- PV2: three phases in one run and one route. Phase 1: default strict success (bodyRuns=1). Phase 2: a
strict placement whose body fails arrives as the returned `Except IO.Error` value (channel=exceptValue,
bodyRuns=2). Phase 3: the caller stops the executor while the handler holds at a gate; the strict placement
is refused through the pinned error channel (channel=thrown, bodyRuns stays 2) and the handler continues on
its owner thread. The contrast runs before the stop because post-stop no lane body can run. Every view of the
handler's own IO goes through `ownerTry`, so an off-owner continuation leaves the record's sentinel fields
intact and the shell's Then fails as exit 1 instead of aborting the route. -/
private def runPV2 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let bodyRuns ← Std.Mutex.new 0
  let gateRelease ← Event.new
  let gateOrDone ← Gate.new
  let rec ← Rec.new [
    ("phase1BodyTid", "none"), ("phase1BodyValue", "none"), ("phase1Value", "none"),
    ("phase1Channel", "none"), ("phase1Kind", "none"), ("phase1Message", ""),
    ("phase1BodyRuns", "0"),
    ("phase2BodyTid", "none"), ("phase2Value", "none"),
    ("phase2Channel", "none"), ("phase2Kind", "none"), ("phase2Message", ""),
    ("phase2BodyRuns", "0"),
    ("phase3Channel", "none"), ("phase3Kind", "none"), ("phase3Message", ""),
    ("phase3BodyRuns", "0"), ("postRefusalTid", "none")]
  let body1 : LeanIn.Task.EAsync IO.Error String := ioBody do
    let tid ← tidNow
    let n ← bodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1)
    let v := s!"pv2-phase1-body-{n}-{tid}"
    rec.put "phase1BodyTid" (toString tid)
    rec.put "phase1BodyValue" v
    pure v
  let recordFail : LeanIn.Task.EAsync IO.Error Unit :=
    LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (do
      let tid ← tidNow
      bodyRuns.atomically do modify (fun n => n + 1)
      rec.put "phase2BodyTid" (toString tid) : IO Unit))
  let body2 : LeanIn.Task.EAsync IO.Error String :=
    recordFail >>= fun _ => LeanIn.Task.EAsync.fail (IO.userError "pv2-phase2-body-failure")
  let body3 : LeanIn.Task.EAsync IO.Error String := ioBody do
    let tid ← tidNow
    bodyRuns.atomically do modify (fun n => n + 1)
    rec.put "phase3BodyTid" (toString tid)
    pure "pv2-phase3-body-value"
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    -- Phase 1: default strict accepted success.
    let res1 ← attemptPlaceOn (Runtime.Pinned.placeOn 1 (body := body1))
    let obs1? ← ownerTry pc (do
      let runs1 ← readNat bodyRuns
      rec.put "phase1BodyRuns" (toString runs1)
      match res1 with
      | .error err =>
          rec.put "phase1Channel" "thrown"
          rec.put "phase1Kind" (errorKind err)
          rec.put "phase1Message" (errorText err)
      | .ok (.ok v) =>
          rec.put "phase1Channel" "value"
          rec.put "phase1Value" v
      | .ok (.error err) =>
          rec.put "phase1Channel" "exceptValue"
          rec.put "phase1Kind" (errorKind err)
          rec.put "phase1Message" (errorText err) : IO Unit)
    match obs1? with
    | none => pure ()
    | some () =>
      -- Phase 2: strict placement whose body itself fails, before the stop.
      let res2 ← attemptPlaceOn
        (Runtime.Pinned.placeOn 1 Runtime.Pinned.PlacementPolicy.strict body2)
      let obs2? ← ownerTry pc (do
        let runs2 ← readNat bodyRuns
        rec.put "phase2BodyRuns" (toString runs2)
        match res2 with
        | .error err =>
            rec.put "phase2Channel" "thrown"
            rec.put "phase2Kind" (errorKind err)
            rec.put "phase2Message" (errorText err)
        | .ok (.ok v) =>
            rec.put "phase2Channel" "value"
            rec.put "phase2Value" v
        | .ok (.error err) =>
            rec.put "phase2Channel" "exceptValue"
            rec.put "phase2Kind" (errorKind err)
            rec.put "phase2Message" (errorText err) : IO Unit)
      match obs2? with
      | none => pure ()
      | some () =>
        -- Hold mid-step while the off-carrier caller stops the executor.
        let held? ← ownerTry pc (Gate.signal gateOrDone "held")
        match held? with
        | none => pure ()
        | some () =>
          let _ ← ownerTry pc (Event.wait gateRelease)
          -- Phase 3: strict placement after the stop is refused through the pinned error channel.
          let res3 ← attemptPlaceOn
            (Runtime.Pinned.placeOn 1 Runtime.Pinned.PlacementPolicy.strict body3)
          let _ ← ownerTry pc (do
            let runs3 ← readNat bodyRuns
            let postTid ← tidNow
            rec.put "phase3BodyRuns" (toString runs3)
            rec.put "postRefusalTid" (toString postTid)
            match res3 with
            | .error err =>
                rec.put "phase3Channel" "thrown"
                rec.put "phase3Kind" (errorKind err)
                rec.put "phase3Message" (errorText err)
            | .ok (.ok v) =>
                rec.put "phase3Channel" "value"
                rec.put "phase3Value" v
            | .ok (.error err) =>
                rec.put "phase3Channel" "exceptValue"
                rec.put "phase3Kind" (errorKind err)
                rec.put "phase3Message" (errorText err) : IO Unit)
          pure ()
  let server ← startRoute 2 e handler [gateOrDone]
  let tag ← Gate.wait gateOrDone
  if tag == "held" then
    e.stop
    Event.signal gateRelease
  let _ ← IO.wait server
  printActors e
  let phase1BodyTid ← rec.finding "phase1BodyTid"
  let phase1BodyValue ← rec.finding "phase1BodyValue"
  let phase1Value ← rec.finding "phase1Value"
  let phase1Channel ← rec.finding "phase1Channel"
  let phase1Kind ← rec.finding "phase1Kind"
  let phase1Message ← rec.finding "phase1Message"
  let phase1BodyRuns ← rec.finding "phase1BodyRuns"
  let phase2BodyTid ← rec.finding "phase2BodyTid"
  let phase2Value ← rec.finding "phase2Value"
  let phase2Channel ← rec.finding "phase2Channel"
  let phase2Kind ← rec.finding "phase2Kind"
  let phase2Message ← rec.finding "phase2Message"
  let phase2BodyRuns ← rec.finding "phase2BodyRuns"
  let phase3Channel ← rec.finding "phase3Channel"
  let phase3Kind ← rec.finding "phase3Kind"
  let phase3Message ← rec.finding "phase3Message"
  let phase3BodyRuns ← rec.finding "phase3BodyRuns"
  let postRefusalTid ← rec.finding "postRefusalTid"
  say (s!"pv2|phase1BodyTid={phase1BodyTid}|phase1BodyValue={phase1BodyValue}" ++
    s!"|phase1Value={phase1Value}|phase1Channel={phase1Channel}|phase1Kind={phase1Kind}" ++
    s!"|phase1Message={phase1Message}|phase1BodyRuns={phase1BodyRuns}" ++
    s!"|phase2BodyTid={phase2BodyTid}|phase2Value={phase2Value}|phase2Channel={phase2Channel}" ++
    s!"|phase2Kind={phase2Kind}|phase2Message={phase2Message}|phase2BodyRuns={phase2BodyRuns}" ++
    s!"|phase3Channel={phase3Channel}|phase3Kind={phase3Kind}|phase3Message={phase3Message}" ++
    s!"|phase3BodyRuns={phase3BodyRuns}|postRefusalTid={postRefusalTid}")
  return 0

/-- PV3: the explicit reroute policy in the post-stop regime. The lane placement is refused, the body runs
once through the shared route, and the handler resumes once on its owner thread. The body's own recorded
value is bound into the arriving `value:<v>` settlement; the asserted set is that value or the typed closed
settlement `error:userError`. The body's carrier is recorded, not asserted. A strand leaves the completion
gate unset and is bounded by the watchdog; a wrong-carrier handler observation leaves the record's sentinel
and route completion wakes the gate so the Then fails as exit 1. -/
private def runPV3 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let bodyRuns ← Std.Mutex.new 0
  let resumeRuns ← Std.Mutex.new 0
  let gateRelease ← Event.new
  let gateOrDone ← Gate.new
  let resumeOrDone ← Gate.new
  let rec ← Rec.new [
    ("bodyTid", "none"), ("bodyValue", "none"), ("resumeTid", "none"),
    ("outcome", "none"), ("outcomeMessage", "")]
  let body : LeanIn.Task.EAsync IO.Error String := ioBody do
    let tid ← tidNow
    let n ← bodyRuns.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1)
    let v := s!"pv3-body-value-{n}-{tid}"
    rec.put "bodyTid" (toString tid)
    rec.put "bodyValue" v
    pure v
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let held? ← ownerTry pc (Gate.signal gateOrDone "held")
    match held? with
    | none => pure ()
    | some () =>
      let wait? ← ownerTry pc (Event.wait gateRelease)
      match wait? with
      | none => pure ()
      | some () =>
        let res ← attemptPlaceOn
          (Runtime.Pinned.placeOn 1 Runtime.Pinned.PlacementPolicy.rerouteShared body)
        let obs? ← ownerTry pc (do
          let tid ← tidNow
          resumeRuns.atomically do modify (fun n => n + 1)
          let rcount ← readNat resumeRuns
          rec.put "resumeTid" (toString tid)
          rec.put "resumeRuns" (toString rcount)
          match res with
          | .error err =>
              rec.put "outcome" s!"thrown:{errorKind err}"
              rec.put "outcomeMessage" (errorText err)
          | .ok (.ok v) =>
              rec.put "outcome" s!"value:{v}"
          | .ok (.error err) =>
              rec.put "outcome" s!"error:{errorKind err}"
              rec.put "outcomeMessage" (errorText err) : IO Unit)
        match obs? with
        | none => pure ()
        | some () =>
          let _ ← ownerTry pc (Gate.signal resumeOrDone "resumed")
          pure ()
  let server ← startRoute 2 e handler [gateOrDone, resumeOrDone]
  let first ← Gate.wait gateOrDone
  if first == "held" then
    e.stop
    Event.signal gateRelease
    let _ ← Gate.wait resumeOrDone
  let _ ← IO.wait server
  printActors e
  let bodyTid ← rec.finding "bodyTid"
  let bodyValue ← rec.finding "bodyValue"
  let resumeTid ← rec.finding "resumeTid"
  let resumeRunCount ← readNat resumeRuns
  let outcome ← rec.finding "outcome"
  let outcomeMessage ← rec.finding "outcomeMessage"
  let bodyRunCount ← readNat bodyRuns
  say (s!"pv3|bodyRuns={bodyRunCount}|resumeRuns={resumeRunCount}|resumeTid={resumeTid}" ++
    s!"|bodyTid={bodyTid}|bodyValue={bodyValue}|outcome={outcome}" ++
    s!"|outcomeMessage={outcomeMessage}")
  return 0

/-- PV4: the close-race settlement. The handler places a succeeding body on worker 1; the body's first step
records its thread and parks awaiting a caller-owned `Task.Join` cell; the caller waits for the body-started
signal, calls `Sched.Executor.stop` (taking the verb's settlement registration and placing the closed item on
the owner's lane), and then releases the cell. The body completes and its publication loses the arbitration.
The handler settles once with the typed closed error as the returned `Except IO.Error` value. -/
private def runPV4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let bodyRuns ← Std.Mutex.new 0
  let resumeRuns ← Std.Mutex.new 0
  let bodyOrDone ← Gate.new
  let parkCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let rec ← Rec.new [
    ("bodyTid", "none"), ("resumeTid", "none"),
    ("channel", "none"), ("kind", "none"), ("message", "")]
  let body : LeanIn.Task.EAsync IO.Error String := do
    let tid ← ioBody tidNow
    ioBody (bodyRuns.atomically do modify (fun n => n + 1))
    ioBody (rec.put "bodyTid" (toString tid))
    ioBody (Gate.signal bodyOrDone "body")
    let _ ← awaitJoin parkCell
    pure "pv4-body-value"
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let res ← attemptPlaceOn (Runtime.Pinned.placeOn 1 (body := body))
    let resumeTid? ← ownerTry pc tidNow
    let _ ← ownerTry pc (resumeRuns.atomically do modify (fun n => n + 1))
    let rcount? ← ownerTry pc (readNat resumeRuns)
    let _ ← ownerTry pc (do
      match resumeTid? with
      | some tid => rec.put "resumeTid" (toString tid)
      | none => pure ()
      match rcount? with
      | some rcount => rec.put "resumeRuns" (toString rcount)
      | none => pure ()
      match res with
      | .error err =>
          rec.put "channel" "thrown"
          rec.put "kind" (errorKind err)
          rec.put "message" (errorText err)
      | .ok (.ok v) =>
          rec.put "channel" "value"
          rec.put "kind" "none"
          rec.put "message" v
      | .ok (.error err) =>
          rec.put "channel" "exceptValue"
          rec.put "kind" (errorKind err)
          rec.put "message" (errorText err))
    pure ()
  let server ← startRoute 2 e handler [bodyOrDone]
  let tag ← Gate.wait bodyOrDone
  if tag == "body" then
    e.stop
    LeanIn.Task.Join.resolve parkCell (inlineFirePush 1) ()
  let _ ← IO.wait server
  printActors e
  let bodyTid ← rec.finding "bodyTid"
  let resumeTid ← rec.finding "resumeTid"
  let channel ← rec.finding "channel"
  let kind ← rec.finding "kind"
  let message ← rec.finding "message"
  let bodyRunCount ← readNat bodyRuns
  let resumeRunCount ← readNat resumeRuns
  say (s!"pv4|bodyTid={bodyTid}|bodyRuns={bodyRunCount}|resumeRuns={resumeRunCount}" ++
    s!"|resumeTid={resumeTid}|channel={channel}|kind={kind}|message={message}")
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "PV1" :: _ => runPV1
  | "PV2" :: _ => runPV2
  | "PV3" :: _ => runPV3
  | "PV4" :: _ => runPV4
  | _ =>
      say "pv|usage=PV1|PV2|PV3|PV4"
      return 2

end PlacementVerbContract

public def main (args : List String) : IO UInt32 :=
  try
    PlacementVerbContract.main args
  catch err =>
    IO.eprintln s!"placement-verb-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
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
  bounded_build lake env lean --stdin -c "$tmp/PlacementVerbContract.c" \
    <"$tmp/PlacementVerbContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PlacementVerbContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/placementVerb" "$tmp/PlacementVerbContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/placementVerb" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/placementVerb"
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

# client_run <port> <mode> <out> — one loopback client. In `hold` mode it connects, writes nothing, and
# reads to the server's close, so the serving route admits the handler and the client observes EOF when the
# connection body finishes. The client is only the peer; no assertion is made on its bytes.
client_run() {
  local port="$1" mode="$2" out="$3"
  if ! timeout "$((watchdog + 60))" python3 - "$port" "$mode" >"$out" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
mode = sys.argv[2]

sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    sock.settimeout(None)
    payload = b""
    if mode == "sent":
        payload = b"pv-probe\n"
        sock.sendall(payload)
    reply = b""
    eof = 0
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            eof = 1
            break
        reply += chunk
    print("client|mode=%s|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d"
          % (mode, payload.hex(), len(payload), reply.hex(), len(reply), eof))
finally:
    sock.close()
PY
  then
    setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
  fi
}

start_scenario() {
  local name="$1" log="$2"
  : >"$log"
  timeout "$watchdog" "$driver" "$name" >"$log" 2>&1 &
  helper_pid=$!
}

ready_port() {
  local log="$1" wrc port
  wait_for_line "$log" '^pv\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^pv|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  printf '%s' "$port"
}

finish_scenario() {
  local log="$1" rc
  wait "$helper_pid"
  rc=$?
  helper_pid=""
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

require_group_ok() {
  local log="$1" n
  n="$(grep -c '^pv|group=ok$' "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "the route did not report one clean completion (found $n)" \
      "$(grep '^pv|group=' "$log" || true)" "$(tail -n 20 "$log")"
}

require_group_recorded() {
  local log="$1" n
  n="$(grep -c '^pv|group=' "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "the route did not report one completion (found $n)" \
      "$(grep '^pv|group=' "$log" || true)" "$(tail -n 20 "$log")"
}

actors_row() {
  local line
  line="$(one_row '^pv\|actors\|' 'the actors record')"
  require_nat "$line" "the actors record" worker0Tid worker1Tid callerTid
  printf '%s' "$line"
}

check_pv1() {
  local log="$1" line actors body_runs resume_runs
  line="$(one_row '^pv1\|' "PV1's record")"
  actors="$(actors_row)"
  require_nat "$line" "PV1's record" bodyRuns resumeRuns
  body_runs="$(field "$line" bodyRuns)"
  resume_runs="$(field "$line" resumeRuns)"
  # No caught error is recorded.
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "PV1 recorded a caught error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  # The body's steps ran exactly once each and on worker 1's carrier: the first step, the spawned child, and
  # the post-await continuation (the firing worker's route, not the caller's captured route). The handler's
  # continuation ran exactly once on the connection owner (worker 0).
  [ "$body_runs" = "1" ] ||
    assertion_failed "the body ran $body_runs time(s), not exactly once" "record: $line"
  [ "$resume_runs" = "1" ] ||
    assertion_failed "the handler's continuation ran $resume_runs time(s), not exactly once" "record: $line"
  [ "$(field "$line" bodyTid)" = "$(field "$actors" worker1Tid)" ] ||
    assertion_failed "the body's first step did not run on worker 1's carrier thread" \
      "bodyTid=$(field "$line" bodyTid)" "worker1Tid=$(field "$actors" worker1Tid)" "record: $line"
  [ "$(field "$line" childTid)" = "$(field "$actors" worker1Tid)" ] ||
    assertion_failed "the body's spawned child did not run on worker 1's carrier thread" \
      "childTid=$(field "$line" childTid)" "worker1Tid=$(field "$actors" worker1Tid)" "record: $line"
  [ "$(field "$line" bodyLaterTid)" = "$(field "$actors" worker1Tid)" ] ||
    assertion_failed "the body's post-await continuation did not run on worker 1's carrier thread" \
      "bodyLaterTid=$(field "$line" bodyLaterTid)" "worker1Tid=$(field "$actors" worker1Tid)" \
      "record: $line"
  [ "$(field "$line" resumeTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "the handler's continuation did not run on the connection owner thread" \
      "resumeTid=$(field "$line" resumeTid)" "worker0Tid=$(field "$actors" worker0Tid)" "record: $line"
  # The body's own recorded value crossed unchanged; bind both operands to their fields.
  [ "$(field "$line" bodyValue)" != "none" ] && [ -n "$(field "$line" bodyValue)" ] ||
    setup_error "the body recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" value)" = "$(field "$line" bodyValue)" ] ||
    assertion_failed "the body's value did not cross unchanged" \
      "value=$(field "$line" value)" "bodyValue=$(field "$line" bodyValue)" "record: $line"
  printf 'placement-verb-contract|PV1|bodyTid=%s|childTid=%s|bodyLaterTid=%s|resumeTid=%s|value=%s|bodyRuns=%s|resumeRuns=%s\n' \
    "$(field "$line" bodyTid)" "$(field "$line" childTid)" "$(field "$line" bodyLaterTid)" \
    "$(field "$line" resumeTid)" "$(field "$line" value)" "$body_runs" "$resume_runs"
}

check_pv2() {
  local log="$1" line actors
  line="$(one_row '^pv2\|' "PV2's record")"
  actors="$(actors_row)"
  require_nat "$line" "PV2's record" phase1BodyRuns phase2BodyRuns phase3BodyRuns
  # Phase 1: the accepted strict placement is the affirmative control for the same detectors.
  [ "$(field "$line" phase1Channel)" = "value" ] ||
    assertion_failed "PV2 phase 1 strict placement did not return the body's value" "record: $line"
  [ "$(field "$line" phase1BodyRuns)" = "1" ] ||
    assertion_failed "PV2 phase 1 cumulative bodyRuns was $(field "$line" phase1BodyRuns), expected 1" \
      "record: $line"
  [ "$(field "$line" phase1BodyTid)" = "$(field "$actors" worker1Tid)" ] ||
    assertion_failed "PV2 phase 1 body did not run on worker 1's carrier thread" \
      "phase1BodyTid=$(field "$line" phase1BodyTid)" "worker1Tid=$(field "$actors" worker1Tid)" \
      "record: $line"
  [ "$(field "$line" phase1BodyValue)" != "none" ] && [ -n "$(field "$line" phase1BodyValue)" ] ||
    setup_error "PV2 phase 1 body recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" phase1Value)" = "$(field "$line" phase1BodyValue)" ] ||
    assertion_failed "PV2 phase 1 body's value did not cross unchanged" \
      "phase1Value=$(field "$line" phase1Value)" \
      "phase1BodyValue=$(field "$line" phase1BodyValue)" "record: $line"
  # Phase 2: a failing body is a returned Except value, not a thrown error, and its body ran.
  [ "$(field "$line" phase2Channel)" = "exceptValue" ] ||
    assertion_failed "PV2 phase 2 body failure arrived as '$(field "$line" phase2Channel)', not the returned exceptValue" \
      "phase2Message=$(field "$line" phase2Message)" "record: $line"
  [ "$(field "$line" phase2Kind)" = "userError" ] ||
    assertion_failed "PV2 phase 2 body failure was '$(field "$line" phase2Kind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" phase2BodyRuns)" = "2" ] ||
    assertion_failed "PV2 phase 2 cumulative bodyRuns was $(field "$line" phase2BodyRuns), expected 2" \
      "record: $line"
  [ "$(field "$line" phase2BodyTid)" = "$(field "$actors" worker1Tid)" ] ||
    assertion_failed "PV2 phase 2 failing body did not run on worker 1's carrier thread" \
      "phase2BodyTid=$(field "$line" phase2BodyTid)" "worker1Tid=$(field "$actors" worker1Tid)" \
      "record: $line"
  # Phase 3: the post-stop strict refusal is thrown, the refused body never ran, and the handler continued on
  # its owner thread. Message text is diagnostic and never asserted.
  [ "$(field "$line" phase3Channel)" = "thrown" ] ||
    assertion_failed "PV2 phase 3 refusal arrived as '$(field "$line" phase3Channel)', not thrown" \
      "phase3Message=$(field "$line" phase3Message)" "record: $line"
  [ "$(field "$line" phase3Kind)" = "userError" ] ||
    assertion_failed "PV2 phase 3 refusal was '$(field "$line" phase3Kind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" phase3BodyRuns)" = "2" ] ||
    assertion_failed "PV2 phase 3 cumulative bodyRuns changed to $(field "$line" phase3BodyRuns); the refused body ran" \
      "record: $line"
  [ "$(field "$line" postRefusalTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "the handler did not continue on its owner thread after the refusal" \
      "postRefusalTid=$(field "$line" postRefusalTid)" \
      "worker0Tid=$(field "$actors" worker0Tid)" "record: $line"
  printf 'placement-verb-contract|PV2|phase1Value=%s|phase2Channel=%s|phase3Channel=%s|bodyRuns=%s\n' \
    "$(field "$line" phase1Value)" "$(field "$line" phase2Channel)" \
    "$(field "$line" phase3Channel)" "$(field "$line" phase3BodyRuns)"
}

check_pv3() {
  local log="$1" line actors body_runs resume_runs body_value outcome
  line="$(one_row '^pv3\|' "PV3's record")"
  actors="$(actors_row)"
  require_nat "$line" "PV3's record" bodyRuns resumeRuns
  body_runs="$(field "$line" bodyRuns)"
  resume_runs="$(field "$line" resumeRuns)"
  # The rerouted body ran exactly once and the caller resumed exactly once on its owner thread. The body's
  # carrier is recorded, not asserted.
  [ "$body_runs" = "1" ] ||
    assertion_failed "the rerouted body ran $body_runs time(s), not exactly once" "record: $line"
  [ "$resume_runs" = "1" ] ||
    assertion_failed "the caller resumed $resume_runs time(s), not exactly once" "record: $line"
  [ "$(field "$line" resumeTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "the resumed step did not run on the connection owner thread" \
      "resumeTid=$(field "$line" resumeTid)" "worker0Tid=$(field "$actors" worker0Tid)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "PV3's body recorded no value; the value relation was not staged" "record: $line"
  # The arriving settlement is asserted against the stated set: the body's own recorded value, bound to the
  # field the body recorded, or the typed closed settlement. Any other shape, including a thrown placement
  # refusal, fails the Then.
  outcome="$(field "$line" outcome)"
  case "$outcome" in
    error:userError) ;;
    value:*)
      [ "$outcome" = "value:$body_value" ] ||
        assertion_failed "PV3's arriving value settlement '$outcome' is not the body's own recorded value 'value:$body_value'" \
          "bodyValue=$body_value" "record: $line"
      ;;
    *)
      assertion_failed "PV3's arriving settlement '$outcome' is not in the stated set (value:<body-recorded value> or error:userError)" \
        "outcomeMessage=$(field "$line" outcomeMessage)" "record: $line"
      ;;
  esac
  printf 'placement-verb-contract|PV3|bodyRuns=%s|resumeRuns=%s|resumeTid=%s|bodyTid=%s|outcome=%s\n' \
    "$body_runs" "$resume_runs" "$(field "$line" resumeTid)" \
    "$(field "$line" bodyTid)" "$outcome"
}

check_pv4() {
  local log="$1" line actors body_runs resume_runs
  line="$(one_row '^pv4\|' "PV4's record")"
  actors="$(actors_row)"
  require_nat "$line" "PV4's record" bodyRuns resumeRuns
  body_runs="$(field "$line" bodyRuns)"
  resume_runs="$(field "$line" resumeRuns)"
  # The body ran exactly once and the caller settled exactly once on its owner thread.
  [ "$body_runs" = "1" ] ||
    assertion_failed "PV4's body ran $body_runs time(s), not exactly once" "record: $line"
  [ "$resume_runs" = "1" ] ||
    assertion_failed "PV4's caller resumed $resume_runs time(s), not exactly once" "record: $line"
  [ "$(field "$line" resumeTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "PV4's resumed step did not run on the connection owner thread" \
      "resumeTid=$(field "$line" resumeTid)" "worker0Tid=$(field "$actors" worker0Tid)" "record: $line"
  # The close won the arbitration: the settlement is the typed closed error arriving as the returned
  # Except IO.Error value, not a thrown error and not the body's value. Message text is diagnostic.
  [ "$(field "$line" channel)" = "exceptValue" ] ||
    assertion_failed "PV4's close-race settlement arrived as '$(field "$line" channel)', not the returned exceptValue" \
      "message=$(field "$line" message)" "record: $line"
  [ "$(field "$line" kind)" = "userError" ] ||
    assertion_failed "PV4's close-race settlement was '$(field "$line" kind)', not a typed userError" \
      "record: $line"
  printf 'placement-verb-contract|PV4|bodyRuns=%s|resumeRuns=%s|resumeTid=%s|channel=%s|kind=%s\n' \
    "$body_runs" "$resume_runs" "$(field "$line" resumeTid)" \
    "$(field "$line" channel)" "$(field "$line" kind)"
}

check_actors_distinct() {
  local actors="$1"
  [ "$(field "$actors" worker0Tid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the two workers recorded one thread id; the scenario was not staged" "actors: $actors"
  [ "$(field "$actors" callerTid)" != "$(field "$actors" worker0Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the caller thread is a carrier thread; the off-carrier caller was not staged" \
      "actors: $actors"
}

run_pv1() {
  local log="$tmp/pv1.log" port
  out="$log"
  start_scenario PV1 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/pv1-client.log"
  finish_scenario "$log"
  require_group_ok "$log"
  check_actors_distinct "$(actors_row)"
  check_pv1 "$log"
}

run_pv2() {
  local log="$tmp/pv2.log" port
  out="$log"
  start_scenario PV2 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/pv2-client.log"
  finish_scenario "$log"
  require_group_recorded "$log"
  check_actors_distinct "$(actors_row)"
  check_pv2 "$log"
}

run_pv3() {
  local log="$tmp/pv3.log" port
  out="$log"
  start_scenario PV3 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/pv3-client.log"
  finish_scenario "$log"
  require_group_recorded "$log"
  check_actors_distinct "$(actors_row)"
  check_pv3 "$log"
}

run_pv4() {
  local log="$tmp/pv4.log" port
  out="$log"
  start_scenario PV4 "$log"
  port="$(ready_port "$log")"
  client_run "$port" hold "$tmp/pv4-client.log"
  finish_scenario "$log"
  require_group_recorded "$log"
  check_actors_distinct "$(actors_row)"
  check_pv4 "$log"
}

build_driver

case "$scenario" in
  PV1) run_pv1 ;;
  PV2) run_pv2 ;;
  PV3) run_pv3 ;;
  PV4) run_pv4 ;;
esac

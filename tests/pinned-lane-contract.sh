#!/usr/bin/env bash
#
# Owner-only pinned lane contract. See tests/pinned-lane-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run both scenarios of the combined check:
#
#   nix develop -c bash tests/pinned-lane-contract.sh PL1-PL2
#
# PL2 runs first so its records exist whether or not PL1's assertion fails: it is the affirmative control
# for the foreign pinned delivery, which is unchanged between the two trees this contract compares. PL1 is
# the owner delivery's contract and the only assertion this check expects to red on the old route.
#
# PL1: one public group connection on worker 0 registers an awaited pinned receive; a worker-0 chain keeps the
# carrier inside a step that has just polled the loop and delivered the completion into the lane; the test
# client sends only after the baseline reading. A lane-2 `park` waiter (worker 2 has no carrier) is recorded
# before that delivery, so the old always-foreign owner push broadcasts to it. The record carries
# `pinnedBroadcastsBeforeOwner` and `pinnedBroadcastsAfterOwner`, and the scenario's own Then is
# `pinnedBroadcastsAfterOwner - pinnedBroadcastsBeforeOwner == 0`.
#
# PL2: the same public group route registers a pinned receive with a deadline whose clock only stores the fire;
# worker 1 invokes that fire after the registration barrier and with a lane-0 waiter parked, and the record
# names the fire's worker (1), the connection owner's worker (0) and the resuming worker (0), with the foreign
# delivery's broadcast counted while that waiter is parked.
#
# Exit: 0 when the selected scenarios' records hold; 1 when a scenario's own assertion fails; 2 on a setup
# error (build, run, watchdog, connection, or an absent/repeated/malformed record).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
# The scenario whose assertions are being checked, for the failure line: `PL1-PL2` is one command but the
# two records are asserted separately.
label="$scenario"
readonly watchdog="${LEANIN_PINNED_LANE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_LANE_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PL1 | PL2 | PL1-PL2) ;;
  *)
    printf 'setup error: usage: %s PL1|PL2|PL1-PL2\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-lane-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-lane-contract: %s assertion failed: %s\n' "$label" "$1" >&2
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
[[ -f LeanIn/Runtime/Multi.lean ]] || setup_error "LeanIn/Runtime/Multi.lean is absent"
[[ -d .lake/packages ]] ||
  setup_error ".lake/packages is absent; run 'nix develop -c lake build controls' in this checkout first" \
    "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"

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
  cat >"$tmp/PinnedLane.lean" <<'LEAN'
module

import LeanIn

open LeanIn

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the flag
and wakes every waiter under the lock the waiter re-checks it under, so no signal is missed. -/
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

private def natText (n : Option Nat) : String :=
  match n with
  | some v => toString v
  | none   => "none"

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Lower-case hexadecimal of every byte, with no separators. The record states the length separately, so a
retained newline or a trailing byte is visible rather than folded away. -/
private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

/-- The worker index whose carrier recorded `tid`, by equality against the worker-ordered metrics. The tid
is never used as an index. -/
private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

/-- Position `i` of a list, or `none`. Written out because a bare `List` in this toolchain has no
`get?` projection. -/
private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def laneLen (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  match listAt? s.pinned i with
  | some lane => lane.length
  | none      => 0

private def takenAt (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (listAt? s.pinnedTaken i).getD 0

private def metricList (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Sched.CarrierCounters) := do
  match ← e.metrics with
  | some ms => pure ms
  | none    => throw (IO.userError "pinned-lane-contract: the executor is not metered")

private def counterAt (ms : List Sched.CarrierCounters) (i : Nat) : Sched.CarrierCounters :=
  match listAt? ms i with
  | some c => c
  | none   => {}

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  return (← metricList e).map (fun c => c.tid.toNat)

private def getNat (cell : Std.Mutex (Option Nat)) : IO Nat := do
  return (← cell.atomically do pure (← get)).getD 0

private def getString (cell : Std.Mutex (Option String)) : IO String := do
  return (← cell.atomically do pure (← get)).getD "none"

/-- The public owner escape: run one arbitrary IO action on the connection's owner through
`PinnedConn.awaitLeaf`, the only caller-facing way to do IO inside a pinned step. Its completion re-enters the
step through the connection's installed owner route. -/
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

private partial def waitParkedExactly (e : Sched.Executor LeanIn.Task.Item 256) (want : Nat) (fuel : Nat) :
    IO (Option (Sched.Snapshot LeanIn.Task.Item 256)) := do
  let s ← e.snapshot
  if s.parked == want then return some s
  if fuel == 0 then return none
  IO.sleep 5
  waitParkedExactly e want (fuel - 1)

/-- Wait until the probe has either recorded itself (the parked count rose above `baseline`) or its `park`
returned. The first hit is reported; neither is a setup error at the caller. -/
private partial def waitProbe (e : Sched.Executor LeanIn.Task.Item 256) (baseline : Nat)
    (returnedRef : IO.Ref Bool) (fuel : Nat) : IO (Bool × Bool) := do
  if ← returnedRef.get then return (false, true)
  let s ← e.snapshot
  if s.parked > baseline then return (true, false)
  if fuel == 0 then return (false, false)
  IO.sleep 5
  waitProbe e baseline returnedRef (fuel - 1)

private def poolInFlight (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  match listAt? s.workers i with
  | some p => p.inFlight
  | none   => 0

/-- Wait until worker `i`'s pool and pinned lane are empty, so a `park` probe on that worker records
instead of refusing for available work. -/
private partial def waitWorkerIdle (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) (fuel : Nat) :
    IO (Option (Sched.Snapshot LeanIn.Task.Item 256)) := do
  let s ← e.snapshot
  if poolInFlight s i == 0 && laneLen s i == 0 then return some s
  if fuel == 0 then return none
  IO.sleep 5
  waitWorkerIdle e i (fuel - 1)

/-- Wait until worker `i`'s pinned lane has served at least `want` entries and is empty. -/
private partial def waitLaneTaken (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) (want : Nat)
    (fuel : Nat) : IO (Option (Sched.Snapshot LeanIn.Task.Item 256)) := do
  let s ← e.snapshot
  if want ≤ takenAt s i && laneLen s i == 0 then return some s
  if fuel == 0 then return none
  IO.sleep 5
  waitLaneTaken e i want (fuel - 1)

/-- **The owner-0 chain.** Each step drives worker 0's own loop once, refreshes the LIFO allowance and puts
a successor in the same LIFO slot, so the carrier never falls through to its idle path. Once the caller has
armed the chain — the awaited receive has been taken from the lane, so the only push the lane can receive is
that receive's completion — a step whose poll delivered the completion leaves the continuation in the
worker's pinned lane; that step records the delivering thread, signals the delivery and holds the carrier
until the caller releases it. The continuation is then in the lane while the carrier is inside this step,
before any next take. -/
private partial def pl1Chain (e : Sched.Executor LeanIn.Task.Item 256) (cancel : LeanIn.Task.Cancel)
    (stop : IO.Ref Bool) (armed : IO.Ref Bool)
    (callbackCell : Std.Mutex (Option Nat)) (deliveredEv releaseEv : Event) :
    LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.driveOnce true)
  let _ ← LeanIn.Task.Async.ofIO (e.tickFor 0)
  let isArmed ← LeanIn.Task.Async.ofIO (armed.get)
  if isArmed then
    let snap ← LeanIn.Task.Async.ofIO e.snapshot
    if 0 < laneLen snap 0 then
      let tid ← LeanIn.Task.Async.ofIO IO.getTID
      let _ ← LeanIn.Task.Async.ofIO (callbackCell.atomically do set (some tid.toNat))
      let _ ← LeanIn.Task.Async.ofIO (Event.signal deliveredEv)
      let _ ← LeanIn.Task.Async.ofIO (Event.wait releaseEv)
  let done ← LeanIn.Task.Async.ofIO (stop.get)
  unless done do
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e
        (pl1Chain e cancel stop armed callbackCell deliveredEv releaseEv)
        (fun _ _ => pure ()))
    let _ ← LeanIn.Task.Async.ofIO (e.spawnInto 0 item)
  pure ()

/-- **A worker-0 loop-driving chain without a pause.** The group accept and the body's first step are
enqueued on worker 0's pinned lane, and a carrier that has already parked never polls its native loop again;
this chain keeps worker 0 taking its own slot and driving its loop until the caller stops it, so the local
client's connection is accepted and the body's registration runs. It is stopped before the measurement so the
carrier's slot drains; the live read keeps that loop busy, so the waiter the foreign delivery reaches is a
lane-0 park probe. -/
private partial def pl2Chain (e : Sched.Executor LeanIn.Task.Item 256) (cancel : LeanIn.Task.Cancel)
    (stop : IO.Ref Bool) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.driveOnce true)
  let _ ← LeanIn.Task.Async.ofIO (e.tickFor 0)
  let done ← LeanIn.Task.Async.ofIO (stop.get)
  unless done do
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (pl2Chain e cancel stop) (fun _ _ => pure ()))
    let _ ← LeanIn.Task.Async.ofIO (e.spawnInto 0 item)
  pure ()

/-- **PL1: the owner's re-enqueue is not a broadcast.** A group connection owned by worker 0 registers an
awaited pinned receive; the client sends only after the baseline reading, so the delivery is the one push in
the measured window. A lane-2 `park` waiter (worker 2 has no carrier, so this is only a lane-2 waiter in the
aggregate parked count) is recorded before that push, so the old always-foreign push broadcasts and the
owner-only push does not. The record carries both readings, the worker identities read by tid equality
against worker-ordered metrics, and the lane contents on either side of the delivery. -/
private def runPinnedLane (gate : String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 3
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let markerEv ← Event.new
  let deliveredEv ← Event.new
  let releaseEv ← Event.new
  let resumeEv ← Event.new
  let takenCell ← Std.Mutex.new (none : Option Nat)
  let armed ← IO.mkRef (false : Bool)
  let acceptedCell ← Std.Mutex.new (none : Option Nat)
  let firstCell ← Std.Mutex.new (none : Option Nat)
  let callbackCell ← Std.Mutex.new (none : Option Nat)
  let resumeCell ← Std.Mutex.new (none : Option Nat)
  let receivedCell ← Std.Mutex.new (none : Option ByteArray)
  let outcomeCell ← Std.Mutex.new (none : Option String)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    -- Registration marker: this step records the lane's take count and the owner's first-step readings, and
    -- ends by enqueueing its continuation on the owner's lane. The awaited receive is that continuation's
    -- first operation, so the caller can wait for that entry to be served before arming its watcher.
    ownerIO pc (do
      let snap ← e.snapshot
      takenCell.atomically do set (some (takenAt snap 0))
      acceptedCell.atomically do set accepted?
      let firstTid ← IO.getTID
      firstCell.atomically do set (some firstTid.toNat)
      Event.signal markerEv)
    let read ← Runtime.Pinned.handle
      (do
        let data ← Runtime.PinnedConn.recv pc 64
        pure (Except.ok data))
      (fun err => pure (Except.error err))
    ownerIO pc (do
      let resumeTid ← IO.getTID
      resumeCell.atomically do set (some resumeTid.toNat)
      match read with
      | .ok (some data) =>
          receivedCell.atomically do set (some data)
          outcomeCell.atomically do set (some "read")
      | .ok none        => outcomeCell.atomically do set (some "eof")
      | .error _        => outcomeCell.atomically do set (some "error")
      Event.signal resumeEv)
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
        announce body
      match outcome with
      | .ok () => say "pl|group=ok"
      | .error err => say s!"pl|group=error|{toString err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  -- Install the chain before publishing the address, so the accepting carrier is already on its own slot
  -- when the first connection completes.
  let stop ← IO.mkRef (false : Bool)
  let cancel ← LeanIn.Task.Cancel.new
  let chainItem := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e
      (pl1Chain e cancel stop armed callbackCell deliveredEv releaseEv)
      (fun _ _ => pure ()))
  e.spawnInto 0 chainItem
  -- `spawnInto` is owner-local and carries no wake. Wake worker 0 through its own lane with an item that does
  -- nothing; the owner takes it before the chain, and the readiness bit it sets is cleared by that take.
  e.pushPinnedRaw 0 (LeanIn.Task.Item.ofAction (pure ()))
  say s!"pl|ready={addr}"
  Event.wait markerEv
  -- The marker step ends by enqueueing the awaited receive on worker 0's lane; wait until the lane has served
  -- that entry, so from the arming below the lane's only push is the receive's own completion.
  let some takenAtMarker ← takenCell.atomically do pure (← get)
    | throw (IO.userError "pinned-lane-contract: PL1's registration marker recorded no lane take count")
  match ← waitLaneTaken e 0 (takenAtMarker + 1) 6000 with
  | some _ => pure ()
  | none =>
      throw (IO.userError "pinned-lane-contract: PL1's awaited receive was not taken from worker 0's lane")
  armed.set true
  -- The old owner path is an always-foreign push: its broadcast is decided by the aggregate parked count.
  -- Worker 2 has no carrier, so a `park 2` probe is only a lane-2 waiter; it is staged and observed parked
  -- before the owner's delivery and stays parked through it, which is the baseline the foreign broadcast
  -- would move.
  let lane2Started ← Event.new
  let lane2Returned ← IO.mkRef (false : Bool)
  let lane2Base ← e.snapshot
  let lane2Task ← IO.asTask (do
      Event.signal lane2Started
      let _ ← e.park 2
      lane2Returned.set true
      pure ()) _root_.Task.Priority.dedicated
  Event.wait lane2Started
  let (lane2Recorded, lane2ReleasedEarly) ← waitProbe e lane2Base.parked lane2Returned 4000
  if !lane2Recorded then
    throw (IO.userError
      "pinned-lane-contract: PL1's lane-2 waiter did not record itself before the owner delivery")
  if lane2ReleasedEarly then
    throw (IO.userError
      "pinned-lane-contract: PL1's lane-2 waiter was released before the owner delivery")
  let sBefore ← e.snapshot
  let laneBefore := laneLen sBefore 0
  if laneBefore != 0 then
    throw (IO.userError
      s!"pinned-lane-contract: PL1 worker 0's lane held {laneBefore} item(s) before the owner push")
  if sBefore.parked < 1 then
    throw (IO.userError "pinned-lane-contract: PL1's lane-2 waiter was not parked at the baseline")
  let beforeOwner := sBefore.pinnedBroadcasts
  let parkedBefore := sBefore.parked
  let msBefore ← metricList e
  let fired0Before := (counterAt msBefore 0).fired
  let fired1Before := (counterAt msBefore 1).fired
  -- Open the client's send gate only after the baseline reading: the completion's delivery is the measured
  -- push, and the lane-2 waiter is parked through it.
  IO.FS.writeFile gate "SEND\n"
  Event.wait deliveredEv
  let sAfter ← e.snapshot
  let afterOwner := sAfter.pinnedBroadcasts
  let laneAfterOwner := laneLen sAfter 0
  if laneAfterOwner == 0 then
    throw (IO.userError "pinned-lane-contract: PL1 delivered no continuation to worker 0's lane")
  let msAfter ← metricList e
  let fired0After := (counterAt msAfter 0).fired
  let fired1After := (counterAt msAfter 1).fired
  -- While the owner holds the carrier before its next take, park-worker-0 probe. Its readiness bit is the
  -- owner's own lane bit: clear on the owner route (the probe records itself and stays parked), set by the
  -- old always-foreign push (the probe returns without recording). A probe that neither records nor returns
  -- means the scenario was not staged, which is a setup failure rather than the red.
  let probeStarted ← Event.new
  let probeReturned ← IO.mkRef (false : Bool)
  let probeTask ← IO.asTask (do
      Event.signal probeStarted
      let _ ← e.park 0
      probeReturned.set true
      pure ()) _root_.Task.Priority.dedicated
  Event.wait probeStarted
  let (probeRecorded, probeReturnedSeen) ← waitProbe e sAfter.parked probeReturned 4000
  if !probeRecorded && !probeReturnedSeen then
    throw (IO.userError
      "pinned-lane-contract: PL1's lane-0 waiter neither recorded itself nor returned")
  -- The control is staged only after the delta above is read: the lane-2 waiter is still parked, and a real
  -- foreign push to that lane must raise the counter, so the zero delta is a reading of the owner route and
  -- not of a count that cannot move.
  let cBefore ← e.snapshot
  let controlBefore := cBefore.pinnedBroadcasts
  e.pushPinnedRaw 2 (LeanIn.Task.Item.ofAction (pure ()))
  let cAfter ← e.snapshot
  let controlAfter := cAfter.pinnedBroadcasts
  let drained ← e.takeFor 2
  -- Release the chain, resume the handler, and wake the lane-0 waiter with a foreign push.
  stop.set true
  Event.signal releaseEv
  Event.wait resumeEv
  e.pushPinnedRaw 0 (LeanIn.Task.Item.ofAction (pure ()))
  match ← IO.wait probeTask with
  | .ok () => pure ()
  | .error err => throw err
  match ← IO.wait lane2Task with
  | .ok () => pure ()
  | .error err => throw err
  match ← IO.wait server with
  | .ok () => pure ()
  | .error err => throw err
  let acceptedTid ← getNat acceptedCell
  let firstTid ← getNat firstCell
  let callbackTid ← getNat callbackCell
  let resumeTid ← getNat resumeCell
  let received ← receivedCell.atomically do pure (← get)
  let receivedHex := match received with
    | some d => hexBytes d
    | none   => ""
  let receivedLen := match received with
    | some d => d.size
    | none   => 0
  let outcome ← getString outcomeCell
  let tids ← metricTids e
  let metric0 := (listAt? tids 0).getD 0
  let metric1 := (listAt? tids 1).getD 0
  let callbackWorker := natText (workerOf tids callbackTid)
  let connectionOwnerWorker := natText (workerOf tids acceptedTid)
  let resumeWorker := natText (workerOf tids resumeTid)
  let probeRecordedText := if probeRecorded then "1" else "0"
  let probeReturnedText := if probeReturnedSeen then "1" else "0"
  let drainedText := match drained with
    | some _ => "1"
    | none   => "0"
  say (s!"pl|scenario=PL1|beforeOwner={beforeOwner}|afterOwner={afterOwner}" ++
    s!"|parkedBefore={parkedBefore}|parkedAfterOwner={sAfter.parked}" ++
    s!"|laneBefore={laneBefore}|laneAfterOwner={laneAfterOwner}" ++
    s!"|probeRecorded={probeRecordedText}|probeReturned={probeReturnedText}" ++
    s!"|controlBefore={controlBefore}|controlAfter={controlAfter}" ++
    s!"|lane2Drained={drainedText}" ++
    s!"|acceptedLoop={acceptedTid}|callbackTid={callbackTid}|resumeTid={resumeTid}|firstTid={firstTid}" ++
    s!"|metric0Tid={metric0}|metric1Tid={metric1}" ++
    s!"|callbackWorker={callbackWorker}|connectionOwnerWorker={connectionOwnerWorker}" ++
    s!"|resumeWorker={resumeWorker}" ++
    s!"|fired0Before={fired0Before}|fired1Before={fired1Before}" ++
    s!"|fired0AfterOwner={fired0After}|fired1AfterOwner={fired1After}" ++
    s!"|receivedHex={receivedHex}|receivedLen={receivedLen}|outcome={outcome}|done=1")
  return 0

/-- **PL2: a foreign timer delivery wakes the owner's lane.** The group connection owned by worker 0
registers a pinned receive with a deadline whose clock only stores the fire, and a worker-0 chain drives the
loop until that registration. The read is then live on worker 0's loop, so that carrier returns to its loop
poll rather than to `Executor.park`; a lane-0 park probe is the waiter recorded in the executor and released
by the broadcast. Worker 1 is given a task through the foreign pinned push, states its own thread and waits at
a gate, so the baseline is read with the probe as the only parked waiter. The fire delivers the timeout
continuation through the foreign verb: the broadcast count rises once, worker 0's lane take count rises, the
owner's poll is woken and the continuation resumes on worker 0. No live clock and no elapsed time: the fire is
invoked by hand on worker 1's thread. -/
private def runForeignTimer : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 3
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let armedEv ← Event.new
  let resumeEv ← Event.new
  let acceptedCell ← Std.Mutex.new (none : Option Nat)
  let firstCell ← Std.Mutex.new (none : Option Nat)
  let resumeCell ← Std.Mutex.new (none : Option Nat)
  let outcomeCell ← Std.Mutex.new (none : Option String)
  let fireCell ← Std.Mutex.new (none : Option (IO Unit))
  let afterFireCell ← Std.Mutex.new (none : Option Nat)
  let takenAfterCell ← Std.Mutex.new (none : Option Nat)
  -- The fake schedule only stores the fire: no timer is armed anywhere, so the deadline is a fixed value and
  -- the caller invokes the stored fire by hand on worker 1's thread.
  let clock : Runtime.Clock :=
    { now   := pure 0
    , sleep := fun _ => (default : LeanIn.Task.Async Unit)
    , schedule := fun _ _ fire => do
        fireCell.atomically do set (some fire)
        Event.signal armedEv
    , scheduleCancel := fun _ _ _ _ => pure (pure ())
    , swept := false }
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    let read ← Runtime.Pinned.handle
      (do
        let r ← Runtime.PinnedConn.recvTimeout pc clock
          (Std.Time.Millisecond.Offset.ofNat 1000) 64
        pure (Except.ok r))
      (fun err => pure (Except.error err))
    ownerIO pc (do
      let resumeTid ← IO.getTID
      resumeCell.atomically do set (some resumeTid.toNat)
      acceptedCell.atomically do set accepted?
      firstCell.atomically do set (some resumeTid.toNat)
      -- The delivery's effect is read here, in the step the delivery resumed and before this step's own
      -- continuation is enqueued, so the readings cover the fire's push and not the step's re-enqueue.
      let snap ← e.snapshot
      afterFireCell.atomically do set (some snap.pinnedBroadcasts)
      takenAfterCell.atomically do set (some (takenAt snap 0))
      let outcome := match read with
        | .ok none     => "timeout"
        | .ok (some _) => "read"
        | .error _     => "error"
      outcomeCell.atomically do set (some outcome)
      Event.signal resumeEv)
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
        announce body
      match outcome with
      | .ok () => say "pl|group=ok"
      | .error err => say s!"pl|group=error|{toString err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  let stop ← IO.mkRef (false : Bool)
  let cancel ← LeanIn.Task.Cancel.new
  let chainItem := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e (pl2Chain e cancel stop) (fun _ _ => pure ()))
  e.spawnInto 0 chainItem
  e.pushPinnedRaw 0 (LeanIn.Task.Item.ofAction (pure ()))
  say s!"pl|ready={addr}"
  -- The stored fire is the registration step's own marker: the fake schedule runs inside that step, before the
  -- read's submission, and the step returns once the read is live on worker 0's loop.
  Event.wait armedEv
  -- The registration is the chain's last job: stop it so worker 0's slot drains. The read is live on the
  -- loop, so the carrier returns to its loop poll rather than to `Executor.park`; the parked waiter the
  -- foreign delivery must reach is a lane-0 park probe, started while worker 0's pool and lane are empty.
  stop.set true
  let some _ ← waitWorkerIdle e 0 6000
    | throw (IO.userError "pinned-lane-contract: PL2 did not see worker 0's pool and lane drain")
  let probeBase ← e.snapshot
  let probeStarted ← Event.new
  let probeReturned ← IO.mkRef (false : Bool)
  let probeTask ← IO.asTask (do
      Event.signal probeStarted
      let _ ← e.park 0
      probeReturned.set true
      pure ()) _root_.Task.Priority.dedicated
  Event.wait probeStarted
  let (probeRecorded, _) ← waitProbe e probeBase.parked probeReturned 4000
  if !probeRecorded then
    throw (IO.userError "pinned-lane-contract: PL2's lane-0 park probe did not record itself")
  -- Hand the fire to worker 1 through the foreign pinned push. The task states its own thread, then waits at
  -- the gate, so the baseline is read with the probe as the recorded parked waiter.
  let fireTaskRan ← Event.new
  let fireGo ← Event.new
  let fireTidCell ← Std.Mutex.new (none : Option Nat)
  let fireItem := LeanIn.Task.Item.ofIndexed none (fun _ => do
    let tid ← IO.getTID
    fireTidCell.atomically do set (some tid.toNat)
    Event.signal fireTaskRan
    Event.wait fireGo
    match ← fireCell.atomically do pure (← get) with
    | some fire => fire
    | none => throw (IO.userError "pinned-lane-contract: PL2's schedule stored no fire action"))
  e.pushPinnedRaw 1 fireItem
  Event.wait fireTaskRan
  let some sBefore ← waitParkedExactly e 1 6000
    | throw (IO.userError
        "pinned-lane-contract: PL2 did not see the probe as the only parked waiter before the fire")
  let laneBeforeFire := laneLen sBefore 0
  if laneBeforeFire != 0 then
    throw (IO.userError "pinned-lane-contract: PL2 worker 0's lane was not empty before the fire")
  let beforeFire := sBefore.pinnedBroadcasts
  let takenBefore := takenAt sBefore 0
  let parkedBeforeFire := sBefore.parked
  Event.signal fireGo
  Event.wait resumeEv
  let afterFire ← match ← afterFireCell.atomically do pure (← get) with
    | some v => pure v
    | none =>
        throw (IO.userError
          "pinned-lane-contract: PL2's continuation recorded no post-delivery broadcast count")
  let takenAfter ← match ← takenAfterCell.atomically do pure (← get) with
    | some v => pure v
    | none =>
        throw (IO.userError
          "pinned-lane-contract: PL2's continuation recorded no post-delivery lane take count")
  match ← IO.wait probeTask with
  | .ok () => pure ()
  | .error err => throw err
  match ← IO.wait server with
  | .ok () => pure ()
  | .error err => throw err
  let acceptedTid ← getNat acceptedCell
  let firstTid ← getNat firstCell
  let fireTid ← getNat fireTidCell
  let resumeTid ← getNat resumeCell
  let outcome ← getString outcomeCell
  let tids ← metricTids e
  let metric0 := (listAt? tids 0).getD 0
  let metric1 := (listAt? tids 1).getD 0
  let sourceWorker := natText (workerOf tids fireTid)
  let connectionOwnerWorker := natText (workerOf tids acceptedTid)
  let resumeWorker := natText (workerOf tids resumeTid)
  say (s!"pl|scenario=PL2|beforeFire={beforeFire}|afterFire={afterFire}" ++
    s!"|parkedBeforeFire={parkedBeforeFire}|laneBeforeFire={laneBeforeFire}" ++
    s!"|taken0Before={takenBefore}|taken0After={takenAfter}" ++
    s!"|acceptedLoop={acceptedTid}|firstTid={firstTid}|fireTid={fireTid}|resumeTid={resumeTid}" ++
    s!"|metric0Tid={metric0}|metric1Tid={metric1}" ++
    s!"|sourceWorker={sourceWorker}|connectionOwnerWorker={connectionOwnerWorker}" ++
    s!"|resumeWorker={resumeWorker}|outcome={outcome}|done=1")
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "PL1" :: gate :: _ => runPinnedLane gate
  | "PL2" :: _ => runForeignTimer
  | _ =>
      say "pl|usage=PL1|PL2"
      return 2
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
  bounded_build lake env lean --stdin -c "$tmp/PinnedLane.c" \
    <"$tmp/PinnedLane.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PinnedLane.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/pinnedLane" "$tmp/PinnedLane.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/pinnedLane" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/pinnedLane"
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

# client_run <port> <mode> <gate-file> <out> — one loopback client. `send` waits for the gate file to hold
# SEND and then writes the fixed request; `hold` writes nothing. Both read to the server's close and print
# their own bytes, so the fixture binds the connection's records to a real local peer.
client_run() {
  local port="$1" mode="$2" gate="$3" out="$4"
  if ! timeout 180 python3 - "$port" "$mode" "$gate" >"$out" 2>&1 <<'PY'
import socket
import sys
import time

port = int(sys.argv[1])
mode = sys.argv[2]
gate = sys.argv[3]

sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    payload = b""
    if mode == "send":
        deadline = time.time() + 60
        while True:
            try:
                with open(gate, "r") as fh:
                    if any(line.rstrip("\n") == "SEND" for line in fh):
                        break
            except FileNotFoundError:
                pass
            if time.time() > deadline:
                raise SystemExit("the send gate was not opened within 60s")
            time.sleep(0.005)
        payload = b"pl1-request\n"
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
  shift 2
  : >"$log"
  timeout "$watchdog" "$driver" "$@" >"$log" 2>&1 &
  helper_pid=$!
}

ready_port() {
  local log="$1" wrc port
  wait_for_line "$log" '^pl\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^pl|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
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

scenario_record() {
  local log="$1" name="$2" count line
  count="$(grep -c "^pl|scenario=$name|" "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the $name caller did not produce exactly one record (found $count)" "$(tail -n 20 "$log")"
  line="$(grep "^pl|scenario=$name|" "$log" | head -1)"
  printf '%s' "$line"
}

require_fields() {
  local line="$1" name="$2" field_name
  shift 2
  for field_name in "$@"; do
    is_nat "$(field "$line" "$field_name")" ||
      setup_error "$name record field '$field_name' is not decimal" "record: $line"
  done
}

run_pl2() {
  label=PL2
  local log="$tmp/pl2.log" port line
  start_scenario PL2 "$log" PL2
  port="$(ready_port "$log")"
  client_run "$port" hold "-" "$tmp/pl2-client.log"
  finish_scenario "$log"
  line="$(scenario_record "$log" PL2)"
  require_fields "$line" PL2 beforeFire afterFire parkedBeforeFire laneBeforeFire \
    taken0Before taken0After acceptedLoop firstTid fireTid resumeTid metric0Tid metric1Tid
  # Prerequisites, not the behaviour: the fire is only invoked with the lane-0 waiter as the sole parked
  # waiter, the lane empty before the delivery, and the registration complete.
  [ "$(field "$line" parkedBeforeFire)" = "1" ] ||
    setup_error "the lane-0 waiter was not the sole parked waiter before the fire" "record: $line"
  [ "$(field "$line" laneBeforeFire)" = "0" ] ||
    setup_error "worker 0's lane was not empty before the foreign fire" "record: $line"
  [ "$(field "$line" outcome)" = "timeout" ] ||
    setup_error "the timer fire did not win the receive" "record: $line"
  [ "$(field "$line" metric0Tid)" != "$(field "$line" metric1Tid)" ] ||
    setup_error "the two carriers recorded one thread id" "record: $line"
  # PL2-O1: the fire ran on worker 1's thread, not the connection owner's.
  [ "$(field "$line" sourceWorker)" != "none" ] &&
    [ "$(field "$line" connectionOwnerWorker)" != "none" ] &&
    [ "$(field "$line" resumeWorker)" != "none" ] ||
    assertion_failed "a worker identity could not be read from the recorded thread ids" "record: $line"
  [ "$(field "$line" fireTid)" = "$(field "$line" metric1Tid)" ] ||
    assertion_failed "the timer fire did not run on worker 1's recorded thread" \
      "fireTid=$(field "$line" fireTid)" "metric1Tid=$(field "$line" metric1Tid)" "record: $line"
  [ "$(field "$line" sourceWorker)" = "1" ] ||
    assertion_failed "the timer fire's thread is not worker 1" "record: $line"
  [ "$(field "$line" connectionOwnerWorker)" = "0" ] ||
    assertion_failed "the connection is not owned by worker 0" "record: $line"
  [ "$(field "$line" acceptedLoop)" = "$(field "$line" metric0Tid)" ] ||
    assertion_failed "the connection's accepted loop is not worker 0's thread" \
      "acceptedLoop=$(field "$line" acceptedLoop)" "record: $line"
  [ "$(field "$line" sourceWorker)" != "$(field "$line" connectionOwnerWorker)" ] ||
    assertion_failed "the fire ran on the connection owner" "record: $line"
  # PL2-O2: the foreign delivery resumed the owner on worker 0.
  [ "$(field "$line" resumeWorker)" = "0" ] ||
    assertion_failed "the timeout continuation did not resume on worker 0" "record: $line"
  [ "$(field "$line" resumeTid)" = "$(field "$line" metric0Tid)" ] ||
    assertion_failed "the timeout continuation did not resume on worker 0's thread" \
      "resumeTid=$(field "$line" resumeTid)" "record: $line"
  # PL2-O3: the delivery woke the owner through the pinned lane (its take count rose) and broadcast once.
  [ $(( $(field "$line" taken0After) - $(field "$line" taken0Before) )) -eq 1 ] ||
    assertion_failed "the foreign delivery did not serve exactly one pinned entry to worker 0" "record: $line"
  [ $(( $(field "$line" afterFire) - $(field "$line" beforeFire) )) -eq 1 ] ||
    assertion_failed "the foreign delivery did not broadcast exactly once" \
      "beforeFire=$(field "$line" beforeFire)" "afterFire=$(field "$line" afterFire)" "record: $line"
  printf 'pinned-lane-contract|PL2|acceptedLoop=%s|fireTid=%s|resumeTid=%s|sourceWorker=%s|ownerWorker=%s|resumeWorker=%s|broadcastDelta=%s|pinnedTakeDelta=%s\n' \
    "$(field "$line" acceptedLoop)" "$(field "$line" fireTid)" "$(field "$line" resumeTid)" \
    "$(field "$line" sourceWorker)" "$(field "$line" connectionOwnerWorker)" "$(field "$line" resumeWorker)" \
    "$(( $(field "$line" afterFire) - $(field "$line" beforeFire) ))" \
    "$(( $(field "$line" taken0After) - $(field "$line" taken0Before) ))"
}

run_pl1() {
  label=PL1
  local log="$tmp/pl1.log" gate="$tmp/pl1-gate" port line client_line
  start_scenario PL1 "$log" PL1 "$gate"
  port="$(ready_port "$log")"
  client_run "$port" send "$gate" "$tmp/pl1-client.log"
  finish_scenario "$log"
  line="$(scenario_record "$log" PL1)"
  require_fields "$line" PL1 beforeOwner afterOwner parkedBefore parkedAfterOwner laneBefore \
    laneAfterOwner probeRecorded probeReturned controlBefore controlAfter \
    lane2Drained acceptedLoop callbackTid resumeTid firstTid metric0Tid metric1Tid \
    fired0Before fired1Before fired0AfterOwner fired1AfterOwner
  # Prerequisites, not the behaviour: the lane-2 waiter was parked before the delivery (it is the aggregate
  # parked waiter an always-foreign owner push would broadcast to; worker 2 has no carrier), the lane was
  # empty then, and the delivery left the continuation there.
  [ "$(field "$line" parkedBefore)" -ge 1 ] ||
    setup_error "no lane-2 waiter was parked before the owner push" "record: $line"
  [ "$(field "$line" laneBefore)" = "0" ] ||
    setup_error "worker 0's lane was not empty before the owner push" "record: $line"
  [ "$(field "$line" laneAfterOwner)" -ge 1 ] ||
    setup_error "the owner push left no continuation in worker 0's lane" "record: $line"
  [ "$(field "$line" metric0Tid)" != "$(field "$line" metric1Tid)" ] ||
    setup_error "the two carriers recorded one thread id" "record: $line"
  # PL1: the owner's re-enqueue is not a broadcast. This is the scenario's own Then.
  [ $(( $(field "$line" afterOwner) - $(field "$line" beforeOwner) )) -eq 0 ] ||
    assertion_failed "pinnedBroadcastsAfterOwner - pinnedBroadcastsBeforeOwner == 0" \
      "pinnedBroadcastsBeforeOwner=$(field "$line" beforeOwner)" \
      "pinnedBroadcastsAfterOwner=$(field "$line" afterOwner)" \
      "parkedBefore=$(field "$line" parkedBefore)" "record: $line"
  # Supporting readings, asserted only after the zero delta: the owner's own route leaves its readiness bit
  # clear, so the lane-0 probe recorded itself and stayed parked.
  [ "$(field "$line" probeRecorded)" = "1" ] ||
    assertion_failed "the lane-0 waiter did not record itself on the owner route" "record: $line"
  [ "$(field "$line" probeReturned)" = "0" ] ||
    assertion_failed "the lane-0 waiter was released before the carrier was let go" "record: $line"
  [ "$(field "$line" callbackWorker)" = "0" ] &&
    [ "$(field "$line" connectionOwnerWorker)" = "0" ] &&
    [ "$(field "$line" resumeWorker)" = "0" ] ||
    assertion_failed "the callback, connection owner and resume are not all worker 0" "record: $line"
  [ "$(field "$line" acceptedLoop)" = "$(field "$line" metric0Tid)" ] ||
    assertion_failed "the connection's accepted loop is not worker 0's thread" "record: $line"
  [ "$(field "$line" callbackTid)" = "$(field "$line" metric0Tid)" ] ||
    assertion_failed "the delivering thread is not the connection owner's thread" "record: $line"
  [ "$(field "$line" resumeTid)" = "$(field "$line" metric0Tid)" ] ||
    assertion_failed "the continuation did not resume on the connection owner's thread" "record: $line"
  # The real foreign push, staged after the delta, raises the same count while the lane-2 waiter is parked:
  # the zero above is a reading of the owner route, not of a count that cannot move.
  [ $(( $(field "$line" controlAfter) - $(field "$line" controlBefore) )) -eq 1 ] ||
    assertion_failed "a foreign push to a parked lane did not raise the broadcast count" \
      "controlBefore=$(field "$line" controlBefore)" "controlAfter=$(field "$line" controlAfter)" \
      "record: $line"
  [ "$(field "$line" lane2Drained)" = "1" ] ||
    assertion_failed "the staged lane-2 entry was not drained" "record: $line"
  # The handler's completion carried the client's real bytes, so the delivered continuation is the awaited
  # receive's, not a control item.
  [ "$(field "$line" outcome)" = "read" ] ||
    setup_error "the requested read did not complete" "record: $line"
  client_line="$(grep '^client|mode=send|' "$tmp/pl1-client.log" | head -1)"
  [ -n "$client_line" ] || setup_error "the loopback client produced no record" "$(cat "$tmp/pl1-client.log")"
  [ "$(field "$client_line" sentLen)" = "$(field "$line" receivedLen)" ] &&
    [ "$(field "$client_line" sentHex)" = "$(field "$line" receivedHex)" ] ||
    assertion_failed "the delivered continuation did not carry the client's exact bytes" \
      "client: $client_line" "record: $line"
  printf 'pinned-lane-contract|PL1|beforeOwner=%s|afterOwner=%s|probeRecorded=%s|probeReturned=%s|controlDelta=%s|acceptedLoop=%s|callbackTid=%s|resumeTid=%s|callbackWorker=%s|ownerWorker=%s|resumeWorker=%s|receivedHex=%s\n' \
    "$(field "$line" beforeOwner)" "$(field "$line" afterOwner)" \
    "$(field "$line" probeRecorded)" "$(field "$line" probeReturned)" \
    "$(( $(field "$line" controlAfter) - $(field "$line" controlBefore) ))" \
    "$(field "$line" acceptedLoop)" "$(field "$line" callbackTid)" "$(field "$line" resumeTid)" \
    "$(field "$line" callbackWorker)" "$(field "$line" connectionOwnerWorker)" "$(field "$line" resumeWorker)" \
    "$(field "$line" receivedHex)"
}

build_driver

case "$scenario" in
  PL1) run_pl1 ;;
  PL2) run_pl2 ;;
  PL1-PL2)
    run_pl2
    run_pl1
    ;;
esac

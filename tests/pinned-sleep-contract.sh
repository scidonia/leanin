#!/usr/bin/env bash
#
# Pinned sleep timer delivery contract. See tests/pinned-sleep-contract.md.
#
# The public boundary is this invocation: it builds the library's static artifact, compiles and links the
# standalone caller below, runs that caller against a local loopback client, and asserts first on its
# post-callback target measurement, then on the owner-resumption record. The caller starts
# Runtime.serveGroupCarriers on two carriers, sleeps in a pinned connection body, and invokes the fake clock's
# stored fire once from a dedicated thread. The fake Runtime.Clock arms no Pinned.sleep timer; Pinned.sleep is
# driven only by that stored deterministic callback. IO.sleep, the host watchdog and socket bounds are harness
# setup and cleanup: they never fire the callback and never decide an assertion.
#
# A failure before the target assertion — the library, caller or link did not build, the target record is
# absent, repeated or malformed, the affirmative control did not move the counter, the probe was not parked,
# or the child acknowledged before the sleep registration or was not fully drained — is a setup error with
# exit 2. Only a successful target assertion permits the caller to wait for the owner continuation. The
# host watchdog can bound an incomplete run, but an expiry is never an assertion result.
#
# Usage, from the repository root:
#   nix develop -c bash tests/pinned-sleep-contract.sh PS1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_SLEEP_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_SLEEP_BUILD_WATCHDOG:-1800}"

case "$scenario" in
PS1 | PS2) ;;
*)
  printf 'setup error: usage: %s PS1|PS2\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'pinned-sleep-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-sleep-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the single nonempty `key=value` member of a `|`-separated record. A missing, repeated
# or empty key fails, so a value is never bound from a neighbouring field or from a longer key's tail.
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

is_worker() {
  case "$1" in
    none) return 0 ;;
    *) is_nat "$1" ;;
  esac
}

require_nats() {
  local rec="$1" f v
  shift
  for f in "$@"; do
    v="$(field "$rec" "$f")" || setup_error "$scenario record has no single nonempty $f field" "record: [$rec]"
    is_nat "$v" || setup_error "$scenario record field '$f' is not decimal" "record: [$rec]"
  done
}

require_workers() {
  local rec="$1" f v
  shift
  for f in "$@"; do
    v="$(field "$rec" "$f")" || setup_error "$scenario record has no single nonempty $f field" "record: [$rec]"
    is_worker "$v" || setup_error "$scenario record field '$f' is neither decimal nor none" "record: [$rec]"
  done
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
helper_pid=""
client_pid=""
client2_pid=""
trap 'if [ -n "$helper_pid" ] && kill -0 "$helper_pid" 2>/dev/null; then kill "$helper_pid" 2>/dev/null || true; wait "$helper_pid" 2>/dev/null || true; fi; if [ -n "$client_pid" ] && kill -0 "$client_pid" 2>/dev/null; then kill "$client_pid" 2>/dev/null || true; wait "$client_pid" 2>/dev/null || true; fi; if [ -n "$client2_pid" ] && kill -0 "$client2_pid" 2>/dev/null; then kill "$client2_pid" 2>/dev/null || true; wait "$client2_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT
caller_source() {
  cat >"$tmp/PinnedSleep.lean" <<'LEAN'
module

import LeanIn

open LeanIn

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the flag and wakes
every waiter under the lock the waiter re-checks it under, so no signal is missed. -/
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

private def boolText (b : Bool) : String := if b then "1" else "0"

/-- Position `i` of a list, or `none`. -/
private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

/-- The worker index whose carrier recorded `tid`, by equality against the worker-ordered metrics. The tid is
never used as an index. -/
private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

/-- Worker `i`'s public pinned-lane depth: the snapshot carries one scalar depth per worker and no payloads. -/
private def laneLen (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (listAt? s.pinned i).getD 0

private def takenAt (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (listAt? s.pinnedTaken i).getD 0

private def poolInFlight (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  match listAt? s.workers i with
  | some p => p.inFlight
  | none   => 0

private def workerQuiet (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Bool :=
  poolInFlight s i == 0 && laneLen s i == 0 && s.inject.length == 0

private def metricList (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Sched.CarrierCounters) := do
  match ← e.metrics with
  | some ms => pure ms
  | none    => throw (IO.userError "pinned-sleep-contract: the executor is not metered")

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  return (← metricList e).map (fun c => c.tid.toNat)

private def readOptNat (cell : Std.Mutex (Option Nat)) : IO (Option Nat) := do
  return (← cell.atomically do pure (← get))

private def readNat (cell : Std.Mutex (Option Nat)) : IO Nat := do
  return (← readOptNat cell).getD 0

private def getString (cell : Std.Mutex (Option String)) : IO String := do
  return (← cell.atomically do pure (← get)).getD "none"

/-- The public owner escape: run one arbitrary IO action on the connection's owner through
`PinnedConn.awaitLeaf`. Its completion re-enters the step through the connection's installed delivery route. -/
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

/-- Wait until the probe has either recorded itself in the executor's parked count (above `baseline`) or its
`park` returned. The first hit is reported. -/
private partial def waitProbe (e : Sched.Executor LeanIn.Task.Item 256) (baseline : Nat)
    (returnedRef : IO.Ref Bool) (fuel : Nat) : IO (Bool × Bool) := do
  if ← returnedRef.get then return (false, true)
  let s ← e.snapshot
  if s.parked > baseline then return (true, false)
  if fuel == 0 then return (false, false)
  IO.sleep 5
  waitProbe e baseline returnedRef (fuel - 1)

/-- Wait until the worker's pool and pinned lane are empty and the shared list holds nothing. -/
private partial def waitQuiet (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) (fuel : Nat) :
    IO (Option (Sched.Snapshot LeanIn.Task.Item 256)) := do
  let s ← e.snapshot
  if workerQuiet s i then return some s
  if fuel == 0 then return none
  IO.sleep 5
  waitQuiet e i (fuel - 1)

/-- Wait until worker `i`'s pinned take count is strictly above `want`. -/
private partial def waitTakenAbove (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) (want : Nat)
    (fuel : Nat) : IO Bool := do
  let s ← e.snapshot
  if want < takenAt s i then return true
  if fuel == 0 then return false
  IO.sleep 5
  waitTakenAbove e i want (fuel - 1)


/-- Stage a `Sched.Executor.park i` waiter that is observed recorded, retrying when a pool, lane, shared item
or a stale readiness bit makes the probe return instead. The returned snapshot is the one the probe was
recorded in. -/
private partial def stageParkedProbe (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) (attempts : Nat) :
    IO (Option (Sched.Snapshot LeanIn.Task.Item 256)) := do
  if attempts == 0 then return none
  let base ← e.snapshot
  let started ← Event.new
  let returned ← IO.mkRef (false : Bool)
  let _ ← IO.asTask (do
      Event.signal started
      let _ ← e.park i
      returned.set true
      pure ()) _root_.Task.Priority.dedicated
  Event.wait started
  let (recorded, ret) ← waitProbe e base.parked returned 100
  if recorded && !ret then
    let s ← e.snapshot
    return some s
  IO.sleep 5
  stageParkedProbe e i (attempts - 1)

/-- **PS1: a winning fire on a thread that owns no carrier settles a pinned sleep through the owner's
foreign-safe lane.** The fake clock stores the fire and the cancellation token and arms no `Pinned.sleep`
timer, so `Pinned.sleep` is driven only by that stored callback; retirement and losing settlements are outside
PS1. The body spawns an owner child that records its own thread and acknowledges the stored fire; the child's
first step can run only after the body's step has returned from its sleep registration. A lane-2 waiter with a
known foreign push is the affirmative control for the broadcast counter; the lane-0 probe is then re-staged,
and the stored fire is invoked exactly once from a dedicated thread that waited on the acknowledgement. -/
private def runPinnedSleep : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 3
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let ownerReadyEv ← Event.new
  let armedEv ← Event.new
  let ackEv ← Event.new
  let fireGoEv ← Event.new
  let fireDoneEv ← Event.new
  let resumeEv ← Event.new
  let resumeSnapshotTakenEv ← Event.new
  let ownerTidCell ← Std.Mutex.new (none : Option Nat)
  let ackTidCell ← Std.Mutex.new (none : Option Nat)
  let ackTakenCell ← Std.Mutex.new (none : Option Nat)
  let ackAfterArmCell ← Std.Mutex.new (none : Option Bool)
  let acceptedCell ← Std.Mutex.new (none : Option Nat)
  let fireCell ← Std.Mutex.new (none : Option (IO Unit))
  let cancelCell ← Std.Mutex.new (none : Option LeanIn.Task.Cancel)
  let fireTidCell ← Std.Mutex.new (none : Option Nat)
  let fireCountCell ← Std.Mutex.new (0 : Nat)
  let cancelSetCell ← Std.Mutex.new (none : Option Bool)
  let afterFireCell ← Std.Mutex.new (none : Option Nat)
  let resumedTidCell ← Std.Mutex.new (none : Option Nat)
  let resumedOutcomeCell ← Std.Mutex.new (none : Option String)
  let scheduleCallsCell ← Std.Mutex.new (0 : Nat)
  -- The fake clock: no reading, an inert sleep, and no `Pinned.sleep` timer. `scheduleCancel` stores the
  -- fire and the token; PS1 never observes the retirement callback.
  let clock : Runtime.Clock :=
    { now   := pure 0
    , sleep := fun _ => (default : LeanIn.Task.Async Unit)
    , schedule := fun _ _ _ => pure ()
    , scheduleCancel := fun _ cancel fire _onCancel => do
        fireCell.atomically do set (some fire)
        cancelCell.atomically do set (some cancel)
        scheduleCallsCell.atomically do modify (fun n => n + 1)
        Event.signal armedEv
        pure (pure ())
    , swept := false }
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let accepted? ← Runtime.PinnedConn.acceptedLoopId? pc
    ownerIO pc (do
      let tid ← IO.getTID
      ownerTidCell.atomically do set (some tid.toNat)
      acceptedCell.atomically do set accepted?
      Event.signal ownerReadyEv)
    -- The child's first step is enqueued on the owner's lane during this step, so it can run only after this
    -- step has returned to the carrier on the sleep. It records the lane take count before its own leaf
    -- completion push, so the caller can wait for that push and for the child to finish.
    let _ ← Runtime.Pinned.spawn (ownerIO pc (do
      let snap ← e.snapshot
      let tid ← IO.getTID
      let stored ← fireCell.atomically do pure (← get)
      ackTakenCell.atomically do set (some (takenAt snap 0))
      ackTidCell.atomically do set (some tid.toNat)
      ackAfterArmCell.atomically do set (some stored.isSome)
      Event.signal ackEv))
    let result ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.sleep clock (Std.Time.Millisecond.Offset.ofNat 1000)
        pure (Except.ok () : Except IO.Error Unit))
      (fun err => pure (Except.error err : Except IO.Error Unit))
    ownerIO pc (do
      let tid ← IO.getTID
      resumedTidCell.atomically do set (some tid.toNat)
      resumedOutcomeCell.atomically do set (some (match result with
        | .ok _ => "ok"
        | .error _ => "error"))
      Event.signal resumeEv
      Event.wait resumeSnapshotTakenEv)
  -- The timer actor: a dedicated thread, no executor lane, gated on the parked-sleep acknowledgement and then
  -- on the caller's gate so the baseline is read before the fire.
  let _ ← IO.asTask (do
      Event.wait ackEv
      Event.wait fireGoEv
      let tid ← IO.getTID
      fireTidCell.atomically do set (some tid.toNat)
      let cancel? ← cancelCell.atomically do pure (← get)
      match cancel? with
      | some c =>
          let isSetValue ← LeanIn.Task.Cancel.isSet c
          cancelSetCell.atomically do set (some isSetValue)
      | none =>
          cancelSetCell.atomically do set (some true)
      let fire? ← fireCell.atomically do pure (← get)
      match fire? with
      | none => Event.signal fireDoneEv
      | some fire =>
          fire
          fireCountCell.atomically do modify (fun n => n + 1)
          let snap ← e.snapshot
          afterFireCell.atomically do set (some snap.pinnedBroadcasts)
          Event.signal fireDoneEv
      pure ()) _root_.Task.Priority.dedicated
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
        announce body
      match outcome with
      | .ok () => pure ()
      | .error err => throw err
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  say s!"ps|ready={addr}"
  Event.wait ownerReadyEv
  Event.wait armedEv
  Event.wait ackEv
  let ackTaken ← match ← readOptNat ackTakenCell with
    | some n => pure n
    | none   => throw (IO.userError "pinned-sleep-contract: the child recorded no lane take count")
  unless (← waitTakenAbove e 0 ackTaken 6000) do
    throw (IO.userError
      "pinned-sleep-contract: the child's leaf completion was not taken from worker 0's lane")
  match ← waitQuiet e 0 6000 with
  | some _ => pure ()
  | none =>
      throw (IO.userError "pinned-sleep-contract: worker 0 did not become quiet after the acknowledgement")
  -- Affirmative control: worker 2 has no carrier, so its lane-2 waiter is woken only by the caller's known
  -- foreign push. The same Snapshot.pinnedBroadcasts reading must move by one.
  let _ ← match ← waitQuiet e 2 6000 with
    | some _ => pure ()
    | none => throw (IO.userError "pinned-sleep-contract: the control lane was not quiet")
  let some sControl ← stageParkedProbe e 2 40
    | throw (IO.userError "pinned-sleep-contract: the lane-2 control waiter did not record itself")
  let controlBefore := sControl.pinnedBroadcasts
  let controlParked := sControl.parked
  e.pushPinnedRaw 2 (LeanIn.Task.Item.ofAction (pure ()))
  let sControlAfter ← e.snapshot
  let controlAfter := sControlAfter.pinnedBroadcasts
  let _ ← e.takeFor 2
  -- Re-stage the probe on worker 0's own lane for the target window.
  let some sProbe ← stageParkedProbe e 0 40
    | throw (IO.userError "pinned-sleep-contract: the lane-0 probe did not record itself")
  let beforeTarget := sProbe.pinnedBroadcasts
  let taken0Before := takenAt sProbe 0
  let lane0Before := laneLen sProbe 0
  let parkedAtTarget := sProbe.parked
  Event.signal fireGoEv
  Event.wait fireDoneEv
  let fireCount ← fireCountCell.atomically do pure (← get)
  let fireTidOpt ← readOptNat fireTidCell
  let cancelSet ← match ← cancelSetCell.atomically do pure (← get) with
    | some b => pure b
    | none   => pure true
  let scheduleCalls ← scheduleCallsCell.atomically do pure (← get)
  -- Publish the post-return reading and wait for the fixture to check the target broadcast.
  let some afterTarget ← readOptNat afterFireCell
    | throw (IO.userError "pinned-sleep-contract: the fire did not record its broadcast count")
  let tids ← metricTids e
  let metric0 := (listAt? tids 0).getD 0
  let metric1 := (listAt? tids 1).getD 0
  let ownerTid ← readNat ownerTidCell
  let ackTid ← readNat ackTidCell
  let acceptedTid ← readNat acceptedCell
  let fireTidNat := fireTidOpt.getD 0
  let ackAfterArm ← match ← ackAfterArmCell.atomically do pure (← get) with
    | some b => pure b
    | none   => pure false
  let ownerWorker := natText (workerOf tids ownerTid)
  let ackWorker := natText (workerOf tids ackTid)
  let fireWorker := natText (workerOf tids fireTidNat)
  let broadcastDelta := afterTarget - beforeTarget
  let controlDelta := controlAfter - controlBefore
  say (s!"ps|target=PS1|acceptedLoop={acceptedTid}|ownerTid={ownerTid}|ownerWorker={ownerWorker}" ++
    s!"|ackTid={ackTid}|ackWorker={ackWorker}|ackAfterArm={boolText ackAfterArm}" ++
    s!"|controlBefore={controlBefore}|controlAfter={controlAfter}|controlDelta={controlDelta}" ++
    s!"|controlParked={controlParked}" ++
    s!"|probeRecorded=1|parkedAtTarget={parkedAtTarget}|lane0Before={lane0Before}|taken0Before={taken0Before}" ++
    s!"|beforeTarget={beforeTarget}|afterTarget={afterTarget}|broadcastDelta={broadcastDelta}" ++
    s!"|fireTid={fireTidNat}|fireWorker={fireWorker}|fireCount={fireCount}" ++
    s!"|cancelSet={boolText cancelSet}|scheduleCalls={scheduleCalls}" ++
    s!"|metric0Tid={metric0}|metric1Tid={metric1}|done=1")
  let stdin ← IO.getStdin
  unless (← stdin.getLine) == "resume\n" do
    throw (IO.userError "pinned-sleep-contract: the target assertion did not release the owner-event wait")
  Event.wait resumeEv
  let finalSnapshot ← e.snapshot
  Event.signal resumeSnapshotTakenEv
  let resumeTidNat ← match ← readOptNat resumedTidCell with
    | some tid => pure tid
    | none => throw (IO.userError "pinned-sleep-contract: owner continuation signalled without its thread id")
  let outcome ← match ← resumedOutcomeCell.atomically do pure (← get) with
    | some value => pure value
    | none => throw (IO.userError "pinned-sleep-contract: owner continuation signalled without its outcome")
  let taken0After := takenAt finalSnapshot 0
  let pinnedTakeDelta := taken0After - taken0Before
  let resumeWorker := natText (workerOf tids resumeTidNat)
  say (s!"ps|scenario=PS1|taken0After={taken0After}|pinnedTakeDelta={pinnedTakeDelta}" ++
    s!"|resumeTid={resumeTidNat}|resumeWorker={resumeWorker}|outcome={outcome}|done=1")
  match ← IO.wait server with
  | .ok () => pure ()
  | .error err => throw err
  IO.Process.exit 0
/-- **PS2: a public cancellation on a second carrier retires the owner's pending `Pinned.sleep` timer.** The fake
clock stores one timer identity in a pending set and returns a retirement action that removes exactly that
identity and invokes `onCancel`; the fake never fires the timer. The connection accepted by worker 0 spawns the
sleeping child and parks in a public leaf; the connection accepted by worker 1 issues the public
`Pinned.cancelShared` on the published handle and observes the public `Pinned.detach` outcome. -/
private structure RetireState where
  executor      : Sched.Executor LeanIn.Task.Item 256
  ownerTid      : Std.Mutex (Option Nat)
  requestTid    : Std.Mutex (Option Nat)
  task          : Std.Mutex (Option (Runtime.PinnedTask Unit))
  release       : Std.Mutex (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  timerId       : Std.Mutex (Option Nat)
  pending       : Std.Mutex (List Nat)
  nextId        : Std.Mutex Nat
  scheduleCalls : Std.Mutex Nat
  retireCalls   : Std.Mutex Nat
  onCancelCount : Std.Mutex Nat
  cancelResult  : Std.Mutex (Option String)
  outcome       : Std.Mutex (Option String)
  armed         : Event
  published     : Event
  parked        : Event
  requestDone   : Event
  claimed       : IO.Ref (Bool × Bool)

/-- The worker index of the thread this action runs on, by equality against the worker-ordered meters. -/
private def workerOfExec (e : Sched.Executor LeanIn.Task.Item 256) : IO (Option Nat) := do
  let tid := (← IO.getTID).toNat
  return workerOf (← metricTids e) tid

/-- Claim one of the two roles; a second connection on a worker leaves the route unused. -/
private def retireClaim (s : RetireState) (owner : Bool) : IO Bool :=
  s.claimed.modifyGet fun (o, r) =>
    if owner then
      (if o then (false, (o, r)) else (true, (true, r)))
    else
      (if r then (false, (o, r)) else (true, (o, true)))

/-- Lift one observation into the shared computation. -/
private def sharedIo {α : Type} (act : IO α) : Runtime.Shared (Except IO.Error α) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do k (← act) ctx⟩)

/-- The fake clock: one unique timer identity per arm, held in a pending set; the returned retirement action
removes exactly that identity and invokes `onCancel` once. The fire is never invoked. -/
private def retireClock (s : RetireState) : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _fire onCancel => do
      let id ← s.nextId.atomically do
        let n ← get
        set (n + 1)
        pure n
      s.timerId.atomically do set (some id)
      s.pending.atomically do modify (fun ids => id :: ids)
      s.scheduleCalls.atomically do modify (fun n => n + 1)
      Event.signal s.armed
      pure (do
        s.retireCalls.atomically do modify (fun n => n + 1)
        let wasPending ← s.pending.atomically do
          let ids ← get
          set (ids.filter (fun x => x != id))
          pure (ids.contains id)
        if wasPending then
          s.onCancelCount.atomically do modify (fun n => n + 1)
          onCancel)
  , swept := false }

/-- The owner handler: spawn one pending sleep on the fake clock, publish its handle, and park in a public leaf
until the control releases it. -/
private def retireOwner (s : RetireState) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let tid ← ownerIO pc IO.getTID
  ownerIO pc (s.ownerTid.atomically do set (some tid.toNat))
  let task ← Runtime.Pinned.spawn (Runtime.Pinned.sleep (retireClock s) (Std.Time.Millisecond.Offset.ofNat 1000))
  ownerIO pc (s.task.atomically do set (some task))
  ownerIO pc (Event.signal s.published)
  let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    s.release.atomically do set (some resume)
    Event.signal s.parked)
  pure ()

/-- The request itself, on the requester's step: one public `Pinned.cancelShared`, then the public detached
outcome. -/
private def retireRequest (s : RetireState) (task : Runtime.PinnedTask Unit) :
    Runtime.Shared (Except IO.Error Unit) := do
  let res ← Runtime.Pinned.cancelShared task (IO.userError "ps2: cancel the pending sleep")
  let resultText := match res with
    | .ok () => "ok"
    | .error _ => "error"
  let _ ← sharedIo (s.cancelResult.atomically do set (some resultText))
  match res with
  | .error err => do
      -- The target record must appear on both paths, so a refused cancellation is reported as a staging
      -- failure by the fixture instead of leaving the invocation to the host watchdog.
      let _ ← sharedIo (Event.signal s.requestDone)
      pure (.error err)
  | .ok () =>
      let outcome ← Runtime.Pinned.detach task
      let outcomeText := match outcome with
        | .ok () => "ok"
        | .error _ => "error"
      let _ ← sharedIo (do
        s.outcome.atomically do set (some outcomeText)
        Event.signal s.requestDone)
      pure (.ok ())

/-- The requester handler on the second carrier. -/
private def retireRequester (s : RetireState) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let tid ← ownerIO pc IO.getTID
  ownerIO pc (s.requestTid.atomically do set (some tid.toNat))
  let task? ← ownerIO pc (s.task.atomically do pure (← get))
  match task? with
  | none => pure ()
  | some task =>
      let _ ← Runtime.Pinned.awaitShared (retireRequest s task)
      pure ()

/-- One public handler: the first connection on each worker claims its role, later ones leave at once. -/
private def retireBody (s : RetireState) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let w ← ownerIO pc (workerOfExec s.executor)
  match w with
  | some 0 =>
      if ← ownerIO pc (retireClaim s true) then retireOwner s pc else pure ()
  | some 1 =>
      if ← ownerIO pc (retireClaim s false) then retireRequester s pc else pure ()
  | _ => pure ()

/-- Run the retirement record. -/
private def runPinnedSleepRetire : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let s : RetireState :=
    { executor := e
    , ownerTid := ← Std.Mutex.new (none : Option Nat)
    , requestTid := ← Std.Mutex.new (none : Option Nat)
    , task := ← Std.Mutex.new (none : Option (Runtime.PinnedTask Unit))
    , release := ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    , timerId := ← Std.Mutex.new (none : Option Nat)
    , pending := ← Std.Mutex.new ([] : List Nat)
    , nextId := ← Std.Mutex.new (0 : Nat)
    , scheduleCalls := ← Std.Mutex.new 0
    , retireCalls := ← Std.Mutex.new 0
    , onCancelCount := ← Std.Mutex.new 0
    , cancelResult := ← Std.Mutex.new (none : Option String)
    , outcome := ← Std.Mutex.new (none : Option String)
    , armed := ← Event.new
    , published := ← Event.new
    , parked := ← Event.new
    , requestDone := ← Event.new
    , claimed := ← IO.mkRef (false, false) }
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    let text : String := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 2) true
        announce (fun pc => retireBody s pc)
      match outcome with
      | .ok () => pure ()
      | .error err => throw err) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← match ← addrCell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  say s!"ps|ready={addr}"
  Event.wait s.published
  Event.wait s.parked
  Event.wait s.armed
  let timerId ← match ← readOptNat s.timerId with
    | some id => pure id
    | none => throw (IO.userError "pinned-sleep-contract: the fake clock stored no timer id")
  let pendingBefore ← s.pending.atomically do pure ((← get).contains timerId)
  say "ps|owner-ready=1"
  Event.wait s.requestDone
  let pendingAfter ← s.pending.atomically do pure ((← get).contains timerId)
  let resume? ← s.release.atomically do pure (← get)
  match resume? with
  | some resume => resume (.value ())
  | none => pure ()
  match ← IO.wait server with
  | .ok () => pure ()
  | .error err => throw err
  let tids ← metricTids e
  let ownerTid ← readNat s.ownerTid
  let requestTid ← readNat s.requestTid
  let scheduleCalls ← s.scheduleCalls.atomically do pure (← get)
  let retireCalls ← s.retireCalls.atomically do pure (← get)
  let onCancelCount ← s.onCancelCount.atomically do pure (← get)
  let cancelResult ← getString s.cancelResult
  let outcome ← getString s.outcome
  say (s!"ps|target=PS2|ownerTid={ownerTid}|ownerWorker={natText (workerOf tids ownerTid)}" ++
    s!"|requestTid={requestTid}|requestWorker={natText (workerOf tids requestTid)}" ++
    s!"|timerId={timerId}|scheduleCalls={scheduleCalls}|pendingBefore={boolText pendingBefore}" ++
    s!"|pendingAfter={boolText pendingAfter}|retireCalls={retireCalls}" ++
    s!"|onCancelCount={onCancelCount}" ++
    s!"|cancelResult={cancelResult}|outcome={outcome}|done=1")
  return 0
public def main (args : List String) : IO UInt32 := do
  match args with
  | "PS1" :: _ => runPinnedSleep
  | "PS2" :: _ => runPinnedSleepRetire
  | _ =>
      say "ps|usage=PS1|PS2"
      return 2
LEAN
}

build_driver() {
  local c="$tmp/PinnedSleep.c" exe="$tmp/pinnedSleep"
  bounded_build lake build LeanIn:static netuv >"$tmp/library-build.log" 2>&1 ||
    setup_error "the library's static artifact did not build" "$(tail -n 30 "$tmp/library-build.log")"
  caller_source
  bounded_build lake env lean --stdin -c "$c" <"$tmp/PinnedSleep.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$exe" "$c" \
    -L .lake/build/lib -lleanin_LeanIn -lnetuv -luv >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$exe" ] || setup_error "the scenario caller executable was not produced"
  driver="$exe"
}

client_run() {
  local port="$1" out="$2"
  exec timeout 180 python3 - "$port" >"$out" 2>&1 <<'PY'
import socket
import sys
import time

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=30)
sock.settimeout(2.0)
payload = b""
reply = b""
eof = 0
deadline = time.time() + 120
try:
    while time.time() < deadline:
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            continue
        if not chunk:
            eof = 1
            break
        reply += chunk
finally:
    sock.close()
print("client|mode=hold|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d"
      % (payload.hex(), len(payload), reply.hex(), len(reply), eof))
PY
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

ready_port() {
  local log="$1" wrc port
  wait_for_line "$log" '^ps\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 30 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 30 "$log")"
  fi
  port="$(sed -n 's/^ps|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 30 "$log")"
  printf '%s' "$port"
}

finish_scenario() {
  local log="$1" rc
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] ||
    setup_error "the caller did not finish before the host watchdog after the target broadcast matched" \
      "log: $(tail -n 40 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 40 "$log")"
}
# PS2 — a public cancellation on the second carrier retires the owner's pending sleep timer. The two loopback
# clients are opened in accept order, so the owner's body lands on worker 0 and the cancellation request on
# worker 1. The assertion samples the fake clock's own pending set after the detached outcome resolves, which
# is after the cancellation's registered observers have run.
if [ "$scenario" = "PS2" ]; then
  driver=""
  build_driver

  log="$tmp/ps2.log"
  : >"$log"
  timeout "$watchdog" "$driver" PS2 >"$log" 2>&1 &
  helper_pid=$!
  port="$(ready_port "$log")"
  client_run "$port" "$tmp/client1.log" &
  client_pid=$!
  wait_for_line "$log" '^ps\|owner-ready=1$' "$helper_pid"
  owner_rc=$?
  [ "$owner_rc" -eq 0 ] ||
    setup_error "the caller did not publish the owner's parked record within the setup bound" \
      "$(tail -n 40 "$log")"
  client_run "$port" "$tmp/client2.log" &
  client2_pid=$!
  wait_for_line "$log" '^ps\|target=PS2\|' "$helper_pid"
  target_rc=$?
  if [ "$target_rc" -eq 2 ]; then
    setup_error "the caller did not publish its target measurement within the setup bound" \
      "$(tail -n 40 "$log")"
  fi
  [ "$target_rc" -eq 0 ] ||
    setup_error "the caller exited before publishing its target measurement" "$(tail -n 40 "$log")"
  target_count="$(grep -c '^ps|target=PS2|' "$log" || true)"
  [ "$target_count" -eq 1 ] ||
    setup_error "PS2 produced no single target measurement" "found $target_count target record(s)" \
      "log: $(tail -n 40 "$log")"
  target_line="$(grep '^ps|target=PS2|' "$log" | head -1)"

  require_nats "$target_line" ownerTid requestTid timerId scheduleCalls pendingBefore pendingAfter \
    retireCalls onCancelCount
  require_workers "$target_line" ownerWorker requestWorker

  # Staging conditions establish that the target observation is reachable.
  [ "$(field "$target_line" scheduleCalls)" = "1" ] ||
    setup_error "the fake clock's scheduleCancel was not called exactly once" "record: $target_line"
  [ "$(field "$target_line" pendingBefore)" = "1" ] ||
    setup_error "the fake's pending set did not hold the armed timer id before the cancellation" \
      "record: $target_line"
  [ "$(field "$target_line" cancelResult)" = "ok" ] ||
    setup_error "the public cancellation request was not admitted" "record: $target_line"
  [ "$(field "$target_line" ownerWorker)" = "0" ] ||
    setup_error "the group route did not place the owner connection on worker 0" "record: $target_line"
  [ "$(field "$target_line" requestWorker)" = "1" ] ||
    setup_error "the cancellation request did not run on the second carrier" "record: $target_line"
  [ "$(field "$target_line" ownerTid)" != "$(field "$target_line" requestTid)" ] ||
    setup_error "the owner and the requester recorded one thread" "record: $target_line"

  # PS2 Then: the same timer id is gone, and the stored retirement action ran exactly once, invoking
  # onCancel. retireCalls counts the action's invocations; onCancelCount counts the onCancel calls it made,
  # which the fake guards on the identity still being pending, so the pair rejects a repeated retirement that
  # only looked settled. The pre-cancel pendingBefore reading is the control for the absence detector: it
  # establishes that this same pending set could report the armed identity at all.
  [ "$(field "$target_line" pendingAfter)" = "0" ] ||
    assertion_failed "the same timer id is not pending after the cancellation" \
      "timerId=$(field "$target_line" timerId)" \
      "pendingBefore=$(field "$target_line" pendingBefore)" \
      "pendingAfter=$(field "$target_line" pendingAfter)" \
      "retireCalls=$(field "$target_line" retireCalls)" \
      "onCancelCount=$(field "$target_line" onCancelCount)" \
      "record: $target_line"
  [ "$(field "$target_line" retireCalls)" = "1" ] ||
    assertion_failed "the stored retirement action did not run exactly once" \
      "retireCalls=$(field "$target_line" retireCalls)" \
      "onCancelCount=$(field "$target_line" onCancelCount)" \
      "record: $target_line"
  [ "$(field "$target_line" onCancelCount)" = "1" ] ||
    assertion_failed "the timer retirement did not invoke onCancel exactly once" \
      "retireCalls=$(field "$target_line" retireCalls)" \
      "onCancelCount=$(field "$target_line" onCancelCount)" \
      "record: $target_line"
  [ "$(field "$target_line" outcome)" = "error" ] ||
    assertion_failed "the cancelled sleep settled with a non-error outcome" "record: $target_line"

  wait "$client_pid"
  client_rc=$?
  client_pid=""
  [ "$client_rc" -eq 0 ] ||
    setup_error "the owner's loopback client did not finish" "exit status: $client_rc" \
      "$(tail -n 20 "$tmp/client1.log")"
  wait "$client2_pid"
  client2_rc=$?
  client2_pid=""
  [ "$client2_rc" -eq 0 ] ||
    setup_error "the requester's loopback client did not finish" "exit status: $client2_rc" \
      "$(tail -n 20 "$tmp/client2.log")"
  finish_scenario "$log"

  printf 'pinned-sleep-contract|PS2|ownerTid=%s|ownerWorker=%s|requestTid=%s|requestWorker=%s|timerId=%s|pendingBefore=%s|pendingAfter=%s|retireCalls=%s|onCancelCount=%s|cancelResult=%s|outcome=%s\n' \
    "$(field "$target_line" ownerTid)" "$(field "$target_line" ownerWorker)" \
    "$(field "$target_line" requestTid)" "$(field "$target_line" requestWorker)" \
    "$(field "$target_line" timerId)" "$(field "$target_line" pendingBefore)" \
    "$(field "$target_line" pendingAfter)" "$(field "$target_line" retireCalls)" \
    "$(field "$target_line" onCancelCount)" \
    "$(field "$target_line" cancelResult)" "$(field "$target_line" outcome)"
  exit 0
fi

driver=""
build_driver

log="$tmp/ps1.log"
mkfifo "$tmp/resume" || setup_error "cannot create the owner-event gate"
: >"$log"
timeout "$watchdog" "$driver" PS1 <"$tmp/resume" >"$log" 2>&1 &
helper_pid=$!
exec {resume_fd}>"$tmp/resume" || setup_error "cannot open the owner-event gate"
port="$(ready_port "$log")"
client_run "$port" "$tmp/client.log" &
client_pid=$!
wait_for_line "$log" '^ps\|target=PS1\|' "$helper_pid"
target_rc=$?
if [ "$target_rc" -eq 2 ]; then
  setup_error "the caller did not publish its target measurement within the setup bound" "$(tail -n 40 "$log")"
fi
[ "$target_rc" -eq 0 ] ||
  setup_error "the caller exited before publishing its target measurement" "$(tail -n 40 "$log")"
target_count="$(grep -c '^ps|target=PS1|' "$log" || true)"
[ "$target_count" -eq 1 ] ||
  setup_error "PS1 produced no single target measurement" "found $target_count target record(s)" \
    "log: $(tail -n 40 "$log")"
target_line="$(grep '^ps|target=PS1|' "$log" | head -1)"

require_nats "$target_line" acceptedLoop ownerTid ackTid controlBefore controlAfter controlDelta \
  controlParked parkedAtTarget lane0Before taken0Before beforeTarget afterTarget broadcastDelta fireTid fireCount \
  scheduleCalls metric0Tid metric1Tid
require_workers "$target_line" ownerWorker ackWorker fireWorker

# Staging conditions establish that the target observation is reachable.
[ "$(field "$target_line" ackAfterArm)" = "1" ] ||
  setup_error "the owner child acknowledged before the sleep registration was stored" "record: $target_line"
[ "$(field "$target_line" controlDelta)" = "1" ] ||
  setup_error "the affirmative control's foreign pinned push did not raise the broadcast count" \
    "controlBefore=$(field "$target_line" controlBefore)" "controlAfter=$(field "$target_line" controlAfter)" \
    "record: $target_line"
[ "$(field "$target_line" controlParked)" -ge 1 ] ||
  setup_error "the control push ran with no parked waiter recorded" "record: $target_line"
[ "$(field "$target_line" probeRecorded)" = "1" ] ||
  setup_error "the lane-0 probe did not record itself" "record: $target_line"
[ "$(field "$target_line" parkedAtTarget)" -ge 1 ] ||
  setup_error "the target window began with no parked waiter" "record: $target_line"
[ "$(field "$target_line" lane0Before)" = "0" ] ||
  setup_error "worker 0's lane was not empty at the target baseline" "record: $target_line"
[ "$(field "$target_line" metric0Tid)" != "$(field "$target_line" metric1Tid)" ] ||
  setup_error "the two carriers recorded one thread id" "record: $target_line"
[ "$(field "$target_line" acceptedLoop)" = "$(field "$target_line" metric0Tid)" ] ||
  setup_error "the connection's accepted loop is not worker 0's thread" "record: $target_line"
[ "$(field "$target_line" ownerWorker)" = "0" ] ||
  setup_error "the group route did not place the connection on worker 0" "record: $target_line"
[ "$(field "$target_line" fireWorker)" = "none" ] ||
  setup_error "the timer actor is one of the carriers, not a dedicated thread" "record: $target_line"
[ "$(field "$target_line" scheduleCalls)" = "1" ] ||
  setup_error "the fake clock's scheduleCancel was not called exactly once" "record: $target_line"

# PS1 Then, first: the callback's post-return target-window broadcast.
[ "$(field "$target_line" broadcastDelta)" = "1" ] ||
  assertion_failed "afterTarget - beforeTarget == 1" \
    "beforeTarget=$(field "$target_line" beforeTarget)" "afterTarget=$(field "$target_line" afterTarget)" \
    "broadcastDelta=$(field "$target_line" broadcastDelta)" \
    "controlDelta=$(field "$target_line" controlDelta) (the same counter moved once on the control push)" \
    "record: $target_line"

# Only after the target assertion holds does the caller wait for the owner's event-driven resumption.
printf 'resume\n' >&"$resume_fd" || setup_error "cannot release the owner-event wait"
exec {resume_fd}>&-
finish_scenario "$log"
wait "$client_pid"
client_rc=$?
client_pid=""
[ "$client_rc" -eq 0 ] ||
  setup_error "the loopback client did not finish" "exit status: $client_rc" "$(tail -n 20 "$tmp/client.log")"

count="$(grep -c '^ps|scenario=PS1|' "$log" || true)"
[ "$count" -eq 1 ] ||
  setup_error "PS1 produced no single owner-resumption record" "found $count record(s)" \
    "log: $(tail -n 40 "$log")"
line="$(grep '^ps|scenario=PS1|' "$log" | head -1)"

require_nats "$line" taken0After pinnedTakeDelta resumeTid
require_workers "$line" resumeWorker

[ "$(field "$target_line" fireTid)" != "$(field "$target_line" ownerTid)" ] ||
  assertion_failed "the fire ran on the connection owner's thread" \
    "fireTid=$(field "$target_line" fireTid)" "ownerTid=$(field "$target_line" ownerTid)" \
    "record: $target_line"
[ "$(field "$target_line" fireCount)" = "1" ] ||
  assertion_failed "the stored fire was not invoked exactly once" "record: $target_line"
[ "$(field "$target_line" cancelSet)" = "0" ] ||
  assertion_failed "the sleep's cancellation token was set when the fire ran" "record: $target_line"
[ "$(field "$line" resumeWorker)" = "$(field "$target_line" ownerWorker)" ] ||
  assertion_failed "the sleep continuation did not resume on the connection owner's worker" \
    "resumeWorker=$(field "$line" resumeWorker)" "ownerWorker=$(field "$target_line" ownerWorker)" \
    "record: $line"
[ "$(field "$line" resumeTid)" = "$(field "$target_line" metric0Tid)" ] ||
  assertion_failed "the sleep continuation did not resume on worker 0's thread" \
    "resumeTid=$(field "$line" resumeTid)" "metric0Tid=$(field "$target_line" metric0Tid)" "record: $line"
[ "$(field "$line" pinnedTakeDelta)" = "1" ] ||
  assertion_failed "taken0After - taken0Before == 1" \
    "taken0Before=$(field "$target_line" taken0Before)" "taken0After=$(field "$line" taken0After)" \
    "record: $line"
[ "$(field "$line" outcome)" = "ok" ] ||
  assertion_failed "the sleep resumed with an error outcome" "record: $line"

client_line="$(grep '^client|mode=hold|' "$tmp/client.log" | head -1)"
[ -n "$client_line" ] || setup_error "the loopback client produced no record" "$(cat "$tmp/client.log")"
[ "$(field "$client_line" sentLen)" = "0" ] ||
  setup_error "the client sent a payload" "client: $client_line"

printf 'pinned-sleep-contract|PS1|ownerTid=%s|fireTid=%s|ownerWorker=%s|resumeTid=%s|resumeWorker=%s|broadcastDelta=%s|pinnedTakeDelta=%s|controlDelta=%s|cancelSet=%s|fireCount=%s|outcome=%s\n' \
  "$(field "$target_line" ownerTid)" "$(field "$target_line" fireTid)" "$(field "$target_line" ownerWorker)" \
  "$(field "$line" resumeTid)" "$(field "$line" resumeWorker)" \
  "$(field "$target_line" broadcastDelta)" "$(field "$line" pinnedTakeDelta)" \
  "$(field "$target_line" controlDelta)" "$(field "$target_line" cancelSet)" \
  "$(field "$target_line" fireCount)" "$(field "$line" outcome)"

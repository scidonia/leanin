#!/usr/bin/env bash
#
# Pinned cross-executor cancellation contract. See
# tests/pinned-cross-executor-cancel-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/pinned-cross-executor-cancel-contract.sh PCX1
#   nix develop -c bash tests/pinned-cross-executor-cancel-contract.sh PCX2
#   nix develop -c bash tests/pinned-cross-executor-cancel-contract.sh PCX3
#
# The shell compiles a temporary public Lean caller from the heredoc below and links it against this checkout's
# objects, the way tests/pinned-api-contract.sh does. The caller starts two distinct public
# `Runtime.serveGroupCarriers` routes, each on a metered executor with one carrier numbered 0, serves real
# local loopback clients, and prints one `pcx|scenario=...` record. Nothing edits a source file, adds a
# `LeanIn/Test/Control.lean` mode, or installs a test-only route; the only peer is a local socket.
#
# PCX1: B (worker 0 of executor B) calls the public `Pinned.cancel` on an already-completed public pinned child
# of executor A (owner worker 0). The expected own-Then red at the unchanged base is `foreignCancelResult=error`:
# the current guard compares only worker numbers, so the foreign call returns normally. Before that assertion the
# record carries a positive control for the public `Snapshot.pinned` lane detector it later uses for the
# duplicate and stale queue-absence claims: B's request for a fourth, armed control target is issued while A's
# only carrier is synchronously held inside a public `PinnedConn.awaitLeaf` owner callback, and the caller reads
# the lane as `0`, then `1` while the request is known to have returned, then `0` after the drain. The same
# record also asserts the permitted cross-executor `cancelShared` content (admitted, detached error, one
# owner-lane take and one foreign broadcast around the first request, terminal duplicate a no-op with two
# held-carrier lane samples, finalizer and detached settlement once, stale handle refused after the route
# returned and the carriers stopped with no carrier left to hide an enqueue). Those fields are content of the
# same composite Then and are not claimed to fail on the base.
#
# PCX2: one public `Pinned.await` waiter on the target owner's executor must be resumed there by a foreign
# `cancelShared` settlement. The caller measures A's `pinnedBroadcasts` delta for that deferred delivery before
# any recovery. The expected own-Then red at the unchanged base is a delta of 0: the numeric-worker branch chooses
# the owner-only lane push, which sets no readiness bit and broadcasts nothing.
#
# PCX3: B (worker 0 of executor B) calls the public `Pinned.await` on an already-completed public pinned child
# of executor A (owner worker 0). The A owner's own `Pinned.await` on the same completed handle returns `42`
# first, as a setup control.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold; 2 a setup
# error before the assertion (build, compile, link, route start/return, a local client, an absent/repeated/
# malformed record, or a staged public state the fixture set up — worker identities, executor separation, route
# return or carrier stop — that is not the value it staged).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
  PCX1 | PCX2 | PCX3) ;;
  *)
    printf 'setup error: usage: %s PCX1|PCX2|PCX3\n' "$0" >&2
    exit 2
    ;;
esac
label="$scenario"

readonly build_watchdog="${LEANIN_PCX_BUILD_WATCHDOG:-1800}"
readonly watchdog="${LEANIN_PCX_WATCHDOG:-300}"
readonly peer_watchdog="${LEANIN_PCX_PEER_BOUND:-180}"

setup_error() {
  printf 'pinned-cross-executor-cancel-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-cross-executor-cancel-contract: %s assertion failed: %s\n' "$label" "$1" >&2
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

# record_fields <record-after-tag> — the record's field names in order, space separated, so a reordered,
# duplicated, missing or extra field cannot be read as the staged one.
record_fields() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n 's/^\([A-Za-z][A-Za-z0-9_]*\)=.*$/\1/p' | paste -sd' ' -
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-cross-executor-cancel.XXXXXX")" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
driver_pid=""
peer_pid=""

cleanup() {
  for pid in "$peer_pid" "$driver_pid"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback peers need it"

# --- link inputs and the temporary caller ----------------------------------------------------------
# The caller is compiled from the heredoc below and linked against this checkout's objects. An absent link
# response is built from `controls`; a response generated in another worktree is rewritten onto this tree.

rewrite_link() {
  python3 - "$1" "$repo_root" "$2" <<'PY'
import sys

rsp, root, out = sys.argv[1], sys.argv[2], sys.argv[3]
keep = (
    "LeanIn/Runtime/Basic.c.o.export",
    "LeanIn/Runtime/Io.c.o.export",
    "LeanIn/Runtime/Leaf.c.o.export",
    "LeanIn/Runtime/Clock.c.o.export",
    "LeanIn/Runtime/Time.c.o.export",
    "LeanIn/Runtime/Net.c.o.export",
    "LeanIn/Runtime/Multi.c.o.export",
    "LeanIn/Runtime/VM.c.o.export",
    "LeanIn/Runtime/Scope.c.o.export",
    "LeanIn/Runtime/AtomicUInt64.c.o.export",
    "LeanIn/Runtime/Driver.c.o.export",
    "LeanIn/Task/Basic.c.o.export",
    "LeanIn/Task/Send.c.o.export",
    "LeanIn/Task/Error.c.o.export",
    "LeanIn/Task/Registry.c.o.export",
    "LeanIn/Task/Sync.c.o.export",
    "LeanIn/Sched/Basic.c.o.export",
    "LeanIn/Sched/Executor.c.o.export",
    "LeanIn/Sched/OwnerCell.c.o.export",
    "LeanIn/Runtime/PinnedCell.c.o.export",
    "LeanIn/Sched/Pool.c.o.export",
    "LeanIn/Sched/Scheduler.c.o.export",
    "LeanIn/Sched/LaneProvenance.c.o.export",
    "LeanIn/Data/Deque.c.o.export",
    "LeanIn/Data/Ring.c.o.export",
    "LeanIn/Data/Slots.c.o.export",
    "LeanIn/Model/Pool.c.o.export",
    "LeanIn/Model/Scheduler.c.o.export",
    "LeanIn/Model/Inject.c.o.export",
    "LeanIn/Model/Multi.c.o.export",
)
lines = []
for raw in open(rsp, "r"):
    s = raw.strip()
    if ".c.o.export" in s and not any(k in s for k in keep):
        continue
    if s.startswith('"') and s.endswith('"'):
        p = s[1:-1]
        i = p.find("/.lake/")
        if i != -1 and p.startswith("/"):
            p = root + p[i:]
        s = '"' + p + '"'
    lines.append(s)
open(out, "w").write("\n".join(lines) + "\n")
PY
}

check_link_paths() {
  python3 - "$1" <<'PY'
import os, sys
bad = []
for raw in open(sys.argv[1]):
    s = raw.strip()
    if s.startswith('"/') and s.endswith('"'):
        p = s[1:-1]
        if not os.path.exists(p):
            bad.append(p)
if bad:
    print("\n".join(bad))
    sys.exit(1)
PY
}

prepare_link() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  # The linked objects must be the ones this source tree produces: a `.lake/build` left from another revision
  # would link old objects and report on a tree that no longer exists, and a warm one whose executable link
  # response and `.c.o.export` files predate the current source would link stale copies of current objects.
  # Build the fixture's `controls` target incrementally before any object path is taken from the response: it
  # refreshes the module objects together with the linked `.c.o.export` set and `controls.rsp`, which building a
  # module alone leaves stale on a warm checkout.
  bounded_build lake build controls >"$tmp/controls.current" 2>&1 ||
    setup_error "the fixture's link inputs did not build from this tree" \
      "$(tail -n 30 "$tmp/controls.current")"
  [ -f "$rsp" ] || setup_error "missing link response: .lake/build/bin/controls.rsp"
  rewrite_link "$rsp" "$tmp/link.base"
  local missing
  if ! missing="$(check_link_paths "$tmp/link.base")"; then
    setup_error "the link response lists objects this tree does not have" "$missing"
  fi
  local name
  for name in Runtime/Basic Runtime/Io Runtime/Net Runtime/Leaf Runtime/Time \
              Runtime/AtomicUInt64 Runtime/Driver \
              Task/Basic Task/Error Task/Registry Task/Sync Task/Send \
              Sched/Basic Sched/Executor Sched/Pool Sched/Scheduler Sched/LaneProvenance \
              Data/Deque Data/Ring Data/Slots \
              Model/Pool Model/Scheduler Model/Inject Model/Multi; do
    grep -q "LeanIn/$name.c.o.export" "$tmp/link.base" ||
      setup_error "the link response omits LeanIn/$name" \
        "the response was generated for a different module set"
  done
  [ -f "$repo_root/.lake/build/ir/LeanIn/Runtime/Net.c.o.export" ] ||
    setup_error "this checkout has no LeanIn.Runtime.Net object" \
      "the link response must describe this tree, not another worktree"
  if [ ! -f "$repo_root/.lake/build/lib/libnetuv.a" ]; then
    bounded_build lake build netuv >"$tmp/netuv.build" 2>&1 ||
      setup_error "the socket shim did not build" "$(tail -n 30 "$tmp/netuv.build")"
  fi
}

caller_source() {
  cat >"$tmp/PinnedCrossExecutorCancel.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

/-! The temporary public caller for tests/pinned-cross-executor-cancel-contract.sh. It starts two public
`Runtime.serveGroupCarriers` routes on distinct one-carrier executors, serves local loopback clients, drives the
public `Pinned.cancel` / `Pinned.cancelShared` / `Pinned.detach` / `Pinned.await` surface through the caller's own
cells, and prints one record. It reads only the public executor snapshot, metrics and owner-token comparison. -/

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

/-- A saved `awaitLeaf` completion. A structure rather than a bare function so a mutex's state type is concrete;
the toolchain's `MonadStateOf` search does not resolve a function-typed state. -/
private structure Resume where
  run : Runtime.PinnedConn.LeafResult Unit → IO Unit

/-- A latched asynchronous gate: a pinned step parks with `PinnedConn.awaitLeaf`, and the caller fires the saved
continuation through the connection's own owner delivery. -/
private structure Gate where
  fired   : Std.Mutex Bool
  waiters : Std.Mutex (List Resume)

private def Gate.new : IO Gate := do
  return { fired := ← Std.Mutex.new false, waiters := ← Std.Mutex.new [] }

private def Gate.fire (g : Gate) : IO Unit := do
  g.fired.atomically do set true
  let ws ← g.waiters.atomically do
    let xs : List Resume ← get
    set ([] : List Resume)
    pure xs
  for w in ws do w.run (.value ())

private def Gate.await (g : Gate) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let r ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
    let fired ← g.fired.atomically do pure (← get)
    if fired then
      resume (.value ())
    else
      g.waiters.atomically do
        let xs : List Resume ← get
        set ((⟨resume⟩ : Resume) :: xs))
  match r with
  | .value () => pure ()
  | .error e => throw e
  | .abort e => throw e

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def oneLine (text : String) : String := (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def outcomeText : Except IO.Error Unit → String
  | .ok () => "ok"
  | .error e => "error:" ++ errorText e

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def optText : Option String → String
  | some s => s
  | none   => "none"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

private def setOptNat (cell : Std.Mutex (Option Nat)) (v : Option Nat) : IO Unit := do
  cell.atomically do set v

private def setOptString (cell : Std.Mutex (Option String)) (v : String) : IO Unit := do
  cell.atomically do set (some v)

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

/-- Worker `i`'s public pinned-lane depth: the snapshot carries one scalar depth per worker and no payloads. -/
private def laneLen (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (listAt? s.pinned i).getD 0

private def takenAt (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (listAt? s.pinnedTaken i).getD 0

/-- The public owner escape: one arbitrary IO action on the connection's owner through
`PinnedConn.awaitLeaf`, whose completion re-enters the pinned step through the connection's owner route. -/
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

/-- A clock whose timer never fires: the sleeping child parks on its own cell and no retirement runs. -/
private def idleClock : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => pure (pure ())
  , swept := false }

/-- The same never-firing timer, plus a signal from the step that arms it, so the caller knows the pending
target really parked. -/
private def armedClock (ev : Event) : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => do
      Event.signal ev
      pure (pure ())
  , swept := false }

private partial def waitParkedIdleFuel (e : Sched.Executor LeanIn.Task.Item 256) (fuel : Nat) :
    IO Unit := do
  let s ← e.snapshot
  if s.parked == 1 && laneLen s 0 == 0 then pure ()
  else if fuel == 0 then
    throw (IO.userError
      s!"pinned-cross-executor-cancel: the owner executor never settled into its parked idle state (parked={s.parked}, lane={laneLen s 0})")
  else do
    IO.sleep 5
    waitParkedIdleFuel e (fuel - 1)

private def waitParkedIdle (e : Sched.Executor LeanIn.Task.Item 256) : IO Unit :=
  waitParkedIdleFuel e 6000

/-- Wait until the requester's only carrier is parked with nothing held and worker 0's lane empty. After the
detach child's item ran and its step suspended in the pending Join registration, and the parent suspended on its
gate, this is the public state the barrier reads before releasing either gate. -/
private partial def waitRequesterIdleFuel (e : Sched.Executor LeanIn.Task.Item 256) (fuel : Nat) :
    IO (Sched.Snapshot LeanIn.Task.Item 256) := do
  let s ← e.snapshot
  if s.parked == 1 && s.held == 0 && laneLen s 0 == 0 then return s
  else if fuel == 0 then
    throw (IO.userError
      s!"pinned-cross-executor-cancel: the requester never settled into its parked idle state (parked={s.parked}, held={s.held}, lane={laneLen s 0})")
  else do
    IO.sleep 5
    waitRequesterIdleFuel e (fuel - 1)

private def waitRequesterIdle (e : Sched.Executor LeanIn.Task.Item 256) :
    IO (Sched.Snapshot LeanIn.Task.Item 256) :=
  waitRequesterIdleFuel e 6000

private def startRoute (e : Sched.Executor LeanIn.Task.Item 256) (hooks : Runtime.Hooks) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit)
    (outcomeCell : Std.Mutex (Option String)) : IO (Task (Except IO.Error Unit)) := do
  IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) count? true announce body
      outcomeCell.atomically do set (some (outcomeText outcome))) _root_.Task.Priority.dedicated

private def awaitRoute (t : Task (Except IO.Error Unit)) (which : String) : IO Unit := do
  match ← IO.wait t with
  | .ok () => pure ()
  | .error e => throw (IO.userError s!"pinned-cross-executor-cancel: the {which} route failed: {errorText e}")

/-! ### PCX1 — a foreign direct cancel is refused, and a cross-executor request is defined -/

private def runPCX1 : IO UInt32 := do
  let ea ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let eb ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooksA ← Runtime.Hooks.new
  let hooksB ← Runtime.Hooks.new
  let aAddrCell ← Std.Mutex.new (none : Option String)
  let bAddrCell ← Std.Mutex.new (none : Option String)
  let aAddrEv ← Event.new
  let bAddrEv ← Event.new
  let handlesEv ← Event.new
  let controlArmedEv ← Event.new
  let controlHoldStarted ← Event.new
  let controlHoldRelease ← Event.new
  let controlQueued ← Event.new
  let controlProceed ← Event.new
  let controlDetachedEv ← Event.new
  let foreignDone ← Event.new
  let foreignProceed ← Event.new
  let secondSettled ← Event.new
  let duplicateHoldStarted ← Event.new
  let duplicateHoldRelease ← Event.new
  let duplicateProceed ← Event.new
  let duplicateDone ← Event.new
  let duplicateWaitEv ← Event.new
  let goB ← Gate.new
  let staleEv ← Event.new
  let ownerRelease ← Std.Mutex.new (none : Option Resume)
  let scenarioRelease ← Std.Mutex.new (none : Option Resume)
  let completedCell ← Std.Mutex.new (none : Option (Runtime.PinnedTask Unit))
  let controlCell ← Std.Mutex.new (none : Option (Runtime.PinnedTask Unit))
  let controlResult ← Std.Mutex.new (none : Option String)
  let controlChildOutcome ← Std.Mutex.new (none : Option String)
  let controlChildText ← Std.Mutex.new (none : Option String)
  let controlLaneBefore ← Std.Mutex.new (none : Option Nat)
  let controlLanePending ← Std.Mutex.new (none : Option Nat)
  let controlLaneDrained ← Std.Mutex.new (none : Option Nat)
  let pendingCell ← Std.Mutex.new (none : Option (Runtime.PinnedTask Unit))
  let pending2Cell ← Std.Mutex.new (none : Option (Runtime.PinnedTask Unit))
  let finalizerCount ← Std.Mutex.new (0 : Nat)
  let detachCount ← Std.Mutex.new (0 : Nat)
  let secondResult ← Std.Mutex.new (none : Option String)
  let secondText ← Std.Mutex.new (none : Option String)
  let secondChildOutcome ← Std.Mutex.new (none : Option String)
  let secondChildText ← Std.Mutex.new (none : Option String)
  let targetOwnerWorker ← Std.Mutex.new (none : Option Nat)
  let requestWorker ← Std.Mutex.new (none : Option Nat)
  let foreignResult ← Std.Mutex.new (none : Option String)
  let foreignText ← Std.Mutex.new (none : Option String)
  let firstResult ← Std.Mutex.new (none : Option String)
  let firstText ← Std.Mutex.new (none : Option String)
  let childOutcome ← Std.Mutex.new (none : Option String)
  let childText ← Std.Mutex.new (none : Option String)
  let takenBefore ← Std.Mutex.new (none : Option Nat)
  let takenAfter ← Std.Mutex.new (none : Option Nat)
  let broadcastBefore ← Std.Mutex.new (none : Option Nat)
  let broadcastAfter ← Std.Mutex.new (none : Option Nat)
  let duplicateResult ← Std.Mutex.new (none : Option String)
  let dupQueueBefore ← Std.Mutex.new (none : Option Nat)
  let dupQueueAfter ← Std.Mutex.new (none : Option Nat)
  let staleResult ← Std.Mutex.new (none : Option String)
  let staleQueueBefore ← Std.Mutex.new (none : Option Nat)
  let staleQueueAfter ← Std.Mutex.new (none : Option Nat)
  let aStopping ← Std.Mutex.new (none : Option Bool)
  let aOutcomeCell ← Std.Mutex.new (none : Option String)
  let bOutcomeCell ← Std.Mutex.new (none : Option String)
  let aReturned ← IO.mkRef (false : Bool)
  let controlReason : IO.Error := .userError "PCX1: control cross-executor cancellation"
  let firstReason : IO.Error := .userError "PCX1: first cross-executor cancellation"
  let secondReason : IO.Error := .userError "PCX1: second cross-executor cancellation"
  let announceA : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    aAddrCell.atomically do set (some (addrText addr))
    Event.signal aAddrEv
  let announceB : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    bAddrCell.atomically do set (some (addrText addr))
    Event.signal bAddrEv
  let aBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← ownerIO pc tidNow
    let tids ← ownerIO pc (metricTids ea)
    ownerIO pc (setOptNat targetOwnerWorker (workerOf tids tid))
    -- The separate already-completed handle: only the foreign direct-cancel refusal uses it, and it carries
    -- no finalizer.
    let completed ← Runtime.Pinned.spawn (pure ())
    -- The control target: an independently armed, still-pending handle with no finalizer. Its never-firing
    -- clock's arm signals the caller, so the control request below always meets a pending target.
    let control ← Runtime.Pinned.spawn
      (Runtime.Pinned.sleep (armedClock controlArmedEv) (Std.Time.Millisecond.Offset.ofNat 1000))
    -- The first pending target: the measured foreign wake and detached error, with no finalizer, so the
    -- interval around that request holds only the request's own lane item.
    let pending ← Runtime.Pinned.spawn
      (Runtime.Pinned.sleep idleClock (Std.Time.Millisecond.Offset.ofNat 1000))
    -- The second pending target: it carries the registered finalizer, and its own request and detached
    -- settlement own the finalizer/settlement counts.
    let pending2 ← Runtime.Pinned.spawn (Runtime.Pinned.finally
      (Runtime.Pinned.sleep idleClock (Std.Time.Millisecond.Offset.ofNat 1000))
      (ownerIO pc (finalizerCount.atomically do modify (fun n => n + 1))))
    ownerIO pc (do
      completedCell.atomically do set (some completed)
      controlCell.atomically do set (some control)
      pendingCell.atomically do set (some pending)
      pending2Cell.atomically do set (some pending2)
      Event.signal handlesEv)
    -- The owner parks here until the caller fires this completion; the resumed step then holds this connection's
    -- only carrier synchronously inside a public owner callback, so a foreign request's lane item cannot be
    -- consumed before the caller's sample.
    let _ ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      ownerRelease.atomically do set (some (⟨resume⟩ : Resume)))
    ownerIO pc (do
      Event.signal controlHoldStarted
      Event.wait controlHoldRelease)
    -- The scenario park: every earlier request runs while the step waits here, and the caller fires this
    -- completion only to hold the carrier around the terminal duplicate.
    let _ ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      scenarioRelease.atomically do set (some (⟨resume⟩ : Resume)))
    ownerIO pc (do
      Event.signal duplicateHoldStarted
      Event.wait duplicateHoldRelease)
    pure ()
  let bBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← ownerIO pc tidNow
    let tids ← ownerIO pc (metricTids eb)
    ownerIO pc (setOptNat requestWorker (workerOf tids tid))
    Gate.await goB pc
    let completed? ← ownerIO pc (completedCell.atomically do pure (← get))
    let control? ← ownerIO pc (controlCell.atomically do pure (← get))
    let pending? ← ownerIO pc (pendingCell.atomically do pure (← get))
    let pending2? ← ownerIO pc (pending2Cell.atomically do pure (← get))
    let completed ← match completed? with
      | some t => pure t
      | none => throw (.userError "PCX1: the completed target handle was not published")
    let control ← match control? with
      | some t => pure t
      | none => throw (.userError "PCX1: the control target handle was not published")
    let pending ← match pending? with
      | some t => pure t
      | none => throw (.userError "PCX1: the first pending target handle was not published")
    let pending2 ← match pending2? with
      | some t => pure t
      | none => throw (.userError "PCX1: the second pending target handle was not published")
    -- The lane detector's positive control: one admitted cross-executor request for the armed control target,
    -- recorded before the caller's sample. B then blocks without awaiting detach, so the pending lane item
    -- cannot be consumed while the caller reads it.
    let controlCancel ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.cancelShared control controlReason)
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      controlResult.atomically do
        set (some (match controlCancel with | .ok _ => "ok" | .error _ => "error"))
      Event.signal controlQueued
      Event.wait controlProceed)
    let controlDetached ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.detach control)
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      controlChildOutcome.atomically do
        set (some (match controlDetached with | .ok _ => "ok" | .error _ => "error"))
      controlChildText.atomically do
        set (some (match controlDetached with | .ok _ => "-" | .error e => errorText e))
      Event.signal controlDetachedEv)
    -- (1) The foreign direct cancel of an already-completed handler: a same-number caller on executor B.
    let direct ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.cancel completed (.userError "PCX1: foreign direct cancel")
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      foreignResult.atomically do
        set (some (match direct with | .ok _ => "ok" | .error _ => "error"))
      foreignText.atomically do
        set (some (match direct with | .ok _ => "-" | .error e => errorText e))
      Event.signal foreignDone
      Event.wait foreignProceed)
    -- (2) The first pending target: one permitted request sampled around it; this target has no finalizer.
    let before ← ownerIO pc ea.snapshot
    ownerIO pc (do
      takenBefore.atomically do set (some (takenAt before 0))
      broadcastBefore.atomically do set (some before.pinnedBroadcasts))
    let first ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.cancelShared pending firstReason)
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      firstResult.atomically do
        set (some (match first with | .ok _ => "ok" | .error _ => "error"))
      firstText.atomically do
        set (some (match first with | .ok _ => "-" | .error e => errorText e)))
    let detached ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.detach pending)
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      childOutcome.atomically do
        set (some (match detached with | .ok _ => "ok" | .error _ => "error"))
      childText.atomically do
        set (some (match detached with | .ok _ => "-" | .error e => errorText e)))
    let after ← ownerIO pc ea.snapshot
    ownerIO pc (do
      takenAfter.atomically do set (some (takenAt after 0))
      broadcastAfter.atomically do set (some after.pinnedBroadcasts))
    -- (3) The second pending target owns the registered finalizer and the detached settlement count; its
    -- terminal duplicate is a no-op, sampled by the caller while A's only carrier is held.
    let second ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.cancelShared pending2 secondReason)
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      secondResult.atomically do
        set (some (match second with | .ok _ => "ok" | .error _ => "error"))
      secondText.atomically do
        set (some (match second with | .ok _ => "-" | .error e => errorText e)))
    let secondDetached ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.detach pending2)
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      secondChildOutcome.atomically do
        set (some (match secondDetached with | .ok _ => "ok" | .error _ => "error"))
      secondChildText.atomically do
        set (some (match secondDetached with | .ok _ => "-" | .error e => errorText e))
      detachCount.atomically do modify (fun n => n + 1)
      Event.signal secondSettled
      Event.wait duplicateProceed)
    let duplicate ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared
          (Runtime.Pinned.cancelShared pending2 (.userError "PCX1: duplicate cancellation"))
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      duplicateResult.atomically do
        set (some (match duplicate with | .ok _ => "ok" | .error _ => "error"))
      Event.signal duplicateDone
      Event.wait duplicateWaitEv)
    -- (4) The caller releases the owner body, awaits the public route return and stops the carriers; only then
    -- does this stale request run. `isStopping` is read at the request, after the stop, and no carrier is left
    -- to consume an item an incorrect enqueue would leave in the lane.
    ownerIO pc (Event.wait staleEv)
    let stopped ← ownerIO pc ea.isStopping
    let staleBefore ← ownerIO pc ea.snapshot
    let stale ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared
          (Runtime.Pinned.cancelShared pending (.userError "PCX1: stale cancellation"))
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    let staleAfter ← ownerIO pc ea.snapshot
    ownerIO pc (do
      staleResult.atomically do
        set (some (match stale with | .ok _ => "ok" | .error _ => "error"))
      staleQueueBefore.atomically do set (some (laneLen staleBefore 0))
      staleQueueAfter.atomically do set (some (laneLen staleAfter 0))
      aStopping.atomically do set (some stopped))
    pure ()
  let aTask ← startRoute ea hooksA (some 1) announceA aBody aOutcomeCell
  let bTask ← startRoute eb hooksB (some 1) announceB bBody bOutcomeCell
  Event.wait aAddrEv
  Event.wait bAddrEv
  let addrOf (cell : Std.Mutex (Option String)) : IO String := do
    match ← cell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  say s!"pcx|ready|a={← addrOf aAddrCell}|b={← addrOf bAddrCell}"
  Event.wait handlesEv
  Event.wait controlArmedEv
  waitParkedIdle ea
  -- The lane detector's positive control: fire the saved completion so the owner's only carrier is held inside
  -- a public owner callback, then read the lane around one admitted request. Because the carrier cannot take
  -- the request's item while it holds, the `1` reading is a pending-enqueue sighting, not a guess.
  match ← ownerRelease.atomically do pure (← get) with
  | some resume => resume.run (.value ())
  | none =>
      throw (.userError "PCX1: the owner handler registered no control release continuation")
  Event.wait controlHoldStarted
  let laneBefore ← ea.snapshot
  controlLaneBefore.atomically do set (some (laneLen laneBefore 0))
  Gate.fire goB
  Event.wait controlQueued
  let lanePending ← ea.snapshot
  controlLanePending.atomically do set (some (laneLen lanePending 0))
  Event.signal controlHoldRelease
  Event.signal controlProceed
  Event.wait controlDetachedEv
  waitParkedIdle ea
  let laneDrained ← ea.snapshot
  controlLaneDrained.atomically do set (some (laneLen laneDrained 0))
  -- (1) The foreign direct cancel runs while the owner is parked and lane-empty; the caller then drains any
  -- item an unfixed foreign call may have queued before the measured request.
  Event.wait foreignDone
  waitParkedIdle ea
  Event.signal foreignProceed
  Event.wait secondSettled
  waitParkedIdle ea
  -- Hold the owner's only carrier again, so the terminal duplicate's own lane sample cannot be hidden by a
  -- concurrent consume; release it only after the post-request sample to drain the duplicate.
  match ← scenarioRelease.atomically do pure (← get) with
  | some resume => resume.run (.value ())
  | none =>
      throw (.userError "PCX1: the owner handler registered no duplicate release continuation")
  Event.wait duplicateHoldStarted
  let dupBefore ← ea.snapshot
  dupQueueBefore.atomically do set (some (laneLen dupBefore 0))
  Event.signal duplicateProceed
  Event.wait duplicateDone
  let dupAfter ← ea.snapshot
  dupQueueAfter.atomically do set (some (laneLen dupAfter 0))
  Event.signal duplicateWaitEv
  Event.signal duplicateHoldRelease
  awaitRoute aTask "owner"
  aReturned.set true
  Event.signal staleEv
  awaitRoute bTask "requester"
  let separate : Bool :=
    !(Sched.Executor.OwnerToken.same (Sched.Executor.ownerToken ea) (Sched.Executor.ownerToken eb))
  let aOutcome ← aOutcomeCell.atomically do pure ((← get).getD "none")
  let bOutcome ← bOutcomeCell.atomically do pure ((← get).getD "none")
  let takenB ← takenBefore.atomically do pure (← get)
  let takenA ← takenAfter.atomically do pure (← get)
  let bcastB ← broadcastBefore.atomically do pure (← get)
  let bcastA ← broadcastAfter.atomically do pure (← get)
  let queueB ← dupQueueBefore.atomically do pure (← get)
  let queueA ← dupQueueAfter.atomically do pure (← get)
  let staleB ← staleQueueBefore.atomically do pure (← get)
  let staleA ← staleQueueAfter.atomically do pure (← get)
  let finishers ← finalizerCount.atomically do pure (← get)
  let settlements ← detachCount.atomically do pure (← get)
  let stopping ← aStopping.atomically do pure (← get)
  say (s!"pcx|scenario=PCX1|targetOwnerWorker={natText (← targetOwnerWorker.atomically do pure (← get))}" ++
    s!"|requestWorker={natText (← requestWorker.atomically do pure (← get))}" ++
    s!"|separateExecutors={if separate then "1" else "0"}" ++
    s!"|foreignCancelResult={optText (← foreignResult.atomically do pure (← get))}" ++
    s!"|foreignCancelText={optText (← foreignText.atomically do pure (← get))}" ++
    s!"|controlCancelResult={optText (← controlResult.atomically do pure (← get))}" ++
    s!"|controlChildOutcome={optText (← controlChildOutcome.atomically do pure (← get))}" ++
    s!"|controlChildErrorText={optText (← controlChildText.atomically do pure (← get))}" ++
    s!"|controlCancelReasonText={errorText controlReason}" ++
    s!"|controlLaneBefore={natText (← controlLaneBefore.atomically do pure (← get))}" ++
    s!"|controlLanePending={natText (← controlLanePending.atomically do pure (← get))}" ++
    s!"|controlLaneDrained={natText (← controlLaneDrained.atomically do pure (← get))}" ++
    s!"|firstCancelResult={optText (← firstResult.atomically do pure (← get))}" ++
    s!"|firstCancelText={optText (← firstText.atomically do pure (← get))}" ++
    s!"|childOutcome={optText (← childOutcome.atomically do pure (← get))}" ++
    s!"|childErrorText={optText (← childText.atomically do pure (← get))}" ++
    s!"|firstCancelReasonText={errorText firstReason}" ++
    s!"|firstOwnerTakenBefore={natText takenB}|firstOwnerTakenAfter={natText takenA}" ++
    s!"|firstBroadcastBefore={natText bcastB}|firstBroadcastAfter={natText bcastA}" ++
    s!"|secondCancelResult={optText (← secondResult.atomically do pure (← get))}" ++
    s!"|secondCancelText={optText (← secondText.atomically do pure (← get))}" ++
    s!"|secondChildOutcome={optText (← secondChildOutcome.atomically do pure (← get))}" ++
    s!"|secondChildErrorText={optText (← secondChildText.atomically do pure (← get))}" ++
    s!"|secondCancelReasonText={errorText secondReason}" ++
    s!"|duplicateResult={optText (← duplicateResult.atomically do pure (← get))}" ++
    s!"|duplicateQueueBefore={natText queueB}|duplicateQueueAfter={natText queueA}" ++
    s!"|finalizerCount={finishers}|detachedSettlementCount={settlements}" ++
    s!"|staleResult={optText (← staleResult.atomically do pure (← get))}" ++
    s!"|staleQueueBefore={natText staleB}|staleQueueAfter={natText staleA}" ++
    s!"|aRouteOutcome={aOutcome}|bRouteOutcome={bOutcome}" ++
    s!"|aRouteReturned={if (← aReturned.get) then "1" else "0"}" ++
    s!"|aStopping={match stopping with | some true => "1" | _ => "0"}|done=1")
  Runtime.Io.stop
  return 0

/-! ### PCX2 — exactly one target-owner waiter resumes on its executor after a foreign settlement -/

private def runPCX2 : IO UInt32 := do
  let ea ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let eb ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooksA ← Runtime.Hooks.new
  let hooksB ← Runtime.Hooks.new
  let aAddrCell ← Std.Mutex.new (none : Option String)
  let bAddrCell ← Std.Mutex.new (none : Option String)
  let aAddrEv ← Event.new
  let bAddrEv ← Event.new
  let roleCell ← Std.Mutex.new (0 : Nat)
  let targetCell ← Std.Mutex.new (none : Option (Runtime.PinnedTask Unit))
  let targetSpawnedEv ← Event.new
  let targetArmedEv ← Event.new
  let finalizerDoneEv ← Event.new
  let finalizerCount ← Std.Mutex.new (0 : Nat)
  let awaitGate ← Gate.new
  let targetOwnerTid ← Std.Mutex.new (none : Option Nat)
  let targetOwnerWorker ← Std.Mutex.new (none : Option Nat)
  let awaitContTid ← Std.Mutex.new (none : Option Nat)
  let awaitContWorker ← Std.Mutex.new (none : Option Nat)
  let recoveryResume ← Std.Mutex.new (none : Option Resume)
  let recoveryRegisteredEv ← Event.new
  let recoveredEv ← Event.new
  let handleGate ← Gate.new
  let observerGate ← Gate.new
  let cancelGate ← Gate.new
  let observerSpawnedEv ← Event.new
  let observerReadyEv ← Event.new
  let blockedEv ← Event.new
  let releaseEv ← Event.new
  let detachDoneGate ← Gate.new
  let detachDoneEv ← Event.new
  let detachCount ← Std.Mutex.new (0 : Nat)
  let barrierParked ← Std.Mutex.new (none : Option Nat)
  let barrierHeld ← Std.Mutex.new (none : Option Nat)
  let barrierLane ← Std.Mutex.new (none : Option Nat)
  let firstResult ← Std.Mutex.new (none : Option String)
  let firstText ← Std.Mutex.new (none : Option String)
  let requestWorker ← Std.Mutex.new (none : Option Nat)
  let aOutcomeCell ← Std.Mutex.new (none : Option String)
  let bOutcomeCell ← Std.Mutex.new (none : Option String)
  let announceA : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    aAddrCell.atomically do set (some (addrText addr))
    Event.signal aAddrEv
  let announceB : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    bAddrCell.atomically do set (some (addrText addr))
    Event.signal bAddrEv
  let aBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let role ← ownerIO pc (roleCell.atomically do
      let n ← get
      set (n + 1)
      return n)
    if role == 0 then
      (do
        -- The target waiter handler: one public Pinned.await on one pending child.
        let tid ← ownerIO pc tidNow
        let tids ← ownerIO pc (metricTids ea)
        ownerIO pc (setOptNat targetOwnerTid (some tid))
        ownerIO pc (setOptNat targetOwnerWorker (workerOf tids tid))
        let target ← Runtime.Pinned.spawn (Runtime.Pinned.finally
          (Runtime.Pinned.sleep (armedClock targetArmedEv) (Std.Time.Millisecond.Offset.ofNat 1000))
          (ownerIO pc (do
            finalizerCount.atomically do modify (fun n => n + 1)
            Event.signal finalizerDoneEv)))
        ownerIO pc (do
          targetCell.atomically do set (some target)
          Event.signal targetSpawnedEv)
        Gate.await awaitGate pc
        let _ ← Runtime.Pinned.handle
          (do
            let _ ← Runtime.Pinned.await target
            pure (Except.ok ()))
          (fun _ => pure (Except.error ()))
        let ctid ← ownerIO pc tidNow
        let ctids ← ownerIO pc (metricTids ea)
        ownerIO pc (do
          setOptNat awaitContTid (some ctid)
          setOptNat awaitContWorker (workerOf ctids ctid))
        pure ())
    else
      (do
        -- The separate recovery-control connection: one public awaitLeaf, fired by the caller only after the
        -- wake measurement.
        let _ ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
          recoveryResume.atomically do set (some (⟨resume⟩ : Resume))
          Event.signal recoveryRegisteredEv)
        ownerIO pc (Event.signal recoveredEv)
        pure ())
  let bBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← ownerIO pc tidNow
    let tids ← ownerIO pc (metricTids eb)
    ownerIO pc (setOptNat requestWorker (workerOf tids tid))
    Gate.await handleGate pc
    let target? ← ownerIO pc (targetCell.atomically do pure (← get))
    let target ← match target? with
      | some t => pure t
      | none => throw (.userError "PCX2: the target handle was not published")
    -- The B-side public detach observer, registered before the target owner's Pinned.await.
    let _ ← Runtime.Pinned.spawn
      (Runtime.Pinned.handle
        (do
          let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.detach target)
          pure ())
        (fun _ => ownerIO pc (do
          detachCount.atomically do modify (fun n => n + 1)
          Gate.fire detachDoneGate
          Event.signal detachDoneEv)))
    ownerIO pc (Event.signal observerSpawnedEv)
    Gate.await observerGate pc
    ownerIO pc (Event.signal observerReadyEv)
    Gate.await cancelGate pc
    let first ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.awaitShared
          (Runtime.Pinned.cancelShared target (.userError "PCX2: cross-executor cancellation"))
        pure (Except.ok ()))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      firstResult.atomically do
        set (some (match first with | .ok _ => "ok" | .error _ => "error"))
      firstText.atomically do
        set (some (match first with | .ok _ => "-" | .error e => errorText e)))
    -- Hold B's only worker inside the step, so the queued Join waiter cannot run before the caller samples.
    ownerIO pc (do
      Event.signal blockedEv
      Event.wait releaseEv)
    Gate.await detachDoneGate pc
    pure ()
  let aTask ← startRoute ea hooksA (some 2) announceA aBody aOutcomeCell
  let bTask ← startRoute eb hooksB (some 1) announceB bBody bOutcomeCell
  Event.wait aAddrEv
  Event.wait bAddrEv
  let addrOf (cell : Std.Mutex (Option String)) : IO String := do
    match ← cell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  say s!"pcx|ready|a={← addrOf aAddrCell}|b={← addrOf bAddrCell}"
  Event.wait targetSpawnedEv
  Event.wait targetArmedEv
  Event.wait recoveryRegisteredEv
  Gate.fire handleGate
  Event.wait observerSpawnedEv
  -- The requester's only carrier is parked with nothing held and its worker-0 lane empty: the detach child's
  -- item ran and suspended in the pending Join registration, and the parent is on observerGate. Only then may
  -- the parent be released and, after its own acknowledgement, the target owner's Pinned.await be released.
  let barrier ← waitRequesterIdle eb
  barrierParked.atomically do set (some barrier.parked)
  barrierHeld.atomically do set (some barrier.held)
  barrierLane.atomically do set (some (laneLen barrier 0))
  Gate.fire observerGate
  Event.wait observerReadyEv
  Gate.fire awaitGate
  waitParkedIdle ea
  Gate.fire cancelGate
  Event.wait finalizerDoneEv
  waitParkedIdle ea
  let beforeSnap ← ea.snapshot
  let beforeWake := beforeSnap.pinnedBroadcasts
  Event.signal releaseEv
  Event.wait detachDoneEv
  let afterSnap ← ea.snapshot
  let afterWake := afterSnap.pinnedBroadcasts
  -- The measurement is complete; now the public recovery connection wakes the owner so the base run drains.
  match ← recoveryResume.atomically do pure (← get) with
  | some resume => resume.run (.value ())
  | none =>
      throw (.userError "PCX2: the recovery connection registered no completion")
  Event.wait recoveredEv
  awaitRoute aTask "owner"
  awaitRoute bTask "requester"
  let separate : Bool :=
    !(Sched.Executor.OwnerToken.same (Sched.Executor.ownerToken ea) (Sched.Executor.ownerToken eb))
  let stopping ← ea.isStopping
  let aOutcome ← aOutcomeCell.atomically do pure ((← get).getD "none")
  let bOutcome ← bOutcomeCell.atomically do pure ((← get).getD "none")
  say (s!"pcx|scenario=PCX2|targetOwnerTid={natText (← targetOwnerTid.atomically do pure (← get))}" ++
    s!"|awaitContinuationTid={natText (← awaitContTid.atomically do pure (← get))}" ++
    s!"|targetOwnerWorker={natText (← targetOwnerWorker.atomically do pure (← get))}" ++
    s!"|awaitContinuationWorker={natText (← awaitContWorker.atomically do pure (← get))}" ++
    s!"|requestWorker={natText (← requestWorker.atomically do pure (← get))}" ++
    s!"|separateExecutors={if separate then "1" else "0"}" ++
    s!"|firstCancelResult={optText (← firstResult.atomically do pure (← get))}" ++
    s!"|firstCancelText={optText (← firstText.atomically do pure (← get))}" ++
    s!"|observerBarrierParked={natText (← barrierParked.atomically do pure (← get))}" ++
    s!"|observerBarrierHeld={natText (← barrierHeld.atomically do pure (← get))}" ++
    s!"|observerBarrierLane={natText (← barrierLane.atomically do pure (← get))}" ++
    s!"|beforeWake={beforeWake}|afterWake={afterWake}" ++
    s!"|finalizerCount={← finalizerCount.atomically do pure (← get)}" ++
    s!"|detachCount={← detachCount.atomically do pure (← get)}" ++
    s!"|aRouteOutcome={aOutcome}|bRouteOutcome={bOutcome}" ++
    s!"|aStopping={if stopping then "1" else "0"}|done=1")
  Runtime.Io.stop
  return 0

/-! ### PCX3 — a foreign same-number direct await is refused -/

private def runPCX3 : IO UInt32 := do
  let ea ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let eb ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooksA ← Runtime.Hooks.new
  let hooksB ← Runtime.Hooks.new
  let aAddrCell ← Std.Mutex.new (none : Option String)
  let bAddrCell ← Std.Mutex.new (none : Option String)
  let aAddrEv ← Event.new
  let bAddrEv ← Event.new
  let targetCell ← Std.Mutex.new (none : Option (Runtime.PinnedTask Nat))
  let targetPublishedEv ← Event.new
  let targetOwnerWorker ← Std.Mutex.new (none : Option Nat)
  let requestWorker ← Std.Mutex.new (none : Option Nat)
  let ownerResult ← Std.Mutex.new (none : Option String)
  let ownerValue ← Std.Mutex.new (none : Option Nat)
  let foreignResult ← Std.Mutex.new (none : Option String)
  let foreignKind ← Std.Mutex.new (none : Option String)
  let foreignText ← Std.Mutex.new (none : Option String)
  let aOutcomeCell ← Std.Mutex.new (none : Option String)
  let bOutcomeCell ← Std.Mutex.new (none : Option String)
  let announceA : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    aAddrCell.atomically do set (some (addrText addr))
    Event.signal aAddrEv
  let announceB : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    bAddrCell.atomically do set (some (addrText addr))
    Event.signal bAddrEv
  let aBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← ownerIO pc tidNow
    let tids ← ownerIO pc (metricTids ea)
    ownerIO pc (setOptNat targetOwnerWorker (workerOf tids tid))
    -- One child that returns immediately; the public detach/rejoin join settles its cell before either await
    -- runs, so the owner control and the foreign call both take the already-completed path.
    let target ← Runtime.Pinned.spawn (pure (42 : Nat))
    let _ ← Runtime.Pinned.awaitShared (Runtime.Pinned.detach target)
    let ownerAwait ← Runtime.Pinned.handle
      (do
        let v ← Runtime.Pinned.await target
        pure (Except.ok v))
      (fun e => pure (Except.error e))
    match ownerAwait with
    | .ok v =>
        ownerIO pc (do
          ownerValue.atomically do set (some v)
          ownerResult.atomically do set (some "ok"))
    | .error _ =>
        ownerIO pc (ownerResult.atomically do set (some "error"))
    ownerIO pc (do
      targetCell.atomically do set (some target)
      Event.signal targetPublishedEv)
    pure ()
  let bBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← ownerIO pc tidNow
    let tids ← ownerIO pc (metricTids eb)
    ownerIO pc (setOptNat requestWorker (workerOf tids tid))
    ownerIO pc (Event.wait targetPublishedEv)
    let target? ← ownerIO pc (targetCell.atomically do pure (← get))
    let target ← match target? with
      | some t => pure t
      | none => throw (.userError "PCX3: the target handle was not published")
    let foreign ← Runtime.Pinned.handle
      (do
        let v ← Runtime.Pinned.await target
        pure (Except.ok v))
      (fun e => pure (Except.error e))
    ownerIO pc (do
      foreignResult.atomically do
        set (some (match foreign with | .ok _ => "ok" | .error _ => "error"))
      foreignKind.atomically do
        set (some (match foreign with | .ok _ => "-" | .error e => errorKind e))
      foreignText.atomically do
        set (some (match foreign with | .ok _ => "-" | .error e => errorText e)))
    pure ()
  let aTask ← startRoute ea hooksA (some 1) announceA aBody aOutcomeCell
  let bTask ← startRoute eb hooksB (some 1) announceB bBody bOutcomeCell
  Event.wait aAddrEv
  Event.wait bAddrEv
  let addrOf (cell : Std.Mutex (Option String)) : IO String := do
    match ← cell.atomically do pure (← get) with
    | some a => pure a
    | none   => pure "127.0.0.1:0"
  say s!"pcx|ready|a={← addrOf aAddrCell}|b={← addrOf bAddrCell}"
  awaitRoute aTask "owner"
  awaitRoute bTask "requester"
  let separate : Bool :=
    !(Sched.Executor.OwnerToken.same (Sched.Executor.ownerToken ea) (Sched.Executor.ownerToken eb))
  let aOutcome ← aOutcomeCell.atomically do pure ((← get).getD "none")
  let bOutcome ← bOutcomeCell.atomically do pure ((← get).getD "none")
  say (s!"pcx|scenario=PCX3|targetOwnerWorker={natText (← targetOwnerWorker.atomically do pure (← get))}" ++
    s!"|requestWorker={natText (← requestWorker.atomically do pure (← get))}" ++
    s!"|separateExecutors={if separate then "1" else "0"}" ++
    s!"|ownerAwaitResult={optText (← ownerResult.atomically do pure (← get))}" ++
    s!"|ownerAwaitValue={natText (← ownerValue.atomically do pure (← get))}" ++
    s!"|foreignAwaitResult={optText (← foreignResult.atomically do pure (← get))}" ++
    s!"|foreignAwaitKind={optText (← foreignKind.atomically do pure (← get))}" ++
    s!"|foreignAwaitText={optText (← foreignText.atomically do pure (← get))}" ++
    s!"|aRouteOutcome={aOutcome}|bRouteOutcome={bOutcome}|done=1")
  Runtime.Io.stop
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch e =>
    say s!"pcx|error|{errorText e}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "PCX1" :: _ => runGuarded runPCX1
  | "PCX2" :: _ => runGuarded runPCX2
  | "PCX3" :: _ => runGuarded runPCX3
  | _ =>
      say "pcx|usage=PCX1|PCX2|PCX3"
      return 2
LEAN
}

build_driver() {
  prepare_link
  caller_source
  bounded_build lake env lean --stdin -c "$tmp/PinnedCrossExecutorCancel.c" \
    <"$tmp/PinnedCrossExecutorCancel.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PinnedCrossExecutorCancel.c" ] ||
    setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/pinnedCrossExecutorCancel" \
    "$tmp/PinnedCrossExecutorCancel.c" "@$tmp/link.base" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/pinnedCrossExecutorCancel" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/pinnedCrossExecutorCancel"
}

# --- one real local loopback peer holding every connection open until the server closes it --------------
# The peer connects in the order the scenario needs (`a1`, then `a2` for PCX2, then `b1`) and only reads. It
# never sends, so every observation is the server's own behaviour; the connection order is what gives the two
# A connections their target and recovery roles.
peer_source() {
  cat >"$tmp/pcx-peer.py" <<'PY'
import socket
import sys

a_port = int(sys.argv[1])
b_port = int(sys.argv[2])
a_count = int(sys.argv[3])
socks = []
try:
    for i in range(a_count):
        s = socket.create_connection(("127.0.0.1", a_port), timeout=60)
        s.settimeout(60)
        socks.append(("a%d" % (i + 1), s))
    b = socket.create_connection(("127.0.0.1", b_port), timeout=60)
    b.settimeout(60)
    socks.append(("b1", b))
    for name, s in socks:
        total = 0
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            total += len(chunk)
        print("peer|socket=%s|bytes=%d|eof=1" % (name, total))
        sys.stdout.flush()
        s.close()
finally:
    for _, s in socks:
        try:
            s.close()
        except OSError:
            pass
PY
}

start_driver() {
  local log="$1"
  : >"$log"
  timeout "$watchdog" "$driver" "$scenario" >"$log" 2>&1 &
  driver_pid=$!
}

wait_for_ready() {
  local log="$1" attempt line
  for attempt in $(seq 1 3000); do
    line="$(grep -E '^pcx\|ready\|a=127\.0\.0\.1:[0-9]+\|b=127\.0\.0\.1:[0-9]+$' "$log" 2>/dev/null | head -n 1)"
    [ -n "$line" ] && { printf '%s' "$line"; return 0; }
    if grep -q '^pcx|error|' "$log" 2>/dev/null; then return 1; fi
    if [ -n "$driver_pid" ] && ! kill -0 "$driver_pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

run_peer() {
  local a_port="$1" b_port="$2" a_count="$3" out
  out="$tmp/peer.log"
  : >"$out"
  timeout "$peer_watchdog" python3 "$tmp/pcx-peer.py" "$a_port" "$b_port" "$a_count" >"$out" 2>&1 &
  peer_pid=$!
  wait "$peer_pid"
  local rc=$?
  peer_pid=""
  [ "$rc" -eq 0 ] || setup_error "the local loopback peer did not run to completion" "$(tail -n 20 "$out")"
  local want
  want=$((a_count + 1))
  local got
  got="$(grep -c '^peer|socket=.*|eof=1$' "$out" || true)"
  [ "$got" -eq "$want" ] ||
    setup_error "the peer reported $got closed connections, not the staged $want" "$(tail -n 20 "$out")"
}

finish_driver() {
  local log="$1" rc
  wait "$driver_pid"
  rc=$?
  driver_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 30 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 30 "$log")"
}

scenario_record() {
  local log="$1" n
  n="$(grep -c "^pcx|scenario=$label|.*|done=1$" "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "$label produced $n complete records, not exactly one" "$(tail -n 30 "$log")"
  grep "^pcx|scenario=$label|.*|done=1$" "$log" | head -n 1
}

require_nats() {
  local rec="$1"
  shift
  local key
  for key in "$@"; do
    is_nat "$(field "$rec" "$key")" ||
      setup_error "$label field '$key' is not decimal" "record: $rec"
  done
}

run_scenario() {
  local log="$tmp/$label.log" ready a_addr b_addr a_port b_port
  start_driver "$log"
  ready="$(wait_for_ready "$log")"
  case "$?" in
    0) ;;
    1) setup_error "the caller exited before announcing both route addresses" "$(tail -n 30 "$log")" ;;
    *) setup_error "the caller did not announce both route addresses" "$(tail -n 30 "$log")" ;;
  esac
  a_addr="$(printf '%s' "$ready" | sed -n 's/^.*a=127\.0\.0\.1:\([0-9][0-9]*\)|b=.*$/\1/p')"
  b_addr="$(printf '%s' "$ready" | sed -n 's/^.*|b=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p')"
  is_nat "$a_addr" || setup_error "the owner route address is malformed" "$ready"
  is_nat "$b_addr" || setup_error "the requester route address is malformed" "$ready"
  if [ "$label" = "PCX2" ]; then
    run_peer "$a_addr" "$b_addr" 2
  else
    run_peer "$a_addr" "$b_addr" 1
  fi
  finish_driver "$log"
  grep -q '^pcx|error|' "$log" && setup_error "the caller reported an error" "$(grep '^pcx|error|' "$log")"
  scenario_record "$log"
}

# --- PCX1 -----------------------------------------------------------------------------------------
check_pcx1() {
  local rec="$1" fields
  fields="$(record_fields "${rec#pcx|}")"
  [ "$fields" = "scenario targetOwnerWorker requestWorker separateExecutors foreignCancelResult foreignCancelText controlCancelResult controlChildOutcome controlChildErrorText controlCancelReasonText controlLaneBefore controlLanePending controlLaneDrained firstCancelResult firstCancelText childOutcome childErrorText firstCancelReasonText firstOwnerTakenBefore firstOwnerTakenAfter firstBroadcastBefore firstBroadcastAfter secondCancelResult secondCancelText secondChildOutcome secondChildErrorText secondCancelReasonText duplicateResult duplicateQueueBefore duplicateQueueAfter finalizerCount detachedSettlementCount staleResult staleQueueBefore staleQueueAfter aRouteOutcome bRouteOutcome aRouteReturned aStopping done" ] ||
    setup_error "PCX1 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" targetOwnerWorker requestWorker separateExecutors controlLaneBefore \
    controlLanePending controlLaneDrained firstOwnerTakenBefore \
    firstOwnerTakenAfter firstBroadcastBefore firstBroadcastAfter duplicateQueueBefore \
    duplicateQueueAfter finalizerCount detachedSettlementCount staleQueueBefore staleQueueAfter \
    aRouteReturned aStopping
  # Staged prerequisites: two distinct executor instances, both steps on worker 0, both routes returned, and
  # the owner stop read at the stale request.
  [ "$(field "$rec" separateExecutors)" = "1" ] ||
    setup_error "the two routes are not separate executor instances" "record: $rec"
  [ "$(field "$rec" targetOwnerWorker)" = "0" ] && [ "$(field "$rec" requestWorker)" = "0" ] ||
    setup_error "the owner and requester steps are not both worker 0" "record: $rec"
  [ "$(field "$rec" aRouteOutcome)" = "ok" ] && [ "$(field "$rec" bRouteOutcome)" = "ok" ] ||
    setup_error "a public route returned an error outcome" "record: $rec"
  [ "$(field "$rec" aRouteReturned)" = "1" ] ||
    setup_error "the owner route had not returned when the caller printed the record" "record: $rec"
  [ "$(field "$rec" aStopping)" = "1" ] ||
    setup_error "the owner executor was not stopping at the stale request" "record: $rec"

  # The public `Snapshot.pinned` lane reading must be shown to see a queued item in this same run before it is
  # trusted for the duplicate and stale queue-absence claims: the held owner's lane reads 0, then 1 while the
  # control request is known to have returned, then 0 after the drain. `pinnedTaken` and `pinnedBroadcasts` are
  # different detectors and are not used as the affirmative control here.
  [ "$(field "$rec" controlCancelResult)" = "ok" ] ||
    setup_error "the control cross-executor cancelShared was not admitted" "record: $rec"
  [ "$(field "$rec" controlChildOutcome)" = "error" ] ||
    setup_error "the control target did not settle with an error" "record: $rec"
  [ "$(field "$rec" controlChildErrorText)" = "$(field "$rec" controlCancelReasonText)" ] ||
    setup_error "the control target's detached error is not the supplied cancellation error" \
      "controlChildErrorText=$(field "$rec" controlChildErrorText)" \
      "controlCancelReasonText=$(field "$rec" controlCancelReasonText)" "record: $rec"
  [ "$(field "$rec" controlLaneBefore)" = "0" ] ||
    setup_error "the control target's lane was not empty before the request" \
      "controlLaneBefore=$(field "$rec" controlLaneBefore)" "record: $rec"
  [ "$(field "$rec" controlLanePending)" = "1" ] ||
    setup_error "the held owner's pinned lane did not show the control request's item" \
      "controlLanePending=$(field "$rec" controlLanePending)" "record: $rec"
  [ "$(field "$rec" controlLaneDrained)" = "0" ] ||
    setup_error "the control target's lane was not drained after the request" \
      "controlLaneDrained=$(field "$rec" controlLaneDrained)" "record: $rec"

  # The scenario's own Then, first: a same-number foreign direct Pinned.cancel is refused.
  [ "$(field "$rec" foreignCancelResult)" = "error" ] ||
    assertion_failed "a same-number foreign Pinned.cancel on another executor was not refused" \
      "foreignCancelResult=$(field "$rec" foreignCancelResult)" \
      "foreignCancelText=$(field "$rec" foreignCancelText)" \
      "targetOwnerWorker=$(field "$rec" targetOwnerWorker)" \
      "requestWorker=$(field "$rec" requestWorker)" "record: $rec"
  # The permitted cross-executor request's content, in the approved order.
  [ "$(field "$rec" firstCancelResult)" = "ok" ] ||
    assertion_failed "the cross-executor cancelShared was not admitted" \
      "firstCancelText=$(field "$rec" firstCancelText)" "record: $rec"
  [ "$(field "$rec" childOutcome)" = "error" ] ||
    assertion_failed "the detached target did not settle with an error" "record: $rec"
  [ "$(field "$rec" childErrorText)" = "$(field "$rec" firstCancelReasonText)" ] ||
    assertion_failed "the detached error is not the supplied cancellation error" \
      "childErrorText=$(field "$rec" childErrorText)" \
      "firstCancelReasonText=$(field "$rec" firstCancelReasonText)" "record: $rec"
  local taken_delta broadcast_delta
  taken_delta=$(( $(field "$rec" firstOwnerTakenAfter) - $(field "$rec" firstOwnerTakenBefore) ))
  [ "$taken_delta" -eq 1 ] ||
    assertion_failed "the request did not serve exactly one item from the target owner's pinned lane" \
      "firstOwnerTakenBefore=$(field "$rec" firstOwnerTakenBefore)" \
      "firstOwnerTakenAfter=$(field "$rec" firstOwnerTakenAfter)" "record: $rec"
  broadcast_delta=$(( $(field "$rec" firstBroadcastAfter) - $(field "$rec" firstBroadcastBefore) ))
  [ "$broadcast_delta" -eq 1 ] ||
    assertion_failed "the foreign request did not broadcast exactly once" \
      "firstBroadcastBefore=$(field "$rec" firstBroadcastBefore)" \
      "firstBroadcastAfter=$(field "$rec" firstBroadcastAfter)" "record: $rec"
  # The second pending target: its own request, detached error and counts, and its terminal duplicate.
  [ "$(field "$rec" secondCancelResult)" = "ok" ] ||
    assertion_failed "the second cross-executor cancelShared was not admitted" \
      "secondCancelText=$(field "$rec" secondCancelText)" "record: $rec"
  [ "$(field "$rec" secondChildOutcome)" = "error" ] ||
    assertion_failed "the second detached target did not settle with an error" "record: $rec"
  [ "$(field "$rec" secondChildErrorText)" = "$(field "$rec" secondCancelReasonText)" ] ||
    assertion_failed "the second detached error is not the supplied cancellation error" \
      "secondChildErrorText=$(field "$rec" secondChildErrorText)" \
      "secondCancelReasonText=$(field "$rec" secondCancelReasonText)" "record: $rec"
  [ "$(field "$rec" duplicateResult)" = "ok" ] ||
    assertion_failed "the terminal duplicate was not the idempotent .ok" "record: $rec"
  [ "$(field "$rec" duplicateQueueBefore)" = "0" ] ||
    assertion_failed "the terminal duplicate ran with target work already queued" \
      "duplicateQueueBefore=$(field "$rec" duplicateQueueBefore)" "record: $rec"
  [ "$(field "$rec" duplicateQueueAfter)" = "0" ] ||
    assertion_failed "the terminal duplicate enqueued target work" \
      "duplicateQueueAfter=$(field "$rec" duplicateQueueAfter)" "record: $rec"
  [ "$(field "$rec" finalizerCount)" = "1" ] ||
    assertion_failed "the registered finalizer did not run exactly once" "record: $rec"
  [ "$(field "$rec" detachedSettlementCount)" = "1" ] ||
    assertion_failed "the requester did not observe exactly one detached settlement" "record: $rec"
  [ "$(field "$rec" staleResult)" = "error" ] ||
    assertion_failed "the stale-handle request after route return and stop was not refused" "record: $rec"
  [ "$(field "$rec" staleQueueBefore)" = "0" ] ||
    assertion_failed "the stale-handle request ran with target work already queued" \
      "staleQueueBefore=$(field "$rec" staleQueueBefore)" "record: $rec"
  [ "$(field "$rec" staleQueueAfter)" = "0" ] ||
    assertion_failed "the stale-handle request enqueued target work" \
      "staleQueueAfter=$(field "$rec" staleQueueAfter)" "record: $rec"
  printf 'PCX1 Then holds — foreignCancelResult=error|controlLane=0/1/0|firstOwnerTakenDelta=%s|broadcastDelta=%s|secondCancelResult=ok|finalizerCount=1|detachedSettlementCount=1|duplicateResult=ok|staleResult=error\n' \
    "$taken_delta" "$broadcast_delta"
}

# --- PCX2 -----------------------------------------------------------------------------------------
check_pcx2() {
  local rec="$1" fields
  fields="$(record_fields "${rec#pcx|}")"
  [ "$fields" = "scenario targetOwnerTid awaitContinuationTid targetOwnerWorker awaitContinuationWorker requestWorker separateExecutors firstCancelResult firstCancelText observerBarrierParked observerBarrierHeld observerBarrierLane beforeWake afterWake finalizerCount detachCount aRouteOutcome bRouteOutcome aStopping done" ] ||
    setup_error "PCX2 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" targetOwnerTid awaitContinuationTid targetOwnerWorker awaitContinuationWorker \
    requestWorker separateExecutors observerBarrierParked observerBarrierHeld observerBarrierLane \
    beforeWake afterWake finalizerCount detachCount aStopping
  [ "$(field "$rec" separateExecutors)" = "1" ] ||
    setup_error "the two routes are not separate executor instances" "record: $rec"
  # The requester barrier's public snapshot: a parked carrier, nothing held, worker 0's lane empty.
  [ "$(field "$rec" observerBarrierParked)" = "1" ] ||
    setup_error "the requester barrier did not observe a parked carrier" "record: $rec"
  [ "$(field "$rec" observerBarrierHeld)" = "0" ] ||
    setup_error "the requester barrier observed held work" "record: $rec"
  [ "$(field "$rec" observerBarrierLane)" = "0" ] ||
    setup_error "the requester barrier observed a non-empty worker-0 lane" "record: $rec"
  [ "$(field "$rec" targetOwnerWorker)" = "0" ] && [ "$(field "$rec" awaitContinuationWorker)" = "0" ] ||
    setup_error "the target owner and the continuation are not both worker 0" "record: $rec"
  [ "$(field "$rec" requestWorker)" = "0" ] ||
    setup_error "the requester step is not worker 0" "record: $rec"
  [ "$(field "$rec" firstCancelResult)" = "ok" ] ||
    setup_error "the cross-executor cancelShared was not admitted" \
      "firstCancelText=$(field "$rec" firstCancelText)" "record: $rec"
  [ "$(field "$rec" finalizerCount)" = "1" ] ||
    setup_error "the target finalizer did not run exactly once" "record: $rec"
  [ "$(field "$rec" detachCount)" = "1" ] ||
    setup_error "the B-side detach observer did not observe one settlement" "record: $rec"
  [ "$(field "$rec" aRouteOutcome)" = "ok" ] && [ "$(field "$rec" bRouteOutcome)" = "ok" ] ||
    setup_error "a public route returned an error outcome" "record: $rec"
  [ "$(field "$rec" aStopping)" = "1" ] || setup_error "the owner executor was not stopping" "record: $rec"
  # The deferred owner waiter's continuation ran on the target owner's own carrier thread. Asserted before the
  # wake count so the expected red is the counter assertion, not a placement failure.
  [ "$(field "$rec" targetOwnerTid)" = "$(field "$rec" awaitContinuationTid)" ] ||
    assertion_failed "the owner waiter's continuation did not run on the target owner's thread" \
      "targetOwnerTid=$(field "$rec" targetOwnerTid)" \
      "awaitContinuationTid=$(field "$rec" awaitContinuationTid)" "record: $rec"
  local wake_delta
  wake_delta=$(( $(field "$rec" afterWake) - $(field "$rec" beforeWake) ))
  [ "$wake_delta" -eq 1 ] ||
    assertion_failed "the deferred owner waiter's delivery did not broadcast exactly once" \
      "beforeWake=$(field "$rec" beforeWake)" "afterWake=$(field "$rec" afterWake)" "record: $rec"
  printf 'PCX2 Then holds — targetOwnerTid=%s|awaitContinuationTid=%s|wakeDelta=%s\n' \
    "$(field "$rec" targetOwnerTid)" "$(field "$rec" awaitContinuationTid)" "$wake_delta"
}

# --- PCX3 -----------------------------------------------------------------------------------------
check_pcx3() {
  local rec="$1" fields
  fields="$(record_fields "${rec#pcx|}")"
  [ "$fields" = "scenario targetOwnerWorker requestWorker separateExecutors ownerAwaitResult ownerAwaitValue foreignAwaitResult foreignAwaitKind foreignAwaitText aRouteOutcome bRouteOutcome done" ] ||
    setup_error "PCX3 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" targetOwnerWorker requestWorker separateExecutors
  # Staged prerequisites: distinct executor instances with both steps on worker 0, both routes returned, and the
  # owner's own same-executor await returning the completed child's value.
  [ "$(field "$rec" separateExecutors)" = "1" ] ||
    setup_error "the two routes are not separate executor instances" "record: $rec"
  [ "$(field "$rec" targetOwnerWorker)" = "0" ] && [ "$(field "$rec" requestWorker)" = "0" ] ||
    setup_error "the owner and requester steps are not both worker 0" "record: $rec"
  [ "$(field "$rec" aRouteOutcome)" = "ok" ] && [ "$(field "$rec" bRouteOutcome)" = "ok" ] ||
    setup_error "a public route returned an error outcome" "record: $rec"
  [ "$(field "$rec" ownerAwaitResult)" = "ok" ] ||
    setup_error "the owner's same-executor Pinned.await was not admitted" \
      "ownerAwaitResult=$(field "$rec" ownerAwaitResult)" "record: $rec"
  [ "$(field "$rec" ownerAwaitValue)" = "42" ] ||
    setup_error "the owner's Pinned.await did not return the completed child's value" \
      "ownerAwaitValue=$(field "$rec" ownerAwaitValue)" "record: $rec"

  # The scenario's own Then, first: a same-number foreign direct Pinned.await is refused.
  [ "$(field "$rec" foreignAwaitResult)" = "error" ] ||
    assertion_failed "a same-number foreign Pinned.await on another executor was not refused" \
      "foreignAwaitResult=$(field "$rec" foreignAwaitResult)" \
      "targetOwnerWorker=$(field "$rec" targetOwnerWorker)" \
      "requestWorker=$(field "$rec" requestWorker)" "record: $rec"
  [ "$(field "$rec" foreignAwaitKind)" = "userError" ] ||
    assertion_failed "the foreign Pinned.await refusal is not the defined user error" \
      "foreignAwaitKind=$(field "$rec" foreignAwaitKind)" \
      "foreignAwaitText=$(field "$rec" foreignAwaitText)" "record: $rec"
  [ "$(field "$rec" foreignAwaitText)" = "Pinned.await: the step is firing on worker 0, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)" ] ||
    assertion_failed "the foreign Pinned.await refusal text is not the defined one" \
      "foreignAwaitText=$(field "$rec" foreignAwaitText)" "record: $rec"
  printf 'PCX3 Then holds — ownerAwaitResult=ok|ownerAwaitValue=42|foreignAwaitResult=error|foreignAwaitKind=userError\n'
}

build_driver
peer_source
rec="$(run_scenario)"
case "$label" in
  PCX1) check_pcx1 "$rec" ;;
  PCX2) check_pcx2 "$rec" ;;
  PCX3) check_pcx3 "$rec" ;;
esac

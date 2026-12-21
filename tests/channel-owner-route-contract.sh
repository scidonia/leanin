#!/usr/bin/env bash
#
# The public Channel waker's recorded-owner route. See tests/channel-owner-route-contract.md.
#
# Three scenarios on two runtime carriers and one off-carrier caller. A temporary Lean caller drives the
# public `Task.Sync.Channel` operations, records the observed thread ids and ordered observations, and the
# shell asserts the relations. Nothing here reads the channel's representation, a waiter, or the context's
# route fields: every action is a public operation and every observation is a thread id, a result value, or
# an order the caller's own gates establish.
#
#   CO1  each step-driven wake (send, recv, trySend, tryRecv) retries its owner's waiter on the owner
#   CO2  close wakes a blocked sender and a blocked receiver on their owner, and a waiter registered
#        without an owner still retries through the shared inject
#   CO3  a cancellation between the wake's enqueue and the retry's dequeue leaves the body unrun and the
#        value readable, and the same retry counter moves for a live receiver
#
# Usage, from the repository root:
#   nix develop -c bash tests/channel-owner-route-contract.sh CO1
#
# Exit 2 is a setup failure: the target did not build, the caller did not compile or link, the caller
# exited nonzero, no record was produced, a record was repeated or malformed, a gate or fence the
# scenario needs did not arrive, or the watchdog expired. Exit 1 is a scenario's own Then failing. Exit 0 is
# every assertion of the selected scenario holding.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'co: setup failure: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'co: setup failure: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly label="$scenario"
readonly watchdog="${LEANIN_CHANNEL_OWNER_ROUTE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_CHANNEL_OWNER_ROUTE_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  CO1 | CO2 | CO3) ;;
  *)
    printf 'usage: %s CO1|CO2|CO3\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'channel-owner-route-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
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
[[ -f LeanIn/Task/Sync.lean ]] || setup_error "LeanIn/Task/Sync.lean is absent"
# A path-only or no-package manifest needs only a built `.lake`; `.lake/packages` exists only when
# Lake resolves non-path dependencies.
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if all(p.get("type") == "path" for p in d.get("packages", [])) else 1)' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build tcpClient' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; run 'nix develop -c lake build tcpClient' in this checkout first" \
      "resolved non-path dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response.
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

caller_source() {
  cat >"$tmp/ChannelOwnerRoute.lean" <<'LEAN'
import LeanIn

open LeanIn

/-!
# The public Channel boundary, driven on two runtime carriers

Every action below is a public `Task.Sync.Channel` operation, a public `Runtime` or `Sched.Executor` entry,
or a public `Task` item. The caller never names a waiter, the channel's representation, a context's route
field, or `Ctx.at`; a Channel operation is stepped with `Runtime.fired`, which is the public fire entry for an
`ofIndexed` root, and the ordering the scenarios rely on is carried by one-shot mutex/condition-variable
gates and by items the caller queues itself.
-/

namespace ChannelOwnerRouteContract

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256
private abbrev Atomic := LeanIn.Task.Async
private abbrev Item := LeanIn.Task.Item
private abbrev Ctx := LeanIn.Task.Ctx
private abbrev Cancel := LeanIn.Task.Cancel
private abbrev Channel := LeanIn.Task.Sync.Channel String
private abbrev SendRes := LeanIn.Task.Sync.SendResult
private abbrev RecvRes := LeanIn.Task.Sync.RecvResult String

/-- A one-shot event: a flag under a lock and a condition variable to park on. `signal` sets the flag and
wakes every waiter under the same lock the waiter re-checks it under, so no signal is lost. -/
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

private def tidText (t : UInt64) : String := toString t.toNat

private def threadText : IO String := do return tidText (← IO.getTID)

/-- The order of one scenario's recorded observations: a fresh number per recorded event. -/
private structure Seq where
  n : Std.Mutex Nat

private def Seq.new : IO Seq := do return { n := ← Std.Mutex.new 0 }

private def Seq.next (s : Seq) : IO Nat :=
  s.n.atomically do
    let v ← get
    set (v + 1)
    return v

/-- The observed fields of one scenario, keyed by field name. Each key is written by the thread that
observed it, and the caller prints the scenario's rows only once every field it needs is present. -/
private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new : IO Rec := do
  return { m := ← Std.Mutex.new ([] : List (String × String)) }

private def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

/-- A countdown of expected completions, with the event that fires when the last one lands. -/
private structure Countdown where
  left : Std.Mutex Nat
  done : Event

private def Countdown.new (n : Nat) : IO Countdown := do
  return { left := ← Std.Mutex.new n, done := ← Event.new }

private def Countdown.one (c : Countdown) : IO Unit := do
  let last ← c.left.atomically do
    let v ← get
    set (v - 1)
    return v == 1
  if last then Event.signal c.done

private def sendText : SendRes → String
  | .sent   => "sent"
  | .full   => "full"
  | .closed => "closed"

private def recvText : RecvRes → String
  | .value v => "value:" ++ v
  | .empty   => "empty"
  | .closed  => "closed"

/-- The carriers' loop observations in worker order, waited for within a bound. Each row names its worker index
and the thread that adopted that worker's loop, so the worker→thread mapping never depends on the order the
carrier threads started. -/
private partial def recordedOwners (carriers : LeanIn.Runtime.Carriers 256) (fuel : Nat) :
    IO (List LeanIn.Runtime.CarrierLoopObservation) := do
  let rows ← carriers.loopObservations
  if rows.length >= 2 && rows.all (fun row => row.ownerTid.isSome) then return rows
  if fuel == 0 then
    throw (IO.userError "the carriers did not record their owner thread ids within the bound")
  IO.sleep 2
  recordedOwners carriers (fuel - 1)

/-- The four actors of a scenario: the metered-off executor, its two carriers, and the two carrier owner
thread ids keyed by the observations' worker index. The caller prints them once, before any scenario action. -/
private def startActors : IO (Ex × LeanIn.Runtime.Carriers 256 × String × String) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let rows ← recordedOwners carriers 6000
  let w0 ← match (rows.find? (fun row => row.workerIndex == 0)).bind (fun row => row.ownerTid) with
    | some t => pure (toString t)
    | none   => throw (IO.userError "the carriers recorded no worker-0 owner thread id")
  let w1 ← match (rows.find? (fun row => row.workerIndex == 1)).bind (fun row => row.ownerTid) with
    | some t => pure (toString t)
    | none   => throw (IO.userError "the carriers recorded no worker-1 owner thread id")
  if w0 == w1 then
    throw (IO.userError "the two carriers recorded one thread id")
  let callerTid ← threadText
  say s!"actors|worker0Tid={w0}|worker1Tid={w1}|callerTid={callerTid}"
  return (e, carriers, w0, w1)

/-- An `ofIndexed` root whose action fires the computation at the worker the item is taken for. -/
private def actorItem {α : Type} (cancel : Cancel) (e : Ex) (a : Atomic α)
    (done : α → Ctx → IO Unit) : Item :=
  LeanIn.Task.Item.ofIndexed (some cancel) (fun i => LeanIn.Runtime.fired cancel e a done i)

/-- Run an `IO` action as a step of a computation. -/
private def lift {α : Type} (act : IO α) : Atomic α := LeanIn.Task.Async.ofIO act

/-- The current step's own route, read where the step runs. -/
private def localPush : Atomic (Item → BaseIO Unit) := LeanIn.Task.Async.push

/-- A step whose action ignores the firing worker's index. -/
private def actionItem (act : IO Unit) : Item := LeanIn.Task.Item.ofAction act

/-- A fresh cancellation token. -/
private def freshCancel : IO Cancel := LeanIn.Task.Cancel.new

/-- A step that runs on the worker that takes it, records its own thread, and then runs `a`. -/
private def observed {α : Type} (r : Rec) (key : String) (a : Atomic α) : Atomic α := do
  let t ← lift threadText
  let _ ← lift (r.put key t)
  a

/-- A parked operation's completion: the thread that ran the retry, the value it produced, and one unit of
the scenario's countdown. -/
private def retryDone {α : Type} (r : Rec) (op : String) (waits : Countdown)
    (render : α → String) : α → Ctx → IO Unit :=
  fun v _ => do
    r.put (op ++ ".retryTid") (← threadText)
    r.put (op ++ ".waitResult") (render v)
    Countdown.one waits

/-- `close`'s completion: the thread that ran the retry, the result it produced, and one unit of the
countdown. -/
private def closeDone {α : Type} (r : Rec) (op : String) (retries : Countdown)
    (render : α → String) : α → Ctx → IO Unit :=
  fun v _ => do
    r.put (op ++ ".retryTid") (← threadText)
    r.put (op ++ ".result") (render v)
    Countdown.one retries

-- CO1 — each step-driven Channel wake retries on its owner ------------------------------------------------

private def runCo1 : IO UInt32 := do
  let (e, carriers, _w0, _w1) ← startActors
  let r ← Rec.new
  let pushShared := LeanIn.Runtime.sharedPush e
  -- Channel A is empty and Channel C is empty: their parked receiver waits for a value. Channel B holds
  -- `seed-recv` and Channel D holds `seed-tryRecv` at capacity one, so their parked sender waits for room.
  let chA ← LeanIn.Task.Sync.Channel.new String 1
  let chB ← LeanIn.Task.Sync.Channel.new String 1
  let chC ← LeanIn.Task.Sync.Channel.new String 1
  let chD ← LeanIn.Task.Sync.Channel.new String 1
  let seedB ← LeanIn.Task.Sync.Channel.trySend chB "seed-recv" pushShared
  unless seedB == LeanIn.Task.Sync.SendResult.sent do
    throw (IO.userError "the recv channel did not accept its seed value")
  let seedD ← LeanIn.Task.Sync.Channel.trySend chD "seed-tryRecv" pushShared
  unless seedD == LeanIn.Task.Sync.SendResult.sent do
    throw (IO.userError "the tryRecv channel did not accept its seed value")

  let waits ← Countdown.new 4
  let ownerGate ← Event.new
  let ownerRelease ← Event.new
  let wakeStepDone ← Event.new
  let fenceRan ← Event.new
  let regCancel ← freshCancel

  -- Worker 0 takes each registration from its own lane and parks on the operation; each records the
  -- thread it registered on.
  e.pushPinnedRaw 0 (actorItem regCancel e
    (observed r "send.ownerTid" (LeanIn.Task.Sync.Channel.recv chA))
    (retryDone r "send" waits recvText))
  e.pushPinnedRaw 0 (actorItem regCancel e
    (observed r "recv.ownerTid" (LeanIn.Task.Sync.Channel.send chB "blocked-send"))
    (retryDone r "recv" waits sendText))
  e.pushPinnedRaw 0 (actorItem regCancel e
    (observed r "trySend.ownerTid" (LeanIn.Task.Sync.Channel.recv chC))
    (retryDone r "trySend" waits recvText))
  e.pushPinnedRaw 0 (actorItem regCancel e
    (observed r "tryRecv.ownerTid" (LeanIn.Task.Sync.Channel.send chD "blocked-send"))
    (retryDone r "tryRecv" waits sendText))
  -- The gate is queued behind the registrations, so every one of them has parked when it signals, and the
  -- carrier holds it until the caller releases it.
  e.pushPinnedRaw 0 (actionItem (do
    Event.signal ownerGate
    Event.wait ownerRelease))
  Event.wait ownerGate

  -- Worker 1 performs the four waking operations in order, and its completion reports the step. The caller
  -- then queues one fence on the runtime's shared route, where a wake the runtime delivers with the local
  -- verb has already spilled, so the fence is taken after every retry the wake queued on that route.
  let wakeAsync : Atomic Unit := do
    let t ← lift threadText
    let _ ← lift (r.put "wakerTid" t)
    let sentRes ← LeanIn.Task.Sync.Channel.send chA "by-send"
    let _ ← lift (r.put "send.wakeResult" (sendText sentRes))
    let got ← LeanIn.Task.Sync.Channel.recv chB
    let _ ← lift (r.put "recv.wakeResult" (recvText got))
    let push ← localPush
    let tried ← lift (LeanIn.Task.Sync.Channel.trySend chC "by-trySend" push)
    let _ ← lift (r.put "trySend.wakeResult" (sendText tried))
    let taken ← lift (LeanIn.Task.Sync.Channel.tryRecv chD push)
    let _ ← lift (r.put "tryRecv.wakeResult" (recvText taken))
    pure ()
  let wakeDone : Unit → Ctx → IO Unit := fun _ _ => Event.signal wakeStepDone
  let wakeCancel ← freshCancel
  e.pushPinnedRaw 1 (actorItem wakeCancel e wakeAsync wakeDone)

  Event.wait wakeStepDone
  pushShared (actionItem (Event.signal fenceRan))
  Event.wait fenceRan
  Event.signal ownerRelease
  Event.wait waits.done

  let wakerTid ← r.finding "wakerTid"
  for op in ["send", "recv", "trySend", "tryRecv"] do
    let ownerTid ← r.finding (op ++ ".ownerTid")
    let retryTid ← r.finding (op ++ ".retryTid")
    let waitResult ← r.finding (op ++ ".waitResult")
    let wakeResult ← r.finding (op ++ ".wakeResult")
    say (s!"co1|operation={op}|ownerTid={ownerTid}|wakerTid={wakerTid}" ++
      s!"|retryTid={retryTid}|waitResult={waitResult}|wakeResult={wakeResult}")

  carriers.stop
  carriers.join
  return 0

-- CO2 — close targets both waiter kinds; a waiter without an owner keeps the shared inject -----------------

private def runCo2 : IO UInt32 := do
  let (e, carriers, _w0, _w1) ← startActors
  let r ← Rec.new
  let pushShared := LeanIn.Runtime.sharedPush e
  let chBlockedSend ← LeanIn.Task.Sync.Channel.new String 1
  let chBlockedRecv ← LeanIn.Task.Sync.Channel.new String 1
  let chUnbound ← LeanIn.Task.Sync.Channel.new String 1
  let seeded ← LeanIn.Task.Sync.Channel.trySend chBlockedSend "held-send" pushShared
  unless seeded == LeanIn.Task.Sync.SendResult.sent do
    throw (IO.userError "the blocked-sender channel did not accept its seed value")

  let ownerGate ← Event.new
  let ownerRelease ← Event.new
  let unboundRan ← Event.new
  let unboundFence ← Event.new
  let closerRan ← Event.new
  let closeFence ← Event.new
  let retries ← Countdown.new 2
  let regCancel ← freshCancel

  e.pushPinnedRaw 0 (actorItem regCancel e
    (observed r "close-send.ownerTid" (LeanIn.Task.Sync.Channel.send chBlockedSend "blocked-send"))
    (closeDone r "close-send" retries sendText))
  e.pushPinnedRaw 0 (actorItem regCancel e
    (observed r "close-recv.ownerTid" (LeanIn.Task.Sync.Channel.recv chBlockedRecv))
    (closeDone r "close-recv" retries recvText))
  e.pushPinnedRaw 0 (actionItem (do
    Event.signal ownerGate
    Event.wait ownerRelease))
  Event.wait ownerGate

  -- The caller registers a receiver on a channel with no owner: `Ctx.unbound` has no target, so the
  -- operation keeps its shared route and the retry must arrive through the inject on the only carrier that
  -- is not held.
  let unboundCancel ← freshCancel
  let unboundCtx := LeanIn.Task.Ctx.unbound unboundCancel pushShared
  let unboundDone : RecvRes → Ctx → IO Unit := fun v _ => do
    r.put "unbound-close.retryTid" (← threadText)
    r.put "unbound-close.result" (recvText v)
    Event.signal unboundRan
  (LeanIn.Task.Sync.Channel.recv chUnbound).step unboundDone unboundCtx

  r.put "unbound-close.closeTid" (← threadText)
  LeanIn.Task.Sync.Channel.close chUnbound
  pushShared (actionItem (Event.signal unboundFence))
  Event.wait unboundRan
  Event.wait unboundFence

  -- A worker-1 runtime step closes both waiter channels. Its own completion marker is signalled inside the
  -- step, after both closes, so the caller's fence below is queued behind every wake the step issued.
  let closeAsync : Atomic Unit := do
    let t ← lift threadText
    let _ ← lift (r.put "closerTid" t)
    let _ ← lift (LeanIn.Task.Sync.Channel.close chBlockedSend)
    let _ ← lift (LeanIn.Task.Sync.Channel.close chBlockedRecv)
    let _ ← lift (Event.signal closerRan)
    pure ()
  let closeCancel ← freshCancel
  e.pushPinnedRaw 1 (actorItem closeCancel e closeAsync (fun _ _ => pure ()))
  Event.wait closerRan
  pushShared (actionItem (Event.signal closeFence))
  Event.wait closeFence
  Event.signal ownerRelease
  Event.wait retries.done

  let closerTid ← r.finding "closerTid"
  for op in ["close-send", "close-recv"] do
    let ownerTid ← r.finding (op ++ ".ownerTid")
    let retryTid ← r.finding (op ++ ".retryTid")
    let result ← r.finding (op ++ ".result")
    say (s!"co2|operation={op}|ownerTid={ownerTid}|closerTid={closerTid}" ++
      s!"|retryTid={retryTid}|result={result}")
  let closeTid ← r.finding "unbound-close.closeTid"
  let retryTid ← r.finding "unbound-close.retryTid"
  let result ← r.finding "unbound-close.result"
  say s!"co2|operation=unbound-close|closeTid={closeTid}|retryTid={retryTid}|result={result}"

  carriers.stop
  carriers.join
  return 0

-- CO3 — cancellation leaves its marker readable; a live receiver proves the same detector -------------------

private def runCo3 : IO UInt32 := do
  let (e, carriers, _w0, _w1) ← startActors
  let r ← Rec.new
  let seq ← Seq.new
  let pushShared := LeanIn.Runtime.sharedPush e
  let chCancel ← LeanIn.Task.Sync.Channel.new String 1
  let chLive ← LeanIn.Task.Sync.Channel.new String 1
  let retryBodies ← Std.Mutex.new (0 : Nat)
  let countBody : IO Unit := retryBodies.atomically do set ((← get) + 1)
  let readBodies : IO String := do
    return toString (← retryBodies.atomically do return (← get))

  -- Phase one: a receiver registers under its own token, then the owner is held.
  let ownerGate ← Event.new
  let ownerRelease ← Event.new
  let wakeQueued ← Event.new
  let wakerGate ← Event.new
  let localFence ← Event.new
  let ownerFence ← Event.new
  let cancelCancel ← freshCancel
  let cancelDone : RecvRes → Ctx → IO Unit := fun v _ => do
    countBody
    r.put "cancel.recvResult" (recvText v)
  e.pushPinnedRaw 0 (actorItem cancelCancel e
    (observed r "cancel.ownerTid" (LeanIn.Task.Sync.Channel.recv chCancel))
    cancelDone)
  e.pushPinnedRaw 0 (actionItem (do
    Event.signal ownerGate
    Event.wait ownerRelease))
  Event.wait ownerGate

  -- Worker 1's send returns only after it has queued the receiver's wake. It records the enqueue order,
  -- tells the caller, and then holds its own carrier at a gate, so neither a route-local retry nor an
  -- owner-lane retry can dequeue before the caller has set the token. After the gate it queues one fence on
  -- the runtime's shared route — where a wake delivered with the local verb has already spilled — and then
  -- one on worker 0's pinned lane, so each route's fence follows the retry that route would carry.
  let localFenceItem := actionItem (do
    r.put "cancel.localFenceSeq" (toString (← seq.next))
    Event.signal localFence)
  let ownerFenceItem := actionItem (do
    r.put "cancel.ownerFenceSeq" (toString (← seq.next))
    Event.signal ownerFence)
  let wakeAsync : Atomic Unit := do
    let t ← lift threadText
    let _ ← lift (r.put "cancel.wakeTid" t)
    let push ← localPush
    let sentRes ← lift (LeanIn.Task.Sync.Channel.trySend chCancel "cancel-marker" push)
    let _ ← lift (r.put "cancel.trySendResult" (sendText sentRes))
    let enqueueSeq ← lift seq.next
    let _ ← lift (r.put "cancel.enqueueSeq" (toString enqueueSeq))
    let _ ← lift (Event.signal wakeQueued)
    let _ ← lift (Event.wait wakerGate)
    let _ ← lift (pushShared localFenceItem)
    let _ ← lift (e.pushPinnedRaw 0 ownerFenceItem)
    pure ()
  let wakeCancel ← freshCancel
  e.pushPinnedRaw 1 (actorItem wakeCancel e wakeAsync (fun _ _ => pure ()))

  Event.wait wakeQueued
  cancelCancel.set
  r.put "cancel.cancelSeq" (toString (← seq.next))
  r.put "cancel.cancelTid" (← threadText)
  r.put "cancel.wakerReleaseSeq" (toString (← seq.next))
  Event.signal wakerGate

  Event.wait localFence
  r.put "cancel.ownerGateReleaseSeq" (toString (← seq.next))
  Event.signal ownerRelease
  Event.wait ownerFence
  r.put "cancel.retryBodyCount" (← readBodies)
  -- The value the cancelled receiver never took must still be readable through a separate public operation.
  let marker ← LeanIn.Task.Sync.Channel.tryRecv chCancel pushShared
  r.put "cancel.markerRead" (recvText marker)

  -- Phase two: a separate live receiver, on the same retry-body detector, registers and is held; the same
  -- pair of fences brackets its retry.
  let liveGate ← Event.new
  let liveRelease ← Event.new
  let liveLocalFence ← Event.new
  let liveOwnerFence ← Event.new
  let liveCancel ← freshCancel
  let liveDone : RecvRes → Ctx → IO Unit := fun v _ => do
    r.put "live.retryTid" (← threadText)
    r.put "live.recvResult" (recvText v)
    countBody
  e.pushPinnedRaw 0 (actorItem liveCancel e
    (observed r "live.ownerTid" (LeanIn.Task.Sync.Channel.recv chLive))
    liveDone)
  e.pushPinnedRaw 0 (actionItem (do
    Event.signal liveGate
    Event.wait liveRelease))
  Event.wait liveGate

  let liveLocalFenceItem := actionItem (Event.signal liveLocalFence)
  let liveOwnerFenceItem := actionItem (Event.signal liveOwnerFence)
  let liveAsync : Atomic Unit := do
    let t ← lift threadText
    let _ ← lift (r.put "live.wakerTid" t)
    let push ← localPush
    let sentRes ← lift (LeanIn.Task.Sync.Channel.trySend chLive "live-marker" push)
    let _ ← lift (r.put "live.trySendResult" (sendText sentRes))
    let _ ← lift (pushShared liveLocalFenceItem)
    let _ ← lift (e.pushPinnedRaw 0 liveOwnerFenceItem)
    pure ()
  let liveWakeCancel ← freshCancel
  e.pushPinnedRaw 1 (actorItem liveWakeCancel e liveAsync (fun _ _ => pure ()))
  Event.wait liveLocalFence
  Event.signal liveRelease
  Event.wait liveOwnerFence
  r.put "live.retryBodyCount" (← readBodies)

  let ownerTid ← r.finding "cancel.ownerTid"
  let cancelTid ← r.finding "cancel.cancelTid"
  let wakeTid ← r.finding "cancel.wakeTid"
  let enqueueSeq ← r.finding "cancel.enqueueSeq"
  let cancelSeq ← r.finding "cancel.cancelSeq"
  let wakerReleaseSeq ← r.finding "cancel.wakerReleaseSeq"
  let localFenceSeq ← r.finding "cancel.localFenceSeq"
  let ownerGateReleaseSeq ← r.finding "cancel.ownerGateReleaseSeq"
  let ownerFenceSeq ← r.finding "cancel.ownerFenceSeq"
  let cancelBodies ← r.finding "cancel.retryBodyCount"
  let trySendResult ← r.finding "cancel.trySendResult"
  let markerRead ← r.finding "cancel.markerRead"
  say (s!"co3|phase=cancel|ownerTid={ownerTid}|cancelTid={cancelTid}|wakeTid={wakeTid}" ++
    s!"|enqueueSeq={enqueueSeq}|cancelSeq={cancelSeq}|wakerReleaseSeq={wakerReleaseSeq}" ++
    s!"|localFenceSeq={localFenceSeq}|ownerGateReleaseSeq={ownerGateReleaseSeq}" ++
    s!"|ownerFenceSeq={ownerFenceSeq}|retryBodyCount={cancelBodies}" ++
    s!"|trySendResult={trySendResult}|markerRead={markerRead}")

  let liveOwner ← r.finding "live.ownerTid"
  let liveWaker ← r.finding "live.wakerTid"
  let liveRetry ← r.finding "live.retryTid"
  let liveBodies ← r.finding "live.retryBodyCount"
  let liveSend ← r.finding "live.trySendResult"
  let liveRecv ← r.finding "live.recvResult"
  say (s!"co3|phase=live|ownerTid={liveOwner}|wakerTid={liveWaker}|retryTid={liveRetry}" ++
    s!"|retryBodyCount={liveBodies}|trySendResult={liveSend}|recvResult={liveRecv}")

  carriers.stop
  carriers.join
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["CO1"] => runCo1
  | ["CO2"] => runCo2
  | ["CO3"] => runCo3
  | _ =>
      say "co|usage=CO1|CO2|CO3"
      return 2

end ChannelOwnerRouteContract

public def main (args : List String) : IO UInt32 :=
  try
    ChannelOwnerRouteContract.main args
  catch err =>
    IO.eprintln s!"channel-owner-route-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
}

build_caller() {
  local rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
  local link="$tmp/link.rsp"
  caller_source
  bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient executable did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
  grep -v -e 'LeanIn/Exe/TcpClient\.c\.o\.export' -e '^"-lnetuv"$' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/ChannelOwnerRoute.c" \
    <"$tmp/ChannelOwnerRoute.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/ChannelOwnerRoute.c" ] ||
    setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/ChannelOwnerRoute.c"
  bounded_build lake env leanc -o "$tmp/channelOwnerRoute" "$tmp/ChannelOwnerRoute.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/channelOwnerRoute" ] ||
    setup_error "the scenario caller was not produced" "expected $tmp/channelOwnerRoute to be executable"
}

out="$tmp/caller.out"
run_caller() {
  local status
  timeout "$watchdog" "$tmp/channelOwnerRoute" "$scenario" >"$out" 2>&1
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the invocation did not finish within ${watchdog}s — a bounded wait, not a check result" \
      "output: $(tail -n 20 "$out")"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: the caller exited $status" "output: $(tail -n 20 "$out")"
  fi
}

# one_row <pattern> <label> — the single complete record matching the anchor pattern.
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

actors_row() {
  local line
  line="$(one_row '^actors\|' 'the actors record')"
  require_nat "$line" "the actors record" worker0Tid worker1Tid callerTid
  printf '%s' "$line"
}

failures=()
record_failure() {
  failures+=("$1")
}

report_failures() {
  if [ "${#failures[@]}" -gt 0 ]; then
    local failure
    for failure in "${failures[@]}"; do
      printf 'channel-owner-route-contract: %s assertion failed: %s\n' "$label" "$failure"
    done
    exit 1
  fi
  printf 'channel-owner-route-contract|%s|ok\n' "$label"
}

run_co1() {
  local actors row op line owner waker retry wait wake expected_wait expected_wake
  actors="$(actors_row)"
  for op in send recv trySend tryRecv; do
    row="$(one_row "^co1\|operation=$op\|" "CO1's $op record")"
    require_nat "$row" "CO1's $op record" ownerTid wakerTid retryTid
    owner="$(field "$row" ownerTid)"
    waker="$(field "$row" wakerTid)"
    retry="$(field "$row" retryTid)"
    wait="$(field "$row" waitResult)"
    wake="$(field "$row" wakeResult)"
    case "$op" in
      send)    expected_wait="value:by-send";    expected_wake="sent" ;;
      recv)    expected_wait="sent";             expected_wake="value:seed-recv" ;;
      trySend) expected_wait="value:by-trySend"; expected_wake="sent" ;;
      tryRecv) expected_wait="sent";             expected_wake="value:seed-tryRecv" ;;
    esac
    [ "$owner" = "$(field "$actors" worker0Tid)" ] ||
      record_failure "CO1 $op: the waiter did not register on worker 0 (ownerTid=$owner, worker0Tid=$(field "$actors" worker0Tid))"
    [ "$waker" = "$(field "$actors" worker1Tid)" ] ||
      record_failure "CO1 $op: the waking step did not run on worker 1 (wakerTid=$waker, worker1Tid=$(field "$actors" worker1Tid))"
    # CO1's own Then: the retry body runs on the waiter's recorded owner, not on the waker.
    [ "$retry" = "$owner" ] ||
      record_failure "CO1 $op: retryTid == ownerTid (retryTid=$retry, ownerTid=$owner)"
    [ "$wait" = "$expected_wait" ] ||
      record_failure "CO1 $op: the waiting operation returned '$wait', expected '$expected_wait'"
    [ "$wake" = "$expected_wake" ] ||
      record_failure "CO1 $op: the waking operation returned '$wake', expected '$expected_wake'"
  done
}

run_co2() {
  local actors row unbound op owner closer retry result close_tid caller_tid retry_w1
  actors="$(actors_row)"
  for op in close-send close-recv; do
    row="$(one_row "^co2\|operation=$op\|" "CO2's $op record")"
    require_nat "$row" "CO2's $op record" ownerTid closerTid retryTid
    owner="$(field "$row" ownerTid)"
    closer="$(field "$row" closerTid)"
    retry="$(field "$row" retryTid)"
    result="$(field "$row" result)"
    [ "$owner" = "$(field "$actors" worker0Tid)" ] ||
      record_failure "CO2 $op: the waiter did not register on worker 0 (ownerTid=$owner)"
    [ "$closer" = "$(field "$actors" worker1Tid)" ] ||
      record_failure "CO2 $op: the close did not run on worker 1 (closerTid=$closer)"
    # CO2's own Then: a closed-over waiter's retry runs on its recorded owner.
    [ "$retry" = "$owner" ] ||
      record_failure "CO2 $op: retryTid == ownerTid (retryTid=$retry, ownerTid=$owner)"
    [ "$result" = "closed" ] ||
      record_failure "CO2 $op: the retried operation returned '$result', expected 'closed'"
  done
  unbound="$(one_row '^co2\|operation=unbound-close\|' "CO2's unbound-close record")"
  require_nat "$unbound" "CO2's unbound-close record" closeTid retryTid
  close_tid="$(field "$unbound" closeTid)"
  retry_w1="$(field "$unbound" retryTid)"
  result="$(field "$unbound" result)"
  caller_tid="$(field "$actors" callerTid)"
  [ "$close_tid" = "$caller_tid" ] ||
    record_failure "CO2 unbound-close: the close did not run on the caller (closeTid=$close_tid, callerTid=$caller_tid)"
  [ "$retry_w1" = "$(field "$actors" worker1Tid)" ] ||
    record_failure "CO2 unbound-close: the ownerless waiter's retry did not arrive on worker 1 (retryTid=$retry_w1)"
  [ "$retry_w1" != "$close_tid" ] ||
    record_failure "CO2 unbound-close: the ownerless waiter's retry ran on the closing thread (retryTid=$retry_w1)"
  [ "$result" = "closed" ] ||
    record_failure "CO2 unbound-close: the ownerless waiter returned '$result', expected 'closed'"
}

run_co3() {
  local actors cancel live seq_prev seq_key seq_value
  actors="$(actors_row)"
  cancel="$(one_row '^co3\|phase=cancel\|' "CO3's cancel record")"
  require_nat "$cancel" "CO3's cancel record" ownerTid cancelTid wakeTid enqueueSeq cancelSeq \
    wakerReleaseSeq localFenceSeq ownerGateReleaseSeq ownerFenceSeq retryBodyCount
  live="$(one_row '^co3\|phase=live\|' "CO3's live record")"
  require_nat "$live" "CO3's live record" ownerTid wakerTid retryTid retryBodyCount

  # The cancel phase establishes the order that makes the absence meaningful: the wake was enqueued, the
  # token was set, then the waker gate was released, then the local fence, then the owner gate, then the
  # owner fence. Every step is observed, so cancellation precedes either possible retry dequeue.
  seq_prev=""
  for seq_key in enqueueSeq cancelSeq wakerReleaseSeq localFenceSeq ownerGateReleaseSeq ownerFenceSeq; do
    seq_value="$(field "$cancel" "$seq_key")"
    if [ -n "$seq_prev" ] && [ "$seq_value" -le "$seq_prev" ]; then
      record_failure "CO3 cancel: the order $seq_key=$seq_value does not follow the previous observation $seq_prev"
    fi
    seq_prev="$seq_value"
  done
  [ "$(field "$cancel" cancelTid)" = "$(field "$actors" callerTid)" ] ||
    record_failure "CO3 cancel: the token was not set on the caller (cancelTid=$(field "$cancel" cancelTid))"
  [ "$(field "$cancel" wakeTid)" = "$(field "$actors" worker1Tid)" ] ||
    record_failure "CO3 cancel: the enqueue did not run on worker 1 (wakeTid=$(field "$cancel" wakeTid))"
  [ "$(field "$cancel" trySendResult)" = "sent" ] ||
    record_failure "CO3 cancel: trySend returned '$(field "$cancel" trySendResult)', expected 'sent'"
  [ "$(field "$cancel" retryBodyCount)" = "0" ] ||
    record_failure "CO3 cancel: the cancelled receiver's retry body ran $(field "$cancel" retryBodyCount) time(s)"
  [ "$(field "$cancel" markerRead)" = "value:cancel-marker" ] ||
    record_failure "CO3 cancel: the value the cancelled receiver never took read as '$(field "$cancel" markerRead)'"

  # CO3's own Then: the live receiver's retry runs on its recorded owner, and the shared detector moves.
  [ "$(field "$live" ownerTid)" = "$(field "$actors" worker0Tid)" ] ||
    record_failure "CO3 live: the receiver did not register on worker 0 (ownerTid=$(field "$live" ownerTid))"
  [ "$(field "$live" wakerTid)" = "$(field "$actors" worker1Tid)" ] ||
    record_failure "CO3 live: the waking step did not run on worker 1 (wakerTid=$(field "$live" wakerTid))"
  [ "$(field "$live" ownerTid)" != "$(field "$live" wakerTid)" ] ||
    record_failure "CO3 live: the owner and the waker recorded one thread id"
  [ "$(field "$live" retryTid)" = "$(field "$live" ownerTid)" ] ||
    record_failure "CO3 live: retryTid == ownerTid (retryTid=$(field "$live" retryTid), ownerTid=$(field "$live" ownerTid))"
  [ "$(field "$live" retryBodyCount)" = "1" ] ||
    record_failure "CO3 live: the retry-body detector read $(field "$live" retryBodyCount), expected 1"
  [ "$(field "$live" trySendResult)" = "sent" ] ||
    record_failure "CO3 live: trySend returned '$(field "$live" trySendResult)', expected 'sent'"
  [ "$(field "$live" recvResult)" = "value:live-marker" ] ||
    record_failure "CO3 live: the receiver returned '$(field "$live" recvResult)', expected 'value:live-marker'"
}

build_caller
run_caller

case "$scenario" in
  CO1) run_co1 ;;
  CO2) run_co2 ;;
  CO3) run_co3 ;;
esac

report_failures

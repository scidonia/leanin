#!/usr/bin/env bash
#
# Pinned API contract: the public pinned/shared boundary, leaf completion, route ownership, the HTTP
# success finalizer, and the opaque public `BodyReader`. See tests/pinned-api-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/pinned-api-contract.sh PA1
#   nix develop -c bash tests/pinned-api-contract.sh PA2
#   ...
#   nix develop -c bash tests/pinned-api-contract.sh PA9
#   nix develop -c bash tests/pinned-api-contract.sh PA10
#   nix develop -c bash tests/pinned-api-contract.sh PA9-state
#   nix develop -c bash tests/pinned-api-contract.sh SCR1
#
# No argument selects PA9, matching the frozen SCR1 dispatcher. Exit status: 0 the selected scenario
# and its controls hold; 1 the selected scenario's own Then does not hold; 2 a setup error before the
# assertion (a module did not build, a consumer did not compile, a positive control did not resolve,
# a fixture produced no complete record, or a control was not staged).
#
# The PA1 probes and the PA9 consumer are compiled from temporary modules; PA10 and PA9-state
# generate temporary native callers from selector-only Lean modules. The PA2–PA7
# and PA8 callers are temporary native programs linked against this checkout's build output. No
# source file is edited.
# The local loopback client is the only peer; no remote service, model or live clock participates.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

count_errors() {
  local file="$1" n
  n="$(grep -cE 'error(\([a-zA-Z0-9._-]+\))?:' "$file" 2>/dev/null)" || n=0
  printf '%s' "${n:-0}"
}

emit() { sed 's/^/  /' "$1" >&2; }

# --- PA1: focused public-surface conformance -------------------------------------------------------
# The positive probe compiles the surface a consumer may use. Each negative probe must fail at name
# resolution while a public control in the same file resolves, so a broken import cannot be mistaken
# for absence. The raw-extraction probes must fail with one type diagnostic naming both types.

pa1_negative_name() {
  local tmp="$1" name="$2" target="$3" control="$4"
  cat >"$tmp/neg-$name.lean" <<LEAN
import LeanIn.Runtime.Net

open LeanIn.Runtime

#check ${control}
#check ${target}
LEAN
  lake env lean "$tmp/neg-$name.lean" >"$tmp/neg-$name.out" 2>"$tmp/neg-$name.err"
  local rc=$?
  cat "$tmp/neg-$name.out" "$tmp/neg-$name.err" >"$tmp/neg-$name.all"
  if [ "$rc" -eq 0 ]; then
    printf 'PA1 Then failed — %s resolves from an external consumer module\n' "$target" >&2
    return 1
  fi
  if ! grep -qF "$control" "$tmp/neg-$name.out"; then
    setup_error "the PA1 positive control did not resolve in the $name probe" \
      "$(cat "$tmp/neg-$name.all")"
  fi
  if [ "$(count_errors "$tmp/neg-$name.all")" -ne 1 ]; then
    setup_error "the PA1 $name probe failed with $(count_errors "$tmp/neg-$name.all") errors, not one" \
      "$(cat "$tmp/neg-$name.all")"
  fi
  if ! grep -qiE 'unknown constant|unknown identifier' "$tmp/neg-$name.all" ||
     ! grep -qF "$target" "$tmp/neg-$name.all"; then
    setup_error "the PA1 $name probe failed for a reason other than name resolution" \
      "$(cat "$tmp/neg-$name.all")"
  fi
  return 0
}

pa1_raw_probe() {
  local tmp="$1" name="$2" relation="$3"
  cat >"$tmp/raw-$name.lean" <<LEAN
import LeanIn.Runtime.Net

open LeanIn.Runtime

#check @Pinned.ret
LEAN
  case "$name" in
    pinned)
      cat >>"$tmp/raw-$name.lean" <<'LEAN'

def leakPinned (p : Pinned Unit) : LeanIn.Task.EAsync IO.Error Unit := p
LEAN
      ;;
    shared)
      cat >>"$tmp/raw-$name.lean" <<'LEAN'

def leakShared (s : Shared Unit) : LeanIn.Task.Async Unit := s
LEAN
      ;;
    task)
      cat >>"$tmp/raw-$name.lean" <<'LEAN'

def leakTask (t : PinnedTask Unit) : LeanIn.Task.Task (Except IO.Error Unit) := t
LEAN
      ;;
  esac
  lake env lean "$tmp/raw-$name.lean" >"$tmp/raw-$name.out" 2>"$tmp/raw-$name.err"
  local rc=$? flat
  cat "$tmp/raw-$name.out" "$tmp/raw-$name.err" >"$tmp/raw-$name.all"
  flat="$(tr '\n' ' ' <"$tmp/raw-$name.all" | tr -s ' ')"
  if [ "$rc" -eq 0 ]; then
    printf 'PA1 Then failed — the %s token lowers to its raw runtime type\n' "$name" >&2
    return 1
  fi
  if ! grep -qF '@Pinned.ret' "$tmp/raw-$name.out"; then
    setup_error "the PA1 positive control did not resolve in the $name raw probe" \
      "$(cat "$tmp/raw-$name.all")"
  fi
  if [ "$(count_errors "$tmp/raw-$name.all")" -ne 1 ]; then
    setup_error "the PA1 $name raw probe failed with $(count_errors "$tmp/raw-$name.all") errors, not one" \
      "$(cat "$tmp/raw-$name.all")"
  fi
  if ! grep -qi 'type mismatch' "$tmp/raw-$name.all" ||
     ! grep -qF "$relation" <<<"$flat"; then
    setup_error "the PA1 $name raw probe did not report the full type relation" \
      "expected: $relation" "$(cat "$tmp/raw-$name.all")"
  fi
  return 0
}

pa1_run() {
  local tmp rc=0
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-api-pa1.XXXXXX")" || {
    setup_error "cannot create a scratch directory"
  }
  trap 'rm -rf "$tmp"' EXIT
  if ! lake build LeanIn.Runtime.Net >"$tmp/build.out" 2>&1; then
    setup_error "LeanIn.Runtime.Net did not build; PA1 never reached its assertion" \
      "$(cat "$tmp/build.out")"
  fi

  cat >"$tmp/available.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn.Runtime

def pinnedHandler : PinnedConn → Pinned Unit := fun _ => pure ()

def pinnedSequence : Pinned Unit := do
  let v ← (pure 1 : Pinned Nat)
  if v == 1 then pure () else throw (IO.userError "unexpected")

def pinnedRecover : Pinned Unit :=
  (MonadExcept.tryCatch (throw (IO.userError "failed") : Pinned Unit) fun _ => pure () : Pinned Unit)

def pinnedMonadBind : Pinned Unit :=
  (pure 1 : Pinned Nat) >>= fun _ => pure ()

def sharedSequence : Shared Unit := do
  let v ← (pure 1 : Shared Nat)
  if v == 1 then pure () else pure ()

def controlMonadPinned : Monad Pinned := inferInstance
def controlMonadExceptPinned : MonadExcept IO.Error Pinned := inferInstance
def controlMonadShared : Monad Shared := inferInstance

def keepPinnedTask (t : PinnedTask Unit) : PinnedTask Unit := t

def controlDetach (t : PinnedTask Nat) : Shared (Except IO.Error Nat) := Pinned.detach t
def controlAwaitShared (s : Shared (Except IO.Error Nat)) : Pinned Nat := Pinned.awaitShared s

def controlCancelShared {α : Type} (t : PinnedTask α) (reason : IO.Error) :
    Shared (Except IO.Error Unit) := Pinned.cancelShared t reason

def leafValue (v : Nat) : PinnedConn.LeafResult Nat := .value v
def leafError (e : IO.Error) : PinnedConn.LeafResult Nat := .error e
def leafAbort (e : IO.Error) : PinnedConn.LeafResult Nat := .abort e

def leafCases (r : PinnedConn.LeafResult Nat) : Nat :=
  match r with
  | .value v => v
  | .error _ => 0
  | .abort _ => 1

def leafAwait (pc : PinnedConn)
    (register : (PinnedConn.LeafResult Nat → IO Unit) → IO Unit) :
    Pinned (PinnedConn.LeafResult Nat) :=
  PinnedConn.awaitLeaf pc register

def leafHandler (pc : PinnedConn) : Pinned Unit := do
  let _ ← PinnedConn.awaitLeaf pc (fun resume => resume (.value 1))
  pure ()

structure ConnectionPlan where
  connection : PinnedConn
  child : PinnedTask Unit
  body : PinnedConn → Pinned Unit
LEAN
  if ! lake env lean "$tmp/available.lean" >"$tmp/available.out" 2>"$tmp/available.err"; then
    cat "$tmp/available.out" "$tmp/available.err" >"$tmp/available.all"
    setup_error "the PA1 positive surface probe did not compile" "$(cat "$tmp/available.all")"
  fi

  pa1_negative_name "$tmp" no-run Pinned.run @Pinned.ret || rc=1
  pa1_negative_name "$tmp" no-ofio Pinned.ofIO @Pinned.ret || rc=1
  pa1_negative_name "$tmp" no-adopt PinnedConn.adopt @PinnedConn.awaitLeaf || rc=1
  pa1_negative_name "$tmp" no-token LeanIn.Runtime.Scope.toImpl @LeanIn.Runtime.Scope.cancelled? || rc=1
  pa1_raw_probe "$tmp" pinned \
    'has type Pinned Unit but is expected to have type LeanIn.Task.EAsync IO.Error Unit' || rc=1
  pa1_raw_probe "$tmp" shared \
    'has type Shared Unit but is expected to have type LeanIn.Task.Async Unit' || rc=1
  pa1_raw_probe "$tmp" task \
    'has type PinnedTask Unit but is expected to have type LeanIn.Task.Task (Except IO.Error Unit)' || rc=1

  if [ "$rc" -ne 0 ]; then
    exit 1
  fi
  printf 'PA1 Then holds — the public pinned surface resolves, and Pinned.run, Pinned.ofIO, PinnedConn.adopt, the Scope token accessor and raw task lowering do not\n'
  exit 0
}

# --- PA2–PA7: the public pinned route and the leaf/task boundary -----------------------------------
# One temporary native caller is linked against this tree's build output. It starts the public group
# route on two carriers at an ephemeral loopback port and serves one connection per invocation. The
# consumer records only through public operations; worker identities are computed from the metered
# executor's per-carrier thread ids.

pa_route_source() {
  local dir="$1"
  cat >"$dir/PinnedApiRoute.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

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

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def leafText : Runtime.PinnedConn.LeafResult Nat → String
  | .value v => s!"value:{v}"
  | .error e => s!"error:{toString e}"
  | .abort e => s!"abort:{toString e}"

private def leafTag : Runtime.PinnedConn.LeafResult Nat → String
  | .value _ => "value"
  | .error _ => "error"
  | .abort _ => "abort"

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def setOptNat (cell : Std.Mutex (Option Nat)) (v : Option Nat) : IO Unit := do
  cell.atomically do set v

private def readOptNat (cell : Std.Mutex (Option Nat)) : IO (Option Nat) := do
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

/-- Report from a step that may be foreign, through the public shared crossing. -/
private def reportShared (line : String) : Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      say line
      k () ctx⟩)

/-- Report a line built by IO from a step that may be foreign; the IO runs on the shared task. -/
private def reportSharedIO (act : IO String) : Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      say (← act)
      k () ctx⟩)

/-- A shared step that the executor places on `worker`'s pinned lane and that resolves only after
`gate`; it records the worker it actually resumed on. -/
private def crossToWorker (e : Sched.Executor LeanIn.Task.Item 256) (worker : Nat)
    (gate : Event) (tidCell : Std.Mutex (Option Nat))
    (workerCell : Std.Mutex (Option Nat))
    (ctxWorkerCell : Std.Mutex (Option Nat)) : Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      e.pushPinnedRaw worker (LeanIn.Task.Item.ofDeferred ctx (fun ctx' => do
        let tid ← tidNow
        let tids ← metricTids e
        tidCell.atomically do set (some tid)
        workerCell.atomically do set (workerOf tids tid)
        ctxWorkerCell.atomically do set ctx'.worker?
        Event.wait gate
        k () ctx'))⟩)

/-- The same-run global-route control: a public `Task.Join` waiter is registered on worker 0, and the
non-carrier caller thread resolves it with the ordinary shared push a worker-1 step read with
`Task.Async.resumeShared`; the waiter continuation must then run on the only free carrier, worker 1.
This is the ordinary shared route, not the pinned crossing `crossToWorker` performs. -/
private def runGlobalRouteControl : IO Unit := do
  let ce ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriers ce 2
  let join ← LeanIn.Task.Join.new (α := Nat)
  let registeredEv ← Event.new
  let routeEv ← Event.new
  let holdEv ← Event.new
  let heldEv ← Event.new
  let resultEv ← Event.new
  let waiterWorkerCell ← Std.Mutex.new (none : Option Nat)
  let routeWorkerCell ← Std.Mutex.new (none : Option Nat)
  let resumeWorkerCell ← Std.Mutex.new (none : Option Nat)
  let valueCell ← Std.Mutex.new (none : Option Nat)
  let pushCell ← Std.Mutex.new (none : Option (LeanIn.Task.Item → BaseIO Unit))
  let waiterAsync : LeanIn.Task.Async Nat := ⟨fun k ctx => do
      let tid ← tidNow
      let tids ← metricTids ce
      waiterWorkerCell.atomically do set (workerOf tids tid)
      LeanIn.Task.Join.onReady join ctx (fun v ctx' => k v ctx')
      Event.signal registeredEv
      Event.wait holdEv
      Event.signal heldEv⟩
  let routeAsync : LeanIn.Task.Async (LeanIn.Task.Item → BaseIO Unit) :=
    LeanIn.Task.Async.resumeShared
  let waiterDone : Nat → LeanIn.Task.Ctx → IO Unit := fun v _ => do
      let tid ← tidNow
      let tids ← metricTids ce
      resumeWorkerCell.atomically do set (workerOf tids tid)
      valueCell.atomically do set (some v)
      Event.signal resultEv
  let routeDone : (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Task.Ctx → IO Unit := fun push _ => do
      pushCell.atomically do set (some push)
      let tid ← tidNow
      let tids ← metricTids ce
      routeWorkerCell.atomically do set (workerOf tids tid)
      Event.signal routeEv
  let waiterCancel ← LeanIn.Task.Cancel.new
  ce.pushPinnedRaw 0 (LeanIn.Task.Item.ofIndexed (some waiterCancel)
    (Runtime.fired waiterCancel ce waiterAsync waiterDone))
  Event.wait registeredEv
  let routeCancel ← LeanIn.Task.Cancel.new
  ce.pushPinnedRaw 1 (LeanIn.Task.Item.ofIndexed (some routeCancel)
    (Runtime.fired routeCancel ce routeAsync routeDone))
  Event.wait routeEv
  let some push ← pushCell.atomically do pure (← get)
    | throw (IO.userError "global-route control: the worker-1 step recorded no shared push")
  let resolveTid ← tidNow
  LeanIn.Task.Join.resolve join push 73
  Event.wait resultEv
  let waiterWorker ← readOptNat waiterWorkerCell
  let routeWorker ← readOptNat routeWorkerCell
  let resumeWorker ← readOptNat resumeWorkerCell
  let value ← valueCell.atomically do pure (← get)
  let tids ← metricTids ce
  let worker0Tid := match tids with
    | t :: _ => toString t
    | [] => "none"
  let worker1Tid := match tids with
    | _ :: t :: _ => toString t
    | _ => "none"
  Event.signal holdEv
  Event.wait heldEv
  Runtime.Carriers.stop carriers
  Runtime.Carriers.join carriers
  say s!"pa|control=global-route|waiterWorker={natText waiterWorker}|routeWorker={natText routeWorker}|resolveTid={resolveTid}|worker0Tid={worker0Tid}|worker1Tid={worker1Tid}|sharedResumeWorker={natText resumeWorker}|result=value:{value.getD 0}"

/-- A cancellation clock whose timer never fires; the child is settled only by `Pinned.cancel`. -/
private def fakeClock : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => pure (pure ())
  , swept := false }

/-- The PL1 owner-lane work chain: each step drives worker 0's own loop once, refreshes its LIFO
allowance, and re-enqueues its successor in the same slot. It keeps feeding the lane after the
executor starts stopping, up to a fixed teardown ceiling, so a body continuation delivered behind the
stop still runs: the `body-completed` latch ends the chain normally, and the ceiling's stop control
ends it if the body stays parked. The handler's pinned receive, child and cancel steps are therefore
taken from worker 0's own lane. -/
private partial def pa7Chain (e : Sched.Executor LeanIn.Task.Item 256)
    (cancel : LeanIn.Task.Cancel) (bodyCompleted : Std.Mutex Bool)
    (stop : IO.Ref Bool) (postStop : IO.Ref Nat) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.driveOnce true)
  let _ ← LeanIn.Task.Async.ofIO (e.tickFor 0)
  let stopNow ← LeanIn.Task.Async.ofIO (stop.get)
  let done ← LeanIn.Task.Async.ofIO (bodyCompleted.atomically do return (← get))
  let stopping ← LeanIn.Task.Async.ofIO (e.isStopping)
  let keepGoing ←
    if stopNow then pure false
    else if done then
      let _ ← LeanIn.Task.Async.ofIO (stop.set true)
      pure false
    else if stopping then
      let n ← LeanIn.Task.Async.ofIO (postStop.modifyGet fun n =>
        let next := n + 1
        (next, next))
      if n < 1024 then pure true
      else
        let _ ← LeanIn.Task.Async.ofIO (stop.set true)
        pure false
    else pure true
  if keepGoing then
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (pa7Chain e cancel bodyCompleted stop postStop)
        (fun _ _ => pure ()))
    let _ ← LeanIn.Task.Async.ofIO (e.spawnInto 0 item)
  pure ()

private def runCase (scenario : String) : IO UInt32 := do
  if scenario == "PA5" || scenario == "PA6" then
    runGlobalRouteControl
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let entries ← Std.Mutex.new (0 : Nat)
  let ownerWorkerCell ← Std.Mutex.new (none : Option Nat)
  let fireWorkerCell ← Std.Mutex.new (none : Option Nat)
  let fireTidCell ← Std.Mutex.new (none : Option Nat)
  let crossWorkerCell ← Std.Mutex.new (none : Option Nat)
  let crossTidCell ← Std.Mutex.new (none : Option Nat)
  let crossCtxCell ← Std.Mutex.new (none : Option Nat)
  let continuationWorkerCell ← Std.Mutex.new (none : Option Nat)
  let registerCount ← Std.Mutex.new (0 : Nat)
  let childStartWorker ← Std.Mutex.new (none : Option Nat)
  let childWorkerCell ← Std.Mutex.new (none : Option Nat)
  let readWorker ← Std.Mutex.new (none : Option Nat)
  let cancelWorker ← Std.Mutex.new (none : Option Nat)
  let pa7Settlements ← Std.Mutex.new (0 : Nat)
  let pa7NormalSettlements ← Std.Mutex.new (0 : Nat)
  let leafCb ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Nat → IO Unit))
  let pa7Stage ← Std.Mutex.new "body-not-entered"
  let setPa7Stage (stage : String) : IO Unit := do
    pa7Stage.atomically do set stage
    say s!"pa|pa7-stage|stage={stage}"
  let pa7BodyCompleted ← Std.Mutex.new false
  let pa7ChainStop ← IO.mkRef (false : Bool)
  let pa7PostStop ← IO.mkRef (0 : Nat)
  let chainCancel ← LeanIn.Task.Cancel.new
  if scenario == "PA7" then
    setPa7Stage "body-not-entered"
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    if scenario == "PA7" then
      ownerIO pc (setPa7Stage "body-entered")
    else
      pure ()
    let otid ← ownerIO pc tidNow
    let tids ← ownerIO pc (metricTids e)
    ownerIO pc (setOptNat ownerWorkerCell (workerOf tids otid))
    match scenario with
    | "PA2" =>
        let register : (Runtime.PinnedConn.LeafResult Nat → IO Unit) → IO Unit := fun cb => do
          leafCb.atomically do set (some cb)
          match (← leafCb.atomically do pure (← get)) with
          | some f =>
              f (.value 1)
              f (.value 2)
          | none => pure ()
        let r ← Runtime.PinnedConn.awaitLeaf pc register
        let n ← ownerIO pc (entries.atomically do
          modify (fun n => n + 1)
          return (← get))
        let ownerWorker ← ownerIO pc (readOptNat ownerWorkerCell)
        let resumeTid ← ownerIO pc tidNow
        let resumeTids ← ownerIO pc (metricTids e)
        ownerIO pc (say s!"pa|scenario=PA2|entry={n}|result={leafText r}|ownerWorker={natText ownerWorker}|resumeWorker={natText (workerOf resumeTids resumeTid)}")
    | "PA3-value" | "PA3-error" | "PA3-abort" =>
        let out : Runtime.PinnedConn.LeafResult Nat :=
          match scenario with
          | "PA3-value" => .value 7
          | "PA3-error" => .error (IO.userError "leaf-error")
          | _           => .abort (IO.userError "leaf-abort")
        let register : (Runtime.PinnedConn.LeafResult Nat → IO Unit) → IO Unit := fun cb => cb out
        let r ← Runtime.PinnedConn.awaitLeaf pc register
        let ownerWorker ← ownerIO pc (readOptNat ownerWorkerCell)
        let resumeTid ← ownerIO pc tidNow
        let resumeTids ← ownerIO pc (metricTids e)
        ownerIO pc (say s!"pa|scenario=PA3|case={leafTag out}|tag={leafTag r}|result={leafText r}|ownerWorker={natText ownerWorker}|resumeWorker={natText (workerOf resumeTids resumeTid)}")
    | "PA4" =>
        let gate ← ownerIO pc Event.new
        let _ ← Runtime.Pinned.spawn (ownerIO pc (Event.signal gate))
        let register : (Runtime.PinnedConn.LeafResult Nat → IO Unit) → IO Unit := fun cb => do
          leafCb.atomically do set (some cb)
          e.pushPinnedRaw 1 (LeanIn.Task.Item.ofAction (do
            Event.wait gate
            let ftid ← tidNow
            let ftids ← metricTids e
            fireTidCell.atomically do set (some ftid)
            fireWorkerCell.atomically do set (workerOf ftids ftid)
            match (← leafCb.atomically do pure (← get)) with
            | some f => f (.value 11)
            | none   => pure ()))
        let r ← Runtime.PinnedConn.awaitLeaf pc register
        let n ← ownerIO pc (entries.atomically do
          modify (fun n => n + 1)
          return (← get))
        let ownerWorker ← ownerIO pc (readOptNat ownerWorkerCell)
        let fireWorker ← ownerIO pc (readOptNat fireWorkerCell)
        let fireTid ← ownerIO pc (readOptNat fireTidCell)
        let resumeTid ← ownerIO pc tidNow
        let resumeTids ← ownerIO pc (metricTids e)
        ownerIO pc (say s!"pa|scenario=PA4|entry={n}|result={leafText r}|ownerWorker={natText ownerWorker}|resumeWorker={natText (workerOf resumeTids resumeTid)}|fireWorker={natText fireWorker}|fireTid={natText fireTid}|resumeTid={resumeTid}")
    | "PA5" =>
        let gate ← ownerIO pc Event.new
        let _ ← Runtime.Pinned.spawn (ownerIO pc (Event.signal gate))
        let register : (Runtime.PinnedConn.LeafResult Nat → IO Unit) → IO Unit := fun cb => do
          let tid ← tidNow
          let tids ← metricTids e
          continuationWorkerCell.atomically do set (workerOf tids tid)
          registerCount.atomically do modify (fun n => n + 1)
          cb (.value 99)
        let shared := crossToWorker e 1 gate crossTidCell crossWorkerCell crossCtxCell
        let _ ← Runtime.Pinned.awaitShared shared
        let attempt : Runtime.Pinned (Except IO.Error (Runtime.PinnedConn.LeafResult Nat)) := do
          let r ← Runtime.PinnedConn.awaitLeaf pc register
          pure (.ok r)
        let res ← Runtime.Pinned.handle attempt (fun e => pure (.error e))
        let resultKind : String :=
          match res with
          | .ok r => "ok:" ++ leafText r
          | .error (.userError _) => "userError"
          | .error _ => "otherError"
        let _ ← Runtime.Pinned.awaitShared (reportSharedIO (do
          let ownerWorker ← ownerWorkerCell.atomically do pure (← get)
          let crossWorker ← crossWorkerCell.atomically do pure (← get)
          let continuationWorker ← continuationWorkerCell.atomically do pure (← get)
          let regCount ← registerCount.atomically do pure (← get)
          return s!"pa|scenario=PA5|ownerWorker={natText ownerWorker}|crossWorker={natText crossWorker}|continuationWorker={natText continuationWorker}|registerCount={regCount}|result={resultKind}"))
    | "PA6" =>
        let controlChild ← Runtime.Pinned.spawn (Runtime.Pinned.ret (41 : Nat))
        let controlValue ← Runtime.Pinned.await controlChild
        let gate ← ownerIO pc Event.new
        let child ← Runtime.Pinned.spawn (do
          let ctid ← ownerIO pc tidNow
          let ctids ← ownerIO pc (metricTids e)
          ownerIO pc (setOptNat childWorkerCell (workerOf ctids ctid))
          ownerIO pc (Event.signal gate)
          pure (43 : Nat))
        let shared := crossToWorker e 1 gate crossTidCell crossWorkerCell crossCtxCell
        let _ ← Runtime.Pinned.awaitShared shared
        -- The continuation worker is sampled by a separate public owner-only probe, wrapped so the
        -- unfixed step's owner-guard refusal is a reported `none` rather than a failed row.
        let probeRegister : (Runtime.PinnedConn.LeafResult Unit → IO Unit) → IO Unit := fun resume => do
          let tid ← tidNow
          let tids ← metricTids e
          continuationWorkerCell.atomically do set (workerOf tids tid)
          resume (.value ())
        let probe : Runtime.Pinned (Except IO.Error Unit) := do
          let _ ← Runtime.PinnedConn.awaitLeaf pc probeRegister
          pure (.ok ())
        let _ ← Runtime.Pinned.handle probe
          (fun _ => pure (Except.error (IO.userError "owner probe refused") : Except IO.Error Unit))
        let attempt : Runtime.Pinned (Except IO.Error Nat) := do
          let v ← Runtime.Pinned.await child
          pure (.ok v)
        let res ← Runtime.Pinned.handle attempt (fun e => pure (.error e))
        let resultKind : String :=
          match res with
          | .ok v => s!"ok:value:{v}"
          | .error (.userError _) => "userError"
          | .error _ => "otherError"
        let _ ← Runtime.Pinned.awaitShared (reportSharedIO (do
          let ownerWorker ← ownerWorkerCell.atomically do pure (← get)
          let childWorker ← childWorkerCell.atomically do pure (← get)
          let crossWorker ← crossWorkerCell.atomically do pure (← get)
          let stepWorker ← crossCtxCell.atomically do pure (← get)
          let continuationWorker ← continuationWorkerCell.atomically do pure (← get)
          return s!"pa|scenario=PA6|ownerWorker={natText ownerWorker}|childOwner={natText childWorker}|crossWorker={natText crossWorker}|stepWorker={natText stepWorker}|continuationWorker={natText continuationWorker}|result={resultKind}|ownerAwait=value:{controlValue}"))
    | "PA7" =>
        ownerIO pc (setPa7Stage "recv-entered")
        let read ← Runtime.PinnedConn.recv pc 1
        ownerIO pc (setPa7Stage "recv-returned")
        let readTag := match read with
          | some b => s!"some:{b.size}"
          | none => "none"
        let rw ← ownerIO pc tidNow
        let rtids ← ownerIO pc (metricTids e)
        ownerIO pc (setOptNat readWorker (workerOf rtids rw))
        let ca ← Runtime.Pinned.spawn (do
          let ctid ← ownerIO pc tidNow
          let ctids ← ownerIO pc (metricTids e)
          ownerIO pc (setOptNat childStartWorker (workerOf ctids ctid))
          pure (42 : Nat))
        let va ← Runtime.Pinned.await ca
        -- Same-detector affirmative control: the identical public owner-only probe, taken
        -- immediately after the normal child's await, must succeed so the post-cancel probe below
        -- reports the cancellation's effect rather than a broken detector.
        let normalAwaitOwnerProbe ← Runtime.Pinned.handle
          (ownerIO pc (pure "ok"))
          (fun e => pure s!"error:{toString e}")
        -- Affirmative control for the cancellation clause below: a `finally` child that completes
        -- normally must run its hook exactly once, in the same run.
        let cn ← Runtime.Pinned.spawn (Runtime.Pinned.finally
          (Runtime.Pinned.ret ())
          (ownerIO pc (pa7NormalSettlements.atomically do modify (fun n => n + 1))))
        let _ ← Runtime.Pinned.await cn
        let cb ← Runtime.Pinned.spawn (Runtime.Pinned.finally
          (Runtime.Pinned.sleep fakeClock 1000)
          (ownerIO pc (pa7Settlements.atomically do modify (fun n => n + 1))))
        let cw ← ownerIO pc tidNow
        let ctids2 ← ownerIO pc (metricTids e)
        ownerIO pc (setOptNat cancelWorker (workerOf ctids2 cw))
        Runtime.Pinned.cancel cb (IO.userError "pinned-api: PA7 child cancelled")
        -- Post-cancel body segment: the cancelled child's public `Pinned.await` is observed locally
        -- so the segment continues, and the first public owner-only probe follows it with no
        -- intervening shared crossing. That probe is wrapped so a refused off-owner continuation is
        -- caught and reported rather than propagated to the route; either branch emits one complete
        -- record, and only after the probe.
        let pa7Record (vbKind postProbe : String) : IO String := do
          let ownerWorker ← readOptNat ownerWorkerCell
          let readW ← readOptNat readWorker
          let startW ← readOptNat childStartWorker
          let cancelW ← readOptNat cancelWorker
          let settlements ← pa7Settlements.atomically do pure (← get)
          let normalSettlements ← pa7NormalSettlements.atomically do pure (← get)
          setPa7Stage "record-emitted"
          pa7BodyCompleted.atomically do set true
          return s!"pa|scenario=PA7|ownerWorker={natText ownerWorker}|readWorker={natText readW}|read={readTag}|childStartWorker={natText startW}|childValue={va}|cancelWorker={natText cancelW}|childOutcome={vbKind}|settlements={settlements}|normalSettlements={normalSettlements}|normalAwaitOwnerProbe={normalAwaitOwnerProbe}|postCancelOwnerProbe={postProbe}"
        let vb ← Runtime.Pinned.handle
          (do
            let u ← Runtime.Pinned.await cb
            pure (Except.ok u : Except IO.Error Unit))
          (fun e => pure (Except.error e : Except IO.Error Unit))
        let vbKind := match vb with
          | .ok () => "ok"
          | .error (.userError _) => "userError"
          | .error _ => "otherError"
        let _ ← Runtime.Pinned.handle
          (do
            let probe ← ownerIO pc (pure "ok")
            let _ ← Runtime.Pinned.awaitShared (reportSharedIO (pa7Record vbKind probe))
            pure ())
          (fun e => do
            let _ ← Runtime.Pinned.awaitShared
              (reportSharedIO (pa7Record vbKind s!"error:{toString e}"))
            pure ())
        pure ()
    | _ =>
        ownerIO pc (say s!"pa|scenario={scenario}|unknown=1")
  let server ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
      announce body
    match outcome with
    | .ok () => say s!"pa|scenario={scenario}|server=ok"
    | .error err => say s!"pa|scenario={scenario}|server=error|message={toString err}"
    Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← addrCell.atomically do pure (← get)
  if scenario == "PA7" then
    let chainItem := LeanIn.Task.Item.ofIndexed (some chainCancel)
      (Runtime.fired chainCancel e
        (pa7Chain e chainCancel pa7BodyCompleted pa7ChainStop pa7PostStop)
        (fun _ _ => pure ()))
    e.spawnInto 0 chainItem
    e.pushPinnedRaw 0 (LeanIn.Task.Item.ofAction (pure ()))
  say s!"pa|scenario={scenario}|ready={addr.getD "127.0.0.1:0"}"
  match ← IO.wait server with
  | .ok () =>
      if scenario == "PA7" then
        say "pa|scenario=PA7|serverTask=ok"
      else
        pure ()
  | .error err =>
      if scenario == "PA7" then
        say s!"pa|scenario=PA7|serverTask=error|message={toString err}"
      else
        say s!"pa|scenario={scenario}|serverTaskError|message={toString err}"
  if scenario == "PA7" then
    let stage ← pa7Stage.atomically do pure (← get)
    say s!"pa|pa7-stage-final|stage={stage}"
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | [scenario] => runCase scenario
  | _ =>
      say "pa|usage=PA2|PA3-value|PA3-error|PA3-abort|PA4|PA5|PA6|PA7"
      return 2
LEAN
}

# --- build and link helpers for the native callers ------------------------------------------------
# The caller is compiled from the scratch module and linked against this checkout's objects. A link
# response generated in another worktree is rewritten onto this tree; an absent response is built
# from `controls`, as tests/pinned-lane-contract.sh does.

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
    "LeanIn/Task/Basic.c.o.export",
    "LeanIn/Task/Send.c.o.export",
    "LeanIn/Task/Error.c.o.export",
    "LeanIn/Task/Registry.c.o.export",
    "LeanIn/Task/Sync.c.o.export",
    "LeanIn/Sched/Basic.c.o.export",
    "LeanIn/Sched/Executor.c.o.export",
    "LeanIn/Sched/Pool.c.o.export",
    "LeanIn/Sched/Scheduler.c.o.export",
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

build_watchdog="${LEANIN_PINNED_API_BUILD_WATCHDOG:-1800}"
watchdog="${LEANIN_PINNED_API_WATCHDOG:-300}"

prepare_link() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  if [ ! -f "$rsp" ]; then
    timeout "$build_watchdog" lake build controls >"$tmp/controls.build" 2>&1 ||
      setup_error "the fixture's link inputs did not build" "$(tail -n 30 "$tmp/controls.build")"
  fi
  [ -f "$rsp" ] || setup_error "missing link response: .lake/build/bin/controls.rsp"
  rewrite_link "$rsp" "$tmp/link.base"
  if ! check_link_paths "$tmp/link.base" >/dev/null 2>&1; then
    timeout "$build_watchdog" lake build LeanIn.Runtime.Net >"$tmp/net.build" 2>&1 ||
      setup_error "the runtime fixture's objects did not build" "$(tail -n 30 "$tmp/net.build")"
    rewrite_link "$rsp" "$tmp/link.base"
    check_link_paths "$tmp/link.base" >/dev/null ||
      setup_error "the runtime fixture's objects are still absent after building LeanIn.Runtime.Net"
  fi
  local name
  for name in Runtime/Basic Runtime/Io Runtime/Net Runtime/Leaf Runtime/Time \
              Task/Basic Task/Error Task/Registry Task/Sync Task/Send \
              Sched/Basic Sched/Executor Sched/Pool Sched/Scheduler \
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
    timeout "$build_watchdog" lake build netuv >"$tmp/netuv.build" 2>&1 ||
      setup_error "the socket shim did not build" "$(tail -n 30 "$tmp/netuv.build")"
  fi
}

build_stock_probe() {
  probe_stock="$tmp/probe-stock"
  lake env lean --stdin -c "$tmp/probe-stock.c" <"$tmp/PinnedApiRoute.lean" \
    >"$tmp/probe-stock.lean.log" 2>&1 ||
    setup_error "the PA2–PA7 caller did not compile" "$(tail -n 40 "$tmp/probe-stock.lean.log")"
  [ -s "$tmp/probe-stock.c" ] ||
    setup_error "the PA2–PA7 caller produced no C output"
  lake env leanc -o "$probe_stock" "$tmp/probe-stock.c" "@$tmp/link.base" \
    >"$tmp/probe-stock.link.log" 2>&1 ||
    setup_error "the PA2–PA7 caller did not link" "$(tail -n 40 "$tmp/probe-stock.link.log")"
  [ -x "$probe_stock" ] || setup_error "the PA2–PA7 caller was not produced"
}

run_scenario() {
  local bin="$1" scenario="$2" out="$3" client_mode="${4:-eof}"
  local pid rc addr port attempt
  : >"$out"
  timeout "$watchdog" "$bin" "$scenario" >"$out" 2>&1 &
  pid=$!
  addr=""
  for attempt in $(seq 1 1200); do
    addr="$(sed -n 's/^pa|scenario=[^|]*|ready=\(.*\)$/\1/p' "$out" | tail -n 1)"
    [ -n "$addr" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.02
  done
  if [ -z "$addr" ]; then
    wait "$pid" 2>/dev/null || true
    setup_error "$scenario did not announce a loopback address" "$(tail -n 20 "$out")"
  fi
  port="${addr##*:}"
  is_nat "$port" || setup_error "$scenario announced a malformed address" "$addr"
  if ! timeout 120 python3 - "$port" "$client_mode" >"$tmp/client-$scenario.out" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
mode = sys.argv[2]
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
if mode == "connect-only":
    sock.close()
    print("client|connected=1")
elif mode == "send-one":
    sock.sendall(b"x")
    sock.close()
    print("client|sent=1")
else:
    sock.settimeout(60)
    data = b""
    try:
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
    finally:
        sock.close()
    print("client|eof=1|len=%d" % len(data))
PY
  then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    setup_error "$scenario's loopback client did not run" "$(tail -n 20 "$tmp/client-$scenario.out")"
  fi
  wait "$pid"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "$scenario's caller exited $rc" "$(tail -n 20 "$out")"
  fi
}

check_pa2() {
  local out="$1" n rec
  n="$(grep -c '^pa|scenario=PA2|entry=' "$out" || true)"
  if [ "$n" -ne 1 ]; then
    printf 'PA2 Then failed — the handler observed %s continuation entries, not one\n' "$n" >&2
    return 1
  fi
  rec="$(grep '^pa|scenario=PA2|entry=' "$out" | head -n 1)"
  if [ "$(field "$rec" result)" != "value:1" ]; then
    printf 'PA2 Then failed — the continuation carried %s, not the first completion value:1\n' \
      "$(field "$rec" result)" >&2
    return 1
  fi
  if [ "$(field "$rec" ownerWorker)" != "0" ] ||
     [ "$(field "$rec" ownerWorker)" != "$(field "$rec" resumeWorker)" ]; then
    printf 'PA2 Then failed — ownerWorker=%s resumeWorker=%s, not the accepting worker\n' \
      "$(field "$rec" ownerWorker)" "$(field "$rec" resumeWorker)" >&2
    return 1
  fi
  return 0
}

check_pa3() {
  local want="$1" out="$2" rec
  rec="$(grep '^pa|scenario=PA3|' "$out" | grep '|tag=' | head -n 1)"
  if [ -z "$rec" ]; then
    printf 'PA3 %s Then failed — no tagged outcome record\n' "$want" >&2
    return 1
  fi
  if [ "$(field "$rec" case)" != "$want" ] || [ "$(field "$rec" tag)" != "$want" ]; then
    printf 'PA3 %s Then failed — case=%s tag=%s\n' \
      "$want" "$(field "$rec" case)" "$(field "$rec" tag)" >&2
    return 1
  fi
  if [ "$(field "$rec" ownerWorker)" != "0" ] ||
     [ "$(field "$rec" ownerWorker)" != "$(field "$rec" resumeWorker)" ]; then
    printf 'PA3 %s Then failed — ownerWorker=%s resumeWorker=%s\n' \
      "$want" "$(field "$rec" ownerWorker)" "$(field "$rec" resumeWorker)" >&2
    return 1
  fi
  return 0
}

check_pa4() {
  local out="$1" n rec
  n="$(grep -c '^pa|scenario=PA4|entry=' "$out" || true)"
  if [ "$n" -ne 1 ]; then
    printf 'PA4 Then failed — the handler observed %s resumes, not one\n' "$n" >&2
    return 1
  fi
  rec="$(grep '^pa|scenario=PA4|entry=' "$out" | head -n 1)"
  if [ "$(field "$rec" result)" != "value:11" ]; then
    printf 'PA4 Then failed — result=%s\n' "$(field "$rec" result)" >&2
    return 1
  fi
  if [ "$(field "$rec" ownerWorker)" != "0" ] || [ "$(field "$rec" fireWorker)" != "1" ]; then
    setup_error "PA4 did not stage ownerWorker=0 fireWorker=1" "$rec"
  fi
  if [ "$(field "$rec" ownerWorker)" != "$(field "$rec" resumeWorker)" ]; then
    printf 'PA4 Then failed — ownerWorker=%s resumeWorker=%s\n' \
      "$(field "$rec" ownerWorker)" "$(field "$rec" resumeWorker)" >&2
    return 1
  fi
  return 0
}

# The same-run positive control both PA5 and PA6 carry: an ordinary public `Task.Join` resolved from a
# non-carrier thread with the shared push a worker-1 step read must still reach the shared route. A
# control that did not resolve is a setup error, never the scenario's own red.
require_global_route() {
  local out="$1" n rec rt w0 w1 key
  n="$(grep -c '^pa|control=global-route|' "$out" || true)"
  if [ "$n" -ne 1 ]; then
    setup_error "the same-run global-route control emitted $n records, not exactly one" \
      "$(grep '^pa|control=' "$out" || true)"
  fi
  rec="$(grep '^pa|control=global-route|' "$out" | head -n 1)"
  for key in waiterWorker routeWorker resolveTid worker0Tid worker1Tid sharedResumeWorker result; do
    if [ -z "$(field "$rec" "$key")" ]; then
      setup_error "the same-run global-route control record is incomplete" \
        "missing field: $key" "record: $rec"
    fi
  done
  [ "$(field "$rec" result)" = "value:73" ] ||
    setup_error "the same-run global-route control's Join result is $(field "$rec" result), not value:73" "$rec"
  [ "$(field "$rec" waiterWorker)" = "0" ] ||
    setup_error "the same-run global-route control registered its waiter on worker $(field "$rec" waiterWorker), not 0" "$rec"
  [ "$(field "$rec" routeWorker)" = "1" ] ||
    setup_error "the same-run global-route control read the shared push on worker $(field "$rec" routeWorker), not 1" "$rec"
  [ "$(field "$rec" sharedResumeWorker)" = "1" ] ||
    setup_error "the same-run global-route control resumed its waiter on worker $(field "$rec" sharedResumeWorker), not the free carrier 1" "$rec"
  rt="$(field "$rec" resolveTid)"
  w0="$(field "$rec" worker0Tid)"
  w1="$(field "$rec" worker1Tid)"
  for pair in "resolveTid:$rt" "worker0Tid:$w0" "worker1Tid:$w1"; do
    is_nat "${pair#*:}" ||
      setup_error "the same-run global-route control's ${pair%%:*} is not a thread id" "$rec"
  done
  [ "$w0" != "$w1" ] ||
    setup_error "the same-run global-route control recorded one carrier thread id for both workers" "$rec"
  if [ "$rt" = "$w0" ] || [ "$rt" = "$w1" ]; then
    setup_error "the same-run global-route control resolved on a carrier thread, not the non-carrier caller" "$rec"
  fi
  printf 'global-route control holds — %s\n' "$rec"
}

check_pa5() {
  local out="$1" rec n
  require_global_route "$out"
  n="$(grep '^pa|scenario=PA5|' "$out" | grep -c '|result=' || true)"
  if [ "$n" -ne 1 ]; then
    printf 'PA5 Then failed — observed %s terminal PA5 records, not exactly one\n' "$n" >&2
    return 1
  fi
  rec="$(grep '^pa|scenario=PA5|' "$out" | grep '|result=' | head -n 1)"
  if [ -z "$rec" ]; then
    printf 'PA5 Then failed — no leaf record\n' >&2
    return 1
  fi
  if [ "$(field "$rec" ownerWorker)" != "0" ] || [ "$(field "$rec" crossWorker)" != "1" ]; then
    setup_error "PA5 did not stage owner worker 0 and the foreign worker 1" "$rec"
  fi
  # The new then: the post-await leaf registration runs on the connection's owner, not on the
  # resolver's worker. `none` is a complete observation — the unfixed step was refused before it
  # could register — and fails this relation.
  if [ "$(field "$rec" continuationWorker)" != "$(field "$rec" ownerWorker)" ]; then
    printf 'PA5 Then failed — continuationWorker=%s, not the connection owner ownerWorker=%s\n' \
      "$(field "$rec" continuationWorker)" "$(field "$rec" ownerWorker)" >&2
    printf '  record: %s\n' "$rec" >&2
    return 1
  fi
  if [ "$(field "$rec" registerCount)" != "1" ]; then
    printf 'PA5 Then failed — the fake register ran %s time(s)\n' \
      "$(field "$rec" registerCount)" >&2
    return 1
  fi
  if [ "$(field "$rec" result)" != "ok:value:99" ]; then
    printf 'PA5 Then failed — result=%s, not the leaf registration value:99\n' \
      "$(field "$rec" result)" >&2
    return 1
  fi
  return 0
}

check_pa6() {
  local out="$1" rec
  require_global_route "$out"
  rec="$(grep '^pa|scenario=PA6|' "$out" | grep '|result=' | head -n 1)"
  if [ -z "$rec" ]; then
    printf 'PA6 Then failed — no await record\n' >&2
    return 1
  fi
  local cross step child owner
  cross="$(field "$rec" crossWorker)"
  step="$(field "$rec" stepWorker)"
  child="$(field "$rec" childOwner)"
  owner="$(field "$rec" ownerWorker)"
  for pair in "crossWorker:$cross" "stepWorker:$step" "childOwner:$child" "ownerWorker:$owner"; do
    case "${pair#*:}" in
      '' | *[!0-9]*)
        printf 'PA6 Then failed — %s is not a numeric worker field (%s)\n' \
          "${pair%%:*}" "$rec" >&2
        return 1 ;;
    esac
  done
  if [ "$cross" != "1" ] || [ "$step" != "1" ] ||
     [ "$child" != "0" ] || [ "$owner" != "0" ]; then
    printf 'PA6 Then failed — crossWorker=%s stepWorker=%s childOwner=%s ownerWorker=%s; expected 1,1,0,0\n' \
      "$cross" "$step" "$child" "$owner" >&2
    return 1
  fi
  # The new then: the continuation after the shared crossing must be back on the connection's owner.
  # `none` is a complete observation — the unfixed post-cross step was refused before it could run the
  # public owner-only probe — and fails this relation.
  if [ "$(field "$rec" continuationWorker)" != "$owner" ]; then
    printf 'PA6 Then failed — continuationWorker=%s, not the connection owner ownerWorker=%s\n' \
      "$(field "$rec" continuationWorker)" "$owner" >&2
    printf '  record: %s\n' "$rec" >&2
    return 1
  fi
  if [ "$(field "$rec" result)" != "ok:value:43" ]; then
    printf 'PA6 Then failed — result=%s, not the owner child await value:43\n' \
      "$(field "$rec" result)" >&2
    return 1
  fi
  if [ "$(field "$rec" ownerAwait)" != "value:41" ]; then
    printf 'PA6 Then failed — the owner-side Pinned.await control reported %s, not value:41\n' \
      "$(field "$rec" ownerAwait)" >&2
    return 1
  fi
  return 0
}

check_pa7() {
  local out="$1" rec n settlements key missing
  n="$(grep -c '^pa|scenario=PA7|ownerWorker=' "$out" || true)"
  if [ "$n" -eq 0 ]; then
    setup_error "the PA7 fixture produced no complete record; the run never reached its assertion" \
      "$(grep '^pa|pa7-stage' "$out" || true)" \
      "$(tail -n 20 "$out")"
  fi
  if [ "$n" -ne 1 ]; then
    printf 'PA7 Then failed — observed %s PA7 records, not exactly one\n' "$n" >&2
    return 1
  fi
  rec="$(grep '^pa|scenario=PA7|ownerWorker=' "$out" | head -n 1)"
  if [ -z "$rec" ]; then
    setup_error "the PA7 fixture produced no owner record; the run never reached its assertion" \
      "$(tail -n 20 "$out")"
  fi
  missing=""
  for key in ownerWorker readWorker read childStartWorker childValue cancelWorker childOutcome \
             settlements normalSettlements normalAwaitOwnerProbe postCancelOwnerProbe; do
    if [ -z "$(field "$rec" "$key")" ]; then
      missing="${missing:+$missing,}$key"
    fi
  done
  if [ -n "$missing" ]; then
    setup_error "the PA7 fixture record is incomplete; the run never reached its assertion" \
      "missing field(s): $missing" "record: $rec"
  fi
  local owner
  owner="$(field "$rec" ownerWorker)"
  [ "$owner" = "0" ] || { printf 'PA7 Then failed — ownerWorker=%s\n' "$owner" >&2; return 1; }
  for key in readWorker childStartWorker cancelWorker; do
    if [ "$(field "$rec" "$key")" != "$owner" ]; then
      printf 'PA7 Then failed — %s=%s, not the connection owner %s\n' \
        "$key" "$(field "$rec" "$key")" "$owner" >&2
      return 1
    fi
  done
  case "$(field "$rec" read)" in
    some:*) ;;
    *) printf 'PA7 Then failed — read=%s\n' "$(field "$rec" read)" >&2; return 1 ;;
  esac
  [ "$(field "$rec" childValue)" = "42" ] ||
    { printf 'PA7 Then failed — childValue=%s\n' "$(field "$rec" childValue)" >&2; return 1; }
  if [ "$(field "$rec" childOutcome)" != "userError" ]; then
    printf 'PA7 Then failed — childOutcome=%s, not an observed IO.Error.userError\n' \
      "$(field "$rec" childOutcome)" >&2
    return 1
  fi
  # Cancellation stops the cancelled child's body and settles its handle through the registered
  # finalizer exactly once. The same run's normally-completing `finally` child is the affirmative
  # control that the hook runs when the body completes; it is asserted first, so the cancelled count
  # is reached only after the finalizer path is shown to work in this invocation.
  if [ "$(field "$rec" normalSettlements)" != "1" ]; then
    printf 'PA7 Then failed — the normally-completing finalizer ran %s time(s), expected exactly one\n' \
      "$(field "$rec" normalSettlements)" >&2
    return 1
  fi
  settlements="$(field "$rec" settlements)"
  if [ "$settlements" != "1" ]; then
    printf 'PA7 Then failed — a cancelled task ran its finalizer %s time(s), expected exactly one\n' \
      "$settlements" >&2
    return 1
  fi
  # Same-detector control: the identical public owner-only probe succeeds immediately after the
  # normal child's `Pinned.await`, so the post-cancel probe below reports the cancellation's effect
  # rather than a broken detector. It is checked first, before the case's own Then.
  if [ "$(field "$rec" normalAwaitOwnerProbe)" != "ok" ]; then
    printf 'PA7 Then failed — normalAwaitOwnerProbe=%s, expected ok\n' \
      "$(field "$rec" normalAwaitOwnerProbe)" >&2
    return 1
  fi
  # The first public owner-only probe after the cancelled child's `Pinned.await` runs the connection's
  # owner check before it registers, so `ok` is the intended owner-aligned result.
  if [ "$(field "$rec" postCancelOwnerProbe)" != "ok" ]; then
    printf 'PA7 Then failed — postCancelOwnerProbe=%s, expected ok\n' \
      "$(field "$rec" postCancelOwnerProbe)" >&2
    return 1
  fi
  return 0
}

check_green() {
  case "$1" in
    PA2) check_pa2 "$2" ;;
    PA3-value) check_pa3 value "$2" ;;
    PA3-error) check_pa3 error "$2" ;;
    PA3-abort) check_pa3 abort "$2" ;;
    PA4) check_pa4 "$2" ;;
    PA5) check_pa5 "$2" ;;
    PA6) check_pa6 "$2" ;;
    PA7) check_pa7 "$2" ;;
    *) setup_error "unknown scenario $1" ;;
  esac
}

pa_route_run() {
  local scenario="$1" out rc
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-api-route.XXXXXX")" || {
    setup_error "cannot create a scratch directory"
  }
  trap 'rm -rf "$tmp"' EXIT
  timeout "$build_watchdog" lake build LeanIn.Runtime.Net >"$tmp/build.out" 2>&1 ||
    setup_error "LeanIn.Runtime.Net did not build; the PA2–PA7 caller never reached its assertion" \
      "$(tail -n 40 "$tmp/build.out")"
  pa_route_source "$tmp"
  prepare_link
  build_stock_probe

  case "$scenario" in
    PA2) out="$tmp/green-PA2.out"; run_scenario "$probe_stock" PA2 "$out"; check_green PA2 "$out" || exit 1 ;;
    PA3)
      for sub in PA3-value PA3-error PA3-abort; do
        out="$tmp/green-$sub.out"
        run_scenario "$probe_stock" "$sub" "$out"
        check_green "$sub" "$out" || exit 1
      done
      ;;
    PA4) out="$tmp/green-PA4.out"; run_scenario "$probe_stock" PA4 "$out"; check_green PA4 "$out" || exit 1 ;;
    PA5) out="$tmp/green-PA5.out"; run_scenario "$probe_stock" PA5 "$out"; check_green PA5 "$out" || exit 1 ;;
    PA6) out="$tmp/green-PA6.out"; run_scenario "$probe_stock" PA6 "$out"; check_green PA6 "$out" || exit 1 ;;
    PA7) out="$tmp/green-PA7.out"; run_scenario "$probe_stock" PA7 "$out" send-one; check_green PA7 "$out" || exit 1 ;;
  esac
  if [ "$scenario" = "PA3" ]; then
    printf 'PA3 Then holds — value, error and abort stay distinct\n'
  elif [ "$scenario" = "PA5" ] || [ "$scenario" = "PA6" ]; then
    printf '%s Then holds — %s\n' "$scenario" \
      "$(grep '^pa|scenario=' "$tmp/green-$scenario.out" | grep '|result=' | tail -n 1)"
  else
    printf '%s Then holds — %s\n' "$scenario" "$(grep '^pa|scenario=' "$tmp/green-$scenario.out" 2>/dev/null | grep -v '|ready=' | tail -n 1)"
  fi
  exit 0
}

# --- PA8: the failing success finalizer on the public route ---------------------------------------
# One HTTP GET through the public pinned group route and Server.serveConnStd. The StdHandler's streamed
# body wraps one pinned sink write in Pinned.finally; the finalizer increments a test-owned IO.Ref and
# then raises. The public route records exactly one `pa|scenario=PA8|server=ok` outcome; the shell
# requires that control before it evaluates the counter, which is read after the route completes.

pa8_source() {
  local dir="$1"
  cat >"$dir/PinnedApiHttp.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Http.Server
import LeanIn.Http.StdHandler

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

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def fakeClock : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => pure (pure ())
  , swept := false }

private def runCase : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let finalizerCount ← IO.mkRef (0 : Nat)
  let handlerFor : Runtime.PinnedConn → LeanIn.Http.StdHandler := fun pc =>
    { onRequest := fun _ =>
        pure ({ line := { status := .ok },
                body := .stream none (fun sink =>
                  Runtime.Pinned.finally
                    (sink "one-chunk\n".toUTF8)
                    (do
                      match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
                          finalizerCount.modify (fun n => n + 1)
                          resume (.value ())) with
                      | .value _ => pure ()
                      | .error err => throw err
                      | .abort err => throw err
                      throw (IO.userError "pinned-api: PA8 success finalizer raised"))) } :
          Std.Http.Response LeanIn.Http.ResponseBody) }
  let cfg : LeanIn.Http.Server.Config := {
    clock := fakeClock,
    continuePolicy := .application
  }
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc =>
    LeanIn.Http.Server.serveConnStd cfg pc (handlerFor pc)
  let server ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
      announce body
    match outcome with
    | .ok () => say "pa|scenario=PA8|server=ok"
    | .error err => say s!"pa|scenario=PA8|server=error|message={toString err}"
    Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← addrCell.atomically do pure (← get)
  say s!"pa|scenario=PA8|ready={addr.getD "127.0.0.1:0"}"
  match ← IO.wait server with
  | .ok () => pure ()
  | .error err => say s!"pa|scenario=PA8|serverTaskError|message={toString err}"
  let count ← finalizerCount.get
  say s!"pa|scenario=PA8|finalizerCount={count}"
  return 0

public def main (_args : List String) : IO UInt32 := runCase
LEAN
}

rewrite_link_http() {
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
    "LeanIn/Task/Basic.c.o.export",
    "LeanIn/Task/Send.c.o.export",
    "LeanIn/Task/Error.c.o.export",
    "LeanIn/Task/Registry.c.o.export",
    "LeanIn/Task/Sync.c.o.export",
    "LeanIn/Sched/Basic.c.o.export",
    "LeanIn/Sched/Executor.c.o.export",
    "LeanIn/Sched/Pool.c.o.export",
    "LeanIn/Sched/Scheduler.c.o.export",
    "LeanIn/Data/Deque.c.o.export",
    "LeanIn/Data/Ring.c.o.export",
    "LeanIn/Data/Slots.c.o.export",
    "LeanIn/Model/Pool.c.o.export",
    "LeanIn/Model/Scheduler.c.o.export",
    "LeanIn/Model/Inject.c.o.export",
    "LeanIn/Model/Multi.c.o.export",
    "LeanIn/Async.c.o.export",
    "LeanIn/Async/Attr.c.o.export",
    "LeanIn/Async/Op.c.o.export",
    "LeanIn/Http/Core.c.o.export",
    "LeanIn/Http/H1.c.o.export",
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

prepare_http_link() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  if [ ! -f "$rsp" ]; then
    timeout "$build_watchdog" lake build controls >"$tmp/controls-http.build" 2>&1 ||
      setup_error "the HTTP fixture's link inputs did not build" \
        "$(tail -n 30 "$tmp/controls-http.build")"
  fi
  [ -f "$rsp" ] || setup_error "missing link response: .lake/build/bin/controls.rsp"
  timeout "$build_watchdog" lake build LeanIn.Http.StdHandler >"$tmp/http.build" 2>&1 ||
    setup_error "the HTTP handler module did not build" "$(tail -n 30 "$tmp/http.build")"
  [ -f "$repo_root/.lake/build/ir/LeanIn/Http/StdHandler.c" ] ||
    setup_error "this checkout has no LeanIn.Http.StdHandler C output"
  [ -f "$repo_root/.lake/build/ir/LeanIn/Http/Contract.c" ] ||
    setup_error "this checkout has no LeanIn.Http.Contract C output"
  rewrite_link_http "$rsp" "$tmp/link.http"
  check_link_paths "$tmp/link.http" >/dev/null ||
    setup_error "the PA8 link response refers to absent objects"
}

build_http_probe() {
  probe_http="$tmp/probe-http"
  lake env lean --stdin -c "$tmp/probe-http.c" <"$tmp/PinnedApiHttp.lean" \
    >"$tmp/probe-http.lean.log" 2>&1 ||
    setup_error "the PA8 caller did not compile" "$(tail -n 40 "$tmp/probe-http.lean.log")"
  [ -s "$tmp/probe-http.c" ] ||
    setup_error "the PA8 caller produced no C output"
  lake env leanc -o "$probe_http" "$tmp/probe-http.c" \
    "$repo_root/.lake/build/ir/LeanIn/Http/Server.c" \
    "$repo_root/.lake/build/ir/LeanIn/Http/StdHandler.c" \
    "$repo_root/.lake/build/ir/LeanIn/Http/Contract.c" \
    "@$tmp/link.http" >"$tmp/probe-http.link.log" 2>&1 ||
    setup_error "the PA8 caller did not link" "$(tail -n 40 "$tmp/probe-http.link.log")"
  [ -x "$probe_http" ] || setup_error "the PA8 caller was not produced"
}

run_http_scenario() {
  local bin="$1" out="$2"
  local pid rc addr port attempt
  : >"$out"
  timeout "$watchdog" "$bin" PA8 >"$out" 2>&1 &
  pid=$!
  addr=""
  for attempt in $(seq 1 1200); do
    addr="$(sed -n 's/^pa|scenario=PA8|ready=\(.*\)$/\1/p' "$out" | tail -n 1)"
    [ -n "$addr" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.02
  done
  if [ -z "$addr" ]; then
    wait "$pid" 2>/dev/null || true
    setup_error "the PA8 route did not announce a loopback address" "$(tail -n 20 "$out")"
  fi
  port="${addr##*:}"
  is_nat "$port" || setup_error "the PA8 route announced a malformed address" "$addr"
  if ! timeout 120 python3 - "$port" >"$tmp/client-PA8.out" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
sock.settimeout(60)
sock.sendall(b"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
data = b""
try:
    while True:
        try:
            chunk = sock.recv(4096)
        except OSError:
            break
        if not chunk:
            break
        data += chunk
finally:
    sock.close()
print("client|eof=1|len=%d" % len(data))
PY
  then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    setup_error "the PA8 loopback client did not execute" "$(tail -n 20 "$tmp/client-PA8.out")"
  fi
  wait "$pid"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "the PA8 caller exited $rc" "$(tail -n 20 "$out")"
  fi
}

check_pa8() {
  local out="$1" rec count server_count
  server_count="$(grep -c '^pa|scenario=PA8|server=ok$' "$out")"
  if [ "$server_count" -ne 1 ]; then
    setup_error "the PA8 run recorded $server_count server=ok outcomes, expected exactly 1" \
      "$(tail -n 20 "$out")"
  fi
  rec="$(grep '^pa|scenario=PA8|finalizerCount=' "$out" | tail -n 1)"
  if [ -z "$rec" ]; then
    setup_error "the PA8 run produced no finalizerCount record" "$(tail -n 20 "$out")"
  fi
  count="$(field "$rec" finalizerCount)"
  is_nat "$count" || setup_error "the PA8 finalizerCount record is malformed" "$rec"
  if [ "$count" != "1" ]; then
    printf 'PA8 Then failed — finalizerCount=%s, expected exactly 1\n' "$count" >&2
    return 1
  fi
  return 0
}

pa8_run() {
  local tmp out
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-api-pa8.XXXXXX")" || {
    setup_error "cannot create a scratch directory"
  }
  trap 'rm -rf "$tmp"' EXIT
  timeout "$build_watchdog" lake build LeanIn.Http.Server LeanIn.Http.StdHandler \
    >"$tmp/build.out" 2>&1 ||
    setup_error "the PA8 modules did not build; the route never reached its assertion" \
      "$(tail -n 40 "$tmp/build.out")"
  pa8_source "$tmp"
  prepare_http_link
  build_http_probe
  out="$tmp/green-PA8.out"
  run_http_scenario "$probe_http" "$out"
  check_pa8 "$out" || exit 1
  printf 'PA8 Then holds — %s\n' "$(grep '^pa|scenario=PA8|finalizerCount=' "$out" | tail -n 1)"
  exit 0
}

# --- PA10: the public Shared-to-Pinned cancellation request ---------------------------------------
# One temporary native caller on the public pinned group route. The handler runs a public awaitLeaf
# control first, then issues Pinned.cancelShared from worker 1 and observes .ok. A parked lane-2
# waiter measures pinnedBroadcasts: the control's foreign delivery is 1; the cancellation's target
# delivery is one foreign owner-lane wake, the product invariant of a Shared cancellation request.

pa10_source() {
  local dir="$1"
  cat >"$dir/PinnedApiPA10.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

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

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def leafTag : Runtime.PinnedConn.LeafResult Nat → String
  | .value _ => "value"
  | .error _ => "error"
  | .abort _ => "abort"

private def leafValueText : Runtime.PinnedConn.LeafResult Nat → String
  | .value v => s!"value:{v}"
  | .error _ => "error"
  | .abort _ => "abort"

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def setOptNat (cell : Std.Mutex (Option Nat)) (v : Option Nat) : IO Unit := do
  cell.atomically do set v

private def pinnedLen (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  match s.pinned[i]? with
  | some l => l.length
  | none => 0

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

private def reportSharedIO (act : IO String) : Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      say (← act)
      k () ctx⟩)

private def waitShared (ev : Event) : Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      Event.wait ev
      k () ctx⟩)

private def crossToWorker (e : Sched.Executor LeanIn.Task.Item 256) (worker : Nat)
    (gate : Event) (ctxCell : Std.Mutex (Option Nat)) :
    Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      e.pushPinnedRaw worker (LeanIn.Task.Item.ofDeferred ctx (fun ctx' => do
        ctxCell.atomically do set ctx'.worker?
        Event.wait gate
        k () ctx'))⟩)

private def fakeClock (cancelCallbacks : Std.Mutex Nat) : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ onCancel => do
      return (do
        cancelCallbacks.atomically do modify (fun n => n + 1)
        onCancel)
  , swept := false }

private def waitParked (e : Sched.Executor LeanIn.Task.Item 256) (baseline : Nat) : IO Unit := do
  let rec go (fuel : Nat) : IO Unit := do
    let s ← e.snapshot
    if s.parked > baseline then pure ()
    else if fuel == 0 then
      throw (IO.userError "PA10: the lane-2 waiter did not park before the bounded probe ended")
    else do
      IO.sleep 5
      go (fuel - 1)
  go 4000

private def runCase : IO UInt32 := do
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks1 ← Runtime.Hooks.new
  let addr1Cell ← Std.Mutex.new (none : Option String)
  let addr1Ev ← Event.new
  let controlRegisteredEv ← Event.new
  let controlFiredEv ← Event.new
  let controlDoneEv ← Event.new
  let queueSavedEv ← Event.new
  let queueDoneEv ← Event.new
  let queueReleaseEv ← Event.new
  let queueADoneEv ← Event.new
  let queueBDoneEv ← Event.new
  let targetReadyEv ← Event.new
  let ownerReparkedEv ← Event.new
  let fireTargetGate ← Event.new
  let cleanupRegisteredEv ← Event.new
  let cleanupFiredEv ← Event.new
  let cleanupDoneEv ← Event.new
  let settledEv ← Event.new
  let heldEv ← Event.new
  let holdReleaseEv ← Event.new
  let holdDoneEv ← Event.new
  let firstIssuedEv ← Event.new
  let lateIssuedEv ← Event.new
  let lateGoEv ← Event.new
  let e2DoneEv ← Event.new
  let addr2Ev ← Event.new
  let ownerWorkerCell ← Std.Mutex.new (none : Option Nat)
  let controlWorkerCell ← Std.Mutex.new (none : Option Nat)
  let controlTagCell ← Std.Mutex.new (none : Option String)
  let requestWorkerCell ← Std.Mutex.new (none : Option Nat)
  let queueControlDeltaCell ← Std.Mutex.new (0 : Nat)
  let firstCancelCell ← Std.Mutex.new (none : Option String)
  let lateCancelCell ← Std.Mutex.new (none : Option String)
  let unavailableCell ← Std.Mutex.new (none : Option String)
  let freshValueCell ← Std.Mutex.new (none : Option String)
  let childOutcomeCell ← Std.Mutex.new (none : Option String)
  let finalizerCount ← Std.Mutex.new (0 : Nat)
  let settlementCount ← Std.Mutex.new (0 : Nat)
  let cancelCallbacks ← Std.Mutex.new (0 : Nat)
  let idempotentDeltaCell ← Std.Mutex.new (0 : Nat)
  let staleDeltaCell ← Std.Mutex.new (0 : Nat)
  let taskCell ← IO.mkRef (none : Option (Runtime.PinnedTask Unit))
  let queueSavedCell ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Nat → IO Unit))
  let leafCb ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Nat → IO Unit))
  let leafCleanupCb ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Nat → IO Unit))
  let announce1 : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addr1Cell.atomically do set (some (addrText addr))
    Event.signal addr1Ev
  let body1 : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let otid ← ownerIO pc tidNow
    let otids ← ownerIO pc (metricTids e1)
    ownerIO pc (setOptNat ownerWorkerCell (workerOf otids otid))
    -- Foreign awaitLeaf control, fired and fully drained first.
    let register : (Runtime.PinnedConn.LeafResult Nat → IO Unit) → IO Unit := fun cb => do
      leafCb.atomically do set (some cb)
      Event.signal controlRegisteredEv
    let control ← Runtime.PinnedConn.awaitLeaf pc register
    let rtid ← ownerIO pc tidNow
    let rtids ← ownerIO pc (metricTids e1)
    ownerIO pc (do
      setOptNat controlWorkerCell (workerOf rtids rtid)
      controlTagCell.atomically do set (some (leafTag control))
      Event.signal controlDoneEv)
    -- Owner-queue detector positive control: one saved completion is invoked inside an owner action.
    let _ ← Runtime.Pinned.spawn (do
      let _ ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
        queueSavedCell.atomically do set (some resume)
        Event.signal queueSavedEv)
      ownerIO pc (Event.signal queueADoneEv))
    let _ ← Runtime.Pinned.awaitShared (waitShared queueSavedEv)
    let _ ← Runtime.Pinned.spawn (do
      let _ ← Runtime.PinnedConn.awaitLeaf pc (fun resumeB => do
        let before ← e1.snapshot
        match (← queueSavedCell.atomically do pure (← get)) with
        | some r => r (.value 7)
        | none   => pure ()
        let after ← e1.snapshot
        queueControlDeltaCell.atomically do
          set (pinnedLen after 0 - pinnedLen before 0)
        Event.signal queueDoneEv
        Event.wait queueReleaseEv
        resumeB (.value 9))
      ownerIO pc (Event.signal queueBDoneEv))
    -- Target child: parks on the deterministic fake clock and counts cancellation/finalizer/settlement.
    let target : Runtime.Pinned Unit := Runtime.Pinned.finally
      (do
        let r ← Runtime.Pinned.handle (Runtime.Pinned.sleep (fakeClock cancelCallbacks) 1000)
          (fun err => pure (Except.error err))
        ownerIO pc (childOutcomeCell.atomically do
          set (some (match r with
            | .ok _ => "ok"
            | .error _ => "error")))
        match r with
        | .ok _ => pure ()
        | .error err => throw err)
      (ownerIO pc (do
        finalizerCount.atomically do modify (fun n => n + 1)
        settlementCount.atomically do modify (fun n => n + 1)
        Event.signal settledEv))
    let task ← Runtime.Pinned.spawn target
    ownerIO pc (taskCell.set (some task))
    ownerIO pc (Event.signal targetReadyEv)
    -- First request: exactly one pending cancelShared from worker 1.
    let gate ← ownerIO pc Event.new
    let backGate ← ownerIO pc Event.new
    let backCtxCell ← ownerIO pc (Std.Mutex.new (none : Option Nat))
    let _ ← Runtime.Pinned.spawn (ownerIO pc (do
      Event.signal gate
      Event.signal ownerReparkedEv))
    let _ ← Runtime.Pinned.awaitShared (crossToWorker e1 1 gate requestWorkerCell)
    let _ ← Runtime.Pinned.awaitShared (waitShared fireTargetGate)
    let first ← Runtime.Pinned.awaitShared
      (Runtime.Pinned.cancelShared task (IO.userError "PA10: cancel the target"))
    let firstText := match first with
      | .ok () => "ok"
      | .error _ => "error"
    let _ ← Runtime.Pinned.awaitShared (reportSharedIO (do
      firstCancelCell.atomically do set (some firstText)
      Event.signal firstIssuedEv))
    -- Back to owner for the cleanup wake.
    let _ ← Runtime.Pinned.awaitShared (reportSharedIO (do
      Event.signal backGate
      pure ""))
    let _ ← Runtime.Pinned.awaitShared (crossToWorker e1 0 backGate backCtxCell)
    let _ ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      leafCleanupCb.atomically do set (some resume)
      Event.signal cleanupRegisteredEv)
    ownerIO pc (Event.signal cleanupDoneEv)
    -- Wait for the first child settlement, then hold owner 0 in a public awaitLeaf gate.
    let _ ← Runtime.Pinned.awaitShared (waitShared settledEv)
    let secondGate ← ownerIO pc Event.new
    let lateCtxCell ← ownerIO pc (Std.Mutex.new (none : Option Nat))
    let _ ← Runtime.Pinned.spawn (do
      let _ ← Runtime.PinnedConn.awaitLeaf pc (fun resumeHold => do
        Event.signal secondGate
        Event.signal heldEv
        Event.wait holdReleaseEv
        resumeHold (.value 11))
      ownerIO pc (Event.signal holdDoneEv))
    -- Second cross to worker 1: the terminal no-op while owner 0 is held.
    let _ ← Runtime.Pinned.awaitShared (crossToWorker e1 1 secondGate lateCtxCell)
    let _ ← Runtime.Pinned.awaitShared (waitShared lateGoEv)
    let late ← Runtime.Pinned.awaitShared
      (Runtime.Pinned.cancelShared task (IO.userError "PA10: terminal no-op"))
    let lateText := match late with
      | .ok () => "ok"
      | .error _ => "error"
    let _ ← Runtime.Pinned.awaitShared (reportSharedIO (do
      lateCancelCell.atomically do set (some lateText)
      Event.signal lateIssuedEv))
    let _ ← Runtime.Pinned.awaitShared (waitShared holdDoneEv)
  let server1 ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e1 hooks1 2 (Runtime.loopback 0) (some 1) true
      announce1 body1
    match outcome with
    | .ok () => say "pa|scenario=PA10|server1=ok"
    | .error err => say s!"pa|scenario=PA10|server1=error|message={toString err}")
    _root_.Task.Priority.dedicated
  Event.wait addr1Ev
  let addr1 ← addr1Cell.atomically do pure (← get)
  say s!"pa|scenario=PA10|ready={addr1.getD "127.0.0.1:0"}"
  -- Control: foreign awaitLeaf.
  Event.wait controlRegisteredEv
  let controlBase ← e1.snapshot
  let controlLaneStarted ← Event.new
  let controlLane ← IO.asTask (do
      Event.signal controlLaneStarted
      let _ ← e1.park 2
      pure ()) _root_.Task.Priority.dedicated
  Event.wait controlLaneStarted
  waitParked e1 controlBase.parked
  let controlBefore ← e1.snapshot
  e1.pushPinnedRaw 1 (LeanIn.Task.Item.ofAction (do
    match (← leafCb.atomically do pure (← get)) with
    | some f => f (.value 7)
    | none   => pure ()
    Event.signal controlFiredEv))
  Event.wait controlFiredEv
  let controlAfter ← e1.snapshot
  let controlDelta := controlAfter.pinnedBroadcasts - controlBefore.pinnedBroadcasts
  Event.wait controlDoneEv
  let _ ← e1.takeFor 2
  match ← IO.wait controlLane with
  | .ok () => pure ()
  | .error err => throw err
  -- Owner-queue positive control: wait for the in-owner read, release, drain, baseline.
  Event.wait queueDoneEv
  Event.signal queueReleaseEv
  Event.wait queueADoneEv
  Event.wait queueBDoneEv
  let queueBaseline := pinnedLen (← e1.snapshot) 0
  let queueControlDelta ← queueControlDeltaCell.atomically do pure (← get)
  -- Target: one pending request while the owner is parked.
  Event.wait targetReadyEv
  let targetBase ← e1.snapshot
  let targetLaneStarted ← Event.new
  let targetLane ← IO.asTask (do
      Event.signal targetLaneStarted
      let _ ← e1.park 2
      pure ()) _root_.Task.Priority.dedicated
  Event.wait targetLaneStarted
  waitParked e1 targetBase.parked
  Event.wait ownerReparkedEv
  let targetBefore ← e1.snapshot
  Event.signal fireTargetGate
  Event.wait firstIssuedEv
  let targetAfter ← e1.snapshot
  let targetDelta := targetAfter.pinnedBroadcasts - targetBefore.pinnedBroadcasts
  -- Cleanup wake: separate public awaitLeaf.
  Event.wait cleanupRegisteredEv
  let cleanupBase ← e1.snapshot
  let cleanupLaneStarted ← Event.new
  let cleanupLane ← IO.asTask (do
      Event.signal cleanupLaneStarted
      let _ ← e1.park 2
      pure ()) _root_.Task.Priority.dedicated
  Event.wait cleanupLaneStarted
  waitParked e1 cleanupBase.parked
  let cleanupBefore ← e1.snapshot
  e1.pushPinnedRaw 1 (LeanIn.Task.Item.ofAction (do
    match (← leafCleanupCb.atomically do pure (← get)) with
    | some f => f (.value 9)
    | none   => pure ()
    Event.signal cleanupFiredEv))
  Event.wait cleanupFiredEv
  let cleanupAfter ← e1.snapshot
  let cleanupDelta := cleanupAfter.pinnedBroadcasts - cleanupBefore.pinnedBroadcasts
  Event.wait cleanupDoneEv
  let _ ← e1.takeFor 2
  e1.pushPinnedRaw 2 (LeanIn.Task.Item.ofAction (pure ()))
  let _ ← e1.takeFor 2
  match ← IO.wait cleanupLane with
  | .ok () => pure ()
  | .error err => throw err
  Event.wait settledEv
  -- Terminal no-op while owner 0 is held inside the still-open first route.
  Event.wait heldEv
  let idemBefore ← e1.snapshot
  Event.signal lateGoEv
  Event.wait lateIssuedEv
  let idemAfter ← e1.snapshot
  let idempotentQueueDelta := pinnedLen idemAfter 0 - pinnedLen idemBefore 0
  idempotentDeltaCell.atomically do set idempotentQueueDelta
  Event.signal holdReleaseEv
  Event.wait holdDoneEv
  match ← IO.wait server1 with
  | .ok () => pure ()
  | .error err => throw err
  -- Second public route: stale .error, old queue unchanged, and fresh value 42.
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks2 ← Runtime.Hooks.new
  let addr2Cell ← Std.Mutex.new (none : Option String)
  let announce2 : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addr2Cell.atomically do set (some (addrText addr))
    Event.signal addr2Ev
  let body2 : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let oldBefore ← ownerIO pc (e1.snapshot)
    let stale? ← ownerIO pc (taskCell.get)
    match stale? with
    | none => ownerIO pc (unavailableCell.atomically do set (some "none"))
    | some task =>
        let r ← Runtime.Pinned.awaitShared
          (Runtime.Pinned.cancelShared task (IO.userError "PA10: stale route"))
        let txt := match r with
          | .ok () => "ok"
          | .error _ => "error"
        ownerIO pc (unavailableCell.atomically do set (some txt))
    let oldAfter ← ownerIO pc (e1.snapshot)
    staleDeltaCell.atomically do
      set (pinnedLen oldAfter 0 - pinnedLen oldBefore 0)
    let fresh ← Runtime.Pinned.spawn (Runtime.Pinned.ret (42 : Nat))
    let v ← Runtime.Pinned.await fresh
    ownerIO pc (freshValueCell.atomically do set (some s!"value:{v}"))
    ownerIO pc (Event.signal e2DoneEv)
  let server2 ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e2 hooks2 2 (Runtime.loopback 0) (some 1) true
      announce2 body2
    match outcome with
    | .ok () => say "pa|scenario=PA10|server2=ok"
    | .error err => say s!"pa|scenario=PA10|server2=error|message={toString err}")
    _root_.Task.Priority.dedicated
  Event.wait addr2Ev
  let addr2 ← addr2Cell.atomically do pure (← get)
  say s!"pa|scenario=PA10|ready={addr2.getD "127.0.0.1:0"}"
  Event.wait e2DoneEv
  match ← IO.wait server2 with
  | .ok () => pure ()
  | .error err => throw err
  Runtime.Io.stop
  let ownerW ← ownerWorkerCell.atomically do pure (← get)
  let controlW ← controlWorkerCell.atomically do pure (← get)
  let controlTag ← controlTagCell.atomically do pure (← get)
  let requestW ← requestWorkerCell.atomically do pure (← get)
  let firstCancel ← firstCancelCell.atomically do pure (← get)
  let lateCancel ← lateCancelCell.atomically do pure (← get)
  let unavailable ← unavailableCell.atomically do pure (← get)
  let freshValue ← freshValueCell.atomically do pure (← get)
  let childOutcome ← childOutcomeCell.atomically do pure (← get)
  let finishers ← finalizerCount.atomically do pure (← get)
  let settlements ← settlementCount.atomically do pure (← get)
  let callbacks ← cancelCallbacks.atomically do pure (← get)
  let idemDelta ← idempotentDeltaCell.atomically do pure (← get)
  let staleDelta ← staleDeltaCell.atomically do pure (← get)
  say s!"pa|scenario=PA10|ownerWorker={natText ownerW}|controlWorker={natText controlW}|controlTag={controlTag.getD "none"}|controlDelta={controlDelta}|requestWorker={natText requestW}|ownerQueueControlDelta={queueControlDelta}|queueBaseline={queueBaseline}|firstCancelResult={firstCancel.getD "none"}|lateCancelResult={lateCancel.getD "none"}|idempotentQueueDelta={idemDelta}|cleanupDelta={cleanupDelta}|cancelCallbacks={callbacks}|finalizerCount={finishers}|settlementCount={settlements}|childOutcome={childOutcome.getD "none"}|unavailableRouteResult={unavailable.getD "none"}|staleOwnerQueueDelta={staleDelta}|freshRouteControl={freshValue.getD "none"}|targetDelta={targetDelta}"
  return 0

public def main (_args : List String) : IO UInt32 := runCase

LEAN
}

build_pa10_probe() {
  probe_pa10="$tmp/probe-pa10"
  lake env lean --stdin -c "$tmp/probe-pa10.c" <"$tmp/PinnedApiPA10.lean" \
    >"$tmp/probe-pa10.lean.log" 2>&1 ||
    setup_error "the PA10 caller did not compile" "$(tail -n 40 "$tmp/probe-pa10.lean.log")"
  [ -s "$tmp/probe-pa10.c" ] ||
    setup_error "the PA10 caller produced no C output"
  lake env leanc -o "$probe_pa10" "$tmp/probe-pa10.c" "@$tmp/link.base" \
    >"$tmp/probe-pa10.link.log" 2>&1 ||
    setup_error "the PA10 caller did not link" "$(tail -n 40 "$tmp/probe-pa10.link.log")"
  [ -x "$probe_pa10" ] || setup_error "the PA10 caller was not produced"
}

check_pa10() {
  local out="$1" rec
  rec="$(grep '^pa|scenario=PA10|' "$out" | grep '|targetDelta=' | head -n 1)"
  if [ -z "$rec" ]; then
    setup_error "PA10 produced no complete record"
  fi
  local owner control ctrl_delta target request queue baseline first late idem cleanup callbacks finishers settlements child unavailable stale fresh control_tag
  owner="$(field "$rec" ownerWorker)"
  control="$(field "$rec" controlWorker)"
  control_tag="$(field "$rec" controlTag)"
  ctrl_delta="$(field "$rec" controlDelta)"
  request="$(field "$rec" requestWorker)"
  queue="$(field "$rec" ownerQueueControlDelta)"
  baseline="$(field "$rec" queueBaseline)"
  first="$(field "$rec" firstCancelResult)"
  late="$(field "$rec" lateCancelResult)"
  idem="$(field "$rec" idempotentQueueDelta)"
  cleanup="$(field "$rec" cleanupDelta)"
  callbacks="$(field "$rec" cancelCallbacks)"
  finishers="$(field "$rec" finalizerCount)"
  settlements="$(field "$rec" settlementCount)"
  child="$(field "$rec" childOutcome)"
  unavailable="$(field "$rec" unavailableRouteResult)"
  stale="$(field "$rec" staleOwnerQueueDelta)"
  fresh="$(field "$rec" freshRouteControl)"
  target="$(field "$rec" targetDelta)"
  for pair in "ownerWorker:$owner" "controlWorker:$control" "controlDelta:$ctrl_delta" \
              "requestWorker:$request" "ownerQueueControlDelta:$queue" "queueBaseline:$baseline" \
              "idempotentQueueDelta:$idem" "cleanupDelta:$cleanup" \
              "cancelCallbacks:$callbacks" "finalizerCount:$finishers" \
              "settlementCount:$settlements" "staleOwnerQueueDelta:$stale" \
              "targetDelta:$target"; do
    case "${pair#*:}" in
      '' | *[!0-9]*)
        setup_error "PA10 control ${pair%%:*} is not numeric" "$rec" ;;
    esac
  done
  if [ "$control_tag" != "value" ]; then
    setup_error "PA10 controlTag is $control_tag, not value" "$rec"
  fi
  if [ "$owner" != "0" ] || [ "$control" != "0" ] || [ "$request" != "1" ]; then
    setup_error "PA10 worker controls owner=$owner control=$control request=$request" "$rec"
  fi
  if [ "$queue" != "1" ]; then
    setup_error "PA10 ownerQueueControlDelta is $queue, not 1" "$rec"
  fi
  if [ "$baseline" != "0" ]; then
    setup_error "PA10 queueBaseline is $baseline, not 0" "$rec"
  fi
  if [ "$ctrl_delta" != "1" ]; then
    setup_error "PA10 controlDelta is $ctrl_delta, not 1" "$rec"
  fi
  if [ "$first" != "ok" ]; then
    setup_error "PA10 firstCancelResult is $first, not .ok" "$rec"
  fi
  if [ "$cleanup" != "1" ]; then
    setup_error "PA10 cleanupDelta is $cleanup, not 1" "$rec"
  fi
  if [ "$late" != "ok" ]; then
    setup_error "PA10 lateCancelResult is $late, not the terminal no-op .ok" "$rec"
  fi
  if [ "$idem" != "0" ]; then
    setup_error "PA10 idempotentQueueDelta is $idem, not 0" "$rec"
  fi
  if [ "$callbacks" != "1" ] || [ "$finishers" != "1" ] || [ "$settlements" != "1" ]; then
    setup_error "PA10 counts callbacks=$callbacks finalizers=$finishers settlements=$settlements, not 1/1/1" "$rec"
  fi
  if [ "$child" != "error" ]; then
    setup_error "PA10 childOutcome is $child, not error" "$rec"
  fi
  if [ "$unavailable" != "error" ]; then
    setup_error "PA10 unavailableRouteResult is $unavailable, not .error" "$rec"
  fi
  if [ "$stale" != "0" ]; then
    setup_error "PA10 staleOwnerQueueDelta is $stale, not 0" "$rec"
  fi
  if [ "$fresh" != "value:42" ]; then
    setup_error "PA10 freshRouteControl is $fresh, not value:42" "$rec"
  fi
  case "$target" in
    0 | 1) ;;
    *) setup_error "PA10 targetDelta is $target, neither 0 nor 1" "$rec" ;;
  esac
  if [ "$target" = "0" ]; then
    printf 'PA10 Then failed — targetDelta=0, not exactly one foreign owner-lane wake\n' >&2
    return 1
  fi
  return 0
}

connect_once() {
  local port="$1"
  timeout 120 python3 - "$port" <<'PY2'
import socket
import sys

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
sock.close()
print("client|connected=1")
PY2
}

run_pa10_scenario() {
  local bin="$1" out="$2"
  local pid rc addr port attempt n phase
  : >"$out"
  timeout "$watchdog" "$bin" >"$out" 2>&1 &
  pid=$!
  for phase in 1 2; do
    addr=""
    for attempt in $(seq 1 1200); do
      n="$(grep -c '^pa|scenario=PA10|ready=' "$out" || true)"
      if [ "${n:-0}" -ge "$phase" ]; then
        addr="$(grep '^pa|scenario=PA10|ready=' "$out" | sed -n "${phase}p" | sed 's/.*ready=//')"
        break
      fi
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.02
    done
    if [ -z "$addr" ]; then
      wait "$pid" 2>/dev/null || true
      setup_error "PA10 phase $phase did not announce a loopback address" "$(tail -n 20 "$out")"
    fi
    port="${addr##*:}"
    is_nat "$port" || setup_error "PA10 phase $phase announced a malformed address" "$addr"
    if ! connect_once "$port" >"$tmp/client-PA10-$phase.out" 2>&1; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      setup_error "PA10 phase $phase loopback client did not execute" \
        "$(tail -n 20 "$tmp/client-PA10-$phase.out")"
    fi
  done
  wait "$pid"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "the PA10 caller exited $rc" "$(tail -n 20 "$out")"
  fi
}

pa10_run() {
  local tmp out
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-api-pa10.XXXXXX")" || {
    setup_error "cannot create a scratch directory"
  }
  trap 'rm -rf "$tmp"' EXIT
  timeout "$build_watchdog" lake build LeanIn.Runtime.Net >"$tmp/build.out" 2>&1 ||
    setup_error "LeanIn.Runtime.Net did not build; the PA10 caller never reached its assertion" \
      "$(tail -n 40 "$tmp/build.out")"
  pa10_source "$tmp"
  prepare_link
  build_pa10_probe
  out="$tmp/green-PA10.out"
  run_pa10_scenario "$probe_pa10" "$out"
  check_pa10 "$out" || exit 1
  printf 'PA10 Then holds — %s\n' "$(grep '^pa|scenario=PA10|' "$out" | tail -n 1)"
  exit 0
}

# --- PA9-state: mapState carries state across two public reads ------------------------------------
# Two local-loopback driver phases in one caller: the pinned route through `Server.serveConnStream`
# and the authorized Shared route through `SharedStreamHandler`/`serveConnStreamShared`. Each handler
# applies a same-effect Nat mapState that appends its prior state, then reads twice with `recv r 1`.
# The client sends body `ab`, so the response must be `a0b1` in both phases.

pa9state_source() {
  local dir="$1"
  cat >"$dir/PinnedApiPA9State.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Http.Server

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

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def fakeClock : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => pure (pure ())
  , swept := false }

private def transform (s : Nat) (chunk : ByteArray) : Nat × ByteArray :=
  (s + 1, chunk ++ toString s)

private def pinnedHandler : LeanIn.Http.Server.StreamHandler := fun _ r w => do
  w.start { status := 200, reason := "OK", headers := #[("Content-Length", "4")] }
  let r ← LeanIn.Http.Server.BodyReader.mapState (σ := Nat) r
    (fun s chunk => pure (transform s chunk)) 0
  let first ← LeanIn.Http.Server.BodyReader.recv r 1
  let second ← LeanIn.Http.Server.BodyReader.recv r 1
  w.write ((first.getD .empty) ++ (second.getD .empty))
  w.finish

private def sharedHandler : LeanIn.Http.Server.SharedStreamHandler := fun _ r w => do
  w.start { status := 200, reason := "OK", headers := #[("Content-Length", "4")] }
  let r ← LeanIn.Http.Server.BodyReader.mapState (σ := Nat) r
    (fun s chunk => pure (transform s chunk)) 0
  let first ← LeanIn.Http.Server.BodyReader.recv r 1
  let second ← LeanIn.Http.Server.BodyReader.recv r 1
  w.write ((first.getD .empty) ++ (second.getD .empty))
  w.finish

private def runPinned : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let cfg : LeanIn.Http.Server.Config := { clock := fakeClock, continuePolicy := .application }
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc =>
    LeanIn.Http.Server.HttpM.toRoute
      (LeanIn.Http.Server.serveConnStream cfg pc pinnedHandler)
  let server ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
      (fun addr _ => do
        addrCell.atomically do set (some (addrText addr))
        Event.signal addrEv) body
    match outcome with
    | .ok () => say "pa|scenario=PA9-state|effect=pinned|server=ok"
    | .error err => say s!"pa|scenario=PA9-state|effect=pinned|server=error|message={toString err}")
    _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← addrCell.atomically do pure (← get)
  say s!"pa|scenario=PA9-state|ready={addr.getD "127.0.0.1:0"}"
  match ← IO.wait server with
  | .ok () => say "pa|scenario=PA9-state|effect=pinned|done=1"
  | .error err => say s!"pa|scenario=PA9-state|effect=pinned|taskError|message={toString err}"

private def runShared : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let cfg : LeanIn.Http.Server.Config := { clock := fakeClock, continuePolicy := .application }
  let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
    LeanIn.Http.Server.serveConnStreamShared cfg c sharedHandler
  let server ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriersShared e hooks 2 (Runtime.loopback 0) (some 1) true
      (fun addr _ => do
        addrCell.atomically do set (some (addrText addr))
        Event.signal addrEv) body
    match outcome with
    | .ok () => say "pa|scenario=PA9-state|effect=shared|server=ok"
    | .error err => say s!"pa|scenario=PA9-state|effect=shared|server=error|message={toString err}")
    _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← addrCell.atomically do pure (← get)
  say s!"pa|scenario=PA9-state|ready={addr.getD "127.0.0.1:0"}"
  match ← IO.wait server with
  | .ok () => say "pa|scenario=PA9-state|effect=shared|done=1"
  | .error err => say s!"pa|scenario=PA9-state|effect=shared|taskError|message={toString err}"

public def main (_args : List String) : IO UInt32 := do
  runPinned
  runShared
  Runtime.Io.stop
  return 0
LEAN
}

pa9state_run() {
  local tmp out phase addr port attempt pid rc n body index
  local -A pa9state_body=()
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-api-pa9state.XXXXXX")" || {
    setup_error "cannot create a scratch directory"
  }
  trap 'rm -rf "$tmp"' EXIT
  timeout "$build_watchdog" lake build LeanIn.Http.Server LeanIn.Http.StdHandler \
    LeanIn.Runtime.Net >"$tmp/build.out" 2>&1 ||
    setup_error "the PA9-state modules did not build; the routes never reached their assertion" \
      "$(tail -n 40 "$tmp/build.out")"
  pa9state_source "$tmp"
  prepare_http_link
  probe_pa9state="$tmp/probe-pa9state"
  lake env lean --stdin -c "$tmp/probe-pa9state.c" <"$tmp/PinnedApiPA9State.lean" \
    >"$tmp/probe-pa9state.lean.log" 2>&1 ||
    setup_error "the PA9-state caller did not compile" "$(tail -n 40 "$tmp/probe-pa9state.lean.log")"
  [ -s "$tmp/probe-pa9state.c" ] ||
    setup_error "the PA9-state caller produced no C output"
  lake env leanc -o "$probe_pa9state" "$tmp/probe-pa9state.c" \
    "$repo_root/.lake/build/ir/LeanIn/Http/Server.c" \
    "@$tmp/link.http" >"$tmp/probe-pa9state.link.log" 2>&1 ||
    setup_error "the PA9-state caller did not link" "$(tail -n 40 "$tmp/probe-pa9state.link.log")"
  [ -x "$probe_pa9state" ] || setup_error "the PA9-state caller was not produced"

  out="$tmp/pa9state.out"
  : >"$out"
  timeout "$watchdog" "$probe_pa9state" >"$out" 2>&1 &
  pid=$!
  index=0
  for phase in pinned shared; do
    index=$((index + 1))
    addr=""
    for attempt in $(seq 1 1200); do
      n="$(grep -c '^pa|scenario=PA9-state|ready=' "$out" || true)"
      if [ "${n:-0}" -ge "$index" ]; then
        addr="$(grep '^pa|scenario=PA9-state|ready=' "$out" | sed -n "${index}p" | sed 's/.*ready=//')"
        break
      fi
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.02
    done
    if [ -z "$addr" ]; then
      wait "$pid" 2>/dev/null || true
      setup_error "the PA9-state $phase phase did not announce a loopback address" \
        "$(tail -n 20 "$out")"
    fi
    port="${addr##*:}"
    is_nat "$port" || setup_error "the PA9-state $phase phase announced a malformed address" "$addr"
    if ! timeout 120 python3 - "$port" "$phase" >"$tmp/client-$phase.out" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
phase = sys.argv[2]
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
sock.settimeout(60)
sock.sendall(b"POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\nConnection: close\r\n\r\nab")
data = b""
try:
    while True:
        try:
            chunk = sock.recv(4096)
        except OSError:
            break
        if not chunk:
            break
        data += chunk
finally:
    sock.close()
_head, _sep, body = data.partition(b"\r\n\r\n")
print("PA9-state|%s|body=%s" % (phase, body.decode("latin-1")))
PY
    then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      setup_error "the PA9-state $phase loopback client did not execute" \
        "$(tail -n 20 "$tmp/client-$phase.out")"
    fi
    n="$(grep -c "^PA9-state|$phase|body=" "$tmp/client-$phase.out" || true)"
    if [ "${n:-0}" -ne 1 ]; then
      setup_error "the PA9-state $phase client produced no complete response record" \
        "$(tail -n 20 "$tmp/client-$phase.out")"
    fi
    body="$(sed -n "s/^PA9-state|$phase|body=//p" "$tmp/client-$phase.out")"
    pa9state_body[$phase]="$body"
  done
  wait "$pid"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "the PA9-state caller exited $rc" "$(tail -n 20 "$out")"
  fi
  n="$(grep -c '^pa|scenario=PA9-state|effect=.*|done=1$' "$out" || true)"
  if [ "${n:-0}" -ne 2 ]; then
    setup_error "the PA9-state caller did not report both route completions" "$(tail -n 20 "$out")"
  fi
  for phase in pinned shared; do
    if [ "${pa9state_body[$phase]:-}" != "a0b1" ]; then
      printf 'PA9-state Then failed — the %s route response body is "%s", not "a0b1"\n' \
        "$phase" "${pa9state_body[$phase]:-}" >&2
      return 1
    fi
  done
  printf 'PA9-state Then holds — the pinned and Shared routes each returned a0b1\n'
  exit 0
}

# SCR1 — a sleep cancelled by its scope reports the sleep-specific abort.
#
# The target is started from the scope callback with the public `VM.withScope`,
# `VM.runAsyncScoped`, `VM.requestScope` and `VM.sleep` operations. Its clock is an in-memory fake
# whose `scheduleCancel` queues the timer, returns a retirement action and starts a worker that
# dequeues the timer and stops before asking whether the timer's token is set. The retirement action
# models the pending timer: while the timer is still queued it removes it and runs the same token
# selection, so a cancellation that publishes the token first runs `onCancel`; once the worker has
# dequeued the timer, retirement is a no-op and the worker's gated selection decides. A test-owned
# `Scope.addWait` blocker is registered ahead of the timer's retirement, so `Scope.cancelNow`
# publishes the scope token and parks in the blocker without reaching the timer's retirement. Once the
# blocker signals entry, the worker's gated selection is released; the worker selects from the timer's
# own cancellation token, and its branch and result are recorded. The blocker stays closed until the
# target outcome is read: it orders the timer's retirement behind that read, but it does not itself
# guarantee the target timer token is unset, because an implementation that ties the timer token to
# scope cancellation may publish it first.
#
# The queued-cancel control cancels the scope while the timer is still queued, before the worker is
# released to dequeue it: the retirement removes the pending timer and its token selection sees the
# published token, so it runs `onCancel` and the detector must see the exact sleep-specific reason.
# The released worker then finds no timer and exits normally. The no-cancel control dequeues the timer
# with nothing cancelled, so the worker's selection sees the token unset and runs `fire`, and that
# `control-nocancel` invocation's own record reports `ok`, not the target's.
#
# Usage, from the repository root:
#   nix develop -c bash tests/pinned-api-contract.sh SCR1
#
# Exit status: 0 the scenario and its controls hold; 1 the scenario's own Then does not hold;
# 2 a setup error before the assertion, including a control that does not hold.

scenario="${1:-}"
case "$scenario" in
PA9|"") ;;
SCR1)
  scr1_tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-api-scr1.XXXXXX")" || {
    printf 'setup error: cannot create a scratch directory\n' >&2
    exit 2
  }
  trap 'rm -rf "$scr1_tmp"' EXIT

  if ! lake build LeanIn.Runtime.VM >"$scr1_tmp/build.out" 2>&1; then
    setup_error "LeanIn.Runtime.VM did not build; the SCR1 driver never reached its assertion" \
      "$(cat "$scr1_tmp/build.out")"
  fi

  cat >"$scr1_tmp/scr1-driver.lean" <<'LEAN'
import LeanIn.Runtime.VM

open LeanIn.Runtime

namespace PinnedApiSCR1

structure Timer where
  id : Nat
  cancel : LeanIn.Task.Cancel
  fire : IO Unit
  onCancel : IO Unit

structure Gate where
  start : IO.Promise Unit
  tokenGate : IO.Promise Unit
  dequeued : IO.Promise Unit
  branch : IO.Ref (Option String)
  worker : IO.Ref (Option (_root_.Task (Except IO.Error Unit)))
  nextId : IO.Ref Nat

def newGate : IO Gate := do
  let start ← IO.Promise.new (α := Unit)
  let tokenGate ← IO.Promise.new (α := Unit)
  let dequeued ← IO.Promise.new (α := Unit)
  let branch ← IO.mkRef (none : Option String)
  let worker ← IO.mkRef (none : Option (_root_.Task (Except IO.Error Unit)))
  let nextId ← IO.mkRef (0 : Nat)
  return {
    start := start,
    tokenGate := tokenGate,
    dequeued := dequeued,
    branch := branch,
    worker := worker,
    nextId := nextId
  }

/-- The selection a queued timer runs from its own token, as the harness clock's stored callback
does: a retirement that removes a still-pending timer runs it on the thread that invokes retirement. -/
def selectTimer (gate : Gate) (t : Timer) : IO Unit := do
  if ← LeanIn.Task.Cancel.isSet t.cancel then
    gate.branch.set (some "onCancel")
    t.onCancel
  else
    gate.branch.set (some "fire")
    t.fire

/-- A deterministic in-memory clock. `scheduleCancel` queues the timer with an identity and starts one
worker that waits for the run's dequeue signal, takes that timer, reports the dequeue, stops before
the token selection, and then runs `selectTimer` from the timer's token. The returned retirement action
models the pending timer: called while that timer is still queued, it removes it and runs the same
selection; called after the worker has dequeued it, it is a no-op. The fake reads no live clock, a
network service or a model, and touches no file. -/
def fakeClock (gate : Gate) (slot : Std.Mutex (List Timer)) : Clock :=
  { now := pure (0 : Nat)
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ cancel fire onCancel => do
      let id ← gate.nextId.modifyGet fun n => (n, n + 1)
      slot.atomically do
        let st ← get
        set (st ++ [{ id := id, cancel := cancel, fire := fire, onCancel := onCancel }])
      let task ← IO.asTask (do
        let _ ← IO.wait (IO.Promise.result? gate.start)
        let timer? ← slot.atomically do
          let st ← get
          let (hit, rest) := st.partition (fun t => t.id == id)
          set rest
          match hit with
          | [] => return none
          | t :: _ => return (some t)
        match timer? with
        | none => pure ()  -- retired while still queued; the worker has nothing to dequeue
        | some t => do
            IO.Promise.resolve () gate.dequeued
            let _ ← IO.wait (IO.Promise.result? gate.tokenGate)
            selectTimer gate t) _root_.Task.Priority.dedicated
      gate.worker.set (some task)
      return (do
        let taken ← slot.atomically do
          let st ← get
          let (hit, rest) := st.partition (fun t => t.id == id)
          set rest
          return hit
        for t in taken do selectTimer gate t)
  , swept := false }

def describe (o : Outcome Unit) : String × String :=
  match o with
  | .ok _ => ("ok", "-")
  | .error e => ("error", IO.Error.toString e)
  | .aborted e => ("aborted", IO.Error.toString e)

def emit (tag : String) (o : Outcome Unit) (branch : Option String) : IO Unit := do
  let (outcome, reason) := describe o
  let b := branch.getD "none"
  IO.println s!"SCR1|{tag}|outcome={outcome}|reason={reason}|branch={b}"

def joinWorker (gate : Gate) : IO Unit := do
  match ← gate.worker.get with
  | some t =>
      match ← IO.wait t with
      | .ok _ => pure ()
      | .error e => throw e
  | none => throw (IO.userError "SCR1: the fake clock never recorded its timer worker")

/-- Record the target's value before signalling its arrival, so the reader never observes the
signal without the value it belongs to. -/
def settle (cell : IO.Ref (Option (Outcome Unit))) (ready : IO.Promise Unit)
    (o : Outcome Unit) : IO Unit := do
  cell.set (some o)
  IO.Promise.resolve () ready

/-- Wait for the run's signal and return the value written before it. -/
def awaitOutcome (cell : IO.Ref (Option (Outcome Unit))) (ready : IO.Promise Unit) :
    IO (Outcome Unit) := do
  let _ ← IO.wait (IO.Promise.result? ready)
  match ← cell.get with
  | some o => return o
  | none => throw (IO.userError "SCR1: the invocation produced no outcome")

/-- The target race: the timer is dequeued, the cancellation is parked in a blocker ahead of the
timer's retirement, and the worker's token selection is released while that blocker is still closed. -/
def runTarget : IO Unit := do
  let gate ← newGate
  let slot ← Std.Mutex.new ([] : List Timer)
  let clock := fakeClock gate slot
  let resultCell ← IO.mkRef (none : Option (Outcome Unit))
  let resultReady ← IO.Promise.new (α := Unit)
  let blockerEntered ← IO.Promise.new (α := Unit)
  let blockerRelease ← IO.Promise.new (α := Unit)
  VM.run (VM.withScope (fun scope => do
      VM.runAsyncScoped scope (VM.requestScope (VM.sleep clock 1000))
        (settle resultCell resultReady)
      let _ ← Scope.addWait scope (do
        IO.Promise.resolve () blockerEntered
        let _ ← IO.wait (IO.Promise.result? blockerRelease))
      IO.Promise.resolve () gate.start
      let _ ← IO.wait (IO.Promise.result? gate.dequeued)
      let cancelTask ← IO.asTask (Scope.cancelNow scope) _root_.Task.Priority.dedicated
      let _ ← IO.wait (IO.Promise.result? blockerEntered)
      IO.Promise.resolve () gate.tokenGate
      let o ← awaitOutcome resultCell resultReady
      emit "target" o (← gate.branch.get)
      IO.Promise.resolve () blockerRelease
      match ← IO.wait cancelTask with
      | .ok _ => pure ()
      | .error e => throw e
      joinWorker gate)
    (VM.pure ()))

/-- The exact-reason detector's affirmative control: `Scope.cancelNow` runs while the timer is still
queued, so the fake's retirement removes it and its token selection runs `onCancel` before the worker
is released; the released worker then finds no timer and exits normally. -/
def runControlCancel : IO Unit := do
  let gate ← newGate
  let slot ← Std.Mutex.new ([] : List Timer)
  let clock := fakeClock gate slot
  let resultCell ← IO.mkRef (none : Option (Outcome Unit))
  let resultReady ← IO.Promise.new (α := Unit)
  VM.run (VM.withScope (fun scope => do
      VM.runAsyncScoped scope (VM.requestScope (VM.sleep clock 1000))
        (settle resultCell resultReady)
      -- Cancel while the timer is still queued: its retirement removes it and selects the
      -- published token, so `onCancel` runs before the worker is allowed to dequeue.
      Scope.cancelNow scope
      IO.Promise.resolve () gate.start
      let o ← awaitOutcome resultCell resultReady
      emit "control-cancel" o (← gate.branch.get)
      joinWorker gate)
    (VM.pure ()))

/-- The no-cancel control: nothing cancels the timer, so the worker's selection runs `fire` and the
sleep returns normally. -/
def runControlNoCancel : IO Unit := do
  let gate ← newGate
  let slot ← Std.Mutex.new ([] : List Timer)
  let clock := fakeClock gate slot
  let resultCell ← IO.mkRef (none : Option (Outcome Unit))
  let resultReady ← IO.Promise.new (α := Unit)
  VM.run (VM.withScope (fun scope => do
      VM.runAsyncScoped scope (VM.requestScope (VM.sleep clock 1000))
        (settle resultCell resultReady)
      IO.Promise.resolve () gate.start
      let _ ← IO.wait (IO.Promise.result? gate.dequeued)
      IO.Promise.resolve () gate.tokenGate
      let o ← awaitOutcome resultCell resultReady
      emit "control-nocancel" o (← gate.branch.get)
      joinWorker gate)
    (VM.pure ()))

end PinnedApiSCR1

def main : IO UInt32 := do
  PinnedApiSCR1.runTarget
  PinnedApiSCR1.runControlCancel
  PinnedApiSCR1.runControlNoCancel
  return 0
LEAN

  scr1_watchdog="${LEANIN_WATCHDOG:-300}"
  scr1_status=0
  timeout "$scr1_watchdog" lake env lean --run "$scr1_tmp/scr1-driver.lean" \
    >"$scr1_tmp/driver.out" 2>"$scr1_tmp/driver.err" || scr1_status=$?
  if [ "$scr1_status" -ne 0 ]; then
    if [ "$scr1_status" -eq 124 ]; then
      setup_error "the SCR1 driver did not finish within ${scr1_watchdog}s — a bounded wait, not the assertion"
    fi
    setup_error "the SCR1 driver exited $scr1_status before producing an outcome record" \
      "$(cat "$scr1_tmp/driver.out" "$scr1_tmp/driver.err")"
  fi

  declare -A scr1_rec=()
  scr1_records=0
  while IFS= read -r line; do
    case "$line" in
    SCR1\|*)
      IFS='|' read -r -a f <<<"$line"
      if [ "${#f[@]}" -ne 5 ]; then
        setup_error "a SCR1 record is not one complete five-field record" "$line"
      fi
      tag="${f[1]}"
      case "$tag" in
      target|control-cancel|control-nocancel) ;;
      *) setup_error "unexpected SCR1 record tag '$tag'" "$line" ;;
      esac
      case "${f[2]}" in
      outcome=ok|outcome=error|outcome=aborted) ;;
      *) setup_error "the SCR1 $tag record has an unknown outcome field" "$line" ;;
      esac
      case "${f[3]}" in
      reason=*) ;;
      *) setup_error "the SCR1 $tag record has no reason field" "$line" ;;
      esac
      case "${f[4]}" in
      branch=fire|branch=onCancel|branch=none) ;;
      *) setup_error "the SCR1 $tag record has an unknown branch field" "$line" ;;
      esac
      if [ -n "${scr1_rec[$tag]:-}" ]; then
        setup_error "the SCR1 $tag record appears more than once"
      fi
      scr1_rec[$tag]="$line"
      scr1_records=$((scr1_records + 1))
      ;;
    esac
  done <"$scr1_tmp/driver.out"

  scr1_marker_count="$(grep -cF 'SCR1|' "$scr1_tmp/driver.out" || true)"
  if [ "$scr1_marker_count" -ne "$scr1_records" ]; then
    setup_error "a SCR1 record-bearing line did not end in one complete five-field record" \
      "$(cat "$scr1_tmp/driver.out")"
  fi
  for tag in target control-cancel control-nocancel; do
    if [ -z "${scr1_rec[$tag]:-}" ]; then
      setup_error "the SCR1 $tag record is absent" "$(cat "$scr1_tmp/driver.out")"
    fi
  done
  if [ "$scr1_records" -ne 3 ]; then
    setup_error "expected exactly three complete SCR1 records, found $scr1_records" \
      "$(cat "$scr1_tmp/driver.out")"
  fi

  scr1_field() {
    local tag="$1" key="$2" line f
    line="${scr1_rec[$tag]:-}"
    IFS='|' read -r -a f <<<"$line"
    case "$key" in
    outcome) printf '%s' "${f[2]#outcome=}" ;;
    reason) printf '%s' "${f[3]#reason=}" ;;
    branch) printf '%s' "${f[4]#branch=}" ;;
    *) setup_error "unknown SCR1 field '$key'" ;;
    esac
  }

  readonly scr1_expected_reason='VM: the sleep was cancelled by its scope'

  scr1_cc_outcome="$(scr1_field control-cancel outcome)"
  scr1_cc_reason="$(scr1_field control-cancel reason)"
  scr1_cc_branch="$(scr1_field control-cancel branch)"
  if [ "$scr1_cc_outcome" != "aborted" ] || [ "$scr1_cc_reason" != "$scr1_expected_reason" ] ||
      [ "$scr1_cc_branch" != "onCancel" ]; then
    setup_error "the queued-cancel control did not report the exact sleep-cancellation reason through onCancel" \
      "control-cancel record: ${scr1_rec[control-cancel]}"
  fi

  scr1_nc_outcome="$(scr1_field control-nocancel outcome)"
  scr1_nc_branch="$(scr1_field control-nocancel branch)"
  if [ "$scr1_nc_outcome" != "ok" ] || [ "$scr1_nc_branch" != "fire" ]; then
    setup_error "the no-cancel control did not select fire and return ok" \
      "control-nocancel record: ${scr1_rec[control-nocancel]}"
  fi

  scr1_t_outcome="$(scr1_field target outcome)"
  scr1_t_reason="$(scr1_field target reason)"
  scr1_t_branch="$(scr1_field target branch)"
  if [ "$scr1_t_branch" = "none" ]; then
    setup_error "the target did not reach a fake clock branch selection; the deterministic ordering did not hold" \
      "target record: ${scr1_rec[target]}"
  fi
  if [ "$scr1_t_outcome" != "aborted" ] || [ "$scr1_t_reason" != "$scr1_expected_reason" ]; then
    printf 'SCR1 Then failed — the target sleep ended %s with reason "%s", not aborted with reason "%s"\n' \
      "$scr1_t_outcome" "$scr1_t_reason" "$scr1_expected_reason" >&2
    printf 'target record: %s\n' "${scr1_rec[target]}" >&2
    exit 1
  fi
  printf 'SCR1 Then holds — the target sleep aborted with reason "%s", the queued-cancel control selected onCancel, and the no-cancel control selected fire and returned ok\n' \
    "$scr1_expected_reason"
  exit 0
  ;;
PA1)
  pa1_run
  ;;
PA2|PA3|PA4|PA5|PA6|PA7)
  pa_route_run "$scenario"
  ;;
PA8)
  pa8_run
  ;;
PA10)
  pa10_run
  ;;
PA9-state)
  pa9state_run
  ;;
*)
  setup_error "unknown scenario '$scenario'; expected PA1 through PA10, PA9-state, or SCR1"
  ;;
esac
tmp="$(mktemp -d "${TMPDIR:-/tmp}/pinned-api-pa9.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

if ! lake build LeanIn.Http.Server >"$tmp/build.out" 2>&1; then
  setup_error "LeanIn.Http.Server did not build; the consumer never reached its assertion" \
    "$(cat "$tmp/build.out")"
fi

cat >"$tmp/pa9-consumer.lean" <<'LEAN'
import Lean
import LeanIn.Http.Server

/-!
A downstream consumer of the public HTTP server surface. It imports only the public module and asks
the environment what is exported; it never reads the implementation. PA9 asserts that the
effect-indexed `BodyReader` and `ResponseWriter` operations remain usable in both D127 effects while
the `BodyReader` constructor and recursor are not exported.
-/

open Lean Elab Command

namespace PinnedApiPA9

abbrev HttpReader := LeanIn.Http.Server.BodyReader LeanIn.Http.Server.HttpM
abbrev SharedReader := LeanIn.Http.Server.BodyReader LeanIn.Http.Server.SharedHttp
abbrev HttpWriter := LeanIn.Http.Server.ResponseWriter LeanIn.Http.Server.HttpM
abbrev SharedWriter := LeanIn.Http.Server.ResponseWriter LeanIn.Http.Server.SharedHttp

/-! Positive controls: each definition uses one reader or writer in its own effect. The separate
`rHttp`/`rShared` parameters are never merged across effects. -/

def separateReaders (rHttp : HttpReader) (rShared : SharedReader) :
    HttpReader × SharedReader :=
  (rHttp, rShared)

def safeHttpReader (rHttp : HttpReader) : LeanIn.Http.Server.HttpM Unit := do
  let _ ← LeanIn.Http.Server.BodyReader.recv rHttp 1
  let _ ← LeanIn.Http.Server.BodyReader.drained rHttp
  let _ ← LeanIn.Http.Server.BodyReader.leftover rHttp
  let _ ← LeanIn.Http.Server.BodyReader.readAll rHttp
  let _ := rHttp.peer
  pure ()

def safeSharedReader (rShared : SharedReader) : LeanIn.Http.Server.SharedHttp Unit := do
  let _ ← LeanIn.Http.Server.BodyReader.recv rShared 1
  let _ ← LeanIn.Http.Server.BodyReader.drained rShared
  let _ ← LeanIn.Http.Server.BodyReader.leftover rShared
  let _ ← LeanIn.Http.Server.BodyReader.readAll rShared
  let _ := rShared.peer
  pure ()

def safeHttpMap (rHttp : HttpReader) : LeanIn.Http.Server.HttpM HttpReader :=
  LeanIn.Http.Server.BodyReader.map rHttp (fun (chunk : ByteArray) => chunk)

def safeSharedMap (rShared : SharedReader) : LeanIn.Http.Server.SharedHttp SharedReader :=
  LeanIn.Http.Server.BodyReader.map rShared (fun (chunk : ByteArray) => chunk)

def safeHttpMapState (rHttp : HttpReader) : LeanIn.Http.Server.HttpM HttpReader :=
  rHttp.mapState LeanIn.Http.Server.BodyReaderStateOps.httpM
    (fun (s : Nat) (chunk : ByteArray) =>
      (pure (s + 1, chunk ++ toString s) :
        LeanIn.Http.Server.HttpM (Nat × ByteArray))) 0

def safeSharedMapState (rShared : SharedReader) : LeanIn.Http.Server.SharedHttp SharedReader :=
  rShared.mapState LeanIn.Http.Server.BodyReaderStateOps.sharedHttp
    (fun (s : Nat) (chunk : ByteArray) =>
      (pure (s + 1, chunk ++ toString s) :
        LeanIn.Http.Server.SharedHttp (Nat × ByteArray))) 0

def safeHttpWriter (wHttp : HttpWriter) : LeanIn.Http.Server.HttpM Unit := do
  wHttp.sendContinue
  wHttp.interim { status := 103, reason := "Early Hints" }
  wHttp.start { status := 200, reason := "OK" }
  wHttp.write "a0b1".toUTF8
  let _ ← wHttp.status
  let _ ← wHttp.code
  wHttp.finish

def safeSharedWriter (wShared : SharedWriter) : LeanIn.Http.Server.SharedHttp Unit := do
  wShared.sendContinue
  wShared.interim { status := 103, reason := "Early Hints" }
  wShared.start { status := 200, reason := "OK" }
  wShared.write "a0b1".toUTF8
  let _ ← wShared.status
  let _ ← wShared.code
  wShared.finish

#check @LeanIn.Http.Server.SharedHttp

end PinnedApiPA9

#check @List.rec

private def declarationPresent (name : Name) : CommandElabM Bool := do
  let env ← getEnv
  return (env.find? name).isSome

private def emit (line : String) : CommandElabM Unit :=
  logInfo (MessageData.ofFormat (Format.text line))

private def report (kind : String) (name : Name) : CommandElabM Unit := do
  let present ← declarationPresent name
  let qualified := name.toString
  emit s!"PA9|{kind}|{qualified}|{present}"

run_cmd do
  for name in [
      `LeanIn.Http.Server.BodyReader.recv,
      `LeanIn.Http.Server.BodyReader.drained,
      `LeanIn.Http.Server.BodyReader.leftover,
      `LeanIn.Http.Server.BodyReader.readAll,
      `LeanIn.Http.Server.BodyReader.map,
      `LeanIn.Http.Server.BodyReader.mapState,
      `LeanIn.Http.Server.BodyReader.peer,
      `List.rec
    ] do
    report "control" name
  for name in [
      `LeanIn.Http.Server.BodyReader.mk,
      `LeanIn.Http.Server.BodyReader.rec
    ] do
    report "forbidden" name
LEAN

if ! lake env lean "$tmp/pa9-consumer.lean" >"$tmp/consumer.out" 2>"$tmp/consumer.err"; then
  setup_error "the PA9 consumer module did not compile; no presence record was produced" \
    "$(cat "$tmp/consumer.out" "$tmp/consumer.err")"
fi
cat "$tmp/consumer.out" "$tmp/consumer.err" >"$tmp/consumer.all"

# Extract only records whose four fields end a log line. The log-location prefix is not part of the
# contract; the record itself must be complete and final on its line.
awk '
  match($0, /PA9\|[^|]*\|[^|]*\|(true|false)$/) {
    print substr($0, RSTART, RLENGTH)
  }
' "$tmp/consumer.all" >"$tmp/records"

# Parse the four fields exactly; anything that is not a well-formed PA9 record is dropped here and
# caught by the record-count and per-name checks below.
awk -F'|' '
  NF == 4 && $1 == "PA9" &&
  ($2 == "control" || $2 == "forbidden") &&
  $3 ~ /^[A-Za-z0-9_.]+$/ &&
  ($4 == "true" || $4 == "false") {
    print $2 "|" $3 "|" $4
  }
' "$tmp/records" >"$tmp/parsed"

record_count="$(wc -l < "$tmp/parsed")"
marker_count="$(grep -cF 'PA9|' "$tmp/consumer.all" || true)"
if [ "$record_count" -ne 10 ]; then
  setup_error "expected exactly 10 complete PA9 records, found $record_count" \
    "$(cat "$tmp/consumer.all")"
fi
if [ "$marker_count" -ne "$record_count" ]; then
  setup_error "a PA9 record-bearing line did not end in one complete four-field record" \
    "$(cat "$tmp/consumer.all")"
fi

# presence <kind> <declaration> — print true or false for exactly one record whose kind and
# declaration fields equal the given values; any other count is a setup error.
presence() {
  local kind="$1" name="$2" trues falses
  trues="$(awk -F'|' -v k="$kind" -v n="$name" '$1==k && $2==n && $3=="true"' "$tmp/parsed" | wc -l)"
  falses="$(awk -F'|' -v k="$kind" -v n="$name" '$1==k && $2==n && $3=="false"' "$tmp/parsed" | wc -l)"
  if [ "$trues" -eq 1 ] && [ "$falses" -eq 0 ]; then
    printf 'true\n'
    return 0
  fi
  if [ "$trues" -eq 0 ] && [ "$falses" -eq 1 ]; then
    printf 'false\n'
    return 0
  fi
  printf 'setup error: the PA9 consumer reported %s %s present %s time(s) and absent %s time(s)\n' \
    "$kind" "$name" "$trues" "$falses" >&2
  return 2
}

# Exact-name detector: the same invocation must first prove exactly one complete
# `control|LeanIn.Http.Server.BodyReader.recv|true` record. Only after that affirmative control do
# the complete `mk`/`rec` absence records count.
recv_control="$(presence control LeanIn.Http.Server.BodyReader.recv)" || exit 2
if [ "$recv_control" != true ]; then
  setup_error "the PA9 affirmative control LeanIn.Http.Server.BodyReader.recv did not resolve in the same run" \
    "$(cat "$tmp/consumer.all")"
fi

for control in \
    LeanIn.Http.Server.BodyReader.drained \
    LeanIn.Http.Server.BodyReader.leftover \
    LeanIn.Http.Server.BodyReader.readAll \
    LeanIn.Http.Server.BodyReader.map \
    LeanIn.Http.Server.BodyReader.mapState \
    LeanIn.Http.Server.BodyReader.peer \
    List.rec; do
  value="$(presence control "$control")" || exit 2
  if [ "$value" != true ]; then
    setup_error "the PA9 control $control did not resolve in the same run" \
      "$(cat "$tmp/consumer.all")"
  fi
done

# The controls above include `BodyReader.mapState`; only after it resolves are the complete
# constructor/recursor names asserted absent.
forbidden_present=0
for forbidden in \
    LeanIn.Http.Server.BodyReader.mk \
    LeanIn.Http.Server.BodyReader.rec; do
  value="$(presence forbidden "$forbidden")" || exit 2
  if [ "$value" = true ]; then
    printf 'PA9 Then failed — the forbidden representation name %s is exported\n' \
      "$forbidden" >&2
    forbidden_present=1
  fi
done

if [ "$forbidden_present" -ne 0 ]; then
  cat "$tmp/consumer.all" >&2
  exit 1
fi

printf 'PA9 Then holds — the safe operations and List.rec resolve, and BodyReader.mk/BodyReader.rec are not exported\n'

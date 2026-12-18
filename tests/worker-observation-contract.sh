#!/usr/bin/env bash
#
# Worker and owner-lane observation contract. See tests/worker-observation-contract.md.
#
# Setup for WO1-WO5:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/worker-observation-contract.sh WO1
#   (also WO2, WO3, WO4, WO5, WO6)
#
# WO1: a two-worker metered executor runs one live step on each worker; the step-local
#      `Task.Async.currentOwnerLane?` and `Task.Async.worker?` observations report the opaque executor token
#      and normalized worker, bound to the worker-ordered metric carrier thread ids.
#
# WO2: public `Task.Async.step` on `Ctx.unbound` and synthetic public contexts answers `none` for both
#      observations and agrees with the direct `Ctx` accessors; a same-run live carrier step returns `some`.
#
# WO3: a computation that begins on worker 0 reads the observations, awaits a public handle, and is resumed on
#      worker 1 by a deferred continuation pushed to worker 1; the post-resume observation reports worker 1
#      and the same executor token.
#
# WO4: a served pinned connection handler runs a monadic body and a compiled `PinnedConn`-carried `async def`
#      body on the same owner-lane step; both report the same owner lane, token and carrier thread, beside an
#      owner-only `PinnedConn.peerAddr` control that succeeds against the local loopback peer.
#
# WO5: a non-pinned compiled `async def` machine's awaited observations run under the ownerless operation
#      context and answer `none`, beside a same-run live monadic carrier control that answers `some`.
#
# WO6: pure-text documentation/awaitability literal detector over `docs/interface.md`, `docs/async-guide.md`,
#      `docs/design/12-machine-spec.md` and `docs/design/07-compiled-machines.md`; no Lean build, compile,
#      link, loopback client, peer or clock.
#
# Exit: 0 when the selected scenario's record holds and its same-run controls hold; 1 when the scenario's own
# Then fails; 2 on a setup error (build, compile, link, missing/repeated/malformed record, watchdog, failed
# detector self-control).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_WORKER_OBSERVATION_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_WORKER_OBSERVATION_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  WO1 | WO2 | WO3 | WO4 | WO5 | WO6) ;;
  *)
    printf 'setup error: usage: %s WO1|WO2|WO3|WO4|WO5|WO6\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'worker-observation-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'worker-observation-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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

has_field() {
  printf '%s\n' "$1" | tr '|' '\n' | grep -q "^$2="
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# wo_expect <record> <key> <expected> <label> — named field equality, returning 1 on mismatch.
wo_expect() {
  local line="$1" key="$2" want="$3" what="$4" got
  if ! has_field "$line" "$key"; then
    printf '%s: missing field %s\n' "$what" "$key" >&2
    return 1
  fi
  got="$(field "$line" "$key")"
  if [ "$got" != "$want" ]; then
    printf '%s: %s expected %s, got %s\n' "$what" "$key" "$want" "$got" >&2
    return 1
  fi
}

# wo_equal <record> <keyA> <keyB> <label> — two named fields of one record must be equal.
wo_equal() {
  local line="$1" ka="$2" kb="$3" what="$4" a b
  if ! has_field "$line" "$ka" || ! has_field "$line" "$kb"; then
    printf '%s: missing field %s or %s\n' "$what" "$ka" "$kb" >&2
    return 1
  fi
  a="$(field "$line" "$ka")"
  b="$(field "$line" "$kb")"
  if [ "$a" != "$b" ]; then
    printf '%s: %s=%s differs from %s=%s\n' "$what" "$ka" "$a" "$kb" "$b" >&2
    return 1
  fi
}

# wo_equal_across <lineA> <keyA> <lineB> <keyB> <label> — relation across records.
wo_equal_across() {
  local la="$1" ka="$2" lb="$3" kb="$4" what="$5" a b
  if ! has_field "$la" "$ka" || ! has_field "$lb" "$kb"; then
    printf '%s: missing field %s or %s\n' "$what" "$ka" "$kb" >&2
    return 1
  fi
  a="$(field "$la" "$ka")"
  b="$(field "$lb" "$kb")"
  if [ "$a" != "$b" ]; then
    printf '%s: %s=%s differs from %s=%s\n' "$what" "$ka" "$a" "$kb" "$b" >&2
    return 1
  fi
}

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

# ----------------------------------------------------------------------------------------------------------
# WO1-WO5: public-boundary compile-once caller.
# ----------------------------------------------------------------------------------------------------------

helper_source() {
  cat >"$tmp/WorkerObservationContract.lean" <<'LEAN'
module

import LeanIn
import LeanIn.Async
import LeanIn.Async.Op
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

private def tidNow : IO Nat := do
  return (← IO.getTID).toNat

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def presentText {α : Type} : Option α → String
  | some _ => "some"
  | none   => "none"

private def boolText (b : Bool) : String := if b then "true" else "false"

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def metricField (tids : List Nat) (i : Nat) : String :=
  match listAt? tids i with
  | some t => toString t
  | none   => "none"

/-- The worker index whose carrier recorded `tid`, by equality against the worker-ordered metrics. -/
private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

/-- The public owner escape: run one arbitrary IO action on the connection's owner through
`PinnedConn.awaitLeaf`, the caller-facing way to do IO inside a pinned step. -/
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

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    line := line ++ "|" ++ k ++ "=" ++ (← r.finding k)
  pure line

/-- A runtime-shaped public context built through the public `Ctx.at` constructor, `ownerIdentities` and the
executor's minted token; every scheduling route is the shared push because the observation steps do not
re-enqueue. `Item.ofDeferred` rebinds this context at the firing index. -/
private def makeRuntimeCtx (e : Sched.Executor LeanIn.Task.Item 256) : IO LeanIn.Task.Ctx := do
  let cancel ← LeanIn.Task.Cancel.new
  let shared := LeanIn.Runtime.sharedPush e
  pure (LeanIn.Task.Ctx.at cancel
    (fun _ it => shared it)
    shared
    (fun n it => Sched.Executor.tryPushPinnedRaw e n (LeanIn.Task.Item.sendable it).val)
    (Sched.Executor.ownerToken e) {} 0
    (ownerIdentities := LeanIn.Runtime.ownerIdentities e))

private def lanePresentText {α : Type} : Option α → String := presentText

private def laneWorkerText : Option (Sched.Executor.OwnerToken × Nat) → String
  | some (_, w) => toString w
  | none        => "none"

private def laneTokenSame (tok : Sched.Executor.OwnerToken)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) : String :=
  match lane with
  | some (t, _) => boolText (Sched.Executor.OwnerToken.same t tok)
  | none        => "false"

-- ---------------------------------------------------------------------------------------------------------
-- WO1 — live carrier identity.
-- ---------------------------------------------------------------------------------------------------------

private def runWO1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let ctx ← makeRuntimeCtx e
  let tok := Sched.Executor.ownerToken e
  let doneCount ← Std.Mutex.new (0 : Nat)
  let doneEv ← Event.new
  let arm (w : Nat) : IO Unit := do
    let item := LeanIn.Task.Item.ofDeferred ctx (fun firingCtx => do
      (LeanIn.Task.Async.currentOwnerLane?).step (fun lane firingCtx1 =>
        (LeanIn.Task.Async.worker?).step (fun worker _ => do
          let tid ← tidNow
          let tids ← metricTids e
          let line := "wo|scenario=WO1" ++
            s!"|arm={w}|firedTid={tid}" ++
            s!"|metricTid0={metricField tids 0}|metricTid1={metricField tids 1}" ++
            s!"|lanePresent={lanePresentText lane}" ++
            s!"|laneTokenSame={laneTokenSame tok lane}" ++
            s!"|laneWorker={laneWorkerText lane}" ++
            s!"|workerPresent={presentText worker}" ++
            s!"|workerValue={natText worker}|done=1"
          say line
          let n ← doneCount.atomically do
            let old ← get
            set (old + 1)
            pure (old + 1)
          if n >= 2 then Event.signal doneEv else pure ()) firingCtx1) firingCtx)
    e.pushPinnedRaw w item
  arm 0
  arm 1
  Event.wait doneEv
  try
    LeanIn.Runtime.Carriers.stop carriers
  finally
    LeanIn.Runtime.Carriers.join carriers
  return 0

-- ---------------------------------------------------------------------------------------------------------
-- WO2 — synthetic and unbound contexts answer none.
-- ---------------------------------------------------------------------------------------------------------

private structure Obs where
  lanePresent    : String
  laneTokenSame  : String
  laneValue      : String
  workerPresent  : String
  workerValue    : String
  directLanePresent   : String
  directLaneTokenSame : String
  directLaneValue     : String
  directWorkerPresent : String
  directWorkerValue   : String

private def workerValueText : Option Nat → String
  | some n => s!"some {n}"
  | none   => "none"

private def laneValueText (tok : Sched.Executor.OwnerToken)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) : String :=
  match lane with
  | some (t, w) => if Sched.Executor.OwnerToken.same t tok then s!"some {w}" else s!"other {w}"
  | none        => "none"

private def observeCtx (tok : Sched.Executor.OwnerToken) (ctx : LeanIn.Task.Ctx) : IO Obs := do
  let cell ← Std.Mutex.new (none : Option (Option (Sched.Executor.OwnerToken × Nat) × Option Nat))
  (LeanIn.Task.Async.currentOwnerLane?).step (fun lane ctx' =>
    (LeanIn.Task.Async.worker?).step (fun worker ctx'' => do
      cell.atomically do set (some (lane, worker))) ctx') ctx
  match ← cell.atomically do pure (← get) with
  | none => throw (IO.userError "wo2: observation steps did not run")
  | some (lane, worker) =>
      let dlane := ctx.currentOwnerLane?
      let dworker := ctx.worker?
      return {
        lanePresent := presentText lane
        laneTokenSame := laneTokenSame tok lane
        laneValue := laneValueText tok lane
        workerPresent := presentText worker
        workerValue := workerValueText worker
        directLanePresent := presentText dlane
        directLaneTokenSame := laneTokenSame tok dlane
        directLaneValue := laneValueText tok dlane
        directWorkerPresent := presentText dworker
        directWorkerValue := workerValueText dworker }

private def obsLine (arm : String) (o : Obs) : String :=
  let livePresent : String :=
    if o.lanePresent == "some" && o.workerPresent == "some" then "some" else "none"
  "wo|scenario=WO2" ++ s!"|arm={arm}" ++
  s!"|lanePresent={o.lanePresent}|laneValue={o.laneValue}|laneTokenSame={o.laneTokenSame}" ++
  s!"|workerPresent={o.workerPresent}|workerValue={o.workerValue}" ++
  s!"|directLanePresent={o.directLanePresent}|directLaneValue={o.directLaneValue}" ++
  s!"|directLaneTokenSame={o.directLaneTokenSame}" ++
  s!"|directWorkerPresent={o.directWorkerPresent}|directWorkerValue={o.directWorkerValue}" ++
  s!"|livePresent={livePresent}|done=1"

private def runWO2 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let tok := Sched.Executor.ownerToken e
  let cancel ← LeanIn.Task.Cancel.new
  let dummy : LeanIn.Task.Item → BaseIO Unit := fun _ => pure ()
  let unbound := LeanIn.Task.Ctx.unbound cancel dummy
  let noIdentity : LeanIn.Task.Ctx :=
    { unbound with worker := 7, workerKnown := false, executorToken := none, ownerState := none }
  let metadataOnly : LeanIn.Task.Ctx :=
    { unbound with worker := 5, workerKnown := true, executorToken := none, ownerState := none }
  let oUnbound ← observeCtx tok unbound
  let oNoIdentity ← observeCtx tok noIdentity
  let oMeta ← observeCtx tok metadataOnly
  let liveProg : LeanIn.Task.Async Obs :=
    ⟨fun k ctx => do
      let o ← observeCtx tok ctx
      k o ctx⟩
  let (_, oLive) ← LeanIn.Runtime.runCarriersWait e 2 liveProg
  say (obsLine "unbound" oUnbound)
  say (obsLine "synthetic-noidentity" oNoIdentity)
  say (obsLine "metadata-only" oMeta)
  say (obsLine "live" oLive)
  return 0

-- ---------------------------------------------------------------------------------------------------------
-- WO3 — rebound continuation reads the new firing worker.
-- ---------------------------------------------------------------------------------------------------------

private def recordPhase (phase : String) (tok : Sched.Executor.OwnerToken)
    (e : Sched.Executor LeanIn.Task.Item 256)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) (worker : Option Nat) : IO Unit := do
  let tid ← tidNow
  let tids ← metricTids e
  say ("wo|scenario=WO3" ++ s!"|phase={phase}" ++
    s!"|firedTid={tid}|metricTid0={metricField tids 0}|metricTid1={metricField tids 1}" ++
    s!"|lanePresent={presentText lane}|laneTokenSame={laneTokenSame tok lane}" ++
    s!"|laneWorker={laneWorkerText lane}|workerValue={natText worker}|done=1")

private def runWO3 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let tok := Sched.Executor.ownerToken e
  let ctx ← makeRuntimeCtx e
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let token ← LeanIn.Task.Cancel.new
  let handle : LeanIn.Task.Task Unit := { cell := cell, token := token }
  let readyEv ← Event.new
  let doneEv ← Event.new
  let program : LeanIn.Task.Async Unit :=
    ⟨fun k ctxStep =>
      (LeanIn.Task.Async.currentOwnerLane?).step (fun preLane ctx1 =>
        (LeanIn.Task.Async.worker?).step (fun preWorker ctx2 => do
          recordPhase "pre" tok e preLane preWorker
          (LeanIn.Task.Async.await handle).step (fun () ctx3 => do
            (LeanIn.Task.Async.currentOwnerLane?).step (fun postLane ctx4 =>
              (LeanIn.Task.Async.worker?).step (fun postWorker ctx5 => do
                recordPhase "post" tok e postLane postWorker
                k () ctx5) ctx4) ctx3) ctx2) ctx1) ctxStep⟩
  let parent := LeanIn.Task.Item.ofDeferred ctx (fun firingCtx => do
    program.step (fun _ _ => Event.signal doneEv) firingCtx
    Event.signal readyEv)
  e.pushPinnedRaw 0 parent
  Event.wait readyEv
  LeanIn.Task.Join.resolve cell
    (fun it => e.pushPinnedRaw 1 (LeanIn.Task.Item.sendable it).val) ()
  Event.wait doneEv
  try
    LeanIn.Runtime.Carriers.stop carriers
  finally
    LeanIn.Runtime.Carriers.join carriers
  return 0

-- ---------------------------------------------------------------------------------------------------------
-- WO4 — monadic and compiled pinned-body parity at the connection owner-lane step.
-- ---------------------------------------------------------------------------------------------------------

private def envFields (tok : Sched.Executor.OwnerToken) (pfx : String)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) (w : Option Nat) (tid : Nat)
    (rec : Rec) : IO Unit := do
  rec.put (pfx ++ "LanePresent") (presentText lane)
  rec.put (pfx ++ "TokenSame") (laneTokenSame tok lane)
  rec.put (pfx ++ "Worker") (laneWorkerText lane)
  rec.put (pfx ++ "WorkerPresent") (presentText w)
  rec.put (pfx ++ "WorkerValue") (natText w)
  rec.put (pfx ++ "Tid") (toString tid)

async def wo4Compiled (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (tok : Sched.Executor.OwnerToken) (rec : Rec) : String := do
  let lane : Option (Sched.Executor.OwnerToken × Nat) :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.currentOwnerLane?))
  let w : Option Nat :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.worker?))
  (do
    let tid ← tidNow
    envFields tok "compiled" lane w tid rec)
  return "wo4-compiled"

private def wo4MonoProgram (tok : Sched.Executor.OwnerToken) (rec : Rec) :
    LeanIn.Task.Async String := do
  let lane ← LeanIn.Task.Async.currentOwnerLane?
  let w ← LeanIn.Task.Async.worker?
  LeanIn.Task.Async.ofIO (do
    let tid ← tidNow
    envFields tok "mono" lane w tid rec
    pure "wo4-mono")

private def attemptRun {α : Type}
    (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle
    (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

private def startRoute (e : Sched.Executor LeanIn.Task.Item 256)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO (Task (Except IO.Error Unit)) := do
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 2
        (Runtime.loopback 0) (some 1) true announce body
      match outcome with
      | .ok () => say "wo4|group=ok"
      | .error err =>
          say s!"wo4|group=error|errorKind={errorKind err}") _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "worker-observation-contract: the route published no address")
  say s!"wo4|ready={addr}"
  pure server

private def runWO4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let tok := Sched.Executor.ownerToken e
  let rec ← Rec.new [
    ("monoLanePresent", "none"), ("monoTokenSame", "false"), ("monoWorker", "none"),
    ("monoWorkerPresent", "none"), ("monoWorkerValue", "none"), ("monoTid", "none"),
    ("compiledLanePresent", "none"), ("compiledTokenSame", "false"), ("compiledWorker", "none"),
    ("compiledWorkerPresent", "none"), ("compiledWorkerValue", "none"), ("compiledTid", "none"),
    ("monoOutcome", "none"), ("compiledOutcome", "none"),
    ("peerAddrResult", "none"), ("peerAddr", "none"),
    ("metricTid0", "none"), ("metricTid1", "none")]
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let route := Runtime.PinnedConn.route pc
    let monoBody : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String :=
      fun _ => LeanIn.Task.EAsync.ofAsync (wo4MonoProgram tok rec)
    let monoRes ← attemptRun (route.run monoBody)
    let _ ← ownerIO pc (do
      match monoRes with
      | .ok (.ok _) => rec.put "monoOutcome" "ok"
      | .ok (.error _) => rec.put "monoOutcome" "except"
      | .error _ => rec.put "monoOutcome" "error")
    let compRes ← attemptRun (route.run (fun pc' =>
      wo4Compiled pc' (LeanIn.Runtime.sharedPush e) tok rec))
    let _ ← ownerIO pc (do
      match compRes with
      | .ok (.ok _) => rec.put "compiledOutcome" "ok"
      | .ok (.error _) => rec.put "compiledOutcome" "except"
      | .error _ => rec.put "compiledOutcome" "error")
    let peerAttempt : Runtime.Pinned (Except IO.Error (Option Std.Net.SocketAddress)) := do
      let a ← Runtime.PinnedConn.peerAddr pc
      pure (.ok a)
    let peerRes ← Runtime.Pinned.handle peerAttempt
      (fun _ => pure (.error (IO.userError "peerAddr refused") : Except IO.Error (Option Std.Net.SocketAddress)))
    let _ ← ownerIO pc (do
      match peerRes with
      | .ok (some a) =>
          rec.put "peerAddrResult" "ok-some"
          rec.put "peerAddr" (addrText a)
      | .ok none =>
          rec.put "peerAddrResult" "ok-none"
          rec.put "peerAddr" "none"
      | .error _ =>
          rec.put "peerAddrResult" "refused"
          rec.put "peerAddr" "none")
    Runtime.PinnedConn.close pc
  let server ← startRoute e body
  let _ ← IO.wait server
  let _ ← try
    let tids ← metricTids e
    rec.put "metricTid0" (metricField tids 0)
    rec.put "metricTid1" (metricField tids 1)
    pure ()
  catch _ => pure ()
  let line ← rec.line "wo|scenario=WO4" [
    "monoLanePresent", "monoTokenSame", "monoWorker",
    "monoWorkerPresent", "monoWorkerValue", "monoTid", "monoOutcome",
    "compiledLanePresent", "compiledTokenSame", "compiledWorker",
    "compiledWorkerPresent", "compiledWorkerValue", "compiledTid", "compiledOutcome",
    "peerAddrResult", "peerAddr", "metricTid0", "metricTid1"]
  say line
  return 0

-- ---------------------------------------------------------------------------------------------------------
-- WO5 — non-pinned compiled ownerless operation context limit.
-- ---------------------------------------------------------------------------------------------------------

async def wo5Probe (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (rec : Rec) : String := do
  let lane : Option (Sched.Executor.OwnerToken × Nat) :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.currentOwnerLane?))
  let w : Option Nat :=
    await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.worker?))
  (do
    rec.put "compiledLanePresent" (presentText lane)
    rec.put "compiledLaneValue" (laneWorkerText lane)
    rec.put "compiledWorkerPresent" (presentText w)
    rec.put "compiledWorkerValue" (natText w))
  return "wo5-done"

private def runWO5 : IO UInt32 := do
  let rec ← Rec.new [
    ("compiledLanePresent", "none"), ("compiledLaneValue", "none"),
    ("compiledWorkerPresent", "none"), ("compiledWorkerValue", "none"),
    ("compiledCompleted", "no"),
    ("liveLanePresent", "none"), ("liveTokenSame", "false"),
    ("liveFiredTid", "none"), ("liveLaneWorker", "none"),
    ("liveWorkerPresent", "none"), ("liveWorkerValue", "none"),
    ("metricTid0", "none"), ("metricTid1", "none")]
  let eCompiled ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let completed ← try
      let r ← LeanIn.Runtime.run eCompiled
        (wo5Probe () (LeanIn.Runtime.sharedPush eCompiled) rec)
      pure (match r with | .ok _ => "yes" | .error _ => "no")
    catch _ => pure "no"
  rec.put "compiledCompleted" completed
  let eLive ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let tok := Sched.Executor.ownerToken eLive
  let liveProg : LeanIn.Task.Async Unit :=
    ⟨fun k ctx =>
      (LeanIn.Task.Async.currentOwnerLane?).step (fun lane ctx1 =>
        (LeanIn.Task.Async.worker?).step (fun w ctx2 => do
          let tid ← tidNow
          let tids ← metricTids eLive
          rec.put "liveLanePresent" (presentText lane)
          rec.put "liveTokenSame" (laneTokenSame tok lane)
          rec.put "liveFiredTid" (toString tid)
          rec.put "liveLaneWorker" (laneWorkerText lane)
          rec.put "liveWorkerPresent" (presentText w)
          rec.put "liveWorkerValue" (natText w)
          rec.put "metricTid0" (metricField tids 0)
          rec.put "metricTid1" (metricField tids 1)
          k () ctx2) ctx1) ctx⟩
  let _ ← LeanIn.Runtime.runCarriersWait eLive 2 liveProg
  let line ← rec.line "wo|scenario=WO5" [
    "compiledLanePresent", "compiledLaneValue",
    "compiledWorkerPresent", "compiledWorkerValue", "compiledCompleted",
    "liveLanePresent", "liveTokenSame", "liveFiredTid", "liveLaneWorker",
    "liveWorkerPresent", "liveWorkerValue", "metricTid0", "metricTid1"]
  say line
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "WO1" :: _ => runWO1
  | "WO2" :: _ => runWO2
  | "WO3" :: _ => runWO3
  | "WO4" :: _ => runWO4
  | "WO5" :: _ => runWO5
  | _ =>
      say "wo|usage=WO1|WO2|WO3|WO4|WO5"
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
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  helper_source
  bounded_build lake env lean --stdin -c "$tmp/WorkerObservationContract.c" \
    <"$tmp/WorkerObservationContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/WorkerObservationContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/workerObs" "$tmp/WorkerObservationContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/workerObs" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/workerObs"
}

start_driver() {
  local name="$1" log="$2"
  : >"$log"
  timeout "$watchdog" "$driver" "$name" >"$log" 2>&1 &
  helper_pid=$!
}

finish_driver() {
  local log="$1" rc
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 40 "$log")"
}

# line_for <log> <extended-regex> <description> — exactly one matching record line.
line_for() {
  local log="$1" pattern="$2" desc="$3" count line
  count="$(grep -Ec "$pattern" "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the $desc record appeared $count time(s), expected exactly 1" "$(tail -n 20 "$log")"
  line="$(grep -E "$pattern" "$log" | head -1)"
  printf '%s' "$line"
}

# ----------------------------------------------------------------------------------------------------------
# WO1 detector and same-run near-miss controls.
# ----------------------------------------------------------------------------------------------------------

wo1_detect() { # <arm0-line> <arm1-line>; return 0 held, 1 own-Then failure
  local l0="$1" l1="$2" line w tids_w other_w
  for w in 0 1; do
    if [ "$w" = 0 ]; then line="$l0"; else line="$l1"; fi
    wo_expect "$line" arm "$w" "WO1 arm $w" || return 1
    has_field "$line" firedTid || { printf 'WO1 arm %s: missing firedTid\n' "$w" >&2; return 1; }
    has_field "$line" metricTid0 || { printf 'WO1 arm %s: missing metricTid0\n' "$w" >&2; return 1; }
    has_field "$line" metricTid1 || { printf 'WO1 arm %s: missing metricTid1\n' "$w" >&2; return 1; }
    is_nat "$(field "$line" firedTid)" || { printf 'WO1 arm %s: firedTid not decimal\n' "$w" >&2; return 1; }
    is_nat "$(field "$line" metricTid0)" || { printf 'WO1 arm %s: metricTid0 not decimal\n' "$w" >&2; return 1; }
    is_nat "$(field "$line" metricTid1)" || { printf 'WO1 arm %s: metricTid1 not decimal\n' "$w" >&2; return 1; }
    if [ "$w" = 0 ]; then
      tids_w="$(field "$line" metricTid0)"; other_w="$(field "$line" metricTid1)"
    else
      tids_w="$(field "$line" metricTid1)"; other_w="$(field "$line" metricTid0)"
    fi
    wo_expect "$line" firedTid "$tids_w" "WO1 arm $w fired on worker $w's carrier tid" || return 1
    [ "$tids_w" != "$other_w" ] ||
      { printf 'WO1 arm %s: worker-ordered metric tids are equal (%s)\n' "$w" "$tids_w" >&2; return 1; }
    wo_expect "$line" lanePresent some "WO1 arm $w lane presence" || return 1
    wo_expect "$line" workerPresent some "WO1 arm $w worker presence" || return 1
    wo_expect "$line" laneTokenSame true "WO1 arm $w token same as executor owner token" || return 1
    # The reported lane worker is the position of firedTid in the worker-ordered metric list;
    # since firedTid equals metricTid<w>, that position is w.
    wo_expect "$line" laneWorker "$w" "WO1 arm $w lane worker" || return 1
    wo_expect "$line" workerValue "$w" "WO1 arm $w worker? value" || return 1
    wo_equal "$line" laneWorker workerValue "WO1 arm $w worker? agrees with lane worker" || return 1
  done
  return 0
}

wo1_expect_rejected() {
  local mut0="$1" mut1="$2" what="$3" rc=0
  ( wo1_detect "$mut0" "$mut1" ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "WO1 detector self-control did not reject a near miss on $what (status $rc)"
}

wo1_self_controls() {
  local l0="$1" l1="$2" mutant
  mutant="$(printf '%s' "$l0" | sed 's/|laneWorker=[^|]*/|laneWorker=1/')"
  wo1_expect_rejected "$mutant" "$l1" "arm 0 wrong laneWorker"
  mutant="$(printf '%s' "$l0" | sed 's/|workerValue=[^|]*/|workerValue=1/')"
  wo1_expect_rejected "$mutant" "$l1" "arm 0 workerValue disagrees with laneWorker"
  mutant="$(printf '%s' "$l0" | sed 's/|laneTokenSame=[^|]*/|laneTokenSame=false/')"
  wo1_expect_rejected "$mutant" "$l1" "arm 0 tokenSame false"
  mutant="$(printf '%s' "$l0" | sed 's/|lanePresent=[^|]*/|lanePresent=none/')"
  wo1_expect_rejected "$mutant" "$l1" "arm 0 lane absent"
  mutant="$(printf '%s' "$l1" | sed 's/|firedTid=[^|]*/|firedTid=999999/')"
  wo1_expect_rejected "$l0" "$mutant" "arm 1 wrong firedTid"
  mutant="$(printf '%s' "$l1" | sed 's/|laneWorker=[^|]*//')"
  wo1_expect_rejected "$l0" "$mutant" "arm 1 missing laneWorker field"
}

run_wo1() {
  local log="$tmp/wo1.log" l0 l1
  start_driver WO1 "$log"
  finish_driver "$log"
  l0="$(line_for "$log" '^wo\|scenario=WO1\|arm=0\|' 'WO1 arm 0')"
  l1="$(line_for "$log" '^wo\|scenario=WO1\|arm=1\|' 'WO1 arm 1')"
  wo1_self_controls "$l0" "$l1"
  wo1_detect "$l0" "$l1" ||
    assertion_failed "live carrier identity relation failed" "arm0: $l0" "arm1: $l1"
  printf 'worker-observation-contract|WO1|arm0Tid=%s|arm1Tid=%s\n' \
    "$(field "$l0" firedTid)" "$(field "$l1" firedTid)"
}

# ----------------------------------------------------------------------------------------------------------
# WO2 detector and same-run near-miss controls.
# ----------------------------------------------------------------------------------------------------------

wo2_detect() { # <unbound> <noidentity> <metadata> <live>
  local lu="$1" ls="$2" lm="$3" ll="$4" line arm
  for arm in unbound synthetic-noidentity metadata-only live; do
    case "$arm" in
      unbound) line="$lu" ;;
      synthetic-noidentity) line="$ls" ;;
      metadata-only) line="$lm" ;;
      live) line="$ll" ;;
    esac
    wo_expect "$line" arm "$arm" "WO2 arm $arm" || return 1
    has_field "$line" lanePresent || { printf 'WO2 %s: missing lanePresent\n' "$arm" >&2; return 1; }
    has_field "$line" laneValue || { printf 'WO2 %s: missing laneValue\n' "$arm" >&2; return 1; }
    has_field "$line" workerPresent || { printf 'WO2 %s: missing workerPresent\n' "$arm" >&2; return 1; }
    has_field "$line" workerValue || { printf 'WO2 %s: missing workerValue\n' "$arm" >&2; return 1; }
    has_field "$line" directLanePresent || { printf 'WO2 %s: missing directLanePresent\n' "$arm" >&2; return 1; }
    has_field "$line" directLaneValue || { printf 'WO2 %s: missing directLaneValue\n' "$arm" >&2; return 1; }
    has_field "$line" directWorkerPresent || { printf 'WO2 %s: missing directWorkerPresent\n' "$arm" >&2; return 1; }
    has_field "$line" directWorkerValue || { printf 'WO2 %s: missing directWorkerValue\n' "$arm" >&2; return 1; }
    # Each observation agrees with the direct Ctx accessor on the same context.
    wo_equal "$line" lanePresent directLanePresent "WO2 $arm lane presence agrees with direct accessor" || return 1
    wo_equal "$line" laneValue directLaneValue "WO2 $arm lane value agrees with direct accessor" || return 1
    wo_equal "$line" laneTokenSame directLaneTokenSame "WO2 $arm token relation agrees with direct accessor" || return 1
    wo_equal "$line" workerPresent directWorkerPresent "WO2 $arm worker presence agrees with direct accessor" || return 1
    wo_equal "$line" workerValue directWorkerValue "WO2 $arm worker value agrees with direct accessor" || return 1
  done
  wo_expect "$lu" lanePresent none "WO2 unbound lane presence" || return 1
  wo_expect "$lu" laneValue none "WO2 unbound lane value" || return 1
  wo_expect "$lu" workerPresent none "WO2 unbound worker presence" || return 1
  wo_expect "$lu" workerValue none "WO2 unbound worker value" || return 1
  wo_expect "$lu" directLanePresent none "WO2 unbound direct lane presence" || return 1
  wo_expect "$lu" directWorkerPresent none "WO2 unbound direct worker presence" || return 1
  wo_expect "$lu" livePresent none "WO2 unbound live control absence" || return 1
  wo_expect "$ls" lanePresent none "WO2 synthetic no-identity lane presence" || return 1
  wo_expect "$ls" laneValue none "WO2 synthetic no-identity lane value" || return 1
  wo_expect "$ls" workerPresent none "WO2 synthetic no-identity worker presence" || return 1
  wo_expect "$ls" workerValue none "WO2 synthetic no-identity worker value" || return 1
  wo_expect "$ls" directLanePresent none "WO2 synthetic no-identity direct lane presence" || return 1
  wo_expect "$ls" directWorkerPresent none "WO2 synthetic no-identity direct worker presence" || return 1
  wo_expect "$ls" livePresent none "WO2 synthetic no-identity live control absence" || return 1
  wo_expect "$lm" lanePresent none "WO2 metadata-only lane presence" || return 1
  wo_expect "$lm" laneValue none "WO2 metadata-only lane value" || return 1
  wo_expect "$lm" workerPresent some "WO2 metadata-only worker presence" || return 1
  wo_expect "$lm" workerValue "some 5" "WO2 metadata-only worker value" || return 1
  wo_expect "$lm" directLanePresent none "WO2 metadata-only direct lane presence" || return 1
  wo_expect "$lm" directWorkerPresent some "WO2 metadata-only direct worker presence" || return 1
  wo_expect "$lm" directWorkerValue "some 5" "WO2 metadata-only direct worker value" || return 1
  wo_expect "$lm" livePresent none "WO2 metadata-only live control absence" || return 1
  # Same-run live carrier control proves the observations return some when identity exists.
  wo_expect "$ll" livePresent some "WO2 live control presence" || return 1
  wo_expect "$ll" lanePresent some "WO2 live lane presence" || return 1
  wo_expect "$ll" workerPresent some "WO2 live worker presence" || return 1
  wo_expect "$ll" laneTokenSame true "WO2 live token same as executor owner token" || return 1
  wo_expect "$ll" directLaneTokenSame true "WO2 live direct token same as executor owner token" || return 1
  case "$(field "$ll" laneValue)" in
    "some "*) ;;
    *)
      printf 'WO2 live: laneValue not some <worker>: %s\n' "$(field "$ll" laneValue)" >&2
      return 1
      ;;
  esac
  wo_equal "$ll" laneValue directLaneValue "WO2 live lane value agrees with direct accessor" || return 1
  wo_equal "$ll" workerValue directWorkerValue "WO2 live worker value agrees with direct accessor" || return 1
  [ "$(field "$ll" laneValue)" = "$(field "$ll" workerValue)" ] ||
    { printf 'WO2 live: laneValue=%s differs from workerValue=%s\n' \
        "$(field "$ll" laneValue)" "$(field "$ll" workerValue)" >&2; return 1; }
  return 0
}

run_wo2() {
  local log="$tmp/wo2.log" lu ls lm ll rc
  start_driver WO2 "$log"
  finish_driver "$log"
  lu="$(line_for "$log" '^wo\|scenario=WO2\|arm=unbound\|' 'WO2 unbound arm')"
  ls="$(line_for "$log" '^wo\|scenario=WO2\|arm=synthetic-noidentity\|' 'WO2 synthetic no-identity arm')"
  lm="$(line_for "$log" '^wo\|scenario=WO2\|arm=metadata-only\|' 'WO2 metadata-only arm')"
  ll="$(line_for "$log" '^wo\|scenario=WO2\|arm=live\|' 'WO2 live arm')"
  local mut
  check_wo2_mutant() { # <name> <lineU> <lineS> <lineM> <lineL>
    rc=0
    ( wo2_detect "$2" "$3" "$4" "$5" ) >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "WO2 detector self-control did not reject a near miss on $1 (status $rc)"
  }
  mut="$(printf '%s' "$lu" | sed 's/|lanePresent=none/|lanePresent=some/; s/|laneValue=none/|laneValue=some 0/')"
  check_wo2_mutant "unbound laneValue some 0" "$mut" "$ls" "$lm" "$ll"
  mut="$(printf '%s' "$ls" | sed 's/|lanePresent=none/|lanePresent=some/; s/|laneValue=none/|laneValue=some 0/')"
  check_wo2_mutant "no-identity laneValue some 0" "$lu" "$mut" "$lm" "$ll"
  mut="$(printf '%s' "$ls" | sed 's/|workerValue=none/|workerValue=some 0/')"
  check_wo2_mutant "no-identity workerValue some 0" "$lu" "$mut" "$lm" "$ll"
  mut="$(printf '%s' "$lm" | sed 's/|workerValue=some 5/|workerValue=some 4/')"
  check_wo2_mutant "metadata workerValue differs from direct" "$lu" "$ls" "$mut" "$ll"
  mut="$(printf '%s' "$lm" | sed 's/|directWorkerValue=some 5/|directWorkerValue=some 6/')"
  check_wo2_mutant "metadata direct worker differs" "$lu" "$ls" "$mut" "$ll"
  mut="$(printf '%s' "$ll" | sed 's/|livePresent=some/|livePresent=none/')"
  check_wo2_mutant "live control absent" "$lu" "$ls" "$lm" "$mut"
  mut="$(printf '%s' "$ll" | sed 's/|laneTokenSame=true/|laneTokenSame=false/')"
  check_wo2_mutant "live tokenSame false" "$lu" "$ls" "$lm" "$mut"
  mut="$(printf '%s' "$lu" | sed 's/|directWorkerValue=none//')"
  check_wo2_mutant "missing directWorkerValue field" "$mut" "$ls" "$lm" "$ll"
  wo2_detect "$lu" "$ls" "$lm" "$ll" ||
    assertion_failed "synthetic/unbound/live observation relation failed" \
      "unbound: $lu" "synthetic: $ls" "metadata: $lm" "live: $ll"
  printf 'worker-observation-contract|WO2|unboundLane=%s|metadataWorker=%s|liveLane=%s\n' \
    "$(field "$lu" laneValue)" "$(field "$lm" workerValue)" "$(field "$ll" laneValue)"
}

# ----------------------------------------------------------------------------------------------------------
# WO3 detector and same-run near-miss controls.
# ----------------------------------------------------------------------------------------------------------

wo3_phase_pos() { # <line>
  local line="$1" fired t0 t1
  fired="$(field "$line" firedTid)"
  t0="$(field "$line" metricTid0)"
  t1="$(field "$line" metricTid1)"
  if [ "$fired" = "$t0" ]; then printf '0'
  elif [ "$fired" = "$t1" ]; then printf '1'
  else printf 'none'
  fi
}

wo3_detect() { # <pre> <post>
  local pre="$1" post="$2" pos
  wo_expect "$pre" phase pre "WO3 pre phase" || return 1
  wo_expect "$post" phase post "WO3 post phase" || return 1
  wo_expect "$pre" firedTid "$(field "$pre" metricTid0)" "WO3 pre firedTid = metricTid0" || return 1
  wo_expect "$post" firedTid "$(field "$post" metricTid1)" "WO3 post firedTid = metricTid1" || return 1
  pos="$(wo3_phase_pos "$pre")"
  wo_expect "$pre" laneWorker "$pos" "WO3 pre laneWorker = position of firedTid" || return 1
  pos="$(wo3_phase_pos "$post")"
  wo_expect "$post" laneWorker "$pos" "WO3 post laneWorker = position of firedTid" || return 1
  wo_expect "$pre" lanePresent some "WO3 pre lane presence" || return 1
  wo_expect "$post" lanePresent some "WO3 post lane presence" || return 1
  wo_expect "$pre" laneTokenSame true "WO3 pre token same" || return 1
  wo_expect "$post" laneTokenSame true "WO3 post token same" || return 1
  wo_expect "$pre" laneWorker 0 "WO3 pre lane worker" || return 1
  wo_expect "$post" laneWorker 1 "WO3 post lane worker" || return 1
  wo_expect "$pre" workerValue 0 "WO3 pre worker value" || return 1
  wo_expect "$post" workerValue 1 "WO3 post worker value" || return 1
  wo_equal "$post" laneWorker workerValue "WO3 post worker? agrees with lane worker" || return 1
  [ "$(field "$post" laneWorker)" != "$(field "$pre" laneWorker)" ] ||
    { printf 'WO3: post laneWorker equals pre laneWorker (%s)\n' "$(field "$post" laneWorker)" >&2; return 1; }
  return 0
}

run_wo3() {
  local log="$tmp/wo3.log" pre post mutant rc
  start_driver WO3 "$log"
  finish_driver "$log"
  pre="$(line_for "$log" '^wo\|scenario=WO3\|phase=pre\|' 'WO3 pre phase')"
  post="$(line_for "$log" '^wo\|scenario=WO3\|phase=post\|' 'WO3 post phase')"
  for spec in \
    "post-worker-zero:post:s/|laneWorker=[^|]*/|laneWorker=0/" \
    "post-token-false:post:s/|laneTokenSame=[^|]*/|laneTokenSame=false/" \
    "pre-worker-one:pre:s/|laneWorker=[^|]*/|laneWorker=1/" \
    "post-worker-mismatch:post:s/|workerValue=[^|]*/|workerValue=0/" \
    "post-missing-token:post:s/|laneTokenSame=[^|]*//"; do
    local name rest which expr
    name="${spec%%:*}"
    rest="${spec#*:}"
    which="${rest%%:*}"
    expr="${rest#*:}"
    if [ "$which" = pre ]; then
      mutant="$(printf '%s' "$pre" | sed "$expr")"
      rc=0; ( wo3_detect "$mutant" "$post" ) >/dev/null 2>&1 || rc=$?
    else
      mutant="$(printf '%s' "$post" | sed "$expr")"
      rc=0; ( wo3_detect "$pre" "$mutant" ) >/dev/null 2>&1 || rc=$?
    fi
    [ "$rc" -eq 1 ] ||
      setup_error "WO3 detector self-control did not reject a near miss on $name (status $rc)"
  done
  wo3_detect "$pre" "$post" ||
    assertion_failed "rebound continuation observation relation failed" "pre: $pre" "post: $post"
  printf 'worker-observation-contract|WO3|preTid=%s|postTid=%s|preWorker=%s|postWorker=%s\n' \
    "$(field "$pre" firedTid)" "$(field "$post" firedTid)" \
    "$(field "$pre" laneWorker)" "$(field "$post" laneWorker)"
}

# ----------------------------------------------------------------------------------------------------------
# WO4 detector and same-run near-miss controls.
# ----------------------------------------------------------------------------------------------------------

wo4_detect() { # <record> <client-local-addr> <group-line>
  local line="$1" clientAddr="$2" groupLine="$3"
  wo_expect "$line" monoLanePresent some "WO4 monadic lane presence" || return 1
  wo_expect "$line" monoTokenSame true "WO4 monadic token same as executor owner token" || return 1
  wo_expect "$line" monoWorker 0 "WO4 monadic lane worker" || return 1
  wo_expect "$line" compiledLanePresent some "WO4 compiled lane presence" || return 1
  wo_expect "$line" compiledTokenSame true "WO4 compiled token same as executor owner token" || return 1
  wo_expect "$line" compiledWorker 0 "WO4 compiled lane worker" || return 1
  wo_equal "$line" compiledWorker monoWorker "WO4 compiled worker equals monadic worker" || return 1
  wo_expect "$line" monoWorkerPresent some "WO4 monadic worker? presence" || return 1
  wo_expect "$line" compiledWorkerPresent some "WO4 compiled worker? presence" || return 1
  wo_expect "$line" monoWorkerValue 0 "WO4 monadic worker? value" || return 1
  wo_expect "$line" compiledWorkerValue 0 "WO4 compiled worker? value" || return 1
  wo_equal "$line" compiledWorkerValue monoWorkerValue "WO4 compiled worker? equals monadic worker?" || return 1
  wo_expect "$line" monoTid "$(field "$line" metricTid0)" "WO4 monadic tid = metricTid0" || return 1
  wo_expect "$line" compiledTid "$(field "$line" metricTid0)" "WO4 compiled tid = metricTid0" || return 1
  wo_expect "$line" monoOutcome ok "WO4 monadic arm outcome" || return 1
  wo_expect "$line" compiledOutcome ok "WO4 compiled arm outcome" || return 1
  wo_expect "$line" peerAddrResult ok-some "WO4 owner-only peerAddr result" || return 1
  wo_expect "$line" peerAddr "$clientAddr" "WO4 peerAddr matches loopback client local address" || return 1
  wo_expect "$groupLine" group ok "WO4 group route outcome" || return 1
  return 0
}

run_wo4() {
  local log="$tmp/wo4.log" client="$tmp/wo4-client.log" port line clientAddr rc mutant
  start_driver WO4 "$log"
  # Wait for the route's ready address.
  local attempt ready=0
  for attempt in $(seq 1 1200); do
    if grep -Eq '^wo4\|ready=127\.0\.0\.1:[0-9]+$' "$log" 2>/dev/null; then ready=1; break; fi
    if ! kill -0 "$helper_pid" 2>/dev/null; then break; fi
    sleep 0.02
  done
  [ "$ready" -eq 1 ] ||
    setup_error "the route did not publish a ready address" "$(tail -n 20 "$log")"
  port="$(sed -n 's/^wo4|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
  if ! timeout 180 python3 - "$port" >"$client" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    local = sock.getsockname()
    eof = 0
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            eof = 1
            break
    print("wo4|client|localAddr=127.0.0.1:%d|eof=%d" % (local[1], eof), flush=True)
finally:
    sock.close()
PY
  then
    cleanup_helper
    setup_error "the loopback client did not run" "$(tail -n 20 "$client")"
  fi
  finish_driver "$log"
  local groupLine
  groupLine="$(line_for "$log" '^wo4\|group=' 'WO4 group outcome record')"
  line="$(line_for "$log" '^wo\|scenario=WO4\|' 'WO4')"
  clientAddr="$(sed -n 's/^wo4|client|localAddr=\(127\.0\.0\.1:[0-9][0-9]*\)|eof=1$/\1/p' "$client" | head -1)"
  [ -n "$clientAddr" ] ||
    setup_error "the loopback client produced no local address record" "$(cat "$client")"
  local -a cases=(
    "compiled-worker-one:$(printf '%s' "$line" | sed 's/|compiledWorker=0/|compiledWorker=1/')"
    "compiled-token-false:$(printf '%s' "$line" | sed 's/|compiledTokenSame=true/|compiledTokenSame=false/')"
    "worker-opt-mismatch:$(printf '%s' "$line" | sed 's/|compiledWorkerValue=0/|compiledWorkerValue=1/')"
    "peer-refused:$(printf '%s' "$line" | sed 's/|peerAddrResult=ok-some/|peerAddrResult=refused/')"
    "peer-addr-wrong:$(printf '%s' "$line" | sed 's/|peerAddr=127\.0\.0\.1:[0-9]*/|peerAddr=127.0.0.1:1/')"
    "missing-mono-tid:$(printf '%s' "$line" | sed 's/|monoTid=[^|]*//')"
  )
  for item in "${cases[@]}"; do
    local name="${item%%:*}" mut="${item#*:}"
    rc=0; ( wo4_detect "$mut" "$clientAddr" "$groupLine" ) >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "WO4 detector self-control did not reject a near miss on $name (status $rc)"
  done
  local groupMutant='wo4|group=error|errorKind=userError'
  rc=0; ( wo4_detect "$line" "$clientAddr" "$groupMutant" ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "WO4 detector self-control did not reject a near miss on group-route-error (status $rc)"
  wo4_detect "$line" "$clientAddr" "$groupLine" ||
    assertion_failed "monadic/compiled pinned owner-lane parity failed" \
      "record: $line" "client: $clientAddr" "group: $groupLine"
  printf 'worker-observation-contract|WO4|monoTid=%s|compiledTid=%s|peerAddr=%s\n' \
    "$(field "$line" monoTid)" "$(field "$line" compiledTid)" "$(field "$line" peerAddr)"
}

# ----------------------------------------------------------------------------------------------------------
# WO5 detector and same-run near-miss controls.
# ----------------------------------------------------------------------------------------------------------

wo5_detect() { # <record>
  local line="$1" pos w
  wo_expect "$line" compiledCompleted yes "WO5 compiled completion" || return 1
  wo_expect "$line" compiledLanePresent none "WO5 compiled lane presence" || return 1
  wo_expect "$line" compiledLaneValue none "WO5 compiled lane value" || return 1
  wo_expect "$line" compiledWorkerPresent none "WO5 compiled worker? presence" || return 1
  wo_expect "$line" compiledWorkerValue none "WO5 compiled worker? value" || return 1
  wo_expect "$line" liveLanePresent some "WO5 live lane presence" || return 1
  wo_expect "$line" liveTokenSame true "WO5 live token same" || return 1
  wo_expect "$line" liveWorkerPresent some "WO5 live worker? presence" || return 1
  [ "$(field "$line" liveLanePresent)" != "$(field "$line" compiledLanePresent)" ] ||
    { printf 'WO5: compiled and live lane presence agree\n' >&2; return 1; }
  [ "$(field "$line" liveWorkerPresent)" != "$(field "$line" compiledWorkerPresent)" ] ||
    { printf 'WO5: compiled and live worker presence agree\n' >&2; return 1; }
  w="$(field "$line" liveLaneWorker)"
  is_nat "$w" || { printf 'WO5 liveLaneWorker not decimal: %s\n' "$w" >&2; return 1; }
  [ "$w" -eq 0 ] || [ "$w" -eq 1 ] ||
    { printf 'WO5 liveLaneWorker out of range: %s\n' "$w" >&2; return 1; }
  case "$w" in
    0) pos="$(field "$line" metricTid0)" ;;
    1) pos="$(field "$line" metricTid1)" ;;
  esac
  wo_expect "$line" liveFiredTid "$pos" "WO5 liveFiredTid = metricTid<w>" || return 1
  wo_expect "$line" liveWorkerValue "$w" "WO5 live worker? value = w" || return 1
  return 0
}

run_wo5() {
  local log="$tmp/wo5.log" line rc mut item name
  start_driver WO5 "$log"
  finish_driver "$log"
  line="$(line_for "$log" '^wo\|scenario=WO5\|' 'WO5')"
  local -a cases=(
    "compiled-lane-some:$(printf '%s' "$line" | sed 's/|compiledLanePresent=none/|compiledLanePresent=some/')"
    "compiled-worker-some:$(printf '%s' "$line" | sed 's/|compiledWorkerPresent=none/|compiledWorkerPresent=some/')"
    "live-lane-none:$(printf '%s' "$line" | sed 's/|liveLanePresent=some/|liveLanePresent=none/')"
    "live-worker-mismatch:$(printf '%s' "$line" | sed 's/|liveWorkerValue=[^|]*/|liveWorkerValue=9/')"
    "live-tid-wrong:$(printf '%s' "$line" | sed 's/|liveFiredTid=[^|]*/|liveFiredTid=999999/')"
    "missing-live-worker:$(printf '%s' "$line" | sed 's/|liveWorkerPresent=[^|]*//')"
  )
  for item in "${cases[@]}"; do
    name="${item%%:*}"; mut="${item#*:}"
    rc=0; ( wo5_detect "$mut" ) >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] ||
      setup_error "WO5 detector self-control did not reject a near miss on $name (status $rc)"
  done
  wo5_detect "$line" ||
    assertion_failed "non-pinned compiled ownerless context relation failed" "record: $line"
  printf 'worker-observation-contract|WO5|compiledLane=%s|liveLane=%s|liveWorker=%s\n' \
    "$(field "$line" compiledLanePresent)" "$(field "$line" liveLanePresent)" \
    "$(field "$line" liveLaneWorker)"
}

# ----------------------------------------------------------------------------------------------------------
# WO6 — pure-text documentation/awaitability literal detector.
# ----------------------------------------------------------------------------------------------------------

wo6_para_file() { # <doc> <prefix> <out> — writes the bold-headed paragraph block; returns 0 if exactly one
  local doc="$1" pfx="$2" out="$3" count
  count="$(grep -Fc -- "$pfx" "$doc" || true)"
  awk -v pfx="$pfx" '
    BEGIN { inblock = 0 }
    {
      if (!inblock && index($0, pfx) == 1) {
        inblock = 1
        print
      } else if (inblock) {
        if ($0 == "") { exit }
        print
      }
    }
  ' "$doc" >"$out" || return 2
  [ "$count" -eq 1 ] || return 1
  [ -s "$out" ] || return 1
  return 0
}

wo6_para_separated() { # <doc> <prefix> — heading preceded by blank/start and followed by blank/EOF
  local doc="$1" pfx="$2"
  awk -v pfx="$pfx" '
    BEGIN { prevblank = 1; found = 0; ok = 0 }
    {
      if (!found && index($0, pfx) == 1) {
        found = 1
        if (prevblank) ok = 1
      }
      if (found && $0 == "") { if (ok) exit 0; else exit 1 }
      prevblank = ($0 == "")
    }
    END { if (found && ok) exit 0; exit 1 }
  ' "$doc"
}

wo6_file_bit() { # <doc> <literal>
  grep -Fq -- "$2" "$1"
}

wo6_line_count() { # <doc> <exact line>
  grep -Fxc -- "$2" "$1" || true
}

wo6_check_phrases() { # <doc> <block-file> <label> <phrase...>
  local doc="$1" block="$2" label="$3" phrase
  shift 3
  for phrase in "$@"; do
    if ! grep -Fq -- "$phrase" "$block"; then
      printf '%s: %s missing required claim: %s\n' "$doc" "$label" "$phrase" >>"$wo6_log"
      wo6_missing=1
    fi
  done
}

wo6_check_literal() { # <doc> <literal> <label>
  if ! wo6_file_bit "$1" "$2"; then
    printf '%s: %s missing retained literal: %s\n' "$1" "$3" "$2" >>"$wo6_log"
    wo6_missing=1
  fi
}

wo6_check_line_once() { # <doc> <exact line> <label>
  local n
  n="$(wo6_line_count "$1" "$2")"
  if [ "$n" -ne 1 ]; then
    printf '%s: %s exact line present %s times, expected once: %s\n' "$1" "$3" "$n" "$2" >>"$wo6_log"
    wo6_missing=1
  fi
}

wo6_check_row_status() { # <doc> <row-prefix> <label> <phrase...>
  local doc="$1" prefix="$2" label="$3" phrase count row status
  shift 3
  count="$(awk -v p="$prefix" 'index($0,p)==1 {n++} END {print n+0}' "$doc")"
  if [ "$count" -ne 1 ]; then
    printf '%s: %s row prefix present %s times, expected once: %s\n' \
      "$doc" "$label" "$count" "$prefix" >>"$wo6_log"
    wo6_missing=1
    return 0
  fi
  row="$(awk -v p="$prefix" 'index($0,p)==1 {print; exit}' "$doc")"
  status="$(printf '%s\n' "$row" | awk -F'|' '{print $3}')"
  for phrase in "$@"; do
    if ! printf '%s\n' "$status" | grep -Fq -- "$phrase"; then
      printf '%s: %s status cell missing required claim: %s\n' \
        "$doc" "$label" "$phrase" >>"$wo6_log"
      wo6_missing=1
    fi
  done
}

wo6_detect() { # <root> <scratch> <log>; return 0 held, 1 own-Then failure, 2 internal failure
  local root="$1" scratch="$2" wo6_log="$3"
  : >"$wo6_log" || return 2
  wo6_missing=0
  local iface="$root/docs/interface.md"
  local async="$root/docs/async-guide.md"
  local spec="$root/docs/design/12-machine-spec.md"
  local mach="$root/docs/design/07-compiled-machines.md"
  local rel path
  for rel in docs/interface.md docs/async-guide.md docs/design/12-machine-spec.md docs/design/07-compiled-machines.md; do
    path="$root/$rel"
    if [ ! -r "$path" ]; then
      printf '%s: required documentation file is missing or unreadable\n' "$rel" >>"$wo6_log"
      wo6_missing=1
    fi
  done
  mkdir -p "$scratch" || return 2

  local row_lane='| `LeanIn.Task.Async.currentOwnerLane?` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_worker='| `LeanIn.Task.Async.worker?` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_await='| `LeanIn.Task.Async.await` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_finally='| `LeanIn.Task.Async.finally` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_finally_with='| `LeanIn.Task.Async.finallyWith` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. Optional ordinary-completion finalizer-failure sink delivers `f bodyValue error` into an `Except IO.Error` result value (spawned bracket-task settlement); `none` rethrows; cancellation keeps the cleanup-result channel. |'
  local row_local='| `LeanIn.Task.Async.local` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_ofio='| `LeanIn.Task.Async.ofIO` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_push='| `LeanIn.Task.Async.push` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_resume='| `LeanIn.Task.Async.resumeShared` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_spawn='| `LeanIn.Task.Async.spawn` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_spawn_root='| `LeanIn.Task.Async.spawnRoot` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_withlocal='| `LeanIn.Task.Async.withLocal` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_recv_with='| `LeanIn.Runtime.PinnedConn.recvWith?` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_recv_async='| `LeanIn.Runtime.PinnedConn.recvAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_send='| `LeanIn.Runtime.PinnedConn.sendAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_send_all='| `LeanIn.Runtime.PinnedConn.sendAllAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'

  # --- docs/interface.md ---
  if [ -r "$iface" ]; then
    local table="$scratch/interface.table" taskop="$scratch/interface.taskop"
    awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
      "$iface" >"$table" || return 2
    awk '/^#### task-op$/{f=1;next} f && /^#### /{exit} f && /^\| /{print}' \
      "$iface" >"$taskop" || return 2
    local n
    n="$(grep -c '^#### ' "$table" || true)"
    if [ "$n" -ne 10 ]; then
      printf 'docs/interface.md: Awaitability table has %s class headings, expected 10\n' "$n" >>"$wo6_log"
      wo6_missing=1
    fi
    for pair in \
      "currentOwnerLane?:$row_lane" \
      "worker?:$row_worker"; do
      local label="${pair%%:*}" row="${pair#*:}"
      n="$(grep -Fxc -- "$row" "$taskop" || true)"
      if [ "$n" -ne 1 ]; then
        printf 'docs/interface.md: new task-op row %s present %s times, expected once: %s\n' \
          "$label" "$n" "$row" >>"$wo6_log"
        wo6_missing=1
      fi
    done
    local para="$scratch/interface.para"
    if ! wo6_para_file "$iface" '**Worker and owner-lane observations.**' "$para"; then
      printf 'docs/interface.md: missing or repeated paragraph heading: **Worker and owner-lane observations.**\n' >>"$wo6_log"
      wo6_missing=1
    else
      wo6_check_phrases docs/interface.md "$para" "§4 paragraph" \
        'LeanIn.Task.Async.currentOwnerLane? : Task.Async (Option (Sched.Executor.OwnerToken × Nat))' \
        'LeanIn.Task.Async.worker? : Task.Async (Option Nat)' \
        'Each is a step-local read at the step that runs, never at construction time; it is an observation, not a capability.' \
        '`currentOwnerLane?` answers `none` on `Ctx.unbound`, a synthetic context with no recorded identity, and an identity naming another executor; `worker?` answers `none` on `Ctx.unbound` and a synthetic context with no recorded worker metadata (`workerKnown = false`), and returns `some c.worker` whenever `workerKnown = true`, so a metadata-only synthetic context reports metadata while owner-lane identity is `none`.' \
        '`worker?` is writable scheduling metadata and must never be used for ownership or authorization; `currentOwnerLane?` is read-only identity.' \
        'A non-pinned compiled machine runs under the ownerless operation context and answers `none`, while a `PinnedConn`-carried pinned body observes the bound owner-lane context and connection owner lane.' \
        'Existing owner-lane and pinned-connection authorization rules are unchanged.'
    fi
    if ! wo6_para_separated "$iface" '**Worker and owner-lane observations.**'; then
      printf 'docs/interface.md: worker observation paragraph is not blank-line separated\n' >>"$wo6_log"
      wo6_missing=1
    fi
    wo6_check_literal "$iface" '82 concrete rows over MT01–MT48' "interface row-count" 
    for row in "$row_await" "$row_finally" "$row_finally_with" "$row_local" "$row_ofio" \
      "$row_push" "$row_resume" "$row_spawn" "$row_spawn_root" "$row_withlocal"; do
      wo6_check_line_once "$iface" "$row" "retained task-op row"
    done
    for row in "$row_recv_with" "$row_recv_async" "$row_send" "$row_send_all"; do
      wo6_check_line_once "$iface" "$row" "MA17-pinned row"
    done
    for lit in \
      '**A pinned connection exposes a controlled machine-awaitable receive.**' \
      '**A pinned connection exposes a plain machine-awaitable receive.**' \
      '**A pinned connection exposes machine-awaitable pinned sends.**' \
      '**A compiled awaited item routes raw IO step throws through the failure channel.**' \
      'This adds no public effect verb, `Awaitable` instance or awaitability table row' \
      '**Socket ownership as machine effects is an ownership-and-outcome contract over the existing machine-operable socket paths, not a new compiler form.**'; do
      wo6_check_literal "$iface" "$lit" "retained interface anchor"
    done
  fi

  # --- docs/async-guide.md ---
  if [ -r "$async" ]; then
    local para="$scratch/async.para"
    if ! wo6_para_file "$async" '**Worker and owner-lane observations.**' "$para"; then
      printf 'docs/async-guide.md: missing or repeated paragraph heading: **Worker and owner-lane observations.**\n' >>"$wo6_log"
      wo6_missing=1
    else
      wo6_check_phrases docs/async-guide.md "$para" "Worker and owner-lane observations paragraph" \
        'LeanIn.Task.Async.currentOwnerLane? : Task.Async (Option (Sched.Executor.OwnerToken × Nat))' \
        'LeanIn.Task.Async.worker? : Task.Async (Option Nat)' \
        'In a compiled body the spellings are `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.currentOwnerLane?))` and `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.worker?))`; the result type must be ascribed when the bound result crosses a suspension.' \
        'Monadic code composes these `Task.Async` values directly with bind/`do`; `Task.Async.await` applies to a spawned `Task` handle.' \
        'A pinned body observes the bound connection owner lane, while a non-pinned machine under the ownerless operation context is answering `none`.' \
        'It is an observation, not a capability, and adds no new classifier form, `Awaitable` instance or awaitability class.'
    fi
    if ! wo6_para_separated "$async" '**Worker and owner-lane observations.**'; then
      printf 'docs/async-guide.md: worker observation paragraph is not blank-line separated\n' >>"$wo6_log"
      wo6_missing=1
    fi
    local -a async_rows=(
      '| `Io.recvRaw c size` / `Io.recvRaw c`                    | `ByteArray` (end of stream closes the connection) |'
      '| `Io.recvTimeoutRaw c clock.schedule d size`             | `Option (Option ByteArray)`                       |'
      '| `Io.sendAllRaw c chunks` / `Io.sendRaw c bs`            | `Except IO.Error Unit`                            |'
      '| `Io.closeRaw c`                                         | `Bool` (whether the loop accepted the close)      |'
      '| `Io.sleepRaw sched d`                                   | `Unit`                                            |'
      '| `Io.acceptRaw l push`                                   | `Except IO.Error Conn`                            |'
      '| `Foo.run c …`                                           | the callee machine'\''s continuation payload         |'
      '| `Foo.spawn push c …`                                    | `RawCell payload` (the child'\''s completion handle) |'
      '| `Foo.spawnAwait push c …`                                | the callee machine'\''s result (no handle, no cell)  |'
      '| `callback <name>` (declared in the same body)           | the callback'\''s declared result type `R`           |'
      '| `RawCell.await h`                                       | the cell'\''s value                                  |'
      '| `RawCell.new` / `RawCell.resolve cell v`                | `RawCell α` / `Unit`                              |'
      '| `VM.selectRaw h0 h1`                                    | `Nat × α` (the winning index and value)           |'
      '| `LeanIn.Runtime.timerRaw push clock d cancel cell v`     | the retirement action (`IO Unit`)                 |'
      '| `LeanIn.Runtime.timeoutRaw push clock d body`            | `Option α` (α from the body'\''s mapping)            |'
      '| `VM.runAsync m`                                         | the interpreted machine'\''s result                  |'
      '| `LeanIn.Async.Machine.awaitOp` / `LeanIn.Async.awaitOp` | the selected `Awaitable` result type              |'
    )
    for row in "${async_rows[@]}"; do
      wo6_check_line_once "$async" "$row" "retained async-guide compiled-form table row"
    done
    for lit in \
      '**Pinned-body machines.**' \
      'its lowering is pinned-only' \
      '**Controlled pinned receive through the op route.**' \
      '**Plain pinned receive through the op route.**' \
      '**Pinned send through the op route.**' \
      'inlining' 'mergeBound' 'pruneDeadCaptures' 'no bound applied' 'threaded-parameter' \
      'opt-in' 'not effect verbs or attributes' 'tests/machine-inlining-contract.md' 'PERFORMANCE.md'; do
      wo6_check_literal "$async" "$lit" "retained async-guide anchor"
    done
  fi

  # --- docs/design/12-machine-spec.md ---
  if [ -r "$spec" ]; then
    local para="$scratch/spec.para"
    if ! wo6_para_file "$spec" '**Worker and owner-lane observations.**' "$para"; then
      printf 'docs/design/12-machine-spec.md: missing or repeated paragraph heading: **Worker and owner-lane observations.**\n' >>"$wo6_log"
      wo6_missing=1
    else
      wo6_check_phrases docs/design/12-machine-spec.md "$para" "op-route paragraph" \
        'The task-op observations already existed as public `Ctx` accessors, and the new public `Task.Async` wrappers add two task-op rows.' \
        'This adds no new classifier form, no `Awaitable` instance and no awaitability class.' \
        'A non-pinned compiled machine under the ownerless operation context answers `none`; a `PinnedConn`-carried pinned body observes the connection owner lane.' \
        'It is an observation, not a capability, and the existing owner-lane and pinned rules are unchanged.'
    fi
    if ! wo6_para_separated "$spec" '**Worker and owner-lane observations.**'; then
      printf 'docs/design/12-machine-spec.md: worker observation paragraph is not blank-line separated\n' >>"$wo6_log"
      wo6_missing=1
    fi
    wo6_check_row_status "$spec" \
      '| Raw IO step throws | **documented exclusion retained (not covered)**' \
      "CIG4 PR-g row" \
      'caller-supplied `Task.Async` item awaited by a non-pinned compiled machine is guarded' \
      'CIG1–CIG3'
    for lit in \
      '| Op-route await |' \
      '| Controlled pinned receive (`PinnedConn.recvWith?`) |' \
      '| Plain pinned receive (`PinnedConn.recvAsync`) |' \
      '| Plain pinned send (`PinnedConn.sendAsync`) |' \
      '| Vectored pinned send (`PinnedConn.sendAllAsync`) |' \
      '**Channel matrix — status of the seven cases.**' \
      '**Controlled pinned receive machine-op status.**' \
      '**Plain pinned receive machine-op status.**' \
      '**Machine-awaitable pinned send status.**' \
      'inlining' 'mergeBound' 'pruneDeadCaptures' 'no bound applied' 'threaded-parameter' \
      'opt-in' 'not effect verbs or attributes' 'tests/machine-inlining-contract.md' 'PERFORMANCE.md'; do
      wo6_check_literal "$spec" "$lit" "retained machine-spec anchor"
    done
  fi

  # --- docs/design/07-compiled-machines.md ---
  if [ -r "$mach" ]; then
    local para="$scratch/mach.para"
    if ! wo6_para_file "$mach" '**Worker and owner-lane observations.**' "$para"; then
      printf 'docs/design/07-compiled-machines.md: missing or repeated paragraph heading: **Worker and owner-lane observations.**\n' >>"$wo6_log"
      wo6_missing=1
    else
      wo6_check_phrases docs/design/07-compiled-machines.md "$para" "awaiting paragraph" \
        'The compiled task-op forms are `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.currentOwnerLane?))` and `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.worker?))`; the result type must be ascribed when the bound result crosses a suspension.' \
        'A pinned body observes the bound connection owner lane while a non-pinned compiled machine under the ownerless operation context is answering `none`.' \
        'The monadic equivalent is `Task.Async` bind / `Task.Async.await`.' \
        'This is an observation, not a capability, and adds no new compiled-form table row or classifier name.'
    fi
    if ! wo6_para_separated "$mach" '**Worker and owner-lane observations.**'; then
      printf 'docs/design/07-compiled-machines.md: worker observation paragraph is not blank-line separated\n' >>"$wo6_log"
      wo6_missing=1
    fi
    local -a mach_rows=(
      '| `Io.recvRaw c size`                                            | `ByteArray`; end of stream closes the connection |'
      '| `Io.recvTimeoutRaw c sched d size`, `Io.recvStallRaw c d size` | `Option (Except IO.Error (Option ByteArray))`    |'
      '| `Io.sendRaw c bs`, `Io.sendAllRaw c chunks`                    | `Except IO.Error Unit`                           |'
      '| `Io.closeRaw c`                                                | `Bool`                                           |'
      '| `Io.sleepRaw sched d`                                          | `Unit`                                           |'
      '| `Io.acceptRaw l push`                                          | `Except IO.Error Conn`                           |'
      '| `Foo.run c …`                                                                    | the callee'\''s result              |'
      '| `Foo.spawn push c …`                                                             | `RawCell (Except ε T)`           |'
      '| `RawCell.new`, `RawCell.await h`, `RawCell.resolve cell v`                       | `RawCell α`, `α`, `Unit`         |'
      '| `Runtime.selectRaw h0 h1` ([VM:133–149](../../LeanIn/Runtime/VM.lean#L133-L149)) | `Nat × α`                        |'
      '| `VM.runAsync m`                                                                  | the interpreted machine'\''s result |'
      '| `Op.read`/`send`/`sendAll`/`close` on an `Op.Interface`                          | the interface'\''s result types     |'
      '| `Machine.awaitOp push op`                                                        | the selected `Awaitable` result  |'
      '| `callback <name>` (declared in the same body)                                    | the callback'\''s declared result type |'
    )
    for row in "${mach_rows[@]}"; do
      wo6_check_line_once "$mach" "$row" "retained compiled-machines await table row"
    done
    for lit in \
      '## What you can await' \
      '**Guarded awaited-item raw throws.**' \
      'IntoRaise.ofIOError' \
      'No new public effect verb or awaitability table row is added' \
      'Compiled `finally do` finalizers run on that fail path before delivery' \
      '**Spawned bracket settlement and the optional failure sink.**' \
      'inlining' 'mergeBound' 'pruneDeadCaptures' 'no bound applied' 'threaded-parameter' \
      'opt-in' 'not effect verbs or attributes' 'tests/machine-inlining-contract.md' 'PERFORMANCE.md'; do
      wo6_check_literal "$mach" "$lit" "retained compiled-machines anchor"
    done
  fi

  [ "$wo6_missing" -eq 0 ] && return 0
  return 1
}

wo6_strip_heading_block() { # <file> <heading-prefix>
  local f="$1" pfx="$2"
  awk -v pfx="$pfx" '
    BEGIN { skipping = 0 }
    {
      if (!skipping && index($0, pfx) == 1) { skipping = 1; next }
      if (skipping) {
        if ($0 == "") skipping = 0
        next
      }
      print
    }
  ' "$f" >"$f.wo6tmp" && mv "$f.wo6tmp" "$f"
}

wo6_canonical() { # <src-root> <dst-root>
  local src="$1" dst="$2" rel file
  rm -rf "$dst"
  mkdir -p "$dst/docs/design" || return 2
  for rel in docs/interface.md docs/async-guide.md docs/design/12-machine-spec.md docs/design/07-compiled-machines.md; do
    cp "$src/$rel" "$dst/$rel" || return 2
  done
  # Replace any existing copies of the two new task-op rows with canonical ones inside #### task-op.
  local iface="$dst/docs/interface.md"
  local row_lane='| `LeanIn.Task.Async.currentOwnerLane?` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_worker='| `LeanIn.Task.Async.worker?` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  awk -v r1="$row_lane" -v r2="$row_worker" '$0 != r1 && $0 != r2 {print}' \
    "$iface" >"$iface.wo6tmp" && mv "$iface.wo6tmp" "$iface" || return 2
  awk -v r1="$row_lane" -v r2="$row_worker" '
    BEGIN { intask = 0; inserted = 0 }
    function insert_rows() { if (!inserted) { print r1; print r2; inserted = 1 } }
    /^#### task-op$/ { intask = 1; print; next }
    intask && /^#### / { insert_rows(); intask = 0; print; next }
    intask && !inserted && /^\| --- \| --- \| --- \|$/ { print; insert_rows(); next }
    { print }
    END { if (intask) insert_rows() }
  ' "$iface" >"$iface.wo6tmp" && mv "$iface.wo6tmp" "$iface" || return 2
  # Strip any existing worker-observation paragraph blocks and append the canonical ones.
  local iface_para='**Worker and owner-lane observations.** Both declarations are task-op observations: `LeanIn.Task.Async.currentOwnerLane? : Task.Async (Option (Sched.Executor.OwnerToken × Nat))` and `LeanIn.Task.Async.worker? : Task.Async (Option Nat)`. Each is a step-local read at the step that runs, never at construction time; it is an observation, not a capability. `currentOwnerLane?` answers `none` on `Ctx.unbound`, a synthetic context with no recorded identity, and an identity naming another executor; `worker?` answers `none` on `Ctx.unbound` and a synthetic context with no recorded worker metadata (`workerKnown = false`), and returns `some c.worker` whenever `workerKnown = true`, so a metadata-only synthetic context reports metadata while owner-lane identity is `none`. `worker?` is writable scheduling metadata and must never be used for ownership or authorization; `currentOwnerLane?` is read-only identity. A non-pinned compiled machine runs under the ownerless operation context and answers `none`, while a `PinnedConn`-carried pinned body observes the bound owner-lane context and connection owner lane. Existing owner-lane and pinned-connection authorization rules are unchanged.'
  local async_para='**Worker and owner-lane observations.** The task-op declarations are `LeanIn.Task.Async.currentOwnerLane? : Task.Async (Option (Sched.Executor.OwnerToken × Nat))` and `LeanIn.Task.Async.worker? : Task.Async (Option Nat)`. In a compiled body the spellings are `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.currentOwnerLane?))` and `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.worker?))`; the result type must be ascribed when the bound result crosses a suspension. Monadic code composes these `Task.Async` values directly with bind/`do`; `Task.Async.await` applies to a spawned `Task` handle. A pinned body observes the bound connection owner lane, while a non-pinned machine under the ownerless operation context is answering `none`. It is an observation, not a capability, and adds no new classifier form, `Awaitable` instance or awaitability class.'
  local spec_para='**Worker and owner-lane observations.** The task-op observations already existed as public `Ctx` accessors, and the new public `Task.Async` wrappers add two task-op rows. This adds no new classifier form, no `Awaitable` instance and no awaitability class. A non-pinned compiled machine under the ownerless operation context answers `none`; a `PinnedConn`-carried pinned body observes the connection owner lane. It is an observation, not a capability, and the existing owner-lane and pinned rules are unchanged.'
  local mach_para='**Worker and owner-lane observations.** The compiled task-op forms are `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.currentOwnerLane?))` and `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.worker?))`; the result type must be ascribed when the bound result crosses a suspension. A pinned body observes the bound connection owner lane while a non-pinned compiled machine under the ownerless operation context is answering `none`. The monadic equivalent is `Task.Async` bind / `Task.Async.await`. This is an observation, not a capability, and adds no new compiled-form table row or classifier name.'
  local spec="$dst/docs/design/12-machine-spec.md"
  local async="$dst/docs/async-guide.md"
  local mach="$dst/docs/design/07-compiled-machines.md"
  wo6_strip_heading_block "$iface" '**Worker and owner-lane observations.**' || return 2
  wo6_strip_heading_block "$async" '**Worker and owner-lane observations.**' || return 2
  wo6_strip_heading_block "$spec" '**Worker and owner-lane observations.**' || return 2
  wo6_strip_heading_block "$mach" '**Worker and owner-lane observations.**' || return 2
  printf '\n%s\n\n' "$iface_para" >>"$iface" || return 2
  printf '\n%s\n\n' "$async_para" >>"$async" || return 2
  printf '\n%s\n\n' "$spec_para" >>"$spec" || return 2
  printf '\n%s\n\n' "$mach_para" >>"$mach" || return 2
  return 0
}

wo6_expect() { # <expected> <root> <what>
  local expected="$1" root="$2" what="$3" rc=0
  ( wo6_detect "$root" "$tmp/wo6.self" "$tmp/wo6.self.log" ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq "$expected" ] ||
    setup_error "WO6 detector self-control $what (expected status $expected, got $rc)" \
      "detail: $(head -n 4 "$tmp/wo6.self.log" 2>/dev/null | tr '\n' ' ')"
}

wo6_mutant_fresh() { # <canonical> <mutant>
  rm -rf "$2"
  cp -a "$1" "$2" || setup_error "could not copy the WO6 canonical tree"
}

wo6_delete_line() { # <file> <exact line>
  local f="$1" line="$2"
  grep -vFx -- "$line" "$f" >"$f.wo6tmp" && mv "$f.wo6tmp" "$f" ||
    setup_error "could not delete a line from $f"
}

wo6_replace_text() { # <file> <old> <new>
  local f="$1" old="$2" new="$3"
  awk -v o="$old" -v n="$new" '{ p = index($0, o); if (p > 0) { $0 = substr($0, 1, p - 1) n substr($0, p + length(o)) } print }' \
    "$f" >"$f.wo6tmp" && mv "$f.wo6tmp" "$f" ||
    setup_error "could not replace text in $f"
}

wo6_replace_row_status() { # <file> <row-prefix> <old> <new>
  local f="$1" prefix="$2" old="$3" new="$4"
  awk -v p="$prefix" -v o="$old" -v n="$new" '
    index($0,p)==1 {
      count = split($0, parts, "|")
      pos = index(parts[3], o)
      if (pos > 0) {
        parts[3] = substr(parts[3], 1, pos - 1) n substr(parts[3], pos + length(o))
      }
      line = parts[1]
      for (i = 2; i <= count; i++) line = line "|" parts[i]
      print line
      next
    }
    { print }
  ' "$f" >"$f.wo6tmp" && mv "$f.wo6tmp" "$f" ||
    setup_error "could not replace row status text in $f"
}

wo6_self_controls() {
  local root="$1" canonical="$tmp/wo6.canonical" mutant="$tmp/wo6.mutant"
  wo6_canonical "$root" "$canonical" ||
    setup_error "could not stage the WO6 canonical documentation tree"
  wo6_expect 0 "$canonical" "did not accept the canonical documentation tree"

  # Near-miss controls: each mutates one required row, paragraph claim or retained anchor.
  local row_lane='| `LeanIn.Task.Async.currentOwnerLane?` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_local='| `LeanIn.Task.Async.local` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local row_new='| `LeanIn.Task.Async.worker?` | task-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_delete_line "$mutant/docs/interface.md" "$row_lane"
  wo6_expect 1 "$mutant" "did not reject a removed new currentOwnerLane? row"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_delete_line "$mutant/docs/interface.md" "$row_new"
  wo6_expect 1 "$mutant" "did not reject a removed new worker? row"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/interface.md" "observation, not a capability" "observation"
  wo6_expect 1 "$mutant" "did not reject a removed interface paragraph claim"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/interface.md" \
    '`worker?` answers `none` on `Ctx.unbound` and a synthetic context with no recorded worker metadata (`workerKnown = false`), and returns `some c.worker` whenever `workerKnown = true`, so a metadata-only synthetic context reports metadata while owner-lane identity is `none`.' \
    '`currentOwnerLane?` answers `none` on `Ctx.unbound`, a synthetic context with no recorded identity, and an identity naming another executor; `worker?` answers `none` on `Ctx.unbound`, a synthetic context with no recorded identity, and an identity naming another executor.'
  wo6_expect 1 "$mutant" "did not reject an overgeneralized interface worker? none condition"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_delete_line "$mutant/docs/interface.md" "$row_local"
  wo6_expect 1 "$mutant" "did not reject a removed retained task-op row"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/interface.md" "82 concrete rows over MT01–MT48" "82 rows"
  wo6_expect 1 "$mutant" "did not reject a removed interface row-count anchor"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/async-guide.md" \
    "no new classifier form, \`Awaitable\` instance or awaitability class" "no new form"
  wo6_expect 1 "$mutant" "did not reject a removed async-guide paragraph claim"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/design/12-machine-spec.md" \
    "existing owner-lane and pinned rules are unchanged" "unchanged"
  wo6_expect 1 "$mutant" "did not reject a removed machine-spec paragraph claim"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/design/07-compiled-machines.md" \
    "no new compiled-form table row or classifier name" "a row"
  wo6_expect 1 "$mutant" "did not reject a removed compiled-machines paragraph claim"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/design/07-compiled-machines.md" '**Guarded awaited-item raw throws.**' 'Guarded raw throws.'
  wo6_expect 1 "$mutant" "did not reject a removed compiled-machines retained anchor"

  # Swapped/inverted relation near-misses preserve every token while breaking the bound relation.
  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/async-guide.md" \
    'LeanIn.Task.Async.currentOwnerLane? : Task.Async (Option (Sched.Executor.OwnerToken × Nat))' \
    'LeanIn.Task.Async.currentOwnerLane? : Task.Async (Option Nat)'
  wo6_replace_text "$mutant/docs/async-guide.md" \
    'LeanIn.Task.Async.worker? : Task.Async (Option Nat)' \
    'LeanIn.Task.Async.worker? : Task.Async (Option (Sched.Executor.OwnerToken × Nat))'
  wo6_expect 1 "$mutant" "did not reject swapped async-guide signature/type pairs"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/interface.md" \
    '`worker?` is writable scheduling metadata and must never be used for ownership or authorization; `currentOwnerLane?` is read-only identity.' \
    '`currentOwnerLane?` is writable scheduling metadata and must never be used for ownership or authorization; `worker?` is read-only identity.'
  wo6_expect 1 "$mutant" "did not reject swapped interface metadata/identity roles"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/interface.md" \
    'A non-pinned compiled machine runs under the ownerless operation context and answers `none`, while a `PinnedConn`-carried pinned body observes the bound owner-lane context and connection owner lane.' \
    'A non-pinned compiled machine runs under the ownerless operation context and observes the bound owner-lane context and connection owner lane, while a `PinnedConn`-carried pinned body answers `none`.'
  wo6_expect 1 "$mutant" "did not reject inverted interface pinned/non-pinned relation"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/async-guide.md" \
    'Monadic code composes these `Task.Async` values directly with bind/`do`; `Task.Async.await` applies to a spawned `Task` handle.' \
    'Monadic code composes these `Task.Async` values directly with `Task.Async.await`; bind/`do` applies to a spawned `Task` handle.'
  wo6_expect 1 "$mutant" "did not reject inverted async-guide monadic composition distinction"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/async-guide.md" \
    'A pinned body observes the bound connection owner lane, while a non-pinned machine under the ownerless operation context is answering `none`.' \
    'A pinned body is answering `none`, while a non-pinned machine under the ownerless operation context observes the bound connection owner lane.'
  wo6_expect 1 "$mutant" "did not reject inverted async-guide pinned/non-pinned relation"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/design/12-machine-spec.md" \
    'A non-pinned compiled machine under the ownerless operation context answers `none`; a `PinnedConn`-carried pinned body observes the connection owner lane.' \
    'A non-pinned compiled machine under the ownerless operation context observes the connection owner lane; a `PinnedConn`-carried pinned body answers `none`.'
  wo6_expect 1 "$mutant" "did not reject inverted machine-spec pinned/non-pinned relation"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_text "$mutant/docs/design/07-compiled-machines.md" \
    'A pinned body observes the bound connection owner lane while a non-pinned compiled machine under the ownerless operation context is answering `none`.' \
    'A pinned body is answering `none` while a non-pinned compiled machine under the ownerless operation context observes the bound connection owner lane.'
  wo6_expect 1 "$mutant" "did not reject inverted compiled-machines pinned/non-pinned relation"

  # Retained rows and the CIG4 PR-g row status cell: deleting an unpinned row or moving a status phrase out of the row must fail.
  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_delete_line "$mutant/docs/async-guide.md" \
    '| `Io.recvTimeoutRaw c clock.schedule d size`             | `Option (Option ByteArray)`                       |'
  wo6_expect 1 "$mutant" "did not reject a removed retained async-guide compiled-form table row"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_delete_line "$mutant/docs/design/07-compiled-machines.md" \
    '| `Io.recvTimeoutRaw c sched d size`, `Io.recvStallRaw c d size` | `Option (Except IO.Error (Option ByteArray))`    |'
  wo6_expect 1 "$mutant" "did not reject a removed retained compiled-machines await table row"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_row_status "$mutant/docs/design/12-machine-spec.md" \
    '| Raw IO step throws | **documented exclusion retained (not covered)**' \
    'CIG1–CIG3' 'CIGx'
  wo6_expect 1 "$mutant" "did not reject a moved CIG4 PR-g row status phrase"

  wo6_mutant_fresh "$canonical" "$mutant"
  wo6_replace_row_status "$mutant/docs/design/12-machine-spec.md" \
    '| Raw IO step throws | **documented exclusion retained (not covered)**' \
    'caller-supplied `Task.Async` item awaited by a non-pinned compiled machine is guarded' 'guarded item'
  wo6_expect 1 "$mutant" "did not reject a removed CIG4 PR-g row status claim"
}

run_wo6() {
  local root="$repo_root" log="$tmp/wo6.log" rc=0
  wo6_self_controls "$root" || setup_error "WO6 detector self-controls failed"
  ( wo6_detect "$root" "$tmp/wo6.actual" "$log" ) || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'worker-observation-contract|WO6|docs=held\n'
    return 0
  fi
  if [ "$rc" -eq 1 ]; then
    assertion_failed "four-page worker observation documentation detector failed" \
      "$(cat "$log")"
  fi
  setup_error "WO6 detector internal failure (status $rc)" "$(cat "$log" 2>/dev/null || true)"
}

# ----------------------------------------------------------------------------------------------------------
# Scenario dispatch.
# ----------------------------------------------------------------------------------------------------------

case "$scenario" in
  WO6) run_wo6 ;;
  WO1 | WO2 | WO3 | WO4 | WO5)
    build_driver
    case "$scenario" in
      WO1) run_wo1 ;;
      WO2) run_wo2 ;;
      WO3) run_wo3 ;;
      WO4) run_wo4 ;;
      WO5) run_wo5 ;;
    esac
    ;;
esac

#!/usr/bin/env bash
#
# The pinned-body route and owner-lane delivery contract. See tests/machine-await-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/machine-await-contract.sh MA1
#
# MA1: a served pinned handler on worker 0 of a two-worker metered executor calls
# `(PinnedConn.route pc).run body`. The body records its thread, firing lane, the bound context built through
# the route's `newOpCtx` on the `PinnedConn` handed to it (worker, token match, wake, stop capability, owner
# match), routes stop registration and retirement, and its fixed value; the handler records the unbound
# contrast from `PinnedConn.route pc` before the run, the returned channel/value and its continuation thread.
#
# MA2: two one-carrier metered executors e0 and e1 each serve a public group route. Handler A on e0 stores its
# `PinnedConn` in a shared slot and runs its own route control; handler B on e1 calls
# `(PinnedConn.route pcA).run` on handler A's connection (different executor token, same worker index 0) and
# then runs the same route on its own connection as the same-run affirmative control. The foreign call throws
# a typed pinned error with the body unrun; the control body runs once on e1 worker 0 with its recorded value.
#
# Exit: 0 when the selected scenario's record and same-run controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, connection, missing/repeated/malformed record, or a
# detector self-control that did not reject its near miss).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_MACHINE_AWAIT_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_MACHINE_AWAIT_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  MA1 | MA2) ;;
  *)
    printf 'setup error: usage: %s MA1|MA2\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'machine-await-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'machine-await-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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
client_pids=()

cleanup_helper() {
  if [ -n "$helper_pid" ] && kill -0 "$helper_pid" 2>/dev/null; then
    kill "$helper_pid" 2>/dev/null || true
    wait "$helper_pid" 2>/dev/null || true
  fi
  helper_pid=""
  local pid
  for pid in "${client_pids[@]:-}"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  client_pids=()
}
trap 'cleanup_helper; rm -rf "$tmp"' EXIT

write_client_script() {
  cat >"$tmp/client.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])
mode = sys.argv[2]

sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    sock.settimeout(None)
    payload = b""
    if mode == "sent":
        payload = b"ma-probe\n"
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
}

helper_source() {
  cat >"$tmp/MachineAwaitContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

namespace MachineAwaitContract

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

/-- A first-wins tagged event: the handler side and the route's completion both signal it, so a waiter wakes on
either signal instead of hanging when the handler step cannot run. -/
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

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def actorTid (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) : IO String := do
  let tids ← metricTids e
  match listAt? tids i with
  | some t => pure (toString t)
  | none   => pure "none"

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

private def rowLine (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def readNat (cell : Std.Mutex Nat) : IO Nat := do
  cell.atomically do pure (← get)

/-- The public owner escape: run one IO action on the connection's owner through `PinnedConn.awaitLeaf`. -/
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

/-- Run one handler owner-only IO observation, catching a pinned refusal as `none`. -/
private def ownerTry {α : Type} (pc : Runtime.PinnedConn) (act : IO α) :
    Runtime.Pinned (Option α) :=
  Runtime.Pinned.handle
    (do
      let v ← ownerIO pc act
      pure (some v))
    (fun _ => pure none)

/-- Start the public group route on an ephemeral loopback port, publish `ma|ready<tag>=...`, and leave the
route running on its own task. The route prints `ma|group<tag>=...` when it returns and signals every done gate. -/
private def startRoute (e : Sched.Executor LeanIn.Task.Item 256) (carriers : Nat) (tag : String)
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
      | .ok () => say s!"ma|group{tag}=ok"
      | .error err =>
          say s!"ma|group{tag}=error|errorKind={errorKind err}|errorText={errorText err}") _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "machine-await-contract: the route published no address")
  say s!"ma|ready{tag}={addr}"
  pure server

/-- Call the route and keep the outer throw structurally apart from the returned body outcome. -/
private def attemptRun {α : Type}
    (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

private def printActorsMA1 (e : Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let w0 ← actorTid e 0
  let w1 ← actorTid e 1
  let caller ← tidNow
  say s!"ma|actors|worker0Tid={w0}|worker1Tid={w1}|callerTid={caller}"

private def printActorsMA2 (e0 e1 : Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let t0 ← actorTid e0 0
  let t1 ← actorTid e1 0
  let caller ← tidNow
  say s!"ma|actors|e0Worker0Tid={t0}|e1Worker0Tid={t1}|callerTid={caller}"

private def slotStore (m : Std.Mutex (Option Runtime.PinnedConn)) (pc : Runtime.PinnedConn) : IO Unit :=
  m.atomically do set (some pc : Option Runtime.PinnedConn)

private def slotTake (m : Std.Mutex (Option Runtime.PinnedConn)) : IO (Option Runtime.PinnedConn) :=
  m.atomically do pure (← get)

private def runMA1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let bodyRuns ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("bodyRuns", "0"), ("bodyTid", "none"), ("bodyValue", "none"),
    ("firingLane", "none"), ("firingWorker", "none"), ("firingTokenPresent", "no"),
    ("boundLane", "none"), ("boundLaneWorker", "none"), ("boundLaneTokenSame", "no"),
    ("boundWorker", "none"), ("boundWorkerKnown", "false"), ("boundTokenMatches", "no"),
    ("boundWake", "no"), ("boundStop", "no"), ("boundMatch", "none"),
    ("unboundLane", "none"), ("unboundStop", "none"),
    ("stopRegister", "none"), ("stopCancel", "none"), ("closedErrorKind", "none"),
    ("resultChannel", "none"), ("resultValue", "none"), ("error", "none"),
    ("errorMessage", ""), ("closed", "none"), ("resumeTid", "none")]
  let body : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun pc' =>
    ⟨fun k ctx => do
      let tid ← tidNow
      let n ← bodyRuns.atomically do
        let n ← get
        set (n + 1)
        pure (n + 1)
      let route := Runtime.PinnedConn.route pc'
      let opc ← route.newOpCtx (Runtime.sharedPush e)
      let lane? := LeanIn.Task.Ctx.currentOwnerLane? ctx
      let tok? := ctx.executorToken
      let firingLane := match lane? with
        | some _ => "some"
        | none   => "none"
      let firingWorker := match lane? with
        | some (_, w) => toString w
        | none        => "none"
      let firingTokenPresent := match tok? with
        | some _ => "yes"
        | none   => "no"
      let bLane? := LeanIn.Task.Ctx.currentOwnerLane? opc
      let boundLane := match bLane? with
        | some _ => "some"
        | none   => "none"
      let boundLaneWorker := match bLane? with
        | some (_, w) => toString w
        | none        => "none"
      let boundLaneTokenSame :=
        match bLane?, tok? with
        | some (lt, _), some ft =>
            if Sched.Executor.OwnerToken.same lt ft then "yes" else "no"
        | _, _ => "no"
      let boundTokenMatches :=
        match opc.executorToken, tok? with
        | some a, some b =>
            if Sched.Executor.OwnerToken.same a b then "yes" else "no"
        | _, _ => "no"
      let boundWake := match LeanIn.Task.Ctx.ownerWake? opc with
        | some _ => "yes"
        | none   => "no"
      let boundStop := match opc.ownerStop with
        | some _ => "yes"
        | none   => "no"
      let boundMatch ←
        match opc.ownerStop with
        | some cap =>
            match ← LeanIn.Task.Ctx.matchesCurrentOwnerStop opc cap with
            | some true  => pure "some-true"
            | some false => pure "some-false"
            | none       => pure "none"
        | none => pure "no-cap"
      let closedItem : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (pure ())
      let reg ← route.onStopItem closedItem
      let stopRegister := match reg with
        | some _ => "some"
        | none   => "none"
      let stopCancel ←
        match reg with
        | some id =>
            try
              route.cancelStop id
              pure "ok"
            catch _ => pure "error"
        | none => pure "none"
      let v := "ma1-body-value"
      rec.put "bodyRuns" (toString n)
      rec.put "bodyTid" (toString tid)
      rec.put "bodyValue" v
      rec.put "firingLane" firingLane
      rec.put "firingWorker" firingWorker
      rec.put "firingTokenPresent" firingTokenPresent
      rec.put "boundLane" boundLane
      rec.put "boundLaneWorker" boundLaneWorker
      rec.put "boundLaneTokenSame" boundLaneTokenSame
      rec.put "boundWorker" (toString opc.worker)
      rec.put "boundWorkerKnown" (if opc.workerKnown then "true" else "false")
      rec.put "boundTokenMatches" boundTokenMatches
      rec.put "boundWake" boundWake
      rec.put "boundStop" boundStop
      rec.put "boundMatch" boundMatch
      rec.put "stopRegister" stopRegister
      rec.put "stopCancel" stopCancel
      rec.put "closedErrorKind" (errorKind route.closedError)
      k (.ok v) ctx⟩
  let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do
      let r0 := Runtime.PinnedConn.route pc
      let opc0 ← r0.newOpCtx (Runtime.sharedPush e)
      rec.put "unboundLane"
        (match LeanIn.Task.Ctx.currentOwnerLane? opc0 with
          | some _ => "some"
          | none   => "none")
      rec.put "unboundStop"
        (match opc0.ownerStop with
          | some _ => "some"
          | none   => "none"))
    let res ← attemptRun ((Runtime.PinnedConn.route pc).run body)
    let _ ← ownerTry pc (do
      let tid ← tidNow
      rec.put "resumeTid" (toString tid)
      match res with
      | .error err =>
          rec.put "error" (errorKind err)
          rec.put "resultChannel" "thrown"
          rec.put "errorMessage" (errorText err)
      | .ok (.ok v) =>
          rec.put "error" "none"
          rec.put "resultChannel" "ok"
          rec.put "resultValue" v
      | .ok (.error err) =>
          rec.put "error" "none"
          rec.put "resultChannel" "exceptValue"
          rec.put "closed" "yes"
          rec.put "errorMessage" (errorText err))
    pure ()
  let server ← startRoute e 2 "0" handler []
  let _ ← IO.wait server
  printActorsMA1 e
  let line ← rowLine rec "ma1" [
    "bodyRuns", "bodyTid", "bodyValue", "firingLane", "firingWorker",
    "firingTokenPresent", "boundLane", "boundLaneWorker", "boundLaneTokenSame",
    "boundWorker", "boundWorkerKnown", "boundTokenMatches", "boundWake",
    "boundStop", "boundMatch", "unboundLane", "unboundStop", "stopRegister",
    "stopCancel", "closedErrorKind", "resultChannel", "resultValue", "error",
    "errorMessage", "closed", "resumeTid"]
  say line
  return 0

private def runMA2 : IO UInt32 := do
  let e0 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let slot ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let gateStored ← Gate.new
  let releaseGate ← Gate.new
  let foreignBodyRuns ← Std.Mutex.new 0
  let controlBodyRuns ← Std.Mutex.new 0
  let aControlRuns ← Std.Mutex.new 0
  let rec ← Rec.new [
    ("foreignChannel", "none"), ("foreignKind", "none"), ("foreignMessage", ""),
    ("foreignValue", "none"), ("foreignBodyRuns", "0"), ("foreignBodyTid", "none"),
    ("controlChannel", "none"), ("controlError", "none"), ("controlErrorMessage", ""),
    ("controlValue", "none"), ("controlBodyValue", "none"), ("controlBodyTid", "none"),
    ("controlBodyRuns", "0"), ("controlResumeTid", "none"),
    ("aControlChannel", "none"), ("aControlError", "none"), ("aControlValue", "none"),
    ("aControlBodyValue", "none"), ("aControlBodyTid", "none"), ("aControlRuns", "0"),
    ("aControlResumeTid", "none")]
  let foreignBody : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun _ =>
    ⟨fun k ctx => do
      let tid ← tidNow
      foreignBodyRuns.atomically do modify (fun n => n + 1)
      rec.put "foreignBodyTid" (toString tid)
      k (.ok "ma2-foreign-value") ctx⟩
  let controlBody : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun _ =>
    ⟨fun k ctx => do
      let tid ← tidNow
      controlBodyRuns.atomically do modify (fun n => n + 1)
      let v := "ma2-control-value"
      rec.put "controlBodyTid" (toString tid)
      rec.put "controlBodyValue" v
      k (.ok v) ctx⟩
  let aControlBody : Runtime.PinnedConn → LeanIn.Task.EAsync IO.Error String := fun _ =>
    ⟨fun k ctx => do
      let tid ← tidNow
      aControlRuns.atomically do modify (fun n => n + 1)
      let v := "ma2-a-control-value"
      rec.put "aControlBodyTid" (toString tid)
      rec.put "aControlBodyValue" v
      k (.ok v) ctx⟩
  let handlerA : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerTry pc (do
      slotStore slot pc
      Gate.signal gateStored "stored")
    let resA ← attemptRun ((Runtime.PinnedConn.route pc).run aControlBody)
    let _ ← ownerTry pc (do
      let tid ← tidNow
      rec.put "aControlResumeTid" (toString tid)
      match resA with
      | .error err =>
          rec.put "aControlChannel" "thrown"
          rec.put "aControlError" (errorKind err)
      | .ok (.ok v) =>
          rec.put "aControlChannel" "ok"
          rec.put "aControlError" "none"
          rec.put "aControlValue" v
      | .ok (.error err) =>
          rec.put "aControlChannel" "exceptValue"
          rec.put "aControlError" (errorKind err)
      let ar ← readNat aControlRuns
      rec.put "aControlRuns" (toString ar))
    let _ ← ownerTry pc (Gate.wait releaseGate)
    pure ()
  let handlerB : Runtime.PinnedConn → Runtime.Pinned Unit := fun pcB => do
    let _ ← ownerTry pcB (Gate.wait gateStored)
    let pcA_opt ← ownerTry pcB (slotTake slot)
    match pcA_opt with
    | some (some pcA) =>
        let fres ← attemptRun ((Runtime.PinnedConn.route pcA).run foreignBody)
        let _ ← ownerTry pcB (do
          match fres with
          | .error err =>
              rec.put "foreignChannel" "thrown"
              rec.put "foreignKind" (errorKind err)
              rec.put "foreignMessage" (errorText err)
          | .ok (.ok v) =>
              rec.put "foreignChannel" "ok"
              rec.put "foreignValue" v
          | .ok (.error err) =>
              rec.put "foreignChannel" "exceptValue"
              rec.put "foreignKind" (errorKind err)
              rec.put "foreignMessage" (errorText err)
          let fr ← readNat foreignBodyRuns
          rec.put "foreignBodyRuns" (toString fr))
        pure ()
    | _ => pure ()
    let cres ← attemptRun ((Runtime.PinnedConn.route pcB).run controlBody)
    let _ ← ownerTry pcB (do
      let tid ← tidNow
      rec.put "controlResumeTid" (toString tid)
      match cres with
      | .error err =>
          rec.put "controlChannel" "thrown"
          rec.put "controlError" (errorKind err)
          rec.put "controlErrorMessage" (errorText err)
      | .ok (.ok v) =>
          rec.put "controlChannel" "ok"
          rec.put "controlError" "none"
          rec.put "controlValue" v
      | .ok (.error err) =>
          rec.put "controlChannel" "exceptValue"
          rec.put "controlError" (errorKind err)
          rec.put "controlErrorMessage" (errorText err)
      let cr ← readNat controlBodyRuns
      rec.put "controlBodyRuns" (toString cr))
    let _ ← ownerTry pcB (Gate.signal releaseGate "released")
    pure ()
  let server0 ← startRoute e0 1 "0" handlerA [gateStored]
  let server1 ← startRoute e1 1 "1" handlerB [releaseGate]
  let _ ← IO.wait server0
  let _ ← IO.wait server1
  printActorsMA2 e0 e1
  let line ← rowLine rec "ma2" [
    "foreignChannel", "foreignKind", "foreignMessage", "foreignValue",
    "foreignBodyRuns", "foreignBodyTid", "controlChannel", "controlError",
    "controlErrorMessage", "controlValue", "controlBodyValue", "controlBodyTid",
    "controlBodyRuns", "controlResumeTid", "aControlChannel", "aControlError",
    "aControlValue", "aControlBodyValue", "aControlBodyTid", "aControlRuns",
    "aControlResumeTid"]
  say line
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MA1" :: _ => runMA1
  | "MA2" :: _ => runMA2
  | _ =>
      say "ma|usage=MA1|MA2"
      return 2

end MachineAwaitContract

public def main (args : List String) : IO UInt32 :=
  try
    MachineAwaitContract.main args
  catch err =>
    IO.eprintln s!"machine-await-contract: setup failure: {err}"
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
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  helper_source
  bounded_build lake env lean --stdin -c "$tmp/MachineAwaitContract.c" \
    <"$tmp/MachineAwaitContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/MachineAwaitContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/machineAwait" "$tmp/MachineAwaitContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/machineAwait" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/machineAwait"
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

client_run() {
  local port="$1" mode="$2" out="$3"
  if ! timeout "$((watchdog + 60))" python3 "$tmp/client.py" "$port" "$mode" >"$out" 2>&1; then
    setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
  fi
}

start_client() {
  local port="$1" mode="$2" out="$3"
  timeout "$((watchdog + 60))" python3 "$tmp/client.py" "$port" "$mode" >"$out" 2>&1 &
  client_pids+=("$!")
}

wait_client() {
  local pid="$1" out="$2" rc
  wait "$pid"
  rc=$?
  [ "$rc" -eq 0 ] || setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
}

start_scenario() {
  local name="$1" log="$2"
  : >"$log"
  timeout "$watchdog" "$driver" "$name" >"$log" 2>&1 &
  helper_pid=$!
}

ready_port() {
  local log="$1" tag="$2" wrc port
  wait_for_line "$log" "^ma\|ready${tag}=127\.0\.0\.1:[0-9]+$" "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address for route $tag" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address for route $tag" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n "s/^ma|ready${tag}=127\\.0\\.0\\.1:\\([0-9][0-9]*\\)\$/\\1/p" "$log" | head -1)"
  [ -n "$port" ] || setup_error "the ready address for route $tag could not be read" "$(tail -n 20 "$log")"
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
  local file="$1" pattern="$2" what="$3" count line
  count="$(grep -Ec "$pattern" "$file" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$what: expected exactly one record (found $count)" "output: $(tail -n 30 "$file")"
  line="$(grep -E "$pattern" "$file" | head -1)"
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
  local log="$1" tag="$2" n
  n="$(grep -c "^ma|group${tag}=ok\$" "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "route $tag did not report one clean completion (found $n)" \
      "$(grep "^ma|group${tag}=" "$log" || true)" "$(tail -n 20 "$log")"
}

actors_row_ma1() {
  local line
  line="$(one_row "$1" '^ma\|actors\|worker0Tid=' 'the actors record')"
  require_nat "$line" "the actors record" worker0Tid worker1Tid callerTid
  printf '%s' "$line"
}

actors_row_ma2() {
  local line
  line="$(one_row "$1" '^ma\|actors\|e0Worker0Tid=' 'the actors record')"
  require_nat "$line" "the actors record" e0Worker0Tid e1Worker0Tid callerTid
  printf '%s' "$line"
}

check_actors_distinct_ma1() {
  local actors="$1"
  [ "$(field "$actors" worker0Tid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the two workers recorded one thread id; the scenario was not staged" "actors: $actors"
  [ "$(field "$actors" callerTid)" != "$(field "$actors" worker0Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" worker1Tid)" ] ||
    setup_error "the caller thread is a carrier thread; the off-carrier caller was not staged" \
      "actors: $actors"
}

check_actors_distinct_ma2() {
  local actors="$1"
  [ "$(field "$actors" e0Worker0Tid)" != "$(field "$actors" e1Worker0Tid)" ] ||
    setup_error "the two executors recorded one worker-0 thread id; the scenario was not staged" \
      "actors: $actors"
  [ "$(field "$actors" callerTid)" != "$(field "$actors" e0Worker0Tid)" ] &&
    [ "$(field "$actors" callerTid)" != "$(field "$actors" e1Worker0Tid)" ] ||
    setup_error "the caller thread is a carrier thread; the off-carrier caller was not staged" \
      "actors: $actors"
}

# ma1_core <record> <actors> — the scenario's own relational assertions; exits 1 at a failed Then, 2 at a
# malformed observation. Called directly for the selected run and in a subshell on near-miss mutants.
ma1_core() {
  local line="$1" actors="$2" body_runs body_value
  require_nat "$line" "MA1's record" bodyRuns
  body_runs="$(field "$line" bodyRuns)"
  [ "$body_runs" = "1" ] ||
    assertion_failed "the body ran $body_runs time(s), not exactly once" "record: $line"
  [ "$(field "$line" bodyTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "the body's first step did not run on worker 0's carrier thread" \
      "bodyTid=$(field "$line" bodyTid)" "worker0Tid=$(field "$actors" worker0Tid)" "record: $line"
  [ "$(field "$line" firingLane)" = "some" ] ||
    assertion_failed "the body's firing lane was not present" \
      "firingLane=$(field "$line" firingLane)" "record: $line"
  [ "$(field "$line" firingTokenPresent)" = "yes" ] ||
    assertion_failed "the body's firing context carried no executor token" \
      "firingTokenPresent=$(field "$line" firingTokenPresent)" "record: $line"
  [ "$(field "$line" firingWorker)" = "0" ] ||
    assertion_failed "the body's firing lane worker did not equal worker 0's index" \
      "firingWorker=$(field "$line" firingWorker)" "worker0Tid=$(field "$actors" worker0Tid)" \
      "record: $line"
  [ "$(field "$line" boundLane)" = "some" ] ||
    assertion_failed "the bound route context carried no current owner lane" \
      "boundLane=$(field "$line" boundLane)" "record: $line"
  [ "$(field "$line" boundLaneWorker)" = "$(field "$line" firingWorker)" ] ||
    assertion_failed "the bound lane worker did not equal the firing lane worker" \
      "boundLaneWorker=$(field "$line" boundLaneWorker)" \
      "firingWorker=$(field "$line" firingWorker)" "record: $line"
  [ "$(field "$line" boundLaneTokenSame)" = "yes" ] ||
    assertion_failed "the bound lane token did not equal the firing context's executor token" \
      "boundLaneTokenSame=$(field "$line" boundLaneTokenSame)" "record: $line"
  [ "$(field "$line" boundWorker)" = "$(field "$line" firingWorker)" ] ||
    assertion_failed "the bound operation context worker did not equal the firing lane worker" \
      "boundWorker=$(field "$line" boundWorker)" "firingWorker=$(field "$line" firingWorker)" \
      "record: $line"
  [ "$(field "$line" boundWorkerKnown)" = "true" ] ||
    assertion_failed "the bound operation context did not claim a known worker" \
      "boundWorkerKnown=$(field "$line" boundWorkerKnown)" "record: $line"
  [ "$(field "$line" boundTokenMatches)" = "yes" ] ||
    assertion_failed "the bound operation context token did not match the firing context token" \
      "boundTokenMatches=$(field "$line" boundTokenMatches)" "record: $line"
  [ "$(field "$line" boundWake)" = "yes" ] ||
    assertion_failed "the bound operation context carried no owner-wake route" \
      "boundWake=$(field "$line" boundWake)" "record: $line"
  [ "$(field "$line" boundStop)" = "yes" ] ||
    assertion_failed "the bound operation context carried no owner stop capability" \
      "boundStop=$(field "$line" boundStop)" "record: $line"
  [ "$(field "$line" boundMatch)" = "some-true" ] ||
    assertion_failed "the bound operation context did not match its own owner stop on the owner lane" \
      "boundMatch=$(field "$line" boundMatch)" "record: $line"
  [ "$(field "$line" unboundLane)" = "none" ] ||
    assertion_failed "the unbound contrast already carried a current owner lane" \
      "unboundLane=$(field "$line" unboundLane)" "record: $line"
  [ "$(field "$line" unboundStop)" = "none" ] ||
    assertion_failed "the unbound contrast already carried an owner stop capability" \
      "unboundStop=$(field "$line" unboundStop)" "record: $line"
  [ "$(field "$line" stopRegister)" = "some" ] ||
    assertion_failed "the route's stop verb did not register a closed item" \
      "stopRegister=$(field "$line" stopRegister)" "record: $line"
  [ "$(field "$line" stopCancel)" = "ok" ] ||
    assertion_failed "the route's stop retirement did not report ok" \
      "stopCancel=$(field "$line" stopCancel)" "record: $line"
  [ "$(field "$line" closedErrorKind)" = "userError" ] ||
    assertion_failed "the route's closed error was not a typed userError" \
      "closedErrorKind=$(field "$line" closedErrorKind)" "record: $line"
  [ "$(field "$line" resultChannel)" = "ok" ] ||
    assertion_failed "the route's value channel arrived as '$(field "$line" resultChannel)', not ok" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  body_value="$(field "$line" bodyValue)"
  [ "$body_value" != "none" ] && [ -n "$body_value" ] ||
    setup_error "the body recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" resultValue)" = "$body_value" ] ||
    assertion_failed "the body's value did not cross unchanged" \
      "resultValue=$(field "$line" resultValue)" "bodyValue=$body_value" "record: $line"
  [ "$(field "$line" error)" = "none" ] ||
    assertion_failed "the route run recorded an outer error '$(field "$line" error)'" \
      "errorMessage=$(field "$line" errorMessage)" "record: $line"
  [ "$(field "$line" closed)" = "none" ] ||
    assertion_failed "the route reported a closed settlement" \
      "closed=$(field "$line" closed)" "record: $line"
  [ "$(field "$line" resumeTid)" = "$(field "$actors" worker0Tid)" ] ||
    assertion_failed "the handler's continuation did not run on the connection owner thread" \
      "resumeTid=$(field "$line" resumeTid)" "worker0Tid=$(field "$actors" worker0Tid)" \
      "record: $line"
  return 0
}

expect_ma1_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma1_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA1 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma1_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|bodyTid=[^|]*/|bodyTid=999999/')"
  expect_ma1_rejected "$mutant" "$actors" "bodyTid"
  mutant="$(printf '%s' "$line" | sed 's/|boundStop=[^|]*/|boundStop=no/')"
  expect_ma1_rejected "$mutant" "$actors" "boundStop"
  mutant="$(printf '%s' "$line" | sed 's/|boundMatch=[^|]*/|boundMatch=some-false/')"
  expect_ma1_rejected "$mutant" "$actors" "boundMatch"
  mutant="$(printf '%s' "$line" | sed 's/|unboundLane=[^|]*/|unboundLane=some/')"
  expect_ma1_rejected "$mutant" "$actors" "unboundLane"
  mutant="$(printf '%s' "$line" | sed 's/|stopCancel=[^|]*/|stopCancel=error/')"
  expect_ma1_rejected "$mutant" "$actors" "stopCancel"
  mutant="$(printf '%s' "$line" | sed 's/|resultChannel=[^|]*/|resultChannel=exceptValue/')"
  expect_ma1_rejected "$mutant" "$actors" "resultChannel"
  mutant="$(printf '%s' "$line" | sed 's/|closed=[^|]*/|closed=yes/')"
  expect_ma1_rejected "$mutant" "$actors" "closed"
}

check_ma1() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma1\|' "MA1's record")"
  actors="$(actors_row_ma1 "$log")"
  ma1_self_controls "$line" "$actors"
  ma1_core "$line" "$actors"
  printf 'machine-await-contract|MA1|bodyTid=%s|firingWorker=%s|boundMatch=%s|stopCancel=%s|resultValue=%s|resumeTid=%s\n' \
    "$(field "$line" bodyTid)" "$(field "$line" firingWorker)" "$(field "$line" boundMatch)" \
    "$(field "$line" stopCancel)" "$(field "$line" resultValue)" "$(field "$line" resumeTid)"
}

# ma2_core <record> <actors> — the scenario's own relational assertions; exits 1 at a failed Then, 2 at a
# malformed observation. Called directly for the selected run and in a subshell on near-miss mutants.
ma2_core() {
  local line="$1" actors="$2" control_body_value
  require_nat "$line" "MA2's record" foreignBodyRuns controlBodyRuns
  [ "$(field "$line" foreignChannel)" = "thrown" ] ||
    assertion_failed "the foreign route run arrived as '$(field "$line" foreignChannel)', not a thrown error" \
      "foreignMessage=$(field "$line" foreignMessage)" "record: $line"
  [ "$(field "$line" foreignKind)" = "userError" ] ||
    assertion_failed "the foreign route run's thrown error was '$(field "$line" foreignKind)', not a typed userError" \
      "record: $line"
  [ "$(field "$line" foreignBodyRuns)" = "0" ] ||
    assertion_failed "the refused foreign body ran $(field "$line" foreignBodyRuns) time(s), expected 0" \
      "foreignBodyTid=$(field "$line" foreignBodyTid)" "record: $line"
  [ "$(field "$line" controlBodyRuns)" = "1" ] ||
    assertion_failed "the control body ran $(field "$line" controlBodyRuns) time(s), not exactly once" \
      "record: $line"
  [ "$(field "$line" controlBodyTid)" = "$(field "$actors" e1Worker0Tid)" ] ||
    assertion_failed "the control body did not run on e1's worker-0 carrier thread" \
      "controlBodyTid=$(field "$line" controlBodyTid)" \
      "e1Worker0Tid=$(field "$actors" e1Worker0Tid)" "record: $line"
  [ "$(field "$line" controlChannel)" = "ok" ] ||
    assertion_failed "the control route run arrived as '$(field "$line" controlChannel)', not ok" \
      "controlErrorMessage=$(field "$line" controlErrorMessage)" "record: $line"
  [ "$(field "$line" controlError)" = "none" ] ||
    assertion_failed "the control route run recorded an outer error '$(field "$line" controlError)'" \
      "controlErrorMessage=$(field "$line" controlErrorMessage)" "record: $line"
  control_body_value="$(field "$line" controlBodyValue)"
  [ "$control_body_value" != "none" ] && [ -n "$control_body_value" ] ||
    setup_error "the control body recorded no value; the value relation was not staged" "record: $line"
  [ "$(field "$line" controlValue)" = "$control_body_value" ] ||
    assertion_failed "the control body's value did not cross unchanged" \
      "controlValue=$(field "$line" controlValue)" \
      "controlBodyValue=$control_body_value" "record: $line"
  return 0
}

expect_ma2_rejected() {
  local mutant="$1" actors="$2" what="$3" rc
  ( ma2_core "$mutant" "$actors" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "MA2 detector self-control did not reject a near miss on $what (status $rc)" \
      "mutant: $mutant"
}

ma2_self_controls() {
  local line="$1" actors="$2" mutant
  mutant="$(printf '%s' "$line" | sed 's/|foreignChannel=[^|]*/|foreignChannel=exceptValue/')"
  expect_ma2_rejected "$mutant" "$actors" "foreignChannel"
  mutant="$(printf '%s' "$line" | sed 's/|foreignKind=[^|]*/|foreignKind=other/')"
  expect_ma2_rejected "$mutant" "$actors" "foreignKind"
  mutant="$(printf '%s' "$line" | sed 's/|foreignBodyRuns=[^|]*/|foreignBodyRuns=1/')"
  expect_ma2_rejected "$mutant" "$actors" "foreignBodyRuns"
  mutant="$(printf '%s' "$line" | sed 's/|controlBodyTid=[^|]*/|controlBodyTid=999999/')"
  expect_ma2_rejected "$mutant" "$actors" "controlBodyTid"
  mutant="$(printf '%s' "$line" | sed 's/|controlValue=[^|]*/|controlValue=mutated-value/')"
  expect_ma2_rejected "$mutant" "$actors" "controlValue"
  mutant="$(printf '%s' "$line" | sed 's/|controlChannel=[^|]*/|controlChannel=thrown/')"
  expect_ma2_rejected "$mutant" "$actors" "controlChannel"
  mutant="$(printf '%s' "$line" | sed 's/|controlError=[^|]*/|controlError=userError/')"
  expect_ma2_rejected "$mutant" "$actors" "controlError"
}

check_ma2() {
  local log="$1" line actors
  line="$(one_row "$log" '^ma2\|' "MA2's record")"
  actors="$(actors_row_ma2 "$log")"
  ma2_self_controls "$line" "$actors"
  ma2_core "$line" "$actors"
  printf 'machine-await-contract|MA2|foreignChannel=%s|foreignBodyRuns=%s|controlBodyTid=%s|controlChannel=%s|controlValue=%s\n' \
    "$(field "$line" foreignChannel)" "$(field "$line" foreignBodyRuns)" \
    "$(field "$line" controlBodyTid)" "$(field "$line" controlChannel)" \
    "$(field "$line" controlValue)"
}

run_ma1() {
  local log="$tmp/ma1.log" port
  out="$log"
  start_scenario MA1 "$log"
  port="$(ready_port "$log" 0)"
  client_run "$port" hold "$tmp/ma1-client.log"
  finish_scenario "$log"
  require_group_ok "$log" 0
  check_actors_distinct_ma1 "$(actors_row_ma1 "$log")"
  check_ma1 "$log"
}

run_ma2() {
  local log="$tmp/ma2.log" port0 port1 pid0 pid1
  out="$log"
  start_scenario MA2 "$log"
  port0="$(ready_port "$log" 0)"
  port1="$(ready_port "$log" 1)"
  start_client "$port0" hold "$tmp/ma2-client0.log"
  pid0="${client_pids[${#client_pids[@]}-1]}"
  start_client "$port1" hold "$tmp/ma2-client1.log"
  pid1="${client_pids[${#client_pids[@]}-1]}"
  finish_scenario "$log"
  wait_client "$pid0" "$tmp/ma2-client0.log"
  wait_client "$pid1" "$tmp/ma2-client1.log"
  require_group_ok "$log" 0
  require_group_ok "$log" 1
  check_actors_distinct_ma2 "$(actors_row_ma2 "$log")"
  check_ma2 "$log"
}

write_client_script
build_driver

case "$scenario" in
  MA1) run_ma1 ;;
  MA2) run_ma2 ;;
esac

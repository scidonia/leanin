#!/usr/bin/env bash
#
# Pinned-connection awaited completion owner-lane contract. See tests/pinned-await-owner-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-await-owner-contract.sh PA1
#
# PA1-PA4: a served pinned handler on worker 0 of a two-worker metered executor awaits the public
# `PinnedConn.recv`, `PinnedConn.send`, `PinnedConn.sendAll` or `PinnedConn.shutdown` while worker 0's LIFO
# allowance is exhausted by a three-item high-priority chain and a marker item occupies worker 0's ring. A
# pre-queued worker-1 probe waits for the marker's `flushDone` signal, pushes a release item onto the shared
# inject, and returns. The marker signals `flushDone` and waits for the release item's `markerRelease`. After
# the awaited operation returns, the handler calls the owner-gated `PinnedConn.peerAddr` and runs a shared step
# that records the thread the continuation resumed on before `Pinned.awaitShared` hands back to the owner lane.
# The scenario asserts, with the same-run affirmative controls, that the continuation resumes on the
# connection's owner thread and worker, the following owner-gated call is not refused, and the run completes
# without a hang.
#
# Exit: 0 when the selected scenario's record and same-run controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, connection, missing/repeated/malformed record, or a
# control the fixture could not stage).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_AWAIT_OWNER_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_AWAIT_OWNER_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PA1 | PA2 | PA3 | PA4) ;;
  *)
    printf 'setup error: usage: %s PA1|PA2|PA3|PA4\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-await-owner-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-await-owner-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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

hex_of() {
  printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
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

write_client_script() {
  cat >"$tmp/client.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])
send_hex = sys.argv[2]
payload = bytes.fromhex(send_hex) if send_hex else b""

sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    sock.settimeout(60)
    if payload:
        sock.sendall(payload)
    reply = b""
    eof = 0
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            eof = 1
            break
        reply += chunk
    print("client|sentHex=%s|sentLen=%d|replyHex=%s|replyLen=%d|eof=%d"
          % (payload.hex(), len(payload), reply.hex(), len(reply), eof))
finally:
    sock.close()
PY
}

helper_source() {
  cat >"$tmp/PinnedAwaitOwnerContract.lean" <<'LEAN'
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

private structure Cell (α : Type) where
  m : Std.Mutex α

private def Cell.new (v : α) : IO (Cell α) := do
  return { m := ← Std.Mutex.new v }

private def Cell.put (c : Cell α) (v : α) : IO Unit := do
  c.m.atomically do set v

private def Cell.read (c : Cell α) : IO α := do
  c.m.atomically do pure (← get)

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def boolText (b : Bool) : String := if b then "1" else "0"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => oneLine msg
  | _              => oneLine (toString e)

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Lower-case hexadecimal of every byte, with no separators. -/
private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def sendPayload : ByteArray := "pinned-await-send".toUTF8
private def chunkA : ByteArray := "pinned-await-".toUTF8
private def chunkB : ByteArray := "send-all".toUTF8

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

/-- Wait for the public pinned-lane depth to show the resolution item the awaited completion commits, driving
the calling carrier's loop and reading the public snapshot. The bound only turns a staging failure into a setup
error; no elapsed time is observed. -/
private partial def pinnedFence (e : Sched.Executor LeanIn.Task.Item 256) : Nat → IO Unit
  | 0 =>
      throw (IO.userError
        "pinned-await-owner-contract: the pinned-lane depth fence expired before a resolution item appeared")
  | fuel + 1 => do
      let snap ← e.snapshot
      match listAt? snap.pinned 0 with
      | some d =>
          if d > 0 then pure ()
          else do
            let _ ← Runtime.Io.driveOnce true
            pinnedFence e fuel
      | none =>
          throw (IO.userError "pinned-await-owner-contract: the executor snapshot named no worker 0 lane")

/-- A three-item `.high` chain: each link spawns the next on the owner's LIFO slot and returns; the last link
drives the owner's loop until the public pinned-lane depth shows the awaited completion's resolution item. -/
private partial def chainStep (e : Sched.Executor LeanIn.Task.Item 256) (depth : Nat) :
    LeanIn.Task.Async Unit := do
  if depth > 0 then
    let _ ← LeanIn.Task.Async.ofIO (Runtime.Spawn.spawn e .high (chainStep e (depth - 1)))
    pure ()
  else
    LeanIn.Task.Async.ofIO (pinnedFence e 200000)

private structure Obs where
  ownerTid    : Cell (Option Nat)
  ownerWorker : Cell (Option Nat)
  metric0Tid  : Cell (Option Nat)
  metric1Tid  : Cell (Option Nat)
  ownerPeer   : Cell String
  markerRan   : Cell Bool
  releaseRan  : Cell Bool
  peerRefused : Cell (Option Nat)
  resumeTid   : Cell (Option Nat)
  opClass     : Cell String
  opHex       : Cell String
  opLen       : Cell Nat

private def Obs.new : IO Obs := do
  return {
    ownerTid    := ← Cell.new (none : Option Nat)
    ownerWorker := ← Cell.new (none : Option Nat)
    metric0Tid  := ← Cell.new (none : Option Nat)
    metric1Tid  := ← Cell.new (none : Option Nat)
    ownerPeer   := ← Cell.new "none"
    markerRan   := ← Cell.new false
    releaseRan  := ← Cell.new false
    peerRefused := ← Cell.new (none : Option Nat)
    resumeTid   := ← Cell.new (none : Option Nat)
    opClass     := ← Cell.new "none"
    opHex       := ← Cell.new ""
    opLen       := ← Cell.new (0 : Nat)
  }

private structure OpOutcome where
  cls : String
  hex : String
  len : Nat

private def recordShared (obs : Obs) (opClass opHex : String) (opLen peerRefused : Nat) :
    Runtime.Shared (Except IO.Error Unit) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do
      let tid ← tidNow
      obs.resumeTid.put (some tid)
      obs.opClass.put opClass
      obs.opHex.put opHex
      obs.opLen.put opLen
      obs.peerRefused.put (some peerRefused)
      k () ctx⟩)

private def makeBody (scenario : String) (e : Sched.Executor LeanIn.Task.Item 256)
    (flushDone markerRelease : Event) (obs : Obs) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  -- Same-run affirmative control for the owner-gated operation: on the owner lane this call succeeds.
  let peerAttempt : Runtime.Pinned (Except IO.Error (Option Std.Net.SocketAddress)) := do
    let a ← Runtime.PinnedConn.peerAddr pc
    pure (.ok a)
  let peerRes ← Runtime.Pinned.handle peerAttempt (fun err => pure (.error err))
  let ownerPeer :=
    match peerRes with
    | .ok (some _) => "some"
    | .ok none     => "none"
    | .error _     => "refused"
  ownerIO pc (do
      let tid ← tidNow
      let tids ← metricTids e
      let route := Runtime.PinnedConn.route pc
      let opc ← route.newOpCtx (Runtime.sharedPush e)
      obs.ownerTid.put (some tid)
      obs.ownerWorker.put opc.worker?
      obs.metric0Tid.put (listAt? tids 0)
      obs.metric1Tid.put (listAt? tids 1)
      obs.ownerPeer.put ownerPeer
      let markerItem : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (do
          Event.signal flushDone
          Event.wait markerRelease
          obs.markerRan.put true)
      e.submitInto 0 markerItem
      e.tickFor 0
      let _ ← Runtime.Spawn.spawn e .high (chainStep e 2)
      pure ())
  let outcome ← match scenario with
    | "PA1" =>
        let attempt : Runtime.Pinned (Except IO.Error (Option ByteArray)) := do
          let d ← Runtime.PinnedConn.recv pc 64
          pure (.ok d)
        let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
        match res with
        | .ok none => pure ({ cls := "eof", hex := "", len := 0 } : OpOutcome)
        | .ok (some d) => pure ({ cls := "data", hex := hexBytes d, len := d.size } : OpOutcome)
        | .error _ => pure ({ cls := "error", hex := "", len := 0 } : OpOutcome)
    | "PA2" =>
        let attempt : Runtime.Pinned (Except IO.Error Unit) := do
          Runtime.PinnedConn.send pc sendPayload
          pure (.ok ())
        let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
        match res with
        | .ok () => pure ({ cls := "done", hex := hexBytes sendPayload, len := sendPayload.size } : OpOutcome)
        | .error _ => pure ({ cls := "error", hex := "", len := 0 } : OpOutcome)
    | "PA3" =>
        let attempt : Runtime.Pinned (Except IO.Error Unit) := do
          Runtime.PinnedConn.sendAll pc #[chunkA, chunkB]
          pure (.ok ())
        let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
        match res with
        | .ok () =>
            pure ({ cls := "done", hex := hexBytes chunkA ++ hexBytes chunkB,
                    len := chunkA.size + chunkB.size } : OpOutcome)
        | .error _ => pure ({ cls := "error", hex := "", len := 0 } : OpOutcome)
    | "PA4" =>
        let attempt : Runtime.Pinned (Except IO.Error Unit) := do
          Runtime.PinnedConn.shutdown pc
          pure (.ok ())
        let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
        match res with
        | .ok () => pure ({ cls := "done", hex := "", len := 0 } : OpOutcome)
        | .error _ => pure ({ cls := "error", hex := "", len := 0 } : OpOutcome)
    | _ => pure ({ cls := "error", hex := "", len := 0 } : OpOutcome)
  let (opClass, opHex, opLen) := (outcome.cls, outcome.hex, outcome.len)
  -- The following owner-gated public operation: the same call succeeds on the owner lane; on a misplaced
  -- continuation it is refused through the pinned error channel and recorded as peerRefused=1.
  let addrAttempt : Runtime.Pinned (Except IO.Error (Option Std.Net.SocketAddress)) := do
    let a ← Runtime.PinnedConn.peerAddr pc
    pure (.ok a)
  let addrRes ← Runtime.Pinned.handle addrAttempt (fun err => pure (.error err))
  let peerRefused : Nat :=
    match addrRes with
    | .ok _ => 0
    | .error _ => 1
  let _ ← Runtime.Pinned.awaitShared (recordShared obs opClass opHex opLen peerRefused)
  pure ()

private def startRoute (carriers : Nat) (e : Sched.Executor LeanIn.Task.Item 256)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) : IO (Task (Except IO.Error Unit)) := do
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) (some 1) true announce body
      match outcome with
      | .ok () => say "pa|group=ok"
      | .error err =>
          say s!"pa|group=error|errorKind={errorKind err}|errorText={errorText err}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError "pinned-await-owner-contract: the route published no address")
  say s!"pa|ready={addr}"
  pure server

private def runScenario (scenario : String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let flushDone ← Event.new
  let markerRelease ← Event.new
  let obs ← Obs.new
  let releaseItem : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (do
      Event.signal markerRelease
      obs.releaseRan.put true)
  let probeItem : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (do
      Event.wait flushDone
      Runtime.sharedPush e releaseItem
      pure ())
  e.pushPinnedRaw 1 probeItem
  let body := makeBody scenario e flushDone markerRelease obs
  let server ← startRoute 2 e body
  let _ ← IO.wait server
  let ownerTid ← obs.ownerTid.read
  let ownerWorker ← obs.ownerWorker.read
  let metric0Tid ← obs.metric0Tid.read
  let metric1Tid ← obs.metric1Tid.read
  let ownerPeer ← obs.ownerPeer.read
  let markerRan ← obs.markerRan.read
  let releaseRan ← obs.releaseRan.read
  let peerRefused ← obs.peerRefused.read
  let resumeTid ← obs.resumeTid.read
  let opClass ← obs.opClass.read
  let opHex ← obs.opHex.read
  let opLen ← obs.opLen.read
  let classKey := match scenario with
    | "PA1" => "recvClass"
    | "PA2" => "sendClass"
    | "PA3" => "sendAllClass"
    | "PA4" => "shutdownClass"
    | _ => "opClass"
  let bytesFields := match scenario with
    | "PA1" => s!"|recvHex={opHex}|recvLen={opLen}"
    | "PA2" => s!"|sentHex={opHex}|sentLen={opLen}"
    | "PA3" => s!"|sentHex={opHex}|sentLen={opLen}"
    | "PA4" => ""
    | _ => s!"|opHex={opHex}|opLen={opLen}"
  say (s!"pa|scenario={scenario}|ownerTid={natText ownerTid}|ownerWorker={natText ownerWorker}" ++
    s!"|metric0Tid={natText metric0Tid}|metric1Tid={natText metric1Tid}|ownerPeer={ownerPeer}" ++
    s!"|markerRan={boolText markerRan}|releaseRan={boolText releaseRan}" ++
    s!"|peerRefused={natText peerRefused}|resumeTid={natText resumeTid}" ++
    s!"|{classKey}={opClass}" ++ bytesFields ++ s!"|done=1")
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "PA1" :: _ => runScenario "PA1"
  | "PA2" :: _ => runScenario "PA2"
  | "PA3" :: _ => runScenario "PA3"
  | "PA4" :: _ => runScenario "PA4"
  | _ =>
      say "pa|usage=PA1|PA2|PA3|PA4"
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
  for name in Runtime/Basic Runtime/Io Runtime/Net Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  helper_source
  bounded_build lake env lean --stdin -c "$tmp/PinnedAwaitOwnerContract.c" \
    <"$tmp/PinnedAwaitOwnerContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PinnedAwaitOwnerContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/pinnedAwaitOwner" "$tmp/PinnedAwaitOwnerContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/pinnedAwaitOwner" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/pinnedAwaitOwner"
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

# client_run <port> <send_hex> <out> — one loopback client. When send_hex is non-empty it sends those exact
# bytes immediately after connecting; it then reads to EOF and prints its own sent/received bytes, lengths and
# EOF observation.
client_run() {
  local port="$1" send_hex="$2" out="$3"
  timeout 180 python3 "$tmp/client.py" "$port" "$send_hex" >"$out" 2>&1 ||
    setup_error "the loopback client did not run" "$(tail -n 20 "$out")"
}

start_scenario() {
  local name="$1" log="$2"
  : >"$log"
  timeout "$watchdog" "$driver" "$name" >"$log" 2>&1 &
  helper_pid=$!
}

ready_port() {
  local log="$1" wrc port
  wait_for_line "$log" '^pa\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^pa|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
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
  count="$(grep -c "^pa|scenario=$name|" "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the $name caller did not produce exactly one record (found $count)" "$(tail -n 20 "$log")"
  line="$(grep "^pa|scenario=$name|" "$log" | head -1)"
  printf '%s' "$line"
}

require_group_ok() {
  local log="$1" n
  n="$(grep -c '^pa|group=ok$' "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "the route did not report one clean completion (found $n)" \
      "$(grep '^pa|group=' "$log" || true)" "$(tail -n 20 "$log")"
}

client_record() {
  local file="$1" line
  line="$(grep "^client|" "$file" | head -1)"
  [ -n "$line" ] || setup_error "the loopback client produced no record" "$(cat "$file")"
  printf '%s' "$line"
}

require_nat_field() {
  local line="$1" key="$2"
  is_nat "$(field "$line" "$key")" ||
    setup_error "record field '$key' is not decimal" "record: $line"
}

# check_owner_lane <record> <ownerTid> <metric1Tid> <peerRefused> <resumeTid>
# The scenario's own Then: the continuation resumes on the connection's owner thread, not the sibling carrier's
# thread, and the following owner-gated operation is not refused.
check_owner_lane() {
  local line="$1" owner_tid="$2" metric1="$3" peer_refused="$4" resume="$5"
  local failed=0 details=()
  if [ "$peer_refused" != "0" ]; then
    failed=1
    details+=("peerRefused=$peer_refused (expected 0: the following owner-gated call was refused)")
  fi
  if [ "$resume" != "$owner_tid" ]; then
    failed=1
    details+=("resumeTid=$resume (expected ownerTid=$owner_tid)")
  fi
  if [ "$resume" = "$metric1" ]; then
    failed=1
    details+=("resumeTid=$resume equals sibling metric1Tid=$metric1")
  fi
  if [ "$resume" != "none" ] && ! is_nat "$resume"; then
    setup_error "resumeTid is neither decimal nor none" "record: $line"
  fi
  if [ "$failed" -ne 0 ]; then
    assertion_failed "the awaited completion did not stay on the connection owner lane" \
      "${details[@]}" "record: $line"
  fi
}

check_common() {
  local log="$1" line="$2"
  require_nat_field "$line" ownerTid
  require_nat_field "$line" ownerWorker
  require_nat_field "$line" metric0Tid
  require_nat_field "$line" metric1Tid
  [ "$(field "$line" done)" = "1" ] ||
    setup_error "the caller record did not carry done=1" "record: $line"
  [ "$(field "$line" ownerWorker)" = "0" ] ||
    setup_error "the accepted connection was not owned by worker 0" "record: $line"
  [ "$(field "$line" ownerTid)" = "$(field "$line" metric0Tid)" ] ||
    setup_error "the handler did not start on worker 0's recorded carrier thread" "record: $line"
  [ "$(field "$line" metric0Tid)" != "$(field "$line" metric1Tid)" ] ||
    setup_error "the two carriers recorded the same thread id" "record: $line"
  [ "$(field "$line" ownerPeer)" = "some" ] ||
    setup_error "the owner-side peerAddr affirmative control did not return an address" "record: $line"
  [ "$(field "$line" markerRan)" = "1" ] ||
    setup_error "the owner marker item did not run; the LIFO-flush staging was not reached" "record: $line"
  [ "$(field "$line" releaseRan)" = "1" ] ||
    setup_error "the worker-1 release item did not run; the staging gates did not complete" "record: $line"
}

check_client_common() {
  local client="$1"
  require_nat_field "$client" sentLen
  require_nat_field "$client" replyLen
  require_nat_field "$client" eof
}

check_pa1() {
  local log="$1" line client
  line="$(scenario_record "$log" PA1)"
  check_common "$log" "$line"
  client="$(client_record "$tmp/pa1-client.log")"
  check_client_common "$client"
  local recv_payload='pinned-await-recv'
  local recv_hex
  recv_hex="$(hex_of "$recv_payload")"
  [ "$(field "$client" sentHex)" = "$recv_hex" ] &&
    [ "$(field "$client" sentLen)" = "${#recv_payload}" ] ||
    setup_error "the loopback client did not send the fixed PA1 payload" "client: $client"
  [ "$(field "$line" recvClass)" = "data" ] ||
    assertion_failed "the awaited recv did not return data" "record: $line"
  [ "$(field "$line" recvLen)" = "$(field "$client" sentLen)" ] &&
    [ "$(field "$line" recvHex)" = "$(field "$client" sentHex)" ] ||
    assertion_failed "peerSent != handlerReceived" "client: $client" "record: $line"
  [ "$(field "$client" eof)" = "1" ] ||
    assertion_failed "the peer did not observe EOF after the handler returned" "client: $client"
  check_owner_lane "$line" "$(field "$line" ownerTid)" "$(field "$line" metric1Tid)" \
    "$(field "$line" peerRefused)" "$(field "$line" resumeTid)"
  printf 'pinned-await-owner-contract|PA1|ownerTid=%s|metric0Tid=%s|metric1Tid=%s|recvHex=%s|recvLen=%s|resumeTid=%s|peerRefused=%s|markerRan=%s|releaseRan=%s|ownerPeer=%s\n' \
    "$(field "$line" ownerTid)" "$(field "$line" metric0Tid)" "$(field "$line" metric1Tid)" \
    "$(field "$line" recvHex)" "$(field "$line" recvLen)" "$(field "$line" resumeTid)" \
    "$(field "$line" peerRefused)" "$(field "$line" markerRan)" "$(field "$line" releaseRan)" \
    "$(field "$line" ownerPeer)"
}

check_pa2() {
  local log="$1" line client
  line="$(scenario_record "$log" PA2)"
  check_common "$log" "$line"
  client="$(client_record "$tmp/pa2-client.log")"
  check_client_common "$client"
  local send_payload='pinned-await-send'
  local send_hex
  send_hex="$(hex_of "$send_payload")"
  [ "$(field "$client" sentLen)" = "0" ] ||
    setup_error "the PA2 loopback client sent unexpected bytes" "client: $client"
  [ "$(field "$line" sendClass)" = "done" ] ||
    assertion_failed "the awaited send did not complete" "record: $line"
  [ "$(field "$line" sentLen)" = "${#send_payload}" ] &&
    [ "$(field "$line" sentHex)" = "$send_hex" ] ||
    assertion_failed "the handler did not send the fixed PA2 payload" "record: $line"
  [ "$(field "$line" sentLen)" = "$(field "$client" replyLen)" ] &&
    [ "$(field "$line" sentHex)" = "$(field "$client" replyHex)" ] ||
    assertion_failed "handlerSent != peerReceived" "client: $client" "record: $line"
  [ "$(field "$client" eof)" = "1" ] ||
    assertion_failed "the peer did not observe EOF after the handler returned" "client: $client"
  check_owner_lane "$line" "$(field "$line" ownerTid)" "$(field "$line" metric1Tid)" \
    "$(field "$line" peerRefused)" "$(field "$line" resumeTid)"
  printf 'pinned-await-owner-contract|PA2|ownerTid=%s|metric0Tid=%s|metric1Tid=%s|sentHex=%s|sentLen=%s|resumeTid=%s|peerRefused=%s|markerRan=%s|releaseRan=%s|ownerPeer=%s\n' \
    "$(field "$line" ownerTid)" "$(field "$line" metric0Tid)" "$(field "$line" metric1Tid)" \
    "$(field "$line" sentHex)" "$(field "$line" sentLen)" "$(field "$line" resumeTid)" \
    "$(field "$line" peerRefused)" "$(field "$line" markerRan)" "$(field "$line" releaseRan)" \
    "$(field "$line" ownerPeer)"
}

check_pa3() {
  local log="$1" line client
  line="$(scenario_record "$log" PA3)"
  check_common "$log" "$line"
  client="$(client_record "$tmp/pa3-client.log")"
  check_client_common "$client"
  local send_payload='pinned-await-send-all'
  local send_hex
  send_hex="$(hex_of "$send_payload")"
  [ "$(field "$client" sentLen)" = "0" ] ||
    setup_error "the PA3 loopback client sent unexpected bytes" "client: $client"
  [ "$(field "$line" sendAllClass)" = "done" ] ||
    assertion_failed "the awaited sendAll did not complete" "record: $line"
  [ "$(field "$line" sentLen)" = "${#send_payload}" ] &&
    [ "$(field "$line" sentHex)" = "$send_hex" ] ||
    assertion_failed "the handler did not send the fixed PA3 payload chunks" "record: $line"
  [ "$(field "$line" sentLen)" = "$(field "$client" replyLen)" ] &&
    [ "$(field "$line" sentHex)" = "$(field "$client" replyHex)" ] ||
    assertion_failed "handlerSent != peerReceived" "client: $client" "record: $line"
  [ "$(field "$client" eof)" = "1" ] ||
    assertion_failed "the peer did not observe EOF after the handler returned" "client: $client"
  check_owner_lane "$line" "$(field "$line" ownerTid)" "$(field "$line" metric1Tid)" \
    "$(field "$line" peerRefused)" "$(field "$line" resumeTid)"
  printf 'pinned-await-owner-contract|PA3|ownerTid=%s|metric0Tid=%s|metric1Tid=%s|sentHex=%s|sentLen=%s|resumeTid=%s|peerRefused=%s|markerRan=%s|releaseRan=%s|ownerPeer=%s\n' \
    "$(field "$line" ownerTid)" "$(field "$line" metric0Tid)" "$(field "$line" metric1Tid)" \
    "$(field "$line" sentHex)" "$(field "$line" sentLen)" "$(field "$line" resumeTid)" \
    "$(field "$line" peerRefused)" "$(field "$line" markerRan)" "$(field "$line" releaseRan)" \
    "$(field "$line" ownerPeer)"
}

check_pa4() {
  local log="$1" line client
  line="$(scenario_record "$log" PA4)"
  check_common "$log" "$line"
  client="$(client_record "$tmp/pa4-client.log")"
  check_client_common "$client"
  [ "$(field "$client" sentLen)" = "0" ] ||
    setup_error "the PA4 loopback client sent unexpected bytes" "client: $client"
  [ "$(field "$line" shutdownClass)" = "done" ] ||
    assertion_failed "the awaited shutdown did not complete" "record: $line"
  [ "$(field "$client" eof)" = "1" ] ||
    assertion_failed "the peer did not observe EOF after the awaited shutdown" "client: $client"
  check_owner_lane "$line" "$(field "$line" ownerTid)" "$(field "$line" metric1Tid)" \
    "$(field "$line" peerRefused)" "$(field "$line" resumeTid)"
  printf 'pinned-await-owner-contract|PA4|ownerTid=%s|metric0Tid=%s|metric1Tid=%s|eof=%s|resumeTid=%s|peerRefused=%s|markerRan=%s|releaseRan=%s|ownerPeer=%s\n' \
    "$(field "$line" ownerTid)" "$(field "$line" metric0Tid)" "$(field "$line" metric1Tid)" \
    "$(field "$client" eof)" "$(field "$line" resumeTid)" "$(field "$line" peerRefused)" \
    "$(field "$line" markerRan)" "$(field "$line" releaseRan)" "$(field "$line" ownerPeer)"
}

run_scenario() {
  local log="$tmp/${scenario,,}.log" port send_hex=""
  case "$scenario" in
    PA1) send_hex="$(hex_of 'pinned-await-recv')" ;;
    PA2 | PA3 | PA4) send_hex="" ;;
  esac
  start_scenario "$scenario" "$log"
  port="$(ready_port "$log")"
  client_run "$port" "$send_hex" "$tmp/${scenario,,}-client.log"
  finish_scenario "$log"
  require_group_ok "$log"
  case "$scenario" in
    PA1) check_pa1 "$log" ;;
    PA2) check_pa2 "$log" ;;
    PA3) check_pa3 "$log" ;;
    PA4) check_pa4 "$log" ;;
  esac
}

write_client_script
build_driver

case "$scenario" in
  PA1) run_scenario ;;
  PA2) run_scenario ;;
  PA3) run_scenario ;;
  PA4) run_scenario ;;
esac

#!/usr/bin/env bash
# Refusal-message contract checks: see tests/refusal-message-contract.md.
#
# Build the public executable once in a clean checkout:
#   nix develop -c lake build controls
#
# Then run one scenario from the repository root:
#   nix develop -c bash tests/refusal-message-contract.sh RM1
#   nix develop -c bash tests/refusal-message-contract.sh RM2
#   nix develop -c bash tests/refusal-message-contract.sh RM3
#   nix develop -c bash tests/refusal-message-contract.sh RM4
#   nix develop -c bash tests/refusal-message-contract.sh RM5
#   nix develop -c bash tests/refusal-message-contract.sh RM6
#
# RM1, RM3, RM4, RM5 and RM6 compile and link a Lean observation probe carried by this fixture, using only
# public APIs, against the tree's built library and the `controls` link response. RM2 reads the public
# `controls --refusal-message table` record lines. Same-process loopback only; no external service, model or
# live clock is reached.
#
# Exit statuses:
#   0   the scenario's Then holds
#   1   the scenario's own Then failed (a named record field or relation did not hold)
#   2   setup only (build, compile, link, run, watchdog, record shape, or a detector-validity control)
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'setup error: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'setup error: cannot enter repository root %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly WATCHDOG="${LEANIN_REFUSAL_WATCHDOG:-180}"
readonly BUILD_WATCHDOG="${LEANIN_REFUSAL_BUILD_WATCHDOG:-600}"
readonly EXE=".lake/build/bin/controls"
readonly RSP=".lake/build/bin/controls.rsp"

case "$scenario" in
  RM1 | RM2 | RM3 | RM4 | RM5 | RM6) ;;
  *)
    printf 'setup error: usage: %s RM1|RM2|RM3|RM4|RM5|RM6\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'refusal-message-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'refusal-message-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded() {
  local bound="$1"
  shift
  timeout "$bound" "$@"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -x "$EXE" ]] || setup_error "missing executable: $EXE" \
  "run 'nix develop -c lake build controls' in this checkout first"

# --- strict named-field record reader ---------------------------------------------------------------

declare -A REC=()

# parse_record_line <line> <key>... — the line must be `record:refusal|key=value|key=value...` with exactly
# the named keys in the given order, every key and value nonempty, no duplicate, no extra field, and no CR or
# newline leakage. Values are populated into the global REC map on success.
parse_record_line() {
  local line="$1"
  shift
  local -a keys=("$@")
  local n=${#keys[@]}
  local -a parts=()
  local rest="$line" part i key val
  REC=()
  [[ -n "$line" ]] || return 1
  [[ "$line" != *$'\r'* && "$line" != *$'\n'* ]] || return 1
  while [[ "$rest" == *"|"* ]]; do
    parts+=("${rest%%|*}")
    rest="${rest#*|}"
  done
  parts+=("$rest")
  (( ${#parts[@]} == n + 1 )) || return 1
  [[ "${parts[0]}" == "record:refusal" ]] || return 1
  for ((i = 0; i < n; i++)); do
    part="${parts[$((i + 1))]}"
    [[ "$part" == *=* ]] || return 1
    key="${part%%=*}"
    val="${part#*=}"
    [[ "$key" == "${keys[$i]}" ]] || return 1
    [[ -n "$val" ]] || return 1
    [[ "$val" != *$'\r'* && "$val" != *$'\n'* ]] || return 1
    REC["$key"]="$val"
  done
  return 0
}

# extract_case_record <file> <case> <outvar> — exactly one `record:refusal|case=<case>|...` line, with an
# optional `controls for the bridge axioms` header as the first line and no other lines.
extract_case_record() {
  local file="$1" case_id="$2" outvar="$3"
  local line record_line="" record_count=0 line_count=0
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_count=$((line_count + 1))
    [[ "$line" != *$'\r'* ]] || return 1
    if (( line_count == 1 )) && [[ "$line" == "controls for the bridge axioms" ]]; then
      continue
    fi
    if [[ "$line" == "record:refusal|case=${case_id}|"* ]]; then
      record_count=$((record_count + 1))
      record_line="$line"
      continue
    fi
    return 1
  done < "$file"
  (( record_count == 1 )) || return 1
  printf -v "$outvar" '%s' "$record_line"
  return 0
}

# scan_table_file <file> — read the controls table output into TABLE_RECORDS; only the optional first-line
# header and `record:refusal|row=...` lines are accepted.
declare -a TABLE_RECORDS=()
scan_table_file() {
  local file="$1" line line_count=0
  TABLE_RECORDS=()
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_count=$((line_count + 1))
    [[ "$line" != *$'\r'* ]] || return 1
    if (( line_count == 1 )) && [[ "$line" == "controls for the bridge axioms" ]]; then
      continue
    fi
    [[ "$line" == "record:refusal|row="* ]] || return 1
    TABLE_RECORDS+=("$line")
  done < "$file"
  return 0
}

# --- field relations --------------------------------------------------------------------------------

require_field_eq() {
  local field="$1" expected="$2" got="${REC[$1]:-}"
  if [[ "$got" != "$expected" ]]; then
    then_failed "$field mismatch" "field: $field" "expected: $expected" "observed: $got"
  fi
}

require_field_ne() {
  local field="$1" forbidden="$2" got="${REC[$1]:-}"
  if [[ "$got" == "$forbidden" ]]; then
    then_failed "$field still carries the old voice" "field: $field" "observed: $got"
  fi
}

detect_clauses() {
  local text="$1" m1="$2" m2="$3" m3="$4"
  [[ -n "$m1" && -n "$m2" && -n "$m3" ]] || return 1
  [[ "$text" == *"$m1"* && "$text" == *"$m2"* && "$text" == *"$m3"* ]] || return 1
  return 0
}

assert_message_field() {
  local field="$1" expected="$2" old="$3" m1="$4" m2="$5" m3="$6"
  require_field_eq "$field" "$expected"
  require_field_ne "$field" "$old"
  if ! detect_clauses "${REC[$field]:-}" "$m1" "$m2" "$m3"; then
    then_failed "$field is missing a required clause" \
      "field: $field" "clauses: [$m1] [$m2] [$m3]" "observed: ${REC[$field]:-}"
  fi
}

# exact voice relation used by RM2 and by its detector-validity controls
detect_row_voice() {
  local obs_new="$1" exp_new="$2" obs_old="$3" exp_old="$4" obs_unchanged="$5" exp_unchanged="$6"
  [[ "$obs_unchanged" == "$exp_unchanged" ]] || return 1
  [[ "$obs_new" == "$exp_new" ]] || return 1
  [[ "$obs_old" == "$exp_old" ]] || return 1
  if [[ "$obs_unchanged" == "no" ]]; then
    [[ "$obs_new" != "$obs_old" ]] || return 1
  else
    [[ "$obs_new" == "$obs_old" ]] || return 1
  fi
  return 0
}

# --- embedded Lean observation probe ----------------------------------------------------------------

write_probe_source() {
  cat > "$tmp/RefusalMessageProbe.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Net.Tcp
import LeanIn.Net.Process
import LeanIn.Net.Pipe
import LeanIn.Sched.Executor

namespace RefusalMessageProbe

private def escapeField (s : String) : String :=
  (s.replace "|" "/").replace "\n" " "

private def eventNew : IO (Std.Mutex Bool × Std.Condvar) := do
  return (← Std.Mutex.new false, ← Std.Condvar.new)

private def eventSignal (ev : Std.Mutex Bool × Std.Condvar) : IO Unit := do
  ev.1.atomically do
    set true
    ev.2.notifyAll

private def eventWait (ev : Std.Mutex Bool × Std.Condvar) : IO Unit := do
  ev.1.atomicallyOnce ev.2 (pred := do return (← get)) (k := pure ())

private def stepWithCtx {ε α : Type} (ctx : LeanIn.Task.Ctx) (a : LeanIn.Task.EAsync ε α) :
    IO (Option (Except ε α)) := do
  let cell ← Std.Mutex.new (none : Option (Except ε α))
  a.step (fun r _ => cell.atomically do set (some r)) ctx
  cell.atomically do pure (← get)

private def makeCtx (e : LeanIn.Sched.Executor LeanIn.Task.Item 256)
    (ownerStop : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item))
    (worker : Nat)
    (ownerIdentities : Nat → Option LeanIn.Sched.Executor.WorkerId) : IO LeanIn.Task.Ctx := do
  let cancel ← LeanIn.Task.Cancel.new
  let shared := LeanIn.Runtime.sharedPush e
  let ownerWake : Nat → LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
    fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it
  pure (LeanIn.Task.Ctx.at cancel (fun _ it => shared it) shared ownerWake
    (LeanIn.Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) worker none ownerStop ownerIdentities)

private def connectKind {α : Type} :
    Option (Except LeanIn.Runtime.Io.ConnectFailure α) → String
  | some (.error .timedOut) => "timedOut"
  | some (.error (.failed _)) => "failed"
  | some (.error (.local _)) => "local"
  | some (.ok _) => "ok"
  | none => "parked"

private def connectMessage {α : Type} :
    Option (Except LeanIn.Runtime.Io.ConnectFailure α) → String
  | some (.error .timedOut) => "-"
  | some (.error (.failed m)) => m
  | some (.error (.local m)) => m
  | some (.ok _) => "-"
  | none => "-"

private def netKind : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private def netMessage : LeanIn.Net.Error → String
  | .connect m => m
  | .dns m => m
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => m

private def clientKind {α : Type} : Option (Except LeanIn.Net.Error α) → String
  | some (.ok _) => "ok"
  | some (.error err) => netKind err
  | none => "parked"

private def clientMessage {α : Type} : Option (Except LeanIn.Net.Error α) → String
  | some (.error (.io m)) => m
  | _ => "-"

private def clientConnectProgram (addr : Std.Net.SocketAddress) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let pc ← LeanIn.Net.Tcp.PinnedClient.connect addr 1000
  LeanIn.Net.Tcp.PinnedClient.close pc

private def spawnKind :
    Option (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) → String
  | some (.error (.refused _)) => "refused"
  | some (.error (.spawnFailed _ _)) => "spawnFailed"
  | some (.ok _) => "ok"
  | none => "parked"

private def spawnMessage :
    Option (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) → String
  | some (.error (.refused m)) => m
  | some (.error (.spawnFailed status name)) => s!"{status}:{name}"
  | some (.ok _) => "-"
  | none => "-"

private def ioErrorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def ioBody {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def ioErrorText : IO.Error → String
  | .userError m => m
  | other => toString other

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def optU64Text : Option UInt64 → String
  | some v => toString v
  | none => "none"

private def outcomeText {α : Type} : Except IO.Error α → String
  | .ok _ => "-"
  | .error e => ioErrorText e

private def exceptKind {α : Type} : Except IO.Error α → String
  | .ok _ => "ok"
  | .error e => ioErrorKind e

private def exceptMessage {α : Type} : Except IO.Error α → String
  | .ok _ => "-"
  | .error e => ioErrorText e

private def unitOutcome : Except IO.Error Unit → String
  | .ok () => "ok"
  | .error _ => "refused"

private def ioOutcomeKind {α : Type} : Option (Except IO.Error α) → String
  | some (.ok _) => "ok"
  | some (.error e) => ioErrorKind e
  | none => "parked"

private def ioOutcomeMessage {α : Type} : Option (Except IO.Error α) → String
  | some (.error e) => ioErrorText e
  | _ => "-"

private def ioOutcomeAffinity {α : Type} : Option (Except IO.Error α) → String
  | some (.error e) => yesNo (LeanIn.Runtime.Io.isAffinityNoCarrier e)
  | _ => "no"

private def probeMainCtx : IO LeanIn.Task.Ctx := do
  let cancel ← LeanIn.Task.Cancel.new
  pure (LeanIn.Task.Ctx.unbound cancel (fun _ => pure ()))

private def stdoutWrite (text : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let conn ← LeanIn.Runtime.selfStdout
  let _ ← LeanIn.Net.Pipe.connectedStream.write conn text.toUTF8
  pure ()

private def ownerIO (pc : LeanIn.Runtime.PinnedConn) (act : IO α) : LeanIn.Runtime.Pinned α := do
  match ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private def attemptPlaceOn {α : Type}
    (call : LeanIn.Runtime.Pinned (Except IO.Error α)) :
    LeanIn.Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  LeanIn.Runtime.Pinned.handle
    (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

private def runOnLane {α : Type} (e : LeanIn.Sched.Executor LeanIn.Task.Item 256)
    (act : IO α) : IO (Except IO.Error α) := do
  let cell ← Std.Mutex.new (none : Option (Except IO.Error α))
  let prog : LeanIn.Task.Async Unit := ⟨fun k ctx => do
    let res : Except IO.Error α ←
      try
        pure (.ok (← act))
      catch err => pure (.error err)
    cell.atomically do set (some res)
    k () ctx⟩
  let _ ← LeanIn.Runtime.run e prog
  match ← cell.atomically do pure (← get) with
  | some res => pure res
  | none => pure (.error (.userError "RM6 setup: the lane program recorded no value"))

private def runRM1 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let ctxNoStop ← makeCtx e none 0 (LeanIn.Runtime.ownerIdentities e)
  let connectRes ← stepWithCtx ctxNoStop
    (LeanIn.Runtime.Io.connectPinnedChecked (LeanIn.Runtime.loopback 0) 1000)
  let pipeRes ← stepWithCtx ctxNoStop
    (LeanIn.Runtime.Io.connectPipePinnedChecked "refusal-probe-pipe".toUTF8 1000)
  let clientRes ← stepWithCtx ctxNoStop
    (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback 0) 1000)
  let (affirmative, clientAffirmative) ← LeanIn.Runtime.withCarrierLoop fun lp => do
    let listener ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
    let addr ← LeanIn.Runtime.Listener.sockName listener
    let res ← LeanIn.Runtime.runOn lp e
      (LeanIn.Runtime.Io.connectPinnedChecked addr 1000)
    let outcome ← match res with
      | .ok (conn, _, _) => do
          let _ ← try LeanIn.Runtime.Io.close conn catch _ => pure ()
          pure "connected"
      | .error .timedOut => pure "timedOut"
      | .error (.failed m) => pure s!"failed:{m}"
      | .error (.local m) => pure s!"local:{m}"
    let clientRes : Except LeanIn.Net.Error Unit ← LeanIn.Runtime.runOn lp e
      (clientConnectProgram addr)
    let clientOutcome ← match clientRes with
      | .ok () => pure "connected"
      | .error err => pure s!"{netKind err}:{netMessage err}"
    let _ ← try LeanIn.Runtime.Listener.close listener catch _ => pure ()
    pure (outcome, clientOutcome)
  IO.println (s!"record:refusal|case=RM1" ++
    s!"|connectKind={connectKind connectRes}" ++
    s!"|connectMessage={escapeField (connectMessage connectRes)}" ++
    s!"|pipeKind={connectKind pipeRes}" ++
    s!"|pipeMessage={escapeField (connectMessage pipeRes)}" ++
    s!"|clientKind={clientKind clientRes}" ++
    s!"|clientMessage={escapeField (clientMessage clientRes)}" ++
    s!"|affirmativeOutcome={escapeField affirmative}" ++
    s!"|clientAffirmativeOutcome={escapeField clientAffirmative}")
  return 0

private def runRM5 : IO UInt32 := do
  let eSpawn ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let spawnCap := LeanIn.Sched.Executor.ownerStop eSpawn
    (LeanIn.Sched.Executor.workerId eSpawn 0)
  let spawnNoOwnerCtx ← makeCtx eSpawn none 0 (LeanIn.Runtime.ownerIdentities eSpawn)
  let spawnLaneMismatchCtx ← makeCtx eSpawn (some spawnCap) 1 (LeanIn.Runtime.ownerIdentities eSpawn)
  let spawnNoIdentityCtx ← makeCtx eSpawn (some spawnCap) 0 (fun _ => none)
  let spawnNoOwnerRes ← stepWithCtx spawnNoOwnerCtx
    (LeanIn.Net.Process.spawnPinned "true")
  let spawnLaneMismatchRes ← stepWithCtx spawnLaneMismatchCtx
    (LeanIn.Net.Process.spawnPinned "true")
  let spawnNoIdentityRes ← stepWithCtx spawnNoIdentityCtx
    (LeanIn.Net.Process.spawnPinned "true")
  let spawnNoLoopRes ← LeanIn.Runtime.runWith eSpawn (pure 0) (pure false)
    (LeanIn.Net.Process.spawnPinned "true")
  let eConn ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let eOther ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let connAddr := LeanIn.Runtime.loopback 0
  let connBody : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned (Except IO.Error Unit) :=
    fun _ => pure (.ok ())
  let connNoIdentityCtx ← makeCtx eConn none 0 (fun _ => none)
  let connWrongExecutorCtx ← makeCtx eOther none 0 (LeanIn.Runtime.ownerIdentities eOther)
  let connNotRegisteredCtx ← makeCtx eConn none 0 (LeanIn.Runtime.ownerIdentities eConn)
  let connNoIdentityRes ← stepWithCtx connNoIdentityCtx
    (LeanIn.Runtime.connectPinned eConn connAddr 1000 connBody)
  let connWrongExecutorRes ← stepWithCtx connWrongExecutorCtx
    (LeanIn.Runtime.connectPinned eConn connAddr 1000 connBody)
  let connNotRegisteredRes ← stepWithCtx connNotRegisteredCtx
    (LeanIn.Runtime.connectPinned eConn connAddr 1000 connBody)
  let pipePath := "refusal-probe-pipe".toUTF8
  let pipeNoIdentityRes ← stepWithCtx connNoIdentityCtx
    (LeanIn.Runtime.connectPipePinned eConn pipePath 1000)
  let pipeWrongExecutorRes ← stepWithCtx connWrongExecutorCtx
    (LeanIn.Runtime.connectPipePinned eConn pipePath 1000)
  let pipeNotRegisteredRes ← stepWithCtx connNotRegisteredCtx
    (LeanIn.Runtime.connectPipePinned eConn pipePath 1000)
  let ePlace ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← LeanIn.Runtime.Hooks.new
  let acceptedRuns ← Std.Mutex.new (0 : Nat)
  let refusedBodyRuns ← Std.Mutex.new (0 : Nat)
  let acceptedValue ← Std.Mutex.new "-"
  let placeChannel ← Std.Mutex.new "-"
  let placeKindCell ← Std.Mutex.new "-"
  let placeMessageCell ← Std.Mutex.new "-"
  let placeResumedOwner ← Std.Mutex.new false
  let heldGate ← eventNew
  let releaseGate ← eventNew
  let handler : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
    let ownerTid ← ownerIO pc (show IO Nat from do return (← IO.getTID).toNat)
    let body1 : LeanIn.Task.EAsync IO.Error Nat := ioBody do
      acceptedRuns.atomically do modify (fun n => n + 1)
      pure (7 : Nat)
    let res1 ← attemptPlaceOn (LeanIn.Runtime.Pinned.placeOn 1 (body := body1))
    ownerIO pc (show IO Unit from do
      match res1 with
      | .ok (.ok v) => acceptedValue.atomically do set (toString v)
      | .ok (.error err) =>
          placeChannel.atomically do set "phase1-exceptValue"
          placeMessageCell.atomically do set (toString err)
      | .error err =>
          placeChannel.atomically do set "phase1-thrown"
          placeMessageCell.atomically do set (toString err))
    ownerIO pc (eventSignal heldGate)
    ownerIO pc (eventWait releaseGate)
    let body2 : LeanIn.Task.EAsync IO.Error Nat := ioBody do
      refusedBodyRuns.atomically do modify (fun n => n + 1)
      pure (9 : Nat)
    let res2 ← attemptPlaceOn
      (LeanIn.Runtime.Pinned.placeOn 1 LeanIn.Runtime.Pinned.PlacementPolicy.strict body2)
    let tidAfter ← ownerIO pc (show IO Nat from do return (← IO.getTID).toNat)
    ownerIO pc (show IO Unit from do
      match res2 with
      | .error err =>
          placeChannel.atomically do set "thrown"
          placeKindCell.atomically do set (ioErrorKind err)
          placeMessageCell.atomically do set (match err with | .userError m => m | _ => toString err)
      | .ok (.error err) =>
          placeChannel.atomically do set "exceptValue"
          placeKindCell.atomically do set (ioErrorKind err)
          placeMessageCell.atomically do set (match err with | .userError m => m | _ => toString err)
      | .ok (.ok v) =>
          placeChannel.atomically do set "value"
          placeMessageCell.atomically do set (toString v)
      placeResumedOwner.atomically do set (tidAfter == ownerTid))
  let announced ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Std.Net.SocketAddress)))
  let server ← IO.asTask (do
    let (_, outcome) ← LeanIn.Runtime.serveGroupCarriers ePlace hooks 2 (LeanIn.Runtime.loopback 0)
      (some 1) true
      (fun addr _ => IO.Promise.resolve (.ok addr : Except IO.Error Std.Net.SocketAddress) announced)
      handler
    pure outcome) _root_.Task.Priority.dedicated
  let addr ← match ← IO.wait announced.result? with
    | some (.ok a) => pure a
    | some (.error err) => throw err
    | none => throw (IO.userError "the group route announced no address")
  let client ← IO.asTask (do
    Std.Async.Async.block do
      let c ← Std.Async.TCP.Socket.Client.mk
      c.connect addr
      c.shutdown) _root_.Task.Priority.dedicated
  eventWait heldGate
  LeanIn.Sched.Executor.stop ePlace
  eventSignal releaseGate
  let _ ← IO.wait server
  let _ ← IO.wait client
  let acceptedRunsN ← acceptedRuns.atomically do pure (← get)
  let refusedBodyRunsN ← refusedBodyRuns.atomically do pure (← get)
  let acceptedValueText ← acceptedValue.atomically do pure (← get)
  let placeChannelText ← placeChannel.atomically do pure (← get)
  let placeKindText ← placeKindCell.atomically do pure (← get)
  let placeMessageText ← placeMessageCell.atomically do pure (← get)
  let placeResumedOwnerBool ← placeResumedOwner.atomically do pure (← get)
  IO.println (s!"record:refusal|case=RM5" ++
    s!"|spawnNoOwnerKind={spawnKind spawnNoOwnerRes}" ++
    s!"|spawnNoOwnerMessage={escapeField (spawnMessage spawnNoOwnerRes)}" ++
    s!"|spawnLaneMismatchKind={spawnKind spawnLaneMismatchRes}" ++
    s!"|spawnLaneMismatchMessage={escapeField (spawnMessage spawnLaneMismatchRes)}" ++
    s!"|spawnNoIdentityKind={spawnKind spawnNoIdentityRes}" ++
    s!"|spawnNoIdentityMessage={escapeField (spawnMessage spawnNoIdentityRes)}" ++
    s!"|spawnNoLoopKind={spawnKind (some spawnNoLoopRes)}" ++
    s!"|spawnNoLoopMessage={escapeField (spawnMessage (some spawnNoLoopRes))}" ++
    s!"|connectNoIdentityKind={connectKind connNoIdentityRes}" ++
    s!"|connectNoIdentityMessage={escapeField (connectMessage connNoIdentityRes)}" ++
    s!"|connectWrongExecutorKind={connectKind connWrongExecutorRes}" ++
    s!"|connectWrongExecutorMessage={escapeField (connectMessage connWrongExecutorRes)}" ++
    s!"|connectNotRegisteredKind={connectKind connNotRegisteredRes}" ++
    s!"|connectNotRegisteredMessage={escapeField (connectMessage connNotRegisteredRes)}" ++
    s!"|connectPipeNoIdentityMessage={escapeField (connectMessage pipeNoIdentityRes)}" ++
    s!"|connectPipeWrongExecutorMessage={escapeField (connectMessage pipeWrongExecutorRes)}" ++
    s!"|connectPipeNotRegisteredMessage={escapeField (connectMessage pipeNotRegisteredRes)}" ++
    s!"|connectIdentityMismatch=not-stageable-via-public-context" ++
    s!"|placeOnWorker=1" ++
    s!"|placeOnAcceptedValue={escapeField acceptedValueText}" ++
    s!"|placeOnAcceptedRuns={acceptedRunsN}" ++
    s!"|placeOnRefusalBodyRuns={refusedBodyRunsN}" ++
    s!"|placeOnChannel={placeChannelText}" ++
    s!"|placeOnKind={placeKindText}" ++
    s!"|placeOnMessage={escapeField placeMessageText}" ++
    s!"|placeOnResumedOnOwner={if placeResumedOwnerBool then "yes" else "no"}")
  return 0

private def runRM3 : IO UInt32 := do
  let ctx ← probeMainCtx
  let stdoutRes ← stepWithCtx ctx LeanIn.Runtime.selfStdout
  let stdinRes ← stepWithCtx ctx LeanIn.Runtime.selfStdin
  let stderrRes ← stepWithCtx ctx LeanIn.Runtime.selfStderr
  let affinityRes : Except IO.Error Unit ←
    try
      LeanIn.Runtime.Io.setCarrierAffinity [0]
      pure (.ok ())
    catch err => pure (.error err)
  let stdoutKind := ioOutcomeKind stdoutRes
  let stdoutMsg := ioOutcomeMessage stdoutRes
  let stdoutAff := ioOutcomeAffinity stdoutRes
  let stdinKind := ioOutcomeKind stdinRes
  let stdinMsg := ioOutcomeMessage stdinRes
  let stdinAff := ioOutcomeAffinity stdinRes
  let stderrKind := ioOutcomeKind stderrRes
  let stderrMsg := ioOutcomeMessage stderrRes
  let stderrAff := ioOutcomeAffinity stderrRes
  let affinityKind := match affinityRes with
    | .ok () => "ok"
    | .error err => ioErrorKind err
  let affinityMsg := outcomeText affinityRes
  let affinityIs := match affinityRes with
    | .error err => yesNo (LeanIn.Runtime.Io.isAffinityNoCarrier err)
    | .ok () => "no"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let adoptProg : LeanIn.Task.EAsync IO.Error (Option UInt64 × Option UInt64 × String) := do
    let first ← LeanIn.Runtime.selfStdout
    let firstCtx ← monadLift (LeanIn.Runtime.Conn.nativeContext? first)
    let second ← LeanIn.Runtime.selfStdout
    let secondCtx ← monadLift (LeanIn.Runtime.Conn.nativeContext? second)
    let closeOutcome : String ←
      try
        let _ ← LeanIn.Runtime.Io.closeWait first
        pure "ok"
      catch err => pure s!"failed:{escapeField (ioErrorText err)}"
    pure (firstCtx, secondCtx, closeOutcome)
  let adoption : Except IO.Error (UInt64 × Option UInt64 × Option UInt64 × String) ←
    try
      LeanIn.Runtime.withCarrierLoop fun lp => do
        let res ← LeanIn.Runtime.runOn lp e adoptProg
        match res with
        | .ok (firstCtx, secondCtx, closeOutcome) =>
            pure (.ok (lp.nativeHandle, firstCtx, secondCtx, closeOutcome))
        | .error err => pure (.error err)
    catch err => pure (.error err)
  let (adoptOutcome, adoptMsg, adoptAff, loopCtx, firstCtx, secondCtx, sameCtx, ctxMatches, closeText) :=
    match adoption with
    | .ok (loopHandle, firstCtx, secondCtx, closeOutcome) =>
        let fc := optU64Text firstCtx
        let sc := optU64Text secondCtx
        let same := firstCtx.isSome && firstCtx == secondCtx
        let matchesLoop := firstCtx == some loopHandle
        ("adopted", "-", "no", toString loopHandle, fc, sc,
         yesNo same, yesNo matchesLoop, closeOutcome)
    | .error err =>
        ("failed", ioErrorText err,
         yesNo (LeanIn.Runtime.Io.isAffinityNoCarrier err),
         "none", "none", "none", "no", "no", "-")
  let oldAdoptionVoice := "Io: the calling thread owns no carrier loop"
  let newAdoptionVoice := stdoutMsg
  IO.println (s!"record:refusal|case=RM3" ++
    s!"|stdoutKind={stdoutKind}|stdoutMessage={escapeField stdoutMsg}|stdoutIsAffinityNoCarrier={stdoutAff}" ++
    s!"|stdinKind={stdinKind}|stdinMessage={escapeField stdinMsg}|stdinIsAffinityNoCarrier={stdinAff}" ++
    s!"|stderrKind={stderrKind}|stderrMessage={escapeField stderrMsg}|stderrIsAffinityNoCarrier={stderrAff}" ++
    s!"|affinityKind={affinityKind}|affinityMessage={escapeField affinityMsg}" ++
    s!"|affinityIsAffinityNoCarrier={affinityIs}" ++
    s!"|affinityConstant={escapeField LeanIn.Runtime.Io.affinityNoCarrierMessage}" ++
    s!"|adoptionOutcome={adoptOutcome}|adoptionMessage={escapeField adoptMsg}" ++
    s!"|adoptionIsAffinityNoCarrier={adoptAff}" ++
    s!"|loopContext={loopCtx}|adoptionFirstContext={firstCtx}|adoptionSecondContext={secondCtx}" ++
    s!"|adoptionSameContext={sameCtx}|adoptionContextMatchesLoop={ctxMatches}" ++
    s!"|adoptionCloseOutcome={escapeField closeText}" ++
    s!"|newAdoptionVoice={escapeField newAdoptionVoice}" ++
    s!"|oldAdoptionVoice={escapeField oldAdoptionVoice}" ++
    s!"|oldEqualsAffinity={yesNo (oldAdoptionVoice == LeanIn.Runtime.Io.affinityNoCarrierMessage)}" ++
    s!"|newDiffersFromOld={yesNo (newAdoptionVoice != oldAdoptionVoice)}")
  return 0

private def expectedStoppedLoopVoice : String :=
  "Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop"

private def runRM4Plain : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let first : Except IO.Error Unit ←
    try LeanIn.Runtime.run e (stdoutWrite "P1\n")
    catch err => pure (.error err)
  let second : Except IO.Error Unit ←
    try LeanIn.Runtime.run e (stdoutWrite "P2\n")
    catch err => pure (.error err)
  let secondKind := match second with
    | .ok () => "ok"
    | .error err => ioErrorKind err
  let secondMsg := outcomeText second
  let secondIsStopped := yesNo (secondMsg == expectedStoppedLoopVoice)
  let oldVoice := "Io: the libuv loop has been stopped"
  IO.println (s!"record:refusal|case=RM4|leg=plain" ++
    s!"|firstOutcome={unitOutcome first}|firstMessage={escapeField (outcomeText first)}" ++
    s!"|secondOutcome={unitOutcome second}|secondMessage={escapeField secondMsg}" ++
    s!"|secondKind={secondKind}|secondIsStoppedLoop={secondIsStopped}" ++
    s!"|newStoppedVoice={escapeField secondMsg}|oldStoppedVoice={escapeField oldVoice}" ++
    s!"|oldVoiceDiffers={yesNo (secondMsg != oldVoice)}")
  return 0

private def runRM4Carrier : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let result : Except IO.Error (Except IO.Error Unit × Except IO.Error Unit) ←
    try
      LeanIn.Runtime.withCarrierLoop fun lp => do
        let r1 : Except IO.Error Unit ←
          try LeanIn.Runtime.runOn lp e (stdoutWrite "C1\n")
          catch err => pure (.error err)
        let r2 : Except IO.Error Unit ←
          try LeanIn.Runtime.runOn lp e (stdoutWrite "C2\n")
          catch err => pure (.error err)
        pure (.ok (r1, r2))
    catch err => pure (.error err)
  match result with
  | .ok (r1, r2) =>
      IO.println (s!"record:refusal|case=RM4|leg=carrier" ++
        s!"|firstOutcome={unitOutcome r1}|firstMessage={escapeField (outcomeText r1)}" ++
        s!"|secondOutcome={unitOutcome r2}|secondMessage={escapeField (outcomeText r2)}")
  | .error err =>
      let msg := escapeField (ioErrorText err)
      IO.println (s!"record:refusal|case=RM4|leg=carrier" ++
        s!"|firstOutcome=failed|firstMessage={msg}" ++
        s!"|secondOutcome=failed|secondMessage={msg}")
  return 0

private def runRM4Nested : IO UInt32 := do
  let result : Except IO.Error Unit ←
    try
      LeanIn.Runtime.withCarrierLoop fun _ => do
        let inner : Except IO.Error Unit ←
          try
            LeanIn.Runtime.withCarrierLoop fun _ => pure ()
            pure (.ok ())
          catch err => pure (.error err)
        pure inner
    catch err => pure (.error err)
  let (kind, msg) := match result with
    | .ok () => ("ok", "-")
    | .error err => (ioErrorKind err, ioErrorText err)
  let oldVoice := "Runtime.withCarrierLoop: the calling thread already owns a carrier loop; nest operations on one loop through runOn"
  IO.println (s!"record:refusal|case=RM4|leg=nested|kind={kind}" ++
    s!"|message={escapeField msg}" ++
    s!"|oldNestedVoice={escapeField oldVoice}" ++
    s!"|oldVoiceDiffers={yesNo (msg != oldVoice)}")
  return 0

private def runRM4Drive : IO UInt32 := do
  let lp ← LeanIn.Runtime.Io.CarrierLoop.newUnbound
  let ownerIdP ← (IO.Promise.new : IO (IO.Promise Nat))
  let attached ← eventNew
  let detach ← eventNew
  let worker ← IO.asTask (do
    LeanIn.Runtime.Io.CarrierLoop.bindOwner lp
    LeanIn.Runtime.Io.CarrierLoop.bootstrap lp
    let tid := (← IO.getTID).toNat
    IO.Promise.resolve tid ownerIdP
    eventSignal attached
    eventWait detach
    LeanIn.Runtime.Io.CarrierLoop.shutdownAndFree lp) _root_.Task.Priority.dedicated
  eventWait attached
  let ownerTid ← match ← IO.wait ownerIdP.result? with
    | some tid => pure tid
    | none => throw (IO.userError "RM4 drive: owner thread did not report its thread id")
  let hereTid := (← IO.getTID).toNat
  let driveRes : Except IO.Error Bool ←
    try
      let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true
      pure (.ok true)
    catch err => pure (.error err)
  eventSignal detach
  let _ ← IO.wait worker
  let (kind, msg) := match driveRes with
    | .ok _ => ("ok", "-")
    | .error err => (ioErrorKind err, ioErrorText err)
  let oldVoice := s!"Io.CarrierLoop: a loop is driven only by its owning carrier thread ({ownerTid}), not {hereTid}"
  IO.println (s!"record:refusal|case=RM4|leg=drive|kind={kind}" ++
    s!"|message={escapeField msg}|ownerTid={ownerTid}|hereTid={hereTid}" ++
    s!"|oldOwnerVoice={escapeField oldVoice}" ++
    s!"|oldVoiceDiffers={yesNo (msg != oldVoice)}")
  return 0

private def runRM6 : IO UInt32 := do
  let eSpawn ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let spawnBefore : Except IO.Error Unit ←
    try
      let _ ← LeanIn.Runtime.Spawn.spawnCallerLane eSpawn (pure (101 : Nat))
      pure (.ok ())
    catch err => pure (.error err)
  LeanIn.Sched.Executor.stop eSpawn
  let spawnAfter : Except IO.Error Unit ←
    try
      let _ ← LeanIn.Runtime.Spawn.spawnCallerLane eSpawn (pure (102 : Nat))
      pure (.ok ())
    catch err => pure (.error err)

  let attachStep : LeanIn.Task.Task Unit → Nat →
      LeanIn.Task.EAsync IO.Error (LeanIn.Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (LeanIn.Runtime.ParkedLane.Step.continue a)
  let eAttachA ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let ctxNoStop ← makeCtx eAttachA none 0 (LeanIn.Runtime.ownerIdentities eAttachA)
  let hA ← LeanIn.Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2
  let attachNoStopRes ← stepWithCtx ctxNoStop
    (LeanIn.Runtime.ParkedLane.attach hA attachStep)

  let eAttachB ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let attachCapB := LeanIn.Sched.Executor.ownerStop eAttachB (LeanIn.Sched.Executor.workerId eAttachB 0)
  let ctxB0 ← makeCtx eAttachB (some attachCapB) 0 (LeanIn.Runtime.ownerIdentities eAttachB)
  let ctxNoWake : LeanIn.Task.Ctx := { ctxB0 with ownerWake := none }
  let hB ← LeanIn.Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2
  let attachNoIdentityRun ← runOnLane eAttachB
    (stepWithCtx ctxNoWake (LeanIn.Runtime.ParkedLane.attach hB attachStep))
  let attachNoIdentityRes : Option (Except IO.Error (LeanIn.Runtime.ParkedLane.Lane Nat)) :=
    match attachNoIdentityRun with
    | .ok res => res
    | .error err => some (.error err)

  let eAttachC ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let attachCapC := LeanIn.Sched.Executor.ownerStop eAttachC (LeanIn.Sched.Executor.workerId eAttachC 0)
  let ctxNotOwner ← makeCtx eAttachC (some attachCapC) 0 (LeanIn.Runtime.ownerIdentities eAttachC)
  let hC ← LeanIn.Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2
  let attachNotOwnerRes ← stepWithCtx ctxNotOwner
    (LeanIn.Runtime.ParkedLane.attach hC attachStep)

  let homeCapacityRes : Except IO.Error Unit ←
    try
      let _ ← LeanIn.Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 0
      pure (.ok ())
    catch err => pure (.error err)

  let eShared ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let sharedBody : LeanIn.Runtime.Conn → LeanIn.Runtime.Shared (Except IO.Error Unit) :=
    fun _ => pure (.ok ())
  let lp ← LeanIn.Runtime.Io.CarrierLoop.new
  let serveSharedNoLoopRes : Except IO.Error Unit ←
    try
      let _ ← LeanIn.Runtime.serveShared lp eShared (← LeanIn.Runtime.Hooks.new)
        (LeanIn.Runtime.loopback 0) (some 0) (fun _ _ => pure ()) sharedBody
      pure (.ok ())
    catch err => pure (.error err)
  let _ ← try
      lp.shutdownAndFree
      pure ()
    catch _ => pure ()

  let pinnedBody : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit :=
    fun _ => pure ()
  let announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit :=
    fun _ _ => pure ()
  let eGroupZero ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let groupZeroRes : Except IO.Error Unit ←
    try
      let _ ← LeanIn.Runtime.serveGroupCarriers eGroupZero (← LeanIn.Runtime.Hooks.new) 0
        (LeanIn.Runtime.loopback 0) (some 0) false announce pinnedBody
      pure (.ok ())
    catch err => pure (.error err)

  let eGroupExcess ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let groupExcessWorkers := eGroupExcess.workerCount
  let groupExcessRes : Except IO.Error Unit ←
    try
      let _ ← LeanIn.Runtime.serveGroupCarriers eGroupExcess (← LeanIn.Runtime.Hooks.new) 2
        (LeanIn.Runtime.loopback 0) (some 0) false announce pinnedBody
      pure (.ok ())
    catch err => pure (.error err)

  IO.println (s!"record:refusal|case=RM6" ++
    s!"|spawnBefore={exceptKind spawnBefore}" ++
    s!"|spawnAfter={if spawnAfter.isOk then "ok" else "refused"}" ++
    s!"|spawnNoAdmitKind={exceptKind spawnAfter}" ++
    s!"|spawnNoAdmitMessage={escapeField (exceptMessage spawnAfter)}" ++
    s!"|attachNoStopKind={ioOutcomeKind attachNoStopRes}" ++
    s!"|attachNoStopMessage={escapeField (ioOutcomeMessage attachNoStopRes)}" ++
    s!"|attachNoIdentityKind={ioOutcomeKind attachNoIdentityRes}" ++
    s!"|attachNoIdentityMessage={escapeField (ioOutcomeMessage attachNoIdentityRes)}" ++
    s!"|attachNotOwnerKind={ioOutcomeKind attachNotOwnerRes}" ++
    s!"|attachNotOwnerMessage={escapeField (ioOutcomeMessage attachNotOwnerRes)}" ++
    s!"|homeCapacityKind={exceptKind homeCapacityRes}" ++
    s!"|homeCapacityMessage={escapeField (exceptMessage homeCapacityRes)}" ++
    s!"|serveSharedNoLoopKind={exceptKind serveSharedNoLoopRes}" ++
    s!"|serveSharedNoLoopMessage={escapeField (exceptMessage serveSharedNoLoopRes)}" ++
    s!"|groupZeroKind={exceptKind groupZeroRes}" ++
    s!"|groupZeroMessage={escapeField (exceptMessage groupZeroRes)}" ++
    s!"|groupExcessKind={exceptKind groupExcessRes}" ++
    s!"|groupExcessMessage={escapeField (exceptMessage groupExcessRes)}" ++
    s!"|groupExcessWorkers={groupExcessWorkers}")
  return 0

public def dispatch (args : List String) : IO UInt32 :=
  try
    match args with
    | "RM1" :: _ => runRM1
    | "RM5" :: _ => runRM5
    | "RM3" :: _ => runRM3
    | "RM6" :: _ => runRM6
    | "RM4" :: rest =>
        match rest with
        | "plain" :: _ => runRM4Plain
        | "carrier" :: _ => runRM4Carrier
        | "nested" :: _ => runRM4Nested
        | "drive" :: _ => runRM4Drive
        | _ =>
            IO.eprintln "the observation probe RM4 leg must be plain, carrier, nested or drive"
            return 2
    | _ =>
        IO.eprintln "the observation probe takes RM1, RM3, RM4, RM5 or RM6"
        return 2
  catch err =>
    IO.eprintln s!"the observation probe failed: {err}"
    return 2

end RefusalMessageProbe

public def main (args : List String) : IO UInt32 :=
  RefusalMessageProbe.dispatch args
LEAN
}

build_probe() {
  local rsp="$repo_root/$RSP"
  local link="$tmp/link.rsp"
  [[ -f "$rsp" ]] || setup_error "missing link response file: $rsp" \
    "run 'nix develop -c lake build controls' in this checkout first"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" > "$link" ||
    setup_error "could not read the link response file: $rsp"
  local rel obj mod status
  for rel in Runtime/Basic Runtime/Io Runtime/Net Net/Tcp Net/Pipe Net/Process Sched/Executor; do
    if ! grep -q "LeanIn/$rel\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$rel.c.o.export"
      if [[ ! -f "$obj" ]]; then
        mod="LeanIn.${rel//\//.}"
        status=0
        bounded "$BUILD_WATCHDOG" lake build "$mod" "$mod:c.o" \
          > "$tmp/module-build.out" 2>&1 || status=$?
        if (( status == 124 )); then
          setup_error "watchdog expired building $mod for the observation probe"
        fi
        if (( status != 0 )); then
          setup_error "could not build $mod for the observation probe" \
            "$(tail -n 20 "$tmp/module-build.out")"
        fi
      fi
      [[ -f "$obj" ]] || setup_error "missing built object for LeanIn/$rel" \
        "run 'nix develop -c lake build controls' in this checkout first"
      printf '"%s"\n' "$obj" >> "$link"
    fi
  done
  local status=0
  bounded "$BUILD_WATCHDOG" lake env lean --stdin -c "$tmp/RefusalMessageProbe.c" \
    < "$tmp/RefusalMessageProbe.lean" > "$tmp/lean.out" 2> "$tmp/lean.err" || status=$?
  if (( status == 124 )); then
    setup_error "watchdog expired compiling the observation probe"
  fi
  if (( status != 0 )); then
    setup_error "the observation probe did not compile" \
      "$(tail -n 40 "$tmp/lean.out")" "$(tail -n 40 "$tmp/lean.err")"
  fi
  [[ -s "$tmp/RefusalMessageProbe.c" ]] || setup_error "the observation probe produced no C output"
  status=0
  bounded "$BUILD_WATCHDOG" lake env leanc -o "$tmp/refusal-probe" "$tmp/RefusalMessageProbe.c" \
    "@$link" > "$tmp/link.out" 2> "$tmp/link.err" || status=$?
  if (( status == 124 )); then
    setup_error "watchdog expired linking the observation probe"
  fi
  if (( status != 0 )); then
    setup_error "the observation probe did not link" \
      "$(tail -n 30 "$tmp/link.out")" "$(tail -n 30 "$tmp/link.err")"
  fi
  [[ -x "$tmp/refusal-probe" ]] || setup_error "the observation probe was not produced"
}

run_controls() {
  local outfile="$1"
  shift
  local status=0
  : > "$tmp/controls.err"
  bounded "$WATCHDOG" "$EXE" "$@" > "$outfile" 2> "$tmp/controls.err" || status=$?
  if (( status == 124 )); then
    setup_error "watchdog expired running controls $*"
  fi
  if (( status != 0 )); then
    setup_error "controls $* exited $status" "$(tail -n 20 "$tmp/controls.err")"
  fi
}

run_probe() {
  local case_id="$1" outfile="$2" errfile="$3"
  shift 3
  local status=0
  : > "$errfile"
  bounded "$WATCHDOG" "$tmp/refusal-probe" "$case_id" "$@" > "$outfile" 2> "$errfile" || status=$?
  if (( status == 124 )); then
    setup_error "watchdog expired running the $case_id observation probe"
  fi
  if (( status != 0 )); then
    setup_error "the $case_id observation probe exited $status" "$(tail -n 20 "$errfile")"
  fi
}

# --- RM1 — missing-ownerStop pinned connect refusal --------------------------------------------------

readonly RM1_MT01_CONNECT="Io.connect: pinned connect requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
readonly RM1_MT01_PIPE="Io.connectPipePinned: pinned connect requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
readonly RM1_OLD_MT01_CONNECT="Io.connect: a pinned connect requires an owning carrier"
readonly RM1_OLD_MT01_PIPE="Io.connectPipePinned: a pinned connect requires an owning carrier"
readonly RM1_MT13="PinnedClient.connect: the calling step carried no owner-stop capability (Ctx.ownerStop); connect requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop"
readonly RM1_OLD_MT13="PinnedClient.connect: the owning step carried no owner-stop capability"

check_rm1_record() {
  local record="$1"
  parse_record_line "$record" case \
    connectKind connectMessage pipeKind pipeMessage \
    clientKind clientMessage affirmativeOutcome clientAffirmativeOutcome ||
    setup_error "RM1 record is malformed" "record: $record"
  require_field_eq case RM1
  require_field_eq connectKind local
  require_field_eq pipeKind local
  require_field_eq clientKind io
  require_field_eq affirmativeOutcome connected
  require_field_eq clientAffirmativeOutcome connected
  assert_message_field connectMessage "$RM1_MT01_CONNECT" "$RM1_OLD_MT01_CONNECT" \
    "Io.connect: pinned connect" \
    "requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing)" \
    "call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
  assert_message_field pipeMessage "$RM1_MT01_PIPE" "$RM1_OLD_MT01_PIPE" \
    "Io.connectPipePinned: pinned connect" \
    "requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing)" \
    "call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
  assert_message_field clientMessage "$RM1_MT13" "$RM1_OLD_MT13" \
    "PinnedClient.connect: " \
    "carried no owner-stop capability (Ctx.ownerStop)" \
    "call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop"
}

rm1() {
  write_probe_source
  build_probe
  local probe_out="$tmp/rm1.probe.out" probe_err="$tmp/rm1.probe.err"
  run_probe RM1 "$probe_out" "$probe_err"
  local probe_record=""
  extract_case_record "$probe_out" RM1 probe_record ||
    setup_error "the RM1 observation probe did not print exactly one RM1 record" \
      "$(tail -n 10 "$probe_out")"
  check_rm1_record "$probe_record"
  local controls_out="$tmp/rm1.controls.out"
  run_controls "$controls_out" --refusal-message RM1
  local controls_record=""
  extract_case_record "$controls_out" RM1 controls_record ||
    setup_error "controls --refusal-message RM1 did not print exactly one RM1 record" \
      "$(tail -n 10 "$controls_out")"
  check_rm1_record "$controls_record"
  if [[ "$controls_record" != "$probe_record" ]]; then
    then_failed "controls --refusal-message RM1 record differs from the observation probe record" \
      "probe: $probe_record" "controls: $controls_record"
  fi
  printf 'refusal-message-contract: RM1 holds\n'
}

# --- RM2 — stable-voice message table with same-run old-voice contrast --------------------------------

declare -A EXPECTED_KEYS=() EXPECTED_INSTANCE=() EXPECTED_NEW=() EXPECTED_OLD=() \
  EXPECTED_UNCHANGED=() EXPECTED_M1=() EXPECTED_M2=() EXPECTED_M3=()
declare -a EXPECTED_ORDER=()
EXPECTED_COUNT=0

load_expected_table() {
  local row inst new old unchanged m1 m2 m3 extra key count=0
  local f5 f6 f7 f8 f9
  while IFS='|' read -r row inst new old f5 f6 f7 f8 f9; do
    [[ -z "$row$inst$new$old$f5$f6$f7$f8$f9" ]] && continue
    if [[ -z "$f9" && -n "$f6" && -n "$f7" && -n "$f8" && ( "$f5" == "no" || "$f5" == "yes" ) ]]; then
      unchanged="$f5"; m1="$f6"; m2="$f7"; m3="$f8"; extra=""
    elif [[ -z "$f8" && -z "$f9" && -n "$f5" && -n "$f6" && -n "$f7" ]]; then
      unchanged="no"; m1="$f5"; m2="$f6"; m3="$f7"; extra=""
    else
      unchanged=""; m1="$f5"; m2="$f6"; m3="$f7"; extra="${f9:-x}"
    fi
    [[ -n "$row" && -n "$inst" && -n "$new" && -n "$old" && -n "$unchanged" && -n "$m1" && -n "$m2" && -n "$m3" && -z "$extra" ]] ||
      setup_error "the embedded expected table has a malformed row" "row=$row"
    key="$row|$inst"
    [[ -z "${EXPECTED_KEYS[$key]:-}" ]] || setup_error "the embedded expected table repeats $key"
    EXPECTED_KEYS["$key"]=1
    EXPECTED_INSTANCE["$key"]="$inst"
    EXPECTED_NEW["$key"]="$new"
    EXPECTED_OLD["$key"]="$old"
    EXPECTED_UNCHANGED["$key"]="$unchanged"
    EXPECTED_M1["$key"]="$m1"
    EXPECTED_M2["$key"]="$m2"
    EXPECTED_M3["$key"]="$m3"
    EXPECTED_ORDER+=("$key")
    count=$((count + 1))
  done <<'TABLE'
MT01|Io.connect|Io.connect: pinned connect requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop|Io.connect: a pinned connect requires an owning carrier|Io.connect: pinned connect|requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing)|call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop
MT01|Io.connectPipePinned|Io.connectPipePinned: pinned connect requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop|Io.connectPipePinned: a pinned connect requires an owning carrier|Io.connectPipePinned: pinned connect|requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing)|call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop
MT02|Io.connect|Io.connect: pinned connect requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane; run the connect on the lane whose Ctx.ownerStop the step carries|Io.connect: the recorded current identity names a different lane than the settlement capability|Io.connect: pinned connect|requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane|run the connect on the lane whose Ctx.ownerStop the step carries
MT02|Io.connectPipePinned|Io.connectPipePinned: pinned connect requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane; run the connect on the lane whose Ctx.ownerStop the step carries|Io.connectPipePinned: the recorded current identity names a different lane than the settlement capability|Io.connectPipePinned: pinned connect|requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane|run the connect on the lane whose Ctx.ownerStop the step carries
MT03|Io.connect|Io.connect: pinned connect requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none; call it from a runtime step on an executor lane instead of a synthetic context|Io.connect: a pinned connect requires a recorded current lane identity|Io.connect: pinned connect|requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none|call it from a runtime step on an executor lane instead of a synthetic context
MT03|Io.connectPipePinned|Io.connectPipePinned: pinned connect requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none; call it from a runtime step on an executor lane instead of a synthetic context|Io.connectPipePinned: a pinned connect requires a recorded current lane identity|Io.connectPipePinned: pinned connect|requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none|call it from a runtime step on an executor lane instead of a synthetic context
MT04|Io.connect|Io.connect: pinned connect requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn|Io.connect: a pinned connect requires an owning carrier loop|Io.connect: pinned connect|requires the calling thread's registered carrier loop; the thread owns none|run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn
MT04|Io.connectPipePinned|Io.connectPipePinned: pinned connect requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn|Io.connectPipePinned: a pinned connect requires an owning carrier loop|Io.connectPipePinned: pinned connect|requires the calling thread's registered carrier loop; the thread owns none|run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn
MT05|Io.connect|Io.connect: no connect token could be minted because the 32-bit connect-token space is exhausted; wait for an in-flight connect to settle before retrying|Io.connect: the connect-token space is exhausted|Io.connect:|no connect token could be minted because the 32-bit connect-token space is exhausted|wait for an in-flight connect to settle before retrying
MT05|Io.connectPipePinned|Io.connectPipePinned: no connect token could be minted because the 32-bit connect-token space is exhausted; wait for an in-flight connect to settle before retrying|Io.connectPipePinned: the connect-token space is exhausted|Io.connectPipePinned:|no connect token could be minted because the 32-bit connect-token space is exhausted|wait for an in-flight connect to settle before retrying
MT06|Io.connect|Io.connect: no registration ticket could be minted because the 64-bit registration-ticket space is exhausted; wait for in-flight operations to settle before retrying|Io.connect: the registration-ticket space is exhausted|Io.connect:|no registration ticket could be minted because the 64-bit registration-ticket space is exhausted|wait for in-flight operations to settle before retrying
MT06|Io.connectPipePinned|Io.connectPipePinned: no registration ticket could be minted because the 64-bit registration-ticket space is exhausted; wait for in-flight operations to settle before retrying|Io.connectPipePinned: the registration-ticket space is exhausted|Io.connectPipePinned:|no registration ticket could be minted because the 64-bit registration-ticket space is exhausted|wait for in-flight operations to settle before retrying
MT07a|Io.connect|Io.connect: the carrier loop refused the connect submission because its submission queue is full or it stopped; retry the connect on a live loop|Io.connect: the loop refused a connect submission|Io.connect: the carrier loop refused|the carrier loop refused the connect submission because its submission queue is full or it stopped|retry the connect on a live loop
MT07b|Io.connectPipePinned|Io.connectPipePinned: the carrier loop refused the path connect submission because its submission queue is full or it stopped; retry the path connect on a live loop|Io.connectPipePinned: the loop refused a path connect submission|Io.connectPipePinned: the carrier loop refused|the carrier loop refused the path connect submission because its submission queue is full or it stopped|retry the path connect on a live loop
MT08|Io.connect|Io.connect: the loop delivered a mismatched completion for the connect; no connection was produced; retry the connect on a live loop|Io.connect: the loop delivered a mismatched completion|Io.connect: the loop delivered|the loop delivered a mismatched completion for the connect; no connection was produced|retry the connect on a live loop
MT08|Io.connectPipePinned|Io.connectPipePinned: the loop delivered a mismatched completion for the connect; no connection was produced; retry the connect on a live loop|Io.connectPipePinned: the loop delivered a mismatched completion|Io.connectPipePinned: the loop delivered|the loop delivered a mismatched completion for the connect; no connection was produced|retry the connect on a live loop
MT09|Runtime.connectPinned|Runtime.connectPinned: the calling step carries no current firing identity, so the connect's owner cannot be checked; call it from a runtime step on an executor lane|Runtime.connectPinned: the calling step carries no current firing identity, so the connect's owner cannot be checked|Runtime.connectPinned: the calling step|carries no current firing identity, so the connect's owner cannot be checked|call it from a runtime step on an executor lane
MT09|Runtime.connectPipePinned|Runtime.connectPipePinned: the calling step carries no current firing identity, so the connect's owner cannot be checked; call it from a runtime step on an executor lane|Runtime.connectPipePinned: the calling step carries no current firing identity, so the connect's owner cannot be checked|Runtime.connectPipePinned: the calling step|carries no current firing identity, so the connect's owner cannot be checked|call it from a runtime step on an executor lane
MT10|Runtime.connectPinned|Runtime.connectPinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership; pass the executor that owns the calling lane|Runtime.connectPinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership|Runtime.connectPinned: the calling step|fires on a different executor than the one given; an equal worker index is not ownership|pass the executor that owns the calling lane
MT10|Runtime.connectPipePinned|Runtime.connectPipePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership; pass the executor that owns the calling lane|Runtime.connectPipePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership|Runtime.connectPipePinned: the calling step|fires on a different executor than the one given; an equal worker index is not ownership|pass the executor that owns the calling lane
MT11|Runtime.connectPinned|Runtime.connectPinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified; call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn|Runtime.connectPinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified|Runtime.connectPinned: the calling thread|is not registered as the supplied executor's lane, so the connect's owner cannot be verified|call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn
MT11|Runtime.connectPipePinned|Runtime.connectPipePinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified; call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn|Runtime.connectPipePinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified|Runtime.connectPipePinned: the calling thread|is not registered as the supplied executor's lane, so the connect's owner cannot be verified|call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn
MT12|Runtime.connectPinned|Runtime.connectPinned: the returned connection identity does not name the calling step's executor and worker; an equal worker index is not ownership; call the connect on the lane that owns it|Runtime.connectPinned: the returned connection identity does not name the calling step's executor and worker; an equal worker index is not ownership|Runtime.connectPinned: the returned connection identity|does not name the calling step's executor and worker; an equal worker index is not ownership|call the connect on the lane that owns it
MT12|Runtime.connectPipePinned|Runtime.connectPipePinned: the returned connection identity does not name the calling step's executor and worker; an equal worker index is not ownership; call the connect on the lane that owns it|Runtime.connectPipePinned: the returned connection identity does not name the calling step's executor and worker; an equal worker index is not ownership|Runtime.connectPipePinned: the returned connection identity|does not name the calling step's executor and worker; an equal worker index is not ownership|call the connect on the lane that owns it
MT13|exact|PinnedClient.connect: the calling step carried no owner-stop capability (Ctx.ownerStop); connect requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop|PinnedClient.connect: the owning step carried no owner-stop capability|PinnedClient.connect: |carried no owner-stop capability (Ctx.ownerStop)|call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop
MT14|op=PinnedClient.recv|PinnedClient.recv: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane|PinnedClient: operation is not on its owning carrier|PinnedClient.recv: |not firing on the PinnedClient's owning carrier|run the operation on the lane that connected the client, or return the handle to that lane
MT15|exact|Process.spawnPinned: pinned spawn requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop|Process.spawnPinned: a pinned spawn requires an owning carrier|Process.spawnPinned: pinned spawn|requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing)|call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop
MT16|exact|Process.spawnPinned: pinned spawn requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane; run the spawn on the lane whose Ctx.ownerStop the step carries|Process.spawnPinned: the recorded current identity names a different lane than the settlement capability|Process.spawnPinned: pinned spawn|requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane|run the spawn on the lane whose Ctx.ownerStop the step carries
MT17|exact|Process.spawnPinned: pinned spawn requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none; call it from a runtime step on an executor lane instead of a synthetic context|Process.spawnPinned: a pinned spawn requires a recorded current lane identity|Process.spawnPinned: pinned spawn|requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none|call it from a runtime step on an executor lane instead of a synthetic context
MT18|exact|Process.spawnPinned: pinned spawn requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn|Process.spawnPinned: a pinned spawn requires an owning carrier loop|Process.spawnPinned: pinned spawn|requires the calling thread's registered carrier loop; the thread owns none|run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn
MT19|exact|Process.spawnPinned: no spawn token could be minted because the 32-bit spawn-token space is exhausted; wait for in-flight spawns to settle before retrying|Process.spawnPinned: the spawn-token space is exhausted|Process.spawnPinned:|no spawn token could be minted because the 32-bit spawn-token space is exhausted|wait for in-flight spawns to settle before retrying
MT20|exact|Process.spawnPinned: no registration ticket could be minted because the 64-bit registration-ticket space is exhausted; wait for in-flight operations to settle before retrying|Process.spawnPinned: the registration-ticket space is exhausted|Process.spawnPinned:|no registration ticket could be minted because the 64-bit registration-ticket space is exhausted|wait for in-flight operations to settle before retrying
MT21|exact|Process.spawnPinned: the loop delivered a mismatched completion; no process handle was produced; retry the spawn on a live loop|Process.spawnPinned: the loop delivered a mismatched completion|Process.spawnPinned: the loop delivered|the loop delivered a mismatched completion; no process handle was produced|retry the spawn on a live loop
MT22|worker=1|Pinned.placeOn: worker 1's pinned lane refused the placement because its executor stopped accepting pinned work; the placement was not enqueued; use PlacementPolicy.rerouteShared to deliver the body through the calling step's shared route, or place work while the executor admits pinned work|Pinned.placeOn: worker 1's pinned lane refused the placement because its executor stopped accepting pinned work|Pinned.placeOn: worker 1's pinned lane|refused the placement because its executor stopped accepting pinned work; the placement was not enqueued|use PlacementPolicy.rerouteShared to deliver the body through the calling step's shared route, or place work while the executor admits pinned work
MT23|exact|Pinned.finally: the connection owner's executor stopped accepting work before the finalizer could start; the finalizer was not enqueued; run the finalizer while the owner admits pinned work or account the cleanup on a live owner lane|Pinned.finally: the connection owner's executor stopped accepting work before the finalizer could start|Pinned.finally: |executor stopped accepting work before the finalizer could start; the finalizer was not enqueued|run the finalizer while the owner admits pinned work or account the cleanup on a live owner lane
MT24|exact|Pinned.cancelShared: the target owner's executor stopped accepting pinned work before the request was enqueued; the cancellation was not delivered; request cancellation from the target's live owner lane before the executor stops|Pinned.cancelShared: the target owner's executor stopped accepting pinned work before the request|Pinned.cancelShared: |executor stopped accepting pinned work before the request was enqueued; the cancellation was not delivered|request cancellation from the target's live owner lane before the executor stops
MT25|exact|Pinned.cancelShared: the target owner's route is no longer available, so the cancellation was not enqueued; cancel from the target's owning executor while its route is live|Pinned.cancelShared: the target owner's route is no longer available|Pinned.cancelShared: |route is no longer available, so the cancellation was not enqueued|cancel from the target's owning executor while its route is live
MT26|exact|Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle|Pinned: the connection owner's executor closed before the awaited work settled|Pinned: |connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane|redial or resume on a live connection, or catch the closed settlement with Pinned.handle
MT27|what=Pinned.spawn|Pinned.spawn: the step carries no current firing identity, so the connection's owner lane cannot be checked; run the operation from a pinned body on the connection's owner lane|Pinned.spawn: the step carries no current firing identity, so the owner lane cannot be checked|no|Pinned.spawn: the step|carries no current firing identity, so the connection's owner lane cannot be checked|run the operation from a pinned body on the connection's owner lane
MT28|what=Pinned.spawn,worker=1,owner=0|Pinned.spawn: the step is firing on worker 1, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)|Pinned.spawn: the step is firing on worker 1, not the owner worker 0 (or it is on another executor)|no|Pinned.spawn: the step|firing on worker 1, not the connection's owner worker 0 (or it is on another executor)|run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)
MT29|what=Io.Conn.send|Io.Conn.send: the step carries no current firing identity, so the connection's owner lane cannot be checked; run the operation on the connection's owner lane|Io.Conn.send: the step carries no current firing identity, so the owner lane cannot be checked|no|Io.Conn.send: the step|carries no current firing identity, so the connection's owner lane cannot be checked|run the operation on the connection's owner lane
MT30|what=Io.Conn.send,worker=1,owner=0|Io.Conn.send: the step is firing on worker 1, not the connection's owner worker 0 (or it is on another executor); run the operation on the connection's owner lane|Io.Conn.send: the step is firing on worker 1, not the owner worker 0 (or it is on another executor)|no|Io.Conn.send: the step|firing on worker 1, not the connection's owner worker 0 (or it is on another executor)|run the operation on the connection's owner lane
MT31|open1|Udp.PinnedClient.open: the calling step carried no owner-stop capability (Ctx.ownerStop); open requires a carrier-lane step with an owner capability; call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop|Udp.PinnedClient.open: the owning step carried no owner-stop capability|no|Udp.PinnedClient.open: |carried no owner-stop capability (Ctx.ownerStop)|call it from a served handler or Runtime.runOn inside Runtime.withCarrierLoop
MT31|open2|Udp.PinnedClient.open: the step is not firing on its owner-stop capability's lane; run open on the lane whose Ctx.ownerStop the step carries|Udp.PinnedClient.open: the step is not firing on its owner-stop capability's lane|no|Udp.PinnedClient.open: |not firing on its owner-stop capability's lane|run open on the lane whose Ctx.ownerStop the step carries
MT31|open3|Udp.PinnedClient.open: the step carries no current firing identity, so its owner lane cannot be checked; open the client from a runtime step on an executor lane|Udp.PinnedClient.open: the step carries no current firing identity|no|Udp.PinnedClient.open: |carries no current firing identity, so its owner lane cannot be checked|open the client from a runtime step on an executor lane
MT32|op=Udp.PinnedClient.sendTo,worker=1,owner=0|Udp.PinnedClient.sendTo: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane|Udp.PinnedClient.sendTo: the step is firing on worker 1, not the owner worker 0 (or it is on another executor)|no|Udp.PinnedClient.sendTo: the step|is firing on worker 1, not the client's owner worker 0 (or it is on another executor)|run the operation on the client's owner lane
MT32|op=Udp.PinnedClient.sendTo,noIdentity|Udp.PinnedClient.sendTo: the step carries no current firing identity, so the client's owner lane cannot be checked; run the operation on the client's owner lane|Udp.PinnedClient.sendTo: the step carries no current firing identity, so the owner lane cannot be checked|no|Udp.PinnedClient.sendTo: the step|carries no current firing identity, so the client's owner lane cannot be checked|run the operation on the client's owner lane
MT33a|exact|Conn.servePinned: the connection was constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio end), so this wrapper does not install its owner route; serve group-listener, pinned-connect and born-pinned stdio connections through their existing serving route instead|Conn.servePinned: the connection was constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio end), so this wrapper does not install its owner route|no|Conn.servePinned: the connection was constructed on a pinned owner route|this wrapper does not install its owner route|serve group-listener, pinned-connect and born-pinned stdio connections through their existing serving route instead
MT33b|exact|Conn.servePinned: the calling step carries no current firing identity, so the connection's current owner cannot be checked; call it from the accepting carrier's lane|Conn.servePinned: the calling step carries no current firing identity, so the connection's current owner cannot be checked|no|Conn.servePinned: the calling step|carries no current firing identity, so the connection's current owner cannot be checked|call it from the accepting carrier's lane
MT33c|exact|Conn.servePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership; call it with the executor that owns the calling lane|Conn.servePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership|no|Conn.servePinned: the calling step|fires on a different executor than the one given; an equal worker index is not ownership|call it with the executor that owns the calling lane
MT33d|exact|Conn.servePinned: the calling thread is not registered as the supplied executor's lane, so the connection's current owner cannot be verified; call it from a thread registered as the supplied executor's carrier lane|Conn.servePinned: the calling thread is not registered as the supplied executor's lane, so the connection's current owner cannot be verified|no|Conn.servePinned: the calling thread|is not registered as the supplied executor's lane, so the connection's current owner cannot be verified|call it from a thread registered as the supplied executor's carrier lane
MT33e|exact|Conn.servePinned: the connection was not accepted on a carrier loop, so there is no current owner loop to pin it to; serve only a connection accepted on a carrier loop (or use the runtime client route for a connected handle)|Conn.servePinned: the connection was not accepted on a carrier loop, so there is no current owner loop to pin it to|no|Conn.servePinned: the connection was not accepted on a carrier loop|there is no current owner loop to pin it to|serve only a connection accepted on a carrier loop (or use the runtime client route for a connected handle)
MT33f|acceptingThread=1,here=2|Conn.servePinned: the connection's current owner is thread 1, not the calling thread 2; only the connection's current owner may pin it; call Conn.servePinned on the connection's current owner thread|Conn.servePinned: the connection's current owner is thread 1, not the calling thread 2; only the connection's current owner may pin it|no|Conn.servePinned: the connection's current owner is thread 1, not the calling thread 2|only the connection's current owner may pin it|call Conn.servePinned on the connection's current owner thread
MT33g|err=route-detail|Conn.servePinned: the connection already has a delivery route installed, so it was already served: route-detail; serve each connection once on its current owner route|Conn.servePinned: the connection already has a delivery route installed, so it was already served: route-detail|no|Conn.servePinned: the connection already has a delivery route installed|already served: route-detail|serve each connection once on its current owner route
MT34a|exact|ParkedLane.attach: the calling step carries no owner-stop capability (Ctx.ownerStop), so its lane cannot be captured; call attach from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop|ParkedLane.attach: the calling step carries no owner-stop capability, so its lane cannot be captured|no|ParkedLane.attach: the calling step carries no owner-stop capability (Ctx.ownerStop)|its lane cannot be captured|call attach from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop
MT34b|exact|ParkedLane.attach: the calling step carries neither a current firing identity nor an owner-wake route, so its lane cannot be captured; call attach from a runtime step on an executor lane|ParkedLane.attach: the calling step carries no current firing identity or owner-wake route, so its lane cannot be captured|no|ParkedLane.attach: the calling step carries neither|current firing identity nor an owner-wake route, so its lane cannot be captured|call attach from a runtime step on an executor lane
MT34c|exact|ParkedLane.attach: the calling step is not firing on its recorded owner lane, so its lane cannot be captured; call attach from the lane whose owner-stop capability the step carries|ParkedLane.attach: the calling step is not firing on its recorded owner lane|no|ParkedLane.attach: the calling step is not firing on its recorded owner lane|so its lane cannot be captured|call attach from the lane whose owner-stop capability the step carries
MT34d|exact|ParkedLane.attach: the home already has an attached lane, so this loop was not attached; create a fresh Home or reuse the existing Lane|ParkedLane.attach: the home already has an attached lane; one loop may attach|no|ParkedLane.attach: the home already has an attached lane|this loop was not attached|create a fresh Home or reuse the existing Lane
MT34e|capacity=0|ParkedLane.Home.new: capacity 0 leaves no room for an offered item; create the home with capacity at least 1, and use Home.tryOffer when the caller must not park on a full mailbox|ParkedLane.Home.new: capacity 0 leaves no room for a value, so an offerer could never be served|no|ParkedLane.Home.new: capacity 0 leaves no room for an offered item|create the home with capacity at least 1|use Home.tryOffer when the caller must not park on a full mailbox
MT34f|ticket=laneExited|ParkedLane: an offered item's ticket settled as the lane exited before the item ran; observe Lane.awaitExit for the done value and offer only while the home is open|ParkedLane: the lane exited before this item ran|no|ParkedLane: an offered item's ticket settled|lane exited before the item ran|observe Lane.awaitExit for the done value and offer only while the home is open
MT34f|ticket=laneClosed|ParkedLane: an offered item's ticket settled as the lane closed before the item ran; stop offering before Home.close and settle or drain accepted offers|ParkedLane: the lane closed before this item ran|no|ParkedLane: an offered item's ticket settled|lane closed before the item ran|stop offering before Home.close and settle or drain accepted offers
MT34f|ticket=cancelled,reason=test-reason|ParkedLane: an offered item's ticket settled as the lane was cancelled before the item ran: test-reason; observe Lane.awaitExit and offer only while the home is open|ParkedLane: the lane was cancelled before this item ran: test-reason|no|ParkedLane: an offered item's ticket settled|lane was cancelled before the item ran: test-reason|observe Lane.awaitExit and offer only while the home is open
MT34f|ticket=failed,cause=test-cause|ParkedLane: an offered item's ticket settled as the lane failed before the item ran: test-cause; observe Lane.awaitExit and use a fresh home after a failed lane|ParkedLane: the lane failed before this item ran: test-cause|no|ParkedLane: an offered item's ticket settled|lane failed before the item ran: test-cause|observe Lane.awaitExit and use a fresh home after a failed lane
MT34f|ticket=stepCancelled|ParkedLane: the in-flight step was cancelled by the lane's cancellation and did not complete; observe Lane.awaitExit and retry on a fresh home|ParkedLane: the in-flight step was cancelled|no|ParkedLane: the in-flight step was cancelled|by the lane's cancellation and did not complete|observe Lane.awaitExit and retry on a fresh home
MT35|exact|Io.selfStdio: adoption requires the calling thread's registered carrier loop; the thread owns none; run inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)|Io: the calling thread owns no carrier loop|no|Io.selfStdio: adoption requires|thread owns none|run inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)
MT36|fd=2,e=dup-detail|Io.selfStdio: could not duplicate standard descriptor 2 for adoption: dup-detail; the descriptor was left untouched; run adoption where standard descriptors can be duplicated|Io.selfStdio: could not duplicate standard descriptor 2: dup-detail|no|Io.selfStdio: could not duplicate standard descriptor 2|for adoption: dup-detail|run adoption where standard descriptors can be duplicated
MT37|exact|Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop|Io: the libuv loop has been stopped|no|Io: the handle's carrier loop has been released|for example after plain Runtime.run returned|open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop
MT38|exact|Runtime.withCarrierLoop: nested call refused because the calling thread already owns a carrier loop; run nested operations on that loop with Runtime.runOn instead of creating a second loop|Runtime.withCarrierLoop: the calling thread already owns a carrier loop; nest operations on one loop through runOn|no|Runtime.withCarrierLoop: nested call refused|already owns a carrier loop|run nested operations on that loop with Runtime.runOn instead of creating a second loop
MT39|owner=1,here=2|Io.CarrierLoop: a loop is driven only by its owning carrier thread (1), not 2; drive it on its owner thread inside Runtime.withCarrierLoop with Runtime.runOn|Io.CarrierLoop: a loop is driven only by its owning carrier thread (1), not 2|no|Io.CarrierLoop: a loop is driven only by its owning carrier thread (1), not 2|drive it on its owner thread inside|Runtime.withCarrierLoop with Runtime.runOn
MT40|exact|Runtime.serveShared: the calling thread owns no carrier loop; serve on the loop Runtime.withCarrierLoop provides|Runtime.serveShared: the calling thread owns no carrier loop; serve on the loop Runtime.withCarrierLoop provides|yes|Runtime.serveShared:|calling thread owns no carrier loop|serve on the loop Runtime.withCarrierLoop provides
MT41|exact|Runtime.serveShared: the serving owner's executor closed admission before the accepted body could be registered, so the accepted connection would have no body; start serveShared while the executor admits work, or stop accepting before shutting the executor down|Runtime.serveShared: the serving owner's executor closed admission before the accepted body could be registered|no|Runtime.serveShared: the serving owner's executor closed admission|the accepted connection would have no body|start serveShared while the executor admits work, or stop accepting before shutting the executor down
MT42|exact|Runtime.serveShared: a served body settled twice; the private body slot was not overwritten; report the duplicate settlement rather than retrying the same body|Runtime.serveShared: a served body settled twice|no|Runtime.serveShared: a served body settled twice|the private body slot was not overwritten|report the duplicate settlement rather than retrying the same body
MT43|exact|Runtime.serveGroupCarriers: the accepted connection belongs to another loop, so its pinned body was not launched; do not rehome an accepted connection before serving it on the accepting loop|Runtime.serveGroupCarriers: the accepted connection belongs to another loop|no|Runtime.serveGroupCarriers: the accepted connection belongs to another loop|its pinned body was not launched|do not rehome an accepted connection before serving it on the accepting loop
MT44|exact|Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission, so the launch root was not enqueued; launch before the executor stops admitting work or use Runtime.serveShared, which opens an owner-poll session for drain deliveries|Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission|no|Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission|so the launch root was not enqueued|launch before the executor stops admitting work or use Runtime.serveShared, which opens an owner-poll session for drain deliveries
MT45|exact|Drain: the terminal report has no delivery route for its waiters; close the Drain from a runtime step in an executor context so the report can be delivered instead of from a standalone IO action|Drain: the terminal report has no delivery route for its waiters|no|Drain: the terminal report has no delivery route for its waiters|close the Drain from a runtime step in an executor context|instead of from a standalone IO action
MT46|exact|Runtime.serveGroupCarriers: at least one carrier is required, so the group was not started; pass p >= 1|Runtime.serveGroupCarriers: at least one carrier is required|no|Runtime.serveGroupCarriers: at least one carrier is required|so the group was not started|pass p >= 1
MT47|p=2,workers=1|Runtime.serveGroupCarriers: 2 carriers exceed the executor's 1 workers; pass p at most the executor's worker count or use an executor with 2 workers|Runtime.serveGroupCarriers: 2 carriers exceed the executor's 1 workers|no|Runtime.serveGroupCarriers: 2 carriers exceed|the executor's 1 workers|pass p at most the executor's worker count or use an executor with 2 workers
MT48|adopt=shuttingDown|Io.adoptPipe: the selected loop is shutting down and has no table|Io.adoptPipe: the selected loop is shutting down and has no table|yes|Io.adoptPipe:|selected loop is shutting down|has no table
MT48|adopt=noToken|Io.adoptPipe: the adoption-token space is exhausted|Io.adoptPipe: the adoption-token space is exhausted|yes|Io.adoptPipe:|adoption-token space|is exhausted
MT48|adopt=noTicket|Io.adoptPipe: the registration-ticket space is exhausted|Io.adoptPipe: the registration-ticket space is exhausted|yes|Io.adoptPipe:|registration-ticket space|is exhausted
MT48|adopt=submissionRefused|Io.adoptPipe: the selected loop refused the adoption submission|Io.adoptPipe: the selected loop refused the adoption submission|yes|Io.adoptPipe:|selected loop refused|adoption submission
MT48|adopt=mismatchedCompletion|Io.adoptPipe: the loop delivered a mismatched completion|Io.adoptPipe: the loop delivered a mismatched completion|yes|Io.adoptPipe:|loop delivered|mismatched completion
TABLE
  EXPECTED_COUNT=$count
  (( EXPECTED_COUNT == 82 )) || setup_error "the embedded expected table has $EXPECTED_COUNT rows, not 82"
}

DETECT_REASON=""

detect_row_multiset() {
  local -A seen=()
  local rec row inst key count=0 idx=0
  DETECT_REASON=""
  for rec in "${TABLE_RECORDS[@]}"; do
    if ! parse_record_line "$rec" row instance new old controlSite unchanged; then
      DETECT_REASON="malformed table record: $rec"
      return 1
    fi
    row="${REC[row]:-}"
    inst="${REC[instance]:-}"
    key="$row|$inst"
    if [[ -n "${seen[$key]+set}" ]]; then
      DETECT_REASON="duplicate row/instance: $row $inst"
      return 1
    fi
    seen["$key"]=1
    if [[ -z "${EXPECTED_KEYS[$key]:-}" ]]; then
      DETECT_REASON="unexpected row/instance: $row $inst"
      return 1
    fi
    if [[ "${EXPECTED_ORDER[$idx]:-}" != "$key" ]]; then
      DETECT_REASON="row/instance out of expected order at index $idx: $row $inst"
      return 1
    fi
    idx=$((idx + 1))
    count=$((count + 1))
  done
  if (( count != EXPECTED_COUNT )); then
    DETECT_REASON="row count $count, expected $EXPECTED_COUNT"
    return 1
  fi
  for key in "${!EXPECTED_KEYS[@]}"; do
    if [[ -z "${seen[$key]+set}" ]]; then
      DETECT_REASON="missing row/instance: ${key/|/ }"
      return 1
    fi
  done
  return 0
}

rm2() {
  load_expected_table
  local out="$tmp/rm2.table.out"
  run_controls "$out" --refusal-message table
  scan_table_file "$out" ||
    setup_error "controls --refusal-message table printed an unexpected line" "$(cat "$out")"
  if ! detect_row_multiset; then
    then_failed "table row set mismatch" "$DETECT_REASON"
  fi

  local parsed=0 rec row inst key new old controlSite unchanged
  for rec in "${TABLE_RECORDS[@]}"; do
    parse_record_line "$rec" row instance new old controlSite unchanged ||
      setup_error "table record is malformed" "record: $rec"
    row="${REC[row]:-}"
    inst="${REC[instance]:-}"
    new="${REC[new]:-}"
    old="${REC[old]:-}"
    controlSite="${REC[controlSite]:-}"
    unchanged="${REC[unchanged]:-}"
    key="$row|$inst"
    [[ -n "${EXPECTED_KEYS[$key]:-}" ]] ||
      then_failed "unexpected table row/instance" "row: $row" "instance: $inst"
    if ! detect_row_voice "$new" "${EXPECTED_NEW[$key]}" "$old" "${EXPECTED_OLD[$key]}" \
        "$unchanged" "${EXPECTED_UNCHANGED[$key]}"; then
      then_failed "row $row $inst voice relation failed" \
        "expectedNew: ${EXPECTED_NEW[$key]}" "observedNew: $new" \
        "expectedOld: ${EXPECTED_OLD[$key]}" "observedOld: $old" \
        "expectedUnchanged: ${EXPECTED_UNCHANGED[$key]}" "observedUnchanged: $unchanged"
    fi
    if ! detect_clauses "$new" "${EXPECTED_M1[$key]}" "${EXPECTED_M2[$key]}" "${EXPECTED_M3[$key]}"; then
      then_failed "row $row $inst stable voice is missing a required clause" \
        "clauses: [${EXPECTED_M1[$key]}] [${EXPECTED_M2[$key]}] [${EXPECTED_M3[$key]}]" \
        "observedNew: $new"
    fi
    parsed=$((parsed + 1))
  done
  (( parsed == 82 )) || then_failed "table parsed $parsed rows, not 82"

  # same-run detector-validity controls
  local synthetic_new="synthetic-new-voice" synthetic_old="synthetic-old-voice"
  if detect_row_voice "$synthetic_old" "$synthetic_new" "$synthetic_old" "$synthetic_old" no no; then
    setup_error "the voice detector accepted the old voice in the new position"
  fi
  detect_row_voice "$synthetic_new" "$synthetic_new" "$synthetic_old" "$synthetic_old" no no ||
    setup_error "the voice detector rejected a matching new voice"
  if detect_row_voice "$synthetic_new" "$synthetic_new" "$synthetic_new" "$synthetic_new" no no; then
    setup_error "the voice detector accepted new == old for an unchanged=no row"
  fi
  detect_row_voice "$synthetic_new" "$synthetic_new" "$synthetic_new" "$synthetic_new" yes yes ||
    setup_error "the voice detector rejected new == old for an unchanged=yes row"
  if detect_clauses "synthetic-new-voice" "synthetic-new" "missing-clause" "voice"; then
    setup_error "the clause detector accepted a missing clause"
  fi
  detect_clauses "synthetic-new-voice" "synthetic-new" "voice" "synthetic-new" ||
    setup_error "the clause detector rejected a matching clause set"

  local dup_file="$tmp/rm2.duplicate.out" missing_file="$tmp/rm2.missing.out" saved_out="$out" saved_out_copy="$tmp/rm2.table.copy"
  cp "$saved_out" "$saved_out_copy"
  {
    printf '%s\n' "controls for the bridge axioms"
    printf '%s\n' "${TABLE_RECORDS[@]}"
    printf '%s\n' "${TABLE_RECORDS[0]}"
  } > "$dup_file"
  {
    printf '%s\n' "controls for the bridge axioms"
    printf '%s\n' "${TABLE_RECORDS[@]:0:${#TABLE_RECORDS[@]}-1}"
  } > "$missing_file"
  scan_table_file "$dup_file" || setup_error "the synthetic duplicate-row table did not scan"
  if detect_row_multiset; then
    setup_error "the row-set detector accepted a duplicate row"
  fi
  scan_table_file "$missing_file" || setup_error "the synthetic missing-row table did not scan"
  if detect_row_multiset; then
    setup_error "the row-set detector accepted a missing row"
  fi
  scan_table_file "$saved_out_copy" ||
    setup_error "the table output did not re-scan after the detector controls"
  ((${#TABLE_RECORDS[@]} == 82)) ||
    setup_error "the parser self-test read ${#TABLE_RECORDS[@]} rows, not 82"
  local i
  for ((i = 0; i < 82; i++)); do
    parse_record_line "${TABLE_RECORDS[$i]}" row instance new old controlSite unchanged ||
      setup_error "the parser self-test rejected table record $((i + 1))"
  done
  printf 'refusal-message-contract: RM2 holds\n'
}

# --- RM5 — pinned spawn, strict placeOn and connectPinned owner-check refusals -----------------------

readonly RM5_MT15="Process.spawnPinned: pinned spawn requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing); call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
readonly RM5_OLD_MT15="Process.spawnPinned: a pinned spawn requires an owning carrier"
readonly RM5_MT16="Process.spawnPinned: pinned spawn requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane; run the spawn on the lane whose Ctx.ownerStop the step carries"
readonly RM5_OLD_MT16="Process.spawnPinned: the recorded current identity names a different lane than the settlement capability"
readonly RM5_MT17="Process.spawnPinned: pinned spawn requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none; call it from a runtime step on an executor lane instead of a synthetic context"
readonly RM5_OLD_MT17="Process.spawnPinned: a pinned spawn requires a recorded current lane identity"
readonly RM5_MT18="Process.spawnPinned: pinned spawn requires the calling thread's registered carrier loop; the thread owns none; run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn"
readonly RM5_OLD_MT18="Process.spawnPinned: a pinned spawn requires an owning carrier loop"
readonly RM5_MT09_PIN="Runtime.connectPinned: the calling step carries no current firing identity, so the connect's owner cannot be checked; call it from a runtime step on an executor lane"
readonly RM5_OLD_MT09_PIN="Runtime.connectPinned: the calling step carries no current firing identity, so the connect's owner cannot be checked"
readonly RM5_MT09_PIPE="Runtime.connectPipePinned: the calling step carries no current firing identity, so the connect's owner cannot be checked; call it from a runtime step on an executor lane"
readonly RM5_OLD_MT09_PIPE="Runtime.connectPipePinned: the calling step carries no current firing identity, so the connect's owner cannot be checked"
readonly RM5_MT10_PIN="Runtime.connectPinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership; pass the executor that owns the calling lane"
readonly RM5_OLD_MT10_PIN="Runtime.connectPinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership"
readonly RM5_MT10_PIPE="Runtime.connectPipePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership; pass the executor that owns the calling lane"
readonly RM5_OLD_MT10_PIPE="Runtime.connectPipePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership"
readonly RM5_MT11_PIN="Runtime.connectPinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified; call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn"
readonly RM5_OLD_MT11_PIN="Runtime.connectPinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified"
readonly RM5_MT11_PIPE="Runtime.connectPipePinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified; call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn"
readonly RM5_OLD_MT11_PIPE="Runtime.connectPipePinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified"
readonly RM5_MT22="Pinned.placeOn: worker 1's pinned lane refused the placement because its executor stopped accepting pinned work; the placement was not enqueued; use PlacementPolicy.rerouteShared to deliver the body through the calling step's shared route, or place work while the executor admits pinned work"
readonly RM5_OLD_MT22="Pinned.placeOn: worker 1's pinned lane refused the placement because its executor stopped accepting pinned work"

check_rm5_record() {
  local record="$1"
  parse_record_line "$record" case \
    spawnNoOwnerKind spawnNoOwnerMessage \
    spawnLaneMismatchKind spawnLaneMismatchMessage \
    spawnNoIdentityKind spawnNoIdentityMessage \
    spawnNoLoopKind spawnNoLoopMessage \
    connectNoIdentityKind connectNoIdentityMessage \
    connectWrongExecutorKind connectWrongExecutorMessage \
    connectNotRegisteredKind connectNotRegisteredMessage \
    connectPipeNoIdentityMessage connectPipeWrongExecutorMessage connectPipeNotRegisteredMessage \
    connectIdentityMismatch placeOnWorker placeOnAcceptedValue placeOnAcceptedRuns placeOnRefusalBodyRuns \
    placeOnChannel placeOnKind placeOnMessage placeOnResumedOnOwner ||
    setup_error "RM5 record is malformed" "record: $record"
  require_field_eq case RM5
  require_field_eq spawnNoOwnerKind refused
  require_field_eq spawnLaneMismatchKind refused
  require_field_eq spawnNoIdentityKind refused
  require_field_eq spawnNoLoopKind refused
  require_field_eq connectNoIdentityKind local
  require_field_eq connectWrongExecutorKind local
  require_field_eq connectNotRegisteredKind local
  require_field_eq connectIdentityMismatch not-stageable-via-public-context
  require_field_eq placeOnWorker 1
  require_field_eq placeOnAcceptedValue 7
  require_field_eq placeOnAcceptedRuns 1
  require_field_eq placeOnRefusalBodyRuns 0
  require_field_eq placeOnChannel thrown
  require_field_eq placeOnKind userError
  require_field_eq placeOnResumedOnOwner yes
  assert_message_field spawnNoOwnerMessage "$RM5_MT15" "$RM5_OLD_MT15" \
    "Process.spawnPinned: pinned spawn" \
    "requires the calling step's Ctx.ownerWake? and Ctx.ownerStop capabilities (one or both are missing)" \
    "call it from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
  assert_message_field spawnLaneMismatchMessage "$RM5_MT16" "$RM5_OLD_MT16" \
    "Process.spawnPinned: pinned spawn" \
    "requires the recorded current firing identity to name the same lane as Ctx.ownerStop; the identity names another lane" \
    "run the spawn on the lane whose Ctx.ownerStop the step carries"
  assert_message_field spawnNoIdentityMessage "$RM5_MT17" "$RM5_OLD_MT17" \
    "Process.spawnPinned: pinned spawn" \
    "requires a recorded current lane identity from Ctx.currentOwnerLane?; the step carries none" \
    "call it from a runtime step on an executor lane instead of a synthetic context"
  assert_message_field spawnNoLoopMessage "$RM5_MT18" "$RM5_OLD_MT18" \
    "Process.spawnPinned: pinned spawn" \
    "requires the calling thread's registered carrier loop; the thread owns none" \
    "run it inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn"
  assert_message_field connectNoIdentityMessage "$RM5_MT09_PIN" "$RM5_OLD_MT09_PIN" \
    "Runtime.connectPinned: the calling step" \
    "carries no current firing identity, so the connect's owner cannot be checked" \
    "call it from a runtime step on an executor lane"
  assert_message_field connectWrongExecutorMessage "$RM5_MT10_PIN" "$RM5_OLD_MT10_PIN" \
    "Runtime.connectPinned: the calling step" \
    "fires on a different executor than the one given; an equal worker index is not ownership" \
    "pass the executor that owns the calling lane"
  assert_message_field connectNotRegisteredMessage "$RM5_MT11_PIN" "$RM5_OLD_MT11_PIN" \
    "Runtime.connectPinned: the calling thread" \
    "is not registered as the supplied executor's lane, so the connect's owner cannot be verified" \
    "call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn"
  assert_message_field connectPipeNoIdentityMessage "$RM5_MT09_PIPE" "$RM5_OLD_MT09_PIPE" \
    "Runtime.connectPipePinned: the calling step" \
    "carries no current firing identity, so the connect's owner cannot be checked" \
    "call it from a runtime step on an executor lane"
  assert_message_field connectPipeWrongExecutorMessage "$RM5_MT10_PIPE" "$RM5_OLD_MT10_PIPE" \
    "Runtime.connectPipePinned: the calling step" \
    "fires on a different executor than the one given; an equal worker index is not ownership" \
    "pass the executor that owns the calling lane"
  assert_message_field connectPipeNotRegisteredMessage "$RM5_MT11_PIPE" "$RM5_OLD_MT11_PIPE" \
    "Runtime.connectPipePinned: the calling thread" \
    "is not registered as the supplied executor's lane, so the connect's owner cannot be verified" \
    "call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn"
  assert_message_field placeOnMessage "$RM5_MT22" "$RM5_OLD_MT22" \
    "Pinned.placeOn: worker 1's pinned lane" \
    "refused the placement because its executor stopped accepting pinned work; the placement was not enqueued" \
    "use PlacementPolicy.rerouteShared to deliver the body through the calling step's shared route, or place work while the executor admits pinned work"
}

rm5() {
  write_probe_source
  build_probe
  local probe_out="$tmp/rm5.probe.out" probe_err="$tmp/rm5.probe.err"
  run_probe RM5 "$probe_out" "$probe_err"
  local probe_record=""
  extract_case_record "$probe_out" RM5 probe_record ||
    setup_error "the RM5 observation probe did not print exactly one RM5 record" \
      "$(tail -n 20 "$probe_out")"
  check_rm5_record "$probe_record"
  local controls_out="$tmp/rm5.controls.out"
  run_controls "$controls_out" --refusal-message RM5
  local controls_record=""
  extract_case_record "$controls_out" RM5 controls_record ||
    setup_error "controls --refusal-message RM5 did not print exactly one RM5 record" \
      "$(tail -n 20 "$controls_out")"
  check_rm5_record "$controls_record"
  if [[ "$controls_record" != "$probe_record" ]]; then
    then_failed "controls --refusal-message RM5 record differs from the observation probe record" \
      "probe: $probe_record" "controls: $controls_record"
  fi
  printf 'refusal-message-contract: RM5 holds\n'
}

# --- RM6 — bounded-route delivery refusals -----------------------------------------------------------

readonly RM6_MT44="Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission, so the launch root was not enqueued; launch before the executor stops admitting work or use Runtime.serveShared, which opens an owner-poll session for drain deliveries"
readonly RM6_OLD_MT44="Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission"
readonly RM6_MT34A="ParkedLane.attach: the calling step carries no owner-stop capability (Ctx.ownerStop), so its lane cannot be captured; call attach from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
readonly RM6_OLD_MT34A="ParkedLane.attach: the calling step carries no owner-stop capability, so its lane cannot be captured"
readonly RM6_MT34B="ParkedLane.attach: the calling step carries neither a current firing identity nor an owner-wake route, so its lane cannot be captured; call attach from a runtime step on an executor lane"
readonly RM6_OLD_MT34B="ParkedLane.attach: the calling step carries no current firing identity or owner-wake route, so its lane cannot be captured"
readonly RM6_MT34C="ParkedLane.attach: the calling step is not firing on its recorded owner lane, so its lane cannot be captured; call attach from the lane whose owner-stop capability the step carries"
readonly RM6_OLD_MT34C="ParkedLane.attach: the calling step is not firing on its recorded owner lane"
readonly RM6_MT34E="ParkedLane.Home.new: capacity 0 leaves no room for an offered item; create the home with capacity at least 1, and use Home.tryOffer when the caller must not park on a full mailbox"
readonly RM6_OLD_MT34E="ParkedLane.Home.new: capacity 0 leaves no room for a value, so an offerer could never be served"
readonly RM6_MT40="Runtime.serveShared: the calling thread owns no carrier loop; serve on the loop Runtime.withCarrierLoop provides"
readonly RM6_OLD_MT40="Runtime.serveShared: the calling thread owns no carrier loop; serve on the loop Runtime.withCarrierLoop provides"
readonly RM6_MT46="Runtime.serveGroupCarriers: at least one carrier is required, so the group was not started; pass p >= 1"
readonly RM6_OLD_MT46="Runtime.serveGroupCarriers: at least one carrier is required"

check_rm6_record() {
  local record="$1"
  parse_record_line "$record" case \
    spawnBefore spawnAfter spawnNoAdmitKind spawnNoAdmitMessage \
    attachNoStopKind attachNoStopMessage \
    attachNoIdentityKind attachNoIdentityMessage \
    attachNotOwnerKind attachNotOwnerMessage \
    homeCapacityKind homeCapacityMessage \
    serveSharedNoLoopKind serveSharedNoLoopMessage \
    groupZeroKind groupZeroMessage \
    groupExcessKind groupExcessMessage groupExcessWorkers ||
    setup_error "RM6 record is malformed" "record: $record"
  require_field_eq case RM6
  require_field_eq spawnBefore ok
  require_field_eq serveSharedNoLoopKind userError
  [[ "$RM6_MT40" == "$RM6_OLD_MT40" ]] ||
    setup_error "the embedded MT40 expected new and old literals differ"
  require_field_eq serveSharedNoLoopMessage "$RM6_MT40"
  if ! detect_clauses "${REC[serveSharedNoLoopMessage]:-}" \
      "Runtime.serveShared:" \
      "calling thread owns no carrier loop" \
      "serve on the loop Runtime.withCarrierLoop provides"; then
    then_failed "serveSharedNoLoopMessage is missing a required clause" \
      "observed: ${REC[serveSharedNoLoopMessage]:-}"
  fi
  require_field_eq spawnAfter refused
  require_field_eq spawnNoAdmitKind userError
  assert_message_field spawnNoAdmitMessage "$RM6_MT44" "$RM6_OLD_MT44" \
    "Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission" \
    "so the launch root was not enqueued" \
    "launch before the executor stops admitting work or use Runtime.serveShared, which opens an owner-poll session for drain deliveries"
  local field
  for field in attachNoStopMessage attachNoIdentityMessage attachNotOwnerMessage; do
    [[ "${REC[$field]:-}" == "ParkedLane.attach:"* ]] ||
      then_failed "$field does not start with ParkedLane.attach:" "field: $field" "observed: ${REC[$field]:-}"
  done
  require_field_eq attachNoStopKind userError
  assert_message_field attachNoStopMessage "$RM6_MT34A" "$RM6_OLD_MT34A" \
    "ParkedLane.attach: the calling step carries no owner-stop capability (Ctx.ownerStop)" \
    "its lane cannot be captured" \
    "call attach from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"
  require_field_eq attachNoIdentityKind userError
  assert_message_field attachNoIdentityMessage "$RM6_MT34B" "$RM6_OLD_MT34B" \
    "ParkedLane.attach: the calling step carries neither" \
    "current firing identity nor an owner-wake route, so its lane cannot be captured" \
    "call attach from a runtime step on an executor lane"
  require_field_eq attachNotOwnerKind userError
  assert_message_field attachNotOwnerMessage "$RM6_MT34C" "$RM6_OLD_MT34C" \
    "ParkedLane.attach: the calling step is not firing on its recorded owner lane" \
    "so its lane cannot be captured" \
    "call attach from the lane whose owner-stop capability the step carries"
  require_field_eq homeCapacityKind userError
  assert_message_field homeCapacityMessage "$RM6_MT34E" "$RM6_OLD_MT34E" \
    "ParkedLane.Home.new: capacity 0 leaves no room for an offered item" \
    "create the home with capacity at least 1" \
    "use Home.tryOffer when the caller must not park on a full mailbox"
  require_field_eq groupZeroKind userError
  assert_message_field groupZeroMessage "$RM6_MT46" "$RM6_OLD_MT46" \
    "Runtime.serveGroupCarriers: at least one carrier is required" \
    "so the group was not started" \
    "pass p >= 1"
  require_field_eq groupExcessKind userError
  local workers="${REC[groupExcessWorkers]:-}"
  if [[ ! "$workers" =~ ^[0-9]+$ ]]; then
    then_failed "groupExcessWorkers is not a nonempty decimal value" \
      "field: groupExcessWorkers" "observed: $workers"
  fi
  require_field_eq groupExcessWorkers 1
  local expected_new="" expected_old=""
  printf -v expected_new "Runtime.serveGroupCarriers: 2 carriers exceed the executor's %s workers; pass p at most the executor's worker count or use an executor with 2 workers" \
    "$workers"
  printf -v expected_old "Runtime.serveGroupCarriers: 2 carriers exceed the executor's %s workers" \
    "$workers"
  assert_message_field groupExcessMessage "$expected_new" "$expected_old" \
    "Runtime.serveGroupCarriers: 2 carriers exceed" \
    "the executor's ${workers} workers" \
    "pass p at most the executor's worker count or use an executor with 2 workers"
}

rm6() {
  write_probe_source
  build_probe
  local probe_out="$tmp/rm6.probe.out" probe_err="$tmp/rm6.probe.err"
  run_probe RM6 "$probe_out" "$probe_err"
  local probe_record=""
  extract_case_record "$probe_out" RM6 probe_record ||
    setup_error "the RM6 observation probe did not print exactly one RM6 record" \
      "$(tail -n 10 "$probe_out")"
  check_rm6_record "$probe_record"
  local controls_out="$tmp/rm6.controls.out"
  run_controls "$controls_out" --refusal-message RM6
  local controls_record=""
  extract_case_record "$controls_out" RM6 controls_record ||
    setup_error "controls --refusal-message RM6 did not print exactly one RM6 record" \
      "$(tail -n 10 "$controls_out")"
  check_rm6_record "$controls_record"
  if [[ "$controls_record" != "$probe_record" ]]; then
    then_failed "controls --refusal-message RM6 record differs from the observation probe record" \
      "probe: $probe_record" "controls: $controls_record"
  fi
  printf 'refusal-message-contract: RM6 holds\n'
}

# --- RM3 — self-stdio adoption entry refusal (no carrier loop) with affinity control -----------------

readonly RM3_MT35="Io.selfStdio: adoption requires the calling thread's registered carrier loop; the thread owns none; run inside a carrier or under Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)"
readonly RM3_OLD_AFFINITY="Io: the calling thread owns no carrier loop"

check_rm3_record() {
  local record="$1"
  parse_record_line "$record" case \
    stdoutKind stdoutMessage stdoutIsAffinityNoCarrier \
    stdinKind stdinMessage stdinIsAffinityNoCarrier \
    stderrKind stderrMessage stderrIsAffinityNoCarrier \
    affinityKind affinityMessage affinityIsAffinityNoCarrier affinityConstant \
    adoptionOutcome adoptionMessage adoptionIsAffinityNoCarrier \
    loopContext adoptionFirstContext adoptionSecondContext \
    adoptionSameContext adoptionContextMatchesLoop adoptionCloseOutcome \
    newAdoptionVoice oldAdoptionVoice oldEqualsAffinity newDiffersFromOld ||
    setup_error "RM3 record is malformed" "record: $record"
  require_field_eq case RM3
  require_field_eq stdoutKind userError
  require_field_eq stdinKind userError
  require_field_eq stderrKind userError
  require_field_eq stdoutIsAffinityNoCarrier yes
  require_field_eq stdinIsAffinityNoCarrier yes
  require_field_eq stderrIsAffinityNoCarrier yes
  require_field_eq affinityKind userError
  require_field_eq affinityMessage "$RM3_OLD_AFFINITY"
  require_field_eq affinityConstant "$RM3_OLD_AFFINITY"
  require_field_eq affinityIsAffinityNoCarrier yes
  require_field_eq adoptionOutcome adopted
  require_field_eq adoptionMessage -
  require_field_eq adoptionIsAffinityNoCarrier no
  require_field_eq adoptionSameContext yes
  require_field_eq adoptionContextMatchesLoop yes
  require_field_eq adoptionCloseOutcome ok
  local field value
  for field in loopContext adoptionFirstContext adoptionSecondContext; do
    value="${REC[$field]:-}"
    if [[ ! "$value" =~ ^[0-9]+$ ]]; then
      then_failed "$field is not a nonempty decimal value" "field: $field" "observed: $value"
    fi
  done
  if [[ "${REC[adoptionFirstContext]}" != "${REC[adoptionSecondContext]}" ||
        "${REC[adoptionFirstContext]}" != "${REC[loopContext]}" ]]; then
    then_failed "adoption contexts do not match the carrier loop context" \
      "loopContext: ${REC[loopContext]}" \
      "adoptionFirstContext: ${REC[adoptionFirstContext]}" \
      "adoptionSecondContext: ${REC[adoptionSecondContext]}"
  fi
  assert_message_field stdoutMessage "$RM3_MT35" "$RM3_OLD_AFFINITY" \
    "Io.selfStdio: adoption requires" \
    "thread owns none" \
    "Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)"
  assert_message_field stdinMessage "$RM3_MT35" "$RM3_OLD_AFFINITY" \
    "Io.selfStdio: adoption requires" \
    "thread owns none" \
    "Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)"
  assert_message_field stderrMessage "$RM3_MT35" "$RM3_OLD_AFFINITY" \
    "Io.selfStdio: adoption requires" \
    "thread owns none" \
    "Runtime.withCarrierLoop with Runtime.runOn (plain Runtime.run provides one only for its own fresh branch's lifetime)"
  require_field_eq newAdoptionVoice "$RM3_MT35"
  if [[ "${REC[newAdoptionVoice]}" != "${REC[stdoutMessage]}" ]]; then
    then_failed "newAdoptionVoice does not equal stdoutMessage" \
      "newAdoptionVoice: ${REC[newAdoptionVoice]}" "stdoutMessage: ${REC[stdoutMessage]}"
  fi
  require_field_eq oldAdoptionVoice "$RM3_OLD_AFFINITY"
  local old_eq=no
  [[ "${REC[oldAdoptionVoice]}" == "${REC[affinityConstant]}" ]] && old_eq=yes
  require_field_eq oldEqualsAffinity "$old_eq"
  require_field_eq oldEqualsAffinity yes
  local new_differs=no
  [[ "${REC[newAdoptionVoice]}" != "${REC[oldAdoptionVoice]}" ]] && new_differs=yes
  require_field_eq newDiffersFromOld "$new_differs"
  require_field_eq newDiffersFromOld yes
}

rm3_stable_signature() {
  local record="$1" outvar="$2" field sig=""
  parse_record_line "$record" case \
    stdoutKind stdoutMessage stdoutIsAffinityNoCarrier \
    stdinKind stdinMessage stdinIsAffinityNoCarrier \
    stderrKind stderrMessage stderrIsAffinityNoCarrier \
    affinityKind affinityMessage affinityIsAffinityNoCarrier affinityConstant \
    adoptionOutcome adoptionMessage adoptionIsAffinityNoCarrier \
    loopContext adoptionFirstContext adoptionSecondContext \
    adoptionSameContext adoptionContextMatchesLoop adoptionCloseOutcome \
    newAdoptionVoice oldAdoptionVoice oldEqualsAffinity newDiffersFromOld ||
    return 1
  for field in case stdoutKind stdoutMessage stdoutIsAffinityNoCarrier \
    stdinKind stdinMessage stdinIsAffinityNoCarrier \
    stderrKind stderrMessage stderrIsAffinityNoCarrier \
    affinityKind affinityMessage affinityIsAffinityNoCarrier affinityConstant \
    adoptionOutcome adoptionMessage adoptionIsAffinityNoCarrier \
    adoptionSameContext adoptionContextMatchesLoop adoptionCloseOutcome \
    newAdoptionVoice oldAdoptionVoice oldEqualsAffinity newDiffersFromOld; do
    sig+="${field}=${REC[$field]}|"
  done
  printf -v "$outvar" '%s' "$sig"
}

rm3() {
  write_probe_source
  build_probe
  local probe_out="$tmp/rm3.probe.out" probe_err="$tmp/rm3.probe.err"
  run_probe RM3 "$probe_out" "$probe_err"
  local probe_record=""
  extract_case_record "$probe_out" RM3 probe_record ||
    setup_error "the RM3 observation probe did not print exactly one RM3 record" \
      "$(tail -n 10 "$probe_out")"
  check_rm3_record "$probe_record"
  local controls_out="$tmp/rm3.controls.out"
  run_controls "$controls_out" --refusal-message RM3
  local controls_record=""
  extract_case_record "$controls_out" RM3 controls_record ||
    setup_error "controls --refusal-message RM3 did not print exactly one RM3 record" \
      "$(tail -n 10 "$controls_out")"
  check_rm3_record "$controls_record"
  local probe_sig="" controls_sig=""
  rm3_stable_signature "$probe_record" probe_sig ||
    setup_error "the RM3 observation probe record could not be re-parsed"
  rm3_stable_signature "$controls_record" controls_sig ||
    setup_error "the RM3 controls record could not be re-parsed"
  if [[ "$probe_sig" != "$controls_sig" ]]; then
    then_failed "controls --refusal-message RM3 record differs from the observation probe on process-stable fields" \
      "probe: $probe_sig" "controls: $controls_sig"
  fi
  printf 'refusal-message-contract: RM3 holds\n'
}

# --- RM4 — entry-form: plain Runtime.run post-return refusal vs withCarrierLoop, nested and non-owner drive -

readonly RM4_MT37="Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop"
readonly RM4_OLD_MT37="Io: the libuv loop has been stopped"
readonly RM4_MT38="Runtime.withCarrierLoop: nested call refused because the calling thread already owns a carrier loop; run nested operations on that loop with Runtime.runOn instead of creating a second loop"
readonly RM4_OLD_MT38="Runtime.withCarrierLoop: the calling thread already owns a carrier loop; nest operations on one loop through runOn"

# split_rm4_stdout <file> <leg> <yes|no> <record_outvar> <remainder_file> — remove the optional controls
# header when allowed and the single RM4 leg record line, preserving every other stdout byte exactly.
split_rm4_stdout() {
  local file="$1" leg="$2" allow_header="$3" outvar="$4" remainder_file="$5"
  local line line_count=0 record_line="" record_count=0 size last_byte
  [[ -f "$file" ]] || return 1
  : > "$remainder_file" || return 1
  size=$(wc -c < "$file") || return 1
  (( size > 0 )) || return 1
  last_byte=$(tail -c 1 "$file" | od -An -tx1 | tr -d ' \n') || return 1
  [[ "$last_byte" == "0a" ]] || return 1
  while IFS= read -r line; do
    line_count=$((line_count + 1))
    [[ "$line" != *$'\r'* ]] || return 1
    if (( line_count == 1 )) && [[ "$allow_header" == yes ]] && [[ "$line" == "controls for the bridge axioms" ]]; then
      continue
    fi
    if [[ "$line" == "record:refusal|case=RM4|leg=${leg}|"* ]]; then
      record_count=$((record_count + 1))
      record_line="$line"
      continue
    fi
    printf '%s\n' "$line" >> "$remainder_file" || return 1
  done < "$file"
  (( record_count == 1 )) || return 1
  printf -v "$outvar" '%s' "$record_line"
  return 0
}

assert_remainder_bytes() {
  local file="$1" expected_literal="$2" label="$3"
  local expected_file="$tmp/rm4.expected.bytes"
  printf '%b' "$expected_literal" > "$expected_file" ||
    setup_error "could not write the expected captured stdout bytes"
  if ! cmp -s "$file" "$expected_file"; then
    then_failed "$label captured stdout bytes differ" \
      "expected bytes: $(od -An -tx1 "$expected_file" | tr -d '\n')" \
      "observed bytes: $(od -An -tx1 "$file" | tr -d '\n')"
  fi
}

check_rm4_plain_record() {
  local record="$1" rem="$2"
  parse_record_line "$record" case leg \
    firstOutcome firstMessage secondOutcome secondMessage secondKind secondIsStoppedLoop \
    newStoppedVoice oldStoppedVoice oldVoiceDiffers ||
    setup_error "RM4 plain record is malformed" "record: $record"
  require_field_eq case RM4
  require_field_eq leg plain
  require_field_eq firstOutcome ok
  require_field_eq firstMessage -
  require_field_eq secondOutcome refused
  require_field_eq secondKind userError
  assert_message_field secondMessage "$RM4_MT37" "$RM4_OLD_MT37" \
    "Io: the handle's carrier loop has been released" \
    "(for example after plain Runtime.run returned), so the operation cannot submit" \
    "Runtime.withCarrierLoop and use Runtime.runOn"
  require_field_eq newStoppedVoice "$RM4_MT37"
  if [[ "${REC[newStoppedVoice]}" != "${REC[secondMessage]}" ]]; then
    then_failed "newStoppedVoice does not equal secondMessage" \
      "newStoppedVoice: ${REC[newStoppedVoice]}" "secondMessage: ${REC[secondMessage]}"
  fi
  require_field_eq oldStoppedVoice "$RM4_OLD_MT37"
  local differs=no
  [[ "${REC[secondMessage]}" != "${REC[oldStoppedVoice]}" ]] && differs=yes
  require_field_eq oldVoiceDiffers "$differs"
  require_field_eq oldVoiceDiffers yes
  require_field_eq secondIsStoppedLoop yes
  assert_remainder_bytes "$rem" 'P1\n' "plain leg"
}

check_rm4_carrier_record() {
  local record="$1" rem="$2"
  parse_record_line "$record" case leg firstOutcome firstMessage secondOutcome secondMessage ||
    setup_error "RM4 carrier record is malformed" "record: $record"
  require_field_eq case RM4
  require_field_eq leg carrier
  require_field_eq firstOutcome ok
  require_field_eq firstMessage -
  require_field_eq secondOutcome ok
  require_field_eq secondMessage -
  assert_remainder_bytes "$rem" 'C1\nC2\n' "carrier leg"
}

check_rm4_nested_record() {
  local record="$1" rem="$2"
  parse_record_line "$record" case leg kind message oldNestedVoice oldVoiceDiffers ||
    setup_error "RM4 nested record is malformed" "record: $record"
  require_field_eq case RM4
  require_field_eq leg nested
  require_field_eq kind userError
  assert_message_field message "$RM4_MT38" "$RM4_OLD_MT38" \
    "Runtime.withCarrierLoop: nested call refused" \
    "already owns a carrier loop" \
    "Runtime.runOn"
  require_field_eq oldNestedVoice "$RM4_OLD_MT38"
  local differs=no
  [[ "${REC[message]}" != "${REC[oldNestedVoice]}" ]] && differs=yes
  require_field_eq oldVoiceDiffers "$differs"
  require_field_eq oldVoiceDiffers yes
  assert_remainder_bytes "$rem" '' "nested leg"
}

check_rm4_drive_record() {
  local record="$1"
  parse_record_line "$record" case leg kind message ownerTid hereTid oldOwnerVoice oldVoiceDiffers ||
    setup_error "RM4 drive record is malformed" "record: $record"
  require_field_eq case RM4
  require_field_eq leg drive
  require_field_eq kind userError
  local field value
  for field in ownerTid hereTid; do
    value="${REC[$field]:-}"
    if [[ ! "$value" =~ ^[0-9]+$ ]]; then
      then_failed "$field is not a nonempty decimal value" "field: $field" "observed: $value"
    fi
  done
  if [[ "${REC[ownerTid]}" == "${REC[hereTid]}" ]]; then
    then_failed "ownerTid and hereTid are not distinct" \
      "ownerTid: ${REC[ownerTid]}" "hereTid: ${REC[hereTid]}"
  fi
  local expected_new="" expected_old=""
  printf -v expected_new 'Io.CarrierLoop: a loop is driven only by its owning carrier thread (%s), not %s; drive it on its owner thread inside Runtime.withCarrierLoop with Runtime.runOn' \
    "${REC[ownerTid]}" "${REC[hereTid]}"
  printf -v expected_old 'Io.CarrierLoop: a loop is driven only by its owning carrier thread (%s), not %s' \
    "${REC[ownerTid]}" "${REC[hereTid]}"
  assert_message_field message "$expected_new" "$expected_old" \
    "Io.CarrierLoop: a loop is driven only by its owning carrier thread" \
    "not ${REC[hereTid]}" \
    "drive it on its owner thread inside Runtime.withCarrierLoop with Runtime.runOn"
  require_field_eq oldOwnerVoice "$expected_old"
  local differs=no
  [[ "${REC[message]}" != "${REC[oldOwnerVoice]}" ]] && differs=yes
  require_field_eq oldVoiceDiffers "$differs"
  require_field_eq oldVoiceDiffers yes
}

rm4_drive_signature() {
  local record="$1" outvar="$2"
  parse_record_line "$record" case leg kind message ownerTid hereTid oldOwnerVoice oldVoiceDiffers ||
    return 1
  printf -v "$outvar" 'kind=%s|oldVoiceDiffers=%s' "${REC[kind]}" "${REC[oldVoiceDiffers]}"
}

run_rm4_probe_leg() {
  local leg="$1"
  local out="$tmp/rm4.probe.$leg.out" err="$tmp/rm4.probe.$leg.err"
  local record="" rem="$tmp/rm4.probe.$leg.rem"
  run_probe RM4 "$out" "$err" "$leg"
  split_rm4_stdout "$out" "$leg" no record "$rem" ||
    setup_error "the RM4 $leg observation probe printed malformed output" "$(tail -n 10 "$out")"
  printf '%s' "$record" > "$tmp/rm4.probe.$leg.record" ||
    setup_error "could not save the RM4 $leg observation probe record"
  case "$leg" in
    plain) check_rm4_plain_record "$record" "$rem" ;;
    carrier) check_rm4_carrier_record "$record" "$rem" ;;
    nested) check_rm4_nested_record "$record" "$rem" ;;
    drive) check_rm4_drive_record "$record" ;;
  esac
}

run_rm4_controls_leg() {
  local leg="$1"
  local out="$tmp/rm4.controls.$leg.out"
  local record="" rem="$tmp/rm4.controls.$leg.rem"
  run_controls "$out" --refusal-message RM4 "$leg"
  split_rm4_stdout "$out" "$leg" yes record "$rem" ||
    setup_error "controls --refusal-message RM4 $leg printed malformed output" "$(tail -n 10 "$out")"
  local probe_record=""
  probe_record="$(cat "$tmp/rm4.probe.$leg.record")" ||
    setup_error "could not read the RM4 $leg observation probe record"
  case "$leg" in
    plain)
      check_rm4_plain_record "$record" "$rem"
      if [[ "$record" != "$probe_record" ]]; then
        then_failed "controls --refusal-message RM4 plain record differs from the observation probe record" \
          "probe: $probe_record" "controls: $record"
      fi
      ;;
    carrier)
      check_rm4_carrier_record "$record" "$rem"
      if [[ "$record" != "$probe_record" ]]; then
        then_failed "controls --refusal-message RM4 carrier record differs from the observation probe record" \
          "probe: $probe_record" "controls: $record"
      fi
      ;;
    nested)
      check_rm4_nested_record "$record" "$rem"
      if [[ "$record" != "$probe_record" ]]; then
        then_failed "controls --refusal-message RM4 nested record differs from the observation probe record" \
          "probe: $probe_record" "controls: $record"
      fi
      ;;
    drive)
      check_rm4_drive_record "$record"
      local probe_sig="" controls_sig=""
      rm4_drive_signature "$probe_record" probe_sig ||
        setup_error "the RM4 drive observation probe record could not be re-parsed"
      rm4_drive_signature "$record" controls_sig ||
        setup_error "the RM4 drive controls record could not be re-parsed"
      if [[ "$probe_sig" != "$controls_sig" ]]; then
        then_failed "controls --refusal-message RM4 drive record disagrees with the observation probe on kind or old/new relation" \
          "probe: $probe_sig" "controls: $controls_sig"
      fi
      ;;
  esac
}

rm4() {
  write_probe_source
  build_probe
  local -a failed_legs=()
  local leg status
  for leg in plain carrier nested drive; do
    status=0
    ( run_rm4_probe_leg "$leg" ) || status=$?
    if (( status == 2 )); then
      exit 2
    fi
    if (( status != 0 )); then
      failed_legs+=("$leg")
    fi
  done
  if (( ${#failed_legs[@]} > 0 )); then
    then_failed "observation probe legs failed their Then" "legs: ${failed_legs[*]}"
  fi
  failed_legs=()
  for leg in plain carrier nested drive; do
    status=0
    ( run_rm4_controls_leg "$leg" ) || status=$?
    if (( status == 2 )); then
      exit 2
    fi
    if (( status != 0 )); then
      failed_legs+=("$leg")
    fi
  done
  if (( ${#failed_legs[@]} > 0 )); then
    then_failed "controls cross-check legs failed their Then" "legs: ${failed_legs[*]}"
  fi
  printf 'refusal-message-contract: RM4 holds\n'
}

case "$scenario" in
  RM1) rm1 ;;
  RM2) rm2 ;;
  RM3) rm3 ;;
  RM4) rm4 ;;
  RM5) rm5 ;;
  RM6) rm6 ;;
esac

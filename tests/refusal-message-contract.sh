#!/usr/bin/env bash
# Refusal-message contract checks: see tests/refusal-message-contract.md.
#
# Build the public executable once in a clean checkout:
#   nix develop -c lake build controls
#
# Then run one scenario from the repository root:
#   nix develop -c bash tests/refusal-message-contract.sh RM1
#   nix develop -c bash tests/refusal-message-contract.sh RM2
#   nix develop -c bash tests/refusal-message-contract.sh RM5
#
# RM1 and RM5 compile and link a Lean observation probe carried by this fixture, using only public APIs,
# against the tree's built library and the `controls` link response. RM2 reads the public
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
  RM1 | RM2 | RM5) ;;
  *)
    printf 'setup error: usage: %s RM1|RM2|RM5\n' "$0" >&2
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

public def dispatch (args : List String) : IO UInt32 :=
  try
    match args with
    | "RM1" :: _ => runRM1
    | "RM5" :: _ => runRM5
    | _ =>
        IO.eprintln "the observation probe takes RM1 or RM5"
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
  for rel in Runtime/Basic Runtime/Io Runtime/Net Net/Tcp Net/Process Sched/Executor; do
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
  local status=0
  : > "$errfile"
  bounded "$WATCHDOG" "$tmp/refusal-probe" "$case_id" > "$outfile" 2> "$errfile" || status=$?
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
  EXPECTED_M1=() EXPECTED_M2=() EXPECTED_M3=()
EXPECTED_COUNT=0

load_expected_table() {
  local row inst new old m1 m2 m3 extra key count=0
  while IFS='|' read -r row inst new old m1 m2 m3 extra; do
    [[ -z "$row$inst$new$old$m1$m2$m3$extra" ]] && continue
    [[ -n "$row" && -n "$inst" && -n "$new" && -n "$old" && -n "$m1" && -n "$m2" && -n "$m3" && -z "$extra" ]] ||
      setup_error "the embedded expected table has a malformed row" "row=$row"
    key="$row|$inst"
    [[ -z "${EXPECTED_KEYS[$key]:-}" ]] || setup_error "the embedded expected table repeats $key"
    EXPECTED_KEYS["$key"]=1
    EXPECTED_INSTANCE["$key"]="$inst"
    EXPECTED_NEW["$key"]="$new"
    EXPECTED_OLD["$key"]="$old"
    EXPECTED_M1["$key"]="$m1"
    EXPECTED_M2["$key"]="$m2"
    EXPECTED_M3["$key"]="$m3"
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
TABLE
  EXPECTED_COUNT=$count
  (( EXPECTED_COUNT == 38 )) || setup_error "the embedded expected table has $EXPECTED_COUNT rows, not 38"
}

DETECT_REASON=""

detect_row_multiset() {
  local -A seen=()
  local rec row inst key count=0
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
    [[ "$unchanged" == "no" ]] ||
      then_failed "row $row $inst is marked unchanged=$unchanged, not unchanged=no"
    if ! detect_row_voice "$new" "${EXPECTED_NEW[$key]}" "$old" "${EXPECTED_OLD[$key]}" \
        "$unchanged" "no"; then
      then_failed "row $row $inst voice relation failed" \
        "expectedNew: ${EXPECTED_NEW[$key]}" "observedNew: $new" \
        "expectedOld: ${EXPECTED_OLD[$key]}" "observedOld: $old" \
        "observedUnchanged: $unchanged"
    fi
    if ! detect_clauses "$new" "${EXPECTED_M1[$key]}" "${EXPECTED_M2[$key]}" "${EXPECTED_M3[$key]}"; then
      then_failed "row $row $inst stable voice is missing a required clause" \
        "clauses: [${EXPECTED_M1[$key]}] [${EXPECTED_M2[$key]}] [${EXPECTED_M3[$key]}]" \
        "observedNew: $new"
    fi
    parsed=$((parsed + 1))
  done
  (( parsed == 38 )) || then_failed "table parsed $parsed rows, not 38"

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
  ((${#TABLE_RECORDS[@]} == 38)) ||
    setup_error "the parser self-test read ${#TABLE_RECORDS[@]} rows, not 38"
  local i
  for ((i = 0; i < 38; i++)); do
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

case "$scenario" in
  RM1) rm1 ;;
  RM2) rm2 ;;
  RM5) rm5 ;;
esac

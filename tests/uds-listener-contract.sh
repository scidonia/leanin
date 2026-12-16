#!/usr/bin/env bash
# Unix-domain listener and client contract: see tests/uds-listener-contract.md.
#
#   nix develop -c bash tests/uds-listener-contract.sh UDS1   # ... UDS8, UA1, UA2, UA2b, UA3, UB1, UB2, UB3
#
# The fixture builds the link objects it consumes — the `:o` facet of the Unix-domain module and of the pipe
# module, which building the modules themselves does not produce — together with the tcpClient target, compiles a
# temporary native driver from stdin against the built tree (with the AtomicUInt64 interpreter library loaded),
# and links it through the tcpClient link response file after removing that executable's own root object and
# appending the objects of the modules tcpClient does not import. The route probe runs before those object-facet
# builds, so a tree without the route reports its absence (status 3) rather than a missing object; the builds are
# the driver run's own setup, not product behaviour. No tracked executable and no Lake target is added.
#
# Every peer is a local Python AF_UNIX socket in the fixture's temporary directory. No assertion reads a live
# clock, and a watchdog only bounds a hang.
#
# The exit status classifies a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed (a field the outcome names is missing or reports the other value, a peer
#       fixture that could not complete the exchange, or the driver did not elaborate after the route probe
#       accepted the public route)
#   2   setup only (no scenario id or an unknown one, a target or the interpreter library that did not build, a
#       missing link input, a driver that did not link, a fixture setup failure reported by the driver, a run
#       that exited without a classified record, a premise the scenario cannot express, or a false affirmative
#       control)
#   3   the intended public route is absent at this revision (no LeanIn.Net.Unix module, or a module without the
#       route's names): the driver produced no record, so nothing was asserted
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'uds-listener-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-300}"
readonly RSP=".lake/build/bin/tcpClient.rsp"

setup_error() {
  printf 'uds-listener-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <what> <detail>...
  printf 'uds-listener-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <what> <detail>...
  printf 'uds-listener-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# driver_status <what> <rc> <stdout> <stderr file> — a zero driver exit is the only one whose record the
# scenario asserts. 124 and 137 are reported apart; 2 is the driver's own fixture setup failure; any other exit
# produced no classified record, so it never reached the scenario's assertion and is a setup failure.
driver_status() {
  local what="$1" rc="$2" out="$3" errfile="$4" err
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$what" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$what" "stdout: [$out]" "stderr: [$err]" ;;
  2)
    setup_error "$what reported a fixture setup failure (exit 2)" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
  *)
    setup_error "$what exited $rc without a classified record" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
  esac
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" "usage: nix develop -c bash tests/uds-listener-contract.sh <UDS1..UDS8|UA1|UA2|UA2b|UA3|UB1|UB2|UB3>"
scenario="$1"

tmp="$(mktemp -d)"
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

# only_record <output> <prefix> <what> — the one structured record on stdout. A subject that prints none, or
# more than one line, has an observable outcome, so this fails the scenario's own Then.
only_record() {
  local output="$1" prefix="$2" what="$3"
  local -a lines=()
  mapfile -t lines <<<"$output"
  [ "${#lines[@]}" -eq 1 ] && [[ "${lines[0]}" == "$prefix"* ]] ||
    then_failed "$what did not print exactly one $prefix record (output: [$output])"
  printf '%s' "${lines[0]}"
}

# FIELDS is the parsed key/value map of the current record.
declare -A FIELDS=()

# parse_record <record> <prefix> <what> — fill FIELDS from the record's `key=value` segments after its leading
# label. A segment without `=`, an empty or malformed key, and a repeated key are all rejected, so a required
# value can never be read from a duplicate or a neighbouring field.
parse_record() {
  local rec="$1" prefix="$2" what="$3" rest tok key
  FIELDS=()
  [[ "$rec" == "$prefix"* ]] ||
    then_failed "$what is not a $prefix record (record: [$rec])"
  rest="${rec#"$prefix"}"
  [ -n "$rest" ] || then_failed "$what carries no fields (record: [$rec])"
  while IFS= read -r tok; do
    case "$tok" in
    *=*) : ;;
    *) then_failed "$what has a field without key=value form: [$tok] (record: [$rec])" ;;
    esac
    key="${tok%%=*}"
    case "$key" in
    '' | *[!A-Za-z0-9_]*) then_failed "$what has a malformed field key: [$key] (record: [$rec])" ;;
    esac
    [ -z "${FIELDS[$key]+present}" ] || then_failed "$what repeats the $key field (record: [$rec])"
    FIELDS["$key"]="${tok#*=}"
  done < <(printf '%s\n' "$rest" | tr '|' '\n')
}

# require_field <key> <what> — print the record's single nonempty field value. A missing or empty required field
# is an observable subject outcome.
require_field() {
  local key="$1" what="$2"
  [ -n "${FIELDS[$key]+present}" ] || then_failed "$what has no $key field"
  [ -n "${FIELDS[$key]}" ] || then_failed "$what has an empty $key field"
  printf '%s' "${FIELDS[$key]}"
}

# bound_field <variable> <key> <what> — bind a required field's value to a shell variable.
bound_field() {
  local var="$1" key="$2" what="$3"
  printf -v "$var" '%s' "$(require_field "$key" "$what")"
}

# require_no_failure <what> — the driver's own unexpected-failure field must be absent; the per-operation fields
# are what localise a subject failure.
require_no_failure() {
  local what="$1"
  [ -z "${FIELDS[failure]+present}" ] ||
    then_failed "$what carries failure=[${FIELDS[failure]}]"
}

# assert_hex_len <hex> <len> <what> — the length field is the byte count of that same record's hex payload, so a
# count cannot be satisfied by a retyped number or by the other direction.
assert_hex_len() {
  local hex="$1" len="$2" what="$3" bytes
  case "$hex" in
  *[!0-9a-fA-F]*) then_failed "$what hex is not hexadecimal: [$hex]" ;;
  esac
  [ $(( ${#hex} % 2 )) -eq 0 ] || then_failed "$what hex has an odd digit count: [$hex]"
  bytes=$(( ${#hex} / 2 ))
  [ "$len" = "$bytes" ] ||
    then_failed "$what length [$len] is not the byte count $bytes of its own hex payload"
}

# --- build inputs, route probe, and the temporary driver -----------------------------------------

# probe_absent <log> — the probe's diagnostics are exactly the absent-module or absent-route names, so the
# intended public route does not exist at this revision. Any other diagnostic is a fixture or setup fault.
probe_absent() {
  local log="$1" count=0 line
  while IFS= read -r line; do
    case "$line" in
    *"error:"*)
      count=$((count + 1))
      case "$line" in
      *"of module LeanIn.Net.Unix does not exist"*) : ;;
      *"unknown module prefix 'LeanIn.Net.Unix'"*) : ;;
      *"unknown identifier"*"LeanIn.Net.Unix."*) : ;;
      *"invalid field"*"LeanIn.Net.Unix."*) : ;;
      *"unknown constant"*"LeanIn.Net.Unix."*) : ;;
      *) return 1 ;;
      esac
      ;;
    esac
  done <"$log"
  [ "$count" -ge 1 ]
}

# route_probe — compiles the probe that applies both public records at ByteArray and nothing else. A success
# means the route exists; the exact absence diagnostics mean it does not; anything else is setup.
route_probe() {
  local log="$tmp/probe-lean.log" rc
  cat >"$tmp/RouteProbe.lean" <<'LEAN'
import LeanIn.Net.Unix

open LeanIn

private def probeListener (path : ByteArray) : Task.EAsync IO.Error Unit := do
  let l ← LeanIn.Net.Unix.listener.bind path
  let _c ← LeanIn.Net.Unix.listener.accept l
  LeanIn.Net.Unix.listener.close l

private def probeConnector (path : ByteArray) : Task.EAsync IO.Error Unit := do
  let _c ← LeanIn.Net.Unix.connector.connect path
  pure ()
LEAN
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/RouteProbe.c" \
    <"$tmp/RouteProbe.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the route probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  if probe_absent "$log"; then
    printf 'uds-listener-contract: the intended public route is absent at this revision; no record was produced\n' >&2
    sed -n '1,24p' "$log" >&2
    exit 3
  fi
  setup_error "the route probe failed with diagnostics that are not the absent-route rejection" \
    "$(tail -n 30 "$log")"
}

# build_absent <log> — the module build failed only because LeanIn/Net/Unix.lean does not exist.
build_absent() {
  local log="$1" errors
  grep -q 'file: .*LeanIn/Net/Unix\.lean' "$log" || return 1
  grep -q 'no such file or directory (error code: 2)' "$log" || return 1
  errors="$(grep -E '^error:' "$log" || true)"
  [ "$(printf '%s\n' "$errors" | grep -c .)" -eq 2 ] || return 1
  printf '%s\n' "$errors" | grep -qx 'error: no such file or directory (error code: 2)' || return 1
  printf '%s\n' "$errors" | grep -qx 'error: build failed' || return 1
}

# unix_surface — builds the module and corroborates its absence with the probe when the source is missing. A
# build failure that is not the missing source, and a probe failure that is not the absent route, are setup.
unix_surface() {
  local log="$tmp/unix-build.log" rc
  bounded_build lake build LeanIn.Net.Unix >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the LeanIn.Net.Unix build" "$(tail -n 10 "$log")"
  if [ "$rc" -eq 0 ]; then
    route_probe
    return 0
  fi
  if build_absent "$log"; then
    printf 'uds-listener-contract: LeanIn/Net/Unix.lean is absent at this revision; the probe corroborates it\n' >&2
    sed -n '1,12p' "$log" >&2
  else
    setup_error "the LeanIn.Net.Unix target did not build for a reason other than a missing source" \
      "$(tail -n 20 "$log")"
  fi
  route_probe
}

driver_source() {
  cat >"$1" <<'LEAN'
import LeanIn
import LeanIn.Net.Pipe
import LeanIn.Net.Unix

open LeanIn

namespace UdsContract

/-! ## Record helpers -/

/-- A record field holds one `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

/-- Lower-case hexadecimal of every byte, with no separators. The record states the length separately. -/
private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def natText : Option Nat → String
  | some n => toString n
  | none => "-"

private def ctxText : Option UInt64 → String
  | some h => toString h
  | none => "-"

private def boolText (b : Bool) : String := if b then "1" else "0"

/-- One line per record, flushed, so a caller stopped at the fixture's bound still leaves what it reached. -/
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def threadTid : IO Nat := do return (← IO.getTID).toNat

private def addField (fields : IO.Ref (List String)) (field : String) : IO Unit :=
  fields.modify (fun fs => fs ++ [field])

/-- A one-shot completion latch, so the driver thread waits without a clock. -/
private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

/-! ## Local filesystem observations -/

private def fileExists (path : ByteArray) : IO Bool :=
  System.FilePath.pathExists (String.fromUTF8! path)

private def dirEntries (dir : String) : IO String := do
  let entries ← System.FilePath.readDir (dir : System.FilePath)
  let names := (entries.map (fun e => e.fileName)).qsort (fun a b => a < b)
  if names.isEmpty then return "-" else return String.intercalate "," names.toList

/-! ## Failure-localising attempts -/

/-- Run one subject operation, recording `key=ok` or `key=error` (with its kind) so the shell binds the field.
The operation's own failure is a value on the carrier's error channel, not an exception escaping the scenario. -/
private def attempt {α : Type} (fields : IO.Ref (List String)) (key : String)
    (act : LeanIn.Task.EAsync IO.Error α) : LeanIn.Task.EAsync IO.Error (Option α) :=
  try
    let v ← act
    liftIO (addField fields s!"{key}=ok")
    pure (some v)
  catch err =>
    liftIO (addField fields s!"{key}=error")
    liftIO (addField fields s!"{key}Kind={errorKind err}")
    pure none

/-- A spawned carrier program: an unexpected failure is recorded and the completion is signalled whatever
happened, so the driver thread can never wait on a program that already ended. -/
private def guarded (fields : IO.Ref (List String)) (done : Latch)
    (prog : LeanIn.Task.EAsync IO.Error Unit) : LeanIn.Task.EAsync IO.Error Unit := do
  try
    prog
  catch err =>
    liftIO (addField fields s!"failure={errorKind err}:{errorText err}")
  liftIO done.signal

/-- One attempted operation on a carrier loop the caller owns, with the driver's own `failure` field for an
error that escaped the computation. -/
private def runAttempt {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (fields : IO.Ref (List String)) (key : String)
    (act : LeanIn.Task.EAsync IO.Error α) : IO (Option α) := do
  try
    match ← LeanIn.Runtime.runOn lp e (attempt fields key act) with
    | .ok v => pure v
    | .error err => do
        addField fields s!"failure={errorKind err}:{errorText err}"
        pure none
  catch err => do
    addField fields s!"failure={errorKind err}:{errorText err}"
    pure none

/-- One whole program on a carrier loop the caller owns. -/
private def runProgram {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (fields : IO.Ref (List String))
    (prog : LeanIn.Task.EAsync IO.Error Unit) : IO Unit := do
  try
    match ← LeanIn.Runtime.runOn lp e prog with
    | .ok () => pure ()
    | .error err => addField fields s!"failure={errorKind err}:{errorText err}"
  catch err => addField fields s!"failure={errorKind err}:{errorText err}"

/-- Stop and join a carrier set. A join failure is recorded before any later observation is read. -/
private def stopJoin {cap : Nat} (fields : IO.Ref (List String))
    (c : LeanIn.Runtime.Carriers cap) : IO Unit := do
  try
    LeanIn.Runtime.Carriers.stop c
    LeanIn.Runtime.Carriers.join c
  catch err => addField fields s!"failure={errorKind err}:{errorText err}"

private def loopObservation (loops : List LeanIn.Runtime.CarrierLoopObservation) : String × String :=
  match loops with
  | o :: _ => (natText o.ownerTid, toString o.nativeHandle)
  | [] => ("-", "-")

private def finish (id : String) (fields : IO.Ref (List String)) : IO UInt32 := do
  let fs ← fields.get
  say s!"uds|{id}|{String.intercalate "|" fs}"
  return 0

/-! ## Connected-stream reads through `Pipe.connectedStream` -/

private partial def readAll (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (c : LeanIn.Runtime.Conn) (acc : ByteArray) : LeanIn.Task.EAsync IO.Error ByteArray := do
  match ← stream.read c 65536 with
  | none => return acc
  | some bs => readAll stream c (acc ++ bs)

private partial def readUntilNewline (stream : LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn)
    (c : LeanIn.Runtime.Conn) (acc : ByteArray) : LeanIn.Task.EAsync IO.Error ByteArray := do
  if acc.toList.any (fun b => b == (10 : UInt8)) then return acc
  match ← stream.read c 65536 with
  | none => return acc
  | some bs => readUntilNewline stream c (acc ++ bs)

/-! ## Pinned-body IO, for the accepted body's entry thread -/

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

/-! ## UDS1 — accepted connection carries a request and a reply -/

private def uds1RequestReply : ByteArray := "uds1-reply\n".toUTF8

private def uds1Program (path : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let stream := LeanIn.Net.Pipe.connectedStream
  match ← attempt fields "bind" (LeanIn.Net.Unix.listener.bind path) with
  | none => pure ()
  | some l =>
    match ← attempt fields "accept" (LeanIn.Net.Unix.listener.accept l) with
    | none => pure ()
    | some c =>
      let _ ←
        (try
          let request ← readUntilNewline stream c ByteArray.empty
          liftIO (addField fields s!"requestHex={hexBytes request}")
          liftIO (addField fields s!"requestLen={request.size}")
        catch err => liftIO (addField fields s!"readKind={errorKind err}"))
      let _ ←
        (try
          let n ← stream.write c uds1RequestReply
          liftIO (addField fields s!"write={n}")
          liftIO (addField fields s!"replyHex={hexBytes uds1RequestReply}")
          liftIO (addField fields s!"replyLen={uds1RequestReply.size}")
        catch err => liftIO (addField fields s!"writeKind={errorKind err}"))
      let _ ← attempt fields "close" (stream.close c)
      let _ ← attempt fields "listenerClose" (LeanIn.Net.Unix.listener.close l)
      pure ()

private def uds1 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => runProgram lp e fields (uds1Program path fields)
  finish "UDS1" fields

/-! ## UDS2 — accept and connect complete on their socket-owning loops -/

private def uds2Server (path : ByteArray) (bound : Latch) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let tid ← liftIO threadTid
  liftIO (addField fields s!"bindIssueTid={tid}")
  match ← attempt fields "bind" (LeanIn.Net.Unix.listener.bind path) with
  | none => liftIO (bound.signal)
  | some l =>
    liftIO (bound.signal)
    match ← attempt fields "accept" (LeanIn.Net.Unix.listener.accept l) with
    | none => pure ()
    | some c =>
      let resumeTid ← liftIO threadTid
      let ctx ← liftIO (LeanIn.Runtime.Conn.nativeContext? c)
      liftIO (addField fields s!"acceptResumeTid={resumeTid}")
      liftIO (addField fields s!"acceptedCtx={ctxText ctx}")
      let _ ← attempt fields "acceptedClose" (LeanIn.Runtime.Io.closeWait c)
      let _ ← attempt fields "listenerClose" (LeanIn.Net.Unix.listener.close l)
      pure ()

private def uds2Client (path : ByteArray) (bound : Latch) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  liftIO (bound.wait)
  let tid ← liftIO threadTid
  liftIO (addField fields s!"connectIssueTid={tid}")
  match ← attempt fields "connect" (LeanIn.Net.Unix.connector.connect path) with
  | none => pure ()
  | some c =>
    let resumeTid ← liftIO threadTid
    let ctx ← liftIO (LeanIn.Runtime.Conn.nativeContext? c)
    liftIO (addField fields s!"connectResumeTid={resumeTid}")
    liftIO (addField fields s!"clientConnCtx={ctxText ctx}")
    let _ ← attempt fields "clientClose" (LeanIn.Runtime.Io.closeWait c)
    pure ()

private def uds2 (path : ByteArray) : IO UInt32 := do
  let eS ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let eC ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let cS ← LeanIn.Runtime.startCarriers eS 1
  let cC ← LeanIn.Runtime.startCarriers eC 1
  let serverFields ← IO.mkRef ([] : List String)
  let clientFields ← IO.mkRef ([] : List String)
  let bound ← Latch.new
  let serverDone ← Latch.new
  let clientDone ← Latch.new
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane eS
    (guarded serverFields serverDone (uds2Server path bound serverFields))
  bound.wait
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane eC
    (guarded clientFields clientDone (uds2Client path bound clientFields))
  clientDone.wait
  serverDone.wait
  stopJoin serverFields cS
  stopJoin clientFields cC
  let so := loopObservation (← LeanIn.Runtime.Carriers.loopObservations cS)
  let co := loopObservation (← LeanIn.Runtime.Carriers.loopObservations cC)
  addField serverFields s!"serverOwnerTid={so.1}"
  addField serverFields s!"serverLoopCtx={so.2}"
  addField clientFields s!"clientOwnerTid={co.1}"
  addField clientFields s!"clientLoopCtx={co.2}"
  let sf ← serverFields.get
  let cf ← clientFields.get
  say s!"uds|UDS2|{String.intercalate "|" (sf ++ cf)}"
  return 0

/-! ## UDS3 — the accepted body starts on the accepting loop -/

private def uds3Body (entries : IO.Ref Nat) (entryTid : IO.Ref Nat)
    (acceptedLoop : IO.Ref (Option Nat)) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit :=
  fun pc => do
    ownerIO pc (entries.modify (· + 1))
    let tid ← ownerIO pc threadTid
    ownerIO pc (entryTid.set tid)
    let _ ← LeanIn.Runtime.PinnedConn.recv pc 65536
    let loop ← LeanIn.Runtime.PinnedConn.acceptedLoopId? pc
    ownerIO pc (acceptedLoop.set loop)

private def uds3Server {cap : Nat} (e : LeanIn.Runtime.Executor cap) (path : ByteArray)
    (bound : Latch) (fields : IO.Ref (List String)) : LeanIn.Task.EAsync IO.Error Unit := do
  let tid ← liftIO threadTid
  liftIO (addField fields s!"bindIssueTid={tid}")
  match ← attempt fields "bind" (LeanIn.Net.Unix.listener.bind path) with
  | none => liftIO (bound.signal)
  | some l =>
    liftIO (bound.signal)
    match ← attempt fields "accept" (LeanIn.Net.Unix.listener.accept l) with
    | none => pure ()
    | some c =>
      let acceptTid ← liftIO threadTid
      liftIO (addField fields s!"acceptResumeTid={acceptTid}")
      let entries ← liftIO (IO.mkRef 0)
      let entryTid ← liftIO (IO.mkRef 0)
      let acceptedLoop ← liftIO (IO.mkRef (none : Option Nat))
      let served ←
        try
          LeanIn.Runtime.Conn.servePinned e c (uds3Body entries entryTid acceptedLoop)
          liftIO (addField fields "serve=ok")
          pure true
        catch err => do
          liftIO (addField fields "serve=error")
          liftIO (addField fields s!"serveKind={errorKind err}")
          pure false
      let count ← liftIO entries.get
      let bodyTid ← liftIO entryTid.get
      let loop ← liftIO acceptedLoop.get
      liftIO (addField fields s!"bodyEntries={count}")
      liftIO (addField fields s!"bodyEntryTid={bodyTid}")
      liftIO (addField fields s!"bodyAcceptedLoop={natText loop}")
      if served then pure ()
      else do
        let _ ← attempt fields "serverClose" (LeanIn.Runtime.Io.closeWait c)
        pure ()
      let _ ← attempt fields "listenerClose" (LeanIn.Net.Unix.listener.close l)
      pure ()

private def uds3Request : ByteArray := "uds3-body\n".toUTF8

private def uds3Client (path : ByteArray) (bound : Latch) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  liftIO (bound.wait)
  let tid ← liftIO threadTid
  liftIO (addField fields s!"connectIssueTid={tid}")
  match ← attempt fields "connect" (LeanIn.Net.Unix.connector.connect path) with
  | none => pure ()
  | some c =>
    let resumeTid ← liftIO threadTid
    liftIO (addField fields s!"connectResumeTid={resumeTid}")
    let _ ←
      (try
        LeanIn.Runtime.Io.send c uds3Request
        liftIO (addField fields "send=ok")
      catch err => liftIO (addField fields s!"sendKind={errorKind err}"))
    let _ ← attempt fields "clientClose" (LeanIn.Runtime.Io.closeWait c)
    pure ()

private def uds3 (path : ByteArray) : IO UInt32 := do
  let eS ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let eC ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let cS ← LeanIn.Runtime.startCarriers eS 1
  let cC ← LeanIn.Runtime.startCarriers eC 1
  let serverFields ← IO.mkRef ([] : List String)
  let clientFields ← IO.mkRef ([] : List String)
  let bound ← Latch.new
  let serverDone ← Latch.new
  let clientDone ← Latch.new
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane eS
    (guarded serverFields serverDone (uds3Server eS path bound serverFields))
  bound.wait
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane eC
    (guarded clientFields clientDone (uds3Client path bound clientFields))
  clientDone.wait
  serverDone.wait
  stopJoin serverFields cS
  stopJoin clientFields cC
  let so := loopObservation (← LeanIn.Runtime.Carriers.loopObservations cS)
  let co := loopObservation (← LeanIn.Runtime.Carriers.loopObservations cC)
  addField serverFields s!"serverOwnerTid={so.1}"
  addField serverFields s!"serverLoopCtx={so.2}"
  addField clientFields s!"clientOwnerTid={co.1}"
  addField clientFields s!"clientLoopCtx={co.2}"
  let sf ← serverFields.get
  let cf ← clientFields.get
  say s!"uds|UDS3|{String.intercalate "|" (sf ++ cf)}"
  return 0

/-! ## UDS4 — a connector to a missing path reports an error -/

private def uds4 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  -- The affirmative control: a sibling marker the same detector must find present in this run, so the negative
  -- reading of the connector path below comes from a detector that was observed to fire rather than from one that
  -- never reports a present path. The marker is local fixture state, not part of the connector's input.
  let marker := String.fromUTF8! path ++ ".control"
  IO.FS.writeFile marker "uds4-control\n"
  addField fields s!"pathControlPresent={boolText (← fileExists marker.toUTF8)}"
  addField fields s!"pathAbsent={boolText (!(← fileExists path))}"
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "result" (LeanIn.Net.Unix.connector.connect path) with
    | some c =>
      let _ ← runAttempt lp e fields "resultClose" (LeanIn.Runtime.Io.closeWait c)
      pure ()
    | none => pure ()
  finish "UDS4" fields

/-! ## UDS5 — malformed endpoint inputs are rejected by both public records -/

private def uds5 (dir : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  let nulPath := (dir ++ "/nul").toUTF8 ++ ByteArray.mk #[0] ++ "tail".toUTF8
  -- `sun_path` is 108 bytes including its terminating NUL, so 108 is the first invalid path payload. Derive that
  -- length from the directory's own byte length so the fixture cannot disagree with the bound it exercises.
  let longPad := 108 - dir.toUTF8.size - 1
  let longPath := (dir ++ "/" ++ String.ofList (List.replicate longPad 'x')).toUTF8
  let validPath := (dir ++ "/valid").toUTF8
  LeanIn.Runtime.withCarrierLoop fun lp => do
    addField fields s!"entriesBefore={← dirEntries dir}"
    let _ ← runAttempt lp e fields "empty" (LeanIn.Net.Unix.listener.bind ByteArray.empty)
    let _ ← runAttempt lp e fields "nul" (LeanIn.Net.Unix.listener.bind nulPath)
    let _ ← runAttempt lp e fields "long" (LeanIn.Net.Unix.listener.bind longPath)
    addField fields s!"entriesAfterRejected={← dirEntries dir}"
    addField fields s!"longPathLen={longPath.size}"
    let _ ←
      match ← runAttempt lp e fields "connectEmpty" (LeanIn.Net.Unix.connector.connect ByteArray.empty) with
      | some c => runAttempt lp e fields "connectEmptyClose" (LeanIn.Runtime.Io.closeWait c)
      | none => pure none
    let _ ←
      match ← runAttempt lp e fields "connectNul" (LeanIn.Net.Unix.connector.connect nulPath) with
      | some c => runAttempt lp e fields "connectNulClose" (LeanIn.Runtime.Io.closeWait c)
      | none => pure none
    let _ ←
      match ← runAttempt lp e fields "connectLong" (LeanIn.Net.Unix.connector.connect longPath) with
      | some c => runAttempt lp e fields "connectLongClose" (LeanIn.Runtime.Io.closeWait c)
      | none => pure none
    match ← runAttempt lp e fields "valid" (LeanIn.Net.Unix.listener.bind validPath) with
    | some l =>
      addField fields s!"entriesWithValid={← dirEntries dir}"
      let _ ← runAttempt lp e fields "validClose" (LeanIn.Net.Unix.listener.close l)
      pure ()
    | none => pure ()
  finish "UDS5" fields

/-! ## UDS6 — a bind over an existing file fails without touching it -/

private def uds6 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "result" (LeanIn.Net.Unix.listener.bind path) with
    | some l =>
      let _ ← runAttempt lp e fields "resultClose" (LeanIn.Net.Unix.listener.close l)
      pure ()
    | none => pure ()
  finish "UDS6" fields

/-! ## UDS7 — a bound path is absent when the public close returns -/

private def uds7 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "bind" (LeanIn.Net.Unix.listener.bind path) with
    | none => pure ()
    | some l =>
      addField fields s!"presentBefore={boolText (← fileExists path)}"
      match ← runAttempt lp e fields "close" (LeanIn.Net.Unix.listener.close l) with
      | none => pure ()
      | some () =>
        addField fields s!"presentAfter={boolText (← fileExists path)}"
        pure ()
  finish "UDS7" fields

/-! ## UDS8 — the connector's connected stream carries bytes both ways -/

private def uds8Request : ByteArray := "uds8-request\n".toUTF8

private def uds8Program (path : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let stream := LeanIn.Net.Pipe.connectedStream
  match ← attempt fields "connect" (LeanIn.Net.Unix.connector.connect path) with
  | none => pure ()
  | some c =>
    let _ ←
      (try
        let n ← stream.write c uds8Request
        liftIO (addField fields s!"write={n}")
        liftIO (addField fields s!"sentHex={hexBytes uds8Request}")
        liftIO (addField fields s!"sentLen={uds8Request.size}")
      catch err => liftIO (addField fields s!"writeKind={errorKind err}"))
    let _ ←
      (try
        let received ← readAll stream c ByteArray.empty
        liftIO (addField fields s!"receivedHex={hexBytes received}")
        liftIO (addField fields s!"receivedLen={received.size}")
      catch err => liftIO (addField fields s!"readKind={errorKind err}"))
    let _ ← attempt fields "close" (stream.close c)
    pure ()

private def uds8 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => runProgram lp e fields (uds8Program path fields)
  finish "UDS8" fields

/-! ## UA1 — a bind whose path's directory is absent reports a typed error -/

private def ua1 (missingDir : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  -- The affirmative control: a sibling marker the same detector must find present in this run, so the absent
  -- directory reading below comes from a detector observed to fire rather than from one that never reports a
  -- present path. The marker is local fixture state in the existing parent directory, not part of the bind path.
  let dirText := String.fromUTF8! missingDir
  let marker := dirText ++ ".control"
  IO.FS.writeFile marker "ua1-control\n"
  addField fields s!"pathControlPresent={boolText (← fileExists marker.toUTF8)}"
  addField fields s!"dirAbsent={boolText (!(← fileExists missingDir))}"
  let bindPath := (dirText ++ "/listener.sock").toUTF8
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "result" (LeanIn.Net.Unix.listener.bind bindPath) with
    | some l =>
      let _ ← runAttempt lp e fields "resultClose" (LeanIn.Net.Unix.listener.close l)
      pure ()
    | none => pure ()
  finish "UA1" fields

/-! ## UA3 — a bind of an over-long path reports the typed cap refusal -/

private def ua3Program (longPath : ByteArray) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  try
    let l ← LeanIn.Net.Unix.listener.bind longPath
    liftIO (addField fields "result=ok")
    let _ ← LeanIn.Net.Unix.listener.close l
    pure ()
  catch err => do
    liftIO (addField fields "result=error")
    liftIO (addField fields s!"resultKind={errorKind err}")
    liftIO (addField fields s!"resultText={errorText err}")

private def ua3 (dir : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  -- `sun_path` is 108 bytes including its terminating NUL, so 108 is the first invalid path payload. Derive that
  -- length from the directory's own byte length so the fixture cannot disagree with the bound it exercises.
  let dirText := String.fromUTF8! dir
  let longPad := 108 - dir.size - 1
  let longPath := (dirText ++ "/" ++ String.ofList (List.replicate longPad 'x')).toUTF8
  addField fields s!"longPathLen={longPath.size}"
  LeanIn.Runtime.withCarrierLoop fun lp => runProgram lp e fields (ua3Program longPath fields)
  finish "UA3" fields

/-! ## UA2 — an accept after the listener's close reports a typed error -/

private def ua2 (path : ByteArray) (marker : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "bind" (LeanIn.Net.Unix.listener.bind path) with
    | none => pure ()
    | some l =>
      match ← runAttempt lp e fields "close" (LeanIn.Net.Unix.listener.close l) with
      | none => pure ()
      | some () =>
        IO.FS.writeFile marker "closed"
        match ← runAttempt lp e fields "accept" (LeanIn.Net.Unix.listener.accept l) with
        | some c =>
          let _ ← runAttempt lp e fields "acceptedClose" (LeanIn.Runtime.Io.closeWait c)
          pure ()
        | none => pure ()
  finish "UA2" fields

/-! ## UA2b — close resolves an accept already parked on the listener -/

private def ua2bAcceptor (path : ByteArray) (bound : Latch)
    (holder : IO.Ref (Option LeanIn.Net.Unix.Listener)) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  match ← attempt fields "bind" (LeanIn.Net.Unix.listener.bind path) with
  | none => liftIO bound.signal
  | some l =>
    liftIO (do
      holder.set (some l)
      bound.signal)
    let _ ←
      (try
        let c ← LeanIn.Net.Unix.listener.accept l
        liftIO (addField fields "accept=ok")
        let _ ← attempt fields "acceptedClose" (LeanIn.Runtime.Io.closeWait c)
        pure ()
      catch err => do
        liftIO (addField fields "accept=error")
        liftIO (addField fields s!"acceptKind={errorKind err}")
        liftIO (addField fields s!"acceptText={errorText err}"))
    pure ()

private def ua2bCloser (bound : Latch) (marker : String)
    (holder : IO.Ref (Option LeanIn.Net.Unix.Listener)) (fields : IO.Ref (List String)) :
    LeanIn.Task.EAsync IO.Error Unit := do
  liftIO bound.wait
  let held ← liftIO holder.get
  match held with
  | none => liftIO (addField fields "failure=closer: no listener was bound")
  | some l =>
    let _ ← attempt fields "close" (LeanIn.Net.Unix.listener.close l)
    liftIO (IO.FS.writeFile marker "closed")
    pure ()

private def ua2b (path : ByteArray) (marker : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let c ← LeanIn.Runtime.startCarriers e 1
  let fields ← IO.mkRef ([] : List String)
  let bound ← Latch.new
  let acceptorDone ← Latch.new
  let closerDone ← Latch.new
  let holder ← IO.mkRef (none : Option LeanIn.Net.Unix.Listener)
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e
    (guarded fields acceptorDone (ua2bAcceptor path bound holder fields))
  bound.wait
  let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e
    (guarded fields closerDone (ua2bCloser bound marker holder fields))
  closerDone.wait
  acceptorDone.wait
  stopJoin fields c
  finish "UA2b" fields

/-! ## UB1 — the applied close removes the bound path it created (same inode) -/

private def ub1 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "bind" (LeanIn.Net.Unix.listener.bind path) with
    | none => pure ()
    | some l =>
      addField fields s!"presentBefore={boolText (← fileExists path)}"
      match ← runAttempt lp e fields "close" (LeanIn.Net.Unix.listener.close l) with
      | none => pure ()
      | some () =>
        addField fields s!"presentAfter={boolText (← fileExists path)}"
        pure ()
  finish "UB1" fields

/-! ## UB2 — a replacement at the bound path survives the applied close -/

private def ub2Marker : ByteArray := "ub2-marker".toUTF8

private def ub2 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "bind" (LeanIn.Net.Unix.listener.bind path) with
    | none => pure ()
    | some l =>
      let _ ←
        (try
          IO.FS.removeFile (String.fromUTF8! path)
          IO.FS.writeBinFile (String.fromUTF8! path) ub2Marker
          addField fields "replace=ok"
        catch err => do
          addField fields "replace=error"
          addField fields s!"replaceKind={errorKind err}")
      match ← runAttempt lp e fields "close" (LeanIn.Net.Unix.listener.close l) with
      | none => pure ()
      | some () =>
        let present ← fileExists path
        addField fields s!"replacedPresent={boolText present}"
        let intact ←
          if present then
            try
              let back ← IO.FS.readBinFile (String.fromUTF8! path)
              pure (back == ub2Marker)
            catch _ => pure false
          else pure false
        addField fields s!"replacedIntact={boolText intact}"
        pure ()
  finish "UB2" fields

/-! ## UB3 — the same path binds again immediately after a clean close -/

private def ub3 (path : ByteArray) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let fields ← IO.mkRef ([] : List String)
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← runAttempt lp e fields "bind1" (LeanIn.Net.Unix.listener.bind path) with
    | none => pure ()
    | some l1 =>
      match ← runAttempt lp e fields "close1" (LeanIn.Net.Unix.listener.close l1) with
      | none => pure ()
      | some () =>
        addField fields s!"presentAfterClose1={boolText (← fileExists path)}"
        match ← runAttempt lp e fields "bind2" (LeanIn.Net.Unix.listener.bind path) with
        | none => pure ()
        | some l2 =>
          match ← runAttempt lp e fields "close2" (LeanIn.Net.Unix.listener.close l2) with
          | none => pure ()
          | some () =>
            addField fields s!"presentFinal={boolText (← fileExists path)}"
            pure ()
  finish "UB3" fields

end UdsContract

public def main (args : List String) : IO UInt32 :=
  let bytes (s : String) : ByteArray := s.toUTF8
  match args with
  | ["UDS1", path] => UdsContract.uds1 (bytes path)
  | ["UDS2", path] => UdsContract.uds2 (bytes path)
  | ["UDS3", path] => UdsContract.uds3 (bytes path)
  | ["UDS4", path] => UdsContract.uds4 (bytes path)
  | ["UDS5", dir] => UdsContract.uds5 dir
  | ["UDS6", path] => UdsContract.uds6 (bytes path)
  | ["UDS7", path] => UdsContract.uds7 (bytes path)
  | ["UDS8", path] => UdsContract.uds8 (bytes path)
  | ["UA1", path] => UdsContract.ua1 (bytes path)
  | ["UA2", path, marker] => UdsContract.ua2 (bytes path) marker
  | ["UA2b", path, marker] => UdsContract.ua2b (bytes path) marker
  | ["UA3", path] => UdsContract.ua3 (bytes path)
  | ["UB1", path] => UdsContract.ub1 (bytes path)
  | ["UB2", path] => UdsContract.ub2 (bytes path)
  | ["UB3", path] => UdsContract.ub3 (bytes path)
  | _ => do
      IO.eprintln "usage: udsContract <UDS1..UDS8|UA1|UA2|UA2b|UA3|UB1|UB2|UB3> <argument>"
      return 2
LEAN
}

# build_and_link — the existing targets the driver runs against, the interpreter library the compile step loads,
# the filtered link response, and the driver itself. Building and linking are setup, not observations.
build_and_link() {
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  local pipe_obj="$repo_root/.lake/build/ir/LeanIn/Net/Pipe.c.o.export"
  local obj found=0

  bounded_build lake build tcpClient LeanIn.Net.Pipe >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient and LeanIn.Net.Pipe targets did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"

  # Test-only import support: the interpreter runs imported module initialisers while it elaborates the caller,
  # and Task.Basic creates its atomic cell through a native extern. Load the built interpreter implementation of
  # AtomicUInt64 and the shim that provides its C symbol for the compile step; the linked driver uses the
  # ordinary target response below.
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"

  unix_surface

  # The link objects are their own Lake facets: building a module produces its olean and its C file but not its
  # object, so a tree with no prior object build has nothing for the link below. Build them here, after
  # `unix_surface`, because that function's missing-source route classification (exit 3) has to be reached before
  # an object build could turn the absence into a setup failure.
  bounded_build lake build LeanIn.Net.Unix:o LeanIn.Net.Pipe:o tcpClient >"$tmp/objects.log" 2>&1 ||
    setup_error "the LeanIn.Net.Unix and LeanIn.Net.Pipe link objects did not build" "$(tail -n 20 "$tmp/objects.log")"

  # The objects of the modules tcpClient does not import go before the response file's archives, so a symbol they
  # reference is still undefined when the linker reaches the archive that provides it.
  local -a link_extra=()
  for obj in "$repo_root"/.lake/build/ir/LeanIn/Net/Unix*.c.o.export; do
    [ -e "$obj" ] || continue
    found=1
    link_extra+=("$obj")
  done
  [ "$found" -eq 1 ] ||
    setup_error "the Unix-domain module built no link object" \
      "expected $repo_root/.lake/build/ir/LeanIn/Net/Unix.c.o.export"
  [ -f "$pipe_obj" ] || setup_error "missing link input: $pipe_obj" "run: nix develop -c lake build LeanIn.Net.Pipe:o"
  link_extra+=("$pipe_obj")

  driver_source "$tmp/UdsDriver.lean"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/UdsDriver.c" \
    <"$tmp/UdsDriver.lean" >"$tmp/driver-lean.log" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the driver compile" "$(tail -n 10 "$tmp/driver-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,24p' "$tmp/driver-lean.log" >&2
    then_failed "the driver did not elaborate against the public route the probe accepted; its accepted handle or its path endpoint does not match Pipe.connectedStream and the path bytes"
  fi
  [ -s "$tmp/UdsDriver.c" ] || setup_error "the driver produced no C output" "$tmp/UdsDriver.c is empty"

  bounded_build lake env leanc -o "$tmp/udsDriver" "$tmp/UdsDriver.c" "${link_extra[@]}" "@$tmp/link.rsp" \
    >"$tmp/driver-link.log" 2>&1 ||
    setup_error "the driver did not link" "$(tail -n 20 "$tmp/driver-link.log")"
  [ -x "$tmp/udsDriver" ] || setup_error "the driver was not produced" "expected $tmp/udsDriver to be executable"
}

readonly driver="$tmp/udsDriver"

# --- scenarios -----------------------------------------------------------------------------------

uds1() {
  local sock="$tmp/uds1.sock" out rc rec peer_out peer_rc i pid
  local bind accept close request_hex request_len reply_hex reply_len
  local peer_sent peer_sent_len peer_received peer_received_len
  bounded "$driver" UDS1 "$sock" >"$tmp/uds1.out" 2>"$tmp/uds1.err" &
  pid=$!
  for i in $(seq 1 300); do
    [ -S "$sock" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.02
  done
  peer_rc=1
  if [ -S "$sock" ]; then
    bounded python3 -u -c '
import socket, sys, time
path = sys.argv[1]
request = b"uds1-request\n"
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
last = None
for _ in range(400):
    try:
        s.connect(path)
        last = None
        break
    except OSError as e:
        last = e
        time.sleep(0.01)
if last is not None:
    raise last
s.sendall(request)
chunks = []
while True:
    b = s.recv(4096)
    if not b:
        break
    chunks.append(b)
s.close()
reply = b"".join(chunks)
print("udsPeer|UDS1|sentHex=%s|sentLen=%d|receivedHex=%s|receivedLen=%d"
      % (request.hex(), len(request), reply.hex(), len(reply)))
' "$sock" >"$tmp/uds1.peer" 2>"$tmp/uds1.peer.err"
    peer_rc=$?
  fi
  wait "$pid"
  rc=$?
  out="$(cat "$tmp/uds1.out")"
  driver_status "the UDS1 driver" "$rc" "$out" "$tmp/uds1.err"
  rec="$(only_record "$out" "uds|UDS1|" "the UDS1 driver")"
  parse_record "$rec" "uds|UDS1|" "the UDS1 driver record"
  require_no_failure "the UDS1 driver record"
  bound_field bind bind "the UDS1 driver record"
  bound_field accept accept "the UDS1 driver record"
  bound_field close close "the UDS1 driver record"
  [ "$bind" = ok ] || then_failed "UDS1: the listener bind reported [$bind], not ok (record: $rec)"
  [ "$accept" = ok ] || then_failed "UDS1: the listener accept reported [$accept], not ok (record: $rec)"
  [ "$close" = ok ] || then_failed "UDS1: the accepted connection's close reported [$close], not ok (record: $rec)"
  bound_field request_hex requestHex "the UDS1 driver record"
  bound_field request_len requestLen "the UDS1 driver record"
  assert_hex_len "$request_hex" "$request_len" "UDS1 request"
  [ -n "$request_hex" ] || then_failed "UDS1: the driver received no request bytes (record: $rec)"
  bound_field reply_hex replyHex "the UDS1 driver record"
  bound_field reply_len replyLen "the UDS1 driver record"
  assert_hex_len "$reply_hex" "$reply_len" "UDS1 reply"
  [ -n "$reply_hex" ] || then_failed "UDS1: the driver wrote no reply bytes (record: $rec)"
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UDS1: the peer fixture did not complete its side (exit $peer_rc): $(cat "$tmp/uds1.peer.err")"
  peer_out="$(cat "$tmp/uds1.peer")"
  peer_rec="$(only_record "$peer_out" "udsPeer|UDS1|" "the UDS1 peer")"
  parse_record "$peer_rec" "udsPeer|UDS1|" "the UDS1 peer record"
  bound_field peer_sent sentHex "the UDS1 peer record"
  bound_field peer_sent_len sentLen "the UDS1 peer record"
  bound_field peer_received receivedHex "the UDS1 peer record"
  bound_field peer_received_len receivedLen "the UDS1 peer record"
  assert_hex_len "$peer_sent" "$peer_sent_len" "UDS1 peer request"
  assert_hex_len "$peer_received" "$peer_received_len" "UDS1 peer reply"
  [ "$request_hex" = "$peer_sent" ] ||
    then_failed "UDS1: the driver received request bytes [$request_hex], not the peer's [$peer_sent]"
  [ "$peer_received" = "$reply_hex" ] ||
    then_failed "UDS1: the peer received reply bytes [$peer_received], not the driver's [$reply_hex]"
  note "UDS1|ok|$rec|$peer_rec"
}

uds2() {
  local sock="$tmp/uds2.sock" out rc rec
  local server_owner client_owner server_ctx client_ctx bind_issue connect_issue
  local connect accept connect_resume accept_resume accepted_ctx
  out="$(bounded "$driver" UDS2 "$sock" 2>"$tmp/uds2.err")"
  rc=$?
  driver_status "the UDS2 driver" "$rc" "$out" "$tmp/uds2.err"
  rec="$(only_record "$out" "uds|UDS2|" "the UDS2 driver")"
  parse_record "$rec" "uds|UDS2|" "the UDS2 driver record"
  require_no_failure "the UDS2 driver record"
  bound_field server_owner serverOwnerTid "the UDS2 driver record"
  bound_field client_owner clientOwnerTid "the UDS2 driver record"
  bound_field server_ctx serverLoopCtx "the UDS2 driver record"
  bound_field client_ctx clientLoopCtx "the UDS2 driver record"
  bound_field bind_issue bindIssueTid "the UDS2 driver record"
  bound_field connect_issue connectIssueTid "the UDS2 driver record"
  [ "$server_owner" != "$client_owner" ] ||
    setup_error "the UDS2 fixture did not select two distinct carrier loops" "owner tid: $server_owner"
  [ "$server_ctx" != "$client_ctx" ] ||
    setup_error "the UDS2 fixture did not select two distinct loop contexts" "context: $server_ctx"
  [ "$bind_issue" = "$server_owner" ] ||
    setup_error "the UDS2 bind step did not run on the server carrier loop" \
      "bindIssueTid=$bind_issue serverOwnerTid=$server_owner"
  [ "$connect_issue" = "$client_owner" ] ||
    setup_error "the UDS2 connect step did not run on the client carrier loop" \
      "connectIssueTid=$connect_issue clientOwnerTid=$client_owner"
  bound_field connect connect "the UDS2 driver record"
  bound_field accept accept "the UDS2 driver record"
  [ "$connect" = ok ] || then_failed "UDS2: the connector reported [$connect], not ok (record: $rec)"
  [ "$accept" = ok ] || then_failed "UDS2: the listener accept reported [$accept], not ok (record: $rec)"
  bound_field connect_resume connectResumeTid "the UDS2 driver record"
  bound_field accept_resume acceptResumeTid "the UDS2 driver record"
  bound_field accepted_ctx acceptedCtx "the UDS2 driver record"
  [ "$connect_resume" = "$client_owner" ] ||
    then_failed "UDS2: the connect completion resumed on tid [$connect_resume], not the client owner loop [$client_owner]"
  [ "$accept_resume" = "$server_owner" ] ||
    then_failed "UDS2: the accept completion resumed on tid [$accept_resume], not the server owner loop [$server_owner]"
  [ "$accepted_ctx" = "$server_ctx" ] ||
    then_failed "UDS2: the accepted connection lives in context [$accepted_ctx], not the listener loop's [$server_ctx]"
  [ "$accept_resume" != "$client_owner" ] ||
    then_failed "UDS2: the swapped-owner control was not rejected: the accept resumed on the client owner loop"
  [ "$connect_resume" != "$server_owner" ] ||
    then_failed "UDS2: the swapped-owner control was not rejected: the connect resumed on the server owner loop"
  [ "$accepted_ctx" != "$client_ctx" ] ||
    then_failed "UDS2: the swapped-context control was not rejected: the accepted connection reports the client loop's context"
  note "UDS2|ok|$rec"
}

uds3() {
  local sock="$tmp/uds3.sock" out rc rec
  local server_owner client_owner server_ctx client_ctx bind_issue connect_issue
  local accept_resume serve entries body_tid
  out="$(bounded "$driver" UDS3 "$sock" 2>"$tmp/uds3.err")"
  rc=$?
  driver_status "the UDS3 driver" "$rc" "$out" "$tmp/uds3.err"
  rec="$(only_record "$out" "uds|UDS3|" "the UDS3 driver")"
  parse_record "$rec" "uds|UDS3|" "the UDS3 driver record"
  require_no_failure "the UDS3 driver record"
  bound_field server_owner serverOwnerTid "the UDS3 driver record"
  bound_field client_owner clientOwnerTid "the UDS3 driver record"
  bound_field server_ctx serverLoopCtx "the UDS3 driver record"
  bound_field client_ctx clientLoopCtx "the UDS3 driver record"
  bound_field bind_issue bindIssueTid "the UDS3 driver record"
  bound_field connect_issue connectIssueTid "the UDS3 driver record"
  [ "$server_owner" != "$client_owner" ] ||
    setup_error "the UDS3 fixture did not select two distinct carrier loops" "owner tid: $server_owner"
  [ "$server_ctx" != "$client_ctx" ] ||
    setup_error "the UDS3 fixture did not select two distinct loop contexts" "context: $server_ctx"
  [ "$bind_issue" = "$server_owner" ] ||
    setup_error "the UDS3 bind step did not run on the server carrier loop" \
      "bindIssueTid=$bind_issue serverOwnerTid=$server_owner"
  [ "$connect_issue" = "$client_owner" ] ||
    setup_error "the UDS3 connect step did not run on the client carrier loop" \
      "connectIssueTid=$connect_issue clientOwnerTid=$client_owner"
  bound_field serve serve "the UDS3 driver record"
  [ "$serve" = ok ] || then_failed "UDS3: Conn.servePinned reported [$serve], not ok (record: $rec)"
  bound_field entries bodyEntries "the UDS3 driver record"
  [ "$entries" = 1 ] || then_failed "UDS3: the body entered [$entries] times, not once (record: $rec)"
  bound_field body_tid bodyEntryTid "the UDS3 driver record"
  bound_field accept_resume acceptResumeTid "the UDS3 driver record"
  [ "$accept_resume" = "$server_owner" ] ||
    then_failed "UDS3: the accept completion resumed on tid [$accept_resume], not the server owner loop [$server_owner]"
  [ "$body_tid" = "$accept_resume" ] ||
    then_failed "UDS3: the body entered on tid [$body_tid], not the accepting loop [$accept_resume]"
  [ "$body_tid" != "$client_owner" ] ||
    then_failed "UDS3: the swapped-owner control was not rejected: the body entered on the client owner loop"
  note "UDS3|ok|$rec"
}

uds4() {
  local path="$tmp/uds4.sock" out rc rec control absent result kind
  [ -e "$path" ] && setup_error "the UDS4 fixture path $path already exists"
  out="$(bounded "$driver" UDS4 "$path" 2>"$tmp/uds4.err")"
  rc=$?
  driver_status "the UDS4 driver" "$rc" "$out" "$tmp/uds4.err"
  rec="$(only_record "$out" "uds|UDS4|" "the UDS4 driver")"
  parse_record "$rec" "uds|UDS4|" "the UDS4 driver record"
  require_no_failure "the UDS4 driver record"
  # The affirmative control is read first: the same detector must have found the sibling marker present before
  # the target's absence is read. A control that did not fire is a premise of the scenario, so it is setup rather
  # than the scenario's own Then; only a control shown to fire makes the negative reading evidence.
  [ -n "${FIELDS[pathControlPresent]+present}" ] ||
    setup_error "the UDS4 driver record has no pathControlPresent field" "record: $rec"
  control="${FIELDS[pathControlPresent]}"
  [ "$control" = 1 ] ||
    setup_error "the UDS4 affirmative control did not find the sibling marker file present" \
      "pathControlPresent=[$control] record: $rec"
  bound_field absent pathAbsent "the UDS4 driver record"
  [ "$absent" = 1 ] ||
    setup_error "the UDS4 fixture path was not absent at the call" "pathAbsent=$absent"
  bound_field result result "the UDS4 driver record"
  [ "$result" = error ] ||
    then_failed "UDS4: connecting to a missing path reported [$result], not an error (record: $rec)"
  bound_field kind resultKind "the UDS4 driver record"
  [ "$kind" = userError ] ||
    then_failed "UDS4: connecting to a missing path reported error kind [$kind], not userError (record: $rec)"
  note "UDS4|ok|$rec"
}

uds5() {
  local dir="$tmp/uds5" out rc rec key value before after_rejected valid with_valid long_len
  mkdir -p "$dir"
  [ -z "$(ls -A "$dir")" ] || setup_error "the UDS5 fixture directory $dir is not empty"
  out="$(bounded "$driver" UDS5 "$dir" 2>"$tmp/uds5.err")"
  rc=$?
  driver_status "the UDS5 driver" "$rc" "$out" "$tmp/uds5.err"
  rec="$(only_record "$out" "uds|UDS5|" "the UDS5 driver")"
  parse_record "$rec" "uds|UDS5|" "the UDS5 driver record"
  require_no_failure "the UDS5 driver record"
  bound_field long_len longPathLen "the UDS5 driver record"
  [ "$long_len" = 108 ] ||
    setup_error "the UDS5 fixture did not supply the first invalid path length" "longPathLen=$long_len"
  for key in empty nul long; do
    bound_field value "$key" "the UDS5 driver record"
    [ "$value" = error ] ||
      then_failed "UDS5: the $key path bind reported [$value], not an error (record: $rec)"
  done
  for key in connectEmpty connectNul connectLong; do
    bound_field value "$key" "the UDS5 driver record"
    [ "$value" = error ] ||
      then_failed "UDS5: the $key path connect reported [$value], not an error (record: $rec)"
  done
  bound_field before entriesBefore "the UDS5 driver record"
  bound_field after_rejected entriesAfterRejected "the UDS5 driver record"
  [ "$before" = "-" ] ||
    setup_error "the UDS5 fixture directory was not empty at the first observation" "entriesBefore=$before"
  [ "$after_rejected" = "-" ] ||
    then_failed "UDS5: the rejected binds left directory entries [$after_rejected] (record: $rec)"
  # The affirmative control: the same directory detector must show the one valid bind's entry.
  bound_field valid valid "the UDS5 driver record"
  bound_field with_valid entriesWithValid "the UDS5 driver record"
  [ "$valid" = ok ] && [ "$with_valid" = valid ] ||
    setup_error "the UDS5 affirmative control did not show a valid bind in its directory" \
      "valid=[$valid] entriesWithValid=[$with_valid]"
  note "UDS5|ok|$rec"
}

uds6() {
  local marker="$tmp/uds6.path" out rc rec before after result
  printf 'uds6-marker\n' >"$marker"
  before="$(sha256sum "$marker" | cut -d' ' -f1)"
  out="$(bounded "$driver" UDS6 "$marker" 2>"$tmp/uds6.err")"
  rc=$?
  driver_status "the UDS6 driver" "$rc" "$out" "$tmp/uds6.err"
  rec="$(only_record "$out" "uds|UDS6|" "the UDS6 driver")"
  parse_record "$rec" "uds|UDS6|" "the UDS6 driver record"
  require_no_failure "the UDS6 driver record"
  bound_field result result "the UDS6 driver record"
  [ "$result" = error ] ||
    then_failed "UDS6: a bind over an existing file reported [$result], not an error (record: $rec)"
  [ -f "$marker" ] || then_failed "UDS6: the existing file no longer exists after the bind"
  after="$(sha256sum "$marker" | cut -d' ' -f1)"
  [ "$before" = "$after" ] ||
    then_failed "UDS6: the existing file's bytes changed: before=$before after=$after"
  [ "$(cat "$marker")" = "uds6-marker" ] ||
    then_failed "UDS6: the existing file's contents no longer read back as written"
  note "UDS6|ok|$rec"
}

uds7() {
  local sock="$tmp/uds7.sock" out rc rec bind close before after
  [ -e "$sock" ] && setup_error "the UDS7 fixture path $sock already exists"
  out="$(bounded "$driver" UDS7 "$sock" 2>"$tmp/uds7.err")"
  rc=$?
  driver_status "the UDS7 driver" "$rc" "$out" "$tmp/uds7.err"
  rec="$(only_record "$out" "uds|UDS7|" "the UDS7 driver")"
  parse_record "$rec" "uds|UDS7|" "the UDS7 driver record"
  require_no_failure "the UDS7 driver record"
  bound_field bind bind "the UDS7 driver record"
  bound_field close close "the UDS7 driver record"
  [ "$bind" = ok ] || then_failed "UDS7: the listener bind reported [$bind], not ok (record: $rec)"
  [ "$close" = ok ] || then_failed "UDS7: the listener close reported [$close], not ok (record: $rec)"
  bound_field before presentBefore "the UDS7 driver record"
  bound_field after presentAfter "the UDS7 driver record"
  [ "$before" = 1 ] ||
    then_failed "UDS7: the detector did not find the path the bind reported as bound (record: $rec)"
  [ "$after" = 0 ] ||
    then_failed "UDS7: the bound path was still present when the close returned (record: $rec)"
  [ ! -e "$sock" ] || then_failed "UDS7: the bound path still exists after the driver returned"
  note "UDS7|ok|$rec"
}

uds8() {
  local sock="$tmp/uds8.sock" ready="$tmp/uds8.ready" out rc rec i peer_out peer_rc
  local connect close sent_hex sent_len received_hex received_len
  local peer_received peer_received_len peer_sent peer_sent_len
  bounded python3 -u -c '
import socket, sys
path, ready = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
open(ready, "w").close()
c, _ = s.accept()
data = b""
while not data.endswith(b"\n"):
    b = c.recv(4096)
    if not b:
        break
    data += b
c.sendall(data)
c.close()
s.close()
print("udsPeer|UDS8|receivedHex=%s|receivedLen=%d|sentHex=%s|sentLen=%d"
      % (data.hex(), len(data), data.hex(), len(data)))
' "$sock" "$ready" >"$tmp/uds8.peer" 2>"$tmp/uds8.peer.err" &
  peer_pid=$!
  for i in $(seq 1 300); do
    [ -f "$ready" ] && break
    kill -0 "$peer_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -f "$ready" ] ||
    setup_error "the UDS8 echo peer did not start listening" "$(cat "$tmp/uds8.peer.err")"
  out="$(bounded "$driver" UDS8 "$sock" 2>"$tmp/uds8.err")"
  rc=$?
  wait "$peer_pid"
  peer_rc=$?
  peer_pid=""
  driver_status "the UDS8 driver" "$rc" "$out" "$tmp/uds8.err"
  rec="$(only_record "$out" "uds|UDS8|" "the UDS8 driver")"
  parse_record "$rec" "uds|UDS8|" "the UDS8 driver record"
  require_no_failure "the UDS8 driver record"
  bound_field connect connect "the UDS8 driver record"
  bound_field close close "the UDS8 driver record"
  [ "$connect" = ok ] || then_failed "UDS8: the connector reported [$connect], not ok (record: $rec)"
  [ "$close" = ok ] || then_failed "UDS8: the connected stream's close reported [$close], not ok (record: $rec)"
  bound_field sent_hex sentHex "the UDS8 driver record"
  bound_field sent_len sentLen "the UDS8 driver record"
  bound_field received_hex receivedHex "the UDS8 driver record"
  bound_field received_len receivedLen "the UDS8 driver record"
  assert_hex_len "$sent_hex" "$sent_len" "UDS8 sent payload"
  assert_hex_len "$received_hex" "$received_len" "UDS8 received payload"
  [ -n "$sent_hex" ] || then_failed "UDS8: the driver sent no bytes (record: $rec)"
  [ -n "$received_hex" ] || then_failed "UDS8: the driver received no bytes (record: $rec)"
  [ "$peer_rc" -eq 0 ] ||
    then_failed "UDS8: the echo peer did not complete its side (exit $peer_rc): $(cat "$tmp/uds8.peer.err")"
  peer_out="$(cat "$tmp/uds8.peer")"
  peer_rec="$(only_record "$peer_out" "udsPeer|UDS8|" "the UDS8 peer")"
  parse_record "$peer_rec" "udsPeer|UDS8|" "the UDS8 peer record"
  bound_field peer_received receivedHex "the UDS8 peer record"
  bound_field peer_received_len receivedLen "the UDS8 peer record"
  bound_field peer_sent sentHex "the UDS8 peer record"
  bound_field peer_sent_len sentLen "the UDS8 peer record"
  assert_hex_len "$peer_received" "$peer_received_len" "UDS8 peer received"
  assert_hex_len "$peer_sent" "$peer_sent_len" "UDS8 peer sent"
  [ "$peer_received" = "$sent_hex" ] ||
    then_failed "UDS8: the peer received [$peer_received], not the driver's [$sent_hex]"
  [ "$received_hex" = "$peer_sent" ] ||
    then_failed "UDS8: the driver received [$received_hex], not the peer's [$peer_sent]"
  note "UDS8|ok|$rec|$peer_out"
}

ua1() {
  local dir="$tmp/ua1-missing" out rc rec control absent result kind
  [ -e "$dir" ] && setup_error "the UA1 fixture directory $dir already exists"
  out="$(bounded "$driver" UA1 "$dir" 2>"$tmp/ua1.err")"
  rc=$?
  driver_status "the UA1 driver" "$rc" "$out" "$tmp/ua1.err"
  rec="$(only_record "$out" "uds|UA1|" "the UA1 driver")"
  parse_record "$rec" "uds|UA1|" "the UA1 driver record"
  require_no_failure "the UA1 driver record"
  # The affirmative control is read first: the same detector must have found the sibling marker present before
  # the missing directory's absence is read. A control that did not fire is a premise of the scenario, so it is
  # setup rather than the scenario's own Then; only a control shown to fire makes the negative reading evidence.
  [ -n "${FIELDS[pathControlPresent]+present}" ] ||
    setup_error "the UA1 driver record has no pathControlPresent field" "record: $rec"
  control="${FIELDS[pathControlPresent]}"
  [ "$control" = 1 ] ||
    setup_error "the UA1 affirmative control did not find the sibling marker path present" \
      "pathControlPresent=[$control] record: $rec"
  bound_field absent dirAbsent "the UA1 driver record"
  [ "$absent" = 1 ] ||
    setup_error "the UA1 bind path's directory was not absent at the call" "dirAbsent=$absent"
  bound_field result result "the UA1 driver record"
  [ "$result" = error ] ||
    then_failed "UA1: binding in an absent directory reported [$result], not an error (record: $rec)"
  bound_field kind resultKind "the UA1 driver record"
  [ "$kind" = userError ] ||
    then_failed "UA1: binding in an absent directory reported error kind [$kind], not userError (record: $rec)"
  note "UA1|ok|$rec"
}

ua3() {
  local dir="$tmp/ua3" out rc rec long_len result kind text expected_text
  mkdir -p "$dir"
  [ -z "$(ls -A "$dir")" ] || setup_error "the UA3 fixture directory $dir is not empty"
  out="$(bounded "$driver" UA3 "$dir" 2>"$tmp/ua3.err")"
  rc=$?
  driver_status "the UA3 driver" "$rc" "$out" "$tmp/ua3.err"
  rec="$(only_record "$out" "uds|UA3|" "the UA3 driver")"
  parse_record "$rec" "uds|UA3|" "the UA3 driver record"
  require_no_failure "the UA3 driver record"
  bound_field long_len longPathLen "the UA3 driver record"
  [ "$long_len" = 108 ] ||
    setup_error "the UA3 fixture did not supply the first invalid path length" "longPathLen=$long_len"
  bound_field result result "the UA3 driver record"
  [ "$result" = error ] ||
    then_failed "UA3: the over-long path bind reported [$result], not an error (record: $rec)"
  bound_field kind resultKind "the UA3 driver record"
  [ "$kind" = userError ] ||
    then_failed "UA3: the over-long path bind reported error kind [$kind], not userError (record: $rec)"
  bound_field text resultText "the UA3 driver record"
  # The cap sentence is the documented refusal voice for the bound; the `Io.startPipeListener:` prefix is an
  # internal layer label the scenario does not pin. The sentence is bound to the derived length.
  expected_text="a Unix-domain path is limited to 107 bytes and this one is $long_len bytes"
  case "$text" in
  *"$expected_text") ;;
  *) then_failed "UA3: the over-long path bind reported [$text], not the documented cap refusal [$expected_text] (record: $rec)" ;;
  esac
  note "UA3|ok|$rec"
}

ua2() {
  local sock="$tmp/ua2.sock" out rc rec bind close accept kind
  local marker="$sock.closed"
  [ -e "$sock" ] && setup_error "the UA2 fixture path $sock already exists"
  [ -e "$marker" ] && setup_error "the UA2 close marker $marker already exists"
  out="$(bounded "$driver" UA2 "$sock" "$marker" 2>"$tmp/ua2.err")"
  rc=$?
  if [ "$rc" -eq 124 ] && [ -e "$marker" ]; then
    then_failed "UA2: the listener close returned but the accept issued after it never resolved within the watchdog"
  fi
  driver_status "the UA2 driver" "$rc" "$out" "$tmp/ua2.err"
  rec="$(only_record "$out" "uds|UA2|" "the UA2 driver")"
  parse_record "$rec" "uds|UA2|" "the UA2 driver record"
  require_no_failure "the UA2 driver record"
  bound_field bind bind "the UA2 driver record"
  bound_field close close "the UA2 driver record"
  [ "$bind" = ok ] || then_failed "UA2: the listener bind reported [$bind], not ok (record: $rec)"
  [ "$close" = ok ] || then_failed "UA2: the listener close reported [$close], not ok (record: $rec)"
  bound_field accept accept "the UA2 driver record"
  [ "$accept" = error ] ||
    then_failed "UA2: accept after the listener's close reported [$accept], not an error (record: $rec)"
  bound_field kind acceptKind "the UA2 driver record"
  [ "$kind" = userError ] ||
    then_failed "UA2: accept after the listener's close reported error kind [$kind], not userError (record: $rec)"
  note "UA2|ok|$rec"
}

ua2b() {
  local sock="$tmp/ua2b.sock" out rc rec bind close accept kind accept_text
  local marker="$sock.closed"
  [ -e "$sock" ] && setup_error "the UA2b fixture path $sock already exists"
  [ -e "$marker" ] && setup_error "the UA2b close marker $marker already exists"
  out="$(bounded "$driver" UA2b "$sock" "$marker" 2>"$tmp/ua2b.err")"
  rc=$?
  if [ "$rc" -eq 124 ] && [ -e "$marker" ]; then
    then_failed "UA2b: the listener close returned (its marker exists) but the accept parked on the listener never resolved within the watchdog"
  fi
  driver_status "the UA2b driver" "$rc" "$out" "$tmp/ua2b.err"
  rec="$(only_record "$out" "uds|UA2b|" "the UA2b driver")"
  parse_record "$rec" "uds|UA2b|" "the UA2b driver record"
  require_no_failure "the UA2b driver record"
  bound_field bind bind "the UA2b driver record"
  bound_field close close "the UA2b driver record"
  bound_field accept accept "the UA2b driver record"
  bound_field kind acceptKind "the UA2b driver record"
  bound_field accept_text acceptText "the UA2b driver record"
  [ "$bind" = ok ] || then_failed "UA2b: the listener bind reported [$bind], not ok (record: $rec)"
  [ "$close" = ok ] || then_failed "UA2b: the listener close reported [$close], not ok (record: $rec)"
  [ "$accept" = error ] ||
    then_failed "UA2b: the accept parked on the listener reported [$accept], not an error (record: $rec)"
  [ "$kind" = userError ] ||
    then_failed "UA2b: the accept parked on the listener reported error kind [$kind], not userError (record: $rec)"
  [ "$accept_text" = "Io: the listener's accept loop was stopped" ] ||
    then_failed "UA2b: the accept parked on the listener reported text [$accept_text], not the abort path's refusal (record: $rec)"
  note "UA2b|ok|$rec"
}

ub1() {
  local sock="$tmp/ub1.sock" out rc rec bind close before after
  [ -e "$sock" ] && setup_error "the UB1 fixture path $sock already exists"
  out="$(bounded "$driver" UB1 "$sock" 2>"$tmp/ub1.err")"
  rc=$?
  driver_status "the UB1 driver" "$rc" "$out" "$tmp/ub1.err"
  rec="$(only_record "$out" "uds|UB1|" "the UB1 driver")"
  parse_record "$rec" "uds|UB1|" "the UB1 driver record"
  require_no_failure "the UB1 driver record"
  bound_field bind bind "the UB1 driver record"
  bound_field close close "the UB1 driver record"
  [ "$bind" = ok ] || then_failed "UB1: the listener bind reported [$bind], not ok (record: $rec)"
  [ "$close" = ok ] || then_failed "UB1: the listener close reported [$close], not ok (record: $rec)"
  bound_field before presentBefore "the UB1 driver record"
  bound_field after presentAfter "the UB1 driver record"
  [ "$before" = 1 ] ||
    then_failed "UB1: the detector did not find the path the bind reported as bound (record: $rec)"
  [ "$after" = 0 ] ||
    then_failed "UB1: the bound path was still present when the close returned (record: $rec)"
  [ ! -e "$sock" ] || then_failed "UB1: the bound path still exists after the driver returned"
  note "UB1|ok|$rec"
}

ub2() {
  local sock="$tmp/ub2.sock" out rc rec bind replace close present intact
  [ -e "$sock" ] && setup_error "the UB2 fixture path $sock already exists"
  out="$(bounded "$driver" UB2 "$sock" 2>"$tmp/ub2.err")"
  rc=$?
  driver_status "the UB2 driver" "$rc" "$out" "$tmp/ub2.err"
  rec="$(only_record "$out" "uds|UB2|" "the UB2 driver")"
  parse_record "$rec" "uds|UB2|" "the UB2 driver record"
  require_no_failure "the UB2 driver record"
  bound_field bind bind "the UB2 driver record"
  bound_field replace replace "the UB2 driver record"
  bound_field close close "the UB2 driver record"
  [ "$bind" = ok ] || then_failed "UB2: the listener bind reported [$bind], not ok (record: $rec)"
  [ "$replace" = ok ] ||
    then_failed "UB2: writing the replacement file at the bound path reported [$replace], not ok (record: $rec)"
  [ "$close" = ok ] || then_failed "UB2: the listener close reported [$close], not ok (record: $rec)"
  bound_field present replacedPresent "the UB2 driver record"
  bound_field intact replacedIntact "the UB2 driver record"
  [ "$present" = 1 ] ||
    then_failed "UB2: the replacement file did not survive the applied close (record: $rec)"
  [ "$intact" = 1 ] ||
    then_failed "UB2: the replacement file's bytes do not read back as the marker the driver wrote (record: $rec)"
  [ -f "$sock" ] ||
    then_failed "UB2: the replacement file is not present at the bound path after the driver returned"
  [ "$(cat "$sock")" = "ub2-marker" ] ||
    then_failed "UB2: the replacement file's contents do not read back as the written ub2-marker"
  note "UB2|ok|$rec"
}

ub3() {
  local sock="$tmp/ub3.sock" out rc rec bind1 close1 after1 bind2 close2 final
  [ -e "$sock" ] && setup_error "the UB3 fixture path $sock already exists"
  out="$(bounded "$driver" UB3 "$sock" 2>"$tmp/ub3.err")"
  rc=$?
  driver_status "the UB3 driver" "$rc" "$out" "$tmp/ub3.err"
  rec="$(only_record "$out" "uds|UB3|" "the UB3 driver")"
  parse_record "$rec" "uds|UB3|" "the UB3 driver record"
  require_no_failure "the UB3 driver record"
  bound_field bind1 bind1 "the UB3 driver record"
  bound_field close1 close1 "the UB3 driver record"
  [ "$bind1" = ok ] || then_failed "UB3: the first listener bind reported [$bind1], not ok (record: $rec)"
  [ "$close1" = ok ] || then_failed "UB3: the first listener close reported [$close1], not ok (record: $rec)"
  bound_field after1 presentAfterClose1 "the UB3 driver record"
  [ "$after1" = 0 ] ||
    then_failed "UB3: the bound path was still present when the first close returned (record: $rec)"
  bound_field bind2 bind2 "the UB3 driver record"
  bound_field close2 close2 "the UB3 driver record"
  [ "$bind2" = ok ] ||
    then_failed "UB3: binding the same path again after the clean close reported [$bind2], not ok (record: $rec)"
  [ "$close2" = ok ] || then_failed "UB3: the second listener close reported [$close2], not ok (record: $rec)"
  bound_field final presentFinal "the UB3 driver record"
  [ "$final" = 0 ] ||
    then_failed "UB3: the bound path was still present when the second close returned (record: $rec)"
  [ ! -e "$sock" ] || then_failed "UB3: the bound path still exists after the driver returned"
  note "UB3|ok|$rec"
}

case "$scenario" in
UDS1 | UDS2 | UDS3 | UDS4 | UDS5 | UDS6 | UDS7 | UDS8 | UA1 | UA2 | UA2b | UA3 | UB1 | UB2 | UB3) : ;;
*) setup_error "unknown scenario '$scenario'" "known: UDS1..UDS8, UA1, UA2, UA2b, UA3, UB1, UB2, UB3" ;;
esac

build_and_link
case "$scenario" in
UDS1) uds1 ;;
UDS2) uds2 ;;
UDS3) uds3 ;;
UDS4) uds4 ;;
UDS5) uds5 ;;
UDS6) uds6 ;;
UDS7) uds7 ;;
UDS8) uds8 ;;
UA1) ua1 ;;
UA2) ua2 ;;
UA2b) ua2b ;;
UA3) ua3 ;;
UB1) ub1 ;;
UB2) ub2 ;;
UB3) ub3 ;;
esac

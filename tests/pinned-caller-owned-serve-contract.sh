#!/usr/bin/env bash
#
# The public pinned caller-owned serve entry contract. See tests/pinned-caller-owned-serve-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS1
#   nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS2
#   nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS3
#   nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS4
#   nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS5
#   nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS6
#   nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS7
#
# `PROBE` runs the public-API probe and the same compile/link/run detector on a byte-pinned existing public
# serving control (`Runtime.serveShared`) without compiling the PS caller. On a tree without the new entry it
# reports `classification=new-surface` and exits 0 as a base diagnostic, not as a scenario pass or red; it
# exits 2 only when the probe failed for another reason or the detector-validity control did not hold.
#
# PS1-PS7: the public `Runtime.servePinned` route for `PinnedConn -> Pinned Unit` bodies on a caller-owned
# carrier loop. The fixture builds `controls`, copies its link response, compiles one temporary public-API
# caller against the tree it sits in with the interpreter loader, and links it with the socket shim. The
# scenarios use deterministic same-host loopback clients or in-process controls and caller-owned gates; no
# live clock is read and no elapsed time is asserted.
#
# Exit: 0 when the selected scenario's record holds (or PROBE reports a consistent base classification and
# its detector-validity control is green); 1 when the scenario's own Then fails; 2 on a setup error (build,
# compile, link, run, watchdog, connection, missing/repeated/malformed record, or a control the fixture
# could not stage).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_CALLER_OWNED_SERVE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_CALLER_OWNED_SERVE_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PS1 | PS2 | PS3 | PS4 | PS5 | PS6 | PS7 | PROBE) ;;
  *)
    printf 'setup error: usage: %s PS1|PS2|PS3|PS4|PS5|PS6|PS7|PROBE\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-caller-owned-serve-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-caller-owned-serve-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# tokens <record> — the `|`-separated fields of a record, one per line, newline-terminated so a `read` loop
# delivers the final field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <record> <key> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field or a repeat of the key.
field() {
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected.
record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# parse_observable_addr <text> — split a `127.0.0.1:<port>` address into addr_host and addr_port. Returns 0
# when it parses; otherwise sets addr_problem and returns 1.
parse_observable_addr() {
  local text="$1"
  addr_host=""
  addr_port=""
  addr_problem=""
  case "$text" in
  127.0.0.1:*) addr_host=127.0.0.1; addr_port="${text#127.0.0.1:}" ;;
  *)
    addr_problem="is not a loopback address"
    return 1
    ;;
  esac
  case "$addr_port" in
  '' | *[!0-9]*)
    addr_problem="has no numeric port"
    return 1
    ;;
  esac
  return 0
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback client needs it"
if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] || mkdir -p .lake/packages ||
    setup_error "cannot create .lake/packages" \
      "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver=""
driver_pid=""
out=""
link="$tmp/link.rsp"
loader="$tmp/atomic-loader.so"
rsp=""

cleanup_driver() {
  if [ -n "$driver_pid" ] && kill -0 "$driver_pid" 2>/dev/null; then
    kill "$driver_pid" 2>/dev/null || true
    wait "$driver_pid" 2>/dev/null || true
  fi
  driver_pid=""
}
trap 'cleanup_driver; rm -rf "$tmp"' EXIT

caller_source() {
  cat >"$tmp/PinnedCallerOwnedServeContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

namespace PinnedCallerOwnedServeContract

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

private def Event.isSet (ev : Event) : IO Bool := do
  ev.state.atomically do pure (← get)

private def fileExists (path : String) : IO Bool := do
  try
    let _ ← IO.FS.readFile path
    pure true
  catch _ => pure false

private def closeQuietly (l : Runtime.Listener) : IO Unit := do
  try
    Runtime.Listener.close l
  catch _ => pure ()

private partial def waitFileOrAbort (path : String) (abort : Event) (remaining : Nat) : IO Bool := do
  if ← fileExists path then return true
  if ← abort.isSet then return false
  if remaining == 0 then return false
  IO.sleep 1
  waitFileOrAbort path abort (remaining - 1)

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => oneLine msg
  | _              => oneLine (toString e)

private def boolBit (b : Bool) : String := if b then "1" else "0"

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def hexField (b : ByteArray) : String :=
  if b.size == 0 then "empty" else hexBytes b

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := oneLine v
  r.m.atomically do
    set ((k, clean) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def emitRecord (head : String) (r : Rec) (keys : List String) : IO Unit := do
  let mut line := head
  for k in keys do
    line := line ++ "|" ++ k ++ "=" ++ (← r.finding k)
  say line

/-- The public owner escape: run one IO action on the connection's owner through `PinnedConn.awaitLeaf`. -/
private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r : Except IO.Error α ←
        try
          let v ← act
          pure (.ok v)
        catch e =>
          pure (.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- Read one newline-terminated request from a pinned connection, preserving its exact bytes including the
newline so the echo is exact. -/
private partial def recvLineBytes (pc : Runtime.PinnedConn) (acc : ByteArray) :
    Runtime.Pinned ByteArray := do
  let text := String.fromUTF8! acc
  if (text.splitOn "\n").length > 1 then return acc
  match ← Runtime.PinnedConn.recv pc 4096 with
  | some bytes => recvLineBytes pc (acc ++ bytes)
  | none => return acc

/-- A raw-throwing Async step used for the body raw-throw arm. -/
private def rawThrowAsync (msg : String) : LeanIn.Task.Async Unit :=
  ⟨fun _ _ => throw (IO.userError msg)⟩

private def refusalName : Runtime.PinnedServeRefusal → String
  | .nonOwner           => "nonOwner"
  | .unregisteredThread => "unregisteredThread"
  | .stoppedLane        => "stoppedLane"

private structure ServeResult where
  outcome     : String
  refusal     : String
  failureKind : String
  failureText : String

private def serveResultOf : Except Runtime.PinnedServeFailure Unit → ServeResult
  | .ok () =>
      { outcome := "ok", refusal := "-", failureKind := "-", failureText := "-" }
  | .error (.refused r) =>
      { outcome := "refused", refusal := refusalName r, failureKind := "-", failureText := "-" }
  | .error (.failed cause) =>
      { outcome := "failed", refusal := "-", failureKind := errorKind cause,
        failureText := errorText cause }

private def runServe (act : IO (Except Runtime.PinnedServeFailure Unit)) : IO ServeResult := do
  try
    pure (serveResultOf (← act))
  catch err =>
    pure { outcome := "io-error", refusal := "-", failureKind := errorKind err,
           failureText := errorText err }

private def putServe (rec : Rec) (label : String) (r : ServeResult) : IO Unit := do
  rec.put (label ++ "Outcome") r.outcome
  rec.put (label ++ "Refusal") r.refusal
  rec.put (label ++ "FailureKind") r.failureKind
  rec.put (label ++ "FailureText") r.failureText

/-- A no-op operation on the caller's loop after a serving call returned. -/
private def postOp (lp : Runtime.Io.CarrierLoop) (e : Runtime.Executor 256) : IO String := do
  try
    let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
    pure "ok"
  catch err => pure ("error:" ++ errorText err)

/-- Bind the exact announced address, compare `Listener.sockName` with it, close the rebound listener, and
apply the queued close work on the same loop. -/
private def rebindCheck (lp : Runtime.Io.CarrierLoop) (e : Runtime.Executor 256)
    (addr : Std.Net.SocketAddress) : IO (String × String) := do
  try
    let l ← Runtime.Listener.bind addr
    let name ← Runtime.Listener.sockName l
    Runtime.Listener.close l
    let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
    if toString name == toString addr then
      pure ("ok", addrText name)
    else
      pure ("error:mismatch", "-")
  catch err =>
    pure ("error:" ++ errorText err, "-")

/-- The same bind/sockName/close/rebind check driven through the public loop pump, for a stopped executor
whose shared inject refuses new work. -/
private def rebindCheckStopped (lp : Runtime.Io.CarrierLoop)
    (addr : Std.Net.SocketAddress) : IO (String × String) := do
  try
    let l ← Runtime.Listener.bind addr
    let name ← Runtime.Listener.sockName l
    Runtime.Listener.close l
    let _ ← Runtime.Io.CarrierLoop.driveOnce lp true
    let _ ← Runtime.Io.CarrierLoop.driveOnce lp true
    if toString name == toString addr then
      pure ("ok", addrText name)
    else
      pure ("error:mismatch", "-")
  catch err =>
    pure ("error:" ++ errorText err, "-")

private def recDefaults (extra : List (String × String)) : List (String × String) :=
  extra ++ [("error", "none")]

/-- PS1: bounded caller-owned accept with two connections, non-blocking pinned bodies, and loop lifetime. -/
private def runPS1 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let runs ← Std.Mutex.new 0
  let resume1 ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let body1ParkedEv ← Event.new
  let body2EnteredEv ← Event.new
  let armed ← Std.Mutex.new true
  let rec ← Rec.new (recDefaults [
    ("loopOwnerTid", "none"), ("callerTid", "none"), ("announceCalls", "0"),
    ("announceAddress", "none"), ("serveOutcome", "none"), ("serveRefusal", "none"),
    ("serveFailureKind", "none"), ("serveFailureText", "none"),
    ("body1Runs", "0"), ("body1EntryTid", "none"), ("body1Parked", "0"),
    ("body1ParkResult", "none"), ("body1AfterRecvTid", "none"), ("body1AfterSendTid", "none"),
    ("body1RequestHex", "none"), ("body1RequestLen", "0"),
    ("body1SentHex", "none"), ("body1SentLen", "0"),
    ("body2Runs", "0"), ("body2EntryTid", "none"), ("body2Entered", "0"),
    ("body2AfterRecvTid", "none"), ("body2AfterSendTid", "none"),
    ("body2RequestHex", "none"), ("body2RequestLen", "0"),
    ("body2SentHex", "none"), ("body2SentLen", "0"),
    ("overlap", "0"), ("postReturn", "none"), ("rebindOutcome", "none"),
    ("rebindAddress", "none")])
  let steward ← IO.asTask (do
    try
      Event.wait body1ParkedEv
      Event.wait body2EnteredEv
      if ← armed.atomically do pure (← get) then
        rec.put "overlap" "1"
        match ← resume1.atomically do pure (← get) with
        | some resume => resume (.value ())
        | none => rec.put "error" "steward: body 1 stored no resume callback"
    catch err => rec.put "error" ("steward:" ++ errorText err)) _root_.Task.Priority.dedicated
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let announceCalls ← Std.Mutex.new 0
        let announceAddrCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
        let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          announceCalls.atomically do modify (fun n => n + 1)
          announceAddrCell.atomically do set (some addr)
          rec.put "announceAddress" (addrText addr)
          say s!"ps|ready={addrText addr}"
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let n ← ownerIO pc (runs.atomically do
            let n ← get
            set (n + 1)
            pure (n + 1))
          let entryTid ← ownerIO pc tidNow
          let pfx := s!"body{n}"
          ownerIO pc (do
            rec.put (pfx ++ "EntryTid") (toString entryTid)
            rec.put (pfx ++ "Runs") "1")
          if n == 1 then
            let parkResult ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
              resume1.atomically do set (some resume)
              rec.put "body1Parked" "1"
              Event.signal body1ParkedEv)
            ownerIO pc (do
              let tag := match parkResult with
                | .value () => "value"
                | .error _  => "error"
                | .abort _  => "abort"
              rec.put "body1ParkResult" tag)
          else
            ownerIO pc (do
              rec.put "body2Entered" "1"
              Event.signal body2EnteredEv)
          let req ← recvLineBytes pc ByteArray.empty
          let afterRecvTid ← ownerIO pc tidNow
          ownerIO pc (do
            rec.put (pfx ++ "AfterRecvTid") (toString afterRecvTid)
            rec.put (pfx ++ "RequestHex") (hexField req)
            rec.put (pfx ++ "RequestLen") (toString req.size))
          Runtime.PinnedConn.send pc req
          let afterSendTid ← ownerIO pc tidNow
          ownerIO pc (do
            rec.put (pfx ++ "AfterSendTid") (toString afterSendTid)
            rec.put (pfx ++ "SentHex") (hexField req)
            rec.put (pfx ++ "SentLen") (toString req.size))
        let serve ← runServe (Runtime.servePinned lp e hooks (Runtime.loopback 0) (some 2) announce body)
        putServe rec "serve" serve
        rec.put "announceCalls" (toString (← announceCalls.atomically do pure (← get)))
        rec.put "postReturn" (← postOp lp e)
        match ← announceAddrCell.atomically do pure (← get) with
        | none =>
            rec.put "rebindOutcome" "error:no-address"
            rec.put "rebindAddress" "none"
        | some addr =>
            let (ro, ra) ← rebindCheck lp e addr
            rec.put "rebindOutcome" ro
            rec.put "rebindAddress" ra
      pure (.ok ())
    catch err => pure (.error (errorText err))
  armed.atomically do set false
  Event.signal body1ParkedEv
  Event.signal body2EnteredEv
  let _ ← IO.wait steward
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  emitRecord "ps1" rec
    ["loopOwnerTid", "callerTid", "announceCalls", "announceAddress",
     "serveOutcome", "serveRefusal", "serveFailureKind", "serveFailureText",
     "body1Runs", "body1EntryTid", "body1Parked", "body1ParkResult",
     "body1AfterRecvTid", "body1AfterSendTid", "body1RequestHex", "body1RequestLen",
     "body1SentHex", "body1SentLen",
     "body2Runs", "body2EntryTid", "body2Entered", "body2AfterRecvTid", "body2AfterSendTid",
     "body2RequestHex", "body2RequestLen", "body2SentHex", "body2SentLen",
     "overlap", "postReturn", "rebindOutcome", "rebindAddress", "error"]
  return 0

/-- PS2: typed nonOwner (other-owner and unbound loop), unregisteredThread and stoppedLane refusals
against an occupied probe address, with a same-run accepted control. -/
private def runPS2 : IO UInt32 := do
  let rec ← Rec.new (recDefaults [
    ("loopOwnerTid", "none"), ("callerTid", "none"), ("helperTid", "none"),
    ("helperLpOwnerTid", "none"), ("probeAddress", "none"), ("probeOccupied", "none"),
    ("nonOwnerOutcome", "none"), ("nonOwnerRefusal", "none"),
    ("nonOwnerAnnounceCalls", "0"), ("nonOwnerBodyRuns", "0"),
    ("unboundOwnerBefore", "none"),
    ("unboundOutcome", "none"), ("unboundRefusal", "none"),
    ("unboundAnnounceCalls", "0"), ("unboundBodyRuns", "0"),
    ("unboundBind", "none"), ("unboundOwnerAfterBind", "none"), ("unboundShutdown", "none"),
    ("rawOwnerTid", "none"), ("rawOwnsCarrierLoop", "none"), ("rawShutdown", "none"),
    ("unregisteredOutcome", "none"), ("unregisteredRefusal", "none"),
    ("unregisteredAnnounceCalls", "0"), ("unregisteredBodyRuns", "0"),
    ("stoppedFlag", "none"),
    ("stoppedOutcome", "none"), ("stoppedRefusal", "none"),
    ("stoppedAnnounceCalls", "0"), ("stoppedBodyRuns", "0"),
    ("controlOutcome", "none"), ("controlRefusal", "none"),
    ("controlAnnounceCalls", "0"), ("controlAnnounceAddress", "none"),
    ("controlBodyRuns", "0"), ("controlBodyTid", "none"),
    ("controlRequestHex", "none"), ("controlRequestLen", "0"),
    ("controlSentHex", "none"), ("controlSentLen", "0")])
  let callerTid ← tidNow
  rec.put "callerTid" (toString callerTid)
  -- A helper thread owns a loop and holds an open probe listener; every refusal arm passes its exact address.
  let helperLpCell ← Std.Mutex.new (none : Option Runtime.Io.CarrierLoop)
  let helperTidCell ← Std.Mutex.new (none : Option Nat)
  let probeAddrCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
  let helperReady ← Event.new
  let helperDone ← Event.new
  let helperErr ← Std.Mutex.new (none : Option String)
  let helper ← IO.asTask (do
    try
      Runtime.withCarrierLoop fun lp => do
        let probe ← Runtime.Listener.bind (Runtime.loopback 0)
        let paddr ← Runtime.Listener.sockName probe
        probeAddrCell.atomically do set (some paddr)
        let tid ← tidNow
        helperTidCell.atomically do set (some tid)
        helperLpCell.atomically do set (some lp)
        Event.signal helperReady
        Event.wait helperDone
        closeQuietly probe
    catch err =>
      helperErr.atomically do set (some (errorText err))
      Event.signal helperReady) _root_.Task.Priority.dedicated
  Event.wait helperReady
  match ← helperErr.atomically do pure (← get) with
  | some msg => rec.put "error" ("helper:" ++ msg)
  | none => pure ()
  let probeAddr? ← probeAddrCell.atomically do pure (← get)
  match probeAddr? with
  | some a => rec.put "probeAddress" (addrText a)
  | none => rec.put "probeAddress" "none"
  let probeAddr : Std.Net.SocketAddress :=
    match probeAddr? with
    | some a => a
    | none => Runtime.loopback 0
  let helperTid := (← helperTidCell.atomically do pure (← get)).getD 0
  rec.put "helperTid" (toString helperTid)
  match ← helperLpCell.atomically do pure (← get) with
  | some helperLp =>
      match ← helperLp.ownerTid? with
      | some tid => rec.put "helperLpOwnerTid" (toString tid)
      | none => rec.put "helperLpOwnerTid" "none"
      let eNon : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
      let nonAnnounceCalls ← Std.Mutex.new 0
      let nonBodyRuns ← Std.Mutex.new 0
      let nonAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun _ _ =>
        nonAnnounceCalls.atomically do modify (fun n => n + 1)
      let nonBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
        let _ ← ownerIO pc (nonBodyRuns.atomically do modify (fun n => n + 1))
        pure ()
      let nonHooks ← Runtime.Hooks.new
      let nonServe ← runServe (Runtime.servePinned helperLp eNon nonHooks
        probeAddr (some 0) nonAnnounce nonBody)
      rec.put "nonOwnerOutcome" nonServe.outcome
      rec.put "nonOwnerRefusal" nonServe.refusal
      rec.put "nonOwnerAnnounceCalls" (toString (← nonAnnounceCalls.atomically do pure (← get)))
      rec.put "nonOwnerBodyRuns" (toString (← nonBodyRuns.atomically do pure (← get)))
  | none =>
      rec.put "nonOwnerOutcome" "no-loop"
      rec.put "nonOwnerRefusal" "none"
  -- .nonOwner with an unowned loop (`CarrierLoop.newUnbound`, ownerTid? = none), then bindOwner + free.
  let unboundLp ← Runtime.Io.CarrierLoop.newUnbound
  match ← unboundLp.ownerTid? with
  | some tid => rec.put "unboundOwnerBefore" (toString tid)
  | none => rec.put "unboundOwnerBefore" "none"
  let eUnbound : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let ubAnnounceCalls ← Std.Mutex.new 0
  let ubBodyRuns ← Std.Mutex.new 0
  let ubAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun _ _ =>
    ubAnnounceCalls.atomically do modify (fun n => n + 1)
  let ubBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerIO pc (ubBodyRuns.atomically do modify (fun n => n + 1))
    pure ()
  let ubHooks ← Runtime.Hooks.new
  let ubServe ← runServe (Runtime.servePinned unboundLp eUnbound ubHooks
    probeAddr (some 0) ubAnnounce ubBody)
  rec.put "unboundOutcome" ubServe.outcome
  rec.put "unboundRefusal" ubServe.refusal
  rec.put "unboundAnnounceCalls" (toString (← ubAnnounceCalls.atomically do pure (← get)))
  rec.put "unboundBodyRuns" (toString (← ubBodyRuns.atomically do pure (← get)))
  let ubBind ← try
      let _ ← unboundLp.bindOwner
      pure "ok"
    catch err => pure ("error:" ++ errorText err)
  rec.put "unboundBind" ubBind
  match ← unboundLp.ownerTid? with
  | some tid => rec.put "unboundOwnerAfterBind" (toString tid)
  | none => rec.put "unboundOwnerAfterBind" "none"
  let ubShutdown ← try
      let _ ← unboundLp.shutdownAndFree
      pure "ok"
    catch err => pure ("error:" ++ errorText err)
  rec.put "unboundShutdown" ubShutdown
  -- .unregisteredThread: the main thread owns a raw loop it never registered.
  let rawLp ← Runtime.Io.CarrierLoop.new
  match ← rawLp.ownerTid? with
  | some tid => rec.put "rawOwnerTid" (toString tid)
  | none => rec.put "rawOwnerTid" "none"
  let rawOwns ← Runtime.Io.ownsCarrierLoop
  rec.put "rawOwnsCarrierLoop" (boolBit rawOwns)
  let eUnreg : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let unregAnnounceCalls ← Std.Mutex.new 0
  let unregBodyRuns ← Std.Mutex.new 0
  let unregAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun _ _ =>
    unregAnnounceCalls.atomically do modify (fun n => n + 1)
  let unregBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← ownerIO pc (unregBodyRuns.atomically do modify (fun n => n + 1))
    pure ()
  let unregHooks ← Runtime.Hooks.new
  let unregServe ← runServe (Runtime.servePinned rawLp eUnreg unregHooks
    probeAddr (some 0) unregAnnounce unregBody)
  rec.put "unregisteredOutcome" unregServe.outcome
  rec.put "unregisteredRefusal" unregServe.refusal
  rec.put "unregisteredAnnounceCalls" (toString (← unregAnnounceCalls.atomically do pure (← get)))
  rec.put "unregisteredBodyRuns" (toString (← unregBodyRuns.atomically do pure (← get)))
  let rawShutdown ← try
      let _ ← rawLp.shutdownAndFree
      pure "ok"
    catch err => pure ("error:" ++ errorText err)
  rec.put "rawShutdown" rawShutdown
  -- .stoppedLane and the accepted control, both on the calling thread's registered loop.
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let here ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        if here != callerTid then
          rec.put "error" s!"the calling thread changed from {callerTid} to {here}"
        let hooks ← Runtime.Hooks.new
        -- The probe listener's exact occupied address refuses an ordinary bind on this live loop.
        let probeOccupied ← try
            let l ← Runtime.Listener.bind probeAddr
            Runtime.Listener.close l
            pure "0"
          catch _ => pure "1"
        rec.put "probeOccupied" probeOccupied
        let eStop : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
        eStop.stop
        let stopping ← eStop.isStopping
        rec.put "stoppedFlag" (boolBit stopping)
        let stopAnnounceCalls ← Std.Mutex.new 0
        let stopBodyRuns ← Std.Mutex.new 0
        let stopAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun _ _ =>
          stopAnnounceCalls.atomically do modify (fun n => n + 1)
        let stopBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let _ ← ownerIO pc (stopBodyRuns.atomically do modify (fun n => n + 1))
          pure ()
        let stopServe ← runServe (Runtime.servePinned lp eStop hooks
          probeAddr (some 0) stopAnnounce stopBody)
        rec.put "stoppedOutcome" stopServe.outcome
        rec.put "stoppedRefusal" stopServe.refusal
        rec.put "stoppedAnnounceCalls" (toString (← stopAnnounceCalls.atomically do pure (← get)))
        rec.put "stoppedBodyRuns" (toString (← stopBodyRuns.atomically do pure (← get)))
        -- Accepted control: a live executor and one loopback client.
        let eLive : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
        let controlAnnounceCalls ← Std.Mutex.new 0
        let controlBodyRuns ← Std.Mutex.new 0
        let controlAddrCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
        let controlAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          controlAnnounceCalls.atomically do modify (fun n => n + 1)
          controlAddrCell.atomically do set (some addr)
          rec.put "controlAnnounceAddress" (addrText addr)
          say s!"ps|ready={addrText addr}"
        let controlBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let n ← ownerIO pc (controlBodyRuns.atomically do
            let n ← get
            set (n + 1)
            pure (n + 1))
          let entryTid ← ownerIO pc tidNow
          let req ← recvLineBytes pc ByteArray.empty
          Runtime.PinnedConn.send pc req
          let sentTid ← ownerIO pc tidNow
          ownerIO pc (do
            rec.put "controlBodyRuns" (toString n)
            rec.put "controlBodyTid" (toString entryTid)
            rec.put "controlRequestHex" (hexField req)
            rec.put "controlRequestLen" (toString req.size)
            rec.put "controlSentHex" (hexField req)
            rec.put "controlSentLen" (toString req.size))
          let _ := sentTid
          pure ()
        let controlServe ← runServe (Runtime.servePinned lp eLive hooks
          (Runtime.loopback 0) (some 1) controlAnnounce controlBody)
        rec.put "controlOutcome" controlServe.outcome
        rec.put "controlRefusal" controlServe.refusal
        rec.put "controlAnnounceCalls" (toString (← controlAnnounceCalls.atomically do pure (← get)))
      pure (.ok ())
    catch err => pure (.error (errorText err))
  Event.signal helperDone
  let _ ← IO.wait helper
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  emitRecord "ps2" rec
    ["loopOwnerTid", "callerTid", "helperTid", "helperLpOwnerTid",
     "probeAddress", "probeOccupied",
     "nonOwnerOutcome", "nonOwnerRefusal", "nonOwnerAnnounceCalls", "nonOwnerBodyRuns",
     "unboundOwnerBefore", "unboundOutcome", "unboundRefusal",
     "unboundAnnounceCalls", "unboundBodyRuns", "unboundBind", "unboundOwnerAfterBind", "unboundShutdown",
     "rawOwnerTid", "rawOwnsCarrierLoop", "rawShutdown",
     "unregisteredOutcome", "unregisteredRefusal", "unregisteredAnnounceCalls", "unregisteredBodyRuns",
     "stoppedFlag", "stoppedOutcome", "stoppedRefusal", "stoppedAnnounceCalls", "stoppedBodyRuns",
     "controlOutcome", "controlRefusal", "controlAnnounceCalls", "controlAnnounceAddress",
     "controlBodyRuns", "controlBodyTid", "controlRequestHex", "controlRequestLen",
     "controlSentHex", "controlSentLen", "error"]
  return 0

/-- PS3: an active carrier at worker 1 does not take the accept loop or the pinned body. -/
private def runPS3 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let rec ← Rec.new (recDefaults [
    ("loopOwnerTid", "none"), ("callerTid", "none"), ("carrier1Tid", "none"),
    ("carrierControlTid", "none"), ("carrierFinishedBefore", "none"),
    ("carrierFinishedAfter", "none"), ("carrierJoin", "none"),
    ("announceCalls", "0"), ("announceAddress", "none"),
    ("serveOutcome", "none"), ("serveRefusal", "none"),
    ("serveFailureKind", "none"), ("serveFailureText", "none"),
    ("bodyRuns", "0"), ("bodyEntryTid", "none"), ("bodyAfterRecvTid", "none"),
    ("bodyAfterSendTid", "none"), ("bodyRequestHex", "none"), ("bodyRequestLen", "0"),
    ("bodySentHex", "none"), ("bodySentLen", "0"),
    ("postReturn", "none"), ("rebindOutcome", "none"), ("rebindAddress", "none")])
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let cars ← Runtime.startCarriersFrom e 1 1
        let main : IO (Except String Unit) := do
          let ctrlTidCell ← Std.Mutex.new (none : Option Nat)
          let ctrlEv ← Event.new
          let _ ← Runtime.spawnShared e (LeanIn.Task.Async.ofIO (show IO Unit from do
            let tid ← tidNow
            ctrlTidCell.atomically do set (some tid)
            Event.signal ctrlEv))
          Event.wait ctrlEv
          match ← ctrlTidCell.atomically do pure (← get) with
          | some tid => rec.put "carrierControlTid" (toString tid)
          | none => rec.put "carrierControlTid" "none"
          rec.put "carrierFinishedBefore" (boolBit (← cars.anyFinished))
          let announceCalls ← Std.Mutex.new 0
          let announceAddrCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
          let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
            announceCalls.atomically do modify (fun n => n + 1)
            announceAddrCell.atomically do set (some addr)
            rec.put "announceAddress" (addrText addr)
            say s!"ps|ready={addrText addr}"
          let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
            let entryTid ← ownerIO pc tidNow
            let req ← recvLineBytes pc ByteArray.empty
            let afterRecvTid ← ownerIO pc tidNow
            Runtime.PinnedConn.send pc req
            let afterSendTid ← ownerIO pc tidNow
            ownerIO pc (do
              rec.put "bodyRuns" "1"
              rec.put "bodyEntryTid" (toString entryTid)
              rec.put "bodyAfterRecvTid" (toString afterRecvTid)
              rec.put "bodyAfterSendTid" (toString afterSendTid)
              rec.put "bodyRequestHex" (hexField req)
              rec.put "bodyRequestLen" (toString req.size)
              rec.put "bodySentHex" (hexField req)
              rec.put "bodySentLen" (toString req.size))
          let serve ← runServe (Runtime.servePinned lp e hooks
            (Runtime.loopback 0) (some 1) announce body)
          putServe rec "serve" serve
          rec.put "announceCalls" (toString (← announceCalls.atomically do pure (← get)))
          rec.put "postReturn" (← postOp lp e)
          match ← announceAddrCell.atomically do pure (← get) with
          | none =>
              rec.put "rebindOutcome" "error:no-address"
              rec.put "rebindAddress" "none"
          | some addr =>
              let (ro, ra) ← rebindCheck lp e addr
              rec.put "rebindOutcome" ro
              rec.put "rebindAddress" ra
          rec.put "carrierFinishedAfter" (boolBit (← cars.anyFinished))
          pure (.ok ())
        let mainRes ← try main catch err => pure (.error (errorText err))
        let joinRes ← try
            cars.stop
            cars.join
            pure "ok"
          catch err => pure ("error:" ++ errorText err)
        rec.put "carrierJoin" joinRes
        let tids ← cars.tids
        rec.put "carrier1Tid" (match listAt? tids 0 with
          | some t => toString t.toNat
          | none   => "none")
        match mainRes with
        | .ok () => pure ()
        | .error msg => throw (IO.userError msg)
      pure (.ok ())
    catch err => pure (.error (errorText err))
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  emitRecord "ps3" rec
    ["loopOwnerTid", "callerTid", "carrier1Tid", "carrierControlTid",
     "carrierFinishedBefore", "carrierFinishedAfter", "carrierJoin",
     "announceCalls", "announceAddress",
     "serveOutcome", "serveRefusal", "serveFailureKind", "serveFailureText",
     "bodyRuns", "bodyEntryTid", "bodyAfterRecvTid", "bodyAfterSendTid",
     "bodyRequestHex", "bodyRequestLen", "bodySentHex", "bodySentLen",
     "postReturn", "rebindOutcome", "rebindAddress", "error"]
  return 0

/-- PS4: stop-safe drain of an admitted body parked through a two-stage public awaitLeaf park, and closed
admission refusal of a later accepted connection. -/
private def runPS4 (stopFlag servedFlag secondDoneFlag : String) : IO UInt32 := do
  let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let bodyRuns ← Std.Mutex.new 0
  let bodyPendingCell ← Std.Mutex.new false
  let resume2 ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let bodyEntered ← Event.new
  let bodyPendingEv ← Event.new
  let bodyResumedEv ← Event.new
  let abortSteward ← Event.new
  let rec ← Rec.new (recDefaults [
    ("loopOwnerTid", "none"), ("callerTid", "none"), ("announceCalls", "0"),
    ("announceAddress", "none"),
    ("serveOutcome", "none"), ("serveRefusal", "none"),
    ("serveFailureKind", "none"), ("serveFailureText", "none"),
    ("bodyRuns", "0"), ("bodyEntryTid", "none"), ("firstAwaitResult", "none"),
    ("stoppingAtBodyReturn", "none"), ("bodyPendingWhileStopped", "0"),
    ("serveReturnedBeforeBodyRelease", "none"), ("bodyDoneAtServeReturn", "0"),
    ("stoppingAfter", "none"), ("pendingAfter", "none")])
  let steward ← IO.asTask (do
    try
      Event.wait bodyEntered
      e.stop
      IO.FS.writeFile ⟨stopFlag⟩ "stop\n"
      Event.wait bodyPendingEv
      let secondSeen ← waitFileOrAbort secondDoneFlag abortSteward 60000
      if secondSeen then
        let returned ← fileExists servedFlag
        rec.put "serveReturnedBeforeBodyRelease" (if returned then "1" else "0")
        match ← resume2.atomically do pure (← get) with
        | some resume =>
            -- The post-stop registration was retained on the admitted owner lane, so its commit must come
            -- from that lane: post the stored resume as a public owner-lane action.
            e.pushPinnedOwnerRaw 0 (LeanIn.Task.Item.ofAction (resume (.value ())))
        | none => rec.put "error" "steward: the second awaitLeaf stored no resume callback"
      else if !(← abortSteward.isSet) then
        rec.put "error" "steward: the second-done flag was not observed within the bound"
    catch err =>
      rec.put "error" ("steward:" ++ errorText err)
    Event.signal bodyResumedEv) _root_.Task.Priority.dedicated
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let announceCalls ← Std.Mutex.new 0
        let announceAddrCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
        let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          announceCalls.atomically do modify (fun n => n + 1)
          announceAddrCell.atomically do set (some addr)
          rec.put "announceAddress" (addrText addr)
          say s!"ps|ready={addrText addr}"
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let entryTid ← ownerIO pc tidNow
          ownerIO pc (do
            bodyRuns.atomically do modify (fun n => n + 1)
            rec.put "bodyEntryTid" (toString entryTid))
          -- First stop-aware awaitLeaf: the register callback signals entry and stores nothing; e.stop
          -- closes this registration and delivers the closed error on the owner lane.
          let firstAttempt : Runtime.Pinned (Except IO.Error (Runtime.PinnedConn.LeafResult Unit)) := do
            let r ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _resume => do
              Event.signal bodyEntered)
            pure (.ok r)
          let firstRes ← Runtime.Pinned.handle firstAttempt (fun err => pure (.error err))
          match firstRes with
          | .ok _ => ownerIO pc (rec.put "firstAwaitResult" "value")
          | .error _ => ownerIO pc (rec.put "firstAwaitResult" "error")
          let stopping ← ownerIO pc e.isStopping
          ownerIO pc (rec.put "stoppingAtBodyReturn" (boolBit stopping))
          -- Second awaitLeaf after stop: its register callback stores the resume callback and keeps the
          -- body pending while the driver and lane stay free; the steward posts the resume onto this owner
          -- lane below.
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
            resume2.atomically do set (some resume)
            bodyPendingCell.atomically do set true
            Event.signal bodyPendingEv)
          pure ()
        let serve ← runServe (Runtime.servePinned lp e hooks
          (Runtime.loopback 0) (some 2) announce body)
        putServe rec "serve" serve
        rec.put "announceCalls" (toString (← announceCalls.atomically do pure (← get)))
        let runs ← bodyRuns.atomically do pure (← get)
        rec.put "bodyRuns" (toString runs)
        rec.put "bodyPendingWhileStopped" (boolBit (← bodyPendingCell.atomically do pure (← get)))
        IO.FS.writeFile ⟨servedFlag⟩ "served\n"
        if runs > 0 then
          Event.wait bodyResumedEv
        -- The refused stopped-lane result is returned only after the serving drain awaited the admitted
        -- body slot's actual terminal; record that terminal observation with the run count.
        let drained := serve.outcome == "refused" && serve.refusal == "stoppedLane" && runs > 0
        rec.put "bodyDoneAtServeReturn" (boolBit drained)
        rec.put "stoppingAfter" (boolBit (← e.isStopping))
        rec.put "pendingAfter" (toString (← Runtime.pending hooks))
      pure (.ok ())
    catch err => pure (.error (errorText err))
  Event.signal bodyEntered
  Event.signal bodyPendingEv
  Event.signal abortSteward
  Event.signal bodyResumedEv
  let _ ← IO.wait steward
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  emitRecord "ps4" rec
    ["loopOwnerTid", "callerTid", "announceCalls", "announceAddress",
     "serveOutcome", "serveRefusal", "serveFailureKind", "serveFailureText",
     "bodyRuns", "bodyEntryTid", "firstAwaitResult",
     "stoppingAtBodyReturn", "bodyPendingWhileStopped", "serveReturnedBeforeBodyRelease",
     "bodyDoneAtServeReturn", "stoppingAfter", "pendingAfter", "error"]
  return 0

/-- PS5: a failing pinned body stops accepting, drains and reports the first failure while closing the
listener; a raw body throw arm also reports `.failed`. -/
private def runPS5 (failMarker : String) : IO UInt32 := do
  let e1 : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let e2 : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let rec ← Rec.new (recDefaults [
    ("loopOwnerTid", "none"), ("callerTid", "none"), ("announceCalls", "0"),
    ("announceAddress", "none"),
    ("serveOutcome", "none"), ("serveRefusal", "none"),
    ("serveFailureKind", "none"), ("serveFailureText", "none"),
    ("bodyRuns", "0"), ("bodyEntryTid", "none"),
    ("bodyRequestHex", "none"), ("bodyRequestLen", "0"),
    ("postReturn", "none"), ("rebindOutcome", "none"), ("rebindAddress", "none"),
    ("rawAnnounceCalls", "0"), ("rawAnnounceAddress", "none"),
    ("rawServeOutcome", "none"), ("rawServeRefusal", "none"),
    ("rawServeFailureKind", "none"), ("rawServeFailureText", "none"),
    ("rawBodyRuns", "0"), ("rawBodyEntryTid", "none")])
  -- Main arm: a returned body failure on one fresh caller-owned loop.
  let mainResult : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let bodyRuns ← Std.Mutex.new 0
        let announceCalls ← Std.Mutex.new 0
        let announceAddrCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
        let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          announceCalls.atomically do modify (fun n => n + 1)
          announceAddrCell.atomically do set (some addr)
          rec.put "announceAddress" (addrText addr)
          say s!"ps|ready={addrText addr}"
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let entryTid ← ownerIO pc tidNow
          let req ← recvLineBytes pc ByteArray.empty
          ownerIO pc (do
            bodyRuns.atomically do modify (fun n => n + 1)
            rec.put "bodyEntryTid" (toString entryTid)
            rec.put "bodyRequestHex" (hexField req)
            rec.put "bodyRequestLen" (toString req.size)
            IO.FS.writeFile ⟨failMarker⟩ "ps5\n")
          throw (IO.userError "ps5-body-failure")
        let serve ← runServe (Runtime.servePinned lp e1 hooks
          (Runtime.loopback 0) (none : Option Nat) announce body)
        putServe rec "serve" serve
        rec.put "announceCalls" (toString (← announceCalls.atomically do pure (← get)))
        rec.put "bodyRuns" (toString (← bodyRuns.atomically do pure (← get)))
        rec.put "postReturn" (← postOp lp e1)
        match ← announceAddrCell.atomically do pure (← get) with
        | none =>
            rec.put "rebindOutcome" "error:no-address"
            rec.put "rebindAddress" "none"
        | some addr =>
            let (ro, ra) ← rebindCheck lp e1 addr
            rec.put "rebindOutcome" ro
            rec.put "rebindAddress" ra
      pure (.ok ())
    catch err => pure (.error (errorText err))
  -- Raw-throw arm: an independent fresh caller-owned loop so the aborted accept side of the first listener
  -- does not mask the body throw's channel result.
  let rawResult : Except String Unit ←
    match mainResult with
    | .error msg => pure (.error msg)
    | .ok () =>
        try
          Runtime.withCarrierLoop fun lp2 => do
            let some rawOwner ← lp2.ownerTid?
              | throw (IO.userError "the caller-owned loop reports no owning thread")
            let some loopOwnerText ← do
                let v ← rec.m.atomically do return (← get).find? (fun kv => kv.1 == "loopOwnerTid")
                match v with
                | some (_, value) => pure (some value)
                | none => pure none
              | throw (IO.userError "no loop owner recorded")
            if toString rawOwner != loopOwnerText then
              throw (IO.userError s!"the raw arm's loop owner {rawOwner} differs from {loopOwnerText}")
            let rawBodyRuns ← Std.Mutex.new 0
            let rawAnnounceCalls ← Std.Mutex.new 0
            let rawAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
              rawAnnounceCalls.atomically do modify (fun n => n + 1)
              rec.put "rawAnnounceAddress" (addrText addr)
              say s!"ps|readyRaw={addrText addr}"
            let rawBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
              let entryTid ← ownerIO pc tidNow
              ownerIO pc (do
                rawBodyRuns.atomically do modify (fun n => n + 1)
                rec.put "rawBodyEntryTid" (toString entryTid))
              let _ ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
                (LeanIn.Task.EAsync.ofAsync (rawThrowAsync "ps5-raw-throw")))
              pure ()
            let rawServe ← runServe (Runtime.servePinned lp2 e2 hooks
              (Runtime.loopback 0) (none : Option Nat) rawAnnounce rawBody)
            putServe rec "rawServe" rawServe
            rec.put "rawAnnounceCalls" (toString (← rawAnnounceCalls.atomically do pure (← get)))
            rec.put "rawBodyRuns" (toString (← rawBodyRuns.atomically do pure (← get)))
          pure (.ok ())
        catch err => pure (.error (errorText err))
  let report : Except String Unit :=
    match mainResult, rawResult with
    | .error msg, _ => .error msg
    | .ok (), .error msg => .error msg
    | .ok (), .ok () => .ok ()
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  emitRecord "ps5" rec
    ["loopOwnerTid", "callerTid", "announceCalls", "announceAddress",
     "serveOutcome", "serveRefusal", "serveFailureKind", "serveFailureText",
     "bodyRuns", "bodyEntryTid", "bodyRequestHex", "bodyRequestLen",
     "postReturn", "rebindOutcome", "rebindAddress",
     "rawAnnounceCalls", "rawAnnounceAddress",
     "rawServeOutcome", "rawServeRefusal", "rawServeFailureKind", "rawServeFailureText",
     "rawBodyRuns", "rawBodyEntryTid", "error"]
  return 0

/-- PS6: an announce failure propagates unchanged and rolls the listener back once. -/
private def runPS6 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let rec ← Rec.new (recDefaults [
    ("loopOwnerTid", "none"), ("callerTid", "none"),
    ("controlServeOutcome", "none"), ("controlServeRefusal", "none"),
    ("controlServeFailureKind", "none"), ("controlServeFailureText", "none"),
    ("controlAnnounceCalls", "0"), ("controlAnnounceAddress", "none"),
    ("controlBodyRuns", "0"), ("controlPostReturn", "none"),
    ("controlRebindOutcome", "none"), ("controlRebindAddress", "none"),
    ("announceErrorKind", "none"), ("announceErrorText", "none"),
    ("refusalAnnounceAddress", "none"),
    ("refusalRebindOutcome", "none"), ("refusalRebindAddress", "none"),
    ("postReturn", "none")])
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let hooks ← Runtime.Hooks.new
        -- Accepted serve control with `count? = some 0`: bind, announce, return cleanly, and rebind.
        let controlAnnounceCalls ← Std.Mutex.new 0
        let controlAnnounceCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
        let controlBodyRuns ← Std.Mutex.new 0
        let controlAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          controlAnnounceCalls.atomically do modify (fun n => n + 1)
          controlAnnounceCell.atomically do set (some addr)
          rec.put "controlAnnounceAddress" (addrText addr)
        let controlBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let _ ← ownerIO pc (controlBodyRuns.atomically do modify (fun n => n + 1))
          pure ()
        let controlServe ← runServe (Runtime.servePinned lp e hooks
          (Runtime.loopback 0) (some 0) controlAnnounce controlBody)
        rec.put "controlServeOutcome" controlServe.outcome
        rec.put "controlServeRefusal" controlServe.refusal
        rec.put "controlServeFailureKind" controlServe.failureKind
        rec.put "controlServeFailureText" controlServe.failureText
        rec.put "controlAnnounceCalls" (toString (← controlAnnounceCalls.atomically do pure (← get)))
        rec.put "controlBodyRuns" (toString (← controlBodyRuns.atomically do pure (← get)))
        rec.put "controlPostReturn" (← postOp lp e)
        match ← controlAnnounceCell.atomically do pure (← get) with
        | none =>
            rec.put "controlRebindOutcome" "error:no-address"
            rec.put "controlRebindAddress" "none"
        | some addr =>
            let (ro, ra) ← rebindCheck lp e addr
            rec.put "controlRebindOutcome" ro
            rec.put "controlRebindAddress" ra
        -- Refusing announce: the original userError propagates unchanged and the bound listener is rolled back.
        let refusalAnnounceCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
        let refusalAnnounce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          refusalAnnounceCell.atomically do set (some addr)
          rec.put "refusalAnnounceAddress" (addrText addr)
          throw (IO.userError "ps6-announce-refused")
        let refusalBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun _ => pure ()
        let refusalError : Option IO.Error ←
          try
            match ← Runtime.servePinned lp e hooks (Runtime.loopback 0) (some 0)
                refusalAnnounce refusalBody with
            | .ok () => pure none
            | .error _ => pure none
          catch err => pure (some err)
        match refusalError with
        | some err =>
            rec.put "announceErrorKind" (errorKind err)
            rec.put "announceErrorText" (errorText err)
        | none =>
            rec.put "announceErrorKind" "none"
            rec.put "announceErrorText" "none"
        let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
        match ← refusalAnnounceCell.atomically do pure (← get) with
        | none =>
            rec.put "refusalRebindOutcome" "error:no-address"
            rec.put "refusalRebindAddress" "none"
        | some addr =>
            let (ro, ra) ← rebindCheck lp e addr
            rec.put "refusalRebindOutcome" ro
            rec.put "refusalRebindAddress" ra
        rec.put "postReturn" (← postOp lp e)
      pure (.ok ())
    catch err => pure (.error (errorText err))
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  emitRecord "ps6" rec
    ["loopOwnerTid", "callerTid",
     "controlServeOutcome", "controlServeRefusal",
     "controlServeFailureKind", "controlServeFailureText",
     "controlAnnounceCalls", "controlAnnounceAddress", "controlBodyRuns",
     "controlPostReturn", "controlRebindOutcome", "controlRebindAddress",
     "announceErrorKind", "announceErrorText", "refusalAnnounceAddress",
     "refusalRebindOutcome", "refusalRebindAddress", "postReturn", "error"]
  return 0

/-- PS7: post-bind root-admission `.stoppedLane` refusal after `announce` stops the executor. -/
private def runPS7 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let bodyRuns ← Std.Mutex.new 0
  let rec ← Rec.new (recDefaults [
    ("loopOwnerTid", "none"), ("callerTid", "none"),
    ("announceCalls", "0"), ("announceAddress", "none"), ("announceReturned", "none"),
    ("serveOutcome", "none"), ("serveRefusal", "none"),
    ("serveFailureKind", "none"), ("serveFailureText", "none"),
    ("bodyRuns", "0"), ("rebindOutcome", "none"), ("rebindAddress", "none"),
    ("stoppingAfter", "none"), ("pendingAfter", "none")])
  let report : Except String Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | throw (IO.userError "the caller-owned loop reports no owning thread")
        let callerTid ← tidNow
        rec.put "loopOwnerTid" (toString loopOwner)
        rec.put "callerTid" (toString callerTid)
        let announceCalls ← Std.Mutex.new 0
        let announceAddrCell ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
        let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          announceCalls.atomically do modify (fun n => n + 1)
          announceAddrCell.atomically do set (some addr)
          rec.put "announceAddress" (addrText addr)
          e.stop
          rec.put "announceReturned" "1"
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let _ ← ownerIO pc (bodyRuns.atomically do modify (fun n => n + 1))
          pure ()
        let serve ← runServe (Runtime.servePinned lp e hooks
          (Runtime.loopback 0) (some 0) announce body)
        putServe rec "serve" serve
        rec.put "announceCalls" (toString (← announceCalls.atomically do pure (← get)))
        rec.put "bodyRuns" (toString (← bodyRuns.atomically do pure (← get)))
        let _ ← Runtime.Io.driveOnce true
        match ← announceAddrCell.atomically do pure (← get) with
        | none =>
            rec.put "rebindOutcome" "error:no-address"
            rec.put "rebindAddress" "none"
        | some addr =>
            let (ro, ra) ← rebindCheckStopped lp addr
            rec.put "rebindOutcome" ro
            rec.put "rebindAddress" ra
        rec.put "stoppingAfter" (boolBit (← e.isStopping))
        rec.put "pendingAfter" (toString (← Runtime.pending hooks))
      pure (.ok ())
    catch err => pure (.error (errorText err))
  match report with
  | .error msg => rec.put "error" msg
  | .ok () => pure ()
  emitRecord "ps7" rec
    ["loopOwnerTid", "callerTid", "announceCalls", "announceAddress", "announceReturned",
     "serveOutcome", "serveRefusal", "serveFailureKind", "serveFailureText",
     "bodyRuns", "rebindOutcome", "rebindAddress", "stoppingAfter", "pendingAfter", "error"]
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "PS1" :: _ => runPS1
  | "PS2" :: _ => runPS2
  | "PS3" :: _ => runPS3
  | "PS4" :: stopFlag :: servedFlag :: secondDoneFlag :: _ =>
      runPS4 stopFlag servedFlag secondDoneFlag
  | "PS5" :: failMarker :: _ => runPS5 failMarker
  | "PS6" :: _ => runPS6
  | "PS7" :: _ => runPS7
  | _ =>
      say "ps|usage=PS1|PS2|PS3|PS4|PS5|PS6|PS7"
      return 2

end PinnedCallerOwnedServeContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedCallerOwnedServeContract.main args
  catch err =>
    IO.eprintln s!"pinned-caller-owned-serve-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
}

probe_absent_source() {
  cat >"$tmp/ProbeAbsent.lean" <<'LEAN'
import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic

#check LeanIn.Runtime.servePinned
#check LeanIn.Runtime.PinnedServeRefusal
#check LeanIn.Runtime.PinnedServeRefusal.nonOwner
#check LeanIn.Runtime.PinnedServeRefusal.unregisteredThread
#check LeanIn.Runtime.PinnedServeRefusal.stoppedLane
#check LeanIn.Runtime.PinnedServeFailure
#check LeanIn.Runtime.PinnedServeFailure.refused
#check LeanIn.Runtime.PinnedServeFailure.failed
LEAN
}

probe_control_source() {
  cat >"$tmp/ProbeControl.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

public def main : IO UInt32 := do
  try
    let hooks ← Runtime.Hooks.new
    let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let announced ← Std.Mutex.new (none : Option Nat)
    let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun _ =>
      Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from pure ())
    let outcome : String ← Runtime.withCarrierLoop fun lp => do
      let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
        announced.atomically do set (some addr.port.toNat)
      match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 0) announce body with
      | .ok () => pure "ok"
      | .error _ => pure "error"
    let port? ← announced.atomically do pure (← get)
    match outcome, port? with
    | "ok", some port =>
        say s!"psprobe|role=detector-validity-control|result=ok|announced={port}|done=1"
        return 0
    | _, _ =>
        say s!"psprobe|role=detector-validity-control|result=error|announced=none|done=1"
        return 0
  catch err =>
    IO.eprintln s!"probe-control: setup failure: {err}"
    return 2
LEAN
}

prepare_build() {
  rsp="$repo_root/.lake/build/bin/controls.rsp"
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Net Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf \
    Runtime/Clock Runtime/Time Runtime/AtomicUInt64 Task/Basic Task/Send Task/Error \
    Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      local obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
}

build_driver() {
  prepare_build
  caller_source
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c \
    "$tmp/PinnedCallerOwnedServeContract.c" \
    <"$tmp/PinnedCallerOwnedServeContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/PinnedCallerOwnedServeContract.c" ] ||
    setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/pinnedCallerOwnedServe" \
    "$tmp/PinnedCallerOwnedServeContract.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/pinnedCallerOwnedServe" ] ||
    setup_error "the scenario caller was not produced"
  driver="$tmp/pinnedCallerOwnedServe"
}

wait_line_or_exit() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 6000); do
    if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

start_driver() {
  : >"$out"
  timeout "$watchdog" "$driver" "$scenario" "$@" >"$out" 2>&1 &
  driver_pid=$!
}

finish_driver() {
  local log="$out" rc
  wait "$driver_pid"
  rc=$?
  driver_pid=""
  [ "$rc" -ne 124 ] ||
    setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] ||
    setup_error "the caller exited $rc" "$(tail -n 30 "$log")"
}

run_plain() {
  out="$tmp/$scenario.log"
  : >"$out"
  timeout "$watchdog" "$driver" "$scenario" >"$out" 2>&1
  local rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$out")"
  [ "$rc" -eq 0 ] ||
    setup_error "the caller exited $rc" "$(tail -n 30 "$out")"
}

# run_client <mode> <port> <outfile> [extra...] — one deterministic loopback client. It prints one
# `psc|mode=...` record; a client that cannot run at all is a setup error.
run_client() {
  local mode="$1" port="$2" outfile="$3"
  shift 3
  if ! timeout 120 python3 - "$mode" "$port" "$@" >"$outfile" 2>&1 <<'PY'
import os
import socket
import sys
import time

mode = sys.argv[1]
port = int(sys.argv[2])
extra = sys.argv[3:]


def emit(fields):
    sys.stdout.write("psc|mode=%s|%s\n" % (mode, "|".join("%s=%s" % kv for kv in fields)))
    sys.stdout.flush()


def connect(timeout=20.0):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.settimeout(timeout)
    return s


def read_to_close(sock, timeout=30.0):
    sock.settimeout(timeout)
    data = b""
    try:
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                return ("closed", data)
            data += chunk
    except socket.timeout:
        return ("timeout", data)
    except OSError:
        return ("closed", data)


def wait_file(path, timeout=25.0):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path):
            return 1
        time.sleep(0.01)
    return 0


if mode == "ps1":
    req1 = b"ps1-one-request\n"
    req2 = b"ps1-two-request\n"
    c1 = connect()
    c1.sendall(req1)
    c2 = connect()
    c2.sendall(req2)
    st1, rep1 = read_to_close(c1)
    st2, rep2 = read_to_close(c2)
    c1.close()
    c2.close()
    emit([("c1State", st1), ("c1SentHex", req1.hex()), ("c1SentLen", len(req1)),
          ("c1ReplyHex", rep1.hex()), ("c1ReplyLen", len(rep1)),
          ("c2State", st2), ("c2SentHex", req2.hex()), ("c2SentLen", len(req2)),
          ("c2ReplyHex", rep2.hex()), ("c2ReplyLen", len(rep2))])
elif mode == "ps2":
    req = b"ps2-control-request\n"
    c = connect()
    c.sendall(req)
    st, rep = read_to_close(c)
    c.close()
    emit([("state", st), ("sentHex", req.hex()), ("sentLen", len(req)),
          ("replyHex", rep.hex()), ("replyLen", len(rep))])
elif mode == "ps3":
    req = b"ps3-request\n"
    c = connect()
    c.sendall(req)
    st, rep = read_to_close(c)
    c.close()
    emit([("state", st), ("sentHex", req.hex()), ("sentLen", len(req)),
          ("replyHex", rep.hex()), ("replyLen", len(rep))])
elif mode == "ps4":
    stop_flag, served_flag, second_done_flag = extra[0], extra[1], extra[2]
    req1 = b"ps4-request\n"
    c1 = connect()
    c1.sendall(req1)
    stop_seen = wait_file(stop_flag)
    second = "skipped"
    second_done = 0
    if stop_seen:
        try:
            c2 = connect()
            c2.sendall(b"ps4-second\n")
            st2, _ = read_to_close(c2)
            second = st2
            c2.close()
        except ConnectionRefusedError:
            second = "refused"
        except OSError:
            second = "error"
        with open(second_done_flag, "w") as f:
            f.write("secondDone\n")
        second_done = 1
    served_seen = wait_file(served_flag)
    third = "skipped"
    first = "skipped"
    if served_seen:
        st1, _ = read_to_close(c1)
        first = st1
        try:
            c3 = connect(5.0)
            third = "open"
            c3.close()
        except ConnectionRefusedError:
            third = "refused"
        except OSError:
            third = "error"
    else:
        st1, _ = read_to_close(c1, 5.0)
        first = st1
    c1.close()
    emit([("first", first), ("second", second), ("third", third),
          ("stopSeen", str(stop_seen)), ("secondDone", str(second_done)),
          ("servedSeen", str(served_seen))])
elif mode == "ps5a":
    fail_marker = extra[0]
    req1 = b"ps5-request\n"
    c1 = connect()
    c1.sendall(req1)
    st1, _ = read_to_close(c1)
    c1.close()
    marker = wait_file(fail_marker)
    second = "skipped"
    if marker:
        try:
            c2 = connect(5.0)
            c2.sendall(b"ps5-second\n")
            st2, _ = read_to_close(c2, 10.0)
            second = st2
            c2.close()
        except ConnectionRefusedError:
            second = "refused"
        except OSError:
            second = "error"
    emit([("first", st1), ("sentHex", req1.hex()), ("sentLen", len(req1)),
          ("marker", str(marker)), ("second", second)])
elif mode == "ps5raw":
    c = connect()
    try:
        c.sendall(b"ps5-raw-request\n")
    except OSError:
        pass
    st, rep = read_to_close(c)
    c.close()
    emit([("state", st), ("replyLen", len(rep)),
          ("eof", "1" if st == "closed" else "0")])
else:
    sys.exit(2)
PY
  then
    setup_error "the loopback client did not run" "$(tail -n 20 "$outfile")"
  fi
}

one_row_in() {
  local file="$1" pattern="$2" what="$3" count line
  count="$(grep -Ec "$pattern" "$file" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$what: expected exactly one record (found $count)" "output: $(tail -n 30 "$file")"
  line="$(grep -E "$pattern" "$file" | head -1)"
  printf '%s' "$line"
}

one_row() {
  one_row_in "$out" "$1" "$2"
}

require_record() {
  local line="$1" prefix="$2"
  shift 2
  record_is "${line#"$prefix"|}" "$@" ||
    setup_error "$prefix record is malformed (fields, order or empty value)" "record: $line"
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

require_pos_nat() {
  local line="$1" key="$2" what="$3" v
  v="$(field "$line" "$key")"
  is_nat "$v" || setup_error "$what: field '$key' is not decimal" "record: $line"
  [ "$v" -gt 0 ] || setup_error "$what: field '$key' was zero; the relation was not staged" "record: $line"
}

require_eq() {
  local line="$1" key="$2" want="$3" what="$4"
  [ "$(field "$line" "$key")" = "$want" ] ||
    assertion_failed "$what: $key=$(field "$line" "$key"), expected $want" "record: $line"
}

require_same() {
  local line="$1" k1="$2" k2="$3" what="$4"
  [ "$(field "$line" "$k1")" = "$(field "$line" "$k2")" ] ||
    assertion_failed "$what: $k1=$(field "$line" "$k1") != $k2=$(field "$line" "$k2")" \
      "record: $line"
}

require_diff() {
  local line="$1" k1="$2" k2="$3" what="$4"
  [ "$(field "$line" "$k1")" != "$(field "$line" "$k2")" ] ||
    assertion_failed "$what: $k1=$(field "$line" "$k1") equals $k2=$(field "$line" "$k2")" \
      "record: $line"
}

require_cross() {
  local l1="$1" k1="$2" l2="$3" k2="$4" what="$5"
  [ "$(field "$l1" "$k1")" = "$(field "$l2" "$k2")" ] ||
    assertion_failed "$what: $k1=$(field "$l1" "$k1") != $k2=$(field "$l2" "$k2")" \
      "record1: $l1" "record2: $l2"
}

require_allowed() {
  local line="$1" key="$2" a="$3" b="$4" what="$5" v
  v="$(field "$line" "$key")"
  [ "$v" = "$a" ] || [ "$v" = "$b" ] ||
    assertion_failed "$what: $key=$v, expected $a or $b" "record: $line"
}

# require_announce_matches_ready <record> <key> <tag> — parse the record address and the ready line written by
# the announce callback, and bind the parsed host and port on both sides. Sets ann_host/ann_port.
require_announce_matches_ready() {
  local line="$1" key="$2" tag="$3" ready_line ready_text
  parse_observable_addr "$(field "$line" "$key")" ||
    assertion_failed "the announced address '$key=$(field "$line" "$key")' does not parse: $addr_problem" \
      "record: $line"
  ann_host="$addr_host"
  ann_port="$addr_port"
  ready_line="$(grep -E "^ps\\|${tag}=127\\.0\\.0\\.1:[0-9]+$" "$out" | head -1)"
  [ -n "$ready_line" ] ||
    assertion_failed "the caller wrote no ${tag} line for the announced address" \
      "record: $line" "output: $(tail -n 20 "$out")"
  ready_text="${ready_line#ps|${tag}=}"
  parse_observable_addr "$ready_text" ||
    assertion_failed "the ready line '$ready_line' does not parse: $addr_problem"
  [ "$addr_host" = "$ann_host" ] && [ "$addr_port" = "$ann_port" ] ||
    assertion_failed "the announced address and the ready line differ" \
      "recordAddress=$(field "$line" "$key")" "readyLine=$ready_text"
}

require_rebind_same() {
  local line="$1" key="$2" host="$3" port="$4" what="$5"
  parse_observable_addr "$(field "$line" "$key")" ||
    assertion_failed "$what: the rebound address '$(field "$line" "$key")' does not parse: $addr_problem" \
      "record: $line"
  [ "$addr_host" = "$host" ] && [ "$addr_port" = "$port" ] ||
    assertion_failed "$what: the rebound address $(field "$line" "$key") differs from $host:$port" \
      "record: $line"
}

check_ps1() {
  local line client ann_host ann_port
  line="$(one_row '^ps1\|' "PS1's record")"
  require_record "$line" ps1 \
    loopOwnerTid callerTid announceCalls announceAddress \
    serveOutcome serveRefusal serveFailureKind serveFailureText \
    body1Runs body1EntryTid body1Parked body1ParkResult \
    body1AfterRecvTid body1AfterSendTid body1RequestHex body1RequestLen \
    body1SentHex body1SentLen \
    body2Runs body2EntryTid body2Entered body2AfterRecvTid body2AfterSendTid \
    body2RequestHex body2RequestLen body2SentHex body2SentLen \
    overlap postReturn rebindOutcome rebindAddress error
  require_nat "$line" PS1 loopOwnerTid callerTid announceCalls body1Runs body2Runs \
    body1RequestLen body1SentLen body2RequestLen body2SentLen
  require_same "$line" loopOwnerTid callerTid "the loop owner is not the calling thread"
  require_eq "$line" announceCalls 1 "announce did not run exactly once"
  require_eq "$line" serveOutcome ok "the bounded serve did not return ok"
  require_eq "$line" serveRefusal - "the bounded serve returned a refusal"
  require_eq "$line" serveFailureKind - "the bounded serve returned a failure"
  require_eq "$line" body1Runs 1 "the first body did not run exactly once"
  require_eq "$line" body2Runs 1 "the second body did not run exactly once"
  require_eq "$line" body1Parked 1 "the first body did not park on its gate"
  require_eq "$line" body1ParkResult value "the first body's parked leaf did not complete with a value"
  require_eq "$line" body2Entered 1 "the second body did not enter"
  require_eq "$line" overlap 1 "the second body did not enter while the first body was parked"
  require_same "$line" body1EntryTid loopOwnerTid "the first body did not enter on the loop owner"
  require_same "$line" body1AfterRecvTid loopOwnerTid "the first body did not resume on the loop owner after recv"
  require_same "$line" body1AfterSendTid loopOwnerTid "the first body did not resume on the loop owner after send"
  require_same "$line" body2EntryTid loopOwnerTid "the second body did not enter on the loop owner"
  require_same "$line" body2AfterRecvTid loopOwnerTid "the second body did not resume on the loop owner after recv"
  require_same "$line" body2AfterSendTid loopOwnerTid "the second body did not resume on the loop owner after send"
  client="$(one_row_in "$tmp/ps1-client.log" '^psc\|mode=ps1\|' "PS1's client record")"
  require_record "$client" psc mode c1State c1SentHex c1SentLen c1ReplyHex c1ReplyLen \
    c2State c2SentHex c2SentLen c2ReplyHex c2ReplyLen
  require_eq "$client" mode ps1 "the client mode is not ps1"
  require_eq "$client" c1State closed "the first client connection did not close"
  require_eq "$client" c2State closed "the second client connection did not close"
  require_nat "$client" PS1-client c1SentLen c1ReplyLen c2SentLen c2ReplyLen
  require_pos_nat "$client" c1SentLen "PS1 client 1"
  require_pos_nat "$client" c2SentLen "PS1 client 2"
  require_cross "$line" body1RequestLen "$client" c1SentLen "client 1's sent length is not the body's received length"
  require_cross "$line" body1RequestHex "$client" c1SentHex "client 1's sent bytes are not the body's received bytes"
  require_cross "$line" body1SentLen "$client" c1ReplyLen "the body's sent length is not client 1's received length"
  require_cross "$line" body1SentHex "$client" c1ReplyHex "the body's sent bytes are not client 1's received bytes"
  require_cross "$line" body1SentLen "$line" body1RequestLen "the first body did not echo the request length"
  require_cross "$line" body1SentHex "$line" body1RequestHex "the first body did not echo the request bytes"
  require_cross "$line" body2RequestLen "$client" c2SentLen "client 2's sent length is not the body's received length"
  require_cross "$line" body2RequestHex "$client" c2SentHex "client 2's sent bytes are not the body's received bytes"
  require_cross "$line" body2SentLen "$client" c2ReplyLen "the body's sent length is not client 2's received length"
  require_cross "$line" body2SentHex "$client" c2ReplyHex "the body's sent bytes are not client 2's received bytes"
  require_cross "$line" body2SentLen "$line" body2RequestLen "the second body did not echo the request length"
  require_cross "$line" body2SentHex "$line" body2RequestHex "the second body did not echo the request bytes"
  require_announce_matches_ready "$line" announceAddress ready
  require_eq "$line" postReturn ok "a post-return operation on the caller's loop failed"
  require_eq "$line" rebindOutcome ok "the announced address could not be rebound after the call"
  require_rebind_same "$line" rebindAddress "$ann_host" "$ann_port" "PS1 rebind"
  require_eq "$line" error none "PS1 recorded an error"
  printf 'pinned-caller-owned-serve-contract|PS1|loopOwnerTid=%s|body1Tid=%s|body2Tid=%s|overlap=%s|rebind=%s\n' \
    "$(field "$line" loopOwnerTid)" "$(field "$line" body1EntryTid)" \
    "$(field "$line" body2EntryTid)" "$(field "$line" overlap)" "$(field "$line" rebindOutcome)"
}

check_ps2() {
  local line client ann_host ann_port probe_host probe_port
  line="$(one_row '^ps2\|' "PS2's record")"
  require_record "$line" ps2 \
    loopOwnerTid callerTid helperTid helperLpOwnerTid probeAddress probeOccupied \
    nonOwnerOutcome nonOwnerRefusal nonOwnerAnnounceCalls nonOwnerBodyRuns \
    unboundOwnerBefore unboundOutcome unboundRefusal unboundAnnounceCalls unboundBodyRuns \
    unboundBind unboundOwnerAfterBind unboundShutdown \
    rawOwnerTid rawOwnsCarrierLoop rawShutdown \
    unregisteredOutcome unregisteredRefusal unregisteredAnnounceCalls unregisteredBodyRuns \
    stoppedFlag stoppedOutcome stoppedRefusal stoppedAnnounceCalls stoppedBodyRuns \
    controlOutcome controlRefusal controlAnnounceCalls controlAnnounceAddress \
    controlBodyRuns controlBodyTid controlRequestHex controlRequestLen controlSentHex controlSentLen error
  require_nat "$line" PS2 loopOwnerTid callerTid helperTid nonOwnerAnnounceCalls nonOwnerBodyRuns \
    unboundAnnounceCalls unboundBodyRuns \
    unregisteredAnnounceCalls unregisteredBodyRuns stoppedAnnounceCalls stoppedBodyRuns \
    controlAnnounceCalls controlBodyRuns controlRequestLen controlSentLen
  require_same "$line" loopOwnerTid callerTid "the loop owner is not the calling thread"
  require_diff "$line" helperTid callerTid "the helper thread owns the supplied loop"
  require_same "$line" helperLpOwnerTid helperTid "the helper loop's owner is not the helper thread"
  parse_observable_addr "$(field "$line" probeAddress)" ||
    assertion_failed "the probe listener's address does not parse: $addr_problem" "record: $line"
  probe_host="$addr_host"; probe_port="$addr_port"
  require_eq "$line" probeOccupied 1 "the probe listener's address was not occupied for a bind"
  require_eq "$line" nonOwnerOutcome refused "the non-owner call did not return a typed refusal"
  require_eq "$line" nonOwnerRefusal nonOwner "the non-owner call did not refuse .nonOwner"
  require_eq "$line" nonOwnerAnnounceCalls 0 "the non-owner refusal called announce"
  require_eq "$line" nonOwnerBodyRuns 0 "the non-owner refusal ran its body"
  require_eq "$line" unboundOwnerBefore none "the unbound loop reported an owner before bindOwner"
  require_eq "$line" unboundOutcome refused "the unbound-loop call did not return a typed refusal"
  require_eq "$line" unboundRefusal nonOwner "the unbound-loop call did not refuse .nonOwner"
  require_eq "$line" unboundAnnounceCalls 0 "the unbound-loop refusal called announce"
  require_eq "$line" unboundBodyRuns 0 "the unbound-loop refusal ran its body"
  require_eq "$line" unboundBind ok "the unbound loop did not bindOwner cleanly after refusal"
  require_same "$line" unboundOwnerAfterBind callerTid "bindOwner did not assign the calling thread"
  require_eq "$line" unboundShutdown ok "the unbound loop did not shut down cleanly after refusal"
  require_same "$line" rawOwnerTid callerTid "the raw loop is not owned by the calling thread"
  require_eq "$line" rawOwnsCarrierLoop 0 "the raw loop was registered as the calling thread's carrier loop"
  require_eq "$line" rawShutdown ok "the raw loop did not shut down cleanly"
  require_eq "$line" unregisteredOutcome refused "the unregistered-thread call did not return a typed refusal"
  require_eq "$line" unregisteredRefusal unregisteredThread \
    "the unregistered-thread call did not refuse .unregisteredThread"
  require_eq "$line" unregisteredAnnounceCalls 0 "the unregistered-thread refusal called announce"
  require_eq "$line" unregisteredBodyRuns 0 "the unregistered-thread refusal ran its body"
  require_eq "$line" stoppedFlag 1 "the executor was not stopping before the stopped-lane call"
  require_eq "$line" stoppedOutcome refused "the stopped-lane call did not return a typed refusal"
  require_eq "$line" stoppedRefusal stoppedLane "the stopped-lane call did not refuse .stoppedLane"
  require_eq "$line" stoppedAnnounceCalls 0 "the stopped-lane refusal called announce"
  require_eq "$line" stoppedBodyRuns 0 "the stopped-lane refusal ran its body"
  require_eq "$line" controlOutcome ok "the accepted control did not return ok"
  require_eq "$line" controlRefusal - "the accepted control returned a refusal"
  require_eq "$line" controlAnnounceCalls 1 "the accepted control did not announce once"
  require_eq "$line" controlBodyRuns 1 "the accepted control body did not run exactly once"
  require_same "$line" controlBodyTid loopOwnerTid "the accepted control body did not run on the loop owner"
  require_announce_matches_ready "$line" controlAnnounceAddress ready
  client="$(one_row_in "$tmp/ps2-client.log" '^psc\|mode=ps2\|' "PS2's client record")"
  require_record "$client" psc mode state sentHex sentLen replyHex replyLen
  require_eq "$client" mode ps2 "the client mode is not ps2"
  require_eq "$client" state closed "the accepted control connection did not close"
  require_nat "$client" PS2-client sentLen replyLen
  require_pos_nat "$client" sentLen "PS2 client"
  require_cross "$line" controlRequestLen "$client" sentLen "the client's sent length is not the control body's received length"
  require_cross "$line" controlRequestHex "$client" sentHex "the client's sent bytes are not the control body's received bytes"
  require_cross "$line" controlSentLen "$client" replyLen "the control body's sent length is not the client's received length"
  require_cross "$line" controlSentHex "$client" replyHex "the control body's sent bytes are not the client's received bytes"
  require_cross "$line" controlSentLen "$line" controlRequestLen "the control body did not echo the request length"
  require_cross "$line" controlSentHex "$line" controlRequestHex "the control body did not echo the request bytes"
  require_eq "$line" error none "PS2 recorded an error"
  printf 'pinned-caller-owned-serve-contract|PS2|nonOwner=%s|unregisteredThread=%s|stoppedLane=%s|control=%s|controlBodyTid=%s\n' \
    "$(field "$line" nonOwnerRefusal)" "$(field "$line" unregisteredRefusal)" \
    "$(field "$line" stoppedRefusal)" "$(field "$line" controlOutcome)" "$(field "$line" controlBodyTid)"
}

check_ps3() {
  local line client ann_host ann_port
  line="$(one_row '^ps3\|' "PS3's record")"
  require_record "$line" ps3 \
    loopOwnerTid callerTid carrier1Tid carrierControlTid \
    carrierFinishedBefore carrierFinishedAfter carrierJoin \
    announceCalls announceAddress serveOutcome serveRefusal serveFailureKind serveFailureText \
    bodyRuns bodyEntryTid bodyAfterRecvTid bodyAfterSendTid \
    bodyRequestHex bodyRequestLen bodySentHex bodySentLen \
    postReturn rebindOutcome rebindAddress error
  require_nat "$line" PS3 loopOwnerTid callerTid carrier1Tid carrierControlTid announceCalls \
    bodyRuns bodyRequestLen bodySentLen
  require_same "$line" loopOwnerTid callerTid "the loop owner is not the calling thread"
  require_diff "$line" carrier1Tid loopOwnerTid "worker 1's carrier is the calling thread"
  require_same "$line" carrierControlTid carrier1Tid "the shared live control did not run on worker 1's carrier"
  require_eq "$line" carrierFinishedBefore 0 "worker 1's carrier ended before the serve call"
  require_eq "$line" carrierFinishedAfter 0 "worker 1's carrier ended during or after the serve call"
  require_eq "$line" carrierJoin ok "worker 1's carrier did not stop and join cleanly"
  require_eq "$line" announceCalls 1 "announce did not run exactly once"
  require_eq "$line" serveOutcome ok "the serve did not return ok"
  require_eq "$line" serveRefusal - "the serve returned a refusal"
  require_eq "$line" serveFailureKind - "the serve returned a failure"
  require_eq "$line" bodyRuns 1 "the body did not run exactly once"
  require_same "$line" bodyEntryTid loopOwnerTid "the body did not enter on the loop owner"
  require_same "$line" bodyAfterRecvTid loopOwnerTid "the body did not resume on the loop owner after recv"
  require_same "$line" bodyAfterSendTid loopOwnerTid "the body did not resume on the loop owner after send"
  require_diff "$line" bodyEntryTid carrier1Tid "the body ran on worker 1's carrier"
  require_announce_matches_ready "$line" announceAddress ready
  client="$(one_row_in "$tmp/ps3-client.log" '^psc\|mode=ps3\|' "PS3's client record")"
  require_record "$client" psc mode state sentHex sentLen replyHex replyLen
  require_eq "$client" mode ps3 "the client mode is not ps3"
  require_eq "$client" state closed "the client connection did not close"
  require_nat "$client" PS3-client sentLen replyLen
  require_pos_nat "$client" sentLen "PS3 client"
  require_cross "$line" bodyRequestLen "$client" sentLen "the client's sent length is not the body's received length"
  require_cross "$line" bodyRequestHex "$client" sentHex "the client's sent bytes are not the body's received bytes"
  require_cross "$line" bodySentLen "$client" replyLen "the body's sent length is not the client's received length"
  require_cross "$line" bodySentHex "$client" replyHex "the body's sent bytes are not the client's received bytes"
  require_cross "$line" bodySentLen "$line" bodyRequestLen "the body did not echo the request length"
  require_cross "$line" bodySentHex "$line" bodyRequestHex "the body did not echo the request bytes"
  require_eq "$line" postReturn ok "a post-return operation on the caller's loop failed"
  require_eq "$line" rebindOutcome ok "the announced address could not be rebound after the call"
  require_rebind_same "$line" rebindAddress "$ann_host" "$ann_port" "PS3 rebind"
  require_eq "$line" error none "PS3 recorded an error"
  printf 'pinned-caller-owned-serve-contract|PS3|loopOwnerTid=%s|carrier1Tid=%s|bodyTid=%s|rebind=%s|carrierJoin=%s\n' \
    "$(field "$line" loopOwnerTid)" "$(field "$line" carrier1Tid)" \
    "$(field "$line" bodyEntryTid)" "$(field "$line" rebindOutcome)" "$(field "$line" carrierJoin)"
}

check_ps4() {
  local line client ann_host ann_port
  line="$(one_row '^ps4\|' "PS4's record")"
  require_record "$line" ps4 \
    loopOwnerTid callerTid announceCalls announceAddress \
    serveOutcome serveRefusal serveFailureKind serveFailureText \
    bodyRuns bodyEntryTid firstAwaitResult stoppingAtBodyReturn \
    bodyPendingWhileStopped serveReturnedBeforeBodyRelease bodyDoneAtServeReturn \
    stoppingAfter pendingAfter error
  require_nat "$line" PS4 loopOwnerTid callerTid announceCalls bodyRuns pendingAfter \
    bodyPendingWhileStopped serveReturnedBeforeBodyRelease bodyDoneAtServeReturn
  require_same "$line" loopOwnerTid callerTid "the loop owner is not the calling thread"
  require_eq "$line" announceCalls 1 "announce did not run exactly once"
  require_eq "$line" serveOutcome refused "the serve did not return a typed refusal after closed admission"
  require_eq "$line" serveRefusal stoppedLane "the serve did not report .stoppedLane"
  require_eq "$line" serveFailureKind - "the serve reported a failure rather than a refusal"
  require_eq "$line" bodyRuns 1 "the admitted body did not run exactly once"
  require_eq "$line" firstAwaitResult error "the first stop-aware leaf did not settle closed"
  require_eq "$line" stoppingAtBodyReturn 1 "the admitted body did not observe the stop before returning"
  require_eq "$line" bodyPendingWhileStopped 1 "the body was not pending after the stop"
  require_eq "$line" serveReturnedBeforeBodyRelease 0 "the serve returned before the body was released"
  require_eq "$line" bodyDoneAtServeReturn 1 "the body did not reach its terminal before the serve returned"
  require_eq "$line" stoppingAfter 1 "the executor did not remain stopping after the call returned"
  require_eq "$line" pendingAfter 0 "the route left a pending registration after returning"
  require_announce_matches_ready "$line" announceAddress ready
  client="$(one_row_in "$tmp/ps4-client.log" '^psc\|mode=ps4\|' "PS4's client record")"
  require_record "$client" psc mode first second third stopSeen secondDone servedSeen
  require_eq "$client" mode ps4 "the client mode is not ps4"
  require_eq "$client" stopSeen 1 "the client did not observe the stop handshake"
  require_eq "$client" secondDone 1 "the client did not write the second-done handshake"
  require_eq "$client" servedSeen 1 "the client did not observe the serve-return handshake"
  require_eq "$client" first closed "the admitted connection did not close"
  require_eq "$client" second closed "the after-stop connection was not closed without a body"
  require_eq "$client" third refused "the listener was still accepting after the serve returned"
  require_eq "$line" error none "PS4 recorded an error"
  printf 'pinned-caller-owned-serve-contract|PS4|serveRefusal=%s|bodyRuns=%s|pendingWhileStopped=%s|returnedBeforeRelease=%s|first=%s|second=%s|third=%s\n' \
    "$(field "$line" serveRefusal)" "$(field "$line" bodyRuns)" \
    "$(field "$line" bodyPendingWhileStopped)" \
    "$(field "$line" serveReturnedBeforeBodyRelease)" \
    "$(field "$client" first)" "$(field "$client" second)" "$(field "$client" third)"
}

check_ps5() {
  local line client_a client_raw ann_host ann_port
  line="$(one_row '^ps5\|' "PS5's record")"
  require_record "$line" ps5 \
    loopOwnerTid callerTid announceCalls announceAddress \
    serveOutcome serveRefusal serveFailureKind serveFailureText \
    bodyRuns bodyEntryTid bodyRequestHex bodyRequestLen \
    postReturn rebindOutcome rebindAddress \
    rawAnnounceCalls rawAnnounceAddress \
    rawServeOutcome rawServeRefusal rawServeFailureKind rawServeFailureText \
    rawBodyRuns rawBodyEntryTid error
  require_nat "$line" PS5 loopOwnerTid callerTid announceCalls bodyRuns bodyRequestLen \
    rawAnnounceCalls rawBodyRuns
  require_same "$line" loopOwnerTid callerTid "the loop owner is not the calling thread"
  require_eq "$line" announceCalls 1 "announce did not run exactly once"
  require_eq "$line" serveOutcome failed "the failing body did not return a failed result"
  require_eq "$line" serveRefusal - "the failing body returned a refusal"
  require_eq "$line" serveFailureKind userError "the body failure was not the typed userError"
  require_eq "$line" serveFailureText ps5-body-failure "the body failure payload was replaced or changed"
  require_eq "$line" bodyRuns 1 "the failing body did not run exactly once"
  require_same "$line" bodyEntryTid loopOwnerTid "the failing body did not run on the loop owner"
  require_eq "$line" postReturn ok "a post-return operation on the caller's loop failed"
  require_eq "$line" rebindOutcome ok "the announced address could not be rebound after the failed call"
  require_announce_matches_ready "$line" announceAddress ready
  require_rebind_same "$line" rebindAddress "$ann_host" "$ann_port" "PS5 rebind"
  require_eq "$line" rawAnnounceCalls 1 "the raw-throw arm announce did not run exactly once"
  require_announce_matches_ready "$line" rawAnnounceAddress readyRaw
  require_eq "$line" rawServeOutcome failed "the raw body throw was not reported as failed"
  require_eq "$line" rawServeRefusal - "the raw body throw returned a refusal"
  require_eq "$line" rawServeFailureKind userError "the raw body throw cause was not userError"
  require_eq "$line" rawServeFailureText ps5-raw-throw "the raw body throw payload was replaced or changed"
  require_eq "$line" rawBodyRuns 1 "the raw-throw body did not run exactly once"
  require_same "$line" rawBodyEntryTid loopOwnerTid "the raw-throw body did not run on the loop owner"
  client_a="$(one_row_in "$tmp/ps5a-client.log" '^psc\|mode=ps5a\|' "PS5's client record")"
  require_record "$client_a" psc mode first sentHex sentLen marker second
  require_eq "$client_a" mode ps5a "the client mode is not ps5a"
  require_eq "$client_a" marker 1 "the client did not observe the body failure marker"
  require_eq "$client_a" first closed "the failed connection did not close"
  require_allowed "$client_a" second closed refused "the second client connection was not refused or closed"
  require_nat "$client_a" PS5-client-a sentLen
  require_pos_nat "$client_a" sentLen "PS5 client"
  require_cross "$line" bodyRequestLen "$client_a" sentLen "the client's sent length is not the body's received length"
  require_cross "$line" bodyRequestHex "$client_a" sentHex "the client's sent bytes are not the body's received bytes"
  client_raw="$(one_row_in "$tmp/ps5raw-client.log" '^psc\|mode=ps5raw\|' "PS5's raw client record")"
  require_record "$client_raw" psc mode state replyLen eof
  require_eq "$client_raw" mode ps5raw "the raw client mode is not ps5raw"
  require_eq "$client_raw" state closed "the raw-throw connection did not close"
  require_eq "$client_raw" replyLen 0 "the raw-throw arm sent a reply"
  require_eq "$client_raw" eof 1 "the raw-throw client did not read to EOF"
  require_eq "$line" error none "PS5 recorded an error"
  printf 'pinned-caller-owned-serve-contract|PS5|serveFailure=%s:%s|rawFailure=%s:%s|bodyRuns=%s|rawBodyRuns=%s|rebind=%s\n' \
    "$(field "$line" serveFailureKind)" "$(field "$line" serveFailureText)" \
    "$(field "$line" rawServeFailureKind)" "$(field "$line" rawServeFailureText)" \
    "$(field "$line" bodyRuns)" "$(field "$line" rawBodyRuns)" "$(field "$line" rebindOutcome)"
}

check_ps6() {
  local line ctrl_host ctrl_port ref_host ref_port
  line="$(one_row '^ps6\|' "PS6's record")"
  require_record "$line" ps6 \
    loopOwnerTid callerTid \
    controlServeOutcome controlServeRefusal controlServeFailureKind controlServeFailureText \
    controlAnnounceCalls controlAnnounceAddress controlBodyRuns \
    controlPostReturn controlRebindOutcome controlRebindAddress \
    announceErrorKind announceErrorText refusalAnnounceAddress \
    refusalRebindOutcome refusalRebindAddress postReturn error
  require_nat "$line" PS6 loopOwnerTid callerTid controlAnnounceCalls controlBodyRuns
  require_same "$line" loopOwnerTid callerTid "the loop owner is not the calling thread"
  require_eq "$line" controlServeOutcome ok "the accepted control did not return ok"
  require_eq "$line" controlServeRefusal - "the accepted control returned a refusal"
  require_eq "$line" controlServeFailureKind - "the accepted control returned a failure"
  require_eq "$line" controlAnnounceCalls 1 "the accepted control did not announce once"
  require_eq "$line" controlBodyRuns 0 "the count-0 accepted control ran its body"
  parse_observable_addr "$(field "$line" controlAnnounceAddress)" ||
    assertion_failed "the control announced address does not parse: $addr_problem" "record: $line"
  ctrl_host="$addr_host"; ctrl_port="$addr_port"
  require_eq "$line" controlPostReturn ok "a post-return operation after the control failed"
  require_eq "$line" controlRebindOutcome ok "the control's announced address could not be rebound"
  require_rebind_same "$line" controlRebindAddress "$ctrl_host" "$ctrl_port" "PS6 control rebind"
  require_eq "$line" announceErrorKind userError "the announce failure was not the original userError"
  require_eq "$line" announceErrorText ps6-announce-refused "the announce failure text changed"
  parse_observable_addr "$(field "$line" refusalAnnounceAddress)" ||
    assertion_failed "the refusing announce's address does not parse: $addr_problem" "record: $line"
  ref_host="$addr_host"; ref_port="$addr_port"
  require_eq "$line" refusalRebindOutcome ok "the rolled-back listener's address could not be rebound"
  require_rebind_same "$line" refusalRebindAddress "$ref_host" "$ref_port" "PS6 refusal rebind"
  require_eq "$line" postReturn ok "a post-call operation on the caller's loop failed"
  require_eq "$line" error none "PS6 recorded an error"
  printf 'pinned-caller-owned-serve-contract|PS6|announceError=%s:%s|refusalRebind=%s|postReturn=%s\n' \
    "$(field "$line" announceErrorKind)" "$(field "$line" announceErrorText)" \
    "$(field "$line" refusalRebindOutcome)" "$(field "$line" postReturn)"
}

check_ps7() {
  local line ann_host ann_port
  line="$(one_row '^ps7\|' "PS7's record")"
  require_record "$line" ps7 \
    loopOwnerTid callerTid announceCalls announceAddress announceReturned \
    serveOutcome serveRefusal serveFailureKind serveFailureText \
    bodyRuns rebindOutcome rebindAddress stoppingAfter pendingAfter error
  require_nat "$line" PS7 loopOwnerTid callerTid announceCalls bodyRuns pendingAfter
  require_same "$line" loopOwnerTid callerTid "the loop owner is not the calling thread"
  require_eq "$line" announceCalls 1 "announce did not run exactly once"
  require_eq "$line" announceReturned 1 "announce did not return after stopping the executor"
  parse_observable_addr "$(field "$line" announceAddress)" ||
    assertion_failed "the bound address does not parse: $addr_problem" "record: $line"
  ann_host="$addr_host"; ann_port="$addr_port"
  require_eq "$line" serveOutcome refused "the post-bind root refusal did not return a typed refusal"
  require_eq "$line" serveRefusal stoppedLane "the post-bind root refusal did not report .stoppedLane"
  require_eq "$line" serveFailureKind - "the post-bind root refusal reported a failure"
  require_eq "$line" serveFailureText - "the post-bind root refusal reported failure text"
  require_eq "$line" bodyRuns 0 "the post-bind root refusal ran a body"
  require_eq "$line" rebindOutcome ok "the already-bound listener was not closed for rebinding"
  require_rebind_same "$line" rebindAddress "$ann_host" "$ann_port" "PS7 rebind"
  require_eq "$line" stoppingAfter 1 "the executor was not stopping after the call returned"
  require_eq "$line" pendingAfter 0 "the route left a pending registration after returning"
  require_eq "$line" error none "PS7 recorded an error"
  printf 'pinned-caller-owned-serve-contract|PS7|announce=%s|serveRefusal=%s|bodyRuns=%s|rebind=%s|stoppingAfter=%s\n' \
    "$(field "$line" announceReturned)" "$(field "$line" serveRefusal)" \
    "$(field "$line" bodyRuns)" "$(field "$line" rebindOutcome)" "$(field "$line" stoppingAfter)"
}

run_with_ready() {
  local log="$tmp/$scenario.log" port wrc
  out="$log"
  : >"$log"
  timeout "$watchdog" "$driver" "$scenario" >"$log" 2>&1 &
  driver_pid=$!
  wait_line_or_exit "$log" '^ps\|ready=127\.0\.0\.1:[0-9]+$' "$driver_pid"
  wrc=$?
  if [ "$wrc" -eq 2 ]; then
    cleanup_driver
    setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
  fi
  if [ "$wrc" -eq 0 ]; then
    port="$(sed -n 's/^ps|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
    [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
    case "$scenario" in
      PS1) run_client ps1 "$port" "$tmp/ps1-client.log" ;;
      PS2) run_client ps2 "$port" "$tmp/ps2-client.log" ;;
      PS3) run_client ps3 "$port" "$tmp/ps3-client.log" ;;
    esac
  fi
  finish_driver
}

run_ps4() {
  local log="$tmp/ps4.log" port wrc stop_flag="$tmp/ps4.stop" served_flag="$tmp/ps4.served" \
    second_done_flag="$tmp/ps4.seconddone"
  out="$log"
  : >"$log"
  timeout "$watchdog" "$driver" PS4 "$stop_flag" "$served_flag" "$second_done_flag" >"$log" 2>&1 &
  driver_pid=$!
  wait_line_or_exit "$log" '^ps\|ready=127\.0\.0\.1:[0-9]+$' "$driver_pid"
  wrc=$?
  if [ "$wrc" -eq 2 ]; then
    cleanup_driver
    setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
  fi
  if [ "$wrc" -eq 0 ]; then
    port="$(sed -n 's/^ps|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
    [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
    run_client ps4 "$port" "$tmp/ps4-client.log" "$stop_flag" "$served_flag" "$second_done_flag"
  fi
  finish_driver
}

run_ps5() {
  local log="$tmp/ps5.log" port rport wrc wrc2 fail_marker="$tmp/ps5-failed"
  out="$log"
  : >"$log"
  timeout "$watchdog" "$driver" PS5 "$fail_marker" >"$log" 2>&1 &
  driver_pid=$!
  wait_line_or_exit "$log" '^ps\|(ready|readyRaw)=127\.0\.0\.1:[0-9]+$' "$driver_pid"
  wrc=$?
  if [ "$wrc" -eq 2 ]; then
    cleanup_driver
    setup_error "the caller published no serving address" "$(tail -n 20 "$log")"
  fi
  if grep -Eq '^ps\|ready=127\.0\.0\.1:[0-9]+$' "$log"; then
    port="$(sed -n 's/^ps|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
    [ -n "$port" ] || setup_error "the ready address could not be read" "$(tail -n 20 "$log")"
    run_client ps5a "$port" "$tmp/ps5a-client.log" "$fail_marker"
  fi
  if ! grep -Eq '^ps\|readyRaw=127\.0\.0\.1:[0-9]+$' "$log"; then
    wait_line_or_exit "$log" '^ps\|readyRaw=127\.0\.0\.1:[0-9]+$' "$driver_pid"
    wrc2=$?
    if [ "$wrc2" -eq 2 ]; then
      cleanup_driver
      setup_error "the raw-throw arm published no ready address" "$(tail -n 20 "$log")"
    fi
  fi
  if grep -Eq '^ps\|readyRaw=127\.0\.0\.1:[0-9]+$' "$log"; then
    rport="$(sed -n 's/^ps|readyRaw=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
    [ -n "$rport" ] || setup_error "the raw-throw ready address could not be read" "$(tail -n 20 "$log")"
    run_client ps5raw "$rport" "$tmp/ps5raw-client.log"
  fi
  finish_driver
}

run_probe() {
  prepare_build
  probe_absent_source
  local arc=$? classification name missing=0 dline
  bounded_build lake env lean --load-dynlib="$loader" "$tmp/ProbeAbsent.lean" \
    >"$tmp/absent.log" 2>&1
  arc=$?
  if [ "$arc" -eq 0 ]; then
    classification=present
  else
    for name in \
      'LeanIn.Runtime.servePinned' \
      'LeanIn.Runtime.PinnedServeRefusal' \
      'LeanIn.Runtime.PinnedServeFailure' \
      'LeanIn.Runtime.PinnedServeRefusal.nonOwner' \
      'LeanIn.Runtime.PinnedServeRefusal.unregisteredThread' \
      'LeanIn.Runtime.PinnedServeRefusal.stoppedLane' \
      'LeanIn.Runtime.PinnedServeFailure.refused' \
      'LeanIn.Runtime.PinnedServeFailure.failed'; do
      grep -Eq "error\\(lean\\.unknown(Identifier|Constant)\\):.*${name//./\\.}" "$tmp/absent.log" ||
        missing=1
    done
    if [ "$missing" -eq 0 ]; then
      classification=new-surface
    else
      setup_error "the absence probe failed for a reason other than unknown new names" \
        "$(tail -n 40 "$tmp/absent.log")"
    fi
  fi
  printf 'psprobe|role=absence-evidence|classification=%s|probeExit=%s|names=LeanIn.Runtime.servePinned,LeanIn.Runtime.PinnedServeRefusal,LeanIn.Runtime.PinnedServeRefusal.nonOwner,LeanIn.Runtime.PinnedServeRefusal.unregisteredThread,LeanIn.Runtime.PinnedServeRefusal.stoppedLane,LeanIn.Runtime.PinnedServeFailure,LeanIn.Runtime.PinnedServeFailure.refused,LeanIn.Runtime.PinnedServeFailure.failed\n' \
    "$classification" "$arc"
  while IFS= read -r dline; do
    printf 'psprobe|absence-diagnostic|%s\n' "$dline"
  done < <(grep 'error(' "$tmp/absent.log" || true)
  local new_refusal new_failure new_route serve_shared conn_pinned join single group spawn
  new_refusal="$(grep -rnF 'PinnedServeRefusal' LeanIn/ | wc -l | tr -d ' ')"
  new_failure="$(grep -rnF 'PinnedServeFailure' LeanIn/ | wc -l | tr -d ' ')"
  new_route="$(grep -rnE 'Runtime\.servePinned([^A-Za-z0-9_]|$)' LeanIn/ | wc -l | tr -d ' ')"
  serve_shared="$(grep -rnF 'def serveShared' LeanIn/ | wc -l | tr -d ' ')"
  conn_pinned="$(grep -rnF 'def Conn.servePinned' LeanIn/ | wc -l | tr -d ' ')"
  join="$(grep -rnF 'def servePinnedJoin' LeanIn/ | wc -l | tr -d ' ')"
  single="$(grep -rnF 'def serveSingleOwner' LeanIn/ | wc -l | tr -d ' ')"
  group="$(grep -rnF 'def serveGroupCarriers ' LeanIn/ | wc -l | tr -d ' ')"
  spawn="$(grep -rnF 'def spawnCallerLane ' LeanIn/ | wc -l | tr -d ' ')"
  printf 'psprobe|role=search-absence|PinnedServeRefusal=%s|PinnedServeFailure=%s|RuntimeServePinned=%s\n' \
    "$new_refusal" "$new_failure" "$new_route"
  for count in "$serve_shared" "$conn_pinned" "$join" "$single" "$group" "$spawn"; do
    is_nat "$count" && [ "$count" -gt 0 ] ||
      setup_error "the search detector-validity control found no existing serving entry" \
        "serveShared=$serve_shared Conn.servePinned=$conn_pinned servePinnedJoin=$join serveSingleOwner=$single serveGroupCarriers=$group spawnCallerLane=$spawn"
  done
  printf 'psprobe|role=search-control|serveShared=%s|ConnServePinned=%s|servePinnedJoin=%s|serveSingleOwner=%s|serveGroupCarriers=%s|spawnCallerLane=%s\n' \
    "$serve_shared" "$conn_pinned" "$join" "$single" "$group" "$spawn"
  probe_control_source
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c \
    "$tmp/ProbeControl.c" <"$tmp/ProbeControl.lean" >"$tmp/probe-lean.log" 2>&1 ||
    setup_error "the detector-validity control caller did not compile" "$(tail -n 40 "$tmp/probe-lean.log")"
  [ -s "$tmp/ProbeControl.c" ] ||
    setup_error "the detector-validity control caller produced no C output"
  bounded_build lake env leanc -o "$tmp/probeControl" "$tmp/ProbeControl.c" "@$link" \
    >"$tmp/probe-link.log" 2>&1 ||
    setup_error "the detector-validity control caller did not link" "$(tail -n 30 "$tmp/probe-link.log")"
  [ -x "$tmp/probeControl" ] ||
    setup_error "the detector-validity control caller was not produced"
  timeout "$watchdog" "$tmp/probeControl" >"$tmp/probe-run.log" 2>&1
  local prc=$?
  [ "$prc" -ne 124 ] ||
    setup_error "the detector-validity control did not finish within ${watchdog}s" "$(tail -n 20 "$tmp/probe-run.log")"
  [ "$prc" -eq 0 ] ||
    setup_error "the detector-validity control caller exited $prc" "$(tail -n 20 "$tmp/probe-run.log")"
  local plines count port
  count="$(grep -c '^psprobe|role=detector-validity-control|' "$tmp/probe-run.log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the detector-validity control emitted $count records, expected 1" "$(cat "$tmp/probe-run.log")"
  plines="$(grep '^psprobe|role=detector-validity-control|' "$tmp/probe-run.log" | head -1)"
  record_is "${plines#psprobe|}" role result announced done ||
    setup_error "the detector-validity control record is malformed" "record: $plines"
  [ "$(field "$plines" role)" = detector-validity-control ] ||
    setup_error "the detector-validity control record has the wrong role" "record: $plines"
  [ "$(field "$plines" result)" = ok ] ||
    setup_error "the detector-validity control did not return ok" "record: $plines"
  port="$(field "$plines" announced)"
  is_nat "$port" && [ "$port" -gt 0 ] ||
    setup_error "the detector-validity control announced no numeric port" "record: $plines"
  [ "$(field "$plines" done)" = 1 ] ||
    setup_error "the detector-validity control did not finish" "record: $plines"
  printf 'psprobe|role=detector-validity-control|compile=ok|link=ok|run=ok|result=ok|announced=%s|done=1\n' "$port"
}

if [ "$scenario" = "PROBE" ]; then
  run_probe
  exit 0
fi

build_driver

case "$scenario" in
  PS1)
    run_with_ready
    check_ps1
    ;;
  PS2)
    run_with_ready
    check_ps2
    ;;
  PS3)
    run_with_ready
    check_ps3
    ;;
  PS4)
    run_ps4
    check_ps4
    ;;
  PS5)
    run_ps5
    check_ps5
    ;;
  PS6)
    run_plain
    check_ps6
    ;;
  PS7)
    run_plain
    check_ps7
    ;;
esac

#!/usr/bin/env bash
#
# Pinned-group teardown order contract. See tests/teardown-order-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/teardown-order-contract.sh TO1
#
# TO1 drives two separate caller processes against the public `Runtime.Io.stop` and `Sched.Executor.stop`
# operations on a route started through public `Runtime.serveGroupCarriers`. Each caller starts a fresh
# one-worker executor, a pinned group route at an ephemeral loopback address, and a pinned handler admitted by
# one same-host loopback client connection. After the handler prints its body-entered stage, the wrong-order
# caller calls `Runtime.Io.stop` while the executor is live and the pinned-group accept is parked, catches the
# refusal, reads the public `isStopping` predicate before recovery, and then stops the executor, awaits the
# route, and calls `Runtime.Io.stop` again; the supported-order caller calls `Sched.Executor.stop` and then
# `Runtime.Io.stop` and awaits the route. No remote service, model or live clock participates.
#
# Exit status: 0 both legs' Then hold; 1 the selected scenario's own Then does not hold (including a
# wrong-order caller that dies after the staged prerequisites without producing its refusal record, a wrong or
# missing field relation, or a supported-order caller that does not complete cleanly); 2 a setup error before
# the assertion (the controls executable did not build, the caller did not compile or link, the route published
# no address, the body-entered marker is absent, a record is absent, repeated or malformed, a field is absent,
# repeated, reordered, extra, empty or malformed, or the caller did not finish within the watchdog). A watchdog
# expiry is a setup error, never a check result.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_TEARDOWN_ORDER_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_TEARDOWN_ORDER_BUILD_WATCHDOG:-1800}"
readonly pinned_message="Runtime.Io.stop: an executor-owned carrier loop still has an active pinned-group listener or parked pinned-group accept and its owning executor has not stopped; stop the owning executor first with Sched.Executor.stop (or Carriers.stop), then call Runtime.Io.stop; pinned-group teardown order: executor.stop then Io.stop"

case "$scenario" in
  TO1) ;;
  *)
    printf 'setup error: usage: %s TO1\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'teardown-order-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'teardown-order-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a strictly parsed `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver=""
caller_pid=""
caller_rc=0

cleanup_caller() {
  if [ -n "$caller_pid" ] && kill -0 "$caller_pid" 2>/dev/null; then
    kill "$caller_pid" 2>/dev/null || true
    wait "$caller_pid" 2>/dev/null || true
  fi
  caller_pid=""
}
trap 'cleanup_caller; rm -rf "$tmp"' EXIT

caller_source() {
  cat >"$tmp/TeardownOrderContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the flag and
wakes every waiter under the lock the waiter re-checks it under, so no signal is missed. -/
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

/-- The payload of an `IO.Error`, read from its own constructor rather than through `toString`, so the record
carries the message the caught error raised. -/
private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def errorKind (e : IO.Error) : String :=
  match e with
  | .userError _ => "userError"
  | _            => "other"

private def boolText (b : Bool) : String := if b then "1" else "0"

/-- A single-line record value: `|` and newlines are replaced by `/`, and an empty text is `-`. -/
private def recordText (text : String) : String :=
  let flat := ((text.replace "|" "/").replace "\n" "/").replace "\r" "/"
  if flat.isEmpty then "-" else flat

/-- The one-shot announcement the route publishes its first bound address through. -/
private structure Ready where
  cell : Std.Mutex (Option String)
  ev   : Event

private def Ready.new : IO Ready := do
  return { cell := ← Std.Mutex.new (none : Option String), ev := ← Event.new }

private def Ready.announce (r : Ready) : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit :=
  fun addr _ => do
    r.cell.atomically do set (some (addrText addr))
    Event.signal r.ev

private def Ready.address (r : Ready) : IO String := do
  Event.wait r.ev
  match ← r.cell.atomically do pure (← get) with
  | some addr => pure addr
  | none =>
      throw (IO.userError "teardown-order-contract: the route published no address")

/-- The pinned handler: report the body-entered stage on the connection's owner, flush, signal the one-shot
body-entered event, and return. The body runs on the carrier's pinned lane only after the accept loop has
enqueued the body and re-parked the next pinned accept, so the stage is reported with the next accept parked. -/
private def stagedBody (entered : Event) : Runtime.PinnedConn → Runtime.Pinned Unit :=
  fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      say "to|stage=body|entered=1"
      entered.signal
      resume (.value ()))
    pure ()

private def legRecord (leg outcome kind message : String) (stopping : Bool)
    (cleanup route : String) : String :=
  "to|scenario=TO1" ++
    s!"|leg={leg}|outcome={outcome}|kind={kind}|message={message}|stoppingAfter={boolText stopping}|cleanup={cleanup}|route={route}"


/-- The caught outcome of one measured call: outcome, kind and message text from the error's own value. -/
private def measured (outcome? : Except IO.Error Unit) : String × String × String :=
  match outcome? with
  | .ok () => ("returned", "none", "-")
  | .error err =>
      ("refused", errorKind err, recordText (errorText err))

/-- Wrong-order leg: call public `Runtime.Io.stop` from the main thread while the executor is live and not
stopping and the pinned-group accept is parked; catch the outcome, read public `isStopping` before recovery,
then stop the executor, await the route task and call `Runtime.Io.stop` again. -/
private def runWrong : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let ready ← Ready.new
  let entered ← Event.new
  let server ← IO.asTask
    (Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1 (Runtime.loopback 0) none true
      (Ready.announce ready) (stagedBody entered))
    _root_.Task.Priority.dedicated
  say s!"to|ready={← Ready.address ready}"
  Event.wait entered
  let outcome? : Except IO.Error Unit ←
    try
      Runtime.Io.stop
      pure (.ok ())
    catch err => pure (.error err)
  let stoppingBefore ← e.isStopping
  let (outcome, kind, message) := measured outcome?
  let stopOk ←
    try
      e.stop
      pure true
    catch _ => pure false
  let route ←
    try
      let _ ← IO.wait server
      pure "returned"
    catch _ => pure "raised"
  let ioOk ←
    try
      Runtime.Io.stop
      pure true
    catch _ => pure false
  let cleanup := if stopOk && ioOk then "ok" else "failed"
  say (legRecord "wrong" outcome kind message stoppingBefore cleanup route)
  return 0

/-- Supported-order leg: on the same shape after the body-entered stage, call public `Sched.Executor.stop`
and then public `Runtime.Io.stop`, read public `isStopping`, and await the route task. -/
private def runSupported : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let ready ← Ready.new
  let entered ← Event.new
  let server ← IO.asTask
    (Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1 (Runtime.loopback 0) none true
      (Ready.announce ready) (stagedBody entered))
    _root_.Task.Priority.dedicated
  say s!"to|ready={← Ready.address ready}"
  Event.wait entered
  let outcome? : Except IO.Error Unit ←
    try
      e.stop
      Runtime.Io.stop
      pure (.ok ())
    catch err => pure (.error err)
  let stopping ← e.isStopping
  let (outcome, kind, message) :=
    match outcome? with
    | .ok () => ("clean", "none", "-")
    | .error err => ("refused", errorKind err, recordText (errorText err))
  let route ←
    try
      let _ ← IO.wait server
      pure "returned"
    catch _ => pure "raised"
  say (legRecord "supported" outcome kind message stopping "none" route)
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "wrong" :: _ => runWrong
  | "supported" :: _ => runSupported
  | _ =>
      say "to|usage=wrong|supported"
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
    Runtime/Time Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  caller_source
  bounded_build lake env lean --stdin -c "$tmp/TeardownOrderContract.c" \
    <"$tmp/TeardownOrderContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/TeardownOrderContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/teardownOrder" "$tmp/TeardownOrderContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/teardownOrder" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/teardownOrder"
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

# client_run <port> <out> — one loopback connection, made once and closed. The scenarios read nothing from the
# peer: the connection is what admits the handler, and the peer only supplies the socket the route accepts.
client_run() {
  local port="$1" out="$2"
  if ! timeout 60 python3 - "$port" >"$out" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])

sock = socket.create_connection(("127.0.0.1", port), timeout=30)
try:
    print("client|connected=1")
finally:
    sock.close()
PY
  then
    setup_error "the loopback client did not connect" "$(tail -n 20 "$out")"
  fi
  grep -q '^client|connected=1$' "$out" ||
    setup_error "the loopback client produced no connection record" "$(cat "$out")"
}

start_caller() {
  local leg="$1" out="$2" err="$3"
  : >"$out"
  : >"$err"
  timeout "$watchdog" "$driver" "$leg" >"$out" 2>"$err" &
  caller_pid=$!
}

ready_port() {
  local out="$1" err="$2" leg="$3" wrc port
  wait_for_line "$out" '^to\|ready=127\.0\.0\.1:[0-9]+$' "$caller_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_caller
    if [ "$wrc" -eq 2 ]; then
      setup_error "$leg: the caller did not publish a ready address" "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
    fi
    setup_error "$leg: the caller exited before publishing a ready address" "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
  fi
  port="$(sed -n 's/^to|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$out" | head -1)"
  [ -n "$port" ] || setup_error "$leg: the ready address could not be read" "$(tail -n 20 "$out")"
  printf '%s' "$port"
}

wait_stage() {
  local out="$1" err="$2" leg="$3" wrc
  wait_for_line "$out" '^to\|stage=body\|entered=1$' "$caller_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_caller
    if [ "$wrc" -eq 2 ]; then
      setup_error "$leg: the caller did not report the body-entered stage" "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
    fi
    setup_error "$leg: the caller exited before reporting the body-entered stage" "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
  fi
}

wait_caller() {
  wait "$caller_pid"
  caller_rc=$?
  caller_pid=""
}

# check_frames <leg> <out> — require exactly one well-formed ready line and one well-formed stage line, and no
# unexpected or malformed `to|` line. Any violation is a setup condition, not a check result.
check_frames() {
  local leg="$1" out="$2"
  local ready_total ready_valid stage_total stage_valid unknown
  ready_total="$(grep -cE '^to\|ready=' "$out" || true)"
  ready_valid="$(grep -cE '^to\|ready=127\.0\.0\.1:[0-9]+$' "$out" || true)"
  [ "$ready_total" -eq "$ready_valid" ] ||
    setup_error "$leg: malformed ready line in caller output" "$(grep -E '^to\|ready=' "$out" | head -3)"
  [ "$ready_total" -eq 1 ] ||
    setup_error "$leg: the caller produced $ready_total ready lines, expected exactly one" "$(tail -n 20 "$out")"
  stage_total="$(grep -cE '^to\|stage=' "$out" || true)"
  stage_valid="$(grep -cE '^to\|stage=body\|entered=1$' "$out" || true)"
  [ "$stage_total" -eq "$stage_valid" ] ||
    setup_error "$leg: malformed stage line in caller output" "$(grep -E '^to\|stage=' "$out" | head -3)"
  [ "$stage_total" -eq 1 ] ||
    setup_error "$leg: the caller produced $stage_total stage lines, expected exactly one" "$(tail -n 20 "$out")"
  unknown="$(grep -E '^to\|' "$out" | grep -Ev '^to\|(ready=|stage=|scenario=)' || true)"
  [ -z "$unknown" ] ||
    setup_error "$leg: unexpected or malformed to| line in caller output" "$unknown"
}

# parse_record <line> <leg> — strict field-order parser for one scenario record: exactly nine `|`-separated
# segments, the leading `to` tag, `scenario=TO1`, and the seven named fields in their fixed order with nonempty
# values and grammar values. Absent, repeated, reordered, extra, empty or malformed fields are setup errors.
parse_record() {
  local line="$1" leg="$2"
  local -a segs
  IFS='|' read -r -a segs <<<"$line"
  [ "${#segs[@]}" -eq 9 ] ||
    setup_error "$leg: record has ${#segs[@]} pipe-separated segments, expected 9 in fixed order" "record: $line"
  [ "${segs[0]}" = "to" ] ||
    setup_error "$leg: record does not start with the to tag" "record: $line"
  [ "${segs[1]}" = "scenario=TO1" ] ||
    setup_error "$leg: record second segment is not scenario=TO1" "record: $line"
  local -a keys=(leg outcome kind message stoppingAfter cleanup route)
  local i key seg val
  for i in 0 1 2 3 4 5 6; do
    key="${keys[$i]}"
    seg="${segs[$((i + 2))]}"
    case "$seg" in
      "$key="*) ;;
      *) setup_error "$leg: record segment $((i + 3)) is not the expected '$key=' field in fixed order" "record: $line" ;;
    esac
    val="${seg#"$key="}"
    [ -n "$val" ] || setup_error "$leg: record field '$key' is empty" "record: $line"
  done
  case "$(field "$line" leg)" in
    wrong | supported) ;;
    *) setup_error "$leg: record leg field is neither wrong nor supported" "record: $line" ;;
  esac
  case "$(field "$line" outcome)" in
    refused | returned | clean) ;;
    *) setup_error "$leg: record outcome field is not refused, returned or clean" "record: $line" ;;
  esac
  case "$(field "$line" kind)" in
    userError | other | none) ;;
    *) setup_error "$leg: record kind field is not userError, other or none" "record: $line" ;;
  esac
  case "$(field "$line" stoppingAfter)" in
    0 | 1) ;;
    *) setup_error "$leg: record stoppingAfter field is not 0 or 1" "record: $line" ;;
  esac
  case "$(field "$line" cleanup)" in
    ok | failed | none) ;;
    *) setup_error "$leg: record cleanup field is not ok, failed or none" "record: $line" ;;
  esac
  case "$(field "$line" route)" in
    returned | raised) ;;
    *) setup_error "$leg: record route field is not returned or raised" "record: $line" ;;
  esac
}

require_field() {
  local leg="$1" line="$2" key="$3" expected="$4" got
  got="$(field "$line" "$key")"
  [ "$got" = "$expected" ] ||
    assertion_failed "$leg: record field '$key' is '$got', expected '$expected'" "record: $line"
}

require_clause() {
  local line="$1" needle="$2" label="$3" msg
  msg="$(field "$line" message)"
  case "$msg" in
    *"$needle"*) ;;
    *) assertion_failed "the wrong leg message field lacks the $label clause '$needle'" "message: $msg" "record: $line" ;;
  esac
}

check_wrong() {
  local line="$1" msg
  require_field wrong "$line" leg wrong
  require_field wrong "$line" outcome refused
  require_field wrong "$line" kind userError
  msg="$(field "$line" message)"
  [ "$msg" = "$pinned_message" ] ||
    assertion_failed "the wrong leg message field does not equal the fixed teardown-order message" \
      "got: $msg" "expected: $pinned_message" "record: $line"
  require_clause "$line" "Runtime.Io.stop" "operation"
  require_clause "$line" "executor-owned carrier loop" "state"
  require_clause "$line" "active pinned-group listener or parked pinned-group accept" "state"
  require_clause "$line" "owning executor has not stopped" "state"
  require_clause "$line" "Sched.Executor.stop" "remedy"
  require_clause "$line" "Carriers.stop" "remedy"
  require_clause "$line" "then call Runtime.Io.stop" "remedy"
  require_clause "$line" "executor.stop then Io.stop" "remedy"
  require_field wrong "$line" stoppingAfter 0
  require_field wrong "$line" cleanup ok
  require_field wrong "$line" route returned
}

check_supported() {
  local line="$1"
  require_field supported "$line" leg supported
  require_field supported "$line" outcome clean
  require_field supported "$line" kind none
  require_field supported "$line" message -
  require_field supported "$line" stoppingAfter 1
  require_field supported "$line" cleanup none
  require_field supported "$line" route returned
}

run_wrong() {
  local out="$tmp/wrong.out" err="$tmp/wrong.err" port rc count line
  start_caller wrong "$out" "$err"
  port="$(ready_port "$out" "$err" wrong)"
  client_run "$port" "$tmp/wrong-client.log"
  wait_stage "$out" "$err" wrong
  wait_caller
  rc="$caller_rc"
  [ "$rc" -ne 124 ] ||
    setup_error "the wrong leg caller did not finish within ${watchdog}s" "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
  check_frames wrong "$out"
  if [ "$rc" -ne 0 ]; then
    assertion_failed "the wrong leg caller exited $rc after the body-entered stage instead of returning from Runtime.Io.stop with the refusal record the Then reads" \
      "exit: $rc" "stderr: $(cat "$err")" "stdout: $(tail -n 20 "$out")"
  fi
  if [ -s "$err" ]; then
    assertion_failed "the wrong leg caller wrote to stderr on a completed run" "$(cat "$err")"
  fi
  count="$(grep -cE '^to\|scenario=' "$out" || true)"
  if [ "$count" -eq 0 ]; then
    assertion_failed "the wrong leg caller exited 0 after the body-entered stage without the refusal scenario record the Then reads" \
      "$(tail -n 20 "$out")"
  fi
  [ "$count" -eq 1 ] ||
    setup_error "the wrong leg caller produced $count scenario records, expected exactly one" "$(tail -n 20 "$out")"
  line="$(grep -E '^to\|scenario=' "$out" | head -1)"
  parse_record "$line" wrong
  check_wrong "$line"
  printf '%s\n' "$line"
}

run_supported() {
  local out="$tmp/supported.out" err="$tmp/supported.err" port rc count line
  start_caller supported "$out" "$err"
  port="$(ready_port "$out" "$err" supported)"
  client_run "$port" "$tmp/supported-client.log"
  wait_stage "$out" "$err" supported
  wait_caller
  rc="$caller_rc"
  [ "$rc" -ne 124 ] ||
    setup_error "the supported leg caller did not finish within ${watchdog}s" "$(tail -n 20 "$out")" "$(tail -n 20 "$err")"
  check_frames supported "$out"
  if [ "$rc" -ne 0 ]; then
    assertion_failed "the supported leg caller exited $rc after the body-entered stage instead of completing cleanly with exit 0" \
      "exit: $rc" "stderr: $(cat "$err")" "stdout: $(tail -n 20 "$out")"
  fi
  if [ -s "$err" ]; then
    assertion_failed "the supported leg caller wrote to stderr; the supported order must complete with empty stderr" \
      "$(cat "$err")"
  fi
  count="$(grep -cE '^to\|scenario=' "$out" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the supported leg caller produced $count scenario records, expected exactly one" "$(tail -n 20 "$out")"
  line="$(grep -E '^to\|scenario=' "$out" | head -1)"
  parse_record "$line" supported
  check_supported "$line"
  printf '%s\n' "$line"
}

build_driver

case "$scenario" in
  TO1)
    run_supported
    run_wrong
    ;;
esac

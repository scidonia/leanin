#!/usr/bin/env bash
#
# Group carrier wait-failure contract. See tests/group-listener-lifetime-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/group-listener-lifetime-contract.sh F5G1
#   nix develop -c bash tests/group-listener-lifetime-contract.sh F5G2
#   nix develop -c bash tests/group-listener-lifetime-contract.sh F5G3
#   nix develop -c bash tests/group-listener-lifetime-contract.sh F5G4
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold (in the
# no-result scenarios F5G3/F5G4, a caller that dies before printing its scenario record); 2 a setup error before
# the assertion (the controls executable did not build, the caller did not compile or link, a raw-exit caller or
# a caller that exited 0 left no complete record, the route published no address for the caller to act on, the
# handler marker is absent, the observed outer error is not the raw-exit scenario's own sentinel, or the caller
# did not finish within the watchdog).
#
# Each scenario compiles a temporary native caller against this checkout's build output. The caller starts the
# public group route on one carrier at an ephemeral loopback address. The raw-exit scenarios admit their handler
# through one loopback client, which is the only peer; the no-result scenarios connect no client and stop the
# executor themselves after the route announces. No remote service, model or live clock participates.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_GROUP_LIFETIME_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_GROUP_LIFETIME_BUILD_WATCHDOG:-1800}"
readonly f5g1_sentinel="F5G1_RAW_EXIT"
readonly f5g2_sentinel="F5G2_RAW_EXIT"

case "$scenario" in
  F5G1 | F5G2 | F5G3 | F5G4) ;;
  *)
    printf 'setup error: usage: %s F5G1|F5G2|F5G3|F5G4\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'group-listener-lifetime-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'group-listener-lifetime-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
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

helper_source() {
  cat >"$tmp/GroupLifetimeContract.lean" <<'LEAN'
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
carries the message the handler raised and the comparison is with the same `IO.Error`. -/
private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def boolText (b : Bool) : String := if b then "1" else "0"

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
      throw (IO.userError "group-listener-lifetime-contract: the route published no address")

/-- Observe the route task's completion. `IO.asTask` captures the task's failure as the value's outer
`Except`, so a raised outer error is kept apart from the value the route returned: `ok` is the returned pair
and `error` is the route raising, and a caller can never read a raised exit as a returned pair. -/
private def observeRoute {cap : Nat}
    (t : _root_.Task (Except IO.Error (Runtime.Carriers cap × Except IO.Error Unit))) :
    IO (Except IO.Error (Runtime.Carriers cap × Except IO.Error Unit)) := do
  IO.wait t

/-- The handler-field prefix a record carries: the raw-exit scenarios ran a handler and report whether it was
entered; the no-result scenarios run none and carry no such field. -/
private def markerField : Option Bool → String
  | some b => s!"handlerReached={boolText b}|"
  | none   => ""

/-- The record for a route task that returned. `carriers` is the pair's first component and `outcome` its
second, so both are read from the returned value rather than reconstructed. -/
private def returnedRecord {cap : Nat} (name : String) (marker : Option Bool)
    (carriers : Runtime.Carriers cap) (outcome : Except IO.Error Unit) : String :=
  let inner :=
    match outcome with
    | .ok ()     => "ok"
    | .error err => s!"error|innerText={errorText err}"
  s!"gl|scenario={name}|{markerField marker}outer=returned|carriers={carriers.count}|inner={inner}"

/-- The record for a route task that raised: the handler field, when there was a handler, and the raised
error, with no carrier count and no inner outcome, because the route returned no pair to read them from. -/
private def raisedRecord (name : String) (marker : Option Bool) (err : IO.Error) : String :=
  s!"gl|scenario={name}|{markerField marker}outer=raised|errorText={errorText err}"

private def f5g1Sentinel : String := "F5G1_RAW_EXIT"
private def f5g2Sentinel : String := "F5G2_RAW_EXIT"

/-- F5G1: the public pinned group route returns its existing pair when the handler raises a raw exception.
The handler reaches `PinnedConn.awaitLeaf`, records that it was entered, and throws the raw sentinel from the
registration without resuming; the route is started on its own task so its outer completion is observed
separately from the pair it returns. -/
private def runF5G1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let reached ← Std.Mutex.new (false : Bool)
  let ready ← Ready.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _resume => do
      reached.atomically do set true
      throw (IO.userError f5g1Sentinel))
    pure ()
  let server ← IO.asTask
    (Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1 (Runtime.loopback 0) (some 1) true
      (Ready.announce ready) body)
    _root_.Task.Priority.dedicated
  say s!"gl|ready={← Ready.address ready}"
  let outer ← observeRoute server
  let marker ← reached.atomically do pure (← get)
  match outer with
  | .ok (carriers, outcome) => say (returnedRecord "F5G1" (some marker) carriers outcome)
  | .error err => say (raisedRecord "F5G1" (some marker) err)
  return 0

/-- F5G2: the public shared group route returns its existing pair when the body raises a raw exception. The
body is `Shared.ofEAsync (Task.EAsync.ofAsync (Task.Async.ofIO act))`, and `act` records that it ran and then
throws the raw sentinel instead of returning an `Except.error` value. -/
private def runF5G2 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let reached ← Std.Mutex.new (false : Bool)
  let ready ← Ready.new
  let act : IO Unit := do
    reached.atomically do set true
    throw (IO.userError f5g2Sentinel)
  let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun _ =>
    Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act))
  let server ← IO.asTask
    (Runtime.serveGroupCarriersShared e (← Runtime.Hooks.new) 1 (Runtime.loopback 0) (some 1) true
      (Ready.announce ready) body)
    _root_.Task.Priority.dedicated
  say s!"gl|ready={← Ready.address ready}"
  let outer ← observeRoute server
  let marker ← reached.atomically do pure (← get)
  match outer with
  | .ok (carriers, outcome) => say (returnedRecord "F5G2" (some marker) carriers outcome)
  | .error err => say (raisedRecord "F5G2" (some marker) err)
  return 0

/-- F5G3: the public pinned group route returns its existing pair when its carrier stops without recording a
result. No client is connected: after the route announces its bound address, the caller stops the executor
through the public `Sched.Executor.stop`, and the parked accept loop ends without a served program result. -/
private def runF5G3 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let ready ← Ready.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun _ => pure ()
  let server ← IO.asTask
    (Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1 (Runtime.loopback 0) (some 1) true
      (Ready.announce ready) body)
    _root_.Task.Priority.dedicated
  say s!"gl|ready={← Ready.address ready}"
  e.stop
  let outer ← observeRoute server
  match outer with
  | .ok (carriers, outcome) => say (returnedRecord "F5G3" none carriers outcome)
  | .error err => say (raisedRecord "F5G3" none err)
  return 0

/-- F5G4: the public shared group route returns its existing pair when its carrier stops without recording a
result, through the same announcement-then-stop sequence as F5G3. -/
private def runF5G4 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let ready ← Ready.new
  let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun _ => pure (.ok ())
  let server ← IO.asTask
    (Runtime.serveGroupCarriersShared e (← Runtime.Hooks.new) 1 (Runtime.loopback 0) (some 1) true
      (Ready.announce ready) body)
    _root_.Task.Priority.dedicated
  say s!"gl|ready={← Ready.address ready}"
  e.stop
  let outer ← observeRoute server
  match outer with
  | .ok (carriers, outcome) => say (returnedRecord "F5G4" none carriers outcome)
  | .error err => say (raisedRecord "F5G4" none err)
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "F5G1" :: _ => runF5G1
  | "F5G2" :: _ => runF5G2
  | "F5G3" :: _ => runF5G3
  | "F5G4" :: _ => runF5G4
  | _ =>
      say "gl|usage=F5G1|F5G2|F5G3|F5G4"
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
  helper_source
  bounded_build lake env lean --stdin -c "$tmp/GroupLifetimeContract.c" \
    <"$tmp/GroupLifetimeContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/GroupLifetimeContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/groupLifetime" "$tmp/GroupLifetimeContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/groupLifetime" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/groupLifetime"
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

start_scenario() {
  local name="$1" log="$2"
  : >"$log"
  timeout "$watchdog" "$driver" "$name" >"$log" 2>&1 &
  helper_pid=$!
}

ready_port() {
  local log="$1" wrc port
  wait_for_line "$log" '^gl\|ready=127\.0\.0\.1:[0-9]+$' "$helper_pid"
  wrc=$?
  if [ "$wrc" -ne 0 ]; then
    cleanup_helper
    if [ "$wrc" -eq 2 ]; then
      setup_error "the caller did not publish a ready address" "$(tail -n 20 "$log")"
    fi
    setup_error "the caller exited before publishing a ready address" "$(tail -n 20 "$log")"
  fi
  port="$(sed -n 's/^gl|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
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

# finish_no_result_scenario <log> <name> — the no-result scenarios have no returned pair to read a carrier
# count or an inner .error from, so a caller that dies before printing its scenario record is the scenario's own
# Then failing: the record the Then reads is absent. The watchdog expiry remains a setup error.
finish_no_result_scenario() {
  local log="$1" name="$2" rc ready panic
  wait "$helper_pid"
  rc=$?
  helper_pid=""
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  if [ "$rc" -ne 0 ]; then
    ready="$(grep '^gl|ready=' "$log" | head -1)"
    [ -n "$ready" ] || ready="(no ready line)"
    panic="$(grep -m1 'INTERNAL PANIC' "$log" || true)"
    [ -n "$panic" ] || panic="(no INTERNAL PANIC line)"
    assertion_failed "the $name caller exited $rc before producing the gl|scenario=$name| record the Then reads: there is no returned pair to read a carrier count or an inner .error from" \
      "ready: $ready" \
      "panic: $panic"
  fi
}

scenario_record() {
  local log="$1" name="$2" count line
  count="$(grep -c "^gl|scenario=$name|" "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the $name caller did not produce exactly one record (found $count)" "$(tail -n 20 "$log")"
  line="$(grep "^gl|scenario=$name|" "$log" | head -1)"
  printf '%s' "$line"
}

# require_outer_field <record> <name> — the record names how the route task completed; anything else is a
# malformed record, which is a setup defect rather than a scenario result.
require_outer_field() {
  local line="$1" name="$2"
  case "$(field "$line" outer)" in
    returned | raised) ;;
    *)
      setup_error "the $name record's outer field is not returned|raised" "record: $line"
      ;;
  esac
}

# require_staged <record> <name> <sentinel> — the handler ran and its raw exit is the error under observation.
# Both are prerequisites of the assertion, so an absent marker or a different raised error is a setup failure.
require_staged() {
  local line="$1" name="$2" sentinel="$3"
  case "$(field "$line" handlerReached)" in
    0 | 1) ;;
    *)
      setup_error "the $name record's handlerReached field is not 0|1" "record: $line"
      ;;
  esac
  [ "$(field "$line" handlerReached)" = "1" ] ||
    setup_error "the handler never reached its raw exit; the scenario was not staged" "record: $line"
  require_outer_field "$line" "$name"
  if [ "$(field "$line" outer)" = "raised" ]; then
    [ "$(field "$line" errorText)" = "$sentinel" ] ||
      setup_error "the route raised '$(field "$line" errorText)', not the raw handler exit '$sentinel'; the raw exit was not staged" \
        "record: $line"
  fi
}

# require_returned_error_pair <record> — the Then itself: a normal outer return of the existing pair, one
# carrier, and an inner `.error`. A raised outer error never reaches this. The returned error's identity is not
# asserted: cleanup or teardown may replace the failure the route was reporting.
require_returned_error_pair() {
  local line="$1"
  [ "$(field "$line" outer)" = "returned" ] ||
    assertion_failed "the public route raised '$(field "$line" errorText)' instead of returning its (Carriers, Except IO.Error Unit) pair: there is no returned pair to carry a carrier count or an inner .error" \
      "record: $line"
  is_nat "$(field "$line" carriers)" ||
    setup_error "the returned pair's carrier count field is not decimal" "record: $line"
  [ "$(field "$line" carriers)" = "1" ] ||
    assertion_failed "the returned pair reports $(field "$line" carriers) carrier(s), not 1" "record: $line"
  [ "$(field "$line" inner)" = "error" ] ||
    assertion_failed "the returned pair's outcome is '$(field "$line" inner)', not an inner .error" \
      "record: $line"
}

check_f5g1() {
  local log="$1" line
  line="$(scenario_record "$log" F5G1)"
  require_staged "$line" F5G1 "$f5g1_sentinel"
  require_returned_error_pair "$line"
  printf 'group-listener-lifetime-contract|F5G1|handlerReached=1|outer=returned|carriers=%s|inner=error\n' \
    "$(field "$line" carriers)"
}

check_f5g2() {
  local log="$1" line
  line="$(scenario_record "$log" F5G2)"
  require_staged "$line" F5G2 "$f5g2_sentinel"
  require_returned_error_pair "$line"
  printf 'group-listener-lifetime-contract|F5G2|handlerReached=1|outer=returned|carriers=%s|inner=error\n' \
    "$(field "$line" carriers)"
}

check_f5g3() {
  local log="$1" line
  line="$(scenario_record "$log" F5G3)"
  require_outer_field "$line" F5G3
  require_returned_error_pair "$line"
  printf 'group-listener-lifetime-contract|F5G3|outer=returned|carriers=%s|inner=error\n' \
    "$(field "$line" carriers)"
}

check_f5g4() {
  local log="$1" line
  line="$(scenario_record "$log" F5G4)"
  require_outer_field "$line" F5G4
  require_returned_error_pair "$line"
  printf 'group-listener-lifetime-contract|F5G4|outer=returned|carriers=%s|inner=error\n' \
    "$(field "$line" carriers)"
}

run_f5g1() {
  local log="$tmp/f5g1.log" port
  start_scenario F5G1 "$log"
  port="$(ready_port "$log")"
  client_run "$port" "$tmp/f5g1-client.log"
  finish_scenario "$log"
  check_f5g1 "$log"
}

run_f5g2() {
  local log="$tmp/f5g2.log" port
  start_scenario F5G2 "$log"
  port="$(ready_port "$log")"
  client_run "$port" "$tmp/f5g2-client.log"
  finish_scenario "$log"
  check_f5g2 "$log"
}

# The no-result scenarios need no client: the caller stops the executor itself after the announcement, so the
# shell only starts the caller and waits for it to finish.
run_f5g3() {
  local log="$tmp/f5g3.log"
  start_scenario F5G3 "$log"
  finish_no_result_scenario "$log" F5G3
  check_f5g3 "$log"
}

run_f5g4() {
  local log="$tmp/f5g4.log"
  start_scenario F5G4 "$log"
  finish_no_result_scenario "$log" F5G4
  check_f5g4 "$log"
}

build_driver

case "$scenario" in
  F5G1) run_f5g1 ;;
  F5G2) run_f5g2 ;;
  F5G3) run_f5g3 ;;
  F5G4) run_f5g4 ;;
esac

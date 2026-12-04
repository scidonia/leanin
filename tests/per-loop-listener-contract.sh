#!/usr/bin/env bash
#
# Per-loop listener contract. See tests/per-loop-listener-contract.md.
#
# The actor is the existing `server` executable plus loopback HTTP clients. PL1 and PL3 select the explicit
# group route with `LEANIN_PER_LOOP_LISTENERS=reuseport`; PL2 forces the single-acceptor fallback with
# `LEANIN_PER_LOOP_LISTENERS=handoff`. Every scenario starts `server 0 workers=2 count=64 test-clock`, reads
# the announced ephemeral loopback port, opens 64 connections (one distinct source port and one distinct
# target `/plN/<i>` per connection), sends all requests, and reads every reply. The run then reports one
# `perLoop|route=<route>` record, one handler record per request with that connection's `acceptedLoop`, and
# one `loopObservation` row per returned carrier loop. The fixture binds each request's target to the same
# record's `acceptedLoop`, binds those values to the loop owners reported for workers 0 and 1, and requires
# both loops to be represented.
#
# PL1 requires the reuseport route and both loops represented by per-connection records. PL2 requires the
# handoff route and both target loops represented, so at least one connection's record names a loop other than
# the sole acceptor's loop. PL3 requires the same two-loop record relation on the reuseport route first, then
# a clean finite group shutdown: status 0 after the last exchange, both returned loop rows, an in-service bind
# control that must find the port held, and a post-exit bind that must find it free. PL3 observes a full-group
# close followed by process exit; it does not exercise a mid-service per-loop closure.
#
# The record detector is exercised in the same invocation on a well-formed pair of loop rows and request
# records and on near misses it must reject: one loop only, a repeated request ID, an acceptedLoop that is not a
# reported owner, a request record without acceptedLoop, a route record for the other route, and a single
# loop row. The ordinary route is the affirmative control that the group fields are not default server output:
# `server 0 workers=1 count=2 test-clock` with no selector must print two ordinary handler records, no
# `perLoop|` record, and no `acceptedLoop` field. Before that absence is asserted, the same raw-log route and
# `acceptedLoop` detectors must report presence on a synthetic group log, so an absence check that cannot see
# the field does not pass vacuously. A control that does not hold is a setup error (exit 2).
#
# C4 separately launches a temporary Lean helper whose top-level main binds with the existing ordinary
# `Listener.bind` API outside any carrier or single-carrier driver. A Python loopback client is accepted by the
# default pump; while the helper holds that listener, a same-UID `SO_REUSEADDR` + `SO_REUSEPORT` probe first
# proves group joining on a separate ephemeral port and then requires `EADDRINUSE` at the ordinary listener's
# exact address. The default-server output control above binds inside `runCarriersWait` and is not evidence for
# this off-carrier path.

#
# Output absence is classified as the scenario's own Then: a missing or malformed group record, a request
# record without acceptedLoop, or an accept loop that is not a reported owner exits 1 with the detector's
# reason. A build failure, startup failure, connection/reply failure, or watchdog expiry is a setup error with
# exit 2, never the Then. The `timeout` wrapper is a watchdog only.
#
# Usage, from the repository root:
#   nix develop -c bash tests/per-loop-listener-contract.sh PL1
#   nix develop -c bash tests/per-loop-listener-contract.sh PL2
#   nix develop -c bash tests/per-loop-listener-contract.sh PL3
#   nix develop -c bash tests/per-loop-listener-contract.sh C4
#
# Exit status: 0 the scenario and its controls hold; 1 the scenario's own Then does not hold; 2 a setup error.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
PL1)
  readonly route='reuseport'
  readonly selector='reuseport'
  readonly target_prefix='pl1'
  readonly then_text='PL1 Then: the reuseport group reports exactly one reuseport route record, serves the 64 distinct request targets once each, and every request record pairs its target with an acceptedLoop that is a loop owner reported for worker 0 or 1, with both owners represented and distinct'
  ;;
PL2)
  readonly route='handoff'
  readonly selector='handoff'
  readonly target_prefix='pl2'
  readonly then_text='PL2 Then: the single-acceptor handoff group reports exactly one handoff route record, serves the 64 distinct request targets once each, and every request record pairs its target with an acceptedLoop that is a loop owner reported for worker 0 or 1, with both owners represented and distinct'
  ;;
PL3)
  readonly route='reuseport'
  readonly selector='reuseport'
  readonly target_prefix='pl3'
  readonly then_text='PL3 Then: the reuseport group serves the 64 distinct request targets once each with every acceptedLoop a distinct reported loop owner for worker 0 or 1 and both represented, reports the reuseport route, returns both loops with process status 0 after the finite group, and leaves the group port bindable again while it was held during service'
  ;;
C4)
  readonly then_text='C4 Then: a same-UID socket configured with SO_REUSEADDR and SO_REUSEPORT cannot join the exact address of an ordinary Listener.bind listener; bind must fail with EADDRINUSE'
  ;;
*)
  printf 'setup error: usage: %s PL1|PL2|PL3|C4\n' "$0" >&2
  exit 2
  ;;
esac

readonly pl_n=64
watchdog_seconds="${LEANIN_WATCHDOG:-300}"
build_watchdog="${LEANIN_BUILD_WATCHDOG:-1800}"
server_pid=""
helper_pid=""

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

# bounded <command...> — the invocation under the scenario watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# bounded_build <command...> — the build and link steps get their own, wider bound: they are setup, not
# the invocation whose exchange the scenario watchdog bounds.
bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}

cleanup() {
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if [ -n "$helper_pid" ] && kill -0 "$helper_pid" 2>/dev/null; then
    kill "$helper_pid" 2>/dev/null || true
    wait "$helper_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# relation_detector <expected-route> <expected-count> <route-file> <loops-file> <handlers-file> <targets-file>
#
# The Then detector, as one function over canonical records:
#   route-file:    one `reuseport` or `handoff` line per printed perLoop record, or a MALFORMED: line
#   loops-file:    `<worker><TAB><owner>` per loopObservation row, or an `M<TAB>...` malformed line
#   handlers-file: `<target><TAB><acceptedLoop or ->` per request record, or an `M<TAB>...` malformed line
#   targets-file:  the targets the fixture sent, one per line
#
# It binds each request's own target to that record's acceptedLoop, binds those values to the owners reported
# for workers 0 and 1, and requires both owners to occur. Prints `ok: ...` and exits 0 when the relation holds;
# prints `fail: <reason>` and exits 1 otherwise. It never exits for a setup error: absent or malformed records
# are observations, so they reach the scenario's own Then.
relation_detector() {
  python3 - "$@" <<'PY'
import sys

if len(sys.argv) != 7:
    print('fail: detector called with %d arguments, expected 6' % (len(sys.argv) - 1))
    sys.exit(1)

expected_route = sys.argv[1]
expected_count = int(sys.argv[2])
route_file, loops_file, handlers_file, targets_file = sys.argv[3:7]

def fail(reason):
    print('fail: ' + reason)
    sys.exit(1)

loops = []
for raw in open(loops_file, errors='replace'):
    line = raw.rstrip('\n')
    if not line:
        continue
    if line.startswith('M\t'):
        fail('malformed loop observation: ' + line[2:])
    parts = line.split('\t')
    if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
        fail('loop observation does not carry a numeric worker and owner: ' + line)
    loops.append((int(parts[0]), int(parts[1])))

if len(loops) != 2 or sorted(w for w, _ in loops) != [0, 1]:
    fail('expected exactly one loop observation for each of workers 0 and 1, got %r' % (loops,))
owner = {w: o for w, o in loops}
if owner[0] == owner[1]:
    fail('workers 0 and 1 report the same loop owner %d' % owner[0])

targets = [line.strip() for line in open(targets_file) if line.strip()]
if len(targets) != expected_count:
    fail('the fixture holds %d targets but the expected count is %d' % (len(targets), expected_count))
target_set = set(targets)

handlers = []
for raw in open(handlers_file, errors='replace'):
    line = raw.rstrip('\n')
    if not line:
        continue
    if line.startswith('M\t'):
        fail('malformed request record: ' + line[2:])
    parts = line.split('\t')
    if len(parts) != 2:
        fail('request record does not carry a target and an acceptedLoop: ' + line)
    handlers.append((parts[0], parts[1]))

if len(handlers) != expected_count:
    fail('expected %d request records, got %d' % (expected_count, len(handlers)))

seen = {}
accepted = []
for target, loop in handlers:
    if target not in target_set:
        fail('request record names an unexpected target %r' % target)
    if target in seen:
        fail('duplicate request record for target %r' % target)
    seen[target] = loop
    if loop in ('', '-', 'none'):
        fail('request record for %r carries no acceptedLoop' % target)
    if not loop.isdigit():
        fail('request record for %r carries a non-numeric acceptedLoop %r' % (target, loop))
    accepted.append(int(loop))

missing = [t for t in targets if t not in seen]
if missing:
    fail('no request record for targets %r' % missing)

owners = (owner[0], owner[1])
for loop in accepted:
    if loop not in owners:
        fail('acceptedLoop %d is not a reported loop owner %r' % (loop, owners))
for owner_id in owners:
    if owner_id not in accepted:
        fail('no request record reports loop owner %d, so both loops are not represented' % owner_id)

routes = [line.strip() for line in open(route_file, errors='replace') if line.strip()]
for line in routes:
    if line.startswith('MALFORMED:'):
        fail('malformed route record: ' + line[len('MALFORMED:'):])
if routes != [expected_route]:
    fail('route records are %r, expected exactly [%r]' % (routes, expected_route))

print('ok: %d request records across both loops %d and %d, route %s'
      % (expected_count, owner[0], owner[1], expected_route))
PY
}

# parse_server_log <log> <route-out> <loops-out> <handlers-out> — read the server's own output into the
# detector's canonical records. The handler shape accepts both the ordinary record (no acceptedLoop field) and
# the group record (with it), so an absent group field is carried as `-` and reaches the Then detector instead
# of failing the parser. A line that looks like one of the records but does not parse is carried as a
# malformed canonical line, which is also a Then observation.
parse_server_log() {
  python3 - "$@" <<'PY'
import re
import sys

log, route_out, loops_out, handlers_out = sys.argv[1:5]

route_re = re.compile(r'^perLoop[|]route=(reuseport|handoff)$')
loop_re = re.compile(r'^loopObservation[|]worker=([0-9]+)[|]owner=(some:([0-9]+)|none)[|]handle=[0-9]+[|]polls=[0-9]+$')
handler_re = re.compile(
    r'^  ([A-Z]+) (\S+) -> 200, on carrier ([0-9]+), pump (none|[0-9]+)(?: acceptedLoop=([0-9]+|none))?$')

routes = []
loops = []
handlers = []

for raw in open(log, errors='replace'):
    line = raw.rstrip('\n')
    if line.startswith('perLoop|'):
        match = route_re.match(line)
        routes.append(match.group(1) if match else 'MALFORMED:' + line)
    elif line.startswith('loopObservation|'):
        match = loop_re.match(line)
        if match:
            worker = match.group(1)
            owner = match.group(3) if match.group(3) is not None else '-'
            loops.append('%s\t%s' % (worker, owner))
        else:
            loops.append('M\t' + line)
    elif '-> 200, on carrier' in line:
        match = handler_re.match(line)
        if match:
            accepted = match.group(5)
            handlers.append('%s\t%s' % (match.group(2), accepted if accepted is not None else '-'))
        else:
            handlers.append('M\t' + line)

with open(route_out, 'w') as out:
    out.write(''.join(line + '\n' for line in routes))
with open(loops_out, 'w') as out:
    out.write(''.join(line + '\n' for line in loops))
with open(handlers_out, 'w') as out:
    out.write(''.join(line + '\n' for line in handlers))
PY
}

# raw_group_route_present <log> <route-out> <loops-out> <handlers-out> — parse the server's own output and
# return 0 when at least one group route record is present. The ordinary-route absence check and its positive
# control both go through this function, so neither can drift from the parser the scenario's Then uses.
raw_group_route_present() {
  parse_server_log "$1" "$2" "$3" "$4"
  [ -s "$2" ]
}

# raw_accepted_loop_present <log> — return 0 when the server's own output carries an `acceptedLoop` field. It is
# the same grep predicate the ordinary-route absence check and its positive control both use.
raw_accepted_loop_present() {
  grep -q 'acceptedLoop=' "$1"
}

# wait_for_port <log> <pid> — the announced ephemeral port, polled while the server is alive. Returns nonzero
# when the server exits before announcing, so a startup failure is a setup error at the caller.
wait_for_port() {
  local log="$1" pid="$2" port=""
  local attempt
  for attempt in $(seq 1 600); do
    port="$(sed -n 's/^leanin server listening on 127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$log" | head -1)"
    if [ -n "$port" ]; then
      printf '%s' "$port"
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.02
  done
  return 1
}

# client_exchange <port> <targets-file> — open one connection per target (each a distinct source port), send
# all requests before reading any reply, and read every reply to EOF. The reply must be `HTTP/1.1 200 OK`
# whose body is exactly the echo for that connection's own target, so a crossed or absent response fails the
# exchange. This is setup, not the scenario's Then: a connection, reply or timeout failure exits nonzero and
# the caller reports a setup error.
client_exchange() {
  timeout "$watchdog_seconds" python3 - "$1" "$2" <<'PY'
import socket
import sys

port = int(sys.argv[1])
targets = [line.strip() for line in open(sys.argv[2]) if line.strip()]

connections = []
failures = []
exit_code = 0

try:
    for target in targets:
        sock = socket.create_connection(("127.0.0.1", port), timeout=20)
        sock.settimeout(20)
        connections.append((target, sock))
    for target, sock in connections:
        sock.sendall(("GET %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" % target).encode())
    for target, sock in connections:
        data = b""
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            data += chunk
        head, separator, body = data.partition(b"\r\n\r\n")
        expected = ("hello from leanin\nmethod=GET path=%s version=HTTP/1.1\n" % target).encode()
        if not separator:
            failures.append((target, "no header terminator", data[:80]))
        elif not head.startswith(b"HTTP/1.1 200 OK"):
            failures.append((target, "status", head[:80]))
        elif body != expected:
            failures.append((target, "body", body[:80]))
        sock.close()
except OSError as error:
    failures.append(("<exchange>", "socket error", repr(error)))
finally:
    for _, sock in connections:
        try:
            sock.close()
        except OSError:
            pass

if failures:
    for target, what, detail in failures:
        print("client failure: %s %s: %r" % (target, what, detail), file=sys.stderr)
    exit_code = 3
else:
    print("client-ok: %d replies bound to their own targets" % len(targets))
sys.exit(exit_code)
PY
}

# port_state <port> <busy|free> — bind and listen on the same loopback port from this process. `busy` must find
# the address in use; `free` must bind. Exit 0 when the expected state is observed, 1 when it is not, 2 when the
# probe itself could not run. Both probes set SO_REUSEADDR but not SO_REUSEPORT, so a group listener with
# SO_REUSEPORT still owns the port against this plain bind.
port_state() {
  timeout 30 python3 - "$1" "$2" <<'PY'
import errno
import socket
import sys

port = int(sys.argv[1])
mode = sys.argv[2]

sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    sock.bind(("127.0.0.1", port))
except OSError as error:
    sock.close()
    if error.errno != errno.EADDRINUSE:
        print("port-state: bind failed: %s" % error, file=sys.stderr)
        sys.exit(2)
    if mode == "busy":
        print("port-state: busy (address in use)")
        sys.exit(0)
    print("port-state: the port is unexpectedly still in use", file=sys.stderr)
    sys.exit(1)
try:
    sock.listen(1)
except OSError as error:
    sock.close()
    print("port-state: listen failed: %s" % error, file=sys.stderr)
    sys.exit(2)
sock.close()
if mode == "free":
    print("port-state: free (bound and listened)")
    sys.exit(0)
print("port-state: the port is unexpectedly free", file=sys.stderr)
sys.exit(1)
PY
}

# c4_listener — prove the base-compatible ordinary bind runs on the default pump and cannot join a reuseport group.
run_c4_listener() {
  local helper_project="$tmp/ordinary-listener-build"
  local helper="$helper_project/OrdinaryListener.lean"
  local helper_input="$tmp/ordinary-listener.stdin"
  local helper_log="$tmp/ordinary-listener.log"
  local helper_lakefile="$helper_project/lakefile.lean"
  local helper_exe="$helper_project/.lake/build/bin/ordinaryListener"
  local helper_build_log="$tmp/ordinary-listener-build.log"
  local address port ready accepted attempt client_rc probe_rc helper_rc
  mkdir -p "$helper_project" || setup_error "C4: could not create the temporary helper project"

  cat >"$helper" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush


private partial def waitForPump : IO Nat := do
  match ← Runtime.Io.pumpTid? with
  | some tid => pure tid
  | none =>
    IO.sleep 1
    waitForPump
private partial def waitForAccepted (listener : Runtime.Listener) : IO Unit := do
  match ← Runtime.Listener.tryAccept listener with
  | some _ => say "listener|accepted=yes"
  | none =>
    IO.sleep 10
    waitForAccepted listener

def main : IO Unit := do
  let listener ← Runtime.Listener.bind (Runtime.loopback 0)
  let address ← Runtime.Listener.sockName listener
  let port ← match address with
    | .v4 addr => pure addr.port
    | .v6 _ => throw (IO.userError "listener|unexpected IPv6 address")
  let tid ← waitForPump
  say s!"listener|address=127.0.0.1:{port}|pumpTid? = some {tid}"
  waitForAccepted listener
  let stdin ← IO.getStdin
  let _ ← stdin.getLine
  Runtime.Io.stop
LEAN
  cat >"$helper_lakefile" <<LAKE
import Lake
open Lake DSL

package c4Temporary where

require leanin from "$repo_root"

lean_exe ordinaryListener where
  root := \`OrdinaryListener
  moreLinkArgs := #["-L", "$repo_root/.lake/build/lib", "-lnetuv", "-luv"]
LAKE
  cp "$repo_root/lean-toolchain" "$helper_project/lean-toolchain" ||
    setup_error "C4: could not pin the temporary helper to the repository toolchain"
  if ! (cd "$helper_project" && bounded_build lake build ordinaryListener) >"$helper_build_log" 2>&1; then
    setup_error "C4: the temporary Lean helper did not build as a native executable" \
      "$(tail -n 20 "$helper_build_log")"
  fi
  [ -x "$helper_exe" ] ||
    setup_error "C4: the temporary native Lean helper is absent" "$helper_exe"

  mkfifo "$helper_input" || setup_error "C4: could not create the helper's temporary input pipe"
  : >"$helper_log"
  bounded "$helper_exe" <"$helper_input" >"$helper_log" 2>&1 &
  helper_pid=$!
  exec {helper_control_fd}>"$helper_input"

  ready=0
  for attempt in $(seq 1 600); do
    if grep -Eq '^listener\|address=127\.0\.0\.1:[0-9]+\|pumpTid\? = some [0-9]+$' "$helper_log"; then
      ready=1
      break
    fi
    if ! kill -0 "$helper_pid" 2>/dev/null; then break; fi
    sleep 0.02
  done
  if [ "$ready" -ne 1 ]; then
    if kill -0 "$helper_pid" 2>/dev/null; then
      kill "$helper_pid" 2>/dev/null || true
    fi
    wait "$helper_pid" 2>/dev/null
    helper_rc=$?
    helper_pid=""
    setup_error "C4: the temporary Lean helper did not report its bound address and live default pump" \
      "helper exit: $helper_rc" "$(tail -n 20 "$helper_log")"
  fi
  address="$(sed -n 's/^listener|address=\(127\.0\.0\.1:[0-9][0-9]*\)|pumpTid? = some [0-9][0-9]*$/\1/p' \
    "$helper_log" | head -1)"
  [ -n "$address" ] ||
    setup_error "C4: the temporary Lean helper's announced address could not be read" \
      "$(tail -n 20 "$helper_log")"
  port="${address##*:}"

  timeout "$watchdog_seconds" python3 - "$port" >"$tmp/c4-client-control.log" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])

if not hasattr(socket, "SO_REUSEPORT"):
    print("setup error: Python does not expose SO_REUSEPORT", file=sys.stderr)
    sys.exit(2)

first = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
second = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    for sock in (first, second):
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    first.bind(("127.0.0.1", 0))
    first.listen(1)
    control_address = first.getsockname()
    second.bind(control_address)
    second.listen(1)
except OSError as error:
    print("setup error: SO_REUSEPORT positive control could not bind/listen twice: %s" % error,
          file=sys.stderr)
    sys.exit(2)
finally:
    first.close()
    second.close()

print("controls: both SO_REUSEADDR+SO_REUSEPORT sockets bound/listened on separate ephemeral address %s:%d"
      % ("127.0.0.1", control_address[1]))

try:
    client = socket.create_connection(("127.0.0.1", port), timeout=10)
    client.close()
except OSError as error:
    print("setup error: loopback client could not connect to the ordinary listener: %s" % error,
          file=sys.stderr)
    sys.exit(2)

print("client: connected to ordinary listener at 127.0.0.1:%d" % port)
PY
  client_rc=$?
  if [ "$client_rc" -ne 0 ]; then
    setup_error "C4: the reuseport positive control or loopback client failed (exit $client_rc)" \
      "$(tail -n 20 "$tmp/c4-client-control.log")"
  fi

  accepted=0
  for attempt in $(seq 1 600); do
    if grep -q '^listener|accepted=yes$' "$helper_log"; then
      accepted=1
      break
    fi
    if ! kill -0 "$helper_pid" 2>/dev/null; then break; fi
    sleep 0.02
  done
  if [ "$accepted" -ne 1 ]; then
    setup_error "C4: the default pump did not deliver the Python connection to Listener.tryAccept" \
      "$(tail -n 20 "$helper_log")"
  fi

  timeout "$watchdog_seconds" python3 - "$port" >"$tmp/c4-join.log" 2>&1 <<'PY'
import errno
import socket
import sys

port = int(sys.argv[1])
probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
except OSError as error:
    print("setup error: could not configure both reuse options on the same-address probe: %s" % error,
          file=sys.stderr)
    probe.close()
    sys.exit(2)

try:
    probe.bind(("127.0.0.1", port))
except OSError as error:
    probe.close()
    if error.errno == errno.EADDRINUSE:
        print("C4 exclusive-bind observation: bind failed with EADDRINUSE at 127.0.0.1:%d" % port)
        sys.exit(0)
    print("setup error: same-address bind failed with unrelated socket error: %s" % error,
          file=sys.stderr)
    sys.exit(2)

try:
    probe.listen(1)
except OSError as error:
    probe.close()
    print("setup error: same-address bind succeeded but listen failed: %s" % error, file=sys.stderr)
    sys.exit(2)

probe.close()
print("C4 assertion failed: SO_REUSEPORT socket successfully bound/listened at 127.0.0.1:%d" % port,
      file=sys.stderr)
sys.exit(1)
PY
  probe_rc=$?
  if [ "$probe_rc" -eq 1 ]; then
    fail "$then_text" "$(cat "$tmp/c4-join.log")"
  elif [ "$probe_rc" -ne 0 ]; then
    setup_error "C4: the same-address reuseport probe could not run (exit $probe_rc)" \
      "$(cat "$tmp/c4-join.log")"
  fi

  printf 'release\n' >&"$helper_control_fd" ||
    setup_error "C4: could not release the temporary Lean helper"
  exec {helper_control_fd}>&-
  wait "$helper_pid"
  helper_rc=$?
  helper_pid=""
  [ "$helper_rc" -eq 0 ] ||
    setup_error "C4: the temporary Lean helper did not stop cleanly (exit $helper_rc)" \
      "$(tail -n 20 "$helper_log")"

  cat "$helper_log"
  cat "$tmp/c4-client-control.log"
  cat "$tmp/c4-join.log"
  printf '%s\n' "$then_text"
}


# ---- detector controls, in the same invocation ---------------------------------------------------
ctl="$tmp/controls"
mkdir -p "$ctl" || setup_error "cannot create the control directory in $tmp"
printf '0\t1001\n1\t1002\n' >"$ctl/loops"
printf '0\t1001\n' >"$ctl/loops-one"
printf '/c/0\n/c/1\n/c/2\n/c/3\n' >"$ctl/targets"
printf 'reuseport\n' >"$ctl/route-reuseport"
printf 'handoff\n' >"$ctl/route-handoff"
printf '/c/0\t1001\n/c/1\t1002\n/c/2\t1001\n/c/3\t1002\n' >"$ctl/handlers-ok"
printf '/c/0\t1001\n/c/1\t1001\n/c/2\t1001\n/c/3\t1001\n' >"$ctl/handlers-one-loop"
printf '/c/0\t1001\n/c/0\t1002\n/c/2\t1001\n/c/3\t1002\n' >"$ctl/handlers-duplicate"
printf '/c/0\t1001\n/c/1\t9999\n/c/2\t1001\n/c/3\t1002\n' >"$ctl/handlers-misbound"
printf '/c/0\t1001\n/c/1\t-\n/c/2\t1001\n/c/3\t1002\n' >"$ctl/handlers-no-accepted"

relation_detector reuseport 4 "$ctl/route-reuseport" "$ctl/loops" "$ctl/handlers-ok" "$ctl/targets" \
  >"$ctl/control-ok.out" 2>&1 ||
  setup_error "the record detector rejected a well-formed loop/request pair" "$(cat "$ctl/control-ok.out")"

expect_reject() {
  local name="$1"
  shift
  if relation_detector "$@" >"$ctl/control.out" 2>&1; then
    setup_error "the record detector accepted $name"
  fi
}

expect_reject "a one-loop run on the handoff route" handoff 4 "$ctl/route-handoff" "$ctl/loops" \
  "$ctl/handlers-one-loop" "$ctl/targets"
expect_reject "a duplicate request ID" reuseport 4 "$ctl/route-reuseport" "$ctl/loops" \
  "$ctl/handlers-duplicate" "$ctl/targets"
expect_reject "a misbound acceptedLoop" reuseport 4 "$ctl/route-reuseport" "$ctl/loops" \
  "$ctl/handlers-misbound" "$ctl/targets"
expect_reject "a request record without acceptedLoop" reuseport 4 "$ctl/route-reuseport" "$ctl/loops" \
  "$ctl/handlers-no-accepted" "$ctl/targets"
expect_reject "the other route record" reuseport 4 "$ctl/route-handoff" "$ctl/loops" \
  "$ctl/handlers-ok" "$ctl/targets"
expect_reject "a single loop row" reuseport 4 "$ctl/route-reuseport" "$ctl/loops-one" \
  "$ctl/handlers-ok" "$ctl/targets"

printf 'controls: detector accepted the well-formed pair and rejected a one-loop run, a duplicate request ID, a misbound acceptedLoop, a record without acceptedLoop, the other route, and a single loop row\n'

# ---- raw-log detector control, before the ordinary-route absence checks ----------------------------
# The ordinary-route control below asserts that the real server's log holds no group route record and no
# `acceptedLoop` field. Before making that absence claim, the same raw-log detectors must report presence on a
# synthetic group log: an empty route extraction or a grep that cannot see the field would otherwise satisfy
# the absence check even when the log carried them.
raw_log="$ctl/raw-group.log"
mkdir -p "$ctl/raw-scratch" || setup_error "cannot create the raw-log control scratch directory in $ctl"
printf '%s\n' \
  'leanin server listening on 127.0.0.1:40123' \
  'perLoop|route=reuseport' \
  '  GET /c/0 -> 200, on carrier 4242, pump none acceptedLoop=1001' \
  'loopObservation|worker=0|owner=some:1001|handle=3|polls=1' \
  >"$raw_log"

raw_group_route_present "$raw_log" "$ctl/raw-scratch/route" "$ctl/raw-scratch/loops" \
  "$ctl/raw-scratch/handlers" ||
  setup_error "the group-route detector did not see a route record in a synthetic group log" \
    "$(tr '\n' ' ' <"$raw_log")"
raw_accepted_loop_present "$raw_log" ||
  setup_error "the acceptedLoop detector did not see the field in a synthetic group log" \
    "$(tr '\n' ' ' <"$raw_log")"
if ! awk -F'\t' 'NF == 2 && $2 ~ /^[0-9]+$/ { found = 1 } END { exit found ? 0 : 1 }' \
    "$ctl/raw-scratch/handlers"; then
  setup_error "the raw-log parser did not read acceptedLoop from the synthetic group log" \
    "$(cat "$ctl/raw-scratch/handlers")"
fi
printf 'controls: the raw-log route and acceptedLoop detectors reported presence on a synthetic group log\n'

# The build precedes every server invocation, so a clean tree without `.lake/build/bin/server` still reaches
# the controls and the scenario instead of failing at the first launch. It is setup, not the invocation whose
# exchange the scenario watchdog bounds.
bounded_build lake build server >"$tmp/build.log" 2>&1 ||
  setup_error "$scenario: the server executable did not build" "$(tail -n 20 "$tmp/build.log")"
[ -x ./.lake/build/bin/server ] ||
  setup_error "$scenario: the server executable is absent" "./.lake/build/bin/server"

# The ordinary route is the affirmative control that the group fields are not default server output.
default_log="$tmp/default-server.log"
default_targets="$tmp/default-targets"
printf '/default/0\n/default/1\n' >"$default_targets"
: >"$default_log"
bounded env -u LEANIN_PER_LOOP_LISTENERS stdbuf -oL -eL ./.lake/build/bin/server \
  0 workers=1 count=2 test-clock >"$default_log" 2>&1 &
server_pid=$!

if ! default_port="$(wait_for_port "$default_log" "$server_pid")"; then
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  setup_error "the ordinary-route control did not announce its loopback port" \
    "server output: $(tail -n 10 "$default_log" | tr '\n' ' ')"
fi

if ! client_exchange "$default_port" "$default_targets" >"$tmp/default-client.log" 2>&1; then
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  setup_error "the ordinary-route control exchange failed" "$(tail -n 10 "$tmp/default-client.log")"
fi

wait "$server_pid"
default_rc=$?
server_pid=""
[ "$default_rc" -eq 0 ] ||
  setup_error "the ordinary-route control exited $default_rc" \
    "server output: $(tail -n 10 "$default_log" | tr '\n' ' ')"

if raw_group_route_present "$default_log" "$tmp/default-route" "$tmp/default-loops" \
    "$tmp/default-handlers"; then
  setup_error "the ordinary route printed a group route record" \
    "$(tr '\n' ' ' <"$tmp/default-route")"
fi
if raw_accepted_loop_present "$default_log"; then
  setup_error "the ordinary route printed an acceptedLoop field"
fi
default_handlers="$(wc -l <"$tmp/default-handlers")"
[ "$default_handlers" -eq 2 ] ||
  setup_error "the ordinary route printed $default_handlers handler records, expected 2" \
    "server output: $(tail -n 10 "$default_log" | tr '\n' ' ')"
if awk -F'\t' 'NF != 2 || $2 != "-" { exit 1 }' "$tmp/default-handlers"; then
  :
else
  setup_error "the ordinary route printed a handler record with a group field" \
    "$(cat "$tmp/default-handlers")"
fi
printf 'controls: the ordinary route printed 2 handler records with no group route record and no acceptedLoop field\n'

if [ "$scenario" = "C4" ]; then
  run_c4_listener
  exit 0
fi


# ---- the scenario ---------------------------------------------------------------------------------
targets="$tmp/targets"
: >"$targets"
i=0
while [ "$i" -lt "$pl_n" ]; do
  printf '/%s/%d\n' "$target_prefix" "$i" >>"$targets"
  i=$((i + 1))
done

server_log="$tmp/server.log"
: >"$server_log"
bounded env LEANIN_PER_LOOP_LISTENERS="$selector" stdbuf -oL -eL ./.lake/build/bin/server \
  0 workers=2 "count=$pl_n" test-clock >"$server_log" 2>&1 &
server_pid=$!

if ! port="$(wait_for_port "$server_log" "$server_pid")"; then
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  setup_error "$scenario: the server did not announce its loopback port" \
    "invocation: ./.lake/build/bin/server 0 workers=2 count=$pl_n test-clock" \
    "server output: $(tail -n 10 "$server_log" | tr '\n' ' ')"
fi

# The in-service probe is PL3's port-detector affirmative control: while the group listens, a plain bind must
# find the address in use. A probe that does not observe that is a control failure, never the Then.
if [ "$scenario" = "PL3" ]; then
  port_state "$port" busy >"$tmp/port-busy.out" 2>&1
  busy_rc=$?
  if [ "$busy_rc" -ne 0 ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
    setup_error "$scenario: the in-service bind control did not observe the held port (probe exit $busy_rc)" \
      "$(cat "$tmp/port-busy.out")"
  fi
fi

client_exchange "$port" "$targets" >"$tmp/client.log" 2>&1
client_rc=$?
if [ "$client_rc" -ne 0 ]; then
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  setup_error "$scenario: the loopback exchange failed or was bounded (exit $client_rc)" \
    "$(tail -n 10 "$tmp/client.log")"
fi

wait "$server_pid"
server_rc=$?
server_pid=""

if [ "$server_rc" -eq 124 ]; then
  setup_error "$scenario: the server did not exit within ${watchdog_seconds}s, so the finite group never returned" \
    "server output: $(tail -n 10 "$server_log" | tr '\n' ' ')"
fi
if [ "$server_rc" -ne 0 ]; then
  if [ "$scenario" = "PL3" ]; then
    fail "$then_text" \
      "the server exited $server_rc after the finite group instead of returning both loops with status 0" \
      "server output: $(tail -n 10 "$server_log" | tr '\n' ' ')"
  fi
  setup_error "$scenario: the server exited $server_rc" \
    "server output: $(tail -n 10 "$server_log" | tr '\n' ' ')"
fi

parse_server_log "$server_log" "$tmp/route-records" "$tmp/loops" "$tmp/handlers"

if ! relation_detector "$route" "$pl_n" "$tmp/route-records" "$tmp/loops" "$tmp/handlers" "$targets" \
    >"$tmp/relation.out" 2>&1; then
  fail "$then_text" \
    "$(cat "$tmp/relation.out")" \
    "route records: $(tr '\n' ' ' <"$tmp/route-records")" \
    "loop rows: $(tr '\n' ' ' <"$tmp/loops")" \
    "request records: $(wc -l <"$tmp/handlers")" \
    "server output: $server_log"
fi

# PL3's post-exit bind: the same port must be available again. The in-service probe already showed that the
# detector sees a real holder, so this is the release observation and not an always-free probe.
if [ "$scenario" = "PL3" ]; then
  port_state "$port" free >"$tmp/port-free.out" 2>&1
  free_rc=$?
  if [ "$free_rc" -eq 1 ]; then
    fail "$then_text" \
      "the group port was still bound after the server exited" \
      "$(cat "$tmp/port-free.out")" \
      "server output: $(tail -n 10 "$server_log" | tr '\n' ' ')"
  elif [ "$free_rc" -ne 0 ]; then
    setup_error "$scenario: the post-exit bind probe could not run (exit $free_rc)" \
      "$(cat "$tmp/port-free.out")"
  fi
fi

printf '%s\n' "$(cat "$tmp/relation.out")"
printf 'route: %s\n' "$(tr '\n' ' ' <"$tmp/route-records")"
printf 'loops: %s\n' "$(tr '\n' ' ' <"$tmp/loops")"
printf 'client: %s\n' "$(cat "$tmp/client.log")"
if [ "$scenario" = "PL3" ]; then
  printf 'port during service: %s\n' "$(cat "$tmp/port-busy.out")"
  printf 'port after exit: %s\n' "$(cat "$tmp/port-free.out")"
  printf 'server exit: %s\n' "$server_rc"
fi
printf '%s\n' "$then_text"

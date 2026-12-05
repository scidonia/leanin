#!/usr/bin/env bash
#
# Pinned API acceptance fixture. See tests/pinned-api-contract.md.
#
# Two independent properties share one command:
#
#   - one streamed response through the public pinned group route; the handler's pinned-level success
#     finalizer increments a test-owned counter and then raises, and the parsed finalizerCount must be
#     exactly 1;
#   - a consumer module importing LeanIn.Http.Server resolves the safe BodyReader operations and the
#     read-only peer projection, while public construction and representation elimination do not.
#
# The caller and the probes are written under `.lake/pinned-api-contract.*` and removed on exit. The
# group route binds an ephemeral loopback port and the client is local; no remote service, live clock,
# model, or external file participates.
#
# Exit 2 is a setup failure (a module did not build, a probe failed for a reason other than the one its
# check expects, an affirmative control did not resolve, or the route/client did not execute). Exit 1 is
# one of the two properties' own assertion. Both properties are evaluated before the command returns, so
# one failing property does not hide the other.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$here" || {
  printf 'pinned-api: setup failure — cannot enter %s\n' "$here" >&2
  exit 2
}

readonly build_watchdog="${LEANIN_PINNED_API_BUILD_WATCHDOG:-1800}"
readonly scenario_watchdog="${LEANIN_PINNED_API_WATCHDOG:-300}"

setup_error() {
  printf 'pinned-api: setup failure — %s\n' "$1" >&2
  shift
  for line in "$@"; do printf '  %s\n' "$line" >&2; done
  exit 2
}

emit() { sed 's/^/  /' "$1" >&2; }

count_errors() {
  local n
  n="$(grep -cE 'error(\([a-zA-Z0-9._-]+\))?:' "$1" 2>/dev/null)" || n=0
  printf '%s' "${n:-0}"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

finalizer_failed=0
body_reader_failed=0

tmp="$(mktemp -d "$here/.lake/pinned-api-contract.XXXXXX")" ||
  setup_error "cannot create a scratch directory under .lake"
trap 'rm -rf "$tmp"' EXIT

# --- Prerequisite build ---------------------------------------------------------------------------
# The consumer probes import LeanIn.Http.Server; the route caller imports the HTTP handler layer and
# LeanIn.Runtime.Net. A failure here is the current source not compiling, not either property's outcome.
if ! timeout "$build_watchdog" lake build LeanIn.Runtime.Net LeanIn.Http.Server LeanIn.Http.StdHandler \
    >"$tmp/build.out" 2>&1; then
  printf 'pinned-api: build failure — the modules this contract imports did not compile\n' >&2
  emit "$tmp/build.out"
  exit 2
fi

# --- The request BodyReader is an opaque read-only public capability --------------------------------
# The consumer holds a `BodyReader` and may call only the safe read operations. Each forbidden probe is
# compiled with the same import and toolchain as the positive control and carries the resolving
# `#check @Server.BodyReader.recv` control, so a broken import cannot be mistaken for the capability's
# absence. The recursor probe is an elaboration-only typed `#check` of a consumer expression that applies
# `Server.BodyReader.rec` to a typed pair of the representation's fields; it defines no declaration, so
# Lean code generation never has to support the recursor. `#check @List.rec` resolves in the same probe
# as the recursor's positive control. A probe that compiles is the contract's own failure: the forbidden
# capability resolved.

cat >"$tmp/body-safe.lean" <<'LEAN'
import LeanIn.Http.Server

open LeanIn.Http

#check @Server.BodyReader.recv
#check @Server.BodyReader.drained
#check @Server.BodyReader.leftover
#check @Server.BodyReader.readAll

def safePeer (r : Server.BodyReader) := r.peer
LEAN

cat >"$tmp/body-mk.lean" <<'LEAN'
import LeanIn.Http.Server

open LeanIn.Http

#check @Server.BodyReader.recv
#check @Server.BodyReader.mk
LEAN

cat >"$tmp/body-rec.lean" <<'LEAN'
import LeanIn.Http.Server

open LeanIn.Http

#check @Server.BodyReader.recv
#check @List.rec

#check ((fun (r : Server.BodyReader) =>
    Server.BodyReader.rec (fun _ drained leftover _ => (drained, leftover)) r) :
  Server.BodyReader → LeanIn.Runtime.VM Bool × LeanIn.Runtime.VM ByteArray)
LEAN

if ! lake env lean "$tmp/body-safe.lean" >"$tmp/body-safe.out" 2>"$tmp/body-safe.err"; then
  cat "$tmp/body-safe.out" "$tmp/body-safe.err" >"$tmp/body-safe.all"
  printf 'pinned-api: setup failure — the BodyReader safe-operation control did not compile\n' >&2
  emit "$tmp/body-safe.all"
  exit 2
fi
printf 'pinned-api: body reader — recv/drained/leftover/readAll and peer resolve\n'

probe_body_reader() {
  local name="$1" target="$2" selector="$3" expected="$4" with_list="$5"
  local file="$tmp/body-$name.lean" out="$tmp/body-$name.out" err="$tmp/body-$name.err"
  local all="$tmp/body-$name.all" rc flat n
  lake env lean "$file" >"$out" 2>"$err"
  rc=$?
  cat "$out" "$err" >"$all"
  if [ "$rc" -eq 0 ]; then
    printf 'pinned-api: body-reader assertion failed — forbidden capability %s unexpectedly resolved\n' \
      "$target" >&2
    body_reader_failed=1
    return 0
  fi
  if ! grep -qF 'BodyReader.recv' "$out"; then
    printf 'pinned-api: setup failure — the safe-read control did not resolve in the %s probe\n' \
      "$target" >&2
    emit "$all"
    exit 2
  fi
  if [ "$with_list" = "list" ] && ! grep -qF 'List.rec' "$out"; then
    printf 'pinned-api: setup failure — the List.rec control did not resolve in the %s probe\n' \
      "$target" >&2
    emit "$all"
    exit 2
  fi
  n="$(count_errors "$all")"
  if [ "$n" -ne 1 ]; then
    printf 'pinned-api: setup failure — the %s probe produced %s compiler diagnostics; expected exactly one\n' \
      "$target" "$n" >&2
    emit "$all"
    exit 2
  fi
  flat="$(tr '\n' ' ' <"$all" | tr -s ' ')"
  if ! printf '%s\n' "$flat" | grep -qiE "$expected"; then
    printf 'pinned-api: setup failure — the %s probe failed without the expected diagnostic (%s)\n' \
      "$target" "$expected" >&2
    emit "$all"
    exit 2
  fi
  if ! printf '%s\n' "$flat" | grep -qE "$selector"; then
    printf 'pinned-api: setup failure — the %s probe failed for a reason unrelated to the target\n' \
      "$target" >&2
    emit "$all"
    exit 2
  fi
  printf 'pinned-api: body reader — %s rejected\n' "$target"
}

probe_body_reader mk 'public construction' \
  'Server[.]BodyReader[.]mk([^[:alnum:]_]|$)' \
  'unknown constant|unknown identifier' none
probe_body_reader rec 'representation elimination' \
  'Server[.]BodyReader[.]rec([^[:alnum:]_]|$)' \
  'unknown constant|unknown identifier' list

# --- A failing pinned success finalizer runs exactly once on the public route -----------------------
# One HTTP GET through the public pinned group route and `Server.serveConnStd`. The `StdHandler` returns
# a streamed response whose producer writes one chunk through the sink and installs a pinned-level
# finalizer that increments an `IO.Ref Nat` and then raises. The counter is read after the one-request
# route completes. The client is a local loopback socket; no remote service, model, or live clock
# participates.

fixture_source() {
  cat >"$tmp/PinnedFinalizer.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Http.StdHandler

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

/-- One streamed response through the public pinned group route. The `StdHandler` returns a body whose
`ResponseBody.stream` producer writes one chunk through the sink and applies a pinned-level finalizer at
the producer boundary, preserving the producer's own `Except HttpAbort Unit` result. The finalizer
increments the test's counter and then raises; the counter is read after the one-request route completes.
The increment is the only arbitrary IO and goes through the public `PinnedConn.awaitLeaf` escape, so the
owner-side continuation resumes on the connection's carrier. The finalizer is the application's own
effect, so the counter is not an implementation log. -/
private def runFinalizerCase : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let finalizerCount ← IO.mkRef (0 : Nat)
  let handlerFor : Runtime.PinnedConn → LeanIn.Http.StdHandler := fun pc =>
    { onRequest := fun _request =>
        pure ({ line := { status := .ok },
                body := .stream none (fun sink =>
                  LeanIn.Runtime.Pinned.finally
                    (sink "one-chunk\n".toUTF8)
                    (do
                      let _ ← (LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => do
                          finalizerCount.modify (fun n => n + 1)
                          resume (.value ())) :
                        LeanIn.Runtime.Pinned (LeanIn.Runtime.PinnedConn.LeafResult Unit))
                      throw (IO.userError "pinned-api: success finalizer raised"))) } :
          Std.Http.Response LeanIn.Http.ResponseBody) }
  let cfg : LeanIn.Http.Server.Config := {
    clock := Runtime.Clock.live hooks,
    continuePolicy := .application
  }
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    match ← LeanIn.Http.Server.serveConnStd cfg pc (handlerFor pc) with
    | .ok () => pure ()
    | .error (.aborted err) => throw err
  let server ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
      announce body
    match outcome with
    | .ok () => say "pf|scenario=success-finalizer|server=ok"
    | .error err => say s!"pf|scenario=success-finalizer|server=error|message={toString err}"
    Runtime.Io.stop) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let addr ← addrCell.atomically do pure (← get)
  say s!"pf|scenario=success-finalizer|ready={addr.getD "127.0.0.1:0"}"
  match ← IO.wait server with
  | .ok () => pure ()
  | .error err => say s!"pf|scenario=success-finalizer|serverTaskError|message={toString err}"
  let count ← finalizerCount.get
  say s!"pf|scenario=success-finalizer|finalizerCount={count}"
  return 0

public def main (_args : List String) : IO UInt32 := runFinalizerCase
LEAN
}

# Rewrite the controls link response onto this checkout. The caller has its own `main`, so the controls
# executable's objects are dropped. The HTTP server, the handler layer, the contract module, and the VM
# are linked explicitly below from their built C output, so their response-file entries are dropped here
# as well; that keeps each object in the link exactly once.
rewrite_http_link() {
  local rsp="$1" out="$2"
  python3 - "$rsp" "$here" "$out" <<'PY'
import os
import sys

rsp, root, out = sys.argv[1], sys.argv[2], sys.argv[3]
drop_module = (
    "LeanIn/Http/Server.c.o",
    "LeanIn/Http/StdHandler.c.o",
    "LeanIn/Http/Contract.c.o",
    "LeanIn/Runtime/VM.c.o",
)
lines = []
for raw in open(rsp, "r"):
    s = raw.strip()
    if s.startswith('"') and s.endswith('"'):
        path = s[1:-1]
        if "LeanIn/Exe/" in path:
            continue
        if any(token in path for token in drop_module):
            continue
        marker = "/.lake/"
        i = path.find(marker)
        if i != -1 and path.startswith("/"):
            path = root + path[i:]
        s = '"' + path + '"'
    lines.append(s)
open(out, "w").write("\n".join(lines) + "\n")
PY
}

# The caller imports the runtime, the scheduler, the async layer, and the HTTP core. Controls imports
# those too, so most objects arrive in its response file; add any that are absent from this checkout's
# build tree, and require each one rather than letting the linker report it later.
require_link_objects() {
  local link="$1" name obj
  for name in Runtime/Basic Runtime/Io Runtime/Net Runtime/Leaf Runtime/Clock Runtime/Time \
              Task/Basic Task/Send Task/Error Task/Registry Task/Sync \
              Sched/Basic Sched/Executor Sched/Pool Sched/Scheduler \
              Data/Deque Data/Ring Data/Slots \
              Model/Pool Model/Scheduler Model/Inject Model/Multi \
              Async Async/Attr Async/Op Http/Core Http/H1; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$here/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
}

prepare_http_link() {
  local rsp="$here/.lake/build/bin/controls.rsp"
  if [ ! -f "$rsp" ]; then
    printf 'pinned-api: building the fixture link inputs (prerequisite)\n' >&2
    timeout "$build_watchdog" lake build controls >"$tmp/controls.build" 2>&1 ||
      setup_error "the fixture's link inputs did not build" "$(tail -n 30 "$tmp/controls.build")"
  fi
  [ -f "$rsp" ] || setup_error "missing link response: .lake/build/bin/controls.rsp"
  timeout "$build_watchdog" lake build LeanIn.Http.StdHandler >"$tmp/http.build" 2>&1 ||
    setup_error "the HTTP handler module did not build" "$(tail -n 30 "$tmp/http.build")"
  local name
  for name in Http/Server Http/StdHandler Http/Contract Runtime/VM; do
    [ -f "$here/.lake/build/ir/LeanIn/$name.c" ] ||
      setup_error "this checkout has no LeanIn/$name C output" \
        "the streamed-response caller needs that module's built C output"
  done
  if [ ! -f "$here/.lake/build/lib/libnetuv.a" ]; then
    printf 'pinned-api: building the socket shim (prerequisite)\n' >&2
    timeout "$build_watchdog" lake build netuv >"$tmp/netuv.build" 2>&1 ||
      setup_error "the socket shim did not build" "$(tail -n 30 "$tmp/netuv.build")"
  fi
  rewrite_http_link "$rsp" "$tmp/link.rsp" ||
    setup_error "could not rewrite the fixture link response" "$rsp"
  require_link_objects "$tmp/link.rsp"
}

build_http_probe() {
  probe_http="$tmp/probe-finalizer"
  lake env lean --stdin -c "$tmp/probe-finalizer.c" <"$tmp/PinnedFinalizer.lean" \
    >"$tmp/probe-finalizer.lean.log" 2>&1 ||
    setup_error "the streamed-response caller did not compile" \
      "$(tail -n 40 "$tmp/probe-finalizer.lean.log")"
  [ -s "$tmp/probe-finalizer.c" ] ||
    setup_error "the streamed-response caller produced no C output"
  lake env leanc -o "$probe_http" "$tmp/probe-finalizer.c" \
    "$here/.lake/build/ir/LeanIn/Http/Server.c" \
    "$here/.lake/build/ir/LeanIn/Runtime/VM.c" \
    "$here/.lake/build/ir/LeanIn/Http/StdHandler.c" \
    "$here/.lake/build/ir/LeanIn/Http/Contract.c" \
    "@$tmp/link.rsp" >"$tmp/probe-finalizer.link.log" 2>&1 ||
    setup_error "the streamed-response caller did not link" \
      "$(tail -n 40 "$tmp/probe-finalizer.link.log")"
  [ -x "$probe_http" ] || setup_error "the streamed-response caller was not produced"
}

run_finalizer_scenario() {
  local out="$tmp/finalizer.out" pid rc addr port attempt
  : >"$out"
  timeout "$scenario_watchdog" "$probe_http" >"$out" 2>&1 &
  pid=$!
  addr=""
  for attempt in $(seq 1 1200); do
    addr="$(sed -n 's/^pf|scenario=success-finalizer|ready=\(.*\)$/\1/p' "$out" | tail -n 1)"
    [ -n "$addr" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.02
  done
  if [ -z "$addr" ]; then
    wait "$pid" 2>/dev/null || true
    setup_error "the streamed-response route did not announce a loopback address" \
      "$(tail -n 20 "$out")"
  fi
  port="${addr##*:}"
  case "$port" in
    '' | *[!0-9]*) setup_error "the streamed-response route announced a malformed address" "$addr" ;;
  esac
  if ! timeout 120 python3 - "$port" >"$tmp/finalizer-client.out" 2>&1 <<'PY'
import socket
import sys

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
sock.settimeout(60)
sock.sendall(b"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
data = b""
try:
    while True:
        try:
            chunk = sock.recv(4096)
        except OSError:
            break
        if not chunk:
            break
        data += chunk
finally:
    sock.close()
print("client|eof=1|len=%d" % len(data))
PY
  then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    setup_error "the one-request loopback client did not execute" \
      "$(tail -n 20 "$tmp/finalizer-client.out")"
  fi
  wait "$pid"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "the streamed-response caller exited $rc" "$(tail -n 20 "$out")"
  fi
}

check_finalizer_once() {
  local out="$1" rec count
  rec="$(grep '^pf|scenario=success-finalizer|finalizerCount=' "$out" | tail -n 1)"
  if [ -z "$rec" ]; then
    setup_error "the streamed-response invocation produced no finalizerCount record" \
      "$(tail -n 20 "$out")"
  fi
  count="$(field "$rec" finalizerCount)"
  case "$count" in
    '' | *[!0-9]*) setup_error "the finalizerCount record is malformed" "$rec" ;;
  esac
  if [ "$count" = "1" ]; then
    printf 'pinned-api: finalizer — %s\n' "$rec"
    return 0
  fi
  printf 'pinned-api: finalizer assertion failed: finalizerCount=%s, expected exactly 1\n' "$count" >&2
  return 1
}

fixture_source
prepare_http_link
build_http_probe
run_finalizer_scenario
if ! check_finalizer_once "$tmp/finalizer.out"; then
  finalizer_failed=1
fi

if [ "$finalizer_failed" -ne 0 ] || [ "$body_reader_failed" -ne 0 ]; then
  printf 'pinned-api: contract assertion failure\n' >&2
  exit 1
fi
printf 'pinned-api: ok\n'
exit 0

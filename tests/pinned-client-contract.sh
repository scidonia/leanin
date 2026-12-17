#!/usr/bin/env bash
# Pinned client contract checks: see tests/pinned-client-contract.md.
#
#   nix develop -c bash tests/pinned-client-contract.sh PC1
#   nix develop -c bash tests/pinned-client-contract.sh PC2
#   nix develop -c bash tests/pinned-client-contract.sh PC3R
#   nix develop -c bash tests/pinned-client-contract.sh PC3S
#   nix develop -c bash tests/pinned-client-contract.sh PC3A
#   nix develop -c bash tests/pinned-client-contract.sh PC3C
#   nix develop -c bash tests/pinned-client-contract.sh PC3X
#   nix develop -c bash tests/pinned-client-contract.sh PC3U
#   nix develop -c bash tests/pinned-client-contract.sh PC4D
#   nix develop -c bash tests/pinned-client-contract.sh PC4W
#   nix develop -c bash tests/pinned-client-contract.sh PC4C
#   nix develop -c bash tests/pinned-client-contract.sh PC4L
#   nix develop -c bash tests/pinned-client-contract.sh PC5
#   nix develop -c bash tests/pinned-client-contract.sh PC6s
#   nix develop -c bash tests/pinned-client-contract.sh PC6d
#   nix develop -c bash tests/pinned-client-contract.sh PC7
#
# The caller under test is the public LeanIn.Net.Tcp.PinnedClient, driven by a temporary downstream caller the
# fixture compiles and links against this tree. The peers are local Python fixtures; no external network is
# used. A failure before a scenario's own Then is a setup error with exit 2; the scenario's own Then that does
# not hold exits 1. A watchdog bounds a hang; it is not an assertion.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-900}"
readonly RSP=".lake/build/bin/tcpClient.rsp"
owner_refusal_for() {
  printf "%s: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane" "$1"
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" "usage: nix develop -c bash tests/pinned-client-contract.sh <PC1|PC2|PC3R|PC3S|PC3A|PC3C|PC3X|PC3U|PC4D|PC4W|PC4C|PC4L|PC5|PC6s|PC6d|PC7>"
scenario="$1"

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/pinned-client.XXXXXX")"
peer_pids=()
cleanup() {
  local p
  for p in ${peer_pids[@]+"${peer_pids[@]}"}; do kill "$p" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response.
a4_loader_so="$tmp/lp-atomic.so"
a4_atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
a4_netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$a4_atomic_obj" ] ||
  setup_error "missing interpreter object: $a4_atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
[ -f "$a4_netuv_lib" ] ||
  setup_error "missing socket shim archive: $a4_netuv_lib" "run: lake build netuv"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$a4_atomic_obj" "$a4_netuv_lib" -luv \
    >"$tmp/a4-loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/a4-loader.log")"
fi

# The PC1 consumer probe imports this tree's public `LeanIn.Net.Tcp` module, so build that module here instead
# of assuming a previously warmed `.lake`.
if ! bounded_build lake build LeanIn.Net.Tcp >"$tmp/tcp-build.log" 2>&1; then
  setup_error "LeanIn.Net.Tcp did not build" "$(tail -n 20 "$tmp/tcp-build.log")"
fi

# --- record reading ------------------------------------------------------------------------------

# tokens <record> — the |-separated fields of a record, one per line.
tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

# field <key> <record> — the record's single nonempty `key=` value. Absent, repeated or empty fails, so a value
# is never bound from a neighbouring field or a repeat of the key.
field() {
  local key="$1" rec="$2" tok n=0 val=""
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

# record_is <record> <key>... — true when the record splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. A near miss that keeps the expected tokens cannot pass.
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

# fields_of <record> — the record with its id and its label field removed.
fields_of() {
  local rec="$1"
  case "$rec" in
  *'|'*'|'*) printf '%s' "${rec#*|*|}" ;;
  *) printf '%s' "$rec" ;;
  esac
}

# bound_field <variable> <key> <record> <what> — bind the record's single nonempty `key` value.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# only_record <id> — the caller's exactly one record for that scenario.
only_record() {
  local id="$1" n
  n="$(grep -c "^$id|" "$tmp/driver.out" 2>/dev/null || true)"
  [ "$n" -eq 1 ] ||
    setup_error "$id: the caller did not print exactly one record" "found: $n" "$(cat "$tmp/driver.out" 2>/dev/null)"
  grep "^$id|" "$tmp/driver.out"
}

# then_failed <line> — the scenario's own Then did not hold.
then_failed() {
  printf '%s\n' "$1"
  exit 1
}

# --- fixtures and peers --------------------------------------------------------------------------

wait_file() { # <file> <what>
  local i
  for i in $(seq 1 400); do [ -s "$1" ] && return 0; sleep 0.05; done
  setup_error "$2: the fixture did not report within the bounded wait" "file: $1"
}

wait_peer() { # <donefile> <what>
  local i
  for i in $(seq 1 400); do [ -s "$1" ] && return 0; sleep 0.05; done
  setup_error "$2: the peer did not finish within the bounded wait" "file: $1"
}

start_peer() { # <name> <script> <args...>
  local name="$1" script="$2"
  shift 2
  python3 -u "$script" "$@" >"$tmp/$name.log" 2>&1 &
  peer_pids+=("$!")
}

peer_record() { # <record file> <what>
  [ -s "$1" ] || setup_error "$2: the peer wrote no record" "file: $1"
  cat "$1"
}

# count_marker <hex> — occurrences of the literal marker in a peer's byte record, through one detector that the
# affirmative control and the subject connection are both read with.
count_marker() {
  local hex="$1" text n
  case "$hex" in
  '' | -)
    printf '0'
    return 0
    ;;
  esac
  text="$(perl -e 'print pack("H*", $ARGV[0])' "$hex" 2>/dev/null)" ||
    setup_error "the fixture could not decode a peer byte record" "hex: $hex"
  n="$(printf '%s' "$text" | grep -oF 'foreign-marker' | wc -l)"
  printf '%s' "$n"
}

write_peers() {
  cat >"$tmp/echo_peer.py" <<'PY'
import socket, sys
portf, gate, recf, donef, label = sys.argv[1:6]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
with open(gate) as g:
    g.read()
c.settimeout(30.0)
buf = b""
try:
    while len(buf) < 5:
        d = c.recv(5 - len(buf))
        if not d:
            break
        buf += d
except OSError:
    pass
obs = buf.decode(errors="replace")
req = obs or "-"
try:
    c.sendall(b"echo:" + buf)
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("%s|peer|key=%d|request=%s|response=echo:%s\n" % (label, port, req, obs))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/duplex_peer.py" <<'PY'
import socket, sys
portf, gate, recf, donef, label = sys.argv[1:6]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
with open(gate) as g:
    g.read()
resp = b"reply:duplex-check"
try:
    c.sendall(resp)
except OSError:
    pass
c.settimeout(60.0)
buf = b""
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
req = buf.decode(errors="replace") or "-"
c.close()
s.close()
open(recf, "w").write("%s|peer|request=%s|response=reply:duplex-check\n" % (label, req))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/silent_peer.py" <<'PY'
import socket, sys
portf, gate, recf, donef, label = sys.argv[1:6]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
with open(gate) as g:
    g.read()
n = 0
c.settimeout(60.0)
try:
    while True:
        d = c.recv(1 << 20)
        if not d:
            break
        n += len(d)
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("%s|peer|bytes=%d\n" % (label, n))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/payload_peer.py" <<'PY'
import socket, sys
portf, gate, ackf, recf, donef, label, hexPayload = sys.argv[1:8]
payload = bytes.fromhex(hexPayload)
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
with open(gate) as g:
    g.read()
# The exact payload, written only after the caller's first result was recorded and the gate opened.
writeState = "ok"
sentState = hexPayload
try:
    c.sendall(payload)
except OSError as exc:
    # A post-gate write failure is a recorded public outcome: close the write direction before acknowledging
    # so the caller's follow-up receive settles to its public result instead of parking into a watchdog.
    writeState = "error:" + type(exc).__name__
    sentState = "-"
    try:
        c.shutdown(socket.SHUT_WR)
    except OSError:
        pass
try:
    # Acknowledge the write before the client may close, so the recorded write result is ordered against the
    # close rather than raced with it.
    with open(ackf, "w") as a:
        a.write("written\n")
    c.settimeout(60.0)
    try:
        while True:
            d = c.recv(4096)
            if not d:
                break
    except OSError:
        pass
    c.close()
    s.close()
finally:
    open(recf, "w").write("%s|peer|write=%s|sent=%s\n" % (label, writeState, sentState))
    open(donef, "w").write("done\n")
PY

  cat >"$tmp/close_peer.py" <<'PY'
import socket, sys
portf, recf, donef = sys.argv[1:4]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
c.settimeout(60.0)
try:
    while c.recv(4096):
        pass
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("closed=yes\n")
open(donef, "w").write("done\n")
PY

  cat >"$tmp/recv_control_peer.py" <<'PY'
import socket, sys
portf, gate, recf, donef = sys.argv[1:5]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
with open(gate) as g:
    g.read()
c.sendall(b"recv-control")
c.close()
s.close()
open(recf, "w").write("sent=recv-control\n")
open(donef, "w").write("done\n")
PY

  cat >"$tmp/two_connection_peer.py" <<'PY'
import socket, sys
portf, recf, donef, label = sys.argv[1:5]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
out = []
s.settimeout(60.0)
for _ in range(2):
    c, _ = s.accept()
    buf = b""
    c.settimeout(60.0)
    try:
        while True:
            d = c.recv(4096)
            if not d:
                break
            buf += d
    except OSError:
        pass
    c.close()
    out.append(buf.hex() if buf else "-")
s.close()
open(recf, "w").write("%s|peer|control=%s|subject=%s\n" % (label, out[0], out[1]))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/request_response_peer.py" <<'PY'
import socket, sys
portf, resultf, recf, donef = sys.argv[1:5]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
with open(resultf) as f:
    line = f.readline().strip()
if line == "ok":
    c.settimeout(30.0)
    buf = b""
    try:
        while len(buf) < 3:
            d = c.recv(3 - len(buf))
            if not d:
                break
            buf += d
    except OSError:
        pass
    req = buf.decode(errors="replace") or "-"
else:
    req = "-"
try:
    c.sendall(b"reply:req")
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("request=%s|response=reply:req\n" % req)
open(donef, "w").write("done\n")
PY

  cat >"$tmp/marker_line_peer.py" <<'PY'
import socket, sys
portf, ctlportf, recf, ctlrecf, ctlackf, donef = sys.argv[1:7]

# One detector, applied independently to each stream's own lines. The two streams are never merged.
def contains_foreign_marker(lines):
    return b"foreign-marker" in lines

def read_lines(conn):
    conn.settimeout(30.0)
    buf = b""
    lines = []
    while True:
        try:
            d = conn.recv(4096)
        except OSError:
            break
        if not d:
            break
        buf += d
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            lines.append(line)
    if buf:
        lines.append(buf)
    return lines

subject = socket.socket()
subject.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
subject.bind(("127.0.0.1", 0))
subject.listen(1)
open(portf, "w").write(str(subject.getsockname()[1]) + "\n")

control = socket.socket()
control.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
control.bind(("127.0.0.1", 0))
control.listen(1)
open(ctlportf, "w").write(str(control.getsockname()[1]) + "\n")

# The detector control: the fixture sends exactly the foreign marker on its own loopback connection, and the
# same detector reads only that connection's lines.
sender = socket.create_connection(("127.0.0.1", control.getsockname()[1]))
sender.sendall(b"foreign-marker\n")
sender.shutdown(socket.SHUT_WR)
control_conn, _ = control.accept()
control_seen = contains_foreign_marker(read_lines(control_conn))
control_conn.close()
sender.close()
control.close()
open(ctlrecf, "w").write("foreignMarkerControlSeen=%s\n" % ("true" if control_seen else "false"))
# Opened only after the control result is written: the caller's read of this FIFO is the gate that keeps the
# foreign call behind the detector-control acknowledgement.
with open(ctlackf, "w") as a:
    a.write("seen\n")

subject_conn, _ = subject.accept()
lines = read_lines(subject_conn)
subject_conn.close()
subject.close()
open(recf, "w").write("ownerControlSeen=%s|endSeen=%s|foreignMarkerSeen=%s\n"
                      % ("true" if b"owner-control" in lines else "false",
                         "true" if b"end" in lines else "false",
                         "true" if contains_foreign_marker(lines) else "false"))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/unbound_peer.py" <<'PY'
import socket, sys
portf, ackf, recf, donef = sys.argv[1:5]
# The one literal the caller's owner write and its unbound attempt both use. The same detector counts it
# before the unbound call and after the connection ends.
marker = b"unbound-marker"
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
open(portf, "w").write(str(s.getsockname()[1]) + "\n")
c, _ = s.accept()
c.settimeout(30.0)
buf = b""
try:
    while marker not in buf:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
before = buf.count(marker)
# Opened only after the read above: the caller's read of this FIFO therefore waits for the marker.
with open(ackf, "w") as a:
    a.write("read\n")
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
after = buf.count(marker)
c.close()
s.close()
open(recf, "w").write("PC3U|peer|marker=unbound-marker|markerCountBefore=%d|markerCountAfter=%d\n"
                      % (before, after))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/two_handle_peer.py" <<'PY'
import socket, sys
portf, gate, recf, donef, label, respText = sys.argv[1:7]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
with open(gate) as f:
    line = f.readline().strip()
if line == "ok":
    c.settimeout(30.0)
    buf = b""
    try:
        while len(buf) < 3:
            d = c.recv(3 - len(buf))
            if not d:
                break
            buf += d
    except OSError:
        pass
    req = buf.decode(errors="replace") or "-"
else:
    req = "-"
try:
    c.sendall(respText.encode())
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("%s|peer|key=%d|request=%s|response=%s\n"
                      % (label, port, req, respText))
open(donef, "w").write("done\n")
PY
}

# --- the temporary downstream caller -------------------------------------------------------------

driver_source() {
  cat >"$1" <<'LEAN'
import LeanIn.Net.Tcp
import LeanIn.Runtime.Net
import LeanIn.Async

open LeanIn

/-!
# The pinned client's public-boundary driver

A downstream Lean caller: it imports `LeanIn.Net.Tcp` and drives only the public `PinnedClient` operations
(`connect`, `recv`, `send`, `sendAll`, `close`), the public carrier entries (`Runtime.withCarrierLoop`,
`Runtime.runOn`), the public executor/carrier entries (`Sched.Executor.new`, `Runtime.startCarriers`,
`Runtime.fired`, `Sched.Executor.pushPinnedRaw`), and public `Task` items. It reads no connection, owner or
lifecycle field. Peers are local loopback processes the shell fixture starts; ordering between the caller and a
peer is carried by a named FIFO the caller writes after the operation result it must follow, and ordering between
carriers is carried by one-shot mutex/condition-variable gates. It prints one structured record per scenario; the
shell fixture owns every assertion.
-/

namespace PinnedClientContract

private abbrev EA := LeanIn.Task.EAsync LeanIn.Net.Error

private def ioAct {α : Type} (act : IO α) : EA α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def netWord : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def netText : LeanIn.Net.Error → String
  | .connect m => "connect: " ++ m
  | .dns m     => "dns: " ++ m
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io m      => "io: " ++ m

private def resultWords {α : Type} (r : Except LeanIn.Net.Error α) : String :=
  match r with
  | .ok _    => "ok"
  | .error e => netWord e

private def resultText {α : Type} (r : Except LeanIn.Net.Error α) : String :=
  match r with
  | .ok _    => "none"
  | .error e => netText e

private def captureNet {α : Type} (a : EA α) : EA (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

-- --- gates and storage ---------------------------------------------------------------------------

private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event :=
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit :=
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit :=
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def writeLine (path text : String) : IO Unit :=
  IO.FS.withFile path .write fun h => h.putStrLn text

private def writeGate (path : String) : IO Unit :=
  writeLine path "go"

private def put {α : Type} (m : Std.Mutex (Option α)) (v : α) : IO Unit :=
  m.atomically do set (some v)

private def take {α : Type} (m : Std.Mutex (Option α)) : IO (Option α) :=
  m.atomically get

private def failSetup (m : Std.Mutex (Option String)) (message : String) : IO Unit :=
  put m message

-- --- a started operation -------------------------------------------------------------------------

private def signalBefore {α : Type} (signal : LeanIn.Task.Join Unit) (op : LeanIn.Task.Async α) :
    LeanIn.Task.Async α :=
  ⟨fun k ctx => do
    LeanIn.Task.Join.resolveFirst signal ctx.resumeShared ()
    op.step k ctx⟩

private def awaitStart (signal : LeanIn.Task.Join Unit) : EA Unit := do
  let token ← ioAct LeanIn.Task.Cancel.new
  let _ ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨signal, token⟩))
  pure ()

private def freshSignal : EA (LeanIn.Task.Join Unit) := ioAct LeanIn.Task.Join.new

-- --- the two-carrier item shape ------------------------------------------------------------------

private def actorItem {α : Type} {cap : Nat} (cancel : LeanIn.Task.Cancel)
    (e : LeanIn.Sched.Executor LeanIn.Task.Item cap) (a : LeanIn.Task.Async α)
    (done : α → LeanIn.Task.Ctx → IO Unit) : LeanIn.Task.Item :=
  LeanIn.Task.Item.ofIndexed (some cancel) (fun i => LeanIn.Runtime.fired cancel e a done i)

private def noDone {α : Type} : α → LeanIn.Task.Ctx → IO Unit := fun _ _ => pure ()

end PinnedClientContract

namespace PinnedClientContract

open LeanIn.Net.Tcp

-- =================================================================================================
-- PC2 — owner connect, send and receive
-- =================================================================================================

private def runPC2 (port : UInt16) (gate : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed : Except String (String × String × String × String) ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e
          (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err =>
        -- The public connect outcome is an asserted field: the caller reports the typed failure in its own
        -- record and returns normally, so a public connect failure is the scenario's Then, not setup.
        return .ok ("error:" ++ netText err, "not-run", "not-run", "not-run")
      | .ok pc =>
        match ← LeanIn.Runtime.runOn lp e (PinnedClient.send pc "probe".toUTF8) with
        | .error err =>
          writeGate gate
          return .ok ("ok", netWord err, netText err, "none")
        | .ok () =>
          writeGate gate
          match ← LeanIn.Runtime.runOn lp e (PinnedClient.recv pc 64) with
          | .error err => return .ok ("ok", "ok", "none", netText err)
          | .ok none => return .ok ("ok", "ok", "none", "eof")
          | .ok (some bytes) =>
            let _ ← LeanIn.Runtime.runOn lp e (PinnedClient.close pc)
            return .ok ("ok", "ok", "none", String.fromUTF8! bytes)
  match observed with
  | .error message => IO.eprintln s!"PC2 setup: {message}"; return 2
  | .ok (conn, sent, detail, received) =>
    IO.println s!"PC2|client|key={port}|connect={conn}|send={sent}|sendDetail={detail}|received={received}"
    return 0

-- =================================================================================================
-- PC3U — an unbound async caller is refused and the owner's single marker is unchanged
-- =================================================================================================

private structure PC3UObs where
  marker    : String
  ownerSend : String
  ack       : String
  send      : String
  detail    : String
  close     : String

/-- The async caller's boundary: public `LeanIn.Async.awaitOp` awaits the operation with the unbound context it
constructs, and the caller records the result the await resumed with. -/
private def awaitUnbound (push : LeanIn.Task.Item → BaseIO Unit) (pc : PinnedClient)
    (data : ByteArray) : IO (Option (Except LeanIn.Net.Error Unit)) := do
  let cell ← IO.mkRef (none : Option (Except LeanIn.Net.Error Unit))
  LeanIn.Async.awaitOp push (PinnedClient.send pc data) (fun r => cell.set (some r))
  cell.get

private def runPC3U (port : UInt16) (ack : String) : IO UInt32 := do
  let marker : ByteArray := "unbound-marker".toUTF8
  let markerText := String.fromUTF8! marker
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed : PC3UObs ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err =>
        -- The public connect outcome is a recorded Then field, not setup: report the typed failure in the
        -- same record shape and touch no peer.
        return { marker := markerText, ownerSend := "not-run", ack := "not-run",
                 send := netWord err, detail := netText err, close := "not-run" }
      | .ok pc =>
        let ownerSend ← LeanIn.Runtime.runOn lp e (PinnedClient.send pc marker)
        -- The acknowledgement proves the peer read the owner's marker before the unbound call: this read
        -- blocks until the peer opens the FIFO after that read.
        let ackText ← try
            IO.FS.readFile ack
          catch _ => pure "missing"
        let awaited ← awaitUnbound (LeanIn.Runtime.sharedPush e) pc marker
        let closed ← LeanIn.Runtime.runOn lp e (PinnedClient.close pc)
        return { marker := markerText, ownerSend := resultWords ownerSend,
                 ack := (if ackText == "read\n" then "read" else "missing"),
                 send := (match awaited with | some r => resultWords r | none => "none"),
                 detail := (match awaited with | some r => resultText r | none => "none"),
                 close := resultWords closed }
  IO.println s!"PC3U|client|marker={observed.marker}|ownerSend={observed.ownerSend}|ack={observed.ack}|send={observed.send}|detail={observed.detail}|close={observed.close}"
  return 0

-- =================================================================================================
-- PC4D — one read parks, a second read is .busy, and a write is admitted beside it
-- =================================================================================================

private structure PC4DObs where
  pc     : PinnedClient
  second : Except LeanIn.Net.Error (Option ByteArray)
  sent   : Except LeanIn.Net.Error Unit
  read   : LeanIn.Task.Task (Except LeanIn.Net.Error (Option ByteArray))

private def runPC4D (port : UInt16) (gate : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed : Except String (Except LeanIn.Net.Error (Option ByteArray) ×
      Except LeanIn.Net.Error Unit × String) ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err => return .error s!"connect: {netText err}"
      | .ok pc =>
        let start : EA PC4DObs := do
          let sig ← freshSignal
          let h ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.spawn (signalBefore sig (PinnedClient.recv pc 64)))
          awaitStart sig
          let second ← captureNet (PinnedClient.recv pc 64)
          let sent ← captureNet (PinnedClient.send pc "duplex-check".toUTF8)
          return { pc := pc, second := second, sent := sent, read := h }
        match ← LeanIn.Runtime.runOn lp e start with
        | .error err => return .error s!"the caller did not reach its operations: {netText err}"
        | .ok obs =>
          writeGate gate
          match ← LeanIn.Runtime.runOn lp e
              (show EA (Option ByteArray) from LeanIn.Task.Async.await obs.read) with
          | .error err =>
            -- The parked public read's failure is the scenario's own outcome, not setup: record its typed
            -- text as the received value, close so the peer drain can finish, and return the record.
            let _ ← LeanIn.Runtime.runOn lp e (PinnedClient.close obs.pc)
            return .ok (obs.second, obs.sent, netText err)
          | .ok none => return .ok (obs.second, obs.sent, "eof")
          | .ok (some bytes) =>
            let _ ← LeanIn.Runtime.runOn lp e (PinnedClient.close obs.pc)
            return .ok (obs.second, obs.sent, String.fromUTF8! bytes)
  match observed with
  | .error message => IO.eprintln s!"PC4D setup: {message}"; return 2
  | .ok (second, sent, received) =>
    IO.println s!"PC4D|client|secondRead={resultWords second}|send={resultWords sent}|received={received}"
    return 0

-- =================================================================================================
-- PC4W — a 16 MiB write is parked and a second write is refused as .busy
-- =================================================================================================

private def runPC4W (port : UInt16) (gate : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let writeDone ← IO.mkRef false
  let observed : Except String (String × Bool × String × String) ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err => return .error s!"connect: {netText err}"
      | .ok pc =>
        let chunk : ByteArray := ByteArray.mk (Array.replicate (1024 * 1024) (0x5A : UInt8))
        let chunks : Array ByteArray := Array.replicate 16 chunk
        let writeRun : LeanIn.Task.Async (Except LeanIn.Net.Error Unit) :=
          ⟨fun k ctx => (PinnedClient.sendAll pc chunks).step
            (fun r ctx' => do writeDone.set true; k r ctx') ctx⟩
        let start : EA (LeanIn.Task.Task (Except LeanIn.Net.Error Unit) ×
            Except LeanIn.Net.Error Unit × Bool) := do
          let sig ← freshSignal
          let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (signalBefore sig writeRun))
          awaitStart sig
          let doneBefore ← ioAct writeDone.get
          let second ← captureNet (PinnedClient.send pc "second".toUTF8)
          return (h, second, doneBefore)
        match ← LeanIn.Runtime.runOn lp e start with
        | .error err => return .error s!"the caller did not reach its operations: {netText err}"
        | .ok (h, second, doneBefore) =>
          writeGate gate
          match ← LeanIn.Runtime.runOn lp e
              (show EA Unit from LeanIn.Task.Async.await h) with
          | .error err => return .ok (resultWords second, doneBefore, "error", netText err)
          | .ok () =>
            let _ ← LeanIn.Runtime.runOn lp e (PinnedClient.close pc)
            return .ok (resultWords second, doneBefore, "ok", "none")
  match observed with
  | .error message => IO.eprintln s!"PC4W setup: {message}"; return 2
  | .ok (second, doneBefore, first, firstDetail) =>
    if doneBefore then
      IO.eprintln "PC4W setup: the first write had already completed when the second call was made"
      return 2
    IO.println s!"PC4W|client|secondSend={second}|firstWrite={first}|firstDetail={firstDetail}"
    return 0

-- =================================================================================================
-- PC4C — three closes on one handle elect one leader; a new send after release is .closed
-- =================================================================================================

private structure PC4CObs where
  r1    : Except LeanIn.Net.Error Unit
  r2    : Except LeanIn.Net.Error Unit
  r3    : Except LeanIn.Net.Error Unit
  after : Except LeanIn.Net.Error Unit

private def runPC4C (port : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed : Except String PC4CObs ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err => return .error s!"connect: {netText err}"
      | .ok pc =>
        let start : EA PC4CObs := do
          let h1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (PinnedClient.close pc))
          let h2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (PinnedClient.close pc))
          let h3 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (PinnedClient.close pc))
          let r1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h1)
          let r2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h2)
          let r3 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h3)
          let after ← captureNet (PinnedClient.send pc "after".toUTF8)
          return { r1 := r1, r2 := r2, r3 := r3, after := after }
        match ← LeanIn.Runtime.runOn lp e start with
        | .error err => return .error s!"the closes could not be observed: {netText err}"
        | .ok obs => return .ok obs
  match observed with
  | .error message => IO.eprintln s!"PC4C setup: {message}"; return 2
  | .ok obs =>
    IO.println s!"PC4C|client|close1={resultWords obs.r1}|close2={resultWords obs.r2}|close3={resultWords obs.r3}|afterRelease={resultWords obs.after}"
    return 0

-- =================================================================================================
-- PC4L — a send queued while native close acknowledgement is pending is .busy, then terminal .closed
-- =================================================================================================

private structure PC4LObs where
  close    : Except LeanIn.Net.Error Unit
  during   : Except LeanIn.Net.Error Unit
  after    : Except LeanIn.Net.Error Unit

private def runPC4L (port : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed : Except String PC4LObs ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err => return .error s!"connect: {netText err}"
      | .ok pc =>
        let start : EA PC4LObs := do
          -- The local route is the LIFO slot, so the later queue is served first: the send is enqueued
          -- before the close, and the close therefore leads and parks for the native acknowledgement
          -- before the queued send reaches public admission.
          let hs ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.spawn (PinnedClient.send pc "during".toUTF8))
          let hc ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (PinnedClient.close pc))
          let rc ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hc)
          let rs ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hs)
          let after ← captureNet (PinnedClient.send pc "after".toUTF8)
          return { close := rc, during := rs, after := after }
        match ← LeanIn.Runtime.runOn lp e start with
        | .error err => return .error s!"the close window could not be observed: {netText err}"
        | .ok obs => return .ok obs
  match observed with
  | .error message => IO.eprintln s!"PC4L setup: {message}"; return 2
  | .ok obs =>
    IO.println s!"PC4L|client|close={resultWords obs.close}|duringClose={resultWords obs.during}|afterRelease={resultWords obs.after}"
    return 0

-- =================================================================================================
-- PC5 — two live handles on one owner keep their own connection and lifecycle
-- =================================================================================================

private structure PC5Start where
  p1 : PinnedClient
  p2 : PinnedClient
  s1 : Except LeanIn.Net.Error Unit
  s2 : Except LeanIn.Net.Error Unit
  h1 : LeanIn.Task.Task (Except LeanIn.Net.Error (Option ByteArray))
  h2 : LeanIn.Task.Task (Except LeanIn.Net.Error (Option ByteArray))

private structure PC5Obs where
  q1 : String
  q2 : String
  s1 : String
  s2 : String
  r1 : Except LeanIn.Net.Error (Option ByteArray)
  r2 : Except LeanIn.Net.Error (Option ByteArray)

private def readText : Except LeanIn.Net.Error (Option ByteArray) → String
  | .ok (some bytes) => String.fromUTF8! bytes
  | .ok none => "eof"
  | .error e => netText e

private def runPC5 (port1 port2 : UInt16) (gate1 gate2 : String) : IO UInt32 := do
  let req1 : ByteArray := "one".toUTF8
  let req2 : ByteArray := "two".toUTF8
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed : Except String PC5Obs ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e
          (PinnedClient.connect (LeanIn.Runtime.loopback port1)) with
      | .error err => return .error s!"client1 connect: {netText err}"
      | .ok p1 =>
        match ← LeanIn.Runtime.runOn lp e
            (PinnedClient.connect (LeanIn.Runtime.loopback port2)) with
        | .error err => return .error s!"client2 connect: {netText err}"
        | .ok p2 =>
          let start : EA PC5Start := do
            let s1 ← captureNet (PinnedClient.send p1 req1)
            let s2 ← captureNet (PinnedClient.send p2 req2)
            let sig1 ← freshSignal
            let h1 ← LeanIn.Task.EAsync.ofAsync
              (LeanIn.Task.Async.spawn (signalBefore sig1 (PinnedClient.recv p1 64)))
            awaitStart sig1
            let sig2 ← freshSignal
            let h2 ← LeanIn.Task.EAsync.ofAsync
              (LeanIn.Task.Async.spawn (signalBefore sig2 (PinnedClient.recv p2 64)))
            awaitStart sig2
            return { p1 := p1, p2 := p2, s1 := s1, s2 := s2, h1 := h1, h2 := h2 }
          match ← LeanIn.Runtime.runOn lp e start with
          | .error err => return .error s!"the caller did not reach its operations: {netText err}"
          | .ok st =>
            writeLine gate1 (resultWords st.s1)
            writeLine gate2 (resultWords st.s2)
            let r1 ← LeanIn.Runtime.runOn lp e
              (show EA (Option ByteArray) from LeanIn.Task.Async.await st.h1)
            let r2 ← LeanIn.Runtime.runOn lp e
              (show EA (Option ByteArray) from LeanIn.Task.Async.await st.h2)
            let _ ← LeanIn.Runtime.runOn lp e (PinnedClient.close st.p1)
            let _ ← LeanIn.Runtime.runOn lp e (PinnedClient.close st.p2)
            return .ok { q1 := String.fromUTF8! req1, q2 := String.fromUTF8! req2,
                         s1 := resultWords st.s1, s2 := resultWords st.s2, r1 := r1, r2 := r2 }
  match observed with
  | .error message => IO.eprintln s!"PC5 setup: {message}"; return 2
  | .ok obs =>
    IO.println s!"PC5|client|client1Request={obs.q1}|client1Sent={obs.s1}|client1Received={readText obs.r1}|client2Request={obs.q2}|client2Sent={obs.s2}|client2Received={readText obs.r2}"
    return 0

-- =================================================================================================
-- PC7 — a released handle refuses a new operation as .closed
-- =================================================================================================

private def runPC7 (port : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed : Except String (String × String) ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err => return .error s!"connect: {netText err}"
      | .ok pc =>
        match ← LeanIn.Runtime.runOn lp e (PinnedClient.close pc) with
        | .error err => return .ok (netText err, "not-run")
        | .ok () =>
          match ← LeanIn.Runtime.runOn lp e (PinnedClient.recv pc 64) with
          | .error err => return .ok ("ok", netWord err)
          | .ok _ => return .ok ("ok", "ok")
  match observed with
  | .error message => IO.eprintln s!"PC7 setup: {message}"; return 2
  | .ok (closed, after) =>
    IO.println s!"PC7|client|close={closed}|afterClose={after}"
    return 0

-- =================================================================================================
-- PC6s / PC6d — the public Transport dictionary keeps a stopped or expired read's outcome
-- =================================================================================================

private def payloadHex (bytes : ByteArray) : String :=
  let digit (n : Nat) : Char :=
    if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)
  String.mk (bytes.toList.flatMap fun b =>
    let v := b.toNat
    [digit (v / 16), digit (v % 16)])

private def outerShape : Except LeanIn.Net.Error (Option (Option ByteArray)) → String
  | .ok none => "none"
  | .ok (some none) => "eof"
  | .ok (some (some _)) => "some"
  | .error e => netWord e

private def retainedPayload : Except LeanIn.Net.Error (Option (Option ByteArray)) → String
  | .ok (some (some bytes)) => payloadHex bytes
  | _ => "-"

/-- The clock adapter: on the expiry `sleep` it resolves the queued driver's cell and then delegates to the
`HarnessClock`. The driver runs on this same single carrier, so it cannot advance the harness instant until the
delegated step has armed the deadline and yielded. -/
private def clockAdapter (hc : LeanIn.Runtime.HarnessClock) (entered : LeanIn.Task.Join Unit) :
    LeanIn.Runtime.Clock :=
  let base := LeanIn.Runtime.HarnessClock.clock hc
  { base with
    sleep := fun d => ⟨fun k ctx => do
      LeanIn.Task.Join.resolveFirst entered ctx.resumeShared ()
      (base.sleep d).step k ctx⟩ }

private structure PC6Obs where
  first : Except LeanIn.Net.Error (Option (Option ByteArray))
  later : Except LeanIn.Net.Error (Option (Option ByteArray))

private def runPC6 (id : String) (port : UInt16) (gate ack : String) (withDeadline : Bool) :
    IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let advanced ← IO.mkRef false
  let outcome : Except String (String × PC6Obs) ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err =>
        -- A public connect failure is the scenario's own recorded outcome, not setup.
        return .ok ("connect:" ++ netWord err, { first := .error err, later := .error err })
      | .ok pc =>
        let body : EA PC6Obs := do
          let hooks ← ioAct LeanIn.Runtime.Hooks.new
          let hc ← ioAct LeanIn.Runtime.HarnessClock.new
          let entered ← ioAct LeanIn.Task.Join.new
          let clock := clockAdapter hc entered
          -- The one When input: a Task.Task Unit whose Join is already resolved, or one left unresolved.
          let stop1Join ← ioAct LeanIn.Task.Join.new
          let stop1Cancel ← ioAct LeanIn.Task.Cancel.new
          if withDeadline then
            pure ()
          else
            ioAct (LeanIn.Task.Join.resolveFirst stop1Join (LeanIn.Runtime.sharedPush e) ())
          let stop1 : LeanIn.Task.Task Unit := ⟨stop1Join, stop1Cancel⟩
          if withDeadline then
            let driverCancel ← ioAct LeanIn.Task.Cancel.new
            let driver : LeanIn.Task.Async Unit := do
              let _ ← LeanIn.Task.Async.await
                (show LeanIn.Task.Task Unit from ⟨entered, driverCancel⟩)
              let moved ← LeanIn.Runtime.HarnessClock.advance hc
              advanced.set moved
            let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn driver)
            pure ()
          else pure ()
          let deadline : Option Std.Time.Millisecond.Offset :=
            if withDeadline then some 1 else none
          let dict := PinnedClient.transport
          let first ← LeanIn.Task.EAsync.ofAsync (dict.recv? hooks clock pc stop1 deadline)
          -- The public observation of the state left by that one call: release the peer, read the write
          -- acknowledgement opened only after its sendall attempt, then query again.
          ioAct (writeGate gate)
          let acknowledged ← ioAct (IO.FS.readFile ack)
          if acknowledged != "written\n" then
            throw (.io "the peer did not acknowledge its payload write")
          let stop2Join ← ioAct LeanIn.Task.Join.new
          let stop2Cancel ← ioAct LeanIn.Task.Cancel.new
          let stop2 : LeanIn.Task.Task Unit := ⟨stop2Join, stop2Cancel⟩
          let later ← LeanIn.Task.EAsync.ofAsync (dict.recv? hooks clock pc stop2 none)
          let _ ← LeanIn.Task.EAsync.ofAsync (PinnedClient.close pc)
          return { first := first, later := later }
        match ← LeanIn.Runtime.runOn lp e body with
        | .error err => return .error s!"the caller did not reach its receives: {netText err}"
        | .ok obs => return .ok ("", obs)
  match outcome with
  | .error message => IO.eprintln s!"{id} setup: {message}"; return 2
  | .ok (connectFailure, obs) =>
    if connectFailure.isEmpty && withDeadline then
      unless ← advanced.get do
        IO.eprintln s!"{id} setup: the queued driver did not advance the harness clock"
        return 2
    if connectFailure.isEmpty then
      IO.println s!"{id}|client|first={outerShape obs.first}|later={outerShape obs.later}|received={retainedPayload obs.later}"
    else
      IO.println s!"{id}|client|first={connectFailure}|later=not-run|received=-"
    return 0

end PinnedClientContract

namespace PinnedClientContract

open LeanIn.Net.Tcp

-- =================================================================================================
-- The two-carrier shape: worker 0 owns the handle, worker 1 is the foreign caller
-- =================================================================================================

private abbrev Ex := LeanIn.Runtime.Executor 256

private structure TwoCarriers where
  e        : Ex
  carriers : LeanIn.Runtime.Carriers 256

private def startTwo : IO TwoCarriers := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  return { e := e, carriers := carriers }

private def stopTwo (t : TwoCarriers) : IO Unit := do
  t.carriers.stop
  t.carriers.join

private def ownerConnect (t : TwoCarriers) (port : UInt16) (store : Std.Mutex (Option PinnedClient))
    (done : Event) (setupErr : Std.Mutex (Option String)) (after : PinnedClient → IO Unit := fun _ => pure ()) :
    IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 0 (actorItem cancel t.e (PinnedClient.connect (LeanIn.Runtime.loopback port))
    (fun r _ => do
      match r with
      | .ok pc => put store pc; after pc; done.signal
      | .error err => failSetup setupErr s!"connect: {netText err}"; done.signal))

-- =================================================================================================
-- PC3R — a foreign recv is refused; the owner then receives the peer's control payload
-- =================================================================================================

private def runPC3R (port : UInt16) (gate : String) : IO UInt32 := do
  let t ← startTwo
  let setupErr ← Std.Mutex.new (none : Option String)
  let store ← Std.Mutex.new (none : Option PinnedClient)
  let connected ← Event.new
  let foreignDone ← Event.new
  let controlDone ← Event.new
  let foreignResult ← Std.Mutex.new (none : Option String)
  let foreignDetail ← Std.Mutex.new (none : Option String)
  let controlResult ← Std.Mutex.new (none : Option String)
  ownerConnect t port store connected setupErr
  connected.wait
  if let some message ← take setupErr then
    stopTwo t
    IO.eprintln s!"PC3R setup: {message}"
    return 2
  let fc ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 1 (actorItem fc t.e
    (show EA Unit from do
      match ← ioAct (take store) with
      | none => throw (.io "the handle was not published")
      | some pc =>
        let r ← captureNet (PinnedClient.recv pc 64)
        ioAct do
          put foreignResult (resultWords r)
          put foreignDetail (resultText r)
          foreignDone.signal)
    noDone)
  foreignDone.wait
  writeGate gate
  let oc ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 0 (actorItem oc t.e
    (show EA Unit from do
      match ← ioAct (take store) with
      | none => throw (.io "the handle was not published")
      | some pc =>
        let r ← captureNet (PinnedClient.recv pc 64)
        ioAct do
          put controlResult (readText r)
          controlDone.signal)
    noDone)
  controlDone.wait
  stopTwo t
  let foreign := (← take foreignResult).getD "none"
  let detail := (← take foreignDetail).getD "none"
  let control := (← take controlResult).getD "none"
  IO.println s!"PC3R|client|op=recv|result={foreign}|detail={detail}|ownerReceived={control}"
  return 0

-- =================================================================================================
-- PC3S / PC3A — a foreign write is refused; the owner's own control write is the detector's control
-- =================================================================================================

private structure WritePeerObs where
  control : String
  subject : String

private def runPC3Write (id : String) (port : UInt16) (useAll : Bool) : IO UInt32 := do
  let t ← startTwo
  let setupErr ← Std.Mutex.new (none : Option String)
  let store ← Std.Mutex.new (none : Option PinnedClient)
  let controlConnected ← Event.new
  let controlResult ← Std.Mutex.new (none : Option String)
  let connected ← Event.new
  let foreignDone ← Event.new
  let foreignResult ← Std.Mutex.new (none : Option String)
  let foreignDetail ← Std.Mutex.new (none : Option String)
  let subjectClosed ← Event.new
  let buffers : Array ByteArray := #["foreign-".toUTF8, "marker".toUTF8]
  let marker : ByteArray := "foreign-marker".toUTF8
  -- The owner's affirmative control on its own connection: the same public operation, the same marker.
  let cc ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 0 (actorItem cc t.e
    (show EA Unit from do
      let cr ← LeanIn.Task.EAsync.ofAsync (PinnedClient.connect (LeanIn.Runtime.loopback port))
      match cr with
      | .error err =>
        -- A control-handle connect failure is fixture setup: record it and signal so the caller never waits
        -- for a watchdog.
        ioAct do
          failSetup setupErr s!"control connect: {netText err}"
          controlConnected.signal
      | .ok pc =>
        let sent ←
          if useAll then captureNet (PinnedClient.sendAll pc buffers)
          else captureNet (PinnedClient.send pc marker)
        let closed ← captureNet (PinnedClient.close pc)
        ioAct do
          put controlResult (resultWords sent ++ ":" ++ resultWords closed)
          controlConnected.signal)
    noDone)
  controlConnected.wait
  if let some message ← take setupErr then
    stopTwo t
    IO.eprintln s!"{id} setup: {message}"
    return 2
  -- The subject connection, published for the foreign caller.
  ownerConnect t port store connected setupErr
  connected.wait
  if let some message ← take setupErr then
    stopTwo t
    IO.eprintln s!"{id} setup: {message}"
    return 2
  let fc ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 1 (actorItem fc t.e
    (show EA Unit from do
      match ← ioAct (take store) with
      | none => throw (.io "the handle was not published")
      | some pc =>
        let r ←
          if useAll then captureNet (PinnedClient.sendAll pc buffers)
          else captureNet (PinnedClient.send pc marker)
        ioAct do
          put foreignResult (resultWords r)
          put foreignDetail (resultText r)
          foreignDone.signal)
    noDone)
  foreignDone.wait
  let sc ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 0 (actorItem sc t.e
    (show EA Unit from do
      match ← ioAct (take store) with
      | none => throw (.io "the handle was not published")
      | some pc =>
        let _ ← captureNet (PinnedClient.close pc)
        ioAct subjectClosed.signal)
    noDone)
  subjectClosed.wait
  stopTwo t
  let control := (← take controlResult).getD "none"
  let foreign := (← take foreignResult).getD "none"
  let detail := (← take foreignDetail).getD "none"
  let opName := if useAll then "sendAll" else "send"
  IO.println s!"{id}|client|op={opName}|result={foreign}|detail={detail}|control={control}"
  return 0

-- =================================================================================================
-- PC3C — a foreign close is refused; the owner still exchanges and closes the same handle
-- =================================================================================================

private def runPC3C (port : UInt16) (resultGate : String) : IO UInt32 := do
  let t ← startTwo
  let setupErr ← Std.Mutex.new (none : Option String)
  let store ← Std.Mutex.new (none : Option PinnedClient)
  let connected ← Event.new
  let foreignDone ← Event.new
  let foreignResult ← Std.Mutex.new (none : Option String)
  let foreignDetail ← Std.Mutex.new (none : Option String)
  let controlDone ← Event.new
  let controlResult ← Std.Mutex.new (none : Option String)
  ownerConnect t port store connected setupErr
  connected.wait
  if let some message ← take setupErr then
    stopTwo t
    IO.eprintln s!"PC3C setup: {message}"
    return 2
  let fc ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 1 (actorItem fc t.e
    (show EA Unit from do
      match ← ioAct (take store) with
      | none => throw (.io "the handle was not published")
      | some pc =>
        let r ← captureNet (PinnedClient.close pc)
        ioAct do
          put foreignResult (resultWords r)
          put foreignDetail (resultText r)
          foreignDone.signal)
    noDone)
  foreignDone.wait
  let oc ← LeanIn.Task.Cancel.new
  t.e.pushPinnedRaw 0 (actorItem oc t.e
    (show EA Unit from do
      match ← ioAct (take store) with
      | none => throw (.io "the handle was not published")
      | some pc =>
        let sent ← captureNet (PinnedClient.send pc "req".toUTF8)
        ioAct (writeLine resultGate (resultWords sent))
        let received ← captureNet (PinnedClient.recv pc 64)
        let closed ← captureNet (PinnedClient.close pc)
        ioAct do
          put controlResult ((resultWords sent ++ ":" ++ readText received ++ ":" ++ resultWords closed))
          controlDone.signal)
    noDone)
  controlDone.wait
  stopTwo t
  let foreign := (← take foreignResult).getD "none"
  let detail := (← take foreignDetail).getD "none"
  let control := (← take controlResult).getD "none"
  IO.println s!"PC3C|client|op=close|result={foreign}|detail={detail}|ownerExchange={control}"
  return 0

-- =================================================================================================
-- PC3X — the same worker index of another live executor is foreign
-- =================================================================================================

private def runPC3X (port : UInt16) (controlRecord ack : String) : IO UInt32 := do
  let a ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let b ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let cb ← LeanIn.Runtime.startCarriers b 1
  let store ← Std.Mutex.new (none : Option PinnedClient)
  let foreignResult ← Std.Mutex.new (none : Option String)
  let foreignDetail ← Std.Mutex.new (none : Option String)
  let ownerResult ← Std.Mutex.new (none : Option String)
  let observed : Except String (String × String × String) ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp a (PinnedClient.connect (LeanIn.Runtime.loopback port)) with
      | .error err => return .error s!"connect: {netText err}"
      | .ok pc =>
        put store pc
        -- The separate detector-control stream must be positive before the foreign call: the peer opens this
        -- acknowledgement only after applying the one detector to its own loopback stream.
        let acknowledged ←
          try IO.FS.readFile ack
          catch _ => pure "missing"
        let control ←
          try IO.FS.readFile controlRecord
          catch _ => pure ""
        unless acknowledged == "seen\n" && control == "foreignMarkerControlSeen=true\n" do
          return .error "the detector control was not seen"
        -- The second executor's worker 0 runs the foreign call on its own dedicated carrier loop. The first
        -- executor's worker 0 keeps driving the caller's carrier loop while that foreign call is in flight,
        -- so a foreign write that reached the owner's completion path would be applied by the owner loop.
        let foreignDone ← LeanIn.Task.Join.new
        let foreignCancel ← LeanIn.Task.Cancel.new
        let foreignRun : EA Unit := do
          match ← ioAct (take store) with
          | none => throw (.io "the handle was not published")
          | some pc2 =>
            let r ← captureNet (PinnedClient.send pc2 "foreign-marker\n".toUTF8)
            ioAct do
              put foreignResult (resultWords r)
              put foreignDetail (resultText r)
              LeanIn.Task.Join.resolveFirst foreignDone (LeanIn.Runtime.sharedPush a) ()
        b.pushPinnedRaw 0 (actorItem foreignCancel b foreignRun noDone)
        let waiterToken ← LeanIn.Task.Cancel.new
        match ← LeanIn.Runtime.runOn lp a
            (show EA Unit from
              LeanIn.Task.EAsync.ofAsync
                (LeanIn.Task.Async.await
                  (show LeanIn.Task.Task Unit from ⟨foreignDone, waiterToken⟩))) with
        | .error err => return .error s!"the foreign call did not finish: {netText err}"
        | .ok () =>
          let ownerRun : EA Unit := do
            match ← ioAct (take store) with
            | none => throw (.io "the handle was not published")
            | some pc2 =>
              let sent ← captureNet (PinnedClient.send pc2 "owner-control\n".toUTF8)
              let ended ← captureNet (PinnedClient.send pc2 "end\n".toUTF8)
              let closed ← captureNet (PinnedClient.close pc2)
              ioAct do
                put ownerResult
                  (resultWords sent ++ ":" ++ resultWords ended ++ ":" ++ resultWords closed)
          match ← LeanIn.Runtime.runOn lp a ownerRun with
          | .error err => return .error s!"the owner writes did not finish: {netText err}"
          | .ok () =>
            return .ok ((← take foreignResult).getD "none",
                        (← take foreignDetail).getD "none",
                        (← take ownerResult).getD "none")
  cb.stop
  cb.join
  match observed with
  | .error message => IO.eprintln s!"PC3X setup: {message}"; return 2
  | .ok (foreign, detail, owner) =>
    IO.println s!"PC3X|foreign|send={foreign}|detail={detail}|ownerWrites={owner}"
    return 0

end PinnedClientContract

namespace PinnedClientContract

private def portOf? (s : String) : Option UInt16 :=
  match s.toNat? with
  | some n => if n <= 65535 then some n.toUInt16 else none
  | none => none

end PinnedClientContract

public def main (args : List String) : IO UInt32 := do
  let dispatch (port : String) (k : UInt16 → IO UInt32) (what : String) : IO UInt32 :=
    match PinnedClientContract.portOf? port with
    | some p => k p
    | none => do
        IO.eprintln s!"{what}: bad port"
        return 2
  match args with
  | "PC2" :: port :: gate :: _ => dispatch port (fun p => PinnedClientContract.runPC2 p gate) "PC2"
  | "PC3R" :: port :: gate :: _ => dispatch port (fun p => PinnedClientContract.runPC3R p gate) "PC3R"
  | "PC3S" :: port :: _ => dispatch port (fun p => PinnedClientContract.runPC3Write "PC3S" p false) "PC3S"
  | "PC3A" :: port :: _ => dispatch port (fun p => PinnedClientContract.runPC3Write "PC3A" p true) "PC3A"
  | "PC3C" :: port :: resultGate :: _ =>
      dispatch port (fun p => PinnedClientContract.runPC3C p resultGate) "PC3C"
  | "PC3X" :: port :: controlRecord :: ack :: _ =>
      dispatch port (fun p => PinnedClientContract.runPC3X p controlRecord ack) "PC3X"
  | "PC3U" :: port :: ack :: _ => dispatch port (fun p => PinnedClientContract.runPC3U p ack) "PC3U"
  | "PC4D" :: port :: gate :: _ => dispatch port (fun p => PinnedClientContract.runPC4D p gate) "PC4D"
  | "PC4W" :: port :: gate :: _ => dispatch port (fun p => PinnedClientContract.runPC4W p gate) "PC4W"
  | "PC4C" :: port :: _ => dispatch port (fun p => PinnedClientContract.runPC4C p) "PC4C"
  | "PC4L" :: port :: _ => dispatch port (fun p => PinnedClientContract.runPC4L p) "PC4L"
  | "PC5" :: p1 :: p2 :: g1 :: g2 :: _ =>
      match PinnedClientContract.portOf? p1, PinnedClientContract.portOf? p2 with
      | some a, some b => PinnedClientContract.runPC5 a b g1 g2
      | _, _ => IO.eprintln "PC5: bad port"; return 2
  | "PC6s" :: port :: gate :: ack :: _ =>
      dispatch port (fun p => PinnedClientContract.runPC6 "PC6s" p gate ack false) "PC6s"
  | "PC6d" :: port :: gate :: ack :: _ =>
      dispatch port (fun p => PinnedClientContract.runPC6 "PC6d" p gate ack true) "PC6d"
  | "PC7" :: port :: _ => dispatch port (fun p => PinnedClientContract.runPC7 p) "PC7"
  | _ => IO.eprintln "pinned-client driver: unknown scenario"; return 2
LEAN
}

build_driver() {
  [ -f "$RSP" ] ||
    setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  driver_source "$tmp/PinnedClientContract.lean"
  bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/PinnedClientContract.c" \
    <"$tmp/PinnedClientContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the temporary caller did not compile" "$(tail -n 30 "$tmp/lean.log")"
  [ -s "$tmp/PinnedClientContract.c" ] || setup_error "the temporary caller produced no C output"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  bounded_build lake env leanc -o "$tmp/driver" "$tmp/PinnedClientContract.c" "@$tmp/link.rsp" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the temporary caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/driver" ] || setup_error "the temporary caller was not produced"
}

run_driver() {
  local rc
  bounded "$tmp/driver" "$@" >"$tmp/driver.out" 2>"$tmp/driver.err"
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "the temporary caller did not complete (exit $rc)" \
      "$(tail -n 20 "$tmp/driver.err")" "$(tail -n 10 "$tmp/driver.out")"
}

# --- PC1: the compiler is the consumer boundary --------------------------------------------------

compiler_rejection() {
  grep -Eq 'unknownIdentifier|invalidField|Unknown constant|Invalid field notation|invalid \{[.][.][.]\}|invalid pattern|inaccessible pattern|does not have a constructor|unknown constructor|not an inductive type|expected type is not of the form' "$1"
}

pc1() {
  local pr fr dr forge destructure
  cat >"$tmp/positive.lean" <<'LEAN'
import LeanIn.Net.Tcp

namespace PinnedClientConsumer

open LeanIn

def exchange (pc : LeanIn.Net.Tcp.PinnedClient) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Option ByteArray) := do
  LeanIn.Net.Tcp.PinnedClient.send pc "x".toUTF8
  LeanIn.Net.Tcp.PinnedClient.recv pc 8

end PinnedClientConsumer
LEAN
  cat >"$tmp/forge.lean" <<'LEAN'
import LeanIn.Net.Tcp

namespace PinnedClientForge

open LeanIn

def forge (conn : LeanIn.Runtime.Conn)
    (state : Std.Mutex LeanIn.Net.Tcp.PinnedClient.State) :
    LeanIn.Net.Tcp.PinnedClient :=
  { conn := conn, owner := 0, state := state }

end PinnedClientForge
LEAN
  cat >"$tmp/destructure.lean" <<'LEAN'
import LeanIn.Net.Tcp

namespace PinnedClientDestructure

open LeanIn

def ownerOf (pc : LeanIn.Net.Tcp.PinnedClient) : Nat :=
  match pc with
  | ⟨_, owner, _⟩ => owner

end PinnedClientDestructure
LEAN
  bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin <"$tmp/positive.lean" >"$tmp/positive.log" 2>&1
  pr=$?
  if [ "$pr" -ne 0 ]; then
    note "PC1|Then failed|consumer=rejected"
    sed 's/^/  /' "$tmp/positive.log" >&2
    exit 1
  fi
  bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin <"$tmp/forge.lean" >"$tmp/forge.log" 2>&1
  fr=$?
  bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin <"$tmp/destructure.lean" >"$tmp/destructure.log" 2>&1
  dr=$?
  forge=rejected
  if [ "$fr" -eq 0 ]; then
    forge=accepted
  else
    compiler_rejection "$tmp/forge.log" ||
      setup_error "PC1: the constructing module failed for a reason unrelated to representation availability" \
        "$(tail -n 10 "$tmp/forge.log")"
  fi
  destructure=rejected
  if [ "$dr" -eq 0 ]; then
    destructure=accepted
  else
    compiler_rejection "$tmp/destructure.log" ||
      setup_error "PC1: the pattern-matching module failed for a reason unrelated to representation availability" \
        "$(tail -n 10 "$tmp/destructure.log")"
  fi
  if [ "$forge" = accepted ] || [ "$destructure" = accepted ]; then
    note "PC1|Then failed|forge=$forge|destructure=$destructure"
    exit 1
  fi
  note "PC1|ok|consumer=accepted|forge=$forge|destructure=$destructure"
}

# --- PC2 -----------------------------------------------------------------------------------------

pc2() {
  local portf="$tmp/pc2.port" gate="$tmp/pc2.gate" recf="$tmp/pc2.rec" donef="$tmp/pc2.done"
  local rec body conn snd detail received port peer pkey preq presp
  mkfifo "$gate" || setup_error "PC2: could not create the peer gate"
  start_peer pc2 "$tmp/echo_peer.py" "$portf" "$gate" "$recf" "$donef" PC2
  wait_file "$portf" "PC2 peer"
  port="$(head -n 1 "$portf")"
  run_driver PC2 "$port" "$gate"
  rec="$(only_record PC2)"
  body="$(fields_of "$rec")"
  record_is "$body" key connect send sendDetail received ||
    setup_error "PC2: the caller record is not the expected shape" "record: [$rec]"
  bound_field conn connect "$body" PC2
  bound_field snd send "$body" PC2
  bound_field detail sendDetail "$body" PC2
  bound_field received received "$body" PC2
  if [ "$conn" != ok ]; then
    then_failed "PC2|Then failed|connect=$conn"
  fi
  if [ "$snd" != ok ]; then
    if [ "$snd" = io ] && [ "$detail" = "io: $(owner_refusal_for PinnedClient.send)" ]; then
      then_failed "PC2|Then failed|connect=ok|send=io-owner-refusal"
    fi
    then_failed "PC2|Then failed|connect=$conn|send=$snd"
  fi
  wait_peer "$donef" "PC2 peer"
  peer="$(peer_record "$recf" "PC2 peer")"
  body="$(fields_of "$peer")"
  record_is "$body" key request response ||
    setup_error "PC2: the peer record is not the expected shape" "record: [$peer]"
  bound_field pkey key "$body" PC2
  bound_field preq request "$body" PC2
  bound_field presp response "$body" PC2
  [ "$pkey" = "$port" ] ||
    then_failed "PC2|Then failed|key=$port|peerKey=$pkey"
  [ "$preq" = probe ] ||
    then_failed "PC2|Then failed|peerRequest=$preq"
  [ "$presp" = echo:probe ] ||
    then_failed "PC2|Then failed|peerResponse=$presp"
  [ "$received" = "$presp" ] ||
    then_failed "PC2|Then failed|received=$received|peerResponse=$presp"
  note "PC2|ok|key=$port|connect=ok|send=ok|received=$received"
}

# --- PC3R ----------------------------------------------------------------------------------------

pc3r() {
  local portf="$tmp/pc3r.port" gate="$tmp/pc3r.gate" recf="$tmp/pc3r.rec" donef="$tmp/pc3r.done"
  local rec body op result detail ownerReceived port peer sent
  mkfifo "$gate" || setup_error "PC3R: could not create the peer gate"
  start_peer pc3r "$tmp/recv_control_peer.py" "$portf" "$gate" "$recf" "$donef"
  wait_file "$portf" "PC3R peer"
  port="$(head -n 1 "$portf")"
  run_driver PC3R "$port" "$gate"
  rec="$(only_record PC3R)"
  body="$(fields_of "$rec")"
  record_is "$body" op result detail ownerReceived ||
    setup_error "PC3R: the caller record is not the expected shape" "record: [$rec]"
  bound_field op op "$body" PC3R
  bound_field result result "$body" PC3R
  bound_field detail detail "$body" PC3R
  bound_field ownerReceived ownerReceived "$body" PC3R
  if [ "$result" != io ] || [ "$detail" != "io: $(owner_refusal_for PinnedClient.recv)" ]; then
    if [ "$result" = busy ]; then
      then_failed "PC3R|Then failed|op=recv|expected=io|actual=busy"
    fi
    then_failed "PC3R|Then failed|op=recv|expected=io|actual=$result"
  fi
  wait_peer "$donef" "PC3R peer"
  peer="$(peer_record "$recf" "PC3R peer")"
  bound_field sent sent "$peer" PC3R
  [ "$sent" = recv-control ] ||
    then_failed "PC3R|Then failed|peerSent=$sent"
  [ "$ownerReceived" = "$sent" ] ||
    then_failed "PC3R|Then failed|ownerReceived=$ownerReceived|peerSent=$sent"
  note "PC3R|ok|op=recv|result=io|ownerReceived=$ownerReceived"
}

# --- PC3S and PC3A ------------------------------------------------------------------------------

pc3_write() {
  local id="$1" portf recf donef port rec body op result detail control peer controls subject
  local controlCount subjectCount
  portf="$tmp/$id.port"; recf="$tmp/$id.rec"; donef="$tmp/$id.done"
  start_peer "$id" "$tmp/two_connection_peer.py" "$portf" "$recf" "$donef" "$id"
  wait_file "$portf" "$id peer"
  port="$(head -n 1 "$portf")"
  run_driver "$id" "$port"
  rec="$(only_record "$id")"
  body="$(fields_of "$rec")"
  record_is "$body" op result detail control ||
    setup_error "$id: the caller record is not the expected shape" "record: [$rec]"
  bound_field op op "$body" "$id"
  bound_field result result "$body" "$id"
  bound_field detail detail "$body" "$id"
  bound_field control control "$body" "$id"
  if [ "$result" != io ] || [ "$detail" != "io: $(owner_refusal_for "PinnedClient.$op")" ]; then
    if [ "$result" = busy ]; then
      then_failed "$id|Then failed|op=$op|expected=io|actual=busy"
    fi
    then_failed "$id|Then failed|op=$op|expected=io|actual=$result"
  fi
  [ "$control" = ok:ok ] ||
    then_failed "$id|Then failed|op=$op|control=$control"
  wait_peer "$donef" "$id peer"
  peer="$(peer_record "$recf" "$id peer")"
  body="$(fields_of "$peer")"
  record_is "$body" control subject ||
    setup_error "$id: the peer record is not the expected shape" "record: [$peer]"
  bound_field controls control "$body" "$id"
  bound_field subject subject "$body" "$id"
  controlCount="$(count_marker "$controls")"
  [ "$controlCount" -eq 1 ] ||
    then_failed "$id|Then failed|op=$op|controlMarkerCount=$controlCount"
  subjectCount="$(count_marker "$subject")"
  if [ "$subjectCount" -ne 0 ]; then
    then_failed "$id|Then failed|op=$op|subjectMarkerCount=$subjectCount"
  fi
  note "$id|ok|op=$op|result=io|control=$control|controlMarkerCount=$controlCount|subjectMarkerCount=$subjectCount"
}

# --- PC3C ----------------------------------------------------------------------------------------

pc3c() {
  local portf="$tmp/pc3c.port" recf="$tmp/pc3c.rec" donef="$tmp/pc3c.done"
  local rec body op result detail exchange port peer request response
  mkfifo "$tmp/pc3c.result" || setup_error "PC3C: could not create the send-result gate"
  start_peer pc3c "$tmp/request_response_peer.py" "$portf" "$tmp/pc3c.result" "$recf" "$donef"
  wait_file "$portf" "PC3C peer"
  port="$(head -n 1 "$portf")"
  run_driver PC3C "$port" "$tmp/pc3c.result"
  rec="$(only_record PC3C)"
  body="$(fields_of "$rec")"
  record_is "$body" op result detail ownerExchange ||
    setup_error "PC3C: the caller record is not the expected shape" "record: [$rec]"
  bound_field op op "$body" PC3C
  bound_field result result "$body" PC3C
  bound_field detail detail "$body" PC3C
  bound_field exchange ownerExchange "$body" PC3C
  if [ "$result" != io ] || [ "$detail" != "io: $(owner_refusal_for PinnedClient.close)" ]; then
    if [ "$result" = busy ]; then
      then_failed "PC3C|Then failed|op=close|expected=io|actual=busy"
    fi
    then_failed "PC3C|Then failed|op=close|expected=io|actual=$result"
  fi
  wait_peer "$donef" "PC3C peer"
  peer="$(peer_record "$recf" "PC3C peer")"
  record_is "$peer" request response ||
    setup_error "PC3C: the peer record is not the expected shape" "record: [$peer]"
  bound_field request request "$peer" PC3C
  bound_field response response "$peer" PC3C
  [ "$request" = req ] ||
    then_failed "PC3C|Then failed|peerRequest=$request"
  [ "$response" = reply:req ] ||
    then_failed "PC3C|Then failed|peerResponse=$response"
  [ "$exchange" = "ok:$response:ok" ] ||
    then_failed "PC3C|Then failed|ownerExchange=$exchange|expected=ok:$response:ok"
  note "PC3C|ok|op=close|result=io|ownerExchange=$exchange|request=$request"
}

# --- PC3X ----------------------------------------------------------------------------------------

pc3x() {
  local portf="$tmp/pc3x.port" ctlportf="$tmp/pc3x.ctlport" recf="$tmp/pc3x.rec"
  local ctlrecf="$tmp/pc3x.ctlrec" ackf="$tmp/pc3x.ctlack" donef="$tmp/pc3x.done"
  local rec body send detail ownerWrites port peer ctl controlSeen ownerSeen endSeen foreignSeen
  mkfifo "$ackf" || setup_error "PC3X: could not create the detector-control acknowledgement"
  start_peer pc3x "$tmp/marker_line_peer.py" "$portf" "$ctlportf" "$recf" "$ctlrecf" "$ackf" "$donef"
  wait_file "$portf" "PC3X peer"
  wait_file "$ctlportf" "PC3X detector-control peer"
  port="$(head -n 1 "$portf")"
  run_driver PC3X "$port" "$ctlrecf" "$ackf"
  rec="$(only_record PC3X)"
  body="$(fields_of "$rec")"
  record_is "$body" send detail ownerWrites ||
    setup_error "PC3X: the caller record is not the expected shape" "record: [$rec]"
  bound_field send send "$body" PC3X
  bound_field detail detail "$body" PC3X
  bound_field ownerWrites ownerWrites "$body" PC3X
  [ "$ownerWrites" = ok:ok:ok ] ||
    then_failed "PC3X|Then failed|ownerWrites=$ownerWrites"
  ctl="$(peer_record "$ctlrecf" "PC3X detector-control peer")"
  record_is "$ctl" foreignMarkerControlSeen ||
    setup_error "PC3X: the detector-control record is not the expected shape" "record: [$ctl]"
  bound_field controlSeen foreignMarkerControlSeen "$ctl" PC3X
  [ "$controlSeen" = true ] ||
    setup_error "PC3X: the detector control did not see the foreign marker" "control: [$ctl]"
  wait_peer "$donef" "PC3X peer"
  peer="$(peer_record "$recf" "PC3X peer")"
  record_is "$peer" ownerControlSeen endSeen foreignMarkerSeen ||
    setup_error "PC3X: the peer record is not the expected shape" "record: [$peer]"
  bound_field ownerSeen ownerControlSeen "$peer" PC3X
  bound_field endSeen endSeen "$peer" PC3X
  bound_field foreignSeen foreignMarkerSeen "$peer" PC3X
  if [ "$ownerSeen" != true ]; then
    then_failed "PC3X|Then failed|foreignSend=$send|ownerControlSeen=$ownerSeen|endSeen=$endSeen|foreignMarkerControlSeen=$controlSeen|foreignMarkerSeen=$foreignSeen"
  fi
  if [ "$endSeen" != true ]; then
    then_failed "PC3X|Then failed|foreignSend=$send|ownerControlSeen=$ownerSeen|endSeen=$endSeen|foreignMarkerControlSeen=$controlSeen|foreignMarkerSeen=$foreignSeen"
  fi
  if [ "$send" != io ] || [ "$detail" != "io: $(owner_refusal_for PinnedClient.send)" ]; then
    then_failed "PC3X|Then failed|foreignSend=$send|ownerControlSeen=$ownerSeen|endSeen=$endSeen|foreignMarkerControlSeen=$controlSeen|foreignMarkerSeen=$foreignSeen"
  fi
  if [ "$foreignSeen" != false ]; then
    then_failed "PC3X|Then failed|foreignSend=$send|ownerControlSeen=$ownerSeen|endSeen=$endSeen|foreignMarkerControlSeen=$controlSeen|foreignMarkerSeen=$foreignSeen"
  fi
  note "PC3X|ok|foreignSend=io|ownerControlSeen=$ownerSeen|endSeen=$endSeen|foreignMarkerControlSeen=$controlSeen|foreignMarkerSeen=$foreignSeen|ownerWrites=$ownerWrites"
}

# --- PC3U ----------------------------------------------------------------------------------------

pc3u() {
  local portf="$tmp/pc3u.port" ackf="$tmp/pc3u.ack" recf="$tmp/pc3u.rec" donef="$tmp/pc3u.done"
  local rec body mval ownerSend ackState send detail closed port peer pmarker before after
  mkfifo "$ackf" || setup_error "PC3U: could not create the peer read acknowledgement"
  start_peer pc3u "$tmp/unbound_peer.py" "$portf" "$ackf" "$recf" "$donef"
  wait_file "$portf" "PC3U peer"
  port="$(head -n 1 "$portf")"
  run_driver PC3U "$port" "$ackf"
  rec="$(only_record PC3U)"
  body="$(fields_of "$rec")"
  record_is "$body" marker ownerSend ack send detail close ||
    setup_error "PC3U: the caller record is not the expected shape" "record: [$rec]"
  bound_field mval marker "$body" PC3U
  bound_field ownerSend ownerSend "$body" PC3U
  bound_field ackState ack "$body" PC3U
  bound_field send send "$body" PC3U
  bound_field detail detail "$body" PC3U
  bound_field closed close "$body" PC3U
  # The awaited public send's own outcome is the scenario's Then; it is asserted before any peer bound so a
  # peer that never finishes cannot turn this result into setup.
  if [ "$send" != io ] || [ "$detail" != "io: $(owner_refusal_for PinnedClient.send)" ]; then
    if [ "$send" = busy ]; then
      then_failed "PC3U|Then failed|send=busy|expected=io"
    fi
    then_failed "PC3U|Then failed|send=$send|expected=io"
  fi
  [ "$ownerSend" = ok ] ||
    then_failed "PC3U|Then failed|ownerSend=$ownerSend"
  [ "$closed" = ok ] ||
    then_failed "PC3U|Then failed|close=$closed"
  [ "$ackState" = read ] ||
    then_failed "PC3U|Then failed|ack=$ackState"
  [ "$mval" = unbound-marker ] ||
    then_failed "PC3U|Then failed|marker=$mval"
  wait_peer "$donef" "PC3U peer"
  peer="$(peer_record "$recf" "PC3U peer")"
  body="$(fields_of "$peer")"
  record_is "$body" marker markerCountBefore markerCountAfter ||
    setup_error "PC3U: the peer record is not the expected shape" "record: [$peer]"
  bound_field pmarker marker "$body" PC3U
  bound_field before markerCountBefore "$body" PC3U
  bound_field after markerCountAfter "$body" PC3U
  [ "$pmarker" = "$mval" ] ||
    then_failed "PC3U|Then failed|marker=$mval|peerMarker=$pmarker"
  [ "$before" -eq 1 ] ||
    then_failed "PC3U|Then failed|markerCountBefore=$before"
  if [ "$after" -ne 1 ] || [ "$after" -ne "$before" ]; then
    then_failed "PC3U|Then failed|markerCountBefore=$before|markerCountAfter=$after"
  fi
  note "PC3U|ok|send=io|ownerSend=ok|close=ok|markerCountBefore=$before|markerCountAfter=$after"
}

# --- PC4D ----------------------------------------------------------------------------------------

pc4d() {
  local portf="$tmp/pc4d.port" gate="$tmp/pc4d.gate" recf="$tmp/pc4d.rec" donef="$tmp/pc4d.done"
  local rec body second snd received port peer request response
  mkfifo "$gate" || setup_error "PC4D: could not create the peer gate"
  start_peer pc4d "$tmp/duplex_peer.py" "$portf" "$gate" "$recf" "$donef" PC4D
  wait_file "$portf" "PC4D peer"
  port="$(head -n 1 "$portf")"
  run_driver PC4D "$port" "$gate"
  rec="$(only_record PC4D)"
  body="$(fields_of "$rec")"
  record_is "$body" secondRead send received ||
    setup_error "PC4D: the caller record is not the expected shape" "record: [$rec]"
  bound_field second secondRead "$body" PC4D
  bound_field snd send "$body" PC4D
  bound_field received received "$body" PC4D
  if [ "$second" != busy ] || [ "$snd" != ok ]; then
    then_failed "PC4D|Then failed|secondRead=$second|send=$snd"
  fi
  wait_peer "$donef" "PC4D peer"
  peer="$(peer_record "$recf" "PC4D peer")"
  body="$(fields_of "$peer")"
  record_is "$body" request response ||
    setup_error "PC4D: the peer record is not the expected shape" "record: [$peer]"
  bound_field request request "$body" PC4D
  bound_field response response "$body" PC4D
  [ "$request" = duplex-check ] ||
    then_failed "PC4D|Then failed|peerRequest=$request"
  [ "$response" = reply:duplex-check ] ||
    then_failed "PC4D|Then failed|peerResponse=$response"
  [ "$received" = "$response" ] ||
    then_failed "PC4D|Then failed|received=$received|peerResponse=$response"
  note "PC4D|ok|secondRead=busy|send=ok|received=$received"
}

# --- PC4W ----------------------------------------------------------------------------------------

pc4w() {
  local portf="$tmp/pc4w.port" gate="$tmp/pc4w.gate" recf="$tmp/pc4w.rec" donef="$tmp/pc4w.done"
  local rec body second first firstDetail port peer bytes
  mkfifo "$gate" || setup_error "PC4W: could not create the peer gate"
  start_peer pc4w "$tmp/silent_peer.py" "$portf" "$gate" "$recf" "$donef" PC4W
  wait_file "$portf" "PC4W peer"
  port="$(head -n 1 "$portf")"
  run_driver PC4W "$port" "$gate"
  rec="$(only_record PC4W)"
  body="$(fields_of "$rec")"
  record_is "$body" secondSend firstWrite firstDetail ||
    setup_error "PC4W: the caller record is not the expected shape" "record: [$rec]"
  bound_field second secondSend "$body" PC4W
  bound_field first firstWrite "$body" PC4W
  bound_field firstDetail firstDetail "$body" PC4W
  if [ "$second" != busy ]; then
    then_failed "PC4W|Then failed|secondSend=$second"
  fi
  if [ "$first" != ok ]; then
    then_failed "PC4W|Then failed|firstWrite=$first|firstDetail=$firstDetail"
  fi
  wait_peer "$donef" "PC4W peer"
  peer="$(peer_record "$recf" "PC4W peer")"
  body="$(fields_of "$peer")"
  record_is "$body" bytes ||
    setup_error "PC4W: the peer record is not the expected shape" "record: [$peer]"
  bound_field bytes bytes "$body" PC4W
  [ "$bytes" -eq 16777216 ] ||
    then_failed "PC4W|Then failed|peerBytes=$bytes|expected=16777216"
  note "PC4W|ok|secondSend=busy|firstWrite=ok|peerBytes=$bytes"
}

# --- PC4C ----------------------------------------------------------------------------------------

pc4c() {
  local portf="$tmp/pc4c.port" recf="$tmp/pc4c.rec" donef="$tmp/pc4c.done"
  local rec body c1 c2 c3 after port okCount busyCount otherCount
  start_peer pc4c "$tmp/close_peer.py" "$portf" "$recf" "$donef"
  wait_file "$portf" "PC4C peer"
  port="$(head -n 1 "$portf")"
  run_driver PC4C "$port"
  rec="$(only_record PC4C)"
  body="$(fields_of "$rec")"
  record_is "$body" close1 close2 close3 afterRelease ||
    setup_error "PC4C: the caller record is not the expected shape" "record: [$rec]"
  bound_field c1 close1 "$body" PC4C
  bound_field c2 close2 "$body" PC4C
  bound_field c3 close3 "$body" PC4C
  bound_field after afterRelease "$body" PC4C
  okCount=0; busyCount=0; otherCount=0
  local r
  for r in "$c1" "$c2" "$c3"; do
    case "$r" in
    ok) okCount=$((okCount + 1)) ;;
    busy) busyCount=$((busyCount + 1)) ;;
    *) otherCount=$((otherCount + 1)) ;;
    esac
  done
  if [ "$okCount" -ne 3 ] || [ "$after" != closed ]; then
    then_failed "PC4C|Then failed|closeResults=ok:$okCount,busy:$busyCount|afterRelease=$after"
  fi
  wait_peer "$donef" "PC4C peer"
  note "PC4C|ok|closeResults=ok:3|afterRelease=closed"
}

# --- PC4L ----------------------------------------------------------------------------------------

pc4l() {
  local portf="$tmp/pc4l.port" recf="$tmp/pc4l.rec" donef="$tmp/pc4l.done"
  local rec body closed during after port
  start_peer pc4l "$tmp/close_peer.py" "$portf" "$recf" "$donef"
  wait_file "$portf" "PC4L peer"
  port="$(head -n 1 "$portf")"
  run_driver PC4L "$port"
  rec="$(only_record PC4L)"
  body="$(fields_of "$rec")"
  record_is "$body" close duringClose afterRelease ||
    setup_error "PC4L: the caller record is not the expected shape" "record: [$rec]"
  bound_field closed close "$body" PC4L
  bound_field during duringClose "$body" PC4L
  bound_field after afterRelease "$body" PC4L
  [ "$closed" = ok ] ||
    then_failed "PC4L|Then failed|close=$closed"
  if [ "$during" != busy ] || [ "$after" != closed ]; then
    then_failed "PC4L|Then failed|close=ok|duringClose=$during|afterRelease=$after"
  fi
  wait_peer "$donef" "PC4L peer"
  note "PC4L|ok|close=ok|duringClose=busy|afterRelease=closed"
}

# --- PC5 -----------------------------------------------------------------------------------------

pc5() {
  local p1f="$tmp/pc5a.port" p2f="$tmp/pc5b.port" g1="$tmp/pc5a.gate" g2="$tmp/pc5b.gate"
  local r1f="$tmp/pc5a.rec" r2f="$tmp/pc5b.rec" d1f="$tmp/pc5a.done" d2f="$tmp/pc5b.done"
  local rec body q1 s1 rcv1 q2 s2 rcv2 port1 port2 peer1 peer2 k1 k2 q1p q2p rep1 rep2
  mkfifo "$g1" || setup_error "PC5: could not create the first peer gate"
  mkfifo "$g2" || setup_error "PC5: could not create the second peer gate"
  start_peer pc5a "$tmp/two_handle_peer.py" "$p1f" "$g1" "$r1f" "$d1f" client1 reply:one
  start_peer pc5b "$tmp/two_handle_peer.py" "$p2f" "$g2" "$r2f" "$d2f" client2 reply:two
  wait_file "$p1f" "PC5 first peer"
  wait_file "$p2f" "PC5 second peer"
  port1="$(head -n 1 "$p1f")"
  port2="$(head -n 1 "$p2f")"
  run_driver PC5 "$port1" "$port2" "$g1" "$g2"
  rec="$(only_record PC5)"
  body="$(fields_of "$rec")"
  record_is "$body" client1Request client1Sent client1Received client2Request client2Sent client2Received ||
    setup_error "PC5: the caller record is not the expected shape" "record: [$rec]"
  bound_field q1 client1Request "$body" PC5
  bound_field s1 client1Sent "$body" PC5
  bound_field rcv1 client1Received "$body" PC5
  bound_field q2 client2Request "$body" PC5
  bound_field s2 client2Sent "$body" PC5
  bound_field rcv2 client2Received "$body" PC5
  wait_peer "$d1f" "PC5 first peer"
  wait_peer "$d2f" "PC5 second peer"
  peer1="$(peer_record "$r1f" "PC5 first peer")"
  peer2="$(peer_record "$r2f" "PC5 second peer")"
  body="$(fields_of "$peer1")"
  record_is "$body" key request response ||
    setup_error "PC5: the first peer record is not the expected shape" "record: [$peer1]"
  bound_field k1 key "$body" PC5
  bound_field q1p request "$body" PC5
  bound_field rep1 response "$body" PC5
  body="$(fields_of "$peer2")"
  record_is "$body" key request response ||
    setup_error "PC5: the second peer record is not the expected shape" "record: [$peer2]"
  bound_field k2 key "$body" PC5
  bound_field q2p request "$body" PC5
  bound_field rep2 response "$body" PC5
  [ "$k1" != "$k2" ] ||
    setup_error "PC5: the two peers are not distinct" "keys: $k1"
  [ "$q1" = one ] ||
    then_failed "PC5|Then failed|client1Request=$q1"
  [ "$q2" = two ] ||
    then_failed "PC5|Then failed|client2Request=$q2"
  if [ "$s1" != ok ] || [ "$q1" != "$q1p" ] || [ "$rep1" != "reply:$q1" ] || [ "$rcv1" != "$rep1" ]; then
    then_failed "PC5|Then failed|client1=$s1|request=$q1|peer1Request=$q1p|peer1Response=$rep1|received=$rcv1"
  fi
  if [ "$s2" != ok ]; then
    then_failed "PC5|Then failed|client2Send=$s2"
  fi
  if [ "$rcv2" = busy ]; then
    then_failed "PC5|Then failed|client2=busy"
  fi
  if [ "$q2" != "$q2p" ] || [ "$rep2" != "reply:$q2" ] || [ "$rcv2" != "$rep2" ]; then
    then_failed "PC5|Then failed|client2Request=$q2|peer2Request=$q2p|peer2Response=$rep2|received=$rcv2"
  fi
  note "PC5|ok|client1Request=$q1|client1Received=$rcv1|client2Request=$q2|client2Received=$rcv2"
}

# --- PC6s and PC6d -------------------------------------------------------------------------------

pc6() {
  local id="$1"
  local portf="$tmp/$id.port" gate="$tmp/$id.gate" ackf="$tmp/$id.ack"
  local recf="$tmp/$id.rec" donef="$tmp/$id.done"
  local hex expected rec body first later received port peer write sent
  case "$id" in
  PC6s) expected=none ;;
  PC6d) expected=deadline ;;
  *) setup_error "unknown PC6 scenario: $id" ;;
  esac
  # Exactly one byte, so the later receive has no TCP chunk-boundary ambiguity.
  hex=a5
  mkfifo "$gate" || setup_error "$id: could not create the peer gate"
  mkfifo "$ackf" || setup_error "$id: could not create the peer write acknowledgement"
  start_peer "$id" "$tmp/payload_peer.py" "$portf" "$gate" "$ackf" "$recf" "$donef" "$id" "$hex"
  wait_file "$portf" "$id peer"
  port="$(head -n 1 "$portf")"
  run_driver "$id" "$port" "$gate" "$ackf"
  rec="$(only_record "$id")"
  body="$(fields_of "$rec")"
  record_is "$body" first later received ||
    setup_error "$id: the caller record is not the expected shape" "record: [$rec]"
  bound_field first first "$body" "$id"
  bound_field later later "$body" "$id"
  bound_field received received "$body" "$id"
  if [ "$first" != "$expected" ]; then
    then_failed "$id|Then failed|firstResult=$first|expected=$expected"
  fi
  wait_peer "$donef" "$id peer"
  peer="$(peer_record "$recf" "$id peer")"
  body="$(fields_of "$peer")"
  record_is "$body" write sent ||
    setup_error "$id: the peer record is not the expected shape" "record: [$peer]"
  bound_field write write "$body" "$id"
  bound_field sent sent "$body" "$id"
  if [ "$write" != ok ]; then
    then_failed "$id|Then failed|firstResult=$first|peerWrite=$write|sentPayload=$sent"
  fi
  # One parsed matcher: the later result is only accepted as .ok (some (some receivedPayload)), and that
  # receivedPayload must equal the peer's sentPayload byte for byte. Under a closed-slot cut the public result
  # shape is .error .closed, so this matcher is false at the scenario's own assertion.
  if [ "$later" != some ] || [ "$received" != "$sent" ]; then
    then_failed "$id|Then failed|firstResult=$first|peerWrite=$write|laterResult=$later|receivedPayload=$received|sentPayload=$sent"
  fi
  note "$id|ok|first=$first|later=some|received=$received|sent=$sent"
}

# --- PC7 -----------------------------------------------------------------------------------------

pc7() {
  local portf="$tmp/pc7.port" recf="$tmp/pc7.rec" donef="$tmp/pc7.done"
  local rec body closed after port
  start_peer pc7 "$tmp/close_peer.py" "$portf" "$recf" "$donef"
  wait_file "$portf" "PC7 peer"
  port="$(head -n 1 "$portf")"
  run_driver PC7 "$port"
  rec="$(only_record PC7)"
  body="$(fields_of "$rec")"
  record_is "$body" close afterClose ||
    setup_error "PC7: the caller record is not the expected shape" "record: [$rec]"
  bound_field closed close "$body" PC7
  bound_field after afterClose "$body" PC7
  [ "$closed" = ok ] ||
    then_failed "PC7|Then failed|close=$closed"
  [ "$after" = closed ] ||
    then_failed "PC7|Then failed|close=ok|afterClose=$after"
  wait_peer "$donef" "PC7 peer"
  note "PC7|ok|close=ok|afterClose=closed"
}

# --- dispatch ------------------------------------------------------------------------------------

write_peers
case "$scenario" in
PC1) pc1 ;;
PC2) build_driver; pc2 ;;
PC3R) build_driver; pc3r ;;
PC3S) build_driver; pc3_write PC3S ;;
PC3A) build_driver; pc3_write PC3A ;;
PC3C) build_driver; pc3c ;;
PC3X) build_driver; pc3x ;;
PC3U) build_driver; pc3u ;;
PC4D) build_driver; pc4d ;;
PC4W) build_driver; pc4w ;;
PC4C) build_driver; pc4c ;;
PC4L) build_driver; pc4l ;;
PC5) build_driver; pc5 ;;
PC6s) build_driver; pc6 PC6s ;;
PC6d) build_driver; pc6 PC6d ;;
PC7) build_driver; pc7 ;;
*) setup_error "unknown scenario: $scenario" ;;
esac

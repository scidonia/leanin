#!/usr/bin/env bash
#
# Serving one listener on the caller's own carrier loop: see tests/caller-loop-serve-contract.md.
#
#   nix develop -c bash tests/caller-loop-serve-contract.sh CL1
#   nix develop -c bash tests/caller-loop-serve-contract.sh CL2
#   nix develop -c bash tests/caller-loop-serve-contract.sh CL3
#   nix develop -c bash tests/caller-loop-serve-contract.sh CL4
#
# CL4 pins the accepted foreign pinned push's carrier wake from outside in three arms in one invocation, each arm
# its own invocation of the compiled caller on a bare one-worker executor with a counting wake installed through
# `Executor.setCarrierWake`: arm A pushes one item through `Executor.tryPushPinnedRaw` from an unbound thread on
# a live executor, binds the accepted admission, the installed wake's count and the taken item; arm B pushes
# through `Executor.pushPinnedOwnerRaw` from a thread bound to worker 0's lane and binds a zero wake count and
# the taken item; arm C closes admission with `Executor.stop`, pushes through `Executor.tryPushPinnedRaw` from an
# unbound thread and binds the refusal with a zero wake count. No loopback peer and no clock reading.
#
# CL3 pins the owner-route maker gate from outside in four arms in one invocation: arm A pushes through the owner
# route from a thread bound to worker 0's lane and takes the item; arm B drives a raw-exit group teardown whose
# own-listener accept abort is delivered through the owner route on the leaving carrier's restored lane binding,
# and takes the delivered settlement; arm C pushes through the owner route from an unbound thread on a live,
# non-stopping executor and expects the process to end with the declared refusal message and exit status and no
# taken-item record; arm D pushes through the owner route from an unbound thread while the executor is stopping
# and takes the appended item. Each arm is its own invocation of the compiled caller; the declared refusal
# message and exit status are evaluated from the tree under test rather than retyped.
#
# CL2 serves one connection through `Runtime.serveShared`: the handler writes `poolSubmitted`, submits a pool job
# and awaits it; the job waits for `poolSubmitted`, polls the public off-carrier metrics until the serving driver
# is recorded parked, pushes the child's root into worker 0's own queue through `Runtime.Spawn.spawn e .normal`, writes
# `pushed`, and awaits the child via a one-shot cell. The child writes `childDone`, and the handler replies with
# the derived reply. The fixture waits for `poolSubmitted` and `pushed`, then a bounded time for the reply. A bound
# expiring before a preceding marker exists is a setup error; a bound expiring after `poolSubmitted` and `pushed`
# with `childDone` absent and no reply is the scenario's own latch-shaped Then failure (exit 1).
#
# The boundary is this invocation. It builds `tcpClient` for its native link response, compiles and links the
# standalone caller in `tests/caller-loop-serve-contract.lean`, starts the scripted loopback peer, starts the
# caller on loopback port `0`, reads the address the caller's `announce` wrote, and runs the fixture's
# deterministic loopback client against it. The caller creates one carrier loop with `Runtime.withCarrierLoop`,
# runs the same typed client exchange through `Runtime.runOn` once as a control, then serves one request through
# `Runtime.serveShared` on that loop. The handler enters its own client exchange through `Runtime.runOn` on the
# same loop and forwards the peer's reply; afterwards the caller issues one more exchange on the same loop. Still
# on that loop, it then runs the bind-close-flush-rebind control on another ephemeral address, calls
# `Runtime.serveShared` a second time with an announce callback that raises a fixed `IO.userError`, reports the
# exception that call raised, and tries to bind the exact address that callback recorded after one no-op
# `Runtime.runOn` has let the loop apply queued close work. The caller prints one record and the client reports
# the bytes it received. Nothing here reads a registry, a listener field, an accept loop or a private serving
# function, and no clock reading or elapsed time is asserted.
#
# Exit status: 0 the scenario's Then holds and its control held; 1 the scenario's own Then does not hold — a
# serveShared result that failed, a connection the announced listener refused, a caller that announced and
# stopped before its request (with or without a result), an announced or rebound address that does not parse, or
# a rebind that did not land on the announced address; 2 a setup error — a build, compile or link failure, a peer
# that did not report its port, a caller that neither announced nor reported a result, a malformed client or
# caller record, a control that does not hold, or a bound expiring before the record it reads exists. The bounds
# below only bound an invocation or a wait; an expiry is never an outcome.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
CL1 | CL2 | CL3 | CL4) ;;
*)
  printf 'setup error: usage: %s CL1|CL2|CL3|CL4\n' "$0" >&2
  exit 2
  ;;
esac

readonly scripted_response='cl1-scripted-response'
readonly downstream_request='cl1-downstream-request'
# The marker the caller's second `announce` callback raises, and whose kind and text the record must report.
readonly announce_marker='cl1-announce-refused'

readonly cl2_request='cl2-downstream-request'

readonly RSP=".lake/build/bin/tcpClient.rsp"
build_watchdog="${LEANIN_CL1_BUILD_WATCHDOG:-1800}"
caller_bound="${LEANIN_CL1_CALLER_BOUND:-60}"
announce_bound="${LEANIN_CL1_ANNOUNCE_BOUND:-30}"
client_bound="${LEANIN_CL1_CLIENT_BOUND:-30}"
client_window="${LEANIN_CL1_CLIENT_WINDOW:-5}"
wait_bound="${LEANIN_CL1_WAIT_BOUND:-20}"
cl2_client_bound="${LEANIN_CL2_CLIENT_BOUND:-60}"
cl2_marker_bound="${LEANIN_CL2_MARKER_BOUND:-10}"
cl2_reply_window="${LEANIN_CL2_REPLY_WINDOW:-5}"
cl3_arm_bound="${LEANIN_CL3_ARM_BOUND:-60}"
cl3_client_bound="${LEANIN_CL3_CLIENT_BOUND:-30}"
cl4_arm_bound="${LEANIN_CL4_ARM_BOUND:-60}"

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
peer_pid=""
client_pid=""
cleanup() {
  if [ -n "${caller_pid:-}" ]; then
    kill -TERM "$caller_pid" 2>/dev/null || true
    wait "$caller_pid" 2>/dev/null || true
  fi
  if [ -n "${client_pid:-}" ]; then
    kill -TERM "$client_pid" 2>/dev/null || true
    wait "$client_pid" 2>/dev/null || true
  fi
  if [ -n "${peer_pid:-}" ]; then
    kill -TERM "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# bounded_build <command...> — one build, compile or link step under its own bound.
bounded_build() {
  timeout "$build_watchdog" "$@"
}

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field or from a repeat of the key.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected,
# so a near miss that keeps the expected tokens cannot pass.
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

# receipt_of <text> — the peer's `bytes` value for a connection that received exactly <text>: the raw byte
# count, then the full decoded text escaped as the fixture escapes it (a pipe as `/`, repr's quoting, a newline
# as `\n`). The values compared here contain nothing else repr escapes, so the detector derives the value from
# the text it expects instead of retyping it.
receipt_of() {
  local text="$1" escaped
  printf '%d:' "$(printf %s "$text" | wc -c | tr -d ' ')"
  escaped="${text//|//}"
  escaped="${escaped//$'\n'/\\n}"
  printf "'%s'" "$escaped"
}

# parse_observable_addr <text> — split a `127.0.0.1:<port>` address the subject reported into two parsed values:
# `addr_host` and `addr_port`. Returns 0 when it parses; otherwise sets `addr_problem` and returns 1. An address
# the caller observes — an announcement, a `Listener.sockName`, a rebound address — is the route's own output, so
# the call sites below turn a refusal into the scenario's own Then failure and never a setup error.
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

# caller_fixture_error — when the caller printed its own `caller-loop-serve-contract:` failure line before exiting,
# report that line and exit 2. Such a line is the fixture reporting itself — a listener it failed to retire, for
# instance — and must never be read as the route's behaviour, so it is checked before any no-result Then.
caller_fixture_error() {
  local line
  line="$(grep 'caller-loop-serve-contract:' "$caller_err" 2>/dev/null | head -n 1)"
  [ -n "$line" ] || return 1
  setup_error "the caller reported a fixture failure: $line" \
    "caller output: $(tr '\n' ' ' <"$caller_out" 2>/dev/null | cut -c1-400)"
}

# marker_is <name> — true when the fixture's marker directory holds a complete `<name>\n` marker file.
marker_is() {
  local name="$1" path="$marker_dir/$1" text
  [ -f "$path" ] || return 1
  [ -s "$path" ] && [ -z "$(tail -c 1 "$path" 2>/dev/null)" ] || return 1
  text="$(head -n 1 "$path" 2>/dev/null)"
  [ "$text" = "$name" ]
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback peer and client need it"

# --- the peer and the client, under the fixture's temporary directory ———————————————————————————————————————
cat >"$tmp/cl1-peer.py" <<'PY'
import socket
import sys

scripted = sys.argv[1].encode("utf-8")

server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(8)
print(server.getsockname()[1], flush=True)

while True:
    conn, _ = server.accept()
    conn.settimeout(10)
    buf = b""
    try:
        while b"\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                break
            buf += chunk
    except OSError:
        pass
    if buf:
        try:
            conn.sendall(scripted + b"\n")
        except OSError:
            pass
    try:
        conn.close()
    except OSError:
        pass
PY

cat >"$tmp/cl1-client.py" <<'PY'
import socket
import sys
import time

port = int(sys.argv[1])
request = sys.argv[2]
window = float(sys.argv[3])


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


# The bytes value: the raw byte count, then the complete decoded text in repr form with pipes escaped. Nothing
# is split and there is no sentinel, so an empty buffer is `0:''` while a buffer holding only a newline is
# `1:'\n'`; a zero-byte observation can never be satisfied by bytes that arrived.
def shown(buf):
    text = buf.decode("utf-8", "replace").replace("|", "/")
    return "%d:%r" % (len(buf), text)


sock = socket.socket()
deadline = time.monotonic() + window
try:
    sock.settimeout(max(0.01, deadline - time.monotonic()))
    sock.connect(("127.0.0.1", port))
except OSError as err:
    sys.stderr.write("client: the serving listener refused the connection: %s\n" % (err,))
    sys.exit(3)

try:
    sock.sendall((request + "\n").encode("utf-8"))
except OSError:
    emit("cl1Client|result=reset|bytes=" + shown(b""))
    sys.exit(0)

buf = b""
result = "timeout"
while True:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        break
    sock.settimeout(remaining)
    try:
        chunk = sock.recv(4096)
    except socket.timeout:
        break
    except (ConnectionResetError, ConnectionAbortedError, OSError):
        result = "reset"
        break
    if not chunk:
        result = "eof"
        break
    buf += chunk
    if b"\n" in buf:
        result = "reply"
        break

emit("cl1Client|result=%s|bytes=%s" % (result, shown(buf)))
PY

cat >"$tmp/cl2-client.py" <<'PY'
import os
import socket
import sys
import time

port = int(sys.argv[1])
request = sys.argv[2]
marker_dir = sys.argv[3]
marker_bound = float(sys.argv[4])
reply_window = float(sys.argv[5])


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def shown(buf):
    text = buf.decode("utf-8", "replace").replace("|", "/")
    return "%d:%r" % (len(buf), text)


def marker_present(name):
    path = os.path.join(marker_dir, name)
    try:
        with open(path, "r", encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        return False
    return text.endswith("\n") and text[:-1] == name


def wait_marker(name, bound):
    deadline = time.monotonic() + bound
    while True:
        if marker_present(name):
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.01)


def read_line(sock, bound):
    deadline = time.monotonic() + bound
    buf = b""
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return "timeout", buf
        sock.settimeout(remaining)
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            return "timeout", buf
        except (ConnectionResetError, ConnectionAbortedError, OSError):
            return "reset", buf
        if not chunk:
            return "eof", buf
        buf += chunk
        if b"\n" in buf:
            return "reply", buf


sock = socket.socket()
try:
    sock.settimeout(10)
    sock.connect(("127.0.0.1", port))
    sock.sendall((request + "\n").encode("utf-8"))
except OSError as err:
    sys.stderr.write("client: the serving listener refused the connection: %s\n" % (err,))
    sys.exit(3)

if not wait_marker("poolSubmitted", marker_bound):
    emit("cl2Client|stage=poolSubmitted|missing|pushed=0|result=none|bytes=0:''")
    sys.exit(4)

if not wait_marker("pushed", marker_bound):
    emit("cl2Client|stage=pushed|missing|pushed=0|result=none|bytes=0:''")
    sys.exit(4)

result, buf = read_line(sock, reply_window)
try:
    sock.close()
except OSError:
    pass

emit("cl2Client|poolSubmitted=1|pushed=1|result=%s|bytes=%s" % (result, shown(buf)))
sys.exit(0)
PY

# --- the build the fixture runs in ——————————————————————————————————————————————————————————————————————————
bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
  setup_error "the tcpClient target did not build" \
    "invocation: lake build tcpClient" \
    "log tail: $(tail -n 20 "$tmp/build.log" | tr '\n' ' ')"
[ -f "$RSP" ] ||
  setup_error "missing link response file: $RSP" "run: lake build tcpClient"
grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
  setup_error "could not read the link response file: $RSP"

bounded_build lake env lean --stdin -c "$tmp/CL1.c" <"tests/caller-loop-serve-contract.lean" \
  >"$tmp/lean.log" 2>&1 ||
  setup_error "the scenario caller did not compile" "$(tail -n 30 "$tmp/lean.log")"
[ -s "$tmp/CL1.c" ] ||
  setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/CL1.c"

bounded_build lake env leanc -o "$tmp/cl1Driver" "$tmp/CL1.c" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
[ -x "$tmp/cl1Driver" ] ||
  setup_error "the scenario caller was not produced" "expected $tmp/cl1Driver to be executable"
caller_exe="$tmp/cl1Driver"

if [ "$scenario" = CL1 ]; then

# --- the scripted peer ————————————————————————————————————————————————————————————————————————————————————————
rm -f "$tmp/peer.out" "$tmp/peer.err"
timeout -k 5 "$caller_bound" python3 -u "$tmp/cl1-peer.py" "$scripted_response" \
  >"$tmp/peer.out" 2>"$tmp/peer.err" &
peer_pid=$!
peer_port=""
peer_deadline=$((SECONDS + announce_bound))
while [ "$SECONDS" -lt "$peer_deadline" ]; do
  if [ -s "$tmp/peer.out" ]; then
    line="$(head -n 1 "$tmp/peer.out")"
    case "$line" in
    '' | *[!0-9]*) ;;
    *)
      peer_port="$line"
      break
      ;;
    esac
  fi
  kill -0 "$peer_pid" 2>/dev/null || break
  sleep 0.05
done
[ -n "$peer_port" ] ||
  setup_error "the scripted peer did not report its loopback port within ${announce_bound}s" \
    "peer output: $(head -n 3 "$tmp/peer.out" 2>/dev/null | tr '\n' ' ')" \
    "peer stderr: $(tail -n 5 "$tmp/peer.err" 2>/dev/null | tr '\n' ' ')"

# --- the caller ———————————————————————————————————————————————————————————————————————————————————————————————
announce="$tmp/announce"
caller_out="$tmp/caller.out"
caller_err="$tmp/caller.err"
rm -f "$announce" "$caller_out" "$caller_err"
timeout -k 5 "$caller_bound" "$caller_exe" "$peer_port" "$announce" >"$caller_out" 2>"$caller_err" &
caller_pid=$!

server_port=""
announced_line=""
announce_complete=0
serve_deadline=$((SECONDS + announce_bound))
while [ "$SECONDS" -lt "$serve_deadline" ]; do
  # A complete announcement line is one the writer terminated with a newline: the announce callback writes the
  # address and a newline together, so a file without that final newline is a write still in flight, not a value
  # to classify.
  if [ -s "$announce" ] && [ -z "$(tail -c 1 "$announce" 2>/dev/null)" ]; then
    announced_line="$(head -n 1 "$announce" 2>/dev/null)"
    announce_complete=1
    if parse_observable_addr "$announced_line"; then
      server_port="$addr_port"
    fi
    break
  fi
  # The caller's own record is the other way this wait ends: a serving call that failed reports its failure
  # instead of announcing, and the record is where that outcome is read.
  grep -q '^cl1|result|' "$caller_out" 2>/dev/null && break
  kill -0 "$caller_pid" 2>/dev/null || break
  sleep 0.02
done
# A complete announced line that does not parse is the route's own output, so it is this scenario's own Then and
# neither a setup fault nor something to leave to a later wait.
if [ -z "$server_port" ] && [ "$announce_complete" -eq 1 ]; then
  then_failed "the announce callback wrote [$announced_line], which is not a loopback address with a numeric port" \
    "the announced address is the route's own output, so a value that does not parse is the scenario's Then" \
    "announce file: [$announced_line]"
fi
if [ -z "$server_port" ]; then
  kill -TERM "$caller_pid" 2>/dev/null || true
  wait "$caller_pid" 2>/dev/null
  caller_pid=""
  # A record the caller wrote is an observation of its serving call, so a returned failure — or a return with no
  # usable announced address — is this scenario's own Then. Only a caller that reported no record at all is a
  # fixture or wait fault.
  if grep -q '^cl1|result|' "$caller_out" 2>/dev/null; then
    early_record="$(grep '^cl1|result|' "$caller_out" | head -n 1)"
    early_payload="${early_record#cl1|result|}"
    record_is "$early_payload" loopOwnerTid controlClientTid serveOutcome serveKind serveText \
      handlerRan handlerTid clientOperationTid clientError peerResponse postReturn \
      announceError announcedAddress rebindOutcome reboundAddress ||
      setup_error "the caller's result record is not the declared field list" "record: [$early_record]"
    early_outcome="$(field serveOutcome "$early_payload")" ||
      setup_error "the result record has no single serveOutcome field" "record: [$early_record]"
    early_kind="$(field serveKind "$early_payload")" ||
      setup_error "the result record has no single serveKind field" "record: [$early_record]"
    early_text="$(field serveText "$early_payload")" ||
      setup_error "the result record has no single serveText field" "record: [$early_record]"
    [ "$early_outcome" = ok ] ||
      then_failed "serveShared returned $early_kind [$early_text] instead of serving the caller's listener" \
        "record: [$early_record]"
    then_failed "the caller returned without a usable loopback address to serve: the announced value was [$announced_line]" \
      "record: [$early_record]"
  fi
  setup_error "the caller neither announced a loopback address nor reported a result within ${announce_bound}s" \
    "announce file: [$(head -n 1 "$announce" 2>/dev/null)]" \
    "caller output: $(tr '\n' ' ' <"$caller_out" 2>/dev/null | cut -c1-400)" \
    "caller stderr: $(tail -n 5 "$caller_err" 2>/dev/null | tr '\n' ' ')"
fi

# --- the announcement is readiness: a route that returned before its one request failed here ————————————————
# The listener announced a bound address, so the serving call reached the point where a request can arrive. If the
# caller has already returned — with or without a result record — it did not stay to serve the request the client
# below would send, and that is this scenario's own Then, not a setup fault. A malformed or repeated record is the
# fixture's own recording fault, and a caller still running is the normal path.
early_results="$(grep -c '^cl1|result|' "$caller_out" 2>/dev/null || true)"
[ "$early_results" -le 1 ] ||
  setup_error "the caller wrote $early_results result records before the fixture client's request, expected 1" \
    "caller output: $(tr '\n' ' ' <"$caller_out" | cut -c1-400)"
if [ "$early_results" -eq 1 ]; then
  early_record="$(grep '^cl1|result|' "$caller_out" | head -n 1)"
  early_payload="${early_record#cl1|result|}"
  record_is "$early_payload" loopOwnerTid controlClientTid serveOutcome serveKind serveText \
    handlerRan handlerTid clientOperationTid clientError peerResponse postReturn \
    announceError announcedAddress rebindOutcome reboundAddress ||
    setup_error "the caller's result record is not the declared field list" "record: [$early_record]"
  early_outcome="$(field serveOutcome "$early_payload")" ||
    setup_error "the result record has no single serveOutcome field" "record: [$early_record]"
  early_kind="$(field serveKind "$early_payload")" ||
    setup_error "the result record has no single serveKind field" "record: [$early_record]"
  early_text="$(field serveText "$early_payload")" ||
    setup_error "the result record has no single serveText field" "record: [$early_record]"
  [ "$early_outcome" = ok ] ||
    then_failed "serveShared returned $early_kind [$early_text] instead of serving the client's request" \
      "the call announced a bound address, so it reached the point where a request arrives; returning there is its behaviour" \
      "record: [$early_record]"
  then_failed "the caller reported a result before the fixture client's request: serveShared returned before it served that request" \
    "the call announced a bound address, so it reached the point where a request arrives" \
    "record: [$early_record]"
fi
if ! kill -0 "$caller_pid" 2>/dev/null; then
  wait "$caller_pid" 2>/dev/null
  early_status=$?
  caller_pid=""
  caller_fixture_error || true
  then_failed "the caller exited $early_status after announcing but before the fixture client's request" \
    "the call announced a bound address, so a caller that stops there failed in the exchange it announced for" \
    "announced address: [$announced_line]" \
    "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"
fi

# --- the fixture's one client request ————————————————————————————————————————————————————————————————————————
client_status=0
timeout "$client_bound" python3 -u "$tmp/cl1-client.py" "$server_port" "$downstream_request" "$client_window" \
  >"$tmp/client.out" 2>"$tmp/client.err" || client_status=$?
if [ "$client_status" -eq 124 ]; then
  setup_error "the fixture client did not finish within ${client_bound}s" \
    "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)"
fi
[ "$client_status" -eq 0 ] ||
  case "$client_status" in
  3)
    # The announcement is readiness: the listener reported a bound address, so a refused connection is the
    # route's own behaviour under test rather than a fixture fault.
    then_failed "the announced listener refused the fixture client's connection" \
      "the route announced a bound address, so refusing the next connection is its behaviour, not a setup fault" \
      "announced address: [$announced_line]" \
      "client stderr: $(tail -n 5 "$tmp/client.err" | tr '\n' ' ')"
    ;;
  *)
    setup_error "the fixture client exited $client_status before reporting its connection" \
      "client stderr: $(tail -n 5 "$tmp/client.err" | tr '\n' ' ')" \
      "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)"
    ;;
  esac

client_records="$(grep -c '^cl1Client|' "$tmp/client.out" 2>/dev/null || true)"
[ "$client_records" -eq 1 ] ||
  setup_error "the fixture client wrote $client_records connection records, expected 1" \
    "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)"
client_line="$(grep '^cl1Client|' "$tmp/client.out" | head -n 1)"
client_payload="${client_line#cl1Client|}"
record_is "$client_payload" result bytes ||
  setup_error "the fixture client record is not result/bytes" "record: [$client_line]"
client_result="$(field result "$client_payload")" ||
  setup_error "the fixture client record has no single result field" "record: [$client_line]"
client_bytes="$(field bytes "$client_payload")" ||
  setup_error "the fixture client record has no single bytes field" "record: [$client_line]"

# --- the caller's own record ——————————————————————————————————————————————————————————————————————————————————
caller_status=0
wait_deadline=$((SECONDS + wait_bound))
while [ "$SECONDS" -lt "$wait_deadline" ]; do
  kill -0 "$caller_pid" 2>/dev/null || break
  sleep 0.02
done
kill -0 "$caller_pid" 2>/dev/null &&
  setup_error "the caller had not returned within ${wait_bound}s of the client request" \
    "caller output: $(tr '\n' ' ' <"$caller_out" | cut -c1-400)" \
    "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"
wait "$caller_pid"
caller_status=$?
caller_pid=""

while IFS= read -r line; do
  case "$line" in
  'cl1|start|'* | 'cl1|result|'*) : ;;
  '') : ;;
  *) setup_error "the caller wrote an unrecognized record" "line: [$line]" ;;
  esac
done <"$caller_out"
starts="$(grep -c '^cl1|start|' "$caller_out" 2>/dev/null || true)"
results="$(grep -c '^cl1|result|' "$caller_out" 2>/dev/null || true)"
# The listener announced a bound address, so a caller that stops without reporting a result failed in the serving
# exchange it announced for: that is this scenario's own Then. A repeated record, a missing start record, or an
# unrecognized line is the fixture's own recording fault and stays a setup error.
if [ "$results" -eq 0 ]; then
  caller_fixture_error || true
  then_failed "the caller exited $caller_status after announcing, without reporting a result" \
    "the serving call announced a bound address, so a caller that stops there failed in the exchange it announced for" \
    "announced address: [$announced_line]" \
    "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"
fi
[ "$results" -gt 1 ] &&
  setup_error "the caller wrote $results result records, expected 1" \
    "caller output: $(tr '\n' ' ' <"$caller_out" | cut -c1-400)"
[ "$starts" -eq 1 ] ||
  setup_error "the caller did not write exactly one start record" "start records: $starts"

result_line="$(grep '^cl1|result|' "$caller_out" | head -n 1)"
payload="${result_line#cl1|result|}"
record_is "$payload" loopOwnerTid controlClientTid serveOutcome serveKind serveText \
  handlerRan handlerTid clientOperationTid clientError peerResponse postReturn \
  announceError announcedAddress rebindOutcome reboundAddress ||
  setup_error "the caller's result record is not the declared field list" "record: [$result_line]"

loop_owner="$(field loopOwnerTid "$payload")" ||
  setup_error "the result record has no single loopOwnerTid field" "record: [$result_line]"
control_tid="$(field controlClientTid "$payload")" ||
  setup_error "the result record has no single controlClientTid field" "record: [$result_line]"
serve_outcome="$(field serveOutcome "$payload")" ||
  setup_error "the result record has no single serveOutcome field" "record: [$result_line]"
serve_kind="$(field serveKind "$payload")" ||
  setup_error "the result record has no single serveKind field" "record: [$result_line]"
serve_text="$(field serveText "$payload")" ||
  setup_error "the result record has no single serveText field" "record: [$result_line]"
handler_ran="$(field handlerRan "$payload")" ||
  setup_error "the result record has no single handlerRan field" "record: [$result_line]"
handler_tid="$(field handlerTid "$payload")" ||
  setup_error "the result record has no single handlerTid field" "record: [$result_line]"
client_tid="$(field clientOperationTid "$payload")" ||
  setup_error "the result record has no single clientOperationTid field" "record: [$result_line]"
client_error="$(field clientError "$payload")" ||
  setup_error "the result record has no single clientError field" "record: [$result_line]"
peer_response="$(field peerResponse "$payload")" ||
  setup_error "the result record has no single peerResponse field" "record: [$result_line]"
post_return="$(field postReturn "$payload")" ||
  setup_error "the result record has no single postReturn field" "record: [$result_line]"
announce_error="$(field announceError "$payload")" ||
  setup_error "the result record has no single announceError field" "record: [$result_line]"
announced_address="$(field announcedAddress "$payload")" ||
  setup_error "the result record has no single announcedAddress field" "record: [$result_line]"
rebind_outcome="$(field rebindOutcome "$payload")" ||
  setup_error "the result record has no single rebindOutcome field" "record: [$result_line]"
rebound_address="$(field reboundAddress "$payload")" ||
  setup_error "the result record has no single reboundAddress field" "record: [$result_line]"

case "$loop_owner" in
'' | *[!0-9]*) setup_error "loopOwnerTid [$loop_owner] is not a thread id" "record: [$result_line]" ;;
esac
case "$control_tid" in
'' | *[!0-9]*) setup_error "controlClientTid [$control_tid] is not a thread id" "record: [$result_line]" ;;
esac

# --- the affirmative control: the same client detector on the caller's loop —————————————————————————————————
[ "$control_tid" = "$loop_owner" ] ||
  setup_error "the caller-loop control client ran on thread $control_tid, not the loop owner's $loop_owner" \
    "the control exchange is the detector's same-loop observation; one that does not hold is a setup error" \
    "record: [$result_line]"
printf '%s control: the caller-loop client exchange ran on thread %s, the loop owner\n' \
  "$scenario" "$loop_owner"

# --- the scenario's Then —————————————————————————————————————————————————————————————————————————————————————
[ "$serve_outcome" = ok ] ||
  then_failed "serveShared returned $serve_kind [$serve_text] instead of a clean result" \
    "record: [$result_line]"
[ "$handler_ran" = 1 ] ||
  then_failed "the handler did not observe its request; no handler thread reached the caller" \
    "record: [$result_line]"
[ "$handler_tid" = "$loop_owner" ] ||
  then_failed "the handler ran on thread $handler_tid, not the caller loop's owner $loop_owner" \
    "the route must serve its bodies on the loop the caller owns" \
    "record: [$result_line]"
[ "$client_tid" = "$loop_owner" ] ||
  then_failed "the handler's client operation ran on thread [$client_tid], not the caller loop's owner $loop_owner" \
    "the handler's client exchange goes through Runtime.runOn on the same lp" \
    "clientError: [$client_error]" \
    "record: [$result_line]"
[ "$client_error" = none ] ||
  then_failed "the handler's client operation failed: $client_error" \
    "record: [$result_line]"
[ "$peer_response" = "$scripted_response" ] ||
  then_failed "the handler's client received [$peer_response], not the scripted response [$scripted_response]" \
    "record: [$result_line]"

expected_reply="$(receipt_of "${peer_response}"$'\n')"
case "$client_result" in
reply)
  [ "$client_bytes" = "$expected_reply" ] ||
    then_failed "the caller's client received [$client_bytes], not the handler's client response [$expected_reply]" \
      "the response forwarded downstream must be the same response the handler's client received" \
      "record: [$result_line]" \
      "client record: [$client_line]"
  ;;
eof | reset)
  count="${client_bytes%%:*}"
  [ "$count" -gt 0 ] &&
    then_failed "the caller's client connection ended ($client_result) after receiving [$client_bytes]; it must receive the forwarded response" \
      "record: [$result_line]"
  then_failed "the caller's client connection ended ($client_result) with no response; the handler must forward its client's response" \
    "record: [$result_line]" \
    "client record: [$client_line]"
  ;;
timeout)
  count="${client_bytes%%:*}"
  if [ "$count" -eq 0 ]; then
    setup_error "the caller's client connection neither closed nor was answered within ${client_window}s" \
      "a bound expiry with nothing received is a wait, not an absence" \
      "client record: [$client_line]"
  fi
  then_failed "the caller's client connection timed out after receiving [$client_bytes]; a partial reply is still a reply" \
    "record: [$result_line]" \
    "client record: [$client_line]"
  ;;
*)
  setup_error "the fixture client reported an unrecognized result [$client_result]" \
    "client record: [$client_line]"
  ;;
esac

[ "$post_return" = ok ] ||
  then_failed "a client operation on the caller's loop after serveShared returned failed: $post_return" \
    "the loop outlives the route, so a later operation on it must still submit" \
    "record: [$result_line]"

# --- the second observation: a failed startup reports its own exception and retires its listener ————————————
[ "$announce_error" = "userError:$announce_marker" ] ||
  then_failed "the second serveShared reported [$announce_error], not the announce exception [userError:$announce_marker]" \
    "the exception the announcement raised is the failure the call reports; a cleanup error must not replace it" \
    "record: [$result_line]"

if ! parse_observable_addr "$announced_address"; then
  then_failed "the address the failed startup announced [$announced_address] $addr_problem" \
    "the recorded address is what the rebind below must land on, so a value that does not parse leaves it unobserved" \
    "record: [$result_line]"
fi
announced_host="$addr_host"
announced_port="$addr_port"

[ "$rebind_outcome" = ok ] ||
  then_failed "the address $announced_address could not be bound again after the failed startup: $rebind_outcome" \
    "a startup failure must retire the listener it bound, so the address it announced is free once the loop has applied the close" \
    "record: [$result_line]"

if ! parse_observable_addr "$rebound_address"; then
  then_failed "the rebound listener's sockName [$rebound_address] $addr_problem" \
    "a rebind that succeeds must report the address it bound, and the Then compares that address with the announced one" \
    "record: [$result_line]"
fi
[ "$addr_host" = "$announced_host" ] && [ "$addr_port" = "$announced_port" ] ||
  then_failed "the second bind landed on [$rebound_address], not the announced address [$announced_address]" \
    "the address the failed startup announced must be the address the loop can bind again" \
    "record: [$result_line]"

[ "$caller_status" -eq 0 ] ||
  setup_error "the caller exited $caller_status after reporting its result" \
    "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"

printf '%s|ok|loopOwnerTid=%s|handlerTid=%s|clientOperationTid=%s|response=%s|announceError=%s|reboundAddress=%s\n' \
  "$scenario" "$loop_owner" "$handler_tid" "$client_tid" "$peer_response" "$announce_error" "$rebound_address"

elif [ "$scenario" = CL2 ]; then

# --- CL2: a pool submit from a handler on the serving loop —————————————————————————————————————————————————
marker_dir="$tmp/cl2-markers"
mkdir -p "$marker_dir" || setup_error "could not create the fixture marker directory"
announce="$tmp/announce"
caller_out="$tmp/caller.out"
caller_err="$tmp/caller.err"
rm -f "$announce" "$caller_out" "$caller_err"
timeout -k 5 "$caller_bound" "$caller_exe" poolblock "$announce" "$marker_dir" \
  >"$caller_out" 2>"$caller_err" &
caller_pid=$!

server_port=""
announced_line=""
announce_complete=0
serve_deadline=$((SECONDS + announce_bound))
while [ "$SECONDS" -lt "$serve_deadline" ]; do
  if [ -s "$announce" ] && [ -z "$(tail -c 1 "$announce" 2>/dev/null)" ]; then
    announced_line="$(head -n 1 "$announce" 2>/dev/null)"
    announce_complete=1
    if parse_observable_addr "$announced_line"; then
      server_port="$addr_port"
    fi
    break
  fi
  grep -q '^cl2|result|' "$caller_out" 2>/dev/null && break
  kill -0 "$caller_pid" 2>/dev/null || break
  sleep 0.02
done
if [ -z "$server_port" ] && [ "$announce_complete" -eq 1 ]; then
  then_failed "the announce callback wrote [$announced_line], which is not a loopback address with a numeric port" \
    "the announced address is the route's own output, so a value that does not parse is the scenario's Then" \
    "announce file: [$announced_line]"
fi
if [ -z "$server_port" ]; then
  kill -TERM "$caller_pid" 2>/dev/null || true
  wait "$caller_pid" 2>/dev/null
  caller_pid=""
  if grep -q '^cl2|result|' "$caller_out" 2>/dev/null; then
    early_record="$(grep '^cl2|result|' "$caller_out" | head -n 1)"
    early_payload="${early_record#cl2|result|}"
    record_is "$early_payload" loopOwnerTid serveOutcome serveKind serveText \
      handlerRan handlerTid poolSubmitted parkedSeen pushed childDone childResult jobResult request reply ||
      setup_error "the caller's result record is not the declared field list" "record: [$early_record]"
    early_outcome="$(field serveOutcome "$early_payload")" ||
      setup_error "the result record has no single serveOutcome field" "record: [$early_record]"
    early_kind="$(field serveKind "$early_payload")" ||
      setup_error "the result record has no single serveKind field" "record: [$early_record]"
    early_text="$(field serveText "$early_payload")" ||
      setup_error "the result record has no single serveText field" "record: [$early_record]"
    [ "$early_outcome" = ok ] ||
      then_failed "serveShared returned $early_kind [$early_text] instead of serving the caller's listener" \
        "record: [$early_record]"
    then_failed "the caller returned without a usable loopback address to serve: the announced value was [$announced_line]" \
      "record: [$early_record]"
  fi
  setup_error "the caller neither announced a loopback address nor reported a result within ${announce_bound}s" \
    "announce file: [$(head -n 1 "$announce" 2>/dev/null)]" \
    "caller output: $(tr '\n' ' ' <"$caller_out" 2>/dev/null | cut -c1-400)" \
    "caller stderr: $(tail -n 5 "$caller_err" 2>/dev/null | tr '\n' ' ')"
fi

# --- the announcement is readiness: a route that returned before the fixture's connections failed here ————————
early_results="$(grep -c '^cl2|result|' "$caller_out" 2>/dev/null || true)"
[ "$early_results" -le 1 ] ||
  setup_error "the caller wrote $early_results result records before the fixture client's connections, expected 1" \
    "caller output: $(tr '\n' ' ' <"$caller_out" | cut -c1-400)"
if [ "$early_results" -eq 1 ]; then
  early_record="$(grep '^cl2|result|' "$caller_out" | head -n 1)"
  early_payload="${early_record#cl2|result|}"
  record_is "$early_payload" loopOwnerTid serveOutcome serveKind serveText \
    handlerRan handlerTid poolSubmitted parkedSeen pushed childDone childResult jobResult request reply ||
    setup_error "the caller's result record is not the declared field list" "record: [$early_record]"
  early_outcome="$(field serveOutcome "$early_payload")" ||
    setup_error "the result record has no single serveOutcome field" "record: [$early_record]"
  early_kind="$(field serveKind "$early_payload")" ||
    setup_error "the result record has no single serveKind field" "record: [$early_record]"
  early_text="$(field serveText "$early_payload")" ||
    setup_error "the result record has no single serveText field" "record: [$early_record]"
  [ "$early_outcome" = ok ] ||
    then_failed "serveShared returned $early_kind [$early_text] instead of serving the fixture client's connections" \
      "the call announced a bound address, so it reached the point where a connection arrives; returning there is its behaviour" \
      "record: [$early_record]"
  then_failed "the caller reported a result before the fixture client's connections: serveShared returned before it served them" \
    "the call announced a bound address, so it reached the point where a connection arrives" \
    "record: [$early_record]"
fi
if ! kill -0 "$caller_pid" 2>/dev/null; then
  wait "$caller_pid" 2>/dev/null
  early_status=$?
  caller_pid=""
  caller_fixture_error || true
  then_failed "the caller exited $early_status after announcing but before the fixture client's connections" \
    "the call announced a bound address, so a caller that stops there failed in the exchange it announced for" \
    "announced address: [$announced_line]" \
    "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"
fi

# --- the fixture client: one request, preceding markers poolSubmitted/pushed, then the bounded reply wait ————————
client_status=0
timeout "$cl2_client_bound" python3 -u "$tmp/cl2-client.py" \
  "$server_port" "$cl2_request" "$marker_dir" "$cl2_marker_bound" "$cl2_reply_window" \
  >"$tmp/client.out" 2>"$tmp/client.err" || client_status=$?
case "$client_status" in
0) ;;
3)
  then_failed "the announced listener refused the fixture client's connection" \
    "the route announced a bound address, so refusing the connection is its behaviour, not a setup fault" \
    "announced address: [$announced_line]" \
    "client stderr: $(tail -n 5 "$tmp/client.err" | tr '\n' ' ')"
  ;;
4)
  setup_error "the fixture client exited 4 before the preceding stage markers poolSubmitted and pushed were observed" \
    "a bound expiring before a preceding stage's marker is a setup fault, not the scenario's Then" \
    "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)" \
    "client stderr: $(tail -n 5 "$tmp/client.err" | tr '\n' ' ')" \
    "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"
  ;;
124)
  setup_error "the fixture client did not finish within ${cl2_client_bound}s" \
    "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)"
  ;;
*)
  setup_error "the fixture client exited $client_status before reporting its connection" \
    "client stderr: $(tail -n 5 "$tmp/client.err" | tr '\n' ' ')" \
    "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)"
  ;;
esac

client_records="$(grep -c '^cl2Client|' "$tmp/client.out" 2>/dev/null || true)"
[ "$client_records" -eq 1 ] ||
  setup_error "the fixture client wrote $client_records connection records, expected 1" \
    "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)"
client_line="$(grep '^cl2Client|' "$tmp/client.out" | head -n 1)"
client_payload="${client_line#cl2Client|}"
record_is "$client_payload" poolSubmitted pushed result bytes ||
  setup_error "the fixture client record is not poolSubmitted/pushed/result/bytes" \
    "record: [$client_line]"
client_pool_submitted="$(field poolSubmitted "$client_payload")" ||
  setup_error "the fixture client record has no single poolSubmitted field" "record: [$client_line]"
client_pushed="$(field pushed "$client_payload")" ||
  setup_error "the fixture client record has no single pushed field" "record: [$client_line]"
client_result="$(field result "$client_payload")" ||
  setup_error "the fixture client record has no single result field" "record: [$client_line]"
client_bytes="$(field bytes "$client_payload")" ||
  setup_error "the fixture client record has no single bytes field" "record: [$client_line]"

[ "$client_pool_submitted" = 1 ] ||
  setup_error "the fixture client did not observe the handler's poolSubmitted marker" \
    "record: [$client_line]"
[ "$client_pushed" = 1 ] ||
  setup_error "the fixture client did not observe the pool job's pushed marker" "record: [$client_line]"
marker_is poolSubmitted ||
  setup_error "the handler's poolSubmitted marker is absent or malformed" \
    "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"
marker_is pushed ||
  setup_error "the pool job's pushed marker is absent or malformed" \
    "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"
printf '%s stages: poolSubmitted and pushed markers were observed before the reply bound\n' "$scenario"

# --- the scenario's Then —————————————————————————————————————————————————————————————————————————————————————
case "$client_result" in
reply)
  caller_status=0
  wait_deadline=$((SECONDS + wait_bound))
  while [ "$SECONDS" -lt "$wait_deadline" ]; do
    kill -0 "$caller_pid" 2>/dev/null || break
    sleep 0.02
  done
  kill -0 "$caller_pid" 2>/dev/null &&
    setup_error "the caller had not returned within ${wait_bound}s of the client request" \
      "caller output: $(tr '\n' ' ' <"$caller_out" | cut -c1-400)" \
      "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"
  wait "$caller_pid"
  caller_status=$?
  caller_pid=""

  while IFS= read -r line; do
    case "$line" in
    'cl2|start|'* | 'cl2|result|'*) : ;;
    '') : ;;
    *) setup_error "the caller wrote an unrecognized record" "line: [$line]" ;;
    esac
  done <"$caller_out"
  starts="$(grep -c '^cl2|start|' "$caller_out" 2>/dev/null || true)"
  results="$(grep -c '^cl2|result|' "$caller_out" 2>/dev/null || true)"
  if [ "$results" -eq 0 ]; then
    caller_fixture_error || true
    then_failed "the caller exited $caller_status after announcing, without reporting a result" \
      "the serving call announced a bound address, so a caller that stops there failed in the exchange it announced for" \
      "announced address: [$announced_line]" \
      "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"
  fi
  [ "$results" -gt 1 ] &&
    setup_error "the caller wrote $results result records, expected 1" \
      "caller output: $(tr '\n' ' ' <"$caller_out" | cut -c1-400)"
  [ "$starts" -eq 1 ] ||
    setup_error "the caller did not write exactly one start record" "start records: $starts"

  result_line="$(grep '^cl2|result|' "$caller_out" | head -n 1)"
  payload="${result_line#cl2|result|}"
  record_is "$payload" loopOwnerTid serveOutcome serveKind serveText \
    handlerRan handlerTid poolSubmitted parkedSeen pushed childDone childResult jobResult request reply ||
    setup_error "the caller's result record is not the declared field list" "record: [$result_line]"

  loop_owner="$(field loopOwnerTid "$payload")" ||
    setup_error "the result record has no single loopOwnerTid field" "record: [$result_line]"
  serve_outcome="$(field serveOutcome "$payload")" ||
    setup_error "the result record has no single serveOutcome field" "record: [$result_line]"
  serve_kind="$(field serveKind "$payload")" ||
    setup_error "the result record has no single serveKind field" "record: [$result_line]"
  serve_text="$(field serveText "$payload")" ||
    setup_error "the result record has no single serveText field" "record: [$result_line]"
  handler_ran="$(field handlerRan "$payload")" ||
    setup_error "the result record has no single handlerRan field" "record: [$result_line]"
  handler_tid="$(field handlerTid "$payload")" ||
    setup_error "the result record has no single handlerTid field" "record: [$result_line]"
  pool_submitted="$(field poolSubmitted "$payload")" ||
    setup_error "the result record has no single poolSubmitted field" "record: [$result_line]"
  parked_seen="$(field parkedSeen "$payload")" ||
    setup_error "the result record has no single parkedSeen field" "record: [$result_line]"
  pushed="$(field pushed "$payload")" ||
    setup_error "the result record has no single pushed field" "record: [$result_line]"
  child_done="$(field childDone "$payload")" ||
    setup_error "the result record has no single childDone field" "record: [$result_line]"
  child_result="$(field childResult "$payload")" ||
    setup_error "the result record has no single childResult field" "record: [$result_line]"
  job_result="$(field jobResult "$payload")" ||
    setup_error "the result record has no single jobResult field" "record: [$result_line]"
  request_text="$(field request "$payload")" ||
    setup_error "the result record has no single request field" "record: [$result_line]"
  reply_text="$(field reply "$payload")" ||
    setup_error "the result record has no single reply field" "record: [$result_line]"

  case "$loop_owner" in
  '' | *[!0-9]*) setup_error "loopOwnerTid [$loop_owner] is not a thread id" "record: [$result_line]" ;;
  esac
  case "$parked_seen" in
  '' | *[!0-9]*) setup_error "parkedSeen [$parked_seen] is not a numeric count" "record: [$result_line]" ;;
  esac

  [ "$serve_outcome" = ok ] ||
    then_failed "serveShared returned $serve_kind [$serve_text] instead of a clean result" \
      "record: [$result_line]"
  [ "$handler_ran" = 1 ] ||
    then_failed "the handler did not observe its request; no handler thread reached the caller" \
      "record: [$result_line]"
  [ "$handler_tid" = "$loop_owner" ] ||
    then_failed "the handler ran on thread $handler_tid, not the caller loop's owner $loop_owner" \
      "the route must serve its bodies on the loop the caller owns" \
      "record: [$result_line]"
  [ "$pool_submitted" = 1 ] ||
    then_failed "the handler did not record its poolSubmitted stage" \
      "record: [$result_line]"
  [ "$parked_seen" -ge 1 ] ||
    then_failed "the pool job recorded parkedSeen [$parked_seen], not a recorded parked serving driver" \
      "record: [$result_line]"
  [ "$pushed" = 1 ] ||
    then_failed "the pool job did not record its pushed stage" \
      "record: [$result_line]"
  [ "$child_done" = 1 ] ||
    then_failed "the child did not record its childDone stage" \
      "record: [$result_line]"
  [ "$child_result" != "-" ] ||
    then_failed "the child recorded no result" \
      "record: [$result_line]"
  [ "$job_result" = "$child_result" ] ||
    then_failed "the job result [$job_result] is not the child's result [$child_result]" \
      "the job's result must be computable only after the pushed child ran" \
      "record: [$result_line]"
  [ "$request_text" = "$cl2_request" ] ||
    then_failed "the handler recorded request [$request_text], not the fixture's request [$cl2_request]" \
      "record: [$result_line]"
  marker_is poolSubmitted ||
    then_failed "the handler's poolSubmitted marker is absent or malformed" \
      "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"
  marker_is pushed ||
    then_failed "the pool job's pushed marker is absent or malformed" \
      "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"
  marker_is childDone ||
    then_failed "the child's childDone marker is absent or malformed" \
      "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"

  expected_reply="cl2-marker:${job_result}${cl2_request}"
  [ "$reply_text" = "$expected_reply" ] ||
    then_failed "the record's reply [$reply_text] is not derived from the job's result [$job_result] and the request [$cl2_request]" \
      "record: [$result_line]"
  expected_bytes="$(receipt_of "${expected_reply}"$'\n')"
  [ "$client_bytes" = "$expected_bytes" ] ||
    then_failed "the caller's client received [$client_bytes], not the derived reply [$expected_bytes]" \
      "the reply must be cl2-marker: + the job's own result + the request text" \
      "record: [$result_line]" \
      "client record: [$client_line]"
  [ "$caller_status" -eq 0 ] ||
    setup_error "the caller exited $caller_status after reporting its result" \
      "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"
  printf '%s|ok|loopOwnerTid=%s|handlerTid=%s|parkedSeen=%s|jobResult=%s|reply=%s\n' \
    "$scenario" "$loop_owner" "$handler_tid" "$parked_seen" "$job_result" "$reply_text"
  ;;
eof | reset)
  count="${client_bytes%%:*}"
  [ "$count" -gt 0 ] &&
    then_failed "the caller's client connection ended ($client_result) after receiving [$client_bytes]; it must receive the derived reply" \
      "record: [$client_line]"
  then_failed "the caller's client connection ended ($client_result) with no response; the handler must send the derived reply" \
    "record: [$client_line]"
  ;;
timeout)
  marker_is poolSubmitted ||
    setup_error "the poolSubmitted marker was absent before the client's reply bound expired" \
      "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"
  marker_is pushed ||
    setup_error "the pushed marker was absent before the client's reply bound expired" \
      "markers: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')"
  count="${client_bytes%%:*}"
  if [ "$count" -eq 0 ]; then
    if ! marker_is childDone; then
      then_failed "the pool job pushed the child's root into the serving worker's own queue while the serving driver was recorded parked, but \`childDone\` never appeared and the reply never arrived within the bound" \
        "poolSubmitted and pushed markers were observed; childDone was absent; no bytes arrived on the connection within ${cl2_reply_window}s" \
        "client record: [$client_line]" \
        "marker dir: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')" \
        "caller output: $(tr '\n' ' ' <"$caller_out" 2>/dev/null | cut -c1-400)"
    fi
    then_failed "the child ran and wrote childDone, but the awaiting handler's reply never appeared within the bound" \
      "client record: [$client_line]" \
      "marker dir: $(ls -1 "$marker_dir" 2>/dev/null | tr '\n' ' ')" \
      "caller output: $(tr '\n' ' ' <"$caller_out" 2>/dev/null | cut -c1-400)"
  fi
  then_failed "the caller's client connection timed out after receiving [$client_bytes]; a partial reply is still a reply" \
    "record: [$client_line]"
  ;;
*)
  setup_error "the fixture client reported an unrecognized result [$client_result]" \
    "client record: [$client_line]"
  ;;
esac

elif [ "$scenario" = CL3 ]; then

# --- CL3: the owner-route maker gate, both sides ————————————————————————————————————————————————————————————
marker_dir="$tmp/cl3-markers"
mkdir -p "$marker_dir" || setup_error "could not create the fixture marker directory"

# The declared refusal identity, evaluated against the tree under test. The constants are read from the compiled
# module itself, never retyped; a tree that declares neither constant answers the unknown identifier, which is
# recorded as the absence of the refusal form rather than reported as a setup fault.
cat >"$tmp/CL3Constants.lean" <<'LEAN'
import LeanIn.Sched.Executor
#eval IO.println s!"cl3|constant|message={LeanIn.Sched.Executor.foreignMakerRefusalMessage}|exit={LeanIn.Sched.Executor.foreignMakerRefusalExitCode}"
LEAN
constants_status=0
bounded_build lake env lean "$tmp/CL3Constants.lean" >"$tmp/cl3-constants.out" 2>"$tmp/cl3-constants.err" ||
  constants_status=$?
constants_present=0
expected_message=""
expected_exit=""
if [ "$constants_status" -eq 0 ]; then
  constants_records="$(grep -c '^cl3|constant|' "$tmp/cl3-constants.out" 2>/dev/null || true)"
  [ "$constants_records" -eq 1 ] ||
    setup_error "the constant evaluation wrote $constants_records constant records, expected 1" \
      "output: $(tr '\n' ' ' <"$tmp/cl3-constants.out" | cut -c1-400)"
  constants_line="$(grep '^cl3|constant|' "$tmp/cl3-constants.out" | head -n 1)"
  constants_payload="${constants_line#cl3|constant|}"
  record_is "$constants_payload" message exit ||
    setup_error "the constant record is not message/exit" "record: [$constants_line]"
  expected_message="$(field message "$constants_payload")" ||
    setup_error "the constant record has no single message field" "record: [$constants_line]"
  expected_exit="$(field exit "$constants_payload")" ||
    setup_error "the constant record has no single exit field" "record: [$constants_line]"
  case "$expected_exit" in
  '' | *[!0-9]*) setup_error "the declared refusal exit [$expected_exit] is not numeric" \
      "record: [$constants_line]" ;;
  esac
  constants_present=1
else
  # Lean reports elaboration diagnostics on stdout, so the absence check reads both captured streams.
  cat "$tmp/cl3-constants.out" "$tmp/cl3-constants.err" >"$tmp/cl3-constants.log"
  if grep -q 'unknownIdentifier' "$tmp/cl3-constants.log" &&
    { grep -q 'foreignMakerRefusalMessage' "$tmp/cl3-constants.log" ||
      grep -q 'foreignMakerRefusalExitCode' "$tmp/cl3-constants.log"; }; then
    constants_present=0
  else
    setup_error "evaluating the refusal constants failed for an unexpected reason" \
      "log: $(tail -n 20 "$tmp/cl3-constants.log" | tr '\n' ' ')"
  fi
fi

# --- arm A: the owner-thread affirmative control ————————————————————————————————————————————————————————————
armA_out="$tmp/cl3-armA.out"
armA_err="$tmp/cl3-armA.err"
armA_status=0
timeout -k 5 "$cl3_arm_bound" "$caller_exe" armA >"$armA_out" 2>"$armA_err" || armA_status=$?
[ "$armA_status" -eq 124 ] &&
  setup_error "arm A did not finish within ${cl3_arm_bound}s" \
    "caller output: $(tr '\n' ' ' <"$armA_out" | cut -c1-400)" \
    "caller stderr: $(tr '\n' ' ' <"$armA_err" | cut -c1-400)"
if [ "$armA_status" -ne 0 ]; then
  then_failed "arm A's owner-thread push did not return: the caller exited $armA_status" \
    "a push from a thread bound with LaneProvenance.withLane e.ownerInstanceId 0 must be accepted" \
    "caller stderr: $(tail -n 5 "$armA_err" | tr '\n' ' ')" \
    "caller output: $(tr '\n' ' ' <"$armA_out" | cut -c1-400)"
fi
[ -s "$armA_err" ] &&
  then_failed "arm A's owner-thread push wrote to stderr: $(tail -n 5 "$armA_err" | tr '\n' ' ')" \
    "the owner-thread push must be accepted with no refusal"
while IFS= read -r line; do
  case "$line" in
  '' | 'cl3|arm=A|'*) : ;;
  *) setup_error "arm A wrote an unrecognized record" "line: [$line]" ;;
  esac
done <"$armA_out"
armA_records="$(grep -c '^cl3|arm=A|' "$armA_out" 2>/dev/null || true)"
[ "$armA_records" -eq 1 ] ||
  setup_error "arm A wrote $armA_records result records, expected 1" \
    "caller output: $(tr '\n' ' ' <"$armA_out" | cut -c1-400)"
armA_line="$(grep '^cl3|arm=A|' "$armA_out" | head -n 1)"
armA_payload="${armA_line#cl3|arm=A|}"
record_is "$armA_payload" beforePush pushed taken ||
  setup_error "arm A's result record is not the declared field list" "record: [$armA_line]"
armA_before="$(field beforePush "$armA_payload")" ||
  setup_error "arm A's result record has no single beforePush field" "record: [$armA_line]"
armA_pushed="$(field pushed "$armA_payload")" ||
  setup_error "arm A's result record has no single pushed field" "record: [$armA_line]"
armA_taken="$(field taken "$armA_payload")" ||
  setup_error "arm A's result record has no single taken field" "record: [$armA_line]"
case "$armA_pushed" in
'' | *[!0-9]*) setup_error "arm A's pushed value [$armA_pushed] is not numeric" "record: [$armA_line]" ;;
esac
[ "$armA_before" = none ] ||
  then_failed "the take detector found an item before arm A's push: beforePush=$armA_before" \
    "the fresh lane must read empty before the owner-route push" \
    "record: [$armA_line]"
[ "$armA_taken" = "$armA_pushed" ] ||
  then_failed "arm A's take returned [$armA_taken], not the pushed item [$armA_pushed]" \
    "the owner-thread push through the owner route must leave the pushed item takeable" \
    "record: [$armA_line]"
printf '%s control A: the owner-thread push of %s was taken by the same take detector\n' \
  "$scenario" "$armA_taken"

# --- arm D: the stopping-carve-out control ————————————————————————————————————————————————————————————————————
armD_out="$tmp/cl3-armD.out"
armD_err="$tmp/cl3-armD.err"
armD_status=0
timeout -k 5 "$cl3_arm_bound" "$caller_exe" armD >"$armD_out" 2>"$armD_err" || armD_status=$?
[ "$armD_status" -eq 124 ] &&
  setup_error "arm D did not finish within ${cl3_arm_bound}s" \
    "caller output: $(tr '\n' ' ' <"$armD_out" | cut -c1-400)" \
    "caller stderr: $(tr '\n' ' ' <"$armD_err" | cut -c1-400)"
if [ "$armD_status" -ne 0 ]; then
  then_failed "arm D's stopping-carve-out push did not return: the caller exited $armD_status" \
    "an unbound-thread push through the owner route while the executor is stopping must append unchanged" \
    "caller stderr: $(tail -n 5 "$armD_err" | tr '\n' ' ')" \
    "caller output: $(tr '\n' ' ' <"$armD_out" | cut -c1-400)"
fi
[ -s "$armD_err" ] &&
  then_failed "arm D's stopping-carve-out push wrote to stderr: $(tail -n 5 "$armD_err" | tr '\n' ' ')" \
    "the stopping carve-out must append with no refusal"
while IFS= read -r line; do
  case "$line" in
  '' | 'cl3|arm=D|'*) : ;;
  *) setup_error "arm D wrote an unrecognized record" "line: [$line]" ;;
  esac
done <"$armD_out"
armD_records="$(grep -c '^cl3|arm=D|' "$armD_out" 2>/dev/null || true)"
[ "$armD_records" -eq 1 ] ||
  setup_error "arm D wrote $armD_records result records, expected 1" \
    "caller output: $(tr '\n' ' ' <"$armD_out" | cut -c1-400)"
armD_line="$(grep '^cl3|arm=D|' "$armD_out" | head -n 1)"
armD_payload="${armD_line#cl3|arm=D|}"
record_is "$armD_payload" beforePush stopping pushed taken ||
  setup_error "arm D's result record is not the declared field list" "record: [$armD_line]"
armD_before="$(field beforePush "$armD_payload")" ||
  setup_error "arm D's result record has no single beforePush field" "record: [$armD_line]"
armD_stopping="$(field stopping "$armD_payload")" ||
  setup_error "arm D's result record has no single stopping field" "record: [$armD_line]"
armD_pushed="$(field pushed "$armD_payload")" ||
  setup_error "arm D's result record has no single pushed field" "record: [$armD_line]"
armD_taken="$(field taken "$armD_payload")" ||
  setup_error "arm D's result record has no single taken field" "record: [$armD_line]"
case "$armD_pushed" in
'' | *[!0-9]*) setup_error "arm D's pushed value [$armD_pushed] is not numeric" "record: [$armD_line]" ;;
esac
[ "$armD_before" = none ] ||
  then_failed "the take detector found an item before arm D's push: beforePush=$armD_before" \
    "the fresh lane must read empty before the stopping-carve-out push" \
    "record: [$armD_line]"
[ "$armD_stopping" = 1 ] ||
  then_failed "the executor was not stopping when arm D pushed: stopping=$armD_stopping" \
    "the carve-out applies only while the executor is stopping" \
    "record: [$armD_line]"
[ "$armD_taken" = "$armD_pushed" ] ||
  then_failed "arm D's take returned [$armD_taken], not the pushed item [$armD_pushed]" \
    "an unbound-thread push while stopping must append unchanged and be takeable" \
    "record: [$armD_line]"
printf '%s control D: the stopping-carve-out push of %s was taken by the same take detector\n' \
  "$scenario" "$armD_taken"

# --- arm B: the restored-binding teardown delivery ———————————————————————————————————————————————————————————
announce_b="$tmp/cl3-announceB"
armB_out="$tmp/cl3-armB.out"
armB_err="$tmp/cl3-armB.err"
rm -f "$announce_b" "$armB_out" "$armB_err"
timeout -k 5 "$cl3_arm_bound" "$caller_exe" armB "$announce_b" >"$armB_out" 2>"$armB_err" &
caller_pid=$!

b_port=""
b_announced=""
b_complete=0
b_deadline=$((SECONDS + announce_bound))
while [ "$SECONDS" -lt "$b_deadline" ]; do
  if [ -s "$announce_b" ] && [ -z "$(tail -c 1 "$announce_b" 2>/dev/null)" ]; then
    b_announced="$(head -n 1 "$announce_b" 2>/dev/null)"
    b_complete=1
    if parse_observable_addr "$b_announced"; then
      b_port="$addr_port"
    fi
    break
  fi
  kill -0 "$caller_pid" 2>/dev/null || break
  sleep 0.02
done
if [ -z "$b_port" ] && [ "$b_complete" -eq 1 ]; then
  then_failed "arm B's announce wrote [$b_announced], which is not a loopback address with a numeric port" \
    "the announced address is the route's own output, so a value that does not parse is the scenario's Then"
fi
if [ -z "$b_port" ]; then
  kill -TERM "$caller_pid" 2>/dev/null || true
  wait "$caller_pid" 2>/dev/null
  b_status=$?
  caller_pid=""
  if grep -q '^cl3|arm=B|' "$armB_out" 2>/dev/null; then
    then_failed "arm B's raw-exit route exited $b_status before announcing an address" \
      "record: [$(grep '^cl3|arm=B|' "$armB_out" | head -n 1)]" \
      "caller stderr: $(tail -n 5 "$armB_err" | tr '\n' ' ')"
  fi
  setup_error "arm B's route published no loopback address within ${announce_bound}s" \
    "caller output: $(tr '\n' ' ' <"$armB_out" 2>/dev/null | cut -c1-400)" \
    "caller stderr: $(tail -n 5 "$armB_err" 2>/dev/null | tr '\n' ' ')"
fi

client_status=0
timeout "$cl3_client_bound" python3 - "$b_port" >"$tmp/cl3-client.out" 2>"$tmp/cl3-client.err" <<'PY' || client_status=$?
import socket
import sys

sock = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=30)
try:
    print("cl3Client|connected=1", flush=True)
finally:
    sock.close()
PY
if [ "$client_status" -eq 124 ]; then
  setup_error "arm B's loopback client did not finish within ${cl3_client_bound}s" \
    "client stderr: $(tail -n 5 "$tmp/cl3-client.err" | tr '\n' ' ')"
fi
[ "$client_status" -eq 0 ] ||
  then_failed "the announced listener refused arm B's loopback client connection" \
    "the route announced a bound address, so refusing the connection is its behaviour, not a setup fault" \
    "announced address: [$b_announced]" \
    "client stderr: $(tail -n 5 "$tmp/cl3-client.err" | tr '\n' ' ')"
grep -q '^cl3Client|connected=1$' "$tmp/cl3-client.out" ||
  setup_error "arm B's loopback client produced no connection record" \
    "client output: $(tr '\n' ' ' <"$tmp/cl3-client.out" | cut -c1-400)"

wait "$caller_pid"
armB_status=$?
caller_pid=""
[ "$armB_status" -eq 124 ] &&
  setup_error "arm B did not finish within ${cl3_arm_bound}s" \
    "caller output: $(tr '\n' ' ' <"$armB_out" | cut -c1-400)" \
    "caller stderr: $(tr '\n' ' ' <"$armB_err" | cut -c1-400)"
if [ "$armB_status" -ne 0 ]; then
  then_failed "arm B's raw-exit teardown aborted the caller with exit $armB_status instead of returning its pair" \
    "the leaving carrier's teardown delivery through the owner route runs under the restored lane binding" \
    "caller stderr: $(tail -n 5 "$armB_err" | tr '\n' ' ')" \
    "caller output: $(tr '\n' ' ' <"$armB_out" | cut -c1-400)"
fi
[ -s "$armB_err" ] &&
  then_failed "arm B's raw-exit teardown wrote to stderr: $(tail -n 5 "$armB_err" | tr '\n' ' ')" \
    "the teardown delivery must succeed with no refusal"
while IFS= read -r line; do
  case "$line" in
  '' | 'cl3|arm=B|'*) : ;;
  *) setup_error "arm B wrote an unrecognized record" "line: [$line]" ;;
  esac
done <"$armB_out"
armB_records="$(grep -c '^cl3|arm=B|' "$armB_out" 2>/dev/null || true)"
[ "$armB_records" -eq 1 ] ||
  setup_error "arm B wrote $armB_records result records, expected 1" \
    "caller output: $(tr '\n' ' ' <"$armB_out" | cut -c1-400)"
armB_line="$(grep '^cl3|arm=B|' "$armB_out" | head -n 1)"
armB_payload="${armB_line#cl3|arm=B|}"
record_is "$armB_payload" beforeRoute outer carriers inner taken ||
  setup_error "arm B's result record is not the declared field list" "record: [$armB_line]"
armB_before="$(field beforeRoute "$armB_payload")" ||
  setup_error "arm B's result record has no single beforeRoute field" "record: [$armB_line]"
armB_outer="$(field outer "$armB_payload")" ||
  setup_error "arm B's result record has no single outer field" "record: [$armB_line]"
armB_carriers="$(field carriers "$armB_payload")" ||
  setup_error "arm B's result record has no single carriers field" "record: [$armB_line]"
armB_inner="$(field inner "$armB_payload")" ||
  setup_error "arm B's result record has no single inner field" "record: [$armB_line]"
armB_taken="$(field taken "$armB_payload")" ||
  setup_error "arm B's result record has no single taken field" "record: [$armB_line]"
[ "$armB_before" = none ] ||
  then_failed "the take detector found an item on the lane before arm B's route: beforeRoute=$armB_before" \
    "the fresh lane must read empty before the teardown delivery" \
    "record: [$armB_line]"
[ "$armB_outer" = returned ] ||
  then_failed "arm B's raw-exit route raised instead of returning its existing pair: outer=$armB_outer" \
    "the route reports a raw carrier exit in the inner error of the pair it returns" \
    "record: [$armB_line]"
[ "$armB_carriers" = 1 ] ||
  then_failed "arm B's route returned carriers=$armB_carriers, not the one carrier it started" \
    "record: [$armB_line]"
[ "$armB_inner" = error ] ||
  then_failed "arm B's route returned inner=$armB_inner, not the raw carrier exit's error" \
    "record: [$armB_line]"
[ "$armB_taken" = some ] ||
  then_failed "arm B's teardown delivery left no takeable item on the lane: taken=$armB_taken" \
    "the leaving carrier's owner-route abort of the parked own-listener accept must append under the restored binding" \
    "record: [$armB_line]"
printf '%s arm B: the raw-exit teardown returned its pair and its owner-route delivery was taken\n' "$scenario"

# --- arm C: the foreign push on a live, non-stopping executor ————————————————————————————————————————————————
armC_out="$tmp/cl3-armC.out"
armC_err="$tmp/cl3-armC.err"
armC_status=0
timeout -k 5 "$cl3_arm_bound" "$caller_exe" armC "$marker_dir" >"$armC_out" 2>"$armC_err" || armC_status=$?
[ "$armC_status" -eq 124 ] &&
  setup_error "arm C did not finish within ${cl3_arm_bound}s; a refusal is a process exit, not a hang" \
    "caller output: $(tr '\n' ' ' <"$armC_out" | cut -c1-400)" \
    "caller stderr: $(tr '\n' ' ' <"$armC_err" | cut -c1-400)"
marker_is armCPush ||
  setup_error "arm C's push marker is absent or malformed" \
    "the caller did not reach the push; a failure before the push is a setup defect, not the scenario's Then" \
    "caller status: $armC_status" \
    "caller output: $(tr '\n' ' ' <"$armC_out" | cut -c1-400)" \
    "caller stderr: $(tr '\n' ' ' <"$armC_err" | cut -c1-400)"

probe_line=""
result_line=""
while IFS= read -r line; do
  case "$line" in
  '') : ;;
  'cl3|probe|arm=C|'*)
    [ -z "$probe_line" ] ||
      setup_error "arm C wrote more than one probe record" "line: [$line]"
    probe_line="$line"
    ;;
  'cl3|arm=C|'*)
    [ -z "$result_line" ] ||
      setup_error "arm C wrote more than one result record" "line: [$line]"
    result_line="$line"
    ;;
  *) setup_error "arm C wrote an unrecognized record" "line: [$line]" ;;
  esac
done <"$armC_out"
[ -n "$probe_line" ] ||
  setup_error "arm C wrote no probe record before its push" \
    "caller output: $(tr '\n' ' ' <"$armC_out" | cut -c1-400)"
probe_payload="${probe_line#cl3|probe|arm=C|}"
record_is "$probe_payload" beforePush item ||
  setup_error "arm C's probe record is not the declared field list" "record: [$probe_line]"
probe_before="$(field beforePush "$probe_payload")" ||
  setup_error "arm C's probe record has no single beforePush field" "record: [$probe_line]"
probe_item="$(field item "$probe_payload")" ||
  setup_error "arm C's probe record has no single item field" "record: [$probe_line]"
case "$probe_item" in
'' | *[!0-9]*) setup_error "arm C's probe item [$probe_item] is not numeric" "record: [$probe_line]" ;;
esac
[ "$probe_before" = none ] ||
  then_failed "the take detector found an item before arm C's push: beforePush=$probe_before" \
    "the fresh lane must read empty before the foreign push" \
    "record: [$probe_line]"

if [ -n "$result_line" ]; then
  result_payload="${result_line#cl3|arm=C|}"
  record_is "$result_payload" afterPush taken ||
    setup_error "arm C's result record is not the declared field list" "record: [$result_line]"
  result_after="$(field afterPush "$result_payload")" ||
    setup_error "arm C's result record has no single afterPush field" "record: [$result_line]"
  result_taken="$(field taken "$result_payload")" ||
    setup_error "arm C's result record has no single taken field" "record: [$result_line]"
  if [ "$constants_present" -eq 1 ]; then
    then_failed "arm C's foreign push on a live, non-stopping executor returned [$result_after] with taken=$result_taken instead of terminating the process" \
      "the push from a thread with no lane binding must be refused at the point of cause" \
      "expected exit: [$expected_exit]" \
      "expected stderr: [$expected_message]" \
      "observed exit: [$armC_status]" \
      "observed stderr: [$(tail -n 5 "$armC_err" | tr '\n' ' ')]" \
      "record: [$result_line]"
  fi
  then_failed "the tree declares no refusal message/exit constants (unknown identifier) and arm C's foreign push returned instead of refusing" \
    "no refusal exists on this route under any name at this tree" \
    "observed exit: [$armC_status]" \
    "observed stderr: [$(tail -n 5 "$armC_err" | tr '\n' ' ')]" \
    "record: [$result_line]" \
    "probe: [$probe_line]"
fi

if [ "$constants_present" -eq 0 ]; then
  then_failed "the tree declares no refusal message/exit constants (unknown identifier), and arm C exited $armC_status without a taken-item record" \
    "the refusal form is absent on this tree" \
    "observed stderr: [$(tail -n 5 "$armC_err" | tr '\n' ' ')]" \
    "caller output: $(tr '\n' ' ' <"$armC_out" | cut -c1-400)"
fi

[ "$armC_status" -eq "$expected_exit" ] ||
  then_failed "arm C's process exit status was $armC_status, not Executor.foreignMakerRefusalExitCode [$expected_exit]" \
    "the refusal must terminate the process with the declared exit status" \
    "expected stderr: [$expected_message]" \
    "observed stderr: [$(tail -n 5 "$armC_err" | tr '\n' ' ')]" \
    "caller output: $(tr '\n' ' ' <"$armC_out" | cut -c1-400)"
printf '%s\n' "$expected_message" >"$tmp/cl3-refusal.expected"
if ! cmp -s "$armC_err" "$tmp/cl3-refusal.expected"; then
  then_failed "arm C's stderr was not exactly Executor.foreignMakerRefusalMessage followed by a newline" \
    "expected bytes: $(wc -c <"$tmp/cl3-refusal.expected" | tr -d ' ')" \
    "expected: [$expected_message]" \
    "observed bytes: $(wc -c <"$armC_err" | tr -d ' ')" \
    "observed: [$(sed -n 'l' "$armC_err" 2>/dev/null | tr '\n' ' ')]" \
    "caller output: $(tr '\n' ' ' <"$armC_out" | cut -c1-400)"
fi
# The item non-delivery is the absence of the arm result record the same detector reads in arms A, B and D: the
# probe shows the lane empty before the push and no taken record follows it.
printf '%s arm C: the foreign push ended the process with exit %s and the declared message; no taken-item record followed\n' \
  "$scenario" "$armC_status"

printf '%s|ok|armA=%s|armB=%s|armC=refused|armD=%s\n' \
  "$scenario" "$armA_taken" "$armB_taken" "$armD_taken"

elif [ "$scenario" = CL4 ]; then

# --- CL4: the accepted foreign pinned push runs the installed carrier wake ——————————————————————————————————
# The three arms share one detector: a counting callback installed through the public `Executor.setCarrierWake`
# seam on a bare one-worker executor. The compiled caller reads the counter after the arm's action and prints
# it in the arm's record; the fixture parses that record field by field. Each arm is its own invocation of the
# compiled caller, and arm A's `wakeCount=1` is the scenario's own Then.

# run_cl4_arm <arm-letter> <subcommand> <field>... — run one arm and require the process to exit 0 with empty
# stderr and one `cl4|arm=<letter>|` record carrying the declared field list, leaving the line in wake_line and
# the payload in wake_payload. A timeout bounds an invocation and is a setup error, never an outcome.
run_cl4_arm() {
  local arm="$1" subcommand="$2"
  shift 2
  local out="$tmp/cl4-arm$arm.out" err="$tmp/cl4-arm$arm.err" status=0 line count
  timeout -k 5 "$cl4_arm_bound" "$caller_exe" "$subcommand" >"$out" 2>"$err" || status=$?
  [ "$status" -eq 124 ] &&
    setup_error "arm $arm did not finish within ${cl4_arm_bound}s" \
      "caller output: $(tr '\n' ' ' <"$out" | cut -c1-400)" \
      "caller stderr: $(tr '\n' ' ' <"$err" | cut -c1-400)"
  if [ "$status" -ne 0 ]; then
    then_failed "arm $arm did not return: the caller exited $status" \
      "caller stderr: $(tail -n 5 "$err" | tr '\n' ' ')" \
      "caller output: $(tr '\n' ' ' <"$out" | cut -c1-400)"
  fi
  [ -s "$err" ] &&
    then_failed "arm $arm wrote to stderr: $(tail -n 5 "$err" | tr '\n' ' ')" \
      "caller output: $(tr '\n' ' ' <"$out" | cut -c1-400)"
  while IFS= read -r line; do
    case "$line" in
    '' | "cl4|arm=$arm|"*) : ;;
    *) setup_error "arm $arm wrote an unrecognized record" "line: [$line]" ;;
    esac
  done <"$out"
  count="$(grep -c "^cl4|arm=$arm|" "$out" 2>/dev/null || true)"
  [ "$count" -eq 1 ] ||
    setup_error "arm $arm wrote $count result records, expected 1" \
      "caller output: $(tr '\n' ' ' <"$out" | cut -c1-400)"
  wake_line="$(grep "^cl4|arm=$arm|" "$out" | head -n 1)"
  wake_payload="${wake_line#cl4|arm=$arm|}"
  record_is "$wake_payload" "$@" ||
    setup_error "arm $arm's result record is not the declared field list" "record: [$wake_line]"
}

# --- arm A: the accepted foreign pinned push ——————————————————————————————————————————————————————————————————
run_cl4_arm A wakeA accepted wakeCount taken
armA_accepted="$(field accepted "$wake_payload")" ||
  setup_error "arm A's result record has no single accepted field" "record: [$wake_line]"
armA_wake="$(field wakeCount "$wake_payload")" ||
  setup_error "arm A's result record has no single wakeCount field" "record: [$wake_line]"
armA_taken="$(field taken "$wake_payload")" ||
  setup_error "arm A's result record has no single taken field" "record: [$wake_line]"
case "$armA_wake" in
'' | *[!0-9]*) setup_error "arm A's wakeCount [$armA_wake] is not numeric" "record: [$wake_line]" ;;
esac
[ "$armA_accepted" = true ] ||
  then_failed "arm A's foreign pinned push was not accepted: accepted=$armA_accepted" \
    "the foreign push on a live, non-stopping executor must be accepted" \
    "record: [$wake_line]"
[ "$armA_taken" = 101 ] ||
  then_failed "arm A's take returned [$armA_taken], not the pushed item [101]" \
    "the accepted foreign push must deliver the pushed item to the same take detector" \
    "record: [$wake_line]"
[ "$armA_wake" -eq 1 ] ||
  then_failed "arm A's accepted foreign pinned push ran the installed carrier wake $armA_wake time(s), not 1" \
    "the accepted foreign path must invoke the installed wake after its inject section" \
    "record: [$wake_line]"
printf '%s arm A: the accepted foreign push of %s ran the installed wake %s time(s) and the item was taken\n' \
  "$scenario" "$armA_taken" "$armA_wake"

# --- arm B: the owner-route no-wake control ————————————————————————————————————————————————————————————————————
run_cl4_arm B wakeB wakeCount taken
armB_wake="$(field wakeCount "$wake_payload")" ||
  setup_error "arm B's result record has no single wakeCount field" "record: [$wake_line]"
armB_taken="$(field taken "$wake_payload")" ||
  setup_error "arm B's result record has no single taken field" "record: [$wake_line]"
case "$armB_wake" in
'' | *[!0-9]*) setup_error "arm B's wakeCount [$armB_wake] is not numeric" "record: [$wake_line]" ;;
esac
[ "$armB_wake" -eq 0 ] ||
  then_failed "arm B's owner-route push ran the installed carrier wake $armB_wake time(s), not 0" \
    "an owner-origin push is exempt from the wake rule and must issue no wake" \
    "record: [$wake_line]"
[ "$armB_taken" = 102 ] ||
  then_failed "arm B's take returned [$armB_taken], not the pushed item [102]" \
    "the owner-route push on the worker's own lane binding must deliver the pushed item" \
    "record: [$wake_line]"
printf '%s control B: the owner-route push of %s ran the installed wake %s time(s) and the item was taken\n' \
  "$scenario" "$armB_taken" "$armB_wake"

# --- arm C: the refused-branch no-wake control —————————————————————————————————————————————————————————————————
run_cl4_arm C wakeC accepted wakeCount
armC_accepted="$(field accepted "$wake_payload")" ||
  setup_error "arm C's result record has no single accepted field" "record: [$wake_line]"
armC_wake="$(field wakeCount "$wake_payload")" ||
  setup_error "arm C's result record has no single wakeCount field" "record: [$wake_line]"
case "$armC_wake" in
'' | *[!0-9]*) setup_error "arm C's wakeCount [$armC_wake] is not numeric" "record: [$wake_line]" ;;
esac
[ "$armC_accepted" = false ] ||
  then_failed "arm C's foreign pinned push on the stopped executor was accepted: accepted=$armC_accepted" \
    "stop closes admission, so the foreign push must report the refusal" \
    "record: [$wake_line]"
[ "$armC_wake" -eq 0 ] ||
  then_failed "arm C's refused foreign pinned push ran the installed carrier wake $armC_wake time(s), not 0" \
    "the refused branch must issue no wake" \
    "record: [$wake_line]"
printf '%s control C: the refused foreign push ran the installed wake %s time(s)\n' \
  "$scenario" "$armC_wake"

printf '%s|ok|armA=taken=%s,wakeCount=%s|armB=taken=%s,wakeCount=%s|armC=refused,wakeCount=%s\n' \
  "$scenario" "$armA_taken" "$armA_wake" "$armB_taken" "$armB_wake" "$armC_wake"

fi

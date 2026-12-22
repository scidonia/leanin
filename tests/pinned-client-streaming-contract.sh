#!/usr/bin/env bash
# Pinned client streaming contract fixture: see tests/pinned-client-streaming-contract.md.
#
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS1
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS2
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS3
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS4
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS5
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS6
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS7
#   nix develop -c bash tests/pinned-client-streaming-contract.sh PCS8
#
# The caller under test is tests/pinned-client-streaming-contract.lean, compiled as a temporary downstream caller
# and linked against the built `tcpClient` tree (no new Lake target). Peers are local Python loopback fixtures.
# Exit statuses: 0 every named field and relation holds; 1 the scenario's own Then failed; 2 setup only
# (build, compile, link, peer staging, malformed/absent subject record shape, or a bounded watchdog expiry).
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'pinned-client-streaming-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_STREAMING_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_STREAMING_BUILD_WATCHDOG:-900}"
readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly scenario="${1:-}"

case "$scenario" in
PCS1 | PCS2 | PCS3 | PCS4 | PCS5 | PCS6 | PCS7 | PCS8) ;;
*)
  printf 'pinned-client-streaming-contract: SETUP ERROR: usage: %s PCS1|PCS2|PCS3|PCS4|PCS5|PCS6|PCS7|PCS8\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'pinned-client-streaming-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s|Then failed|%s\n' "$scenario" "$1"
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/pinned-streaming.XXXXXX")" || setup_error "cannot create a temporary directory"
pids=()
driver_pid=""
cleanup() {
  local pid
  for pid in "${pids[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  if [ -n "${driver_pid:-}" ]; then kill "$driver_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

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

fields_of() {
  local rec="$1"
  case "$rec" in
  *'|'*'|'*) printf '%s' "${rec#*|*|}" ;;
  *) printf '%s' "$rec" ;;
  esac
}

record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k key
  local -A seen=()
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    key="${tok%%=*}"
    [ -z "${seen[$key]:-}" ] || return 1
    seen[$key]=1
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    then_failed "$what has no single nonempty $key field (record: [$rec])"
  printf -v "$var" '%s' "$val"
}

require_decimal() {
  local value="$1" what="$2" rec="$3"
  [ -n "$value" ] || then_failed "$what is empty (record: [$rec])"
  case "$value" in
  *[!0-9]*) then_failed "$what [$value] is not decimal (record: [$rec])" ;;
  esac
}

hex_valid() {
  local hex="$1" len="$2"
  case "$hex" in *[!0-9a-f]*) return 1 ;; esac
  [ $((${#hex} % 2)) -eq 0 ] || return 1
  [ $((${#hex} / 2)) -eq "$len" ] || return 1
  return 0
}

# check_hex_pair <record> <hexkey> <lenkey> <what> — bind and validate a hex/length pair; empty bytes are "-".
check_hex_pair() {
  local rec="$1" hkey="$2" lkey="$3" what="$4" hex len
  bound_field hex "$hkey" "$rec" "$what"
  bound_field len "$lkey" "$rec" "$what"
  require_decimal "$len" "$what $lkey" "$rec"
  if [ "$len" -eq 0 ]; then
    [ "$hex" = "-" ] || then_failed "$what $hkey is [$hex], expected - for length 0"
  else
    hex_valid "$hex" "$len" || then_failed "$what $hkey [$hex] is not lowercase even-length hex of length $len"
  fi
}

expect_eq() {
  local actual="$1" expected="$2" what="$3" rec="$4"
  [ "$actual" = "$expected" ] ||
    then_failed "$what is [$actual], expected [$expected] (record: [$rec])"
}

subject_record() {
  local id="$1" line
  local -a matches=()
  if [ -f "$tmp/driver.out" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      case "$line" in
      "record:pinnedStream|case=$id|"*) matches+=("$line") ;;
      esac
    done < "$tmp/driver.out"
  fi
  [ "${#matches[@]}" -eq 1 ] ||
    then_failed "$id: the caller did not print exactly one record:pinnedStream|case=$id| line (found ${#matches[@]})" \
      "stdout: [$(cat "$tmp/driver.out" 2>/dev/null || true)]" "stderr: [$(cat "$tmp/driver.err" 2>/dev/null || true)]"
  printf '%s' "${matches[0]}"
}

check_subject_shape() {
  local rec="$1" id="$2" what="$3"
  shift 3
  record_is "$(fields_of "$rec")" "$@" ||
    then_failed "$what record does not have exactly the declared fields in order (record: [$rec])"
}

peer_record() {
  local file="$1" prefix="$2" what="$3" line
  local -a lines=()
  [ -f "$file" ] || setup_error "$what: the peer wrote no record" "file: $file"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    lines+=("$line")
  done < "$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "$what: the peer wrote ${#lines[@]} nonempty lines, expected one" \
      "content: [$(cat "$file" 2>/dev/null || true)]"
  case "${lines[0]}" in
  "$prefix"*) : ;;
  *) setup_error "$what: the peer record does not start $prefix" "content: [${lines[0]}]" ;;
  esac
  printf '%s' "${lines[0]}"
}

check_peer_shape() {
  local rec="$1" prefix="$2" what="$3"
  shift 3
  case "$rec" in
  "$prefix"*) : ;;
  *) setup_error "$what: the peer record does not start $prefix" "record: [$rec]" ;;
  esac
  record_is "$(fields_of "$rec")" "$@" ||
    setup_error "$what: the peer record is structurally malformed" "record: [$rec]"
}

wait_file() {
  local file="$1" what="$2" i
  for i in $(seq 1 1200); do
    [ -s "$file" ] && return 0
    sleep 0.025
  done
  setup_error "$what: did not appear within the bounded wait" "file: $file" \
    "driver stderr: [$(cat "$tmp/driver.err" 2>/dev/null || true)]"
}

wait_peer_pid() {
  local pid="$1" what="$2" rc
  wait "$pid"
  rc=$?
  case "$rc" in
  0) return 0 ;;
  124) setup_error "$what: the peer outlived the watchdog" ;;
  137) setup_error "$what: the peer was killed" ;;
  *) setup_error "$what: the peer exited $rc" "$(tail -n 20 "$tmp/$what.log" 2>/dev/null || true)" ;;
  esac
}

start_peer() { # <name> <script> <args...>
  local name="$1" script="$2"
  shift 2
  timeout "$WATCHDOG" python3 -u "$script" "$@" >"$tmp/$name.log" 2>&1 &
  pids+=("$!")
}

owner_refusal_for() {
  printf "%s: the step is not firing on the PinnedClient's owning carrier; run the operation on the lane that connected the client, or return the handle to that lane" "$1"
}

write_peers() {
  cat >"$tmp/trigger.py" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
c = None
for _ in range(400):
    try:
        c = socket.create_connection(("127.0.0.1", port), timeout=5)
        break
    except OSError:
        time.sleep(0.02)
if c is None:
    sys.exit(1)
c.settimeout(90)
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
except OSError:
    pass
c.close()
PY

  cat >"$tmp/pcs1_peer.py" <<'PY'
import socket, sys
portf, readyfifo, readgofifo, progressf, recf, donef = sys.argv[1:7]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
open(progressf, "w").write("seen=0")
with open(readyfifo, "w") as f:
    f.write("ready\n")
with open(readgofifo, "r") as f:
    f.read()
c.settimeout(60.0)
buf = b""
eof = 0
try:
    while True:
        d = c.recv(4096)
        if not d:
            eof = 1
            break
        buf += d
except OSError:
    eof = 0
resp = b"pcs1-resp"
try:
    c.sendall(resp)
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("PCS1|peer|key=%d|requestHex=%s|requestLen=%d|responseHex=%s|responseLen=%d|eof=%d\n" % (
    port, buf.hex() if buf else "-", len(buf), resp.hex(), len(resp), eof))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pcs2_peer.py" <<'PY'
import socket, sys
portf, recf, donef, respText = sys.argv[1:5]
resp = respText.encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
c.settimeout(60.0)
buf = b""
eof = 0
try:
    while True:
        d = c.recv(4096)
        if not d:
            eof = 1
            break
        buf += d
except OSError:
    eof = 0
try:
    c.sendall(resp)
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("PCS2|peer|key=%d|requestHex=%s|requestLen=%d|responseHex=%s|responseLen=%d|eof=%d\n" % (
    port, buf.hex() if buf else "-", len(buf), resp.hex(), len(resp), eof))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pcs3_peer.py" <<'PY'
import socket, sys
portf, replygofifo, recf, donef = sys.argv[1:5]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
c.settimeout(60.0)
buf = b""
eof = 0
try:
    while True:
        d = c.recv(4096)
        if not d:
            eof = 1
            break
        buf += d
except OSError:
    eof = 0
with open(replygofifo, "r") as f:
    f.read()
resp = b"resp3"
try:
    c.sendall(resp)
except OSError:
    pass
c.close()
s.close()
open(recf, "w").write("PCS3|peer|key=%d|requestHex=%s|requestLen=%d|responseHex=%s|responseLen=%d|eof=%d\n" % (
    port, buf.hex() if buf else "-", len(buf), resp.hex(), len(resp), eof))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pcs4_peer.py" <<'PY'
import socket, sys
portf, recf, donef = sys.argv[1:4]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")

def drain(c):
    c.settimeout(60.0)
    buf = b""
    eof = 0
    try:
        while True:
            d = c.recv(4096)
            if not d:
                eof = 1
                break
            buf += d
    except OSError:
        eof = 0
    return buf, eof

c1, _ = s.accept()
buf1, eof1 = drain(c1)
c1.close()
c2, _ = s.accept()
buf2, eof2 = drain(c2)
resp = b"resp4"
try:
    c2.sendall(resp)
except OSError:
    pass
c2.close()
s.close()
open(recf, "w").write("PCS4|peer|key=%d|arm1RequestHex=%s|arm1RequestLen=%d|arm1Eof=%d|arm2RequestHex=%s|arm2RequestLen=%d|arm2Eof=%d|arm2ResponseHex=%s\n" % (
    port, buf1.hex() if buf1 else "-", len(buf1), eof1,
    buf2.hex() if buf2 else "-", len(buf2), eof2, resp.hex()))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pcs5_peer.py" <<'PY'
import socket, sys
portf, recf, donef = sys.argv[1:4]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")

def drain(c):
    c.settimeout(60.0)
    buf = b""
    eof = 0
    try:
        while True:
            d = c.recv(4096)
            if not d:
                eof = 1
                break
            buf += d
    except OSError:
        eof = 0
    return buf, eof

c1, _ = s.accept()
buf1, eof1 = drain(c1)
resp1 = b"resp5"
try:
    c1.sendall(resp1)
except OSError:
    pass
c1.close()
c2, _ = s.accept()
buf2, eof2 = drain(c2)
resp2 = b"resp5b"
try:
    c2.sendall(resp2)
except OSError:
    pass
c2.close()
s.close()
open(recf, "w").write("PCS5|peer|key=%d|conn1ReqHex=%s|conn1ReqLen=%d|conn1Eof=%d|conn1RespHex=%s|conn2ReqHex=%s|conn2ReqLen=%d|conn2Eof=%d|conn2RespHex=%s\n" % (
    port, buf1.hex() if buf1 else "-", len(buf1), eof1, resp1.hex(),
    buf2.hex() if buf2 else "-", len(buf2), eof2, resp2.hex()))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pcs6_peer.py" <<'PY'
import socket, sys
portf, recf, donef, respText = sys.argv[1:5]
resp = respText.encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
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
try:
    c.sendall(resp)
except OSError:
    pass
try:
    c.shutdown(socket.SHUT_WR)
except OSError:
    pass
eof = 0
try:
    while True:
        d = c.recv(4096)
        if not d:
            eof = 1
            break
except OSError:
    eof = 0
c.close()
s.close()
open(recf, "w").write("PCS6|peer|key=%d|requestHex=%s|requestLen=%d|responseHex=%s|responseLen=%d|eof=%d\n" % (
    port, buf.hex() if buf else "-", len(buf), resp.hex(), len(resp), eof))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pcs7_peer.py" <<'PY'
import socket, sys
portf, recf, donef, respText = sys.argv[1:5]
resp = respText.encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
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
try:
    c.sendall(resp)
except OSError:
    pass
try:
    c.shutdown(socket.SHUT_WR)
except OSError:
    pass
eof = 0
try:
    while True:
        d = c.recv(4096)
        if not d:
            eof = 1
            break
except OSError:
    eof = 0
c.close()
s.close()
open(recf, "w").write("PCS7|peer|key=%d|requestHex=%s|requestLen=%d|responseHex=%s|responseLen=%d|eof=%d\n" % (
    port, buf.hex() if buf else "-", len(buf), resp.hex(), len(resp), eof))
open(donef, "w").write("done\n")
PY

  cat >"$tmp/pcs8_peer.py" <<'PY'
import socket, sys
portf, recf, donef, respText = sys.argv[1:5]
resp = respText.encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
port = s.getsockname()[1]
open(portf, "w").write(str(port) + "\n")
c, _ = s.accept()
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
try:
    c.sendall(resp)
except OSError:
    pass
try:
    c.shutdown(socket.SHUT_WR)
except OSError:
    pass
eof = 0
try:
    while True:
        d = c.recv(4096)
        if not d:
            eof = 1
            break
except OSError:
    eof = 0
c.close()
s.close()
open(recf, "w").write("PCS8|peer|key=%d|requestHex=%s|requestLen=%d|responseHex=%s|responseLen=%d|eof=%d\n" % (
    port, buf.hex() if buf else "-", len(buf), resp.hex(), len(resp), eof))
open(donef, "w").write("done\n")
PY
}

build_driver() {
  local loader="$tmp/lp-atomic.so"
  local atomic="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv="$repo_root/.lake/build/lib/libnetuv.a"
  bounded_build lake build tcpClient >"$tmp/tcpClient-build.log" 2>&1 ||
    setup_error "tcpClient did not build" "$(tail -n 30 "$tmp/tcpClient-build.log")"
  bounded_build lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/loader-build.log" 2>&1 ||
    setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/loader-build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  [ -f "$atomic" ] || setup_error "missing interpreter object: $atomic" "run: lake build LeanIn.Runtime.AtomicUInt64"
  [ -f "$netuv" ] || setup_error "missing socket shim archive: $netuv" "run: lake build netuv"
  if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic" "$netuv" -luv >"$tmp/loader.log" 2>&1; then
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
  fi
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c "$tmp/caller.c" \
    <"$repo_root/tests/pinned-client-streaming-contract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the contract caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/caller.c" ] || setup_error "the contract caller produced no C output"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  bounded_build lake env leanc -o "$tmp/driver" "$tmp/caller.c" "@$tmp/link.rsp" >"$tmp/link.log" 2>&1 ||
    setup_error "the contract caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/driver" ] || setup_error "the contract caller was not produced"
}

# start_driver <group-port-file> <driver args...> — start the caller, trigger the group listener, wait bounded.
start_driver() {
  local groupf="$1"
  shift
  timeout "$WATCHDOG" "$tmp/driver" "$@" >"$tmp/driver.out" 2>"$tmp/driver.err" &
  driver_pid=$!
  wait_file "$groupf" "the group listener port"
  local gport
  gport="$(head -n 1 "$groupf")"
  [ -n "$gport" ] || setup_error "the group listener published no port"
  if ! timeout "$WATCHDOG" python3 "$tmp/trigger.py" "$gport" >"$tmp/trigger.log" 2>&1; then
    setup_error "the trigger connection to the group listener failed" "$(cat "$tmp/trigger.log" 2>/dev/null || true)"
  fi
  wait "$driver_pid"
  local rc=$?
  driver_pid=""
  case "$rc" in
  0) ;;
  124) setup_error "the contract caller outlived the watchdog (${WATCHDOG}s)" \
        "$(tail -n 20 "$tmp/driver.err" 2>/dev/null || true)" ;;
  137) setup_error "the contract caller was terminated by SIGKILL" ;;
  *) setup_error "the contract caller exited $rc" \
       "$(tail -n 20 "$tmp/driver.err" 2>/dev/null || true)" \
       "$(tail -n 10 "$tmp/driver.out" 2>/dev/null || true)" ;;
  esac
}

# --- PCS1 ----------------------------------------------------------------------------------------

check_pcs1() {
  local portf="$tmp/pcs1.port" readyfifo="$tmp/pcs1.ready" readgofifo="$tmp/pcs1.readgo"
  local progressf="$tmp/pcs1.progress" recf="$tmp/pcs1.rec" donef="$tmp/pcs1.done"
  local groupf="$tmp/pcs1.group" port rec body
  local route handlerError done handlerTid metric0Tid liftValue liftTid liftCaught
  local awaitBeforeTid awaitAfterTid awaitValue peerProgressBeforePumps connect openSession
  local openStream requestBody pump1 pump2 pump3 pull1 pull2 pull3 afterPumpTid responseBody
  local responseHex responseLen afterEof afterDrainTid sourceTids sourceCloseCount closeStream closeSession
  mkfifo "$readyfifo" "$readgofifo" || setup_error "PCS1: could not create peer FIFOs"
  start_peer pcs1 "$tmp/pcs1_peer.py" "$portf" "$readyfifo" "$readgofifo" "$progressf" "$recf" "$donef"
  wait_file "$portf" "PCS1 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS1 "$port" "$groupf" "$readyfifo" "$readgofifo" "$progressf"
  rec="$(subject_record PCS1)"
  check_subject_shape "$rec" PCS1 "PCS1" route handlerError done handlerTid metric0Tid liftValue liftTid \
    liftCaught awaitBeforeTid awaitAfterTid awaitValue peerProgressBeforePumps connect openSession openStream \
    requestBody pump1 pump2 pump3 pull1 pull2 pull3 afterPumpTid responseBody responseHex responseLen afterEof \
    afterDrainTid sourceTids sourceCloseCount closeStream closeSession
  bound_field route route "$rec" PCS1
  bound_field handlerError handlerError "$rec" PCS1
  bound_field done done "$rec" PCS1
  bound_field handlerTid handlerTid "$rec" PCS1
  bound_field metric0Tid metric0Tid "$rec" PCS1
  bound_field liftValue liftValue "$rec" PCS1
  bound_field liftTid liftTid "$rec" PCS1
  bound_field liftCaught liftCaught "$rec" PCS1
  bound_field awaitBeforeTid awaitBeforeTid "$rec" PCS1
  bound_field awaitAfterTid awaitAfterTid "$rec" PCS1
  bound_field awaitValue awaitValue "$rec" PCS1
  bound_field peerProgressBeforePumps peerProgressBeforePumps "$rec" PCS1
  bound_field connect connect "$rec" PCS1
  bound_field openSession openSession "$rec" PCS1
  bound_field openStream openStream "$rec" PCS1
  bound_field requestBody requestBody "$rec" PCS1
  bound_field pump1 pump1 "$rec" PCS1
  bound_field pump2 pump2 "$rec" PCS1
  bound_field pump3 pump3 "$rec" PCS1
  bound_field pull1 pull1 "$rec" PCS1
  bound_field pull2 pull2 "$rec" PCS1
  bound_field pull3 pull3 "$rec" PCS1
  bound_field afterPumpTid afterPumpTid "$rec" PCS1
  bound_field responseBody responseBody "$rec" PCS1
  bound_field responseHex responseHex "$rec" PCS1
  bound_field responseLen responseLen "$rec" PCS1
  bound_field afterEof afterEof "$rec" PCS1
  bound_field afterDrainTid afterDrainTid "$rec" PCS1
  bound_field sourceTids sourceTids "$rec" PCS1
  bound_field sourceCloseCount sourceCloseCount "$rec" PCS1
  bound_field closeStream closeStream "$rec" PCS1
  bound_field closeSession closeSession "$rec" PCS1
  expect_eq "$route" ok "PCS1 route" "$rec"
  expect_eq "$handlerError" none "PCS1 handlerError" "$rec"
  expect_eq "$done" 1 "PCS1 done" "$rec"
  require_decimal "$handlerTid" "PCS1 handlerTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS1 metric0Tid" "$rec"
  expect_eq "$liftValue" 41 "PCS1 liftValue" "$rec"
  expect_eq "$liftTid" "$handlerTid" "PCS1 liftTid" "$rec"
  expect_eq "$liftCaught" "caught:userError:lift-boom" "PCS1 liftCaught" "$rec"
  expect_eq "$awaitBeforeTid" "$handlerTid" "PCS1 awaitBeforeTid" "$rec"
  expect_eq "$awaitAfterTid" "$handlerTid" "PCS1 awaitAfterTid" "$rec"
  expect_eq "$awaitValue" "value:7" "PCS1 awaitValue" "$rec"
  expect_eq "$peerProgressBeforePumps" "seen=0" "PCS1 peerProgressBeforePumps" "$rec"
  expect_eq "$connect" ok "PCS1 connect" "$rec"
  expect_eq "$openSession" ok "PCS1 openSession" "$rec"
  expect_eq "$openStream" ok "PCS1 openStream" "$rec"
  expect_eq "$requestBody" ok "PCS1 requestBody" "$rec"
  expect_eq "$pump1" "ok:some:6162" "PCS1 pump1" "$rec"
  expect_eq "$pump2" "ok:some:6364" "PCS1 pump2" "$rec"
  expect_eq "$pump3" "ok:none" "PCS1 pump3" "$rec"
  expect_eq "$pull1" 1 "PCS1 pull1" "$rec"
  expect_eq "$pull2" 2 "PCS1 pull2" "$rec"
  expect_eq "$pull3" 3 "PCS1 pull3" "$rec"
  expect_eq "$afterPumpTid" "$handlerTid" "PCS1 afterPumpTid" "$rec"
  expect_eq "$responseBody" ok "PCS1 responseBody" "$rec"
  expect_eq "$afterEof" "ok:none" "PCS1 afterEof" "$rec"
  expect_eq "$afterDrainTid" "$handlerTid" "PCS1 afterDrainTid" "$rec"
  expect_eq "$sourceTids" "$handlerTid,$handlerTid,$handlerTid" "PCS1 sourceTids" "$rec"
  expect_eq "$sourceCloseCount" 1 "PCS1 sourceCloseCount" "$rec"
  expect_eq "$closeStream" ok "PCS1 closeStream" "$rec"
  expect_eq "$closeSession" ok "PCS1 closeSession" "$rec"
  wait_file "$donef" "PCS1 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs1"
  local peer bodyp pkey preqHex preqLen prespHex prespLen peof
  peer="$(peer_record "$recf" "PCS1|peer|" "PCS1 peer")"
  check_peer_shape "$peer" "PCS1|peer|" "PCS1 peer" key requestHex requestLen responseHex responseLen eof
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS1 peer"
  bound_field preqHex requestHex "$bodyp" "PCS1 peer"
  bound_field preqLen requestLen "$bodyp" "PCS1 peer"
  bound_field prespHex responseHex "$bodyp" "PCS1 peer"
  bound_field prespLen responseLen "$bodyp" "PCS1 peer"
  bound_field peof eof "$bodyp" "PCS1 peer"
  expect_eq "$pkey" "$port" "PCS1 peer key" "$peer"
  require_decimal "$preqLen" "PCS1 peer requestLen" "$peer"
  require_decimal "$prespLen" "PCS1 peer responseLen" "$peer"
  hex_valid "$preqHex" "$preqLen" || then_failed "PCS1 peer requestHex [$preqHex] invalid for length $preqLen"
  hex_valid "$prespHex" "$prespLen" || then_failed "PCS1 peer responseHex [$prespHex] invalid for length $prespLen"
  expect_eq "$preqLen" 4 "PCS1 peer requestLen" "$peer"
  expect_eq "$preqHex" 61626364 "PCS1 peer requestHex" "$peer"
  expect_eq "$prespLen" 9 "PCS1 peer responseLen" "$peer"
  expect_eq "$prespHex" 706373312d72657370 "PCS1 peer responseHex" "$peer"
  expect_eq "$peof" 1 "PCS1 peer eof" "$peer"
  require_decimal "$responseLen" "PCS1 responseLen" "$rec"
  expect_eq "$responseLen" "$prespLen" "PCS1 responseLen vs peer" "$rec"
  expect_eq "$responseHex" "$prespHex" "PCS1 responseHex vs peer" "$rec"
  printf 'PCS1|ok|requestHex=%s|requestLen=%s|responseHex=%s|responseLen=%s|handlerTid=%s|pullCounts=1,2,3\n' \
    "$preqHex" "$preqLen" "$prespHex" "$prespLen" "$handlerTid"
}

last_peer_pid() { printf '%s' "${pids[${#pids[@]}-1]}"; }

# --- PCS2 ----------------------------------------------------------------------------------------

check_pcs2() {
  local portf="$tmp/pcs2.port" recf="$tmp/pcs2.rec" donef="$tmp/pcs2.done" groupf="$tmp/pcs2.group"
  local port rec
  start_peer pcs2 "$tmp/pcs2_peer.py" "$portf" "$recf" "$donef" "resp2"
  wait_file "$portf" "PCS2 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS2 "$port" "$groupf"
  rec="$(subject_record PCS2)"
  check_subject_shape "$rec" PCS2 "PCS2" route handlerError done handlerTid metric0Tid metric1Tid \
    connect openSession openStream childTid startOn cancelKind cancelMsg responseKind responseMsg pumpKind \
    pumpMsg ownerPump1 ownerPump2 ownerPump3 ownerReqTid ownerRespHex ownerRespLen closeStream closeSession
  local route handlerError done handlerTid metric0Tid metric1Tid connect openSession openStream childTid
  local startOn cancelKind cancelMsg responseKind responseMsg pumpKind pumpMsg ownerPump1 ownerPump2
  local ownerPump3 ownerReqTid ownerRespHex ownerRespLen closeStream closeSession
  bound_field route route "$rec" PCS2
  bound_field handlerError handlerError "$rec" PCS2
  bound_field done done "$rec" PCS2
  bound_field handlerTid handlerTid "$rec" PCS2
  bound_field metric0Tid metric0Tid "$rec" PCS2
  bound_field metric1Tid metric1Tid "$rec" PCS2
  bound_field connect connect "$rec" PCS2
  bound_field openSession openSession "$rec" PCS2
  bound_field openStream openStream "$rec" PCS2
  bound_field childTid childTid "$rec" PCS2
  bound_field startOn startOn "$rec" PCS2
  bound_field cancelKind cancelKind "$rec" PCS2
  bound_field cancelMsg cancelMsg "$rec" PCS2
  bound_field responseKind responseKind "$rec" PCS2
  bound_field responseMsg responseMsg "$rec" PCS2
  bound_field pumpKind pumpKind "$rec" PCS2
  bound_field pumpMsg pumpMsg "$rec" PCS2
  bound_field ownerPump1 ownerPump1 "$rec" PCS2
  bound_field ownerPump2 ownerPump2 "$rec" PCS2
  bound_field ownerPump3 ownerPump3 "$rec" PCS2
  bound_field ownerReqTid ownerReqTid "$rec" PCS2
  bound_field ownerRespHex ownerRespHex "$rec" PCS2
  bound_field ownerRespLen ownerRespLen "$rec" PCS2
  bound_field closeStream closeStream "$rec" PCS2
  bound_field closeSession closeSession "$rec" PCS2
  expect_eq "$route" ok "PCS2 route" "$rec"
  expect_eq "$handlerError" none "PCS2 handlerError" "$rec"
  expect_eq "$done" 1 "PCS2 done" "$rec"
  require_decimal "$handlerTid" "PCS2 handlerTid" "$rec"
  require_decimal "$metric0Tid" "PCS2 metric0Tid" "$rec"
  require_decimal "$metric1Tid" "PCS2 metric1Tid" "$rec"
  require_decimal "$childTid" "PCS2 childTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS2 metric0Tid" "$rec"
  [ "$metric1Tid" != "$metric0Tid" ] ||
    then_failed "PCS2 metric1Tid equals metric0Tid [$metric1Tid] (record: [$rec])"
  expect_eq "$childTid" "$metric1Tid" "PCS2 childTid" "$rec"
  [ "$childTid" != "$handlerTid" ] ||
    then_failed "PCS2 childTid equals handlerTid [$childTid] (record: [$rec])"
  expect_eq "$connect" ok "PCS2 connect" "$rec"
  expect_eq "$openSession" ok "PCS2 openSession" "$rec"
  expect_eq "$openStream" ok "PCS2 openStream" "$rec"
  # affirmative owner exchange on the same handle/connection
  expect_eq "$ownerPump1" "ok:some:6162" "PCS2 ownerPump1" "$rec"
  expect_eq "$ownerPump2" "ok:some:6364" "PCS2 ownerPump2" "$rec"
  expect_eq "$ownerPump3" "ok:none" "PCS2 ownerPump3" "$rec"
  expect_eq "$ownerReqTid" "$handlerTid" "PCS2 ownerReqTid" "$rec"
  require_decimal "$ownerRespLen" "PCS2 ownerRespLen" "$rec"
  expect_eq "$ownerRespLen" 5 "PCS2 ownerRespLen" "$rec"
  expect_eq "$ownerRespHex" 7265737032 "PCS2 ownerRespHex" "$rec"
  expect_eq "$closeStream" ok "PCS2 closeStream" "$rec"
  expect_eq "$closeSession" ok "PCS2 closeSession" "$rec"
  expect_eq "$startOn" completed "PCS2 startOn" "$rec"
  expect_eq "$cancelKind" "error:io" "PCS2 cancelKind" "$rec"
  expect_eq "$cancelMsg" "$(owner_refusal_for StreamHandle.cancel)" "PCS2 cancelMsg" "$rec"
  expect_eq "$responseKind" "error:io" "PCS2 responseKind" "$rec"
  expect_eq "$responseMsg" "$(owner_refusal_for StreamHandle.responseBody)" "PCS2 responseMsg" "$rec"
  expect_eq "$pumpKind" "error:io" "PCS2 pumpKind" "$rec"
  expect_eq "$pumpMsg" "$(owner_refusal_for StreamHandle.pumpRequest)" "PCS2 pumpMsg" "$rec"
  wait_file "$donef" "PCS2 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs2"
  local peer bodyp pkey preqHex preqLen prespHex prespLen peof
  peer="$(peer_record "$recf" "PCS2|peer|" "PCS2 peer")"
  check_peer_shape "$peer" "PCS2|peer|" "PCS2 peer" key requestHex requestLen responseHex responseLen eof
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS2 peer"
  bound_field preqHex requestHex "$bodyp" "PCS2 peer"
  bound_field preqLen requestLen "$bodyp" "PCS2 peer"
  bound_field prespHex responseHex "$bodyp" "PCS2 peer"
  bound_field prespLen responseLen "$bodyp" "PCS2 peer"
  bound_field peof eof "$bodyp" "PCS2 peer"
  expect_eq "$pkey" "$port" "PCS2 peer key" "$peer"
  require_decimal "$preqLen" "PCS2 peer requestLen" "$peer"
  require_decimal "$prespLen" "PCS2 peer responseLen" "$peer"
  hex_valid "$preqHex" "$preqLen" || then_failed "PCS2 peer requestHex invalid"
  hex_valid "$prespHex" "$prespLen" || then_failed "PCS2 peer responseHex invalid"
  expect_eq "$preqHex" 61626364 "PCS2 peer requestHex" "$peer"
  expect_eq "$preqLen" 4 "PCS2 peer requestLen" "$peer"
  expect_eq "$peof" 1 "PCS2 peer eof" "$peer"
  expect_eq "$ownerRespHex" "$prespHex" "PCS2 ownerRespHex vs peer" "$rec"
  printf 'PCS2|ok|handlerTid=%s|metric0Tid=%s|childTid=%s|metric1Tid=%s|ownerRespHex=%s\n' \
    "$handlerTid" "$metric0Tid" "$childTid" "$metric1Tid" "$ownerRespHex"
}

# --- PCS3 ----------------------------------------------------------------------------------------

check_pcs3() {
  local portf="$tmp/pcs3.port" replygo="$tmp/pcs3.replygo" recf="$tmp/pcs3.rec" donef="$tmp/pcs3.done"
  local groupf="$tmp/pcs3.group" port rec
  mkfifo "$replygo" || setup_error "PCS3: could not create reply gate FIFO"
  start_peer pcs3 "$tmp/pcs3_peer.py" "$portf" "$replygo" "$recf" "$donef"
  wait_file "$portf" "PCS3 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS3 "$port" "$groupf" "$replygo"
  rec="$(subject_record PCS3)"
  check_subject_shape "$rec" PCS3 "PCS3" route handlerError done handlerTid metric0Tid connect openSession \
    openStream openStream2 pumpEntered pullBeforeSecond pumpSecond pump1 pullAfterChild finish responseBody \
    respEntered respSecond respFirst respEof afterReleaseTid closeStream closeSession
  local route handlerError done handlerTid metric0Tid connect openSession openStream openStream2 pumpEntered
  local pullBeforeSecond pumpSecond pump1 pullAfterChild finish responseBody respEntered respSecond
  local respFirst respEof afterReleaseTid closeStream closeSession
  bound_field route route "$rec" PCS3
  bound_field handlerError handlerError "$rec" PCS3
  bound_field done done "$rec" PCS3
  bound_field handlerTid handlerTid "$rec" PCS3
  bound_field metric0Tid metric0Tid "$rec" PCS3
  bound_field connect connect "$rec" PCS3
  bound_field openSession openSession "$rec" PCS3
  bound_field openStream openStream "$rec" PCS3
  bound_field openStream2 openStream2 "$rec" PCS3
  bound_field pumpEntered pumpEntered "$rec" PCS3
  bound_field pullBeforeSecond pullBeforeSecond "$rec" PCS3
  bound_field pumpSecond pumpSecond "$rec" PCS3
  bound_field pump1 pump1 "$rec" PCS3
  bound_field pullAfterChild pullAfterChild "$rec" PCS3
  bound_field finish finish "$rec" PCS3
  bound_field responseBody responseBody "$rec" PCS3
  bound_field respEntered respEntered "$rec" PCS3
  bound_field respSecond respSecond "$rec" PCS3
  bound_field respFirst respFirst "$rec" PCS3
  bound_field respEof respEof "$rec" PCS3
  bound_field afterReleaseTid afterReleaseTid "$rec" PCS3
  bound_field closeStream closeStream "$rec" PCS3
  bound_field closeSession closeSession "$rec" PCS3
  expect_eq "$route" ok "PCS3 route" "$rec"
  expect_eq "$handlerError" none "PCS3 handlerError" "$rec"
  expect_eq "$done" 1 "PCS3 done" "$rec"
  require_decimal "$handlerTid" "PCS3 handlerTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS3 metric0Tid" "$rec"
  expect_eq "$afterReleaseTid" "$handlerTid" "PCS3 afterReleaseTid" "$rec"
  expect_eq "$connect" ok "PCS3 connect" "$rec"
  expect_eq "$openSession" ok "PCS3 openSession" "$rec"
  expect_eq "$openStream" ok "PCS3 openStream" "$rec"
  expect_eq "$openStream2" "error:busy" "PCS3 openStream2" "$rec"
  expect_eq "$pumpEntered" "value:()" "PCS3 pumpEntered" "$rec"
  expect_eq "$pullBeforeSecond" 1 "PCS3 pullBeforeSecond" "$rec"
  expect_eq "$pumpSecond" "error:busy" "PCS3 pumpSecond" "$rec"
  expect_eq "$pump1" "ok:some:6368756e6b33" "PCS3 pump1" "$rec"
  expect_eq "$pullAfterChild" 1 "PCS3 pullAfterChild" "$rec"
  expect_eq "$finish" ok "PCS3 finish" "$rec"
  expect_eq "$responseBody" ok "PCS3 responseBody" "$rec"
  expect_eq "$respEntered" "value:()" "PCS3 respEntered" "$rec"
  expect_eq "$respSecond" "error:busy" "PCS3 respSecond" "$rec"
  expect_eq "$respFirst" "ok:some:7265737033" "PCS3 respFirst" "$rec"
  expect_eq "$respEof" "ok:none" "PCS3 respEof" "$rec"
  expect_eq "$closeStream" ok "PCS3 closeStream" "$rec"
  expect_eq "$closeSession" ok "PCS3 closeSession" "$rec"
  wait_file "$donef" "PCS3 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs3"
  local peer bodyp pkey preqHex preqLen prespHex prespLen peof
  peer="$(peer_record "$recf" "PCS3|peer|" "PCS3 peer")"
  check_peer_shape "$peer" "PCS3|peer|" "PCS3 peer" key requestHex requestLen responseHex responseLen eof
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS3 peer"
  bound_field preqHex requestHex "$bodyp" "PCS3 peer"
  bound_field preqLen requestLen "$bodyp" "PCS3 peer"
  bound_field prespHex responseHex "$bodyp" "PCS3 peer"
  bound_field prespLen responseLen "$bodyp" "PCS3 peer"
  bound_field peof eof "$bodyp" "PCS3 peer"
  expect_eq "$pkey" "$port" "PCS3 peer key" "$peer"
  require_decimal "$preqLen" "PCS3 peer requestLen" "$peer"
  require_decimal "$prespLen" "PCS3 peer responseLen" "$peer"
  hex_valid "$preqHex" "$preqLen" || then_failed "PCS3 peer requestHex invalid"
  hex_valid "$prespHex" "$prespLen" || then_failed "PCS3 peer responseHex invalid"
  expect_eq "$preqHex" 6368756e6b33 "PCS3 peer requestHex" "$peer"
  expect_eq "$preqLen" 6 "PCS3 peer requestLen" "$peer"
  expect_eq "$prespHex" 7265737033 "PCS3 peer responseHex" "$peer"
  expect_eq "$prespLen" 5 "PCS3 peer responseLen" "$peer"
  expect_eq "$peof" 1 "PCS3 peer eof" "$peer"
  expect_eq "$respFirst" "ok:some:$prespHex" "PCS3 respFirst vs peer" "$rec"
  printf 'PCS3|ok|pump=one-chunk|busyPump=%s|busyResp=%s|requestHex=%s|responseHex=%s\n' \
    "$pumpSecond" "$respSecond" "$preqHex" "$prespHex"
}

# --- PCS4 ----------------------------------------------------------------------------------------

check_pcs4() {
  local portf="$tmp/pcs4.port" recf="$tmp/pcs4.rec" donef="$tmp/pcs4.done" groupf="$tmp/pcs4.group"
  local port rec
  start_peer pcs4 "$tmp/pcs4_peer.py" "$portf" "$recf" "$donef"
  wait_file "$portf" "PCS4 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS4 "$port" "$groupf"
  rec="$(subject_record PCS4)"
  check_subject_shape "$rec" PCS4 "PCS4" route handlerError done handlerTid metric0Tid connect openSession \
    openStream pumpEntered pullBeforeCancel cancel1 cancel2 closeCountAfterCancel responseAfterCancel \
    pumpAfterCancel finishAfterCancel requestAfterCancel openStreamAfterCancel closeAfterCancel childResult \
    closeCountAfterChild sessionCloseAfterCancel arm2Connect arm2OpenSession arm2OpenStream arm2Pump1 \
    arm2Pump2 arm2ResponseBody arm2RespHex arm2RespLen arm2CloseStream arm2RequestAfterClose \
    arm2PumpAfterClose arm2SessionClose
  local route handlerError done handlerTid metric0Tid connect openSession openStream pumpEntered
  local pullBeforeCancel cancel1 cancel2 closeCountAfterCancel responseAfterCancel pumpAfterCancel
  local finishAfterCancel requestAfterCancel openStreamAfterCancel closeAfterCancel
  local childResult closeCountAfterChild sessionCloseAfterCancel arm2Connect arm2OpenSession arm2OpenStream
  local arm2Pump1 arm2Pump2 arm2ResponseBody arm2RespHex arm2RespLen arm2CloseStream arm2RequestAfterClose
  local arm2PumpAfterClose arm2SessionClose
  bound_field route route "$rec" PCS4
  bound_field handlerError handlerError "$rec" PCS4
  bound_field done done "$rec" PCS4
  bound_field handlerTid handlerTid "$rec" PCS4
  bound_field metric0Tid metric0Tid "$rec" PCS4
  bound_field connect connect "$rec" PCS4
  bound_field openSession openSession "$rec" PCS4
  bound_field openStream openStream "$rec" PCS4
  bound_field pumpEntered pumpEntered "$rec" PCS4
  bound_field pullBeforeCancel pullBeforeCancel "$rec" PCS4
  bound_field cancel1 cancel1 "$rec" PCS4
  bound_field cancel2 cancel2 "$rec" PCS4
  bound_field closeCountAfterCancel closeCountAfterCancel "$rec" PCS4
  bound_field responseAfterCancel responseAfterCancel "$rec" PCS4
  bound_field pumpAfterCancel pumpAfterCancel "$rec" PCS4
  bound_field finishAfterCancel finishAfterCancel "$rec" PCS4
  bound_field requestAfterCancel requestAfterCancel "$rec" PCS4
  bound_field openStreamAfterCancel openStreamAfterCancel "$rec" PCS4
  bound_field closeAfterCancel closeAfterCancel "$rec" PCS4
  bound_field childResult childResult "$rec" PCS4
  bound_field closeCountAfterChild closeCountAfterChild "$rec" PCS4
  bound_field sessionCloseAfterCancel sessionCloseAfterCancel "$rec" PCS4
  bound_field arm2Connect arm2Connect "$rec" PCS4
  bound_field arm2OpenSession arm2OpenSession "$rec" PCS4
  bound_field arm2OpenStream arm2OpenStream "$rec" PCS4
  bound_field arm2Pump1 arm2Pump1 "$rec" PCS4
  bound_field arm2Pump2 arm2Pump2 "$rec" PCS4
  bound_field arm2ResponseBody arm2ResponseBody "$rec" PCS4
  bound_field arm2RespHex arm2RespHex "$rec" PCS4
  bound_field arm2RespLen arm2RespLen "$rec" PCS4
  bound_field arm2CloseStream arm2CloseStream "$rec" PCS4
  bound_field arm2RequestAfterClose arm2RequestAfterClose "$rec" PCS4
  bound_field arm2PumpAfterClose arm2PumpAfterClose "$rec" PCS4
  bound_field arm2SessionClose arm2SessionClose "$rec" PCS4
  expect_eq "$route" ok "PCS4 route" "$rec"
  expect_eq "$handlerError" none "PCS4 handlerError" "$rec"
  expect_eq "$done" 1 "PCS4 done" "$rec"
  require_decimal "$handlerTid" "PCS4 handlerTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS4 metric0Tid" "$rec"
  expect_eq "$connect" ok "PCS4 connect" "$rec"
  expect_eq "$openSession" ok "PCS4 openSession" "$rec"
  expect_eq "$openStream" ok "PCS4 openStream" "$rec"
  expect_eq "$pumpEntered" "value:()" "PCS4 pumpEntered" "$rec"
  expect_eq "$pullBeforeCancel" 1 "PCS4 pullBeforeCancel" "$rec"
  expect_eq "$cancel1" ok "PCS4 cancel1" "$rec"
  expect_eq "$cancel2" ok "PCS4 cancel2" "$rec"
  expect_eq "$closeCountAfterCancel" 1 "PCS4 closeCountAfterCancel" "$rec"
  expect_eq "$responseAfterCancel" "error:cancelled" "PCS4 responseAfterCancel" "$rec"
  expect_eq "$pumpAfterCancel" "error:cancelled" "PCS4 pumpAfterCancel" "$rec"
  expect_eq "$finishAfterCancel" "error:cancelled" "PCS4 finishAfterCancel" "$rec"
  expect_eq "$requestAfterCancel" "error:cancelled" "PCS4 requestAfterCancel" "$rec"
  expect_eq "$openStreamAfterCancel" "error:closed" "PCS4 openStreamAfterCancel" "$rec"
  expect_eq "$closeAfterCancel" ok "PCS4 closeAfterCancel" "$rec"
  case "$childResult" in
  error:closed | error:io | error:cancelled) ;;
  *) then_failed "PCS4 childResult is [$childResult], expected typed failure closed/io/cancelled" ;;
  esac
  expect_eq "$closeCountAfterChild" 1 "PCS4 closeCountAfterChild" "$rec"
  expect_eq "$sessionCloseAfterCancel" ok "PCS4 sessionCloseAfterCancel" "$rec"
  # clean exchange affirmative control
  expect_eq "$arm2Connect" ok "PCS4 arm2Connect" "$rec"
  expect_eq "$arm2OpenSession" ok "PCS4 arm2OpenSession" "$rec"
  expect_eq "$arm2OpenStream" ok "PCS4 arm2OpenStream" "$rec"
  expect_eq "$arm2Pump1" "ok:some:636c65616e" "PCS4 arm2Pump1" "$rec"
  expect_eq "$arm2Pump2" "ok:none" "PCS4 arm2Pump2" "$rec"
  expect_eq "$arm2ResponseBody" ok "PCS4 arm2ResponseBody" "$rec"
  require_decimal "$arm2RespLen" "PCS4 arm2RespLen" "$rec"
  expect_eq "$arm2RespLen" 5 "PCS4 arm2RespLen" "$rec"
  expect_eq "$arm2RespHex" 7265737034 "PCS4 arm2RespHex" "$rec"
  expect_eq "$arm2CloseStream" ok "PCS4 arm2CloseStream" "$rec"
  # post-close refusals after the healthy pump/response are present
  expect_eq "$arm2RequestAfterClose" "error:closed" "PCS4 arm2RequestAfterClose" "$rec"
  expect_eq "$arm2PumpAfterClose" "error:closed" "PCS4 arm2PumpAfterClose" "$rec"
  expect_eq "$arm2SessionClose" ok "PCS4 arm2SessionClose" "$rec"
  wait_file "$donef" "PCS4 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs4"
  local peer bodyp pkey a1Hex a1Len a1Eof a2Hex a2Len a2Eof a2RespHex
  peer="$(peer_record "$recf" "PCS4|peer|" "PCS4 peer")"
  check_peer_shape "$peer" "PCS4|peer|" "PCS4 peer" key arm1RequestHex arm1RequestLen arm1Eof \
    arm2RequestHex arm2RequestLen arm2Eof arm2ResponseHex
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS4 peer"
  bound_field a1Hex arm1RequestHex "$bodyp" "PCS4 peer"
  bound_field a1Len arm1RequestLen "$bodyp" "PCS4 peer"
  bound_field a1Eof arm1Eof "$bodyp" "PCS4 peer"
  bound_field a2Hex arm2RequestHex "$bodyp" "PCS4 peer"
  bound_field a2Len arm2RequestLen "$bodyp" "PCS4 peer"
  bound_field a2Eof arm2Eof "$bodyp" "PCS4 peer"
  bound_field a2RespHex arm2ResponseHex "$bodyp" "PCS4 peer"
  expect_eq "$pkey" "$port" "PCS4 peer key" "$peer"
  require_decimal "$a1Len" "PCS4 arm1RequestLen" "$peer"
  require_decimal "$a2Len" "PCS4 arm2RequestLen" "$peer"
  expect_eq "$a1Len" 0 "PCS4 arm1RequestLen" "$peer"
  expect_eq "$a1Hex" "-" "PCS4 arm1RequestHex" "$peer"
  expect_eq "$a1Eof" 1 "PCS4 arm1Eof" "$peer"
  hex_valid "$a2Hex" "$a2Len" || then_failed "PCS4 peer arm2RequestHex invalid"
  hex_valid "$a2RespHex" 5 || then_failed "PCS4 peer arm2ResponseHex invalid"
  expect_eq "$a2Hex" 636c65616e "PCS4 peer arm2RequestHex" "$peer"
  expect_eq "$a2Len" 5 "PCS4 arm2RequestLen" "$peer"
  expect_eq "$a2Eof" 1 "PCS4 arm2Eof" "$peer"
  expect_eq "$arm2RespHex" "$a2RespHex" "PCS4 arm2RespHex vs peer" "$rec"
  printf 'PCS4|ok|cancel1=%s|cancel2=%s|child=%s|peerArm1Eof=%s|arm2ResponseHex=%s\n' \
    "$cancel1" "$cancel2" "$childResult" "$a1Eof" "$arm2RespHex"
}

# --- PCS5 ----------------------------------------------------------------------------------------

check_pcs5() {
  local portf="$tmp/pcs5.port" recf="$tmp/pcs5.rec" donef="$tmp/pcs5.done" groupf="$tmp/pcs5.group"
  local port rec
  start_peer pcs5 "$tmp/pcs5_peer.py" "$portf" "$recf" "$donef"
  wait_file "$portf" "PCS5 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS5 "$port" "$groupf"
  rec="$(subject_record PCS5)"
  check_subject_shape "$rec" PCS5 "PCS5" route handlerError done handlerTid metric0Tid connect openSession \
    openStream pump1 pump1Msg pullCountAfterError closeAfterPump finish1 finish2 closeAfterFinish \
    pumpAfterFinish pullAfterFinish responseBody responseHex responseLen afterEof afterEof2 \
    responseClose1 responseClose2 responseNextAfterClose closeStream postCloseRequestBody \
    postCloseResponseBody postClosePump sessionClose sessionClose2 openStreamAfterClose armBConnect \
    armBOpenSession armBOpenStream armBPump1 armBPump2 armBResponseBody armBRespHex armBRespLen \
    armBCloseStream armBCloseSession
  local route handlerError done handlerTid metric0Tid connect openSession openStream pump1 pump1Msg
  local pullCountAfterError closeAfterPump finish1 finish2 closeAfterFinish pumpAfterFinish pullAfterFinish
  local responseBody responseHex responseLen afterEof afterEof2 responseClose1 responseClose2
  local responseNextAfterClose closeStream postCloseRequestBody postCloseResponseBody postClosePump
  local sessionClose sessionClose2 openStreamAfterClose armBConnect armBOpenSession armBOpenStream
  local armBPump1 armBPump2 armBResponseBody armBRespHex armBRespLen armBCloseStream armBCloseSession
  bound_field route route "$rec" PCS5
  bound_field handlerError handlerError "$rec" PCS5
  bound_field done done "$rec" PCS5
  bound_field handlerTid handlerTid "$rec" PCS5
  bound_field metric0Tid metric0Tid "$rec" PCS5
  bound_field connect connect "$rec" PCS5
  bound_field openSession openSession "$rec" PCS5
  bound_field openStream openStream "$rec" PCS5
  bound_field pump1 pump1 "$rec" PCS5
  bound_field pump1Msg pump1Msg "$rec" PCS5
  bound_field pullCountAfterError pullCountAfterError "$rec" PCS5
  bound_field closeAfterPump closeAfterPump "$rec" PCS5
  bound_field finish1 finish1 "$rec" PCS5
  bound_field finish2 finish2 "$rec" PCS5
  bound_field closeAfterFinish closeAfterFinish "$rec" PCS5
  bound_field pumpAfterFinish pumpAfterFinish "$rec" PCS5
  bound_field pullAfterFinish pullAfterFinish "$rec" PCS5
  bound_field responseBody responseBody "$rec" PCS5
  bound_field responseHex responseHex "$rec" PCS5
  bound_field responseLen responseLen "$rec" PCS5
  bound_field afterEof afterEof "$rec" PCS5
  bound_field afterEof2 afterEof2 "$rec" PCS5
  bound_field responseClose1 responseClose1 "$rec" PCS5
  bound_field responseClose2 responseClose2 "$rec" PCS5
  bound_field responseNextAfterClose responseNextAfterClose "$rec" PCS5
  bound_field closeStream closeStream "$rec" PCS5
  bound_field postCloseRequestBody postCloseRequestBody "$rec" PCS5
  bound_field postCloseResponseBody postCloseResponseBody "$rec" PCS5
  bound_field postClosePump postClosePump "$rec" PCS5
  bound_field sessionClose sessionClose "$rec" PCS5
  bound_field sessionClose2 sessionClose2 "$rec" PCS5
  bound_field openStreamAfterClose openStreamAfterClose "$rec" PCS5
  bound_field armBConnect armBConnect "$rec" PCS5
  bound_field armBOpenSession armBOpenSession "$rec" PCS5
  bound_field armBOpenStream armBOpenStream "$rec" PCS5
  bound_field armBPump1 armBPump1 "$rec" PCS5
  bound_field armBPump2 armBPump2 "$rec" PCS5
  bound_field armBResponseBody armBResponseBody "$rec" PCS5
  bound_field armBRespHex armBRespHex "$rec" PCS5
  bound_field armBRespLen armBRespLen "$rec" PCS5
  bound_field armBCloseStream armBCloseStream "$rec" PCS5
  bound_field armBCloseSession armBCloseSession "$rec" PCS5
  expect_eq "$route" ok "PCS5 route" "$rec"
  expect_eq "$handlerError" none "PCS5 handlerError" "$rec"
  expect_eq "$done" 1 "PCS5 done" "$rec"
  require_decimal "$handlerTid" "PCS5 handlerTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS5 metric0Tid" "$rec"
  expect_eq "$connect" ok "PCS5 connect" "$rec"
  expect_eq "$openSession" ok "PCS5 openSession" "$rec"
  expect_eq "$openStream" ok "PCS5 openStream" "$rec"
  # healthy pump/EOF affirmative control asserted before the error/absence arm
  expect_eq "$armBConnect" ok "PCS5 armBConnect" "$rec"
  expect_eq "$armBOpenSession" ok "PCS5 armBOpenSession" "$rec"
  expect_eq "$armBOpenStream" ok "PCS5 armBOpenStream" "$rec"
  expect_eq "$armBPump1" "ok:some:6f6b35" "PCS5 armBPump1" "$rec"
  expect_eq "$armBPump2" "ok:none" "PCS5 armBPump2" "$rec"
  expect_eq "$armBResponseBody" ok "PCS5 armBResponseBody" "$rec"
  require_decimal "$armBRespLen" "PCS5 armBRespLen" "$rec"
  expect_eq "$armBRespLen" 6 "PCS5 armBRespLen" "$rec"
  expect_eq "$armBRespHex" 726573703562 "PCS5 armBRespHex" "$rec"
  expect_eq "$armBCloseStream" ok "PCS5 armBCloseStream" "$rec"
  expect_eq "$armBCloseSession" ok "PCS5 armBCloseSession" "$rec"
  # error source arm
  expect_eq "$pump1" "error:io" "PCS5 pump1" "$rec"
  expect_eq "$pump1Msg" "source-raise" "PCS5 pump1Msg" "$rec"
  expect_eq "$pullCountAfterError" 1 "PCS5 pullCountAfterError" "$rec"
  expect_eq "$closeAfterPump" 1 "PCS5 closeAfterPump" "$rec"
  expect_eq "$finish1" ok "PCS5 finish1" "$rec"
  expect_eq "$finish2" ok "PCS5 finish2" "$rec"
  require_decimal "$closeAfterFinish" "PCS5 closeAfterFinish" "$rec"
  [ "$closeAfterFinish" -eq $(($closeAfterPump + 1)) ] ||
    then_failed "PCS5 closeAfterFinish is [$closeAfterFinish], expected closeAfterPump+1 per finish source close (record: [$rec])"
  expect_eq "$pumpAfterFinish" "ok:none" "PCS5 pumpAfterFinish" "$rec"
  expect_eq "$pullAfterFinish" 1 "PCS5 pullAfterFinish" "$rec"
  expect_eq "$responseBody" ok "PCS5 responseBody" "$rec"
  require_decimal "$responseLen" "PCS5 responseLen" "$rec"
  expect_eq "$responseLen" 5 "PCS5 responseLen" "$rec"
  expect_eq "$responseHex" 7265737035 "PCS5 responseHex" "$rec"
  expect_eq "$afterEof" "ok:none" "PCS5 afterEof" "$rec"
  expect_eq "$afterEof2" "ok:none" "PCS5 afterEof2" "$rec"
  expect_eq "$responseClose1" ok "PCS5 responseClose1" "$rec"
  expect_eq "$responseClose2" ok "PCS5 responseClose2" "$rec"
  expect_eq "$responseNextAfterClose" "error:closed" "PCS5 responseNextAfterClose" "$rec"
  expect_eq "$closeStream" ok "PCS5 closeStream" "$rec"
  expect_eq "$postCloseRequestBody" "error:closed" "PCS5 postCloseRequestBody" "$rec"
  expect_eq "$postCloseResponseBody" "error:closed" "PCS5 postCloseResponseBody" "$rec"
  expect_eq "$postClosePump" "error:closed" "PCS5 postClosePump" "$rec"
  expect_eq "$sessionClose" ok "PCS5 sessionClose" "$rec"
  expect_eq "$sessionClose2" ok "PCS5 sessionClose2" "$rec"
  expect_eq "$openStreamAfterClose" "error:closed" "PCS5 openStreamAfterClose" "$rec"
  wait_file "$donef" "PCS5 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs5"
  local peer bodyp pkey c1Hex c1Len c1Eof c1Resp c2Hex c2Len c2Eof c2Resp
  peer="$(peer_record "$recf" "PCS5|peer|" "PCS5 peer")"
  check_peer_shape "$peer" "PCS5|peer|" "PCS5 peer" key conn1ReqHex conn1ReqLen conn1Eof conn1RespHex \
    conn2ReqHex conn2ReqLen conn2Eof conn2RespHex
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS5 peer"
  bound_field c1Hex conn1ReqHex "$bodyp" "PCS5 peer"
  bound_field c1Len conn1ReqLen "$bodyp" "PCS5 peer"
  bound_field c1Eof conn1Eof "$bodyp" "PCS5 peer"
  bound_field c1Resp conn1RespHex "$bodyp" "PCS5 peer"
  bound_field c2Hex conn2ReqHex "$bodyp" "PCS5 peer"
  bound_field c2Len conn2ReqLen "$bodyp" "PCS5 peer"
  bound_field c2Eof conn2Eof "$bodyp" "PCS5 peer"
  bound_field c2Resp conn2RespHex "$bodyp" "PCS5 peer"
  expect_eq "$pkey" "$port" "PCS5 peer key" "$peer"
  require_decimal "$c1Len" "PCS5 conn1ReqLen" "$peer"
  require_decimal "$c2Len" "PCS5 conn2ReqLen" "$peer"
  expect_eq "$c1Len" 0 "PCS5 conn1ReqLen" "$peer"
  expect_eq "$c1Hex" "-" "PCS5 conn1ReqHex" "$peer"
  expect_eq "$c1Eof" 1 "PCS5 conn1Eof" "$peer"
  hex_valid "$c1Resp" 5 || then_failed "PCS5 peer conn1RespHex invalid"
  hex_valid "$c2Hex" "$c2Len" || then_failed "PCS5 peer conn2ReqHex invalid"
  hex_valid "$c2Resp" 6 || then_failed "PCS5 peer conn2RespHex invalid"
  expect_eq "$c2Hex" 6f6b35 "PCS5 peer conn2ReqHex" "$peer"
  expect_eq "$c2Len" 3 "PCS5 conn2ReqLen" "$peer"
  expect_eq "$c2Eof" 1 "PCS5 conn2Eof" "$peer"
  expect_eq "$responseHex" "$c1Resp" "PCS5 responseHex vs peer" "$rec"
  expect_eq "$armBRespHex" "$c2Resp" "PCS5 armBRespHex vs peer" "$rec"
  printf 'PCS5|ok|sourceError=%s|finish=%s|respHex=%s|healthyRequestHex=%s\n' \
    "$pump1" "$finish1" "$responseHex" "$c2Hex"
}

# --- PCS6 ----------------------------------------------------------------------------------------

check_pcs6() {
  local portf="$tmp/pcs6.port" recf="$tmp/pcs6.rec" donef="$tmp/pcs6.done" groupf="$tmp/pcs6.group"
  local port rec
  start_peer pcs6 "$tmp/pcs6_peer.py" "$portf" "$recf" "$donef" "resp6"
  wait_file "$portf" "PCS6 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS6 "$port" "$groupf"
  rec="$(subject_record PCS6)"
  check_subject_shape "$rec" PCS6 "PCS6" route handlerError done handlerTid metric0Tid metric1Tid \
    liftValue liftCaught startOn childTid awaitContTid awaitValue awaitOwnerTidAfter awaitEntry \
    streamConnect streamOpenSession streamOpenStream streamPump1 streamPump2 streamRespHex streamRespLen \
    streamClose sessionClose cancelEntered cancelSettlement afterCancelTid closedLift
  local route handlerError done handlerTid metric0Tid metric1Tid liftValue liftCaught startOn childTid
  local awaitContTid awaitValue awaitOwnerTidAfter awaitEntry streamConnect streamOpenSession
  local streamOpenStream streamPump1 streamPump2 streamRespHex streamRespLen streamClose sessionClose
  local cancelEntered cancelSettlement afterCancelTid closedLift
  bound_field route route "$rec" PCS6
  bound_field handlerError handlerError "$rec" PCS6
  bound_field done done "$rec" PCS6
  bound_field handlerTid handlerTid "$rec" PCS6
  bound_field metric0Tid metric0Tid "$rec" PCS6
  bound_field metric1Tid metric1Tid "$rec" PCS6
  bound_field liftValue liftValue "$rec" PCS6
  bound_field liftCaught liftCaught "$rec" PCS6
  bound_field startOn startOn "$rec" PCS6
  bound_field childTid childTid "$rec" PCS6
  bound_field awaitContTid awaitContTid "$rec" PCS6
  bound_field awaitValue awaitValue "$rec" PCS6
  bound_field awaitOwnerTidAfter awaitOwnerTidAfter "$rec" PCS6
  bound_field awaitEntry awaitEntry "$rec" PCS6
  bound_field streamConnect streamConnect "$rec" PCS6
  bound_field streamOpenSession streamOpenSession "$rec" PCS6
  bound_field streamOpenStream streamOpenStream "$rec" PCS6
  bound_field streamPump1 streamPump1 "$rec" PCS6
  bound_field streamPump2 streamPump2 "$rec" PCS6
  bound_field streamRespHex streamRespHex "$rec" PCS6
  bound_field streamRespLen streamRespLen "$rec" PCS6
  bound_field streamClose streamClose "$rec" PCS6
  bound_field sessionClose sessionClose "$rec" PCS6
  bound_field cancelEntered cancelEntered "$rec" PCS6
  bound_field cancelSettlement cancelSettlement "$rec" PCS6
  bound_field afterCancelTid afterCancelTid "$rec" PCS6
  bound_field closedLift closedLift "$rec" PCS6
  expect_eq "$route" ok "PCS6 route" "$rec"
  expect_eq "$handlerError" none "PCS6 handlerError" "$rec"
  expect_eq "$done" 1 "PCS6 done" "$rec"
  require_decimal "$handlerTid" "PCS6 handlerTid" "$rec"
  require_decimal "$metric0Tid" "PCS6 metric0Tid" "$rec"
  require_decimal "$metric1Tid" "PCS6 metric1Tid" "$rec"
  require_decimal "$childTid" "PCS6 childTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS6 metric0Tid" "$rec"
  [ "$metric1Tid" != "$metric0Tid" ] ||
    then_failed "PCS6 metric1Tid equals metric0Tid [$metric1Tid] (record: [$rec])"
  expect_eq "$childTid" "$metric1Tid" "PCS6 childTid" "$rec"
  [ "$childTid" != "$handlerTid" ] ||
    then_failed "PCS6 childTid equals handlerTid [$childTid] (record: [$rec])"
  expect_eq "$awaitContTid" "$handlerTid" "PCS6 awaitContTid" "$rec"
  expect_eq "$awaitOwnerTidAfter" "$handlerTid" "PCS6 awaitOwnerTidAfter" "$rec"
  expect_eq "$awaitValue" "value:42" "PCS6 awaitValue" "$rec"
  expect_eq "$liftValue" 7 "PCS6 liftValue" "$rec"
  expect_eq "$liftCaught" "caught:userError:bridge-lift-boom" "PCS6 liftCaught" "$rec"
  expect_eq "$startOn" started "PCS6 startOn" "$rec"
  expect_eq "$awaitEntry" completed "PCS6 awaitEntry" "$rec"
  expect_eq "$streamConnect" ok "PCS6 streamConnect" "$rec"
  expect_eq "$streamOpenSession" ok "PCS6 streamOpenSession" "$rec"
  expect_eq "$streamOpenStream" ok "PCS6 streamOpenStream" "$rec"
  expect_eq "$streamPump1" "ok:some:70637336" "PCS6 streamPump1" "$rec"
  expect_eq "$streamPump2" "ok:none" "PCS6 streamPump2" "$rec"
  require_decimal "$streamRespLen" "PCS6 streamRespLen" "$rec"
  expect_eq "$streamRespLen" 5 "PCS6 streamRespLen" "$rec"
  expect_eq "$streamRespHex" 7265737036 "PCS6 streamRespHex" "$rec"
  expect_eq "$streamClose" ok "PCS6 streamClose" "$rec"
  expect_eq "$sessionClose" ok "PCS6 sessionClose" "$rec"
  expect_eq "$cancelEntered" "value:()" "PCS6 cancelEntered" "$rec"
  expect_eq "$cancelSettlement" "caught:userError:bridge-cancel" "PCS6 cancelSettlement" "$rec"
  expect_eq "$afterCancelTid" "$handlerTid" "PCS6 afterCancelTid" "$rec"
  expect_eq "$closedLift" refused "PCS6 closedLift" "$rec"
  wait_file "$donef" "PCS6 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs6"
  local peer bodyp pkey preqHex preqLen prespHex prespLen peof
  peer="$(peer_record "$recf" "PCS6|peer|" "PCS6 peer")"
  check_peer_shape "$peer" "PCS6|peer|" "PCS6 peer" key requestHex requestLen responseHex responseLen eof
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS6 peer"
  bound_field preqHex requestHex "$bodyp" "PCS6 peer"
  bound_field preqLen requestLen "$bodyp" "PCS6 peer"
  bound_field prespHex responseHex "$bodyp" "PCS6 peer"
  bound_field prespLen responseLen "$bodyp" "PCS6 peer"
  bound_field peof eof "$bodyp" "PCS6 peer"
  expect_eq "$pkey" "$port" "PCS6 peer key" "$peer"
  require_decimal "$preqLen" "PCS6 peer requestLen" "$peer"
  require_decimal "$prespLen" "PCS6 peer responseLen" "$peer"
  hex_valid "$preqHex" "$preqLen" || then_failed "PCS6 peer requestHex invalid"
  hex_valid "$prespHex" "$prespLen" || then_failed "PCS6 peer responseHex invalid"
  expect_eq "$preqHex" 70637336 "PCS6 peer requestHex" "$peer"
  expect_eq "$preqLen" 4 "PCS6 peer requestLen" "$peer"
  expect_eq "$prespHex" 7265737036 "PCS6 peer responseHex" "$peer"
  expect_eq "$prespLen" 5 "PCS6 peer responseLen" "$peer"
  expect_eq "$peof" 1 "PCS6 peer eof" "$peer"
  expect_eq "$streamRespHex" "$prespHex" "PCS6 streamRespHex vs peer" "$rec"
  printf 'PCS6|ok|handlerTid=%s|metric0Tid=%s|metric1Tid=%s|childTid=%s|liftValue=%s|cancelSettlement=%s|closedLift=%s\n' \
    "$handlerTid" "$metric0Tid" "$metric1Tid" "$childTid" "$liftValue" "$cancelSettlement" "$closedLift"
}

# --- PCS7 ----------------------------------------------------------------------------------------

check_pcs7() {
  local portf="$tmp/pcs7.port" recf="$tmp/pcs7.rec" donef="$tmp/pcs7.done" groupf="$tmp/pcs7.group"
  local port rec
  start_peer pcs7 "$tmp/pcs7_peer.py" "$portf" "$recf" "$donef" "resp7"
  wait_file "$portf" "PCS7 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS7 "$port" "$groupf"
  rec="$(subject_record PCS7)"
  check_subject_shape "$rec" PCS7 "PCS7" route handlerError done handlerTid metric0Tid metric1Tid \
    connect openSession openStream requestBody startOn childTid foreignKind foreignMsg pump1 \
    pullAfterPump1 pumpEntered pullBeforeBusy busyNext pump2 pullAfterPump2 finish responseBody \
    responseHex responseLen closeStream postCloseNext cancelOpenStream cancelRequestBody cancel1 cancel2 \
    cancelNext cancelClose sessionClose
  local route handlerError done handlerTid metric0Tid metric1Tid connect openSession openStream
  local requestBody startOn childTid foreignKind foreignMsg pump1 pullAfterPump1 pumpEntered pullBeforeBusy
  local busyNext pump2 pullAfterPump2 finish responseBody responseHex responseLen closeStream postCloseNext
  local cancelOpenStream cancelRequestBody cancel1 cancel2 cancelNext cancelClose sessionClose
  bound_field route route "$rec" PCS7
  bound_field handlerError handlerError "$rec" PCS7
  bound_field done done "$rec" PCS7
  bound_field handlerTid handlerTid "$rec" PCS7
  bound_field metric0Tid metric0Tid "$rec" PCS7
  bound_field metric1Tid metric1Tid "$rec" PCS7
  bound_field connect connect "$rec" PCS7
  bound_field openSession openSession "$rec" PCS7
  bound_field openStream openStream "$rec" PCS7
  bound_field requestBody requestBody "$rec" PCS7
  bound_field startOn startOn "$rec" PCS7
  bound_field childTid childTid "$rec" PCS7
  bound_field foreignKind foreignKind "$rec" PCS7
  bound_field foreignMsg foreignMsg "$rec" PCS7
  bound_field pump1 pump1 "$rec" PCS7
  bound_field pullAfterPump1 pullAfterPump1 "$rec" PCS7
  bound_field pumpEntered pumpEntered "$rec" PCS7
  bound_field pullBeforeBusy pullBeforeBusy "$rec" PCS7
  bound_field busyNext busyNext "$rec" PCS7
  bound_field pump2 pump2 "$rec" PCS7
  bound_field pullAfterPump2 pullAfterPump2 "$rec" PCS7
  bound_field finish finish "$rec" PCS7
  bound_field responseBody responseBody "$rec" PCS7
  bound_field responseHex responseHex "$rec" PCS7
  bound_field responseLen responseLen "$rec" PCS7
  bound_field closeStream closeStream "$rec" PCS7
  bound_field postCloseNext postCloseNext "$rec" PCS7
  bound_field cancelOpenStream cancelOpenStream "$rec" PCS7
  bound_field cancelRequestBody cancelRequestBody "$rec" PCS7
  bound_field cancel1 cancel1 "$rec" PCS7
  bound_field cancel2 cancel2 "$rec" PCS7
  bound_field cancelNext cancelNext "$rec" PCS7
  bound_field cancelClose cancelClose "$rec" PCS7
  bound_field sessionClose sessionClose "$rec" PCS7
  expect_eq "$route" ok "PCS7 route" "$rec"
  expect_eq "$handlerError" none "PCS7 handlerError" "$rec"
  expect_eq "$done" 1 "PCS7 done" "$rec"
  require_decimal "$handlerTid" "PCS7 handlerTid" "$rec"
  require_decimal "$metric0Tid" "PCS7 metric0Tid" "$rec"
  require_decimal "$metric1Tid" "PCS7 metric1Tid" "$rec"
  require_decimal "$childTid" "PCS7 childTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS7 metric0Tid" "$rec"
  [ "$metric1Tid" != "$metric0Tid" ] ||
    then_failed "PCS7 metric1Tid equals metric0Tid [$metric1Tid] (record: [$rec])"
  expect_eq "$childTid" "$metric1Tid" "PCS7 childTid" "$rec"
  [ "$childTid" != "$handlerTid" ] ||
    then_failed "PCS7 childTid equals handlerTid [$childTid] (record: [$rec])"
  expect_eq "$connect" ok "PCS7 connect" "$rec"
  expect_eq "$openSession" ok "PCS7 openSession" "$rec"
  expect_eq "$openStream" ok "PCS7 openStream" "$rec"
  expect_eq "$requestBody" ok "PCS7 requestBody" "$rec"
  expect_eq "$startOn" completed "PCS7 startOn" "$rec"
  expect_eq "$foreignKind" "error:io" "PCS7 foreignKind" "$rec"
  expect_eq "$foreignMsg" "$(owner_refusal_for StreamHandle.requestBody.next)" "PCS7 foreignMsg" "$rec"
  expect_eq "$pump1" "ok:some:6131" "PCS7 pump1" "$rec"
  expect_eq "$pullAfterPump1" 1 "PCS7 pullAfterPump1" "$rec"
  expect_eq "$pumpEntered" "value:()" "PCS7 pumpEntered" "$rec"
  expect_eq "$pullBeforeBusy" 2 "PCS7 pullBeforeBusy" "$rec"
  expect_eq "$busyNext" "error:busy" "PCS7 busyNext" "$rec"
  expect_eq "$pump2" "ok:some:6232" "PCS7 pump2" "$rec"
  expect_eq "$pullAfterPump2" 2 "PCS7 pullAfterPump2" "$rec"
  expect_eq "$finish" ok "PCS7 finish" "$rec"
  expect_eq "$responseBody" ok "PCS7 responseBody" "$rec"
  require_decimal "$responseLen" "PCS7 responseLen" "$rec"
  expect_eq "$responseLen" 5 "PCS7 responseLen" "$rec"
  expect_eq "$responseHex" 7265737037 "PCS7 responseHex" "$rec"
  expect_eq "$closeStream" ok "PCS7 closeStream" "$rec"
  expect_eq "$postCloseNext" "error:closed" "PCS7 postCloseNext" "$rec"
  expect_eq "$cancelOpenStream" ok "PCS7 cancelOpenStream" "$rec"
  expect_eq "$cancelRequestBody" ok "PCS7 cancelRequestBody" "$rec"
  expect_eq "$cancel1" ok "PCS7 cancel1" "$rec"
  expect_eq "$cancel2" ok "PCS7 cancel2" "$rec"
  expect_eq "$cancelNext" "error:cancelled" "PCS7 cancelNext" "$rec"
  expect_eq "$cancelClose" "error:cancelled" "PCS7 cancelClose" "$rec"
  expect_eq "$sessionClose" ok "PCS7 sessionClose" "$rec"
  wait_file "$donef" "PCS7 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs7"
  local peer bodyp pkey preqHex preqLen prespHex prespLen peof
  peer="$(peer_record "$recf" "PCS7|peer|" "PCS7 peer")"
  check_peer_shape "$peer" "PCS7|peer|" "PCS7 peer" key requestHex requestLen responseHex responseLen eof
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS7 peer"
  bound_field preqHex requestHex "$bodyp" "PCS7 peer"
  bound_field preqLen requestLen "$bodyp" "PCS7 peer"
  bound_field prespHex responseHex "$bodyp" "PCS7 peer"
  bound_field prespLen responseLen "$bodyp" "PCS7 peer"
  bound_field peof eof "$bodyp" "PCS7 peer"
  expect_eq "$pkey" "$port" "PCS7 peer key" "$peer"
  require_decimal "$preqLen" "PCS7 peer requestLen" "$peer"
  require_decimal "$prespLen" "PCS7 peer responseLen" "$peer"
  hex_valid "$preqHex" "$preqLen" || then_failed "PCS7 peer requestHex invalid"
  hex_valid "$prespHex" "$prespLen" || then_failed "PCS7 peer responseHex invalid"
  expect_eq "$preqHex" 61316232 "PCS7 peer requestHex" "$peer"
  expect_eq "$preqLen" 4 "PCS7 peer requestLen" "$peer"
  expect_eq "$prespHex" 7265737037 "PCS7 peer responseHex" "$peer"
  expect_eq "$prespLen" 5 "PCS7 peer responseLen" "$peer"
  expect_eq "$peof" 1 "PCS7 peer eof" "$peer"
  expect_eq "$responseHex" "$prespHex" "PCS7 responseHex vs peer" "$rec"
  printf 'PCS7|ok|foreign=%s|busy=%s|cancelNext=%s|cancelClose=%s|postCloseNext=%s|requestHex=%s\n' \
    "$foreignKind" "$busyNext" "$cancelNext" "$cancelClose" "$postCloseNext" "$preqHex"
}

# --- PCS8 ----------------------------------------------------------------------------------------

check_pcs8() {
  local portf="$tmp/pcs8.port" recf="$tmp/pcs8.rec" donef="$tmp/pcs8.done" groupf="$tmp/pcs8.group"
  local port rec
  start_peer pcs8 "$tmp/pcs8_peer.py" "$portf" "$recf" "$donef" "resp8"
  wait_file "$portf" "PCS8 peer port"
  port="$(head -n 1 "$portf")"
  start_driver "$groupf" PCS8 "$port" "$groupf"
  rec="$(subject_record PCS8)"
  check_subject_shape "$rec" PCS8 "PCS8" route handlerError done handlerTid metric0Tid connect \
    openSession openStream pump1 pump2 responseBody responseHex responseLen closeStream \
    postCloseRequestBody postCloseResponseBody openStream2 dirtyClose openStreamAfterDirty \
    sessionClose sessionClose2
  local route handlerError done handlerTid metric0Tid connect openSession openStream pump1 pump2
  local responseBody responseHex responseLen closeStream postCloseRequestBody postCloseResponseBody
  local openStream2 dirtyClose openStreamAfterDirty sessionClose sessionClose2
  bound_field route route "$rec" PCS8
  bound_field handlerError handlerError "$rec" PCS8
  bound_field done done "$rec" PCS8
  bound_field handlerTid handlerTid "$rec" PCS8
  bound_field metric0Tid metric0Tid "$rec" PCS8
  bound_field connect connect "$rec" PCS8
  bound_field openSession openSession "$rec" PCS8
  bound_field openStream openStream "$rec" PCS8
  bound_field pump1 pump1 "$rec" PCS8
  bound_field pump2 pump2 "$rec" PCS8
  bound_field responseBody responseBody "$rec" PCS8
  bound_field responseHex responseHex "$rec" PCS8
  bound_field responseLen responseLen "$rec" PCS8
  bound_field closeStream closeStream "$rec" PCS8
  bound_field postCloseRequestBody postCloseRequestBody "$rec" PCS8
  bound_field postCloseResponseBody postCloseResponseBody "$rec" PCS8
  bound_field openStream2 openStream2 "$rec" PCS8
  bound_field dirtyClose dirtyClose "$rec" PCS8
  bound_field openStreamAfterDirty openStreamAfterDirty "$rec" PCS8
  bound_field sessionClose sessionClose "$rec" PCS8
  bound_field sessionClose2 sessionClose2 "$rec" PCS8
  expect_eq "$route" ok "PCS8 route" "$rec"
  expect_eq "$handlerError" none "PCS8 handlerError" "$rec"
  expect_eq "$done" 1 "PCS8 done" "$rec"
  require_decimal "$handlerTid" "PCS8 handlerTid" "$rec"
  expect_eq "$metric0Tid" "$handlerTid" "PCS8 metric0Tid" "$rec"
  expect_eq "$connect" ok "PCS8 connect" "$rec"
  expect_eq "$openSession" ok "PCS8 openSession" "$rec"
  expect_eq "$openStream" ok "PCS8 openStream" "$rec"
  expect_eq "$pump1" "ok:some:70637338" "PCS8 pump1" "$rec"
  expect_eq "$pump2" "ok:none" "PCS8 pump2" "$rec"
  expect_eq "$responseBody" ok "PCS8 responseBody" "$rec"
  require_decimal "$responseLen" "PCS8 responseLen" "$rec"
  expect_eq "$responseLen" 5 "PCS8 responseLen" "$rec"
  expect_eq "$responseHex" 7265737038 "PCS8 responseHex" "$rec"
  expect_eq "$closeStream" ok "PCS8 closeStream" "$rec"
  expect_eq "$postCloseRequestBody" "error:closed" "PCS8 postCloseRequestBody" "$rec"
  expect_eq "$postCloseResponseBody" "error:closed" "PCS8 postCloseResponseBody" "$rec"
  expect_eq "$openStream2" ok "PCS8 openStream2" "$rec"
  expect_eq "$dirtyClose" ok "PCS8 dirtyClose" "$rec"
  expect_eq "$openStreamAfterDirty" "error:closed" "PCS8 openStreamAfterDirty" "$rec"
  expect_eq "$sessionClose" ok "PCS8 sessionClose" "$rec"
  expect_eq "$sessionClose2" ok "PCS8 sessionClose2" "$rec"
  wait_file "$donef" "PCS8 peer done"
  wait_peer_pid "$(last_peer_pid)" "pcs8"
  local peer bodyp pkey preqHex preqLen prespHex prespLen peof
  peer="$(peer_record "$recf" "PCS8|peer|" "PCS8 peer")"
  check_peer_shape "$peer" "PCS8|peer|" "PCS8 peer" key requestHex requestLen responseHex responseLen eof
  bodyp="$(fields_of "$peer")"
  bound_field pkey key "$bodyp" "PCS8 peer"
  bound_field preqHex requestHex "$bodyp" "PCS8 peer"
  bound_field preqLen requestLen "$bodyp" "PCS8 peer"
  bound_field prespHex responseHex "$bodyp" "PCS8 peer"
  bound_field prespLen responseLen "$bodyp" "PCS8 peer"
  bound_field peof eof "$bodyp" "PCS8 peer"
  expect_eq "$pkey" "$port" "PCS8 peer key" "$peer"
  require_decimal "$preqLen" "PCS8 peer requestLen" "$peer"
  require_decimal "$prespLen" "PCS8 peer responseLen" "$peer"
  hex_valid "$preqHex" "$preqLen" || then_failed "PCS8 peer requestHex invalid"
  hex_valid "$prespHex" "$prespLen" || then_failed "PCS8 peer responseHex invalid"
  expect_eq "$preqHex" 70637338 "PCS8 peer requestHex" "$peer"
  expect_eq "$preqLen" 4 "PCS8 peer requestLen" "$peer"
  expect_eq "$prespHex" 7265737038 "PCS8 peer responseHex" "$peer"
  expect_eq "$prespLen" 5 "PCS8 peer responseLen" "$peer"
  expect_eq "$peof" 1 "PCS8 peer eof" "$peer"
  expect_eq "$responseHex" "$prespHex" "PCS8 responseHex vs peer" "$rec"
  printf 'PCS8|ok|closeStream=%s|postCloseRequest=%s|postCloseResponse=%s|openStream2=%s|dirtyClose=%s|openAfterDirty=%s|peerEof=%s\n' \
    "$closeStream" "$postCloseRequestBody" "$postCloseResponseBody" "$openStream2" "$dirtyClose" \
    "$openStreamAfterDirty" "$peof"
}

# --- dispatch ------------------------------------------------------------------------------------

write_peers
build_driver
case "$scenario" in
PCS1) check_pcs1 ;;
PCS2) check_pcs2 ;;
PCS3) check_pcs3 ;;
PCS4) check_pcs4 ;;
PCS5) check_pcs5 ;;
PCS6) check_pcs6 ;;
PCS7) check_pcs7 ;;
PCS8) check_pcs8 ;;
esac

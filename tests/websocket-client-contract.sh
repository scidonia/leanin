#!/usr/bin/env bash
# WebSocket client contract checks: see tests/websocket-client-contract.md.
#
#   nix develop -c bash tests/websocket-client-contract.sh WS1
#   nix develop -c bash tests/websocket-client-contract.sh WS2
#   nix develop -c bash tests/websocket-client-contract.sh WS3
#
# The fixtures are local only. A watchdog bounds a hang; it does not establish timing or causality.
set -u -o pipefail

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/wsClient"
readonly CHECK=".lake/build/bin/wsCheck"
failures=0

setup_error() {
  printf 'websocket-client-contract: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build wsClient"
[ -x "$CHECK" ] || setup_error "missing executable: $CHECK" "run: nix develop -c lake build wsCheck"

tmp="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

echo_port() {
  local file="$1"
  for _ in $(seq 1 100); do
    [ -s "$file" ] && head -n 1 "$file" && return 0
    sleep 0.05
  done
  return 1
}

ws1() {
  local output rc
  output="$(bounded "$CHECK" 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "wsCheck failed: $output"; return 1; }
  case "$output" in
    *'wsCheck|accept-rfc|ok'*'wsCheck|handshake-accept|ok'*)
      note "WS1|ok" ;;
    *) note "wsCheck did not report the required vectors: [$output]"; return 1 ;;
  esac
}

# Start a local fixture. WS2 echoes one fragmented text message; WS3 returns a wrong accept value.
start_fixture() {
  local mode="$1" file="$2"
  python3 -u -c '
import socket, base64, hashlib, sys

mode = sys.argv[1]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
buf = b""
while b"\r\n\r\n" not in buf:
    chunk = c.recv(4096)
    if not chunk:
        break
    buf += chunk
if mode == "bad-accept":
    key = b"not-the-key"
else:
    key = [line.split(b":", 1)[1].strip() for line in buf.split(b"\r\n")
           if line.lower().startswith(b"sec-websocket-key:")][0]
accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
if mode == "bad-accept":
    accept = b"AAAAAAAAAAAAAAAAAAAAAAAAAAA="
c.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
if mode == "bad-accept":
    try:
        c.settimeout(2)
        c.recv(64)
    except Exception:
        pass
    c.close(); s.close(); sys.exit(0)
rest = buf.split(b"\r\n\r\n", 1)[1]
def readn(n):
    global rest
    while len(rest) < n:
        chunk = c.recv(4096)
        if not chunk:
            return None
        rest += chunk
    out, rest = rest[:n], rest[n:]
    return out
b0, b1 = readn(2)
n = b1 & 0x7f
mask = readn(4)
payload = readn(n)
assert payload is not None
payload = bytes(x ^ mask[i % 4] for i, x in enumerate(payload))
assert b0 & 0x0f == 1 and payload == b"hello"
# A text frame followed by a continuation; the client must assemble both.
c.sendall(bytes([0x01, 3]) + b"hel")
c.sendall(bytes([0x80, 2]) + b"lo")
# Read the client close, then finish.
b0, b1 = readn(2)
if b0 is not None:
    n = b1 & 0x7f
    if b1 & 0x80:
        readn(4)
    readn(n)
c.close(); s.close()
' "$mode" >"$file" 2>"$tmp/fixture.err" &
  server_pid=$!
}

ws2() {
  local port output rc
  start_fixture "fragmented" "$tmp/ws2.port"
  port="$(echo_port "$tmp/ws2.port")" || setup_error "the WS fixture did not report its port"
  output="$(bounded "$EXE" "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "exit=$rc output=$output"; cat "$tmp/fixture.err" >&2; return 1; }
  [ "$output" = "wsClient|text=hello" ] || { note "unexpected output: [$output]"; return 1; }
  note "WS2|ok|$output"
}

ws3() {
  local port output rc
  start_fixture "bad-accept" "$tmp/ws3.port"
  port="$(echo_port "$tmp/ws3.port")" || setup_error "the WS fixture did not report its port"
  output="$(bounded "$EXE" "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -ne 0 ] || { note "WS3 expected a bad accept to fail: [$output]"; return 1; }
  case "$output" in
    wsClient\|error=*) note "WS3|ok|$output" ;;
    *) note "WS3 output does not report an error: [$output]"; return 1 ;;
  esac
}

for id in "$@"; do
  case "$id" in
    WS1) ws1 || failures=$((failures + 1)) ;;
    WS2) ws2 || failures=$((failures + 1)) ;;
    WS3) ws3 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected WS1, WS2 or WS3" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected WS1, WS2 or WS3"
fi
exit "$failures"

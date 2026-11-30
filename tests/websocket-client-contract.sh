#!/usr/bin/env bash
# WebSocket client contract checks: see tests/websocket-client-contract.md.
#
#   nix develop -c bash tests/websocket-client-contract.sh WS1 WS2 WS3 W1 W2 W3 W4 W5 W6 W7 W8
#
# All scenarios are runnable: ws:// uses the TCP transport, wss:// the verified TLS stream, and the frame/message
# scenarios a scripted byte transport. A watchdog bounds a hang; it does not establish timing or causality.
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

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/tls-fixture.sh
source "$HERE/tls-fixture.sh"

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

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build wsClient"
[ -x "$CHECK" ] || setup_error "missing executable: $CHECK" "run: nix develop -c lake build wsCheck"

ws1() {
  local output rc name total
  output="$(bounded "$CHECK" 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "wsCheck failed: $output"; return 1; }
  # Every check the scenario names must have printed ok; a missing check is not a pass.
  for name in sha1-abc base64-abc accept-rfc base64-empty decode-text decode-partial \
      reject-masked-server encode-mask encode-16-mask encode-64-mask announced-short announced-125 \
      announced-16 announced-64 head-end handshake-accept; do
    case "$output" in
      *"wsCheck|$name|ok"*) ;;
      *) note "wsCheck did not report $name: [$output]"; return 1 ;;
    esac
  done
  # Exactly those lines and no failure or extra line.
  total="$(printf '%s\n' "$output" | wc -l)"
  [ "$total" -eq 16 ] || { note "wsCheck printed $total lines, expected 16: [$output]"; return 1; }
  if printf '%s\n' "$output" | grep -qv '^wsCheck|[a-z0-9-]*|ok$'; then
    note "wsCheck printed a line that is not an ok check: [$output]"
    return 1
  fi
  note "WS1|ok"
}

# Run one scripted mode and compare its whole output and exit status.
#   scripted <mode> <zero|refuse> <expected output>
scripted() {
  local mode="$1" status="$2" expected="$3" output rc
  output="$(bounded "$EXE" scripted "$mode" 2>&1)"
  rc=$?
  if [ "$status" = "zero" ]; then
    [ "$rc" -eq 0 ] || { note "$mode: expected exit 0, got $rc: [$output]"; return 1; }
  else
    [ "$rc" -ne 0 ] || { note "$mode: expected a refusal, got exit 0: [$output]"; return 1; }
  fi
  [ "$output" = "$expected" ] || { note "$mode: output mismatch: [$output]"; return 1; }
  return 0
}

# Start a local fixture. The mode decides the exchange:
#   fragmented  WS2: validate the key, unmask the client's `hello`, reply with a split text message.
#   bad-accept  WS3: answer with an accept value derived from the wrong key.
#   binary      W1:  echo the client's binary payload as one binary frame.
#   stop        W5:  send `one`, wait for the client's `go` marker, then send `two`.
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
def read_exact(n):
    global rest
    while len(rest) < n:
        chunk = c.recv(4096)
        if not chunk:
            raise EOFError("the client closed")
        rest += chunk
    out, rest = rest[:n], rest[n:]
    return out
def read_frame():
    h = read_exact(2)
    op = h[0] & 0x0f
    n = h[1] & 0x7f
    if n == 126:
        n = int.from_bytes(read_exact(2), "big")
    elif n == 127:
        n = int.from_bytes(read_exact(8), "big")
    masked = bool(h[1] & 0x80)
    mask = read_exact(4) if masked else b""
    payload = read_exact(n)
    if masked:
        payload = bytes(x ^ mask[i % 4] for i, x in enumerate(payload))
    return op, payload
def send_frame(op, payload):
    n = len(payload)
    head = bytes([0x80 | op])
    if n < 126:
        head += bytes([n])
    elif n < 65536:
        head += bytes([126]) + n.to_bytes(2, "big")
    else:
        head += bytes([127]) + n.to_bytes(8, "big")
    c.sendall(head + payload)
def answer_close():
    op, payload = read_frame()
    assert op == 8, op
    send_frame(8, payload)

if mode == "fragmented":
    op, payload = read_frame()
    assert op == 1 and payload == b"hello", (op, payload)
    # A text frame followed by a continuation; the client must assemble both.
    c.sendall(bytes([0x01, 3]) + b"hel")
    c.sendall(bytes([0x80, 2]) + b"lo")
    answer_close()
elif mode == "binary":
    op, payload = read_frame()
    assert op == 2, op
    assert payload == bytes(range(256)) + b"leanin", len(payload)
    send_frame(2, payload)
    answer_close()
elif mode == "stop":
    send_frame(1, b"one")
    op, payload = read_frame()
    assert op == 1 and payload == b"go", (op, payload)
    send_frame(1, b"two")
    answer_close()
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

w1() {
  local port output rc
  start_fixture "binary" "$tmp/w1.port"
  port="$(echo_port "$tmp/w1.port")" || setup_error "the W1 fixture did not report its port"
  output="$(bounded "$EXE" "$port" ignored binary 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "exit=$rc output=$output"; cat "$tmp/fixture.err" >&2; return 1; }
  [ "$output" = "wsClient|binary=exact" ] || { note "unexpected output: [$output]"; cat "$tmp/fixture.err" >&2; return 1; }
  note "W1|ok|$output"
}

w5() {
  local port output rc expected
  start_fixture "stop" "$tmp/w5.port"
  port="$(echo_port "$tmp/w5.port")" || setup_error "the W5 fixture did not report its port"
  output="$(bounded "$EXE" "$port" ignored stop 2>&1)"
  rc=$?
  server_pid=""
  expected=$'wsClient|first=one\nwsClient|busy=busy\nwsClient|stop=stopped\nwsClient|next=two'
  [ "$rc" -eq 0 ] || { note "exit=$rc output=$output"; cat "$tmp/fixture.err" >&2; return 1; }
  [ "$output" = "$expected" ] || { note "unexpected output: [$output]"; return 1; }
  note "W5|ok|$output"
}

ensure_certs() {
  if [ ! -f "$tmp/certs/ca.crt" ]; then
    tls_generate_certs "$tmp/certs"
    [ -f "$tmp/certs/ca.crt" ] || setup_error "the TLS fixture needs openssl" "run: nix develop -c bash tests/websocket-client-contract.sh W2 W8"
  fi
}

# A TLS WebSocket fixture. `binary` answers the upgrade, checks the client's 262-byte binary payload and echoes it
# as one binary frame; `cut` answers the upgrade and then closes the raw socket without a TLS close_notify.
start_wss_fixture() {
  local mode="$1" file="$2"
  python3 -u -c '
import socket, ssl, base64, hashlib, sys, time

mode, cert, key = sys.argv[1], sys.argv[2], sys.argv[3]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
try:
    ss = ctx.wrap_socket(c, server_side=True)
except Exception:
    try:
        c.close()
    except Exception:
        pass
    s.close()
    sys.exit(0)
buf = b""
while b"\r\n\r\n" not in buf:
    d = ss.recv(4096)
    if not d:
        c.close(); s.close(); sys.exit(0)
    buf += d
key_line = [l.split(b":", 1)[1].strip() for l in buf.split(b"\r\n")
            if l.lower().startswith(b"sec-websocket-key:")][0]
accept = base64.b64encode(hashlib.sha1(key_line + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
ss.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
if mode == "cut":
    time.sleep(0.2)
    c.close()             # a FIN with no close_notify: the stream is truncated
    s.close()
    sys.exit(0)
rest = buf.split(b"\r\n\r\n", 1)[1]
def rx(n):
    global rest
    while len(rest) < n:
        d = ss.recv(4096)
        if not d:
            raise EOFError
        rest += d
    out, rest = rest[:n], rest[n:]
    return out
def read_frame():
    h = rx(2)
    op = h[0] & 0x0f
    n = h[1] & 0x7f
    if n == 126:
        n = int.from_bytes(rx(2), "big")
    elif n == 127:
        n = int.from_bytes(rx(8), "big")
    mask = rx(4)
    payload = rx(n)
    return op, bytes(x ^ mask[i % 4] for i, x in enumerate(payload))
op, payload = read_frame()
assert op == 2 and payload == bytes(range(256)) + b"leanin", (op, len(payload))
ss.sendall(bytes([0x82, 126]) + len(payload).to_bytes(2, "big") + payload)
op, payload = read_frame()
assert op == 8, op
ss.sendall(bytes([0x88, len(payload)]) + payload)
try:
    ss.unwrap()
except Exception:
    pass
try:
    c.close()
except Exception:
    pass
s.close()
' "$mode" "$tmp/certs/server.crt" "$tmp/certs/server.key" >"$file" 2>"$tmp/wss.err" &
  server_pid=$!
}

w2() {
  local port output rc
  ensure_certs
  start_wss_fixture binary "$tmp/w2.port"
  port="$(echo_port "$tmp/w2.port")" || setup_error "the wss fixture did not report its port"
  output="$(bounded "$EXE" wss "$port" "$tmp/certs/ca.crt" binary 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "exit=$rc output=$output"; cat "$tmp/wss.err" >&2; return 1; }
  [ "$output" = "wsClient|binary=exact" ] || { note "unexpected output: [$output]"; return 1; }
  note "W2|ok|$output"
}

w8() {
  local port output rc ca other outa outb outc outd
  ensure_certs
  ca="$tmp/certs/ca.crt"
  other="$tmp/certs/other.crt"
  # a. an untrusted chain
  start_wss_fixture binary "$tmp/w8a.port"
  port="$(echo_port "$tmp/w8a.port")" || setup_error "the wss fixture did not report its port"
  output="$(bounded "$EXE" wss-start "$port" "$other" 127.0.0.1 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -ne 0 ] || { note "W8a expected a chain refusal: [$output]"; return 1; }
  outa="$output"
  case "$output" in
    *'wsClient|tls=connect|'*'certificate chain did not verify'*) ;;
    *) note "W8a output is not a typed chain refusal: [$output]"; return 1 ;;
  esac
  # b. a certificate that does not name the host
  start_wss_fixture binary "$tmp/w8b.port"
  port="$(echo_port "$tmp/w8b.port")" || setup_error "the wss fixture did not report its port"
  output="$(bounded "$EXE" wss-start "$port" "$ca" 127.0.0.2 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -ne 0 ] || { note "W8b expected a name refusal: [$output]"; return 1; }
  outb="$output"
  case "$output" in
    *'wsClient|tls=connect|'*'does not match 127.0.0.2'*) ;;
    *) note "W8b output is not a typed name refusal: [$output]"; return 1 ;;
  esac
  # c. a stalled handshake
  tls_start_peer stall "$tmp/w8c.port" "$tmp/w8c.res"
  server_pid=$peer_pid
  port="$(echo_port "$tmp/w8c.port")" || setup_error "the stall fixture did not report its port"
  output="$(bounded "$EXE" wss-start "$port" "$ca" 127.0.0.1 2000 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -ne 0 ] || { note "W8c expected a handshake timeout: [$output]"; return 1; }
  outc="$output"
  case "$output" in
    *'wsClient|tls=timeout|'*) ;;
    *) note "W8c output is not a typed timeout: [$output]"; return 1 ;;
  esac
  # d. a stream cut without close_notify
  start_wss_fixture cut "$tmp/w8d.port"
  port="$(echo_port "$tmp/w8d.port")" || setup_error "the wss fixture did not report its port"
  output="$(bounded "$EXE" wss-cut "$port" "$ca" 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -ne 0 ] || { note "W8d expected a truncated stream: [$output]"; return 1; }
  [ "$output" = 'wsClient|error=transport.io:the TLS stream ended without a close_notify (truncated)' ] || {
    note "W8d output is not the typed truncation: [$output]"; return 1; }
  outd="$output"
  note "W8|ok|$outa|$outb|$outc|$outd"
}

w3() {
  scripted fragment zero $'wsClient|binary=667261676d656e74\nwsClient|sentClose=1000:\nwsClient|closed=true' || return 1
  scripted limit refuse $'wsClient|closed=true\nwsClient|error=messageLimit:64' || return 1
  scripted control-limit refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:a control frame announces more than 125 bytes' || return 1
  note "W3|ok"
}

w4() {
  scripted close-ack zero \
    $'wsClient|close=peerClosed\nwsClient|sentClose=1000:bye\nwsClient|closed=true' || return 1
  scripted close-silent zero \
    $'wsClient|close=bounded\nwsClient|sentClose=1000:bye\nwsClient|closed=true' || return 1
  scripted bad-close-code refuse \
    $'wsClient|closed=false\nwsClient|error=protocol:close code 1005 is not a wire code' || return 1
  scripted close-write-fails refuse \
    $'wsClient|closed=true\nwsClient|error=transport.io:scripted write failure' || return 1
  scripted close-read-fails refuse \
    $'wsClient|sentClose=1000:bye\nwsClient|closed=true\nwsClient|error=transport.io:scripted read failure' \
    || return 1
  note "W4|ok"
}

w6() {
  scripted text-binary zero \
    $'wsClient|text=text-ok\nwsClient|binary=746578742d6f6b\nwsClient|binary=ff00fe\nwsClient|ping=p\nwsClient|pong=q\nwsClient|close=peerClosed\nwsClient|sentClose=1000:\nwsClient|pongSent=p\nwsClient|closed=true' \
    || return 1
  note "W6|ok"
}

w7() {
  scripted upgrade-status refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket upgrade returned HTTP 200' || return 1
  scripted upgrade-no-accept refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the response has no Sec-WebSocket-Accept' || return 1
  scripted upgrade-head-too-large refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the upgrade head is too large' || return 1
  scripted upgrade-head-invalid refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the upgrade head is not valid UTF-8' || return 1
  scripted bad-target refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket target must be an origin-form path' || return 1
  scripted bad-target-control refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket target contains a control or non-ASCII character' \
    || return 1
  scripted bad-target-syntax refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket target is not a valid origin-form request target' \
    || return 1
  scripted bad-authority refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket authority is not a valid host authority' \
    || return 1
  scripted bad-authority-literal refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket authority is not a valid host authority' \
    || return 1
  scripted bad-authority-ipv4-position refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket authority is not a valid host authority' \
    || return 1
  scripted bad-authority-octet refuse \
    $'wsClient|closed=true\nwsClient|error=protocol:the websocket authority is not a valid host authority' \
    || return 1
  scripted authority-ipv6 zero \
    $'wsClient|binary=6f6b\nwsClient|sentClose=1000:\nwsClient|closed=true' || return 1
  scripted authority-ipv4-mapped zero \
    $'wsClient|binary=6f6b\nwsClient|sentClose=1000:\nwsClient|closed=true' || return 1
  note "W7|ok"
}

for id in "$@"; do
  case "$id" in
    WS1) ws1 || failures=$((failures + 1)) ;;
    WS2) ws2 || failures=$((failures + 1)) ;;
    WS3) ws3 || failures=$((failures + 1)) ;;
    W1) w1 || failures=$((failures + 1)) ;;
    W2) w2 || failures=$((failures + 1)) ;;
    W3) w3 || failures=$((failures + 1)) ;;
    W4) w4 || failures=$((failures + 1)) ;;
    W5) w5 || failures=$((failures + 1)) ;;
    W6) w6 || failures=$((failures + 1)) ;;
    W7) w7 || failures=$((failures + 1)) ;;
    W8) w8 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected WS1-WS3 or W1-W8" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected WS1-WS3 or W1-W8"
fi
exit "$failures"

#!/usr/bin/env bash
# TCP client contract checks: see tests/tcp-client-contract.md.
#
#   nix develop -c bash tests/tcp-client-contract.sh TC1
#   nix develop -c bash tests/tcp-client-contract.sh TC2
#
# The fixture is local only. A watchdog bounds a hang; it does not establish timing or causality.
set -u -o pipefail

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/tcpClient"
failures=0

setup_error() {
  printf 'tcp-client-contract: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build tcpClient"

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

tc1() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/tc1.port" 2>"$tmp/tc1.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc1.port")" || setup_error "the TCP fixture did not report its port"
  output="$(bounded "$EXE" "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|sent=5|received=hello" ] || {
    note "unexpected output: [$output]"
    return 1
  }
  note "TC1|ok|$output"
}

tc2() {
  local port output rc
  port="$(python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
p = s.getsockname()[1]
s.close()
print(p)
')" || setup_error "could not obtain an unused port"
  output="$(bounded "$EXE" "$port" hello 2>&1)"
  rc=$?
  [ "$rc" -ne 0 ] || { note "TC2 expected a refused connect, got exit 0: $output"; return 1; }
  case "$output" in
    tcpClient\|error=*) note "TC2|ok|$output" ;;
    *) note "TC2 output does not report an error: [$output]"; return 1 ;;
  esac
}

tc3() {
  local port output rc
  python3 -u -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
time.sleep(1)
c.close(); s.close()
' >"$tmp/tc3.port" 2>"$tmp/tc3.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc3.port")" || setup_error "the TCP fixture did not report its port"
  output="$(bounded "$EXE" "$port" hello 100 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -ne 0 ] || { note "TC3 expected a deadline, got exit 0: $output"; return 1; }
  case "$output" in
    *"receive deadline expired"*) note "TC3|ok|$output" ;;
    *) note "TC3 did not report the deadline: [$output]"; return 1 ;;
  esac
}

for id in "$@"; do
  case "$id" in
    TC1) tc1 || failures=$((failures + 1)) ;;
    TC2) tc2 || failures=$((failures + 1)) ;;
    TC3) tc3 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected TC1, TC2 or TC3" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected TC1, TC2 or TC3"
fi
exit "$failures"

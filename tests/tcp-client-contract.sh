#!/usr/bin/env bash
# TCP client contract checks: see tests/tcp-client-contract.md.
#
#   nix develop -c bash tests/tcp-client-contract.sh TC1
#   nix develop -c bash tests/tcp-client-contract.sh TC2
#   nix develop -c bash tests/tcp-client-contract.sh TC3
#   nix develop -c bash tests/tcp-client-contract.sh TC4   # T2, IPv6
#   nix develop -c bash tests/tcp-client-contract.sh TC5   # T3, hostname A/AAAA
#   nix develop -c bash tests/tcp-client-contract.sh TC6   # T4, refused + deadline
#   nix develop -c bash tests/tcp-client-contract.sh TC7   # T5, stop path
#   nix develop -c bash tests/tcp-client-contract.sh TC8   # T6, close wakes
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
  # The same detector must find the exchange line while it is present, then the refusal run must not
  # contain it. A success line appended to the error line would otherwise still match the prefix.
  case "tcpClient|sent=5|received=hello" in
    *"tcpClient|sent="*) : ;;
    *) setup_error "TC2 exchange detector does not match the success line" ;;
  esac
  case "$output" in
    *"tcpClient|sent="*|*"tcpClient|received="*)
      note "TC2 printed an exchange line: [$output]"; return 1 ;;
  esac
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

tc4() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket(socket.AF_INET6)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/tc4.port" 2>"$tmp/tc4.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc4.port")" || setup_error "the IPv6 fixture did not report its port"
  output="$(bounded "$EXE" v6 "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC4 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|v6|sent=5|received=hello" ] || {
    note "TC4 unexpected output: [$output]"
    return 1
  }
  note "TC4|ok|$output"
}

tc5() {
  local port output rc
  # A-only: the IPv4 listener answers, and the AAAA attempt is refused.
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
' >"$tmp/tc5a.port" 2>"$tmp/tc5a.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc5a.port")" || setup_error "the IPv4 host fixture did not report its port"
  output="$(bounded "$EXE" host localhost "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC5 A-only exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|host=localhost|sent=5|received=hello" ] || {
    note "TC5 A-only unexpected output: [$output]"
    return 1
  }
  note "TC5|a-only|ok|$output"

  # AAAA-only: only the IPv6 listener answers, and the A attempt is refused.
  python3 -u -c '
import socket
s = socket.socket(socket.AF_INET6)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/tc5b.port" 2>"$tmp/tc5b.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc5b.port")" || setup_error "the IPv6 host fixture did not report its port"
  output="$(bounded "$EXE" host localhost "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC5 AAAA-only exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|host=localhost|sent=5|received=hello" ] || {
    note "TC5 AAAA-only unexpected output: [$output]"
    return 1
  }
  note "TC5|aaaa-only|ok|$output"
}

tc6() {
  local port output rc
  port="$(python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
p = s.getsockname()[1]
s.close()
print(p)
')" || setup_error "could not obtain an unused port"
  output="$(bounded "$EXE" refused "$port" 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "TC6 refused exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|connectError=connect" ] || {
    note "TC6 refused unexpected output: [$output]"
    return 1
  }
  note "TC6|refused|ok|$output"

  python3 -u -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(0)
port = s.getsockname()[1]
print(port, flush=True)
held = []
for _ in range(24):
    c = socket.socket()
    c.setblocking(False)
    try:
        c.connect_ex(("127.0.0.1", port))
    except OSError:
        pass
    held.append(c)
time.sleep(8)
' >"$tmp/tc6.port" 2>"$tmp/tc6.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc6.port")" || setup_error "the stalled-connect fixture did not report its port"
  output="$(bounded "$EXE" deadline 127.0.0.1 "$port" 200 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC6 deadline exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|connectError=deadline" ] || {
    note "TC6 deadline unexpected output: [$output]"
    return 1
  }
  note "TC6|deadline|ok|$output"
}

tc7() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
buf = b""
while b"\n" not in buf:
    buf += c.recv(64)
while b"\n" not in c.recv(64):
    pass
c.sendall(b"after-payload")
c.close()
s.close()
' >"$tmp/tc7.port" 2>"$tmp/tc7.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc7.port")" || setup_error "the stop-path fixture did not report its port"
  output="$(bounded "$EXE" stop "$port" 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC7 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|stop|busy=busy|first=stopped|second=after-payload" ] || {
    note "TC7 unexpected output: [$output]"
    return 1
  }
  note "TC7|ok|$output"
}

tc8() {
  local port output rc
  python3 -u -c '
import select, socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
# The peer never reads and waits for the client FIN rather than for a fixed interval: EPOLLRDHUP is
# reported when the close reaches it, and no application byte is consumed.
ep = select.epoll()
ep.register(c.fileno(), select.EPOLLRDHUP | select.EPOLLHUP | select.EPOLLERR)
ep.poll(-1)
ep.close()
c.close()
s.close()
' >"$tmp/tc8.port" 2>"$tmp/tc8.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc8.port")" || setup_error "the close fixture did not report its port"
  output="$(bounded "$EXE" close "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC8 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|close|readBefore=no|writeBefore=no|readAfter=yes|writeAfter=yes" ] || {
    note "TC8 unexpected output: [$output]"
    return 1
  }
  note "TC8|ok|$output"

  # The recovery branch: a parked read, then a close whose native submission is refused because the loop has
  # been stopped. The close error must surface and the reader must be joined.
  python3 -u -c '
import select, socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
ep = select.epoll()
ep.register(c.fileno(), select.EPOLLRDHUP | select.EPOLLHUP | select.EPOLLERR)
ep.poll(-1)
ep.close()
c.close()
s.close()
' >"$tmp/tc8f.port" 2>"$tmp/tc8f.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc8f.port")" || setup_error "the close-failure fixture did not report its port"
  output="$(bounded "$EXE" closesaturated "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC8 close-failure exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|close-failure|closeError=io|closeRetry=io|closeAttempts=2|readerJoined=yes|abortedRead=yes" ] || {
    note "TC8 close-failure unexpected output: [$output]"
    return 1
  }
  note "TC8|close-failure|ok|$output"

  # Two closes start before either can finish; the second joins the first attempt.
  python3 -u -c '
import select, socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
ep = select.epoll()
ep.register(c.fileno(), select.EPOLLRDHUP | select.EPOLLHUP | select.EPOLLERR)
ep.poll(-1)
ep.close()
c.close()
s.close()
' >"$tmp/tc8s.port" 2>"$tmp/tc8s.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc8s.port")" || setup_error "the concurrent-close fixture did not report its port"
  output="$(bounded "$EXE" closeserial "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC8 close-serial exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|close-serial|closeA=ok|closeB=ok|closeC=ok|joined=2" ] || {
    note "TC8 close-serial unexpected output: [$output]"
    return 1
  }
  note "TC8|close-serial|ok|$output"
}

for id in "$@"; do
  case "$id" in
    TC1) tc1 || failures=$((failures + 1)) ;;
    TC2) tc2 || failures=$((failures + 1)) ;;
    TC3) tc3 || failures=$((failures + 1)) ;;
    TC4) tc4 || failures=$((failures + 1)) ;;
    TC5) tc5 || failures=$((failures + 1)) ;;
    TC6) tc6 || failures=$((failures + 1)) ;;
    TC7) tc7 || failures=$((failures + 1)) ;;
    TC8) tc8 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected TC1-TC8" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected TC1-TC8"
fi
exit "$failures"

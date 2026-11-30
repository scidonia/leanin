#!/usr/bin/env bash
# TCP claim contract checks: see tests/tcp-claim-contract.md.
#
#   nix develop -c bash tests/tcp-claim-contract.sh C1a
#   nix develop -c bash tests/tcp-claim-contract.sh C1b C1c C1d C1e
#
# The fixture is local only. A watchdog bounds a hang; it does not establish timing or causality.
set -u -o pipefail

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/tcpClaim"
failures=0

setup_error() {
  printf 'tcp-claim-contract: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build tcpClaim"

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

# A local peer that accepts two connections. `hold` keeps both open and never reads; `echo` sends `hi` on each
# connection as it arrives and echoes every byte it receives.
start_peer() {
  local mode="$1" file="$2"
  python3 -u -c '
import socket, sys, threading, time
mode = sys.argv[1]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
print(s.getsockname()[1], flush=True)
def serve(c):
    try:
        if mode == "echo":
            c.sendall(b"hi")
            while True:
                d = c.recv(4096)
                if not d:
                    break
                c.sendall(d)
    except Exception:
        pass
for _ in range(2):
    c, _ = s.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
time.sleep(60)
' "$mode" >"$file" 2>"$tmp/peer.err" &
  server_pid=$!
}

# Run one case against a fresh peer and compare the whole reported line.
check() {
  local id="$1" mode="$2" case_name="$3" expected="$4"
  local port output rc
  start_peer "$mode" "$tmp/$id.port"
  port="$(echo_port "$tmp/$id.port")" || setup_error "the claim fixture did not report its port"
  output="$(bounded "$EXE" "$case_name" "$port" 2>&1)"
  rc=$?
  server_pid=""
  if [ "$rc" -ne 0 ]; then note "$id exit=$rc output=$output"; return 1; fi
  if [ "$output" != "$expected" ]; then
    note "$id unexpected line: [$output]"
    note "$id expected:         [$expected]"
    return 1
  fi
  note "$id|ok|$output"
}

c1a() {
  check C1a hold read-busy \
    'tcpClaim|case=read-busy|control=ok|claim=busy'
}

c1b() {
  check C1b hold write-busy \
    'tcpClaim|case=write-busy|control=ok|claim=busy'
}

c1c() {
  check C1c hold second-claim \
    'tcpClaim|case=second-claim|control=ok|first=ok|second=busy'
}

c1d() {
  check C1d hold closed-after-close \
    'tcpClaim|case=closed-after-close|control=ok|close1=ok|close2=ok|claim=closed' || return 1
  check C1d-shutdown hold closed-after-shutdown \
    'tcpClaim|case=closed-after-shutdown|control=ok|shutdown=ok|claim=closed'
}

c1e() {
  check C1e echo refused-after-claim \
    'tcpClaim|case=refused-after-claim|claim=ok|control=ok,ok,ok,ok|target=refused,refused,refused,refused|close=ok,ok'
}

for id in "$@"; do
  case "$id" in
    C1a) c1a || failures=$((failures + 1)) ;;
    C1b) c1b || failures=$((failures + 1)) ;;
    C1c) c1c || failures=$((failures + 1)) ;;
    C1d) c1d || failures=$((failures + 1)) ;;
    C1e) c1e || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected C1a, C1b, C1c, C1d or C1e" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected C1a, C1b, C1c, C1d or C1e"
fi
exit "$failures"

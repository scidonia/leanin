#!/usr/bin/env bash
# The `ws://` and `wss://` binary-echo examples: see examples/ws-echo/README.md.
#
#   nix develop -c bash examples/ws-echo/run.sh          # both carriers and the injected-send-failure case
#   nix develop -c bash examples/ws-echo/run.sh ws
#   nix develop -c bash examples/ws-echo/run.sh wss
#   nix develop -c bash examples/ws-echo/run.sh failSend
#
# Each carrier starts a loopback peer (examples/ws-echo/peer.py), runs the `wsEcho` executable against it, and
# requires both the client's and the peer's own record of the exact 262-byte exchange. `failSend` runs the
# fixture-only mode: the binary write fails before the peer receives a message, the peer answers the close frame,
# and both records must show that the error branch closed the connection. The `wss` certificate and CA are
# generated for IP:127.0.0.1 through tests/tls-fixture.sh. Nothing reaches a non-loopback address.
#
# Exit: 0 every selected case passed; 1 a case's own assertion failed; 2 a setup error (missing executable, no
# dev-shell tool, the peer did not start, or the generated certificate fixture failed).
set -u -o pipefail

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly EXE=".lake/build/bin/wsEcho"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
cd "$REPO" || {
  printf 'ws-echo: SETUP ERROR: cannot enter %s\n' "$REPO" >&2
  exit 2
}

setup_error() {
  printf 'ws-echo: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build wsEcho"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is not on PATH" "run inside the dev shell: nix develop -c bash examples/ws-echo/run.sh"

# shellcheck source=../../tests/tls-fixture.sh
source "$REPO/tests/tls-fixture.sh"

tmp="$(mktemp -d)"
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

wait_port() {
  local file="$1"
  for _ in $(seq 1 200); do
    [ -s "$file" ] && head -n 1 "$file" && return 0
    if [ -n "$peer_pid" ] && ! kill -0 "$peer_pid" 2>/dev/null; then return 1; fi
    sleep 0.05
  done
  return 1
}

start_peer() { # <name> <mode> <result-log> [peer arguments...]
  local name="$1" mode="$2" log="$3"
  shift 3
  python3 -u "$HERE/peer.py" --mode "$mode" --port-file "$tmp/$name.port" "$@" \
    >"$log" 2>"$tmp/$name.err" &
  peer_pid=$!
}

finish_peer() {
  local rc
  wait "$peer_pid"
  rc=$?
  peer_pid=""
  return "$rc"
}

# Compare one carrier's client line and the peer's own record with the exact expected lines.
check_exchange() { # <name> <mode> <client-output> <client-exit> <peer-exit> <peer-log>
  local name="$1" mode="$2" client="$3" client_rc="$4" peer_rc="$5" peer_log="$6"
  local peer expected_client expected_peer failed=0
  peer="$(cat "$peer_log" 2>/dev/null || true)"
  expected_client="wsEcho|$mode|sent=262|echo=exact|close=peerClosed"
  expected_peer="peer|mode=$mode|received=exact|bytes=262|close=ack"
  if [ "$client_rc" -ne 0 ]; then
    note "ws-echo|$mode|assertion-failed|clientExit=$client_rc|client=[$client]"
    failed=1
  elif [ "$client" != "$expected_client" ]; then
    note "ws-echo|$mode|assertion-failed|client=[$client]"
    failed=1
  fi
  if [ "$peer_rc" -ne 0 ]; then
    note "ws-echo|$mode|assertion-failed|peerExit=$peer_rc|peer=[$peer]"
    failed=1
  elif [ "$peer" != "$expected_peer" ]; then
    note "ws-echo|$mode|assertion-failed|peer=[$peer]"
    failed=1
  fi
  if [ "$failed" -ne 0 ]; then
    if [ -s "$tmp/$name.err" ]; then sed 's/^/  /' "$tmp/$name.err" >&2; fi
    return 1
  fi
  note "ws-echo|$mode|ok|client=$client|peer=$peer"
  return 0
}

run_ws() {
  local port client client_rc peer_rc
  start_peer ws ws "$tmp/ws.peer.out"
  port="$(wait_port "$tmp/ws.port")" || setup_error "the ws peer did not report its port" "see $tmp/ws.err"
  client="$(bounded "$EXE" ws "$port" 2>&1)"
  client_rc=$?
  finish_peer
  peer_rc=$?
  check_exchange ws ws "$client" "$client_rc" "$peer_rc" "$tmp/ws.peer.out"
}

run_wss() {
  local port client client_rc peer_rc
  if ! tls_generate_certs "$tmp/certs"; then
    setup_error "the generated CA fixture failed" "run inside the dev shell, which supplies openssl"
  fi
  start_peer wss wss "$tmp/wss.peer.out" \
    --cert "$tmp/certs/server.crt" --key "$tmp/certs/server.key"
  port="$(wait_port "$tmp/wss.port")" || setup_error "the wss peer did not report its port" "see $tmp/wss.err"
  client="$(bounded "$EXE" wss "$port" "$tmp/certs/ca.crt" 2>&1)"
  client_rc=$?
  finish_peer
  peer_rc=$?
  check_exchange wss wss "$client" "$client_rc" "$peer_rc" "$tmp/wss.peer.out"
}

# The injected-send-failure case: the client's binary write fails with a fixed transport cause before the peer
# sees a message, and the peer's own record shows that the close frame arrived and was answered.
check_fail_send() { # <client-output> <client-exit> <peer-exit> <peer-log>
  local client="$1" client_rc="$2" peer_rc="$3" peer_log="$4"
  local peer expected_client expected_peer failed=0
  peer="$(cat "$peer_log" 2>/dev/null || true)"
  expected_client="wsEcho|failSend|error=transport.io:injected send failure|close=peerClosed"
  expected_peer="peer|mode=ws|received=close-first|close=ack"
  # A send failure is this mode's point, so client exit 1 is the expected outcome; anything else is not.
  if [ "$client_rc" -ne 1 ]; then
    note "ws-echo|failSend|assertion-failed|clientExit=$client_rc|client=[$client]"
    failed=1
  elif [ "$client" != "$expected_client" ]; then
    note "ws-echo|failSend|assertion-failed|client=[$client]"
    failed=1
  fi
  if [ "$peer_rc" -ne 0 ]; then
    note "ws-echo|failSend|assertion-failed|peerExit=$peer_rc|peer=[$peer]"
    failed=1
  elif [ "$peer" != "$expected_peer" ]; then
    note "ws-echo|failSend|assertion-failed|peer=[$peer]"
    failed=1
  fi
  if [ "$failed" -ne 0 ]; then
    if [ -s "$tmp/failSend.err" ]; then sed 's/^/  /' "$tmp/failSend.err" >&2; fi
    return 1
  fi
  note "ws-echo|failSend|ok|client=$client|peer=$peer"
  return 0
}

run_fail_send() {
  local port client client_rc peer_rc
  start_peer failSend ws "$tmp/failSend.peer.out" --expect-close-first
  port="$(wait_port "$tmp/failSend.port")" ||
    setup_error "the failSend peer did not report its port" "see $tmp/failSend.err"
  client="$(bounded "$EXE" failSend "$port" 2>&1)"
  client_rc=$?
  finish_peer
  peer_rc=$?
  check_fail_send "$client" "$client_rc" "$peer_rc" "$tmp/failSend.peer.out"
}

failures=0
case "${1:-all}" in
  ws) run_ws || failures=$((failures + 1)) ;;
  wss) run_wss || failures=$((failures + 1)) ;;
  failSend) run_fail_send || failures=$((failures + 1)) ;;
  all)
    run_ws || failures=$((failures + 1))
    run_wss || failures=$((failures + 1))
    run_fail_send || failures=$((failures + 1))
    ;;
  *)
    setup_error "unknown case: ${1}" "expected ws, wss, failSend or all"
    ;;
esac

if [ "$failures" -eq 0 ]; then
  note "ws-echo|result|ok"
  exit 0
fi
note "ws-echo|result|failed|cases=$failures"
exit 1

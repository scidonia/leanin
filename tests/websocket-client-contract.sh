#!/usr/bin/env bash
# WebSocket client contract checks: see tests/websocket-client-contract.md.
#
#   nix develop -c bash tests/websocket-client-contract.sh WS1
#   nix develop -c bash tests/websocket-client-contract.sh W3 W4 W6 W7
#
# WS2, WS3, W1, W5 need the TCP transport instance (N2); W2 and W8 need N4's TLS stream. With one of those named,
# the fixture reports PREREQUISITE-BLOCKED and exits 2 instead of running a scenario it cannot observe. A watchdog
# bounds a hang; it does not establish timing or causality.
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

blocked() {
  printf 'websocket-client-contract: PREREQUISITE-BLOCKED: %s\n' "$1" >&2
  exit 2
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
      reject-masked-server encode-mask announced-short announced-125 announced-16 announced-64 \
      head-end handshake-accept; do
    case "$output" in
      *"wsCheck|$name|ok"*) ;;
      *) note "wsCheck did not report $name: [$output]"; return 1 ;;
    esac
  done
  # Exactly those lines and no failure or extra line.
  total="$(printf '%s\n' "$output" | wc -l)"
  [ "$total" -eq 14 ] || { note "wsCheck printed $total lines, expected 14: [$output]"; return 1; }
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
    WS2) blocked "WS2 needs the TCP transport instance (N2) for its ws:// socket" ;;
    WS3) blocked "WS3 needs the TCP transport instance (N2) for its ws:// socket" ;;
    W1) blocked "W1 needs the TCP transport instance (N2) for its ws:// socket" ;;
    W2) blocked "W2 needs N4's TLS Stream for its wss:// socket" ;;
    W3) w3 || failures=$((failures + 1)) ;;
    W4) w4 || failures=$((failures + 1)) ;;
    W5) blocked "W5 needs the TCP transport instance (N2) for its ws:// socket" ;;
    W6) w6 || failures=$((failures + 1)) ;;
    W7) w7 || failures=$((failures + 1)) ;;
    W8) blocked "W8 needs N4's TLS Stream and its typed Tls.Error" ;;
    *) setup_error "unknown scenario: $id" "expected WS1-WS3 or W1-W8" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected WS1-WS3 or W1-W8"
fi
exit "$failures"

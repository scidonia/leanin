#!/usr/bin/env bash
#
# Handler placement contract: see tests/handler-thread-contract.md.
#
#   nix develop -c bash tests/handler-thread-contract.sh HT1
#
# HT1 starts the public `server` executable with two carriers and two requests, then asserts from the server's own
# records that the two handlers ran on distinct carrier threads, neither of them the recorded pump thread. The
# affirmative control runs in the same invocation on the single-carrier path and requires the same record parser
# and equality predicate to observe handlerTid == pumpTid, so the pump comparison cannot be vacuous.
#
# Exit: 0 when both hold; 1 when HT1's handler-placement assertion fails; 2 on a setup error (the build, the
# server's startup or exit status, the client exchange, an absent, repeated or malformed record, or a false
# affirmative control).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-HT1}"
readonly sleep_ms=150
readonly watchdog="${LEANIN_HANDLER_THREAD_WATCHDOG:-120}"

case "$scenario" in
  HT1) ;;
  *)
    printf 'setup error: unknown scenario %s (expected HT1)\n' "$scenario" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'handler-thread-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'handler-thread-contract: HT1 assertion failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# The same equality predicate the control and HT1 both use. A handler thread id and the record's pump token are
# compared as the strings they are: `none` equals no carrier id.
same_thread() { [ "$1" = "$2" ]; }

# connect_retry <port>
#
# Retry a loopback connection until the just-started server accepts it. On success CONNECT_FD holds the open
# descriptor, which must outlive this function; the caller suppresses the retry attempts' own diagnostics.
connect_retry() {
  local port="$1" attempt
  CONNECT_FD=""
  for ((attempt = 0; attempt < 200; attempt++)); do
    if exec {CONNECT_FD}<>/dev/tcp/127.0.0.1/"$port"; then return 0; fi
    CONNECT_FD=""
    sleep 0.05
  done
  return 1
}

handlers=()
pumps=()
log_file=""

# Parse the handler records the server printed into `handlers` and `pumps`. A line that carries a placement but
# does not match the record shape, or a count other than two, is a fixture/observation problem (setup error).
parse_records() {
  local line
  local re='^  ([A-Z]+) ([^ ]+) -> 200, on carrier ([0-9]+), pump (none|[0-9]+)$'
  handlers=()
  pumps=()
  while IFS= read -r line; do
    [[ $line == *"on carrier"* ]] || continue
    if [[ $line =~ $re ]]; then
      handlers+=("${BASH_REMATCH[3]}")
      pumps+=("${BASH_REMATCH[4]}")
    else
      setup_error "a handler record is malformed" "line: $line" "server output: $log_file"
    fi
  done <"$log_file"
  [ "${#handlers[@]}" -eq 2 ] ||
    setup_error "expected exactly two handler records, found ${#handlers[@]}" "server output: $log_file"
}

# serve_two_requests <workers> <port> <log>
#
# Start the public server for exactly two connections, open both loopback connections, send one request on each
# without waiting for the first response, read both responses, and let the server exit. Any transport problem is a
# setup error: HT1's exit 1 is reserved for its placement assertion.
serve_two_requests() {
  local workers="$1" port="$2" log="$3"
  local srv fd1="" fd2="" resp1 resp2 rc
  : >"$log"
  timeout "$watchdog" ./.lake/build/bin/server "$port" workers="$workers" count=2 \
    --handler-sleep-ms="$sleep_ms" >"$log" 2>&1 &
  srv=$!

  if ! connect_retry "$port" 2>/dev/null; then
    kill "$srv" 2>/dev/null || true
    wait "$srv" 2>/dev/null || true
    setup_error "the server never accepted a loopback connection on port $port" "server output: $log"
  fi
  fd1="$CONNECT_FD"
  if ! connect_retry "$port" 2>/dev/null; then
    exec {fd1}>&- || true
    kill "$srv" 2>/dev/null || true
    wait "$srv" 2>/dev/null || true
    setup_error "the second loopback connection to port $port was refused" "server output: $log"
  fi
  fd2="$CONNECT_FD"

  printf 'GET /handler-thread/a HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' >&"$fd1"
  printf 'GET /handler-thread/b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' >&"$fd2"

  resp1="$(timeout 30 cat <&"$fd1")"
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "reading the first response failed or timed out (exit $rc)" "server output: $log"
  resp2="$(timeout 30 cat <&"$fd2")"
  rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "reading the second response failed or timed out (exit $rc)" "server output: $log"

  exec {fd1}>&- || true
  exec {fd2}>&- || true

  wait "$srv"
  rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "the server did not exit within ${watchdog}s" "server output: $log"
  [ "$rc" -eq 0 ] ||
    setup_error "the server exited $rc before the two exchanges completed" "server output: $log"

  case "$resp1" in
    *"200 OK"*) ;;
    *) setup_error "the first request was not answered 200" "response began: $(printf '%s' "$resp1" | head -c 120)" ;;
  esac
  case "$resp2" in
    *"200 OK"*) ;;
    *) setup_error "the second request was not answered 200" "response began: $(printf '%s' "$resp2" | head -c 120)" ;;
  esac
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

lake build server >/dev/null 2>&1 ||
  setup_error "the server executable did not build" "invocation: lake build server"

base_port="${HANDLER_THREAD_PORT:-$((19200 + ($$ % 300)))}"
control_port=$((base_port + 500))

# The affirmative control: on the single-carrier path the recorded pump thread is the thread that runs the
# handler, so the same parser and equality predicate HT1 uses must observe equality. A failure here is a false
# control, not a placement assertion.
serve_two_requests 1 "$control_port" "$tmp/control.log"
log_file="$tmp/control.log"
parse_records
for i in 0 1; do
  same_thread "${handlers[$i]}" "${pumps[$i]}" ||
    setup_error "the affirmative control did not observe handlerTid == pumpTid" \
      "record $((i + 1)): handler ${handlers[$i]}, pump ${pumps[$i]}" \
      "the pump comparison is not a working predicate on the single-carrier path" \
      "server output: $log_file"
done
printf 'handler-thread-contract|control|workers=1|handlers=%s,%s|pumps=%s,%s|equal=true\n' \
  "${handlers[0]}" "${handlers[1]}" "${pumps[0]}" "${pumps[1]}"

serve_two_requests 2 "$base_port" "$tmp/ht1.log"
log_file="$tmp/ht1.log"
parse_records

if same_thread "${handlers[0]}" "${handlers[1]}"; then
  assertion_failed "the two handlers did not run on distinct carrier threads" \
    "handler tids: ${handlers[0]}, ${handlers[1]}" \
    "pump tids: ${pumps[0]}, ${pumps[1]}" \
    "server output: $log_file"
fi
for i in 0 1; do
  if same_thread "${handlers[$i]}" "${pumps[$i]}"; then
    assertion_failed "handler $((i + 1)) ran on the recorded pump thread" \
      "handler tid: ${handlers[$i]}, pump tid: ${pumps[$i]}" \
      "server output: $log_file"
  fi
done

printf 'handler-thread-contract|HT1|ok|handlers=%s,%s|pumps=%s,%s\n' \
  "${handlers[0]}" "${handlers[1]}" "${pumps[0]}" "${pumps[1]}"

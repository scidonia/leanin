#!/usr/bin/env bash
#
# Serving on the caller's own carrier loop with one active carrier: see
# tests/caller-multicarrier-serve-contract.md.
#
#   nix develop -c bash tests/caller-multicarrier-serve-contract.sh CMS1
#   nix develop -c bash tests/caller-multicarrier-serve-contract.sh CMS2
#
# The boundary is this invocation. It builds `tcpClient` for its native link response, compiles and links the
# standalone caller in `tests/caller-multicarrier-serve-contract.lean`, starts the caller, reads the address its
# `announce` callback wrote, and runs the fixture's deterministic loopback client against it. The caller creates
# one carrier loop with `Runtime.withCarrierLoop`, starts one carrier at executor index 1, and keeps worker 0's
# LIFO slot occupied with a caller-thread pump (`lp.driveOnce true; e.tickFor 0; Runtime.Spawn.spawn e .high next`).
# It serves one request through `Runtime.serveShared` on that loop; the handler sends a readiness chunk, waits for
# the client's request through the accepted connection, sends the fixed response, stops the pump, and records the
# thread each observation ran on. After the route returns the caller uses the same loop once, rebinds the
# announced address, runs a bind/close/flush/rebind control on a separate ephemeral address, and stops and joins
# the carrier. The caller prints one record and the client reports the bytes it received. CMS1's handler is a
# direct EAsync/CPS body; CMS2's handler is a compiled `async def` body whose `Conn.sendAll`/`Conn.recv` awaits
# go through `LeanIn.Async.awaitOp` with `Runtime.sharedPush e`. Nothing here reads a registry, an executor queue,
# a listener field, an accept loop or a private serving function, and no clock reading or elapsed time is
# asserted.
#
# Exit status: 0 the scenario's Then holds and its controls held; 1 the scenario's own Then does not hold — a
# serveShared result that failed, a handler that did not enter or did not stay on the loop owner's thread, a
# response the client did not receive exactly, an announced or rebound address that does not parse, a rebind that
# did not land on the announced address, or a client connection the announced listener refused or closed without
# a response; 2 a setup error — a build, compile or link failure, a caller that never announced, a malformed
# client or caller record, a control that does not hold, the pump not stopping, or a bound expiring before the
# record it reads exists. The bounds below only bound an invocation or a wait; an expiry is never an outcome.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
CMS1) readonly prefix=cms1 ;;
CMS2) readonly prefix=cms2 ;;
*)
  printf 'setup error: usage: %s CMS1|CMS2\n' "$0" >&2
  exit 2
  ;;
esac

readonly ready_line="${prefix}-ready"
readonly request_line="${prefix}-request"
readonly response_line="${prefix}-response"

readonly RSP=".lake/build/bin/tcpClient.rsp"
build_watchdog="${LEANIN_CMS1_BUILD_WATCHDOG:-1800}"
caller_bound="${LEANIN_CMS1_CALLER_BOUND:-60}"
announce_bound="${LEANIN_CMS1_ANNOUNCE_BOUND:-30}"
client_bound="${LEANIN_CMS1_CLIENT_BOUND:-30}"
client_window="${LEANIN_CMS1_CLIENT_WINDOW:-5}"
wait_bound="${LEANIN_CMS1_WAIT_BOUND:-20}"

readonly -a START_FIELDS=(loopOwnerTid callerTid)
readonly -a RESULT_FIELDS=(loopOwnerTid callerTid serveOutcome serveKind serveText handlerRan
  bodyEntryTid afterReadySendTid afterRecvTid afterResponseSendTid response bodyFailure postReturn
  announcedAddress rebindControlOutcome rebindOutcome reboundAddress pumpStopped)

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
cleanup() {
  if [ -n "${caller_pid:-}" ]; then
    kill -TERM "$caller_pid" 2>/dev/null || true
    wait "$caller_pid" 2>/dev/null || true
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

# receipt_of <text> — the client's escaped `ready`/`bytes` value for exactly <text>: the raw byte count, then the
# full decoded text with a pipe as `/` and a newline as `\n` (repr's quoting). The values compared here contain
# nothing else repr escapes, so the detector derives the value from the text it expects instead of retyping it.
receipt_of() {
  local text="$1" escaped
  printf '%d:' "$(printf %s "$text" | wc -c | tr -d ' ')"
  escaped="${text//|//}"
  escaped="${escaped//$'\n'/\\n}"
  printf "'%s'" "$escaped"
}

# parse_observable_addr <text> — split a `127.0.0.1:<port>` address the subject reported into two parsed values:
# `addr_host` and `addr_port`. Returns 0 when it parses; otherwise sets `addr_problem` and returns 1. An address
# the caller observes — an announcement, a rebound address — is the route's own output, so the call sites below
# turn a refusal into the scenario's own Then failure and never a setup error.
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

# caller_fixture_error — when the caller printed its own `caller-multicarrier-serve-contract:` failure line before
# exiting, report that line and exit 2. Such a line is the fixture reporting itself — a listener it failed to
# retire, for instance — and must never be read as the route's behaviour, so it is checked before any no-result
# Then.
caller_fixture_error() {
  local line
  line="$(grep 'caller-multicarrier-serve-contract:' "$caller_err" 2>/dev/null | head -n 1)"
  [ -n "$line" ] || return 1
  setup_error "the caller reported a fixture failure: $line" \
    "caller output: $(tr '\n' ' ' <"$caller_out" 2>/dev/null | cut -c1-400)"
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback client needs it"

# --- the deterministic loopback client, under the fixture's temporary directory ————————————————————————————
cat >"$tmp/client.py" <<'PY'
import socket
import sys
import time

prefix = sys.argv[1]
port = int(sys.argv[2])
request = sys.argv[3]
window = float(sys.argv[4])


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


# The bytes value: the raw byte count, then the complete decoded text in repr form with pipes escaped. Nothing
# is split and there is no sentinel, so an empty buffer is `0:''` while a buffer holding only a newline is
# `1:'\n'`; a zero-byte observation can never be satisfied by bytes that arrived.
def shown(buf):
    text = buf.decode("utf-8", "replace").replace("|", "/")
    return "%d:%r" % (len(buf), text)


# Read until one newline has arrived. The state names why reading stopped: a line arrived, the peer closed, the
# peer reset, or the fixture's window expired. A timeout with nothing read is a wait; the shell classifies it.
def read_until_newline(sock, deadline):
    buf = b""
    while b"\n" not in buf:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return buf, "timeout"
        try:
            sock.settimeout(max(0.01, remaining))
            chunk = sock.recv(4096)
        except socket.timeout:
            return buf, "timeout"
        except (ConnectionResetError, ConnectionAbortedError, OSError):
            return buf, "reset"
        if not chunk:
            return buf, "eof"
        buf += chunk
    return buf, "line"


sock = socket.socket()
deadline = time.monotonic() + window
try:
    sock.settimeout(max(0.01, deadline - time.monotonic()))
    sock.connect(("127.0.0.1", port))
except OSError as err:
    sys.stderr.write("client: the serving listener refused the connection: %s\n" % (err,))
    sys.exit(3)

# The request is withheld until the handler's readiness chunk arrives, so a route that never runs its body is
# observed before any request bytes exist.
ready, ready_state = read_until_newline(sock, deadline)
if ready_state != "line":
    emit("%sClient|result=%s|ready=%s|bytes=%s" % (prefix, ready_state, shown(ready), shown(b"")))
    sys.exit(0)

try:
    sock.sendall((request + "\n").encode("utf-8"))
except OSError:
    emit("%sClient|result=reset|ready=%s|bytes=%s" % (prefix, shown(ready), shown(b"")))
    sys.exit(0)

resp, resp_state = read_until_newline(sock, deadline)
result = "reply" if resp_state == "line" else resp_state
emit("%sClient|result=%s|ready=%s|bytes=%s" % (prefix, result, shown(ready), shown(resp)))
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

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response below.
atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
[ -f "$atomic_obj" ] ||
  setup_error "missing interpreter object: $atomic_obj" "run: lake build tcpClient"
[ -f "$netuv_lib" ] ||
  setup_error "missing socket shim archive: $netuv_lib" "run: lake build tcpClient"
bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
  >"$tmp/dynlib.log" 2>&1 ||
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"

bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/caller.c" \
  <"tests/caller-multicarrier-serve-contract.lean" \
  >"$tmp/lean.log" 2>&1 ||
  setup_error "the scenario caller did not compile" "$(tail -n 30 "$tmp/lean.log")"
[ -s "$tmp/caller.c" ] ||
  setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/caller.c"

bounded_build lake env leanc -o "$tmp/callerDriver" "$tmp/caller.c" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
[ -x "$tmp/callerDriver" ] ||
  setup_error "the scenario caller was not produced" "expected $tmp/callerDriver to be executable"
caller_exe="$tmp/callerDriver"

# --- the caller ———————————————————————————————————————————————————————————————————————————————————————————————
announce="$tmp/announce"
caller_out="$tmp/caller.out"
caller_err="$tmp/caller.err"
rm -f "$announce" "$caller_out" "$caller_err"
timeout -k 5 "$caller_bound" "$caller_exe" "$announce" "$scenario" >"$caller_out" 2>"$caller_err" &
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
  grep -q "^${prefix}|result|" "$caller_out" 2>/dev/null && break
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
  caller_fixture_error || true
  # A record the caller wrote is an observation of its serving call, so a returned failure — or a return with no
  # usable announced address — is this scenario's own Then. Only a caller that reported no record at all is a
  # fixture or wait fault.
  if grep -q "^${prefix}|result|" "$caller_out" 2>/dev/null; then
    early_record="$(grep "^${prefix}|result|" "$caller_out" | head -n 1)"
    early_payload="${early_record#${prefix}|result|}"
    record_is "$early_payload" "${RESULT_FIELDS[@]}" ||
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
early_results="$(grep -c "^${prefix}|result|" "$caller_out" 2>/dev/null || true)"
[ "$early_results" -le 1 ] ||
  setup_error "the caller wrote $early_results result records before the fixture client's request, expected 1" \
    "caller output: $(tr '\n' ' ' <"$caller_out" | cut -c1-400)"
if [ "$early_results" -eq 1 ]; then
  early_record="$(grep "^${prefix}|result|" "$caller_out" | head -n 1)"
  early_payload="${early_record#${prefix}|result|}"
  record_is "$early_payload" "${RESULT_FIELDS[@]}" ||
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
timeout "$client_bound" python3 -u "$tmp/client.py" "$prefix" "$server_port" "$request_line" "$client_window" \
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

client_records="$(grep -c "^${prefix}Client|" "$tmp/client.out" 2>/dev/null || true)"
[ "$client_records" -eq 1 ] ||
  setup_error "the fixture client wrote $client_records connection records, expected 1" \
    "client output: $(tr '\n' ' ' <"$tmp/client.out" | cut -c1-400)"
client_line="$(grep "^${prefix}Client|" "$tmp/client.out" | head -n 1)"
client_payload="${client_line#${prefix}Client|}"
record_is "$client_payload" result ready bytes ||
  setup_error "the fixture client record is not result/ready/bytes" "record: [$client_line]"
client_result="$(field result "$client_payload")" ||
  setup_error "the fixture client record has no single result field" "record: [$client_line]"
client_ready="$(field ready "$client_payload")" ||
  setup_error "the fixture client record has no single ready field" "record: [$client_line]"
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
  "${prefix}|start|"* | "${prefix}|result|"*) : ;;
  '') : ;;
  *) setup_error "the caller wrote an unrecognized record" "line: [$line]" ;;
  esac
done <"$caller_out"
starts="$(grep -c "^${prefix}|start|" "$caller_out" 2>/dev/null || true)"
results="$(grep -c "^${prefix}|result|" "$caller_out" 2>/dev/null || true)"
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

start_line="$(grep "^${prefix}|start|" "$caller_out" | head -n 1)"
start_payload="${start_line#${prefix}|start|}"
record_is "$start_payload" "${START_FIELDS[@]}" ||
  setup_error "the caller's start record is not the declared field list" "record: [$start_line]"
start_loop="$(field loopOwnerTid "$start_payload")" ||
  setup_error "the start record has no single loopOwnerTid field" "record: [$start_line]"
start_caller="$(field callerTid "$start_payload")" ||
  setup_error "the start record has no single callerTid field" "record: [$start_line]"

result_line="$(grep "^${prefix}|result|" "$caller_out" | head -n 1)"
payload="${result_line#${prefix}|result|}"
record_is "$payload" "${RESULT_FIELDS[@]}" ||
  setup_error "the caller's result record is not the declared field list" "record: [$result_line]"

loop_owner="$(field loopOwnerTid "$payload")" ||
  setup_error "the result record has no single loopOwnerTid field" "record: [$result_line]"
caller_tid="$(field callerTid "$payload")" ||
  setup_error "the result record has no single callerTid field" "record: [$result_line]"
serve_outcome="$(field serveOutcome "$payload")" ||
  setup_error "the result record has no single serveOutcome field" "record: [$result_line]"
serve_kind="$(field serveKind "$payload")" ||
  setup_error "the result record has no single serveKind field" "record: [$result_line]"
serve_text="$(field serveText "$payload")" ||
  setup_error "the result record has no single serveText field" "record: [$result_line]"
handler_ran="$(field handlerRan "$payload")" ||
  setup_error "the result record has no single handlerRan field" "record: [$result_line]"
body_entry="$(field bodyEntryTid "$payload")" ||
  setup_error "the result record has no single bodyEntryTid field" "record: [$result_line]"
after_ready="$(field afterReadySendTid "$payload")" ||
  setup_error "the result record has no single afterReadySendTid field" "record: [$result_line]"
after_recv="$(field afterRecvTid "$payload")" ||
  setup_error "the result record has no single afterRecvTid field" "record: [$result_line]"
after_response="$(field afterResponseSendTid "$payload")" ||
  setup_error "the result record has no single afterResponseSendTid field" "record: [$result_line]"
response="$(field response "$payload")" ||
  setup_error "the result record has no single response field" "record: [$result_line]"
body_failure="$(field bodyFailure "$payload")" ||
  setup_error "the result record has no single bodyFailure field" "record: [$result_line]"
post_return="$(field postReturn "$payload")" ||
  setup_error "the result record has no single postReturn field" "record: [$result_line]"
announced_address="$(field announcedAddress "$payload")" ||
  setup_error "the result record has no single announcedAddress field" "record: [$result_line]"
rebind_control="$(field rebindControlOutcome "$payload")" ||
  setup_error "the result record has no single rebindControlOutcome field" "record: [$result_line]"
rebind_outcome="$(field rebindOutcome "$payload")" ||
  setup_error "the result record has no single rebindOutcome field" "record: [$result_line]"
rebound_address="$(field reboundAddress "$payload")" ||
  setup_error "the result record has no single reboundAddress field" "record: [$result_line]"
pump_stopped="$(field pumpStopped "$payload")" ||
  setup_error "the result record has no single pumpStopped field" "record: [$result_line]"

for tid in "$loop_owner" "$caller_tid"; do
  case "$tid" in
  '' | *[!0-9]*) setup_error "thread id [$tid] is not a number" "record: [$result_line]" ;;
  esac
done

# --- the affirmative control: the loop's owner before any carrier started ————————————————————————————————————
[ "$start_loop" = "$start_caller" ] ||
  setup_error "the pre-carrier owner control did not hold: loop owner $start_loop, calling thread $start_caller" \
    "the control shows the loop reports the calling thread before any carrier starts; one that does not hold is a setup error" \
    "start record: [$start_line]"
[ "$loop_owner" = "$start_loop" ] && [ "$caller_tid" = "$start_caller" ] ||
  setup_error "the result record's thread fields do not match the pre-carrier control" \
    "start record: [$start_line]" \
    "result record: [$result_line]"

# --- the scenario's Then —————————————————————————————————————————————————————————————————————————————————————
[ "$serve_outcome" = ok ] ||
  then_failed "serveShared returned $serve_kind [$serve_text] instead of a clean result" \
    "record: [$result_line]"
[ "$handler_ran" = 1 ] ||
  then_failed "the handler did not enter; no handler observation reached the caller" \
    "record: [$result_line]"
[ "$body_failure" = none ] ||
  then_failed "the handler failed: $body_failure" \
    "record: [$result_line]"
[ "$response" = "$response_line" ] ||
  then_failed "the handler reported response [$response], not the fixed [$response_line]" \
    "record: [$result_line]"

# The client withholds its request until readiness, so readiness bytes are the handler's own chunk. A complete
# line that is not that chunk means the fixture caller and fixture client disagree, not a route outcome.
expected_ready="$(receipt_of "${ready_line}"$'\n')"
case "$client_result" in
reply)
  [ "$client_ready" = "$expected_ready" ] ||
    setup_error "the client's readiness bytes [$client_ready] are not the fixture's [$expected_ready]" \
      "the client record: [$client_line]"
  expected_reply="$(receipt_of "${response}"$'\n')"
  [ "$client_bytes" = "$expected_reply" ] ||
    then_failed "the caller's client received [$client_bytes], not the handler's response [$expected_reply]" \
      "the bytes the client received must be the response the handler sent" \
      "record: [$result_line]" \
      "client record: [$client_line]"
  ;;
eof | reset)
  count="${client_bytes%%:*}"
  [ "$count" -gt 0 ] &&
    then_failed "the caller's client connection ended ($client_result) after receiving [$client_bytes]; it must receive the response" \
      "record: [$result_line]" \
      "client record: [$client_line]"
  then_failed "the caller's client connection ended ($client_result) with no response; the handler must answer the request" \
    "record: [$result_line]" \
    "client record: [$client_line]"
  ;;
timeout)
  # Nothing read at all is a wait, not an absence; bytes read but no line is a partial observation.
  ready_count="${client_ready%%:*}"
  bytes_count="${client_bytes%%:*}"
  if [ "$ready_count" -eq 0 ] && [ "$bytes_count" -eq 0 ]; then
    setup_error "the caller's client connection neither closed nor was answered within ${client_window}s" \
      "a bound expiry with nothing received is a wait, not an absence" \
      "client record: [$client_line]"
  fi
  then_failed "the caller's client connection timed out after receiving readiness [$client_ready] and [$client_bytes]; a partial reply is still an observation" \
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

# --- the rebind control and the pump's own cleanup ————————————————————————————————————————————————————————————
[ "$rebind_control" = ok ] ||
  setup_error "the bind/close/flush/rebind control did not hold: $rebind_control" \
    "the control shows the detector accepting a correct retire-and-rebind in this invocation; one that does not hold is a setup error" \
    "record: [$result_line]"
[ "$pump_stopped" = 1 ] ||
  setup_error "the caller's pump did not stop before the continuation returned" \
    "the finalizer disables the pump and awaits its stop; a pump left behind is the fixture's own cleanup fault" \
    "record: [$result_line]"

# --- the announced address's close and rebind ————————————————————————————————————————————————————————————————
if ! parse_observable_addr "$announced_address"; then
  then_failed "the address the route announced [$announced_address] $addr_problem" \
    "the recorded address is what the rebind must land on, so a value that does not parse leaves it unobserved" \
    "record: [$result_line]"
fi
announced_host="$addr_host"
announced_port="$addr_port"

[ "$rebind_outcome" = ok ] ||
  then_failed "the address $announced_address could not be bound again after a successful serve: $rebind_outcome" \
    "a successful serve must retire its listener, so the address it announced is free once the loop has applied the close" \
    "record: [$result_line]"

if ! parse_observable_addr "$rebound_address"; then
  then_failed "the rebound listener's sockName [$rebound_address] $addr_problem" \
    "a rebind that succeeds must report the address it bound, and the Then compares that address with the announced one" \
    "record: [$result_line]"
fi
[ "$addr_host" = "$announced_host" ] && [ "$addr_port" = "$announced_port" ] ||
  then_failed "the second bind landed on [$rebound_address], not the announced address [$announced_address]" \
    "the address the successful serve announced must be the address the loop can bind again" \
    "record: [$result_line]"

# --- the handler's placement: entry and the accepted-connection completions —————————————————————————————————
[ "$body_entry" = "$loop_owner" ] ||
  then_failed "the handler entered on thread $body_entry, not the caller loop's owner $loop_owner" \
    "an admitted body must begin on the caller-owned loop's worker-0 lane" \
    "record: [$result_line]"
[ "$after_ready" = "$loop_owner" ] ||
  then_failed "the handler continued on thread [$after_ready] after its readiness send, not the loop owner $loop_owner" \
    "an accepted connection's completion must resume the body on the caller-owned lane" \
    "record: [$result_line]"
[ "$after_recv" = "$loop_owner" ] ||
  then_failed "the handler recorded thread [$after_recv] after its public Conn.recv read, not the loop owner $loop_owner" \
    "an accepted connection's read completion must resume the body on the caller-owned lane" \
    "record: [$result_line]"
[ "$after_response" = "$loop_owner" ] ||
  then_failed "the handler continued on thread [$after_response] after its response send, not the loop owner $loop_owner" \
    "an accepted connection's completion must resume the body on the caller-owned lane" \
    "record: [$result_line]"

[ "$caller_status" -eq 0 ] ||
  setup_error "the caller exited $caller_status after reporting its result" \
    "caller stderr: $(tail -n 5 "$caller_err" | tr '\n' ' ')"

printf '%s|ok|loopOwnerTid=%s|bodyEntryTid=%s|afterReadySendTid=%s|afterRecvTid=%s|afterResponseSendTid=%s|response=%s|reboundAddress=%s\n' \
  "$scenario" "$loop_owner" "$body_entry" "$after_ready" "$after_recv" "$after_response" "$response" "$rebound_address"

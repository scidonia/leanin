#!/usr/bin/env bash
#
# Group serving: a handler's typed error and the acceptance it ends. See tests/group-serve-contract.md.
#
#   nix develop -c bash tests/group-serve-contract.sh GS1
#   nix develop -c bash tests/group-serve-contract.sh GS2
#   nix develop -c bash tests/group-serve-contract.sh GS3
#   nix develop -c bash tests/group-serve-contract.sh GS4
#
# GS1 and GS2 drive the finite shape (`p=1`, `count? = some 1`) through the pinned entry
# `Runtime.serveGroupCarriers` and the shared entry `Runtime.serveGroupCarriersShared`: the handler returns
# `.userError "group-handler-error"`, and the entry must return that exact typed error rather than `.ok`.
# GS3 and GS4 drive the unbounded shape (`p=2`, `count? = none`) through the same two entries: the first
# handler fails and its connection closes, and a second connection opened after that close must not be served,
# while the entry returns the same typed error.
#
# Every scenario first runs its affirmative control — a `p=1`, `count? = some 2` success route on which the
# fixture's reply detector must observe the marker derived from the request — so a value is never read by a
# detector that has not just been shown to see that marker. The control is a same-run setup check: one that
# does not hold is a setup error, never the scenario's Then.
#
# The group route every run uses is the single-acceptor handoff: one native listener with one acceptor
# dispatching accepted sockets to the registered sibling loops, which is what `forceHandoff = true` selects.
# `p = 2` is therefore not a second acceptor; it starts two group bootstraps whose completions must both
# contribute to the group's single result.
#
# The boundary is this invocation. It builds `tcpClient` for its native link response, compiles and links the
# standalone caller in `tests/group-serve-contract.lean`, starts the caller on loopback port `0`, reads the
# address the caller's `announce` wrote, and runs a deterministic loopback peer against it. The caller reports
# the public entry's own `Except IO.Error Unit`; the peer reports what each connection received. Nothing here
# reads a registry, a listener field, an accept loop or an elapsed time, and no connection is made to any
# address but `127.0.0.1`.
#
# Exit status: 0 the scenario's Then holds; 1 the scenario's own Then does not hold; 2 a setup error — a build,
# compile or link failure, a caller that did not announce, a missing or malformed peer record, a control that
# does not hold, or a bound expiring before the record it reads exists. The bounds below only bound an
# invocation or a wait; an expiry is never an outcome, and the base revision's red is the second reply the
# peer actually received or the `.ok` the entry actually returned.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
GS1) readonly api='pinned'; readonly shape='finite' ;;
GS2) readonly api='shared'; readonly shape='finite' ;;
GS3) readonly api='pinned'; readonly shape='unbounded' ;;
GS4) readonly api='shared'; readonly shape='unbounded' ;;
*)
  printf 'setup error: usage: %s GS1|GS2|GS3|GS4\n' "$0" >&2
  exit 2
  ;;
esac

readonly handler_kind='userError'
readonly handler_text='group-handler-error'
readonly fail_request='c1-request-fail'
readonly second_request='c1-request-second'
readonly control_request_first='c1-request-one'
readonly control_request_second='c1-request-two'

readonly RSP=".lake/build/bin/tcpClient.rsp"
build_watchdog="${LEANIN_GS_BUILD_WATCHDOG:-1800}"
caller_bound="${LEANIN_GS_CALLER_BOUND:-60}"
peer_bound="${LEANIN_GS_PEER_BOUND:-60}"
announce_bound="${LEANIN_GS_ANNOUNCE_BOUND:-30}"
serve_settle="${LEANIN_GS_SERVE_SETTLE:-15}"
probe_window="${LEANIN_GS_PROBE_WINDOW:-5}"
second_window="${LEANIN_GS_SECOND_WINDOW:-2}"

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

# marker_of <request> — the reply a successful handler writes for that request. The caller derives its own
# marker with the same rule, so the fixture and the caller cannot disagree about what a reply is.
marker_of() {
  printf 'c1-marker:%s' "$1"
}

# receipt_of <text> — the peer's `bytes` value for a connection that received exactly <text>: the raw byte
# count, then the full decoded text escaped as the peer escapes it (a pipe as `/`, repr's quoting, a newline as
# `\n`). The markers and the newline the caller appends to them contain nothing else repr escapes, so the
# detector derives the value from the text it expects instead of retyping it.
receipt_of() {
  local text="$1" escaped
  printf '%d:' "$(printf %s "$text" | wc -c | tr -d ' ')"
  escaped="${text//|//}"
  escaped="${escaped//$'\n'/\\n}"
  printf "'%s'" "$escaped"
}

# reply_bytes <request> — the peer's `bytes` value for the reply a successful handler writes for <request>: the
# marker derived from the request followed by the newline the caller appends.
reply_bytes() {
  receipt_of "$(marker_of "$1")"$'\n'
}

# probe_fields <n> <peer-out> — set PROBE_REQUEST, PROBE_RESULT, PROBE_COUNT and PROBE_BYTES from the single
# probe record the peer wrote for connection <n>. PROBE_BYTES is the peer's `bytes` value: the buffer's exact
# byte count, then its full decoded text in escaped form, so emptiness is never read from a lossy rendering.
# PROBE_COUNT is that count, parsed from the value so every zero-byte claim is a count and not a rendering. A
# missing, repeated, extra or malformed record, or a count that is not a byte count, is a setup error: the
# scenario's Then is never read from a peer run that did not report its probes.
probe_fields() {
  local n="$1" out="$2" line
  local -a records=()
  mapfile -t records < <(grep "^c1Peer|probe|n=$n|" "$out" 2>/dev/null || true)
  if [ "${#records[@]}" -ne 1 ]; then
    setup_error "$scenario: the peer has no single probe record for connection $n" \
      "expected exactly one c1Peer|probe|n=$n| record, saw ${#records[@]}" \
      "peer output: $(tr '\n' ' ' <"$out" 2>/dev/null | cut -c1-400)"
  fi
  line="${records[0]#c1Peer|probe|}"
  record_is "$line" n request result bytes ||
    setup_error "$scenario: the connection $n probe record is not n/request/result/bytes" "record: [$line]"
  PROBE_REQUEST="$(field request "$line")" ||
    setup_error "$scenario: the connection $n probe record has no single request field" "record: [$line]"
  PROBE_RESULT="$(field result "$line")" ||
    setup_error "$scenario: the connection $n probe record has no single result field" "record: [$line]"
  PROBE_BYTES="$(field bytes "$line")" ||
    setup_error "$scenario: the connection $n probe record has no single bytes field" "record: [$line]"
  case "$PROBE_BYTES" in
  *:*) : ;;
  *)
    setup_error "$scenario: the connection $n probe record's bytes value has no byte count" "record: [$line]"
    ;;
  esac
  PROBE_COUNT="${PROBE_BYTES%%:*}"
  case "$PROBE_COUNT" in
  '' | *[!0-9]*)
    setup_error "$scenario: the connection $n probe record's count is not a byte count" "record: [$line]"
    ;;
  esac
}

# check_peer_records <expected-count> <peer-out> — the peer wrote only probe records, one per connection it
# was asked to make. Anything else is a fixture defect and a setup error.
check_peer_records() {
  local expected="$1" out="$2" line total=0
  while IFS= read -r line; do
    case "$line" in
    'c1Peer|probe|n='*) total=$((total + 1)) ;;
    '') : ;;
    *) setup_error "$scenario: the peer wrote an unrecognized record" "line: [$line]" ;;
    esac
  done <"$out"
  [ "$total" -eq "$expected" ] ||
    setup_error "$scenario: the peer wrote $total probe records, expected $expected" \
      "peer output: $(tr '\n' ' ' <"$out" | cut -c1-400)"
}

# check_caller_records <caller-out> — the caller wrote only its start, serve and done records, exactly one
# start and at most one of the other two. An unrecognized line means the fixture is reading a different caller
# than it built.
check_caller_records() {
  local out="$1" line starts=0 serves=0 dones=0
  while IFS= read -r line; do
    case "$line" in
    'c1|start|'*) starts=$((starts + 1)) ;;
    'c1|serve|'*) serves=$((serves + 1)) ;;
    'c1|done') dones=$((dones + 1)) ;;
    '') : ;;
    *) setup_error "$scenario: the caller wrote an unrecognized record" "line: [$line]" ;;
    esac
  done <"$out"
  [ "$starts" -eq 1 ] ||
    setup_error "$scenario: the caller did not reach its start line" \
      "start records: $starts" \
      "caller output: $(tr '\n' ' ' <"$out" | cut -c1-400)"
  [ "$serves" -le 1 ] && [ "$dones" -le 1 ] ||
    setup_error "$scenario: the caller wrote more than one serve or done record" \
      "serves=$serves dones=$dones"
}

# read_serve_record <shape> <caller-out> — set SERVE_OUTCOME, SERVE_KIND and SERVE_TEXT from the caller's
# single serve record, after waiting a bounded moment for the call to return. Returns nonzero when the call had
# not returned, so each caller decides whether that missing record is its Then or a setup failure.
read_serve_record() {
  local case_shape="$1" out="$2" deadline=$((SECONDS + serve_settle)) line
  while [ "$SECONDS" -lt "$deadline" ]; do
    if grep -q '^c1|serve|' "$out" 2>/dev/null; then break; fi
    sleep 0.05
  done
  line="$(grep '^c1|serve|' "$out" 2>/dev/null | head -n 1)"
  [ -n "$line" ] || return 1
  line="${line#c1|serve|}"
  record_is "$line" api shape disposition outcome kind text ||
    setup_error "$scenario: the serve record is not api/shape/disposition/outcome/kind/text" "record: [$line]"
  SERVE_DISPOSITION="$(field disposition "$line")" ||
    setup_error "$scenario: the serve record has no single disposition field" "record: [$line]"
  SERVE_OUTCOME="$(field outcome "$line")" ||
    setup_error "$scenario: the serve record has no single outcome field" "record: [$line]"
  SERVE_KIND="$(field kind "$line")" ||
    setup_error "$scenario: the serve record has no single kind field" "record: [$line]"
  SERVE_TEXT="$(field text "$line")" ||
    setup_error "$scenario: the serve record has no single text field" "record: [$line]"
  return 0
}

# start_caller <shape> <out> <err> <announce> — start the caller and wait for the address it announced, in
# CALLER_PORT. A caller that returns before announcing, or does not announce within the bound, is a setup
# error: no connection can be driven, so nothing is asserted.
start_caller() {
  local case_shape="$1" out="$2" err="$3" announce="$4" deadline line
  CALLER_PORT=""
  rm -f "$announce" "$out" "$err"
  timeout -k 5 "$caller_bound" "$caller_exe" "$api" "$case_shape" "$announce" >"$out" 2>"$err" &
  caller_pid=$!
  deadline=$((SECONDS + announce_bound))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -s "$announce" ]; then
      line="$(head -n 1 "$announce" 2>/dev/null)"
      case "$line" in
      127.0.0.1:*)
        CALLER_PORT="${line#127.0.0.1:}"
        case "$CALLER_PORT" in
        '' | *[!0-9]*) CALLER_PORT="" ;;
        *) return 0 ;;
        esac
        ;;
      esac
    fi
    grep -q '^c1|serve|' "$out" 2>/dev/null && break
    sleep 0.02
  done
  kill -TERM "$caller_pid" 2>/dev/null || true
  wait "$caller_pid" 2>/dev/null
  caller_pid=""
  setup_error "$scenario: the caller did not announce a loopback address within ${announce_bound}s" \
    "announce file: [$(head -n 1 "$announce" 2>/dev/null)]" \
    "caller output: $(tr '\n' ' ' <"$out" 2>/dev/null | cut -c1-400)" \
    "caller stderr: $(tail -n 5 "$err" 2>/dev/null | tr '\n' ' ')"
}

# run_case <shape> <request1> <expect1> <request2> — one caller and one peer. Sets CALLER_OUT, CALLER_ERR,
# PEER_OUT, CALLER_STATUS and SERVE_FOUND. `expect1` is `reply` for the control, whose first request is
# answered, and `close` for a failing handler. A peer record the Then needs but the peer did not write is a
# setup error, so a Then is never read from a run that did not report.
run_case() {
  local case_shape="$1" req1="$2" expect1="$3" req2="$4" port
  CALLER_OUT="$tmp/caller.$case_shape.out"
  CALLER_ERR="$tmp/caller.$case_shape.err"
  PEER_OUT="$tmp/peer.$case_shape.out"
  local announce="$tmp/announce.$case_shape"
  start_caller "$case_shape" "$CALLER_OUT" "$CALLER_ERR" "$announce" || exit 2
  port="$CALLER_PORT"
  timeout "$peer_bound" python3 -u "$tmp/c1-peer.py" "$port" "$req1" "$expect1" "$req2" \
    "$probe_window" "$second_window" >"$PEER_OUT" 2>"$tmp/peer.$case_shape.err"
  PEER_STATUS=$?
  if [ "$PEER_STATUS" -eq 124 ]; then
    setup_error "$scenario: the peer did not finish within ${peer_bound}s" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
  fi
  [ "$PEER_STATUS" -eq 0 ] ||
    setup_error "$scenario: the peer exited $PEER_STATUS before reporting its probes" \
      "peer stderr: $(tail -n 5 "$tmp/peer.$case_shape.err" | tr '\n' ' ')" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
  check_peer_records "$(if [ -n "$req2" ]; then printf 2; else printf 1; fi)" "$PEER_OUT"
  read_serve_record "$case_shape" "$CALLER_OUT"
  SERVE_FOUND=$?
  kill -TERM "$caller_pid" 2>/dev/null || true
  wait "$caller_pid" 2>/dev/null
  CALLER_STATUS=$?
  caller_pid=""
  check_caller_records "$CALLER_OUT"
}

# require_serve <shape> — the serve record exists and its api and shape fields are this run's, so a value is
# never bound from another shape's record.
require_serve() {
  local wanted="$1" line
  [ "$SERVE_FOUND" -eq 0 ] || return 1
  line="$(grep '^c1|serve|' "$CALLER_OUT" | head -n 1)"
  [ "$(field api "${line#c1|serve|}")" = "$api" ] ||
    setup_error "$scenario: the serve record names another api" "record: [$line]"
  [ "$(field shape "${line#c1|serve|}")" = "$wanted" ] ||
    setup_error "$scenario: the serve record names another shape" "record: [$line]"
  return 0
}

# require_returned <shape> — the call returned its `(Carriers × Except IO.Error Unit)` pair, so an inner
# `Except` exists to assert on. A missing record is the scenario's own Then for these shapes; an outer `IO`
# exception is a failed Then of its own, with its own text: it is never the handler's error.
require_returned() {
  local wanted="$1" line
  if ! require_serve "$wanted"; then
    then_failed "the serving call had not returned a result within ${serve_settle}s of the run: no outcome was read" \
      "caller exit status: $CALLER_STATUS" \
      "caller output: $(tr '\n' ' ' <"$CALLER_OUT" | cut -c1-400)"
  fi
  line="$(grep '^c1|serve|' "$CALLER_OUT" | head -n 1)"
  [ "$SERVE_DISPOSITION" = returned ] ||
    then_failed "the serving call raised an outer IO exception instead of returning its result: kind=$SERVE_KIND text=[$SERVE_TEXT]" \
      "record: [$line]" \
      "the contract is the inner Except of the returned pair; an escaping exception is not that value"
  return 0
}

# expect_exact_handler_error <shape> — the returned pair's inner value is exactly the handler's typed error:
# the `error` outcome, the `userError` constructor and the full text, compared for equality rather than as a
# prefix or a substring.
expect_exact_handler_error() {
  local wanted="$1"
  require_serve "$wanted" || return 1
  [ "$SERVE_DISPOSITION" = returned ] || return 1
  [ "$SERVE_OUTCOME" = error ] && [ "$SERVE_KIND" = "$handler_kind" ] && [ "$SERVE_TEXT" = "$handler_text" ] ||
    return 1
  return 0
}

# --- the caller and the peer, under the fixture's temporary directory ——————————————————————————————————————
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"
# A manifest that declares no packages needs no resolved package set: Lake creates `.lake/packages` only
# when it resolves dependencies, so such a checkout needs only a built `.lake`.
if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; build this checkout first" \
      "a built checkout is required and this fixture does not fetch"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; resolved local dependencies are required and this fixture does not fetch" \
      "run from a tree whose dependencies are already resolved"
fi
command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the local loopback peer needs it"

cat >"$tmp/c1-peer.py" <<'PY'
import socket
import sys
import time

port = int(sys.argv[1])
req1 = sys.argv[2]
expect1 = sys.argv[3]
req2 = sys.argv[4]
window1 = float(sys.argv[5])
window2 = float(sys.argv[6])


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


# The bytes field: the raw byte count, then the complete decoded text in repr form with pipes escaped. Nothing
# is split and there is no sentinel, so an empty buffer is `0:''` while a buffer holding only a newline is
# `1:'\n'`; a zero-byte assertion can never be satisfied by bytes that arrived.
def shown(buf):
    text = buf.decode("utf-8", "replace").replace("|", "/")
    return "%d:%r" % (len(buf), text)


def read(sock, deadline, stop_at_newline):
    buf = b""
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return buf, "timeout"
        sock.settimeout(remaining)
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            return buf, "timeout"
        except (ConnectionResetError, ConnectionAbortedError, OSError):
            return buf, "reset"
        if not chunk:
            return buf, "eof"
        buf += chunk
        if stop_at_newline and b"\n" in buf:
            return buf, "reply"


def connect(deadline):
    sock = socket.socket()
    sock.settimeout(max(0.01, deadline - time.monotonic()))
    sock.connect(("127.0.0.1", port))
    return sock


# Connection one: the request whose handler fails, or the control's first answered request.
try:
    first = connect(time.monotonic() + window1)
except OSError as err:
    emit("c1Peer|probe|n=1|request=%s|result=refused|bytes=%s" % (req1, shown(b"")))
    sys.stderr.write("peer: connection one was refused: %s\n" % (err,))
    sys.exit(3)

try:
    first.sendall((req1 + "\n").encode("utf-8"))
except OSError as err:
    emit("c1Peer|probe|n=1|request=%s|result=reset|bytes=%s" % (req1, shown(b"")))
    sys.stderr.write("peer: connection one was reset on send: %s\n" % (err,))
    sys.exit(3)

buf, result = read(first, time.monotonic() + window1, expect1 == "reply")
emit("c1Peer|probe|n=1|request=%s|result=%s|bytes=%s" % (req1, result, shown(buf)))
try:
    first.close()
except OSError:
    pass

if not req2:
    sys.exit(0)

# Connection two: the request a group that stopped accepting after the first handler's failure must not serve.
try:
    second = connect(time.monotonic() + window2)
except OSError:
    emit("c1Peer|probe|n=2|request=%s|result=refused|bytes=%s" % (req2, shown(b"")))
    sys.exit(0)

try:
    second.sendall((req2 + "\n").encode("utf-8"))
    buf2, result2 = read(second, time.monotonic() + window2, True)
except OSError:
    buf2, result2 = b"", "reset"
emit("c1Peer|probe|n=2|request=%s|result=%s|bytes=%s" % (req2, result2, shown(buf2)))
PY

# Build the tree the fixture is run in. `tcpClient` imports the public server and runtime modules the caller
# uses, so its link response carries every object the compiled caller needs.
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

bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/GS.c" \
  <"tests/group-serve-contract.lean" \
  >"$tmp/lean.log" 2>&1 ||
  setup_error "the scenario caller did not compile" "$(tail -n 30 "$tmp/lean.log")"
[ -s "$tmp/GS.c" ] ||
  setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/GS.c"

bounded_build lake env leanc -o "$tmp/gsDriver" "$tmp/GS.c" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1 ||
  setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
[ -x "$tmp/gsDriver" ] ||
  setup_error "the scenario caller was not produced" "expected $tmp/gsDriver to be executable"
caller_exe="$tmp/gsDriver"

# --- the affirmative control on a successful route, first in every scenario ——————————————————————————————————
# The control is the same entry, the same caller and the same peer program as the scenario that follows it:
# only the shape (`p=1`, `count? = some 2`), the success handler and the two request texts differ. It proves the
# reply detector can see the marker before the scenario reads a value or an absence.
run_control() {
  run_case control "$control_request_first" reply "$control_request_second"
  if ! require_serve control; then
    setup_error "the control's serving call did not return a result within ${serve_settle}s" \
      "caller output: $(tr '\n' ' ' <"$CALLER_OUT" | cut -c1-400)"
  fi
  [ "$SERVE_DISPOSITION" = returned ] && [ "$SERVE_OUTCOME" = ok ] ||
    setup_error "the control's serving call did not return a clean result" \
      "record: [$(grep '^c1|serve|' "$CALLER_OUT" | head -n 1)]"
  [ "$CALLER_STATUS" -eq 0 ] ||
    setup_error "the control's caller exited $CALLER_STATUS after reporting its result" \
      "caller stderr: $(tail -n 5 "$CALLER_ERR" | tr '\n' ' ')"
  probe_fields 1 "$PEER_OUT"
  [ "$PROBE_RESULT" = reply ] ||
    setup_error "the control's first request was not answered (result=$PROBE_RESULT)" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
  [ "$PROBE_COUNT" -gt 0 ] && [ "$PROBE_BYTES" = "$(reply_bytes "$control_request_first")" ] ||
    setup_error "the control's first reply is not the marker derived from its request" \
      "expected: $(reply_bytes "$control_request_first")" "recorded: [$PROBE_BYTES]"
  probe_fields 2 "$PEER_OUT"
  [ "$PROBE_RESULT" = reply ] && [ "$PROBE_COUNT" -gt 0 ] &&
    [ "$PROBE_BYTES" = "$(reply_bytes "$control_request_second")" ] ||
    setup_error "the second-reply detector did not observe the control's second marker" \
      "detector result: $PROBE_RESULT bytes=[$PROBE_BYTES]" \
      "expected: reply [$(reply_bytes "$control_request_second")]" \
      "the same detector reads the scenario's own connection; a control that does not hold is a setup error"
  printf '%s control: the second-reply detector observed [%s] on the control route\n' \
    "$scenario" "$(marker_of "$control_request_second")"
}

# --- GS1 and GS2: the finite shape — the handler's typed error is what the entry returns ————————————————————
check_finite() {
  run_case finite "$fail_request" close ""
  probe_fields 1 "$PEER_OUT"
  case "$PROBE_RESULT" in
  eof | reset) : ;;
  *)
    setup_error "the finite shape's failing handler answered or held its connection (result=$PROBE_RESULT)" \
      "the premise is a body that fails before replying, so no outcome is asserted from this run" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    ;;
  esac
  [ "$PROBE_COUNT" -eq 0 ] ||
    setup_error "the finite shape's failing handler wrote $PROBE_COUNT byte(s) [$PROBE_BYTES] before failing" \
      "the premise is a body that fails before replying, so no outcome is asserted from this run"
  printf '%s finite: the failure connection was %s with no bytes\n' "$scenario" "$PROBE_RESULT"
  require_returned finite
  if ! expect_exact_handler_error finite; then
    then_failed "the serving call returned outcome=$SERVE_OUTCOME kind=$SERVE_KIND text=[$SERVE_TEXT], not the handler's typed error $handler_kind [$handler_text]" \
      "record: [$(grep '^c1|serve|' "$CALLER_OUT" | head -n 1)]" \
      "the entry must return the handler's own error value, not a clean finish"
  fi
  [ "$CALLER_STATUS" -eq 0 ] ||
    setup_error "the finite caller exited $CALLER_STATUS after reporting the group's result" \
      "caller stderr: $(tail -n 5 "$CALLER_ERR" | tr '\n' ' ')"
  printf '%s finite: p=1 count=1 returned %s [%s]\n' "$scenario" "$SERVE_KIND" "$SERVE_TEXT"
}

# --- GS3 and GS4: the unbounded shape — no second reply, and the same typed error from the stopped group ————
check_unbounded() {
  run_case unbounded "$fail_request" close "$second_request"
  probe_fields 1 "$PEER_OUT"
  case "$PROBE_RESULT" in
  eof | reset) : ;;
  *)
    setup_error "the unbounded shape's first handler answered or held its connection (result=$PROBE_RESULT)" \
      "the premise is a body that fails before replying, so no outcome is asserted from this run" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    ;;
  esac
  [ "$PROBE_COUNT" -eq 0 ] ||
    setup_error "the unbounded shape's first handler wrote $PROBE_COUNT byte(s) [$PROBE_BYTES] before failing" \
      "the premise is a body that fails before replying, so no outcome is asserted from this run"
  probe_fields 2 "$PEER_OUT"
  [ "$PROBE_REQUEST" = "$second_request" ] ||
    setup_error "the second probe names [$PROBE_REQUEST], not [$second_request]" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
  second_marker="$(marker_of "$second_request")"
  case "$PROBE_RESULT" in
  refused | reset | eof)
    [ "$PROBE_COUNT" -eq 0 ] ||
      then_failed "the second connection ended ($PROBE_RESULT) after receiving $PROBE_COUNT byte(s) [$PROBE_BYTES]; the group must serve nothing on it" \
        "the handler's failure must stop the group before a later connection is answered" \
        "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    ;;
  reply)
    if [ "$PROBE_BYTES" = "$(reply_bytes "$second_request")" ]; then
      then_failed "the second request received its distinct reply marker [$second_marker] after the first handler's failure closed its connection" \
        "the unbounded group must stop its accepting when a handler returns an error; it answered a later connection instead" \
        "caller exit status: $CALLER_STATUS" \
        "caller output: $(tr '\n' ' ' <"$CALLER_OUT" | cut -c1-400)" \
        "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    else
      then_failed "the second connection was answered with [$PROBE_BYTES], though the group must serve nothing on it after the handler's failure" \
        "a reply on the second connection contradicts the stopped group even when it is not the expected marker" \
        "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    fi
    ;;
  timeout)
    if [ "$PROBE_COUNT" -eq 0 ]; then
      setup_error "the second connection neither closed nor was answered within ${second_window}s" \
        "a bound expiry with nothing received is a wait, not an absence: the fixture cannot tell a stopped group from a hung one here" \
        "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    fi
    then_failed "the second connection timed out after receiving [$PROBE_BYTES]; the group must serve nothing on it" \
      "a partial reply is a reply: the handler's failure must stop the group before a later connection is answered" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    ;;
  *)
    setup_error "the second probe reported an unrecognized result [$PROBE_RESULT]" \
      "peer output: $(tr '\n' ' ' <"$PEER_OUT" | cut -c1-400)"
    ;;
  esac
  printf '%s unbounded: the second connection was %s with no bytes\n' "$scenario" "$PROBE_RESULT"
  require_returned unbounded
  if ! expect_exact_handler_error unbounded; then
    then_failed "the serving call returned outcome=$SERVE_OUTCOME kind=$SERVE_KIND text=[$SERVE_TEXT], not the handler's typed error $handler_kind [$handler_text]" \
      "record: [$(grep '^c1|serve|' "$CALLER_OUT" | head -n 1)]"
  fi
  [ "$CALLER_STATUS" -eq 0 ] ||
    setup_error "the unbounded caller exited $CALLER_STATUS after reporting the group's result" \
      "caller stderr: $(tail -n 5 "$CALLER_ERR" | tr '\n' ' ')"
  printf '%s unbounded: p=2 count=none returned %s [%s]\n' "$scenario" "$SERVE_KIND" "$SERVE_TEXT"
}

case "$scenario" in
GS1 | GS2)
  run_control
  check_finite
  ;;
GS3 | GS4)
  run_control
  check_unbounded
  ;;
esac

printf '%s|ok|api=%s|shape=%s|handler-error=%s\n' "$scenario" "$api" "$shape" "$handler_text"

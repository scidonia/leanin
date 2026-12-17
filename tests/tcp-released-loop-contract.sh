#!/usr/bin/env bash
#
# Behaviour check for the typed write, read and close on a client whose carrier loop has been released:
# see tests/tcp-released-loop-contract.md.
#
#   nix develop -c bash tests/tcp-released-loop-contract.sh C2
#   nix develop -c bash tests/tcp-released-loop-contract.sh C3
#
# The boundary is this invocation: it builds `tcpClient` for its native link response, compiles and links the
# standalone caller in `tests/tcp-released-loop-contract.lean`, starts local loopback peers, runs the caller, and
# asserts on the single record it printed. C2's reset peer and C2's caller exchange two explicit events: the
# caller sends a small trigger, the peer writes its done marker only after its abortive close returned, and only
# then does the fixture forward `go` to the caller on standard input. Nothing here reads a loop registry, a
# client field or a transport structure, and no check asserts an elapsed time.
#
# A failure before the scenario's own assertion — the library, caller or link did not build, a peer did not
# report its port, the reset barrier did not complete, the record is absent, repeated or malformed, or a control
# field or the raw-outcome detector's own controls do not hold — is a setup error with exit 2. A scenario
# assertion that does not hold exits 1 with its own text, so the two are never confused. The bounds below only
# bound an invocation or a setup wait; a bound expiry is a defect of the invocation, never a result.
#
# The caller is compiled and linked rather than interpreted: `lake env lean --run` cannot resolve the socket
# shim's native externs, and these checks need a real carrier loop.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-900}"
readonly MARKER_WATCHDOG="${LEANIN_MARKER_WATCHDOG:-20}"
readonly SIGNAL_WATCHDOG="${LEANIN_SIGNAL_WATCHDOG:-30}"
readonly RAW_REFUSAL_MESSAGE='Io: the handle'\''s carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop'

tmp="$(mktemp -d)"
peer_pids=()
caller_pid=""
cleanup() {
  if [ -n "${caller_pid:-}" ]; then
    kill "$caller_pid" 2>/dev/null || true
    wait "$caller_pid" 2>/dev/null || true
  fi
  exec 3>&- 2>/dev/null || true
  for pid in "${peer_pids[@]:-}"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# bounded <command...> — run one step under the invocation watchdog.
bounded() {
  timeout "$WATCHDOG" "$@"
}

# bounded_build <command...> — run one build step under its own, longer bound.
bounded_build() {
  timeout "$BUILD_WATCHDOG" "$@"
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

# bound_field <variable> <key> <record> <what> — set <variable> to the record's single nonempty `key` value, or
# report a setup error naming <what>. It writes through `printf -v` rather than stdout so that a setup error
# here exits this shell instead of a command-substitution subshell.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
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

# echo_port <file> — the port a peer reported, waiting a bounded moment for the file to appear.
echo_port() {
  local file="$1"
  for _ in $(seq 1 200); do
    [ -s "$file" ] && head -n 1 "$file" && return 0
    sleep 0.05
  done
  return 1
}

# wait_marker <marker> <caller-pid> — wait a bounded moment for the reset peer's done marker. Returns 0 when the
# marker is present, 2 when the caller exited before it, and 1 when the bound expired. Its only job is to order
# the fixture's barrier after the peer's close; it reads no clock towards any assertion.
wait_marker() {
  local marker="$1" pid="$2" deadline=$((SECONDS + MARKER_WATCHDOG))
  while [ ! -s "$marker" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then return 2; fi
    if [ "$SECONDS" -ge "$deadline" ]; then return 1; fi
    sleep 0.05
  done
  return 0
}

# start_reset_peer <portfile> <markerfile> — accept one connection, wait for the caller's application data, set
# SO_LINGER zero, close abortively, and only after close() returns write the done marker. The marker is what the
# fixture waits for before forwarding `go`; it is not an assertion and no clock is read towards a result.
start_reset_peer() {
  local port_file="$1" marker_file="$2"
  rm -f "$port_file" "$marker_file"
  python3 -u - "$port_file" "$marker_file" >"$tmp/reset-peer.log" 2>"$tmp/reset-peer.err" <<'PY' &
import socket, struct, sys

port_file, marker_file = sys.argv[1], sys.argv[2]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
with open(port_file, "w") as f:
    f.write(str(s.getsockname()[1]) + "\n")
conn, _ = s.accept()
# The caller's small trigger is the application data this peer waits for.
data = b""
while not data:
    chunk = conn.recv(4096)
    if not chunk:
        sys.exit(1)
    data += chunk
# A zero linger makes close send a reset instead of a queued FIN.
conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
conn.close()
with open(marker_file, "w") as f:
    f.write("done\n")
s.close()
PY
  peer_pids+=("$!")
}

# start_holding_peer <portfile> <count> — accept <count> connections and keep them open and silent until the
# fixture tears the peer down. The clients' post-release operations are refused before any native submission, so
# the peer's state does not change across the loop's release.
start_holding_peer() {
  local port_file="$1" count="$2"
  rm -f "$port_file"
  python3 -u - "$port_file" "$count" >"$tmp/holding-peer.log" 2>"$tmp/holding-peer.err" <<'PY' &
import socket, sys, time

port_file, count = sys.argv[1], int(sys.argv[2])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(8)
with open(port_file, "w") as f:
    f.write(str(s.getsockname()[1]) + "\n")
conns = []
for _ in range(count):
    conn, _ = s.accept()
    conns.append(conn)
try:
    while True:
        time.sleep(1)
except KeyboardInterrupt:
    pass
s.close()
for conn in conns:
    conn.close()
PY
  peer_pids+=("$!")
}

# prepare_caller — build `tcpClient` for its native link response, compile the caller to C, and link it against
# that response with the executable's entry point removed. Every step here is a setup failure: a caller that did
# not build produced no record to assert on.
prepare_caller() {
  local caller_c="$tmp/TcpReleasedLoopContract.c"
  local caller_exe="$tmp/tcp-released-loop-contract"
  local link="$tmp/link.rsp"

  bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient target did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$link" ||
    setup_error "could not read the link response file: $RSP"

  bounded_build lake env lean --stdin -c "$caller_c" <"tests/tcp-released-loop-contract.lean" \
    >"$tmp/caller-build.log" 2>&1 ||
    setup_error "the caller did not compile" "$(tail -n 20 "$tmp/caller-build.log")"
  [ -s "$caller_c" ] || setup_error "the caller produced no C output" "expected a nonempty $caller_c"

  bounded_build lake env leanc -o "$caller_exe" "$caller_c" "@$link" >"$tmp/caller-link.log" 2>&1 ||
    setup_error "the caller did not link" "$(tail -n 20 "$tmp/caller-link.log")"
  [ -x "$caller_exe" ] || setup_error "the caller executable was not produced" "expected $caller_exe to be executable"
  printf '%s' "$caller_exe"
}

# one_record <id> <output-file> — the body of the single `<id>|` record, with the id and separator removed.
one_record() {
  local id="$1" out="$2" line
  local -a records=()
  mapfile -t records < <(grep "^$id|" <<<"$(cat "$out")" || true)
  [ "${#records[@]}" -eq 1 ] ||
    setup_error "$id: the record is missing or repeated" \
      "expected exactly one $id| record, saw ${#records[@]}" \
      "output: $(head -c 400 "$out")"
  line="${records[0]#"$id|"}"
  printf '%s' "$line"
}

# raw_io_ok <kind> <message> — the raw-outcome detector: the run's raw runtime write must be exactly
# `IO.Error.userError` carrying the established legacy refusal text. It compares the constructor word and the
# full text for equality; a prefix, a substring, a suffix, a different loop identity or a success outcome is
# rejected.
raw_io_ok() {
  [ "$1" = userError ] && [ "$2" = "$RAW_REFUSAL_MESSAGE" ]
}

# check_raw_detector — the raw-outcome detector's own controls, run in the same invocation: it must accept the
# exact pair it is built from and reject each near miss built from that pair. A control that does not hold is a
# fixture defect reported as a setup error, never as the scenario's assertion.
check_raw_detector() {
  local expected="$RAW_REFUSAL_MESSAGE" kind message i
  raw_io_ok userError "$expected" ||
    setup_error "C2: the raw-outcome detector rejected the exact refusal it must accept" \
      "the detector's own control, not the C2 Then"
  local -a near_kinds=(io userError userError userError userError ok)
  local -a near_messages=(
    "$expected"
    "Io: the connection's carrier loop is no longer registered"
    "${expected}."
    "${expected%ped}"
    "${expected,}"
    "none"
  )
  for i in "${!near_kinds[@]}"; do
    kind="${near_kinds[$i]}"
    message="${near_messages[$i]}"
    if raw_io_ok "$kind" "$message"; then
      setup_error "C2: the raw-outcome detector accepted a near miss" \
        "constructor=$kind message=[$message]" \
        "the detector's own control, not the C2 Then"
    fi
  done
  printf 'C2 control: the raw-outcome detector accepted the exact refusal and rejected %d near misses: another constructor with the same text, another loop identity, a suffix, a truncation, a case change, and a success outcome\n' "${#near_kinds[@]}"
}

# --- C2 — live reset barrier and socket failure, beside the released-loop typed results ——————————————————————
check_c2() {
  local caller reset_port hold_port line status marker_status
  local liveWrite liveDetail releasedWrite releasedRead rawKind rawMessage rawIo detectorIo
  local -a mismatches=()

  caller="$(prepare_caller)" || exit 2
  CALLER="$caller"

  start_reset_peer "$tmp/c2-reset.port" "$tmp/c2-reset.done"
  start_holding_peer "$tmp/c2-hold.port" 1
  reset_port="$(echo_port "$tmp/c2-reset.port")" ||
    setup_error "C2: the reset peer did not report its port" "$(cat "$tmp/reset-peer.err" 2>/dev/null)"
  hold_port="$(echo_port "$tmp/c2-hold.port")" ||
    setup_error "C2: the holding peer did not report its port" "$(cat "$tmp/holding-peer.err" 2>/dev/null)"

  mkfifo "$tmp/c2-go" ||
    setup_error "C2: the fixture could not create its barrier pipe" "path: $tmp/c2-go"
  timeout "$WATCHDOG" "$CALLER" C2 "$reset_port" "$hold_port" \
    <"$tmp/c2-go" >"$tmp/c2.out" 2>&1 &
  caller_pid=$!

  # Unblock the caller's standard-input redirection; this writer stays open until the barrier below.
  exec 3>"$tmp/c2-go" ||
    setup_error "C2: the fixture could not open its barrier writer" "path: $tmp/c2-go"

  wait_marker "$tmp/c2-reset.done" "$caller_pid"
  marker_status=$?
  if [ "$marker_status" -ne 0 ]; then
    exec 3>&-
    kill "$caller_pid" 2>/dev/null || true
    wait "$caller_pid" 2>/dev/null
    status=$?
    caller_pid=""
    if [ "$marker_status" -eq 1 ]; then
      setup_error "C2: the reset peer did not report its done marker within ${MARKER_WATCHDOG}s" \
        "a setup wait was bounded, so this is not a check result" \
        "caller output: $(head -c 400 "$tmp/c2.out" 2>/dev/null)" \
        "reset peer log: $(tail -n 20 "$tmp/reset-peer.err" 2>/dev/null)"
    else
      setup_error "C2: the caller exited before the reset peer reported its done marker (status $status)" \
        "caller output: $(head -c 400 "$tmp/c2.out" 2>/dev/null)"
    fi
  fi

  # The peer's abortive close has returned. Only now is the barrier signal forwarded to the caller.
  if ! timeout "$SIGNAL_WATCHDOG" bash -c 'printf "go\n" >"$1"' _ "$tmp/c2-go"; then
    exec 3>&-
    kill "$caller_pid" 2>/dev/null || true
    wait "$caller_pid" 2>/dev/null
    status=$?
    caller_pid=""
    setup_error "C2: the caller did not accept the barrier signal (status $status)" \
      "caller output: $(head -c 400 "$tmp/c2.out" 2>/dev/null)"
  fi
  exec 3>&-

  wait "$caller_pid"
  status=$?
  caller_pid=""
  if [ "$status" -eq 124 ]; then
    setup_error "C2: the invocation did not finish within ${WATCHDOG}s — a bounded wait, not a check result" \
      "no record was read, so nothing is asserted either way"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "C2: the caller exited $status" "$(head -c 600 "$tmp/c2.out" 2>/dev/null)"

  line="$(one_record C2 "$tmp/c2.out")"

  record_is "$line" liveWrite liveDetail releasedWrite releasedRead rawKind rawMessage rawIo ||
    setup_error "C2: the record is not the expected shape" "record: [$line]"
  bound_field liveWrite liveWrite "$line" "C2 liveWrite"
  bound_field liveDetail liveDetail "$line" "C2 liveDetail"
  bound_field releasedWrite releasedWrite "$line" "C2 releasedWrite"
  bound_field releasedRead releasedRead "$line" "C2 releasedRead"
  bound_field rawKind rawKind "$line" "C2 rawKind"
  bound_field rawMessage rawMessage "$line" "C2 rawMessage"
  bound_field rawIo rawIo "$line" "C2 rawIo"

  # Same-run controls. They hold for a carrier that reports its own socket-write failure and a read whose loop
  # is gone; one that does not hold is a setup failure rather than the scenario's assertion.
  [ "$liveWrite" = io ] ||
    mismatches+=("liveWrite=$liveWrite: the typed write on the still-live-loop socket must report the carrier's I/O failure")
  case "$liveDetail" in
  "a socket write failed"*) : ;;
  *) mismatches+=("liveDetail=[$liveDetail]: the live-loop write must report the carrier's socket write failure, not the release refusal") ;;
  esac
  [ "$releasedRead" = closed ] ||
    mismatches+=("releasedRead=$releasedRead: the typed read on a client whose owning loop was released must report closed")
  if [ "${#mismatches[@]}" -ne 0 ]; then
    setup_error "C2: a same-run control did not hold; no assertion is read from this record" \
      "record: [$line]" "${mismatches[@]}"
  fi

  check_raw_detector

  if raw_io_ok "$rawKind" "$rawMessage"; then detectorIo=accept; else detectorIo=reject; fi
  [ "$detectorIo" = accept ] ||
    setup_error "C2: the raw runtime write did not report the exact prior refusal" \
      "rawKind=$rawKind rawMessage=[$rawMessage] detectorIo=$detectorIo (the fixture's verdict on this run's raw outcome)" \
      "the raw control holds independently of the typed write's classification; no assertion is read from this record"
  [ "$rawIo" = "$detectorIo" ] ||
    setup_error "C2: the caller's rawIo verdict does not match the fixture's detector on the same raw outcome" \
      "rawIo=$rawIo detectorIo=$detectorIo rawKind=$rawKind rawMessage=[$rawMessage]" \
      "the detector's own control, not the C2 Then"

  if [ "$releasedWrite" != closed ]; then
    fail "C2: releasedWrite=$releasedWrite, but the typed write on a client whose owning loop was released must report closed" \
      "record: [$line]" \
      "controls: liveWrite=$liveWrite liveDetail=[$liveDetail] releasedRead=$releasedRead rawIo=$rawIo"
  fi
  printf 'C2 ok: %s (rawIo=%s)\n' "$line" "$rawIo"
}

# --- C3 — a racing close on a released-loop client ——————————————————————————————————————————————————————————
check_c3() {
  local caller hold_port line status
  local ordinaryConnect ordinaryLeaderKind ordinaryLeaderMessage typedFollower
  local ordinaryFirstJoins ordinaryFirstAttempts typedConnect typedLeader
  local ordinaryFollowerKind ordinaryFollowerMessage typedFirstJoins typedFirstAttempts
  local -a mismatches=()

  caller="$(prepare_caller)" || exit 2
  CALLER="$caller"

  start_holding_peer "$tmp/c3-hold.port" 2
  hold_port="$(echo_port "$tmp/c3-hold.port")" ||
    setup_error "C3: the holding peer did not report its port" "$(cat "$tmp/holding-peer.err" 2>/dev/null)"

  timeout "$WATCHDOG" "$CALLER" C3 "$hold_port" >"$tmp/c3.out" 2>&1
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "C3: the invocation did not finish within ${WATCHDOG}s — a bounded wait, not a check result" \
      "no record was read, so nothing is asserted either way"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "C3: the caller exited $status" "$(head -c 600 "$tmp/c3.out" 2>/dev/null)"

  line="$(one_record C3 "$tmp/c3.out")"

  record_is "$line" ordinaryConnect ordinaryLeaderKind ordinaryLeaderMessage typedFollower \
    ordinaryFirstJoins ordinaryFirstAttempts typedConnect typedLeader ordinaryFollowerKind \
    ordinaryFollowerMessage typedFirstJoins typedFirstAttempts ||
    setup_error "C3: the record is not the expected shape" "record: [$line]"
  bound_field ordinaryConnect ordinaryConnect "$line" "C3 ordinaryConnect"
  bound_field ordinaryLeaderKind ordinaryLeaderKind "$line" "C3 ordinaryLeaderKind"
  bound_field ordinaryLeaderMessage ordinaryLeaderMessage "$line" "C3 ordinaryLeaderMessage"
  bound_field typedFollower typedFollower "$line" "C3 typedFollower"
  bound_field ordinaryFirstJoins ordinaryFirstJoins "$line" "C3 ordinaryFirstJoins"
  bound_field ordinaryFirstAttempts ordinaryFirstAttempts "$line" "C3 ordinaryFirstAttempts"
  bound_field typedConnect typedConnect "$line" "C3 typedConnect"
  bound_field typedLeader typedLeader "$line" "C3 typedLeader"
  bound_field ordinaryFollowerKind ordinaryFollowerKind "$line" "C3 ordinaryFollowerKind"
  bound_field ordinaryFollowerMessage ordinaryFollowerMessage "$line" "C3 ordinaryFollowerMessage"
  bound_field typedFirstJoins typedFirstJoins "$line" "C3 typedFirstJoins"
  bound_field typedFirstAttempts typedFirstAttempts "$line" "C3 typedFirstAttempts"

  # Same-run controls: both clients came from the public connect, the ordinary direct leader reports the legacy
  # refusal, each follower joined that one attempt, and the ordinary follower reports the legacy refusal. A
  # control that does not hold is a setup failure, never the scenario's assertion. `typedLeader` and
  # `typedFollower` are the fixed-side assertion pair, read below.
  [ "$ordinaryConnect" = ok ] ||
    mismatches+=("ordinaryConnect=$ordinaryConnect: the first client must be connected inside its owning loop")
  [ "$typedConnect" = ok ] ||
    mismatches+=("typedConnect=$typedConnect: the second client must be connected inside its owning loop")
  [ "$ordinaryLeaderKind" = userError ] ||
    mismatches+=("ordinaryLeaderKind=$ordinaryLeaderKind: the ordinary close invoked directly must report the legacy userError")
  [ "$ordinaryLeaderMessage" = "$RAW_REFUSAL_MESSAGE" ] ||
    mismatches+=("ordinaryLeaderMessage=[$ordinaryLeaderMessage]: the ordinary close invoked directly must keep its exact legacy text")
  [ "$ordinaryFollowerKind" = userError ] ||
    mismatches+=("ordinaryFollowerKind=$ordinaryFollowerKind: the ordinary follower must report the legacy userError")
  [ "$ordinaryFollowerMessage" = "$RAW_REFUSAL_MESSAGE" ] ||
    mismatches+=("ordinaryFollowerMessage=[$ordinaryFollowerMessage]: the ordinary follower must keep its exact legacy text")
  [ "$ordinaryFirstJoins" = 1 ] ||
    mismatches+=("ordinaryFirstJoins=$ordinaryFirstJoins: the ordinary-first follower must join the direct attempt")
  [ "$ordinaryFirstAttempts" = 1 ] ||
    mismatches+=("ordinaryFirstAttempts=$ordinaryFirstAttempts: the ordinary-first client must make exactly one close attempt")
  [ "$typedFirstJoins" = 1 ] ||
    mismatches+=("typedFirstJoins=$typedFirstJoins: the typed-first follower must join the direct attempt")
  [ "$typedFirstAttempts" = 1 ] ||
    mismatches+=("typedFirstAttempts=$typedFirstAttempts: the typed-first client must make exactly one close attempt")
  if [ "${#mismatches[@]}" -ne 0 ]; then
    setup_error "C3: a same-run control did not hold; no assertion is read from this record" \
      "record: [$line]" "${mismatches[@]}"
  fi

  if [ "$typedLeader" != closed ] || [ "$typedFollower" != closed ]; then
    fail "C3: typedLeader=$typedLeader typedFollower=$typedFollower, but the typed close invoked directly and the typed follower on an attempt led by an ordinary close must both report closed" \
      "record: [$line]" \
      "controls: ordinaryConnect=$ordinaryConnect typedConnect=$typedConnect ordinaryLeaderKind=$ordinaryLeaderKind ordinaryLeaderMessage=[$ordinaryLeaderMessage] ordinaryFollowerKind=$ordinaryFollowerKind ordinaryFollowerMessage=[$ordinaryFollowerMessage] ordinaryFirstJoins=$ordinaryFirstJoins ordinaryFirstAttempts=$ordinaryFirstAttempts typedFirstJoins=$typedFirstJoins typedFirstAttempts=$typedFirstAttempts"
  fi
  printf 'C3 ok: %s\n' "$line"
}

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected C2 and C3"
fi

for id in "$@"; do
  case "$id" in
  C2) check_c2 ;;
  C3) check_c3 ;;
  *) setup_error "unknown scenario: $id" "expected C2 and C3" ;;
  esac
done

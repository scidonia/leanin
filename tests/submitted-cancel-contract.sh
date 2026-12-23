#!/usr/bin/env bash
#
# The submitted/select-owner cancel lifecycle contract: SCC1–SCC6 over the public
# Submitted / SelectArm / selectOwner / PinnedConn / Runtime.servePinned / Executor.stop boundary.
# See tests/submitted-cancel-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/submitted-cancel-contract.sh SCC1
#   nix develop -c bash tests/submitted-cancel-contract.sh SCC2
#   nix develop -c bash tests/submitted-cancel-contract.sh SCC3
#   nix develop -c bash tests/submitted-cancel-contract.sh SCC4
#   nix develop -c bash tests/submitted-cancel-contract.sh SCC5
#   nix develop -c bash tests/submitted-cancel-contract.sh SCC6
#
# The fixture builds the LeanIn static library and native archives, compiles the standalone linked driver in
# tests/submitted-cancel-contract.lean from stdin, links it into a temporary directory (no tracked executable and
# no Lake target), stages one same-host loopback Python peer where the scenario needs a connection, and runs that
# driver for the selected scenario under an external watchdog. The driver prints the baseline header
# `submitted-cancel-contract driver` and one record line `record:submittedcancel|case=SCC<n>|...`, or the setup
# marker `record:submittedcancel|case=SCC<n>|setupError=...`. The shell owns every assertion about the record's
# named fields.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds
#   1  the selected scenario's own Then failed from the record's named fields, the observed process refusal, or
#      the peer's observed connection state
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing
#      baseline header, missing/repeated/malformed record, field absent/repeated/reordered/empty/malformed,
#      non-decimal value in a Nat field, missing peer record or port, setup failure marker, or the external
#      watchdog

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog_seconds="${LEANIN_SUBMITTED_CANCEL_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_SUBMITTED_CANCEL_BUILD_WATCHDOG:-1800}"

case "$scenario" in
SCC1 | SCC2 | SCC3 | SCC4 | SCC5 | SCC6) ;;
*)
  printf 'setup error: usage: %s SCC1|SCC2|SCC3|SCC4|SCC5|SCC6\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

fail() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

command -v python3 >/dev/null 2>&1 ||
  setup_error "python3 is absent; the same-host loopback peer needs it"

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
driver_pid=""
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ] && kill -0 "$peer_pid" 2>/dev/null; then
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
  fi
  if [ -n "$driver_pid" ] && kill -0 "$driver_pid" 2>/dev/null; then
    kill "$driver_pid" 2>/dev/null || true
    wait "$driver_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading -------------------------------------------------------------------------------

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record-body> — the record body's single nonempty key value. Exits nonzero when the key is
# absent, repeated or empty.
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

# record_is <record-body> <field>... — true when the body splits into exactly the named key=value fields,
# in that order, each nonempty and appearing once.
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

must_field() {
  local var="$1" key="$2" rec="$3" val
  if ! val="$(field "$key" "$rec")"; then
    setup_error "${scenario}: field ${key} is missing, repeated or empty" "record=[${rec}]"
  fi
  printf -v "$var" '%s' "$val"
}

is_decimal() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

require_nat_field() {
  local rec="$1" key="$2" v
  must_field v "$key" "$rec"
  if ! is_decimal "$v"; then
    setup_error "${scenario}: field ${key}=${v} is not a decimal Nat" "record=[${rec}]"
  fi
}

# detector_control <record-body> <field>... — the same-run detector-validity control: the parser and binder
# reject reordered, repeated, missing and empty-valued records, repeat/absent/empty fields, and non-decimal
# Nat text.
detector_control() {
  local rec="$1"
  shift
  local -a want=("$@")
  local -a toks=()
  mapfile -t toks < <(tokens "$rec")
  local n="${#toks[@]}" i
  [ "$n" -ge 2 ] || setup_error "detector control: record has fewer than two fields" "record=[${rec}]"
  local swapped="${toks[1]}|${toks[0]}"
  for ((i = 2; i < n; i++)); do swapped="${swapped}|${toks[$i]}"; done
  if record_is "$swapped" "${want[@]}"; then
    setup_error "detector control: record_is accepted a reordered record" "record=[${swapped}]"
  fi
  local dup="${rec}|${toks[0]}"
  if record_is "$dup" "${want[@]}"; then
    setup_error "detector control: record_is accepted a repeated field" "record=[${dup}]"
  fi
  local missing="${toks[0]}"
  for ((i = 1; i < n - 1; i++)); do missing="${missing}|${toks[$i]}"; done
  if record_is "$missing" "${want[@]}"; then
    setup_error "detector control: record_is accepted a missing field" "record=[${missing}]"
  fi
  local first_key="${toks[0]%%=*}"
  local empty="${first_key}="
  for ((i = 1; i < n; i++)); do empty="${empty}|${toks[$i]}"; done
  if record_is "$empty" "${want[@]}"; then
    setup_error "detector control: record_is accepted an empty field value" "record=[${empty}]"
  fi
  if field a "a=1|a=2" >/dev/null 2>&1; then
    setup_error "detector control: field accepted a repeated key"
  fi
  if field a "a=" >/dev/null 2>&1; then
    setup_error "detector control: field accepted an empty value"
  fi
  if field b "a=1" >/dev/null 2>&1; then
    setup_error "detector control: field accepted an absent key"
  fi
  if ! is_decimal 12 || is_decimal 12x || is_decimal ""; then
    setup_error "detector control: decimal predicate failed its positive or negative control"
  fi
}

assert_eq_val() {
  local rec="$1" key="$2" want="$3" what="$4" got
  must_field got "$key" "$rec"
  [ "$got" = "$want" ] || fail "${what}: ${key}=${got}, expected ${want}" "record=[${rec}]"
}

select_record() {
  local id="$1" var="$2" log="$3" line
  local -a lines=()
  mapfile -t lines < <(grep "^record:submittedcancel|case=${id}|" "$log" \
    | grep -v -e '|setupError=' -e '|stage=' || true)
  if [ "${#lines[@]}" -ne 1 ]; then
    setup_error "${id}: expected exactly one record:submittedcancel|case=${id}| line, saw ${#lines[@]}" \
      "output=[$(tr '\n' ' ' <"$log" | cut -c1-1600)]"
  fi
  line="${lines[0]}"
  case "$line" in
  "record:submittedcancel|case=${id}|"?*) : ;;
  *) setup_error "${id}: the selected line does not carry the record prefix" "line=[$line]" ;;
  esac
  printf -v "$var" '%s' "${line#record:submittedcancel|case=${id}|}"
}

peer_field() {
  local var="$1" key="$2" rec="$3" val
  [ -s "$rec" ] || setup_error "${scenario}: the peer wrote no record" \
    "peer log=[$(tr '\n' ' ' <"$tmp/peer.log" 2>/dev/null | cut -c1-400 || true)]"
  if ! val="$(field "$key" "$(tr -d '\r\n' <"$rec")")"; then
    setup_error "${scenario}: peer field ${key} is missing, repeated or empty" \
      "peer record=[$(cat "$rec")]"
  fi
  printf -v "$var" '%s' "$val"
}

# --- build and run ---------------------------------------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a build_targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    build_targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${build_targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f tests/submitted-cancel-contract.lean ] ||
    setup_error "tests/submitted-cancel-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/SubmittedCancel.c" \
    <tests/submitted-cancel-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the submitted cancel lifecycle driver did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/SubmittedCancel.c" ] || setup_error "the submitted cancel lifecycle driver produced no C output"
  bounded_build lake env leanc -o "$tmp/submittedCancel" "$tmp/SubmittedCancel.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export \
    .lake/build/lib/liblane_handoff_mpsc.a .lake/build/lib/liblane_handoff_spsc.a leanin-core/.lake/build/lib/libsync_core.a \
    .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv >"$tmp/link.log" 2>&1 ||
    setup_error "the submitted cancel lifecycle driver did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/submittedCancel" ] || setup_error "the submitted cancel lifecycle driver executable was not produced"
  driver_built=1
}

write_peer_connect() {
  cat >"$tmp/peer_connect.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])
recfile = sys.argv[2]


def write_rec(fields):
    with open(recfile, "w") as f:
        f.write("|".join(fields) + "\n")


sock = socket.create_connection(("127.0.0.1", port), timeout=30)
write_rec(["connected=1"])
try:
    while sock.recv(4096):
        pass
except OSError:
    pass
try:
    sock.close()
except OSError:
    pass
write_rec(["connected=1", "eof=1"])
PY
}

write_peer_listen() {
  cat >"$tmp/peer_listen.py" <<'PY'
import socket
import sys

portfile = sys.argv[1]
recfile = sys.argv[2]


def write_rec(fields):
    with open(recfile, "w") as f:
        f.write("|".join(fields) + "\n")


srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(4)
with open(portfile, "w") as f:
    f.write(str(srv.getsockname()[1]) + "\n")
conn, _ = srv.accept()
write_rec(["connected=1"])
try:
    while conn.recv(4096):
        pass
except OSError:
    pass
try:
    conn.close()
except OSError:
    pass
write_rec(["connected=1", "eof=1"])
PY
}

write_peer_exchange() {
  cat >"$tmp/peer_exchange.py" <<'PY'
import socket
import sys

portfile = sys.argv[1]
recfile = sys.argv[2]


def write_rec(fields):
    with open(recfile, "w") as f:
        f.write("|".join(fields) + "\n")


srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(4)
with open(portfile, "w") as f:
    f.write(str(srv.getsockname()[1]) + "\n")
conn, _ = srv.accept()
write_rec(["connected=1"])
try:
    trigger = conn.recv(1)
except OSError:
    trigger = b""
triggered = 1 if trigger else 0
write_rec(["connected=1", f"triggered={triggered}"])
sent = 0
if triggered == 1:
    try:
        conn.sendall(b"Z")
        sent = 1
    except OSError:
        sent = 0
write_rec(["connected=1", f"triggered={triggered}", f"sent={sent}"])
eof = 0
try:
    while conn.recv(4096):
        pass
    eof = 1
except OSError:
    pass
try:
    conn.close()
except OSError:
    pass
write_rec(["connected=1", f"triggered={triggered}", f"sent={sent}", f"eof={eof}"])
PY
}

wait_peer_exit() {
  local i
  if [ -z "$peer_pid" ]; then return 0; fi
  for ((i = 0; i < 500; i++)); do
    kill -0 "$peer_pid" 2>/dev/null || break
    sleep 0.02
  done
  if kill -0 "$peer_pid" 2>/dev/null; then
    kill "$peer_pid" 2>/dev/null || true
  fi
  wait "$peer_pid" 2>/dev/null || true
  peer_pid=""
}

# --- SCC5 — the shutdown teardown of an unconsumed submitted readEvent ————————————————————————————

run_scc5() {
  build_driver
  local const_log="$tmp/scc5-constants.log"
  cat >"$tmp/SCC5Constants.lean" <<'LEAN'
import LeanIn.Sched.Executor
#eval IO.println s!"scc5|constant|message={LeanIn.Sched.Executor.foreignMakerRefusalMessage}|exit={LeanIn.Sched.Executor.foreignMakerRefusalExitCode}"
LEAN
  bounded_build lake env lean "$tmp/SCC5Constants.lean" >"$const_log" 2>&1 ||
    setup_error "evaluating Executor.foreignMakerRefusalMessage/ExitCode failed" \
      "log: $(tail -n 30 "$const_log" | tr '\n' ' ')"
  local const_line const_payload expected_message expected_exit
  const_line="$(grep '^scc5|constant|' "$const_log" | head -n 1)"
  [ -n "$const_line" ] ||
    setup_error "the constant evaluation wrote no scc5|constant| record" \
      "log: $(tail -n 30 "$const_log" | tr '\n' ' ')"
  const_payload="${const_line#scc5|constant|}"
  record_is "$const_payload" message exit ||
    setup_error "the constant record is not message/exit" "record=[$const_line]"
  expected_message="$(field message "$const_payload")" ||
    setup_error "the constant record has no single message field" "record=[$const_line]"
  expected_exit="$(field exit "$const_payload")" ||
    setup_error "the constant record has no single exit field" "record=[$const_line]"
  is_decimal "$expected_exit" ||
    setup_error "the declared refusal exit [$expected_exit] is not numeric" "record=[$const_line]"
  printf '%s\n' "$expected_message" >"$tmp/refusal.expected"

  write_peer_connect
  local out_f="$tmp/scc5.out" err_f="$tmp/scc5.err" peer_rec="$tmp/scc5.peer" peer_log="$tmp/peer.log"
  : >"$out_f"
  : >"$err_f"
  : >"$peer_rec"
  : >"$peer_log"
  timeout -k 5 "$watchdog_seconds" "$tmp/submittedCancel" SCC5 >"$out_f" 2>"$err_f" &
  driver_pid=$!

  local ready_ok=0 i port=""
  for ((i = 0; i < 600; i++)); do
    if grep -q '^scc5|ready=127\.0\.0\.1:[0-9][0-9]*$' "$out_f" 2>/dev/null; then
      ready_ok=1
      break
    fi
    kill -0 "$driver_pid" 2>/dev/null || break
    sleep 0.05
  done
  if [ "$ready_ok" -eq 1 ]; then
    port="$(sed -n 's/^scc5|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$out_f" | head -n 1)"
    [ -n "$port" ] || setup_error "SCC5: the announced ready address carries no decimal port" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
    timeout 60 python3 "$tmp/peer_connect.py" "$port" "$peer_rec" >"$peer_log" 2>&1 &
    peer_pid=$!
  fi

  local status=0
  wait "$driver_pid" || status=$?
  driver_pid=""
  wait_peer_exit

  if [ "$status" -eq 124 ]; then
    setup_error "SCC5: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  if ! grep -qx 'submitted-cancel-contract driver' "$out_f"; then
    setup_error "SCC5: the driver did not print its baseline header" \
      "status=$status" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi

  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq "$expected_exit" ] && cmp -s "$err_f" "$tmp/refusal.expected"; then
      grep -qx 'scc5|stage|bodyRuns=1' "$out_f" ||
        setup_error "SCC5: the process exited with the refusal before the body stage record" \
          "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
      grep -qx 'scc5|stage|armed=yes|early=no|readStep=yes' "$out_f" ||
        setup_error "SCC5: the process exited with the refusal before the read-step stage record" \
          "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
      grep -qx 'scc5|stage|route=ok' "$out_f" ||
        setup_error "SCC5: the process exited with the refusal before the route-body stage record" \
          "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
      grep -qx 'scc5|stage|serve=ok' "$out_f" ||
        setup_error "SCC5: the process exited with the refusal before the serve-result stage record" \
          "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
      fail "the loop teardown terminated the process with Executor.foreignMakerRefusalMessage instead of returning the route outcome" \
        "observed exit=$status (declared Executor.foreignMakerRefusalExitCode=$expected_exit)" \
        "observed stderr=[$(tr '\n' ' ' <"$err_f")]" \
        "stage output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
    fi
    setup_error "SCC5: the driver exited $status without the declared owner-only push refusal" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  fi

  [ -s "$err_f" ] && fail "the loop teardown wrote to stderr" \
    "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"

  local body
  select_record SCC5 body "$out_f"
  local -a fields=(AnnounceCalls BodyRuns Route Armed Early ReadStep Serve Loop)
  record_is "$body" "${fields[@]}" ||
    setup_error "SCC5: the record is not the fixture's shape: [${body}]"
  require_nat_field "$body" AnnounceCalls
  require_nat_field "$body" BodyRuns
  detector_control "$body" "${fields[@]}"

  grep -qx 'scc5|stage|bodyRuns=1' "$out_f" ||
    fail "the pinned body did not run" "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  grep -qx 'scc5|stage|armed=yes|early=no|readStep=yes' "$out_f" ||
    fail "the pinned body did not accept the submitted read and reach the read-step witness" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  grep -qx 'scc5|stage|route=ok' "$out_f" ||
    fail "the pinned route body did not return ok" "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  grep -qx 'scc5|stage|serve=ok' "$out_f" ||
    fail "the serve call did not return ok before teardown" "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"

  assert_eq_val "$body" AnnounceCalls 1 "SCC5 announce call count"
  assert_eq_val "$body" BodyRuns 1 "SCC5 body run count"
  assert_eq_val "$body" Route ok "SCC5 route body result"
  assert_eq_val "$body" Armed yes "SCC5 submitted readEvent armed"
  assert_eq_val "$body" Early no "SCC5 pending read did not settle early"
  assert_eq_val "$body" ReadStep yes "SCC5 read-step witness fired"
  assert_eq_val "$body" Serve ok "SCC5 serve result"
  assert_eq_val "$body" Loop ok "SCC5 withCarrierLoop return"

  local peer_connected peer_eof
  peer_field peer_connected connected "$peer_rec"
  peer_field peer_eof eof "$peer_rec"
  [ "$peer_connected" = 1 ] || fail "the peer did not connect" \
    "peer record=[$(cat "$peer_rec")]"
  [ "$peer_eof" = 1 ] || fail "the loopback connection did not close" \
    "peer record=[$(cat "$peer_rec")]"

  printf '%s ok: %s\n' "$scenario" "$(grep '^record:submittedcancel|case=SCC5|' "$out_f" | head -n 1)"
}

# --- SCC6 — stop-drain delivery of a parked select waiter ——————————————————————————————————————————

run_scc6() {
  build_driver
  write_peer_listen
  local port_file="$tmp/scc6.port" peer_rec="$tmp/scc6.peer" peer_log="$tmp/peer.log"
  : >"$port_file"
  : >"$peer_rec"
  : >"$peer_log"
  python3 "$tmp/peer_listen.py" "$port_file" "$peer_rec" >"$peer_log" 2>&1 &
  peer_pid=$!
  local i port=""
  for ((i = 0; i < 600; i++)); do
    [ -s "$port_file" ] && break
    kill -0 "$peer_pid" 2>/dev/null || break
    sleep 0.05
  done
  if [ -s "$port_file" ]; then
    port="$(tr -d '\r\n' <"$port_file")"
  fi
  if [ -z "$port" ] || ! is_decimal "$port"; then
    setup_error "SCC6: the peer listener did not publish a decimal port" \
      "peer log=[$(tr '\n' ' ' <"$peer_log" | cut -c1-400)]"
  fi

  local out_f="$tmp/scc6.out" err_f="$tmp/scc6.err" status=0
  timeout -k 5 "$watchdog_seconds" "$tmp/submittedCancel" SCC6 "$port" >"$out_f" 2>"$err_f" || status=$?
  wait_peer_exit

  if [ "$status" -eq 124 ]; then
    setup_error "SCC6: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  local marker
  marker="$(grep '^record:submittedcancel|case=SCC6|setupError=' "$out_f" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "SCC6: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out_f]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "SCC6: the driver exited $status before the scenario's assertion" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  grep -qx 'submitted-cancel-contract driver' "$out_f" ||
    setup_error "SCC6: the driver did not print its baseline header" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  [ -s "$err_f" ] && fail "SCC6 wrote to stderr" \
    "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"

  local body
  select_record SCC6 body "$out_f"
  local -a fields=(PreWitness PreWc PrePend PreCont PreResult PostResult PostCont PostWorker PostWc PostPend Join)
  record_is "$body" "${fields[@]}" ||
    setup_error "SCC6: the record is not the fixture's shape: [${body}]"
  local k
  for k in PreWc PrePend PreCont PostCont PostWorker PostWc PostPend; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" PreWitness yes "SCC6 read-step witness fired"
  assert_eq_val "$body" PreWc 1 "SCC6 affirmative pre-stop submitted waiter"
  assert_eq_val "$body" PrePend 1 "SCC6 affirmative pre-stop timer pending"
  assert_eq_val "$body" PreCont 0 "SCC6 select continuation has not run before stop"
  assert_eq_val "$body" PreResult none "SCC6 select result cell is empty before stop"

  local peer_connected peer_eof
  peer_field peer_connected connected "$peer_rec"
  peer_field peer_eof eof "$peer_rec"
  assert_eq_val "$body" PostResult ok:closed "SCC6 select result after stop drain"
  assert_eq_val "$body" PostCont 1 "SCC6 select continuation count after stop drain"
  assert_eq_val "$body" PostWorker 0 "SCC6 select continuation worker"
  assert_eq_val "$body" PostWc 0 "SCC6 submitted waiter count after stop drain"
  assert_eq_val "$body" PostPend 0 "SCC6 pending timer count after stop drain"
  assert_eq_val "$body" Join ok "SCC6 stop and carrier join"
  [ "$peer_connected" = 1 ] || fail "the peer did not connect" \
    "peer record=[$(cat "$peer_rec")]"
  [ "$peer_eof" = 1 ] || fail "the loopback connection did not close" \
    "peer record=[$(cat "$peer_rec")]"

  printf '%s ok: %s\n' "$scenario" "$(grep '^record:submittedcancel|case=SCC6|' "$out_f" | head -n 1)"
}

# --- SCC1 — pending op cancellation, withdrawal, first-wins/no-loss and later read ——————————————

run_scc1() {
  build_driver
  write_peer_exchange
  local port_file="$tmp/scc1.port" peer_rec="$tmp/scc1.peer" peer_log="$tmp/peer.log"
  : >"$port_file"
  : >"$peer_rec"
  : >"$peer_log"
  python3 "$tmp/peer_exchange.py" "$port_file" "$peer_rec" >"$peer_log" 2>&1 &
  peer_pid=$!
  local i port=""
  for ((i = 0; i < 600; i++)); do
    [ -s "$port_file" ] && break
    kill -0 "$peer_pid" 2>/dev/null || break
    sleep 0.05
  done
  if [ -s "$port_file" ]; then
    port="$(tr -d '\r\n' <"$port_file")"
  fi
  if [ -z "$port" ] || ! is_decimal "$port"; then
    setup_error "SCC1: the peer listener did not publish a decimal port" \
      "peer log=[$(tr '\n' ' ' <"$peer_log" | cut -c1-400)]"
  fi

  local out_f="$tmp/scc1.out" err_f="$tmp/scc1.err" status=0
  timeout -k 5 "$watchdog_seconds" "$tmp/submittedCancel" SCC1 "$port" >"$out_f" 2>"$err_f" || status=$?
  wait_peer_exit

  if [ "$status" -eq 124 ]; then
    setup_error "SCC1: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  local marker
  marker="$(grep '^record:submittedcancel|case=SCC1|setupError=' "$out_f" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "SCC1: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out_f]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "SCC1: the driver exited $status before the scenario's assertion" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  grep -qx 'submitted-cancel-contract driver' "$out_f" ||
    setup_error "SCC1: the driver did not print its baseline header" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  [ -s "$err_f" ] && fail "SCC1 wrote to stderr" \
    "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"

  local body
  select_record SCC1 body "$out_f"
  local -a fields=(FailureVoice StartA GateWaitA CancelA CancelWorkerA CancelTokenA GateWaitAfterA DrainA DrainWorkerA DrainTokenA RepeatCancelA RepeatDrainA Take1A Take2A LateOpRunsA SlotWcA CancelB DrainB RepeatCancelB RepeatDrainB Take1B Take2B OpRunsB StartC WitnessC EarlyC CancelC DrainC Take1C Take2C SendC LaterC RouteC JoinC)
  record_is "$body" "${fields[@]}" ||
    setup_error "SCC1: the record is not the fixture's shape: [${body}]"
  local k
  for k in GateWaitA CancelWorkerA GateWaitAfterA DrainWorkerA LateOpRunsA SlotWcA OpRunsB; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" FailureVoice none "SCC1 failure voice"
  assert_eq_val "$body" StartA ok "SCC1 pending op start"
  assert_eq_val "$body" GateWaitA 1 "SCC1 gate waiter registered before cancel"
  assert_eq_val "$body" CancelA ok "SCC1 cancel pending op"
  assert_eq_val "$body" CancelWorkerA 0 "SCC1 cancel worker"
  assert_eq_val "$body" CancelTokenA yes "SCC1 cancel executor token match"
  assert_eq_val "$body" GateWaitAfterA 0 "SCC1 gate waiter withdrawn by cancellation"
  assert_eq_val "$body" DrainA ok "SCC1 drain after cancel"
  assert_eq_val "$body" DrainWorkerA 0 "SCC1 drain worker"
  assert_eq_val "$body" DrainTokenA yes "SCC1 drain executor token match"
  assert_eq_val "$body" RepeatCancelA ok "SCC1 repeated cancel"
  assert_eq_val "$body" RepeatDrainA ok "SCC1 repeated drain"
  assert_eq_val "$body" Take1A some:99 "SCC1 first take receives cancellation value"
  assert_eq_val "$body" Take2A none "SCC1 second take is empty"
  assert_eq_val "$body" LateOpRunsA 0 "SCC1 late gate resolution runs no op body"
  assert_eq_val "$body" SlotWcA 0 "SCC1 slot waiter count after cancellation"
  assert_eq_val "$body" CancelB ok "SCC1 cancel after completion"
  assert_eq_val "$body" DrainB ok "SCC1 drain after completion"
  assert_eq_val "$body" RepeatCancelB ok "SCC1 repeated cancel after completion"
  assert_eq_val "$body" RepeatDrainB ok "SCC1 repeated drain after completion"
  assert_eq_val "$body" Take1B some:7 "SCC1 completed value wins over cancel"
  assert_eq_val "$body" Take2B none "SCC1 completed value consumed once"
  assert_eq_val "$body" OpRunsB 1 "SCC1 completed op ran once"
  assert_eq_val "$body" StartC ok "SCC1 readEvent start"
  assert_eq_val "$body" WitnessC yes "SCC1 read-step witness fired"
  assert_eq_val "$body" EarlyC no "SCC1 pending read did not settle early"
  assert_eq_val "$body" CancelC ok "SCC1 cancel pending readEvent"
  assert_eq_val "$body" DrainC ok "SCC1 drain canceled readEvent"
  assert_eq_val "$body" Take1C some:cancelled "SCC1 take receives cancelled value"
  assert_eq_val "$body" Take2C none "SCC1 take after cancellation is empty"
  assert_eq_val "$body" SendC ok "SCC1 trigger byte sent"
  assert_eq_val "$body" LaterC readable:1 "SCC1 later direct read sees the peer byte"
  assert_eq_val "$body" RouteC ok "SCC1 route body returned ok"
  assert_eq_val "$body" JoinC ok "SCC1 stop and carrier join"

  local peer_connected peer_triggered peer_sent peer_eof
  peer_field peer_connected connected "$peer_rec"
  peer_field peer_triggered triggered "$peer_rec"
  peer_field peer_sent sent "$peer_rec"
  peer_field peer_eof eof "$peer_rec"
  [ "$peer_connected" = 1 ] || fail "the peer did not connect" \
    "peer record=[$(cat "$peer_rec")]"
  [ "$peer_triggered" = 1 ] || fail "the peer did not receive the trigger byte" \
    "peer record=[$(cat "$peer_rec")]"
  [ "$peer_sent" = 1 ] || fail "the peer did not send the later byte" \
    "peer record=[$(cat "$peer_rec")]"
  [ "$peer_eof" = 1 ] || fail "the loopback connection did not close" \
    "peer record=[$(cat "$peer_rec")]"

  printf '%s ok: %s\n' "$scenario" "$(grep '^record:submittedcancel|case=SCC1|' "$out_f" | head -n 1)"
}

# --- SCC2 — mailbox owner await and parked selectOwner waiter settlement ——————————————————————————

run_scc2() {
  build_driver
  local out_f="$tmp/scc2.out" err_f="$tmp/scc2.err" status=0
  timeout -k 5 "$watchdog_seconds" "$tmp/submittedCancel" SCC2 >"$out_f" 2>"$err_f" || status=$?

  if [ "$status" -eq 124 ]; then
    setup_error "SCC2: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  local marker
  marker="$(grep '^record:submittedcancel|case=SCC2|setupError=' "$out_f" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "SCC2: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out_f]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "SCC2: the driver exited $status before the scenario's assertion" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  grep -qx 'submitted-cancel-contract driver' "$out_f" ||
    setup_error "SCC2: the driver did not print its baseline header" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  [ -s "$err_f" ] && fail "SCC2 wrote to stderr" \
    "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"

  local body
  select_record SCC2 body "$out_f"
  local -a fields=(FailureVoice Join OwnerWorker OwnerTokenSame PreArmedA CancelA CancelWorkerA CancelTokenA DrainA DrainWorkerA DrainTokenA RepeatCancelA RepeatDrainA Take1A Take2A OfferControlA OfferDataA TurnControlA TurnDataA TurnPhaseA WakeRefusedA PostAwaitA PostOfferA PostTurnA PreArmedB PreWcB PrePendB PreContB CancelB DrainB PostPendB PostWcB WinnerB ContB ContWorkerB ContTokenB TakeB SpentRefusalB RepeatCancelB RepeatDrainB ContAfterB OfferDataB TurnDataB)
  record_is "$body" "${fields[@]}" ||
    setup_error "SCC2: the record is not the fixture's shape: [${body}]"
  local k
  for k in OwnerWorker CancelWorkerA DrainWorkerA TurnControlA TurnDataA WakeRefusedA PostTurnA PreWcB PrePendB PreContB PostPendB PostWcB ContB ContWorkerB ContAfterB TurnDataB; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" FailureVoice none "SCC2 failure voice"
  assert_eq_val "$body" Join ok "SCC2 carrier join"
  assert_eq_val "$body" OwnerWorker 0 "SCC2 owner worker"
  assert_eq_val "$body" OwnerTokenSame yes "SCC2 owner token match"
  assert_eq_val "$body" PreArmedA yes "SCC2 mailbox owner armed before cancel"
  assert_eq_val "$body" CancelA ok "SCC2 cancel mailbox await"
  assert_eq_val "$body" CancelWorkerA 0 "SCC2 cancel worker"
  assert_eq_val "$body" CancelTokenA yes "SCC2 cancel token match"
  assert_eq_val "$body" DrainA ok "SCC2 drain after cancel"
  assert_eq_val "$body" DrainWorkerA 0 "SCC2 drain worker"
  assert_eq_val "$body" DrainTokenA yes "SCC2 drain token match"
  assert_eq_val "$body" RepeatCancelA ok "SCC2 repeated cancel"
  assert_eq_val "$body" RepeatDrainA ok "SCC2 repeated drain"
  assert_eq_val "$body" Take1A some:sealed "SCC2 take receives sealed value"
  assert_eq_val "$body" Take2A none "SCC2 second take empty"
  assert_eq_val "$body" OfferControlA accepted "SCC2 control offer accepted"
  assert_eq_val "$body" OfferDataA accepted "SCC2 data offer accepted"
  assert_eq_val "$body" TurnControlA 303 "SCC2 control item drained"
  assert_eq_val "$body" TurnDataA 404 "SCC2 data item drained"
  assert_eq_val "$body" TurnPhaseA open "SCC2 queue phase open"
  assert_eq_val "$body" WakeRefusedA 0 "SCC2 no refused owner wake"
  assert_eq_val "$body" PostAwaitA work "SCC2 fresh owner await sees work"
  assert_eq_val "$body" PostOfferA accepted "SCC2 later data offer accepted"
  assert_eq_val "$body" PostTurnA 606 "SCC2 later data drained"
  assert_eq_val "$body" PreArmedB yes "SCC2 mailbox B owner armed"
  assert_eq_val "$body" PreWcB 1 "SCC2 parked select submitted waiter"
  assert_eq_val "$body" PrePendB 1 "SCC2 parked select timer pending"
  assert_eq_val "$body" PreContB 0 "SCC2 select continuation not yet run"
  assert_eq_val "$body" CancelB ok "SCC2 cancel parked select submitted slot"
  assert_eq_val "$body" DrainB ok "SCC2 drain after cancel"
  assert_eq_val "$body" PostPendB 0 "SCC2 timer withdrawn after winner"
  assert_eq_val "$body" PostWcB 0 "SCC2 submitted waiter withdrawn after winner"
  assert_eq_val "$body" WinnerB ok:ready:sealed "SCC2 select winner cancellation value"
  assert_eq_val "$body" ContB 1 "SCC2 select continuation count"
  assert_eq_val "$body" ContWorkerB 0 "SCC2 select continuation worker"
  assert_eq_val "$body" ContTokenB yes "SCC2 select continuation token match"
  assert_eq_val "$body" TakeB none "SCC2 consumed slot taken once"
  assert_eq_val "$body" SpentRefusalB err:spentSubmitted:selectOwner "SCC2 spent slot refused"
  assert_eq_val "$body" RepeatCancelB ok "SCC2 repeated cancel after win"
  assert_eq_val "$body" RepeatDrainB ok "SCC2 repeated drain after win"
  assert_eq_val "$body" ContAfterB 1 "SCC2 continuation unchanged after repeat"
  assert_eq_val "$body" OfferDataB accepted "SCC2 data item offered"
  assert_eq_val "$body" TurnDataB 505 "SCC2 data item drained"

  printf '%s ok: %s\n' "$scenario" "$(grep '^record:submittedcancel|case=SCC2|' "$out_f" | head -n 1)"
}

# --- SCC3 — typed owner-lane refusals for all three operations ————————————————————————————————————

run_scc3() {
  build_driver
  local out_f="$tmp/scc3.out" err_f="$tmp/scc3.err" status=0
  timeout -k 5 "$watchdog_seconds" "$tmp/submittedCancel" SCC3 >"$out_f" 2>"$err_f" || status=$?

  if [ "$status" -eq 124 ]; then
    setup_error "SCC3: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  local marker
  marker="$(grep '^record:submittedcancel|case=SCC3|setupError=' "$out_f" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "SCC3: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out_f]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "SCC3: the driver exited $status before the scenario's assertion" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  grep -qx 'submitted-cancel-contract driver' "$out_f" ||
    setup_error "SCC3: the driver did not print its baseline header" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  [ -s "$err_f" ] && fail "SCC3 wrote to stderr" \
    "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"

  local body
  select_record SCC3 body "$out_f"
  local -a fields=(FailureVoice Join OwnerWorker OwnerTokenSame UnboundCancel UnboundDrain UnboundCancelAndDrain NoLaneCancel NoLaneDrain NoLaneCancelAndDrain MismatchCancel MismatchDrain MismatchCancelAndDrain NoRouteCancel NoRouteDrain NoRouteCancelAndDrain WrongCancel WrongDrain WrongCancelAndDrain ForeignCancel ForeignDrain ForeignCancelAndDrain SynthWc WrongWc ForeignWc RefusalPending RefusalExtraOk SynthTakeBefore WrongOwnerCancel WrongOwnerDrain WrongOwnerTake ForeignTake CtlCancel CtlDrain CtlTake)
  record_is "$body" "${fields[@]}" ||
    setup_error "SCC3: the record is not the fixture's shape: [${body}]"
  local k
  for k in OwnerWorker SynthWc WrongWc ForeignWc RefusalPending RefusalExtraOk; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" FailureVoice none "SCC3 failure voice"
  assert_eq_val "$body" Join ok "SCC3 carrier join"
  assert_eq_val "$body" OwnerWorker 0 "SCC3 owner worker"
  assert_eq_val "$body" OwnerTokenSame yes "SCC3 owner token match"
  assert_eq_val "$body" UnboundCancel err:noOwnerCapability:Submitted.cancel "SCC3 unbound cancel refusal"
  assert_eq_val "$body" UnboundDrain err:noOwnerCapability:Submitted.drain "SCC3 unbound drain refusal"
  assert_eq_val "$body" UnboundCancelAndDrain err:noOwnerCapability:Submitted.cancelAndDrain "SCC3 unbound cancelAndDrain refusal"
  assert_eq_val "$body" NoLaneCancel err:noLaneIdentity:Submitted.cancel "SCC3 no-lane cancel refusal"
  assert_eq_val "$body" NoLaneDrain err:noLaneIdentity:Submitted.drain "SCC3 no-lane drain refusal"
  assert_eq_val "$body" NoLaneCancelAndDrain err:noLaneIdentity:Submitted.cancelAndDrain "SCC3 no-lane cancelAndDrain refusal"
  assert_eq_val "$body" MismatchCancel err:ownerCapabilityMismatch:Submitted.cancel:0 "SCC3 mismatch cancel refusal"
  assert_eq_val "$body" MismatchDrain err:ownerCapabilityMismatch:Submitted.drain:0 "SCC3 mismatch drain refusal"
  assert_eq_val "$body" MismatchCancelAndDrain err:ownerCapabilityMismatch:Submitted.cancelAndDrain:0 "SCC3 mismatch cancelAndDrain refusal"
  assert_eq_val "$body" NoRouteCancel err:noOwnerRoute:Submitted.cancel "SCC3 no-route cancel refusal"
  assert_eq_val "$body" NoRouteDrain err:noOwnerRoute:Submitted.drain "SCC3 no-route drain refusal"
  assert_eq_val "$body" NoRouteCancelAndDrain err:noOwnerRoute:Submitted.cancelAndDrain "SCC3 no-route cancelAndDrain refusal"
  assert_eq_val "$body" WrongCancel err:wrongLane:Submitted.cancel:1:0 "SCC3 wrong-lane cancel refusal"
  assert_eq_val "$body" WrongDrain err:wrongLane:Submitted.drain:1:0 "SCC3 wrong-lane drain refusal"
  assert_eq_val "$body" WrongCancelAndDrain err:wrongLane:Submitted.cancelAndDrain:1:0 "SCC3 wrong-lane cancelAndDrain refusal"
  assert_eq_val "$body" ForeignCancel err:foreignSubmitted:Submitted.cancel:0:0 "SCC3 foreign cancel refusal"
  assert_eq_val "$body" ForeignDrain err:foreignSubmitted:Submitted.drain:0:0 "SCC3 foreign drain refusal"
  assert_eq_val "$body" ForeignCancelAndDrain err:foreignSubmitted:Submitted.cancelAndDrain:0:0 "SCC3 foreign cancelAndDrain refusal"
  assert_eq_val "$body" SynthWc 0 "SCC3 synthetic slot waiter count"
  assert_eq_val "$body" WrongWc 0 "SCC3 wrong-lane slot waiter count"
  assert_eq_val "$body" ForeignWc 0 "SCC3 foreign slot waiter count"
  assert_eq_val "$body" RefusalPending 0 "SCC3 no timer armed by refusals"
  assert_eq_val "$body" RefusalExtraOk 0 "SCC3 no refusal returned ok"
  assert_eq_val "$body" SynthTakeBefore none "SCC3 synth slot still pending"
  assert_eq_val "$body" WrongOwnerCancel ok "SCC3 owner cleanup cancel of wrong-lane slot"
  assert_eq_val "$body" WrongOwnerDrain ok "SCC3 owner cleanup drain of wrong-lane slot"
  assert_eq_val "$body" WrongOwnerTake some:77 "SCC3 owner cleanup take"
  assert_eq_val "$body" ForeignTake some:5 "SCC3 foreign slot value retained"
  assert_eq_val "$body" CtlCancel ok "SCC3 affirmative control cancel"
  assert_eq_val "$body" CtlDrain ok "SCC3 affirmative control drain"
  assert_eq_val "$body" CtlTake some:55 "SCC3 affirmative control take"

  printf '%s ok: %s\n' "$scenario" "$(grep '^record:submittedcancel|case=SCC3|' "$out_f" | head -n 1)"
}

# --- SCC4 — selectOwner composition plus explicit losing/canceled arm cleanup ——————————————————————

run_scc4() {
  build_driver
  local out_f="$tmp/scc4.out" err_f="$tmp/scc4.err" status=0
  timeout -k 5 "$watchdog_seconds" "$tmp/submittedCancel" SCC4 >"$out_f" 2>"$err_f" || status=$?

  if [ "$status" -eq 124 ]; then
    setup_error "SCC4: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  local marker
  marker="$(grep '^record:submittedcancel|case=SCC4|setupError=' "$out_f" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "SCC4: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out_f]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "SCC4: the driver exited $status before the scenario's assertion" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]" \
      "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"
  fi
  grep -qx 'submitted-cancel-contract driver' "$out_f" ||
    setup_error "SCC4: the driver did not print its baseline header" \
      "output=[$(tr '\n' ' ' <"$out_f" | cut -c1-800)]"
  [ -s "$err_f" ] && fail "SCC4 wrote to stderr" \
    "stderr=[$(tr '\n' ' ' <"$err_f" | cut -c1-800)]"

  local body
  select_record SCC4 body "$out_f"
  local -a fields=(FailureVoice aGateWaitBefore aPreWc aPrePend aWinner aCont aPendPost aWcPost aTakePending aCancelAndDrain aCleanWorker aCleanTokenSame aGateWaitAfter aTakeAfterCancel aTakeAgain aLateOpRuns aContAfter bWinner bCont bPendPost bWcPost bTakeAfterWin bCancelAfterWin bDrainAfterWin bContAfter bSpentRefusal bTakeAfterCancel cGateWaitBefore cPreWc cPrePend cPreCont cCancelValue cCont cPostWc cPostPend cTakePending cCancel cDrain cGateWaitAfter cTakeAfter cTakeAgain cLateOpRuns cContAfter)
  record_is "$body" "${fields[@]}" ||
    setup_error "SCC4: the record is not the fixture's shape: [${body}]"
  local k
  for k in aGateWaitBefore aPreWc aPrePend aCont aPendPost aWcPost aCleanWorker aGateWaitAfter aLateOpRuns aContAfter bCont bPendPost bWcPost bContAfter cGateWaitBefore cPreWc cPrePend cPreCont cCont cPostWc cPostPend cGateWaitAfter cLateOpRuns cContAfter; do
    require_nat_field "$body" "$k"
  done
  detector_control "$body" "${fields[@]}"

  assert_eq_val "$body" FailureVoice none "SCC4 failure voice"
  assert_eq_val "$body" aGateWaitBefore 1 "SCC4 pending op gate waiter before select"
  assert_eq_val "$body" aPreWc 1 "SCC4 submitted waiter before advance"
  assert_eq_val "$body" aPrePend 2 "SCC4 timer and deadline pending before advance"
  assert_eq_val "$body" aWinner ok:timer "SCC4 timer wins"
  assert_eq_val "$body" aCont 1 "SCC4 select continuation count"
  assert_eq_val "$body" aPendPost 0 "SCC4 losing deadline withdrawn"
  assert_eq_val "$body" aWcPost 0 "SCC4 losing submitted waiter withdrawn"
  assert_eq_val "$body" aTakePending none "SCC4 losing slot still pending"
  assert_eq_val "$body" aCancelAndDrain ok "SCC4 explicit cancelAndDrain on losing arm"
  assert_eq_val "$body" aCleanWorker 0 "SCC4 cleanup worker"
  assert_eq_val "$body" aCleanTokenSame yes "SCC4 cleanup token match"
  assert_eq_val "$body" aGateWaitAfter 0 "SCC4 cleanup withdraws op gate waiter"
  assert_eq_val "$body" aTakeAfterCancel some:66 "SCC4 cleanup retains cancellation value"
  assert_eq_val "$body" aTakeAgain none "SCC4 cleanup value taken once"
  assert_eq_val "$body" aLateOpRuns 0 "SCC4 late op gate resolution runs nothing"
  assert_eq_val "$body" aContAfter 1 "SCC4 continuation unchanged after cleanup"
  assert_eq_val "$body" bWinner ok:submitted:11 "SCC4 completed submitted arm wins"
  assert_eq_val "$body" bCont 1 "SCC4 submitted winner continuation count"
  assert_eq_val "$body" bPendPost 0 "SCC4 pending arms withdrawn"
  assert_eq_val "$body" bWcPost 0 "SCC4 submitted waiter withdrawn"
  assert_eq_val "$body" bTakeAfterWin none "SCC4 winner consumed value"
  assert_eq_val "$body" bCancelAfterWin ok "SCC4 cancel after win is inert"
  assert_eq_val "$body" bDrainAfterWin ok "SCC4 drain after win is inert"
  assert_eq_val "$body" bContAfter 1 "SCC4 continuation unchanged after cancel/drain"
  assert_eq_val "$body" bSpentRefusal err:spentSubmitted:selectOwner "SCC4 spent slot refusal"
  assert_eq_val "$body" bTakeAfterCancel none "SCC4 no value after win cancellation"
  assert_eq_val "$body" cGateWaitBefore 1 "SCC4 C pending op gate waiter"
  assert_eq_val "$body" cPreWc 1 "SCC4 C submitted waiter"
  assert_eq_val "$body" cPrePend 1 "SCC4 C timer pending"
  assert_eq_val "$body" cPreCont 0 "SCC4 C select continuation not yet run"
  assert_eq_val "$body" cCancelValue cancelled "SCC4 canceled selecting task value"
  assert_eq_val "$body" cCont 0 "SCC4 canceled select runs no continuation"
  assert_eq_val "$body" cPostWc 0 "SCC4 canceled select withdraws submitted waiter"
  assert_eq_val "$body" cPostPend 0 "SCC4 canceled select withdraws timer"
  assert_eq_val "$body" cTakePending none "SCC4 canceled select leaves slot pending"
  assert_eq_val "$body" cCancel ok "SCC4 explicit cancel of pending slot"
  assert_eq_val "$body" cDrain ok "SCC4 explicit drain of pending slot"
  assert_eq_val "$body" cGateWaitAfter 0 "SCC4 cancel withdraws op gate waiter"
  assert_eq_val "$body" cTakeAfter some:88 "SCC4 explicit cancel retains cancellation value"
  assert_eq_val "$body" cTakeAgain none "SCC4 explicit cancel value taken once"
  assert_eq_val "$body" cLateOpRuns 0 "SCC4 late op gate resolution runs nothing"
  assert_eq_val "$body" cContAfter 0 "SCC4 canceled select continuation stays zero"

  printf '%s ok: %s\n' "$scenario" "$(grep '^record:submittedcancel|case=SCC4|' "$out_f" | head -n 1)"
}

case "$scenario" in
SCC1) run_scc1 ;;
SCC2) run_scc2 ;;
SCC3) run_scc3 ;;
SCC4) run_scc4 ;;
SCC5) run_scc5 ;;
SCC6) run_scc6 ;;
esac

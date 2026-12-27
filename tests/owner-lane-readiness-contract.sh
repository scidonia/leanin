#!/usr/bin/env bash
#
# The owner-lane readiness contract: OLR1–OLR13 over the public PinnedConnReadiness /
# PinnedConn.observeReadiness / PinnedConn.readinessAsync boundary plus existing public receive,
# readiness and composition surfaces. See tests/owner-lane-readiness-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/owner-lane-readiness-contract.sh OLR1
#   ...
#   nix develop -c bash tests/owner-lane-readiness-contract.sh OLR13
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds
#   1  the selected scenario's own Then failed from the record's named fields, peer bytes,
#      refusal text/constructor, counts, source anchors or docs/pins detector
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure,
#      missing baseline header, missing/repeated/malformed record or field, non-decimal Nat,
#      parser self-control failure, missing peer record, setup failure marker, external watchdog
#      expiry, missing required tracked file for the docs/pins detector

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog_seconds="${LEANIN_OWNER_LANE_READINESS_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_OWNER_LANE_READINESS_BUILD_WATCHDOG:-1800}"

case "$scenario" in
OLR1 | OLR2 | OLR3 | OLR4 | OLR5 | OLR6 | OLR7 | OLR8 | OLR9 | OLR10 | OLR11 | OLR12 | OLR13) ;;
*)
  printf 'setup error: usage: %s OLR1|OLR2|OLR3|OLR4|OLR5|OLR6|OLR7|OLR8|OLR9|OLR10|OLR11|OLR12|OLR13\n' "$0" >&2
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

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ]; then
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading -------------------------------------------------------------------------------

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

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

is_lower_hex() {
  case "$1" in
  '' | *[!0-9a-f]*) return 1 ;;
  *) return 0 ;;
  esac
}

hex_len_ok() {
  local hex="$1" len="$2"
  is_decimal "$len" || return 1
  [ "$((10#$len))" -gt 0 ] || return 1
  is_lower_hex "$hex" || return 1
  [ "${#hex}" -eq $((2 * 10#$len)) ]
}

require_nat_field() {
  local rec="$1" key="$2" v
  must_field v "$key" "$rec"
  if ! is_decimal "$v"; then
    setup_error "${scenario}: field ${key}=${v} is not a decimal Nat" "record=[${rec}]"
  fi
}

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
  if ! is_lower_hex 0a2b || is_lower_hex 0A2B || is_lower_hex zz || is_lower_hex ""; then
    setup_error "detector control: hex predicate failed its positive or negative control"
  fi
  if ! hex_len_ok 0a2b 2 || hex_len_ok 0a2b 3 || hex_len_ok 0a2 2 || hex_len_ok 0A2B 2; then
    setup_error "detector control: hex-length predicate failed its positive or negative control"
  fi
}

assert_eq_val() {
  local rec="$1" key="$2" want="$3" what="$4" got
  must_field got "$key" "$rec"
  [ "$got" = "$want" ] || fail "${what}: ${key}=${got}, expected ${want}" "record=[${rec}]"
}

assert_prefix() {
  local rec="$1" key="$2" prefix="$3" what="$4" v
  must_field v "$key" "$rec"
  case "$v" in
  "$prefix"*) : ;;
  *) fail "${what}: ${key}=${v} does not start with ${prefix}" "record=[${rec}]" ;;
  esac
}

assert_contains() {
  local rec="$1" key="$2" needle="$3" what="$4" v
  must_field v "$key" "$rec"
  case "$v" in
  *"$needle"*) : ;;
  *) fail "${what}: ${key}=${v} does not contain ${needle}" "record=[${rec}]" ;;
  esac
}

check_hex_len() {
  local rec="$1" hex_key="$2" len_key="$3" what="$4" hex len
  must_field hex "$hex_key" "$rec"
  must_field len "$len_key" "$rec"
  is_decimal "$len" || setup_error "${what}: ${len_key}=${len} is not decimal" "record=[${rec}]"
  [ "$((10#$len))" -gt 0 ] || fail "${what}: ${len_key}=0 has no hex payload" "record=[${rec}]"
  is_lower_hex "$hex" || fail "${what}: ${hex_key}=${hex} is not lowercase hex" "record=[${rec}]"
  [ "${#hex}" -eq $((2 * 10#$len)) ] ||
    fail "${what}: ${hex_key} has ${#hex} hex chars, expected $((2 * 10#$len)) for ${len_key}=${len}" "record=[${rec}]"
}

peer_field() {
  local var="$1" key="$2" val
  [ -s "$tmp/peer-record" ] || setup_error "${scenario}: the peer wrote no record" "peer log: $(tail -n 20 "$tmp/peer.log" 2>/dev/null || true)"
  if ! val="$(field "$key" "$(tr -d '\r\n' <"$tmp/peer-record")")"; then
    setup_error "${scenario}: peer field ${key} is missing, repeated or empty" "peer record=[$(cat "$tmp/peer-record")]"
  fi
  printf -v "$var" '%s' "$val"
}

assert_bool() {
  local rec="$1" key="$2" want="$3" what="$4" v
  must_field v "$key" "$rec"
  case "$v" in
  yes | no) : ;;
  *) setup_error "${what}: ${key}=${v} is not yes/no" "record=[${rec}]" ;;
  esac
  [ "$v" = "$want" ] || fail "${what}: ${key}=${v}, expected ${want}" "record=[${rec}]"
}

assert_R_ok_flags_false() {
  local rec="$1" p="$2" what="$3"
  assert_eq_val "$rec" "${p}Kind" ok "${what} kind"
  assert_bool "$rec" "${p}HalfClosed" no "${what} halfClosed"
  assert_bool "$rec" "${p}Reset" no "${what} reset"
  assert_bool "$rec" "${p}Closed" no "${what} closed"
  assert_bool "$rec" "${p}WriteShutdown" no "${what} writeShutdown"
}

assert_R_idle() {
  local rec="$1" p="$2" what="$3"
  assert_R_ok_flags_false "$rec" "$p" "$what"
  assert_bool "$rec" "${p}Readable" no "${what} readable"
  assert_eq_val "$rec" "${p}Pending" 0 "${what} pending"
}

assert_R_readable() {
  local rec="$1" p="$2" sentLenKey="$3" what="$4" pend
  assert_R_ok_flags_false "$rec" "$p" "$what"
  assert_bool "$rec" "${p}Readable" yes "${what} readable"
  require_nat_field "$rec" "${p}Pending"
  must_field pend "${p}Pending" "$rec"
  [ "$pend" -gt 0 ] || fail "${what}: ${p}Pending=0 is not positive" "record=[${rec}]"
  [ "$pend" -le "$sentLenKey" ] || fail "${what}: ${p}Pending=${pend} exceeds sentLen=${sentLenKey}" "record=[${rec}]"
}

assert_B_none() {
  local rec="$1" p="$2" sentHex="$3" sentLen="$4" what="$5"
  check_hex_len "$rec" "${p}Hex" "${p}Len" "${what} bytes"
  assert_eq_val "$rec" "${p}ErrKind" none "${what} no error"
  assert_eq_val "$rec" "${p}Hex" "$sentHex" "${what} hex matches peer"
  assert_eq_val "$rec" "${p}Len" "$sentLen" "${what} len matches peer"
}

assert_S_false() {
  local rec="$1" p="$2" what="$3"
  assert_bool "$rec" "${p}Closed" no "${what} closed"
  assert_bool "$rec" "${p}WriteShutdown" no "${what} writeShutdown"
  assert_bool "$rec" "${p}PeerClosed" no "${what} peerClosed"
  assert_bool "$rec" "${p}PeerReset" no "${what} peerReset"
}

# --- peer fixture ---------------------------------------------------------------------------------

write_peer() {
  cat >"$tmp/peer.py" <<'PY'
import os
import socket
import struct
import sys
import time

scenario, portfile, recfile, workdir = sys.argv[1:5]
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(32)
with open(portfile, "w") as f:
    f.write(str(srv.getsockname()[1]) + "\n")


def wait_file(name):
    path = os.path.join(workdir, name)
    while not os.path.exists(path):
        time.sleep(0.01)


def read_port(name):
    path = os.path.join(workdir, name)
    while not os.path.exists(path):
        time.sleep(0.01)
    for line in open(path):
        line = line.strip()
        if line:
            # "127.0.0.1:PORT" or "[::1]:PORT"
            return int(line.rsplit(":", 1)[1])
    raise RuntimeError("no port in " + name)


def write_rec(fields):
    with open(recfile, "w") as f:
        f.write("|".join(fields) + "\n")


def recv_all(sock):
    out = b""
    try:
        while True:
            b = sock.recv(4096)
            if not b:
                break
            out += b
    except OSError:
        pass
    return out


def recv_until_eof(sock):
    recv_all(sock)
    try:
        sock.close()
    except OSError:
        pass


def accept():
    c, _ = srv.accept()
    return c


def reset_close(c):
    c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    c.close()


def sent_fields(prefix, payload):
    if prefix == "":
        return [f"sentHex={payload.hex()}", f"sentLen={len(payload)}"]
    return [f"{prefix}SentHex={payload.hex()}", f"{prefix}SentLen={len(payload)}"]


if scenario == "OLR1":
    c = accept()
    wait_file("send_go")
    payload = b"OLR1-\x00\xff\x80-data"
    c.sendall(payload)
    write_rec(sent_fields("", payload) + ["action=send"])
    recv_until_eof(c)

elif scenario == "OLR2":
    c = accept()
    wait_file("send_go")
    payload = b"OLR2-arrive"
    c.sendall(payload)
    write_rec(sent_fields("", payload))
    recv_until_eof(c)

elif scenario == "OLR3":
    payload = b"OLR3-half-close-data"
    c1 = accept()
    c1.sendall(payload)
    c1.shutdown(socket.SHUT_WR)
    reply = recv_all(c1)
    recv_until_eof(c1)
    payload2 = b"OLR3-data-only"
    c2 = accept()
    c2.sendall(payload2)
    recv_until_eof(c2)
    write_rec(sent_fields("", payload) + [f"replyHex={reply.hex()}", f"replyLen={len(reply)}"]
              + sent_fields("c", payload2) + ["halfClose=1", "dataOnly=1"])

elif scenario == "OLR4":
    c1 = accept()
    wait_file("reset_arm")
    reset_close(c1)
    payload = b"OLR4-clean-half-close"
    c2 = accept()
    c2.sendall(payload)
    c2.shutdown(socket.SHUT_WR)
    fields = ["reset=1"] + sent_fields("clean", payload) + ["cleanHalfClose=1"]
    recv_until_eof(c2)
    write_rec(fields)

elif scenario == "OLR5":
    fields = []
    c1 = accept()
    wait_file("a_go")
    recv_all(c1)
    fields.append("eof1=1")
    payload = b"OLR5-after-shutdown"
    c1.sendall(payload)
    c1.shutdown(socket.SHUT_WR)
    fields += sent_fields("a", payload) + ["aHalfClose=1"]
    recv_until_eof(c1)
    c2 = accept()
    recv_until_eof(c2)
    fields.append("closedPeer=1")
    c3 = accept()
    recv_until_eof(c3)
    fields.append("cClosed=1")
    c4 = accept()
    recv_until_eof(c4)
    fields.append("dPeer=1")
    write_rec(fields)

elif scenario == "OLR6":
    tags = ["recv", "recvq", "withq", "withp", "async", "ev", "part", "stop", "cancel", "close"]
    fields = []
    for tag in tags:
        c = accept()
        payload = f"OLR6-{tag}-payload".encode()
        c.sendall(payload)
        try:
            c.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        fields += sent_fields(tag, payload) + [f"{tag}HalfClose=1"]
        recv_until_eof(c)
    write_rec(fields)

elif scenario == "OLR7":
    fields = []
    for tag, send in [("deliver", True), ("timeout", True), ("timeoutCtrl", False),
                      ("timeoutSubmit", True), ("timeoutSubmitCtrl", False),
                      ("registered", True)]:
        c = accept()
        if send:
            payload = f"OLR7-{tag}-data".encode()
            c.sendall(payload)
            c.shutdown(socket.SHUT_WR)
            fields += sent_fields(tag, payload) + [f"{tag}HalfClose=1"]
        recv_until_eof(c)
    for tag in ["lrWith", "lrAsync"]:
        port = read_port(f"{tag}_port")
        c = socket.create_connection(("127.0.0.1", port))
        payload = f"OLR7-{tag}-data".encode()
        c.sendall(payload)
        c.shutdown(socket.SHUT_WR)
        recv_until_eof(c)
        fields += sent_fields(tag, payload) + [f"{tag}HalfClose=1"]
    write_rec(fields)

elif scenario == "OLR8":
    fields = []
    cA = accept()
    wait_file("a_go")
    payload = b"OLR8-a-data"
    cA.sendall(payload)
    fields += sent_fields("a", payload)
    recv_until_eof(cA)
    cB = accept()
    wait_file("b_go")
    payload = b"OLR8-b-data"
    cB.sendall(payload)
    fields += sent_fields("b", payload)
    recv_until_eof(cB)
    cC = accept()
    payload = b"OLR8-c-data"
    cC.sendall(payload)
    fields += sent_fields("c", payload)
    recv_until_eof(cC)
    write_rec(fields)

elif scenario == "OLR9":
    c = accept()
    wait_file("send_go")
    payload = b"OLR9-job-data"
    c.sendall(payload)
    c.shutdown(socket.SHUT_WR)
    fields = sent_fields("", payload) + ["halfClose=1"]
    recv_until_eof(c)
    write_rec(fields)

elif scenario == "OLR10":
    fields = []
    c1 = accept()
    recv_until_eof(c1)
    fields.append("accepted=1")
    c2 = accept()
    wait_file("late_go")
    payload = b"OLR10-late-payload"
    c2.sendall(payload)
    fields += ["late=1", f"latePayload={payload.hex()}"]
    recv_until_eof(c2)
    c3 = accept()
    recv_until_eof(c3)
    fields.append("cPeer=1")
    write_rec(fields)

elif scenario == "OLR11":
    c0 = accept()
    c1 = accept()
    wait_file("owner_go")
    payload = b"OLR11-owner-ok"
    c0.sendall(payload)
    write_rec(sent_fields("", payload))
    recv_until_eof(c0)
    recv_until_eof(c1)

elif scenario == "OLR12":
    fields = []
    cHalf = accept()
    payload = b"OLR12-half"
    cHalf.sendall(payload)
    cHalf.shutdown(socket.SHUT_WR)
    fields += sent_fields("half", payload) + ["halfClose=1"]
    recv_until_eof(cHalf)
    cReset = accept()
    wait_file("reset_arm")
    reset_close(cReset)
    fields.append("reset=1")
    cEv = accept()
    payload = b"OLR12-event"
    cEv.sendall(payload)
    cEv.shutdown(socket.SHUT_WR)
    fields += sent_fields("ev", payload)
    recv_until_eof(cEv)
    cReset2 = accept()
    wait_file("reset2_arm")
    reset_close(cReset2)
    fields.append("reset2=1")
    write_rec(fields)

elif scenario == "OLR13":
    c = accept()
    recv_until_eof(c)
    write_rec(["accepted=1"])
PY
}

start_peer() {
  local id="$1" i
  : >"$tmp/port"
  : >"$tmp/peer.log"
  python3 "$tmp/peer.py" "$id" "$tmp/port" "$tmp/peer-record" "$tmp" >"$tmp/peer.log" 2>&1 &
  peer_pid=$!
  for ((i = 0; i < 400; i++)); do
    [ -s "$tmp/port" ] && break
    kill -0 "$peer_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -s "$tmp/port" ] || setup_error "${id}: the peer did not publish a port" "peer log: $(cat "$tmp/peer.log" 2>/dev/null || true)"
  SELECTED_PORT="$(tr -d '\r\n' <"$tmp/port")"
  is_decimal "$SELECTED_PORT" || setup_error "${id}: peer port is not decimal" "port=[${SELECTED_PORT}]"
}

stop_peer() {
  local i
  if [ -n "$peer_pid" ]; then
    for ((i = 0; i < 250; i++)); do
      kill -0 "$peer_pid" 2>/dev/null || break
      sleep 0.02
    done
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
    peer_pid=""
  fi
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
  [ -f tests/owner-lane-readiness-contract.lean ] ||
    setup_error "tests/owner-lane-readiness-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/OwnerLaneReadiness.c" \
    <tests/owner-lane-readiness-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the owner-lane readiness driver did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/OwnerLaneReadiness.c" ] || setup_error "the owner-lane readiness driver produced no C output"
  bounded_build lake env leanc -o "$tmp/ownerLaneReadiness" "$tmp/OwnerLaneReadiness.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export \
    .lake/build/lib/liblane_handoff_mpsc.a .lake/build/lib/liblane_handoff_spsc.a leanin-core/.lake/build/lib/libsync_core.a \
    .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv >"$tmp/link.log" 2>&1 ||
    setup_error "the owner-lane readiness driver did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/ownerLaneReadiness" ] || setup_error "the owner-lane readiness driver executable was not produced"
  driver_built=1
}

out=""
SELECTED_RECORD=""
SELECTED_PORT=""
run_case() {
  local id="$1" status=0 marker
  build_driver
  write_peer
  start_peer "$id"
  out="$(timeout "$watchdog_seconds" "$tmp/ownerLaneReadiness" "$id" "$SELECTED_PORT" "$tmp" 2>&1)" || status=$?
  stop_peer
  if [ "$status" -eq 124 ]; then
    setup_error "${id}: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$out]" "peer log=[$(cat "$tmp/peer.log" 2>/dev/null || true)]"
  fi
  marker="$(printf '%s\n' "$out" | grep "^record:ownerlanereadiness|case=${id}|setupError=" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "${id}: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${id}: the driver exited $status before the scenario's assertion" "output=[$out]"
  fi
  if ! grep -qx 'owner-lane-readiness-contract driver' <<<"$out"; then
    setup_error "${id}: the driver did not print its baseline header" "output=[$out]"
  fi
}

select_record() {
  local id="$1" var="$2" line
  local -a lines=()
  mapfile -t lines < <(printf '%s\n' "$out" \
    | grep "^record:ownerlanereadiness|case=${id}|" \
    | grep -v -e '|setupError=' -e '|stage=' || true)
  if [ "${#lines[@]}" -ne 1 ]; then
    setup_error "${id}: expected exactly one record:ownerlanereadiness|case=${id}| line, saw ${#lines[@]}" \
      "output=[$out]"
  fi
  line="${lines[0]}"
  case "$line" in
  "record:ownerlanereadiness|case=${id}|"?*) : ;;
  *) setup_error "${id}: the selected line does not carry the record prefix" "line=[$line]" ;;
  esac
  printf -v "$var" '%s' "${line#record:ownerlanereadiness|case=${id}|}"
  SELECTED_RECORD="${line#record:ownerlanereadiness|case=${id}|}"
}

check_fields() {
  local body="$1" what="$2"
  shift 2
  record_is "$body" "$@" || setup_error "${what}: the record is not the fixture's shape: [${body}]"
  detector_control "$body" "$@"
}

# --- scenario assertions ---------------------------------------------------------------------------

check_olr1() {
  local body
  run_case OLR1
  select_record OLR1 body
  local -a fields=(
    exit
    idleKind idleReadable idlePending idleHalfClosed idleReset idleClosed idleWriteShutdown
    arriveKind arriveReadable arrivePending arriveHalfClosed arriveReset arriveClosed arriveWriteShutdown
    obs1Kind obs1Readable obs1Pending obs1HalfClosed obs1Reset obs1Closed obs1WriteShutdown
    obs2Kind obs2Readable obs2Pending obs2HalfClosed obs2Reset obs2Closed obs2WriteShutdown
    recvHex recvLen recvErrKind
    finalKind finalReadable finalPending finalHalfClosed finalReset finalClosed finalWriteShutdown)
  check_fields "$body" OLR1 "${fields[@]}"
  local sentHex sentLen action
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  peer_field action action
  [ "$action" = send ] || setup_error "OLR1: peer action=${action}"
  assert_eq_val "$body" exit done "OLR1 exit"
  assert_R_idle "$body" idle "OLR1 idle"
  assert_R_readable "$body" arrive "$sentLen" "OLR1 arrive"
  assert_R_readable "$body" obs1 "$sentLen" "OLR1 obs1"
  assert_R_readable "$body" obs2 "$sentLen" "OLR1 obs2"
  assert_eq_val "$body" obs1Pending "$(field arrivePending "$body")" "OLR1 obs1 pending unchanged"
  assert_eq_val "$body" obs2Pending "$(field arrivePending "$body")" "OLR1 obs2 pending unchanged"
  assert_B_none "$body" recv "$sentHex" "$sentLen" "OLR1 recv"
  assert_R_idle "$body" final "OLR1 final"
}

check_olr2() {
  local body
  run_case OLR2
  select_record OLR2 body
  local -a fields=(
    exit
    idleKind idleReadable idlePending idleHalfClosed idleReset idleClosed idleWriteShutdown
    firstKind firstReadable firstPending firstHalfClosed firstReset firstClosed firstWriteShutdown
    firstCont secondWinner
    secondKind secondReadable secondPending secondHalfClosed secondReset secondClosed secondWriteShutdown
    secondTake
    recvHex recvLen recvErrKind
    finalKind finalReadable finalPending finalHalfClosed finalReset finalClosed finalWriteShutdown)
  check_fields "$body" OLR2 "${fields[@]}"
  local sentHex sentLen
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  assert_eq_val "$body" exit done "OLR2 exit"
  assert_R_idle "$body" idle "OLR2 idle"
  assert_R_readable "$body" first "$sentLen" "OLR2 first"
  assert_eq_val "$body" firstCont 1 "OLR2 first continuation count"
  assert_eq_val "$body" secondWinner "ok:readiness" "OLR2 second immediate readiness wins over deadline"
  assert_R_readable "$body" second "$sentLen" "OLR2 second"
  assert_eq_val "$body" secondPending "$(field firstPending "$body")" "OLR2 second pending unchanged"
  assert_eq_val "$body" secondTake none "OLR2 submitted result consumed once"
  assert_B_none "$body" recv "$sentHex" "$sentLen" "OLR2 recv"
  assert_R_idle "$body" final "OLR2 final"
}

check_olr3() {
  local body
  run_case OLR3
  select_record OLR3 body
  local -a fields=(
    exit
    firstKind firstReadable firstPending firstHalfClosed firstReset firstClosed firstWriteShutdown
    recvHex recvLen recvErrKind
    halfKind halfReadable halfPending halfHalfClosed halfReset halfClosed halfWriteShutdown
    half2Kind half2Readable half2Pending half2HalfClosed half2Reset half2Closed half2WriteShutdown
    eof1 eof2 sendKind
    cFirstKind cFirstReadable cFirstPending cFirstHalfClosed cFirstReset cFirstClosed cFirstWriteShutdown
    cRecvHex cRecvLen cRecvErrKind
    cPostKind cPostReadable cPostPending cPostHalfClosed cPostReset cPostClosed cPostWriteShutdown)
  check_fields "$body" OLR3 "${fields[@]}"
  local sentHex sentLen replyHex replyLen cSentHex cSentLen halfClose dataOnly
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  peer_field cSentHex cSentHex
  peer_field cSentLen cSentLen
  peer_field replyHex replyHex
  peer_field replyLen replyLen
  peer_field halfClose halfClose
  peer_field dataOnly dataOnly
  assert_eq_val "$body" exit done "OLR3 exit"
  assert_R_readable "$body" first "$sentLen" "OLR3 first"
  assert_B_none "$body" recv "$sentHex" "$sentLen" "OLR3 recv"
  assert_eq_val "$body" halfKind ok "OLR3 half kind"
  assert_bool "$body" halfReadable no "OLR3 half readable"
  assert_eq_val "$body" halfPending 0 "OLR3 half pending"
  assert_bool "$body" halfHalfClosed yes "OLR3 half peerHalfClosed"
  assert_bool "$body" halfReset no "OLR3 half reset"
  assert_bool "$body" halfClosed no "OLR3 half closed"
  assert_bool "$body" halfWriteShutdown no "OLR3 half writeShutdown"
  assert_eq_val "$body" half2Kind ok "OLR3 half2 kind"
  assert_bool "$body" half2Readable no "OLR3 half2 readable"
  assert_eq_val "$body" half2Pending 0 "OLR3 half2 pending"
  assert_bool "$body" half2HalfClosed yes "OLR3 half2 peerHalfClosed"
  assert_bool "$body" half2Reset no "OLR3 half2 reset"
  assert_bool "$body" half2Closed no "OLR3 half2 closed"
  assert_bool "$body" half2WriteShutdown no "OLR3 half2 writeShutdown"
  assert_eq_val "$body" half2Pending "$(field halfPending "$body")" "OLR3 repeated half-close stable pending"
  assert_eq_val "$body" eof1 eof "OLR3 repeated EOF first"
  assert_eq_val "$body" eof2 eof "OLR3 repeated EOF second"
  assert_eq_val "$body" sendKind ok "OLR3 local write after peer half-close"
  local replyHexExpected
  replyHexExpected="$(printf 'OLR3-reply-ok' | od -An -tx1 | tr -d ' \n')"
  assert_eq_val "$body" sendKind ok "OLR3 sendKind"
  [ "$replyHex" = "$replyHexExpected" ] || fail "OLR3 peer replyHex=${replyHex} does not equal driver reply" "expected=${replyHexExpected}"
  [ "$replyLen" = 13 ] || fail "OLR3 peer replyLen=${replyLen}, expected 13"
  assert_R_readable "$body" cFirst "$cSentLen" "OLR3 cFirst"
  assert_B_none "$body" cRecv "$cSentHex" "$cSentLen" "OLR3 cRecv"
  assert_R_idle "$body" cPost "OLR3 data-only control post"
  [ "$halfClose" = 1 ] || setup_error "OLR3: peer halfClose=${halfClose}"
  [ "$dataOnly" = 1 ] || setup_error "OLR3: peer dataOnly=${dataOnly}"
}

check_olr4() {
  local body
  run_case OLR4
  select_record OLR4 body
  local -a fields=(
    exit
    rIdleKind rIdleReadable rIdlePending rIdleHalfClosed rIdleReset rIdleClosed rIdleWriteShutdown
    rAwaitKind rAwaitReadable rAwaitPending rAwaitHalfClosed rAwaitReset rAwaitClosed rAwaitWriteShutdown
    rAfterKind rAfterReadable rAfterPending rAfterHalfClosed rAfterReset rAfterClosed rAfterWriteShutdown
    cAwaitKind cAwaitReadable cAwaitPending cAwaitHalfClosed cAwaitReset cAwaitClosed cAwaitWriteShutdown
    cRecvHex cRecvLen cRecvErrKind
    cAfterKind cAfterReadable cAfterPending cAfterHalfClosed cAfterReset cAfterClosed cAfterWriteShutdown)
  check_fields "$body" OLR4 "${fields[@]}"
  local cleanSentHex cleanSentLen reset cleanHalfClose
  peer_field cleanSentHex cleanSentHex
  peer_field cleanSentLen cleanSentLen
  peer_field reset reset
  peer_field cleanHalfClose cleanHalfClose
  assert_eq_val "$body" exit done "OLR4 exit"
  assert_R_idle "$body" rIdle "OLR4 reset idle"
  assert_eq_val "$body" rAwaitKind ok "OLR4 reset await kind"
  assert_bool "$body" rAwaitReadable no "OLR4 reset await readable"
  assert_eq_val "$body" rAwaitPending 0 "OLR4 reset await pending"
  assert_bool "$body" rAwaitHalfClosed no "OLR4 reset await halfClosed"
  assert_bool "$body" rAwaitReset yes "OLR4 reset peerReset"
  assert_bool "$body" rAwaitClosed no "OLR4 reset await closed"
  assert_bool "$body" rAwaitWriteShutdown no "OLR4 reset await writeShutdown"
  assert_eq_val "$body" rAfterKind ok "OLR4 reset after kind"
  assert_bool "$body" rAfterReadable no "OLR4 reset after readable"
  assert_eq_val "$body" rAfterPending 0 "OLR4 reset after pending"
  assert_bool "$body" rAfterHalfClosed no "OLR4 reset after halfClosed"
  assert_bool "$body" rAfterReset yes "OLR4 reset sticky peerReset"
  assert_bool "$body" rAfterClosed no "OLR4 reset after closed"
  assert_bool "$body" rAfterWriteShutdown no "OLR4 reset after writeShutdown"
  assert_R_readable "$body" cAwait "$cleanSentLen" "OLR4 clean await"
  assert_B_none "$body" cRecv "$cleanSentHex" "$cleanSentLen" "OLR4 clean recv"
  assert_eq_val "$body" cAfterKind ok "OLR4 clean after kind"
  assert_bool "$body" cAfterReadable no "OLR4 clean after readable"
  assert_eq_val "$body" cAfterPending 0 "OLR4 clean after pending"
  assert_bool "$body" cAfterHalfClosed yes "OLR4 clean peerHalfClosed"
  assert_bool "$body" cAfterReset no "OLR4 clean after reset"
  assert_bool "$body" cAfterClosed no "OLR4 clean after closed"
  assert_bool "$body" cAfterWriteShutdown no "OLR4 clean after writeShutdown"
  [ "$reset" = 1 ] || setup_error "OLR4: peer reset=${reset}"
  [ "$cleanHalfClose" = 1 ] || setup_error "OLR4: peer cleanHalfClose=${cleanHalfClose}"
}

check_olr5() {
  local body
  run_case OLR5
  select_record OLR5 body
  local -a fields=(
    exit
    aPreKind aPreReadable aPrePending aPreHalfClosed aPreReset aPreClosed aPreWriteShutdown
    aShut1 aShut2
    aPost1Kind aPost1Readable aPost1Pending aPost1HalfClosed aPost1Reset aPost1Closed aPost1WriteShutdown
    aPost2Kind aPost2Readable aPost2Pending aPost2HalfClosed aPost2Reset aPost2Closed aPost2WriteShutdown
    aAwaitKind aAwaitReadable aAwaitPending aAwaitHalfClosed aAwaitReset aAwaitClosed aAwaitWriteShutdown
    aRecvHex aRecvLen aRecvErrKind aEof
    aFinalKind aFinalReadable aFinalPending aFinalHalfClosed aFinalReset aFinalClosed aFinalWriteShutdown
    bPreKind bPreReadable bPrePending bPreHalfClosed bPreReset bPreClosed bPreWriteShutdown
    bClose
    bObsKind bObsReadable bObsPending bObsHalfClosed bObsReset bObsClosed bObsWriteShutdown
    bAsyncKind bAsyncReadable bAsyncPending bAsyncHalfClosed bAsyncReset bAsyncClosed bAsyncWriteShutdown
    bShut
    cWinner cCont cWc cPend cTake
    cSnapKind cSnapReadable cSnapPending cSnapHalfClosed cSnapReset cSnapClosed cSnapWriteShutdown
    cObsKind cObsReadable cObsPending cObsHalfClosed cObsReset cObsClosed cObsWriteShutdown
    dResultKind dResultReadable dResultPending dResultHalfClosed dResultReset dResultClosed dResultWriteShutdown
    dCont)
  check_fields "$body" OLR5 "${fields[@]}"
  local aSentHex aSentLen eof1 aHalfClose closedPeer cClosed dPeer
  peer_field aSentHex aSentHex
  peer_field aSentLen aSentLen
  peer_field eof1 eof1
  peer_field aHalfClose aHalfClose
  peer_field closedPeer closedPeer
  peer_field cClosed cClosed
  peer_field dPeer dPeer
  assert_eq_val "$body" exit done "OLR5 exit"
  assert_R_idle "$body" aPre "OLR5 aPre"
  assert_eq_val "$body" aShut1 ok "OLR5 shutdown first"
  assert_eq_val "$body" aShut2 ok "OLR5 shutdown repeat"
  assert_eq_val "$body" aPost1Kind ok "OLR5 aPost1 kind"
  assert_bool "$body" aPost1Readable no "OLR5 aPost1 readable"
  assert_eq_val "$body" aPost1Pending 0 "OLR5 aPost1 pending"
  assert_bool "$body" aPost1HalfClosed no "OLR5 aPost1 halfClosed"
  assert_bool "$body" aPost1Reset no "OLR5 aPost1 reset"
  assert_bool "$body" aPost1Closed no "OLR5 aPost1 closed"
  assert_bool "$body" aPost1WriteShutdown yes "OLR5 aPost1 writeShutdown"
  assert_eq_val "$body" aPost2Kind ok "OLR5 aPost2 kind"
  assert_bool "$body" aPost2Readable no "OLR5 aPost2 readable"
  assert_eq_val "$body" aPost2Pending 0 "OLR5 aPost2 pending"
  assert_bool "$body" aPost2HalfClosed no "OLR5 aPost2 halfClosed"
  assert_bool "$body" aPost2Reset no "OLR5 aPost2 reset"
  assert_bool "$body" aPost2Closed no "OLR5 aPost2 closed"
  assert_bool "$body" aPost2WriteShutdown yes "OLR5 aPost2 writeShutdown"
  assert_eq_val "$body" aAwaitKind ok "OLR5 aAwait kind"
  assert_bool "$body" aAwaitReadable yes "OLR5 aAwait readable"
  local aAwaitPend
  must_field aAwaitPend aAwaitPending "$body"
  is_decimal "$aAwaitPend" || setup_error "OLR5: aAwaitPending=${aAwaitPend} not decimal"
  [ "$aAwaitPend" -gt 0 ] && [ "$aAwaitPend" -le "$aSentLen" ] || fail "OLR5 aAwaitPending=${aAwaitPend} outside 1..${aSentLen}"
  assert_bool "$body" aAwaitHalfClosed no "OLR5 aAwait halfClosed"
  assert_bool "$body" aAwaitReset no "OLR5 aAwait reset"
  assert_bool "$body" aAwaitClosed no "OLR5 aAwait closed"
  assert_bool "$body" aAwaitWriteShutdown yes "OLR5 aAwait writeShutdown"
  assert_B_none "$body" aRecv "$aSentHex" "$aSentLen" "OLR5 aRecv"
  assert_eq_val "$body" aEof eof "OLR5 aEof"
  assert_eq_val "$body" aFinalKind ok "OLR5 aFinal kind"
  assert_bool "$body" aFinalReadable no "OLR5 aFinal readable"
  assert_eq_val "$body" aFinalPending 0 "OLR5 aFinal pending"
  assert_bool "$body" aFinalHalfClosed yes "OLR5 aFinal halfClosed"
  assert_bool "$body" aFinalReset no "OLR5 aFinal reset"
  assert_bool "$body" aFinalClosed no "OLR5 aFinal closed"
  assert_bool "$body" aFinalWriteShutdown yes "OLR5 aFinal writeShutdown"
  assert_R_idle "$body" bPre "OLR5 bPre"
  assert_eq_val "$body" bClose ok "OLR5 explicit close"
  assert_eq_val "$body" bObsKind ok "OLR5 bObs kind"
  assert_bool "$body" bObsReadable no "OLR5 bObs readable"
  assert_eq_val "$body" bObsPending 0 "OLR5 bObs pending"
  assert_bool "$body" bObsHalfClosed no "OLR5 bObs halfClosed"
  assert_bool "$body" bObsReset no "OLR5 bObs reset"
  assert_bool "$body" bObsClosed yes "OLR5 bObs closed"
  assert_bool "$body" bObsWriteShutdown no "OLR5 bObs writeShutdown"
  assert_eq_val "$body" bAsyncKind ok "OLR5 bAsync kind"
  assert_bool "$body" bAsyncReadable no "OLR5 bAsync readable"
  assert_eq_val "$body" bAsyncPending 0 "OLR5 bAsync pending"
  assert_bool "$body" bAsyncHalfClosed no "OLR5 bAsync halfClosed"
  assert_bool "$body" bAsyncReset no "OLR5 bAsync reset"
  assert_bool "$body" bAsyncClosed yes "OLR5 bAsync closed immediate"
  assert_bool "$body" bAsyncWriteShutdown no "OLR5 bAsync writeShutdown"
  assert_eq_val "$body" bShut "error:userError" "OLR5 shutdown after close refusal"
  assert_eq_val "$body" cWinner "ok:readiness" "OLR5 cWinner"
  assert_eq_val "$body" cCont 1 "OLR5 cCont"
  assert_eq_val "$body" cWc 0 "OLR5 cWc"
  assert_eq_val "$body" cPend 0 "OLR5 cPend"
  assert_eq_val "$body" cTake none "OLR5 cTake"
  assert_eq_val "$body" cSnapKind ok "OLR5 cSnap kind"
  assert_bool "$body" cSnapReadable no "OLR5 cSnap readable"
  assert_eq_val "$body" cSnapPending 0 "OLR5 cSnap pending"
  assert_bool "$body" cSnapHalfClosed no "OLR5 cSnap halfClosed"
  assert_bool "$body" cSnapReset no "OLR5 cSnap reset"
  assert_bool "$body" cSnapClosed yes "OLR5 cSnap closed"
  assert_bool "$body" cSnapWriteShutdown no "OLR5 cSnap writeShutdown"
  assert_eq_val "$body" cObsKind ok "OLR5 cObs kind"
  assert_bool "$body" cObsReadable no "OLR5 cObs readable"
  assert_eq_val "$body" cObsPending 0 "OLR5 cObs pending"
  assert_bool "$body" cObsHalfClosed no "OLR5 cObs halfClosed"
  assert_bool "$body" cObsReset no "OLR5 cObs reset"
  assert_bool "$body" cObsClosed yes "OLR5 cObs closed"
  assert_bool "$body" cObsWriteShutdown no "OLR5 cObs writeShutdown"
  assert_eq_val "$body" dResultKind "error:closed" "OLR5 dResult owner stop"
  assert_eq_val "$body" dCont 1 "OLR5 dCont"
  [ "$eof1" = 1 ] || setup_error "OLR5: peer eof1=${eof1}"
  [ "$aHalfClose" = 1 ] || setup_error "OLR5: peer aHalfClose=${aHalfClose}"
  [ "$closedPeer" = 1 ] || setup_error "OLR5: peer closedPeer=${closedPeer}"
  [ "$cClosed" = 1 ] || setup_error "OLR5: peer cClosed=${cClosed}"
  [ "$dPeer" = 1 ] || setup_error "OLR5: peer dPeer=${dPeer}"
}

check_olr6() {
  local body
  run_case OLR6
  select_record OLR6 body
  local -a fields=(
    exit
    aRecvKind aRecvReadable aRecvPending aRecvHalfClosed aRecvReset aRecvClosed aRecvWriteShutdown
    recvHex recvLen recvErrKind
    aRecvqKind aRecvqReadable aRecvqPending aRecvqHalfClosed aRecvqReset aRecvqClosed aRecvqWriteShutdown
    recvqHex recvqLen recvqErrKind
    aWithqKind aWithqReadable aWithqPending aWithqHalfClosed aWithqReset aWithqClosed aWithqWriteShutdown
    withqHex withqLen withqErrKind
    aWithpKind aWithpReadable aWithpPending aWithpHalfClosed aWithpReset aWithpClosed aWithpWriteShutdown
    withpHex withpLen withpErrKind
    aAsyncKind aAsyncReadable aAsyncPending aAsyncHalfClosed aAsyncReset aAsyncClosed aAsyncWriteShutdown
    asyncHex asyncLen asyncErrKind
    aEvKind aEvReadable aEvPending aEvHalfClosed aEvReset aEvClosed aEvWriteShutdown
    evHex evLen evErrKind
    aPartKind aPartReadable aPartPending aPartHalfClosed aPartReset aPartClosed aPartWriteShutdown
    partFirstLen
    partAfterFirstKind partAfterFirstReadable partAfterFirstPending partAfterFirstHalfClosed
    partAfterFirstReset partAfterFirstClosed partAfterFirstWriteShutdown
    partHex partLen partErrKind
    aStopKind aStopReadable aStopPending aStopHalfClosed aStopReset aStopClosed aStopWriteShutdown
    stopKind
    stopAfterHex stopAfterLen stopAfterErrKind
    aCancelKind aCancelReadable aCancelPending aCancelHalfClosed aCancelReset aCancelClosed aCancelWriteShutdown
    cancelKind
    cancelAfterHex cancelAfterLen cancelAfterErrKind
    aCloseKind aCloseReadable aClosePending aCloseHalfClosed aCloseReset aCloseClosed aCloseWriteShutdown
    closeObsKind closeObsReadable closeObsPending closeObsHalfClosed closeObsReset closeObsClosed closeObsWriteShutdown
    closeRecvOutcome)
  check_fields "$body" OLR6 "${fields[@]}"
  local tag sentHex sentLen
  for tag in recv recvq withq withp async ev part stop cancel close; do
    peer_field sentHex "${tag}SentHex"
    peer_field sentLen "${tag}SentLen"
    case "$tag" in
    recv) assert_R_readable "$body" aRecv "$sentLen" "OLR6 aRecv"; assert_B_none "$body" recv "$sentHex" "$sentLen" "OLR6 recv" ;;
    recvq) assert_R_readable "$body" aRecvq "$sentLen" "OLR6 aRecvq"; assert_B_none "$body" recvq "$sentHex" "$sentLen" "OLR6 recvq" ;;
    withq) assert_R_readable "$body" aWithq "$sentLen" "OLR6 aWithq"; assert_B_none "$body" withq "$sentHex" "$sentLen" "OLR6 withq" ;;
    withp) assert_R_readable "$body" aWithp "$sentLen" "OLR6 aWithp"; assert_B_none "$body" withp "$sentHex" "$sentLen" "OLR6 withp" ;;
    async) assert_R_readable "$body" aAsync "$sentLen" "OLR6 aAsync"; assert_B_none "$body" async "$sentHex" "$sentLen" "OLR6 async" ;;
    ev) assert_R_readable "$body" aEv "$sentLen" "OLR6 aEv"; assert_B_none "$body" ev "$sentHex" "$sentLen" "OLR6 ev" ;;
    part)
      assert_R_readable "$body" aPart "$sentLen" "OLR6 aPart"
      assert_eq_val "$body" partFirstLen "$(printf '2')" "OLR6 part first chunk length"
      ;;
    stop) assert_R_readable "$body" aStop "$sentLen" "OLR6 aStop" ;;
    cancel) assert_R_readable "$body" aCancel "$sentLen" "OLR6 aCancel" ;;
    close) assert_R_readable "$body" aClose "$sentLen" "OLR6 aClose" ;;
    esac
  done
  # part size bound and remainder readiness.
  local pfl
  must_field pfl partFirstLen "$body"
  is_decimal "$pfl" || setup_error "OLR6: partFirstLen=${pfl} is not decimal" "record=[${body}]"
  [ "$pfl" -ge 1 ] && [ "$pfl" -le 2 ] || fail "OLR6 partFirstLen=${pfl} not in 1..2" "record=[${body}]"
  assert_R_ok_flags_false "$body" partAfterFirst "OLR6 partAfterFirst"
  assert_bool "$body" partAfterFirstReadable yes "OLR6 partAfterFirst readable"
  local pap
  must_field pap partAfterFirstPending "$body"
  is_decimal "$pap" || setup_error "OLR6: partAfterFirstPending=${pap} is not decimal"
  [ "$pap" -gt 0 ] || fail "OLR6 partAfterFirstPending=${pap} is not positive" "record=[${body}]"
  peer_field sentHex "partSentHex"
  peer_field sentLen "partSentLen"
  assert_B_none "$body" part "$sentHex" "$sentLen" "OLR6 part"
  assert_eq_val "$body" stopKind "error:cancelled" "OLR6 stop first-wins"
  peer_field sentHex "stopSentHex"
  peer_field sentLen "stopSentLen"
  assert_B_none "$body" stopAfter "$sentHex" "$sentLen" "OLR6 stopAfter"
  assert_eq_val "$body" cancelKind "error:cancelled" "OLR6 context cancel"
  peer_field sentHex "cancelSentHex"
  peer_field sentLen "cancelSentLen"
  assert_B_none "$body" cancelAfter "$sentHex" "$sentLen" "OLR6 cancelAfter"
  assert_eq_val "$body" closeObsKind ok "OLR6 closeObs kind"
  assert_bool "$body" closeObsHalfClosed no "OLR6 closeObs halfClosed"
  assert_bool "$body" closeObsReset no "OLR6 closeObs reset"
  assert_bool "$body" closeObsClosed yes "OLR6 closeObs closed"
  assert_bool "$body" closeObsWriteShutdown no "OLR6 closeObs writeShutdown"
  assert_eq_val "$body" closeRecvOutcome error "OLR6 closeRecvOutcome"
  assert_eq_val "$body" exit done "OLR6 exit"
}

check_olr7() {
  local body
  run_case OLR7
  select_record OLR7 body
  local -a fields=(
    exit
    aDeliverKind aDeliverReadable aDeliverPending aDeliverHalfClosed aDeliverReset aDeliverClosed aDeliverWriteShutdown
    deliverHex deliverLen deliverErrKind
    aTimeoutKind aTimeoutReadable aTimeoutPending aTimeoutHalfClosed aTimeoutReset aTimeoutClosed aTimeoutWriteShutdown
    timeoutScheduleCount
    timeoutHex timeoutLen timeoutErrKind
    timeoutCtrlSchedule timeoutCtrlClass
    aTimeoutSubmitKind aTimeoutSubmitReadable aTimeoutSubmitPending aTimeoutSubmitHalfClosed aTimeoutSubmitReset aTimeoutSubmitClosed aTimeoutSubmitWriteShutdown
    timeoutSubmitSchedule
    timeoutSubmitHex timeoutSubmitLen timeoutSubmitErrKind
    timeoutSubmitCtrlSchedule timeoutSubmitCtrlClass
    aRegisteredKind aRegisteredReadable aRegisteredPending aRegisteredHalfClosed aRegisteredReset aRegisteredClosed aRegisteredWriteShutdown
    regCalls regAckCount regEof
    registeredHex registeredLen registeredErrKind
    lrWithSnapKind lrWithSnapReadable lrWithSnapPending lrWithSnapHalfClosed lrWithSnapReset lrWithSnapClosed lrWithSnapWriteShutdown
    lrWithHex lrWithLen lrWithErrKind
    lrAsyncSnapKind lrAsyncSnapReadable lrAsyncSnapPending lrAsyncSnapHalfClosed lrAsyncSnapReset lrAsyncSnapClosed lrAsyncSnapWriteShutdown
    lrAsyncHex lrAsyncLen lrAsyncErrKind
    lrOwnerTid lrResumeTid)
  check_fields "$body" OLR7 "${fields[@]}"
  local sentHex sentLen
  for tag in deliver timeout timeoutSubmit registered lrWith lrAsync; do
    peer_field sentHex "${tag}SentHex"
    peer_field sentLen "${tag}SentLen"
    case "$tag" in
    deliver) assert_R_readable "$body" aDeliver "$sentLen" "OLR7 aDeliver"; assert_B_none "$body" deliver "$sentHex" "$sentLen" "OLR7 deliver" ;;
    timeout)
      assert_R_readable "$body" aTimeout "$sentLen" "OLR7 aTimeout"
      assert_eq_val "$body" timeoutScheduleCount 0 "OLR7 timeout lookahead drains without arming a timer"
      ;;
    timeoutSubmit)
      assert_R_readable "$body" aTimeoutSubmit "$sentLen" "OLR7 aTimeoutSubmit"
      assert_eq_val "$body" timeoutSubmitSchedule 0 "OLR7 timeoutSubmit lookahead drains without arming a timer"
      ;;
    registered)
      assert_R_readable "$body" aRegistered "$sentLen" "OLR7 aRegistered"
      peer_field sentHex "registeredSentHex"
      peer_field sentLen "registeredSentLen"
      assert_B_none "$body" registered "$sentHex" "$sentLen" "OLR7 registered"
      local rc ra
      must_field rc regCalls "$body"
      must_field ra regAckCount "$body"
      [ "$rc" = "$ra" ] || fail "OLR7 regAckCount=${ra} != regCalls=${rc}" "record=[${body}]"
      [ "$rc" -ge 2 ] || fail "OLR7 regCalls=${rc} < 2" "record=[${body}]"
      assert_eq_val "$body" regEof eof "OLR7 regEof"
      ;;
    lrWith)
      assert_R_readable "$body" lrWithSnap "$sentLen" "OLR7 lrWithSnap"
      assert_B_none "$body" lrWith "$sentHex" "$sentLen" "OLR7 lrWith"
      ;;
    lrAsync)
      assert_R_readable "$body" lrAsyncSnap "$sentLen" "OLR7 lrAsyncSnap"
      assert_B_none "$body" lrAsync "$sentHex" "$sentLen" "OLR7 lrAsync"
      ;;
    esac
  done
  peer_field sentHex "timeoutSentHex"
  peer_field sentLen "timeoutSentLen"
  assert_B_none "$body" timeout "$sentHex" "$sentLen" "OLR7 timeout"
  peer_field sentHex "timeoutSubmitSentHex"
  peer_field sentLen "timeoutSubmitSentLen"
  assert_B_none "$body" timeoutSubmit "$sentHex" "$sentLen" "OLR7 timeoutSubmit"
  local tcs tcc tsc sc
  must_field tcs timeoutCtrlSchedule "$body"
  is_decimal "$tcs" || setup_error "OLR7: timeoutCtrlSchedule=${tcs} non-decimal"
  [ "$tcs" -ge 1 ] || fail "OLR7 timeoutCtrlSchedule=${tcs} < 1" "record=[${body}]"
  assert_eq_val "$body" timeoutCtrlClass none "OLR7 timeoutCtrlClass"
  assert_eq_val "$body" timeoutSubmitCtrlSchedule 1 "OLR7 timeoutSubmitCtrlSchedule"
  assert_eq_val "$body" timeoutSubmitCtrlClass none "OLR7 timeoutSubmitCtrlClass"
  local lrOwner lrResume
  must_field lrOwner lrOwnerTid "$body"
  must_field lrResume lrResumeTid "$body"
  [ "$lrOwner" = "$lrResume" ] || fail "OLR7 lrResumeTid=${lrResume} != lrOwnerTid=${lrOwner}"
  assert_eq_val "$body" exit done "OLR7 exit"
}

check_olr8() {
  local body
  run_case OLR8
  select_record OLR8 body
  local -a fields=(
    exit
    aPreWcSock aPreWcMail aPrePend aPreArmed
    aWinner
    aSnapKind aSnapReadable aSnapPending aSnapHalfClosed aSnapReset aSnapClosed aSnapWriteShutdown
    aCont aWcSock aWcMail aPend
    aRecvHex aRecvLen aRecvErrKind
    bPreWcSock bPreWcMail bPrePend bPreArmed
    bAdvanced
    bWinner
    bCont bPendPost bWcSockPost bWcMailPost
    bRearmWinner
    bRearmSnapKind bRearmSnapReadable bRearmSnapPending bRearmSnapHalfClosed bRearmSnapReset bRearmSnapClosed bRearmSnapWriteShutdown
    bRearmWc bRearmTake
    bOfferC bOfferD
    bRearmMail bRearmMailTake
    bDrainC bDrainD bDrainCtl bDrainData
    bRecvHex bRecvLen bRecvErrKind
    foreignRefusal
    ownerRearmWinner
    ownerRearmSnapKind ownerRearmSnapReadable ownerRearmSnapPending ownerRearmSnapHalfClosed ownerRearmSnapReset ownerRearmSnapClosed ownerRearmSnapWriteShutdown
    ownerRearmTake)
  check_fields "$body" OLR8 "${fields[@]}"
  local aHex aLen bHex bLen cHex cLen
  peer_field aHex aSentHex
  peer_field aLen aSentLen
  peer_field bHex bSentHex
  peer_field bLen bSentLen
  peer_field cHex cSentHex
  peer_field cLen cSentLen
  assert_eq_val "$body" exit done "OLR8 exit"
  assert_eq_val "$body" aPreWcSock 1 "OLR8 aPreWcSock"
  assert_eq_val "$body" aPreWcMail 1 "OLR8 aPreWcMail"
  assert_eq_val "$body" aPrePend 1 "OLR8 aPrePend"
  assert_eq_val "$body" aPreArmed yes "OLR8 aPreArmed"
  assert_eq_val "$body" aWinner "ok:readiness" "OLR8 aWinner"
  assert_R_readable "$body" aSnap "$aLen" "OLR8 aSnap"
  assert_eq_val "$body" aCont 1 "OLR8 aCont"
  assert_eq_val "$body" aWcSock 0 "OLR8 aWcSock"
  assert_eq_val "$body" aWcMail 0 "OLR8 aWcMail"
  assert_eq_val "$body" aPend 0 "OLR8 aPend"
  assert_B_none "$body" aRecv "$aHex" "$aLen" "OLR8 aRecv"
  assert_eq_val "$body" bPreWcSock 1 "OLR8 bPreWcSock"
  assert_eq_val "$body" bPreWcMail 1 "OLR8 bPreWcMail"
  assert_eq_val "$body" bPrePend 1 "OLR8 bPrePend"
  assert_eq_val "$body" bPreArmed yes "OLR8 bPreArmed"
  assert_eq_val "$body" bAdvanced yes "OLR8 bAdvanced"
  assert_eq_val "$body" bWinner timer "OLR8 bWinner"
  assert_eq_val "$body" bCont 1 "OLR8 bCont"
  assert_eq_val "$body" bPendPost 0 "OLR8 bPendPost"
  assert_eq_val "$body" bWcSockPost 0 "OLR8 bWcSockPost"
  assert_eq_val "$body" bWcMailPost 0 "OLR8 bWcMailPost"
  assert_eq_val "$body" bRearmWinner "ok:readiness" "OLR8 bRearmWinner"
  assert_R_readable "$body" bRearmSnap "$bLen" "OLR8 bRearmSnap"
  assert_eq_val "$body" bRearmWc 0 "OLR8 bRearmWc"
  assert_eq_val "$body" bRearmTake none "OLR8 bRearmTake"
  assert_eq_val "$body" bOfferC accepted "OLR8 bOfferC"
  assert_eq_val "$body" bOfferD accepted "OLR8 bOfferD"
  assert_eq_val "$body" bRearmMail "ok:mail:work" "OLR8 bRearmMail"
  assert_eq_val "$body" bRearmMailTake none "OLR8 bRearmMailTake"
  assert_eq_val "$body" bDrainC 1 "OLR8 bDrainC"
  assert_eq_val "$body" bDrainD 1 "OLR8 bDrainD"
  assert_eq_val "$body" bDrainCtl 101 "OLR8 bDrainCtl"
  assert_eq_val "$body" bDrainData 201 "OLR8 bDrainData"
  assert_B_none "$body" bRecv "$bHex" "$bLen" "OLR8 bRecv"
  assert_prefix "$body" foreignRefusal "err:foreignSubmitted:selectOwner:" "OLR8 foreignRefusal"
  local fr frRest firing ownerIdx
  must_field fr foreignRefusal "$body"
  frRest="${fr#err:foreignSubmitted:selectOwner:}"
  case "$frRest" in
  *:*)
    firing="${frRest%%:*}"
    ownerIdx="${frRest#*:}"
    is_decimal "$firing" || fail "OLR8 foreignRefusal firing=${firing} is not decimal"
    is_decimal "$ownerIdx" || fail "OLR8 foreignRefusal owner=${ownerIdx} is not decimal"
    ;;
  *) fail "OLR8 foreignRefusal missing firing/owner indices" "value=${fr}" ;;
  esac
  assert_eq_val "$body" ownerRearmWinner "ok:readiness" "OLR8 ownerRearmWinner"
  assert_R_readable "$body" ownerRearmSnap "$cLen" "OLR8 ownerRearmSnap"
  assert_eq_val "$body" ownerRearmTake none "OLR8 ownerRearmTake"
}

check_olr9() {
  local body
  run_case OLR9
  select_record OLR9 body
  local -a fields=(
    exit
    wwStart wwWorker wwKind wwDetailHasOp
    ownerStart ownerWorker ownerTokenSame ownerTid
    handlerWorker handlerTokenSame handlerTid
    handlerSnapKind handlerSnapReadable handlerSnapPending handlerSnapHalfClosed handlerSnapReset handlerSnapClosed handlerSnapWriteShutdown
    handlerResult
    bodyRecvHex bodyRecvLen bodyRecvErrKind bodyEof
    bodyWorker bodyTokenSame bodyTid)
  check_fields "$body" OLR9 "${fields[@]}"
  local sentHex sentLen halfClose
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  peer_field halfClose halfClose
  assert_eq_val "$body" exit done "OLR9 exit"
  assert_eq_val "$body" wwStart ok "OLR9 wwStart"
  assert_eq_val "$body" wwWorker 1 "OLR9 wwWorker"
  assert_eq_val "$body" wwKind "error:io" "OLR9 wwKind"
  assert_eq_val "$body" wwDetailHasOp yes "OLR9 wwDetailHasOp"
  assert_eq_val "$body" ownerStart ok "OLR9 ownerStart"
  assert_eq_val "$body" ownerWorker 0 "OLR9 ownerWorker"
  assert_eq_val "$body" ownerTokenSame yes "OLR9 ownerTokenSame"
  assert_eq_val "$body" handlerWorker 0 "OLR9 handlerWorker"
  assert_eq_val "$body" handlerTokenSame yes "OLR9 handlerTokenSame"
  assert_eq_val "$body" handlerTid "$(field ownerTid "$body")" "OLR9 handlerTid equals owner tid"
  assert_R_readable "$body" handlerSnap "$sentLen" "OLR9 handlerSnap"
  assert_eq_val "$body" handlerResult ok "OLR9 handlerResult"
  assert_B_none "$body" bodyRecv "$sentHex" "$sentLen" "OLR9 bodyRecv"
  assert_eq_val "$body" bodyEof eof "OLR9 bodyEof"
  assert_eq_val "$body" bodyWorker 0 "OLR9 bodyWorker"
  assert_eq_val "$body" bodyTokenSame yes "OLR9 bodyTokenSame"
  assert_eq_val "$body" bodyTid "$(field ownerTid "$body")" "OLR9 bodyTid equals owner tid"
  [ "$halfClose" = 1 ] || setup_error "OLR9: peer halfClose=${halfClose}"
}

check_olr10() {
  local body
  run_case OLR10
  select_record OLR10 body
  local -a fields=(
    exit
    aResultKind aResultReadable aResultPending aResultHalfClosed aResultReset aResultClosed aResultWriteShutdown
    aCont
    aObsKind aObsReadable aObsPending aObsHalfClosed aObsReset aObsClosed aObsWriteShutdown
    aRearmKind aRearmReadable aRearmPending aRearmHalfClosed aRearmReset aRearmClosed aRearmWriteShutdown
    bResultKind bResultReadable bResultPending bResultHalfClosed bResultReset bResultClosed bResultWriteShutdown
    bCont
    bObsKind bObsReadable bObsPending bObsHalfClosed bObsReset bObsClosed bObsWriteShutdown
    bContAfter
    cResultKind cResultReadable cResultPending cResultHalfClosed cResultReset cResultClosed cResultWriteShutdown
    cCont
    cRearmKind cRearmReadable cRearmPending cRearmHalfClosed cRearmReset cRearmClosed cRearmWriteShutdown
    cRearmCont)
  check_fields "$body" OLR10 "${fields[@]}"
  local late latePayload
  peer_field late late
  peer_field latePayload latePayload
  assert_eq_val "$body" exit done "OLR10 exit"
  assert_eq_val "$body" aResultKind ok "OLR10 aResult kind"
  assert_bool "$body" aResultReadable no "OLR10 aResult readable"
  assert_eq_val "$body" aResultPending 0 "OLR10 aResult pending"
  assert_bool "$body" aResultHalfClosed no "OLR10 aResult halfClosed"
  assert_bool "$body" aResultReset no "OLR10 aResult reset"
  assert_bool "$body" aResultClosed yes "OLR10 aResult closed"
  assert_bool "$body" aResultWriteShutdown no "OLR10 aResult writeShutdown"
  assert_eq_val "$body" aCont 1 "OLR10 aCont"
  assert_eq_val "$body" aObsKind ok "OLR10 aObs kind"
  assert_bool "$body" aObsReadable no "OLR10 aObs readable"
  assert_eq_val "$body" aObsPending 0 "OLR10 aObs pending"
  assert_bool "$body" aObsHalfClosed no "OLR10 aObs halfClosed"
  assert_bool "$body" aObsReset no "OLR10 aObs reset"
  assert_bool "$body" aObsClosed yes "OLR10 aObs closed"
  assert_bool "$body" aObsWriteShutdown no "OLR10 aObs writeShutdown"
  assert_eq_val "$body" aRearmKind ok "OLR10 aRearm kind"
  assert_bool "$body" aRearmReadable no "OLR10 aRearm readable"
  assert_eq_val "$body" aRearmPending 0 "OLR10 aRearm pending"
  assert_bool "$body" aRearmHalfClosed no "OLR10 aRearm halfClosed"
  assert_bool "$body" aRearmReset no "OLR10 aRearm reset"
  assert_bool "$body" aRearmClosed yes "OLR10 aRearm closed"
  assert_bool "$body" aRearmWriteShutdown no "OLR10 aRearm writeShutdown"
  assert_eq_val "$body" bResultKind "error:cancelled" "OLR10 bResult cancelled"
  assert_eq_val "$body" bCont 1 "OLR10 bCont"
  assert_R_idle "$body" bObs "OLR10 bObs unchanged flags"
  assert_eq_val "$body" bContAfter 1 "OLR10 bContAfter repeated cancel/late data"
  assert_eq_val "$body" cResultKind "error:closed" "OLR10 cResult owner stop"
  assert_eq_val "$body" cCont 1 "OLR10 cCont"
  assert_eq_val "$body" cRearmKind "error:closed" "OLR10 cRearm after owner stop"
  assert_eq_val "$body" cRearmCont 1 "OLR10 cRearmCont"
  [ "$late" = 1 ] || setup_error "OLR10: peer late=${late}"
}

check_olr11() {
  local body
  run_case OLR11
  select_record OLR11 body
  # Driver order after owner_go: readinessAsync await data (ownerRead), then observeReadiness (ownerObs).
  local -a fields=(
    exit
    foreignObs foreignDetail foreignRead foreignDetail2 sharedPushes
    wrongWorkerObs wrongWorkerDetail wrongWorkerRead wrongWorkerDetail2
    unboundRead unboundDetail unboundPushes
    preKind preReadable prePending preHalfClosed preReset preClosed preWriteShutdown
    afterRefusalKind afterRefusalReadable afterRefusalPending afterRefusalHalfClosed afterRefusalReset afterRefusalClosed afterRefusalWriteShutdown
    ownerObsKind ownerObsReadable ownerObsPending ownerObsHalfClosed ownerObsReset ownerObsClosed ownerObsWriteShutdown
    ownerReadKind ownerReadReadable ownerReadPending ownerReadHalfClosed ownerReadReset ownerReadClosed ownerReadWriteShutdown
    ownerRecvHex ownerRecvLen ownerRecvErrKind
    ownerStateClosed ownerStateWriteShutdown ownerStatePeerClosed ownerStatePeerReset)
  check_fields "$body" OLR11 "${fields[@]}"
  local sentHex sentLen
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  assert_eq_val "$body" exit done "OLR11 exit"
  assert_eq_val "$body" foreignObs "error:userError" "OLR11 foreignObs"
  assert_contains "$body" foreignDetail "PinnedConn.observeReadiness" "OLR11 foreignDetail"
  assert_eq_val "$body" foreignRead "error:io" "OLR11 foreignRead"
  assert_contains "$body" foreignDetail2 "PinnedConn.readinessAsync" "OLR11 foreignDetail2"
  assert_eq_val "$body" sharedPushes 0 "OLR11 sharedPushes"
  assert_eq_val "$body" wrongWorkerObs "error:userError" "OLR11 wrongWorkerObs"
  assert_contains "$body" wrongWorkerDetail "PinnedConn.observeReadiness" "OLR11 wrongWorkerDetail"
  assert_eq_val "$body" wrongWorkerRead "error:io" "OLR11 wrongWorkerRead"
  assert_contains "$body" wrongWorkerDetail2 "PinnedConn.readinessAsync" "OLR11 wrongWorkerDetail2"
  assert_eq_val "$body" unboundRead "error:io" "OLR11 unboundRead"
  assert_contains "$body" unboundDetail "PinnedConn.readinessAsync" "OLR11 unboundDetail"
  assert_eq_val "$body" unboundPushes 0 "OLR11 unboundPushes"
  assert_R_idle "$body" pre "OLR11 pre"
  assert_R_idle "$body" afterRefusal "OLR11 afterRefusal"
  assert_R_readable "$body" ownerObs "$sentLen" "OLR11 ownerObs"
  assert_R_readable "$body" ownerRead "$sentLen" "OLR11 ownerRead"
  assert_B_none "$body" ownerRecv "$sentHex" "$sentLen" "OLR11 ownerRecv"
  assert_S_false "$body" ownerState "OLR11 ownerState"
}

check_olr12() {
  local body
  run_case OLR12
  select_record OLR12 body
  local -a fields=(
    exit
    hFirstKind hFirstReadable hFirstPending hFirstHalfClosed hFirstReset hFirstClosed hFirstWriteShutdown
    hState1Closed hState1WriteShutdown hState1PeerClosed hState1PeerReset
    hRecvHex hRecvLen hRecvErrKind
    hHalfKind hHalfReadable hHalfPending hHalfHalfClosed hHalfReset hHalfClosed hHalfWriteShutdown
    hState2Closed hState2WriteShutdown hState2PeerClosed hState2PeerReset
    hEv hEv2
    hState3Closed hState3WriteShutdown hState3PeerClosed hState3PeerReset
    rResetKind rResetReadable rResetPending rResetHalfClosed rResetReset rResetClosed rResetWriteShutdown
    rState1Closed rState1WriteShutdown rState1PeerClosed rState1PeerReset
    rAfterKind rAfterReadable rAfterPending rAfterHalfClosed rAfterReset rAfterClosed rAfterWriteShutdown
    eEv1 eEv1Hex eEv1Len eEv1ErrKind eEv2
    eStateClosed eStateWriteShutdown eStatePeerClosed eStatePeerReset
    rEv
    rState2Closed rState2WriteShutdown rState2PeerClosed rState2PeerReset)
  check_fields "$body" OLR12 "${fields[@]}"
  local halfHex halfLen evHex evLen reset reset2
  peer_field halfHex halfSentHex
  peer_field halfLen halfSentLen
  peer_field evHex evSentHex
  peer_field evLen evSentLen
  peer_field reset reset
  peer_field reset2 reset2
  assert_eq_val "$body" exit done "OLR12 exit"
  assert_R_readable "$body" hFirst "$halfLen" "OLR12 hFirst"
  assert_S_false "$body" hState1 "OLR12 hState1"
  assert_B_none "$body" hRecv "$halfHex" "$halfLen" "OLR12 hRecv"
  assert_eq_val "$body" hHalfKind ok "OLR12 hHalf kind"
  assert_bool "$body" hHalfReadable no "OLR12 hHalf readable"
  assert_eq_val "$body" hHalfPending 0 "OLR12 hHalf pending"
  assert_bool "$body" hHalfHalfClosed yes "OLR12 hHalf peerHalfClosed"
  assert_bool "$body" hHalfReset no "OLR12 hHalf reset"
  assert_bool "$body" hHalfClosed no "OLR12 hHalf closed"
  assert_bool "$body" hHalfWriteShutdown no "OLR12 hHalf writeShutdown"
  assert_bool "$body" hState2PeerClosed no "OLR12 hState2 peerClosed unchanged"
  assert_bool "$body" hState2PeerReset no "OLR12 hState2 peerReset unchanged"
  assert_eq_val "$body" hEv "ok:peerClose" "OLR12 hEv"
  assert_eq_val "$body" hEv2 "ok:peerClose" "OLR12 hEv2"
  assert_bool "$body" hState3PeerClosed yes "OLR12 hState3 peerClosed"
  assert_bool "$body" hState3PeerReset no "OLR12 hState3 peerReset"
  assert_eq_val "$body" rResetKind ok "OLR12 rReset kind"
  assert_bool "$body" rResetReadable no "OLR12 rReset readable"
  assert_eq_val "$body" rResetPending 0 "OLR12 rReset pending"
  assert_bool "$body" rResetHalfClosed no "OLR12 rReset halfClosed"
  assert_bool "$body" rResetReset yes "OLR12 rReset peerReset"
  assert_bool "$body" rResetClosed no "OLR12 rReset closed"
  assert_bool "$body" rResetWriteShutdown no "OLR12 rReset writeShutdown"
  assert_bool "$body" rState1PeerReset no "OLR12 rState1 peerReset unchanged"
  assert_eq_val "$body" rAfterKind ok "OLR12 rAfter kind"
  assert_bool "$body" rAfterReadable no "OLR12 rAfter readable"
  assert_eq_val "$body" rAfterPending 0 "OLR12 rAfter pending"
  assert_bool "$body" rAfterHalfClosed no "OLR12 rAfter halfClosed"
  assert_bool "$body" rAfterReset yes "OLR12 rAfter sticky peerReset"
  assert_bool "$body" rAfterClosed no "OLR12 rAfter closed"
  assert_bool "$body" rAfterWriteShutdown no "OLR12 rAfter writeShutdown"
  assert_eq_val "$body" eEv1 ok:readable "OLR12 eEv1"
  check_hex_len "$body" eEv1Hex eEv1Len "OLR12 eEv1 bytes"
  assert_eq_val "$body" eEv1ErrKind none "OLR12 eEv1 no error"
  assert_eq_val "$body" eEv1Hex "$evHex" "OLR12 eEv1 hex matches peer"
  assert_eq_val "$body" eEv1Len "$evLen" "OLR12 eEv1 len matches peer"
  assert_eq_val "$body" eEv2 "ok:peerClose" "OLR12 eEv2"
  assert_bool "$body" eStatePeerClosed yes "OLR12 eState peerClosed"
  assert_bool "$body" eStatePeerReset no "OLR12 eState peerReset"
  assert_eq_val "$body" rEv "ok:peerReset" "OLR12 rEv"
  assert_bool "$body" rState2PeerReset yes "OLR12 rState2 peerReset"
  assert_bool "$body" rState2PeerClosed no "OLR12 rState2 peerClosed"
  [ "$reset" = 1 ] || setup_error "OLR12: peer reset=${reset}"
  [ "$reset2" = 1 ] || setup_error "OLR12: peer reset2=${reset2}"
}

# --- OLR13 source anchors and docs/pins detector --------------------------------------------------

source_region() {
  local file="$1" start_re="$2" end_re="$3"
  [ -f "$file" ] || setup_error "OLR13: required source file is missing: $file"
  awk -v s="$start_re" -v e="$end_re" '
    !on && $0 ~ s { on=1; print; next }
    on && $0 ~ e { exit }
    on { print }
  ' "$file"
}

region_has() {
  local region="$1" needle="$2" what="$3"
  grep -qF -- "$needle" <<<"$region" || fail "OLR13 source anchor: ${what} is missing [${needle}]"
}

region_lacks() {
  local region="$1" needle="$2" what="$3"
  if grep -qF -- "$needle" <<<"$region"; then
    fail "OLR13 source anchor: ${what} unexpectedly contains forbidden token [${needle}]"
  fi
}

check_source_anchors() {
  local net="LeanIn/Runtime/Net.lean"
  [ -f "$net" ] || setup_error "OLR13: required source file is missing: $net"
  local obs_region now_region recv_region reg_region read_region state_region
  obs_region="$(source_region "$net" '^def observeReadiness [(]' '^/--|^def ')"
  now_region="$(source_region "$net" '^private def readinessNow' '^/--|^private def ')"
  recv_region="$(source_region "$net" '^def recv [(]' '^/--|^def ')"
  reg_region="$(source_region "$net" '^def recvOnRegistered' '^/--|^def ')"
  read_region="$(source_region "$net" '^def readEvent' '^/--|^def ')"
  state_region="$(source_region "$net" '^def state [(]' '^/--|^def ')"

  region_has "$obs_region" 'PinnedConn.requireOwner pc "PinnedConn.observeReadiness"' "observeReadiness owner guard"
  region_has "$obs_region" 'readinessNow pc env size' "observeReadiness readinessNow"
  region_has "$obs_region" 'requireOwner' "observeReadiness affirmative control"
  for tok in BlockingPool 'IO.sleep' Std.Mutex Std.Condvar Task.Join Task.Cancel; do
    region_lacks "$obs_region" "$tok" "observeReadiness region"
  done

  region_has "$now_region" 'Io.ownerBufferedRead' "readinessNow ownerBufferedRead"
  region_has "$now_region" 'stashLookahead' "readinessNow stashLookahead"
  region_has "$now_region" 'markFlag' "readinessNow markFlag"
  region_has "$now_region" 'ownerBufferedRead' "readinessNow affirmative control"
  for tok in BlockingPool 'IO.sleep' Std.Mutex Std.Condvar Task.Join Task.Cancel; do
    region_lacks "$now_region" "$tok" "readinessNow region"
  done

  region_has "$recv_region" 'if ← eagerRecvGateOpen pc env none then' "recv lookahead gate"
  region_has "$recv_region" 'takeLookahead pc size' "recv lookahead take"
  region_has "$recv_region" 'eagerRecvGateOpen' "recv affirmative control"
  region_lacks "$recv_region" 'eagerRecvGateOpen pc env (some' "recv lookahead gate"

  region_has "$reg_region" 'if ← eagerRecvGateOpen pc env none then' "recvOnRegistered lookahead gate"
  region_has "$reg_region" 'takeLookahead pc size' "recvOnRegistered lookahead take"
  region_has "$reg_region" 'eagerRecvGateOpen' "recvOnRegistered affirmative control"
  region_lacks "$reg_region" 'eagerRecvGateOpen pc env (some' "recvOnRegistered lookahead gate"

  region_has "$read_region" 'PinnedConn.readEvent' "readEvent owner guard"
  region_has "$read_region" 'laneRefusal "PinnedConn.readEvent"' "readEvent affirmative control"
  region_lacks "$read_region" 'readinessHalfClosedFlag' "readEvent flags stay separate"
  region_lacks "$read_region" 'readinessResetFlag' "readEvent flags stay separate"
  region_has "$state_region" 'PinnedConn.state' "state owner guard"
  region_has "$state_region" 'requireOwner' "state affirmative control"
  region_lacks "$state_region" 'readinessHalfClosedFlag' "state readiness flags separate"
  region_lacks "$state_region" 'readinessResetFlag' "state readiness flags separate"
}

docs_require_file() {
  local root="$1" rel="$2"
  [ -f "$root/$rel" ] || return 2
  return 0
}

# Pure text docs/pins detector over a root directory. Returns 0 pass, 1 assertion failure,
# 2 setup (missing required tracked file). Prints one failure line on stderr for 1/2.
docs_pins_pure() {
  local root="$1"
  local -a required=(
    docs/interface.md docs/pinned-conn.md docs/async-guide.md
    docs/design/06-io-and-timers.md docs/design/13-runtime-contract.md
    docs/decisions.md AGENTS.md README.md
    tests/pinned-owner-lane-contract.sh tests/pinned-owner-lane-contract.md
    LeanIn/Runtime/Net.lean tests/lock-executor-hotpath-contract.sh)
  local rel
  for rel in "${required[@]}"; do
    [ -f "$root/$rel" ] || { printf 'docs/pins setup: missing required tracked file %s\n' "$rel" >&2; return 2; }
  done
  local d
  need_lit() {
    local file="$root/$1" lit="$2" what="$3"
    grep -qF -- "$lit" "$file" || { printf 'docs/pins Then failed: %s missing literal [%s] in %s\n' "$what" "$lit" "$1" >&2; return 1; }
  }
  need_re() {
    local file="$root/$1" re="$2" what="$3"
    grep -qE -- "$re" "$file" || { printf 'docs/pins Then failed: %s missing pattern [%s] in %s\n' "$what" "$re" "$1" >&2; return 1; }
  }
  local iface="$root/docs/interface.md"
  local rowObs='| `LeanIn.Runtime.PinnedConn.observeReadiness` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |'
  local rowAsync='| `LeanIn.Runtime.PinnedConn.readinessAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  local rowCtrl='| `LeanIn.Runtime.PinnedConn.readEvent` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
  grep -qxF -- "$rowObs" "$iface" || { printf 'docs/pins Then failed: docs/interface.md missing observeReadiness row\n' >&2; return 1; }
  grep -qxF -- "$rowAsync" "$iface" || { printf 'docs/pins Then failed: docs/interface.md missing readinessAsync row\n' >&2; return 1; }
  grep -qxF -- "$rowCtrl" "$iface" || { printf 'docs/pins setup/control: docs/interface.md readEvent control row absent\n' >&2; return 2; }
  need_lit docs/interface.md '**Owner-lane non-consuming readiness.**' "interface heading" || return 1
  local -a iface_frags=(
    'PinnedConnReadiness' 'observeReadiness' 'readinessAsync' 'pendingBytes'
    'no blocking-pool thread, timer, mutex or condition variable'
    'kept separate from the PinnedConn.readEvent sticky peer flags'
    'explicit close reports an .ok snapshot with closed=true while owner stop remains .error .closed'
    'reset classification matches the libuv ECONNRESET/connection-reset message text'
    'already-observed lookahead is drained inline before any deadline timer is armed')
  local frag
  for frag in "${iface_frags[@]}"; do
    need_lit docs/interface.md "$frag" "interface narrative" || return 1
  done
  # 2 pinned-conn.md
  need_lit docs/pinned-conn.md '## The owner-lane non-consuming readiness observation' "pinned-conn heading" || return 1
  for frag in readable pendingBytes peerHalfClosed peerReset closed writeShutdown; do
    need_lit docs/pinned-conn.md "$frag" "pinned-conn field" || return 1
  done
  need_lit docs/pinned-conn.md 'lower bound' "pinned-conn lower bound" || return 1
  need_lit docs/pinned-conn.md 'no blocking-pool thread, timer, mutex or condition variable' "pinned-conn no-blocking-pool" || return 1
  need_lit docs/pinned-conn.md 'readEvent' "pinned-conn readEvent flags" || return 1
  need_lit docs/pinned-conn.md 'separate' "pinned-conn separate flags" || return 1
  need_lit docs/pinned-conn.md '.ok' "pinned-conn explicit close ok" || return 1
  need_lit docs/pinned-conn.md 'owner stop' "pinned-conn owner stop" || return 1
  need_lit docs/pinned-conn.md '.error .closed' "pinned-conn owner stop error" || return 1
  need_lit docs/pinned-conn.md 'ECONNRESET' "pinned-conn reset text" || return 1
  need_lit docs/pinned-conn.md 'message text' "pinned-conn reset message" || return 1
  need_lit docs/pinned-conn.md 'lookahead' "pinned-conn lookahead" || return 1
  need_lit docs/pinned-conn.md 'before' "pinned-conn timer ordering" || return 1
  need_lit docs/pinned-conn.md 'timer' "pinned-conn timer" || return 1
  need_lit docs/pinned-conn.md 'lossless' "pinned-conn lossless limit" || return 1
  need_lit docs/pinned-conn.md 'promise' "pinned-conn promise limit" || return 1
  # 3 async-guide.md
  need_lit docs/async-guide.md '**Non-consuming readiness observation.**' "async-guide heading" || return 1
  for frag in selectOwner Submitted StreamJobOwner 'no blocking pool' readinessAsync PinnedConnReadiness; do
    need_lit docs/async-guide.md "$frag" "async-guide literal" || return 1
  done
  # 4 design files
  need_lit docs/design/06-io-and-timers.md '**Owner-lane readiness observation.**' "design 06 heading" || return 1
  need_lit docs/design/06-io-and-timers.md 'no new native readiness seam' "design 06 seam" || return 1
  need_lit docs/design/06-io-and-timers.md 'lookahead' "design 06 lookahead" || return 1
  need_lit docs/design/13-runtime-contract.md 'PinnedConn.observeReadiness' "design 13 observe" || return 1
  need_lit docs/design/13-runtime-contract.md 'PinnedConn.readinessAsync' "design 13 async" || return 1
  need_lit docs/design/13-runtime-contract.md 'no new Awaitable instance' "design 13 awaitable" || return 1
  # 5 decisions.md
  need_lit docs/decisions.md '(issue #317)' "decisions issue #317" || return 1
  need_lit docs/decisions.md 'PinnedConnReadiness' "decisions PinnedConnReadiness" || return 1
  need_lit docs/decisions.md "D43 is this register's last entry" "decisions D43 control" || return 1
  if grep -qE '^###? D4[4-9]|^###? D[5-9][0-9]' "$root/docs/decisions.md"; then
    printf 'docs/pins Then failed: docs/decisions.md contains a D44+ decision heading\n' >&2
    return 1
  fi
  # 6 AGENTS.md / README.md
  need_lit AGENTS.md 'The owner-lane readiness contract is `tests/owner-lane-readiness-contract.md` with `tests/owner-lane-readiness-contract.sh`' "AGENTS contract path" || return 1
  need_lit AGENTS.md 'OLR1' "AGENTS OLR1" || return 1
  need_lit AGENTS.md 'OLR13' "AGENTS OLR13" || return 1
  grep -qF -- 'tests/owner-lane-readiness-contract.sh OLR1' "$root/README.md" ||
    { printf 'docs/pins Then failed: README.md missing OLR1 command literal\n' >&2; return 1; }
  local readme_line
  while IFS= read -r readme_line; do
    case "$readme_line" in
    *'tests/owner-lane-readiness-contract.sh OLR1'*)
      local forbidden
      for forbidden in L293 serveRehomed Spawn.spawnOn chosen-worker; do
        case "$readme_line" in
        *"$forbidden"*) printf 'docs/pins Then failed: README command line carries forbidden token %s\n' "$forbidden" >&2; return 1 ;;
        esac
      done
      ;;
    esac
  done <"$root/README.md"
  # 7 OWN11 measured pin update
  local n
  n="$(wc -l <"$root/LeanIn/Runtime/Net.lean")"
  n=$((n + 0))
  local pin_sh="$root/tests/pinned-owner-lane-contract.sh"
  local pin_md="$root/tests/pinned-owner-lane-contract.md"
  local row="netLineCount	LeanIn/Runtime/Net.lean	linecount	$n"
  grep -qxF -- "$row" "$pin_sh" ||
    { printf 'docs/pins Then failed: OWN11 netLineCount row does not carry linecount\\t%s\n' "$n" >&2; return 1; }
  local prev=$((n - 1))
  local nums num
  # Accept either literal measured numbers or shell $n/$((n-1)) variables, rejecting stale numbers.
  if ! grep -qF -- "$n" <<<"$(grep -E 'line.count|lines|linecount' "$pin_sh")"; then
    if ! grep -qF -- '$n' "$pin_sh" && ! grep -qF -- '$((n' "$pin_sh"; then
      printf 'docs/pins Then failed: OWN11 script self-control does not use measured line count %s\n' "$n" >&2
      return 1
    fi
  fi
  while IFS= read -r num; do
    [ -n "$num" ] || continue
    if [ "$num" != "$n" ] && [ "$num" != "$prev" ]; then
      printf 'docs/pins Then failed: OWN11 script carries stale line-count literal %s (measured %s)\n' "$num" "$n" >&2
      return 1
    fi
  done < <(grep -oE 'lines[0-9]+|linecount[[:space:]]+[0-9]+|i <= [0-9]+' "$pin_sh" | grep -oE '[0-9]+' || true)
  if ! grep -qE "(line.count control|lines are accepted|line-count controls?)" "$pin_md" ||
    ! grep -E "(line.count control|lines are accepted|line-count controls?)" "$pin_md" | grep -qF -- "$n"; then
    printf 'docs/pins Then failed: OWN11 md narrative/self-control does not state measured line count %s\n' "$n" >&2
    return 1
  fi
  # 8 owned pin allowlist consistency
  local lock="$root/tests/lock-executor-hotpath-contract.sh"
  local allow
  for allow in \
    'scope_allow[tests/owner-lane-readiness-contract.md]=1' \
    'scope_allow[tests/owner-lane-readiness-contract.sh]=1' \
    'scope_allow[tests/owner-lane-readiness-contract.lean]=1' \
    'scope_allow[tests/pinned-owner-lane-contract.md]=1' \
    'scope_allow[tests/pinned-owner-lane-contract.sh]=1'; do
    grep -qF -- "$allow" "$lock" ||
      { printf 'docs/pins Then failed: lock-executor-hotpath scope allowlist missing %s\n' "$allow" >&2; return 1; }
  done
  grep -qF -- 'scope_allow[tests/proxy-owner-readiness-contract.md]=1' "$lock" ||
    { printf 'docs/pins setup/control: lock-executor-hotpath allowlist missing existing control path\n' >&2; return 2; }
  return 0
}

run_owned_pins() {
  local sc
  for sc in \
    "tests/compiled-item-guard-contract.sh CIG4" \
    "tests/direct-machine-fast-path-contract.sh DM6" \
    "tests/machine-direct-connection-contract.sh MD7" \
    "tests/chosen-worker-placement-contract.sh CW7" \
    "tests/rehomed-serve-contract.sh RR8" \
    "tests/dogfood-census-contract.sh DC1" \
    "tests/pinned-owner-lane-contract.sh OWN11"; do
    [ -f "${sc%% *}" ] || setup_error "OLR13: required pin fixture missing: ${sc%% *}"
    local out_ pin_rc=0
    out_="$(bash $sc 2>&1)" || pin_rc=$?
    if [ "$pin_rc" -ne 0 ]; then
      fail "OLR13 owned pin selector failed (${sc})" "$(printf '%s' "$out_" | tail -n 8)"
    fi
  done
}

make_docs_fixture() {
  local dir="$1"
  mkdir -p "$dir/docs/design" "$dir/tests" "$dir/LeanIn/Runtime"
  {
    printf '%s\n' '| `LeanIn.Runtime.PinnedConn.observeReadiness` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |'
    printf '%s\n' '| `LeanIn.Runtime.PinnedConn.readinessAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
    printf '%s\n' '| `LeanIn.Runtime.PinnedConn.readEvent` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |'
    printf '%s\n' '**Owner-lane non-consuming readiness.**'
    for frag in 'PinnedConnReadiness' 'observeReadiness' 'readinessAsync' 'pendingBytes' \
      'no blocking-pool thread, timer, mutex or condition variable' \
      'kept separate from the PinnedConn.readEvent sticky peer flags' \
      'explicit close reports an .ok snapshot with closed=true while owner stop remains .error .closed' \
      'reset classification matches the libuv ECONNRESET/connection-reset message text' \
      'already-observed lookahead is drained inline before any deadline timer is armed'; do
      printf '%s\n' "$frag"
    done
  } >"$dir/docs/interface.md"
  {
    printf '%s\n' '## The owner-lane non-consuming readiness observation'
    printf '%s\n' 'readable pendingBytes peerHalfClosed peerReset closed writeShutdown lower bound'
    printf '%s\n' 'no blocking-pool thread, timer, mutex or condition variable'
    printf '%s\n' 'separate from the PinnedConn.readEvent flags'
    printf '%s\n' 'explicit close .ok and owner stop .error .closed'
    printf '%s\n' 'ECONNRESET message text'
    printf '%s\n' 'lookahead before any deadline timer is armed'
    printf '%s\n' 'no lossless-cancelable native-read promise'
  } >"$dir/docs/pinned-conn.md"
  {
    printf '%s\n' '**Non-consuming readiness observation.**'
    printf '%s\n' 'selectOwner Submitted StreamJobOwner'
    printf '%s\n' 'no blocking pool'
    printf '%s\n' 'readinessAsync PinnedConnReadiness'
  } >"$dir/docs/async-guide.md"
  {
    printf '%s\n' '**Owner-lane readiness observation.**'
    printf '%s\n' 'no new native readiness seam lookahead'
  } >"$dir/docs/design/06-io-and-timers.md"
  {
    printf '%s\n' 'PinnedConn.observeReadiness PinnedConn.readinessAsync no new Awaitable instance'
  } >"$dir/docs/design/13-runtime-contract.md"
  {
    printf '%s\n' 'entry (issue #317) PinnedConnReadiness'
    printf '%s\n' "D43 is this register's last entry"
  } >"$dir/docs/decisions.md"
  {
    printf '%s\n' 'The owner-lane readiness contract is `tests/owner-lane-readiness-contract.md` with `tests/owner-lane-readiness-contract.sh` OLR1–OLR13'
  } >"$dir/AGENTS.md"
  {
    printf '%s\n' 'run `tests/owner-lane-readiness-contract.sh OLR1`'
  } >"$dir/README.md"
  local i
  : >"$dir/LeanIn/Runtime/Net.lean"
  for i in 1 2 3 4 5 6 7 8 9 10; do printf 'line %s\n' "$i" >>"$dir/LeanIn/Runtime/Net.lean"; done
  {
    printf 'netLineCount\tLeanIn/Runtime/Net.lean\tlinecount\t10\n'
    printf '%s\n' "    awk 'BEGIN { for (i = 1; i <= 10; i++) print i }' >\"\$lc\""
    printf '%s\n' '    own11_check_field "$lc" linecount 10'
    printf '%s\n' "    awk 'BEGIN { for (i = 1; i <= 9; i++) print i }' >\"\$dir/lines9\""
    printf '%s\n' '    own11_check_field "$dir/lines9" linecount 10'
  } >"$dir/tests/pinned-owner-lane-contract.sh"
  {
    printf 'line-count control: 10 lines are accepted and 9 lines are rejected\n'
  } >"$dir/tests/pinned-owner-lane-contract.md"
  {
    printf 'scope_allow[tests/owner-lane-readiness-contract.md]=1\n'
    printf 'scope_allow[tests/owner-lane-readiness-contract.sh]=1\n'
    printf 'scope_allow[tests/owner-lane-readiness-contract.lean]=1\n'
    printf 'scope_allow[tests/pinned-owner-lane-contract.md]=1\n'
    printf 'scope_allow[tests/pinned-owner-lane-contract.sh]=1\n'
    printf 'scope_allow[tests/proxy-owner-readiness-contract.md]=1\n'
  } >"$dir/tests/lock-executor-hotpath-contract.sh"
}

docs_pins_self_control() {
  local base="$tmp/docs-fixture-base" mut="$tmp/docs-fixture-mut"
  rm -rf "$base" "$mut"
  make_docs_fixture "$base"
  docs_pins_pure "$base" >/dev/null 2>"$tmp/sc.log" ||
    setup_error "OLR13 detector self-control: canonical synthetic fixture failed" "$(cat "$tmp/sc.log")"
  local rc
  # missing new row
  cp -r "$base" "$mut"
  grep -vF '| `LeanIn.Runtime.PinnedConn.observeReadiness` |' "$base/docs/interface.md" >"$mut/docs/interface.md"
  docs_pins_pure "$mut" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 1 ] || setup_error "OLR13 detector self-control: missing-row mutation returned $rc, expected 1"
  rm -rf "$mut"
  # class change
  cp -r "$base" "$mut"
  sed 's/| pinned | Pinned monad/| machine-op | Pinned monad/' "$base/docs/interface.md" >"$mut/docs/interface.md"
  docs_pins_pure "$mut" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 1 ] || setup_error "OLR13 detector self-control: class-change mutation returned $rc, expected 1"
  rm -rf "$mut"
  # missing D43 sentence
  cp -r "$base" "$mut"
  grep -vF "D43 is this register's last entry" "$base/docs/decisions.md" >"$mut/docs/decisions.md"
  docs_pins_pure "$mut" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 1 ] || setup_error "OLR13 detector self-control: missing-D43 mutation returned $rc, expected 1"
  rm -rf "$mut"
  # injected D44 heading
  cp -r "$base" "$mut"
  printf '%s\n' '## D44 synthetic decision' >>"$mut/docs/decisions.md"
  docs_pins_pure "$mut" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 1 ] || setup_error "OLR13 detector self-control: D44 mutation returned $rc, expected 1"
  rm -rf "$mut"
  # off-by-one OWN11 line count
  cp -r "$base" "$mut"
  sed 's/linecount\t10$/linecount\t9/' "$base/tests/pinned-owner-lane-contract.sh" >"$mut/tests/pinned-owner-lane-contract.sh"
  docs_pins_pure "$mut" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 1 ] || setup_error "OLR13 detector self-control: off-by-one-OWN11 mutation returned $rc, expected 1"
  rm -rf "$mut"
  # missing allowlist path
  cp -r "$base" "$mut"
  grep -vF 'scope_allow[tests/owner-lane-readiness-contract.md]=1' "$base/tests/lock-executor-hotpath-contract.sh" >"$mut/tests/lock-executor-hotpath-contract.sh"
  docs_pins_pure "$mut" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 1 ] || setup_error "OLR13 detector self-control: missing-allowlist mutation returned $rc, expected 1"
  rm -rf "$mut"
  # missing required tracked file -> setup 2
  cp -r "$base" "$mut"
  rm -f "$mut/docs/async-guide.md"
  docs_pins_pure "$mut" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ] || setup_error "OLR13 detector self-control: missing-file mutation returned $rc, expected 2"
  rm -rf "$mut" "$base"
}

check_olr13() {
  local body
  run_case OLR13
  select_record OLR13 body
  local -a fields=(
    exit obsBefore obsAfter obsAfterAwait
    obsSnapKind obsSnapReadable obsSnapPending obsSnapHalfClosed obsSnapReset obsSnapClosed obsSnapWriteShutdown)
  check_fields "$body" OLR13 "${fields[@]}"
  assert_eq_val "$body" exit done "OLR13 exit"
  assert_eq_val "$body" obsBefore 0 "OLR13 obsBefore"
  assert_eq_val "$body" obsAfter 0 "OLR13 obsAfter"
  assert_eq_val "$body" obsAfterAwait 1 "OLR13 obsAfterAwait"
  assert_R_idle "$body" obsSnap "OLR13 obsSnap"
  # Selector control: unknown selector exits 2 while usage names OLR1–OLR13.
  local sel_out sel_rc=0
  sel_out="$(bash "$0" OLR99 2>&1)" || sel_rc=$?
  [ "$sel_rc" -eq 2 ] || fail "OLR13 selector control: unknown selector exited $sel_rc, expected 2" "$sel_out"
  case "$sel_out" in
  *OLR1*OLR13*) : ;;
  *) fail "OLR13 selector control: usage does not name OLR1–OLR13" "$sel_out" ;;
  esac
  check_source_anchors
  docs_pins_self_control
  local docs_rc=0
  docs_pins_pure "$repo_root" 2>"$tmp/docs-fail.log" || docs_rc=$?
  if [ "$docs_rc" -eq 2 ]; then
    setup_error "OLR13 docs/pins detector setup: $(cat "$tmp/docs-fail.log")"
  elif [ "$docs_rc" -ne 0 ]; then
    fail "OLR13 docs/pins detector failed" "$(cat "$tmp/docs-fail.log")"
  fi
  run_owned_pins
  return 0
}

case "$scenario" in
OLR1) check_olr1 ;;
OLR2) check_olr2 ;;
OLR3) check_olr3 ;;
OLR4) check_olr4 ;;
OLR5) check_olr5 ;;
OLR6) check_olr6 ;;
OLR7) check_olr7 ;;
OLR8) check_olr8 ;;
OLR9) check_olr9 ;;
OLR10) check_olr10 ;;
OLR11) check_olr11 ;;
OLR12) check_olr12 ;;
OLR13) check_olr13 ;;
esac
exit 0

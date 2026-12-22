#!/usr/bin/env bash
#
# The proxy owner readiness contract: POR1–POR9 over the public PinnedConn.readEvent / PinnedConn.state /
# selectOwner / Mpsc composition boundary. See tests/proxy-owner-readiness-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/proxy-owner-readiness-contract.sh POR1
#   ...
#   nix develop -c bash tests/proxy-owner-readiness-contract.sh POR9
#
# The fixture builds the LeanIn static library and native archives, compiles the standalone linked driver in
# tests/proxy-owner-readiness-contract.lean from stdin, links it into a temporary directory (no tracked executable
# and no Lake target), starts one local loopback Python peer on an ephemeral 127.0.0.1 port, and runs the driver
# for the selected scenario under an external watchdog. The driver prints the baseline header
# `proxy-owner-readiness-contract driver` and one record line
# `record:proxyOwnerReadiness|case=POR<n>|...`, or the setup marker
# `record:proxyOwnerReadiness|case=POR<n>|setupError=...`. The shell owns every assertion about the record's named
# fields and the peer's own record.
#
# Exit status:
#   0  every assertion of the selected scenario's Then holds
#   1  the selected scenario's own Then failed from the record's named fields
#   2  a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing
#      baseline header, missing/repeated/malformed record, field absent/repeated/reordered/empty/malformed,
#      non-decimal value in a Nat field, a parser self-control predicate failure, missing peer record, setup
#      failure marker, or the external watchdog. A malformed hex/length value inside a scenario record fails that
#      scenario's Then (exit 1), since it is an asserted record relation.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog_seconds="${LEANIN_PROXY_OWNER_READINESS_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_PROXY_OWNER_READINESS_BUILD_WATCHDOG:-1800}"

case "$scenario" in
POR1 | POR2 | POR3 | POR4 | POR5 | POR6 | POR7 | POR8 | POR9) ;;
*)
  printf 'setup error: usage: %s POR1|POR2|POR3|POR4|POR5|POR6|POR7|POR8|POR9\n' "$0" >&2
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
srv.listen(16)
with open(portfile, "w") as f:
    f.write(str(srv.getsockname()[1]) + "\n")


def wait_file(name):
    path = os.path.join(workdir, name)
    while not os.path.exists(path):
        time.sleep(0.01)


def write_rec(fields):
    with open(recfile, "w") as f:
        f.write("|".join(fields) + "\n")


def recv_until_eof(sock):
    try:
        while sock.recv(4096):
            pass
    except OSError:
        pass
    try:
        sock.close()
    except OSError:
        pass


def accept():
    c, _ = srv.accept()
    return c


if scenario == "POR1":
    c = accept()
    payload = b"POR1-\x00\xff\x80-data"
    c.sendall(payload)
    write_rec([f"sentHex={payload.hex()}", f"sentLen={len(payload)}", "action=send"])
    recv_until_eof(c)

elif scenario == "POR2":
    c = accept()
    payload = b"POR2-half-close-data"
    c.sendall(payload)
    c.shutdown(socket.SHUT_WR)
    write_rec([f"sentHex={payload.hex()}", f"sentLen={len(payload)}", "halfClose=1"])
    recv_until_eof(c)

elif scenario == "POR3":
    c1 = accept()
    wait_file("arm")
    c1.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    c1.close()
    c2 = accept()
    payload = b"POR3-clean-half-close"
    c2.sendall(payload)
    c2.shutdown(socket.SHUT_WR)
    write_rec(["reset=1", f"cleanSentHex={payload.hex()}", f"cleanSentLen={len(payload)}", "cleanHalfClose=1"])
    recv_until_eof(c2)

elif scenario == "POR4":
    fields = []
    c1 = accept()
    try:
        while c1.recv(4096):
            pass
    except OSError:
        pass
    fields.append("eof1=1")
    payload = b"POR4-after-write-shutdown"
    c1.sendall(payload)
    c1.shutdown(socket.SHUT_WR)
    fields.extend([f"sentHex={payload.hex()}", f"sentLen={len(payload)}"])
    recv_until_eof(c1)
    c2 = accept()
    recv_until_eof(c2)
    fields.append("conn2=1")
    write_rec(fields)

elif scenario == "POR5":
    c = accept()
    wait_file("a_go")
    payload = b"POR5-socket-first"
    c.sendall(payload)
    recv_until_eof(c)
    fields = [f"sentHex={payload.hex()}", f"sentLen={len(payload)}"]
    for _ in range(3):
        c = accept()
        recv_until_eof(c)
    write_rec(fields)

elif scenario == "POR6":
    c = accept()
    wait_file("go_send")
    payload = b"POR6-retained-bytes"
    c.sendall(payload)
    write_rec([f"sentHex={payload.hex()}", f"sentLen={len(payload)}"])
    recv_until_eof(c)

elif scenario == "POR7":
    fields = []
    for idx in range(3):
        c = accept()
        if idx == 2:
            wait_file("d_go")
            payload = b"POR7-after-select-cancel"
            c.sendall(payload)
            fields.extend([f"dSentHex={payload.hex()}", f"dSentLen={len(payload)}"])
        recv_until_eof(c)
    c = accept()
    fields.append("conn4=1")
    write_rec(fields)
    recv_until_eof(c)

elif scenario == "POR8":
    c0 = accept()
    c1 = accept()
    wait_file("owner_go")
    payload = b"POR8-owner-ok"
    c0.sendall(payload)
    write_rec([f"sentHex={payload.hex()}", f"sentLen={len(payload)}"])
    recv_until_eof(c0)
    recv_until_eof(c1)

elif scenario == "POR9":
    fields = []
    c0 = accept()
    payload0 = b"POR9-data-only"
    c0.sendall(payload0)
    fields.extend([f"dSentHex={payload0.hex()}", f"dSentLen={len(payload0)}"])
    recv_until_eof(c0)
    c1 = accept()
    payload1 = b"POR9-clean-eof"
    c1.sendall(payload1)
    c1.shutdown(socket.SHUT_WR)
    fields.extend([f"eSentHex={payload1.hex()}", f"eSentLen={len(payload1)}"])
    recv_until_eof(c1)
    c2 = accept()
    wait_file("reset_arm")
    c2.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    c2.close()
    fields.append("reset=1")
    write_rec(fields)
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
  [ -f tests/proxy-owner-readiness-contract.lean ] ||
    setup_error "tests/proxy-owner-readiness-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/ProxyOwnerReadiness.c" \
    <tests/proxy-owner-readiness-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the proxy owner readiness driver did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/ProxyOwnerReadiness.c" ] || setup_error "the proxy owner readiness driver produced no C output"
  bounded_build lake env leanc -o "$tmp/proxyOwnerReadiness" "$tmp/ProxyOwnerReadiness.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export \
    .lake/build/lib/liblane_handoff_mpsc.a .lake/build/lib/liblane_handoff_spsc.a leanin-core/.lake/build/lib/libsync_core.a \
    .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv >"$tmp/link.log" 2>&1 ||
    setup_error "the proxy owner readiness driver did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/proxyOwnerReadiness" ] || setup_error "the proxy owner readiness driver executable was not produced"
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
  out="$(timeout "$watchdog_seconds" "$tmp/proxyOwnerReadiness" "$id" "$SELECTED_PORT" "$tmp" 2>&1)" || status=$?
  stop_peer
  if [ "$status" -eq 124 ]; then
    setup_error "${id}: the driver did not finish within ${watchdog_seconds}s — a bounded wait, neither a red nor a pass" \
      "output=[$out]" "peer log=[$(cat "$tmp/peer.log" 2>/dev/null || true)]"
  fi
  marker="$(printf '%s\n' "$out" | grep "^record:proxyOwnerReadiness|case=${id}|setupError=" | head -n 1 || true)"
  if [ -n "$marker" ]; then
    setup_error "${id}: the driver reported a setup failure before completing its record" \
      "marker: $marker" "output=[$out]"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${id}: the driver exited $status before the scenario's assertion" "output=[$out]"
  fi
  if ! grep -qx 'proxy-owner-readiness-contract driver' <<<"$out"; then
    setup_error "${id}: the driver did not print its baseline header" "output=[$out]"
  fi
}

select_record() {
  local id="$1" var="$2" line
  local -a lines=()
  mapfile -t lines < <(printf '%s\n' "$out" \
    | grep "^record:proxyOwnerReadiness|case=${id}|" \
    | grep -v -e '|setupError=' -e '|stage=' || true)
  if [ "${#lines[@]}" -ne 1 ]; then
    setup_error "${id}: expected exactly one record:proxyOwnerReadiness|case=${id}| line, saw ${#lines[@]}" \
      "output=[$out]"
  fi
  line="${lines[0]}"
  case "$line" in
  "record:proxyOwnerReadiness|case=${id}|"?*) : ;;
  *) setup_error "${id}: the selected line does not carry the record prefix" "line=[$line]" ;;
  esac
  printf -v "$var" '%s' "${line#record:proxyOwnerReadiness|case=${id}|}"
  SELECTED_RECORD="${line#record:proxyOwnerReadiness|case=${id}|}"
}

check_fields() {
  local body="$1" what="$2"
  shift 2
  record_is "$body" "$@" || setup_error "${what}: the record is not the fixture's shape: [${body}]"
  detector_control "$body" "$@"
}

assert_ok_flags_false() {
  local rec="$1" p="$2" what="$3"
  assert_eq_val "$rec" "${p}Closed" no "$what"
  assert_eq_val "$rec" "${p}WriteShutdown" no "$what"
  assert_eq_val "$rec" "${p}PeerClosed" no "$what"
  assert_eq_val "$rec" "${p}PeerReset" no "$what"
}

check_por1() {
  local body
  run_case POR1
  select_record POR1 body
  local -a fields=(
    aExit
    aPreClosed aPreWriteShutdown aPrePeerClosed aPrePeerReset
    aEvent aHex aLen aErrKind
    aPostClosed aPostWriteShutdown aPostPeerClosed aPostPeerReset)
  check_fields "$body" POR1 "${fields[@]}"
  local sentHex sentLen action
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  peer_field action action
  assert_eq_val "$body" aExit done "POR1 exit"
  assert_ok_flags_false "$body" aPre "POR1 pre-read flags"
  assert_ok_flags_false "$body" aPost "POR1 post-read flags"
  assert_eq_val "$body" aEvent readable "POR1 event kind"
  assert_eq_val "$body" aErrKind none "POR1 no error"
  check_hex_len "$body" aHex aLen "POR1 readable payload"
  assert_eq_val "$body" aHex "$sentHex" "POR1 payload matches peer sent hex"
  assert_eq_val "$body" aLen "$sentLen" "POR1 payload matches peer sent len"
  [ "$action" = send ] || setup_error "POR1: peer action is ${action}"
}

check_por2() {
  local body
  run_case POR2
  select_record POR2 body
  local -a fields=(
    bExit
    bPreClosed bPreWriteShutdown bPrePeerClosed bPrePeerReset
    b1Event b1Hex b1Len b1ErrKind
    b2Event b2Hex b2Len b2ErrKind
    b3Event b3Hex b3Len b3ErrKind
    bPostClosed bPostWriteShutdown bPostPeerClosed bPostPeerReset)
  check_fields "$body" POR2 "${fields[@]}"
  local sentHex sentLen halfClose
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  peer_field halfClose halfClose
  assert_eq_val "$body" bExit done "POR2 exit"
  assert_ok_flags_false "$body" bPre "POR2 pre-read flags"
  assert_eq_val "$body" b1Event readable "POR2 first event readable"
  assert_eq_val "$body" b1ErrKind none "POR2 first event no error"
  check_hex_len "$body" b1Hex b1Len "POR2 first payload"
  assert_eq_val "$body" b1Hex "$sentHex" "POR2 payload matches peer sent hex"
  assert_eq_val "$body" b1Len "$sentLen" "POR2 payload matches peer sent len"
  assert_eq_val "$body" b2Event peerClose "POR2 clean half-close"
  assert_eq_val "$body" b2ErrKind none "POR2 clean half-close no error"
  assert_eq_val "$body" b3Event peerClose "POR2 third call returns peerClose again"
  assert_eq_val "$body" b3ErrKind none "POR2 third call no error"
  assert_eq_val "$body" bPostClosed no "POR2 not closed"
  assert_eq_val "$body" bPostWriteShutdown no "POR2 no write shutdown"
  assert_eq_val "$body" bPostPeerClosed yes "POR2 peerClosed set"
  assert_eq_val "$body" bPostPeerReset no "POR2 peerReset clear"
  [ "$halfClose" = 1 ] || setup_error "POR2: peer recorded halfClose=${halfClose}"
}

check_por3() {
  local body
  run_case POR3
  select_record POR3 body
  local -a fields=(
    rExit
    rPreClosed rPreWriteShutdown rPrePeerClosed rPrePeerReset
    rEvent rHex rLen rErrKind
    rPostClosed rPostWriteShutdown rPostPeerClosed rPostPeerReset
    cleanExit
    cleanPreClosed cleanPreWriteShutdown cleanPrePeerClosed cleanPrePeerReset
    clean1Event clean1Hex clean1Len clean1ErrKind
    clean2Event clean2Hex clean2Len clean2ErrKind
    cleanPostClosed cleanPostWriteShutdown cleanPostPeerClosed cleanPostPeerReset)
  check_fields "$body" POR3 "${fields[@]}"
  local reset cleanSentHex cleanSentLen cleanHalfClose
  peer_field reset reset
  peer_field cleanSentHex cleanSentHex
  peer_field cleanSentLen cleanSentLen
  peer_field cleanHalfClose cleanHalfClose
  assert_eq_val "$body" rExit done "POR3 reset exit"
  assert_ok_flags_false "$body" rPre "POR3 reset pre flags"
  assert_eq_val "$body" rEvent peerReset "POR3 reset classified as peerReset"
  assert_eq_val "$body" rPostClosed no "POR3 reset not explicitly closed"
  assert_eq_val "$body" rPostPeerClosed no "POR3 reset does not set peerClosed"
  assert_eq_val "$body" rPostPeerReset yes "POR3 reset sets peerReset"
  assert_eq_val "$body" cleanExit done "POR3 clean control exit"
  assert_ok_flags_false "$body" cleanPre "POR3 clean pre flags"
  assert_eq_val "$body" clean1Event readable "POR3 clean control readable"
  assert_eq_val "$body" clean1ErrKind none "POR3 clean control no error"
  check_hex_len "$body" clean1Hex clean1Len "POR3 clean payload"
  assert_eq_val "$body" clean1Hex "$cleanSentHex" "POR3 clean payload matches peer"
  assert_eq_val "$body" clean1Len "$cleanSentLen" "POR3 clean len matches peer"
  assert_eq_val "$body" clean2Event peerClose "POR3 clean control peerClose not reset"
  assert_eq_val "$body" cleanPostClosed no "POR3 clean post not closed"
  assert_eq_val "$body" cleanPostPeerClosed yes "POR3 clean post peerClosed"
  assert_eq_val "$body" cleanPostPeerReset no "POR3 clean post peerReset clear"
  [ "$reset" = 1 ] || setup_error "POR3: peer reset=${reset}"
  [ "$cleanHalfClose" = 1 ] || setup_error "POR3: peer cleanHalfClose=${cleanHalfClose}"
}

check_por4() {
  local body
  run_case POR4
  select_record POR4 body
  local -a fields=(
    aExit
    preClosed preWriteShutdown prePeerClosed prePeerReset
    shut1 after1Closed after1WriteShutdown after1PeerClosed after1PeerReset
    shut2 after2Closed after2WriteShutdown after2PeerClosed after2PeerReset
    ev1Event ev1Hex ev1Len ev1ErrKind
    ev2Event ev2Hex ev2Len ev2ErrKind
    finalClosed finalWriteShutdown finalPeerClosed finalPeerReset
    ctrlExit
    ctrlPreClosed ctrlPreWriteShutdown ctrlPrePeerClosed ctrlPrePeerReset
    ctrlClose ctrlShut
    ctrlPostClosed ctrlPostWriteShutdown ctrlPostPeerClosed ctrlPostPeerReset)
  check_fields "$body" POR4 "${fields[@]}"
  local eof1 sentHex sentLen conn2
  peer_field eof1 eof1
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  peer_field conn2 conn2
  assert_eq_val "$body" aExit done "POR4 exit"
  assert_ok_flags_false "$body" pre "POR4 pre-shutdown flags"
  assert_eq_val "$body" shut1 ok "POR4 first shutdown ok"
  assert_eq_val "$body" after1WriteShutdown yes "POR4 writeShutdown after first shutdown"
  assert_eq_val "$body" shut2 ok "POR4 repeat shutdown idempotent success"
  assert_eq_val "$body" after2WriteShutdown yes "POR4 writeShutdown after repeat shutdown"
  assert_eq_val "$body" ev1Event readable "POR4 read side preserved data"
  assert_eq_val "$body" ev1ErrKind none "POR4 read side data no error"
  check_hex_len "$body" ev1Hex ev1Len "POR4 follow-up payload"
  assert_eq_val "$body" ev1Hex "$sentHex" "POR4 payload matches peer sent hex"
  assert_eq_val "$body" ev1Len "$sentLen" "POR4 payload matches peer sent len"
  assert_eq_val "$body" ev2Event peerClose "POR4 read side then peerClose"
  assert_eq_val "$body" finalClosed no "POR4 connection not explicitly closed"
  assert_eq_val "$body" finalWriteShutdown yes "POR4 final writeShutdown"
  assert_eq_val "$body" finalPeerClosed yes "POR4 final peerClosed"
  assert_eq_val "$body" finalPeerReset no "POR4 final peerReset clear"
  [ "$eof1" = 1 ] || setup_error "POR4: peer eof1=${eof1}"
  assert_eq_val "$body" ctrlExit done "POR4 control close-then-shutdown exit"
  assert_ok_flags_false "$body" ctrlPre "POR4 control pre flags"
  assert_eq_val "$body" ctrlClose ok "POR4 control close ok"
  assert_eq_val "$body" ctrlShut "error:userError" "POR4 shutdown refused after close with typed kind"
  assert_eq_val "$body" ctrlPostClosed yes "POR4 control post closed"
  assert_eq_val "$body" ctrlPostWriteShutdown no "POR4 failed shutdown leaves writeShutdown false"
  [ "$conn2" = 1 ] || setup_error "POR4: peer conn2=${conn2}"
}

check_por5() {
  local body
  run_case POR5
  select_record POR5 body
  local -a fields=(
    aPreSockWc aPreMailWc aPreCellWc aPrePend
    aWinner aOwnerWorker aTokenSame aCont aSocketWc aMailWc aPend aExit
    bPreSockWc bPreMailWc bPreCellWc bPrePend
    bWinner bOwnerWorker bTokenSame bCont bSocketWc bMailWc bPend
    bOfferC bOfferD bDrainC bDrainD bDrainCtl bDrainData bExit
    cPreSockWc cPreMailWc cPreCellWc cPrePend
    cWinner cOwnerWorker cTokenSame cCont cSocketWc cMailWc cPend cExit
    dWinner dOwnerWorker dTokenSame dCont dSocketWc dPend dExit)
  check_fields "$body" POR5 "${fields[@]}"
  local sentHex sentLen
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  assert_eq_val "$body" aPreSockWc 1 "POR5 a parked socket waiter registered"
  assert_eq_val "$body" aPreMailWc 1 "POR5 a parked mail waiter registered"
  assert_eq_val "$body" aPreCellWc 1 "POR5 a parked cell waiter registered"
  assert_eq_val "$body" aPrePend 1 "POR5 a parked timer pending"
  assert_eq_val "$body" aExit done "POR5 a exit"
  assert_eq_val "$body" aWinner "ok:socket:readable:${sentHex}:${sentLen}" "POR5 a late socket payload wins"
  assert_eq_val "$body" aOwnerWorker 0 "POR5 a owner worker"
  assert_eq_val "$body" aTokenSame yes "POR5 a owner token"
  assert_eq_val "$body" aCont 1 "POR5 a measured continuation count"
  assert_eq_val "$body" aSocketWc 0 "POR5 a socket waiter withdrawn"
  assert_eq_val "$body" aMailWc 0 "POR5 a mail waiter withdrawn"
  assert_eq_val "$body" aPend 0 "POR5 a timer retired"
  assert_eq_val "$body" bPreSockWc 1 "POR5 b parked socket waiter registered"
  assert_eq_val "$body" bPreMailWc 1 "POR5 b parked mail waiter registered"
  assert_eq_val "$body" bPreCellWc 1 "POR5 b parked cell waiter registered"
  assert_eq_val "$body" bPrePend 1 "POR5 b parked timer pending"
  assert_eq_val "$body" bExit done "POR5 b exit"
  assert_eq_val "$body" bWinner "ok:mail:work" "POR5 b late Mpsc offer wins"
  assert_eq_val "$body" bOwnerWorker 0 "POR5 b owner worker"
  assert_eq_val "$body" bTokenSame yes "POR5 b owner token"
  assert_eq_val "$body" bCont 1 "POR5 b measured continuation count"
  assert_eq_val "$body" bSocketWc 0 "POR5 b socket waiter withdrawn"
  assert_eq_val "$body" bMailWc 0 "POR5 b mail waiter withdrawn"
  assert_eq_val "$body" bPend 0 "POR5 b timer retired"
  assert_eq_val "$body" bOfferC accepted "POR5 b control offer accepted"
  assert_eq_val "$body" bOfferD accepted "POR5 b data offer accepted"
  assert_eq_val "$body" bDrainC 1 "POR5 b control item retained"
  assert_eq_val "$body" bDrainD 1 "POR5 b data item retained"
  assert_eq_val "$body" bDrainCtl 101 "POR5 b control item value"
  assert_eq_val "$body" bDrainData 201 "POR5 b data item value"
  assert_eq_val "$body" cPreSockWc 1 "POR5 c parked socket waiter registered"
  assert_eq_val "$body" cPreMailWc 1 "POR5 c parked mail waiter registered"
  assert_eq_val "$body" cPreCellWc 1 "POR5 c parked cell waiter registered"
  assert_eq_val "$body" cPrePend 1 "POR5 c parked timer pending"
  assert_eq_val "$body" cExit done "POR5 c exit"
  assert_eq_val "$body" cWinner "ok:cell:promise-value" "POR5 c late Join resolution wins"
  assert_eq_val "$body" cOwnerWorker 0 "POR5 c owner worker"
  assert_eq_val "$body" cTokenSame yes "POR5 c owner token"
  assert_eq_val "$body" cCont 1 "POR5 c measured continuation count"
  assert_eq_val "$body" cSocketWc 0 "POR5 c socket waiter withdrawn"
  assert_eq_val "$body" cMailWc 0 "POR5 c mail waiter withdrawn"
  assert_eq_val "$body" cPend 0 "POR5 c timer retired"
  assert_eq_val "$body" dExit done "POR5 d exit"
  assert_eq_val "$body" dWinner "ok:cell:promise-value" "POR5 d already-ready cell wins in list order"
  assert_eq_val "$body" dOwnerWorker 0 "POR5 d owner worker"
  assert_eq_val "$body" dTokenSame yes "POR5 d owner token"
  assert_eq_val "$body" dCont 1 "POR5 d measured continuation count"
  assert_eq_val "$body" dSocketWc 0 "POR5 d socket waiter retired"
  assert_eq_val "$body" dPend 0 "POR5 d timer retired"
}

check_por6() {
  local body
  run_case POR6
  select_record POR6 body
  local -a fields=(
    prePend preWcSock preWcMail preArmed
    pExit pAdvanced pWinner pCont pPendPost pSocketWcPost pMailWcPost
    pRearmSocket pRearmSocketWc pRearmSocketTake
    pOfferC pOfferD pRearmMail pRearmMailTake
    pDrainC pDrainD pDrainCtl pDrainData pTakeReadAfter pTakeMailAfter)
  check_fields "$body" POR6 "${fields[@]}"
  local sentHex sentLen
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  assert_eq_val "$body" prePend 1 "POR6 parked timer pending before advance"
  assert_eq_val "$body" preWcSock 1 "POR6 parked socket waiter before advance"
  assert_eq_val "$body" preWcMail 1 "POR6 parked mail waiter before advance"
  assert_eq_val "$body" preArmed yes "POR6 owner wake armed while parked"
  assert_eq_val "$body" pExit done "POR6 exit"
  assert_eq_val "$body" pAdvanced yes "POR6 harness clock advanced a pending timer"
  assert_eq_val "$body" pWinner "ok:timer" "POR6 timer wins while submitted ops pending"
  assert_eq_val "$body" pCont 1 "POR6 measured continuation count"
  assert_eq_val "$body" pPendPost 0 "POR6 timer retired"
  assert_eq_val "$body" pSocketWcPost 0 "POR6 losing readEvent waiter withdrawn"
  assert_eq_val "$body" pMailWcPost 0 "POR6 losing Mpsc waiter withdrawn"
  assert_eq_val "$body" pRearmSocket "ok:socket:readable:${sentHex}:${sentLen}" "POR6 losing readEvent retained bytes"
  assert_eq_val "$body" pRearmSocketWc 0 "POR6 re-armed socket waiter consumed"
  assert_eq_val "$body" pRearmSocketTake none "POR6 submitted socket result consumed once"
  assert_eq_val "$body" pOfferC accepted "POR6 control offer accepted"
  assert_eq_val "$body" pOfferD accepted "POR6 data offer accepted"
  assert_eq_val "$body" pRearmMail "ok:mail:work" "POR6 losing Mpsc op retained wake"
  assert_eq_val "$body" pRearmMailTake none "POR6 submitted Mpsc result consumed once"
  assert_eq_val "$body" pDrainC 1 "POR6 control item not lost"
  assert_eq_val "$body" pDrainD 1 "POR6 data item not lost"
  assert_eq_val "$body" pDrainCtl 301 "POR6 control item value"
  assert_eq_val "$body" pDrainData 201 "POR6 data item value"
  assert_eq_val "$body" pTakeReadAfter none "POR6 no duplicate readEvent value"
  assert_eq_val "$body" pTakeMailAfter none "POR6 no duplicate Mpsc value"
}

check_por7() {
  local body
  run_case POR7
  select_record POR7 body
  local -a fields=(
    aExit aPreClosed aPreWc aPrePend aWinner aCont aWc aPend aTake aPostClosed
    bExit bPre bEvent bCont bPostClosed bPostPeerClosed bPostPeerReset
    cExit cPre cEvent cCont
    dExit dCancelResult dPreWc dPrePend dCont dWc dPend dRearm dRearmWc dRearmTake)
  check_fields "$body" POR7 "${fields[@]}"
  local dSentHex dSentLen conn4
  peer_field dSentHex dSentHex
  peer_field dSentLen dSentLen
  peer_field conn4 conn4
  assert_eq_val "$body" aExit done "POR7 a exit"
  assert_eq_val "$body" aPreClosed no "POR7 a pre-close flag"
  assert_eq_val "$body" aPreWc 1 "POR7 a parked select waiter before close"
  assert_eq_val "$body" aPrePend 1 "POR7 a parked timer pending before close"
  assert_eq_val "$body" aWinner "ok:socket:error:io" "POR7 a explicit close surfaces typed .io error"
  assert_eq_val "$body" aPostClosed yes "POR7 a closed flag set"
  assert_eq_val "$body" aCont 1 "POR7 a measured continuation count"
  assert_eq_val "$body" aWc 0 "POR7 a waiter withdrawn"
  assert_eq_val "$body" aPend 0 "POR7 a timer retired"
  assert_eq_val "$body" aTake none "POR7 a no second settlement"
  assert_eq_val "$body" bExit done "POR7 b exit"
  assert_eq_val "$body" bPre yes "POR7 b readEvent parked before external cancel"
  assert_eq_val "$body" bEvent "error:cancelled" "POR7 b operation cancellation settles cancelled"
  assert_eq_val "$body" bCont 1 "POR7 b measured exactly one settlement"
  assert_eq_val "$body" bPostClosed no "POR7 b cancel leaves closed false"
  assert_eq_val "$body" bPostPeerClosed no "POR7 b cancel leaves peerClosed false"
  assert_eq_val "$body" bPostPeerReset no "POR7 b cancel leaves peerReset false"
  assert_eq_val "$body" cExit done "POR7 c exit"
  assert_eq_val "$body" cPre yes "POR7 c readEvent parked before owner stop"
  assert_eq_val "$body" cEvent "error:closed" "POR7 c owner stop settles closed"
  assert_eq_val "$body" cCont 1 "POR7 c measured continuation count"
  assert_eq_val "$body" dExit done "POR7 d exit"
  assert_eq_val "$body" dCancelResult cancelled "POR7 d selecting task cancelled"
  assert_eq_val "$body" dPreWc 1 "POR7 d parked select waiter before cancel"
  assert_eq_val "$body" dPrePend 1 "POR7 d parked timer pending before cancel"
  assert_eq_val "$body" dCont 0 "POR7 d no select continuation after cancel"
  assert_eq_val "$body" dWc 0 "POR7 d selecting-task cancel withdraws waiter"
  assert_eq_val "$body" dPend 0 "POR7 d selecting-task cancel retires timer"
  assert_eq_val "$body" dRearm "ok:socket:readable:${dSentHex}:${dSentLen}" "POR7 d submitted readEvent retained after task cancel"
  assert_eq_val "$body" dRearmWc 0 "POR7 d re-armed waiter consumed"
  assert_eq_val "$body" dRearmTake none "POR7 d result consumed once"
  [ "$conn4" = 1 ] || setup_error "POR7: peer conn4=${conn4}"
}

check_por8() {
  local body
  run_case POR8
  select_record POR8 body
  local -a fields=(
    aExit bExit
    stateRefusal readRefusal foreignSelect unboundStart unboundSelect sharedPushes
    ownerEvent ownerHex ownerLen ownerErrKind ownerTake
    ownerPostClosed ownerPostWriteShutdown ownerPostPeerClosed ownerPostPeerReset)
  check_fields "$body" POR8 "${fields[@]}"
  local sentHex sentLen
  peer_field sentHex sentHex
  peer_field sentLen sentLen
  assert_eq_val "$body" aExit done "POR8 a exit"
  assert_eq_val "$body" bExit done "POR8 b exit"
  assert_prefix "$body" stateRefusal "error:userError:" "POR8 state foreign lane refused with pinned userError"
  assert_contains "$body" stateRefusal "PinnedConn.state" "POR8 state refusal names operation"
  assert_prefix "$body" readRefusal "error:io:" "POR8 readEvent foreign lane refused with typed .io"
  assert_contains "$body" readRefusal "PinnedConn.readEvent" "POR8 readEvent refusal names operation"
  assert_eq_val "$body" foreignSelect "err:foreignSubmitted:selectOwner:0:0" "POR8 foreign submitted slot typed refusal"
  assert_eq_val "$body" unboundStart "err:noOwnerCapability:Submitted.start" "POR8 unbound Submitted.start refusal"
  assert_eq_val "$body" unboundSelect "err:noOwnerCapability:selectOwner" "POR8 unbound selectOwner refusal"
  assert_eq_val "$body" sharedPushes 0 "POR8 no shared-route push on proxied refusal calls"
  assert_eq_val "$body" ownerEvent readable "POR8 owner-lane success readable"
  assert_eq_val "$body" ownerErrKind none "POR8 owner-lane success no error"
  check_hex_len "$body" ownerHex ownerLen "POR8 owner payload"
  assert_eq_val "$body" ownerHex "$sentHex" "POR8 owner payload matches peer sent hex"
  assert_eq_val "$body" ownerLen "$sentLen" "POR8 owner payload matches peer sent len"
  assert_eq_val "$body" ownerTake "some:5" "POR8 foreign refusal consumed nothing from slot"
  assert_ok_flags_false "$body" ownerPost "POR8 refusals mutate no flag"
}

check_por9() {
  local body
  run_case POR9
  select_record POR9 body
  local -a fields=(
    dExit dEvent dHex dLen dErrKind
    dPostClosed dPostWriteShutdown dPostPeerClosed dPostPeerReset
    eExit e1Event e1Hex e1Len e1ErrKind e2Event e2Hex e2Len e2ErrKind
    ePostClosed ePostWriteShutdown ePostPeerClosed ePostPeerReset
    rExit rEvent rHex rLen rErrKind
    rPostClosed rPostWriteShutdown rPostPeerClosed rPostPeerReset
    pUnbound pSlotTake
    pLoseWinner pLoseMailWc pLoseDataCount pLoseCellStill pLoseDrainData pLoseDrainCtl)
  check_fields "$body" POR9 "${fields[@]}"
  local dSentHex dSentLen eSentHex eSentLen reset
  peer_field dSentHex dSentHex
  peer_field dSentLen dSentLen
  peer_field eSentHex eSentHex
  peer_field eSentLen eSentLen
  peer_field reset reset
  assert_eq_val "$body" dExit done "POR9 data exit"
  assert_eq_val "$body" dEvent readable "POR9 data-only readable"
  assert_eq_val "$body" dErrKind none "POR9 data-only no error"
  check_hex_len "$body" dHex dLen "POR9 data-only payload"
  assert_eq_val "$body" dHex "$dSentHex" "POR9 data payload matches peer"
  assert_eq_val "$body" dLen "$dSentLen" "POR9 data len matches peer"
  assert_eq_val "$body" dPostPeerClosed no "POR9 data-only leaves peerClosed false"
  assert_eq_val "$body" dPostPeerReset no "POR9 data-only leaves peerReset false"
  assert_eq_val "$body" dPostClosed no "POR9 data-only leaves closed false"
  assert_eq_val "$body" dPostWriteShutdown no "POR9 data-only leaves writeShutdown false"
  assert_eq_val "$body" eExit done "POR9 eof exit"
  assert_eq_val "$body" e1Event readable "POR9 eof first readable"
  assert_eq_val "$body" e1ErrKind none "POR9 eof readable no error"
  check_hex_len "$body" e1Hex e1Len "POR9 eof payload"
  assert_eq_val "$body" e1Hex "$eSentHex" "POR9 eof payload matches peer"
  assert_eq_val "$body" e1Len "$eSentLen" "POR9 eof len matches peer"
  assert_eq_val "$body" e2Event peerClose "POR9 eof peerClose"
  assert_eq_val "$body" ePostPeerClosed yes "POR9 eof sets peerClosed"
  assert_eq_val "$body" ePostPeerReset no "POR9 clean EOF leaves peerReset false"
  assert_eq_val "$body" ePostClosed no "POR9 eof leaves closed false"
  assert_eq_val "$body" rExit done "POR9 reset exit"
  assert_eq_val "$body" rEvent peerReset "POR9 reset classification"
  assert_eq_val "$body" rPostPeerReset yes "POR9 reset sets peerReset"
  assert_eq_val "$body" rPostPeerClosed no "POR9 reset leaves peerClosed false"
  [ "$reset" = 1 ] || setup_error "POR9: peer reset=${reset}"
  assert_eq_val "$body" pUnbound "err:noOwnerCapability:selectOwner" "POR9 unbound selectOwner refusal"
  assert_eq_val "$body" pSlotTake "some:9" "POR9 refusal consumed nothing"
  assert_eq_val "$body" pLoseWinner "ok:cell:cell-winner" "POR9 promise wins over losing Mpsc arm"
  assert_eq_val "$body" pLoseMailWc 0 "POR9 losing arm waiter withdrawn"
  assert_eq_val "$body" pLoseDataCount 1 "POR9 losing arm consumes no Mpsc item"
  assert_eq_val "$body" pLoseCellStill "some:cell-winner" "POR9 promise value still present"
  assert_eq_val "$body" pLoseDrainData 77 "POR9 Mpsc data item retained"
  assert_eq_val "$body" pLoseDrainCtl 88 "POR9 Mpsc control item retained"
}

case "$scenario" in
POR1) check_por1 ;;
POR2) check_por2 ;;
POR3) check_por3 ;;
POR4) check_por4 ;;
POR5) check_por5 ;;
POR6) check_por6 ;;
POR7) check_por7 ;;
POR8) check_por8 ;;
POR9) check_por9 ;;
esac
exit 0

#!/usr/bin/env bash
# Multi-chunk read contract checks: see tests/multi-chunk-read-contract.md.
#
#   nix develop -c bash tests/multi-chunk-read-contract.sh MC1 MC2 MC3 MC4
#
# Each case drives a temporary downstream native client against an inline loopback peer that sends the same
# temporary payload file the runner compares the client's returned bytes with. MC1/MC2 use the public TCP
# API; MC3/MC4 use the public TLS API over a loopback connection. Three supporting controls run once in the
# same invocation: an 11-byte stream read at four bytes at a time over TCP and TLS, and a typed-read-error
# detector control whose loopback peer accepts then closes abortively, so the same no-typed-error assertion
# MC1–MC4 apply must reject the actual public read error.
#
# A failure before a scenario's own Then — the build, the temporary driver's compile or link, an absent or
# malformed record, a missing fixture, or a connect/handshake the fixture never answered — is a setup error
# with exit 2. A scenario's own Then that does not hold exits 1. The two are never confused. A watchdog
# bounds a hang; it is not an assertion.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly TLS_RSP=".lake/build/bin/tlsClient.rsp"
readonly WATCHDOG="${LEANIN_WATCHDOG:-120}"
readonly BUILD_TIMEOUT="${LEANIN_BUILD_TIMEOUT:-1800}"
readonly PAYLOAD_BYTES=174947
DRIVER=""
CA=""
peer_pid=""
failures=0

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_TIMEOUT" "$@"; }

tmp="$(mktemp -d)"
cleanup() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record reading —————————————————————————————————————————————————————————————————————————————————————————

# tokens <record> — the |-separated fields of a record, one per line, newline terminated so a `read` loop
# delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field or a repeat of the key.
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

# is_nat <value> — true for a nonempty decimal reading.
is_nat() {
  case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac
}

# bound_field <variable> <key> <record> <what> — bind the record's single nonempty `key` value.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# bound_nat_field <variable> <key> <record> <what> — bind the record's single numeric `key` value.
bound_nat_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  is_nat "$val" ||
    setup_error "$what's $key is not a numeric reading" "record: [$rec]" "$key=$val"
  printf -v "$var" '%s' "$val"
}

# --- the temporary downstream client ————————————————————————————————————————————————————————————————————————

# driver_source <path> — write the temporary Lean driver. It reads the public API only: `Tcp.recv` for the TCP
# cases, `Tcp.connect` + `Tls.start` + `Tls.recv` for the TLS cases. It writes the bytes it received, in call
# order, to the output file and prints one record; the runner owns every assertion.
driver_source() {
  cat >"$1" <<'LEAN'
import LeanIn
import LeanIn.Net
import LeanIn.Net.Tcp
import LeanIn.Net.Tls

open LeanIn

private def ioAct {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def say (line : String) : LeanIn.Task.EAsync IO.Error Unit :=
  ioAct (IO.println line)

private def complain (line : String) : LeanIn.Task.EAsync IO.Error Unit :=
  ioAct (IO.eprintln line)

private def captureIO {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync IO.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def captureNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def captureTls {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Tls.Error α) :
    LeanIn.Task.EAsync IO.Error (Except LeanIn.Net.Tls.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def netText : LeanIn.Net.Error → String
  | .connect m => "connect: " ++ m
  | .dns m     => "dns: " ++ m
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io m      => "io: " ++ m

private def tlsText : LeanIn.Net.Tls.Error → String
  | .connect m => "connect: " ++ m
  | .timeout   => "timeout"
  | .io m      => "io: " ++ m

private def parseNat (s : String) : Nat := s.toNat?.getD 0

private def runTcp (id : String) (port limit : Nat) (out : String) :
    LeanIn.Task.EAsync IO.Error UInt32 := do
  match ← captureIO (LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback port.toUInt16) 5000) with
  | .error e =>
      complain s!"{id}|setup-error=the TCP connect failed: {e}"
      return 2
  | .ok tcp =>
      let mut received : ByteArray := .empty
      let mut count : Nat := 0
      let mut nonempty : Nat := 0
      let mut maxSize : Nat := 0
      let mut eof := false
      let mut failure := false
      let mut guard : Nat := 0
      while !eof && !failure && guard < 4096 do
        guard := guard + 1
        match ← captureIO (LeanIn.Net.Tcp.recv tcp limit.toUInt64) with
        | .error e =>
            failure := true
            complain s!"{id}|read-error={e}"
        | .ok none => eof := true
        | .ok (some bytes) =>
            count := count + 1
            nonempty := if bytes.size > 0 then nonempty + 1 else nonempty
            maxSize := Nat.max maxSize bytes.size
            received := received ++ bytes
      ioAct (IO.FS.writeBinFile out received)
      let errorWord := if failure then "typed" else "none"
      let eofWord := if eof then "yes" else "no"
      say s!"{id}|error={errorWord}|eof={eofWord}|count={count}|nonempty={nonempty}|max={maxSize}|got={received.size}"
      return 0

private def runTls (id host ca : String) (port limit : Nat) (out : String) :
    LeanIn.Task.EAsync IO.Error UInt32 := do
  match ← captureIO (LeanIn.Net.Tcp.connect (LeanIn.Runtime.loopback port.toUInt16) 5000) with
  | .error e =>
      complain s!"{id}|setup-error=the TCP connect failed: {e}"
      return 2
  | .ok tcp =>
      match ← captureTls (LeanIn.Net.Tls.start tcp host { caFile := some ca } 10000) with
      | .error e =>
          complain s!"{id}|setup-error=the TLS handshake failed: {tlsText e}"
          return 2
      | .ok stream =>
          let mut received : ByteArray := .empty
          let mut count : Nat := 0
          let mut nonempty : Nat := 0
          let mut maxSize : Nat := 0
          let mut eof := false
          let mut failure := false
          let mut guard : Nat := 0
          while !eof && !failure && guard < 4096 do
            guard := guard + 1
            match ← captureNet (LeanIn.Net.Tls.recv stream limit.toUInt64) with
            | .error e =>
                failure := true
                complain s!"{id}|read-error={netText e}"
            | .ok none => eof := true
            | .ok (some bytes) =>
                count := count + 1
                nonempty := if bytes.size > 0 then nonempty + 1 else nonempty
                maxSize := Nat.max maxSize bytes.size
                received := received ++ bytes
          ioAct (IO.FS.writeBinFile out received)
          let errorWord := if failure then "typed" else "none"
          let eofWord := if eof then "yes" else "no"
          say s!"{id}|error={errorWord}|eof={eofWord}|count={count}|nonempty={nonempty}|max={maxSize}|got={received.size}"
          return 0

public def main (args : List String) : IO UInt32 := do
  let prog : LeanIn.Task.EAsync IO.Error UInt32 :=
    match args with
    | "tcp" :: id :: port :: limit :: out :: _ =>
        runTcp id (parseNat port) (parseNat limit) out
    | "tls" :: id :: host :: ca :: port :: limit :: out :: _ =>
        runTls id host ca (parseNat port) (parseNat limit) out
    | _ => do
        complain "multi-chunk driver: expected tcp|tls and its positional fields"
        pure (2 : UInt32)
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error UInt32 ← LeanIn.Runtime.run e prog
  LeanIn.Runtime.Io.stop
  match outcome with
  | .ok rc => return rc
  | .error err =>
      IO.eprintln s!"driver-error: {err}"
      return 3
LEAN
}

# build_driver — build the two executables so their response files exist for this tree, then compile the
# temporary driver to C and link it against the TLS response file with its executable main object removed.
build_driver() {
  local link="$tmp/link.rsp"

  bounded_build lake build tcpClient tlsClient >"$tmp/build.log" 2>&1 ||
    setup_error "lake build tcpClient tlsClient failed" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$TLS_RSP" ] ||
    setup_error "missing link response file: $TLS_RSP" "run: nix develop -c lake build tlsClient"

  driver_source "$tmp/MultiChunk.lean"
  bounded lake env lean --stdin -c "$tmp/MultiChunk.c" <"$tmp/MultiChunk.lean" \
    >"$tmp/lean.log" 2>&1 ||
    setup_error "the temporary multi-chunk driver did not compile" "$(tail -n 30 "$tmp/lean.log")"
  [ -s "$tmp/MultiChunk.c" ] || setup_error "the temporary driver produced no C output"

  grep -v 'LeanIn/Exe/TlsClient\.c\.o\.export' "$TLS_RSP" >"$link" ||
    setup_error "could not read the link response file: $TLS_RSP"
  bounded lake env leanc -o "$tmp/multiChunkDriver" "$tmp/MultiChunk.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the temporary driver did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/multiChunkDriver" ] || setup_error "the temporary driver was not produced"
  DRIVER="$tmp/multiChunkDriver"
}

# --- the loopback fixtures ————————————————————————————————————————————————————————————————————————————————————

# make_payload <path> — exactly PAYLOAD_BYTES deterministic bytes, payload[i] = i mod 251.
make_payload() {
  python3 - "$1" "$PAYLOAD_BYTES" <<'PY'
import sys
path, size = sys.argv[1], int(sys.argv[2])
with open(path, "wb") as f:
    f.write(bytes(i % 251 for i in range(size)))
PY
}

# wait_port <path> — print the ephemeral port the peer reported, or fail after a bounded wait.
wait_port() {
  local file="$1"
  for _ in $(seq 1 200); do
    [ -s "$file" ] && head -n 1 "$file" && return 0
    sleep 0.05
  done
  return 1
}

# start_tcp_peer <payload> <portfile> — accept one connection, send the payload, then shut down the write side.
start_tcp_peer() {
  local payload="$1" port_file="$2"
  rm -f "$port_file"
  python3 -u - "$payload" "$port_file" >"$tmp/peer.log" 2>"$tmp/peer.err" <<'PY' &
import socket, sys

payload_file, port_file = sys.argv[1], sys.argv[2]
data = open(payload_file, "rb").read()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
with open(port_file, "w") as f:
    f.write(str(s.getsockname()[1]) + "\n")
conn, _ = s.accept()
conn.sendall(data)
conn.shutdown(socket.SHUT_WR)
conn.settimeout(5.0)
try:
    while conn.recv(4096):
        pass
except OSError:
    pass
conn.close()
s.close()
PY
  peer_pid=$!
}

# start_reset_peer <portfile> — accept one connection, then close it abortively with SO_LINGER zero so the
# client's public read observes a typed reset rather than a clean end of stream.
start_reset_peer() {
  local port_file="$1"
  rm -f "$port_file"
  python3 -u - "$port_file" >"$tmp/peer.log" 2>"$tmp/peer.err" <<'PY' &
import socket, struct, sys

port_file = sys.argv[1]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
with open(port_file, "w") as f:
    f.write(str(s.getsockname()[1]) + "\n")
conn, _ = s.accept()
conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
conn.close()
s.close()
PY
  peer_pid=$!
}

# start_tls_peer <payload> <portfile> <cert> <key> — accept one connection, verify it as TLS, send the payload
# as application data, then a real close_notify.
start_tls_peer() {
  local payload="$1" port_file="$2" cert="$3" key="$4"
  rm -f "$port_file"
  python3 -u - "$payload" "$port_file" "$cert" "$key" >"$tmp/peer.log" 2>"$tmp/peer.err" <<'PY' &
import socket, ssl, sys

payload_file, port_file, cert_file, key_file = sys.argv[1:5]
data = open(payload_file, "rb").read()
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert_file, key_file)
ctx.minimum_version = ssl.TLSVersion.TLSv1_2
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
with open(port_file, "w") as f:
    f.write(str(s.getsockname()[1]) + "\n")
conn, _ = s.accept()
try:
    ss = ctx.wrap_socket(conn, server_side=True)
    ss.sendall(data)
    ss.settimeout(5.0)
    try:
        ss.unwrap()          # sends the close_notify and waits for the peer's own
    except Exception:
        pass
    try:
        ss.close()
    except OSError:
        pass
finally:
    s.close()
PY
  peer_pid=$!
}

stop_peer() {
  if [ -n "$peer_pid" ]; then kill "$peer_pid" 2>/dev/null || true; peer_pid=""; fi
}

# --- the cases ————————————————————————————————————————————————————————————————————————————————————————————————

# assert_case <id> <limit> <payload> <outfile> <record> <min-nonempty> — assert the scenario's own Then from
# the client record, the bytes it wrote, and the same payload file the peer sent.
assert_case() {
  local id="$1" limit="$2" payload="$3" out="$4" rec="$5" min_nonempty="$6"
  local body err eofv count nonempty max got expected

  case "$rec" in
  "$id|"*) body="${rec#*|}" ;;
  *) setup_error "$id: the client record does not begin with its case id" "record: [$rec]" ;;
  esac
  record_is "$body" error eof count nonempty max got ||
    setup_error "$id: the client record is not the expected shape" "record: [$rec]"
  bound_field err error "$body" "$id"
  bound_field eofv eof "$body" "$id"
  bound_nat_field count count "$body" "$id"
  bound_nat_field nonempty nonempty "$body" "$id"
  bound_nat_field max max "$body" "$id"
  bound_nat_field got got "$body" "$id"
  expected="$(wc -c <"$payload")"

  if [ "$err" != none ]; then
    note "$id|FAIL|a typed read error ended the stream before a clean end of stream"
    note "  record: [$rec]"
    sed 's/^/  /' "$tmp/$id.err" >&2
    return 1
  fi
  if [ "$eofv" != yes ]; then
    note "$id|FAIL|the read loop did not reach end of stream"
    note "  record: [$rec]"
    return 1
  fi
  if ! cmp -s "$out" "$payload"; then
    note "$id|FAIL|the received bytes are not the peer's payload, byte for byte"
    cmp "$out" "$payload" 2>&1 | head -n 3 | sed 's/^/  cmp: /' >&2
    note "  record: [$rec] payload-bytes=$expected"
    return 1
  fi
  if [ "$max" -gt "$limit" ]; then
    note "$id|FAIL|a returned result exceeded the requested read size"
    note "  record: [$rec] request=$limit"
    return 1
  fi
  if [ "$nonempty" -lt "$min_nonempty" ]; then
    note "$id|FAIL|fewer nonempty results than the stream requires"
    note "  record: [$rec] required-nonempty=$min_nonempty"
    return 1
  fi
  note "$id|ok|error=$err|eof=$eofv|count=$count|nonempty=$nonempty|max=$max|request=$limit|bytes=$got|payload=$expected"
  return 0
}

# run_case <id> <tcp|tls> <limit> <payload> <min-nonempty> — one fresh peer and client connection.
run_case() {
  local id="$1" kind="$2" limit="$3" payload="$4" min_nonempty="$5"
  local out="$tmp/$id.out" port_file="$tmp/$id.port" port rec rc

  rm -f "$out"
  case "$kind" in
  tcp) start_tcp_peer "$payload" "$port_file" ;;
  tls) start_tls_peer "$payload" "$port_file" "$tmp/certs/server.crt" "$tmp/certs/server.key" ;;
  *) setup_error "unknown case kind: $kind" ;;
  esac
  port="$(wait_port "$port_file")" ||
    setup_error "$id: the loopback fixture did not report its port" "$(cat "$tmp/peer.err")"

  if [ "$kind" = tcp ]; then
    rec="$(bounded "$DRIVER" tcp "$id" "$port" "$limit" "$out" 2>"$tmp/$id.err")"
  else
    rec="$(bounded "$DRIVER" tls "$id" "127.0.0.1" "$CA" "$port" "$limit" "$out" 2>"$tmp/$id.err")"
  fi
  rc=$?
  stop_peer

  case "$rc" in
  0) : ;;
  2) setup_error "$id: the client could not reach the stream boundary" "$(cat "$tmp/$id.err")" ;;
  124) setup_error "$id: the client exceeded its watchdog bound" "$(cat "$tmp/$id.err")" ;;
  *) setup_error "$id: the temporary client exited $rc" "$(cat "$tmp/$id.err")" ;;
  esac

  assert_case "$id" "$limit" "$payload" "$out" "$rec" "$min_nonempty"
}

# run_typed_error_control — C7. The loopback peer accepts and closes abortively, so the public read returns an
# actual typed error. That exact record is then fed to the same assertion path MC1–MC4 use; the control passes
# only when that path rejects it at the typed-error clause. No record is synthesized or injected.
run_typed_error_control() {
  local id=C7 out="$tmp/C7.out" port_file="$tmp/C7.port" port rec rc body err detail det_out det_rc

  rm -f "$out"
  start_reset_peer "$port_file"
  port="$(wait_port "$port_file")" ||
    setup_error "$id: the loopback reset peer did not report its port" "$(cat "$tmp/peer.err")"

  rec="$(bounded "$DRIVER" tcp "$id" "$port" 65536 "$out" 2>"$tmp/$id.err")"
  rc=$?
  stop_peer

  case "$rc" in
  0) : ;;
  2) setup_error "$id: the client could not reach the stream boundary" "$(cat "$tmp/$id.err")" ;;
  124) setup_error "$id: the client exceeded its watchdog bound" "$(cat "$tmp/$id.err")" ;;
  *) setup_error "$id: the temporary client exited $rc" "$(cat "$tmp/$id.err")" ;;
  esac

  case "$rec" in
  "$id|"*) body="${rec#*|}" ;;
  *) setup_error "$id: the client record does not begin with its case id" "record: [$rec]" ;;
  esac
  record_is "$body" error eof count nonempty max got ||
    setup_error "$id: the client record is not the expected shape" "record: [$rec]"
  bound_field err error "$body" "$id"

  if [ "$err" != typed ]; then
    note "$id|FAIL|the public read did not report a typed error"
    note "  record: [$rec]"
    return 1
  fi

  det_rc=0
  det_out="$(assert_case "$id" 65536 "$tmp/payload.bin" "$out" "$rec" 1 2>&1)" || det_rc=$?
  if [ "$det_rc" -eq 1 ] &&
    printf '%s\n' "$det_out" | grep -Fq "$id|FAIL|a typed read error ended the stream"; then
    detail="$(head -n 1 "$tmp/$id.err")"
    note "$id|ok|detector-rejected-typed-error|${detail#"$id|"}|record:$rec"
    return 0
  fi
  note "$id|FAIL|the same no-typed-error assertion path did not reject the actual typed error"
  note "  record: [$rec] detector-exit=$det_rc"
  printf '%s\n' "$det_out" | sed 's/^/  /'
  return 1
}

# --- dispatch —————————————————————————————————————————————————————————————————————————————————————————————————

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected MC1, MC2, MC3 and MC4"
fi
for id in "$@"; do
  case "$id" in
  MC1 | MC2 | MC3 | MC4) : ;;
  *) setup_error "unknown scenario: $id" "expected MC1, MC2, MC3 and MC4" ;;
  esac
done

make_payload "$tmp/payload.bin"
[ "$(wc -c <"$tmp/payload.bin")" -eq "$PAYLOAD_BYTES" ] ||
  setup_error "the deterministic payload writer produced the wrong byte count"
printf 'tcp-control' >"$tmp/tcp-control.bin"
printf 'tls-control' >"$tmp/tls-control.bin"
[ "$(wc -c <"$tmp/tcp-control.bin")" -eq 11 ] ||
  setup_error "the TCP control input is not eleven bytes"
[ "$(wc -c <"$tmp/tls-control.bin")" -eq 11 ] ||
  setup_error "the TLS control input is not eleven bytes"

# shellcheck source=tests/tls-fixture.sh
source "$repo_root/tests/tls-fixture.sh"
tls_generate_certs "$tmp/certs" >"$tmp/openssl.log" 2>&1 ||
  setup_error "the local TLS fixture could not generate its certificate" "$(tail -n 10 "$tmp/openssl.log")"
readonly CA="$tmp/certs/ca.crt"
[ -f "$CA" ] || setup_error "the local TLS fixture left no CA certificate: $CA"

build_driver

for id in "$@"; do
  case "$id" in
  MC1) run_case MC1 tcp 65536 "$tmp/payload.bin" 1 || failures=$((failures + 1)) ;;
  MC2) run_case MC2 tcp 32768 "$tmp/payload.bin" 1 || failures=$((failures + 1)) ;;
  MC3) run_case MC3 tls 65536 "$tmp/payload.bin" 1 || failures=$((failures + 1)) ;;
  MC4) run_case MC4 tls 32768 "$tmp/payload.bin" 1 || failures=$((failures + 1)) ;;
  esac
done

# The supporting controls run once in the same invocation and have no standalone selectors.
run_case C5 tcp 4 "$tmp/tcp-control.bin" 3 || failures=$((failures + 1))
run_case C6 tls 4 "$tmp/tls-control.bin" 3 || failures=$((failures + 1))
run_typed_error_control || failures=$((failures + 1))

if [ "$failures" -ne 0 ]; then
  note "multi-chunk-read-contract: $failures case(s) failed their own Then"
  exit 1
fi
note "multi-chunk-read-contract: all selected cases passed"
exit 0

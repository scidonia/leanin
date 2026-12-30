#!/usr/bin/env bash
# Unix long-lived pinned serve contract: see tests/unix-long-lived-serve-contract.md.
#
#   nix develop -c bash tests/unix-long-lived-serve-contract.sh BASE
#   nix develop -c bash tests/unix-long-lived-serve-contract.sh UL1
#   nix develop -c bash tests/unix-long-lived-serve-contract.sh UL2
#   nix develop -c bash tests/unix-long-lived-serve-contract.sh UL3
#   nix develop -c bash tests/unix-long-lived-serve-contract.sh UL4
#   nix develop -c bash tests/unix-long-lived-serve-contract.sh UL5
#   nix develop -c bash tests/unix-long-lived-serve-contract.sh PROBE
#
# BASE checks the tree this fixture sits in: builds the Lean modules and interpreter loader, compiles an
# absence probe for LeanIn.Runtime.servePinnedListener and LeanIn.Net.Unix.servePinnedListener, runs an
# equivalent-exposure source search, and runs a detector-validity control through the existing public
# Unix.servePinned with a local AF_UNIX peer. Exit 3 when the boundary is absent and the controls hold, exit 1
# when the boundary is present, exit 2 on setup failure. PROBE runs the detector-validity control alone.
#
# UL1-UL5 build the temporary public-API driver from tests/unix-long-lived-serve-contract.lean, stage
# deterministic local Python AF_UNIX peers in a fresh temporary directory, and run one scenario under a watchdog.
#
# Exit statuses:
#   0   the selected scenario's Then and same-run controls hold (or PROBE's control holds)
#   1   the scenario's own Then failed, a shape-valid record disagreed with a peer/control/expected relation, a
#       driver that did not elaborate, or BASE observed the boundary present
#   2   setup only: unknown/missing selector, build/link/loader failure, missing python3, staging failure,
#       missing/repeated/malformed record or field, failed parser/detector self-control, or a failed fixture control
#   3   BASE confirmed the boundary absent: the compile probe, equivalent-exposure search and detector-validity
#       control all hold
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'unix-long-lived-serve-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'unix-long-lived-serve-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly DRIVER_SOURCE="tests/unix-long-lived-serve-contract.lean"
readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-300}"
readonly RSP=".lake/build/bin/tcpClient.rsp"

setup_error() {
  printf 'unix-long-lived-serve-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'unix-long-lived-serve-contract: THEN FAILED: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

watchdog_expired() {
  printf 'unix-long-lived-serve-contract: WATCHDOG EXPIRED: %s did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() {
  printf 'unix-long-lived-serve-contract: TERMINATED: %s was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/unix-long-lived-serve-contract.sh <BASE|UL1|UL2|UL3|UL4|UL5|PROBE>"
scenario="$1"
case "$scenario" in
BASE | UL1 | UL2 | UL3 | UL4 | UL5 | PROBE) : ;;
*) setup_error "unknown scenario '$scenario'" "known: BASE, UL1, UL2, UL3, UL4, UL5, PROBE" ;;
esac

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
peer_pids=()
cleanup() {
  local pid
  for pid in "${peer_pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- strict record grammar and parser self-control ------------------------------------------------

declare -A FIELDS=()
declare -A PEER=()
declare -A PROBE=()

map_reset() {
  case "$1" in
  fields) FIELDS=() ;;
  peer) PEER=() ;;
  probe) PROBE=() ;;
  *) setup_error "internal parser target is unknown: $1" ;;
  esac
}

map_set() {
  case "$1" in
  fields) FIELDS["$2"]="$3" ;;
  peer) PEER["$2"]="$3" ;;
  probe) PROBE["$2"]="$3" ;;
  esac
}

map_get() {
  case "$1" in
  fields) printf '%s' "${FIELDS[$2]-}" ;;
  peer) printf '%s' "${PEER[$2]-}" ;;
  probe) printf '%s' "${PROBE[$2]-}" ;;
  esac
}

record_fail() { # <mode then|setup> <what> <detail>
  if [ "$1" = then ]; then then_failed "$2: $3"; else setup_error "$2: $3"; fi
}

is_uint() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

# parse_exact_into <target fields|peer|probe> <record> <prefix> <what> <mode> <key>...
# Exact expected keys in exact order, key=value with nonempty value, key `[A-Za-z][A-Za-z0-9]*`, no duplicate,
# no extra, no reordering, terminal done=1.
parse_exact_into() {
  local target="$1"
  shift
  local rec="$1" prefix="$2" what="$3" mode="$4"
  shift 4
  local -a keys=("$@")
  map_reset "$target"
  [[ "$rec" == "$prefix"* ]] ||
    record_fail "$mode" "$what" "record is not prefixed [$prefix]: [$rec]"
  local rest="${rec#"$prefix"}"
  [ -n "$rest" ] || record_fail "$mode" "$what" "record carries no fields: [$rec]"
  local tok key val n=0
  while IFS= read -r tok; do
    [ -n "$tok" ] || record_fail "$mode" "$what" "empty field in record: [$rec]"
    case "$tok" in
    *=*) : ;;
    *) record_fail "$mode" "$what" "field without key=value form: [$tok] (record: [$rec])" ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    case "$key" in
    '' | [!A-Za-z]* | *[!A-Za-z0-9]*) record_fail "$mode" "$what" "malformed field key: [$key] (record: [$rec])" ;;
    esac
    [ -n "$val" ] || record_fail "$mode" "$what" "empty value for field $key (record: [$rec])"
    [ "$n" -lt "${#keys[@]}" ] ||
      record_fail "$mode" "$what" "extra field [$tok] (record: [$rec])"
    [ "$key" = "${keys[$n]}" ] ||
      record_fail "$mode" "$what" "field $((n + 1)) is [$key], expected [${keys[$n]}] (record: [$rec])"
    map_set "$target" "$key" "$val"
    n=$((n + 1))
  done < <(printf '%s\n' "$rest" | tr '|' '\n')
  [ "$n" -eq "${#keys[@]}" ] ||
    record_fail "$mode" "$what" "expected ${#keys[@]} fields, found $n (record: [$rec])"
  [ "$(map_get "$target" done)" = 1 ] ||
    record_fail "$mode" "$what" "terminal done=1 is missing (record: [$rec])"
}

self_test_parser() {
  local rec
  ( parse_exact_into fields 'ul|SELF|a=1|b=2|done=1' 'ul|SELF|' 'parser self-control' setup a b done >/dev/null 2>&1 ) ||
    setup_error "parser self-control rejected a canonical driver record"
  ( parse_exact_into peer 'ulPeer|SELF|a=1|done=1' 'ulPeer|SELF|' 'parser self-control' setup a done >/dev/null 2>&1 ) ||
    setup_error "parser self-control rejected a canonical peer record"
  ( parse_exact_into probe 'ulProbe|SELF|role=detector-validity-control|result=ok|done=1' 'ulProbe|SELF|' \
    'parser self-control' setup role result done >/dev/null 2>&1 ) ||
    setup_error "parser self-control rejected a canonical probe record"
  for rec in \
    'ul|SELF|a=1|done=1' \
    'ul|SELF|a=1|a=2|b=2|done=1' \
    'ul|SELF|a=|b=2|done=1' \
    'ul|SELF|b=2|a=1|done=1' \
    'ul|SELF|a=1|b=2|extra=1|done=1' \
    'ul|SELF|a=1|b=2' \
    'ul|SELF|a=1|b=2|done=0' \
    'ul|SELF|a=1|b=2|done=1|done=1' \
    'ul|SELF|1a=x|b=2|done=1'; do
    ( parse_exact_into fields "$rec" 'ul|SELF|' 'parser self-control' setup a b done >/dev/null 2>&1 ) >/dev/null 2>&1
    [ "$?" -ne 0 ] || setup_error "parser self-control accepted a malformed driver record" "record: [$rec]"
  done
  for rec in \
    'ulPeer|SELF|a=1' \
    'ulPeer|SELF|a=1|a=2|done=1' \
    'ulPeer|SELF|a=|done=1' \
    'ulPeer|SELF|b=1|a=1|done=1' \
    'ulPeer|SELF|a=1|extra=1|done=1' \
    'ulPeer|SELF|a=1|done=0'; do
    ( parse_exact_into peer "$rec" 'ulPeer|SELF|' 'parser self-control' setup a done >/dev/null 2>&1 ) >/dev/null 2>&1
    [ "$?" -ne 0 ] || setup_error "parser self-control accepted a malformed peer record" "record: [$rec]"
  done
}

self_test_parser

# --- shared host, hex, peer, and build helpers ----------------------------------------------------

require_host() {
  local cmd
  for cmd in python3 timeout cat wc tr sed grep mktemp awk; do
    command -v "$cmd" >/dev/null 2>&1 || setup_error "host prerequisite command is absent: $cmd"
  done
  command -v "${CC:-cc}" >/dev/null 2>&1 || setup_error "C compiler is absent"
}

[ -f "$DRIVER_SOURCE" ] || setup_error "the driver source is absent: $DRIVER_SOURCE"

hex_of() { # <string> -> utf8 hex
  python3 -c 'import sys;sys.stdout.write(sys.argv[1].encode().hex())' "$1"
}

hex_len() { # <string> -> utf8 byte length
  python3 -c 'import sys;sys.stdout.write(str(len(sys.argv[1].encode())))' "$1"
}

hex_bytes_len() {
  if [ "$1" = empty ]; then printf '0'; else printf '%s' $(( ${#1} / 2 )); fi
}

assert_hex_len() { # <hex> <len> <what>
  local hex="$1" len="$2" what="$3"
  case "$hex" in
  empty)
    [ "$len" = 0 ] || then_failed "$what empty hex has length [$len], expected 0"
    return 0
    ;;
  esac
  case "$hex" in
  *[!0-9a-f]*)
    then_failed "$what hex is not lower-case hexadecimal: [$hex]"
    ;;
  esac
  [ $(( ${#hex} % 2 )) -eq 0 ] || then_failed "$what hex has an odd digit count: [$hex]"
  [ "$len" = $(( ${#hex} / 2 )) ] ||
    then_failed "$what length [$len] is not the byte count ${#hex}/2 of its own hex payload"
}

PEER_PY=$(cat <<'PY'
import os, socket, sys, threading, time

mode = sys.argv[1]
scenario = sys.argv[2]

def conn(path, timeout=30.0):
    last = None
    end = time.time() + timeout
    while True:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.connect(path)
            return s
        except OSError as e:
            last = e
            s.close()
            if time.time() >= end:
                raise last
            time.sleep(0.01)

def read_all(s):
    s.settimeout(30.0)
    data = b""
    try:
        while True:
            b = s.recv(4096)
            if not b:
                return ("closed", data)
            data += b
    except socket.timeout:
        return ("timeout", data)
    except OSError:
        return ("closed", data)

def hexf(b):
    return b.hex() if b else "empty"

def emit(fields):
    sys.stdout.write("ulPeer|%s|%s|done=1\n" % (scenario, "|".join("%s=%s" % kv for kv in fields)))
    sys.stdout.flush()

def path_fields(path):
    return [("pathHex", path.encode().hex()), ("pathLen", len(path.encode()))]

def wait_file(path, timeout=30.0):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.01)
    return False

if mode == "echo1":
    path, reqhex = sys.argv[3], sys.argv[4]
    req = bytes.fromhex(reqhex)
    s = conn(path)
    s.sendall(req)
    st, rep = read_all(s)
    s.close()
    emit([("peer", "1")] + path_fields(path) +
         [("sentHex", hexf(req)), ("sentLen", str(len(req))),
          ("replyHex", hexf(rep)), ("replyLen", str(len(rep))), ("state", st)])
elif mode == "echo2":
    path, r1, r2 = sys.argv[3], sys.argv[4], sys.argv[5]
    s1 = conn(path)
    s2 = conn(path)
    q1 = bytes.fromhex(r1)
    q2 = bytes.fromhex(r2)
    s1.sendall(q1)
    s2.sendall(q2)
    out = [None, None]
    def worker(i, s, req):
        st, rep = read_all(s)
        s.close()
        out[i] = (st, rep, req)
    ts = [threading.Thread(target=worker, args=(0, s1, q1)),
          threading.Thread(target=worker, args=(1, s2, q2))]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    for i, (st, rep, req) in enumerate(out):
        emit([("peer", str(i + 1))] + path_fields(path) +
             [("sentHex", hexf(req)), ("sentLen", str(len(req))),
              ("replyHex", hexf(rep)), ("replyLen", str(len(rep))), ("state", st)])
elif mode == "ul2fail":
    path, r1, r2 = sys.argv[3], sys.argv[4], sys.argv[5]
    s1 = conn(path)
    s2 = conn(path)
    q1 = bytes.fromhex(r1)
    q2 = bytes.fromhex(r2)
    s1.sendall(q1)
    s2.sendall(q2)
    out = [None, None]
    def worker(i, s, req):
        st, rep = read_all(s)
        s.close()
        out[i] = (st, rep, req)
    ts = [threading.Thread(target=worker, args=(0, s1, q1)),
          threading.Thread(target=worker, args=(1, s2, q2))]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    for i, (st, rep, req) in enumerate(out):
        emit([("peer", str(i + 1))] + path_fields(path) +
             [("sentHex", hexf(req)), ("sentLen", str(len(req))),
              ("replyHex", hexf(rep)), ("replyLen", str(len(rep))), ("state", st)])
elif mode == "ul4":
    path, stop_flag, served_flag, second_done = sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
    s1 = conn(path)
    q1 = b"ul4-first\n"
    s1.sendall(q1)
    stop_seen = 1 if wait_file(stop_flag) else 0
    s2 = conn(path)
    q2 = b"ul4-second\n"
    s2.sendall(q2)
    st2, rep2 = read_all(s2)
    s2.close()
    with open(second_done, "w") as f:
        f.write("done\n")
    served_seen = 1 if wait_file(served_flag) else 0
    st1, rep1 = read_all(s1)
    s1.close()
    third = "refused"
    try:
        s3 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s3.settimeout(5.0)
        s3.connect(path)
        third = "open"
        s3.close()
    except OSError:
        third = "refused"
    emit([("peer", "1")] + path_fields(path) +
         [("stopSeen", str(stop_seen)), ("secondDone", "1"), ("servedSeen", str(served_seen)),
          ("first", st1), ("second", st2), ("third", third)])
else:
    sys.exit(2)
PY
)

start_peer() { # <outfile> <errfile> <mode> <scenario> <args...>
  local out="$1" err="$2" mode="$3" scen="$4"
  shift 4
  bounded python3 -u -c "$PEER_PY" "$mode" "$scen" "$@" >"$out" 2>"$err" &
  peer_pids+=("$!")
}

wait_for_nonempty() { # <file> <what> [attempts]
  local file="$1" what="$2" attempts="${3:-1500}" i
  for ((i = 0; i < attempts; i++)); do
    [ -s "$file" ] && return 0
    sleep 0.02
  done
  setup_error "$what did not produce its record" "file: $file" \
    "$(cat "$tmp"/*.err 2>/dev/null || true)"
}

wait_for_lines() { # <file> <count> <what> [attempts]
  local file="$1" count="$2" what="$3" attempts="${4:-1500}" i n=0
  for ((i = 0; i < attempts; i++)); do
    n=0
    [ -f "$file" ] && n="$(grep -c . "$file" || true)"
    [ "$n" -ge "$count" ] && return 0
    sleep 0.02
  done
  setup_error "$what produced $n record line(s), expected $count" "file: $file" \
    "output: [$(cat "$file" 2>/dev/null || true)]" "$(cat "$tmp"/*.err 2>/dev/null || true)"
}

LINK_EXTRA=()

build_inputs() {
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  bounded_build lake build tcpClient LeanIn.Net.Pipe LeanIn.Net.Unix >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient, LeanIn.Net.Pipe and LeanIn.Net.Unix targets did not build" \
      "$(tail -n 30 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
}

prepare_link() {
  local pipe_obj="$repo_root/.lake/build/ir/LeanIn/Net/Pipe.c.o.export"
  local obj found=0
  bounded_build lake build LeanIn.Net.Unix:o LeanIn.Net.Pipe:o tcpClient >"$tmp/objects.log" 2>&1 ||
    setup_error "the LeanIn.Net.Unix and LeanIn.Net.Pipe link objects did not build" "$(tail -n 20 "$tmp/objects.log")"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  LINK_EXTRA=()
  for obj in "$repo_root"/.lake/build/ir/LeanIn/Net/Unix*.c.o.export; do
    [ -e "$obj" ] || continue
    found=1
    LINK_EXTRA+=("$obj")
  done
  [ "$found" -eq 1 ] ||
    setup_error "the Unix-domain module built no link object" \
      "expected $repo_root/.lake/build/ir/LeanIn/Net/Unix.c.o.export"
  [ -f "$pipe_obj" ] || setup_error "missing link input: $pipe_obj" "run: nix develop -c lake build LeanIn.Net.Pipe:o"
  LINK_EXTRA+=("$pipe_obj")
}

build_driver() {
  local rc
  build_inputs
  prepare_link
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/UlDriver.c" \
    <"$DRIVER_SOURCE" >"$tmp/driver-lean.log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the driver compile" "$(tail -n 10 "$tmp/driver-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,60p' "$tmp/driver-lean.log" >&2
    then_failed "the driver did not elaborate against the public listener-generic serve surface"
  fi
  [ -s "$tmp/UlDriver.c" ] || setup_error "the driver produced no C output" "$tmp/UlDriver.c is empty"
  bounded_build lake env leanc -o "$tmp/ulDriver" "$tmp/UlDriver.c" "${LINK_EXTRA[@]}" "@$tmp/link.rsp" \
    >"$tmp/driver-link.log" 2>&1 ||
    setup_error "the driver did not link" "$(tail -n 30 "$tmp/driver-link.log")"
  [ -x "$tmp/ulDriver" ] || setup_error "the driver was not produced" "expected $tmp/ulDriver executable"
}

# --- BASE and PROBE: absence probe, equivalent-exposure search, detector-validity control --------

PROBE_CONTROL_SOURCE=$(cat <<'LEAN'
module

import LeanIn
import LeanIn.Net.Pipe
import LeanIn.Net.Unix

open LeanIn

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def hexField (b : ByteArray) : String :=
  if b.size == 0 then "empty" else hexBytes b

private def ownerIO {α : Type} (pc : LeanIn.Runtime.PinnedConn) (act : IO α) :
    LeanIn.Runtime.Pinned α := do
  match ← LeanIn.Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private partial def recvLineBytes (pc : LeanIn.Runtime.PinnedConn) (acc : ByteArray) :
    LeanIn.Runtime.Pinned ByteArray := do
  let text := String.fromUTF8! acc
  if (text.splitOn "\n").length > 1 then return acc
  match ← LeanIn.Runtime.PinnedConn.recv pc 4096 with
  | some bytes => recvLineBytes pc (acc ++ bytes)
  | none => return acc

public def main (args : List String) : IO UInt32 :=
  match args with
  | [recPath, pathText] => do
      try
        let path := pathText.toUTF8
        let e : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
        let hooks ← Runtime.Hooks.new
        let runs ← Std.Mutex.new (0 : Nat)
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          let req ← recvLineBytes pc ByteArray.empty
          let _ ← ownerIO pc (runs.atomically do modify (fun n => n + 1))
          Runtime.PinnedConn.send pc req
          pure ()
        let (outcome, pathMatch) ← Runtime.withCarrierLoop fun lp => do
          let l ← match ← Runtime.runOn lp e (LeanIn.Net.Unix.listener.bind path) with
            | .ok l => pure l
            | .error err => throw err
          let r ← Runtime.runOn lp e (LeanIn.Net.Unix.servePinned e hooks l 1 body)
          let pathMatch ← match ← Runtime.runOn lp e (LeanIn.Net.Unix.listener.sockName l) with
            | .ok name => pure (name == path)
            | .error _ => pure false
          let _ ← Runtime.runOn lp e (LeanIn.Net.Unix.listener.close l)
          let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
          match r with
          | .ok () => pure ("ok", pathMatch)
          | .error err => pure ("error:" ++ oneLine (toString err), pathMatch)
        let runCount ← runs.atomically do pure (← get)
        let fields := [
          "role=detector-validity-control",
          "result=" ++ outcome,
          s!"pathMatch={if pathMatch then 1 else 0}",
          "bodyRuns=" ++ toString runCount,
          s!"pathHex={hexField path}",
          s!"pathLen={path.size}",
          "done=1"]
        IO.FS.writeFile ⟨recPath⟩ (s!"ulProbe|PROBE|{String.intercalate "|" fields}\n")
        return 0
      catch err => do
        IO.eprintln s!"probe-control: driver error: {err}"
        return 2
  | _ => return 2
LEAN
)

run_detector_control() {
  local det="$tmp/det"
  local path="$det/ul-probe.sock"
  local rec="$det/probe.record"
  local peer_out="$det/peer.out" peer_err="$det/peer.err"
  mkdir -p "$det" || setup_error "cannot create the detector-control directory"
  local rc
  printf '%s\n' "$PROBE_CONTROL_SOURCE" >"$det/ProbeControl.lean"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$det/ProbeControl.c" \
    <"$det/ProbeControl.lean" >"$det/probe-lean.log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the detector-validity control compile" "$(tail -n 10 "$det/probe-lean.log")"
  [ "$rc" -eq 0 ] || setup_error "the detector-validity control source did not compile" "$(tail -n 40 "$det/probe-lean.log")"
  [ -s "$det/ProbeControl.c" ] || setup_error "the detector-validity control produced no C output"
  bounded_build lake env leanc -o "$det/probeControl" "$det/ProbeControl.c" "${LINK_EXTRA[@]}" "@$tmp/link.rsp" \
    >"$det/probe-link.log" 2>&1 ||
    setup_error "the detector-validity control did not link" "$(tail -n 30 "$det/probe-link.log")"
  [ -x "$det/probeControl" ] || setup_error "the detector-validity control was not produced"
  local req_hex
  req_hex="$(hex_of "probe-request
")"
  local sent_hex
  sent_hex="$(python3 -c 'import sys;print(bytes.fromhex(sys.argv[1]).hex())' "$req_hex")"
  start_peer "$peer_out" "$peer_err" echo1 PROBE "$path" "$req_hex"
  bounded "$det/probeControl" "$rec" "$path" >"$det/probe-run.out" 2>"$det/probe-run.err"
  rc=$?
  [ "$rc" -eq 124 ] && watchdog_expired "the detector-validity control" "$(cat "$det/probe-run.out" "$det/probe-run.err" 2>/dev/null)"
  [ "$rc" -ne 137 ] || sigkill_terminated "the detector-validity control"
  [ "$rc" -eq 0 ] ||
    setup_error "the detector-validity control exited $rc" \
      "stdout: $(cat "$det/probe-run.out" 2>/dev/null)" "stderr: $(cat "$det/probe-run.err" 2>/dev/null)"
  [ -f "$rec" ] || setup_error "the detector-validity control wrote no record file"
  mapfile -t _probe_lines <"$rec"
  [ "${#_probe_lines[@]}" -eq 1 ] ||
    setup_error "the detector-validity control wrote ${#_probe_lines[@]} record lines" "record: [$(cat "$rec")]"
  parse_exact_into probe "${_probe_lines[0]}" 'ulProbe|PROBE|' 'detector-validity control record' setup \
    role result pathMatch bodyRuns pathHex pathLen done
  wait_for_nonempty "$peer_out" "the detector-validity control peer"
  mapfile -t _peer_lines <"$peer_out"
  [ "${#_peer_lines[@]}" -eq 1 ] ||
    setup_error "the detector-validity control peer printed ${#_peer_lines[@]} record lines" "output: [$(cat "$peer_out")]"
  parse_exact_into peer "${_peer_lines[0]}" 'ulPeer|PROBE|' 'detector-validity control peer' setup \
    peer pathHex pathLen sentHex sentLen replyHex replyLen state done
  local expected_hex expected_len
  expected_hex="$(hex_of "$path")"
  expected_len="$(hex_len "$path")"
  [ "${PROBE[role]}" = detector-validity-control ] ||
    setup_error "detector-validity control record role is [${PROBE[role]}]"
  [ "${PROBE[result]}" = ok ] ||
    setup_error "detector-validity control did not return ok: [${PROBE[result]}]"
  [ "${PROBE[pathMatch]}" = 1 ] ||
    setup_error "detector-validity control pathMatch is [${PROBE[pathMatch]}], expected 1"
  [ "${PROBE[bodyRuns]}" = 1 ] ||
    setup_error "detector-validity control bodyRuns is [${PROBE[bodyRuns]}], expected 1"
  [ "${PROBE[pathHex]}" = "$expected_hex" ] && [ "${PROBE[pathLen]}" = "$expected_len" ] ||
    setup_error "detector-validity control path bytes do not match the staged path"
  [ "${PEER[state]}" = closed ] ||
    setup_error "detector-validity control peer state is [${PEER[state]}], expected closed"
  [ "${PEER[pathHex]}" = "$expected_hex" ] && [ "${PEER[pathLen]}" = "$expected_len" ] ||
    setup_error "detector-validity control peer path bytes do not match the staged path"
  [ "${PEER[sentHex]}" = "$sent_hex" ] || setup_error "detector-validity control peer sent bytes changed"
  [ "${PEER[replyHex]}" = "${PEER[sentHex]}" ] ||
    setup_error "detector-validity control did not echo the peer's bytes"
  [ "${PEER[replyLen]}" = "${PEER[sentLen]}" ] ||
    setup_error "detector-validity control reply length differs from its sent length"
  note "ulProbe|PROBE|role=detector-validity-control|compile=ok|link=ok|run=ok|result=ok|pathMatch=1|bodyRuns=1|bytesMatch=1|peerClosed=1|done=1"
}

run_base() {
  require_host
  build_inputs
  prepare_link
  local probe_src="$tmp/ProbeAbsent.lean"
  local probe_out="$tmp/probe-absent.log"
  cat >"$probe_src" <<'LEAN'
import LeanIn.Runtime.Net
import LeanIn.Net.Unix

#check LeanIn.Runtime.servePinnedListener
#check LeanIn.Net.Unix.servePinnedListener
LEAN
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" "$probe_src" >"$probe_out" 2>&1
  local prc=$?
  [ "$prc" -eq 124 ] && watchdog_expired "the BASE absence probe" "$(tail -n 10 "$probe_out")"
  if [ "$prc" -eq 0 ]; then
    note "ulBASE|classification=present|probeExit=0|names=LeanIn.Runtime.servePinnedListener,LeanIn.Net.Unix.servePinnedListener"
    note "BASE: the intended public boundary is present in this tree"
    exit 1
  fi
  local name escaped missing=0
  for name in LeanIn.Runtime.servePinnedListener LeanIn.Net.Unix.servePinnedListener; do
    escaped="${name//./\\.}"
    if ! grep -Eq "error\\(lean\\.unknown(Identifier|Constant)\\):.*${escaped}" "$probe_out"; then
      missing=1
    fi
  done
  [ "$missing" -eq 0 ] ||
    setup_error "the absence probe failed for a reason other than unknown new names" "$(tail -n 40 "$probe_out")"
  note "ulBASE|classification=absent|probeExit=$prc|names=LeanIn.Runtime.servePinnedListener,LeanIn.Net.Unix.servePinnedListener"
  while IFS= read -r _line; do
    note "ulBASE|absence-diagnostic|$_line"
  done < <(grep 'error(' "$probe_out" || true)
  local lit_file="$tmp/base-literal.txt" lit_rc=0
  grep -rnF 'servePinnedListener' LeanIn >"$lit_file" 2>/dev/null || lit_rc=$?
  local lit_count
  lit_count="$(wc -l <"$lit_file" | tr -d ' ')"
  note "BASE literal absence search:"
  note "  grep -rnF 'servePinnedListener' LeanIn"
  note "  exit $lit_rc; $lit_count matching line(s)"
  if [ "$lit_count" -ne 0 ]; then
    sed 's/^/    /' "$lit_file"
    then_failed "BASE found servePinnedListener in this tree; the boundary is present"
  fi
  [ "$lit_rc" -eq 1 ] || setup_error "the BASE literal absence search did not complete as a clean no-match search" "exit: $lit_rc"
  local equiv_file="$tmp/base-equiv.txt" equiv_rc=0
  awk '
    function check() {
      if (inDef && buf ~ /(^|[^A-Za-z_])Listener([^A-Za-z_]|$)/ && buf ~ /count\?/ && buf ~ /announce/)
        printf "%s:%d: %s\n", file, start, head
    }
    /^def / { check(); inDef=1; file=FILENAME; start=FNR; head=$0; buf=$0; n=0; next }
    { if (inDef) { if (n < 5) { buf = buf "\n" $0; n++ } else { check(); inDef=0 } } }
    END { check() }
  ' LeanIn/Runtime/Net.lean LeanIn/Net/Unix.lean >"$equiv_file" 2>/dev/null || equiv_rc=$?
  local equiv_count
  equiv_count="$(wc -l <"$equiv_file" | tr -d ' ')"
  note "BASE equivalent-exposure search (definitions taking Listener with count? and announce):"
  note "  awk scan of def signatures in LeanIn/Runtime/Net.lean and LeanIn/Net/Unix.lean"
  note "  exit $equiv_rc; $equiv_count matching definition(s)"
  if [ "$equiv_count" -ne 0 ]; then
    sed 's/^/    /' "$equiv_file"
    then_failed "BASE found a listener-generic count?/announce serve definition under another name"
  fi
  [ "$equiv_rc" -eq 0 ] || setup_error "the equivalent-exposure search failed" "exit: $equiv_rc"
  local sig_out="$tmp/base-signatures.txt"
  {
    grep -nA3 -H '^def servePinned (lp : Io.CarrierLoop)' LeanIn/Runtime/Net.lean || true
    grep -nA3 -H '^def servePinnedJoin ' LeanIn/Runtime/Net.lean || true
    grep -nA3 -H '^def Conn\.servePinned ' LeanIn/Runtime/Net.lean || true
    grep -nA3 -H '^def serveShared ' LeanIn/Runtime/Net.lean || true
    grep -nA3 -H '^def serveSingleOwner ' LeanIn/Runtime/Net.lean || true
    grep -nA3 -H '^def serveRehomed ' LeanIn/Runtime/Net.lean || true
    grep -nA3 -H '^def servePinned ' LeanIn/Net/Unix.lean || true
  } >"$sig_out"
  local rt_pinned rt_join unix_pinned conn_pinned shared single rehomed
  rt_pinned="$(grep -c '^LeanIn/Runtime/Net.lean:[0-9]*:def servePinned (lp : Io.CarrierLoop)' "$sig_out" || true)"
  rt_join="$(grep -c '^LeanIn/Runtime/Net.lean:[0-9]*:def servePinnedJoin ' "$sig_out" || true)"
  conn_pinned="$(grep -c '^LeanIn/Runtime/Net.lean:[0-9]*:def Conn\.servePinned ' "$sig_out" || true)"
  shared="$(grep -c '^LeanIn/Runtime/Net.lean:[0-9]*:def serveShared ' "$sig_out" || true)"
  single="$(grep -c '^LeanIn/Runtime/Net.lean:[0-9]*:def serveSingleOwner ' "$sig_out" || true)"
  rehomed="$(grep -c '^LeanIn/Runtime/Net.lean:[0-9]*:def serveRehomed ' "$sig_out" || true)"
  unix_pinned="$(grep -c '^LeanIn/Net/Unix.lean:[0-9]*:def servePinned ' "$sig_out" || true)"
  note "BASE existing-route search control:"
  note "  Runtime.servePinned=$rt_pinned Runtime.servePinnedJoin=$rt_join Conn.servePinned=$conn_pinned"
  note "  Runtime.serveShared=$shared Runtime.serveSingleOwner=$single Runtime.serveRehomed=$rehomed"
  note "  Unix.servePinned=$unix_pinned"
  for _count in "$rt_pinned" "$rt_join" "$conn_pinned" "$shared" "$single" "$rehomed" "$unix_pinned"; do
    is_uint "$_count" && [ "$_count" -gt 0 ] ||
      setup_error "the BASE existing-route search control was not positive" "$(cat "$sig_out")"
  done
  grep -A2 '^def servePinned (lp : Io.CarrierLoop)' LeanIn/Runtime/Net.lean | grep -q 'addr : Std.Net.SocketAddress' ||
    setup_error "the BASE existing-route control did not find Runtime.servePinned's address shape"
  if grep -A2 '^def servePinned (lp : Io.CarrierLoop)' LeanIn/Runtime/Net.lean | grep -q 'l : Listener'; then
    setup_error "the BASE existing-route control found Runtime.servePinned taking a Listener"
  fi
  sed 's/^/    /' "$sig_out"
  run_detector_control
  note "ulBASE|classification=absent|absent-search=0|equivalent-exposure=0|detector-validity-control=ok|done=1"
  exit 3
}

if [ "$scenario" = BASE ]; then
  run_base
fi

require_host
if [ "$scenario" = PROBE ]; then
  build_inputs
  prepare_link
  run_detector_control
  exit 0
fi

# --- driver record validation and scenario assertions --------------------------------------------

validate_serve_group() { # <prefix> — validates <prefix>Outcome/Refusal/FailureKind/FailureText
  local p="$1"
  local o r k t
  o="${FIELDS[${p}Outcome]}"
  r="${FIELDS[${p}Refusal]}"
  k="${FIELDS[${p}FailureKind]}"
  t="${FIELDS[${p}FailureText]}"
  case "$o" in
  ok)
    [ "$r" = - ] && [ "$k" = - ] && [ "$t" = - ] ||
      setup_error "the $scenario record's $p arm ok carries refusal/failure fields"
    ;;
  refused)
    case "$r" in nonOwner | unregisteredThread | stoppedLane) : ;; *) setup_error "the $scenario record's $p refusal is [$r]" ;; esac
    [ "$k" = - ] && [ "$t" = - ] ||
      setup_error "the $scenario record's $p arm refused carries failure fields"
    ;;
  failed)
    [ "$r" = - ] || setup_error "the $scenario record's $p arm failed carries a refusal"
    case "$k" in userError | otherError) : ;; *) setup_error "the $scenario record's $p failure kind is [$k]" ;; esac
    [ "$t" != - ] || setup_error "the $scenario record's $p arm failed has no failure text"
    ;;
  io-error)
    [ "$r" = - ] || setup_error "the $scenario record's $p arm io-error carries a refusal"
    case "$k" in userError | otherError) : ;; *) setup_error "the $scenario record's $p io-error kind is [$k]" ;; esac
    [ "$t" != - ] || setup_error "the $scenario record's $p arm io-error has no failure text"
    ;;
  *) setup_error "the $scenario record's $p outcome is [$o]" ;;
  esac
}

expected_driver_keys() {
  KEYS=()
  case "$1" in
  UL1)
    KEYS=(loopOwnerTid callerTid announceCalls announcePathHex announcePathLen announceRoute
      serveOutcome serveRefusal serveFailureKind serveFailureText
      body1Runs body1EntryTid body1Parked body1ParkResult body1RecvTid body1SendTid
      body1RequestHex body1RequestLen body1SentHex body1SentLen
      body2Runs body2Entered body2EntryTid body2RecvTid body2SendTid
      body2RequestHex body2RequestLen body2SentHex body2SentLen
      overlap pathAbsentAfter rebindOutcome rebindPathMatches rebindPathHex rebindPathLen error done)
    ;;
  UL2)
    KEYS=(loopOwnerTid callerTid failLoopOwnerTid
      retServeOutcome retServeRefusal retServeFailureKind retServeFailureText
      retAnnounceCalls retAnnouncePathHex retAnnouncePathLen retAnnounceRoute
      retBodyRuns retBodyTid retRecvTid retSendTid retRequestHex retRequestLen retSentHex retSentLen
      retPathAbsent retRebindOutcome retRebindPathMatches retRebindPathHex retRebindPathLen
      failServeOutcome failServeRefusal failServeFailureKind failServeFailureText
      failAnnounceCalls failAnnouncePathHex failAnnouncePathLen failAnnounceRoute
      failBody1Runs failBody1Tid failBody1Parked failBody1RequestHex failBody1RequestLen
      failBody2Runs failBody2Tid failBody2Parked failBody2RequestLen
      failBodyRuns failRunsAtMarker failReturnedBeforeRelease failBody2DoneAtReturn
      failPathAbsent failRebindOutcome failRebindPathMatches failRebindPathHex failRebindPathLen
      error done)
    ;;
  UL3)
    KEYS=(loopOwnerTid callerTid
      serveAOutcome serveARefusal serveAFailureKind serveAFailureText
      aAnnounceCalls aAnnouncePathHex aAnnouncePathLen aAnnounceRoute aBodyRuns aPathExistsAfter
      rebindOutcome rebindPathMatches rebindPathHex rebindPathLen
      serveBOutcome serveBRefusal serveBFailureKind serveBFailureText
      bAnnounceCalls bAnnouncePathHex bAnnouncePathLen bAnnounceRoute bBodyRuns bPathExistsAfter
      bReplacementHex bReplacementLen error done)
    ;;
  UL4)
    KEYS=(loopOwnerTid callerTid announceCalls announcePathHex announcePathLen announceRoute
      serveOutcome serveRefusal serveFailureKind serveFailureText
      bodyRuns bodyEntryTid firstAwaitResult stoppingAtBodyReturn bodyPendingWhileStopped
      returnedBeforeRelease bodyDoneAtReturn stoppingAfter pendingAfter pathAbsentAfter error done)
    ;;
  UL5)
    KEYS=(loopOwnerTid callerTid helperTid probePathHex probePathLen
      probeSockNameHex probeSockNameLen probeOccupied probeCloseOutcome
      probeRebindOutcome probeRebindPathMatches probeRebindPathHex probeRebindPathLen
      nonOwnerOutcome nonOwnerRefusal nonOwnerFailureKind nonOwnerFailureText
      nonOwnerAnnounceCalls nonOwnerBodyRuns
      unboundOutcome unboundRefusal unboundFailureKind unboundFailureText
      unboundAnnounceCalls unboundBodyRuns
      unregisteredOutcome unregisteredRefusal unregisteredFailureKind unregisteredFailureText
      unregisteredAnnounceCalls unregisteredBodyRuns
      stoppedOutcome stoppedRefusal stoppedFailureKind stoppedFailureText
      stoppedAnnounceCalls stoppedBodyRuns
      announceFailureKind announceFailureText announceFailurePathHex announceFailurePathLen
      announceFailureAnnounceCalls announceFailureBodyRuns announceFailurePathAbsent
      announceFailureRebindOutcome announceFailureRebindPathMatches announceFailureRebindPathHex
      announceFailureRebindPathLen
      controlServeOutcome controlServeRefusal controlServeFailureKind controlServeFailureText
      controlAnnounceCalls controlAnnouncePathHex controlAnnouncePathLen controlAnnounceRoute
      controlBodyRuns controlBodyTid controlPathAbsent controlRebindOutcome
      controlRebindPathMatches controlRebindPathHex controlRebindPathLen error done)
    ;;
  *) setup_error "no driver record grammar for $1" ;;
  esac
}

validate_uint_fields() {
  local k
  for k in "$@"; do
    is_uint "${FIELDS[$k]}" || setup_error "the $scenario record's $k is not a decimal observation: [${FIELDS[$k]}]"
  done
}

validate_bit_fields() {
  local k
  for k in "$@"; do
    case "${FIELDS[$k]}" in 0 | 1) : ;; *) setup_error "the $scenario record's $k is not 0 or 1: [${FIELDS[$k]}]" ;; esac
  done
}

validate_driver_fields() {
  local id="$1"
  case "$id" in
  UL1)
    validate_serve_group serve
    validate_uint_fields loopOwnerTid callerTid announceCalls announcePathLen
    validate_uint_fields body1Runs body1RequestLen body1SentLen body2Runs body2RequestLen body2SentLen
    validate_uint_fields rebindPathLen
    validate_bit_fields body1Parked body2Entered overlap pathAbsentAfter rebindPathMatches
    case "${FIELDS[announceRoute]}" in exclusive | reuseport | handoff) : ;; *) setup_error "UL1 announceRoute is [${FIELDS[announceRoute]}]" ;; esac
    ;;
  UL2)
    validate_serve_group retServe
    validate_serve_group failServe
    validate_uint_fields loopOwnerTid callerTid failLoopOwnerTid
    validate_uint_fields retAnnounceCalls retAnnouncePathLen retBodyRuns
    validate_uint_fields retRequestLen retSentLen retRebindPathLen
    validate_uint_fields failAnnounceCalls failAnnouncePathLen
    validate_uint_fields failBody1Runs failBody1RequestLen failBody2Runs failBody2RequestLen
    validate_uint_fields failBodyRuns failRunsAtMarker failRebindPathLen
    validate_bit_fields retPathAbsent retRebindPathMatches
    validate_bit_fields failBody1Parked failBody2Parked failReturnedBeforeRelease
    validate_bit_fields failBody2DoneAtReturn failPathAbsent failRebindPathMatches
    ;;
  UL3)
    validate_serve_group serveA
    validate_serve_group serveB
    validate_uint_fields loopOwnerTid callerTid aAnnounceCalls aAnnouncePathLen aBodyRuns
    validate_uint_fields rebindPathLen bAnnounceCalls bAnnouncePathLen bBodyRuns bReplacementLen
    validate_bit_fields aPathExistsAfter rebindPathMatches bPathExistsAfter
    ;;
  UL4)
    validate_serve_group serve
    validate_uint_fields loopOwnerTid callerTid announceCalls announcePathLen bodyRuns pendingAfter
    validate_bit_fields stoppingAtBodyReturn bodyPendingWhileStopped returnedBeforeRelease
    validate_bit_fields bodyDoneAtReturn stoppingAfter pathAbsentAfter
    ;;
  UL5)
    validate_serve_group nonOwner
    validate_serve_group unbound
    validate_serve_group unregistered
    validate_serve_group stopped
    validate_serve_group controlServe
    validate_uint_fields loopOwnerTid callerTid probePathLen probeSockNameLen
    validate_uint_fields nonOwnerAnnounceCalls nonOwnerBodyRuns
    validate_uint_fields unboundAnnounceCalls unboundBodyRuns
    validate_uint_fields unregisteredAnnounceCalls unregisteredBodyRuns
    validate_uint_fields stoppedAnnounceCalls stoppedBodyRuns
    validate_uint_fields announceFailurePathLen announceFailureAnnounceCalls announceFailureBodyRuns
    validate_uint_fields controlAnnounceCalls controlAnnouncePathLen controlBodyRuns
    validate_bit_fields probeOccupied probeRebindPathMatches announceFailurePathAbsent
    validate_bit_fields announceFailureRebindPathMatches controlPathAbsent controlRebindPathMatches
    ;;
  esac
}

read_driver_record() { # <recfile> <scenario>
  local recfile="$1" id="$2" content
  [ -f "$recfile" ] || setup_error "$id: the driver wrote no record file ($recfile)"
  content="$(cat "$recfile" 2>/dev/null || true)"
  [ -n "$content" ] || setup_error "$id: the driver record file is empty"
  local -a lines=()
  mapfile -t lines <<<"$content"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "$id: the driver wrote ${#lines[@]} record lines" "content: [$content]"
  expected_driver_keys "$id"
  parse_exact_into fields "${lines[0]}" "ul|$id|" "the $id driver record" setup "${KEYS[@]}"
  validate_driver_fields "$id"
}

expect_field() { # <key> <expected> <what>
  [ "${FIELDS[$1]}" = "$2" ] ||
    then_failed "$3: $1 is [${FIELDS[$1]}], expected [$2]"
}

expect_same() { # <k1> <k2> <what>
  [ "${FIELDS[$1]}" = "${FIELDS[$2]}" ] ||
    then_failed "$3: $1 is [${FIELDS[$1]}], $2 is [${FIELDS[$2]}]"
}

expect_peer_field() { # <peer_assoc_key-prefixed?> Use PEER for current peer: <key> <expected> <what>
  [ "${PEER[$1]}" = "$2" ] ||
    then_failed "$3: peer $1 is [${PEER[$1]}], expected [$2]"
}

parse_peer_line() { # <line> <scenario> <what> <keys...>
  local line="$1" id="$2" what="$3"
  shift 3
  parse_exact_into peer "$line" "ulPeer|$id|" "$what" setup "$@"
}

# Run the driver and capture stdout/stderr/record.
run_driver_capture() { # <scenario> <args...>
  local id="$1"
  shift
  local out="$tmp/$id.driver.out" err="$tmp/$id.driver.err" rc
  bounded "$tmp/ulDriver" "$id" "$tmp/$id.record" "$@" >"$out" 2>"$err"
  rc=$?
  case "$rc" in
  0) : ;;
  124) watchdog_expired "the $id driver" "stdout: [$(cat "$out" 2>/dev/null)]" "stderr: [$(cat "$err" 2>/dev/null)]" ;;
  137) sigkill_terminated "the $id driver" "stdout: [$(cat "$out" 2>/dev/null)]" "stderr: [$(cat "$err" 2>/dev/null)]" ;;
  *)
    setup_error "the $id driver exited $rc without a classified record" \
      "stdout: [$(cat "$out" 2>/dev/null)]" "stderr: [$(cat "$err" 2>/dev/null)]"
    ;;
  esac
}

# --- scenarios -----------------------------------------------------------------------------------

run_ul1() {
  local path="$tmp/ul1.sock" req1 req2 req1_hex req2_hex
  local peer1="$tmp/ul1.peer1" peer1_err="$tmp/ul1.peer1.err"
  local peer2="$tmp/ul1.peer2" peer2_err="$tmp/ul1.peer2.err"
  req1="ul1-request-one
"
  req2="ul1-request-two
"
  req1_hex="$(hex_of "$req1")"
  req2_hex="$(hex_of "$req2")"
  build_driver
  start_peer "$peer1" "$peer1_err" echo2 UL1 "$path" "$req1_hex" "$req2_hex"
  run_driver_capture UL1 "$path"
  read_driver_record "$tmp/UL1.record" UL1
  local path_hex path_len
  path_hex="$(hex_of "$path")"
  path_len="$(hex_len "$path")"
  wait_for_lines "$peer1" 2 "the UL1 peers"
  mapfile -t plines <"$peer1"
  [ "${#plines[@]}" -eq 2 ] || setup_error "UL1 peers printed ${#plines[@]} record lines, expected 2" "output: [$(cat "$peer1")]"
  local peer_line1="${plines[0]}" peer_line2="${plines[1]}"
  local p1_path_hex p1_path_len p1_sent_hex p1_sent_len p1_reply_hex p1_reply_len p1_state
  parse_peer_line "$peer_line1" UL1 "the UL1 peer 1" peer pathHex pathLen sentHex sentLen replyHex replyLen state done
  p1_path_hex="${PEER[pathHex]}" p1_path_len="${PEER[pathLen]}"
  p1_sent_hex="${PEER[sentHex]}" p1_sent_len="${PEER[sentLen]}"
  p1_reply_hex="${PEER[replyHex]}" p1_reply_len="${PEER[replyLen]}" p1_state="${PEER[state]}"
  local p2_path_hex p2_path_len p2_sent_hex p2_sent_len p2_reply_hex p2_reply_len p2_state
  parse_peer_line "$peer_line2" UL1 "the UL1 peer 2" peer pathHex pathLen sentHex sentLen replyHex replyLen state done
  p2_path_hex="${PEER[pathHex]}" p2_path_len="${PEER[pathLen]}"
  p2_sent_hex="${PEER[sentHex]}" p2_sent_len="${PEER[sentLen]}"
  p2_reply_hex="${PEER[replyHex]}" p2_reply_len="${PEER[replyLen]}" p2_state="${PEER[state]}"
  expect_field serveOutcome ok "UL1"
  expect_field serveRefusal - "UL1"
  expect_field serveFailureKind - "UL1"
  expect_field serveFailureText - "UL1"
  expect_field announceCalls 1 "UL1"
  expect_field announcePathHex "$path_hex" "UL1"
  expect_field announcePathLen "$path_len" "UL1"
  expect_field announceRoute exclusive "UL1"
  [ "${FIELDS[announcePathHex]}" = "$p1_path_hex" ] && [ "${FIELDS[announcePathHex]}" = "$p2_path_hex" ] ||
    then_failed "UL1: announced path does not equal both peers' own path"
  expect_same loopOwnerTid callerTid "UL1"
  expect_field body1Runs 1 "UL1"
  expect_field body2Runs 1 "UL1"
  expect_field body1Parked 1 "UL1"
  expect_field body1ParkResult value "UL1"
  expect_field body2Entered 1 "UL1"
  expect_field overlap 1 "UL1"
  expect_same body1EntryTid loopOwnerTid "UL1 body 1 entry thread"
  expect_same body1RecvTid loopOwnerTid "UL1 body 1 recv thread"
  expect_same body1SendTid loopOwnerTid "UL1 body 1 send thread"
  expect_same body2EntryTid loopOwnerTid "UL1 body 2 entry thread"
  expect_same body2RecvTid loopOwnerTid "UL1 body 2 recv thread"
  expect_same body2SendTid loopOwnerTid "UL1 body 2 send thread"
  assert_hex_len "${FIELDS[body1RequestHex]}" "${FIELDS[body1RequestLen]}" "UL1 body 1 request"
  assert_hex_len "${FIELDS[body1SentHex]}" "${FIELDS[body1SentLen]}" "UL1 body 1 sent"
  assert_hex_len "${FIELDS[body2RequestHex]}" "${FIELDS[body2RequestLen]}" "UL1 body 2 request"
  assert_hex_len "${FIELDS[body2SentHex]}" "${FIELDS[body2SentLen]}" "UL1 body 2 sent"
  assert_hex_len "$p1_sent_hex" "$p1_sent_len" "UL1 peer 1 sent"
  assert_hex_len "$p1_reply_hex" "$p1_reply_len" "UL1 peer 1 reply"
  assert_hex_len "$p2_sent_hex" "$p2_sent_len" "UL1 peer 2 sent"
  assert_hex_len "$p2_reply_hex" "$p2_reply_len" "UL1 peer 2 reply"
  [ "${FIELDS[body1RequestHex]}" = "$p1_sent_hex" ] ||
    then_failed "UL1: body 1 received [${FIELDS[body1RequestHex]}], not its client's sent [$p1_sent_hex]"
  [ "${FIELDS[body1SentHex]}" = "$p1_reply_hex" ] ||
    then_failed "UL1: body 1 sent [${FIELDS[body1SentHex]}], not the peer's received [$p1_reply_hex]"
  [ "${FIELDS[body1SentHex]}" = "${FIELDS[body1RequestHex]}" ] ||
    then_failed "UL1: body 1 did not echo its own received bytes"
  [ "${FIELDS[body2RequestHex]}" = "$p2_sent_hex" ] ||
    then_failed "UL1: body 2 received [${FIELDS[body2RequestHex]}], not its client's sent [$p2_sent_hex]"
  [ "${FIELDS[body2SentHex]}" = "$p2_reply_hex" ] ||
    then_failed "UL1: body 2 sent [${FIELDS[body2SentHex]}], not the peer's received [$p2_reply_hex]"
  [ "${FIELDS[body2SentHex]}" = "${FIELDS[body2RequestHex]}" ] ||
    then_failed "UL1: body 2 did not echo its own received bytes"
  [ "$p1_state" = closed ] || then_failed "UL1: peer 1 connection state is [$p1_state], expected closed"
  [ "$p2_state" = closed ] || then_failed "UL1: peer 2 connection state is [$p2_state], expected closed"
  expect_field pathAbsentAfter 1 "UL1"
  expect_field rebindOutcome ok "UL1"
  expect_field rebindPathMatches 1 "UL1"
  expect_field rebindPathHex "$path_hex" "UL1"
  expect_field rebindPathLen "$path_len" "UL1"
  expect_field error none "UL1"
  note "unix-long-lived-serve-contract|UL1|serve=ok|announceCalls=1|path=exclusive|bodies=2|overlap=1|rebind=ok|pathAbsent=1"
}

run_ul2() {
  local ret_path="$tmp/ul2-ret.sock" fail_path="$tmp/ul2-fail.sock"
  local fail_marker="$tmp/ul2.fail-marker" served_flag="$tmp/ul2.served"
  local ret_req="ul2-return-request
"
  local fail_req1="ul2-fail-one
"
  local fail_req2="ul2-fail-two
"
  local ret_hex fail_req1_hex fail_req2_hex ret_peer ret_peer_err fail_peer fail_peer_err
  ret_hex="$(hex_of "$ret_req")"
  fail_req1_hex="$(hex_of "$fail_req1")"
  fail_req2_hex="$(hex_of "$fail_req2")"
  ret_peer="$tmp/ul2.ret.peer" ret_peer_err="$tmp/ul2.ret.peer.err"
  fail_peer="$tmp/ul2.fail.peer" fail_peer_err="$tmp/ul2.fail.peer.err"
  build_driver
  start_peer "$ret_peer" "$ret_peer_err" echo1 UL2 "$ret_path" "$ret_hex"
  start_peer "$fail_peer" "$fail_peer_err" ul2fail UL2 "$fail_path" "$fail_req1_hex" "$fail_req2_hex"
  run_driver_capture UL2 "$ret_path" "$fail_path" "$fail_marker" "$served_flag"
  read_driver_record "$tmp/UL2.record" UL2
  local ret_path_hex ret_path_len fail_path_hex fail_path_len
  ret_path_hex="$(hex_of "$ret_path")" ret_path_len="$(hex_len "$ret_path")"
  fail_path_hex="$(hex_of "$fail_path")" fail_path_len="$(hex_len "$fail_path")"
  wait_for_nonempty "$ret_peer" "the UL2 return-arm peer"
  wait_for_lines "$fail_peer" 2 "the UL2 failure-arm peers"
  [ -f "$fail_marker" ] || then_failed "UL2: the failure marker file was not written"
  [ "$(cat "$fail_marker")" = ul2-body-failure ] ||
    then_failed "UL2: the failure marker content is [$(cat "$fail_marker")], expected [ul2-body-failure]"
  # Return arm is the same-run affirmative control read before the failure arm.
  mapfile -t rlines <"$ret_peer"
  [ "${#rlines[@]}" -eq 1 ] || setup_error "UL2 return peer printed ${#rlines[@]} record lines" "output: [$(cat "$ret_peer")]"
  parse_peer_line "${rlines[0]}" UL2 "the UL2 return peer" peer pathHex pathLen sentHex sentLen replyHex replyLen state done
  local rp_path_hex="${PEER[pathHex]}" rp_path_len="${PEER[pathLen]}"
  local rp_sent_hex="${PEER[sentHex]}" rp_sent_len="${PEER[sentLen]}"
  local rp_reply_hex="${PEER[replyHex]}" rp_reply_len="${PEER[replyLen]}" rp_state="${PEER[state]}"
  expect_field retServeOutcome ok "UL2 return arm"
  expect_field retServeRefusal - "UL2 return arm"
  expect_field retServeFailureKind - "UL2 return arm"
  expect_field retServeFailureText - "UL2 return arm"
  expect_field retAnnounceCalls 1 "UL2 return arm"
  expect_field retAnnouncePathHex "$ret_path_hex" "UL2 return arm"
  expect_field retAnnouncePathLen "$ret_path_len" "UL2 return arm"
  expect_field retAnnounceRoute exclusive "UL2 return arm"
  expect_field retBodyRuns 1 "UL2 return arm"
  expect_same retBodyTid loopOwnerTid "UL2 return arm body tid"
  expect_same retRecvTid loopOwnerTid "UL2 return arm recv tid"
  expect_same retSendTid loopOwnerTid "UL2 return arm send tid"
  assert_hex_len "${FIELDS[retRequestHex]}" "${FIELDS[retRequestLen]}" "UL2 return request"
  assert_hex_len "${FIELDS[retSentHex]}" "${FIELDS[retSentLen]}" "UL2 return sent"
  assert_hex_len "$rp_sent_hex" "$rp_sent_len" "UL2 return peer sent"
  assert_hex_len "$rp_reply_hex" "$rp_reply_len" "UL2 return peer reply"
  [ "${FIELDS[retRequestHex]}" = "$rp_sent_hex" ] || then_failed "UL2 return arm request bytes differ from peer sent"
  [ "${FIELDS[retSentHex]}" = "$rp_reply_hex" ] || then_failed "UL2 return arm sent bytes differ from peer received"
  [ "${FIELDS[retSentHex]}" = "${FIELDS[retRequestHex]}" ] || then_failed "UL2 return arm did not echo"
  [ "$rp_state" = closed ] || then_failed "UL2 return arm peer state is [$rp_state], expected closed"
  expect_field retPathAbsent 1 "UL2 return arm"
  expect_field retRebindOutcome ok "UL2 return arm"
  expect_field retRebindPathMatches 1 "UL2 return arm"
  expect_field retRebindPathHex "$ret_path_hex" "UL2 return arm"
  expect_field retRebindPathLen "$ret_path_len" "UL2 return arm"
  # Failure arm.
  mapfile -t flines <"$fail_peer"
  [ "${#flines[@]}" -eq 2 ] || setup_error "UL2 failure peers printed ${#flines[@]} record lines" "output: [$(cat "$fail_peer")]"
  local fp1_path_hex fp1_path_len fp1_sent_hex fp1_sent_len fp1_reply_hex fp1_reply_len fp1_state
  parse_peer_line "${flines[0]}" UL2 "the UL2 failure peer 1" peer pathHex pathLen sentHex sentLen replyHex replyLen state done
  fp1_path_hex="${PEER[pathHex]}" fp1_path_len="${PEER[pathLen]}"
  fp1_sent_hex="${PEER[sentHex]}" fp1_sent_len="${PEER[sentLen]}"
  fp1_reply_hex="${PEER[replyHex]}" fp1_reply_len="${PEER[replyLen]}" fp1_state="${PEER[state]}"
  local fp2_path_hex fp2_path_len fp2_sent_hex fp2_sent_len fp2_reply_hex fp2_reply_len fp2_state
  parse_peer_line "${flines[1]}" UL2 "the UL2 failure peer 2" peer pathHex pathLen sentHex sentLen replyHex replyLen state done
  fp2_path_hex="${PEER[pathHex]}" fp2_path_len="${PEER[pathLen]}"
  fp2_sent_hex="${PEER[sentHex]}" fp2_sent_len="${PEER[sentLen]}"
  fp2_reply_hex="${PEER[replyHex]}" fp2_reply_len="${PEER[replyLen]}" fp2_state="${PEER[state]}"
  expect_field failServeOutcome failed "UL2 failure arm"
  expect_field failServeRefusal - "UL2 failure arm"
  expect_field failServeFailureKind userError "UL2 failure arm"
  expect_field failServeFailureText ul2-body-failure "UL2 failure arm"
  expect_field failAnnounceCalls 1 "UL2 failure arm"
  expect_field failAnnouncePathHex "$fail_path_hex" "UL2 failure arm"
  expect_field failAnnouncePathLen "$fail_path_len" "UL2 failure arm"
  expect_field failAnnounceRoute exclusive "UL2 failure arm"
  expect_field failBody1Runs 1 "UL2 failure arm"
  expect_field failBody2Runs 1 "UL2 failure arm"
  expect_same failBody1Tid failLoopOwnerTid "UL2 failure arm body 1 tid"
  expect_same failBody2Tid failLoopOwnerTid "UL2 failure arm body 2 tid"
  expect_same failLoopOwnerTid loopOwnerTid "UL2 failure arm loop owner"
  expect_same loopOwnerTid callerTid "UL2 caller and loop owner"
  expect_field failBody1Parked 1 "UL2 failure arm"
  expect_field failBody2Parked 1 "UL2 failure arm"
  expect_field failBodyRuns 2 "UL2 failure arm"
  expect_field failRunsAtMarker 2 "UL2 failure arm"
  assert_hex_len "${FIELDS[failBody1RequestHex]}" "${FIELDS[failBody1RequestLen]}" "UL2 failure body 1 request"
  assert_hex_len "$fp1_sent_hex" "$fp1_sent_len" "UL2 failure peer 1 sent"
  assert_hex_len "$fp2_sent_hex" "$fp2_sent_len" "UL2 failure peer 2 sent"
  [ "${FIELDS[failBody1RequestHex]}" = "$fp1_sent_hex" ] || then_failed "UL2 failure arm body 1 request differs from peer 1 sent"
  [ "$fp1_state" = closed ] || then_failed "UL2 failure arm peer 1 state is [$fp1_state], expected closed"
  [ "$fp2_state" = closed ] || then_failed "UL2 failure arm peer 2 state is [$fp2_state], expected closed"
  [ "$fp1_path_hex" = "$fail_path_hex" ] && [ "$fp2_path_hex" = "$fail_path_hex" ] ||
    then_failed "UL2 failure arm peers' path differs from the staged path"
  expect_field failReturnedBeforeRelease 0 "UL2 failure arm"
  expect_field failBody2DoneAtReturn 1 "UL2 failure arm"
  expect_field failPathAbsent 1 "UL2 failure arm"
  expect_field failRebindOutcome ok "UL2 failure arm"
  expect_field failRebindPathMatches 1 "UL2 failure arm"
  expect_field failRebindPathHex "$fail_path_hex" "UL2 failure arm"
  expect_field failRebindPathLen "$fail_path_len" "UL2 failure arm"
  expect_field error none "UL2"
  note "unix-long-lived-serve-contract|UL2|return=ok|failure=userError:ul2-body-failure|bodyRuns=2|drained=1|rebind=ok|pathAbsent=1"
}

ul3_detector() { # <aExists> <bExists> <bHex> <expectedHex> — path-presence detector used with a near-miss self-control
  [ "$1" = 0 ] && [ "$2" = 1 ] && [ "$3" = "$4" ]
}

run_ul3() {
  local path_a="$tmp/ul3-a.sock" path_b="$tmp/ul3-b.sock"
  local replacement="ul3-replacement
"
  local replacement_hex replacement_len
  replacement_hex="$(hex_of "$replacement")"
  replacement_len="$(hex_len "$replacement")"
  build_driver
  run_driver_capture UL3 "$path_a" "$path_b"
  read_driver_record "$tmp/UL3.record" UL3
  local path_a_hex path_a_len path_b_hex path_b_len
  path_a_hex="$(hex_of "$path_a")" path_a_len="$(hex_len "$path_a")"
  path_b_hex="$(hex_of "$path_b")" path_b_len="$(hex_len "$path_b")"
  expect_field serveAOutcome ok "UL3 path A"
  expect_field serveARefusal - "UL3 path A"
  expect_field aAnnounceCalls 1 "UL3 path A"
  expect_field aAnnouncePathHex "$path_a_hex" "UL3 path A"
  expect_field aAnnouncePathLen "$path_a_len" "UL3 path A"
  expect_field aAnnounceRoute exclusive "UL3 path A"
  expect_field aBodyRuns 0 "UL3 path A"
  expect_field aPathExistsAfter 0 "UL3 path A"
  expect_field rebindOutcome ok "UL3 path A"
  expect_field rebindPathMatches 1 "UL3 path A"
  expect_field rebindPathHex "$path_a_hex" "UL3 path A"
  expect_field rebindPathLen "$path_a_len" "UL3 path A"
  expect_field serveBOutcome ok "UL3 path B"
  expect_field serveBRefusal - "UL3 path B"
  expect_field bAnnounceCalls 1 "UL3 path B"
  expect_field bAnnouncePathHex "$path_b_hex" "UL3 path B"
  expect_field bAnnouncePathLen "$path_b_len" "UL3 path B"
  expect_field bAnnounceRoute exclusive "UL3 path B"
  expect_field bBodyRuns 0 "UL3 path B"
  expect_field bPathExistsAfter 1 "UL3 path B"
  assert_hex_len "${FIELDS[bReplacementHex]}" "${FIELDS[bReplacementLen]}" "UL3 path B replacement"
  [ "${FIELDS[bReplacementHex]}" = "$replacement_hex" ] ||
    then_failed "UL3: path B replacement content is [${FIELDS[bReplacementHex]}], expected [$replacement_hex]"
  [ "${FIELDS[bReplacementLen]}" = "$replacement_len" ] ||
    then_failed "UL3: path B replacement length is [${FIELDS[bReplacementLen]}], expected [$replacement_len]"
  expect_field error none "UL3"
  ul3_detector "${FIELDS[aPathExistsAfter]}" "${FIELDS[bPathExistsAfter]}" "${FIELDS[bReplacementHex]}" "$replacement_hex" ||
    then_failed "UL3: the path-presence detector rejected the observed path states"
  # Same-invocation near-miss control for the path-presence detector.
  if ul3_detector 1 1 "$replacement_hex" "$replacement_hex"; then
    setup_error "UL3 near-miss detector accepted path A present after the applied close"
  fi
  if ul3_detector 0 0 "$replacement_hex" "$replacement_hex"; then
    setup_error "UL3 near-miss detector accepted path B absent after an identity-mismatched close"
  fi
  if ul3_detector 0 1 "00" "$replacement_hex"; then
    setup_error "UL3 near-miss detector accepted changed replacement content"
  fi
  note "unix-long-lived-serve-contract|UL3|serveA=ok|serveB=ok|announceCalls=1|bodyRuns=0|pathA=absent|pathB=preserved|rebind=ok"
}

run_ul4() {
  local path="$tmp/ul4.sock" stop_flag="$tmp/ul4.stop" served_flag="$tmp/ul4.served" second_done="$tmp/ul4.seconddone"
  local peer_out="$tmp/ul4.peer" peer_err="$tmp/ul4.peer.err"
  build_driver
  start_peer "$peer_out" "$peer_err" ul4 UL4 "$path" "$stop_flag" "$served_flag" "$second_done"
  run_driver_capture UL4 "$path" "$stop_flag" "$served_flag" "$second_done"
  read_driver_record "$tmp/UL4.record" UL4
  local path_hex path_len
  path_hex="$(hex_of "$path")" path_len="$(hex_len "$path")"
  wait_for_nonempty "$peer_out" "the UL4 peer"
  mapfile -t plines <"$peer_out"
  [ "${#plines[@]}" -eq 1 ] || setup_error "UL4 peer printed ${#plines[@]} record lines" "output: [$(cat "$peer_out")]"
  parse_peer_line "${plines[0]}" UL4 "the UL4 peer" peer pathHex pathLen stopSeen secondDone servedSeen first second third done
  local peer_path_hex="${PEER[pathHex]}" peer_path_len="${PEER[pathLen]}"
  local stop_seen="${PEER[stopSeen]}" second_done_field="${PEER[secondDone]}"
  local served_seen="${PEER[servedSeen]}" first_state="${PEER[first]}"
  local second_state="${PEER[second]}" third_state="${PEER[third]}"
  expect_field serveOutcome refused "UL4"
  expect_field serveRefusal stoppedLane "UL4"
  expect_field serveFailureKind - "UL4"
  expect_field serveFailureText - "UL4"
  expect_field announceCalls 1 "UL4"
  expect_field announcePathHex "$path_hex" "UL4"
  expect_field announcePathLen "$path_len" "UL4"
  expect_field announceRoute exclusive "UL4"
  [ "$peer_path_hex" = "$path_hex" ] && [ "$peer_path_len" = "$path_len" ] ||
    then_failed "UL4: peer path differs from the staged path and announced path"
  expect_same loopOwnerTid callerTid "UL4"
  expect_field bodyRuns 1 "UL4"
  expect_same bodyEntryTid loopOwnerTid "UL4 body entry thread"
  expect_field firstAwaitResult error "UL4"
  expect_field stoppingAtBodyReturn 1 "UL4"
  expect_field bodyPendingWhileStopped 1 "UL4"
  expect_field returnedBeforeRelease 0 "UL4"
  expect_field bodyDoneAtReturn 1 "UL4"
  expect_field stoppingAfter 1 "UL4"
  expect_field pendingAfter 0 "UL4"
  expect_field pathAbsentAfter 1 "UL4"
  expect_field error none "UL4"
  [ "$stop_seen" = 1 ] || then_failed "UL4: peer stopSeen is [$stop_seen], expected 1"
  [ "$second_done_field" = 1 ] || then_failed "UL4: peer secondDone is [$second_done_field], expected 1"
  [ "$served_seen" = 1 ] || then_failed "UL4: peer servedSeen is [$served_seen], expected 1"
  [ "$first_state" = closed ] || then_failed "UL4: peer first connection state is [$first_state], expected closed"
  [ "$second_state" = closed ] || then_failed "UL4: peer second connection state is [$second_state], expected closed"
  [ "$third_state" = refused ] || then_failed "UL4: peer third connection state is [$third_state], expected refused"
  note "unix-long-lived-serve-contract|UL4|serve=refused:stoppedLane|bodyRuns=1|drained=1|pending=0|pathAbsent=1|third=refused"
}

run_ul5() {
  local probe_path="$tmp/ul5-probe.sock" fail_path="$tmp/ul5-fail.sock" control_path="$tmp/ul5-control.sock"
  local ctl_req="ul5-control-request
"
  local ctl_hex peer_out peer_err
  ctl_hex="$(hex_of "$ctl_req")"
  peer_out="$tmp/ul5.ctl.peer" peer_err="$tmp/ul5.ctl.peer.err"
  build_driver
  start_peer "$peer_out" "$peer_err" echo1 UL5 "$control_path" "$ctl_hex"
  run_driver_capture UL5 "$probe_path" "$fail_path" "$control_path"
  read_driver_record "$tmp/UL5.record" UL5
  expect_field error none "UL5"
  local probe_hex probe_len fail_hex fail_len control_hex control_len
  probe_hex="$(hex_of "$probe_path")" probe_len="$(hex_len "$probe_path")"
  fail_hex="$(hex_of "$fail_path")" fail_len="$(hex_len "$fail_path")"
  control_hex="$(hex_of "$control_path")" control_len="$(hex_len "$control_path")"
  expect_field probePathHex "$probe_hex" "UL5"
  expect_field probePathLen "$probe_len" "UL5"
  # Pre-start refusals.
  expect_field nonOwnerOutcome refused "UL5 nonOwner"
  expect_field nonOwnerRefusal nonOwner "UL5 nonOwner"
  expect_field nonOwnerAnnounceCalls 0 "UL5 nonOwner"
  expect_field nonOwnerBodyRuns 0 "UL5 nonOwner"
  expect_field unboundOutcome refused "UL5 unbound"
  expect_field unboundRefusal nonOwner "UL5 unbound"
  expect_field unboundAnnounceCalls 0 "UL5 unbound"
  expect_field unboundBodyRuns 0 "UL5 unbound"
  expect_field unregisteredOutcome refused "UL5 unregistered"
  expect_field unregisteredRefusal unregisteredThread "UL5 unregistered"
  expect_field unregisteredAnnounceCalls 0 "UL5 unregistered"
  expect_field unregisteredBodyRuns 0 "UL5 unregistered"
  expect_field stoppedOutcome refused "UL5 stopped"
  expect_field stoppedRefusal stoppedLane "UL5 stopped"
  expect_field stoppedAnnounceCalls 0 "UL5 stopped"
  expect_field stoppedBodyRuns 0 "UL5 stopped"
  # Probe listener lifetime after the refusals.
  expect_field probeSockNameHex "$probe_hex" "UL5 probe listener"
  expect_field probeSockNameLen "$probe_len" "UL5 probe listener"
  expect_field probeOccupied 1 "UL5 probe listener"
  expect_field probeCloseOutcome ok "UL5 probe listener"
  expect_field probeRebindOutcome ok "UL5 probe listener"
  expect_field probeRebindPathMatches 1 "UL5 probe listener"
  expect_field probeRebindPathHex "$probe_hex" "UL5 probe listener"
  expect_field probeRebindPathLen "$probe_len" "UL5 probe listener"
  # Announce failure rollback.
  expect_field announceFailureKind userError "UL5 announce failure"
  expect_field announceFailureText ul5-announce-refused "UL5 announce failure"
  expect_field announceFailurePathHex "$fail_hex" "UL5 announce failure"
  expect_field announceFailurePathLen "$fail_len" "UL5 announce failure"
  expect_field announceFailureAnnounceCalls 1 "UL5 announce failure"
  expect_field announceFailureBodyRuns 0 "UL5 announce failure"
  expect_field announceFailurePathAbsent 1 "UL5 announce failure"
  expect_field announceFailureRebindOutcome ok "UL5 announce failure"
  expect_field announceFailureRebindPathMatches 1 "UL5 announce failure"
  expect_field announceFailureRebindPathHex "$fail_hex" "UL5 announce failure"
  expect_field announceFailureRebindPathLen "$fail_len" "UL5 announce failure"
  # Accepted control.
  expect_field controlServeOutcome ok "UL5 control"
  expect_field controlServeRefusal - "UL5 control"
  expect_field controlServeFailureKind - "UL5 control"
  expect_field controlServeFailureText - "UL5 control"
  expect_field controlAnnounceCalls 1 "UL5 control"
  expect_field controlAnnouncePathHex "$control_hex" "UL5 control"
  expect_field controlAnnouncePathLen "$control_len" "UL5 control"
  expect_field controlAnnounceRoute exclusive "UL5 control"
  expect_field controlBodyRuns 1 "UL5 control"
  expect_same controlBodyTid loopOwnerTid "UL5 control body tid"
  expect_same loopOwnerTid callerTid "UL5 caller and loop owner"
  expect_field controlPathAbsent 1 "UL5 control"
  expect_field controlRebindOutcome ok "UL5 control"
  expect_field controlRebindPathMatches 1 "UL5 control"
  expect_field controlRebindPathHex "$control_hex" "UL5 control"
  expect_field controlRebindPathLen "$control_len" "UL5 control"
  wait_for_nonempty "$peer_out" "the UL5 control peer"
  mapfile -t plines <"$peer_out"
  [ "${#plines[@]}" -eq 1 ] || setup_error "UL5 control peer printed ${#plines[@]} record lines" "output: [$(cat "$peer_out")]"
  parse_peer_line "${plines[0]}" UL5 "the UL5 control peer" peer pathHex pathLen sentHex sentLen replyHex replyLen state done
  local cp_path_hex="${PEER[pathHex]}" cp_path_len="${PEER[pathLen]}"
  local cp_sent_hex="${PEER[sentHex]}" cp_sent_len="${PEER[sentLen]}"
  local cp_reply_hex="${PEER[replyHex]}" cp_reply_len="${PEER[replyLen]}" cp_state="${PEER[state]}"
  [ "$cp_path_hex" = "$control_hex" ] && [ "$cp_path_len" = "$control_len" ] ||
    then_failed "UL5 control peer path differs from the staged path"
  assert_hex_len "$cp_sent_hex" "$cp_sent_len" "UL5 control peer sent"
  assert_hex_len "$cp_reply_hex" "$cp_reply_len" "UL5 control peer reply"
  [ "$cp_sent_hex" = "$ctl_hex" ] || then_failed "UL5 control peer sent bytes changed"
  [ "$cp_reply_hex" = "$cp_sent_hex" ] || then_failed "UL5 control body did not echo the peer's bytes"
  [ "$cp_state" = closed ] || then_failed "UL5 control peer state is [$cp_state], expected closed"
  note "unix-long-lived-serve-contract|UL5|refusals=4|probeListener=untouched|announceFailure=rolledBack|control=ok"
}

case "$scenario" in
UL1) run_ul1 ;;
UL2) run_ul2 ;;
UL3) run_ul3 ;;
UL4) run_ul4 ;;
UL5) run_ul5 ;;
esac

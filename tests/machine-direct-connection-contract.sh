#!/usr/bin/env bash
# shellcheck disable=SC2016 # MD7 pins literal markdown phrases containing backticks; single quotes keep them literal
#
# Single-owner machine-direct connection contract. See tests/machine-direct-connection-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD1
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD2
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD3
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD4
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD5
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD6
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD7
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD8
#   nix develop -c bash tests/machine-direct-connection-contract.sh MD9
#
# MD7 is the pure file-text documentation and measurement-record pin over the committed docs and
# docs/PERFORMANCE.md §17, §18, §19, §20, §21 and §22; it builds and executes nothing.
#
# The non-asserting measurement mode prints callgrind/paired records for docs/PERFORMANCE.md §17:
#   nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --help
#   nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE \
#     --workload echo --side head --tree . --out /tmp/mdmeasure --conns 1 --rounds 1000 --payload 1024
#
# The non-asserting source mode writes the embedded ordinary MEASURE caller source without compiling or running it:
#   nix develop -c bash tests/machine-direct-connection-contract.sh SOURCE \
#     --workload ordinary-echo --side head --out /tmp/d254-echo.lean
#
# MD1-MD6, MD8 and MD9 compile a temporary public LeanIn caller from an embedded heredoc into mktemp
# scratch, link it against the checkout's objects through the `controls` link response (minus the
# controls export), and drive it with a deterministic local loopback client. No tracked Lean source is
# written. MD7 reads tracked documentation as text only. No scenario reaches an external service, model,
# external network or live clock as evidence; a bounded watchdog only turns a hang into a setup error.
#
# Exit status: 0 the selected scenario's Then holds, MEASURE printed its record or SOURCE wrote its
# source; 1 the selected scenario's own Then failed; 2 a setup error before or around the assertion (build, compile or link
# failure, missing executable, unknown selector, missing or malformed record, absent expected record,
# missing measurement tool, or watchdog expiry).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'setup error: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly selector="${1:-}"
case "$selector" in
  MD1 | MD2 | MD3 | MD4 | MD5 | MD6 | MD7 | MD8 | MD9) ;;
  MEASURE) ;;
  SOURCE) ;;
  *)
    printf 'setup error: usage: %s MD1|MD2|MD3|MD4|MD5|MD6|MD7|MD8|MD9|MEASURE|SOURCE [options]\n' "$0" >&2
    exit 2
    ;;
esac

readonly build_watchdog="${LEANIN_MD_BUILD_WATCHDOG:-1800}"
readonly watchdog="${LEANIN_MD_WATCHDOG:-120}"
readonly announce_bound="${LEANIN_MD_ANNOUNCE_BOUND:-30}"
readonly client_bound="${LEANIN_MD_CLIENT_BOUND:-30}"
readonly marker_bound="${LEANIN_MD_MARKER_BOUND:-20}"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/machine-direct-connection-contract.XXXXXX")" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
client_pid=""
aux_pid=""
cleanup() {
  local pid
  for pid in "$caller_pid" "$client_pid" "$aux_pid"; do
    if [ -n "$pid" ]; then
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$selector" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s Then failed: %s\n' "$selector" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# tokens <record> — the |-separated fields of a record, one per line, newline terminated.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — the value of the record's single nonempty `key=` field; nonzero when the key is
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in
# that order, each nonempty and once.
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

hex_of() {
  printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n'
}

hex_field() {
  local h
  h="$(hex_of "$1")"
  if [ -n "$h" ]; then printf '%s' "$h"; else printf '-'; fi
}

bool_text() {
  if [ "$1" = "true" ] || [ "$1" = "1" ]; then printf '1'; else printf '0'; fi
}

# one_complete_record <log> <prefix> — print the payload of the single record line starting with <prefix>,
# rejecting absent or repeated records as setup errors.
one_complete_record() {
  local log="$1" prefix="$2" count line
  count="$(grep -c "^${prefix}|" "$log" 2>/dev/null || true)"
  [ "$count" -eq 1 ] ||
    setup_error "expected exactly one ${prefix}| record, saw ${count}" \
      "log: $(tr '\n' ' ' <"$log" 2>/dev/null | cut -c1-500)"
  line="$(grep "^${prefix}|" "$log" | head -n 1)"
  local tag="${prefix}|"
  printf '%s' "${line#"$tag"}"
}

# parse_addr <announce-file> — sets addr_port from the announced loopback address; a malformed announced
# value is the route's own output and reported by the caller as a Then failure.
parse_addr() {
  local file="$1" text port
  addr_port=""
  addr_problem=""
  if [ ! -s "$file" ] || [ -n "$(tail -c 1 "$file" 2>/dev/null)" ]; then
    addr_problem="no complete announced address"
    return 1
  fi
  text="$(head -n 1 "$file" 2>/dev/null)"
  case "$text" in
  127.0.0.1:*) port="${text#127.0.0.1:}" ;;
  *)
    addr_problem="announced address [$text] is not a loopback address"
    return 1
    ;;
  esac
  case "$port" in
  '' | *[!0-9]*)
    addr_problem="announced address [$text] has no numeric port"
    return 1
    ;;
  esac
  addr_port="$port"
  return 0
}

# wait_announce <file> <pid> <bound> — wait for either the announce file or the caller's exit.
wait_announce() {
  local file="$1" pid="$2" bound="$3" deadline=$((SECONDS + $3))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -s "$file" ] && [ -z "$(tail -c 1 "$file" 2>/dev/null)" ]; then
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -s "$file" ] && [ -z "$(tail -c 1 "$file" 2>/dev/null)" ] && return 0
  return 1
}

write_common_lean() {
  local file="$1"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def orDash (text : String) : String :=
  if text.isEmpty then "-" else oneLine text

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def boolText (b : Bool) : String := if b then "1" else "0"

private def offset (ms : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ms

private def writeMarker (dir name : String) : IO Unit :=
  IO.FS.writeFile ⟨dir ++ "/" ++ name⟩ (name ++ "\n")

private def markerIs (dir name : String) : IO Bool := do
  try
    let text ← IO.FS.readFile ⟨dir ++ "/" ++ name⟩
    pure (text == name ++ "\n")
  catch _ => pure false

private partial def waitMarker (dir name : String) (remaining : Nat) : IO Unit := do
  if ← markerIs dir name then
    pure ()
  else if remaining == 0 then
    throw (IO.userError s!"the {name} marker was not observed within the bound")
  else do
    IO.sleep 1
    waitMarker dir name (remaining - 1)

private def addrText (addr : Std.Net.SocketAddress) : String :=
  match addr with
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def runVmNow {α : Type} (m : Runtime.VM α) : IO α := do
  let cell ← IO.Promise.new (α := Option α)
  Runtime.VM.runAsync m (fun v => IO.Promise.resolve (some v) cell)
  match ← IO.wait (IO.Promise.result? cell) with
  | some (some v) => pure v
  | _ => throw (IO.userError "the VM machine completed with no value")

end MachineDirectContract
LEAN
}

# prepare_caller <source.lean> <out-executable> — build controls/link response and compile+link the caller.
prepare_caller() {
  local src="$1" exe="$2" cfile="$tmp/caller.c" rsp="$tmp/link.rsp" out_rsp
  local bdir="$repo_root/.lake/build/bin"
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "lake build controls failed" "$(tail -n 20 "$tmp/build.log")"
  out_rsp="$bdir/controls.rsp"
  [ -f "$out_rsp" ] ||
    setup_error "missing link response file: $out_rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$out_rsp" >"$rsp" ||
    setup_error "could not filter the link response: $out_rsp"
  bounded_build lake env lean --stdin -c "$cfile" <"$src" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 30 "$tmp/lean.log")"
  [ -s "$cfile" ] ||
    setup_error "the scenario caller produced no C output" "expected nonempty $cfile"
  bounded_build lake env leanc -o "$exe" "$cfile" "@$rsp" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$exe" ] ||
    setup_error "the scenario caller was not produced" "expected $exe to be executable"
}

write_client_py() {
  local file="$1"
  cat >"$file" <<'PY'
import socket
import sys
import time


def mark_present(marker_dir, name):
    try:
        with open(marker_dir + "/" + name, "r", encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        return False
    return text.endswith("\n") and text[:-1] == name


def wait_markers(marker_dir, names, bound):
    deadline = time.monotonic() + bound
    for name in names:
        while True:
            if mark_present(marker_dir, name):
                break
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.01)
    return True


def main():
    mode = sys.argv[1]
    if mode == "simple":
        port = int(sys.argv[2])
        marker_dir = sys.argv[3]
        wait_csv = sys.argv[4]
        send_hex = sys.argv[5]
        bound = float(sys.argv[6])
        names = [n for n in wait_csv.split(",") if n]
        sock = socket.socket()
        try:
            sock.settimeout(bound)
            sock.connect(("127.0.0.1", port))
        except OSError as err:
            sys.stderr.write("client: the serving listener refused the connection: %s\n" % (err,))
            sys.exit(3)
        if names and not wait_markers(marker_dir, names, bound):
            try:
                sock.close()
            except OSError:
                pass
            sys.stdout.write("client|result=missing-marker|len=0|hex=-\n")
            sys.stdout.flush()
            return
        if send_hex:
            try:
                sock.sendall(bytes.fromhex(send_hex))
                sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
        buf = b""
        result = "eof"
        deadline = time.monotonic() + bound
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                sys.stderr.write("client: read bound expired before EOF\n")
                sys.exit(4)
            sock.settimeout(remaining)
            try:
                chunk = sock.recv(4096)
            except socket.timeout:
                sys.stderr.write("client: read bound expired before EOF\n")
                sys.exit(4)
            except OSError:
                result = "reset"
                break
            if not chunk:
                result = "eof"
                break
            buf += chunk
        try:
            sock.close()
        except OSError:
            pass
        sys.stdout.write("client|result=%s|len=%d|hex=%s\n" % (result, len(buf), buf.hex() or "-"))
        sys.stdout.flush()
        return
    if mode == "echo":
        port = int(sys.argv[2])
        conns = int(sys.argv[3])
        rounds = int(sys.argv[4])
        payload = int(sys.argv[5])
        bound = float(sys.argv[6])
        chunk = bytes((i % 251) + 1 for i in range(payload))
        for _ in range(conns):
            sock = socket.socket()
            sock.settimeout(bound)
            sock.connect(("127.0.0.1", port))
            for _ in range(rounds):
                sock.sendall(chunk)
                got = b""
                while len(got) < payload:
                    part = sock.recv(payload - len(got))
                    if not part:
                        sys.stderr.write("client: EOF before full echo\n")
                        sys.exit(4)
                    got += part
                if got != chunk:
                    sys.stderr.write("client: echo payload mismatch\n")
                    sys.exit(6)
            sock.close()
        sys.stdout.write("client|echo=ok|conns=%d|rounds=%d|payload=%d\n" % (conns, rounds, payload))
        sys.stdout.flush()
        return
    if mode == "h1":
        port = int(sys.argv[2])
        conns = int(sys.argv[3])
        rounds = int(sys.argv[4])
        payload = int(sys.argv[5])
        bound = float(sys.argv[6])
        expected = bytes([0x41]) * payload
        for _ in range(conns):
            sock = socket.socket()
            sock.settimeout(bound)
            sock.connect(("127.0.0.1", port))
            for _ in range(rounds):
                sock.sendall(b"r")
                got = b""
                while len(got) < payload:
                    part = sock.recv(payload - len(got))
                    if not part:
                        sys.stderr.write("client: EOF before full h1 response\n")
                        sys.exit(4)
                    got += part
                if got != expected:
                    sys.stderr.write("client: h1 response payload mismatch\n")
                    sys.exit(6)
            sock.close()
        sys.stdout.write("client|h1=ok|conns=%d|rounds=%d|payload=%d\n" % (conns, rounds, payload))
        sys.stdout.flush()
        return
    sys.stderr.write("client: unknown mode %s\n" % (mode,))
    sys.exit(2)


if __name__ == "__main__":
    main()
PY
}

# start_caller <exe> <log> <args...> — run the caller in the background and wait for its announce file.
start_caller_and_wait_addr() {
  local exe="$1" log="$2" announce="$3"
  shift 3
  rm -f "$announce" "$log"
  timeout -k 5 "$watchdog" "$exe" "$@" >"$log" 2>&1 &
  caller_pid=$!
  if ! wait_announce "$announce" "$caller_pid" "$announce_bound"; then
    kill -TERM "$caller_pid" 2>/dev/null || true
    wait "$caller_pid" 2>/dev/null || true
    caller_pid=""
    setup_error "the caller neither announced a loopback address nor stopped within ${announce_bound}s" \
      "log: $(tr '\n' ' ' <"$log" 2>/dev/null | cut -c1-500)"
  fi
  if ! parse_addr "$announce"; then
    then_failed "$addr_problem" \
      "the announced address is the route's own output"
  fi
}

# run_client_simple <port> <marker-dir> <wait-csv> <send-hex> <log>
run_client_simple() {
  local port="$1" mdir="$2" waits="$3" send_hex="$4" log="$5" status=0
  timeout "$client_bound" python3 "$tmp/client.py" simple "$port" "$mdir" "$waits" "$send_hex" \
    "$client_bound" >"$log" 2>"$log.err" || status=$?
  if [ "$status" -eq 3 ]; then
    then_failed "the announced listener refused the client connection" \
      "client stderr: $(tr '\n' ' ' <"$log.err" | cut -c1-300)"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the client exited $status before reporting its exchange" \
      "client stderr: $(tr '\n' ' ' <"$log.err" | cut -c1-300)"
}

# finish_caller <log> — wait for the caller and return its exit status; a watchdog expiry is setup.
finish_caller() {
  local log="$1" status=0
  wait "$caller_pid" || status=$?
  caller_pid=""
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    setup_error "the caller did not return within ${watchdog}s (bounded invocation)" \
      "log: $(tr '\n' ' ' <"$log" 2>/dev/null | cut -c1-500)"
  fi
  return "$status"
}

write_client_py "$tmp/client.py"

write_lean_header() {
  local file="$1"
  cat >"$file" <<'LEAN'
module

import LeanIn
import LeanIn.Runtime.Net
import LeanIn.Runtime.Clock
import LeanIn.Runtime.VM
import LeanIn.Sched.Executor

open LeanIn
LEAN
  write_common_lean "$file"
}

# ---------------------------------------------------------------------------------------------------
# MD1 — direct raw loopback echo, thread identity, counters, and close
# ---------------------------------------------------------------------------------------------------
md1_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private structure Md1Obs where
  bodyTid : Nat := 0
  readTid : Nat := 0
  writeTid : Nat := 0
  requestHex : String := ""
  responseHex : String := ""
  closeOk : Bool := false
  readError : String := ""
  writeError : String := ""
deriving Inhabited

private def runMd1 (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let obs ← Std.Mutex.new ({} : Md1Obs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        let hcClock := Runtime.HarnessClock.clock hc
        let noFire ← LeanIn.Task.Cancel.new
        let _ ← hcClock.scheduleCancel (offset 60000) noFire (pure ()) (pure ())
        Runtime.Io.recvStallRaw c (offset 60000) 1024 (fun r => do
          let readTid := (← IO.getTID).toNat
          match r with
          | none =>
              obs.atomically do modify (fun o => { o with readTid := readTid, readError := "stall" })
              completion.fail (IO.userError "md1: read stalled")
          | some (.error err) =>
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, readError := errorKind err ++ ":" ++ errorText err })
              completion.fail err
          | some (.ok none) =>
              obs.atomically do modify (fun o => { o with readTid := readTid, readError := "eof" })
              completion.fail (IO.userError "md1: eof before request")
          | some (.ok (some req)) =>
              let reply := req ++ "md1-reply\n".toUTF8
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, requestHex := hexBytes req, responseHex := hexBytes reply })
              Runtime.Io.sendAllRaw c #[reply] (fun w => do
                let writeTid := (← IO.getTID).toNat
                match w with
                | .error err =>
                    obs.atomically do modify (fun o =>
                      { o with writeTid := writeTid, writeError := errorKind err ++ ":" ++ errorText err })
                    completion.fail err
                | .ok () =>
                    let closeOk ← Runtime.Io.closeRaw c
                    obs.atomically do modify (fun o =>
                      { o with writeTid := writeTid, closeOk := closeOk })
                    completion.done ()))
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let _ ← Runtime.runOn lp e (pure ())
    let addr? ← addrRef.atomically do pure (← get)
    let rebind ← match addr? with
      | none => pure "noaddr"
      | some addr =>
          try
            let l2 ← Runtime.Listener.bind addr
            Runtime.Listener.close l2
            let _ ← Runtime.runOn lp e (pure ())
            pure "ok"
          catch err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, rebind, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, rebind, o) =>
      say (s!"md1|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|readTid={o.readTid}" ++
        s!"|writeTid={o.writeTid}|requestHex={orDash o.requestHex}|responseHex={orDash o.responseHex}" ++
        s!"|closeOk={boolText o.closeOk}|readError={orDash o.readError}" ++
        s!"|writeError={orDash o.writeError}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}|serve={serve}|rebind={rebind}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | path :: _ => MachineDirectContract.runMd1 path
  | _ => IO.println "md|usage=MD1 <announce>"; return 2
LEAN
}

run_md1() {
  local src="$tmp/Md1.lean" exe="$tmp/md1" log="$tmp/md1.log"
  local announce="$tmp/md1.announce" marker_dir="$tmp/md1.markers"
  local request=$'md1-request\n' expected=$'md1-request\nmd1-reply\n'
  local rec fields
  local loop_owner body_tid read_tid write_tid req_hex resp_hex close_ok serve rebind
  local bh bf ah af want_req_hex want_resp_hex
  mkdir -p "$marker_dir"
  md1_source "$src"
  prepare_caller "$src" "$exe"
  start_caller_and_wait_addr "$exe" "$log" "$announce" "$announce"
  run_client_simple "$addr_port" "$marker_dir" "" "$(hex_of "$request")" "$tmp/md1.client"
  finish_caller "$log" || then_failed "the MD1 caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md1)"
  record_is "$rec" loopOwnerTid bodyTid readTid writeTid requestHex responseHex closeOk \
    readError writeError beforeHits beforeFallbacks afterHits afterFallbacks serve rebind ||
    setup_error "the MD1 caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD1 loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD1 bodyTid absent" "$rec"
  read_tid="$(field readTid "$rec")" || setup_error "MD1 readTid absent" "$rec"
  write_tid="$(field writeTid "$rec")" || setup_error "MD1 writeTid absent" "$rec"
  req_hex="$(field requestHex "$rec")" || setup_error "MD1 requestHex absent" "$rec"
  resp_hex="$(field responseHex "$rec")" || setup_error "MD1 responseHex absent" "$rec"
  close_ok="$(field closeOk "$rec")" || setup_error "MD1 closeOk absent" "$rec"
  serve="$(field serve "$rec")" || setup_error "MD1 serve absent" "$rec"
  rebind="$(field rebind "$rec")" || setup_error "MD1 rebind absent" "$rec"
  bh="$(field beforeHits "$rec")" || setup_error "MD1 beforeHits absent" "$rec"
  bf="$(field beforeFallbacks "$rec")" || setup_error "MD1 beforeFallbacks absent" "$rec"
  ah="$(field afterHits "$rec")" || setup_error "MD1 afterHits absent" "$rec"
  af="$(field afterFallbacks "$rec")" || setup_error "MD1 afterFallbacks absent" "$rec"
  [ "$serve" = "ok" ] ||
    then_failed "serveSingleOwner returned [$serve], expected ok" "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] && [ "$read_tid" = "$loop_owner" ] && [ "$write_tid" = "$loop_owner" ] ||
    then_failed "body/read/write tids $body_tid/$read_tid/$write_tid are not all loop owner tid $loop_owner" \
      "record: [$rec]"
  want_req_hex="$(hex_field "$request")"
  want_resp_hex="$(hex_field "$expected")"
  [ "$req_hex" = "$want_req_hex" ] ||
    then_failed "body recorded request hex $req_hex, expected $want_req_hex from the sent request" "record: [$rec]"
  [ "$resp_hex" = "$want_resp_hex" ] ||
    then_failed "body recorded response hex $resp_hex, expected $want_resp_hex" "record: [$rec]"
  [ "$close_ok" = "1" ] ||
    then_failed "closeRaw returned $close_ok, expected 1" "record: [$rec]"
  [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "directOpCounts delta is hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
      "record: [$rec]"
  [ "$rebind" = "ok" ] ||
    then_failed "rebinding the announced address after one no-op runOn failed: [$rebind]" \
      "the listener was not closed once"
  fields="$(one_complete_record "$tmp/md1.client" client)"
  record_is "$fields" result len hex ||
    setup_error "the MD1 client record is not the declared field list" "record: [$fields]"
  [ "$(field result "$fields")" = "eof" ] ||
    then_failed "the client observed $(field result "$fields"), expected eof"
  [ "$(field len "$fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$fields")" = "$want_resp_hex" ] ||
    then_failed "the client received len=$(field len "$fields") hex=$(field hex "$fields"), expected the derived response $expected" \
      "record: [$fields]"
  printf 'MD1 Then holds — loopOwnerTid=%s hits=2 fallbacks=0 closeRaw=1 rebind=ok response=%s\n' \
    "$loop_owner" "$resp_hex"
}

# ---------------------------------------------------------------------------------------------------
# MD2 — fallback: occupied write, control/withdrawable, cross-thread raw leaf
# ---------------------------------------------------------------------------------------------------
md2_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private structure Md2aObs where
  bodyTid : Nat := 0
  cb1Tid : Nat := 0
  cb2Tid : Nat := 0
  okCount : Nat := 0
  failText : String := ""
  closeOk : Bool := false
deriving Inhabited

private structure Md2bObs where
  bodyTid : Nat := 0
  withdrawableResumeCount : Nat := 0
  readTid : Nat := 0
  readHex : String := ""
  failText : String := ""
  closeOk : Bool := false
deriving Inhabited

private structure Md2cObs where
  bodyTid : Nat := 0
  foreignCallerTid : Nat := 0
  readTid : Nat := 0
  writeTid : Nat := 0
  readHex : String := ""
  readDone : Bool := false
  writeDone : Bool := false
  readOk : Bool := false
  writeOk : Bool := false
  failText : String := ""
  closeOk : Bool := false
deriving Inhabited

private def runMd2a (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md2aObs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some _owner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        let finishWrite (idx : Nat) (r : Except IO.Error Unit) : IO Unit := do
          let tid := (← IO.getTID).toNat
          match r with
          | .error err =>
              obs.atomically do modify (fun o =>
                { o with failText := errorKind err ++ ":" ++ errorText err })
              completion.fail err
          | .ok () =>
              let done ← obs.atomically do
                let o ← get
                if idx == 1 then
                  set { o with cb1Tid := tid, okCount := o.okCount + 1 }
                else
                  set { o with cb2Tid := tid, okCount := o.okCount + 1 }
                let o2 ← get
                pure o2.okCount
              if done == 2 then
                let closeOk ← Runtime.Io.closeRaw c
                obs.atomically do modify (fun o => { o with closeOk := closeOk })
                completion.done ()
        Runtime.Io.sendRaw c "A".toUTF8 (finishWrite 1)
        Runtime.Io.sendRaw c "B".toUTF8 (finishWrite 2)
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (bh, bf, ah, af, serve, o) =>
      say (s!"md2a|bodyTid={o.bodyTid}|cb1Tid={o.cb1Tid}|cb2Tid={o.cb2Tid}|okCount={o.okCount}" ++
        s!"|failText={orDash o.failText}|closeOk={boolText o.closeOk}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

private def runMd2b (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md2bObs)
  let resumeCount ← Std.Mutex.new (0 : Nat)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some _owner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        let resume : Except IO.Error (Option ByteArray) → IO Unit := fun _ =>
          resumeCount.atomically do modify (· + 1)
        let withdraw ← Runtime.Io.recvWithdrawable c 1 resume
        withdraw
        let afterWithdraw ← resumeCount.atomically do pure (← get)
        obs.atomically do modify (fun o => { o with withdrawableResumeCount := afterWithdraw })
        Runtime.Io.recvRaw c 1 (fun r => do
          let readTid := (← IO.getTID).toNat
          match r with
          | .error err =>
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, failText := errorKind err ++ ":" ++ errorText err })
              completion.fail err
          | .ok none =>
              obs.atomically do modify (fun o => { o with readTid := readTid, failText := "eof" })
              completion.fail (IO.userError "md2b: eof before byte")
          | .ok (some bytes) =>
              let lateCount ← resumeCount.atomically do pure (← get)
              let closeOk ← Runtime.Io.closeRaw c
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, readHex := hexBytes bytes,
                         withdrawableResumeCount := lateCount, closeOk := closeOk })
              completion.done ())
        writeMarker markerDir "md2b-read-ordered"
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (bh, bf, ah, af, serve, o) =>
      say (s!"md2b|bodyTid={o.bodyTid}|withdrawableResumeCount={o.withdrawableResumeCount}" ++
        s!"|readTid={o.readTid}|readHex={orDash o.readHex}|failText={orDash o.failText}" ++
        s!"|closeOk={boolText o.closeOk}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

private def runMd2c (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md2cObs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        let checkFinish : IO Unit := do
          let ready ← obs.atomically do
            let o ← get
            pure (o.readDone && o.writeDone && o.readOk && o.writeOk && o.closeOk == false)
          if ready then
            let closeOk ← Runtime.Io.closeRaw c
            obs.atomically do modify (fun o => { o with closeOk := closeOk })
            completion.done ()
        let gate ← IO.Promise.new (α := Unit)
        Runtime.Io.recvRaw c 1 (fun r => do
          let readTid := (← IO.getTID).toNat
          match r with
          | .error err =>
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, failText := errorKind err ++ ":" ++ errorText err })
              completion.fail err
          | .ok none =>
              obs.atomically do modify (fun o => { o with readTid := readTid, failText := "eof" })
              completion.fail (IO.userError "md2c: eof before request byte")
          | .ok (some bytes) =>
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, readHex := hexBytes bytes, readDone := true, readOk := true })
              checkFinish)
        writeMarker markerDir "md2c-read-ordered"
        let _ ← IO.asTask (do
            let _ ← IO.wait (IO.Promise.result? gate)
            let ftid := (← IO.getTID).toNat
            obs.atomically do modify (fun o => { o with foreignCallerTid := ftid })
            Runtime.Io.sendRaw c "md2c-foreign".toUTF8 (fun w => do
              let writeTid := (← IO.getTID).toNat
              match w with
              | .error err =>
                  obs.atomically do modify (fun o =>
                    { o with writeTid := writeTid, failText := errorKind err ++ ":" ++ errorText err })
                  completion.fail err
              | .ok () =>
                  obs.atomically do modify (fun o =>
                    { o with writeTid := writeTid, writeDone := true, writeOk := true })
                  checkFinish)) _root_.Task.Priority.dedicated
        IO.Promise.resolve () gate
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, o) =>
      say (s!"md2c|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|foreignCallerTid={o.foreignCallerTid}" ++
        s!"|readTid={o.readTid}|writeTid={o.writeTid}|readHex={orDash o.readHex}" ++
        s!"|readOk={boolText o.readOk}|writeOk={boolText o.writeOk}|failText={orDash o.failText}" ++
        s!"|closeOk={boolText o.closeOk}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MD2a" :: announce :: _ => MachineDirectContract.runMd2a announce
  | "MD2b" :: announce :: marker :: _ => MachineDirectContract.runMd2b announce marker
  | "MD2c" :: announce :: marker :: _ => MachineDirectContract.runMd2c announce marker
  | _ => IO.println "md|usage=MD2a|MD2b|MD2c <announce> [marker-dir]"; return 2
LEAN
}

# run_md2_arm <arm> <wait-csv> <send-hex> <expected-bytes> <prefix> <field...>
run_md2_arm() {
  local arm="$1" waits="$2" send_hex="$3" expected="$4" prefix="$5"
  shift 5
  local log="$tmp/$arm.log" announce="$tmp/$arm.announce" mdir="$tmp/$arm.markers"
  local client_log="$tmp/$arm.client" rec client fields want_len expected_hex
  local bh bf ah af serve
  local -a req=("$@")
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md2" "$log" "$announce" "$arm" "$announce" "$mdir"
  run_client_simple "$addr_port" "$mdir" "$waits" "$send_hex" "$client_log"
  finish_caller "$log" || then_failed "the $arm caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" "$prefix")"
  record_is "$rec" "${req[@]}" ||
    setup_error "the $arm caller record is not the declared field list" "record: [$rec]"
  serve="$(field serve "$rec")" || setup_error "$arm serve field absent" "$rec"
  [ "$serve" = "ok" ] || then_failed "$arm serveSingleOwner returned [$serve], expected ok" "record: [$rec]"
  bh="$(field beforeHits "$rec")" || setup_error "$arm beforeHits absent" "$rec"
  bf="$(field beforeFallbacks "$rec")" || setup_error "$arm beforeFallbacks absent" "$rec"
  ah="$(field afterHits "$rec")" || setup_error "$arm afterHits absent" "$rec"
  af="$(field afterFallbacks "$rec")" || setup_error "$arm afterFallbacks absent" "$rec"
  [ $((ah - bh)) -eq 1 ] && [ $((af - bf)) -eq 1 ] ||
    then_failed "$arm directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=1 fallbacks=1" \
      "record: [$rec]"
  client="$(one_complete_record "$client_log" client)"
  record_is "$client" result len hex ||
    setup_error "$arm client record is not the declared field list" "record: [$client]"
  [ "$(field result "$client")" = "eof" ] ||
    then_failed "$arm client observed $(field result "$client"), expected eof"
  want_len="$(printf '%s' "$expected" | wc -c | tr -d ' ')"
  expected_hex="$(hex_field "$expected")"
  [ "$(field len "$client")" = "$want_len" ] && [ "$(field hex "$client")" = "$expected_hex" ] ||
    then_failed "$arm client received len=$(field len "$client") hex=$(field hex "$client"), expected [$expected]" \
      "record: [$client]"
  printf '%s\n' "$rec"
}

run_md2() {
  local src="$tmp/Md2.lean" exe="$tmp/md2" out
  local loop_owner body_tid fc_tid read_tid write_tid req_hex
  md2_source "$src"
  prepare_caller "$src" "$exe"

  # MD2a occupied same-direction write: sendRaw A direct then sendRaw B fallback; exact bytes AB in order.
  out="$(run_md2_arm MD2a "" "" "AB" md2a \
    bodyTid cb1Tid cb2Tid okCount failText closeOk beforeHits beforeFallbacks afterHits afterFallbacks serve)" ||
    exit 1
  loop_owner=""
  [ "$(field okCount "$out")" = "2" ] ||
    then_failed "MD2a okCount=$(field okCount "$out"), expected both write callbacks to return ok" "record: [$out]"
  [ "$(field closeOk "$out")" = "1" ] ||
    then_failed "MD2a closeRaw returned $(field closeOk "$out"), expected 1" "record: [$out]"
  [ "$(field failText "$out")" = "-" ] ||
    then_failed "MD2a recorded a write failure: $(field failText "$out")" "record: [$out]"
  [ "$(field bodyTid "$out")" = "$(field cb1Tid "$out")" ] &&
    [ "$(field bodyTid "$out")" = "$(field cb2Tid "$out")" ] ||
    then_failed "MD2a callbacks ran on tids $(field cb1Tid "$out")/$(field cb2Tid "$out"), not body tid $(field bodyTid "$out")"

  # MD2b control/withdrawable fallback then direct one-byte read.
  out="$(run_md2_arm MD2b "md2b-read-ordered" "$(hex_of "C")" "" md2b \
    bodyTid withdrawableResumeCount readTid readHex failText closeOk beforeHits beforeFallbacks \
    afterHits afterFallbacks serve)" || exit 1
  [ "$(field withdrawableResumeCount "$out")" = "0" ] ||
    then_failed "MD2b withdrawable resume ran $(field withdrawableResumeCount "$out") times, expected 0" \
      "record: [$out]"
  [ "$(field readHex "$out")" = "$(hex_of "C")" ] ||
    then_failed "MD2b direct read got hex $(field readHex "$out"), expected $(hex_of "C")" "record: [$out]"
  [ "$(field readTid "$out")" = "$(field bodyTid "$out")" ] ||
    then_failed "MD2b read callback ran on tid $(field readTid "$out"), not body tid $(field bodyTid "$out")"
  [ "$(field failText "$out")" = "-" ] ||
    then_failed "MD2b recorded a failure: $(field failText "$out")" "record: [$out]"
  [ "$(field closeOk "$out")" = "1" ] || then_failed "MD2b closeRaw was not 1" "record: [$out]"

  # MD2c cross-thread raw leaf: direct read on the owner, foreign sendRaw fallback on a dedicated thread.
  out="$(run_md2_arm MD2c "md2c-read-ordered" "$(hex_of "R")" "md2c-foreign" md2c \
    loopOwnerTid bodyTid foreignCallerTid readTid writeTid readHex readOk writeOk failText closeOk \
    beforeHits beforeFallbacks afterHits afterFallbacks serve)" || exit 1
  loop_owner="$(field loopOwnerTid "$out")" || setup_error "MD2c loopOwnerTid absent" "$out"
  body_tid="$(field bodyTid "$out")" || setup_error "MD2c bodyTid absent" "$out"
  fc_tid="$(field foreignCallerTid "$out")" || setup_error "MD2c foreignCallerTid absent" "$out"
  read_tid="$(field readTid "$out")" || setup_error "MD2c readTid absent" "$out"
  write_tid="$(field writeTid "$out")" || setup_error "MD2c writeTid absent" "$out"
  req_hex="$(field readHex "$out")" || setup_error "MD2c readHex absent" "$out"
  [ "$read_tid" = "$loop_owner" ] && [ "$write_tid" = "$loop_owner" ] && [ "$body_tid" = "$loop_owner" ] ||
    then_failed "MD2c read/write/body tids $read_tid/$write_tid/$body_tid are not loop owner tid $loop_owner" \
      "record: [$out]"
  [ "$fc_tid" != "$loop_owner" ] ||
    then_failed "MD2c foreign caller tid $fc_tid equals loop owner tid $loop_owner; the call was not cross-thread" \
      "record: [$out]"
  [ "$req_hex" = "$(hex_of "R")" ] ||
    then_failed "MD2c read hex $req_hex, expected $(hex_of "R")" "record: [$out]"
  [ "$(field readOk "$out")" = "1" ] && [ "$(field writeOk "$out")" = "1" ] ||
    then_failed "MD2c callbacks did not both return ok" "record: [$out]"
  [ "$(field closeOk "$out")" = "1" ] || then_failed "MD2c closeRaw was not 1" "record: [$out]"
  [ "$(field failText "$out")" = "-" ] ||
    then_failed "MD2c recorded a failure: $(field failText "$out")" "record: [$out]"
  printf 'MD2 Then holds — occupied-write AB, withdrawable-withdrawn direct C, cross-thread fallback owner-tid\n'
}

# ---------------------------------------------------------------------------------------------------
# MD3 — close-on-exit, failure precedence, and stop no-loss
# ---------------------------------------------------------------------------------------------------
md3_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private structure Md3Obs where
  bodyTid : Nat := 0
  readTid : Nat := 0
  writeTid : Nat := 0
  requestHex : String := ""
  replyHex : String := ""
  closeOk : Bool := false
  failText : String := ""
  terminalCalls : Nat := 0
  stoppedWrote : Bool := false
deriving Inhabited

private def runMd3a (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let report ← Runtime.withCarrierLoop fun lp => do
    let some _owner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body1 : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        writeMarker markerDir "md3-body1"
        Runtime.Io.recvRaw c 1 (fun r => do
          match r with
          | .error err => completion.fail err
          | .ok none => completion.fail (IO.userError "md3: body1 eof")
          | .ok (some bytes) =>
              let reply := bytes ++ "md3-reply".toUTF8
              Runtime.Io.sendAllRaw c #[reply] (fun w => do
                match w with
                | .error err => completion.fail err
                | .ok () =>
                    writeMarker markerDir "md3-body1-replied"
                    completion.fail (IO.userError "md3-body-fail")))
        pure ()
      catch err =>
        completion.fail err
    let body2 : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c _completion => do
      try
        writeMarker markerDir "md3-body2"
        Runtime.Io.recvRaw c 1 (fun r => do
          match r with
          | .error err => throw err
          | .ok none => throw (IO.userError "md3: body2 eof")
          | .ok (some _) => throw (IO.userError "md3-raw-throw"))
        pure ()
      catch err =>
        throw err
    let admitted ← Std.Mutex.new (0 : Nat)
    let launch : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      let which ← admitted.atomically do
        let n ← get
        set (n + 1)
        pure n
      if which == 0 then body1 c completion else body2 c completion
    let serveKind ← Std.Mutex.new "none"
    let serveText ← Std.Mutex.new "-"
    let serve ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 2) announce launch with
        | .ok () =>
            serveKind.atomically do set "ok"
            pure "ok"
        | .error err =>
            serveKind.atomically do set (errorKind err)
            serveText.atomically do set (errorText err)
            pure "error"
      catch err =>
        serveKind.atomically do set (errorKind err)
        serveText.atomically do set (errorText err)
        pure "throw"
    let kind ← serveKind.atomically do pure (← get)
    let text ← serveText.atomically do pure (← get)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let _ ← Runtime.runOn lp e (pure ())
    let addr? ← addrRef.atomically do pure (← get)
    let rebind ← match addr? with
      | none => pure "noaddr"
      | some addr =>
          try
            let l2 ← Runtime.Listener.bind addr
            Runtime.Listener.close l2
            let _ ← Runtime.runOn lp e (pure ())
            pure "ok"
          catch err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    return Except.ok (beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, kind, text, rebind)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (bh, bf, ah, af, serve, kind, text, rebind) =>
      say (s!"md3a|serve={serve}|serveKind={kind}|serveText={orDash text}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}" ++
        s!"|rebind={rebind}")
      Runtime.Io.stop
      return 0

private def runMd3b (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md3Obs)
  let stewardErr ← Std.Mutex.new (none : Option String)
  let steward ← IO.asTask (do
      try
        waitMarker markerDir "bodyReadArmed" 20000
        e.stop
        writeMarker markerDir "stopped"
        obs.atomically do modify (fun o => { o with stoppedWrote := true })
      catch err =>
        stewardErr.atomically do set (some (errorKind err ++ ":" ++ errorText err))) _root_.Task.Priority.dedicated
  let report ← Runtime.withCarrierLoop fun lp => do
    let some _owner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        Runtime.Io.recvRaw c 1 (fun r => do
          let readTid := (← IO.getTID).toNat
          match r with
          | .error err =>
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, failText := errorKind err ++ ":" ++ errorText err })
              completion.fail err
          | .ok none =>
              obs.atomically do modify (fun o => { o with readTid := readTid, failText := "eof" })
              completion.fail (IO.userError "md3b: eof before request byte")
          | .ok (some bytes) =>
              let reply := bytes ++ "-md3b-reply".toUTF8
              obs.atomically do modify (fun o =>
                { o with readTid := readTid, requestHex := hexBytes bytes,
                         replyHex := hexBytes reply })
              Runtime.Io.sendAllRaw c #[reply] (fun w => do
                let writeTid := (← IO.getTID).toNat
                match w with
                | .error err =>
                    obs.atomically do modify (fun o =>
                      { o with writeTid := writeTid, failText := errorKind err ++ ":" ++ errorText err })
                    completion.fail err
                | .ok () =>
                    let closeOk ← Runtime.Io.closeRaw c
                    let calls ← obs.atomically do
                      let o ← get
                      let o' := { o with writeTid := writeTid, closeOk := closeOk,
                                           terminalCalls := o.terminalCalls + 1 }
                      set o'
                      pure o'.terminalCalls
                    if calls == 1 then completion.done ()))
        writeMarker markerDir "bodyReadArmed"
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    return Except.ok (beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (bh, bf, ah, af, serve) =>
      let _ ← IO.wait steward
      let o ← obs.atomically do pure (← get)
      let err ← stewardErr.atomically do pure ((← get).getD "-")
      say (s!"md3b|serve={serve}|bodyTid={o.bodyTid}|readTid={o.readTid}|writeTid={o.writeTid}" ++
        s!"|requestHex={orDash o.requestHex}|replyHex={orDash o.replyHex}" ++
        s!"|closeOk={boolText o.closeOk}|failText={orDash o.failText}" ++
        s!"|terminalCalls={o.terminalCalls}|stoppedWrote={boolText o.stoppedWrote}" ++
        s!"|stewardError={orDash err}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}")
      Runtime.Io.stop
      return 0

private structure Md3cObs where
  bodyTid : Nat := 0
  closeOk : Bool := false
deriving Inhabited

private def runMd3c (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md3cObs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some _owner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        let closeOk ← Runtime.Io.closeRaw c
        obs.atomically do modify (fun o => { o with closeOk := closeOk })
        completion.done ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (bh, bf, ah, af, serve, o) =>
      say (s!"md3c|serve={serve}|bodyTid={o.bodyTid}|closeOk={boolText o.closeOk}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MD3a" :: announce :: marker :: _ => MachineDirectContract.runMd3a announce marker
  | "MD3b" :: announce :: marker :: _ => MachineDirectContract.runMd3b announce marker
  | "MD3c" :: announce :: _ => MachineDirectContract.runMd3c announce
  | _ => IO.println "md|usage=MD3a|MD3b|MD3c <announce> [marker-dir]"; return 2
LEAN
}

wait_marker_file() {
  local marker="$1" bound="$2"
  local deadline=$((SECONDS + bound))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -f "$marker" ] && [ -s "$marker" ] && [ -z "$(tail -c 1 "$marker" 2>/dev/null)" ]; then
      return 0
    fi
    sleep 0.02
  done
  [ -f "$marker" ] && [ -s "$marker" ] && [ -z "$(tail -c 1 "$marker" 2>/dev/null)" ]
}

run_md3a() {
  local log="$tmp/md3a.log" announce="$tmp/md3a.announce" mdir="$tmp/md3a.markers"
  local c1_log="$tmp/md3a.c1" c2_log="$tmp/md3a.c2"
  local rec fields serve kind text rebind bh bf ah af
  local c1_fields c2_fields
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md3" "$log" "$announce" MD3a "$announce" "$mdir"
  timeout "$client_bound" python3 "$tmp/client.py" simple "$addr_port" "$mdir" "md3-body2" \
    "$(hex_of "1")" "$client_bound" >"$c1_log" 2>"$c1_log.err" &
  client_pid=$!
  wait_marker_file "$mdir/md3-body1" "$marker_bound" ||
    setup_error "MD3a body1 did not start" "log: $(tr '\n' ' ' <"$log" | cut -c1-400)"
  timeout "$client_bound" python3 "$tmp/client.py" simple "$addr_port" "$mdir" "md3-body1-replied" \
    "$(hex_of "2")" "$client_bound" >"$c2_log" 2>"$c2_log.err" &
  aux_pid=$!
  wait "$client_pid" || setup_error "MD3a client1 exited nonzero" "$(cat "$c1_log.err" 2>/dev/null)"
  client_pid=""
  wait "$aux_pid" || setup_error "MD3a client2 exited nonzero" "$(cat "$c2_log.err" 2>/dev/null)"
  aux_pid=""
  finish_caller "$log" || then_failed "the MD3a caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md3a)"
  record_is "$rec" serve serveKind serveText beforeHits beforeFallbacks afterHits afterFallbacks rebind ||
    setup_error "the MD3a caller record is not the declared field list" "record: [$rec]"
  serve="$(field serve "$rec")" || setup_error "MD3a serve absent" "$rec"
  kind="$(field serveKind "$rec")" || setup_error "MD3a serveKind absent" "$rec"
  text="$(field serveText "$rec")" || setup_error "MD3a serveText absent" "$rec"
  rebind="$(field rebind "$rec")" || setup_error "MD3a rebind absent" "$rec"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ "$serve" = "error" ] ||
    then_failed "serveSingleOwner returned [$serve], expected the body error" "record: [$rec]"
  [ "$kind" = "userError" ] && [ "$text" = "md3-body-fail" ] ||
    then_failed "serveSingleOwner returned $kind [$text], expected userError [md3-body-fail]" "record: [$rec]"
  [ $((ah - bh)) -eq 3 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD3a directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=3 fallbacks=0" \
      "record: [$rec]"
  [ "$rebind" = "ok" ] ||
    then_failed "MD3a rebinding the announced address after one no-op runOn failed: [$rebind]"
  c1_fields="$(one_complete_record "$c1_log" client)"
  c2_fields="$(one_complete_record "$c2_log" client)"
  record_is "$c1_fields" result len hex || setup_error "MD3a client1 record malformed" "record: [$c1_fields]"
  record_is "$c2_fields" result len hex || setup_error "MD3a client2 record malformed" "record: [$c2_fields]"
  [ "$(field result "$c1_fields")" = "eof" ] ||
    then_failed "MD3a client1 observed $(field result "$c1_fields"), expected eof" "record: [$c1_fields]"
  [ "$(field result "$c2_fields")" = "eof" ] ||
    then_failed "MD3a client2 observed $(field result "$c2_fields"), expected eof" "record: [$c2_fields]"
  local exp1
  exp1="1md3-reply"
  [ "$(field len "$c1_fields")" = "$(printf '%s' "$exp1" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$c1_fields")" = "$(hex_field "$exp1")" ] ||
    then_failed "MD3a client1 received len=$(field len "$c1_fields") hex=$(field hex "$c1_fields"), expected $exp1" \
      "record: [$c1_fields]"
  [ "$(field len "$c2_fields")" = "0" ] && [ "$(field hex "$c2_fields")" = "-" ] ||
    then_failed "MD3a client2 received bytes from a throwing body: record [$c2_fields]" "expected EOF and no bytes"
  printf 'MD3a Then holds — serve=error userError [md3-body-fail] both peers EOF hits=3 rebind=ok\n'
}

run_md3b() {
  local log="$tmp/md3b.log" announce="$tmp/md3b.announce" mdir="$tmp/md3b.markers"
  local client_log="$tmp/md3b.client" rec fields client_fields
  local exp="Q-md3b-reply"
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md3" "$log" "$announce" MD3b "$announce" "$mdir"
  run_client_simple "$addr_port" "$mdir" "stopped" "$(hex_of "Q")" "$client_log"
  finish_caller "$log" || then_failed "the MD3b caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md3b)"
  record_is "$rec" serve bodyTid readTid writeTid requestHex replyHex closeOk failText terminalCalls \
    stoppedWrote stewardError beforeHits beforeFallbacks afterHits afterFallbacks ||
    setup_error "the MD3b caller record is not the declared field list" "record: [$rec]"
  fields="$(field serve "$rec")"
  [ "$fields" = "ok" ] || then_failed "MD3b serveSingleOwner returned [$fields], expected ok" "record: [$rec]"
  [ "$(field stoppedWrote "$rec")" = "1" ] ||
    then_failed "MD3b steward did not write the stopped marker after Executor.stop" "record: [$rec]"
  [ "$(field stewardError "$rec")" = "-" ] ||
    then_failed "MD3b steward reported an error: $(field stewardError "$rec")" "record: [$rec]"
  [ "$(field terminalCalls "$rec")" = "1" ] ||
    then_failed "MD3b body terminal count is $(field terminalCalls "$rec"), expected 1" "record: [$rec]"
  [ "$(field failText "$rec")" = "-" ] ||
    then_failed "MD3b body recorded a failure: $(field failText "$rec")" "record: [$rec]"
  [ "$(field requestHex "$rec")" = "$(hex_field "Q")" ] ||
    then_failed "MD3b body read hex $(field requestHex "$rec"), expected $(hex_field "Q")" "record: [$rec]"
  [ "$(field replyHex "$rec")" = "$(hex_field "$exp")" ] ||
    then_failed "MD3b body reply hex $(field replyHex "$rec"), expected $(hex_field "$exp")" "record: [$rec]"
  [ "$(field closeOk "$rec")" = "1" ] ||
    then_failed "MD3b closeRaw was not 1" "record: [$rec]"
  [ "$(field bodyTid "$rec")" = "$(field readTid "$rec")" ] &&
    [ "$(field bodyTid "$rec")" = "$(field writeTid "$rec")" ] ||
    then_failed "MD3b callbacks ran on tids $(field readTid "$rec")/$(field writeTid "$rec"), not body tid $(field bodyTid "$rec")"
  local bh bf ah af
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD3b directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
      "record: [$rec]"
  client_fields="$(one_complete_record "$client_log" client)"
  record_is "$client_fields" result len hex ||
    setup_error "the MD3b client record is not the declared field list" "record: [$client_fields]"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "MD3b client observed $(field result "$client_fields"), expected eof" "record: [$client_fields]"
  [ "$(field len "$client_fields")" = "$(printf '%s' "$exp" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$client_fields")" = "$(hex_field "$exp")" ] ||
    then_failed "MD3b client received len=$(field len "$client_fields") hex=$(field hex "$client_fields"), expected $exp" \
      "record: [$client_fields]"
  printf 'MD3b Then holds — stop relieved pending direct read, serve=ok, exact reply+EOF, terminalCalls=1\n'
}

run_md3c() {
  local log="$tmp/md3c.log" announce="$tmp/md3c.announce" mdir="$tmp/md3c.markers"
  local client_log="$tmp/md3c.client" rec client_fields bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md3" "$log" "$announce" MD3c "$announce"
  run_client_simple "$addr_port" "$mdir" "" "" "$client_log"
  finish_caller "$log" || then_failed "the MD3c caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md3c)"
  record_is "$rec" serve bodyTid closeOk beforeHits beforeFallbacks afterHits afterFallbacks ||
    setup_error "the MD3c caller record is not the declared field list" "record: [$rec]"
  [ "$(field serve "$rec")" = "ok" ] ||
    then_failed "MD3c serveSingleOwner returned [$(field serve "$rec")], expected ok" "record: [$rec]"
  [ "$(field closeOk "$rec")" = "1" ] ||
    then_failed "MD3c closeRaw returned $(field closeOk "$rec"), expected 1" "record: [$rec]"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ $((ah - bh)) -eq 0 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD3c directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected 0/0" \
      "record: [$rec]"
  client_fields="$(one_complete_record "$client_log" client)"
  record_is "$client_fields" result len hex ||
    setup_error "the MD3c client record is not the declared field list" "record: [$client_fields]"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "MD3c client observed $(field result "$client_fields"), expected eof" "record: [$client_fields]"
  [ "$(field len "$client_fields")" = "0" ] && [ "$(field hex "$client_fields")" = "-" ] ||
    then_failed "MD3c client observed unexpected bytes: record [$client_fields]"
  printf 'MD3c Then holds — explicit closeRaw=1 with completion.done, serve=ok, peer EOF\n'
}

run_md3() {
  local src="$tmp/Md3.lean" exe="$tmp/md3"
  md3_source "$src"
  prepare_caller "$src" "$exe"
  run_md3a
  run_md3b
  run_md3c
  printf 'MD3 Then holds\n'
}

# ---------------------------------------------------------------------------------------------------
# MD4 — Conn.setDelivery refusal on a direct view and awaited Conn general fallback
# ---------------------------------------------------------------------------------------------------
md4_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private structure Md4Obs where
  entryTid : Nat := 0
  refusalKind : String := "-"
  refusalText : String := "-"
  requestHex : String := ""
  replyHex : String := ""
  writeTid : Nat := 0
  closeOk : Bool := false
  failText : String := ""
deriving Inhabited

private def runMd4 (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md4Obs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let entryTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with entryTid := entryTid })
        try
          LeanIn.Runtime.Conn.setDelivery c
            (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
            (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
          obs.atomically do modify (fun o => { o with refusalKind := "accepted", refusalText := "-" })
        catch err =>
          obs.atomically do modify (fun o =>
            { o with refusalKind := errorKind err, refusalText := errorText err })
        let reqRes ← Runtime.runOn lp e (LeanIn.Runtime.Conn.recv c hooks 1024)
        match reqRes with
        | .error err =>
            obs.atomically do modify (fun o =>
              { o with failText := errorKind err ++ ":" ++ errorText err })
            completion.fail err
        | .ok none =>
            obs.atomically do modify (fun o => { o with failText := "eof" })
            completion.fail (IO.userError "md4: eof before request")
        | .ok (some req) =>
            let reply := req ++ "md4-reply\n".toUTF8
            obs.atomically do modify (fun o =>
              { o with requestHex := hexBytes req, replyHex := hexBytes reply })
            Runtime.Io.sendAllRaw c #[reply] (fun w => do
              let writeTid := (← IO.getTID).toNat
              match w with
              | .error err =>
                  obs.atomically do modify (fun o =>
                    { o with writeTid := writeTid, failText := errorKind err ++ ":" ++ errorText err })
                  completion.fail err
              | .ok () =>
                  let closeOk ← Runtime.Io.closeRaw c
                  obs.atomically do modify (fun o =>
                    { o with writeTid := writeTid, closeOk := closeOk })
                  completion.done ())
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, o) =>
      say (s!"md4|loopOwnerTid={loopOwner}|entryTid={o.entryTid}" ++
        s!"|refusalKind={orDash o.refusalKind}|refusalText={orDash o.refusalText}" ++
        s!"|requestHex={orDash o.requestHex}|replyHex={orDash o.replyHex}|writeTid={o.writeTid}" ++
        s!"|closeOk={boolText o.closeOk}|failText={orDash o.failText}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | announce :: _ => MachineDirectContract.runMd4 announce
  | _ => IO.println "md|usage=MD4 <announce>"; return 2
LEAN
}

run_md4() {
  local src="$tmp/Md4.lean" exe="$tmp/md4" log="$tmp/md4.log"
  local announce="$tmp/md4.announce" mdir="$tmp/md4.markers" client_log="$tmp/md4.client"
  local request=$'md4-request\n' expected=$'md4-request\nmd4-reply\n'
  local rec client_fields loop_owner entry_tid write_tid refusal_kind refusal_text
  local request_hex reply_hex bh bf ah af
  readonly md4_refusal='Conn.setDelivery: this connection is a direct single-owner view; its completions run inline on its owning loop thread and it has no installable delivery route'
  mkdir -p "$mdir"
  md4_source "$src"
  prepare_caller "$src" "$exe"
  start_caller_and_wait_addr "$exe" "$log" "$announce" "$announce"
  run_client_simple "$addr_port" "$mdir" "" "$(hex_of "$request")" "$client_log"
  finish_caller "$log" || then_failed "the MD4 caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md4)"
  record_is "$rec" loopOwnerTid entryTid refusalKind refusalText requestHex replyHex writeTid \
    closeOk failText beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the MD4 caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD4 loopOwnerTid absent" "$rec"
  entry_tid="$(field entryTid "$rec")" || setup_error "MD4 entryTid absent" "$rec"
  write_tid="$(field writeTid "$rec")" || setup_error "MD4 writeTid absent" "$rec"
  refusal_kind="$(field refusalKind "$rec")" || setup_error "MD4 refusalKind absent" "$rec"
  refusal_text="$(field refusalText "$rec")" || setup_error "MD4 refusalText absent" "$rec"
  request_hex="$(field requestHex "$rec")" || setup_error "MD4 requestHex absent" "$rec"
  reply_hex="$(field replyHex "$rec")" || setup_error "MD4 replyHex absent" "$rec"
  [ "$(field serve "$rec")" = "ok" ] ||
    then_failed "MD4 serveSingleOwner returned [$(field serve "$rec")], expected ok" "record: [$rec]"
  [ "$refusal_kind" = "userError" ] && [ "$refusal_text" = "$md4_refusal" ] ||
    then_failed "setDelivery refusal was $refusal_kind [$refusal_text], expected userError with the pinned text" \
      "record: [$rec]"
  [ "$(field failText "$rec")" = "-" ] ||
    then_failed "MD4 body recorded a failure: $(field failText "$rec")" "record: [$rec]"
  [ "$entry_tid" = "$loop_owner" ] && [ "$write_tid" = "$loop_owner" ] ||
    then_failed "MD4 entry/write tids $entry_tid/$write_tid are not loop owner tid $loop_owner" "record: [$rec]"
  [ "$request_hex" = "$(hex_field "$request")" ] ||
    then_failed "MD4 awaited recv recorded hex $request_hex, expected $(hex_field "$request")" "record: [$rec]"
  [ "$reply_hex" = "$(hex_field "$expected")" ] ||
    then_failed "MD4 response hex $reply_hex, expected $(hex_field "$expected")" "record: [$rec]"
  [ "$(field closeOk "$rec")" = "1" ] || then_failed "MD4 closeRaw was not 1" "record: [$rec]"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ $((ah - bh)) -eq 1 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD4 directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=1 fallbacks=0" \
      "record: [$rec]"
  client_fields="$(one_complete_record "$client_log" client)"
  record_is "$client_fields" result len hex ||
    setup_error "the MD4 client record is not the declared field list" "record: [$client_fields]"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "MD4 client observed $(field result "$client_fields"), expected eof" "record: [$client_fields]"
  [ "$(field len "$client_fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$client_fields")" = "$(hex_field "$expected")" ] ||
    then_failed "MD4 client received len=$(field len "$client_fields") hex=$(field hex "$client_fields"), expected $expected" \
      "record: [$client_fields]"
  printf 'MD4 Then holds — setDelivery refused with pinned text, awaited recv + direct sendAllRaw replied\n'
}

# ---------------------------------------------------------------------------------------------------
# MD5 — compiled Op.Interface body: direct swept read + unswept fallback
# ---------------------------------------------------------------------------------------------------
md5_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private initialize md5EntryTid : IO.Ref (Option Nat) ← IO.mkRef none
private initialize md5CloseOk : IO.Ref Bool ← IO.mkRef false

async def md5Codec (ops : LeanIn.Async.Op.Interface) : Unit := do
  (do
    let tid ← IO.getTID
    md5EntryTid.set (some tid.toNat))
  let r : LeanIn.Async.Op.ReadResult :=
    await (LeanIn.Async.Op.read ops (offset 60000) 1024)
  match r with
  | some (.ok (some data)) =>
      let reply := data ++ "md5-reply\n".toUTF8
      let sent : Except IO.Error Unit := await (LeanIn.Async.Op.sendAll ops #[reply])
      match sent with
      | .ok () =>
          let closed : Bool := await (LeanIn.Async.Op.close ops)
          (do md5CloseOk.set closed)
          return ()
      | .error e => throw e
  | some (.ok none) => throw (IO.userError "md5: eof before request")
  | some (.error e) => throw e
  | none => throw (IO.userError "md5: read stalled")

private structure Md5Obs where
  bodyTid : Nat := 0
  doneTid : Nat := 0
  failText : String := ""
deriving Inhabited

private def runMd5 (arm announcePath : String) : IO UInt32 := do
  md5EntryTid.set none
  md5CloseOk.set false
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let obs ← Std.Mutex.new ({} : Md5Obs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        let hcClock := Runtime.HarnessClock.clock hc
        let noFire ← LeanIn.Task.Cancel.new
        let _ ← hcClock.scheduleCancel (offset 60000) noFire (pure ()) (pure ())
        let clock : Runtime.Clock :=
          if arm == "MD5a" then { hcClock with swept := true } else hcClock
        let inner : LeanIn.Async.CompletionOf IO.Error Unit :=
          { done := fun () => do
              let tid := (← IO.getTID).toNat
              obs.atomically do modify (fun o => { o with doneTid := tid })
              completion.done ()
            fail := fun err => do
              obs.atomically do modify (fun o =>
                { o with failText := errorKind err ++ ":" ++ errorText err })
              completion.fail err }
        md5Codec.run (LeanIn.Async.Op.leanIn c clock) inner
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let entry? ← md5EntryTid.get
    let closeOk ← md5CloseOk.get
    let o ← obs.atomically do pure (← get)
    let entry := match entry? with
      | some tid => tid
      | none => 0
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks,
      serve, entry, closeOk, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, entry, closeOk, o) =>
      say (s!"md5|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|entryTid={entry}" ++
        s!"|doneTid={o.doneTid}|closeOk={boolText closeOk}|failText={orDash o.failText}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | arm :: announce :: _ => MachineDirectContract.runMd5 arm announce
  | _ => IO.println "md|usage=MD5a|MD5b <announce>"; return 2
LEAN
}

run_md5_arm() {
  local arm="$1"
  local log="$tmp/$arm.log" announce="$tmp/$arm.announce"
  local mdir="$tmp/$arm.markers" client_log="$tmp/$arm.client"
  local request=$'md5-request\n' expected=$'md5-request\nmd5-reply\n'
  local rec client_fields loop_owner body_tid entry_tid done_tid close_ok bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md5" "$log" "$announce" "$arm" "$announce"
  run_client_simple "$addr_port" "$mdir" "" "$(hex_of "$request")" "$client_log"
  finish_caller "$log" || then_failed "the $arm caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md5)"
  record_is "$rec" loopOwnerTid bodyTid entryTid doneTid closeOk failText \
    beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the $arm caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "$arm loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "$arm bodyTid absent" "$rec"
  entry_tid="$(field entryTid "$rec")" || setup_error "$arm entryTid absent" "$rec"
  done_tid="$(field doneTid "$rec")" || setup_error "$arm doneTid absent" "$rec"
  close_ok="$(field closeOk "$rec")" || setup_error "$arm closeOk absent" "$rec"
  [ "$(field serve "$rec")" = "ok" ] ||
    then_failed "$arm serveSingleOwner returned [$(field serve "$rec")], expected ok" "record: [$rec]"
  [ "$(field failText "$rec")" = "-" ] ||
    then_failed "$arm handler failed: $(field failText "$rec")" "record: [$rec]"
  [ "$entry_tid" = "$loop_owner" ] && [ "$done_tid" = "$loop_owner" ] && [ "$body_tid" = "$loop_owner" ] ||
    then_failed "$arm handler tids entry=$entry_tid done=$done_tid body=$body_tid, expected loop owner $loop_owner" \
      "record: [$rec]"
  [ "$close_ok" = "1" ] || then_failed "$arm Op.close reported $close_ok, expected 1" "record: [$rec]"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  if [ "$arm" = "MD5a" ]; then
    [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
      then_failed "$arm directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
        "record: [$rec]"
  else
    [ $((ah - bh)) -eq 1 ] && [ $((af - bf)) -eq 1 ] ||
      then_failed "$arm directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=1 fallbacks=1" \
        "record: [$rec]"
  fi
  client_fields="$(one_complete_record "$client_log" client)"
  record_is "$client_fields" result len hex ||
    setup_error "$arm client record is not the declared field list" "record: [$client_fields]"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "$arm client observed $(field result "$client_fields"), expected eof" "record: [$client_fields]"
  [ "$(field len "$client_fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$client_fields")" = "$(hex_field "$expected")" ] ||
    then_failed "$arm client received len=$(field len "$client_fields") hex=$(field hex "$client_fields"), expected $expected" \
      "record: [$client_fields]"
  printf '%s\n' "$rec"
}

run_md5() {
  local src="$tmp/Md5.lean" exe="$tmp/md5"
  md5_source "$src"
  prepare_caller "$src" "$exe"
  run_md5_arm MD5a >/dev/null
  run_md5_arm MD5b >/dev/null
  printf 'MD5 Then holds — MD5a swept direct read+sendAll (hits=2, fallbacks=0), MD5b unswept fallback read+direct sendAll (hits=1, fallbacks=1)\n'
}

# ---------------------------------------------------------------------------------------------------
# MD6 — VM no-scope/runAsync integration, cross-thread first-wins, scoped control, pure-attempt inline
# ---------------------------------------------------------------------------------------------------
md6_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private def vmIoLift (act : IO Unit) : Runtime.VM Unit :=
  Runtime.VM.ioE (fun kok kerr => do
    try
      act
      kok ()
    catch err => kerr err)

private def runVmCounted {α : Type} (m : Runtime.VM α) : IO (α × Nat) := do
  let cell ← IO.Promise.new (α := Option α)
  let count ← Std.Mutex.new (0 : Nat)
  Runtime.VM.runAsync m (fun v => do
    let n ← count.atomically do
      let c ← get
      set (c + 1)
      pure (c + 1)
    if n == 1 then IO.Promise.resolve (some v) cell)
  match ← IO.wait (IO.Promise.result? cell) with
  | some (some v) =>
      let n ← count.atomically do pure (← get)
      pure (v, n)
  | _ => throw (IO.userError "the VM machine completed with no value")

private structure Md6aObs where
  bodyTid : Nat := 0
  resumeTid : Nat := 0
  resumeCount : Nat := 0
  requestHex : String := ""
  replyHex : String := ""
  failText : String := ""
deriving Inhabited

private def runMd6a (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md6aObs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        let machine : Runtime.VM ByteArray := do
          let req? ← Runtime.VM.recv c
          match req? with
          | none => throw (IO.userError "md6a: eof before request")
          | some req =>
              let _ ← vmIoLift (obs.atomically do modify (fun o => { o with requestHex := hexBytes req }))
              let reply := req ++ "md6a-reply\n".toUTF8
              Runtime.VM.sendAll c #[reply]
              let leafValue : Nat ← Runtime.VM.ioE (fun kok _ => kok 7)
              if leafValue != 7 then
                throw (IO.userError "md6a: ioLeaf value mismatch")
              Runtime.VM.close c
              return reply
        Runtime.VM.runAsync machine (fun reply => do
          let tid := (← IO.getTID).toNat
          let n ← obs.atomically do
            let o ← get
            let o' := { o with resumeTid := tid, replyHex := hexBytes reply,
                               resumeCount := o.resumeCount + 1 }
            set o'
            pure o'.resumeCount
          if n == 1 then completion.done ())
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, o) =>
      say (s!"md6a|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|resumeTid={o.resumeTid}" ++
        s!"|resumeCount={o.resumeCount}|requestHex={orDash o.requestHex}|replyHex={orDash o.replyHex}" ++
        s!"|failText={orDash o.failText}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

private structure Md6bObs where
  bodyTid : Nat := 0
  requestHex : String := ""
  replyHex : String := ""
  resumeCounts : String := "-"
  failText : String := ""
deriving Inhabited

private def runMd6b (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md6bObs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some _owner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        Runtime.Io.recvRaw c 64 (fun r => do
          match r with
          | .error err => completion.fail err
          | .ok none => completion.fail (IO.userError "md6b: eof before request")
          | .ok (some req) =>
              try
                let raiseOut ← runVmCounted
                  (Runtime.VM.requestScope (show Runtime.VM Unit from do throw (IO.userError "md6b-raise")))
                let abortOut ← runVmCounted
                  (Runtime.VM.requestScope
                    ((Runtime.VM.abort (IO.userError "md6b-abort-reason") : Runtime.VM Unit)))
                let ioOut ← runVmCounted
                  (show Runtime.VM Nat from do
                    let v : Nat ← Runtime.VM.ioE (fun kok _ => kok 11)
                    return v)
                let ioThrowOut ← runVmCounted
                  (Runtime.VM.requestScope
                    ((Runtime.VM.ioE (fun _ kerr => kerr (IO.userError "md6b-io-throw")) :
                      Runtime.VM Unit)))
                let raiseTxt := match raiseOut.1 with
                  | .error err => errorKind err ++ ":" ++ errorText err
                  | .ok _ => "unexpected-ok"
                  | .aborted err => "unexpected-abort:" ++ errorText err
                let abortTxt := match abortOut.1 with
                  | .aborted err => errorKind err ++ ":" ++ errorText err
                  | .ok _ => "unexpected-ok"
                  | .error err => "unexpected-error:" ++ errorText err
                let ioTxt := "io:" ++ toString ioOut.1
                let ioThrowTxt := match ioThrowOut.1 with
                  | .error err => errorKind err ++ ":" ++ errorText err
                  | .ok _ => "unexpected-ok"
                  | .aborted err => "unexpected-abort:" ++ errorText err
                let counts := s!"{raiseOut.2},{abortOut.2},{ioOut.2},{ioThrowOut.2}"
                let reply := req ++
                  ("|md6b-response|" ++ raiseTxt ++ "|" ++ abortTxt ++ "|" ++ ioTxt ++ "|" ++
                    ioThrowTxt ++ "\n").toUTF8
                obs.atomically do modify (fun o =>
                  { o with requestHex := hexBytes req, replyHex := hexBytes reply,
                           resumeCounts := counts })
                Runtime.Io.sendAllRaw c #[reply] (fun w => do
                  match w with
                  | .error err =>
                      obs.atomically do modify (fun o =>
                        { o with failText := errorKind err ++ ":" ++ errorText err })
                      completion.fail err
                  | .ok () =>
                      let _ ← Runtime.Io.closeRaw c
                      completion.done ())
              catch err =>
                obs.atomically do modify (fun o =>
                  { o with failText := errorKind err ++ ":" ++ errorText err })
                completion.fail err)
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (bh, bf, ah, af, serve, o) =>
      say (s!"md6b|bodyTid={o.bodyTid}|requestHex={orDash o.requestHex}" ++
        s!"|replyHex={orDash o.replyHex}|resumeCounts={orDash o.resumeCounts}" ++
        s!"|failText={orDash o.failText}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

private structure Md6cObs where
  registrationTid : Nat := 0
  helperTid : Nat := 0
  resumeTid : Nat := 0
  resumeValue : Nat := 0
  resumeCount : Nat := 0
  helperFinished : Bool := false
  failText : String := ""
deriving Inhabited

private def runMd6c : IO UInt32 := do
  let stored ← Std.Mutex.new (none : Option (Nat → IO Unit))
  let storedReady ← IO.Promise.new (α := Unit)
  let machine : Runtime.VM Nat := do
    let v : Nat ← Runtime.VM.ioE (fun kok _ => do
      stored.atomically do set (some kok)
      IO.Promise.resolve () storedReady)
    return v
  let obs ← Std.Mutex.new ({} : Md6cObs)
  let obsSet (f : Md6cObs → Md6cObs) : IO Unit := obs.atomically do modify f
  let registrationTid := (← IO.getTID).toNat
  obsSet (fun o => { o with registrationTid := registrationTid })
  let resumeCount ← Std.Mutex.new (0 : Nat)
  let resumed ← IO.Promise.new (α := Unit)
  Runtime.VM.runAsync machine (fun v => do
    let tid := (← IO.getTID).toNat
    let n ← resumeCount.atomically do
      let c ← get
      set (c + 1)
      pure (c + 1)
    if n == 1 then
      obsSet (fun o => { o with resumeTid := tid, resumeValue := v })
      IO.Promise.resolve () resumed)
  let _ ← IO.wait (IO.Promise.result? storedReady)
  let helperDone ← IO.Promise.new (α := Unit)
  let helperFail ← Std.Mutex.new (none : Option String)
  let helper ← IO.asTask (do
      try
        let htid := (← IO.getTID).toNat
        obsSet (fun o => { o with helperTid := htid })
        let stored? ← stored.atomically do pure (← get)
        match stored? with
        | none => throw (IO.userError "md6c: no stored leaf callback")
        | some kok =>
            kok 7
            kok 9
        obsSet (fun o => { o with helperFinished := true })
        IO.Promise.resolve () helperDone
      catch err =>
        helperFail.atomically do set (some (errorKind err ++ ":" ++ errorText err))
        IO.Promise.resolve () helperDone) _root_.Task.Priority.dedicated
  let _ ← IO.wait (IO.Promise.result? helperDone)
  let _ ← IO.wait helper
  let _ ← IO.wait (IO.Promise.result? resumed)
  let o ← obs.atomically do pure (← get)
  let count ← resumeCount.atomically do pure (← get)
  let fail ← helperFail.atomically do pure ((← get).getD "-")
  let merged := { o with resumeCount := count, failText := fail }
  say (s!"md6c|registrationTid={merged.registrationTid}|helperTid={merged.helperTid}" ++
    s!"|resumeTid={merged.resumeTid}|resumeValue={merged.resumeValue}" ++
    s!"|resumeCount={merged.resumeCount}|helperFinished={boolText merged.helperFinished}" ++
    s!"|failText={orDash merged.failText}")
  return 0

private structure Md6dObs where
  nonCancelledOutcomeKind : String := "-"
  nonCancelledOutcomeValue : String := "-"
  nonCancelledResumes : Nat := 0
  nonCancelledCleanups : Nat := 0
  cancelledOutcomeKind : String := "-"
  cancelledOutcomeText : String := "-"
  cancelledResumes : Nat := 0
  cancelledCleanups : Nat := 0
  cancelledPostSteps : Nat := 0
  cancelledLateAccepted : Bool := false
  cancelledResumeTid : Nat := 0
  stewardTid : Nat := 0
  stewardError : String := "-"
deriving Inhabited

private def runMd6d : IO UInt32 := do
  -- Non-cancelled scoped arm.
  let scope1 ← Runtime.Scope.new
  let cleanup1 ← Std.Mutex.new (0 : Nat)
  let out1 ← Std.Mutex.new (none : Option (Runtime.Outcome Nat))
  let res1 ← Std.Mutex.new (0 : Nat)
  let machine1 : Runtime.VM (Runtime.Outcome Nat) :=
    Runtime.VM.requestScope (Runtime.VM.withScope
      (fun s => Runtime.Scope.onExit s (cleanup1.atomically do modify (· + 1)))
      (show Runtime.VM Nat from do
        let v : Nat ← Runtime.VM.ioE (fun kok _ => kok 5)
        return v))
  Runtime.VM.runAsyncScoped scope1 machine1 (fun o => do
    let n ← res1.atomically do
      let c ← get
      set (c + 1)
      pure (c + 1)
    if n == 1 then out1.atomically do set (some o))
  let c1 ← cleanup1.atomically do pure (← get)
  let r1 ← res1.atomically do pure (← get)
  let o1? ← out1.atomically do pure (← get)
  let (k1, v1) := match o1? with
    | some (.ok v) => ("ok", toString v)
    | some (.error e) => ("error", errorKind e ++ ":" ++ errorText e)
    | some (.aborted e) => ("aborted", errorKind e ++ ":" ++ errorText e)
    | none => ("none", "-")
  -- Cancelled scoped arm.
  let outer ← Runtime.Scope.new
  let scopeRef ← Std.Mutex.new (none : Option Runtime.Scope)
  let leafParked ← IO.Promise.new (α := Unit)
  let cancelled ← IO.Promise.new (α := Unit)
  let resumed ← IO.Promise.new (α := Unit)
  let stored ← Std.Mutex.new (none : Option (Nat → IO Unit))
  let cleanup2 ← Std.Mutex.new (0 : Nat)
  let postSteps ← Std.Mutex.new (0 : Nat)
  let out2 ← Std.Mutex.new (none : Option (Runtime.Outcome Nat))
  let res2 ← Std.Mutex.new (0 : Nat)
  let resumeTid2 ← Std.Mutex.new (0 : Nat)
  let stewardErr ← Std.Mutex.new (none : Option String)
  let stewardTidRef ← Std.Mutex.new (0 : Nat)
  let machine2 : Runtime.VM (Runtime.Outcome Nat) :=
    Runtime.VM.requestScope (Runtime.VM.withScope
      (fun s => do
        scopeRef.atomically do set (some s)
        Runtime.Scope.onExit s (cleanup2.atomically do modify (· + 1)))
      (show Runtime.VM Nat from do
        let v : Nat ← Runtime.VM.ioE (fun kok _ => do
          stored.atomically do set (some kok)
          IO.Promise.resolve () leafParked)
        postSteps.atomically do modify (· + 1)
        return v))
  let steward ← IO.asTask (do
      try
        stewardTidRef.atomically do set ((← IO.getTID).toNat)
        let _ ← IO.wait (IO.Promise.result? leafParked)
        let s? ← scopeRef.atomically do pure (← get)
        match s? with
        | none => throw (IO.userError "md6d: no scope was published")
        | some s => Runtime.Scope.cancelNow s
        IO.Promise.resolve () cancelled
      catch err =>
        stewardErr.atomically do set (some (errorKind err ++ ":" ++ errorText err))
        IO.Promise.resolve () cancelled) _root_.Task.Priority.dedicated
  Runtime.VM.runAsyncScoped outer machine2 (fun o => do
    let n ← res2.atomically do
      let c ← get
      set (c + 1)
      pure (c + 1)
    if n == 1 then
      out2.atomically do set (some o)
      resumeTid2.atomically do set ((← IO.getTID).toNat)
      IO.Promise.resolve () resumed)
  let _ ← IO.wait (IO.Promise.result? leafParked)
  let _ ← IO.wait (IO.Promise.result? cancelled)
  let _ ← IO.wait (IO.Promise.result? resumed)
  -- Late completion after cancellation: must not run the machine continuation.
  let postBefore ← postSteps.atomically do pure (← get)
  let stored? ← stored.atomically do pure (← get)
  match stored? with
  | none => pure ()
  | some kok => kok 99
  let postAfter ← postSteps.atomically do pure (← get)
  let lateAccepted := postAfter > postBefore
  -- Repeat cancel and exit must leave cleanup count at one.
  let s? ← scopeRef.atomically do pure (← get)
  match s? with
  | none => pure ()
  | some s => do
      Runtime.Scope.cancelNow s
      Runtime.Scope.exit s
  let _ ← IO.wait steward
  let c2 ← cleanup2.atomically do pure (← get)
  let r2 ← res2.atomically do pure (← get)
  let tid2 ← resumeTid2.atomically do pure (← get)
  let o2? ← out2.atomically do pure (← get)
  let (k2, v2) := match o2? with
    | some (.ok v) => ("ok", toString v)
    | some (.error e) => ("error", errorKind e ++ ":" ++ errorText e)
    | some (.aborted e) => ("aborted", errorKind e ++ ":" ++ errorText e)
    | none => ("none", "-")
  let stid ← stewardTidRef.atomically do pure (← get)
  let serr ← stewardErr.atomically do pure ((← get).getD "-")
  say (s!"md6d|nonCancelledOutcomeKind={k1}|nonCancelledOutcomeValue={v1}" ++
    s!"|nonCancelledResumes={r1}|nonCancelledCleanups={c1}" ++
    s!"|cancelledOutcomeKind={k2}|cancelledOutcomeText={orDash v2}" ++
    s!"|cancelledResumes={r2}|cancelledCleanups={c2}" ++
    s!"|cancelledPostSteps={postAfter}|cancelledLateAccepted={boolText lateAccepted}" ++
    s!"|cancelledResumeTid={tid2}|stewardTid={stid}|stewardError={orDash serr}")
  return 0

private structure Md6eObs where
  bodyTid : Nat := 0
  resumeTid : Nat := 0
  resumeCount : Nat := 0
  inlineResume : Bool := false
  outcomeText : String := "-"
  replyHex : String := ""
  failText : String := ""
deriving Inhabited

private def runMd6e (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md6eObs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some _owner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let bodyTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
        Runtime.Io.recvRaw c 64 (fun r => do
          match r with
          | .error err => completion.fail err
          | .ok none => completion.fail (IO.userError "md6e: eof before request")
          | .ok (some req) =>
              try
                let inCall ← Std.Mutex.new true
                Runtime.VM.runAsync
                  (Runtime.VM.attempt ((pure (1 : Nat)) : Runtime.VM Nat))
                  (fun outcome => do
                    let tid := (← IO.getTID).toNat
                    let wasInCall ← inCall.atomically do pure (← get)
                    let txt := match outcome with
                      | .ok v => "ok:" ++ toString v
                      | .error err => "error:" ++ errorKind err ++ ":" ++ errorText err
                    let n ← obs.atomically do
                      let o ← get
                      let o' := { o with resumeTid := tid, resumeCount := o.resumeCount + 1,
                                         inlineResume := wasInCall, outcomeText := txt }
                      set o'
                      pure o'.resumeCount
                    if n != 1 then pure ())
                inCall.atomically do set false
                let o ← obs.atomically do pure (← get)
                let reply := req ++
                  ("|md6e|" ++ o.outcomeText ++ "|inline=" ++ boolText o.inlineResume ++ "\n").toUTF8
                obs.atomically do modify (fun x => { x with replyHex := hexBytes reply })
                Runtime.Io.sendAllRaw c #[reply] (fun w => do
                  match w with
                  | .error err =>
                      obs.atomically do modify (fun x =>
                        { x with failText := errorKind err ++ ":" ++ errorText err })
                      completion.fail err
                  | .ok () =>
                      let _ ← Runtime.Io.closeRaw c
                      completion.done ())
              catch err =>
                obs.atomically do modify (fun x =>
                  { x with failText := errorKind err ++ ":" ++ errorText err })
                completion.fail err)
        pure ()
      catch err =>
        completion.fail err
    let serve : String ← try
        match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (bh, bf, ah, af, serve, o) =>
      say (s!"md6e|bodyTid={o.bodyTid}|resumeTid={o.resumeTid}|resumeCount={o.resumeCount}" ++
        s!"|inlineResume={boolText o.inlineResume}|outcomeText={orDash o.outcomeText}" ++
        s!"|replyHex={orDash o.replyHex}|failText={orDash o.failText}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MD6a" :: announce :: _ => MachineDirectContract.runMd6a announce
  | "MD6b" :: announce :: _ => MachineDirectContract.runMd6b announce
  | "MD6c" :: _ => MachineDirectContract.runMd6c
  | "MD6d" :: _ => MachineDirectContract.runMd6d
  | "MD6e" :: announce :: _ => MachineDirectContract.runMd6e announce
  | _ => IO.println "md|usage=MD6a|MD6b|MD6c|MD6d|MD6e ..."; return 2
LEAN
}

run_md6a() {
  local log="$tmp/md6a.log" announce="$tmp/md6a.announce" mdir="$tmp/md6a.markers"
  local client_log="$tmp/md6a.client" rec client_fields
  local request=$'md6a-request\n' expected=$'md6a-request\nmd6a-reply\n'
  local loop_owner body_tid resume_tid bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md6" "$log" "$announce" MD6a "$announce"
  run_client_simple "$addr_port" "$mdir" "" "$(hex_of "$request")" "$client_log"
  finish_caller "$log" || then_failed "the MD6a caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md6a)"
  record_is "$rec" loopOwnerTid bodyTid resumeTid resumeCount requestHex replyHex failText \
    beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the MD6a caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD6a loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD6a bodyTid absent" "$rec"
  resume_tid="$(field resumeTid "$rec")" || setup_error "MD6a resumeTid absent" "$rec"
  [ "$(field serve "$rec")" = "ok" ] ||
    then_failed "MD6a serveSingleOwner returned [$(field serve "$rec")], expected ok" "record: [$rec]"
  [ "$(field failText "$rec")" = "-" ] ||
    then_failed "MD6a machine failed: $(field failText "$rec")" "record: [$rec]"
  [ "$(field resumeCount "$rec")" = "1" ] ||
    then_failed "MD6a runAsync resume ran $(field resumeCount "$rec") times, expected 1" "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] && [ "$resume_tid" = "$loop_owner" ] ||
    then_failed "MD6a body/resume tids $body_tid/$resume_tid are not loop owner $loop_owner" "record: [$rec]"
  [ "$(field requestHex "$rec")" = "$(hex_field "$request")" ] ||
    then_failed "MD6a machine read hex $(field requestHex "$rec"), expected $(hex_field "$request")" "record: [$rec]"
  [ "$(field replyHex "$rec")" = "$(hex_field "$expected")" ] ||
    then_failed "MD6a machine reply hex $(field replyHex "$rec"), expected $(hex_field "$expected")" "record: [$rec]"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD6a directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
      "record: [$rec]"
  client_fields="$(one_complete_record "$client_log" client)"
  record_is "$client_fields" result len hex ||
    setup_error "the MD6a client record is not the declared field list" "record: [$client_fields]"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "MD6a client observed $(field result "$client_fields"), expected eof" "record: [$client_fields]"
  [ "$(field len "$client_fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$client_fields")" = "$(hex_field "$expected")" ] ||
    then_failed "MD6a client received len=$(field len "$client_fields") hex=$(field hex "$client_fields"), expected $expected" \
      "record: [$client_fields]"
  printf 'MD6a Then holds — VM no-scope direct recv/sendAll/ioLeaf/close over direct route, hits=2\n'
}

run_md6b() {
  local log="$tmp/md6b.log" announce="$tmp/md6b.announce" mdir="$tmp/md6b.markers"
  local client_log="$tmp/md6b.client" rec client_fields
  local request=$'md6b-request' expected request_hex bh bf ah af
  expected="${request}|md6b-response|userError:md6b-raise|userError:md6b-abort-reason|io:11|userError:md6b-io-throw"$'\n'
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md6" "$log" "$announce" MD6b "$announce"
  run_client_simple "$addr_port" "$mdir" "" "$(hex_of "$request")" "$client_log"
  finish_caller "$log" || then_failed "the MD6b caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md6b)"
  record_is "$rec" bodyTid requestHex replyHex resumeCounts failText \
    beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the MD6b caller record is not the declared field list" "record: [$rec]"
  [ "$(field serve "$rec")" = "ok" ] ||
    then_failed "MD6b serveSingleOwner returned [$(field serve "$rec")], expected ok" "record: [$rec]"
  [ "$(field failText "$rec")" = "-" ] ||
    then_failed "MD6b body recorded a failure: $(field failText "$rec")" "record: [$rec]"
  request_hex="$(hex_field "$request")"
  [ "$(field requestHex "$rec")" = "$request_hex" ] ||
    then_failed "MD6b request hex $(field requestHex "$rec"), expected $request_hex" "record: [$rec]"
  [ "$(field replyHex "$rec")" = "$(hex_field "$expected")" ] ||
    then_failed "MD6b reply hex $(field replyHex "$rec"), expected $(hex_field "$expected")" "record: [$rec]"
  [ "$(field resumeCounts "$rec")" = "1,1,1,1" ] ||
    then_failed "MD6b requestScope resume counts are $(field resumeCounts "$rec"), expected 1,1,1,1 (no duplicate terminal)" \
      "record: [$rec]"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD6b directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
      "record: [$rec]"
  client_fields="$(one_complete_record "$client_log" client)"
  record_is "$client_fields" result len hex ||
    setup_error "the MD6b client record is not the declared field list" "record: [$client_fields]"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "MD6b client observed $(field result "$client_fields"), expected eof" "record: [$client_fields]"
  [ "$(field len "$client_fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$client_fields")" = "$(hex_field "$expected")" ] ||
    then_failed "MD6b client received len=$(field len "$client_fields") hex=$(field hex "$client_fields"), expected $expected" \
      "record: [$client_fields]"
  printf 'MD6b Then holds — requestScope raise/abort/ioLeaf outcomes exact over loopback, no duplicate terminal\n'
}

run_md6c() {
  local out="$tmp/md6c.out" rec reg_tid helper_tid resume_tid
  timeout "$watchdog" "$tmp/md6" MD6c >"$out" 2>&1 || {
    local st=$?
    if [ "$st" -eq 124 ] || [ "$st" -eq 137 ]; then
      setup_error "the MD6c caller did not return within ${watchdog}s" "$(tr '\n' ' ' <"$out" | cut -c1-400)"
    fi
    then_failed "the MD6c caller exited $st" "log: $(tr '\n' ' ' <"$out" | cut -c1-400)"
  }
  rec="$(one_complete_record "$out" md6c)"
  record_is "$rec" registrationTid helperTid resumeTid resumeValue resumeCount helperFinished failText ||
    setup_error "the MD6c caller record is not the declared field list" "record: [$rec]"
  reg_tid="$(field registrationTid "$rec")" || setup_error "MD6c registrationTid absent" "$rec"
  helper_tid="$(field helperTid "$rec")" || setup_error "MD6c helperTid absent" "$rec"
  resume_tid="$(field resumeTid "$rec")" || setup_error "MD6c resumeTid absent" "$rec"
  [ "$(field failText "$rec")" = "-" ] ||
    then_failed "MD6c helper failed: $(field failText "$rec")" "record: [$rec]"
  [ "$(field helperFinished "$rec")" = "1" ] ||
    then_failed "MD6c helper did not finish" "record: [$rec]"
  [ "$(field resumeCount "$rec")" = "1" ] ||
    then_failed "MD6c runAsync resume ran $(field resumeCount "$rec") times, expected 1" "record: [$rec]"
  [ "$(field resumeValue "$rec")" = "7" ] ||
    then_failed "MD6c resume value is $(field resumeValue "$rec"), expected first value 7" "record: [$rec]"
  [ "$resume_tid" = "$helper_tid" ] && [ "$helper_tid" != "$reg_tid" ] ||
    then_failed "MD6c resume tid $resume_tid should equal resolver helper tid $helper_tid and differ from registration tid $reg_tid" \
      "record: [$rec]"
  printf 'MD6c Then holds — cross-thread first-wins resume count=1 value=7 on resolver tid\n'
}

run_md6d() {
  local out="$tmp/md6d.out" rec
  timeout "$watchdog" "$tmp/md6" MD6d >"$out" 2>&1 || {
    local st=$?
    if [ "$st" -eq 124 ] || [ "$st" -eq 137 ]; then
      setup_error "the MD6d caller did not return within ${watchdog}s" "$(tr '\n' ' ' <"$out" | cut -c1-400)"
    fi
    then_failed "the MD6d caller exited $st" "log: $(tr '\n' ' ' <"$out" | cut -c1-400)"
  }
  rec="$(one_complete_record "$out" md6d)"
  record_is "$rec" nonCancelledOutcomeKind nonCancelledOutcomeValue nonCancelledResumes nonCancelledCleanups \
    cancelledOutcomeKind cancelledOutcomeText cancelledResumes cancelledCleanups cancelledPostSteps \
    cancelledLateAccepted cancelledResumeTid stewardTid stewardError ||
    setup_error "the MD6d caller record is not the declared field list" "record: [$rec]"
  [ "$(field nonCancelledOutcomeKind "$rec")" = "ok" ] &&
    [ "$(field nonCancelledOutcomeValue "$rec")" = "5" ] ||
    then_failed "MD6d non-cancelled scoped arm returned $(field nonCancelledOutcomeKind "$rec"):$(field nonCancelledOutcomeValue "$rec"), expected ok:5" \
      "record: [$rec]"
  [ "$(field nonCancelledResumes "$rec")" = "1" ] &&
    [ "$(field nonCancelledCleanups "$rec")" = "1" ] ||
    then_failed "MD6d non-cancelled scoped arm resumes=$(field nonCancelledResumes "$rec") cleanups=$(field nonCancelledCleanups "$rec"), expected 1/1" \
      "record: [$rec]"
  [ "$(field stewardError "$rec")" = "-" ] ||
    then_failed "MD6d steward error: $(field stewardError "$rec")" "record: [$rec]"
  [ "$(field cancelledOutcomeKind "$rec")" = "aborted" ] &&
    [ "$(field cancelledOutcomeText "$rec")" = "userError:VM: the scope was cancelled" ] ||
    then_failed "MD6d cancelled scoped arm returned $(field cancelledOutcomeKind "$rec"):$(field cancelledOutcomeText "$rec"), expected aborted with the scope-cancelled reason" \
      "record: [$rec]"
  [ "$(field cancelledResumes "$rec")" = "1" ] &&
    [ "$(field cancelledCleanups "$rec")" = "1" ] ||
    then_failed "MD6d cancelled scoped arm resumes=$(field cancelledResumes "$rec") cleanups=$(field cancelledCleanups "$rec"), expected 1/1" \
      "record: [$rec]"
  [ "$(field cancelledPostSteps "$rec")" = "0" ] &&
    [ "$(field cancelledLateAccepted "$rec")" = "0" ] ||
    then_failed "MD6d late completion advanced postSteps=$(field cancelledPostSteps "$rec") lateAccepted=$(field cancelledLateAccepted "$rec"), expected 0/0" \
      "record: [$rec]"
  [ "$(field cancelledResumeTid "$rec")" = "$(field stewardTid "$rec")" ] ||
    then_failed "MD6d cancelled resume tid $(field cancelledResumeTid "$rec") is not steward tid $(field stewardTid "$rec")" \
      "record: [$rec]"
  printf 'MD6d Then holds — scoped non-cancelled value/cleanup once; cancel aborts with cleanup once and late inert\n'
}

run_md6e() {
  local log="$tmp/md6e.log" announce="$tmp/md6e.announce" mdir="$tmp/md6e.markers"
  local client_log="$tmp/md6e.client" rec client_fields
  local request=$'md6e-request\n' expected=$'md6e-request\n|md6e|ok:1|inline=1\n'
  local request_hex body_tid resume_tid bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md6" "$log" "$announce" MD6e "$announce"
  run_client_simple "$addr_port" "$mdir" "" "$(hex_of "$request")" "$client_log"
  finish_caller "$log" || then_failed "the MD6e caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md6e)"
  record_is "$rec" bodyTid resumeTid resumeCount inlineResume outcomeText replyHex failText \
    beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the MD6e caller record is not the declared field list" "record: [$rec]"
  [ "$(field serve "$rec")" = "ok" ] ||
    then_failed "MD6e serveSingleOwner returned [$(field serve "$rec")], expected ok" "record: [$rec]"
  [ "$(field failText "$rec")" = "-" ] ||
    then_failed "MD6e body recorded a failure: $(field failText "$rec")" "record: [$rec]"
  [ "$(field outcomeText "$rec")" = "ok:1" ] ||
    then_failed "MD6e pure-attempt outcome is $(field outcomeText "$rec"), expected ok:1" "record: [$rec]"
  [ "$(field resumeCount "$rec")" = "1" ] ||
    then_failed "MD6e resume count is $(field resumeCount "$rec"), expected 1" "record: [$rec]"
  [ "$(field inlineResume "$rec")" = "1" ] ||
    then_failed "MD6e resume did not run inline during VM.runAsync" "record: [$rec]"
  body_tid="$(field bodyTid "$rec")"; resume_tid="$(field resumeTid "$rec")"
  [ "$body_tid" = "$resume_tid" ] ||
    then_failed "MD6e resume tid $resume_tid differs from loop-owner body tid $body_tid" "record: [$rec]"
  request_hex="$(hex_field "$request")"
  [ "$(field replyHex "$rec")" = "$(hex_field "$expected")" ] ||
    then_failed "MD6e reply hex $(field replyHex "$rec"), expected $(hex_field "$expected") (request $request_hex)" \
      "record: [$rec]"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD6e directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
      "record: [$rec]"
  client_fields="$(one_complete_record "$client_log" client)"
  record_is "$client_fields" result len hex ||
    setup_error "the MD6e client record is not the declared field list" "record: [$client_fields]"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "MD6e client observed $(field result "$client_fields"), expected eof" "record: [$client_fields]"
  [ "$(field len "$client_fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$client_fields")" = "$(hex_field "$expected")" ] ||
    then_failed "MD6e client received len=$(field len "$client_fields") hex=$(field hex "$client_fields"), expected $expected" \
      "record: [$client_fields]"
  printf 'MD6e Then holds — pure-attempt attempt resumes inline ok:1 on loop owner, response derived over direct route\n'
}

run_md6() {
  local src="$tmp/Md6.lean" exe="$tmp/md6"
  md6_source "$src"
  prepare_caller "$src" "$exe"
  run_md6a
  run_md6b
  run_md6c
  run_md6d
  run_md6e
  printf 'MD6 Then holds\n'
}

# ---------------------------------------------------------------------------------------------------
# MD8 — ordinary serveShared single-owner raw echo selects the direct path
# ---------------------------------------------------------------------------------------------------
md8_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private structure Md8Obs where
  bodyTid : Nat := 0
  readTid : Nat := 0
  writeTid : Nat := 0
  requestHex : String := ""
  responseHex : String := ""
  closeOk : Bool := false
  failText : String := ""
deriving Inhabited

private async def md8Echo (c : Runtime.Conn) (obs : Std.Mutex Md8Obs)
    (hc : Runtime.HarnessClock) : Unit := do
  (do
    let bodyTid := (← IO.getTID).toNat
    obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
    let hcClock := Runtime.HarnessClock.clock hc
    let noFire ← LeanIn.Task.Cancel.new
    let _ ← hcClock.scheduleCancel (offset 60000) noFire (pure ()) (pure ()))
  let r : Option (Except IO.Error (Option ByteArray)) :=
    await (LeanIn.Runtime.Io.recvStallRaw c (offset 60000) 1024)
  match r with
  | some (.ok (some req)) =>
      let reply : ByteArray := req ++ "md8-reply\n".toUTF8
      (do
        let readTid := (← IO.getTID).toNat
        obs.atomically do modify (fun o =>
          { o with readTid := readTid, requestHex := hexBytes req, responseHex := hexBytes reply }))
      let sent : Except IO.Error Unit := await (LeanIn.Runtime.Io.sendAllRaw c #[reply])
      match sent with
      | .ok () =>
          (do
            let writeTid := (← IO.getTID).toNat
            obs.atomically do modify (fun o => { o with writeTid := writeTid }))
          let closed : Bool := await (LeanIn.Runtime.Io.closeRaw c)
          (do obs.atomically do modify (fun o => { o with closeOk := closed }))
          if closed then
            return ()
          else
            throw (IO.userError "md8: closeRaw returned false")
      | .error err =>
          (do obs.atomically do modify (fun o =>
            { o with failText := errorKind err ++ ":" ++ errorText err }))
          throw err
  | some (.ok none) =>
      (do obs.atomically do modify (fun o => { o with failText := "eof" }))
      throw (IO.userError "md8: eof before request")
  | some (.error err) =>
      (do obs.atomically do modify (fun o =>
        { o with failText := errorKind err ++ ":" ++ errorText err }))
      throw err
  | none =>
      (do obs.atomically do modify (fun o => { o with failText := "stall" }))
      throw (IO.userError "md8: read stalled")

private def runMd8 (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let obs ← Std.Mutex.new ({} : Md8Obs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
      Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from md8Echo c obs hc)
    let serve : String ← try
        match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
    let addr? ← addrRef.atomically do pure (← get)
    let rebind ← match addr? with
      | none => pure "noaddr"
      | some addr =>
          try
            let l2 ← Runtime.Listener.bind addr
            Runtime.Listener.close l2
            let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
            pure "ok"
          catch err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, rebind, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, rebind, o) =>
      say (s!"md8|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|readTid={o.readTid}" ++
        s!"|writeTid={o.writeTid}|requestHex={orDash o.requestHex}" ++
        s!"|responseHex={orDash o.responseHex}|closeOk={boolText o.closeOk}" ++
        s!"|failText={orDash o.failText}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}|serve={serve}|rebind={rebind}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | path :: _ => MachineDirectContract.runMd8 path
  | _ => IO.println "md|usage=MD8 <announce>"; return 2
LEAN
}

run_md8() {
  local src="$tmp/Md8.lean" exe="$tmp/md8" log="$tmp/md8.log"
  local announce="$tmp/md8.announce" marker_dir="$tmp/md8.markers"
  local request=$'md8-request\n' expected=$'md8-request\nmd8-reply\n'
  local rec fields client_fields loop_owner body_tid read_tid write_tid
  local request_hex response_hex close_ok fail_text serve rebind bh bf ah af
  local want_req_hex want_resp_hex
  mkdir -p "$marker_dir"
  md8_source "$src"
  prepare_caller "$src" "$exe"
  start_caller_and_wait_addr "$exe" "$log" "$announce" "$announce"
  run_client_simple "$addr_port" "$marker_dir" "" "$(hex_of "$request")" "$tmp/md8.client"
  finish_caller "$log" || then_failed "the MD8 caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md8)"
  record_is "$rec" loopOwnerTid bodyTid readTid writeTid requestHex responseHex closeOk failText \
    beforeHits beforeFallbacks afterHits afterFallbacks serve rebind ||
    setup_error "the MD8 caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD8 loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD8 bodyTid absent" "$rec"
  read_tid="$(field readTid "$rec")" || setup_error "MD8 readTid absent" "$rec"
  write_tid="$(field writeTid "$rec")" || setup_error "MD8 writeTid absent" "$rec"
  request_hex="$(field requestHex "$rec")" || setup_error "MD8 requestHex absent" "$rec"
  response_hex="$(field responseHex "$rec")" || setup_error "MD8 responseHex absent" "$rec"
  close_ok="$(field closeOk "$rec")" || setup_error "MD8 closeOk absent" "$rec"
  fail_text="$(field failText "$rec")" || setup_error "MD8 failText absent" "$rec"
  serve="$(field serve "$rec")" || setup_error "MD8 serve absent" "$rec"
  rebind="$(field rebind "$rec")" || setup_error "MD8 rebind absent" "$rec"
  bh="$(field beforeHits "$rec")" || setup_error "MD8 beforeHits absent" "$rec"
  bf="$(field beforeFallbacks "$rec")" || setup_error "MD8 beforeFallbacks absent" "$rec"
  ah="$(field afterHits "$rec")" || setup_error "MD8 afterHits absent" "$rec"
  af="$(field afterFallbacks "$rec")" || setup_error "MD8 afterFallbacks absent" "$rec"
  [ "$serve" = "ok" ] ||
    then_failed "serveShared returned [$serve], expected ok" "record: [$rec]"
  [ "$fail_text" = "-" ] ||
    then_failed "MD8 body recorded a failure: $fail_text" "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] && [ "$read_tid" = "$loop_owner" ] && [ "$write_tid" = "$loop_owner" ] ||
    then_failed "body/read/write tids $body_tid/$read_tid/$write_tid are not all loop owner tid $loop_owner" \
      "record: [$rec]"
  want_req_hex="$(hex_field "$request")"
  want_resp_hex="$(hex_field "$expected")"
  [ "$request_hex" = "$want_req_hex" ] ||
    then_failed "body recorded request hex $request_hex, expected $want_req_hex" "record: [$rec]"
  [ "$response_hex" = "$want_resp_hex" ] ||
    then_failed "body recorded response hex $response_hex, expected $want_resp_hex" "record: [$rec]"
  [ "$close_ok" = "1" ] ||
    then_failed "closeRaw returned $close_ok, expected 1" "record: [$rec]"
  [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "directOpCounts delta is hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
      "record: [$rec]"
  [ "$rebind" = "ok" ] ||
    then_failed "rebinding the announced address after one no-op runOn failed: [$rebind]" \
      "the listener was not closed once"
  fields="$(one_complete_record "$tmp/md8.client" client)"
  record_is "$fields" result len hex ||
    setup_error "the MD8 client record is not the declared field list" "record: [$fields]"
  client_fields="$fields"
  [ "$(field result "$client_fields")" = "eof" ] ||
    then_failed "the client observed $(field result "$client_fields"), expected eof"
  [ "$(field len "$client_fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$client_fields")" = "$want_resp_hex" ] ||
    then_failed "the client received len=$(field len "$client_fields") hex=$(field hex "$client_fields"), expected the derived response $expected" \
      "record: [$client_fields]"
  printf 'MD8 Then holds — loopOwnerTid=%s hits=2 fallbacks=0 closeRaw=1 rebind=ok response=%s\n' \
    "$loop_owner" "$response_hex"
}

# ---------------------------------------------------------------------------------------------------
# MD9 — ordinary serveShared fallback cross-thread/control, close/stop/no-loss, raw-throw precedence
# ---------------------------------------------------------------------------------------------------
md9_source() {
  local file="$1"
  write_lean_header "$file"
  cat >>"$file" <<'LEAN'

namespace MachineDirectContract

private structure Md9Obs where
  bodyTid : Nat := 0
  readTid : Nat := 0
  writeTid : Nat := 0
  foreignCallerTid : Nat := 0
  readHex : String := ""
  writeHex : String := ""
  replyHex : String := ""
  closeOk : Bool := false
  failText : String := ""
  withdrawableResumeCount : Nat := 0
  terminalCalls : Nat := 0
  stoppedWrote : Bool := false
  stewardError : String := "-"
  rebindControl : String := "-"
deriving Inhabited

private async def md9aBody (c : Runtime.Conn) (obs : Std.Mutex Md9Obs) (markerDir : String)
    (gate : IO.Promise Unit)
    (readCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray)))
    (writeCell : LeanIn.Runtime.RawCell (Except IO.Error Unit)) : Unit := do
  (do
    let bodyTid := (← IO.getTID).toNat
    obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
    Runtime.Io.recvRaw c 1 (fun r => do
      let readTid := (← IO.getTID).toNat
      obs.atomically do modify (fun o => { o with readTid := readTid })
      LeanIn.Runtime.RawCell.resolve readCell r)
    writeMarker markerDir "md9a-read-ordered"
    let _ ← IO.asTask (do
        try
          let _ ← IO.wait (IO.Promise.result? gate)
          let ftid := (← IO.getTID).toNat
          obs.atomically do modify (fun o => { o with foreignCallerTid := ftid })
          Runtime.Io.sendRaw c "md9a-foreign".toUTF8 (fun w => do
            let wtid := (← IO.getTID).toNat
            obs.atomically do modify (fun o =>
              { o with writeTid := wtid, writeHex := hexBytes "md9a-foreign".toUTF8 })
            LeanIn.Runtime.RawCell.resolve writeCell w)
        catch err =>
          obs.atomically do modify (fun o =>
            { o with failText := "foreign:" ++ errorKind err ++ ":" ++ errorText err })
          LeanIn.Runtime.RawCell.resolve writeCell (.error err)) _root_.Task.Priority.dedicated
    IO.Promise.resolve () gate)
  let rr : Except IO.Error (Option ByteArray) := await (LeanIn.Runtime.RawCell.await readCell)
  let wr : Except IO.Error Unit := await (LeanIn.Runtime.RawCell.await writeCell)
  match rr with
  | .error err =>
      (do obs.atomically do modify (fun o =>
        { o with failText := errorKind err ++ ":" ++ errorText err }))
      throw err
  | .ok none =>
      (do obs.atomically do modify (fun o => { o with failText := "eof" }))
      throw (IO.userError "md9a: eof before request byte")
  | .ok (some bytes) =>
      match wr with
      | .error err =>
          (do obs.atomically do modify (fun o =>
            { o with failText := errorKind err ++ ":" ++ errorText err }))
          throw err
      | .ok () =>
          (do
            let closeOk ← Runtime.Io.closeRaw c
            obs.atomically do modify (fun o =>
              { o with readHex := hexBytes bytes, closeOk := closeOk,
                       terminalCalls := o.terminalCalls + 1 }))
          return ()

private async def md9bBody (c : Runtime.Conn) (obs : Std.Mutex Md9Obs)
    (resumeCount : Std.Mutex Nat) (markerDir : String)
    (readCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray))) : Unit := do
  (do
    let bodyTid := (← IO.getTID).toNat
    obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
    let resume : Except IO.Error (Option ByteArray) → IO Unit := fun _ =>
      resumeCount.atomically do modify (· + 1)
    let withdraw ← Runtime.Io.recvWithdrawable c 1 resume
    withdraw
    let afterWithdraw ← resumeCount.atomically do pure (← get)
    obs.atomically do modify (fun o => { o with withdrawableResumeCount := afterWithdraw })
    Runtime.Io.recvRaw c 1 (fun r => do
      let readTid := (← IO.getTID).toNat
      let hex := match r with
        | .ok (some bytes) => hexBytes bytes
        | _ => "-"
      obs.atomically do modify (fun o => { o with readTid := readTid, readHex := hex })
      LeanIn.Runtime.RawCell.resolve readCell r)
    writeMarker markerDir "md9b-read-ordered")
  let rr : Except IO.Error (Option ByteArray) := await (LeanIn.Runtime.RawCell.await readCell)
  match rr with
  | .error err =>
      (do obs.atomically do modify (fun o =>
        { o with failText := errorKind err ++ ":" ++ errorText err }))
      throw err
  | .ok none =>
      (do obs.atomically do modify (fun o => { o with failText := "eof" }))
      throw (IO.userError "md9b: eof before byte")
  | .ok (some bytes) =>
      (do
        let lateCount ← resumeCount.atomically do pure (← get)
        let closeOk ← Runtime.Io.closeRaw c
        obs.atomically do modify (fun o =>
          { o with readHex := hexBytes bytes, withdrawableResumeCount := lateCount,
                   closeOk := closeOk, terminalCalls := o.terminalCalls + 1 }))
      return ()

private async def md9cBody (c : Runtime.Conn) (obs : Std.Mutex Md9Obs) (markerDir : String)
    (readCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray)))
    (writeCell : LeanIn.Runtime.RawCell (Except IO.Error Unit)) : Unit := do
  (do
    let bodyTid := (← IO.getTID).toNat
    obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
    Runtime.Io.recvRaw c 1 (fun r => do
      let readTid := (← IO.getTID).toNat
      let hex := match r with
        | .ok (some bytes) => hexBytes bytes
        | _ => "-"
      obs.atomically do modify (fun o => { o with readTid := readTid, readHex := hex })
      LeanIn.Runtime.RawCell.resolve readCell r)
    writeMarker markerDir "bodyReadArmed")
  let rr : Except IO.Error (Option ByteArray) := await (LeanIn.Runtime.RawCell.await readCell)
  match rr with
  | .error err =>
      (do obs.atomically do modify (fun o =>
        { o with failText := errorKind err ++ ":" ++ errorText err }))
      throw err
  | .ok none =>
      (do obs.atomically do modify (fun o => { o with failText := "eof" }))
      throw (IO.userError "md9c: eof before request byte")
  | .ok (some bytes) =>
      let reply : ByteArray := bytes ++ "-md9c-reply".toUTF8
      (do
        Runtime.Io.sendAllRaw c #[reply] (fun w => do
          let writeTid := (← IO.getTID).toNat
          obs.atomically do modify (fun o =>
            { o with writeTid := writeTid, replyHex := hexBytes reply })
          LeanIn.Runtime.RawCell.resolve writeCell w))
      let wr : Except IO.Error Unit := await (LeanIn.Runtime.RawCell.await writeCell)
      match wr with
      | .error err =>
          (do obs.atomically do modify (fun o =>
            { o with failText := errorKind err ++ ":" ++ errorText err }))
          throw err
      | .ok () =>
          let closed : Bool := await (LeanIn.Runtime.Io.closeRaw c)
          (do
            obs.atomically do modify (fun o =>
              { o with closeOk := closed, terminalCalls := o.terminalCalls + 1 }))
          if closed then
            return ()
          else
            throw (IO.userError "md9c: closeRaw returned false")

private async def md9d1Body (c : Runtime.Conn) (obs : Std.Mutex Md9Obs)
    (neverCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray))) : Unit := do
  (do
    let bodyTid := (← IO.getTID).toNat
    obs.atomically do modify (fun o => { o with bodyTid := bodyTid })
    Runtime.Io.recvRaw c 1 (fun _r => do
      let readTid := (← IO.getTID).toNat
      obs.atomically do modify (fun o => { o with readTid := readTid })
      throw (IO.userError "md9d-raw-throw")))
  let _rr : Except IO.Error (Option ByteArray) := await (LeanIn.Runtime.RawCell.await neverCell)
  return ()

private async def md9d2Body (c : Runtime.Conn) (obs : Std.Mutex Md9Obs) : Unit := do
  (do
    let bodyTid := (← IO.getTID).toNat
    obs.atomically do modify (fun o => { o with bodyTid := bodyTid }))
  throw (IO.userError "md9d-body-error")

private def rebindControlCheck {cap : Nat} (lp : Runtime.Io.CarrierLoop)
    (e : Runtime.Executor cap) : IO String := do
  try
    let first ← Runtime.Listener.bind (Runtime.loopback 0)
    let firstAddr ← Runtime.Listener.sockName first
    Runtime.Listener.close first
    let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
    let second ← Runtime.Listener.bind firstAddr
    let secondAddr ← Runtime.Listener.sockName second
    Runtime.Listener.close second
    let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
    if toString secondAddr != toString firstAddr then
      pure "error:mismatch"
    else pure "ok"
  catch err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)

private def runMd9a (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md9Obs)
  let gate ← IO.Promise.new (α := Unit)
  let readCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray)) ←
    LeanIn.Runtime.RawCell.new
  let writeCell : LeanIn.Runtime.RawCell (Except IO.Error Unit) ← LeanIn.Runtime.RawCell.new
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
      Runtime.Shared.ofEAsync
        (show LeanIn.Task.EAsync IO.Error Unit from md9aBody c obs markerDir gate readCell writeCell)
    let serve : String ← try
        match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, o) =>
      say (s!"md9a|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|foreignCallerTid={o.foreignCallerTid}" ++
        s!"|readTid={o.readTid}|writeTid={o.writeTid}|readHex={orDash o.readHex}" ++
        s!"|writeHex={orDash o.writeHex}|closeOk={boolText o.closeOk}|failText={orDash o.failText}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

private def runMd9b (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md9Obs)
  let resumeCount ← Std.Mutex.new (0 : Nat)
  let readCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray)) ←
    LeanIn.Runtime.RawCell.new
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
      Runtime.Shared.ofEAsync
        (show LeanIn.Task.EAsync IO.Error Unit from md9bBody c obs resumeCount markerDir readCell)
    let serve : String ← try
        match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve, o) =>
      say (s!"md9b|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|readTid={o.readTid}" ++
        s!"|readHex={orDash o.readHex}|withdrawableResumeCount={o.withdrawableResumeCount}" ++
        s!"|closeOk={boolText o.closeOk}|failText={orDash o.failText}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

private def runMd9c (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md9Obs)
  let readCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray)) ←
    LeanIn.Runtime.RawCell.new
  let writeCell : LeanIn.Runtime.RawCell (Except IO.Error Unit) ← LeanIn.Runtime.RawCell.new
  let stewardErr ← Std.Mutex.new (none : Option String)
  let steward ← IO.asTask (do
      try
        waitMarker markerDir "bodyReadArmed" 20000
        e.stop
        writeMarker markerDir "stopped"
        obs.atomically do modify (fun o => { o with stoppedWrote := true })
      catch err =>
        stewardErr.atomically do set (some (errorKind err ++ ":" ++ errorText err))) _root_.Task.Priority.dedicated
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
      Runtime.Shared.ofEAsync
        (show LeanIn.Task.EAsync IO.Error Unit from md9cBody c obs markerDir readCell writeCell)
    let serve : String ← try
        match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () => pure "ok"
        | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
      catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks, serve)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serve) =>
      let _ ← IO.wait steward
      let o ← obs.atomically do pure (← get)
      let err ← stewardErr.atomically do pure ((← get).getD "-")
      say (s!"md9c|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|readTid={o.readTid}" ++
        s!"|writeTid={o.writeTid}|requestHex={orDash o.readHex}|replyHex={orDash o.replyHex}" ++
        s!"|closeOk={boolText o.closeOk}|failText={orDash o.failText}" ++
        s!"|terminalCalls={o.terminalCalls}|stoppedWrote={boolText o.stoppedWrote}" ++
        s!"|stewardError={orDash err}|beforeHits={bh}|beforeFallbacks={bf}" ++
        s!"|afterHits={ah}|afterFallbacks={af}|serve={serve}")
      Runtime.Io.stop
      return 0

private def runMd9d1 (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md9Obs)
  let neverCell : LeanIn.Runtime.RawCell (Except IO.Error (Option ByteArray)) ←
    LeanIn.Runtime.RawCell.new
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
      Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from md9d1Body c obs neverCell)
    let serveKind ← Std.Mutex.new "none"
    let serveText ← Std.Mutex.new "-"
    let serveOutcome : String ← try
        match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () =>
            serveKind.atomically do set "ok"
            pure "ok"
        | .error err =>
            serveKind.atomically do set (errorKind err)
            serveText.atomically do set (errorText err)
            pure "error"
      catch err =>
        serveKind.atomically do set (errorKind err)
        serveText.atomically do set (errorText err)
        pure "throw"
    let kind ← serveKind.atomically do pure (← get)
    let text ← serveText.atomically do pure (← get)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
    let rebindControl ← rebindControlCheck lp e
    let addr? ← addrRef.atomically do pure (← get)
    let rebind ← match addr? with
      | none => pure "noaddr"
      | some addr =>
          try
            let l2 ← Runtime.Listener.bind addr
            Runtime.Listener.close l2
            let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
            pure "ok"
          catch err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks,
      serveOutcome, kind, text, rebindControl, rebind, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serveOutcome, kind, text, rebindControl, rebind, o) =>
      say (s!"md9d1|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|readTid={o.readTid}" ++
        s!"|terminalCalls={o.terminalCalls}|serve={serveOutcome}|serveKind={kind}" ++
        s!"|serveText={orDash text}|rebindControl={rebindControl}|rebind={rebind}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}")
      Runtime.Io.stop
      return 0

private def runMd9d2 (announcePath : String) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let obs ← Std.Mutex.new ({} : Md9Obs)
  let report ← Runtime.withCarrierLoop fun lp => do
    let some loopOwner ← lp.ownerTid?
      | return Except.error "the caller-owned loop reports no owning thread"
    let (beforeHits, beforeFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let addrRef ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      addrRef.atomically do set (some addr)
      IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
    let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
      Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from md9d2Body c obs)
    let serveKind ← Std.Mutex.new "none"
    let serveText ← Std.Mutex.new "-"
    let serveOutcome : String ← try
        match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body with
        | .ok () =>
            serveKind.atomically do set "ok"
            pure "ok"
        | .error err =>
            serveKind.atomically do set (errorKind err)
            serveText.atomically do set (errorText err)
            pure "error"
      catch err =>
        serveKind.atomically do set (errorKind err)
        serveText.atomically do set (errorText err)
        pure "throw"
    let kind ← serveKind.atomically do pure (← get)
    let text ← serveText.atomically do pure (← get)
    let (afterHits, afterFallbacks) ← Runtime.Io.CarrierLoop.directOpCounts lp
    let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
    let rebindControl ← rebindControlCheck lp e
    let addr? ← addrRef.atomically do pure (← get)
    let rebind ← match addr? with
      | none => pure "noaddr"
      | some addr =>
          try
            let l2 ← Runtime.Listener.bind addr
            Runtime.Listener.close l2
            let _ ← Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
            pure "ok"
          catch err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    let o ← obs.atomically do pure (← get)
    return Except.ok (loopOwner, beforeHits, beforeFallbacks, afterHits, afterFallbacks,
      serveOutcome, kind, text, rebindControl, rebind, o)
  match report with
  | .error msg =>
      IO.eprintln s!"mdcontract: {msg}"
      return 2
  | .ok (loopOwner, bh, bf, ah, af, serveOutcome, kind, text, rebindControl, rebind, o) =>
      say (s!"md9d2|loopOwnerTid={loopOwner}|bodyTid={o.bodyTid}|terminalCalls={o.terminalCalls}" ++
        s!"|serve={serveOutcome}|serveKind={kind}|serveText={orDash text}" ++
        s!"|rebindControl={rebindControl}|rebind={rebind}" ++
        s!"|beforeHits={bh}|beforeFallbacks={bf}|afterHits={ah}|afterFallbacks={af}")
      Runtime.Io.stop
      return 0

end MachineDirectContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | "MD9a" :: announce :: marker :: _ => MachineDirectContract.runMd9a announce marker
  | "MD9b" :: announce :: marker :: _ => MachineDirectContract.runMd9b announce marker
  | "MD9c" :: announce :: marker :: _ => MachineDirectContract.runMd9c announce marker
  | "MD9d1" :: announce :: _ => MachineDirectContract.runMd9d1 announce
  | "MD9d2" :: announce :: _ => MachineDirectContract.runMd9d2 announce
  | _ => IO.println "md|usage=MD9a|MD9b|MD9c|MD9d1|MD9d2 <announce> [marker-dir]"; return 2
LEAN
}

check_client_exact() {
  local client_log="$1" expected="$2" arm="$3" fields
  fields="$(one_complete_record "$client_log" client)"
  record_is "$fields" result len hex ||
    setup_error "$arm client record is not the declared field list" "record: [$fields]"
  [ "$(field result "$fields")" = "eof" ] ||
    then_failed "$arm client observed $(field result "$fields"), expected eof" "record: [$fields]"
  [ "$(field len "$fields")" = "$(printf '%s' "$expected" | wc -c | tr -d ' ')" ] &&
    [ "$(field hex "$fields")" = "$(hex_field "$expected")" ] ||
    then_failed "$arm client received len=$(field len "$fields") hex=$(field hex "$fields"), expected [$expected]" \
      "record: [$fields]"
}

run_md9a() {
  local log="$tmp/md9a.log" announce="$tmp/md9a.announce" mdir="$tmp/md9a.markers"
  local client_log="$tmp/md9a.client" rec
  local loop_owner body_tid fc_tid read_tid write_tid read_hex write_hex close_ok fail_text serve
  local bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md9" "$log" "$announce" MD9a "$announce" "$mdir"
  run_client_simple "$addr_port" "$mdir" "md9a-read-ordered" "$(hex_of "R")" "$client_log"
  finish_caller "$log" || then_failed "the MD9a caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md9a)"
  record_is "$rec" loopOwnerTid bodyTid foreignCallerTid readTid writeTid readHex writeHex \
    closeOk failText beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the MD9a caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD9a loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD9a bodyTid absent" "$rec"
  fc_tid="$(field foreignCallerTid "$rec")" || setup_error "MD9a foreignCallerTid absent" "$rec"
  read_tid="$(field readTid "$rec")" || setup_error "MD9a readTid absent" "$rec"
  write_tid="$(field writeTid "$rec")" || setup_error "MD9a writeTid absent" "$rec"
  read_hex="$(field readHex "$rec")" || setup_error "MD9a readHex absent" "$rec"
  write_hex="$(field writeHex "$rec")" || setup_error "MD9a writeHex absent" "$rec"
  close_ok="$(field closeOk "$rec")" || setup_error "MD9a closeOk absent" "$rec"
  fail_text="$(field failText "$rec")" || setup_error "MD9a failText absent" "$rec"
  serve="$(field serve "$rec")" || setup_error "MD9a serve absent" "$rec"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ "$serve" = "ok" ] ||
    then_failed "MD9a serveShared returned [$serve], expected ok" "record: [$rec]"
  [ "$fail_text" = "-" ] ||
    then_failed "MD9a recorded a failure: $fail_text" "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] && [ "$read_tid" = "$loop_owner" ] && [ "$write_tid" = "$loop_owner" ] ||
    then_failed "MD9a body/read/write tids $body_tid/$read_tid/$write_tid are not loop owner tid $loop_owner" \
      "record: [$rec]"
  [ "$fc_tid" != "$loop_owner" ] ||
    then_failed "MD9a foreign caller tid $fc_tid equals loop owner tid $loop_owner; the call was not cross-thread" \
      "record: [$rec]"
  [ "$read_hex" = "$(hex_of "R")" ] ||
    then_failed "MD9a read hex $read_hex, expected $(hex_of "R")" "record: [$rec]"
  [ "$write_hex" = "$(hex_of "md9a-foreign")" ] ||
    then_failed "MD9a foreign write hex $write_hex, expected $(hex_of "md9a-foreign")" "record: [$rec]"
  [ "$close_ok" = "1" ] || then_failed "MD9a closeRaw was not 1" "record: [$rec]"
  [ $((ah - bh)) -eq 1 ] && [ $((af - bf)) -eq 1 ] ||
    then_failed "MD9a directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=1 fallbacks=1" \
      "record: [$rec]"
  check_client_exact "$client_log" "md9a-foreign" MD9a
  printf 'MD9a Then holds — cross-thread raw leaf fallback owner-tid hits=1 fallbacks=1 exact bytes+EOF\n'
}

run_md9b() {
  local log="$tmp/md9b.log" announce="$tmp/md9b.announce" mdir="$tmp/md9b.markers"
  local client_log="$tmp/md9b.client" rec loop_owner body_tid read_tid read_hex
  local resume_count close_ok fail_text serve bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md9" "$log" "$announce" MD9b "$announce" "$mdir"
  run_client_simple "$addr_port" "$mdir" "md9b-read-ordered" "$(hex_of "C")" "$client_log"
  finish_caller "$log" || then_failed "the MD9b caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md9b)"
  record_is "$rec" loopOwnerTid bodyTid readTid readHex withdrawableResumeCount closeOk failText \
    beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the MD9b caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD9b loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD9b bodyTid absent" "$rec"
  read_tid="$(field readTid "$rec")" || setup_error "MD9b readTid absent" "$rec"
  read_hex="$(field readHex "$rec")" || setup_error "MD9b readHex absent" "$rec"
  resume_count="$(field withdrawableResumeCount "$rec")" ||
    setup_error "MD9b withdrawableResumeCount absent" "$rec"
  close_ok="$(field closeOk "$rec")" || setup_error "MD9b closeOk absent" "$rec"
  fail_text="$(field failText "$rec")" || setup_error "MD9b failText absent" "$rec"
  serve="$(field serve "$rec")" || setup_error "MD9b serve absent" "$rec"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ "$serve" = "ok" ] ||
    then_failed "MD9b serveShared returned [$serve], expected ok" "record: [$rec]"
  [ "$fail_text" = "-" ] ||
    then_failed "MD9b recorded a failure: $fail_text" "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] && [ "$read_tid" = "$loop_owner" ] ||
    then_failed "MD9b body/read tids $body_tid/$read_tid are not loop owner tid $loop_owner" "record: [$rec]"
  [ "$read_hex" = "$(hex_of "C")" ] ||
    then_failed "MD9b direct read hex $read_hex, expected $(hex_of "C")" "record: [$rec]"
  [ "$resume_count" = "0" ] ||
    then_failed "MD9b withdrawable resume ran $resume_count times, expected 0" "record: [$rec]"
  [ "$close_ok" = "1" ] || then_failed "MD9b closeRaw was not 1" "record: [$rec]"
  [ $((ah - bh)) -eq 1 ] && [ $((af - bf)) -eq 1 ] ||
    then_failed "MD9b directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=1 fallbacks=1" \
      "record: [$rec]"
  check_client_exact "$client_log" "" MD9b
  printf 'MD9b Then holds — withdrawable withdrawn (resume=0) then direct one-byte read hits=1 fallbacks=1 EOF\n'
}

run_md9c() {
  local log="$tmp/md9c.log" announce="$tmp/md9c.announce" mdir="$tmp/md9c.markers"
  local client_log="$tmp/md9c.client" rec loop_owner body_tid read_tid write_tid request_hex reply_hex
  local close_ok fail_text terminal_calls stopped_wrote steward_error serve bh bf ah af
  local expected="Q-md9c-reply"
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md9" "$log" "$announce" MD9c "$announce" "$mdir"
  run_client_simple "$addr_port" "$mdir" "stopped" "$(hex_of "Q")" "$client_log"
  finish_caller "$log" || then_failed "the MD9c caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md9c)"
  record_is "$rec" loopOwnerTid bodyTid readTid writeTid requestHex replyHex closeOk failText \
    terminalCalls stoppedWrote stewardError beforeHits beforeFallbacks afterHits afterFallbacks serve ||
    setup_error "the MD9c caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD9c loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD9c bodyTid absent" "$rec"
  read_tid="$(field readTid "$rec")" || setup_error "MD9c readTid absent" "$rec"
  write_tid="$(field writeTid "$rec")" || setup_error "MD9c writeTid absent" "$rec"
  request_hex="$(field requestHex "$rec")" || setup_error "MD9c requestHex absent" "$rec"
  reply_hex="$(field replyHex "$rec")" || setup_error "MD9c replyHex absent" "$rec"
  close_ok="$(field closeOk "$rec")" || setup_error "MD9c closeOk absent" "$rec"
  fail_text="$(field failText "$rec")" || setup_error "MD9c failText absent" "$rec"
  terminal_calls="$(field terminalCalls "$rec")" || setup_error "MD9c terminalCalls absent" "$rec"
  stopped_wrote="$(field stoppedWrote "$rec")" || setup_error "MD9c stoppedWrote absent" "$rec"
  steward_error="$(field stewardError "$rec")" || setup_error "MD9c stewardError absent" "$rec"
  serve="$(field serve "$rec")" || setup_error "MD9c serve absent" "$rec"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ "$serve" = "ok" ] ||
    then_failed "MD9c serveShared returned [$serve], expected ok" "record: [$rec]"
  [ "$stopped_wrote" = "1" ] ||
    then_failed "MD9c steward did not write the stopped marker after Executor.stop" "record: [$rec]"
  [ "$steward_error" = "-" ] ||
    then_failed "MD9c steward reported an error: $steward_error" "record: [$rec]"
  [ "$terminal_calls" = "1" ] ||
    then_failed "MD9c body terminal count is $terminal_calls, expected 1" "record: [$rec]"
  [ "$fail_text" = "-" ] ||
    then_failed "MD9c body recorded a failure: $fail_text" "record: [$rec]"
  [ "$request_hex" = "$(hex_field "Q")" ] ||
    then_failed "MD9c body read hex $request_hex, expected $(hex_field "Q")" "record: [$rec]"
  [ "$reply_hex" = "$(hex_field "$expected")" ] ||
    then_failed "MD9c body reply hex $reply_hex, expected $(hex_field "$expected")" "record: [$rec]"
  [ "$close_ok" = "1" ] || then_failed "MD9c closeRaw was not 1" "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] && [ "$read_tid" = "$loop_owner" ] && [ "$write_tid" = "$loop_owner" ] ||
    then_failed "MD9c body/read/write tids $body_tid/$read_tid/$write_tid are not loop owner tid $loop_owner" \
      "record: [$rec]"
  [ $((ah - bh)) -eq 2 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD9c directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=2 fallbacks=0" \
      "record: [$rec]"
  check_client_exact "$client_log" "$expected" MD9c
  printf 'MD9c Then holds — stop relieved pending direct read, serve=ok, exact reply+EOF, terminalCalls=1 hits=2\n'
}

run_md9d1() {
  local log="$tmp/md9d1.log" announce="$tmp/md9d1.announce" mdir="$tmp/md9d1.markers"
  local client_log="$tmp/md9d1.client" rec loop_owner body_tid read_tid terminal_calls
  local serve serve_kind serve_text rebind_control rebind bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md9" "$log" "$announce" MD9d1 "$announce" "$mdir"
  run_client_simple "$addr_port" "$mdir" "" "$(hex_of "X")" "$client_log"
  finish_caller "$log" || then_failed "the MD9d1 caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md9d1)"
  record_is "$rec" loopOwnerTid bodyTid readTid terminalCalls serve serveKind serveText \
    rebindControl rebind beforeHits beforeFallbacks afterHits afterFallbacks ||
    setup_error "the MD9d1 caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD9d1 loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD9d1 bodyTid absent" "$rec"
  read_tid="$(field readTid "$rec")" || setup_error "MD9d1 readTid absent" "$rec"
  terminal_calls="$(field terminalCalls "$rec")" || setup_error "MD9d1 terminalCalls absent" "$rec"
  serve="$(field serve "$rec")" || setup_error "MD9d1 serve absent" "$rec"
  serve_kind="$(field serveKind "$rec")" || setup_error "MD9d1 serveKind absent" "$rec"
  serve_text="$(field serveText "$rec")" || setup_error "MD9d1 serveText absent" "$rec"
  rebind_control="$(field rebindControl "$rec")" || setup_error "MD9d1 rebindControl absent" "$rec"
  rebind="$(field rebind "$rec")" || setup_error "MD9d1 rebind absent" "$rec"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ "$rebind_control" = "ok" ] ||
    setup_error "MD9d1 affirmative bind-close-rebind control failed: [$rebind_control]" \
      "record: [$rec]"
  [ "$serve" = "error" ] ||
    then_failed "MD9d1 serveShared returned [$serve], expected the raw callback error" "record: [$rec]"
  [ "$serve_kind" = "userError" ] && [ "$serve_text" = "md9d-raw-throw" ] ||
    then_failed "MD9d1 serveShared returned $serve_kind [$serve_text], expected userError [md9d-raw-throw]" \
      "record: [$rec]"
  [ "$terminal_calls" = "0" ] ||
    then_failed "MD9d1 body reached its terminal $terminal_calls times after a raw callback throw" \
      "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] && [ "$read_tid" = "$loop_owner" ] ||
    then_failed "MD9d1 body/read tids $body_tid/$read_tid are not loop owner tid $loop_owner" "record: [$rec]"
  [ $((ah - bh)) -eq 1 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD9d1 directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected hits=1 fallbacks=0" \
      "record: [$rec]"
  [ "$rebind" = "ok" ] ||
    then_failed "MD9d1 rebinding the announced address after one no-op runOn failed: [$rebind]" \
      "the listener was not closed once"
  check_client_exact "$client_log" "" MD9d1
  printf 'MD9d1 Then holds — raw callback throw returned userError, peer EOF, rebind=ok hits=1 fallbacks=0\n'
}

run_md9d2() {
  local log="$tmp/md9d2.log" announce="$tmp/md9d2.announce" mdir="$tmp/md9d2.markers"
  local client_log="$tmp/md9d2.client" rec loop_owner body_tid terminal_calls
  local serve serve_kind serve_text rebind_control rebind bh bf ah af
  mkdir -p "$mdir"
  start_caller_and_wait_addr "$tmp/md9" "$log" "$announce" MD9d2 "$announce" "$mdir"
  run_client_simple "$addr_port" "$mdir" "" "" "$client_log"
  finish_caller "$log" || then_failed "the MD9d2 caller exited nonzero" "log: $(tr '\n' ' ' <"$log" | cut -c1-500)"
  rec="$(one_complete_record "$log" md9d2)"
  record_is "$rec" loopOwnerTid bodyTid terminalCalls serve serveKind serveText \
    rebindControl rebind beforeHits beforeFallbacks afterHits afterFallbacks ||
    setup_error "the MD9d2 caller record is not the declared field list" "record: [$rec]"
  loop_owner="$(field loopOwnerTid "$rec")" || setup_error "MD9d2 loopOwnerTid absent" "$rec"
  body_tid="$(field bodyTid "$rec")" || setup_error "MD9d2 bodyTid absent" "$rec"
  terminal_calls="$(field terminalCalls "$rec")" || setup_error "MD9d2 terminalCalls absent" "$rec"
  serve="$(field serve "$rec")" || setup_error "MD9d2 serve absent" "$rec"
  serve_kind="$(field serveKind "$rec")" || setup_error "MD9d2 serveKind absent" "$rec"
  serve_text="$(field serveText "$rec")" || setup_error "MD9d2 serveText absent" "$rec"
  rebind_control="$(field rebindControl "$rec")" || setup_error "MD9d2 rebindControl absent" "$rec"
  rebind="$(field rebind "$rec")" || setup_error "MD9d2 rebind absent" "$rec"
  bh="$(field beforeHits "$rec")"; bf="$(field beforeFallbacks "$rec")"
  ah="$(field afterHits "$rec")"; af="$(field afterFallbacks "$rec")"
  [ "$rebind_control" = "ok" ] ||
    setup_error "MD9d2 affirmative bind-close-rebind control failed: [$rebind_control]" \
      "record: [$rec]"
  [ "$serve" = "error" ] ||
    then_failed "MD9d2 serveShared returned [$serve], expected the body error" "record: [$rec]"
  [ "$serve_kind" = "userError" ] && [ "$serve_text" = "md9d-body-error" ] ||
    then_failed "MD9d2 serveShared returned $serve_kind [$serve_text], expected userError [md9d-body-error]" \
      "record: [$rec]"
  [ "$terminal_calls" = "0" ] ||
    then_failed "MD9d2 body terminal counter is $terminal_calls, expected 0 after a first-step throw" \
      "record: [$rec]"
  [ "$body_tid" = "$loop_owner" ] ||
    then_failed "MD9d2 body tid $body_tid is not loop owner tid $loop_owner" "record: [$rec]"
  [ $((ah - bh)) -eq 0 ] && [ $((af - bf)) -eq 0 ] ||
    then_failed "MD9d2 directOpCounts delta hits=$((ah - bh)) fallbacks=$((af - bf)), expected 0/0" \
      "record: [$rec]"
  [ "$rebind" = "ok" ] ||
    then_failed "MD9d2 rebinding the announced address after one no-op runOn failed: [$rebind]" \
      "the listener was not closed once"
  check_client_exact "$client_log" "" MD9d2
  printf 'MD9d2 Then holds — normal body error returned userError, peer EOF, rebind=ok hits=0 fallbacks=0\n'
}

run_md9() {
  local src="$tmp/Md9.lean" exe="$tmp/md9"
  md9_source "$src"
  prepare_caller "$src" "$exe"
  run_md9a
  run_md9b
  run_md9c
  run_md9d1
  run_md9d2
  printf 'MD9 Then holds\n'
}

# ---------------------------------------------------------------------------------------------------
# MEASURE — non-asserting callgrind and paired measurement mode
# ---------------------------------------------------------------------------------------------------
measure_usage() {
  cat <<'EOF'
usage: tests/machine-direct-connection-contract.sh MEASURE
         --workload echo|h1|ordinary-echo|ordinary-h1|pinned-await|vm|paired|paired-ordinary
         --side base|head --tree <repo-root> --out <scratch-dir-outside-repo>
         [--commit <sha>] [--conns <n>] [--rounds <n>] [--payload <bytes>]
         [--iterations <n>] [--cycles <n>] [--base-tree <repo-root>]

Single-side workloads (echo, h1, ordinary-echo, ordinary-h1, pinned-await, vm) build a temporary
caller against --tree and print one or more `mdmeasure|...` records with callgrind Ir/lock/key-count
evidence and host/load/commit metadata. `echo`/`h1` serve base through `Runtime.serveShared` and
head through `Runtime.serveSingleOwner`; `ordinary-echo`/`ordinary-h1` serve both sides through
`Runtime.serveShared` with the same ordinary caller, so a base tree and the head tree run identical
ordinary callers; `pinned-await` runs a compiled pinned-body echo handler over `PinnedConn` through
`Runtime.serveGroupCarriers` on a one-worker executor with one carrier.
`--side base` is for an isolated base archive tree; `--side head` is for the implementation tree.
`paired` alternates fresh base/head echo servers for --cycles and records per-cycle order, rates and
load; `paired-ordinary` is the same loop with the ordinary `Runtime.serveShared` echo caller on both
sides. They take the base tree from --base-tree (or --tree when --tree is a base tree) and the head
tree from the invoking checkout or --tree. For paired or paired-ordinary, `--commit <sha>` supplies
the base tree commit when the base tree is an isolated archive with no `.git`; the head commit is
still read from the head tree. No field is compared against a timing threshold or ratio bound.
EOF
}

measure_safe() {
  local s="$1"
  s="${s//|//}"
  s="${s//$'\n'/ }"
  s="${s//$'\r'/ }"
  printf '%s' "$s"
}

measure_extract() {
  local annotate="$1" syms="$2" ir locks keycounts sym count
  ir="$(awk '/PROGRAM TOTALS/ { gsub(/,/, "", $1); print $1; exit }' "$annotate" 2>/dev/null)"
  [ -n "$ir" ] || setup_error "callgrind annotate output has no PROGRAM TOTALS line: $annotate"
  locks="$(awk '
    function num(s,  t) { t = s; gsub(/,/, "", t); return t + 0 }
    /^[ ]*[0-9][0-9,]*[ ]+\(/ {
      if (index($0, "pthread_mutex_lock") > 0 || index($0, "pthread_mutex_unlock") > 0) {
        sum += num($1)
      }
    }
    END { printf "%d", sum + 0 }
  ' "$annotate" 2>/dev/null)"
  keycounts=""
  for sym in $syms; do
    count="$(awk -v sym="$sym" '
      function num(s,  t) { t = s; gsub(/,/, "", t); return t + 0 }
      /^[ ]*[0-9][0-9,]*[ ]+\(/ {
        if (index($0, sym) > 0) { sum += num($1); found = 1 }
      }
      END { if (found) printf "%d", sum; else printf "n/a" }
    ' "$annotate" 2>/dev/null)"
    keycounts="${keycounts:+$keycounts;}${sym}=$count"
  done
  keycounts="${keycounts};lockSymbol=pthread_mutex_lock+pthread_mutex_unlock"
  printf '%s\t%s\t%s' "$ir" "$locks" "$keycounts"
}

measure_host_fields() {
  measure_date="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  measure_host="$(measure_safe "$(hostname 2>/dev/null || uname -n)")"
  measure_kernel="$(measure_safe "$(uname -r)")"
  measure_cpu="$(measure_safe "$(awk -F': ' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null || printf n/a)")"
  [ -n "$measure_cpu" ] || measure_cpu="n/a"
  measure_cpus="$(nproc 2>/dev/null || printf n/a)"
  measure_load_before="$(measure_safe "$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null | tr ' ' ',')")"
  [ -n "$measure_load_before" ] || measure_load_before="n/a"
}

measure_load_after() {
  measure_load_after_value="$(measure_safe "$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null | tr ' ' ',')")"
  [ -n "$measure_load_after_value" ] || measure_load_after_value="n/a"
}

# measure_build_lean <tree> <src> <exe> — compile and link one temporary measure caller against <tree>.
measure_build_lean() {
  local tree="$1" src="$2" exe="$3" cfile="$tmp/measure.c" rsp="$tmp/measure.rsp"
  local out_rsp="$tree/.lake/build/bin/controls.rsp"
  [ -f "$tree/lakefile.lean" ] || setup_error "measure tree has no lakefile.lean: $tree"
  (cd "$tree" && bounded_build lake build controls) >"$tmp/measure-build.log" 2>&1 ||
    setup_error "measure: lake build controls failed in $tree" "$(tail -n 20 "$tmp/measure-build.log")"
  [ -f "$out_rsp" ] ||
    setup_error "measure: missing link response $out_rsp"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$out_rsp" >"$rsp" ||
    setup_error "measure: could not filter $out_rsp"
  (cd "$tree" && bounded_build lake env lean --stdin -c "$cfile") <"$src" >"$tmp/measure-lean.log" 2>&1 ||
    setup_error "measure: caller did not compile against $tree" "$(tail -n 30 "$tmp/measure-lean.log")"
  [ -s "$cfile" ] || setup_error "measure: caller produced no C output"
  (cd "$tree" && bounded_build lake env leanc -o "$exe" "$cfile" "@$rsp") >"$tmp/measure-link.log" 2>&1 ||
    setup_error "measure: caller did not link against $tree" "$(tail -n 30 "$tmp/measure-link.log")"
  [ -x "$exe" ] || setup_error "measure: executable missing: $exe"
}

measure_write_header() {
  local file="$1"
  cat >"$file" <<'LEAN'
module

import LeanIn
import LeanIn.Runtime.Net
import LeanIn.Runtime.Clock
import LeanIn.Runtime.VM
import LeanIn.Net.Pipe
import LeanIn.Sched.Executor

open LeanIn

namespace MeasureContract

private def offset (ms : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ms

private def addrText (addr : Std.Net.SocketAddress) : String :=
  match addr with
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

private def errorText : IO.Error → String
  | .userError m => m
  | other => toString other

private def parseNat (s : String) (d : Nat) : Nat := (s.toNat?).getD d

private partial def waitStop (path : String) : IO Unit := do
  if ← BaseIO.toIO (System.FilePath.pathExists (⟨path⟩ : System.FilePath)) then
    pure ()
  else do
    IO.sleep 10
    waitStop path

end MeasureContract
LEAN
}

measure_echo_source() {
  local file="$1" side="$2" workload="${3:-echo}" ordinary="${4:-0}"
  measure_write_header "$file"
  cat >>"$file" <<'LEAN'

namespace MeasureContract

async def echoHandler (c : Runtime.Conn) (rounds : Nat) (payload : Nat) : Unit := do
  for _i in Array.range rounds do
    let r : Option (Except IO.Error (Option ByteArray)) :=
      await (LeanIn.Runtime.Io.recvStallRaw c (offset 60000) (UInt64.ofNat payload))
    match r with
    | some (.ok (some data)) =>
        await (LeanIn.Runtime.Io.sendAllRaw c #[data])
    | some (.ok none) => throw (IO.userError "measure echo: eof")
    | some (.error e) => throw e
    | none => throw (IO.userError "measure echo: read stalled")
  let closed : Bool := await (LeanIn.Runtime.Io.closeRaw c)
  if closed then return () else throw (IO.userError "measure echo: close refused")

private def runServer (side announcePath : String) (conns rounds payload : Nat) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
  let serve ← Runtime.withCarrierLoop fun lp => do
    try
LEAN
  if [ "$ordinary" = 1 ] || [ "$side" = base ]; then
    cat >>"$file" <<'LEAN'
      match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some conns) announce
          (fun c => Runtime.Shared.ofEAsync (echoHandler c rounds payload)) with
      | .ok () => pure "ok"
      | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
LEAN
  else
    cat >>"$file" <<'LEAN'
      match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some conns) announce
          (fun c completion => echoHandler.run c rounds payload completion) with
      | .ok () => pure "ok"
      | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
LEAN
  fi
  cat >>"$file" <<'LEAN'
  IO.println s!"measure|workload=$workload|side={side}|serve={serve}|done=1"
  (← IO.getStdout).flush
  waitStop (announcePath ++ ".stop")
  Runtime.Io.stop
  return 0

end MeasureContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | announce :: conns :: rounds :: payload :: side :: _ =>
      MeasureContract.runServer side announce (MeasureContract.parseNat conns 1)
        (MeasureContract.parseNat rounds 1000) (MeasureContract.parseNat payload 1024)
  | _ => IO.eprintln "usage: measure-echo <announce> <conns> <rounds> <payload> <side>"; return 2
LEAN
}

measure_h1_source() {
  local file="$1" side="$2" workload="${3:-h1}" ordinary="${4:-0}"
  measure_write_header "$file"
  cat >>"$file" <<'LEAN'

namespace MeasureContract

async def h1Handler (ops : LeanIn.Async.Op.Interface) (rounds : Nat) (reply : ByteArray) : Unit := do
  for _i in Array.range rounds do
    let r : LeanIn.Async.Op.ReadResult := await (LeanIn.Async.Op.read ops (offset 60000) 1)
    match r with
    | some (.ok (some data)) =>
        if data.size == 0 then
          throw (IO.userError "measure h1: empty read")
        else pure ()
        let s : Except IO.Error Unit := await (LeanIn.Async.Op.sendAll ops #[reply])
        match s with
        | .ok () => pure ()
        | .error e => throw e
    | some (.ok none) => throw (IO.userError "measure h1: eof")
    | some (.error e) => throw e
    | none => throw (IO.userError "measure h1: read stalled")
  let closed : Bool := await (LeanIn.Async.Op.close ops)
  if closed then return () else throw (IO.userError "measure h1: close refused")

private def runServer (side announcePath : String) (conns rounds payload : Nat) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let reply : ByteArray := ByteArray.mk (Array.replicate payload (0x41 : UInt8))
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
  let serve ← Runtime.withCarrierLoop fun lp => do
    let hc ← Runtime.HarnessClock.new
    let hcClock := Runtime.HarnessClock.clock hc
    let noFire ← LeanIn.Task.Cancel.new
    let _ ← hcClock.scheduleCancel (offset 60000) noFire (pure ()) (pure ())
    let clock : Runtime.Clock := { hcClock with swept := true }
    try
LEAN
  if [ "$ordinary" = 1 ] || [ "$side" = base ]; then
    cat >>"$file" <<'LEAN'
      match ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some conns) announce
          (fun c => Runtime.Shared.ofEAsync
            (h1Handler (LeanIn.Async.Op.leanIn c clock) rounds reply)) with
      | .ok () => pure "ok"
      | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
LEAN
  else
    cat >>"$file" <<'LEAN'
      match ← Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some conns) announce
          (fun c completion =>
            h1Handler.run (LeanIn.Async.Op.leanIn c clock) rounds reply completion) with
      | .ok () => pure "ok"
      | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
LEAN
  fi
  cat >>"$file" <<'LEAN'
  IO.println s!"measure|workload=$workload|side={side}|serve={serve}|done=1"
  (← IO.getStdout).flush
  waitStop (announcePath ++ ".stop")
  Runtime.Io.stop
  return 0

end MeasureContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | announce :: conns :: rounds :: payload :: side :: _ =>
      MeasureContract.runServer side announce (MeasureContract.parseNat conns 1)
        (MeasureContract.parseNat rounds 1000) (MeasureContract.parseNat payload 1024)
  | _ => IO.eprintln "usage: measure-h1 <announce> <conns> <rounds> <payload> <side>"; return 2
LEAN
}

measure_pinned_await_source() {
  local file="$1" side="$2"
  measure_write_header "$file"
  cat >>"$file" <<'LEAN'

namespace MeasureContract

async def pinnedEcho (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (rounds : Nat) (payload : Nat) : Unit := do
  for _i in Array.range rounds do
    let r : Except LeanIn.Net.Error (Option ByteArray) :=
      await (LeanIn.Async.awaitOp push
        (Runtime.PinnedConn.recvAsync c (UInt64.ofNat payload)))
    match r with
    | .ok (some data) =>
        let s : Except LeanIn.Net.Error Unit :=
          await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.sendAsync c data))
        match s with
        | .ok () => pure ()
        | .error _ => throw (IO.userError "measure pinned-await: send failed")
    | .ok none => throw (IO.userError "measure pinned-await: eof")
    | .error _ => throw (IO.userError "measure pinned-await: recv failed")
  return ()

private def runServer (side announcePath : String) (conns rounds payload : Nat) : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announcePath⟩ (addrText addr ++ "\n")
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run
      (fun pc' => pinnedEcho pc' (Runtime.sharedPush e) rounds payload)
    pure ()
  let serve : String ← try
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0)
        (some conns) true announce body
      match outcome with
      | .ok () => pure "ok"
      | .error err => pure ("error:" ++ errorKind err ++ ":" ++ errorText err)
    catch err => pure ("throw:" ++ errorKind err ++ ":" ++ errorText err)
  IO.println s!"measure|workload=pinned-await|side={side}|serve={serve}|done=1"
  (← IO.getStdout).flush
  waitStop (announcePath ++ ".stop")
  Runtime.Io.stop
  return 0

end MeasureContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | announce :: conns :: rounds :: payload :: side :: _ =>
      MeasureContract.runServer side announce (MeasureContract.parseNat conns 1)
        (MeasureContract.parseNat rounds 100) (MeasureContract.parseNat payload 64)
  | _ => IO.eprintln "usage: measure-pinned-await <announce> <conns> <rounds> <payload> <side>"; return 2
LEAN
}

measure_vm_source() {
  local file="$1"
  measure_write_header "$file"
  cat >>"$file" <<'LEAN'

namespace MeasureContract

private partial def runKLoop (iterations : Nat) (left right : Runtime.Conn) (idx : Nat) :
    Runtime.VM Unit := do
  if idx < iterations then
    Runtime.VM.send left "x".toUTF8
    let got ← Runtime.VM.recv right
    match got with
    | some bytes =>
        if bytes.size == 1 then runKLoop iterations left right (idx + 1)
        else throw (IO.userError "measure vm: short echo")
    | none => throw (IO.userError "measure vm: eof")
  else pure ()

private def leafMachine : Runtime.VM Nat := do
  let v : Nat ← Runtime.VM.ioE (fun kok _ => kok 1)
  return v

private async def runKProgram (u : Unit) (left : Runtime.Conn) (right : Runtime.Conn)
    (iterations : Nat) : Unit := do
  let _r : Unit := await (LeanIn.Runtime.VM.runAsync (runKLoop iterations left right 0))
  return ()

private async def scopedProgram (u : Unit) (left : Runtime.Conn) (right : Runtime.Conn)
    (iterations : Nat) : Unit := do
  let m : Runtime.VM Unit := Runtime.VM.withScope (fun _ => pure ()) (runKLoop iterations left right 0)
  let _r : Unit := await (LeanIn.Runtime.VM.runAsync m)
  return ()

private async def runAsyncProgram (u : Unit) (iterations : Nat) : Unit := do
  for _i in Array.range iterations do
    let v : Nat := await (LeanIn.Runtime.VM.runAsync leafMachine)
  return ()

private async def pureAttemptProgram (u : Unit) (iterations : Nat) : Unit := do
  for _i in Array.range iterations do
    let v : Except IO.Error Nat :=
      await (LeanIn.Runtime.VM.runAsync
        (LeanIn.Runtime.VM.attempt ((pure (1 : Nat)) : Runtime.VM Nat)))
  return ()

private def adoptPair (lp : Runtime.Io.CarrierLoop) (e : Runtime.Executor 256) :
    IO (Runtime.Conn × Runtime.Conn) := do
  let (leftEnd, rightEnd) ← LeanIn.Net.Pipe.pair
  let r1 ← Runtime.runOn lp e (LeanIn.Net.Pipe.End.adopt leftEnd lp)
  let left ← match r1 with
    | .ok c => pure c
    | .error err => throw err
  let r2 ← Runtime.runOn lp e (LeanIn.Net.Pipe.End.adopt rightEnd lp)
  let right ← match r2 with
    | .ok c => pure c
    | .error err => throw err
  pure (left, right)

end MeasureContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | arm :: itersStr :: _ =>
      let iterations := MeasureContract.parseNat itersStr 1000
      let e ← Sched.Executor.new LeanIn.Task.Item 256 1
      let result : Except String Unit ← Runtime.withCarrierLoop fun lp => do
        try
          if arm == "runK" || arm == "scoped" then
            let (left, right) ← MeasureContract.adoptPair lp e
            let out ← Runtime.runOn lp e
              (if arm == "runK" then MeasureContract.runKProgram () left right iterations
               else MeasureContract.scopedProgram () left right iterations)
            match out with
            | .ok () => pure (.ok ())
            | .error err => pure (.error (toString err))
          else if arm == "runAsync" then
            let out ← Runtime.runOn lp e (MeasureContract.runAsyncProgram () iterations)
            match out with
            | .ok () => pure (.ok ())
            | .error err => pure (.error (toString err))
          else if arm == "pure-attempt" then
            let out ← Runtime.runOn lp e (MeasureContract.pureAttemptProgram () iterations)
            match out with
            | .ok () => pure (.ok ())
            | .error err => pure (.error (toString err))
          else pure (.error s!"unknown arm {arm}")
        catch err => pure (.error (toString err))
      match result with
      | .ok () =>
          IO.println s!"measure|workload=vm|arm={arm}|iterations={iterations}|done=1"
          (← IO.getStdout).flush
          Runtime.Io.stop
          return 0
      | .error msg =>
          IO.eprintln s!"measure vm: {msg}"
          (← IO.getStdout).flush
          return 2
  | _ => IO.eprintln "usage: measure-vm <runK|runAsync|pure-attempt|scoped> <iterations>"; return 2
LEAN
}

measure_finish_record() {
  local workload="$1" side="$2" commit="$3" short="$4" command="$5" dims="$6" outdir="$7"
  local ir="$8" locks="$9" keycounts="${10}" decision="${11}" limits="${12}"
  measure_load_after
  printf 'mdmeasure|workload=%s|side=%s|commit=%s|shortCommit=%s|date=%s|host=%s|kernel=%s|cpu=%s|cpus=%s|loadBefore=%s|loadAfter=%s|command=%s|%s|out=%s|ir=%s|locks=%s|keyCounts=%s|decision=%s|limits=%s\n' \
    "$(measure_safe "$workload")" "$(measure_safe "$side")" "$(measure_safe "$commit")" \
    "$(measure_safe "$short")" "$measure_date" "$measure_host" "$measure_kernel" "$measure_cpu" \
    "$measure_cpus" "$measure_load_before" "$measure_load_after_value" "$(measure_safe "$command")" \
    "$dims" "$(measure_safe "$outdir")" "$(measure_safe "$ir")" "$(measure_safe "$locks")" \
    "$(measure_safe "$keycounts")" "$(measure_safe "$decision")" "$(measure_safe "$limits")"
}

measure_run_single() {
  local workload="$1" side="$2" tree="$3" outdir="$4" commit="$5" short="$6"
  local conns="$7" rounds="$8" payload="$9" iterations="${10}"
  local src="$tmp/measure-$workload-$side.lean" exe="$tmp/measure-$workload-$side"
  local limits dims command announce port cg annot ir locks
  local client_status=0
  local parse keycounts_line
  if [ "$workload" = echo ]; then
    measure_echo_source "$src" "$side"
  elif [ "$workload" = h1 ]; then
    measure_h1_source "$src" "$side"
  elif [ "$workload" = ordinary-echo ]; then
    measure_echo_source "$src" "$side" "$workload" 1
  elif [ "$workload" = ordinary-h1 ]; then
    measure_h1_source "$src" "$side" "$workload" 1
  elif [ "$workload" = pinned-await ]; then
    measure_pinned_await_source "$src" "$side"
  elif [ "$workload" = vm ]; then
    measure_vm_source "$src"
  else
    setup_error "unknown MEASURE workload: $workload"
  fi
  measure_build_lean "$tree" "$src" "$exe"
  measure_host_fields
  if [ "$workload" = vm ]; then
    local arm rec
    for arm in runK runAsync pure-attempt scoped; do
      cg="$outdir/vm-$side-$arm.cg"
      annot="$outdir/vm-$side-$arm.annotate.txt"
      command="valgrind --tool=callgrind --callgrind-out-file=$cg $exe $arm $iterations"
      bounded_build valgrind --tool=callgrind --callgrind-out-file="$cg" "$exe" "$arm" "$iterations" \
        >"$outdir/vm-$side-$arm.log" 2>&1 ||
        setup_error "measure vm arm $arm failed under callgrind" "$(tail -n 20 "$outdir/vm-$side-$arm.log")"
      [ -f "$cg" ] || setup_error "measure vm arm $arm produced no callgrind file: $cg"
      bounded_build callgrind_annotate --inclusive=no "$cg" >"$annot" 2>"$outdir/vm-$side-$arm.annotate.err" ||
        setup_error "callgrind_annotate failed for vm arm $arm"
      parse="$(measure_extract "$annot" \
        'Task.Item Task.Join Task.Cancel Std.Mutex RawCell VmCell vm_cell np_ctx_raw_register_t np_ctx_raw_take_t np_ctx_direct_')"
      IFS=$'\t' read -r ir locks keycounts_line <<<"$parse"
      keycounts_line="arm=$arm;$keycounts_line"
      dims="iterations=$iterations"
      limits="loopback/pipe local only; callgrind self Ir/locks diagnostic only; scoped arm is a retained guarded-path control; no timing threshold; raw annotate file is the source of truth"
      measure_finish_record vm "$side" "$commit" "$short" "$command" "$dims" "$annot" "$ir" "$locks" \
        "$keycounts_line" "recorded" "$limits"
      measure_host_fields
    done
    return 0
  fi
  announce="$outdir/$workload-$side.port"
  cg="$outdir/$workload-$side.cg"
  annot="$outdir/$workload-$side.annotate.txt"
  rm -f "$announce" "$announce.stop" "$cg" "$cg.$side" "$annot"
  valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file="$cg" \
    "$exe" "$announce" "$conns" "$rounds" "$payload" "$side" \
    >"$outdir/$workload-$side.server.log" 2>&1 &
  vpid=$!
  aux_pid=$vpid
  local deadline=$((SECONDS + announce_bound))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -s "$announce" ] && [ -z "$(tail -c 1 "$announce" 2>/dev/null)" ]; then
      break
    fi
    kill -0 "$vpid" 2>/dev/null || break
    sleep 0.05
  done
  if ! parse_addr "$announce"; then
    kill -TERM "$vpid" 2>/dev/null || true
    wait "$vpid" 2>/dev/null || true
    setup_error "measure $workload server did not announce a loopback port" \
      "log: $(tail -n 20 "$outdir/$workload-$side.server.log" 2>/dev/null)"
  fi
  port="$addr_port"
  callgrind_control -i on "$vpid" >/dev/null 2>&1 ||
    setup_error "callgrind_control -i on failed for $workload $side"
  local client_mode="$workload"
  case "$workload" in
    ordinary-echo | pinned-await) client_mode=echo ;;
    ordinary-h1) client_mode=h1 ;;
  esac
  timeout "$watchdog" python3 "$tmp/client.py" "$client_mode" "$port" "$conns" "$rounds" "$payload" \
    "$watchdog" >"$outdir/$workload-$side.client.log" 2>&1 || client_status=$?
  if [ "$client_status" -ne 0 ]; then
    kill -TERM "$vpid" 2>/dev/null || true
    wait "$vpid" 2>/dev/null || true
    setup_error "measure $workload client failed ($client_status): $workload/$side" \
      "$(tail -n 10 "$outdir/$workload-$side.client.log" 2>/dev/null)"
  fi
  callgrind_control -i off "$vpid" >/dev/null 2>&1 ||
    setup_error "callgrind_control -i off failed for $workload $side"
  sleep 0.1
  callgrind_control --dump="$side" "$vpid" >/dev/null 2>&1 ||
    setup_error "callgrind_control --dump failed for $workload $side"
  local dump_deadline=$((SECONDS + 20)) dump_file=""
  while [ "$SECONDS" -lt "$dump_deadline" ]; do
    local f
    for f in "$cg".[0-9]*; do
      if [ -f "$f" ] && [ -s "$f" ]; then
        dump_file="$f"
        break
      fi
    done
    if [ -n "$dump_file" ]; then
      break
    fi
    if [ -s "$cg.$side" ]; then
      dump_file="$cg.$side"
      break
    fi
    sleep 0.05
  done
  touch "$announce.stop"
  sleep 0.1
  kill -TERM "$vpid" 2>/dev/null || true
  wait "$vpid" 2>/dev/null || true
  vpid=""
  aux_pid=""
  if [ -n "$dump_file" ] && [ "$dump_file" != "$cg.$side" ]; then
    mv -f "$dump_file" "$cg.$side"
  fi
  [ -s "$cg.$side" ] || setup_error "callgrind dump file was not produced: $cg.$side"
  bounded_build callgrind_annotate --inclusive=no "$cg.$side" >"$annot" 2>"$outdir/$workload-$side.annotate.err" ||
    setup_error "callgrind_annotate failed for $workload $side"
  local syms='Task.Item Task.Join Task.Cancel Std.Mutex RawCell VmCell np_ctx_raw_register_t np_ctx_raw_take_t np_ctx_direct_'
  if [ "$workload" = pinned-await ]; then
    syms='pinnedAwaitOp commitCallerItem OwnerStop_register OwnerStop_commit OwnerStop_identifies recvAsync sendAsyncCore'
  fi
  parse="$(measure_extract "$annot" "$syms")"
  IFS=$'\t' read -r ir locks keycounts_line <<<"$parse"
  command="valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file=$cg $exe $announce $conns $rounds $payload $side; python3 client.py $client_mode $port $conns $rounds $payload"
  dims="conns=$conns|rounds=$rounds|payload=$payload"
  if [ "$workload" = h1 ] || [ "$workload" = ordinary-h1 ]; then
    limits="local H1-shaped fixture, not the sc-http-lean codec (H1 codec cost remains #141/#142/#143); both base and head use the same deterministic HarnessClock swept=true setup with a long loop-armed timer before serving; loopback only; callgrind self Ir/locks diagnostic only; no timing threshold; raw annotate file is the source of truth"
  elif [ "$workload" = ordinary-echo ]; then
    limits="ordinary serveShared caller on both base and head; local loopback only; callgrind self Ir/locks diagnostic only; no timing threshold; raw annotate file is the source of truth"
  elif [ "$workload" = pinned-await ]; then
    limits="compiled pinned-body echo over PinnedConn through serveGroupCarriers on a one-worker executor and one carrier; local loopback only; callgrind self Ir/locks diagnostic only; no timing threshold; raw annotate file is the source of truth"
  else
    limits="local loopback only; callgrind self Ir/locks diagnostic only; no timing threshold; raw annotate file is the source of truth"
  fi
  measure_finish_record "$workload" "$side" "$commit" "$short" "$command" "$dims" "$annot" \
    "$ir" "$locks" "$keycounts_line" "recorded" "$limits"
}

measure_start_plain_server() {
  local exe="$1" outdir="$2" side="$3" workload="$4" conns="$5" rounds="$6" payload="$7"
  local portfile="$outdir/paired-$side-$workload.port" log="$outdir/paired-$side-$workload.server.log"
  rm -f "$portfile" "$log"
  timeout -k 5 "$watchdog" "$exe" "$portfile" "$conns" "$rounds" "$payload" "$side" >"$log" 2>&1 &
  measure_server_pid=$!
  local deadline=$((SECONDS + announce_bound))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -s "$portfile" ] && [ -z "$(tail -c 1 "$portfile" 2>/dev/null)" ]; then
      break
    fi
    kill -0 "$measure_server_pid" 2>/dev/null || break
    sleep 0.05
  done
  if ! parse_addr "$portfile"; then
    kill -TERM "$measure_server_pid" 2>/dev/null || true
    wait "$measure_server_pid" 2>/dev/null || true
    setup_error "paired $side server did not announce a port" "log: $(tail -n 20 "$log" 2>/dev/null)"
  fi
  measure_server_port="$addr_port"
}

measure_stop_plain_server() {
  if [ -n "${measure_server_pid:-}" ]; then
    kill -TERM "$measure_server_pid" 2>/dev/null || true
    wait "$measure_server_pid" 2>/dev/null || true
    measure_server_pid=""
  fi
}

measure_paired() {
  local tree="$1" base_tree="$2" outdir="$3" conns="$4" rounds="$5" payload="$6" cycles="$7"
  local base_commit_arg="${8:-}" workload="${9:-paired}" ordinary="${10:-0}"
  local base_src="$tmp/measure-echo-base.lean" head_src="$tmp/measure-echo-head.lean"
  local base_exe="$tmp/measure-echo-base" head_exe="$tmp/measure-echo-head"
  local base_commit head_commit side order exe port start_ns end_ns elapsed ratio
  local load_before load_after dims keycounts
  if [ "$ordinary" = 1 ]; then
    measure_echo_source "$base_src" base ordinary-echo 1
    measure_echo_source "$head_src" head ordinary-echo 1
  else
    measure_echo_source "$base_src" base
    measure_echo_source "$head_src" head
  fi
  measure_build_lean "$base_tree" "$base_src" "$base_exe"
  measure_build_lean "$tree" "$head_src" "$head_exe"
  if ! base_commit="$(git -C "$base_tree" rev-parse HEAD 2>/dev/null)"; then
    if [ -n "$base_commit_arg" ]; then
      base_commit="$base_commit_arg"
    else
      base_commit="unknown"
    fi
  fi
  head_commit="$(git -C "$tree" rev-parse HEAD 2>/dev/null || printf unknown)"
  measure_host_fields
  local paired_limits="local loopback only; paired same-host readings supported by callgrind counts only; no timing threshold or ratio bound"
  if [ "$ordinary" = 1 ]; then
    paired_limits="local loopback only; paired ordinary serveShared echo callers on both base and head; paired same-host readings supported by callgrind counts only; no timing threshold or ratio bound"
  fi
  declare -A rps_by_side=() side_load_before=() side_load_after=() side_port=()
  local cycle_index
  for cycle_index in $(seq 1 "$cycles"); do
    unset 'rps_by_side[*]' 'side_load_before[*]' 'side_load_after[*]' 'side_port[*]'
    if [ $((cycle_index % 2)) -eq 1 ]; then order="base,head"; else order="head,base"; fi
    local -a sides=()
    if [ "$order" = "base,head" ]; then sides=(base head); else sides=(head base); fi
    for side in "${sides[@]}"; do
      if [ "$side" = base ]; then exe="$base_exe"; else exe="$head_exe"; fi
      load_before="$(cut -d' ' -f1-3 /proc/loadavg | tr ' ' ',')"
      measure_start_plain_server "$exe" "$outdir" "$side" echo "$conns" "$rounds" "$payload"
      port="$measure_server_port"
      start_ns="$(date +%s%N)"
      timeout "$watchdog" python3 "$tmp/client.py" echo "$port" "$conns" "$rounds" "$payload" \
        "$watchdog" >"$outdir/paired-$side-$cycle_index.client.log" 2>&1 ||
        setup_error "paired client failed on cycle $cycle_index side $side" \
          "$(tail -n 10 "$outdir/paired-$side-$cycle_index.client.log" 2>/dev/null)"
      end_ns="$(date +%s%N)"
      measure_stop_plain_server
      load_after="$(cut -d' ' -f1-3 /proc/loadavg | tr ' ' ',')"
      elapsed="$(awk -v a="$start_ns" -v b="$end_ns" 'BEGIN { d = (b - a) / 1000000000.0; if (d <= 0) d = 0.000000001; printf "%.6f", d }')"
      rps="$(awk -v r="$rounds" -v c="$conns" -v t="$elapsed" 'BEGIN { printf "%.2f", (r * c) / t }')"
      rps_by_side[$side]="$rps"
      side_load_before[$side]="$load_before"
      side_load_after[$side]="$load_after"
      side_port[$side]="$port"
    done
    local base_rps="${rps_by_side[base]:-n/a}" head_rps="${rps_by_side[head]:-n/a}" ratio="n/a"
    if [ -n "${rps_by_side[base]:-}" ] && [ -n "${rps_by_side[head]:-}" ]; then
      ratio="$(awk -v b="${rps_by_side[base]}" -v h="${rps_by_side[head]}" 'BEGIN { if (b > 0) printf "%.4f", h / b; else printf "n/a" }')"
    fi
    for side in "${sides[@]}"; do
      keycounts="cycle=$cycle_index;order=$order;side=$side;baseRps=$base_rps;headRps=$head_rps"
      if [ "$ratio" != "n/a" ]; then
        keycounts="$keycounts;ratio=$ratio"
      fi
      keycounts="$keycounts;loadBefore=${side_load_before[$side]};loadAfter=${side_load_after[$side]}"
      dims="conns=$conns|rounds=$rounds|payload=$payload|cycles=$cycles"
      local record_commit="$head_commit"
      if [ "$side" = base ]; then record_commit="$base_commit"; fi
      measure_finish_record "$workload" "$side" "$record_commit" "${record_commit:0:7}" \
        "python3 client.py echo ${side_port[$side]} $conns $rounds $payload (base=$base_commit head=$head_commit order=$order cycle=$cycle_index)" \
        "$dims" "$outdir" "n/a" "n/a" "$keycounts" "inconclusive; no throughput claim" \
        "$paired_limits"
      measure_host_fields
    done
  done
}

source_usage() {
  cat <<'EOF'
usage: tests/machine-direct-connection-contract.sh SOURCE
         --workload ordinary-echo|ordinary-h1 --side base|head --out <path-outside-repo>

Non-asserting source emitter: writes the embedded ordinary `MEASURE` caller source that the
`ordinary-echo` or `ordinary-h1` workload compiles for `--side`, to `--out` outside the repository,
without building, compiling or running it, then exits 0. Missing selector arguments, an unknown
option or an output path inside the repository exits 2.
EOF
}

source_main() {
  shift
  local workload="" side="" out=""
  if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    source_usage
    exit 0
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --workload)
        [ $# -ge 2 ] || setup_error "SOURCE requires a value for --workload"
        workload="$2"
        shift 2
        ;;
      --side)
        [ $# -ge 2 ] || setup_error "SOURCE requires a value for --side"
        side="$2"
        shift 2
        ;;
      --out)
        [ $# -ge 2 ] || setup_error "SOURCE requires a value for --out"
        out="$2"
        shift 2
        ;;
      *)
        setup_error "unknown SOURCE option: $1" "$(source_usage)"
        ;;
    esac
  done
  case "$workload" in
    ordinary-echo | ordinary-h1) ;;
    *) setup_error "SOURCE requires --workload ordinary-echo|ordinary-h1" ;;
  esac
  case "$side" in
    base | head) ;;
    *) setup_error "SOURCE requires --side base|head" ;;
  esac
  [ -n "$out" ] || setup_error "SOURCE requires --out <path outside the repository>"
  local out_dir out_base out_abs repo_real
  out_dir="$(dirname -- "$out")"
  out_base="$(basename -- "$out")"
  [ -n "$out_base" ] && [ "$out_base" != "." ] && [ "$out_base" != ".." ] ||
    setup_error "SOURCE --out must name a file: $out"
  out_abs="$(realpath -m -- "$out" 2>/dev/null || true)"
  if [ -z "$out_abs" ]; then
    [ -d "$out_dir" ] || setup_error "SOURCE cannot resolve --out parent directory: $out_dir"
    out_abs="$(cd "$out_dir" && pwd)/$out_base"
  fi
  case "$out_abs" in
    "$repo_root" | "$repo_root"/*)
      setup_error "SOURCE --out must be outside the repository: $out_abs"
      ;;
  esac
  repo_real="$(realpath -m -- "$repo_root" 2>/dev/null || printf '%s' "$repo_root")"
  case "$out_abs" in
    "$repo_real" | "$repo_real"/*)
      setup_error "SOURCE --out must be outside the repository: $out_abs"
      ;;
  esac
  mkdir -p -- "$(dirname -- "$out_abs")" ||
    setup_error "SOURCE cannot create the --out directory: $(dirname -- "$out_abs")"
  case "$workload" in
    ordinary-echo) measure_echo_source "$out_abs" "$side" "$workload" 1 ;;
    ordinary-h1) measure_h1_source "$out_abs" "$side" "$workload" 1 ;;
  esac
  [ -s "$out_abs" ] || setup_error "SOURCE wrote no source: $out_abs"
  exit 0
}

measure_main() {
  shift
  local workload="" side="" tree="" out="" commit="" conns="1" rounds="1000" payload="1024"
  local iterations="1000" cycles="6" base_tree=""
  if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    measure_usage
    exit 0
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --workload) workload="${2:-}"; shift 2 ;;
      --side) side="${2:-}"; shift 2 ;;
      --tree) tree="${2:-}"; shift 2 ;;
      --out) out="${2:-}"; shift 2 ;;
      --commit) commit="${2:-}"; shift 2 ;;
      --conns) conns="${2:-}"; shift 2 ;;
      --rounds) rounds="${2:-}"; shift 2 ;;
      --payload) payload="${2:-}"; shift 2 ;;
      --iterations) iterations="${2:-}"; shift 2 ;;
      --cycles) cycles="${2:-}"; shift 2 ;;
      --base-tree) base_tree="${2:-}"; shift 2 ;;
      *)
        setup_error "unknown MEASURE option: $1" "$(measure_usage)"
        ;;
    esac
  done
  case "$workload" in
    echo | h1 | ordinary-echo | ordinary-h1 | pinned-await | vm | paired | paired-ordinary) ;;
    *) setup_error "MEASURE requires --workload echo|h1|ordinary-echo|ordinary-h1|pinned-await|vm|paired|paired-ordinary" ;;
  esac
  if [ "$workload" = paired ] || [ "$workload" = paired-ordinary ]; then
    if [ -z "$tree" ] || [ -z "$out" ]; then
      setup_error "MEASURE $workload requires --tree and --out"
    fi
  else
    if [ -z "$side" ] || { [ "$side" != base ] && [ "$side" != head ]; }; then
      setup_error "MEASURE $workload requires --side base|head"
    fi
    if [ -z "$tree" ] || [ -z "$out" ]; then
      setup_error "MEASURE $workload requires --tree and --out"
    fi
  fi
  case "$conns$rounds$payload$iterations$cycles" in
    *[!0-9]*)
      setup_error "MEASURE numeric options must be nonnegative integers"
      ;;
  esac
  [ -d "$tree" ] || setup_error "MEASURE --tree is not a directory: $tree"
  tree="$(cd "$tree" && pwd)"
  [ -d "$out" ] || mkdir -p "$out" || setup_error "MEASURE cannot create --out: $out"
  out="$(cd "$out" && pwd)"
  case "$out" in
    "$repo_root" | "$repo_root"/*)
      setup_error "MEASURE --out must be outside the repository: $out"
      ;;
  esac
  local tool
  for tool in valgrind callgrind_control callgrind_annotate python3 lake; do
    command -v "$tool" >/dev/null 2>&1 ||
      setup_error "MEASURE requires $tool on PATH"
  done
  if [ "$workload" = paired ] || [ "$workload" = paired-ordinary ]; then
    if [ -z "$base_tree" ]; then
      if [ -f "$tree/LeanIn/Runtime/Net.lean" ] && \
        grep -q 'serveSingleOwner' "$tree/LeanIn/Runtime/Net.lean"; then
        base_tree=""
      else
        base_tree="$tree"
        tree="$repo_root"
      fi
    fi
    [ -n "$base_tree" ] ||
      setup_error "MEASURE $workload needs --base-tree <isolated base tree> when --tree is the head tree"
    base_tree="$(cd "$base_tree" && pwd)"
    local ordinary=0
    if [ "$workload" = paired-ordinary ]; then ordinary=1; fi
    measure_paired "$tree" "$base_tree" "$out" "$conns" "$rounds" "$payload" "$cycles" "$commit" \
      "$workload" "$ordinary"
    return 0
  fi
  if [ -z "$commit" ]; then
    commit="$(git -C "$tree" rev-parse HEAD 2>/dev/null)" ||
      setup_error "MEASURE cannot resolve commit in $tree; pass --commit"
  fi
  local short="${commit:0:7}"
  measure_run_single "$workload" "$side" "$tree" "$out" "$commit" "$short" \
    "$conns" "$rounds" "$payload" "$iterations"
}

# ---------------------------------------------------------------------------------------------------
# MD7 - documentation and measurement-record pin (pure file-text; no build or execution)
# ---------------------------------------------------------------------------------------------------
md7_para() { # file anchor out
  local file="$1" anchor="$2" out="$3"
  awk -v a="$anchor" 'index($0, a) { f = 1 } f { print } f && /^$/ { exit }' "$file" >"$out"
  [ -s "$out" ] || then_failed "MD7 Then: anchored paragraph is absent" "file: $file" "anchor: $anchor"
}

md7_para_flat() { # file anchor out
  local file="$1" anchor="$2" out="$3"
  awk -v a="$anchor" 'index($0, a) { f = 1 } f { print } f && /^$/ { exit }' "$file" |
    tr '\n' ' ' | tr -s ' ' >"$out"
  [ -s "$out" ] || then_failed "MD7 Then: anchored paragraph is absent" "file: $file" "anchor: $anchor"
}

md7_section() { # file heading_exact out
  local file="$1" heading="$2" out="$3"
  awk -v h="$heading" '$0 == h { f = 1; next } f && /^#{2,3} / { exit } f { print }' \
    "$file" >"$out"
  [ -s "$out" ] || then_failed "MD7 Then: anchored section body is absent" "file: $file" "heading: $heading"
}

md7_require_text() { # label file text
  local label="$1" file="$2" text="$3"
  grep -Fq -- "$text" "$file" ||
    then_failed "MD7 Then: $label required statement is absent" "file: $file" "statement: $text"
}

md7_table_rows() { # file out
  local file="$1" out="$2"
  awk -F'|' '/^\| / {
    line = ""
    for (i = 2; i < NF; i++) {
      cell = $i
      gsub(/^[ \t]+|[ \t]+$/, "", cell)
      line = line (i > 2 ? "|" : "") cell
    }
    print line
  }' "$file" >"$out"
}

md7_compare_rows() { # label actual expected
  local label="$1" actual="$2" expected="$3" diff_out="$tmp/md7.diff"
  if ! diff -u "$expected" "$actual" >"$diff_out"; then
    then_failed "MD7 Then: $label rows differ from the recorded §17 identity values" \
      "$(head -n 20 "$diff_out")"
  fi
}

md7_compare_rows18() { # label actual expected
  local label="$1" actual="$2" expected="$3" diff_out="$tmp/md7.diff"
  if ! diff -u "$expected" "$actual" >"$diff_out"; then
    then_failed "MD7 Then: $label rows differ from the recorded §18 identity values" \
      "$(head -n 20 "$diff_out")"
  fi
}

md7_table_block() { # file header_exact out
  local file="$1" header="$2" out="$3" block="$tmp/md7.table.block"
  awk -v h="$header" '$0 == h { f = 1 } f && /^$/ { exit } f { print }' "$file" >"$block"
  [ -s "$block" ] || then_failed "MD7 Then: anchored table is absent" "file: $file" "header: $header"
  md7_table_rows "$block" "$out"
}

run_md7() {
  local interface="docs/interface.md" guide="docs/async-guide.md"
  local spec="docs/design/12-machine-spec.md" compiled="docs/design/07-compiled-machines.md"
  local cancel="docs/design/05-cancellation.md" perf="docs/PERFORMANCE.md"
  local md7dir="$tmp/md7"

  mkdir -p "$md7dir"
  local file
  for file in "$interface" "$guide" "$spec" "$compiled" "$cancel" "$perf"; do
    [ -f "$file" ] || then_failed "MD7 Then: required documentation file is absent" "file: $file"
  done

  md7_para_flat "tests/machine-direct-connection-contract.md" '`SOURCE` is a non-asserting helper' \
    "$md7dir/source-mode.txt"
  md7_require_text "contract measurement SOURCE mode" "$md7dir/source-mode.txt" \
    '`SOURCE` is a non-asserting helper: `--workload ordinary-echo|ordinary-h1 --side base|head --out <path-outside-repo>` writes the same embedded ordinary `MEASURE` caller source to the output path without building, compiling or running it and exits `0`; missing selector arguments or an output path inside the repository exits `2`'

  # docs/interface.md: awaitability rows, direct serve/limits passage, and directOpCounts.
  md7_section "$interface" '### Awaitability table' "$md7dir/interface.table"
  awk -F'|' '
    {
      name = $2; cls = $3
      gsub(/^[ \t]+|[ \t]+$/, "", name)
      gsub(/^[ \t]+|[ \t]+$/, "", cls)
      if (name == "`LeanIn.Runtime.serveSingleOwner`" && cls == "io") found = 1
    }
    END { exit !found }' "$md7dir/interface.table" ||
    then_failed "MD7 Then: interface awaitability table lacks the serveSingleOwner io row"
  awk -F'|' '
    {
      name = $2; cls = $3
      gsub(/^[ \t]+|[ \t]+$/, "", name)
      gsub(/^[ \t]+|[ \t]+$/, "", cls)
      if (name == "`LeanIn.Runtime.Io.CarrierLoop.directOpCounts`" && cls == "io") found = 1
    }
    END { exit !found }' "$md7dir/interface.table" ||
    then_failed "MD7 Then: interface awaitability table lacks the directOpCounts io row"

  awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
    "$interface" >"$md7dir/interface.table.region"
  local if_sha if_headings if_rows
  if_sha="$(sha256sum "$md7dir/interface.table.region" | awk '{print $1}')"
  if_headings="$(grep -c '^#### ' "$md7dir/interface.table.region" || true)"
  if_rows="$(grep -c '^| ' "$md7dir/interface.table.region" || true)"
  [ "$if_sha" = '40f40131229c70dc7c5bd668bb2f26bfe1e71b6a699c36fd375003475de68937' ] ||
    then_failed "MD7 Then: interface awaitability table class/row region changed" \
      "sha256=$if_sha" "expected_sha256=40f40131229c70dc7c5bd668bb2f26bfe1e71b6a699c36fd375003475de68937"
  [ "$if_headings" -eq 10 ] ||
    then_failed "MD7 Then: interface awaitability table must have 10 class headings" \
      "heading_count=$if_headings"
  [ "$if_rows" -eq 695 ] ||
    then_failed "MD7 Then: interface awaitability table must have 695 table rows" \
      "row_count=$if_rows"
  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    $0 == "#### machine-direct" { on = 1; next }
    on && /^#### / { exit }
    on && substr($0, 1, 1) == "|" {
      line = $0
      sub(/^[ \t]*\|/, "", line)
      n = split(line, f, "|")
      if (n >= 3) {
        name = trim(f[1]); gsub(/`/, "", name); name = trim(name)
        cls = trim(f[2])
        if (name != "" && name != "Name" && name !~ /^-+$/) print name "|" cls
      }
    }
  ' "$interface" >"$md7dir/interface.machine-direct"
  local md_rows
  md_rows="$(wc -l <"$md7dir/interface.machine-direct" | tr -d ' ')"
  [ "$md_rows" -eq 21 ] ||
    then_failed "MD7 Then: interface awaitability table must keep 21 machine-direct rows" \
      "machine_direct_rows=$md_rows"
  cat >"$md7dir/interface.machine-direct.expected" <<'EOF'
LeanIn.Async.Machine.awaitOp|machine-direct
LeanIn.Async.Op.close|machine-direct
LeanIn.Async.Op.read|machine-direct
LeanIn.Async.Op.send|machine-direct
LeanIn.Async.Op.sendAll|machine-direct
LeanIn.Async.awaitOp|machine-direct
LeanIn.Runtime.Io.acceptRaw|machine-direct
LeanIn.Runtime.Io.closeRaw|machine-direct
LeanIn.Runtime.Io.recvRaw|machine-direct
LeanIn.Runtime.Io.recvStallRaw|machine-direct
LeanIn.Runtime.Io.recvTimeoutRaw|machine-direct
LeanIn.Runtime.Io.sendAllRaw|machine-direct
LeanIn.Runtime.Io.sendRaw|machine-direct
LeanIn.Runtime.Io.sleepRaw|machine-direct
LeanIn.Runtime.RawCell.await|machine-direct
LeanIn.Runtime.RawCell.new|machine-direct
LeanIn.Runtime.RawCell.resolve|machine-direct
LeanIn.Runtime.VM.runAsync|machine-direct
LeanIn.Runtime.selectRaw|machine-direct
LeanIn.Runtime.timeoutRaw|machine-direct
LeanIn.Runtime.timerRaw|machine-direct
EOF
  LC_ALL=C sort "$md7dir/interface.machine-direct" >"$md7dir/interface.machine-direct.sorted"
  LC_ALL=C sort "$md7dir/interface.machine-direct.expected" >"$md7dir/interface.machine-direct.expected.sorted"
  diff -u "$md7dir/interface.machine-direct.expected.sorted" "$md7dir/interface.machine-direct.sorted" >"$tmp/md7.diff" ||
    then_failed "MD7 Then: interface awaitability table machine-direct row set changed" \
      "$(head -n 20 "$tmp/md7.diff")"
  awk '/^## 9\. Refusal messages/{f=1} f && /^\| MT/{print}' "$interface" >"$md7dir/interface.mt"
  local mt_rows mt_sha
  mt_rows="$(wc -l <"$md7dir/interface.mt" | tr -d ' ')"
  mt_sha="$(sha256sum "$md7dir/interface.mt" | awk '{print $1}')"
  [ "$mt_rows" -eq 82 ] ||
    then_failed "MD7 Then: interface refusal table must keep 82 MT rows" "mt_rows=$mt_rows"
  [ "$mt_sha" = '1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719' ] ||
    then_failed "MD7 Then: interface refusal table MT rows changed" \
      "sha256=$mt_sha" "expected_sha256=1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719"

  md7_para_flat "$interface" '**The caller-owned serve route serves one listener on a loop the caller already owns.**' \
    "$md7dir/interface-shared.txt"
  for phrase in \
    'On the qualified single-owner shape — the connection is accepted on a carrier-owned context `ctx != 0`, is not pinned, has no owner lane and an empty delivery route, and the accepting loop is the calling thread'"'"'s current loop and is not stopping — an ordinary `Runtime.serveShared` body receives a direct-view `Conn` automatically, with no separate entry point' \
    '`recvRaw`, `recvStallRaw`, `sendRaw` and `sendAllRaw` called from the loop owner thread take the loop'"'"'s owner-only direct slot table with no per-operation ticket, raw-registry entry, `Task`/`Cancel`, delivery route or `OwnerStop` registration' \
    '`recvStallRaw` deadlines are swept on the loop'"'"'s own wheel' \
    'the serving root'"'"'s delivery route is published internally on that direct view so awaited `Conn.*`/`Op.Interface` general fallbacks and owner-lane continuations keep routing through the existing machinery' \
    'Unqualified shapes delegate unchanged to the general path' \
    '`Conn.setDelivery` still refuses a direct view with the existing exact text' \
    'all public signatures and the `Conn`/`Op.Interface` contracts are unchanged' \
    'no timing or throughput promise is made'; do
    md7_require_text "interface serveShared direct-delivery passage" "$md7dir/interface-shared.txt" "$phrase"
  done

  md7_para "$interface" '**The single-owner direct serve route is opt-in and restricted.**' \
    "$md7dir/interface-serve.txt"
  local phrase
  for phrase in \
    'Runtime.serveSingleOwner (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks) (addr : Std.Net.SocketAddress) (count? : Option Nat) (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit) (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit) : IO (Except IO.Error Unit)' \
    'same caller-owned loop shape' \
    'owner-only native direct slot table' \
    'resume inline on that thread' \
    '`recvRaw`, `recvStallRaw`, `sendRaw` and `sendAllRaw`' \
    '`recvStallRaw` deadlines are swept on the loop'"'"'s own wheel clock' \
    '`closeRaw` stays the unchanged synchronous close' \
    '`Conn` remains opaque and `Op.Interface`/`Op.leanIn` work unchanged over the direct view' \
    'default context (`ctx = 0`)' \
    'non-qualifying `serveShared` shapes, group/pinned connections' \
    'cross-thread calls' \
    'an already-occupied same-direction direct slot' \
    'withdrawable/timeout/control raw forms' \
    'awaited `Conn.recv`/`send`/`sendAll`/`shutdown`/`closeWait`' \
    '`sleepRaw`/`acceptRaw`' \
    'whose deadline cannot be measured on the loop'"'"'s own wheel' \
    'Overlapping same-direction writes are supported through the general fallback; overlapping reads on one connection are unsupported (the C shim has one native read slot)' \
    'Conn.setDelivery: this connection is a direct single-owner view; its completions run inline on its owning loop thread and it has no installable delivery route' \
    'leaving the direct view usable for general fallback operations' \
    'Per-connection accept, `ServeBodySlot`, `OwnerStop` registration/commit and the accept loop remain on the general accounting path' \
    'no timing or throughput bound is promised' \
    'local H1-shaped fixture cost is not the `sc-http-lean` H1 codec cost (which remains separate, #141/#142/#143; see `docs/PERFORMANCE.md` §17)'; do
    md7_require_text "interface direct-serve passage" "$md7dir/interface-serve.txt" "$phrase"
  done

  md7_para "$interface" '**`Io.CarrierLoop.directOpCounts` is a read-only per-loop observation.**' \
    "$md7dir/interface-counts.txt"
  for phrase in \
    '`LeanIn.Runtime.Io.CarrierLoop.directOpCounts (l : Io.CarrierLoop) : IO (Nat × Nat)`' \
    'returns `(directHits, fallbacks)` from per-loop relaxed atomic counters that never change a path decision' \
    '`directHits` counts accepted raw-leaf direct registrations (`recvRaw`, `recvStallRaw`, `sendRaw`, `sendAllRaw` on a direct-view `Conn` from its owning loop thread with a free direction slot)' \
    '`fallbacks` counts raw-leaf invocations on a direct-view `Conn` that instead took the general ticketed path (cross-thread call, occupied direction slot, withdrawable/timeout/control form, or a loop context that can no longer be resolved)' \
    '`closeRaw` is synchronous and is not counted' \
    'awaited `Conn.*` general-path calls do not increment the raw-leaf fallback counter' \
    'Counters are isolated per loop and are read-only'; do
    md7_require_text "interface directOpCounts passage" "$md7dir/interface-counts.txt" "$phrase"
  done

  # docs/async-guide.md: direct serve section, Op.Interface/no-new-form, VM runner fast paths.
  md7_section "$guide" '### Serving one caller-owned loop directly' "$md7dir/guide-serve.txt"
  for phrase in \
    'Ordinary `Runtime.serveShared` can select direct delivery automatically on the qualified single-owner shape, with no separate entry point' \
    '-- inside Runtime.withCarrierLoop with Runtime.runOn lp e' \
    'Runtime.serveShared lp e hooks addr count? announce fun c =>' \
    'Runtime.Shared.ofEAsync (echo c)' \
    '`Runtime.serveSingleOwner` is the opt-in single-owner serving entry beside `Runtime.serveShared`' \
    'Runtime.withCarrierLoop' \
    'Runtime.runOn lp e' \
    'Runtime.serveSingleOwner lp e hooks addr count? announce fun c completion => do' \
    'echo.run c completion' \
    'Op.Interface' \
    'Op.leanIn' \
    'no new interface builder or classifier form' \
    'codec.run (LeanIn.Async.Op.leanIn c clock) completion' \
    '`ctx != 0`, not pinned, no owner lane, empty delivery route, accepting loop is the calling thread'"'"'s current loop and not stopping' \
    'both an ordinary `Runtime.serveShared` body and a `Runtime.serveSingleOwner` body receive the direct-view `Conn`' \
    '`Io.recvRaw`, `Io.recvStallRaw`, `Io.sendRaw` and `Io.sendAllRaw`' \
    'owner-only direct slot table' \
    'no per-operation ticket, raw-registry entry, `Task`/`Join`/`Cancel`, delivery route or `OwnerStop` registration' \
    '`recvStallRaw` deadlines are swept on the loop'"'"'s own wheel and `closeRaw` is unchanged' \
    'On the ordinary `serveShared` body the serving root'"'"'s delivery route is published internally on that direct view, so awaited `Conn.*`/`Op.Interface` general fallbacks and owner-lane continuations keep routing through the existing machinery' \
    '`Op.leanIn c clock` keeps the same `Op.Interface`' \
    'unswept deadlined read falls back to the general `recvTimeoutRaw` path' \
    'default context' \
    'non-qualifying `serveShared` shapes, group/pinned connections' \
    'calls from another thread' \
    'an occupied same-direction direct slot' \
    'withdrawable/timeout/control raw forms' \
    'awaited `Conn.*`, `sleepRaw`/`acceptRaw`' \
    'whose deadline cannot be measured on the loop'"'"'s own wheel' \
    'Overlapping same-direction writes queue through the general fallback; overlapping reads on one connection are unsupported because the C shim has one native read slot' \
    '`Conn.setDelivery` is refused on a direct view with the existing exact text and `IO.Error.userError`' \
    '`Io.CarrierLoop.directOpCounts lp` reports `(directHits, fallbacks)` for raw leaves only' \
    '`closeRaw` is not counted; awaited `Conn.*` general-path operations do not increment the raw-leaf fallback counter' \
    'Per-connection accept, body-slot and owner-stop registration/commit remain on the general accounting path' \
    'the shape makes no timing or throughput promise' \
    'ordinary `serveShared` single-owner direct delivery measurements are in `docs/PERFORMANCE.md` §18' \
    'local H1-shaped fixture records in `docs/PERFORMANCE.md` §17 are not `sc-http-lean` H1 codec cost (that remains separate, #141/#142/#143)'; do
    md7_require_text "async-guide direct-serve section" "$md7dir/guide-serve.txt" "$phrase"
  done

  md7_para "$guide" '**VM runner fast paths keep the guarded scoped path.**' "$md7dir/guide-vm.txt"
  for phrase in \
    'In `VMOf.runK`, `scope = none` (unscoped runs including `VM.runAsync`)' \
    '`recvE`, `sendE`, `sendAllE` and `recvTimeoutE` directly to the raw leaves' \
    'no per-leaf `Std.Mutex` delivery-vs-cancellation gate or withdrawable registration' \
    'takes the no-mutex `sleepE` path and runs public `ioLeaf` unguarded' \
    '`scope = some` (`VM.withScope`, `VM.runAsyncScoped`, `Scope` cancellation) keeps the existing guarded path, with withdrawable registrations, first-wins guards and scope-wait retirement unchanged' \
    '`VM.runAsync` first resumes a private pure-body normalization (`.pure`, and `.tryE`/`.tryAbortE` over a pure body, including `VM.runAsync (VM.attempt (pure v))`) inline with no cell and no interpreter step' \
    'every other machine uses a private lock-free single-shot native cell (one native allocation, no `Std.Mutex`)' \
    'synchronous completion resumes inline and a later or cross-carrier completion claims the parked continuation and runs it once on the resolving thread' \
    'Public `RawCell` (mutex-guarded), `runToCell`, `runAsyncScoped` and the scoped `runK` path stay unchanged, as do raise, abort, close, first-wins and delivery semantics' \
    'Measurements are in `docs/PERFORMANCE.md` §17; no timing threshold is implied'; do
    md7_require_text "async-guide VM fast-path passage" "$md7dir/guide-vm.txt" "$phrase"
  done

  # docs/design/12-machine-spec.md and docs/design/07-compiled-machines.md.
  md7_para "$spec" '**Direct single-owner connections and VM no-scope runners add no compiler form.**' \
    "$md7dir/spec.txt"
  for phrase in \
    '`Runtime.serveSingleOwner` remains the opt-in single-owner serving entry' \
    'serving a listener on a caller-owned carrier loop with an `IO` body over `Conn` and `CompletionOf IO.Error Unit`' \
    'ordinary `Runtime.serveShared` also selects direct delivery automatically on the qualified single-owner shape with no separate entry point' \
    'accepted connection on a carrier-owned context `ctx != 0`, not pinned, no owner lane, empty delivery route, accepting loop the calling thread'"'"'s current loop and not stopping' \
    'Both use the existing `Conn` and `Op.Interface` (`Op.leanIn`) surfaces' \
    'and add no classifier-recognized name, awaitability row, generated declaration or compiler rewrite' \
    'a compiled machine runs over the direct-view connection with the same lowering as over `serveShared`' \
    '`recvRaw`/`recvStallRaw`/`sendRaw`/`sendAllRaw` called from the loop owner thread complete inline through an owner-only direct slot table' \
    'On an ordinary `Runtime.serveShared` body, the qualified branch publishes the serving root'"'"'s delivery route internally on the accepted connection before the body runs (the direct view shares the accepted connection'"'"'s route cell), so awaited `Conn.*`/`Op.Interface` general fallbacks and owner-lane continuations on that direct view keep the existing routing; the `Runtime.serveSingleOwner` direct view publishes no route' \
    'The default context, non-qualifying `serveShared` shapes, group/pinned connections, cross-thread calls, occupied same-direction slots, withdrawable/timeout/control forms, awaited `Conn.*` and unswept deadlined reads fall back to the unchanged general path' \
    'overlapping reads on one connection are unsupported' \
    '`Conn.setDelivery` is refused on a direct view' \
    '`VMOf.runK none` takes the no-scope fast path (raw leaves, no per-leaf delivery-vs-cancellation mutex guard or withdrawable wrapper) while `scope = some` retains the guarded path' \
    '`VM.runAsync` resumes a private pure-body normalization (including `VM.attempt (pure v)`) inline with no cell and uses a private lock-free single-shot cell for other machines' \
    'keeping public `RawCell`, `runToCell`, `runAsyncScoped` and the scoped path guarded' \
    'These are runtime cost and eligibility shapes, not compiler classifier forms' \
    'local single-owner fixture and H1-shaped fixture measurements are recorded in `docs/PERFORMANCE.md` §17' \
    'ordinary `serveShared` direct-delivery measurements are recorded in §18' \
    'H1 codec cost remains separate in `sc-http-lean` (#141/#142/#143)'; do
    md7_require_text "design 12 direct/VM passage" "$md7dir/spec.txt" "$phrase"
  done

  md7_para "$compiled" '**Direct single-owner serving.**' "$md7dir/compiled-serve.txt"
  for phrase in \
    '`Runtime.serveSingleOwner` remains the opt-in single-owner serving entry beside `Runtime.serveShared`' \
    'ordinary `Runtime.serveShared` also selects direct delivery automatically on the qualified single-owner shape with no separate entry point' \
    'when a connection is accepted on a carrier-owned context `ctx != 0`, is not pinned, has no owner lane and an empty delivery route, and the accepting loop is the calling thread'"'"'s current loop and is not stopping, both entry points hand the body a direct-view `Conn`' \
    'the raw leaves `recvRaw`, `recvStallRaw`, `sendRaw` and `sendAllRaw` called from the loop owner thread complete inline through the loop'"'"'s owner-only direct slot table with no per-operation ticket, raw registry, `Task`/`Join`/`Cancel`, delivery route or `OwnerStop` registration' \
    '`closeRaw` stays synchronous and unchanged, and `recvStallRaw` deadlines use the loop'"'"'s wheel' \
    'The ordinary `Runtime.serveShared` body'"'"'s qualified branch publishes the serving root'"'"'s delivery route internally on the accepted connection before the body runs (the direct view shares the accepted connection'"'"'s route cell), so awaited `Conn.*`/`Op.Interface` general fallbacks and owner-lane continuations on that direct view keep the existing routing; the `Runtime.serveSingleOwner` direct view publishes no route' \
    'Default context, non-qualifying `serveShared` shapes, group/pinned connections, cross-thread calls, occupied same-direction slots, withdrawable/timeout/control forms, awaited `Conn.*` and unswept deadlined reads fall back to the unchanged general path' \
    'overlapping reads on one connection are unsupported, and `Conn.setDelivery` is refused on a direct view with the existing text' \
    '`Op.Interface`/`Op.leanIn` lower as before over the direct-view `Conn`' \
    'The compiler'"'"'s classifier recognizes no new form or name for this route' \
    'per-connection accept/body-slot/owner-stop accounting remains on the general path' \
    'H1 codec cost remains separate in `sc-http-lean` (#141/#142/#143)' \
    'local single-owner fixture measurements are recorded in `docs/PERFORMANCE.md` §17' \
    'ordinary `serveShared` direct-delivery measurements are recorded in §18'; do
    md7_require_text "design 07 direct-serving passage" "$md7dir/compiled-serve.txt" "$phrase"
  done

  md7_para "$compiled" '`VM.runAsync` resumes a pure machine' "$md7dir/compiled-vm.txt"
  for phrase in \
    '`VM.runAsync` resumes a pure machine — including `tryE`/`tryAbortE` over a pure body, such as `VM.attempt (pure v)` — inline with no completion cell and no `runK` step' \
    'every other machine runs with no scope using a private lock-free single-shot native cell (no `Std.Mutex`)' \
    'the public `RawCell`, `runToCell`, `runAsyncScoped` and the scoped `runK` guarded path stay unchanged' \
    'Compiler lowering is unchanged either way: no classifier-recognized name, awaitability row or generated declaration is added'; do
    md7_require_text "design 07 VM runAsync passage" "$md7dir/compiled-vm.txt" "$phrase"
  done

  # docs/design/05-cancellation.md: only the two scoped/no-scope wording paragraphs.
  md7_para "$cancel" '**Scope and VM-machine waits.**' "$md7dir/cancel-scope.txt"
  for phrase in \
    'On the scoped path (`scope = some`), `VMOf.runK` wraps every parking effect' \
    'in one delivery-vs-cancellation first-wins guard and one scope wait' \
    'withdrawing the parked registration through `Io.recvWithdrawable`' \
    '`Io.sendWithdrawable`' \
    '`Io.recvTimeoutWithdrawable`' \
    '`Io.sendAllWithdrawable`' \
    'late timer, native and leaf completions are ignored' \
    '`requestScope` yields exactly one `.aborted reason` outcome and the scope exits once' \
    'The no-scope (`scope = none`) path taken by single-owner/unscoped runs bypasses those per-leaf guards and withdrawable wrappers, while the guarded general path is retained for scoped runs'; do
    md7_require_text "cancellation scope passage" "$md7dir/cancel-scope.txt" "$phrase"
  done
  md7_para "$cancel" '`Task.cancel` is a token set plus first-wins settlement' "$md7dir/cancel-summary.txt"
  for phrase in \
    '`Scope.cancelNow` retires registered scope waits and aborts one placed suspension through `VMOf.runK`'"'"'s scoped-path (`scope = some`) guard' \
    '(the no-scope single-owner path bypasses per-leaf guards and retains the guarded general path)'; do
    md7_require_text "cancellation summary passage" "$md7dir/cancel-summary.txt" "$phrase"
  done
  local cancel_hits
  cancel_hits="$(grep -cE 'single-owner|no-scope' "$cancel" || true)"
  [ "$cancel_hits" -eq 2 ] ||
    then_failed "MD7 Then: cancellation page carries no-scope/single-owner wording outside the two scoped paragraphs" \
      "matching_lines=$cancel_hits"

  # docs/PERFORMANCE.md: §1-§22 structure, §17 metadata, exact tables and invocations, decision/limits.
  local perf_heading='## 17. Single-owner machine-direct connections and VM no-scope/`runAsync` cost (measured on `ec36dfc`)'
  local perf18_heading='## 18. Ordinary serveShared single-owner direct delivery and pinned-body-await S2 profile (measured on 8b87d04)'
  local perf19_heading='## 19. Lock/executor hot-path owner-direct and fallback fast paths (measured on 14a0ea4)'
  local perf20_heading='## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)'
  local perf21_heading='## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)'
  local perf22_heading='## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)'
  grep -Fxq -- "$perf_heading" "$perf" ||
    then_failed "MD7 Then: PERFORMANCE lacks the §17 heading" "expected: $perf_heading"
  grep -Fxq -- "$perf18_heading" "$perf" ||
    then_failed "MD7 Then: PERFORMANCE lacks the §18 heading" "expected: $perf18_heading"
  grep -Fxq -- "$perf19_heading" "$perf" ||
    then_failed "MD7 Then: PERFORMANCE lacks the §19 heading" "expected: $perf19_heading"
  grep -Fxq -- "$perf20_heading" "$perf" ||
    then_failed "MD7 Then: PERFORMANCE lacks the §20 heading" "expected: $perf20_heading"
  grep -Fxq -- "$perf21_heading" "$perf" ||
    then_failed "MD7 Then: PERFORMANCE lacks the §21 heading" "expected: $perf21_heading"
  grep -Fxq -- "$perf22_heading" "$perf" ||
    then_failed "MD7 Then: PERFORMANCE lacks the §22 heading" "expected: $perf22_heading"
  local heading_numbers
  heading_numbers="$(grep -cE '^## [0-9]+\. ' "$perf" || true)"
  [ "$heading_numbers" -eq 22 ] ||
    then_failed "MD7 Then: PERFORMANCE must have §1-§22 headings" "heading_count=$heading_numbers"
  awk '/^## [0-9]+\. / { n = $2; sub(/\./, "", n); want++; if (n + 0 != want) exit 1 }
    END { if (want != 22) exit 1 }' "$perf" ||
    then_failed "MD7 Then: PERFORMANCE §1-§22 headings are not in numeric order"
  local line15 line16 line17 line18 line19 line20 line21 line22
  line15="$(grep -nE '^## 15\. Echo and await allocation, refcount and GC reductions \(measured on `bfe8522`\)' "$perf" | cut -d: -f1 || true)"
  line16="$(grep -nE '^## 16\. Echo-path mutex and waiter-registration reductions \(measured on `07e170e`\)' "$perf" | cut -d: -f1 || true)"
  line17="$(grep -nF -- "$perf_heading" "$perf" | cut -d: -f1 || true)"
  line18="$(grep -nF -- "$perf18_heading" "$perf" | cut -d: -f1 || true)"
  line19="$(grep -nF -- "$perf19_heading" "$perf" | cut -d: -f1 || true)"
  line20="$(grep -nF -- "$perf20_heading" "$perf" | cut -d: -f1 || true)"
  line21="$(grep -nF -- "$perf21_heading" "$perf" | cut -d: -f1 || true)"
  line22="$(grep -nF -- "$perf22_heading" "$perf" | cut -d: -f1 || true)"
  [ -n "$line15" ] && [ -n "$line16" ] && [ -n "$line17" ] &&
    [ "$line15" -lt "$line16" ] && [ "$line16" -lt "$line17" ] ||
    then_failed "MD7 Then: PERFORMANCE §15/§16/§17 order changed" \
      "line15=${line15:-none}" "line16=${line16:-none}" "line17=${line17:-none}"
  [ -n "$line18" ] && [ "$line17" -lt "$line18" ] ||
    then_failed "MD7 Then: PERFORMANCE §17/§18 order changed" \
      "line17=${line17:-none}" "line18=${line18:-none}"
  [ -n "$line19" ] && [ "$line18" -lt "$line19" ] ||
    then_failed "MD7 Then: PERFORMANCE §18/§19 order changed" \
      "line18=${line18:-none}" "line19=${line19:-none}"
  [ -n "$line20" ] && [ "$line19" -lt "$line20" ] ||
    then_failed "MD7 Then: PERFORMANCE §19/§20 order changed" \
      "line19=${line19:-none}" "line20=${line20:-none}"
  [ -n "$line21" ] && [ "$line20" -lt "$line21" ] ||
    then_failed "MD7 Then: PERFORMANCE §20/§21 order changed" \
      "line20=${line20:-none}" "line21=${line21:-none}"
  [ -n "$line22" ] && [ -n "$line21" ] && [ "$line21" -lt "$line22" ] ||
    then_failed "MD7 Then: PERFORMANCE §21/§22 order changed" \
      "line21=${line21:-none}" "line22=${line22:-none}"

  awk '/^## 17\. / { f = 1 } f && /^## [0-9]+\. / && !/^## 17\. / { exit } f { print }' \
    "$perf" >"$md7dir/perf17.md"
  local perf17="$md7dir/perf17.md"
  for phrase in \
    '### 17.1 Provenance, workloads and method' \
    '### 17.2 Callgrind: echo and H1-shaped fixture' \
    '### 17.3 Callgrind: VM `runK`, `runAsync`, `pure-attempt` and scoped control (whole-process)' \
    '### 17.4 Paired same-host throughput, decision, residual and limits' \
    '### 17.5 Exact invocations and raw records'; do
    md7_require_text "performance §17 subsection" "$perf17" "$phrase"
  done

  md7_para_flat "$perf17" 'These rows were measured on' "$md7dir/p17-provenance.txt"
  for phrase in \
    'These rows were measured on 2026-12-18' \
    'primary records 17:55:52Z–17:57:19Z' \
    'repeat echo/H1 records 17:57:49Z–17:58:09Z' \
    'local host `guanyin`' \
    'kernel `6.18.67`' \
    'AMD Ryzen 9 7950X3D 16-Core Processor' \
    '32 online logical CPUs' \
    '`ec36dfca916b078aa665c71fa188296276a4e02e` (`ec36dfc`' \
    '`86ff04b280e12ec58fec810054a1bd214aacf4ec` (`86ff04b`)' \
    'unpacked as an isolated archive outside the repository' \
    'No cloud worker was created, reused or deleted'; do
    md7_require_text "performance 17.1 provenance" "$md7dir/p17-provenance.txt" "$phrase"
  done

  md7_para_flat "$perf17" 'The two connection workloads' "$md7dir/p17-workloads.txt"
  for phrase in \
    'local loopback only' \
    '1 connection × 1,000 rounds × 1,024-byte payload' \
    '`echo` is the old-style raw loopback echo (`recvStallRaw`/`sendAllRaw`/`closeRaw`)' \
    'base serves it through `Runtime.serveShared` with a general raw-resume body' \
    'head through `Runtime.serveSingleOwner` with the direct body' \
    '60,000 ms `recvStallRaw` deadline (no `HarnessClock`; the 60 s timeout never fires on either side)' \
    '`h1` is an H1-shaped compiled `Op.Interface` body (a 1-byte read per round and a fixed 1,024-byte response)' \
    'Both H1 sides create a `HarnessClock` and arm a 60,000 ms harness timer on the loop before serving, using `{ hcClock with swept := true }` (virtual wheel 0, same deterministic setup on both sides)' \
    'The fixture is not the `sc-http-lean` H1 codec; H1 codec/parser cost remains separate in `sc-http-lean` (#141/#142/#143)'; do
    md7_require_text "performance 17.1 connection workloads" "$md7dir/p17-workloads.txt" "$phrase"
  done

  md7_para_flat "$perf17" 'The VM rows use whole-process callgrind' "$md7dir/p17-vm.txt"
  for phrase in \
    'whole-process callgrind (instrumentation on from process start, 1,000 iterations)' \
    '`runK` is a no-scope `recvE`/`sendE` loop over a pipe pair' \
    '`runAsync` runs a leaf machine' \
    '`pure-attempt` runs `VM.runAsync (VM.attempt (pure (1 : Nat)))`' \
    '`scoped` is a `VM.withScope`/`runAsyncScoped` control' \
    'Whole-process Ir includes startup, executor and loop scaffolding common to both sides' \
    'the deltas, lock counts and symbol counts are the evidence, not an absolute per-iteration cost'; do
    md7_require_text "performance 17.1 VM workloads" "$md7dir/p17-vm.txt" "$phrase"
  done

  md7_para_flat "$perf17" 'For the server workloads, callgrind is enabled' "$md7dir/p17-method.txt"
  for phrase in \
    'callgrind is enabled only for the client exchange' \
    '`callgrind_control -i on` before the client' \
    '`callgrind_control -i off` after it' \
    '`callgrind_control --dump`' \
    'the server only is measured' \
    'The `locks` column is the sum of the `pthread_mutex_lock` and `pthread_mutex_unlock` rows in `callgrind_annotate`'; do
    md7_require_text "performance 17.1 method" "$md7dir/p17-method.txt" "$phrase"
  done

  md7_para_flat "$perf17" 'Primary load snapshots' "$md7dir/p17-loads.txt"
  for phrase in \
    'Primary load snapshots (1/5/15-minute, before/after):' \
    'echo base `3.53,5.04,7.89` / `3.41,4.99,7.86` and head `3.41,4.99,7.86` / `3.45,4.97,7.83`' \
    'h1 base `4.94,5.26,7.91` / `5.35,5.33,7.92` and head `5.35,5.33,7.92` / `5.56,5.38,7.92`' \
    'VM base `5.44–5.68 / 5.36–5.41 / 7.87–7.92` and head `5.28–5.51 / 5.34–5.38 / 7.76–7.84`' \
    'Repeat echo/H1 snapshots ranged across `4.86–6.16 / 5.22–5.50 / 7.62–7.66`'; do
    md7_require_text "performance 17.1 load snapshots" "$md7dir/p17-loads.txt" "$phrase"
  done

  # Exact recorded table identities (no bounds or thresholds).
  md7_section "$perf17" '### 17.2 Callgrind: echo and H1-shaped fixture' "$md7dir/s17-2.md"
  md7_table_rows "$md7dir/s17-2.md" "$md7dir/s17-2.rows"
  grep -Fxq 'workload|side|commit|Ir (primary)|locks (primary)|Ir (repeat)|locks (repeat)' \
    "$md7dir/s17-2.rows" ||
    then_failed "MD7 Then: performance 17.2 table header changed"
  tail -n +3 "$md7dir/s17-2.rows" >"$md7dir/s17-2.data"
  cat >"$md7dir/s17-2.expected" <<'EOF'
`echo`|base|`86ff04b`|53,502,425|4,159,332|53,519,958|4,159,332
`echo`|head|`ec36dfc`|40,878,202|2,048,790|40,907,575|2,051,704
`h1`|base|`86ff04b`|62,095,412|4,595,998|62,062,890|4,593,553
`h1`|head|`ec36dfc`|49,794,961|2,545,472|49,786,744|2,545,472
EOF
  md7_compare_rows "performance 17.2 echo/H1 table" "$md7dir/s17-2.data" "$md7dir/s17-2.expected"

  md7_section "$perf17" '### 17.3 Callgrind: VM `runK`, `runAsync`, `pure-attempt` and scoped control (whole-process)' \
    "$md7dir/s17-3.md"
  md7_table_rows "$md7dir/s17-3.md" "$md7dir/s17-3.rows"
  grep -Fxq 'arm|side|commit|Ir|locks|RawCell Ir|VmCell/`vm_cell` Ir' "$md7dir/s17-3.rows" ||
    then_failed "MD7 Then: performance 17.3 table header changed"
  tail -n +3 "$md7dir/s17-3.rows" >"$md7dir/s17-3.data"
  cat >"$md7dir/s17-3.expected" <<'EOF'
`runK` (no scope, recv/send loop)|base|`86ff04b`|216,444,456|2,808,048|268,131|n/a
`runK`|head|`ec36dfc`|207,757,441|2,560,048|n/a|n/a
`runAsync` (leaf machine)|base|`86ff04b`|184,911,068|320,918|658,931|n/a
`runAsync`|head|`ec36dfc`|178,956,663|0|n/a|123,000
`pure-attempt` (`attempt (pure 1)`)|base|`86ff04b`|182,545,742|128,384|486,921|n/a
`pure-attempt`|head|`ec36dfc`|175,168,725|0|n/a|n/a
`scoped` (`withScope` `runK`)|base|`86ff04b`|222,731,669|3,304,110|512,131|n/a
`scoped`|head|`ec36dfc`|223,303,007|3,304,110|512,000|n/a
EOF
  md7_compare_rows "performance 17.3 VM table" "$md7dir/s17-3.data" "$md7dir/s17-3.expected"

  md7_section "$perf17" '### 17.4 Paired same-host throughput, decision, residual and limits' "$md7dir/s17-4.md"
  md7_table_rows "$md7dir/s17-4.md" "$md7dir/s17-4.rows"
  grep -Fxq 'cycle|order|base rps|head rps|head/base' "$md7dir/s17-4.rows" ||
    then_failed "MD7 Then: performance 17.4 table header changed"
  tail -n +3 "$md7dir/s17-4.rows" >"$md7dir/s17-4.data"
  cat >"$md7dir/s17-4.expected" <<'EOF'
1|base head|19,996.80|24,322.02|1.2163
2|head base|25,409.09|26,828.35|1.0559
3|base head|25,744.00|25,374.91|0.9857
4|head base|26,204.76|26,607.77|1.0154
5|base head|26,567.48|26,082.42|0.9817
6|head base|25,324.79|25,658.13|1.0132
EOF
  md7_compare_rows "performance 17.4 paired table" "$md7dir/s17-4.data" "$md7dir/s17-4.expected"

  md7_para_flat "$perf17" 'Paired interleaved throughput is supporting evidence only:' "$md7dir/p17-paired.txt"
  for phrase in \
    'Paired interleaved throughput is supporting evidence only: 6 cycles, 1 connection × 1,000 rounds × 1,024 bytes' \
    'base `86ff04b` against head `ec36dfc`' \
    'order alternating `base,head` / `head,base`' \
    'load snapshot `5.42,5.37,7.76` constant'; do
    md7_require_text "performance 17.4 paired passage" "$md7dir/p17-paired.txt" "$phrase"
  done

  md7_para_flat "$perf17" 'Head/base ratios are' "$md7dir/p17-ratios.txt"
  for phrase in \
    'Head/base ratios are 1.2163, 1.0559, 0.9857, 1.0154, 0.9817, 1.0132 (median ~1.0143; range 0.9817–1.2163)' \
    'the paired decision is `inconclusive; no throughput claim`' \
    'callgrind instruction/lock counts are the primary evidence and no timing threshold or guaranteed speedup ratio is asserted' \
    'stale prior-cycle `baseRps`/`ratio` on head-first per-side records' \
    '`measure_paired` repair resets per-cycle rate state for future runs'; do
    md7_require_text "performance 17.4 ratio/decision passage" "$md7dir/p17-ratios.txt" "$phrase"
  done

  md7_para_flat "$perf17" '**Decision:** keep the opt-in' "$md7dir/p17-decision.txt"
  for phrase in \
    '**Decision:** keep the opt-in single-owner direct serving path and the VM no-scope/pure-body/' \
    'lock-free `runAsync` paths' \
    'callgrind shows the intended raw-registry/direct-wrapper lock and symbol work reduced or removed' \
    'while default `serveShared`/group/pinned/`Conn`/`Op.Interface`/' \
    'public `RawCell` and scoped paths remain unchanged'; do
    md7_require_text "performance 17.4 decision" "$md7dir/p17-decision.txt" "$phrase"
  done

  md7_para_flat "$perf17" '**Limits and residuals.**' "$md7dir/p17-limits.txt"
  for phrase in \
    'The connection rows are local loopback only' \
    'the H1-shaped fixture is not the `sc-http-lean` codec (H1 codec/parser cost remains separate in `sc-http-lean`, #141/#142/#143)' \
    'The direct route is opt-in only and falls back to the general ticketed path for default context, `serveShared`/group/pinned connections, cross-thread calls, an occupied same-direction slot, withdrawable/timeout/control forms, unswept deadlined reads, awaited `Conn.*` and `sleepRaw`/`acceptRaw`' \
    'overlapping reads on one connection are unsupported' \
    'overlapping same-direction writes queue through the fallback' \
    '`Conn.setDelivery` is refused on a direct view' \
    '`directOpCounts` counts raw leaves only (`closeRaw` is uncounted; awaited `Conn.*` general-path calls are not counted)' \
    'Per-connection accept, `ServeBodySlot` and `OwnerStop` registration/commit remain on the `serveSingleOwner` path and are not eliminated by the raw fast path' \
    'direct `recvStallRaw` deadline expiry is not exercised by the contract' \
    'VM numbers are whole-process counts, not per-operation costs' \
    'the lock-free cell still allocates one native cell per non-pure machine that reaches `runAsync`, and `pureBody?` covers `.pure`, `.tryE` and `.tryAbortE` over a pure body only' \
    'Raw callgrind files, annotate output and `records.txt` were kept as external scratch evidence and are not committed under `bench/results/`'; do
    md7_require_text "performance 17.4 limits" "$md7dir/p17-limits.txt" "$phrase"
  done

  # 17.5 exact recorded invocation lines.
  awk '/^nix develop -c bash tests\/machine-direct-connection-contract\.sh MEASURE / { print }' \
    "$perf17" >"$md7dir/commands.txt"
  local cmd_count
  cmd_count="$(wc -l <"$md7dir/commands.txt" | tr -d ' ')"
  [ "$cmd_count" -eq 11 ] ||
    then_failed "MD7 Then: performance 17.5 must record 11 exact MEASURE invocations" \
      "command_count=$cmd_count"
  local base_sha='86ff04b280e12ec58fec810054a1bd214aacf4ec'
  local wl side outdir expected
  for outdir in /tmp/f246-measure /tmp/f246-measure-rep; do
    for wl in echo h1; do
      for side in base head; do
        if [ "$side" = base ]; then
          expected="nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload $wl --side base --tree /tmp/f246-base --out $outdir --commit $base_sha --conns 1 --rounds 1000 --payload 1024"
        else
          expected="nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload $wl --side head --tree . --out $outdir --conns 1 --rounds 1000 --payload 1024"
        fi
        grep -Fxq -- "$expected" "$md7dir/commands.txt" ||
          then_failed "MD7 Then: performance 17.5 invocation is absent or changed" \
            "expected: $expected"
      done
    done
  done
  expected="nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload vm --side base --tree /tmp/f246-base --out /tmp/f246-measure --commit $base_sha --iterations 1000"
  grep -Fxq -- "$expected" "$md7dir/commands.txt" ||
    then_failed "MD7 Then: performance 17.5 VM base invocation is absent or changed" "expected: $expected"
  expected="nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload vm --side head --tree . --out /tmp/f246-measure --iterations 1000"
  grep -Fxq -- "$expected" "$md7dir/commands.txt" ||
    then_failed "MD7 Then: performance 17.5 VM head invocation is absent or changed" "expected: $expected"
  expected="nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload paired --tree . --base-tree /tmp/f246-base --out /tmp/f246-measure --commit $base_sha --conns 1 --rounds 1000 --payload 1024 --cycles 6"
  grep -Fxq -- "$expected" "$md7dir/commands.txt" ||
    then_failed "MD7 Then: performance 17.5 paired invocation is absent or changed" "expected: $expected"

  # docs/PERFORMANCE.md: §18 ordinary serveShared direct delivery and pinned-body-await S2 profile.
  awk '/^## 18\. / { f = 1 } f && /^## [0-9]+\. / && !/^## 18\. / { exit } f { print }' \
    "$perf" >"$md7dir/perf18.md"
  local perf18="$md7dir/perf18.md"
  for phrase in \
    '### 18.1 Provenance, workloads and method' \
    '### 18.2 Callgrind: ordinary serveShared echo and H1-shaped fixture' \
    '### 18.3 Paired same-host throughput, decision, residual and limits' \
    '### 18.4 Post-v0.25 CPU-time profile (perf cpu-clock)' \
    '### 18.5 Pinned-body-await S2 profile, disposition and commands'; do
    md7_require_text "performance §18 subsection" "$perf18" "$phrase"
  done

  md7_para_flat "$perf18" 'These rows were measured on' "$md7dir/p18-provenance.txt"
  for phrase in \
    'These rows were measured on 2026-12-18' \
    'local host `guanyin`' \
    'kernel `6.18.67`' \
    'AMD Ryzen 9 7950X3D 16-Core Processor' \
    '32 online logical CPUs' \
    'The base is v0.25.0 commit `b79cb0d482c651a50b30d4999c8f9fa90b429cb0` (`b79cb0d`)' \
    'unpacked as an isolated archive outside the repository' \
    'the head is runtime commit `8b87d0446c545754fee124801a657053519d0288` (`8b87d04`)' \
    'measured on that clean commit' \
    'head rows are labeled with `--commit 8b87d0446c545754fee124801a657053519d0288`' \
    'Measurements are local loopback only, one server process and one deterministic client' \
    'No cloud worker was created, reused or deleted'; do
    md7_require_text "performance 18.1 provenance" "$md7dir/p18-provenance.txt" "$phrase"
  done

  md7_para_flat "$perf18" 'The isolated base archive is created' "$md7dir/p18-base-archive.txt"
  md7_require_text "performance 18.1 base archive prose" "$md7dir/p18-base-archive.txt" \
    'The isolated base archive is created from the repository root (the v0.25.0 commit `b79cb0d` is code-identical to `c4373a6`, differing only in `ROADMAP.md`)'
  md7_require_text "performance 18.1 base archive creation command" "$perf18" \
    'mkdir -p /tmp/d254-base-v025 && git archive b79cb0d482c651a50b30d4999c8f9fa90b429cb0 | tar -x -C /tmp/d254-base-v025'
  md7_para_flat "$perf18" 'The head commands using' "$md7dir/p18-head-preconditions.txt"
  for phrase in \
    'The head commands using `--tree . --commit 8b87d0446c545754fee124801a657053519d0288` were run from a clean checkout at `8b87d04`' \
    'For single-side commands, `--commit` is a label for the recorded row and is not validated against `--tree`' \
    'reproducing the recorded executable bytes therefore requires running at `8b87d04` or an archive of it' \
    '(for paired-ordinary, `--commit` supplies the base archive'"'"'s commit label and the head commit is read from `--tree`)' \
    'After `8b87d04`, the only later change on this path is a doc comment on `Io.directViewPlan`; `8b87d04` remains the measured runtime commit and executable behavior is unchanged'; do
    md7_require_text "performance 18.1 head preconditions" "$md7dir/p18-head-preconditions.txt" "$phrase"
  done

  md7_para_flat "$perf18" 'The two connection workloads both serve through ordinary' "$md7dir/p18-workloads.txt"
  for phrase in \
    'ordinary `Runtime.serveShared` with a `Shared.ofEAsync` body on base and head' \
    '1 connection × 1,000 rounds × 1,024-byte payload' \
    '`ordinary-echo` is the raw loopback echo (`recvStallRaw`/`sendAllRaw`/`closeRaw`) with a 60,000 ms `recvStallRaw` deadline on the loop'"'"'s normal wheel (no `HarnessClock`; the timeout never fires)' \
    '`ordinary-h1` is an H1-shaped compiled `Op.Interface` body (a 1-byte read per round and a fixed 1,024-byte response) over `Op.leanIn c clock`' \
    'both sides create a `HarnessClock` and arm a 60,000 ms harness timer on the loop before serving, using `{ hcClock with swept := true }` (virtual wheel 0, same deterministic setup on both sides)' \
    'The fixture is not the `sc-http-lean` H1 codec; H1 codec/parser cost remains separate in `sc-http-lean` (#141/#142/#143)' \
    'Base serves both workloads through the general ticketed route; head selects the direct view automatically on the qualified single-owner `serveShared` shape'; do
    md7_require_text "performance 18.1 connection workloads" "$md7dir/p18-workloads.txt" "$phrase"
  done

  md7_para_flat "$perf18" 'For the server workloads, callgrind is enabled only' "$md7dir/p18-method.txt"
  for phrase in \
    'callgrind is enabled only for the client exchange (`callgrind_control -i on` before the client, `callgrind_control -i off` after it, then `callgrind_control --dump`)' \
    'the server only is measured' \
    'The `locks` column is the sum of the `pthread_mutex_lock` and `pthread_mutex_unlock` rows in `callgrind_annotate`' \
    'callgrind Ir and lock counts are deterministic and are the primary evidence'; do
    md7_require_text "performance 18.1 method" "$md7dir/p18-method.txt" "$phrase"
  done

  md7_para_flat "$perf18" 'Primary load snapshots' "$md7dir/p18-loads.txt"
  for phrase in \
    'Primary load snapshots (1/5/15-minute, before/after): echo base `10.58,12.88,12.14` / `11.02,12.93,12.16` and head `11.02,12.93,12.16` / `10.62,12.82,12.13`' \
    'h1 base `10.25,12.71,12.10` / `10.55,12.73,12.11` and head `10.55,12.73,12.11` / `9.94,12.57,12.06`'; do
    md7_require_text "performance 18.1 load snapshots" "$md7dir/p18-loads.txt" "$phrase"
  done

  md7_section "$perf18" '### 18.2 Callgrind: ordinary serveShared echo and H1-shaped fixture' "$md7dir/s18-2.md"
  md7_table_block "$md7dir/s18-2.md" '| workload | side | commit | Ir | locks |' "$md7dir/s18-2.rows"
  grep -Fxq 'workload|side|commit|Ir|locks' "$md7dir/s18-2.rows" ||
    then_failed "MD7 Then: performance 18.2 callgrind table header changed"
  tail -n +3 "$md7dir/s18-2.rows" >"$md7dir/s18-2.data"
  cat >"$md7dir/s18-2.expected" <<'EOF'
`ordinary-echo`|base|`b79cb0d`|54,131,056|4,158,154
`ordinary-echo`|head|`8b87d04`|40,920,003|2,051,235
`ordinary-h1`|base|`b79cb0d`|62,781,067|4,592,526
`ordinary-h1`|head|`8b87d04`|50,472,238|2,549,998
EOF
  md7_compare_rows18 "performance 18.2 ordinary callgrind table" "$md7dir/s18-2.data" "$md7dir/s18-2.expected"

  md7_table_block "$md7dir/s18-2.md" '| workload | side | `np_ctx_raw_register_t` | `np_ctx_raw_take_t` | `np_ctx_direct_` self Ir |' "$md7dir/s18-2-keys.rows"
  grep -Fxq 'workload|side|`np_ctx_raw_register_t`|`np_ctx_raw_take_t`|`np_ctx_direct_` self Ir' "$md7dir/s18-2-keys.rows" ||
    then_failed "MD7 Then: performance 18.2 key-count table header changed"
  tail -n +3 "$md7dir/s18-2-keys.rows" >"$md7dir/s18-2-keys.data"
  cat >"$md7dir/s18-2-keys.expected" <<'EOF'
`ordinary-echo`|base|222,111|190,000|n/a
`ordinary-echo`|head|n/a|n/a|702,004
`ordinary-h1`|base|222,111|190,000|n/a
`ordinary-h1`|head|n/a|n/a|702,004
EOF
  md7_compare_rows18 "performance 18.2 key-count table" "$md7dir/s18-2-keys.data" "$md7dir/s18-2-keys.expected"

  md7_para_flat "$perf18" 'Head against base: `ordinary-echo` Ir' "$md7dir/p18-2-delta.txt"
  for phrase in \
    'Head against base: `ordinary-echo` Ir −13,211,053 (−24.4%) and locks −2,106,919 (−50.7%)' \
    '`ordinary-h1` Ir −12,308,829 (−19.6%) and locks −2,042,528 (−44.5%)'; do
    md7_require_text "performance 18.2 head-against-base" "$md7dir/p18-2-delta.txt" "$phrase"
  done
  md7_para_flat "$perf18" 'The raw-registry entries report' "$md7dir/p18-2-keys-note.txt"
  md7_require_text "performance 18.2 key-count note" "$md7dir/p18-2-keys-note.txt" \
    'The raw-registry entries report `n/a` on head and the direct-leaf symbol-class sum is reported on head; these are different symbol classes, so the count is not a same-symbol delta'
  md7_para_flat "$perf18" '**Decision:** keep automatic direct delivery' "$md7dir/p18-2-decision.txt"
  for phrase in \
    '**Decision:** keep automatic direct delivery for ordinary `Runtime.serveShared` on the qualified single-owner shape' \
    'Callgrind shows the intended raw-registry and direct-wrapper work reduced and the direct slot table accounting for the raw leaves; no timing threshold or speedup ratio is asserted'; do
    md7_require_text "performance 18.2 decision" "$md7dir/p18-2-decision.txt" "$phrase"
  done

  md7_section "$perf18" '### 18.3 Paired same-host throughput, decision, residual and limits' "$md7dir/s18-3.md"
  md7_table_block "$md7dir/s18-3.md" '| cycle | order | base rps | head rps | head/base |' "$md7dir/s18-3.rows"
  grep -Fxq 'cycle|order|base rps|head rps|head/base' "$md7dir/s18-3.rows" ||
    then_failed "MD7 Then: performance 18.3 paired table header changed"
  tail -n +3 "$md7dir/s18-3.rows" >"$md7dir/s18-3.data"
  cat >"$md7dir/s18-3.expected" <<'EOF'
1|base head|44,865.18|48,839.57|1.0886
2|head base|46,645.27|48,803.82|1.0463
3|base head|46,467.11|42,217.96|0.9086
4|head base|47,544.34|46,792.38|0.9842
5|base head|46,967.32|47,629.03|1.0141
6|head base|47,165.81|48,516.84|1.0286
EOF
  md7_compare_rows18 "performance 18.3 paired table" "$md7dir/s18-3.data" "$md7dir/s18-3.expected"
  md7_para_flat "$perf18" 'Paired interleaved throughput is supporting evidence only:' "$md7dir/p18-3-paired.txt"
  for phrase in \
    'Paired interleaved throughput is supporting evidence only: 6 cycles, 1 connection × 5,000 rounds × 1,024 bytes' \
    'ordinary `serveShared` echo' \
    'base `b79cb0d` against head `8b87d04`' \
    'order alternating `base,head` / `head,base`' \
    'Load snapshot started at `10.19,12.57,12.06` and held at `10.19,12.57,12.06` through cycle 5, moving to `9.69,12.43,12.02` at cycle 6'; do
    md7_require_text "performance 18.3 paired passage" "$md7dir/p18-3-paired.txt" "$phrase"
  done
  md7_para_flat "$perf18" 'Head/base ratios are' "$md7dir/p18-3-ratios.txt"
  for phrase in \
    'Head/base ratios are 1.0886, 1.0463, 0.9086, 0.9842, 1.0141, 1.0286 (sorted 0.9086, 0.9842, 1.0141, 1.0286, 1.0463, 1.0886; median ~1.021; range 0.9086–1.0886)' \
    'The paired measurements ran on the clean commit `8b87d04`' \
    'the paired decision is `inconclusive; no throughput claim`; no timing threshold or ratio bound is asserted' \
    'Callgrind instruction and lock counts are the primary evidence'; do
    md7_require_text "performance 18.3 ratio/decision passage" "$md7dir/p18-3-ratios.txt" "$phrase"
  done
  md7_para_flat "$perf18" '**Limits and residuals.**' "$md7dir/p18-3-limits.txt"
  for phrase in \
    'The connection rows are local loopback only' \
    'the H1-shaped fixture is not the `sc-http-lean` codec (H1 codec/parser cost remains separate in `sc-http-lean`, #141/#142/#143)' \
    'Per-connection accept, `ServeBodySlot` and `OwnerStop` registration/commit remain on the general accounting path' \
    'direct `recvStallRaw` deadline expiry is not exercised by the contract' \
    '`Conn.setDelivery` is refused on a direct view' \
    '`directOpCounts` counts raw leaves only (`closeRaw` is uncounted; awaited `Conn.*` general-path calls are not counted)' \
    'Raw callgrind files, annotate output and `records.txt` were kept as external scratch evidence and are not committed under `bench/results/`'; do
    md7_require_text "performance 18.3 limits" "$md7dir/p18-3-limits.txt" "$phrase"
  done

  md7_section "$perf18" '### 18.4 Post-v0.25 CPU-time profile (perf cpu-clock)' "$md7dir/s18-4.md"
  md7_para_flat "$perf18" 'Software-event profile of the server only' "$md7dir/p18-4-profile.txt"
  for phrase in \
    'a perf 7.3.8 binary executed from a local scratch copy outside the checkout' \
    '(the Nix perf 7.3.8 wrapper store binary copied to the scratch path; if that store path is GC'"'"'d, a perf 7.x build is needed for a fresh profile)' \
    '`perf record -e cpu-clock -F 999` under `perf_event_paranoid=2`' \
    'user-space self-time symbols and no callgraph' \
    '`ordinary-echo` ran 1 connection × 100,000 rounds × 1,024 bytes; `ordinary-h1` ran 1 connection × 50,000 rounds × 1,024 bytes'; do
    md7_require_text "performance 18.4 profile passage" "$md7dir/p18-4-profile.txt" "$phrase"
  done
  md7_para_flat "$perf18" 'The four server executables' "$md7dir/p18-4-servers.txt"
  for phrase in \
    'The four server executables (the ordinary-echo base/head and ordinary-h1 base/head binaries named in the command block below)' \
    'were compiled from the same ordinary `serveShared` echo/H1 bodies embedded in the `MEASURE` `ordinary-echo`/`ordinary-h1` sources, against the base and head trees' \
    'using the same temporary-caller compile and link steps as `MEASURE`: in each tree, `lake build controls`, filter `controls.rsp` to drop the controls export, compile the generated source with `lake env lean --stdin -c`, and link with `lake env leanc -o` and `@rsp`'; do
    md7_require_text "performance 18.4 server-source note" "$md7dir/p18-4-servers.txt" "$phrase"
  done
  md7_para_flat "$perf18" 'The literal commands below materialize' "$md7dir/p18-4-creation.txt"
  md7_require_text "performance 18.4 creation introduction" "$md7dir/p18-4-creation.txt" \
    'The literal commands below materialize the two ordinary sources outside the repository and build the four executables from the base archive and the head checkout'
  local compile_line
  for compile_line in \
    'nix develop -c bash tests/machine-direct-connection-contract.sh SOURCE --workload ordinary-echo --side head --out /tmp/d254-echo.lean' \
    'nix develop -c bash tests/machine-direct-connection-contract.sh SOURCE --workload ordinary-h1 --side head --out /tmp/d254-h1.lean' \
    'build_d254_server() {' \
    '(cd "$tree" && lake build controls) || return 1' \
    '(cd "$tree" && grep -v "LeanIn/Exe/Controls\.c\.o\.export" .lake/build/bin/controls.rsp) >"$rsp" || return 1' \
    '(cd "$tree" && lake env lean --stdin -c "$cfile") <"$src" || return 1' \
    '(cd "$tree" && lake env leanc -o "$exe" "$cfile" "@$rsp") || return 1' \
    'build_d254_server /tmp/d254-base-v025 /tmp/d254-echo.lean /tmp/d254-echo-base' \
    'build_d254_server /tmp/d254-base-v025 /tmp/d254-h1.lean /tmp/d254-h1-base' \
    'build_d254_server . /tmp/d254-echo.lean /tmp/d254-echo-head' \
    'build_d254_server . /tmp/d254-h1.lean /tmp/d254-h1-head'; do
    md7_require_text "performance 18.4 creation command" "$perf18" "$compile_line"
  done
  md7_para_flat "$perf18" 'The Nix perf 7.3.8 wrapper binary' "$md7dir/p18-4-perf-copy.txt"
  md7_require_text "performance 18.4 perf copy note" "$md7dir/p18-4-perf-copy.txt" \
    'if the store path is GC'"'"'d, a perf 7.x build is needed for a fresh profile'
  md7_require_text "performance 18.4 perf copy step" "$perf18" \
    'cp /nix/store/qkg6ilbi5dvhyygm6hizg9hhy8yw3qwl-perf-linux-7.3.8/bin/perf /tmp/d254-perf-real'
  md7_require_text "performance 18.4 profile directory creation" "$perf18" \
    'mkdir -p /tmp/d254-r2-cpu-profile'
  awk 'index($0, "/tmp/d254-perf-real record -e cpu-clock -F 999 ") { print }' "$md7dir/s18-4.md" \
    >"$md7dir/s18-4.commands"
  local perf_cmd_count
  perf_cmd_count="$(wc -l <"$md7dir/s18-4.commands" | tr -d ' ')"
  [ "$perf_cmd_count" -eq 4 ] ||
    then_failed "MD7 Then: performance 18.4 must record 4 exact perf invocations" \
      "command_count=$perf_cmd_count"
  cat >"$md7dir/s18-4.commands.expected" <<'EOF'
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/echo-base.perf.data -- /tmp/d254-echo-base /tmp/d254-r2-cpu-profile/echo-base.port 1 100000 1024 base
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/echo-head.perf.data -- /tmp/d254-echo-head /tmp/d254-r2-cpu-profile/echo-head.port 1 100000 1024 head
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/h1-base.perf.data -- /tmp/d254-h1-base /tmp/d254-r2-cpu-profile/h1-base.port 1 50000 1024 base
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/h1-head.perf.data -- /tmp/d254-h1-head /tmp/d254-r2-cpu-profile/h1-head.port 1 50000 1024 head
EOF
  diff -u "$md7dir/s18-4.commands.expected" "$md7dir/s18-4.commands" >"$tmp/md7.diff" ||
    then_failed "MD7 Then: performance 18.4 perf invocations changed" "$(head -n 20 "$tmp/md7.diff")"
  md7_table_block "$md7dir/s18-4.md" '| workload | side | samples | event count (approx., ns) | load before/after |' "$md7dir/s18-4.rows"
  grep -Fxq 'workload|side|samples|event count (approx., ns)|load before/after' "$md7dir/s18-4.rows" ||
    then_failed "MD7 Then: performance 18.4 perf table header changed"
  tail -n +3 "$md7dir/s18-4.rows" >"$md7dir/s18-4.data"
  cat >"$md7dir/s18-4.expected" <<'EOF'
`ordinary-echo`|base|1,016 (header 1K)|1,017,017,016|`21.51,15.37,13.14` / `21.31,15.43,13.17`
`ordinary-echo`|head|953|953,953,953|`21.31,15.43,13.17` / `21.31,15.43,13.17`
`ordinary-h1`|base|556|556,556,556|`20.32,15.32,13.15` / `20.32,15.32,13.15`
`ordinary-h1`|head|518|518,518,518|`20.32,15.32,13.15` / `20.38,15.42,13.19`
EOF
  md7_compare_rows18 "performance 18.4 perf table" "$md7dir/s18-4.data" "$md7dir/s18-4.expected"
  md7_para_flat "$perf18" 'A `python3` echo-protocol client' "$md7dir/p18-4-client.txt"
  for phrase in \
    'A `python3` echo-protocol client ran against the announced port of each server' \
    '`perf report -i <data> --stdio --no-children --percent-limit 0.5 --sort symbol`'; do
    md7_require_text "performance 18.4 client report note" "$md7dir/p18-4-client.txt" "$phrase"
  done
  md7_para_flat "$perf18" '63,063,063' "$md7dir/p18-4-delta.txt"
  md7_require_text "performance 18.4 head-against-base" "$md7dir/p18-4-delta.txt" \
    '`ordinary-echo` −63,063,063 ns (−6.2%); `ordinary-h1` −38,038,038 ns (−6.8%)'
  md7_para_flat "$perf18" 'Top user-space self-time symbol changes' "$md7dir/p18-4-symbols.txt"
  for phrase in \
    '`pthread_mutex_lock` 1.57% → head 1.26%' \
    '`lean_dec_ref_cold` 4.33% → 5.25%' \
    '`lp_leanin_LeanIn_Runtime_Io_CarrierLoop_driveOnce` 2.17% → 1.99%' \
    '`lean_alloc_small_object_core` 4.72% → 2.94%' \
    '`ordinary-h1` base `pthread_mutex_lock` 2.34% → head 1.35%' \
    '`lean_dec_ref_cold` 7.73% → 5.02%' \
    '`driveOnce` 1.98% → 2.12%' \
    '`lean_alloc_small_object_core` 5.04% → 4.44%' \
    'The host was heavily loaded (load ~20–21), the samples are coarse single readings, and these are not paired ratios; callgrind counts above are the primary evidence and no timing threshold is asserted'; do
    md7_require_text "performance 18.4 symbol passage" "$md7dir/p18-4-symbols.txt" "$phrase"
  done

  md7_section "$perf18" '### 18.5 Pinned-body-await S2 profile, disposition and commands' "$md7dir/s18-5.md"
  md7_para_flat "$perf18" 'The pinned-body-await workload is on the head tree' "$md7dir/p18-5-profile.txt"
  for phrase in \
    'The pinned-body-await workload is on the head tree (`8b87d04`) only' \
    '1 connection, 16-byte payload' \
    'callgrind enabled for the client phase (server only)' \
    '`PinnedConn.recvAsync`/`sendAsync` through `Async.awaitOp`' \
    'Rounds 100 against rounds 200'; do
    md7_require_text "performance 18.5 profile passage" "$md7dir/p18-5-profile.txt" "$phrase"
  done
  md7_table_block "$md7dir/s18-5.md" '| rounds | total Ir | pthread mutex lock-sum |' "$md7dir/s18-5.rows"
  grep -Fxq 'rounds|total Ir|pthread mutex lock-sum' "$md7dir/s18-5.rows" ||
    then_failed "MD7 Then: performance 18.5 rounds table header changed"
  tail -n +3 "$md7dir/s18-5.rows" >"$md7dir/s18-5.data"
  cat >"$md7dir/s18-5.expected" <<'EOF'
100|21,724,455|782,440
200|43,431,344|1,574,800
EOF
  md7_compare_rows18 "performance 18.5 rounds table" "$md7dir/s18-5.data" "$md7dir/s18-5.expected"
  md7_para_flat "$perf18" 'Delta per 100 rounds:' "$md7dir/p18-5-delta.txt"
  for phrase in \
    'Delta per 100 rounds: 21,706,889 Ir / 792,360 lock-sum = 217,068.89 Ir/round' \
    '2 awaits per round = 108,534.44 Ir/await' \
    '7,923.6 lock-sum calls/round'; do
    md7_require_text "performance 18.5 delta passage" "$md7dir/p18-5-delta.txt" "$phrase"
  done
  md7_table_block "$md7dir/s18-5.md" '| symbol | self Ir / 100 rounds | per round | per await |' "$md7dir/s18-5-symbols.rows"
  grep -Fxq 'symbol|self Ir / 100 rounds|per round|per await' "$md7dir/s18-5-symbols.rows" ||
    then_failed "MD7 Then: performance 18.5 symbol table header changed"
  tail -n +3 "$md7dir/s18-5-symbols.rows" >"$md7dir/s18-5-symbols.data"
  cat >"$md7dir/s18-5-symbols.expected" <<'EOF'
`PinnedConn.pinnedAwaitOp`|38,400|384|192
`PinnedConn.commitCallerItem`|13,400|134|67
`OwnerStop.commit`|18,400|184|92
`OwnerStop.register`|14,800|148|74
`OwnerStop.identifies`|14,600|146|73
EOF
  md7_compare_rows18 "performance 18.5 symbol table" "$md7dir/s18-5-symbols.data" "$md7dir/s18-5-symbols.expected"
  md7_para_flat "$perf18" 'Their sum is 99,600' "$md7dir/p18-5-sum.txt"
  md7_require_text "performance 18.5 symbol sum" "$md7dir/p18-5-sum.txt" \
    'Their sum is 99,600 self-Ir/100 rounds = 996/round = 498/await, approximately 0.46% of the per-await total Ir'
  md7_para_flat "$perf18" '**Disposition:**' "$md7dir/p18-5-disposition.txt"
  for phrase in \
    '**Disposition:** non-material after the ordinary direct-path work' \
    '#232 S2 remains deferred/closed as a separate implementation item' \
    'no second await fast path was added' \
    '`LeanIn/Async.lean` and `LeanIn/Exe/DefuncEcho.lean` are unchanged' \
    '#232 remains the tracking issue and no separate implementation item is opened'; do
    md7_require_text "performance 18.5 disposition" "$md7dir/p18-5-disposition.txt" "$phrase"
  done
  md7_para_flat "$perf18" '**Limits.** Local loopback only' "$md7dir/p18-5-limits.txt"
  for phrase in \
    'Local loopback only' \
    'callgrind annotate labels are proxy labels for the owner-origin commit and owner-stop work' \
    'no timing threshold or ratio bound is asserted'; do
    md7_require_text "performance 18.5 limits" "$md7dir/p18-5-limits.txt" "$phrase"
  done
  awk '/^nix develop -c bash tests\/machine-direct-connection-contract\.sh MEASURE / { print }' \
    "$perf18" >"$md7dir/commands18.txt"
  local cmd18_count
  cmd18_count="$(wc -l <"$md7dir/commands18.txt" | tr -d ' ')"
  [ "$cmd18_count" -eq 7 ] ||
    then_failed "MD7 Then: performance 18.5 must record 7 exact MEASURE invocations" \
      "command_count=$cmd18_count"
  cat >"$md7dir/commands18.expected" <<'EOF'
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-echo --side base --tree /tmp/d254-base-v025 --commit b79cb0d482c651a50b30d4999c8f9fa90b429cb0 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-echo --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-h1 --side base --tree /tmp/d254-base-v025 --commit b79cb0d482c651a50b30d4999c8f9fa90b429cb0 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-h1 --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload paired-ordinary --tree . --base-tree /tmp/d254-base-v025 --commit b79cb0d482c651a50b30d4999c8f9fa90b429cb0 --out /tmp/d254-r2-paired --conns 1 --rounds 5000 --payload 1024 --cycles 6
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload pinned-await --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-s2 --conns 1 --rounds 100 --payload 16
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload pinned-await --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-s2 --conns 1 --rounds 200 --payload 16
EOF
  diff -u "$md7dir/commands18.expected" "$md7dir/commands18.txt" >"$tmp/md7.diff" ||
    then_failed "MD7 Then: performance 18.5 MEASURE invocations are absent or changed" \
      "$(head -n 20 "$tmp/md7.diff")"
  md7_para_flat "$perf18" 'The CPU-time profile is recorded in §18.4' "$md7dir/p18-5-profile-note.txt"
  md7_require_text "performance 18.5 CPU-time profile note" "$md7dir/p18-5-profile-note.txt" \
    '§18.4 as the software-event `perf record -e cpu-clock -F 999` instrument over the same server workloads for 100,000 (`ordinary-echo`) and 50,000 (`ordinary-h1`) rounds with a 1,024-byte payload'

  # docs/PERFORMANCE.md §19 L256 lock/executor hot-path record: heading and subsection order/structure.
  awk '/^## 19\. / { f = 1 } f && /^## / && !/^## 19\. / { exit } f { print }' \
    "$perf" >"$md7dir/perf19.md"
  local perf19="$md7dir/perf19.md"
  for phrase in \
    '## 19. Lock/executor hot-path owner-direct and fallback fast paths (measured on 14a0ea4)' \
    '### 19.1 Provenance, workload and method' \
    '### 19.2 Callgrind: instruction and lock-call totals' \
    '### 19.3 Callgrind: inclusive hot-symbol callchains' \
    '### 19.4 CPU-time profile delta' \
    '### 19.5 Paired throughput, wake-elision reversal and final sanity' \
    '### 19.6 Decision, residuals and limits' \
    '### 19.7 Exact invocations and raw records'; do
    md7_require_text "performance §19 heading/subsection" "$perf19" "$phrase"
  done
  md7_require_text "performance §19 measured base commit" "$perf19" \
    'c4373a601aeeeda8db413209c01520cfdc202e79'
  md7_require_text "performance §19 measured final commit" "$perf19" \
    '14a0ea4db97f4f99762118013ded8914520e82e8'

  printf 'MD7 Then holds - docs/interface io rows and direct/VM contracts, async-guide/spec/07 surfaces, cancellation scoped wording, PERFORMANCE §1-§22 structure, §17 and §18 metadata/tables/invocations/decision/limits, §19 heading/subsection order and §20/§21/§22 heading/order pinned by text identity\n'
}

# ---------------------------------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------------------------------
case "$selector" in
  MD1) run_md1 ;;
  MD2) run_md2 ;;
  MD3) run_md3 ;;
  MD4) run_md4 ;;
  MD5) run_md5 ;;
  MD6) run_md6 ;;
  MD7) run_md7 ;;
  MD8) run_md8 ;;
  MD9) run_md9 ;;
  MEASURE) measure_main "$@" ;;
  SOURCE) source_main "$@" ;;
esac

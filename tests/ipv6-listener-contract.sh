#!/usr/bin/env bash
#
# IPv6 listener contract. See tests/ipv6-listener-contract.md.
#
# The actor is a temporary Lean consumer executable built and linked by this fixture in a temporary Lake
# project that requires the tree the fixture sits in. It drives the public `Runtime.Listener.bind`,
# `Runtime.Listener.sockName`, `Runtime.Listener.accept`, `Runtime.Conn.recv`/`Runtime.Conn.send`, and
# `Runtime.peerAddr` operations. Local Python clients are the peers: IL1 uses an AF_INET6 client, IL2 an
# AF_INET6 and an AF_INET client on one wildcard listener, IL3 an AF_INET client on mapped loopback.
#
# A bind refusal, a non-timeout connection or echo failure, or a missing or mismatched record is a record
# the scenario's own Then rejects (exit 1). A failed build, a temporary project that cannot be created,
# an absent python3, a fixture error, a socket timeout, a driver that never signals readiness or does not
# exit normally, or a watchdog expiry is a setup error (exit 2). The watchdog bounds a hang; it is not an
# assertion.
#
# Usage, from the repository root:
#   nix develop -c bash tests/ipv6-listener-contract.sh IL1
#   nix develop -c bash tests/ipv6-listener-contract.sh IL2
#   nix develop -c bash tests/ipv6-listener-contract.sh IL3
#
# Exit status: 0 the scenario's Then and its controls hold; 1 the Then does not hold; 2 a setup error.

set -uo pipefail

readonly scenario="${1:-}"
case "$scenario" in
  IL1|IL2|IL3) : ;;
  *)
    printf 'usage: %s IL1|IL2|IL3\n' "${BASH_SOURCE[0]}" >&2
    exit 2
    ;;
esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf '%s: SETUP ERROR: cannot resolve the repository root\n' "$scenario" >&2
  exit 2
}
cd "$repo_root" || {
  printf '%s: SETUP ERROR: cannot enter %s\n' "$scenario" "$repo_root" >&2
  exit 2
}

readonly watchdog_seconds="${LEANIN_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_BUILD_WATCHDOG:-1800}"
readonly readiness_seconds="${LEANIN_READINESS:-12}"
readonly grace_seconds="${LEANIN_ECHO_GRACE:-20}"

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  [ "$#" -gt 1 ] && printf '  %s\n' "$2" >&2
  exit 2
}

then_fail() {
  printf '%s: THEN FAILED: %s\n' "$scenario" "$1" >&2
  exit 1
}

tmp="$(mktemp -d)" || {
  printf '%s: SETUP ERROR: cannot create a temporary directory\n' "$scenario" >&2
  exit 2
}
driver_pid=""
cleanup() {
  if [ -n "${driver_pid:-}" ] && kill -0 "$driver_pid" 2>/dev/null; then
    kill "$driver_pid" 2>/dev/null || true
  fi
  if [ -n "${driver_pid:-}" ]; then
    wait "$driver_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

command -v python3 >/dev/null 2>&1 || setup_error "python3 is not on PATH"

case "$scenario" in
  IL1) payload_a="ipv6-listener-il1-echo"; payload_b="" ;;
  IL2) payload_a="il2-alpha-dual-stack"; payload_b="il2-beta-mapped" ;;
  IL3) payload_a="il3-mapped-peer-echo"; payload_b="" ;;
esac

# ---- the temporary consumer executable ----------------------------------------------------------

project="$tmp/ipv6-listener-build"
mkdir -p "$project" || setup_error "cannot create the temporary project directory in $tmp"
driver="$project/Ipv6Listener.lean"
lakefile="$project/lakefile.lean"
exe="$project/.lake/build/bin/ipv6Listener"
build_log="$tmp/driver-build.log"

cat >"$lakefile" <<LAKE
import Lake
open Lake DSL

package ipv6ListenerTemporary where

require leanin from "$repo_root"

lean_exe ipv6Listener where
  root := \`Ipv6Listener
  moreLinkArgs := #["-L", "$repo_root/.lake/build/lib", "-lnetuv", "-luv"]
LAKE

case "$scenario" in
  IL1)
    cat >"$driver" <<'LEAN'
module

import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Async

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def segments (a : Std.Net.IPv6Addr) : String :=
  let s := a.segments.toArray
  s!"{s[0]!},{s[1]!},{s[2]!},{s[3]!},{s[4]!},{s[5]!},{s[6]!},{s[7]!}"

private partial def drain (hooks : Runtime.Hooks) (c : Runtime.Conn) (acc : ByteArray) :
    Task.EAsync IO.Error ByteArray := do
  match ← Runtime.Conn.recv c hooks with
  | none => pure acc
  | some chunk => drain hooks c (acc ++ chunk)

private def serveOne (hooks : Runtime.Hooks) (l : Runtime.Listener) : Task.EAsync IO.Error Nat := do
  let c ← Runtime.Listener.accept l hooks
  let peer ← monadLift (Runtime.peerAddr c)
  match peer with
  | some (.v4 a) =>
    let o := a.addr.octets.toArray
    monadLift (say s!"il1|peer|outcome=ok|family=v4|segments={o[0]!},{o[1]!},{o[2]!},{o[3]!}|port={a.port}")
  | some (.v6 a) =>
    monadLift (say s!"il1|peer|outcome=ok|family=v6|segments={segments a.addr}|port={a.port}")
  | none => monadLift (say "il1|peer|outcome=none")
  let received ← drain hooks c ByteArray.empty
  Runtime.Conn.send c hooks received
  Runtime.Conn.shutdown c hooks
  pure received.size

public def main : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let bound ←
    try
      let l ← Runtime.Listener.bind
        (.v6 ⟨Std.Net.IPv6Addr.ofParts 0 0 0 0 0 0 0 1, 0⟩)
      pure (some l)
    catch err => do
      say s!"il1|bind|outcome=refused|error={err}"
      pure none
  match bound with
  | none =>
    say "il1|ready|outcome=ok"
    pure ()
  | some l =>
    let name? ←
      try
        pure (some (← Runtime.Listener.sockName l))
      catch err => do
        say s!"il1|sockName|outcome=error|error={err}"
        pure none
    match name? with
    | none =>
      say "il1|ready|outcome=ok"
      pure ()
    | some (.v4 a) =>
      say s!"il1|sockName|outcome=ok|family=v4|segments=-|port={a.port}"
      say "il1|ready|outcome=ok"
    | some (.v6 a) =>
      say s!"il1|sockName|outcome=ok|family=v6|segments={segments a.addr}|port={a.port}"
      say "il1|ready|outcome=ok"
      let outcome ← Runtime.run e (serveOne hooks l)
      match outcome with
      | .ok n => say s!"il1|echo|outcome=ok|accepted=1|bytes={n}"
      | .error err => say s!"il1|echo|outcome=error|error={err}"
  Runtime.Io.stop
  return 0
LEAN
    ;;
  IL2)
    cat >"$driver" <<'LEAN'
module

import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Async

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def segments (a : Std.Net.IPv6Addr) : String :=
  let s := a.segments.toArray
  s!"{s[0]!},{s[1]!},{s[2]!},{s[3]!},{s[4]!},{s[5]!},{s[6]!},{s[7]!}"

private def wildcard : Std.Net.SocketAddress :=
  .v6 ⟨Std.Net.IPv6Addr.ofParts 0 0 0 0 0 0 0 0, 0⟩

private partial def drain (hooks : Runtime.Hooks) (c : Runtime.Conn) (acc : ByteArray) :
    Task.EAsync IO.Error ByteArray := do
  match ← Runtime.Conn.recv c hooks with
  | none => pure acc
  | some chunk => drain hooks c (acc ++ chunk)

private def echoOne (hooks : Runtime.Hooks) (l : Runtime.Listener) : Task.EAsync IO.Error Nat := do
  let c ← Runtime.Listener.accept l hooks
  let received ← drain hooks c ByteArray.empty
  Runtime.Conn.send c hooks received
  Runtime.Conn.shutdown c hooks
  pure received.size

private def echoTwo (hooks : Runtime.Hooks) (l : Runtime.Listener) : Task.EAsync IO.Error (Nat × Nat) := do
  let first ← echoOne hooks l
  let second ← echoOne hooks l
  pure (first, second)

public def main : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let default ←
    try
      let l ← Runtime.Listener.bind wildcard
      pure (some l)
    catch err => do
      say s!"il2|default|outcome=refused|error={err}"
      pure none
  match default with
  | none => pure ()
  | some l =>
    let name? ←
      try
        pure (some (← Runtime.Listener.sockName l))
      catch err => do
        say s!"il2|default|outcome=bound|family=error|segments=-|port=0|error={err}"
        pure none
    match name? with
    | none => pure ()
    | some (.v4 a) =>
      say s!"il2|default|outcome=bound|family=v4|segments=-|port={a.port}"
    | some (.v6 a) =>
      say s!"il2|default|outcome=bound|family=v6|segments={segments a.addr}|port={a.port}"
  let explicit ←
    try
      let l ← Runtime.Listener.bind wildcard (dualStack := true)
      pure (some l)
    catch err => do
      say s!"il2|explicit|outcome=refused|error={err}"
      pure none
  match explicit with
  | none =>
    say "il2|ready|outcome=ok"
    pure ()
  | some l =>
    let name? ←
      try
        pure (some (← Runtime.Listener.sockName l))
      catch err => do
        say s!"il2|explicit|outcome=bound|family=error|segments=-|port=0|error={err}"
        pure none
    match name? with
    | none =>
      say "il2|ready|outcome=ok"
      pure ()
    | some (.v4 a) =>
      say s!"il2|explicit|outcome=bound|family=v4|segments=-|port={a.port}"
      say "il2|ready|outcome=ok"
    | some (.v6 a) =>
      say s!"il2|explicit|outcome=bound|family=v6|segments={segments a.addr}|port={a.port}"
      say "il2|ready|outcome=ok"
      let outcome ← Runtime.run e (echoTwo hooks l)
      match outcome with
      | .ok (first, second) => say s!"il2|explicitEcho|outcome=ok|accepted=2|sizes={first},{second}"
      | .error err => say s!"il2|explicitEcho|outcome=error|error={err}"
  Runtime.Io.stop
  return 0
LEAN
    ;;
  IL3)
    cat >"$driver" <<'LEAN'
module

import LeanIn.Runtime.Basic
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Async

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def segments (a : Std.Net.IPv6Addr) : String :=
  let s := a.segments.toArray
  s!"{s[0]!},{s[1]!},{s[2]!},{s[3]!},{s[4]!},{s[5]!},{s[6]!},{s[7]!}"

private def mappedLoopback : Std.Net.SocketAddress :=
  .v6 ⟨Std.Net.IPv6Addr.ofParts 0 0 0 0 0 65535 32512 1, 0⟩

private partial def drain (hooks : Runtime.Hooks) (c : Runtime.Conn) (acc : ByteArray) :
    Task.EAsync IO.Error ByteArray := do
  match ← Runtime.Conn.recv c hooks with
  | none => pure acc
  | some chunk => drain hooks c (acc ++ chunk)

private def serveOne (hooks : Runtime.Hooks) (l : Runtime.Listener) : Task.EAsync IO.Error Nat := do
  let c ← Runtime.Listener.accept l hooks
  let peer ← monadLift (Runtime.peerAddr c)
  match peer with
  | some (.v4 a) =>
    let o := a.addr.octets.toArray
    monadLift (say s!"il3|peer|outcome=ok|family=v4|segments={o[0]!},{o[1]!},{o[2]!},{o[3]!}|port={a.port}")
  | some (.v6 a) =>
    monadLift (say s!"il3|peer|outcome=ok|family=v6|segments={segments a.addr}|port={a.port}")
  | none => monadLift (say "il3|peer|outcome=none")
  let received ← drain hooks c ByteArray.empty
  Runtime.Conn.send c hooks received
  Runtime.Conn.shutdown c hooks
  pure received.size

public def main : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let bound ←
    try
      let l ← Runtime.Listener.bind mappedLoopback
      pure (some l)
    catch err => do
      say s!"il3|bind|outcome=refused|error={err}"
      pure none
  match bound with
  | none =>
    say "il3|ready|outcome=ok"
    pure ()
  | some l =>
    let name? ←
      try
        pure (some (← Runtime.Listener.sockName l))
      catch err => do
        say s!"il3|sockName|outcome=error|error={err}"
        pure none
    match name? with
    | none =>
      say "il3|ready|outcome=ok"
      pure ()
    | some (.v4 a) =>
      say s!"il3|sockName|outcome=ok|family=v4|segments=-|port={a.port}"
      say "il3|ready|outcome=ok"
    | some (.v6 a) =>
      say s!"il3|sockName|outcome=ok|family=v6|segments={segments a.addr}|port={a.port}"
      say "il3|ready|outcome=ok"
      let outcome ← Runtime.run e (serveOne hooks l)
      match outcome with
      | .ok n => say s!"il3|echo|outcome=ok|accepted=1|bytes={n}"
      | .error err => say s!"il3|echo|outcome=error|error={err}"
  Runtime.Io.stop
  return 0
LEAN
    ;;
esac

cp "$repo_root/lean-toolchain" "$project/lean-toolchain" ||
  setup_error "cannot pin the temporary project to the repository toolchain"

(cd "$project" && timeout "$build_watchdog" lake build ipv6Listener) >"$build_log" 2>&1
build_status=$?
if [ "$build_status" -eq 124 ]; then
  setup_error "the temporary driver build exceeded ${build_watchdog}s" "$(tail -n 20 "$build_log")"
fi
if [ "$build_status" -ne 0 ]; then
  setup_error "the temporary driver did not build" "$(tail -n 20 "$build_log")"
fi
[ -x "$exe" ] || setup_error "the temporary native driver is absent" "$exe"

# ---- the scenario -------------------------------------------------------------------------------

driver_log="$tmp/driver.log"
client_log="$tmp/client.log"
assertion_out="$tmp/assertion.out"
: >"$driver_log"

timeout "$watchdog_seconds" "$exe" >"$driver_log" 2>&1 &
driver_pid=$!

ready_now() {
  case "$scenario" in
    IL1) grep -q '^il1|ready|' "$driver_log" ;;
    IL2) grep -q '^il2|ready|' "$driver_log" ;;
    IL3) grep -q '^il3|ready|' "$driver_log" ;;
  esac
}

ready=0
for _ in $(seq 1 $((readiness_seconds * 50))); do
  if ready_now; then
    ready=1
    break
  fi
  if ! kill -0 "$driver_pid" 2>/dev/null; then
    break
  fi
  sleep 0.02
done
# Readiness is the driver's own marker that it finished recording its bind outcomes and is serving, or has
# finished when a bind was refused. A refusal stays a record the Then evaluates: only the absence of the
# marker means the fixture never reached the scenario, which is a setup error, not a scenario outcome.
if [ "$ready" -ne 1 ]; then
  if kill -0 "$driver_pid" 2>/dev/null; then
    setup_error "the temporary driver did not signal readiness" "$(tail -n 20 "$driver_log")"
  fi
  wait "$driver_pid"
  driver_status=$?
  driver_pid=""
  if [ "$driver_status" -eq 124 ]; then
    setup_error "the temporary driver exceeded ${watchdog_seconds}s before signalling readiness" \
      "$(tail -n 20 "$driver_log")"
  fi
  setup_error "the temporary driver exited $driver_status before signalling readiness" \
    "$(tail -n 20 "$driver_log")"
fi

timeout "$watchdog_seconds" python3 - "$scenario" "$driver_log" "$payload_a" "$payload_b" \
  >"$client_log" 2>&1 <<'PY'
import socket
import sys


def fail_fixture(message):
    print("client-fixture-error: %s" % message)
    sys.exit(2)


if len(sys.argv) < 5:
    fail_fixture("expected mode, driver log, and two payloads")
mode = sys.argv[1]
driver_log = sys.argv[2]
payload_a = sys.argv[3].encode("utf-8")
payload_b = sys.argv[4].encode("utf-8")


def records(path):
    rows = []
    with open(path, "r", errors="replace") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            if not line:
                continue
            parts = line.split("|")
            if len(parts) < 2:
                continue
            fields = {}
            for token in parts[2:]:
                if "=" in token:
                    key, value = token.split("=", 1)
                    fields[key] = value
            rows.append((parts[0], parts[1], fields, line))
    return rows


def field_int(fields, key):
    try:
        return int(fields[key])
    except (KeyError, ValueError):
        return None


def read_all(sock):
    chunks = []
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            return b"".join(chunks)
        chunks.append(chunk)


def exchange(family, address, port, payload):
    sock = socket.socket(family, socket.SOCK_STREAM)
    sock.settimeout(30)
    try:
        sock.connect((address, port))
        sock.sendall(payload)
        sock.shutdown(socket.SHUT_WR)
        return read_all(sock)
    finally:
        sock.close()


def exchange_with_source(port, payload):
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(30)
    try:
        sock.bind(("127.0.0.1", 0))
        source_port = sock.getsockname()[1]
        sock.connect(("127.0.0.1", port))
        sock.sendall(payload)
        sock.shutdown(socket.SHUT_WR)
        return source_port, read_all(sock)
    finally:
        sock.close()


def exchange_from_v6(port, payload):
    sock = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    sock.settimeout(30)
    try:
        sock.bind(("::1", 0))
        source_port = sock.getsockname()[1]
        sock.connect(("::1", port))
        sock.sendall(payload)
        sock.shutdown(socket.SHUT_WR)
        return source_port, read_all(sock)
    finally:
        sock.close()


def emit_ok(mode_name, **fields):
    parts = ["client", mode_name, "outcome=ok"]
    parts.extend("%s=%s" % (key, value) for key, value in fields.items())
    print("|".join(parts), flush=True)


def emit_error(mode_name, error, ident=None):
    line = "client|%s|outcome=error" % mode_name
    if ident is not None:
        line += "|id=%s" % ident
    line += "|error=%r" % (error,)
    print(line, flush=True)


def emit_skipped(mode_name, reason):
    print("client|%s|outcome=skipped|reason=%s" % (mode_name, reason), flush=True)


def run_il1():
    port = None
    for tag, stage, fields, _line in records(driver_log):
        if (tag == "il1" and stage == "sockName" and fields.get("outcome") == "ok"
                and fields.get("family") == "v6"
                and fields.get("segments") == "0,0,0,0,0,0,0,1"):
            port = field_int(fields, "port")
    if port is None:
        emit_skipped("il1", "no-ipv6-loopback-listener")
        return
    try:
        source_port, data = exchange_from_v6(port, payload_a)
    except socket.timeout as error:
        fail_fixture("the IPv6 loopback exchange timed out: %r" % (error,))
    except OSError as error:
        emit_error("il1", error)
        return
    emit_ok("il1", src_port=source_port, dst_family="AF_INET6", dst_addr="::1", dst_port=port,
            sent_hex=payload_a.hex(), recv_hex=data.hex())


def run_il2():
    port = None
    for tag, stage, fields, _line in records(driver_log):
        if tag == "il2" and stage == "explicit" and fields.get("outcome") == "bound":
            segments = fields.get("segments", "").split(",")
            if (fields.get("family") == "v6" and len(segments) == 8
                    and all(segment == "0" for segment in segments)):
                port = field_int(fields, "port")
    if port is None:
        emit_skipped("il2", "no-explicit-wildcard-listener")
        return
    for ident, family, family_name, address, payload in (
        ("A", socket.AF_INET6, "AF_INET6", "::1", payload_a),
        ("B", socket.AF_INET, "AF_INET", "127.0.0.1", payload_b),
    ):
        try:
            data = exchange(family, address, port, payload)
        except socket.timeout as error:
            fail_fixture("client %s exchange timed out: %r" % (ident, error))
        except OSError as error:
            emit_error("il2", error, ident)
            continue
        emit_ok("il2", id=ident, dst_family=family_name, dst_addr=address, dst_port=port,
                sent_hex=payload.hex(), recv_hex=data.hex())


def run_il3():
    port = None
    for tag, stage, fields, _line in records(driver_log):
        if (tag == "il3" and stage == "sockName" and fields.get("outcome") == "ok"
                and fields.get("family") == "v6"
                and fields.get("segments") == "0,0,0,0,0,65535,32512,1"):
            port = field_int(fields, "port")
    if port is None:
        emit_skipped("il3", "no-mapped-loopback-listener")
        return
    try:
        source_port, data = exchange_with_source(port, payload_a)
    except socket.timeout as error:
        fail_fixture("the IPv4 loopback exchange timed out: %r" % (error,))
    except OSError as error:
        emit_error("il3", error)
        return
    emit_ok("il3", src_port=source_port, dst_family="AF_INET", dst_addr="127.0.0.1",
            dst_port=port, sent_hex=payload_a.hex(), recv_hex=data.hex())


try:
    if mode == "IL1":
        run_il1()
    elif mode == "IL2":
        run_il2()
    elif mode == "IL3":
        run_il3()
    else:
        fail_fixture("unknown mode %r" % mode)
except SystemExit:
    raise
except Exception as error:  # a fixture defect, not a scenario observation
    fail_fixture("unexpected exception: %r" % (error,))
PY
client_status=$?
if [ "$client_status" -eq 124 ]; then
  setup_error "the loopback client fixture exceeded ${watchdog_seconds}s" "$(tail -n 20 "$client_log")"
fi
if [ "$client_status" -ne 0 ]; then
  setup_error "the loopback client fixture failed (exit $client_status)" "$(tail -n 20 "$client_log")"
fi

# The driver must finish normally after serving the exchange. A driver still running after the grace window
# is hung: that is a watchdog/setup failure, never a success the fixture kills on its behalf.
exited=0
for _ in $(seq 1 $((grace_seconds * 50))); do
  if ! kill -0 "$driver_pid" 2>/dev/null; then
    exited=1
    break
  fi
  sleep 0.02
done
if [ "$exited" -ne 1 ]; then
  setup_error "the temporary driver was still running after the exchange" "$(tail -n 20 "$driver_log")"
fi
wait "$driver_pid"
driver_status=$?
driver_pid=""
if [ "$driver_status" -eq 124 ]; then
  setup_error "the temporary driver exceeded ${watchdog_seconds}s" "$(tail -n 20 "$driver_log")"
fi
if [ "$driver_status" -ne 0 ]; then
  setup_error "the temporary driver exited $driver_status after its records" "$(tail -n 20 "$driver_log")"
fi

timeout "$watchdog_seconds" python3 - "$scenario" "$driver_log" "$client_log" "$payload_a" "$payload_b" \
  >"$assertion_out" 2>&1 <<'PY'
import sys


def fail(message):
    print("fail: " + message)
    sys.exit(1)


def ok(message):
    print("ok: " + message)
    sys.exit(0)


def parse(path):
    rows = []
    with open(path, "r", errors="replace") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            if not line:
                continue
            parts = line.split("|")
            if len(parts) < 2:
                continue
            fields = {}
            for token in parts[2:]:
                if "=" in token:
                    key, value = token.split("=", 1)
                    fields[key] = value
            rows.append((parts[0], parts[1], fields, line))
    return rows


def need_int(fields, key, where):
    try:
        return int(fields[key])
    except (KeyError, ValueError):
        fail("%s does not carry an integer %s: %r" % (where, key, fields.get(key)))


def need_hex(fields, key, where):
    value = fields.get(key)
    if value is None:
        fail("%s does not carry %s" % (where, key))
    try:
        return bytes.fromhex(value)
    except ValueError:
        fail("%s carries a non-hex %s: %r" % (where, key, value))


def require_client(fields, where, expected_family, expected_addr, expected_port):
    if fields.get("outcome") != "ok":
        fail("%s did not complete its echo: %s"
             % (where, fields.get("error") or fields.get("reason") or fields))
    if fields.get("dst_family") != expected_family:
        fail("%s connected with %r, expected %s"
             % (where, fields.get("dst_family"), expected_family))
    if fields.get("dst_addr") != expected_addr:
        fail("%s connected to %r, expected %s"
             % (where, fields.get("dst_addr"), expected_addr))
    if need_int(fields, "dst_port", where) != expected_port:
        fail("%s connected to port %r, expected the returned port %d"
             % (where, fields.get("dst_port"), expected_port))


def require_echo(fields, where, payload):
    sent = need_hex(fields, "sent_hex", where)
    received = need_hex(fields, "recv_hex", where)
    if sent != payload:
        fail("%s sent %r, expected the fixed payload %r" % (where, sent, payload))
    if received != sent:
        fail("%s received %r, not the exact sent payload %r" % (where, received, sent))


def main():
    if len(sys.argv) < 6:
        print("assertion-fixture-error: expected mode, driver log, client log, and two payloads")
        sys.exit(2)
    mode = sys.argv[1]
    driver_log, client_log = sys.argv[2], sys.argv[3]
    payload_a = sys.argv[4].encode("utf-8")
    payload_b = sys.argv[5].encode("utf-8")
    driver_rows = parse(driver_log)
    client_rows = parse(client_log)

    if mode == "IL1":
        names = [fields for tag, stage, fields, _line in driver_rows
                 if tag == "il1" and stage == "sockName" and fields.get("outcome") == "ok"]
        if not names:
            refusals = [fields for tag, stage, fields, _line in driver_rows
                        if tag == "il1" and stage == "bind" and fields.get("outcome") == "refused"]
            detail = refusals[0].get("error", "") if refusals else "no bind record"
            fail("the listener did not report a bound IPv6 loopback address: %s" % detail)
        if len(names) != 1:
            fail("the run recorded %d successful sockName records, expected exactly one" % len(names))
        name = names[0]
        if name.get("family") != "v6":
            fail("sockName family is %r, expected v6" % name.get("family"))
        segments = name.get("segments", "").split(",")
        if segments != ["0", "0", "0", "0", "0", "0", "0", "1"]:
            fail("sockName segments are %r, expected the IPv6 loopback ::1" % (segments,))
        port = need_int(name, "port", "the sockName record")
        clients = [fields for tag, stage, fields, _line in client_rows
                   if tag == "client" and stage == "il1"]
        if not clients:
            fail("the loopback client produced no observation")
        client = clients[0]
        require_client(client, "the IPv6 loopback client", "AF_INET6", "::1", port)
        require_echo(client, "the IPv6 loopback client", payload_a)
        source_port = need_int(client, "src_port", "the IPv6 loopback client")
        if source_port <= 0:
            fail("the IPv6 loopback client reported source port %r" % source_port)
        peers = [fields for tag, stage, fields, _line in driver_rows
                 if tag == "il1" and stage == "peer"]
        if len(peers) != 1:
            fail("the accepted connection produced %d peer address records, expected exactly one"
                 % len(peers))
        peer = peers[0]
        if peer.get("outcome") != "ok":
            fail("the accepted connection's peer address was not reported: %s" % (peer,))
        if peer.get("family") != "v6":
            fail("the accepted peer's family is %r, expected v6" % peer.get("family"))
        if peer.get("segments", "").split(",") != ["0", "0", "0", "0", "0", "0", "0", "1"]:
            fail("the accepted peer's segments are %r, expected the IPv6 loopback ::1"
                 % (peer.get("segments"),))
        peer_port = need_int(peer, "port", "the peer record")
        if peer_port != source_port:
            fail("the accepted peer port %d is not the client's source port %d"
                 % (peer_port, source_port))
        ok("sockName ::1 port %d; AF_INET6 client source port %d reported as the ::1 peer; echo exact"
           % (port, source_port))

    elif mode == "IL2":
        defaults = [(fields, line) for tag, stage, fields, line in driver_rows
                    if tag == "il2" and stage == "default"]
        if len(defaults) != 1:
            fail("the run recorded %d default-attempt records, expected exactly one" % len(defaults))
        bound_defaults = [(fields, line) for fields, line in defaults
                          if fields.get("outcome") == "bound"]
        if bound_defaults:
            fail("the default-option wildcard bind was returned as a successful bind: %s"
                 % bound_defaults[0][1])
        refused_defaults = [fields for fields, _line in defaults if fields.get("outcome") == "refused"]
        if len(refused_defaults) != 1:
            fail("the default-option wildcard bind produced %d refusal records, expected exactly one"
                 % len(refused_defaults))

        explicit = [fields for tag, stage, fields, _line in driver_rows
                    if tag == "il2" and stage == "explicit"]
        bound_explicit = [record for record in explicit if record.get("outcome") == "bound"]
        if not bound_explicit:
            errors = [record.get("error", "") for record in explicit
                      if record.get("outcome") == "refused"]
            fail("the explicit dualStack bind was not established: %s"
                 % (errors[0] if errors else "no explicit bind record"))
        name = bound_explicit[0]
        segments = name.get("segments", "").split(",")
        wildcard_present = (name.get("family") == "v6" and len(segments) == 8
                            and all(segment == "0" for segment in segments))
        if not wildcard_present:
            fail("the wildcard detector did not report wildcard-present on the explicit sockName "
                 "(family=%r segments=%r); the detector is the same one the default attempt fails"
                 % (name.get("family"), segments))
        port = need_int(name, "port", "the explicit sockName record")

        echoes = [fields for tag, stage, fields, _line in driver_rows
                  if tag == "il2" and stage == "explicitEcho" and fields.get("outcome") == "ok"]
        if not echoes:
            fail("the explicit listener produced no two-connection echo record")
        echo = echoes[0]
        if need_int(echo, "accepted", "the explicit echo record") != 2:
            fail("the explicit listener accepted %r connections, expected 2" % echo.get("accepted"))
        try:
            sizes = sorted(int(part) for part in echo.get("sizes", "").split(","))
        except ValueError:
            fail("the explicit echo record carries unreadable sizes: %r" % echo.get("sizes"))
        expected_sizes = sorted([len(payload_a), len(payload_b)])
        if sizes != expected_sizes:
            fail("the explicit listener received sizes %r, expected the two payload lengths %r"
                 % (sizes, expected_sizes))

        for ident, family, address, payload in (
            ("A", "AF_INET6", "::1", payload_a),
            ("B", "AF_INET", "127.0.0.1", payload_b),
        ):
            matched = [fields for tag, stage, fields, _line in client_rows
                       if tag == "client" and stage == "il2" and fields.get("id") == ident]
            if not matched:
                fail("the %s client produced no observation" % ident)
            require_client(matched[0], "client %s" % ident, family, address, port)
            require_echo(matched[0], "client %s" % ident, payload)
        ok("default wildcard bind refused; explicit sockName :: port %d satisfies the wildcard "
           "detector; clients A and B echoed their own payloads on that one listener" % port)

    elif mode == "IL3":
        names = [fields for tag, stage, fields, _line in driver_rows
                 if tag == "il3" and stage == "sockName" and fields.get("outcome") == "ok"]
        if not names:
            refusals = [fields for tag, stage, fields, _line in driver_rows
                        if tag == "il3" and stage == "bind" and fields.get("outcome") == "refused"]
            detail = refusals[0].get("error", "") if refusals else "no bind record"
            fail("the listener did not report a bound mapped-loopback address: %s" % detail)
        name = names[0]
        if name.get("family") != "v6":
            fail("sockName family is %r, expected v6" % name.get("family"))
        mapped = ["0", "0", "0", "0", "0", "65535", "32512", "1"]
        if name.get("segments", "").split(",") != mapped:
            fail("sockName segments are %r, expected the mapped loopback ::ffff:127.0.0.1"
                 % (name.get("segments"),))
        port = need_int(name, "port", "the sockName record")

        clients = [fields for tag, stage, fields, _line in client_rows
                   if tag == "client" and stage == "il3"]
        if not clients:
            fail("the loopback client produced no observation")
        client = clients[0]
        require_client(client, "the IPv4 loopback client", "AF_INET", "127.0.0.1", port)
        require_echo(client, "the IPv4 loopback client", payload_a)
        source_port = need_int(client, "src_port", "the IPv4 loopback client")
        if source_port <= 0:
            fail("the IPv4 loopback client reported source port %r" % source_port)

        peers = [fields for tag, stage, fields, _line in driver_rows
                 if tag == "il3" and stage == "peer"]
        if not peers:
            fail("the accepted connection produced no peer address record")
        peer = peers[0]
        if peer.get("outcome") != "ok":
            fail("the accepted connection's peer address was not reported: %s" % (peer,))
        if peer.get("family") != "v6":
            fail("the accepted peer's family is %r, expected v6" % peer.get("family"))
        if peer.get("segments", "").split(",") != mapped:
            fail("the accepted peer's segments are %r, expected the mapped loopback ::ffff:127.0.0.1"
                 % (peer.get("segments"),))
        peer_port = need_int(peer, "port", "the peer record")
        if peer_port != source_port:
            fail("the accepted peer port %d is not the client's source port %d"
                 % (peer_port, source_port))
        ok("sockName ::ffff:127.0.0.1 port %d; IPv4 client source port %d reported as the mapped "
           "IPv6 peer; echo exact" % (port, source_port))

    else:
        print("assertion-fixture-error: unknown mode %r" % mode)
        sys.exit(2)


try:
    main()
except SystemExit:
    raise
except Exception as error:  # an assertion-fixture defect, not a scenario observation
    print("assertion-fixture-error: unexpected exception: %r" % (error,))
    sys.exit(2)
PY
assertion_status=$?
case "$assertion_status" in
  0)
    cat "$assertion_out"
    cat "$driver_log"
    cat "$client_log"
    printf 'THEN HOLDS: %s\n' "$(head -n 1 "$assertion_out")"
    exit 0
    ;;
  1)
    then_fail "$(cat "$assertion_out")"$'\n'"driver output: $(tr '\n' ' ' <"$driver_log")"$'\n'"client output: $(tr '\n' ' ' <"$client_log")"
    ;;
  *)
    setup_error "the assertion fixture failed (exit $assertion_status)" "$(tail -n 20 "$assertion_out")"
    ;;
esac

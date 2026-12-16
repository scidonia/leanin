#!/usr/bin/env bash
# TCP client contract checks: see tests/tcp-client-contract.md.
#
#   nix develop -c bash tests/tcp-client-contract.sh TC1
#   nix develop -c bash tests/tcp-client-contract.sh TC2
#   nix develop -c bash tests/tcp-client-contract.sh TC3
#   nix develop -c bash tests/tcp-client-contract.sh TC4   # T2, IPv6
#   nix develop -c bash tests/tcp-client-contract.sh TC5   # T3, hostname A/AAAA
#   nix develop -c bash tests/tcp-client-contract.sh TC6   # T4, refused + deadline
#   nix develop -c bash tests/tcp-client-contract.sh TC7   # T5, stop path
#   nix develop -c bash tests/tcp-client-contract.sh TC8   # T6, close wakes
#   nix develop -c bash tests/tcp-client-contract.sh TC9   # loop lifetime across runOn
#   nix develop -c bash tests/tcp-client-contract.sh PH1   # pinned host connect, owner check
#   nix develop -c bash tests/tcp-client-contract.sh PH2   # pinned host resolver failure
#   nix develop -c bash tests/tcp-client-contract.sh PH3   # pinned host deadline, lookup + attempt
#   nix develop -c bash tests/tcp-client-contract.sh PH4   # pinned host empty resolution
#   nix develop -c bash tests/tcp-client-contract.sh PHC1  # pinned host connect, resolver order
#   nix develop -c bash tests/tcp-client-contract.sh PHC2  # pinned host connect, DNS-inclusive budget
#   nix develop -c bash tests/tcp-client-contract.sh PS1   # pinned transport recvSized?
#   nix develop -c bash tests/tcp-client-contract.sh PS2   # pinned stream dictionary recv? data/deadline
#   nix develop -c bash tests/tcp-client-contract.sh PS3   # pinned stream dictionary recv? stop-first
#   nix develop -c bash tests/tcp-client-contract.sh PB1   # born-pinned body route, done arm
#   nix develop -c bash tests/tcp-client-contract.sh PB2   # born-pinned body route, lost arm
#   nix develop -c bash tests/tcp-client-contract.sh PB3   # born-pinned body route, foreign-identity refusal
#   nix develop -c bash tests/tcp-client-contract.sh PB4   # born-pinned body route, reusable closure retry
#   nix develop -c bash tests/tcp-client-contract.sh PRS1  # raw pinned stop-raced receive, four outcomes
#   nix develop -c bash tests/tcp-client-contract.sh PRS2  # pinned route two-arm race via Pinned.race2
#
# The fixture is local only. A watchdog bounds a hang; it does not establish timing or causality.
set -u -o pipefail

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-300}"
readonly EXE=".lake/build/bin/tcpClient"
readonly RSP=".lake/build/bin/tcpClient.rsp"
failures=0

setup_error() {
  printf 'tcp-client-contract: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

[ -x "$EXE" ] || setup_error "missing executable: $EXE" "run: nix develop -c lake build tcpClient"

tmp="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

echo_port() {
  local file="$1"
  for _ in $(seq 1 100); do
    [ -s "$file" ] && head -n 1 "$file" && return 0
    sleep 0.05
  done
  return 1
}

tc1() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/tc1.port" 2>"$tmp/tc1.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc1.port")" || setup_error "the TCP fixture did not report its port"
  output="$(bounded "$EXE" "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|sent=5|received=hello" ] || {
    note "unexpected output: [$output]"
    return 1
  }
  note "TC1|ok|$output"
}

tc2() {
  local port output rc
  port="$(python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
p = s.getsockname()[1]
s.close()
print(p)
')" || setup_error "could not obtain an unused port"
  output="$(bounded "$EXE" "$port" hello 2>&1)"
  rc=$?
  [ "$rc" -ne 0 ] || { note "TC2 expected a refused connect, got exit 0: $output"; return 1; }
  # The same detector must find the exchange line while it is present, then the refusal run must not
  # contain it. A success line appended to the error line would otherwise still match the prefix.
  case "tcpClient|sent=5|received=hello" in
    *"tcpClient|sent="*) : ;;
    *) setup_error "TC2 exchange detector does not match the success line" ;;
  esac
  case "$output" in
    *"tcpClient|sent="*|*"tcpClient|received="*)
      note "TC2 printed an exchange line: [$output]"; return 1 ;;
  esac
  case "$output" in
    tcpClient\|error=*) note "TC2|ok|$output" ;;
    *) note "TC2 output does not report an error: [$output]"; return 1 ;;
  esac
}

tc3() {
  local port output rc
  python3 -u -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
time.sleep(1)
c.close(); s.close()
' >"$tmp/tc3.port" 2>"$tmp/tc3.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc3.port")" || setup_error "the TCP fixture did not report its port"
  output="$(bounded "$EXE" "$port" hello 100 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -ne 0 ] || { note "TC3 expected a deadline, got exit 0: $output"; return 1; }
  case "$output" in
    *"receive deadline expired"*) note "TC3|ok|$output" ;;
    *) note "TC3 did not report the deadline: [$output]"; return 1 ;;
  esac
}

tc4() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket(socket.AF_INET6)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/tc4.port" 2>"$tmp/tc4.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc4.port")" || setup_error "the IPv6 fixture did not report its port"
  output="$(bounded "$EXE" v6 "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC4 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|v6|sent=5|received=hello" ] || {
    note "TC4 unexpected output: [$output]"
    return 1
  }
  note "TC4|ok|$output"
}

tc5() {
  local port output rc
  # A-only: the IPv4 listener answers, and the AAAA attempt is refused.
  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/tc5a.port" 2>"$tmp/tc5a.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc5a.port")" || setup_error "the IPv4 host fixture did not report its port"
  output="$(bounded "$EXE" host localhost "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC5 A-only exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|host=localhost|sent=5|received=hello" ] || {
    note "TC5 A-only unexpected output: [$output]"
    return 1
  }
  note "TC5|a-only|ok|$output"

  # AAAA-only: only the IPv6 listener answers, and the A attempt is refused.
  python3 -u -c '
import socket
s = socket.socket(socket.AF_INET6)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/tc5b.port" 2>"$tmp/tc5b.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc5b.port")" || setup_error "the IPv6 host fixture did not report its port"
  output="$(bounded "$EXE" host localhost "$port" hello 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC5 AAAA-only exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|host=localhost|sent=5|received=hello" ] || {
    note "TC5 AAAA-only unexpected output: [$output]"
    return 1
  }
  note "TC5|aaaa-only|ok|$output"
}

tc6() {
  local port output rc
  port="$(python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
p = s.getsockname()[1]
s.close()
print(p)
')" || setup_error "could not obtain an unused port"
  output="$(bounded "$EXE" refused "$port" 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "TC6 refused exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|connectError=connect" ] || {
    note "TC6 refused unexpected output: [$output]"
    return 1
  }
  note "TC6|refused|ok|$output"

  python3 -u -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(0)
port = s.getsockname()[1]
print(port, flush=True)
held = []
for _ in range(24):
    c = socket.socket()
    c.setblocking(False)
    try:
        c.connect_ex(("127.0.0.1", port))
    except OSError:
        pass
    held.append(c)
time.sleep(8)
' >"$tmp/tc6.port" 2>"$tmp/tc6.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc6.port")" || setup_error "the stalled-connect fixture did not report its port"
  output="$(bounded "$EXE" deadline 127.0.0.1 "$port" 200 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC6 deadline exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|connectError=deadline" ] || {
    note "TC6 deadline unexpected output: [$output]"
    return 1
  }
  note "TC6|deadline|ok|$output"
}

tc7() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
buf = b""
while b"\n" not in buf:
    buf += c.recv(64)
while b"\n" not in c.recv(64):
    pass
c.sendall(b"after-payload")
c.close()
s.close()
' >"$tmp/tc7.port" 2>"$tmp/tc7.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc7.port")" || setup_error "the stop-path fixture did not report its port"
  output="$(bounded "$EXE" stop "$port" 2>&1)"
  rc=$?
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC7 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|stop|busy=busy|first=stopped|second=after-payload" ] || {
    note "TC7 unexpected output: [$output]"
    return 1
  }
  note "TC7|ok|$output"
}

tc8() {
  local port output rc
  python3 -u -c '
import select, socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
# The peer never reads and waits for the client FIN rather than for a fixed interval: EPOLLRDHUP is
# reported when the close reaches it, and no application byte is consumed.
ep = select.epoll()
ep.register(c.fileno(), select.EPOLLRDHUP | select.EPOLLHUP | select.EPOLLERR)
ep.poll(-1)
ep.close()
c.close()
s.close()
' >"$tmp/tc8.port" 2>"$tmp/tc8.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc8.port")" || setup_error "the close fixture did not report its port"
  output="$(bounded "$EXE" close "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC8 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|close|readBefore=no|writeBefore=no|readAfter=yes|writeAfter=yes" ] || {
    note "TC8 unexpected output: [$output]"
    return 1
  }
  note "TC8|ok|$output"

  # The recovery branch: a parked read, then a close whose native submission is refused because the loop has
  # been stopped. The close error must surface and the reader must be joined.
  python3 -u -c '
import select, socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
ep = select.epoll()
ep.register(c.fileno(), select.EPOLLRDHUP | select.EPOLLHUP | select.EPOLLERR)
ep.poll(-1)
ep.close()
c.close()
s.close()
' >"$tmp/tc8f.port" 2>"$tmp/tc8f.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc8f.port")" || setup_error "the close-failure fixture did not report its port"
  output="$(bounded "$EXE" closesaturated "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC8 close-failure exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|close-failure|closeError=io|closeRetry=io|closeAttempts=2|readerJoined=yes|abortedRead=yes" ] || {
    note "TC8 close-failure unexpected output: [$output]"
    return 1
  }
  note "TC8|close-failure|ok|$output"

  # Two closes start before either can finish; the second joins the first attempt.
  python3 -u -c '
import select, socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
ep = select.epoll()
ep.register(c.fileno(), select.EPOLLRDHUP | select.EPOLLHUP | select.EPOLLERR)
ep.poll(-1)
ep.close()
c.close()
s.close()
' >"$tmp/tc8s.port" 2>"$tmp/tc8s.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc8s.port")" || setup_error "the concurrent-close fixture did not report its port"
  output="$(bounded "$EXE" closeserial "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC8 close-serial exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|close-serial|closeA=ok|closeB=ok|closeC=ok|joined=2" ] || {
    note "TC8 close-serial unexpected output: [$output]"
    return 1
  }
  note "TC8|close-serial|ok|$output"
}

# The TC9 driver: a temporary native client whose two-step uses separate the loop's lifetime from the operation
# that created the connection. Compiled to C and linked against the built tree, because the entry points are
# runtime APIs and `lean --run` cannot invoke the shim's native externs.
driver_source() {
  cat >"$1" <<'LEAN'
import LeanIn
import LeanIn.Net.Tcp

open LeanIn

private def errorName : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync LeanIn.Net.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def toNet {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v    => .ok v
    | .error e => .error (.io (toString e))) ctx') ctx⟩

/-- The first operation of each two-step use: connect on the loop the calling carrier owns, then write the
message. The returned client records that loop's context. -/
private def firstOp (port : UInt16) (message : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error LeanIn.Net.Tcp.Client := do
  let c ← LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback port)
  toNet (LeanIn.Net.Tcp.send c message.toUTF8)
  return c

private def neverStop : IO (LeanIn.Task.Task Unit) := do
  let cell ← LeanIn.Task.Join.new
  let token ← LeanIn.Task.Cancel.new
  return ⟨cell, token⟩

/-- The second operation of each two-step use: one cancelable read through the client's typed path, reporting the
payload, `eof`, `stopped`, or the typed refusal. -/
private def secondOp (c : LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync LeanIn.Net.Error String := do
  let hooks ← liftIO LeanIn.Runtime.Hooks.new
  let clock := LeanIn.Runtime.Clock.live hooks
  let stop ← liftIO neverStop
  match ← LeanIn.Net.Tcp.recv? c hooks clock stop none with
  | some (some bytes) => return String.fromUTF8! bytes
  | some none         => return "eof"
  | none              => return "stopped"

private def outcome : Except LeanIn.Net.Error String → String
  | .ok s    => s
  | .error e => errorName e

/-- The kept-lifetime pair: one loop for both calls, created and released by `withCarrierLoop`. -/
private def twoStepKept (e : LeanIn.Runtime.Executor 256) (port : UInt16) (message : String) :
    IO String :=
  LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← LeanIn.Runtime.runOn lp e (firstOp port message) with
    | .error err => return s!"keptFirst={errorName err}|keptSecond=none"
    | .ok c =>
        let second ← LeanIn.Runtime.runOn lp e (secondOp c)
        return s!"keptFirst=ok|keptSecond={outcome second}"

/-- The negative control: the same pair through the scoped entry, whose loop is freed when each call returns. -/
private def twoStepScoped (e : LeanIn.Runtime.Executor 256) (port : UInt16) (message : String) :
    IO String := do
  match ← LeanIn.Runtime.run e (firstOp port message) with
  | .error err => return s!"scopedFirst={errorName err}|scopedSecond=none"
  | .ok c =>
      let second ← LeanIn.Runtime.run e (secondOp c)
      return s!"scopedFirst=ok|scopedSecond={outcome second}"

public def main (args : List String) : IO UInt32 := do
  let port : UInt16 := match args with
    | p :: _ => (p.toNat?.getD 0).toUInt16
    | _      => 0
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let kept ← twoStepKept e port "hello"
  let scopedPair ← twoStepScoped e port "hello"
  LeanIn.Runtime.Io.stop
  IO.println s!"tcpClient|loop-lifetime|{kept}|{scopedPair}"
  return 0
LEAN
}

tc9() {
  local port output rc link="$tmp/tc9-link.rsp" driver="$tmp/loopLifetime"
  bounded_build lake build tcpClient >"$tmp/tc9-build.log" 2>&1 ||
    setup_error "lake build tcpClient failed for the loop-lifetime driver" "$(tail -n 20 "$tmp/tc9-build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$link" ||
    setup_error "could not read the link response file: $RSP"

  # Load the built interpreter implementation of `AtomicUInt64` (plus the shim providing its C symbol) for
  # the compile step, since the interpreter runs imported module initializers.
  local atomic_obj=".lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib=".lake/build/lib/libnetuv.a"
  local loader="$tmp/tc9-atomic.so"
  if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/tc9-loader-build.log" 2>&1; then
    setup_error "the loop-lifetime loader's native dependencies did not build" "$(tail -n 20 "$tmp/tc9-loader-build.log")"
  fi
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"
  if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
      >"$tmp/tc9-loader.log" 2>&1; then
    setup_error "the loop-lifetime interpreter library did not build" "$(tail -n 20 "$tmp/tc9-loader.log")"
  fi

  driver_source "$tmp/LoopLifetime.lean"
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c "$tmp/LoopLifetime.c" <"$tmp/LoopLifetime.lean" \
    >"$tmp/tc9-lean.log" 2>&1 ||
    setup_error "the loop-lifetime driver did not compile" "$(tail -n 20 "$tmp/tc9-lean.log")"
  [ -s "$tmp/LoopLifetime.c" ] || setup_error "the loop-lifetime driver produced no C output"

  bounded_build lake env leanc -o "$driver" "$tmp/LoopLifetime.c" "@$link" >"$tmp/tc9-link.log" 2>&1 ||
    setup_error "the loop-lifetime driver did not link" "$(tail -n 20 "$tmp/tc9-link.log")"
  [ -x "$driver" ] || setup_error "the loop-lifetime driver was not produced"

  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
print(s.getsockname()[1], flush=True)
# One connection per two-step use: the kept pair first, then the scoped pair. The scoped pair first call
# frees its loop after the send, so the echo may meet a closed peer; that is the state under test.
for _ in range(2):
    c, _ = s.accept()
    data = c.recv(4096)
    try:
        c.sendall(data)
    except OSError:
        pass
    c.close()
s.close()
' >"$tmp/tc9.port" 2>"$tmp/tc9.err" &
  server_pid=$!
  port="$(echo_port "$tmp/tc9.port")" || setup_error "the loop-lifetime fixture did not report its port"
  output="$(bounded "$driver" "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  [ "$rc" -eq 0 ] || { note "TC9 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|loop-lifetime|keptFirst=ok|keptSecond=hello|scopedFirst=ok|scopedSecond=closed" ] || {
    note "TC9 unexpected output: [$output]"
    return 1
  }
  note "TC9|ok|$output"
}

ph1() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
while True:
    data = c.recv(4096)
    if not data:
        break
    c.sendall(data)
c.close()
s.close()
' >"$tmp/ph1.port" 2>"$tmp/ph1.err" &
  server_pid=$!
  port="$(echo_port "$tmp/ph1.port")" || setup_error "the pinned-host echo fixture did not report its port"
  output="$(bounded "$EXE" pinnedhost "$port" hello 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "PH1 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|pinnedhost|connect=ok|sent=5|received=hello|foreignError=io|foreignDetail=PinnedClient: operation is not on its owning carrier|ownerReceived=control|close=ok" ] || {
    note "PH1 unexpected output: [$output]"
    return 1
  }
  # The fixture exits once it has served the exchange; keep the pid until the assertions pass so a
  # failure return leaves it to the exit trap instead of leaking a process blocked in accept.
  server_pid=""
  note "PH1|ok|$output"
}

ph2() {
  local port output rc
  python3 -u -c '
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(data)
c.close()
s.close()
' >"$tmp/ph2.port" 2>"$tmp/ph2.err" &
  server_pid=$!
  port="$(echo_port "$tmp/ph2.port")" || setup_error "the resolver-failure control fixture did not report its port"
  output="$(bounded "$EXE" pinnedhostfail "$port" 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "PH2 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|pinnedhostfail|connectError=dns|connectDetail=scripted resolution failure|control=ok|received=control" ] || {
    note "PH2 unexpected output: [$output]"
    return 1
  }
  server_pid=""
  note "PH2|ok|$output"
}

ph3() {
  local port output rc
  output="$(bounded "$EXE" pinnedhoststall 9 50 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "PH3 stall exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|pinnedhoststall|connectError=deadline|completed=yes" ] || {
    note "PH3 stall unexpected output: [$output]"
    return 1
  }
  note "PH3|stall|ok|$output"

  python3 -u -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(0)
port = s.getsockname()[1]
print(port, flush=True)
held = []
for _ in range(24):
    c = socket.socket()
    c.setblocking(False)
    try:
        c.connect_ex(("127.0.0.1", port))
    except OSError:
        pass
    held.append(c)
time.sleep(8)
' >"$tmp/ph3.port" 2>"$tmp/ph3.err" &
  server_pid=$!
  port="$(echo_port "$tmp/ph3.port")" || setup_error "the pinned-host deadline fixture did not report its port"
  output="$(bounded "$EXE" pinnedhostdeadline "$port" 200 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "PH3 deadline exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|pinnedhostdeadline|connectError=deadline" ] || {
    note "PH3 deadline unexpected output: [$output]"
    return 1
  }
  # The deadline fixture exits after its own bounded sleep; keep the pid until the assertions pass so a
  # failure return leaves it to the exit trap.
  server_pid=""
  note "PH3|deadline|ok|$output"
}

ps1() {
  local port output rc payload="ABCDEFGHIJKL"
  [ "${#payload}" -eq 12 ] || setup_error "PS1 payload is not 12 bytes"
  # One fixture serves the four sequential connections: payload after the branch triggers (each sent only
  # after that branch's stop resolved), and silence on the third until the client closes.
  PS1_PAYLOAD="$payload" python3 -u -c '
import os, socket
payload = os.environ["PS1_PAYLOAD"].encode()
assert len(payload) == 12
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
print(s.getsockname()[1], flush=True)

def trigger(c):
    buf = b""
    while b"\n" not in buf:
        chunk = c.recv(64)
        if not chunk:
            raise RuntimeError("peer closed before its trigger line")
        buf += chunk
    return buf.split(b"\n", 1)[0]

def wait_close(c):
    while c.recv(64):
        pass
    c.close()

c, _ = s.accept()
if trigger(c) != b"b1-stop-resolved":
    raise RuntimeError("branch 1 trigger mismatch")
c.sendall(payload)
wait_close(c)

c, _ = s.accept()
if trigger(c) != b"b2-stop-resolved":
    raise RuntimeError("branch 2 trigger mismatch")
c.sendall(payload)
wait_close(c)

c, _ = s.accept()
wait_close(c)

c, _ = s.accept()
if trigger(c) != b"ctl-stop-resolved":
    raise RuntimeError("control trigger mismatch")
c.sendall(payload)
wait_close(c)
s.close()
' >"$tmp/ps1.port" 2>"$tmp/ps1.err" &
  server_pid=$!
  port="$(echo_port "$tmp/ps1.port")" || setup_error "the PS1 fixture did not report its port"
  output="$(bounded "$EXE" ps1 "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  if [ "$rc" -ne 0 ]; then
    note "PS1 exit=$rc output=$output fixture=$(tr '\n' ' ' <"$tmp/ps1.err")"
    return 1
  fi
  local -a fields
  IFS='|' read -r -a fields <<< "$output"
  if [ "${#fields[@]}" -ne 12 ] || [ "${fields[0]}" != "tcpClient" ] || [ "${fields[1]}" != "PS1" ]; then
    note "PS1 unexpected record shape: [$output]"
    return 1
  fi
  local -A got=()
  local i key val
  for ((i = 2; i < ${#fields[@]}; i++)); do
    key="${fields[i]%%=*}"
    val="${fields[i]#*=}"
    if [ "$key" = "${fields[i]}" ] || [ -n "${got[$key]+x}" ]; then
      note "PS1 malformed or duplicate field: [${fields[i]}] in [$output]"
      return 1
    fi
    got["$key"]="$val"
  done
  local prefix="${payload:0:4}" suffix="${payload:4:8}"
  [ "${got[pinnedSizedSome]:-}" = "yes" ] || { note "PS1 pinnedSizedSome unexpected: [$output]"; return 1; }
  [ "${got[unpinnedSizedSome]:-}" = "yes" ] || { note "PS1 unpinnedSizedSome unexpected: [$output]"; return 1; }
  [ "${got[b1Stop]:-}" = "none" ] || { note "PS1 b1Stop unexpected: [$output]"; return 1; }
  [ "${got[b1Prefix]:-}" = "$prefix" ] || { note "PS1 b1Prefix expected $prefix in [$output]"; return 1; }
  [ "${got[b1Suffix]:-}" = "$suffix" ] || { note "PS1 b1Suffix expected $suffix in [$output]"; return 1; }
  [ "${got[b2Stop]:-}" = "none" ] || { note "PS1 b2Stop unexpected: [$output]"; return 1; }
  [ "${got[b2Payload]:-}" = "$payload" ] || { note "PS1 b2Payload expected $payload in [$output]"; return 1; }
  [ "${got[b3Deadline]:-}" = "deadline" ] || { note "PS1 b3Deadline expected deadline in [$output]"; return 1; }
  [ "${got[ctlPrefix]:-}" = "$prefix" ] || { note "PS1 ctlPrefix expected $prefix in [$output]"; return 1; }
  [ "${got[ctlSuffix]:-}" = "$suffix" ] || { note "PS1 ctlSuffix expected $suffix in [$output]"; return 1; }
  note "PS1|ok|$output"
}

ps2() {
  local port output rc payload="pinned-data" expected
  PS2_PAYLOAD="$payload" python3 -u -c '
import os, socket
payload = os.environ["PS2_PAYLOAD"].encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
print(s.getsockname()[1], flush=True)

def trigger(c):
    buf = b""
    while b"\n" not in buf:
        chunk = c.recv(64)
        if not chunk:
            raise RuntimeError("peer closed before its trigger line")
        buf += chunk
    return buf.split(b"\n", 1)[0]

def wait_close(c):
    while c.recv(64):
        pass
    c.close()

c, _ = s.accept()
if trigger(c) != b"ps2-data":
    raise RuntimeError("branch 1 trigger mismatch")
c.sendall(payload)
wait_close(c)

c, _ = s.accept()
if trigger(c) != b"ps2-deadline":
    raise RuntimeError("branch 2 trigger mismatch")
wait_close(c)
s.close()
' >"$tmp/ps2.port" 2>"$tmp/ps2.err" &
  server_pid=$!
  port="$(echo_port "$tmp/ps2.port")" || setup_error "the PS2 fixture did not report its port"
  output="$(bounded "$EXE" ps2 "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  if [ "$rc" -ne 0 ]; then
    note "PS2 exit=$rc output=$output fixture=$(tr '\n' ' ' <"$tmp/ps2.err")"
    return 1
  fi
  expected="tcpClient|PS2|data=$payload|deadline=deadline"
  [ "$output" = "$expected" ] || {
    note "PS2 unexpected output: [$output] expected [$expected]"
    return 1
  }
  note "PS2|ok|$output"
}

ps3() {
  local port output rc payload="after-payload" expected
  PS3_PAYLOAD="$payload" python3 -u -c '
import os, socket
payload = os.environ["PS3_PAYLOAD"].encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
buf = b""
while b"\n" not in buf:
    chunk = c.recv(64)
    if not chunk:
        raise RuntimeError("peer closed before its trigger line")
    buf += chunk
if buf.split(b"\n", 1)[0] != b"ps3-stop-resolved":
    raise RuntimeError("stop trigger mismatch")
c.sendall(payload)
while c.recv(64):
    pass
c.close()
s.close()
' >"$tmp/ps3.port" 2>"$tmp/ps3.err" &
  server_pid=$!
  port="$(echo_port "$tmp/ps3.port")" || setup_error "the PS3 fixture did not report its port"
  output="$(bounded "$EXE" ps3 "$port" 2>&1)"
  rc=$?
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  if [ "$rc" -ne 0 ]; then
    note "PS3 exit=$rc output=$output fixture=$(tr '\n' ' ' <"$tmp/ps3.err")"
    return 1
  fi
  expected="tcpClient|PS3|stop=none|after=$payload"
  [ "$output" = "$expected" ] || {
    note "PS3 unexpected output: [$output] expected [$expected]"
    return 1
  }
  note "PS3|ok|$output"
}

ph4() {
  local output rc
  output="$(bounded "$EXE" pinnedhostempty 9 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] || { note "PH4 exit=$rc output=$output"; return 1; }
  [ "$output" = "tcpClient|pinnedhostempty|connectError=dns|connectDetail=the resolver returned no addresses for pinned.test" ] || {
    note "PH4 unexpected output: [$output]"
    return 1
  }
  note "PH4|ok|$output"
}

# --- PB record parsing ----------------------------------------------------------------------------

# PB_FIELDS is the parsed key/value map of the current PB record. A field without key=value form, an empty or
# malformed key, and a repeated key are rejected, so a required value can never be read from a duplicate or a
# neighbouring field. Field order is not significant: each check binds a named field.
declare -A PB_FIELDS=()
pb_parse_record() { # <record> <prefix> <what>
  local rec="$1" prefix="$2" what="$3" rest tok key
  PB_FIELDS=()
  [[ "$rec" == "$prefix"* ]] || { note "$what is not a $prefix record: [$rec]"; return 1; }
  rest="${rec#"$prefix"}"
  [ -n "$rest" ] || { note "$what carries no fields: [$rec]"; return 1; }
  while IFS= read -r tok; do
    case "$tok" in
      *=*) : ;;
      *) note "$what has a field without key=value form: [$tok] (record: [$rec])"; return 1 ;;
    esac
    key="${tok%%=*}"
    case "$key" in
      '' | *[!A-Za-z0-9_]*) note "$what has a malformed field key: [$key] (record: [$rec])"; return 1 ;;
    esac
    [ -z "${PB_FIELDS[$key]+present}" ] || { note "$what repeats the $key field (record: [$rec])"; return 1; }
    PB_FIELDS["$key"]="${tok#*=}"
  done < <(printf '%s\n' "$rest" | tr '|' '\n')
}

PB_VALUE=""
pb_require() { # <key> <what>
  local key="$1" what="$2"
  PB_VALUE=""
  [ -n "${PB_FIELDS[$key]+present}" ] || { note "$what has no $key field"; return 1; }
  [ -n "${PB_FIELDS[$key]}" ] || { note "$what has an empty $key field"; return 1; }
  PB_VALUE="${PB_FIELDS[$key]}"
}

pb_no_failure() { # <what>
  local what="$1"
  [ -z "${PB_FIELDS[failure]+present}" ] || { note "$what carries failure=[${PB_FIELDS[failure]}]"; return 1; }
}

pb_hex_of() { printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n'; }

pb_hex_ok() { # <hex>
  local hex="$1"
  case "$hex" in
    '' | *[!0-9a-f]*) return 1 ;;
  esac
  [ $(( ${#hex} % 2 )) -eq 0 ]
}

wait_peer_record() { # <record file> <pid>
  local file="$1" pid="$2"
  for _ in $(seq 1 200); do
    [ -s "$file" ] && return 0
    kill -0 "$pid" 2>/dev/null || { [ -s "$file" ] && return 0; return 1; }
    sleep 0.05
  done
  return 1
}

pb1() {
  local port output rc peer
  PB1_PAYLOADS='pb1-round1 pb1-round2 pb1-round3' PB1_PEER_RECORD="$tmp/pb1.peer" python3 -u -c '
import os, socket
payloads = os.environ["PB1_PAYLOADS"].encode().split()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
hexes = []
for payload in payloads:
    buf = b""
    while len(buf) < len(payload):
        chunk = c.recv(len(payload) - len(buf))
        if not chunk:
            raise RuntimeError("peer saw end of stream before a round payload completed")
        buf += chunk
    if buf != payload:
        raise RuntimeError(f"peer received payload mismatch: {buf!r}")
    hexes.append(buf.hex())
    c.sendall(buf)
closed = False
while True:
    chunk = c.recv(64)
    if not chunk:
        closed = True
        break
c.close()
s.close()
fields = [f"rounds={len(hexes)}"] + [f"round{i+1}Hex={h}" for i, h in enumerate(hexes)]
status = "yes" if closed else "no"
fields.append(f"peerClosed={status}")
with open(os.environ["PB1_PEER_RECORD"], "w") as f:
    f.write("peer|pinnedbody|" + "|".join(fields) + "\n")
' >"$tmp/pb1.port" 2>"$tmp/pb1.fixture.err" &
  server_pid=$!
  port="$(echo_port "$tmp/pb1.port")" || setup_error "the PB1 echo fixture did not report its port"
  output="$(bounded "$EXE" pinnedbody "$port" 2>"$tmp/pb1.client.err")"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "the PB1 invocation outlived the watchdog" \
      "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$tmp/pb1.client.err")]" \
      "fixture: [$(tr '\n' ' ' <"$tmp/pb1.fixture.err")]"
  fi
  [ "$rc" -eq 0 ] || {
    note "PB1 exit=$rc stdout=[$output] stderr=[$(tr '\n' ' ' <"$tmp/pb1.client.err")]"
    return 1
  }
  if ! wait_peer_record "$tmp/pb1.peer" "$server_pid"; then
    note "PB1 peer fixture did not record its observation: [$(tr '\n' ' ' <"$tmp/pb1.fixture.err")]"
    return 1
  fi
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  case "$output" in
    '' | *$'\n'*) note "PB1 did not print exactly one client record line: [$output]"; return 1 ;;
  esac
  peer="$(cat "$tmp/pb1.peer" 2>/dev/null || true)"
  case "$peer" in
    '' | *$'\n'*) note "PB1 peer did not print exactly one record line: [$peer]"; return 1 ;;
  esac

  pb_parse_record "$output" 'tcpClient|pinnedbody|' "PB1 client record" || return 1
  pb_no_failure "PB1 client record" || return 1
  pb_require outcome "PB1 client record" || return 1
  [ "$PB_VALUE" = done ] || { note "PB1 outcome expected [done], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require ownerWorker "PB1 client record" || return 1
  [ "$PB_VALUE" = 0 ] || { note "PB1 ownerWorker expected [0], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require rounds "PB1 client record" || return 1
  [ "$PB_VALUE" = 3 ] || { note "PB1 rounds expected [3], got [$PB_VALUE] in [$output]"; return 1; }

  local payloads=(pb1-round1 pb1-round2 pb1-round3)
  local -A client_hex=()
  local n expected
  for n in 1 2 3; do
    expected="$(pb_hex_of "${payloads[$((n - 1))]}")"
    [ -n "$expected" ] || setup_error "PB1 expected payload hex is empty"
    pb_require "received${n}Hex" "PB1 client record" || return 1
    pb_hex_ok "$PB_VALUE" || { note "PB1 received${n}Hex is not lowercase hex: [$PB_VALUE]"; return 1; }
    [ "$PB_VALUE" = "$expected" ] || {
      note "PB1 received${n}Hex [$PB_VALUE] does not equal round $n payload hex [$expected]"
      return 1
    }
    client_hex["$n"]="$PB_VALUE"
  done

  pb_parse_record "$peer" 'peer|pinnedbody|' "PB1 peer record" || return 1
  pb_require rounds "PB1 peer record" || return 1
  [ "$PB_VALUE" = 3 ] || { note "PB1 peer rounds expected [3], got [$PB_VALUE] in [$peer]"; return 1; }
  pb_require peerClosed "PB1 peer record" || return 1
  [ "$PB_VALUE" = yes ] || { note "PB1 peerClosed expected [yes], got [$PB_VALUE] in [$peer]"; return 1; }
  for n in 1 2 3; do
    expected="$(pb_hex_of "${payloads[$((n - 1))]}")"
    pb_require "round${n}Hex" "PB1 peer record" || return 1
    pb_hex_ok "$PB_VALUE" || { note "PB1 peer round${n}Hex is not lowercase hex: [$PB_VALUE]"; return 1; }
    [ "$PB_VALUE" = "$expected" ] || {
      note "PB1 peer round${n}Hex [$PB_VALUE] does not equal round $n payload hex [$expected]"
      return 1
    }
    [ "$PB_VALUE" = "${client_hex[$n]}" ] || {
      note "PB1 peer round${n}Hex [$PB_VALUE] does not equal client received${n}Hex [${client_hex[$n]}]"
      return 1
    }
  done
  note "PB1|ok|$output|peer=$peer"
}

pb2() {
  local port output rc peer
  PB2_PAYLOAD='pb2-round1' PB2_PEER_RECORD="$tmp/pb2.peer" python3 -u -c '
import os, socket
payload = os.environ["PB2_PAYLOAD"].encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(s.getsockname()[1], flush=True)
c, _ = s.accept()
buf = b""
while len(buf) < len(payload):
    chunk = c.recv(len(payload) - len(buf))
    if not chunk:
        raise RuntimeError("peer saw end of stream before round 1 payload completed")
    buf += chunk
if buf != payload:
    raise RuntimeError(f"peer received payload mismatch: {buf!r}")
c.sendall(buf)
c.close()
s.close()
with open(os.environ["PB2_PEER_RECORD"], "w") as f:
    f.write(f"peer|pinnedbodylost|rounds=1|round1Hex={buf.hex()}|closedAfter=1\n")
' >"$tmp/pb2.port" 2>"$tmp/pb2.fixture.err" &
  server_pid=$!
  port="$(echo_port "$tmp/pb2.port")" || setup_error "the PB2 lost-peer fixture did not report its port"
  output="$(bounded "$EXE" pinnedbodylost "$port" 2>"$tmp/pb2.client.err")"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "the PB2 invocation outlived the watchdog" \
      "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$tmp/pb2.client.err")]" \
      "fixture: [$(tr '\n' ' ' <"$tmp/pb2.fixture.err")]"
  fi
  [ "$rc" -eq 0 ] || {
    note "PB2 exit=$rc stdout=[$output] stderr=[$(tr '\n' ' ' <"$tmp/pb2.client.err")]"
    return 1
  }
  if ! wait_peer_record "$tmp/pb2.peer" "$server_pid"; then
    note "PB2 peer fixture did not record its observation: [$(tr '\n' ' ' <"$tmp/pb2.fixture.err")]"
    return 1
  fi
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  case "$output" in
    '' | *$'\n'*) note "PB2 did not print exactly one client record line: [$output]"; return 1 ;;
  esac
  peer="$(cat "$tmp/pb2.peer" 2>/dev/null || true)"
  case "$peer" in
    '' | *$'\n'*) note "PB2 peer did not print exactly one record line: [$peer]"; return 1 ;;
  esac

  pb_parse_record "$output" 'tcpClient|pinnedbodylost|' "PB2 client record" || return 1
  pb_no_failure "PB2 client record" || return 1
  pb_require outcome "PB2 client record" || return 1
  [ "$PB_VALUE" = lost ] || { note "PB2 outcome expected [lost], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require ownerWorker "PB2 client record" || return 1
  [ "$PB_VALUE" = 0 ] || { note "PB2 ownerWorker expected [0], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require rounds "PB2 client record" || return 1
  [ "$PB_VALUE" = 1 ] || { note "PB2 rounds expected [1], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require cause "PB2 client record" || return 1
  [ "$PB_VALUE" = "pinnedbodylost: the round-2 read observed the peer's staged close after round 1" ] || {
    note "PB2 cause unexpected: [$PB_VALUE] in [$output]"
    return 1
  }

  local expected
  expected="$(pb_hex_of 'pb2-round1')"
  [ -n "$expected" ] || setup_error "PB2 expected payload hex is empty"
  pb_require received1Hex "PB2 client record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB2 received1Hex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected" ] || {
    note "PB2 received1Hex [$PB_VALUE] does not equal round 1 payload hex [$expected]"
    return 1
  }
  local client_hex="$PB_VALUE"

  pb_parse_record "$peer" 'peer|pinnedbodylost|' "PB2 peer record" || return 1
  pb_require rounds "PB2 peer record" || return 1
  [ "$PB_VALUE" = 1 ] || { note "PB2 peer rounds expected [1], got [$PB_VALUE] in [$peer]"; return 1; }
  pb_require closedAfter "PB2 peer record" || return 1
  [ "$PB_VALUE" = 1 ] || { note "PB2 peer closedAfter expected [1], got [$PB_VALUE] in [$peer]"; return 1; }
  pb_require round1Hex "PB2 peer record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB2 peer round1Hex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected" ] || {
    note "PB2 peer round1Hex [$PB_VALUE] does not equal round 1 payload hex [$expected]"
    return 1
  }
  [ "$PB_VALUE" = "$client_hex" ] || {
    note "PB2 peer round1Hex [$PB_VALUE] does not equal client received1Hex [$client_hex]"
    return 1
  }
  note "PB2|ok|$output|peer=$peer"
}

pb3() {
  local port output rc peer
  PB3_PAYLOAD='pb-refuse-control' PB3_PEER_RECORD="$tmp/pb3.peer" python3 -u -c '
import os, socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(8)
print(s.getsockname()[1], flush=True)
accepted = 0
first = b""
closed = False
s.settimeout(0.5)
while True:
    try:
        c, _ = s.accept()
    except socket.timeout:
        break
    accepted += 1
    c.settimeout(2.0)
    buf = b""
    try:
        while True:
            chunk = c.recv(4096)
            if not chunk:
                closed = True
                break
            buf += chunk
            c.sendall(chunk)
    except socket.timeout:
        pass
    c.close()
    if not first and buf:
        first = buf
s.close()
fields = [f"accepted={accepted}"]
if first:
    fields.append(f"round1Hex={first.hex()}")
fields.append("peerClosed=" + ("yes" if closed else "no"))
with open(os.environ["PB3_PEER_RECORD"], "w") as f:
    f.write("peer|pinnedbodyrefuse|" + "|".join(fields) + "\n")
' >"$tmp/pb3.port" 2>"$tmp/pb3.fixture.err" &
  server_pid=$!
  port="$(echo_port "$tmp/pb3.port")" || setup_error "the PB3 refusal fixture did not report its port"
  output="$(bounded "$EXE" pinnedbodyrefuse "$port" 2>"$tmp/pb3.client.err")"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "the PB3 invocation outlived the watchdog" \
      "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$tmp/pb3.client.err")]" \
      "fixture: [$(tr '\n' ' ' <"$tmp/pb3.fixture.err")]"
  fi
  [ "$rc" -eq 0 ] || {
    note "PB3 exit=$rc stdout=[$output] stderr=[$(tr '\n' ' ' <"$tmp/pb3.client.err")]"
    return 1
  }
  if ! wait_peer_record "$tmp/pb3.peer" "$server_pid"; then
    note "PB3 peer fixture did not record its observation: [$(tr '\n' ' ' <"$tmp/pb3.fixture.err")]"
    return 1
  fi
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  case "$output" in
    '' | *$'\n'*) note "PB3 did not print exactly one client record line: [$output]"; return 1 ;;
  esac
  peer="$(cat "$tmp/pb3.peer" 2>/dev/null || true)"
  case "$peer" in
    '' | *$'\n'*) note "PB3 peer did not print exactly one record line: [$peer]"; return 1 ;;
  esac

  pb_parse_record "$output" 'tcpClient|pinnedbodyrefuse|' "PB3 client record" || return 1
  pb_no_failure "PB3 client record" || return 1
  pb_require outcome "PB3 client record" || return 1
  [ "$PB_VALUE" = refused ] || { note "PB3 outcome expected [refused], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require refusalType "PB3 client record" || return 1
  [ "$PB_VALUE" = local ] || { note "PB3 refusalType expected [local], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require refusalDetail "PB3 client record" || return 1
  [ "$PB_VALUE" = 'Runtime.connectPinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership' ] || {
    note "PB3 refusalDetail unexpected: [$PB_VALUE] in [$output]"
    return 1
  }
  pb_require bodyRuns "PB3 client record" || return 1
  [ "$PB_VALUE" = 0 ] || { note "PB3 bodyRuns expected [0], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require control "PB3 client record" || return 1
  [ "$PB_VALUE" = done ] || { note "PB3 control expected [done], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require controlEcho "PB3 client record" || return 1
  [ "$PB_VALUE" = pb-refuse-control ] || { note "PB3 controlEcho expected [pb-refuse-control], got [$PB_VALUE] in [$output]"; return 1; }
  local control_echo="$PB_VALUE"

  local expected
  expected="$(pb_hex_of 'pb-refuse-control')"
  [ -n "$expected" ] || setup_error "PB3 expected payload hex is empty"
  pb_require controlEchoHex "PB3 client record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB3 controlEchoHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected" ] || {
    note "PB3 controlEchoHex [$PB_VALUE] does not equal control payload hex [$expected]"
    return 1
  }
  [ "$PB_VALUE" = "$(pb_hex_of "$control_echo")" ] || {
    note "PB3 controlEchoHex [$PB_VALUE] does not equal controlEcho bytes [$control_echo]"
    return 1
  }
  local client_hex="$PB_VALUE"

  pb_parse_record "$peer" 'peer|pinnedbodyrefuse|' "PB3 peer record" || return 1
  pb_require accepted "PB3 peer record" || return 1
  [ "$PB_VALUE" = 1 ] || { note "PB3 peer accepted expected [1], got [$PB_VALUE] in [$peer]"; return 1; }
  pb_require round1Hex "PB3 peer record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB3 peer round1Hex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected" ] || {
    note "PB3 peer round1Hex [$PB_VALUE] does not equal control payload hex [$expected]"
    return 1
  }
  [ "$PB_VALUE" = "$client_hex" ] || {
    note "PB3 peer round1Hex [$PB_VALUE] does not equal client controlEchoHex [$client_hex]"
    return 1
  }
  pb_require peerClosed "PB3 peer record" || return 1
  [ "$PB_VALUE" = yes ] || { note "PB3 peerClosed expected [yes], got [$PB_VALUE] in [$peer]"; return 1; }
  note "PB3|ok|$output|peer=$peer"
}

pb4() {
  local port output rc peer
  PB4_PAYLOAD1='pb4-episode1' PB4_PAYLOAD2='pb4-episode2' PB4_PEER_RECORD="$tmp/pb4.peer" python3 -u -c '
import os, socket
p1 = os.environ["PB4_PAYLOAD1"].encode()
p2 = os.environ["PB4_PAYLOAD2"].encode()
def read_exact(c, n):
    buf = b""
    while len(buf) < n:
        chunk = c.recv(n - len(buf))
        if not chunk:
            break
        buf += chunk
    return buf
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
print(s.getsockname()[1], flush=True)
c1, _ = s.accept()
c1.settimeout(5.0)
b1 = read_exact(c1, len(p1))
if b1:
    c1.sendall(b1)
c1.close()
c2, _ = s.accept()
c2.settimeout(5.0)
b2 = read_exact(c2, len(p2))
if b2:
    c2.sendall(b2)
closed = False
try:
    while True:
        chunk = c2.recv(4096)
        if not chunk:
            closed = True
            break
except socket.timeout:
    pass
c2.close()
s.close()
fields = [
    f"conn1Rounds={1 if b1 else 0}",
    f"conn1Round1Hex={b1.hex()}",
    "conn1ClosedAfter=1",
    f"conn2Rounds={1 if b2 else 0}",
    f"conn2Round1Hex={b2.hex()}",
    "conn2PeerClosed=" + ("yes" if closed else "no"),
]
with open(os.environ["PB4_PEER_RECORD"], "w") as f:
    f.write("peer|pinnedbodyretry|" + "|".join(fields) + "\n")
' >"$tmp/pb4.port" 2>"$tmp/pb4.fixture.err" &
  server_pid=$!
  port="$(echo_port "$tmp/pb4.port")" || setup_error "the PB4 retry fixture did not report its port"
  output="$(bounded "$EXE" pinnedbodyretry "$port" 2>"$tmp/pb4.client.err")"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "the PB4 invocation outlived the watchdog" \
      "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$tmp/pb4.client.err")]" \
      "fixture: [$(tr '\n' ' ' <"$tmp/pb4.fixture.err")]"
  fi
  [ "$rc" -eq 0 ] || {
    note "PB4 exit=$rc stdout=[$output] stderr=[$(tr '\n' ' ' <"$tmp/pb4.client.err")]"
    return 1
  }
  if ! wait_peer_record "$tmp/pb4.peer" "$server_pid"; then
    note "PB4 peer fixture did not record its observation: [$(tr '\n' ' ' <"$tmp/pb4.fixture.err")]"
    return 1
  fi
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  case "$output" in
    '' | *$'\n'*) note "PB4 did not print exactly one client record line: [$output]"; return 1 ;;
  esac
  peer="$(cat "$tmp/pb4.peer" 2>/dev/null || true)"
  case "$peer" in
    '' | *$'\n'*) note "PB4 peer did not print exactly one record line: [$peer]"; return 1 ;;
  esac

  pb_parse_record "$output" 'tcpClient|pinnedbodyretry|' "PB4 client record" || return 1
  pb_no_failure "PB4 client record" || return 1
  pb_require episode1 "PB4 client record" || return 1
  [ "$PB_VALUE" = lost ] || { note "PB4 episode1 expected [lost], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require episode1Cause "PB4 client record" || return 1
  [ "$PB_VALUE" = "pinnedbodyretry: the episode 1 second read observed the peer's staged close" ] || {
    note "PB4 episode1Cause unexpected: [$PB_VALUE] in [$output]"
    return 1
  }

  local expected1 expected2
  expected1="$(pb_hex_of 'pb4-episode1')"
  expected2="$(pb_hex_of 'pb4-episode2')"
  [ -n "$expected1" ] || setup_error "PB4 expected episode 1 payload hex is empty"
  [ -n "$expected2" ] || setup_error "PB4 expected episode 2 payload hex is empty"

  pb_require episode1EchoHex "PB4 client record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB4 episode1EchoHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected1" ] || {
    note "PB4 episode1EchoHex [$PB_VALUE] does not equal episode 1 payload hex [$expected1]"
    return 1
  }
  local client_hex1="$PB_VALUE"

  pb_require episode2 "PB4 client record" || return 1
  [ "$PB_VALUE" = done ] || { note "PB4 episode2 expected [done], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require episode2ValueHex "PB4 client record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB4 episode2ValueHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected2" ] || {
    note "PB4 episode2ValueHex [$PB_VALUE] does not equal episode 2 payload hex [$expected2]"
    return 1
  }
  local client_hex2="$PB_VALUE"
  pb_require episode2EchoHex "PB4 client record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB4 episode2EchoHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected2" ] || {
    note "PB4 episode2EchoHex [$PB_VALUE] does not equal episode 2 payload hex [$expected2]"
    return 1
  }
  [ "$PB_VALUE" = "$client_hex2" ] || {
    note "PB4 episode2EchoHex [$PB_VALUE] does not equal episode2ValueHex [$client_hex2]"
    return 1
  }
  pb_require sessionState "PB4 client record" || return 1
  [ "$PB_VALUE" = 2 ] || { note "PB4 sessionState expected [2], got [$PB_VALUE] in [$output]"; return 1; }
  pb_require episodes "PB4 client record" || return 1
  [ "$PB_VALUE" = 2 ] || { note "PB4 episodes expected [2], got [$PB_VALUE] in [$output]"; return 1; }

  pb_parse_record "$peer" 'peer|pinnedbodyretry|' "PB4 peer record" || return 1
  pb_require conn1Rounds "PB4 peer record" || return 1
  [ "$PB_VALUE" = 1 ] || { note "PB4 peer conn1Rounds expected [1], got [$PB_VALUE] in [$peer]"; return 1; }
  pb_require conn1Round1Hex "PB4 peer record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB4 peer conn1Round1Hex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected1" ] || {
    note "PB4 peer conn1Round1Hex [$PB_VALUE] does not equal episode 1 payload hex [$expected1]"
    return 1
  }
  [ "$PB_VALUE" = "$client_hex1" ] || {
    note "PB4 peer conn1Round1Hex [$PB_VALUE] does not equal client episode1EchoHex [$client_hex1]"
    return 1
  }
  pb_require conn1ClosedAfter "PB4 peer record" || return 1
  [ "$PB_VALUE" = 1 ] || { note "PB4 peer conn1ClosedAfter expected [1], got [$PB_VALUE] in [$peer]"; return 1; }
  pb_require conn2Rounds "PB4 peer record" || return 1
  [ "$PB_VALUE" = 1 ] || { note "PB4 peer conn2Rounds expected [1], got [$PB_VALUE] in [$peer]"; return 1; }
  pb_require conn2Round1Hex "PB4 peer record" || return 1
  pb_hex_ok "$PB_VALUE" || { note "PB4 peer conn2Round1Hex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected2" ] || {
    note "PB4 peer conn2Round1Hex [$PB_VALUE] does not equal episode 2 payload hex [$expected2]"
    return 1
  }
  [ "$PB_VALUE" = "$client_hex2" ] || {
    note "PB4 peer conn2Round1Hex [$PB_VALUE] does not equal client episode2ValueHex [$client_hex2]"
    return 1
  }
  pb_require conn2PeerClosed "PB4 peer record" || return 1
  [ "$PB_VALUE" = yes ] || { note "PB4 peer conn2PeerClosed expected [yes], got [$PB_VALUE] in [$peer]"; return 1; }
  note "PB4|ok|$output|peer=$peer"
}

# --- PRS record detector and self-test -----------------------------------------------------------

# prs_ok accepts a tcpClient|pinnedrecvstop| record when every field matches the stop-raced receive's
# outcome contract and carries no failure= field. It parses with the PB record rules, so a field without
# key=value form, an empty or malformed key, or a repeated key is rejected.
prs_ok() { # <record> <what>
  local rec="$1" what="$2" expected
  pb_parse_record "$rec" 'tcpClient|pinnedrecvstop|' "$what" || return 1
  pb_no_failure "$what" || return 1
  pb_require streamRecvSome "$what" || return 1
  [ "$PB_VALUE" = yes ] || { note "$what streamRecvSome expected [yes], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require dataOutcome "$what" || return 1
  [ "$PB_VALUE" = done ] || { note "$what dataOutcome expected [done], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require dataRecv "$what" || return 1
  [ "$PB_VALUE" = data ] || { note "$what dataRecv expected [data], got [$PB_VALUE] in [$rec]"; return 1; }
  expected="$(pb_hex_of 'prs1-data')"
  [ -n "$expected" ] || setup_error "PRS1 expected payload hex is empty"
  pb_require dataHex "$what" || return 1
  pb_hex_ok "$PB_VALUE" || { note "$what dataHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$expected" ] || {
    note "$what dataHex [$PB_VALUE] does not equal the prs1-data payload hex [$expected]"
    return 1
  }
  pb_require stopOutcome "$what" || return 1
  [ "$PB_VALUE" = done ] || { note "$what stopOutcome expected [done], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require stopRecv "$what" || return 1
  [ "$PB_VALUE" = stop ] || { note "$what stopRecv expected [stop], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require stopArmed "$what" || return 1
  [ "$PB_VALUE" = yes ] || { note "$what stopArmed expected [yes], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require eosOutcome "$what" || return 1
  [ "$PB_VALUE" = done ] || { note "$what eosOutcome expected [done], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require eosRecv "$what" || return 1
  [ "$PB_VALUE" = eof ] || { note "$what eosRecv expected [eof], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require errOutcome "$what" || return 1
  [ "$PB_VALUE" = done ] || { note "$what errOutcome expected [done], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require errCaught "$what" || return 1
  [ "$PB_VALUE" = yes ] || { note "$what errCaught expected [yes], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require errDetail "$what" || return 1
  pb_require ownerWorker "$what" || return 1
  [ "$PB_VALUE" = 0 ] || { note "$what ownerWorker expected [0], got [$PB_VALUE] in [$rec]"; return 1; }
  return 0
}

prs_expect_reject() { # <label> <record>
  if prs_ok "$2" "PRS1 self-test $1" >/dev/null 2>&1; then
    setup_error "PRS1 detector accepted near-miss: $1" "record: [$2]"
  fi
}

prs_selftest() {
  local good wrong_hex expected
  expected="$(pb_hex_of 'prs1-data')"
  wrong_hex="$(pb_hex_of 'prs1-datb')"
  [ -n "$expected" ] || setup_error "PRS1 expected payload hex is empty"
  [ "$wrong_hex" != "$expected" ] || setup_error "PRS1 self-test wrong payload hex collides with prs1-data"
  good="tcpClient|pinnedrecvstop|streamRecvSome=yes|dataOutcome=done|dataRecv=data|dataHex=$expected|stopOutcome=done|stopRecv=stop|stopArmed=yes|eosOutcome=done|eosRecv=eof|errOutcome=done|errCaught=yes|errDetail=scripted error detail|ownerWorker=0"
  prs_ok "$good" "PRS1 self-test control" >/dev/null 2>&1 ||
    setup_error "PRS1 detector rejected its well-formed control record" "record: [$good]"
  prs_expect_reject "dataRecv=eof" "${good/dataRecv=data/dataRecv=eof}"
  prs_expect_reject "dataRecv=stop" "${good/dataRecv=data/dataRecv=stop}"
  prs_expect_reject "stopRecv=eof" "${good/stopRecv=stop/stopRecv=eof}"
  prs_expect_reject "stopRecv=data" "${good/stopRecv=stop/stopRecv=data}"
  prs_expect_reject "eosRecv=stop" "${good/eosRecv=eof/eosRecv=stop}"
  prs_expect_reject "eosRecv=data" "${good/eosRecv=eof/eosRecv=data}"
  prs_expect_reject "errCaught=no" "${good/errCaught=yes/errCaught=no}"
  prs_expect_reject "stopArmed=no" "${good/stopArmed=yes/stopArmed=no}"
  prs_expect_reject "stopArmed missing" "${good/|stopArmed=yes/}"
  prs_expect_reject "streamRecvSome=no" "${good/streamRecvSome=yes/streamRecvSome=no}"
  prs_expect_reject "dataHex wrong" "${good/dataHex=$expected/dataHex=$wrong_hex}"
  prs_expect_reject "ownerWorker=1" "${good/ownerWorker=0/ownerWorker=1}"
  prs_expect_reject "dataOutcome=lost" "${good/dataOutcome=done/dataOutcome=lost}"
  prs_expect_reject "stopOutcome=lost" "${good/stopOutcome=done/stopOutcome=lost}"
  prs_expect_reject "eosOutcome=lost" "${good/eosOutcome=done/eosOutcome=lost}"
  prs_expect_reject "errOutcome=lost" "${good/errOutcome=done/errOutcome=lost}"
  prs_expect_reject "errDetail empty" "${good/errDetail=scripted error detail/errDetail=}"
  prs_expect_reject "repeated key" "$good|ownerWorker=0"
  prs_expect_reject "malformed key" "$good|bogus"
  prs_expect_reject "failure record" "tcpClient|pinnedrecvstop|failure=boom"
  prs_expect_reject "failure field on record" "$good|failure=boom"
  return 0
}

prs1() {
  local port output rc fixture_err
  prs_selftest
  PRS1_PAYLOAD='prs1-data' python3 -u -c '
import os, socket, struct
payload = os.environ["PRS1_PAYLOAD"].encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
s.settimeout(2.0)
print(s.getsockname()[1], flush=True)

def accept():
    try:
        return s.accept()[0]
    except socket.timeout:
        raise RuntimeError("peer timed out waiting for a connection")

def trigger(c):
    c.settimeout(1.0)
    buf = b""
    while b"\n" not in buf:
        try:
            chunk = c.recv(64)
        except socket.timeout:
            raise RuntimeError("peer timed out waiting for the trigger line")
        if not chunk:
            raise RuntimeError("peer closed before its trigger line")
        buf += chunk
    return buf.split(b"\n", 1)[0]

def wait_close(c):
    c.settimeout(1.0)
    try:
        while c.recv(64):
            pass
    except socket.timeout:
        pass
    c.close()

c = accept()
if trigger(c) != b"pinnedrecv-data":
    raise RuntimeError("data trigger mismatch")
c.sendall(payload)
wait_close(c)

c = accept()
if trigger(c) != b"pinnedrecv-stop":
    raise RuntimeError("stop trigger mismatch")
wait_close(c)

c = accept()
if trigger(c) != b"pinnedrecv-eos":
    raise RuntimeError("eos trigger mismatch")
c.shutdown(socket.SHUT_WR)
c.close()

c = accept()
if trigger(c) != b"pinnedrecv-err":
    raise RuntimeError("err trigger mismatch")
c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
c.close()
s.close()
' >"$tmp/prs1.port" 2>"$tmp/prs1.fixture.err" &
  server_pid=$!
  port="$(echo_port "$tmp/prs1.port")" || setup_error "the PRS1 fixture did not report its port"
  output="$(bounded "$EXE" pinnedrecvstop "$port" 2>"$tmp/prs1.client.err")"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "the PRS1 invocation outlived the watchdog" \
      "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$tmp/prs1.client.err")]" \
      "fixture: [$(tr '\n' ' ' <"$tmp/prs1.fixture.err")]"
  fi
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  if [ "$rc" -ne 0 ]; then
    note "PRS1 exit=$rc stdout=[$output] stderr=[$(tr '\n' ' ' <"$tmp/prs1.client.err")] fixture=[$(tr '\n' ' ' <"$tmp/prs1.fixture.err")]"
    return 1
  fi
  fixture_err="$(tr '\n' ' ' <"$tmp/prs1.fixture.err")"
  if [ -n "$fixture_err" ]; then
    note "PRS1 fixture did not complete cleanly: [$fixture_err]"
    return 1
  fi
  case "$output" in
    '' | *$'\n'*) note "PRS1 did not print exactly one client record line: [$output]"; return 1 ;;
  esac
  prs_ok "$output" "PRS1 client record" || return 1
  note "PRS1|ok|$output"
}

# --- PRS2 record detector and self-test -----------------------------------------------------------

# prs2_ok accepts a tcpClient|pinnedrace2| record when every field matches the two-arm race's outcome
# contract and carries no failure= field. It parses with the PB record rules, so a field without key=value
# form, an empty or malformed key, or a repeated key is rejected. Each winner, loser class, late-loser hex
# and settlement count is bound to the episode that produced it.
prs2_ok() { # <record> <what>
  local rec="$1" what="$2" chan_late_hex read_hex cross_late_hex
  pb_parse_record "$rec" 'tcpClient|pinnedrace2|' "$what" || return 1
  pb_no_failure "$what" || return 1
  chan_late_hex="$(pb_hex_of 'race2-late')"
  read_hex="$(pb_hex_of 'race2-read')"
  cross_late_hex="$(pb_hex_of 'race2-cross-late')"
  [ -n "$chan_late_hex" ] || setup_error "PRS2 expected race2-late payload hex is empty"
  [ -n "$read_hex" ] || setup_error "PRS2 expected race2-read payload hex is empty"
  [ -n "$cross_late_hex" ] || setup_error "PRS2 expected race2-cross-late payload hex is empty"
  pb_require ownerWorker "$what" || return 1
  [ "$PB_VALUE" = 0 ] || { note "$what ownerWorker expected [0], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require chanOutcome "$what" || return 1
  [ "$PB_VALUE" = done ] || { note "$what chanOutcome expected [done], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require chanWinner "$what" || return 1
  [ "$PB_VALUE" = inr ] || { note "$what chanWinner expected [inr], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require chanValue "$what" || return 1
  [ "$PB_VALUE" = race2-chan ] || { note "$what chanValue expected [race2-chan], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require chanLoser "$what" || return 1
  [ "$PB_VALUE" = completed ] || { note "$what chanLoser expected [completed], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require chanLateHex "$what" || return 1
  pb_hex_ok "$PB_VALUE" || { note "$what chanLateHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$chan_late_hex" ] || {
    note "$what chanLateHex [$PB_VALUE] does not equal the race2-late payload hex [$chan_late_hex]"
    return 1
  }
  pb_require chanSettlements "$what" || return 1
  [ "$PB_VALUE" = 1 ] || { note "$what chanSettlements expected [1], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require readOutcome "$what" || return 1
  [ "$PB_VALUE" = done ] || { note "$what readOutcome expected [done], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require readWinner "$what" || return 1
  [ "$PB_VALUE" = inl ] || { note "$what readWinner expected [inl], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require readHex "$what" || return 1
  pb_hex_ok "$PB_VALUE" || { note "$what readHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$read_hex" ] || {
    note "$what readHex [$PB_VALUE] does not equal the race2-read payload hex [$read_hex]"
    return 1
  }
  pb_require readLoser "$what" || return 1
  [ "$PB_VALUE" = parked ] || { note "$what readLoser expected [parked], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require readSettlements "$what" || return 1
  [ "$PB_VALUE" = 1 ] || { note "$what readSettlements expected [1], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require crossOutcome "$what" || return 1
  [ "$PB_VALUE" = done ] || { note "$what crossOutcome expected [done], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require crossWinner "$what" || return 1
  [ "$PB_VALUE" = inr ] || { note "$what crossWinner expected [inr], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require crossValue "$what" || return 1
  [ "$PB_VALUE" = race2-cross ] || { note "$what crossValue expected [race2-cross], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require crossLateHex "$what" || return 1
  pb_hex_ok "$PB_VALUE" || { note "$what crossLateHex is not lowercase hex: [$PB_VALUE]"; return 1; }
  [ "$PB_VALUE" = "$cross_late_hex" ] || {
    note "$what crossLateHex [$PB_VALUE] does not equal the race2-cross-late payload hex [$cross_late_hex]"
    return 1
  }
  pb_require crossOwnerWorker "$what" || return 1
  [ "$PB_VALUE" = 0 ] || { note "$what crossOwnerWorker expected [0], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require crossProducerWorker "$what" || return 1
  [ "$PB_VALUE" = 1 ] || { note "$what crossProducerWorker expected [1], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require crossed "$what" || return 1
  [ "$PB_VALUE" = yes ] || { note "$what crossed expected [yes], got [$PB_VALUE] in [$rec]"; return 1; }
  pb_require crossSettlements "$what" || return 1
  [ "$PB_VALUE" = 1 ] || { note "$what crossSettlements expected [1], got [$PB_VALUE] in [$rec]"; return 1; }
  return 0
}

prs2_expect_reject() { # <label> <record>
  if prs2_ok "$2" "PRS2 self-test $1" >/dev/null 2>&1; then
    setup_error "PRS2 detector accepted near-miss: $1" "record: [$2]"
  fi
}

prs2_selftest() {
  local good chan_late_hex read_hex cross_late_hex wrong_chan_late wrong_read wrong_cross_late
  chan_late_hex="$(pb_hex_of 'race2-late')"
  read_hex="$(pb_hex_of 'race2-read')"
  cross_late_hex="$(pb_hex_of 'race2-cross-late')"
  wrong_chan_late="$(pb_hex_of 'race2-latf')"
  wrong_read="$(pb_hex_of 'race2-reaf')"
  wrong_cross_late="$(pb_hex_of 'race2-cross-latf')"
  [ -n "$chan_late_hex" ] || setup_error "PRS2 expected race2-late payload hex is empty"
  [ -n "$read_hex" ] || setup_error "PRS2 expected race2-read payload hex is empty"
  [ -n "$cross_late_hex" ] || setup_error "PRS2 expected race2-cross-late payload hex is empty"
  [ "$wrong_chan_late" != "$chan_late_hex" ] || setup_error "PRS2 self-test wrong chan-late hex collides with race2-late"
  [ "$wrong_read" != "$read_hex" ] || setup_error "PRS2 self-test wrong read hex collides with race2-read"
  [ "$wrong_cross_late" != "$cross_late_hex" ] || setup_error "PRS2 self-test wrong cross-late hex collides with race2-cross-late"
  good="tcpClient|pinnedrace2|ownerWorker=0|chanOutcome=done|chanWinner=inr|chanValue=race2-chan|chanLoser=completed|chanLateHex=$chan_late_hex|chanSettlements=1|readOutcome=done|readWinner=inl|readHex=$read_hex|readLoser=parked|readSettlements=1|crossOutcome=done|crossWinner=inr|crossValue=race2-cross|crossLateHex=$cross_late_hex|crossOwnerWorker=0|crossProducerWorker=1|crossed=yes|crossSettlements=1"
  prs2_ok "$good" "PRS2 self-test control" >/dev/null 2>&1 ||
    setup_error "PRS2 detector rejected its well-formed control record" "record: [$good]"
  prs2_expect_reject "chanWinner=inl" "${good/chanWinner=inr/chanWinner=inl}"
  prs2_expect_reject "readWinner=inr" "${good/readWinner=inl/readWinner=inr}"
  prs2_expect_reject "crossWinner=inl" "${good/crossWinner=inr/crossWinner=inl}"
  prs2_expect_reject "chanValue=race2-cross" "${good/chanValue=race2-chan/chanValue=race2-cross}"
  prs2_expect_reject "chanLoser=parked" "${good/chanLoser=completed/chanLoser=parked}"
  prs2_expect_reject "readLoser=completed" "${good/readLoser=parked/readLoser=completed}"
  prs2_expect_reject "chanLateHex wrong" "${good/chanLateHex=$chan_late_hex/chanLateHex=$wrong_chan_late}"
  prs2_expect_reject "readHex wrong" "${good/readHex=$read_hex/readHex=$wrong_read}"
  prs2_expect_reject "crossLateHex wrong" "${good/crossLateHex=$cross_late_hex/crossLateHex=$wrong_cross_late}"
  prs2_expect_reject "chanSettlements=2" "${good/chanSettlements=1/chanSettlements=2}"
  prs2_expect_reject "readSettlements=2" "${good/readSettlements=1/readSettlements=2}"
  prs2_expect_reject "crossSettlements=2" "${good/crossSettlements=1/crossSettlements=2}"
  prs2_expect_reject "chanSettlements missing" "${good/|chanSettlements=1/}"
  prs2_expect_reject "readSettlements missing" "${good/|readSettlements=1/}"
  prs2_expect_reject "crossSettlements missing" "${good/|crossSettlements=1/}"
  prs2_expect_reject "crossProducerWorker=0" "${good/crossProducerWorker=1/crossProducerWorker=0}"
  prs2_expect_reject "crossProducerWorker=missing" "${good/crossProducerWorker=1/crossProducerWorker=missing}"
  prs2_expect_reject "crossed=no" "${good/crossed=yes/crossed=no}"
  prs2_expect_reject "crossOwnerWorker=1" "${good/crossOwnerWorker=0/crossOwnerWorker=1}"
  prs2_expect_reject "ownerWorker=1" "${good/ownerWorker=0/ownerWorker=1}"
  prs2_expect_reject "chanOutcome=lost" "${good/chanOutcome=done/chanOutcome=lost}"
  prs2_expect_reject "readOutcome=lost" "${good/readOutcome=done/readOutcome=lost}"
  prs2_expect_reject "crossOutcome=lost" "${good/crossOutcome=done/crossOutcome=lost}"
  prs2_expect_reject "repeated key" "$good|ownerWorker=0"
  prs2_expect_reject "malformed key" "$good|bogus"
  prs2_expect_reject "failure record" "tcpClient|pinnedrace2|failure=boom"
  prs2_expect_reject "failure field on record" "$good|failure=boom"
  return 0
}

prs2() {
  local port output rc fixture_err
  prs2_selftest
  PRS2_CHAN_LATE='race2-late' PRS2_READ='race2-read' PRS2_CROSS_LATE='race2-cross-late' python3 -u -c '
import os, socket
chan_late = os.environ["PRS2_CHAN_LATE"].encode()
read_payload = os.environ["PRS2_READ"].encode()
cross_late = os.environ["PRS2_CROSS_LATE"].encode()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
s.settimeout(2.0)
print(s.getsockname()[1], flush=True)

def accept():
    try:
        return s.accept()[0]
    except socket.timeout:
        raise RuntimeError("peer timed out waiting for a connection")

def trigger(c, buf, expected):
    c.settimeout(1.0)
    while b"\n" not in buf[0]:
        try:
            chunk = c.recv(64)
        except socket.timeout:
            raise RuntimeError("peer timed out waiting for the %s trigger line" % expected.decode())
        if not chunk:
            raise RuntimeError("peer closed before its %s trigger line" % expected.decode())
        buf[0] += chunk
    line, rest = buf[0].split(b"\n", 1)
    buf[0] = rest
    if line != expected:
        raise RuntimeError("trigger mismatch: expected %s got %s" % (expected.decode(), line.decode(errors="replace")))

def wait_close(c):
    c.settimeout(1.0)
    try:
        while c.recv(64):
            pass
    except socket.timeout:
        pass
    c.close()

c = accept()
buf = [b""]
trigger(c, buf, b"pinnedrace2-chan")
trigger(c, buf, b"pinnedrace2-chan-late")
c.sendall(chan_late)
wait_close(c)

c = accept()
buf = [b""]
trigger(c, buf, b"pinnedrace2-read")
c.sendall(read_payload)
wait_close(c)

c = accept()
buf = [b""]
trigger(c, buf, b"pinnedrace2-cross")
trigger(c, buf, b"pinnedrace2-cross-late")
c.sendall(cross_late)
wait_close(c)
s.close()
' >"$tmp/prs2.port" 2>"$tmp/prs2.fixture.err" &
  server_pid=$!
  port="$(echo_port "$tmp/prs2.port")" || setup_error "the PRS2 fixture did not report its port"
  output="$(bounded "$EXE" pinnedrace2 "$port" 2>"$tmp/prs2.client.err")"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "the PRS2 invocation outlived the watchdog" \
      "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$tmp/prs2.client.err")]" \
      "fixture: [$(tr '\n' ' ' <"$tmp/prs2.fixture.err")]"
  fi
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  fixture_err="$(tr '\n' ' ' <"$tmp/prs2.fixture.err")"
  if [ "$rc" -ne 0 ]; then
    note "PRS2 exit=$rc stdout=[$output] stderr=[$(tr '\n' ' ' <"$tmp/prs2.client.err")] fixture=[$fixture_err]"
    return 1
  fi
  if [ -n "$fixture_err" ]; then
    note "PRS2 fixture did not complete cleanly: [$fixture_err]"
    return 1
  fi
  case "$output" in
    '' | *$'\n'*) note "PRS2 did not print exactly one client record line: [$output]"; return 1 ;;
  esac
  prs2_ok "$output" "PRS2 client record" || return 1
  note "PRS2|ok|$output"
}

# --- PHC pinned-host resolver order and DNS-inclusive budget ---------------------------------------

# Stop the current fixture process and clear server_pid. A setup_error exits before this runs and leaves
# the pid to the exit trap; a scenario failure calls this after its own assertions have finished.
phc_stop_fixture() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
}

# Parse one record line with the PB key=value rules. An absent/repeated line or a malformed/repeated field
# is a setup condition (exit 2), not the scenario's own Then.
phc_parse_record_once() { # <output> <prefix> <what>
  local output="$1" prefix="$2" what="$3"
  case "$output" in
    '' | *$'\n'*)
      setup_error "$what: absent or repeated record line" "stdout: [$output]" ;;
  esac
  if ! pb_parse_record "$output" "$prefix" "$what"; then
    setup_error "$what: malformed or repeated record" "stdout: [$output]"
  fi
}

phc1_detect() { # <record> <arm> <what>
  local rec="$1" arm="$2" what="$3" exp_order exp_expect exp_match expected
  local got_order got_ce got_recv got_sb got_expect got_match
  if [ "$arm" = order ]; then
    exp_order=a; exp_expect=b; exp_match=yes
  else
    exp_order=b; exp_expect=a; exp_match=no
  fi
  phc_parse_record_once "$rec" 'tcpClient|phc1|' "$what"
  got_order="${PB_FIELDS[order]-<missing>}"
  got_ce="${PB_FIELDS[connectError]-<missing>}"
  got_recv="${PB_FIELDS[received]-<missing>}"
  got_sb="${PB_FIELDS[servedBy]-<missing>}"
  got_expect="${PB_FIELDS[expect]-<missing>}"
  got_match="${PB_FIELDS[match]-<missing>}"
  if [ "$arm" = control ] && [ "$got_match" = yes ]; then
    setup_error "PHC1 affirmative control did not fire: control arm reported match=yes" \
      "expected: servedBy=b, expect=a, match=no" "record: [$rec]"
  fi
  expected="tcpClient|phc1|order=$exp_order|connectError=none|received=B:hello|servedBy=b|expect=$exp_expect|match=$exp_match"
  if [ "$rec" != "$expected" ] || [ "$got_order" != "$exp_order" ] || [ "$got_ce" != none ] ||
     [ "$got_recv" != B:hello ] || [ "$got_sb" != b ] || [ "$got_expect" != "$exp_expect" ] ||
     [ "$got_match" != "$exp_match" ]; then
    note "$what mismatch: order expected [$exp_order] got [$got_order]; connectError expected [none] got [$got_ce]; received expected [B:hello] got [$got_recv]; servedBy expected [b] got [$got_sb]; expect expected [$exp_expect] got [$got_expect]; match expected [$exp_match] got [$got_match]; expected record [$expected] got record [$rec]"
    return 1
  fi
  return 0
}

phc2_detect() { # <record> <arm> <budgetMs> <dnsMs> <what>
  local rec="$1" arm="$2" budget_arg="$3" dns_arg="$4" what="$5"
  local got_ce got_e got_b got_d e b lower upper expected numeric_bad=0 exp_ce exp_elapsed
  phc_parse_record_once "$rec" 'tcpClient|phc2|' "$what"
  got_ce="${PB_FIELDS[connectError]-<missing>}"
  got_e="${PB_FIELDS[elapsedMs]-<missing>}"
  got_b="${PB_FIELDS[budgetMs]-<missing>}"
  got_d="${PB_FIELDS[dnsMs]-<missing>}"
  if [ "$arm" = budget ]; then
    exp_ce=deadline; exp_elapsed='[budgetMs-100, budgetMs+100]'
  else
    exp_ce=connect; exp_elapsed='<= 700'
  fi
  if [ "$arm" = control ] && [ "$got_ce" = deadline ]; then
    setup_error "PHC2 affirmative control did not fire: control arm reported connectError=deadline" \
      "expected: connectError=connect with elapsedMs <= 700" "record: [$rec]"
  fi
  case "$got_e" in '' | *[!0-9]*) numeric_bad=1 ;; esac
  case "$got_b" in '' | *[!0-9]*) numeric_bad=1 ;; esac
  case "$got_d" in '' | *[!0-9]*) numeric_bad=1 ;; esac
  if [ "$numeric_bad" -eq 1 ]; then
    note "$what mismatch: connectError expected [$exp_ce] got [$got_ce]; elapsedMs expected [$exp_elapsed] got [$got_e]; budgetMs expected [$budget_arg] got [$got_b]; dnsMs expected [$dns_arg] got [$got_d]; record [$rec]"
    return 1
  fi
  e=$((10#$got_e))
  b=$((10#$got_b))
  lower=$((b - 100))
  upper=$((b + 100))
  if [ "$arm" = control ] && [ "$e" -ge "$lower" ] && [ "$e" -le "$upper" ]; then
    setup_error "PHC2 affirmative control did not fire: control arm elapsedMs is inside the budget band" \
      "band [$lower, $upper] elapsedMs [$got_e] budgetMs [$got_b]" "record: [$rec]"
  fi
  if [ "$arm" = budget ]; then
    expected="tcpClient|phc2|connectError=deadline|elapsedMs=$got_e|budgetMs=$budget_arg|dnsMs=$dns_arg"
    if [ "$rec" != "$expected" ] || [ "$got_ce" != deadline ] || [ "$got_b" != "$budget_arg" ] ||
       [ "$got_d" != "$dns_arg" ] || [ "$e" -lt "$lower" ] || [ "$e" -gt "$upper" ]; then
      note "$what mismatch: connectError expected [deadline] got [$got_ce]; elapsedMs expected in [$lower, $upper] got [$got_e]; budgetMs expected [$budget_arg] got [$got_b]; dnsMs expected [$dns_arg] got [$got_d]; expected record [$expected] got record [$rec]"
      return 1
    fi
  else
    expected="tcpClient|phc2|connectError=connect|elapsedMs=$got_e|budgetMs=$budget_arg|dnsMs=$dns_arg"
    if [ "$rec" != "$expected" ] || [ "$got_ce" != connect ] || [ "$got_b" != "$budget_arg" ] ||
       [ "$got_d" != "$dns_arg" ] || [ "$e" -gt 700 ]; then
      note "$what mismatch: connectError expected [connect] got [$got_ce]; elapsedMs expected [<= 700] got [$got_e]; budgetMs expected [$budget_arg] got [$got_b]; dnsMs expected [$dns_arg] got [$got_d]; budget band [$lower, $upper]; expected record [$expected] got record [$rec]"
      return 1
    fi
  fi
  return 0
}

phc1() {
  local passes=5 arm first pass ports refuse_port serve_port output rc errfile
  for arm in order control; do
    if [ "$arm" = order ]; then first=a; else first=b; fi
    for pass in $(seq 1 "$passes"); do
      # One fixture process per pass: port A is bound and closed so connects refuse, and port B is a
      # tagging echo listener that answers one exchange with B: + the received bytes.
      python3 -u -c '
import socket
a = socket.socket()
a.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
a.bind(("127.0.0.1", 0))
refuse_port = a.getsockname()[1]
a.close()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
print(refuse_port, s.getsockname()[1], flush=True)
c, _ = s.accept()
data = c.recv(4096)
c.sendall(b"B:" + data)
c.close()
s.close()
' >"$tmp/phc1.$arm.$pass.ports" 2>"$tmp/phc1.$arm.$pass.fixture.err" &
      server_pid=$!
      ports="$(echo_port "$tmp/phc1.$arm.$pass.ports")" || setup_error "the PHC1 fixture did not report its ports"
      read -r refuse_port serve_port <<<"$ports"
      if [ -z "$refuse_port" ] || [ -z "$serve_port" ]; then
        setup_error "the PHC1 fixture reported malformed ports: [$ports]"
      fi
      errfile="$tmp/phc1.$arm.$pass.err"
      output="$(bounded "$EXE" phc1 "$refuse_port" "$serve_port" "$first" 2>"$errfile")"
      rc=$?
      if [ "$rc" -eq 124 ]; then
        setup_error "PHC1 $arm arm pass $pass outlived the watchdog" \
          "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$errfile")]" \
          "fixture: [$(tr '\n' ' ' <"$tmp/phc1.$arm.$pass.fixture.err")]"
      fi
      if ! phc1_detect "$output" "$arm" "PHC1 $arm arm pass $pass"; then
        phc_stop_fixture
        return 1
      fi
      if [ "$rc" -ne 0 ]; then
        note "PHC1 $arm arm pass $pass expected exit 0, got [$rc] stdout=[$output] stderr=[$(tr '\n' ' ' <"$errfile")]"
        phc_stop_fixture
        return 1
      fi
      phc_stop_fixture
    done
  done
  note "PHC1|ok|order=5|control=5"
}

phc2() {
  local passes=5 budget_ms=1000 dns_ms=300 pass port output rc errfile closed_port
  if [ "$dns_ms" -ge $((budget_ms - 200)) ]; then
    setup_error "PHC2 staging guard failed: dnsMs [$dns_ms] must be less than budgetMs [$budget_ms] - 200"
  fi
  for pass in $(seq 1 "$passes"); do
    # The PH3 filled-accept-queue staging: listen(0) with the backlog filled by nonblocking connects,
    # staying alive across the bounded pass so the attempt stalls until its native timer fires.
    python3 -u -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(0)
port = s.getsockname()[1]
held = []
for _ in range(24):
    c = socket.socket()
    c.setblocking(False)
    try:
        c.connect_ex(("127.0.0.1", port))
    except OSError:
        pass
    held.append(c)
print(port, flush=True)
time.sleep(8)
' >"$tmp/phc2.$pass.port" 2>"$tmp/phc2.$pass.fixture.err" &
    server_pid=$!
    port="$(echo_port "$tmp/phc2.$pass.port")" || setup_error "the PHC2 hang fixture did not report its port"
    errfile="$tmp/phc2.budget.$pass.err"
    output="$(bounded "$EXE" phc2 "$port" "$budget_ms" "$dns_ms" 2>"$errfile")"
    rc=$?
    if [ "$rc" -eq 124 ]; then
      setup_error "PHC2 budget arm pass $pass outlived the watchdog" \
        "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$errfile")]" \
        "fixture: [$(tr '\n' ' ' <"$tmp/phc2.$pass.fixture.err")]"
    fi
    if ! phc2_detect "$output" budget "$budget_ms" "$dns_ms" "PHC2 budget arm pass $pass"; then
      phc_stop_fixture
      return 1
    fi
    if [ "$rc" -ne 0 ]; then
      note "PHC2 budget arm pass $pass expected exit 0, got [$rc] stdout=[$output] stderr=[$(tr '\n' ' ' <"$errfile")]"
      phc_stop_fixture
      return 1
    fi
    phc_stop_fixture
  done
  closed_port="$(python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
p = s.getsockname()[1]
s.close()
print(p)
')" || setup_error "PHC2 could not obtain an unused port"
  [ -n "$closed_port" ] || setup_error "PHC2 could not obtain an unused port"
  for pass in $(seq 1 "$passes"); do
    errfile="$tmp/phc2.control.$pass.err"
    output="$(bounded "$EXE" phc2 "$closed_port" "$budget_ms" "$dns_ms" 2>"$errfile")"
    rc=$?
    if [ "$rc" -eq 124 ]; then
      setup_error "PHC2 control arm pass $pass outlived the watchdog" \
        "stdout: [$output]" "stderr: [$(tr '\n' ' ' <"$errfile")]"
    fi
    if ! phc2_detect "$output" control "$budget_ms" "$dns_ms" "PHC2 control arm pass $pass"; then
      return 1
    fi
    if [ "$rc" -ne 0 ]; then
      note "PHC2 control arm pass $pass expected exit 0, got [$rc] stdout=[$output] stderr=[$(tr '\n' ' ' <"$errfile")]"
      return 1
    fi
  done
  note "PHC2|ok|budget=5|control=5"
}

for id in "$@"; do
  case "$id" in
    TC1) tc1 || failures=$((failures + 1)) ;;
    TC2) tc2 || failures=$((failures + 1)) ;;
    TC3) tc3 || failures=$((failures + 1)) ;;
    TC4) tc4 || failures=$((failures + 1)) ;;
    TC5) tc5 || failures=$((failures + 1)) ;;
    TC6) tc6 || failures=$((failures + 1)) ;;
    TC7) tc7 || failures=$((failures + 1)) ;;
    TC8) tc8 || failures=$((failures + 1)) ;;
    TC9) tc9 || failures=$((failures + 1)) ;;
    PH1) ph1 || failures=$((failures + 1)) ;;
    PH2) ph2 || failures=$((failures + 1)) ;;
    PH3) ph3 || failures=$((failures + 1)) ;;
    PH4) ph4 || failures=$((failures + 1)) ;;
    PHC1) phc1 || failures=$((failures + 1)) ;;
    PHC2) phc2 || failures=$((failures + 1)) ;;
    PS1) ps1 || failures=$((failures + 1)) ;;
    PS2) ps2 || failures=$((failures + 1)) ;;
    PS3) ps3 || failures=$((failures + 1)) ;;
    PB1) pb1 || failures=$((failures + 1)) ;;
    PB2) pb2 || failures=$((failures + 1)) ;;
    PB3) pb3 || failures=$((failures + 1)) ;;
    PB4) pb4 || failures=$((failures + 1)) ;;
    PRS1) prs1 || failures=$((failures + 1)) ;;
    PRS2) prs2 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected TC1-TC9, PH1-PH4, PHC1-PHC2, PS1-PS3, PB1-PB4, PRS1, PRS2" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected TC1-TC9, PH1-PH4, PHC1-PHC2, PS1-PS3, PB1-PB4, PRS1, PRS2"
fi
exit "$failures"

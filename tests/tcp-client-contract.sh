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
#   nix develop -c bash tests/tcp-client-contract.sh PS1   # pinned transport recvSized?
#   nix develop -c bash tests/tcp-client-contract.sh PS2   # pinned stream dictionary recv? data/deadline
#   nix develop -c bash tests/tcp-client-contract.sh PS3   # pinned stream dictionary recv? stop-first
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
    PS1) ps1 || failures=$((failures + 1)) ;;
    PS2) ps2 || failures=$((failures + 1)) ;;
    PS3) ps3 || failures=$((failures + 1)) ;;
    *) setup_error "unknown scenario: $id" "expected TC1-TC9, PH1-PH4, PS1-PS3" ;;
  esac
done

if [ "$#" -eq 0 ]; then
  setup_error "no scenario named" "expected TC1-TC9, PH1-PH4, PS1-PS3"
fi
exit "$failures"
